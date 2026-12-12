import Foundation

/// 发现页书源列表的过滤与排序。纯计算，便于离线覆盖「禁用书源不可见」
/// 「置顶顺序」「取消置顶回原序」这些最容易出错的地方。
///
/// 「只显示可发现书源」这条规则在这里再挡一次：即使调用方把全量书源传进来，
/// 禁用的、没有阅读链路的、没有发现地址的书源也不会出现在结果里。
enum DiscoverSourceCatalog {
    /// 关键词匹配：书源名称、分组、备注。不区分大小写，忽略首尾空白。
    static func matches(_ source: BookSource, query: String) -> Bool {
        let keyword = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !keyword.isEmpty else { return true }
        let haystack = [source.name, source.group, source.comment]
            .joined(separator: "\n")
            .lowercased()
        return haystack.contains(keyword)
    }

    /// 先剔除不可发现的书源，再按关键词过滤，最后按「置顶顺序 + 原有相对顺序」排序。
    ///
    /// 漫画源（type=2）与文本源一样要出现在发现页：它的分类浏览、搜索、
    /// 目录与图片阅读都是独立链路，但入口同属发现页；前提是该源确实配了
    /// `exploreUrl`——只有搜索规则的站点列在发现页也进不去。
    static func visibleSources(all sources: [BookSource],
                               query: String,
                               pinnedKeys: [String]) -> [BookSource] {
        let filtered = sources
            .filter { $0.enabled && $0.supportsDiscovery && $0.hasExploreEntry }
            .filter { matches($0, query: query) }
        return order(filtered, pinnedKeys: pinnedKeys)
    }

    /// 置顶的排前面（按用户置顶顺序），其余保持传入顺序。
    /// 传入顺序由 `BookSourceStore` 维护，这里不重新排序，避免打乱书源原始顺序。
    static func order(_ sources: [BookSource], pinnedKeys: [String]) -> [BookSource] {
        guard !pinnedKeys.isEmpty, !sources.isEmpty else { return sources }
        var byKey: [String: BookSource] = [:]
        for source in sources { byKey[source.dedupeKey] = source }

        var pinned: [BookSource] = []
        var used = Set<String>()
        for key in pinnedKeys {
            guard let source = byKey[key], !used.contains(key) else { continue }
            pinned.append(source)
            used.insert(key)
        }
        let rest = sources.filter { !used.contains($0.dedupeKey) }
        return pinned + rest
    }

    /// 某个书源当前是否置顶。
    static func isPinned(_ source: BookSource, pinnedKeys: [String]) -> Bool {
        pinnedKeys.contains(source.dedupeKey)
    }

    /// 清理已删除书源的置顶记录（禁用书源仍在全部书源里，记录保留）。
    static func cleanedPinnedKeys(_ pinnedKeys: [String], allSources: [BookSource]) -> [String] {
        DiscoverPinnedSources.pruned(pinnedKeys, existingKeys: Set(allSources.map(\.dedupeKey)))
    }
}
