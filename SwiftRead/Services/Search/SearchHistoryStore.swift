import Foundation

/// 搜索历史。
///
/// 只记录**真正提交过**的关键词（按钮、键盘回车、点历史重搜都会走同一个提交入口）：
/// 最近提交的排最前，同一个词不重复出现，最多保留 50 条。
///
/// 搜索历史属于搜索页面本身，不放进半屏设置面板，因此单独一个 Store，
/// 与 `SearchSettingsStore` 各自负责一件事。
@MainActor
final class SearchHistoryStore: ObservableObject {
    static let shared = SearchHistoryStore()
    static let storageKey = "swiftread.search.history"
    /// 最多保留的条数，超出的从最旧的开始丢。
    static let limit = 50
    /// 折叠时展示的条数：历史再多也不挤压搜索结果区域。
    static let collapsedCount = 8

    @Published private(set) var keywords: [String] = []

    /// 传 nil 表示只在内存里跑（离线测试用），不写 UserDefaults。
    private let defaults: UserDefaults?
    private let capacity: Int

    init(defaults: UserDefaults? = .standard, limit: Int = SearchHistoryStore.limit) {
        self.defaults = defaults
        self.capacity = max(1, limit)
        self.keywords = defaults?.stringArray(forKey: Self.storageKey) ?? []
    }

    /// 提交搜索时调用。空关键词、纯空格不落库。
    func record(_ rawKeyword: String) {
        let updated = Self.updated(keywords, recording: rawKeyword, limit: capacity)
        guard updated != keywords else { return }
        keywords = updated
        persist()
    }

    func clear() {
        guard !keywords.isEmpty else { return }
        keywords = []
        persist()
    }

    /// 纯函数：顺序、去重、上限都能离线断言，不依赖存储。
    ///
    /// 展示保留用户输入的原始形式（仅去掉首尾空白），
    /// 去重只用规范化后的键比对，所以「斗破苍穹」与「 斗破苍穹 」不会各留一条。
    static func updated(_ keywords: [String], recording rawKeyword: String, limit: Int) -> [String] {
        let display = rawKeyword.trimmed
        let key = dedupeKey(display)
        guard !key.isEmpty else { return keywords }
        var output = keywords.filter { dedupeKey($0) != key }
        output.insert(display, at: 0)
        let cap = max(1, limit)
        return output.count > cap ? Array(output.prefix(cap)) : output
    }

    /// 去重键：复用精确搜索的文本规范化（全角/半角、首尾与内部空白、大小写），
    /// 只用于比对，展示永远是用户输入的原始形式。
    static func dedupeKey(_ keyword: String) -> String {
        SearchTextNormalizer.normalize(keyword)
    }

    private func persist() {
        guard let defaults else { return }
        defaults.set(keywords, forKey: Self.storageKey)
    }
}
