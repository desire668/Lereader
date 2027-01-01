import Foundation
import CryptoKit

/// 漫画缓存目录布局。
///
/// 图片与章节清单共用 `Caches/ComicPages/<书籍哈希>/`：
/// 这样清理「漫画图片缓存」时两者一起清掉，删书也能整目录删除，
/// 不需要再新增一个用户在缓存页里看不到的目录。
enum ComicCacheLayout {
    static func root() -> URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("ComicPages", isDirectory: true)
    }

    static func digest(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8))
            .map { String(format: "%02x", $0) }
            .joined()
    }

    static func bookFolder(root: URL, chapterKey: String) -> URL {
        let parts = chapterKey.components(separatedBy: "|")
        let bookKey = parts.prefix(2).joined(separator: "|")
        return root.appendingPathComponent(digest(bookKey), isDirectory: true)
    }

    static func chapterManifestURL(root: URL, chapterKey: String) -> URL {
        bookFolder(root: root, chapterKey: chapterKey)
            .appendingPathComponent("chapters", isDirectory: true)
            .appendingPathComponent(digest(chapterKey) + ".json")
    }
}

/// 漫画章节图片列表缓存（内存 + 磁盘）。
///
/// 小说正文有 `RemoteChapterCache`，漫画此前只有图片缓存，没有章节清单缓存，
/// 导致每次打开都要先请求一次章节页才能知道图片地址，于是即使图片全在磁盘上，
/// 也会先显示「正在加载本章图片…」。这里把 `ComicChapterContent` 按
/// 「书源 + 漫画 + 章节」持久化，命中时同步返回，阅读器可以直接进入图片视图。
final class ComicChapterCache: @unchecked Sendable {
    static let shared = ComicChapterCache()

    private struct MemoryEntry {
        let content: ComicChapterContent
        var lastAccess: Date
    }

    private let root: URL
    private let ttl: TimeInterval
    private let lock = NSLock()
    private var memory: [String: MemoryEntry] = [:]
    private let memoryLimit = 60

    init(root: URL? = nil, ttl: TimeInterval? = nil) {
        self.root = root ?? ComicCacheLayout.root()
        self.ttl = ttl
            ?? CachePolicyDefaults.policy(for: .comicPages).timeToLive
            ?? 7 * 24 * 3600
    }

    static func key(sourceURL: String, comicKey: String, chapterKey: String) -> String {
        "\(sourceURL)|\(comicKey)|\(chapterKey)"
    }

    /// 同步读缓存：先内存、后磁盘。磁盘清单很小，命中时同步解码可避免首帧闪加载页。
    func cachedContent(forKey key: String, now: Date = Date()) -> ComicChapterContent? {
        lock.lock()
        if let entry = memory[key] {
            if now.timeIntervalSince(entry.lastAccess) < ttl,
               Self.isCurrentFormat(entry.content) {
                memory[key] = MemoryEntry(content: entry.content, lastAccess: now)
                lock.unlock()
                return entry.content
            }
            memory.removeValue(forKey: key)
        }
        lock.unlock()

        let file = ComicCacheLayout.chapterManifestURL(root: root, chapterKey: key)
        guard FileManager.default.fileExists(atPath: file.path) else { return nil }
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: file.path),
              let modified = attributes[.modificationDate] as? Date,
              now.timeIntervalSince(modified) < ttl,
              let data = try? Data(contentsOf: file),
              let content = try? JSONDecoder().decode(ComicChapterContent.self, from: data),
              Self.isCurrentFormat(content),
              !content.isLocked,
              !content.imageURLs.isEmpty else {
            try? FileManager.default.removeItem(at: file)
            return nil
        }
        // 命中即刷新最后访问时间，与图片缓存共用「最后访问」语义。
        try? FileManager.default.setAttributes(
            [.modificationDate: now], ofItemAtPath: file.path)
        lock.lock()
        memory[key] = MemoryEntry(content: content, lastAccess: now)
        trimMemoryLocked()
        lock.unlock()
        return content
    }

    func store(_ content: ComicChapterContent, forKey key: String) {
        guard Self.isCurrentFormat(content),
              !content.isLocked, !content.imageURLs.isEmpty,
              let data = try? JSONEncoder().encode(content) else { return }
        let file = ComicCacheLayout.chapterManifestURL(root: root, chapterKey: key)
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(),
                                                 withIntermediateDirectories: true)
        try? data.write(to: file, options: .atomic)
        lock.lock()
        memory[key] = MemoryEntry(content: content, lastAccess: Date())
        trimMemoryLocked()
        lock.unlock()
    }

    func remove(forKey key: String) {
        lock.lock()
        memory.removeValue(forKey: key)
        lock.unlock()
        let file = ComicCacheLayout.chapterManifestURL(root: root, chapterKey: key)
        try? FileManager.default.removeItem(at: file)
    }

    func removeMemory(sourceURL: String, comicID: String) {
        let prefix = "\(sourceURL)|\(comicID)|"
        lock.lock()
        memory = memory.filter { !$0.key.hasPrefix(prefix) }
        lock.unlock()
    }

    func removeAllMemory() {
        lock.lock()
        memory.removeAll()
        lock.unlock()
    }

    private func trimMemoryLocked() {
        guard memory.count > memoryLimit else { return }
        let overflow = memory.count - memoryLimit
        for key in memory.sorted(by: { $0.value.lastAccess < $1.value.lastAccess }).prefix(overflow).map(\.key) {
            memory.removeValue(forKey: key)
        }
    }

    private static func isCurrentFormat(_ content: ComicChapterContent) -> Bool {
        content.schemaVersion == ComicChapterContent.currentSchemaVersion
    }
}
