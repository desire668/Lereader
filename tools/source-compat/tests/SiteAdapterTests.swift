import Foundation
import SwiftData
import CryptoKit
import JavaScriptCore
import CoreFoundation

extension UnitTests {
    @MainActor
    static func runSiteAdapterTests() async {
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

    }
}
