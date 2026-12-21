import Foundation
import SwiftData
import CryptoKit
import JavaScriptCore
import CoreFoundation

extension UnitTests {
    @MainActor
    static func runDynamicPageTests() async {
        print("\n—— M23 网页动态页与简介兼容 ——")
        let m23Ctx = LegadoRuleContext(
            source: m23Source("通用测试源", url: "https://m23.example"),
            baseURL: URL(string: "https://m23.example/"))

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
    }
}
