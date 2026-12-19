import Foundation
import JavaScriptCore
import os

struct BookSourceResponse {
    let data: Data
    let text: String
    let finalURL: URL
    let statusCode: Int
    let headers: [String: String]
    let redirectChain: [BookSourceRedirectHop]

    init(data: Data,
         text: String,
         finalURL: URL,
         statusCode: Int,
         headers: [String: String] = [:],
         redirectChain: [BookSourceRedirectHop] = []) {
        self.data = data
        self.text = text
        self.finalURL = finalURL
        self.statusCode = statusCode
        self.headers = headers
        self.redirectChain = redirectChain
    }
}

struct DecodedDataURL: Equatable {
    let data: Data
    let text: String
    let mimeType: String
    let charset: String?
}

enum BookSourceNetworkError: LocalizedError {
    case invalidURL(String)
    case httpStatus(Int)
    case httpResponse(BookSourceHTTPFailure)
    case emptyResponse
    case decodingFailed
    case transport(String)
    case timeout
    case cancelled
    case dnsFailure(String)
    case tlsFailure(String)
    case connectionLost(String)
    case cannotConnect(String)
    case offline(String)
    case redirectFailed(String)

    var errorDescription: String? {
        switch self {
        case .invalidURL(let s): return "无效的地址：\(s)"
        case .httpStatus(let code): return "服务器返回 HTTP \(code)"
        case .httpResponse(let failure):
            if failure.category == .challenge {
                return "服务器返回 HTTP \(failure.statusCode)：网站可能启用了 Cloudflare 防护，可打开源网址手动完成验证后重试。"
            }
            return "服务器返回 HTTP \(failure.statusCode)"
        case .emptyResponse: return "服务器返回了空内容"
        case .decodingFailed: return "无法解码响应内容（编码不受支持）"
        case .transport(let m): return "网络请求失败：\(m)"
        case .timeout: return "网络请求超时"
        case .cancelled: return "网络请求已取消"
        case .dnsFailure(let m): return "域名解析失败：\(m)"
        case .tlsFailure(let m): return "安全连接失败：\(m)"
        case .connectionLost(let m): return "网络连接中断：\(m)"
        case .cannotConnect(let m): return "无法连接服务器：\(m)"
        case .offline(let m): return "网络不可用：\(m)"
        case .redirectFailed(let m): return "重定向失败：\(m)"
        }
    }

    var statusCode: Int? {
        switch self {
        case .httpStatus(let code): return code
        case .httpResponse(let failure): return failure.statusCode
        default: return nil
        }
    }

    var retryAfterSeconds: Int? {
        if case .httpResponse(let failure) = self { return failure.retryAfterSeconds }
        return nil
    }

    var httpFailure: BookSourceHTTPFailure? {
        if case .httpResponse(let failure) = self { return failure }
        return nil
    }

    var suggestsBrowserVerification: Bool {
        httpFailure?.category == .challenge
    }

    /// 需要用户在网页上下文里完成站点验证时，应打开的实际章节地址。
    ///
    /// 优先回到原始请求地址：重定向后的地址可能是一次性挑战端点，直接重开容易失效。
    var websiteVerificationURL: URL? {
        guard let failure = httpFailure,
              failure.category == .challenge else { return nil }
        return BookSourceNetwork.makeURL(failure.url)
            ?? BookSourceNetwork.makeURL(failure.finalURL)
    }

    /// 用于诊断报告；永不包含请求头原文、Cookie、Authorization 或 Token。
    var diagnosticDescription: String {
        if let failure = httpFailure {
            return "\(errorDescription ?? "") | \(failure.diagnosticSummary)"
        }
        return errorDescription ?? localizedDescription
    }
}

/// 书源统一网络层：负责请求头、Cookie、GET/POST、编码识别、超时与重定向。
final class BookSourceNetwork {
    static let shared = BookSourceNetwork()

    private let session: URLSession
    private let cookieStore: BookSourceCookieStore
    private let logger = Logger(subsystem: "com.swiftread.app", category: "BookSourceNetwork")

    /// 网络请求与内置书源浏览器共用的移动 Safari UA。
    ///
    /// 只统一 UA 这一项显式信息；Accept / Referer / Origin 与自定义 Header 仍按原链路处理，
    /// 不把「复制 UA」当作完整浏览器指纹。
    static let defaultUserAgent =
        "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 "
        + "(KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1"

    init(cookieStore: BookSourceCookieStore = .shared) {
        self.cookieStore = cookieStore
        let config = URLSessionConfiguration.default
        // 会话级兜底：各请求会按用途（搜索/目录/正文）覆盖 per-request 超时，
        // 这里取最大值保证配置永远不会被会话级设置提前掐断。
        let timeout = TimeInterval(max(BookSourceRuntime.shared.searchTimeout,
                                       BookSourceRuntime.shared.contentTimeout))
        config.timeoutIntervalForRequest = timeout
        config.timeoutIntervalForResource = timeout + 10
        // Cookie 由 BookSourceCookieStore 按书源 scope 显式读写。
        // 关闭系统自动 Cookie 可以避免不同书源、WebView 和图片请求互相污染。
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        config.httpCookieStorage = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.urlCache = nil
        config.httpShouldUsePipelining = false
        config.httpMaximumConnectionsPerHost = 6
        session = URLSession(configuration: config)
    }

