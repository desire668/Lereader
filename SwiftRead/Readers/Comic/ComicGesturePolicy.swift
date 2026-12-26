import Foundation
import CoreGraphics

// MARK: - 判定参数

/// 漫画阅读器的点击判定参数。
///
/// 集中在这里方便真机调参：阈值只决定「这一次触摸算不算单击」，
/// 不参与滚动、缩放与图片布局。
enum ComicGestureTuning {
    /// 单击允许的最大位移（pt）：超过即判为滑动，不切换工具栏。
    static let tapMaximumMovement: CGFloat = 12
    /// 单击允许的最长按压时间（秒）：超过即判为长按，不切换工具栏。
    static let tapMaximumDuration: TimeInterval = 0.35
    /// 滚动停止后继续保持保护的时长（秒）：覆盖惯性减速与快速连续滑动。
    static let scrollProtectionReleaseDelay: TimeInterval = 0.3
}

// MARK: - 单击判定

/// 一次触摸序列能否算作单击（纯逻辑，离线可测）。
enum ComicTapPolicy {
    static func isValidTap(movement: CGFloat,
                           duration: TimeInterval,
                           touchCount: Int) -> Bool {
        guard touchCount == 1,
              movement.isFinite, duration.isFinite,
              duration >= 0 else { return false }
        return movement <= ComicGestureTuning.tapMaximumMovement
            && duration <= ComicGestureTuning.tapMaximumDuration
    }
}

/// 一次触摸序列的点击状态机：开始 / 移动 / 结束三步都做阈值校验，
/// 任一步越界立即失效，之后的移动与结束都不会再被判成单击。
struct ComicTapTracker {
    private(set) var isViable = false
    private var startPoint: CGPoint = .zero
    private var startTime: TimeInterval = 0

    mutating func begin(at point: CGPoint, time: TimeInterval, touchCount: Int = 1) {
        startPoint = point
        startTime = time
        isViable = touchCount == 1
    }

    mutating func move(to point: CGPoint, time: TimeInterval) {
        guard isViable else { return }
        if !isWithinLimits(to: point, time: time) {
            isViable = false
        }
    }

    /// 返回 true 表示这是一次有效单击。
    mutating func end(at point: CGPoint, time: TimeInterval, touchCount: Int = 1) -> Bool {
        defer { isViable = false }
        guard isViable, touchCount == 1 else { return false }
        return isWithinLimits(to: point, time: time)
    }

    mutating func invalidate() {
        isViable = false
    }

    private func isWithinLimits(to point: CGPoint, time: TimeInterval) -> Bool {
        let dx = point.x - startPoint.x
        let dy = point.y - startPoint.y
        let movement = (dx * dx + dy * dy).squareRoot()
        return ComicTapPolicy.isValidTap(movement: movement,
                                         duration: time - startTime,
                                         touchCount: 1)
    }
}

// MARK: - 滚动保护

/// 滚动保护状态。
///
/// 一个阅读器只用一个实例：`ComicScrollTapBridge` 在滚动时写入，
/// 点击识别器与工具栏自动隐藏逻辑读取，避免各处各建一套计时器。
///
/// 保护期是「最后一次滚动时间 + 延迟」的时间戳窗口，读取时按当前时间计算：
/// 滚动期间不需要任何计时任务；只有工具栏自动隐藏被滚动推迟时，
/// 才挂一个等待任务，滚动再次发生会取消旧任务并重新计时。
final class ComicScrollGuard: @unchecked Sendable {
    private let releaseDelay: TimeInterval
    private let clock: () -> TimeInterval
    /// 最后一次内容偏移变化的时间。
    private var lastActivity: TimeInterval = -.infinity
    /// 保护轮次：只有当前轮次的等待任务才允许解除保护。
    private var generation = 0
    private var releaseTask: Task<Void, Never>?

    /// 是否处于滚动保护期（滚动中，或滚动停止后不足 `releaseDelay`）。
    var isProtected: Bool {
        clock() - lastActivity < releaseDelay
    }

    /// 滚动期间被推迟的动作（工具栏自动隐藏），保护解除后补做一次。
    var onSettle: (() -> Void)? {
        didSet {
            guard onSettle != nil else {
                releaseTask?.cancel()
                releaseTask = nil
                return
            }
            scheduleSettleIfNeeded()
        }
    }

    init(releaseDelay: TimeInterval = ComicGestureTuning.scrollProtectionReleaseDelay,
         clock: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.releaseDelay = releaseDelay
        self.clock = clock
    }

    /// 内容偏移变化时调用：进入保护，并把解除时间推到「最后一次滚动 + 延迟」。
    /// 没有待执行的自动隐藏时只更新时间戳，不创建任何任务。
    func noteScrollActivity() {
        lastActivity = clock()
        generation &+= 1
        scheduleSettleIfNeeded()
    }

