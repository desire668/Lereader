import Foundation
import UIKit
import SwiftUI

enum FontProvider {
    /// 把设置里的字重值（-0.4 … 0.8）换算成 UIFont.Weight。
    /// 正文粗体（`bold`）在此基础上再抬高，避免「设置粗体但标题才是粗体」的问题。
    static func weight(for settings: ReadingSettings, bold: Bool = false) -> UIFont.Weight {
        let value = CGFloat(settings.fontWeight) + (bold ? 0.28 : 0)
        return UIFont.Weight(rawValue: min(max(value, -0.4), 0.9))
    }

    static func font(settings: ReadingSettings, size: CGFloat, bold: Bool = false, italic: Bool = false) -> UIFont {
        let weight = weight(for: settings, bold: bold)
        switch settings.fontID {
        case .system:
            return .systemFont(ofSize: size, weight: weight)
        case .custom:
            return customResolution(postScriptName: settings.customFontPostScriptName,
                                    size: size,
                                    weight: weight,
                                    italic: italic)?.font
                ?? .systemFont(ofSize: size, weight: weight)
        default:
            var result = familyFont(candidates: settings.fontID.familyCandidates, size: size, weight: weight)
                ?? .systemFont(ofSize: size, weight: weight)
            if italic,
               let descriptor = result.fontDescriptor.withSymbolicTraits(.traitItalic) {
                let adjusted = UIFont(descriptor: descriptor, size: size)
                if adjusted.familyName == result.familyName {
                    result = adjusted
                }
            }
            return result
        }
    }

    /// 自定义字体的一次完整解析：真实字面 / 可变轴 / 合成加粗由 CoreText 数据决定。
    static func customResolution(postScriptName: String?,
                                 size: CGFloat,
                                 weight: UIFont.Weight,
                                 italic: Bool = false) -> FontResolution? {
        guard let name = postScriptName, !name.isEmpty else { return nil }
        return FontFaceCatalog.shared.resolve(postScriptName: name, size: size, weight: weight, italic: italic)
    }

    static func font(settings: ReadingSettings, size: CGFloat, weight: UIFont.Weight) -> UIFont {
        switch settings.fontID {
        case .custom:
            return customFace(postScriptName: settings.customFontPostScriptName, size: size, weight: weight)
        default:
            let base = font(settings: settings, size: size)
            let descriptor = base.fontDescriptor.addingAttributes([
                .traits: [UIFontDescriptor.TraitKey.weight: weight]
            ])
            let weighted = UIFont(descriptor: descriptor, size: size)
            return weighted.familyName == base.familyName ? weighted : base
        }
    }

    /// 标题等独立字体选择：与正文字体完全解耦，缺失时回退系统字体。
    static func font(fontID: ReaderFontStyle,
                     customFontPostScriptName: String?,
                     size: CGFloat,
                     weight: UIFont.Weight) -> UIFont {
        switch fontID {
        case .system:
            return .systemFont(ofSize: size, weight: weight)
        case .custom:
            return customFace(postScriptName: customFontPostScriptName, size: size, weight: weight)
        default:
            let base = familyFont(candidates: fontID.familyCandidates, size: size, weight: weight)
                ?? .systemFont(ofSize: size, weight: weight)
            let descriptor = base.fontDescriptor.addingAttributes([
                .traits: [UIFontDescriptor.TraitKey.weight: weight]
            ])
            let weighted = UIFont(descriptor: descriptor, size: size)
            return weighted.familyName == base.familyName ? weighted : base
        }
    }

    /// 自定义字体按真实字面 / 可变轴 / 合成加粗挑字体。
    /// 字体文件缺失（被删除或注册失败）时才回退系统字体，绝不悄悄替换。
    static func customFace(postScriptName: String?,
                           size: CGFloat,
                           weight: UIFont.Weight) -> UIFont {
        customResolution(postScriptName: postScriptName, size: size, weight: weight)?.font
            ?? .systemFont(ofSize: size, weight: weight)
    }

    private static func familyFont(candidates: [String], size: CGFloat, weight: UIFont.Weight) -> UIFont? {
        for family in candidates {
            let names = UIFont.fontNames(forFamilyName: family)
            guard !names.isEmpty else { continue }
            // 用字体家族 + 字重描述符，让系统在同一家族内挑选最接近的字重面。
            let descriptor = UIFontDescriptor(fontAttributes: [
                .family: family,
                .traits: [UIFontDescriptor.TraitKey.weight: weight]
            ])
            let font = UIFont(descriptor: descriptor, size: size)
            if font.familyName == family { return font }
            if let regular = names.first(where: { $0.lowercased().contains("regular") }),
               let fallback = UIFont(name: regular, size: size) {
                return fallback
            }
            if let fallback = UIFont(name: names[0], size: size) { return fallback }
        }
        return nil
    }
}