    /// 书源请求。`charset` 来自书源规则里的编码声明（如 gb2312）。
    /// `bodyData` 为原始字节请求体（java.net.URL 垫片的二进制 POST），优先于 `body`。
    /// `timeout`：本次请求的超时秒数；缺省取正文超时（阅读链路的主体），
    /// 搜索/目录调用方显式传入各自设置，保证三类超时分别真实生效。
    func fetch(urlString: String,
               method: String = "GET",
               body: String? = nil,
               bodyData: Data? = nil,
               headers: [String: String] = [:],
               charset: String? = nil,
               referer: String? = nil,
               timeout: Int? = nil,
               allowChallengeRetry: Bool = true,
               retry: Int? = nil,
               cookieScope: String? = nil,
               sourceName: String? = nil,
               allowUnsafeMethodRetry: Bool = false,
               responseType: String? = nil) async throws -> BookSourceResponse {
        try await performFetch(urlString: urlString,
                               method: method,
                               body: body,
                               bodyData: bodyData,
                               headers: headers,
                               charset: charset,
                               referer: referer,
                               timeout: timeout,
                               allowChallengeRetry: allowChallengeRetry,
                               retry: retry,
                               cookieScope: cookieScope,
                               sourceName: sourceName,
                               allowUnsafeMethodRetry: allowUnsafeMethodRetry,
                               decodeText: true,
                               responseType: responseType)
    }

    /// 图片等二进制资源使用同一套请求、Cookie、重定向与错误语义，但跳过文本解码。
    func fetchBinary(urlString: String,
                     method: String = "GET",
                     body: String? = nil,
                     bodyData: Data? = nil,
                     headers: [String: String] = [:],
                     referer: String? = nil,
                     timeout: Int? = nil,
                     retry: Int? = nil,
                     cookieScope: String? = nil,
                     sourceName: String? = nil) async throws -> BookSourceResponse {
        try await performFetch(urlString: urlString,
                               method: method,
                               body: body,
                               bodyData: bodyData,
                               headers: headers,
                               charset: nil,
                               referer: referer,
                               timeout: timeout,
                               allowChallengeRetry: false,
                               retry: retry,
                               cookieScope: cookieScope,
                               sourceName: sourceName,
                               allowUnsafeMethodRetry: false,
                               decodeText: false,
                               responseType: nil)
    }

    private func performFetch(urlString: String,
                              method: String,
                              body: String?,
                              bodyData: Data?,
                              headers: [String: String],
                              charset: String?,
                              referer: String?,
                              timeout: Int?,
                              allowChallengeRetry: Bool,
                              retry: Int?,
                              cookieScope: String?,
                              sourceName: String?,
                              allowUnsafeMethodRetry: Bool,
                              decodeText: Bool,
                              responseType: String? = nil) async throws -> BookSourceResponse {
        if decodeText, let local = Self.decodeDataURL(urlString) {
            let finalURL = Self.makeURL(urlString) ?? URL(fileURLWithPath: "/")
            let text = responseType?.isEmpty == false
                ? Self.hexEncodedString(local.data)
                : local.text
            return BookSourceResponse(data: local.data, text: text,
                                      finalURL: finalURL, statusCode: 200)
        }
        let normalizedMethod = method.uppercased()
        let methodAllows = BookSourceRetryPolicy.isIdempotent(method: normalizedMethod)
            || allowUnsafeMethodRetry
        let maxRetries = methodAllows ? max(0, retry ?? 1) : 0
        var attempt = 0
        var activeURL = urlString
        var activeHeaders = headers
        var activeCookieScope = cookieScope
        var triedHTTPFallback = false
        while true {
            if Task.isCancelled { throw BookSourceNetworkError.cancelled }
            let started = Date()
            do {
                let response = try await fetchOnce(urlString: activeURL,
                                                   method: normalizedMethod,
                                                   body: body,
                                                   bodyData: bodyData,
                                                   headers: activeHeaders,
                                                   charset: charset,
                                                   referer: referer,
                                                   timeout: timeout,
                                                   allowChallengeRetry: allowChallengeRetry,
                                                   cookieScope: activeCookieScope,
                                                   sourceName: sourceName,
                                                   decodeText: decodeText,
                                                   responseType: responseType)
                logCompletion(source: activeCookieScope, url: response.finalURL,
                              method: normalizedMethod, started: started,
                              response: response, retries: attempt, error: nil)
                return response
            } catch let error as BookSourceNetworkError {
                // 部分老书源把站点写成 https，但 HTTPS 端口已经失效、HTTP 仍可用。
                // 只在无请求体的 GET 上回退一次，并且那次不带 Cookie，避免把凭据降级明文发送；
                // 搜索 POST / 登录等有副作用的请求绝不自动降级。
                if !triedHTTPFallback, normalizedMethod == "GET",
                   body == nil, bodyData == nil,
                   case .tlsFailure = error,
                   let fallback = Self.httpFallbackURL(from: activeURL) {
                    triedHTTPFallback = true
                    activeURL = fallback
                    activeCookieScope = nil
                    activeHeaders = activeHeaders.filter { $0.key.lowercased() != "cookie" }
                    logRetry(source: cookieScope, urlString: fallback,
                             method: normalizedMethod, attempt: 0, delay: 0, error: error)
                    continue
                }
                let retryable = attempt < maxRetries && BookSourceRetryPolicy.canRetry(
                    error, method: normalizedMethod,
                    allowsUnsafeMethodRetry: allowUnsafeMethodRetry)
                if retryable, let delay = BookSourceRetryPolicy.delay(attempt: attempt + 1, error: error) {
                    attempt += 1
                    logRetry(source: cookieScope, urlString: activeURL,
                             method: normalizedMethod, attempt: attempt, delay: delay, error: error)
                    do {
                        try await BookSourceRetryGate.shared.sleep(seconds: delay)
                    } catch {
                        throw BookSourceNetworkError.cancelled
                    }
                    continue
                }
                logCompletion(source: cookieScope,
                              url: Self.makeURL(activeURL) ?? URL(fileURLWithPath: "/"),
                              method: normalizedMethod, started: started,
                              response: nil, retries: attempt, error: error)
                throw error
            } catch is CancellationError {
                throw BookSourceNetworkError.cancelled
            } catch {
                throw BookSourceNetworkError.transport(error.localizedDescription)
            }
        }
    }

