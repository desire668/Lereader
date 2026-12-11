import SwiftUI
import UIKit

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
                    .gesture(zoomGesture)
                    .simultaneousGesture(panGesture)
                    .onTapGesture(count: 2) { toggleZoom() }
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

    private var panGesture: some Gesture {
        DragGesture()
            .onChanged { value in
                // 只有放大后才接管拖动，否则让外层滚动/翻页处理。
                guard scale > 1.01 else { return }
                offset = CGSize(width: lastOffset.width + value.translation.width,
                                height: lastOffset.height + value.translation.height)
            }
            .onEnded { _ in
                guard scale > 1.01 else { return }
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
            // 同步读内存缓存：命中时首帧直接出图，不闪占位。
            if let cached = ComicImageLoader.shared.cachedImage(for: url, chapterKey: chapterKey) {
                image = cached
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
        }
        .ignoresSafeArea()
    }

    private func ratio(for index: Int) -> Double {
        guard vm.imageURLs.count > 1 else { return 0 }
        return Double(index) / Double(vm.imageURLs.count - 1)
    }

    /// 章末：直接给「下一章」入口，读完长图不用再叫出工具栏。
    private var chapterFooter: some View {
        VStack(spacing: 12) {
            if vm.hasNextChapter {
                Button {
                    Task { await vm.goToNextChapter() }
                } label: {
                    Text("下一话")
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 28)
                        .padding(.vertical, 11)
                        .background(.white.opacity(0.14), in: Capsule())
                }
                .buttonStyle(.plain)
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
/// 两者都保留页码与单击翻页；缩放冲突由 `ComicPageView` 内部处理
/// （未放大时不拦截拖动，放大后接管）。
struct ComicPagedReader: View {
    @ObservedObject var vm: ComicReaderViewModel
    let horizontal: Bool
    let size: CGSize
    let insets: EdgeInsets

    var body: some View {
        TabView(selection: Binding(
            get: { vm.currentImage },
            set: { newValue in
                guard newValue != vm.currentImage else { return }
                Task { await vm.setImage(newValue) }
            }
        )) {
            ForEach(Array(vm.imageURLs.enumerated()), id: \.offset) { index, url in
                ComicPageView(url: url,
                              chapterKey: vm.chapterCacheKey,
                              sourceID: vm.link.sourceID,
                              referer: vm.link.bookURL.isEmpty ? vm.source.sourceURL : vm.link.bookURL,
                              displayWidth: size.width,
                              fitHeight: size.height - insets.top - insets.bottom,
                              isActive: abs(index - vm.currentImage) <= 1)
                    .tag(index)
            }
        }
        .tabViewStyle(.page(indexDisplayMode: .never))
        // 竖向翻页：旋转 TabView 是 SwiftUI 里最稳的竖向分页做法，
        // 比自绘 UIScrollView 更少手势冲突。
        .rotationEffect(horizontal ? .zero : .degrees(90))
        .frame(width: horizontal ? size.width : size.height,
               height: horizontal ? size.height : size.width)
        .rotationEffect(horizontal ? .zero : .degrees(-90))
        .frame(width: size.width, height: size.height)
        .ignoresSafeArea()
    }
}
