import Foundation
import CryptoKit

/// 远程章节正文的取数接口。
///
/// 抽成协议后，离线测试可以注入假实现，验证缓存键、并发合并、失败不落盘等行为，
/// 不需要联网，也不需要真实书源。
protocol RemoteChapterProviding {
    func tableOfContents(link: RemoteBookLink) async throws -> RemoteBookDetail
    func chapterText(_ chapter: RemoteChapter, link: RemoteBookLink) async throws -> String
}

/// 远程章节缓存的磁盘位置。
///
/// 单独抽出来是因为删书（同步）也要清缓存，而 `RemoteChapterCache` 是 actor，
/// 不能在同步路径里 await。
enum RemoteChapterCacheDisk {
    static var root: URL {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        let url = caches.appendingPathComponent("RemoteChapters", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    static func remove(link: RemoteBookLink) {
        let folder = root.appendingPathComponent(RemoteChapterCache.bookFolder(link: link),
                                                 isDirectory: true)
        try? FileManager.default.removeItem(at: folder)
    }

    /// 只清理本书中「已不在新目录里」的章节缓存。
    ///
    /// 目录刷新后，改名/换址的章节会得到新的缓存键，旧文件再也没人引用；这里按新目录的
    /// id 集合反推出应保留的文件名，其余 `.txt` 才删。作用范围限定在本书的 folder，
    /// 不会碰到其他书、也不会碰到同书不同书源。
    /// - Returns: 实际删除的文件数。
    @discardableResult
    static func prune(link: RemoteBookLink, keeping chapterIDs: Set<String>, root: URL? = nil) -> Int {
        let folder = (root ?? self.root).appendingPathComponent(RemoteChapterCache.bookFolder(link: link),
                                                                isDirectory: true)
        guard let files = try? FileManager.default.contentsOfDirectory(at: folder,
                                                                      includingPropertiesForKeys: nil) else {
            return 0
        }
        let keep = Set(chapterIDs.map { RemoteChapterCache.fileName(chapterID: $0, link: link) })
        var removed = 0
        for file in files where file.pathExtension == "txt" {
            guard !keep.contains(file.lastPathComponent) else { continue }
            if (try? FileManager.default.removeItem(at: file)) != nil { removed += 1 }
        }
        return removed
    }
}

/// 正在阅读的章节缓存路径登记表。
///
/// 自动清理只保护「当前阅读的那一章」：阅读器切章时更新，关闭阅读器时注销。
/// 用路径而不是缓存键，直接与 `CacheScanner` 的保护参数对齐；读取方都是同步路径，
/// 因此用锁保护的小字典，避免为了一个集合把缓存清理变成异步流程。
final class RemoteChapterReadProtection: @unchecked Sendable {
    static let shared = RemoteChapterReadProtection()

    private let lock = NSLock()
    private var pathsByOwner: [UUID: String] = [:]

    func set(path: String, owner: UUID) {
        let normalized = URL(fileURLWithPath: path).standardizedFileURL.path
        lock.lock()
        pathsByOwner[owner] = normalized
        lock.unlock()
    }

    func clear(owner: UUID) {
        lock.lock()
        pathsByOwner.removeValue(forKey: owner)
        lock.unlock()
    }

    func protectedPaths() -> Set<String> {
        lock.lock()
        defer { lock.unlock() }
        return Set(pathsByOwner.values)
    }
}

/// 远程章节正文缓存。
///
/// - 键：书源 URL + 书籍 URL + 章节稳定 ID，三者缺一都可能让不同书源/同名书互相覆盖；
/// - 内存 + 磁盘两级，磁盘 7 天过期；
/// - 同一章的并发请求合并成一次；
/// - 空正文与失败结果一律不落盘，避免把临时故障固化成「永久空白章节」。
actor RemoteChapterCache {
    private struct Entry {
        let text: String
        let date: Date
    }

    private let provider: RemoteChapterProviding
    private let directory: URL
    private let ttl: TimeInterval
    private var memory: [String: Entry] = [:]
    private struct InflightRequest {
        let id: UUID
        let task: Task<String, Error>
        var waiters: Set<UUID>
    }
    private var inflight: [String: InflightRequest] = [:]
    private let memoryLimit = 40

    init(provider: RemoteChapterProviding,
         directory: URL? = nil,
         ttl: TimeInterval = 7 * 24 * 3600) {
        self.provider = provider
        self.ttl = ttl
        self.directory = directory ?? RemoteChapterCacheDisk.root
        try? FileManager.default.createDirectory(at: self.directory, withIntermediateDirectories: true)
    }

    // MARK: - 目录

    func tableOfContents(link: RemoteBookLink) async throws -> RemoteBookDetail {
        try await provider.tableOfContents(link: link)
    }

    // MARK: - 正文

    func text(for chapter: RemoteChapter, link: RemoteBookLink) async throws -> String {
        let key = Self.cacheKey(chapter: chapter, link: link)
        // 正在刷新当前章时，所有读取都等待这次新请求，不能先返回内存里的旧正文。
        if inflight[key] != nil {
            return try await fetchAndStore(chapter: chapter, link: link, key: key)
        }
        // 旧缓存可能存着「限流 / 需登录」提示文案（修复前这类响应会被当成正文落盘）。
        // 命中这类内容时视为未缓存，丢掉并重新请求，避免用户一直被旧提示挡住。
        if let cached = memory[key], Date().timeIntervalSince(cached.date) < ttl,
           !Self.isNonChapterBody(cached.text) {
            return cached.text
        }
        let file = Self.fileURL(key: key, link: link, root: directory)
        if let disk = Self.readCache(file, ttl: ttl), !Self.isNonChapterBody(disk) {
            store(disk, for: key)
            return disk
        }
        // 命中的是提示文案：删除该条缓存，走下面的真实请求。
        if Self.isNonChapterBody(memory[key]?.text ?? "") || Self.isNonChapterBody(Self.readCache(file, ttl: ttl) ?? "") {
            memory[key] = nil
            try? FileManager.default.removeItem(at: file)
        }
        return try await fetchAndStore(chapter: chapter, link: link, key: key)
    }

    /// 绕过当前章的内存与磁盘缓存，强制向书源重新请求正文。
    ///
    /// - 已有同章请求在途时直接等待它，连续点击不会重复发起请求；
    /// - 新正文成功返回后才覆盖旧缓存，请求失败时旧缓存仍然可用；
    /// - 只作用于 `sourceURL + bookURL + chapterID` 这一条键，不影响其他章节或书籍。
    func refreshText(for chapter: RemoteChapter, link: RemoteBookLink) async throws -> String {
        let key = Self.cacheKey(chapter: chapter, link: link)
        return try await fetchAndStore(chapter: chapter, link: link, key: key)
    }

    private func fetchAndStore(chapter: RemoteChapter,
                               link: RemoteBookLink,
                               key: String) async throws -> String {
        let waiter = UUID()
        let request: InflightRequest
        if var running = inflight[key] {
            running.waiters.insert(waiter)
            inflight[key] = running
            request = running
        } else {
            let requestID = waiter
            let task = Task<String, Error> { [provider] in
                let raw = try await provider.chapterText(chapter, link: link)
                let text = RemoteChapterMapper.normalize(raw)
                guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    throw RemoteReadError.emptyChapter
                }
                // 书源接口可能以 HTTP 200 返回「服务器未返回正文 / 验签失败」等提示；
                // 新结果同样要过质量闸门，不能只靠旧缓存清理。
                try BookSourceService.throwIfNotChapterBody(text, json: nil)
                return text
            }
            request = InflightRequest(id: requestID,
                                      task: task,
                                      waiters: [waiter])
            inflight[key] = request
        }

        let ownsRequest = request.id == waiter
        do {
            let text = try await waitFor(request, key: key, waiter: waiter)
            if ownsRequest, inflight[key]?.id == request.id {
                inflight[key] = nil
                // 只在成功且非空时写缓存；失败/空正文不落盘。
                store(text, for: key)
                let file = Self.fileURL(key: key, link: link, root: directory)
                Self.writeCache(text, to: file)
            }
            return text
        } catch {
            if ownsRequest, inflight[key]?.id == request.id {
                inflight[key] = nil
            }
            throw error
        }
    }

    private func waitFor(_ request: InflightRequest,
                         key: String,
                         waiter: UUID) async throws -> String {
        do {
            let text = try await withTaskCancellationHandler {
                try await request.task.value
            } onCancel: {
                Task {
                    await self.cancelWaiter(key: key,
                                            requestID: request.id,
                                            waiter: waiter)
                }
            }
            removeWaiter(key: key, requestID: request.id, waiter: waiter)
            if Task.isCancelled { throw CancellationError() }
            return text
        } catch {
            removeWaiter(key: key, requestID: request.id, waiter: waiter)
            throw error
        }
    }

    private func cancelWaiter(key: String, requestID: UUID, waiter: UUID) {
        guard var request = inflight[key], request.id == requestID else { return }
        request.waiters.remove(waiter)
        guard request.waiters.isEmpty else {
            inflight[key] = request
            return
        }
        inflight[key] = nil
        request.task.cancel()
    }

    private func removeWaiter(key: String, requestID: UUID, waiter: UUID) {
        guard var request = inflight[key], request.id == requestID else { return }
        request.waiters.remove(waiter)
        inflight[key] = request
    }

    /// 删除某章缓存，强制下一次读取重新请求书源。
    func invalidateText(for chapter: RemoteChapter, link: RemoteBookLink) {
        let key = Self.cacheKey(chapter: chapter, link: link)
        memory[key] = nil
        let file = Self.fileURL(key: key, link: link, root: directory)
        try? FileManager.default.removeItem(at: file)
    }

    /// 删除某本书的全部章节缓存（书架删书时调用）。
    func removeCache(link: RemoteBookLink) {
        let folder = directory.appendingPathComponent(Self.bookFolder(link: link), isDirectory: true)
        try? FileManager.default.removeItem(at: folder)
        let prefix = "\(link.sourceURL)|\(link.bookURL)|"
        memory = memory.filter { !$0.key.hasPrefix(prefix) }
    }

    /// 目录刷新后只清理本书中已失效的章节缓存（旧文件保留会给下一次刷新留下脏数据）。
    ///
    /// 与 `removeCache` 的区别：这里只删「不在新目录里」的章节，URL 与请求参数都没变的章节
    /// 缓存继续复用，不会因为刷新一次就把整本书的正文重新下载一遍。
    /// - Returns: 内存中移除的条目数（磁盘删除数见返回值 `diskRemoved`）。
    @discardableResult
    func prune(link: RemoteBookLink, keeping chapterIDs: Set<String>) -> (memory: Int, diskRemoved: Int) {
        let prefix = "\(link.sourceURL)|\(link.bookURL)|"
        var removed = 0
        for key in memory.keys where key.hasPrefix(prefix) {
            let chapterID = String(key.dropFirst(prefix.count))
            if !chapterIDs.contains(chapterID) {
                memory.removeValue(forKey: key)
                removed += 1
            }
        }
        let disk = RemoteChapterCacheDisk.prune(link: link, keeping: chapterIDs, root: directory)
        return (removed, disk)
    }

    /// 只查缓存不发网络：内存命中或磁盘文件在 TTL 内都算有缓存。
    /// 预缓存用它在发起请求前跳过已缓存章节。
    func hasCachedText(for chapter: RemoteChapter, link: RemoteBookLink) -> Bool {
        let key = Self.cacheKey(chapter: chapter, link: link)
        if let entry = memory[key], Date().timeIntervalSince(entry.date) < ttl,
           !Self.isNonChapterBody(entry.text) {
            return true
        }
        let file = Self.fileURL(key: key, link: link, root: directory)
        guard let disk = Self.readCache(file, ttl: ttl) else { return false }
        return !Self.isNonChapterBody(disk)
    }

    /// 批量查询章节缓存状态（目录灰显用）。
    ///
    /// 内存命中直接判定；磁盘路径只读文件属性（修改时间 + 非空），
    /// 不做全文读取，几百章目录也不会卡。
    func cachedStates(chapters: [RemoteChapter], link: RemoteBookLink, indexes: [Int]) -> [Int: Bool] {
        var result: [Int: Bool] = [:]
        let folder = Self.bookFolder(link: link)
        for index in indexes {
            guard chapters.indices.contains(index) else { continue }
            let key = Self.cacheKey(chapter: chapters[index], link: link)
            if let entry = memory[key], Date().timeIntervalSince(entry.date) < ttl {
                result[index] = true
                continue
            }
            let file = directory
                .appendingPathComponent(folder, isDirectory: true)
                .appendingPathComponent(Self.fileName(chapterID: chapters[index].id, link: link))
            if let attributes = try? FileManager.default.attributesOfItem(atPath: file.path),
               let modified = attributes[.modificationDate] as? Date,
               Date().timeIntervalSince(modified) < ttl,
               let size = attributes[.size] as? Int, size > 0 {
                result[index] = true
            } else {
                result[index] = false
            }
        }
        return result
    }

    /// 清空全部章节缓存（缓存管理页调用）：磁盘整目录删除 + 内存清空。
    /// 写缓存的 `writeCache` 会按需重建目录，清理后阅读器重新下载即可。
    func clearAll() {
        memory.removeAll()
        try? FileManager.default.removeItem(at: directory)
    }

    /// 供测试观察内存命中情况。
    func cachedText(for chapter: RemoteChapter, link: RemoteBookLink) -> String? {
        memory[Self.cacheKey(chapter: chapter, link: link)]?.text
    }

    // MARK: - 键与磁盘

    static func cacheKey(chapter: RemoteChapter, link: RemoteBookLink) -> String {
        cacheKey(chapterID: chapter.id, link: link)
    }

    static func cacheKey(chapterID: String, link: RemoteBookLink) -> String {
        "\(link.sourceURL)|\(link.bookURL)|\(chapterID)"
    }

    static func bookFolder(link: RemoteBookLink) -> String {
        digest("\(link.sourceURL)|\(link.bookURL)")
    }

    static func fileURL(key: String, link: RemoteBookLink, root: URL) -> URL {
        root.appendingPathComponent(bookFolder(link: link), isDirectory: true)
            .appendingPathComponent(digest(key) + ".txt")
    }

    /// 某章在磁盘上的完整路径（阅读中保护用）。
    static func diskFilePath(chapter: RemoteChapter, link: RemoteBookLink,
                             root: URL = RemoteChapterCacheDisk.root) -> String {
        fileURL(key: cacheKey(chapter: chapter, link: link), link: link, root: root).path
    }

    /// 某章在这本书的缓存目录里的文件名。
    static func fileName(chapterID: String, link: RemoteBookLink) -> String {
        digest(cacheKey(chapterID: chapterID, link: link)) + ".txt"
    }

    /// 判断一段缓存内容是否是「非正文提示」（限流 / 需登录 / 待补章）。
    ///
    /// 这类文案在修复前会被当成正文写进缓存。读取时识别出来并当作未命中，
    /// 让用户能重新拿到真实正文，而不必手动清缓存。
    static func isNonChapterBody(_ text: String) -> Bool {
        do {
            try BookSourceService.throwIfNotChapterBody(text, json: nil)
            return false
        } catch {
            return true
        }
    }

    private static func digest(_ text: String) -> String {
        let hash = SHA256.hash(data: Data(text.utf8))
        return hash.map { String(format: "%02x", $0) }.joined()
    }

    private func store(_ text: String, for key: String) {
        if memory.count >= memoryLimit {
            // 简单淘汰：清掉最早写入的一批，避免无限增长。
            let overflow = memory.count - memoryLimit + 1
            for old in memory.sorted(by: { $0.value.date < $1.value.date }).prefix(overflow) {
                memory.removeValue(forKey: old.key)
            }
        }
        memory[key] = Entry(text: text, date: Date())
    }

    private static func readCache(_ url: URL, ttl: TimeInterval) -> String? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let modified = attributes[.modificationDate] as? Date,
              Date().timeIntervalSince(modified) < ttl,
              let text = try? String(contentsOf: url, encoding: .utf8),
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            try? FileManager.default.removeItem(at: url)
            return nil
        }
        // 命中即刷新「最后访问时间」，让 7 天 TTL 按最后阅读时间计算。
        try? FileManager.default.setAttributes(
            [.modificationDate: Date()], ofItemAtPath: url.path)
        return text
    }

    private static func writeCache(_ text: String, to url: URL) {
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                 withIntermediateDirectories: true)
        try? text.write(to: url, atomically: true, encoding: .utf8)
    }
}
