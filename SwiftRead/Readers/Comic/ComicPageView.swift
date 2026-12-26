import SwiftUI
import UIKit

// MARK: - 章节图片比例记忆

/// 按章节记录「最近一张已加载图片的高宽比」，供同章未加载图片预估占位高度。
///
/// 为什么需要：占位高度用固定值（如 1.4）与条漫实际比例差很远，
/// 图片陆续加载时会把下方内容反复顶开，滚动条位置也跟着跳。
/// 同一话的图通常来自同一站点、尺寸接近，用已知比例预估能把跳变压到最小。
///
/// 只存比例（一个 CGFloat），不持有图片，不参与缓存清理 —— 与图片缓存无关。
final class ComicPageAspectMemory: @unchecked Sendable {
    static let shared = ComicPageAspectMemory()

    private let lock = NSLock()
    private var ratios: [String: CGFloat] = [:]

    /// 单章上限：一话通常几十张，留 64 条足够，避免长章节无限增长。
    private let limit = 64

    func ratio(for chapterKey: String) -> CGFloat? {
        lock.lock()
        defer { lock.unlock() }
        return ratios[chapterKey]
    }

    func record(_ ratio: CGFloat, for chapterKey: String) {
        guard ratio.isFinite, ratio > 0 else { return }
        lock.lock()
        defer { lock.unlock() }
        if ratios.count >= limit, ratios[chapterKey] == nil {
            // 超限时整体清空而不是精细淘汰：比例只是预估，丢失后回退默认值，
            // 代价极小，没必要为此维护 LRU。
            ratios.removeAll(keepingCapacity: true)
        }
        ratios[chapterKey] = ratio
    }
}

// MARK: - 双指捏合手势

/// 把 UIKit `UIPinchGestureRecognizer` 桥接进 SwiftUI。
///
/// 为什么不用 `MagnificationGesture`：它只在缩放值变化时回调，
/// 拿不到「任意一根手指抬起」的准确时机，松手后图片会停在放大状态。
/// UIKit 的 `.ended` / `.cancelled` 能可靠地触发还原。
///
/// 手势层与图片同尺寸（逐图挂载，不是全屏透明层），并与外层滚动手势并行识别：
/// - `cancelsTouchesInView = false`：不吞点击，工具栏照常响应；
/// - `delegate` 允许与滚动/翻页手势同时识别；
/// - 双指期间外层 `UIScrollView` 的 `isScrollEnabled` 由这里临时关闭，
///   保证捏合时页面不跟着上下跑，结束后立即恢复。
private struct ComicPinchGestureOverlay: UIViewRepresentable {
    let onChanged: (CGFloat) -> Void
    let onEnded: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> UIView {
        let view = ComicPinchHostView(frame: .zero)
        view.backgroundColor = .clear
        view.isUserInteractionEnabled = true
        let pinch = UIPinchGestureRecognizer(target: context.coordinator,
                                             action: #selector(Coordinator.handle(_:)))
        pinch.delegate = context.coordinator
        // 不取消触摸：双指之外的单击继续交给滚动视图上的工具栏点击识别器。
        pinch.cancelsTouchesInView = false
        pinch.delaysTouchesBegan = false
        pinch.delaysTouchesEnded = false
        view.addGestureRecognizer(pinch)
        context.coordinator.pinch = pinch
        context.coordinator.onChanged = onChanged
        context.coordinator.onEnded = onEnded
        view.onWindowChange = { [weak coordinator = context.coordinator] in
            coordinator?.cancelWithoutCallback()
        }
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        context.coordinator.onChanged = onChanged
        context.coordinator.onEnded = onEnded
    }

    static func dismantleUIView(_ uiView: UIView, coordinator: Coordinator) {
        coordinator.cancelWithoutCallback()
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        weak var pinch: UIPinchGestureRecognizer?
        var onChanged: (CGFloat) -> Void = { _ in }
        var onEnded: () -> Void = {}

        private weak var scrollView: UIScrollView?
        private var scrollWasEnabled = true
        private var isPinching = false

        @objc func handle(_ recognizer: UIPinchGestureRecognizer) {
            switch recognizer.state {
            case .began:
                isPinching = true
                suspendScroll()
            case .changed:
                onChanged(recognizer.scale)
            case .ended, .cancelled, .failed:
                finishIfNeeded()
            default:
                break
            }
        }

        func finishIfNeeded() {
            guard isPinching else { return }
            isPinching = false
            resumeScroll()
            onEnded()
        }

        /// 页面被移除时只恢复滚动，不再回调 SwiftUI 状态（避免视图销毁期间改状态）。
        func cancelWithoutCallback() {
            guard isPinching else { return }
            isPinching = false
            resumeScroll()
        }

        /// 捏合期间冻结外层滚动，避免双指缩放把页面一起拖走。
        /// 只关闭 `isScrollEnabled`，不替换手势、不改 contentOffset，
        /// 结束后原样恢复，滚动位置与布局都不受影响。
        private func suspendScroll() {
            guard let view = pinch?.view else { return }
            var ancestor = view.superview
            while let current = ancestor {
                if let scroll = current as? UIScrollView {
                    scrollView = scroll
                    scrollWasEnabled = scroll.isScrollEnabled
                    scroll.isScrollEnabled = false
                    return
                }
                ancestor = current.superview
            }
        }

        private func resumeScroll() {
            scrollView?.isScrollEnabled = scrollWasEnabled
            scrollView = nil
        }

        /// 与滚动/翻页手势并行：捏合不抢占，单指滚动仍由 UIScrollView 处理。
        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
            true
        }
    }
}

