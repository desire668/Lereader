import Foundation
import UIKit

enum ParagraphAlignment: String, Codable, CaseIterable, Identifiable, Sendable {
    case leading
    case center
    case trailing
    case justified

    var id: String { rawValue }

    var title: String {
        switch self {
        case .leading: return "左对齐"
        case .center: return "居中"
        case .trailing: return "右对齐"
        case .justified: return "两端对齐"
        }
    }

    var symbolName: String {
        switch self {
        case .leading: return "text.alignleft"
        case .center: return "text.aligncenter"
        case .trailing: return "text.alignright"
        case .justified: return "text.justify"
        }
    }

    var nsAlignment: NSTextAlignment {
        switch self {
        case .leading: return .left
        case .center: return .center
        case .trailing: return .right
        case .justified: return .justified
        }
    }
}

enum ReadingMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case paged
    case scroll

    var id: String { rawValue }

    var title: String {
        switch self {
        case .paged: return "分页"
        case .scroll: return "滚动"
        }
    }
}

enum PageTransitionType: String, Codable, CaseIterable, Identifiable, Sendable {
    case curl
    case slide
    case cover
    case fade
    case none

    var id: String { rawValue }

    var title: String {
        switch self {
        case .curl: return "仿真"
        case .slide: return "平移"
        case .cover: return "覆盖"
        case .fade: return "淡入淡出"
        case .none: return "无动画"
        }
    }

    var symbolName: String {
        switch self {
        case .curl: return "book.pages"
        case .slide: return "rectangle.portrait.and.arrow.right"
        case .cover: return "square.stack.3d.up"
        case .fade: return "circle.lefthalf.filled"
        case .none: return "bolt.horizontal"
        }
    }
}

enum ReaderFontStyle: String, Codable, CaseIterable, Identifiable, Sendable {
    case system
    case songti
    case kaiti
    case heiti
    case yuanti
    case custom

    var id: String { rawValue }

    /// 设置页可选的预设字体：只保留系统字体，历史预设仅用于兼容旧数据。
    static let selectablePresets: [ReaderFontStyle] = [.system]

    /// 仍可使用的字体（系统/导入），旧预设读取后回退系统字体。
    var isAvailablePreset: Bool { self == .system || self == .custom }

    var displayName: String {
        switch self {
        case .system: return "系统"
        case .songti: return "宋体"
        case .kaiti: return "楷体"
        case .heiti: return "黑体"
        case .yuanti: return "圆体"
        case .custom: return "自定义"
        }
    }

    var sampleText: String {
        switch self {
        case .system: return "Aa"
        case .songti: return "宋体"
        case .kaiti: return "楷体"
        case .heiti: return "黑体"
        case .yuanti: return "圆体"
        case .custom: return "字体"
        }
    }

    /// 各字体在 iOS 上的候选 family name，按优先级尝试。
    /// 后面几项是系统缺失目标字体时的可用回退，保证切换后有可见变化。
    var familyCandidates: [String] {
        switch self {
        case .system: return []
        case .songti: return ["Songti SC", "STSong", "Songti TC", "Hiragino Mincho ProN"]
        case .kaiti: return ["Kaiti SC", "STKaiti", "Kaiti TC", "Hiragino Mincho ProN"]
        case .heiti: return ["PingFang SC", "Heiti SC", "Hiragino Sans"]
        case .yuanti: return ["Yuanti SC", "STYuanti", "Yuanti TC", "Hiragino Maru Gothic ProN"]
        case .custom: return []
        }
    }
}

/// 章节标题字重。
enum ChapterTitleWeight: String, Codable, CaseIterable, Identifiable, Sendable {
    case light, regular, medium, semibold, bold, heavy

    var id: String { rawValue }

    var title: String {
        switch self {
        case .light: return "极细"
        case .regular: return "常规"
        case .medium: return "中等"
        case .semibold: return "半粗"
        case .bold: return "粗体"
        case .heavy: return "特粗"
        }
    }

