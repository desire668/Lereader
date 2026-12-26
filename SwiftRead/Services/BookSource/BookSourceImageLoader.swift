import Foundation
import UIKit
import CryptoKit

/// 远程封面加载：按书源上下文取图，带内存 + 磁盘缓存与反盗链兜底。
///
/// 之前用裸 `URLSession.shared.data(from:)`：没有 UA、没有 Referer、没有 Cookie 策略，
/// 结果是「HTTP 200 但返回的是防盗链 HTML」，封面 5/8 的原因就在这里。
final class BookSourceImageLoader {
    static let shared = BookSourceImageLoader()

    enum Failure: String {
        case emptyURL = "地址为空"
        case badURL = "地址非法"
        case http = "HTTP 状态异常"
        case antiLeech = "返回内容不是图片（反盗链页面）"
        case decode = "图片解码失败"
        case transport = "网络请求失败"
        case timeout = "请求超时"
    }

    struct Result {
        var image: UIImage?
        var failure: Failure?
        var statusCode: Int = 0
        var bytes: Int = 0
        var fromCache = false
    }

    private let memory = NSCache<NSString, UIImage>()
    private let directory: URL
    private let queue = DispatchQueue(label: "com.swiftread.cover.cache", qos: .utility)
    private let lock = NSLock()
    private var inflight: [String: Task<Result, Never>] = [:]

    private init() {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        directory = caches.appendingPathComponent("RemoteCovers", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        memory.countLimit = 300
    }

    // MARK: - 对外

    /// 只取图（UI 用）。
    func image(for urlString: String, sourceID: UUID?, referer: String?) async -> UIImage? {
        await load(urlString: urlString, sourceID: sourceID, referer: referer, useCache: true).image
    }

    /// 带诊断信息的取图（兼容性检测用）。
    func load(urlString: String,
              sourceID: UUID?,
              referer: String?,
              useCache: Bool = true) async -> Result {
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return Result(failure: .emptyURL) }
        // 阅读 3.0 的封面规则允许 `地址,{"headers":{...}}`，先把选项与真实地址拆开。
        let spec = LegadoRequestSpec.parse(trimmed)
        guard let url = URL(string: spec.url), let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            return Result(failure: .badURL)
        }

        let key = "\(sourceID?.uuidString ?? "-")|\(trimmed)"
        if useCache {
            if let cached = memory.object(forKey: key as NSString) {
                return Result(image: cached, fromCache: true)
            }
            if let diskImage = readDisk(key: key) {
                memory.setObject(diskImage, forKey: key as NSString)
                return Result(image: diskImage, fromCache: true)
            }
        }

        // 同一张图只发一次请求，列表滚动时不会重复下载。
        lock.lock()
        if let existing = inflight[key] {
            lock.unlock()
            return await existing.value
        }
        let task = Task<Result, Never> {
            await self.fetch(url: url, sourceID: sourceID, referer: referer, key: key,
                             extraHeaders: spec.headers)
        }
        inflight[key] = task
        lock.unlock()