/// 把语义富文本渲染为最终排版（字体、行距、缩进、段距、对齐）。
struct TypographyRenderer {
    let settings: ReadingSettings
    /// 当前页面正文宽度，用于约束插图尺寸；为 0 时使用保守默认值。
    var contentWidth: CGFloat = 0
    var contentHeight: CGFloat = 0

    func styled(_ content: NSAttributedString) -> NSAttributedString {
        let result = NSMutableAttributedString(attributedString: content)
        let full = NSRange(location: 0, length: result.length)
        guard full.length > 0 else { return result }

        var updates: [(attrs: [NSAttributedString.Key: Any], range: NSRange)] = []
        var gapUpdates: [(value: CGFloat, range: NSRange)] = []
        result.enumerateAttributes(in: full, options: []) { attrs, range, _ in
            let chapterPart = (attrs[.srChapterPart] as? String).flatMap(ChapterHeaderPart.init(rawValue:))
            if let attachment = attrs[.attachment] as? NSTextAttachment {
                var attributes = imageAttributes(for: attachment, attrs: attrs)
                if chapterPart == .logo,
                   let paragraph = attributes[.paragraphStyle] as? NSMutableParagraphStyle {
                    // Logo 的段后距由标题首段的段前距统一控制，避免重复计算。
                    paragraph.paragraphSpacingBefore = 0
                    paragraph.paragraphSpacing = 0
                    attributes[.paragraphStyle] = paragraph
                }
                updates.append((attributes, range))
                return
            }
            if let chapterPart, chapterPart != .logo {
                var titleAttrs: [NSAttributedString.Key: Any] = [
                    .font: chapterTitleFont(),
                    .paragraphStyle: chapterTitleParagraphStyle(attrs: attrs, part: chapterPart)
                ]
                if let stroke = chapterTitleStroke() {
                    titleAttrs[.strokeWidth] = stroke
                }
                updates.append((titleAttrs, range))
                if (attrs[.srChapterGap] as? Bool) == true {
                    gapUpdates.append((inlineNumberGap(in: range, text: result.string as NSString), range))
                }
                return
            }
            let role = TextRole(rawValue: attrs[.srRole] as? String ?? "") ?? .body
            let isBold = (attrs[.srBold] as? Bool) ?? false
            let isItalic = (attrs[.srItalic] as? Bool) ?? false
            let scale = (attrs[.srFontScale] as? Double) ?? 1
            let (font, stroke) = fontForRole(role, bold: isBold, italic: isItalic, scale: CGFloat(scale))
            let paragraph = paragraphStyle(for: role, attrs: attrs, font: font)
            var newAttrs: [NSAttributedString.Key: Any] = [
                .font: font,
                .paragraphStyle: paragraph
            ]
            if let stroke {
                // 字体文件里没有更粗的字面时，用描边模拟加粗（负值 = 填充 + 描边）。
                newAttrs[.strokeWidth] = stroke
            }
            if settings.letterSpacing != 0 {
                newAttrs[.kern] = settings.letterSpacing
            }
            updates.append((newAttrs, range))
        }
        for update in updates {
            result.addAttributes(update.attrs, range: update.range)
        }
        for gap in gapUpdates {
            // 只在空白范围的最后一个字符上设置字距，避免多个空格重复叠加。
            let last = NSMaxRange(gap.range) - 1
            guard last >= gap.range.location else { continue }
            result.addAttribute(.kern, value: gap.value, range: NSRange(location: last, length: 1))
        }
        return result
    }

    private func chapterTitleFont() -> UIFont {
        let title = settings.chapterTitle
        if title.followsBodyFont {
            return FontProvider.font(settings: settings,
                                     size: CGFloat(title.fontSize),
                                     weight: title.fontWeight.uiWeight)
        }
        return FontProvider.font(fontID: title.resolvedTitleFontID,
                                 customFontPostScriptName: title.titleCustomFontPostScriptName,
                                 size: CGFloat(title.fontSize),
                                 weight: title.fontWeight.uiWeight)
    }

