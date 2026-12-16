import Foundation

/// 一次重定向跳转。用于诊断与回归测试，不包含请求头或 Cookie 原文。
struct BookSourceRedirectHop: Equatable, Codable, Sendable {
    let fromURL: String
    let toURL: String
    let statusCode: Int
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
             .clientCertificateRequired:
            return .tlsFailure(error.localizedDescription)
        case .httpTooManyRedirects, .redirectToNonExistentLocation:
            return .redirectFailed(error.localizedDescription)
        default:
            return .transport(error.localizedDescription)
        }
    }

    static func statusCategory(statusCode: Int, headers: [String: String], body: String) -> BookSourceHTTPFailureCategory {
        if statusCode == 401 || statusCode == 407 { return .authentication }
        if statusCode == 429 { return .rateLimited }
        if (300..<400).contains(statusCode) { return .redirect }
        if statusCode >= 500 { return .serverError }
        if statusCode == 403 {
            let lower = body.lowercased()
            let markers = ["captcha", "challenge", "cf-chl", "人机", "验证码", "安全验证", "访问验证", "verify"]
            if markers.contains(where: { lower.contains($0) }) { return .challenge }
            return .forbidden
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
        storage = decoded
    }

    private func persist(_ snapshot: [String: [WebCookie]]) {
        let url = fileURL
        queue.async {
            guard let data = try? JSONEncoder().encode(snapshot) else { return }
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
