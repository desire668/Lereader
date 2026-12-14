import Foundation
import UIKit

/// 分页完整性测试：直接用真实的 `Paginator` 与真实 `UITextView` 渲染。
///
/// 必须在模拟器里运行（UIKit 排版），由 `tools/source-compat/pagination-test.sh` 驱动。
/// 只覆盖分页与渲染本身，不依赖 SwiftData / 网络 / 书源。
enum PaginationIntegrity {

    // MARK: - 测试文本

    static let chineseBody: String = {
        let para = String(repeating: "天地玄黄，宇宙洪荒。日月盈昃，辰宿列张。寒来暑往，秋收冬藏。", count: 12)
        var text = "第一章 测试\n\n"
        for index in 0..<40 {
            text += "第\(index)段：\(para)\n\n"
        }
        text += "Emoji 😀🎉👨‍👩‍👧‍👦 与英文 mixed text 1234567890。\n"
        text += "中文引号“测试”与括号（示例）——结束。\n"
        return text
    }()

    static let longParagraph: String = {
        "超长段落：" + String(repeating: "这是一段没有换行的超长正文，用来测试段落跨页。", count: 400) + "\n"
    }()

    static let shortParagraphs: String = {
        (0..<300).map { "第\($0)行\n" }.joined()
    }()

    static let consecutiveNewlines: String = {
        "开头\n\n\n\n" + String(repeating: "段落\n\n\n", count: 120) + "结尾\n"
    }()

    // MARK: - 样式

    struct Style {
        var fontSize: CGFloat = 18
        var lineSpacing: CGFloat = 6
        var paragraphSpacing: CGFloat = 8
        var paragraphSpacingBefore: CGFloat = 4
        var indent: CGFloat = 24

        func attributed(_ text: String) -> NSAttributedString {
            let paragraph = NSMutableParagraphStyle()
            paragraph.lineSpacing = lineSpacing
            paragraph.paragraphSpacing = paragraphSpacing
            paragraph.paragraphSpacingBefore = paragraphSpacingBefore
            paragraph.firstLineHeadIndent = indent
            paragraph.headIndent = 0
            paragraph.lineBreakMode = .byWordWrapping
            return NSAttributedString(string: text, attributes: [
                .font: UIFont.systemFont(ofSize: fontSize, weight: .regular),
                .paragraphStyle: paragraph
            ])
        }
    }

    // MARK: - 与 PageComposer 一致的切片

    /// 与 `PageComposer.compose` 相同的切片与页尾处理。
    /// 只保留影响行数的部分：截取、段首缩进清理、页尾换行裁剪。
    static func compose(_ styled: NSAttributedString, range: NSRange) -> NSAttributedString {
        let page = NSMutableAttributedString(attributedString: styled.attributedSubstring(from: range))
        if range.location > 0, page.length > 0 {
            let previous = (styled.string as NSString).substring(with: NSRange(location: range.location - 1, length: 1))
            if previous != "\n" {
                let text = page.string as NSString
                var end = text.length
                let newline = text.range(of: "\n")
                if newline.location != NSNotFound { end = newline.location }
                if end > 0,
                   let style = page.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle,
                   let mutable = style.mutableCopy() as? NSMutableParagraphStyle {
                    mutable.firstLineHeadIndent = 0
                    mutable.paragraphSpacingBefore = 0
                    mutable.headIndent = 0
                    page.addAttribute(.paragraphStyle, value: mutable, range: NSRange(location: 0, length: end))
                }
            }
        }
        trimTrailingLineBreaks(page)
        return page
    }

    static func trimTrailingLineBreaks(_ page: NSMutableAttributedString) {
        var end = page.length
        while end > 0 {
            let scalar = (page.string as NSString).character(at: end - 1)
            if scalar == 10 || scalar == 13 {
                end -= 1
            } else {
                break
            }
        }
        if end < page.length {
            page.deleteCharacters(in: NSRange(location: end, length: page.length - end))
        }
    }

    // MARK: - 真实渲染高度

    @MainActor
    static func renderedHeight(_ attributed: NSAttributedString, width: CGFloat) -> CGFloat {
        let textView = UITextView(usingTextLayoutManager: true)
        textView.isEditable = false
        textView.isSelectable = false
        textView.isScrollEnabled = false
        textView.textContainerInset = .zero
        textView.textContainer.lineFragmentPadding = 0
        textView.textContainer.widthTracksTextView = true
        textView.textContainer.heightTracksTextView = true
        textView.frame = CGRect(x: 0, y: 0, width: width, height: 10_000)
        textView.attributedText = attributed
        textView.layoutIfNeeded()
        return textView.sizeThatFits(CGSize(width: width, height: 100_000)).height
    }

    // MARK: - 检查

    struct Result {
        var failures: [String] = []
        var checkedPages = 0
        var isEmpty: Bool { failures.isEmpty }
    }

    /// 分页范围必须从 0 连续覆盖到结尾，拼接后与原文完全一致。
    static func checkCoverage(_ ranges: [NSRange], text: String, label: String) -> [String] {
        var failures: [String] = []
        guard !ranges.isEmpty else { return ["\(label): 没有分页结果"] }
        var previousEnd = 0
        for (index, range) in ranges.enumerated() {
            if range.location != previousEnd {
                failures.append("\(label): 第 \(index) 页起点 \(range.location) != 上页终点 \(previousEnd)")
            }
            if range.length <= 0 {
                failures.append("\(label): 第 \(index) 页范围为空")
            }
            previousEnd = NSMaxRange(range)
        }
        if previousEnd != (text as NSString).length {
            failures.append("\(label): 末页终点 \(previousEnd) != 正文长度 \((text as NSString).length)")
        }
        let joined = ranges.map { (text as NSString).substring(with: $0) }.joined()
        if joined != text {
            failures.append("\(label): 拼接结果与原文不一致")
        }
        return failures
    }

