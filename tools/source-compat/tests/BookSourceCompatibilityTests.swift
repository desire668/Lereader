import Foundation
import SwiftData
import CryptoKit
import JavaScriptCore
import CoreFoundation

extension UnitTests {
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
}
