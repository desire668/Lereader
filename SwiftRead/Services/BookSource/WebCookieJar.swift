import Foundation

/// 网页上下文里的一个 Cookie（书源的「请求凭证」基本都是它）。
///
/// 不直接复用 `HTTPCookie`：`HTTPCookie` 缺 host-only 语义、无法区分「Domain 缺省」
/// 与「显式 Domain=host」，而这两者在域匹配上行为不同；也不能方便地构造测试用例。
/// 这里用自己的模型，再与 `HTTPCookie` 双向转换。
struct WebCookie: Codable, Equatable, Hashable {
    var name: String
    var value: String
    /// 归一化后的域（无前导点、小写）。`hostOnly` 为 true 时只匹配该主机本身。
    var domain: String
    var path: String
    var secure: Bool
    var httpOnly: Bool
    /// nil 表示会话 Cookie（关掉进程即失效）。
    var expires: Date?
    /// 规范化后的 SameSite 值：lax / strict / none；nil 表示站点未声明。
    var sameSite: String?
    /// 是否 host-only（Set-Cookie 里没有 Domain 属性）。
    var hostOnly: Bool

    init(name: String,
         value: String,
         domain: String,
         path: String = "/",
         secure: Bool = false,
         httpOnly: Bool = false,
         expires: Date? = nil,
         sameSite: String? = nil,
         hostOnly: Bool = false) {
        self.name = name
        self.value = value
        self.domain = WebCookieJar.normalizeDomain(domain)
        self.path = path.isEmpty ? "/" : path
        self.secure = secure
        self.httpOnly = httpOnly
        self.expires = expires
        self.sameSite = WebCookieJar.normalizedSameSite(sameSite)
        self.hostOnly = hostOnly
    }

    func isExpired(at now: Date = Date()) -> Bool {
        guard let expires else { return false }
        return expires.timeIntervalSince(now) <= 0
    }

    /// 唯一身份：同名 Cookie 在不同域 / 不同路径上可以共存。
    var identity: String {
        "\(name)\u{1f}\(domain)\u{1f}\(path)"
    }

    /// `name=value`（Cookie 请求头里的单段）。
    var pair: String {
        "\(name)=\(value)"
    }
}

/// Cookie 与凭证管理的纯逻辑层。
///
/// 分工：
/// - WKWebView 侧负责**页面自己的** Cookie（`WKHTTPCookieStore`）；
/// - 普通 HTTP 引擎（`URLSession` + `HTTPCookieStorage`）负责后续章节请求；
/// - 本类型负责两边的**语义**：解析 Set-Cookie、合并去重、按 URL 生成 Cookie 头、
///   与 `HTTPCookie` 互转。服务层只调用这些纯函数，因此可以完全离线断言。
enum WebCookieJar {

    // MARK: - 域与路径

    /// 归一化域：去空白、去前导点、小写。空串原样返回。
    static func normalizeDomain(_ domain: String) -> String {
        var value = domain.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        while value.hasPrefix(".") { value.removeFirst() }
        return value
    }

