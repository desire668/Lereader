import Foundation

/// 远程书籍的 `BookDocument` 适配器。
///
/// 阅读器只认识 `BookDocument`：章节列表 + 按索引取正文 + 章节稳定键。
/// 这里把「书源目录 / 逐章请求 / 正文缓存」翻译成这套模型，
/// 阅读器（分页、排版、主题、翻页手势、进度）完全不用改。
@MainActor
final class RemoteBookDocument: BookDocument {
    let bookID: UUID
    let displayTitle: String
    let format: BookFormat = .remote
    let chapters: [Chapter]
    /// 书籍详情页的完整简介；目录快照打开时为 nil。
    let summary: String?

    private let link: RemoteBookLink
    private let remoteChapters: [RemoteChapter]
    private let cache: RemoteChapterCache
    private var textPurifier: (@Sendable (String) -> String)?
    private let readingProtectionOwner = UUID()
    private var activeReadingChapter: Int?
    /// 已净化的章节纯文本缓存（键=章节索引，与标题开关无关）。
    /// 标题版本在构建 ChapterContent 时才分叉（构建成本低，净化是重活只做一次）。
    private var purifiedTextCache: [Int: String] = [:]

    var totalCharacters: Int {
        chapters.reduce(0) { $0 + max($1.charCount, 0) }
    }

    init(bookID: UUID,
         title: String,
         link: RemoteBookLink,
         remoteChapters: [RemoteChapter],
         summary: String? = nil,
         cache: RemoteChapterCache = .shared) {
        self.bookID = bookID
        self.displayTitle = title
        self.link = link
        self.remoteChapters = remoteChapters
        self.summary = summary
        self.cache = cache
        self.chapters = RemoteChapterMapper.chapters(from: remoteChapters)
    }

    static func open(bookID: UUID,
                     title: String,
                     link: RemoteBookLink,
                     cache: RemoteChapterCache = .shared) async throws -> RemoteBookDocument {
        // 优先用本地目录快照打开。正文有 RemoteChapterCache、分页有 ChapterLayoutStore，
        // 之前每次打开仍要卡在实时取目录这一步，等一次网络往返才能见到正文；
        // 改为快照命中时全程零网络，再次打开直接显示正文（断网也能读）。
        // 目录是否过期交给显式的「刷新目录」流程（直接更新并迁移进度）：
        // 静默热替换章节索引会破坏阅读进度，这里不做。
        let snapshot = await Task.detached(priority: .userInitiated) {
            RemoteCatalogStore.load(bookID: bookID)
        }.value
        if let snapshot,
           snapshot.matches(link: link),
           !snapshot.needsRequestSpecRecovery {
            let chapters = snapshot.entries.map(\.remoteChapter)
            if !chapters.isEmpty {
                return RemoteBookDocument(bookID: bookID,
                                          title: title,
                                          link: link,
                                          remoteChapters: chapters,
                                          summary: nil,
                                          cache: cache)
            }
        }
        // 没有快照（首次打开 / 删书后重新导入 / 换源后首次打开）：实时取目录。
        let detail = try await cache.tableOfContents(link: link)
        guard !detail.chapters.isEmpty else {
            let reason = detail.tocIssue?.label ?? "目录为空"
            throw BookDocumentError.corruptedFile("没有取到目录：\(reason)")
        }
        // 顺手记一份目录基线：刷新目录时要靠它迁移进度、同步关联记录。
        // 只在还没有基线时写入——每次打开都覆盖会把「站点新增了哪些章」这条信息吞掉。
        let chapters = detail.chapters
        Task.detached(priority: .utility) {
            RemoteCatalogStore.recordIfAbsent(chapters: chapters, link: link, bookID: bookID)
        }
        return RemoteBookDocument(bookID: bookID,
                                  title: title,
                                  link: link,
                                  remoteChapters: detail.chapters,
                                  summary: detail.intro,
                                  cache: cache)
    }

    // MARK: - 正文

    func content(of chapterIndex: Int, includeChapterTitle: Bool) async throws -> ChapterContent {
        guard remoteChapters.indices.contains(chapterIndex) else {
            throw RemoteReadError.chapterMissing
        }
        let text = try await purifiedText(of: chapterIndex)
        // 构建（含标题开关分叉）是轻量工作；净化才是重活，只做一次。
        let content = RemoteChapterMapper.content(chapterIndex: chapterIndex,
                                                  title: remoteChapters[chapterIndex].name,
                                                  text: text,
                                                  includeChapterTitle: includeChapterTitle)
        return content
    }