/// 手势层被 LazyVStack 回收时不一定走 `dismantleUIView`；
/// 视图一旦离开窗口就恢复外层滚动，避免 ScrollView 被永久锁住。
private final class ComicPinchHostView: UIView {
    var onWindowChange: (() -> Void)?

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil {
            onWindowChange?()
        }
    }
}

// MARK: - 单张漫画页

/// 一张漫画图片：异步加载、占位、失败重试、双指临时缩放。
///
/// 缩放实现要点：
/// - 缩放作用在图片本身（`scaleEffect`），不改变布局尺寸，因此纵向滚动不会因为
///   放大而撑开内容高度、也不会把后续页面挤走；
/// - 缩放是临时的：双指松开（含取消/失败）立即平滑回到 1.0 倍；
/// - 双击不再触发缩放，单击仍按原规则由外层切换工具栏。
struct ComicPageView: View {
    let url: String
    let chapterKey: String
    let sourceID: UUID?
    let referer: String?
    /// 该图片地址在规则里声明的附加请求头。
    var headers: [String: String]? = nil
    /// 书源 `ruleContent.imageDecode`：图片还原脚本（无则为空）。
    var imageDecodeRule: String = ""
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
    /// 本章已知的图片高宽比（由已加载的图片回填）。
    ///
    /// 用途：未加载的图片按这个比例预估占位高度，而不是用固定的 1.4。
    /// 同一话的图多来自同一站点、尺寸接近，用真实比例预估能把
    /// 「占位 → 出图」的高度跳变压到很小；固定 1.4 在条漫上偏差很大，
    /// 滚动时会出现明显的页面顶动。
    @State private var knownRatio: CGFloat?

    // 临时缩放状态：手势结束即归零，不持久化、不记忆。
    @State private var pinchScale: CGFloat = 1

    private let maxScale: CGFloat = 3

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
                    // 图片本身不参与命中测试：双指由下方的捏合层接收，
                    // 单击仍由滚动视图上的点击识别器处理（识别器在祖先视图上）。
                    .allowsHitTesting(false)
                    // 缩放只作用于当前这张图片，且不参与布局。
                    .scaleEffect(pinchScale)
                    // 手势层用 background：尺寸由外层布局决定，不随 scaleEffect 放大。
                    // 若用 overlay，手势层会跟着放大，双指张到边缘时可能离开识别范围。
                    .background {
                        ComicPinchGestureOverlay(
                            onChanged: { value in
                                pinchScale = min(max(value, 1), maxScale)
                            },
                            onEnded: resetPinchZoom
                        )
                    }
                    .frame(maxWidth: .infinity)
            } else if failed {
                failureView
            } else {
                placeholder
            }
        }
        .frame(maxWidth: .infinity)
        // 未拿到图片时给一个稳定的占位高度，避免滚动时内容跳动。
        //
        // 高度优先用本章已知的真实比例，拿不到才退回 1.4 的默认值。
        // 用真实比例后，「占位 → 出图」的高度差通常只有几个点，
        // 不会把下方图片整体顶开。
        .frame(height: image == nil ? (fitHeight ?? displayWidth * (knownRatio ?? 1.4)) : nil)
        .task(id: url) {
            // 首次进入先用本章已知比例预估高度，再开始加载。
            // 放在 task 里而不是 init：init 阶段读全局缓存会在视图构造时加锁，
            // 而 LazyVStack 一次可能构造几十个视图。
            if knownRatio == nil {
                knownRatio = ComicPageAspectMemory.shared.ratio(for: chapterKey)
            }
            await load()
        }
        .onChange(of: isActive) { _, active in
            if !active { pinchScale = 1 }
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

    /// 双指结束后的平滑还原。只改 `scaleEffect`，不触发图片重新加载或布局重排。
    private func resetPinchZoom() {
        guard pinchScale != 1 else { return }
        withAnimation(.easeOut(duration: 0.24)) {
            pinchScale = 1
        }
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
                rememberRatio(cached)
                return
            }
            // 2) 磁盘缓存：新进程启动时内存是空的，但磁盘里通常已经有这张图。
            //    同步读一次并回填内存，避免「每次打开都要重新转圈加载」。
            //    单张图几十到几百 KB，在主线程同步读的耗时可忽略，
            //    换来的是重开漫画时首屏直接出图、不闪占位。
            if let disk = ComicImageLoader.shared.diskCachedImage(for: url, chapterKey: chapterKey,
                                                                  imageDecodeRule: imageDecodeRule) {
                image = disk
                rememberRatio(disk)
                return
            }
        }
        isLoading = true
        defer { isLoading = false }
        let outcome = await ComicImageLoader.shared.image(for: url,
                                                         chapterKey: chapterKey,
                                                         sourceID: sourceID,
                                                         referer: referer,
                                                         extraHeaders: headers,
                                                         imageDecodeRule: imageDecodeRule)
        switch outcome {
        case .image(let loaded):
            image = loaded
            rememberRatio(loaded)
            failed = false
            failureText = nil
        case .failure(let reason):
            failed = true
            failureText = reason
        case .cancelled:
            break
        }
    }

    /// 记录本章图片比例，供同章未加载的图片预估占位高度。
    private func rememberRatio(_ image: UIImage) {
        let ratio = image.size.height / max(image.size.width, 1)
        guard ratio.isFinite, ratio > 0 else { return }
        knownRatio = ratio
        ComicPageAspectMemory.shared.record(ratio, for: chapterKey)
    }
}

