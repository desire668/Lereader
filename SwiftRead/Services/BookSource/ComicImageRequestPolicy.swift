import Foundation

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
