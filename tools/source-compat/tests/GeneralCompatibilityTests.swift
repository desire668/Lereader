import Foundation
import SwiftData
import CryptoKit
import JavaScriptCore
import CoreFoundation

extension UnitTests {
    @MainActor
    static func runGeneralCompatibilityTests() async {
        print("\n—— M23 通用兼容层 ——")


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
        check("M23 JS 正则后缀可省略替换段",
              LegadoRuleEngine.value("@js:result##A",
                                     in: m23Doc, context: m23Ctx, text: "ABA"),
              "B")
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
        check("M23 java.encodeURI 按 GBK 编码",
              LegadoJavaScriptEngine.shared.evaluate(
                #"java.encodeURI('斗破', 'gbk')"#, result: "", context: m23Ctx).first ?? "",
              "%B6%B7%C6%C6")
        check("M23 java.decodeURI 按 GBK 解码",
              LegadoJavaScriptEngine.shared.evaluate(
                #"java.decodeURI('%B6%B7%C6%C6', 'gbk')"#, result: "", context: m23Ctx).first ?? "",
              "斗破")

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
        let m23ChapterCtx = LegadoRuleContext(
            source: m23BookSrc,
            baseURL: URL(string: "https://m23-book-var.example/chapter/1"),
            book: ["bookUrl": "https://m23-book-var.example/book/1", "name": "变量书"],
            chapter: ["title": "第一章 开始", "url": "https://m23-book-var.example/chapter/1"])
        check("M23 chapter 对象字段可读",
              LegadoJavaScriptEngine.shared.evaluate(
                "chapter.title + '|' + chapter.url",
                result: "", context: m23ChapterCtx).first ?? "",
              "第一章 开始|https://m23-book-var.example/chapter/1")

        let xqLibrary = """
        var KB_IND = '\\u3000\\u3000';
        var KB_STATUS = {};
        var KB_T2S = {'仙俠': '仙侠', '網遊': '网游'};
        function kbTrim(s) {
            return String(s === null || s === undefined ? '' : s)
                .replace(/^[\\s\\u00a0\\u3000]+|[\\s\\u00a0\\u3000]+$/g, '');
        }
        function kbUnescape(s) {
            var t = String(s === null || s === undefined ? '' : s);
            t = t.replace(/&nbsp;/gi, ' ').replace(/&lt;/gi, '<').replace(/&gt;/gi, '>');
            t = t.replace(/&quot;/gi, '"').replace(/&apos;/gi, "'").replace(/&amp;/gi, '&');
            return t;
        }
        function kbT2S(s) {
            var out = String(s === null || s === undefined ? '' : s), k;
            for (k in KB_T2S) {
                if (KB_T2S.hasOwnProperty(k)) out = out.split(k).join(KB_T2S[k]);
            }
            return out;
        }
        function kbCleanChip(v) {
            var t = String(v === null || v === undefined ? '' : v);
            t = t.replace(/<[^>]+>/g, ' ');
            t = t.replace(/^[\\s#＃♯]+/g, '');
            t = kbT2S(kbTrim(t.replace(/[\\s\\u00a0\\u3000]+/g, ' ')));
            return /[0-9a-zA-Z\\u4e00-\\u9fa5]/.test(t) ? (KB_STATUS[t] || t) : '';
        }
        function kbChips(s) {
            var parts = String(s === null || s === undefined ? '' : s)
                .split(/[\\s\\u3000,，、#＃|｜\\/／]+/), out = [], seen = {}, i, t;
            for (i = 0; i < parts.length; i++) {
                t = kbCleanChip(parts[i]);
                if (!t || seen[t]) continue;
                seen[t] = 1;
                out.push(t);
            }
            return out.join(',');
        }
        function kbAuthors(s) {
            return kbTrim(s).replace(/^\\s*作\\s*者[：:]\\s*/, '').split(/[、／\\/]/).join('/');
        }
        function kbTocName(s) {
            return kbTrim(s).replace(/^正文\\s*/, '');
        }
        function kbIndentParas(text) {
            var t = String(text === null || text === undefined ? '' : text);
            t = t.replace(/<br\\s*\\/?>/gi, '\\n').replace(/<\\/(p|div|h[1-6]|li|tr)>/gi, '\\n');
            t = kbUnescape(t.replace(/<[^>]+>/g, '').replace(/\\r\\n?/g, '\\n'));
            var lines = t.split('\\n'), out = [], i, l;
            for (i = 0; i < lines.length; i++) {
                l = kbTrim(lines[i]);
                if (l && l.length >= 2) out.push(KB_IND + l);
            }
            return out.join('\\n');
        }
        function xqAbs(href) {
            var h = kbTrim(href);
            if (!h) return '';
            if (/^https?:\\/\\//i.test(h)) return h;
            if (/^\\/\\//.test(h)) return 'https:' + h;
            if (h.charAt(0) !== '/') h = '/' + h;
            return 'https://m.xbiqusa.net' + h;
        }
        function xqIntro(s) { return kbIndentParas(s); }
        function xqListIntro(s) {
            return kbT2S(kbTrim(s).replace(/^简介[：:]\\s*/, ''));
        }
        function xqContent(html) {
            var t = String(html || '').replace(/<br\\s*\\/?>/gi, '\\n').replace(/<[^>]+>/g, '');
            var lines = t.split(/\\n/), out = [];
            for (var i = 0; i < lines.length; i++) {
                var line = kbTrim(lines[i]);
                if (!line || line === chapter.title || line.indexOf('章节错误') > -1) continue;
                out.push('<p>' + line + '</p>');
            }
            return out.join('\\n');
        }
        function xqNextPage(href) {
            var h = kbTrim(href);
            return /\\/\\d+_\\d+_\\d+\\.html$/.test(h) ? xqAbs(h) : '';
        }
        """
        let xqRaw: [String: Any] = [
            "bookSourceName": "爱曲规则回归",
            "bookSourceUrl": "https://m.xbiqusa.com",
            "bookSourceType": 0,
            "jsLib": xqLibrary,
            "ruleExplore": [
                "author": ".detail p.author a@text@js:kbAuthors(result)",
                "bookList": ".hot_sale",
                "bookUrl": ".bookinfo a@href@js:xqAbs(result)",
                "coverUrl": "img@data-original@js:xqAbs(result)",
                "intro": "p.review@html@js:xqListIntro(result)",
                "name": ".detail p.title@text"
            ],
            "ruleSearch": [
                "author": "a p.author a@text@js:kbAuthors(result)",
                "bookList": ".hot_sale",
                "bookUrl": "a[href^='/wapbook/']@href@js:xqAbs(result)",
                "lastChapter": "a[href*='_']@text@js:kbTocName(result)",
                "name": "a p.title@text"
            ],
            "ruleBookInfo": [
                "author": "meta[property='og:novel:author']@content@js:kbAuthors(result)",
                "coverUrl": "meta[property='og:image']@content@js:xqAbs(result)",
                "intro": "meta[property='og:description']@content@js:xqIntro(result)",
                "kind": "meta[property='og:novel:category']@content@js:kbChips(result)",
                "lastChapter": "meta[property='og:novel:latest_chapter_name']@content@js:kbTocName(result)",
                "name": "meta[property='og:novel:book_name']@content",
                "tocUrl": "a[href$='all.html']@href@js:xqAbs(result)"
            ],
            "ruleToc": [
                "chapterList": "#chapterlist a[href^='/wapbook/']",
                "chapterName": "a@text@js:kbTocName(result)",
                "chapterUrl": "a@href@js:xqAbs(result)"
            ],
            "ruleContent": [
                "content": "#chaptercontent@html@js:xqContent(result)",
                "nextContentUrl": "a.js_page_down@href@js:xqNextPage(result)"
            ]
        ]
        let xqRawData = try! JSONSerialization.data(withJSONObject: xqRaw)
        let xqSource = BookSource(
            id: UUID(), name: "爱曲规则回归", group: "", sourceURL: "https://m.xbiqusa.com",
            type: 0, enabled: true, enabledExplore: true, exploreURL: "",
            searchURL: "/SearchBook.php?keyword={{key}}", header: "", comment: "",
            weight: 0, lastUpdateTime: 0, importedAt: Date(), collectionName: nil,
            rawJSON: xqRawData)
        let xqExploreDoc = HTMLDocument.parse("""
        <div class="hot_sale">
          <div class="bookinfo"><a href="/wapbook/101.html"><img data-original="/cover/101.jpg"></a></div>
          <div class="detail">
            <p class="title">发现页书籍</p>
            <p class="author"><a>作者甲、作者乙</a></p>
          </div>
          <p class="review">简介：一段简介</p>
        </div>
        """)
        let xqExploreNode = xqExploreDoc.select(".hot_sale").first!
        let xqExploreRule = xqSource.ruleDictionary("ruleExplore")
        let xqExploreCtx = LegadoRuleContext(
            source: xqSource, baseURL: URL(string: "https://m.xbiqusa.com/xclass/1/1.html"))
        check("爱曲发现书名",
              LegadoRuleEngine.value(xqExploreRule["name"] ?? "", in: [xqExploreNode],
                                     context: xqExploreCtx),
              "发现页书籍")
        check("爱曲发现作者链",
              LegadoRuleEngine.value(xqExploreRule["author"] ?? "", in: [xqExploreNode],
                                     context: xqExploreCtx),
              "作者甲/作者乙")
        check("爱曲发现地址补全",
              LegadoRuleEngine.value(xqExploreRule["bookUrl"] ?? "", in: [xqExploreNode],
                                     context: xqExploreCtx),
              "https://m.xbiqusa.net/wapbook/101.html")
        check("爱曲发现封面补全",
              LegadoRuleEngine.value(xqExploreRule["coverUrl"] ?? "", in: [xqExploreNode],
                                     context: xqExploreCtx),
              "https://m.xbiqusa.net/cover/101.jpg")
        check("爱曲发现简介清理",
              LegadoRuleEngine.value(xqExploreRule["intro"] ?? "", in: [xqExploreNode],
                                     context: xqExploreCtx),
              "一段简介")

        let xqSearchDoc = HTMLDocument.parse("""
        <div class="hot_sale">
          <a href="/wapbook/202.html">
            <p class="title">搜索页书籍</p>
            <p class="author"><a>作者丁</a></p>
          </a>
          <a href="/wapbook/202_9.html">正文 第九章</a>
        </div>
        """)
        let xqSearchNode = xqSearchDoc.select(".hot_sale").first!
        let xqSearchRule = xqSource.ruleDictionary("ruleSearch")
        let xqSearchCtx = LegadoRuleContext(
            source: xqSource,
            baseURL: URL(string: "https://m.xbiqusa.com/SearchBook.php?keyword=测试"))
        check("爱曲搜索书名",
              LegadoRuleEngine.value(xqSearchRule["name"] ?? "", in: [xqSearchNode],
                                     context: xqSearchCtx),
              "搜索页书籍")
        check("爱曲搜索作者",
              LegadoRuleEngine.value(xqSearchRule["author"] ?? "", in: [xqSearchNode],
                                     context: xqSearchCtx),
              "作者丁")
        check("爱曲搜索地址取首个",
              LegadoRuleEngine.firstValue(xqSearchRule["bookUrl"] ?? "", in: [xqSearchNode],
                                          context: xqSearchCtx),
              "https://m.xbiqusa.net/wapbook/202.html")
        check("爱曲搜索最新章节",
              LegadoRuleEngine.value(xqSearchRule["lastChapter"] ?? "", in: [xqSearchNode],
                                     context: xqSearchCtx),
              "第九章")

        let xqInfoDoc = HTMLDocument.parse("""
        <html><head>
          <meta property="og:novel:book_name" content="详情页书籍">
          <meta property="og:novel:author" content="作者：作者丙">
          <meta property="og:image" content="//img.example/cover.jpg">
          <meta property="og:description" content="详情简介">
          <meta property="og:novel:category" content="仙俠">
          <meta property="og:novel:latest_chapter_name" content="正文 第十二章">
        </head><body><a href="/wapbook/101/all.html">全部目录</a></body></html>
        """)
        let xqInfoRule = xqSource.ruleDictionary("ruleBookInfo")
        let xqInfoCtx = LegadoRuleContext(
            source: xqSource, baseURL: URL(string: "https://m.xbiqusa.com/wapbook/101.html"))
        check("爱曲详情书名",
              LegadoRuleEngine.value(xqInfoRule["name"] ?? "", in: xqInfoDoc,
                                     context: xqInfoCtx),
              "详情页书籍")
        check("爱曲详情作者",
              LegadoRuleEngine.value(xqInfoRule["author"] ?? "", in: xqInfoDoc,
                                     context: xqInfoCtx),
              "作者丙")
        check("爱曲详情封面",
              LegadoRuleEngine.value(xqInfoRule["coverUrl"] ?? "", in: xqInfoDoc,
                                     context: xqInfoCtx),
              "https://img.example/cover.jpg")
        check("爱曲详情最新章节",
              LegadoRuleEngine.value(xqInfoRule["lastChapter"] ?? "", in: xqInfoDoc,
                                     context: xqInfoCtx),
              "第十二章")
        check("爱曲详情简介",
              LegadoRuleEngine.value(xqInfoRule["intro"] ?? "", in: xqInfoDoc,
                                     context: xqInfoCtx),
              "\u{3000}\u{3000}详情简介")
        check("爱曲详情分类",
              LegadoRuleEngine.value(xqInfoRule["kind"] ?? "", in: xqInfoDoc,
                                     context: xqInfoCtx),
              "仙侠")
        check("爱曲详情目录地址",
              LegadoRuleEngine.value(xqInfoRule["tocUrl"] ?? "", in: xqInfoDoc,
                                     context: xqInfoCtx),
              "https://m.xbiqusa.net/wapbook/101/all.html")

        let xqTocDoc = HTMLDocument.parse("""
        <div id="chapterlist">
          <a href="/wapbook/101_1.html">正文 第一章</a>
          <a href="/wapbook/101_2.html">第二章</a>
        </div>
        """)
        let xqTocRule = xqSource.ruleDictionary("ruleToc")
        let xqTocNodes = xqTocDoc.select(xqTocRule["chapterList"] ?? "")
        let xqTocCtx = LegadoRuleContext(
            source: xqSource, baseURL: URL(string: "https://m.xbiqusa.net/wapbook/all/101.html"))
        check("爱曲目录章节数", "\(xqTocNodes.count)", "2")
        check("爱曲目录章节名",
              LegadoRuleEngine.value(xqTocRule["chapterName"] ?? "", in: [xqTocNodes[0]],
                                     context: xqTocCtx),
              "第一章")
        check("爱曲目录章节地址",
              LegadoRuleEngine.value(xqTocRule["chapterUrl"] ?? "", in: [xqTocNodes[0]],
                                     context: xqTocCtx),
              "https://m.xbiqusa.net/wapbook/101_1.html")

        let xqContentDoc = HTMLDocument.parse("""
        <div id="chaptercontent">
          第一章 开始<br>正文第一段。<br>章节错误，点此举报<br>正文第二段。
        </div>
        <a class="js_page_down" href="/wapbook/101_1_2.html">下一页</a>
        """)
        let xqContentRule = xqSource.ruleDictionary("ruleContent")
        let xqContentCtx = LegadoRuleContext(
            source: xqSource,
            baseURL: URL(string: "https://m.xbiqusa.net/wapbook/101_1.html"),
            book: ["bookUrl": "https://m.xbiqusa.net/wapbook/101.html", "name": "详情页书籍"],
            chapter: ["title": "第一章 开始", "url": "https://m.xbiqusa.net/wapbook/101_1.html"])
        check("爱曲正文去标题与举报",
              LegadoRuleEngine.value(xqContentRule["content"] ?? "", in: xqContentDoc,
                                     context: xqContentCtx),
              "<p>正文第一段。</p>\n<p>正文第二段。</p>")
        check("爱曲正文下一页",
              LegadoRuleEngine.value(xqContentRule["nextContentUrl"] ?? "", in: xqContentDoc,
                                     context: xqContentCtx),
              "https://m.xbiqusa.net/wapbook/101_1_2.html")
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

        let m23HTMLSpec = LegadoRequestSpec(url: "https://pager.example/catalogue")
        let m23DesktopSpec = BookSourceService.desktopHTMLRetrySpec(
            m23HTMLSpec, effectiveHeaders: [:])
        check("目录未配置 UA 时允许桌面版回退",
              m23DesktopSpec?.headers["User-Agent"] ?? "",
              BookSourceNetwork.desktopFallbackUserAgent)
        check("目录已配置 UA 时不覆盖",
              BookSourceService.desktopHTMLRetrySpec(
                m23HTMLSpec, effectiveHeaders: ["user-agent": "Custom-UA"]) == nil
                ? "true" : "false",
              "true")
        let m23PostSpec = LegadoRequestSpec(url: "https://pager.example/catalogue",
                                            method: "POST", body: "page=1")
        check("目录 POST 不切换 UA 重放",
              BookSourceService.desktopHTMLRetrySpec(
                m23PostSpec, effectiveHeaders: [:]) == nil ? "true" : "false",
              "true")
        check("HTML 目录允许桌面版回退",
              "\(BookSourceService.isHTMLResponseText("<html><body></body></html>"))",
              "true")
        check("JSON 目录不切换桌面版",
              "\(BookSourceService.isHTMLResponseText(#"{"data":[]}"#))",
              "false")
        check("登录提示识别为非正文",
              "\(BookSourceService.isNonChapterBody("登录后可使用此功能\\n立即登录", json: nil))",
              "true")
        check("未解包 JSON 响应识别为异常正文",
              "\(BookSourceService.isSerializedResponseText(#"{"content":"正文"}"#))",
              "true")
        check("正常正文不误判为 JSON 响应",
              "\(BookSourceService.isSerializedResponseText("大夏帝国西北边陲"))",
              "false")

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
        check("M23 firstValue 在 JS 链前只取首个 href",
              LegadoRuleEngine.firstValue("a@href@js:result", in: m23Links, context: m23Ctx),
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
        let m23TocOptionDoc = HTMLDocument.parse(
            #"<td class="tuchuhuang12"><a href="/mingqing/200/">阅读</a></td>"#)
        check("M23 tocUrl 选择器正则后缀保留请求选项",
              BookSourceService.shared.tocRequestTarget(
                #"td.tuchuhuang12 a@href##$##,{"charset":"gbk"}"#,
                jsonRoot: nil, document: m23TocOptionDoc, context: m23Ctx),
              #"/mingqing/200/,{"charset":"gbk"}"#)
        check("M23 tocUrl 纯请求模板仍直接返回",
              BookSourceService.shared.tocRequestTarget(
                #"https://m23.example/toc,{"charset":"gbk"}"#,
                jsonRoot: nil, document: m23TocOptionDoc, context: m23Ctx),
              #"https://m23.example/toc,{"charset":"gbk"}"#)
        // 阅读 3.0 前导 `:` = 直接使用该地址，不拼接书源地址（得间等 APP 接口源）。
        check("M23 tocUrl 前导冒号直连地址",
              BookSourceService.shared.tocRequestTarget(
                #":https://qq.example/api/catalog/{{$.bookInfo.bookId}}?page=1&pageSize=50"#,
                jsonRoot: ["bookInfo": ["bookId": "42"]],
                document: HTMLDocument.parse("<html></html>"), context: m23Ctx),
              "https://qq.example/api/catalog/42?page=1&pageSize=50")
        check("M23 tocUrl 前导冒号保留请求选项",
              BookSourceService.shared.tocRequestTarget(
                #":https://qq.example/api/catalog,{"charset":"gbk"}"#,
                jsonRoot: nil, document: m23TocOptionDoc, context: m23Ctx),
              #"https://qq.example/api/catalog,{"charset":"gbk"}"#)
        check("M23 prepareRequest 前导冒号直连地址",
              BookSourceService.shared.prepareRequest(
                ":https://qq.example/api/catalog/42", source: m23PageSource)?.url ?? "",
              "https://qq.example/api/catalog/42")

        // 拷贝漫画：`<js>繁简转换</js>` 后接 JSONPath 的书目列表 + 地址后接 `<js>` 的目录地址。
        let cmSource = BookSource(
            id: UUID(), name: "拷贝漫画测试", group: "", sourceURL: "https://api.copy4000.com",
            type: 2, enabled: true, enabledExplore: true, exploreURL: "", searchURL: "",
            header: "", comment: "", weight: 0, lastUpdateTime: 0, importedAt: Date(),
            collectionName: nil,
            rawJSON: Data(#"{"ruleSearch":{"bookList":"<js>java.t2s(result)</js>\n$..list[*]","name":"$.name","bookUrl":"https://api.copy4000.com/api/v3/comic2/{{$.path_word}}?platform=1","coverUrl":"$.cover"}}"#.utf8))
        let cmJSON = #"{"code":200,"results":{"list":[{"name":"問者v1","path_word":"wenzhev1","cover":"https://img.example/a.jpg"},{"name":"刃牙","path_word":"renyawaizhuang"}]}}"#
        let cmBooks = (try? BookSourceService.shared.books(
            inResponse: cmJSON, source: cmSource,
            base: URL(string: "https://api.copy4000.com/api/v3/comics")!)) ?? []
        check("拷贝漫画 <js>+JSONPath 书目数量", "\(cmBooks.count)", "2")
        check("拷贝漫画书名繁转简", cmBooks.first?.name ?? "", "问者v1")
        check("拷贝漫画书目地址模板", cmBooks.first?.bookURL ?? "",
              "https://api.copy4000.com/api/v3/comic2/wenzhev1?platform=1")
        let cmTocPrepared = BookSourceService.shared.prepareRequest(
            #"https://api.copy4000.com/api/v3/comic/wenzhev1"# + "\n"
                + #"<js>String(result).trim().split(/[\s,]+/)[0] + '/group/default/chapters?limit=100&offset=0'</js>"#,
            source: cmSource)
        check("M23 地址 + <js> 流水线",
              cmTocPrepared?.url ?? "",
              "https://api.copy4000.com/api/v3/comic/wenzhev1/group/default/chapters?limit=100&offset=0")
        let cmThemeItem: [String: Any] = ["free_type": ["display": "免費"],
                                          "theme": [["name": "科幻", "path_word": "kehuan"]]]
        let cmKind = LegadoRuleEngine.value("{{$..free_type}},{{$..theme}}",
                                            in: HTMLDocument.parse(""), context: m23Ctx,
                                            item: cmThemeItem)
        check("M23 详情模板按 JSON item 展开",
              cmKind.contains("科幻") ? "true" : cmKind, "true")

        // 书源自带登录面板「发布页 / 网站」动作时，自动刷新线路配置（漫蛙等）。
        let lineSource = BookSource(
            id: UUID(), name: "线路刷新测试", group: "",
            sourceURL: "https://line-refresh-\(UUID().uuidString).example",
            type: 2, enabled: true, enabledExplore: true, exploreURL: "", searchURL: "",
            header: "", comment: "", weight: 0, lastUpdateTime: 0, importedAt: Date(),
            collectionName: nil,
            rawJSON: Data(#"{"loginUrl":"function fetchPub(){ source.setVariable(JSON.stringify({line:'',sites:['https://new.example']})); } function switchSite(n){ var c={}; try{c=JSON.parse(source.getVariable()||'{}');}catch(e){} c.line=(c.sites||[])[n-1]||''; source.setVariable(JSON.stringify(c)); }","loginUi":"[{\"name\":\"获取发布页线路\",\"type\":\"button\",\"action\":\"fetchPub()\",\"viewName\":\"'从发布页获取线路'\"},{\"name\":\"网站1\",\"type\":\"button\",\"action\":\"switchSite(1)\",\"viewName\":\"'网站1'\"}]"}"#.utf8))
        let lineRefreshed = await BookSourceService.shared.refreshSourceLinesIfNeeded(for: lineSource)
        check("线路刷新动作执行", "\(lineRefreshed)", "true")
        let lineVariable = BookSourceVariableStore.shared.sourceVariable(for: lineSource.sourceURL)
        check("发布页动作 + 网站切换写入新线路",
              lineVariable.contains("https://new.example") ? "true" : lineVariable, "true")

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

        print("M23 隐式 tbody 与模板正则")
        let m23ImplicitTbodyDoc = HTMLDocument.parse("""
        <table id="rankinglist">
          <tr><th>书名</th><th>作者</th></tr>
          <tr><td>榜单书甲</td><td>作者甲</td></tr>
          <tr><td>榜单书乙</td><td>作者乙</td></tr>
        </table>
        """)
        let m23ImplicitRows = m23ImplicitTbodyDoc.selectMerged("table@tbody@tr!0")
        check("M23 隐式 tbody 表格行", "\(m23ImplicitRows.count)", "2")
        check("M23 隐式 tbody 首行书名",
              LegadoRuleEngine.value("td.0@text", in: Array(m23ImplicitRows.prefix(1)),
                                     context: m23Ctx),
              "榜单书甲")
        let m23CardFallbackDoc = HTMLDocument.parse("""
        <div class="tt"><h3><a href="/1/1/">分类卡片书</a></h3></div>
        """)
        check("M23 表格规则回退卡片选择器",
              "\(m23CardFallbackDoc.selectMerged("table@tbody@tr!0||.tt").count)", "1")

        let m23RegexTemplateCtx = LegadoRuleContext(
            source: m23Src,
            baseURL: URL(string: "https://m23.example/"),
            book: ["name": "测试书名"])
        let m23RegexTemplateNode = HTMLDocument.parse("<a>测试书名 第一章</a>").select("a")
        check("M23 正则段展开书模板",
              LegadoRuleEngine.value("text##{{book.name}}", in: m23RegexTemplateNode,
                                     context: m23RegexTemplateCtx),
              "第一章")

        let m23CommaDoc = HTMLDocument.parse("""
        <div id="class-list"><dl><dd><a href="/book_1/">甲书</a></dd></dl></div>
        <div id="author_list"><dl><dt><a href="/book_2/">乙书</a></dt></dl></div>
        <div class="index-hot"><dl><dd><a href="/book_3/">丙书</a></dd></dl></div>
        """)
        let m23CommaNodes = m23CommaDoc.select(
            "#class-list dd a[href^='/book_'], #author_list dt a[href^='/book_'], .index-hot dd a[href^='/book_']")
        check("M23 逗号选择器并集数量", "\(m23CommaNodes.count)", "3")
        check("M23 逗号选择器按文档顺序",
              m23CommaNodes.map(\.jsoupText).joined(separator: ","), "甲书,乙书,丙书")
        let m23AttrCommaDoc = HTMLDocument.parse(#"<a title="a,b">属性逗号</a>"#)
        check("M23 属性值中的逗号不拆选择器",
              "\(m23AttrCommaDoc.select(#"a[title="a,b"]"#).count)", "1")

        let m23ElementDoc = HTMLDocument.parse("""
        <dl>
          <dt><span class="list-author"><a>作者甲</a></span></dt>
          <dd>
            <span class="list-author"><a>作者甲</a></span>
            <a href="/book_1/">书甲</a>
          </dd>
        </dl>
        """)
        let m23ElementNodes = m23ElementDoc.select("dd a[href^='/book_']")
        let m23ElementRule = #"<js>(function(){var p=result.parent();var a=p.select('.list-author a');return a.size()>0?String(a.first().text()).trim():'';})()</js>"#
        check("M23 节点 JS result 保留 parent/select",
              LegadoRuleEngine.value(m23ElementRule, in: m23ElementNodes, context: m23Ctx),
              "作者甲")

        print("M23 列表规则误命中时采用语义兜底")
        let m23MisHitHTML = """
        <a href="http://www.quduwx.net/book/sort1/0/1.html">玄幻·魔法</a>
        <table class="grid">
          <tr><td>作品分类</td><td><a href="http://www.quduwx.net/modules/article/articlefilter.php?isvip=2">全部</a></td></tr>
        </table>
        <table class="grid">
          <tr><th>小说名称</th><th>最新章节</th></tr>
          <tr>
            <td><a href="http://www.quduwx.net/book/info/1/100.html">真实书名甲</a></td>
            <td><a href="http://www.quduwx.net/html/1/100/1001.html">第448章 命令</a></td>
          </tr>
          <tr>
            <td><a href="http://www.quduwx.net/book/info/1/200.html">真实书名乙</a></td>
            <td><a href="http://www.quduwx.net/html/1/200/2001.html">第三百章 转折</a></td>
          </tr>
          <tr>
            <td><a href="http://www.quduwx.net/book/info/1/300.html">真实书名丙</a></td>
            <td><a href="http://www.quduwx.net/html/1/300/3001.html">第12章 开始</a></td>
          </tr>
        </table>
        """
        let m23MisHitURL = "data:text/html;base64,"
            + Data(m23MisHitHTML.utf8).base64EncodedString()
        let m23MisHitRaw: [String: Any] = [
            "bookSourceName": "误命中列表源",
            "bookSourceUrl": "http://www.quduwx.net",
            "bookSourceType": 0,
            "enabled": true,
            "ruleExplore": [
                "bookList": "@css:.grid tr",
                "name": "@css:td:nth-of-type(2) > a:nth-of-type(1)@text",
                "bookUrl": "@css:td:nth-of-type(2) > a:nth-of-type(1)@href"
            ]
        ]
        let m23MisHitSource = BookSource(
            id: UUID(), name: "误命中列表源", group: "",
            sourceURL: "http://www.quduwx.net", type: 0, enabled: true,
            enabledExplore: true, exploreURL: "", searchURL: "",
            header: "", comment: "", weight: 0, lastUpdateTime: 0,
            importedAt: Date(), collectionName: nil,
            rawJSON: try! JSONSerialization.data(withJSONObject: m23MisHitRaw))
        let m23MisHitBooks = (try? await BookSourceService.shared.books(
            in: BookSourceCategory(name: "VIP作品", url: m23MisHitURL),
            source: m23MisHitSource, page: 1, forceRefresh: true)) ?? []
        check("M23 误命中列表改用真实书名",
              m23MisHitBooks.map(\.name).joined(separator: ","),
              "真实书名甲,真实书名乙,真实书名丙")
        check("M23 误命中列表改用详情地址",
              m23MisHitBooks.first?.bookURL ?? "",
              "http://www.quduwx.net/book/info/1/100.html")

        print("M23 方括号索引与 Jsoup Elements")
        let m23IndexDoc = HTMLDocument.parse("""
        <div class="row">行一</div>
        <div class="row">行二</div>
        <div class="book_other">作者：甲</div>
        <div class="book_other">状态：连载</div>
        <a href="/x">链接甲</a><a href="/y">链接乙</a>
        <ul><li>一</li><li>二</li><li>三</li><li>四</li></ul>
        <div class="intro">直接文本<span>子元素</span></div>
        """)
        check("M23 .row[-1] 取末项",
              m23IndexDoc.select(".row[-1]").first?.jsoupText ?? "", "行二")
        check("M23 .book_other[1] 取第二项",
              m23IndexDoc.select(".book_other[1]").first?.jsoupText ?? "", "状态：连载")
        check("M23 a[0] 取首个链接",
              m23IndexDoc.select("a[0]@href").first?.textContent ?? "", "/x")
        check("M23 排除索引后尾点兼容",
              "\(m23IndexDoc.select("tag.li.!0:1:-1").count)", "1")
        check("M23 oweText 别名",
              m23IndexDoc.select(".intro@oweText").first?.textContent ?? "", "直接文本")

        let m23EqScript = """
        var root = org.jsoup.Jsoup.parse('<div class="row">甲</div><div class="row">乙</div><div class="row">丙</div>');
        var one = root.select('.row').eq(2);
        var names = [];
        for (var key in one) { names.push(String(one[key].text())); }
        names.push(String(root.select('.row').eq(-1).first().text()));
        names.join('|');
        """
        check("M23 Jsoup Elements.eq 与 for-in",
              LegadoJavaScriptEngine.shared.evaluate(m23EqScript, result: "",
                                                     context: m23Ctx).first ?? "",
              "丙|丙")

        print("M23 :regex 伪类与属性缺失")
        let m23RegexDoc = HTMLDocument.parse("""
        <a href="/">首页</a>
        <ul>
          <li><a href="/xiandaidushi/38387.html" title="咬合 - 鸭九九ya"><span class="list-class-name-1">[现代都市] </span>咬合<span class="list-author-1">作者：鸭九九ya</span></a></li>
        </ul>
        <h1>咬合</h1>
        <td class="info_text">时间：2026-12-23 15:10:01&nbsp;&nbsp;状态：完结&nbsp;&nbsp;作者：鸭九九ya</td>
        <select name="titleselect">
          <option value="/xiandaidushi/38387_0.html" selected>咬合</option>
          <option value="/xiandaidushi/38387_1.html">咬合(2)</option>
        </select>
        """)
        let m23RegexCtx = LegadoRuleContext(
            source: m23Src, baseURL: URL(string: "https://www.blxsw.cc/xiandaidushi/"))
        let m23ListItem = m23RegexDoc.select("ul > li")
        check("M23 导航链接缺属性返回空",
              LegadoRuleEngine.value("a@title", in: m23RegexDoc.select("a[href='/']"),
                                     context: m23RegexCtx),
              "")
        check("M23 :regex 选择器段取状态",
              LegadoRuleEngine.value(#"td.info_text:regex('状态：(.*?)')@text"#,
                                     in: m23RegexDoc, context: m23RegexCtx),
              "完结")
        check("M23 :regex 终止符后取作者",
              LegadoRuleEngine.value(#"span.list-author-1@text:regex('作者：(.*?)')"#,
                                     in: m23ListItem, context: m23RegexCtx),
              "鸭九九ya")
        check("M23 select option 目录数量",
              "\(m23RegexDoc.select("select option").count)", "2")
        check("M23 目录地址取 value",
              LegadoRuleEngine.value("@value", in: m23RegexDoc.select("select option"),
                                     context: m23RegexCtx),
              "/xiandaidushi/38387_0.html\n/xiandaidushi/38387_1.html")
        check("M23 目录名取 option 文本",
              LegadoRuleEngine.value("@text", in: m23RegexDoc.select("select option"),
                                     context: m23RegexCtx),
              "咬合\n咬合(2)")

        print("M23 JSON 列表、变量与多规则")
        let m23ListJSON = #"{"data":{"list":[{"id":1,"title":"甲"},{"id":2,"title":"乙"}]}}"#
        let m23ListDoc = HTMLDocument.parse(m23ListJSON)
        let m23ListValues = LegadoRuleEngine.values("$.data.list.*", in: m23ListDoc,
                                                    context: m23Ctx, text: m23ListJSON)
        check("M23 JSONPath .* 通配", "\(m23ListValues.count)", "2")
        check("M23 @JSon 前缀不区分大小写",
              BookSourceService.normalizedJSONPath("@JSon:$.data.*"),
              "$.data.*")
        let m23ArrayJSON = #"{"data":{"current_chapter":{"chapter_img_list":["https://a/1.jpg","https://a/2.jpg"]}}}"#
        let m23ArrayDoc = HTMLDocument.parse(m23ArrayJSON)
        let m23ArrayRule = #"$.data.current_chapter.chapter_img_list@js:result.split("\n").map(x=>'<img src="'+x+'">').join("\n")"#
        check("M23 JSONPath 数组逐行传入 JS",
              LegadoRuleEngine.value(m23ArrayRule, in: m23ArrayDoc,
                                     context: m23Ctx, text: m23ArrayJSON),
              "<img src=\"https://a/1.jpg\">\n<img src=\"https://a/2.jpg\">")

        let m23JSONChapterBase = URL(string: "https://m23.example/")!
        let m23JSONPutSource = m23Source("JSON 变量源", url: "https://m23-json-put.example")
        let m23JSONPutCtx = LegadoRuleContext(
            source: m23JSONPutSource,
            baseURL: URL(string: m23JSONPutSource.sourceURL),
            book: ["bookUrl": "https://m23-json-put.example/book/42"])
        let m23JSONPutChapter = BookSourceService.shared.makeChapter(
            fromJSON: ["title": "妖神记", "comic_id": "42"],
            nameRule: "$.title@put:{bid:$.comic_id}",
            urlRule: "https://m23-json-put.example/ch?comic_id=@get:{bid}",
            context: m23JSONPutCtx,
            base: m23JSONChapterBase)
        check("M23 JSON 字段 @put 主规则", m23JSONPutChapter?.name ?? "", "妖神记")
        check("M23 JSON 字段 @put 写入书籍变量",
              BookSourceVariableStore.shared.bookVariable(
                "bid", for: m23JSONPutSource.sourceURL,
                bookKey: "https://m23-json-put.example/book/42") ?? "",
              "42")
        check("M23 内联 @get 展开",
              m23JSONPutChapter?.url ?? "",
              "https://m23-json-put.example/ch?comic_id=42")

        let m23JSONFallback = BookSourceService.shared.makeChapter(
            fromJSON: ["attributes": ["intro": "备用"]],
            nameRule: "$.attributes.title||$.attributes.intro",
            urlRule: "https://m23.example/ch/1",
            context: m23Ctx,
            base: m23JSONChapterBase)
        check("M23 JSON 字段 || 回退", m23JSONFallback?.name ?? "", "备用")
        let m23JSONMerge = BookSourceService.shared.makeChapter(
            fromJSON: ["attributes": ["title": "甲", "intro": "乙"]],
            nameRule: "$.attributes.title&&$.attributes.intro",
            urlRule: "https://m23.example/ch/2",
            context: m23Ctx,
            base: m23JSONChapterBase)
        check("M23 JSON 字段 && 合并", m23JSONMerge?.name ?? "", "甲\n乙")
        let m23JSONCase = BookSourceService.shared.makeChapter(
            fromJSON: ["attributes": ["title": "新人漫画"]],
            nameRule: "@JSon:$.attributes.title",
            urlRule: "https://m23.example/ch/3",
            context: m23Ctx,
            base: m23JSONChapterBase)
        check("M23 JSON 字段 @JSon 取值", m23JSONCase?.name ?? "", "新人漫画")

        let m23PerBookPayload = #"{"data":{"list":[{"comic_id":"11","title":"甲"},{"comic_id":"22","title":"乙"}]}}"#
        let m23PerBookURL = "data:application/json;base64,"
            + Data(m23PerBookPayload.utf8).base64EncodedString()
        let m23PerBookSourceURL = "https://m23-perbook-\(UUID().uuidString).example"
        let m23PerBookRaw: [String: Any] = [
            "bookSourceName": "列表变量隔离",
            "bookSourceUrl": m23PerBookSourceURL,
            "bookSourceType": 2,
            "enabled": true,
            "ruleExplore": [
                "bookList": "$.data.list.*",
                "name": "@js:java.put('comic_id', result.comic_id); result.title",
                "bookUrl": "\(m23PerBookSourceURL)/book/{{$.comic_id}}"
            ]
        ]
        let m23PerBookSource = BookSource(
            id: UUID(), name: "列表变量隔离", group: "",
            sourceURL: m23PerBookSourceURL, type: 2, enabled: true,
            enabledExplore: true, exploreURL: "", searchURL: "",
            header: "", comment: "", weight: 0, lastUpdateTime: 0,
            importedAt: Date(), collectionName: nil,
            rawJSON: try! JSONSerialization.data(withJSONObject: m23PerBookRaw))
        let m23PerBookBooks = (try? await BookSourceService.shared.books(
            in: BookSourceCategory(name: "全部", url: m23PerBookURL),
            source: m23PerBookSource, page: 1, forceRefresh: true)) ?? []
        check("M23 列表 JSON 通配建书", "\(m23PerBookBooks.count)", "2")
        check("M23 列表项 @put 写入第一本书",
              BookSourceVariableStore.shared.bookVariable(
                "comic_id", for: m23PerBookSourceURL,
                bookKey: "\(m23PerBookSourceURL)/book/11") ?? "",
              "11")
        check("M23 列表项 @put 写入第二本书",
              BookSourceVariableStore.shared.bookVariable(
                "comic_id", for: m23PerBookSourceURL,
                bookKey: "\(m23PerBookSourceURL)/book/22") ?? "",
              "22")
    }
}
