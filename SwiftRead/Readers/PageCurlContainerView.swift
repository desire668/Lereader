import SwiftUI
import UIKit
import os.log

/// 仿真翻页（pageCurl）：系统 `UIPageViewController` 的 SwiftUI 桥接。
///
/// ## 为什么用原生
/// pageCurl 内核就是 Apple Books 同源的实现：真实纸张卷曲、动态光影、
/// 正反面纹理、边缘回弹全部由系统渲染，并自动获得 ProMotion 与辅助特性。
/// 开源 Metal 方案不引入（GMPageCurl 无许可证且停更、XBPageCurl 是已废弃的
/// OpenGL ES 2.0），仅作算法印证。
///
/// ## 交互契约（本模块最容易改坏的地方，逐条都是历史故障）
/// - 拖动：完全由 UIPageViewController 内置手势负责，任何时候可用，与工具栏
///   显隐无关。**禁止在 SwiftUI 层叠加全屏透明 tap 层**——它会吃掉系统 pan。
/// - 点按：tap 挂在 `UIPageViewController.view` 上（单一实例，不随页面宿主
///   重建而丢失），空白区与正文区都走同一个九宫格分发器；正文 `PageTextView`
///   的 tap 也转发到同一分发器（两者互斥，一次触摸只有一个动作）。
/// - 正文专属交互优先：命中正文插图时 tap 不开始（shouldBegin），交给
///   `PageTextView` 打开图片预览；工具栏按钮（UIControl）不接收。
/// - 页码：VM 是唯一事实源。手势翻页用同步轻量提交（`commitUserTurn`），
///   无 await 挂起点，不会与显示状态竞争；程序化导航（单击翻页/目录跳转）
///   用 `animated: true` 播放真实卷曲动画。
struct PageCurlContainerView: UIViewControllerRepresentable {
    @ObservedObject var vm: ReaderViewModel
    let availableSize: CGSize
    let contentInsets: EdgeInsets
    let onNoteRequest: (NSRange, String) -> Void
    let onPurifyRequest: (String) -> Void
    let onSelectionMenuRequest: (String, NSRange, CGRect?, Bool) -> Void
    let onSelectionMenuDismiss: () -> Void
    let onImageTap: (ReaderImagePreview, CGRect) -> Void
    let onCommentTap: (ParagraphCommentMarker) -> Void
    /// 点按分发：坐标为容器（整页）坐标，容器层按 tapZones 求值。
    let onTapAction: (CGPoint) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeUIViewController(context: Context) -> UIPageViewController {
        let controller = UIPageViewController(transitionStyle: .pageCurl,
                                              navigationOrientation: .horizontal)
        controller.dataSource = context.coordinator
        controller.delegate = context.coordinator
        controller.view.backgroundColor = UIColor(vm.theme.background)
        let first = context.coordinator.buildHost(for: vm.currentSnapshot)
        controller.setViewControllers([first].compactMap { $0 }, direction: .forward, animated: false)
        context.coordinator.installTap(on: controller)
        Self.disableBuiltInTap(on: controller)
        return controller
    }

    /// 关掉 pageCurl 内置的「点按边缘翻页」识别器。
    ///
    /// `UIPageViewController`（pageCurl）在 `_UIPageViewControllerContentView` 上
    /// 自带一个 `UITapGestureRecognizer`：点左半屏翻上一页、右半屏翻下一页，
    /// 完全按点击位置决定方向。它会绕开九宫格配置（左侧设成下一页也照样翻
    /// 上一页），并且和我们的程序化翻页抢同一次点击——这正是「九宫格设置无效」
    /// 的原因。九宫格是本模式唯一的点按入口，因此只禁用这个内置 tap；
    /// 拖动手势（pan）保持系统原样，卷曲与回弹不受影响。
    static func disableBuiltInTap(on controller: UIPageViewController) {
        for gesture in controller.gestureRecognizers
        where gesture is UITapGestureRecognizer && gesture.isEnabled {
            gesture.isEnabled = false
        }
    }

    func updateUIViewController(_ controller: UIPageViewController, context: Context) {
        context.coordinator.parent = self
        controller.view.backgroundColor = UIColor(vm.theme.background)
        // 翻页过程中系统可能重建内部视图，这里兜底确保内置 tap 始终关闭。
        Self.disableBuiltInTap(on: controller)
        context.coordinator.syncFromViewModel(controller)
    }

    // MARK: - Coordinator

