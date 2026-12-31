import SwiftUI

struct ReaderPagedView: View {
    @ObservedObject var vm: ReaderViewModel
    let availableSize: CGSize
    /// 安全区高度：页面背景与翻页动画覆盖整屏，正文仍按安全区内的区域排版。
    let contentInsets: EdgeInsets
    let onNoteRequest: (NSRange, String) -> Void
    let onPurifyRequest: (String) -> Void
    let onSelectionMenuRequest: (String, NSRange, CGRect?, Bool) -> Void
    let onSelectionMenuDismiss: () -> Void
    /// 点中正文插图：打开全屏查看。
    let onImageTap: (ReaderImagePreview, CGRect) -> Void
    let onCommentTap: (ParagraphCommentMarker) -> Void

    /// 当前翻页进度：0 = 完全停留在当前页，1 = 下一页完全就位。
    /// 唯一的翻页状态源，正文与背景都由它驱动；手指停住，它就不变。
    @State private var pageTurnProgress: CGFloat = 0
    @State private var direction: PageTurnDirection = .forward
    @State private var dragActive = false
    @State private var isTurning = false
    @State private var incomingSnapshot: PageSnapshot?
    @State private var selectingText = false
    /// 本次拖动是否已经越过横向判定阈值。
    @State private var horizontalIntent = false

    /// 完成翻页所需的最小拖动比例（占页宽）。
    private let completeThreshold: CGFloat = 0.35

    private var animatable: Bool { vm.settings.transitionType != .none }

    var body: some View {
        ZStack {
            if let snapshot = vm.currentSnapshot {
                PageTransitionEngine(type: vm.settings.transitionType,
                                     progress: Double(pageTurnProgress),
                                     direction: direction,
                                     size: availableSize,
                                     current: AnyView(pageUnit(snapshot)),
                                     incoming: AnyView(incomingView))
                    // 翻页手势只挂在正文页上：占位页没有可翻的页面，
                    // 手势留在这里只会和占位页自己的点击抢同一次触摸。
                    .contentShape(Rectangle())
                    // 高优先级：正文是 UITextView（自带手势），用 highPriority 保证横向拖动
                    // 始终由翻页手势接管，不会被文本层吞掉。
                    .highPriorityGesture(dragGesture, including: selectingText ? .none : .all)
            } else {
                placeholder
            }
        }
        .frame(width: availableSize.width, height: availableSize.height)
        .onChange(of: vm.currentChapter) { _, _ in
            selectingText = false
            resetTurnState()
        }
        .onChange(of: vm.currentPage) { _, _ in
            selectingText = false
        }
    }

    /// 加载中 / 排版失败 / 本章无可显示正文时的占位页。
    ///
    /// 占位页没有正文 UITextView，点击必须由占位页自己处理，否则工具栏唤不出来，
    /// 读者在错误页上没有任何退出路径。
    @ViewBuilder
    private var placeholder: some View {
        let failed = vm.currentChapterState == .failed
        let loading = vm.isLoading
        ReaderPlaceholderView(theme: vm.theme,
                              icon: failed ? "exclamationmark.triangle" : "text.book.closed",
                              isLoading: loading,
                              message: vm.chapterErrorText
                                  ?? (failed ? "这一段没有可显示的正文" : "正在准备本章内容…"),
                              primaryTitle: loading ? nil : (vm.document?.format == .remote ? "重新加载" : "重新排版"),
                              onPrimary: loading ? nil : { Task { await vm.retryCurrentChapter() } },
                              secondaryTitle: (!loading && vm.hasNextChapter) ? "下一章" : nil,
                              onSecondary: (!loading && vm.hasNextChapter)
                                  ? { Task { await vm.jumpToChapter(offset: 1) } }
                                  : nil,
                              onTap: toggleChrome)
    }

    private var incomingView: some View {
        Group {
            if let incomingSnapshot {
                pageUnit(incomingSnapshot)
            } else {
                // 相邻页还没准备好时用同款主题背景占位，避免出现纯黑/闪烁。
                ThemeBackgroundView(theme: vm.theme)
            }
        }
    }

