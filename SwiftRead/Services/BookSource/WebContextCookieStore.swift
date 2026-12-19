import Foundation

/// 网页上下文 ↔ 普通 HTTP 请求 之间的 Cookie 同步策略。
///
/// **不做无条件共享**。原因：
/// - 一个章节页会加载广告 / 统计 / 第三方登录等域名的 Cookie，
///   把它们全塞进 `HTTPCookieStorage` 等于把无关跟踪标识变成 App 的请求头；
/// - 不同书源可能指向同一 CDN，但它们的登录态互不相干，混用会互相顶掉；
/// - 反向同理：普通 HTTP 链路里别的站点留下的 Cookie 也不该出现在网页上下文里，
///   否则脚本 `java.getCookie()` 会读到不属于本书源的凭证。
///
/// 因此策略收窄为三条：
/// 1. **同源**：只有「该书源主域名及其父/子域」的 Cookie 参与同步；
/// 2. **单向可控**：页面加载前灌入书源域 Cookie；页面加载后只回灌书源域 Cookie；
/// 3. **可归属**：记录本书源实际用到的 Cookie，便于清理与诊断，不做跨源统计。
///
/// 纯函数，可离线断言；真正落盘的写入集中在 `commit`。
enum WebContextCookieStore {

    /// 书源配置里声明的源站域集合。
    ///
    /// `bookSourceUrl` 不一定是唯一请求域名：搜索、发现、登录地址可以配置到同一书源的
    /// 其它站点域。这里只从这些明确的源站配置字段提取域名，不扫描正文规则或备注，
    /// 避免把广告、图床或说明文字里的第三方域误当成书源域。
    ///
    /// `additionalHosts` 用于调用方已经确认的主框架域名（例如书源页重定向后的实际域），
    /// 仍受书源 scope 隔离，不能把一个书源的 Cookie 交给另一个书源。
    static func hosts(for source: BookSource?,
                      additionalHosts: Set<String> = []) -> Set<String> {
        guard let source else { return [] }
        var result: Set<String> = []
        let configured = [
            source.sourceURL,
            source.exploreURL,
            source.searchURL,
            source.string("loginUrl")
        ]
        for raw in configured {
            for host in hosts(in: raw) {
                insertHostVariants(host, into: &result)
            }
        }
        for host in additionalHosts {
            if let normalized = normalizedHost(host) {
                insertHostVariants(normalized, into: &result)
            }
        }
        return result
    }

    /// Cookie 是否属于这些域（同名不同域的不算）。
    ///
    /// 判定为「同源」的三种情况：
    /// - 域相同（`a.com` ↔ `a.com`）；
    /// - Cookie 域是书源域的父域（书源 `www.a.com`，Cookie 写在 `.a.com`）；
    /// - Cookie 域是书源域的子域（站点在 `img.a.com` 上写 Cookie）。
    ///
    /// 其余（广告、统计、第三方登录）一律排除。
    static func belongs(_ cookie: WebCookie, to hosts: Set<String>) -> Bool {
        guard !cookie.domain.isEmpty, !hosts.isEmpty else { return false }
        for host in hosts {
            if cookie.domain == host { return true }
            if host.hasSuffix("." + cookie.domain) { return true }
            if cookie.domain.hasSuffix("." + host) { return true }
        }
        return false
    }

    /// 验证 Cookie 可能属于书源跳转后的镜像域（例如登录页与内容页不同）。
    /// Cookie 存储本身按书源 scope 隔离，且 WKWebView 仍按 Cookie 自身 domain 发送，
    /// 因此只对这类明确的防护 Cookie 放宽域名过滤，普通第三方跟踪 Cookie 继续排除。
    private static func isVerificationCookie(_ cookie: WebCookie) -> Bool {
        let name = cookie.name.lowercased()
        return name == "cf_clearance"
            || name == "__cf_bm"
            || name == "_cfuvid"
            || name == "__cfduid"
            || name == "ge_ua"
            || name.hasPrefix("cf_chl_")
            || name.hasPrefix("__cf_chl_")
    }