    /// 强制刷新当前章：绕过内存、磁盘与净化缓存重新请求书源，
    /// 仍走原有正文解析、净化、质量闸门和章节标题处理。
    func refreshContent(of chapterIndex: Int, includeChapterTitle: Bool) async throws -> ChapterContent {
        guard remoteChapters.indices.contains(chapterIndex) else {
            throw RemoteReadError.chapterMissing
        }
        let text = try await loadPurifiedText(of: chapterIndex, forceRefresh: true)
        return RemoteChapterMapper.content(chapterIndex: chapterIndex,
                                           title: remoteChapters[chapterIndex].name,
                                           text: text,
                                           includeChapterTitle: includeChapterTitle)
    }

    /// 章节的净化后纯文本（缓存键 = 章节索引，与标题开关无关）。
    ///
    /// 净化规则数增加时这是最大的重复开销来源：之前键是「章节 × 标题开关」，
    /// 同一章在用户切换标题显示后会整个重新净化一遍。现在净化结果只存一份。
    func purifiedText(of chapterIndex: Int) async throws -> String {
        try await loadPurifiedText(of: chapterIndex, forceRefresh: false)
    }

    private func loadPurifiedText(of chapterIndex: Int, forceRefresh: Bool) async throws -> String {
        if !forceRefresh, let cached = purifiedTextCache[chapterIndex] { return cached }
        let remote = remoteChapters[chapterIndex]
        var rawText: String
        if forceRefresh {
            rawText = try await cache.refreshText(for: remote, link: link)
        } else {
            rawText = try await cache.text(for: remote, link: link)
        }
        var candidate = try await purifiedCandidate(rawText, remote: remote)

        // 旧缓存可能把接口错误提示保存成 17 字短正文，质量闸门会拦住它。
        // 首次命中这类缓存时删掉并重新请求一次；新结果仍不合格才展示真实失败，
        // 不能继续把错误文案固化成缓存。
        if candidate.quality.verdict == .fail && candidate.quality.characters < 200 {
            if forceRefresh {
                purifiedTextCache[chapterIndex] = nil
                await cache.invalidateText(for: remote, link: link)
                throw RemoteReadError.lowQuality(score: candidate.quality.score,
                                                 characters: candidate.quality.characters)
            }
            await cache.invalidateText(for: remote, link: link)
            rawText = try await cache.text(for: remote, link: link)
            candidate = try await purifiedCandidate(rawText, remote: remote)
            if candidate.quality.verdict == .fail && candidate.quality.characters < 200 {
                await cache.invalidateText(for: remote, link: link)
                throw RemoteReadError.lowQuality(score: candidate.quality.score,
                                                 characters: candidate.quality.characters)
            }
        }

        if purifiedTextCache.count > 20 { purifiedTextCache.removeAll() }
        purifiedTextCache[chapterIndex] = candidate.text
        return candidate.text
    }

    private func purifiedCandidate(_ rawText: String,
                                   remote: RemoteChapter) async throws -> (text: String,
                                                                           quality: ContentQuality) {
        // 旧版缓存的正文可能仍带着 `&emsp;` 这类未解码实体（修复前纯文本/JSON 路径
        // 不做实体解码）。检测到已知实体才单遍解码一次：新缓存已正确解码，零成本跳过；
        // 不清空旧缓存，靠读取时兜底保证显示正确。
        let raw = HTMLEntity.containsKnownEntity(rawText) ? HTMLEntity.decode(rawText) : rawText
        // 净化在后台线程执行：规则引擎的耗时随正文规模与规则数量线性增长，
        // 绝不能阻塞主线程（content(of:) 本身在 MainActor 上）。
        // 传入的是磁盘缓存里的原始正文；净化结果不回写缓存，保证关掉净化后能还原。
        let filtered: String
        if let textPurifier {
            filtered = await Task.detached(priority: .userInitiated) { textPurifier(raw) }.value
        } else {
            filtered = raw
        }
        let text = RemoteChapterMapper.normalize(filtered)
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw RemoteReadError.emptyChapter
        }

