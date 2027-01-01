import Foundation

/// 漫画图片预取窗口计算。
///
/// 与请求策略放在一起是因为两者都是「纯函数、无 UI 依赖」，
/// 便于离线断言。窗口边界（最后一页、count 超长、count 为 0）最容易出错，
/// 而这些错误在 UI 上表现为「偶发不预取」，很难复现，必须有单测锁住。
enum ComicPrefetchWindow {
    /// 本章预取区间：当前页之后 `count` 张。
    ///
    /// - 从当前页的**下一张**开始（当前页正在看，不需要预取）；
    /// - 到章尾截断，不越界；
    /// - 已到最后一页、或 `count == 0` 时返回空区间。
    static func sameChapter(currentImage: Int,
                            total: Int,
                            count: Int) -> Range<Int> {
        guard count > 0, total > 0 else { return 0..<0 }
        let start = min(max(currentImage, 0) + 1, total)
        let end = min(start + count, total)
        guard start < end else { return 0..<0 }
        return start..<end
    }

    /// 下一话预取张数：`count` 张，但不超过实际图片数。
    static func nextChapter(total: Int, count: Int) -> Int {
        guard count > 0, total > 0 else { return 0 }
        return min(count, total)
    }
}

/// 自动续章判定。
///
/// 除了「有下一话」，还必须确认：
/// - 回调来自当前章节（切章后旧视图的 onAppear 不能再次触发续章）；
/// - 当前确实停在章尾图片（避免旧滚动偏移导致一进入下一话又续到下一话）；
/// - 没有正在进行的续章任务。
enum ComicChapterAdvancePolicy {
    static func canAutoAdvance(from chapter: Int,
                               currentChapter: Int,
                               currentImage: Int,
                               imageCount: Int,
                               hasNextChapter: Bool,
                               isAutoAdvancing: Bool) -> Bool {
        guard hasNextChapter, !isAutoAdvancing,
              chapter == currentChapter,
              imageCount > 0 else { return false }
        return currentImage >= imageCount - 1
    }

    static func canAutoAdvanceBackward(from chapter: Int,
                                       currentChapter: Int,
                                       imageCount: Int,
                                       hasPreviousChapter: Bool,
                                       isAutoAdvancing: Bool) -> Bool {
        guard hasPreviousChapter, !isAutoAdvancing,
              chapter == currentChapter,
              imageCount > 0 else { return false }
        return true
    }
}

/// 漫画图片请求的请求头与重试策略。
///
/// 图片和章节页往往不是同一套请求配置：图床可能跨域、只认 `Referer`、
/// 或者对 `Accept` 有要求。这里把「怎么拼请求头」「要不要重试」抽成纯函数，
/// 既能被 `ComicImageLoader` 使用，也能离线断言（不依赖 UIKit / 网络）。
///
/// Cookie 的边界（与书源之间互不污染）：
/// - 调用方必须传入**当前书源自己的**请求头，绝不读系统级 Cookie 库；
/// - 只有与书源同域的图片才带 Cookie，跨域图床一律不带，避免把凭据送到第三方。
enum ComicImageRequestPolicy {

    /// 单张图最多尝试次数（第一次带完整上下文，第二次去掉 Referer 重试）。
    static let maxAttempts = 2

    static let acceptHeader = "image/avif,image/webp,image/apng,image/*,*/*;q=0.8"
    static let acceptLanguage = "zh-CN,zh;q=0.9,en;q=0.8"

    /// 不带浏览器标识的通用 UA（与书源网络层保持一致，避免站点 UA/TLS 指纹矛盾）。
    static let defaultUserAgent = "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X)"

    /// 一次请求的头方案：首次尝试用 `headers`，重试用 `retryHeaders`。
    struct Plan: Equatable {
        var headers: [String: String]
        var retryHeaders: [String: String]
    }

