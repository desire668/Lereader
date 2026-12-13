import Foundation
import SwiftData
import os

// MARK: - 批量刷新

/// 书架下拉刷新的调度层。
///
/// 只做「筛选 → 限流 → 逐本调 M17 → 汇总」，**不重写目录解析**：
/// 取目录、算差异、迁移进度、提交事务全部复用
/// `RemoteCatalogRefreshService` / `RemoteCatalogRefreshCoordinator`。
///
/// 与 M17 单本刷新的差别：
/// - M17 面向「用户想看差异并确认」，会因「疑似残缺」停下来等确认；
/// - 这里面向「书架静默巡检」，遇到疑似残缺**直接判失败并保留原目录**，
///   不弹窗、不阻塞其他书 —— 批量场景下让用户逐本确认几十次是不可用的。
@MainActor
enum RemoteCatalogBatchRefresh {

    /// 执行一次批量刷新。
    ///
    /// - Parameters:
    ///   - books: 书架上的全部书（内部自行筛远程）。
    ///   - context: SwiftData 上下文（提交事务用）。
    ///   - concurrency: 并发上限，缺省读高级设置的「目录并发」。
    ///   - onProgress: 每完成一本回调一次（用于 UI 增量更新）。
    /// - Returns: 汇总结果。
    static func run(books: [Book],
                    context: ModelContext,
                    concurrency: Int? = nil,
                    onProgress: (@MainActor (RemoteCatalogBatchSummary) -> Void)? = nil) async -> RemoteCatalogBatchSummary {
        // 1) 只取远程书：用 originRaw 派生的 isRemote，不靠书名/格式猜。
        let remoteBooks = books.filter { $0.isRemote && $0.remoteLink != nil }

        var summary = RemoteCatalogBatchSummary()
        guard !remoteBooks.isEmpty else {
            onProgress?(summary)
            return summary
        }

        let limit = max(1, concurrency ?? ReaderPerformanceStore.shared.settings.catalogConcurrency)

        // 2) 用任务组限流：同时最多 limit 本。
        //    每本单独 try/catch，一本失败不影响其他。
        await withTaskGroup(of: RemoteCatalogBatchItemResult?.self) { group in
            var iterator = remoteBooks.makeIterator()
            var running = 0
            var stopped = false

            func addNext() -> Bool {
                guard !stopped, let book = iterator.next() else { return false }
                group.addTask { @MainActor in
                    await refreshOne(book: book, context: context)
                }
                running += 1
                return true
            }

            while running < limit, addNext() {}

            while let result = await group.next() {
                running -= 1
                if let result {
                    summary.items.append(result)
                    onProgress?(summary)
                }
                // 取消后不再补新任务，但已在跑的要收尾。
                if Task.isCancelled {
                    stopped = true
                } else {
                    _ = addNext()
                }
            }
        }

        return summary
    }

    /// 刷新单本。返回 nil 表示被跳过（例如正被阅读器占用）。
    private static func refreshOne(book: Book,
                                   context: ModelContext) async -> RemoteCatalogBatchItemResult? {
        guard let link = book.remoteLink else { return nil }
        // 优先用入架时记录的判定；旧数据没有该字段时回退查一次书源
        // （只在这一本上查，且走 URL 索引 O(1)，不会扫全部书源）。
        let isComic = link.isComic ?? link.resolvedIsComic(store: BookSourceStore.shared)

        func result(_ outcome: RemoteCatalogBatchItemResult.Outcome) -> RemoteCatalogBatchItemResult {
            RemoteCatalogBatchItemResult(bookID: book.id,
                                         title: book.title,
                                         isComic: isComic,
                                         sourceName: link.sourceName,
                                         outcome: outcome)
        }

        if Task.isCancelled { return result(.cancelled) }

        // 3) 与单本刷新共用闸门：同一本书正在刷新时跳过，避免两次提交互相覆盖。
        guard RemoteCatalogRefreshGate.begin(book.id) else {
            return result(.failed("这本书正在刷新目录"))
        }
        defer { RemoteCatalogRefreshGate.end(book.id) }

        do {
            // 4) 准备：取目录 + 校验 + 算差异 + 迁移进度。不写任何字段。
            //
            //    刻意**不传 force**：M17 在「新目录不足原来一半」时会抛
            //    `suspectedIncomplete`。书架巡检没有人可以确认「残缺也要更新」，
            //    所以让它在 prepare 阶段就失败，原目录原样保留 —— 用户之后
            //    在书籍详情里手动刷新时，M17 的弹窗会给他确认的机会。
            let plan = try await RemoteCatalogRefreshService.prepare(bookID: book.id,
                                                                      link: link,
                                                                      chapterKey: book.remoteChapterKey,
                                                                      storedIndex: book.lastReadChapter,
                                                                      offset: book.lastReadCharOffset,
                                                                      force: false,
                                                                      verifyOffset: false)

            if Task.isCancelled { return result(.cancelled) }

            // 5) 进度无法自动定位：批量场景不能弹窗让用户选章。
            //    用 `keepingOldProgress` 保留原进度，只更新目录基线 ——
            //    这正是任务要求的「不能因为刷新把进度重置」。
            let finalPlan: RemoteCatalogRefreshPlan
            if plan.canCommit {
                finalPlan = plan
            } else {
                finalPlan = RemoteCatalogRefreshService.keepingOldProgress(plan)
            }

            // 7) 提交：写基线 + 改进度字段 + save，失败自动回滚。
            let commitResult = try RemoteCatalogRefreshCoordinator.commit(plan: finalPlan,
                                                                          book: book,
                                                                          context: context)

            // 8) 汇总：首次建立基线单独区分，避免把「第一次看到 500 章」
            //    误报成「新增 500 章」。
            if let diff = plan.diff {
                let added = diff.added.count
                let removed = diff.removed.count
                if added == 0 && removed == 0 && !diff.hasChanges {
                    return result(.unchanged)
                }
                if added == 0 && removed == 0 {
                    // 只有改名 / 换址 / 重排，也算「更新过」但不新增章节。
                    return result(.updated(added: 0, removed: 0))
                }
                return result(.updated(added: added, removed: removed))
            }
            return result(.baselineCreated(commitResult.chapterCount))
        } catch is CancellationError {
            return result(.cancelled)
        } catch let error as RemoteCatalogRefreshError {
            switch error {
            case .cancelled:
                return result(.cancelled)
            case .suspectedIncomplete(let previous, let current):
                // M17 的原文是「…确认无误后可继续」，书架巡检没有确认入口，
                // 给一句能自解释的短提示，指向用户该去哪里处理。
                return result(.failed("目录疑似残缺（\(previous) → \(current) 章），已保留原目录，可在书籍详情里手动确认刷新"))
            default:
                // 失败保留原目录：prepare 阶段不写字段，commit 失败会回滚。
                return result(.failed(error.errorDescription ?? "刷新失败"))
            }
        } catch {
            let text = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            return result(.failed(text))
        }
    }
}
