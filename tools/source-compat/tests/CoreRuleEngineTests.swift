import Foundation
import SwiftData
import CryptoKit
import JavaScriptCore
import CoreFoundation

extension UnitTests {
    @MainActor
    static func runCoreRuleEngineTests() async {
        let document = HTMLDocument.parse(fixtureHTML)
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
            .evaluate(jsoupScript, result: fixtureHTML, context: context).first ?? ""
        check("jsoup 链式调用", jsoupResult, "2|条目二|/book/1.html|true|box main|第二段|42")

        let jsoupText = """
        var doc = org.jsoup.Jsoup.parse(result);
        doc.select('div.special span').text()
        """
        check("jsoup 后代选择器",
              LegadoJavaScriptEngine.shared.evaluate(jsoupText, result: fixtureHTML, context: context).first ?? "",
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

    }
}
