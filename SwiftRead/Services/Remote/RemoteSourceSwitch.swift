import Foundation

// MARK: - 错误

/// 换源失败的原因。详情、目录、匹配、持久化分开，避免都显示成「换源失败」。
enum RemoteSourceSwitchError: LocalizedError {
    case sameSource
    case targetNotSearchable(String)
    case detailFailed(String)
    case tocFailed(String)
    case tocEmpty
    case matchUnavailable(ChapterMatchKind)
    case saveFailed(String)
    case cancelled

    var errorDescription: String? {
        switch self {
        case .sameSource:
            return "目标书源与当前书源相同。"
        case .targetNotSearchable(let name):
            return "书源「\(name)」没有可用的搜索规则，不能作为换源目标。"
        case .detailFailed(let reason):
            return "获取目标书籍详情失败：\(reason)"
        case .tocFailed(let reason):
            return "获取目标书籍目录失败：\(reason)"
        case .tocEmpty:
            return "目标书籍的目录为空，不能换源。"
        case .matchUnavailable(let kind):
            return "章节匹配结果为「\(kind.label)」，需要手动选择章节后才能换源。"
        case .saveFailed(let reason):
            return "保存换源结果失败：\(reason)"
        case .cancelled:
            return "换源已取消。"
        }
    }
}

// MARK: - 原书上下文

/// 换源前的阅读位置快照。
///
/// 章节标题优先从稳定 ID 里取（`url#章名[#body]`），拿不到才退回「第 N 章」，
/// 不用标题猜测章节内容。
struct SourceSwitchOrigin: Sendable {
    var bookTitle: String
    var author: String
    var sourceName: String
    var sourceURL: String
    var bookURL: String
    var chapterKey: String
    var chapterTitle: String
    var chapterIndex: Int
    var chapterCount: Int
    var characterOffset: Int
    var previousTitle: String?
    var nextTitle: String?

    /// 章节稳定 ID 形如 `章节地址#章节名` 或 `章节地址#章节名#请求体`。
    static func title(fromChapterKey key: String) -> String? {
        let parts = key.components(separatedBy: "#")
        guard parts.count >= 2 else { return nil }
        let name = parts[1].trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? nil : name
    }

    init(link: RemoteBookLink,
         chapterKey: String,
         chapterIndex: Int,
         chapterCount: Int,
         characterOffset: Int,
         previousTitle: String? = nil,
         nextTitle: String? = nil) {
        self.bookTitle = link.bookName
        self.author = link.author
        self.sourceName = link.sourceName
        self.sourceURL = link.sourceURL
        self.bookURL = link.bookURL
        self.chapterKey = chapterKey
        self.chapterTitle = Self.title(fromChapterKey: chapterKey) ?? "第 \(chapterIndex + 1) 章"
        self.chapterIndex = max(0, chapterIndex)
        self.chapterCount = max(0, chapterCount)
        self.characterOffset = max(0, characterOffset)
        self.previousTitle = previousTitle
        self.nextTitle = nextTitle
    }
}

// MARK: - 换源计划

/// 一次换源的全部准备结果。只有 `prepare` 成功后才允许提交。
struct RemoteSourceSwitchPlan: Sendable {
    var targetSourceID: UUID
    var targetSourceURL: String
    var targetSourceName: String
    var targetBook: RemoteBook
    var targetChapters: [RemoteChapter]
    var match: ChapterMatchResult
    /// 目标章节内要恢复的字符位置；模糊匹配时为 0。
    var preservedOffset: Int
    var newLink: RemoteBookLink

    var targetChapterCount: Int { targetChapters.count }

    var matchedChapter: RemoteChapter? {
        guard let index = match.targetIndex, targetChapters.indices.contains(index) else { return nil }
        return targetChapters[index]
    }

    /// 章节级进度估算：阅读器会在打开时按字符重新排版，这里只负责落一个合理值。
    var estimatedProgress: Double {
        guard let index = match.targetIndex, targetChapterCount > 0 else { return 0 }
        return min(max(Double(index) / Double(targetChapterCount), 0), 1)
    }

    func overridingMatch(_ match: ChapterMatchResult, offset: Int = 0) -> RemoteSourceSwitchPlan {
        var copy = self
        copy.match = match
        copy.preservedOffset = offset
        return copy
    }
}

// MARK: - 准备

enum RemoteSourceSwitchService {
    /// 可选的目标书源：已启用、文本书源、有搜索规则、且不是当前来源。
    static func candidateSources(all: [BookSource], excludingSourceURL: String) -> [BookSource] {
        let filtered = all.filter { BookSourceMaintenance.canSearch($0) }
            .filter { $0.sourceURL != excludingSourceURL }
        return BookSourceScheduler.ordered(filtered, feature: .toc)
    }

