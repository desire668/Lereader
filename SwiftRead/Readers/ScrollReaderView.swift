import SwiftUI
import UIKit

struct ScrollReaderView: View {
    @ObservedObject var vm: ReaderViewModel
    let availableSize: CGSize
    let onPurifyRequest: (String) -> Void
    let onSelectionMenuRequest: (String, NSRange, CGRect?) -> Void
    let onSelectionMenuDismiss: () -> Void
    let onImageTap: (ReaderImagePreview, CGRect) -> Void
    let onCommentTap: (ParagraphCommentMarker) -> Void

    @State private var content: NSAttributedString?
    @State private var initialOffset = 0
    /// 排版失败后点「重新排版」时自增，触发 `.task` 重新加载。
    @State private var retryToken = 0

    var body: some View {
        ZStack {
            if let content {
                ScrollableTextView(attributed: content,
                                   theme: vm.theme,
                                   // 章节标题上边距：无 Logo 时在正文区域顶部额外留出这段空白；
                                   // 有 Logo 的章节已由标题段前距控制，这里为 0。
                                   textInsets: UIEdgeInsets(top: CGFloat(vm.settings.topMargin) + 8 + vm.scrollTopInset,
                                                            left: CGFloat(vm.settings.leftMargin),
                                                            bottom: max(60, CGFloat(vm.settings.bottomMargin) + 40),
                                                            right: CGFloat(vm.settings.rightMargin)),
                                   initialCharacterOffset: initialOffset,
                                   version: "\(vm.currentChapter)-\(vm.settings.layoutSignature)-\(vm.theme.id)-\(vm.purificationVersion)-r\(vm.contentRevision)",
                                   selectionEnabled: vm.settings.textSelectionEnabled,
                                   dictionaryEnabled: vm.settings.dictionaryEnabled,
                                   onTap: toggleChrome,
                                   onImageTap: onImageTap,
                                   commentMarkers: vm.chapterParagraphCommentMarkers,
                                   commentStyle: ParagraphCommentConfiguration.standard.style,
                                   onCommentTap: onCommentTap,
                                   onPurify: onPurifyRequest,
                                   onMenuRequest: onSelectionMenuRequest,
                                   onSelectionChanged: { active in
                                       if !active { onSelectionMenuDismiss() }
                                   },
                                   onScroll: { ratio in
                                       vm.updateScrollProgress(chapter: vm.currentChapter, ratio: ratio)
                                   })
                    .id("\(vm.currentChapter)-\(vm.settings.layoutSignature)-\(vm.purificationVersion)-r\(vm.contentRevision)")
            } else {
                placeholder
            }
        }
        .task(id: loadKey) { await load() }
    }

    /// 内容未就绪时的占位页：加载中或排版失败。
    /// 滚动模式下正文视图不存在，占位页必须自带工具栏点击入口，否则无法退出。
    private var placeholder: some View {
        let failed = vm.currentChapterState == .failed
        return ReaderPlaceholderView(theme: vm.theme,
                                     icon: failed ? "exclamationmark.triangle" : "text.book.closed",
                                     isLoading: !failed,
                                     message: vm.chapterErrorText
                                         ?? (failed ? "这一段没有可显示的正文" : "正在准备本章内容…"),
                                     primaryTitle: failed ? (vm.document?.format == .remote ? "重新加载" : "重新排版") : nil,
                                     onPrimary: failed ? retry : nil,
                                     onTap: toggleChrome)
    }

    private func retry() {
        Task {
            await vm.retryCurrentChapter()
            retryToken &+= 1
        }
    }

    private var loadKey: String {
        "\(vm.currentChapter)-\(vm.settings.layoutSignature)-\(vm.theme.id)-\(vm.purificationVersion)-r\(vm.contentRevision)-\(retryToken)"
    }

    private func load() async {
        guard let result = await vm.loadScrollChapter() else { return }
        content = result.content
        initialOffset = result.offset
    }

    private func toggleChrome() {
        withAnimation(.easeInOut(duration: 0.2)) { vm.showChrome.toggle() }
    }
}

