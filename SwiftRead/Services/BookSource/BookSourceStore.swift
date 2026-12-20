import Foundation
import Combine

/// 书源持久化仓库。
///
/// 使用单个 JSON 文件（Application Support/BookSources.json）而不是 SwiftData：
/// 书源本身来自外部 JSON，结构随阅读 3.0 规范演进，文件存储能原样保留未知字段，
/// 也不会把书源表结构混进书籍数据库。
@MainActor
final class BookSourceStore: ObservableObject {
    static let shared = BookSourceStore()

    @Published private(set) var sources: [BookSource] = []

    private let fileURL: URL
    private let queue = DispatchQueue(label: "com.swiftread.booksource.store", qos: .utility)

    private convenience init() {
        self.init(directory: nil)
    }

    /// `directory` 仅在测试时注入临时目录，App 内固定为 Application Support/BookSources。
    init(directory: URL?) {
        let dir: URL
        if let directory {
            dir = directory
        } else {
            let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            dir = base.appendingPathComponent("BookSources", isDirectory: true)
        }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        fileURL = dir.appendingPathComponent("BookSources.json")
        load()
    }

    // MARK: - 查询

    /// 管理页 / 设置页统计用：**所有** `enabled == true` 的独立书源数量。
    ///
    /// 刻意不按类型过滤。开关打开就该计入——否则会出现
    /// 「列表里 13 个开关都开着，标题却写已启用 4」这种自相矛盾的界面
    /// （历史上音频源、漫画源都因为这里多做了一次类型过滤而踩过同一个坑）。
    var enabledCount: Int { sources.lazy.filter(\.enabled).count }

    /// 发现页数据源：**已启用 + 类型可读 + 真的有发现地址**。
    ///
    /// 三个条件缺一不可，且与管理页每条书源的「可浏览发现」标签同源：
    /// - 未启用的不出现（产品规则：发现页只看启用）；
    /// - 音频 1 / 视频 4 没有播放链路；
    /// - `exploreUrl` 为空的书源（如只有搜索规则的站点）根本无法浏览发现，
    ///   列进去点开就是错误页。
    /// 后两类仍算「已启用」，会出现在书源管理页并计入 `enabledCount`。
    ///
    /// 结果缓存到 `sources` 下次变更：这是发现页 / 搜索页 body 里的高频属性，
    /// 每次重新 filter 200 个书源 + 逐个判类型会让切页掉帧。
    private var discoverableCache: [BookSource]?
    var discoverableSources: [BookSource] {
        let filtered: [BookSource]
        if let discoverableCache {
            filtered = discoverableCache
        } else {
            filtered = sources.filter { $0.enabled && $0.supportsDiscovery && $0.hasExploreEntry }
            discoverableCache = filtered
        }
        return BookSourceScheduler.ordered(filtered, feature: .explore)
    }

    var discoverableCount: Int { discoverableSources.count }

    /// 书源索引：`sourceURL` → 书源，用于书架渲染时的 O(1) 查找。
    ///
    /// 书架每行都要按 `sourceURL` 找回来源书源（判断是否漫画、是否已删除），
    /// 原来每行都 `sources.first { ... }` 线性扫全部书源 —— 200 个书源 × 50 行
    /// 就是上万次比较，切页时肉眼可见卡顿。这里建一次索引复用。
    ///
    /// 索引在 `sources` 变化时失效重建；用版本号避免每次读取都重算。
    private var indexCache: [String: BookSource]?
    private var indexVersion = -1
    private var currentVersion = 0

    /// 按地址找书源（O(1)）。
    func source(url: String) -> BookSource? {
        rebuildIndexIfNeeded()
        return indexCache?[url.lowercased()]
    }

    /// 地址 → 书源 的只读索引快照。
    var sourcesByURL: [String: BookSource] {
        rebuildIndexIfNeeded()
        return indexCache ?? [:]
    }

    private func rebuildIndexIfNeeded() {
        guard indexVersion != currentVersion else { return }
        var map: [String: BookSource] = [:]
        map.reserveCapacity(sources.count)
        for source in sources {
            let key = source.sourceURL.lowercased()
            // 同地址只留第一条：与 `source(in:)` 的「先命中先返回」语义一致。
            if map[key] == nil { map[key] = source }
        }
        indexCache = map
        indexVersion = currentVersion
    }

    /// 让索引失效。`sources` 的任何写入都要调用。
    private func invalidateIndex() {
        currentVersion &+= 1
        // 派生缓存一并失效：索引与 discoverable 都依赖 sources 内容。
        discoverableCache = nil
    }

    func source(id: UUID) -> BookSource? {
        sources.first { $0.id == id }
    }

    func existingKeys() -> Set<String> {
        Set(sources.map(\.dedupeKey))
    }

    func isDuplicate(_ key: String) -> Bool {
        sources.contains { $0.dedupeKey == key }
    }

    // MARK: - 写入

    /// 批量新增，自动跳过重复。返回实际写入数量。
    @discardableResult
    func add(_ newSources: [BookSource]) -> Int {
        var keys = existingKeys()
        var added = 0
        for item in newSources {
            guard !keys.contains(item.dedupeKey) else { continue }
            keys.insert(item.dedupeKey)
            sources.append(item)
            added += 1
        }
        if added > 0 {
            sources.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            persist()
            // 新书源立即跑一次内容类型识别并落库：让「导入时」就确定小说/漫画，
            // 而不是等到第一次打开书籍时临时猜。
            BookSourceContentKindStore.shared.backfill(sources)
        }
        return added
    }