    /// 拉取目标详情与完整目录，并计算章节匹配。**不修改原书**。
    static func prepare(origin: SourceSwitchOrigin,
                        book: RemoteBook,
                        targetSource: BookSource,
                        overrideIndex: Int? = nil,
                        service: BookSourceService = .shared) async throws -> RemoteSourceSwitchPlan {
        guard targetSource.sourceURL != origin.sourceURL else {
            throw RemoteSourceSwitchError.sameSource
        }
        guard BookSourceMaintenance.canSearch(targetSource) else {
            throw RemoteSourceSwitchError.targetNotSearchable(targetSource.name)
        }

        let detail: RemoteBookDetail
        do {
            detail = try await service.detail(for: book, source: targetSource)
        } catch {
            let text = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            throw RemoteSourceSwitchError.detailFailed(text)
        }
        guard !detail.chapters.isEmpty else {
            throw RemoteSourceSwitchError.tocEmpty
        }

        let titles = detail.chapters.map(\.name)
        let match: ChapterMatchResult
        if let overrideIndex {
            match = ChapterMatcher.manual(index: overrideIndex, targetTitles: titles,
                                          reason: "手动选择")
        } else {
            match = ChapterMatcher.match(originTitle: origin.chapterTitle,
                                         originIndex: origin.chapterIndex,
                                         originTotal: max(origin.chapterCount, 1),
                                         previousTitle: origin.previousTitle,
                                         nextTitle: origin.nextTitle,
                                         targetTitles: titles)
        }

        // 只有标题能对上时才保留章内位置；模糊/手动都从章首开始，避免落到半句话里。
        let keepOffset = match.kind == .exact || match.kind == .normalized
        let link = RemoteBookLink(book: book, source: targetSource)
        return RemoteSourceSwitchPlan(targetSourceID: targetSource.id,
                                      targetSourceURL: targetSource.sourceURL,
                                      targetSourceName: targetSource.name,
                                      targetBook: book,
                                      targetChapters: detail.chapters,
                                      match: match,
                                      preservedOffset: keepOffset ? origin.characterOffset : 0,
                                      newLink: link)
    }

    /// 用户手动选章 / 从第一章开始后，更新计划里的匹配结果。
    static func applyManualSelection(_ plan: RemoteSourceSwitchPlan,
                                     index: Int,
                                     reason: String) -> RemoteSourceSwitchPlan {
        let titles = plan.targetChapters.map(\.name)
        let match = ChapterMatcher.manual(index: index, targetTitles: titles, reason: reason)
        return plan.overridingMatch(match, offset: 0)
    }
}

// MARK: - 提交

/// 换源提交需要写入的字段。抽成协议后，离线测试可以不用 SwiftData。
protocol RemoteSwitchBook: AnyObject {
    var remoteLinkData: Data? { get set }
    var remoteChapterKey: String { get set }
    var remoteChapterCount: Int { get set }
    var lastReadChapter: Int { get set }
    var lastReadCharOffset: Int { get set }
    var lastReadPage: Int { get set }
    var totalProgress: Double { get set }
}

/// 提交前的字段快照，用于保存失败时回滚。
struct RemoteSwitchSnapshot {
    var linkData: Data?
    var chapterKey: String
    var chapterCount: Int
    var lastReadChapter: Int
    var lastReadCharOffset: Int
    var lastReadPage: Int
    var totalProgress: Double
}

enum RemoteSwitchCommit {
    /// 只改来源绑定与进度字段：书名、作者、封面、加入时间、阅读设置都不动。
    static func apply(_ plan: RemoteSourceSwitchPlan, to book: any RemoteSwitchBook) -> RemoteSwitchSnapshot {
        let snapshot = capture(book)
        guard let index = plan.match.targetIndex,
              plan.targetChapters.indices.contains(index),
              let linkData = plan.newLink.encoded() else {
            return snapshot
        }
        book.remoteLinkData = linkData
        book.remoteChapterKey = plan.targetChapters[index].id
        book.remoteChapterCount = plan.targetChapterCount
        book.lastReadChapter = index
        book.lastReadCharOffset = plan.preservedOffset
        book.lastReadPage = 0
        book.totalProgress = plan.estimatedProgress
        return snapshot
    }

    static func capture(_ book: any RemoteSwitchBook) -> RemoteSwitchSnapshot {
        RemoteSwitchSnapshot(linkData: book.remoteLinkData,
                             chapterKey: book.remoteChapterKey,
                             chapterCount: book.remoteChapterCount,
                             lastReadChapter: book.lastReadChapter,
                             lastReadCharOffset: book.lastReadCharOffset,
                             lastReadPage: book.lastReadPage,
                             totalProgress: book.totalProgress)
    }

    static func restore(_ snapshot: RemoteSwitchSnapshot, to book: any RemoteSwitchBook) {
        book.remoteLinkData = snapshot.linkData
        book.remoteChapterKey = snapshot.chapterKey
        book.remoteChapterCount = snapshot.chapterCount
        book.lastReadChapter = snapshot.lastReadChapter
        book.lastReadCharOffset = snapshot.lastReadCharOffset
        book.lastReadPage = snapshot.lastReadPage
        book.totalProgress = snapshot.totalProgress
    }
}