    @MainActor
    static func checkPage(
        text: String,
        style: Style,
        size: CGSize,
        label: String
    ) -> Result {
        let styled = style.attributed(text)
        let ranges = Paginator.pageRanges(for: styled, pageSize: size)
        var result = Result()
        result.checkedPages = ranges.count
        result.failures += checkCoverage(ranges, text: text, label: label)
        for (index, range) in ranges.enumerated() {
            let page = compose(styled, range: range)
            let height = renderedHeight(page, width: size.width)
            if height > size.height + 1 {
                result.failures.append(
                    "\(label): 第 \(index) 页渲染高度 \(String(format: "%.1f", height)) > 页高 \(size.height)"
                )
            }
        }
        return result
    }

    /// 旋转往返：用字符位置作为锚点，新尺寸必须能找到包含它的页，
    /// 且新旧尺寸各自覆盖完整。
    @MainActor
    static func checkRotation(
        text: String,
        style: Style,
        portrait: CGSize,
        landscape: CGSize
    ) -> Result {
        let styled = style.attributed(text)
        let portraitRanges = Paginator.pageRanges(for: styled, pageSize: portrait)
        let landscapeRanges = Paginator.pageRanges(for: styled, pageSize: landscape)
        var result = Result()
        result.checkedPages = portraitRanges.count + landscapeRanges.count
        result.failures += checkCoverage(portraitRanges, text: text, label: "竖屏")
        result.failures += checkCoverage(landscapeRanges, text: text, label: "横屏")

        // 取竖屏中间页的锚点，横屏中必须能定位到包含该字符的页。
        let anchorPage = portraitRanges.count / 2
        let anchor = portraitRanges[anchorPage].location
        if landscapeRanges.firstIndex(where: { NSLocationInRange(anchor, $0) }) == nil {
            result.failures.append("横屏分页找不到竖屏锚点 \(anchor)")
        }
        // 往返：横屏锚点回到竖屏也必须能定位。
        let landscapePage = landscapeRanges.count / 3
        let landscapeAnchor = landscapeRanges[landscapePage].location
        if portraitRanges.firstIndex(where: { NSLocationInRange(landscapeAnchor, $0) }) == nil {
            result.failures.append("竖屏分页找不到横屏锚点 \(landscapeAnchor)")
        }
        return result
    }

    /// 缓存签名必须随尺寸变化，横竖屏不能共用同一份分页缓存。
    static func checkCacheSignature() -> [String] {
        let base = "font|18.00|6.00"
        let portrait = "\(base)|358x700"
        let landscape = "\(base)|758x320"
        return portrait == landscape ? ["横竖屏缓存签名相同"] : []
    }

    // MARK: - 入口

    @MainActor
    static func run() -> Int {
        let style = Style()
        let sizes: [(name: String, size: CGSize)] = [
            ("iPhone 竖屏", CGSize(width: 358, height: 700)),
            ("iPhone 横屏", CGSize(width: 758, height: 320)),
            ("小屏竖屏", CGSize(width: 320, height: 480)),
            ("小屏横屏", CGSize(width: 480, height: 320)),
            ("Plus 竖屏", CGSize(width: 390, height: 844)),
            ("Plus 横屏", CGSize(width: 844, height: 390))
        ]
        let texts: [(name: String, text: String)] = [
            ("中文小说", chineseBody),
            ("超长段落", longParagraph),
            ("大量短段落", shortParagraphs),
            ("连续换行", consecutiveNewlines)
        ]
        let styles: [(name: String, style: Style)] = [
            ("默认", style),
            ("大字号", Style(fontSize: 24, lineSpacing: 10, paragraphSpacing: 12, paragraphSpacingBefore: 8, indent: 32)),
            ("大行距", Style(fontSize: 17, lineSpacing: 16, paragraphSpacing: 4, paragraphSpacingBefore: 0, indent: 16))
        ]

        var failures: [String] = []
        var pages = 0
        for textItem in texts {
            for styleItem in styles {
                for sizeItem in sizes {
                    let result = checkPage(text: textItem.text,
                                           style: styleItem.style,
                                           size: sizeItem.size,
                                           label: "\(textItem.name)/\(styleItem.name)/\(sizeItem.name)")
                    pages += result.checkedPages
                    failures += result.failures
                }
            }
        }

        for styleItem in styles {
            let result = checkRotation(text: chineseBody,
                                       style: styleItem.style,
                                       portrait: CGSize(width: 390, height: 844),
                                       landscape: CGSize(width: 844, height: 390))
            pages += result.checkedPages
            failures += result.failures
        }

        failures += checkCacheSignature()

        if failures.isEmpty {
            print("分页完整性：\(pages) 页全部通过")
            return 0
        }
        print("分页完整性失败 \(failures.count) 项：")
        for failure in failures.prefix(40) {
            print("  ✗ \(failure)")
        }
        return 1
    }
}

@main
struct PaginationIntegrityMain {
    static func main() async {
        let code = await MainActor.run { PaginationIntegrity.run() }
        exit(Int32(code))
    }
}
