import Foundation
import UIKit

@MainActor
final class TXTDocument: BookDocument {
    let bookID: UUID
    let displayTitle: String
    let bookAuthor: String
    let totalCharacters: Int
    let chapters: [Chapter]
    let format: BookFormat = .txt

    private let index: TXTIndex
    private let data: Data
    private var contentCache: [String: ChapterContent] = [:]
    private var textPurifier: (@Sendable (String) -> String)?
    /// 章节目录索引，命中后直接取记录，避免每次线性查找。
    private lazy var recordLookup: [Int: TXTChapterRecord] = {
        var map: [Int: TXTChapterRecord] = [:]
        for (offset, record) in index.chapters.enumerated() { map[offset] = record }
        return map
    }()

    func setTextPurifier(_ purifier: ((String) -> String)?) {
        textPurifier = purifier
        contentCache.removeAll()
    }

    private init(bookID: UUID,
                 title: String,
                 author: String,
                 data: Data,
                 index: TXTIndex) {
        self.bookID = bookID
        self.displayTitle = title
        self.bookAuthor = author
        self.data = data
        self.index = index
        self.totalCharacters = index.totalCharacters
        self.chapters = index.chapters.enumerated().map { offset, record in
            Chapter(index: offset,
                    title: record.title,
                    level: record.level,
                    charCount: record.charCount,
                    isContinuation: record.isContinuation)
        }
    }

    /// 打开 TXT：索引缺失、版本过期或目录规则变化时在后台重建，避免主线程扫描大文件。
    static func open(bookID: UUID,
                     url: URL,
                     title: String,
                     author: String,
                     cachedIndex: TXTIndex?) async throws -> TXTDocument {
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else {
            throw BookDocumentError.fileNotFound
        }
        let ruleVersion = DirectoryRuleStore.shared.versionToken
        let matcher = HeadingMatcher.current()
        let index: TXTIndex
        if let cachedIndex,
           cachedIndex.byteLength == data.count,
           cachedIndex.version == TXTIndexer.indexVersion,
           !cachedIndex.chapters.isEmpty,
           cachedIndex.ruleVersion == ruleVersion {
            index = cachedIndex
        } else {
            index = try await Task.detached(priority: .userInitiated) {
                try TXTIndexer.index(data: data, matcher: matcher, ruleVersion: ruleVersion)
            }.value
            TXTIndexStore.save(index, bookID: bookID)
        }
        return TXTDocument(bookID: bookID, title: title, author: author, data: data, index: index)
    }

    func content(of chapterIndex: Int, includeChapterTitle: Bool) async throws -> ChapterContent {
        guard let record = recordLookup[chapterIndex] else {
            throw BookDocumentError.corruptedFile("章节不存在")
        }
        let key = "\(chapterIndex)-\(includeChapterTitle ? 1 : 0)"
        if let cached = contentCache[key] { return cached }

        guard var text = Self.decode(data: data,
                                     start: record.byteStart,
                                     end: record.byteEnd,
                                     encoding: index.encoding,
                                     unit: (index.encoding == .utf16LittleEndian || index.encoding == .utf16BigEndian) ? 2 : 1) else {
            throw BookDocumentError.unsupportedEncoding
        }

        text = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        if text.hasPrefix("\u{FEFF}") { text.removeFirst() }
        // 净化在切分段落前执行，支持跨行规则；仅处理正文纯文本。
        // 后台线程执行，避免大文本净化阻塞主线程。
        if let textPurifier {
            text = await Task.detached(priority: .userInitiated) { textPurifier(text) }.value
        }

        var lines = text.components(separatedBy: "\n")
        let builder = SemanticTextBuilder()

        if includeChapterTitle,
           let firstContentIndex = lines.firstIndex(where: { !$0.trimmed.isEmpty }),
           lines[firstContentIndex].trimmed == record.title {
            builder.addParagraph([SemanticRun(text: record.title)],
                                 role: .heading1,
                                 anchor: lines[firstContentIndex].trimmed)
            lines.removeSubrange(0...firstContentIndex)
        }

        for line in lines {
            let trimmed = line.trimmed
            guard !trimmed.isEmpty else { continue }
            builder.addParagraph([SemanticRun(text: trimmed)], role: .body)
        }

        var result = builder.build()
        if includeChapterTitle, !result.attributed.string.trimmed.isEmpty {
            // 标记阅读器生成的章节标题组件，供标题样式设置使用。
            let marked = NSMutableAttributedString(attributedString: result.attributed)
            if ChapterHeaderMarker.markExistingHeader(in: marked) {
                result = (marked, result.anchors)
            }
        }
        let hasBody: Bool = {
            let plain = result.attributed.string.trimmingCharacters(in: .whitespacesAndNewlines)
            if plain.isEmpty { return false }
            // 只有标题行也算「无正文」，交由阅读器跳过，避免出现空白章节。
            return plain != record.title.trimmed
        }()
        guard hasBody else { throw BookDocumentError.emptyChapter }

        let content = ChapterContent(chapterIndex: chapterIndex,
                                     title: record.title,
                                     attributed: result.attributed,
                                     plainText: result.attributed.string,
                                     anchors: result.anchors)
        if contentCache.count > 24 { contentCache.removeAll() }
        contentCache[key] = content
        return content
    }