    /// HTTPS 握手失败时给出同主机 HTTP 回退地址（仅用于无副作用的 GET）。
    static func httpFallbackURL(from raw: String) -> String? {
        guard var components = URLComponents(string: raw),
              components.scheme?.lowercased() == "https" else { return nil }
        components.scheme = "http"
        return components.url?.absoluteString
    }

    private func fetchOnce(urlString: String,
                           method: String,
                           body: String?,
                           bodyData: Data?,
                           headers: [String: String],
                           charset: String?,
                           referer: String?,
                           timeout: Int?,
                           allowChallengeRetry: Bool,
                           cookieScope: String?,
                           sourceName: String?,
                           decodeText: Bool,
                           responseType: String? = nil) async throws -> BookSourceResponse {
        let started = Date()
        guard let url = Self.makeURL(urlString) else {
            let invalid = NSError(
                domain: NSURLErrorDomain,
                code: NSURLErrorBadURL,
                userInfo: [NSLocalizedDescriptionKey: "无效的地址"])
            logDiagnostic(BookSourceNetworkErrorMapper.diagnostic(
                for: invalid,
                sourceName: sourceName,
                sourceURL: cookieScope,
                requestURL: urlString,
                method: method,
                channel: .urlSession,
                durationMs: Self.elapsedMilliseconds(since: started)))
            throw BookSourceNetworkError.invalidURL(urlString)
        }
        let httpMethod = method == "POST" ? "POST" : "GET"
        let initialRequest = makeRequest(url: url,
                                        method: httpMethod,
                                        body: body,
                                        bodyData: bodyData,
                                        headers: headers,
                                        charset: charset,
                                        referer: referer,
                                        timeout: timeout,
                                        cookieScope: cookieScope)
        let originalBody = initialRequest.httpBody
        var currentRequest = initialRequest
        var currentMethod = httpMethod
        var currentURL = url
        var currentHeaders = initialRequest.allHTTPHeaderFields ?? [:]
        var redirectChain: [BookSourceRedirectHop] = []
        do {
            while true {
                let delegate = BookSourceTaskDelegate()
                let (data, response) = try await session.data(for: currentRequest, delegate: delegate)
                if Task.isCancelled { throw BookSourceNetworkError.cancelled }
                let http = response as? HTTPURLResponse
                let responseHeaders = Self.headerDictionary(response)

                if let http, let redirectURL = delegate.redirectURL {
                    let fromURL = currentURL
                    _ = cookieStore.ingest(response: http, url: fromURL, scope: cookieScope)
                    guard redirectChain.count < BookSourceRedirectPolicy.maxRedirects else {
                        throw BookSourceNetworkError.redirectFailed(
                            "重定向次数超过 \(BookSourceRedirectPolicy.maxRedirects) 次")
                    }
                    var proposed = URLRequest(url: redirectURL)
                    proposed.httpMethod = currentMethod
                    proposed.httpBody = (currentMethod == "GET" || currentMethod == "HEAD")
                        ? nil : currentRequest.httpBody
                    BookSourceHTTPHeaderPolicy.apply(currentHeaders, to: &proposed)
                    proposed.timeoutInterval = currentRequest.timeoutInterval
                    proposed.httpShouldHandleCookies = false
                    var next = BookSourceRedirectPolicy.redirectedRequest(
                        from: http,
                        requested: proposed,
                        originalBody: originalBody,
                        fromURL: fromURL)
                    let nextURL = next.url ?? redirectURL
                    next.url = nextURL
                    let downgrade = fromURL.scheme?.lowercased() == "https"
                        && nextURL.scheme?.lowercased() == "http"
                    if !downgrade, let cookieScope,
                       let stored = cookieStore.cookieHeader(for: nextURL, scope: cookieScope).nilIfEmpty {
                        var nextHeaders = next.allHTTPHeaderFields ?? [:]
                        let explicit = BookSourceHTTPHeaderPolicy.value(named: "Cookie",
                                                                       in: nextHeaders)
                        if let merged = BookSourceHTTPHeaderPolicy.mergeCookieHeader(
                            existing: explicit, stored: stored) {
                            Self.setHeader("Cookie", value: merged, in: &nextHeaders)
                            BookSourceHTTPHeaderPolicy.apply(nextHeaders, to: &next)
                        }
                    }
                    redirectChain.append(BookSourceRedirectHop(
                        fromURL: fromURL.absoluteString,
                        toURL: nextURL.absoluteString,
                        statusCode: http.statusCode))
                    currentRequest = next
                    currentURL = nextURL
                    currentMethod = (next.httpMethod ?? currentMethod).uppercased()
                    currentHeaders = next.allHTTPHeaderFields ?? currentHeaders
                    continue
                }

                let finalURL = currentURL
                if let http {
                    _ = cookieStore.ingest(response: http, url: finalURL, scope: cookieScope)
                }
                if let http, !(200..<400).contains(http.statusCode) {
                    let errorText = decodeText
                        ? Self.decode(data, charset: charset, response: response)
                        : ""
                    let failure = BookSourceHTTPFailure(
                        statusCode: http.statusCode,
                        method: currentMethod,
                        url: url.absoluteString,
                        finalURL: finalURL.absoluteString,
                        contentType: Self.headerValue("Content-Type", in: responseHeaders),
                        category: BookSourceNetworkErrorMapper.statusCategory(
                            statusCode: http.statusCode,
                            headers: responseHeaders,
                            body: errorText),
                        retryAfterSeconds: BookSourceNetworkErrorMapper.retryAfterSeconds(
                            headers: responseHeaders),
                        redirectChain: redirectChain,
                        requestHeaders: BookSourceHTTPHeaderPolicy.redacted(currentHeaders),
                        responseHeaders: BookSourceHTTPHeaderPolicy.redacted(responseHeaders),
                        bodyExcerpt: BookSourceNetworkErrorMapper.bodyExcerpt(errorText),
                        responseBody: errorText)
                    throw BookSourceNetworkError.httpResponse(failure)
                }
                guard !data.isEmpty else { throw BookSourceNetworkError.emptyResponse }
                let decodedText = decodeText
                    ? Self.decode(data, charset: charset, response: response)
                    : ""

                // 部分站点先返回一段「设置 cookie 再 reload」的挑战页（中文站很常见）。
                // 按其脚本算出的 cookie 写入本书源 scope 后重试一次；不伪造登录凭证。
                if decodeText, allowChallengeRetry, let cookieScope,
                   Self.isCookieChallenge(decodedText),
                   let cookies = Self.solveCookieChallenge(decodedText, url: finalURL), !cookies.isEmpty {
                    let now = Date()
                    let stored = cookies.map { name, value in
                        WebCookie(name: name, value: value, domain: finalURL.host ?? "",
                                  path: "/", expires: now.addingTimeInterval(86_400),
                                  hostOnly: true)
                    }
                    cookieStore.store(stored, scope: cookieScope, now: now)
                    return try await fetchOnce(urlString: urlString, method: method, body: body,
                                               bodyData: bodyData, headers: headers,
                                               charset: charset, referer: referer,
                                               timeout: timeout, allowChallengeRetry: false,
                                               cookieScope: cookieScope, sourceName: sourceName,
                                               decodeText: decodeText,
                                               responseType: responseType)
                }

                let text = decodeText && responseType?.isEmpty == false
                    ? Self.hexEncodedString(data)
                    : decodedText
                return BookSourceResponse(data: data, text: text, finalURL: finalURL,
                                          statusCode: http?.statusCode ?? 200,
                                          headers: responseHeaders,
                                          redirectChain: redirectChain)
            }
        } catch let error as BookSourceNetworkError {
            throw error
        } catch is CancellationError {
            let cancelled = NSError(
                domain: NSURLErrorDomain,
                code: NSURLErrorCancelled,
                userInfo: [NSLocalizedDescriptionKey: "请求已取消"])
            logDiagnostic(BookSourceNetworkErrorMapper.diagnostic(
                for: cancelled,
                sourceName: sourceName,
                sourceURL: cookieScope,
                requestURL: urlString,
                method: method,
                channel: .urlSession,
                durationMs: Self.elapsedMilliseconds(since: started),
                redirectChain: redirectChain))
            throw BookSourceNetworkError.cancelled
        } catch let error as URLError {
            logDiagnostic(BookSourceNetworkErrorMapper.diagnostic(
                for: error,
                sourceName: sourceName,
                sourceURL: cookieScope,
                requestURL: urlString,
                method: method,
                channel: .urlSession,
                durationMs: Self.elapsedMilliseconds(since: started),
                redirectChain: redirectChain))
            throw BookSourceNetworkErrorMapper.map(error)
        } catch {
            logDiagnostic(BookSourceNetworkErrorMapper.diagnostic(
                for: error,
                sourceName: sourceName,
                sourceURL: cookieScope,
                requestURL: urlString,
                method: method,
                channel: .urlSession,
                durationMs: Self.elapsedMilliseconds(since: started),
                redirectChain: redirectChain))
            throw BookSourceNetworkError.transport(error.localizedDescription)
        }
    }

