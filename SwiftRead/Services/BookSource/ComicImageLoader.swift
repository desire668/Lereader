import Foundation
import UIKit
import ImageIO

/// 图片字节解码。
///
/// `UIImage(data:)` 对部分 WebP / 高动态范围 / 变体格式会返回 nil；ImageIO 是
/// 同一份系统解码栈的更底层入口，先走 UIImage，再回退 CGImageSource。
private enum ComicImageDecoder {
    static func decode(_ data: Data) -> UIImage? {
        if let image = UIImage(data: data) { return image }
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetCount(source) > 0,
              let cgImage = CGImageSourceCreateImageAtIndex(
                source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary) else {
            return nil
        }
        return UIImage(cgImage: cgImage)
    }
}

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
    private var waiters: [ComicImageSlotWaiter] = []
    /// 预取代际号。取消某一章的预取只递增该章的代次，取消全部才递增全局代次。
    ///
    /// 不能再用一个全局代次：翻页更新本章预取窗口时若把全局代次递增，
    /// 会把正在进行的下一话预取一起打断，导致自动续章时前几张图其实没有缓存。
    private struct PrefetchEpoch: Equatable {
        let global: Int
        let chapter: Int
    }
    private var prefetchGlobalEpoch = 0
    private var prefetchChapterEpochs: [String: Int] = [:]

    init(directory: URL? = nil) {
        self.directory = directory ?? ComicCacheLayout.root()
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
    nonisolated func diskCachedImage(for url: String, chapterKey: String,
                                     imageDecodeRule: String = "") -> UIImage? {
        let key = Self.memoryKey(chapterKey: chapterKey, url: url)
        if let cached = memory.image(forKey: key) { return cached }
        guard let data = try? Data(contentsOf: diskURL(chapterKey: chapterKey, url: url,
                                                       imageDecodeRule: imageDecodeRule)),
              let image = ComicImageDecoder.decode(data) else { return nil }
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
               referer: String?,
               extraHeaders: [String: String]? = nil,
               imageDecodeRule: String = "") async -> Outcome {
        guard !url.isEmpty else { return .failure("图片地址为空") }
        let key = Self.memoryKey(chapterKey: chapterKey, url: url)

        if let cached = memory.image(forKey: key) {
            Self.debugCount(.memoryHit)
            return .image(cached)
        }
        // 磁盘命中：直接回内存缓存，不发网络。
        if let disk = readDisk(chapterKey: chapterKey, url: url, imageDecodeRule: imageDecodeRule) {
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
            return await self.performDownload(url: url,
                                              chapterKey: chapterKey,
                                              key: key,
                                              sourceID: sourceID,
                                              referer: referer,
                                              extraHeaders: extraHeaders,
                                              imageDecodeRule: imageDecodeRule)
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
            .appendingPathComponent(ComicCacheLayout.digest("\(sourceURL)|\(comicID)"), isDirectory: true)
        try? FileManager.default.removeItem(at: folder)
        ComicChapterCache.shared.removeMemory(sourceURL: sourceURL, comicID: comicID)
    }

    func clearMemory() { memory.removeAll() }

    nonisolated func clearAll() {
        memory.removeAll()
        ComicChapterCache.shared.removeAllMemory()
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

    private func performDownload(url: String,
                                 chapterKey: String,
                                 key: String,
                                 sourceID: UUID?,
                                 referer: String?,
                                 extraHeaders: [String: String]?,
                                 imageDecodeRule: String) async -> Outcome {
        do {
            try await acquireSlot()
        } catch {
            return .cancelled
        }
        defer { releaseSlot() }
        if Task.isCancelled { return .cancelled }
        return await download(url: url,
                              chapterKey: chapterKey,
                              key: key,
                              sourceID: sourceID,
                              referer: referer,
                              extraHeaders: extraHeaders,
                              imageDecodeRule: imageDecodeRule)
    }

    private func acquireSlot() async throws {
        if activeCount < maxConcurrent {
            activeCount += 1
            return
        }
        let waiter = ComicImageSlotWaiter()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                guard !Task.isCancelled else {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                waiter.attach(continuation)
                waiters.append(waiter)
            }
        } onCancel: {
            Task { await self.cancel(waiter) }
        }
    }

    private func cancel(_ waiter: ComicImageSlotWaiter) {
        guard let index = waiters.firstIndex(where: { $0 === waiter }) else { return }
        waiters.remove(at: index)
        waiter.resume(throwing: CancellationError())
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
                          referer: String?,
                          extraHeaders: [String: String]?,
                          imageDecodeRule: String) async -> Outcome {
        guard let parsed = URL(string: url), let scheme = parsed.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            return .failure("图片地址非法")
        }

        var sourceHeaders: [String: String] = [:]
        var sourceURLString = ""
        var sourceReferer = referer
        var sourceScope: String?
        var resolvedSource: BookSource?
        if let sourceID {
            // 书源请求头（含动态 header 求值结果：UA / Accept-Language / Cookie）。
            let source = await MainActor.run { BookSourceStore.shared.source(id: sourceID) }
            if let source {
                resolvedSource = source
                sourceHeaders = await MainActor.run { BookSourceService.shared.resolvedHeadersCached(for: source) }
                sourceURLString = source.sourceURL
                sourceScope = source.cookieScope
                sourceReferer = referer ?? source.sourceURL
            }
        }
        if let sourceScope, !sourceScope.isEmpty {
            let stored = BookSourceCookieStore.shared.cookieHeader(for: parsed, scope: sourceScope)
            let explicit = BookSourceHTTPHeaderPolicy.value(named: "Cookie", in: sourceHeaders)
            if let merged = BookSourceHTTPHeaderPolicy.mergeCookieHeader(existing: explicit, stored: stored) {
                BookSourceNetwork.setHeader("Cookie", value: merged, in: &sourceHeaders)
            }
        }
        // 规则里 `url,{headers:{...}}` 声明的请求头优先于书源通用头（例如图床专属 Referer）。
        if let extraHeaders, !extraHeaders.isEmpty {
            sourceHeaders = BookSourceNetwork.mergeHeaders(base: sourceHeaders,
                                                           override: extraHeaders)
        }
        // 请求头与重试方案统一交给策略层：补齐 Accept / 语言 / UA，跨域不带 Cookie。
        let plan = ComicImageRequestPolicy.plan(imageURL: url,
                                                sourceHeaders: sourceHeaders,
                                                sourceURL: sourceURLString,
                                                referer: sourceReferer)

        var lastFailure = "网络请求失败"
        for attempt in 0..<ComicImageRequestPolicy.maxAttempts {
            do {
                let response = try await BookSourceNetwork.shared.fetchBinary(
                    urlString: url,
                    headers: attempt == 0 ? plan.headers : plan.retryHeaders,
                    referer: nil,
                    timeout: max(BookSourceRuntime.shared.contentTimeout, 15),
                    retry: 0,
                    cookieScope: nil)
                if Task.isCancelled { return .cancelled }
                let data = response.data
                let mime = BookSourceHTTPHeaderPolicy.value(named: "Content-Type",
                                                            in: response.headers)?.lowercased() ?? ""
                guard !data.isEmpty else { return .failure("图片内容为空") }
                // 反盗链的典型形态：200 + HTML。
                if ComicImageRequestPolicy.isHTMLResponse(mimeType: mime, bodyPrefix: data) {
                    lastFailure = "返回内容不是图片"
                    if attempt < ComicImageRequestPolicy.maxAttempts - 1 {
                        try? await Task.sleep(nanoseconds: 350_000_000)
                        continue
                    }
                    return .failure(lastFailure)
                }
                // `ruleContent.imageDecode`：把原始字节交给书源脚本还原（条带打乱 / 解密）。
                // 失败时保持原始字节，不影响没有 imageDecode 或脚本不认识的图片。
                var payload = data
                let decodeRule = imageDecodeRule.trimmingCharacters(in: .whitespacesAndNewlines)
                if !decodeRule.isEmpty, let source = resolvedSource {
                    let decodeContext = LegadoRuleContext(
                        source: source,
                        baseURL: URL(string: url),
                        book: ["bookUrl": sourceReferer ?? "", "origin": sourceReferer ?? ""],
                        chapter: ["url": sourceReferer ?? ""])
                    if let decoded = LegadoJavaScriptEngine.shared.evaluateImageDecode(
                        decodeRule, data: data, src: url, context: decodeContext),
                       !decoded.isEmpty {
                        payload = decoded
                    }
                }
                guard let image = ComicImageDecoder.decode(payload) else {
                    lastFailure = "图片解码失败"
                    if attempt < ComicImageRequestPolicy.maxAttempts - 1 {
                        try? await Task.sleep(nanoseconds: 250_000_000)
                        continue
                    }
                    return .failure(lastFailure)
                }

                memory.store(image, forKey: key)
                writeDisk(payload, chapterKey: chapterKey, url: url, imageDecodeRule: imageDecodeRule)
                return .image(image)
            } catch is CancellationError {
                return .cancelled
            } catch let error as BookSourceNetworkError {
                if case .cancelled = error { return .cancelled }
                if case .emptyResponse = error { return .failure("图片内容为空") }
                if let status = error.statusCode {
                    lastFailure = "HTTP \(status)"
                    if attempt == 0,
                       ComicImageRequestPolicy.shouldTryFallbackHeaders(statusCode: status) {
                        continue
                    }
                } else if case .timeout = error {
                    lastFailure = "请求超时"
                } else {
                    lastFailure = "网络请求失败"
                }
                if BookSourceRetryPolicy.canRetry(error, method: "GET"),
                   attempt < ComicImageRequestPolicy.maxAttempts - 1,
                   let delay = BookSourceRetryPolicy.delay(attempt: attempt + 1, error: error) {
                    try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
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
        ComicCacheLayout.bookFolder(root: directory, chapterKey: chapterKey)
    }

    /// 磁盘键带上 imageDecode 规则指纹：规则新增 / 变化后不会命中旧的未还原缓存。
    private nonisolated func diskURL(chapterKey: String, url: String,
                                     imageDecodeRule: String) -> URL {
        let rule = imageDecodeRule.trimmingCharacters(in: .whitespacesAndNewlines)
        let signature = rule.isEmpty ? "" : "|decode:" + String(ComicCacheLayout.digest(rule).prefix(16))
        return bookFolder(chapterKey: chapterKey)
            .appendingPathComponent(ComicCacheLayout.digest(Self.memoryKey(chapterKey: chapterKey, url: url) + signature))
    }

    private nonisolated func readDisk(chapterKey: String, url: String,
                                      imageDecodeRule: String = "") -> UIImage? {
        let file = diskURL(chapterKey: chapterKey, url: url, imageDecodeRule: imageDecodeRule)
        guard let data = try? Data(contentsOf: file) else { return nil }
        // 刷新「最后访问时间」，让缓存过期按**最后访问**而不是创建时间算。
        //
        // 不刷新的话，连载追更的书三个月前建的文件会被当成过期删掉 ——
        // 用户明明每周都在读。只更新 mtime，不重写内容，开销可忽略。
        // 失败忽略：访问时间刷新不了不影响读图，最坏只是提前过期。
        try? FileManager.default.setAttributes(
            [.modificationDate: Date()], ofItemAtPath: file.path)
        return ComicImageDecoder.decode(data)
    }

    private nonisolated func writeDisk(_ data: Data, chapterKey: String, url: String,
                                       imageDecodeRule: String = "") {
        let file = diskURL(chapterKey: chapterKey, url: url, imageDecodeRule: imageDecodeRule)
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(),
                                                 withIntermediateDirectories: true)
        try? data.write(to: file, options: .atomic)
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

    // MARK: - 预取

    /// 预取一批图片到缓存。
    ///
    /// 与 `image(for:)` 的区别：**不等待、不报错、不占用前台并发额度**。
    /// 预取是「锦上添花」：失败就当作没预取，用户真正翻到那张时
    /// `image(for:)` 会照常走一次网络，不会因为预取失败而白屏。
    ///
    /// `nonisolated`：调用方在 MainActor 上（视图 / ViewModel），
    /// 不能为了发一个后台预取就 `await` 到 actor 上，那样会让调用点变成异步。
    /// 这里直接起独立任务，真正的取图仍在 actor 内串行执行。
    nonisolated func prefetch(urls: [String],
                              chapterKey: String,
                              sourceID: UUID?,
                              referer: String?,
                              extraHeaders: [String: [String: String]]? = nil,
                              imageDecodeRule: String = "") {
        guard !urls.isEmpty else { return }
        Task(priority: .utility) { [weak self] in
            guard let self else { return }
            // 同一个 key 只保留最新一批预取：在 actor 内原子地递增并取新代次，
            // 避免「先异步取消、再启动」时新旧任务顺序颠倒。
            let epoch = await self.beginPrefetch(chapterKey: chapterKey)
            // 已在内存 / 磁盘的直接跳过，不浪费流量。
            var pending: [String] = []
            for url in urls where !url.isEmpty {
                if await self.isPrefetchCurrent(chapterKey: chapterKey, epoch: epoch) == false {
                    return
                }
                if await self.hasCached(url: url, chapterKey: chapterKey,
                                        imageDecodeRule: imageDecodeRule) { continue }
                if pending.contains(url) { continue }
                pending.append(url)
            }
            guard !pending.isEmpty else { return }
            await self.runPrefetch(urls: pending,
                                   chapterKey: chapterKey,
                                   sourceID: sourceID,
                                   referer: referer,
                                   extraHeaders: extraHeaders,
                                   imageDecodeRule: imageDecodeRule,
                                   epoch: epoch)
        }
    }

    /// 取消进行中的预取。
    ///
    /// 传 `chapterKey` 只取消该章的预取，不打断下一话预取；
    /// 不传则取消全部（切章 / 关书 / 清缓存时调用）。
    nonisolated func cancelPrefetch(chapterKey: String? = nil) {
        Task { await self.bumpPrefetchEpoch(chapterKey: chapterKey) }
    }

    private func bumpPrefetchEpoch(chapterKey: String?) {
        if let chapterKey {
            prefetchChapterEpochs[chapterKey, default: 0] &+= 1
        } else {
            prefetchGlobalEpoch &+= 1
        }
    }

    private func prefetchEpoch(for chapterKey: String) -> PrefetchEpoch {
        PrefetchEpoch(global: prefetchGlobalEpoch,
                      chapter: prefetchChapterEpochs[chapterKey] ?? 0)
    }

    private func beginPrefetch(chapterKey: String) -> PrefetchEpoch {
        prefetchChapterEpochs[chapterKey, default: 0] &+= 1
        return prefetchEpoch(for: chapterKey)
    }

    private func isPrefetchCurrent(chapterKey: String, epoch: PrefetchEpoch) -> Bool {
        prefetchGlobalEpoch == epoch.global
            && (prefetchChapterEpochs[chapterKey] ?? 0) == epoch.chapter
    }

    /// 是否已有缓存（内存或磁盘）。
    private func hasCached(url: String, chapterKey: String,
                           imageDecodeRule: String = "") async -> Bool {
        let key = Self.memoryKey(chapterKey: chapterKey, url: url)
        if memory.image(forKey: key) != nil { return true }
        return readDisk(chapterKey: chapterKey, url: url, imageDecodeRule: imageDecodeRule) != nil
    }

    /// 顺序预取。串行而不是并发：预取不该和当前页抢带宽。
    private func runPrefetch(urls: [String],
                             chapterKey: String,
                             sourceID: UUID?,
                             referer: String?,
                             extraHeaders: [String: [String: String]]?,
                             imageDecodeRule: String,
                             epoch: PrefetchEpoch) async {
        for url in urls {
            if Task.isCancelled { return }
            // 期间发生过取消（切章 / 关书）：立刻停，别再占带宽。
            guard isPrefetchCurrent(chapterKey: chapterKey, epoch: epoch) else { return }
            _ = await image(for: url, chapterKey: chapterKey,
                            sourceID: sourceID, referer: referer,
                            extraHeaders: extraHeaders?[url],
                            imageDecodeRule: imageDecodeRule)
        }
    }
}

/// 可取消的图片并发槽等待者，续体只恢复一次。
private final class ComicImageSlotWaiter: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Error>?
    private var finished = false

    func attach(_ continuation: CheckedContinuation<Void, Error>) {
        lock.lock()
        if finished {
            lock.unlock()
            continuation.resume(throwing: CancellationError())
            return
        }
        self.continuation = continuation
        lock.unlock()
    }

    func resume() {
        lock.lock()
        guard !finished else { lock.unlock(); return }
        finished = true
        let continuation = continuation
        self.continuation = nil
        lock.unlock()
        continuation?.resume()
    }

    func resume(throwing error: Error) {
        lock.lock()
        guard !finished else { lock.unlock(); return }
        finished = true
        let continuation = continuation
        self.continuation = nil
        lock.unlock()
        continuation?.resume(throwing: error)
    }
}
