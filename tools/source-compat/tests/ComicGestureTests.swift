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

        // ---- 图片缩放与拖动 ----
        print("\n—— 漫画阅读器：缩放与拖动 ——")

        let pageSize = CGSize(width: 400, height: 800)
        let fullVisible = CGRect(origin: .zero, size: pageSize)

        func contentPoint(under point: CGPoint,
                          state: ComicZoomState,
                          contentSize: CGSize) -> CGPoint {
            let cx = contentSize.width / 2
            let cy = contentSize.height / 2
            return CGPoint(x: cx + (point.x - state.offset.width - cx) / state.scale,
                           y: cy + (point.y - state.offset.height - cy) / state.scale)
        }

        check("未放大时位移归零",
              "\(ComicZoomPolicy.clampedOffset(CGSize(width: 50, height: 50), scale: 1, contentSize: pageSize, visibleRect: fullVisible) == .zero)",
              "true")

        // 以左上区域的双指焦点放大：焦点下的内容保持不动
        let focal = CGPoint(x: 100, y: 200)
        let before = contentPoint(under: focal, state: .identity, contentSize: pageSize)
        let offset = ComicZoomPolicy.zoomedOffset(base: .identity, baseFocal: focal, scale: 2, focal: focal,
                                                  contentSize: pageSize, visibleRect: fullVisible)
        let zoomed = ComicZoomState(scale: 2, offset: offset)
        let after = contentPoint(under: focal, state: zoomed, contentSize: pageSize)
        check("双指焦点处内容保持不动",
              "\(abs(after.x - before.x) < 0.001 && abs(after.y - before.y) < 0.001)", "true")
        check("焦点不在中心时产生对应位移", "\(offset != .zero)", "true")

        let centerFocal = CGPoint(x: 200, y: 400)
        let centerOffset = ComicZoomPolicy.zoomedOffset(base: .identity, baseFocal: centerFocal, scale: 2, focal: centerFocal,
                                                        contentSize: pageSize, visibleRect: fullVisible)
        check("以图片中心放大不产生位移", "\(centerOffset == .zero)", "true")

        let focal2 = CGPoint(x: 300, y: 500)
        let before2 = contentPoint(under: focal2, state: zoomed, contentSize: pageSize)
        let offset2 = ComicZoomPolicy.zoomedOffset(base: zoomed, baseFocal: focal2, scale: 3, focal: focal2,
                                                   contentSize: pageSize, visibleRect: fullVisible)
        let zoomed2 = ComicZoomState(scale: 3, offset: offset2)
        let after2 = contentPoint(under: focal2, state: zoomed2, contentSize: pageSize)
        check("二次放大仍锚定焦点",
              "\(abs(after2.x - before2.x) < 0.001 && abs(after2.y - before2.y) < 0.001)", "true")

        check("缩放上限 3 倍", "\(ComicZoomPolicy.clampedScale(10) == 3)", "true")
        check("缩放下限 1 倍", "\(ComicZoomPolicy.clampedScale(0.2) == 1)", "true")
        check("缩回 1 倍时位移归零",
              "\(ComicZoomPolicy.zoomedOffset(base: zoomed, baseFocal: focal, scale: 1, focal: focal, contentSize: pageSize, visibleRect: fullVisible) == .zero)",
              "true")

        // 放大后单指拖动
        let dragged = ComicZoomPolicy.pannedOffset(baseOffset: offset,
                                                   translation: CGSize(width: 40, height: -30),
                                                   scale: 2, contentSize: pageSize, visibleRect: fullVisible)
        check("放大后单指拖动改变位移",
              "\(dragged.width == offset.width + 40 && dragged.height == offset.height - 30)", "true")

        let huge = ComicZoomPolicy.pannedOffset(baseOffset: .zero,
                                                translation: CGSize(width: 99999, height: 99999),
                                                scale: 2, contentSize: pageSize, visibleRect: fullVisible)
        check("拖动不会拖出空白", "\(huge == CGSize(width: 200, height: 400))", "true")

        // 长图（只露出中间一段）：放大后可拖到图片顶部 / 底部
        let tallSize = CGSize(width: 400, height: 10000)
        let window = CGRect(x: 0, y: 4000, width: 400, height: 800)
        let tallFocal = CGPoint(x: 200, y: 4400)
        let tallZoomOffset = ComicZoomPolicy.zoomedOffset(base: .identity, baseFocal: tallFocal, scale: 2, focal: tallFocal,
                                                          contentSize: tallSize, visibleRect: window)
        let tallState = ComicZoomState(scale: 2, offset: tallZoomOffset)
        let tallBefore = contentPoint(under: tallFocal, state: .identity, contentSize: tallSize)
        let tallAfter = contentPoint(under: tallFocal, state: tallState, contentSize: tallSize)
        check("长图放大锚定当前可见焦点",
              "\(abs(tallAfter.x - tallBefore.x) < 0.001 && abs(tallAfter.y - tallBefore.y) < 0.001)", "true")

        let topOffset = ComicZoomPolicy.pannedOffset(baseOffset: tallZoomOffset,
                                                     translation: CGSize(width: 0, height: 100000),
                                                     scale: 2, contentSize: tallSize, visibleRect: window)
        check("长图放大后可拖到图片顶部",
              "\(abs(5000 - 10000 + topOffset.height - window.minY) < 0.001)", "true")
        let bottomOffset = ComicZoomPolicy.pannedOffset(baseOffset: tallZoomOffset,
                                                        translation: CGSize(width: 0, height: -100000),
                                                        scale: 2, contentSize: tallSize, visibleRect: window)
        check("长图放大后可拖到图片底部",
              "\(abs(5000 + 10000 + bottomOffset.height - window.maxY) < 0.001)", "true")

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
