import Foundation

// MARK: - 单本结果

/// 单本书的目录刷新结果。
struct RemoteCatalogBatchItemResult: Sendable {
    enum Outcome: Sendable, Equatable {
        /// 首次建立目录基线（此前没有基线，不算「新增」）。
        case baselineCreated(Int)
        /// 有新章节。
        case updated(added: Int, removed: Int)
        /// 目录与基线一致。
        case unchanged
        /// 失败（保留原目录）。
        case failed(String)
        /// 被取消。
        case cancelled
    }

    var bookID: UUID
    var title: String
    var isComic: Bool
    var sourceName: String
    var outcome: Outcome

    var didFail: Bool {
        if case .failed = outcome { return true }
        return false
    }

    var addedCount: Int {
        if case .updated(let added, _) = outcome { return added }
        return 0
    }

    /// 失败阶段与原因（用于日志与结果展示）。
    var failureDetail: String? {
        if case .failed(let reason) = outcome {
            return "\(isComic ? "漫画" : "小说")｜\(sourceName)｜\(reason)"
        }
        return nil
    }
}

// MARK: - 汇总

/// 一次书架下拉刷新的汇总结果。
struct RemoteCatalogBatchSummary: Sendable {
    var items: [RemoteCatalogBatchItemResult] = []

    var checkedCount: Int { items.count }
    var successCount: Int { items.filter { !$0.didFail && $0.outcome != .cancelled }.count }
    var failedCount: Int { items.filter(\.didFail).count }
    var cancelledCount: Int { items.filter { $0.outcome == .cancelled }.count }

    /// 有目录更新的书数（不含首次建立基线）。
    var updatedBookCount: Int {
        items.filter { if case .updated = $0.outcome { return true }; return false }.count
    }

    var addedChapterCount: Int { items.reduce(0) { $0 + $1.addedCount } }

    var unchangedCount: Int {
        items.filter { $0.outcome == .unchanged }.count
    }

    var baselineCount: Int {
        items.filter { if case .baselineCreated = $0.outcome { return true }; return false }.count
    }

    var failures: [RemoteCatalogBatchItemResult] { items.filter(\.didFail) }

    /// 给用户的一句话结果。
    ///
    /// 关键：失败必须单独说出来，不能和「没有更新」混在一起 ——
    /// 用户看到「目录均为最新」但其实是网络挂了，会以为站点没更新。
    var message: String {
        guard checkedCount > 0 else { return "没有需要检查的远程书籍" }

        if failedCount == checkedCount {
            return "检查了 \(checkedCount) 本远程书籍，全部失败，请检查网络后重试"
        }
        if cancelledCount > 0 {
            return "已取消，完成了 \(successCount) / \(checkedCount) 本"
        }
        if failedCount > 0 {
            return "检查了 \(checkedCount) 本远程书籍，\(failedCount) 本失败，其余 \(successCount) 本已完成"
        }
        if updatedBookCount > 0 {
            return "检查了 \(checkedCount) 本远程书籍，\(updatedBookCount) 本有目录更新，新增 \(addedChapterCount) 章"
        }
        if baselineCount > 0 {
            return "检查了 \(checkedCount) 本远程书籍，已建立目录基线"
        }
        return "已检查 \(checkedCount) 本远程书籍，目录均为最新"
    }
}
