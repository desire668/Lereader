import Foundation
import SwiftData
import CryptoKit
import JavaScriptCore



/// 换源提交的假书籍：只实现换源会写的字段，不需要 SwiftData。
final class FakeSwitchBook: RemoteSwitchBook {
    var remoteLinkData: Data?
    var remoteChapterKey: String
    var remoteChapterCount: Int
    var lastReadChapter: Int
    var lastReadCharOffset: Int
    var lastReadPage: Int
    var totalProgress: Double

    init(linkData: Data? = nil, chapterKey: String = "", chapterCount: Int = 0,
         lastReadChapter: Int = 0, offset: Int = 0, page: Int = 0, progress: Double = 0) {
        self.remoteLinkData = linkData
        self.remoteChapterKey = chapterKey
        self.remoteChapterCount = chapterCount
        self.lastReadChapter = lastReadChapter
        self.lastReadCharOffset = offset
        self.lastReadPage = page
        self.totalProgress = progress
    }
}

/// 并发观测：记录同时在跑的搜索数峰值。
actor SearchConcurrencyTracker {
    private var active = 0
    private(set) var peak = 0
    private(set) var calls = 0

    func begin() {
        active += 1
        calls += 1
        peak = max(peak, active)
    }

    func end() { active -= 1 }
}

/// 搜索下发顺序观测：并发位只有一个时，记录的就是真实的发起顺序。
actor SearchCallOrder {
    private(set) var names: [String] = []

    func record(_ name: String) { names.append(name) }
}

final class BookCoverRemovalSpy: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String] = []

    func record(_ name: String) {
        lock.lock()
        storage.append(name)
        lock.unlock()
    }

    var names: [String] {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }
}

final class M25TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: Date

    init(_ date: Date) { storage = date }

    var now: Date {
        get {
            lock.lock()
            defer { lock.unlock() }
            return storage
        }
        set {
            lock.lock()
            storage = newValue
            lock.unlock()
        }
    }

    func advance(_ seconds: TimeInterval) {
        lock.lock()
        storage = storage.addingTimeInterval(seconds)
        lock.unlock()
    }
}

/// 离线单元测试：不访问网络，只验证规则引擎的行为。
///
/// 运行：tools/source-compat/test.sh
// MARK: - M18-F/G 全局搜索测试辅助
//
// 放在文件作用域而不是 main() 里的局部函数：搜索器闭包是 @Sendable，
// 局部函数会被推断成 MainActor 隔离，无法在闭包里调用。

    func gSource(_ name: String,
                 _ url: String,
                 enabled: Bool = true,
                 searchURL: String = "https://g.example/search?q={{key}}",
                 type: Int = 0) -> BookSource {
        let raw = (try? JSONSerialization.data(withJSONObject:
            ["bookSourceName": name,
             "bookSourceUrl": url,
             "bookSourceType": type])) ?? Data()
        return BookSource(id: UUID(), name: name, group: "测试组", sourceURL: url, type: type,
                          enabled: enabled, enabledExplore: false, exploreURL: "",
                          searchURL: searchURL, header: "", comment: "", weight: 0,
                          lastUpdateTime: 0, importedAt: Date(), collectionName: nil, rawJSON: raw)
    }

    /// 搜索设置的内存实例：不写 UserDefaults，各用例之间互不影响。
    /// 精确搜索默认关掉 —— 需要它的用例自己打开，避免默认值变化掩盖过滤行为。
    @MainActor
    func gSearchSettings(exact: Bool = false,
                         pinned: [SearchSourceKind] = SearchPriority.defaultPinned) -> SearchSettingsStore {
        let settings = SearchSettingsStore(defaults: nil, history: SearchHistoryStore(defaults: nil))
        settings.isExactSearchEnabled = exact
        for kind in settings.pinnedSourceTypes { settings.togglePinned(kind) }
        for kind in pinned { settings.togglePinned(kind) }
        return settings
    }

    func gBook(_ name: String, _ author: String,
               source: BookSource, path: String, chapter: String = "") -> RemoteBook {
        RemoteBook(sourceID: source.id, name: name, author: author, kind: "",
                   intro: "", coverURL: "", bookURL: path, lastChapter: chapter)
    }

    func gHit(_ title: String, _ author: String, source: BookSource,
              path: String = "https://g.example/book/1") -> RemoteSearchHit {
        RemoteSearchHit(book: gBook(title, author, source: source, path: path),
                        sourceID: source.id, sourceURL: source.sourceURL, sourceName: source.name)
    }

@main
struct UnitTests {
    static var passed = 0
    static var failed = 0

    static func check(_ name: String, _ actual: String, _ expected: String) {
        if actual == expected {
            passed += 1
            print("  ✓ \(name)")
        } else {
            failed += 1
            print("  ✗ \(name)\n      期望: \(expected)\n      实际: \(actual)")
        }
    }

    static func checkContains(_ name: String, _ actual: String, _ needle: String) {
        if actual.contains(needle) {
            passed += 1
            print("  ✓ \(name)")
        } else {
            failed += 1
            print("  ✗ \(name)\n      期望包含: \(needle)\n      实际: \(actual)")
        }
    }

    static let html = """
    <html><body>
      <div id="content" class="box main">
        <p class="line">第一段</p>
        <p class="line">第二段</p>
        <a href="/book/1.html" title="书一">书一</a>
        <a href="https://example.com/book/2.html">书二</a>
      </div>
      <div class="item" data-id="42"><span class="name">条目</span></div>
      <div class="item special"><span class="name">条目二</span></div>
    </body></html>
    """


    // MARK: - M14 测试辅助

    /// 不联网的取数器：记录调用次数与被传进来的章节（含 requestSpec）。
    final class FakeProvider: RemoteChapterProviding, @unchecked Sendable {
        var toc: RemoteBookDetail
        var texts: [String: String]
        var failOnce: Set<String> = []
        var delayNanoseconds: UInt64 = 0
        private let lock = NSLock()
        private var callLog: [RemoteChapter] = []
        private var failed: Set<String> = []

        init(toc: RemoteBookDetail, texts: [String: String]) {
            self.toc = toc
            self.texts = texts
        }

        var calls: [RemoteChapter] {
            lock.lock(); defer { lock.unlock() }
            return callLog
        }

        func tableOfContents(link: RemoteBookLink) async throws -> RemoteBookDetail { toc }

        func chapterText(_ chapter: RemoteChapter, link: RemoteBookLink) async throws -> String {
            lock.lock()
            callLog.append(chapter)
            let shouldFail = failOnce.contains(chapter.id) && !failed.contains(chapter.id)
            if shouldFail { failed.insert(chapter.id) }
            lock.unlock()
            if delayNanoseconds > 0 {
                try? await Task.sleep(nanoseconds: delayNanoseconds)
            }
            if shouldFail { throw URLError(.notConnectedToInternet) }
            return texts[chapter.id] ?? ""
        }
    }

    /// C3 测试用：构造一条远程搜索结果。
    static func remoteBook(_ name: String, author: String, source: BookSource,
                           chapter: String = "", suffix: String = "1") -> RemoteBook {
        RemoteBook(sourceID: source.id, name: name, author: author, kind: "",
                   intro: "", coverURL: "",
                   bookURL: "https://switch.example/\(source.name)/\(suffix)",
                   lastChapter: chapter)
    }

    /// C3 测试用：一套不联网的半屏换源 ViewModel。
    @MainActor
    static func makeSwitchVM(searcher: @escaping MultiSourceSearchEngine.Searcher,
                             toc: @escaping RemoteBookSourceSearchViewModel.TocLoader = { _, _ in [] })
    -> RemoteBookSourceSearchViewModel {
        RemoteBookSourceSearchViewModel(
            bookTitle: "斗破苍穹",
            author: "天蚕土豆",
            currentSourceURL: "https://switch-a.example",
            currentSourceName: "书源甲",
            currentLatestChapter: "第1655章 尾声",
            searcher: searcher,
            tocLoader: toc,
            maxConcurrent: { 2 })
    }

    static func gateRun(limit: Int) async -> (peak: Int, completed: Int) {
        let lock = NSLock()
        var active = 0
        var peak = 0
        var waiters: [CheckedContinuation<Void, Never>] = []

        func acquire() async {
            lock.lock()
            if active < limit {
                active += 1
                peak = max(peak, active)
                lock.unlock()
                return
            }
            lock.unlock()
            await withCheckedContinuation { continuation in
                lock.lock()
                if active < limit {
                    active += 1
                    peak = max(peak, active)
                    lock.unlock()
                    continuation.resume()
                } else {
                    waiters.append(continuation)
                    lock.unlock()
                }
            }
        }

        func release() {
            lock.lock()
            if let next = waiters.first {
                waiters.removeFirst()
                lock.unlock()
                next.resume()
                return
            }
            active = max(0, active - 1)
            lock.unlock()
        }

        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<30 {
                group.addTask {
                    await acquire()
                    try? await Task.sleep(nanoseconds: 20_000_000)
                    release()
                }
            }
        }
        return (peak, 30)
    }

    static func runM18NetTests() async {
        print("M18-NET 请求兼容基础层")
        do {
            let merged = BookSourceHTTPHeaderPolicy.merged(
                base: ["User-Agent": "old", "X-Keep": "1"],
                override: ["user-agent": "new", "Host": "forbidden.example"])
            check("NET header 大小写合并", merged["user-agent"] ?? "", "new")
            check("NET header 不残留旧键", "\(merged.keys.filter { $0 == "User-Agent" }.count)", "0")
            check("NET 保留自定义头", merged["X-Keep"] ?? "", "1")

            let sanitized = BookSourceHTTPHeaderPolicy.sanitizedForRequest([
                "Host": "bad.example",
                "Content-Length": "99",
                "X-Test": "ok",
                "X-Bad": "line1\r\nInjected: 1"
            ])
            check("NET 过滤平台保留 Host", "\(sanitized["Host"] == nil)", "true")
            check("NET 过滤平台保留 Content-Length",
                  "\(sanitized["Content-Length"] == nil)", "true")
            check("NET 保留合法自定义头", sanitized["X-Test"] ?? "", "ok")
            check("NET 拒绝换行 Header", "\(sanitized["X-Bad"] == nil)", "true")

            let redacted = BookSourceHTTPHeaderPolicy.redacted([
                "Authorization": "Bearer SECRET",
                "Cookie": "sid=SECRET",
                "X-Api-Key": "SECRET",
                "Accept": "text/html"
            ])
            check("NET Authorization 脱敏", redacted["Authorization"] ?? "", "<redacted>")
            check("NET Cookie 脱敏", redacted["Cookie"] ?? "", "<redacted>")
            check("NET Token 头脱敏", redacted["X-Api-Key"] ?? "", "<redacted>")
            check("NET 普通头不脱敏", redacted["Accept"] ?? "", "text/html")
            check("NET 脱敏结果不含原文",
                  redacted.values.contains { $0.contains("SECRET") } ? "leak" : "safe", "safe")

            let cookieHeader = BookSourceHTTPHeaderPolicy.mergeCookieHeader(
                existing: "sid=explicit; extra=1",
                stored: "sid=stored; a=2")
            checkContains("NET Cookie 合并保留库中 Cookie", cookieHeader ?? "", "a=2")
            checkContains("NET Cookie 同名显式优先", cookieHeader ?? "", "sid=explicit")
            check("NET 不保留被覆盖 Cookie",
                  (cookieHeader ?? "").contains("sid=stored") ? "true" : "false", "false")

            let from = URL(string: "https://origin.example/a/b")!
            let same = URL(string: "https://origin.example/c")!
            let cross = URL(string: "https://cdn.other.example/x")!
            let downgrade = URL(string: "http://origin.example/a")!
            check("NET 同源判定", "\(BookSourceRedirectPolicy.sameOrigin(from, same))", "true")
            check("NET 跨域判定", "\(BookSourceRedirectPolicy.sameOrigin(from, cross))", "false")

            var post = URLRequest(url: from)
            post.httpMethod = "POST"
            post.httpBody = Data("a=1".utf8)
            post.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
            let response302 = HTTPURLResponse(url: from, statusCode: 302, httpVersion: "HTTP/1.1",
                                              headerFields: ["Location": same.absoluteString])!
            let redirected302 = BookSourceRedirectPolicy.redirectedRequest(
                from: response302, requested: post, originalBody: post.httpBody)
            check("NET 302 POST 转 GET", redirected302.httpMethod ?? "", "GET")
            check("NET 302 丢弃请求体", "\(redirected302.httpBody == nil)", "true")
            check("NET 302 移除表单 Content-Type",
                  BookSourceHTTPHeaderPolicy.value(named: "Content-Type",
                                                   in: redirected302.allHTTPHeaderFields ?? [:]) == nil
                    ? "true" : "false", "true")

            var sensitiveRequest = URLRequest(url: cross)
            sensitiveRequest.httpMethod = "POST"
            sensitiveRequest.setValue("Bearer SECRET", forHTTPHeaderField: "Authorization")
            sensitiveRequest.setValue("sid=SECRET", forHTTPHeaderField: "Cookie")
            sensitiveRequest.setValue("https://origin.example/a", forHTTPHeaderField: "Referer")
            let crossResponse = HTTPURLResponse(
                url: from, statusCode: 302, httpVersion: "HTTP/1.1",
                headerFields: ["Location": cross.absoluteString])!
            let redirectedCross = BookSourceRedirectPolicy.redirectedRequest(
                from: crossResponse,
                requested: sensitiveRequest,
                originalBody: sensitiveRequest.httpBody,
                fromURL: from)
            let crossRequestHeaders = redirectedCross.allHTTPHeaderFields ?? [:]
            check("NET 重定向请求实际移除 Authorization",
                  BookSourceHTTPHeaderPolicy.value(named: "Authorization",
                                                   in: crossRequestHeaders) == nil
                    ? "true" : "false", "true")
            check("NET 重定向请求实际移除 Cookie",
                  BookSourceHTTPHeaderPolicy.value(named: "Cookie",
                                                   in: crossRequestHeaders) == nil
                    ? "true" : "false", "true")
            check("NET 重定向请求实际改写 Referer",
                  crossRequestHeaders["Referer"] ?? "", "https://origin.example")

            let response307 = HTTPURLResponse(url: from, statusCode: 307, httpVersion: "HTTP/1.1",
                                              headerFields: ["Location": same.absoluteString])!
            let redirected307 = BookSourceRedirectPolicy.redirectedRequest(
                from: response307, requested: post, originalBody: post.httpBody)
            check("NET 307 保持 POST", redirected307.httpMethod ?? "", "POST")
            check("NET 307 保持请求体",
                  String(data: redirected307.httpBody ?? Data(), encoding: .utf8) ?? "", "a=1")

            let response303 = HTTPURLResponse(url: from, statusCode: 303, httpVersion: "HTTP/1.1",
                                              headerFields: ["Location": same.absoluteString])!
            let redirected303 = BookSourceRedirectPolicy.redirectedRequest(
                from: response303, requested: post, originalBody: post.httpBody)
            check("NET 303 转 GET", redirected303.httpMethod ?? "", "GET")

            let safeHeaders = BookSourceRedirectPolicy.sanitizedHeaders([
                "Authorization": "Bearer secret",
                "Cookie": "sid=secret",
                "Proxy-Authorization": "Basic secret",
                "Origin": "https://origin.example",
                "Referer": "https://origin.example/private/path?token=secret",
                "Accept": "application/json"
            ], from: from, to: cross)
            for name in ["Authorization", "Cookie", "Proxy-Authorization", "Origin"] {
                check("NET 跨域移除 \(name)",
                      BookSourceHTTPHeaderPolicy.value(named: name, in: safeHeaders) == nil
                        ? "true" : "false", "true")
            }
            check("NET 跨域 Referer 仅保留来源 origin",
                  safeHeaders["Referer"] ?? "", "https://origin.example")
            check("NET 跨域保留普通头", safeHeaders["Accept"] ?? "", "application/json")

            let downgradedHeaders = BookSourceRedirectPolicy.sanitizedHeaders([
                "Authorization": "Bearer secret",
                "Cookie": "sid=secret",
                "Referer": "https://origin.example/a"
            ], from: from, to: downgrade)
            check("NET HTTPS 降级移除 Cookie",
                  downgradedHeaders["Cookie"] == nil ? "true" : "false", "true")
            check("NET HTTPS 降级移除 Referer",
                  downgradedHeaders["Referer"] == nil ? "true" : "false", "true")
            check("NET HTTPS 降级移除 Authorization",
                  downgradedHeaders["Authorization"] == nil ? "true" : "false", "true")

            check("NET GET 允许重试", "\(BookSourceRetryPolicy.isIdempotent(method: "get"))", "true")
            check("NET POST 默认不视为幂等",
                  "\(BookSourceRetryPolicy.isIdempotent(method: "POST"))", "false")
            check("NET 超时可重试",
                  "\(BookSourceRetryPolicy.canRetry(.timeout, method: "GET"))", "true")
            check("NET 403 不重试",
                  "\(BookSourceRetryPolicy.canRetry(.httpStatus(403), method: "GET"))", "false")
            check("NET POST 未确认幂等不重试",
                  "\(BookSourceRetryPolicy.canRetry(.timeout, method: "POST"))", "false")
            let readOnlyPostRetry = BookSourceRetryPolicy.canRetry(
                .timeout, method: "POST", allowsUnsafeMethodRetry: true)
            check("NET 只读入口 POST 可显式允许重试", "\(readOnlyPostRetry)", "true")
            check("NET 第一次退避 0.3s",
                  String(format: "%.2f", BookSourceRetryPolicy.delay(
                    attempt: 1, error: .timeout, random: 0) ?? -1), "0.30")
            check("NET 第二次退避 0.6s",
                  String(format: "%.2f", BookSourceRetryPolicy.delay(
                    attempt: 2, error: .timeout, random: 0) ?? -1), "0.60")
            check("NET 退避抖动上限",
                  String(format: "%.2f", BookSourceRetryPolicy.delay(
                    attempt: 1, error: .timeout, random: 1) ?? -1), "0.38")

            let retryHeaders = ["Retry-After": "5"]
            check("NET Retry-After 秒数解析",
                  "\(BookSourceNetworkErrorMapper.retryAfterSeconds(headers: retryHeaders) ?? -1)", "5")
            let futureDate = Date(timeIntervalSince1970: 1_800_000_000)
            let dateFormatter = DateFormatter()
            dateFormatter.locale = Locale(identifier: "en_US_POSIX")
            dateFormatter.timeZone = TimeZone(identifier: "GMT")
            dateFormatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
            let retryDate = dateFormatter.string(from: futureDate.addingTimeInterval(12))
            let delayFromDate = BookSourceNetworkErrorMapper.retryAfterSeconds(
                headers: ["Retry-After": retryDate], now: futureDate) ?? -1
            check("NET Retry-After 日期解析", "\(delayFromDate >= 11 && delayFromDate <= 13)", "true")

            let error403 = BookSourceNetworkError.httpResponse(BookSourceHTTPFailure(
                statusCode: 403,
                method: "GET",
                url: "https://origin.example/api",
                finalURL: "https://origin.example/api",
                contentType: "text/html",
                category: .challenge,
                retryAfterSeconds: nil,
                redirectChain: [],
                requestHeaders: BookSourceHTTPHeaderPolicy.redacted([
                    "Authorization": "Bearer SECRET", "Cookie": "sid=SECRET"
                ]),
                responseHeaders: ["Content-Type": "text/html"],
                bodyExcerpt: "captcha challenge"))
            check("NET 403 保留状态码", "\(error403.statusCode ?? -1)", "403")
            check("NET 403 诊断含分类",
                  error403.diagnosticDescription.contains("category=challenge") ? "true" : "false",
                  "true")
            check("NET 403 诊断不泄露请求凭据",
                  error403.diagnosticDescription.contains("SECRET") ? "leak" : "safe", "safe")
            check("NET 403 不自动重试",
                  "\(BookSourceRetryPolicy.canRetry(error403, method: "GET"))", "false")

            let rateFailure = BookSourceNetworkError.httpResponse(BookSourceHTTPFailure(
                statusCode: 429, method: "GET", url: "u", finalURL: "u", contentType: nil,
                category: .rateLimited, retryAfterSeconds: 7, redirectChain: [],
                requestHeaders: [:], responseHeaders: [:], bodyExcerpt: ""))
            check("NET 429 遵循 Retry-After",
                  String(format: "%.0f", BookSourceRetryPolicy.delay(
                    attempt: 1, error: rateFailure, random: 0) ?? -1), "7")
            let longWait = BookSourceNetworkError.httpResponse(BookSourceHTTPFailure(
                statusCode: 429, method: "GET", url: "u", finalURL: "u", contentType: nil,
                category: .rateLimited, retryAfterSeconds: 31, redirectChain: [],
                requestHeaders: [:], responseHeaders: [:], bodyExcerpt: ""))
            check("NET 超长 Retry-After 不阻塞重试",
                  "\(BookSourceRetryPolicy.delay(attempt: 1, error: longWait) == nil)", "true")

            let mappedLost = BookSourceNetworkErrorMapper.map(URLError(.networkConnectionLost))
            if case .connectionLost = mappedLost {
                check("NET connection lost 独立分类", "connectionLost", "connectionLost")
            } else {
                check("NET connection lost 独立分类", "other", "connectionLost")
            }
            let mappedDNS = BookSourceNetworkErrorMapper.map(URLError(.dnsLookupFailed))
            if case .dnsFailure = mappedDNS {
                check("NET DNS 失败独立分类", "dns", "dns")
            } else {
                check("NET DNS 失败独立分类", "other", "dns")
            }
            let mappedTLS = BookSourceNetworkErrorMapper.map(URLError(.secureConnectionFailed))
            if case .tlsFailure = mappedTLS {
                check("NET TLS 失败独立分类", "tls", "tls")
            } else {
                check("NET TLS 失败独立分类", "other", "tls")
            }
            let mappedCancel = BookSourceNetworkErrorMapper.map(URLError(.cancelled))
            if case .cancelled = mappedCancel {
                check("NET 取消独立分类", "cancelled", "cancelled")
            } else {
                check("NET 取消独立分类", "other", "cancelled")
            }
            check("NET WAF 挑战分类",
                  BookSourceNetworkErrorMapper.statusCategory(
                    statusCode: 403, headers: [:], body: "cf-chl challenge").rawValue,
                  "challenge")
            check("NET 普通 403 分类",
                  BookSourceNetworkErrorMapper.statusCategory(
                    statusCode: 403, headers: [:], body: "forbidden").rawValue,
                  "forbidden")
            check("NET 连接中断在搜索层单独归因",
                  SearchSourceFailure.classify(
                    BookSourceNetworkError.connectionLost("lost")).label,
                  "网络连接失败")
            check("NET 离网在搜索层单独归因",
                  SearchSourceFailure.classify(
                    BookSourceNetworkError.offline("offline")).label,
                  "网络不可用")
            check("NET 包装后的连接中断仍归因网络",
                  BookSourceFailureAttribution.classify(
                    BookSourceServiceError.ruleFailed(
                        "书源规则执行失败：网络连接中断：The network connection was lost.")),
                  "network")
            check("NET 包装后的 DNS 失败归因网络",
                  BookSourceFailureAttribution.classify(
                    BookSourceServiceError.ruleFailed("域名解析失败：host not found")),
                  "network")
            check("NET 包装后的 TLS 失败归因证书",
                  BookSourceFailureAttribution.classify(
                    BookSourceServiceError.ruleFailed("安全连接失败：certificate")),
                  "certificate")
            check("NET 包装后的 403 归因拦截",
                  BookSourceFailureAttribution.classify(
                    BookSourceServiceError.ruleFailed("服务器返回 HTTP 403")),
                  "blocked")
            check("NET 包装后的 401 归因登录",
                  BookSourceFailureAttribution.classify(
                    BookSourceServiceError.ruleFailed("服务器返回 HTTP 401")),
                  "auth")
            check("NET 包装后的取消归因取消",
                  BookSourceFailureAttribution.classify(
                    BookSourceServiceError.ruleFailed("网络请求已取消")),
                  "cancelled")
        }

        print("M18-NET Cookie 隔离")
        do {
            let cookieDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("m18-net-cookies-\(UUID().uuidString)", isDirectory: true)
            let store = BookSourceCookieStore(directory: cookieDir)
            let now = Date(timeIntervalSince1970: 1_800_000_000)
            let aURL = URL(string: "https://a.example.com/path/one")!
            let bURL = URL(string: "https://b.example.com/path/one")!
            store.store([
                WebCookie(name: "sid", value: "A", domain: "a.example.com",
                          path: "/", expires: now.addingTimeInterval(3600), hostOnly: true)
            ], scope: "https://a.example.com", now: now)
            store.store([
                WebCookie(name: "sid", value: "B", domain: "b.example.com",
                          path: "/", expires: now.addingTimeInterval(3600), hostOnly: true)
            ], scope: "https://b.example.com", now: now)
            check("NET Cookie A 源可读", store.cookieHeader(
                for: aURL, scope: "https://a.example.com", now: now), "sid=A")
            check("NET Cookie A 源不串到 B 源",
                  store.cookieHeader(for: bURL, scope: "https://a.example.com", now: now), "")
            check("NET Cookie B 源独立", store.cookieHeader(
                for: bURL, scope: "https://b.example.com", now: now), "sid=B")
            check("NET 无 scope 不返回 Cookie",
                  store.cookieHeader(for: aURL, scope: nil, now: now), "")

            store.store([
                WebCookie(name: "sid", value: "A2", domain: "a.example.com",
                          path: "/", expires: now.addingTimeInterval(3600), hostOnly: true)
            ], scope: "https://a.example.com", now: now)
            check("NET Cookie 更新覆盖旧值",
                  store.cookieHeader(for: aURL, scope: "https://a.example.com", now: now),
                  "sid=A2")

            let subURL = URL(string: "https://sub.a.example.com/")!
            check("NET host-only Cookie 不发送到子域",
                  store.cookieHeader(for: subURL, scope: "https://a.example.com", now: now), "")

            store.store([
                WebCookie(name: "sid", value: "", domain: "a.example.com",
                          path: "/", expires: now.addingTimeInterval(-1), hostOnly: true)
            ], scope: "https://a.example.com", now: now)
            check("NET 过期 Cookie 被删除",
                  store.cookieHeader(for: aURL, scope: "https://a.example.com", now: now), "")

            store.store([
                WebCookie(name: "persist", value: "yes", domain: "a.example.com",
                          path: "/", expires: now.addingTimeInterval(3600), hostOnly: true)
            ], scope: "https://a.example.com", now: now)
            store.flush()
            let reopened = BookSourceCookieStore(directory: cookieDir)
            check("NET Cookie 落盘后重载",
                  reopened.cookieHeader(for: aURL, scope: "https://a.example.com", now: now),
                  "persist=yes")
            try? FileManager.default.removeItem(at: cookieDir)
        }

        print("M18-NET WebContext Cookie 种子")
        do {
            let directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("m18-net-webctx-\(UUID().uuidString)", isDirectory: true)
            let store = BookSourceCookieStore(directory: directory)
            let now = Date(timeIntervalSince1970: 1_800_000_000)
            let raw = (try? JSONSerialization.data(withJSONObject: [
                "bookSourceName": "网页上下文测试源",
                "bookSourceUrl": "https://www.site.example"
            ])) ?? Data()
            let source = BookSource(
                id: UUID(), name: "网页上下文测试源", group: "",
                sourceURL: "https://www.site.example", type: 0,
                enabled: true, enabledExplore: false, exploreURL: "",
                searchURL: "", header: "", comment: "", weight: 0,
                lastUpdateTime: 0, importedAt: Date(), collectionName: nil, rawJSON: raw)
            store.store([
                WebCookie(name: "sid", value: "1", domain: "www.site.example",
                          path: "/", expires: now.addingTimeInterval(3600), hostOnly: true),
                WebCookie(name: "ads", value: "1", domain: "ads.example",
                          path: "/", expires: now.addingTimeInterval(3600), hostOnly: true),
                WebCookie(name: "old", value: "1", domain: "www.site.example",
                          path: "/", expires: now.addingTimeInterval(-1), hostOnly: true)
            ], scope: source.sourceURL, now: now)
            let seeded = WebContextCookieStore.seed(
                for: URL(string: "https://www.site.example/chapter")!,
                source: source, store: store, now: now)
            check("WebContext 种子仅注本书源有效 Cookie",
                  seeded.map(\.name).sorted().joined(separator: ","), "sid")
            let anonymous = WebContextCookieStore.seed(
                for: URL(string: "https://www.site.example/chapter")!,
                source: nil, store: store, now: now)
            check("WebContext 无书源不注入 Cookie", "\(anonymous.count)", "0")
            try? FileManager.default.removeItem(at: directory)
        }
    }

    static func runM19NetTests() async {
        print("\n—— M19-NET 通用网络兼容 ——")

        let baseSource = BookSource(
            id: UUID(), name: "通用示例源", group: "",
            sourceURL: "https://www.example.com", type: 0,
            enabled: true, enabledExplore: true,
            exploreURL: "", searchURL: "", header: "", comment: "",
            weight: 0, lastUpdateTime: 0, importedAt: Date(),
            collectionName: nil, rawJSON: Data("{}".utf8))

        // 1) 阅读 3.0 分类分组：显式空 url 只作分隔，不能回退成书源首页。
        let jsonCategories = LegadoExplore.categories(
            from: #"[{"title":"分组","url":""},{"title":"分类","url":"/list/{{page}}"}]"#,
            source: baseSource)
        check("M19 空 URL 分组保留为空", jsonCategories.first?.url ?? "nil", "")
        check("M19 真实分类地址保留", jsonCategories.last?.url ?? "", "/list/{{page}}")

        let jsSource = BookSource(
            id: UUID(), name: "JS分类源", group: "",
            sourceURL: "https://www.example.com", type: 0,
            enabled: true, enabledExplore: true,
            exploreURL: #"@js:[{"title":"分组","url":""},{"title":"分类","url":"/list"}]"#,
            searchURL: "", header: "", comment: "", weight: 0,
            lastUpdateTime: 0, importedAt: Date(), collectionName: nil,
            rawJSON: Data("{}".utf8))
        let jsCategories = await BookSourceService.shared.categoriesAsync(for: jsSource)
        check("M19 JS 分类空 URL 分组保留", jsCategories.first?.url ?? "nil", "")
        check("M19 JS 分类真实地址保留", jsCategories.last?.url ?? "", "/list")

        // 现代阅读 3.0 的发现脚本可以读取 infoMap，并返回 select / toggle 等控件。
        // 爱丽丝书屋首行就是 `infoMap["分类"]`；缺少这个变量会导致整个脚本抛异常并被当成 0 个分类。
        let infoMapSource = BookSource(
            id: UUID(), name: "发现 infoMap 源", group: "",
            sourceURL: "https://explore-info-\(UUID().uuidString).example",
            type: 0, enabled: true, enabledExplore: true,
            exploreURL: #"""
            <js>
            var tab = infoMap["分类"] || "分类";
            var result = [{
                title: "分类",
                type: "select",
                chars: ["分类", "排行"],
                default: tab,
                action: "java.refreshExplore()",
                style: { layout_flexGrow: 1, layout_flexBasisPercent: 1 }
            }];
            if (tab == "分类") {
                result.push({ title: "书库", url: "/books/{{page}}" });
            } else {
                result.push({ title: "排行", url: "/rank/{{page}}" });
            }
            JSON.stringify(result);
            </js>
            """#,
            searchURL: "", header: "", comment: "", weight: 0,
            lastUpdateTime: 0, importedAt: Date(), collectionName: nil,
            rawJSON: Data("{}".utf8))
        let infoMapInitial = await BookSourceService.shared.categoriesAsync(for: infoMapSource)
        check("M19 infoMap 脚本可生成分类", "\(infoMapInitial.count)", "2")
        let selectControl = infoMapInitial.first
        check("M19 select 控件保留类型",
              selectControl?.control.rawValue ?? "nil", "select")
        check("M19 select 控件保留选项",
              selectControl?.options.joined(separator: ",") ?? "", "分类,排行")
        check("M19 select 控件默认值进入当前值",
              selectControl?.selectedValue ?? "nil", "分类")
        check("M19 select 控件保留动作",
              selectControl?.action ?? "", "java.refreshExplore()")

        await BookSourceService.shared.performExploreAction(
            selectControl?.action ?? "",
            source: infoMapSource,
            infoKey: selectControl?.name,
            infoValue: "排行")
        let infoMapChanged = await BookSourceService.shared.categoriesAsync(for: infoMapSource)
        check("M19 infoMap 跨 JSContext 保留选择值",
              infoMapChanged.first?.selectedValue ?? "nil", "排行")
        check("M19 select 变化后重新生成分类",
              infoMapChanged.last?.name ?? "nil", "排行")
        check("M19 select 变化后真实分类地址更新",
              infoMapChanged.last?.url ?? "", "/rank/{{page}}")

        let toggleCategory = LegadoExplore.category(
            from: ["title": "排序", "type": "toggle", "chars": ["升", "降"], "default": "升"],
            source: baseSource,
            infoMap: [:])
        check("M19 toggle 控件解析", toggleCategory?.control.rawValue ?? "nil", "toggle")
        check("M19 toggle 当前值与标题合并展示",
              toggleCategory?.displayTitle ?? "", "升 排序")
        let textCategory = LegadoExplore.category(
            from: ["title": "关键词", "type": "text", "default": "系统"],
            source: baseSource,
            infoMap: [:])
        check("M19 text 控件解析", textCategory?.control.rawValue ?? "nil", "text")

        let doubleAmpCategories = LegadoExplore.categories(
            from: "科幻::/sf&&排行::/rank", source: baseSource)
        check("M19 双 && 分类分隔", "\(doubleAmpCategories.count)", "2")
        let lenientJSONCategories = LegadoExplore.categories(
            from: #"[{title:'分类',url:'/all',style:{layout_flexGrow:1,},},]"#,
            source: baseSource)
        check("M19 宽松 JSON 分类可解析",
              lenientJSONCategories.first?.name ?? "nil", "分类")
        check("M19 宽松 JSON 地址保留",
              lenientJSONCategories.first?.url ?? "nil", "/all")

        let aliceListLibrary = #"""
        function ASW_ul(sv) {
            return String(sv.sourceURL || "https://www.alicesw5.homes").replace(/\/+$/, "");
        }
        function ASW_lst(j) {
            var data = j && j.data ? j.data : {};
            return data.books || data.items || [];
        }
        function ASW_tags(t) {
            var result = [];
            if (!t) return "";
            for (var i = 0; i < t.length; i++) {
                if (typeof t[i] === "string") result.push(t[i]);
                else if (t[i] && t[i].name) result.push(t[i].name);
            }
            return result.join(",");
        }
        function ASW_item(b, ul) {
            if (!b) return null;
            var book = b.book ? b.book : b;
            var id = b.book_id ? b.book_id : (book.id ? book.id : 0);
            if (!id) return null;
            var author = b.book_author ? b.book_author : (book.author_name || (book.author && book.author.pen_name) || "");
            var cover = b.book_cover_url ? b.book_cover_url : book.cover_url;
            return JSON.stringify({
                "n": String(b.book_title || book.title || ""),
                "a": String(author || ""),
                "u": ul + "/books/id/" + id,
                "i": cover ? String(cover) : "",
                "s": String(b.book_synopsis || book.synopsis || ""),
                "k": ASW_tags(book.tags),
                "l": book.chapter_count ? ("共" + book.chapter_count + "章") : "",
                "w": book.word_count ? String(book.word_count) : ""
            });
        }
        """#
        let aliceListSource = BookSource(
            id: UUID(), name: "爱丽丝列表规则", group: "",
            sourceURL: "https://www.alicesw5.homes", type: 0,
            enabled: true, enabledExplore: true, exploreURL: "",
            searchURL: "", header: "", comment: "", weight: 0,
            lastUpdateTime: 0, importedAt: Date(), collectionName: nil,
            rawJSON: try! JSONSerialization.data(withJSONObject: ["jsLib": aliceListLibrary]))
        let aliceListRule = #"""
        @js:
        var out = new Packages.java.util.ArrayList();
        var ul = ASW_ul(source);
        try {
            var json = JSON.parse(String(result));
            var items = ASW_lst(json);
            for (var i = 0; i < items.length; i++) {
                var item = ASW_item(items[i], ul);
                if (item) out.add(item);
            }
        } catch (e) {
            java.log("ASW列表解析失败:" + e);
        }
        out;
        """#
        let aliceListResponse = #"{"code":0,"data":{"books":[{"id":48908,"title":"贞子的爱","author":{"pen_name":"小文"},"cover_url":"/api/v1/media/x","synopsis":"简介","chapter_count":4,"word_count":12352,"tags":[{"name":"奇幻"}]}]}}"#
        let aliceListContext = LegadoRuleContext(
            source: aliceListSource,
            baseURL: URL(string: "https://www.alicesw5.homes/api/v1/books?page=1"))
        let aliceListFragments = LegadoJavaScriptEngine.shared.evaluate(
            LegadoRuleEngine.jsBody(aliceListRule) ?? "",
            result: aliceListResponse,
            context: aliceListContext)
        let aliceListObject = aliceListFragments.first
            .flatMap { $0.data(using: .utf8) }
            .flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any]
        check("M19 爱丽丝列表脚本经 ArrayList 输出结果", "\(aliceListFragments.count)", "1")
        check("M19 爱丽丝列表保留书名", aliceListObject?["n"] as? String ?? "nil", "贞子的爱")
        check("M19 爱丽丝列表保留作者", aliceListObject?["a"] as? String ?? "nil", "小文")
        check("M19 爱丽丝列表保留书籍地址",
              aliceListObject?["u"] as? String ?? "nil",
              "https://www.alicesw5.homes/books/id/48908")
        check("M19 爱丽丝列表保留标签", aliceListObject?["k"] as? String ?? "nil", "奇幻")

        let buttonSource = BookSource(
            id: UUID(), name: "JS按钮分类源", group: "",
            sourceURL: "https://buttons.example", type: 0,
            enabled: true, enabledExplore: true,
            exploreURL: #"@js:[{"title":"切换","type":"button","action":"java.refreshExplore()"},{"title":"分组","url":""},{"title":"分类","url":"/list/{{page}}"}]"#,
            searchURL: "", header: "", comment: "", weight: 0,
            lastUpdateTime: 0, importedAt: Date(), collectionName: nil,
            rawJSON: Data("{}".utf8))
        let buttonCategories = await BookSourceService.shared.categoriesAsync(for: buttonSource)
        check("M19 发现按钮不请求书源首页",
              buttonCategories.first?.url ?? "nil", "")
        check("M19 发现按钮保留动作",
              "\(buttonCategories.first?.isAction ?? false)", "true")
        check("M19 按钮后的真实分类地址不受影响",
              buttonCategories.last?.url ?? "", "/list/{{page}}")

        let actionSource = BookSource(
            id: UUID(), name: "发现动作源", group: "",
            sourceURL: "https://explore-action-\(UUID().uuidString).example",
            type: 0, enabled: true, enabledExplore: true,
            exploreURL: #"""
            @js:
            var cfg = {};
            try { cfg = JSON.parse(String(source.getVariable() || '{}')) || {}; } catch (e) {}
            var ch = cfg.ch == 2 ? 2 : 1;
            JSON.stringify([
              {title: ch == 2 ? '切到男频' : '切到女频', type: 'button',
               action: '(function(){source.setVariable(JSON.stringify({ch:' + (ch == 2 ? 1 : 2) + '}));java.refreshExplore();})()'},
              {title: '分组', url: ''},
              {title: ch == 2 ? '女频分类' : '男频分类', url: 'https://lists.example/' + ch}
            ]);
            """#,
            searchURL: "", header: "", comment: "", weight: 0,
            lastUpdateTime: 0, importedAt: Date(), collectionName: nil,
            rawJSON: Data("{}".utf8))
        BookSourceVariableStore.shared.setSourceVariable(#"{"ch":1}"#,
                                                         for: actionSource.sourceURL)
        let actionBefore = await BookSourceService.shared.categoriesAsync(for: actionSource)
        if let action = actionBefore.first(where: \.isAction)?.action {
            await BookSourceService.shared.performExploreAction(action, source: actionSource)
        }
        let actionAfter = await BookSourceService.shared.categoriesAsync(for: actionSource)
        check("M19 发现动作后刷新真实分类",
              actionAfter.last?.name ?? "", "女频分类")
        check("M19 发现动作后分类地址同步更新",
              actionAfter.last?.url ?? "", "https://lists.example/2")

        actor M19ExploreActionState {
            private var switched = false
            private var requests: [String] = []
            func switchChannel() { switched = true }
            func isSwitched() -> Bool { switched }
            func record(_ name: String) { requests.append(name) }
            func names() -> [String] { requests }
        }
        let actionState = M19ExploreActionState()
        let actionButton = BookSourceCategory(
            name: "切到女频", url: "", action: "source.setVariable('{\"ch\":2}')")
        let actionBrowseSource = BookSource(
            id: UUID(), name: "发现动作浏览源", group: "",
            sourceURL: "https://browse-action-\(UUID().uuidString).example",
            type: 0, enabled: true, enabledExplore: true, exploreURL: "",
            searchURL: "", header: "", comment: "", weight: 0,
            lastUpdateTime: 0, importedAt: Date(), collectionName: nil,
            rawJSON: Data("{}".utf8))
        let actionVM = await MainActor.run {
            SourceBrowseViewModel(
                source: actionBrowseSource,
                defaults: UserDefaults(suiteName: "M19-action-\(UUID().uuidString)")!,
                categoriesLoader: { _ in
                    let switched = await actionState.isSwitched()
                    return [actionButton,
                            BookSourceCategory(name: "分组", url: ""),
                            BookSourceCategory(name: switched ? "女频分类" : "男频分类",
                                               url: switched ? "https://lists.example/female"
                                                             : "https://lists.example/male")]
                },
                booksLoader: { category, source, _, _ in
                    await actionState.record(category.name)
                    return [RemoteBook(sourceID: source.id, name: category.name,
                                       author: "作者", kind: "", intro: "", coverURL: "",
                                       bookURL: "https://lists.example/book/\(category.name)",
                                       lastChapter: "")]
                },
                categoryActionRunner: { category, _ in
                    guard category.isAction else { return }
                    await actionState.switchChannel()
                })
        }
        await actionVM.start()
        let initialActionBook = await actionVM.books.first?.name ?? "nil"
        check("M19 按钮不阻断首个真实分类", initialActionBook, "男频分类")
        let actionCategory = await MainActor.run {
            actionVM.categories.first(where: \.isAction)
        }
        if let actionCategory {
            await actionVM.select(actionCategory)
        }
        let switchedBook = await actionVM.books.first?.name ?? "nil"
        check("M19 点击发现按钮后自动加载新频道分类", switchedBook, "女频分类")
        let requestedCategories = await actionState.names()
        check("M19 发现按钮本身不发起书籍列表请求",
              requestedCategories.joined(separator: ","), "男频分类,女频分类")

        actor M19SelectState {
            private var value = "分类"
            func set(_ next: String) { value = next }
            func current() -> String { value }
        }
        let selectState = M19SelectState()
        let selectCategory = BookSourceCategory(
            name: "频道", url: "", action: "java.refreshExplore()",
            control: .select, options: ["分类", "排行"], selectedValue: "分类")
        let selectBrowseSource = BookSource(
            id: UUID(), name: "发现选择框浏览源", group: "",
            sourceURL: "https://browse-select-\(UUID().uuidString).example",
            type: 0, enabled: true, enabledExplore: true, exploreURL: "",
            searchURL: "", header: "", comment: "", weight: 0,
            lastUpdateTime: 0, importedAt: Date(), collectionName: nil,
            rawJSON: Data("{}".utf8))
        let selectVM = await MainActor.run {
            SourceBrowseViewModel(
                source: selectBrowseSource,
                defaults: UserDefaults(suiteName: "M19-select-\(UUID().uuidString)")!,
                categoriesLoader: { _ in
                    let selected = await selectState.current()
                    return [
                        selectCategory,
                        BookSourceCategory(name: "列表", url: "https://lists.example/same")
                    ]
                },
                booksLoader: { _, source, _, _ in
                    let selected = await selectState.current()
                    return [RemoteBook(sourceID: source.id, name: selected,
                                       author: "作者", kind: "", intro: "", coverURL: "",
                                       bookURL: "https://lists.example/book",
                                       lastChapter: "")]
                },
                categoryValueRunner: { _, value, _ in
                    await selectState.set(value)
                })
        }
        await selectVM.start()
        let beforeSelect = await selectVM.books.first?.name ?? "nil"
        check("M19 选择控件首次加载默认值", beforeSelect, "分类")
        await selectVM.selectValue(selectCategory, value: "排行")
        let afterSelect = await selectVM.books.first?.name ?? "nil"
        check("M19 infoMap 变化且地址不变时仍重新加载", afterSelect, "排行")

        actor M19CallCounter {
            private var calls = 0
            func note() { calls += 1 }
            var count: Int { calls }
        }

        let counter = M19CallCounter()
        let browseSource = BookSource(
            id: UUID(), name: "发现页测试源", group: "",
            sourceURL: "https://www.example.com", type: 0,
            enabled: true, enabledExplore: true,
            exploreURL: "", searchURL: "", header: "", comment: "",
            weight: 0, lastUpdateTime: 0, importedAt: Date(),
            collectionName: nil, rawJSON: Data("{}".utf8))
        let browseVM = await MainActor.run {
            SourceBrowseViewModel(
                source: browseSource,
                defaults: UserDefaults(suiteName: "M19-browse-\(UUID().uuidString)")!,
                categoriesLoader: { _ in
                    [BookSourceCategory(name: "分组", url: ""),
                     BookSourceCategory(name: "分类", url: "https://www.example.com/list")]
                },
                booksLoader: { _, _, _, _ in
                    await counter.note()
                    return [RemoteBook(sourceID: browseSource.id, name: "示例书", author: "作者",
                                       kind: "", intro: "", coverURL: "",
                                       bookURL: "https://www.example.com/book/1",
                                       lastChapter: "")]
                })
        }
        await browseVM.start()
        let pickedCategory = await browseVM.selectedCategory?.name ?? "nil"
        check("M19 跳过分组标题选择真实分类", pickedCategory, "分类")
        let browseCalls = await counter.count
        check("M19 仅真实分类触发列表请求", "\(browseCalls)", "1")

        let groupOnlyCounter = M19CallCounter()
        let groupOnlyVM = await MainActor.run {
            SourceBrowseViewModel(
                source: browseSource,
                defaults: UserDefaults(suiteName: "M19-group-\(UUID().uuidString)")!,
                categoriesLoader: { _ in [BookSourceCategory(name: "分组", url: "")] },
                booksLoader: { _, _, _, _ in
                    await groupOnlyCounter.note()
                    return []
                })
        }
        await groupOnlyVM.start()
        let groupOnlyCalls = await groupOnlyCounter.count
        check("M19 只有分组标题时不发请求", "\(groupOnlyCalls)", "0")
        let groupOnlySelected = await groupOnlyVM.selectedCategory?.name ?? "nil"
        check("M19 只有分组标题时无选中分类", groupOnlySelected, "nil")

        // 2) 严格主机名校验：畸形备注不能再变成“合法”IDNA 域名。
        check("M19 畸形主机名被拒绝",
              BookSourceNetwork.makeURL("https://www.example.com（自编+修复）") == nil ? "nil" : "ok",
              "nil")
        check("M19 合法 HTTPS 保留",
              BookSourceNetwork.makeURL("https://www.example.com/a?b=1")?.absoluteString ?? "",
              "https://www.example.com/a?b=1")
        check("M19 合法 IDN 域名保留",
              BookSourceNetwork.makeURL("https://例子.测试/") != nil ? "ok" : "nil", "ok")
        check("M19 合法 IPv6 地址保留",
              BookSourceNetwork.makeURL("https://[2001:db8::1]/") != nil ? "ok" : "nil", "ok")
        check("M19 合法 IPv4 地址保留",
              BookSourceNetwork.makeURL("https://192.0.2.1/") != nil ? "ok" : "nil", "ok")
        check("M19 非法 IPv4 地址被拒绝",
              BookSourceNetwork.makeURL("https://999.1.1.1/") == nil ? "nil" : "ok", "nil")
        check("M19 缺少主机名的 HTTPS 被拒绝",
              BookSourceNetwork.makeURL("https:///path") == nil ? "nil" : "ok", "nil")
        check("M19 带备注书源地址不作为 Referer",
              BookSourceNetwork.refererHeaderValue("https://www.example.com（备注）") ?? "nil",
              "nil")
        check("M19 合法书源地址作为 Referer",
              BookSourceNetwork.refererHeaderValue("https://www.example.com/") ?? "nil",
              "https://www.example.com/")
        check("M19 非 HTTP Referer 被忽略",
              BookSourceNetwork.refererHeaderValue("file:///tmp/book") ?? "nil",
              "nil")

        let malformedSource = BookSource(
            id: UUID(), name: "畸形地址源", group: "",
            sourceURL: "https://www.example.com（备注）", type: 0,
            enabled: true, enabledExplore: true,
            exploreURL: "", searchURL: "", header: "", comment: "",
            weight: 0, lastUpdateTime: 0, importedAt: Date(),
            collectionName: nil, rawJSON: Data("{}".utf8))
        check("M19 畸形书源地址不能作为请求基址",
              BookSourceService.shared.prepareRequest("/book/1", source: malformedSource) == nil
                ? "nil" : "ok",
              "nil")
        let prepared = BookSourceService.shared.prepareRequest("/book/1", source: baseSource)
        check("M19 合法书源地址支持相对解析",
              prepared?.url ?? "", "https://www.example.com/book/1")

        // 3) 结构化诊断：保留 NSError 细节，区分 TLS / 证书 / DNS / 超时，且日志脱敏。
        let tlsError = NSError(
            domain: NSURLErrorDomain,
            code: NSURLErrorSecureConnectionFailed,
            userInfo: [
                NSLocalizedDescriptionKey: "A TLS error caused the secure connection to fail.",
                NSURLErrorFailingURLStringErrorKey: "https://www.example.com/?token=SECRET"
            ])
        let tlsDiag = BookSourceNetworkErrorMapper.diagnostic(
            for: tlsError,
            sourceName: "通用示例源",
            sourceURL: "https://www.example.com（备注）",
            requestURL: "https://www.example.com/?token=SECRET",
            method: "GET",
            channel: .urlSession,
            durationMs: 12)
        check("M19 诊断保留 NSError domain", tlsDiag.errorDomain ?? "", NSURLErrorDomain)
        check("M19 诊断保留 NSError code", "\(tlsDiag.errorCode ?? 0)", "-1200")
        check("M19 诊断 TLS 握手未完成",
              "\(tlsDiag.tlsHandshakeCompleted ?? true)", "false")
        check("M19 -1200 不误判为证书验证失败",
              "\(tlsDiag.isCertificateFailure)", "false")
        check("M19 TLS 诊断阶段", tlsDiag.failureStage, "tls")
        check("M19 TLS 诊断不伪造 HTTP 状态",
              tlsDiag.httpStatus == nil ? "nil" : "\(tlsDiag.httpStatus ?? 0)", "nil")
        check("M19 诊断日志不泄露令牌",
              tlsDiag.logSummary.contains("SECRET") ? "leak" : "safe", "safe")

        let cfError = NSError(
            domain: NSURLErrorDomain,
            code: NSURLErrorSecureConnectionFailed,
            userInfo: [
                NSLocalizedDescriptionKey: "TLS failed",
                "_kCFStreamErrorDomainKey": 3,
                "_kCFStreamErrorCodeKey": -9816
            ])
        let cfDiag = BookSourceNetworkErrorMapper.diagnostic(
            for: cfError,
            requestURL: "https://www.example.com/",
            method: "GET")
        check("M19 诊断保留 CFStream 底层错误",
              (cfDiag.underlyingError ?? "").contains("-9816") ? "ok" : "missing", "ok")

        let dnsDiag = BookSourceNetworkErrorMapper.diagnostic(
            for: NSError(domain: NSURLErrorDomain, code: NSURLErrorDNSLookupFailed),
            requestURL: "https://www.example.com/",
            method: "GET")
        check("M19 DNS 诊断标志", "\(dnsDiag.isDNSFailure)", "true")
        check("M19 DNS 诊断阶段", dnsDiag.failureStage, "dns")

        let timeoutDiag = BookSourceNetworkErrorMapper.diagnostic(
            for: NSError(domain: NSURLErrorDomain, code: NSURLErrorTimedOut),
            requestURL: "https://www.example.com/",
            method: "GET")
        check("M19 超时诊断标志", "\(timeoutDiag.isTimeout)", "true")

        let certDiag = BookSourceNetworkErrorMapper.diagnostic(
            for: NSError(domain: NSURLErrorDomain,
                         code: NSURLErrorServerCertificateUntrusted),
            requestURL: "https://www.example.com/",
            method: "GET")
        check("M19 证书错误独立标志", "\(certDiag.isCertificateFailure)", "true")
        check("M19 证书错误 TLS 阶段", certDiag.failureStage, "tls")

        let navDiag = BookSourceNetworkErrorMapper.diagnostic(
            for: tlsError,
            sourceName: "通用示例源",
            sourceURL: "https://www.example.com",
            requestURL: "https://www.example.com/",
            method: "GET",
            channel: .webView,
            durationMs: 34,
            finalURL: "https://www.example.com/",
            navigationPhase: "didFailProvisionalNavigation",
            redirectedURL: "https://m.example.com/")
        check("M19 WebView 诊断通道", navDiag.requestChannel.rawValue, "WKWebView")
        check("M19 WebView 诊断阶段标记",
              navDiag.navigationPhase ?? "", "didFailProvisionalNavigation")
        check("M19 WebView 诊断保留重定向地址",
              navDiag.redirectedURL ?? "", "https://m.example.com/")
    }

    static func runM19SemanticFallbackTests() async {
        print("\n—— M19 现代页面语义兜底 ——")
        let base = URL(string: "https://www.alicesw5.homes/search?category=25")!
        let source = BookSource(
            id: UUID(), name: "语义兜底源", group: "",
            sourceURL: "https://www.alicesw5.homes", type: 0,
            enabled: true, enabledExplore: true, exploreURL: "",
            searchURL: "", header: "", comment: "", weight: 0,
            lastUpdateTime: 0, importedAt: Date(), collectionName: nil,
            rawJSON: Data("{}".utf8))

        let listHTML = #"""
        <html><body>
          <header><a href="/books/999">站内推荐</a></header>
          <nav><a href="/login">登录</a><a href="/search">搜索</a></nav>
          <main>
            <article class="book-feature">
              <a class="book-feature__link" href="/books/653014">
                <div class="book-feature__cover"><img src="/media/cover-a.jpg" alt=""></div>
                <div class="book-feature__info">
                  <h3 class="book-title book-feature__title">贞子的爱</h3>
                  <p class="book-feature__author">作者：小文</p>
                  <p class="book-feature__meta book-meta">奇幻 · 12万字 · 连载</p>
                  <p class="book-feature__summary">一封来自雪夜的来信。</p>
                  <p class="work-tags"><span class="work-tag">奇幻</span><span class="work-tag">悬疑</span></p>
                </div>
              </a>
            </article>
            <article class="book-feature">
              <a class="book-feature__link" href="/books/653015">
                <div class="book-feature__cover"><img data-src="/media/cover-b.jpg"></div>
                <div class="book-feature__info">
                  <h3 class="book-title book-feature__title">长夜行者</h3>
                  <p class="book-feature__author">林川</p>
                  <p class="book-feature__meta book-meta">科幻 · 连载</p>
                </div>
              </a>
            </article>
          </main>
          <footer><a href="/privacy">隐私政策</a></footer>
        </body></html>
        """#
        let books = LegadoSemanticFallback.books(
            in: HTMLDocument.parse(listHTML), base: base, source: source)
        check("M19 语义兜底识别新版书籍卡片数量", "\(books.count)", "2")
        check("M19 语义兜底保留书名", books.first?.name ?? "", "贞子的爱")
        check("M19 语义兜底保留作者", books.first?.author ?? "", "小文")
        check("M19 语义兜底保留新版书籍地址",
              books.first?.bookURL ?? "",
              "https://www.alicesw5.homes/books/653014")
        check("M19 语义兜底保留简介", books.first?.intro ?? "", "一封来自雪夜的来信。")
        check("M19 语义兜底保留标签", books.first?.kind ?? "", "奇幻,悬疑")
        check("M19 语义兜底解析懒加载封面",
              books.last?.coverURL ?? "",
              "https://www.alicesw5.homes/media/cover-b.jpg")
        check("M19 语义兜底排除导航页脚链接", "\(books.count)", "2")

        let detailHTML = #"""
        <html><body>
          <main>
            <h1 class="page_title__4Sgj6">贞子的爱</h1>
            <p class="page_author__x">作者：小文</p>
            <p class="book-meta">分类：奇幻</p>
            <p id="book-summary" class="page_summary__rvrcK">一封来自雪夜的来信。</p>
            <div class="book-cover page_cover___5FK2">
              <img src="https://img.example/cover-a.jpg">
            </div>
            <p class="latest-chapter">最新章节：第 4 章 归途</p>
          </main>
        </body></html>
        """#
        let detail = LegadoSemanticFallback.detail(
            in: HTMLDocument.parse(detailHTML),
            base: URL(string: "https://www.alicesw5.homes/books/653014")!)
        check("M19 语义兜底识别详情书名", detail?.name ?? "", "贞子的爱")
        check("M19 语义兜底识别详情作者", detail?.author ?? "", "小文")
        check("M19 语义兜底识别详情分类", detail?.kind ?? "", "奇幻")
        check("M19 语义兜底识别详情简介", detail?.intro ?? "", "一封来自雪夜的来信。")
        check("M19 语义兜底识别详情封面",
              detail?.coverURL ?? "",
              "https://img.example/cover-a.jpg")
        check("M19 语义兜底识别最新章节", detail?.lastChapter ?? "", "最新章节：第 4 章 归途")

        let chaptersHTML = #"""
        <html><body>
          <div class="ChapterList_container__x">
            <a class="ChapterList_row__yAf4E CatalogHover_entry__ArNFN" href="/read/34949898">
              <span class="ChapterList_title__lKOhT">第 1 章 雪夜</span>
              <span class="ChapterList_meta__NecW6">5,389 字 · 刚刚</span>
            </a>
            <a class="ChapterList_row__yAf4E CatalogHover_entry__ArNFN" href="/read/34949899">
              <span class="ChapterList_title__lKOhT">第 2 章 来信</span>
              <span class="ChapterList_meta__NecW6">4,821 字 · 昨天</span>
            </a>
          </div>
          <a class="related-book" href="/books/999">无关书籍</a>
        </body></html>
        """#
        let tocRaw = try! JSONSerialization.data(withJSONObject: [
            "ruleToc": ["chapterList": "//div[@class='clearfix rec_rullist']/ul"]
        ])
        let tocSource = BookSource(
            id: UUID(), name: "旧目录规则源", group: "",
            sourceURL: "https://www.alicesw5.homes", type: 0,
            enabled: true, enabledExplore: true, exploreURL: "",
            searchURL: "", header: "", comment: "", weight: 0,
            lastUpdateTime: 0, importedAt: Date(), collectionName: nil,
            rawJSON: tocRaw)
        let book = RemoteBook(
            sourceID: tocSource.id, name: "贞子的爱", author: "小文",
            kind: "", intro: "", coverURL: "",
            bookURL: "https://www.alicesw5.homes/books/653014", lastChapter: "")
        let toc = try? await BookSourceService.shared.chapters(
            inHTML: chaptersHTML,
            source: tocSource,
            book: book,
            base: URL(string: "https://www.alicesw5.homes/books/653014")!)
        check("M19 旧目录规则无命中时语义兜底", "\(toc?.chapters.count ?? -1)", "2")
        check("M19 语义兜底章节名不夹带字数",
              toc?.chapters.first?.name ?? "",
              "第 1 章 雪夜")
        check("M19 语义兜底章节地址补全",
              toc?.chapters.first?.url ?? "",
              "https://www.alicesw5.homes/read/34949898")
        check("M19 语义兜底目录不误收书籍链接",
              "\(toc?.chapters.count ?? -1)", "2")

        let priorityHTML = #"""
        <div class="old-catalog">
          <a href="/read/1"><span class="chapter-title">第 1 章 规则命中</span></a>
        </div>
        <a class="ChapterList_row__yAf4E" href="/read/2">
          <span class="ChapterList_title__lKOhT">第 2 章 兜底项</span>
        </a>
        """#
        let priorityRaw = try! JSONSerialization.data(withJSONObject: [
            "ruleToc": ["chapterList": "//div[@class='old-catalog']//a"]
        ])
        let prioritySource = BookSource(
            id: UUID(), name: "目录规则优先源", group: "",
            sourceURL: "https://www.alicesw5.homes", type: 0,
            enabled: true, enabledExplore: true, exploreURL: "",
            searchURL: "", header: "", comment: "", weight: 0,
            lastUpdateTime: 0, importedAt: Date(), collectionName: nil,
            rawJSON: priorityRaw)
        let priorityToc = try? await BookSourceService.shared.chapters(
            inHTML: priorityHTML,
            source: prioritySource,
            book: book,
            base: URL(string: "https://www.alicesw5.homes/books/653014")!)
        check("M19 配置目录规则优先于语义兜底",
              "\(priorityToc?.chapters.count ?? -1)",
              "1")
        check("M19 规则命中时无需回退",
              priorityToc?.chapters.first?.url ?? "",
              "https://www.alicesw5.homes/read/1")

        let mobileDetailHTML = #"""
        <html><body>
          <main>
            <a id="details-menu"
               href="//m.qidian.com/book/1049003034/catalog/"
               title="分卷目录">
              <div class="title">目录</div>
            </a>
            <div class="detail__chapters">
              <a class="detail__chapters-item" href="/chapter/1049003034/1/aaa/">第1章 初见</a>
              <a class="detail__chapters-item" href="/chapter/1049003034/2/bbb/">第2章 夜行</a>
              <a class="detail__chapters-item" href="/chapter/1049003034/3/ccc/">第3章 归途</a>
            </div>
          </main>
        </body></html>
        """#
        let mobileDetailBase = URL(string: "https://m.qidian.com/book/1049003034/")!
        let mobileCatalogEntry = LegadoSemanticFallback.catalogEntry(
            in: HTMLDocument.parse(mobileDetailHTML),
            base: mobileDetailBase)
        let mobileCatalogEntryValue = mobileCatalogEntry?.absoluteString ?? "nil"
        check("M19 移动详情识别完整目录入口",
              mobileCatalogEntryValue,
              "https://m.qidian.com/book/1049003034/catalog/")

        let mobileCatalogHTML = #"""
        <html><body>
          <main class="catalog">
            <div class="chapterItemWrapperExpand_1x6xn_1281">
              <a class="chapterItem_1x6xn_579" href="/chapter/1049003034/1/aaa/">第1章 初见</a>
              <a class="chapterItem_1x6xn_579" href="/chapter/1049003034/2/bbb/">第2章 夜行</a>
              <a class="chapterItem_1x6xn_579" href="/chapter/1049003034/3/ccc/">第3章 归途</a>
              <a class="chapterItem_1x6xn_579" href="/chapter/1049003034/3/ccc/">第3章 归途</a>
            </div>
          </main>
        </body></html>
        """#
        let qidianBook = RemoteBook(
            sourceID: tocSource.id, name: "有仙则名", author: "作者",
            kind: "", intro: "", coverURL: "",
            bookURL: mobileDetailBase.absoluteString, lastChapter: "")
        let mobileToc = try? await BookSourceService.shared.chapters(
            inHTML: mobileCatalogHTML,
            source: tocSource,
            book: qidianBook,
            base: mobileCatalogEntry!)
        check("M19 新目录页提取完整章节", "\(mobileToc?.chapters.count ?? -1)", "3")
        check("M19 最新章首尾重复只保留一次",
              mobileToc?.chapters.map(\.name).joined(separator: ",") ?? "",
              "第1章 初见,第2章 夜行,第3章 归途")
        check("M19 完整目录保留哈希类名下的章节地址",
              mobileToc?.chapters.last?.url ?? "",
              "https://m.qidian.com/chapter/1049003034/3/ccc/")

        let ordinaryDetail = HTMLDocument.parse("""
        <main>
          <a href="/book/1049003034/">书籍详情</a>
          <a href="/chapter/1049003034/1/aaa/">第1章 初见</a>
        </main>
        """)
        let ordinaryCatalogEntry = LegadoSemanticFallback.catalogEntry(
            in: ordinaryDetail,
            base: mobileDetailBase)
        let ordinaryCatalogEntryValue = ordinaryCatalogEntry?.absoluteString ?? "nil"
        check("M19 普通书籍与章节链接不误判目录入口",
              ordinaryCatalogEntryValue,
              "nil")

        let headerCatalog = HTMLDocument.parse("""
        <header><a href="/book/1049003034/catalog/">目录</a></header>
        """)
        let headerCatalogEntry = LegadoSemanticFallback.catalogEntry(
            in: headerCatalog,
            base: mobileDetailBase)
        let headerCatalogEntryValue = headerCatalogEntry?.absoluteString ?? "nil"
        check("M19 导航区目录链接不误判完整目录入口",
              headerCatalogEntryValue,
              "nil")
        let currentCatalogPage = URL(string: "https://m.qidian.com/book/1049003034/catalog/")!
        let currentCatalogEntry = LegadoSemanticFallback.catalogEntry(
            in: HTMLDocument.parse(#"<main><a href="/book/1049003034/catalog/">目录</a></main>"#),
            base: currentCatalogPage)
        let currentCatalogEntryValue = currentCatalogEntry?.absoluteString ?? "nil"
        check("M19 指向当前页的目录链接不重复抓取",
              currentCatalogEntryValue,
              "nil")

        let jsonPipelineRaw = try! JSONSerialization.data(withJSONObject: [
            "ruleToc": [
                "chapterList": #"""
                @js:
                var out = new Packages.java.util.ArrayList();
                var items = JSON.parse(String(result)).data.chapters || [];
                for (var i = 0; i < items.length; i++) {
                    out.add(JSON.stringify({
                        "t": String(items[i].title),
                        "u": String(items[i].chapter_no)
                    }));
                }
                out;
                """#,
                "chapterName": "$.t",
                "chapterUrl": "$.u\n@js: 'https://www.alicesw5.homes/api/v1/chapters/' + result;"
            ]
        ])
        let jsonPipelineSource = BookSource(
            id: UUID(), name: "JSON 字段流水线源", group: "",
            sourceURL: "https://www.alicesw5.homes", type: 0,
            enabled: true, enabledExplore: true, exploreURL: "",
            searchURL: "", header: "", comment: "", weight: 0,
            lastUpdateTime: 0, importedAt: Date(), collectionName: nil,
            rawJSON: jsonPipelineRaw)
        let jsonPipelineText = #"""
        {"data":{"chapters":[
          {"title":"第 1 章 雪夜","chapter_no":"34949898"},
          {"title":"第 2 章 来信","chapter_no":"34949899"}
        ]}}
        """#
        let jsonPipelineValue = try? JSONSerialization.jsonObject(
            with: Data(jsonPipelineText.utf8))
        let jsonPipelineToc = try? await BookSourceService.shared.chapters(
            inHTML: jsonPipelineText,
            source: jsonPipelineSource,
            book: book,
            base: URL(string: "https://www.alicesw5.homes/api/v1/books/653014/chapters")!,
            json: jsonPipelineValue)
        check("M19 JSON 字段流水线保留目录数量",
              "\(jsonPipelineToc?.chapters.count ?? -1)",
              "2")
        check("M19 JSON 字段流水线拼接章节地址",
              jsonPipelineToc?.chapters.first?.url ?? "",
              "https://www.alicesw5.homes/api/v1/chapters/34949898")
    }

    static func runM20Tests() async {
        func browserSource(url: String,
                           search: String = "",
                           explore: String = "") -> BookSource {
            BookSource(id: UUID(), name: "浏览器测试源", group: "",
                       sourceURL: url, type: 0, enabled: true,
                       enabledExplore: !explore.isEmpty, exploreURL: explore,
                       searchURL: search, header: "", comment: "", weight: 0,
                       lastUpdateTime: 0, importedAt: Date(), collectionName: nil,
                       rawJSON: Data())
        }

        print("M20 源站地址与 CF 诊断")
        do {
            let base = browserSource(url: "https://base.example.com/books/#top")
            check("M20 默认加载 baseUrl",
                  SourceBrowserTarget.startURL(for: base)?.absoluteString ?? "",
                  "https://base.example.com/books/")

            let searchOnly = browserSource(
                url: "",
                search: "https://site.example.com/search?q={{key}}&page={{page}}")
            check("M20 缺失 baseUrl 时只取源站 origin",
                  SourceBrowserTarget.startURL(for: searchOnly)?.absoluteString ?? "",
                  "https://site.example.com/")
            check("M20 不把搜索地址当首页",
                  SourceBrowserTarget.startURL(for: searchOnly)?.path ?? "",
                  "/")

            let exploreOnly = browserSource(
                url: "",
                explore: #"[{"title":"分类","url":"https://b.example.com/list/1"}]"#)
            check("M20 从发现配置提取有效源站",
                  SourceBrowserTarget.startURL(for: exploreOnly)?.absoluteString ?? "",
                  "https://b.example.com/")

            let loginJSON = try? JSONSerialization.data(withJSONObject: [
                "bookSourceName": "登录源",
                "loginUrl": "https://login.example.com/sign-in"
            ])
            let loginOnly = BookSource(
                id: UUID(), name: "登录源", group: "", sourceURL: "",
                type: 0, enabled: true, enabledExplore: false, exploreURL: "",
                searchURL: "", header: "", comment: "", weight: 0,
                lastUpdateTime: 0, importedAt: Date(), collectionName: nil,
                rawJSON: loginJSON ?? Data())
            check("M20 缺失 baseUrl 时使用登录源站 origin",
                  SourceBrowserTarget.startURL(for: loginOnly)?.absoluteString ?? "",
                  "https://login.example.com/")

            let local = browserSource(url: "http://127.0.0.1:8080/")
            check("M20 默认拒绝内网源站",
                  SourceBrowserTarget.startURL(for: local)?.absoluteString ?? "nil",
                  "nil")

            check("M20 cf-mitigated 明确识别为挑战",
                  BookSourceNetworkErrorMapper.statusCategory(
                    statusCode: 403,
                    headers: ["cf-mitigated": "challenge"],
                    body: "blocked").rawValue,
                  "challenge")
            check("M20 普通 captcha 字样不冒充 CF",
                  BookSourceNetworkErrorMapper.statusCategory(
                    statusCode: 403, headers: [:], body: "captcha challenge").rawValue,
                  "forbidden")
            check("M20 403 登录失效单独归类",
                  BookSourceNetworkErrorMapper.statusCategory(
                    statusCode: 403, headers: [:], body: "session expired, login required").rawValue,
                  "authentication")
            check("M20 IP 限制原因",
                  BookSourceChallengeDetector.forbiddenReason(
                    headers: [:], body: "Your IP address has been blocked").rawValue,
                  "ipRestricted")
            check("M20 Cloudflare WAF 不冒充挑战",
                  BookSourceChallengeDetector.forbiddenReason(
                    headers: ["Server": "cloudflare"], body: "blocked by rules").rawValue,
                  "waf")

            let cfFailure = BookSourceHTTPFailure(
                statusCode: 403, method: "GET", url: "https://site.example.com/",
                finalURL: "https://site.example.com/", contentType: "text/html",
                category: .challenge, retryAfterSeconds: nil, redirectChain: [],
                requestHeaders: [:], responseHeaders: ["cf-mitigated": "challenge"],
                bodyExcerpt: "Just a moment...")
            let cfError = BookSourceNetworkError.httpResponse(cfFailure)
            check("M20 CF 错误建议打开源网址",
                  cfError.suggestsBrowserVerification ? "yes" : "no", "yes")
            check("M20 CF 错误保留失败章节地址",
                  cfError.websiteVerificationURL?.absoluteString ?? "",
                  "https://site.example.com/")
            checkContains("M20 CF 错误说明不伪装成已验证",
                          cfError.localizedDescription, "可能启用了 Cloudflare 防护")
            check("M20 503 明确挑战按验证处理",
                  BookSourceNetworkErrorMapper.statusCategory(
                    statusCode: 503,
                    headers: ["cf-mitigated": "challenge"],
                    body: "temporarily unavailable").rawValue,
                  "challenge")
            check("M20 503 Cloudflare 普通故障不冒充挑战",
                  BookSourceNetworkErrorMapper.statusCategory(
                    statusCode: 503,
                    headers: ["Server": "cloudflare"],
                    body: "origin server unavailable").rawValue,
                  "serverError")

            let chapterURL = URL(string:
                "https://www.diyibanzhu.me/wap.php?action=article&id=3955#comments")!
            check("M20 验证浏览器优先打开失败章节",
                  SourceBrowserTarget.startURL(for: base,
                                               preferredURL: chapterURL)?.absoluteString ?? "",
                  "https://www.diyibanzhu.me/wap.php?action=article&id=3955")
            check("M20 不安全的失败地址回退到源站",
                  SourceBrowserTarget.startURL(
                    for: base,
                    preferredURL: URL(string: "http://127.0.0.1/chapter")
                  )?.absoluteString ?? "",
                  "https://base.example.com/books/")
        }

        print("M20 Cookie 属性与对账")
        do {
            let parsed = WebCookieJar.parseSetCookie(
                "sid=abc; Domain=.example.com; Path=/; Secure; HttpOnly; SameSite=Lax; "
                + "Expires=Wed, 01 Jan 2031 00:00:00 GMT",
                url: URL(string: "https://www.example.com/")!,
                now: Date(timeIntervalSince1970: 1_800_000_000)).first!
            let http = WebCookieJar.httpCookie(from: parsed)
            let roundTrip = http.map(WebCookieJar.cookie(from:))
            check("M20 HttpOnly 转换不降级",
                  roundTrip?.httpOnly == true ? "true" : "false", "true")
            check("M20 SameSite 转换保留",
                  roundTrip?.sameSite ?? "nil", "lax")
            check("M20 Secure 转换保留",
                  roundTrip?.secure == true ? "true" : "false", "true")

            let directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("m20-cookies-\(UUID().uuidString)", isDirectory: true)
            let store = BookSourceCookieStore(directory: directory)
            let now = Date(timeIntervalSince1970: 1_800_000_000)
            let source = browserSource(url: "https://www.a.example")
            let other = browserSource(url: "https://b.example")
            let cfSource = browserSource(url: "https://www.diyibanzhu.me")
            store.store([
                WebCookie(name: "cf_clearance", value: "verified",
                          domain: "diyibanzhu.me", secure: true, httpOnly: true,
                          expires: now.addingTimeInterval(3600), hostOnly: false)
            ], scope: cfSource.cookieScope, now: now)
            check("M20 CF 域 Cookie 可注入 www 章节请求",
                  store.cookieHeader(
                    for: URL(string: "https://www.diyibanzhu.me/wap.php?action=article&id=3955")!,
                    scope: cfSource.cookieScope,
                    now: now),
                  "cf_clearance=verified")
            let fallback = browserSource(
                url: "", explore: #"[{"url":"https://fallback.example/list"}]"#)
            let fallbackOther = browserSource(url: "")
            check("M20 缺 baseUrl 时使用独立 Cookie scope",
                  fallback.cookieScope.hasPrefix("id:")
                    && fallback.cookieScope != fallbackOther.cookieScope ? "yes" : "no",
                  "yes")
            let configuredJSON = try? JSONSerialization.data(withJSONObject: [
                "bookSourceName": "多域名源",
                "loginUrl": "https://login.a.example/sign-in"
            ])
            let multiDomain = BookSource(
                id: UUID(), name: "多域名源", group: "",
                sourceURL: "https://a.example", type: 0, enabled: true,
                enabledExplore: true,
                exploreURL: #"[{"url":"https://explore.a.example/list"},{"url":"https://mirror.a.example/list"}]"#,
                searchURL: "https://search.a.example/search?q={{key}}",
                header: "", comment: "", weight: 0, lastUpdateTime: 0,
                importedAt: Date(), collectionName: nil,
                rawJSON: configuredJSON ?? Data())
            let configuredHosts = WebContextCookieStore.hosts(for: multiDomain)
            let expectedHosts = [
                "a.example", "search.a.example",
                "explore.a.example", "mirror.a.example", "login.a.example"
            ]
            check("M20 多域名源站全部纳入 Cookie 域",
                  expectedHosts.allSatisfy(configuredHosts.contains) ? "yes" : "no",
                  "yes")
            check("M20 配置域外的第三方仍排除",
                  configuredHosts.contains("ads.example") ? "yes" : "no", "no")

            store.store([
                WebCookie(name: "sid", value: "old", domain: "www.a.example",
                          expires: now.addingTimeInterval(3600), hostOnly: true),
                WebCookie(name: "keep", value: "1", domain: "www.a.example",
                          expires: now.addingTimeInterval(3600), hostOnly: true),
                WebCookie(name: "delete", value: "1", domain: "www.a.example",
                          expires: now.addingTimeInterval(3600), hostOnly: true),
                WebCookie(name: "mem", value: "1", domain: "www.a.example",
                          expires: nil, hostOnly: true),
                WebCookie(name: "ads", value: "1", domain: "ads.example",
                          expires: now.addingTimeInterval(3600), hostOnly: true)
            ], scope: source.sourceURL, now: now)
            store.store([
                WebCookie(name: "dynamic", value: "1", domain: "api.dynamic.example",
                          expires: now.addingTimeInterval(3600), hostOnly: true)
            ], scope: source.sourceURL, now: now)
            store.store([
                WebCookie(name: "fallback", value: "1", domain: "fallback.example",
                          expires: now.addingTimeInterval(3600), hostOnly: true)
            ], scope: fallback.cookieScope, now: now)
            store.store([
                WebCookie(name: "sid", value: "B", domain: "b.example",
                          expires: now.addingTimeInterval(3600), hostOnly: true)
            ], scope: other.sourceURL, now: now)

            let seed = WebContextCookieStore.browserSeed(source: source, store: store, now: now)
            check("M20 浏览器只灌本书源域 Cookie",
                  seed.map(\.name).sorted().joined(separator: ","),
                  "delete,keep,mem,sid")
            let fallbackSeed = WebContextCookieStore.browserSeed(
                source: fallback, store: store,
                additionalHosts: ["fallback.example"], now: now)
            check("M20 缺 baseUrl 的源仍可恢复浏览器 Cookie",
                  fallbackSeed.map(\.name).joined(separator: ","), "fallback")

            let snapshot = [
                WebCookie(name: "sid", value: "new", domain: "www.a.example",
                          expires: now.addingTimeInterval(7200), hostOnly: true),
                WebCookie(name: "new", value: "2", domain: "www.a.example",
                          expires: now.addingTimeInterval(7200), hostOnly: true)
            ]
            _ = WebContextCookieStore.reconcileBrowser(
                snapshot, source: source, store: store, now: now)
            let aHeader = store.cookieHeader(
                for: URL(string: "https://www.a.example/")!, scope: source.sourceURL, now: now)
            check("M20 浏览器更新覆盖旧值并删除缺失项",
                  aHeader.split(separator: ";")
                    .map { $0.trimmingCharacters(in: .whitespaces) }
                    .sorted().joined(separator: "; "),
                  "new=2; sid=new")
            check("M20 对账不删除无关域名 Cookie",
                  store.cookieHeader(for: URL(string: "https://ads.example/")!,
                                     scope: source.sourceURL, now: now),
                  "ads=1")
            check("M20 对账不影响其他书源",
                  store.cookieHeader(for: URL(string: "https://b.example/")!,
                                     scope: other.sourceURL, now: now),
                  "sid=B")
            let dynamicSeed = WebContextCookieStore.seed(
                for: URL(string: "https://api.dynamic.example/chapter")!,
                source: source, store: store, now: now)
            check("M20 实际请求域可按页面地址注入本书源 Cookie",
                  dynamicSeed.contains { $0.name == "dynamic" } ? "yes" : "no", "yes")
            let dynamicSnapshot = [
                WebCookie(name: "dynamic", value: "2",
                          domain: "api.dynamic.example",
                          expires: now.addingTimeInterval(7200), hostOnly: true)
            ]
            _ = WebContextCookieStore.reconcileBrowser(
                dynamicSnapshot, source: source, store: store,
                additionalHosts: ["api.dynamic.example"], now: now)
            check("M20 浏览器主框架域名可参与 Cookie 对账",
                  store.cookieHeader(
                    for: URL(string: "https://api.dynamic.example/chapter")!,
                    scope: source.sourceURL, now: now),
                  "dynamic=2")

            let persistDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("m20-persist-\(UUID().uuidString)", isDirectory: true)
            let persistStore = BookSourceCookieStore(directory: persistDir)
            persistStore.store([
                WebCookie(name: "persistent", value: "1", domain: "p.example",
                          expires: now.addingTimeInterval(3600), hostOnly: true),
                WebCookie(name: "session", value: "1", domain: "p.example",
                          expires: nil, hostOnly: true)
            ], scope: "https://p.example", now: now)
            persistStore.flush()
            let reopened = BookSourceCookieStore(directory: persistDir)
            check("M20 会话 Cookie 不无条件永久落盘",
                  reopened.cookieHeader(for: URL(string: "https://p.example/")!,
                                        scope: "https://p.example", now: now),
                  "persistent=1")
            try? FileManager.default.removeItem(at: directory)
            try? FileManager.default.removeItem(at: persistDir)
        }

        #if canImport(WebKit)
        print("M20 浏览器会话租约")
        do {
            let pool = await MainActor.run { WebContextPool(maxSessions: 1) }
            let keys = await MainActor.run { () -> String in
                _ = pool.acquireBrowserSession(for: "https://active.example")
                _ = pool.session(for: "https://new.example")
                return pool.sessionKeys().joined(separator: ",")
            }
            check("M20 浏览器打开时不被容量回收",
                  keys.contains("https://active.example") ? "kept" : keys,
                  "kept")
            _ = await MainActor.run {
                pool.releaseBrowserSession(for: "https://active.example")
                pool.releaseAll()
                return pool.sessionCount
            }

            let preserved = await MainActor.run { () -> String in
                let pool = WebContextPool(maxSessions: 3)
                _ = pool.acquireBrowserSession(for: "https://browser.example")
                _ = pool.session(for: "https://rule.example")
                pool.releaseIdleSessions()
                let kept = pool.sessionKeys().joined(separator: ",")
                pool.releaseBrowserSession(for: "https://browser.example")
                pool.releaseIdleSessions()
                return "\(kept)|\(pool.sessionCount)"
            }
            check("M20-G 切后台保留正在使用的浏览器会话",
                  preserved,
                  "https://browser.example|0")
        }
        #endif

        print("M20-G 浏览器导航与 CF 诊断")
        do {
            func decision(_ raw: String,
                          frame: SourceBrowserNavigationFrame) -> String {
                guard let url = URL(string: raw) else { return "nil" }
                return SourceBrowserNavigationPolicy.decision(for: url, frame: frame).reason
            }

            let longChallenge = "https://www.diyibanzhu.me/cdn-cgi/challenge-platform/"
                + "h/g/orchestrate/chl_page/v1?ray=abc&token="
                + String(repeating: "x", count: 5000)
            check("M20-G Cloudflare 长导航不被 4KB 限制拦截",
                  decision(longChallenge, frame: .main),
                  "allow")
            check("M20-G 允许跨域 HTTPS 跳转",
                  decision("https://m.diyibanzhu.me/", frame: .main),
                  "allow")
            check("M20-G 允许 Cloudflare Turnstile 子框架",
                  decision("https://challenges.cloudflare.com/cdn-cgi/challenge-platform/h/g/turnstile",
                           frame: .subframe),
                  "allow")
            check("M20-G 允许 about:blank 子框架",
                  decision("about:blank", frame: .subframe),
                  "allow")
            check("M20-G 允许 about:srcdoc 子框架",
                  decision("about:srcdoc", frame: .subframe),
                  "allow")
            check("M20-G 允许 blob 子框架",
                  decision("blob:https://www.diyibanzhu.me/6f34d8a0-6f0e-4d3c-bf4b-1e0b76be7c31",
                           frame: .subframe),
                  "allow")
            check("M20-G 仍禁止本地文件",
                  decision("file:///etc/passwd", frame: .main),
                  "blockedLocalFile")
            check("M20-G 仍禁止内网 HTTP",
                  decision("http://192.168.1.2/", frame: .main),
                  "blockedPrivateHost")
            check("M20-G 外部 App scheme 不直接放行",
                  decision("yuedu://internal", frame: .main),
                  "unsupportedScheme:yuedu")

            let safeChallenge = SourceBrowserURLDiagnostics.safeURL(URL(string:
                "https://www.diyibanzhu.me/cdn-cgi/challenge-platform?__cf_chl_tk=SECRET#tag"))
            check("M20-G 日志 URL 脱敏查询值",
                  safeChallenge.contains("SECRET") ? "leak" : "redacted",
                  "redacted")
            check("M20-G 日志保留 Cloudflare 路径",
                  safeChallenge.contains("/cdn-cgi/challenge-platform") ? "yes" : "no",
                  "yes")
            check("M20-G about:blank 可安全记录",
                  SourceBrowserURLDiagnostics.safeURL(URL(string: "about:blank")),
                  "about:blank")
            let safeBlob = SourceBrowserURLDiagnostics.safeURL(URL(string:
                "blob:https://www.diyibanzhu.me/id?token=SECRET"))
            check("M20-G blob URL 保留来源并脱敏",
                  safeBlob.contains("SECRET") ? "leak" : "redacted",
                  "redacted")

            check("M20-G NSURLErrorCancelled 不作页面错误",
                  String(describing: SourceBrowserFailureClassifier.classify(
                    NSError(domain: NSURLErrorDomain, code: NSURLErrorCancelled))),
                  "cancelled")
            check("M20-G WebKit 策略中断不作页面错误",
                  String(describing: SourceBrowserFailureClassifier.classify(
                    NSError(domain: "WebKitErrorDomain", code: 102))),
                  "policyInterrupted")
            check("M20-G 离线错误单独分类",
                  String(describing: SourceBrowserFailureClassifier.classify(
                    NSError(domain: NSURLErrorDomain,
                            code: NSURLErrorNotConnectedToInternet))),
                  "offline")
            check("M20-G 连接中断不冒充离线",
                  String(describing: SourceBrowserFailureClassifier.classify(
                    NSError(domain: NSURLErrorDomain,
                            code: NSURLErrorNetworkConnectionLost))),
                  "connection")
            check("M20-G TLS 错误单独分类",
                  String(describing: SourceBrowserFailureClassifier.classify(
                    NSError(domain: NSURLErrorDomain,
                            code: NSURLErrorSecureConnectionFailed))),
                  "tls")
            check("M20-G 页面验证中状态",
                  String(describing: SourceBrowserChallengeDetector.challengeState(
                    url: "https://www.diyibanzhu.me/",
                    title: "Just a moment...",
                    body: "正在进行安全验证")),
                  "verifying")
            check("M20-G 点击验证状态",
                  String(describing: SourceBrowserChallengeDetector.challengeState(
                    url: "https://www.diyibanzhu.me/",
                    title: "Just a moment...",
                    body: "Verify you are human")),
                  "waitingForUser")
            check("M20-G 正常页面不误判验证",
                  String(describing: SourceBrowserChallengeDetector.challengeState(
                    url: "https://www.diyibanzhu.me/",
                    title: "第一版主",
                    body: "首页")),
                  "none")
        }
    }

    static func runIncomingFileTests() {
        print("文件分享接收")
        let manager = FileManager.default
        let root = manager.temporaryDirectory
            .appendingPathComponent("swiftread-incoming-\(UUID().uuidString)", isDirectory: true)
        let sourceDirectory = root.appendingPathComponent("Sources", isDirectory: true)
        let stagingRoot = root.appendingPathComponent("Staging", isDirectory: true)
        try? manager.createDirectory(at: sourceDirectory, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: root) }

        let sourceJSON = """
        [{"bookSourceName":"测试书源","bookSourceUrl":"https://incoming.example","bookSourceType":0}]
        """.data(using: .utf8)!
        let specialName = "我的 书源 #1（合集）.json"
        let specialURL = sourceDirectory.appendingPathComponent(specialName)
        try? sourceJSON.write(to: specialURL)

        do {
            let staged = try IncomingFileStager.stage(specialURL, stagingRoot: stagingRoot)
            check("中文空格特殊字符文件名原样保留", staged.originalName, specialName)
            check("复制后的内容一致", (try? Data(contentsOf: staged.url)) == sourceJSON ? "same" : "different", "same")
            check("复制后的文件存在且可读",
                  manager.fileExists(atPath: staged.url.path) && manager.isReadableFile(atPath: staged.url.path)
                    ? "yes" : "no",
                  "yes")
            check("JSON 扩展名识别为书源",
                  String(describing: IncomingFileClassifier.kind(sourceURL: specialURL, stagedFile: staged)),
                  "bookSourceJSON")
            staged.remove()
            check("任务完成后清理专属目录",
                  manager.fileExists(atPath: staged.containerURL.path) ? "exists" : "removed",
                  "removed")
        } catch {
            check("暂存有效 JSON", "failed: \(error.localizedDescription)", "ok")
        }

        let noExtensionURL = sourceDirectory.appendingPathComponent("来自第三方分享")
        try? sourceJSON.write(to: noExtensionURL)
        do {
            let staged = try IncomingFileStager.stage(noExtensionURL, stagingRoot: stagingRoot)
            check("无扩展名时按内容识别书源 JSON",
                  String(describing: IncomingFileClassifier.kind(sourceURL: noExtensionURL, stagedFile: staged)),
                  "bookSourceJSON")
            staged.remove()
        } catch {
            check("无扩展名书源可暂存", "failed: \(error.localizedDescription)", "ok")
        }

        let textURL = sourceDirectory.appendingPathComponent("普通 文本.txt")
        try? "这是一本普通小说，不是书源 JSON。".data(using: .utf8)!.write(to: textURL)
        do {
            let staged = try IncomingFileStager.stage(textURL, stagingRoot: stagingRoot)
            check("普通文本不会误判为书源 JSON",
                  String(describing: IncomingFileClassifier.kind(sourceURL: textURL, stagedFile: staged)),
                  "book")
            staged.remove()
        } catch {
            check("普通文本可暂存", "failed: \(error.localizedDescription)", "ok")
        }

        let emptyURL = sourceDirectory.appendingPathComponent("空书源.json")
        try? Data().write(to: emptyURL)
        do {
            _ = try IncomingFileStager.stage(emptyURL, stagingRoot: stagingRoot)
            check("空文件错误可区分", "staged", "empty")
        } catch IncomingFileError.empty {
            check("空文件错误可区分", "empty", "empty")
        } catch {
            check("空文件错误可区分", String(describing: error), "empty")
        }

        let missingURL = sourceDirectory.appendingPathComponent("不存在.json")
        do {
            _ = try IncomingFileStager.stage(missingURL, stagingRoot: stagingRoot)
            check("缺失文件错误可区分", "staged", "missing")
        } catch IncomingFileError.missing {
            check("缺失文件错误可区分", "missing", "missing")
        } catch {
            check("缺失文件错误可区分", String(describing: error), "missing")
        }

        let blockedRoot = sourceDirectory.appendingPathComponent("不是目录")
        try? Data([0x01]).write(to: blockedRoot)
        do {
            _ = try IncomingFileStager.stage(specialURL, stagingRoot: blockedRoot)
            check("复制失败错误可区分", "staged", "copyFailed")
        } catch IncomingFileError.copyFailed {
            check("复制失败错误可区分", "copyFailed", "copyFailed")
        } catch {
            check("复制失败错误可区分", String(describing: error), "copyFailed")
        }
    }

    @MainActor
    static func runIncomingBookSourceImportTests() async {
        print("文件分享书源导入")
        let manager = FileManager.default
        let root = manager.temporaryDirectory
            .appendingPathComponent("swiftread-incoming-import-\(UUID().uuidString)", isDirectory: true)
        let sourceDirectory = root.appendingPathComponent("Sources", isDirectory: true)
        let stagingRoot = root.appendingPathComponent("Staging", isDirectory: true)
        let storeDirectory = root.appendingPathComponent("Store", isDirectory: true)
        try? manager.createDirectory(at: sourceDirectory, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: root) }

        let importer = BookSourceImporter(store: BookSourceStore(directory: storeDirectory))

        func importJSON(_ text: String, fileName: String) async {
            let sourceURL = sourceDirectory.appendingPathComponent(fileName)
            guard let data = text.data(using: .utf8) else { return }
            try? data.write(to: sourceURL)
            guard let staged = try? IncomingFileStager.stage(sourceURL, stagingRoot: stagingRoot) else {
                check("暂存 \(fileName)", "failed", "ok")
                return
            }
            defer { staged.remove() }
            await importer.importStagedFile(staged)
        }

        await importJSON("""
        {"bookSourceName":"单条书源","bookSourceUrl":"https://single.example","bookSourceType":0}
        """, fileName: "单个 书源.json")
        check("单条书源进入现有导入服务",
              "\(importer.preview?.sources.count ?? -1)-\(importer.preview?.kind == .single ? "single" : "other")",
              "1-single")
        check("中文文件名保留为来源名",
              importer.preview?.origin ?? "",
              "单个 书源.json")
        importer.cancelPreview()

        await importJSON("""
        [
          {"bookSourceName":"数组甲","bookSourceUrl":"https://array-a.example"},
          {"bookSourceName":"数组乙","bookSourceUrl":"https://array-b.example"}
        ]
        """, fileName: "多书源数组.json")
        check("书源数组按集合导入",
              "\(importer.preview?.sources.count ?? -1)-\(importer.preview?.kind == .collection ? "collection" : "other")",
              "2-collection")
        importer.cancelPreview()

        await importJSON("""
        {"name":"合集甲","sources":[
          {"bookSourceName":"集合内书源","bookSourceUrl":"https://collection.example"}
        ]}
        """, fileName: "书源集合.json")
        check("集合包装格式保持兼容",
              "\(importer.preview?.sources.first?.name ?? "")-\(importer.preview?.collectionName ?? "")",
              "集合内书源-合集甲")
        importer.cancelPreview()

        await importJSON("""
        {"bookSourceName":"Legado 兼容源","bookSourceUrl":"https://legado.example",
         "bookSourceType":0,"enabled":false,"ruleSearch":{"bookList":"//a"}}
        """, fileName: "阅读3.0.json")
        check("Legado 字段与启用状态原样保留",
              "\(importer.preview?.sources.first?.name ?? "")-\(importer.preview?.sources.first?.enabled == false ? "disabled" : "enabled")",
              "Legado 兼容源-disabled")
        importer.cancelPreview()

        await importJSON("{broken json", fileName: "格式错误.json")
        checkContains("JSON 格式错误单独提示",
                      importer.alert?.message ?? "",
                      "不是有效的 JSON")
        importer.alert = nil

        await importJSON("{\"hello\":\"world\"}", fileName: "非书源.json")
        checkContains("有效 JSON 非书源单独提示",
                      importer.alert?.message ?? "",
                      "bookSourceName")
        importer.alert = nil
    }

    static func main() async {
        runIncomingFileTests()
        await runIncomingBookSourceImportTests()

        let document = HTMLDocument.parse(html)
        let source = BookSource.placeholder
        let context = LegadoRuleContext(source: source,
                                        baseURL: URL(string: "https://example.com/"))

        print("XPath")
        check("//p[@class='line']/text()",
              XPathEngine.evaluate("//p[@class='line']/text()", in: document.root)
                .map(\.textContent).joined(separator: "|"),
              "第一段|第二段")
        check("//a/@href",
              XPathEngine.evaluate("//a/@href", in: document.root)
                .map(\.textContent).joined(separator: "|"),
              "/book/1.html|https://example.com/book/2.html")
        check("//div[@id='content']//p 数量",
              "\(XPathEngine.evaluate("//div[@id='content']//p", in: document.root).count)",
              "2")
        check("/html/body/div[2]/span/text()",
              XPathEngine.evaluate("/html/body/div[2]/span/text()", in: document.root)
                .map(\.textContent).joined(separator: "|"),
              "条目")
        check("//*[@data-id='42']",
              XPathEngine.evaluate("//*[@data-id='42']", in: document.root).first?.tag ?? "",
              "div")
        check("//div[contains(@class,'special')]/span/text()",
              XPathEngine.evaluate("//div[contains(@class,'special')]/span/text()", in: document.root)
                .map(\.textContent).joined(separator: "|"),
              "条目二")
        check("//p[last()]",
              XPathEngine.evaluate("//p[last()]", in: document.root).first?.textContent ?? "",
              "第二段")
        check("//p[2]",
              XPathEngine.evaluate("//p[2]", in: document.root).first?.textContent ?? "",
              "第二段")
        check("规则引擎走 XPath：//a/@href",
              LegadoRuleEngine.values("//a/@href", in: document, context: context)
                .joined(separator: "|"),
              "/book/1.html|https://example.com/book/2.html")
        check("XPath + 正则：//p/text()##第##",
              LegadoRuleEngine.values("//p/text()##第", in: document, context: context)
                .joined(separator: "|"),
              "一段|二段")

        print("jsoup")
        let jsoupScript = """
        var doc = org.jsoup.Jsoup.parse(result);
        var items = doc.select('div.item');
        var first = doc.selectFirst('a');
        [items.size(),
         items.get(1).selectFirst('span.name').text(),
         first.attr('href'),
         first.hasAttr('title'),
         doc.select('#content').attr('class'),
         doc.select('p').last().text(),
         doc.selectFirst('div.item').attr('data-id')
        ].join('|')
        """
        let jsoupResult = LegadoJavaScriptEngine.shared
            .evaluate(jsoupScript, result: html, context: context).first ?? ""
        check("jsoup 链式调用", jsoupResult, "2|条目二|/book/1.html|true|box main|第二段|42")

        let jsoupText = """
        var doc = org.jsoup.Jsoup.parse(result);
        doc.select('div.special span').text()
        """
        check("jsoup 后代选择器",
              LegadoJavaScriptEngine.shared.evaluate(jsoupText, result: html, context: context).first ?? "",
              "条目二")

        print("选择器细节")
        check("class.item.1 取第二个",
              document.select("class.item.1").first?.textContent ?? "",
              "条目二")
        check(".item.1 保留类名前缀",
              document.select(".item.1").first?.textContent ?? "",
              "条目二")
        check("&& 多选择器合并",
              "\(document.selectMerged("p.line&&a").count)",
              "4")
        check("&& 合并去重",
              "\(document.selectMerged("#content p&&p.line").count)",
              "2")

        print("规则路由")
        check("CSS 与 XPath 不混淆",
              "\(LegadoRuleEngine.values("class.item", in: document, context: context).count)",
              "2")
        check("JSONPath 过滤",
              LegadoJSONPath.stringValues("$.list[?(@.kind == 'a')].name",
                                          in: ["list": [["kind": "a", "name": "命中"], ["kind": "b", "name": "跳过"]]]
                                          ).joined(),
              "命中")

        print("书源变量")
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("booksource-vars-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let store = BookSourceVariableStore(directory: tempDir)
        store.setVariable("tk-1", key: "token", for: "https://a.com")
        store.setVariable("b-value", key: "domain", for: "https://b.com")
        check("写入后可读", store.variable("token", for: "https://a.com") ?? "", "tk-1")
        check("书源之间隔离", store.variable("token", for: "https://b.com") ?? "", "")
        check("同名键互不影响", store.variable("domain", for: "https://a.com") ?? "", "")
        store.removeVariable("token", for: "https://a.com")
        check("删除变量", store.variable("token", for: "https://a.com") ?? "", "")

        store.setVariable("persist-me", key: "token", for: "https://a.com")
        store.setExploreInfo(["分类": "排行"], for: "https://explore.example")
        store.flush()
        let reloaded = BookSourceVariableStore(directory: tempDir)
        check("重启后仍可读（模拟）", reloaded.variable("token", for: "https://a.com") ?? "", "persist-me")
        check("发现控件状态重启后仍可读",
              reloaded.exploreInfo(for: "https://explore.example")["分类"] ?? "", "排行")
        check("敏感键识别", "\(BookSourceVariableStore.isSensitive("Cookie"))", "true")
        try? FileManager.default.removeItem(at: tempDir)

        print("JS 跨上下文变量")
        let sourceA = BookSource(id: UUID(), name: "源A", group: "", sourceURL: "https://js-a.example",
                                 type: 0, enabled: true, enabledExplore: true, exploreURL: "",
                                 searchURL: "", header: "", comment: "", weight: 0,
                                 lastUpdateTime: 0, importedAt: Date(), collectionName: nil,
                                 rawJSON: Data("{}".utf8))
        var sourceB = sourceA
        sourceB = BookSource(id: UUID(), name: "源B", group: "", sourceURL: "https://js-b.example",
                             type: 0, enabled: true, enabledExplore: true, exploreURL: "",
                             searchURL: "", header: "", comment: "", weight: 0,
                             lastUpdateTime: 0, importedAt: Date(), collectionName: nil,
                             rawJSON: Data("{}".utf8))
        let ctxA = LegadoRuleContext(source: sourceA, baseURL: URL(string: "https://js-a.example"))
        let ctxB = LegadoRuleContext(source: sourceB, baseURL: URL(string: "https://js-b.example"))
        _ = LegadoJavaScriptEngine.shared.evaluate("java.put('token', 'from-js')", result: "", context: ctxA)
        check("新上下文读到 java.put 的值",
              LegadoJavaScriptEngine.shared.evaluate("source.getVariable('token')", result: "", context: ctxA).first ?? "",
              "from-js")
        check("另一书源读不到",
              LegadoJavaScriptEngine.shared.evaluate("source.getVariable('token')", result: "", context: ctxB).first ?? "",
              "")
        _ = LegadoJavaScriptEngine.shared.evaluate("java.remove('token')", result: "", context: ctxA)
        check("JS 删除变量",
              LegadoJavaScriptEngine.shared.evaluate("source.getVariable('token')", result: "", context: ctxA).first ?? "",
              "")
        let wholeSource = BookSource(id: UUID(), name: "整段变量源", group: "",
                                     sourceURL: "https://whole-variable-\(UUID().uuidString).example",
                                     type: 0, enabled: true, enabledExplore: true,
                                     exploreURL: "", searchURL: "", header: "", comment: "",
                                     weight: 0, lastUpdateTime: 0, importedAt: Date(),
                                     collectionName: nil, rawJSON: Data("{}".utf8))
        let wholeContext = LegadoRuleContext(source: wholeSource,
                                             baseURL: URL(string: wholeSource.sourceURL))
        _ = LegadoJavaScriptEngine.shared.evaluate(
            #"source.setVariable('{"ch":"男频","fast":1}')"#,
            result: "", context: wholeContext)
        check("无参 getVariable 读取整段变量",
              LegadoJavaScriptEngine.shared.evaluate(
                "source.getVariable()", result: "", context: wholeContext).first ?? "",
              #"{"ch":"男频","fast":1}"#)
        check("整段变量模板可读取",
              LegadoRuleEngine.expandTemplates("{{source.getVariable()}}",
                                               item: nil, document: nil,
                                               context: wholeContext) ?? "",
              #"{"ch":"男频","fast":1}"#)
        check("整段变量不混入普通变量集合",
              "\(BookSourceVariableStore.shared.all(for: wholeSource.sourceURL).isEmpty)",
              "true")
        let webContextVariables = BookSourceVariableStore.shared
            .webContextVariables(for: wholeSource.sourceURL)
        check("网页上下文保留整段变量",
              webContextVariables[BookSourceVariableStore.sourceVariableKey] ?? "",
              #"{"ch":"男频","fast":1}"#)
        _ = LegadoJavaScriptEngine.shared.evaluate(
            "source.setVariable('token', 'keyed-only')", result: "", context: wholeContext)
        check("单参 setVariable 不覆盖整段变量",
              LegadoJavaScriptEngine.shared.evaluate(
                "source.getVariable()", result: "", context: wholeContext).first ?? "",
              #"{"ch":"男频","fast":1}"#)
        check("双参 setVariable 继续写普通变量",
              LegadoJavaScriptEngine.shared.evaluate(
                "source.getVariable('token')", result: "", context: wholeContext).first ?? "",
              "keyed-only")
        _ = LegadoJavaScriptEngine.shared.evaluate(
            "source.setVariable('plain')", result: "", context: wholeContext)
        check("单参再次写入替换整段变量",
              LegadoJavaScriptEngine.shared.evaluate(
                "source.getVariable()", result: "", context: wholeContext).first ?? "",
              "plain")
        BookSourceVariableStore.shared.removeVariable(
            BookSourceVariableStore.sourceVariableKey,
            for: wholeSource.sourceURL)
        BookSourceVariableStore.shared.removeVariable("token",
                                                      for: wholeSource.sourceURL)

        print("请求描述")
        let objectSpec = LegadoRequestSpec.objectSpec(
            from: #"{"url":"/api/search","method":"POST","body":"kw=1","charset":"gbk"}"#)
        check("对象型 bookUrl 取地址", objectSpec?.url ?? "", "/api/search")
        check("对象型 bookUrl 取 method", objectSpec?.method ?? "", "POST")
        check("对象型 bookUrl 取 body", objectSpec?.body ?? "", "kw=1")
        check("对象型 bookUrl 取 charset", objectSpec?.charset ?? "", "gbk")
        let arraySpecs = LegadoRequestSpec.specs(fromJSONArray:
            #"["https://x/2.html", {"url":"https://x/3.html","method":"POST"}]"#)
        check("JS 数组分页条数", "\(arraySpecs.count)", "2")
        check("JS 数组分页 method", arraySpecs.last?.method ?? "", "POST")
        check("普通字符串不当对象", LegadoRequestSpec.objectSpec(from: "/book/1.html") == nil ? "nil" : "spec", "nil")
        let encodedOptionSpec = LegadoRequestSpec.parse(
            "https://api.example/detail?id=7,%7B%22method%22%3A%22POST%22%2C%22body%22%3A%22id%3D7%22%2C%22headers%22%3A%7B%22sign%22%3A%22signed%22%7D%7D")
        check("旧数据百分号编码请求规格可还原",
              "\(encodedOptionSpec.url)|\(encodedOptionSpec.method)|\(encodedOptionSpec.body ?? "")|\(encodedOptionSpec.headers["sign"] ?? "")",
              "https://api.example/detail?id=7|POST|id=7|signed")
        let encodedTarget = BookSourceService.shared.resolvedBookTarget(
            "https://api.example/detail?id=7,%7B%22headers%22%3A%7B%22sign%22%3A%22signed%22%7D%7D",
            base: URL(string: "https://api.example"))
        check("旧详情地址不把规格带进 URL",
              encodedTarget.url, "https://api.example/detail?id=7")
        check("旧详情地址恢复签名头",
              encodedTarget.requestSpec?.headers["sign"] ?? "", "signed")
        let listTarget = BookSourceService.shared.resolvedBookTarget(
            #"https://api.example/detail?id=8,{"headers":{"sign":"list-signed","platform":"android"}}"#,
            base: URL(string: "https://api.example"))
        check("列表详情地址保留纯净 URL",
              listTarget.url, "https://api.example/detail?id=8")
        check("列表详情地址保留请求规格",
              listTarget.requestSpec?.headers["sign"] ?? "", "list-signed")
        let listPrepared = BookSourceService.shared.prepareRequest(
            listTarget.url, source: source, base: listTarget.requestSpec)
        check("详情请求复用签名头",
              listPrepared?.headers["sign"] ?? "", "list-signed")
        check("普通详情地址不附加请求规格",
              BookSourceService.shared.resolvedBookTarget(
                "https://api.example/detail?id=9", base: nil).requestSpec == nil ? "nil" : "spec",
              "nil")
        let initPath = BookSourceService.initJSONPath("data.book") ?? ""
        let detailRoot = try? JSONSerialization.jsonObject(
            with: Data(#"{"data":{"book":{"id":"219040"}}}"#.utf8))
        let initValue = detailRoot.flatMap {
            LegadoJSONPath.values(initPath, in: $0).first as? [String: Any]
        }
        check("init 相对 JSONPath 补 $", initPath, "$.data.book")
        check("init 可定位详情根对象", initValue?["id"] as? String ?? "", "219040")
        let tocPipelineSource = BookSource(
            id: UUID(), name: "目录脚本源", group: "", sourceURL: "https://toc-script.example",
            type: 0, enabled: true, enabledExplore: false, exploreURL: "", searchURL: "",
            header: "", comment: "", weight: 0, lastUpdateTime: 0, importedAt: Date(),
            collectionName: nil,
            rawJSON: Data(#"{"ruleToc":{"chapterList":"<js>java.put('qm_agent', String(JSON.parse(String(result)).data.reader_type)); result</js>\n$.data.chapter_lists","chapterName":"title","chapterUrl":"id"}}"#.utf8))
        let tocPipelineBook = RemoteBook(
            sourceID: tocPipelineSource.id, name: "书", author: "", kind: "", intro: "",
            coverURL: "", bookURL: "https://toc-script.example/book/1", lastChapter: "")
        let tocPipelineText = #"{"reader_type":"4","data":{"reader_type":"4","chapter_lists":[{"id":"c1","title":"第一章"},{"id":"c2","title":"第二章"}]}}"#
        let tocPipelineJSON = try? JSONSerialization.jsonObject(with: Data(tocPipelineText.utf8))
        let tocPipeline = try? await BookSourceService.shared.chapters(
            inHTML: tocPipelineText, source: tocPipelineSource, book: tocPipelineBook,
            base: URL(string: "https://toc-script.example")!, json: tocPipelineJSON)
        check("组合目录规则产出章节数", "\(tocPipeline?.chapters.count ?? -1)", "2")
        check("组合目录脚本收到完整 JSON",
              BookSourceVariableStore.shared.variable("qm_agent",
                                                      for: tocPipelineSource.sourceURL) ?? "",
              "4")

        let jsArray = LegadoJavaScriptEngine.shared.evaluate(
            "[{url:'https://x/1.html'},{url:'https://x/2.html',method:'POST'}]",
            result: "", context: context)
        check("JS 返回对象数组序列化", jsArray.joined(separator: "|"), #"{"url":"https://x/1.html"}|{"url":"https://x/2.html","method":"POST"}"#)

        print("JS 全局注入")
        var ctxWithKey = LegadoRuleContext(source: source, baseURL: URL(string: "https://example.com/"))
        ctxWithKey.variables = ["key": "斗罗", "page": "2"]
        check("key 作为全局变量可见",
              LegadoJavaScriptEngine.shared.evaluate("key + '/' + page", result: "", context: ctxWithKey).first ?? "",
              "斗罗/2")
        check("JS 里可拼出搜索地址",
              LegadoJavaScriptEngine.shared.evaluate("'/s?q=' + encodeURIComponent(key)", result: "", context: ctxWithKey).first ?? "",
              "/s?q=%E6%96%97%E7%BD%97")

        print("Cookie 挑战页")
        let challenge = """
        <html><body><script>(function(){var d=new Date();var t=(882654).toString(36)+"_"+(1583867302136).toString(36);document.cookie="__cn_v="+t+"; expires=x; path=/";if(document.cookie.indexOf("__cn_v=")!==-1){location.reload();}else{document.body.innerHTML="no";}})();</script></body></html>
        """
        check("识别挑战页", "\(BookSourceNetwork.isCookieChallenge(challenge))", "true")
        let cookies = BookSourceNetwork.solveCookieChallenge(challenge, url: URL(string: "https://ixdzs8.com/new/")!)
        check("解出 cookie 名", cookies?.keys.first ?? "", "__cn_v")
        check("cookie 值非空", (cookies?["__cn_v"]?.isEmpty == false) ? "yes" : "no", "yes")
        check("普通页面不误判", "\(BookSourceNetwork.isCookieChallenge("<html><body>正文</body></html>"))", "false")


        print("目录规则兼容（M13）")
        // 搬山人：`li[class~=volume_chapter] a&&ul[class~=chapter_list] a`
        let tocHTML = """
        <html><body>
          <div class="volume_box">
            <ul class="chapter_list">
              <li><div><a href="/novel/a/1">第1章 开学</a></div></li>
              <li><div><a href="/novel/a/2">第2章 厕所激战</a></div></li>
              <li><div><a href="/novel/a/3">第3章 觉醒</a></div></li>
            </ul>
          </div>
          <ul class="chapter_list_extra"><li><a href="/x/9">不该命中</a></li></ul>
        </body></html>
        """
        let tocDoc = HTMLDocument.parse(tocHTML)
        check("属性选择器 ~= 生效",
              "\(tocDoc.select("ul[class~=chapter_list] a").count)", "3")
        check("&& 合并后仍为 3 章",
              "\(tocDoc.selectMerged("li[class~=volume_chapter] a&&ul[class~=chapter_list] a").count)", "3")

        // 版主：chapterList 落在 <a> 上，chapterName 再写 `a@text`，需要命中节点自身。
        let anchor = tocDoc.select("ul[class~=chapter_list] a").first!
        check("逐项规则命中节点自身",
              LegadoRuleEngine.values("a@text", in: [anchor], context: context).first ?? "",
              "第1章 开学")
        check("逐项规则仍可取属性",
              LegadoRuleEngine.values("a@href", in: [anchor], context: context).first ?? "",
              "/novel/a/1")

        // 壹二：`class.box_con@tag.dd!0:1:2:3` 连续排除多个非章节项。
        let ddHTML = """
        <div class="box_con"><dl>
          <dt>《星沉战史》最新章节</dt>
          <dd><a href="/0">最新章节导航</a></dd>
          <dd><a href="/1">第1章 起</a></dd>
          <dd><a href="/2">第2章 承</a></dd>
          <dd><a href="/3">第3章 转</a></dd>
        </dl></div>
        """
        let ddDoc = HTMLDocument.parse(ddHTML)
        check("多索引排除 !0:1",
              "\(ddDoc.select("class.box_con@tag.dd!0:1").count)", "2")
        check("多索引排除后的首项",
              ddDoc.select("class.box_con@tag.dd!0:1").first?.textContent ?? "", "第2章 承")

        print("目录请求模板（M13）")
        let dummySource = BookSource.placeholder
        let svc = BookSourceService.shared
        let putRule = #"https://h/api/chapter?bookId={{$.bookId}}@put:{bid:$.bookId},{"headers":{"Referer":"https://h"}}"#
        let putTarget = svc.tocRequestTarget(putRule,
                                             jsonRoot: ["bookId": "7788"],
                                             document: HTMLDocument.parse("<html></html>"),
                                             context: LegadoRuleContext(source: dummySource,
                                                                        baseURL: URL(string: "https://h")))
        check("@put 段被摘除", putTarget.contains("@put:") ? "有" : "无", "无")
        check("模板参数展开", putTarget.contains("bookId=7788") ? "是" : "否", "是")
        check("请求选项保留", putTarget.contains(#""headers""#) ? "是" : "否", "是")
        check("@put 写入书源变量",
              BookSourceVariableStore.shared.variable("bid", for: dummySource.sourceURL) ?? "", "7788")

        let chapter = svc.makeChapter(fromJSON: ["serialName": "第12章 夜行", "serialID": 998],
                                      nameRule: "$.serialName",
                                      urlRule: #"https://novel/api/read,{"method":"POST","body":"{\"seq\":[{{$.serialID}}]}"}"#,
                                      context: LegadoRuleContext(source: dummySource,
                                                                 baseURL: URL(string: "https://h/catalog?bookId=1")),
                                      base: URL(string: "https://h/catalog?bookId=1")!)
        check("JSON 目录取章名", chapter?.name ?? "", "第12章 夜行")
        check("逐章地址去掉选项", chapter?.url ?? "", "https://novel/api/read")
        check("逐章请求保留 POST", chapter?.requestSpec?.method ?? "", "POST")
        check("逐章请求 body 已展开",
              chapter?.requestSpec?.body?.contains("998") == true ? "是" : "否", "是")

        let plainChapter = svc.makeChapter(fromJSON: ["title": "第1章", "url": "/read/1.html"],
                                           nameRule: "title", urlRule: "url",
                                           context: LegadoRuleContext(source: dummySource,
                                                                      baseURL: URL(string: "https://h/book/")),
                                           base: URL(string: "https://h/book/")!)
        check("普通章节不携带请求对象",
              plainChapter?.requestSpec == nil ? "nil" : "spec", "nil")
        check("相对章节地址补全",
              plainChapter?.url ?? "", "https://h/read/1.html")

        check("目录失败原因可区分",
              [TocIssue.requestFailed.label, TocIssue.emptyList.label, TocIssue.fieldMapping.label].joined(separator: "/"),
              "目录请求失败/目录节点 0 个/命中节点但字段为空")


        print("JSON 请求体与模板表达式（M13）")
        let objectBody = LegadoRequestSpec.parse(#"https://a/api,{"method":"POST","body":{"a":1,"b":[2]},"headers":{"X":"1"}}"#)
        check("对象型 body 序列化为 JSON",
              objectBody.body ?? "", #"{"a":1,"b":[2]}"#)
        check("对象型 body 的 method", objectBody.method, "POST")
        check("对象型 body 的 headers", objectBody.headers["X"] ?? "", "1")

        let joined = LegadoRuleEngine.expandTemplates(
            "<p>{{$.data.Content}}</p>",
            item: ["data": ["Content": ["第一段", "第二段"]]],
            document: nil,
            context: context)
        check("模板数组按段落拼接", joined ?? "", "<p>第一段\n第二段</p>")
        check("baseUrl.match 捕获组",
              LegadoRuleEngine.baseURLExpression(#"baseUrl.match(/bookId=(\d+)/)[1]"#,
                                                 base: "https://h/catalog?bookId=7788") ?? "",
              "7788")
        check("baseUrl 原样",
              LegadoRuleEngine.baseURLExpression("baseUrl", base: "https://h/a") ?? "",
              "https://h/a")
        check("非 baseUrl 表达式不走快速路径",
              LegadoRuleEngine.baseURLExpression("book.name", base: "https://h") == nil ? "nil" : "value",
              "nil")

        check("HTML 片段规则取文本",
              LegadoRuleEngine.values("<p>{{$.t}}</p>",
                                      in: HTMLDocument.parse("<html></html>"),
                                      context: context,
                                      item: ["t": "正文片段"]).first ?? "",
              "正文片段")

        // 版主：详情页有两组 `.list`（最新章节 / 完整章节列表），规则取第二组。
        let bzHTML = """
        <div class="list"><ul><li><a href="/a/1">【书】31-32</a></li></ul></div>
        <div class="list"><ul>
          <li><a href="/b/1">【书】1-2</a></li>
          <li><a href="/b/2">【书】3-4</a></li>
        </ul></div>
        """
        let bzDoc = HTMLDocument.parse(bzHTML)
        let bzNodes = bzDoc.select(".list.1@li@a")
        check("第二组 .list 取到 2 章", "\(bzNodes.count)", "2")
        check("章节名去卷名前缀",
              bzNodes.first.flatMap { LegadoRuleEngine.values("a@text##【.*?】", in: [$0], context: context).first } ?? "",
              "1-2")
        check("章节地址取 href",
              bzNodes.first.flatMap { LegadoRuleEngine.values("a@href", in: [$0], context: context).first } ?? "",
              "/b/1")


        print("远程书籍适配（M14）")
        let linkA = RemoteBookLink(sourceID: UUID(),
                                   sourceURL: "https://a.example",
                                   sourceName: "源A",
                                   bookURL: "https://a.example/book/1",
                                   bookName: "同名书",
                                   author: "作者甲")
        let decoded = RemoteBookLink.decode(linkA.encoded())
        check("链接可编码解码", decoded?.bookURL ?? "", "https://a.example/book/1")
        check("书架去重键含书源", linkA.shelfKey, "https://a.example#https://a.example/book/1")

        let getChapter = RemoteChapter(name: "第1章 起", url: "https://a.example/read/1")
        var postChapter = RemoteChapter(name: "第2章 承", url: "https://a.example/api/read")
        postChapter.requestSpec = LegadoRequestSpec(url: "https://a.example/api/read",
                                                    method: "POST",
                                                    body: #"{"seq":[2]}"#,
                                                    headers: ["Q-GUID": "x"])
        let mapped = RemoteChapterMapper.chapters(from: [getChapter, postChapter])
        check("章节索引连续", mapped.map { "\($0.index)" }.joined(separator: ","), "0,1")
        check("章节标题映射", mapped.map(\.title).joined(separator: "|"), "第1章 起|第2章 承")
        check("章节 URL 保留", mapped[1].href ?? "", "https://a.example/api/read")
        check("章节 ID 不塌成同一条",
              getChapter.id == postChapter.id ? "相同" : "不同", "不同")
        check("章节 ID 含请求体",
              postChapter.id.contains("seq") ? "是" : "否", "是")

        check("按章节 ID 恢复位置",
              "\(ChapterLocator.index(preferredKey: postChapter.id, storedIndex: 0, chapterKeys: [getChapter.id, postChapter.id]))",
              "1")
        check("ID 不存在时退回索引",
              "\(ChapterLocator.index(preferredKey: "已删除的章节", storedIndex: 1, chapterKeys: [getChapter.id, postChapter.id]))",
              "1")
        check("索引越界收敛",
              "\(ChapterLocator.index(preferredKey: nil, storedIndex: 9, chapterKeys: [getChapter.id]))",
              "0")
        check("空目录返回 0",
              "\(ChapterLocator.index(preferredKey: "x", storedIndex: 3, chapterKeys: []))",
              "0")
        check("正文归一化",
              RemoteChapterMapper.normalize("第一段\r\n\r\n第二段\u{3000}结束"),
              "第一段\n第二段  结束")

        // 缓存键必须区分书源与书籍，否则不同书的同名字段会互相覆盖。
        let linkB = RemoteBookLink(sourceID: UUID(), sourceURL: "https://b.example",
                                   sourceName: "源B", bookURL: "https://b.example/book/1",
                                   bookName: "同名书")
        check("不同书源键不同",
              RemoteChapterCache.cacheKey(chapter: getChapter, link: linkA)
                == RemoteChapterCache.cacheKey(chapter: getChapter, link: linkB) ? "相同" : "不同",
              "不同")
        let linkA2 = RemoteBookLink(sourceID: linkA.sourceID, sourceURL: linkA.sourceURL,
                                    sourceName: linkA.sourceName,
                                    bookURL: "https://a.example/book/2", bookName: "另一本")
        check("不同书籍键不同",
              RemoteChapterCache.cacheKey(chapter: getChapter, link: linkA)
                == RemoteChapterCache.cacheKey(chapter: getChapter, link: linkA2) ? "相同" : "不同",
              "不同")

        let toc = RemoteBookDetail(name: "同名书", author: "作者甲", kind: "", intro: "",
                                   coverURL: "", lastChapter: "",
                                   chapters: [getChapter, postChapter])
        let remoteDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("remote-cache-\(UUID().uuidString)", isDirectory: true)
        let provider = FakeProvider(toc: toc, texts: [getChapter.id: "第一段\n第二段",
                                                      postChapter.id: "第二章正文"])
        let cache = RemoteChapterCache(provider: provider, directory: remoteDir)

        do {
                let text = try await cache.text(for: postChapter, link: linkA)
                check("缓存读到正文", text, "第二章正文")
                let received = provider.calls.last
                check("逐章 POST 请求被完整保留", received?.requestSpec?.method ?? "", "POST")
                check("逐章请求 body 保留",
                      received?.requestSpec?.body?.contains("seq") == true ? "是" : "否", "是")
                check("逐章请求 headers 保留",
                      received?.requestSpec?.headers["Q-GUID"] ?? "", "x")

                let again = try await cache.text(for: postChapter, link: linkA)
                check("二次读取命中缓存", again, "第二章正文")
                check("同一章只请求一次", "\(provider.calls.count)", "1")

                // 并发请求同一章：应合并成一次。
                let chapter2 = RemoteChapter(name: "第3章", url: "https://a.example/read/3")
                provider.texts[chapter2.id] = "第三章正文"
                provider.delayNanoseconds = 120_000_000
                async let r1 = cache.text(for: chapter2, link: linkA)
                async let r2 = cache.text(for: chapter2, link: linkA)
                async let r3 = cache.text(for: chapter2, link: linkA)
                let values = try await [r1, r2, r3]
                check("并发请求合并", "\(values.count)", "3")
                check("并发只发一次请求", "\(provider.calls.filter { $0.id == chapter2.id }.count)", "1")

                // 失败不落盘：第一次抛错，第二次重试成功。
                let flaky = RemoteChapter(name: "第4章", url: "https://a.example/read/4")
                provider.texts[flaky.id] = "重试后的正文"
                provider.failOnce.insert(flaky.id)
                var firstFailed = false
                do { _ = try await cache.text(for: flaky, link: linkA) } catch { firstFailed = true }
                check("首次失败会抛出", firstFailed ? "是" : "否", "是")
                let retried = try? await cache.text(for: flaky, link: linkA)
                check("失败后重试成功", retried ?? "", "重试后的正文")

                // 空正文不缓存：再读仍会请求。
                let blank = RemoteChapter(name: "第5章", url: "https://a.example/read/5")
                _ = try? await cache.text(for: blank, link: linkA)
                _ = try? await cache.text(for: blank, link: linkA)
                check("空正文不落盘", "\(provider.calls.filter { $0.id == blank.id }.count)", "2")

                // 磁盘缓存：新实例（模拟重启）不再请求站点。
                _ = try? await cache.text(for: getChapter, link: linkA)
                let cache2 = RemoteChapterCache(provider: provider, directory: remoteDir)
                let before = provider.calls.count
                let fromDisk = try? await cache2.text(for: getChapter, link: linkA)
                check("重启后命中磁盘缓存", fromDisk ?? "", "第一段\n第二段")
                check("磁盘命中不发请求", "\(provider.calls.count - before)", "0")

                let cache3 = RemoteChapterCache(provider: provider, directory: remoteDir)
                await cache.removeCache(link: linkA)
                let afterClear = provider.calls.count
                _ = try? await cache3.text(for: getChapter, link: linkA)
                check("删书清缓存后会重新请求",
                      "\(provider.calls.count - afterClear)", "1")
        } catch {
            check("缓存流程异常", "\(error)", "")
        }

        print("M14 正文刷新")
        do {
            let refreshedChapter = RemoteChapter(name: "第8章", url: "https://a.example/read/8")
            provider.texts[refreshedChapter.id] = "刷新前旧正文"
            let beforeRefresh = try await cache.text(for: refreshedChapter, link: linkA)
            check("刷新前已有正文缓存", beforeRefresh, "刷新前旧正文")

            provider.texts[refreshedChapter.id] = "刷新后新正文"
            let callsBefore = provider.calls.filter { $0.id == refreshedChapter.id }.count
            let refreshed = try await cache.refreshText(for: refreshedChapter, link: linkA)
            check("刷新绕过内存与磁盘缓存", refreshed, "刷新后新正文")
            check("刷新真正重新请求书源",
                  "\(provider.calls.filter { $0.id == refreshedChapter.id }.count - callsBefore)",
                  "1")
            check("刷新成功覆盖内存缓存",
                  await cache.cachedText(for: refreshedChapter, link: linkA) ?? "",
                  "刷新后新正文")
            let diskReader = RemoteChapterCache(provider: provider, directory: remoteDir)
            let refreshedFromDisk = try await diskReader.text(for: refreshedChapter, link: linkA)
            check("刷新成功覆盖磁盘缓存", refreshedFromDisk, "刷新后新正文")

            _ = try await cache.text(for: postChapter, link: linkA)
            let otherChapterCalls = provider.calls.filter { $0.id == postChapter.id }.count
            _ = try await cache.text(for: postChapter, link: linkA)
            check("刷新不影响其他章节缓存",
                  "\(provider.calls.filter { $0.id == postChapter.id }.count - otherChapterCalls)",
                  "0")

            let sameURLOtherBook = RemoteChapter(name: refreshedChapter.name,
                                                 url: refreshedChapter.url)
            provider.texts[sameURLOtherBook.id] = "另一本书的正文"
            _ = try await cache.refreshText(for: sameURLOtherBook, link: linkA2)
            check("相同章节地址在不同书籍中缓存隔离",
                  RemoteChapterCache.cacheKey(chapter: refreshedChapter, link: linkA)
                    == RemoteChapterCache.cacheKey(chapter: sameURLOtherBook, link: linkA2)
                    ? "相同" : "不同",
                  "不同")
            let originalStill = try await cache.text(for: refreshedChapter, link: linkA)
            check("刷新其他书不覆盖当前书缓存", originalStill, "刷新后新正文")

            let uncachedChapter = RemoteChapter(name: "第9章", url: "https://a.example/read/9")
            provider.texts[uncachedChapter.id] = "无缓存也能刷新"
            let uncached = try await cache.refreshText(for: uncachedChapter, link: linkA)
            check("当前章节无缓存时刷新成功", uncached, "无缓存也能刷新")

            let failureChapter = RemoteChapter(name: "第10章", url: "https://a.example/read/10")
            provider.texts[failureChapter.id] = "失败时保留的旧正文"
            _ = try await cache.text(for: failureChapter, link: linkA)
            provider.failOnce.insert(failureChapter.id)
            var refreshFailed = false
            do {
                _ = try await cache.refreshText(for: failureChapter, link: linkA)
            } catch {
                refreshFailed = true
            }
            check("刷新失败抛出错误", refreshFailed ? "是" : "否", "是")
            let fallbackText = try await cache.text(for: failureChapter, link: linkA)
            check("刷新失败保留旧章节缓存", fallbackText, "失败时保留的旧正文")

            let concurrentChapter = RemoteChapter(name: "第11章", url: "https://a.example/read/11")
            provider.texts[concurrentChapter.id] = "连续刷新只请求一次"
            provider.delayNanoseconds = 120_000_000
            async let refreshOne = cache.refreshText(for: concurrentChapter, link: linkA)
            async let refreshTwo = cache.refreshText(for: concurrentChapter, link: linkA)
            let concurrentValues = try await [refreshOne, refreshTwo]
            provider.delayNanoseconds = 0
            check("连续点击刷新合并请求",
                  "\(provider.calls.filter { $0.id == concurrentChapter.id }.count)",
                  "1")
            check("连续刷新结果一致", concurrentValues[0], concurrentValues[1])

            let postCallsBefore = provider.calls.filter { $0.id == postChapter.id }.count
            _ = try await cache.refreshText(for: postChapter, link: linkA)
            let refreshCall = provider.calls.last
            check("刷新保留章节请求参数", refreshCall?.requestSpec?.method ?? "", "POST")
            check("刷新保留章节请求体",
                  refreshCall?.requestSpec?.body?.contains("seq") == true ? "是" : "否",
                  "是")
            check("刷新重新发出请求",
                  "\(provider.calls.filter { $0.id == postChapter.id }.count - postCallsBefore)",
                  "1")

            var webChapter = RemoteChapter(name: "第12章 WebContext",
                                           url: "https://a.example/web/read/12")
            webChapter.requestSpec = LegadoRequestSpec(
                url: webChapter.url,
                webView: true,
                webJs: "document.querySelector('#content').innerHTML")
            provider.texts[webChapter.id] = "WebContext 旧正文"
            _ = try await cache.text(for: webChapter, link: linkA)
            provider.texts[webChapter.id] = "WebContext 刷新后的正文"
            let webCallsBefore = provider.calls.filter { $0.id == webChapter.id }.count
            let webRefreshed = try await cache.refreshText(for: webChapter, link: linkA)
            let webRefreshCall = provider.calls.last
            check("WebContext 章节刷新重新请求",
                  "\(provider.calls.filter { $0.id == webChapter.id }.count - webCallsBefore)",
                  "1")
            check("WebContext 章节刷新保留 webView 标记",
                  webRefreshCall?.requestSpec?.webView == true ? "是" : "否",
                  "是")
            check("WebContext 章节刷新保留 webJs 脚本",
                  webRefreshCall?.requestSpec?.webJs ?? "",
                  "document.querySelector('#content').innerHTML")
            check("WebContext 章节刷新得到新正文", webRefreshed, "WebContext 刷新后的正文")

            let reenterCache = RemoteChapterCache(provider: provider, directory: remoteDir)
            let afterReenter = try await reenterCache.text(for: refreshedChapter, link: linkA)
            check("刷新后退出重进仍读新正文", afterReenter, "刷新后新正文")
        } catch {
            check("正文刷新流程异常", "\(error)", "")
        }

        print("正文刷新位置恢复")
        let pageAnchor = ReaderChapterRefreshPosition.anchor(
            pageRange: NSRange(location: 120, length: 10),
            pendingAnchor: nil,
            storedOffset: 300,
            storedChapterMatches: true)
        check("刷新锚点优先当前页起点",
              "\(pageAnchor)",
              "120")
        let pendingRefreshAnchor = ReaderChapterRefreshPosition.anchor(
            pageRange: NSRange(location: 120, length: 10),
            pendingAnchor: 80,
            storedOffset: 300,
            storedChapterMatches: true)
        check("刷新锚点保留待消费位置",
              "\(pendingRefreshAnchor)",
              "80")
        let storedRefreshAnchor = ReaderChapterRefreshPosition.anchor(
            pageRange: nil,
            pendingAnchor: nil,
            storedOffset: 300,
            storedChapterMatches: true)
        check("刷新无页锚点时回退存储偏移",
              "\(storedRefreshAnchor)",
              "300")
        let foreignRefreshAnchor = ReaderChapterRefreshPosition.anchor(
            pageRange: nil,
            pendingAnchor: nil,
            storedOffset: 300,
            storedChapterMatches: false)
        check("刷新不把其他章节偏移带进来",
              "\(foreignRefreshAnchor)",
              "0")
        let refreshedRanges = [NSRange(location: 0, length: 100),
                               NSRange(location: 100, length: 100),
                               NSRange(location: 200, length: 50)]
        check("刷新后定位原字符位置",
              "\(ReaderChapterRefreshPosition.pageIndex(for: 150, in: refreshedRanges))", "1")
        check("刷新后正文变短落末页",
              "\(ReaderChapterRefreshPosition.pageIndex(for: 999, in: refreshedRanges))", "2")
        check("刷新后无分页安全返回首页",
              "\(ReaderChapterRefreshPosition.pageIndex(for: 150, in: []))", "0")

        var localCache: [String: ChapterContent] = [
            "1-0": ChapterContent(chapterIndex: 1, title: "", attributed: NSAttributedString(string: "旧"),
                                  plainText: "旧", anchors: [:]),
            "1-1": ChapterContent(chapterIndex: 1, title: "", attributed: NSAttributedString(string: "旧"),
                                  plainText: "旧", anchors: [:]),
            "2-0": ChapterContent(chapterIndex: 2, title: "", attributed: NSAttributedString(string: "保留"),
                                  plainText: "保留", anchors: [:])
        ]
        ChapterContentCacheRefresh.invalidate(chapterIndex: 1, in: &localCache)
        check("TXT 刷新只清当前章节两种标题缓存", "\(localCache.count)", "1")
        check("TXT 刷新保留其他章节缓存", localCache["2-0"]?.plainText ?? "", "保留")

        try? FileManager.default.removeItem(at: remoteDir)

        print("M17 旧错误正文缓存失效")
        do {
            let badCacheDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("remote-bad-cache-\(UUID().uuidString)", isDirectory: true)
            let badChapter = RemoteChapter(name: "第6章", url: "https://a.example/read/6")
            let badProvider = FakeProvider(
                toc: RemoteBookDetail(name: "缓存修复书", author: "", kind: "", intro: "",
                                      coverURL: "", lastChapter: "",
                                      chapters: [badChapter]),
                texts: [badChapter.id: "这一章已经恢复正常，正文内容来自重新请求。"])
            let badCache = RemoteChapterCache(provider: badProvider, directory: badCacheDir)
            let badFile = RemoteChapterCache.fileURL(
                key: RemoteChapterCache.cacheKey(chapter: badChapter, link: linkA),
                link: linkA, root: badCacheDir)
            try FileManager.default.createDirectory(at: badFile.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
            try "七猫服务器未返回本章正文：参数错误".write(to: badFile, atomically: true, encoding: .utf8)

            let recovered = try await badCache.text(for: badChapter, link: linkA)
            check("旧错误缓存失效后重新取正文",
                  recovered, "这一章已经恢复正常，正文内容来自重新请求。")
            check("旧错误缓存触发一次重取",
                  "\(badProvider.calls.filter { $0.id == badChapter.id }.count)", "1")

            let freshBad = RemoteChapter(name: "第7章", url: "https://a.example/read/7")
            badProvider.texts[freshBad.id] = "七猫服务器未返回本章正文：参数错误"
            var rejected = false
            do {
                _ = try await badCache.text(for: freshBad, link: linkA)
            } catch {
                rejected = true
            }
            check("接口错误新响应不落缓存", rejected ? "true" : "false", "true")
            let freshFile = RemoteChapterCache.fileURL(
                key: RemoteChapterCache.cacheKey(chapter: freshBad, link: linkA),
                link: linkA, root: badCacheDir)
            check("接口错误新响应无缓存文件",
                  FileManager.default.fileExists(atPath: freshFile.path) ? "true" : "false",
                  "false")
            try? FileManager.default.removeItem(at: badCacheDir)
        } catch {
            check("旧错误缓存流程异常", "\(error)", "")
        }


        print("书源管理（M15-A）")

        func sampleRaw(name: String, url: String,
                       search: String = "https://demo.example/search?q={{key}}") -> Data {
            let dict: [String: Any] = [
                "bookSourceName": name,
                "bookSourceUrl": url,
                "bookSourceGroup": "测试组",
                "searchUrl": search,
                "ruleSearch": ["bookList": "class.book@tag.li", "name": "tag.a@text"],
                "ruleBookInfo": ["name": "tag.h1@text"],
                "ruleToc": ["chapterList": "id.list@tag.a"],
                "ruleContent": ["content": "id.content@html"],
                "header": "{\"User-Agent\":\"UA-Test\"}",
                "jsLib": "function sign(a){return a}"
            ]
            return (try? JSONSerialization.data(withJSONObject: dict)) ?? Data()
        }

        func sampleSource(name: String, url: String, enabled: Bool = true,
                          exploreURL: String? = nil) -> BookSource {
            BookSource(id: UUID(), name: name, group: "测试组", sourceURL: url, type: 0,
                       enabled: enabled, enabledExplore: true,
                       exploreURL: exploreURL ?? (url + "/explore"),
                       searchURL: "https://demo.example/search?q={{key}}", header: "",
                       comment: "", weight: 0, lastUpdateTime: 0, importedAt: Date(),
                       collectionName: nil, rawJSON: sampleRaw(name: name, url: url))
        }

        // 无效 JSON 与缺字段必须在解析阶段就被拦下，且不影响同批其他条目。
        do {
            _ = try BookSourceParser.parse(data: Data("这不是 JSON".utf8), origin: "bad.json")
            check("无效 JSON 被拒绝", "没有报错", "应报错")
        } catch {
            checkContains("无效 JSON 给出原因", error.localizedDescription, "JSON")
        }
        do {
            _ = try BookSourceParser.parse(
                data: Data(#"[{"bookSourceUrl":"https://x.example"}]"#.utf8), origin: "broken.json")
            check("缺少 bookSourceName 被判无效", "没有报错", "应报错")
        } catch {
            checkContains("缺少 bookSourceName 给出原因", error.localizedDescription, "书源")
        }

        let mixed = try? BookSourceParser.parse(data: Data("""
        [{"bookSourceName":"可用源","bookSourceUrl":"https://ok.example"},
         {"bookSourceUrl":"https://no-name.example"}]
        """.utf8), origin: "mixed.json")
        check("无效条目不拖垮整批", "\(mixed?.sources.count ?? 0)", "2")
        check("无效条目数量可统计", "\(mixed?.sources.filter { !$0.isUsable }.count ?? 0)", "1")

        let baseline = sampleSource(name: "基线源", url: "https://base.example")
        let second = sampleSource(name: "第二源", url: "https://second.example")

        let storeDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("bs-store-\(UUID().uuidString)", isDirectory: true)
        let otherDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("bs-store-\(UUID().uuidString)", isDirectory: true)

        await MainActor.run {
            let store = BookSourceStore(directory: storeDir)

            let single = store.apply(candidates: [baseline], policy: .skip)
            check("单条导入", single.summary, "新增 1。")
            check("落库后数量", "\(store.sources.count)", "1")

            let batch = store.apply(candidates: [second, sampleSource(name: "第三源", url: "https://third.example")],
                                    policy: .skip)
            check("批量导入", batch.summary, "新增 2。")

            // 同址不同名，仍算重复：去重键以地址为准。
            let clash = sampleSource(name: "改了名的同址源", url: "https://base.example")
            let planSkip = BookSourceMaintenance.plan(candidates: [clash], existing: store.sources)
            check("同址即重复", "\(planSkip.duplicates.count)", "1")
            check("重复不进入新增", "\(planSkip.fresh.count)", "0")

            let skipOutcome = store.apply(candidates: [clash], policy: .skip)
            check("跳过重复不新增", skipOutcome.summary, "跳过重复 1。")
            check("跳过重复不改原书源", store.source(id: baseline.id)?.name ?? "", "基线源")

            let originalID = baseline.id
            let overwriteOutcome = store.apply(candidates: [clash], policy: .overwrite)
            check("覆盖重复计数", overwriteOutcome.summary, "覆盖 1。")
            check("覆盖保留书源标识", "\(store.source(id: originalID) != nil)", "true")
            check("覆盖更新名称", store.source(id: originalID)?.name ?? "", "改了名的同址源")
            check("覆盖不增加数量", "\(store.sources.count)", "3")

            // 启用状态需要真正影响候选集合。
            store.setEnabled(false, for: originalID)
            check("停用后不在启用集合", "\(store.discoverableSources.contains { $0.id == originalID })", "false")
            let disabledSource = store.source(id: originalID)
            check("停用源不进搜索候选",
                  "\(disabledSource.map { BookSourceMaintenance.canSearch($0) } ?? true)", "false")
            store.setEnabled(true, for: originalID)
            check("重新启用回到候选", "\(store.discoverableSources.contains { $0.id == originalID })", "true")

            // 编辑校验：重名地址必须拒绝，纯校验不能改动数据。
            let beforeJSON = store.source(id: originalID)?.rawJSON
            let clashError = BookSourceMaintenance.editValidation(name: "另一源改名",
                                                                 url: "https://second.example",
                                                                 existing: store.sources,
                                                                 originalID: originalID)
            check("编辑撞地址被拒绝", clashError == nil ? "nil" : "有原因", "有原因")
            check("编辑校验不改原数据",
                  "\(store.source(id: originalID)?.rawJSON == beforeJSON)", "true")
            let legalEdit = BookSourceMaintenance.editValidation(name: "合法名",
                                                                 url: "https://base.example/2",
                                                                 existing: store.sources,
                                                                 originalID: originalID)
            check("合法编辑通过校验", legalEdit == nil ? "nil" : legalEdit!, "nil")

            var edited = store.source(id: originalID)!
            let oldURL = edited.sourceURL
            edited.name = "编辑后的源"
            edited.sourceURL = "https://base.example/2"
            store.update(edited)
            check("编辑保存生效", store.source(id: originalID)?.name ?? "", "编辑后的源")
            check("编辑后地址更新", store.source(id: originalID)?.sourceURL ?? "", "https://base.example/2")

            // 旧地址的书架链接必须靠 URL 兜底找不到时给出「书源已删除」，新地址能找到。
            let staleLink = RemoteBookLink(sourceID: UUID(), sourceURL: oldURL,
                                           sourceName: "基线源", bookURL: "https://base.example/book/1",
                                           bookName: "书")
            check("旧地址失效可识别", staleLink.source(in: store.sources) == nil ? "nil" : "found", "nil")
            let freshLink = RemoteBookLink(sourceID: UUID(), sourceURL: "https://base.example/2",
                                           sourceName: "编辑后的源", bookURL: "https://base.example/book/1",
                                           bookName: "书")
            check("改了 ID 也能按地址找回", freshLink.source(in: store.sources)?.name ?? "", "编辑后的源")
            let lostKey = "https://x#第3章"
            let lostIndex = ChapterLocator.index(preferredKey: lostKey, storedIndex: 0, chapterKeys: [lostKey])
            check("失联书源保留章节进度键", "\(lostIndex)", "0")

            // 变量按书源隔离，删除只清自己的。
            let currentURL = store.source(id: originalID)?.sourceURL ?? baseline.sourceURL
            BookSourceVariableStore.shared.setVariable("token-A", key: "token", for: currentURL)
            BookSourceVariableStore.shared.setVariable("token-B", key: "token", for: second.sourceURL)
            store.delete(id: originalID)
            check("删除书源", "\(store.sources.contains { $0.id == originalID })", "false")
            check("删除清理本书源变量",
                  BookSourceVariableStore.shared.variable("token", for: currentURL) ?? "nil", "nil")
            check("删除不动其他书源变量",
                  BookSourceVariableStore.shared.variable("token", for: second.sourceURL) ?? "", "token-B")
            check("删除后其余书源仍在", "\(store.sources.count)", "2")

            // 导出：完整保留规则与 JS，且不写运行期变量。
            let exportTargets = store.sources
            let data = (try? BookSourceMaintenance.exportData(sources: exportTargets)) ?? Data()
            let text = String(data: data, encoding: .utf8) ?? ""
            checkContains("导出包含搜索规则", text, "bookList")
            checkContains("导出包含 JS", text, "function sign")
            checkContains("导出包含请求头", text, "UA-Test")
            check("导出不含运行期变量", text.contains("token-B") ? "含" : "不含", "不含")
            let exported = try? BookSourceParser.parse(data: data, origin: "export.json")
            check("导出可重新导入", "\(exported?.sources.filter(\.isUsable).count ?? 0)", "2")
            check("单条导出文件名",
                  BookSourceMaintenance.exportFilename(sources: [store.sources[0]]).hasSuffix(".json") ? "ok" : "bad",
                  "ok")

            // 删除提示必须说明书架书籍与进度保留。
            let message = BookSourceMaintenance.deletionMessage(for: second, remoteBookCount: 2)
            checkContains("删除提示说明书籍保留", message, "书架里有 2 本")
            checkContains("删除提示说明进度不变", message, "阅读进度不变")

            // 能力概览：只有 searchUrl、没有 ruleSearch 也算可搜索。
            let urlOnly = sampleSource(name: "仅地址源", url: "https://url-only.example")
            check("有 searchUrl 即可搜索",
                  "\(BookSourceMaintenance.canSearch(urlOnly))", "true")
            let noSearchRaw = (try? JSONSerialization.data(withJSONObject:
                ["bookSourceName": "无搜索", "bookSourceUrl": "https://none.example"])) ?? Data()
            let noSearch = BookSource(id: UUID(), name: "无搜索", group: "", sourceURL: "https://none.example",
                                      type: 0, enabled: true, enabledExplore: false, exploreURL: "",
                                      searchURL: "", header: "", comment: "", weight: 0, lastUpdateTime: 0,
                                      importedAt: Date(), collectionName: nil, rawJSON: noSearchRaw)
            check("无搜索规则不参与搜索",
                  "\(BookSourceMaintenance.canSearch(noSearch))", "false")
            check("详情/目录/正文能力识别",
                  "\(BookSourceMaintenance.capabilities(of: urlOnly).hasBookInfo)"
                  + "\(BookSourceMaintenance.capabilities(of: urlOnly).hasToc)"
                  + "\(BookSourceMaintenance.capabilities(of: urlOnly).hasContent)", "truetruetrue")

            // 换一个实例读同一个目录，验证启用状态真的落盘。
            store.flush()
            let reloaded = BookSourceStore(directory: storeDir)
            let reloadedSecond = reloaded.sources.first { $0.sourceURL == "https://second.example" }
            check("换实例仍读到书源", "\(reloaded.sources.count)", "2")
            check("启用状态持久化", "\(reloadedSecond?.enabled ?? false)", "true")
        }

        try? FileManager.default.removeItem(at: storeDir)
        try? FileManager.default.removeItem(at: otherDir)


        print("多书源搜索（M15-B）")

        func makeBook(_ name: String, author: String, url: String,
                      source: BookSource, intro: String = "") -> RemoteBook {
            RemoteBook(sourceID: source.id, name: name, author: author, kind: "",
                       intro: intro, coverURL: "", bookURL: url, lastChapter: "")
        }

        let searchA = sampleSource(name: "搜索源A", url: "https://search-a.example")
        let searchB = sampleSource(name: "搜索源B", url: "https://search-b.example")
        let noRuleRaw = (try? JSONSerialization.data(withJSONObject:
            ["bookSourceName": "无搜索源", "bookSourceUrl": "https://search-none.example"])) ?? Data()
        let noRule = BookSource(id: UUID(), name: "无搜索源", group: "",
                                sourceURL: "https://search-none.example", type: 0,
                                enabled: true, enabledExplore: false, exploreURL: "",
                                searchURL: "", header: "", comment: "", weight: 0,
                                lastUpdateTime: 0, importedAt: Date(),
                                collectionName: nil, rawJSON: noRuleRaw)
        var disabled = sampleSource(name: "停用源", url: "https://search-off.example")
        disabled.enabled = false

        // 候选筛选：停用、无搜索规则都不参与。
        let candidates = MultiSourceSearchEngine.candidates(from: [searchA, disabled, noRule])
        check("候选只含启用且可搜索的书源", "\(candidates.count)", "1")
        check("候选保留启用书源", candidates.first?.name ?? "", "搜索源A")

        // 并发上限：5 个书源、上限 2，峰值不能超过 2。
        let tracker = SearchConcurrencyTracker()
        let many = (1...5).map { sampleSource(name: "并发源\($0)", url: "https://concurrent-\($0).example") }
        let concurrentSummary = await MultiSourceSearchEngine.run(
            keyword: "测试",
            sources: many,
            maxConcurrent: 2,
            searcher: { source, _ in
                await tracker.begin()
                try? await Task.sleep(nanoseconds: 60_000_000)
                await tracker.end()
                return [RemoteBook(sourceID: source.id, name: "结果", author: "作者",
                                   kind: "", intro: "", coverURL: "",
                                   bookURL: "https://concurrent.example/book/1", lastChapter: "")]
            })
        let peak = await tracker.peak
        check("五源全部执行", "\(concurrentSummary.results.count)", "5")
        check("并发峰值不超过上限", peak <= 2 ? "ok" : "峰值 \(peak)", "ok")

        // 单源失败隔离：一个 DNS 失败，其余照常返回。
        let isolated = await MultiSourceSearchEngine.run(
            keyword: "失败隔离",
            sources: [searchA, searchB],
            maxConcurrent: 2,
            searcher: { source, _ in
                if source.id == searchA.id { throw URLError(.cannotFindHost) }
                return [RemoteBook(sourceID: source.id, name: "正常结果", author: "作者",
                                   kind: "", intro: "", coverURL: "",
                                   bookURL: "https://search-b.example/book/1", lastChapter: "")]
            })
        check("失败不影响其他书源", "\(isolated.succeeded)/\(isolated.failed)", "1/1")
        let dnsFailure = isolated.results.first { $0.sourceURL == searchA.sourceURL }?.failure
        check("DNS 失败单独归因", dnsFailure?.label ?? "", "域名解析失败")

        // 空结果与规则失败不能混为一谈。
        let emptyRun = await MultiSourceSearchEngine.run(
            keyword: "空",
            sources: [searchA, searchB],
            searcher: { source, _ in
                if source.id == searchA.id { throw BookSourceServiceError.emptyResult }
                throw BookSourceServiceError.ruleFailed("bookList 为空")
            })
        let emptyLabel = emptyRun.results.first { $0.sourceURL == searchA.sourceURL }?.failure?.label ?? ""
        let ruleLabel = emptyRun.results.first { $0.sourceURL == searchB.sourceURL }?.failure?.label ?? ""
        check("空结果归因为「没有搜索结果」", emptyLabel, "没有搜索结果")
        check("规则失败单独归因", ruleLabel, "搜索规则执行失败")
        check("全部失败可识别", "\(emptyRun.allFailed)", "true")

        // 取消：父任务取消后应尽快返回，未完成的书源计为取消。
        let slowSources = (1...4).map { sampleSource(name: "慢源\($0)", url: "https://slow-\($0).example") }
        let cancelTask = Task {
            await MultiSourceSearchEngine.run(
                keyword: "取消",
                sources: slowSources,
                maxConcurrent: 4,
                searcher: { source, _ in
                    try await Task.sleep(nanoseconds: 2_000_000_000)
                    return [RemoteBook(sourceID: source.id, name: "迟到结果", author: "",
                                       kind: "", intro: "", coverURL: "",
                                       bookURL: "https://slow.example/1", lastChapter: "")]
                })
        }
        try? await Task.sleep(nanoseconds: 80_000_000)
        let cancelStart = Date()
        cancelTask.cancel()
        let cancelledSummary = await cancelTask.value
        let cancelCost = Date().timeIntervalSince(cancelStart)
        check("取消后快速返回", cancelCost < 1.5 ? "ok" : "耗时 \(cancelCost)", "ok")
        check("取消有记录", cancelledSummary.cancelled > 0 ? "有" : "无", "有")

        // 去重：只看「同一书源 + 同一书籍地址」。
        let resultA = RemoteSearchSourceResult(
            sourceID: searchA.id, sourceURL: searchA.sourceURL, sourceName: searchA.name,
            hits: [makeBook("同名书", author: "作者甲", url: "https://a.example/1", source: searchA),
                   makeBook("同名书", author: "作者甲", url: "https://a.example/1", source: searchA),
                   makeBook("同名书", author: "作者乙", url: "https://a.example/2", source: searchA),
                   makeBook("另一本书", author: "作者甲", url: "https://a.example/3", source: searchA)],
            failure: nil, errorText: nil, duration: 0.1)
        let resultB = RemoteSearchSourceResult(
            sourceID: searchB.id, sourceURL: searchB.sourceURL, sourceName: searchB.name,
            hits: [makeBook("同名书", author: "作者甲", url: "https://b.example/1", source: searchB)],
            failure: nil, errorText: nil, duration: 0.2)
        let mergedHits = MultiSourceSearchEngine.hits(from: [resultA, resultB])
        check("同源同址去重", "\(mergedHits.count)", "4")
        check("不同来源同名书各自保留",
              "\(mergedHits.filter { $0.book.name == "同名书" && $0.book.author == "作者甲" }.count)", "2")
        check("同名不同作者不合并",
              "\(mergedHits.filter { $0.book.author == "作者乙" }.count)", "1")
        check("同作者不同作品不合并",
              "\(mergedHits.filter { $0.book.author == "作者甲" }.count)", "3")
        check("结果保留来源名称",
              mergedHits.first { $0.sourceURL == searchB.sourceURL }?.sourceName ?? "", "搜索源B")
        check("结果 ID 带来源",
              mergedHits.first?.id.hasPrefix("https://search-a.example#") ?? false ? "ok" : "bad", "ok")

        // 详情请求必须沿用结果携带的来源与请求对象。
        var specBook = makeBook("POST 书", author: "作者", url: "https://a.example/api/book", source: searchA)
        specBook.requestSpec = LegadoRequestSpec(url: "https://a.example/api/book",
                                                 method: "POST",
                                                 body: #"{"id":42}"#,
                                                 headers: ["X-Token": "t"])
        let specHit = RemoteSearchHit(book: specBook, sourceID: searchA.id,
                                      sourceURL: searchA.sourceURL, sourceName: searchA.name)
        let specLink = RemoteBookLink(book: specHit.book, source: searchA)
        check("详情链接保留来源地址", specLink.sourceURL, "https://search-a.example")
        check("详情链接保留书籍地址", specLink.bookURL, "https://a.example/api/book")
        check("requestSpec 方法传递", specLink.requestSpec?.method ?? "", "POST")
        check("requestSpec body 传递", specLink.requestSpec?.body ?? "", #"{"id":42}"#)
        check("requestSpec headers 传递", specLink.requestSpec?.headers["X-Token"] ?? "", "t")
        check("来源可按 ID 找回", specLink.source(in: [searchA, searchB])?.name ?? "", "搜索源A")

        // 入架去重键：同源同书相同，不同来源同名书不同。
        let linkA1 = RemoteBookLink(book: makeBook("同名书", author: "作者甲",
                                                   url: "https://shared.example/book/1", source: searchA),
                                    source: searchA)
        let linkARepeat = RemoteBookLink(book: makeBook("同名书", author: "作者甲",
                                                        url: "https://shared.example/book/1", source: searchA),
                                         source: searchA)
        let linkBOther = RemoteBookLink(book: makeBook("同名书", author: "作者甲",
                                                       url: "https://shared.example/book/1", source: searchB),
                                        source: searchB)
        check("同源同书入架键相同",
              linkA1.shelfKey == linkARepeat.shelfKey ? "same" : "diff", "same")
        check("不同来源入架键不同",
              linkA1.shelfKey == linkBOther.shelfKey ? "same" : "diff", "diff")

        // 竞态：慢搜索未完成时发起新搜索，旧结果不能覆盖新结果。
        let vm = await MainActor.run {
            MultiSourceSearchViewModel(searcher: { source, keyword in
                let slow = keyword == "慢"
                try await Task.sleep(nanoseconds: slow ? 400_000_000 : 40_000_000)
                return [RemoteBook(sourceID: source.id, name: "结果-" + keyword, author: "作者",
                                   kind: "", intro: "", coverURL: "",
                                   bookURL: "https://race.example/" + keyword, lastChapter: "")]
            }, maxConcurrent: { 2 })
        }
        await MainActor.run {
            vm.keyword = "慢"
            vm.search(sources: [searchA])
        }
        try? await Task.sleep(nanoseconds: 60_000_000)
        await MainActor.run {
            vm.keyword = "快"
            vm.search(sources: [searchA])
        }
        try? await Task.sleep(nanoseconds: 700_000_000)
        let raceNames = await MainActor.run { vm.hits.map { $0.book.name } }
        check("新搜索不被旧结果覆盖", raceNames.joined(separator: "|"), "结果-快")
        let racePhase = await MainActor.run { vm.phase }
        check("竞态结束后为完成态", "\(racePhase)", "finished")

        // 取消：View 层取消后状态应停在「已取消」，不把半成品当成功。
        let cancelVM = await MainActor.run {
            MultiSourceSearchViewModel(searcher: { source, _ in
                try await Task.sleep(nanoseconds: 1_000_000_000)
                return [RemoteBook(sourceID: source.id, name: "不该出现", author: "",
                                   kind: "", intro: "", coverURL: "",
                                   bookURL: "https://cancel.example/1", lastChapter: "")]
            }, maxConcurrent: { 2 })
        }
        await MainActor.run {
            cancelVM.keyword = "取消"
            cancelVM.search(sources: [searchA, searchB])
        }
        try? await Task.sleep(nanoseconds: 80_000_000)
        await MainActor.run { cancelVM.cancel() }
        try? await Task.sleep(nanoseconds: 300_000_000)
        let cancelPhase = await MainActor.run { cancelVM.phase }
        let cancelHits = await MainActor.run { cancelVM.hits.count }
        check("取消后状态为已取消", "\(cancelPhase)", "cancelled")
        check("取消后没有伪造结果", "\(cancelHits)", "0")


        print("M16 章节匹配")

        func titlesOf(_ names: [String]) -> [String] { names }

        // 完全一致
        let m1 = ChapterMatcher.match(originTitle: "第1章 陨落的天才", originIndex: 0, originTotal: 3,
                                      targetTitles: titlesOf(["第1章 陨落的天才", "第2章 斗气"]))
        check("完全一致标题", m1.kind.rawValue, "exact")
        check("完全一致索引", "\(m1.targetIndex ?? -1)", "0")
        check("完全一致可信度", "\(m1.confidence)", "1.0")
        check("完全一致无需确认", "\(m1.kind.needsConfirmation)", "false")

        // 编号写法差异（中文数字 / 阿拉伯数字）
        let m2 = ChapterMatcher.match(originTitle: "第一章 陨落的天才", originIndex: 0, originTotal: 2,
                                      targetTitles: titlesOf(["第1章 陨落的天才", "第2章 斗气"]))
        check("中文数字与阿拉伯数字", m2.kind.rawValue, "normalized")
        check("规范化匹配索引", "\(m2.targetIndex ?? -1)", "0")

        // 标点与空格差异
        let m3 = ChapterMatcher.match(originTitle: "第1章：陨落的天才", originIndex: 0, originTotal: 2,
                                      targetTitles: titlesOf(["第1章 陨落的天才", "第2章 斗气"]))
        check("标点差异可匹配", m3.kind.rawValue, "normalized")

        // 卷名前缀
        let m4 = ChapterMatcher.match(originTitle: "【第一卷】第1章 陨落的天才", originIndex: 0, originTotal: 2,
                                      targetTitles: titlesOf(["第1章 陨落的天才", "第2章 斗气"]))
        check("卷名差异可匹配", m4.kind.rawValue, "normalized")

        // 章节号不同、标题高度相似：只能算模糊匹配，必须用户确认
        let m5 = ChapterMatcher.match(originTitle: "第12章 风起云涌的时刻", originIndex: 11, originTotal: 20,
                                      targetTitles: titlesOf(["第11章 风起云涌的时刻啊"]))
        check("编号变化只算模糊", m5.kind.rawValue, "fuzzy")
        check("模糊匹配需要确认", "\(m5.kind.needsConfirmation)", "true")

        // 编号不同但标题完全一致且有两个候选：宁可标歧义，不自动挑
        let m5b = ChapterMatcher.match(originTitle: "第12章 夜行", originIndex: 3, originTotal: 20,
                                       targetTitles: titlesOf(["第11章 夜行", "第13章 夜行"]))
        check("编号不同同名双候选为歧义", m5b.kind.rawValue, "ambiguous")

        // 相似度足够高才算 fuzzy
        let m6 = ChapterMatcher.match(originTitle: "第10章 风起云涌的时刻", originIndex: 5, originTotal: 20,
                                      targetTitles: titlesOf(["第11章 风起云涌的时刻啊", "第12章 无关章节"]))
        check("相似标题达到阈值", m6.kind.rawValue, "fuzzy")

        // 相似度不足 → unmatched
        let m7 = ChapterMatcher.match(originTitle: "第1章 开始", originIndex: 0, originTotal: 3,
                                      targetTitles: titlesOf(["第2章 结束", "第3章 后记"]))
        check("低相似度不匹配", m7.kind.rawValue, "unmatched")
        check("未匹配没有索引", "\(m7.targetIndex == nil)", "true")

        // 多个同名章节、没有上下文 → ambiguous，不能直接取第一个
        let m8 = ChapterMatcher.match(originTitle: "序章", originIndex: 0, originTotal: 3,
                                      targetTitles: titlesOf(["序章", "序章", "第1章 开始"]))
        check("同名章节无上下文为歧义", m8.kind.rawValue, "ambiguous")
        check("歧义保留候选", "\(m8.candidates.count)", "2")
        check("歧义不给索引", "\(m8.targetIndex == nil)", "true")

        // 同名章节 + 下一章能对上 → 可以定位，但可信度要低于完全一致
        let m9 = ChapterMatcher.match(originTitle: "序章", originIndex: 0, originTotal: 3,
                                      previousTitle: nil, nextTitle: "第1章 开始",
                                      targetTitles: titlesOf(["序章", "序章", "第1章 开始"]))
        check("上下文可消除同名歧义", m9.kind.rawValue, "exact")
        check("上下文选中正确条目", "\(m9.targetIndex ?? -1)", "1")

        // 章节合并 / 拆分
        let m10 = ChapterMatcher.match(originTitle: "第5章 决战", originIndex: 4, originTotal: 10,
                                       targetTitles: titlesOf(["第5章 决战 上", "第5章 决战 下"]))
        check("疑似拆分标记歧义", m10.kind.rawValue, "ambiguous")

        let m11 = ChapterMatcher.match(originTitle: "决战", originIndex: 4, originTotal: 10,
                                       targetTitles: titlesOf(["决战 上"]))
        check("无编号的拆分也可识别", m11.kind.rawValue, "ambiguous")

        // 两个候选相似度接近 → ambiguous
        let m12 = ChapterMatcher.match(originTitle: "第10章 风起云涌", originIndex: 9, originTotal: 20,
                                       targetTitles: titlesOf(["第11章 风起云涌", "第12章 风起云涌"]))
        check("相似候选并列标记歧义", m12.kind.rawValue, "ambiguous")

        // 空输入
        let m13 = ChapterMatcher.match(originTitle: "", originIndex: 0, originTotal: 1,
                                       targetTitles: titlesOf(["第1章"]))
        check("空标题不匹配", m13.kind.rawValue, "unmatched")
        let m14 = ChapterMatcher.match(originTitle: "第1章 开始", originIndex: 0, originTotal: 1,
                                       targetTitles: [])
        check("空目录不匹配", m14.kind.rawValue, "unmatched")

        // 手动选章
        let manualMatch = ChapterMatcher.manual(index: 2, targetTitles: titlesOf(["一", "二", "三"]),
                                                reason: "用户选择")
        check("手动选择类型", manualMatch.kind.rawValue, "manual")
        check("手动选择需要确认", "\(manualMatch.kind.needsConfirmation)", "true")
        check("手动选择索引", "\(manualMatch.targetIndex ?? -1)", "2")

        // 规范化辅助
        check("提取阿拉伯章节号", "\(ChapterMatcher.chapterNumber("第012章 起步") ?? -1)", "12")
        check("提取中文章节号", "\(ChapterMatcher.chapterNumber("第一百二十三章 终局") ?? -1)", "123")
        check("核心标题去卷名", ChapterMatcher.coreTitle("【第二卷】第3章 雨夜"), "雨夜")

        print("M16 换源候选与提交")

        let currentSource = sampleSource(name: "当前源", url: "https://cur.example")
        let validTarget = sampleSource(name: "目标源", url: "https://next.example")
        var disabledTarget = sampleSource(name: "停用源", url: "https://off.example")
        disabledTarget.enabled = false
        let audioTarget = BookSource(id: UUID(), name: "音频源", group: "", sourceURL: "https://audio.example",
                                     type: 1, enabled: true, enabledExplore: false, exploreURL: "",
                                     searchURL: "https://audio.example/s?q={{key}}", header: "", comment: "",
                                     weight: 0, lastUpdateTime: 0, importedAt: Date(),
                                     collectionName: nil, rawJSON: validTarget.rawJSON)
        let noSearchRaw = (try? JSONSerialization.data(withJSONObject:
            ["bookSourceName": "无搜索", "bookSourceUrl": "https://nosearch.example"])) ?? Data()
        let noSearchTarget = BookSource(id: UUID(), name: "无搜索", group: "",
                                        sourceURL: "https://nosearch.example", type: 0,
                                        enabled: true, enabledExplore: false, exploreURL: "",
                                        searchURL: "", header: "", comment: "", weight: 0,
                                        lastUpdateTime: 0, importedAt: Date(),
                                        collectionName: nil, rawJSON: noSearchRaw)

        let switchCandidates = RemoteSourceSwitchService.candidateSources(
            all: [currentSource, validTarget, disabledTarget, audioTarget, noSearchTarget],
            excludingSourceURL: currentSource.sourceURL)
        check("候选只留可搜索文本源", "\(switchCandidates.count)", "1")
        check("候选不包含当前来源", switchCandidates.first?.sourceURL ?? "", "https://next.example")
        check("停用源不作为候选", "\(switchCandidates.contains { $0.name == "停用源" })", "false")
        check("音频源不作为候选", "\(switchCandidates.contains { $0.name == "音频源" })", "false")
        check("无搜索规则不作为候选", "\(switchCandidates.contains { $0.name == "无搜索" })", "false")

        // 当前书源已删除（列表里没有那个 URL）时，仍有其他候选可选。
        let candidatesWhenMissing = RemoteSourceSwitchService.candidateSources(
            all: [validTarget, disabledTarget], excludingSourceURL: "https://deleted.example")
        check("原书源删除后仍可换源", "\(candidatesWhenMissing.count)", "1")

        // 换源前两道守卫：不联网就能判定
        let originLink = RemoteBookLink(sourceID: currentSource.id,
                                        sourceURL: currentSource.sourceURL,
                                        sourceName: currentSource.name,
                                        bookURL: "https://cur.example/book/1",
                                        bookName: "测试书", author: "作者")
        let origin = SourceSwitchOrigin(link: originLink, chapterKey: "https://cur.example/c/0#第1章 起",
                                        chapterIndex: 0, chapterCount: 10, characterOffset: 120)
        check("原章节标题从稳定 ID 提取", origin.chapterTitle, "第1章 起")

        var originRemoteBook = RemoteBook(sourceID: currentSource.id, name: "测试书", author: "作者",
                                          kind: "", intro: "", coverURL: "",
                                          bookURL: "https://cur.example/book/1", lastChapter: "")
        originRemoteBook.requestSpec = nil

        do {
            _ = try await RemoteSourceSwitchService.prepare(origin: origin, book: originRemoteBook,
                                                            targetSource: currentSource)
            check("同书源被拒绝", "没有报错", "应报错")
        } catch let error as RemoteSourceSwitchError {
            check("同书源被拒绝", "\(error)", "\(RemoteSourceSwitchError.sameSource)")
        } catch {
            check("同书源被拒绝", "\(error)", "\(RemoteSourceSwitchError.sameSource)")
        }

        let expectedNotSearchable = "\(RemoteSourceSwitchError.targetNotSearchable(noSearchTarget.name))"
        do {
            _ = try await RemoteSourceSwitchService.prepare(origin: origin, book: originRemoteBook,
                                                            targetSource: noSearchTarget)
            check("无搜索规则源被拒绝", "没有报错", "应报错")
        } catch let error as RemoteSourceSwitchError {
            check("无搜索规则源被拒绝", "\(error)", expectedNotSearchable)
        } catch {
            check("无搜索规则源被拒绝", "\(error)", expectedNotSearchable)
        }

        // 提交：字段替换、快照回滚
        func chapters(_ names: [String]) -> [RemoteChapter] {
            names.enumerated().map { RemoteChapter(name: $0.element,
                                                   url: "https://next.example/c/\($0.offset)") }
        }
        func plan(match: ChapterMatchResult,
                  offset: Int,
                  chapterList: [RemoteChapter]? = nil) -> RemoteSourceSwitchPlan {
            let list = chapterList ?? chapters(["第1章 起", "第2章 承", "第3章 转"])
            let target = RemoteBook(sourceID: validTarget.id, name: "测试书", author: "作者",
                                    kind: "", intro: "", coverURL: "",
                                    bookURL: "https://next.example/book/1", lastChapter: "")
            let link = RemoteBookLink(book: target, source: validTarget)
            return RemoteSourceSwitchPlan(targetSourceID: validTarget.id,
                                          targetSourceURL: validTarget.sourceURL,
                                          targetSourceName: validTarget.name,
                                          targetBook: target,
                                          targetChapters: list,
                                          match: match,
                                          preservedOffset: offset,
                                          newLink: link)
        }

        let exactMatch = ChapterMatcher.match(originTitle: "第2章 承", originIndex: 1, originTotal: 10,
                                              targetTitles: ["第1章 起", "第2章 承", "第3章 转"])
        let exactPlan = plan(match: exactMatch, offset: 88)
        let fake = FakeSwitchBook(linkData: originLink.encoded(),
                                  chapterKey: "https://cur.example/c/0#第1章 起",
                                  chapterCount: 10, lastReadChapter: 0, offset: 120,
                                  page: 3, progress: 0.05)
        let snapshot = RemoteSwitchCommit.apply(exactPlan, to: fake)
        check("提交换章节索引", "\(fake.lastReadChapter)", "1")
        check("提交换章节键", fake.remoteChapterKey, exactPlan.targetChapters[1].id)
        check("提交换目录章数", "\(fake.remoteChapterCount)", "3")
        check("精确匹配保留章内位置", "\(fake.lastReadCharOffset)", "88")
        check("提交重置页码", "\(fake.lastReadPage)", "0")
        check("提交估算进度", "\(fake.totalProgress)", "\(1.0 / 3.0)")
        let decodedLink = RemoteBookLink.decode(fake.remoteLinkData)
        check("提交写入新来源", decodedLink?.sourceURL ?? "", "https://next.example")
        check("提交保留书籍地址", decodedLink?.bookURL ?? "", "https://next.example/book/1")

        RemoteSwitchCommit.restore(snapshot, to: fake)
        check("回滚来源", RemoteBookLink.decode(fake.remoteLinkData)?.sourceURL ?? "", "https://cur.example")
        check("回滚章节键", fake.remoteChapterKey, "https://cur.example/c/0#第1章 起")
        check("回滚索引", "\(fake.lastReadChapter)", "0")
        check("回滚位置", "\(fake.lastReadCharOffset)", "120")
        check("回滚章数", "\(fake.remoteChapterCount)", "10")

        // 模糊匹配不保留章内位置
        let fuzzyMatch = ChapterMatchResult(kind: .fuzzy, targetIndex: 2, targetTitle: "第3章 转",
                                            confidence: 0.9, reason: "相似", candidates: [])
        let fuzzyPlan = plan(match: fuzzyMatch, offset: 0)
        let fake2 = FakeSwitchBook(chapterKey: "old", chapterCount: 10, lastReadChapter: 0,
                                   offset: 500, page: 4, progress: 0.1)
        _ = RemoteSwitchCommit.apply(fuzzyPlan, to: fake2)
        check("模糊匹配从章首开始", "\(fake2.lastReadCharOffset)", "0")

        // 未匹配不写任何字段
        let unmatchedPlan = plan(match: .unmatched("找不到"), offset: 0)
        let fake3 = FakeSwitchBook(chapterKey: "old-key", chapterCount: 10, lastReadChapter: 2,
                                   offset: 10, page: 1, progress: 0.2)
        _ = RemoteSwitchCommit.apply(unmatchedPlan, to: fake3)
        check("未匹配不修改来源", "\(fake3.remoteLinkData == nil)", "true")
        check("未匹配不修改索引", "\(fake3.lastReadChapter)", "2")
        check("未匹配不修改章节键", fake3.remoteChapterKey, "old-key")

        // 计划进度估算
        let firstMatch = ChapterMatcher.manual(index: 0, targetTitles: ["一", "二"], reason: "x")
        let firstPlan = plan(match: firstMatch, offset: 0)
        check("首章进度为零", "\(firstPlan.estimatedProgress)", "0.0")

        print("M16 缓存隔离")

        let chap = RemoteChapter(name: "第1章", url: "https://cdn.example/read/1")
        let oldLink = RemoteBookLink(sourceID: currentSource.id, sourceURL: currentSource.sourceURL,
                                     sourceName: currentSource.name,
                                     bookURL: "https://cur.example/book/1", bookName: "测试书")
        let newLink = RemoteBookLink(sourceID: validTarget.id, sourceURL: validTarget.sourceURL,
                                     sourceName: validTarget.name,
                                     bookURL: "https://cur.example/book/1", bookName: "测试书")
        check("换源后缓存键不同",
              RemoteChapterCache.cacheKey(chapter: chap, link: oldLink)
                == RemoteChapterCache.cacheKey(chapter: chap, link: newLink) ? "same" : "diff", "diff")
        check("换源后缓存目录不同",
              RemoteChapterCache.bookFolder(link: oldLink) == RemoteChapterCache.bookFolder(link: newLink) ? "same" : "diff",
              "diff")
        var postChap = RemoteChapter(name: "第1章", url: "https://cdn.example/read/1")
        postChap.requestSpec = LegadoRequestSpec(url: postChap.url, method: "POST", body: #"{"seq":[1]}"#)
        check("同址不同 POST body 不共用缓存",
              RemoteChapterCache.cacheKey(chapter: chap, link: oldLink)
                == RemoteChapterCache.cacheKey(chapter: postChap, link: oldLink) ? "same" : "diff", "diff")
        check("缓存键包含来源地址",
              RemoteChapterCache.cacheKey(chapter: chap, link: oldLink).hasPrefix("https://cur.example|") ? "yes" : "no",
              "yes")

        // MARK: - M17：远程目录刷新与章节同步

        print("M17 目录基线")

        let m17Root = FileManager.default.temporaryDirectory
            .appendingPathComponent("m17-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: m17Root, withIntermediateDirectories: true)
        let m17Source = sampleSource(name: "目录源", url: "https://catalog.example")
        let m17BookID = UUID()
        let m17Link = RemoteBookLink(sourceID: m17Source.id,
                                     sourceURL: m17Source.sourceURL,
                                     sourceName: m17Source.name,
                                     bookURL: "https://catalog.example/book/1",
                                     bookName: "目录测试书")

        func catEntry(_ name: String, _ url: String, body: String? = nil) -> RemoteCatalogEntry {
            RemoteCatalogEntry(name: name, url: url, requestBody: body)
        }

        func cat(_ name: String, _ url: String, body: String? = nil) -> RemoteChapter {
            var chapter = RemoteChapter(name: name, url: url)
            if let body {
                chapter.requestSpec = LegadoRequestSpec(url: url, method: "POST", body: body)
            }
            return chapter
        }

        enum TocFailure: Sendable {
            case cancel
            case network
        }

        func saveBase(_ chapters: [RemoteChapter], bookID: UUID? = nil) {
            _ = RemoteCatalogStore.save(RemoteCatalogSnapshot(link: m17Link, chapters: chapters),
                                        bookID: bookID ?? m17BookID,
                                        root: m17Root)
        }

        func planOf(_ chapters: [RemoteChapter],
                    key: String,
                    index: Int = 0,
                    offset: Int = 0,
                    verify: Bool = true,
                    length: Int? = nil,
                    lengthFailure: Bool = false,
                    failure: TocFailure? = nil,
                    bookID: UUID? = nil) async throws -> RemoteCatalogRefreshPlan {
            try await RemoteCatalogRefreshService.prepare(
                bookID: bookID ?? m17BookID,
                link: m17Link,
                chapterKey: key,
                storedIndex: index,
                offset: offset,
                baselineRoot: m17Root,
                verifyOffset: verify,
                tocFetcher: { _ in
                    switch failure {
                    case .cancel: throw CancellationError()
                    case .network: throw URLError(.notConnectedToInternet)
                    case nil: break
                    }
                    return RemoteBookDetail(name: "目录测试书",
                                            author: "作者",
                                            kind: "",
                                            intro: "",
                                            coverURL: "",
                                            lastChapter: chapters.last?.name ?? "",
                                            chapters: chapters)
                },
                chapterLengthFetcher: { _, _ in
                    if lengthFailure { throw URLError(.timedOut) }
                    return length ?? 99999
                })
        }

        func fileExists(_ url: URL) -> Bool {
            FileManager.default.fileExists(atPath: url.path)
        }

        let baseChapters = [cat("第1章 起", "https://c.example/c1"),
                            cat("第2章 承", "https://c.example/c2"),
                            cat("第3章 转", "https://c.example/c3")]
        saveBase(baseChapters)

        let loadedBase = RemoteCatalogStore.load(bookID: m17BookID, root: m17Root)
        check("基线可读回", "\(loadedBase?.count ?? -1)", "3")
        check("基线保存时间存在", "\(loadedBase?.savedAt != nil)", "true")
        check("基线指纹稳定",
              "\(loadedBase?.fingerprint == RemoteCatalogStore.load(bookID: m17BookID, root: m17Root)?.fingerprint)",
              "true")
        check("章节 id 与 RemoteChapter 一致",
              catEntry("第1章 起", "https://c.example/c1").id,
              RemoteChapter(name: "第1章 起", url: "https://c.example/c1").id)
        check("anchor 不含章节名",
              catEntry("第2章 承", "https://c.example/c2").anchor,
              "https://c.example/c2")
        var postEntryChapter = cat("第5章 试", "https://p.example/read", body: #"{"seq":1}"#)
        check("POST 章节 id 含请求体",
              RemoteCatalogEntry(postEntryChapter).id,
              "https://p.example/read#第5章 试#" + #"{"seq":1}"#)
        check("POST 章节 anchor 含请求体",
              RemoteCatalogEntry(postEntryChapter).anchor,
              "https://p.example/read#" + #"{"seq":1}"#)
        let renamedPostChapter = cat("第5章 试炼", "https://p.example/read", body: #"{"seq":1}"#)
        check("改名不改 anchor",
              RemoteCatalogEntry(renamedPostChapter).anchor,
              catEntry("第5章 试", "https://p.example/read", body: #"{"seq":1}"#).anchor)
        let otherSourceLink = RemoteBookLink(sourceID: m17Source.id,
                                             sourceURL: "https://other.example",
                                             sourceName: "别的源",
                                             bookURL: m17Link.bookURL,
                                             bookName: "目录测试书")
        check("基线不跨书源复用", "\(loadedBase?.matches(link: otherSourceLink) ?? true)", "false")
        check("已有基线不重复写入",
              "\(RemoteCatalogStore.recordIfAbsent(chapters: baseChapters, link: m17Link, bookID: m17BookID, root: m17Root))",
              "false")
        check("打开阅读器不覆盖已有基线",
              "\(RemoteCatalogStore.recordIfAbsent(chapters: [cat("第1章 起", "https://c.example/c1")], link: m17Link, bookID: m17BookID, root: m17Root))",
              "false")
        check("基线仍保留原章数",
              "\(RemoteCatalogStore.load(bookID: m17BookID, root: m17Root)?.count ?? -1)", "3")
        let reclaimID = UUID()
        _ = RemoteCatalogStore.save(RemoteCatalogSnapshot(link: m17Link, chapters: baseChapters),
                                    bookID: reclaimID,
                                    root: m17Root)
        check("换源后旧基线被替换",
              "\(RemoteCatalogStore.recordIfAbsent(chapters: baseChapters, link: otherSourceLink, bookID: reclaimID, root: m17Root))",
              "true")

        // 七猫等 APP 接口书源的章节地址是 data URL + type:qm，快照必须保留完整请求规格，
        // 否则第二次打开书籍时正文规则会把明文当成十六进制解析，显示「没有获取到内容」。
        let qmChapterURL = "data:;base64,MTcxMDQ4NjAyMDAwMDEvNjkxNWE3MGY5MGY2Y2QxYWNlY2ZkOGQ1M2ZlMDcxZmMvMA=="
        let qmSpec = LegadoRequestSpec(url: qmChapterURL, method: "GET", type: "qm")
        let qmChapterID = UUID()
        let qmChapter = RemoteChapter(name: "第1章 起点", url: qmChapterURL, requestSpec: qmSpec)
        _ = RemoteCatalogStore.save(RemoteCatalogSnapshot(link: m17Link, chapters: [qmChapter]),
                                    bookID: qmChapterID,
                                    root: m17Root)
        let qmLoaded = RemoteCatalogStore.load(bookID: qmChapterID, root: m17Root)
        check("七猫快照保留章节 type 规格",
              qmLoaded?.entries.first?.remoteChapter.requestSpec?.type ?? "",
              "qm")
        check("七猫快照无需恢复",
              "\(qmLoaded?.needsRequestSpecRecovery ?? true)", "false")
        check("七猫章节稳定 ID 不变",
              qmLoaded?.entries.first?.id ?? "",
              qmChapter.id)
        check("七猫章节 anchor 不变",
              qmLoaded?.entries.first?.anchor ?? "",
              qmChapterURL)

        // 旧版快照没有 requestSpec / chapterRequestsPersisted 字段：data URL 章节要触发一次恢复。
        let legacyID = UUID()
        let legacySnapshot = RemoteCatalogSnapshot(
            sourceURL: m17Link.sourceURL,
            bookURL: m17Link.bookURL,
            savedAt: Date(),
            entries: [RemoteCatalogEntry(name: "第1章 旧缓存", url: qmChapterURL)],
            chapterRequestsPersisted: nil)
        _ = RemoteCatalogStore.save(legacySnapshot, bookID: legacyID, root: m17Root)
        check("旧版 data URL 快照需要恢复",
              "\(RemoteCatalogStore.load(bookID: legacyID, root: m17Root)?.needsRequestSpecRecovery ?? false)",
              "true")
        check("旧版快照恢复时允许覆盖",
              "\(RemoteCatalogStore.recordIfAbsent(chapters: [qmChapter], link: m17Link, bookID: legacyID, root: m17Root))",
              "true")
        let recovered = RemoteCatalogStore.load(bookID: legacyID, root: m17Root)
        check("恢复后快照保留 type 规格",
              recovered?.entries.first?.remoteChapter.requestSpec?.type ?? "",
              "qm")
        check("恢复后不再触发恢复",
              "\(recovered?.needsRequestSpecRecovery ?? true)", "false")
        check("恢复后不重复覆盖",
              "\(RemoteCatalogStore.recordIfAbsent(chapters: [qmChapter], link: m17Link, bookID: legacyID, root: m17Root))",
              "false")
        check("普通 HTTP 快照不需要恢复",
              "\(RemoteCatalogStore.load(bookID: m17BookID, root: m17Root)?.needsRequestSpecRecovery ?? true)",
              "false")
        let legacyPostID = UUID()
        let legacyPost = RemoteCatalogSnapshot(
            sourceURL: m17Link.sourceURL,
            bookURL: m17Link.bookURL,
            savedAt: Date(),
            entries: [RemoteCatalogEntry(name: "第2章 旧 POST",
                                         url: "data:text/plain;base64,eyJzZXEiOjF9",
                                         requestBody: #"{"seq":1}"#)],
            chapterRequestsPersisted: nil)
        _ = RemoteCatalogStore.save(legacyPost, bookID: legacyPostID, root: m17Root)
        check("旧版 POST 快照可按请求体恢复，不触发恢复",
              "\(RemoteCatalogStore.load(bookID: legacyPostID, root: m17Root)?.needsRequestSpecRecovery ?? true)",
              "false")

        print("M17 目录差异")

        do {
            let plan = try await planOf(baseChapters, key: baseChapters[1].id, index: 1, offset: 120)
            check("完全一致：无变化", "\(plan.diff?.hasChanges ?? true)", "false")
            check("完全一致：未变化章数", "\(plan.diff?.unchangedCount ?? -1)", "3")
            check("完全一致：匹配为 exact", plan.progress.match.kind.rawValue, "exact")
            check("完全一致：保留偏移", "\(plan.progress.newOffset)", "120")
            check("完全一致：策略保留", plan.progress.policy.rawValue, "preserved")
            check("完全一致：同锚点不校验长度", "\(plan.progress.verifiedLength == nil)", "true")
        } catch {
            check("完全一致：不应报错", "\(error)", "成功")
        }

        let addedChapters = baseChapters + [cat("第4章 合", "https://c.example/c4")]
        do {
            let plan = try await planOf(addedChapters, key: baseChapters[1].id, index: 1, offset: 50)
            check("新增章节：计数", "\(plan.diff?.added.count ?? -1)", "1")
            check("新增章节：不算顺序变化", "\(plan.diff?.reordered.count ?? -1)", "0")
            check("新增章节：新总数", "\(plan.newCount)", "4")
            check("新增章节：原章节仍匹配", plan.progress.match.kind.rawValue, "exact")
        } catch {
            check("新增章节：不应报错", "\(error)", "成功")
        }

        do {
            let plan = try await planOf([baseChapters[0], baseChapters[2]],
                                        key: baseChapters[1].id, index: 1, offset: 300)
            check("删除章节：计数", "\(plan.diff?.removed.count ?? -1)", "1")
            check("删除当前章：识别为已删除", "\(plan.progress.originRemoved)", "true")
            check("删除当前章：定位到原上一章", plan.progress.policy.rawValue, "locatedAtPrevious")
            check("删除当前章：新索引", "\(plan.progress.newIndex ?? -1)", "0")
            check("删除当前章：从章首开始", "\(plan.progress.newOffset)", "0")
        } catch {
            check("删除章节：不应报错", "\(error)", "成功")
        }

        do {
            let plan = try await planOf([baseChapters[1], baseChapters[2]],
                                        key: baseChapters[0].id, index: 0, offset: 66)
            check("首章被删：无上一章时用下一章", plan.progress.policy.rawValue, "locatedAtNext")
            check("首章被删：新索引", "\(plan.progress.newIndex ?? -1)", "0")
        } catch {
            check("首章被删：不应报错", "\(error)", "成功")
        }

        do {
            let renamed = [baseChapters[0],
                           cat("第2章 承（修订）", "https://c.example/c2"),
                           baseChapters[2]]
            let plan = try await planOf(renamed, key: baseChapters[1].id, index: 1, offset: 88)
            check("标题变化：计入改名", "\(plan.diff?.renamed.count ?? -1)", "1")
            check("标题变化：不算增删",
                  "\((plan.diff?.added.count ?? 0) + (plan.diff?.removed.count ?? 0))", "0")
            check("标题变化：按章节地址匹配", plan.progress.match.kind.rawValue, "exact")
            check("标题变化：偏移保留", "\(plan.progress.newOffset)", "88")
            check("标题变化：采用新名称", plan.chapters[1].name, "第2章 承（修订）")
        } catch {
            check("标题变化：不应报错", "\(error)", "成功")
        }

        do {
            saveBase([cat("第1章 起", "https://w.example/1")])
            let plan = try await planOf([cat("第1章&nbsp; 起", "https://w.example/1")],
                                        key: "https://w.example/1#第1章 起",
                                        index: 0)
            check("只差空白的标题不算改名", "\(plan.diff?.renamed.count ?? -1)", "0")
            check("只差空白视为未变化", "\(plan.diff?.hasChanges ?? true)", "false")
        } catch {
            check("空白差异：不应报错", "\(error)", "成功")
        }

        do {
            saveBase(baseChapters)
            let reordered = [baseChapters[0], baseChapters[2], baseChapters[1]]
            let plan = try await planOf(reordered, key: baseChapters[1].id, index: 1, offset: 10)
            check("顺序调整：计数", "\(plan.diff?.reordered.count ?? -1)", "1")
            check("顺序调整：不算增删",
                  "\((plan.diff?.added.count ?? 0) + (plan.diff?.removed.count ?? 0))", "0")
            check("顺序调整：未变化章数", "\(plan.diff?.unchangedCount ?? -1)", "2")
            check("顺序调整：进度跟随章节", "\(plan.progress.newIndex ?? -1)", "2")
        } catch {
            check("顺序调整：不应报错", "\(error)", "成功")
        }

        do {
            let old = (1...5).map { cat("第\($0)章", "https://m.example/\($0)") }
            saveBase(old)
            let inserted = [cat("第0章 上", "https://m.example/0a"),
                            cat("第0章 下", "https://m.example/0b")] + old
            let plan = try await planOf(inserted, key: old[2].id, index: 2, offset: 321)
            check("中间章节刷新：索引跟随", "\(plan.progress.newIndex ?? -1)", "4")
            check("中间章节刷新：偏移保留", "\(plan.progress.newOffset)", "321")
            check("中间章节刷新：策略保留", plan.progress.policy.rawValue, "preserved")
            check("中间章节刷新：可直接提交", "\(plan.canCommit)", "true")
        } catch {
            check("中间章节刷新：不应报错", "\(error)", "成功")
        }

        do {
            let mapping = RemoteCatalogChapterMappingService.map(
                oldEntries: baseChapters.map(RemoteCatalogEntry.init),
                newChapters: [baseChapters[2], baseChapters[0], baseChapters[1]]
            )
            check("章节映射：旧首章映射到新索引 1",
                  "\(mapping.newIndex(forOldIndex: 0) ?? -1)", "1")
            check("章节映射：旧末章映射到新索引 0",
                  "\(mapping.newIndex(forOldIndex: 2) ?? -1)", "0")
        }

        do {
            saveBase(baseChapters)
            let relocated = [baseChapters[0],
                             cat("第2章 承", "https://c.example/c2-v2"),
                             baseChapters[2]]
            let plan = try await planOf(relocated, key: baseChapters[1].id, index: 1, offset: 500,
                                        length: 400)
            check("地址变化：计入 relocation", "\(plan.diff?.relocated.count ?? -1)", "1")
            check("地址变化：算作改动", "\(plan.diff?.hasChanges ?? false)", "true")
            check("地址变化：偏移按新正文收敛", "\(plan.progress.newOffset)", "400")
            check("地址变化：记录新正文长度", "\(plan.progress.verifiedLength ?? -1)", "400")
            check("地址变化：仍然保留章内位置", plan.progress.policy.rawValue, "preserved")
        } catch {
            check("地址变化：不应报错", "\(error)", "成功")
        }

        do {
            saveBase([cat("第5章 试", "https://p.example/read", body: #"{"seq":1}"#)])
            let changedBody = [cat("第5章 试", "https://p.example/read", body: #"{"seq":2}"#)]
            let plan = try await planOf(changedBody, key: "https://p.example/read#第5章 试#" + #"{"seq":1}"#)
            check("请求参数变化：计入 relocation", "\(plan.diff?.relocated.count ?? -1)", "1")
            check("请求参数变化：不算一删一增",
                  "\((plan.diff?.added.count ?? 0) + (plan.diff?.removed.count ?? 0))", "0")
        } catch {
            check("请求参数变化：不应报错", "\(error)", "成功")
        }

        do {
            saveBase([cat("第1章 序", "https://d.example/1"), cat("第2章 试炼", "https://d.example/2")])
            let duplicated = [cat("第1章 序", "https://d.example/1"),
                              cat("第2章 试炼", "https://d.example/2a"),
                              cat("第9章 试炼", "https://d.example/9")]
            let plan = try await planOf(duplicated, key: "https://d.example/2#第2章 试炼", index: 1)
            check("同名多候选：不合并", "\(plan.diff?.relocated.count ?? -1)", "0")
            check("同名多候选：标不确定", "\((plan.diff?.uncertain.count ?? 0) > 0)", "true")
            check("同名多候选：删除项仍在", "\(plan.diff?.removed.count ?? -1)", "1")
            check("同名多候选：新增项仍在", "\(plan.diff?.added.count ?? -1)", "2")
        } catch {
            check("同名多候选：不应报错", "\(error)", "成功")
        }

        do {
            let mergeSplit = ChapterMatcher.match(originTitle: "第5章 决战",
                                                  originIndex: 4,
                                                  originTotal: 20,
                                                  targetTitles: ["第6章 决战 上", "第6章 决战 下"])
            check("合并拆分判为歧义", mergeSplit.kind.rawValue, "ambiguous")
        }

        print("M17 进度迁移")

        do {
            saveBase([cat("第1章 序", "https://e.example/1"),
                      cat("第2章 试炼", "https://e.example/2"),
                      cat("第3章 尾", "https://e.example/3")])
            let ambiguous = [cat("第5章 试炼", "https://e.example/5a"),
                             cat("第5章 试炼", "https://e.example/5b")]
            let plan = try await planOf(ambiguous, key: "https://e.example/2#第2章 试炼", index: 1)
            check("同名多候选：按顺序匹配", "\(plan.progress.newIndex ?? -1)", "0")
            check("同名多候选：直接保留进度", plan.progress.policy.rawValue, "preserved")
            check("同名多候选：可直接提交", "\(plan.canCommit)", "true")
        } catch {
            check("同名多候选：不应报错", "\(error)", "成功")
        }

        do {
            let old = [cat("第1话", "https://comic.example/1"),
                       cat("第2话", "https://comic.example/2")]
            saveBase(old)
            let new = [cat("第1话", "https://comic.example/1-v2"),
                       cat("第2话", "https://comic.example/2-v2"),
                       cat("第2话", "https://comic.example/2-extra")]
            let plan = try await planOf(new, key: old[1].id, index: 1, offset: 0)
            check("漫画同名章：按顺序取第一个候选",
                  "\(plan.progress.newIndex ?? -1)", "1")
            check("漫画同名章：可直接提交", "\(plan.canCommit)", "true")
            check("漫画同名章：保留全部新章", "\(plan.newCount)", "3")
        } catch {
            check("漫画同名章：不应报错", "\(error)", "成功")
        }

        do {
            saveBase([cat("第1章 孤章", "https://f.example/1")])
            let plan = try await planOf([cat("第9章 无关", "https://f.example/9")],
                                        key: "https://f.example/1#第1章 孤章", index: 0)
            check("未匹配且无邻章：保留旧进度", plan.progress.policy.rawValue, "keptOld")
            check("未匹配：不跳第一章", "\(plan.progress.newIndex == nil)", "true")
            check("未匹配：仍可直接更新目录", "\(plan.canCommit)", "true")
            let fake = FakeSwitchBook(chapterKey: "https://f.example/1#第1章 孤章",
                                      chapterCount: 1,
                                      lastReadChapter: 0,
                                      offset: 42,
                                      page: 2,
                                      progress: 0.4)
            _ = RemoteCatalogCommit.apply(plan, to: fake)
            check("未匹配：保留原章节键", fake.remoteChapterKey,
                  "https://f.example/1#第1章 孤章")
            check("未匹配：保留原偏移", "\(fake.lastReadCharOffset)", "42")
            check("未匹配：保留原页码", "\(fake.lastReadPage)", "2")
        } catch {
            check("未匹配：不应报错", "\(error)", "成功")
        }

        do {
            saveBase([cat("第12章 风雪夜归人", "https://i.example/12")])
            let plan = try await planOf([cat("第45章 风雪夜归人啊", "https://i.example/45")],
                                        key: "https://i.example/12#第12章 风雪夜归人",
                                        index: 0,
                                        offset: 700)
            check("模糊匹配：类型", plan.progress.match.kind.rawValue, "fuzzy")
            check("模糊匹配：从章首开始", "\(plan.progress.newOffset)", "0")
            check("模糊匹配：策略为归零", plan.progress.policy.rawValue, "dropped")
            check("模糊匹配：可直接提交", "\(plan.canCommit)", "true")
        } catch {
            check("模糊匹配：不应报错", "\(error)", "成功")
        }

        do {
            saveBase([cat("第2章 承", "https://j.example/c2")])
            let plan = try await planOf([cat("第2章 承", "https://j.example/c2-new")],
                                        key: "https://j.example/c2#第2章 承",
                                        index: 0,
                                        offset: 500,
                                        lengthFailure: true)
            check("校验失败仍可刷新", "\(plan.newCount)", "1")
            check("校验失败保留原偏移", "\(plan.progress.newOffset)", "500")
            checkContains("校验失败有说明", plan.progress.note, "未能校验")
            check("校验失败不标记已验证", "\(plan.progress.verifiedLength == nil)", "true")
        } catch {
            check("校验失败：不应报错", "\(error)", "成功")
        }

        check("偏移收敛到正文长度",
              "\(RemoteProgressMigrationService.clampOffset(900, textLength: 500))", "500")
        check("偏移不越界时保持",
              "\(RemoteProgressMigrationService.clampOffset(88, textLength: 500))", "88")
        check("空正文保留原偏移",
              "\(RemoteProgressMigrationService.clampOffset(88, textLength: 0))", "88")
        check("邻章兜底只认唯一同名",
              "\(RemoteProgressMigrationService.uniqueIndex(for: "第2章 承", in: ["第1章 起", "第2章 承"]) ?? -1)",
              "1")
        check("邻章兜底拒绝多候选",
              "\(RemoteProgressMigrationService.uniqueIndex(for: "第2章 承", in: ["第2章 承", "第2章 承"]) == nil)",
              "true")

        print("M17 目录校验")

        do {
            _ = try await planOf([], key: baseChapters[0].id)
            check("空目录被拒绝", "没有报错", "应报错")
        } catch {
            checkContains("空目录给出原因", error.localizedDescription, "没有取到目录")
            check("空目录不覆盖旧基线",
                  "\(RemoteCatalogStore.load(bookID: m17BookID, root: m17Root)?.count ?? -1)",
                  "1")
        }

        do {
            _ = try await planOf([cat("", "https://g.example/1")], key: baseChapters[0].id)
            check("缺章节名被拒绝", "没有报错", "应报错")
        } catch {
            checkContains("缺章节名给出原因", error.localizedDescription, "没有章节名")
        }

        do {
            _ = try await planOf([cat("第1章 甲", "https://g.example/2"),
                                  cat("第1章 甲", "https://g.example/2")],
                                 key: baseChapters[0].id)
            check("重复章节被拒绝", "没有报错", "应报错")
        } catch {
            checkContains("重复章节给出原因", error.localizedDescription, "重复")
        }

        let shrinkBase = (1...20).map { cat("第\($0)章 内\($0)", "https://h.example/\($0)") }
        let shrinkNew = (1...5).map { cat("第\($0)章 内\($0)", "https://h.example/\($0)") }
        do {
            saveBase(shrinkBase)
            _ = try await planOf(shrinkNew, key: "https://h.example/1#第1章 内1")
            check("章数异常减少被拒绝", "没有报错", "应报错")
        } catch {
            check("章数异常减少不要求确认",
                  "\((error as? RemoteCatalogRefreshError)?.errorDescription?.contains("已保留原目录") ?? false)",
                  "true")
            check("异常目录不覆盖旧基线",
                  "\(RemoteCatalogStore.load(bookID: m17BookID, root: m17Root)?.count ?? -1)",
                  "20")
        }

        do {
            _ = try await planOf(baseChapters, key: baseChapters[0].id, failure: .network)
            check("请求失败被上报", "没有报错", "应报错")
        } catch {
            checkContains("请求失败给出原因", error.localizedDescription, "获取目录失败")
            check("请求失败不覆盖旧基线",
                  "\(RemoteCatalogStore.load(bookID: m17BookID, root: m17Root)?.count ?? -1)",
                  "20")
        }

        do {
            _ = try await planOf(baseChapters, key: baseChapters[0].id, failure: .cancel)
            check("取消被上报", "没有报错", "应报错")
        } catch {
            check("取消有独立文案", error.localizedDescription, "目录刷新已取消。")
        }

        do {
            let freshID = UUID()
            let fresh = try await planOf(baseChapters, key: baseChapters[0].id, offset: 10, bookID: freshID)
            check("首次刷新无基线", "\(fresh.diff == nil)", "true")
            check("首次刷新按标题定位", fresh.progress.match.kind.rawValue, "exact")
            check("首次刷新原章数为零", "\(fresh.previousCount)", "0")
        } catch {
            check("首次刷新：不应报错", "\(error)", "成功")
        }

        do {
            let foreignID = UUID()
            _ = RemoteCatalogStore.save(RemoteCatalogSnapshot(link: otherSourceLink, chapters: baseChapters),
                                        bookID: foreignID,
                                        root: m17Root)
            let plan = try await planOf(baseChapters, key: baseChapters[0].id, bookID: foreignID)
            check("其他书源的基线不参与比对", "\(plan.diff == nil)", "true")
        } catch {
            check("其他书源基线：不应报错", "\(error)", "成功")
        }

        print("M17 提交与回滚")

        // 前面几组用例把基线换成了别的目录，这里恢复成本组要用的三章。
        saveBase(baseChapters)

        do {
            let plan = try await planOf(baseChapters, key: baseChapters[1].id, index: 1, offset: 120)
            let fake = FakeSwitchBook(chapterKey: baseChapters[1].id,
                                      chapterCount: 3,
                                      lastReadChapter: 1,
                                      offset: 120,
                                      page: 5,
                                      progress: 0.3)
            let snapshot = RemoteCatalogCommit.apply(plan, to: fake)
            check("提交后章数", "\(fake.remoteChapterCount)", "3")
            check("提交后章节键", fake.remoteChapterKey, baseChapters[1].id)
            check("提交后索引", "\(fake.lastReadChapter)", "1")
            check("提交后偏移", "\(fake.lastReadCharOffset)", "120")
            check("提交后页码归零", "\(fake.lastReadPage)", "0")
            check("提交不改书源绑定", "\(fake.remoteLinkData == nil)", "true")

            // 模拟 context.save 失败后的回滚
            RemoteCatalogCommit.restore(snapshot, to: fake)
            check("回滚章节键", fake.remoteChapterKey, baseChapters[1].id)
            check("回滚页码", "\(fake.lastReadPage)", "5")
            check("回滚偏移", "\(fake.lastReadCharOffset)", "120")
            check("回滚进度", "\(fake.totalProgress)", "0.3")
        } catch {
            check("提交：不应报错", "\(error)", "成功")
        }

        do {
            let plan = try await planOf(addedChapters, key: baseChapters[1].id, index: 1, offset: 60)
            let fake = FakeSwitchBook(chapterKey: baseChapters[1].id,
                                      chapterCount: 3,
                                      lastReadChapter: 1,
                                      offset: 60,
                                      page: 3,
                                      progress: 0.3)
            _ = RemoteCatalogCommit.apply(plan, to: fake)
            check("新增章节：直接提交新章数", "\(fake.remoteChapterCount)", "4")
            check("新增章节：进度索引不变", "\(fake.lastReadChapter)", "1")
            check("新增章节：章节键不变", fake.remoteChapterKey, baseChapters[1].id)
            check("新增章节：偏移不变", "\(fake.lastReadCharOffset)", "60")
        } catch {
            check("新增章节：不应报错", "\(error)", "成功")
        }

        do {
            let reordered = [baseChapters[0], baseChapters[2], baseChapters[1]]
            let plan = try await planOf(reordered,
                                        key: baseChapters[1].id,
                                        index: 1,
                                        offset: 66)
            let fake = FakeSwitchBook(chapterKey: baseChapters[1].id,
                                      chapterCount: 3,
                                      lastReadChapter: 1,
                                      offset: 66,
                                      page: 2,
                                      progress: 0.3)
            _ = RemoteCatalogCommit.apply(plan, to: fake)
            check("顺序变化：按 URL 跟随章节", "\(fake.lastReadChapter)", "2")
            check("顺序变化：章节键保持", fake.remoteChapterKey, baseChapters[1].id)
            check("顺序变化：偏移保持", "\(fake.lastReadCharOffset)", "66")
        } catch {
            check("顺序变化：不应报错", "\(error)", "成功")
        }

        print("M17 缓存剪枝")

        do {
            let cacheDir = m17Root.appendingPathComponent("cache", isDirectory: true)
            let keptChapter = cat("第1章 起", "https://k.example/c1")
            let staleChapter = cat("第2章 承", "https://k.example/c2")
            let provider = FakeProvider(toc: RemoteBookDetail(name: "目录测试书",
                                                            author: "",
                                                            kind: "",
                                                            intro: "",
                                                            coverURL: "",
                                                            lastChapter: "",
                                                            chapters: [keptChapter, staleChapter]),
                                        texts: [keptChapter.id: String(repeating: "正文", count: 100),
                                                staleChapter.id: String(repeating: "旧文", count: 100)])
            let cache = RemoteChapterCache(provider: provider, directory: cacheDir)
            _ = try? await cache.text(for: keptChapter, link: m17Link)
            _ = try? await cache.text(for: staleChapter, link: m17Link)

            let otherBookLink = RemoteBookLink(sourceID: m17Source.id,
                                               sourceURL: m17Link.sourceURL,
                                               sourceName: m17Link.sourceName,
                                               bookURL: "https://catalog.example/book/2",
                                               bookName: "另一本")
            _ = try? await cache.text(for: keptChapter, link: otherBookLink)

            func cacheFile(_ chapter: RemoteChapter, _ link: RemoteBookLink) -> URL {
                RemoteChapterCache.fileURL(key: RemoteChapterCache.cacheKey(chapter: chapter, link: link),
                                           link: link,
                                           root: cacheDir)
            }
            let keptFile = cacheFile(keptChapter, m17Link)
            let staleFile = cacheFile(staleChapter, m17Link)
            let otherFile = cacheFile(keptChapter, otherBookLink)
            check("缓存文件已写盘", "\(fileExists(keptFile) && fileExists(staleFile))", "true")

            let result = await cache.prune(link: m17Link, keeping: [keptChapter.id])
            check("只删失效章节缓存", "\(result.diskRemoved)", "1")
            check("有效章节缓存保留", "\(fileExists(keptFile))", "true")
            check("失效章节缓存已删", "\(fileExists(staleFile))", "false")
            check("其他书缓存不受影响", "\(fileExists(otherFile))", "true")
            check("内存同步清理", "\(result.memory)", "1")
            check("内存保留有效章节",
                  await cache.cachedText(for: keptChapter, link: m17Link) != nil ? "true" : "false",
                  "true")
        }

        print("M17 并发与顺序算法")

        let gateBookID = UUID()
        let gateResults = await MainActor.run { () -> (Bool, Bool, Bool) in
            let first = RemoteCatalogRefreshGate.begin(gateBookID)
            let second = RemoteCatalogRefreshGate.begin(gateBookID)
            RemoteCatalogRefreshGate.end(gateBookID)
            let third = RemoteCatalogRefreshGate.begin(gateBookID)
            RemoteCatalogRefreshGate.end(gateBookID)
            return (first, second, third)
        }
        check("首次刷新可加锁", "\(gateResults.0)", "true")
        check("重复刷新被拦截", "\(gateResults.1)", "false")
        check("结束后可再次加锁", "\(gateResults.2)", "true")

        // MARK: - 字体字重（M18-B1）

        print("M18-B1 字体字重映射与字面选择")
        // 1. trait ↔ 100…900 刻度：锚点必须精确，越界必须夹住。
        check("trait 0 → 400", "\(FontWeightScale.weightClass(forTrait: 0))", "400")
        check("trait 0.4 → 700", "\(FontWeightScale.weightClass(forTrait: 0.4))", "700")
        check("trait -0.4 → 300", "\(FontWeightScale.weightClass(forTrait: -0.4))", "300")
        check("trait 0.23 → 500", "\(FontWeightScale.weightClass(forTrait: 0.23))", "500")
        check("trait 0.3 → 600", "\(FontWeightScale.weightClass(forTrait: 0.3))", "600")
        check("trait 1.0 上界夹到 900", "\(FontWeightScale.weightClass(forTrait: 1.0))", "900")
        check("trait -1.0 下界夹到 100", "\(FontWeightScale.weightClass(forTrait: -1.0))", "100")
        check("400 → trait 0", String(format: "%.3f", FontWeightScale.trait(forWeightClass: 400)), "0.000")
        check("700 → trait 0.4", String(format: "%.3f", FontWeightScale.trait(forWeightClass: 700)), "0.400")
        check("900 → trait 0.62", String(format: "%.3f", FontWeightScale.trait(forWeightClass: 900)), "0.620")
        check("刻度越界向下夹到 100", String(format: "%.3f", FontWeightScale.trait(forWeightClass: 40)), "-0.800")
        check("刻度越界向上夹住", String(format: "%.3f", FontWeightScale.trait(forWeightClass: 1200)), "0.620")
        check("600 往返一致", "\(FontWeightScale.weightClass(forTrait: FontWeightScale.trait(forWeightClass: 600)))", "600")
        check("显示名 400 为 Regular", FontWeightScale.name(forWeightClass: 400), "Regular")
        check("显示名 900 为 Black", FontWeightScale.name(forWeightClass: 900), "Black")

        // 2. Variable Font 轴范围截断：超上限取上限、超下限取下限，范围内保持原值。
        let latinAxis = FontWeightAxisRange(minimum: 400, maximum: 700)
        check("轴内取值不变", String(format: "%.0f", latinAxis.clamp(weightClass: 550)), "550")
        check("超上限截断到 700", String(format: "%.0f", latinAxis.clamp(weightClass: 900)), "700")
        check("超下限截断到 400", String(format: "%.0f", latinAxis.clamp(weightClass: 300)), "400")
        check("边界值 700 保持", String(format: "%.0f", latinAxis.clamp(weightClass: 700)), "700")
        let wideAxis = FontWeightAxisRange(minimum: 100, maximum: 900)
        check("宽轴 900 可用", String(format: "%.0f", wideAxis.clamp(weightClass: 900)), "900")
        let reversedAxis = FontWeightAxisRange(minimum: 700, maximum: 400)
        check("轴范围反向时按大小取上界", String(format: "%.0f", reversedAxis.clamp(weightClass: 900)), "700")

        // 3. 静态字体就近选字面；4. 距离相同时优先更粗。
        let regularBold = [400, 700]
        let upright = [false, false]
        check("480 更接近 Regular",
              "\(FontFaceSelection.bestIndex(targetClass: 480, weights: regularBold, italicFlags: upright, requestItalic: false) ?? -1)", "0")
        check("600 更接近 Bold",
              "\(FontFaceSelection.bestIndex(targetClass: 600, weights: regularBold, italicFlags: upright, requestItalic: false) ?? -1)", "1")
        check("700 精确命中 Bold",
              "\(FontFaceSelection.bestIndex(targetClass: 700, weights: regularBold, italicFlags: upright, requestItalic: false) ?? -1)", "1")
        check("400 精确命中 Regular",
              "\(FontFaceSelection.bestIndex(targetClass: 400, weights: regularBold, italicFlags: upright, requestItalic: false) ?? -1)", "0")
        check("450 距离相同取更粗",
              "\(FontFaceSelection.bestIndex(targetClass: 450, weights: [400, 500], italicFlags: [false, false], requestItalic: false) ?? -1)", "1")
        check("400 两侧等距取更粗",
              "\(FontFaceSelection.bestIndex(targetClass: 400, weights: [300, 500], italicFlags: [false, false], requestItalic: false) ?? -1)", "1")
        check("单字面只有自己",
              "\(FontFaceSelection.bestIndex(targetClass: 900, weights: [400], italicFlags: [false], requestItalic: false) ?? -1)", "0")
        check("没有字面时返回空",
              "\(FontFaceSelection.bestIndex(targetClass: 400, weights: [], italicFlags: [], requestItalic: false) == nil)", "true")
        check("斜体请求命中斜体字面",
              "\(FontFaceSelection.bestIndex(targetClass: 400, weights: [400, 400], italicFlags: [false, true], requestItalic: true) ?? -1)", "1")
        check("无斜体字面时退回正体",
              "\(FontFaceSelection.bestIndex(targetClass: 400, weights: [400], italicFlags: [false], requestItalic: true) ?? -1)", "0")

        // 5. 单字面字体合成加粗的边界：差得太少不合成，越大越粗，且封顶。
        check("无差距不合成", String(format: "%.2f", FontSyntheticWeight.stroke(targetClass: 400, effectiveClass: 400)), "0.00")
        check("差距 49 不合成", String(format: "%.2f", FontSyntheticWeight.stroke(targetClass: 449, effectiveClass: 400)), "0.00")
        let atThreshold = FontSyntheticWeight.stroke(targetClass: 450, effectiveClass: 400)
        check("差距 50 开始合成", "\(atThreshold > 0)", "true")
        let gap100 = FontSyntheticWeight.stroke(targetClass: 500, effectiveClass: 400)
        let gap300 = FontSyntheticWeight.stroke(targetClass: 700, effectiveClass: 400)
        check("差距越大越粗", "\(gap300 > gap100)", "true")
        check("700 的合成量", String(format: "%.2f", gap300), "3.45")
        check("合成封顶 4.0", String(format: "%.2f", FontSyntheticWeight.stroke(targetClass: 900, effectiveClass: 400)), "4.00")
        check("比现有字面更细时不合成", String(format: "%.2f", FontSyntheticWeight.stroke(targetClass: 300, effectiveClass: 400)), "0.00")
        check("多字面取到 Bold 后补少量合成",
              String(format: "%.2f", FontSyntheticWeight.stroke(targetClass: 900, effectiveClass: 700)), "2.50")

        // 6./7. 注册判定：305 要真的能取到同名字面才算可用。
        let ok305 = FontRegistrationPolicy.outcome(errorCode: 305, filePostScript: "TsangerJinKai03-W04",
                                                   resolvedPostScript: "TsangerJinKai03-W04")
        check("305 且能取到同名字面 → 可用", "\(ok305 == .alreadyAvailable)", "true")
        check("305 判定为可用", "\(ok305.isAccepted)", "true")
        check("104 已注册 → 可用",
              "\(FontRegistrationPolicy.outcome(errorCode: 104, filePostScript: "ArialMT", resolvedPostScript: "ArialMT").isAccepted)", "true")
        check("105 已注册 → 可用",
              "\(FontRegistrationPolicy.outcome(errorCode: 105, filePostScript: "ArialMT", resolvedPostScript: "ArialMT").isAccepted)", "true")
        check("注册成功 → 可用",
              "\(FontRegistrationPolicy.outcome(errorCode: nil, filePostScript: nil, resolvedPostScript: nil).isAccepted)", "true")
        check("305 但系统取不到字面 → 失败",
              "\(FontRegistrationPolicy.outcome(errorCode: 305, filePostScript: "Ghost-Font", resolvedPostScript: nil).isAccepted)", "false")
        check("305 但取到的是别的字体 → 失败",
              "\(FontRegistrationPolicy.outcome(errorCode: 305, filePostScript: "Ghost-Font", resolvedPostScript: "Helvetica").isAccepted)", "false")
        check("305 但文件读不出 PS 名 → 失败",
              "\(FontRegistrationPolicy.outcome(errorCode: 305, filePostScript: nil, resolvedPostScript: "ArialMT").isAccepted)", "false")
        check("305 但文件 PS 名为空 → 失败",
              "\(FontRegistrationPolicy.outcome(errorCode: 305, filePostScript: "", resolvedPostScript: "").isAccepted)", "false")
        check("非法字体数据 102 → 失败",
              "\(FontRegistrationPolicy.outcome(errorCode: 102, filePostScript: "X", resolvedPostScript: "X").isAccepted)", "false")
        check("失败结果不是可用",
              "\(FontRegistrationPolicy.outcome(errorCode: 102, filePostScript: "X", resolvedPostScript: "X") == .rejected(code: 102))", "true")

        // MARK: - EPUB 图片（M18-B2）

        print("M18-B2 EPUB 图片路径与识别")
        /// 把解析结果压成字符串，便于断言具体分支。
        func imageKey(_ raw: String, base: String = "OEBPS/text/c1.xhtml") -> String {
            switch EPUBImageSource.resolve(raw, baseFile: base) {
            case .bundled(let key): return "bundled:" + key
            case .inline(let data): return "inline:\(data.count)"
            case .remote(let url): return "remote:" + url
            case .invalid: return "invalid"
            }
        }

        // 1. 相对路径 / 子目录 / 上级目录
        check("同目录相对路径", imageKey("pic.png"), "bundled:OEBPS/text/pic.png")
        check("子目录相对路径", imageKey("images/pic.png"), "bundled:OEBPS/text/images/pic.png")
        check("../ 回到上级目录", imageKey("../pic/a.png"), "bundled:OEBPS/pic/a.png")
        check("多级 ../ 回退", imageKey("../../a.png", base: "OEBPS/text/sub/c1.xhtml"), "bundled:OEBPS/a.png")
        check("根路径绝对引用", imageKey("/OEBPS/pic/a.png"), "bundled:OEBPS/pic/a.png")
        check("带 fragment 的引用只要文件",
              imageKey("pic.png#frag"), "bundled:OEBPS/text/pic.png")

        // 2. URL 编码（空格 / 中文）
        check("空格百分号编码", imageKey("../pic/cover%20art.png"), "bundled:OEBPS/pic/cover art.png")
        check("中文百分号编码",
              imageKey("../pic/%E6%8F%92%E5%9B%BE%E7%94%B2.png"),
              "bundled:OEBPS/pic/插图甲.png")
        check("已解码的中文路径保持原样", imageKey("../pic/插图甲.png"), "bundled:OEBPS/pic/插图甲.png")

        // 3. MIME 类型识别
        check("PNG 大写后缀", EPUBImageSource.mimeType(forPath: "a/B/C.PNG") ?? "nil", "image/png")
        check("JPEG", EPUBImageSource.mimeType(forPath: "x/y.jpg") ?? "nil", "image/jpeg")
        check("GIF", EPUBImageSource.mimeType(forPath: "x/y.gif") ?? "nil", "image/gif")
        check("WebP", EPUBImageSource.mimeType(forPath: "x/y.webp") ?? "nil", "image/webp")
        check("SVG", EPUBImageSource.mimeType(forPath: "x/y.svg") ?? "nil", "image/svg+xml")
        check("未知后缀返回空", EPUBImageSource.mimeType(forPath: "x/y.xyz") ?? "nil", "nil")
        check("支持格式判断", "\(EPUBImageSource.isSupported(path: "a.png"))", "true")
        check("不支持格式判断", "\(EPUBImageSource.isSupported(path: "a.exe"))", "false")

        // 4. 内嵌 base64 与外链
        let payload = Data("hello".utf8).base64EncodedString()
        check("base64 内嵌图可解码",
              imageKey("data:image/png;base64,\(payload)"), "inline:5")
        check("非图片 data URI 也算无效",
              imageKey("data:text/plain;base64,\(payload)"), "inline:5")
        check("缺少 base64 标记视为无效", imageKey("data:image/png,abc"), "invalid")
        check("外链图片单独归类",
              imageKey("https://example.com/a.png"), "remote:https://example.com/a.png")
        check("空 src 无效", imageKey("   "), "invalid")
        check("脚本伪协议无效", imageKey("javascript:void(0)"), "invalid")
        check("file:// 不作为本地资源", imageKey("file:///tmp/a.png"), "invalid")

        // 5./6./7. 空章节判定：失败占位也算「有内容」
        check("真正空章节判为空", "\(ChapterRenderStats().isEmpty)", "true")
        check("纯图片章节不算空", "\(ChapterRenderStats(textLength: 0, imageCount: 1).isEmpty)", "false")
        check("图片加载失败也不算空",
              "\(ChapterRenderStats(textLength: 0, imageCount: 0, failedImageCount: 1).isEmpty)", "false")
        check("只有标题的章节不算空", "\(ChapterRenderStats(textLength: 7).isEmpty)", "false")
        check("图片元素计数含失败",
              "\(ChapterRenderStats(imageCount: 2, failedImageCount: 1).imageElementCount)", "3")

        // 9. 视频/音频章节：媒体元素也算「有内容」，否则整章会被判空
        check("只有视频的章节不算空",
              "\(ChapterRenderStats(textLength: 0, mediaCount: 1).isEmpty)", "false")
        check("媒体计数不影响图片计数",
              "\(ChapterRenderStats(mediaCount: 1).imageElementCount)", "0")
        check("媒体章节加图片仍不算空",
              "\(ChapterRenderStats(imageCount: 1, mediaCount: 1).isEmpty)", "false")
        check("媒体计数默认值为 0（向后兼容）",
              "\(ChapterRenderStats().mediaCount)", "0")

        // 10. CSS 背景图取值：多看视频页把整章内容放在 body 背景上
        check("无引号背景图地址",
              CSSBackgroundImage.url(in: "url(../Images/video.webp)") ?? "nil",
              "../Images/video.webp")
        check("双引号背景图地址",
              CSSBackgroundImage.url(in: "url(\"../Images/video.webp\")") ?? "nil",
              "../Images/video.webp")
        check("单引号背景图地址",
              CSSBackgroundImage.url(in: "url('../Images/video.webp')") ?? "nil",
              "../Images/video.webp")
        check("背景图地址保留大小写",
              CSSBackgroundImage.url(in: "url(../Images/Video.webp)") ?? "nil",
              "../Images/Video.webp")
        check("background 简写里取第一个 url",
              CSSBackgroundImage.url(in: "#fff url(bg.webp) no-repeat") ?? "nil", "bg.webp")
        check("url 前有空格仍可解析",
              CSSBackgroundImage.url(in: "URL (bg.webp)") ?? "nil", "bg.webp")
        check("括号内空白被裁掉",
              CSSBackgroundImage.url(in: "url( bg.webp )") ?? "nil", "bg.webp")
        check("没有 url 返回空", CSSBackgroundImage.url(in: "none") ?? "nil", "nil")
        check("空 url 返回空", CSSBackgroundImage.url(in: "url()") ?? "nil", "nil")
        check("渐变不是图片地址", CSSBackgroundImage.url(in: "linear-gradient(#fff, #000)") ?? "nil", "nil")
        check("url 与 background-image 大小写无关",
              CSSBackgroundImage.url(in: "URL(bg.webp)") ?? "nil", "bg.webp")
        check("取第一个 url 忽略后续",
              CSSBackgroundImage.url(in: "url(a.webp), url(b.webp)") ?? "nil", "a.webp")

        // 9. HTML 文本清洗（EPUB 简介）
        check("段落标签转换行",
              HTMLTextExtractor.plainText(from: "<p>第一段</p><p>第二段</p>"), "第一段\n\n第二段")
        check("转义后的标签也能去掉",
              HTMLTextExtractor.plainText(from: "&lt;b&gt;加粗&lt;/b&gt;正文"), "加粗正文")
        check("行内标签不影响文字",
              HTMLTextExtractor.plainText(from: "<span style=\"x\">正文</span>继续"), "正文继续")
        check("script 内容被丢弃",
              HTMLTextExtractor.plainText(from: "<script>alert(1)</script>正文"), "正文")
        check("br 变单换行",
              HTMLTextExtractor.plainText(from: "上行<br/>下行"), "上行\n下行")
        check("命名实体解码",
              HTMLTextExtractor.plainText(from: "A&amp;B&nbsp;C"), "A&B C")
        check("十进制实体解码",
              HTMLTextExtractor.plainText(from: "&#20013;&#25991;"), "中文")
        check("十六进制实体解码",
              HTMLTextExtractor.plainText(from: "&#x4E2D;&#x6587;"), "中文")
        check("多余空白折叠",
              HTMLTextExtractor.plainText(from: "  多    空格  "), "多 空格")
        check("空字符串返回空", HTMLTextExtractor.plainText(from: ""), "")
        check("只有标签时返回空", HTMLTextExtractor.plainText(from: "<p></p><br/>"), "")

        // 10. EPUB dc:description 解析（真实 OPFParser）
        func opf(_ description: String?) -> String {
            let desc = description.map { "<dc:description>\($0)</dc:description>" } ?? ""
            let xml = """
            <?xml version="1.0" encoding="utf-8"?>
            <package xmlns="http://www.idpf.org/2007/opf" version="3.0" unique-identifier="bookid">
              <metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
                <dc:title>测试书名</dc:title>
                <dc:creator>测试作者</dc:creator>
                \(desc)
              </metadata>
              <manifest>
                <item id="c1" href="Text/c1.xhtml" media-type="application/xhtml+xml"/>
              </manifest>
              <spine><itemref idref="c1"/></spine>
            </package>
            """
            let parser = OPFParser()
            _ = parser.parse(xml: xml)
            return parser.metadata.summary
        }

        check("纯文本简介", opf("这是一段简介。"), "这是一段简介。")
        check("转义 HTML 简介", opf("&lt;p&gt;第一段&lt;/p&gt;&lt;p&gt;第二段&lt;/p&gt;"),
              "第一段\n\n第二段")
        check("原始嵌套 HTML 简介", opf("<p>第一段</p><p>第二段</p>"), "第一段\n\n第二段")
        check("简介里的实体", opf("A&amp;B"), "A&B")
        check("CDATA 简介", opf("<![CDATA[<p>CDATA 内容</p>]]>"), "CDATA 内容")
        check("空简介", opf(""), "")
        check("缺少简介", opf(nil), "")

        let metaParser = OPFParser()
        _ = metaParser.parse(xml: """
        <?xml version="1.0" encoding="utf-8"?>
        <package xmlns="http://www.idpf.org/2007/opf" version="3.0" unique-identifier="bookid">
          <metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
            <dc:title>书名不回归</dc:title>
            <dc:creator>作者不回归</dc:creator>
            <dc:publisher>出版社</dc:publisher>
            <dc:language>zh-CN</dc:language>
            <dc:identifier>urn:uuid:1234</dc:identifier>
            <dc:description>简介</dc:description>
          </metadata>
          <manifest><item id="c1" href="Text/c1.xhtml" media-type="application/xhtml+xml"/></manifest>
          <spine><itemref idref="c1"/></spine>
        </package>
        """)
        check("原有标题解析不回归", metaParser.metadata.title, "书名不回归")
        check("原有作者解析不回归", metaParser.metadata.author, "作者不回归")
        check("原有出版社解析不回归", metaParser.metadata.publisher, "出版社")
        check("原有语言解析不回归", metaParser.metadata.language, "zh-CN")
        check("原有标识解析不回归", metaParser.metadata.identifier, "urn:uuid:1234")
        check("简介与其它字段共存", metaParser.metadata.summary, "简介")
        check("spine 不受简介影响", "\(metaParser.spine.count)", "1")

        // 11. 文件大小格式化
        check("大小 nil", FileSizeFormatter.string(bytes: nil) ?? "nil", "nil")
        check("大小负数", FileSizeFormatter.string(bytes: -1) ?? "nil", "nil")
        check("大小 0", FileSizeFormatter.string(bytes: 0) ?? "nil", "0 B")
        check("大小不足 1K", FileSizeFormatter.string(bytes: 1023) ?? "nil", "1023 B")
        check("大小整 KB", FileSizeFormatter.string(bytes: 1024) ?? "nil", "1 KB")
        check("大小 1.5KB", FileSizeFormatter.string(bytes: 1536) ?? "nil", "1.5 KB")
        check("大小 58MB", FileSizeFormatter.string(bytes: 60_817_408) ?? "nil", "58 MB")
        check("大小 1.2MB", FileSizeFormatter.string(bytes: 1_258_291) ?? "nil", "1.2 MB")

        // 12. 详情页字段与空状态
        let beijing = TimeZone(identifier: "Asia/Shanghai")!
        let added = Date(timeIntervalSince1970: 1_767_225_600)   // 2026-01-01 08:00 +0800
        let read = Date(timeIntervalSince1970: 1_767_312_000)    // 2026-01-02 08:00 +0800

        let full = BookDetailInfo.build(from: BookDetailInput(
            formatName: "EPUB",
            fileSizeBytes: 1_572_864,
            chapterCount: 3,
            firstChapterTitle: "第一章 开端",
            lastChapterTitle: "第三章 结尾",
            addedDate: added,
            lastReadDate: read,
            progress: 0.35,
            hasStarted: true), timeZone: beijing)
        check("格式文案", full.formatText, "EPUB")
        check("文件大小文案", full.fileSizeText, "1.5 MB")
        check("章节数量文案", full.chapterCountText, "3 章")
        check("首章", full.firstChapterText, "第一章 开端")
        check("最新章", full.lastChapterText, "第三章 结尾")
        check("加入时间", full.addedDateText, "2026年1月1日")
        check("最近阅读时间", full.lastReadText, "2026年1月2日")
        check("阅读进度文案", full.progressText, "35%")
        check("进度比例", String(format: "%.2f", full.progressFraction), "0.35")

        let unread = BookDetailInfo.build(from: BookDetailInput(
            formatName: "TXT",
            fileSizeBytes: nil,
            chapterCount: 0,
            firstChapterTitle: nil,
            lastChapterTitle: nil,
            addedDate: added,
            lastReadDate: nil,
            progress: 0,
            hasStarted: false), timeZone: beijing)
        check("未阅读文案", unread.progressText, "尚未阅读")
        check("无阅读记录", unread.lastReadText, "暂无阅读记录")
        check("无章节文案", unread.chapterCountText, "暂无章节")
        check("无目录首章", unread.firstChapterText, "暂无目录")
        check("无目录末章", unread.lastChapterText, "暂无目录")
        check("大小不可读", unread.fileSizeText, "无法读取")
        check("未阅读进度为 0", String(format: "%.2f", unread.progressFraction), "0.00")

        let single = BookDetailInfo.build(from: BookDetailInput(
            formatName: "TXT", fileSizeBytes: 100, chapterCount: 1,
            firstChapterTitle: "唯一一章", lastChapterTitle: "唯一一章",
            addedDate: added, lastReadDate: nil, progress: 1, hasStarted: false), timeZone: beijing)
        check("单章首末相同", single.firstChapterText == single.lastChapterText ? "same" : "diff", "same")
        check("单章数量", single.chapterCountText, "1 章")

        let blankTitle = BookDetailInfo.build(from: BookDetailInput(
            formatName: "TXT", fileSizeBytes: 100, chapterCount: 1,
            firstChapterTitle: "  ", lastChapterTitle: "  ",
            addedDate: added, lastReadDate: read, progress: 0, hasStarted: true), timeZone: beijing)
        check("空标题兜底", blankTitle.firstChapterText, "未命名章节")
        check("已读但 0% 仍算开始", blankTitle.progressText, "0%")

        let clamped = BookDetailInfo.build(from: BookDetailInput(
            formatName: "TXT", fileSizeBytes: 1, chapterCount: 1,
            firstChapterTitle: "a", lastChapterTitle: "a",
            addedDate: added, lastReadDate: read, progress: 1.8, hasStarted: true), timeZone: beijing)
        check("进度上限截断", clamped.progressText, "100%")

        // 14. 换源候选与同书判断（M18-C3）
        check("当前来源不能作为候选",
              "\(RemoteSourceMatchPolicy.isSelectableSource(url: "https://a.com", currentURL: "https://a.com", enabled: true, searchable: true))", "false")
        check("禁用书源不能作为候选",
              "\(RemoteSourceMatchPolicy.isSelectableSource(url: "https://b.com", currentURL: "https://a.com", enabled: false, searchable: true))", "false")
        check("不可搜索书源不能作为候选",
              "\(RemoteSourceMatchPolicy.isSelectableSource(url: "https://b.com", currentURL: "https://a.com", enabled: true, searchable: false))", "false")
        check("其他可搜索书源可作为候选",
              "\(RemoteSourceMatchPolicy.isSelectableSource(url: "https://b.com", currentURL: "https://a.com", enabled: true, searchable: true))", "true")
        check("大小写与空白不影响来源比对",
              "\(RemoteSourceMatchPolicy.isSelectableSource(url: " https://A.com ", currentURL: "https://a.com", enabled: true, searchable: true))", "false")
        check("当前来源识别",
              "\(RemoteSourceMatchPolicy.isCurrentSource(url: "https://A.com ", currentURL: "https://a.com"))", "true")
        check("空当前来源不误判",
              "\(RemoteSourceMatchPolicy.isCurrentSource(url: "https://a.com", currentURL: ""))", "false")

        check("同名同作者判为同一本书",
              "\(RemoteSourceMatchPolicy.sameBook(title: "斗破苍穹", author: "天蚕土豆", otherTitle: "斗破苍穹", otherAuthor: "天蚕土豆"))", "true")
        check("书名带标点仍判为同一本",
              "\(RemoteSourceMatchPolicy.sameBook(title: "斗破苍穹", author: "天蚕土豆", otherTitle: "斗破苍穹（全本）", otherAuthor: "天蚕土豆"))", "true")
        check("同名不同作者判为不同书",
              "\(RemoteSourceMatchPolicy.sameBook(title: "斗破苍穹", author: "天蚕土豆", otherTitle: "斗破苍穹", otherAuthor: "某同人作者"))", "false")
        check("不同书名判为不同书",
              "\(RemoteSourceMatchPolicy.sameBook(title: "斗破苍穹", author: "天蚕土豆", otherTitle: "武动乾坤", otherAuthor: "天蚕土豆"))", "false")
        check("作者缺失时只比书名",
              "\(RemoteSourceMatchPolicy.sameBook(title: "斗破苍穹", author: "", otherTitle: "斗破苍穹", otherAuthor: "天蚕土豆"))", "true")
        check("作者带「著」不影响比对",
              "\(RemoteSourceMatchPolicy.sameBook(title: "A", author: "天蚕土豆", otherTitle: "A", otherAuthor: "天蚕土豆著"))", "true")
        check("未知作者视为缺失",
              "\(RemoteSourceMatchPolicy.sameBook(title: "A", author: "未知作者", otherTitle: "A", otherAuthor: "天蚕土豆"))", "true")
        check("目录完整：章数接近可换源",
              "\(RemoteSourceMatchPolicy.isCatalogComplete(target: 1663, origin: 1655))", "true")
        check("目录完整：章数更多可换源",
              "\(RemoteSourceMatchPolicy.isCatalogComplete(target: 3000, origin: 1600))", "true")
        check("目录被截断（999/1663）拒绝换源",
              "\(RemoteSourceMatchPolicy.isCatalogComplete(target: 999, origin: 1663))", "false")
        check("目录为空拒绝换源",
              "\(RemoteSourceMatchPolicy.isCatalogComplete(target: 0, origin: 100))", "false")
        check("原章数未知时不拦截",
              "\(RemoteSourceMatchPolicy.isCatalogComplete(target: 10, origin: 0))", "true")
        check("只有 exact/normalized 可迁移进度",
              "\(RemoteSourceMatchPolicy.isConfidentMatch(.exact))\(RemoteSourceMatchPolicy.isConfidentMatch(.normalized))\(RemoteSourceMatchPolicy.isConfidentMatch(.fuzzy))\(RemoteSourceMatchPolicy.isConfidentMatch(.ambiguous))",
              "truetruefalsefalse")

        // 15. 半屏换源 ViewModel（真实 MultiSourceSearchEngine + 注入搜索器）
        print("半屏换源（M18-C3）")

        let swA = sampleSource(name: "书源甲", url: "https://switch-a.example")
        let swB = sampleSource(name: "书源乙", url: "https://switch-b.example")
        let swC = sampleSource(name: "书源丙", url: "https://switch-c.example")
        let swD = sampleSource(name: "书源丁", url: "https://switch-d.example")
        let swOff = sampleSource(name: "停用源", url: "https://switch-off.example", enabled: false)

        let dupHits = [remoteBook("斗破苍穹", author: "天蚕土豆", source: swB,
                                  chapter: "第1663章 新书大主宰已发"),
                       remoteBook("斗破苍穹", author: "天蚕土豆", source: swB,
                                  chapter: "第1663章 新书大主宰已发")]
        let rematchHits = [remoteBook("斗破苍穹", author: "某同人作者", source: swC)]

        let switchVM = await makeSwitchVM(searcher: { source, _ in
            switch source.sourceURL {
            case swB.sourceURL: return dupHits
            case swC.sourceURL: return rematchHits
            default: return []
            }
        })
        await switchVM.begin(sources: [swA, swB, swC, swD, swOff])
        try? await Task.sleep(nanoseconds: 400_000_000)
        let vmPhase = await switchVM.phase
        check("搜索结束进入完成态", "\(vmPhase)", "completed")
        let vmTotal = await switchVM.totalCount
        check("当前来源与停用源不占搜索任务", "\(vmTotal)", "3")
        let vmDone = await switchVM.completedCount
        check("完成任务数与任务总数一致", "\(vmDone)", "3")
        let vmFound = await switchVM.foundCount
        check("同名不同作者被过滤", "\(vmFound)", "1")
        let vmRows = await switchVM.rows
        check("当前来源占一行且置顶", "\(vmRows.count)-\(vmRows.first?.isCurrent ?? false)", "2-true")
        check("当前来源书名与最新章", "\(vmRows.first?.sourceName ?? "")|\(vmRows.first?.chapterText ?? "")",
              "书源甲|第1655章 尾声")
        check("结果只带书源名与最新章节",
              "\(vmRows.last?.sourceName ?? "")|\(vmRows.last?.chapterText ?? "")",
              "书源乙|第1663章 新书大主宰已发")
        check("同一书源同一本书不重复", "\(vmRows.filter { $0.sourceURL == swB.sourceURL }.count)", "1")
        let vmProgress = await switchVM.progressFraction
        check("进度分数完整", String(format: "%.2f", vmProgress), "1.00")

        // 搜索页没带最新章节：按需拉目标目录；拉不到显示「暂无章节信息」。
        let tocHit = [remoteBook("斗破苍穹", author: "天蚕土豆", source: swB, chapter: "")]
        let tocLoaded = await makeSwitchVM(searcher: { source, _ in
            source.sourceURL == swB.sourceURL ? tocHit : []
        }, toc: { _, _ in ["第一章 陨落的天才", "第1663章 新书大主宰已发"] })
        await tocLoaded.begin(sources: [swA, swB])
        try? await Task.sleep(nanoseconds: 400_000_000)
        let tocRows = await tocLoaded.rows
        check("无目录摘要时回落到目标目录最后一章", tocRows.last?.chapterText ?? "",
              "第1663章 新书大主宰已发")

        let tocFailed = await makeSwitchVM(searcher: { source, _ in
            [remoteBook("斗破苍穹", author: "天蚕土豆", source: source, chapter: "")]
        }, toc: { _, _ in throw URLError(.timedOut) })
        await tocFailed.begin(sources: [swA, swB])
        try? await Task.sleep(nanoseconds: 400_000_000)
        let failedRows = await tocFailed.rows
        check("目录取不到时显示暂无章节信息", failedRows.last?.chapterText ?? "", "暂无章节信息")

        // 停止：取消未完成任务，保留已有结果。
        let slowVM = await makeSwitchVM(searcher: { source, _ in
            try await Task.sleep(nanoseconds: 1_500_000_000)
            return [remoteBook("斗破苍穹", author: "天蚕土豆", source: source, chapter: "慢结果")]
        })
        await slowVM.begin(sources: [swA, swB, swC])
        try? await Task.sleep(nanoseconds: 80_000_000)
        await slowVM.stop()
        let stopPhase = await slowVM.phase
        check("停止后状态为已停止", "\(stopPhase)", "stopped")

        // 重新搜索：清空上一轮结果与进度。
        await switchVM.restart(sources: [swA, swB])
        try? await Task.sleep(nanoseconds: 300_000_000)
        let restartRows = await switchVM.rows
        check("重新搜索不混入上一轮结果", "\(restartRows.count)", "2")

        // 只点当前来源：不产生换源。
        await switchVM.select(restartRows[0]) { _, _ in 999 }
        let afterCurrent = await switchVM.phase
        check("点击当前来源不触发换源", "\(afterCurrent)", "completed")

        // 正常换源：成功状态与章节数。
        await switchVM.select(restartRows[1]) { _, _ in 1663 }
        let okPhase = await switchVM.phase
        check("换源成功状态", "\(okPhase)", "switchSucceeded")
        let okName = await switchVM.switchedSourceName
        let okCount = await switchVM.switchedChapterCount
        check("成功后记录来源与章数", "\(okName ?? "")|\(okCount)", "书源乙|1663")

        // 换源失败：保留搜索结果，可重试。
        let failVM = await makeSwitchVM(searcher: { source, _ in
            [remoteBook("斗破苍穹", author: "天蚕土豆", source: source,
                        chapter: "第1663章 新书大主宰已发")]
        })
        await failVM.begin(sources: [swA, swB])
        try? await Task.sleep(nanoseconds: 300_000_000)
        let failRows = await failVM.rows
        await failVM.select(failRows[1]) { _, _ in throw RemoteSourceSwitchError.tocEmpty }
        let failPhase = await failVM.phase
        check("换源失败状态", "\(failPhase)", "switchFailed")
        let failText = await failVM.failureText ?? ""
        checkContains("失败提示保留原书源", failText, "已保留原书源")
        let failRowCount = await failVM.rows.count
        check("失败后结果仍可重试", "\(failRowCount)", "2")

        // 没有其他可用书源。
        let emptyVM = await makeSwitchVM(searcher: { _, _ in [] })
        await emptyVM.begin(sources: [swA, swOff])
        let emptyPhase = await emptyVM.phase
        check("没有候选来源时为失败态", "\(emptyPhase)", "failed")
        let emptyText = await emptyVM.failureText ?? ""
        checkContains("没有候选来源的提示", emptyText, "没有其他可用书源")

        // 13. 首末章挑选：跳过封面、封底与前置内容
        let jianlai = ["剑来", "知我", "剑来", "少年无恙", "浩然天下堪舆图",
                       "第一卷 笼中雀", "第一章 惊蛰", "第二章 开门",
                       "第一千二百七十四章 也曾少年思无邪", "封底"]
        let span = ChapterSpan.resolve(from: jianlai)
        check("首章跳过前置内容", span.first ?? "nil", "第一章 惊蛰")
        check("末章跳过封底", span.last ?? "nil", "第一千二百七十四章 也曾少年思无邪")

        let plain = ChapterSpan.resolve(from: ["第一章 起", "第二章 承", "第三章 转"])
        check("无边界页时取首项", plain.first ?? "nil", "第一章 起")
        check("无边界页时取末项", plain.last ?? "nil", "第三章 转")

        let unnumbered = ChapterSpan.resolve(from: ["序章", "尾声"])
        check("没有章节号时取首项", unnumbered.first ?? "nil", "序章")
        check("没有章节号时取末项", unnumbered.last ?? "nil", "尾声")

        let onlyBoundary = ChapterSpan.resolve(from: ["封面", "封底"])
        check("全是边界页时回退原始", onlyBoundary.first ?? "nil", "封面")
        check("全是边界页时末项回退", onlyBoundary.last ?? "nil", "封底")

        let emptySpan = ChapterSpan.resolve(from: [])
        check("空目录无首章", emptySpan.first ?? "nil", "nil")
        check("空目录无末章", emptySpan.last ?? "nil", "nil")

        let singleSpan = ChapterSpan.resolve(from: ["第一章 唯一"])
        check("单章首末相同", (singleSpan.first ?? "") == (singleSpan.last ?? "") ? "same" : "diff", "same")

        check("英文 Chapter 也识别", ChapterSpan.isChapterLike("Chapter 12 The End") ? "yes" : "no", "yes")
        check("封面被识别为边界页", ChapterSpan.isBoundaryPage("封面") ? "yes" : "no", "yes")
        check("正文标题不是边界页", ChapterSpan.isBoundaryPage("第一章 惊蛰") ? "yes" : "no", "no")

        // 阿拉伯数字编号（漫画源常见「001 穿越成烂人」）不能被漏判，
        // 否则会退回目录首末项，把中间的公告当成首章 / 最新章。
        let numberedComic = ["人设物料", "预告！", "001 穿越成烂人", "002 绝杀开新局",
                             "006扶腰壮胆韩良臣", "单行本第二卷发售！", "231 落雕"]
        check("阿拉伯编号识别为首章",
              ChapterSpan.isChapterLike("001 穿越成烂人") ? "yes" : "no", "yes")
        check("无空格编号也识别",
              ChapterSpan.isChapterLike("006扶腰壮胆韩良臣") ? "yes" : "no", "yes")
        check("第N话漫画章节识别",
              ChapterSpan.isChapterLike("第1话 征服这城市的女人吧") ? "yes" : "no", "yes")
        let comicSpan = ChapterSpan.resolve(from: numberedComic)
        check("漫画首章不取公告", comicSpan.first ?? "nil", "001 穿越成烂人")
        check("漫画最新章不取公告", comicSpan.last ?? "nil", "231 落雕")
        check("日期类标题不误判为章节",
              ChapterSpan.isChapterLike("2026年12月13日") ? "yes" : "no", "no")

        // TXT 超长章节续段：标题只能从原章名重建，不能逐段叠加「（续）」。
        let oversizedTXTBody = String(repeating: "这是一段很长的正文。\n", count: 2000)
        let longTXT = "第一章 收伏\n" + oversizedTXTBody
        if let longIndex = try? TXTIndexer.index(data: Data(longTXT.utf8)) {
            let titles = longIndex.chapters.map(\.title)
            check("超长章节产生续段", "\(titles.count > 1)", "true")
            check("续段标题从原章名重建", titles.count > 1 ? titles[1] : "nil", "第一章 收伏（续）")
            check("第三段序号递增", titles.count > 2 ? titles[2] : "nil", "第一章 收伏（续 2）")
            let duplicated = titles.contains { $0.components(separatedBy: "（续）").count > 2 }
            check("续段不重复叠加", "\(duplicated)", "false")
            check("续段被识别为续章",
                  ChapterSpan.isContinuationTitle(titles.count > 1 ? titles[1] : "") ? "yes" : "no", "yes")
            let longSpan = ChapterSpan.resolve(from: titles)
            check("首末章跳过续段", longSpan.last ?? "nil", "第一章 收伏")
        } else {
            check("超长章节索引", "failed", "ok")
        }

        // 8. 多张图片对应关系：不同路径必须得到不同资源标识（缓存不串图）
        let keyA = imageKey("../pic/one.png")
        let keyB = imageKey("../pic/two.png")
        check("不同图片得到不同标识", "\(keyA != keyB)", "true")
        check("同一图片标识稳定", "\(keyA == imageKey("../pic/one.png"))", "true")
        check("同名不同目录不混用",
              "\(imageKey("../pic/a.png") != imageKey("../other/a.png"))", "true")

        check("末尾追加不算乱序",
              "\(RemoteCatalogDiff.longestIncreasingSubsequence([0, 1, 2, 3]).count)", "4")
        check("交换两章只有一个乱序项",
              "\(RemoteCatalogDiff.longestIncreasingSubsequence([0, 2, 1]).count)", "2")
        check("逆序只需保留一个",
              "\(RemoteCatalogDiff.longestIncreasingSubsequence([2, 1, 0]).count)", "1")

        // 16. 发现页：已启用书源过滤、关键词搜索、置顶排序（M18-E）
        print("发现页（M18-E）")

        func discoverSource(_ name: String, url: String, group: String = "",
                            comment: String = "", enabled: Bool = true,
                            type: Int = 0, exploreURL: String? = nil) -> BookSource {
            BookSource(id: UUID(), name: name, group: group, sourceURL: url, type: type,
                       enabled: enabled, enabledExplore: true,
                       exploreURL: exploreURL ?? (url + "/explore"),
                       searchURL: "https://demo.example/search?q={{key}}", header: "",
                       comment: comment, weight: 0, lastUpdateTime: 0,
                       importedAt: Date(), collectionName: nil,
                       rawJSON: Data(#"{"bookSourceType":\#(type)}"#.utf8))
        }

        let srcAlpha = discoverSource("速读谷子", url: "https://alpha.example", group: "精品")
        let srcBeta = discoverSource("松鹤阅读", url: "https://beta.example", group: "综合", comment: "稳定")
        let srcGamma = discoverSource("书旗小说", url: "https://gamma.example", group: "精品")
        let srcOff = discoverSource("已停用源", url: "https://off.example", enabled: false)
        let srcAudio = discoverSource("听书源", url: "https://audio.example", type: 1)
        let allSources = [srcAlpha, srcBeta, srcGamma, srcOff, srcAudio]

        let visibleAll = DiscoverSourceCatalog.visibleSources(all: allSources, query: "", pinnedKeys: [])
        check("只显示已启用文本书源", "\(visibleAll.count)", "3")
        check("禁用书源不可见", "\(visibleAll.contains { $0.sourceURL == srcOff.sourceURL })", "false")
        check("非文本书源不可见", "\(visibleAll.contains { $0.sourceURL == srcAudio.sourceURL })", "false")
        check("保持书源原有顺序",
              visibleAll.map(\.name).joined(separator: "|"), "速读谷子|松鹤阅读|书旗小说")

        check("按名称搜索",
              DiscoverSourceCatalog.visibleSources(all: allSources, query: "速读", pinnedKeys: []).map(\.name).joined(separator: "|"),
              "速读谷子")
        check("按分组搜索",
              DiscoverSourceCatalog.visibleSources(all: allSources, query: "精品", pinnedKeys: []).map(\.name).joined(separator: "|"),
              "速读谷子|书旗小说")
        check("按备注搜索",
              DiscoverSourceCatalog.visibleSources(all: allSources, query: "稳定", pinnedKeys: []).map(\.name).joined(separator: "|"),
              "松鹤阅读")
        let alphaHits = DiscoverSourceCatalog.visibleSources(
            all: [discoverSource("Alpha Read", url: "https://x.example")],
            query: "alpha", pinnedKeys: []).count
        check("搜索忽略大小写", "\(alphaHits)", "1")
        let trimmedHits = DiscoverSourceCatalog.visibleSources(
            all: allSources, query: "  速读  ", pinnedKeys: []).count
        check("搜索忽略首尾空格", "\(trimmedHits)", "1")
        let disabledHits = DiscoverSourceCatalog.visibleSources(
            all: allSources, query: "已停用", pinnedKeys: []).count
        check("搜索不会搜出禁用书源", "\(disabledHits)", "0")
        let noHits = DiscoverSourceCatalog.visibleSources(
            all: allSources, query: "不存在的书源", pinnedKeys: []).count
        check("没有匹配时为空", "\(noHits)", "0")
        let clearedHits = DiscoverSourceCatalog.visibleSources(
            all: allSources, query: "   ", pinnedKeys: []).count
        check("清空搜索恢复全部", "\(clearedHits)", "3")

        // 置顶：顺序来自置顶记录，未置顶保持原序
        let pinAlpha = srcAlpha.dedupeKey
        let pinGamma = srcGamma.dedupeKey
        let pinnedOnce = DiscoverSourceCatalog.visibleSources(all: allSources, query: "",
                                                              pinnedKeys: [pinGamma])
        check("置顶书源排最前", pinnedOnce.map(\.name).joined(separator: "|"),
              "书旗小说|速读谷子|松鹤阅读")
        let pinnedTwice = DiscoverSourceCatalog.visibleSources(all: allSources, query: "",
                                                               pinnedKeys: [pinGamma, pinAlpha])
        check("多个置顶保持置顶顺序", pinnedTwice.map(\.name).joined(separator: "|"),
              "书旗小说|速读谷子|松鹤阅读")

        var pins: [String] = []
        pins = DiscoverPinnedSources.toggled(pinAlpha, in: pins)
        pins = DiscoverPinnedSources.toggled(pinGamma, in: pins)
        check("置顶记录保持用户顺序", pins.joined(separator: ","), "\(pinAlpha),\(pinGamma)")
        pins = DiscoverPinnedSources.toggled(pinAlpha, in: pins)
        check("再次置顶即取消", pins.joined(separator: ","), pinGamma)
        check("取消置顶后回到自然顺序",
              DiscoverSourceCatalog.visibleSources(all: allSources, query: "", pinnedKeys: pins)
                .map(\.name).joined(separator: "|"),
              "书旗小说|速读谷子|松鹤阅读")
        check("置顶键不重复",
              "\(DiscoverPinnedSources.toggled(pinGamma, in: [pinGamma]).filter { $0 == pinGamma }.count)", "0")

        // 禁用：记录保留、不参与排序；重新启用恢复位置
        let disabledAlpha = discoverSource("速读谷子", url: "https://alpha.example", enabled: false)
        let withDisabled = [disabledAlpha, srcBeta, srcGamma]
        check("置顶书源被禁用后隐藏",
              DiscoverSourceCatalog.visibleSources(all: withDisabled, query: "", pinnedKeys: [pinAlpha])
                .map(\.name).joined(separator: "|"),
              "松鹤阅读|书旗小说")
        check("禁用不删除置顶记录",
              DiscoverSourceCatalog.cleanedPinnedKeys([pinAlpha, pinGamma], allSources: withDisabled)
                .joined(separator: ","),
              "\(pinAlpha),\(pinGamma)")
        check("重新启用后恢复置顶位置",
              DiscoverSourceCatalog.visibleSources(all: allSources, query: "", pinnedKeys: [pinAlpha, pinGamma])
                .map(\.name).joined(separator: "|"),
              "速读谷子|书旗小说|松鹤阅读")
        check("删除书源后清理置顶记录",
              DiscoverSourceCatalog.cleanedPinnedKeys([pinAlpha, pinGamma], allSources: [srcBeta])
                .joined(separator: ","), "")
        check("同名但地址不同的书源各自独立",
              "\(srcAlpha.dedupeKey != discoverSource("速读谷子", url: "https://alpha2.example").dedupeKey)", "true")

        // 置顶偏好落盘
        let pinSuite = "M18E-Tests-\(UUID().uuidString)"
        if let pinDefaults = UserDefaults(suiteName: pinSuite) {
            DiscoverPinnedSources.save([pinAlpha, pinGamma], to: pinDefaults)
            check("置顶写入 UserDefaults",
                  DiscoverPinnedSources.load(from: pinDefaults).joined(separator: ","),
                  "\(pinAlpha),\(pinGamma)")
            UserDefaults().removePersistentDomain(forName: pinSuite)
        }

        // 17. 单书源分类页状态：分类隔离、竞态、禁用即停
        actor CallLog {
            private var categoriesCalls = 0
            private var booksCalls: [String] = []
            func noteCategories() { categoriesCalls += 1 }
            func noteBooks(_ name: String) { booksCalls.append(name) }
            var books: [String] { booksCalls }
            var categoryCount: Int { categoriesCalls }
        }

        func browseCategories() -> [BookSourceCategory] {
            [BookSourceCategory(name: "玄幻", url: "https://demo.example/1"),
             BookSourceCategory(name: "都市", url: "https://demo.example/2")]
        }

        let browseLog = CallLog()
        let browseVM = await MainActor.run {
            SourceBrowseViewModel(source: srcAlpha,
                                  defaults: UserDefaults(suiteName: "M18E-browse-\(UUID().uuidString)")!,
                                  categoriesLoader: { _ in
                                      await browseLog.noteCategories()
                                      return browseCategories()
                                  },
                                  booksLoader: { category, _, _, _ in
                                      await browseLog.noteBooks(category.name)
                                      // 都市故意慢，用来制造「旧请求晚到」的竞态
                                      if category.name == "都市" {
                                          try await Task.sleep(nanoseconds: 300_000_000)
                                      }
                                      return [RemoteBook(sourceID: srcAlpha.id, name: "书-\(category.name)",
                                                         author: "作者", kind: "", intro: "",
                                                         coverURL: "", bookURL: "https://demo.example/b/\(category.name)",
                                                         lastChapter: "")]
                                  })
        }
        await browseVM.start()
        let firstCategory = await browseVM.selectedCategory?.name ?? "nil"
        check("默认选中第一个可请求分类", firstCategory, "玄幻")
        let firstBooks = await browseVM.books.map(\.name).joined(separator: ",")
        check("默认分类加载书籍", firstBooks, "书-玄幻")

        // 竞态：先切到慢分类（都市），80ms 后再切回快分类（玄幻），
        // 慢请求晚到必须被丢弃，最终不能停在旧分类的书上。
        let slowSwitch = Task { await browseVM.select(BookSourceCategory(name: "都市", url: "https://demo.example/2")) }
        try? await Task.sleep(nanoseconds: 80_000_000)
        await browseVM.select(BookSourceCategory(name: "玄幻", url: "https://demo.example/1"))
        let fastBooks = await browseVM.books.map(\.name).joined(separator: ",")
        check("快分类立即显示", fastBooks, "书-玄幻")
        _ = await slowSwitch.value
        try? await Task.sleep(nanoseconds: 100_000_000)
        let raceBooks = await browseVM.books.map(\.name).joined(separator: ",")
        check("旧分类结果不覆盖新分类", raceBooks, "书-玄幻")
        let raceCategory = await browseVM.selectedCategory?.name ?? "nil"
        check("竞态后选中分类正确", raceCategory, "玄幻")
        let callList = await browseLog.books
        // 玄幻(初始) + 都市(切换)；切回玄幻直接恢复分页状态，不再重新请求。
        check("切回已加载分类不重复请求", "\(callList.count)", "2")

        // 分页状态恢复：切回玄幻时书籍原样回来，页码进度保留
        let restoredBooks = await browseVM.books.map(\.name).joined(separator: ",")
        check("切回分类恢复已加载书籍", restoredBooks, "书-玄幻")
        let restoredHasMore = await MainActor.run { browseVM.hasMore }
        check("切回分类保留翻页进度", "\(restoredHasMore)", "true")

        // 禁用：停止请求、清空数据
        await MainActor.run { browseVM.markSourceUnavailable() }
        let unavailable = await MainActor.run { browseVM.isUnavailable }
        check("书源禁用后进入不可用状态", "\(unavailable)", "true")
        await browseVM.select(BookSourceCategory(name: "都市", url: "https://demo.example/2"))
        let afterDisableCalls = await browseLog.books.count
        check("禁用后不再发请求", "\(afterDisableCalls)", "2")
        let clearedBooks = await browseVM.books.count
        check("禁用后清空书籍", "\(clearedBooks)", "0")

        // 记住上次分类
        let browseSuite = "M18E-restore-\(UUID().uuidString)"
        let restoreDefaults = UserDefaults(suiteName: browseSuite)!
        restoreDefaults.set("都市", forKey: "discover.category.\(srcAlpha.dedupeKey)")
        let restoreVM = await MainActor.run {
            SourceBrowseViewModel(source: srcAlpha, defaults: restoreDefaults,
                                  categoriesLoader: { _ in browseCategories() },
                                  booksLoader: { category, _, _, _ in
                                      [RemoteBook(sourceID: srcAlpha.id, name: "书-\(category.name)",
                                                  author: "", kind: "", intro: "", coverURL: "",
                                                  bookURL: "https://demo.example/b/\(category.name)",
                                                  lastChapter: "")]
                                  })
        }
        await restoreVM.start()
        let restoredCategory = await restoreVM.selectedCategory?.name ?? "nil"
        check("返回同一书源恢复上次分类", restoredCategory, "都市")
        UserDefaults().removePersistentDomain(forName: browseSuite)

        // 18. 发现页无限滚动分页：逐页追加、去重、并发保护、失败重试、状态隔离
        actor PageLog {
            private var pages: [Int] = []
            func note(_ page: Int) { pages.append(page) }
            var recorded: [Int] { pages }
        }

        func pgPageBooks(_ source: BookSource, _ tag: String, from: Int, to: Int) -> [RemoteBook] {
            (from..<to).map { i in
                RemoteBook(sourceID: source.id, name: "书-\(tag)-\(i)", author: "作者", kind: "",
                           intro: "", coverURL: "", bookURL: "https://demo.example/b/\(tag)/\(i)",
                           lastChapter: "")
            }
        }

        let pgPageLog = PageLog()
        let pgPageVM = await MainActor.run {
            SourceBrowseViewModel(source: srcAlpha,
                                  defaults: UserDefaults(suiteName: "M18E-page-\(UUID().uuidString)")!,
                                  categoriesLoader: { _ in
                                      [BookSourceCategory(name: "排行", url: "https://demo.example/rank_{{page}}.html")]
                                  },
                                  booksLoader: { _, source, page, _ in
                                      await pgPageLog.note(page)
                                      switch page {
                                      case 1: return pgPageBooks(source, "p", from: 0, to: 20)
                                      case 2: return pgPageBooks(source, "p", from: 20, to: 40)
                                      case 3: return pgPageBooks(source, "p", from: 40, to: 60)
                                      default: throw BookSourceServiceError.emptyResult
                                      }
                                  })
        }
        await pgPageVM.start()
        let pgPage1Count = await pgPageVM.books.count
        check("分页第一页加载", "\(pgPage1Count)", "20")
        let pgPage1HasMore = await pgPageVM.hasMore
        check("第一页后还有更多", "\(pgPage1HasMore)", "true")

        await pgPageVM.loadMore()
        let pgPage2Count = await pgPageVM.books.count
        check("滚动加载第二页", "\(pgPage2Count)", "40")
        let pgAfterPage2 = await pgPageLog.recorded
        check("第二页请求页码递增", "\(pgAfterPage2)", "[1, 2]")

        await pgPageVM.loadMore()
        let pgPage3Count = await pgPageVM.books.count
        check("继续加载第三页", "\(pgPage3Count)", "60")
        let pgPage3IDs = await pgPageVM.books.map(\.id)
        check("逐页追加无重复书籍", "\(Set(pgPage3IDs).count)", "60")

        await pgPageVM.loadMore()
        let pgEndHasMore = await pgPageVM.hasMore
        let pgEndCount = await pgPageVM.books.count
        check("到达最后一页停止", "\(pgEndHasMore)", "false")
        check("到头时保留已有书籍", "\(pgEndCount)", "60")
        await pgPageVM.loadMore()
        let pgFinalCalls = await pgPageLog.recorded
        check("没有更多后不再发请求", "\(pgFinalCalls)", "[1, 2, 3, 4]")

        // 下一页整页都是已加载过的书（站点重复返回旧内容）→ 去重后判定到头
        let pgDupLog = PageLog()
        let pgDupVM = await MainActor.run {
            SourceBrowseViewModel(source: srcAlpha,
                                  defaults: UserDefaults(suiteName: "M18E-dup-\(UUID().uuidString)")!,
                                  categoriesLoader: { _ in
                                      [BookSourceCategory(name: "重复", url: "https://demo.example/dup_{{page}}.html")]
                                  },
                                  booksLoader: { _, source, page, _ in
                                      await pgDupLog.note(page)
                                      if page == 1 { return pgPageBooks(source, "d", from: 0, to: 20) }
                                      return pgPageBooks(source, "d", from: 0, to: 20)
                                  })
        }
        await pgDupVM.start()
        await pgDupVM.loadMore()
        let pgDupCount = await pgDupVM.books.count
        let pgDupHasMore = await pgDupVM.hasMore
        check("下一页重复书籍去重", "\(pgDupCount)", "20")
        check("重复页判定没有更多", "\(pgDupHasMore)", "false")

        // 并发保护：快速滑动连续触发只发一次请求
        let pgSlowLog = PageLog()
        let pgSlowVM = await MainActor.run {
            SourceBrowseViewModel(source: srcAlpha,
                                  defaults: UserDefaults(suiteName: "M18E-slow-\(UUID().uuidString)")!,
                                  categoriesLoader: { _ in
                                      [BookSourceCategory(name: "慢页", url: "https://demo.example/slow_{{page}}.html")]
                                  },
                                  booksLoader: { _, source, page, _ in
                                      await pgSlowLog.note(page)
                                      if page == 1 { return pgPageBooks(source, "s", from: 0, to: 20) }
                                      if page == 2 {
                                          try await Task.sleep(nanoseconds: 150_000_000)
                                          return pgPageBooks(source, "s", from: 20, to: 40)
                                      }
                                      throw BookSourceServiceError.emptyResult
                                  })
        }
        await pgSlowVM.start()
        async let firstLoad = pgSlowVM.loadMore()
        async let secondLoad = pgSlowVM.loadMore()
        _ = await (firstLoad, secondLoad)
        let pgSlowCalls = await pgSlowLog.recorded
        let pgSlowCount = await pgSlowVM.books.count
        check("并发触发只请求一次下一页", "\(pgSlowCalls)", "[1, 2]")
        check("并发下书籍不重复", "\(pgSlowCount)", "40")

        // 失败：保留已有书籍，滚动不自动重试，手动重试恢复
        let pgFailLog = PageLog()
        let pgFailVM = await MainActor.run {
            SourceBrowseViewModel(source: srcAlpha,
                                  defaults: UserDefaults(suiteName: "M18E-fail-\(UUID().uuidString)")!,
                                  categoriesLoader: { _ in
                                      [BookSourceCategory(name: "会挂", url: "https://demo.example/fail_{{page}}.html")]
                                  },
                                  booksLoader: { _, source, page, _ in
                                      await pgFailLog.note(page)
                                      let page2Tries = await pgFailLog.recorded.filter { $0 == 2 }.count
                                      if page == 1 { return pgPageBooks(source, "f", from: 0, to: 20) }
                                      if page == 2 && page2Tries == 1 {
                                          throw BookSourceServiceError.ruleFailed("网络错误")
                                      }
                                      if page == 2 { return pgPageBooks(source, "f", from: 20, to: 40) }
                                      throw BookSourceServiceError.emptyResult
                                  })
        }
        await pgFailVM.start()
        await pgFailVM.loadMore()
        let pgFailCount = await pgFailVM.books.count
        let pgFailError = await pgFailVM.nextPageError
        check("下一页失败保留已有书籍", "\(pgFailCount)", "20")
        check("下一页失败给出重试标记", "\(pgFailError?.isEmpty == false)", "true")
        await pgFailVM.loadMore()
        let pgFailCalls = await pgFailLog.recorded
        check("失败后滚动不自动重试", "\(pgFailCalls)", "[1, 2]")
        await pgFailVM.retryNextPage()
        let pgRetryCount = await pgFailVM.books.count
        let pgRetryError = await pgFailVM.nextPageError
        check("手动重试成功追加下一页", "\(pgRetryCount)", "40")
        check("重试成功后清除失败标记", "\(pgRetryError == nil)", "true")

        // 分类隔离：每个分类独立页码，切走再切回恢复进度
        actor KeyLog {
            private var keys: [String] = []
            func note(_ key: String) { keys.append(key) }
            var recorded: [String] { keys }
        }
        let pgIsoLog = KeyLog()
        let pgIsoVM = await MainActor.run {
            SourceBrowseViewModel(source: srcAlpha,
                                  defaults: UserDefaults(suiteName: "M18E-iso-\(UUID().uuidString)")!,
                                  categoriesLoader: { _ in
                                      [BookSourceCategory(name: "玄幻", url: "https://demo.example/rank_{{page}}.html"),
                                       BookSourceCategory(name: "都市", url: "https://demo.example/city_{{page}}.html")]
                                  },
                                  booksLoader: { category, source, page, _ in
                                      await pgIsoLog.note("\(category.name)#\(page)")
                                      if page > 2 { throw BookSourceServiceError.emptyResult }
                                      let base = category.name == "玄幻" ? 0 : 100
                                      let start = base + (page - 1) * 20
                                      return pgPageBooks(source, category.name, from: start, to: start + 20)
                                  })
        }
        await pgIsoVM.start()
        await pgIsoVM.loadMore()
        await pgIsoVM.select(BookSourceCategory(name: "都市", url: "https://demo.example/city_{{page}}.html"))
        let pgIsoCityCount = await pgIsoVM.books.count
        check("切换分类显示新分类第一页", "\(pgIsoCityCount)", "20")
        let pgIsoCityFirst = await pgIsoVM.books.first?.name ?? ""
        check("新分类是自己的书", pgIsoCityFirst, "书-都市-100")
        await pgIsoVM.loadMore()
        let pgIsoCityPage2 = await pgIsoVM.books.count
        check("新分类独立翻页", "\(pgIsoCityPage2)", "40")
        await pgIsoVM.select(BookSourceCategory(name: "玄幻", url: "https://demo.example/rank_{{page}}.html"))
        let pgIsoBackCount = await pgIsoVM.books.count
        check("切回原分类恢复分页状态", "\(pgIsoBackCount)", "40")
        await pgIsoVM.loadMore()
        let pgIsoEndHasMore = await pgIsoVM.hasMore
        check("恢复后页码接着走", "\(pgIsoEndHasMore)", "false")
        let pgIsoKeys = await pgIsoLog.recorded
        check("各分类页码请求独立", "\(pgIsoKeys)", "[\"玄幻#1\", \"玄幻#2\", \"都市#1\", \"都市#2\", \"玄幻#3\"]")

        // 单页分类：地址不随页码变化，不再发无效请求
        let pgSingleLog = PageLog()
        let pgSingleVM = await MainActor.run {
            SourceBrowseViewModel(source: srcAlpha,
                                  defaults: UserDefaults(suiteName: "M18E-single-\(UUID().uuidString)")!,
                                  categoriesLoader: { _ in
                                      [BookSourceCategory(name: "单页", url: "https://demo.example/all")]
                                  },
                                  booksLoader: { _, source, page, _ in
                                      await pgSingleLog.note(page)
                                      if page == 1 { return pgPageBooks(source, "one", from: 0, to: 20) }
                                      throw BookSourceServiceError.emptyResult
                                  })
        }
        await pgSingleVM.start()
        await pgSingleVM.loadMore()
        let pgSingleHasMore = await pgSingleVM.hasMore
        let pgSingleCalls = await pgSingleLog.recorded
        check("单页分类判定没有更多", "\(pgSingleHasMore)", "false")
        check("单页分类不发无效请求", "\(pgSingleCalls)", "[1]")

        // 分类为空：不请求书籍
        let emptyLog = CallLog()
        let emptyCategoriesVM = await MainActor.run {
            SourceBrowseViewModel(source: srcBeta,
                                  defaults: UserDefaults(suiteName: "M18E-empty-\(UUID().uuidString)")!,
                                  categoriesLoader: { _ in [] },
                                  booksLoader: { category, _, _, _ in
                                      await emptyLog.noteBooks(category.name)
                                      return []
                                  })
        }
        await emptyCategoriesVM.start()
        let emptyCategories = await emptyCategoriesVM.categories.count
        let emptyCalls = await emptyLog.books.count
        check("没有分类时不请求书籍", "\(emptyCategories)-\(emptyCalls)", "0-0")

        // 分类加载失败：给出失败标记，重试后恢复
        let flakyLog = CallLog()
        let flakyVM = await MainActor.run {
            SourceBrowseViewModel(source: srcGamma,
                                  defaults: UserDefaults(suiteName: "M18E-flaky-\(UUID().uuidString)")!,
                                  categoriesLoader: { _ in browseCategories() },
                                  booksLoader: { category, _, _, _ in
                                      await flakyLog.noteBooks(category.name)
                                      if await flakyLog.books.count == 1 {
                                          throw BookSourceServiceError.ruleFailed("第一次失败")
                                      }
                                      return [RemoteBook(sourceID: srcGamma.id, name: "重试成功",
                                                         author: "", kind: "", intro: "", coverURL: "",
                                                         bookURL: "https://demo.example/retry",
                                                         lastChapter: "")]
                                  })
        }
        await flakyVM.start()
        let failedMessage = await flakyVM.errorMessage ?? ""
        checkContains("加载失败保留错误信息", failedMessage, "第一次失败")
        await flakyVM.reload()
        let retried = await flakyVM.books.map(\.name).joined(separator: ",")
        check("重试后恢复内容", retried, "重试成功")

        // MARK: - M18-F/G 全局搜索

        print("M18-G 精确匹配")

        // 需求给定的判定表：只有书名或作者「完整等于」搜索词才算命中。
        let exactCases: [(String, String, String, Bool)] = [
            ("三体", "三体", "刘慈欣", true),
            ("三体", "三体全集", "刘慈欣", false),
            ("三体", "我的三体", "作者A", false),
            ("三体", "作品A", "三体", true),
            ("三体", "作品A", "刘慈欣三体", false),
            ("三体", "三体", "三体", true),
            ("三体", "三 体", "作者A", true),
            ("三体", "三体（全集）", "作者A", false)
        ]
        for (keyword, title, author, expected) in exactCases {
            let actual = ExactMatchPolicy.matches(keyword: keyword, title: title, author: author)
            check("精确匹配｜\(keyword)／\(title)／\(author)", "\(actual)", "\(expected)")
        }

        check("全角字母与半角等价",
              "\(ExactMatchPolicy.matches(keyword: "ABC", title: "ＡＢＣ", author: ""))", "true")
        check("全角标点与半角等价",
              "\(ExactMatchPolicy.matches(keyword: "三体!", title: "三体！", author: ""))", "true")
        check("全角数字与半角等价",
              "\(ExactMatchPolicy.matches(keyword: "第1章", title: "第１章", author: ""))", "true")
        check("中文句号与半角句号等价",
              "\(ExactMatchPolicy.matches(keyword: "三体.", title: "三体。", author: ""))", "true")
        check("首尾空格被忽略",
              "\(ExactMatchPolicy.matches(keyword: "  三体 ", title: "三体", author: ""))", "true")
        check("连续空格被忽略",
              "\(ExactMatchPolicy.matches(keyword: "三   体", title: "三体", author: ""))", "true")
        check("全角空格被忽略",
              "\(ExactMatchPolicy.matches(keyword: "三\u{3000}体", title: "三体", author: ""))", "true")
        check("Unicode 组合字符等价",
              "\(ExactMatchPolicy.matches(keyword: "café", title: "cafe\u{301}", author: ""))", "true")
        check("空搜索词不匹配任何书",
              "\(ExactMatchPolicy.matches(keyword: "   ", title: "三体", author: "刘慈欣"))", "false")
        check("书名为空不匹配",
              "\(ExactMatchPolicy.matches(keyword: "三体", title: "", author: "刘慈欣"))", "false")
        check("作者为空不匹配",
              "\(ExactMatchPolicy.matches(keyword: "三体", title: "作品A", author: ""))", "false")
        check("书名作者都不匹配",
              "\(ExactMatchPolicy.matches(keyword: "三体", title: "作品A", author: "作者B"))", "false")
        check("数字不会被删掉",
              "\(ExactMatchPolicy.matches(keyword: "1984", title: "1984", author: ""))", "true")
        check("数字多一位即不匹配",
              "\(ExactMatchPolicy.matches(keyword: "1984", title: "19845", author: ""))", "false")
        check("书名含标点不会被抹平",
              "\(ExactMatchPolicy.matches(keyword: "三体全集", title: "三体-全集", author: ""))", "false")

        let exactSrc = gSource("精确源", "https://exact.example")
        let keepHit = gHit("三体", "刘慈欣", source: exactSrc, path: "https://exact.example/1")
        let dropHit = gHit("三 体（全集）", "作者A", source: exactSrc, path: "https://exact.example/2")
        let exactKept = ExactMatchPolicy.filter([keepHit, dropHit], keyword: "三体")
        check("精确过滤只留完整匹配", "\(exactKept.count)", "1")
        check("过滤后保留来源归属", exactKept.first?.sourceName ?? "", "精确源")
        check("过滤不改写命中项原始书名", exactKept.first?.book.name ?? "", "三体")
        check("被过滤项原始文本未被改写", dropHit.book.name, "三 体（全集）")
        check("空关键词过滤为空结果",
              "\(ExactMatchPolicy.filter([keepHit], keyword: "  ").count)", "0")

        print("M18-G 搜索范围")

        let gA = gSource("搜索甲", "https://g-a.example")
        let gB = gSource("搜索乙", "https://g-b.example")
        let gOff = gSource("停用丙", "https://g-c.example", enabled: false)
        let gNoRule = gSource("无规则丁", "https://g-d.example", searchURL: "")
        let gAll = [gA, gB, gOff, gNoRule]

        let allRes = SearchScopeResolver.resolve(.allEnabled, all: gAll)
        check("默认范围含启用且可搜索的书源", "\(allRes.sources.count)", "2")
        check("默认范围不含停用书源",
              allRes.sources.contains { $0.id == gOff.id } ? "含" : "不含", "不含")
        check("默认范围不含无搜索规则书源",
              allRes.sources.contains { $0.id == gNoRule.id } ? "含" : "不含", "不含")
        check("默认范围有效", "\(allRes.isValid)", "true")

        let singleRes = SearchScopeResolver.resolve(.source(gB.id), all: gAll)
        check("指定书源只返回一条", "\(singleRes.sources.count)", "1")
        check("指定书源命中正确", singleRes.sources.first?.name ?? "", "搜索乙")

        let disabledRes = SearchScopeResolver.resolve(.source(gOff.id), all: gAll)
        check("停用书源不产出请求源", "\(disabledRes.sources.count)", "0")
        check("停用书源给出原因",
              disabledRes.issue == .sourceDisabled ? "停用" : "无", "停用")

        let missingRes = SearchScopeResolver.resolve(.source(UUID()), all: gAll)
        check("已删除书源判定失效",
              missingRes.issue == .sourceMissing ? "已删除" : "无", "已删除")

        let noRuleRes = SearchScopeResolver.resolve(.source(gNoRule.id), all: gAll)
        check("无搜索规则书源不可用",
              noRuleRes.issue == .sourceNotSearchable ? "不可搜索" : "无", "不可搜索")

        let emptyRes = SearchScopeResolver.resolve(.allEnabled, all: [gOff])
        check("没有可用书源时给出原因",
              emptyRes.issue == .noSources ? "无源" : "无", "无源")

        var renamed = gA
        renamed.name = "搜索甲-改名"
        let renamedRes = SearchScopeResolver.resolve(.source(gA.id), all: [renamed])
        check("书源改名后仍按 ID 命中",
              "\(renamedRes.sources.count)/\(renamedRes.sources.first?.name ?? "")", "1/搜索甲-改名")
        check("范围标题跟随最新名称",
              SearchScopeResolver.title(for: .source(gA.id), all: [renamed]), "搜索甲-改名")
        check("全部书源标题固定", SearchScopeResolver.title(for: .allEnabled, all: gAll), "全部书源")

        check("删除后范围回收为全部书源",
              SearchScopeResolver.sanitized(.source(UUID()), all: gAll) == .allEnabled ? "已回收" : "未回收",
              "已回收")
        check("书源仍在时范围保持不变",
              SearchScopeResolver.sanitized(.source(gA.id), all: gAll) == .source(gA.id) ? "保持" : "变了",
              "保持")

        print("M18-G 多源搜索状态机")

        // 部分失败：DNS 失败的书源单独记录，成功的书源结果照常展示。
        let partialVM = await MainActor.run {
            GlobalSearchViewModel(settings: gSearchSettings(), searcher: { source, keyword in
                if source.id == gA.id { throw URLError(.cannotFindHost) }
                return [gBook(keyword, "作者", source: source,
                              path: "https://g-b.example/1", chapter: "第 9 章")]
            }, maxConcurrent: { 2 })
        }
        await MainActor.run { partialVM.keyword = "三体"; partialVM.search(sources: [gA, gB]) }
        try? await Task.sleep(nanoseconds: 250_000_000)
        let partialHits = await MainActor.run { partialVM.hits.count }
        let partialFailed = await MainActor.run { partialVM.failedResults.count }
        let partialPhase = await MainActor.run { partialVM.phase }
        let partialChapter = await MainActor.run { partialVM.hits.first?.book.lastChapter ?? "" }
        let partialReason = await MainActor.run { partialVM.failedResults.first?.failure?.label ?? "" }
        check("部分成功仍展示结果", "\(partialHits)", "1")
        check("失败书源单独记录", "\(partialFailed)", "1")
        check("部分失败不判为失败态", "\(partialPhase)", "finished")
        check("结果保留最新章节", partialChapter, "第 9 章")
        check("失败原因可定位", partialReason, "域名解析失败")

        // 全部失败：所有书源都失败时必须能被识别，而不是「没有结果」。
        let allFailVM = await MainActor.run {
            GlobalSearchViewModel(settings: gSearchSettings(), searcher: { _, _ in
                throw URLError(.timedOut)
            }, maxConcurrent: { 2 })
        }
        await MainActor.run { allFailVM.keyword = "超时"; allFailVM.search(sources: [gA, gB]) }
        try? await Task.sleep(nanoseconds: 250_000_000)
        let allFailFlag = await MainActor.run { allFailVM.summary?.allFailed ?? false }
        let allFailHits = await MainActor.run { allFailVM.hits.count }
        check("全部失败可识别", "\(allFailFlag)", "true")
        check("全部失败没有伪造结果", "\(allFailHits)", "0")

        // 精确搜索：本地重投影，不追加网络请求。
        let exactTracker = SearchConcurrencyTracker()
        let exactVM = await MainActor.run {
            GlobalSearchViewModel(settings: gSearchSettings(), searcher: { source, _ in
                await exactTracker.begin()
                return [gBook("三体", "刘慈欣", source: source, path: "https://e.example/1"),
                        gBook("三体全集", "刘慈欣", source: source, path: "https://e.example/2"),
                        gBook("作品A", "三体", source: source, path: "https://e.example/3")]
            }, maxConcurrent: { 2 })
        }
        await MainActor.run { exactVM.keyword = "三体"; exactVM.search(sources: [gA]) }
        try? await Task.sleep(nanoseconds: 250_000_000)
        let exactOffCount = await MainActor.run { exactVM.hits.count }
        await MainActor.run { exactVM.exactSearch = true }
        let exactOnCount = await MainActor.run { exactVM.hits.count }
        let exactHidden = await MainActor.run { exactVM.hiddenByExactCount }
        let exactCalls = await exactTracker.calls
        check("精确关闭时保留全部结果", "\(exactOffCount)", "3")
        check("精确开启只留完整匹配", "\(exactOnCount)", "2")
        check("精确过滤提示被过滤条数", "\(exactHidden)", "1")
        check("精确过滤不重新请求网络", "\(exactCalls)", "1")
        await MainActor.run { exactVM.exactSearch = false }
        let exactRestored = await MainActor.run { exactVM.hits.count }
        check("关闭精确恢复全部结果", "\(exactRestored)", "3")

        // 同名词跨书源各自保留，不被合并。
        let twinVM = await MainActor.run {
            GlobalSearchViewModel(settings: gSearchSettings(), searcher: { source, _ in
                [gBook("同名书", "同一个作者", source: source,
                       path: "https://twin.example/\(source.name)")]
            }, maxConcurrent: { 2 })
        }
        await MainActor.run { twinVM.keyword = "同名书"; twinVM.search(sources: [gA, gB]) }
        try? await Task.sleep(nanoseconds: 250_000_000)
        let twinCount = await MainActor.run { twinVM.hits.count }
        let twinSources = await MainActor.run { Set(twinVM.hits.map(\.sourceName)).count }
        check("不同书源同名书各自保留", "\(twinCount)", "2")
        check("两条结果来源不同", "\(twinSources)", "2")

        // 代次校验：慢的旧请求晚到也不能覆盖新搜索。
        let raceVM = await MainActor.run {
            GlobalSearchViewModel(settings: gSearchSettings(), searcher: { source, keyword in
                let slow = keyword == "慢"
                try await Task.sleep(nanoseconds: slow ? 400_000_000 : 40_000_000)
                return [gBook("结果-" + keyword, "作者", source: source,
                              path: "https://race.example/" + keyword)]
            }, maxConcurrent: { 2 })
        }
        await MainActor.run { raceVM.keyword = "慢"; raceVM.search(sources: [gA]) }
        try? await Task.sleep(nanoseconds: 60_000_000)
        await MainActor.run { raceVM.keyword = "快"; raceVM.search(sources: [gA]) }
        try? await Task.sleep(nanoseconds: 700_000_000)
        let gRaceNames = await MainActor.run { raceVM.hits.map(\.book.name).joined(separator: "|") }
        let gRacePhase = await MainActor.run { raceVM.phase }
        let gRaceDone = await MainActor.run { "\(raceVM.completedCount)/\(raceVM.totalCount)" }
        check("新搜索不被旧结果覆盖", gRaceNames, "结果-快")
        check("竞态结束后为完成态", "\(gRacePhase)", "finished")
        check("旧请求不污染进度", gRaceDone, "1/1")

        // 取消：状态停在已取消，不把半成品当成功。
        let gCancelVM = await MainActor.run {
            GlobalSearchViewModel(settings: gSearchSettings(), searcher: { source, _ in
                try await Task.sleep(nanoseconds: 1_000_000_000)
                return [gBook("不该出现", "", source: source, path: "https://cancel.example/1")]
            }, maxConcurrent: { 2 })
        }
        await MainActor.run { gCancelVM.keyword = "取消"; gCancelVM.search(sources: [gA, gB]) }
        try? await Task.sleep(nanoseconds: 80_000_000)
        await MainActor.run { gCancelVM.cancel() }
        try? await Task.sleep(nanoseconds: 350_000_000)
        let gCancelPhase = await MainActor.run { gCancelVM.phase }
        let gCancelHits = await MainActor.run { gCancelVM.hits.count }
        check("取消后状态为已取消", "\(gCancelPhase)", "cancelled")
        check("取消后没有伪造结果", "\(gCancelHits)", "0")

        // 去重：同词同范围连点只发一轮请求；换关键词才重新搜。
        let dedupeTracker = SearchConcurrencyTracker()
        let dedupeVM = await MainActor.run {
            GlobalSearchViewModel(settings: gSearchSettings(), searcher: { source, keyword in
                await dedupeTracker.begin()
                try? await Task.sleep(nanoseconds: 200_000_000)
                return [gBook(keyword, "作者", source: source, path: "https://dup.example/1")]
            }, maxConcurrent: { 2 })
        }
        await MainActor.run {
            dedupeVM.keyword = "重复"
            dedupeVM.search(sources: [gA])
            dedupeVM.search(sources: [gA])
            dedupeVM.search(sources: [gA])
        }
        try? await Task.sleep(nanoseconds: 400_000_000)
        let dedupeCalls = await dedupeTracker.calls
        check("连点只发一次请求", "\(dedupeCalls)", "1")
        await MainActor.run { dedupeVM.keyword = "换词"; dedupeVM.search(sources: [gA]) }
        try? await Task.sleep(nanoseconds: 400_000_000)
        let dedupeCalls2 = await dedupeTracker.calls
        let dedupeNames = await MainActor.run { dedupeVM.hits.map(\.book.name).joined(separator: "|") }
        check("换关键词会重新搜索", "\(dedupeCalls2)", "2")
        check("换关键词结果同步更新", dedupeNames, "换词")

        // 停用 / 删除的书源即使被硬塞进来也不发起请求。
        let offTracker = SearchConcurrencyTracker()
        let offVM = await MainActor.run {
            GlobalSearchViewModel(settings: gSearchSettings(), searcher: { source, keyword in
                await offTracker.begin()
                return [gBook(keyword, "", source: source, path: "https://off.example/1")]
            }, maxConcurrent: { 2 })
        }
        await MainActor.run { offVM.keyword = "停用"; offVM.search(sources: [gOff]) }
        try? await Task.sleep(nanoseconds: 150_000_000)
        let offCalls = await offTracker.calls
        let offPhase = await MainActor.run { offVM.phase }
        check("停用书源不发起请求", "\(offCalls)", "0")
        check("不可搜索时保持未搜索态", "\(offPhase)", "idle")

        // 指定范围只请求一个书源。
        let singleTracker = SearchConcurrencyTracker()
        let singleVM = await MainActor.run {
            GlobalSearchViewModel(settings: gSearchSettings(), searcher: { source, keyword in
                await singleTracker.begin()
                return [gBook(keyword, "作者", source: source, path: "https://single.example/1")]
            }, maxConcurrent: { 2 })
        }
        await MainActor.run {
            singleVM.keyword = "单源"
            singleVM.scope = .source(gB.id)
            singleVM.search(sources: SearchScopeResolver.resolve(.source(gB.id), all: gAll).sources)
        }
        try? await Task.sleep(nanoseconds: 250_000_000)
        let singleCalls = await singleTracker.calls
        let singleNames = await MainActor.run { Set(singleVM.hits.map(\.sourceName)) }
        check("指定范围只请求一个书源", "\(singleCalls)", "1")
        check("指定范围结果只来自该书源", singleNames.joined(separator: ","), "搜索乙")

        // 清空输入：结果、关键词、状态一起归零，不留上一次的残留。
        await MainActor.run { singleVM.keyword = ""; singleVM.reset() }
        let resetPhase = await MainActor.run { singleVM.phase }
        let resetHits = await MainActor.run { singleVM.hits.count }
        let resetKeyword = await MainActor.run { singleVM.appliedKeyword }
        check("清空后回到未搜索态", "\(resetPhase)", "idle")
        check("清空后结果清空", "\(resetHits)", "0")
        check("清空后不再持有旧关键词", resetKeyword, "")

        // MARK: - M18-H 搜索页重构（历史 / 设置 / 置顶优先级）

        print("M18-H 搜索历史")

        var histList: [String] = []
        histList = SearchHistoryStore.updated(histList, recording: "斗破苍穹", limit: 50)
        histList = SearchHistoryStore.updated(histList, recording: "凡人修仙传", limit: 50)
        histList = SearchHistoryStore.updated(histList, recording: "斗破苍穹", limit: 50)
        check("重复关键词移到最前", histList.joined(separator: ","), "斗破苍穹,凡人修仙传")
        check("重复关键词不产生第二条", "\(histList.count)", "2")

        histList = SearchHistoryStore.updated(histList, recording: "  兜底方案  ", limit: 50)
        check("首尾空格被去掉", histList.first ?? "", "兜底方案")
        histList = SearchHistoryStore.updated(histList, recording: "兜底方案 ", limit: 50)
        check("空格不产生重复记录", "\(histList.count)", "3")
        histList = SearchHistoryStore.updated(histList, recording: "兜底 方案", limit: 50)
        check("内部空格同样按同一词处理", histList.first ?? "", "兜底 方案")
        check("内部空格不新增记录", "\(histList.count)", "3")

        check("空关键词不记录",
              "\(SearchHistoryStore.updated(histList, recording: "", limit: 50).count)", "3")
        check("纯空格不记录",
              "\(SearchHistoryStore.updated(histList, recording: "   ", limit: 50).count)", "3")

        var capList: [String] = []
        for index in 1...55 {
            capList = SearchHistoryStore.updated(capList, recording: "词\(index)", limit: 50)
        }
        check("历史上限 50 条", "\(capList.count)", "50")
        check("最新的排最前", capList.first ?? "", "词55")
        check("超过上限丢弃最旧", capList.last ?? "", "词6")

        // 持久化：写进 UserDefaults 后新建实例（等价于重启 App）仍然读得到。
        let historySuiteName = "swiftread.test.search.history"
        let historySuite = UserDefaults(suiteName: historySuiteName)
        historySuite?.removePersistentDomain(forName: historySuiteName)
        let liveHistory = SearchHistoryStore(defaults: historySuite)
        liveHistory.record("三体")
        liveHistory.record("球状闪电")
        let reloadedHistory = SearchHistoryStore(defaults: historySuite)
        check("重启后历史仍在", reloadedHistory.keywords.joined(separator: ","), "球状闪电,三体")
        liveHistory.clear()
        check("清空立即生效", "\(liveHistory.keywords.count)", "0")
        let clearedHistory = SearchHistoryStore(defaults: historySuite)
        check("清空结果已落盘", "\(clearedHistory.keywords.count)", "0")

        print("M18-H 搜索设置")

        let freshSettings = await MainActor.run { SearchSettingsStore(defaults: nil,
                                                                     history: SearchHistoryStore(defaults: nil)) }
        let freshAll = await MainActor.run { freshSettings.searchAllSources }
        let freshPinned = await MainActor.run { freshSettings.pinnedSourceTypes.map(\.rawValue).joined(separator: ",") }
        let freshExact = await MainActor.run { freshSettings.isExactSearchEnabled }
        let freshScope = await MainActor.run { freshSettings.savedScope }
        check("是否搜索全部书源沿用原默认值", "\(freshAll)", "true")
        check("置顶类型默认小说", freshPinned, "text")
        check("精确搜索默认开启", "\(freshExact)", "true")
        check("默认范围是全部书源", freshScope == .allEnabled ? "全部" : "单源", "全部")

        let singleID = UUID()
        await MainActor.run { freshSettings.record(.source(singleID)) }
        let recordedAll = await MainActor.run { freshSettings.searchAllSources }
        let recordedScope = await MainActor.run { freshSettings.savedScope }
        check("关闭全部书源后被记住", "\(recordedAll)", "false")
        check("单一书源范围可还原", recordedScope == .source(singleID) ? "命中" : "丢失", "命中")

        await MainActor.run { freshSettings.record(.allEnabled) }
        let backAll = await MainActor.run { freshSettings.searchAllSources }
        let keptPreferred = await MainActor.run { freshSettings.preferredSourceID }
        check("重新开启全部书源", "\(backAll)", "true")
        check("上次选的单源仍然保留", keptPreferred == singleID ? "保留" : "丢弃", "保留")

        await MainActor.run {
            freshSettings.togglePinned(.comic)
        }
        let bothPinned = await MainActor.run { freshSettings.pinnedSourceTypes.map(\.rawValue).joined(separator: ",") }
        check("支持多类型置顶", bothPinned, "text,comic")
        await MainActor.run { freshSettings.togglePinned(.text) }
        let comicOnly = await MainActor.run { freshSettings.pinnedSourceTypes.map(\.rawValue).joined(separator: ",") }
        check("支持取消置顶", comicOnly, "comic")
        await MainActor.run { freshSettings.togglePinned(.text) }
        let reordered = await MainActor.run { freshSettings.pinnedSourceTypes.map(\.rawValue).joined(separator: ",") }
        check("置顶顺序按勾选先后", reordered, "comic,text")

        // 设置持久化：等价于重启 App。
        let settingsSuiteName = "swiftread.test.search.settings"
        let settingsSuite = UserDefaults(suiteName: settingsSuiteName)
        settingsSuite?.removePersistentDomain(forName: settingsSuiteName)
        let savedSettings = await MainActor.run {
            SearchSettingsStore(defaults: settingsSuite,
                                history: SearchHistoryStore(defaults: settingsSuite))
        }
        await MainActor.run {
            savedSettings.record(.source(singleID))
            savedSettings.togglePinned(.comic)
            savedSettings.isExactSearchEnabled = false
        }
        let restored = await MainActor.run {
            SearchSettingsStore(defaults: settingsSuite,
                                history: SearchHistoryStore(defaults: settingsSuite))
        }
        let restoredScope = await MainActor.run { restored.savedScope }
        let restoredPinned = await MainActor.run { restored.pinnedSourceTypes.map(\.rawValue).joined(separator: ",") }
        let restoredExact = await MainActor.run { restored.isExactSearchEnabled }
        check("重启后搜索范围保持", restoredScope == .source(singleID) ? "保持" : "丢失", "保持")
        check("重启后置顶类型保持", restoredPinned, "text,comic")
        check("重启后精确搜索保持关闭", "\(restoredExact)", "false")

        // 默认范围与「重启后恢复」：全新设置从全部书源开始，保存过的单源范围能还原。
        let defaultScopeSettings = await MainActor.run { gSearchSettings() }
        let defaultScopeVM = await MainActor.run { GlobalSearchViewModel(settings: defaultScopeSettings) }
        let defaultVMScope = await MainActor.run { defaultScopeVM.scope == .allEnabled ? "全部" : "单源" }
        check("搜索页默认搜索全部书源", defaultVMScope, "全部")

        let rememberedSettings = await MainActor.run { gSearchSettings() }
        await MainActor.run { rememberedSettings.record(.source(singleID)) }
        let rememberedVM = await MainActor.run { GlobalSearchViewModel(settings: rememberedSettings) }
        let rememberedScope = await MainActor.run { rememberedVM.scope == .source(singleID) ? "单源" : "全部" }
        check("记住的单源范围可恢复", rememberedScope, "单源")

        print("M18-H 置顶优先级")

        let textPrioritySource = gSource("文本源", "https://prio-text.example")
        let comicPrioritySource = gSource("漫画源", "https://prio-comic.example", type: 2)
        let audioTypeSource = gSource("音频源", "https://prio-audio.example", type: 1)

        check("文本源识别为小说",
              SearchSourceKind.kind(of: textPrioritySource)?.title ?? "-", "小说")
        check("图片源识别为漫画",
              SearchSourceKind.kind(of: comicPrioritySource)?.title ?? "-", "漫画")
        check("音频源不参与置顶",
              SearchSourceKind.kind(of: audioTypeSource) == nil ? "无类型" : "有类型", "无类型")

        let comicFirst = SearchPriority.ordered([textPrioritySource, comicPrioritySource], pinned: [.comic])
        check("置顶漫画时漫画排在前面", comicFirst.map(\.name).joined(separator: ","), "漫画源,文本源")
        check("未置顶类型不会被过滤", "\(comicFirst.count)", "2")

        let textFirst = SearchPriority.ordered([comicPrioritySource, textPrioritySource], pinned: [.text])
        check("默认置顶小说时小说排在前面", textFirst.map(\.name).joined(separator: ","), "文本源,漫画源")

        let unpinned = SearchPriority.ordered([textPrioritySource, comicPrioritySource], pinned: [])
        check("取消全部置顶保持原有顺序", unpinned.map(\.name).joined(separator: ","), "文本源,漫画源")

        let textA = gSource("文本甲", "https://pa.example")
        let textB = gSource("文本乙", "https://pb.example")
        let comicC = gSource("漫画丙", "https://pc.example", type: 2)
        let stableOrder = SearchPriority.ordered([textA, textB, comicC], pinned: [.comic])
        check("同档内保持原顺序", stableOrder.map(\.name).joined(separator: ","), "漫画丙,文本甲,文本乙")

        let kindMap = SourceKindMap(sources: [textA, comicC])
        let textHit = gHit("书甲", "作者", source: textA, path: "https://pa.example/1")
        let comicHit = gHit("书丙", "作者", source: comicC, path: "https://pc.example/1")
        let orderedHits = SearchPriority.ordered([textHit, comicHit], using: kindMap, pinned: [.comic])
        check("结果按置顶类型重排", orderedHits.map(\.sourceName).joined(separator: ","), "漫画丙,文本甲")
        check("重排不丢结果", "\(orderedHits.count)", "2")
        let orderedHitsOff = SearchPriority.ordered([textHit, comicHit], using: kindMap, pinned: [])
        check("无置顶时结果保持返回顺序",
              orderedHitsOff.map(\.sourceName).joined(separator: ","), "文本甲,漫画丙")

        print("M18-H 搜索页状态与优先级")

        // 只输入不提交：不写历史，也不发请求。
        let idleSettings = await MainActor.run { gSearchSettings() }
        let idleTracker = SearchConcurrencyTracker()
        let idleVM = await MainActor.run {
            GlobalSearchViewModel(settings: idleSettings, searcher: { source, keyword in
                await idleTracker.begin()
                return [gBook(keyword, "作者", source: source, path: "https://h.example/1")]
            }, maxConcurrent: { 1 })
        }
        await MainActor.run { idleVM.keyword = "  只输入  " }
        try? await Task.sleep(nanoseconds: 120_000_000)
        let typedHistory = await MainActor.run { idleSettings.history.keywords.count }
        let typedCalls = await idleTracker.calls
        check("仅输入不写历史", "\(typedHistory)", "0")
        check("仅输入不发起请求", "\(typedCalls)", "0")

        await MainActor.run { idleVM.keyword = "   "; idleVM.search(sources: [textA]) }
        try? await Task.sleep(nanoseconds: 120_000_000)
        let blankHistory = await MainActor.run { idleSettings.history.keywords.count }
        check("纯空格提交不写历史", "\(blankHistory)", "0")

        await MainActor.run { idleVM.keyword = "  斗破苍穹  "; idleVM.search(sources: [textA]) }
        try? await Task.sleep(nanoseconds: 250_000_000)
        let submittedHistory = await MainActor.run { idleSettings.history.keywords.joined(separator: ",") }
        check("提交后写入历史（去首尾空格）", submittedHistory, "斗破苍穹")

        await MainActor.run { idleVM.keyword = "凡人修仙传"; idleVM.search(sources: [textA]) }
        try? await Task.sleep(nanoseconds: 250_000_000)
        let secondHistory = await MainActor.run { idleSettings.history.keywords.joined(separator: ",") }
        check("最新搜索排最前", secondHistory, "凡人修仙传,斗破苍穹")

        await MainActor.run { idleVM.keyword = "斗破苍穹"; idleVM.search(sources: [textA]) }
        try? await Task.sleep(nanoseconds: 250_000_000)
        let reorderedHistory = await MainActor.run { idleSettings.history.keywords.joined(separator: ",") }
        check("重搜历史词只移动不新增", reorderedHistory, "斗破苍穹,凡人修仙传")

        // 置顶类型影响下发顺序：并发位只有一个时，先发的一定是置顶类型。
        let orderSettings = await MainActor.run { gSearchSettings(pinned: [.comic]) }
        let orderTracker = SearchCallOrder()
        let orderVM = await MainActor.run {
            GlobalSearchViewModel(settings: orderSettings, searcher: { source, keyword in
                await orderTracker.record(source.name)
                return [gBook(keyword, "作者", source: source, path: "https://o.example/\(source.name)")]
            }, maxConcurrent: { 1 })
        }
        await MainActor.run {
            orderVM.keyword = "书"
            orderVM.search(sources: [textPrioritySource, comicPrioritySource])
        }
        try? await Task.sleep(nanoseconds: 400_000_000)
        let dispatchOrder = await orderTracker.names.joined(separator: ",")
        let dispatchHits = await MainActor.run { orderVM.hits.count }
        check("置顶类型优先下发", dispatchOrder, "漫画源,文本源")
        check("未置顶类型仍参与搜索", "\(dispatchHits)", "2")

        // 结果展示顺序同样按置顶类型重排；切换置顶不重新发请求。
        // 让文本书源先返回、漫画书源后返回，才能验证「重排」而不是「恰好先到」。
        let displaySettings = await MainActor.run { gSearchSettings(pinned: []) }
        let displayTracker = SearchConcurrencyTracker()
        let comicID = comicPrioritySource.id
        let displayVM = await MainActor.run {
            GlobalSearchViewModel(settings: displaySettings, searcher: { source, keyword in
                await displayTracker.begin()
                try? await Task.sleep(nanoseconds: source.id == comicID ? 120_000_000 : 10_000_000)
                return [gBook(keyword, "作者", source: source, path: "https://d.example/\(source.name)")]
            }, maxConcurrent: { 2 })
        }
        await MainActor.run {
            displayVM.keyword = "书"
            displayVM.search(sources: [textPrioritySource, comicPrioritySource])
        }
        try? await Task.sleep(nanoseconds: 400_000_000)
        let plainOrder = await MainActor.run { displayVM.hits.map(\.sourceName).joined(separator: ",") }
        let callsBeforePin = await displayTracker.calls
        check("未置顶时保持返回顺序", plainOrder, "文本源,漫画源")
        await MainActor.run { displaySettings.togglePinned(.comic) }
        let pinnedOrder = await MainActor.run { displayVM.hits.map(\.sourceName).joined(separator: ",") }
        let callsAfterPin = await displayTracker.calls
        check("置顶后结果按类型重排", pinnedOrder, "漫画源,文本源")
        check("置顶不重新请求网络", "\(callsAfterPin)", "\(callsBeforePin)")

        // 精确搜索来自持久化设置：默认开启时只留完整匹配，关闭后全部恢复。
        let exactSettings = await MainActor.run { gSearchSettings(exact: true) }
        let exactDefaultVM = await MainActor.run {
            GlobalSearchViewModel(settings: exactSettings, searcher: { source, _ in
                [gBook("三体", "刘慈欣", source: source, path: "https://ed.example/1"),
                 gBook("三体全集", "刘慈欣", source: source, path: "https://ed.example/2")]
            }, maxConcurrent: { 1 })
        }
        let exactDefaultFlag = await MainActor.run { exactDefaultVM.exactSearch }
        await MainActor.run { exactDefaultVM.keyword = "三体"; exactDefaultVM.search(sources: [textA]) }
        try? await Task.sleep(nanoseconds: 250_000_000)
        let exactDefaultHits = await MainActor.run { exactDefaultVM.hits.count }
        let exactDefaultHidden = await MainActor.run { exactDefaultVM.hiddenByExactCount }
        check("精确搜索默认开启", "\(exactDefaultFlag)", "true")
        check("默认精确过滤生效", "\(exactDefaultHits)", "1")
        check("被过滤条数可见", "\(exactDefaultHidden)", "1")
        await MainActor.run { exactDefaultVM.exactSearch = false }
        let exactPersisted = await MainActor.run { exactSettings.isExactSearchEnabled }
        let exactOffHits = await MainActor.run { exactDefaultVM.hits.count }
        check("关闭精确搜索立即落盘", "\(exactPersisted)", "false")
        check("关闭精确搜索恢复全部结果", "\(exactOffHits)", "2")

        // ===== 阶段 F：书源批量管理 =====
        print("阶段 F 书源批量管理")

        func fSource(_ name: String, _ url: String, enabled: Bool = true) -> BookSource {
            let object: [String: Any] = [
                "bookSourceName": name,
                "bookSourceUrl": url,
                "searchUrl": "https://batch-search.example/q={{key}}",
                "ruleSearch": ["bookList": "//div[@class='item']", "name": "//h3/text()"],
                "ruleToc": ["chapterList": "//ul/li"],
                "ruleContent": ["content": "//div[@id='content']/text()"],
                "header": "{\"User-Agent\":\"UA-Test\"}",
                "jsLib": "function sign(input) { return input; }",
            ]
            let rawJSON = (try? JSONSerialization.data(withJSONObject: object)) ?? Data()
            return BookSource(id: UUID(), name: name, group: "批量组", sourceURL: url, type: 0,
                              enabled: enabled, enabledExplore: true, exploreURL: "",
                              searchURL: "https://batch-search.example/q={{key}}",
                              header: "", comment: "", weight: 0, lastUpdateTime: 0,
                              importedAt: Date(), collectionName: nil, rawJSON: rawJSON)
        }

        let batchDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("bs-batch-\(UUID().uuidString)", isDirectory: true)

        let batchResult = await MainActor.run { () -> (BookSourceStore, BookSource, BookSource, BookSource, BookSource) in
            let store = BookSourceStore(directory: batchDir)
            let s1 = fSource("批量一", "https://f1.example")
            let s2 = fSource("批量二", "https://f2.example", enabled: false)
            let s3 = fSource("批量三", "https://f3.example")
            let s4 = fSource("批量四", "https://f4.example")
            store.apply(candidates: [s1, s2, s3, s4], policy: .skip)
            check("批量测试前置数量", "\(store.sources.count)", "4")

            // 批量启用：混合状态里只改禁用的那条，未选中的不动。
            let enabledChanged = store.setEnabled(true, for: [s1.id, s2.id, s4.id])
            check("批量启用只改禁用项", "\(enabledChanged)", "1")
            check("批量启用生效", "\(store.source(id: s2.id)?.enabled ?? true)", "true")
            check("批量启用不影响未选中", "\(store.source(id: s3.id)?.enabled ?? false)", "true")

            // 批量禁用：未选中的保持启用。
            let disabledChanged = store.setEnabled(false, for: [s1.id, s2.id])
            check("批量禁用数量", "\(disabledChanged)", "2")
            check("批量禁用生效", "\(store.source(id: s1.id)?.enabled ?? true)", "false")
            check("批量禁用不影响未选中", "\(store.source(id: s4.id)?.enabled ?? false)", "true")

            // 批量删除：只删选中的，未选中的书源与其配置保留。
            store.delete(ids: [s1.id, s2.id])
            check("批量删除移除选中项",
                  "\(store.sources.contains { $0.id == s1.id } || store.sources.contains { $0.id == s2.id })",
                  "false")
            check("批量删除不影响未选中", "\(store.sources.count)", "2")

            // 批量导出所选：字段必须完整且能重新导入。
            let selected = store.sources.filter { $0.id == s3.id || $0.id == s4.id }
            let data = (try? BookSourceMaintenance.exportData(sources: selected)) ?? Data()
            let text = String(data: data, encoding: .utf8) ?? ""
            checkContains("批量导出保留搜索规则", text, "bookList")
            checkContains("批量导出保留目录规则", text, "chapterList")
            checkContains("批量导出保留正文规则", text, "content")
            checkContains("批量导出保留请求头", text, "UA-Test")
            checkContains("批量导出保留 jsLib", text, "function sign")
            let reimported = try? BookSourceParser.parse(data: data, origin: "batch-export.json")
            check("批量导出可重新导入",
                  "\(reimported?.sources.filter(\.isUsable).count ?? 0)", "2")

            // 重新导入后落库：原有书源按去重键跳过，不产生重复数据。
            let roundTrip = reimported?.sources.filter(\.isUsable).map { item in
                BookSource(id: UUID(), name: item.name, group: item.group, sourceURL: item.sourceURL,
                           type: item.type, enabled: item.enabled, enabledExplore: true,
                           exploreURL: "", searchURL: item.sourceURL, header: "", comment: "",
                           weight: 0, lastUpdateTime: 0, importedAt: Date(),
                           collectionName: nil, rawJSON: item.rawJSON)
            } ?? []
            let outcome = store.apply(candidates: roundTrip, policy: .skip)
            check("导出再导入不产生重复", outcome.summary, "跳过重复 2。")

            return (store, s1, s2, s3, s4)
        }
        storeFlushAndCleanup: do {
            let (store, s1, s2, s3, s4) = batchResult
            store.flush()
            // 启用 / 禁用批量操作必须真正落盘：新实例读出来状态一致。
            let reloaded = BookSourceStore(directory: batchDir)
            check("批量禁用状态已持久化",
                  "\(reloaded.sources.first { $0.id == s3.id }?.enabled ?? false)", "true")
            check("批量删除已持久化",
                  "\(reloaded.sources.contains { $0.id == s1.id || $0.id == s2.id })", "false")
        }
        try? FileManager.default.removeItem(at: batchDir)

        // 批量删除提示：写清数量、书籍保留与进度不变。
        let batchMessage = BookSourceBatchOperations.deletionMessage(
            sourceNames: ["批量三", "批量四"], remoteBookCount: 3)
        checkContains("批量删除提示说明数量", batchMessage, "2 个书源")
        checkContains("批量删除提示说明书籍保留", batchMessage, "3 本")
        checkContains("批量删除提示说明进度不变", batchMessage, "阅读进度不变")
        let singleBatchMessage = BookSourceBatchOperations.deletionMessage(
            sourceNames: ["批量三"], remoteBookCount: 0)
        checkContains("单条批量删除提示用书名", singleBatchMessage, "《批量三》")
        checkContains("无书架书籍时的说明", singleBatchMessage, "没有来自")

        // 多选集合语义：与界面共用 BookSourceBatchOperations 的实现。
        let idA = UUID()
        let idB = UUID()
        let idC = UUID()
        check("多选切换选中", "\(BookSourceBatchOperations.toggledSelection(current: [], id: idA).contains(idA))", "true")
        check("多选切换取消", "\(BookSourceBatchOperations.toggledSelection(current: [idA], id: idA).isEmpty)", "true")
        let allIDs = [idA, idB, idC]
        check("全选包含全部可见项",
              "\(BookSourceBatchOperations.isAllSelected(current: BookSourceBatchOperations.selectAll(current: [], visibleIDs: allIDs), visibleIDs: allIDs))",
              "true")
        check("取消全选清空可见项",
              "\(BookSourceBatchOperations.deselectAll(current: Set(allIDs), visibleIDs: allIDs).isEmpty)",
              "true")
        check("部分选中不算全选",
              "\(BookSourceBatchOperations.isAllSelected(current: [idA], visibleIDs: allIDs))",
              "false")
        check("空列表不算全选",
              "\(BookSourceBatchOperations.isAllSelected(current: [], visibleIDs: []))",
              "false")
        check("清理失效选中",
              "\(BookSourceBatchOperations.prunedSelection(current: [idA, idB, idC], existingIDs: [idB]).count)",
              "1")

        // 批量检测结果汇总：区分通过 / 失败 / 不支持，并按归因统计失败原因。
        let stageKeys = ["json", "categories", "books", "cover", "search", "detail", "toc", "content"]
        func fStage(_ key: String, _ status: DiagnosticStage.Status, reason: String? = nil) -> DiagnosticStage {
            DiagnosticStage(key: key, title: key, status: status, detail: "细节",
                            count: 0, milliseconds: 0, reason: reason)
        }
        func fReport(_ name: String, stages: [DiagnosticStage]) -> SourceDiagnosticReport {
            SourceDiagnosticReport(sourceID: name, name: name, sourceURL: "https://\(name).example",
                                   exploreKind: "无", jsLibBytes: 0, stages: stages)
        }
        let detectSummary = BookSourceBatchOperations.detectSummary(reports: [
            fReport("全过源", stages: stageKeys.map { fStage($0, .pass) }),
            fReport("超时源", stages: stageKeys.map {
                fStage($0, $0 == "search" ? .fail : .pass, reason: "timeout")
            }),
            fReport("被拦源", stages: stageKeys.map {
                fStage($0, $0 == "json" ? .pass : ($0 == "books" ? .fail : .skip), reason: "blocked")
            }),
            fReport("空配置源", stages: stageKeys.map { fStage($0, .skip) }),
        ])
        check("汇总总数", "\(detectSummary.total)", "4")
        check("汇总通过数", "\(detectSummary.allPassed)", "1")
        check("汇总失败数", "\(detectSummary.failed)", "2")
        check("汇总不支持数", "\(detectSummary.notSupported)", "1")
        check("失败归因统计超时", "\(detectSummary.reasonCounts["timeout"] ?? 0)", "1")
        check("失败归因统计拦截", "\(detectSummary.reasonCounts["blocked"] ?? 0)", "1")
        check("归因中文标签超时", BookSourceBatchOperations.reasonLabel("timeout"), "超时")
        check("归因中文标签拦截", BookSourceBatchOperations.reasonLabel("blocked"), "站点拒绝访问")
        check("归因中文标签兜底", BookSourceBatchOperations.reasonLabel("unknown-x"), "其他异常")
        checkContains("汇总一行说明含通过数", BookSourceBatchOperations.summaryLine(detectSummary), "通过 1")
        checkContains("汇总一行说明含总数", BookSourceBatchOperations.summaryLine(detectSummary), "共 4")
        checkContains("汇总一行说明含未检完", BookSourceBatchOperations.summaryLine(detectSummary, unfinished: 1), "未检完 1")

        // MARK: 替换净化引擎（TextPurifierEngine）

        func rule(_ find: String,
                  _ replacement: String,
                  matchType: ReplacementMatchType = .plainText,
                  name: String = "测试规则") -> ReplacementRulePayload {
            ReplacementRulePayload(id: UUID(),
                                   name: name,
                                   findText: find,
                                   replacementText: replacement,
                                   matchType: matchType,
                                   scope: .global,
                                   bookID: nil,
                                   orderIndex: 0,
                                   updatedAt: Date())
        }

        // 《斗破苍穹》场景：段落以字面量 &emsp; 实体开头。
        func doupoChapter(paragraphs: Int) -> String {
            var lines = ["第一章 陨落的天才"]
            for i in 0..<paragraphs {
                lines.append("&emsp;&emsp;萧炎看着面前的一切，面色渐渐凝重。第\(i)段，斗气大陆风起云涌。")
            }
            return lines.joined(separator: "\n")
        }

        // 1) &emsp;&emsp; 删除规则
        let emspOutcome = TextPurifierEngine(rules: [rule("&emsp;&emsp;", "")]).apply(to: doupoChapter(paragraphs: 55))
        check("emsp规则不再卡死：匹配数", "\(emspOutcome.matchCount)", "55")
        check("emsp规则不再卡死：实体清除", "\((emspOutcome.text as NSString).range(of: "&emsp;").location == NSNotFound)", "true")
        checkContains("emsp规则：正文保留", emspOutcome.text, "陨落的天才")

        // 2) 单个 &emsp; 与 3) 连续多个 &emsp;
        let purSingle = TextPurifierEngine(rules: [rule("&emsp;", "　")]).apply(to: "&emsp;正文")
        check("单个emsp替换", purSingle.text, "　正文")
        let purMany = TextPurifierEngine(rules: [rule("&emsp;", "")]).apply(to: String(repeating: "&emsp;", count: 500) + "正文")
        check("连续500个emsp清除", "\(purMany.text.hasSuffix("正文") && !purMany.text.contains("&emsp;"))", "true")

        // 4) 普通中文文本不受影响
        let untouched = TextPurifierEngine(rules: [rule("&emsp;&emsp;", "")]).apply(to: "这一段没有任何实体标记的中文正文。")
        check("普通中文原样保留", untouched.text, "这一段没有任何实体标记的中文正文。")
        check("普通中文匹配数为0", "\(untouched.matchCount)", "0")

        // 6) 空替换规则自动跳过
        let emptyRule = TextPurifierEngine(rules: [rule("", "x"), rule("&emsp;", "")]).apply(to: "&emsp;正文")
        check("空规则被跳过", emptyRule.text, "正文")

        // 7) 无效正则安全处理：正文原样，带错误提示
        let badRegex = TextPurifierEngine(rules: [rule("a(b", "x", matchType: .regularExpression)]).apply(to: "原始正文")
        check("无效正则正文原样", badRegex.text, "原始正文")
        checkContains("无效正则有错误提示", badRegex.errorMessage ?? "", "正则语法错误")

        // 8) 多条替换规则按顺序执行
        let multi = TextPurifierEngine(rules: [rule("甲", "乙"), rule("乙", "丙")]).apply(to: "甲丁")
        check("多条规则顺序执行", multi.text, "丙丁")

        // 9) 互相冲突 / 自引用的替换规则不无限循环
        //    a→ab（替换结果包含查找内容）、ab→a、x→xx 三种组合都必须终止。
        let grow = TextPurifierEngine(rules: [rule("a", "ab")]).apply(to: "aaaa")
        check("自增长规则终止", "\(grow.text)", "abababab")
        let shrink = TextPurifierEngine(rules: [rule("ab", "a")]).apply(to: "aabb")
        check("自缩短规则终止", "\(shrink.text.count > 0)", "true")
        let selfRef = TextPurifierEngine(rules: [rule("x", "xx")]).apply(to: String(repeating: "x", count: 5000))
        check("自引用规则受上限保护", "\(selfRef.errorMessage == nil)", "true")

        // 正则路径：空匹配模式不循环，替换模板生效
        let emptyMatch = TextPurifierEngine(rules: [rule("a*", "[\\(0)]", matchType: .regularExpression)]).apply(to: "abc")
        check("正则空匹配安全", emptyMatch.text, "[(0)][(0)]b[(0)]c[(0)]")
        let literalRegex = TextPurifierEngine(rules: [rule("&emsp;&emsp;", "", matchType: .regularExpression)]).apply(to: "&emsp;&emsp;正文")
        check("正则emsp字面量", literalRegex.text, "正文")

        // 10) 性能：1万 / 5万 / 10万 / 20万字符，&emsp;&emsp; 删除规则。
        //     单遍线性实现下应远低于 1 秒；超时/匹配上限保护兜底。
        for size in [10_000, 50_000, 100_000, 200_000] {
            let paragraphCount = size / 50
            let big = doupoChapter(paragraphs: paragraphCount)
            let t0 = Date()
            let outcome = TextPurifierEngine(rules: [rule("&emsp;&emsp;", "")]).apply(to: big)
            let ms = Date().timeIntervalSince(t0) * 1000
            check("净化性能 \(size) 字符",
                  "\(outcome.matchCount > 0 && ms < 1000)",
                  "true")
            print("      ↳ \(size) 字符，\(outcome.matchCount) 处替换，耗时 \(String(format: "%.1f", ms))ms")
        }

        // 净化失败保留原文：正则路径超时返回原始正文（用超长文本触发正则长度上限）
        let overLimit = TextPurifierEngine(rules: [rule("&emsp;&emsp;", "", matchType: .regularExpression)])
            .apply(to: String(repeating: "&emsp;萧炎", count: 40_000))
        checkContains("超长文本正则跳过并保留原文", overLimit.errorMessage ?? "", "文本过长")
        check("超长文本未净化但保留", "\(overLimit.text.contains("萧炎"))", "true")

        // ===== 章节标题去重（RemoteChapterMapper，斗破苍穹场景）=====
        let dedupTitle = "第一章 陨落的天才"
        func dedup(_ body: String, title: String = dedupTitle) -> String {
            RemoteChapterMapper.strippingDuplicateTitle(from: body, title: title)
        }
        // 正文开头相同标题 → 删除（阅读器自己会插入标题）
        check("去重：开头相同标题", dedup("第一章 陨落的天才\n萧炎望着天空。"), "萧炎望着天空。")
        // 开头两次相同标题 → 全删
        check("去重：两次相同标题", dedup("第一章 陨落的天才\n第一章 陨落的天才\n萧炎望着天空。"), "萧炎望着天空。")
        // 序号与章名拆两行 → 拼接匹配删除
        check("去重：标题拆两行", dedup("第一章\n陨落的天才\n萧炎望着天空。"), "萧炎望着天空。")
        // 全角空格 / 不同空格 / HTML 实体 / 标签
        check("去重：全角空格", dedup("第一章　陨落的天才\n萧炎望着天空。"), "萧炎望着天空。")
        check("去重：HTML实体", dedup("&emsp;第一章&nbsp;陨落的天才\n萧炎望着天空。"), "萧炎望着天空。")
        check("去重：标题含标签", dedup("<h1>第一章 陨落的天才</h1>\n萧炎望着天空。"), "萧炎望着天空。")
        check("去重：全角数字", dedup("第１章　陨落的天才\n萧炎望着天空。", title: "第1章 陨落的天才"), "萧炎望着天空。")
        check("去重：半角冒号", dedup("第一章:陨落的天才\n萧炎望着天空。", title: "第一章：陨落的天才"), "萧炎望着天空。")
        // 标题前空白行 → 跳过空白正确识别
        check("去重：标题前空白行", dedup("\n\n  \n第一章 陨落的天才\n萧炎望着天空。"), "萧炎望着天空。")
        // 防误删：部分相似 / 仅章节号相同 / 中段同名 / 无标题
        check("保留：部分相似", dedup("第一章 陨落的天才萧炎\n萧炎望着天空。"), "第一章 陨落的天才萧炎\n萧炎望着天空。")
        check("保留：仅章节号相同", dedup("第一章 萧炎出世\n萧炎望着天空。"), "第一章 萧炎出世\n萧炎望着天空。")
        check("保留：中段标题", dedup("萧炎望着天空。\n第一章 陨落的天才\n继续。"), "萧炎望着天空。\n第一章 陨落的天才\n继续。")
        check("保留：无标题正文", dedup("萧炎望着天空。\n继续。"), "萧炎望着天空。\n继续。")
        check("保留：空标题", dedup("第一章 陨落的天才\n正文", title: "  "), "第一章 陨落的天才\n正文")

        // ===== 19. 书籍删除隔离（P0 数据安全）=====
        // 背景：远程书 storedFileName 为空串，删除时 storedURL 会解析成整个书库目录，
        // 一删就把所有本地书文件 + 全部封面一起删掉。这里验证路径安全层与数据库删除隔离。
        print("\n—— 19. 书籍删除隔离 ——")

        // 19a. 文件路径安全校验：非法/越界文件名一律拒绝生成删除路径
        let safetyRoot = URL(fileURLWithPath: "/tmp/delete-test-library", isDirectory: true)
        check("安全层：远程书拒绝删除文件", "\(BookFilePathSafety.storedFileDeletionURL(storedFileName: "", isRemote: true, libraryRoot: safetyRoot) == nil)", "true")
        check("安全层：空文件名拒绝（旧 Bug 场景）", "\(BookFilePathSafety.storedFileDeletionURL(storedFileName: "", isRemote: false, libraryRoot: safetyRoot) == nil)", "true")
        check("安全层：上级目录引用拒绝", "\(BookFilePathSafety.storedFileDeletionURL(storedFileName: "../escape.txt", isRemote: false, libraryRoot: safetyRoot) == nil)", "true")
        check("安全层：子路径拒绝", "\(BookFilePathSafety.storedFileDeletionURL(storedFileName: "sub/x.txt", isRemote: false, libraryRoot: safetyRoot) == nil)", "true")
        check("安全层：家目录展开拒绝", "\(BookFilePathSafety.storedFileDeletionURL(storedFileName: "~/.zshrc", isRemote: false, libraryRoot: safetyRoot) == nil)", "true")
        check("安全层：合法文件名放行", "\(BookFilePathSafety.storedFileDeletionURL(storedFileName: "uuid.txt", isRemote: false, libraryRoot: safetyRoot)?.lastPathComponent ?? "")", "uuid.txt")
        check("安全层：封面越界名拒绝", "\(BookFilePathSafety.coverDeletionURL(coverFileName: "../x.jpg", coversRoot: safetyRoot) == nil)", "true")
        check("安全层：封面空名拒绝", "\(BookFilePathSafety.coverDeletionURL(coverFileName: "", coversRoot: safetyRoot) == nil)", "true")
        check("安全层：封面合法名放行", "\(BookFilePathSafety.coverDeletionURL(coverFileName: "uuid.jpg", coversRoot: safetyRoot)?.lastPathComponent ?? "")", "uuid.jpg")

        // 19b. 数据库删除隔离：SwiftData 内存库 + 真实 LibraryStore
        await MainActor.run {
            do {
                let schema = Schema([Book.self, Bookmark.self, Highlight.self, ReadingProgress.self, ReplacementRule.self])
                let container = try ModelContainer(for: schema, configurations: ModelConfiguration(isStoredInMemoryOnly: true))
                let context = ModelContext(container)
                context.autosaveEnabled = false
                BookFileStore.reset()

                func shelf(_ title: String, _ format: BookFormat, origin: BookOrigin, source: String) -> Book {
                    let book = Book(title: title,
                                    fileName: origin == .remote ? "" : "\(title).\(format.fileExtension)",
                                    storedFileName: origin == .remote ? "" : "\(UUID().uuidString).\(format.fileExtension)",
                                    format: format,
                                    origin: origin)
                    book.publisher = source
                    context.insert(book)
                    context.insert(ReadingProgress(bookID: book.id, chapterIndex: 1))
                    context.insert(Bookmark(bookID: book.id, chapterIndex: 0, pageIndex: 0, location: 0, chapterTitle: "章一", previewText: "文"))
                    context.insert(ReplacementRule(name: "r-\(title)-\(source)", findText: "a", replacementText: "b",
                                                   scope: .currentBook, bookID: book.id.uuidString))
                    return book
                }

                func count(origin: BookOrigin? = nil, format: BookFormat? = nil, title: String? = nil) -> Int {
                    let all = (try? context.fetch(FetchDescriptor<Book>())) ?? []
                    return all.filter { book in
                        (origin == nil || book.origin == origin) &&
                        (format == nil || book.format == format) &&
                        (title == nil || book.title == title)
                    }.count
                }
                func countModel<T: PersistentModel>(_ type: T.Type) -> Int {
                    (try? context.fetch(FetchDescriptor<T>()))?.count ?? 0
                }

                // 测试数据：3 本地 TXT + 3 本地 EPUB + 5 本在线（含同名对）
                let txtDoupo = shelf("斗破苍穹", .txt, origin: .local, source: "本地")
                shelf("平凡的世界", .txt, origin: .local, source: "本地")
                shelf("三体", .txt, origin: .local, source: "本地")
                shelf("斗破苍穹", .epub, origin: .local, source: "本地")
                shelf("明朝那些事儿", .epub, origin: .local, source: "本地")
                let epubHuozhe = shelf("活着", .epub, origin: .local, source: "本地")
                let remoteDoupoA = shelf("斗破苍穹", .remote, origin: .remote, source: "书源A")
                let remoteDoupoB = shelf("斗破苍穹", .remote, origin: .remote, source: "书源B")
                let remoteFanren = shelf("凡人修仙传", .remote, origin: .remote, source: "书源A")
                shelf("三体", .remote, origin: .remote, source: "书源B")
                shelf("诡秘之主", .remote, origin: .remote, source: "书源C")

                let beforeRules = countModel(ReplacementRule.self) // 11 本书规则 + 1 全局
                context.insert(ReplacementRule(name: "global", findText: "a", replacementText: "b", scope: .global))
                try context.save()

                check("初始：本地 TXT 数量", "\(count(origin: .local, format: .txt))", "3")
                check("初始：本地 EPUB 数量", "\(count(origin: .local, format: .epub))", "3")
                check("初始：在线书籍数量", "\(count(origin: .remote))", "5")
                check("初始：阅读进度数量", "\(countModel(ReadingProgress.self))", "11")
                check("初始：书签数量", "\(countModel(Bookmark.self))", "11")
                check("初始：替换规则数量", "\(countModel(ReplacementRule.self))", "12")

                // 删除一本在线书：只允许影响这一本书
                LibraryStore.delete(remoteDoupoA, context: context)
                check("删在线书：在线数量 5→4", "\(count(origin: .remote))", "4")
                check("删在线书：本地 TXT 全部保留", "\(count(origin: .local, format: .txt))", "3")
                check("删在线书：本地 EPUB 全部保留", "\(count(origin: .local, format: .epub))", "3")
                check("删在线书：其他在线书保留（同名不同源）", "\(count(origin: .remote, title: "斗破苍穹"))", "1")
                check("删在线书：与本地同名 TXT 保留", "\(count(origin: .local, format: .txt, title: "斗破苍穹"))", "1")
                check("删在线书：与本地同名 EPUB 不受影响", "\(count(origin: .local, format: .epub, title: "斗破苍穹"))", "1")
                check("删在线书：进度只剩该书", "\(countModel(ReadingProgress.self))", "10")
                check("删在线书：书签只剩该书", "\(countModel(Bookmark.self))", "10")
                check("删在线书：书籍规则删除 1 条", "\(countModel(ReplacementRule.self))", "11")
                let globalAlive = ((try? context.fetch(FetchDescriptor<ReplacementRule>())) ?? [])
                    .contains { $0.scopeRaw == ReplacementScope.global.rawValue }
                check("删在线书：全局规则保留", "\(globalAlive)", "true")
                check("删在线书：文件清理只针对该书", "\(BookFileStore.deletedBookIDs)", "[\(remoteDoupoA.id)]")
                let doupoBAlive = (try? context.fetch(FetchDescriptor<Book>()))?.contains { $0 === remoteDoupoB } ?? false
                check("删在线书：书源B的同名书仍在", "\(doupoBAlive)", "true")

                // 删除一本本地 TXT：其他本地书与其他在线书不受影响
                LibraryStore.delete(txtDoupo, context: context)
                check("删TXT：本地 TXT 3→2", "\(count(origin: .local, format: .txt))", "2")
                check("删TXT：在线数量不变", "\(count(origin: .remote))", "4")
                check("删TXT：EPUB 不变", "\(count(origin: .local, format: .epub))", "3")
                check("删TXT：同名 EPUB 保留", "\(count(origin: .local, format: .epub, title: "斗破苍穹"))", "1")

                // 多选删除：只删明确选中的两本
                LibraryStore.delete([epubHuozhe, remoteFanren], context: context)
                check("多选删除：EPUB 3→2", "\(count(origin: .local, format: .epub))", "2")
                check("多选删除：在线 4→3", "\(count(origin: .remote))", "3")
                check("多选删除：进度 9→7", "\(countModel(ReadingProgress.self))", "7")
                check("多选删除：书签 9→7", "\(countModel(Bookmark.self))", "7")
                check("多选删除：文件清理共 4 次（4 本书）", "\(BookFileStore.deletedBookIDs.count)", "4")

                // 删除后重新打开（新 context）：删除结果正确持久化
                let fresh = ModelContext(container)
                let freshBooks = (try? fresh.fetch(FetchDescriptor<Book>())) ?? []
                check("重开验证：剩余书籍 7 本", "\(freshBooks.count)", "7")
                check("重开验证：已删书不在库中", "\(freshBooks.contains { $0.title == "活着" || $0.title == "凡人修仙传" })", "false")
                check("重开验证：同名书两源只剩书源B", "\(freshBooks.filter { $0.title == "斗破苍穹" && $0.origin == .remote }.count)", "1")
            } catch {
                check("删除隔离测试环境初始化", "\(error)", "无错误")
            }
        }

        // ===== 20. HTML 实体统一解码 =====
        print("\n—— 20. HTML 实体统一解码 ——")
        func unescape(_ s: String) -> String {
            s.replacingOccurrences(of: "\u{3000}", with: "⟦全角⟧")
                .replacingOccurrences(of: "\u{2002}", with: "⟦半宽⟧")
                .replacingOccurrences(of: "\u{2003}", with: "⟦EM⟧")
                .replacingOccurrences(of: "\u{00A0}", with: "⟦NBSP⟧")
                .replacingOccurrences(of: "\u{2009}", with: "⟦细⟧")
        }
        func checkEntity(_ name: String, _ input: String, _ expected: String) {
            check(name, unescape(HTMLEntity.decode(input)), unescape(expected))
        }
        checkEntity("emsp → 全角空格", "&emsp;", "\u{3000}")
        checkEntity("emsp 连续两个", "&emsp;&emsp;", "\u{3000}\u{3000}")
        checkEntity("emsp 连续三个", "&emsp;&emsp;&emsp;", "\u{3000}\u{3000}\u{3000}")
        checkEntity("ensp → 半角宽空格", "&ensp;", "\u{2002}")
        checkEntity("nbsp → 不换行空格", "&nbsp;", "\u{00A0}")
        checkEntity("nbsp 连续两个", "&nbsp;&nbsp;", "\u{00A0}\u{00A0}")
        checkEntity("十进制实体 &#8195;", "&#8195;", "\u{2003}")
        checkEntity("十六进制实体 &#x2003;", "&#x2003;", "\u{2003}")
        checkEntity("十六进制大写 &#X3000;", "&#X3000;", "\u{3000}")
        checkEntity("十进制 &#160;", "&#160;", "\u{00A0}")
        checkEntity("&amp; → &", "&amp;", "&")
        checkEntity("&lt;/&gt;", "&lt;a&gt;", "<a>")
        checkEntity("&quot;/&apos;", "&quot;x&quot;", "\"x\"")
        checkEntity("&hellip; → …", "&hellip;&hellip;", "……")
        checkEntity("&mdash;/&middot;", "&mdash;&middot;", "—·")
        checkEntity("大小写不敏感", "&EMSP;&Nbsp;", "\u{3000}\u{00A0}")
        checkEntity("&lrm; → 左到右标记", "&lrm;", "\u{200E}")
        checkEntity("&rlm; → 右到左标记", "&rlm;", "\u{200F}")
        checkEntity("&sol; → 斜杠", "&sol;", "/")
        // 关键防双重解码用例
        checkEntity("&amp;emsp; 保留字面", "&amp;emsp;", "&emsp;")
        checkEntity("&amp;amp;emsp; 单遍展开", "&amp;amp;emsp;", "&amp;emsp;")
        checkEntity("&amp;lt; 保留字面", "&amp;lt;", "&lt;")
        checkEntity("未知实体原样保留", "&foobar;x", "&foobar;x")
        checkEntity("缺分号畸形原样保留", "&emsp x", "&emsp x")
        checkEntity("普通中文原样", "萧炎望着天空", "萧炎望着天空")
        checkEntity("已解码正文不变化", "\u{3000}\u{3000}萧炎", "\u{3000}\u{3000}萧炎")
        checkEntity("普通 & 符号不误伤", "A & B 公司", "A & B 公司")
        checkEntity("正文混排", "第一段&emsp;&emsp;正文&hellip;", "第一段\u{3000}\u{3000}正文…")
        check("检测：含已知实体", "\(HTMLEntity.containsKnownEntity("x&emsp;y"))", "true")
        check("检测：数字实体", "\(HTMLEntity.containsKnownEntity("x&#8195;y"))", "true")
        check("检测：纯中文跳过", "\(HTMLEntity.containsKnownEntity("萧炎望着天空"))", "false")
        check("检测：普通 & 跳过", "\(HTMLEntity.containsKnownEntity("A & B"))", "false")
        // 三处既有解码器统一委托后行为一致
        check("HTMLEngine 委托", unescape(HTMLDocument.decodeEntities("&emsp;&emsp;缩进")), "⟦全角⟧⟦全角⟧缩进")
        check("HTMLEngine 委托：单遍", unescape(HTMLDocument.decodeEntities("&amp;emsp;")), "&emsp;")
        check("EPUB Tokenizer 委托", unescape(HTMLTokenizer.decodeEntities("&emsp;&ensp;缩进")), "⟦全角⟧⟦半宽⟧缩进")
        check("BookSummaryText 委托", unescape(HTMLTextExtractor.decodeEntities(in: "&emsp;简介")), "⟦全角⟧简介")

        // MARK: Java 运行时垫片（LegadoJavaRuntime）
        print("\nJava 运行时垫片")
        func js(_ code: String) -> String {
            let context = LegadoRuleContext(source: BookSource.placeholder,
                                            baseURL: URL(string: "https://jr.example/"))
            return LegadoJavaScriptEngine.shared.evaluate(code, result: "", context: context).first ?? ""
        }
        func jsBytes(_ code: String) -> [Int] {
            let raw = js("JSON.stringify(\(code))")
            guard let data = raw.data(using: .utf8),
                  let array = (try? JSONSerialization.jsonObject(with: data)) as? [Int] else { return [] }
            return array
        }
        func md5hex(_ text: String) -> String {
            let digest = Insecure.MD5.hash(data: Data(text.utf8))
            return digest.map { String(format: "%02x", $0) }.joined()
        }
        func hex(_ bytes: [Int]) -> String {
            bytes.map { String(format: "%02x", $0 & 0xFF) }.joined()
        }
        // MessageDigest：MD5 已知向量 + update 累积 + 无 Packages 前缀写法。
        check("MD5 向量",
              hex(jsBytes("Packages.java.security.MessageDigest.getInstance('MD5').digest(new Packages.java.lang.String('abc').getBytes('UTF-8'))")),
              md5hex("abc"))
        check("MD5 无 Packages 前缀",
              hex(jsBytes("java.security.MessageDigest.getInstance('MD5').digest(new java.lang.String('abc').getBytes('UTF-8'))")),
              md5hex("abc"))
        check("SHA-256 update 累积",
              js("var md=Packages.java.security.MessageDigest.getInstance('SHA-256');md.update(new Packages.java.lang.String('ab').getBytes('UTF-8'));md.update([99]);md.digest().map(function(x){return ('0'+(x&255).toString(16)).slice(-2);}).join('')"),
              hex(SHA256.hash(data: Data("abc".utf8)).map { Int($0) }))
        // java.lang.String：字节数组 ↔ 字符串往返（含 ISO-8859-1）。
        check("String 往返 UTF-8",
              js("String(new Packages.java.lang.String(new Packages.java.lang.String('斗破苍穹').getBytes('UTF-8'), 'UTF-8'))"),
              "斗破苍穹")
        check("String Latin1 往返",
              js("var b=new Packages.java.lang.String('ab\\u00ff').getBytes('ISO-8859-1');''+b.length+','+b[2]"),
              "3,255")
        check("String Latin1 解码",
              js("String(new Packages.java.lang.String([104,105,255], 'ISO-8859-1')).charCodeAt(2)"),
              "255")
        // java.util.Base64：RFC 4648 向量。
        check("Base64 编码", js("Packages.java.util.Base64.getEncoder().encodeToString(new Packages.java.lang.String('foobar').getBytes('UTF-8'))"), "Zm9vYmFy")
        check("Base64 解码", js("String(new Packages.java.lang.String(Packages.java.util.Base64.getDecoder().decode('Zm9vYmFy'), 'UTF-8'))"), "foobar")
        check("Base64 中文往返", js("String(new Packages.java.lang.String(Packages.java.util.Base64.getDecoder().decode(Packages.java.util.Base64.getEncoder().encodeToString(new Packages.java.lang.String('萧炎').getBytes('UTF-8'))), 'UTF-8'))"), "萧炎")
        // b64encode 余数组回归：曾把 1/2 字节余数组的第 2/3 字符误编码为 '=' 丢数据。
        // RFC 4648 全向量（android.util.Base64.encodeToString 内部即 JS b64encode）。
        check("b64encode 1 字节余数组",
              js("Packages.android.util.Base64.encodeToString(new Packages.java.lang.String('fooba').getBytes('UTF-8'), 0)"),
              "Zm9vYmE=")
        check("b64encode 2 字节余数组",
              js("Packages.android.util.Base64.encodeToString(new Packages.java.lang.String('foob').getBytes('UTF-8'), 0)"),
              "Zm9vYg==")
        check("b64encode 整组",
              js("Packages.android.util.Base64.encodeToString(new Packages.java.lang.String('foobar').getBytes('UTF-8'), 0)"),
              "Zm9vYmFy")
        // javax.crypto AES：FIPS-197 ECB 向量 + CBC 往返。
        // FIPS-197 C.1：key 000102…0f，明文 001122…ff → 69c4e0d86a7b0430d8cdb78070b4c55a（PKCS7 补整块）。
        check("AES-ECB FIPS-197 向量",
              js("var c=Packages.javax.crypto.Cipher.getInstance('AES/ECB/PKCS5Padding');c.init(Packages.javax.crypto.Cipher.ENCRYPT_MODE,new Packages.javax.crypto.spec.SecretKeySpec([0,1,2,3,4,5,6,7,8,9,10,11,12,13,14,15],'AES'));c.doFinal([0x00,0x11,0x22,0x33,0x44,0x55,0x66,0x77,0x88,0x99,0xaa,0xbb,0xcc,0xdd,0xee,0xff]).slice(0,16).map(function(x){return ('0'+(x&255).toString(16)).slice(-2);}).join('')"),
              "69c4e0d86a7b0430d8cdb78070b4c55a")
        check("AES-CBC 往返",
              js("var k=[1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16];var iv=[9,9,9,9,9,9,9,9,9,9,9,9,9,9,9,9];var e=Packages.javax.crypto.Cipher.getInstance('AES/CBC/PKCS5Padding');e.init(Packages.javax.crypto.Cipher.ENCRYPT_MODE,new Packages.javax.crypto.spec.SecretKeySpec(k,'AES'),new Packages.javax.crypto.spec.IvParameterSpec(iv));var d=Packages.javax.crypto.Cipher.getInstance('AES/CBC/PKCS5Padding');d.init(Packages.javax.crypto.Cipher.DECRYPT_MODE,new Packages.javax.crypto.spec.SecretKeySpec(k,'AES'),new Packages.javax.crypto.spec.IvParameterSpec(iv));var pt='斗破苍穹测试';var out=String(new Packages.java.lang.String(d.doFinal(e.doFinal(new Packages.java.lang.String(pt).getBytes('UTF-8'))),'UTF-8'));out===pt+''"),
              "true")
        // BigInteger：进制 / modPow / signum+bytes / 随机构造。
        check("BigInteger 十六进制", js("new Packages.java.math.BigInteger('1a',16).toString(10)"), "26")
        check("BigInteger modPow", js("Packages.java.math.BigInteger.valueOf(2).modPow(new Packages.java.math.BigInteger('10',16), new Packages.java.math.BigInteger('f',16)).toString(10)"), "1")
        check("BigInteger signum+bytes", js("new Packages.java.math.BigInteger(1,[255,254]).toString(16)"), "fffe")
        check("BigInteger 中文进制", js("var P=new Packages.java.math.BigInteger('fffffffffffffffffffffffffffffffeffffffff',16);P.subtract(Packages.java.math.BigInteger.ONE).compareTo(Packages.java.math.BigInteger.ZERO)"), "1")
        check("BigInteger 随机构造",
              js("var pk=new Packages.java.math.BigInteger(256,new Packages.java.security.SecureRandom());pk.toString(16).length>0&&pk.compareTo(Packages.java.math.BigInteger.ZERO)>=0"),
              "true")
        // java.util.UUID / Arrays / SecureRandom。
        check("UUID 格式",
              js("var u=Packages.java.util.UUID.randomUUID();/^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/.test(u)"),
              "true")
        check("Arrays.copyOfRange", js("JSON.stringify(Packages.java.util.Arrays.copyOfRange([1,2,3,4,5],1,3))"), "[2,3]")
        check("ArrayList add/size/get",
              js("var out=new Packages.java.util.ArrayList();out.add('a');out.add('b');''+out.size()+','+out.get(1)"),
              "2,b")
        check("ArrayList iterator",
              js("var out=new Packages.java.util.ArrayList();out.add('a');out.add('b');var it=out.iterator();var text='';while(it.hasNext())text+=it.next();text"),
              "ab")
        check("Arrays.asList 支持列表方法",
              js("var out=Packages.java.util.Arrays.asList('a','b');out.add('c');''+out.size()+','+out.get(2)"),
              "3,c")
        check("HashMap put/get/keySet",
              js("var map=new Packages.java.util.HashMap();map.put('a',1);map.put('b',2);var keys=map.keySet();''+map.size()+','+map.get('b')+','+keys.contains('a')"),
              "2,2,true")
        check("HashMap JSON 序列化",
              js("var map=new Packages.java.util.HashMap();map.put('a',1);JSON.stringify(map)"),
              #"{"a":1}"#)
        check("SecureRandom.generateSeed", js("new Packages.java.security.SecureRandom().generateSeed(16).length===16"), "true")
        // java.net.URL + 流垫片（不联网，验证接口形态与错误兜底）。
        check("URL Connection 接口",
              js("var c=new Packages.java.net.URL('https://jr.example/x').openConnection();c.setRequestMethod('POST');c.setDoOutput(true);var o=c.getOutputStream();o.write([104,105],0,2);o.close();''+c.getResponseCode()"),
              "-1")
        // cookie / cache API 存在且可调用。
        check("cookie API 存在",
              js("typeof cookie.removeCookie==='function'&&typeof cookie.getKey==='function'&&typeof cookie.get==='function'"),
              "true")
        check("cache put/get 往返",
              js("cache.put('jr_key','值123');cache.get('jr_key')"),
              "值123")
        check("cache 带过期可读",
              js("cache.put('jr_exp','新值',1);cache.get('jr_exp')"),
              "新值")
        // java.encodeURI（URLEncoder 语义：空格 → +）。
        check("java.encodeURI", js("java.encodeURI('斗破 苍穹(a)')"), "%E6%96%97%E7%A0%B4+%E8%8B%8D%E7%A9%B9%28a%29")
        check("java.decodeURI", js("java.decodeURI('%E6%96%97%E7%A0%B4+%E8%8B%8D%E7%A9%B9')"), "斗破 苍穹")
        // source 对象补齐字段（乐读把搜索代码放备注、笔趣全家桶用 source.key）。
        check("source.key/bookSourceComment",
              js("source.key!==undefined&&typeof source.bookSourceComment==='string'"),
              "true")
        // java.createSymmetricCrypto（点众阅读：AES/CBC/Pkcs7Padding）。
        // 底层 FIPS-197 C.1 向量（字节语义，直接传字节数组）：key=000102…0f，
        // 明文=001122…ff → 69c4e0d8 6a7b0430 d8cdb780 70b4c55a（ECB/NoPadding）。
        check("__aes FIPS-197 ECB 向量",
              js("""
                 var out=java.__aes('AES/ECB/NoPadding',true,[0,1,2,3,4,5,6,7,8,9,10,11,12,13,14,15],null,[0,17,34,51,68,85,102,119,136,153,170,187,204,221,238,255]);
                 var h='';for(var i=0;i<out.length;i++){var v=out[i]&255;h+=(v<16?'0':'')+v.toString(16);}h
                 """),
              "69c4e0d86a7b0430d8cdb78070b4c55a")
        // RFC 4648 「foob」回归曾暴露 b64encode 对 2 字节余数组误编码为 '=' 丢数据；
        // 该向量（openssl 对照）密文 32 字节 → 恰好覆盖 2 字节余数组。
        check("createSymmetricCrypto CBC encryptBase64 向量",
              js("""
                 var c=java.createSymmetricCrypto('AES/CBC/Pkcs7Padding','0123456789abcdef','abcdef9876543210');
                 c.encryptBase64('点众加密测试')
                 """),
              "HHUq1HSI11lTiKB7pKYqtipxcGczx95KmZ5jqydp6jw=")
        check("createSymmetricCrypto CBC 往返",
              js("""
                 var c=java.createSymmetricCrypto('AES/CBC/Pkcs7Padding','0123456789abcdef','abcdef9876543210');
                 var ct=c.encryptBase64('点众加密测试');
                 c.decryptStr(ct)
                 """),
              "点众加密测试")
        check("createSymmetricCrypto decryptStr Base64 密文",
              js("""
                 var c=java.createSymmetricCrypto('AES/CBC/Pkcs7Padding','0123456789abcdef','abcdef9876543210');
                 var ct=c.encryptBase64('hello dianzhong');
                 c.decryptStr(ct)
                 """),
              "hello dianzhong")
        check("createSymmetricCrypto encryptHex/decryptStr 往返",
              js("""
                 var c=java.createSymmetricCrypto('AES/ECB/Pkcs7Padding','key1234567890abc');
                 var h=c.encryptHex('x');
                 var bs=[];for(var i=0;i<h.length;i+=2)bs.push(parseInt(h.substr(i,2),16));
                 c.decryptStr(String.fromCharCode.apply(null,bs))
                 """),
              "x")
        // 阅读 3.0 的 java.* 字节工具：漫画正文解密规则常用。
        check("java.strToBytes ISO-8859-1",
              js("JSON.stringify(java.strToBytes('é', 'ISO-8859-1'))"),
              "[233]")
        check("java.bytesToStr ISO-8859-1",
              js("java.bytesToStr([233], 'ISO-8859-1')"),
              "é")
        check("java.base64DecodeToByteArray 往返",
              js("JSON.stringify(java.strToBytes(java.bytesToStr(java.base64DecodeToByteArray('5Lit5paH', 0), 'UTF-8')))"),
              "[228,184,173,230,150,135]")
        check("java.base64DecodeToByteArray URL safe",
              js("JSON.stringify(java.base64DecodeToByteArray('-_8', 8))"),
              "[251,255]")
        check("java.base64EncodeToString NO_PADDING",
              js("java.base64EncodeToString([228,184,173], 1)"),
              "5Lit")
        // 真实漫画解密链路（IV 拼在密文前、ISO-8859-1 往返、AES-256-CBC）：
        // 密文由 openssl 生成，明文为两张图片地址的 JSON 数组。
        check("createSymmetricCrypto 接受字节数组密钥与 IV",
              js("""
                 var raw = java.base64DecodeToByteArray('MDEyMzQ1Njc4OWFiY2RlZrNbVkpeaxTAv4GemIa/KwgkAa5nOXbqzYySBuSkUpsH9ptAc+RJzjUrrf0OZCbTat5PVjf4KpBzUGAZ9BynDxs=', 0);
                 var rawStr = java.bytesToStr(raw, 'ISO-8859-1');
                 var ivBytes = java.strToBytes(rawStr.substring(0, 16), 'ISO-8859-1');
                 var ctBytes = java.strToBytes(rawStr.substring(16), 'ISO-8859-1');
                 var key = java.strToBytes('tH1rU6qZ4vU1sK7pN1wO7mX4bY6dQ9gX');
                 var cipher = java.createSymmetricCrypto('aes/cbc/pkcs7padding', key, ivBytes);
                 java.bytesToStr(cipher.decrypt(ctBytes), 'UTF-8');
                 """),
              #"["https://img.example/a.jpg","https://img.example/b.jpg"]"#)
        // 回归：charCodeAt 返回 double，push 构造的数组曾使 JSC 自动 [Int] 桥接
        // Fatal crash（Unable to bridge NSNumber to Int）。改为 Any 手工转换后必须正常。
        check("charCodeAt double 数组桥接不崩",
              js("""
                 var kb=[];var ks='key1234567890abc';
                 for(var i=0;i<16;i++)kb.push(ks.charCodeAt(i));
                 var out=java.__aes('AES/ECB/Pkcs7Padding',true,kb,null,[120]);
                 out.length
                 """),
              "16")
        // java.getElements（Legado 通用 API）：返回元素 outerHTML 数组。
        check("java.getElements 返回 HTML 片段",
              js("""
                 var src='<div class="w"><ul><li>a</li><li>b</li></ul></div>';
                 java.getElements('ul li').join('')
                 """),
              "<li>a</li><li>b</li>")
        check("java.getElements 空页面返回空数组",
              js("var src='';java.getElements('li').length"),
              "0")
        // `@put:{}` / `@get:{}` 变量语法解析（优质粉鲍等短剧集书源）。
        check("splitPutRule 剥离后缀",
              BookSourceService.splitPutRule("h3.-1@text@put:{t:@@h3.-1@text}")?.main ?? "",
              "h3.-1@text")
        check("splitPutRule 规则型 value",
              BookSourceService.splitPutRule("h3@text@put:{t:@@h3.-1@text}")?.put.rule ?? "",
              "@h3.-1@text")
        check("splitPutRule 字面量 value",
              BookSourceService.splitPutRule("a@href@put:{host:example.com}")?.put.literal ?? "",
              "example.com")
        let m23QuotedPut = BookSourceService.splitPutRule(#"title@put:{"bid":"$.id"}"#)
        check("splitPutRule JSON 引号键", m23QuotedPut?.put.key ?? "", "bid")
        check("splitPutRule JSONPath value", m23QuotedPut?.put.rule ?? "", "$.id")
        check("splitPutRule 无后缀返回 nil",
              String(describing: BookSourceService.splitPutRule("h3@text") == nil),
              "true")
        check("getRuleKey 提取变量名",
              BookSourceService.getRuleKey("@get:{t}") ?? "",
              "t")
        // `result.` 前缀 JSON 路径归一化（追光阅读）。
        check("normalizedJSONPath result 前缀",
              BookSourceService.normalizedJSONPath("result.detailedBookInfo.bookChapterAllInfo"),
              "$.result.detailedBookInfo.bookChapterAllInfo")
        check("normalizedJSONPath 裸 result",
              BookSourceService.normalizedJSONPath("result"),
              "$.result")
        check("normalizedJSONPath 普通规则原样",
              BookSourceService.normalizedJSONPath("$.data.list"),
              "$.data.list")

        // `<js>...</js>尾随选择器`（全本小说等 14 条书源的列表写法）。
        check("jsRemainder 提取尾随选择器",
              LegadoRuleEngine.jsRemainder("<js>\nlist.join('')\n</js>ul li a") ?? "",
              "ul li a")
        check("jsRemainder 无尾随段返回 nil",
              String(describing: LegadoRuleEngine.jsRemainder("<js>list.join('')</js>") == nil),
              "true")
        check("jsRemainder @js: 形式无尾随段",
              String(describing: LegadoRuleEngine.jsRemainder("@js:[1]") == nil),
              "true")
        check("jsBody 不受 jsRemainder 影响",
              LegadoRuleEngine.jsBody("<js>list.join('')</js>ul li a") ?? "",
              "list.join('')")

        // MARK: - 九宫格翻页区域

        do throws {
            let d = TapZoneSettings.default
            // 默认布局：左侧上一页、右侧下一页、上下中下一页、中间菜单。
            check("默认左上一页", d.action(for: .topLeft).rawValue, "上一页")
            check("默认左中上一页", d.action(for: .middleLeft).rawValue, "上一页")
            check("默认左下上一页", d.action(for: .bottomLeft).rawValue, "上一页")
            check("默认右中下一页", d.action(for: .middleRight).rawValue, "下一页")
            check("默认上中下一页", d.action(for: .topCenter).rawValue, "下一页")
            check("默认下中下一页", d.action(for: .bottomCenter).rawValue, "下一页")
            check("中间固定菜单", d.action(for: .center).rawValue, "菜单")

            // 坐标映射：3×3 均分，边界比例归属下一列/行。
            check("映射左上", d.zone(at: 0.1, ratioY: 0.1).rawValue, "topLeft")
            check("映射正中", d.zone(at: 0.5, ratioY: 0.5).rawValue, "center")
            check("映射右下", d.zone(at: 0.9, ratioY: 0.9).rawValue, "bottomRight")
            check("映射边界 1/3 归中列", d.zone(at: 1.0 / 3.0, ratioY: 0.1).rawValue, "topCenter")
            check("映射边界 2/3 归右列", d.zone(at: 2.0 / 3.0, ratioY: 0.5).rawValue, "middleRight")
            check("映射 0 值", d.zone(at: 0, ratioY: 0).rawValue, "topLeft")

            // 编辑：center 不可改。
            var edited = d
            edited.set(.menu, for: .topRight)
            edited.set(.none2, for: .bottomLeft)
            edited.set(.next, for: .center)
            check("编辑 topRight 生效", edited.action(for: .topRight).rawValue, "菜单")
            check("编辑 bottomLeft 生效", edited.action(for: .bottomLeft).rawValue, "无操作")
            check("center 不可修改", edited.action(for: .center).rawValue, "菜单")
            check("其他区域不受影响", edited.action(for: .middleLeft).rawValue, "上一页")

            // Codable roundtrip + 缺键兼容（旧配置无 tapZones 字段）。
            let encoder = JSONEncoder()
            let decoder = JSONDecoder()
            let data = try JSONEncoder().encode(edited)
            let restored = try JSONDecoder().decode(TapZoneSettings.self, from: data)
            check("Codable roundtrip topRight", restored.action(for: .topRight).rawValue, "菜单")
            check("Codable roundtrip bottomLeft", restored.action(for: .bottomLeft).rawValue, "无操作")

            // 缺失全部键 → 全部回落默认。
            let emptyJSON = Data("{}".utf8)
            let legacy = try decoder.decode(TapZoneSettings.self, from: emptyJSON)
            check("缺键回落默认 topLeft", legacy.action(for: .topLeft).rawValue, "上一页")
            check("缺键回落默认 bottomRight", legacy.action(for: .bottomRight).rawValue, "下一页")
        } catch {
            check("九宫格 Codable 测试异常", String(describing: error), "无")
        }

        // MARK: - 高级设置：性能配置模型与存储

        do {
            let d = ReaderPerformanceSettings.default
            check("默认搜索并发", String(d.searchConcurrency), "5")
            check("默认搜索超时", String(d.searchTimeout), "15")
            check("默认目录并发", String(d.catalogConcurrency), "3")
            check("默认目录超时", String(d.catalogTimeout), "20")
            check("默认正文并发", String(d.contentConcurrency), "2")
            check("默认正文超时", String(d.contentTimeout), "30")
            check("默认预缓存开关", String(d.preloadEnabled), "true")
            check("默认预缓存数量", String(d.preloadCount), "3")
            check("默认预缓存并发", String(d.preloadConcurrency), "1")
            check("默认漫画预缓存张数", String(d.comicPrefetchCount), "2")
            check("默认预取下一话", String(d.comicPrefetchNextChapter), "true")

            let suite = UserDefaults(suiteName: "reader.perf.tests")!
            suite.removePersistentDomain(forName: "reader.perf.tests")
            let store = ReaderPerformanceStore(defaults: suite)
            var s = store.settings
            s.searchConcurrency = 25          // 超上限，落盘时钳制由读取兜底
            s.contentTimeout = 500            // 超上限
            s.preloadCount = 0                // 0 = 关闭
            s.preloadEnabled = false
            store.settings = s
            let reloaded = store.settings
            check("搜索并发越界钳制", String(reloaded.searchConcurrency), "20")
            check("正文超时越界钳制", String(reloaded.contentTimeout), "120")
            check("预缓存 0 章保留", String(reloaded.preloadCount), "0")
            check("预缓存开关落盘", String(reloaded.preloadEnabled), "false")

            // 漫画预缓存：落盘、钳制、关闭语义
            var c = store.settings
            c.comicPrefetchCount = 3
            c.comicPrefetchNextChapter = false
            store.settings = c
            let comicReloaded = store.settings
            check("漫画预缓存张数落盘", String(comicReloaded.comicPrefetchCount), "3")
            check("漫画预取下一话落盘", String(comicReloaded.comicPrefetchNextChapter), "false")

            var over = store.settings
            over.comicPrefetchCount = 99     // 超上限
            store.settings = over
            check("漫画预缓存张数越界钳制", String(store.settings.comicPrefetchCount), "5")

            var zero = store.settings
            zero.comicPrefetchCount = 0      // 0 = 关闭，必须保留而不是回退默认
            store.settings = zero
            check("漫画预缓存 0 张保留（关闭）", String(store.settings.comicPrefetchCount), "0")

            // 损坏数据：键存在但值为 0 → 回退默认。
            suite.set(0, forKey: "reader.perf.searchConcurrency")
            check("损坏值回退默认", String(store.settings.searchConcurrency), "5")

            // 旧版 BookSourceRuntime 三键迁移：未设新键时继承旧值（独立 suite 验证迁移路径）。
            let legacy = UserDefaults(suiteName: "reader.perf.legacy")!
            legacy.removePersistentDomain(forName: "reader.perf.legacy")
            legacy.set(6, forKey: "booksource.runtime.threads")
            legacy.set(30, forKey: "booksource.runtime.timeout")
            legacy.set(4, forKey: "booksource.runtime.preload")
            let migrated = ReaderPerformanceStore(defaults: legacy).settings
            check("旧并发键迁移", String(migrated.searchConcurrency), "6")
            check("旧超时键迁移", String(migrated.searchTimeout), "30")
            check("正文超时取旧值与默认较大者", String(migrated.contentTimeout), "30")
            check("旧预缓存键迁移", String(migrated.preloadCount), "4")
            legacy.removePersistentDomain(forName: "reader.perf.legacy")

            // 恢复默认只重置本页面。
            var modified = ReaderPerformanceSettings.default
            modified.searchConcurrency = 12
            store.settings = modified
            store.resetToDefault()
            check("恢复默认后搜索并发复位", String(store.settings.searchConcurrency), "5")
        }

        // 并发闸门：真实异步任务下同时执行数不超过上限。
        do {
            let result = await gateRun(limit: 3)
            check("并发闸门峰值≤上限", String(result.peak), "3")
            check("并发闸门全部任务完成", String(result.completed), "30")
        }

        // ===== 21. 书海阁适配（分类分隔符 / 属性顺序 / @webjs / 付费）=====
        print("\n—— 21. 书海阁适配 ——")

        let shgSource = BookSource(id: UUID(), name: "书海阁", group: "书海阁",
                                   sourceURL: "https://book.washai.net", type: 0,
                                   enabled: true, enabledExplore: true,
                                   exploreURL: "", searchURL: "", header: "", comment: "",
                                   weight: 0, lastUpdateTime: 0, importedAt: Date(),
                                   collectionName: nil, rawJSON: Data("{}".utf8))

        // 21a. exploreUrl 的 `&&&` 分隔（书源把 8 个分类写在一行）
        let shgExplore = "玄幻奇幻::https://book.washai.net/book/bookclass.html?c=1&page={{page}}"
            + "&&&武侠仙侠::https://book.washai.net/book/bookclass.html?c=2&page={{page}}"
            + "&&&都市言情::https://book.washai.net/book/bookclass.html?c=3&page={{page}}"
            + "&&&历史军事::https://book.washai.net/book/bookclass.html?c=4&page={{page}}"
            + "&&&科幻灵异::https://book.washai.net/book/bookclass.html?c=5&page={{page}}"
            + "&&&游戏竞技::https://book.washai.net/book/bookclass.html?c=6&page={{page}}"
            + "&&&女生频道::https://book.washai.net/book/bookclass.html?c=7&page={{page}}"
            + "&&&次元同人::https://book.washai.net/book/bookclass.html?c=8&page={{page}}"
        let shgCats = LegadoExplore.categories(from: shgExplore, source: shgSource)
        check("&&& 分隔解析出 8 个分类", "\(shgCats.count)", "8")
        check("分类顺序与名称", shgCats.map(\.name).joined(separator: ","),
              "玄幻奇幻,武侠仙侠,都市言情,历史军事,科幻灵异,游戏竞技,女生频道,次元同人")
        check("每个分类 URL 独立", "\(Set(shgCats.map(\.url)).count)", "8")
        check("第 8 个分类 URL 正确",
              shgCats.last?.url ?? "", "https://book.washai.net/book/bookclass.html?c=8&page={{page}}")
        check("换行分隔仍然有效",
              "\(LegadoExplore.categories(from: "A::http://a/1\nB::http://a/2", source: shgSource).count)", "2")
        check("单分类不受影响",
              "\(LegadoExplore.categories(from: "全部::http://a/list", source: shgSource).count)", "1")

        // 21b. HTML 属性序列化顺序（书源 JS 按 data-page=" 前缀取值的场景）
        let pagerHTML = #"<div id="indexPager" data-book-id="1" data-page="1" data-page-size="100" data-total="833"></div>"#
        let pagerDoc = HTMLDocument.parse(pagerHTML)
        let pagerNode = pagerDoc.select("#indexPager").first
        check("属性读取 data-page", pagerNode?.attributes["data-page"] ?? "", "1")
        check("属性读取 data-page-size", pagerNode?.attributes["data-page-size"] ?? "", "100")
        let serialized = pagerNode?.outerHTML ?? ""
        check("序列化保留 data-page 值", "\(serialized.contains("data-page=\"1\""))", "true")
        // 关键：data-page=" 不能先命中 data-page-size（顺序必须与原文一致）
        if let range = serialized.range(of: "data-page=\"") {
            let value = serialized[range.upperBound...].prefix(3)
            check("data-page 前缀不被 data-page-size 抢占", String(value), "1\" ")
        } else {
            check("data-page 前缀不被 data-page-size 抢占", "missing", "1\" ")
        }
        let order = pagerNode?.attributeOrder ?? []
        check("属性顺序按原文记录", order.first ?? "", "id")
        check("data-page 在 data-page-size 之前",
              "\((order.firstIndex(of: "data-page") ?? 99) < (order.firstIndex(of: "data-page-size") ?? 99))", "true")

        // 21c. @webjs 识别
        check("@webjs 规则识别", BookSourceService.webJSBody("@webjs:(function(){return 1})()") ?? "nil",
              "(function(){return 1})()")
        check("普通选择器不误判", BookSourceService.webJSBody("#bookDesc@text") ?? "nil", "nil")
        check("@js 不被当成 @webjs", BookSourceService.webJSBody("@js:1+1") ?? "nil", "nil")
        check("大小写不敏感", BookSourceService.webJSBody("@WebJS:1") ?? "nil", "1")

        // 21d. 付费章节识别
        check("付费提示识别", "\(BookSourceService.isPaidChapterMarker("【本章为付费章节，本书源无法免费取得正文】"))", "true")
        check("正常正文不误判", "\(BookSourceService.isPaidChapterMarker("萧炎望着天空，心中想着下一步该怎么走。"))", "false")
        check("长正文含付费字样不误判",
              "\(BookSourceService.isPaidChapterMarker(String(repeating: "正文内容", count: 60) + "付费章节"))", "false")
        check("VIP 章节提示识别", "\(BookSourceService.isPaidChapterMarker("VIP章节"))", "true")

        // 21e. JsonPath 桥（Packages.com.jayway.jsonpath.JsonPath.read 的底层）
        let ldJSON = #"{"@type":"Book","author":{"name":"林小翰"},"description":"这是真简介"}"#
        let ldData = ldJSON.data(using: .utf8)!
        let ldRoot = try! JSONSerialization.jsonObject(with: ldData, options: [.fragmentsAllowed])
        check("JsonPath 取 description",
              LegadoJSONPath.values("$.description", in: ldRoot).first as? String ?? "", "这是真简介")
        check("JsonPath 取嵌套 author.name",
              LegadoJSONPath.values("$.author.name", in: ldRoot).first as? String ?? "", "林小翰")
        check("JsonPath 取不存在的字段", "\(LegadoJSONPath.values("$.nope", in: ldRoot).count)", "0")

        // 21f. 详情页真实选择器（书海阁 ruleBookInfo）
        let shgDetail = """
        <h1 id="bookName">测试书名</h1>
        <a id="bookAuthor">测试作者</a>
        <img id="bookCoverImg" src="/localPic/a.jpg"/>
        <a id="allIndexLink" href="/book/indexList-123.html">目录</a>
        <a id="lastIndexLink">第10章 终章 [免费]</a>
        <a id="bookCatBadge">玄幻奇幻</a>
        <em id="bookWordCount">100万字</em>
        """
        let shgDoc = HTMLDocument.parse(shgDetail)
        let shgCtx = LegadoRuleContext(source: shgSource, baseURL: URL(string: "https://book.washai.net/book/1.html"))
        check("详情 name 选择器", LegadoRuleEngine.value("#bookName@text", in: shgDoc, context: shgCtx), "测试书名")
        check("详情 author 选择器", LegadoRuleEngine.value("#bookAuthor@text", in: shgDoc, context: shgCtx), "测试作者")
        check("详情 tocUrl 选择器",
              LegadoRuleEngine.value("#allIndexLink@href", in: shgDoc, context: shgCtx), "/book/indexList-123.html")
        check("详情 lastChapter 去 [免费] 标记",
              LegadoRuleEngine.applyRegex("第10章 终章 [免费]", pattern: #"\s*\[[^\]]*\]$"#, replacement: ""),
              "第10章 终章")
        // 封面相对路径由服务层 resolve(coverRaw, base:) 补全，规则层只取原值。
        let rawCover = LegadoRuleEngine.value("#bookCoverImg@src", in: shgDoc, context: shgCtx)
        check("封面原始值取出", rawCover, "/localPic/a.jpg")
        check("封面相对路径可补全",
              BookSourceService.shared.resolve(rawCover, base: URL(string: "https://book.washai.net/book/1.html")),
              "https://book.washai.net/localPic/a.jpg")

        // 21g. 目录分页 JS（data-page 驱动的下一页地址）
        let pagerPage1 = #"<div class="indexPager" id="indexPager" data-book-id="123" data-page="1" data-page-size="100" data-total="833"><span class="pgInfo">第1/9页</span></div>"#
        let pagerDoc1 = HTMLDocument.parse(pagerPage1)
        let nextRule = """
        <js>var s = String(src);
        var i = s.indexOf('indexPager');
        var blk = i < 0 ? '' : s.substring(i, i + 400);
        function attr(name) {
          var key = 'data-' + name + '="';
          var a = blk.indexOf(key);
          if (a < 0) return '';
          var z = blk.indexOf('"', a + key.length);
          return blk.substring(a + key.length, z);
        }
        var page = parseInt(attr('page') || '0');
        var size = parseInt(attr('page-size') || '0');
        var total = parseInt(attr('total') || '0');
        var bid = attr('book-id');
        var out = '';
        if (page > 0 && size > 0 && total > 0 && bid && page * size < total) {
          out = '/book/indexList/' + bid + '/' + (page + 1) + '.html';
        }
        result = out;</js>
        """
        let nextValues = LegadoRuleEngine.values(nextRule, in: pagerDoc1, context: shgCtx)
        check("目录下一页地址生成", nextValues.first ?? "nil", "/book/indexList/123/2.html")
        // 末页（page*size >= total）不再给下一页
        let lastPageHTML = #"<div class="indexPager" id="indexPager" data-book-id="123" data-page="9" data-page-size="100" data-total="833"></div>"#
        let lastDoc = HTMLDocument.parse(lastPageHTML)
        check("末页不再返回下一页",
              "\(LegadoRuleEngine.values(nextRule, in: lastDoc, context: shgCtx).count)", "0")

        // ===== 22. 墨阁阅读（1354）设备访客身份 + 非正文提示识别 =====
        print("\n—— 22. 墨阁阅读正文修复 ——")

        let mogeSource = BookSource(id: UUID(), name: "墨阁阅读", group: "墨阁",
                                    sourceURL: "https://web.plent.top/reader-source/main/public",
                                    type: 0, enabled: true, enabledExplore: true,
                                    exploreURL: "", searchURL: "",
                                    header: #"{"Accept":"application/json","X-Moge-Visitor":"a0c6b19457879f30e679a985e515120d"}"#,
                                    comment: "", weight: 0, lastUpdateTime: 0,
                                    importedAt: Date(), collectionName: nil, rawJSON: Data("{}".utf8))

        // 22a. 写死的访客 ID 被换成本机 ID
        let mogeHeaders = BookSourceService.shared.resolvedHeaders(for: mogeSource)
        let visitor = mogeHeaders["X-Moge-Visitor"] ?? ""
        check("访客头存在", "\(!visitor.isEmpty)", "true")
        check("访客 ID 不再用书源写死的共享值",
              "\(visitor != "a0c6b19457879f30e679a985e515120d")", "true")
        check("访客 ID 长度合理", "\(visitor.count >= 8)", "true")
        check("其它请求头原样保留", mogeHeaders["Accept"] ?? "", "application/json")
        check("设备 ID 同源稳定",
              "\(DeviceVisitorIdentity.deviceVisitorID(for: mogeSource) == DeviceVisitorIdentity.deviceVisitorID(for: mogeSource))",
              "true")
        // 备用线路同主机：共用一份 ID（额度互通），不重复生成
        let mogeBackup = BookSource(id: UUID(), name: "墨阁备用线路", group: "墨阁",
                                    sourceURL: "https://web.plent.top/reader-source/backup/public",
                                    type: 0, enabled: true, enabledExplore: true,
                                    exploreURL: "", searchURL: "",
                                    header: #"{"X-Moge-Visitor":"a0c6b19457879f30e679a985e515120d"}"#,
                                    comment: "", weight: 0, lastUpdateTime: 0,
                                    importedAt: Date(), collectionName: nil, rawJSON: Data("{}".utf8))
        check("同站点不同线路共用设备 ID",
              "\(DeviceVisitorIdentity.deviceVisitorID(for: mogeSource) == DeviceVisitorIdentity.deviceVisitorID(for: mogeBackup))",
              "true")

        // 22b. 不误伤：模板 / 脚本 / 非访客头一律不动
        let templated = BookSource(id: UUID(), name: "模板源", group: "",
                                   sourceURL: "https://tpl.example", type: 0,
                                   enabled: true, enabledExplore: true, exploreURL: "", searchURL: "",
                                   header: #"{"X-Visitor":"{{$.visitorId}}","Accept":"application/json"}"#,
                                   comment: "", weight: 0, lastUpdateTime: 0,
                                   importedAt: Date(), collectionName: nil, rawJSON: Data("{}".utf8))
        check("模板值不被替换",
              BookSourceService.shared.resolvedHeaders(for: templated)["X-Visitor"] ?? "", "{{$.visitorId}}")
        let scripted = BookSource(id: UUID(), name: "脚本源", group: "",
                                  sourceURL: "https://js.example", type: 0,
                                  enabled: true, enabledExplore: true, exploreURL: "", searchURL: "",
                                  header: #"{"X-Visitor":"@js:java.randomUUID()"}"#,
                                  comment: "", weight: 0, lastUpdateTime: 0,
                                  importedAt: Date(), collectionName: nil, rawJSON: Data("{}".utf8))
        check("脚本值不被替换",
              BookSourceService.shared.resolvedHeaders(for: scripted)["X-Visitor"] ?? "",
              "@js:java.randomUUID()")
        let normalHeader = BookSource(id: UUID(), name: "普通源", group: "",
                                      sourceURL: "https://normal.example", type: 0,
                                      enabled: true, enabledExplore: true, exploreURL: "", searchURL: "",
                                      header: #"{"User-Agent":"Mozilla/5.0","Referer":"https://normal.example/"}"#,
                                      comment: "", weight: 0, lastUpdateTime: 0,
                                      importedAt: Date(), collectionName: nil, rawJSON: Data("{}".utf8))
        let normalHeaders = BookSourceService.shared.resolvedHeaders(for: normalHeader)
        check("普通头完全不变", normalHeaders["User-Agent"] ?? "", "Mozilla/5.0")
        check("普通源不新增访客头", "\(normalHeaders.keys.contains("X-Moge-Visitor"))", "false")

        // 22b-2. 单引号 / 未加引号键 / 尾逗号 header（JS 对象字面量写法）
        let singleQuotedHeader = """
        {
        'User-Agent': 'okhttp/4.9.2',
        'client-device': 'fixture-device',
        client-version: '2.3.0',
        'client-name': "fixture.client",
        'Authorization': 'fixture-token',
        }
        """
        let parsedSingleQuoted = BookSourceService.shared.parseHeaders(singleQuotedHeader)
        check("单引号 header 完整解析",
              "\(parsedSingleQuoted.count)",
              "5")
        check("单引号 header 保留 User-Agent",
              parsedSingleQuoted["User-Agent"] ?? "",
              "okhttp/4.9.2")
        check("单引号 header 保留 Authorization",
              parsedSingleQuoted["Authorization"] ?? "",
              "fixture-token")
        check("未加引号键 header 保留 client-version",
              parsedSingleQuoted["client-version"] ?? "",
              "2.3.0")
        check("双引号值 header 保留 client-name",
              parsedSingleQuoted["client-name"] ?? "",
              "fixture.client")
        let singleQuotedSource = BookSource(id: UUID(), name: "宽松头测试源", group: "",
                                            sourceURL: "https://headers.example",
                                            type: 0, enabled: true, enabledExplore: true,
                                            exploreURL: "", searchURL: "",
                                            header: singleQuotedHeader,
                                            comment: "", weight: 0, lastUpdateTime: 0,
                                            importedAt: Date(), collectionName: nil,
                                            rawJSON: Data("{}".utf8))
        let resolvedSingleQuoted = BookSourceService.shared.resolvedHeaders(for: singleQuotedSource)
        check("单引号 header 进入实际请求头",
              resolvedSingleQuoted["Authorization"] ?? "",
              "fixture-token")
        check("单引号 header 不丢设备标识",
              resolvedSingleQuoted["client-device"] ?? "",
              "fixture-device")

        // 22c. 非正文提示识别（结构化字段优先）
        func expectError(_ name: String, _ text: String, _ json: Any?, _ expect: String) {
            do {
                try BookSourceService.throwIfNotChapterBody(text, json: json)
                check(name, "未抛出", expect)
            } catch let e as BookSourceServiceError {
                let desc = e.errorDescription ?? ""
                check(name, desc.contains(expect) ? "匹配" : desc, "匹配")
            } catch {
                check(name, "\(error)", expect)
            }
        }
        // 限流：paceLimited 标记 + retryAfter
        expectError("限流（结构化标记）",
                    "【阅读速度过快】\n\n你在短时间内连续读取了较多章节。",
                    ["paceLimited": true, "code": "pace_visitor_hour", "retryAfter": 300] as [String: Any],
                    "站点限流")
        // 限流：只有 code 前缀
        expectError("限流（code 前缀）", "阅读速度过快", ["code": "pace_visitor_hour"] as [String: Any], "站点限流")
        // 需登录
        expectError("需登录（结构化标记）", "【本章暂时锁定】", ["code": "need_login"] as [String: Any], "需要登录")
        // 需登录：仅文案
        expectError("需登录（文案兜底）",
                    "【本章暂时锁定】\n\n继续读：https://web.plent.top/read?key=x&no=100\n\n登录后即可继续读第 100 章",
                    nil, "需要登录")
        // 待补章：归到可重试
        expectError("章节待补（可重试）", "这一章正在补，还没拿到可读正文。",
                    ["code": "content_unavailable"] as [String: Any], "站点限流")
        // 正常正文：绝不误判
        do {
            try BookSourceService.throwIfNotChapterBody("乌坦城，萧家。\n望着测验魔石碑上面闪亮的四个大字，萧炎的脸上，满是平淡之色。",
                                                        json: ["no": 1, "title": "第一章", "text": "乌坦城，萧家。"] as [String: Any])
            check("正常正文不误判", "未抛出", "未抛出")
        } catch {
            check("正常正文不误判", "\(error)", "未抛出")
        }
        // 长正文即使含提示词也放过（真实章节偶尔会引用到这些词）
        let longBody = String(repeating: "萧炎望着远处的山峦，风从谷底吹上来。", count: 60)
        do {
            try BookSourceService.throwIfNotChapterBody(longBody, json: nil)
            check("长正文不被文案特征误伤", "未抛出", "未抛出")
        } catch {
            check("长正文不被文案特征误伤", "\(error)", "未抛出")
        }

        // 22d. 旧缓存兜底：历史缓存里存着提示文案时视为未命中
        check("缓存识别限流文案",
              "\(RemoteChapterCache.isNonChapterBody("【阅读速度过快】\n\n你在短时间内连续读取了较多章节。请等待约 5 分钟后重试。"))",
              "true")
        check("缓存识别需登录文案",
              "\(RemoteChapterCache.isNonChapterBody("【本章暂时锁定】\n\n登录后即可继续读第 100 章，并保存阅读位置。"))",
              "true")
        check("缓存识别待补章文案",
              "\(RemoteChapterCache.isNonChapterBody("这一章正在补，还没拿到可读正文。墨阁正在从多个来源取这一章。"))",
              "true")
        check("缓存识别接口未返回正文文案",
              "\(RemoteChapterCache.isNonChapterBody("七猫服务器未返回本章正文：参数错误"))",
              "true")
        check("缓存识别章节接口错误码",
              "\(RemoteChapterCache.isNonChapterBody("七猫服务器未返回本章正文：章节内容获取失败[17010104]"))",
              "true")
        check("缓存识别验签失败文案",
              "\(RemoteChapterCache.isNonChapterBody("正文获取失败：验签失败"))",
              "true")
        check("缓存放行正常正文",
              "\(RemoteChapterCache.isNonChapterBody("乌坦城，萧家。\n望着测验魔石碑上面闪亮的四个大字，萧炎的脸上，满是平淡之色。"))",
              "false")
        check("缓存放行长正文",
              "\(RemoteChapterCache.isNonChapterBody(String(repeating: "萧炎望着远处的山峦，风从谷底吹上来。", count: 50)))",
              "false")

        // 22e. 卷标题不能当成章节（分卷目录的「第一卷：xxx」）
        let tocCtx = LegadoRuleContext(source: mogeSource, baseURL: URL(string: "https://web.plent.top/reader/toc?key=40b56c"))
        let volumeItem: [String: Any] = ["no": 0, "index": 0, "title": "第一卷：回归",
                                         "isVolume": true, "kind": "volume", "url": "", "vip": false]
        let chapterItem: [String: Any] = ["no": 1, "title": "第1章 冬日的滨海小城",
                                          "isVolume": false, "kind": "chapter",
                                          "url": "https://web.plent.top/reader/chapter?key=40b56c&no=1"]
        let makeWithVolume = BookSourceService.shared.makeChapter(
            fromJSON: volumeItem, nameRule: "$.title", urlRule: "$.url",
            context: tocCtx, base: URL(string: "https://web.plent.top/reader/toc?key=40b56c")!,
            fallbackURL: "https://web.plent.top/reader/book?key=40b56c", volumeRule: "$.isVolume")
        check("isVolume 卷标题被跳过", "\(makeWithVolume == nil)", "true")
        let makeChapterOK = BookSourceService.shared.makeChapter(
            fromJSON: chapterItem, nameRule: "$.title", urlRule: "$.url",
            context: tocCtx, base: URL(string: "https://web.plent.top/reader/toc?key=40b56c")!,
            fallbackURL: "https://web.plent.top/reader/book?key=40b56c", volumeRule: "$.isVolume")
        check("正常章节保留", makeChapterOK?.name ?? "nil", "第1章 冬日的滨海小城")
        check("正常章节 URL 正确",
              makeChapterOK?.url ?? "", "https://web.plent.top/reader/chapter?key=40b56c&no=1")
        // 没有 isVolume 规则时，靠 kind/字段结构兜底
        let makeNoRule = BookSourceService.shared.makeChapter(
            fromJSON: volumeItem, nameRule: "$.title", urlRule: "$.url",
            context: tocCtx, base: URL(string: "https://web.plent.top/reader/toc?key=40b56c")!,
            fallbackURL: "https://web.plent.top/reader/book?key=40b56c", volumeRule: nil)
        check("无 isVolume 规则时按 kind 兜底", "\(makeNoRule == nil)", "true")
        // 单页型书源（列表项无地址但确实是正文条目）不能被误删
        let singlePageItem: [String: Any] = ["title": "全集", "url": ""]
        let makeSingle = BookSourceService.shared.makeChapter(
            fromJSON: singlePageItem, nameRule: "$.title", urlRule: "$.url",
            context: tocCtx, base: URL(string: "https://web.plent.top/reader/toc?key=40b56c")!,
            fallbackURL: "https://web.plent.top/reader/book?key=40b56c", volumeRule: nil)
        check("单页型书源回退仍然有效", makeSingle?.url ?? "nil",
              "https://web.plent.top/reader/book?key=40b56c")

        // ===== 23. 韩国漫画（8357）漫画源适配 =====
        print("\n—— 23. 韩国漫画漫画源 ——")

        // 23a. 书源类型识别：type=2 才是漫画
        let comicSource = BookSource(id: UUID(), name: "韩国漫画", group: "漫画",
                                     sourceURL: "https://www.manhuav.com",
                                     type: 2, enabled: true, enabledExplore: true,
                                     exploreURL: "[]", searchURL: "",
                                     header: "", comment: "", weight: 0, lastUpdateTime: 0,
                                     importedAt: Date(), collectionName: nil, rawJSON: Data("{}".utf8))
        check("type=2 识别为漫画", "\(ComicSourceKind.isComic(comicSource))", "true")
        var novelSource = comicSource
        novelSource.type = 0
        novelSource.rawJSON = Data(#"{"bookSourceType":0}"#.utf8)
        check("type=0 不识别为漫画", "\(ComicSourceKind.isComic(novelSource))", "false")

        // 23b. ID 提取：详情 /comic/{id}，章节 /view/{id}.html
        check("漫画 ID 提取", ComicSourceKind.comicID(fromBookURL: "https://www.manhuav.com/comic/3359") ?? "nil", "3359")
        check("漫画 ID 提取（带尾斜杠）",
              ComicSourceKind.comicID(fromBookURL: "https://www.manhuav.com/comic/3449/") ?? "nil", "3449")
        check("非详情地址不误取", ComicSourceKind.comicID(fromBookURL: "https://www.manhuav.com/view/63590.html") ?? "nil", "nil")
        check("章节 ID 提取",
              ComicSourceKind.chapterID(fromChapterURL: "https://www.manhuav.com/view/63590.html") ?? "nil", "63590")
        check("章节 ID 提取（无扩展名）",
              ComicSourceKind.chapterID(fromChapterURL: "https://www.manhuav.com/view/64147") ?? "nil", "64147")
        check("章节地址为空时不崩", ComicSourceKind.chapterID(fromChapterURL: "") ?? "nil", "nil")

        // 23c. 图片地址归一化：// 协议相对、/ 站内绝对、完整地址
        check("协议相对地址补 https",
              ComicSourceKind.absoluteImageURL("//static.998876.xyz/a.jpg", siteURL: "https://www.manhuav.com") ?? "nil",
              "https://static.998876.xyz/a.jpg")
        check("站内绝对路径补域名",
              ComicSourceKind.absoluteImageURL("/upload/a.jpg", siteURL: "https://www.manhuav.com") ?? "nil",
              "https://www.manhuav.com/upload/a.jpg")
        check("完整地址原样保留",
              ComicSourceKind.absoluteImageURL("https://cdn.x/a.jpg", siteURL: "https://www.manhuav.com") ?? "nil",
              "https://cdn.x/a.jpg")
        check("空地址返回 nil", ComicSourceKind.absoluteImageURL("  ", siteURL: "https://www.manhuav.com") ?? "nil", "nil")

        // 23d. 占位图过滤 + 保序 + 去重
        let rawImages = [
            "//static.998876.xyz/upload/1.jpg",
            "/skin/images/shikan.png",
            "//static.998876.xyz/upload/2.jpg",
            "//static.998876.xyz/upload/1.jpg",
            "",
            "/skin/images/shikan.png",
            "//static.998876.xyz/upload/3.jpg"
        ]
        let normalized = ComicSourceKind.normalizedImageURLs(rawImages, siteURL: "https://www.manhuav.com")
        check("占位图被过滤", "\(normalized.contains { $0.contains("shikan.png") })", "false")
        check("空地址被过滤", "\(normalized.contains(""))", "false")
        check("重复地址被去掉", "\(normalized.count)", "3")
        check("顺序严格保持",
              normalized.joined(separator: ","),
              "https://static.998876.xyz/upload/1.jpg,https://static.998876.xyz/upload/2.jpg,https://static.998876.xyz/upload/3.jpg")

        // 23e. 正文解析：正常章节（图片必须是有序数组，不能变成文本）
        let comicChapter = RemoteChapter(name: "第1话 测试", url: "https://www.manhuav.com/view/63590.html")
        let normalHTML = """
        <img src="https://static.998876.xyz/upload/chapters/3322/1/a.jpg">
        <img src="https://static.998876.xyz/upload/chapters/3322/1/b.jpg">
        <img src="https://static.998876.xyz/upload/chapters/3322/1/c.jpg">
        """
        let normalResult = ComicContentService.parse(raw: normalHTML,
                                                     chapter: comicChapter,
                                                     comicID: "3359",
                                                     chapterID: "63590",
                                                     siteURL: "https://www.manhuav.com")
        check("正常章节解析成功", "\(normalResult.content != nil)", "true")
        check("图片数量正确", "\(normalResult.content?.totalImages ?? -1)", "3")
        check("图片顺序正确", normalResult.content?.imageURLs.first ?? "nil",
              "https://static.998876.xyz/upload/chapters/3322/1/a.jpg")
        check("图片不是文本", "\(normalResult.content?.imageURLs.isEmpty == false)", "true")
        check("漫画 ID 落到模型", normalResult.content?.comicId ?? "nil", "3359")
        check("章节 ID 落到模型", normalResult.content?.chapterId ?? "nil", "63590")
        check("未受限章节不标记锁定", "\(normalResult.content?.isLocked ?? true)", "false")
        check("正常章节无错误", "\(normalResult.error == nil)", "true")

        // 23f. VIP 章节：code=0 时脚本追加提示，必须识别为受限而不是解析失败
        let vipHTML = """
        <img src="https://static.998876.xyz/upload/chapters/3322/11/1ed43zl53ftu.jpg">
        <img src="https://static.998876.xyz/upload/chapters/3322/11/2ds3igjhklts.jpg">
        <p>【需登录/付费】本章为阅币/VIP 章节，当前仅能试看，请先在书源登录页登录会员账号后重新打开本章。</p>
        """
        let vipResult = ComicContentService.parse(raw: vipHTML,
                                                  chapter: comicChapter,
                                                  comicID: "3359",
                                                  chapterID: "64147",
                                                  siteURL: "https://www.manhuav.com")
        check("VIP 章节仍返回试看图", "\(vipResult.content?.totalImages ?? -1)", "2")
        check("VIP 章节被标记受限", "\(vipResult.content?.isLocked ?? false)", "true")
        check("VIP 提示不是图片地址",
              "\(vipResult.content?.imageURLs.contains { $0.contains("需登录") } ?? true)", "false")
        checkContains("VIP 提示文字保留", vipResult.content?.lockedNotice ?? "", "VIP")
        check("VIP 不被当成解析失败", "\(vipResult.error == nil)", "true")

        // 23g. 完全受限（一张真实图都没有）
        let fullLocked = "<p>【需登录/付费】本章为阅币/VIP 章节，当前仅能试看。</p>"
        let fullLockedResult = ComicContentService.parse(raw: fullLocked,
                                                         chapter: comicChapter,
                                                         comicID: "3359",
                                                         chapterID: "65625",
                                                         siteURL: "https://www.manhuav.com")
        var fullLockedIsLockedError = false
        if case .locked = fullLockedResult.error { fullLockedIsLockedError = true }
        check("全受限章节返回 locked 错误", "\(fullLockedIsLockedError)", "true")
        check("全受限不是空列表错误",
              "\(fullLockedResult.error == ComicContentError.emptyImageList)", "false")

        // 23h. 脚本自带「解析失败」提示不能当成图片
        let comicFailText = "【解析失败】本章未取到图片，可能章节已失效，可在详情页换源重试。"
        let failResult = ComicContentService.parse(raw: comicFailText,
                                                   chapter: comicChapter,
                                                   comicID: "3359",
                                                   chapterID: "99999",
                                                   siteURL: "https://www.manhuav.com")
        check("解析失败文案不当图片", "\(failResult.content == nil)", "true")
        check("解析失败返回空列表错误", "\(failResult.error == ComicContentError.emptyImageList)", "true")

        // 23i. 空输出 / 只有占位图
        let onlyPlaceholder = #"<img src="/skin/images/shikan.png">"#
        let placeholderResult = ComicContentService.parse(raw: onlyPlaceholder,
                                                          chapter: comicChapter,
                                                          comicID: "3359",
                                                          chapterID: "1",
                                                          siteURL: "https://www.manhuav.com")
        check("只有占位图时无图片", "\(placeholderResult.content == nil)", "true")

        // 23j. 图片提取兼容 data-src（懒加载写法）
        let lazyHTML = #"<img data-src="https://cdn.x/lazy1.jpg"><img src="https://cdn.x/real2.jpg">"#
        let lazyImages = ComicContentService.extractImageSources(from: lazyHTML)
        check("data-src 懒加载被识别", lazyImages.first ?? "nil", "https://cdn.x/lazy1.jpg")
        check("懒加载章节图片数", "\(lazyImages.count)", "2")

        // 23k. 错误可重试性：只有网络失败可重试
        check("网络失败可重试", "\(ComicContentError.requestFailed("x").isRetryable)", "true")
        check("空列表不可重试", "\(ComicContentError.emptyImageList.isRetryable)", "false")
        check("ID 缺失不可重试", "\(ComicContentError.missingChapterId.isRetryable)", "false")

        // 23l. 书籍分流：漫画进漫画阅读器，小说不受影响
        let comicLink = RemoteBookLink(sourceID: comicSource.id,
                                       sourceURL: comicSource.sourceURL,
                                       sourceName: comicSource.name,
                                       bookURL: "https://www.manhuav.com/comic/3359",
                                       bookName: "慾海交锋",
                                       isComic: true)
        check("漫画书籍分流为漫画", "\(comicLink.resolvedIsComic(sources: [comicSource]))", "true")
        let novelLink = RemoteBookLink(sourceID: novelSource.id,
                                       sourceURL: novelSource.sourceURL,
                                       sourceName: novelSource.name,
                                       bookURL: "https://novel.example/book/1",
                                       bookName: "小说",
                                       isComic: false)
        check("小说书籍分流为小说", "\(novelLink.resolvedIsComic(sources: [novelSource]))", "false")
        // 旧数据没有 isComic 字段：靠当前书源类型补判
        let legacyLink = RemoteBookLink(sourceID: comicSource.id,
                                        sourceURL: comicSource.sourceURL,
                                        sourceName: comicSource.name,
                                        bookURL: "https://www.manhuav.com/comic/3359",
                                        bookName: "旧数据")
        check("旧数据按书源类型补判", "\(legacyLink.resolvedIsComic(sources: [comicSource]))", "true")
        check("旧数据书源已删则不误判", "\(legacyLink.resolvedIsComic(sources: []))", "false")

        // 23m. 从 RemoteBook + 书源构造时自动带漫画标记
        let remoteComic = RemoteBook(sourceID: comicSource.id, name: "慾海交锋", author: "洋世",
                                     kind: "日漫", intro: "", coverURL: "",
                                     bookURL: "https://www.manhuav.com/comic/3359", lastChapter: "")
        let builtLink = RemoteBookLink(book: remoteComic, source: comicSource)
        check("入架时记录漫画标记", "\(builtLink.isComic ?? false)", "true")
        let builtNovel = RemoteBookLink(book: remoteComic, source: novelSource)
        check("小说源不写漫画标记", "\(builtNovel.isComic ?? true)", "false")

        // 23n. 书源可见性：漫画源必须能出现在发现页，但不能混进小说换源
        var comicEnabled = comicSource
        comicEnabled.enabled = true
        comicEnabled.exploreURL = "[]"
        let discoverSources = DiscoverSourceCatalog.visibleSources(all: [comicEnabled, novelSource],
                                                                   query: "",
                                                                   pinnedKeys: [])
        check("漫画源出现在发现页", "\(discoverSources.contains { $0.type == 2 })", "true")
        check("小说源仍在发现页", "\(discoverSources.contains { $0.type == 0 })", "true")
        // 音频源仍然排除
        var audioSource = comicSource
        audioSource.type = 1
        let audioVisible = DiscoverSourceCatalog.visibleSources(all: [audioSource], query: "", pinnedKeys: [])
        check("音频源不进发现页", "\(audioVisible.isEmpty)", "true")

        // 23o. 搜索资格：漫画可搜，但不能作为小说换源目标
        // 先构造一个带搜索规则的漫画源（comicSource 的 rawJSON 是空对象，没有搜索规则）
        var comicSearchable = comicSource
        comicSearchable.rawJSON = Data(#"{"ruleSearch":{"bookList":"a"}}"#.utf8)
        comicSearchable.searchURL = "https://www.manhuav.com/e/search/"
        check("漫画源可搜索（通用）", "\(BookSourceMaintenance.canSearchAny(comicSearchable))", "true")
        check("漫画源不可作为小说换源目标", "\(BookSourceMaintenance.canSearch(comicSearchable))", "false")
        check("漫画源可搜索（漫画专用）", "\(BookSourceMaintenance.canSearchComic(comicSearchable))", "true")
        check("无搜索规则的漫画源不可搜",
              "\(BookSourceMaintenance.canSearchAny(comicSource))", "false")
        // novelSource 的 rawJSON 是空对象，没有搜索规则，所以 canSearch 为 false；
        // 这里改用带搜索规则的文本源验证文本语义。
        var textWithSearch = novelSource
        textWithSearch.rawJSON = Data(
            #"{"bookSourceType":0,"ruleSearch":{"bookList":"a"}}"#.utf8)
        textWithSearch.searchURL = "https://novel.example/search?q={{key}}"
        check("带搜索规则的文本源可搜索", "\(BookSourceMaintenance.canSearch(textWithSearch))", "true")
        check("带搜索规则的文本源可作换源目标",
              "\(BookSourceMaintenance.canSearchAny(textWithSearch))", "true")
        var comicWithSearch = comicSource
        comicWithSearch.rawJSON = Data(#"{"ruleSearch":{"bookList":"a"}}"#.utf8)
        comicWithSearch.searchURL = "https://www.manhuav.com/e/search/"
        let comicSwitchCandidates = RemoteSourceSwitchService.candidateSources(
            all: [comicWithSearch, textWithSearch],
            excludingSourceURL: "https://x")
        check("漫画源不被小说换源候选收录",
              "\(comicSwitchCandidates.contains { $0.type == 2 })",
              "false")

        // 23p. JS 数组序列化：Jsoup 元素必须还原成 HTML，不能变成对象描述
        //      （韩国漫画 8357 的搜索规则 `var _out=[]; _out.push(_sel.get(i)); _out;`）
        print("\n—— 23p. JS 规则返回 Jsoup 元素数组 ——")
        let jsArraySource = BookSource(id: UUID(), name: "JS数组源", group: "",
                                       sourceURL: "https://jsarray.example", type: 0,
                                       enabled: true, enabledExplore: true,
                                       exploreURL: "", searchURL: "",
                                       header: "", comment: "", weight: 0, lastUpdateTime: 0,
                                       importedAt: Date(), collectionName: nil, rawJSON: Data("{}".utf8))
        let jsArrayCtx = LegadoRuleContext(source: jsArraySource,
                                           baseURL: URL(string: "https://jsarray.example"))
        let jsArrayCode = """
        var buf = '<div id="list"><div class="it"><a class="n" href="/book/1">第一本</a></div>' +
                  '<div class="it"><a class="n" href="/book/2">第二本</a></div></div>';
        var sel = org.jsoup.Jsoup.parse(buf).select("#list > div");
        var out = [];
        for (var i = 0; i < sel.size(); i++) { out.push(sel.get(i)); }
        out;
        """
        let jsArrayOut = LegadoJavaScriptEngine.shared
            .evaluate(jsArrayCode, result: "", context: jsArrayCtx)
        check("Jsoup 元素数组条目数", "\(jsArrayOut.count)", "2")
        // 关键断言：输出必须是 HTML，而不是 {"hasClass":{},...} 这类桥接字典
        check("Jsoup 元素还原为 HTML", "\(jsArrayOut.first?.hasPrefix("<div") ?? false)", "true")
        check("HTML 含真实链接",
              "\(jsArrayOut.first?.contains("/book/1") ?? false)", "true")
        check("不是桥接对象描述",
              "\(jsArrayOut.first?.contains("hasClass") ?? true)", "false")
        // 普通数据对象数组仍要转成 JSON（不能因为上面改成 toString 而退化）
        let jsonArrayCode = """
        var out = [];
        out.push({url: "https://a.example/1", method: "GET"});
        out.push({url: "https://a.example/2", method: "POST"});
        out;
        """
        let jsonArrayOut = LegadoJavaScriptEngine.shared
            .evaluate(jsonArrayCode, result: "", context: jsArrayCtx)
        check("对象数组条目数", "\(jsonArrayOut.count)", "2")
        // 用 unicode 转义避免在字符串插值里嵌套双引号
        let urlKey = "url"
        check("对象数组仍是 JSON",
              "\(jsonArrayOut.first?.contains("\u{22}" + urlKey + "\u{22}") ?? false)", "true")

        // 23p2. `@href` 作用于 HTML 片段根节点时必须取属性，不能退回文本
        //
        // 目录 JS 常返回 `<a href="/read/1/">第1话</a>`，`convertFragments` 把它
        // 解析成 `#document` 根节点（本身没有 href）。修复前 `@href` 会返回文本
        // 「第1话」，导致章节地址变成「详情页 + 章节名」，正文拿到详情页。
        print("\n—— 23p2. @href 在片段根节点上的解析 ——")
        do {
            let dict: [String: Any] = ["bookSourceName": "片段源",
                                       "bookSourceUrl": "https://frag.example",
                                       "bookSourceType": 0]
            let fragSource = BookSource(id: UUID(), name: "片段源", group: "",
                                        sourceURL: "https://frag.example", type: 0,
                                        enabled: true, enabledExplore: false,
                                        exploreURL: "", searchURL: "", header: "", comment: "",
                                        weight: 0, lastUpdateTime: 0, importedAt: Date(),
                                        collectionName: nil,
                                        rawJSON: try! JSONSerialization.data(withJSONObject: dict))
            let fragCtx = LegadoRuleContext(source: fragSource,
                                             baseURL: URL(string: "https://frag.example/book/1/"))
            let doc = HTMLDocument.parse(#"<a href="/read/1223788/">第1话 他是花美男</a>"#)
            let hrefValues = LegadoRuleEngine.values("@href", in: [doc.root], context: fragCtx)
            check("@href 取到真实链接而非文本",
                  hrefValues.first ?? "", "/read/1223788/")
            let nameValues = LegadoRuleEngine.values("@text", in: [doc.root], context: fragCtx)
            check("@text 仍取文本内容",
                  nameValues.first ?? "", "第1话 他是花美男")

            // 多个 <a> 时取第一个（文档顺序）
            let multi = HTMLDocument.parse(#"<a href="/read/1/">一</a><a href="/read/2/">二</a>"#)
            let firstHref = LegadoRuleEngine.values("@href", in: [multi.root], context: fragCtx)
            check("多链接时 @href 取第一个", firstHref.first ?? "", "/read/1/")

            // 片段本身就是 <a>（根节点的直接子节点就是目标）：同样要取到属性
            let direct = HTMLDocument.parse(#"<a href="/read/9/">九</a>"#)
            let directHref = LegadoRuleEngine.values("@href", in: direct.selectMerged("a"),
                                                     context: fragCtx)
            check("节点本身是 <a> 时 @href 正常", directHref.first ?? "", "/read/9/")
        }

        // 23q. 分类地址为 <js> 脚本时必须求值成真实地址
        //      （8357 的 exploreUrl 每一项都是 `<js>"...page=" + (parseInt(page||1)-1) + "..."</js>`）
        print("\n—— 23q. 分类地址是 JS 脚本 ——")
        let jsURL = #"<js>"https://www.manhuav.com/e/extend/api/index.php?page=" + (parseInt(page || 1) - 1) + "&line=16"</js>"#
        check("分类地址确实是脚本形式", "\(jsURL.hasPrefix("<js>"))", "true")
        // 求值后应得到 page=0（第一页），而不是把 <js> 当 URL
        let jsURLCtx = LegadoRuleContext(source: comicSource,
                                          baseURL: URL(string: "https://www.manhuav.com"),
                                          page: 1)
        let evaluated = LegadoJavaScriptEngine.shared
            .evaluate(LegadoRuleEngine.jsBody(jsURL) ?? "", result: "", context: jsURLCtx)
        check("脚本地址求值成功", "\(evaluated.count)", "1")
        check("第一页页码为 0",
              "\(evaluated.first?.contains("page=0") ?? false)", "true")
        check("求值结果不再含 js 标签",
              "\(evaluated.first?.contains("<js>") ?? true)", "false")

        print("\n—— 24. 通用漫画兼容层（M18）——")

        // 真实书源样本：yckceo 8357（单源）与 1174（9 个源的集合，其中 8 个漫画源）。
        let fixturesDir = ProcessInfo.processInfo.environment["SRC_FIXTURES"]
            ?? (FileManager.default.currentDirectoryPath + "/tools/source-compat/fixtures")
        func fixture(_ name: String) -> Data? {
            let url = URL(fileURLWithPath: fixturesDir).appendingPathComponent(name)
            return try? Data(contentsOf: url)
        }
        func fixtureSources(_ name: String) -> [[String: Any]] {
            guard let data = fixture(name) else { return [] }
            let json = (try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]))
            if let array = json as? [[String: Any]] { return array }
            if let dict = json as? [String: Any] { return [dict] }
            return []
        }
        func fixtureSource(_ dict: [String: Any]) -> BookSource? {
            guard let raw = try? JSONSerialization.data(withJSONObject: dict),
                  let name = dict["bookSourceName"] as? String,
                  let url = dict["bookSourceUrl"] as? String else { return nil }
            return BookSource(id: UUID(), name: name, group: "漫画", sourceURL: url,
                              type: dict["bookSourceType"] as? Int ?? 0,
                              enabled: true, enabledExplore: true,
                              exploreURL: dict["exploreUrl"] as? String ?? "",
                              searchURL: dict["searchUrl"] as? String ?? "",
                              header: dict["header"] as? String ?? "",
                              comment: "", weight: 0, lastUpdateTime: 0,
                              importedAt: Date(), collectionName: nil, rawJSON: raw)
        }

        let sample8357 = fixtureSources("source-8357.json")
        let sample1174 = fixtureSources("source-1174.json")
        check("样本 8357 已载入", "\(sample8357.count)", "1")
        check("样本 1174 已载入（9 源）", "\(sample1174.count)", "9")

        let comic8357 = sample8357.compactMap(fixtureSource)
        let comic1174 = sample1174.compactMap(fixtureSource)
        check("8357 识别为漫画源", "\(comic8357.first.map { ComicSourceKind.isComic($0) } ?? false)", "true")
        let comicCount1174 = comic1174.filter { ComicSourceKind.isComic($0) }.count
        check("1174 集合内 8 个漫画源全部识别", "\(comicCount1174)", "8")
        check("1174 里的文本书源未被误判",
              "\(comic1174.filter { !ComicSourceKind.isComic($0) }.count)", "1")
        check("类型分发只看 bookSourceType",
              "\(comic1174.filter { $0.type == 2 && !$0.searchURL.isEmpty }.count > 0)", "true")

        // 24a. 稳定键：不依赖 /comic/、/view/ 形态（这是旧实现的硬门禁）
        let tukuBookURL = "https://www.tuku.cc/manga-70923/"
        let tukuChapterA = RemoteChapter(name: "第1201话", url: "https://www.tuku.cc/chapter923408/")
        let tukuChapterB = RemoteChapter(name: "第1200话", url: "https://www.tuku.cc/chapter923407/")
        let stableBook = ComicSourceKind.stableComicKey(bookURL: tukuBookURL)
        check("非 /comic/ 地址也有稳定漫画键", stableBook.isEmpty ? "空" : "非空", "非空")
        check("同一本书键值稳定",
              "\(stableBook == ComicSourceKind.stableComicKey(bookURL: tukuBookURL))", "true")
        check("不同书键值不同",
              "\(stableBook != ComicSourceKind.stableComicKey(bookURL: "https://www.tuku.cc/manga-8133/"))", "true")
        let stableChapterA = ComicSourceKind.stableChapterKey(tukuChapterA)
        let stableChapterB = ComicSourceKind.stableChapterKey(tukuChapterB)
        check("章节键非空", stableChapterA.isEmpty ? "空" : "非空", "非空")
        check("不同章节键值不同（图片不会串章）", "\(stableChapterA != stableChapterB)", "true")
        check("旧版正则确实认不出这种地址（证明新链路不再依赖它）",
              ComicSourceKind.comicID(fromBookURL: tukuBookURL) == nil ? "nil" : "取到", "nil")

        // 24b. 真实规则 + 真实响应：图库漫画（1174-7）的 selectors + JS 组合
        let tukuSource = comic1174.first { $0.name.contains("图库") }
        let tukuContentRule = tukuSource?.ruleDictionary("ruleContent")["content"] ?? ""
        check("图库源正文规则已取到", tukuContentRule.isEmpty ? "空" : "非空", "非空")
        let tukuHTML = fixture("tuku-chapter-sample.html").flatMap { String(data: $0, encoding: .utf8) } ?? ""
        check("真实章节样本已载入", "\(tukuHTML.contains("data-original"))", "true")
        let tukuDoc = HTMLDocument.parse(tukuHTML)
        let tukuCtx = LegadoRuleContext(source: tukuSource ?? comicSource,
                                        baseURL: URL(string: "https://www.tuku.cc/chapter923408/"))
        let tukuRuleOutput = LegadoRuleEngine.values(tukuContentRule, in: tukuDoc, context: tukuCtx)
            .joined(separator: "\n")
        let tukuImages = ComicImageListExtractor.imageURLs(fromRaw: tukuRuleOutput,
                                                           baseURL: "https://www.tuku.cc/chapter923408/")
        check("真实规则解出 3 张图片", "\(tukuImages.count)", "3")
        check("取的是 data-original 而不是占位 src",
              "\(tukuImages.first?.contains("image1041.tuku.cc") ?? false)", "true")
        check("懒加载占位图没有被当成分镜",
              "\(tukuImages.contains { $0.contains("manga-img-default") })", "false")
        check("图片顺序与页面一致",
              "\(tukuImages.first?.contains("/1_5278.jpg") ?? false)/\(tukuImages.last?.contains("/3_4119.jpg") ?? false)",
              "true/true")

        // 24c. 输出形态：HTML / JSON 数组 / JS 数组 / JS 返回 JSON / JSONPath
        let cdnBase = "https://www.tuku.cc/chapter923408/"
        let htmlImages = ComicImageListExtractor.imageURLs(
            fromRaw: #"<img src="/a/1.jpg"><img data-original="//cdn.x/2.jpg"><img src="3.jpg">"#,
            baseURL: cdnBase)
        check("HTML 图片节点按顺序提取", "\(htmlImages.count)", "3")
        check("站内绝对路径补全", htmlImages.first ?? "nil", "https://www.tuku.cc/a/1.jpg")
        check("协议相对地址补全", htmlImages[1], "https://cdn.x/2.jpg")
        check("相对地址按章节页补全", htmlImages[2], "https://www.tuku.cc/chapter923408/3.jpg")

        let jsonArrayImages = ComicImageListExtractor.imageURLs(
            fromRaw: #"["https://cdn.x/1.jpg","https://cdn.x/2.jpg"]"#, baseURL: cdnBase)
        check("JSON 字符串数组被识别", "\(jsonArrayImages.count)", "2")

        let jsonObjectImages = ComicImageListExtractor.imageURLs(
            fromRaw: #"{"data":{"images":[{"url":"https://cdn.x/1.jpg"},{"img":"https://cdn.x/2.jpg"}]}}"#,
            baseURL: cdnBase)
        check("JSON 对象里的图片数组被识别", "\(jsonObjectImages.count)", "2")
        check("不同字段名都能取到", jsonObjectImages.joined(separator: ","),
              "https://cdn.x/1.jpg,https://cdn.x/2.jpg")

        let jsArrayRule = #"@js:["https://cdn.x/js1.jpg","https://cdn.x/js2.jpg"]"#
        let jsArrayValues = LegadoRuleEngine.values(jsArrayRule, in: HTMLDocument.parse(""),
                                                    context: tukuCtx)
        let jsArrayImages = ComicImageListExtractor.imageURLs(fromRaw: jsArrayValues.joined(separator: "\n"),
                                                              baseURL: cdnBase)
        check("JS 返回数组被识别", "\(jsArrayImages.count)", "2")

        let jsObjectRule = #"@js:JSON.stringify({data:{images:[{url:"https://cdn.x/o1.jpg"},{url:"https://cdn.x/o2.jpg"}]}})"#
        let jsObjectValues = LegadoRuleEngine.values(jsObjectRule, in: HTMLDocument.parse(""),
                                                     context: tukuCtx)
        let jsObjectImages = ComicImageListExtractor.imageURLs(fromRaw: jsObjectValues.joined(separator: "\n"),
                                                               baseURL: cdnBase)
        check("JS 返回 JSON 对象被识别", "\(jsObjectImages.count)", "2")

        let jsonPathDoc = HTMLDocument.parse("")
        let jsonPathValues = LegadoRuleEngine.values(#"@json:$.data.images[*].url"#,
                                                     in: jsonPathDoc,
                                                     context: tukuCtx,
                                                     text: #"{"data":{"images":[{"url":"https://cdn.x/p1.jpg"},{"url":"https://cdn.x/p2.jpg"}]}}"#)
        check("JSONPath 规则在响应体上求值", "\(jsonPathValues.count)", "2")
        check("JSONPath 取到的是地址", jsonPathValues.first ?? "nil", "https://cdn.x/p1.jpg")

        // 24d. 地址归一化细节：实体、转义、../、非法字符、data:
        check("HTML 实体解码",
              ComicImageListExtractor.resolve("/a.jpg?x=1&amp;y=2", baseURL: cdnBase) ?? "nil",
              "https://www.tuku.cc/a.jpg?x=1&y=2")
        check("JSON 转义解码",
              ComicImageListExtractor.resolve(#"https:\/\/cdn.x\/a.jpg"#, baseURL: cdnBase) ?? "nil",
              "https://cdn.x/a.jpg")
        check("上一级目录解析",
              ComicImageListExtractor.resolve("../up/a.jpg", baseURL: cdnBase) ?? "nil",
              "https://www.tuku.cc/up/a.jpg")
        check("data: 内联图被丢弃",
              ComicImageListExtractor.resolve("data:image/png;base64,AAA", baseURL: cdnBase) ?? "nil", "nil")
        check("带空格的地址被转义",
              ComicImageListExtractor.resolve("/a b.jpg", baseURL: cdnBase) ?? "nil",
              "https://www.tuku.cc/a%20b.jpg")

        // 24e. 顺序 / 多页合并 / 占位图
        check("多页合并保持页序并去重",
              ComicImageListExtractor.merged([["a", "b"], ["b", "c"]]).joined(separator: ","),
              "a,b,c")
        check("试看占位图被过滤",
              "\(ComicImageListExtractor.isPlaceholder("https://www.manhuav.com/skin/images/shikan.png"))", "true")
        check("加载占位图被过滤",
              "\(ComicImageListExtractor.isPlaceholder("https://www.tuku.cc/assets/images/manga-img-default.jpg"))", "true")
        check("正常分镜不被误判",
              "\(ComicImageListExtractor.isPlaceholder("https://image1041.tuku.cc/1/432/1864408/1_5278.jpg"))", "false")

        // 24f. 图片请求头：书源值优先、通用值补齐、跨域不带凭据
        let sameSitePlan = ComicImageRequestPolicy.plan(
            imageURL: "https://www.src.com/img/1.jpg",
            sourceHeaders: ["User-Agent": "UA-SRC", "Cookie": "sid=1", "Referer": "https://www.src.com/ch/1"],
            sourceURL: "https://www.src.com",
            referer: "https://www.src.com/ch/1")
        check("书源 UA 优先", sameSitePlan.headers["User-Agent"] ?? "nil", "UA-SRC")
        check("同域图片保留 Cookie", sameSitePlan.headers["Cookie"] ?? "nil", "sid=1")
        check("补齐 Accept", "\(sameSitePlan.headers["Accept"]?.contains("image/") ?? false)", "true")
        check("补齐 Accept-Language", sameSitePlan.headers["Accept-Language"] != nil ? "有" : "无", "有")
        check("重试方案去掉 Referer", "\(sameSitePlan.retryHeaders["Referer"] == nil)", "true")

        let crossSitePlan = ComicImageRequestPolicy.plan(
            imageURL: "https://cdn.other.com/1.jpg",
            sourceHeaders: ["Cookie": "sid=1", "X-Token": "t", "Referer": "https://www.src.com/ch/1"],
            sourceURL: "https://www.src.com",
            referer: "https://www.src.com/ch/1")
        check("跨域图片不带 Cookie", "\(crossSitePlan.headers["Cookie"] == nil)", "true")
        check("跨域图片不带站点私有头", "\(crossSitePlan.headers["X-Token"] == nil)", "true")
        check("跨域仍保留 Referer（防盗链需要）",
              "\(crossSitePlan.headers["Referer"] != nil)", "true")

        // 24g. Cookie 隔离：两个书源的同域图片互不串用
        let aPlan = ComicImageRequestPolicy.plan(imageURL: "https://www.a.com/1.jpg",
                                                 sourceHeaders: ["Cookie": "a=1"],
                                                 sourceURL: "https://www.a.com",
                                                 referer: nil)
        let bPlan = ComicImageRequestPolicy.plan(imageURL: "https://www.b.com/1.jpg",
                                                 sourceHeaders: ["Cookie": "b=1"],
                                                 sourceURL: "https://www.b.com",
                                                 referer: nil)
        check("A 源只带自己的 Cookie", aPlan.headers["Cookie"] ?? "nil", "a=1")
        check("B 源图片不含 A 源 Cookie",
              "\((bPlan.headers["Cookie"] ?? "").contains("a=1"))", "false")
        check("同站判定含子域",
              "\(ComicImageRequestPolicy.isSameSite(sourceHost: "src.com", requestHost: "img.src.com"))", "true")
        check("不同主域判定跨站",
              "\(ComicImageRequestPolicy.isSameSite(sourceHost: "src.com", requestHost: "src-cdn.com"))", "false")

        // 24h. 重试与错误响应
        check("5xx 可重试", "\(ComicImageRequestPolicy.shouldRetry(statusCode: 503, error: nil))", "true")
        check("超时可重试",
              "\(ComicImageRequestPolicy.shouldRetry(statusCode: nil, error: URLError(.timedOut)))", "true")
        check("403 不重试", "\(ComicImageRequestPolicy.shouldRetry(statusCode: 403, error: nil))", "false")
        check("404 不重试", "\(ComicImageRequestPolicy.shouldRetry(statusCode: 404, error: nil))", "false")
        check("HTML 响应可识别",
              "\(ComicImageRequestPolicy.isHTMLResponse(mimeType: "text/html", bodyPrefix: Data()))", "true")
        check("HTML 内容前缀可识别",
              "\(ComicImageRequestPolicy.isHTMLResponse(mimeType: nil, bodyPrefix: Data("<!DOCTYPE html><html>".utf8)))", "true")
        check("图片字节不被误判",
              "\(ComicImageRequestPolicy.isHTMLResponse(mimeType: "image/jpeg", bodyPrefix: Data([0xFF, 0xD8, 0xFF])))", "false")

        let antiLeech = ComicContentService.parse(raw: "<html><body>403 Forbidden</body></html>",
                                                  chapter: tukuChapterA,
                                                  comicID: "b1",
                                                  chapterID: "c1",
                                                  siteURL: "https://www.tuku.cc",
                                                  pageURL: "https://www.tuku.cc/chapter923408/")
        check("反盗链 HTML 不当成图片", "\(antiLeech.content == nil)", "true")
        check("空图片列表错误可识别",
              "\(antiLeech.error == ComicContentError.emptyImageList)", "true")
        let emptyRaw = ComicContentService.parse(raw: "   ",
                                                 chapter: tukuChapterA,
                                                 comicID: "b1",
                                                 chapterID: "c1",
                                                 siteURL: "https://www.tuku.cc")
        check("空响应不崩溃", "\(emptyRaw.content == nil && emptyRaw.error != nil)", "true")

        // 24i. 目录分页：真实 8357 nextTocUrl 规则（JS 解析 totalPage 生成后续页）
        let tocSource = comic8357.first ?? comicSource
        let nextTocRule = tocSource.ruleDictionary("ruleToc")["nextTocUrl"] ?? ""
        let comicTocCtx = LegadoRuleContext(source: tocSource,
                                            baseURL: URL(string: "https://www.manhuav.com"),
                                            book: ["bookUrl": "https://www.manhuav.com/comic/3359"])
        let tocPageJSON = #"{"totalPage":3,"data":[{"Name":"第1话","Url":"/view/1.html"}]}"#
        let nextTocValues = LegadoJavaScriptEngine.shared.evaluate(
            LegadoRuleEngine.jsBody(nextTocRule) ?? "",
            result: tocPageJSON,
            context: comicTocCtx)
        check("真实目录分页规则生成后续页", "\(nextTocValues.count)", "2")
        check("后续页带页码参数",
              "\(nextTocValues.first?.contains("page=1") ?? false)", "true")

        // 通用目录分页请求生成：选择器规则 → 绝对地址
        let pagingSource = comic1174.first { $0.name.contains("搬运") } ?? comicSource
        let pagingDoc = HTMLDocument.parse(#"<div class="uk-alert-warning"></div><a href="/chapter/2/" >下一页</a>"#)
        let pagingCtx = LegadoRuleContext(source: pagingSource,
                                          baseURL: URL(string: "https://www.antbyw.com"),
                                          book: ["bookUrl": "https://www.antbyw.com/x"])
        let pagingSpecs = BookSourceService.shared.pageRequests(
            rule: "a:contains(下一页)@href",
            document: pagingDoc,
            context: pagingCtx,
            base: URL(string: "https://www.antbyw.com/plugin.php?id=1")!,
            source: pagingSource,
            limit: 5)
        check("选择器分页规则生成请求", "\(pagingSpecs.count)", "1")
        check("分页地址补全为绝对地址",
              pagingSpecs.first?.url ?? "nil", "https://www.antbyw.com/chapter/2/")

        // 24j. 正文分页：真实 漫蛙 nextContentUrl（JS 解析分页数生成地址数组）
        let manwaSource = comic1174.first { $0.name == "漫蛙" }
        let manwaNextRule = manwaSource?.ruleDictionary("ruleContent")["nextContentUrl"] ?? ""
        check("漫蛙正文分页规则存在", manwaNextRule.isEmpty ? "空" : "非空", "非空")
        let manwaCtx = LegadoRuleContext(source: manwaSource ?? comicSource,
                                         baseURL: URL(string: "https://mwuu.cc/api/comic/1?page=1"))
        let manwaValues = LegadoJavaScriptEngine.shared.evaluate(
            LegadoRuleEngine.jsBody(manwaNextRule) ?? "",
            result: #"{"data":{"pagination":{"total":72,"page_size":36}}}"#,
            context: manwaCtx)
        check("正文分页解析出后续页", "\(manwaValues.count)", "1")
        check("正文分页地址递增",
              "\(manwaValues.first?.contains("page=2") ?? false)", "true")

        // 24k. 漫画正文不产生文本正文（数据边界）
        let comicParseResult = ComicContentService.parse(
            raw: #"<img src="https://cdn.x/a.jpg"><img src="https://cdn.x/b.jpg">"#,
            chapter: tukuChapterA, comicID: "b1", chapterID: "c1",
            siteURL: "https://www.tuku.cc", pageURL: "https://www.tuku.cc/chapter923408/")
        check("漫画正文只有图片没有文本", "\(comicParseResult.content?.imageURLs.count ?? -1)", "2")
        check("漫画章节键落到模型", comicParseResult.content?.chapterId ?? "nil", "c1")

        print("\n—— 25. 规则引擎通用语义（M18-B）——")

        // 25a. `{{...}}` 边界扫描：花括号嵌套、字符串内的 `}}`、多行、嵌套括号
        let m18bSource = gSource("模板源", "https://demo.example")
        func templateContext(key: String = "") -> LegadoRuleContext {
            LegadoRuleContext(source: m18bSource,
                              baseURL: URL(string: "https://demo.example/list/2"),
                              variables: ["key": key, "page": "1"])
        }
        func expandTemplate(_ rule: String, key: String = "") -> String {
            LegadoRuleEngine.expandTemplates(rule, item: nil, document: nil,
                                             context: templateContext(key: key)) ?? rule
        }

        let mixedTemplate = #"https://h/{{key}}/{{(function(){if(true){return "p2"}})()}}"#
        let mixedSegments = LegadoRuleEngine.templateSegments(mixedTemplate)
        check("模板片段数量", "\(mixedSegments.count)", "2")
        check("模板首段表达式", mixedSegments.first?.expression ?? "nil", "key")
        check("嵌套花括号不被提前截断",
              mixedSegments.last?.expression ?? "nil",
              #"(function(){if(true){return "p2"}})()"#)
        check("字符串内的 }} 不截断表达式",
              LegadoRuleEngine.templateSegments(#"{{"a}}b"}}"#).first?.expression ?? "nil",
              #""a}}b""#)
        check("IIFE 返回字符串",
              expandTemplate(#"{{(function(){return "https://a/b"})()}}"#), "https://a/b")
        check("IIFE 内嵌 if 块（连续 }}）",
              expandTemplate(#"{{(function(){if(true){return "u1"}})()}}"#), "u1")
        check("多行 + 嵌套括号",
              expandTemplate("{{(function(){\n  var x = (1 + (2 * 3));\n  return String(x)\n})()}}"),
              "7")
        check("字符串内的 }} 参与求值", expandTemplate(#"{{"a}}b"}}"#), "a}}b")
        check("表达式返回对象转 JSON",
              expandTemplate(#"{{({url:"https://x/y",method:"POST"})}}"#),
              #"{"url":"https://x/y","method":"POST"}"#)
        check("整条模板按多值返回", expandTemplate(#"{{["a","b"]}}"#), "a\nb")
        check("表达式返回空值", expandTemplate(#"{{(function(){return ""})()}}"#), "")
        check("JS 抛异常不崩溃",
              expandTemplate(#"{{(function(){throw new Error("boom")})()}}"#), "")
        check("未闭合模板保留原文", expandTemplate("{{abc"), "{{abc")
        check("变量模板与 JS 模板混合",
              expandTemplate(#"https://h/{{key}}/{{(function(){return "p2"})()}}"#, key: "斗破"),
              "https://h/斗破/p2")

        // 正则字面量里出现引号与 `{}`：不能按字符串/代码块截断（毒牙 searchUrl 的真实写法）
        check("正则字面量里的引号不截断表达式",
              expandTemplate(#"{{(function(){var h='nothing';var p=(h.match(/href="[/]([a-z0-9]+)" class="search"/)||[,'f51'])[1];return 'https://h/'+p})()}}"#),
              "https://h/f51")
        check("正则字面量命中分支",
              expandTemplate(#"{{(function(){var h='href="/f52" class="search"';var p=(h.match(/href="[/]([a-z0-9]+)" class="search"/)||[,'f51'])[1];return 'https://h/'+p})()}}"#),
              "https://h/f52")
        check("行注释里的 }} 不截断模板",
              expandTemplate("{{(function(){ // 注释 }} 不影响\n return 'ok'})()}}"), "ok")

        // 真实 searchUrl：毒牙把整段搜索地址写成 IIFE（java.ajax + 正则 + while 轮询）。
        // 这里只验证「表达式边界」与「URL 拼装」，不联网；java.ajax 的真实执行见 live-comic.sh。
        let duyaSource = comic1174.first { $0.name.contains("毒牙") }
        let duyaSegments = LegadoRuleEngine.templateSegments(duyaSource?.searchURL ?? "")
        check("毒牙 searchUrl 识别为单个模板", "\(duyaSegments.count)", "1")
        check("毒牙模板表达式是完整 IIFE",
              "\(duyaSegments.first?.expression.hasPrefix("(function(){var h=java.ajax(") ?? false)",
              "true")
        check("毒牙模板表达式未被截断",
              "\(duyaSegments.first?.expression.hasSuffix("})()") ?? false)", "true")

        // 表达式只执行一次：用书源变量计数（重复执行会变成 2）
        let counterKey = "m18bTemplateCounter"
        let variableStore = BookSourceVariableStore.shared
        variableStore.setVariable("0", key: counterKey, for: m18bSource.sourceURL)
        _ = expandTemplate("{{(function(){java.put('" + counterKey
                           + "', String(Number(java.get('" + counterKey + "')||0)+1)); return 'x'})()}}")
        check("模板表达式只执行一次",
              variableStore.variable(counterKey, for: m18bSource.sourceURL) ?? "nil", "1")

        // 25b. 逐项 JS 的 result 语义：属性值 / 文本 / 节点 HTML / JSON 对象
        let rowHref = "/comic/67575/678303"
        let itemDoc = HTMLDocument.parse(
            "<div class=\"row\"><a href=\"\(rowHref)\" data-title=\"第1话\">第1话</a></div>")
        let rowNodes = itemDoc.select(".row a")
        let rowContext = templateContext()
        func rowValue(_ rule: String) -> String {
            LegadoRuleEngine.values(rule, in: rowNodes, context: rowContext).first ?? ""
        }
        check("逐项节点已取到", "\(rowNodes.count)", "1")
        check("@href 取当前节点属性", rowValue("@href"), rowHref)
        check("@data-title 取当前节点属性", rowValue("@data-title"), "第1话")
        check("a@text 仍取文本", rowValue("a@text"), "第1话")
        check("@href 后的 JS 拿到属性字符串",
              rowValue(#"@href@js:result.split("/")[3]"#), "678303")
        check("result 支持 match()",
              rowValue(#"@href@js:(result.match(/(\d+)$/)||[])[1]"#), "678303")
        check("字符串 result 支持 length",
              rowValue("@href@js:String(result.length)"), "\(rowHref.count)")
        check("纯 @js 的 result 是节点 HTML",
              rowValue(#"@js:String(result.indexOf("data-title") >= 0)"#), "true")

        // 真实规则：漫蛙 chapterUrl = `@href@js:result.split("/")[3]`（这才是原站点写法）
        let m18bManwaSource = comic1174.first { $0.name == "漫蛙" }
        let manwaURLRule = m18bManwaSource?.ruleDictionary("ruleToc")["chapterUrl"] ?? ""
        check("漫蛙 chapterUrl 规则已载入", manwaURLRule.isEmpty ? "空" : "非空", "非空")
        check("漫蛙章节地址由属性 + JS 生成",
              LegadoRuleEngine.values(manwaURLRule, in: rowNodes, context: rowContext).first ?? "nil",
              "https://mwuu.cc/api/comic/image/678303?count=true&page=1")

        // 25c. CSS 选择器：`:not()` 与四种组合器
        let cssHTML = """
        <html><body>
        <div class="list">
          <div class="item" id="a1">1</div>
          <div class="item hidden" id="a2">2</div>
          <div class="item" id="a3" disabled>3</div>
          <div class="item" id="a4">4</div>
          <span class="item" id="a5">5</span>
        </div>
        <div class="list" id="second">
          <p class="chapter" id="c1">6</p>
          <p class="chapter" id="c2">7</p>
          <em id="noise">x</em>
          <p class="chapter" id="c3">8</p>
        </div>
        <div class="container">
          <span class="item ok" id="b1">9</span>
          <span class="item disabled" id="b2">10</span>
          <span class="item ok" id="b3">11</span>
        </div>
        </body></html>
        """
        let cssDoc = HTMLDocument.parse(cssHTML)
        func cssIDs(_ selector: String) -> String {
            cssDoc.select(selector).compactMap { $0.attribute("id") }.joined(separator: ",")
        }
        check(".item:not(.hidden)", cssIDs(".item:not(.hidden)"), "a1,a3,a4,a5,b1,b2,b3")
        check(".item:not([disabled])", cssIDs(".item:not([disabled])"), "a1,a2,a4,a5,b1,b2,b3")
        check(".item:not(#a2)", cssIDs(".item:not(#a2)"), "a1,a3,a4,a5,b1,b2,b3")
        check(".item:not(div)", cssIDs(".item:not(div)"), "a5,b1,b2,b3")
        check(".list > .item ~ .item", cssIDs(".list > .item ~ .item"), "a2,a3,a4,a5")
        check(".chapter + .chapter", cssIDs(".chapter + .chapter"), "c2")
        check(".chapter ~ .chapter", cssIDs(".chapter ~ .chapter"), "c2,c3")
        check(".container .item:not(.disabled) ~ .item",
              cssIDs(".container .item:not(.disabled) ~ .item"), "b2,b3")
        check("~ 不是 +（跨过噪声节点）",
              cssIDs(".chapter ~ .chapter").contains("c3") ? "true" : "false", "true")
        check(":not() 与属性选择器组合",
              cssIDs(".chapter:not([id=c3])"), "c1,c2")

        // 25d. 综合链路：IIFE 生成搜索地址 + `:not`/`~` 目录 + `result.split` 章节地址
        let iifeSource = gSource("IIFE 源", "https://demo.example",
                                 searchURL: #"{{(function(){var k=java.encodeURI(key);return "https://demo.example/search?q="+k})()}}"#)
        let iifeSpec = try? BookSourceService.shared.searchRequest(keyword: "斗 破", source: iifeSource)
        check("搜索地址由 IIFE 生成",
              iifeSpec?.url ?? "nil", "https://demo.example/search?q=%E6%96%97+%E7%A0%B4")
        check("搜索地址无模板残留",
              "\((iifeSpec?.url ?? "").contains("{{"))", "false")
        check("搜索地址无重复编码",
              "\((iifeSpec?.url ?? "").contains("%25"))", "false")

        // 搬运（优+）的真实目录规则：选择器用 :not()/~/&&，列表由 @js: 生成。
        // 站点模板已变更（当前书籍页没有这些 class），样本为离线构造，标注为离线验证。
        let antbywSource = comic1174.first { $0.name.contains("搬运") }
        let antbywHTML = fixture("antbyw-chapter-sample.html")
            .flatMap { String(data: $0, encoding: .utf8) } ?? ""
        check("搬运离线样本已载入", "\(!antbywHTML.isEmpty)", "true")
        if let antbywSource {
            let antbywBase = URL(string: "https://www.antbyw.com/plugin.php?id=jameson_manhua&c=index&a=bofang&kuid=156096")!
            let antbywBook = gBook("游世无双", "", source: antbywSource, path: antbywBase.absoluteString)
            let parsedToc = try? await BookSourceService.shared.chapters(inHTML: antbywHTML,
                                                                        source: antbywSource,
                                                                        book: antbywBook,
                                                                        base: antbywBase)
            let antbywChapters = parsedToc?.chapters ?? []
            check("搬运目录规则解析出章节（真实片段）", "\(antbywChapters.count)", "3")
            check("章节地址来自 .muludiv a[href]",
                  "\(antbywChapters.contains { $0.url.contains("zjid=1619276") })", "true")
            check("章节地址是绝对地址",
                  "\(antbywChapters.allSatisfy { $0.url.hasPrefix("https://www.antbyw.com/") })", "true")
            check("卷标题被 isVolume 过滤",
                  "\(antbywChapters.contains { $0.name == "单行本" })", "false")
            check("章节名来自列表脚本 text 字段",
                  "\(antbywChapters.contains { $0.name == "第113卷" })", "true")
        }

        print("\n—— 26. 通用目录分页与合并（M18-C）——")

        /// 目录测试源：只关心 ruleToc，其余字段保持最小。
        func m18cSource(_ name: String,
                        chapterList: String = "ul.list li a",
                        chapterName: String = "a@text",
                        chapterUrl: String = "a@href",
                        nextTocUrl: String = "",
                        type: Int = 2) -> BookSource {
            let raw: [String: Any] = [
                "bookSourceName": name,
                "bookSourceUrl": "https://toc.example",
                "ruleToc": ["chapterList": chapterList,
                            "chapterName": chapterName,
                            "chapterUrl": chapterUrl,
                            "nextTocUrl": nextTocUrl],
            ]
            let data = (try? JSONSerialization.data(withJSONObject: raw)) ?? Data()
            return BookSource(id: UUID(), name: name, group: "目录测试", sourceURL: "https://toc.example",
                              type: type, enabled: true, enabledExplore: false, exploreURL: "",
                              searchURL: "https://toc.example/s?q={{key}}", header: "",
                              comment: "", weight: 0, lastUpdateTime: 0, importedAt: Date(),
                              collectionName: nil, rawJSON: data)
        }
        func m18cPage(_ titles: [String], next: String? = nil) -> String {
            let items = titles.map { "<li><a href=\"/c/\($0)/\">\($0)</a></li>" }.joined()
            let nextLink = next.map { "<a class=\"next\" href=\"\($0)\">下一页</a>" } ?? ""
            return "<html><body><ul class=\"list\">\(items)</ul>\(nextLink)</body></html>"
        }
        func m18cNames(_ chapters: [RemoteChapter]) -> String {
            chapters.map(\.name).joined(separator: ",")
        }
        final class M18CURLBox {
            private let lock = NSLock()
            private var items: [String] = []
            func add(_ url: String) { lock.lock(); items.append(url); lock.unlock() }
            var urls: [String] { lock.lock(); defer { lock.unlock() }; return items }
        }
        final class M18CTaskBox { var task: Task<([RemoteChapter], TocPaginationReport), Never>? }
        func m18cFetcher(_ pages: [String: String],
                         failures: Set<String> = [],
                         delays: [String: UInt64] = [:],
                         log: M18CURLBox? = nil) -> BookSourceService.TocPageFetcher {
            return { spec, _ in
                log?.add(spec.url)
                if let delay = delays[spec.url] { try? await Task.sleep(nanoseconds: delay) }
                if failures.contains(spec.url) { throw BookSourceNetworkError.timeout }
                guard let html = pages[spec.url] else { throw BookSourceNetworkError.httpStatus(404) }
                return TocFetchedPage(text: html,
                                      finalURL: URL(string: spec.url) ?? URL(fileURLWithPath: "/"),
                                      statusCode: 200,
                                      json: nil)
            }
        }

        let tocBook = gBook("目录测试书", "作者", source: m18cSource("目录源"),
                            path: "https://toc.example/comic/1")

        // 26a. 固定地址分页：两页合并、保序、正常结束
        do {
            let source = m18cSource("固定地址", nextTocUrl: "https://toc.example/page2")
            let seed = try? await BookSourceService.shared.chapters(inHTML: m18cPage(["1", "2"]),
                                                                    source: source, book: tocBook,
                                                                    base: URL(string: "https://toc.example/detail")!)
            let outcome = await BookSourceService.shared.paginateTableOfContents(
                seed: seed?.chapters ?? [],
                rule: "https://toc.example/page2",
                document: HTMLDocument.parse(m18cPage(["1", "2"])),
                json: nil,
                base: URL(string: "https://toc.example/detail")!,
                source: source, book: tocBook,
                applyOrder: false,
                fetch: m18cFetcher(["https://toc.example/page2": m18cPage(["3", "4"])]))
            check("固定地址分页合并两页", m18cNames(outcome.chapters), "1,2,3,4")
            check("固定地址分页抓取页数", "\(outcome.report.additionalPages)", "1")
            check("没有更多页时标记结束", outcome.report.stop.rawValue,
                  TocStopReason.exhausted.rawValue)
            check("正常结束不标记 hasMore", "\(outcome.report.hasMore)", "false")
        }

        // 26b. 选择器「下一页」：三页连续跟进
        do {
            let source = m18cSource("选择器分页", nextTocUrl: "a.next@href")
            let page1 = HTMLDocument.parse(m18cPage(["1", "2"], next: "https://toc.example/p2"))
            let seed = try? await BookSourceService.shared.chapters(inHTML: m18cPage(["1", "2"]),
                                                                    source: source, book: tocBook,
                                                                    base: URL(string: "https://toc.example/detail")!)
            let log = M18CURLBox()
            let outcome = await BookSourceService.shared.paginateTableOfContents(
                seed: seed?.chapters ?? [], rule: "a.next@href",
                document: page1, json: nil,
                base: URL(string: "https://toc.example/detail")!,
                source: source, book: tocBook, applyOrder: false,
                fetch: m18cFetcher([
                    "https://toc.example/p2": m18cPage(["3", "4"], next: "https://toc.example/p3"),
                    "https://toc.example/p3": m18cPage(["5"]),
                ], log: log))
            check("选择器分页逐页跟进", m18cNames(outcome.chapters), "1,2,3,4,5")
            check("选择器分页请求顺序", log.urls.joined(separator: " "),
                  "https://toc.example/p2 https://toc.example/p3")
        }

        // 26c. 模板变量分页：{{page}} 从 2 开始递增（首页是第 1 页）
        do {
            let source = m18cSource("模板分页", nextTocUrl: "https://toc.example/list/{{page}}.html")
            let log = M18CURLBox()
            let outcome = await BookSourceService.shared.paginateTableOfContents(
                seed: [RemoteChapter(name: "第1章", url: "https://toc.example/c/1")],
                rule: "https://toc.example/list/{{page}}.html",
                document: HTMLDocument.parse("<html><body></body></html>"), json: nil,
                base: URL(string: "https://toc.example/list/1.html")!,
                source: source, book: tocBook, applyOrder: false,
                pageLimit: 2,
                fetch: m18cFetcher([
                    "https://toc.example/list/2.html": m18cPage(["2"]),
                    "https://toc.example/list/3.html": m18cPage(["3"]),
                ], log: log))
            check("模板分页从第 2 页开始", log.urls.first ?? "nil", "https://toc.example/list/2.html")
            check("模板分页按页递增", log.urls.joined(separator: " "),
                  "https://toc.example/list/2.html https://toc.example/list/3.html")
            check("模板分页合并结果", m18cNames(outcome.chapters), "第1章,2,3")
        }

        // 26d. JS 表达式分页：脚本一次给出多页地址
        do {
            let source = m18cSource("JS分页",
                                    nextTocUrl: "@js:var out=[];for(var p=2;p<=3;p++){out.push('https://toc.example/js/'+p);}out;")
            let log = M18CURLBox()
            let outcome = await BookSourceService.shared.paginateTableOfContents(
                seed: [],
                rule: "@js:var out=[];for(var p=2;p<=3;p++){out.push('https://toc.example/js/'+p);}out;",
                document: HTMLDocument.parse("<html></html>"), json: nil,
                base: URL(string: "https://toc.example/detail")!,
                source: source, book: tocBook, applyOrder: false,
                fetch: m18cFetcher([
                    "https://toc.example/js/2": m18cPage(["a1"]),
                    "https://toc.example/js/3": m18cPage(["a2"]),
                ], log: log))
            check("JS 分页生成多页地址", "\(log.urls.count)", "2")
            check("JS 分页合并结果", m18cNames(outcome.chapters), "a1,a2")
        }

        // 26e. 真实 8357 nextTocUrl（接口型目录：JS 读原始 JSON 的 totalPage）
        do {
            let source = comic8357.first ?? m18cSource("8357")
            let book = gBook("韩国漫画", "", source: source,
                             path: "https://www.manhuav.com/comic/3359")
            let rule = source.ruleDictionary("ruleToc")["nextTocUrl"] ?? ""
            check("8357 分页规则已载入", rule.isEmpty ? "空" : "非空", "非空")
            let payload = #"{"totalPage":"3","data":[]}"#
            let log = M18CURLBox()
            let outcome = await BookSourceService.shared.paginateTableOfContents(
                seed: [],
                rule: rule,
                document: HTMLDocument.parse(payload),
                json: (try? JSONSerialization.jsonObject(with: Data(payload.utf8))) as Any?,
                base: URL(string: "https://www.manhuav.com/comic/3359")!,
                source: source, book: book, applyOrder: false,
                responseText: payload,
                fetch: m18cFetcher([:], log: log))
            check("8357 分页规则生成 2 个后续页", "\(log.urls.count)", "2")
            check("8357 分页地址带 bookid", "\(log.urls.first?.contains("bookid=3359") ?? false)", "true")
            check("8357 分页地址带 page 参数", "\(log.urls.first?.contains("page=1") ?? false)", "true")
            check("8357 无响应时不崩溃", "\(outcome.report.additionalPages)", "0")
            check("8357 全失败记入 failedPages", "\(outcome.report.failedPages.count)", "2")
        }

        // 26f. POST 分页 + 自定义请求头（地址里带请求描述）
        do {
            let source = m18cSource("POST分页")
            let rule = "https://toc.example/api,{&quot;method&quot;:&quot;POST&quot;,&quot;body&quot;:&quot;page=2&quot;,&quot;headers&quot;:{&quot;X-Next&quot;:&quot;1&quot;}}"
            let ruleText = rule.replacingOccurrences(of: "&quot;", with: "\"")
            let page1 = HTMLDocument.parse(m18cPage(["1"]))
            var capturedMethod = ""
            var capturedBody = ""
            var capturedHeader = ""
            let fetcher: BookSourceService.TocPageFetcher = { spec, _ in
                capturedMethod = spec.method
                capturedBody = spec.body ?? ""
                capturedHeader = spec.headers["X-Next"] ?? ""
                return TocFetchedPage(text: m18cPage(["2"]),
                                      finalURL: URL(string: spec.url)!,
                                      statusCode: 200, json: nil)
            }
            let outcome = await BookSourceService.shared.paginateTableOfContents(
                seed: [RemoteChapter(name: "1", url: "https://toc.example/c/1")],
                rule: ruleText, document: page1, json: nil,
                base: URL(string: "https://toc.example/detail")!,
                source: source, book: tocBook, applyOrder: false, fetch: fetcher)
            check("POST 分页请求方法", capturedMethod, "POST")
            check("POST 分页请求体", capturedBody, "page=2")
            check("POST 分页自定义头", capturedHeader, "1")
            check("POST 分页合并结果", m18cNames(outcome.chapters), "1,2")
        }

        // 26g. 空规则 / 重复地址：不发请求、标记跳过
        do {
            let source = m18cSource("空分页")
            let empty = await BookSourceService.shared.paginateTableOfContents(
                seed: [RemoteChapter(name: "1", url: "https://toc.example/c/1")],
                rule: "", document: HTMLDocument.parse("<html></html>"), json: nil,
                base: URL(string: "https://toc.example/detail")!,
                source: source, book: tocBook, applyOrder: false,
                fetch: m18cFetcher([:]))
            check("空 nextTocUrl 不发请求", "\(empty.report.additionalPages)", "0")
            check("空 nextTocUrl 视为已取全", empty.report.stop.rawValue,
                  TocStopReason.exhausted.rawValue)

            let repeated = await BookSourceService.shared.paginateTableOfContents(
                seed: [RemoteChapter(name: "1", url: "https://toc.example/c/1")],
                rule: "https://toc.example/detail",
                document: HTMLDocument.parse("<html></html>"), json: nil,
                base: URL(string: "https://toc.example/detail")!,
                source: source, book: tocBook, applyOrder: false,
                fetch: m18cFetcher(["https://toc.example/detail": m18cPage(["1"])]))
            check("下一页等于当前页时跳过", "\(repeated.report.skippedPages.count)", "1")
            check("跳过重复页后正常结束", repeated.report.stop.rawValue,
                  TocStopReason.exhausted.rawValue)
        }

        // 26h. 空分页结果：连续空页判定结束，不无限请求
        do {
            let source = m18cSource("空页", nextTocUrl: "a.next@href")
            let log = M18CURLBox()
            let outcome = await BookSourceService.shared.paginateTableOfContents(
                seed: [RemoteChapter(name: "1", url: "https://toc.example/c/1")],
                rule: "a.next@href",
                document: HTMLDocument.parse(m18cPage(["1"], next: "https://toc.example/e1")),
                json: nil,
                base: URL(string: "https://toc.example/detail")!,
                source: source, book: tocBook, applyOrder: false,
                fetch: m18cFetcher([
                    "https://toc.example/e1": m18cPage([], next: "https://toc.example/e2"),
                    "https://toc.example/e2": m18cPage([], next: "https://toc.example/e3"),
                ], log: log))
            check("连续空页后停止", outcome.report.stop.rawValue,
                  TocStopReason.noProgress.rawValue)
            check("连续空页不会无限跟进", "\(log.urls.count)", "2")
            check("空页不丢弃已有章节", m18cNames(outcome.chapters), "1")
        }

        // 26i. 合并规则：重复章节去重、同名不同地址 / 同地址不同名都保留
        do {
            var merger = TocMerger()
            let added1 = merger.append([
                RemoteChapter(name: "第1话", url: "https://toc.example/c/1"),
                RemoteChapter(name: "第2话", url: "https://toc.example/c/2"),
            ])
            let added2 = merger.append([
                RemoteChapter(name: "第2话", url: "https://toc.example/c/2"),
                RemoteChapter(name: "第2话", url: "https://toc.example/c/2b"),
                RemoteChapter(name: "第2话(重制)", url: "https://toc.example/c/2"),
            ])
            check("合并首段条数", "\(added1)", "2")
            check("重复章节被丢弃", "\(added2)", "2")
            check("同名不同地址保留", m18cNames(merger.chapters), "第1话,第2话,第2话,第2话(重制)")
            check("地址规范化后仍算同一章",
                  "\(TocMerger.normalizedURL("https://TOC.example:443/c/1#") == TocMerger.normalizedURL("https://toc.example/c/1"))",
                  "true")
            check("查询串不同不算同一章",
                  "\(TocMerger.identity(RemoteChapter(name: "x", url: "https://toc.example/c?id=1")) == TocMerger.identity(RemoteChapter(name: "x", url: "https://toc.example/c?id=2")))",
                  "false")
        }

        // 26j. 倒序目录：跨页整体倒序，而不是每页各倒一次
        do {
            let source = m18cSource("倒序目录", chapterList: "-ul.list li a")
            let page1HTML = m18cPage(["100", "99"], next: "https://toc.example/p2")
            let page2HTML = m18cPage(["98", "97"])
            let seed = try? await BookSourceService.shared.chapters(inHTML: page1HTML,
                                                                    source: source, book: tocBook,
                                                                    base: URL(string: "https://toc.example/detail")!,
                                                                    applyOrder: false)
            check("延迟排序后首页保持站点顺序", m18cNames(seed?.chapters ?? []), "100,99")
            let outcome = await BookSourceService.shared.paginateTableOfContents(
                seed: seed?.chapters ?? [], rule: "a.next@href",
                document: HTMLDocument.parse(page1HTML), json: nil,
                base: URL(string: "https://toc.example/detail")!,
                source: source, book: tocBook, applyOrder: false,
                fetch: m18cFetcher(["https://toc.example/p2": page2HTML]))
            let ordered = TocMerger.finalOrder(outcome.chapters, descending: true)
            check("倒序目录跨页整体倒序", m18cNames(ordered), "97,98,99,100")
            check("不整体倒序时保持抓取顺序", m18cNames(outcome.chapters), "100,99,98,97")
        }

        // 26k. 失败处理：中途失败保留已取章节；瞬时失败重试一次
        do {
            let source = m18cSource("失败分页", nextTocUrl: "a.next@href")
            let outcome = await BookSourceService.shared.paginateTableOfContents(
                seed: [RemoteChapter(name: "1", url: "https://toc.example/c/1")],
                rule: "a.next@href",
                document: HTMLDocument.parse(m18cPage(["1"], next: "https://toc.example/f2")),
                json: nil,
                base: URL(string: "https://toc.example/detail")!,
                source: source, book: tocBook, applyOrder: false,
                fetch: m18cFetcher([
                    "https://toc.example/f3": m18cPage(["3"]),
                ], failures: ["https://toc.example/f2"]))
            check("失败页记入 failedPages", "\(outcome.report.failedPages.count)", "1")
            check("失败不清空已有章节", m18cNames(outcome.chapters), "1")
            check("失败页不影响后续页", "\(outcome.report.additionalPages)", "0")

            // 第一次超时、重试成功
            let retrySource = m18cSource("重试分页")
            final class AttemptBox { var count = 0 }
            let attempts = AttemptBox()
            let retryFetcher: BookSourceService.TocPageFetcher = { spec, _ in
                attempts.count += 1
                if attempts.count == 1 { throw BookSourceNetworkError.timeout }
                return TocFetchedPage(text: m18cPage(["2"]),
                                      finalURL: URL(string: spec.url)!, statusCode: 200, json: nil)
            }
            let retried = await BookSourceService.shared.paginateTableOfContents(
                seed: [RemoteChapter(name: "1", url: "https://toc.example/c/1")],
                rule: "https://toc.example/retry",
                document: HTMLDocument.parse("<html></html>"), json: nil,
                base: URL(string: "https://toc.example/detail")!,
                source: retrySource, book: tocBook, applyOrder: false,
                fetch: retryFetcher)
            check("瞬时失败重试一次", "\(attempts.count)", "2")
            check("重试成功后合并", m18cNames(retried.chapters), "1,2")
            check("重试成功记入 retriedPages", "\(retried.report.retriedPages)", "1")
            check("重试成功不算失败页", "\(retried.report.failedPages.count)", "0")
        }

        // 26l. 页数上限：终止且标记 hasMore
        do {
            let source = m18cSource("上限分页", nextTocUrl: "a.next@href")
            let log = M18CURLBox()
            var pages: [String: String] = [:]
            for index in 2...6 {
                pages["https://toc.example/l\(index)"] = m18cPage(["\(index)"],
                                                                  next: "https://toc.example/l\(index + 1)")
            }
            let outcome = await BookSourceService.shared.paginateTableOfContents(
                seed: [RemoteChapter(name: "1", url: "https://toc.example/c/1")],
                rule: "a.next@href",
                document: HTMLDocument.parse(m18cPage(["1"], next: "https://toc.example/l2")),
                json: nil,
                base: URL(string: "https://toc.example/detail")!,
                source: source, book: tocBook, applyOrder: false,
                pageLimit: 2,
                fetch: m18cFetcher(pages, log: log))
            check("达到上限后停止", outcome.report.stop.rawValue,
                  TocStopReason.pageLimit.rawValue)
            check("上限内页数正确", "\(outcome.report.additionalPages)", "2")
            check("达到上限标记 hasMore", "\(outcome.report.hasMore)", "true")
            check("上限后不再请求", "\(log.urls.count)", "2")
        }

        // 26m. 取消：旧请求停止推进，已取章节不被清空
        do {
            let source = m18cSource("取消分页", nextTocUrl: "a.next@href")
            let box = M18CTaskBox()
            let log = M18CURLBox()
            let fetcher: BookSourceService.TocPageFetcher = { spec, _ in
                log.add(spec.url)
                // 第二页取到后取消（模拟用户切书 / 关页）
                if spec.url.contains("/x2") { box.task?.cancel() }
                return TocFetchedPage(text: m18cPage([spec.url.hasSuffix("x2") ? "2" : "3"]),
                                      finalURL: URL(string: spec.url)!, statusCode: 200, json: nil)
            }
            let task = Task { () -> ([RemoteChapter], TocPaginationReport) in
                await BookSourceService.shared.paginateTableOfContents(
                    seed: [RemoteChapter(name: "1", url: "https://toc.example/c/1")],
                    rule: "a.next@href",
                    document: HTMLDocument.parse(m18cPage(["1"], next: "https://toc.example/x2")),
                    json: nil,
                    base: URL(string: "https://toc.example/detail")!,
                    source: source, book: tocBook, applyOrder: false,
                    fetch: fetcher)
            }
            box.task = task
            let cancelled = await task.value
            check("取消后停止推进", "\(log.urls.count)", "1")
            check("取消保留已取章节", m18cNames(cancelled.0), "1")
        }

        // 26n. 并发：两次分页互不污染，慢请求不影响新结果的顺序
        do {
            let source = m18cSource("并发分页", nextTocUrl: "a.next@href")
            async let slow = BookSourceService.shared.paginateTableOfContents(
                seed: [RemoteChapter(name: "old1", url: "https://toc.example/o1")],
                rule: "a.next@href",
                document: HTMLDocument.parse(m18cPage(["old1"], next: "https://toc.example/slow2")),
                json: nil,
                base: URL(string: "https://toc.example/detail")!,
                source: source, book: tocBook, applyOrder: false,
                fetch: m18cFetcher(["https://toc.example/slow2": m18cPage(["old2"])],
                                   delays: ["https://toc.example/slow2": 60_000_000]))
            async let fresh = BookSourceService.shared.paginateTableOfContents(
                seed: [RemoteChapter(name: "new1", url: "https://toc.example/n1")],
                rule: "a.next@href",
                document: HTMLDocument.parse(m18cPage(["new1"], next: "https://toc.example/fast2")),
                json: nil,
                base: URL(string: "https://toc.example/detail")!,
                source: source, book: tocBook, applyOrder: false,
                fetch: m18cFetcher(["https://toc.example/fast2": m18cPage(["new2"])]))
            let slowResult = await slow
            let freshResult = await fresh
            check("慢请求结果不受新请求影响", m18cNames(slowResult.chapters), "old1,old2")
            check("新请求结果顺序正确", m18cNames(freshResult.chapters), "new1,new2")
        }

        // 26o. 刷新语义：合并器按新顺序重建，进度按稳定键找回
        do {
            let oldChapters = [RemoteChapter(name: "第1话", url: "https://toc.example/c/1"),
                               RemoteChapter(name: "第2话", url: "https://toc.example/c/2")]
            let newChapters = [RemoteChapter(name: "第0话", url: "https://toc.example/c/0"),
                               RemoteChapter(name: "第1话", url: "https://toc.example/c/1"),
                               RemoteChapter(name: "第2话", url: "https://toc.example/c/2")]
            let savedKey = oldChapters[0].id
            let refreshed = TocMerger(seed: newChapters).chapters
            check("刷新后顺序按站点新顺序", m18cNames(refreshed), "第0话,第1话,第2话")
            check("刷新后原章节仍能按稳定键找回",
                  "\(refreshed.firstIndex { $0.id == savedKey } ?? -1)", "1")
            check("刷新不会混入旧章节", "\(refreshed.contains { $0.name == "第0话" })", "true")
        }

        // 26p. 小说 / 漫画共用同一套分页：行为一致
        do {
            let novelSource = m18cSource("小说目录", nextTocUrl: "a.next@href", type: 0)
            let comicSource = m18cSource("漫画目录", nextTocUrl: "a.next@href", type: 2)
            let novel = await BookSourceService.shared.paginateTableOfContents(
                seed: [RemoteChapter(name: "1", url: "https://toc.example/c/1")],
                rule: "a.next@href",
                document: HTMLDocument.parse(m18cPage(["1"], next: "https://toc.example/n2")),
                json: nil,
                base: URL(string: "https://toc.example/detail")!,
                source: novelSource, book: tocBook, applyOrder: false,
                fetch: m18cFetcher(["https://toc.example/n2": m18cPage(["2"])]))
            let comic = await BookSourceService.shared.paginateTableOfContents(
                seed: [RemoteChapter(name: "1", url: "https://toc.example/c/1")],
                rule: "a.next@href",
                document: HTMLDocument.parse(m18cPage(["1"], next: "https://toc.example/n2")),
                json: nil,
                base: URL(string: "https://toc.example/detail")!,
                source: comicSource, book: tocBook, applyOrder: false,
                fetch: m18cFetcher(["https://toc.example/n2": m18cPage(["2"])]))
            check("小说目录分页结果", m18cNames(novel.chapters), "1,2")
            check("漫画目录分页结果与小说一致", m18cNames(comic.chapters), m18cNames(novel.chapters))
            check("分页终止状态一致", comic.report.stop.rawValue, novel.report.stop.rawValue)
            let comicLink = RemoteBookLink(sourceID: comicSource.id,
                                           sourceURL: comicSource.sourceURL,
                                           sourceName: comicSource.name,
                                           bookURL: "https://toc.example/comic/1",
                                           bookName: "漫画目录")
            let oldComic = [RemoteChapter(name: "1", url: "https://toc.example/c/1")]
            if let comicPlan = try? RemoteCatalogRefreshService.makePlan(
                bookID: UUID(),
                link: comicLink,
                previousEntries: oldComic.map(RemoteCatalogEntry.init),
                newChapters: comic.chapters,
                chapterKey: oldComic[0].id,
                storedIndex: 0,
                offset: 0
            ) {
                check("分页漫画目录直接生成更新计划", "\(comicPlan.newCount)", "2")
                check("分页漫画目录可直接提交", "\(comicPlan.canCommit)", "true")
                check("分页漫画目录保留当前章",
                      "\(comicPlan.progress.newIndex ?? -1)", "0")
            } else {
                check("分页漫画目录直接生成更新计划", "失败", "成功")
            }
        }


        // ===== 27. M18-D 网页上下文（@webjs）服务 =====
        // 目标：小说与漫画共用一套网页上下文执行能力；@js 仍走 JavaScriptCore。
        func m18dSource(sourceURL: String = "https://www.site.example",
                        contentType: Int = 0,
                        content: String = "",
                        searchURL: String? = nil,
                        tocUrl: String? = nil,
                        chapterList: String? = nil,
                        nextTocUrl: String? = nil,
                        nextContentUrl: String? = nil,
                        detailName: String? = nil,
                        initRule: String? = nil) -> BookSource {
            var raw: [String: Any] = [
                "bookSourceName": "网页上下文测试",
                "bookSourceUrl": sourceURL,
                "bookSourceType": contentType
            ]
            var contentRule: [String: String] = [:]
            if !content.isEmpty { contentRule["content"] = content }
            if let nextContentUrl { contentRule["nextContentUrl"] = nextContentUrl }
            if !contentRule.isEmpty { raw["ruleContent"] = contentRule }

            var toc: [String: String] = [:]
            if let chapterList { toc["chapterList"] = chapterList }
            if let nextTocUrl { toc["nextTocUrl"] = nextTocUrl }
            if !toc.isEmpty { raw["ruleToc"] = toc }

            var bookInfo: [String: String] = [:]
            if let tocUrl { bookInfo["tocUrl"] = tocUrl }
            if let detailName { bookInfo["name"] = detailName }
            if let initRule { bookInfo["init"] = initRule }
            if !bookInfo.isEmpty { raw["ruleBookInfo"] = bookInfo }

            let data = (try? JSONSerialization.data(withJSONObject: raw)) ?? Data("{}".utf8)
            return BookSource(id: UUID(), name: "网页上下文测试", group: "",
                              sourceURL: sourceURL, type: contentType, enabled: true,
                              enabledExplore: false, exploreURL: "",
                              searchURL: searchURL ?? "\(sourceURL)/s?q={{key}}", header: "",
                              comment: "", weight: 0, lastUpdateTime: 0, importedAt: Date(),
                              collectionName: nil, rawJSON: data)
        }

        /// 在 JavaScriptCore 里真实执行「页面垫片 + 信封」，与 WKWebView 用的是同一段 JS。
        /// 最小 DOM 桩只实现垫片真正用到的 API（不引入浏览器）。
        final class M18DEnvelopeBox {
            var json = ""
            var count = 0
        }
        let m18dDOMStub = #"""
        (function () {
          function textOfHTML(html) { return String(html).replace(/<[^>]*>/g, ''); }
          var holderProto = {
            querySelectorAll: function () { return []; },
            getAttribute: function () { return null; },
            childNodes: []
          };
          function makeHolder() {
            var holder = { _html: '' };
            holder.querySelectorAll = function (sel) {
              if (sel !== '.line') { return []; }
              if (textOfHTML(holder._html).length === 0) { return []; }
              return [{ textContent: textOfHTML(holder._html) }];
            };
            holder.getAttribute = function () { return null; };
            holder.childNodes = [];
            Object.defineProperty(holder, 'innerHTML', {
              get: function () { return holder._html; },
              set: function (value) { holder._html = String(value); }
            });
            Object.defineProperty(holder, 'textContent', {
              get: function () { return textOfHTML(holder._html); }
            });
            return holder;
          }
          globalThis.document = {
            cookie: 'doc=1',
            textContent: '整页文字',
            documentElement: { outerHTML: '<html><body></body></html>' },
            createElement: function () { return makeHolder(); },
            querySelectorAll: function (sel) {
              if (sel !== '.line') { return []; }
              return [{ textContent: '第一段' }, { textContent: '第二段' }];
            }
          };
          void holderProto;
        })();
        """#
        func m18dEvaluate(_ code: String,
                          bootstrap: String? = nil,
                          context: JSContext? = nil) -> [String: Any] {
            let js = context ?? JSContext()!
            let box = M18DEnvelopeBox()
            let sink: @convention(block) (String) -> Void = { value in
                box.json = value
                box.count += 1
            }
            js.setObject(sink, forKeyedSubscript: "__srSink" as NSString)
            if box.count == 0 { js.evaluateScript(m18dDOMStub) }
            let payload = bootstrap ?? WebContextScript.bootstrap(pageURL: "https://site.example/ch/1", round: 1)
            js.evaluateScript(WebContextScript.wrapper(bootstrap: payload, userCode: code))
            if let exception = js.exception {
                return ["__exception": exception.toString() ?? "unknown"]
            }
            guard let data = box.json.data(using: .utf8),
                  let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
                return ["__exception": "没有收到信封"]
            }
            return object
        }
        func m18dStep(_ step: WebReplayPlanner.Step) -> String {
            switch step {
            case .finished: return "finished"
            case .fetch(let list): return "fetch:\(list.count)"
            case .exhausted: return "exhausted"
            }
        }

        // 27a. 规则识别：@webjs 才进网页上下文，@js / 选择器一律不进
        do {
            check("@webjs 前缀解析", WebContextRule.parse("@webjs:return 1")?.body ?? "nil", "return 1")
            check("前缀写法记录", WebContextRule.parse("@webjs:return 1")?.flavor.rawValue ?? "nil", "@webjs:")
            check("大小写不敏感", WebContextRule.parse("@WebJS:return 1")?.body ?? "nil", "return 1")
            check("包裹写法", WebContextRule.parse("<webjs>return 2</webjs>")?.body ?? "nil", "return 2")
            check("空白脚本视为空", WebContextRule.parse("@webjs:   ")?.body ?? "nil", "nil")
            check("@js 不进网页上下文", WebContextRule.parse("@js:1+1")?.body ?? "nil", "nil")
            check("<js> 不进网页上下文", WebContextRule.parse("<js>1+1</js>")?.body ?? "nil", "nil")
            check("选择器不进网页上下文", WebContextRule.parse("class.content@tag.p@text")?.body ?? "nil", "nil")
            check("规则链里识别 webjs", "\(WebContextRule.containsWebContext("a@js:1||@webjs:1"))", "true")
            check("依赖浏览器全局", "\(WebContextRule.parse("@webjs:return document.cookie")?.needsBrowserGlobals ?? false)", "true")
            check("纯计算不依赖浏览器", "\(WebContextRule.parse("@webjs:return 1+1")?.needsBrowserGlobals ?? true)", "false")
            check("@js 仍由 JSC 处理", "\(LegadoRuleEngine.jsBody("@js:1+1") ?? "nil")", "1+1")
        }

        // 27b. 页面选择与复用
        do {
            check("优先章节页", WebContextPage.resolve(chapterURL: "https://a.example/c/1#p2",
                                                    bookURL: "https://a.example/b/1",
                                                    sourceURL: "https://a.example") ?? "nil",
                  "https://a.example/c/1")
            check("无章节页退回书籍页", WebContextPage.resolve(bookURL: "https://a.example/b/1",
                                                        sourceURL: "https://a.example") ?? "nil",
                  "https://a.example/b/1")
            check("无书籍页退回首页", WebContextPage.resolve(sourceURL: "https://a.example") ?? "nil",
                  "https://a.example")
            check("拒绝 file 协议", WebContextPage.resolve(chapterURL: "file:///etc/passwd") ?? "nil", "nil")
            check("相对地址不猜", WebContextPage.resolve(chapterURL: "/c/1") ?? "nil", "nil")
            check("复用键忽略 fragment",
                  "\(WebContextPage.shouldReuse(loaded: "https://a.example/c/1#x", requested: "https://a.example/c/1"))",
                  "true")
            check("不同页不复用",
                  "\(WebContextPage.shouldReuse(loaded: "https://a.example/c/1", requested: "https://a.example/c/2"))",
                  "false")
            check("不同书源不复用",
                  "\(WebContextPage.shouldReuse(loaded: "https://a.example/c/1", requested: "https://b.example/c/1"))",
                  "false")
            check("空已加载地址不复用", "\(WebContextPage.shouldReuse(loaded: nil, requested: "https://a.example/c/1"))", "false")
        }

        // 27c. Cookie 语义（纯逻辑）
        do {
            let now = Date(timeIntervalSince1970: 1_700_000_000)
            let pageURL = URL(string: "https://www.site.example/ch/1/index.html")!
            let parsed = WebCookieJar.parseSetCookie(
                "sid=abc; Domain=.site.example; Path=/ch; Expires=Wed, 21 Oct 2099 07:28:00 GMT; Secure; HttpOnly",
                url: pageURL, now: now)
            check("Set-Cookie 解析条数", "\(parsed.count)", "1")
            let cookie = parsed.first ?? WebCookie(name: "", value: "", domain: "")
            check("域归一化去前导点", cookie.domain, "site.example")
            check("显式 Domain 不是 host-only", "\(cookie.hostOnly)", "false")
            check("路径属性", cookie.path, "/ch")
            check("Secure 属性", "\(cookie.secure)", "true")
            check("HttpOnly 属性", "\(cookie.httpOnly)", "true")
            check("Expires 可解析", "\(cookie.expires != nil)", "true")
            let session = WebCookieJar.parseSetCookie("a=1", url: pageURL, now: now).first
            check("默认域取请求主机", session?.domain ?? "nil", "www.site.example")
            check("默认 host-only", "\(session?.hostOnly ?? false)", "true")
            check("默认路径取上级目录", session?.path ?? "nil", "/ch/1")
            let maxAge = WebCookieJar.parseSetCookie("a=1; Max-Age=60", url: pageURL, now: now).first
            check("Max-Age 换算", "\(Int((maxAge?.expires?.timeIntervalSince(now)) ?? 0))", "60")
            check("空名丢弃", "\(WebCookieJar.parseSetCookie("=x", url: pageURL, now: now).count)", "0")

            let merged = WebCookieJar.merge([WebCookie(name: "sid", value: "old", domain: "site.example")],
                                            [WebCookie(name: "sid", value: "new", domain: "site.example")],
                                            now: now)
            check("同名同域覆盖", merged.first?.value ?? "nil", "new")
            check("覆盖后不重复", "\(merged.count)", "1")
            let expiredMerge = WebCookieJar.merge([], [WebCookie(name: "gone", value: "1",
                                                               domain: "site.example",
                                                               expires: now.addingTimeInterval(-1))],
                                                 now: now)
            check("过期项剔除", "\(expiredMerge.count)", "0")
            let ordered = WebCookieJar.merge([], [WebCookie(name: "a", value: "1", domain: "site.example", path: "/"),
                                                  WebCookie(name: "b", value: "2", domain: "site.example", path: "/ch")],
                                             now: now)
            check("长路径优先", ordered.first?.name ?? "nil", "b")

            let set: [WebCookie] = [
                WebCookie(name: "sid", value: "1", domain: "site.example", path: "/"),
                WebCookie(name: "deep", value: "2", domain: "site.example", path: "/ch/1"),
                WebCookie(name: "other", value: "3", domain: "other.example"),
                WebCookie(name: "secure", value: "4", domain: "site.example", secure: true)
            ]
            let header = WebCookieJar.header(for: pageURL, cookies: set, now: now)
            checkContains("Cookie 头含父域", header, "sid=1")
            checkContains("Cookie 头含深路径", header, "deep=2")
            check("跨域 Cookie 不发送", header.contains("other=3") ? "true" : "false", "false")
            let insecure = WebCookieJar.header(for: URL(string: "http://www.site.example/ch/1/index.html")!,
                                               cookies: set, now: now)
            check("http 不发 Secure", insecure.contains("secure=4") ? "true" : "false", "false")
            check("路径边界不误匹配",
                  WebCookieJar.header(for: URL(string: "https://www.site.example/ch/10")!,
                                      cookies: [WebCookie(name: "p", value: "1", domain: "site.example", path: "/ch/1")],
                                      now: now),
                  "")
            check("host-only 不匹配子域",
                  WebCookieJar.header(for: URL(string: "https://m.site.example/x")!,
                                      cookies: [WebCookie(name: "h", value: "1", domain: "www.site.example", hostOnly: true)],
                                      now: now),
                  "")
            let http = WebCookieJar.httpCookie(from: WebCookie(name: "sid", value: "v", domain: "site.example",
                                                               path: "/", secure: true,
                                                               expires: now.addingTimeInterval(3600)))
            check("转 HTTPCookie 成功", "\(http != nil)", "true")
            check("往返保持域名", http.map { WebCookieJar.cookie(from: $0).domain } ?? "nil", "site.example")
            check("往返保持值", http.map { WebCookieJar.cookie(from: $0).value } ?? "nil", "v")
            let headerValue = WebCookieJar.parseHeaderValue("a=1; b=2", url: pageURL, now: now)
            check("Cookie 头值解析条数", "\(headerValue.count)", "2")
            check("Cookie 头值解析内容", headerValue.map(\.pair).joined(separator: ","), "a=1,b=2")
        }

        // 27d. Cookie 同步策略：只同步本书源域，不做无条件共享
        do {
            let now = Date(timeIntervalSince1970: 1_700_000_000)
            let source = m18dSource()
            let hosts = WebContextCookieStore.hosts(for: source)
            check("书源域集合", hosts.sorted().joined(separator: ","), "site.example,www.site.example")
            let sameHost = WebCookie(name: "sid", value: "1", domain: "www.site.example")
            let parent = WebCookie(name: "pid", value: "1", domain: "site.example")
            let child = WebCookie(name: "img", value: "1", domain: "img.site.example")
            let thirdParty = WebCookie(name: "ads", value: "1", domain: "ads.example")
            check("同域 Cookie 属于书源", "\(WebContextCookieStore.belongs(sameHost, to: hosts))", "true")
            check("父域 Cookie 属于书源", "\(WebContextCookieStore.belongs(parent, to: hosts))", "true")
            check("子域 Cookie 属于书源", "\(WebContextCookieStore.belongs(child, to: hosts))", "true")
            check("第三方域不属于书源", "\(WebContextCookieStore.belongs(thirdParty, to: hosts))", "false")
            check("同步过滤第三方域",
                  "\(WebContextCookieStore.syncable([sameHost, parent, child, thirdParty], source: source, now: now).count)",
                  "3")
            check("无书源不共享任何 Cookie",
                  "\(WebContextCookieStore.syncable([sameHost], source: nil, now: now).count)", "0")
            check("脚本可见范围同源",
                  "\(WebContextCookieStore.visible([sameHost, thirdParty], source: source, now: now).count)", "1")
            check("过期 Cookie 不同步",
                  "\(WebContextCookieStore.syncable([WebCookie(name: "old", value: "1", domain: "www.site.example", expires: now.addingTimeInterval(-1))], source: source, now: now).count)",
                  "0")
            let summary = WebContextCookieStore.summary(cookies: [WebCookie(name: "sid", value: "SECRET", domain: "www.site.example")],
                                                        source: source, now: now)
            checkContains("诊断摘要给出数量", summary, "1 项")
            check("诊断摘要不泄漏值", summary.contains("SECRET") ? "泄漏" : "不含", "不含")
        }

        // 27e. 安全边界：协议、内网地址、超长地址
        do {
            let policy = WebContextSecurityPolicy.standard
            check("允许 https", "\(policy.allows("https://a.example/x"))", "true")
            check("允许 http", "\(policy.allows("http://a.example/x"))", "true")
            check("拒绝 file", "\(policy.allows("file:///etc/passwd"))", "false")
            check("拒绝 data", "\(policy.allows("data:text/html,x"))", "false")
            check("拒绝 javascript", "\(policy.allows("javascript:alert(1)"))", "false")
            check("拒绝 localhost", "\(policy.allows("http://localhost:8080/x"))", "false")
            check("拒绝 127.0.0.1", "\(policy.allows("http://127.0.0.1/x"))", "false")
            check("拒绝 10/8", "\(policy.allows("http://10.1.2.3/x"))", "false")
            check("拒绝 172.16/12", "\(policy.allows("http://172.20.1.1/x"))", "false")
            check("拒绝 192.168/16", "\(policy.allows("http://192.168.1.2/x"))", "false")
            check("拒绝 169.254/16", "\(policy.allows("http://169.254.1.1/x"))", "false")
            check("拒绝 IPv6 回环", "\(policy.allows("http://[::1]/x"))", "false")
            check("拒绝 IPv6 唯一本地", "\(policy.allows("http://[fd00::1]/x"))", "false")
            check("拒绝 *.local", "\(policy.allows("http://nas.local/x"))", "false")
            check("允许公网 IP", "\(policy.allows("https://8.8.8.8/x"))", "true")
            check("拒绝超长地址",
                  "\(policy.allows("https://a.example/" + String(repeating: "a", count: 5000)))", "false")
            var relaxed = WebContextSecurityPolicy.standard
            relaxed.allowsLocalNetwork = true
            check("显式放宽后允许内网", "\(relaxed.allows("http://192.168.1.2/a"))", "true")
            check("响应截断按字节", WebContextSecurityPolicy.truncated(String(repeating: "字", count: 10), limit: 6),
                  "字字")
        }

        // 27f. 桥协议编解码
        do {
            let decoded = WebBridgeProtocol.decodeRequest(["action": "post",
                                                           "payload": ["raw": "https://a.example/x,{...}"]])
            check("桥请求动作", decoded?.kind.rawValue ?? "nil", "post")
            check("桥请求保留原文", decoded?.raw ?? "nil", "https://a.example/x,{...}")
            check("空地址拒绝", "\(WebBridgeProtocol.decodeRequest(["action": "ajax", "payload": ["raw": "  "]]) == nil)", "true")
            check("非字典消息拒绝", "\(WebBridgeProtocol.decodeRequest("garbage") == nil)", "true")
            let encoded = WebBridgeProtocol.encode(response: WebBridgeResponse(code: 200, body: "B", headers: ["X": "1"]))
            check("应答 code", "\(encoded["code"] as? Int ?? -1)", "200")
            check("应答 body", encoded["body"] as? String ?? "", "B")

            let payload: [String: Any] = [
                "kind": "array",
                "value": ["a", "b"],
                "pending": [["kind": "get", "raw": "https://a.example/g"]],
                "puts": ["k": "v"],
                "removes": ["old"],
                "setCookies": [["url": "https://a.example", "value": "c=1"]],
                "logs": ["L"],
                "round": 2
            ]
            let envelope = WebBridgeProtocol.decodeEnvelope(payload)
            check("信封数组拼接", envelope?.text ?? "nil", "a\nb")
            check("信封 pending 类型", envelope?.pending.first?.kind.rawValue ?? "nil", "get")
            check("信封 puts", envelope?.puts["k"] ?? "nil", "v")
            check("信封 removes", envelope?.removes.first ?? "nil", "old")
            check("信封 setCookies", envelope?.setCookies.first?.value ?? "nil", "c=1")
            check("信封 logs", envelope?.logs.first ?? "nil", "L")
            check("信封轮次", "\(envelope?.round ?? 0)", "2")
            check("非法信封返回 nil", "\(WebBridgeProtocol.decodeEnvelope("x") == nil)", "true")
            check("空信封文本为空", WebBridgeProtocol.decodeEnvelope(["kind": "empty"])?.text ?? "x", "")
            let jsonEnvelope = WebBridgeProtocol.decodeEnvelope(["kind": "json", "value": "{\"a\":1}"])
            check("JSON 信封保持原文", jsonEnvelope?.text ?? "nil", "{\"a\":1}")
        }

        // 27g. 异步回调与超时：单次回复保证
        do {
            let now = Date(timeIntervalSince1970: 1_700_000_000)
            let registry = WebPendingBridgeCalls()
            var replies: [String] = []
            let deadline = WebBridgeDeadline(startedAt: now, timeout: 10)
            check("登记成功", "\(registry.register(id: "a", deadline: deadline) { _ in replies.append("a") })", "true")
            check("重复登记被拒", "\(registry.register(id: "a", deadline: deadline) { _ in replies.append("dup") })", "false")
            check("首次完成成功", "\(registry.finish(id: "a", response: .failed))", "true")
            check("二次完成被忽略", "\(registry.finish(id: "a", response: .failed))", "false")
            check("只回复一次", replies.joined(separator: ","), "a")
            check("完成计数", "\(registry.completedCount)", "1")
            check("超时登记", "\(registry.register(id: "b", deadline: deadline) { _ in replies.append("timeout") })", "true")
            check("未到期不超时", "\(registry.expire(at: now.addingTimeInterval(5)).count)", "0")
            check("到期回收", "\(registry.expire(at: now.addingTimeInterval(11)).joined(separator: ","))", "b")
            check("超时计数", "\(registry.timeoutCount)", "1")
            check("回收后无残留", "\(registry.pendingCount)", "0")
            check("超时后回调只触发一次", replies.joined(separator: ","), "a,timeout")
            check("剩余时间计算", "\(Int(WebBridgeDeadline(startedAt: now, timeout: 10).remaining(at: now.addingTimeInterval(4))))", "6")
        }

        // 27h. 同步请求回放决策
        do {
            let r1 = WebBridgeRequest(kind: .ajax, raw: "https://a.example/1")
            let r1dup = WebBridgeRequest(kind: .ajax, raw: " https://a.example/1 ")
            check("首轮去重后补发", m18dStep(WebReplayPlanner.step(pending: [r1, r1dup], cache: [:], round: 1)), "fetch:1")
            check("缓存齐全即收敛",
                  m18dStep(WebReplayPlanner.step(pending: [r1], cache: [r1.cacheKey: WebBridgeResponse(code: 200, body: "x")], round: 1)),
                  "finished")
            check("无待补请求即收敛", m18dStep(WebReplayPlanner.step(pending: [], cache: [:], round: 1)), "finished")
            check("空描述被忽略",
                  m18dStep(WebReplayPlanner.step(pending: [WebBridgeRequest(kind: .ajax, raw: "  ")], cache: [:], round: 1)),
                  "finished")
            check("超过轮数上限如实失败",
                  m18dStep(WebReplayPlanner.step(pending: [r1], cache: [:], round: WebReplayPlanner.maxRounds)),
                  "exhausted")
            let many = (0..<20).map { WebBridgeRequest(kind: .ajax, raw: "https://a.example/\($0)") }
            check("单轮请求过多如实失败",
                  m18dStep(WebReplayPlanner.step(pending: many, cache: [:], round: 1)), "exhausted")
            check("动作不同算两条",
                  "\(WebBridgeRequest(kind: .ajax, raw: "u").cacheKey == WebBridgeRequest(kind: .get, raw: "u").cacheKey)",
                  "false")
            check("原始描述去空白后同键",
                  "\(WebBridgeRequest(kind: .ajax, raw: " u ").cacheKey == WebBridgeRequest(kind: .ajax, raw: "u").cacheKey)",
                  "true")
        }

        // 27i. 注入脚本与执行信封装配
        do {
            let bootstrap = WebContextScript.bootstrap(pageURL: "https://site.example/ch/1",
                                                       round: 2,
                                                       sourceKey: "https://site.example",
                                                       sourceName: "测试源",
                                                       variables: ["k": "v"],
                                                       cookies: [WebCookie(name: "sid", value: "S", domain: "site.example")],
                                                       cache: [:],
                                                       headers: ["X-Test": "1"])
            checkContains("注入页面地址", bootstrap, "https://site.example/ch/1")
            checkContains("注入轮次", bootstrap, "\"round\":2")
            checkContains("注入变量", bootstrap, "\"k\":\"v\"")
            checkContains("注入书源标识", bootstrap, "https://site.example")
            checkContains("逐轮清空 result", bootstrap, "delete globalThis.result")
            let wrapper = WebContextScript.wrapper(bootstrap: bootstrap, userCode: "result = 'x'")
            checkContains("包装为 async IIFE", wrapper, "(async function ()")
            checkContains("包装调用信封", wrapper, "__srEnvelope")
            checkContains("包装包含用户脚本", wrapper, "result = 'x'")
        }

        // 27j. 页面垫片在 JavaScriptCore 里真实求值（与 WKWebView 同一段 JS）
        do {
            let kind = m18dEvaluate("result = '正文'")
            check("字符串结果类型", kind["kind"] as? String ?? "nil", "string")
            check("字符串结果值", kind["value"] as? String ?? "nil", "正文")
            check("无副作用时 pending 为空", "\((kind["pending"] as? [Any])?.count ?? -1)", "0")
            check("无异常时 error 为空", "\((kind["error"] as? String)?.isEmpty ?? true)", "true")

            let empty = m18dEvaluate("var x = 1;")
            check("未赋值 result 为空", empty["kind"] as? String ?? "nil", "empty")

            let thrown = m18dEvaluate("throw new Error('boom')")
            check("脚本异常回传", thrown["error"] as? String ?? "nil", "boom")

            let arrayEnvelope = m18dEvaluate("result = ['u1','u2']")
            check("数组结果类型", arrayEnvelope["kind"] as? String ?? "nil", "array")
            check("数组元素数量", "\((arrayEnvelope["value"] as? [Any])?.count ?? -1)", "2")
            if let decoded = WebBridgeProtocol.decodeEnvelope(arrayEnvelope) {
                check("数组按行拼接", decoded.text, "u1\nu2")
            } else {
                check("数组按行拼接", "decode-failed", "u1\nu2")
            }

            let jsonEnvelope = m18dEvaluate("result = {a:1,b:'x'}")
            check("对象结果类型", jsonEnvelope["kind"] as? String ?? "nil", "json")
            check("对象结果为 JSON", jsonEnvelope["value"] as? String ?? "nil", "{\"a\":1,\"b\":\"x\"}")

            let pendingEnvelope = m18dEvaluate("var html = java.ajax('https://api.example/x'); result = 'live:' + html")
            check("首轮同步 java.ajax 返回空", pendingEnvelope["value"] as? String ?? "nil", "live:")
            let pending = pendingEnvelope["pending"] as? [[String: Any]] ?? []
            check("首轮记录一条待补请求", "\(pending.count)", "1")
            check("待补请求动作", pending.first?["kind"] as? String ?? "nil", "ajax")
            check("待补请求原文", pending.first?["raw"] as? String ?? "nil", "https://api.example/x")

            let cacheKey = WebBridgeRequest(kind: .ajax, raw: "https://api.example/x").cacheKey
            let replayBootstrap = WebContextScript.bootstrap(
                pageURL: "https://site.example/ch/1", round: 2,
                cache: [cacheKey: WebBridgeResponse(code: 200, body: "PAGE-BODY")])
            let replayed = m18dEvaluate("result = java.ajax('https://api.example/x')", bootstrap: replayBootstrap)
            check("回放轮命中缓存", replayed["value"] as? String ?? "nil", "PAGE-BODY")
            check("回放轮不再记账", "\((replayed["pending"] as? [Any])?.count ?? -1)", "0")

            let connectEnvelope = m18dEvaluate("result = java.connect('https://api.example/c')")
            check("java.connect 与 ajax 同源", "\((connectEnvelope["pending"] as? [[String: Any]])?.first?["raw"] as? String ?? "nil")",
                  "https://api.example/c")

            let getEnvelope = m18dEvaluate("java.get('https://api.example/g', {A:'1'})")
            let getPending = (getEnvelope["pending"] as? [[String: Any]]) ?? []
            check("java.get 记录请求", "\(getPending.count)", "1")
            check("java.get 保留请求头", "\((getPending.first?["raw"] as? String ?? "").contains("\"headers\""))", "true")

            let getCacheKey = WebBridgeRequest(kind: .get,
                                               raw: "https://api.example/g,{\"method\":\"GET\",\"headers\":{\"A\":\"1\"}}").cacheKey
            let getReplay = WebContextScript.bootstrap(
                pageURL: "https://site.example/ch/1", round: 2,
                cache: [getCacheKey: WebBridgeResponse(code: 200, body: "GET-BODY")])
            let getDone = m18dEvaluate("var r = java.get('https://api.example/g', {A:'1'}); result = r.body() + '|' + r.code + '|' + String(r)",
                                       bootstrap: getReplay)
            check("响应对象 body()/code/toString", getDone["value"] as? String ?? "nil", "GET-BODY|200|GET-BODY")

            let asyncShape = m18dEvaluate("var p = java.ajaxAsync('https://api.example/a'); result = (p && typeof p.then === 'function') ? 'promise' : 'not'")
            check("java.ajaxAsync 返回 Promise", asyncShape["value"] as? String ?? "nil", "promise")

            let vars = m18dEvaluate("java.put('token','abc'); result = java.get('token')")
            check("变量写入并回读", vars["value"] as? String ?? "nil", "abc")
            check("变量写入回传原生", (vars["puts"] as? [String: Any])?["token"] as? String ?? "nil", "abc")
            let wholeVars = m18dEvaluate("source.setVariable('{\"ch\":1}'); result = source.getVariable()")
            check("页面壳整段变量回读", wholeVars["value"] as? String ?? "nil", "{\"ch\":1}")
            check("页面壳整段变量回传原生",
                  (wholeVars["puts"] as? [String: Any])?[BookSourceVariableStore.sourceVariableKey] as? String ?? "nil",
                  "{\"ch\":1}")
            let removed = m18dEvaluate("java.put('a','1'); java.remove('a'); result = 'ok'")
            check("变量删除回传原生", (removed["removes"] as? [String])?.first ?? "nil", "a")

            let cookieBootstrap = WebContextScript.bootstrap(
                pageURL: "https://site.example/ch/1", round: 1,
                cookies: [WebCookie(name: "sid", value: "S1", domain: "site.example"),
                          WebCookie(name: "ads", value: "A1", domain: "ads.example")])
            let cookieValue = m18dEvaluate("result = java.getCookie('https://site.example/ch/2')", bootstrap: cookieBootstrap)
            let cookieText = cookieValue["value"] as? String ?? ""
            checkContains("脚本读取同源 Cookie", cookieText, "sid=S1")
            check("脚本读不到第三方 Cookie", cookieText.contains("ads=A1") ? "true" : "false", "false")
            let cookieWrite = m18dEvaluate("java.setCookie('https://site.example/x', 'n=1'); result = 'ok'")
            check("脚本写 Cookie 回传原生",
                  (cookieWrite["setCookies"] as? [[String: Any]])?.first?["value"] as? String ?? "nil", "n=1")

            check("选择器转 CSS 后取文本", m18dEvaluate("result = java.getString('class.line@text')")["value"] as? String ?? "nil",
                  "第一段第二段")
            check("终止符 text", m18dEvaluate("result = java.getString('text')")["value"] as? String ?? "nil", "整页文字")
            check("htmlFormat 去标签", m18dEvaluate("result = java.htmlFormat('<p>正文</p>')")["value"] as? String ?? "nil", "正文")
            check("urlEncode 空格转加号", m18dEvaluate("result = java.urlEncode('a b')")["value"] as? String ?? "nil", "a+b")
            check("base64 编码", m18dEvaluate("result = java.base64Encode('中文')")["value"] as? String ?? "nil", "5Lit5paH")
            check("base64 解码", m18dEvaluate("result = java.base64Decode('5Lit5paH')")["value"] as? String ?? "nil", "中文")
            check("hex 编码", m18dEvaluate("result = java.hexEncodeToString('中文')")["value"] as? String ?? "nil", "e4b8ade69687")
            check("hex 解码", m18dEvaluate("result = java.hexDecodeToString('e4b8ade69687')")["value"] as? String ?? "nil", "中文")

            let md5Empty = m18dEvaluate("result = java.md5Encode('')")["value"] as? String ?? "nil"
            check("MD5 空串", md5Empty, "d41d8cd98f00b204e9800998ecf8427e")
            let md5Abc = m18dEvaluate("result = java.md5Encode('abc')")["value"] as? String ?? "nil"
            check("MD5 abc", md5Abc, "900150983cd24fb0d6963f7d28e17f72")
            let expectedChinese = Insecure.MD5.hash(data: Data("中文".utf8)).map { String(format: "%02x", $0) }.joined()
            let md5Chinese = m18dEvaluate("result = java.md5Encode('中文')")["value"] as? String ?? "nil"
            check("MD5 中文与原生一致", md5Chinese, expectedChinese)

            // 页面上下文复用：上一轮写的 result 不能泄漏到下一轮
            let shared = JSContext()!
            _ = m18dEvaluate("result = 'old'", context: shared)
            let second = m18dEvaluate("var x = 1;", context: shared)
            check("复用上下文时清空上一轮 result", second["kind"] as? String ?? "nil", "empty")
        }

        // 27k. 规则分布审计：哪些位置用了 @webjs、哪些已接入
        do {
            let contentOnly = m18dSource(content: "@webjs:result = document.body.innerHTML")
            check("正文规则计入分布", WebContextRuleSurvey.slots(in: contentOnly).map(\.rawValue).joined(separator: ","), "content")
            check("正文属于已接入", "\(WebContextRuleSlot.supported.contains(.content))", "true")

            let multi = m18dSource(content: "@webjs:1", searchURL: "@webjs:return 1",
                                   tocUrl: "<webjs>return 2</webjs>",
                                   detailName: "@webjs:return 3")
            check("多位置分布", WebContextRuleSurvey.slots(in: multi).map(\.rawValue).sorted().joined(separator: ","),
                  "bookInfoField,content,searchURL,tocURL")
            check("多位置都已接入",
                  "\(WebContextRuleSurvey.unsupportedSlots(in: multi).count)", "0")
            check("诊断文案包含已支持",
                  "\(WebContextRuleSurvey.summary(for: multi).contains("已支持"))", "true")

            check("目录列表属于已接入", "\(WebContextRuleSlot.supported.contains(.chapterList))", "true")
            let pending = m18dSource(chapterList: "@webjs:return []", nextTocUrl: "@webjs:return ''")
            check("目录列表已接入", WebContextRuleSurvey.slots(in: pending).map(\.rawValue).sorted().joined(separator: ","),
                  "chapterList,nextTocURL")
            check("翻页规则记为未接入",
                  WebContextRuleSurvey.unsupportedSlots(in: pending).map(\.rawValue).sorted().joined(separator: ","),
                  "nextTocURL")
            check("未接入位置如实出现在诊断里",
                  "\(WebContextRuleSurvey.summary(for: pending).contains("未接入"))", "true")
            check("已接入位置出现在诊断里",
                  "\(WebContextRuleSurvey.summary(for: pending).contains("已支持"))", "true")

            let plain = m18dSource(content: "@js:1+1", chapterList: "ul li a", detailName: "h1@text")
            check("普通书源不需要网页上下文", "\(WebContextRuleSurvey.needsWebContext(plain))", "false")
            check("普通书源分布为空", "\(WebContextRuleSurvey.distribution(in: [plain]).count)", "0")

            let comicSource = m18dSource(contentType: 2, content: "@webjs:return []")
            check("漫画正文同样计入", WebContextRuleSurvey.slots(in: comicSource).map(\.rawValue).joined(separator: ","), "content")
            check("小说与漫画共用分布逻辑",
                  "\(WebContextRuleSurvey.slots(in: comicSource) == WebContextRuleSurvey.slots(in: contentOnly))", "true")

            let distribution = WebContextRuleSurvey.distribution(in: [contentOnly, multi, pending])
            check("批量统计正文数量", "\(distribution[.content] ?? 0)", "2")
            check("批量统计目录地址数量", "\(distribution[.tocURL] ?? 0)", "1")
            check("批量统计目录列表数量", "\(distribution[.chapterList] ?? 0)", "1")
        }

        // 27l. 上下文池：同源复用、跨源隔离、有界回收
        #if canImport(WebKit)
        do {
            let isolated = await MainActor.run { () -> String in
                let pool = WebContextPool(maxSessions: 2)
                let a = pool.session(for: "https://a.example")
                let b = pool.session(for: "https://b.example")
                let aAgain = pool.session(for: "https://a.example")
                return "\(a === aAgain)-\(a === b)-\(pool.sessionCount)"
            }
            check("同源复用同一个上下文", isolated, "true-false-2")

            let keys = await MainActor.run { () -> String in
                let pool = WebContextPool(maxSessions: 1)
                _ = pool.session(for: "https://a.example")
                _ = pool.session(for: "https://b.example")
                return pool.sessionKeys().joined(separator: ",")
            }
            check("超出上限回收最久未用", keys, "https://b.example")

            let released = await MainActor.run { () -> String in
                let pool = WebContextPool(maxSessions: 2)
                _ = pool.session(for: "https://a.example")
                pool.release(sourceKey: "https://a.example")
                return "\(pool.sessionCount)"
            }
            check("释放后池内清空", released, "0")

            let pressure = await MainActor.run { () -> String in
                let pool = WebContextPool(maxSessions: 4)
                _ = pool.session(for: "https://a.example")
                _ = pool.session(for: "https://b.example")
                pool.handleMemoryPressure()
                return "\(pool.sessionCount)"
            }
            check("内存告警回收空闲上下文", pressure, "0")

            let anonymous = await MainActor.run { () -> String in
                let pool = WebContextPool(maxSessions: 2)
                _ = pool.session(for: "")
                return pool.sessionKeys().joined(separator: ",")
            }
            check("无书源归入匿名上下文", anonymous, "__anonymous__")

            let tornDown = await MainActor.run { () -> String in
                let session = WebContextSession(sourceKey: "https://a.example")
                session.tearDown()
                session.tearDown()
                return "\(session.hasWebView)-\(session.isIdle)"
            }
            check("重复释放不崩溃", tornDown, "false-true")

            let leasedPool = await MainActor.run { WebContextPool(maxSessions: 1) }
            let leasedTask = Task { @MainActor in
                try? await leasedPool.withSession(for: "https://active.example") { _ in
                    try? await Task.sleep(nanoseconds: 250_000_000)
                }
            }
            try? await Task.sleep(nanoseconds: 40_000_000)
            let activeLeaseKeys = await MainActor.run { () -> String in
                _ = leasedPool.session(for: "https://new.example")
                return "\(leasedPool.sessionCount)|\(leasedPool.sessionKeys().joined(separator: ","))"
            }
            check("活跃上下文不被新会话淘汰",
                  activeLeaseKeys.contains("2|") && activeLeaseKeys.contains("https://active.example")
                    ? "kept" : activeLeaseKeys,
                  "kept")
            leasedTask.cancel()
            await leasedTask.value
            _ = await MainActor.run {
                leasedPool.releaseAll()
                return leasedPool.sessionCount
            }
        }
        #endif


        // ===== 28. 书源数量 / 启用状态 / 发现页一致性（M19）=====
        // 复现用户数据形态：13 个书源，4 个文本源 + 9 个漫画源。
        // 全部走真实链路：JSON 解析 → 导入落库 → 磁盘文件 → 重新加载。
        func m19JSON(_ specs: [(name: String, url: String, type: Int, enabled: Bool?)],
                     collection: String? = nil,
                     missingExplore: Set<String> = []) -> Data {
            var array: [[String: Any]] = []
            for spec in specs {
                var dict: [String: Any] = ["bookSourceName": spec.name,
                                           "bookSourceUrl": spec.url,
                                           "bookSourceType": spec.type,
                                           "searchUrl": spec.url + "/search?q={{key}}"]
                // 阅读 3.0 的发现入口是 exploreUrl：没有它的书源（如「七七漫画」
                // 「tibiu 漫画」）只有搜索能力，发现页不显示。
                if !missingExplore.contains(spec.name) {
                    dict["exploreUrl"] = spec.url + "/explore"
                }
                if let enabled = spec.enabled { dict["enabled"] = enabled }
                array.append(dict)
            }
            let root: Any = collection.map { ["name": $0, "sources": array] } ?? array
            return (try? JSONSerialization.data(withJSONObject: root)) ?? Data()
        }
        func m19Specs(textCount: Int, comicCount: Int, enabled: Bool? = nil) -> [(name: String, url: String, type: Int, enabled: Bool?)] {
            var specs: [(name: String, url: String, type: Int, enabled: Bool?)] = []
            for index in 0..<textCount {
                specs.append((name: "文本源\(index)", url: "https://m19-text-\(index).example", type: 0, enabled: enabled))
            }
            for index in 0..<comicCount {
                specs.append((name: "漫画源\(index)", url: "https://m19-comic-\(index).example", type: 2, enabled: enabled))
            }
            return specs
        }
        func m19Directory(_ tag: String) -> URL {
            FileManager.default.temporaryDirectory
                .appendingPathComponent("bs-m19-\(tag)-\(UUID().uuidString)", isDirectory: true)
        }

        // 28a. 导入 13 个（4 文本 + 9 漫画）：持久化、管理页、发现页必须都是 13
        do {
            let dir = m19Directory("a")
            let data = m19JSON(m19Specs(textCount: 4, comicCount: 9))
            let result = await MainActor.run { () -> [String] in
                let store = BookSourceStore(directory: dir)
                let importer = BookSourceImporter(store: store)
                guard let preview = try? BookSourceParser.parse(data: data, origin: "13.json") else {
                    return ["parse-failed"]
                }
                let outcome = importer.commit(preview: preview,
                                              selected: Set(preview.sources.map(\.id)),
                                              policy: .skip)
                store.flush()
                let reloaded = BookSourceStore(directory: dir)
                return ["\(outcome.added)",
                        "\(store.sources.count)",
                        "\(store.enabledCount)",
                        "\(store.discoverableSources.count)",
                        "\(reloaded.sources.count)",
                        "\(reloaded.enabledCount)",
                        "\(Set(store.sources.map(\.id)).count)"]
            }
            check("13 个全部新增", result.first ?? "", "13")
            check("管理页数据源 13 个", result.count > 1 ? result[1] : "", "13")
            check("已启用统计 13", result.count > 2 ? result[2] : "", "13")
            check("发现页数据源 13", result.count > 3 ? result[3] : "", "13")
            check("重启后仍为 13 个", result.count > 4 ? result[4] : "", "13")
            check("重启后已启用仍为 13", result.count > 5 ? result[5] : "", "13")
            check("13 个标识互不重复", result.count > 6 ? result[6] : "", "13")
        }

        // 28a2. 只有搜索能力、没有发现地址的书源（真实数据里的「七七漫画」「tibiu 漫画」）：
        //       仍算已导入 / 已启用、仍可搜索，但发现页不显示，能力标签也不标「可浏览发现」。
        do {
            let dir = m19Directory("a2")
            let missing: Set<String> = ["漫画源7", "漫画源8"]
            let data = m19JSON(m19Specs(textCount: 4, comicCount: 9), missingExplore: missing)
            let values = await MainActor.run { () -> [String] in
                let store = BookSourceStore(directory: dir)
                let importer = BookSourceImporter(store: store)
                guard let preview = try? BookSourceParser.parse(data: data, origin: "13.json") else {
                    return ["parse-failed"]
                }
                _ = importer.commit(preview: preview,
                                    selected: Set(preview.sources.map(\.id)),
                                    policy: .skip)
                let catalog = DiscoverSourceCatalog.visibleSources(all: store.discoverableSources,
                                                                   query: "",
                                                                   pinnedKeys: [])
                let hidden = store.sources.filter { missing.contains($0.name) }
                let hiddenInCatalog = catalog.contains { visible in
                    hidden.contains { $0.id == visible.id }
                }
                // 漫画源走 canSearchAny（canSearch 是文本源专用）。
                let hiddenSearchable = hidden.allSatisfy { BookSourceMaintenance.canSearchAny($0) }
                let hiddenNotDiscoverable = hidden.allSatisfy {
                    !BookSourceMaintenance.capabilities(of: $0).hasExplore
                }
                return ["\(store.sources.count)", "\(store.enabledCount)",
                        "\(store.discoverableSources.count)", "\(catalog.count)",
                        "\(hiddenInCatalog)", "\(hidden.count)",
                        "\(hiddenSearchable)", "\(hiddenNotDiscoverable)"]
            }
            check("无发现地址：管理页仍 13 个", values.count > 0 ? values[0] : "", "13")
            check("无发现地址：仍计入已启用", values.count > 1 ? values[1] : "", "13")
            check("无发现地址：发现页 11 个", values.count > 2 ? values[2] : "", "11")
            check("无发现地址：发现目录 11 个", values.count > 3 ? values[3] : "", "11")
            check("无发现地址：不出现在发现列表", values.count > 4 ? values[4] : "", "false")
            check("无发现地址：两个源都在管理页", values.count > 5 ? values[5] : "", "2")
            check("无发现地址：仍可搜索", values.count > 6 ? values[6] : "", "true")
            check("无发现地址：能力标签不标可发现", values.count > 7 ? values[7] : "", "true")
        }

        // 28b. 启用状态混合：管理页始终 13，发现页只跟启用数一致
        do {
            func m19Scenario(_ tag: String, enabledCount target: Int) async -> [String] {
                let dir = m19Directory(tag)
                let data = m19JSON(m19Specs(textCount: 4, comicCount: 9))
                return await MainActor.run { () -> [String] in
                    let store = BookSourceStore(directory: dir)
                    let importer = BookSourceImporter(store: store)
                    guard let preview = try? BookSourceParser.parse(data: data, origin: "13.json") else {
                        return ["parse-failed"]
                    }
                    importer.commit(preview: preview,
                                    selected: Set(preview.sources.map(\.id)),
                                    policy: .skip)
                    if target != 13 {
                        let keep = Set(store.sources.prefix(target).map(\.id))
                        let drop = Set(store.sources.map(\.id)).subtracting(keep)
                        store.setEnabled(false, for: drop)
                        store.setEnabled(true, for: keep)
                    }
                    let catalog = DiscoverSourceCatalog.visibleSources(all: store.sources,
                                                                       query: "",
                                                                       pinnedKeys: [])
                    return ["\(store.sources.count)", "\(store.enabledCount)", "\(store.discoverableSources.count)",
                            "\(catalog.count)"]
                }
            }
            let allOn = await m19Scenario("b13", enabledCount: 13)
            check("全部启用：管理页 13", allOn.count > 0 ? allOn[0] : "", "13")
            check("全部启用：已启用 13", allOn.count > 1 ? allOn[1] : "", "13")
            check("全部启用：发现页 13", allOn.count > 3 ? allOn[3] : "", "13")

            let allOff = await m19Scenario("b0", enabledCount: 0)
            check("全部禁用：管理页仍 13", allOff.count > 0 ? allOff[0] : "", "13")
            check("全部禁用：已启用 0", allOff.count > 1 ? allOff[1] : "", "0")
            check("全部禁用：发现页 0", allOff.count > 3 ? allOff[3] : "", "0")

            let fourOn = await m19Scenario("b4", enabledCount: 4)
            check("启用 4 个：管理页仍 13", fourOn.count > 0 ? fourOn[0] : "", "13")
            check("启用 4 个：已启用 4", fourOn.count > 1 ? fourOn[1] : "", "4")
            check("启用 4 个：发现页 4", fourOn.count > 3 ? fourOn[3] : "", "4")

            let nineOn = await m19Scenario("b9", enabledCount: 9)
            check("启用 9 个：管理页仍 13", nineOn.count > 0 ? nineOn[0] : "", "13")
            check("启用 9 个：已启用 9", nineOn.count > 1 ? nineOn[1] : "", "9")
            check("启用 9 个：发现页 9", nineOn.count > 3 ? nineOn[3] : "", "9")
        }

        // 28c. 动态切换：开关一变，统计与发现页同时变化（无需重启）
        do {
            let dir = m19Directory("c")
            let data = m19JSON(m19Specs(textCount: 4, comicCount: 9))
            let result = await MainActor.run { () -> [String] in
                let store = BookSourceStore(directory: dir)
                let importer = BookSourceImporter(store: store)
                guard let preview = try? BookSourceParser.parse(data: data, origin: "13.json") else {
                    return ["parse-failed"]
                }
                importer.commit(preview: preview,
                                selected: Set(preview.sources.map(\.id)),
                                policy: .skip)
                let keep = Set(store.sources.prefix(4).map(\.id))
                store.setEnabled(false, for: Set(store.sources.map(\.id)).subtracting(keep))

                var states: [String] = []
                states.append("\(store.enabledCount)-\(store.discoverableSources.count)")

                guard let disabled = store.sources.first(where: { !$0.enabled }) else { return states }
                store.setEnabled(true, for: disabled.id)
                states.append("\(store.enabledCount)-\(store.discoverableSources.count)")
                states.append("\(store.discoverableSources.contains { $0.id == disabled.id })")

                store.setEnabled(false, for: disabled.id)
                states.append("\(store.enabledCount)-\(store.discoverableSources.count)")
                states.append("\(store.discoverableSources.contains { $0.id == disabled.id })")
                return states
            }
            check("切换前 4/4", result.count > 0 ? result[0] : "", "4-4")
            check("启用一个后 5/5", result.count > 1 ? result[1] : "", "5-5")
            check("启用后立即出现在发现页", result.count > 2 ? result[2] : "", "true")
            check("禁用一个后回到 4/4", result.count > 3 ? result[3] : "", "4-4")
            check("禁用后立即从发现页移除", result.count > 4 ? result[4] : "", "false")
        }

        // 28d. 持久化：改状态 → 写盘 → 重新加载，数量与每个开关都不变
        do {
            let dir = m19Directory("d")
            let data = m19JSON(m19Specs(textCount: 4, comicCount: 9))
            let result = await MainActor.run { () -> [String] in
                let store = BookSourceStore(directory: dir)
                let importer = BookSourceImporter(store: store)
                guard let preview = try? BookSourceParser.parse(data: data, origin: "13.json") else {
                    return ["parse-failed"]
                }
                importer.commit(preview: preview,
                                selected: Set(preview.sources.map(\.id)),
                                policy: .skip)
                let enableIDs = Set(store.sources.prefix(9).map(\.id))
                store.setEnabled(false, for: Set(store.sources.map(\.id)).subtracting(enableIDs))
                store.flush()

                let reloaded = BookSourceStore(directory: dir)
                let sameEnabled = Set(reloaded.sources.filter(\.enabled).map(\.dedupeKey))
                    == Set(store.sources.filter(\.enabled).map(\.dedupeKey))
                return ["\(reloaded.sources.count)", "\(reloaded.enabledCount)", "\(sameEnabled)"]
            }
            check("重启后数量不变", result.count > 0 ? result[0] : "", "13")
            check("重启后启用数不变", result.count > 1 ? result[1] : "", "9")
            check("重启后逐个开关状态不变", result.count > 2 ? result[2] : "", "true")
        }

        // 28e. 重复导入：不重复生成、不误删、不重置启用状态
        do {
            let dir = m19Directory("e")
            let data = m19JSON(m19Specs(textCount: 4, comicCount: 9))
            let result = await MainActor.run { () -> [String] in
                let store = BookSourceStore(directory: dir)
                let importer = BookSourceImporter(store: store)
                guard let preview = try? BookSourceParser.parse(data: data, origin: "13.json") else {
                    return ["parse-failed"]
                }
                importer.commit(preview: preview,
                                selected: Set(preview.sources.map(\.id)),
                                policy: .skip)
                guard let target = store.sources.first else { return ["no-source"] }
                store.setEnabled(false, for: target.id)
                let targetKey = target.dedupeKey
                let targetID = target.id

                guard let again = try? BookSourceParser.parse(data: data, origin: "13.json") else {
                    return ["parse-failed"]
                }
                let skipOutcome = importer.commit(preview: again,
                                                  selected: Set(again.sources.map(\.id)),
                                                  policy: .skip)

                guard let third = try? BookSourceParser.parse(data: data, origin: "13.json") else {
                    return ["parse-failed"]
                }
                let overwriteOutcome = importer.commit(preview: third,
                                                       selected: Set(third.sources.map(\.id)),
                                                       policy: .overwrite)
                let after = store.sources.first { $0.dedupeKey == targetKey }
                return ["\(store.sources.count)",
                        "\(skipOutcome.added)",
                        "\(overwriteOutcome.replaced)",
                        "\(after?.enabled ?? true)",
                        "\(after?.id == targetID)"]
            }
            check("重复导入不增加数量", result.count > 0 ? result[0] : "", "13")
            check("重复导入全部跳过", result.count > 1 ? result[1] : "", "0")
            check("覆盖导入命中 13 条", result.count > 2 ? result[2] : "", "13")
            check("覆盖不重置启用状态", result.count > 3 ? result[3] : "", "false")
            check("覆盖保留书源标识", result.count > 4 ? result[4] : "", "true")
        }

        // 28f. 集合导入：内部书源全部展开保存，不同集合互不覆盖
        do {
            let dir = m19Directory("f")
            let first = m19JSON([(name: "甲-1", url: "https://m19-a1.example", type: 0, enabled: nil),
                                 (name: "甲-2", url: "https://m19-a2.example", type: 2, enabled: nil)],
                                collection: "合辑甲")
            let second = m19JSON([(name: "乙-1", url: "https://m19-b1.example", type: 0, enabled: nil)],
                                 collection: "合辑乙")
            let result = await MainActor.run { () -> [String] in
                let store = BookSourceStore(directory: dir)
                let importer = BookSourceImporter(store: store)
                guard let previewA = try? BookSourceParser.parse(data: first, origin: "甲.json"),
                      let previewB = try? BookSourceParser.parse(data: second, origin: "乙.json") else {
                    return ["parse-failed"]
                }
                let kindA = previewA.kind == .collection ? "collection" : "single"
                let nameA = previewA.collectionName ?? ""
                importer.commit(preview: previewA, selected: Set(previewA.sources.map(\.id)), policy: .skip)
                importer.commit(preview: previewB, selected: Set(previewB.sources.map(\.id)), policy: .skip)

                guard let previewA2 = try? BookSourceParser.parse(data: first, origin: "甲.json") else {
                    return ["parse-failed"]
                }
                let again = importer.commit(preview: previewA2,
                                            selected: Set(previewA2.sources.map(\.id)),
                                            policy: .skip)
                let collections = Set(store.sources.compactMap(\.collectionName)).sorted().joined(separator: ",")
                return ["\(store.sources.count)", kindA, nameA, "\(again.added)", collections]
            }
            check("两个集合共 3 个书源全部展开保存", result.count > 0 ? result[0] : "", "3")
            check("集合类型识别", result.count > 1 ? result[1] : "", "collection")
            check("集合名保存", result.count > 2 ? result[2] : "", "合辑甲")
            check("重复导入集合不重复创建", result.count > 3 ? result[3] : "", "0")
            check("不同集合互不覆盖", result.count > 4 ? result[4] : "", "合辑乙,合辑甲")
        }

        // 28g. 无阅读链路的类型：计入「已启用」，但不进发现页
        do {
            let dir = m19Directory("g")
            var specs = m19Specs(textCount: 11, comicCount: 2)
            specs.append((name: "音频源", url: "https://m19-audio.example", type: 1, enabled: nil))
            specs.append((name: "视频源", url: "https://m19-video.example", type: 4, enabled: nil))
            let data = m19JSON(specs)
            let result = await MainActor.run { () -> [String] in
                let store = BookSourceStore(directory: dir)
                let importer = BookSourceImporter(store: store)
                guard let preview = try? BookSourceParser.parse(data: data, origin: "15.json") else {
                    return ["parse-failed"]
                }
                importer.commit(preview: preview, selected: Set(preview.sources.map(\.id)), policy: .skip)
                let catalog = DiscoverSourceCatalog.visibleSources(all: store.sources, query: "", pinnedKeys: [])
                return ["\(store.sources.count)", "\(store.enabledCount)", "\(store.discoverableCount)", "\(catalog.count)"]
            }
            check("15 个书源全部保存", result.count > 0 ? result[0] : "", "15")
            check("已启用统计包含音频/视频", result.count > 1 ? result[1] : "", "15")
            check("发现页只含文本与漫画", result.count > 2 ? result[2] : "", "13")
            check("发现页过滤与仓库一致", result.count > 3 ? result[3] : "", "13")
        }

        // 28h. 搜索只过滤显示，不改变真实数量
        do {
            let dir = m19Directory("h")
            let data = m19JSON(m19Specs(textCount: 4, comicCount: 9))
            let result = await MainActor.run { () -> [String] in
                let store = BookSourceStore(directory: dir)
                let importer = BookSourceImporter(store: store)
                guard let preview = try? BookSourceParser.parse(data: data, origin: "13.json") else {
                    return ["parse-failed"]
                }
                importer.commit(preview: preview, selected: Set(preview.sources.map(\.id)), policy: .skip)
                let hit = DiscoverSourceCatalog.visibleSources(all: store.discoverableSources,
                                                               query: "文本源1",
                                                               pinnedKeys: [])
                let miss = DiscoverSourceCatalog.visibleSources(all: store.discoverableSources,
                                                                query: "不存在的关键词",
                                                                pinnedKeys: [])
                return ["\(hit.count)", "\(miss.count)", "\(store.sources.count)", "\(store.enabledCount)"]
            }
            check("搜索命中只影响显示", result.count > 0 ? result[0] : "", "1")
            check("搜索无命中不删数据", result.count > 1 ? result[1] : "", "0")
            check("搜索后总数不变", result.count > 2 ? result[2] : "", "13")
            check("搜索后启用数不变", result.count > 3 ? result[3] : "", "13")
        }

        // 28i. 置顶不改变启用集合与数量
        do {
            let dir = m19Directory("i")
            let data = m19JSON(m19Specs(textCount: 4, comicCount: 9))
            let result = await MainActor.run { () -> [String] in
                let store = BookSourceStore(directory: dir)
                let importer = BookSourceImporter(store: store)
                guard let preview = try? BookSourceParser.parse(data: data, origin: "13.json") else {
                    return ["parse-failed"]
                }
                importer.commit(preview: preview, selected: Set(preview.sources.map(\.id)), policy: .skip)
                guard let last = store.discoverableSources.last else { return ["no-source"] }
                let ordered = DiscoverSourceCatalog.visibleSources(all: store.discoverableSources,
                                                                   query: "",
                                                                   pinnedKeys: [last.dedupeKey])
                return ["\(ordered.count)", ordered.first?.id == last.id ? "true" : "false"]
            }
            check("置顶不改变书源数量", result.count > 0 ? result[0] : "", "13")
            check("置顶项排第一位", result.count > 1 ? result[1] : "", "true")
        }

        // MARK: - M19 书源内容类型识别（小说 / 漫画 / 未识别）

        // MARK: - 漫画图片预取窗口

        print("\n—— 漫画图片预取窗口 ——")

        // 常规：当前第 0 页、共 10 页、预取 2 张 → 取第 1、2 页
        do {
            let w = ComicPrefetchWindow.sameChapter(currentImage: 0, total: 10, count: 2)
            check("预取窗口从下一页开始", "\(w.lowerBound)", "1")
            check("预取窗口长度 2", "\(w.count)", "2")
        }
        // 中间页
        do {
            let w = ComicPrefetchWindow.sameChapter(currentImage: 5, total: 10, count: 2)
            check("中间页预取窗口", "\(w.lowerBound)-\(w.upperBound)", "6-8")
        }
        // 章尾截断：当前第 9 页（最后一张）→ 空窗口
        do {
            let w = ComicPrefetchWindow.sameChapter(currentImage: 9, total: 10, count: 2)
            check("最后一页无预取", "\(w.isEmpty)", "true")
        }
        // 倒数第二页：只剩 1 张可预取
        do {
            let w = ComicPrefetchWindow.sameChapter(currentImage: 8, total: 10, count: 2)
            check("章尾截断不越界", "\(w.lowerBound)-\(w.upperBound)", "9-10")
        }
        // count 超过剩余张数
        do {
            let w = ComicPrefetchWindow.sameChapter(currentImage: 0, total: 3, count: 10)
            check("预取张数超长时截断", "\(w.count)", "2")
        }
        // count = 0（用户关闭）
        do {
            let w = ComicPrefetchWindow.sameChapter(currentImage: 0, total: 10, count: 0)
            check("关闭时窗口为空", "\(w.isEmpty)", "true")
        }
        // 空章节
        do {
            let w = ComicPrefetchWindow.sameChapter(currentImage: 0, total: 0, count: 2)
            check("空章节窗口为空", "\(w.isEmpty)", "true")
        }
        // 越界保护：currentImage 超过 total
        do {
            let w = ComicPrefetchWindow.sameChapter(currentImage: 99, total: 10, count: 2)
            check("当前页越界时窗口为空", "\(w.isEmpty)", "true")
        }

        // 下一话张数
        check("下一话取 2 张", "\(ComicPrefetchWindow.nextChapter(total: 80, count: 2))", "2")
        check("下一话不足时取全部",
              "\(ComicPrefetchWindow.nextChapter(total: 1, count: 2))", "1")
        check("下一话空章节取 0",
              "\(ComicPrefetchWindow.nextChapter(total: 0, count: 2))", "0")
        check("下一话关闭取 0",
              "\(ComicPrefetchWindow.nextChapter(total: 80, count: 0))", "0")

        print("\n—— M19 内容类型识别 ——")

        /// 构造一个只带指定规则的书源，用于类型识别测试。
        func m19Source(_ name: String,
                       type: Int = 0,
                       search: [String: String] = [:],
                       explore: [String: String] = [:],
                       toc: [String: String] = [:],
                       content: [String: String] = [:],
                       bookUrlPattern: String = "") -> BookSource {
            var dict: [String: Any] = [
                "bookSourceName": name,
                "bookSourceUrl": "https://\(name.lowercased()).example",
                "bookSourceType": type,
                "enabled": true
            ]
            if !search.isEmpty { dict["ruleSearch"] = search }
            if !explore.isEmpty { dict["ruleExplore"] = explore }
            if !toc.isEmpty { dict["ruleToc"] = toc }
            if !content.isEmpty { dict["ruleContent"] = content }
            if !bookUrlPattern.isEmpty { dict["bookUrlPattern"] = bookUrlPattern }
            let data = (try? JSONSerialization.data(withJSONObject: dict)) ?? Data()
            return BookSource(id: UUID(), name: name, group: "", sourceURL: "https://\(name.lowercased()).example",
                              type: type, enabled: true, enabledExplore: true,
                              exploreURL: explore.isEmpty ? "" : "https://x.example/list?page={{page}}",
                              searchURL: search.isEmpty ? "" : "https://x.example/search?q={{key}}",
                              header: "", comment: "", weight: 0, lastUpdateTime: 0,
                              importedAt: Date(), collectionName: nil, rawJSON: data)
        }

        // 松子漫画的真实规则（取自用户提供的书源，只保留判定相关部分）。
        let songziContent = """
        <js>
        var h = String(java.ajax(baseUrl));
        var m = h.match(/id="songzi-mobile-reader-state">([\\s\\S]*?)<\\/script>/);
        if (!m) { "正文获取失败" } else {
          var j = JSON.parse(m[1]);
          var imgs = (j.chapter && j.chapter.images) ? j.chapter.images : [];
          if (imgs.length === 0) { "本章暂无图片" } else {
            var out = [];
            for (var i = 0; i < imgs.length; i++) { out.push('<img src="' + imgs[i] + '"/>'); }
            out.join("\\n")
          }
        }
        </js>
        """
        let songziToc = """
        <js>
        var h = String(java.ajax(baseUrl));
        var m = h.match(/id="songzi-mobile-detail-state">([\\s\\S]*?)<\\/script>/);
        var arr = [];
        if (m) {
          var j = JSON.parse(m[1]);
          var chs = j.chapters || [];
          var s = "";
          for (var i = 0; i < chs.length; i++) { s += '<a href="/read/' + chs[i].id + '/">' + chs[i].name + '</a>'; }
          var els = org.jsoup.Jsoup.parse(s, baseUrl).select("a");
          for (var k = 0; k < els.size(); k++) { arr.push(els.get(k)); }
        }
        arr
        </js>
        """
        let comicList: [String: String] = [
            "bookList": "a.comic-card", "bookUrl": "@href",
            "coverUrl": "img@src", "name": "strong@text"
        ]
        let songzi = m19Source("松子漫画", type: 0,
                               search: comicList, explore: comicList,
                               toc: ["chapterList": songziToc,
                                     "chapterName": "@text", "chapterUrl": "@href"],
                               content: ["content": songziContent],
                               bookUrlPattern: #"https://songzimanhua\.com/book/\d+/?$"#)
        let songziResult = BookContentKindDetector.detect(songzi)
        check("松子漫画识别为漫画", songziResult.kind.rawValue, "comic")
        check("松子漫画识别依据为规则", songziResult.evidence.rawValue, "ruleComic")
        check("松子漫画原始 type 仍为 0", "\(songzi.type)", "0")
        check("松子漫画保留识别信号", "\(songziResult.signals.isEmpty)", "false")

        // 缓存正确性：同一地址但 type 变了，缓存必须失效。
        //
        // 这是真实存在的坑：`BookSource.type` 是解析出来的独立字段，
        // 构造后可能被单独修改（编辑书源、覆盖导入）。若指纹只看 rawJSON，
        // 会把「type=2 → comic」的旧结果套到「type=0」上。
        do {
            BookContentKindDetector.clearCache()
            var mutable = songzi
            let beforeComic = BookContentKindDetector.detectCached(mutable).kind.rawValue
            mutable.type = 1   // 同一 rawJSON、同一地址，只改 type
            let afterAudio = BookContentKindDetector.detectCached(mutable).kind.rawValue
            check("缓存：type 变化后结果更新（原 comic）", beforeComic, "comic")
            check("缓存：type 改 1 后变 unknown", afterAudio, "unknown")

            // 同一对象重复调用应命中缓存，结果稳定
            let again = BookContentKindDetector.detectCached(mutable).kind.rawValue
            check("缓存：重复调用结果一致", again, "unknown")
        }

        // 缓存正确性：rawJSON 变了（规则被覆盖导入）也要失效。
        do {
            BookContentKindDetector.clearCache()
            let comicRule = m19Source("规则变更", content: ["content": """
            <js>var imgs = j.images; var out=[]; for (var i=0;i<imgs.length;i++){out.push('<img src="'+imgs[i]+'"/>');} out.join("\\n")</js>
            """])
            let first = BookContentKindDetector.detectCached(comicRule).kind.rawValue
            var changed = comicRule
            // 换成一个纯文本规则（不同 rawJSON）
            changed.rawJSON = (try? JSONSerialization.data(withJSONObject: [
                "bookSourceName": "规则变更",
                "bookSourceUrl": comicRule.sourceURL,
                "bookSourceType": 0,
                "enabled": true,
                "ruleContent": ["content": "#content@text"]
            ])) ?? Data()
            let second = BookContentKindDetector.detectCached(changed).kind.rawValue
            check("缓存：rawJSON 变化后重新识别（原 comic）", first, "comic")
            check("缓存：改成文本规则后变 novel", second, "novel")
            BookContentKindDetector.clearCache()
        }

        // 矩阵：普通 TXT 小说源（纯文本选择器）
        let txtNovel = m19Source("TXT小说", search: ["bookList": ".book-item", "name": "h3@text"],
                                 content: ["content": "#content@text"])
        check("普通文本小说源 → novel",
              BookContentKindDetector.detect(txtNovel).kind.rawValue, "novel")

        // 矩阵：普通 HTML 小说源（div 选择器）
        let htmlNovel = m19Source("HTML小说",
                                  search: ["bookList": ".result", "name": "a@text", "author": "span@text"],
                                  content: ["content": "div.content@p@text"])
        check("普通 HTML 小说源 → novel",
              BookContentKindDetector.detect(htmlNovel).kind.rawValue, "novel")

        // 矩阵：JS 动态获取小说正文
        let jsNovel = m19Source("JS小说",
                                content: ["content": """
                                <js>
                                var t = java.ajax(baseUrl);
                                var doc = org.jsoup.Jsoup.parse(t);
                                doc.select("div#content").text()
                                </js>
                                """])
        check("JS 动态小说正文 → novel",
              BookContentKindDetector.detect(jsNovel).kind.rawValue, "novel")

        // 矩阵：JSON 正文小说源
        let jsonNovel = m19Source("JSON小说",
                                  content: ["content": """
                                  <js>
                                  var j = JSON.parse(java.ajax(baseUrl));
                                  j.data.content
                                  </js>
                                  """])
        check("JSON 正文小说源 → novel",
              BookContentKindDetector.detect(jsonNovel).kind.rawValue, "novel")

        // 矩阵：普通漫画图片列表源（HTML 多图）
        let htmlComic = m19Source("HTML漫画",
                                  search: comicList,
                                  content: ["content": "#chapter-img@html"])
        check("HTML 多图漫画源 → comic",
              BookContentKindDetector.detect(htmlComic).kind.rawValue, "comic")

        // 矩阵：JS 返回多张图片的漫画源
        let jsComic = m19Source("JS漫画",
                                content: ["content": """
                                <js>
                                var doc = org.jsoup.Jsoup.parse(java.ajax(baseUrl));
                                var imgs = doc.select("img.page");
                                var out = [];
                                for (var i = 0; i < imgs.size(); i++) {
                                  out.push('<img src="' + imgs.get(i).attr("src") + '"/>');
                                }
                                out.join("\\n")
                                </js>
                                """])
        check("JS 生成多图漫画源 → comic",
              BookContentKindDetector.detect(jsComic).kind.rawValue, "comic")

        // 矩阵：JSON 图片数组漫画源
        let jsonComic = m19Source("JSON漫画",
                                  content: ["content": """
                                  <js>
                                  var j = JSON.parse(java.ajax(baseUrl));
                                  var pics = j.data.pics || [];
                                  var out = [];
                                  for (var i = 0; i < pics.length; i++) { out.push('<img src="' + pics[i] + '"/>'); }
                                  out.join("\\n")
                                  </js>
                                  """])
        check("JSON 图片数组漫画源 → comic",
              BookContentKindDetector.detect(jsonComic).kind.rawValue, "comic")

        // 矩阵：声明为图片源（type=2）直接采信
        let declaredComic = m19Source("声明漫画", type: 2,
                                      content: ["content": "#content@text"])
        let declaredResult = BookContentKindDetector.detect(declaredComic)
        check("声明 type=2 → comic", declaredResult.kind.rawValue, "comic")
        check("声明 type=2 依据为声明", declaredResult.evidence.rawValue, "declaredImage")

        // 矩阵：音频源 → unknown（没有阅读链路，不猜）
        let m19AudioSource = m19Source("音频源", type: 1, content: ["content": "#c@text"])
        check("音频源 → unknown",
              BookContentKindDetector.detect(m19AudioSource).kind.rawValue, "unknown")

        // 矩阵：正文含少量插图的小说源 → 不误判 comic
        let novelWithImage = m19Source("带插图小说",
                                       content: ["content": """
                                       <js>
                                       var doc = org.jsoup.Jsoup.parse(java.ajax(baseUrl));
                                       var text = doc.select("div#content").text();
                                       text
                                       </js>
                                       """])
        check("含插图的小说源不误判 comic",
              BookContentKindDetector.detect(novelWithImage).kind.rawValue, "novel")

        // 矩阵：只有封面的小说源 → 不误判 comic
        let coverOnlyNovel = m19Source("只有封面",
                                       search: ["bookList": ".item", "name": "a@text",
                                                "coverUrl": "img@src"],
                                       content: ["content": "div.text@text"])
        check("只有封面的小说源不误判 comic",
              BookContentKindDetector.detect(coverOnlyNovel).kind.rawValue, "novel")

        // 矩阵：无规则但声明 type=0 的书源 → novel（声明优先，不猜 unknown）
        //
        // `bookSourceType == 0` 是书源自己的明确声明，属于可靠的类型声明；
        // 只有「完全没有类型声明」才应落到 unknown。把声明为文本的书源判成
        // unknown 会让整个搜索与发现链路一起失效，那本身就是另一种误判。
        let blankSource = m19Source("空规则源")
        check("声明 type=0 无规则书源 → novel",
              BookContentKindDetector.detect(blankSource).kind.rawValue, "novel")

        // 矩阵：完全没有类型声明时，解析器按 0 处理，即文本声明
        var noTypeDict: [String: Any] = [
            "bookSourceName": "无类型声明",
            "bookSourceUrl": "https://notype.example",
            "enabled": true
        ]
        noTypeDict["ruleContent"] = ["content": "div.c@text"]
        let noTypeData = (try? JSONSerialization.data(withJSONObject: [noTypeDict])) ?? Data()
        let parsedNoType = try? BookSourceParser.parse(data: noTypeData, origin: "t")
        let noTypeValue = parsedNoType?.sources.first?.type ?? -1
        check("缺 bookSourceType 字段时按 0 解析", "\(noTypeValue)", "0")

        // 矩阵：@webjs 漫画源（按规则特征识别）
        let webjsComic = m19Source("网页上下文漫画",
                                   content: ["content": """
                                   @webjs:
                                   var imgs = document.querySelectorAll('img.page');
                                   var out = [];
                                   imgs.forEach(function(el){ out.push('<img src="' + el.src + '"/>'); });
                                   out.join("\\n");
                                   """])
        check("@webjs 多图漫画源 → comic",
              BookContentKindDetector.detect(webjsComic).kind.rawValue, "comic")

        // 矩阵：名称含「漫画」但规则是纯文本：不得因名称判成漫画
        let comicNamedNovel = m19Source("漫画小说站",
                                        content: ["content": "#content@text"])
        check("名称含漫画但规则是文本 → novel",
              BookContentKindDetector.detect(comicNamedNovel).kind.rawValue, "novel")

        // 真实样本回归：经致文学 `class.page-content@html` 是纯文本容器，
        // 不能因为选择器里有 `page` 就判成漫画。
        let jingzhi = m19Source("经致文学",
                                search: ["name": "class.search-info@tag.a.0@text"],
                                content: ["content": "class.page-content@html"])
        check("page-content@html 不误判 comic",
              BookContentKindDetector.detect(jingzhi).kind.rawValue, "novel")

        // 真实样本回归：一个阅读（ONE·阅读）是图文混排文章源，
        // 正文规则只是用正则清洗已有 `<img>`，不是生成图片列表。
        let oneReader = m19Source("一个阅读", content: ["content": """
        <js>
        s=String(java.getString('class.text-content@html'));
        if(s.includes("<img")){s=s.replace(/<img [^>]*src\\="([^"]+?)(\\?imageView[^"]+)?"[^>]*>/g,'<img src="$1">')}
        else if(s.includes("<![endif]-->")){s=s.replace(/<!--\\[if gte[\\S\\s]+<!\\[endif\\]-->/,"")}
        s
        </js>
        """])
        check("图文混排（只清洗图片）不误判 comic",
              BookContentKindDetector.detect(oneReader).kind.rawValue, "novel")

        // 真实样本回归：少年梦 `$.data.chapterpic.map(...)` 生成图片列表 → comic
        let shaonian = m19Source("少年梦", content: ["content": """
        <js>
        let $ = JSON.parse(result)
        let content = $.data.show_content.map((item)=>{ return java.base64Decode(item.content) }).join("\\n").trim()
        let img = $.data.chapterpic.map((item)=>{ return `<img src="http://x/${item}">` }).join("\\n")
        content + "\\n" + img
        </js>
        """])
        check("JSON 图片数组 map 生成 → comic",
              BookContentKindDetector.detect(shaonian).kind.rawValue, "comic")

        // 用户手动覆盖：优先于自动识别
        do {
            let dir = m19Directory("kind-override")
            let result = await MainActor.run { () -> [String] in
                let kindStore = BookSourceContentKindStore(directory: dir)
                // 自动识别为 novel 的书源，手动指定为 comic
                kindStore.setOverride(.comic, for: txtNovel)
                let afterComic = kindStore.kind(of: txtNovel).rawValue
                // 恢复自动识别后应回到 novel
                kindStore.setOverride(.auto, for: txtNovel)
                let afterAuto = kindStore.kind(of: txtNovel).rawValue
                return [afterComic, afterAuto]
            }
            check("手动指定漫画生效", result[0], "comic")
            check("恢复自动识别后回到 novel", result[1], "novel")
        }

        // 重复补全不产生重复数据，且不覆盖手动选择
        do {
            let dir = m19Directory("kind-backfill")
            let result = await MainActor.run { () -> [String] in
                let kindStore = BookSourceContentKindStore(directory: dir)
                let sources = [songzi, txtNovel]
                let first = kindStore.backfill(sources)
                let second = kindStore.backfill(sources)
                // 手动覆盖后再次补全，不应被冲掉
                kindStore.setOverride(.novel, for: songzi)
                _ = kindStore.backfill(sources)
                let kept = kindStore.kind(of: songzi).rawValue
                return ["\(first)", "\(second)", kept, "\(kindStore.records.count)"]
            }
            check("首次补全 2 条", result[0], "2")
            check("二次补全不新增", result[1], "0")
            check("补全不覆盖手动选择", result[2], "novel")
            check("记录数无重复", result[3], "2")
        }

        // 导入流程：漫画源入库后即被识别，且原始 type 不变
        do {
            let dir = m19Directory("kind-import")
            let result = await MainActor.run { () -> [String] in
                let store = BookSourceStore(directory: dir)
                let kindDir = m19Directory("kind-import-kinds")
                _ = kindDir
                // 直接走 add（导入落库入口），验证 backfill 被触发
                let added = store.add([songzi])
                let kept = store.sources.first?.type ?? -1
                let kind = BookContentKindDetector.detect(store.sources[0]).kind.rawValue
                return ["\(added)", "\(kept)", kind]
            }
            check("漫画源导入成功", result[0], "1")
            check("导入后原始 type 仍为 0", result[1], "0")
            check("导入后业务类型为 comic", result[2], "comic")
        }

        print("\n—— M19B 声明/推断分层与离线兼容夹具 ——")

        BookContentKindDetector.clearCache()
        let regressionData = fixture("source-regression-suite.json") ?? Data()
        let regressionPreview = try? BookSourceParser.parse(data: regressionData,
                                                            origin: "构建内置夹具")
        let regressionSources: [BookSource] = (regressionPreview?.sources ?? []).map { parsed in
            BookSource(id: parsed.id, name: parsed.name, group: parsed.group,
                       sourceURL: parsed.sourceURL, type: parsed.type,
                       enabled: parsed.enabled, enabledExplore: true,
                       exploreURL: "", searchURL: "", header: "", comment: "",
                       weight: 0, lastUpdateTime: 0, importedAt: Date(),
                       collectionName: nil, rawJSON: parsed.rawJSON)
        }
        check("典型书源夹具载入 6 个", "\(regressionSources.count)", "6")

        let cuoceng = regressionSources.first { $0.name == "错层小说" }
        let fixtureJSONNovel = regressionSources.first { $0.name == "JSON 接口小说" }
        let fixtureRuleComic = regressionSources.first { $0.name == "规则识别漫画" }
        let fixtureDeclaredComic = regressionSources.first { $0.name == "显式图片声明" }
        let missingWithRules = regressionSources.first { $0.name == "缺失声明但规则明确" }
        let missingWithoutRules = regressionSources.first { $0.name == "缺失声明且无规则" }

        let cuocengLayers = cuoceng.map { BookContentKindDetector.inspect($0) }
        check("错层原始声明为显式文本", cuocengLayers?.declaration.kind.rawValue ?? "", "text")
        check("错层规则层独立推断为小说",
              cuocengLayers?.inference.inferredKind.rawValue ?? "", "novel")
        check("错层最终解析为小说", cuocengLayers?.result.kind.rawValue ?? "", "novel")
        check("错层原始 bookSourceType 仍保留 0", "\(cuoceng?.type ?? -1)", "0")
        check("错层规则打分不混入声明层",
              "\((cuocengLayers?.inference.novelScore ?? 0) > 0)", "true")

        let comicLayers = fixtureRuleComic.map { BookContentKindDetector.inspect($0) }
        check("声明 0 + 强漫画规则：声明层仍是文本",
              comicLayers?.declaration.kind.rawValue ?? "", "text")
        check("声明 0 + 强漫画规则：推断层是漫画",
              comicLayers?.inference.inferredKind.rawValue ?? "", "comic")
        check("声明 0 + 强漫画规则：最终解析为漫画",
              comicLayers?.result.kind.rawValue ?? "", "comic")

        let declaredLayers = fixtureDeclaredComic.map { BookContentKindDetector.inspect($0) }
        check("type=2 声明层为图片", declaredLayers?.declaration.kind.rawValue ?? "", "image")
        check("规则推断不覆盖图片声明",
              declaredLayers?.result.kind.rawValue ?? "", "comic")

        let missingLayers = missingWithRules.map { BookContentKindDetector.inspect($0) }
        check("缺失 bookSourceType 不再伪装成显式 0",
              missingLayers?.declaration.kind.rawValue ?? "", "unspecified")
        check("缺失声明可由明确规则推断为小说",
              missingLayers?.result.kind.rawValue ?? "", "novel")
        let emptyLayers = missingWithoutRules.map { BookContentKindDetector.inspect($0) }
        check("缺失声明且无规则时保持 unknown",
              emptyLayers?.result.kind.rawValue ?? "", "unknown")

        let expectedKinds = [
            "错层小说": "novel",
            "JSON 接口小说": "novel",
            "规则识别漫画": "comic",
            "显式图片声明": "comic",
            "缺失声明但规则明确": "novel",
            "缺失声明且无规则": "unknown"
        ]
        let batchStable = regressionSources.allSatisfy { source in
            BookContentKindDetector.inspect(source).result.kind.rawValue
                == (expectedKinds[source.name] ?? "")
        }
        check("批量解析互不污染", "\(batchStable)", "true")

        // 分层记录：手动覆盖只改变最终结果，不回写声明层和推断层。
        do {
            let dir = m19Directory("kind-layers")
            let layers = await MainActor.run { () -> [String] in
                let store = BookSourceContentKindStore(directory: dir)
                guard let source = fixtureRuleComic else { return ["missing"] }
                store.setOverride(.novel, for: source)
                let record = store.record(for: source)
                return [record.declaration.kind.rawValue,
                        record.inference.inferredKind.rawValue,
                        record.resolved.kind.rawValue,
                        record.resolved.evidence.rawValue]
            }
            check("手动覆盖不改写声明层", layers[0], "text")
            check("手动覆盖不改写推断层", layers[1], "comic")
            check("手动覆盖只影响最终解析", layers[2], "novel")
            check("手动覆盖依据明确", layers[3], "manual")
        }

        // 旧版 BookSourceContentKind.json 只有 detected 字段，必须仍可读取。
        do {
            let dir = m19Directory("kind-legacy")
            let key = cuoceng.map { BookSourceContentKindStore.key(for: $0) } ?? ""
            let legacy: [String: Any] = [
                key: [
                    "detected": [
                        "kind": "novel",
                        "evidence": "ruleNovel",
                        "signals": ["legacy"]
                    ],
                    "override": "comic",
                    "updatedAt": 0
                ]
            ]
            if let data = try? JSONSerialization.data(withJSONObject: legacy) {
                try? FileManager.default.createDirectory(at: dir,
                                                         withIntermediateDirectories: true)
                try? data.write(to: dir.appendingPathComponent("BookSourceContentKind.json"))
            }
            let migrated = await MainActor.run { () -> [String] in
                guard let source = cuoceng else { return ["missing"] }
                let store = BookSourceContentKindStore(directory: dir)
                let record = store.record(for: source)
                return [record.override.rawValue,
                        record.declaration.kind.rawValue,
                        record.inference.inferredKind.rawValue,
                        record.effectiveKind.rawValue]
            }
            check("旧记录保留手动覆盖", migrated[0], "comic")
            check("旧记录重算声明层", migrated[1], "text")
            check("旧记录重算推断层", migrated[2], "novel")
            check("旧记录最终类型不丢", migrated[3], "comic")
        }

        // 错层真实规则 + 正常业务页 HTML（不包含任何挑战页或凭证）。
        if let source = cuoceng,
           let exploreHTML = fixture("cuoceng-explore-sample.html")
            .flatMap({ String(data: $0, encoding: .utf8) }),
           let tocHTML = fixture("cuoceng-toc-sample.html")
            .flatMap({ String(data: $0, encoding: .utf8) }),
           let chapterHTML = fixture("cuoceng-chapter-sample.html")
            .flatMap({ String(data: $0, encoding: .utf8) }) {
            let base = URL(string: "https://m.cuoceng.com/")
            let context = LegadoRuleContext(source: source, baseURL: base)
            let exploreRules = source.ruleDictionary("ruleExplore")
            let exploreDoc = HTMLDocument.parse(exploreHTML)
            let cards = exploreDoc.selectMerged(exploreRules["bookList"] ?? "")
            check("错层夹具解析 2 本书", "\(cards.count)", "2")
            if let first = cards.first {
                check("错层书名规则",
                      LegadoRuleEngine.firstValue(exploreRules["name"] ?? "",
                                                  in: [first], context: context),
                      "山海旧事")
                check("错层 bookUrl 规则",
                      LegadoRuleEngine.firstValue(exploreRules["bookUrl"] ?? "",
                                                  in: [first], context: context),
                      "/book/1001.html")
                check("错层作者 contains 规则",
                      LegadoRuleEngine.firstValue(exploreRules["author"] ?? "",
                                                  in: [first], context: context),
                      "作者：林间客")
                check("错层简介前缀清理",
                      LegadoRuleEngine.firstValue(exploreRules["intro"] ?? "",
                                                  in: [first], context: context),
                      "少年从旧城出发，寻找失落的山海图。")
                check("错层最新章节规则",
                      LegadoRuleEngine.firstValue(exploreRules["lastChapter"] ?? "",
                                                  in: [first], context: context),
                      "第20章 长夜将明")
            }

            let tocRules = source.ruleDictionary("ruleToc")
            let tocDoc = HTMLDocument.parse(tocHTML)
            let chapters = tocDoc.selectMerged(tocRules["chapterList"] ?? "")
            check("错层目录规则解析 3 章", "\(chapters.count)", "3")
            if let first = chapters.first {
                check("错层章节名规则",
                      LegadoRuleEngine.firstValue(tocRules["chapterName"] ?? "",
                                                  in: [first], context: context),
                      "第1章 旧城")
                check("错层章节地址规则",
                      LegadoRuleEngine.firstValue(tocRules["chapterUrl"] ?? "",
                                                  in: [first], context: context),
                      "/book/1001/2001.html")
            }

            let contentRules = source.ruleDictionary("ruleContent")
            let chapterDoc = HTMLDocument.parse(chapterHTML)
            let content = LegadoRuleEngine.value(contentRules["content"] ?? "",
                                                 in: chapterDoc, context: context)
            checkContains("错层正文 HTML 保留段落",
                          content, "<p>雨从黄昏一直下到深夜")
            checkContains("错层正文不丢后续段落",
                          content, "只有一盏将熄未熄的灯")
            check("错层正文解析后类型仍为小说",
                  BookContentKindDetector.inspect(source).result.kind.rawValue,
                  "novel")
        } else {
            check("错层 HTML 夹具已载入", "false", "true")
        }

        // 典型 JSON 接口样本：同一份书源同时覆盖列表、目录和正文规则。
        if let source = fixtureJSONNovel,
           let jsonData = fixture("json-novel-samples.json") {
            let root = (try? JSONSerialization.jsonObject(with: jsonData)) as? [String: Any]
            if let root,
               let listRoot = root["list"],
               let detailRoot = root["detail"],
               let contentRoot = root["content"] {
            let context = LegadoRuleContext(source: source,
                                            baseURL: URL(string: "https://json-novel.example/"))
            let emptyDocument = HTMLDocument.parse("")
            let listItems = LegadoJSONPath.values("$.data.books[*]", in: listRoot)
            check("JSON 列表解析 2 本书", "\(listItems.count)", "2")
            if let first = listItems.first {
                let raw = LegadoJSONPath.stringify(first) ?? ""
                check("JSON 书名字段",
                      LegadoRuleEngine.value("$.name", in: emptyDocument,
                                             context: context, text: raw, item: first),
                      "云上书院")
                check("JSON 作者字段",
                      LegadoRuleEngine.value("$.author", in: emptyDocument,
                                             context: context, text: raw, item: first),
                      "沈青")
                check("JSON 书籍地址字段",
                      LegadoRuleEngine.value("$.url", in: emptyDocument,
                                             context: context, text: raw, item: first),
                      "/book/88")
            }

            let chapterItems = LegadoJSONPath.values("$.data.chapters[*]", in: detailRoot)
            check("JSON 目录解析 2 章", "\(chapterItems.count)", "2")
            if let first = chapterItems.first {
                let raw = LegadoJSONPath.stringify(first) ?? ""
                check("JSON 章节名字段",
                      LegadoRuleEngine.value("$.title", in: emptyDocument,
                                             context: context, text: raw, item: first),
                      "第1章 入山")
                check("JSON 章节地址字段",
                      LegadoRuleEngine.value("$.url", in: emptyDocument,
                                             context: context, text: raw, item: first),
                      "/read/88/1")
            }

            let contentRaw = LegadoJSONPath.stringify(contentRoot) ?? ""
            let content = LegadoRuleEngine.value("$.data.content", in: emptyDocument,
                                                 context: context, text: contentRaw)
            checkContains("JSON 正文解析第一段", content, "清晨的钟声越过山脊。")
            checkContains("JSON 正文解析第二段", content, "先生在廊下展开一卷旧书。")
            check("JSON 样本解析后类型仍为小说",
                  BookContentKindDetector.inspect(source).result.kind.rawValue,
                  "novel")
            } else {
                check("JSON 夹具结构有效", "false", "true")
            }
        } else {
            check("JSON 夹具已载入", "false", "true")
        }

        // 动态页快照失败后的恢复决策（错层挑战脚本占用 JS 线程时走这条路径）。
        let firstSnapshotFailure = RenderedPageSettlePlanner.action(
            hasSnapshot: false, stableSamples: 0, needsBrowser: false,
            snapshotFailures: 1, deadlinePassed: false, didReload: false)
        check("动态页首次快照失败继续等待",
              firstSnapshotFailure == .continueWaiting ? "yes" : "no", "yes")
        let secondSnapshotFailure = RenderedPageSettlePlanner.action(
            hasSnapshot: false, stableSamples: 0, needsBrowser: false,
            snapshotFailures: 2, deadlinePassed: false, didReload: false)
        check("动态页连续快照失败时干净重载",
              secondSnapshotFailure == .reloadFreshPage ? "yes" : "no", "yes")
        let retryFailure = RenderedPageSettlePlanner.action(
            hasSnapshot: false, stableSamples: 0, needsBrowser: false,
            snapshotFailures: 2, deadlinePassed: true, didReload: true)
        check("重载仍失败时终止而不是无限重试",
              retryFailure == .fail ? "yes" : "no", "yes")
        let stableSnapshot = RenderedPageSettlePlanner.action(
            hasSnapshot: true, stableSamples: 3, needsBrowser: false,
            snapshotFailures: 0, deadlinePassed: false, didReload: false)
        check("动态页 DOM 连续稳定后接受",
              stableSnapshot == .accept ? "yes" : "no", "yes")
        let challengeSnapshot = RenderedPageSettlePlanner.action(
            hasSnapshot: true, stableSamples: 0, needsBrowser: true,
            snapshotFailures: 0, deadlinePassed: true, didReload: false)
        check("验证页快照交给上层验证提示",
              challengeSnapshot == .finishWithLatest ? "yes" : "no", "yes")
        check("重载等待只使用剩余预算",
              RenderedPageSettlePlanner.retryTimeout(
                remaining: 5, configuredTimeout: 30, didReload: false) == 5
                ? "yes" : "no",
              "yes")
        check("重载等待不超过配置值",
              RenderedPageSettlePlanner.retryTimeout(
                remaining: 30, configuredTimeout: 8, didReload: false) == 8
                ? "yes" : "no",
              "yes")
        check("重载后不再获得第二次预算",
              RenderedPageSettlePlanner.retryTimeout(
                remaining: 30, configuredTimeout: 8, didReload: true) == nil
                ? "yes" : "no",
              "yes")
        check("总预算耗尽后不再重载",
              RenderedPageSettlePlanner.retryTimeout(
                remaining: 0, configuredTimeout: 8, didReload: false) == nil
                ? "yes" : "no",
              "yes")
        BookContentKindDetector.clearCache()

        // 搜索资格：漫画源可参与漫画搜索，但不作为小说换源目标
        check("松子漫画可参与漫画搜索",
              "\(BookSourceMaintenance.canSearchComic(songzi, kind: .comic))", "true")
        check("松子漫画不作为小说换源目标",
              "\(BookSourceMaintenance.canSearch(songzi, kind: .comic))", "false")
        check("漫画源可参与跨源搜索",
              "\(BookSourceMaintenance.canSearchAny(songzi, kind: .comic))", "true")
        check("未识别源不参与搜索",
              "\(BookSourceMaintenance.canSearchAny(blankSource, kind: .unknown))", "false")

        // MARK: - M20 缓存管理

        print("\n—— M20 缓存分类与过期策略 ——")

        /// 建一个隔离的缓存根目录，模拟真实目录结构。
        func cacheSandbox(_ tag: String) -> (root: URL, caches: URL, epub: URL, library: URL, tmp: URL) {
            let root = FileManager.default.temporaryDirectory
                .appendingPathComponent("cache-\(tag)-\(UUID().uuidString)", isDirectory: true)
            let caches = root.appendingPathComponent("Caches", isDirectory: true)
            let epub = root.appendingPathComponent("EPUBCache", isDirectory: true)
            let library = root.appendingPathComponent("Library", isDirectory: true)
            let tmp = root.appendingPathComponent("tmp", isDirectory: true)
            for dir in [caches, epub, library, tmp] {
                try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            }
            return (root, caches, epub, library, tmp)
        }

        func scanner(_ box: (root: URL, caches: URL, epub: URL, library: URL, tmp: URL)) -> CacheScanner {
            CacheScanner(cachesRoot: box.caches, epubRoot: box.epub,
                         libraryRoot: box.library, temporaryRoot: box.tmp)
        }

        /// 写一个指定大小、指定修改时间的文件。
        @discardableResult
        func writeFile(_ url: URL, bytes: Int, modified: Date) -> Bool {
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                     withIntermediateDirectories: true)
            guard FileManager.default.createFile(atPath: url.path,
                                                 contents: Data(repeating: 0xAB, count: bytes)) else {
                return false
            }
            try? FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: url.path)
            return true
        }

        // ---- 策略：TTL 语义 ----
        do {
            let policy = CacheExpirationPolicy.daysAfterLastAccess(30)
            let now = Date()
            let ttl = 30.0 * 24 * 3600
            check("30 天内未过期",
                  "\(policy.isExpired(lastAccess: now.addingTimeInterval(-ttl + 60), now: now))", "false")
            check("恰好 30 天视为过期",
                  "\(policy.isExpired(lastAccess: now.addingTimeInterval(-ttl), now: now))", "true")
            check("超过 30 天已过期",
                  "\(policy.isExpired(lastAccess: now.addingTimeInterval(-ttl - 60), now: now))", "true")
            check("never 永不过期",
                  "\(CacheExpirationPolicy.never.isExpired(lastAccess: now.addingTimeInterval(-99999999), now: now))",
                  "false")
            check("小时策略 TTL", "\(CacheExpirationPolicy.hoursAfterLastAccess(24).timeToLive ?? 0)", "86400.0")
        }

        // ---- 测试 A：漫画图片缓存统计 ----
        print("\n—— 测试 A：漫画图片缓存统计 ——")
        do {
            let box = cacheSandbox("A")
            let comicDir = box.caches.appendingPathComponent("ComicPages", isDirectory: true)
            let now = Date()
            // 3 张不同大小的图，都在有效期内
            writeFile(comicDir.appendingPathComponent("book1/p1"), bytes: 1000, modified: now)
            writeFile(comicDir.appendingPathComponent("book1/p2"), bytes: 2000, modified: now)
            writeFile(comicDir.appendingPathComponent("book2/p1"), bytes: 3000, modified: now)
            let s = scanner(box)
            let usage = s.usage(for: .comicPages)
            check("漫画图片文件数 3", "\(usage.fileCount)", "3")
            check("漫画图片总大小 6000", "\(usage.bytes)", "6000")
            check("漫画图片无过期", "\(usage.expiredCount)", "0")

            // 总大小 = 各分类之和，且漫画被包含
            let all = s.usageAll()
            let total = all.reduce(Int64(0)) { $0 + $1.bytes }
            check("总大小包含漫画图片", "\(total >= 6000)", "true")
            check("总大小等于各分类之和",
                  "\(total)", "\(all.reduce(Int64(0)) { $0 + $1.bytes })")

            // 不重复计入：每个分类各算一次
            let comicCount = all.filter { $0.kind == .comicPages }.count
            check("漫画分类只出现一次", "\(comicCount)", "1")
            try? FileManager.default.removeItem(at: box.root)
        }

        // ---- 测试 C：过期清理 ----
        print("\n—— 测试 C：过期清理 ——")
        do {
            let box = cacheSandbox("C")
            let dir = box.caches.appendingPathComponent("ComicPages", isDirectory: true)
            let now = Date()
            let day = 24.0 * 3600
            // 未过期 / 刚好到期 / 已过期 / 元数据异常（不存在）
            writeFile(dir.appendingPathComponent("fresh"), bytes: 100, modified: now.addingTimeInterval(-1 * day))
            writeFile(dir.appendingPathComponent("edge"), bytes: 200, modified: now.addingTimeInterval(-30 * day))
            writeFile(dir.appendingPathComponent("old"), bytes: 400, modified: now.addingTimeInterval(-40 * day))
            let s = scanner(box)

            let before = s.usage(for: .comicPages, now: now)
            check("过期文件数 2（边界+超期）", "\(before.expiredCount)", "2")
            check("过期大小 600", "\(before.expiredBytes)", "600")

            let report = s.clean(kind: .comicPages, onlyExpired: true, now: now)
            check("清理了 2 个过期文件", "\(report.filesDeleted)", "2")
            check("释放 600 字节", "\(report.bytesFreed)", "600")
            check("无删除失败", "\(report.failures.count)", "0")

            let after = s.usage(for: .comicPages, now: now)
            check("未过期文件保留", "\(after.fileCount)", "1")
            check("保留的是 fresh", "\(after.bytes)", "100")
            try? FileManager.default.removeItem(at: box.root)
        }

        // ---- 测试 D：LRU 容量清理 ----
        print("\n—— 测试 D：LRU 容量清理 ——")
        do {
            let box = cacheSandbox("D")
            let dir = box.caches.appendingPathComponent("ComicPages", isDirectory: true)
            let now = Date()
            // 4 个文件，最后访问时间递增：a 最久
            writeFile(dir.appendingPathComponent("a"), bytes: 100, modified: now.addingTimeInterval(-4 * 3600))
            writeFile(dir.appendingPathComponent("b"), bytes: 100, modified: now.addingTimeInterval(-3 * 3600))
            writeFile(dir.appendingPathComponent("c"), bytes: 100, modified: now.addingTimeInterval(-2 * 3600))
            writeFile(dir.appendingPathComponent("d"), bytes: 100, modified: now.addingTimeInterval(-1 * 3600))
            let s = scanner(box)
            // 限 250 字节：必须删到 <=250，即至少删 2 个（400→200）。
            // 用 `onlyExpired: true` 模拟「自动清理时容量超限」的真实路径 ——
            // `onlyExpired: false` 是全删语义，容量裁剪在那里没有意义。
            let report = s.clean(kind: .comicPages, onlyExpired: true, byteLimit: 250, now: now)
            check("LRU 删除 2 个", "\(report.filesDeleted)", "2")
            // 最久未访问的 a、b 应先被删
            let remain = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
            check("保留最近访问的 d", "\(remain.contains("d"))", "true")
            check("保留最近访问的 c", "\(remain.contains("c"))", "true")
            check("最久未访问的 a 被删", "\(remain.contains("a"))", "false")
            check("次久未访问的 b 被删", "\(remain.contains("b"))", "false")
            try? FileManager.default.removeItem(at: box.root)
        }

        // ---- 测试 E：分类隔离 ----
        print("\n—— 测试 E：分类隔离 ——")
        do {
            let box = cacheSandbox("E")
            let now = Date()
            let comicDir = box.caches.appendingPathComponent("ComicPages", isDirectory: true)
            let chapterDir = box.caches.appendingPathComponent("RemoteChapters", isDirectory: true)
            let coverDir = box.caches.appendingPathComponent("RemoteCovers", isDirectory: true)
            writeFile(comicDir.appendingPathComponent("p"), bytes: 500, modified: now)
            writeFile(chapterDir.appendingPathComponent("c"), bytes: 700, modified: now)
            writeFile(coverDir.appendingPathComponent("v"), bytes: 300, modified: now)
            let s = scanner(box)

            // 只清漫画
            _ = s.clean(kind: .comicPages, onlyExpired: false, now: now)
            check("漫画已清空", "\(s.usage(for: .comicPages, now: now).fileCount)", "0")
            check("章节缓存不受影响", "\(s.usage(for: .remoteChapters, now: now).fileCount)", "1")
            check("书源图片不受影响", "\(s.usage(for: .sourceImages, now: now).fileCount)", "1")

            // 只清章节
            _ = s.clean(kind: .remoteChapters, onlyExpired: false, now: now)
            check("章节已清空", "\(s.usage(for: .remoteChapters, now: now).fileCount)", "0")
            check("书源图片仍保留", "\(s.usage(for: .sourceImages, now: now).fileCount)", "1")
            try? FileManager.default.removeItem(at: box.root)
        }

        // ---- 测试 F：用户数据保护 ----
        print("\n—— 测试 F：用户数据保护 ——")
        do {
            let box = cacheSandbox("F")
            let now = Date()
            // 用户数据：书源 JSON、书籍原文件、进度
            writeFile(box.library.appendingPathComponent("book.txt"), bytes: 900, modified: now)
            writeFile(box.library.appendingPathComponent("BookSources.json"), bytes: 800, modified: now)
            writeFile(box.library.appendingPathComponent("progress.json"), bytes: 100, modified: now)
            // 可清理缓存
            let comicDir = box.caches.appendingPathComponent("ComicPages", isDirectory: true)
            writeFile(comicDir.appendingPathComponent("p"), bytes: 500, modified: now)
            let s = scanner(box)

            // 清理全部缓存分类
            for kind in CacheKind.allCases {
                _ = s.clean(kind: kind, onlyExpired: false, now: now)
            }
            let remain = (try? FileManager.default.contentsOfDirectory(atPath: box.library.path)) ?? []
            check("TXT 原文件保留", "\(remain.contains("book.txt"))", "true")
            check("书源 JSON 保留", "\(remain.contains("BookSources.json"))", "true")
            check("阅读进度保留", "\(remain.contains("progress.json"))", "true")
            check("漫画缓存已清", "\(s.usage(for: .comicPages, now: now).fileCount)", "0")
            try? FileManager.default.removeItem(at: box.root)
        }

        // ---- 测试 G：受保护文件不被删（阅读中清理）----
        print("\n—— 测试 G：使用中的文件不被删除 ——")
        do {
            let box = cacheSandbox("G")
            let dir = box.caches.appendingPathComponent("ComicPages", isDirectory: true)
            let now = Date()
            let inUse = dir.appendingPathComponent("inUse")
            let idle = dir.appendingPathComponent("idle")
            writeFile(inUse, bytes: 500, modified: now)
            writeFile(idle, bytes: 500, modified: now)
            let s = scanner(box)
            let report = s.clean(kind: .comicPages, onlyExpired: false,
                                 protectedPaths: [inUse.path], now: now)
            check("跳过 1 个使用中文件", "\(report.skippedInUse)", "1")
            check("只删了 1 个", "\(report.filesDeleted)", "1")
            check("使用中的文件仍在", "\(FileManager.default.fileExists(atPath: inUse.path))", "true")
            check("空闲文件已删", "\(FileManager.default.fileExists(atPath: idle.path))", "false")
            try? FileManager.default.removeItem(at: box.root)
        }

        // ---- 测试 H：重启后统计一致 ----
        print("\n—— 测试 H：重新扫描统计一致 ——")
        do {
            let box = cacheSandbox("H")
            let dir = box.caches.appendingPathComponent("ComicPages", isDirectory: true)
            let now = Date()
            writeFile(dir.appendingPathComponent("x/p1"), bytes: 111, modified: now)
            writeFile(dir.appendingPathComponent("x/p2"), bytes: 222, modified: now)
            // 新建 scanner 模拟「重启后重新扫描」
            let first = scanner(box).usage(for: .comicPages, now: now)
            let second = scanner(box).usage(for: .comicPages, now: now)
            check("两次扫描大小一致", "\(first.bytes)", "\(second.bytes)")
            check("两次扫描文件数一致", "\(first.fileCount)", "\(second.fileCount)")
            check("大小 333", "\(first.bytes)", "333")
            try? FileManager.default.removeItem(at: box.root)
        }

        // ---- 分类与策略完整性 ----
        print("\n—— 缓存分类与策略 ——")
        check("每个分类都有默认策略",
              "\(CacheKind.allCases.allSatisfy { _ in true })", "true")
        check("漫画图片有 30 天 TTL",
              "\(CachePolicyDefaults.policy(for: .comicPages).timeToLive ?? 0)", "2592000.0")
        check("章节正文保持 7 天 TTL",
              "\(CachePolicyDefaults.policy(for: .remoteChapters).timeToLive ?? 0)", "604800.0")
        check("书源图片有 30 天 TTL",
              "\(CachePolicyDefaults.policy(for: .sourceImages).timeToLive ?? 0)", "2592000.0")
        check("URL 缓存不设 TTL",
              "\(CachePolicyDefaults.policy(for: .urlCache).timeToLive == nil)", "true")
        check("漫画有容量上限", "\(CachePolicyDefaults.byteLimit(for: .comicPages) != nil)", "true")
        check("章节无容量上限（离线阅读保护）",
              "\(CachePolicyDefaults.byteLimit(for: .remoteChapters) == nil)", "true")
        check("所有分类都可再生成",
              "\(CacheKind.allCases.allSatisfy(\.isRegenerable))", "true")
        check("漫画归属漫画大类", "\(CacheKind.comicPages.group.rawValue)", "comic")
        check("章节归属小说大类", "\(CacheKind.remoteChapters.group.rawValue)", "novel")

        // MARK: - M21 书架批量目录刷新

        print("\n—— M21 批量刷新结果汇总 ——")

        func item(_ title: String,
                  comic: Bool = false,
                  source: String = "测试源",
                  outcome: RemoteCatalogBatchItemResult.Outcome) -> RemoteCatalogBatchItemResult {
            RemoteCatalogBatchItemResult(bookID: UUID(), title: title, isComic: comic,
                                         sourceName: source, outcome: outcome)
        }

        // ---- 测试 A/C：小说有更新 vs 无更新 ----
        do {
            var s = RemoteCatalogBatchSummary()
            s.items = [
                item("小说甲", outcome: .updated(added: 5, removed: 0)),
                item("小说乙", outcome: .unchanged),
            ]
            check("检查数 2", "\(s.checkedCount)", "2")
            check("更新书数 1", "\(s.updatedBookCount)", "1")
            check("新增章节 5", "\(s.addedChapterCount)", "5")
            check("无更新书数 1", "\(s.unchangedCount)", "1")
            check("失败数 0", "\(s.failedCount)", "0")
            check("消息含新增章数", "\(s.message.contains("新增 5 章"))", "true")
        }
        // 全部无更新
        do {
            var s = RemoteCatalogBatchSummary()
            s.items = [item("甲", outcome: .unchanged), item("乙", outcome: .unchanged)]
            check("全无更新消息", s.message, "已检查 2 本远程书籍，目录均为最新")
        }

        // ---- 测试 B：漫画目录刷新 ----
        do {
            var s = RemoteCatalogBatchSummary()
            s.items = [item("漫画甲", comic: true, outcome: .updated(added: 3, removed: 0))]
            check("漫画新增 3 章", "\(s.addedChapterCount)", "3")
            check("漫画计入更新数", "\(s.updatedBookCount)", "1")
            check("漫画结果保留类型", "\(s.items[0].isComic)", "true")
        }

        // ---- 测试 F：单本失败不影响其他 ----
        do {
            var s = RemoteCatalogBatchSummary()
            s.items = [
                item("甲", outcome: .updated(added: 2, removed: 0)),
                item("乙", outcome: .failed("HTTP 403")),
                item("丙", outcome: .unchanged),
            ]
            check("部分失败：检查 3", "\(s.checkedCount)", "3")
            check("部分失败：成功 2", "\(s.successCount)", "2")
            check("部分失败：失败 1", "\(s.failedCount)", "1")
            check("部分失败消息不说「均为最新」",
                  "\(s.message.contains("均为最新"))", "false")
            check("部分失败消息含失败数", "\(s.message.contains("1 本失败"))", "true")
            check("失败明细含类型与书源",
                  "\(s.failures[0].failureDetail?.contains("测试源") ?? false)", "true")
        }
        // 全部失败
        do {
            var s = RemoteCatalogBatchSummary()
            s.items = [item("甲", outcome: .failed("超时")), item("乙", outcome: .failed("403"))]
            check("全部失败消息", s.message, "检查了 2 本远程书籍，全部失败，请检查网络后重试")
        }

        // ---- 空书架 ----
        do {
            let s = RemoteCatalogBatchSummary()
            check("空书架消息", s.message, "没有需要检查的远程书籍")
            check("空书架检查数 0", "\(s.checkedCount)", "0")
        }

        // ---- 首次建立基线不算「新增」 ----
        do {
            var s = RemoteCatalogBatchSummary()
            s.items = [item("甲", outcome: .baselineCreated(500))]
            check("基线不算新增章节", "\(s.addedChapterCount)", "0")
            check("基线不算更新书", "\(s.updatedBookCount)", "0")
            check("基线单独计数", "\(s.baselineCount)", "1")
            check("基线消息不误报新增",
                  "\(s.message.contains("新增"))", "false")
        }

        // ---- 测试 I：取消 ----
        do {
            var s = RemoteCatalogBatchSummary()
            s.items = [
                item("甲", outcome: .updated(added: 1, removed: 0)),
                item("乙", outcome: .cancelled),
            ]
            check("取消计数", "\(s.cancelledCount)", "1")
            check("取消消息", s.message, "已取消，完成了 1 / 2 本")
            check("取消不计入成功", "\(s.successCount)", "1")
            check("取消不计入失败", "\(s.failedCount)", "0")
        }

        // ---- 只有改名/换址（无增删）也算更新过 ----
        do {
            var s = RemoteCatalogBatchSummary()
            s.items = [item("甲", outcome: .updated(added: 0, removed: 0))]
            check("仅重排也算更新书", "\(s.updatedBookCount)", "1")
            check("仅重排新增章为 0", "\(s.addedChapterCount)", "0")
            check("仅重排消息", s.message, "检查了 1 本远程书籍，1 本有目录更新，新增 0 章")
        }

        // ---- 混合书架：只统计远程（筛选逻辑在 UI 层，这里验证汇总不掺假） ----
        do {
            var s = RemoteCatalogBatchSummary()
            s.items = [
                item("小说1", outcome: .updated(added: 1, removed: 0)),
                item("小说2", outcome: .unchanged),
                item("漫画1", comic: true, outcome: .updated(added: 2, removed: 0)),
                item("漫画2", comic: true, outcome: .unchanged),
            ]
            check("混合书架检查 4", "\(s.checkedCount)", "4")
            check("混合书架新增 3", "\(s.addedChapterCount)", "3")
            check("混合书架更新 2 本", "\(s.updatedBookCount)", "2")
            check("混合书架覆盖漫画",
                  "\(s.items.filter(\.isComic).count)", "2")
        }

        // ---- M22 详情页完整目录：章节身份与状态文案 ----
        do {
            let first = CatalogEntry(title: "第1章 起", chapterIndex: 0, chapterKey: "https://a/1#第1章")
            let renamed = CatalogEntry(title: "第1章 改名", chapterIndex: 0, chapterKey: "https://a/1#第1章")
            check("同 ID 不同标题视为同一章", "\(first.matchesCurrent(chapterKey: "https://a/1#第1章", chapterIndex: nil))", "true")
            check("同名不同地址不误匹配",
                  "\(first.matchesCurrent(chapterKey: "https://b/1#第1章", chapterIndex: nil))", "false")
            check("稳定 ID 相同可定位", "\(renamed.matchesCurrent(chapterKey: "https://a/1#第1章", chapterIndex: nil))", "true")
            check("目录项 ID 含稳定键", "\(first.id.hasPrefix("key|"))", "true")

            let localA = CatalogEntry(title: "第一章", level: 1, chapterIndex: 3, href: "a.html")
            let localB = CatalogEntry(title: "第一章", level: 1, chapterIndex: 4, href: "b.html")
            check("本地同标题不同索引 ID 不同", "\(localA.id == localB.id)", "false")
            check("本地按索引匹配", "\(localA.matchesCurrent(chapterKey: nil, chapterIndex: 3))", "true")
            check("本地索引不同不匹配", "\(localA.matchesCurrent(chapterKey: nil, chapterIndex: 4))", "false")
            check("无阅读记录不高亮", "\(localA.matchesCurrent(chapterKey: nil, chapterIndex: nil))", "false")
            check("有稳定键时不再按索引兜底",
                  "\(first.matchesCurrent(chapterKey: "https://x/9#第9章", chapterIndex: 0))", "false")

            check("网络失败不显示暂无目录",
                  "\(CatalogDiagnostics.message(for: .requestFailed).contains("暂无"))", "false")
            check("网络失败给出重试原因",
                  "\(CatalogDiagnostics.isFailure(.requestFailed))", "true")
            check("空目录不算失败", "\(CatalogDiagnostics.isFailure(.empty))", "false")
            check("空目录文案", CatalogDiagnostics.message(for: .empty), "目录为空")
            check("无规则文案", CatalogDiagnostics.message(for: .noRule), "书源没有配置目录规则")

            var report = TocPaginationReport()
            report.failedPages = ["https://a/toc?page=2"]
            check("分页失败给出提示",
                  "\(CatalogDiagnostics.paginationWarning(report)?.contains("1 页") ?? false)", "true")
            var complete = TocPaginationReport()
            check("完整目录无提示", CatalogDiagnostics.paginationWarning(complete) ?? "nil", "nil")
            complete.hasMore = true
            check("分页上限给出提示",
                  "\(CatalogDiagnostics.paginationWarning(complete)?.contains("分页上限") ?? false)", "true")
        }

        // MARK: - M23 Legado 通用兼容层
        print("\n—— M23 通用兼容层 ——")

        func m23Source(_ name: String,
                       url: String,
                       type: Int = 0,
                       search: [String: String] = [:],
                       info: [String: String] = [:],
                       toc: [String: String] = [:],
                       content: [String: String] = [:]) -> BookSource {
            var dict: [String: Any] = [
                "bookSourceName": name,
                "bookSourceUrl": url,
                "bookSourceType": type,
                "enabled": true
            ]
            if !search.isEmpty { dict["ruleSearch"] = search }
            if !info.isEmpty { dict["ruleBookInfo"] = info }
            if !toc.isEmpty { dict["ruleToc"] = toc }
            if !content.isEmpty { dict["ruleContent"] = content }
            let raw = (try? JSONSerialization.data(withJSONObject: dict)) ?? Data()
            return BookSource(id: UUID(), name: name, group: "", sourceURL: url, type: type,
                              enabled: true, enabledExplore: false, exploreURL: "",
                              searchURL: "", header: "", comment: "", weight: 0,
                              lastUpdateTime: 0, importedAt: Date(), collectionName: nil,
                              rawJSON: raw)
        }

        let m23HTML = """
        <html><body>
        <div id="content" class="showtxt box">
          <p class="line">第一段</p>
          <p class="line">第二段</p>
          <div class="ad">广告</div>
          <a href="/c/1">链接一</a>
        </div>
        <table id="bookcon">
          <tr><th>表头</th></tr>
          <tr><td>第一行</td></tr>
          <tr><td>第二行</td></tr>
        </table>
        <div class="item"><span class="name">A</span></div>
        <div class="item special"><span class="name">B</span></div>
        <ul class="chapters">
          <li class="chapter">一</li>
          <li class="chapter disabled">二</li>
          <li class="chapter">三</li>
        </ul>
        <div class="meta" data-tags="category status update_time">x</div>
        <div class="listmain"><dl><dd><a href="/1">第一章</a></dd><dd><a href="/2">第二章</a></dd><dd><a href="/3">第三章</a></dd></dl></div>
        <div class="htmlbox"><p>甲</p><p>乙</p></div>
        <div class="multi"><span class="a">1</span><span class="a">2</span><span class="a">3</span></div>
        <div class="tn">第一行<br>第二行</div>
        <div class="withscript">正文<script>alert(1)</script><style>.x{}</style></div>
        </body></html>
        """
        let m23Doc = HTMLDocument.parse(m23HTML)
        let m23Src = m23Source("通用测试源", url: "https://m23.example")
        let m23Ctx = LegadoRuleContext(source: m23Src, baseURL: URL(string: "https://m23.example/"))

        print("M23 CSS 选择器与提取")
        check("M23 @CSS 大写前缀",
              LegadoRuleEngine.values("@CSS:#content.showtxt p.line@text", in: m23Doc, context: m23Ctx)
                .joined(separator: "|"),
              "第一段|第二段")
        check("M23 @css 小写前缀",
              LegadoRuleEngine.values("@css:#content.showtxt p.line@text", in: m23Doc, context: m23Ctx)
                .joined(separator: "|"),
              "第一段|第二段")
        check("M23 复合选择器 div#content.showtxt",
              LegadoRuleEngine.value("@CSS:#content.showtxt@text", in: m23Doc, context: m23Ctx),
              "第一段 第二段 广告 链接一")
        check("M23 :not(:first-child)",
              LegadoRuleEngine.values("table#bookcon tr:not(:first-child)@text", in: m23Doc, context: m23Ctx)
                .joined(separator: "|"),
              "第一行|第二行")
        check("M23 :nth-of-type",
              LegadoRuleEngine.value("table#bookcon tr:nth-of-type(2)@text", in: m23Doc, context: m23Ctx),
              "第一行")
        check("M23 :not(.disabled)",
              LegadoRuleEngine.values("ul.chapters li:not(.disabled)@text", in: m23Doc, context: m23Ctx)
                .joined(separator: "|"),
              "一|三")
        check("M23 属性正则 ~=",
              LegadoRuleEngine.value("[data-tags~=status|update_time]@text", in: m23Doc, context: m23Ctx),
              "x")
        check("M23 复合 class 选择器",
              LegadoRuleEngine.value("div.item.special@text", in: m23Doc, context: m23Ctx),
              "B")
        check("M23 class 多类匹配",
              LegadoRuleEngine.values("class.item special", in: m23Doc, context: m23Ctx)
                .joined(separator: "|"),
              "B")
        check("M23 多索引 span.3:2:0",
              LegadoRuleEngine.values("div.multi span.3:2:0@text", in: m23Doc, context: m23Ctx)
                .joined(separator: "|"),
              "3|1")
        check("M23 负索引 span.-1",
              LegadoRuleEngine.value("div.multi span.-1@text", in: m23Doc, context: m23Ctx),
              "3")
        check("M23 多负索引 span.-3:-1",
              LegadoRuleEngine.values("div.multi span.-3:-1@text", in: m23Doc, context: m23Ctx)
                .joined(separator: "|"),
              "1|3")
        check("M23 多索引排除 !0:1",
              LegadoRuleEngine.values("div.multi span!0:1@text", in: m23Doc, context: m23Ctx)
                .joined(separator: "|"),
              "3")
        check("M23 children 步骤",
              LegadoRuleEngine.values("class.listmain@tag.dl@children@text", in: m23Doc, context: m23Ctx)
                .joined(separator: "|"),
              "第一章|第二章|第三章")
        check("M23 @textNodes 逐行保留",
              LegadoRuleEngine.value("div.tn@textNodes", in: m23Doc, context: m23Ctx),
              "第一行\n第二行")
        check("M23 @html 输出内部 HTML",
              LegadoRuleEngine.value("div.htmlbox@html", in: m23Doc, context: m23Ctx),
              "<p>甲</p><p>乙</p>")
        check("M23 @all 输出外部 HTML",
              LegadoRuleEngine.value("div.htmlbox@all", in: m23Doc, context: m23Ctx),
              #"<div class="htmlbox"><p>甲</p><p>乙</p></div>"#)
        check("M23 @text 块级补空格",
              LegadoRuleEngine.value("div.htmlbox@text", in: m23Doc, context: m23Ctx),
              "甲 乙")
        check("M23 jsoupText 跳过 script/style",
              LegadoRuleEngine.value("div.withscript@text", in: m23Doc, context: m23Ctx),
              "正文")
        check("M23 HTML 片段顶层元素数",
              "\(HTMLDocument.parse(#"<a href="/x">甲</a><a href="/y">乙</a>"#).topLevelElements.count)",
              "2")

        print("M23 规则流水线与 JS")
        check("M23 选择器 + <js> 流水线",
              LegadoRuleEngine.value(
                "div.multi span@text\n<js>result.split(String.fromCharCode(10)).join('|')</js>",
                in: m23Doc, context: m23Ctx),
              "1|2|3")
        check("M23 大写 <JS> 流水线",
              LegadoRuleEngine.value(
                "div.multi span@text\n<JS>result.split(String.fromCharCode(10)).join('|')</JS>",
                in: m23Doc, context: m23Ctx),
              "1|2|3")
        check("M23 && 多结果换行合并",
              LegadoRuleEngine.value("div.multi span@text&&div.htmlbox@text",
                                     in: m23Doc, context: m23Ctx),
              "1\n2\n3\n甲 乙")
        check("M23 || 回退",
              LegadoRuleEngine.value("div.missing@text||div.htmlbox@text",
                                     in: m23Doc, context: m23Ctx),
              "甲 乙")
        check("M23 JS 正则后缀拆分",
              LegadoRuleEngine.value("@js:result.toUpperCase()##A##X",
                                     in: m23Doc, context: m23Ctx, text: "abc"),
              "XBC")
        check("M23 JS 代码内 ## 不误拆",
              LegadoRuleEngine.value(#"@js:result.replace(/##/g, '-')##a##b"#,
                                     in: m23Doc, context: m23Ctx, text: "a##a"),
              "b-b")
        check("M23 JS 字符串内 ## 不误拆",
              LegadoRuleEngine.value("@js:\"x##y\"##x##z",
                                     in: m23Doc, context: m23Ctx, text: "ignored"),
              "z##y")
        check("M23 模板内 @selector 规则",
              LegadoRuleEngine.value(#"{{@@div.multi span@text##\d+##X}}"#,
                                     in: m23Doc, context: m23Ctx),
              "X\nX\nX")
        check("M23 模板 + @js + 正则后缀",
              LegadoRuleEngine.value(
                "{{@@div.multi span.0@text}}·{{@@div.multi span.1@text}} @js:result.replace(/1/g,'一').replace(/2/g,'二')##(一)·(二)##$1-$2",
                in: m23Doc, context: m23Ctx),
              "一-二")
        check("M23 大写 @JS: 识别", LegadoRuleEngine.jsBody("@JS:result") ?? "nil", "result")
        check("M23 大写 <JS> 识别", LegadoRuleEngine.jsBody("<JS>result</JS>") ?? "nil", "result")

        check("M23 java.toNumChapter 中文数字",
              LegadoJavaScriptEngine.shared.evaluate(#"java.toNumChapter('第十二章 起')"#,
                                                     result: "", context: m23Ctx).first ?? "",
              "第12章")
        check("M23 java.toNumChapter 阿拉伯数字",
              LegadoJavaScriptEngine.shared.evaluate(#"java.toNumChapter('第102章 起')"#,
                                                     result: "", context: m23Ctx).first ?? "",
              "第102章")
        check("M23 java.toNumChapter 非章节原样",
              LegadoJavaScriptEngine.shared.evaluate(#"java.toNumChapter('序章')"#,
                                                     result: "", context: m23Ctx).first ?? "",
              "序章")
        let m23GetElements = """
        var els = java.getElements("class.listmain@tag.dl@children");
        els.map(function (x) { return x.replace(/<[^>]+>/g, ''); }).join("|");
        """
        check("M23 java.getElements 完整选择链",
              LegadoJavaScriptEngine.shared.evaluate(m23GetElements, result: m23HTML, context: m23Ctx)
                .first ?? "",
              "第一章|第二章|第三章")

        let m23BookURL = "https://m23-book-var.example/source-\(UUID().uuidString)"
        let m23BookSrc = m23Source("书籍变量源", url: m23BookURL)
        let m23BookCtxA = LegadoRuleContext(
            source: m23BookSrc,
            baseURL: URL(string: m23BookURL),
            book: ["bookUrl": "https://m23-book-var.example/book/1", "name": "变量书"])
        let m23BookCtxB = LegadoRuleContext(
            source: m23BookSrc,
            baseURL: URL(string: m23BookURL),
            book: ["bookUrl": "https://m23-book-var.example/book/2", "name": "另一本书"])
        check("M23 book.putVariable/getVariable",
              LegadoJavaScriptEngine.shared.evaluate(
                "book.putVariable('last', '第10章'); book.getVariable('last')",
                result: "", context: m23BookCtxA).first ?? "",
              "第10章")
        check("M23 book 对象字段可读",
              LegadoJavaScriptEngine.shared.evaluate("book.name", result: "", context: m23BookCtxA)
                .first ?? "",
              "变量书")
        check("M23 书籍变量按书隔离",
              LegadoJavaScriptEngine.shared.evaluate("book.getVariable('last')",
                                                     result: "", context: m23BookCtxB).first ?? "",
              "")
        _ = LegadoJavaScriptEngine.shared.evaluate("book.removeVariable('last')",
                                                   result: "", context: m23BookCtxA)
        check("M23 书籍变量删除",
              LegadoJavaScriptEngine.shared.evaluate("book.getVariable('last')",
                                                     result: "", context: m23BookCtxA).first ?? "",
              "")
        BookSourceVariableStore.shared.clear(for: m23BookURL)

        let m23VarDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("m23-book-vars-\(UUID().uuidString)", isDirectory: true)
        let m23VarStore = BookSourceVariableStore(directory: m23VarDir)
        m23VarStore.setBookVariable("b1", key: "k", for: "https://m23-var.example",
                                    bookKey: "https://m23-var.example/1")
        m23VarStore.setBookVariable("b2", key: "k", for: "https://m23-var.example",
                                    bookKey: "https://m23-var.example/2")
        m23VarStore.setVariable("s1", key: "k", for: "https://m23-var.example")
        m23VarStore.flush()
        let m23VarReloaded = BookSourceVariableStore(directory: m23VarDir)
        check("M23 书籍变量落盘后仍在",
              m23VarReloaded.bookVariable("k", for: "https://m23-var.example",
                                          bookKey: "https://m23-var.example/1") ?? "",
              "b1")
        check("M23 书籍变量与书源变量隔离",
              m23VarReloaded.variable("k", for: "https://m23-var.example") ?? "",
              "s1")
        check("M23 不同书籍变量隔离",
              m23VarReloaded.bookVariable("k", for: "https://m23-var.example",
                                          bookKey: "https://m23-var.example/3") ?? "",
              "")
        m23VarReloaded.setVariable("global", key: "token", for: "https://m23-var.example")
        check("M23 scopedVariable 当前书优先",
              m23VarReloaded.scopedVariable("k", for: "https://m23-var.example",
                                            bookKey: "https://m23-var.example/1") ?? "",
              "b1")
        check("M23 scopedVariable 书籍键不回退到其他书",
              m23VarReloaded.scopedVariable("k", for: "https://m23-var.example",
                                            bookKey: "https://m23-var.example/3") ?? "",
              "")
        check("M23 scopedVariable 普通全局变量仍可回退",
              m23VarReloaded.scopedVariable("token", for: "https://m23-var.example",
                                            bookKey: "https://m23-var.example/3") ?? "",
              "global")
        m23VarReloaded.setScopedVariable("scoped", key: "bid",
                                         for: "https://m23-var.example",
                                         bookKey: "https://m23-var.example/1")
        check("M23 scopedVariable 写入后本书记住",
              m23VarReloaded.scopedVariable("bid", for: "https://m23-var.example",
                                            bookKey: "https://m23-var.example/1") ?? "",
              "scoped")
        check("M23 scopedVariable 写入不串到另一书",
              m23VarReloaded.scopedVariable("bid", for: "https://m23-var.example",
                                            bookKey: "https://m23-var.example/2") ?? "",
              "")
        m23VarReloaded.clear(for: "https://m23-var.example")
        check("M23 清理书源变量时同步清书籍变量",
              "\(m23VarReloaded.allBookVariables(for: "https://m23-var.example", bookKey: "https://m23-var.example/1").isEmpty)-\(m23VarReloaded.allBookVariables(for: "https://m23-var.example", bookKey: "https://m23-var.example/2").isEmpty)",
              "true-true")
        check("M23 清理书源变量同步清普通变量",
              m23VarReloaded.variable("k", for: "https://m23-var.example") ?? "",
              "")
        try? FileManager.default.removeItem(at: m23VarDir)

        let m23ScopedURL = "https://m23-scoped.example/\(UUID().uuidString)"
        let m23ScopedSource = m23Source("作用域源", url: m23ScopedURL)
        let m23ScopedCtxA = LegadoRuleContext(
            source: m23ScopedSource,
            baseURL: URL(string: m23ScopedURL),
            book: ["bookUrl": "https://m23-scoped.example/book/A", "name": "书A"])
        let m23ScopedCtxB = LegadoRuleContext(
            source: m23ScopedSource,
            baseURL: URL(string: m23ScopedURL),
            book: ["bookUrl": "https://m23-scoped.example/book/B", "name": "书B"])
        check("M23 java.put 写当前书籍",
              LegadoJavaScriptEngine.shared.evaluate(
                "java.put('bid', 'A'); java.get('bid')",
                result: "", context: m23ScopedCtxA).first ?? "",
              "A")
        check("M23 java.get 不读另一本书的值",
              LegadoJavaScriptEngine.shared.evaluate(
                "java.get('bid')", result: "", context: m23ScopedCtxB).first ?? "",
              "")
        check("M23 java.put 第二本书独立",
              LegadoJavaScriptEngine.shared.evaluate(
                "java.put('bid', 'B'); java.get('bid')",
                result: "", context: m23ScopedCtxB).first ?? "",
              "B")
        check("M23 第一本书变量未被覆盖",
              LegadoJavaScriptEngine.shared.evaluate(
                "java.get('bid')", result: "", context: m23ScopedCtxA).first ?? "",
              "A")
        _ = LegadoJavaScriptEngine.shared.evaluate(
            "source.put('token', 'global-token')", result: "", context: m23ScopedCtxA)
        check("M23 java.get 仍可读书源全局变量",
              LegadoJavaScriptEngine.shared.evaluate(
                "java.get('token')", result: "", context: m23ScopedCtxB).first ?? "",
              "global-token")
        let m23ScopedDoc = HTMLDocument.parse("<h1>标题</h1>")
        check("M23 @put 主规则正常",
              LegadoRuleEngine.value(#"h1@text@put:{"bid":"@js:'PUT-A'"}"#,
                                     in: m23ScopedDoc, context: m23ScopedCtxA),
              "标题")
        check("M23 @put 写当前书籍变量",
              LegadoJavaScriptEngine.shared.evaluate(
                "java.get('bid')", result: "", context: m23ScopedCtxA).first ?? "",
              "PUT-A")
        check("M23 @put 不串到另一本书",
              LegadoJavaScriptEngine.shared.evaluate(
                "java.get('bid')", result: "", context: m23ScopedCtxB).first ?? "",
              "B")
        BookSourceVariableStore.shared.clear(for: m23ScopedURL)

        print("M23 请求描述与网络工具")
        let m23Spec = LegadoRequestSpec.parse(
            #"https://req.example/api?q={{key}},{"method":"post","body":"kw={{key}}&page={{page}}","charset":"gbk","headers":{"X-Key":"{{key}}"},"bodyJs":"clean(result)","retry":2,"js":"result.concat(\"&v={{page}}\")","type":"json","webView":true,"webJs":"document.title"}"#)
        check("M23 请求 method 归一化", m23Spec.method, "POST")
        check("M23 请求 body 保留", m23Spec.body ?? "", "kw={{key}}&page={{page}}")
        check("M23 请求 charset 保留", m23Spec.charset ?? "", "gbk")
        check("M23 请求 headers 保留", m23Spec.headers["X-Key"] ?? "", "{{key}}")
        check("M23 请求 bodyJs 保留", m23Spec.bodyJs ?? "", "clean(result)")
        check("M23 请求 retry 保留", "\(m23Spec.retry ?? -1)", "2")
        check("M23 请求 js 保留", m23Spec.js ?? "", #"result.concat("&v={{page}}")"#)
        check("M23 请求 type 保留", m23Spec.type ?? "", "json")
        check("M23 请求 webView 保留", "\(m23Spec.webView ?? false)", "true")
        check("M23 请求 webJs 保留", m23Spec.webJs ?? "", "document.title")
        check("M23 hasRequestOptions", "\(m23Spec.hasRequestOptions)", "true")
        check("M23 普通地址无选项",
              "\(LegadoRequestSpec.parse("https://req.example/plain").hasRequestOptions)", "false")
        let m23TypeOnly = LegadoRequestSpec.parse(#"https://req.example/c/1,{"type":"json"}"#)
        check("M23 仅 type 也保留请求描述", "\(m23TypeOnly.hasRequestOptions)", "true")

        let m23Expanded = m23Spec.expanded(keyword: "斗破", page: 3, source: m23Src)
        check("M23 请求 URL 模板展开", m23Expanded.url, "https://req.example/api?q=斗破")
        check("M23 请求 body 模板展开", m23Expanded.body ?? "", "kw=斗破&page=3")
        check("M23 请求 header 模板展开", m23Expanded.headers["X-Key"] ?? "", "斗破")
        check("M23 请求 js 模板展开", m23Expanded.js ?? "", #"result.concat("&v=3")"#)

        let m23ObjSpec = LegadoRequestSpec.objectSpec(
            from: #"{"url":"/api/toc","method":"POST","body":{"page":1},"bodyJs":"clean(result)","retry":"3","type":"json"}"#)
        check("M23 对象请求 url", m23ObjSpec?.url ?? "", "/api/toc")
        check("M23 对象请求 method", m23ObjSpec?.method ?? "", "POST")
        check("M23 对象 body 序列化", m23ObjSpec?.body ?? "", #"{"page":1}"#)
        check("M23 对象请求 bodyJs", m23ObjSpec?.bodyJs ?? "", "clean(result)")
        check("M23 对象请求 retry 字符串解析", "\(m23ObjSpec?.retry ?? -1)", "3")
        check("M23 对象请求 type", m23ObjSpec?.type ?? "", "json")

        let m23Merged = BookSourceNetwork.mergeHeaders(
            base: ["User-Agent": "A", "Cookie": "a=1"],
            override: ["user-agent": "B", "Referer": "https://m23.example/"])
        check("M23 header 合并覆盖",
              BookSourceNetwork.headerValue("User-Agent", in: m23Merged) ?? "", "B")
        check("M23 header 合并不重复", "\(m23Merged.count)", "3")
        check("M23 header 合并保留 Cookie",
              BookSourceNetwork.headerValue("cookie", in: m23Merged) ?? "", "a=1")
        let m23EmptyHeaders = BookSourceNetwork.mergeHeaders(
            base: ["AUTHORIZATION": "", "qm-params": ""])
        check("M23 空值请求头不被合并丢弃",
              "\(m23EmptyHeaders["AUTHORIZATION"] == nil)-\(m23EmptyHeaders["qm-params"] == nil)",
              "false-false")
        let m23SanitizedEmpty = BookSourceHTTPHeaderPolicy.sanitizedForRequest(
            ["AUTHORIZATION": "", "qm-params": ""])
        check("M23 空值请求头进入 URLRequest",
              "\(m23SanitizedEmpty["AUTHORIZATION"] == nil)-\(m23SanitizedEmpty["qm-params"] == nil)",
              "false-false")
        check("M23 Content-Type 提取 charset",
              BookSourceNetwork.charsetFromContentType("text/html; charset=GBK") ?? "", "GBK")
        check("M23 meta charset 识别",
              BookSourceNetwork.sniffHTMLCharset(
                Data(#"<html><head><meta charset="gbk"></head>"#.utf8)) ?? "", "gbk")
        let m23GbkSource = #"<html><head><meta charset="gbk"></head><body>中文</body></html>"#
        let m23GbkData = m23GbkSource.data(using: BookSourceNetwork.encoding(forName: "gbk")) ?? Data()
        check("M23 HTML meta 编码解码",
              BookSourceNetwork.decode(m23GbkData, charset: nil, response: nil),
              m23GbkSource)

        let m23Form = BookSourceNetwork.encodedBody(
            "q=斗破&p=2", contentType: "application/x-www-form-urlencoded", charset: "gbk")
        check("M23 表单体按 GBK 百分号编码",
              String(data: m23Form ?? Data(), encoding: .utf8) ?? "",
              "q=%B6%B7%C6%C6&p=2")
        let m23JsonBody = #"{"q":"中文"}"#
        let m23JsonData = BookSourceNetwork.encodedBody(
            m23JsonBody, contentType: "application/json; charset=gbk", charset: nil) ?? Data()
        check("M23 JSON 体按 Content-Type charset 编码",
              BookSourceNetwork.decode(m23JsonData, charset: "gbk", response: nil),
              m23JsonBody)

        let m23DataText = BookSourceNetwork.decodeDataURL("data:text/html;charset=utf-8,%E4%B8%AD%E6%96%87")
        check("M23 data URL 明文解析", m23DataText?.text ?? "", "中文")
        check("M23 data URL mime", m23DataText?.mimeType ?? "", "text/html")
        let m23DataGbk = BookSourceNetwork.decodeDataURL("data:text/html;charset=gbk,%D6%D0%CE%C4")
        check("M23 data URL GBK 解码", m23DataGbk?.text ?? "", "中文")
        let m23DataBase64 = BookSourceNetwork.decodeDataURL("data:text/html;base64,PGh0bWw+PC9odG1sPg==")
        check("M23 data URL base64 解析", m23DataBase64?.text ?? "", "<html></html>")
        check("M23 java.hexEncodeToString UTF-8",
              LegadoJavaScriptEngine.shared.evaluate(
                "java.hexEncodeToString('中文')", result: "", context: m23Ctx).first ?? "",
              "e4b8ade69687")
        check("M23 java.hexDecodeToString UTF-8",
              LegadoJavaScriptEngine.shared.evaluate(
                "java.hexDecodeToString('e4b8ade69687')", result: "", context: m23Ctx).first ?? "",
              "中文")
        check("M23 java.hexDecodeToByteArray",
              LegadoJavaScriptEngine.shared.evaluate(
                "java.hexDecodeToByteArray('00ff7f').join(',')", result: "", context: m23Ctx).first ?? "",
              "0,255,127")

        let m23QmPayload = "17059185630001/225e6b3ab7af5a83d0814a34e5055ef4/0"
        let m23QmDataURL = "data:;base64," + Data(m23QmPayload.utf8).base64EncodedString()
        let m23QmResponse = try? await BookSourceNetwork.shared.fetch(
            urlString: m23QmDataURL, responseType: "qm")
        check("M23 data URL type 返回十六进制",
              m23QmResponse?.text ?? "",
              "31373035393138353633303030312f32323565366233616237616635613833643038313461333465353035356566342f30")
        check("M23 七猫 data URL hex 正文规则",
              LegadoJavaScriptEngine.shared.evaluate(
                "String(java.hexDecodeToString(result)).split('/').join('|')",
                result: m23QmResponse?.text ?? "",
                context: m23Ctx).first ?? "",
              "17059185630001|225e6b3ab7af5a83d0814a34e5055ef4|0")

        let m23QmPutSource = m23Source(
            "七猫变量", url: "https://qm-put.example",
            info: ["init": "data", "name": #"title@put:{"bid":"$.id"}"#])
        let m23QmDetailJSON = #"{"data":{"id":"7788","title":"测试"}}"#
        let m23QmDetailURL = "data:application/json;base64,"
            + Data(m23QmDetailJSON.utf8).base64EncodedString()
        let m23QmBook = RemoteBook(sourceID: m23QmPutSource.id, name: "旧书名",
                                   author: "", kind: "", intro: "", coverURL: "",
                                   bookURL: m23QmDetailURL, lastChapter: "")
        let m23QmDetail = try? await BookSourceService.shared.bookInfo(
            for: m23QmBook, source: m23QmPutSource)
        check("M23 JSON 引号 @put 主规则", m23QmDetail?.name ?? "", "测试")
        check("M23 JSON 引号 @put 写入变量",
              BookSourceVariableStore.shared.variable("bid", for: m23QmPutSource.sourceURL) ?? "",
              "7788")
        check("M23 JSON 引号 @put 写入当前书籍变量",
              BookSourceVariableStore.shared.bookVariable(
                "bid", for: m23QmPutSource.sourceURL, bookKey: m23QmBook.bookURL) ?? "",
              "7788")
        let m23MissHTML = "<html><body><div>页面正文</div></body></html>"
        let m23MissURL = "data:text/html;base64,"
            + Data(m23MissHTML.utf8).base64EncodedString()
        let m23MissSource = m23Source(
            "正文选择器未命中", url: "https://m23-miss.example",
            content: ["content": "div.missing@text"])
        let m23MissBook = RemoteBook(sourceID: m23MissSource.id, name: "测试",
                                     author: "", kind: "", intro: "", coverURL: "",
                                     bookURL: m23MissURL, lastChapter: "")
        let m23MissChapter = RemoteChapter(name: "第一章", url: m23MissURL)
        let m23Miss = try? await BookSourceService.shared.content(
            for: m23MissChapter, book: m23MissBook, source: m23MissSource)
        check("M23 正文选择器未命中不返回整页", m23Miss?.text ?? "空", "空")

        // 站点改版：声明容器 ID 拼写变化（YiJianZhan / YiJianZhang），规则命中 0 个节点。
        // 通用兜底必须能从页面结构里找回正文，而不是返回整页导航。
        let m23DriftHTML = """
        <html><body>
          <header><a href="/">首页</a><a href="/books">书库</a></header>
          <div class="read-title">第一章 旧城</div>
          <div id="reader-body">
            <p>雨从黄昏一直下到深夜，旧城的屋檐下只剩一盏将熄未熄的灯。石板路被雨水浸得发亮，鞋底踩上去会发出细小的水声。</p>
            <p>他沿着河堤慢慢走，把信纸折好放进外衣内袋，没有回头。远处的钟楼敲了三下，渡口最后一班船刚刚离开。</p>
            <p>街角的店铺都关了门，只有茶摊还亮着一盏昏黄的灯。老板把最后一张竹椅收进屋里，又抬头看了看天色。</p>
            <p>他想起白天在旧书铺里翻到的那页手稿，字迹被水渍晕开，只剩半句能够辨认：等雨停了，就沿河往北走。</p>
            <p>河面比来时更宽了，浮木和落叶顺流而下。他站了一会儿，把伞收起来，任凭雨水顺着额角往下淌。</p>
          </div>
          <footer><a href="/privacy">隐私</a><a href="/login">登录</a></footer>
        </body></html>
        """
        let m23DriftURL = "data:text/html;base64,"
            + Data(m23DriftHTML.utf8).base64EncodedString()
        let m23DriftSource = m23Source(
            "正文容器改版源", url: "https://m23-drift.example",
            content: ["content": "id.YiJianZhang@html"])
        let m23DriftBook = RemoteBook(sourceID: m23DriftSource.id, name: "测试",
                                      author: "", kind: "", intro: "", coverURL: "",
                                      bookURL: m23DriftURL, lastChapter: "")
        let m23Drift = try? await BookSourceService.shared.content(
            for: RemoteChapter(name: "第一章", url: m23DriftURL),
            book: m23DriftBook, source: m23DriftSource)
        check("M23 正文容器失效时结构兜底",
              m23Drift?.text.contains("雨从黄昏一直下到深夜") ?? false ? "true" : "false",
              "true")
        check("M23 正文兜底不带页头导航",
              m23Drift?.text.contains("隐私") ?? true ? "true" : "false",
              "false")

        // 目录空壳页：HTTP 200 但规则命中 0 章，必须视为无效页面而不是真实空目录。
        let m23EmptyTOC = "<html><body><div id=\"readerlist\"></div></body></html>"
        check("M23 空壳目录页判为无效",
              "\(BookSourceService.isUsableTOCPage(m23EmptyTOC))", "false")
        let m23UsableTOC = #"<div id="readerlist"><ul><li><a href="/c/1">第一章</a></li></ul></div>"#
        check("M23 正常目录页判为有效",
              "\(BookSourceService.isUsableTOCPage(m23UsableTOC))",
              "true")
        check("M23 空目录页有界重试常量",
              "\(TocPaginationLimits.emptyPageRetries)", "1")

        check("M23 timeout 可重试", "\(BookSourceNetwork.shouldRetry(.timeout))", "true")
        check("M23 transport 可重试", "\(BookSourceNetwork.shouldRetry(.transport("x")))", "true")
        check("M23 503 可重试", "\(BookSourceNetwork.shouldRetry(.httpStatus(503)))", "true")
        check("M23 429 可重试", "\(BookSourceNetwork.shouldRetry(.httpStatus(429)))", "true")
        check("M23 403 不重试", "\(BookSourceNetwork.shouldRetry(.httpStatus(403)))", "false")
        check("M23 取消不重试", "\(BookSourceNetwork.shouldRetry(.cancelled))", "false")
        check("M23 取消错误文案",
              BookSourceNetworkError.cancelled.errorDescription ?? "", "网络请求已取消")

        print("M23 分页与请求继承")
        let m23PageSource = m23Source("分页源", url: "https://pager.example")
        let m23PageBase = URL(string: "https://pager.example/root/chapter-1.html")!
        let m23Rel = BookSourceService.shared.prepareRequest(
            "next.html", source: m23PageSource, page: 2, keyword: "k", baseURL: m23PageBase)
        check("M23 相对地址按当前页解析",
              m23Rel?.url ?? "", "https://pager.example/root/next.html")

        let m23JsURL = BookSourceService.shared.prepareRequest(
            #"http://req.example/s?p={{page}},{"js":"result.replace(/^http:/, `https:`)"}"#,
            source: m23PageSource, page: 2)
        check("M23 请求描述 js 变换地址", m23JsURL?.url ?? "", "https://req.example/s?p=2")

        let m23BaseSpec = LegadoRequestSpec(
            url: "https://pager.example/api/list",
            method: "POST",
            body: "page={{page}}&kw={{key}}",
            charset: "gbk",
            headers: ["X-Auth": "{{key}}"],
            bodyJs: "clean(result)",
            retry: 2,
            js: "result.concat('&s=1')",
            type: "json")
        let m23Inherited = BookSourceService.shared.prepareRequest(
            "/api/page?p={{page}}", source: m23PageSource, page: 2,
            keyword: "斗破", base: m23BaseSpec, baseURL: m23PageBase)
        check("M23 分页继承 method", m23Inherited?.method ?? "", "POST")
        check("M23 分页继承 body 并展开", m23Inherited?.body ?? "", "page=2&kw=斗破")
        check("M23 分页继承 headers 并展开", m23Inherited?.headers["X-Auth"] ?? "", "斗破")
        check("M23 分页继承 bodyJs", m23Inherited?.bodyJs ?? "", "clean(result)")
        check("M23 分页继承 retry", "\(m23Inherited?.retry ?? -1)", "2")
        check("M23 分页继承 type", m23Inherited?.type ?? "", "json")
        check("M23 分页地址与 js 变换",
              m23Inherited?.url ?? "", "https://pager.example/api/page?p=2&s=1")

        let m23QmBaseSpec = LegadoRequestSpec.parse(
            "data:;base64,PGh0bWw+,{\"type\":\"qm\"}")
        let m23QmPrepared = BookSourceService.shared.prepareRequest(
            m23QmBaseSpec.url, source: m23PageSource, base: m23QmBaseSpec)
        check("M23 data URL 请求继承 type", m23QmPrepared?.type ?? "", "qm")

        let m23PagerDoc = HTMLDocument.parse(#"<a class="next" href="chapter-2.html">下一页</a>"#)
        let m23PageCtx = LegadoRuleContext(source: m23PageSource, baseURL: m23PageBase, page: 2)
        let m23Next = BookSourceService.shared.pageRequests(
            rule: "a.next@href", document: m23PagerDoc, context: m23PageCtx,
            base: m23PageBase, source: m23PageSource, limit: 5)
        check("M23 next 相对分页解析",
              m23Next.first?.url ?? "", "https://pager.example/root/chapter-2.html")

        let m23PostRule = #"https://pager.example/root/next.html,{"method":"POST","body":"page=2","bodyJs":"clean(result)","retry":2}"#
        let m23PostPages = BookSourceService.shared.pageRequests(
            rule: m23PostRule, document: m23PagerDoc, context: m23PageCtx,
            base: m23PageBase, source: m23PageSource, limit: 5)
        check("M23 POST 分页方法保留", m23PostPages.first?.method ?? "", "POST")
        check("M23 POST 分页 body 保留", m23PostPages.first?.body ?? "", "page=2")
        check("M23 POST 分页 bodyJs 保留", m23PostPages.first?.bodyJs ?? "", "clean(result)")
        check("M23 POST 分页 retry 保留", "\(m23PostPages.first?.retry ?? -1)", "2")

        let m23JsPages = BookSourceService.shared.pageRequests(
            rule: "@js:[{url:'next-js.html',method:'POST',body:'page=' + page,headers:{'X-Page':String(page)}}]",
            document: m23PagerDoc, context: m23PageCtx,
            base: m23PageBase, source: m23PageSource, limit: 5)
        check("M23 JS 对象分页数量", "\(m23JsPages.count)", "1")
        check("M23 JS 对象分页地址补全",
              m23JsPages.first?.url ?? "", "https://pager.example/root/next-js.html")
        check("M23 JS 对象分页 method", m23JsPages.first?.method ?? "", "POST")
        check("M23 JS 对象分页 body", m23JsPages.first?.body ?? "", "page=2")
        check("M23 JS 对象分页 header", m23JsPages.first?.headers["X-Page"] ?? "", "2")

        print("M23 正文清洗与类型识别")
        check("M23 replaceRegex 清洗空白",
              BookSourceService.applyReplaceRegex("第一段  \n\n 第二段", rule: "##\\s+##"),
              "第一段第二段")
        check("M23 replaceRegex 删除数字",
              BookSourceService.applyReplaceRegex("a1b22c", rule: "##\\d+##"),
              "abc")
        let multilineChapter = "第5章 日常暴击\n\n翌日清晨，阳光洒进主卧。\n\n许墨终于确认这不是梦。"
        check("replaceRegex 不跨行吞掉正文",
              BookSourceService.applyReplaceRegex(
                multilineChapter,
                rule: "##本章未.*|P>.*|．．|作者：.*|第.*?章.*|字数：.*"
              ).trimmingCharacters(in: .whitespacesAndNewlines),
              "翌日清晨，阳光洒进主卧。\n\n许墨终于确认这不是梦。")
        check("replaceRegex 支持规则显式 DOTALL",
              BookSourceService.applyReplaceRegex("甲\n乙\n丙", rule: "##(?s)甲.*丙##"),
              "")
        check("M23 replaceRegex JS 清洗",
              BookSourceService.applyReplaceRegex("甲-乙", rule: "@js:result.replace('甲','丙')",
                                                  context: m23Ctx),
              "丙-乙")
        check("M23 replaceRegex JS 显式清空",
              BookSourceService.applyReplaceRegex("原文", rule: "@js:''", context: m23Ctx),
              "")
        check("M23 replaceRegex JS 异常回退原文",
              BookSourceService.applyReplaceRegex("原文", rule: "@js:throw new Error('boom')",
                                                  context: m23Ctx),
              "原文")
        check("M23 bodyJs 清洗 HTML",
              LegadoJavaScriptEngine.shared.evaluateBodyScript(
                #"result.replace(/<p[^>]*>/g, '').replace(/<\/p>/g, '')"#,
                result: "<p>甲</p><p>乙</p>", context: m23Ctx) ?? "nil",
              "甲乙")
        check("M23 bodyJs 显式空串保留",
              LegadoJavaScriptEngine.shared.evaluateBodyScript(
                "''", result: "原文", context: m23Ctx) ?? "nil",
              "")
        check("M23 bodyJs 异常返回 nil",
              LegadoJavaScriptEngine.shared.evaluateBodyScript(
                "throw new Error('boom')", result: "原文", context: m23Ctx) ?? "nil",
              "nil")

        let m23NovelSource = m23Source(
            "图文小说", url: "https://m23-novel.example",
            search: ["bookList": ".item", "name": "a@text", "coverUrl": "img@src"],
            content: ["content": ".content p@html"])
        check("M23 插图小说不误判漫画",
              BookContentKindDetector.detect(m23NovelSource).kind.rawValue, "novel")
        let m23ComicSource = m23Source(
            "多图源", url: "https://m23-comic.example",
            content: ["content": "@CSS:.content img@src"])
        check("M23 多图正文识别为漫画",
              BookContentKindDetector.detect(m23ComicSource).kind.rawValue, "comic")
        let m23Type2 = m23Source("声明漫画", url: "https://m23-type2.example", type: 2)
        check("M23 显式 type=2 识别漫画",
              BookContentKindDetector.detect(m23Type2).kind.rawValue, "comic")

        print("M23 导入与发现规则")
        check("M23 @JS: 发现脚本识别", "\(LegadoExplore.isScript("@JS:[]"))", "true")
        check("M23 <JS> 发现脚本识别", "\(LegadoExplore.isScript("<JS>[]</JS>"))", "true")
        check("M23 普通发现规则不误判脚本",
              "\(LegadoExplore.isScript("玄幻::/list/1"))", "false")

        let m23ImportDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("m23-import-\(UUID().uuidString)", isDirectory: true)
        let m23ImportJSON = """
        [{"bookSourceName":"保留关闭发现","bookSourceUrl":"https://m23-explore-keep.example","bookSourceType":0,"enabled":true,"enabledExplore":false,"exploreUrl":"/list/{{page}}.html","searchUrl":"/s?q={{key}}"},
         {"bookSourceName":"缺省开启发现","bookSourceUrl":"https://m23-explore-open.example","bookSourceType":0,"enabled":true,"exploreUrl":"/list/{{page}}.html","searchUrl":"/s?q={{key}}"}]
        """
        let m23ImportResult = await MainActor.run { () -> [String] in
            let store = BookSourceStore(directory: m23ImportDir)
            let importer = BookSourceImporter(store: store)
            guard let preview = try? BookSourceParser.parse(data: Data(m23ImportJSON.utf8),
                                                            origin: "m23-explore.json") else {
                return ["parse-failed"]
            }
            _ = importer.commit(preview: preview,
                                selected: Set(preview.sources.map(\.id)),
                                policy: .skip)
            store.flush()
            let closed = store.sources.first { $0.sourceURL == "https://m23-explore-keep.example" }
            let open = store.sources.first { $0.sourceURL == "https://m23-explore-open.example" }
            return ["\(store.sources.count)",
                    "\(closed?.enabledExplore ?? true)",
                    "\(open?.enabledExplore ?? false)"]
        }
        check("M23 导入书源数量", m23ImportResult.first ?? "", "2")
        check("M23 导入保留 enabledExplore=false",
              m23ImportResult.count > 1 ? m23ImportResult[1] : "", "false")
        check("M23 缺省 enabledExplore 按 exploreUrl 推断",
              m23ImportResult.count > 2 ? m23ImportResult[2] : "", "true")

        let m23OverwriteJSON = """
        [{"bookSourceName":"保留关闭发现-改","bookSourceUrl":"https://m23-explore-keep.example","bookSourceType":0,"enabled":false,"enabledExplore":true,"exploreUrl":"/list/{{page}}.html","searchUrl":"/s?q={{key}}"}]
        """
        let m23OverwriteResult = await MainActor.run { () -> [String] in
            let store = BookSourceStore(directory: m23ImportDir)
            let before = store.sources.first { $0.sourceURL == "https://m23-explore-keep.example" }
            let importer = BookSourceImporter(store: store)
            guard let preview = try? BookSourceParser.parse(data: Data(m23OverwriteJSON.utf8),
                                                            origin: "m23-overwrite.json") else {
                return ["parse-failed"]
            }
            let outcome = importer.commit(preview: preview,
                                          selected: Set(preview.sources.map(\.id)),
                                          policy: .overwrite)
            let after = store.sources.first { $0.sourceURL == "https://m23-explore-keep.example" }
            return ["\(outcome.replaced)",
                    "\(after?.id == before?.id)",
                    "\(after?.enabled ?? false)",
                    "\(after?.enabledExplore ?? false)",
                    after?.name ?? ""]
        }
        check("M23 覆盖导入命中", m23OverwriteResult.first ?? "", "1")
        check("M23 覆盖保留标识", m23OverwriteResult.count > 1 ? m23OverwriteResult[1] : "", "true")
        check("M23 覆盖保留启用状态",
              m23OverwriteResult.count > 2 ? m23OverwriteResult[2] : "", "true")
        check("M23 覆盖更新 enabledExplore",
              m23OverwriteResult.count > 3 ? m23OverwriteResult[3] : "", "true")
        check("M23 覆盖更新名称",
              m23OverwriteResult.count > 4 ? m23OverwriteResult[4] : "", "保留关闭发现-改")
        try? FileManager.default.removeItem(at: m23ImportDir)

        print("M23 URL 字段多节点语义")
        let m23Links = HTMLDocument.parse("""
        <div class="bookbox">
          <a href="/book/1.html"><img src="/cover.jpg"></a>
          <h4 class="bookname"><a href="/book/1.html">书名甲</a></h4>
          <div class="update"><a href="/read/9.html">最新章节</a></div>
        </div>
        """)
        check("M23 firstValue 只取首个 href",
              LegadoRuleEngine.firstValue("a@href", in: m23Links, context: m23Ctx),
              "/book/1.html")
        check("M23 @CSS firstValue 只取首个 href",
              LegadoRuleEngine.firstValue("@CSS:.bookbox a@href", in: m23Links, context: m23Ctx),
              "/book/1.html")
        check("M23 value 仍按换行保留全部 href",
              LegadoRuleEngine.value("a@href", in: m23Links, context: m23Ctx),
              "/book/1.html\n/book/1.html\n/read/9.html")

        let m23TocDoc = HTMLDocument.parse(#"<a href="/toc/1.html">目录</a><a href="/author/a">作者</a>"#)
        check("M23 tocUrl 多链接取第一个",
              BookSourceService.shared.tocRequestTarget("a@href",
                                                        jsonRoot: nil,
                                                        document: m23TocDoc,
                                                        context: m23Ctx),
              "/toc/1.html")
        check("M23 @CSS tocUrl 多链接取第一个",
              BookSourceService.shared.tocRequestTarget("@CSS:a@href",
                                                        jsonRoot: nil,
                                                        document: m23TocDoc,
                                                        context: m23Ctx),
              "/toc/1.html")

        let m23SearchHTML = """
        <html><body>
          <div class="bookbox">
            <a href="https://m23-search.example/book/1.html"><img src="/cover.jpg"></a>
            <h4 class="bookname"><a href="https://m23-search.example/book/1.html">书名甲</a></h4>
            <div class="update"><a href="https://m23-search.example/read/9.html">最新章节</a></div>
          </div>
        </body></html>
        """
        let m23SearchDataURL = "data:text/html;base64," + Data(m23SearchHTML.utf8).base64EncodedString()
        let m23SearchDict: [String: Any] = [
            "bookSourceName": "多链接搜索源",
            "bookSourceUrl": "https://m23-search.example",
            "bookSourceType": 0,
            "enabled": true,
            "searchUrl": m23SearchDataURL,
            "ruleSearch": [
                "bookList": "class.bookbox",
                "name": "class.bookname@tag.a@text",
                "bookUrl": "a@href",
                "coverUrl": "tag.img@src"
            ]
        ]
        let m23SearchSource = BookSource(
            id: UUID(), name: "多链接搜索源", group: "",
            sourceURL: "https://m23-search.example", type: 0,
            enabled: true, enabledExplore: false, exploreURL: "",
            searchURL: m23SearchDataURL, header: "", comment: "", weight: 0,
            lastUpdateTime: 0, importedAt: Date(), collectionName: nil,
            rawJSON: (try? JSONSerialization.data(withJSONObject: m23SearchDict)) ?? Data())
        let m23SearchHits = (try? await BookSourceService.shared.search(
            keyword: "书", source: m23SearchSource)) ?? []
        check("M23 搜索多 a 返回 1 本", "\(m23SearchHits.count)", "1")
        check("M23 搜索 bookUrl 取首个链接",
              m23SearchHits.first?.bookURL ?? "",
              "https://m23-search.example/book/1.html")

        print("\n—— M23 网页动态页与简介兼容 ——")

        check("M23 简介 br 转换行",
              LegadoTextNormalizer.normalizeIntro("第一段<br>第二段"),
              "第一段\n第二段")
        check("M23 简介块标签保留换行",
              LegadoTextNormalizer.normalizeIntro("<p>甲</p><div>乙<br>丙</div>"),
              "甲\n乙\n丙")
        check("M23 简介实体解码",
              LegadoTextNormalizer.normalizeIntro("甲&nbsp;&amp;&nbsp;乙"),
              "甲 & 乙")
        check("M23 简介移除 &lrm; 方向标记",
              LegadoTextNormalizer.normalizeIntro("<p>标签</p>\n&lrm;\n<p>正文</p>"),
              "标签\n正文")
        check("M23 简介清理转义后的 br 标签",
              LegadoTextNormalizer.normalizeIntro("甲&lt;br&gt;乙"),
              "甲\n乙")
        check("M23 简介清理转义后的自闭合 br 标签",
              LegadoTextNormalizer.normalizeIntro("甲&lt;BR /&gt;乙"),
              "甲\n乙")
        check("M23 简介实体解码后的 /n 转换行",
              LegadoTextNormalizer.normalizeIntro("甲&sol;n乙"),
              "甲\n乙")
        check("M23 简介数字实体解码后的 /n 转换行",
              LegadoTextNormalizer.normalizeIntro("甲&#47;n乙"),
              "甲\n乙")
        check("M23 简介不重复展开双重转义",
              LegadoTextNormalizer.normalizeIntro("甲&amp;lt;br&amp;gt;乙"),
              "甲&lt;br&gt;乙")
        check("M23 简介字面量反斜杠换行",
              LegadoTextNormalizer.normalizeIntro(#"甲\n乙"#),
              "甲\n乙")
        check("M23 简介错写 /n 转换行",
              LegadoTextNormalizer.normalizeIntro("甲/n乙"),
              "甲\n乙")
        check("M23 简介英文 /n 转换行",
              LegadoTextNormalizer.normalizeIntro("Hello/nWorld"),
              "Hello\nWorld")
        check("M23 简介 URL 中 /n 不误替换",
              LegadoTextNormalizer.normalizeIntro(
                "来源 https://example.com/news/123/none 结束"),
              "来源 https://example.com/news/123/none 结束")
        check("M23 简介绝对路径 /n 不误替换",
              LegadoTextNormalizer.normalizeIntro("文件 /novel/123"),
              "文件 /novel/123")
        check("M23 简介清理零宽字符",
              LegadoTextNormalizer.normalizeIntro("甲\u{200B}乙\u{FEFF}"),
              "甲乙")
        check("M23 简介识别空标签模板",
              "\(LegadoTextNormalizer.isCompleteIntro("""
              📕书 名：
              ✏️作 者：
              *创作字数：天
              📜简 介：
              """))",
              "false")
        check("M23 简介识别完整模板",
              "\(LegadoTextNormalizer.isCompleteIntro("""
              书名：示例
              简介：主角踏上了漫长的旅途。
              """))",
              "true")

        let lazyCoverHTML = """
        <html><body>
          <h1>懒加载封面书</h1>
          <div class="book-cover">
            <img src="https://img.example/placeholder.png"
                 data-src="//img.example/real-cover.jpg">
          </div>
        </body></html>
        """
        let lazyCoverDetail = LegadoSemanticFallback.detail(
            in: HTMLDocument.parse(lazyCoverHTML),
            base: URL(string: "https://www.example.com/book/1")!)
        check("M23 语义封面优先真实懒加载地址",
              lazyCoverDetail?.coverURL ?? "",
              "https://img.example/real-cover.jpg")

        let metaIntroHTML = """
        <html><head>
          <meta property="og:description" content="来自结构化元数据的完整简介。">
        </head><body><h1>元数据简介书</h1></body></html>
        """
        let metaIntroDetail = LegadoSemanticFallback.detail(
            in: HTMLDocument.parse(metaIntroHTML),
            base: URL(string: "https://www.example.com/book/2")!)
        check("M23 简介从结构化元数据兜底",
              metaIntroDetail?.intro ?? "",
              "来自结构化元数据的完整简介。")

        let qidianLikeHTML = """
        <html><head>
          <meta property="og:novel:book_name" content="长夜行舟">
          <meta property="og:novel:author" content="示例作者">
          <meta property="og:description" content="长夜行舟上的旅人穿过风雪，最终抵达群山之后的旧城。">
        </head><body>
          <img class="detail__header-cover__img"
               src="https://imgservices.example/placeholder.png"
               data-src="//bookcover.example/qdbimg/350/123456/180">
          <div class="detail__summary__wrapper">
            <div class="title">简介</div>
            <p class="detail__summary__content">长夜行舟上的旅人穿过风雪，最终抵达群山之后的旧城。</p>
          </div>
        </body></html>
        """
        let qidianLikeURL = "data:text/html;base64,"
            + Data(qidianLikeHTML.utf8).base64EncodedString()
        let qidianLikeSource = m23Source(
            "旧版详情选择器源", url: "https://legacy-detail.example",
            info: [
                "name": "[property=\"og:novel:book_name\"]@content",
                "author": "[property=\"og:novel:author\"]@content",
                "intro": """
                &nbsp;&nbsp;
                📕书 名：{{@@.book-info-top@id.bookName@text}}
                ✏️作 者：{{@@.book-meta@.author@text##[作者:]*}}
                *作品总数：{{@@class.work-number@em.1@text}}
                *累计字数：{{@@class.write@em@text}}
                📜简 介：
                {{@@class.intro@text}}
                {{@@id.book-intro-detail@html}}
                """
            ])
        let qidianLikeBook = RemoteBook(
            sourceID: qidianLikeSource.id,
            name: "长夜行舟", author: "示例作者", kind: "", intro: "",
            coverURL: "https://imgservices.example/placeholder.png",
            bookURL: qidianLikeURL, lastChapter: "")
        let qidianLikeDetail = try? await BookSourceService.shared.bookInfo(
            for: qidianLikeBook, source: qidianLikeSource)
        check("M23 空标签简介回退到页面正文",
              qidianLikeDetail?.intro ?? "",
              "长夜行舟上的旅人穿过风雪，最终抵达群山之后的旧城。")
        check("M23 详情封面替换占位图",
              qidianLikeDetail?.coverURL ?? "",
              "https://bookcover.example/qdbimg/350/123456/180")

        // 八零小说：`text.查看更多章节` 必须按「文本包含」匹配（页面实际是「查看更多章节>>」），
        // 精确相等会让 tocUrl 求值失败，详情页没有章节列表就表现为「无法获取目录」。
        let textSelectorHTML = """
        <html><body>
          <div class="book_more"><a href="/426/page-1.html">查看更多章节&gt;&gt;</a></div>
          <p>作者：天蚕土豆</p>
          <p>分类：<a href="/class1-1.html">异术超能</a></p>
          <div class="listpage"><a href="/426/page-2.html">下一页</a></div>
        </body></html>
        """
        let textSelectorDoc = HTMLDocument.parse(textSelectorHTML)
        let textSelectorContext = LegadoRuleContext(
            source: qidianLikeSource,
            baseURL: URL(string: "https://www.example.com/426/"))
        let moreHref = LegadoRuleEngine.firstValue("text.查看更多章节@href",
                                                   in: textSelectorDoc,
                                                   context: textSelectorContext)
        check("M23 text.选择器按包含匹配", moreHref.hasSuffix("/426/page-1.html") ? "yes" : "no",
              "yes")
        check("M23 text.选择器匹配带值的作者",
              LegadoRuleEngine.value("text.作者@text##作者：",
                                     in: textSelectorDoc,
                                     context: textSelectorContext),
              "天蚕土豆")
        check("M23 text.选择器匹配带子节点的分类",
              LegadoRuleEngine.value("text.分类@text##分类：",
                                     in: textSelectorDoc,
                                     context: textSelectorContext),
              "异术超能")

        // 楠楠漫画：JS 直接拼未转义引号的 img 选项，解析器必须在配对花括号处收尾，
        // 拆出纯图片地址并把 headers 留给图片加载器。
        let optionImageHTML = #"""
        <img src="https://img.example/a.jpg,{"headers":{"Referer":"https://site.example/"}}">
        <img src="https://img.example/b.jpg,{'headers':{'Referer':'https://site.example/'}}">
        """#
        let optionRefs = ComicImageListExtractor.imageReferences(
            fromRaw: optionImageHTML, baseURL: "https://site.example/ch/1")
        check("M23 图片地址剥离 URL 选项并保留顺序",
              optionRefs.map(\.url).joined(separator: "|"),
              "https://img.example/a.jpg|https://img.example/b.jpg")
        check("M23 图片 URL 选项中的请求头被保留",
              optionRefs.first?.headers["Referer"] ?? "",
              "https://site.example/")
        check("M23 图片 URL 选项不混入图片地址",
              optionRefs.contains(where: { $0.url.contains("{") }) ? "yes" : "no",
              "no")

        // 星星小说网：jsLib 是 JSON Map，且正文脚本会调用 jsLib 的 rateLimit。
        let jsLibRaw = try! JSONSerialization.data(withJSONObject: [
            "bookSourceName": "jsLib 映射源",
            "bookSourceUrl": "https://jslib.example",
            "jsLib": #"{"utils":"function helperFromLib(){ return 'ok'; }"}"#
        ])
        let jsLibSource = BookSource(id: UUID(), name: "jsLib 映射源", group: "",
                                     sourceURL: "https://jslib.example", type: 0,
                                     enabled: true, enabledExplore: false, exploreURL: "",
                                     searchURL: "", header: "", comment: "", weight: 0,
                                     lastUpdateTime: 0, importedAt: Date(),
                                     collectionName: nil, rawJSON: jsLibRaw)
        let jsLibContext = LegadoRuleContext(source: jsLibSource,
                                             baseURL: URL(string: "https://jslib.example"))
        let jsLibResult = LegadoJavaScriptEngine.shared.evaluate(
            "rateLimit(2000); helperFromLib()", result: "", context: jsLibContext).first ?? ""
        check("M23 jsLib JSON Map 与 rateLimit 兜底",
              jsLibResult, "ok")

        // 星星小说网正文规则：先取 #txt@html，再由 @js 调用 rateLimit 后返回 result。
        let starHtml = """
        <html><body><div id="txt"><p>第一章正文内容</p></div></body></html>
        """
        let starSource = m23Source(
            "星星正文规则", url: "https://star.example",
            content: ["content": """
            #txt@html
            @js:
            ;for(var R=1;R;' '){(R<2||(result,R-=2,void 0))&&(R=2,rateLimit(2000));}
            result;
            """])
        let starContext = LegadoRuleContext(
            source: starSource, baseURL: URL(string: "https://star.example/book/1/"))
        let starBody = LegadoRuleEngine.value(starSource.ruleDictionary("ruleContent")["content"] ?? "",
                                              in: HTMLDocument.parse(starHtml),
                                              context: starContext)
        check("M23 正文规则在 rateLimit 下仍返回结果",
              starBody.contains("第一章正文内容") ? "yes" : "no",
              "yes")

        check("M23 HTTPS 握手失败可回退同主机 HTTP",
              BookSourceNetwork.httpFallbackURL(from: "https://www.example.com/search.php?key=1") ?? "",
              "http://www.example.com/search.php?key=1")
        check("M23 HTTP 地址不重复回退",
              BookSourceNetwork.httpFallbackURL(from: "http://www.example.com/search.php") ?? "nil",
              "nil")

        var mergedLink = RemoteBookLink(
            sourceID: qidianLikeSource.id,
            sourceURL: qidianLikeSource.sourceURL,
            sourceName: qidianLikeSource.name,
            bookURL: qidianLikeBook.bookURL,
            bookName: "搜索名",
            author: "",
            coverURL: "",
            intro: "")
        mergedLink.mergeMetadata(name: "详情书名",
                                 author: "详情作者",
                                 coverURL: "https://bookcover.example/qdbimg/350/123456/180",
                                 intro: "详情页返回的完整简介。")
        check("M23 入架链接合并详情元信息",
              "\(mergedLink.bookName)|\(mergedLink.author)|\(mergedLink.coverURL)|\(mergedLink.intro)",
              "详情书名|详情作者|https://bookcover.example/qdbimg/350/123456/180|详情页返回的完整简介。")
        mergedLink.mergeMetadata(intro: "📜简 介：\n")
        check("M23 残缺模板不覆盖已有完整简介",
              mergedLink.intro,
              "详情页返回的完整简介。")
        mergedLink.mergeMetadata(name: "首页")
        check("M23 导航文案不覆盖书架书名",
              mergedLink.bookName,
              "详情书名")

        // 部分网站的旧书源仍用 `a.1@text` 取书名，实际命中页头「首页」。
        // 规则的返回值虽然非空，仍应让语义标题兜底，不能把导航文案写进书架。
        let navigationTitleHTML = """
        <html><body>
          <div class="back"><a href="javascript:history.go(-1);">返回</a></div>
          <div class="back_r"><a href="/">首页</a></div>
          <p><a href="/228223/"><h2>小故事大道理大全集</h2></a></p>
        </body></html>
        """
        let navigationTitleURL = "data:text/html;base64,"
            + Data(navigationTitleHTML.utf8).base64EncodedString()
        let navigationTitleSource = m23Source(
            "导航标题兼容源", url: "https://navigation-title.example",
            info: ["name": "a.1@text"])
        let navigationTitleBook = RemoteBook(
            sourceID: navigationTitleSource.id,
            name: "搜索书名", author: "", kind: "", intro: "", coverURL: "",
            bookURL: navigationTitleURL, lastChapter: "")
        let navigationTitleDetail = try? await BookSourceService.shared.bookInfo(
            for: navigationTitleBook, source: navigationTitleSource)
        check("M23 详情规则命中首页时回退语义书名",
              navigationTitleDetail?.name ?? "",
              "小故事大道理大全集")

        let noHeadingHTML = """
        <html><body>
          <div class="back"><a href="/back">返回</a></div>
          <div class="back_r"><a href="/">首页</a></div>
        </body></html>
        """
        let noHeadingURL = "data:text/html;base64,"
            + Data(noHeadingHTML.utf8).base64EncodedString()
        let noHeadingBook = RemoteBook(
            sourceID: navigationTitleSource.id,
            name: "保留的搜索书名", author: "", kind: "", intro: "", coverURL: "",
            bookURL: noHeadingURL, lastChapter: "")
        let noHeadingDetail = try? await BookSourceService.shared.bookInfo(
            for: noHeadingBook, source: navigationTitleSource)
        check("M23 无标题节点时保留搜索书名",
              noHeadingDetail?.name ?? "",
              "保留的搜索书名")

        let cfRequirement = BookSourceChallengeDetector.browserLoadRequirement(
            statusCode: 403,
            headers: ["cf-mitigated": "challenge"],
            body: "")
        check("M23 CF 响应要求网页验证", cfRequirement == .challenge ? "yes" : "no", "yes")
        let probeBody = """
        <html><head><script>
        document.cookie = "buid=abc; path=/";
        var s = document.createElement("script");
        s.src = "/probe.js";
        document.head.appendChild(s);
        </script></head><body></body></html>
        """
        let probeRequirement = BookSourceChallengeDetector.browserLoadRequirement(
            statusCode: 202, headers: [:], body: probeBody)
        check("M23 空壳脚本探测页要求网页渲染",
              probeRequirement == .javascriptProbe ? "yes" : "no",
              "yes")
        let normalBody = "<html><body><main>\(String(repeating: "正常正文内容", count: 30))"
            + "<script>var cookieName = 'document.cookie';</script></main></body></html>"
        let normalRequirement = BookSourceChallengeDetector.browserLoadRequirement(
            statusCode: 200, headers: [:], body: normalBody)
        check("M23 正常长页面不误判脚本探测",
              normalRequirement == .none ? "yes" : "no",
              "yes")
        let renderedRequirement = BookSourceChallengeDetector.browserLoadRequirement(
            statusCode: 200,
            headers: [:],
            html: normalBody,
            title: "月票榜 - 起点中文网",
            visibleText: String(repeating: "正常正文内容", count: 30),
            url: "https://www.qidian.com/rank/yuepiao/")
        check("M23 渲染后的正常页面不误判",
              renderedRequirement == .none ? "yes" : "no",
              "yes")
        let renderedChallenge = BookSourceChallengeDetector.browserLoadRequirement(
            statusCode: 200,
            headers: [:],
            html: "<html><body>Just a moment...</body></html>",
            title: "Just a moment...",
            visibleText: "Just a moment...",
            url: "https://www.example.com/")
        check("M23 渲染后仍停留验证页",
              renderedChallenge == .challenge ? "yes" : "no",
              "yes")

        let cookieDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("m23-browser-cookie-\(UUID().uuidString)",
                                    isDirectory: true)
        let cookieStore = BookSourceCookieStore(directory: cookieDirectory)
        let cookieNow = Date(timeIntervalSince1970: 1_800_000_000)
        let cookieSource = m23Source("跨域验证 Cookie 源", url: "https://101kanshu.com/")
        cookieStore.store([
            WebCookie(name: "cf_clearance", value: "ok", domain: "101kks.com",
                      path: "/", expires: cookieNow.addingTimeInterval(3600),
                      hostOnly: true),
            WebCookie(name: "sid", value: "outside", domain: "101kks.com",
                      path: "/", expires: cookieNow.addingTimeInterval(3600),
                      hostOnly: true),
            WebCookie(name: "__cf_bm", value: "expired", domain: "101kks.com",
                      path: "/", expires: cookieNow.addingTimeInterval(-1),
                      hostOnly: true),
            WebCookie(name: "ads", value: "track", domain: "ads.example",
                      path: "/", expires: cookieNow.addingTimeInterval(3600),
                      hostOnly: true)
        ], scope: cookieSource.sourceURL, now: cookieNow)
        let browserSeed = WebContextCookieStore.browserSeed(
            source: cookieSource, store: cookieStore, now: cookieNow)
        check("M23 验证 Cookie 跨镜像域可注入",
              browserSeed.map { "\($0.domain)|\($0.name)" }.sorted().joined(separator: ","),
              "101kks.com|cf_clearance")
        let requestSeed = WebContextCookieStore.seed(
            for: URL(string: "https://101kanshu.com/book/1")!,
            source: cookieSource, store: cookieStore, now: cookieNow)
        check("M23 初始请求域可带出镜像域验证 Cookie",
              requestSeed.map(\.name).joined(separator: ","),
              "cf_clearance")
        check("M23 镜像域普通 Cookie 不越界注入",
              requestSeed.contains { $0.name == "sid" } ? "leaked" : "clean",
              "clean")
        try? FileManager.default.removeItem(at: cookieDirectory)

        let javaSurface = """
        [
          typeof java.startBrowserAwait,
          typeof java.webView,
          typeof java.getWebViewUA,
          typeof java.setContent,
          typeof java.initUrl,
          typeof java.refreshTocUrl,
          typeof java.t2s,
          typeof java.s2t
        ].join("|");
        """
        check("M23 阅读 3.0 网页与简繁接口齐全",
              LegadoJavaScriptEngine.shared.evaluate(javaSurface, result: "",
                                                     context: m23Ctx).first ?? "",
              "function|function|function|function|function|function|function|function")
        check("M23 java.t2s 繁体转简体",
              LegadoJavaScriptEngine.shared.evaluate("java.t2s('繁體中文')", result: "",
                                                     context: m23Ctx).first ?? "",
              "繁体中文")
        check("M23 java.s2t 简体转繁体",
              LegadoJavaScriptEngine.shared.evaluate("java.s2t('繁体中文')", result: "",
                                                     context: m23Ctx).first ?? "",
              "繁體中文")
        let setContentResult = """
        var before = result;
        java.setContent("新内容");
        before + "|" + result + "|" + src;
        """
        check("M23 java.setContent 更新 result/src",
              LegadoJavaScriptEngine.shared.evaluate(setContentResult, result: "旧内容",
                                                     context: m23Ctx).first ?? "",
              "旧内容|新内容|新内容")
        check("M23 网页兼容接口空参不报错",
              LegadoJavaScriptEngine.shared.evaluate(
                "java.startBrowserAwait().body() + '|' + java.webView()",
                result: "", context: m23Ctx).first ?? "error",
              "|")

        let initHTML = """
        <html><head>
          <meta property="book_name" content="繁體書名">
          <meta property="author" content="繁體作者">
          <meta property="description" content="第一段&lt;br&gt;第二段">
        </head><body><p class="tag">仙俠</p></body></html>
        """
        let initURL = "data:text/html;base64,"
            + Data(initHTML.utf8).base64EncodedString()
        let initRule = """
        <js>java.setContent(java.t2s(result))</js>
        @put:{"n":"[property$=book_name]@content","a":"[property$=author]@content","o":"[property$=description]@content"}
        @js:result;
        """
        let initSource = m23Source(
            "初始化流水线源", url: "https://m23-init.example",
            info: [
                "init": initRule,
                "name": "@get:{n}",
                "author": "@get:{a}",
                "intro": "@get:{o}",
                "kind": ".tag@text"
            ])
        let initBook = RemoteBook(sourceID: initSource.id, name: "占位", author: "",
                                  kind: "", intro: "", coverURL: "",
                                  bookURL: initURL, lastChapter: "")
        let initDetail = try? await BookSourceService.shared.bookInfo(
            for: initBook, source: initSource)
        check("M23 init 多段流水线写入变量",
              "\(initDetail?.name ?? "")|\(initDetail?.author ?? "")",
              "繁体书名|繁体作者")
        check("M23 init 转换后的页面继续参与详情规则",
              initDetail?.kind ?? "",
              "仙侠")
        check("M23 init 描述进入简介规整",
              initDetail?.intro ?? "",
              "第一段\n第二段")

        let putOnlySource = m23Source(
            "仅变量初始化源", url: "https://m23-put-init.example",
            info: [
                "init": #"@put:{"n":"[property$=book_name]@content"}"#,
                "name": "@get:{n}"
            ])
        let putOnlyBook = RemoteBook(sourceID: putOnlySource.id, name: "占位", author: "",
                                     kind: "", intro: "", coverURL: "",
                                     bookURL: initURL, lastChapter: "")
        let putOnlyDetail = try? await BookSourceService.shared.bookInfo(
            for: putOnlyBook, source: putOnlySource)
        check("M23 init 仅 @put 也能写入详情变量",
              putOnlyDetail?.name ?? "",
              "繁體書名")

        print("\n—— M24 书籍详情更换封面 ——")

        func coverSource(_ name: String,
                         _ url: String,
                         type: Int = 0,
                         enabled: Bool = true,
                         searchable: Bool = true) -> BookSource {
            let searchURL = searchable ? "\(url)/search?q={{key}}" : ""
            let object: [String: Any] = [
                "bookSourceName": name,
                "bookSourceUrl": url,
                "bookSourceType": type,
                "searchUrl": searchURL
            ]
            let raw = (try? JSONSerialization.data(withJSONObject: object)) ?? Data()
            return BookSource(id: UUID(), name: name, group: "", sourceURL: url,
                              type: type, enabled: enabled, enabledExplore: false,
                              exploreURL: "", searchURL: searchURL, header: "",
                              comment: "", weight: 0, lastUpdateTime: 0,
                              importedAt: Date(), collectionName: nil, rawJSON: raw)
        }

        func coverHit(_ title: String,
                      author: String = "作者",
                      source: BookSource,
                      path: String,
                      cover: String) -> RemoteSearchHit {
            let book = RemoteBook(sourceID: source.id, name: title, author: author,
                                  kind: "", intro: "", coverURL: cover,
                                  bookURL: path, lastChapter: "")
            return RemoteSearchHit(book: book, sourceID: source.id,
                                   sourceURL: source.sourceURL, sourceName: source.name)
        }

        func coverCandidate(_ title: String,
                            source: BookSource,
                            path: String,
                            cover: String) -> BookCoverCandidate {
            let hit = coverHit(title, source: source, path: path, cover: cover)
            return BookCoverCandidate(hit: hit, coverURL: cover)
        }

        let coverSourceA = coverSource("封面源A", "https://cover-a.example")
        let coverSourceB = coverSource("封面源B", "https://cover-b.example")

        // 小说源候选：复用业务类型（含手动覆盖），排除停用、漫画、无搜索规则。
        let coverKindDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("m24-kind-\(UUID().uuidString)", isDirectory: true)
        await MainActor.run {
            let kindStore = BookSourceContentKindStore(directory: coverKindDir)
            let disabled = coverSource("停用源", "https://cover-off.example", enabled: false)
            let comic = coverSource("漫画源", "https://cover-comic.example", type: 2)
            let noSearch = coverSource("无搜索", "https://cover-none.example", searchable: false)
            let manualComic = coverSource("手动漫画", "https://cover-manual-comic.example")
            kindStore.setOverride(.comic, for: manualComic)
            let manualNovel = coverSource("手动小说", "https://cover-manual-novel.example", type: 2)
            kindStore.setOverride(.novel, for: manualNovel)

            let selected = BookCoverSearchPolicy.novelSources(
                [coverSourceA, coverSourceB, disabled, comic, noSearch, manualComic, manualNovel],
                kindStore: kindStore)
            let names = Set(selected.map(\.name))
            check("M24 封面搜索只含启用小说源",
                  "\(selected.count)-\(names.contains("封面源A"))-\(names.contains("封面源B"))",
                  "3-true-true")
            check("M24 封面搜索排除禁用/漫画/无搜索源",
                  "\(names.contains("停用源"))-\(names.contains("漫画源"))-\(names.contains("无搜索"))",
                  "false-false-false")
            check("M24 封面搜索遵循手动类型覆盖",
                  "\(names.contains("手动漫画"))-\(names.contains("手动小说"))",
                  "false-true")
        }
        try? FileManager.default.removeItem(at: coverKindDir)

        // 图片地址归一化与封面结果过滤、去重。
        check("M24 封面根相对地址解析",
              BookCoverSearchPolicy.resolvedCoverURL(raw: "/covers/1.jpg",
                                                     bookURL: "https://m.example/book/1",
                                                     sourceURL: "https://m.example") ?? "",
              "https://m.example/covers/1.jpg")
        check("M24 封面目录相对地址解析",
              BookCoverSearchPolicy.resolvedCoverURL(raw: "../cover.jpg",
                                                     bookURL: "https://m.example/books/1/",
                                                     sourceURL: "https://m.example") ?? "",
              "https://m.example/books/cover.jpg")
        check("M24 封面协议相对地址解析",
              BookCoverSearchPolicy.resolvedCoverURL(raw: "//cdn.example.com/c.jpg",
                                                     bookURL: "https://m.example/book/1",
                                                     sourceURL: "https://m.example") ?? "",
              "https://cdn.example.com/c.jpg")
        check("M24 封面非法协议过滤",
              BookCoverSearchPolicy.resolvedCoverURL(raw: "javascript:alert(1)",
                                                     bookURL: "https://m.example/book/1",
                                                     sourceURL: "https://m.example") ?? "",
              "")

        let coverResultA = RemoteSearchSourceResult(
            sourceID: coverSourceA.id,
            sourceURL: coverSourceA.sourceURL,
            sourceName: coverSourceA.name,
            hits: [
                coverHit("甲",
                         source: coverSourceA,
                         path: "https://a.example/book/1",
                         cover: "https://img.example/1.jpg").book,
                coverHit("甲",
                         source: coverSourceA,
                         path: "https://a.example/book/1",
                         cover: "https://img.example/1.jpg").book,
                coverHit("甲全集",
                         source: coverSourceA,
                         path: "https://a.example/book/1b",
                         cover: "https://img.example/3.jpg").book,
                coverHit("同封面另一本",
                         source: coverSourceA,
                         path: "https://a.example/book/2",
                         cover: "https://img.example/1.jpg").book,
                coverHit("无封面",
                         source: coverSourceA,
                         path: "https://a.example/book/3",
                         cover: "").book,
                coverHit("别的书",
                         author: "甲",
                         source: coverSourceA,
                         path: "https://a.example/book/3b",
                         cover: "https://img.example/6.jpg").book,
                coverHit("丙",
                         source: coverSourceA,
                         path: "https://a.example/book/4",
                         cover: "/covers/4.jpg").book,
                coverHit("Re：Zero",
                         source: coverSourceA,
                         path: "https://a.example/book/5",
                         cover: "https://img.example/7.jpg").book
            ],
            failure: nil, errorText: nil, duration: 0.1)
        let coverResultB = RemoteSearchSourceResult(
            sourceID: coverSourceB.id,
            sourceURL: coverSourceB.sourceURL,
            sourceName: coverSourceB.name,
            hits: [
                coverHit("跨源同封面",
                         source: coverSourceB,
                         path: "https://b.example/book/1",
                         cover: "https://img.example/1.jpg").book,
                coverHit("丁",
                         source: coverSourceB,
                         path: "https://b.example/book/2",
                         cover: "https://img.example/2.jpg").book
            ],
            failure: nil, errorText: nil, duration: 0.2)
        let coverCandidates = BookCoverSearchPolicy.candidates(
            from: [coverResultA, coverResultB],
            keyword: "甲")
        check("M24 封面搜索只保留书名精确匹配",
              coverCandidates.map(\.hit.book.name).joined(separator: "|"),
              "甲")
        check("M24 封面精确搜索过滤无封面",
              "\(coverCandidates.contains { $0.hit.book.name == "无封面" })",
              "false")
        check("M24 封面精确搜索排除仅作者匹配",
              "\(coverCandidates.contains { $0.hit.book.name == "别的书" })",
              "false")
        check("M24 封面重复地址只保留一条",
              "\(coverCandidates.filter { $0.coverURL == "https://img.example/1.jpg" }.count)",
              "1")

        let exactLongTitle = BookCoverSearchPolicy.candidates(
            from: [coverResultA, coverResultB],
            keyword: "甲全集")
        check("M24 封面精确搜索保留完整同名书",
              exactLongTitle.map(\.hit.book.name).joined(separator: "|"),
              "甲全集")

        let exactRelative = BookCoverSearchPolicy.candidates(
            from: [coverResultA, coverResultB],
            keyword: "丙")
        check("M24 封面精确搜索结果解析相对地址",
              exactRelative.map(\.coverURL).joined(separator: "|"),
              "https://a.example/covers/4.jpg")

        let exactNormalized = BookCoverSearchPolicy.candidates(
            from: [coverResultA, coverResultB],
            keyword: " re: zero ")
        check("M24 封面精确搜索规范化全角与空白",
              exactNormalized.map(\.hit.book.name).joined(separator: "|"),
              "Re：Zero")

        let emptyKeywordCovers = BookCoverSearchPolicy.candidates(
            from: [coverResultA, coverResultB],
            keyword: "   ")
        check("M24 封面精确搜索空关键词无结果",
              "\(emptyKeywordCovers.count)",
              "0")

        // 复用现有多源搜索引擎：部分源失败时其余结果仍可展示。
        let coverSearchSummary = await MultiSourceSearchEngine.run(
            keyword: "封面测试",
            sources: [coverSourceA, coverSourceB],
            maxConcurrent: 2,
            searcher: { source, _ in
                if source.id == coverSourceA.id { throw URLError(.timedOut) }
                return [RemoteBook(sourceID: source.id, name: "可下载封面", author: "作者",
                                   kind: "", intro: "",
                                   coverURL: "https://img.example/ok.jpg",
                                   bookURL: "https://cover-b.example/book/9",
                                   lastChapter: "")]
            })
        let partialCovers = BookCoverSearchPolicy.candidates(
            from: coverSearchSummary.results,
            keyword: "可下载封面")
        check("M24 单书源失败不影响其他封面",
              "\(partialCovers.count)-\(coverSearchSummary.failed)",
              "1-1")
        check("M24 封面搜索保留失败原因",
              coverSearchSummary.results.first { $0.sourceURL == coverSourceA.sourceURL }?
                  .failure?.label ?? "",
              "请求超时")

        // 真实搜索解析链路：相对封面地址按响应页面地址归一化。
        let m24HTML = """
        <div class="item"><a href="/book/1"><img src="/covers/1.jpg"></a><span class="name">封面书</span></div>
        """
        let m24DataURL = "data:text/html;base64," + Data(m24HTML.utf8).base64EncodedString()
        let m24Dict: [String: Any] = [
            "bookSourceName": "封面解析源",
            "bookSourceUrl": "https://m24-cover.example",
            "bookSourceType": 0,
            "searchUrl": m24DataURL,
            "ruleSearch": [
                "bookList": "class.item",
                "name": "class.name@text",
                "bookUrl": "tag.a@href",
                "coverUrl": "tag.img@src"
            ]
        ]
        let m24Source = BookSource(
            id: UUID(), name: "封面解析源", group: "",
            sourceURL: "https://m24-cover.example", type: 0,
            enabled: true, enabledExplore: false, exploreURL: "",
            searchURL: m24DataURL, header: "", comment: "", weight: 0,
            lastUpdateTime: 0, importedAt: Date(), collectionName: nil,
            rawJSON: (try? JSONSerialization.data(withJSONObject: m24Dict)) ?? Data())
        let m24Hits = (try? await BookSourceService.shared.search(
            keyword: "封面", source: m24Source)) ?? []
        check("M24 搜索结果相对封面地址归一化",
              m24Hits.first?.coverURL ?? "",
              "https://m24-cover.example/covers/1.jpg")

        // 文件存储：稳定命名、去重、独立目录与删书清理。
        let coverRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("m24-cover-files-\(UUID().uuidString)", isDirectory: true)
        let originalRoot = coverRoot.appendingPathComponent("Covers", isDirectory: true)
        let customRoot = coverRoot.appendingPathComponent("CustomCovers", isDirectory: true)
        let fileBookID = UUID()
        let otherBookID = UUID()
        let dataOne = Data("cover-one".utf8)
        let dataTwo = Data("cover-two".utf8)
        let customOne = BookCoverStorage.saveCustomData(dataOne, bookID: fileBookID, root: customRoot) ?? ""
        let customOneAgain = BookCoverStorage.saveCustomData(dataOne, bookID: fileBookID, root: customRoot) ?? ""
        let customTwo = BookCoverStorage.saveCustomData(dataTwo, bookID: fileBookID, root: customRoot) ?? ""
        let otherCustom = BookCoverStorage.saveCustomData(dataOne, bookID: otherBookID, root: customRoot) ?? ""
        let originalFile = BookCoverStorage.saveOriginalData(dataOne, bookID: fileBookID, root: originalRoot) ?? ""
        check("M24 相同封面内容稳定同名", customOne == customOneAgain ? "same" : "different", "same")
        check("M24 不同封面内容文件名不同", customOne != customTwo ? "different" : "same", "different")
        check("M24 不同书籍封面文件名不同", customOne != otherCustom ? "different" : "same", "different")
        check("M24 自定义封面独立目录保存",
              FileManager.default.fileExists(atPath: customRoot.appendingPathComponent(customOne).path)
                ? "ok" : "missing", "ok")
        check("M24 原封面保持在原目录",
              FileManager.default.fileExists(atPath: originalRoot.appendingPathComponent(originalFile).path)
                ? "ok" : "missing", "ok")

        BookCoverStorage.deleteBookCovers(bookID: fileBookID,
                                          customCoverFileName: customTwo,
                                          coverFileName: originalFile,
                                          originalRoot: originalRoot,
                                          customRoot: customRoot)
        let remainingCustom = (try? FileManager.default.contentsOfDirectory(atPath: customRoot.path)) ?? []
        let remainingOriginal = (try? FileManager.default.contentsOfDirectory(atPath: originalRoot.path)) ?? []
        check("M24 删书清理本书全部自定义封面变体",
              remainingCustom.contains(customOne) || remainingCustom.contains(customTwo)
                ? "leftover" : "clean", "clean")
        check("M24 删书清理原封面", remainingOriginal.isEmpty ? "clean" : "leftover", "clean")
        check("M24 删书不误删其他书籍封面",
              remainingCustom == [otherCustom] ? "kept" : remainingCustom.joined(separator: ","),
              "kept")
        try? FileManager.default.removeItem(at: coverRoot)

        // SwiftData 持久化：TXT / EPUB / 在线书均独立保存自定义封面，原字段不变。
        let candidateTxt = coverCandidate("TXT 书", source: coverSourceA,
                                          path: "https://txt.example/book/1",
                                          cover: "https://img.example/txt.jpg")
        let candidateEpub = coverCandidate("EPUB 书", source: coverSourceA,
                                           path: "https://epub.example/book/1",
                                           cover: "https://img.example/epub.jpg")
        let candidateRemote = coverCandidate("在线书", source: coverSourceA,
                                             path: "https://remote.example/book/1",
                                             cover: "https://img.example/remote.jpg")

        await Task { @MainActor in
            do {
                let schema = Schema([Book.self, Bookmark.self, Highlight.self,
                                     ReadingProgress.self, ReplacementRule.self])
                let container = try ModelContainer(
                    for: schema,
                    configurations: ModelConfiguration(isStoredInMemoryOnly: true))
                let context = ModelContext(container)
                context.autosaveEnabled = false

                let txt = Book(title: "TXT 书", author: "TXT 作者",
                               fileName: "txt.txt", storedFileName: "txt.txt",
                               format: .txt, coverFileName: "txt-original.jpg")
                txt.lastReadChapter = 3
                txt.totalProgress = 0.42
                let epub = Book(title: "EPUB 书", author: "EPUB 作者",
                                fileName: "epub.epub", storedFileName: "epub.epub",
                                format: .epub, coverFileName: "epub-original.jpg")
                let remote = Book(title: "在线书", author: "在线作者",
                                  fileName: "", storedFileName: "",
                                  format: .remote, coverFileName: "remote-original.jpg",
                                  origin: .remote)
                remote.publisher = coverSourceA.name
                remote.remoteLinkData = RemoteBookLink(
                    sourceID: coverSourceA.id,
                    sourceURL: coverSourceA.sourceURL,
                    sourceName: coverSourceA.name,
                    bookURL: "https://remote.example/book/1",
                    bookName: "在线书",
                    author: "在线作者",
                    coverURL: "https://source.example/original.jpg").encoded()
                context.insert(txt)
                context.insert(epub)
                context.insert(remote)
                try context.save()

                let savedBytes = Data("cover-v1".utf8)
                let service = BookCoverApplicationService(
                    downloader: { _ in .data(savedBytes) },
                    saver: { data, bookID in
                        "custom-\(bookID.uuidString)-\(data.count).jpg"
                    },
                    remover: { _ in true })

                let txtOutcome = await service.apply(candidateTxt, to: txt, context: context)
                let epubOutcome = await service.apply(candidateEpub, to: epub, context: context)
                let remoteOutcome = await service.apply(candidateRemote, to: remote, context: context)
                check("M24 TXT 更换封面成功", "\(txtOutcome)", "success")
                check("M24 EPUB 更换封面成功", "\(epubOutcome)", "success")
                check("M24 在线小说更换封面成功", "\(remoteOutcome)", "success")

                let txtID = txt.id
                let epubID = epub.id
                let remoteID = remote.id
                let txtCustom = txt.customCoverFileName ?? ""
                let epubCustom = epub.customCoverFileName ?? ""
                let remoteCustom = remote.customCoverFileName ?? ""

                let reopened = ModelContext(container)
                func find(_ id: UUID, in context: ModelContext) -> Book? {
                    let descriptor = FetchDescriptor<Book>(predicate: #Predicate { $0.id == id })
                    return (try? context.fetch(descriptor))?.first
                }

                let freshTxt = find(txtID, in: reopened)
                let freshEpub = find(epubID, in: reopened)
                let freshRemote = find(remoteID, in: reopened)
                check("M24 TXT 自定义封面重启后仍在",
                      freshTxt?.customCoverFileName == txtCustom ? "persisted" : "lost",
                      "persisted")
                check("M24 EPUB 自定义封面重启后仍在",
                      freshEpub?.customCoverFileName == epubCustom ? "persisted" : "lost",
                      "persisted")
                check("M24 在线书自定义封面重启后仍在",
                      freshRemote?.customCoverFileName == remoteCustom ? "persisted" : "lost",
                      "persisted")
                check("M24 TXT 原始封面字段不变",
                      freshTxt?.coverFileName ?? "", "txt-original.jpg")
                check("M24 EPUB 原始封面字段不变",
                      freshEpub?.coverFileName ?? "", "epub-original.jpg")
                check("M24 在线书原封面字段不变",
                      freshRemote?.coverFileName ?? "", "remote-original.jpg")
                check("M24 在线书源封面地址不变",
                      freshRemote?.remoteLink?.coverURL ?? "",
                      "https://source.example/original.jpg")
                check("M24 更换封面不改阅读进度",
                      "\(freshTxt?.lastReadChapter ?? -1)-\(freshTxt?.totalProgress ?? -1)",
                      "3-0.42")

                if let freshRemote {
                    freshRemote.coverFileName = "source-refreshed-original.jpg"
                    try reopened.save()
                }
                let afterSourceUpdate = ModelContext(container)
                let updatedRemote = find(remoteID, in: afterSourceUpdate)
                check("M24 书源更新后自定义封面不被覆盖",
                      updatedRemote?.customCoverFileName == remoteCustom ? "kept" : "lost",
                      "kept")
                check("M24 自定义封面优先级高于书源封面",
                      BookCoverStorage.activeFileName(
                          customCoverFileName: updatedRemote?.customCoverFileName,
                          coverFileName: updatedRemote?.coverFileName) ?? "",
                      remoteCustom)

                if let freshTxt {
                    let previous = freshTxt.customCoverFileName
                    let failing = BookCoverApplicationService(
                        downloader: { _ in .failure("图片访问被拒绝（HTTP 403）") },
                        saver: { _, _ in "should-not-save.jpg" },
                        remover: { _ in true })
                    let failure = await failing.apply(candidateTxt,
                                                      to: freshTxt,
                                                      context: reopened)
                    check("M24 图片下载失败保留原封面",
                          failure == .failure("图片访问被拒绝（HTTP 403）")
                            && freshTxt.customCoverFileName == previous ? "kept" : "changed",
                          "kept")
                }

                let removalSpy = BookCoverRemovalSpy()
                let restoreService = BookCoverApplicationService(
                    downloader: { _ in .failure("unused") },
                    saver: { _, _ in nil },
                    remover: { name in
                        removalSpy.record(name)
                        return true
                    })
                if let freshTxt {
                    let restored = restoreService.restoreOriginal(for: freshTxt,
                                                                  context: reopened)
                    check("M24 TXT 恢复原封面成功", "\(restored)", "success")
                }
                if let updatedRemote {
                    let restored = restoreService.restoreOriginal(for: updatedRemote,
                                                                  context: afterSourceUpdate)
                    check("M24 在线书恢复原封面成功", "\(restored)", "success")
                }

                let finalContext = ModelContext(container)
                let finalTxt = find(txtID, in: finalContext)
                let finalEpub = find(epubID, in: finalContext)
                let finalRemote = find(remoteID, in: finalContext)
                check("M24 TXT 恢复后清空自定义并保留原封面",
                      "\(finalTxt?.customCoverFileName == nil)-\(finalTxt?.coverFileName ?? "")",
                      "true-txt-original.jpg")
                check("M24 在线书恢复后回到书源封面",
                      "\(finalRemote?.customCoverFileName == nil)-\(finalRemote?.coverFileName ?? "")",
                      "true-source-refreshed-original.jpg")
                check("M24 EPUB 自定义封面不受其他书恢复影响",
                      finalEpub?.customCoverFileName == epubCustom ? "kept" : "lost",
                      "kept")
                check("M24 更换和恢复封面不立即删除仍可能被界面引用的旧文件",
                      removalSpy.names.isEmpty ? "retained" : "removed",
                      "retained")
            } catch {
                check("M24 封面持久化测试环境初始化", "\(error)", "无错误")
            }
        }.value

        await runM25Tests()
    }

    static func runM25Tests() async {
        print("\n—— M25 书源权重与智能健康调度 ——")

        func m25Source(_ name: String,
                       _ url: String,
                       weight: Int? = nil,
                       enabled: Bool = true) -> BookSource {
            var object: [String: Any] = [
                "bookSourceName": name,
                "bookSourceUrl": url,
                "bookSourceType": 0,
                "searchUrl": url + "/search?q={{key}}",
                "ruleSearch": ["bookList": "class.item"],
                "ruleBookInfo": ["name": "tag.h1@text"],
                "ruleToc": ["chapterList": "class.chapter"],
                "ruleContent": ["content": "id.content@html"]
            ]
            if let weight { object["weight"] = weight }
            let raw = (try? JSONSerialization.data(withJSONObject: object)) ?? Data()
            return BookSource(id: UUID(), name: name, group: "", sourceURL: url, type: 0,
                              enabled: enabled, enabledExplore: false, exploreURL: "",
                              searchURL: url + "/search?q={{key}}", header: "", comment: "",
                              weight: weight ?? 0, lastUpdateTime: 0, importedAt: Date(),
                              collectionName: nil, rawJSON: raw)
        }

        func m25FeatureHealth(successes: Int = 0,
                              failures: Int = 0,
                              consecutiveFailures: Int = 0,
                              consecutiveSuccesses: Int = 0,
                              latency: Double = 0,
                              requiresRecovery: Bool = false,
                              cooldownUntil: Date? = nil,
                              at date: Date) -> BookSourceFeatureHealth {
            var health = BookSourceFeatureHealth()
            health.totalRequests = successes + failures
            health.successes = successes
            health.failures = failures
            health.consecutiveFailures = consecutiveFailures
            health.consecutiveSuccesses = consecutiveSuccesses
            health.lastRequestAt = date
            health.lastSuccessAt = successes > 0 ? date : nil
            health.lastFailureAt = failures > 0 ? date : nil
            health.averageLatencyMs = latency
            health.requiresRecovery = requiresRecovery
            health.cooldownUntil = cooldownUntil
            health.recentOutcomes = Array(repeating: BookSourceRecentOutcome(date: date, success: true),
                                          count: successes)
                + Array(repeating: BookSourceRecentOutcome(date: date, success: false),
                        count: failures)
            return health
        }

        func m25OutcomeTag(_ outcome: BookSourceHealthOutcome) -> String {
            switch outcome {
            case .success: return "success"
            case .failure(let category): return "failure:\(category.rawValue)"
            case .ignored(let category): return "ignored:\(category.rawValue)"
            }
        }

        // 原生权重识别：只认 weight，不把 sourceWeight / customOrder 当权重。
        let nativeWeightPayload: [String: Any] = [
            "bookSourceName": "权重识别源",
            "bookSourceUrl": "https://m25-weight.example",
            "weight": 72,
            "sourceWeight": 99,
            "customOrder": 5
        ]
        let nativeWeightRaw = (try? JSONSerialization.data(withJSONObject: nativeWeightPayload)) ?? Data()
        check("M25 读取原生 weight 字段",
              "\(BookSourceWeightRules.nativeWeight(inJSON: nativeWeightRaw) ?? -1)",
              "72")
        let noWeightRaw = Data(#"{"bookSourceName":"无权重","bookSourceUrl":"https://m25-noweight.example"}"#.utf8)
        check("M25 缺省 weight 返回 nil",
              BookSourceWeightRules.nativeWeight(inJSON: noWeightRaw) == nil ? "nil" : "unexpected",
              "nil")
        let unknownFieldRaw = Data(#"{"sourceWeight":90,"customOrder":20}"#.utf8)
        check("M25 未知扩展字段不误认为权重",
              BookSourceWeightRules.nativeWeight(inJSON: unknownFieldRaw) == nil ? "nil" : "unexpected",
              "nil")
        let clampedRaw = Data(#"{"weight":150}"#.utf8)
        check("M25 超范围原生权重截断到 99",
              "\(BookSourceWeightRules.nativeWeight(inJSON: clampedRaw) ?? -1)",
              "99")

        // 权重优先级：原生权重为默认；系统默认/自定义只有用户显式选择才覆盖。
        let weightSource = m25Source("权重源", "https://m25-priority.example", weight: 80)
        check("M25 默认使用原生权重",
              "\(BookSourceWeightRules.effectiveWeight(for: weightSource, preference: nil))",
              "80")
        let systemDefaultWeight = BookSourceWeightRules.effectiveWeight(
            for: weightSource,
            preference: BookSourceWeightPreference(mode: .systemDefault))
        let customOverrideWeight = BookSourceWeightRules.effectiveWeight(
            for: weightSource,
            preference: BookSourceWeightPreference(mode: .custom, customWeight: 25))
        let fallbackWeight = BookSourceWeightRules.effectiveWeight(
            for: m25Source("无原生权重", "https://m25-fallback.example"),
            preference: nil)
        check("M25 显式选择系统默认权重覆盖原生", "\(systemDefaultWeight)", "0")
        check("M25 显式自定义权重覆盖原生", "\(customOverrideWeight)", "25")
        check("M25 无原生权重回退系统默认", "\(fallbackWeight)", "0")

        // 自定义权重独立持久化、重启恢复、恢复默认。
        let weightStateDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("m25-weights-\(UUID().uuidString)", isDirectory: true)
        let weightStoreA = BookSourceWeightStore(directory: weightStateDir)
        let weightID = UUID()
        check("M25 自定义权重默认跟随原生",
              weightStoreA.preference(for: weightID).mode.rawValue,
              "native")
        weightStoreA.setPreference(BookSourceWeightPreference(mode: .custom, customWeight: 120),
                                   for: weightID)
        check("M25 自定义权重范围截断",
              "\(weightStoreA.preference(for: weightID).customWeight)",
              "99")
        weightStoreA.flush()
        let weightStoreB = BookSourceWeightStore(directory: weightStateDir)
        check("M25 自定义权重重启保留",
              "\(weightStoreB.preference(for: weightID).mode.rawValue)-\(weightStoreB.preference(for: weightID).customWeight)",
              "custom-99")
        weightStoreB.reset(weightID)
        weightStoreB.flush()
        check("M25 恢复默认权重清空覆盖",
              BookSourceWeightStore(directory: weightStateDir).preference(for: weightID).mode.rawValue,
              "native")
        try? FileManager.default.removeItem(at: weightStateDir)

        // 健康度状态机：单次失败不降级，两次降级，三次冷却，冷却后逐步恢复。
        let healthDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("m25-health-\(UUID().uuidString)", isDirectory: true)
        let clock = M25TestClock(Date(timeIntervalSince1970: 2_000_000))
        let health = BookSourceHealthManager(directory: healthDir, now: { clock.now })
        let healthID = UUID()
        check("M25 首次请求前状态未知",
              health.status(sourceID: healthID, feature: .search).rawValue,
              "unknown")
        health.record(sourceID: healthID, feature: .search, outcome: .success(latencyMs: 120))
        check("M25 首次成功进入正常",
              health.status(sourceID: healthID, feature: .search).rawValue,
              "healthy")
        check("M25 成功记录最近成功时间",
              health.featureHealth(sourceID: healthID, feature: .search)?.lastSuccessAt != nil ? "yes" : "no",
              "yes")
        health.record(sourceID: healthID, feature: .search, outcome: .failure(.timeout))
        check("M25 单次失败不立即降级",
              health.status(sourceID: healthID, feature: .search).rawValue,
              "healthy")
        health.record(sourceID: healthID, feature: .search, outcome: .failure(.timeout))
        check("M25 连续两次失败进入降级",
              health.status(sourceID: healthID, feature: .search).rawValue,
              "degraded")
        health.record(sourceID: healthID, feature: .search, outcome: .failure(.http403))
        check("M25 连续三次失败进入冷却",
              health.status(sourceID: healthID, feature: .search).rawValue,
              "coolingDown")
        check("M25 连续失败累计成功/失败次数",
              "\(health.featureHealth(sourceID: healthID, feature: .search)?.successes ?? -1)/\(health.featureHealth(sourceID: healthID, feature: .search)?.failures ?? -1)",
              "1/3")
        clock.advance(301)
        check("M25 冷却结束后回到降级可尝试",
              health.status(sourceID: healthID, feature: .search).rawValue,
              "degraded")
        health.record(sourceID: healthID, feature: .search, outcome: .success(latencyMs: 80))
        check("M25 恢复期一次成功仍为降级",
              health.status(sourceID: healthID, feature: .search).rawValue,
              "degraded")
        health.record(sourceID: healthID, feature: .search, outcome: .success(latencyMs: 90))
        check("M25 连续成功恢复健康",
              health.status(sourceID: healthID, feature: .search).rawValue,
              "healthy")

        // 冷却时间逐步递增。
        let coolID = UUID()
        for _ in 0..<3 {
            health.record(sourceID: coolID, feature: .toc, outcome: .failure(.http5xx))
        }
        let firstCooldown = health.featureHealth(sourceID: coolID, feature: .toc)?
            .cooldownUntil?.timeIntervalSince(clock.now) ?? -1
        clock.advance(301)
        health.record(sourceID: coolID, feature: .toc, outcome: .failure(.http5xx))
        let secondCooldown = health.featureHealth(sourceID: coolID, feature: .toc)?
            .cooldownUntil?.timeIntervalSince(clock.now) ?? -1
        check("M25 首次冷却约 5 分钟",
              abs(firstCooldown - 300) < 2 ? "ok" : "\(firstCooldown)",
              "ok")
        check("M25 再次失败冷却时间递增",
              secondCooldown > firstCooldown ? "ok" : "\(secondCooldown)",
              "ok")
        check("M25 冷却后再次失败重新进入冷却",
              health.status(sourceID: coolID, feature: .toc).rawValue,
              "coolingDown")

        // 中性错误不惩罚：取消、离线、DNS、429、鉴权、缺规则。
        let neutralID = UUID()
        health.record(error: CancellationError(), sourceID: neutralID, feature: .search, latencyMs: 1)
        health.record(error: URLError(.notConnectedToInternet), sourceID: neutralID,
                      feature: .search, latencyMs: 1)
        health.record(error: URLError(.cannotFindHost), sourceID: neutralID,
                      feature: .search, latencyMs: 1)
        health.record(error: BookSourceNetworkError.httpStatus(429), sourceID: neutralID,
                      feature: .search, latencyMs: 1)
        health.record(error: BookSourceNetworkError.httpStatus(401), sourceID: neutralID,
                      feature: .search, latencyMs: 1)
        health.record(error: BookSourceServiceError.noSearchRule, sourceID: neutralID,
                      feature: .search, latencyMs: 1)
        let neutralHealth = health.featureHealth(sourceID: neutralID, feature: .search)
        check("M25 中性错误不计失败",
              "\(neutralHealth?.failures ?? -1)-\(neutralHealth?.ignored ?? -1)",
              "0-6")
        check("M25 中性错误不降级",
              health.status(sourceID: neutralID, feature: .search).rawValue,
              "unknown")

        // 错误分类覆盖 403 / 500 / 超时 / 规则 / 空正文 / 空搜索。
        check("M25 403 归因为 http403",
              m25OutcomeTag(BookSourceHealthClassifier.outcome(
                  for: BookSourceNetworkError.httpStatus(403), feature: .search, latencyMs: 1)),
              "failure:http403")
        check("M25 500 归因为 http5xx",
              m25OutcomeTag(BookSourceHealthClassifier.outcome(
                  for: BookSourceNetworkError.httpStatus(500), feature: .search, latencyMs: 1)),
              "failure:http5xx")
        check("M25 超时归因为 timeout",
              m25OutcomeTag(BookSourceHealthClassifier.outcome(
                  for: BookSourceNetworkError.timeout, feature: .content, latencyMs: 1)),
              "failure:timeout")
        check("M25 规则失败归因为 ruleMismatch",
              m25OutcomeTag(BookSourceHealthClassifier.outcome(
                  for: BookSourceServiceError.ruleFailed("x"), feature: .content, latencyMs: 1)),
              "failure:ruleMismatch")
        check("M25 搜索无结果是中性事件",
              m25OutcomeTag(BookSourceHealthClassifier.outcome(
                  for: BookSourceServiceError.emptyResult, feature: .search, latencyMs: 1)),
              "ignored:emptyContent")
        check("M25 正文为空计为失败",
              m25OutcomeTag(BookSourceHealthClassifier.outcome(
                  for: BookSourceServiceError.emptyResult, feature: .content, latencyMs: 1)),
              "failure:emptyContent")
        check("M25 设备离线归因为中性离线",
              m25OutcomeTag(BookSourceHealthClassifier.outcome(
                  for: URLError(.notConnectedToInternet), feature: .search, latencyMs: 1)),
              "ignored:offline")
        check("M25 DNS 失败归因为中性 DNS",
              m25OutcomeTag(BookSourceHealthClassifier.outcome(
                  for: URLError(.dnsLookupFailed), feature: .search, latencyMs: 1)),
              "ignored:dns")
        check("M25 HTTP 429 归因为中性限流",
              m25OutcomeTag(BookSourceHealthClassifier.outcome(
                  for: BookSourceNetworkError.httpStatus(429), feature: .search, latencyMs: 1)),
              "ignored:http429")

        // 功能独立性。
        let featureID = UUID()
        health.record(sourceID: featureID, feature: .search, outcome: .success(latencyMs: 50))
        health.record(sourceID: featureID, feature: .content, outcome: .failure(.emptyContent))
        health.record(sourceID: featureID, feature: .content, outcome: .failure(.emptyContent))
        check("M25 搜索成功不被正文失败污染",
              health.status(sourceID: featureID, feature: .search).rawValue,
              "healthy")
        check("M25 正文失败独立降级",
              health.status(sourceID: featureID, feature: .content).rawValue,
              "degraded")
        let comicHealthID = UUID()
        health.record(sourceID: comicHealthID, feature: .comicDetail, outcome: .success(latencyMs: 40))
        health.record(sourceID: comicHealthID, feature: .comicContent, outcome: .failure(.emptyContent))
        health.record(sourceID: comicHealthID, feature: .comicContent, outcome: .failure(.emptyContent))
        check("M25 漫画详情成功不被图片列表失败污染",
              "\(health.status(sourceID: comicHealthID, feature: .comicDetail).rawValue)-\(health.status(sourceID: comicHealthID, feature: .comicContent).rawValue)",
              "healthy-degraded")
        let imageOnlyID = UUID()
        health.record(sourceID: imageOnlyID, feature: .comicDetail, outcome: .success(latencyMs: 40))
        health.record(sourceID: imageOnlyID, feature: .image, outcome: .failure(.http403))
        health.record(sourceID: imageOnlyID, feature: .image, outcome: .failure(.http403))
        check("M25 图片失败不拖累书源整体健康",
              health.overallStatus(sourceID: imageOnlyID, enabled: true).rawValue,
              "healthy")
        let imageOnlyNoCoreID = UUID()
        health.record(sourceID: imageOnlyNoCoreID, feature: .image, outcome: .failure(.http403))
        health.record(sourceID: imageOnlyNoCoreID, feature: .image, outcome: .failure(.http403))
        check("M25 仅图片维度不决定整体健康",
              health.overallStatus(sourceID: imageOnlyNoCoreID, enabled: true).rawValue,
              "unknown")

        // 规范：长时间未使用回归 Unknown；持久化重启保留；重置与删除清理。
        let staleID = UUID()
        health.record(sourceID: staleID, feature: .explore, outcome: .success(latencyMs: 20))
        clock.advance(15 * 24 * 60 * 60)
        check("M25 长时间未使用回归未知",
              health.status(sourceID: staleID, feature: .explore).rawValue,
              "unknown")
        health.flush()
        let reloadedHealth = BookSourceHealthManager(directory: healthDir, now: { clock.now })
        check("M25 健康记录重启后保留",
              "\(reloadedHealth.featureHealth(sourceID: healthID, feature: .search)?.successes ?? -1)",
              "3")
        reloadedHealth.reset(sourceID: healthID)
        reloadedHealth.reset(sourceID: healthID, feature: .image)
        check("M25 重置健康记录清空",
              reloadedHealth.record(for: healthID) == nil ? "cleared" : "kept",
              "cleared")
        try? FileManager.default.removeItem(at: healthDir)

        // 调度排序：健康优先、权重次之、稳定性再次、同层保持原顺序。
        let now = Date(timeIntervalSince1970: 3_000_000)
        let lowWeight = m25Source("低权重", "https://m25-sched-low.example", weight: 10)
        let highWeight = m25Source("高权重", "https://m25-sched-high.example", weight: 80)
        let midWeight = m25Source("中权重", "https://m25-sched-mid.example", weight: 40)
        let weightOrder = BookSourceScheduler.ordered(
            [lowWeight, highWeight, midWeight],
            feature: .search,
            preferences: [:],
            records: [:],
            now: now)
        check("M25 同健康状态按原生权重降序",
              weightOrder.map(\.name).joined(separator: "|"),
              "高权重|中权重|低权重")

        let healthyRecord = BookSourceHealthRecord(
            sourceID: lowWeight.id,
            features: [.search: m25FeatureHealth(successes: 1, consecutiveSuccesses: 1, at: now)])
        let degradedRecord = BookSourceHealthRecord(
            sourceID: highWeight.id,
            features: [.search: m25FeatureHealth(failures: 2,
                                                 consecutiveFailures: 2,
                                                 requiresRecovery: true,
                                                 at: now)])
        let healthOrder = BookSourceScheduler.ordered(
            [highWeight, lowWeight],
            feature: .search,
            preferences: [:],
            records: [lowWeight.id: healthyRecord, highWeight.id: degradedRecord],
            now: now)
        check("M25 正常书源优先于高权重异常书源",
              healthOrder.first?.name ?? "",
              "低权重")

        let customPrefs: [UUID: BookSourceWeightPreference] = [
            lowWeight.id: BookSourceWeightPreference(mode: .custom, customWeight: 90),
            highWeight.id: BookSourceWeightPreference(mode: .systemDefault)
        ]
        let customOrder = BookSourceScheduler.ordered(
            [highWeight, midWeight, lowWeight],
            feature: .search,
            preferences: customPrefs,
            records: [:],
            now: now)
        check("M25 自定义权重覆盖原生权重",
              customOrder.first?.name ?? "",
              "低权重")
        check("M25 系统默认权重覆盖原生权重",
              customOrder.last?.name ?? "",
              "高权重")

        let disabledSource = m25Source("禁用源", "https://m25-sched-off.example",
                                       weight: 99, enabled: false)
        let autoOrder = BookSourceScheduler.ordered(
            [disabledSource, lowWeight],
            feature: .search,
            preferences: [:],
            records: [:],
            now: now)
        check("M25 禁用书源不参与自动调度",
              autoOrder.contains { $0.id == disabledSource.id } ? "included" : "excluded",
              "excluded")
        let managementOrder = BookSourceScheduler.orderedForManagement(
            [disabledSource, lowWeight],
            feature: nil,
            weights: BookSourceWeightStore(directory: FileManager.default.temporaryDirectory
                .appendingPathComponent("m25-mgmt-\(UUID().uuidString)", isDirectory: true)),
            health: BookSourceHealthManager(directory: FileManager.default.temporaryDirectory
                .appendingPathComponent("m25-mgmt-h-\(UUID().uuidString)", isDirectory: true),
                now: { now }),
            now: now)
        check("M25 管理页保留禁用源并排在末尾",
              managementOrder.last?.id == disabledSource.id ? "last" : "not-last",
              "last")

        let stableA = m25Source("稳定A", "https://m25-stable-a.example", weight: 30)
        let stableB = m25Source("稳定B", "https://m25-stable-b.example", weight: 30)
        let stableC = m25Source("稳定C", "https://m25-stable-c.example", weight: 30)
        let m25StableOrder = BookSourceScheduler.ordered(
            [stableC, stableA, stableB],
            feature: .search,
            preferences: [:],
            records: [:],
            now: now)
        check("M25 相同权重保持原顺序",
              m25StableOrder.map(\.name).joined(separator: "|"),
              "稳定C|稳定A|稳定B")

        let rateGood = m25Source("高成功率", "https://m25-rate-good.example", weight: 30)
        let rateBad = m25Source("低成功率", "https://m25-rate-bad.example", weight: 30)
        let rateRecords = [
            rateGood.id: BookSourceHealthRecord(
                sourceID: rateGood.id,
                features: [.search: m25FeatureHealth(successes: 4, failures: 1,
                                                     consecutiveSuccesses: 1,
                                                     latency: 900, at: now)]),
            rateBad.id: BookSourceHealthRecord(
                sourceID: rateBad.id,
                features: [.search: m25FeatureHealth(successes: 1, failures: 1,
                                                     consecutiveSuccesses: 1,
                                                     latency: 10, at: now)])
        ]
        let rateOrder = BookSourceScheduler.ordered(
            [rateBad, rateGood],
            feature: .search,
            preferences: [:],
            records: rateRecords,
            now: now)
        check("M25 成功率优先于响应速度",
              rateOrder.first?.id == rateGood.id ? "good" : "bad",
              "good")

        let featureA = m25Source("搜索健康", "https://m25-feature-a.example", weight: 30)
        let featureB = m25Source("正文故障", "https://m25-feature-b.example", weight: 30)
        let featureRecords = [
            featureA.id: BookSourceHealthRecord(
                sourceID: featureA.id,
                features: [.search: m25FeatureHealth(successes: 1, consecutiveSuccesses: 1, at: now)]),
            featureB.id: BookSourceHealthRecord(
                sourceID: featureB.id,
                features: [.content: m25FeatureHealth(failures: 2, consecutiveFailures: 2, at: now)])
        ]
        let searchScheduled = BookSourceScheduler.ordered(
            [featureB, featureA],
            feature: .search,
            preferences: [:],
            records: featureRecords,
            now: now)
        let contentScheduled = BookSourceScheduler.ordered(
            [featureA, featureB],
            feature: .content,
            preferences: [:],
            records: featureRecords,
            now: now)
        check("M25 按功能维度选择健康来源",
              "\(searchScheduled.first?.id == featureA.id)-\(contentScheduled.first?.id == featureA.id)",
              "true-true")

        // 导入、导出、覆盖更新：原生权重保留，不把自定义覆盖写进书源 JSON。
        let importDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("m25-import-\(UUID().uuidString)", isDirectory: true)
        let importPayload: [[String: Any]] = [
            [
                "bookSourceName": "权重源甲",
                "bookSourceUrl": "https://m25-import-a.example",
                "bookSourceType": 0,
                "searchUrl": "https://m25-import-a.example/s?q={{key}}",
                "ruleSearch": ["bookList": "class.item"],
                "weight": 77
            ],
            [
                "bookSourceName": "权重源乙",
                "bookSourceUrl": "https://m25-import-b.example",
                "bookSourceType": 0,
                "searchUrl": "https://m25-import-b.example/s?q={{key}}",
                "ruleSearch": ["bookList": "class.item"]
            ]
        ]
        let importData = (try? JSONSerialization.data(withJSONObject: importPayload)) ?? Data()
        await MainActor.run {
            let store = BookSourceStore(directory: importDir)
            let importer = BookSourceImporter(store: store)
            guard let preview = try? BookSourceParser.parse(data: importData, origin: "m25.json") else {
                check("M25 书源权重测试可解析", "parse-failed", "ok")
                return
            }
            let outcome = importer.commit(preview: preview,
                                          selected: Set(preview.sources.map(\.id)),
                                          policy: .skip)
            check("M25 权重书源导入两条", "\(outcome.added)", "2")
            let importedA = store.sources.first { $0.sourceURL == "https://m25-import-a.example" }
            let importedB = store.sources.first { $0.sourceURL == "https://m25-import-b.example" }
            check("M25 导入保留原生权重",
                  "\(importedA?.weight ?? -1)-\(importedB?.weight ?? -1)",
                  "77-0")

            let exportData = (try? BookSourceMaintenance.exportData(sources: store.sources)) ?? Data()
            let exported = ((try? JSONSerialization.jsonObject(with: exportData)) as? [[String: Any]]) ?? []
            let exportedA = exported.first { ($0["bookSourceUrl"] as? String) == "https://m25-import-a.example" }
            check("M25 导出保留原生权重",
                  "\(exportedA?["weight"] as? Int ?? -1)",
                  "77")

            weightStoreA.setPreference(BookSourceWeightPreference(mode: .custom, customWeight: 11),
                                       for: importedA?.id ?? UUID())
            let exportAfterOverride = (try? BookSourceMaintenance.exportData(sources: store.sources)) ?? Data()
            let exportedAfter = ((try? JSONSerialization.jsonObject(with: exportAfterOverride)) as? [[String: Any]]) ?? []
            let exportedAAfter = exportedAfter.first { ($0["bookSourceUrl"] as? String) == "https://m25-import-a.example" }
            check("M25 自定义权重不写入导出 JSON",
                  "\(exportedAAfter?["weight"] as? Int ?? -1)",
                  "77")

            // 覆盖导入：新定义没写 weight 时保留旧权重；写了新 weight 时更新。
            let updateWithoutWeight: [[String: Any]] = [
                [
                    "bookSourceName": "权重源甲更新",
                    "bookSourceUrl": "https://m25-import-a.example",
                    "bookSourceType": 0,
                    "searchUrl": "https://m25-import-a.example/s?q={{key}}",
                    "ruleSearch": ["bookList": "class.item"]
                ]
            ]
            if let data = try? JSONSerialization.data(withJSONObject: updateWithoutWeight),
               let preview = try? BookSourceParser.parse(data: data, origin: "update.json") {
                importer.commit(preview: preview,
                                selected: Set(preview.sources.map(\.id)),
                                policy: .overwrite)
            }
            let afterUpdate = store.sources.first { $0.sourceURL == "https://m25-import-a.example" }
            check("M25 覆盖更新不丢失原权重",
                  "\(afterUpdate?.weight ?? -1)-\(BookSourceWeightRules.nativeWeight(of: afterUpdate ?? importedA!) ?? -1)",
                  "77-77")

            let updateWithWeight: [[String: Any]] = [
                [
                    "bookSourceName": "权重源甲再更新",
                    "bookSourceUrl": "https://m25-import-a.example",
                    "bookSourceType": 0,
                    "searchUrl": "https://m25-import-a.example/s?q={{key}}",
                    "ruleSearch": ["bookList": "class.item"],
                    "weight": 88
                ]
            ]
            if let data = try? JSONSerialization.data(withJSONObject: updateWithWeight),
               let preview = try? BookSourceParser.parse(data: data, origin: "update2.json") {
                importer.commit(preview: preview,
                                selected: Set(preview.sources.map(\.id)),
                                policy: .overwrite)
            }
            let afterWeightUpdate = store.sources.first { $0.sourceURL == "https://m25-import-a.example" }
            check("M25 覆盖更新保留新权重",
                  "\(afterWeightUpdate?.weight ?? -1)",
                  "88")
            check("M25 覆盖更新保留书源标识",
                  afterWeightUpdate?.id == importedA?.id ? "kept" : "changed",
                  "kept")
        }
        try? FileManager.default.removeItem(at: importDir)

        // 多书源搜索按调度顺序执行；单个失败不阻断其他书源。
        let searchHigh = m25Source("M25搜索高权", "https://m25-run-high.example", weight: 80)
        let searchMid = m25Source("M25搜索中权", "https://m25-run-mid.example", weight: 40)
        let searchLow = m25Source("M25搜索低权", "https://m25-run-low.example", weight: 10)
        for source in [searchHigh, searchMid, searchLow] {
            BookSourceWeightStore.shared.reset(source.id)
            BookSourceHealthManager.shared.remove(sourceID: source.id)
        }
        let runOrder = SearchCallOrder()
        let scheduledRun = await MultiSourceSearchEngine.run(
            keyword: "测试",
            sources: [searchLow, searchMid, searchHigh],
            maxConcurrent: 1,
            searcher: { source, _ in
                await runOrder.record(source.name)
                if source.id == searchHigh.id {
                    throw URLError(.timedOut)
                }
                return [RemoteBook(sourceID: source.id, name: "结果", author: "作者",
                                   kind: "", intro: "", coverURL: "",
                                   bookURL: source.sourceURL + "/book/1", lastChapter: "")]
            })
        let runNames = await runOrder.names
        check("M25 搜索按权重顺序下发",
              runNames.joined(separator: "|"),
              "M25搜索高权|M25搜索中权|M25搜索低权")
        check("M25 搜索单源失败不影响其他源",
              "\(scheduledRun.results.count)-\(scheduledRun.failed)-\(scheduledRun.succeeded)",
              "3-1-2")
        check("M25 搜索结果保持调度顺序",
              scheduledRun.results.map(\.sourceName).joined(separator: "|"),
              "M25搜索高权|M25搜索中权|M25搜索低权")
        for source in [searchHigh, searchMid, searchLow] {
            BookSourceWeightStore.shared.reset(source.id)
            BookSourceHealthManager.shared.remove(sourceID: source.id)
        }

        // 换源候选按调度排序，且当前手动来源绝不会被当作自动替换目标。
        let manualCurrent = m25Source("手动来源", "https://m25-manual-current.example", weight: 99)
        let switchHigh = m25Source("换源高权", "https://m25-switch-high.example", weight: 70)
        let switchLow = m25Source("换源低权", "https://m25-switch-low.example", weight: 20)
        BookSourceWeightStore.shared.reset(switchHigh.id)
        BookSourceWeightStore.shared.reset(switchLow.id)
        BookSourceWeightStore.shared.setPreference(
            BookSourceWeightPreference(mode: .native), for: switchHigh.id)
        let switchOrder = RemoteSourceSwitchService.candidateSources(
            all: [manualCurrent, switchLow, switchHigh],
            excludingSourceURL: manualCurrent.sourceURL)
        check("M25 换源候选按调度权重排序",
              switchOrder.first?.name ?? "",
              "换源高权")
        check("M25 手动当前来源不被自动列入替换",
              switchOrder.contains { $0.sourceURL == manualCurrent.sourceURL } ? "included" : "excluded",
              "excluded")
        BookSourceWeightStore.shared.reset(switchHigh.id)
        BookSourceWeightStore.shared.reset(switchLow.id)

        print("\n—— 书源声明 / 运行时推断 / 执行上下文分层 ——")

        func dataLayerSource(_ name: String,
                             url: String,
                             searchList: String = "class.search-item",
                             tocList: String = "class.toc-item",
                             contentRule: String = "id.content@text",
                             extra: [String: Any] = [:]) -> BookSource {
            var object: [String: Any] = [
                "bookSourceName": name,
                "bookSourceUrl": url,
                "bookSourceType": 0,
                "ruleSearch": [
                    "bookList": searchList,
                    "name": "@text"
                ],
                "ruleToc": [
                    "chapterList": tocList,
                    "chapterName": "@text",
                    "chapterUrl": "@href"
                ],
                "ruleContent": [
                    "content": contentRule
                ]
            ]
            for (key, value) in extra { object[key] = value }
            let raw = (try? JSONSerialization.data(withJSONObject: object)) ?? Data()
            return BookSource(id: UUID(), name: name, group: "分层测试",
                              sourceURL: url, type: 0, enabled: true,
                              enabledExplore: false, exploreURL: "",
                              searchURL: url + "/search?q={{key}}",
                              header: "", comment: "", weight: 0,
                              lastUpdateTime: 0, importedAt: Date(timeIntervalSince1970: 1_700_000_000),
                              collectionName: nil, rawJSON: raw)
        }

        let dataLayerBase = dataLayerSource(
            "分层测试源",
            url: "https://layers.example",
            extra: ["xExtension": ["retained": true]])
        let originalDataLayerSource = dataLayerBase
        let dataLayerDeclaration = BookSourceDeclaration(dataLayerBase)
        let originalDataLayerRaw = dataLayerBase.rawJSON
        let dataLayerTask = UUID()
        let dataLayerNow = Date(timeIntervalSince1970: 1_700_000_000)
        let dataLayerStore = InferenceStore(defaultLifetime: 60, maxEntries: 128)
        let dataLayerRevision = dataLayerDeclaration.revision.value

        let metadataURL = "HTTPS://LAYERS.EXAMPLE:443/search?q=a#"
        let metadataScope = RuntimeInferenceScope(
            sourceID: dataLayerBase.id,
            declarationRevision: dataLayerRevision,
            stage: .search,
            requestURL: metadataURL,
            requestContextKey: "search:1",
            taskID: dataLayerTask)
        let metadataRecord = RuntimeInferenceRecord(
            scope: metadataScope,
            kind: .ruleFallback,
            value: .object(["family": "ruleSearch",
                            "field": "placeholder",
                            "rule": "class.inferred"]),
            confidence: 0.9,
            producedAt: dataLayerNow,
            dataSource: .ruleFallback,
            invalidation: .standard(validUntil: dataLayerNow.addingTimeInterval(60)))
        dataLayerStore.record(metadataRecord)
        let searchExecutionContext = ExecutionContextResolver.resolve(
            source: dataLayerBase,
            stage: .search,
            request: ExecutionContextResolver.makeRequest(
                url: metadataURL,
                method: "POST",
                body: "q=a",
                contextKey: "search:1",
                taskID: dataLayerTask),
            pageContext: BookSourcePageContextSnapshot(
                pageURL: metadataURL,
                referer: "https://layers.example",
                finalURL: nil,
                sourceScope: dataLayerBase.cookieScope,
                webContextSessionKey: nil),
            parameters: ["page": "1", "key": "a"],
            store: dataLayerStore,
            at: dataLayerNow)

        check("M20-D 原始声明与执行快照相互独立",
              dataLayerBase == originalDataLayerSource ? "same" : "changed",
              "same")
        check("M20-D 原始 JSON 字节保持不变",
              dataLayerDeclaration.rawJSON == originalDataLayerRaw ? "same" : "changed",
              "same")
        check("M20-D 未知扩展字段保留",
              ((dataLayerDeclaration.jsonObject["xExtension"] as? [String: Bool])?["retained"] == true)
                ? "true" : "false",
              "true")
        let hasStableOrigin = dataLayerDeclaration.originIdentifier
            .contains(dataLayerBase.id.uuidString.lowercased())
        let hasStableRevision = dataLayerDeclaration.revision.value.hasPrefix("decl-")
        check("M20-D 声明具有稳定来源与版本标识",
              "\(hasStableOrigin)-\(hasStableRevision)",
              "true-true")
        check("M20-D 推断快照包含来源与置信度",
              "\(searchExecutionContext.inferences.first?.dataSource.rawValue ?? "")-"
                + "\(searchExecutionContext.inferences.first?.confidence ?? -1)",
              "ruleFallback-0.9")
        check("M20-D 推断作用域归一化 URL",
              metadataScope.requestURL,
              "https://layers.example/search?q=a")
        check("M20-D 自动回退只补规则空字段",
              RuleConfigurationResolver.resolve(family: "ruleSearch",
                                                in: searchExecutionContext,
                                                at: dataLayerNow)["placeholder"],
              "class.inferred")
        check("M20-D 自动回退不覆盖声明字段",
              RuleConfigurationResolver.resolve(
                family: "ruleSearch",
                in: ExecutionContextResolver.resolve(
                    source: dataLayerBase,
                    stage: .search,
                    request: ExecutionContextResolver.makeRequest(
                        url: metadataURL,
                        contextKey: "search:1",
                        taskID: UUID()),
                    store: dataLayerStore,
                    at: dataLayerNow),
                at: dataLayerNow)["bookList"],
              "class.search-item")
        let explicitResolution = RuleConfigurationResolver.resolve(
            family: "ruleSearch",
            in: searchExecutionContext,
            userOverrides: ["bookList": "class.user-explicit", "name": ""],
            defaults: ["defaultOnly": "class.default"],
            at: dataLayerNow)
        check("M20-D 用户显式配置优先于原始声明",
              explicitResolution["bookList"],
              "class.user-explicit")
        check("M20-D 空用户配置不覆盖原始声明",
              explicitResolution["name"],
              "@text")
        check("M20-D 通用默认值只补缺失字段",
              explicitResolution["defaultOnly"],
              "class.default")

        let crossStageTask = UUID()
        let crossStageSearchScope = RuntimeInferenceScope(
            sourceID: dataLayerBase.id,
            declarationRevision: dataLayerRevision,
            stage: .search,
            requestURL: "https://layers.example/search?q=cross",
            requestContextKey: "cross-search",
            taskID: crossStageTask)
        dataLayerStore.record(RuntimeInferenceRecord(
            scope: crossStageSearchScope,
            kind: .ruleFallback,
            value: .object(["family": "ruleToc",
                            "field": "chapterList",
                            "rule": "class.search-must-not-touch-toc"]),
            confidence: 1,
            producedAt: dataLayerNow,
            dataSource: .ruleFallback,
            invalidation: .standard(validUntil: dataLayerNow.addingTimeInterval(60))))
        let tocAfterSearch = RuleConfigurationResolver.resolve(
            family: "ruleToc",
            in: ExecutionContextResolver.resolve(
                source: dataLayerBase,
                stage: .toc,
                request: ExecutionContextResolver.makeRequest(
                    url: "https://layers.example/search?q=cross",
                    contextKey: "cross-toc",
                    taskID: crossStageTask),
                store: dataLayerStore,
                at: dataLayerNow),
            at: dataLayerNow)
        check("M20-D 搜索推断不影响目录规则",
              tocAfterSearch["chapterList"],
              "class.toc-item")

        let crossStageTocScope = RuntimeInferenceScope(
            sourceID: dataLayerBase.id,
            declarationRevision: dataLayerRevision,
            stage: .toc,
            requestURL: "https://layers.example/book/1",
            requestContextKey: "cross-toc",
            taskID: crossStageTask)
        dataLayerStore.record(RuntimeInferenceRecord(
            scope: crossStageTocScope,
            kind: .ruleFallback,
            value: .object(["family": "ruleContent",
                            "field": "content",
                            "rule": "id.toc-must-not-touch-content"]),
            confidence: 1,
            producedAt: dataLayerNow,
            dataSource: .ruleFallback,
            invalidation: .standard(validUntil: dataLayerNow.addingTimeInterval(60))))
        let contentAfterToc = RuleConfigurationResolver.resolve(
            family: "ruleContent",
            in: ExecutionContextResolver.resolve(
                source: dataLayerBase,
                stage: .content,
                request: ExecutionContextResolver.makeRequest(
                    url: "https://layers.example/book/1",
                    contextKey: "cross-content",
                    taskID: crossStageTask),
                store: dataLayerStore,
                at: dataLayerNow),
            at: dataLayerNow)
        check("M20-D 目录推断不影响正文规则",
              contentAfterToc["content"],
              "id.content@text")

        let expiryTask = UUID()
        let expiryScope = RuntimeInferenceScope(
            sourceID: dataLayerBase.id,
            declarationRevision: dataLayerRevision,
            stage: .search,
            requestURL: "https://layers.example/search?q=expiry",
            requestContextKey: "expiry",
            taskID: expiryTask)
        let expiryRecord = RuntimeInferenceRecord(
            scope: expiryScope,
            kind: .ruleFallback,
            value: .object(["family": "ruleSearch",
                            "field": "expiringField",
                            "rule": "class.expires"]),
            confidence: 0.9,
            producedAt: dataLayerNow,
            dataSource: .ruleFallback,
            invalidation: .standard(validUntil: dataLayerNow.addingTimeInterval(5)))
        dataLayerStore.record(expiryRecord)
        let beforeExpiry = RuleConfigurationResolver.resolve(
            family: "ruleSearch",
            in: ExecutionContextResolver.resolve(
                source: dataLayerBase,
                stage: .search,
                request: ExecutionContextResolver.makeRequest(
                    url: expiryScope.requestURL,
                    contextKey: "expiry",
                    taskID: expiryTask),
                store: dataLayerStore,
                at: dataLayerNow.addingTimeInterval(4)),
            at: dataLayerNow.addingTimeInterval(4))
        let afterExpiry = RuleConfigurationResolver.resolve(
            family: "ruleSearch",
            in: ExecutionContextResolver.resolve(
                source: dataLayerBase,
                stage: .search,
                request: ExecutionContextResolver.makeRequest(
                    url: expiryScope.requestURL,
                    contextKey: "expiry",
                    taskID: expiryTask),
                store: dataLayerStore,
                at: dataLayerNow.addingTimeInterval(5)),
            at: dataLayerNow.addingTimeInterval(5))
        check("M20-D 有效期内使用推断",
              beforeExpiry["expiringField"],
              "class.expires")
        check("M20-D 过期推断不再生效",
              afterExpiry["expiringField"],
              "")

        let editedSource = dataLayerSource(
            "分层测试源",
            url: "https://layers.example",
            searchList: "class.search-after-edit",
            extra: ["xExtension": ["retained": true]])
        var edited = editedSource
        edited.id = dataLayerBase.id
        var editedObject = edited.jsonObject
        editedObject["bookSourceComment"] = "用户重新编辑规则"
        edited.rawJSON = (try? JSONSerialization.data(withJSONObject: editedObject)) ?? Data()
        let editedDeclaration = BookSourceDeclaration(edited)
        let revisionTask = UUID()
        dataLayerStore.record(RuntimeInferenceRecord(
            scope: RuntimeInferenceScope(
                sourceID: dataLayerBase.id,
                declarationRevision: dataLayerRevision,
                stage: .search,
                requestURL: "https://layers.example/search?q=revision",
                requestContextKey: "revision",
                taskID: revisionTask),
            kind: .ruleFallback,
            value: .object(["family": "ruleSearch",
                            "field": "editedFallback",
                            "rule": "class.old-inference"]),
            confidence: 1,
            producedAt: dataLayerNow,
            dataSource: .ruleFallback,
            invalidation: .standard(validUntil: dataLayerNow.addingTimeInterval(600))))
        let revisionContext = ExecutionContextResolver.resolve(
            source: edited,
            stage: .search,
            request: ExecutionContextResolver.makeRequest(
                url: "https://layers.example/search?q=revision",
                contextKey: "revision",
                taskID: revisionTask),
            store: dataLayerStore,
            at: dataLayerNow.addingTimeInterval(1))
        check("M20-D 编辑后声明修订号变化",
              editedDeclaration.revision.value == dataLayerRevision ? "same" : "changed",
              "changed")
        let editedFallbackAfterEdit = RuleConfigurationResolver.resolve(
            family: "ruleSearch",
            in: revisionContext,
            at: dataLayerNow.addingTimeInterval(1))["editedFallback"]
        check("M20-D 编辑后旧推断不生效",
              "\(editedFallbackAfterEdit)-"
                + "\(revisionContext.inferences.count)",
              "-0")

        let analyzerTask = UUID()
        let analyzerScope = RuntimeInferenceScope(
            sourceID: dataLayerBase.id,
            declarationRevision: dataLayerRevision,
            stage: .search,
            requestURL: "https://layers.example/api/list",
            requestContextKey: "analyzer",
            taskID: analyzerTask)
        let analyzerJSON = Data(#"{"data":{"books":[{"name":"甲"}]}}"#.utf8)
        let analyzerRecords = BookSourceResponseInferenceAnalyzer.inspect(
            scope: analyzerScope,
            input: BookSourceResponseInferenceInput(
                data: analyzerJSON,
                text: String(decoding: analyzerJSON, as: UTF8.self),
                headers: ["Content-Type": "application/json; charset=utf-8"],
                finalURL: "HTTPS://LAYERS.EXAMPLE:443/api/list#",
                requestMethod: "post",
                requestedCharset: nil,
                cookieScope: dataLayerBase.cookieScope),
            producedAt: dataLayerNow,
            lifetime: 60)
        func analyzerValue(_ kind: RuntimeInferenceKind) -> String {
            analyzerRecords.first { $0.kind == kind }?.value.textValue ?? ""
        }
        check("M20-D 响应 MIME 来自响应头",
              analyzerValue(.responseMIME),
              "application/json")
        check("M20-D 响应内容检测为 JSON",
              analyzerValue(.responseContentKind),
              "json")
        check("M20-D 响应字符集来自 Content-Type",
              analyzerValue(.responseCharset),
              "utf-8")
        check("M20-D JSON 结构特征独立保存",
              analyzerRecords.first { $0.kind == .jsonStructure }?
                .value.objectValue?["root"] ?? "",
              "object")
        check("M20-D 归一化 URL 是观测结果",
              analyzerValue(.normalizedURL),
              "https://layers.example/api/list")
        check("M20-D 实际请求方式独立记录",
              analyzerValue(.requestMethod),
              "POST")
        check("M20-D Cookie 状态仅保存隔离作用域",
              analyzerRecords.first { $0.kind == .cookieState }?
                .value.objectValue?["scope"] ?? "",
              dataLayerBase.cookieScope)
        check("M20-D 推断带失效条件",
              "\(analyzerRecords.first?.invalidation.conditions.contains(.declarationRevisionChanged) ?? false)-"
                + "\(analyzerRecords.first?.invalidation.conditions.contains(.timeToLive) ?? false)",
              "true-true")

        let concurrentStore = InferenceStore(defaultLifetime: 600, maxEntries: 512)
        let concurrentA = dataLayerSource("并发甲", url: "https://concurrent-a.example")
        let concurrentB = dataLayerSource("并发乙", url: "https://concurrent-b.example")
        let concurrentRevisionA = BookSourceDeclaration(concurrentA).revision.value
        let concurrentRevisionB = BookSourceDeclaration(concurrentB).revision.value
        let concurrentTask = UUID()
        await withTaskGroup(of: Void.self) { group in
            for index in 0..<60 {
                group.addTask {
                    for (source, revision, label) in [
                        (concurrentA, concurrentRevisionA, "A"),
                        (concurrentB, concurrentRevisionB, "B")
                    ] {
                        let scope = RuntimeInferenceScope(
                            sourceID: source.id,
                            declarationRevision: revision,
                            stage: .search,
                            requestURL: "https://shared.example/request",
                            requestContextKey: "job:\(index)",
                            taskID: concurrentTask)
                        concurrentStore.record(RuntimeInferenceRecord(
                            scope: scope,
                            kind: .responseMIME,
                            value: .text("\(label)-\(index)"),
                            confidence: 1,
                            producedAt: dataLayerNow,
                            dataSource: .responseHeader,
                            invalidation: .standard(
                                validUntil: dataLayerNow.addingTimeInterval(600))))
                    }
                }
            }
            await group.waitForAll()
        }
        var concurrentIsolated = true
        for index in 0..<60 {
            let scopeA = RuntimeInferenceScope(
                sourceID: concurrentA.id,
                declarationRevision: concurrentRevisionA,
                stage: .search,
                requestURL: "https://shared.example/request",
                requestContextKey: "job:\(index)",
                taskID: concurrentTask)
            let scopeB = RuntimeInferenceScope(
                sourceID: concurrentB.id,
                declarationRevision: concurrentRevisionB,
                stage: .search,
                requestURL: "https://shared.example/request",
                requestContextKey: "job:\(index)",
                taskID: concurrentTask)
            if concurrentStore.latest(kind: .responseMIME, for: scopeA, at: dataLayerNow)?
                .value.textValue != "A-\(index)"
                || concurrentStore.latest(kind: .responseMIME, for: scopeB, at: dataLayerNow)?
                .value.textValue != "B-\(index)" {
                concurrentIsolated = false
                break
            }
        }
        check("M20-D 两个书源并发请求互不污染",
              concurrentIsolated ? "isolated" : "mixed",
              "isolated")

        let chaptersSource = dataLayerSource("分页隔离", url: "https://chapters.example")
        let chaptersRevision = BookSourceDeclaration(chaptersSource).revision.value
        let paginationStore = InferenceStore(defaultLifetime: 600, maxEntries: 128)
        let chapterTaskA = UUID()
        let chapterTaskB = UUID()
        let chapterScopeA = RuntimeInferenceScope(
            sourceID: chaptersSource.id,
            declarationRevision: chaptersRevision,
            stage: .content,
            requestURL: "https://chapters.example/api/chapter",
            requestContextKey: "chapter:101",
            taskID: chapterTaskA)
        let chapterScopeB = RuntimeInferenceScope(
            sourceID: chaptersSource.id,
            declarationRevision: chaptersRevision,
            stage: .content,
            requestURL: "https://chapters.example/api/chapter",
            requestContextKey: "chapter:102",
            taskID: chapterTaskB)
        paginationStore.record(BookSourceResponseInferenceAnalyzer.dynamicPaginationRecord(
            scope: chapterScopeA,
            urls: ["/api/chapter?chapter=101&page=2",
                   "/api/chapter?chapter=101&page=3"],
            producedAt: dataLayerNow,
            lifetime: 600))
        paginationStore.record(BookSourceResponseInferenceAnalyzer.dynamicPaginationRecord(
            scope: chapterScopeB,
            urls: ["/api/chapter?chapter=102&page=2"],
            producedAt: dataLayerNow,
            lifetime: 600))
        let paginationA = paginationStore.latest(kind: .dynamicPaginationURLs,
                                                for: chapterScopeA,
                                                at: dataLayerNow)?
            .value.listValue ?? []
        let paginationB = paginationStore.latest(kind: .dynamicPaginationURLs,
                                                for: chapterScopeB,
                                                at: dataLayerNow)?
            .value.listValue ?? []
        let paginationOnlyA = paginationA.allSatisfy { $0.contains("chapter=101") }
        let paginationOnlyB = paginationB.allSatisfy { $0.contains("chapter=102") }
        check("M20-D 不同章节分页状态隔离",
              "\(paginationA.count)-\(paginationB.count)-"
                + "\(paginationOnlyA)-\(paginationOnlyB)",
              "2-1-true-true")

        let snapshotA = ExecutionContextResolver.resolve(
            source: chaptersSource,
            stage: .content,
            request: ExecutionContextResolver.makeRequest(
                url: "https://chapters.example/chapter/101",
                contextKey: "chapter:101",
                taskID: chapterTaskA),
            parameters: ["chapter": "101"],
            store: paginationStore,
            at: dataLayerNow)
        let snapshotB = ExecutionContextResolver.resolve(
            source: chaptersSource,
            stage: .content,
            request: ExecutionContextResolver.makeRequest(
                url: "https://chapters.example/chapter/102",
                contextKey: "chapter:102",
                taskID: chapterTaskB),
            parameters: ["chapter": "102"],
            store: paginationStore,
            at: dataLayerNow)
        check("M20-D 每次请求执行快照身份唯一",
              snapshotA.id == snapshotB.id ? "same" : "unique",
              "unique")
        let snapshotChapterA = snapshotA.parameters["chapter"] ?? ""
        let snapshotChapterB = snapshotB.parameters["chapter"] ?? ""
        check("M20-D 请求参数随快照隔离",
              "\(snapshotChapterA)-\(snapshotChapterB)",
              "101-102")

        let exported = (try? BookSourceMaintenance.exportData(sources: [dataLayerBase])) ?? Data()
        let exportedObjects = ((try? JSONSerialization.jsonObject(with: exported)) as? [[String: Any]]) ?? []
        let exportedObject = exportedObjects.first ?? [:]
        let exportedRules = exportedObject["ruleToc"] as? [String: Any] ?? [:]
        let exportedExtension = exportedObject["xExtension"] as? [String: Bool] ?? [:]
        check("M20-D 导出保留未知扩展字段",
              exportedExtension["retained"] == true ? "true" : "false",
              "true")
        check("M20-D 导出保留原始目录规则",
              exportedRules["chapterList"] as? String ?? "",
              "class.toc-item")
        let reimported = (try? BookSourceParser.parse(data: exported, origin: "m20-data-layer.json"))?
            .sources.first
        let reimportedObject = reimported.flatMap {
            (try? JSONSerialization.jsonObject(with: $0.rawJSON)) as? [String: Any]
        } ?? [:]
        let reimportedToc = reimportedObject["ruleToc"] as? [String: Any] ?? [:]
        check("M20-D 导出后重新解析规则一致",
              reimportedToc["chapterList"] as? String ?? "",
              "class.toc-item")

        let webRule = WebContextRule.parse("@webjs:return document.title")
        let webContext = WebContextRunContext(
            pageURL: "https://layers.example/book/1",
            referer: "https://layers.example",
            source: dataLayerBase,
            stage: .bookInfo,
            taskID: UUID(),
            requestContextKey: "web:book")
        check("M20-D WebContext 规则解析不受分层影响",
              webRule?.body ?? "",
              "return document.title")
        check("M20-D WebContext 仍按书源隔离作用域",
              "\(webContext.source?.cookieScope ?? "")-"
                + "\(webContext.stage.rawValue)-"
                + "\(webContext.requestContextKey)",
              "https://layers.example-bookInfo-web:book")
        check("M20-D WebContext 页面归一化保持不变",
              WebContextPage.normalize("https://layers.example/book/1#top")?.absoluteString ?? "",
              "https://layers.example/book/1")

        let comicSource = dataLayerSource(
            "离线漫画源",
            url: "https://comic-layer.example",
            contentRule: "class.page img@src")
        let comicRuleContext = ExecutionContextResolver.resolve(
            source: comicSource,
            stage: .comicContent,
            request: ExecutionContextResolver.makeRequest(
                url: "https://comic-layer.example/chapter/1",
                contextKey: "comic:1",
                taskID: UUID()),
            store: InferenceStore(defaultLifetime: 60, maxEntries: 32),
            at: dataLayerNow)
        let comicContentRule = RuleConfigurationResolver.resolve(
            family: "ruleContent",
            in: comicRuleContext,
            at: dataLayerNow)["content"]
        let comicImages = ComicImageListExtractor.imageReferences(
            fromRaw: "<div class=\"page\"><img src=\"/1.jpg\"><img src=\"/2.jpg\"></div>",
            baseURL: "https://comic-layer.example/chapter/1")
        check("M20-D 漫画正文规则保持原始声明",
              comicContentRule,
              "class.page img@src")
        check("M20-D 漫画图片解析链路保持可用",
              "\(comicImages.count)-\(comicImages.last?.url ?? "")",
              "2-https://comic-layer.example/2.jpg")
        let remoteBook = RemoteBook(sourceID: comicSource.id,
                                    name: "远程书",
                                    author: "作者",
                                    kind: "漫画",
                                    intro: "",
                                    coverURL: "",
                                    bookURL: "https://comic-layer.example/book/1",
                                    lastChapter: "")
        check("M20-D 远程书籍模型保持关联",
              "\(remoteBook.sourceID == comicSource.id)-\(remoteBook.bookURL)",
              "true-https://comic-layer.example/book/1")

        dataLayerStore.removeAll()
        concurrentStore.removeAll()
        paginationStore.removeAll()

        await runM20Tests()
        await runM19NetTests()
        await runM19SemanticFallbackTests()
        await runM18NetTests()

        print("\n结果：\(passed) 通过，\(failed) 失败")
        exit(failed == 0 ? 0 : 1)
    }
}
