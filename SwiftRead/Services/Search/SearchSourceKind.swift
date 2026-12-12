import Foundation

/// 可以置顶的站点类型。
///
/// 阅读 3.0 的 `bookSourceType` 有 0 文本 / 1 音频 / 2 图片，闲阅目前正式跑通的
/// 只有文本与漫画两条阅读链路（见 `BookSourceMaintenance.canSearch` /
/// `canSearchComic`），所以这里只暴露这两种，不引入没有内容链路可走的类型。
enum SearchSourceKind: String, Codable, CaseIterable, Identifiable, Sendable {
    case text
    case comic

    var id: String { rawValue }

    /// 对应阅读 3.0 的 `bookSourceType`。
    var bookSourceType: Int {
        switch self {
        case .text: return 0
        case .comic: return 2
        }
    }

    var title: String {
        switch self {
        case .text: return "小说"
        case .comic: return "漫画"
        }
    }

    init?(bookSourceType: Int) {
        switch bookSourceType {
        case 0: self = .text
        case 2: self = .comic
        default: return nil
        }
    }

    /// 书源所属的可置顶类型；音频等没有阅读链路的书源返回 nil。
    /// 书源所属的可置顶类型；音频等没有阅读链路的书源返回 nil。
    ///
    /// 按识别后的业务类型映射，而不是原始 `bookSourceType`：
    /// 松子漫画声明为 0，按原始字段会被归到「小说」分组。
    static func kind(of source: BookSource) -> SearchSourceKind? {
        switch BookContentKindDetector.detectCached(source).kind {
        case .novel: return .text
        case .comic: return .comic
        case .unknown: return nil
        }
    }

    /// 面板里的展示顺序：已置顶的按用户勾选顺序在前（顺序即优先级），
    /// 未置顶的按固定顺序排在后面，保证标签位置稳定。
    static func displayOrder(pinned: [SearchSourceKind]) -> [SearchSourceKind] {
        let ordered = SearchPriority.normalizedPinned(pinned)
        return ordered + allCases.filter { !ordered.contains($0) }
    }
}
