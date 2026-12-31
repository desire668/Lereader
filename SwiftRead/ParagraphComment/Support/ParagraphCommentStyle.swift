import CoreGraphics
import Foundation

enum ParagraphCommentStyle: String, Codable, CaseIterable, Identifiable, Sendable {
    case rounded
    case capsule
    case dialogue

    var id: String { rawValue }

    var title: String {
        switch self {
        case .rounded: return "圆角"
        case .capsule: return "胶囊"
        case .dialogue: return "对话"
        }
    }

    var height: CGFloat {
        switch self {
        case .rounded: return 18
        case .capsule: return 14
        case .dialogue: return 18
        }
    }

    var cornerRadius: CGFloat {
        switch self {
        case .rounded: return 5
        case .capsule: return 7
        case .dialogue: return 6
        }
    }

    var horizontalPadding: CGFloat {
        switch self {
        case .rounded: return 6
        case .capsule: return 5
        case .dialogue: return 6
        }
    }

    var fontSize: CGFloat {
        switch self {
        case .rounded: return 9
        case .capsule: return 8
        case .dialogue: return 9
        }
    }

    var tailHeight: CGFloat {
        self == .dialogue ? 4 : 0
    }

    func size(for count: Int) -> CGSize {
        let label = ParagraphCommentStyle.label(for: count)
        let textWidth = CGFloat(label.count) * fontSize * 0.55
        return CGSize(width: ceil(textWidth + horizontalPadding * 2),
                      height: height)
    }

    static func label(for count: Int) -> String {
        "\(max(0, count))"
    }
}

struct ParagraphCommentConfiguration: Codable, Equatable, Sendable {
    var cacheTTL: TimeInterval = 12 * 60 * 60
    var pageSize: Int = 20
    var maximumMemorySnapshots: Int = 32

    static let standard = ParagraphCommentConfiguration()
}

enum ParagraphCommentBubblePlacement {
    /// 只在段首缩进空白或段末行尾空白足够时返回位置；空间不足时放弃绘制，绝不覆盖正文。
    static func origin(startRect: CGRect,
                       endRect: CGRect?,
                       textWidth: CGFloat,
                       bubbleSize: CGSize,
                       gap: CGFloat = 3) -> CGPoint? {
        guard startRect.width > 0, bubbleSize.width > 0 else { return nil }
        if let endRect, textWidth - endRect.maxX >= bubbleSize.width + gap {
            return CGPoint(x: endRect.maxX + gap,
                           y: endRect.midY - bubbleSize.height / 2)
        }
        if startRect.minX >= bubbleSize.width + gap {
            return CGPoint(x: startRect.minX - bubbleSize.width - gap,
                           y: startRect.midY - bubbleSize.height / 2)
        }
        return nil
    }
}
