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

    /// 可用于「发现 / 搜索 / 阅读」的已启用书源。
    ///
    /// 包含文本源（0）与漫画源（2）：漫画源的发现、搜索、目录、图片阅读链路
    /// 与文本源完全独立，但入口必须出现在发现页，否则用户根本点不进去。
    /// 音频源（1）暂不支持播放，仍然排除。
    var enabledSources: [BookSource] {
        sources.filter { $0.enabled && ($0.type == 0 || $0.type == 2) }
    }

    /// 已启用的文本书源（小说链路专用，漫画源不参与）。
    var enabledTextSources: [BookSource] {
        sources.filter { $0.enabled && $0.type == 0 }
    }

    var enabledCount: Int { enabledSources.count }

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
        }
        return added
    }

    func update(_ source: BookSource) {
        guard let index = sources.firstIndex(where: { $0.id == source.id }) else { return }
        sources[index] = source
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
                sources[index] = BookSourceMaintenance.merged(item, onto: sources[index])
                outcome.replaced += 1
            }
        }

        if outcome.added > 0 || outcome.replaced > 0 {
            sources.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            persist()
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
        removed.forEach { BookSourceVariableStore.shared.clear(for: $0.sourceURL) }
        persist()
    }

    func delete(ids: Set<UUID>) {
        let removed = sources.filter { ids.contains($0.id) }
        sources.removeAll { ids.contains($0.id) }
        removed.forEach { BookSourceVariableStore.shared.clear(for: $0.sourceURL) }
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
