import Foundation
import Combine

/// 书源内容类型（小说 / 漫画 / 未识别）的持久化存储。
///
/// 为什么不写进 `BookSource`：
/// - `BookSource` 是 Codable 结构体，直接加字段会让旧数据解码失败，
///   或者需要写自定义解码器，风险与收益不成比例；
/// - 原始 `bookSourceType` 必须保持书源文件里的值，识别结果属于「应用派生数据」，
///   本就应该与原始数据分开存；
/// - 独立文件可以随时重算、随时丢弃，不影响书源本身的可用性。
///
/// 存储结构：`sourceURL`（归一化后）→ 记录。
/// 用 `sourceURL` 而不是 `UUID`：书源被删除后重新导入会换 `id`，
/// 但地址不变，类型判断应当延续。
@MainActor
final class BookSourceContentKindStore: ObservableObject {
    static let shared = BookSourceContentKindStore()

    /// 单个书源的类型记录。
    struct Record: Codable, Equatable, Sendable {
        /// 原始书源声明，独立保存，规则变化或重新识别不会改写这一层。
        var declaration: BookSourceContentDeclaration
        /// 规则静态推断，独立保存，不冒充 `bookSourceType` 声明。
        var inference: BookSourceRuntimeInference
        /// 用户手动覆盖；`auto` 表示跟随自动识别。
        var override: BookContentKindOverride
        /// 识别 / 覆盖的最后更新时间。
        var updatedAt: Date

        init(declaration: BookSourceContentDeclaration,
             inference: BookSourceRuntimeInference,
             override: BookContentKindOverride,
             updatedAt: Date) {
            self.declaration = declaration
            self.inference = inference
            self.override = override
            self.updatedAt = updatedAt
        }

        private enum CodingKeys: String, CodingKey {
            case declaration
            case inference
            case override
            case updatedAt
            case detected
        }

