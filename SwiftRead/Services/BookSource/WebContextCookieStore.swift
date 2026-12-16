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

    /// 书源自己的域集合（主域 + 去掉 `www.` 的形式）。
    static func hosts(for source: BookSource?) -> Set<String> {
        guard let raw = source?.sourceURL.trimmingCharacters(in: .whitespacesAndNewlines),
              let host = URL(string: raw)?.host?.lowercased(), !host.isEmpty else {
            return []
        }
        var hosts: Set<String> = [host]
        if host.hasPrefix("www.") {
            hosts.insert(String(host.dropFirst(4)))
        } else {
            hosts.insert("www." + host)
        }
        return hosts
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

    /// 页面加载前要灌进 WebView 的 Cookie：只取书源域、未过期的。
    static func seed(for url: URL,
                     source: BookSource?,
                     storage: HTTPCookieStorage = .shared,
                     now: Date = Date()) -> [WebCookie] {
        let hosts = hosts(for: source)
        guard !hosts.isEmpty else { return [] }
        let stored = WebCookieJar.storedCookies(for: url, storage: storage)
        return stored.filter { !$0.isExpired(at: now) && belongs($0, to: hosts) }
    }

    /// 新网络层的书源隔离 Cookie 种子。
    static func seed(for url: URL,
                     source: BookSource?,
                     store: BookSourceCookieStore,
                     now: Date = Date()) -> [WebCookie] {
        let hosts = hosts(for: source)
        guard !hosts.isEmpty else { return [] }
        let stored = store.all(scope: source?.sourceURL, now: now)
        return stored.filter { !$0.isExpired(at: now) && belongs($0, to: hosts) }
    }

    /// 页面加载后允许回灌到普通 HTTP 链路的 Cookie。
    ///
    /// 这里同时做「过期过滤」与「同源过滤」：站点把跟踪 Cookie 写在第三方域上时，
    /// 它只留在 WebView 里，不会变成 App 后续请求的请求头。
    static func syncable(_ cookies: [WebCookie],
                         source: BookSource?,
                         now: Date = Date()) -> [WebCookie] {
        let hosts = hosts(for: source)
        guard !hosts.isEmpty else { return [] }
        return cookies.filter { !$0.isExpired(at: now) && belongs($0, to: hosts) }
    }

    /// 注入给页面脚本的 Cookie（`java.getCookie` 的可见范围）。
    /// 与 `syncable` 同一套过滤：脚本看不到别的书源的凭证。
    static func visible(_ cookies: [WebCookie],
                        source: BookSource?,
                        now: Date = Date()) -> [WebCookie] {
        syncable(cookies, source: source, now: now)
    }

    /// 把 Cookie 写入普通 HTTP 链路的存储，返回写入条数。
    @discardableResult
    static func commit(_ cookies: [WebCookie],
                       source: BookSource?,
                       storage: HTTPCookieStorage = .shared,
                       now: Date = Date()) -> Int {
        let allowed = syncable(cookies, source: source, now: now)
        guard !allowed.isEmpty else { return 0 }
        return WebCookieJar.store(allowed, storage: storage, now: now)
    }

    /// 写入书源隔离 Cookie 存储。
    @discardableResult
    static func commit(_ cookies: [WebCookie],
                       source: BookSource?,
                       store: BookSourceCookieStore,
                       now: Date = Date()) -> Int {
        let allowed = syncable(cookies, source: source, now: now)
        guard !allowed.isEmpty else { return 0 }
        return store.store(allowed, scope: source?.sourceURL, now: now)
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
        let before = store.all(scope: source.sourceURL).count
        store.remove(scope: source.sourceURL)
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
}
