import Foundation
import os

/// 一次重定向跳转。用于诊断与回归测试，不包含请求头或 Cookie 原文。
struct BookSourceRedirectHop: Equatable, Codable, Sendable {
    let fromURL: String
    let toURL: String
    let statusCode: Int
}

/// 请求实际经过的通道。
enum BookSourceRequestChannel: String, Codable, Sendable {
    case urlSession = "URLSession"
    case webView = "WKWebView"
}

/// 结构化网络诊断。只保存定位问题所需的元数据，不包含请求头、Cookie 或令牌。
///
/// `actualRequestURL` 保留实际请求地址；写入日志时统一经过 `BookSourceURLSanitizer`
/// 去除 userinfo 与查询参数值，避免把签名/令牌打进普通日志。
struct BookSourceNetworkDiagnostic: Codable, Equatable, Sendable {
    let sourceName: String?
    let sourceURL: String?
    let actualRequestURL: String
    let requestMethod: String
    let requestChannel: BookSourceRequestChannel
    let errorDomain: String?
    let errorCode: Int?
    let localizedDescription: String
    let underlyingError: String?
    let failingURL: String?
    let httpStatus: Int?
    let finalURL: String?
    let redirectChain: [BookSourceRedirectHop]
    let tlsHandshakeCompleted: Bool?
    let durationMs: Int
    let isDNSFailure: Bool
    let isTimeout: Bool
    let isCertificateFailure: Bool
    let isTLSFailure: Bool
    let failureStage: String
    let navigationPhase: String?
    let navigationResponseStatus: Int?
    let redirectedURL: String?

    init(sourceName: String? = nil,
         sourceURL: String? = nil,
         actualRequestURL: String,
         requestMethod: String,
         requestChannel: BookSourceRequestChannel,
         errorDomain: String? = nil,
         errorCode: Int? = nil,
         localizedDescription: String = "",
         underlyingError: String? = nil,
         failingURL: String? = nil,
         httpStatus: Int? = nil,
         finalURL: String? = nil,
         redirectChain: [BookSourceRedirectHop] = [],
         tlsHandshakeCompleted: Bool? = nil,
         durationMs: Int = 0,
         isDNSFailure: Bool = false,
         isTimeout: Bool = false,
         isCertificateFailure: Bool = false,
         isTLSFailure: Bool = false,
         failureStage: String = "unknown",
         navigationPhase: String? = nil,
         navigationResponseStatus: Int? = nil,
         redirectedURL: String? = nil) {
        self.sourceName = sourceName
        self.sourceURL = sourceURL
        self.actualRequestURL = actualRequestURL
        self.requestMethod = requestMethod
        self.requestChannel = requestChannel
        self.errorDomain = errorDomain
        self.errorCode = errorCode
        self.localizedDescription = localizedDescription
        self.underlyingError = underlyingError
        self.failingURL = failingURL
        self.httpStatus = httpStatus
        self.finalURL = finalURL
        self.redirectChain = redirectChain
        self.tlsHandshakeCompleted = tlsHandshakeCompleted
        self.durationMs = durationMs
        self.isDNSFailure = isDNSFailure
        self.isTimeout = isTimeout
        self.isCertificateFailure = isCertificateFailure
        self.isTLSFailure = isTLSFailure
        self.failureStage = failureStage
        self.navigationPhase = navigationPhase
        self.navigationResponseStatus = navigationResponseStatus
        self.redirectedURL = redirectedURL
    }

    /// 单行日志摘要。URL 与错误信息均已脱敏，不输出 Cookie / Authorization / Token。
    var logSummary: String {
        var parts: [String] = [
            "channel=\(requestChannel.rawValue)",
            "source=\(sourceName ?? "-")",
            "sourceURL=\(BookSourceURLSanitizer.safe(sourceURL))",
            "requestURL=\(BookSourceURLSanitizer.safe(actualRequestURL))",
            "method=\(requestMethod)",
            "durationMs=\(durationMs)",
            "stage=\(failureStage)"
        ]
        if let errorDomain, let errorCode {
            parts.append("error=\(errorDomain) \(errorCode)")
        }
        if !localizedDescription.isEmpty {
            parts.append("message=\(localizedDescription)")
        }
        if let underlyingError, !underlyingError.isEmpty {
            parts.append("underlying=\(underlyingError)")
        }
        if let failingURL {
            parts.append("failingURL=\(BookSourceURLSanitizer.safe(failingURL))")
        }
        if let httpStatus {
            parts.append("http=\(httpStatus)")
        }
        if let finalURL {
            parts.append("finalURL=\(BookSourceURLSanitizer.safe(finalURL))")
        }
        if !redirectChain.isEmpty {
            let hops = redirectChain.map {
                "\($0.statusCode):\(BookSourceURLSanitizer.safe($0.fromURL))->\(BookSourceURLSanitizer.safe($0.toURL))"
            }.joined(separator: ",")
            parts.append("redirects=\(hops)")
        }
        if let tlsHandshakeCompleted {
            parts.append("tlsHandshake=\(tlsHandshakeCompleted ? "completed" : "failed")")
        }
        if isDNSFailure { parts.append("dnsFailure=true") }
        if isTimeout { parts.append("timeout=true") }
        if isCertificateFailure { parts.append("certificateFailure=true") }
        if isTLSFailure { parts.append("tlsFailure=true") }
        if let navigationPhase { parts.append("navigationPhase=\(navigationPhase)") }
        if let navigationResponseStatus { parts.append("navigationResponse=\(navigationResponseStatus)") }
        if let redirectedURL {
            parts.append("redirectedURL=\(BookSourceURLSanitizer.safe(redirectedURL))")
        }
        return parts.joined(separator: " | ")
    }
}