    private func makeRequest(url: URL,
                             method: String,
                             body: String?,
                             bodyData: Data?,
                             headers: [String: String],
                             charset: String?,
                             referer: String?,
                             timeout: Int?,
                             cookieScope: String?) -> URLRequest {
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.timeoutInterval = TimeInterval(max(1, timeout ?? BookSourceRuntime.shared.contentTimeout))

        var merged = BookSourceHTTPHeaderPolicy.merged(base: headers)
        if BookSourceHTTPHeaderPolicy.value(named: "User-Agent", in: merged) == nil {
            merged["User-Agent"] = Self.defaultUserAgent
        }
        if let referer = Self.refererHeaderValue(referer),
           BookSourceHTTPHeaderPolicy.value(named: "Referer", in: merged) == nil {
            merged["Referer"] = referer
        }
        if method == "POST" {
            if let bodyData {
                if BookSourceHTTPHeaderPolicy.value(named: "Content-Type", in: merged) == nil {
                    merged["Content-Type"] = "application/octet-stream"
                }
                request.httpBody = bodyData
            } else if let body {
                var contentType = BookSourceHTTPHeaderPolicy.value(named: "Content-Type", in: merged)
                if contentType == nil {
                    let suffix = charset.map { "; charset=\($0)" } ?? ""
                    contentType = "application/x-www-form-urlencoded\(suffix)"
                    merged["Content-Type"] = contentType
                }
                request.httpBody = Self.encodedBody(body, contentType: contentType, charset: charset)
            }
        }
        if let cookieScope {
            let explicit = BookSourceHTTPHeaderPolicy.value(named: "Cookie", in: merged)
            let stored = cookieStore.cookieHeader(for: url, scope: cookieScope)
            if let cookie = BookSourceHTTPHeaderPolicy.mergeCookieHeader(existing: explicit, stored: stored) {
                Self.setHeader("Cookie", value: cookie, in: &merged)
            }
        }
        let sanitized = BookSourceHTTPHeaderPolicy.sanitizedForRequest(merged)
        for (key, value) in sanitized {
            request.setValue(value, forHTTPHeaderField: key)
        }
        request.httpShouldHandleCookies = false
        return request
    }

