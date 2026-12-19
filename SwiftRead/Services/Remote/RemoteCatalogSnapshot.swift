import Foundation
import CryptoKit

/// 目录里的一章（持久化形态）。
///
/// 与 `RemoteChapter` 一一对应，但把 `id` 与 `anchor` 显式算出来：
/// - `id`：`url#章节名[#body]`，与 `RemoteChapter.id` 完全一致，用于按稳定 ID 认领同一章；
/// - `anchor`：`url[#body]`，**不含章节名**。标题被站点改动时 id 会变，anchor 不变，
///   这是区分「标题变化」和「一删一增」的唯一依据。
struct RemoteCatalogEntry: Codable, Hashable, Sendable {
    var name: String
    var url: String
    var requestBody: String?
    /// 完整章节请求规格（含 `type` / `headers` / `charset` 等）。
    /// 旧版快照只保存了 requestBody；七猫的 `type:"qm"` 一丢，正文规则就会拿到
    /// 明文而不是十六进制，表现为「没有获取到内容」。
    var requestSpec: LegadoRequestSpec?

    init(name: String,
         url: String,
         requestBody: String? = nil,
         requestSpec: LegadoRequestSpec? = nil) {
        self.name = name
        self.url = url
        self.requestBody = requestBody
        self.requestSpec = requestSpec
    }

    init(_ chapter: RemoteChapter) {
        let body = chapter.requestSpec?.body
        self.init(name: chapter.name,
                  url: chapter.url,
                  requestBody: (body?.isEmpty == false) ? body : nil,
                  requestSpec: chapter.requestSpec)
    }

    var id: String {
        if url.isEmpty { return name }
        if let requestBody, !requestBody.isEmpty { return "\(url)#\(name)#\(requestBody)" }
        return "\(url)#\(name)"
    }

    /// 章节地址 + 请求体。同一个 anchor 意味着「同一次请求」，正文内容必然相同。
    var anchor: String {
        if url.isEmpty { return "" }
        if let requestBody, !requestBody.isEmpty { return "\(url)#\(requestBody)" }
        return url
    }

    var remoteChapter: RemoteChapter {
        var chapter = RemoteChapter(name: name, url: url)
        if let requestSpec {
            chapter.requestSpec = requestSpec
        } else if let requestBody, !requestBody.isEmpty {
            chapter.requestSpec = LegadoRequestSpec(url: url, method: "POST", body: requestBody)
        }
        return chapter
    }

    /// 旧版快照缺少完整请求规格时，`data:` 章节地址通常依赖 `type` 选项决定
    /// 按十六进制还是文本返回，需要刷新一次目录补齐。
    var needsRequestSpecRecovery: Bool {
        guard requestSpec == nil, requestBody == nil else { return false }
        return url.lowercased().hasPrefix("data:")
    }