/// 日志 URL 脱敏：移除 userinfo，并把查询参数值替换为 `<redacted>`。
enum BookSourceURLSanitizer {
    static func safe(_ raw: String?) -> String {
        guard let raw, !raw.isEmpty else { return "-" }
        guard let url = URL(string: raw) else { return "<invalid>" }
        return safe(url)
    }

    static func safe(_ url: URL) -> String {
        if url.scheme?.lowercased() == "data" { return "data:<redacted>" }
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return "<invalid>"
        }
        components.user = nil
        components.password = nil
        if let items = components.queryItems {
            components.queryItems = items.map {
                URLQueryItem(name: $0.name, value: "<redacted>")
            }
        }
        return components.string ?? "<invalid>"
    }
}

/// 严格的主机名校验。
///
/// Foundation 会对主机名做 IDNA 转换，书源配置里的中文备注可能被静默编码成
/// 含 `(` `)` `+` 的“合法”URL（例如 `example.com（备注）`），随后 URLSession
/// 才在 TLS 阶段报 `-1200`。这里在进入网络层前拒绝这类无效主机名，让问题回到
/// URL 解析阶段，而不是伪装成服务器证书/TLS 故障。
enum BookSourceURLValidator {
    static func validated(_ url: URL) -> URL? {
        guard let scheme = url.scheme?.lowercased(), !scheme.isEmpty else { return nil }
        if scheme == "http" || scheme == "https" {
            guard let host = url.host, isValidHost(host) else { return nil }
        }
        return url
    }

    static func isValidHost(_ host: String) -> Bool {
        guard !host.isEmpty else { return false }
        // IPv6 字面量由 Foundation 解析时完成语法校验；URL.host 可能带也可能不带方括号。
        if host.contains(":") {
            let inner: String
            if host.hasPrefix("[") && host.hasSuffix("]") {
                inner = String(host.dropFirst().dropLast())
            } else {
                inner = host
            }
            guard !inner.isEmpty, inner.contains(":") else { return false }
            let allowed = CharacterSet(
                charactersIn: "0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ:._%-")
            return inner.unicodeScalars.allSatisfy { allowed.contains($0) }
        }
        var name = host
        if name.hasSuffix(".") { name.removeLast() }
        guard !name.isEmpty, name.utf8.count <= 253 else { return false }

        // IPv4 必须四段、每段 0...255，避免 999.1.1.1 之类被当成域名继续请求。
        if name.unicodeScalars.allSatisfy({ ($0.value >= 48 && $0.value <= 57) || $0 == "." }) {
            let parts = name.split(separator: ".", omittingEmptySubsequences: false)
            guard parts.count == 4 else { return false }
            return parts.allSatisfy { part in
                guard let value = Int(part), String(value) == String(part) else { return false }
                return (0...255).contains(value)
            }
        }

        let labels = name.split(separator: ".", omittingEmptySubsequences: false)
        guard !labels.isEmpty else { return false }
        for label in labels {
            guard !label.isEmpty, label.utf8.count <= 63 else { return false }
            guard label.first != "-", label.last != "-" else { return false }
            for byte in label.utf8 {
                let isLetter = (byte >= 65 && byte <= 90) || (byte >= 97 && byte <= 122)
                let isDigit = byte >= 48 && byte <= 57
                let isHyphenOrUnderscore = byte == 45 || byte == 95
                guard isLetter || isDigit || isHyphenOrUnderscore else { return false }
            }
        }
        return true
    }
}

/// HTTP 失败的业务分类。网络层只负责识别，不替调用方决定是否提示登录或限流。
enum BookSourceHTTPFailureCategory: String, Codable, Sendable {
    case authentication
    case forbidden
    case challenge
    case rateLimited
    case serverError
    case clientError
    case redirect
}

/// 普通 HTTP 请求返回后，是否需要再走一次真实网页渲染。
enum BookSourceBrowserLoadRequirement: Equatable, Sendable {
    case none
    case challenge
    case javascriptProbe

    var needsBrowser: Bool { self != .none }
}

/// 403 的子归因。只有明确命中 Cloudflare 挑战特征时才归为 `.cloudflareChallenge`，
/// 其余普通权限拒绝、登录失效、IP 限制和 WAF 拦截分别保留，不能一概当成 CF。
enum BookSourceForbiddenReason: String, Codable, Sendable {
    case cloudflareChallenge
    case loginRequired
    case ipRestricted
    case waf
    case permissionDenied
}

/// 站点挑战页识别。只读取响应头与正文特征，不执行或绕过挑战。
enum BookSourceChallengeDetector {
    /// 只接受明确的挑战信号，避免把 Cloudflare 的普通 5xx / 限流页冒充验证页。
    static func hasExplicitChallenge(headers: [String: String], body: String) -> Bool {
        let mitigated = BookSourceHTTPHeaderPolicy.value(named: "cf-mitigated", in: headers)?
            .lowercased() ?? ""
        if mitigated.contains("challenge") { return true }

        let lower = body.lowercased()
        let strongMarkers = [
            "cf-chl", "__cf_chl", "/cdn-cgi/challenge-platform",
            "cf-browser-verification", "just a moment...",
            "attention required! | cloudflare",
            "checking your browser before accessing"
        ]
        return strongMarkers.contains(where: { lower.contains($0) })
    }