    static func setHeader(_ name: String, value: String?, in headers: inout [String: String]) {
        let lower = name.lowercased()
        for key in Array(headers.keys) where key.lowercased() == lower {
            headers.removeValue(forKey: key)
        }
        if let value, !value.isEmpty {
            headers[name] = value
        }
    }

    static func headerDictionary(_ response: URLResponse?) -> [String: String] {
        guard let response = response as? HTTPURLResponse else { return [:] }
        return response.allHeaderFields.reduce(into: [:]) { result, pair in
            if let key = pair.key as? String, let value = pair.value as? String {
                result[key] = value
            }
        }
    }

    /// 重试只覆盖瞬时故障；无效地址、取消、解码失败和明确的 4xx 不重试。
    static func shouldRetry(_ error: BookSourceNetworkError) -> Bool {
        BookSourceRetryPolicy.canRetry(error)
    }

    // MARK: - 请求诊断

    private func logRetry(source: String?,
                          urlString: String,
                          method: String,
                          attempt: Int,
                          delay: TimeInterval,
                          error: BookSourceNetworkError) {
        let safeSource = source.flatMap { URL(string: $0)?.host } ?? "-"
        let safeURL = Self.logSafeURL(Self.makeURL(urlString))
        logger.debug("[BookSourceRequest] source=\(safeSource, privacy: .public) requestURL=\(safeURL, privacy: .public) method=\(method, privacy: .public) retry=\(attempt, privacy: .public) delay=\(String(format: "%.2f", delay), privacy: .public) error=\(Self.errorCategory(error), privacy: .public)")
    }

    private func logCompletion(source: String?,
                               url: URL,
                               method: String,
                               started: Date,
                               response: BookSourceResponse?,
                               retries: Int,
                               error: BookSourceNetworkError?) {
        let safeSource = source.flatMap { URL(string: $0)?.host } ?? "-"
        let duration = Int(Date().timeIntervalSince(started) * 1000)
        let status = response?.statusCode ?? error?.statusCode ?? 0
        let redirects = response?.redirectChain.count ?? error?.httpFailure?.redirectChain.count ?? 0
        let result = error == nil ? "success" : "failure"
        let category = error.map(Self.errorCategory) ?? "none"
        logger.debug("[BookSourceRequest] source=\(safeSource, privacy: .public) requestURL=\(Self.logSafeURL(url), privacy: .public) method=\(method, privacy: .public) durationMs=\(duration, privacy: .public) status=\(status, privacy: .public) redirects=\(redirects, privacy: .public) cookieScope=\(source == nil ? "none" : "isolated", privacy: .public) retry=\(retries, privacy: .public) error=\(category, privacy: .public) result=\(result, privacy: .public)")
    }

    private func logDiagnostic(_ diagnostic: BookSourceNetworkDiagnostic) {
        logger.error("[BookSourceRequest] \(diagnostic.logSummary, privacy: .public)")
    }

    private static func elapsedMilliseconds(since started: Date) -> Int {
        max(0, Int(Date().timeIntervalSince(started) * 1000))
    }

    private static func logSafeURL(_ url: URL?) -> String {
        guard let url else { return "-" }
        return BookSourceURLSanitizer.safe(url)
    }

    private static func errorCategory(_ error: BookSourceNetworkError) -> String {
        switch error {
        case .invalidURL: return "invalidURL"
        case .httpStatus(let code): return "http\(code)"
        case .httpResponse(let failure): return "http\(failure.statusCode).\(failure.category.rawValue)"
        case .emptyResponse: return "emptyResponse"
        case .decodingFailed: return "decodingFailed"
        case .transport: return "transport"
        case .timeout: return "timeout"
        case .cancelled: return "cancelled"
        case .dnsFailure: return "dns"
        case .tlsFailure: return "tls"
        case .connectionLost: return "connectionLost"
        case .cannotConnect: return "cannotConnect"
        case .offline: return "offline"
        case .redirectFailed: return "redirect"
        }
    }

    // MARK: - Cookie 挑战页

    /// 判断是否是「设置 cookie 后 reload」的挑战页。
    static func isCookieChallenge(_ html: String) -> Bool {
        guard html.utf8.count < 4000 else { return false }
        let lower = html.lowercased()
        return lower.contains("document.cookie") && lower.contains("location.reload")
    }

    /// 执行页面自带的 cookie 脚本，取出要写入的键值。
    ///
    /// 只做「把站点自己的脚本文本跑一遍」这件事，不构造任何伪造凭据，
    /// 也不绕过登录状态；算不出来就返回 nil，由上层按站点拦截处理。
    static func solveCookieChallenge(_ html: String, url: URL) -> [String: String]? {
        guard let scriptStart = html.range(of: "<script>"),
              let scriptEnd = html.range(of: "</script>", range: scriptStart.upperBound..<html.endIndex) else {
            return nil
        }
        let code = String(html[scriptStart.upperBound..<scriptEnd.lowerBound])
        guard let js = JSContext() else { return nil }

        // 用一个最小的 document/location 垫片承接脚本写入的 cookie，
        // 不能按 `;` 正则切分——cookie 值本身常带 `; expires=` 这类属性。
        js.evaluateScript("""
        var __cookies = [];
        var __body = { innerHTML: '' };
        var document = { body: __body, cookie: '' };
        Object.defineProperty(document, 'cookie', {
            get: function () { return __cookies.join('; '); },
            set: function (v) { __cookies.push(String(v)); }
        });
        var location = { reload: function () {}, href: '', replace: function () {} };
        var window = this;
        """)
        js.evaluateScript(code)

        guard let raw = js.objectForKeyedSubscript("__cookies")?.toArray() as? [String] else { return nil }
        var cookies: [String: String] = [:]
        for item in raw {
            // 一条 Set-Cookie 形如 `name=value; expires=...; path=/`，只取第一段。
            let head = item.components(separatedBy: ";").first ?? item
            guard let equals = head.firstIndex(of: "=") else { continue }
            let name = String(head[..<equals]).trimmingCharacters(in: .whitespaces)
            let value = String(head[head.index(after: equals)...]).trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty, !value.isEmpty else { continue }
            cookies[name] = value
        }
        return cookies.isEmpty ? nil : cookies
    }

