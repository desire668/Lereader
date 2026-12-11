import Foundation
import UIKit
import CryptoKit

/// 漫画图片的内存缓存。
///
/// 单独抽成 `final class`（而非放在 actor 内部）是因为 UI 首帧要在主线程同步查缓存：
/// actor 的 `await` 会让首帧先渲染出占位图再替换，长章节滚动时表现为明显闪烁。
/// `NSCache` 本身线程安全，可以安全地在任意线程同步读取。
final class ComicImageMemoryCache: @unchecked Sendable {
    static let shared = ComicImageMemoryCache()

    private let cache = NSCache<NSString, UIImage>()
    /// 键索引：NSCache 不支持按前缀删除，自己记一份才能「只清某一章」。
    /// 用锁保护，读多写少；条目数受 `countLimit` 间接约束（清理时同步修剪）。
    private let lock = NSLock()
    private var keysByChapter: [String: Set<String>] = [:]

    private init() {
        // 按「张数」控制：长图单张解码后可达数十 MB，40 张已接近 200MB，
        // 对阅读场景足够（前后各预载几张），再多只会触发系统内存警告。
        cache.countLimit = 40
        cache.totalCostLimit = 120 * 1024 * 1024
    }

    func image(forKey key: String) -> UIImage? {
        cache.object(forKey: key as NSString)
    }

    func store(_ image: UIImage, forKey key: String) {
        let cost: Int
        if let cg = image.cgImage {
            cost = cg.bytesPerRow * cg.height
        } else {
            cost = 1
        }
        cache.setObject(image, forKey: key as NSString, cost: cost)
        // 键格式固定为 `chapterKey|url`（见 ComicImageLoader.memoryKey）。
        let chapterKey = Self.chapterKey(of: key)
        guard !chapterKey.isEmpty else { return }
        lock.lock()
        keysByChapter[chapterKey, default: []].insert(key)
        lock.unlock()
    }

    /// 只清某一章的图片（刷新本章用）。
    func removeChapter(chapterKey: String) {
        lock.lock()
        let keys = keysByChapter.removeValue(forKey: chapterKey) ?? []
        lock.unlock()
        for key in keys { cache.removeObject(forKey: key as NSString) }
    }

    func removeAll() {
        cache.removeAllObjects()
        lock.lock()
        keysByChapter.removeAll()
        lock.unlock()
    }

    /// `chapterKey` 形如 `sourceURL|comicID|chapterID`，用前两段 `|` 之外的最后一段切分。
    private static func chapterKey(of key: String) -> String {
        // chapterKey 自身含两个 `|`，图片键在其后再加一个 `|` 与 URL。
        let parts = key.components(separatedBy: "|")
        guard parts.count >= 4 else { return "" }
        return parts[0...2].joined(separator: "|")
    }
}