    /// 视图销毁或换阅读模式时复位：旧任务不得解除新一轮滚动的保护。
    func cancel() {
        generation &+= 1
        releaseTask?.cancel()
        releaseTask = nil
        lastActivity = -.infinity
        onSettle = nil
    }

    private func scheduleSettleIfNeeded() {
        guard onSettle != nil else { return }
        releaseTask?.cancel()
        let token = generation
        releaseTask = Task { [weak self] in
            await self?.waitForScrollSettle(token: token)
        }
    }

    /// 等到「最后一次滚动 + 延迟」之后再解除保护；期间再滚动只会推后唤醒时间。
    @MainActor
    private func waitForScrollSettle(token: Int) async {
        while generation == token {
            let idle = clock() - lastActivity
            let remaining = releaseDelay - idle
            if remaining <= 0 { break }
            try? await Task.sleep(nanoseconds: UInt64(remaining * 1_000_000_000) + 1_000_000)
            if Task.isCancelled { return }
        }
        guard generation == token, let settle = onSettle else { return }
        // 先清任务再清闭包，避免 didSet 把当前任务取消掉。
        releaseTask = nil
        onSettle = nil
        settle()
    }
}

// MARK: - 图片缩放与拖动

/// 单张漫画图片的缩放 / 位移状态。
///
/// 变换约定：`p' = center + scale * (p - center) + offset`，
/// 与 SwiftUI `scaleEffect(scale, anchor: .center).offset(offset)` 一致。
struct ComicZoomState: Equatable {
    var scale: CGFloat = 1
    var offset: CGSize = .zero

    static let identity = ComicZoomState()
    /// 是否处于放大状态（决定单指拖动接管与冻结外层滚动）。
    var isZoomed: Bool { scale > 1.001 }
}

/// 缩放 / 拖动的位置计算（纯逻辑，离线可测）。
enum ComicZoomPolicy {
    static let minimumScale: CGFloat = 1
    static let maximumScale: CGFloat = 3
    /// 松手时低于该倍数回弹到 1，避免轻微捏合锁住外层滚动。
    static let snapBackThreshold: CGFloat = 1.05

    static func clampedScale(_ scale: CGFloat) -> CGFloat {
        min(max(scale, minimumScale), maximumScale)
    }

    /// 把位移限制在「放大后的图片始终盖住当前可见区域」的范围内。
    ///
    /// - Parameters:
    ///   - contentSize: 图片未缩放时的布局尺寸（宽 × 高）。
    ///   - visibleRect: 当前屏幕可见区域在图片坐标系中的矩形
    ///     （长图只露出一段时按露出部分算，才能拖到长图的任意位置）。
    static func clampedOffset(_ offset: CGSize,
                              scale: CGFloat,
                              contentSize: CGSize,
                              visibleRect: CGRect) -> CGSize {
        guard scale > 1.001, contentSize.width > 0, contentSize.height > 0 else { return .zero }
        let halfWidth = contentSize.width * scale / 2
        let halfHeight = contentSize.height * scale / 2
        let centerX = contentSize.width / 2
        let centerY = contentSize.height / 2
        let minX = visibleRect.maxX - centerX - halfWidth
        let maxX = visibleRect.minX - centerX + halfWidth
        let minY = visibleRect.maxY - centerY - halfHeight
        let maxY = visibleRect.minY - centerY + halfHeight
        return CGSize(width: min(max(offset.width, minX), maxX),
                      height: min(max(offset.height, minY), maxY))
    }

    /// 双指捏合：起始焦点下的内容跟随当前焦点移动，同时按新倍数缩放。
    static func zoomedOffset(base: ComicZoomState,
                             baseFocal: CGPoint,
                             scale: CGFloat,
                             focal: CGPoint,
                             contentSize: CGSize,
                             visibleRect: CGRect) -> CGSize {
        let newScale = clampedScale(scale)
        guard newScale > 1.001 else { return .zero }
        let centerX = contentSize.width / 2
        let centerY = contentSize.height / 2
        let ratio = newScale / max(base.scale, 0.0001)
        let dx = (focal.x - centerX) - ratio * (baseFocal.x - base.offset.width - centerX)
        let dy = (focal.y - centerY) - ratio * (baseFocal.y - base.offset.height - centerY)
        return clampedOffset(CGSize(width: dx, height: dy),
                             scale: newScale,
                             contentSize: contentSize,
                             visibleRect: visibleRect)
    }

    /// 放大状态下的单指拖动：在起始位移上叠加手指位移。
    static func pannedOffset(baseOffset: CGSize,
                             translation: CGSize,
                             scale: CGFloat,
                             contentSize: CGSize,
                             visibleRect: CGRect) -> CGSize {
        clampedOffset(CGSize(width: baseOffset.width + translation.width,
                             height: baseOffset.height + translation.height),
                      scale: scale,
                      contentSize: contentSize,
                      visibleRect: visibleRect)
    }
}