    private func pageUnit(_ snapshot: PageSnapshot) -> some View {
        PageUnitView(snapshot: snapshot,
                     settings: vm.settings,
                     theme: vm.theme,
                     bookTitle: vm.book.title,
                     author: vm.book.author,
                     pageSize: vm.pageSize,
                     containerSize: availableSize,
                     contentInsets: contentInsets,
                     headerHeight: vm.headerHeight,
                     footerHeight: vm.footerHeight,
                     onTap: handleTap,
                     onNote: { range in
                         let text = (snapshot.attributed.string as NSString).substring(with: range)
                         onNoteRequest(range, text)
                     },
                     onPurify: { text in
                         onPurifyRequest(text)
                     },
                     onMenuRequest: { text, range, anchor in
                         onSelectionMenuRequest(text, range, anchor, true)
                     },
                     onMenuDismiss: onSelectionMenuDismiss,
                     onSelectionChanged: { active in
                         if active != selectingText { selectingText = active }
                         if !active { onSelectionMenuDismiss() }
                     },
                     onChromeTap: toggleChrome,
                     onImageTap: onImageTap,
                     onCommentTap: onCommentTap)
            .id("\(snapshot.chapterIndex)-\(snapshot.pageIndex)")
    }

    // MARK: - 手势驱动的翻页

    private var dragGesture: some Gesture {
        // 极小的触发距离：手指一动页面就开始跟手，不需要先「滑够一段」。
        DragGesture(minimumDistance: 6, coordinateSpace: .local)
            .onChanged { value in
                applyDrag(dx: value.translation.width, dy: value.translation.height)
            }
            .onEnded { value in
                endDrag(travelled: abs(value.translation.width),
                        predicted: abs(value.predictedEndTranslation.width))
            }
    }

    /// 手指移动的实时处理：判定方向、接管手势、按位移更新翻页进度。
    /// 手势与验证脚本共用这一条路径，保证行为一致。
    private func applyDrag(dx: CGFloat, dy: CGFloat) {
        guard !selectingText, !isTurning else { return }
        let width = max(availableSize.width, 1)

        if !dragActive {
            guard abs(dx) > 4 else { return }
            // 先做方向判定：横向位移明显大于纵向才接管，避免抢走上下滚动与选择手柄。
            guard abs(dx) > abs(dy) * 1.15 else { return }
            let dir: PageTurnDirection = dx < 0 ? .forward : .backward
            guard beginTurn(dir) else { return }
            dragActive = true
            horizontalIntent = true
        }
        guard horizontalIntent else { return }

        // 进度 = 沿当前方向的有效位移 / 页宽。
        // 手指往回拖过起点时进度自然回到 0，而不是冻结在上一帧，
        // 保证「页面位置」与「手指位置」始终一一对应。
        let signed = direction == .forward ? -dx : dx
        pageTurnProgress = min(1, max(0, signed / width))
    }

    /// 手指抬起：按拖动距离与速度决定补完翻页还是回弹。
    private func endDrag(travelled: CGFloat, predicted: CGFloat) {
        guard dragActive, horizontalIntent, !isTurning else {
            resetTurnState()
            return
        }
        let width = max(availableSize.width, 1)
        // 快速轻扫：预测终点超过 45% 页宽、明显超出实际位移（说明有速度），
        // 并且已经拖出 6% 以上，视为有意翻页，避免误触。
        let velocitySwipe = predicted > width * 0.45
            && predicted > travelled * 1.4
            && travelled > width * 0.06
        let shouldComplete = pageTurnProgress >= completeThreshold || velocitySwipe
        finishTurn(complete: shouldComplete)
    }