    final class Coordinator: NSObject, UIPageViewControllerDataSource, UIPageViewControllerDelegate {
        var parent: PageCurlContainerView
        /// 已下发但尚未落地的程序化目标页。
        ///
        /// 不能用布尔锁 + completion 回调：pageCurl 模式下
        /// `setViewControllers(_:direction:animated:completion:)` 的 completion
        /// **不保证回调**（实测连续两次后回调丢失，锁永久卡死，之后所有单击
        /// 翻页只改 VM 不动画面）。这里改为记录在途目标，靠「系统已追上」
        /// 与看门狗两处释放，任何一条路径都能恢复。
        private var inFlightTarget: (chapter: Int, page: Int)?
        private var inFlightToken = 0

        init(_ parent: PageCurlContainerView) {
            self.parent = parent
        }

        private var vm: ReaderViewModel { parent.vm }

        // MARK: 页面构建

        func buildHost(for snapshot: PageSnapshot?) -> CurlPageHost? {
            guard let snapshot else { return nil }
            return CurlPageHost(snapshot: snapshot,
                                vm: vm,
                                availableSize: parent.availableSize,
                                contentInsets: parent.contentInsets,
                                onTapAction: parent.onTapAction,
                                onNoteRequest: parent.onNoteRequest,
                                onPurifyRequest: parent.onPurifyRequest,
                                onSelectionMenuRequest: parent.onSelectionMenuRequest,
                                onSelectionMenuDismiss: parent.onSelectionMenuDismiss,
                                onImageTap: parent.onImageTap,
                                onCommentTap: parent.onCommentTap)
        }

        // MARK: UIPageViewControllerDataSource

        func pageViewController(_ pageViewController: UIPageViewController,
                                viewControllerBefore viewController: UIViewController) -> UIViewController? {
            guard let host = viewController as? CurlPageHost else { return nil }
            let s = host.snapshot
            if s.pageIndex > 0 {
                return buildHost(for: vm.snapshot(forChapter: s.chapterIndex,
                                                  page: s.pageIndex - 1))
            }
            // 章节第一页：向前是上一章最后一页（需已就绪，不触发排版）。
            guard s.chapterIndex > 0,
                  let count = vm.pageCount(forChapter: s.chapterIndex - 1),
                  count > 0 else { return nil }
            return buildHost(for: vm.snapshot(forChapter: s.chapterIndex - 1,
                                              page: count - 1))
        }

        func pageViewController(_ pageViewController: UIPageViewController,
                                viewControllerAfter viewController: UIViewController) -> UIViewController? {
            guard let host = viewController as? CurlPageHost else { return nil }
            let s = host.snapshot
            if s.pageIndex + 1 < s.pageCount {
                return buildHost(for: vm.snapshot(forChapter: s.chapterIndex,
                                                  page: s.pageIndex + 1))
            }
            guard s.chapterIndex + 1 < vm.chapters.count,
                  let count = vm.pageCount(forChapter: s.chapterIndex + 1),
                  count > 0 else { return nil }
            return buildHost(for: vm.snapshot(forChapter: s.chapterIndex + 1,
                                              page: 0))
        }

        // MARK: UIPageViewControllerDelegate

        func pageViewController(_ pageViewController: UIPageViewController,
                                didFinishAnimating finished: Bool,
                                previousViewControllers: [UIViewController],
                                transitionCompleted completed: Bool) {
            // 用户手势翻页结束：在途标记一律作废（画面已被用户接管）。
            inFlightTarget = nil
            // 只有真正完成才提交；取消时页码、进度、快照全部保持原状。
            guard finished, completed else { return }
            guard let host = pageViewController.viewControllers?.first as? CurlPageHost else { return }
            let s = host.snapshot
            Logger(subsystem: "com.swiftread.app", category: "PageCurl")
                .info("user turn finished: \(s.chapterIndex, privacy: .public)/\(s.pageIndex, privacy: .public) vm=\(self.vm.currentChapter, privacy: .public)/\(self.vm.currentPage, privacy: .public)")
            // 同步原子提交：页面已由数据源确认就绪，不需要异步准备。
            vm.commitUserTurn(chapter: s.chapterIndex, page: s.pageIndex)
        }

        // MARK: VM → UI 同步

