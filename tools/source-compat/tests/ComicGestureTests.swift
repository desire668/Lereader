import Foundation
import CoreGraphics

extension UnitTests {
    @MainActor
    static func runComicGestureTests() async {
        print("\n—— 漫画阅读器：点击 / 滚动判定 ——")

        check("单击位移阈值 12pt", "\(ComicGestureTuning.tapMaximumMovement == 12)", "true")
        check("单击时长阈值 350ms", "\(ComicGestureTuning.tapMaximumDuration == 0.35)", "true")
        check("滚动停止后保护 300ms", "\(ComicGestureTuning.scrollProtectionReleaseDelay == 0.3)", "true")

        // 在 (100,100) 按下，按给定轨迹移动后松手，返回是否判为单击。
        func isTap(moves: [(dx: CGFloat, dy: CGFloat, t: TimeInterval)] = [],
                   end: (dx: CGFloat, dy: CGFloat, t: TimeInterval),
                   beginTouches: Int = 1,
                   endTouches: Int = 1) -> Bool {
            var tracker = ComicTapTracker()
            tracker.begin(at: CGPoint(x: 100, y: 100), time: 0, touchCount: beginTouches)
            for move in moves {
                tracker.move(to: CGPoint(x: 100 + move.dx, y: 100 + move.dy), time: move.t)
            }
            return tracker.end(at: CGPoint(x: 100 + end.dx, y: 100 + end.dy),
                               time: end.t,
                               touchCount: endTouches)
        }

        // 1. 正常上下慢速滑动
        check("慢速上下滑动不算点击",
              "\(isTap(moves: [(0, 8, 0.1), (0, 20, 0.2), (0, 36, 0.3)], end: (0, 40, 0.34)))", "false")
        check("慢速滑动越界后不再恢复",
              "\(isTap(moves: [(0, 14, 0.1), (0, 5, 0.2)], end: (0, 2, 0.25)))", "false")

        // 2. 快速连续上下滑动
        check("快速上滑不算点击",
              "\(isTap(moves: [(0, -60, 0.04)], end: (0, -80, 0.08)))", "false")
        check("快速下滑不算点击",
              "\(isTap(moves: [(0, 60, 0.04)], end: (0, 80, 0.08)))", "false")

        // 3. 短距离轻微拖动
        check("短距离轻微拖动（超过 12pt）不算点击",
              "\(isTap(moves: [(0, 13, 0.12)], end: (0, 13, 0.2)))", "false")
        check("位移恰好 12pt 仍算点击",
              "\(isTap(moves: [(0, 12, 0.12)], end: (0, 12, 0.2)))", "true")

        // 4. 单击屏幕中央
        check("单击屏幕中央算点击",
              "\(isTap(moves: [(1, 1, 0.06)], end: (2, 2, 0.12)))", "true")

        // 5. 连续快速单击
        var quickTaps = 0
        for index in 0..<2 {
            if isTap(moves: [(0, 1, 0.02 + Double(index) * 0.15)],
                     end: (0, 1, 0.08 + Double(index) * 0.15)) {
                quickTaps += 1
            }
        }
        check("连续两次快速单击都算点击", "\(quickTaps)", "2")

        // 长按图片不触发
        check("长按超过 350ms 不算点击",
              "\(isTap(end: (0, 0, 0.5)))", "false")
        check("按压恰好 350ms 仍算点击",
              "\(isTap(end: (0, 0, 0.35)))", "true")

        // 6. 滚动结束后立即单击：300ms 保护窗内拦截，满窗后放行
        var now: TimeInterval = 1000
        let guardState = ComicScrollGuard(releaseDelay: 0.3, clock: { now })
        check("初始无滚动不保护", "\(guardState.isProtected)", "false")
        guardState.noteScrollActivity()
        check("滚动开始即进入保护", "\(guardState.isProtected)", "true")
        now += 0.1
        check("滚动结束后 100ms 仍在保护期", "\(guardState.isProtected)", "true")
        now += 0.25
        check("滚动停止满 350ms 后解除保护", "\(guardState.isProtected)", "false")

        // 保护期内再次滚动：解除时间重新计算
        var again: TimeInterval = 2000
        let rearmGuard = ComicScrollGuard(releaseDelay: 0.3, clock: { again })
        rearmGuard.noteScrollActivity()
        again += 0.2
        rearmGuard.noteScrollActivity()
        again += 0.2
        check("保护期内再次滚动会重新计时", "\(rearmGuard.isProtected)", "true")
        again += 0.11
        check("以最后一次滚动为准解除保护", "\(rearmGuard.isProtected)", "false")

        // 7. 滚动过程中点击图片
        do {
            var clock: TimeInterval = 3000
            let guardDuringScroll = ComicScrollGuard(releaseDelay: 0.3, clock: { clock })
            guardDuringScroll.noteScrollActivity()
            clock += 0.16
            guardDuringScroll.noteScrollActivity()
            let tapValid = isTap(end: (1, 1, 0.1))
            check("滚动过程中点击图片被拦截", "\(tapValid && !guardDuringScroll.isProtected)", "false")
        }

        // 8. 双指缩放
        check("双指按下不算点击",
              "\(isTap(end: (0, 0, 0.1), beginTouches: 2, endTouches: 2))", "false")
        check("单指按下后第二指加入不算点击",
              "\(isTap(end: (0, 0, 0.1), endTouches: 2))", "false")

        // 9. 缩放后单指拖动图片
        check("缩放后单指拖动不算点击",
              "\(isTap(moves: [(20, 0, 0.08)], end: (30, 0, 0.14)))", "false")

        // 10 / 11. 工具栏显示 / 隐藏状态下滚动：状态保持不变
        func chromeAfterScroll(startVisible: Bool) -> Bool {
            var clock: TimeInterval = 4000
            let guardState = ComicScrollGuard(releaseDelay: 0.3, clock: { clock })
            var visible = startVisible
            guardState.noteScrollActivity()
            clock += 0.1
            // 滚动中到来的单击：判定被保护拦截，不切换。
            if isTap(end: (1, 1, 0.1)), !guardState.isProtected { visible.toggle() }
            return visible
        }
        check("工具栏显示状态下滚动后继续显示", "\(chromeAfterScroll(startVisible: true))", "true")
        check("工具栏隐藏状态下滚动后继续隐藏", "\(chromeAfterScroll(startVisible: false))", "false")

        // 12. 连续滚动过程中切换章节：保护窗口跨事件持续，复位后新滚动重新进入保护
        var switchClock: TimeInterval = 5000
        let chapterGuard = ComicScrollGuard(releaseDelay: 0.3, clock: { switchClock })
        for _ in 0..<5 {
            chapterGuard.noteScrollActivity()
            switchClock += 0.18
        }
        check("连续滚动全程保持保护", "\(chapterGuard.isProtected)", "true")
        chapterGuard.cancel()
        check("视图销毁复位后解除保护", "\(chapterGuard.isProtected)", "false")
        chapterGuard.noteScrollActivity()
        check("新章节滚动重新进入保护", "\(chapterGuard.isProtected)", "true")
        chapterGuard.cancel()

        // 延迟解除只由最新一轮滚动决定，旧任务不会提前解除新保护
        let liveGuard = ComicScrollGuard(releaseDelay: 0.12)
        var settled = 0
        liveGuard.onSettle = { settled += 1 }
        liveGuard.noteScrollActivity()
        try? await Task.sleep(nanoseconds: 50_000_000)
        liveGuard.noteScrollActivity()
        try? await Task.sleep(nanoseconds: 60_000_000)
        check("新一轮滚动重新计算解除时间", "\(liveGuard.isProtected)", "true")
        try? await Task.sleep(nanoseconds: 110_000_000)
        check("滚动停止满延迟后解除保护", "\(liveGuard.isProtected)", "false")
        check("被推迟的动作只补做一次", "\(settled)", "1")
        liveGuard.cancel()
    }
}