    /// 组织图片请求头。
    ///
    /// - 书源自带的值优先（书源比通用值更了解站点）；
    /// - `Accept` / `Accept-Language` / `User-Agent` 缺失时补通用值；
    /// - `Referer` 缺失时补章节页地址（图床防盗链最主要依赖它）；
    /// - 跨域时不带 Cookie。
    static func plan(imageURL: String,
                     sourceHeaders: [String: String],
                     sourceURL: String,
                     referer: String?) -> Plan {
        var headers = sourceHeaders
        let imageHost = URL(string: imageURL)?.host ?? ""
        let sourceHost = URL(string: sourceURL)?.host ?? ""
        let sameSite = isSameSite(sourceHost: sourceHost, requestHost: imageHost)

        if !sameSite, !sourceHost.isEmpty {
            // 跨域图床不带凭据：只保留协议性请求头，站点私有 Cookie 一并丢弃。
            headers = headers.filter { key, _ in
                let lower = key.lowercased()
                return lower != "cookie" && !lower.hasPrefix("x-")
            }
        }
        fill(&headers, key: "User-Agent", value: defaultUserAgent)
        fill(&headers, key: "Accept", value: acceptHeader)
        fill(&headers, key: "Accept-Language", value: acceptLanguage)
        if let referer, !referer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            fill(&headers, key: "Referer", value: referer)
        }
        var retry = headers
        // 部分站点对「错误 Referer」比「没有 Referer」更严格，重试时先去掉它。
        retry.removeValue(forKey: headerKey(in: retry, named: "Referer") ?? "Referer")
        return Plan(headers: headers, retryHeaders: retry)
    }

    /// 是否同站（同一 host 或子域）。主域不同即视为跨域。
    static func isSameSite(sourceHost: String, requestHost: String) -> Bool {
        guard !sourceHost.isEmpty, !requestHost.isEmpty else { return false }
        let source = sourceHost.lowercased()
        let request = requestHost.lowercased()
        if source == request { return true }
        return request.hasSuffix("." + source) || source.hasSuffix("." + request)
    }

    /// 是否值得重试：网络类错误与 5xx / 429 / 408 可重试；4xx 与解码失败不该重试。
    static func shouldRetry(statusCode: Int?, error: URLError?) -> Bool {
        if let error {
            switch error.code {
            case .timedOut, .networkConnectionLost, .cannotConnectToHost, .notConnectedToInternet,
                 .dnsLookupFailed, .cannotFindHost:
                return true
            default:
                return false
            }
        }
        guard let statusCode else { return false }
        if statusCode == 408 || statusCode == 429 { return true }
        return statusCode >= 500
    }

    /// 图片首轮带 Referer 失败后，是否值得换一套无 Referer 的请求头再试一次。
    ///
    /// 有些图床对错误/跨域 Referer 直接返回 400/403，而不是 HTML 挑战页。
    /// 这类状态码重试“同一请求”没有意义，但去掉 Referer 后通常能拿到图片。
    static func shouldTryFallbackHeaders(statusCode: Int?) -> Bool {
        guard let statusCode else { return false }
        return statusCode == 400 || statusCode == 401 || statusCode == 403
    }

    /// 图片地址里的签名是否已经过期（或即将过期）。
    ///
    /// `auth_key=179...-0-0-...` 是常见的 CDN 签名形态；接口被缓存时可能
    /// 返回上一轮签名，直接下载会得到 403，需要带着 cache-buster 重取正文页。
    static func hasExpiredSignedURL(_ urls: [String], now: Date = Date()) -> Bool {
        let nowEpoch = now.timeIntervalSince1970
        for url in urls {
            guard let components = URLComponents(string: url),
                  let queryItems = components.queryItems else { continue }
            for item in queryItems where ["auth_key", "expires", "expire", "deadline"].contains(item.name.lowercased()) {
                guard let raw = item.value?.trimmingCharacters(in: .whitespacesAndNewlines),
                      let first = raw.split(separator: "-").first,
                      let timestamp = TimeInterval(String(first)), timestamp > 0 else { continue }
                let normalized = timestamp > 1_000_000_000_000 ? timestamp / 1000 : timestamp
                guard normalized > 1_000_000_000 else { continue }
                if normalized <= nowEpoch + 30 { return true }
            }
        }
        return false
    }

    /// 给章节页地址追加一次性 cache-buster，绕过保存了旧签名图片地址的 CDN 缓存。
    static func cacheBustedURL(_ url: String, now: Date = Date()) -> String? {
        guard var components = URLComponents(string: url) else { return nil }
        var items = components.queryItems ?? []
        items.removeAll { $0.name == "_" }
        items.append(URLQueryItem(name: "_", value: String(Int(now.timeIntervalSince1970 * 1000))))
        components.queryItems = items
        return components.url?.absoluteString
    }

    /// 响应是不是「反盗链的 HTML」而不是图片字节。
    static func isHTMLResponse(mimeType: String?, bodyPrefix: Data) -> Bool {
        if let mimeType, mimeType.lowercased().contains("html") { return true }
        guard !bodyPrefix.isEmpty else { return false }
        let head = String(decoding: bodyPrefix.prefix(200), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        return head.hasPrefix("<!doctype") || head.hasPrefix("<html") || head.contains("<head>")
    }

    // MARK: - 私有

    /// 不区分大小写地补一个请求头（书源里可能写 `user-agent`）。
    private static func fill(_ headers: inout [String: String], key: String, value: String) {
        if headerKey(in: headers, named: key) == nil {
            headers[key] = value
        }
    }

    private static func headerKey(in headers: [String: String], named name: String) -> String? {
        headers.keys.first { $0.lowercased() == name.lowercased() }
    }
}