        /// VM 页码变化后跳到对应页（单击翻页、目录跳转、搜索定位、设置重排）。
        /// 使用 `animated: true`，让程序化翻页同样播放真实卷曲动画。
        func syncFromViewModel(_ controller: UIPageViewController) {
            guard let current = vm.currentSnapshot else { return }
            let visible = controller.viewControllers?.first as? CurlPageHost
            if let visible,
               visible.snapshot.chapterIndex == current.chapterIndex,
               visible.snapshot.pageIndex == current.pageIndex {
                inFlightTarget = nil // 系统已追上，释放所有在途标记
                // 同一页但内容版本变了（字号/行距/主题/高亮/净化改动）：
                // 直接换页不播动画，避免「原地卷一下」。
                if visible.snapshot.version != current.version,
                   let host = buildHost(for: current) {
                    controller.setViewControllers([host], direction: .forward, animated: false)
                }
                return
            }
            let target = (current.chapterIndex, current.pageIndex)
            if let inFlightTarget, inFlightTarget == target {
                return // 同一目标正在播放卷曲，不要重复下发打断它
            }
            let direction: UIPageViewController.NavigationDirection
            if let visible {
                let v = visible.snapshot
                direction = target > (v.chapterIndex, v.pageIndex) ? .forward : .reverse
            } else {
                direction = .forward
            }
            guard let host = buildHost(for: current) else { return }
            inFlightTarget = target
            inFlightToken &+= 1
            let token = inFlightToken
            Logger(subsystem: "com.swiftread.app", category: "PageCurl")
                .info("programmatic turn: \(current.chapterIndex, privacy: .public)/\(current.pageIndex, privacy: .public) dir=\(direction == .forward ? "fwd" : "rev", privacy: .public)")
            // 之前没有任何可见页（章节排版失败 / 首次加载后占位页消失）：直接落位，
            // 不要从空白页卷一次。
            controller.setViewControllers([host], direction: direction, animated: visible != nil)
            // 看门狗：completion 可能不来，超时后释放在途标记并追平一次。
            // 系统正常追上时上面那条分支会先清空标记，这里随即空转。
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.75) { [weak self, weak controller] in
                guard let self, let controller, self.inFlightToken == token else { return }
                self.inFlightTarget = nil
                self.syncFromViewModel(controller)
            }
        }

        // MARK: 点按手势（单一实例，挂在 UIPageViewController.view）

        func installTap(on controller: UIPageViewController) {
            let tap = UITapGestureRecognizer(target: self, action: #selector(handleTap(_:)))
            tap.cancelsTouchesInView = false
            tap.delegate = self
            controller.view.addGestureRecognizer(tap)
        }

        @objc private func handleTap(_ gesture: UITapGestureRecognizer) {
            guard let view = gesture.view else { return }
            parent.onTapAction(gesture.location(in: view))
        }
    }
}

extension PageCurlContainerView.Coordinator: UIGestureRecognizerDelegate {
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        // 系统 pageCurl pan 与其它 tap 都与本 tap 互斥：否则「单击 + 微小位移」
        // 会同时翻页（双翻），插图点击会双动作。长按选文允许并行。
        if other is UIPanGestureRecognizer { return false }
        if other is UITapGestureRecognizer { return false }
        return true
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldReceive touch: UITouch) -> Bool {
        // 一次触摸只能有一个点按拥有者，否则同一次点击会被分发两遍：
        // 中间区域「开了又立刻关」（工具栏永远看不见）、左右区域一次翻两页。
        // - 正文 UITextView：PageTextView 的 tap（插图预览 / 收起选区 /
        //   九宫格分发，见 CurlPageHost.onTap），本 tap 不接收
        // - 控件（工具栏按钮等）：控件自身处理
        // 其余区域（页边距、页眉页脚、背景）才由本 tap 走九宫格。
        var responder: UIResponder? = touch.view
        while let current = responder {
            if current is UITextView || current is UIControl { return false }
            responder = current.next
        }
        return true
    }
}

/// 单页宿主：把 SwiftUI 的 PageUnitView 装进 UIPageViewController 需要的 UIViewController。
///
/// 背景不透明：pageCurl 会对 child 做投影，透明背景会让系统阴影打在空矩形上
/// 形成异常黑边；页面内容自带 ThemeBackgroundView，同色叠加无视觉差异。
///
/// 点按不在本视图挂手势——统一由 Coordinator 挂在 UIPageViewController.view 上，
/// 单一实例，不随页面重建丢失。
final class CurlPageHost: UIViewController {
    let snapshot: PageSnapshot
    private let vm: ReaderViewModel
    private let availableSize: CGSize
    private let contentInsets: EdgeInsets
    private let onTapAction: (CGPoint) -> Void
    private let onNoteRequest: (NSRange, String) -> Void
    private let onPurifyRequest: (String) -> Void
    private let onSelectionMenuRequest: (String, NSRange, CGRect?, Bool) -> Void
    private let onSelectionMenuDismiss: () -> Void
    private let onImageTap: (ReaderImagePreview, CGRect) -> Void
    private let onCommentTap: (ParagraphCommentMarker) -> Void
    private var host: UIHostingController<AnyView>?

