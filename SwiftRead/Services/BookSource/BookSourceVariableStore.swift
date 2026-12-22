import Foundation
import os

/// 书源变量存储：每个书源一份独立的键值空间，落盘到磁盘，App 重启后仍在。
///
/// 阅读 3.0 里 `java.put(k, v)` / `java.get(k)` 与 `source.getVariable()` 共享同一份
/// 「书源变量」，常被用来缓存登录 token、动态域名、分类映射等。这里按书源地址
/// （bookSourceUrl）而不是 UUID 归档，重新导入同一书源时变量仍然可用。
final class BookSourceVariableStore {
    static let shared = BookSourceVariableStore()

    /// 阅读 3.0 `source.getVariable()` / `source.setVariable(value)` 保存的整段变量。
    /// 与按 key 存取的普通书源变量共用持久化文件，但不应暴露给 `all(for:)` 调用方。
    static let sourceVariableKey = "__swiftread_legado_source_variable__"

    private let lock = NSLock()
    private var storage: [String: [String: String]] = [:]
    /// 发现页控件的当前值。阅读 3.0 把它们保存在独立于书源变量的 infoMap 中，
    /// 例如「分类 / 排行」切换后，发现脚本和分类地址脚本都会继续读取这个值。
    private var exploreInfoStorage: [String: [String: String]] = [:]
    /// 书籍级变量：key 为「书源作用域 + 分隔符 + 书籍地址」，与书源变量严格隔离。
    private var bookStorage: [String: [String: String]] = [:]
    /// 曾经按书籍作用域写入过的键。读取时若当前书籍没有该键，不再回退到
    /// 书源级旧值，避免另一本书的值串进来；普通书源级 token / 动态域名仍可回退。
    private var bookScopedKeys: [String: Set<String>] = [:]
    private let fileURL: URL
    private let exploreInfoFileURL: URL
    private let bookFileURL: URL
    private let queue = DispatchQueue(label: "com.swiftread.booksource.variables", qos: .utility)
    private let logger = Logger(subsystem: "com.swiftread.app", category: "BookSourceVars")

    /// `directory` 仅用于测试：指向同一目录即可模拟一次「App 重启后重新加载」。
    init(directory: URL? = nil) {
        let base: URL
        if let directory {
            base = directory
        } else {
            base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("BookSources", isDirectory: true)
        }
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        fileURL = base.appendingPathComponent("variables.json")
        exploreInfoFileURL = base.appendingPathComponent("explore-info.json")
        bookFileURL = base.appendingPathComponent("book-variables.json")
        load()
    }

    private static let bookScopeSeparator = "\u{1F}"

    private static func bookScope(sourceKey: String, bookKey: String) -> String {
        sourceKey + bookScopeSeparator + bookKey
    }

    // MARK: - 读写

    func variable(_ key: String, for sourceKey: String) -> String? {
        guard !key.isEmpty else { return nil }
        lock.lock()
        defer { lock.unlock() }
        return storage[sourceKey]?[key]
    }

    func sourceVariable(for sourceKey: String) -> String {
        variable(Self.sourceVariableKey, for: sourceKey) ?? ""
    }

    @discardableResult
    func setSourceVariable(_ value: String, for sourceKey: String) -> String {
        setVariable(value, key: Self.sourceVariableKey, for: sourceKey)
    }

    @discardableResult
    func setVariable(_ value: String, key: String, for sourceKey: String) -> String {
        guard !key.isEmpty else { return value }
        lock.lock()
        storage[sourceKey, default: [:]][key] = value
        let snapshot = storage
        lock.unlock()
        persist(snapshot)
        if Self.isSensitive(key) {
            // 凭据类变量只记录「写了哪个键」，不落日志内容。
            logger.debug("写入敏感变量 \(key, privacy: .public)（值已隐藏）")
        }
        return value
    }

    func removeVariable(_ key: String, for sourceKey: String) {
        lock.lock()
        storage[sourceKey]?.removeValue(forKey: key)
        if storage[sourceKey]?.isEmpty == true { storage[sourceKey] = nil }
        let snapshot = storage
        lock.unlock()
        persist(snapshot)
    }

