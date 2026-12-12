import SwiftUI
import UIKit

// MARK: - 条件手势

/// 只在需要时挂载拖动手势。
///
/// SwiftUI 没有「条件挂手势」的直接写法：`.simultaneousGesture` 一旦挂上，
/// 即使回调里什么都不做，手势识别器也已经参与竞争并吞掉外层容器的拖动。
/// 用 ViewModifier 在 `enabled` 变化时真正增删手势，才能保证未放大时
/// 纵向滚动 / 左右翻页正常工作。
private struct ComicPanModifier<G: Gesture>: ViewModifier {
    let enabled: Bool
    let gesture: G

    func body(content: Content) -> some View {
        if enabled {
            content.simultaneousGesture(gesture)
        } else {
            content
        }
    }
}

// MARK: - 单张漫画页

/// 一张漫画图片：异步加载、占位、失败重试、双击/双指缩放。
///
/// 缩放实现要点：
/// - 缩放作用在图片本身（`scaleEffect`），不改变布局尺寸，因此纵向滚动不会因为
///   放大而撑开内容高度、也不会把后续页面挤走；
/// - 放大后拖动由 `DragGesture` 平移，位移被限制在图片边界内，不会拖出黑边；
/// - 未放大时把拖动手势让给外层（滚动/翻页），避免手势冲突。
struct ComicPageView: View {
    let url: String
    let chapterKey: String
    let sourceID: UUID?
    let referer: String?
    /// 图片显示宽度（纵向模式=屏宽，单页模式=屏宽）。
    let displayWidth: CGFloat
    /// 是否按容器高度收缩（单页模式：整张图完整可见，不裁剪）。
    var fitHeight: CGFloat? = nil
    /// 是否为当前页（非当前页不做预加载，避免抢带宽）。
    var isActive: Bool = true

    @State private var image: UIImage?
    @State private var failed = false
    @State private var failureText: String?
    @State private var isLoading = false

    // 缩放状态
    @State private var scale: CGFloat = 1
    @State private var lastScale: CGFloat = 1
    @State private var offset: CGSize = .zero
    @State private var lastOffset: CGSize = .zero

    private var maxScale: CGFloat { 4 }

    var body: some View {
        ZStack {
            Color.black

            if let image {
                let size = Self.displaySize(image: image,
                                            width: displayWidth,
                                            fitHeight: fitHeight)
                Image(uiImage: image)
                    .resizable()
                    .interpolation(.high)
                    .frame(width: size.width, height: size.height)
                    // 缩放与平移都作用在图片上，不参与布局。
                    .scaleEffect(scale)
                    .offset(offset)
                    .onTapGesture(count: 2) { toggleZoom() }
                    // 双指缩放用 simultaneousGesture：不能独占手势，否则外层
                    // ScrollView / TabView 的滚动手势会被一起吞掉。
                    .simultaneousGesture(zoomGesture)
                    // 平移只在放大后才注册。未放大时**不挂**这个手势，
                    // 拖动才会落到外层容器；如果只是挂上再在回调里 return，
                    // 手势识别器已经抢走拖动序列，纵向滚动与左右翻页会全部失效。
                    .modifier(ComicPanModifier(enabled: scale > 1.01, gesture: panGesture))
                    .frame(maxWidth: .infinity)
            } else if failed {
                failureView
            } else {
                placeholder
            }
        }
        .frame(maxWidth: .infinity)
        // 未拿到图片时给一个稳定的占位高度，避免滚动时内容跳动。
        .frame(height: image == nil ? (fitHeight ?? displayWidth * 1.4) : nil)
        .task(id: url) { await load() }
        .onChange(of: isActive) { _, active in
            if !active { resetZoom() }
        }
    }

    // MARK: - 布局

    /// 图片显示尺寸：宽度铺满，高度按原比例（长图完整展示，不裁剪）。
    static func displaySize(image: UIImage, width: CGFloat, fitHeight: CGFloat?) -> CGSize {
        let ratio = image.size.height / max(image.size.width, 1)
        var height = width * ratio
        if let fitHeight, height > fitHeight {
            // 单页模式：整张图必须完整可见（不能裁剪），因此按高度反推宽度。
            height = fitHeight
            let scaledWidth = height / max(ratio, 0.0001)
            return CGSize(width: scaledWidth, height: height)
        }
        // 极端长图给一个上限，避免单张图高度超过系统允许的视图尺寸。
        height = min(height, width * 40)
        return CGSize(width: width, height: height)
    }