    init(snapshot: PageSnapshot,
         vm: ReaderViewModel,
         availableSize: CGSize,
         contentInsets: EdgeInsets,
         onTapAction: @escaping (CGPoint) -> Void,
         onNoteRequest: @escaping (NSRange, String) -> Void,
         onPurifyRequest: @escaping (String) -> Void,
         onSelectionMenuRequest: @escaping (String, NSRange, CGRect?, Bool) -> Void,
         onSelectionMenuDismiss: @escaping () -> Void,
         onImageTap: @escaping (ReaderImagePreview, CGRect) -> Void,
         onCommentTap: @escaping (ParagraphCommentMarker) -> Void) {
        self.snapshot = snapshot
        self.vm = vm
        self.availableSize = availableSize
        self.contentInsets = contentInsets
        self.onTapAction = onTapAction
        self.onNoteRequest = onNoteRequest
        self.onPurifyRequest = onPurifyRequest
        self.onSelectionMenuRequest = onSelectionMenuRequest
        self.onSelectionMenuDismiss = onSelectionMenuDismiss
        self.onImageTap = onImageTap
        self.onCommentTap = onCommentTap
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = UIColor(vm.theme.background)
        install()
    }

    override func viewWillTransition(to size: CGSize, with coordinator: UIViewControllerTransitionCoordinator) {
        super.viewWillTransition(to: size, with: coordinator)
        coordinator.animate(alongsideTransition: nil) { [weak self] _ in
            self?.install()
        }
    }

    /// 正文 UITextView（PageUnitView 内唯一一个）。
    func bodyTextView() -> UITextView? {
        Self.firstTextView(in: view)
    }

    private static func firstTextView(in root: UIView) -> UITextView? {
        if let textView = root as? UITextView { return textView }
        for child in root.subviews {
            if let found = firstTextView(in: child) { return found }
        }
        return nil
    }

    private func install() {
        host?.view.removeFromSuperview()
        host = nil
        let snapshot = self.snapshot
        let onNoteRequest = self.onNoteRequest
        let onSelectionMenuDismiss = self.onSelectionMenuDismiss
        let unit = PageUnitView(snapshot: snapshot,
                                settings: vm.settings,
                                theme: vm.theme,
                                bookTitle: vm.book.title,
                                author: vm.book.author,
                                pageSize: vm.pageSize,
                                containerSize: availableSize,
                                contentInsets: contentInsets,
                                headerHeight: vm.headerHeight,
                                footerHeight: vm.footerHeight,
                                onTap: { [weak self] point, _ in
                                    // 正文 tap 与容器 tap 走同一分发器：
                                    // 互斥保证单动作，双路径保证正文无死区。
                                    self?.forwardTap(fromBodyPoint: point)
                                },
                                onNote: { range in
                                    let text = (snapshot.attributed.string as NSString)
                                        .substring(with: range)
                                    onNoteRequest(range, text)
                                },
                                onPurify: { [onPurifyRequest] text in onPurifyRequest(text) },
                                onMenuRequest: { [onSelectionMenuRequest] text, range, anchor in
                                    onSelectionMenuRequest(text, range, anchor, true)
                                },
                                onMenuDismiss: onSelectionMenuDismiss,
                                onSelectionChanged: { active in
                                    if !active { onSelectionMenuDismiss() }
                                },
                                onChromeTap: {
                                    // 页眉 / 页脚区域由宿主 tap 统一分发（九宫格语义），
                                    // 这里不再另发一次，否则一次点击会被处理两遍。
                                },
                                onImageTap: onImageTap,
                                onCommentTap: onCommentTap)
        let hosting = UIHostingController(rootView: AnyView(unit))
        hosting.view.backgroundColor = UIColor(vm.theme.background)
        hosting.sizingOptions = []
        // 页面安全区由 PageUnitView 的 contentInsets 手动处理。
        // 宿主若再参与安全区布局，SwiftUI 会把整页上移（横屏底部安全区 20pt → 上移 10pt），
        // 页眉被顶出屏幕，表现为顶部页眉只显示下半截。
        hosting.safeAreaRegions = []
        addChild(hosting)
        view.addSubview(hosting.view)
        hosting.view.frame = view.bounds
        hosting.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        hosting.didMove(toParent: self)
        self.host = hosting
    }

    /// 正文 tap 的坐标在 textView 内，换算到容器坐标后走同一分发器。
    private func forwardTap(fromBodyPoint point: CGPoint) {
        guard vm.currentSnapshot != nil else { return }
        let containerPoint: CGPoint
        if let textView = bodyTextView() {
            containerPoint = view.convert(point, from: textView)
        } else {
            containerPoint = point
        }
        onTapAction(containerPoint)
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        host?.view.frame = view.bounds
    }
}