    func refreshContent(of chapterIndex: Int, includeChapterTitle: Bool) async throws -> ChapterContent {
        ChapterContentCacheRefresh.invalidate(chapterIndex: chapterIndex, in: &contentCache)
        return try await content(of: chapterIndex, includeChapterTitle: includeChapterTitle)
    }

    func search(query: String, progress: @escaping (Double) -> Void) async -> [SearchResult] {
        let trimmed = query.trimmed
        guard trimmed.count >= 1 else { return [] }
        var results: [SearchResult] = []
        let total = max(index.chapters.count, 1)

        for (offset, record) in index.chapters.enumerated() {
            if Task.isCancelled { break }
            progress(Double(offset) / Double(total))
            guard let content = try? await content(of: offset, includeChapterTitle: true) else { continue }
            let text = content.plainText as NSString
            guard text.length > 0 else { continue }
            var searchRange = NSRange(location: 0, length: text.length)
            var matchesInChapter = 0
            while searchRange.length > 0, matchesInChapter < 30 {
                let found = text.range(of: trimmed, options: [.caseInsensitive], range: searchRange)
                if found.location == NSNotFound { break }
                let snippet = Self.snippet(in: text, around: found)
                results.append(SearchResult(chapterIndex: offset,
                                            chapterTitle: record.title,
                                            location: found.location,
                                            length: found.length,
                                            snippet: snippet,
                                            matchText: trimmed))
                matchesInChapter += 1
                let next = NSMaxRange(found)
                if next >= text.length { break }
                searchRange = NSRange(location: next, length: text.length - next)
                if results.count >= 300 { break }
            }
            if results.count >= 300 { break }
        }
        progress(1)
        return results
    }

    static func snippet(in text: NSString, around range: NSRange) -> String {
        let context = 28
        let start = max(0, range.location - context)
        let end = min(text.length, NSMaxRange(range) + context)
        var snippet = text.substring(with: NSRange(location: start, length: end - start))
        snippet = snippet.replacingOccurrences(of: "\n", with: " ")
        if start > 0 { snippet = "…" + snippet }
        if end < text.length { snippet += "…" }
        return snippet
    }

    /// 容错解码：切分点可能落在多字节字符中间（超长行分段），前后各让出少量字节直到可解码。
    nonisolated static func decode(data: Data,
                                   start: Int,
                                   end: Int,
                                   encoding: String.Encoding,
                                   unit: Int) -> String? {
        let lower = max(0, min(start, data.count))
        let upper = max(lower, min(end, data.count))
        guard upper > lower else { return nil }
        let maxNudge = 6
        for head in 0...maxNudge {
            let adjustedStart = min(lower + head * unit, upper)
            for tail in 0...maxNudge {
                let adjustedEnd = max(adjustedStart, upper - tail * unit)
                guard adjustedEnd > adjustedStart else { continue }
                if let text = String(data: data[adjustedStart..<adjustedEnd], encoding: encoding) {
                    return text
                }
            }
        }
        // 末尾字节不完整时逐字节回退一次。
        for tail in 1...16 {
            let adjustedEnd = upper - tail
            guard adjustedEnd > lower else { break }
            if let text = String(data: data[lower..<adjustedEnd], encoding: encoding) {
                return text
            }
        }
        return nil
    }
}

/// TXT 索引缓存，避免每次打开都重新扫描大文件。
enum TXTIndexStore {
    private static func url(for bookID: UUID) -> URL {
        AppPaths.library.appendingPathComponent("\(bookID.uuidString).txtindex.json")
    }

    static func load(bookID: UUID) -> TXTIndex? {
        guard let data = try? Data(contentsOf: url(for: bookID)),
              let index = try? JSONDecoder().decode(TXTIndex.self, from: data) else { return nil }
        return index
    }

    static func save(_ index: TXTIndex, bookID: UUID) {
        if let data = try? JSONEncoder().encode(index) {
            try? data.write(to: url(for: bookID), options: .atomic)
        }
    }

    static func remove(bookID: UUID) {
        try? FileManager.default.removeItem(at: url(for: bookID))
    }
}
