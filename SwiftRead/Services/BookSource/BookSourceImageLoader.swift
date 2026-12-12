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
        guard let url = URL(string: trimmed), let scheme = url.scheme?.lowercased(),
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
            await self.fetch(url: url, sourceID: sourceID, referer: referer, key: key)
        }
        inflight[key] = task
        lock.unlock()

        let result = await task.value
        lock.lock()
        inflight[key] = nil
        lock.unlock()
        return result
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
                       key: String) async -> Result {
        var headers: [String: String] = [:]
        var sourceReferer = referer
        var sourceHost = ""
        if let sourceID {
            let source = await MainActor.run { BookSourceStore.shared.source(id: sourceID) }
            if let source {
                headers = BookSourceService.shared.resolvedHeaders(for: source)
                sourceReferer = referer ?? source.sourceURL
                sourceHost = URL(string: source.sourceURL)?.host ?? ""
            }
        }
        if headers["User-Agent"] == nil {
            headers["User-Agent"] = Self.defaultUserAgent
        }
        // 只对同站图片带 Referer/Cookie，跨域图片不带，避免凭据泄漏到第三方图床。
        let sameSite = !sourceHost.isEmpty && (url.host == sourceHost || (url.host?.hasSuffix("." + sourceHost) ?? false))
        if let sourceReferer, sameSite || sourceHost.isEmpty {
            headers["Referer"] = sourceReferer
        }

        var lastFailure: Failure = .transport
        var lastStatus = 0
        var lastBytes = 0
        // 第一轮带上下文，第二轮去掉 Referer 再试（部分站点对错误 Referer 反而更严格）。
        for attempt in 0..<2 {
            var request = URLRequest(url: url)
            request.timeoutInterval = TimeInterval(BookSourceRuntime.shared.searchTimeout)
            request.httpShouldHandleCookies = sameSite
            var attemptHeaders = headers
            if attempt == 1, !sameSite, attemptHeaders["Referer"] != nil {
                attemptHeaders.removeValue(forKey: "Referer")
            }
            for (name, value) in attemptHeaders {
                request.setValue(value, forHTTPHeaderField: name)
            }

            do {
                let (data, response) = try await URLSession.shared.data(for: request)
                let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                let mime = (response as? HTTPURLResponse)?.mimeType?.lowercased() ?? ""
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
                if let image = UIImage(data: data) {
                    memory.setObject(image, forKey: key as NSString)
                    writeDisk(data, key: key)
                    return Result(image: image, statusCode: status, bytes: data.count)
                }
                lastFailure = .decode
            } catch let error as URLError {
                lastFailure = error.code == .timedOut ? .timeout : .transport
            } catch {
                lastFailure = .transport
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

    static let defaultUserAgent =
        "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1"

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