    static func isCloudflare(headers: [String: String], body: String) -> Bool {
        if hasExplicitChallenge(headers: headers, body: body) { return true }

        let lower = body.lowercased()
        let server = BookSourceHTTPHeaderPolicy.value(named: "Server", in: headers)?
            .lowercased() ?? ""
        return server.contains("cloudflare")
            && (lower.contains("challenge-platform") || lower.contains("cloudflare"))
    }

    /// 判断一次 URLSession 响应是否只是验证页 / 浏览器探测页。
    ///
    /// 这里只依据响应特征，不识别站点域名，也不构造或伪造任何凭据。
    static func browserLoadRequirement(statusCode: Int?,
                                       headers: [String: String],
                                       body: String) -> BookSourceBrowserLoadRequirement {
        if hasExplicitChallenge(headers: headers, body: body) {
            return .challenge
        }
        if isJavaScriptProbe(body) {
            return .javascriptProbe
        }
        return .none
    }

    /// 渲染后再次检查最终页面：此时脚本已经执行，应优先看标题和可见正文，
    /// 不能把正常页面里的安全脚本标签误认成仍在挑战中。
    static func browserLoadRequirement(statusCode: Int?,
                                       headers: [String: String],
                                       html: String,
                                       title: String?,
                                       visibleText: String?,
                                       url: String?) -> BookSourceBrowserLoadRequirement {
        if SourceBrowserChallengeDetector.challengeState(
            url: url, title: title, body: visibleText) != .none {
            return .challenge
        }
        if isJavaScriptProbe(html) {
            return .javascriptProbe
        }
        return .none
    }

    /// 空壳页面先由页面脚本设置 Cookie / 请求探测脚本，再跳转到真正内容。
    /// 阅读规则拿到的只是空壳，必须交给 WebKit 执行页面自己的脚本。
    static func isJavaScriptProbe(_ body: String) -> Bool {
        guard !body.isEmpty, body.utf8.count <= 32_768 else { return false }
        let lower = body.lowercased()
        guard lower.contains("<script") else { return false }
        let compact = lower.components(separatedBy: .whitespacesAndNewlines).joined()
        let markers = [
            "probe.js", "document.cookie", "location.reload",
            "location.replace", "location.href=", "window.location=",
            "onloadturnstilecallback"
        ]
        guard markers.contains(where: { compact.contains($0) }) else { return false }
        let visible = HTMLDocument.parse(body).root.jsoupText
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return visible.count <= 120
    }

    static func forbiddenReason(headers: [String: String], body: String) -> BookSourceForbiddenReason {
        if isCloudflare(headers: headers, body: body) { return .cloudflareChallenge }
        let lower = body.lowercased()
        let loginMarkers = [
            "login required", "session expired", "sign in to continue",
            "请先登录", "请登录", "登录已失效", "登录后"
        ]
        if loginMarkers.contains(where: { lower.contains($0) }) { return .loginRequired }

        let ipMarkers = [
            "ip has been blocked", "your ip", "ip address", "地区限制",
            "region blocked", "ip 被限制"
        ]
        if ipMarkers.contains(where: { lower.contains($0) }) { return .ipRestricted }

        let server = BookSourceHTTPHeaderPolicy.value(named: "Server", in: headers)?
            .lowercased() ?? ""
        let wafMarkers = ["web application firewall", "waf", "请求被拦截", "安全策略拦截"]
        if server.contains("cloudflare") || wafMarkers.contains(where: { lower.contains($0) }) {
            return .waf
        }
        return .permissionDenied
    }
}

/// 保留非 2xx 响应的可诊断信息。
///
/// `bodyExcerpt` 只保留简短摘要；请求头在构造时就已脱敏，Cookie / Authorization /
/// Token 原文不会进入这里，便于安全地写入报告和日志。
struct BookSourceHTTPFailure: Equatable, Codable, Sendable {
    let statusCode: Int
    let method: String
    let url: String
    let finalURL: String
    let contentType: String?
    let category: BookSourceHTTPFailureCategory
    let retryAfterSeconds: Int?
    let redirectChain: [BookSourceRedirectHop]
    let requestHeaders: [String: String]
    let responseHeaders: [String: String]
    let bodyExcerpt: String
    /// 非 2xx 响应的完整正文。仅用于 JS / 网页上下文按 Legado 语义读取，
    /// 诊断输出仍只使用 `bodyExcerpt`，避免日志被大响应撑爆。
    var responseBody: String? = nil

    var diagnosticSummary: String {
        var parts = [
            "HTTP \(statusCode)",
            "\(method) \(finalURL)",
            "category=\(category.rawValue)"
        ]
        if let reason = forbiddenReason {
            parts.append("reason=\(reason.rawValue)")
        }
        if let contentType, !contentType.isEmpty {
            parts.append("contentType=\(contentType)")
        }
        if let retryAfterSeconds {
            parts.append("retryAfter=\(retryAfterSeconds)s")
        }
        if !redirectChain.isEmpty {
            parts.append("redirects=\(redirectChain.count)")
        }
        if !bodyExcerpt.isEmpty {
            parts.append("body=\(bodyExcerpt)")
        }
        return parts.joined(separator: " | ")
    }

    var forbiddenReason: BookSourceForbiddenReason? {
        guard statusCode == 403 else { return nil }
        return BookSourceChallengeDetector.forbiddenReason(
            headers: responseHeaders,
            body: responseBody ?? bodyExcerpt)
    }
}