    func all(for sourceKey: String) -> [String: String] {
        lock.lock()
        defer { lock.unlock() }
        var values = storage[sourceKey] ?? [:]
        values.removeValue(forKey: Self.sourceVariableKey)
        return values
    }

    // MARK: - 发现页控件状态（infoMap）

    func exploreInfo(for sourceKey: String) -> [String: String] {
        lock.lock()
        defer { lock.unlock() }
        return exploreInfoStorage[sourceKey] ?? [:]
    }

    func setExploreInfo(_ values: [String: String], for sourceKey: String) {
        lock.lock()
        guard exploreInfoStorage[sourceKey] != values else {
            lock.unlock()
            return
        }
        if values.isEmpty {
            exploreInfoStorage[sourceKey] = nil
        } else {
            exploreInfoStorage[sourceKey] = values
        }
        let snapshot = exploreInfoStorage
        lock.unlock()
        persistExploreInfo(snapshot)
    }

    func setExploreInfoValue(_ value: String, key: String, for sourceKey: String) {
        guard !key.isEmpty else { return }
        lock.lock()
        var values = exploreInfoStorage[sourceKey] ?? [:]
        guard values[key] != value else {
            lock.unlock()
            return
        }
        values[key] = value
        exploreInfoStorage[sourceKey] = values
        let snapshot = exploreInfoStorage
        lock.unlock()
        persistExploreInfo(snapshot)
    }

    /// 网页上下文需要还原 `source.getVariable()` 的整段变量，因此保留内部键。
    func webContextVariables(for sourceKey: String) -> [String: String] {
        lock.lock()
        defer { lock.unlock() }
        return storage[sourceKey] ?? [:]
    }

    /// 规则变量读取：当前书籍有值优先；已被书籍作用域占用的键不回退到书源级，
    /// 只有从未按书籍写入过的全局变量（token / 动态域名等）才回退。
    func scopedVariable(_ key: String,
                        for sourceKey: String,
                        bookKey: String?) -> String? {
        guard !key.isEmpty else { return nil }
        guard let bookKey, !bookKey.isEmpty else {
            return variable(key, for: sourceKey)
        }
        let scope = Self.bookScope(sourceKey: sourceKey, bookKey: bookKey)
        lock.lock()
        defer { lock.unlock() }
        if let value = bookStorage[scope]?[key] { return value }
        if bookScopedKeys[sourceKey]?.contains(key) == true { return nil }
        return storage[sourceKey]?[key]
    }

    /// 规则变量写入：有书籍上下文时写书籍级，同时保留书源级副本兼容
    /// 既有依赖 `java.put` 共享 token 的书源；后续读取由 `bookScopedKeys` 阻止串书。
    @discardableResult
    func setScopedVariable(_ value: String,
                           key: String,
                           for sourceKey: String,
                           bookKey: String?) -> String {
        guard !key.isEmpty else { return value }
        guard let bookKey, !bookKey.isEmpty else {
            return setVariable(value, key: key, for: sourceKey)
        }
        let scope = Self.bookScope(sourceKey: sourceKey, bookKey: bookKey)
        lock.lock()
        storage[sourceKey, default: [:]][key] = value
        bookStorage[scope, default: [:]][key] = value
        bookScopedKeys[sourceKey, default: []].insert(key)
        let sourceSnapshot = storage
        let bookSnapshot = bookStorage
        lock.unlock()
        persist(sourceSnapshot)
        persistBook(bookSnapshot)
        if Self.isSensitive(key) {
            logger.debug("写入敏感书籍变量 \(key, privacy: .public)（值已隐藏）")
        }
        return value
    }

    func removeScopedVariable(_ key: String,
                              for sourceKey: String,
                              bookKey: String?) {
        guard !key.isEmpty else { return }
        guard let bookKey, !bookKey.isEmpty else {
            removeVariable(key, for: sourceKey)
            return
        }
        let scope = Self.bookScope(sourceKey: sourceKey, bookKey: bookKey)
        lock.lock()
        storage[sourceKey]?.removeValue(forKey: key)
        if storage[sourceKey]?.isEmpty == true { storage[sourceKey] = nil }
        bookStorage[scope]?.removeValue(forKey: key)
        if bookStorage[scope]?.isEmpty == true { bookStorage[scope] = nil }
        refreshBookScopedKeyLocked(key, sourceKey: sourceKey)
        let sourceSnapshot = storage
        let bookSnapshot = bookStorage
        lock.unlock()
        persist(sourceSnapshot)
        persistBook(bookSnapshot)
    }

