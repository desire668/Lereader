import Foundation

actor QidianBookMappingCache {
    static let shared = QidianBookMappingCache()

    private struct Entry<Value: Codable> {
        var value: Value
        var accessedAt: Date
    }

    private let root: URL
    private let ttl: TimeInterval
    private let now: @Sendable () -> Date
    private var candidates: [String: Entry<QidianBookCandidate>] = [:]
    private var catalogs: [String: Entry<QidianBookCatalog>] = [:]

    init(root: URL? = nil,
         ttl: TimeInterval = 7 * 24 * 60 * 60,
         now: @escaping @Sendable () -> Date = { Date() }) {
        if let root {
            self.root = root
        } else {
            let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            self.root = caches.appendingPathComponent("ParagraphComments", isDirectory: true)
                .appendingPathComponent("Mapping", isDirectory: true)
        }
        self.ttl = ttl
        self.now = now
    }

    func loadCandidate(queryKey: String) -> QidianBookCandidate? {
        if var entry = candidates[queryKey] {
            if isExpired(entry.accessedAt) {
                candidates.removeValue(forKey: queryKey)
                return nil
            }
            entry.accessedAt = now()
            candidates[queryKey] = entry
            return entry.value
        }
        let url = candidateURL(queryKey: queryKey)
        guard let loaded = read(QidianBookCandidate.self, from: url) else { return nil }
        candidates[queryKey] = Entry(value: loaded, accessedAt: now())
        return loaded
    }

    func saveCandidate(_ candidate: QidianBookCandidate, queryKey: String) {
        candidates[queryKey] = Entry(value: candidate, accessedAt: now())
        write(candidate, to: candidateURL(queryKey: queryKey))
    }

    func loadCatalog(bookID: String, namespace: String = "qidian") -> QidianBookCatalog? {
        let key = "\(namespace)|\(bookID)"
        if var entry = catalogs[key] {
            if isExpired(entry.accessedAt) {
                catalogs.removeValue(forKey: key)
                return nil
            }
            entry.accessedAt = now()
            catalogs[key] = entry
            return entry.value
        }
        let url = catalogURL(bookID: bookID, namespace: namespace)
        guard let loaded = read(QidianBookCatalog.self, from: url) else { return nil }
        catalogs[key] = Entry(value: loaded, accessedAt: now())
        return loaded
    }

    func saveCatalog(_ catalog: QidianBookCatalog, namespace: String = "qidian") {
        catalogs["\(namespace)|\(catalog.bookID)"] = Entry(value: catalog, accessedAt: now())
        write(catalog, to: catalogURL(bookID: catalog.bookID, namespace: namespace))
    }

    func removeAllMemory() {
        candidates.removeAll()
        catalogs.removeAll()
    }

    private func candidateURL(queryKey: String) -> URL {
        root.appendingPathComponent("book-\(stableHash(queryKey)).json")
    }

    private func catalogURL(bookID: String, namespace: String) -> URL {
        let prefix = namespace == "qidian" ? "catalog" : "\(namespace)-catalog"
        return root.appendingPathComponent("\(prefix)-\(bookID).json")
    }

    private func isExpired(_ accessedAt: Date) -> Bool {
        ttl > 0 && now().timeIntervalSince(accessedAt) >= ttl
    }

    private func read<Value: Decodable>(_ type: Value.Type, from url: URL) -> Value? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey])
            .contentModificationDate) ?? now()
        guard !isExpired(modified) else { return nil }
        touch(url)
        return try? JSONDecoder().decode(type, from: data)
    }

    private func write<Value: Encodable>(_ value: Value, to url: URL) {
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
            let data = try JSONEncoder().encode(value)
            try data.write(to: url, options: .atomic)
            touch(url)
        } catch {
            // 映射缓存失败时下次重新解析，不影响阅读。
        }
    }

    private func touch(_ url: URL) {
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        try? FileManager.default.setAttributes([.modificationDate: now()],
                                               ofItemAtPath: url.path)
    }

    private func stableHash(_ value: String) -> String {
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in value.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x100000001b3
        }
        return String(hash, radix: 16)
    }
}