/// 统一请求头构建、敏感信息脱敏和 Cookie 合并。
enum BookSourceHTTPHeaderPolicy {
    /// URLSession 自己维护、调用方设置会被忽略或导致请求异常的协议头。
    static let protectedRequestHeaders: Set<String> = [
        "host", "content-length", "connection", "transfer-encoding", "upgrade", "trailer"
    ]

    static let sensitiveRequestHeaders: Set<String> = [
        "cookie", "set-cookie", "authorization", "proxy-authorization", "x-api-key",
        "x-auth-token", "x-access-token", "x-csrf-token"
    ]

    static func merged(base: [String: String], override extra: [String: String] = [:]) -> [String: String] {
        var result: [String: String] = [:]
        var keyByLowercase: [String: String] = [:]
        func apply(_ key: String, _ value: String) {
            let cleanKey = key.trimmingCharacters(in: .whitespaces)
            guard !cleanKey.isEmpty else { return }
            let lower = cleanKey.lowercased()
            if let previous = keyByLowercase[lower] {
                result.removeValue(forKey: previous)
            }
            keyByLowercase[lower] = cleanKey
            result[cleanKey] = value
        }
        for (key, value) in base { apply(key, value) }
        for (key, value) in extra { apply(key, value) }
        return result
    }

    static func value(named name: String, in headers: [String: String]) -> String? {
        let target = name.lowercased()
        return headers.first { $0.key.lowercased() == target }?.value
    }

    /// 用目标集合完整替换 URLRequest 的请求头。
    ///
    /// 新 Foundation 中 `URLRequest.allHTTPHeaderFields` 赋值只合并、不删除已有头，
    /// 直接赋值会让重定向时本应移除的 Cookie / Authorization 继续残留。
    static func apply(_ headers: [String: String], to request: inout URLRequest) {
        if let existing = request.allHTTPHeaderFields {
            for key in Array(existing.keys) {
                request.setValue(nil, forHTTPHeaderField: key)
            }
        }
        for (key, value) in headers {
            request.setValue(value, forHTTPHeaderField: key)
        }
    }

    /// 移除平台保留头与非法换行，保留书源原始的大小写和语义。
    static func sanitizedForRequest(_ headers: [String: String]) -> [String: String] {
        var result: [String: String] = [:]
        for (key, value) in headers {
            let lower = key.lowercased()
            guard !protectedRequestHeaders.contains(lower) else { continue }
            guard !containsLineBreak(key), !containsLineBreak(value) else { continue }
            result[key] = value
        }
        return result
    }

    /// Swift 将 CRLF 视为一个扩展字素簇，不能用 `contains("\r")` 检测。
    private static func containsLineBreak(_ text: String) -> Bool {
        text.unicodeScalars.contains { $0.value == 0x0A || $0.value == 0x0D }
    }

    /// 把书源显式 Cookie 与本书源 Cookie 库合并；同名 Cookie 以书源显式配置为准。
    static func mergeCookieHeader(existing: String?, stored: String?) -> String? {
        let explicit = parseCookiePairs(existing)
        let scoped = parseCookiePairs(stored)
        guard !explicit.isEmpty || !scoped.isEmpty else { return nil }
        var order: [String] = []
        var table: [String: String] = [:]
        func apply(_ pairs: [(String, String)]) {
            for (name, value) in pairs {
                if table[name] == nil { order.append(name) }
                table[name] = value
            }
        }
        apply(scoped)
        apply(explicit)
        return order.compactMap { name in
            table[name].map { "\(name)=\($0)" }
        }.joined(separator: "; ")
    }

    static func redacted(_ headers: [String: String]) -> [String: String] {
        headers.reduce(into: [:]) { output, pair in
            let lower = pair.key.lowercased()
            let sensitive = sensitiveRequestHeaders.contains(lower)
                || lower.contains("token") || lower.contains("secret")
                || lower.contains("key") || lower.contains("session")
            output[pair.key] = sensitive ? "<redacted>" : pair.value
        }
    }

    private static func parseCookiePairs(_ header: String?) -> [(String, String)] {
        guard let header, !header.isEmpty else { return [] }
        return header.components(separatedBy: ";").compactMap { segment in
            let trimmed = segment.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let equals = trimmed.firstIndex(of: "=") else { return nil }
            let name = String(trimmed[..<equals]).trimmingCharacters(in: .whitespaces)
            let value = String(trimmed[trimmed.index(after: equals)...])
                .trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty else { return nil }
            return (name, value)
        }
    }
}

/// URLSession 手动重定向策略。
enum BookSourceRedirectPolicy {
    static let maxRedirects = 10

    static func sameOrigin(_ lhs: URL, _ rhs: URL) -> Bool {
        let leftScheme = lhs.scheme?.lowercased() ?? ""
        let rightScheme = rhs.scheme?.lowercased() ?? ""
        let leftHost = lhs.host?.lowercased() ?? ""
        let rightHost = rhs.host?.lowercased() ?? ""
        let leftPort = lhs.port ?? defaultPort(for: leftScheme)
        let rightPort = rhs.port ?? defaultPort(for: rightScheme)
        return leftScheme == rightScheme && leftHost == rightHost && leftPort == rightPort
    }