    var uiWeight: UIFont.Weight {
        switch self {
        case .light: return .light
        case .regular: return .regular
        case .medium: return .medium
        case .semibold: return .semibold
        case .bold: return .bold
        case .heavy: return .heavy
        }
    }
}

/// 章节标题对齐方式。
enum ChapterTitleAlignment: String, Codable, CaseIterable, Identifiable, Sendable {
    case leading, center, trailing

    var id: String { rawValue }

    var title: String {
        switch self {
        case .leading: return "居左"
        case .center: return "居中"
        case .trailing: return "居右"
        }
    }

    var nsAlignment: NSTextAlignment {
        switch self {
        case .leading: return .left
        case .center: return .center
        case .trailing: return .right
        }
    }
}

/// 章节标题的独立样式配置，只作用于每章开头的标题（及章节 Logo），
/// 不影响正文标题、页眉页脚与正文排版。
struct ChapterTitleSettings: Codable, Equatable, Sendable {
    /// 标题上边距（pt）：标题与其上方参照元素之间的距离。
    /// - EPUB 存在章节 Logo 时：参照 Logo 实际渲染区域的下边缘；
    /// - TXT 或没有 Logo 的 EPUB：参照正文区域顶部。
    /// 两种情况共用同一个值，由渲染阶段按实际布局自动选择参照物。
    var titleTopSpacing: Double = 18
    /// 标题底部到正文顶部的距离（pt）。
    var titleBottomSpacing: Double = 28
    /// 章节序号与名称之间的间距（pt）。无序号时不生效。
    var numberNameSpacing: Double = 10
    /// 标题字号（pt），独立于正文字号。
    var fontSize: Double = 26
    var fontWeight: ChapterTitleWeight = .semibold
    /// 标题行高倍数。
    var lineHeight: Double = 1.35
    var alignment: ChapterTitleAlignment = .center
    /// 标题字体是否跟随正文字体（nil 视为跟随，兼容旧数据）。
    var titleFontFollowsBody: Bool?
    /// 标题独立字体：系统预设或自定义字体。
    var titleFontID: ReaderFontStyle?
    var titleCustomFontPostScriptName: String?

    init() {}

    private enum CodingKeys: String, CodingKey {
        case titleTopSpacing, titleBottomSpacing, numberNameSpacing
        case fontSize, fontWeight, lineHeight, alignment
        case titleFontFollowsBody, titleFontID, titleCustomFontPostScriptName
        /// 1.0.1 及更早版本的「Logo 下方间距」，仅在解码时用于迁移。
        case logoBottomSpacing
    }

    /// 自定义解码：旧版本保存的是 `logoBottomSpacing`（只对带 Logo 的 EPUB 生效），
    /// 升级后统一迁移为 `titleTopSpacing`，避免用户已调好的间距被重置为默认值。
    /// 这里全部使用 `decodeIfPresent`，任何一个字段缺失都不会让整份阅读设置解码失败。
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        if let value = try c.decodeIfPresent(Double.self, forKey: .titleTopSpacing) {
            titleTopSpacing = value
        } else {
            titleTopSpacing = try c.decodeIfPresent(Double.self, forKey: .logoBottomSpacing) ?? 18
        }
        titleBottomSpacing = try c.decodeIfPresent(Double.self, forKey: .titleBottomSpacing) ?? 28
        numberNameSpacing = try c.decodeIfPresent(Double.self, forKey: .numberNameSpacing) ?? 10
        fontSize = try c.decodeIfPresent(Double.self, forKey: .fontSize) ?? 26
        fontWeight = try c.decodeIfPresent(ChapterTitleWeight.self, forKey: .fontWeight) ?? .semibold
        lineHeight = try c.decodeIfPresent(Double.self, forKey: .lineHeight) ?? 1.35
        alignment = try c.decodeIfPresent(ChapterTitleAlignment.self, forKey: .alignment) ?? .center
        titleFontFollowsBody = try c.decodeIfPresent(Bool.self, forKey: .titleFontFollowsBody)
        titleFontID = try c.decodeIfPresent(ReaderFontStyle.self, forKey: .titleFontID)
        titleCustomFontPostScriptName = try c.decodeIfPresent(String.self, forKey: .titleCustomFontPostScriptName)
    }

    /// 编码只写新字段；旧字段 `logoBottomSpacing` 仅作为解码兼容入口存在。
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(titleTopSpacing, forKey: .titleTopSpacing)
        try c.encode(titleBottomSpacing, forKey: .titleBottomSpacing)
        try c.encode(numberNameSpacing, forKey: .numberNameSpacing)
        try c.encode(fontSize, forKey: .fontSize)
        try c.encode(fontWeight, forKey: .fontWeight)
        try c.encode(lineHeight, forKey: .lineHeight)
        try c.encode(alignment, forKey: .alignment)
        try c.encodeIfPresent(titleFontFollowsBody, forKey: .titleFontFollowsBody)
        try c.encodeIfPresent(titleFontID, forKey: .titleFontID)
        try c.encodeIfPresent(titleCustomFontPostScriptName, forKey: .titleCustomFontPostScriptName)
    }

    var followsBodyFont: Bool {
        get { titleFontFollowsBody ?? true }
        set { titleFontFollowsBody = newValue }
    }

    var resolvedTitleFontID: ReaderFontStyle {
        let id = titleFontID ?? .system
        return id.isAvailablePreset ? id : .system
    }
}