    static func store(cookies: [String: String],
                      url: URL,
                      scope: String? = nil,
                      store: BookSourceCookieStore = .shared) {
        guard let host = url.host else { return }
        let now = Date()
        let modeled = cookies.map { name, value in
            WebCookie(name: name, value: value, domain: host, path: "/",
                      expires: now.addingTimeInterval(86_400), hostOnly: true)
        }
        store.store(modeled, scope: scope ?? "host:" + host, now: now)
    }

    /// 同步请求（供 JS 的 `java.ajax` 使用，必须在后台线程调用）。
    func fetchSync(urlString: String,
                   headers: [String: String] = [:],
                   charset: String? = nil,
                   cookieScope: String? = nil,
                   retry: Int? = nil) throws -> String {
        try fetchSyncResponse(urlString: urlString,
                              headers: headers,
                              charset: charset,
                              retry: retry,
                              cookieScope: cookieScope).text
    }

    /// 同步请求并返回完整响应（`java.get/post` 需要状态码与正文）。
    func fetchSyncResponse(urlString: String,
                           method: String = "GET",
                           body: String? = nil,
                           bodyData: Data? = nil,
                           headers: [String: String] = [:],
                           charset: String? = nil,
                           referer: String? = nil,
                           retry: Int? = nil,
                           timeout: Int? = nil,
                           cookieScope: String? = nil,
                           sourceName: String? = nil,
                           allowUnsafeMethodRetry: Bool = false,
                           responseType: String? = nil) throws -> BookSourceResponse {
        let box = BookSourceSyncResultBox()
        let semaphore = DispatchSemaphore(value: 0)
        let task = Task.detached {
            do {
                let response = try await BookSourceNetwork.shared.fetch(urlString: urlString,
                                                                        method: method,
                                                                        body: body,
                                                                        bodyData: bodyData,
                                                                        headers: headers,
                                                                        charset: charset,
                                                                        referer: referer,
                                                                        timeout: timeout,
                                                                        retry: retry,
                                                                        cookieScope: cookieScope,
                                                                        sourceName: sourceName,
                                                                        allowUnsafeMethodRetry: allowUnsafeMethodRetry,
                                                                        responseType: responseType)
                box.store(.success(response))
            } catch {
                box.store(.failure(error))
            }
            semaphore.signal()
        }
        // 必须带超时：JS 里的 java.ajax 是同步调用的，站点无响应时不能把执行线程永久挂住。
        // JS 里的同步请求比普通请求多给 5 秒余量，但同样受「超时时间」设置支配。
        let syncTimeout = TimeInterval(max(BookSourceRuntime.shared.searchTimeout,
                                           BookSourceRuntime.shared.contentTimeout)) + 5
        if semaphore.wait(timeout: .now() + syncTimeout) == .timedOut {
            task.cancel()
            throw BookSourceNetworkError.timeout
        }
        switch box.result() {
        case .success(let response): return response
        case .failure(let error): throw error
        case .none: throw BookSourceNetworkError.transport("请求未完成")
        }
    }

    // MARK: - URL / 编码

    /// 阅读 3.0 在请求选项带 `type` 时，把原始响应字节转成十六进制字符串交给规则。
    static func hexEncodedString(_ data: Data) -> String {
        let digits = Array("0123456789abcdef".utf8)
        var output = [UInt8]()
        output.reserveCapacity(data.count * 2)
        for byte in data {
            output.append(digits[Int(byte >> 4)])
            output.append(digits[Int(byte & 0x0f)])
        }
        return String(decoding: output, as: UTF8.self)
    }

    /// 请求头合并：名称大小写不敏感，后者覆盖前者，最终只保留一个同名头。
    static func mergeHeaders(base: [String: String],
                             override extra: [String: String] = [:]) -> [String: String] {
        var result: [String: String] = [:]
        var originalKeyByLower: [String: String] = [:]
        func apply(_ key: String, _ value: String) {
            let lower = key.lowercased()
            if let previous = originalKeyByLower[lower] {
                result.removeValue(forKey: previous)
            }
            originalKeyByLower[lower] = key
            result[key] = value
        }
        for (key, value) in base { apply(key, value) }
        for (key, value) in extra { apply(key, value) }
        return result
    }

    static func headerValue(_ name: String, in headers: [String: String]) -> String? {
        let target = name.lowercased()
        return headers.first { $0.key.lowercased() == target }?.value
    }

    /// 表单体按 `application/x-www-form-urlencoded` 编码；JSON / XML 等原样按字符集转字节。
    static func encodedBody(_ body: String,
                            contentType: String?,
                            charset: String?) -> Data? {
        let effectiveCharset = charset ?? charsetFromContentType(contentType)
        let encoding = encoding(forName: effectiveCharset)
        let type = (contentType ?? "application/x-www-form-urlencoded").lowercased()
        if type.contains("application/x-www-form-urlencoded") {
            return percentEncodedForm(body, encoding: encoding)
        }
        return body.data(using: encoding) ?? body.data(using: .utf8)
    }