    // MARK: - 手势

    private var zoomGesture: some Gesture {
        MagnificationGesture()
            .onChanged { value in
                scale = min(max(lastScale * value, 1), maxScale)
            }
            .onEnded { _ in
                lastScale = scale
                if scale <= 1.01 {
                    resetZoom()
                } else {
                    clampOffset()
                }
            }
    }

    /// 放大后的平移手势。
    ///
    /// 只在 `scale > 1.01` 时才挂到视图上：未放大时**完全不注册**这个手势，
    /// 拖动事件才会落到外层 ScrollView / 分页容器上。
    /// 之前无条件挂载、只在 onChanged 里 `return`，手势识别器已经抢走了拖动序列，
    /// 结果纵向滚动与左右翻页全部失效。
    private var panGesture: some Gesture {
        DragGesture(minimumDistance: 4)
            .onChanged { value in
                offset = CGSize(width: lastOffset.width + value.translation.width,
                                height: lastOffset.height + value.translation.height)
            }
            .onEnded { _ in
                lastOffset = offset
                clampOffset()
            }
    }

    private func toggleZoom() {
        withAnimation(.easeInOut(duration: 0.22)) {
            if scale > 1.01 {
                resetZoom()
            } else {
                scale = 2.2
                lastScale = 2.2
            }
        }
    }

    private func resetZoom() {
        withAnimation(.easeInOut(duration: 0.2)) {
            scale = 1
            lastScale = 1
            offset = .zero
            lastOffset = .zero
        }
    }

    /// 限制平移范围：放大后最多拖到图片边缘，不留黑边。
    private func clampOffset() {
        guard let image else { return }
        let size = Self.displaySize(image: image, width: displayWidth, fitHeight: fitHeight)
        let maxX = max((size.width * scale - size.width) / 2, 0)
        let maxY = max((size.height * scale - size.height) / 2, 0)
        offset = CGSize(width: min(max(offset.width, -maxX), maxX),
                        height: min(max(offset.height, -maxY), maxY))
        lastOffset = offset
    }

    // MARK: - 状态视图