/// 页眉 / 页脚可显示的内容变量。
enum HeaderFooterItem: String, Codable, CaseIterable, Identifiable, Sendable {
    case none
    case bookTitle
    case author
    case chapterTitle
    case chapterNumber
    case chapterProgress
    case date
    case time
    case weekday
    case totalPages
    case progress
    case batteryLevel
    case batteryIcon
    case batteryIconText

    var id: String { rawValue }

    var title: String {
        switch self {
        case .none: return "不显示"
        case .bookTitle: return "书名"
        case .author: return "作者"
        case .chapterTitle: return "章节名"
        case .chapterNumber: return "章节数"
        case .chapterProgress: return "本章页数"
        case .date: return "当前日期"
        case .time: return "当前时间"
        case .weekday: return "星期"
        case .totalPages: return "总页数"
        case .progress: return "总进度"
        case .batteryLevel: return "电量"
        case .batteryIcon: return "电量图标"
        case .batteryIconText: return "电量图标（数字）"
        }
    }

    /// 设置面板中的分组顺序。
    static let groupedItems: [HeaderFooterGroup] = [
        HeaderFooterGroup(title: "基础", items: [.bookTitle, .chapterTitle]),
        HeaderFooterGroup(title: "进度", items: [.chapterProgress, .progress]),
        HeaderFooterGroup(title: "章节", items: [.chapterNumber]),
        HeaderFooterGroup(title: "时间", items: [.time, .date, .weekday]),
        HeaderFooterGroup(title: "电量", items: [.batteryLevel, .batteryIcon, .batteryIconText]),
        HeaderFooterGroup(title: "其他", items: [.none, .author, .totalPages])
    ]

    /// 是否仅适用于页脚。
    var footerOnly: Bool {
        switch self {
        case .totalPages, .progress, .chapterProgress: return true
        default: return false
        }
    }
}

/// 页眉页脚设置面板中的内容分组。
struct HeaderFooterGroup: Identifiable, Sendable {
    let title: String
    let items: [HeaderFooterItem]
    var id: String { title }
}

/// 单本书的排版配置，同时也是全局默认配置的结构。
/// 所有字段均带默认值，并通过自定义解码兼容旧版本数据。
struct ReadingSettings: Codable, Equatable, Sendable {
    var fontID: ReaderFontStyle = .system
    var customFontPostScriptName: String?
    var fontSize: Double = 19
    var fontWeight: Double = 0
    var lineSpacing: Double = 0.42
    var letterSpacing: Double = 0
    var paragraphSpacing: Double = 0.55
    var paragraphSpacingBefore: Double = 0
    var firstLineIndent: Double = 2

