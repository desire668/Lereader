import Foundation

/// 书源调度权重的来源。
///
/// 原生权重来自阅读 3.0 书源 JSON 的 `weight` 字段（0...99，数值越大越优先）。
/// 用户覆盖独立存储，不改写书源原始 JSON。
enum BookSourceWeightMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case native
    case systemDefault
    case custom

    var id: String { rawValue }

    var title: String {
        switch self {
        case .native: return "书源原生权重"
        case .systemDefault: return "系统默认权重"
        case .custom: return "自定义权重"
        }
    }
}

struct BookSourceWeightPreference: Codable, Equatable, Sendable {
    var mode: BookSourceWeightMode
    var customWeight: Int

    init(mode: BookSourceWeightMode = .native,
         customWeight: Int = BookSourceWeightRules.defaultCustomWeight) {
        self.mode = mode
        self.customWeight = BookSourceWeightRules.clamp(customWeight)
    }

    static let native = BookSourceWeightPreference(mode: .native)
}

enum BookSourceWeightRules {
    static let range = 0...99
    static let defaultWeight = 0
    static let defaultCustomWeight = 50

    static func clamp(_ value: Int) -> Int {
        min(max(value, range.lowerBound), range.upperBound)
    }

    /// 从原始 JSON 读取 `weight`。只认 Legado 标准字段，不把未知扩展字段当权重。
    static func nativeWeight(in object: [String: Any]) -> Int? {
        guard let raw = object["weight"] else { return nil }
        if raw is Bool { return nil }
        if let number = raw as? NSNumber {
            return clamp(number.intValue)
        }
        if let text = raw as? String,
           let value = Int(text.trimmingCharacters(in: .whitespacesAndNewlines)) {
            return clamp(value)
        }
        return nil
    }

    static func nativeWeight(inJSON data: Data) -> Int? {
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return nil
        }
        return nativeWeight(in: object)
    }

    static func nativeWeight(of source: BookSource) -> Int? {
        let object = source.jsonObject
        if !object.isEmpty, let parsed = nativeWeight(in: object) {
            return parsed
        }
        // 旧版本把原始权重拍平在 BookSource.weight 上；rawJSON 没有该字段时兼容读取。
        if source.weight != 0 { return clamp(source.weight) }
        return nil
    }

    static func effectiveWeight(for source: BookSource,
                                preference: BookSourceWeightPreference?) -> Int {
        let preference = preference ?? .native
        switch preference.mode {
        case .native:
            return nativeWeight(of: source) ?? defaultWeight
        case .systemDefault:
            return defaultWeight
        case .custom:
            return clamp(preference.customWeight)
        }
    }

    /// 覆盖导入时若新 JSON 没写 `weight`，把旧原生权重原样写回，避免无意丢失。
    static func injectingNativeWeight(_ weight: Int, into data: Data) -> Data {
        guard var object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return data
        }
        object["weight"] = clamp(weight)
        return (try? JSONSerialization.data(withJSONObject: object, options: [])) ?? data
    }
}

/// 用户自定义权重与覆盖模式的独立存储。
///
/// 不写入书源原始 JSON，也不写入健康记录。所有方法线程安全，
/// 供搜索、发现、调度与管理界面共同读取。
final class BookSourceWeightStore {
    static let shared = BookSourceWeightStore()
    static let didChangeNotification = Notification.Name("BookSourceWeightDidChange")

    private let lock = NSLock()
    private var preferences: [UUID: BookSourceWeightPreference] = [:]
    private let fileURL: URL
    private let queue = DispatchQueue(label: "com.swiftread.booksource.weights", qos: .utility)

    private convenience init() {
        self.init(directory: nil)
    }

    init(directory: URL?) {
        let base: URL
        if let directory {
            base = directory
        } else {
            base = Self.defaultDirectory()
        }
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        fileURL = base.appendingPathComponent("weights.json")
        load()
    }

    static func defaultDirectory() -> URL {
        if let override = ProcessInfo.processInfo.environment["SWIFTREAD_STATE_DIR"],
           !override.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return URL(fileURLWithPath: override, isDirectory: true)
                .appendingPathComponent("BookSourceState", isDirectory: true)
        }
        return AppPaths.applicationSupport
            .appendingPathComponent("BookSourceState", isDirectory: true)
    }

    func preference(for sourceID: UUID) -> BookSourceWeightPreference {
        lock.lock()
        defer { lock.unlock() }
        return preferences[sourceID] ?? .native
    }

    func setPreference(_ preference: BookSourceWeightPreference, for sourceID: UUID) {
        let normalized = BookSourceWeightPreference(mode: preference.mode,
                                                    customWeight: preference.customWeight)
        lock.lock()
        let changed = preferences[sourceID] != normalized
        if changed { preferences[sourceID] = normalized }
        let snapshot = preferences
        if changed { persist(snapshot) }
        lock.unlock()
        guard changed else { return }
        notifyChange()
    }

    func setMode(_ mode: BookSourceWeightMode, for sourceID: UUID) {
        var current = preference(for: sourceID)
        current.mode = mode
        setPreference(current, for: sourceID)
    }

    func setCustomWeight(_ weight: Int, for sourceID: UUID) {
        var current = preference(for: sourceID)
        current.customWeight = BookSourceWeightRules.clamp(weight)
        setPreference(current, for: sourceID)
    }

    func reset(_ sourceID: UUID) {
        lock.lock()
        let removed = preferences.removeValue(forKey: sourceID) != nil
        let snapshot = preferences
        if removed { persist(snapshot) }
        lock.unlock()
        guard removed else { return }
        notifyChange()
    }

    func remove(_ sourceID: UUID) {
        reset(sourceID)
    }

    func effectiveWeight(for source: BookSource) -> Int {
        BookSourceWeightRules.effectiveWeight(for: source,
                                              preference: preference(for: source.id))
    }

    func snapshot() -> [UUID: BookSourceWeightPreference] {
        lock.lock()
        defer { lock.unlock() }
        return preferences
    }

    func flush() {
        queue.sync {}
    }

    // MARK: - 磁盘

    private func load() {
        guard let data = try? Data(contentsOf: fileURL),
              let decoded = try? JSONDecoder().decode([String: BookSourceWeightPreference].self,
                                                      from: data) else { return }
        var loaded: [UUID: BookSourceWeightPreference] = [:]
        for (key, value) in decoded {
            guard let id = UUID(uuidString: key) else { continue }
            loaded[id] = BookSourceWeightPreference(mode: value.mode,
                                                    customWeight: value.customWeight)
        }
        lock.lock()
        preferences = loaded
        lock.unlock()
    }

    private func persist(_ snapshot: [UUID: BookSourceWeightPreference]) {
        var encoded: [String: BookSourceWeightPreference] = [:]
        for (id, value) in snapshot { encoded[id.uuidString] = value }
        let url = fileURL
        queue.async {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            guard let data = try? encoder.encode(encoded) else { return }
            try? data.write(to: url, options: .atomic)
        }
    }

    private func notifyChange() {
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: Self.didChangeNotification, object: nil)
        }
    }
}