        /// 兼容旧版 `BookSourceContentKind.json`：旧文件只有 `detected`。
        ///
        /// 读入时把旧结果降为推断层，声明层先置空；首次 `record(for:)`
        /// 会用完整书源重新补齐声明与推断，因此覆盖选择不会丢。
        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            override = try container.decodeIfPresent(BookContentKindOverride.self,
                                                     forKey: .override) ?? .auto
            updatedAt = try container.decodeIfPresent(Date.self,
                                                       forKey: .updatedAt) ?? Date()
            if let declaration = try container.decodeIfPresent(
                BookSourceContentDeclaration.self, forKey: .declaration),
               let inference = try container.decodeIfPresent(
                BookSourceRuntimeInference.self, forKey: .inference) {
                self.declaration = declaration
                self.inference = inference
            } else if let legacy = try container.decodeIfPresent(
                BookContentKindResult.self, forKey: .detected) {
                declaration = .unspecified
                inference = Self.inference(fromLegacy: legacy)
            } else {
                declaration = .unspecified
                inference = .none
            }
        }

        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(declaration, forKey: .declaration)
            try container.encode(inference, forKey: .inference)
            try container.encode(override, forKey: .override)
            try container.encode(updatedAt, forKey: .updatedAt)
        }

        private static func inference(fromLegacy legacy: BookContentKindResult) -> BookSourceRuntimeInference {
            switch legacy.evidence {
            case .ruleComic:
                return BookSourceRuntimeInference(inferredKind: .comic,
                                                  comicScore: 3,
                                                  novelScore: 0,
                                                  comicSignals: legacy.signals,
                                                  novelSignals: [])
            case .ruleNovel:
                return BookSourceRuntimeInference(inferredKind: .novel,
                                                  comicScore: 0,
                                                  novelScore: 3,
                                                  comicSignals: [],
                                                  novelSignals: legacy.signals)
            case .manual, .declaredImage, .declaredAudio, .insufficient:
                return .none
            }
        }

        /// 最终解析结果：手动覆盖 → 声明 → 运行时规则推断。
        var resolved: BookContentKindResult {
            BookContentKindResolver.resolve(declaration: declaration,
                                            inference: inference,
                                            override: override)
        }

        /// 最终生效的类型。
        var effectiveKind: BookContentKind {
            resolved.kind
        }

        /// 最终生效的依据。
        var effectiveEvidence: BookContentKindEvidence {
            resolved.evidence
        }
    }

    @Published private(set) var records: [String: Record] = [:]

    private let fileURL: URL
    private let queue = DispatchQueue(label: "com.swiftread.booksource.kind", qos: .utility)

    private convenience init() {
        self.init(directory: nil)
    }

    /// `directory` 仅在测试时注入临时目录。
    init(directory: URL?) {
        let dir: URL
        if let directory {
            dir = directory
        } else {
            let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            dir = base.appendingPathComponent("BookSources", isDirectory: true)
        }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        fileURL = dir.appendingPathComponent("BookSourceContentKind.json")
        load()
    }

    // MARK: - 查询

    /// 取一个书源最终生效的内容类型。
    ///
    /// 没有记录时（例如刚升级、还没跑过补全）**当场识别一次**并落库，
    /// 保证任何调用点都不会拿到「未知」而误走小说链路。
    func kind(of source: BookSource) -> BookContentKind {
        record(for: source).effectiveKind
    }

    /// 取完整记录（含依据与信号），没有则当场识别。
    ///
    /// 性能要点：这是**渲染路径上的高频调用**（书架每行、搜索范围、发现页）。
    /// 识别本身走 `BookContentKindDetector.detectCached`（进程级缓存，
    /// 规则没变就零解析返回），这里只做字典查找，不再自己维护一份缓存 ——
    /// 两层缓存会让「规则变了要失效」的时机变得难以推理。
    func record(for source: BookSource) -> Record {
        let key = Self.key(for: source)
        let inspection = BookContentKindDetector.inspectCached(source)

        // 已有记录：只对齐声明层和推断层，手动覆盖始终保留。
        if var existing = records[key] {
            if existing.declaration != inspection.declaration
                || existing.inference != inspection.inference {
                existing.declaration = inspection.declaration
                existing.inference = inspection.inference
                existing.updatedAt = Date()
                records[key] = existing
                persist()
            }
            return existing
        }

        let record = Record(declaration: inspection.declaration,
                            inference: inspection.inference,
                            override: .auto,
                            updatedAt: Date())
        records[key] = record
        persist()
        return record
    }

    /// 书源是否按漫画处理。
    func isComic(_ source: BookSource) -> Bool {
        kind(of: source) == .comic
    }

    // MARK: - 写入

    /// 用户手动指定类型。传 `.auto` 表示恢复自动识别（立即重算）。
    func setOverride(_ override: BookContentKindOverride, for source: BookSource) {
        let key = Self.key(for: source)
        let inspection = BookContentKindDetector.inspectCached(source)
        var record = records[key] ?? Record(declaration: inspection.declaration,
                                            inference: inspection.inference,
                                            override: .auto,
                                            updatedAt: Date())
        record.declaration = inspection.declaration
        record.inference = inspection.inference
        record.override = override
        record.updatedAt = Date()
        records[key] = record
        persist()
    }

    /// 重算指定书源的自动识别结果（保留手动覆盖）。
    ///
    /// 用于「重新导入 / 覆盖更新」场景：书源规则变了，识别结果要跟着变，
    /// 但用户手动指定的类型不能被冲掉。
    func refreshDetected(for sources: [BookSource]) {
        var changed = false
        for source in sources {
            let key = Self.key(for: source)
            let inspection = BookContentKindDetector.inspectCached(source)
            if var existing = records[key] {
                guard existing.declaration != inspection.declaration
                    || existing.inference != inspection.inference else { continue }
                existing.declaration = inspection.declaration
                existing.inference = inspection.inference
                existing.updatedAt = Date()
                records[key] = existing
                changed = true
            } else {
                records[key] = Record(declaration: inspection.declaration,
                                      inference: inspection.inference,
                                      override: .auto,
                                      updatedAt: Date())
                changed = true
            }
        }
        if changed { persist() }
    }

    /// 批量补全：给所有还没有记录的书源跑一次识别。
    ///
    /// 可重复执行：已有记录（含手动覆盖）一律跳过，不会产生重复数据，
    /// 也不会覆盖用户的手动选择。
    @discardableResult
    func backfill(_ sources: [BookSource]) -> Int {
        var added = 0
        var changed = false
        for source in sources {
            let key = Self.key(for: source)
            if records[key] != nil { continue }
            let inspection = BookContentKindDetector.inspectCached(source)
            records[key] = Record(declaration: inspection.declaration,
                                  inference: inspection.inference,
                                  override: .auto,
                                  updatedAt: Date())
            added += 1
            changed = true
        }
        if changed { persist() }
        return added
    }

    /// 后台补全：识别在后台线程算，主线程只写结果。
    ///
    /// 启动时用这个而不是 `backfill`：全量识别 200+ 书源约 250 ms，
    /// 即使放在 `Task { @MainActor }` 里也还是占主线程，冷启动会顿一下。
    /// 识别本身是纯计算（不碰 UI、不碰文件），完全可以脱离主线程。
    func backfillInBackground(_ sources: [BookSource]) {
        // 先挑出真正缺记录的书源，避免把「已有记录」也丢进后台白算一遍。
        let pending = sources.filter { records[Self.key(for: $0)] == nil }
        guard !pending.isEmpty else {
            // 没有待补的，仍要清理已删书源，避免记录文件无限增长。
            prune(keeping: sources)
            return
        }
        Task.detached(priority: .utility) {
            // 后台只做识别，不碰 `records`（@MainActor 隔离）。
            var inspections: [(String, BookSourceContentKindResolution)] = []
            inspections.reserveCapacity(pending.count)
            for source in pending {
                inspections.append((Self.key(for: source),
                                    BookContentKindDetector.inspectCached(source)))
            }
            let completed = inspections
            await MainActor.run {
                let store = BookSourceContentKindStore.shared
                var changed = false
                for (key, inspection) in completed where store.records[key] == nil {
                    store.records[key] = Record(declaration: inspection.declaration,
                                                inference: inspection.inference,
                                                override: .auto,
                                                updatedAt: Date())
                    changed = true
                }
                if changed { store.persist() }
                store.prune(keeping: BookSourceStore.shared.sources)
            }
        }
    }

    /// 删除已不存在的书源记录，避免文件无限增长。
    ///
    /// 只清理「书源列表里确实没有」的键；手动覆盖也会一并清理，
    /// 因为书源本身已删除，保留覆盖没有意义（重新导入时会重新识别）。
    func prune(keeping sources: [BookSource]) {
        let alive = Set(sources.map { Self.key(for: $0) })
        let before = records.count
        records = records.filter { alive.contains($0.key) }
        if records.count != before { persist() }
    }

    // MARK: - 持久化

    /// 归一化键：地址去掉末尾斜杠、转小写；没有地址时退回名称。
    ///
    /// 与 `BookSource.dedupeKey` 保持同样的归一化思路，但不复用它 ——
    /// 那边是「去重」语义，这里是「类型记录」语义，两者将来可能分叉。
    ///
    /// `nonisolated`：后台补全要在非主线程算键，纯字符串处理不涉及状态。
    nonisolated static func key(for source: BookSource) -> String {
        let url = source.sourceURL
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        if !url.isEmpty { return "url:" + url.trimmingCharacters(in: CharacterSet(charactersIn: "/")) }
        return "name:" + source.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private func load() {
        guard let data = try? Data(contentsOf: fileURL) else { return }
        guard let decoded = try? JSONDecoder().decode([String: Record].self, from: data) else { return }
        records = decoded
    }

    private func persist() {
        let snapshot = records
        let url = fileURL
        queue.async {
            guard let data = try? JSONEncoder().encode(snapshot) else { return }
            try? data.write(to: url, options: .atomic)
        }
    }
}