    /// 正文左右边距独立控制（仅作用于正文，不影响页眉页脚）。
    var leftMargin: Double = 22
    var rightMargin: Double = 22
    /// 正文上下边距独立控制（仅作用于正文，不影响页眉页脚）。
    var topMargin: Double = 10
    var bottomMargin: Double = 10

    /// 旧版本字段，仅用于兼容解码与迁移。
    var horizontalMargin: Double = 22
    var verticalMargin: Double = 26

    var alignment: ParagraphAlignment = .justified
    /// 正文两端对齐开关；关闭后正文按 alignment（两端对齐则回退左对齐）。
    var justifyEnabled: Bool = true

    var transitionType: PageTransitionType = .curl
    var readingMode: ReadingMode = .paged
    var themeID: String = "sepia"
    /// 段评气泡样式，仅影响正文叠加层，不参与分页计算。
    var paragraphCommentStyle: ParagraphCommentStyle = .rounded

    /// 长按文本选择开关。
    var textSelectionEnabled: Bool = true
    /// 选择菜单中的查词典入口。
    var dictionaryEnabled: Bool = true

    /// 全屏九宫格点击翻页区域配置（中间固定菜单）。
    var tapZones: TapZoneSettings = TapZoneSettings.default

    var showHeader: Bool = true
    var showFooter: Bool = true
    var showPageNumber: Bool = true
    var showChapterTitle: Bool = true

    var headerLeft: HeaderFooterItem = .chapterTitle
    var headerCenter: HeaderFooterItem = .none
    var headerRight: HeaderFooterItem = .time
    var footerLeft: HeaderFooterItem = .batteryIcon
    var footerCenter: HeaderFooterItem = .chapterProgress
    var footerRight: HeaderFooterItem = .progress

    var headerFontSize: Double = 11
    var footerFontSize: Double = 11
    var headerOpacity: Double = 0.55
    var footerOpacity: Double = 0.55
    /// nil 表示跟随主题辅助色。
    var headerColorHex: String?
    var footerColorHex: String?
    var headerDivider: Bool = false
    var footerDivider: Bool = false

    /// 章节标题的独立样式。
    var chapterTitle = ChapterTitleSettings()

    var maxContentWidth: Double = 720
    var autoHideToolbar: Bool = true
    var keepScreenAwake: Bool = true
    var brightnessFollowTheme: Bool = false
    var followsSystemAppearance: Bool = false

    init() {}

    private enum CodingKeys: String, CodingKey {
        case fontID, customFontPostScriptName, fontSize, fontWeight
        case lineSpacing, letterSpacing, paragraphSpacing, paragraphSpacingBefore, firstLineIndent
        case leftMargin, rightMargin, topMargin, bottomMargin, horizontalMargin, verticalMargin
        case alignment, justifyEnabled
        case transitionType, readingMode, themeID
        case paragraphCommentStyle
        case textSelectionEnabled, dictionaryEnabled
        case tapZones
        case showHeader, showFooter, showPageNumber, showChapterTitle
        case headerLeft, headerCenter, headerRight
        case footerLeft, footerCenter, footerRight
        case headerFontSize, footerFontSize, headerOpacity, footerOpacity
        case headerColorHex, footerColorHex, headerDivider, footerDivider
        case chapterTitle
        case maxContentWidth, autoHideToolbar, keepScreenAwake
        case brightnessFollowTheme, followsSystemAppearance
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let legacyHorizontal = try c.decodeIfPresent(Double.self, forKey: .horizontalMargin) ?? 22
        let decodedAlignment = try c.decodeIfPresent(ParagraphAlignment.self, forKey: .alignment) ?? .justified

