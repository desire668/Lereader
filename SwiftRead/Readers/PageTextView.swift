import SwiftUI
import UIKit

/// 单页文本视图使用的 UITextView：忽略固有尺寸，始终铺满 SwiftUI 提议的尺寸，
/// 避免文本块被竖向居中或横向溢出。
private final class PageUITextView: UITextView {
    override var intrinsicContentSize: CGSize {
        CGSize(width: UIView.noIntrinsicMetric, height: UIView.noIntrinsicMetric)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        // 有顶部留白时（章节标题上边距），容器尺寸由系统按 textContainerInset 推算，
        // 这里不能再覆盖成整个 bounds，否则文本会越过底部被裁掉。
        guard textContainerInset == .zero else { return }
        let expected = CGSize(width: bounds.width, height: bounds.height)
        if textContainer.size != expected {
            textContainer.size = expected
        }
    }
}

/// 自绘选区层：高亮紧贴文字行，并提供两个可拖动的选择柄。
/// 关闭系统原生选择后，选区高度不再被行距撑大。
final class SelectionOverlayView: UIView {
    var highlightRects: [CGRect] = [] { didSet { setNeedsDisplay() } }
    var startHandleCenter: CGPoint? { didSet { setNeedsDisplay() } }
    var endHandleCenter: CGPoint? { didSet { setNeedsDisplay() } }

    var highlightColor: UIColor = .clear
    var handleColor: UIColor = .clear

    let handleRadius: CGFloat = 9
    let handleHitRadius: CGFloat = 24

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isOpaque = false
        isUserInteractionEnabled = false
        contentMode = .redraw
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func draw(_ rect: CGRect) {
        guard !highlightRects.isEmpty else { return }
        highlightColor.setFill()
        for line in highlightRects where line.width > 0 && line.height > 0 {
            UIBezierPath(roundedRect: line, cornerRadius: 2).fill()
        }

        let stem = UIBezierPath()
        if let start = startHandleCenter {
            stem.move(to: CGPoint(x: start.x, y: start.y - handleRadius))
            stem.addLine(to: CGPoint(x: start.x, y: start.y - handleRadius - 6))
        }
        if let end = endHandleCenter {
            stem.move(to: CGPoint(x: end.x, y: end.y - handleRadius))
            stem.addLine(to: CGPoint(x: end.x, y: end.y - handleRadius - 6))
        }
        handleColor.setStroke()
        stem.lineWidth = 1.5
        stem.stroke()

        for center in [startHandleCenter, endHandleCenter].compactMap({ $0 }) {
            let circle = UIBezierPath(ovalIn: CGRect(x: center.x - handleRadius,
                                                     y: center.y - handleRadius,
                                                     width: handleRadius * 2,
                                                     height: handleRadius * 2))
            handleColor.setFill()
            circle.fill()
            UIColor.white.setStroke()
            circle.lineWidth = 2
            circle.stroke()
        }
    }
}