/// 漫画图片缓存与加载器。
///
/// 与封面加载器（`BookSourceImageLoader`）的分工：
/// - 封面：数量少、尺寸小、可长期驻留内存；
/// - 漫画页：单章几十到几百张、单张可达数 MB，**必须**控制内存占用。
///
/// 关键设计：
/// 1. 内存只保留「当前 + 相邻几张」的解码后图片，用 LRU 上限强约束；
/// 2. 磁盘缓存按「书源 + 漫画 + 章节 + 图片序号」分目录，删书能整目录清理；
/// 3. 同一张图并发请求合并成一次；翻页过快时旧请求可取消；
/// 4. 图片请求继承书源 UA / Referer / Cookie（反盗链必需）。
actor ComicImageLoader {
    static let shared = ComicImageLoader()

    /// 单张图片的加载结果。
    enum Outcome: Sendable {
        case image(UIImage)
        case failure(String)
        case cancelled
    }

    private let memory = ComicImageMemoryCache.shared
    private let directory: URL
    /// 同时进行的网络请求上限：太多会拖慢首图，太少则长章节加载不流畅。
    private let maxConcurrent = 4
    private var inflight: [String: Task<Outcome, Never>] = [:]
    private var activeCount = 0
    private var waiters: [CheckedContinuation<Void, Never>] = []

    /// 图片专用会话：**不读系统 Cookie 库**。
    ///
    /// 共享会话会把上一个书源（或网页登录）写进 `HTTPCookieStorage` 的 Cookie
    /// 自动带到任意同域图片请求上，不同书源之间就会互相污染；
    /// 这里用 ephemeral 会话 + 关闭 Cookie 存储，图片只带当前书源规则里的请求头。
    private let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.httpCookieAcceptPolicy = .never
        config.httpShouldSetCookies = false
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.urlCache = nil
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 60
        return URLSession(configuration: config)
    }()

    init(directory: URL? = nil) {
        let caches = FileManager.default.cachesDirectory
        self.directory = directory ?? caches.appendingPathComponent("ComicPages", isDirectory: true)
        try? FileManager.default.createDirectory(at: self.directory, withIntermediateDirectories: true)
    }

    // MARK: - 对外

    /// 同步读内存缓存（UI 首帧用，避免闪占位图）。
    nonisolated func cachedImage(for url: String, chapterKey: String) -> UIImage? {
        memory.image(forKey: Self.memoryKey(chapterKey: chapterKey, url: url))
    }

    /// 同步读磁盘缓存，并回填内存。
    ///
    /// 用途：新进程启动时内存缓存必然为空，但磁盘里往往已经有整章图片。
    /// 如果只走异步 `image(for:)`，UI 会先渲染占位图再替换，用户看到的就是
    /// 「每次打开都要重新加载」。这里同步读一次（单张几十~几百 KB），
    /// 让首帧直接拿到图。
    ///
    /// 不做预解码：漫画长图全尺寸解码后可达数十 MB，在主线程同步解码会直接
    /// 卡住首帧，而且内存上限只有 120MB。解码交给系统在首次上屏时完成。
    nonisolated func diskCachedImage(for url: String, chapterKey: String) -> UIImage? {
        let key = Self.memoryKey(chapterKey: chapterKey, url: url)
        if let cached = memory.image(forKey: key) { return cached }
        guard let data = try? Data(contentsOf: diskURL(chapterKey: chapterKey, url: url)),
              let image = UIImage(data: data) else { return nil }
        memory.store(image, forKey: key)
        return image
    }

    /// 加载一张漫画图。
    ///
    /// - Parameters:
    ///   - chapterKey: 章节级缓存键（书源 + 漫画 + 章节），用于磁盘分目录。
    ///   - referer: 章节页地址，作为图片请求的 Referer。
    func image(for url: String,
               chapterKey: String,
               sourceID: UUID?,
               referer: String?) async -> Outcome {
        guard !url.isEmpty else { return .failure("图片地址为空") }
        let key = Self.memoryKey(chapterKey: chapterKey, url: url)

        if let cached = memory.image(forKey: key) {
            Self.debugCount(.memoryHit)
            return .image(cached)
        }
        // 磁盘命中：直接回内存缓存，不发网络。
        if let disk = readDisk(chapterKey: chapterKey, url: url) {
            Self.debugCount(.diskHit)
            memory.store(disk, forKey: key)
            return .image(disk)
        }
        Self.debugCount(.network)
        if let running = inflight[key] {
            return await running.value
        }

        let task = Task<Outcome, Never> { [weak self] in
            guard let self else { return .cancelled }
            await self.acquireSlot()
            defer { Task { await self.releaseSlot() } }
            if Task.isCancelled { return .cancelled }
            return await self.download(url: url,
                                       chapterKey: chapterKey,
                                       key: key,
                                       sourceID: sourceID,
                                       referer: referer)
        }
        inflight[key] = task
        let outcome = await task.value
        inflight[key] = nil
        return outcome
    }

    /// 取消某章所有在途请求（切章 / 退出阅读器时调用）。
    func cancelAll(chapterKey: String? = nil) {
        if let chapterKey {
            let prefix = chapterKey + "|"
            for (key, task) in inflight where key.hasPrefix(prefix) {
                task.cancel()
                inflight[key] = nil
            }
        } else {
            inflight.values.forEach { $0.cancel() }
            inflight.removeAll()
        }
    }

    /// 清空某本书的磁盘缓存（删书 / 清缓存用）。
    nonisolated func removeDiskCache(sourceURL: String, comicID: String) {
        let folder = directory
            .appendingPathComponent(Self.digest("\(sourceURL)|\(comicID)"), isDirectory: true)
        try? FileManager.default.removeItem(at: folder)
    }

    func clearMemory() { memory.removeAll() }

    nonisolated func clearAll() {
        memory.removeAll()
        try? FileManager.default.removeItem(at: directory)
    }

    nonisolated func diskSize() -> Int64 {
        guard let enumerator = FileManager.default.enumerator(at: directory,
                                                              includingPropertiesForKeys: [.fileSizeKey]) else {
            return 0
        }
        var total: Int64 = 0
        for case let url as URL in enumerator {
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            total += Int64(size)
        }
        return total
    }

    // MARK: - 并发闸门

    private func acquireSlot() async {
        if activeCount < maxConcurrent {
            activeCount += 1
            return
        }
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }

    private func releaseSlot() {
        if let next = waiters.first {
            waiters.removeFirst()
            next.resume()
            return
        }
        activeCount = max(0, activeCount - 1)
    }

    // MARK: - 网络

    private func download(url: String,
                          chapterKey: String,
                          key: String,
                          sourceID: UUID?,
                          referer: String?) async -> Outcome {
        guard let parsed = URL(string: url), let scheme = parsed.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            return .failure("图片地址非法")
        }

        var sourceHeaders: [String: String] = [:]
        var sourceURLString = ""
        var sourceReferer = referer
        if let sourceID {
            // 书源请求头（含动态 header 求值结果：UA / Accept-Language / Cookie）。
            let source = await MainActor.run { BookSourceStore.shared.source(id: sourceID) }
            if let source {
                sourceHeaders = await MainActor.run { BookSourceService.shared.resolvedHeadersCached(for: source) }
                sourceURLString = source.sourceURL
                sourceReferer = referer ?? source.sourceURL
            }
        }
        // 请求头与重试方案统一交给策略层：补齐 Accept / 语言 / UA，跨域不带 Cookie。
        let plan = ComicImageRequestPolicy.plan(imageURL: url,
                                                sourceHeaders: sourceHeaders,
                                                sourceURL: sourceURLString,
                                                referer: sourceReferer)

        var lastFailure = "网络请求失败"
        for attempt in 0..<ComicImageRequestPolicy.maxAttempts {
            var request = URLRequest(url: parsed)
            request.timeoutInterval = TimeInterval(max(BookSourceRuntime.shared.contentTimeout, 15))
            // Cookie 已在策略层决定（同域才带），这里不允许系统再补一次。
            request.httpShouldHandleCookies = false
            for (name, value) in attempt == 0 ? plan.headers : plan.retryHeaders {
                request.setValue(value, forHTTPHeaderField: name)
            }

            do {
                let (data, response) = try await session.data(for: request)
                if Task.isCancelled { return .cancelled }
                let http = response as? HTTPURLResponse
                let status = http?.statusCode ?? 0
                let mime = http?.mimeType?.lowercased() ?? ""
                if !(200..<400).contains(status) {
                    lastFailure = "HTTP \(status)"
                    if ComicImageRequestPolicy.shouldRetry(statusCode: status, error: nil),
                       attempt < ComicImageRequestPolicy.maxAttempts - 1 {
                        try? await Task.sleep(nanoseconds: 300_000_000)
                        continue
                    }
                    return .failure(lastFailure)
                }
                guard !data.isEmpty else { return .failure("图片内容为空") }
                // 反盗链的典型形态：200 + HTML。
                if ComicImageRequestPolicy.isHTMLResponse(mimeType: mime, bodyPrefix: data) {
                    lastFailure = "返回内容不是图片"
                    if attempt < ComicImageRequestPolicy.maxAttempts - 1 {
                        try? await Task.sleep(nanoseconds: 300_000_000)
                        continue
                    }
                    return .failure(lastFailure)
                }
                guard let image = UIImage(data: data) else { return .failure("图片解码失败") }

                memory.store(image, forKey: key)
                writeDisk(data, chapterKey: chapterKey, url: url)
                return .image(image)
            } catch is CancellationError {
                return .cancelled
            } catch let error as URLError {
                if error.code == .cancelled { return .cancelled }
                lastFailure = error.code == .timedOut ? "请求超时" : "网络请求失败"
                if ComicImageRequestPolicy.shouldRetry(statusCode: nil, error: error),
                   attempt < ComicImageRequestPolicy.maxAttempts - 1 {
                    try? await Task.sleep(nanoseconds: 300_000_000)
                    continue
                }
                return .failure(lastFailure)
            } catch {
                return .failure("网络请求失败")
            }
        }
        return .failure(lastFailure)
    }

    // MARK: - 磁盘

    private nonisolated static func memoryKey(chapterKey: String, url: String) -> String {
        "\(chapterKey)|\(url)"
    }

    private nonisolated func bookFolder(chapterKey: String) -> URL {
        // chapterKey 形如 `sourceURL|comicID|chapterID`，按前两段分书目录，便于整本清理。
        let parts = chapterKey.components(separatedBy: "|")
        let bookKey = parts.prefix(2).joined(separator: "|")
        return directory.appendingPathComponent(Self.digest(bookKey), isDirectory: true)
    }

    private nonisolated func diskURL(chapterKey: String, url: String) -> URL {
        bookFolder(chapterKey: chapterKey)
            .appendingPathComponent(Self.digest(Self.memoryKey(chapterKey: chapterKey, url: url)))
    }

    private nonisolated func readDisk(chapterKey: String, url: String) -> UIImage? {
        let file = diskURL(chapterKey: chapterKey, url: url)
        guard let data = try? Data(contentsOf: file) else { return nil }
        return UIImage(data: data)
    }

    private nonisolated func writeDisk(_ data: Data, chapterKey: String, url: String) {
        let file = diskURL(chapterKey: chapterKey, url: url)
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(),
                                                 withIntermediateDirectories: true)
        try? data.write(to: file, options: .atomic)
    }

    private nonisolated static func digest(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - 缓存命中统计（仅调试）

    enum DebugHit { case memoryHit, diskHit, network }

    #if DEBUG
    private nonisolated(unsafe) static var debugHits: [String: Int] = [:]
    private static let debugLock = NSLock()
    #endif

    /// 统计缓存命中来源，用于验证「重新打开是否真的复用缓存」。
    /// 每次读取打印一次累计值，便于在设备日志里直接看比例。
    static func debugCount(_ kind: DebugHit) {
        #if DEBUG
        debugLock.lock()
        let name: String
        switch kind {
        case .memoryHit: name = "memory"
        case .diskHit: name = "disk"
        case .network: name = "network"
        }
        debugHits[name, default: 0] += 1
        let snapshot = debugHits
        debugLock.unlock()
        print("[ComicCache] \(name) → memory=\(snapshot["memory"] ?? 0) disk=\(snapshot["disk"] ?? 0) network=\(snapshot["network"] ?? 0)")
        #endif
    }
}

private extension FileManager {
    var cachesDirectory: URL {
        urls(for: .cachesDirectory, in: .userDomainMask)[0]
    }
}