    /// 页面加载前要灌进 WebView 的 Cookie：只取书源域、未过期的。
    static func seed(for url: URL,
                     source: BookSource?,
                     storage: HTTPCookieStorage = .shared,
                     now: Date = Date()) -> [WebCookie] {
        let hosts = hosts(for: source,
                          additionalHosts: Set(url.host.map { [$0.lowercased()] } ?? []))
        guard !hosts.isEmpty else { return [] }
        let stored = WebCookieJar.storedCookies(for: url, storage: storage)
        return stored.filter {
            !$0.isExpired(at: now)
                && (belongs($0, to: hosts) || isVerificationCookie($0))
        }
    }

    /// 新网络层的书源隔离 Cookie 种子。
    static func seed(for url: URL,
                     source: BookSource?,
                     store: BookSourceCookieStore,
                     now: Date = Date()) -> [WebCookie] {
        let hosts = hosts(for: source,
                          additionalHosts: Set(url.host.map { [$0.lowercased()] } ?? []))
        guard !hosts.isEmpty else { return [] }
        let stored = store.all(scope: source?.cookieScope, now: now)
        return stored.filter {
            !$0.isExpired(at: now)
                && (belongs($0, to: hosts) || isVerificationCookie($0))
        }
    }

    /// 内置浏览器启动前的种子：同一书源的所有站点域 Cookie 都灌入，而不是只灌首页域。
    ///
    /// 浏览器随后可能跳到本书源的其它域名；先全部放入同一会话，后续对账才能区分
    /// 「站点删除了 Cookie」和「这个 Cookie 本来就没进过浏览器」。
    static func browserSeed(source: BookSource,
                            store: BookSourceCookieStore,
                            additionalHosts: Set<String> = [],
                            now: Date = Date()) -> [WebCookie] {
        let hosts = hosts(for: source, additionalHosts: additionalHosts)
        guard !hosts.isEmpty else { return [] }
        return store.all(scope: source.cookieScope, now: now)
            .filter {
                !$0.isExpired(at: now)
                    && (belongs($0, to: hosts) || isVerificationCookie($0))
            }
    }

    /// 页面加载后允许回灌到普通 HTTP 链路的 Cookie。
    ///
    /// 这里同时做「过期过滤」与「同源过滤」：站点把跟踪 Cookie 写在第三方域上时，
    /// 它只留在 WebView 里，不会变成 App 后续请求的请求头。
    static func syncable(_ cookies: [WebCookie],
                         source: BookSource?,
                         additionalHosts: Set<String> = [],
                         now: Date = Date()) -> [WebCookie] {
        let hosts = hosts(for: source, additionalHosts: additionalHosts)
        guard !hosts.isEmpty else { return [] }
        return cookies.filter { !$0.isExpired(at: now) && belongs($0, to: hosts) }
    }

    /// 注入给页面脚本的 Cookie（`java.getCookie` 的可见范围）。
    /// 与 `syncable` 同一套过滤：脚本看不到别的书源的凭证。
    static func visible(_ cookies: [WebCookie],
                        source: BookSource?,
                        additionalHosts: Set<String> = [],
                        now: Date = Date()) -> [WebCookie] {
        syncable(cookies, source: source, additionalHosts: additionalHosts, now: now)
    }

    /// 把 Cookie 写入普通 HTTP 链路的存储，返回写入条数。
    @discardableResult
    static func commit(_ cookies: [WebCookie],
                       source: BookSource?,
                       storage: HTTPCookieStorage = .shared,
                       additionalHosts: Set<String> = [],
                       now: Date = Date()) -> Int {
        let allowed = syncable(cookies, source: source,
                               additionalHosts: additionalHosts, now: now)
        guard !allowed.isEmpty else { return 0 }
        return WebCookieJar.store(allowed, storage: storage, now: now)
    }

    /// 写入书源隔离 Cookie 存储。
    @discardableResult
    static func commit(_ cookies: [WebCookie],
                       source: BookSource?,
                       store: BookSourceCookieStore,
                       additionalHosts: Set<String> = [],
                       now: Date = Date()) -> Int {
        let allowed = syncable(cookies, source: source,
                               additionalHosts: additionalHosts, now: now)
        guard !allowed.isEmpty else { return 0 }
        return store.store(allowed, scope: source?.cookieScope, now: now)
    }

