import Foundation
import SwiftData
import CryptoKit
import JavaScriptCore
import CoreFoundation

extension UnitTests {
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
}