    /// 按 301/302/303/307/308 语义构造下一跳，并防止跨域携带敏感头。
    static func redirectedRequest(from response: HTTPURLResponse,
                                  requested request: URLRequest,
                                  originalBody: Data?,
                                  fromURL explicitFromURL: URL? = nil) -> URLRequest {
        let status = response.statusCode
        let originalMethod = (request.httpMethod ?? "GET").uppercased()
        var next = request

        if status == 301 || status == 302 || status == 303 {
            if originalMethod != "HEAD" {
                next.httpMethod = "GET"
                next.httpBody = nil
                next.httpBodyStream = nil
                removeHeader("Content-Type", from: &next)
                removeHeader("Content-Length", from: &next)
                removeHeader("Content-Encoding", from: &next)
            }
        } else if status == 307 || status == 308 {
            next.httpMethod = originalMethod
            if originalMethod == "GET" || originalMethod == "HEAD" {
                next.httpBody = nil
                next.httpBodyStream = nil
            } else if next.httpBody == nil {
                next.httpBody = originalBody
            }
        }

        let fromURL = explicitFromURL ?? response.url ?? request.url
        if let fromURL, let toURL = next.url {
            let headers = sanitizedHeaders(next.allHTTPHeaderFields ?? [:],
                                           from: fromURL, to: toURL)
            BookSourceHTTPHeaderPolicy.apply(headers, to: &next)
        }
        next.httpShouldHandleCookies = false
        return next
    }

    /// 重定向后的请求头净化：
    /// - 跨域移除 Authorization / Cookie / Origin；
    /// - HTTPS 降级到 HTTP 时一并移除 Referer 与凭据；
    /// - 跨域但未降级且原本有 Referer 时，仅保留来源 origin，避免泄露完整路径。
    static func sanitizedHeaders(_ headers: [String: String],
                                 from fromURL: URL,
                                 to toURL: URL) -> [String: String] {
        var result = headers
        let sameOrigin = sameOrigin(fromURL, toURL)
        let downgrade = (fromURL.scheme?.lowercased() == "https")
            && (toURL.scheme?.lowercased() == "http")
        if !sameOrigin {
            for key in ["Authorization", "Proxy-Authorization", "Cookie", "Origin"] {
                removeHeader(key, from: &result)
            }
            if downgrade {
                removeHeader("Referer", from: &result)
            } else if !requestedHeader("Referer", in: result).isEmpty {
                let origin = "\(fromURL.scheme ?? "https")://\(fromURL.host ?? "")\(portSuffix(fromURL))"
                setHeader("Referer", value: origin, in: &result)
            }
        } else if downgrade {
            for key in ["Authorization", "Proxy-Authorization", "Cookie", "Referer"] {
                removeHeader(key, from: &result)
            }
        }
        return result
    }

    static func removeHeader(_ name: String, from request: inout URLRequest) {
        let lower = name.lowercased()
        let matching = (request.allHTTPHeaderFields ?? [:]).keys
            .filter { $0.lowercased() == lower }
        for key in matching {
            request.setValue(nil, forHTTPHeaderField: key)
        }
    }

    private static func removeHeader(_ name: String, from headers: inout [String: String]) {
        let lower = name.lowercased()
        for key in Array(headers.keys) where key.lowercased() == lower {
            headers.removeValue(forKey: key)
        }
    }

    private static func setHeader(_ name: String, value: String, in headers: inout [String: String]) {
        removeHeader(name, from: &headers)
        headers[name] = value
    }

    private static func requestedHeader(_ name: String, in headers: [String: String]) -> String {
        headers.first { $0.key.lowercased() == name.lowercased() }?.value ?? ""
    }

    private static func portSuffix(_ url: URL) -> String {
        guard let port = url.port else { return "" }
        let scheme = url.scheme?.lowercased() ?? ""
        if (scheme == "http" && port == 80) || (scheme == "https" && port == 443) { return "" }
        return ":\(port)"
    }

    private static func defaultPort(for scheme: String) -> Int? {
        switch scheme {
        case "http": return 80
        case "https": return 443
        default: return nil
        }
    }
}

/// 有限重试的纯策略层。
enum BookSourceRetryPolicy {
    static let baseDelay: TimeInterval = 0.3
    static let maximumBackoff: TimeInterval = 3.0
    static let maximumRetryAfter: TimeInterval = 30.0

    static func isIdempotent(method: String) -> Bool {
        let normalized = method.uppercased()
        return normalized == "GET" || normalized == "HEAD"
            || normalized == "OPTIONS" || normalized == "TRACE"
            || normalized == "PUT" || normalized == "DELETE"
    }

    static func canRetry(_ error: BookSourceNetworkError,
                         method: String,
                         allowsUnsafeMethodRetry: Bool = false) -> Bool {
        if case .cancelled = error { return false }
        guard isIdempotent(method: method) || allowsUnsafeMethodRetry else { return false }
        switch error {
        case .timeout, .connectionLost, .cannotConnect, .dnsFailure, .offline, .transport:
            return true
        case .httpStatus(let code):
            return code == 408 || code == 429 || (500...599).contains(code)
        case .httpResponse(let failure):
            return failure.statusCode == 408 || failure.statusCode == 429
                || (500...599).contains(failure.statusCode)
        case .tlsFailure, .invalidURL, .emptyResponse, .decodingFailed,
             .redirectFailed, .cancelled:
            return false
        }
    }

    static func delay(attempt: Int,
                      error: BookSourceNetworkError,
                      random: Double = Double.random(in: 0...1)) -> TimeInterval? {
        if let retryAfter = error.retryAfterSeconds {
            let value = TimeInterval(max(0, retryAfter))
            if value > maximumRetryAfter { return nil }
            return value
        }
        guard attempt >= 1 else { return 0 }
        let exponent = min(attempt - 1, 5)
        let base = min(maximumBackoff, baseDelay * pow(2.0, Double(exponent)))
        let jitter = max(0, min(1, random)) * base * 0.25
        return min(maximumBackoff, base + jitter)
    }