    // MARK: - 书籍级变量（book.getVariable / putVariable）

    func bookVariable(_ key: String, for sourceKey: String, bookKey: String) -> String? {
        guard !key.isEmpty, !bookKey.isEmpty else { return nil }
        lock.lock()
        defer { lock.unlock() }
        return bookStorage[Self.bookScope(sourceKey: sourceKey, bookKey: bookKey)]?[key]
    }

    @discardableResult
    func setBookVariable(_ value: String,
                         key: String,
                         for sourceKey: String,
                         bookKey: String) -> String {
        guard !key.isEmpty, !bookKey.isEmpty else { return value }
        let scope = Self.bookScope(sourceKey: sourceKey, bookKey: bookKey)
        lock.lock()
        bookStorage[scope, default: [:]][key] = value
        bookScopedKeys[sourceKey, default: []].insert(key)
        let snapshot = bookStorage
        lock.unlock()
        persistBook(snapshot)
        return value
    }

    func removeBookVariable(_ key: String, for sourceKey: String, bookKey: String) {
        guard !key.isEmpty, !bookKey.isEmpty else { return }
        let scope = Self.bookScope(sourceKey: sourceKey, bookKey: bookKey)
        lock.lock()
        bookStorage[scope]?.removeValue(forKey: key)
        if bookStorage[scope]?.isEmpty == true { bookStorage[scope] = nil }
        refreshBookScopedKeyLocked(key, sourceKey: sourceKey)
        let snapshot = bookStorage
        lock.unlock()
        persistBook(snapshot)
    }

    private func refreshBookScopedKeyLocked(_ key: String, sourceKey: String) {
        let prefix = sourceKey + Self.bookScopeSeparator
        let stillBookScoped = bookStorage.contains { scope, values in
            scope.hasPrefix(prefix) && values[key] != nil
        }
        if stillBookScoped {
            bookScopedKeys[sourceKey, default: []].insert(key)
        } else {
            bookScopedKeys[sourceKey]?.remove(key)
            if bookScopedKeys[sourceKey]?.isEmpty == true {
                bookScopedKeys[sourceKey] = nil
            }
        }
    }

    func allBookVariables(for sourceKey: String, bookKey: String) -> [String: String] {
        guard !bookKey.isEmpty else { return [:] }
        lock.lock()
        defer { lock.unlock() }
        return bookStorage[Self.bookScope(sourceKey: sourceKey, bookKey: bookKey)] ?? [:]
    }

    /// 删除书源时清理它的变量空间。
    func clear(for sourceKey: String) {
        lock.lock()
        storage[sourceKey] = nil
        exploreInfoStorage[sourceKey] = nil
        let prefix = sourceKey + Self.bookScopeSeparator
        for key in Array(bookStorage.keys) where key.hasPrefix(prefix) {
            bookStorage[key] = nil
        }
        bookScopedKeys[sourceKey] = nil
        let snapshot = storage
        let exploreSnapshot = exploreInfoStorage
        let bookSnapshot = bookStorage
        lock.unlock()
        persist(snapshot)
        persistExploreInfo(exploreSnapshot)
        persistBook(bookSnapshot)
    }

