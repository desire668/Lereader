import Foundation
import SwiftData

extension RemoteCatalogRefreshService {
    /// App 内的取数实现：复用 M14 的 `RemoteChapterCache`，不新增请求引擎。
    ///
    /// 取目录走 `BookSourceService.detail`（同一条详情/目录链路）；
    /// 校验偏移只取当前这一章，不做逐章抓取。
    static func prepare(bookID: UUID,
                        link: RemoteBookLink,
                        chapterKey: String,
                        storedIndex: Int,
                        offset: Int,
                        verifyOffset: Bool = true) async throws -> RemoteCatalogRefreshPlan {
        try await prepare(bookID: bookID,
                          link: link,
                          chapterKey: chapterKey,
                          storedIndex: storedIndex,
                          offset: offset,
                          baselineRoot: nil,
                          verifyOffset: verifyOffset,
                          tocFetcher: { link in
                              try await RemoteChapterCache.shared.tableOfContents(link: link)
                          },
                          chapterLengthFetcher: { chapter, link in
                              let text = try await RemoteChapterCache.shared.text(for: chapter, link: link)
                              return text.utf16.count
                          })
    }
}

// MARK: - 提交

/// 目录刷新的提交结果。
struct RemoteCatalogCommitResult: Sendable {
    var chapterCount: Int
    var chapterIndex: Int?
    var preservedOffset: Int
    var baselineWritten: Bool
    var cacheRemoved: Int
}

/// 一次直接刷新完成后的计划与提交结果。
struct RemoteCatalogRefreshOutcome: Sendable {
    var plan: RemoteCatalogRefreshPlan
    var commit: RemoteCatalogCommitResult
}

/// 目录刷新的最终提交。
///
/// 事务边界：
/// 1. 提交前拍字段快照，并留下旧基线文件内容；
/// 2. 先写新基线，再写进度字段，最后一次 `save`；
/// 3. `save` 失败 → 字段与基线同时还原，原目录、原 key、原偏移、原 Book ID、原书源绑定都不变；
/// 4. 成功后才剪枝缓存，剪枝失败只影响缓存命中率，不影响刷新结果。
@MainActor
enum RemoteCatalogRefreshCoordinator {
    /// 书架单本刷新、批量刷新共用的直接更新入口。
    ///
    /// 请求、校验、迁移、保存全部在一个事务里完成；失败不会修改旧目录。
    @discardableResult
    static func refresh(book: Book,
                        context: ModelContext,
                        verifyOffset: Bool = true,
                        baselineRoot: URL? = nil) async throws -> RemoteCatalogRefreshOutcome {
        guard let link = book.remoteLink else {
            throw RemoteCatalogRefreshError.sourceMissing(book.publisher)
        }
        guard RemoteCatalogRefreshGate.begin(book.id) else {
            throw RemoteCatalogRefreshError.alreadyRefreshing
        }
        defer { RemoteCatalogRefreshGate.end(book.id) }

        let plan = try await RemoteCatalogRefreshService.prepare(bookID: book.id,
                                                                 link: link,
                                                                 chapterKey: book.remoteChapterKey,
                                                                 storedIndex: book.lastReadChapter,
                                                                 offset: book.lastReadCharOffset,
                                                                 verifyOffset: verifyOffset)
        let commit = try commit(plan: plan,
                                book: book,
                                context: context,
                                baselineRoot: baselineRoot)
        return RemoteCatalogRefreshOutcome(plan: plan, commit: commit)
    }

    @discardableResult
    static func commit(plan: RemoteCatalogRefreshPlan,
                       book: Book,
                       context: ModelContext,
                       baselineRoot: URL? = nil) throws -> RemoteCatalogCommitResult {
        guard !plan.chapters.isEmpty else {
            throw RemoteCatalogRefreshError.tocEmpty("新目录为空")
        }
        guard plan.canCommit else {
            throw RemoteCatalogRefreshError.tocIncomplete("无法为当前阅读章节生成安全的更新计划")
        }
        let newIndex = plan.progress.newIndex
        if let newIndex, !plan.chapters.indices.contains(newIndex) {
            throw RemoteCatalogRefreshError.tocIncomplete("章节索引无效")
        }

        let fieldSnapshot = RemoteSwitchCommit.capture(book)
        let recordSnapshot: RemoteCatalogRecordSnapshot
        do {
            recordSnapshot = try RemoteCatalogRecordCommit.capture(bookID: plan.bookID,
                                                                   context: context)
        } catch {
            throw RemoteCatalogRefreshError.saveFailed("读取阅读记录失败：\(error.localizedDescription)")
        }
        let oldBaseline = RemoteCatalogStore.load(bookID: plan.bookID, root: baselineRoot)

        // 1) 先写基线。写不进去就立即失败，不能出现「目录没更新、进度却变了」。
        let newBaseline = RemoteCatalogSnapshot(link: plan.link,
                                                chapters: plan.chapters,
                                                savedAt: Date())
        guard RemoteCatalogStore.save(newBaseline,
                                      bookID: plan.bookID,
                                      root: baselineRoot) else {
            throw RemoteCatalogRefreshError.saveFailed("无法写入目录缓存")
        }

        // 2) 再改进度字段和关联记录。只动目录与进度相关字段：
        //    书名、作者、封面、加入时间、阅读设置、remoteLinkData（书源绑定）一律不碰。
        _ = RemoteCatalogCommit.apply(plan, to: book)
        RemoteCatalogRecordCommit.apply(plan: plan, snapshot: recordSnapshot)

        // 3) 保存；失败要同时把字段和基线还原，避免「界面显示刷新了、库里没刷」。
        do {
            try context.save()
        } catch {
            RemoteCatalogCommit.restore(fieldSnapshot, to: book)
            RemoteCatalogRecordCommit.restore(recordSnapshot)
            if let oldBaseline {
                _ = RemoteCatalogStore.save(oldBaseline,
                                            bookID: plan.bookID,
                                            root: baselineRoot)
            } else {
                RemoteCatalogStore.remove(bookID: plan.bookID, root: baselineRoot)
            }
            try? context.save()
            throw RemoteCatalogRefreshError.saveFailed(error.localizedDescription)
        }

        // 4) 成功后才剪枝：只清本书里已不在新目录中的章节缓存。
        let validIDs = Set(plan.chapters.map(\.id))
        let link = plan.link
        let removed = RemoteChapterCacheDisk.prune(link: link, keeping: validIDs)
        Task { _ = await RemoteChapterCache.shared.prune(link: link, keeping: validIDs) }

        return RemoteCatalogCommitResult(chapterCount: plan.newCount,
                                         chapterIndex: newIndex,
                                         preservedOffset: newIndex == nil ? plan.progress.oldOffset : plan.progress.newOffset,
                                         baselineWritten: true,
                                         cacheRemoved: removed)
    }
}