        let decodedFontID = try c.decodeIfPresent(ReaderFontStyle.self, forKey: .fontID) ?? .system
        // 旧版本保存的宋体/楷体/黑体/圆体已下线，统一回退系统字体。
        fontID = decodedFontID.isAvailablePreset ? decodedFontID : .system
        customFontPostScriptName = try c.decodeIfPresent(String.self, forKey: .customFontPostScriptName)
        fontSize = try c.decodeIfPresent(Double.self, forKey: .fontSize) ?? 19
        fontWeight = try c.decodeIfPresent(Double.self, forKey: .fontWeight) ?? 0
        lineSpacing = try c.decodeIfPresent(Double.self, forKey: .lineSpacing) ?? 0.42
        letterSpacing = try c.decodeIfPresent(Double.self, forKey: .letterSpacing) ?? 0
        paragraphSpacing = try c.decodeIfPresent(Double.self, forKey: .paragraphSpacing) ?? 0.55
        paragraphSpacingBefore = try c.decodeIfPresent(Double.self, forKey: .paragraphSpacingBefore) ?? 0
        firstLineIndent = try c.decodeIfPresent(Double.self, forKey: .firstLineIndent) ?? 2

        leftMargin = try c.decodeIfPresent(Double.self, forKey: .leftMargin) ?? legacyHorizontal
        rightMargin = try c.decodeIfPresent(Double.self, forKey: .rightMargin) ?? legacyHorizontal
        topMargin = try c.decodeIfPresent(Double.self, forKey: .topMargin) ?? 10
        bottomMargin = try c.decodeIfPresent(Double.self, forKey: .bottomMargin) ?? 10
        horizontalMargin = legacyHorizontal
        verticalMargin = try c.decodeIfPresent(Double.self, forKey: .verticalMargin) ?? 26

        alignment = decodedAlignment
        justifyEnabled = try c.decodeIfPresent(Bool.self, forKey: .justifyEnabled) ?? (decodedAlignment == .justified)

        transitionType = try c.decodeIfPresent(PageTransitionType.self, forKey: .transitionType) ?? .curl
        readingMode = try c.decodeIfPresent(ReadingMode.self, forKey: .readingMode) ?? .paged
        themeID = try c.decodeIfPresent(String.self, forKey: .themeID) ?? "sepia"
        paragraphCommentStyle = try c.decodeIfPresent(ParagraphCommentStyle.self,
                                                      forKey: .paragraphCommentStyle) ?? .rounded
        textSelectionEnabled = try c.decodeIfPresent(Bool.self, forKey: .textSelectionEnabled) ?? true
        dictionaryEnabled = try c.decodeIfPresent(Bool.self, forKey: .dictionaryEnabled) ?? true
        tapZones = try c.decodeIfPresent(TapZoneSettings.self, forKey: .tapZones) ?? .default

        showHeader = try c.decodeIfPresent(Bool.self, forKey: .showHeader) ?? true
        showFooter = try c.decodeIfPresent(Bool.self, forKey: .showFooter) ?? true
        showPageNumber = try c.decodeIfPresent(Bool.self, forKey: .showPageNumber) ?? true
        showChapterTitle = try c.decodeIfPresent(Bool.self, forKey: .showChapterTitle) ?? true

        headerLeft = Self.decodeHeaderItem(c, .headerLeft) ?? .chapterTitle
        headerCenter = Self.decodeHeaderItem(c, .headerCenter) ?? .none
        headerRight = Self.decodeHeaderItem(c, .headerRight) ?? .time
        // 页眉不支持总页数 / 进度等页脚专属内容。
        if headerLeft.footerOnly { headerLeft = .none }
        if headerCenter.footerOnly { headerCenter = .none }
        if headerRight.footerOnly { headerRight = .none }
        footerLeft = Self.decodeHeaderItem(c, .footerLeft) ?? .batteryIcon
        footerCenter = Self.decodeHeaderItem(c, .footerCenter) ?? .chapterProgress
        footerRight = Self.decodeHeaderItem(c, .footerRight) ?? .progress

        headerFontSize = try c.decodeIfPresent(Double.self, forKey: .headerFontSize) ?? 11
        footerFontSize = try c.decodeIfPresent(Double.self, forKey: .footerFontSize) ?? 11
        headerOpacity = try c.decodeIfPresent(Double.self, forKey: .headerOpacity) ?? 0.55
        footerOpacity = try c.decodeIfPresent(Double.self, forKey: .footerOpacity) ?? 0.55
        headerColorHex = try c.decodeIfPresent(String.self, forKey: .headerColorHex)
        footerColorHex = try c.decodeIfPresent(String.self, forKey: .footerColorHex)
        headerDivider = try c.decodeIfPresent(Bool.self, forKey: .headerDivider) ?? false
        footerDivider = try c.decodeIfPresent(Bool.self, forKey: .footerDivider) ?? false
        chapterTitle = try c.decodeIfPresent(ChapterTitleSettings.self, forKey: .chapterTitle) ?? ChapterTitleSettings()