/// 单页文本视图：TextKit 2 渲染正文，自定义长按选择与选区绘制。
struct PageTextView: UIViewRepresentable {
    let attributed: NSAttributedString
    let version: String
    /// 页面顶部留白：仅章节首页、且标题上方没有 Logo 时非 0，用于实现「标题上边距」。
    var topInset: CGFloat = 0
    let theme: ReadingTheme
    let selectionEnabled: Bool
    let dictionaryEnabled: Bool
    let onTap: (CGPoint, CGSize) -> Void
    /// 点中插图：回传图片、资源标识和它在视图里的位置（用于来源动画）。
    var onImageTap: ((ReaderImagePreview, CGRect) -> Void)? = nil
    let onNote: (NSRange) -> Void
    let onPurify: (String) -> Void
    let onMenuRequest: (String, NSRange, CGRect?) -> Void
    let onMenuDismiss: () -> Void
    let onSelectionChanged: (Bool) -> Void
    var commentMarkers: [ParagraphCommentMarker] = []
    var commentStyle: ParagraphCommentStyle = .rounded
    var onCommentTap: ((ParagraphCommentMarker) -> Void)? = nil

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> UITextView {
        let textView = PageUITextView(usingTextLayoutManager: true)
        textView.isEditable = false
        // 关闭系统原生选择，改用自绘选区，避免行距把选区高度撑大。
        textView.isSelectable = false
        textView.isScrollEnabled = false
        textView.backgroundColor = .clear
        textView.textContainerInset = UIEdgeInsets(top: topInset, left: 0, bottom: 0, right: 0)
        textView.textContainer.lineFragmentPadding = 0
        textView.textContainer.widthTracksTextView = true
        textView.textContainer.heightTracksTextView = true
        textView.contentInsetAdjustmentBehavior = .never
        textView.dataDetectorTypes = []
        textView.clipsToBounds = true
        textView.tintColor = UIColor(theme.accent)
        textView.tintAdjustmentMode = .normal
        textView.delegate = context.coordinator
        textView.linkTextAttributes = [:]
        textView.selectedTextRange = nil

        let overlay = SelectionOverlayView(frame: textView.bounds)
        overlay.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        overlay.highlightColor = UIColor(theme.accent).withAlphaComponent(theme.isDark ? 0.30 : 0.20)
        overlay.handleColor = UIColor(theme.accent)
        textView.addSubview(overlay)

        context.coordinator.textView = textView
        context.coordinator.overlay = overlay

        let commentOverlay = ParagraphCommentOverlayView(frame: textView.bounds)
        textView.addSubview(commentOverlay)
        context.coordinator.commentOverlay = commentOverlay

        let tap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleTap(_:)))
        tap.delegate = context.coordinator
        tap.cancelsTouchesInView = false
        tap.numberOfTapsRequired = 1
        textView.addGestureRecognizer(tap)

        let longPress = UILongPressGestureRecognizer(target: context.coordinator,
                                                     action: #selector(Coordinator.handleLongPress(_:)))
        longPress.minimumPressDuration = 0.4
        // 识别后仍可继续移动手指扩展选区；识别前的移动阈值保持默认，避免影响滑动翻页。
        longPress.allowableMovement = 12
        longPress.cancelsTouchesInView = false
        textView.addGestureRecognizer(longPress)

        // 长按结束后不再触发单击，避免刚建立的选区被清理。
        tap.require(toFail: longPress)

        let pan = UIPanGestureRecognizer(target: context.coordinator,
                                         action: #selector(Coordinator.handleSelectionPan(_:)))
        pan.delegate = context.coordinator
        pan.cancelsTouchesInView = false
        textView.addGestureRecognizer(pan)

        context.coordinator.version = version
        context.coordinator.apply(attributed, to: textView)
        return textView
    }

    func updateUIView(_ textView: UITextView, context: Context) {
        context.coordinator.parent = self
        textView.tintColor = UIColor(theme.accent)
        textView.tintAdjustmentMode = .normal
        context.coordinator.overlay?.highlightColor =
            UIColor(theme.accent).withAlphaComponent(theme.isDark ? 0.30 : 0.20)
        context.coordinator.overlay?.handleColor = UIColor(theme.accent)
        let inset = UIEdgeInsets(top: topInset, left: 0, bottom: 0, right: 0)
        if textView.textContainerInset != inset {
            textView.textContainerInset = inset
        }
        if !selectionEnabled {
            context.coordinator.clearSelection()
        }
        if context.coordinator.version != version {
            context.coordinator.version = version
            context.coordinator.clearSelection()
            context.coordinator.apply(attributed, to: textView)
        }
        context.coordinator.updateCommentOverlay(in: textView, scrollsWithContent: false)
    }

    static func dismantleUIView(_ uiView: UITextView, coordinator: Coordinator) {
        coordinator.clearSelection()
        coordinator.commentOverlay?.removeFromSuperview()
        coordinator.commentOverlay = nil
        if ReaderActiveSelection.textView === uiView {
            ReaderActiveSelection.textView = nil
        }
    }

    final class Coordinator: NSObject, UITextViewDelegate, UIGestureRecognizerDelegate {
        var parent: PageTextView
        var version: String = ""
        weak var textView: UITextView?
        weak var overlay: SelectionOverlayView?
        weak var commentOverlay: ParagraphCommentOverlayView?

        private var selectedRange: NSRange?
        private var longPressAnchor: NSRange?
        private var longPressActive = false
        private var draggingStartHandle = false
        private var isDraggingHandle = false
        private var commentOverlayRetryCount = 0

        init(_ parent: PageTextView) {
            self.parent = parent
        }

        /// 重新应用富文本时清理选区，避免范围与内容不一致。
        func apply(_ attributed: NSAttributedString, to textView: UITextView) {
            let offset = textView.contentOffset
            textView.attributedText = attributed
            textView.contentOffset = offset
            overlay?.frame = textView.bounds
        }

        func updateCommentOverlay(in textView: UITextView, scrollsWithContent: Bool) {
            guard let onCommentTap = parent.onCommentTap else {
                commentOverlay?.isHidden = true
                return
            }
            guard textView.bounds.width > 1, textView.bounds.height > 1 else {
                guard commentOverlayRetryCount < 6 else { return }
                commentOverlayRetryCount += 1
                DispatchQueue.main.async { [weak self, weak textView] in
                    guard let self, let textView else { return }
                    self.updateCommentOverlay(in: textView,
                                              scrollsWithContent: scrollsWithContent)
                }
                return
            }
            commentOverlayRetryCount = 0
            let overlay: ParagraphCommentOverlayView
            if let existing = commentOverlay {
                overlay = existing
            } else {
                overlay = ParagraphCommentOverlayView(frame: textView.bounds)
                textView.addSubview(overlay)
                commentOverlay = overlay
            }
            textView.layoutIfNeeded()
            overlay.configure(markers: parent.commentMarkers,
                              theme: parent.theme,
                              style: parent.commentStyle,
                              textView: textView,
                              scrollsWithContent: scrollsWithContent,
                              onTap: onCommentTap)
            textView.bringSubviewToFront(overlay)
        }

        // MARK: - 选区

        func clearSelection() {
            guard selectedRange != nil else { return }
            selectedRange = nil
            isDraggingHandle = false
            overlay?.highlightRects = []
            overlay?.startHandleCenter = nil
            overlay?.endHandleCenter = nil
            parent.onSelectionChanged(false)
        }

        func selectAllText() {
            guard let textView, textView.textStorage.length > 0 else { return }
            selectedRange = NSRange(location: 0, length: textView.textStorage.length)
            refreshSelection()
            parent.onSelectionChanged(true)
            showMenu()
        }

        @objc func handleLongPress(_ gesture: UILongPressGestureRecognizer) {
            guard parent.selectionEnabled, let textView = gesture.view as? UITextView else { return }
            let point = gesture.location(in: textView)

            switch gesture.state {
            case .began:
                selectWord(at: point, in: textView)
                guard selectedRange != nil else { return }
                longPressActive = true
                longPressAnchor = selectedRange
                refreshSelection()
                parent.onSelectionChanged(true)
            case .changed:
                // 长按后移动手指：以按下处的词为锚点向两侧扩展选区。
                guard let anchor = longPressAnchor,
                      let position = textView.closestPosition(to: point) else { return }
                let length = textView.textStorage.length
                let index = textView.offset(from: textView.beginningOfDocument, to: position)
                let anchorStart = anchor.location
                let anchorEnd = NSMaxRange(anchor)
                if index > anchorEnd {
                    selectedRange = NSRange(location: anchorStart,
                                            length: min(index, length) - anchorStart)
                } else if index < anchorStart {
                    let start = max(0, index)
                    selectedRange = NSRange(location: start, length: anchorEnd - start)
                } else {
                    selectedRange = anchor
                }
                refreshSelection()
            case .ended:
                longPressActive = false
                longPressAnchor = nil
                guard selectedRange != nil else { return }
                parent.onSelectionChanged(true)
                showMenu()
            default:
                longPressActive = false
                longPressAnchor = nil
            }
        }

        @objc func handleSelectionPan(_ gesture: UIPanGestureRecognizer) {
            guard parent.selectionEnabled, selectedRange != nil,
                  let textView = gesture.view as? UITextView,
                  let overlay else {
                if gesture.state == .began { gesture.state = .failed }
                return
            }
            let point = gesture.location(in: textView)

            switch gesture.state {
            case .began:
                guard let start = overlay.startHandleCenter,
                      let end = overlay.endHandleCenter else {
                    gesture.state = .failed
                    return
                }
                let dStart = distance(point, start)
                let dEnd = distance(point, end)
                guard min(dStart, dEnd) <= overlay.handleHitRadius else {
                    gesture.state = .failed
                    return
                }
                draggingStartHandle = dStart <= dEnd
                isDraggingHandle = true
                parent.onMenuDismiss()
            case .changed:
                guard isDraggingHandle, let range = selectedRange,
                      let position = textView.closestPosition(to: point) else { return }
                let index = textView.offset(from: textView.beginningOfDocument, to: position)
                if draggingStartHandle {
                    let newStart = min(max(0, index), range.location + range.length - 1)
                    selectedRange = NSRange(location: newStart,
                                            length: range.location + range.length - newStart)
                } else {
                    let newEnd = min(max(range.location + 1, index), textView.textStorage.length)
                    selectedRange = NSRange(location: range.location,
                                            length: newEnd - range.location)
                }
                refreshSelection()
            case .ended, .cancelled, .failed:
                guard isDraggingHandle else { return }
                isDraggingHandle = false
                showMenu()
            default:
                break
            }
        }

        private func selectWord(at point: CGPoint, in textView: UITextView) {
            let length = textView.textStorage.length
            guard length > 0, let position = textView.closestPosition(to: point) else {
                selectedRange = nil
                return
            }

            var range: NSRange?
            if let wordRange = textView.tokenizer.rangeEnclosingPosition(position,
                                                                        with: .word,
                                                                        inDirection: UITextDirection(rawValue: 0)) {
                let start = textView.offset(from: textView.beginningOfDocument, to: wordRange.start)
                let end = textView.offset(from: textView.beginningOfDocument, to: wordRange.end)
                if end > start {
                    range = NSRange(location: start, length: end - start)
                }
            }
            if range == nil {
                let index = min(max(0, textView.offset(from: textView.beginningOfDocument, to: position)),
                                length - 1)
                range = NSRange(location: index, length: 1)
            }
            selectedRange = range
        }

        /// 按字符取得紧贴文字的选区矩形，并按行合并。
        private func tightRects(for range: NSRange, in textView: UITextView) -> [CGRect] {
            guard range.length > 0, textView.textStorage.length > 0 else { return [] }
            let end = NSMaxRange(range)
            var result: [CGRect] = []
            var currentLineY: CGFloat = -10_000
            var index = range.location
            while index < end {
                defer { index += 1 }
                guard let start = textView.position(from: textView.beginningOfDocument, offset: index),
                      let finish = textView.position(from: start, offset: 1),
                      let textRange = textView.textRange(from: start, to: finish) else { continue }
                var rect = textView.firstRect(for: textRange)
                guard !rect.isNull, !rect.isEmpty, rect.width > 0 else { continue }
                let font = textView.textStorage.attribute(.font, at: index, effectiveRange: nil) as? UIFont
                if let font, rect.height > font.lineHeight {
                    rect.size.height = font.lineHeight
                }
                if !result.isEmpty, abs(rect.minY - currentLineY) < 1 {
                    result[result.count - 1] = result[result.count - 1].union(rect)
                } else {
                    result.append(rect)
                    currentLineY = rect.minY
                }
            }
            return result
        }

        private func refreshSelection() {
            guard let textView, let range = selectedRange, let overlay else { return }
            let rects = tightRects(for: range, in: textView)
            textView.bringSubviewToFront(overlay)
            overlay.frame = textView.bounds
            overlay.highlightRects = rects
            if let first = rects.first, let last = rects.last {
                let bottomLimit = textView.bounds.height - 12
                overlay.startHandleCenter = CGPoint(x: first.minX + 1,
                                                    y: min(first.maxY + 5, bottomLimit))
                overlay.endHandleCenter = CGPoint(x: last.maxX - 1,
                                                  y: min(last.maxY + 5, bottomLimit))
            } else {
                overlay.startHandleCenter = nil
                overlay.endHandleCenter = nil
            }
        }

        private func showMenu() {
            guard let textView, let range = selectedRange, range.length > 0 else { return }
            let text = (textView.text as NSString).substring(with: range)
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
            ReaderActiveSelection.textView = textView
            ReaderActiveSelection.selectAll = { [weak self] in self?.selectAllText() }
            parent.onMenuRequest(text, range, anchorRect(for: range, in: textView))
        }

        private func anchorRect(for range: NSRange, in textView: UITextView) -> CGRect? {
            let rects = tightRects(for: range, in: textView)
            guard var union = rects.first else { return nil }
            for rect in rects.dropFirst() { union = union.union(rect) }
            return textView.convert(union, to: nil)
        }

        private func distance(_ a: CGPoint, _ b: CGPoint) -> CGFloat {
            hypot(a.x - b.x, a.y - b.y)
        }

        // MARK: - 点击

        @objc func handleTap(_ gesture: UITapGestureRecognizer) {
            guard let textView = gesture.view as? UITextView else { return }
            // 有选区时，点击任意位置先收起选区与菜单，不执行翻页。
            if selectedRange != nil {
                clearSelection()
                return
            }
            let point = gesture.location(in: textView)
            // 插图优先：命中图片就打开全屏，不再触发翻页/工具栏。
            if let onImageTap = parent.onImageTap,
               let hit = PageImageHitTest.hit(at: point, in: textView) {
                onImageTap(ReaderImagePreview(image: hit.image, source: hit.source), hit.rect)
                return
            }
            parent.onTap(point, textView.bounds.size)
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
            true
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldReceive touch: UITouch) -> Bool {
            var view: UIView? = touch.view
            while let current = view {
                if current is ParagraphCommentOverlayView { return false }
                view = current.superview
            }
            return true
        }

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            if gestureRecognizer is UITapGestureRecognizer {
                return true
            }
            // 只有从选择柄开始的拖动才交给选区处理，普通左右滑动交给翻页手势。
            guard let pan = gestureRecognizer as? UIPanGestureRecognizer,
                  let textView = pan.view as? UITextView,
                  !longPressActive, selectedRange != nil, let overlay else { return false }
            let point = pan.location(in: textView)
            if let start = overlay.startHandleCenter,
               distance(point, start) <= overlay.handleHitRadius { return true }
            if let end = overlay.endHandleCenter,
               distance(point, end) <= overlay.handleHitRadius { return true }
            return false
        }
    }
}