    /// SameSite 只保留规范定义的三种值，其余写法按未声明处理。
    static func normalizedSameSite(_ raw: String?) -> String? {
        switch raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "lax": return "lax"
        case "strict": return "strict"
        case "none": return "none"
        default: return nil
        }
    }

    /// RFC 6265 默认路径：请求路径去掉最后一段；没有斜杠则为 `/`。
    static func defaultPath(for url: URL) -> String {
        let path = url.path
        guard !path.isEmpty, path.hasPrefix("/") else { return "/" }
        guard let lastSlash = path.lastIndex(of: "/"), lastSlash != path.startIndex else { return "/" }
        return String(path[..<lastSlash])
    }

    // MARK: - Set-Cookie 解析

    /// 解析一条 `Set-Cookie` 头。URL 只用来补默认域与默认路径。
    ///
    /// 只处理书源场景真正会出现的属性：Domain / Path / Expires / Max-Age / Secure / HttpOnly。
    /// SameSite 与分区属性不影响请求头拼装，忽略即可（不据此丢弃 Cookie）。
    static func parseSetCookie(_ header: String, url: URL, now: Date = Date()) -> [WebCookie] {
        let segments = header.components(separatedBy: ";")
        guard let first = segments.first else { return [] }
        let pair = first.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
        guard pair.count == 2 else { return [] }
        let name = String(pair[0]).trimmingCharacters(in: .whitespaces)
        let value = String(pair[1]).trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty else { return [] }

        var domain = normalizeDomain(url.host ?? "")
        var hostOnly = true
        var path = defaultPath(for: url)
        var secure = false
        var httpOnly = false
        var expires: Date?
        var sameSite: String?

        for attribute in segments.dropFirst() {
            let trimmed = attribute.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty else { continue }
            let kv = trimmed.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            let key = String(kv[0]).trimmingCharacters(in: .whitespaces).lowercased()
            let raw = kv.count > 1 ? String(kv[1]).trimmingCharacters(in: .whitespaces) : ""
            switch key {
            case "domain":
                let normalized = normalizeDomain(raw)
                if !normalized.isEmpty {
                    domain = normalized
                    hostOnly = false
                }
            case "path":
                if raw.hasPrefix("/") { path = raw }
            case "expires":
                expires = httpDate(raw)
            case "max-age":
                if let seconds = Int(raw) {
                    expires = now.addingTimeInterval(TimeInterval(seconds))
                }
            case "secure":
                secure = true
            case "httponly":
                httpOnly = true
            case "samesite":
                sameSite = normalizedSameSite(raw)
            default:
                break
            }
        }

        guard !domain.isEmpty else { return [] }
        return [WebCookie(name: name, value: value, domain: domain, path: path,
                          secure: secure, httpOnly: httpOnly, expires: expires,
                          sameSite: sameSite, hostOnly: hostOnly)]
    }

    /// 解析 HTTP 日期（Cookie 的 Expires）。
    static func httpDate(_ text: String) -> Date? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let formats = ["EEE, dd MMM yyyy HH:mm:ss zzz",
                       "EEE, dd-MMM-yyyy HH:mm:ss zzz",
                       "EEE, dd MMM yyyy HH:mm:ss Z"]
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        for format in formats {
            formatter.dateFormat = format
            if let date = formatter.date(from: trimmed) { return date }
        }
        return nil
    }

    // MARK: - 合并

    /// 合并两组 Cookie：同 (name, domain, path) 后者覆盖，过期项丢弃，顺序稳定。
    ///
    /// 顺序规则：路径长的在前（更具体的优先），同长度按加入顺序。
    /// 这与浏览器发送 Cookie 头的顺序一致，站点按顺序取第一个同名值时不会取错。
    static func merge(_ existing: [WebCookie],
                      _ incoming: [WebCookie],
                      now: Date = Date()) -> [WebCookie] {
        var order: [String] = []
        var table: [String: WebCookie] = [:]
        for cookie in existing + incoming {
            guard !cookie.name.isEmpty, !cookie.isExpired(at: now) else {
                if table[cookie.identity] != nil { table[cookie.identity] = nil }
                order.removeAll { $0 == cookie.identity }
                continue
            }
            if table[cookie.identity] == nil { order.append(cookie.identity) }
            table[cookie.identity] = cookie
        }
        return order.compactMap { table[$0] }
            .sorted { lhs, rhs in
                if lhs.path.count != rhs.path.count { return lhs.path.count > rhs.path.count }
                return false
            }
    }

    // MARK: - 匹配与请求头

    /// Cookie 是否适用于该 URL（域 / 路径 / Secure 三项）。
    static func matches(_ cookie: WebCookie, url: URL) -> Bool {
        guard let host = url.host?.lowercased(), !host.isEmpty else { return false }
        guard !cookie.domain.isEmpty else { return false }

        let domainOK: Bool
        if cookie.hostOnly || cookie.domain == host {
            domainOK = cookie.domain == host
        } else {
            domainOK = host.hasSuffix("." + cookie.domain)
        }
        guard domainOK else { return false }

        let requestPath = url.path.isEmpty ? "/" : url.path
        if cookie.path != "/" {
            guard requestPath.hasPrefix(cookie.path) else { return false }
            if requestPath.count > cookie.path.count {
                let boundary = requestPath.index(requestPath.startIndex, offsetBy: cookie.path.count)
                guard requestPath[boundary] == "/" else { return false }
            }
        }

        if cookie.secure {
            let scheme = url.scheme?.lowercased() ?? ""
            guard scheme == "https" || scheme == "wss" else { return false }
        }
        return true
    }

    /// 生成 `Cookie` 请求头的值。没有匹配项时返回空串。
    static func header(for url: URL, cookies: [WebCookie], now: Date = Date()) -> String {
        let matched = cookies
            .filter { !$0.isExpired(at: now) && matches($0, url: url) }
            .sorted { $0.path.count > $1.path.count }
        guard !matched.isEmpty else { return "" }
        return matched.map(\.pair).joined(separator: "; ")
    }

    /// 解析 `name=value; name2=value2` 形式的 Cookie 头（`java.setCookie` 的入参）。
    static func parseHeaderValue(_ value: String, url: URL, now: Date = Date()) -> [WebCookie] {
        guard let host = url.host, !host.isEmpty else { return [] }
        var output: [WebCookie] = []
        for segment in value.components(separatedBy: ";") {
            let head = segment.trimmingCharacters(in: .whitespaces)
            let pair = head.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard pair.count == 2 else { continue }
            let name = String(pair[0]).trimmingCharacters(in: .whitespaces)
            let cookieValue = String(pair[1]).trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty else { continue }
            output.append(WebCookie(name: name, value: cookieValue, domain: host,
                                    path: "/",
                                    expires: now.addingTimeInterval(86_400 * 30),
                                    hostOnly: true))
        }
        return output
    }

    // MARK: - HTTPCookie 互转

    static func cookie(from http: HTTPCookie) -> WebCookie {
        WebCookie(name: http.name,
                  value: http.value,
                  domain: http.domain,
                  path: http.path.isEmpty ? "/" : http.path,
                  secure: http.isSecure,
                  httpOnly: http.isHTTPOnly,
                  expires: http.expiresDate,
                  sameSite: http.sameSitePolicy?.rawValue,
                  hostOnly: !http.domain.hasPrefix("."))
    }

    /// 转成 `HTTPCookie`（写入 WKHTTPCookieStore / HTTPCookieStorage 用）。
    ///
    /// 通过 Set-Cookie 解析构造而不是直接写属性字典：Foundation 的属性字典没有公开的
    /// HttpOnly 键，直接构造会把 HttpOnly Cookie 降成页面脚本可读的普通 Cookie。
    static func httpCookie(from cookie: WebCookie) -> HTTPCookie? {
        guard !cookie.domain.isEmpty, !cookie.name.isEmpty else { return nil }
        var components = URLComponents()
        components.scheme = cookie.secure ? "https" : "http"
        components.host = cookie.domain
        components.path = cookie.path
        if let url = components.url {
            var attributes = ["\(cookie.name)=\(cookie.value)", "Path=\(cookie.path)"]
            if !cookie.hostOnly { attributes.append("Domain=\(cookie.domain)") }
            if cookie.secure { attributes.append("Secure") }
            if cookie.httpOnly { attributes.append("HttpOnly") }
            if let sameSite = cookie.sameSite {
                attributes.append("SameSite=\(sameSite.capitalized)")
            }
            if let expires = cookie.expires {
                attributes.append("Expires=\(httpDateString(expires))")
            }
            let header = attributes.joined(separator: "; ")
            if let parsed = HTTPCookie.cookies(
                withResponseHeaderFields: ["Set-Cookie": header],
                for: url
            ).first {
                return parsed
            }
        }
        // 属性字典没有公开的 HttpOnly 键；解析失败时宁可跳过，也不能降级成脚本可读。
        if cookie.httpOnly { return nil }

        var properties: [HTTPCookiePropertyKey: Any] = [
            .name: cookie.name,
            .value: cookie.value,
            .domain: cookie.domain,
            .path: cookie.path
        ]
        if cookie.secure { properties[.secure] = "TRUE" }
        if let expires = cookie.expires { properties[.expires] = expires }
        if let sameSite = cookie.sameSite, sameSite != "none" {
            properties[.sameSitePolicy] = HTTPCookieStringPolicy(rawValue: sameSite)
        }
        return HTTPCookie(properties: properties)
    }

    static func httpDateString(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        return formatter.string(from: date)
    }

    /// 从 `HTTPCookieStorage` 读出适用于该 URL 的 Cookie。
    static func storedCookies(for url: URL, storage: HTTPCookieStorage = .shared) -> [WebCookie] {
        (storage.cookies(for: url) ?? []).map(cookie(from:))
    }

    /// 把一组 Cookie 写入 `HTTPCookieStorage`，返回实际写入条数。
    @discardableResult
    static func store(_ cookies: [WebCookie],
                      storage: HTTPCookieStorage = .shared,
                      now: Date = Date()) -> Int {
        var count = 0
        for cookie in cookies where !cookie.isExpired(at: now) {
            guard let http = httpCookie(from: cookie) else { continue }
            storage.setCookie(http)
            count += 1
        }
        return count
    }
}
