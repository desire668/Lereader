import Foundation
import SwiftData
import CryptoKit
import JavaScriptCore
import CoreFoundation

extension UnitTests {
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
}