    /// 从 `Content-Type: ...; charset=gbk` 中取字符集。
    static func charsetFromContentType(_ contentType: String?) -> String? {
        guard let contentType else { return nil }
        for part in contentType.components(separatedBy: ";").dropFirst() {
            let trimmed = part.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.lowercased().hasPrefix("charset=") else { continue }
            let value = String(trimmed.dropFirst("charset=".count))
                .trimmingCharacters(in: CharacterSet(charactersIn: " \t\r\n\"'"))
            if !value.isEmpty { return value }
        }
        return nil
    }

    /// 从 HTML `<meta charset>` / `http-equiv` / XML 声明中识别编码。
    static func sniffHTMLCharset(_ data: Data) -> String? {
        let prefix = String(decoding: data.prefix(16_384), as: UTF8.self)
        let patterns = [
            #"<meta\b[^>]*?charset\s*=\s*["']?\s*([A-Za-z0-9._-]+)"#,
            #"<\?xml\b[^>]*?encoding\s*=\s*["']([A-Za-z0-9._-]+)["']"#
        ]
        let range = NSRange(location: 0, length: (prefix as NSString).length)
        for pattern in patterns {
            guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
                  let match = regex.firstMatch(in: prefix, options: [], range: range),
                  match.numberOfRanges > 1,
                  let valueRange = Range(match.range(at: 1), in: prefix) else {
                continue
            }
            let name = String(prefix[valueRange])
                .trimmingCharacters(in: CharacterSet(charactersIn: " \t\r\n\"'"))
            if !name.isEmpty { return name }
        }
        return nil
    }

    /// 解析 RFC 2397 `data:` URL（明文、percent-encoded、base64）。
    static func decodeDataURL(_ raw: String) -> DecodedDataURL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.lowercased().hasPrefix("data:") else { return nil }
        let remainder = String(trimmed.dropFirst(5))
        guard let comma = remainder.firstIndex(of: ",") else { return nil }
        let metadata = String(remainder[..<comma])
        let payload = String(remainder[remainder.index(after: comma)...])
        let parts = metadata.split(separator: ";", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        let mimeType = parts.first.flatMap { $0.isEmpty ? nil : $0 } ?? "text/plain"
        var charset: String?
        var isBase64 = false
        for part in parts.dropFirst() {
            let lower = part.lowercased()
            if lower == "base64" {
                isBase64 = true
            } else if lower.hasPrefix("charset=") {
                charset = String(part.dropFirst("charset=".count))
                    .trimmingCharacters(in: CharacterSet(charactersIn: " \t\r\n\"'"))
            }
        }

        let decodedBytes = percentDecodeDataPayload(payload)
        let data: Data
        if isBase64 {
            let base64 = String(decoding: decodedBytes, as: UTF8.self)
            guard let decoded = Data(base64Encoded: base64,
                                     options: [.ignoreUnknownCharacters]) else {
                return nil
            }
            data = decoded
        } else {
            data = Data(decodedBytes)
        }
        let effectiveCharset = charset ?? sniffHTMLCharset(data)
        let text = decode(data, charset: effectiveCharset, response: nil)
        return DecodedDataURL(data: data, text: text, mimeType: mimeType, charset: charset)
    }

    private static func percentDecodeDataPayload(_ payload: String) -> [UInt8] {
        let bytes = Array(payload.utf8)
        var output: [UInt8] = []
        var index = 0
        while index < bytes.count {
            if bytes[index] == 0x25, index + 2 < bytes.count,
               let high = hexValue(bytes[index + 1]),
               let low = hexValue(bytes[index + 2]) {
                output.append((high << 4) | low)
                index += 3
            } else {
                output.append(bytes[index])
                index += 1
            }
        }
        return output
    }

    private static func hexValue(_ byte: UInt8) -> UInt8? {
        switch byte {
        case 48...57: return byte - 48
        case 65...70: return byte - 55
        case 97...102: return byte - 87
        default: return nil
        }
    }

    private static func percentEncodedDataURL(_ raw: String) -> String? {
        let allowed = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~:/?[]@!$&'()*+,;=%".utf8)
        var output = ""
        for byte in raw.utf8 {
            if allowed.contains(byte) {
                output.append(Character(UnicodeScalar(byte)))
            } else {
                output += String(format: "%%%02X", byte)
            }
        }
        return output
    }