    private func chapterTitleParagraphStyle(attrs: [NSAttributedString.Key: Any],
                                            part: ChapterHeaderPart) -> NSParagraphStyle {
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = settings.chapterTitle.alignment.nsAlignment
        // 与正文一致：用 lineSpacing 实现行距，避免行高放大后选区比文字高出一截。
        paragraph.lineHeightMultiple = 1
        paragraph.lineSpacing = chapterTitleFont().lineHeight
            * max(0, CGFloat(settings.chapterTitle.lineHeight) - 1)
        paragraph.firstLineHeadIndent = 0
        paragraph.headIndent = 0
        paragraph.paragraphSpacingBefore = 0
        paragraph.paragraphSpacing = 0
        paragraph.lineBreakMode = .byWordWrapping
        paragraph.lineBreakStrategy = []
        paragraph.hyphenationFactor = 0

        let isFirst = (attrs[.srChapterFirst] as? Bool) ?? false
        let isLast = (attrs[.srChapterLast] as? Bool) ?? false
        let hasLogo = (attrs[.srChapterHasLogo] as? Bool) ?? false
        if isFirst, hasLogo {
            // 有 Logo 时，标题不是首段，TextKit 会正常保留段前距：
            // 这段间距即「Logo 实际渲染区域下边缘 → 标题顶部」。
            paragraph.paragraphSpacingBefore = CGFloat(settings.chapterTitle.titleTopSpacing)
        }
        // 没有 Logo 时（TXT 与纯文字 EPUB 章节），标题是页面首段，
        // TextKit 会丢弃首段的 paragraphSpacingBefore，因此改用页面顶部留白实现，
        // 见 PageTextView.topInset / Paginator.firstPageTopInset。
        if part == .number, !isLast {
            // 序号与名称分属两个段落时，间距作用于两段之间。
            paragraph.paragraphSpacing = CGFloat(settings.chapterTitle.numberNameSpacing)
        }
        if isLast {
            paragraph.paragraphSpacing = CGFloat(settings.chapterTitle.titleBottomSpacing)
        }
        return paragraph
    }

    /// 序号与名称同行时，通过字距调整两者之间的水平距离（不插入/删除字符）。
    private func inlineNumberGap(in range: NSRange, text: NSString) -> CGFloat {
        let gap = CGFloat(settings.chapterTitle.numberNameSpacing)
        guard range.length > 0, NSMaxRange(range) <= text.length else { return gap }
        var spaces: CGFloat = 0
        for location in range.location..<NSMaxRange(range) {
            let ch = text.character(at: location)
            if ch == 32 || ch == 9 || ch == 0x3000 { spaces += 1 }
        }
        let approximateSpace = CGFloat(settings.chapterTitle.fontSize) * 0.3
        return max(0, gap - approximateSpace * spaces)
    }

    /// 插图统一居中、取消缩进，并按页面正文宽度与书籍 CSS 指定的宽度比例等比缩放。
    private func imageAttributes(for attachment: NSTextAttachment,
                                 attrs: [NSAttributedString.Key: Any]) -> [NSAttributedString.Key: Any] {
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        paragraph.firstLineHeadIndent = 0
        paragraph.headIndent = 0
        paragraph.paragraphSpacingBefore = 0
        paragraph.paragraphSpacing = CGFloat(settings.fontSize) * 0.45
        paragraph.lineHeightMultiple = 1
        paragraph.lineBreakMode = .byCharWrapping

        var attributes: [NSAttributedString.Key: Any] = [.paragraphStyle: paragraph]
        if let image = attachment.image {
            let fraction = CGFloat((attrs[.srImageWidth] as? Double) ?? 1)
            let pageWidth = contentWidth > 40 ? contentWidth : 320
            let pageHeight = contentHeight > 40 ? contentHeight : 620
            let maxWidth = max(40, pageWidth * min(max(fraction, 0.05), 1))
            let maxHeight = pageHeight * 0.92
            let scale = min(1,
                            maxWidth / max(image.size.width, 1),
                            maxHeight / max(image.size.height, 1))
            let resized = NSTextAttachment()
            resized.image = image
            resized.bounds = CGRect(x: 0,
                                    y: 0,
                                    width: max(16, image.size.width * scale),
                                    height: max(16, image.size.height * scale))
            attributes[.attachment] = resized
        }
        return attributes
    }

    func fontSize(for role: TextRole) -> CGFloat {
        let base = CGFloat(settings.fontSize)
        switch role {
        case .title: return base * 1.65
        case .heading1: return base * 1.42
        case .heading2: return base * 1.22
        case .heading3: return base * 1.1
        case .body: return base
        case .quote: return base * 0.97
        case .listItem: return base
        case .code: return base * 0.9
        case .caption: return base * 0.82
        }
    }