private struct ScrollableTextView: UIViewRepresentable {
    let attributed: NSAttributedString
    let theme: ReadingTheme
    let textInsets: UIEdgeInsets
    let initialCharacterOffset: Int
    let version: String
    let selectionEnabled: Bool
    let dictionaryEnabled: Bool
    let onTap: () -> Void
    let onImageTap: (ReaderImagePreview, CGRect) -> Void
    let commentMarkers: [ParagraphCommentMarker]
    let commentStyle: ParagraphCommentStyle
    let onCommentTap: (ParagraphCommentMarker) -> Void
    let onPurify: (String) -> Void
    let onMenuRequest: (String, NSRange, CGRect?) -> Void
    let onSelectionChanged: (Bool) -> Void
    let onScroll: (Double) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> UITextView {
        let textView = UITextView(usingTextLayoutManager: true)
        textView.isEditable = false
        textView.isSelectable = selectionEnabled
        textView.backgroundColor = .clear
        textView.textContainerInset = textInsets
        textView.textContainer.lineFragmentPadding = 0
        textView.showsVerticalScrollIndicator = false
        textView.alwaysBounceVertical = true
        textView.tintColor = UIColor(theme.accent)
        textView.tintAdjustmentMode = .normal
        textView.delegate = context.coordinator
        textView.attributedText = attributed

        let commentOverlay = ParagraphCommentOverlayView(frame: textView.bounds)
        textView.addSubview(commentOverlay)
        context.coordinator.commentOverlay = commentOverlay

        let tap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleTap(_:)))
        tap.delegate = context.coordinator
        tap.cancelsTouchesInView = false
        textView.addGestureRecognizer(tap)

        context.coordinator.version = version
        if initialCharacterOffset > 0 {
            context.coordinator.scroll(to: initialCharacterOffset, in: textView)
        }
        context.coordinator.updateCommentOverlay(in: textView)
        return textView
    }

    func updateUIView(_ textView: UITextView, context: Context) {
        context.coordinator.parent = self
        textView.tintColor = UIColor(theme.accent)
        textView.tintAdjustmentMode = .normal
        textView.textContainerInset = textInsets
        if textView.isSelectable != selectionEnabled {
            textView.isSelectable = selectionEnabled
            if !selectionEnabled { textView.selectedRange = NSRange(location: 0, length: 0) }
        }
        if context.coordinator.version != version {
            context.coordinator.version = version

            let maxOffset = max(1, textView.contentSize.height - textView.bounds.height)
            let ratio = min(max(textView.contentOffset.y / maxOffset, 0), 1)
            let priorSelection = textView.selectedRange
            textView.attributedText = attributed
            if priorSelection.length > 0, NSMaxRange(priorSelection) <= attributed.length {
                textView.selectedRange = priorSelection
            }
            DispatchQueue.main.async {
                let newMax = max(0, textView.contentSize.height - textView.bounds.height)
                textView.setContentOffset(CGPoint(x: 0, y: CGFloat(ratio) * newMax), animated: false)
            }
        }
        context.coordinator.updateCommentOverlay(in: textView)
    }

    final class Coordinator: NSObject, UITextViewDelegate, UIGestureRecognizerDelegate {
        var parent: ScrollableTextView
        var version = ""
        weak var commentOverlay: ParagraphCommentOverlayView?
        private var lastRatio: Double = -1
        private var commentOverlayRetryCount = 0

        init(_ parent: ScrollableTextView) {
            self.parent = parent
        }

        func updateCommentOverlay(in textView: UITextView) {
            guard textView.bounds.width > 1, textView.bounds.height > 1 else {
                guard commentOverlayRetryCount < 6 else { return }
                commentOverlayRetryCount += 1
                DispatchQueue.main.async { [weak self, weak textView] in
                    guard let self, let textView else { return }
                    self.updateCommentOverlay(in: textView)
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
                              scrollsWithContent: true,
                              onTap: parent.onCommentTap)
            textView.bringSubviewToFront(overlay)
        }

        @objc func handleTap(_ gesture: UITapGestureRecognizer) {
            guard let textView = gesture.view as? UITextView else { return }
            // 选择文字期间不响应点击，避免选区被清除或误滚动。
            guard textView.selectedRange.length == 0 else { return }
            let location = gesture.location(in: textView)
            if let overlay = commentOverlay,
               overlay.containsBubble(at: overlay.convert(location, from: textView)) {
                return
            }
            // 插图优先：命中图片就打开全屏，不再切换工具栏或滚动。
            if let hit = PageImageHitTest.hit(at: location, in: textView) {
                parent.onImageTap(ReaderImagePreview(image: hit.image, source: hit.source), hit.rect)
                return
            }
            parent.onTap()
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

        func textView(_ textView: UITextView,
                      editMenuForTextIn range: NSRange,
                      suggestedActions: [UIMenuElement]) -> UIMenu? {
            guard range.length > 0 else { return UIMenu(children: []) }
            let selected = (textView.text as NSString).substring(with: range)
            ReaderActiveSelection.textView = textView
            // 空 UIMenu 才能隐藏系统菜单；返回 nil 会显示默认系统菜单。
            parent.onMenuRequest(selected, range, selectionAnchor(in: textView, range: range))
            return UIMenu(children: [])
        }

        /// 当前选区在窗口坐标系中的外接矩形，用于把自定义菜单定位到选区附近。
        private func selectionAnchor(in textView: UITextView, range: NSRange) -> CGRect? {
            guard let start = textView.position(from: textView.beginningOfDocument, offset: range.location),
                  let end = textView.position(from: start, offset: range.length),
                  let textRange = textView.textRange(from: start, to: end) else { return nil }
            let rects = textView.selectionRects(for: textRange)
                .map(\.rect)
                .filter { !$0.isNull && !$0.isEmpty }
            guard var union = rects.first else { return nil }
            for rect in rects.dropFirst() { union = union.union(rect) }
            return textView.convert(union, to: nil)
        }

        func textViewDidChangeSelection(_ textView: UITextView) {
            parent.onSelectionChanged(textView.selectedRange.length > 0)
        }

        func scrollViewDidScroll(_ scrollView: UIScrollView) {
            let maxOffset = max(1, scrollView.contentSize.height - scrollView.bounds.height)
            let ratio = min(max(Double(scrollView.contentOffset.y / maxOffset), 0), 1)
            if abs(ratio - lastRatio) > 0.004 {
                lastRatio = ratio
                parent.onScroll(ratio)
            }
        }

        func scroll(to offset: Int, in textView: UITextView) {
            guard offset > 0, offset < textView.textStorage.length else { return }
            DispatchQueue.main.async {
                let range = NSRange(location: max(0, offset - 1), length: 1)
                textView.scrollRangeToVisible(range)
            }
        }
    }
}