    /// 旧调用方只给 error 时保持原有「是否值得重试」语义。
    static func canRetry(_ error: BookSourceNetworkError) -> Bool {
        switch error {
        case .timeout, .connectionLost, .cannotConnect, .dnsFailure, .offline, .transport:
            return true
        case .httpStatus(let code):
            return code == 408 || code == 429 || code >= 500
        case .httpResponse(let failure):
            return failure.statusCode == 408 || failure.statusCode == 429
                || failure.statusCode >= 500
        default:
            return false
        }
    }

}

/// 网络错误映射与 403 / 429 / 5xx 诊断特征提取。
enum BookSourceNetworkErrorMapper {
    /// 把任意底层错误整理成结构化诊断；不修改错误分类，也不丢弃 NSError 原始信息。
    static func diagnostic(for error: Error,
                           sourceName: String? = nil,
                           sourceURL: String? = nil,
                           requestURL: String,
                           method: String,
                           channel: BookSourceRequestChannel = .urlSession,
                           durationMs: Int = 0,
                           redirectChain: [BookSourceRedirectHop] = [],
                           httpStatus: Int? = nil,
                           finalURL: String? = nil,
                           navigationPhase: String? = nil,
                           navigationResponseStatus: Int? = nil,
                           redirectedURL: String? = nil) -> BookSourceNetworkDiagnostic {
        let ns = error as NSError
        let flags = failureFlags(for: ns)
        let failingURL = (ns.userInfo[NSURLErrorFailingURLStringErrorKey] as? String)
            ?? (ns.userInfo[NSURLErrorFailingURLErrorKey] as? URL)?.absoluteString
        let stage: String
        if httpStatus != nil {
            stage = "http"
        } else if flags.stage != "unknown" {
            stage = flags.stage
        } else if navigationPhase != nil {
            stage = "navigation"
        } else {
            stage = "unknown"
        }
        let tlsHandshakeCompleted: Bool?
        if httpStatus != nil {
            let target = finalURL ?? requestURL
            tlsHandshakeCompleted = URL(string: target)?.scheme?.lowercased() == "https" ? true : nil
        } else if flags.tls {
            tlsHandshakeCompleted = false
        } else {
            tlsHandshakeCompleted = nil
        }
        return BookSourceNetworkDiagnostic(
            sourceName: sourceName,
            sourceURL: sourceURL,
            actualRequestURL: requestURL,
            requestMethod: method,
            requestChannel: channel,
            errorDomain: ns.domain,
            errorCode: ns.code,
            localizedDescription: ns.localizedDescription,
            underlyingError: underlyingDescription(of: ns),
            failingURL: failingURL,
            httpStatus: httpStatus,
            finalURL: finalURL,
            redirectChain: redirectChain,
            tlsHandshakeCompleted: tlsHandshakeCompleted,
            durationMs: durationMs,
            isDNSFailure: flags.dns,
            isTimeout: flags.timeout,
            isCertificateFailure: flags.certificate,
            isTLSFailure: flags.tls,
            failureStage: stage,
            navigationPhase: navigationPhase,
            navigationResponseStatus: navigationResponseStatus,
            redirectedURL: redirectedURL)
    }

    private static func failureFlags(for error: NSError)
        -> (dns: Bool, timeout: Bool, certificate: Bool, tls: Bool, stage: String) {
        guard error.domain == NSURLErrorDomain else {
            return (false, false, false, false, "unknown")
        }
        switch URLError.Code(rawValue: error.code) {
        case .dnsLookupFailed, .cannotFindHost:
            return (true, false, false, false, "dns")
        case .timedOut:
            return (false, true, false, false, "timeout")
        case .serverCertificateUntrusted, .serverCertificateHasBadDate,
             .serverCertificateHasUnknownRoot, .serverCertificateNotYetValid,
             .clientCertificateRejected, .clientCertificateRequired:
            return (false, false, true, true, "tls")
        case .secureConnectionFailed:
            // -1200 表示 TLS 握手失败，不一定是证书链问题；不能笼统归为证书无效。
            return (false, false, false, true, "tls")
        case .cancelled:
            return (false, false, false, false, "cancelled")
        case .cannotConnectToHost, .networkConnectionLost, .notConnectedToInternet,
             .dataNotAllowed, .internationalRoamingOff:
            return (false, false, false, false, "tcp")
        case .httpTooManyRedirects, .redirectToNonExistentLocation:
            return (false, false, false, false, "redirect")
        case .badURL, .unsupportedURL:
            return (false, false, false, false, "url")
        default:
            return (false, false, false, false, "network")
        }
    }

    private static func underlyingDescription(of error: NSError) -> String? {
        var parts: [String] = []
        if let underlying = error.userInfo[NSUnderlyingErrorKey] as? NSError {
            parts.append("\(underlying.domain) \(underlying.code): \(underlying.localizedDescription)")
            if let nested = underlying.userInfo[NSUnderlyingErrorKey] as? NSError {
                parts.append("\(nested.domain) \(nested.code): \(nested.localizedDescription)")
            }
        }
        let streamDomain = error.userInfo["_kCFStreamErrorDomainKey"]
        let streamCode = error.userInfo["_kCFStreamErrorCodeKey"]
        if streamDomain != nil || streamCode != nil {
            let domain = streamDomain.map { "\($0)" } ?? "-"
            let code = streamCode.map { "\($0)" } ?? "-"
            parts.append("CFStream(domain=\(domain), code=\(code))")
        }
        return parts.isEmpty ? nil : parts.joined(separator: " <- ")
    }