    private func fontForRole(_ role: TextRole, bold: Bool, italic: Bool, scale: CGFloat = 1) -> (UIFont, Double?) {
        let size = fontSize(for: role) * max(0.5, min(3, scale))
        let isBold = bold || role == .heading1 || role == .heading2 || role == .title
        if role == .code {
            return (UIFont.monospacedSystemFont(ofSize: size, weight: bold ? .semibold : .regular), nil)
        }
        let weight = FontProvider.weight(for: settings, bold: isBold)
        if settings.fontID == .custom {
            let resolution = FontProvider.customResolution(postScriptName: settings.customFontPostScriptName,
                                                           size: size,
                                                           weight: weight,
                                                           italic: italic)
            return (resolution?.font ?? .systemFont(ofSize: size, weight: weight), resolution?.strokeWidth)
        }
        return (FontProvider.font(settings: settings, size: size, bold: isBold, italic: italic), nil)
    }

    /// 章节标题使用自定义字体时，同样需要合成加粗。
    private func chapterTitleStroke() -> Double? {
        let title = settings.chapterTitle
        if title.followsBodyFont {
            guard settings.fontID == .custom else { return nil }
            return FontProvider.customResolution(postScriptName: settings.customFontPostScriptName,
                                                 size: CGFloat(title.fontSize),
                                                 weight: title.fontWeight.uiWeight)?.strokeWidth
        }
        guard title.resolvedTitleFontID == .custom else { return nil }
        return FontProvider.customResolution(postScriptName: title.titleCustomFontPostScriptName,
                                             size: CGFloat(title.fontSize),
                                             weight: title.fontWeight.uiWeight)?.strokeWidth
    }

    private func paragraphStyle(for role: TextRole, attrs: [NSAttributedString.Key: Any], font: UIFont) -> NSMutableParagraphStyle {
        let paragraph = NSMutableParagraphStyle()
        let base = CGFloat(settings.fontSize)

        let alignmentOverride = (attrs[.srAlignment] as? String).flatMap(ParagraphAlignment.init(rawValue:))
        var alignment = (alignmentOverride ?? settings.resolvedAlignment).nsAlignment
        if alignmentOverride == nil {
            switch role {
            case .title, .heading1, .heading2, .heading3:
                alignment = .center
            case .code:
                alignment = .left
            default:
                break
            }
        }
        paragraph.alignment = alignment
        paragraph.hyphenationFactor = 0
        if alignment == .justified, role != .code {
            // 中文避头尾：让系统把行首标点推回上一行（NSLineBreakStrategyPushOut）。
            paragraph.lineBreakStrategy = .pushOut
        }

        let isHeading = role == .title || role == .heading1 || role == .heading2 || role == .heading3
        // 用 lineSpacing 而不是 lineHeightMultiple 实现行距：选区高度按字号行高计算，
        // 不会因为放大的行高把文本选区撑得比文字高很多。
        paragraph.lineHeightMultiple = 1
        paragraph.lineSpacing = font.lineHeight * CGFloat(settings.lineSpacing) * (isHeading ? 0.6 : 1)

        let extraBefore = attrs[.srSpacingBefore] as? Double
        let extraAfter = attrs[.srSpacingAfter] as? Double
        let indentOverride = attrs[.srIndent] as? Int ?? 0

        paragraph.paragraphSpacing = base * CGFloat(settings.paragraphSpacing)
            + (extraAfter.map { base * CGFloat($0) } ?? 0)
        paragraph.paragraphSpacingBefore = base * CGFloat(settings.paragraphSpacingBefore)
            + (extraBefore.map { base * CGFloat($0) } ?? 0)

        var firstLineIndent = base * CGFloat(settings.firstLineIndent)
        var headIndent: CGFloat = 0

        switch role {
        case .title:
            paragraph.paragraphSpacingBefore = base * 0.2
            paragraph.paragraphSpacing = base * 0.9
        case .heading1:
            paragraph.paragraphSpacingBefore = base * 0.95
            paragraph.paragraphSpacing = base * 0.62
            firstLineIndent = 0
        case .heading2:
            paragraph.paragraphSpacingBefore = base * 0.8
            paragraph.paragraphSpacing = base * 0.5
            firstLineIndent = 0
        case .heading3:
            paragraph.paragraphSpacingBefore = base * 0.6
            paragraph.paragraphSpacing = base * 0.42
            firstLineIndent = 0
        case .quote:
            headIndent = base * 1.2
            firstLineIndent = headIndent
        case .listItem:
            firstLineIndent = 0
            headIndent = base * 1.1
            paragraph.firstLineHeadIndent = headIndent
        case .caption:
            firstLineIndent = 0
        case .code:
            firstLineIndent = 0
            headIndent = base * 0.8
            paragraph.firstLineHeadIndent = headIndent
        case .body:
            break
        }

        if indentOverride > 0 {
            // 来自 CSS text-indent：只缩进首行，其余行回到正常左边距。
            firstLineIndent = base * CGFloat(indentOverride)
            headIndent = 0
        }

        paragraph.firstLineHeadIndent = firstLineIndent
        paragraph.headIndent = headIndent
        if !(alignment == .justified && role != .code) {
            paragraph.lineBreakStrategy = []
        }
        return paragraph
    }
}

