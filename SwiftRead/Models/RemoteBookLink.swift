import Foundation

/// 远程书籍的来源信息。
///
/// 存进书架 `Book` 后，即使书源列表刷新、书源 ID 变化，也能靠 `sourceURL` + `bookURL`
/// 重新找回这本书；`requestSpec` 保留详情页的对象型请求（POST / 自定义 header）。
struct RemoteBookLink: Codable, Hashable {
    var sourceID: UUID
    var sourceURL: String
    var sourceName: String
    var bookURL: String
    var bookName: String
    var author: String
    var coverURL: String
    var intro: String
    /// `bookUrl` 规则返回 `{url, method, body}` 时保存，详情/目录/正文沿用同一份请求。
    var requestSpec: LegadoRequestSpec?
    /// 是否漫画源书籍。
    ///
    /// 用可选类型而不是带默认值的 Bool：旧数据（升级前入架的书）没有这个键，
    /// 可选类型能让 `JSONDecoder` 正常解出 nil，不需要写自定义解码器，
    /// 也就不需要动 SwiftData 模型（避免迁移风险）。
    ///
    /// 写入时取 `BookSourceContentKindStore` 的识别结果，而不是原始
    /// `bookSourceType` —— 后者对松子漫画这类源是 0，会把漫画记成小说。
    var isComic: Bool?

    init(sourceID: UUID,
         sourceURL: String,
         sourceName: String,
         bookURL: String,
         bookName: String,
         author: String = "",
         coverURL: String = "",
         intro: String = "",
         requestSpec: LegadoRequestSpec? = nil,
         isComic: Bool? = nil) {
        self.sourceID = sourceID
        self.sourceURL = sourceURL
        self.sourceName = sourceName
        self.bookURL = bookURL
        self.bookName = bookName
        self.author = author
        self.coverURL = coverURL
        self.intro = intro
        self.requestSpec = requestSpec
        self.isComic = isComic
    }

    /// 入架时记录识别结果。
    ///
    /// 这里用 `nonisolated` 的纯静态判定而不是 `BookSourceContentKindStore.shared`：
    /// 构造函数可能在任何线程被调用，而类型存储是 @MainActor 隔离的。
    /// 手动覆盖属于「用户后来的显式选择」，由 `resolvedIsComic(sources:)`
    /// 在阅读时以 MainActor 上下文重新求值，不会丢。
    init(book: RemoteBook, source: BookSource) {
        self.init(sourceID: source.id,
                  sourceURL: source.sourceURL,
                  sourceName: source.name,
                  bookURL: book.bookURL,
                  bookName: book.name,
                  author: book.author,
                  coverURL: book.coverURL,
                  intro: book.intro,
                  requestSpec: book.requestSpec,
                  // 不用原始 bookSourceType：松子漫画声明为 0，只看字段会记成小说，
                  // 之后打开书籍就再也走不到漫画链路了。
                  isComic: BookContentKindDetector.detect(source).kind == .comic)
    }

    /// 用详情页拿到的完整元信息补全书架记录。
    ///
    /// 搜索结果里的封面、简介经常只是占位值或截断值，不能在入架时覆盖详情页结果；
    /// 反过来，详情规则没命中的空值也不能把已有数据清空。
    mutating func mergeMetadata(name: String? = nil,
                                author: String? = nil,
                                coverURL: String? = nil,
                                intro: String? = nil) {
        if let name = normalizedMetadata(name),
           !LegadoTextNormalizer.isNavigationLabel(name) {
            bookName = name
        }
        if let author = normalizedMetadata(author) {
            self.author = author
        }
        if let coverURL = normalizedMetadata(coverURL) {
            self.coverURL = coverURL
        }
        guard let intro else { return }
        let normalized = LegadoTextNormalizer.normalizeIntro(intro)
        guard !normalized.isEmpty else { return }
        let current = LegadoTextNormalizer.normalizeIntro(self.intro)
        if LegadoTextNormalizer.isCompleteIntro(normalized)
            || !LegadoTextNormalizer.isCompleteIntro(current) {
            self.intro = normalized
        }
    }