    static func map(_ error: URLError) -> BookSourceNetworkError {
        switch error.code {
        case .cancelled:
            return .cancelled
        case .timedOut:
            return .timeout
        case .dnsLookupFailed, .cannotFindHost:
            return .dnsFailure(error.localizedDescription)
        case .networkConnectionLost:
            return .connectionLost(error.localizedDescription)
        case .notConnectedToInternet, .dataNotAllowed, .internationalRoamingOff:
            return .offline(error.localizedDescription)
        case .cannotConnectToHost:
            return .cannotConnect(error.localizedDescription)
        case .secureConnectionFailed, .serverCertificateUntrusted,
             .serverCertificateHasBadDate, .serverCertificateHasUnknownRoot,
             .serverCertificateNotYetValid, .clientCertificateRejected,
             .clientCertificateRequired,
             .appTransportSecurityRequiresSecureConnection:
            return .tlsFailure(error.localizedDescription)
        case .httpTooManyRedirects, .redirectToNonExistentLocation:
            return .redirectFailed(error.localizedDescription)
        default:
            return .transport(error.localizedDescription)
        }
    }

    static func statusCategory(statusCode: Int, headers: [String: String], body: String) -> BookSourceHTTPFailureCategory {
        if statusCode == 401 || statusCode == 407 { return .authentication }
        if [403, 429, 503].contains(statusCode),
           BookSourceChallengeDetector.hasExplicitChallenge(headers: headers, body: body) {
            return .challenge
        }
        if statusCode == 429 { return .rateLimited }
        if (300..<400).contains(statusCode) { return .redirect }
        if statusCode >= 500 { return .serverError }
        if statusCode == 403 {
            switch BookSourceChallengeDetector.forbiddenReason(headers: headers, body: body) {
            case .cloudflareChallenge: return .challenge
            case .loginRequired: return .authentication
            default: return .forbidden
            }
        }
        return .clientError
    }

    static func retryAfterSeconds(headers: [String: String], now: Date = Date()) -> Int? {
        guard let raw = BookSourceHTTPHeaderPolicy.value(named: "Retry-After", in: headers),
              !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }
        if let seconds = Int(raw.trimmingCharacters(in: .whitespacesAndNewlines)) {
            return max(0, seconds)
        }
        if let date = WebCookieJar.httpDate(raw) {
            return max(0, Int(ceil(date.timeIntervalSince(now))))
        }
        return nil
    }

    static func bodyExcerpt(_ text: String, limit: Int = 512) -> String {
        let compact = text
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\t", with: " ")
            .split(whereSeparator: { $0 == " " })
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard compact.count > limit else { return compact }
        return String(compact.prefix(limit)) + "…"
    }
}

/// 每个书源独立的 Cookie 存储。
///
/// URLSession 不再读写 `HTTPCookieStorage.shared`，避免网页登录、封面、漫画图床
/// 和不同书源之间互相串 Cookie；所有请求入口都通过同一个 scope 读写。
final class BookSourceCookieStore: @unchecked Sendable {
    static let shared = BookSourceCookieStore()

    private let lock = NSLock()
    private var storage: [String: [WebCookie]] = [:]
    private var cookieRevision = 0
    private let fileURL: URL
    private let queue = DispatchQueue(label: "com.swiftread.booksource.cookies", qos: .utility)

    init(directory: URL? = nil) {
        let base: URL
        if let directory {
            base = directory
        } else {
            base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("BookSources", isDirectory: true)
        }
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        fileURL = base.appendingPathComponent("cookies.json")
        load()
    }