        // 与检测页同一套质量判定：极短的导航/广告块不能当成正文展示。
        let quality = ContentQuality.evaluate(text,
                                              chapterTitle: remote.name,
                                              bookTitle: displayTitle)
        return (text, quality)
    }

    func setTextPurifier(_ purifier: ((String) -> String)?) {
        textPurifier = purifier
        // 净化结果随规则变化整体失效，必须从原始缓存重新净化。
        purifiedTextCache.removeAll()
    }

    // MARK: - 当前阅读章节保护

    func setActiveReadingChapter(_ index: Int) {
        guard remoteChapters.indices.contains(index) else { return }
        guard activeReadingChapter != index else { return }
        activeReadingChapter = index
        let path = RemoteChapterCache.diskFilePath(chapter: remoteChapters[index], link: link)
        RemoteChapterReadProtection.shared.set(path: path, owner: readingProtectionOwner)
    }

    func clearActiveReadingChapter() {
        activeReadingChapter = nil
        RemoteChapterReadProtection.shared.clear(owner: readingProtectionOwner)
    }

    // MARK: - 章节预缓存

    /// 指定章节是否已有磁盘缓存（不发起网络）。
    func hasChapterCache(_ index: Int) async -> Bool {
        guard remoteChapters.indices.contains(index) else { return false }
        return await cache.hasCachedText(for: remoteChapters[index], link: link)
    }

    /// 预取一章正文到 RemoteChapterCache（磁盘 + 内存两级）。
    ///
    /// 走与正常阅读完全相同的 `cache.text(for:link:)` 链路：键含书源 URL + 书籍 URL + 章节 ID，
    /// 不会与其他书籍/章节混用；失败静默返回 false，不影响阅读。
    @discardableResult
    func preloadChapter(_ index: Int) async -> Bool {
        guard remoteChapters.indices.contains(index) else { return false }
        do {
            _ = try await BookSourceRuntime.shared.withPreloadSlot {
                try await self.cache.text(for: self.remoteChapters[index], link: self.link)
            }
            return true
        } catch {
            // 预缓存失败不提示、不影响阅读；缓存层本身也会拒绝空正文落盘。
            return false
        }
    }

    /// 预热一章：正文已缓存时，提前执行净化并返回净化后的纯文本，
    /// 供阅读器提前完成排版分页。未缓存或净化失败返回 nil。
    ///
    /// 净化结果不回写正文缓存（关掉净化要能还原），只作为预热产物交给调用方缓存。
    func purifiedPreview(_ index: Int) async -> String? {
        guard remoteChapters.indices.contains(index), let textPurifier else { return nil }
        do {
            let raw = try await cache.text(for: remoteChapters[index], link: link)
            let decoded = HTMLEntity.containsKnownEntity(raw) ? HTMLEntity.decode(raw) : raw
            return await Task.detached(priority: .utility) { textPurifier(decoded) }.value
        } catch {
            return nil
        }
    }

    /// 批量查询章节正文缓存状态（目录灰显用）。
    func chapterCacheStates(for indexes: [Int]) async -> [Int: Bool] {
        await cache.cachedStates(chapters: remoteChapters, link: link, indexes: indexes)
    }

    // MARK: - 章节定位

    func stableKey(forChapter index: Int) -> String? {
        guard remoteChapters.indices.contains(index) else { return nil }
        return remoteChapters[index].id
    }

    func chapterIndex(forStableKey key: String) -> Int? {
        remoteChapters.firstIndex { $0.id == key }
    }

    // MARK: - 搜索

    /// 远程书源没有全文检索接口；逐章请求上完章目录会打爆站点，也不符合「按需加载」。
    /// 这里明确返回空结果，由搜索面板提示，而不是伪造命中。
    func search(query: String, progress: @escaping (Double) -> Void) async -> [SearchResult] {
        progress(1)
        return []
    }
}

/// 远程正文 → 阅读器富文本。与 TXT 共用 `SemanticTextBuilder`，
/// 保证字体、字号、行距、段距、章节标题样式与其他书籍完全一致。
@MainActor
extension RemoteChapterMapper {
    /// 章节正文 → 阅读器富文本（与 TXT 共用同一套语义段落构建）。
    static func content(chapterIndex: Int,
                        title: String,
                        text: String,
                        includeChapterTitle: Bool) -> ChapterContent {
        let builder = SemanticTextBuilder()
        if includeChapterTitle {
            // 阅读器要插入自己的标题段落：书源正文开头若已带同一标题行，
            // 必须先清掉，否则「第一章 陨落的天才」会连显两次。
            // 标题展示关闭时正文自带标题是唯一标题，不能删。
            let body = RemoteChapterMapper.strippingDuplicateTitle(from: text, title: title)
            builder.addParagraph([SemanticRun(text: title)], role: .heading1, anchor: title)
            for line in body.components(separatedBy: "\n") {
                let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { continue }
                builder.addParagraph([SemanticRun(text: trimmed)], role: .body)
            }
        } else {
            for line in text.components(separatedBy: "\n") {
                let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { continue }
                builder.addParagraph([SemanticRun(text: trimmed)], role: .body)
            }
        }
        var result = builder.build()
        if includeChapterTitle, !result.attributed.string.trimmed.isEmpty {
            let marked = NSMutableAttributedString(attributedString: result.attributed)
            if ChapterHeaderMarker.markExistingHeader(in: marked) {
                result = (marked, result.anchors)
            }
        }
        return ChapterContent(chapterIndex: chapterIndex,
                              title: title,
                              attributed: result.attributed,
                              plainText: result.attributed.string,
                              anchors: result.anchors)
    }

}