enum PageComposer {
    /// 将章节富文本切成一页，并应用主题颜色、用户高亮和搜索高亮。
    static func compose(pageRange: NSRange,
                        chapter: ChapterContent,
                        styled: NSAttributedString,
                        settings: ReadingSettings,
                        theme: ReadingTheme,
                        highlights: [(range: NSRange, colorHex: String)],
                        searchHighlight: NSRange?) -> NSAttributedString {
        let length = styled.length
        let start = max(0, min(pageRange.location, length))
        let end = max(start, min(NSMaxRange(pageRange), length))
        guard end > start else { return NSAttributedString() }

        let range = NSRange(location: start, length: end - start)
        let page = NSMutableAttributedString(attributedString: styled.attributedSubstring(from: range))

        // 页面从中段开始：取消首行缩进与段前距，保证与整章排版一致。
        if start > 0 {
            let previous = (styled.string as NSString).substring(with: NSRange(location: start - 1, length: 1))
            if previous != "\n" {
                stripFirstParagraphSpacing(page)
            }
        }

        applyColors(page, theme: theme)

        for highlight in highlights {
            let intersection = NSIntersectionRange(highlight.range, range)
            guard intersection.length > 0 else { continue }
            let local = NSRange(location: intersection.location - start, length: intersection.length)
            page.addAttribute(.backgroundColor,
                              value: UIColor(hex: highlight.colorHex).withAlphaComponent(0.34),
                              range: local)
        }

        if let searchHighlight {
            let intersection = NSIntersectionRange(searchHighlight, range)
            if intersection.length > 0 {
                let local = NSRange(location: intersection.location - start, length: intersection.length)
                page.addAttribute(.backgroundColor, value: theme.accent.opacity(0.28), range: local)
            }
        }

        // 页尾换行符在切片重新排版时会单独占一行，横屏可用行数少，
        // 正好卡在页底时会把最后一行文字挤出容器（表现为翻页丢几行）。
        // 放在高亮处理之后裁剪，避免局部范围越界；分页范围仍保留换行符，
        // 因此「按范围拼接 == 原文」的完整性不受影响。
        trimTrailingLineBreaks(page)

        return page
    }

    /// 去掉页面末尾的换行符（仅渲染层，不改分页范围）。
    ///
    /// 换行符不承载可见文字，删掉不会丢内容；分页范围仍完整保留它，
    /// 因此「按范围拼接 == 原文」的完整性校验不受影响。
    private static func trimTrailingLineBreaks(_ page: NSMutableAttributedString) {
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

    static func applyColors(_ page: NSMutableAttributedString, theme: ReadingTheme) {
        let full = NSRange(location: 0, length: page.length)
        guard full.length > 0 else { return }
        var updates: [(Color, NSRange)] = []
        page.enumerateAttributes(in: full, options: []) { attrs, range, _ in
            let role = TextRole(rawValue: attrs[.srRole] as? String ?? "") ?? .body
            let color: Color
            switch role {
            case .quote, .caption:
                color = theme.secondaryColor
            case .code:
                color = theme.accent
            default:
                color = theme.textColor
            }
            updates.append((color, range))
        }
        for update in updates {
            page.addAttribute(.foregroundColor, value: UIColor(update.0), range: update.1)
        }
    }

    private static func stripFirstParagraphSpacing(_ page: NSMutableAttributedString) {
        let text = page.string as NSString
        guard text.length > 0 else { return }
        var paragraphEnd = text.length
        let newline = text.range(of: "\n")
        if newline.location != NSNotFound { paragraphEnd = newline.location }
        guard paragraphEnd > 0 else { return }
        let firstRange = NSRange(location: 0, length: paragraphEnd)
        guard let style = page.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle,
              let mutable = style.mutableCopy() as? NSMutableParagraphStyle else { return }
        mutable.firstLineHeadIndent = 0
        mutable.paragraphSpacingBefore = 0
        mutable.headIndent = 0
        page.addAttribute(.paragraphStyle, value: mutable, range: firstRange)
    }
}
