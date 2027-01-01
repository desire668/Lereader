import SwiftUI
import UIKit

// MARK: - 单击识别器

/// 只把「单指、位移 ≤ 12pt、时长 ≤ 350ms」的触摸当成单击。
///
/// 直接继承 `UIGestureRecognizer` 而不用 SwiftUI `TapGesture`：
/// 位移与时长由 `ComicTapTracker` 自己判定；双指（缩放）、长按、拖动
/// 在识别阶段就失败，不会再走到工具栏切换。
final class ComicTapGestureRecognizer: UIGestureRecognizer {
    private var tracker = ComicTapTracker()
    private var activeTouches = 0

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesBegan(touches, with: event)
        activeTouches += touches.count
        // 第二根手指落下（双指缩放）立即失败，不等手势结束。
        // 滚动中 / 惯性减速中按下也不开始点击判定。
        if let scrollView = view as? UIScrollView,
           scrollView.isDragging || scrollView.isDecelerating {
            tracker.invalidate()
            failIfPossible()
            return
        }
        guard state == .possible, activeTouches == 1, let touch = touches.first else {
            tracker.invalidate()
            failIfPossible()
            return
        }
        tracker.begin(at: touch.location(in: view),
                      time: touch.timestamp,
                      touchCount: activeTouches)
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesMoved(touches, with: event)
        guard state == .possible else { return }
        guard let touch = touches.first else {
            tracker.invalidate()
            failIfPossible()
            return
        }
        tracker.move(to: touch.location(in: view), time: touch.timestamp)
        if !tracker.isViable {
            failIfPossible()
        }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesEnded(touches, with: event)
        guard state == .possible else { return }
        let touchCount = activeTouches
        activeTouches -= touches.count
        guard let touch = touches.first else {
            tracker.invalidate()
            failIfPossible()
            return
        }
        if let scrollView = view as? UIScrollView,
           scrollView.isDragging || scrollView.isDecelerating {
            tracker.invalidate()
            failIfPossible()
            return
        }
        if tracker.end(at: touch.location(in: view),
                       time: touch.timestamp,
                       touchCount: touchCount),
           activeTouches == 0 {
            state = .recognized
        } else {
            failIfPossible()
        }
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesCancelled(touches, with: event)
        tracker.invalidate()
        failIfPossible()
    }

    override func reset() {
        super.reset()
        tracker.invalidate()
        activeTouches = 0
    }

    private func failIfPossible() {
        if state == .possible {
            state = .failed
        }
    }
}

// MARK: - 桥接

/// 把「单击切换工具栏」接到滚动视图上的桥。
///
/// 视图放在 ScrollView 内容里（零尺寸、不可点击），在进入窗口时沿父视图
/// 找到外层 `UIScrollView`，把点击识别器装到它身上：
/// - 不再有覆盖内容层的 SwiftUI 全屏点击手势，上下滚动仍由系统 UIScrollView
///   接管，不抢手势、不用 `highPriorityGesture`；
/// - 内容偏移变化经 KVO 写入 `ComicScrollGuard`，滚动中与停止后 300ms 内的
///   点击一律不切换工具栏（含惯性减速阶段）。
struct ComicScrollTapBridge: UIViewRepresentable {
    let guardState: ComicScrollGuard
    let onTap: () -> Void
    /// 章首继续下拉超过阈值时回调（纵向模式用于衔接上一话）。
    var onPullDown: (() -> Void)? = nil
    /// 用户向下滚动到底部时回调（纵向模式用于衔接下一话）。
    var onReachBottom: (() -> Void)? = nil
    /// 切章定位等程序化滚动期间为 true：暂停到顶 / 到底续章判定，
    /// 避免把程序化定位当成用户滚到章尾，连续跳章或弹回原章。
    var isTriggerSuspended: Bool = false

    func makeCoordinator() -> Coordinator {
        Coordinator(guardState: guardState,
                    onTap: onTap,
                    onPullDown: onPullDown,
                    onReachBottom: onReachBottom,
                    isTriggerSuspended: isTriggerSuspended)
    }

    func makeUIView(context: Context) -> UIView {
        let view = ComicScrollProbeView()
        view.isUserInteractionEnabled = false
        let coordinator = context.coordinator
        view.onEnterWindow = { [weak view, weak coordinator] in
            guard let view, let coordinator else { return }
            if !coordinator.installIfNeeded(from: view) {
                // 入窗时 SwiftUI 层级可能还没补全，下一帧再补一次。
                DispatchQueue.main.async { [weak view, weak coordinator] in
                    guard let view else { return }
                    _ = coordinator?.installIfNeeded(from: view)
                }
            }
        }
        view.onLeaveWindow = { [weak coordinator] in
            coordinator?.uninstall()
        }
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        context.coordinator.onTap = onTap
        context.coordinator.onPullDown = onPullDown
        context.coordinator.onReachBottom = onReachBottom
        context.coordinator.isTriggerSuspended = isTriggerSuspended
        if let probe = uiView as? ComicScrollProbeView {
            _ = context.coordinator.installIfNeeded(from: probe)
        }
    }

