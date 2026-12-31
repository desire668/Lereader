import SwiftUI
import UIKit

struct ParagraphCommentBubble: View {
    let count: Int
    let style: ParagraphCommentStyle
    let theme: ReadingTheme

    private var size: CGSize { style.size(for: count) }
    private var fill: Color { theme.accent.opacity(theme.isDark ? 0.28 : 0.14) }

    var body: some View {
        ZStack(alignment: .bottomLeading) {
            Text(ParagraphCommentStyle.label(for: count))
                .font(.system(size: style.fontSize, weight: .semibold))
                .foregroundStyle(theme.accent)
                .frame(width: size.width, height: size.height)
                .background(fill, in: RoundedRectangle(cornerRadius: style.cornerRadius,
                                                       style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: style.cornerRadius, style: .continuous)
                        .stroke(theme.accent.opacity(0.28), lineWidth: 0.6)
                }
            if style == .dialogue {
                Triangle()
                    .fill(fill)
                    .frame(width: 8, height: style.tailHeight)
                    .offset(x: 8, y: style.tailHeight)
            }
        }
        .frame(width: size.width, height: size.height + style.tailHeight,
               alignment: .topLeading)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(count) 条段评")
    }
}

private struct Triangle: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: rect.minX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.minX + rect.width * 0.32, y: rect.maxY))
        path.closeSubpath()
        return path
    }
}

final class ParagraphCommentOverlayView: UIView {
    private struct BubbleFrame {
        let marker: ParagraphCommentMarker
        let rect: CGRect
        let hitRect: CGRect
    }

    private var markers: [ParagraphCommentMarker] = []
    private var theme = ReadingTheme.builtIn[1]
    private var style = ParagraphCommentStyle.rounded
    private var onTap: ((ParagraphCommentMarker) -> Void)?
    private var bubbleFrames: [BubbleFrame] = []

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isOpaque = false
        clipsToBounds = false
        contentMode = .redraw
        let tap = UITapGestureRecognizer(target: self, action: #selector(handleTap(_:)))
        addGestureRecognizer(tap)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func configure(markers: [ParagraphCommentMarker],
                   theme: ReadingTheme,
                   style: ParagraphCommentStyle,
                   textView: UITextView,
                   scrollsWithContent: Bool,
                   onTap: @escaping (ParagraphCommentMarker) -> Void) {
        self.markers = markers
        self.theme = theme
        self.style = style
        self.onTap = onTap

        frame = scrollsWithContent
            ? CGRect(origin: .zero, size: textView.contentSize)
            : textView.bounds
        bubbleFrames = computeFrames(in: textView)
        isHidden = bubbleFrames.isEmpty
        setNeedsDisplay()
    }

    func containsBubble(at point: CGPoint) -> Bool {
        bubbleFrames.contains { $0.hitRect.contains(point) }
    }

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        guard !isHidden, bounds.contains(point) || bubbleFrames.contains(where: { $0.hitRect.contains(point) }) else {
            return nil
        }
        return containsBubble(at: point) ? self : nil
    }

    override func draw(_ rect: CGRect) {
        guard !bubbleFrames.isEmpty else { return }
        let fill = UIColor(theme.accent).withAlphaComponent(theme.isDark ? 0.28 : 0.14)
        let stroke = UIColor(theme.accent).withAlphaComponent(theme.isDark ? 0.42 : 0.28)
        let textColor = UIColor(theme.accent)
        let font = UIFont.systemFont(ofSize: style.fontSize, weight: .semibold)

        for item in bubbleFrames where item.rect.insetBy(dx: -1, dy: -1).intersects(rect) {
            let bubbleRect = CGRect(x: item.rect.minX,
                                    y: item.rect.minY,
                                    width: item.rect.width,
                                    height: style.height)
            let path = UIBezierPath(roundedRect: bubbleRect,
                                    cornerRadius: style.cornerRadius)
            fill.setFill()
            path.fill()

            if style == .dialogue, style.tailHeight > 0 {
                let tail = UIBezierPath()
                tail.move(to: CGPoint(x: bubbleRect.minX + 8, y: bubbleRect.maxY - 0.5))
                tail.addLine(to: CGPoint(x: bubbleRect.minX + 16, y: bubbleRect.maxY - 0.5))
                tail.addLine(to: CGPoint(x: bubbleRect.minX + 9, y: bubbleRect.maxY + style.tailHeight))
                tail.close()
                fill.setFill()
                tail.fill()
            }

            stroke.setStroke()
            path.lineWidth = 0.6
            path.stroke()

            let label = ParagraphCommentStyle.label(for: item.marker.count)
            let attributes: [NSAttributedString.Key: Any] = [
                .font: font,
                .foregroundColor: textColor
            ]
            let textSize = (label as NSString).size(withAttributes: attributes)
            let textRect = CGRect(x: bubbleRect.midX - textSize.width / 2,
                                  y: bubbleRect.midY - textSize.height / 2,
                                  width: textSize.width,
                                  height: textSize.height)
            (label as NSString).draw(in: textRect, withAttributes: attributes)
        }
    }

    @objc private func handleTap(_ gesture: UITapGestureRecognizer) {
        let point = gesture.location(in: self)
        guard let frame = bubbleFrames.first(where: { $0.hitRect.contains(point) }) else { return }
        onTap?(frame.marker)
    }

    private func computeFrames(in textView: UITextView) -> [BubbleFrame] {
        let textLength = textView.textStorage.length
        guard textLength > 0, !markers.isEmpty else { return [] }
        let textWidth = textView.bounds.width
        let maximumY = max(0, bounds.height - style.height - style.tailHeight)
        var result: [BubbleFrame] = []

        for marker in markers {
            guard marker.localLength > 0,
                  marker.localLocation >= 0,
                  marker.localLocation < textLength else { continue }
            let startRange = NSRange(location: marker.localLocation, length: 1)
            let startRect = convertedRect(for: startRange, in: textView)
            guard let startRect, !startRect.isNull, !startRect.isEmpty else { continue }

            let bubbleSize = style.size(for: marker.count)
            let endLocation = min(textLength - 1,
                                  marker.localLocation + marker.localLength - 1)
            let endRect = convertedRect(for: NSRange(location: endLocation, length: 1),
                                        in: textView)
            guard let origin = ParagraphCommentBubblePlacement.origin(
                startRect: startRect,
                endRect: endRect,
                textWidth: textWidth,
                bubbleSize: bubbleSize) else { continue }

            let totalHeight = style.height + style.tailHeight
            let originY = min(max(0, origin.y), maximumY)
            let bubbleRect = CGRect(x: origin.x,
                                    y: originY,
                                    width: bubbleSize.width,
                                    height: totalHeight)
            let hitRect = bubbleRect.insetBy(dx: -4, dy: -4)
            result.append(BubbleFrame(marker: marker, rect: bubbleRect, hitRect: hitRect))
        }
        return result
    }

    private func convertedRect(for range: NSRange, in textView: UITextView) -> CGRect? {
        guard range.location >= 0, NSMaxRange(range) <= textView.textStorage.length else {
            return nil
        }
        guard let start = textView.position(from: textView.beginningOfDocument,
                                            offset: range.location),
              let end = textView.position(from: start, offset: range.length),
              let textRange = textView.textRange(from: start, to: end) else { return nil }
        let rect = textView.firstRect(for: textRange)
        guard !rect.isNull, !rect.isEmpty else { return nil }
        return textView.convert(rect, to: self)
    }
}
