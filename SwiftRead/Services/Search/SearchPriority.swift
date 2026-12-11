import Foundation

/// 置顶站点类型带来的搜索优先级。
///
/// 只调整顺序，不过滤任何书源或结果：未置顶的类型照常参与搜索、照常展示，
/// 只是排在置顶类型之后。两处使用：
///
/// 1. `ordered(sources:pinned:)` —— 交给 `MultiSourceSearchEngine` 之前排序。
///    引擎按下发顺序分配并发位，因此置顶类型的书源先发请求、先返回结果，
///    其余书源随后补齐；多源搜索的完整性不受影响。
/// 2. `ordered(hits:using:pinned:)` —— 结果汇总后按来源类型重排展示顺序，
///    这样先返回的未置顶结果也不会把置顶类型挤到列表后面。
enum SearchPriority {
    /// 默认置顶类型：小说。
    static let defaultPinned: [SearchSourceKind] = [.text]

    /// 用户勾选的置顶类型：去重并保留勾选顺序（顺序即优先级）。
    static func normalizedPinned(_ kinds: [SearchSourceKind]) -> [SearchSourceKind] {
        var output: [SearchSourceKind] = []
        for kind in kinds where !output.contains(kind) {
            output.append(kind)
        }
        return output
    }

    /// 优先级档位：0 最靠前，未置顶的类型排在所有置顶类型之后。
    ///
    /// `pinned` 需是 `normalizedPinned` 的结果，调用方在同一次排序里只归一化一次。
    static func rank(of kind: SearchSourceKind?, pinned: [SearchSourceKind]) -> Int {
        guard let kind, let index = pinned.firstIndex(of: kind) else { return pinned.count }
        return index
    }

    /// 书源下发顺序：稳定排序（同一档内保持原有顺序，不改变书源自身的排序语义）。
    static func ordered(_ sources: [BookSource], pinned: [SearchSourceKind]) -> [BookSource] {
        let ranks = normalizedPinned(pinned)
        guard !ranks.isEmpty else { return sources }
        return sources.enumerated()
            .sorted { lhs, rhs in
                let left = rank(of: SearchSourceKind.kind(of: lhs.element), pinned: ranks)
                let right = rank(of: SearchSourceKind.kind(of: rhs.element), pinned: ranks)
                return left == right ? lhs.offset < rhs.offset : left < right
            }
            .map(\.element)
    }

    /// 结果展示顺序：同样稳定排序，同档内保留各书源的返回顺序。
    static func ordered(_ hits: [RemoteSearchHit],
                        using map: SourceKindMap,
                        pinned: [SearchSourceKind]) -> [RemoteSearchHit] {
        let ranks = normalizedPinned(pinned)
        guard !ranks.isEmpty else { return hits }
        return hits.enumerated()
            .sorted { lhs, rhs in
                let left = rank(of: map.kind(of: lhs.element), pinned: ranks)
                let right = rank(of: map.kind(of: rhs.element), pinned: ranks)
                return left == right ? lhs.offset < rhs.offset : left < right
            }
            .map(\.element)
    }
}

/// 本次搜索里「书源 → 类型」的查表。
///
/// 结果条目只带 `sourceID` / `sourceURL`，类型要从参与本轮搜索的书源上取；
/// ID 优先（书源改名不影响），地址兜底（书源删除后重新导入会换 ID）。
struct SourceKindMap {
    private var byID: [UUID: SearchSourceKind] = [:]
    private var byURL: [String: SearchSourceKind] = [:]

    init(sources: [BookSource] = []) {
        for source in sources {
            guard let kind = SearchSourceKind.kind(of: source) else { continue }
            byID[source.id] = kind
            if !source.sourceURL.isEmpty { byURL[source.sourceURL] = kind }
        }
    }

    func kind(of hit: RemoteSearchHit) -> SearchSourceKind? {
        byID[hit.sourceID] ?? byURL[hit.sourceURL]
    }
}
