import Foundation

/// 详情页需要的原始输入。
///
/// 单独抽出来是为了让「字段缺失怎么显示」这件事可以离线测试，
/// 不必构造 SwiftData 的 `Book`。
struct BookDetailInput {
    var formatName: String
    var fileSizeBytes: Int64?
    /// 真实章节总数（spine 章节数，不是目录条目数）。
    var chapterCount: Int
    /// 目录里的第一章 / 最后一章标题，由 `ChapterSpan` 解析得到。
    var firstChapterTitle: String?
    var lastChapterTitle: String?
    var addedDate: Date
    var lastReadDate: Date?
    var progress: Double
    var hasStarted: Bool
}

/// 详情页最终展示的文案。所有字段都是「可以直接放进 Text」的字符串。
struct BookDetailInfo: Equatable {
    var formatText: String
    var fileSizeText: String
    var chapterCountText: String
    var firstChapterText: String
    var lastChapterText: String
    var addedDateText: String
    var lastReadText: String
    var progressText: String
    /// 0…1，用于进度条；未开始时为 0。
    var progressFraction: Double

    static let noChapters = "暂无章节"
    static let noCatalog = "暂无目录"
    static let noSummary = "暂无简介"

    static func build(from input: BookDetailInput, timeZone: TimeZone = .current) -> BookDetailInfo {
        let hasChapters = input.chapterCount > 0
        let progress = input.progress.isFinite ? min(max(input.progress, 0), 1) : 0
        let lastRead = input.hasStarted ? BookDateFormat.string(input.lastReadDate, timeZone: timeZone) : ""

        func chapterTitle(_ raw: String?) -> String {
            let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return trimmed.isEmpty ? "未命名章节" : trimmed
        }

        return BookDetailInfo(
            formatText: input.formatName,
            fileSizeText: FileSizeFormatter.string(bytes: input.fileSizeBytes) ?? "无法读取",
            chapterCountText: hasChapters ? "\(input.chapterCount) 章" : noChapters,
            firstChapterText: hasChapters ? chapterTitle(input.firstChapterTitle) : noCatalog,
            lastChapterText: hasChapters ? chapterTitle(input.lastChapterTitle) : noCatalog,
            addedDateText: BookDateFormat.string(input.addedDate, timeZone: timeZone),
            lastReadText: lastRead.isEmpty ? "暂无阅读记录" : lastRead,
            progressText: input.hasStarted ? "\(Int((progress * 100).rounded()))%" : "尚未阅读",
            progressFraction: input.hasStarted ? progress : 0)
    }
}

/// 文件大小格式化。
enum FileSizeFormatter {
    private static let units = ["B", "KB", "MB", "GB"]

    /// `nil` 或负数返回 `nil`，由调用方决定占位文案。
    static func string(bytes: Int64?) -> String? {
        guard let bytes, bytes >= 0 else { return nil }
        guard bytes >= 1024 else { return "\(bytes) B" }
        var value = Double(bytes)
        var index = 0
        while value >= 1024, index < units.count - 1 {
            value /= 1024
            index += 1
        }
        let rounded = (value * 10).rounded() / 10
        if rounded == rounded.rounded() {
            return "\(Int(rounded)) \(units[index])"
        }
        return String(format: "%.1f %@", rounded, units[index])
    }
}

/// 统一的中文日期：`2026年12月5日`。
enum BookDateFormat {
    static func string(_ date: Date?, timeZone: TimeZone = .current) -> String {
        guard let date else { return "" }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = timeZone
        formatter.dateFormat = "yyyy年M月d日"
        return formatter.string(from: date)
    }
}

/// 从目录标题里挑出「第一章」和「最后一章」。
///
/// 直接取目录首末项会撞上封面、封底、版权页、地图、人物介绍这类前置内容，
/// 用户看到的「首章」就变成了「封面」。这里先剔除明显的边界页，
/// 再优先匹配带章节号的标题（第X章 / 第X节 / 第X回 / Chapter N）。
enum ChapterSpan {
    private static let boundaryKeywords = [
        "封面", "封底", "版权", "扉页", "目录", "前言页",
        "cover", "title page", "copyright", "contents"
    ]

    /// 章 / 节 / 回 / 篇 / 话 是正文单元；「卷」只是分部，优先级更低。
    ///
    /// 除了「第 12 章」，不少漫画源直接用阿拉伯数字编号（如「001 穿越成烂人」），
    /// 这里一并识别，否则会退回目录首末项，把中间的公告当成首章 / 最新章。
    private static let chapterPattern = try? NSRegularExpression(
        pattern: "第\\s*[0-9０-９零〇一二三四五六七八九十百千万两]+\\s*[章节回篇话]"
            + "|^\\s*[0-9０-９]{1,4}\\s*[章节回篇话]"
            + "|^\\s*[0-9０-９]{1,4}[.、:：]\\s*\\S"
            + "|^\\s*[0-9０-９]{1,4}(?!\\s*[年月日号])\\s+\\S"
            + "|^\\s*[0-9０-９]{1,3}(?![0-9０-９])"
            + "|(?i)(^|[^a-z])chapter\\s*\\d+")

    private static let volumePattern = try? NSRegularExpression(
        pattern: "第\\s*[0-9０-９零〇一二三四五六七八九十百千万两]+\\s*卷")

    /// TXT 超长章节会拆成「原章名（续）」「原章名（续 2）」等分段。
    /// 这些是同一章的续页，不应参与「首章 / 最新章」挑选。
    private static let continuationSuffix = try? NSRegularExpression(
        pattern: "[（(]\\s*续(?:\\s*\\d+)?\\s*[）)]\\s*$")

    struct Span: Equatable {
        var first: String?
        var last: String?
    }

    static func resolve(from rawTitles: [String]) -> Span {
        let cleaned = rawTitles.compactMap { title -> String? in
            let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        guard !cleaned.isEmpty else { return Span(first: nil, last: nil) }

        let meaningful = cleaned.filter { !isBoundaryPage($0) }
        let primary = meaningful.filter { !isContinuationTitle($0) }
        let pool = primary.isEmpty ? (meaningful.isEmpty ? cleaned : meaningful) : primary

        let chapters = pool.filter { isChapterLike($0) }
        if !chapters.isEmpty {
            return Span(first: chapters.first, last: chapters.last)
        }
        // 只有「第X卷」时退一步用卷；连卷都没有就退回目录首末。
        let volumes = pool.filter { matches($0, volumePattern) }
        let source = volumes.isEmpty ? pool : volumes
        return Span(first: source.first, last: source.last)
    }

    static func isBoundaryPage(_ title: String) -> Bool {
        let lowered = title.lowercased()
        return boundaryKeywords.contains { lowered.contains($0) }
    }

    static func isContinuationTitle(_ title: String) -> Bool {
        matches(title, continuationSuffix)
    }

    static func isChapterLike(_ title: String) -> Bool {
        matches(title, chapterPattern)
    }

    private static func matches(_ title: String, _ pattern: NSRegularExpression?) -> Bool {
        guard let pattern else { return false }
        let range = NSRange(location: 0, length: (title as NSString).length)
        return pattern.firstMatch(in: title, range: range) != nil
    }
}