    private func normalizedMetadata(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else { return nil }
        return trimmed
    }

    /// 回到 `BookSourceService` 需要的远程书籍模型。
    var remoteBook: RemoteBook {
        RemoteBook(sourceID: sourceID,
                   name: bookName,
                   author: author,
                   kind: "",
                   intro: intro,
                   coverURL: coverURL,
                   bookURL: bookURL,
                   lastChapter: "",
                   requestSpec: requestSpec)
    }

    static func decode(_ data: Data?) -> RemoteBookLink? {
        guard let data else { return nil }
        return try? JSONDecoder().decode(RemoteBookLink.self, from: data)
    }

    func encoded() -> Data? {
        try? JSONEncoder().encode(self)
    }

    /// 书架去重键：同一书源下的同一本书只保留一条。
    var shelfKey: String { "\(sourceURL)#\(bookURL)" }

    /// 在书源列表里找回来源书源。
    ///
    /// 书源被删除后重新导入会换 `id`，所以先按 ID 精确匹配，再按 `sourceURL` 兜底；
    /// 两者都不命中说明书源已不存在，调用方应展示「书源已删除」而不是把它当本地书。
    func source(in sources: [BookSource]) -> BookSource? {
        if let byID = sources.first(where: { $0.id == sourceID }), byID.sourceURL == sourceURL {
            return byID
        }
        return sources.first { $0.sourceURL == sourceURL }
    }

    /// 是否漫画书籍（决定进入漫画阅读器还是小说阅读器）。
    ///
    /// 判定顺序（任一命中即漫画）：
    /// 1. 入架时记录的 `isComic` —— 入架那一刻的识别结果，最可靠；
    /// 2. 当前书源仍被识别为漫画源 —— 覆盖旧数据（升级前入架时没记这个字段）。
    ///
    /// 第 2 步必须走 `BookSourceContentKindStore` 而不是 `type == 2`：
    /// 否则松子漫画（声明 0）的旧书永远被判成小说。
    /// 判定放在 MainActor 上，因为类型存储是 @MainActor 隔离的。
    @MainActor
    func resolvedIsComic(sources: [BookSource]) -> Bool {
        if let isComic { return isComic }
        guard let source = source(in: sources) else { return false }
        return BookSourceContentKindStore.shared.kind(of: source) == .comic
    }

    /// 书架渲染专用的快速版本：走 `BookSourceStore` 的 URL 索引，O(1) 找源。
    ///
    /// 书架每行都会调用它（`BookListRow` / 网格角标），原来每行都线性扫
    /// 200 个书源，切页重建时是主要卡顿来源之一。绝大多数书入架时已记了
    /// `isComic`，连索引都不用查；只有升级前的老书才需要回退找源。
    @MainActor
    func resolvedIsComic(store: BookSourceStore) -> Bool {
        if let isComic { return isComic }
        guard let source = store.source(url: sourceURL) else { return false }
        return BookSourceContentKindStore.shared.kind(of: source) == .comic
    }
}

/// 章节定位：目录刷新后优先按稳定 ID 找回上次读的那一章。
///
/// 远程章节的唯一标识不是 URL（松鹤所有章节共用一个 POST 地址），
/// 而是 `RemoteChapter.id`（url + 章节名 + body）。章节数变化时，
/// 旧索引可能指向别的章，必须先用 ID 找，找不到才退回索引。
enum ChapterLocator {
    /// 优先按稳定章节 ID 找回位置；旧章节已不在目录里时才退回索引。
    static func index(preferredKey: String?,
                      storedIndex: Int,
                      chapterKeys: [String]) -> Int {
        let count = chapterKeys.count
        guard count > 0 else { return 0 }
        if let key = preferredKey, !key.isEmpty,
           let matched = chapterKeys.firstIndex(of: key) {
            return matched
        }
        return min(max(storedIndex, 0), count - 1)
    }
}

