import Foundation
import SwiftData
import os

// MARK: - 批量刷新

/// 书架下拉刷新的调度层。
///
/// 只做「筛选 → 限流 → 逐本调 M17 → 汇总」，**不重写目录解析**：
/// 取目录、校验、迁移进度、提交事务全部复用
/// `RemoteCatalogRefreshService` / `RemoteCatalogRefreshCoordinator`。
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

        do {
            // 与单本刷新共用同一入口：请求、校验、迁移、保存和回滚都走 M17。
            let outcome = try await RemoteCatalogRefreshCoordinator.refresh(
                book: book,
                context: context,
                verifyOffset: false
            )
            let plan = outcome.plan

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
            return result(.baselineCreated(outcome.commit.chapterCount))
        } catch is CancellationError {
            return result(.cancelled)
        } catch let error as RemoteCatalogRefreshError {
            switch error {
            case .cancelled:
                return result(.cancelled)
            case .alreadyRefreshing:
                return result(.failed(error.localizedDescription))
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