    private var placeholder: some View {
        VStack(spacing: 8) {
            ProgressView().tint(.white.opacity(0.6))
            Text("加载中…")
                .font(.system(size: 11))
                .foregroundStyle(.white.opacity(0.45))
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var failureView: some View {
        VStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle")
                .font(.system(size: 24, weight: .light))
                .foregroundStyle(.white.opacity(0.5))
            Text(failureText ?? "图片加载失败")
                .font(.system(size: 11.5))
                .foregroundStyle(.white.opacity(0.55))
                .multilineTextAlignment(.center)
                .padding(.horizontal, 20)
            Button("重试") {
                failed = false
                failureText = nil
                Task { await load(force: true) }
            }
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(.white.opacity(0.85))
            .padding(.horizontal, 14)
            .padding(.vertical, 5)
            .background(.white.opacity(0.12), in: Capsule())
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - 加载

    private func load(force: Bool = false) async {
        guard !url.isEmpty else {
            failed = true
            failureText = "图片地址为空"
            return
        }
        if !force {
            // 1) 内存缓存：命中时首帧直接出图。
            if let cached = ComicImageLoader.shared.cachedImage(for: url, chapterKey: chapterKey) {
                image = cached
                return
            }
            // 2) 磁盘缓存：新进程启动时内存是空的，但磁盘里通常已经有这张图。
            //    同步读一次并回填内存，避免「每次打开都要重新转圈加载」。
            //    单张图几十到几百 KB，在主线程同步读的耗时可忽略，
            //    换来的是重开漫画时首屏直接出图、不闪占位。
            if let disk = ComicImageLoader.shared.diskCachedImage(for: url, chapterKey: chapterKey) {
                image = disk
                return
            }
        }
        isLoading = true
        defer { isLoading = false }
        let outcome = await ComicImageLoader.shared.image(for: url,
                                                         chapterKey: chapterKey,
                                                         sourceID: sourceID,
                                                         referer: referer)
        switch outcome {
        case .image(let loaded):
            image = loaded
            failed = false
            failureText = nil
        case .failure(let reason):
            failed = true
            failureText = reason
        case .cancelled:
            break
        }
    }
}

// MARK: - 纵向连续滚动

/// 纵向连续阅读：图片按顺序纵向排列，宽度铺满，保持原比例，支持长图完整显示。
struct ComicVerticalReader: View {
    @ObservedObject var vm: ComicReaderViewModel
    let size: CGSize
    let insets: EdgeInsets

    /// 当前可见的图片序号（用于进度回写与相邻页预加载判定）。
    @State private var visibleIndex = 0
    /// 首次进入需要滚到上次位置，只做一次。
    @State private var didRestore = false

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView(.vertical, showsIndicators: false) {
                LazyVStack(spacing: 6) {
                    ForEach(Array(vm.imageURLs.enumerated()), id: \.offset) { index, url in
                        ComicPageView(url: url,
                                      chapterKey: vm.chapterCacheKey,
                                      sourceID: vm.link.sourceID,
                                      referer: vm.link.bookURL.isEmpty ? vm.link.sourceURL : vm.link.bookURL,
                                      displayWidth: size.width,
                                      isActive: abs(index - visibleIndex) <= 2)
                            .id(index)
                            .onAppear {
                                // LazyVStack 里出现的项即进入可视区域附近：
                                // 以「出现的最靠后的项」作为当前页，滚动时能持续跟进。
                                if index >= visibleIndex {
                                    visibleIndex = index
                                    vm.updateVerticalProgress(imageIndex: index,
                                                              ratio: ratio(for: index))
                                }
                            }
                    }
                    chapterFooter
                        .onAppear {
                            // 条漫滚到章末即自动进入下一话，不用再点按钮。
                            // 只在「已经滚到过本章最后一张图」时触发：
                            // LazyVStack 首次布局时 footer 可能先于图片出现，
                            // 不加这个条件会一进章就跳到下一话。
                            guard visibleIndex >= vm.imageURLs.count - 1 else { return }
                            Task { await vm.autoAdvanceToNextChapterIfNeeded() }
                        }
                }
                .frame(maxWidth: .infinity)
            }
            .onAppear {
                guard !didRestore else { return }
                didRestore = true
                // 恢复到上次读到的图片：用 ScrollViewReader 精确定位，
                // 比记录像素偏移更可靠（图片高度是异步加载后才确定的）。
                let target = max(vm.currentImage, 0)
                guard target > 0 else { return }
                DispatchQueue.main.async {
                    proxy.scrollTo(target, anchor: .top)
                    visibleIndex = target
                }
            }
            .onChange(of: vm.currentChapter) { _, _ in
                // 切章后回到章首。
                visibleIndex = 0
                DispatchQueue.main.async { proxy.scrollTo(0, anchor: .top) }
            }
            .onChange(of: vm.currentImage) { _, newValue in
                // 外部跳转（拖底栏进度条 / 目录跳转）时把滚动位置带过去。
                //
                // 不能无条件 scrollTo：用户自己滚动时 `updateVerticalProgress`
                // 会回写 currentImage，此时 visibleIndex 已同步更新，两者相等，
                // 这里直接 return，避免「滚动 → 回写 → 再滚回去」的抖动。
                //
                // 自动续章期间也要跳过：切章会把 currentImage 归零，
                // 此时若 scrollTo(0) 会与「切章回章首」的滚动互相打断。
                guard !vm.isAutoAdvancing else { return }
                guard newValue != visibleIndex else { return }
                visibleIndex = newValue
                DispatchQueue.main.async {
                    proxy.scrollTo(newValue, anchor: .top)
                }
            }
        }
        .ignoresSafeArea()
    }

    private func ratio(for index: Int) -> Double {
        guard vm.imageURLs.count > 1 else { return 0 }
        return Double(index) / Double(vm.imageURLs.count - 1)
    }

    /// 章末：有下一话时自动续章，这里只显示加载状态；没有下一话才给结束提示。
    ///
    /// 原来是「下一话」按钮，但条漫滚到底会自动续章，按钮已无意义，
    /// 留着反而让用户以为要手动点。
    private var chapterFooter: some View {
        VStack(spacing: 10) {
            if vm.hasNextChapter {
                ProgressView()
                    .tint(.white.opacity(0.7))
                Text("正在加载下一话…")
                    .font(.system(size: 12))
                    .foregroundStyle(.white.opacity(0.55))
            } else {
                Text("已经是最后一话")
                    .font(.system(size: 12))
                    .foregroundStyle(.white.opacity(0.45))
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 36)
    }
}

// MARK: - 单页 / 左右翻页

/// 单页与左右翻页共用一套分页容器：
/// - `horizontal = false`：竖向翻页（一次一张，上下滑）；
/// - `horizontal = true`：横向翻页（左右滑）。
///
/// 实现用 iOS 17 的 `scrollTargetBehavior(.paging)` + `scrollPosition(id:)`，
/// 而不是「旋转 90° 的 TabView」：后者在旋转后坐标系与安全区都错位，
/// 是之前「左右翻页无效」的另一半原因。原生分页滚动的手势由 UIScrollView
/// 处理，不会被图片上的手势吞掉，也不会反过来吞掉点击。
struct ComicPagedReader: View {
    @ObservedObject var vm: ComicReaderViewModel
    let horizontal: Bool
    let size: CGSize
    let insets: EdgeInsets

    /// 分页滚动当前停靠的页（与 vm.currentImage 双向同步）。
    @State private var scrolledID: Int?

    var body: some View {
        ScrollView(horizontal ? .horizontal : .vertical, showsIndicators: false) {
            if horizontal {
                LazyHStack(spacing: 0) {
                    pages
                }
                .scrollTargetLayout()
            } else {
                LazyVStack(spacing: 0) {
                    pages
                }
                .scrollTargetLayout()
            }
        }
        .scrollTargetBehavior(.paging)
        .scrollPosition(id: $scrolledID)
        .scrollIndicators(.hidden)
        .onChange(of: scrolledID) { _, newValue in
            guard let newValue else { return }
            // 尾部哨兵页（索引 == 图片数）：用户滑过最后一张，自动进下一话。
            if newValue >= vm.imageURLs.count {
                scrolledID = vm.currentImage
                Task { await vm.autoAdvanceToNextChapterIfNeeded() }
                return
            }
            guard newValue != vm.currentImage else { return }
            Task { await vm.setImage(newValue) }
        }
        .onChange(of: vm.currentImage) { _, newValue in
            // 外部跳转（进度条 / 目录 / 切章）时把滚动位置同步过去。
            guard newValue != scrolledID else { return }
            scrolledID = newValue
        }
        .onAppear { scrolledID = vm.currentImage }
        .ignoresSafeArea()
    }

    @ViewBuilder
    private var pages: some View {
        ForEach(Array(vm.imageURLs.enumerated()), id: \.offset) { index, url in
            ComicPageView(url: url,
                          chapterKey: vm.chapterCacheKey,
                          sourceID: vm.link.sourceID,
                          referer: vm.link.bookURL.isEmpty ? vm.link.sourceURL : vm.link.bookURL,
                          displayWidth: size.width,
                          fitHeight: size.height - insets.top - insets.bottom,
                          isActive: abs(index - vm.currentImage) <= 1)
                // 每页必须占满一个视口，paging 才会一次停一页。
                .frame(width: size.width, height: size.height)
                .id(index)
        }

        // 尾部哨兵：让「滑过最后一张」成为一个可停靠的页位，
        // 停上去即触发自动续章。没有它，paging 到最后一张就停住，
        // 用户必须再点一次按钮才能继续。
        if vm.hasNextChapter {
            VStack(spacing: 12) {
                ProgressView()
                Text("正在加载下一话…")
                    .font(.system(size: 12))
                    .foregroundStyle(.white.opacity(0.6))
            }
            .frame(width: size.width, height: size.height)
            .id(vm.imageURLs.count)
        }
    }
}