/// 远程目录 → 阅读器章节模型。
///
/// 阅读器只认 `[Chapter]`（Int 索引）与 `ChapterContent`；远程书源给的是带 URL / 请求体的
/// `RemoteChapter`。这一层只做映射，不改变阅读器对章节的任何假设。
enum RemoteChapterMapper {
    static func chapters(from remote: [RemoteChapter]) -> [Chapter] {
        remote.enumerated().map { offset, item in
            Chapter(index: offset,
                    title: item.name,
                    level: 1,
                    charCount: 0,
                    isContinuation: false,
                    href: item.url)
        }
    }

    /// 远程正文清洗：统一换行、去掉残留的全角空格与首尾空白。
    /// 不做「删广告行」这类判断——那属于 ContentQuality 的诊断与替换净化规则。
    static func normalize(_ text: String) -> String {
        text.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .replacingOccurrences(of: "\u{3000}", with: "  ")
            .components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .joined(separator: "\n")
    }

    // MARK: - 章节标题去重

    /// 书源正文常自带章节标题行（有的站点还把序号与章名拆成两行）。
    /// 阅读器插入自己的标题段落后，若不清理正文开头的一致标题行，
    /// 「第一章 陨落的天才」就会连显两次。
    ///
    /// 只处理正文开头区域（最多两轮、每轮最多 3 行拼接比对）：
    /// 标准化后完全一致才删，部分相似一律保留；正文中段的同名内容不受影响。
    /// 空行与全角空格已由 normalize 清洗，这里按行扫描即可。
    static func strippingDuplicateTitle(from text: String, title: String) -> String {
        let key = titleKey(title)
        guard !key.isEmpty else { return text }
        var lines = text.components(separatedBy: "\n")
        var cursor = 0
        var removed = false
        var rounds = 0
        while rounds < 2 {
            while cursor < lines.count,
                  lines[cursor].trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                cursor += 1
            }
            guard cursor < lines.count else { break }
            // 优先尝试多行拼接（序号与章名拆行的情况），再退回单行。
            var matched = 0
            let maxSpan = min(3, lines.count - cursor)
            for span in stride(from: maxSpan, through: 1, by: -1) {
                let joined = (0..<span).map { lines[cursor + $0] }.joined()
                if titleKey(joined) == key {
                    matched = span
                    break
                }
            }
            guard matched > 0 else { break }
            cursor += matched
            removed = true
            rounds += 1
        }
        guard removed else { return text }
        return lines[cursor...].joined(separator: "\n")
    }

    /// 标题比对键：剥残留标签、解常见空白实体、全角转半角、去全部空白、忽略大小写。
    /// 只用于相等性判断，不影响用户实际看到的标题文本。
    static func titleKey(_ raw: String) -> String {
        var s = raw
        if s.contains("<") {
            s = s.replacingOccurrences(of: "<[^>]*>", with: "", options: [.regularExpression, .caseInsensitive])
        }
        for entity in ["&emsp;", "&ensp;", "&nbsp;", "&#12288;", "&#x3000;", "&#8194;", "&#8195;", "&#160;", "&#xa0;"] {
            s = s.replacingOccurrences(of: entity, with: " ", options: [.caseInsensitive])
        }
        s = s.replacingOccurrences(of: "&amp;", with: "&", options: .caseInsensitive)
        s = s.applyingTransform(.fullwidthToHalfwidth, reverse: false) ?? s
        let scalars = s.unicodeScalars.filter { !CharacterSet.whitespacesAndNewlines.contains($0) }
        return String(String.UnicodeScalarView(scalars)).lowercased()
    }
}

/// 远程阅读的可区分错误：正文为空、正文质量不合格、书源缺失。
enum RemoteReadError: LocalizedError {
    case sourceMissing(String)
    case emptyChapter
    case lowQuality(score: Int, characters: Int)
    case chapterMissing

    var errorDescription: String? {
        switch self {
        case .sourceMissing(let name):
            return "找不到书源「\(name)」，请在书源管理中确认它仍然存在并已启用。"
        case .emptyChapter:
            return "本章没有取到正文，可能是站点返回了空页面。"
        case .lowQuality(let score, let characters):
            return "本章只取到 \(characters) 字，质量 \(score) 分，疑似导航或广告页，已停止展示。"
        case .chapterMissing:
            return "目录中找不到这一章。"
        }
    }
}
