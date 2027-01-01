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

// MARK: - 缩放与拖动手势

/// 把 UIKit 捏合 + 单指拖动手势桥接进 SwiftUI，实现「以双指焦点为锚点缩放，
/// 放大后可单指拖动查看图片任意区域」。
///
/// 为什么不用 SwiftUI 手势：拿不到双指焦点，也无法在放大后接管单指拖动
/// 而不影响外层滚动。
///
/// 手势层与图片同尺寸（逐图挂载，不是全屏透明层），并与外层滚动手势并行识别：
/// - `cancelsTouchesInView = false`：不吞点击，工具栏照常响应；
/// - 双指捏合期间与放大状态下冻结外层 `UIScrollView` 的 `isScrollEnabled`：
///   捏合时页面不跟着上下跑，放大后单指拖动用来平移图片；
/// - 缩回 1 倍（或页面失活 / 销毁）立即恢复外层滚动。
private struct ComicZoomGestureOverlay: UIViewRepresentable {
    /// 当前是否放大（决定单指拖动是否接管、外层滚动是否冻结）。
    let isZoomed: Bool
    /// 读取最新缩放状态（手势开始时取基准）。
    let currentZoom: () -> ComicZoomState
    /// 缩放 / 拖动后的新状态。
    let onZoomChanged: (ComicZoomState) -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> UIView {
        let view = ComicZoomHostView(frame: .zero)
        view.backgroundColor = .clear
        view.isUserInteractionEnabled = true
        let coordinator = context.coordinator

        let pinch = UIPinchGestureRecognizer(target: coordinator,
                                             action: #selector(Coordinator.handlePinch(_:)))
        pinch.delegate = coordinator
        // 不取消触摸：双指之外的单击继续交给滚动视图上的工具栏点击识别器。
        pinch.cancelsTouchesInView = false
        pinch.delaysTouchesBegan = false
        pinch.delaysTouchesEnded = false
        view.addGestureRecognizer(pinch)
        coordinator.pinch = pinch

        let pan = UIPanGestureRecognizer(target: coordinator,
                                         action: #selector(Coordinator.handlePan(_:)))
        pan.delegate = coordinator
        // 单指拖动只在放大后接管，双指捏合仍归 pinch。
        pan.minimumNumberOfTouches = 1
        pan.maximumNumberOfTouches = 1
        pan.cancelsTouchesInView = false
        pan.delaysTouchesBegan = false
        pan.delaysTouchesEnded = false
        pan.isEnabled = isZoomed
        view.addGestureRecognizer(pan)
        coordinator.pan = pan

        coordinator.isZoomed = isZoomed
        coordinator.currentZoom = currentZoom
        coordinator.onZoomChanged = onZoomChanged
        view.onWindowChange = { [weak coordinator] inWindow in
            if inWindow {
                coordinator?.syncScrollSuspension()
            } else {
                coordinator?.cancelWithoutCallback()
            }
        }
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        let coordinator = context.coordinator
        coordinator.currentZoom = currentZoom
        coordinator.onZoomChanged = onZoomChanged
        coordinator.isZoomed = isZoomed
        coordinator.pan?.isEnabled = isZoomed
        coordinator.syncScrollSuspension()
    }

    static func dismantleUIView(_ uiView: UIView, coordinator: Coordinator) {
        coordinator.cancelWithoutCallback()
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        weak var pinch: UIPinchGestureRecognizer?
        weak var pan: UIPanGestureRecognizer?
        var isZoomed = false
        var currentZoom: () -> ComicZoomState = { .identity }
        var onZoomChanged: (ComicZoomState) -> Void = { _ in }

        private weak var scrollView: UIScrollView?
        private var scrollWasEnabled = true
        private var isPinching = false

        private var pinchBase = ComicZoomState.identity
        private var pinchBaseFocal: CGPoint = .zero
        private var panBase = ComicZoomState.identity
        private var gestureVisibleRect: CGRect = .zero

        @objc func handlePinch(_ recognizer: UIPinchGestureRecognizer) {
            guard let view = recognizer.view else { return }
            switch recognizer.state {
            case .began:
                isPinching = true
                suspendScroll()
                pinchBase = currentZoom()
                pinchBaseFocal = recognizer.location(in: view)
                gestureVisibleRect = visibleRect(in: view)
                applyPinch(recognizer, in: view)
            case .changed:
                applyPinch(recognizer, in: view)
            case .ended, .cancelled, .failed:
                finishPinch()
            default:
                break
            }
        }

        private func applyPinch(_ recognizer: UIPinchGestureRecognizer, in view: UIView) {
            let focal = recognizer.location(in: view)
            let scale = ComicZoomPolicy.clampedScale(pinchBase.scale * recognizer.scale)
            let offset = ComicZoomPolicy.zoomedOffset(base: pinchBase,
                                                      baseFocal: pinchBaseFocal,
                                                      scale: scale,
                                                      focal: focal,
                                                      contentSize: view.bounds.size,
                                                      visibleRect: gestureVisibleRect)
            onZoomChanged(ComicZoomState(scale: scale, offset: offset))
        }

        private func finishPinch() {
            guard isPinching else { return }
            isPinching = false
            // 轻微捏合不留在放大态，避免锁住外层滚动。
            if currentZoom().scale < ComicZoomPolicy.snapBackThreshold {
                onZoomChanged(.identity)
            }
            if !currentZoom().isZoomed {
                resumeScroll()
            }
        }

        @objc func handlePan(_ recognizer: UIPanGestureRecognizer) {
            guard let view = recognizer.view else { return }
            switch recognizer.state {
            case .began:
                guard currentZoom().isZoomed else { return }
                panBase = currentZoom()
                gestureVisibleRect = visibleRect(in: view)
            case .changed:
                guard panBase.isZoomed else { return }
                let translation = recognizer.translation(in: view)
                let delta = CGSize(width: translation.x, height: translation.y)
                let offset = ComicZoomPolicy.pannedOffset(baseOffset: panBase.offset,
                                                          translation: delta,
                                                          scale: panBase.scale,
                                                          contentSize: view.bounds.size,
                                                          visibleRect: gestureVisibleRect)
                onZoomChanged(ComicZoomState(scale: panBase.scale, offset: offset))
            default:
                break
            }
        }

        /// 页面被移除时只恢复滚动，不再回调 SwiftUI 状态（避免视图销毁期间改状态）。
        func cancelWithoutCallback() {
            isPinching = false
            resumeScroll()
        }

        /// 放大时冻结外层滚动，让单指拖动用于平移图片；恢复时原样还原。
        func syncScrollSuspension() {
            if isZoomed && !isPinching {
                suspendScroll()
            } else if !isZoomed && !isPinching {
                resumeScroll()
            }
        }

        /// 捏合 / 放大期间冻结外层滚动：只关闭 `isScrollEnabled`，
        /// 不替换手势、不改 contentOffset，结束后原样恢复。
        private func suspendScroll() {
            guard scrollView == nil, let view = pinch?.view ?? pan?.view else { return }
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

        /// 当前屏幕可见区域在图片视图坐标系里的矩形（长图只露出其中一段）。
        private func visibleRect(in view: UIView) -> CGRect {
            var ancestor = view.superview
            while let current = ancestor {
                if let scroll = current as? UIScrollView {
                    let rect = view.convert(scroll.bounds, from: scroll).intersection(view.bounds)
                    return rect.isNull || rect.isEmpty ? view.bounds : rect
                }
                ancestor = current.superview
            }
            return view.bounds
        }

        /// 与滚动/翻页手势并行：缩放与拖动不抢占系统滚动手势。
        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
            true
        }
    }
}

/// 手势层被 LazyVStack 回收时不一定走 `dismantleUIView`；
/// 视图一旦离开窗口就恢复外层滚动，避免 ScrollView 被永久锁住。
private final class ComicZoomHostView: UIView {
    var onWindowChange: ((Bool) -> Void)?

    override func didMoveToWindow() {
        super.didMoveToWindow()
        onWindowChange?(window != nil)
    }
}

// MARK: - 单张漫画页

/// 一张漫画图片：异步加载、占位、失败重试、双指缩放与放大后拖动。
///
/// 缩放实现要点：
/// - 缩放 / 拖动作用在图片本身（`scaleEffect` + `offset`），不改变布局尺寸，
///   因此纵向滚动不会因为放大而撑开内容高度、也不会把后续页面挤走；
/// - 以双指焦点为锚点缩放，放大后单指拖动可查看图片任意区域；
/// - 缩放保持到页面失活、切换图片或缩回 1 倍，不持久化；
/// - 双击不触发缩放，单击仍按原规则由外层切换工具栏。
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
    /// 当前 `image` 对应的地址，避免章节/刷新后沿用上一张图的状态。
    @State private var loadedURL: String?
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

    // 缩放状态：不持久化、不记忆；放大后保持，直到页面失活或缩回 1 倍。
    @State private var zoom = ComicZoomState.identity

    init(url: String,
         chapterKey: String,
         sourceID: UUID?,
         referer: String?,
         headers: [String: String]? = nil,
         imageDecodeRule: String = "",
         displayWidth: CGFloat,
         fitHeight: CGFloat? = nil,
         isActive: Bool = true) {
        self.url = url
        self.chapterKey = chapterKey
        self.sourceID = sourceID
        self.referer = referer
        self.headers = headers
        self.imageDecodeRule = imageDecodeRule
        self.displayWidth = displayWidth
        self.fitHeight = fitHeight
        self.isActive = isActive
        // 阅读器在进入章节时已把当前图读入内存；这里同步取一次，
        // 让首帧直接显示图片，而不是先渲染占位再由 .task 替换。
        if let cached = ComicImageLoader.shared.cachedImage(for: url, chapterKey: chapterKey) {
            _image = State(initialValue: cached)
            _loadedURL = State(initialValue: url)
        }
    }

    var body: some View {
        ZStack {
            Color.black

            if let image {
                let size = Self.displaySize(image: image,
                                            width: displayWidth,
                                            fitHeight: fitHeight)
                ZStack {
                    Image(uiImage: image)
                        .resizable()
                        .interpolation(.high)
                        .frame(width: size.width, height: size.height)
                        // 图片本身不参与命中测试：双指与拖动由下方的缩放层接收，
                        // 单击仍由滚动视图上的点击识别器处理（识别器在祖先视图上）。
                        .allowsHitTesting(false)
                        // 缩放 / 拖动只作用于当前这张图片，且不参与布局。
                        .scaleEffect(zoom.scale, anchor: .center)
                        .offset(x: zoom.offset.width, y: zoom.offset.height)
                }
                // 布局尺寸固定为图片未缩放时的尺寸；手势层挂在 ZStack 上，
                // 不随缩放 / 位移变化，双指与拖动始终落在原图片区域上。
                .frame(width: size.width, height: size.height)
                .background {
                    ComicZoomGestureOverlay(
                        isZoomed: zoom.isZoomed,
                        currentZoom: { zoom },
                        onZoomChanged: { zoom = $0 }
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
            if loadedURL != url {
                image = nil
                loadedURL = nil
                failed = false
                failureText = nil
            }
            await load()
        }
        .onChange(of: isActive) { _, active in
            if !active { resetZoom() }
        }
        .onChange(of: url) { _, _ in
            resetZoom()
        }
        // 放大后的图片会超出原布局范围：抬高层级，避免被相邻页的黑色底遮住。
        .zIndex(zoom.isZoomed ? 1 : 0)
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

    /// 回到 1 倍并清除位移。只改缩放状态，不触发图片重新加载或布局重排。
    private func resetZoom() {
        guard zoom != .identity else { return }
        zoom = .identity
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
                loadedURL = url
                failed = false
                failureText = nil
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
                loadedURL = url
                failed = false
                failureText = nil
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
            loadedURL = url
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
    /// 本章是否正在定位滚动位置。
    ///
    /// 切章瞬间 LazyVStack 可能按上一章的旧偏移先创建末尾几张页面并触发
    /// `onAppear`；若此时回写进度，就会把「翻到下一话」误记成停在最后几张。
    /// 定位完成前忽略页面的 `onAppear` 回写与到顶 / 到底续章触发。
    @State private var isPositioning = true
    /// 已定位完成的章节缓存键；nil 表示当前视图实例还没有定位过。
    @State private var positionedChapterKey: String?

    var body: some View {
        ScrollViewReader { proxy in
            let chapter = vm.currentChapter
            let chapterKey = vm.chapterCacheKey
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
                                guard !isPositioning,
                                      positionedChapterKey == chapterKey else { return }
                                // LazyVStack 里出现的项即进入可视区域附近：
                                // 以「出现的最靠后的项」作为当前页，滚动时能持续跟进。
                                if index >= visibleIndex {
                                    visibleIndex = index
                                    vm.updateVerticalProgress(chapter: chapter,
                                                              imageIndex: index,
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
                    ComicScrollTapBridge(guardState: scrollGuard,
                                         onTap: onTap,
                                         onPullDown: {
                                             guard vm.currentChapter == chapter,
                                                   vm.hasPreviousChapter else { return }
                                             Task {
                                                 await vm.autoAdvanceToPreviousChapterIfNeeded(from: chapter)
                                             }
                                         },
                                         onReachBottom: {
                                             guard vm.currentChapter == chapter,
                                                   vm.hasNextChapter else { return }
                                             Task {
                                                 await vm.autoAdvanceToNextChapterIfNeeded(from: chapter)
                                             }
                                         },
                                         isTriggerSuspended: isPositioning
                                             || positionedChapterKey != chapterKey)
                        .frame(width: 1, height: 1)
                        .allowsHitTesting(false)
                }
            }
            .onAppear {
                positionIfNeeded(proxy, chapterKey: chapterKey)
            }
            .onChange(of: chapterKey) { _, newKey in
                positionIfNeeded(proxy, chapterKey: newKey)
            }
            .onChange(of: vm.currentImage) { _, newValue in
                guard !isPositioning, positionedChapterKey == chapterKey else { return }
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

    /// 把滚动位置定位到本章应有的图片：新章开头（自动续话）是第 0 张，
    /// 回上一话是最后一张，重开书籍则是上次读到的位置。
    ///
    /// 即使目标是第 0 张也要显式滚动一次：切章后滚动视图可能仍停在上一章的
    /// 旧偏移上，跳过 scrollTo 会直接落到新章末尾几张。
    private func positionIfNeeded(_ proxy: ScrollViewProxy, chapterKey: String) {
        guard positionedChapterKey != chapterKey else { return }
        isPositioning = true
        let target = max(vm.currentImage, 0)
        visibleIndex = target
        DispatchQueue.main.async {
            proxy.scrollTo(target, anchor: .top)
            // 等布局与滚动回调落定后再放行进度回写与续章触发。
            DispatchQueue.main.async {
                positionedChapterKey = chapterKey
                isPositioning = false
            }
        }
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
            // 零高度占位：续章由滚动视图在用户真正滑到底部时触发，
            // 不能在 onAppear 触发——回上一话时定位到末尾会立刻被误判成读到底。
            Color.clear.frame(height: 0)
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
        let chapter = vm.currentChapter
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
            // 前导哨兵页（索引 == -1）：滑到第一张之前，自动回上一话末尾。
            if newValue < 0 {
                scrolledID = vm.currentImage
                Task { await vm.autoAdvanceToPreviousChapterIfNeeded(from: chapter) }
                return
            }
            // 尾部哨兵页（索引 == 图片数）：用户滑过最后一张，自动进下一话。
            if newValue >= vm.imageURLs.count {
                scrolledID = vm.currentImage
                Task { await vm.autoAdvanceToNextChapterIfNeeded(from: chapter) }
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
        // 前导哨兵：让「滑到第一张之前」成为一个可停靠的页位，衔接上一话。
        if vm.hasPreviousChapter {
            VStack(spacing: 12) {
                ProgressView()
                Text("正在加载上一话…")
                    .font(.system(size: 12))
                    .foregroundStyle(.white.opacity(0.6))
            }
            .frame(width: size.width, height: size.height)
            .id(-1)
        }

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