// MARK: - 纵向连续滚动

/// 纵向连续阅读：图片按顺序纵向排列，宽度铺满，保持原比例，支持长图完整显示。
struct ComicVerticalReader: View {
    @ObservedObject var vm: ComicReaderViewModel
    let size: CGSize
    let insets: EdgeInsets
    /// 滚动保护：滚动中与停止后 300ms 内的点击不切换工具栏。
    let scrollGuard: ComicScrollGuard
    /// 有效的单击（非滑动、非长按、非双指）才切换工具栏。
    let onTap: () -> Void

    /// 当前可见的图片序号（用于进度回写与相邻页预加载判定）。
    @State private var visibleIndex = 0
    /// 首次进入需要滚到上次位置，只做一次。
    @State private var didRestore = false

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView(.vertical, showsIndicators: false) {
                // spacing 必须为 0：条漫是连续长图，任何间距都会在图片之间
                // 露出页面背景，形成肉眼可见的「一张一张卡片」的缝。
                LazyVStack(spacing: 0) {
                    ForEach(Array(vm.imageURLs.enumerated()), id: \.offset) { index, url in
                        ComicPageView(url: url,
                                      chapterKey: vm.chapterCacheKey,
                                      sourceID: vm.link.sourceID,
                                      referer: vm.link.bookURL.isEmpty ? vm.link.sourceURL : vm.link.bookURL,
                                      headers: vm.imageHeaders[url],
                                      imageDecodeRule: vm.imageDecodeRule,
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
                    // 章末触发器：有下一话时是零高度视图，不占布局；
                    // 自动续章的 onAppear 逻辑已收进 chapterFooter 内部。
                    chapterFooter
                }
                .frame(maxWidth: .infinity)
                .background(alignment: .topLeading) {
                    // 零尺寸探针：只用来找到外层 UIScrollView，把点击识别器
                    // 装到滚动视图上（见 ComicTapGesture.swift）。
                    ComicScrollTapBridge(guardState: scrollGuard, onTap: onTap)
                        .frame(width: 1, height: 1)
                        .allowsHitTesting(false)
                }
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
    ///
    /// 有下一话时**整体高度压到 0**：footer 只要存在，里面的
    /// `ProgressView` + 文字就自带几十点高度，会拖出一段空白，
    /// 破坏「图片连续到屏幕底部」的效果。这里用一个零高度视图承载
    /// `onAppear`（自动续章的触发点），视觉上不占任何空间。
    @ViewBuilder
    private var chapterFooter: some View {
        if vm.hasNextChapter {
            // 零高度触发器：仍然会 onAppear，但不参与布局。
            Color.clear
                .frame(height: 0)
                .onAppear {
                    guard visibleIndex >= vm.imageURLs.count - 1 else { return }
                    Task { await vm.autoAdvanceToNextChapterIfNeeded() }
                }
        } else {
            Text("已经是最后一话")
                .font(.system(size: 12))
                .foregroundStyle(.white.opacity(0.45))
                .frame(maxWidth: .infinity)
                .padding(.vertical, 24)
        }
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
    /// 滚动保护：滚动中与停止后 300ms 内的点击不切换工具栏。
    let scrollGuard: ComicScrollGuard
    /// 有效的单击（非滑动、非长按、非双指）才切换工具栏。
    let onTap: () -> Void

    /// 分页滚动当前停靠的页（与 vm.currentImage 双向同步）。
    @State private var scrolledID: Int?

    var body: some View {
        ScrollView(horizontal ? .horizontal : .vertical, showsIndicators: false) {
            if horizontal {
                LazyHStack(spacing: 0) {
                    pages
                }
                .background(alignment: .topLeading) {
                    ComicScrollTapBridge(guardState: scrollGuard, onTap: onTap)
                        .frame(width: 1, height: 1)
                        .allowsHitTesting(false)
                }
                .scrollTargetLayout()
            } else {
                LazyVStack(spacing: 0) {
                    pages
                }
                .background(alignment: .topLeading) {
                    ComicScrollTapBridge(guardState: scrollGuard, onTap: onTap)
                        .frame(width: 1, height: 1)
                        .allowsHitTesting(false)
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
                          headers: vm.imageHeaders[url],
                          imageDecodeRule: vm.imageDecodeRule,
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