    /// 书源地址被编辑后，把变量空间迁到新地址。
    ///
    /// 不迁的话，登录 token 与动态域名会留在旧作用域里，改完地址就像掉登录；
    /// 新地址已有变量时以新地址为准（正常情况下不会出现，地址在编辑时已做唯一校验）。
    /// 把某个书源作用域下的变量整体迁到新作用域。
    ///
    /// `transformValue` 用于更换域名时同步替换变量值与书籍作用域键里的旧域名；
    /// 默认原样迁移。新作用域已有同名键时保留新值，缺失的键由旧值补齐。
    func migrateScope(from oldKey: String,
                      to newKey: String,
                      transformValue: ((String) -> String)? = nil) {
        guard !oldKey.isEmpty, !newKey.isEmpty, oldKey != newKey else { return }
        lock.lock()
        func migrated(_ values: [String: String]) -> [String: String] {
            guard let transformValue else { return values }
            return values.mapValues(transformValue)
        }
        if let values = storage[oldKey], !values.isEmpty {
            var merged = storage[newKey] ?? [:]
            for (key, value) in migrated(values) where merged[key] == nil {
                merged[key] = value
            }
            storage[newKey] = merged.isEmpty ? nil : merged
        }
        storage[oldKey] = nil
        if let values = exploreInfoStorage[oldKey], !values.isEmpty {
            var merged = exploreInfoStorage[newKey] ?? [:]
            for (key, value) in migrated(values) where merged[key] == nil {
                merged[key] = value
            }
            exploreInfoStorage[newKey] = merged.isEmpty ? nil : merged
        }
        exploreInfoStorage[oldKey] = nil
        let oldPrefix = oldKey + Self.bookScopeSeparator
        for key in Array(bookStorage.keys) where key.hasPrefix(oldPrefix) {
            let suffix = String(key.dropFirst(oldPrefix.count))
            let migratedSuffix = transformValue?(suffix) ?? suffix
            let newKeyValue = newKey + Self.bookScopeSeparator + migratedSuffix
            if let values = bookStorage[key], !values.isEmpty {
                var merged = bookStorage[newKeyValue] ?? [:]
                for (field, value) in migrated(values) where merged[field] == nil {
                    merged[field] = value
                }
                bookStorage[newKeyValue] = merged.isEmpty ? nil : merged
            }
            bookStorage[key] = nil
        }
        if let oldKeys = bookScopedKeys[oldKey] {
            bookScopedKeys[newKey, default: []].formUnion(oldKeys)
        }
        bookScopedKeys[oldKey] = nil
        let snapshot = storage
        let exploreSnapshot = exploreInfoStorage
        let bookSnapshot = bookStorage
        lock.unlock()
        persist(snapshot)
        persistExploreInfo(exploreSnapshot)
        persistBook(bookSnapshot)
    }

    func allSourceKeys() -> [String] {
        lock.lock()
        defer { lock.unlock() }
        return Array(storage.keys)
    }

    // MARK: - 磁盘

    private func load() {
        if let data = try? Data(contentsOf: fileURL),
           let decoded = try? JSONDecoder().decode([String: [String: String]].self, from: data) {
            storage = decoded
        }
        if let exploreData = try? Data(contentsOf: exploreInfoFileURL),
           let decodedExplore = try? JSONDecoder().decode(
               [String: [String: String]].self, from: exploreData
           ) {
            exploreInfoStorage = decodedExplore
        }
        if let bookData = try? Data(contentsOf: bookFileURL),
           let decodedBooks = try? JSONDecoder().decode([String: [String: String]].self, from: bookData) {
            bookStorage = decodedBooks
        }
        bookScopedKeys.removeAll()
        for (scope, values) in bookStorage {
            guard let separator = scope.range(of: Self.bookScopeSeparator, options: .backwards) else {
                continue
            }
            let sourceKey = String(scope[..<separator.lowerBound])
            bookScopedKeys[sourceKey, default: []].formUnion(values.keys)
        }
    }

    private func persist(_ snapshot: [String: [String: String]]) {
        let url = fileURL
        queue.async {
            guard let data = try? JSONEncoder().encode(snapshot) else { return }
            try? data.write(to: url, options: .atomic)
        }
    }

    private func persistExploreInfo(_ snapshot: [String: [String: String]]) {
        let url = exploreInfoFileURL
        queue.async {
            guard let data = try? JSONEncoder().encode(snapshot) else { return }
            try? data.write(to: url, options: .atomic)
        }
    }

    private func persistBook(_ snapshot: [String: [String: String]]) {
        let url = bookFileURL
        queue.async {
            guard let data = try? JSONEncoder().encode(snapshot) else { return }
            try? data.write(to: url, options: .atomic)
        }
    }

    /// 等待异步落盘完成（测试与退出前使用）。
    func flush() {
        queue.sync {}
    }

    /// Cookie / Token / 密码这类键不允许以明文出现在日志里。
    static func isSensitive(_ key: String) -> Bool {
        let lowered = key.lowercased()
        let markers = ["token", "cookie", "passwd", "password", "secret", "ticket", "session", "auth", "key"]
        return markers.contains { lowered.contains($0) }
    }
}