    func update(_ source: BookSource) {
        guard let index = sources.firstIndex(where: { $0.id == source.id }) else { return }
        sources[index] = source
        InferenceStore.shared.invalidate(sourceID: source.id)
        BookSourceService.shared.invalidateHeaderCache(for: source.id)
        persist()
    }

    /// 按导入计划落库。
    ///
    /// - `skip`：重复条目原样保留本地版本；
    /// - `overwrite`：用新定义替换旧书源，但保留 `id` / 导入时间 / 启用状态，
    ///   书架里的远程书籍靠 `sourceID` 找书源，换 ID 会让它们全部失效。
    @discardableResult
    func apply(candidates: [BookSource],
               policy: BookSourceDuplicatePolicy,
               invalidCount: Int = 0) -> BookSourceImportOutcome {
        var outcome = BookSourceImportOutcome()
        outcome.invalid = invalidCount
        let plan = BookSourceMaintenance.plan(candidates: candidates, existing: sources)

        for item in plan.fresh {
            sources.append(item)
            outcome.added += 1
        }

        switch policy {
        case .skip:
            outcome.skipped += plan.duplicates.count
        case .overwrite:
            for item in plan.duplicates {
                guard let index = sources.firstIndex(where: { $0.dedupeKey == item.dedupeKey }) else {
                    // 理论上不会发生；真发生了也不能把条目丢掉。
                    sources.append(item)
                    outcome.added += 1
                    continue
                }
                let merged = BookSourceMaintenance.merged(item, onto: sources[index])
                sources[index] = merged
                InferenceStore.shared.invalidate(sourceID: merged.id)
                BookSourceService.shared.invalidateHeaderCache(for: merged.id)
                outcome.replaced += 1
            }
        }

        if outcome.added > 0 || outcome.replaced > 0 {
            sources.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            persist()
            // 覆盖导入时书源规则可能变了，自动识别结果要跟着更新；
            // `backfill` 只补没有记录的，`refreshDetected` 负责重算已有的（保留手动覆盖）。
            BookSourceContentKindStore.shared.backfill(sources)
            if outcome.replaced > 0 {
                BookSourceContentKindStore.shared.refreshDetected(for: plan.duplicates.compactMap { item in
                    sources.first { $0.dedupeKey == item.dedupeKey }
                })
            }
        }
        return outcome
    }

    func setEnabled(_ enabled: Bool, for id: UUID) {
        guard let index = sources.firstIndex(where: { $0.id == id }) else { return }
        sources[index].enabled = enabled
        persist()
    }

    /// 批量启用 / 禁用：只改动命中的条目，未选中的书源保持原状。
    /// 返回实际改动的数量，便于界面反馈「已启用 N 个」。
    @discardableResult
    func setEnabled(_ enabled: Bool, for ids: Set<UUID>) -> Int {
        var changed = 0
        for index in sources.indices where ids.contains(sources[index].id) {
            if sources[index].enabled != enabled {
                sources[index].enabled = enabled
                changed += 1
            }
        }
        if changed > 0 { persist() }
        return changed
    }

    func delete(id: UUID) {
        let removed = sources.filter { $0.id == id }
        sources.removeAll { $0.id == id }
        // 书源删掉后它的变量空间（token、动态域名等）不应继续留在磁盘上。
        removed.forEach {
            BookSourceVariableStore.shared.clear(for: $0.sourceURL)
            BookSourceHealthManager.shared.remove(sourceID: $0.id)
            BookSourceWeightStore.shared.remove($0.id)
            InferenceStore.shared.invalidate(sourceID: $0.id)
            BookSourceService.shared.invalidateHeaderCache(for: $0.id)
        }
        persist()
    }

    func delete(ids: Set<UUID>) {
        let removed = sources.filter { ids.contains($0.id) }
        sources.removeAll { ids.contains($0.id) }
        removed.forEach {
            BookSourceVariableStore.shared.clear(for: $0.sourceURL)
            BookSourceHealthManager.shared.remove(sourceID: $0.id)
            BookSourceWeightStore.shared.remove($0.id)
            InferenceStore.shared.invalidate(sourceID: $0.id)
            BookSourceService.shared.invalidateHeaderCache(for: $0.id)
        }
        persist()
    }

    // MARK: - 磁盘

    /// 等待排队中的写盘完成。仅测试与「导前/删前需确认落盘」这类场景使用。
    func flush() {
        queue.sync {}
    }

    private func load() {
        guard let data = try? Data(contentsOf: fileURL) else { return }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        if let decoded = try? decoder.decode([BookSource].self, from: data) {
            sources = decoded.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        }
    }

    private func persist() {
        // 所有对 sources 的写入最终都会走到这里，索引在此统一失效，
        // 避免逐个写入点漏调（漏一处就会读到过期的书源快照）。
        invalidateIndex()
        let snapshot = sources
        let url = fileURL
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        queue.async {
            guard let data = try? encoder.encode(snapshot) else { return }
            try? data.write(to: url, options: .atomic)
        }
    }
}