        let result = await task.value
        lock.lock()
        inflight[key] = nil
        lock.unlock()
        if let sourceID, !result.fromCache {
            recordHealth(result, sourceID: sourceID)
        }
        return result
    }

    private func recordHealth(_ result: Result, sourceID: UUID) {
        let outcome: BookSourceHealthOutcome
        if result.image != nil {
            outcome = .success(latencyMs: 0)
        } else if let failure = result.failure {
            switch failure {
            case .timeout:
                outcome = .failure(.timeout)
            case .transport:
                outcome = .failure(.network)
            case .antiLeech:
                outcome = .failure(.ruleMismatch)
            case .decode:
                outcome = .failure(.emptyContent)
            case .http:
                let category = BookSourceHealthClassifier.category(forStatusCode: result.statusCode)
                if category == .unknown {
                    outcome = .failure(.http4xx)
                } else {
                    outcome = category.isNeutral ? .ignored(category) : .failure(category)
                }
            case .emptyURL, .badURL:
                outcome = .ignored(.invalidConfiguration)
            }
        } else {
            outcome = .failure(.unknown)
        }
        BookSourceHealthManager.shared.record(sourceID: sourceID,
                                              feature: .image,
                                              outcome: outcome)
    }

    func clearMemory() { memory.removeAllObjects() }

    func clearAll() {
        memory.removeAllObjects()
        queue.async { try? FileManager.default.removeItem(at: self.directory) }
    }

    // MARK: - 请求

    private func fetch(url: URL,
                       sourceID: UUID?,
                       referer: String?,
                       key: String,
                       extraHeaders: [String: String]) async -> Result {
        var headers: [String: String] = [:]
        var sourceReferer = referer
        var sourceHost = ""
        var sourceScope: String?
        var resolvedSource: BookSource?
        if let sourceID {
            let source = await MainActor.run { BookSourceStore.shared.source(id: sourceID) }
            if let source {
                resolvedSource = source
                headers = BookSourceService.shared.resolvedHeaders(for: source)
                sourceReferer = referer ?? source.sourceURL
                sourceHost = URL(string: source.sourceURL)?.host ?? ""
                sourceScope = source.cookieScope
            }
        }
        if BookSourceHTTPHeaderPolicy.value(named: "User-Agent", in: headers) == nil {
            headers["User-Agent"] = Self.defaultUserAgent
        }
        // 只对同站图片带 Referer/Cookie，跨域图片不带，避免凭据泄漏到第三方图床。
        let sameSite = sourceHost.isEmpty
            || ComicImageRequestPolicy.isSameSite(sourceHost: sourceHost,
                                                  requestHost: url.host ?? "")
        if let sourceReferer, sameSite {
            headers["Referer"] = sourceReferer
        }
        let scope = sameSite ? sourceScope : nil
        if let scope {
            let stored = BookSourceCookieStore.shared.cookieHeader(for: url, scope: scope)
            let explicit = BookSourceHTTPHeaderPolicy.value(named: "Cookie", in: headers)
            if let merged = BookSourceHTTPHeaderPolicy.mergeCookieHeader(existing: explicit, stored: stored) {
                BookSourceNetwork.setHeader("Cookie", value: merged, in: &headers)
            }
        }
        if !extraHeaders.isEmpty {
            headers = BookSourceNetwork.mergeHeaders(base: headers, override: extraHeaders)
        }

        var lastFailure: Failure = .transport
        var lastStatus = 0
        var lastBytes = 0
        // 第一轮带上下文，第二轮去掉 Referer 再试（部分站点对错误 Referer 反而更严格）。
        for attempt in 0..<2 {
            var attemptHeaders = headers
            if attempt == 1 {
                BookSourceNetwork.setHeader("Referer", value: nil, in: &attemptHeaders)
            }

            do {
                let response = try await BookSourceNetwork.shared.fetchBinary(
                    urlString: url.absoluteString,
                    headers: attemptHeaders,
                    timeout: BookSourceRuntime.shared.searchTimeout,
                    retry: 0,
                    cookieScope: scope)
                let data = response.data
                let status = response.statusCode
                let mime = BookSourceHTTPHeaderPolicy.value(named: "Content-Type",
                                                            in: response.headers)?.lowercased() ?? ""
                lastStatus = status
                lastBytes = data.count
                if status >= 400 {
                    lastFailure = .http
                    continue
                }
                // 防盗链最典型的形态：200 + text/html
                if mime.contains("html") || Self.looksLikeHTML(data) {
                    lastFailure = .antiLeech
                    continue
                }
                // 阅读 3.0 的 coverDecodeJs：封面被 AES 加密 / 打乱时由脚本还原。
                var payload = data
                let coverDecode = resolvedSource?.string("coverDecodeJs")
                    .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                if !coverDecode.isEmpty, let source = resolvedSource {
                    let decodeContext = LegadoRuleContext(source: source,
                                                          baseURL: URL(string: source.sourceURL))
                    if let decoded = LegadoJavaScriptEngine.shared.evaluateCoverDecode(
                        coverDecode, data: data, src: url.absoluteString, context: decodeContext),
                       !decoded.isEmpty {
                        payload = decoded
                    }
                }
                if let image = UIImage(data: payload) {
                    memory.setObject(image, forKey: key as NSString)
                    writeDisk(payload, key: key)
                    return Result(image: image, statusCode: status, bytes: data.count)
                }
                lastFailure = .decode
            } catch let error as BookSourceNetworkError {
                lastStatus = error.statusCode ?? lastStatus
                switch error {
                case .timeout:
                    lastFailure = .timeout
                case .httpStatus, .httpResponse:
                    lastFailure = .http
                case .cancelled:
                    return Result(failure: .transport, statusCode: lastStatus, bytes: lastBytes)
                case .tlsFailure, .connectionLost, .cannotConnect, .dnsFailure,
                     .offline, .redirectFailed, .transport, .invalidURL,
                     .emptyResponse, .decodingFailed:
                    lastFailure = .transport
                }
                guard BookSourceRetryPolicy.canRetry(error, method: "GET"),
                      let delay = BookSourceRetryPolicy.delay(attempt: attempt + 1, error: error)
                else {
                    return Result(failure: lastFailure,
                                  statusCode: lastStatus,
                                  bytes: lastBytes)
                }
                if delay > 0 {
                    try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                }
            } catch {
                lastFailure = .transport
                if attempt < 1 {
                    try? await Task.sleep(nanoseconds: 300_000_000)
                }
            }
        }
        return Result(failure: lastFailure, statusCode: lastStatus, bytes: lastBytes)
    }

    private static func looksLikeHTML(_ data: Data) -> Bool {
        let head = data.prefix(200)
        guard let text = String(data: head, encoding: .utf8)?.lowercased() else { return false }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.hasPrefix("<!doctype") || trimmed.hasPrefix("<html") || trimmed.contains("<head>")
    }

    static let defaultUserAgent = ComicImageRequestPolicy.defaultUserAgent

    // MARK: - 磁盘缓存

    private func diskURL(for key: String) -> URL {
        let digest = SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
        return directory.appendingPathComponent(digest)
    }

    private func readDisk(key: String) -> UIImage? {
        let url = diskURL(for: key)
        guard let data = try? Data(contentsOf: url) else { return nil }
        // 刷新最后访问时间：缓存过期按最后访问算，避免常看的封面被误删。
        try? FileManager.default.setAttributes(
            [.modificationDate: Date()], ofItemAtPath: url.path)
        return UIImage(data: data)
    }

    private func writeDisk(_ data: Data, key: String) {
        let url = diskURL(for: key)
        queue.async { try? data.write(to: url, options: .atomic) }
    }

    /// 缓存占用（设置页可展示/清理）。
    func diskSize() -> Int64 {
        let files = (try? FileManager.default.contentsOfDirectory(at: directory,
                                                                  includingPropertiesForKeys: [.fileSizeKey])) ?? []
        return files.reduce(Int64(0)) { partial, url in
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            return partial + Int64(size)
        }
    }
}
