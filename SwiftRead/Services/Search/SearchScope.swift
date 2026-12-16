import Foundation

/// 全局搜索的搜索范围。
///
/// 只保存稳定的书源 ID，不保存书源名称：书源改名后仍然识别为同一条书源，
/// 名称在展示时从 `BookSourceStore` 现取。
enum SearchScope: Hashable, Sendable {
    /// 全部「已启用 + 文本类型 + 有搜索能力」的书源。
    case allEnabled
    /// 单个指定书源。
    case source(UUID)

    var sourceID: UUID? {
        if case .source(let id) = self { return id }
        return nil
    }
}

/// 范围解析结果：能参与本次搜索的书源，以及范围本身不可用的原因。
struct SearchScopeResolution: Equatable {
    enum Issue: Equatable {
        /// 一个可搜索的启用书源都没有。
        case noSources
        /// 指定书源已被删除。
        case sourceMissing
        /// 指定书源已停用。
        case sourceDisabled
        /// 指定书源存在但没有搜索能力（非文本类型 / 没有搜索规则）。
        case sourceNotSearchable

        var message: String {
            switch self {
            case .noSources:
                return "还没有可搜索的启用书源。请先在「设置 - 书源管理」导入并启用带搜索规则的书源。"
            case .sourceMissing:
                return "该书源已被删除，无法继续搜索。请重新选择搜索范围。"
            case .sourceDisabled:
                return "该书源已停用，不会参与搜索。重新启用后再试，或改用其他范围。"
            case .sourceNotSearchable:
                return "该书源没有配置搜索规则，无法搜索。请换一个书源或改用全部书源。"
            }
        }
    }

    var sources: [BookSource] = []
    var issue: Issue?

    var isValid: Bool { issue == nil && !sources.isEmpty }
}

/// 把「逻辑范围」翻译成「本次真正要请求的书源」。
///
/// 纯函数：不读全局状态、不发请求，离线测试可以直接断言。
enum SearchScopeResolver {
    static func resolve(_ scope: SearchScope, all: [BookSource]) -> SearchScopeResolution {
        switch scope {
        case .allEnabled:
            // 复用 M15-B 的候选筛选：停用、非文本、没有搜索规则的都不参与。
            let candidates = BookSourceScheduler.ordered(
                MultiSourceSearchEngine.candidates(from: all),
                feature: .search)
            return SearchScopeResolution(sources: candidates,
                                         issue: candidates.isEmpty ? .noSources : nil)

        case .source(let id):
            guard let source = all.first(where: { $0.id == id }) else {
                return SearchScopeResolution(sources: [], issue: .sourceMissing)
            }
            guard source.enabled else {
                return SearchScopeResolution(sources: [], issue: .sourceDisabled)
            }
            guard BookSourceMaintenance.canSearchAny(source) else {
                return SearchScopeResolution(sources: [], issue: .sourceNotSearchable)
            }
            return SearchScopeResolution(sources: [source], issue: nil)
        }
    }

    /// 范围按钮上显示的名称。书源被删掉后不能再显示旧名字。
    static func title(for scope: SearchScope, all: [BookSource]) -> String {
        guard let id = scope.sourceID else { return "全部书源" }
        return all.first(where: { $0.id == id })?.name ?? "书源已删除"
    }

    /// 书源被删除后把范围收回「全部书源」，避免范围长期指向一个不存在的 ID。
    /// 停用不自动改写：用户仍然看到「已停用」提示，可以自己决定换范围。
    static func sanitized(_ scope: SearchScope, all: [BookSource]) -> SearchScope {
        guard let id = scope.sourceID else { return scope }
        return all.contains(where: { $0.id == id }) ? scope : .allEnabled
    }
}

extension RemoteSearchHit {
    /// 按稳定 sourceId 找回书源；书源删除后重新导入会换 ID，此时回退到书源地址。
    func resolvedSource(in sources: [BookSource]) -> BookSource? {
        if let byID = sources.first(where: { $0.id == sourceID }), byID.sourceURL == sourceURL {
            return byID
        }
        return sources.first { $0.sourceURL == sourceURL }
    }
}