    static func normalizedScope(_ scope: String?) -> String? {
        guard let scope else { return nil }
        let trimmed = scope.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// 每次 Cookie 集合变化都会递增，供请求头缓存判断是否需要重新求值。
    var revision: Int {
        lock.lock()
        defer { lock.unlock() }
        return cookieRevision
    }

    func cookies(for url: URL, scope: String?, now: Date = Date()) -> [WebCookie] {
        guard let key = Self.normalizedScope(scope) else { return [] }
        lock.lock()
        let bucket = storage[key] ?? []
        lock.unlock()
        return bucket.filter { !$0.isExpired(at: now) && WebCookieJar.matches($0, url: url) }
    }

    func cookieHeader(for url: URL, scope: String?, now: Date = Date()) -> String {
        WebCookieJar.header(for: url, cookies: cookies(for: url, scope: scope, now: now), now: now)
    }

    @discardableResult
    func store(_ cookies: [WebCookie], scope: String?, now: Date = Date()) -> Int {
        guard let key = Self.normalizedScope(scope), !cookies.isEmpty else { return 0 }
        lock.lock()
        let merged = WebCookieJar.merge(storage[key] ?? [], cookies, now: now)
        if merged.isEmpty {
            storage.removeValue(forKey: key)
        } else {
            storage[key] = merged
        }
        cookieRevision += 1
        let snapshot = storage
        persist(snapshot)
        lock.unlock()
        return cookies.filter { !$0.isExpired(at: now) }.count
    }

    @discardableResult
    func ingest(response: HTTPURLResponse,
                url: URL,
                scope: String?,
                now: Date = Date()) -> [WebCookie] {
        guard Self.normalizedScope(scope) != nil else { return [] }
        let headers = response.allHeaderFields.reduce(into: [String: String]()) { result, pair in
            if let key = pair.key as? String, let value = pair.value as? String {
                result[key] = value
            }
        }
        let httpCookies = HTTPCookie.cookies(withResponseHeaderFields: headers, for: url)
        let cookies = httpCookies.map(WebCookieJar.cookie(from:))
        if !cookies.isEmpty {
            store(cookies, scope: scope, now: now)
        }
        return cookies
    }

    func removeCookie(named name: String, for url: URL, scope: String?) {
        guard let key = Self.normalizedScope(scope) else { return }
        let matching = cookies(for: url, scope: scope).filter { $0.name == name }
        guard !matching.isEmpty else { return }
        for cookie in matching {
            store([WebCookie(name: cookie.name, value: "", domain: cookie.domain,
                             path: cookie.path, expires: Date(timeIntervalSince1970: 0))],
                  scope: key)
        }
    }

    func removeAll(for url: URL, scope: String?) {
        guard let key = Self.normalizedScope(scope) else { return }
        let matching = cookies(for: url, scope: scope)
        guard !matching.isEmpty else { return }
        for cookie in matching {
            store([WebCookie(name: cookie.name, value: "", domain: cookie.domain,
                             path: cookie.path, expires: Date(timeIntervalSince1970: 0))],
                  scope: key)
        }
    }

    func remove(scope: String?) {
        guard let key = Self.normalizedScope(scope) else { return }
        lock.lock()
        storage.removeValue(forKey: key)
        cookieRevision += 1
        let snapshot = storage
        persist(snapshot)
        lock.unlock()
    }

    /// 书源地址变更时迁移 Cookie：旧作用域的 Cookie 搬到新作用域，
    /// 并按 `rewritingDomain`（更换域名时传入）同步改写 Cookie 域名。
    func migrateScope(from oldScope: String?,
                      to newScope: String?,
                      rewritingDomain transform: ((String) -> String)? = nil,
                      now: Date = Date()) {
        guard let oldKey = Self.normalizedScope(oldScope),
              let newKey = Self.normalizedScope(newScope),
              oldKey != newKey else { return }
        lock.lock()
        let oldCookies = storage[oldKey] ?? []
        if !oldCookies.isEmpty {
            let migrated = oldCookies.map { cookie -> WebCookie in
                guard let transform else { return cookie }
                let domain = WebCookieJar.normalizeDomain(transform(cookie.domain))
                return WebCookie(name: cookie.name,
                                 value: cookie.value,
                                 domain: domain,
                                 path: cookie.path,
                                 secure: cookie.secure,
                                 httpOnly: cookie.httpOnly,
                                 expires: cookie.expires,
                                 sameSite: cookie.sameSite,
                                 hostOnly: cookie.hostOnly)
            }
            let merged = WebCookieJar.merge(storage[newKey] ?? [], migrated, now: now)
            if merged.isEmpty {
                storage.removeValue(forKey: newKey)
            } else {
                storage[newKey] = merged
            }
        }
        storage.removeValue(forKey: oldKey)
        cookieRevision += 1
        let snapshot = storage
        persist(snapshot)
        lock.unlock()
    }

    func all(scope: String?, now: Date = Date()) -> [WebCookie] {
        guard let key = Self.normalizedScope(scope) else { return [] }
        lock.lock()
        let bucket = storage[key] ?? []
        lock.unlock()
        return bucket.filter { !$0.isExpired(at: now) }
    }

    func flush() {
        queue.sync {}
    }

    private func load() {
        guard let data = try? Data(contentsOf: fileURL),
              let decoded = try? JSONDecoder().decode([String: [WebCookie]].self, from: data) else {
            return
        }
        storage = decoded.reduce(into: [String: [WebCookie]]()) { result, pair in
            let persistent = pair.value.filter { $0.expires != nil }
            if !persistent.isEmpty { result[pair.key] = persistent }
        }
    }

    private func persist(_ snapshot: [String: [WebCookie]]) {
        let url = fileURL
        // 会话 Cookie（无 expires）只保留在当前进程内存里；应用重启后按浏览器语义失效。
        // 有明确过期时间的 Cookie 才落盘，且仍按书源 scope 隔离。
        let persistent = snapshot.reduce(into: [String: [WebCookie]]()) { result, pair in
            let cookies = pair.value.filter { $0.expires != nil }
            if !cookies.isEmpty { result[pair.key] = cookies }
        }
        queue.async {
            guard let data = try? JSONEncoder().encode(persistent) else { return }
            try? data.write(to: url, options: .atomic)
        }
    }
}

/// 全局限并发退避闸门：多个书源同时重试时也最多只有少量请求在等待。
actor BookSourceRetryGate {
    static let shared = BookSourceRetryGate(maxConcurrent: 4)

    private let maxConcurrent: Int
    private var active = 0
    private var waiters: [CheckedContinuation<Void, Never>] = []

    init(maxConcurrent: Int) {
        self.maxConcurrent = max(1, maxConcurrent)
    }

    func sleep(seconds: TimeInterval) async throws {
        try Task.checkCancellation()
        await acquire()
        defer { release() }
        let nanoseconds = UInt64(max(0, seconds) * 1_000_000_000)
        if nanoseconds > 0 {
            try await Task.sleep(nanoseconds: nanoseconds)
        }
    }

    private func acquire() async {
        if active < maxConcurrent {
            active += 1
            return
        }
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }

    private func release() {
        if let next = waiters.first {
            waiters.removeFirst()
            next.resume()
        } else {
            active = max(0, active - 1)
        }
    }
}