    /// 兼容带反斜杠的复制文本（`https\://host\/path`），但只在确实不是合法 URL 时处理。
    static func makeURL(_ raw: String) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.lowercased().hasPrefix("data:") {
            guard let encoded = percentEncodedDataURL(trimmed),
                  let url = URL(string: encoded), url.scheme?.lowercased() == "data" else {
                return nil
            }
            return url
        }
        if let url = URL(string: trimmed), url.scheme != nil {
            return BookSourceURLValidator.validated(url)
        }
        let unescaped = unescapeMarkdown(trimmed)
        if unescaped != trimmed, let url = URL(string: unescaped), url.scheme != nil {
            return BookSourceURLValidator.validated(url)
        }
        // 没有 scheme 时按相对地址补全，交由调用方拼接。
        return nil
    }

    static func refererHeaderValue(_ raw: String?) -> String? {
        guard let raw, let url = makeURL(raw) else { return nil }
        let scheme = url.scheme?.lowercased() ?? ""
        guard scheme == "http" || scheme == "https" else { return nil }
        return url.absoluteString
    }

    /// 仅去掉 Markdown 转义形式（`\:` `\/` `\.` `\?` `\=`），不动其它反斜杠，避免破坏参数内容。
    static func unescapeMarkdown(_ text: String) -> String {
        var result = ""
        var iterator = text.makeIterator()
        while let ch = iterator.next() {
            if ch == "\\" {
                if let next = iterator.next() {
                    if ":/ .?=&".contains(next) {
                        result.append(next)
                    } else {
                        result.append(ch)
                        result.append(next)
                    }
                } else {
                    result.append(ch)
                }
            } else {
                result.append(ch)
            }
        }
        return result
    }

    static func resolve(_ path: String, base: URL) -> String {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        if trimmed.lowercased().hasPrefix("data:") {
            return makeURL(trimmed)?.absoluteString ?? ""
        }
        if let absolute = makeURL(trimmed) { return absolute.absoluteString }
        if trimmed.hasPrefix("//") {
            let scheme = base.scheme ?? "https"
            return makeURL(scheme + ":" + trimmed)?.absoluteString ?? ""
        }
        return URL(string: trimmed, relativeTo: base)
            .flatMap(BookSourceURLValidator.validated)?.absoluteString ?? ""
    }

    static func decode(_ data: Data, charset: String?, response: URLResponse?) -> String {
        if let charset, let text = decode(data, encodingName: charset) { return text }
        if let response = response as? HTTPURLResponse,
           let name = response.textEncodingName,
           let text = decode(data, encodingName: name) {
            return text
        }
        if let sniffed = sniffHTMLCharset(data),
           let text = decode(data, encodingName: sniffed) {
            return text
        }
        // 优先 UTF-8，失败后按常见中文编码回退。
        if let text = String(data: data, encoding: .utf8) { return text }
        if let text = decode(data, encodingName: "gb18030") { return text }
        return String(decoding: data, as: UTF8.self)
    }

    /// 表单体百分号编码：按目标字符集编码字节后再转义，保留 `&` `=` 分隔符。
    static func percentEncodedForm(_ body: String, encoding: String.Encoding) -> Data? {
        var output = ""
        for pair in body.components(separatedBy: "&") {
            if !output.isEmpty { output += "&" }
            let parts = pair.components(separatedBy: "=")
            var converted: [String] = []
            for part in parts {
                let data = part.data(using: encoding) ?? Data(part.utf8)
                var encoded = ""
                let bytes = Array(data)
                var index = 0
                while index < bytes.count {
                    let byte = bytes[index]
                    if byte == 0x25, index + 2 < bytes.count,
                       let high = hexValue(bytes[index + 1]),
                       let low = hexValue(bytes[index + 2]) {
                        encoded += String(format: "%%%02X", (high << 4) | low)
                        index += 3
                        continue
                    }
                    let scalar = Character(UnicodeScalar(byte))
                    if byte < 128, scalar.isLetter || scalar.isNumber
                        || "-._~*".contains(scalar) {
                        encoded.append(scalar)
                    } else if byte == 32 {
                        encoded += "+"
                    } else {
                        encoded += String(format: "%%%02X", byte)
                    }
                    index += 1
                }
                converted.append(encoded)
            }
            output += converted.joined(separator: "=")
        }
        return output.data(using: .utf8)
    }

    static func encoding(forName name: String?) -> String.Encoding {
        guard let name else { return .utf8 }
        let lower = name.lowercased()
        switch lower {
        case "gb2312", "gbk", "gb18030", "gb_2312-80":
            let cf = CFStringConvertEncodingToNSStringEncoding(
                CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue))
            return String.Encoding(rawValue: cf)
        case "big5", "big-5":
            let cf = CFStringConvertEncodingToNSStringEncoding(
                CFStringEncoding(CFStringEncodings.big5.rawValue))
            return String.Encoding(rawValue: cf)
        default:
            return .utf8
        }
    }

    static func decode(_ data: Data, encodingName: String) -> String? {
        let name = encodingName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let cfEncoding: CFStringEncoding
        switch name {
        case "gb2312", "gbk", "gb18030", "gb_2312-80":
            cfEncoding = CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)
        case "big5", "big-5":
            cfEncoding = CFStringEncoding(CFStringEncodings.big5.rawValue)
        case "utf-8", "utf8":
            return String(data: data, encoding: .utf8)
        case "unicode", "utf-16", "utf16":
            return String(data: data, encoding: .utf16)
        case "iso-8859-1", "latin1":
            return String(data: data, encoding: .isoLatin1)
        default:
            return String(data: data, encoding: .utf8)
        }
        let encoding = CFStringConvertEncodingToNSStringEncoding(cfEncoding)
        return String(data: data, encoding: String.Encoding(rawValue: encoding))
    }
}

private final class BookSourceSyncResultBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Result<BookSourceResponse, Error>?

    func store(_ result: Result<BookSourceResponse, Error>) {
        lock.lock()
        value = result
        lock.unlock()
    }

    func result() -> Result<BookSourceResponse, Error>? {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}

/// 单次 URLSession 任务的重定向拦截器。
///
/// 重定向由 `fetchOnce` 逐跳手动发起，以保证方法/请求体转换、跨域请求头净化
/// 和完整重定向链。这里只负责记录 URLSession 解析出的下一跳地址，并立即拒绝
/// 系统自动跟随，避免系统把原始 Cookie / Authorization 合并回跳转请求。
private final class BookSourceTaskDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var storedRedirectURL: URL?

    var redirectURL: URL? {
        lock.lock()
        defer { lock.unlock() }
        return storedRedirectURL
    }

    func urlSession(_ session: URLSession,
                    task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        let target = request.url ?? response.url.flatMap { responseURL -> URL? in
            guard let location = response.value(forHTTPHeaderField: "Location") else { return nil }
            return URL(string: location, relativeTo: responseURL)?.absoluteURL
        }
        lock.lock()
        storedRedirectURL = target
        lock.unlock()
        completionHandler(nil)
    }
}

private extension String {
    var nilIfEmpty: String? {
        isEmpty ? nil : self
    }
}
