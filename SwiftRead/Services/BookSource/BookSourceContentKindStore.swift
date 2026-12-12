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
        /// 自动识别出的类型。
        var detected: BookContentKindResult
        /// 用户手动覆盖；`auto` 表示跟随自动识别。
        var override: BookContentKindOverride
        /// 识别 / 覆盖的最后更新时间。
        var updatedAt: Date

        /// 最终生效的类型：手动覆盖优先，否则用识别结果。
        var effectiveKind: BookContentKind {
            override.kind ?? detected.kind
        }

        /// 最终生效的依据。
        var effectiveEvidence: BookContentKindEvidence {
            override.kind != nil ? .manual : detected.evidence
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
    func record(for source: BookSource) -> Record {
        let key = Self.key(for: source)
        if let existing = records[key] {
            // 书源规则可能被更新过（重新导入同一地址），自动识别结果需要跟着刷新；
            // 但手动覆盖必须保留。这里只在「没有手动覆盖」时重算。
            if existing.override == .auto {
                let fresh = BookContentKindDetector.detect(source)
                if fresh != existing.detected {
                    var updated = existing
                    updated.detected = fresh
                    updated.updatedAt = Date()
                    records[key] = updated
                    persist()
                    return updated
                }
            }
            return existing
        }
        let detected = BookContentKindDetector.detect(source)
        let record = Record(detected: detected, override: .auto, updatedAt: Date())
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
        var record = records[key] ?? Record(detected: BookContentKindDetector.detect(source),
                                            override: .auto,
                                            updatedAt: Date())
        record.override = override
        // 恢复自动识别时立刻重算，避免沿用旧的识别结果。
        if override == .auto {
            record.detected = BookContentKindDetector.detect(source)
        }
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
            let detected = BookContentKindDetector.detect(source)
            if var existing = records[key] {
                guard existing.detected != detected else { continue }
                existing.detected = detected
                existing.updatedAt = Date()
                records[key] = existing
                changed = true
            } else {
                records[key] = Record(detected: detected, override: .auto, updatedAt: Date())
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
            let detected = BookContentKindDetector.detect(source)
            records[key] = Record(detected: detected, override: .auto, updatedAt: Date())
            added += 1
            changed = true
        }
        if changed { persist() }
        return added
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
    static func key(for source: BookSource) -> String {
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