    /// 去掉 HTML 空白实体与多余空格后的标题。
    ///
    /// 不少站点在章节名里混用 `&nbsp;`、全角空格与普通空格，而且两次请求之间还不一致；
    /// 只差空白时不该算「标题被改了」，否则差异列表会被噪声塞满。
    var normalizedTitle: String {
        var text = name.replacingOccurrences(of: "&nbsp;", with: " ", options: .caseInsensitive)
        text = text.replacingOccurrences(of: "\u{00A0}", with: " ")
        text = text.replacingOccurrences(of: "\u{3000}", with: " ")
        let collapsed = text.split(whereSeparator: { $0 == " " || $0 == "\t" || $0 == "\n" })
            .joined(separator: " ")
        return collapsed.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// 一本书在某个时刻的目录快照。
///
/// 只用于「比对上一次看到的目录」，不参与阅读：阅读器仍然是打开时实时取目录。
/// 不放进 SwiftData，避免为一个可随时重建的副本引入数据迁移。
struct RemoteCatalogSnapshot: Codable, Sendable {
    var sourceURL: String
    var bookURL: String
    var savedAt: Date
    var entries: [RemoteCatalogEntry]
    /// 章节 id 的滚动指纹，用于判断「和上次一样」以跳过写盘。
    var fingerprint: String
    /// 该快照是否由保存完整章节请求规格的版本生成。
    /// 旧快照没有这个字段（解码为 nil），其中 `data:` 章节缺 requestSpec 时要自动补齐。
    var chapterRequestsPersisted: Bool?

    var count: Int { entries.count }

    /// 旧快照缺少章节请求规格：打开阅读器或目录页前需要重新拉一次目录。
    var needsRequestSpecRecovery: Bool {
        guard chapterRequestsPersisted != true else { return false }
        return entries.contains { $0.needsRequestSpecRecovery }
    }

    init(sourceURL: String,
         bookURL: String,
         savedAt: Date,
         entries: [RemoteCatalogEntry],
         chapterRequestsPersisted: Bool? = true) {
        self.sourceURL = sourceURL
        self.bookURL = bookURL
        self.savedAt = savedAt
        self.entries = entries
        self.fingerprint = RemoteCatalogSnapshot.fingerprint(of: entries)
        self.chapterRequestsPersisted = chapterRequestsPersisted
    }

    init(link: RemoteBookLink, chapters: [RemoteChapter], savedAt: Date = Date()) {
        self.init(sourceURL: link.sourceURL,
                  bookURL: link.bookURL,
                  savedAt: savedAt,
                  entries: chapters.map(RemoteCatalogEntry.init))
    }

    /// FNV-1a：只需要「变没变」，不需要密码学强度。
    static func fingerprint(of entries: [RemoteCatalogEntry]) -> String {
        var hash: UInt64 = 0xcbf29ce484222325
        for entry in entries {
            for scalar in entry.id.unicodeScalars {
                hash ^= UInt64(scalar.value)
                hash = hash &* 0x100000001b3
            }
            hash ^= 0x9e3779b97f4a7c15
            hash = hash &* 0x100000001b3
        }
        return String(hash, radix: 16)
    }

    /// 基线是否属于同一个来源 + 同一本书。换了书源或改了书籍地址就不能拿来比对。
    func matches(link: RemoteBookLink) -> Bool {
        sourceURL == link.sourceURL && bookURL == link.bookURL
    }
}

/// 目录基线的磁盘存储。
///
/// 位置：`Documents/Library/Catalogs/<bookID>.json`。放在 Library 下是为了随 App 备份，
/// 删书时由 `BookFileStore.deleteFiles` 一并清掉。
enum RemoteCatalogStore {
    static var root: URL {
        let url = AppPaths.library.appendingPathComponent("Catalogs", isDirectory: true)
        if !FileManager.default.fileExists(atPath: url.path) {
            try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        }
        return url
    }

    static func fileURL(bookID: UUID, root: URL? = nil) -> URL {
        (root ?? self.root).appendingPathComponent("\(bookID.uuidString).json")
    }

    static func load(bookID: UUID, root: URL? = nil) -> RemoteCatalogSnapshot? {
        let url = fileURL(bookID: bookID, root: root)
        guard let data = try? Data(contentsOf: url),
              let snapshot = try? JSONDecoder().decode(RemoteCatalogSnapshot.self, from: data),
              !snapshot.entries.isEmpty else { return nil }
        return snapshot
    }

    @discardableResult
    static func save(_ snapshot: RemoteCatalogSnapshot, bookID: UUID, root: URL? = nil) -> Bool {
        let url = fileURL(bookID: bookID, root: root)
        guard let data = try? JSONEncoder().encode(snapshot) else { return false }
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
            try data.write(to: url, options: .atomic)
            return true
        } catch {
            return false
        }
    }

    static func remove(bookID: UUID, root: URL? = nil) {
        try? FileManager.default.removeItem(at: fileURL(bookID: bookID, root: root))
    }

    /// 记录基线：**只在还没有基线时写**。
    ///
    /// 不能在每次打开阅读器时覆盖基线：站点新增章节后，用户一打开阅读器基线就跟着变，
    /// 「刷新目录」就再也看不到这次变化，进度迁移也会少了参照。基线只在两个时机更新：
    /// 首次打开（初始化）与刷新提交（明确确认）。
    /// 书源地址/书籍地址变了（换源、改地址）时旧基线不再适用，直接替换。
    @discardableResult
    static func recordIfAbsent(chapters: [RemoteChapter],
                               link: RemoteBookLink,
                               bookID: UUID,
                               root: URL? = nil,
                               now: Date = Date()) -> Bool {
        guard !chapters.isEmpty else { return false }
        if let existing = load(bookID: bookID, root: root), existing.matches(link: link) {
            // 旧版快照丢掉了 type/headers 等章节请求规格，拿到新目录后覆盖补齐。
            if !existing.needsRequestSpecRecovery { return false }
        }
        let fresh = RemoteCatalogSnapshot(link: link, chapters: chapters, savedAt: now)
        return save(fresh, bookID: bookID, root: root)
    }
}
