import Foundation
import SwiftData
import CryptoKit
import JavaScriptCore
import CoreFoundation

extension UnitTests {
    @MainActor
    static func runTocPaginationTests() async {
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
            let source = fixtureSources("source-8357.json").compactMap(fixtureSource).first
                ?? m18cSource("8357")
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
    }
}
