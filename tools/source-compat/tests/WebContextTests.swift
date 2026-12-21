import Foundation
import SwiftData
import CryptoKit
import JavaScriptCore
import CoreFoundation

extension UnitTests {
    @MainActor
    static func runWebContextTests() async {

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
    }
}