    /// 用浏览器当前快照替换本书源域 Cookie，而不是只做追加合并。
    ///
    /// 验证过程可能更新、删除或让 Cookie 过期；只追加会让旧值一直留在请求头里。
    /// 对账只在当前书源 scope 与本书源域内进行，其他书源和第三方域不参与。
    @discardableResult
    static func reconcileBrowser(_ cookies: [WebCookie],
                                 source: BookSource,
                                 store: BookSourceCookieStore,
                                 additionalHosts: Set<String> = [],
                                 now: Date = Date()) -> Int {
        let hosts = hosts(for: source, additionalHosts: additionalHosts)
        guard !hosts.isEmpty else { return 0 }
        let allowed = syncable(cookies, source: source,
                               additionalHosts: additionalHosts, now: now)
        let desired = WebCookieJar.merge([], allowed, now: now)
        let desiredIDs = Set(desired.map(\.identity))
        let existing = store.all(scope: source.cookieScope, now: now)
            .filter { belongs($0, to: hosts) }

        for stale in existing where !desiredIDs.contains(stale.identity) {
            store.store([
                WebCookie(name: stale.name, value: "", domain: stale.domain,
                          path: stale.path, expires: Date(timeIntervalSince1970: 0),
                          sameSite: stale.sameSite, hostOnly: stale.hostOnly)
            ], scope: source.cookieScope, now: now)
        }
        if !desired.isEmpty {
            store.store(desired, scope: source.cookieScope, now: now)
        }
        return desired.count
    }

    /// 清掉本书源域的 Cookie（书源被删除 / 用户点「退出登录」时用）。
    @discardableResult
    static func forget(source: BookSource?,
                       storage: HTTPCookieStorage = .shared) -> Int {
        let hosts = hosts(for: source)
        guard !hosts.isEmpty else { return 0 }
        var removed = 0
        for cookie in storage.cookies ?? [] {
            let modeled = WebCookieJar.cookie(from: cookie)
            guard belongs(modeled, to: hosts) else { continue }
            storage.deleteCookie(cookie)
            removed += 1
        }
        return removed
    }

    @discardableResult
    static func forget(source: BookSource?,
                       store: BookSourceCookieStore) -> Int {
        guard let source else { return 0 }
        let before = store.all(scope: source.cookieScope).count
        store.remove(scope: source.cookieScope)
        return before
    }

    /// 诊断摘要：本书源域的 Cookie 数量与名字（值不输出，避免泄漏凭证）。
    static func summary(cookies: [WebCookie],
                        source: BookSource?,
                        now: Date = Date()) -> String {
        let allowed = syncable(cookies, source: source, now: now)
        guard !allowed.isEmpty else { return "无" }
        let names = allowed.map(\.name).sorted()
        return "\(allowed.count) 项：\(names.joined(separator: ","))"
    }

    // MARK: - 域名提取

    private static let URL_PATTERN = try? NSRegularExpression(
        pattern: #"(?i)https?://[^\s"'<>\\]+"#)

    private static func hosts(in raw: String) -> [String] {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        guard let regex = URL_PATTERN else { return [] }
        let range = NSRange(trimmed.startIndex..<trimmed.endIndex, in: trimmed)
        return regex.matches(in: trimmed, range: range).compactMap { match in
            guard let swiftRange = Range(match.range, in: trimmed) else { return nil }
            return host(in: String(trimmed[swiftRange]))
        }
    }

    private static func host(in candidate: String) -> String? {
        guard let scheme = candidate.range(of: "://") else { return nil }
        let rest = candidate[scheme.upperBound...]
        let authority = rest.prefix { $0 != "/" && $0 != "?" && $0 != "#" }
        let hostPort = authority.split(separator: "@", omittingEmptySubsequences: false).last ?? ""
        let rawHost: Substring
        if hostPort.hasPrefix("[") {
            guard let closing = hostPort.firstIndex(of: "]") else { return nil }
            rawHost = hostPort[hostPort.index(after: hostPort.startIndex)..<closing]
        } else {
            rawHost = hostPort.split(separator: ":", maxSplits: 1).first ?? ""
        }
        let normalized = normalizedHost(String(rawHost))
        guard let normalized, BookSourceURLValidator.isValidHost(normalized) else { return nil }
        return normalized
    }

    private static func normalizedHost(_ raw: String) -> String? {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "."))
            .lowercased()
        return value.isEmpty ? nil : value
    }

    private static func insertHostVariants(_ host: String, into result: inout Set<String>) {
        result.insert(host)
        if host.hasPrefix("www.") {
            result.insert(String(host.dropFirst(4)))
        } else {
            result.insert("www." + host)
        }
    }
}