    static func dismantleUIView(_ uiView: UIView, coordinator: Coordinator) {
        coordinator.uninstall()
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate, @unchecked Sendable {
        var onTap: () -> Void
        var onPullDown: (() -> Void)?
        var onReachBottom: (() -> Void)?
        var isTriggerSuspended: Bool {
            didSet {
                guard oldValue, !isTriggerSuspended else { return }
                // 定位刚结束时，旧偏移与定位后的偏移之间可能有一次大跳变；
                // 重置触发状态与基准偏移，只认之后真实的用户滚动。
                pullDownTriggered = false
                bottomTriggered = false
                lastContentOffsetY = scrollView?.contentOffset.y
            }
        }

        private let guardState: ComicScrollGuard
        private weak var scrollView: UIScrollView?
        private var tapRecognizer: ComicTapGestureRecognizer?
        private var offsetObservation: NSKeyValueObservation?
        private var pullDownTriggered = false
        private var bottomTriggered = false
        private var lastContentOffsetY: CGFloat?
        private let pullDownThreshold: CGFloat = 60

        init(guardState: ComicScrollGuard,
             onTap: @escaping () -> Void,
             onPullDown: (() -> Void)? = nil,
             onReachBottom: (() -> Void)? = nil,
             isTriggerSuspended: Bool = false) {
            self.guardState = guardState
            self.onTap = onTap
            self.onPullDown = onPullDown
            self.onReachBottom = onReachBottom
            self.isTriggerSuspended = isTriggerSuspended
        }

        /// 返回是否已装到滚动视图上。
        @discardableResult
        func installIfNeeded(from probe: ComicScrollProbeView) -> Bool {
            guard let target = probe.enclosingScrollView else { return false }
            if scrollView === target, tapRecognizer != nil { return true }
            install(on: target)
            return true
        }

        func uninstall() {
            offsetObservation?.invalidate()
            offsetObservation = nil
            pullDownTriggered = false
            bottomTriggered = false
            lastContentOffsetY = nil
            if let tapRecognizer, let scrollView {
                scrollView.removeGestureRecognizer(tapRecognizer)
            }
            tapRecognizer = nil
            scrollView = nil
            guardState.cancel()
        }

        private func install(on scrollView: UIScrollView) {
            uninstall()
            self.scrollView = scrollView

            let recognizer = ComicTapGestureRecognizer(target: self,
                                                       action: #selector(handleTap(_:)))
            recognizer.delegate = self
            // 不吞触摸：滚动、图片上的捏合、图片里的重试按钮都不受影响。
            recognizer.cancelsTouchesInView = false
            recognizer.delaysTouchesBegan = false
            recognizer.delaysTouchesEnded = false
            scrollView.addGestureRecognizer(recognizer)
            tapRecognizer = recognizer

            offsetObservation = scrollView.observe(\.contentOffset, options: [.new]) { [weak self, weak scrollView] _, _ in
                guard let self, let scrollView else { return }
                self.guardState.noteScrollActivity()
                let offsetY = scrollView.contentOffset.y
                let deltaY = self.lastContentOffsetY.map { offsetY - $0 } ?? 0
                self.lastContentOffsetY = offsetY
                let userScrolling = scrollView.isDragging || scrollView.isDecelerating
                guard !self.isTriggerSuspended else { return }
                // 顶部继续下拉：contentOffset.y + 顶部 inset 为负。
                let pull = scrollView.contentOffset.y + scrollView.adjustedContentInset.top
                if userScrolling, deltaY < 0, pull < -self.pullDownThreshold {
                    if !self.pullDownTriggered {
                        self.pullDownTriggered = true
                        self.onPullDown?()
                    }
                } else if pull > -10 {
                    self.pullDownTriggered = false
                }
                // 底部继续下滑：只有用户向下滚动（offset 增大）才续下一话；
                // 程序化定位到上一话末尾，或用户向上滑回上一话内容时不会误触发。
                let maxOffset = scrollView.contentSize.height
                    - scrollView.bounds.height
                    + scrollView.adjustedContentInset.bottom
                let bottomGap = maxOffset - offsetY
                if userScrolling, deltaY > 0, bottomGap <= 2 {
                    if !self.bottomTriggered {
                        self.bottomTriggered = true
                        self.onReachBottom?()
                    }
                } else if bottomGap > 80 {
                    self.bottomTriggered = false
                }
            }
        }

        @objc private func handleTap(_ recognizer: ComicTapGestureRecognizer) {
            // 滚动期间（含惯性减速）的触摸不算点击，工具栏状态保持不变。
            guard !guardState.isProtected else { return }
            onTap()
        }

        /// 与滚动 / 捏合 / 翻页并行识别：不抢占系统滚动手势。
        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
            true
        }
    }
}

// MARK: - 探针

/// 零尺寸探针：只用来沿父视图找到承载内容的 `UIScrollView`。
final class ComicScrollProbeView: UIView {
    var onEnterWindow: (() -> Void)?
    var onLeaveWindow: (() -> Void)?

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil {
            onLeaveWindow?()
        } else {
            onEnterWindow?()
        }
    }

    var enclosingScrollView: UIScrollView? {
        var ancestor = superview
        while let current = ancestor {
            if let scrollView = current as? UIScrollView { return scrollView }
            ancestor = current.superview
        }
        return nil
    }
}
