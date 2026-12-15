import Foundation

/// 批量管理操作的纯逻辑部分：删除提示文案与检测结果汇总。
///
/// 不持有状态、不接触 UI，方便离线单元测试覆盖；
/// 真正的落库 / 网络请求仍由 `BookSourceStore` / `BookSourceDiagnostics` 负责。
enum BookSourceBatchOperations {

    // MARK: - 多选集合语义

    /// 多选模式的选中集合只有一套语义，UI 与离线测试共用这里的实现。
    static func toggledSelection(current: Set<UUID>, id: UUID) -> Set<UUID> {
        var result = current
        if result.contains(id) { result.remove(id) } else { result.insert(id) }
        return result
    }

    /// 全选：只选中当前可见（过滤后）的书源，不包含列表之外或已删除的条目。
    static func selectAll(current: Set<UUID>, visibleIDs: [UUID]) -> Set<UUID> {
        current.union(visibleIDs)
    }

    /// 取消全选：只移除当前可见条目的选中状态。
    static func deselectAll(current: Set<UUID>, visibleIDs: [UUID]) -> Set<UUID> {
        current.subtracting(visibleIDs)
    }

    /// 是否已全选：可见条目全部处于选中状态（且至少有一条）。
    static func isAllSelected(current: Set<UUID>, visibleIDs: [UUID]) -> Bool {
        !visibleIDs.isEmpty && visibleIDs.allSatisfy { current.contains($0) }
    }

    /// 清理失效选中：列表刷新或删除后，选中集合里不应残留不存在的书源。
    static func prunedSelection(current: Set<UUID>, existingIDs: Set<UUID>) -> Set<UUID> {
        current.intersection(existingIDs)
    }

    // MARK: - 批量删除提示

    /// 批量删除前的确认文案：写清数量、影响范围，并统计书架里来自这些书源的远程书籍数。
    ///
    /// 删除范围只含书源定义与其变量空间；书架书籍、阅读进度、章节缓存一律不动，
    /// 与单条删除 `BookSourceMaintenance.deletionMessage` 的口径保持一致。
    static func deletionMessage(sourceNames: [String], remoteBookCount: Int) -> String {
        var lines: [String] = []
        if sourceNames.count == 1, let only = sourceNames.first {
            lines.append("将从书源列表移除《\(only)》。")
        } else {
            lines.append("将从书源列表移除选中的 \(sourceNames.count) 个书源。")
        }
        lines.append("这些书源的持久化变量（token、动态域名等）会一并清理；未选中的书源不受影响。")
        if remoteBookCount > 0 {
            lines.append("书架里有 \(remoteBookCount) 本来自这些书源的远程书籍会保留，阅读进度不变；"
                         + "在书源恢复前它们会标记为「书源已删除」。")
        } else {
            lines.append("书架中没有来自这些书源的远程书籍。")
        }
        lines.append("章节缓存、书签与阅读进度不受影响。删除后无法恢复。")
        return lines.joined(separator: "\n")
    }

    // MARK: - 检测结果汇总

    /// 一轮批量检测的汇总统计。
    struct DetectSummary: Equatable {
        var total = 0
        /// 八项里没有任何 fail 的书源数。
        var allPassed = 0
        /// 存在 fail 项的书源数（不区分失败了多少项）。
        var failed = 0
        /// 全部步骤都是「未配置」的书源数（例如只导入了音频源，文本链路无从测起）。
        var notSupported = 0

        /// 失败书源按归因统计：配置 / 网络 / 站点 / 拦截 / 证书 / 超时 / 未实现 / 其他。
        var reasonCounts: [String: Int] = [:]
    }

    /// 把一轮报告归并成汇总。判定口径：
    /// - failCount == 0 且有实际检测项 → 通过；
    /// - scored == 0（全部未配置）→ 不支持检测；
    /// - 其余 → 失败，失败原因取该源第一个 fail 项的归因（与详情页逐项展示互补）。
    static func detectSummary(reports: [SourceDiagnosticReport]) -> DetectSummary {
        var summary = DetectSummary(total: reports.count)
        let reasonOrder = ["engine", "network", "site", "blocked", "certificate", "timeout", "unsupported", "auth"]
        for report in reports {
            if report.scored == 0 {
                summary.notSupported += 1
                continue
            }
            if report.failCount == 0 {
                summary.allPassed += 1
            } else {
                summary.failed += 1
                let reason = report.stages.first { $0.status == .fail }?.reason ?? "engine"
                summary.reasonCounts[reason, default: 0] += 1
            }
        }
        // 保证展示顺序稳定：按预定义顺序排列出现过的归因。
        var ordered: [String: Int] = [:]
        for reason in reasonOrder {
            if let count = summary.reasonCounts[reason] { ordered[reason] = count }
        }
        for (reason, count) in summary.reasonCounts where ordered[reason] == nil {
            ordered[reason] = count
        }
        summary.reasonCounts = ordered
        return summary
    }

    /// 归因的中文短标签，与 `DiagnosticStage.reasonLabel` 共用同一套词汇。
    static func reasonLabel(_ reason: String) -> String {
        switch reason {
        case "engine": return "规则解析失败"
        case "network": return "网络错误"
        case "site": return "站点异常"
        case "blocked": return "站点拒绝访问"
        case "certificate": return "证书无效"
        case "timeout": return "超时"
        case "cancelled": return "已取消"
        case "unsupported": return "不支持该功能"
        case "auth": return "需要登录"
        default: return "其他异常"
        }
    }

    /// 汇总的一行式说明，用于结果页顶部与操作反馈。
    static func summaryLine(_ summary: DetectSummary, unfinished: Int = 0) -> String {
        var parts: [String] = []
        parts.append("共 \(summary.total)")
        if summary.allPassed > 0 { parts.append("通过 \(summary.allPassed)") }
        if summary.failed > 0 { parts.append("失败 \(summary.failed)") }
        if summary.notSupported > 0 { parts.append("不支持 \(summary.notSupported)") }
        if unfinished > 0 { parts.append("未检完 \(unfinished)") }
        return parts.joined(separator: " · ")
    }
}
