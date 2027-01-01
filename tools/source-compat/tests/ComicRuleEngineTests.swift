import Foundation
import SwiftData
import CryptoKit
import JavaScriptCore
import CoreFoundation

extension UnitTests {
    @MainActor
    static func runComicRuleEngineTests() async {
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
        check("图片 400 可换无 Referer 头重试",
              "\(ComicImageRequestPolicy.shouldTryFallbackHeaders(statusCode: 400))", "true")
        check("图片 403 可换无 Referer 头重试",
              "\(ComicImageRequestPolicy.shouldTryFallbackHeaders(statusCode: 403))", "true")
        check("图片 404 不换头重试",
              "\(ComicImageRequestPolicy.shouldTryFallbackHeaders(statusCode: 404))", "false")
        let expiredSignedImage = ComicImageRequestPolicy.hasExpiredSignedURL(
            ["https://cdn.example/1.jpg?auth_key=1600000000-0-0-abc"],
            now: Date(timeIntervalSince1970: 1_700_000_000))
        let freshSignedImage = ComicImageRequestPolicy.hasExpiredSignedURL(
            ["https://cdn.example/1.jpg?auth_key=1800000000-0-0-abc"],
            now: Date(timeIntervalSince1970: 1_700_000_000))
        let relativeExpiry = ComicImageRequestPolicy.hasExpiredSignedURL(
            ["https://cdn.example/1.jpg?expires=3600"],
            now: Date(timeIntervalSince1970: 1_700_000_000))
        check("图片过期 auth_key 可识别", "\(expiredSignedImage)", "true")
        check("图片未过期 auth_key 不误判", "\(freshSignedImage)", "false")
        check("相对过期参数不误判", "\(relativeExpiry)", "false")
        let refreshedChapterURL = ComicImageRequestPolicy.cacheBustedURL(
            "https://site.example/chapter?comic_id=1",
            now: Date(timeIntervalSince1970: 1_700_000_000)) ?? ""
        check("章节地址追加 cache-buster",
              refreshedChapterURL.contains("comic_id=1") && refreshedChapterURL.contains("_=1700000000000")
                ? "true" : refreshedChapterURL,
              "true")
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

        print("开心看漫画规则回归")
        let kxRaw: [String: Any] = [
            "bookSourceName": "开心看漫画",
            "bookSourceGroup": "漫画",
            "bookSourceType": 2,
            "bookSourceUrl": "https://kxmanhua.com",
            "enabled": true,
            "enabledExplore": true,
            "exploreUrl": """
            全部漫画::https://kxmanhua.com/manga/library?type=0&complete=1&page={{page}}&orderby=1
            排行::https://kxmanhua.com/manga/rank
            """,
            "searchUrl": "https://kxmanhua.com/manga/search?keyword={{key}}&page={{page}}",
            "header": """
            @js:
            JSON.stringify({
            "User-Agent": "Mozilla/5.0 (Linux; Android 10)",
            "Referer": "https://kxmanhua.com/"
            })
            """,
            "ruleExplore": [
                "bookList": "class.product__item||class.product__sidebar__view__item",
                "bookUrl": "@tag.p@tag.a@href||class.product__item__text@tag.h6@tag.a@href",
                "coverUrl": "class.product__item__pic@data-setbg||@data-setbg",
                "kind": "class.epgreen@text||class.ep@text",
                "name": "class.product__item__text@tag.h6@tag.a@text||@tag.p@tag.a@text"
            ],
            "ruleSearch": [
                "bookList": "class.product__item",
                "bookUrl": "class.product__item__text@tag.h6@tag.a@href##^##https://kxmanhua.com",
                "coverUrl": "class.product__item__pic@data-setbg",
                "kind": "class.epgreen@text||class.ep@text",
                "name": "class.product__item__text@tag.h6@tag.a@text"
            ],
            "ruleBookInfo": [
                "author": #"class.anime__details__title@tag.span.0@text##作者：\s*##"#,
                "coverUrl": "class.anime__details__pic@data-setbg",
                "intro": "class.anime__details__text@tag.p.1@text",
                "kind": "class.anime__details__widget@tag.li.0@tag.a@text",
                "name": "class.anime__details__title@tag.h3@text"
            ],
            "ruleToc": [
                "chapterList": "-class.chapter_list@tag.a",
                "chapterName": "@text",
                "chapterUrl": "@href##^##https://kxmanhua.com"
            ],
            "ruleContent": [
                "content": "class.blog__details__content@tag.img@html\n"
            ]
        ]
        let kxRawData = try! JSONSerialization.data(withJSONObject: kxRaw)
        let kxSource = BookSource(
            id: UUID(), name: "开心看漫画", group: "漫画",
            sourceURL: "https://kxmanhua.com", type: 2, enabled: true,
            enabledExplore: true,
            exploreURL: kxRaw["exploreUrl"] as? String ?? "",
            searchURL: kxRaw["searchUrl"] as? String ?? "",
            header: kxRaw["header"] as? String ?? "",
            comment: "", weight: 0, lastUpdateTime: 0, importedAt: Date(),
            collectionName: nil, rawJSON: kxRawData)
        let kxExploreRule = kxSource.ruleDictionary("ruleExplore")
        let kxBookList = kxExploreRule["bookList"] ?? ""

        let kxLibraryHTML = """
        <div class="product__item">
          <div class="product__item__pic set-bg" data-setbg="https://img.example/library.jpg"></div>
          <div class="epgreen">完结</div>
          <div class="product__item__text">
            <h6><a href="/manga/100">文库漫画</a></h6>
          </div>
        </div>
        """
        let kxLibraryDoc = HTMLDocument.parse(kxLibraryHTML)
        check("开心看漫画普通列表选择器",
              "\(kxLibraryDoc.selectMerged(kxBookList).count)", "1")

        let kxRankHTML = """
        <div class="product__sidebar__view__item set-bg"
             data-setbg="https://img.example/rank.jpg">
          <div class="ep">连载</div>
          <p><a href="/manga/200">排行漫画</a></p>
        </div>
        """
        let kxRankDoc = HTMLDocument.parse(kxRankHTML)
        let kxRankNodes = kxRankDoc.selectMerged(kxBookList)
        check("开心看漫画列表回退选择器", "\(kxRankNodes.count)", "1")
        let kxRankCtx = LegadoRuleContext(
            source: kxSource, baseURL: URL(string: "https://kxmanhua.com/manga/rank"))
        check("开心看漫画排行书名",
              LegadoRuleEngine.value(kxExploreRule["name"] ?? "", in: kxRankNodes,
                                     context: kxRankCtx),
              "排行漫画")
        check("开心看漫画排行地址",
              LegadoRuleEngine.value(kxExploreRule["bookUrl"] ?? "", in: kxRankNodes,
                                     context: kxRankCtx),
              "/manga/200")
        check("开心看漫画排行封面",
              LegadoRuleEngine.value(kxExploreRule["coverUrl"] ?? "", in: kxRankNodes,
                                     context: kxRankCtx),
              "https://img.example/rank.jpg")
        check("开心看漫画排行状态",
              LegadoRuleEngine.value(kxExploreRule["kind"] ?? "", in: kxRankNodes,
                                     context: kxRankCtx),
              "连载")

        let kxSearchNode = kxLibraryDoc.select("class.product__item").first
        let kxSearchNodes = kxSearchNode.map { [$0] } ?? []
        let kxSearchRule = kxSource.ruleDictionary("ruleSearch")
        check("开心看漫画搜索地址前缀",
              LegadoRuleEngine.firstValue(kxSearchRule["bookUrl"] ?? "", in: kxSearchNodes,
                                          context: kxRankCtx),
              "https://kxmanhua.com/manga/100")

        let kxDetailHTML = """
        <html><body>
          <div class="anime__details__pic set-bg"
               data-setbg="https://img.example/detail.webp"></div>
          <div class="anime__details__text">
            <div class="anime__details__title">
              <h3>详情漫画</h3>
              <span>作者：作者乙</span>
            </div>
            <p></p>
            <p>完整作品简介</p>
          </div>
          <div class="anime__details__widget">
            <ul><li><a href="/manga/library?type=1">3D漫画</a></li></ul>
          </div>
          <div class="chapter_list">
            <a href="/manga/100/detail/300">第3话</a>
            <a href="/manga/100/detail/200">第2话</a>
            <a href="/manga/100/detail/100">第1话</a>
          </div>
        </body></html>
        """
        let kxDetailDoc = HTMLDocument.parse(kxDetailHTML)
        let kxInfoRule = kxSource.ruleDictionary("ruleBookInfo")
        let kxDetailCtx = LegadoRuleContext(
            source: kxSource, baseURL: URL(string: "https://kxmanhua.com/manga/100"))
        check("开心看漫画详情书名",
              LegadoRuleEngine.value(kxInfoRule["name"] ?? "", in: kxDetailDoc,
                                     context: kxDetailCtx),
              "详情漫画")
        check("开心看漫画详情作者",
              LegadoRuleEngine.value(kxInfoRule["author"] ?? "", in: kxDetailDoc,
                                     context: kxDetailCtx),
              "作者乙")
        check("开心看漫画详情封面",
              LegadoRuleEngine.value(kxInfoRule["coverUrl"] ?? "", in: kxDetailDoc,
                                     context: kxDetailCtx),
              "https://img.example/detail.webp")
        check("开心看漫画详情简介",
              LegadoRuleEngine.value(kxInfoRule["intro"] ?? "", in: kxDetailDoc,
                                     context: kxDetailCtx),
              "完整作品简介")
        check("开心看漫画详情分类",
              LegadoRuleEngine.value(kxInfoRule["kind"] ?? "", in: kxDetailDoc,
                                     context: kxDetailCtx),
              "3D漫画")

        let kxBase = URL(string: "https://kxmanhua.com/manga/100")!
        let kxBook = gBook("详情漫画", "", source: kxSource, path: kxBase.absoluteString)
        let kxParsed = try? await BookSourceService.shared.chapters(inHTML: kxDetailHTML,
                                                                   source: kxSource,
                                                                   book: kxBook,
                                                                   base: kxBase)
        let kxChapters = kxParsed?.chapters ?? []
        check("开心看漫画倒序目录还原", kxChapters.map(\.name).joined(separator: ","),
              "第1话,第2话,第3话")
        check("开心看漫画目录地址前缀",
              kxChapters.first?.url ?? "",
              "https://kxmanhua.com/manga/100/detail/100")

        let kxContentDoc = HTMLDocument.parse("""
        <div class="blog__details__content">
          <img src="https://img.example/chapter/0.webp" loading="lazy">
          <img src="https://img.example/chapter/1.webp" loading="lazy">
        </div>
        """)
        let kxContentRule = kxSource.ruleDictionary("ruleContent")["content"] ?? ""
        let kxContentCtx = LegadoRuleContext(
            source: kxSource,
            baseURL: URL(string: "https://kxmanhua.com/manga/100/detail/100"))
        let kxContentOutput = LegadoRuleEngine.value(kxContentRule, in: kxContentDoc,
                                                     context: kxContentCtx)
        check("开心看漫画 img@html 保留标签",
              kxContentOutput,
              "<img src=\"https://img.example/chapter/0.webp\" loading=\"lazy\"><img src=\"https://img.example/chapter/1.webp\" loading=\"lazy\">")
        let kxChapter = RemoteChapter(name: "第1话",
                                      url: "https://kxmanhua.com/manga/100/detail/100")
        let kxContent = ComicContentService.parse(
            raw: kxContentOutput, chapter: kxChapter, comicID: "100", chapterID: "100",
            siteURL: kxSource.sourceURL, pageURL: kxChapter.url)
        check("开心看漫画图片数量", "\(kxContent.content?.imageURLs.count ?? -1)", "2")
        check("开心看漫画图片顺序",
              kxContent.content?.imageURLs.joined(separator: "|") ?? "",
              "https://img.example/chapter/0.webp|https://img.example/chapter/1.webp")
    }
}