/// 阅读记录、书签和划线的章节索引快照。
///
/// 这些记录只存章节序号，目录重排后必须按旧目录到新目录的映射同步；
/// 无法可靠映射的记录保持原样，宁可暂不改动也不能把它们指向错误章节。
@MainActor
private struct RemoteCatalogRecordSnapshot {
    struct ProgressState {
        let model: ReadingProgress
        let chapterIndex: Int
        let pageIndex: Int
        let scrollOffset: Double
        let progress: Double
        let characterOffset: Int
        let lastUpdated: Date
    }

    struct BookmarkState {
        let model: Bookmark
        let chapterIndex: Int
        let chapterTitle: String
    }

    struct HighlightState {
        let model: Highlight
        let chapterIndex: Int
    }

    var progress: [ProgressState]
    var bookmarks: [BookmarkState]
    var highlights: [HighlightState]
}

@MainActor
private enum RemoteCatalogRecordCommit {
    static func capture(bookID: UUID,
                        context: ModelContext) throws -> RemoteCatalogRecordSnapshot {
        let progressDescriptor = FetchDescriptor<ReadingProgress>(
            predicate: #Predicate { $0.bookID == bookID }
        )
        let bookmarkDescriptor = FetchDescriptor<Bookmark>(
            predicate: #Predicate { $0.bookID == bookID }
        )
        let highlightDescriptor = FetchDescriptor<Highlight>(
            predicate: #Predicate { $0.bookID == bookID }
        )
        let progress = try context.fetch(progressDescriptor).map {
            RemoteCatalogRecordSnapshot.ProgressState(
                model: $0,
                chapterIndex: $0.chapterIndex,
                pageIndex: $0.pageIndex,
                scrollOffset: $0.scrollOffset,
                progress: $0.progress,
                characterOffset: $0.characterOffset,
                lastUpdated: $0.lastUpdated
            )
        }
        let bookmarks = try context.fetch(bookmarkDescriptor).map {
            RemoteCatalogRecordSnapshot.BookmarkState(
                model: $0,
                chapterIndex: $0.chapterIndex,
                chapterTitle: $0.chapterTitle
            )
        }
        let highlights = try context.fetch(highlightDescriptor).map {
            RemoteCatalogRecordSnapshot.HighlightState(
                model: $0,
                chapterIndex: $0.chapterIndex
            )
        }
        return RemoteCatalogRecordSnapshot(progress: progress,
                                           bookmarks: bookmarks,
                                           highlights: highlights)
    }

    static func apply(plan: RemoteCatalogRefreshPlan,
                      snapshot: RemoteCatalogRecordSnapshot) {
        if let newIndex = plan.progress.newIndex,
           plan.chapters.indices.contains(newIndex) {
            for item in snapshot.progress {
                item.model.chapterIndex = newIndex
                item.model.pageIndex = 0
                item.model.scrollOffset = 0
                item.model.progress = plan.estimatedProgress
                item.model.characterOffset = plan.progress.newOffset
                item.model.lastUpdated = Date()
            }
        }

        for item in snapshot.bookmarks {
            guard let newIndex = plan.chapterMapping.newIndex(forOldIndex: item.chapterIndex),
                  plan.chapters.indices.contains(newIndex) else { continue }
            item.model.chapterIndex = newIndex
            item.model.chapterTitle = plan.chapters[newIndex].name
        }
        for item in snapshot.highlights {
            guard let newIndex = plan.chapterMapping.newIndex(forOldIndex: item.chapterIndex),
                  plan.chapters.indices.contains(newIndex) else { continue }
            item.model.chapterIndex = newIndex
        }
    }

    static func restore(_ snapshot: RemoteCatalogRecordSnapshot) {
        for item in snapshot.progress {
            item.model.chapterIndex = item.chapterIndex
            item.model.pageIndex = item.pageIndex
            item.model.scrollOffset = item.scrollOffset
            item.model.progress = item.progress
            item.model.characterOffset = item.characterOffset
            item.model.lastUpdated = item.lastUpdated
        }
        for item in snapshot.bookmarks {
            item.model.chapterIndex = item.chapterIndex
            item.model.chapterTitle = item.chapterTitle
        }
        for item in snapshot.highlights {
            item.model.chapterIndex = item.chapterIndex
        }
    }
}