        maxContentWidth = try c.decodeIfPresent(Double.self, forKey: .maxContentWidth) ?? 720
        autoHideToolbar = try c.decodeIfPresent(Bool.self, forKey: .autoHideToolbar) ?? true
        keepScreenAwake = try c.decodeIfPresent(Bool.self, forKey: .keepScreenAwake) ?? true
        brightnessFollowTheme = try c.decodeIfPresent(Bool.self, forKey: .brightnessFollowTheme) ?? false
        followsSystemAppearance = try c.decodeIfPresent(Bool.self, forKey: .followsSystemAppearance) ?? false
    }

    /// 容错解码页眉页脚内容：已移除或未知的选项返回 nil，避免整份设置解码失败。
    private static func decodeHeaderItem(_ container: KeyedDecodingContainer<CodingKeys>,
                                         _ key: CodingKeys) -> HeaderFooterItem? {
        guard let raw = (try? container.decodeIfPresent(String.self, forKey: key)) ?? nil else { return nil }
        return HeaderFooterItem(rawValue: raw)
    }

    /// 正文实际使用的对齐方式。关闭两端对齐时回退为左对齐。
    var resolvedAlignment: ParagraphAlignment {
        if justifyEnabled { return .justified }
        return alignment == .justified ? .leading : alignment
    }

    /// 页眉栏高度（包含分隔线占位）。
    var headerBarHeight: CGFloat {
        guard showHeader else { return 0 }
        return max(18, CGFloat(headerFontSize) * 1.75) + (headerDivider ? 7 : 0)
    }

    /// 页脚栏高度（包含分隔线占位）。
    var footerBarHeight: CGFloat {
        guard showFooter else { return 0 }
        return max(18, CGFloat(footerFontSize) * 1.75) + (footerDivider ? 7 : 0)
    }

    /// 影响分页结果的排版指纹，用于判断缓存是否失效。
    var layoutSignature: String {
        [
            fontID.rawValue,
            customFontPostScriptName ?? "",
            String(format: "%.2f", fontSize),
            String(format: "%.2f", fontWeight),
            String(format: "%.3f", lineSpacing),
            String(format: "%.2f", letterSpacing),
            String(format: "%.2f", paragraphSpacing),
            String(format: "%.2f", paragraphSpacingBefore),
            String(format: "%.2f", firstLineIndent),
            String(format: "%.1f", leftMargin),
            String(format: "%.1f", rightMargin),
            String(format: "%.1f", topMargin),
            String(format: "%.1f", bottomMargin),
            resolvedAlignment.rawValue,
            showHeader ? "h1" : "h0",
            showFooter ? "f1" : "f0",
            String(format: "%.1f", headerFontSize),
            String(format: "%.1f", footerFontSize),
            headerDivider ? "hd1" : "hd0",
            footerDivider ? "fd1" : "fd0",
            String(format: "%.1f", chapterTitle.titleTopSpacing),
            String(format: "%.1f", chapterTitle.titleBottomSpacing),
            String(format: "%.1f", chapterTitle.numberNameSpacing),
            String(format: "%.1f", chapterTitle.fontSize),
            chapterTitle.fontWeight.rawValue,
            String(format: "%.2f", chapterTitle.lineHeight),
            chapterTitle.alignment.rawValue,
            chapterTitle.followsBodyFont ? "tf1" : "tf0",
            chapterTitle.resolvedTitleFontID.rawValue,
            chapterTitle.titleCustomFontPostScriptName ?? "",
            showChapterTitle ? "t1" : "t0",
            String(format: "%.0f", maxContentWidth)
        ].joined(separator: "|")
    }
}