    /// 开始跟手翻页。返回 false 表示当前方向没有下一页/上一页，不接管手势。
    @discardableResult
    private func beginTurn(_ dir: PageTurnDirection) -> Bool {
        guard !isTurning else { return false }
        guard vm.currentSnapshot != nil else { return false }

        let hasTarget: Bool
        switch dir {
        case .forward:
            hasTarget = vm.currentPage + 1 < vm.chapterPageCount || vm.hasNextChapter
        case .backward:
            hasTarget = vm.currentPage > 0 || vm.hasPreviousChapter
        }
        guard hasTarget else { return false }

        direction = dir
        incomingSnapshot = dir == .forward ? vm.nextSnapshot : vm.previousSnapshot
        if incomingSnapshot == nil {
            // 相邻页尚未就绪（例如刚打开书籍）：立刻请求，同时用主题背景占位。
            Task { await vm.prepareAdjacent(forward: dir == .forward) }
        }
        if !animatable {
            // 无动画模式不做跟手位移：拖动期间页面不移动，松手后即时切页。
            pageTurnProgress = 0
        }
        return true
    }

    private func finishTurn(complete: Bool) {
        guard !isTurning else { return }
        let remaining = max(0, 1 - pageTurnProgress)
        if !complete {
            isTurning = true
            withAnimation(.easeOut(duration: 0.18)) { pageTurnProgress = 0 }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.20) {
                resetTurnState()
            }
            return
        }

        isTurning = true
        if animatable {
            // 补完剩余位移，时长与剩余距离相关，不会出现「手指停了还匀速播完」的割裂感。
            let duration = 0.12 + 0.16 * Double(remaining)
            withAnimation(.easeOut(duration: duration)) { pageTurnProgress = 1 }
            DispatchQueue.main.asyncAfter(deadline: .now() + duration + 0.01) {
                commitTurn()
            }
        } else {
            commitTurn()
        }
    }

    private func commitTurn() {
        let dir = direction
        Task {
            await vm.turnPage(forward: dir == .forward)
            pageTurnProgress = 0
            incomingSnapshot = nil
            isTurning = false
            dragActive = false
            horizontalIntent = false
        }
    }

    private func resetTurnState() {
        pageTurnProgress = 0
        incomingSnapshot = nil
        dragActive = false
        isTurning = false
        horizontalIntent = false
    }

    /// 点击翻页：同样先跟手（这里没有位移），按固定时长补完整页动画。
    private func animateTurn(_ dir: PageTurnDirection) {
        guard !dragActive, !isTurning, vm.currentSnapshot != nil else { return }
        guard beginTurn(dir) else { return }
        isTurning = true
        if animatable {
            let duration = 0.30
            withAnimation(.easeInOut(duration: duration)) { pageTurnProgress = 1 }
            DispatchQueue.main.asyncAfter(deadline: .now() + duration + 0.01) {
                commitTurn()
            }
        } else {
            commitTurn()
        }
    }

    /// 点击翻页路由：坐标统一换算成容器内比例，再按九宫格配置执行。
    ///
    /// 正文 UITextView 的 tap 传来的 point 是 textView 内坐标；背景层传来的
    /// 是容器坐标。这里把两种坐标都归一化到容器比例后查 tapZones 配置，
    /// 保证正文与空白区域使用同一套九宫格语义。
    private func handleTap(_ point: CGPoint, size: CGSize) {
        guard !selectingText else { return }
        if vm.showChrome {
            toggleChrome()
            return
        }
        // 正文 tap 的坐标以 textView 为原点：换算回容器坐标（textView 居中 + 边距）。
        let containerPoint: CGPoint
        if size.width == availableSize.width {
            containerPoint = point
        } else {
            let offsetX = (availableSize.width - size.width) / 2
            let offsetY = (availableSize.height - size.height) / 2
            containerPoint = CGPoint(x: point.x + offsetX, y: point.y + offsetY)
        }
        let ratioX = containerPoint.x / max(availableSize.width, 1)
        let ratioY = containerPoint.y / max(availableSize.height, 1)
        let zone = vm.settings.tapZones.zone(at: ratioX, ratioY: ratioY)
        switch vm.settings.tapZones.action(for: zone) {
        case .previous:
            animateTurn(.backward)
        case .next:
            animateTurn(.forward)
        case .menu:
            toggleChrome()
        case .none2:
            break
        }
    }

    private func toggleChrome() {
        withAnimation(.easeInOut(duration: 0.2)) {
            vm.showChrome.toggle()
        }
    }
}
