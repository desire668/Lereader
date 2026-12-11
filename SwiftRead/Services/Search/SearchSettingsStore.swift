import Foundation
import Combine

/// 搜索页的持久化设置。
///
/// 三项都在半屏面板里：是否搜索全部书源、搜索置顶站点类型、精确搜索。
/// 搜索历史不在这里 —— 它是搜索页面上的内容，由 `SearchHistoryStore` 单独负责
/// （这里只持有引用，搜索页才不用在两处各取一次）。
///
/// 搜索范围保留原有语义与默认值：默认「全部书源」；关闭时记下具体书源，
/// 只在两个值成对更新时才写入，避免出现「开关关着却没有书源」的中间态。
@MainActor
final class SearchSettingsStore: ObservableObject {
    static let shared = SearchSettingsStore()
    static let storageKey = "swiftread.search.settings"

    /// 是否搜索全部书源。默认沿用原搜索页的默认值：全部书源。
    @Published private(set) var searchAllSources: Bool {
        didSet { persist() }
    }
    /// 关闭「搜索全部书源」时选中的书源；书源被删除后由搜索页回收为全部书源。
    @Published private(set) var preferredSourceID: UUID? {
        didSet { persist() }
    }
    /// 置顶站点类型，数组顺序即优先级。
    @Published private(set) var pinnedSourceTypes: [SearchSourceKind] {
        didSet { persist() }
    }
    /// 精确搜索，默认开启。
    @Published var isExactSearchEnabled: Bool {
        didSet { persist() }
    }

    let history: SearchHistoryStore

    private let defaults: UserDefaults?

    private struct Snapshot: Codable {
        var searchAllSources: Bool
        var preferredSourceID: UUID?
        /// 旧数据中不存在，解码时回落到默认置顶类型。
        var pinnedSourceTypes: [SearchSourceKind]?
        var isExactSearchEnabled: Bool?
    }

    /// `defaults` 传 nil 表示只在内存里跑（离线测试用）；`history` 传 nil 用共享实例。
    init(defaults: UserDefaults? = .standard, history: SearchHistoryStore? = nil) {
        self.defaults = defaults
        self.history = history ?? SearchHistoryStore.shared

        var allSources = true
        var preferred: UUID?
        var pinned = SearchPriority.defaultPinned
        var exact = true

        if let data = defaults?.data(forKey: Self.storageKey),
           let snapshot = try? JSONDecoder().decode(Snapshot.self, from: data) {
            allSources = snapshot.searchAllSources
            preferred = snapshot.preferredSourceID
            pinned = SearchPriority.normalizedPinned(snapshot.pinnedSourceTypes ?? SearchPriority.defaultPinned)
            exact = snapshot.isExactSearchEnabled ?? true
        }
        // 没有具体书源就无法关闭「全部书源」：存储被手工改坏时回到默认值，不留下无解状态。
        if !allSources, preferred == nil { allSources = true }

        self.searchAllSources = allSources
        self.preferredSourceID = preferred
        self.pinnedSourceTypes = pinned
        self.isExactSearchEnabled = exact
    }

    // MARK: - 搜索范围

    /// 上一次保存的范围，用于搜索页启动时恢复。
    var savedScope: SearchScope {
        guard !searchAllSources, let preferredSourceID else { return .allEnabled }
        return .source(preferredSourceID)
    }

    /// 搜索页每次改范围都写回来（面板切开关、面板里换书源、书源删除后的回收）。
    ///
    /// `.allEnabled` 时保留 `preferredSourceID`：下次关掉「全部书源」还能回到原书源。
    func record(_ scope: SearchScope) {
        switch scope {
        case .allEnabled:
            apply(allSources: true, preferred: preferredSourceID)
        case .source(let id):
            apply(allSources: false, preferred: id)
        }
    }

    private func apply(allSources: Bool, preferred: UUID?) {
        if searchAllSources != allSources { searchAllSources = allSources }
        if preferredSourceID != preferred { preferredSourceID = preferred }
    }

    // MARK: - 置顶站点类型

    func isPinned(_ kind: SearchSourceKind) -> Bool {
        pinnedSourceTypes.contains(kind)
    }

    /// 勾选 / 取消勾选。重复勾选不会移位，取消后顺序由剩余项保持。
    func togglePinned(_ kind: SearchSourceKind) {
        var next = pinnedSourceTypes
        if let index = next.firstIndex(of: kind) {
            next.remove(at: index)
        } else {
            next.append(kind)
        }
        pinnedSourceTypes = SearchPriority.normalizedPinned(next)
    }

    // MARK: - 持久化

    private func persist() {
        guard let defaults else { return }
        let snapshot = Snapshot(searchAllSources: searchAllSources,
                                preferredSourceID: preferredSourceID,
                                pinnedSourceTypes: pinnedSourceTypes,
                                isExactSearchEnabled: isExactSearchEnabled)
        if let data = try? JSONEncoder().encode(snapshot) {
            defaults.set(data, forKey: Self.storageKey)
        }
    }
}
