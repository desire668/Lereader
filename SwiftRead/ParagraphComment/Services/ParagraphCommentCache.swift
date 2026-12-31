import Foundation

actor ParagraphCommentCache {
    static let shared = ParagraphCommentCache()

    private struct MemoryEntry {
        var snapshot: ParagraphCommentSnapshot
        var accessedAt: Date
    }

    private let root: URL
    private let configuration: ParagraphCommentConfiguration
    private let now: @Sendable () -> Date
    private var memory: [String: MemoryEntry] = [:]

    init(root: URL? = nil,
         configuration: ParagraphCommentConfiguration = .standard,
         now: @escaping @Sendable () -> Date = { Date() }) {
        if let root {
            self.root = root
        } else {
            let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            self.root = caches.appendingPathComponent("ParagraphComments", isDirectory: true)
        }
        self.configuration = configuration
        self.now = now
    }

    func load(bookID: UUID,
              reference: QidianChapterReference) -> (snapshot: ParagraphCommentSnapshot, isExpired: Bool)? {
        let key = cacheKey(bookID: bookID, reference: reference)
        let current = now()
        if var entry = memory[key] {
            let expired = isExpired(lastAccess: entry.accessedAt, now: current)
            entry.accessedAt = current
            memory[key] = entry
            touchFile(bookID: bookID, reference: reference)
            return (entry.snapshot, expired)
        }

        let url = fileURL(bookID: bookID, reference: reference)
        guard let data = try? Data(contentsOf: url),
              let snapshot = try? JSONDecoder().decode(ParagraphCommentSnapshot.self, from: data) else {
            return nil
        }
        let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey])
            .contentModificationDate) ?? current
        let expired = isExpired(lastAccess: modified, now: current)
        memory[key] = MemoryEntry(snapshot: snapshot, accessedAt: current)
        touchFile(bookID: bookID, reference: reference)
        trimMemory()
        return (snapshot, expired)
    }

    func save(_ snapshot: ParagraphCommentSnapshot,
              bookID: UUID,
              reference: QidianChapterReference) {
        let key = cacheKey(bookID: bookID, reference: reference)
        memory[key] = MemoryEntry(snapshot: snapshot, accessedAt: now())
        trimMemory()

        let url = fileURL(bookID: bookID, reference: reference)
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
            let data = try JSONEncoder().encode(snapshot)
            try data.write(to: url, options: .atomic)
            try? FileManager.default.setAttributes([.modificationDate: now()],
                                                   ofItemAtPath: url.path)
        } catch {
            // 缓存失败不影响阅读；下次会重新请求。
        }
    }

    func updatePage(_ page: ParagraphCommentPage,
                    bookID: UUID,
                    reference: QidianChapterReference,
                    segmentID: Int,
                    pageNumber: Int) {
        guard var loaded = load(bookID: bookID, reference: reference)?.snapshot else { return }
        loaded.setPage(page, segmentID: segmentID, pageNumber: pageNumber)
        save(loaded, bookID: bookID, reference: reference)
    }

    func removeAllMemory() {
        memory.removeAll()
    }

    func fileURL(bookID: UUID, reference: QidianChapterReference) -> URL {
        let folder = root.appendingPathComponent(bookID.uuidString, isDirectory: true)
        switch reference.provider {
        case .qidian:
            return folder.appendingPathComponent("\(reference.bookID)_\(reference.chapterID).json")
        case .fanqie:
            return folder.appendingPathComponent("fanqie_\(reference.bookID)_\(reference.chapterID).json")
        }
    }

    private func cacheKey(bookID: UUID, reference: QidianChapterReference) -> String {
        "\(bookID.uuidString)|\(reference.key)"
    }

    private func isExpired(lastAccess: Date, now: Date) -> Bool {
        guard configuration.cacheTTL > 0 else { return false }
        return now.timeIntervalSince(lastAccess) >= configuration.cacheTTL
    }

    private func touchFile(bookID: UUID, reference: QidianChapterReference) {
        let url = fileURL(bookID: bookID, reference: reference)
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        try? FileManager.default.setAttributes([.modificationDate: now()],
                                               ofItemAtPath: url.path)
    }

    private func trimMemory() {
        let limit = max(1, configuration.maximumMemorySnapshots)
        guard memory.count > limit else { return }
        let sorted = memory.sorted { $0.value.accessedAt < $1.value.accessedAt }
        for item in sorted.prefix(memory.count - limit) {
            memory.removeValue(forKey: item.key)
        }
    }
}
