import Foundation
import SwiftData
import CryptoKit
import JavaScriptCore
import CoreFoundation

extension UnitTests {
    @MainActor
    static func runSourceManagementTests() async {
        print("书源管理（M15-A）")


        // 无效 JSON 与缺字段必须在解析阶段就被拦下，且不影响同批其他条目。
        do {
            _ = try BookSourceParser.parse(data: Data("这不是 JSON".utf8), origin: "bad.json")
            check("无效 JSON 被拒绝", "没有报错", "应报错")
        } catch {
            checkContains("无效 JSON 给出原因", error.localizedDescription, "JSON")
        }
        do {
            _ = try BookSourceParser.parse(
                data: Data(#"[{"bookSourceUrl":"https://x.example"}]"#.utf8), origin: "broken.json")
            check("缺少 bookSourceName 被判无效", "没有报错", "应报错")
        } catch {
            checkContains("缺少 bookSourceName 给出原因", error.localizedDescription, "书源")
        }

        let mixed = try? BookSourceParser.parse(data: Data("""
        [{"bookSourceName":"可用源","bookSourceUrl":"https://ok.example"},
         {"bookSourceUrl":"https://no-name.example"}]
        """.utf8), origin: "mixed.json")
        check("无效条目不拖垮整批", "\(mixed?.sources.count ?? 0)", "2")
        check("无效条目数量可统计", "\(mixed?.sources.filter { !$0.isUsable }.count ?? 0)", "1")

        let baseline = sampleSource(name: "基线源", url: "https://base.example")
        let second = sampleSource(name: "第二源", url: "https://second.example")

        let storeDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("bs-store-\(UUID().uuidString)", isDirectory: true)
        let otherDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("bs-store-\(UUID().uuidString)", isDirectory: true)

        await MainActor.run {
            let store = BookSourceStore(directory: storeDir)

            let single = store.apply(candidates: [baseline], policy: .skip)
            check("单条导入", single.summary, "新增 1。")
            check("落库后数量", "\(store.sources.count)", "1")

            let batch = store.apply(candidates: [second, sampleSource(name: "第三源", url: "https://third.example")],
                                    policy: .skip)
            check("批量导入", batch.summary, "新增 2。")

            // 同址不同名，仍算重复：去重键以地址为准。
            let clash = sampleSource(name: "改了名的同址源", url: "https://base.example")
            let planSkip = BookSourceMaintenance.plan(candidates: [clash], existing: store.sources)
            check("同址即重复", "\(planSkip.duplicates.count)", "1")
            check("重复不进入新增", "\(planSkip.fresh.count)", "0")

            let skipOutcome = store.apply(candidates: [clash], policy: .skip)
            check("跳过重复不新增", skipOutcome.summary, "跳过重复 1。")
            check("跳过重复不改原书源", store.source(id: baseline.id)?.name ?? "", "基线源")

            let originalID = baseline.id
            let overwriteOutcome = store.apply(candidates: [clash], policy: .overwrite)
            check("覆盖重复计数", overwriteOutcome.summary, "覆盖 1。")
            check("覆盖保留书源标识", "\(store.source(id: originalID) != nil)", "true")
            check("覆盖更新名称", store.source(id: originalID)?.name ?? "", "改了名的同址源")
            check("覆盖不增加数量", "\(store.sources.count)", "3")

            // 启用状态需要真正影响候选集合。
            store.setEnabled(false, for: originalID)
            check("停用后不在启用集合", "\(store.discoverableSources.contains { $0.id == originalID })", "false")
            let disabledSource = store.source(id: originalID)
            check("停用源不进搜索候选",
                  "\(disabledSource.map { BookSourceMaintenance.canSearch($0) } ?? true)", "false")
            store.setEnabled(true, for: originalID)
            check("重新启用回到候选", "\(store.discoverableSources.contains { $0.id == originalID })", "true")

            // 编辑校验：重名地址必须拒绝，纯校验不能改动数据。
            let beforeJSON = store.source(id: originalID)?.rawJSON
            let clashError = BookSourceMaintenance.editValidation(name: "另一源改名",
                                                                 url: "https://second.example",
                                                                 existing: store.sources,
                                                                 originalID: originalID)
            check("编辑撞地址被拒绝", clashError == nil ? "nil" : "有原因", "有原因")
            check("编辑校验不改原数据",
                  "\(store.source(id: originalID)?.rawJSON == beforeJSON)", "true")
            let legalEdit = BookSourceMaintenance.editValidation(name: "合法名",
                                                                 url: "https://base.example/2",
                                                                 existing: store.sources,
                                                                 originalID: originalID)
            check("合法编辑通过校验", legalEdit == nil ? "nil" : legalEdit!, "nil")

            // 更换域名迁移：规则、地址、请求头与 rawJSON 中的旧域名一起替换，
            // 相似域名与无关内容不受影响。
            do {
                let oldURL = "https://www.old.example"
                let newURL = "https://www.new.example"
                let object: [String: Any] = [
                    "bookSourceName": "换域名源",
                    "bookSourceUrl": oldURL,
                    "bookSourceType": 0,
                    "exploreUrl": "分类::https://www.old.example/list/{{page}}",
                    "searchUrl": "https://old.example/search?q={{key}}",
                    "header": "{\"Referer\":\"https://www.old.example/\"}",
                    "loginUrl": "https://old.example/login",
                    "ruleSearch": ["bookList": "https://img.old.example/list", "name": "tag.a@text"],
                    "ruleContent": ["content": "tag.div@text"],
                    "bookSourceComment": "旧域名 https://www.old.example 与 notold.example"
                ]
                let raw = try! JSONSerialization.data(withJSONObject: object)
                let source = BookSource(id: UUID(), name: "换域名源", group: "", sourceURL: oldURL,
                                        type: 0, enabled: true, enabledExplore: true,
                                        exploreURL: object["exploreUrl"] as! String,
                                        searchURL: object["searchUrl"] as! String,
                                        header: object["header"] as! String, comment: "",
                                        weight: 0, lastUpdateTime: 0, importedAt: Date(),
                                        collectionName: nil, rawJSON: raw)
                let migrated = BookSourceMaintenance.migratedSource(source, toURL: newURL)
                check("换域名：地址更新", migrated.sourceURL, newURL)
                check("换域名：发现地址替换",
                      migrated.exploreURL, "分类::https://www.new.example/list/{{page}}")
                check("换域名：搜索地址替换",
                      migrated.searchURL, "https://new.example/search?q={{key}}")
                check("换域名：请求头替换",
                      migrated.header, "{\"Referer\":\"https://www.new.example/\"}")
                let json = migrated.jsonObject
                check("换域名：rawJSON 地址同步", json["bookSourceUrl"] as? String ?? "", newURL)
                check("换域名：登录地址替换",
                      json["loginUrl"] as? String ?? "", "https://new.example/login")
                let searchRule = json["ruleSearch"] as? [String: Any]
                check("换域名：规则里子域名替换",
                      searchRule?["bookList"] as? String ?? "", "https://img.new.example/list")
                checkContains("换域名：相似域名不误伤",
                              json["bookSourceComment"] as? String ?? "", "notold.example")
                check("换域名：注释旧域名也迁移",
                      (json["bookSourceComment"] as? String ?? "").contains("https://www.new.example") ? "yes" : "no",
                      "yes")

                let transform = BookSourceMaintenance.domainReplacer(from: oldURL, to: newURL)
                let variableDir = FileManager.default.temporaryDirectory
                    .appendingPathComponent("booksource-domain-vars-\(UUID().uuidString)", isDirectory: true)
                try? FileManager.default.createDirectory(at: variableDir, withIntermediateDirectories: true)
                let variables = BookSourceVariableStore(directory: variableDir)
                variables.setVariable("https://old.example/api", key: "api", for: oldURL)
                variables.migrateScope(from: oldURL, to: newURL, transformValue: transform)
                check("换域名：变量迁移并替换值",
                      variables.variable("api", for: newURL) ?? "",
                      "https://new.example/api")
                check("换域名：旧变量作用域清空",
                      variables.variable("api", for: oldURL) ?? "nil", "nil")
                try? FileManager.default.removeItem(at: variableDir)

                let cookieDir = FileManager.default.temporaryDirectory
                    .appendingPathComponent("booksource-domain-cookies-\(UUID().uuidString)", isDirectory: true)
                let cookies = BookSourceCookieStore(directory: cookieDir)
                let now = Date(timeIntervalSince1970: 1_800_000_000)
                cookies.store([WebCookie(name: "sid", value: "token", domain: "old.example",
                                         path: "/", expires: now.addingTimeInterval(3600),
                                         hostOnly: false)],
                              scope: oldURL, now: now)
                cookies.migrateScope(from: oldURL, to: newURL,
                                     rewritingDomain: transform, now: now)
                let newCookieURL = URL(string: "https://www.new.example/book")!
                check("换域名：Cookie 迁移到新作用域",
                      cookies.cookieHeader(for: newCookieURL, scope: newURL, now: now), "sid=token")
                check("换域名：旧 Cookie 作用域清空",
                      cookies.cookieHeader(for: URL(string: "https://www.old.example/book")!,
                                           scope: oldURL, now: now), "")
                try? FileManager.default.removeItem(at: cookieDir)
            }

            var edited = store.source(id: originalID)!
            let oldURL = edited.sourceURL
            edited.name = "编辑后的源"
            edited.sourceURL = "https://base.example/2"
            store.update(edited)
            check("编辑保存生效", store.source(id: originalID)?.name ?? "", "编辑后的源")
            check("编辑后地址更新", store.source(id: originalID)?.sourceURL ?? "", "https://base.example/2")

            // 旧地址的书架链接必须靠 URL 兜底找不到时给出「书源已删除」，新地址能找到。
            let staleLink = RemoteBookLink(sourceID: UUID(), sourceURL: oldURL,
                                           sourceName: "基线源", bookURL: "https://base.example/book/1",
                                           bookName: "书")
            check("旧地址失效可识别", staleLink.source(in: store.sources) == nil ? "nil" : "found", "nil")
            let freshLink = RemoteBookLink(sourceID: UUID(), sourceURL: "https://base.example/2",
                                           sourceName: "编辑后的源", bookURL: "https://base.example/book/1",
                                           bookName: "书")
            check("改了 ID 也能按地址找回", freshLink.source(in: store.sources)?.name ?? "", "编辑后的源")
            let lostKey = "https://x#第3章"
            let lostIndex = ChapterLocator.index(preferredKey: lostKey, storedIndex: 0, chapterKeys: [lostKey])
            check("失联书源保留章节进度键", "\(lostIndex)", "0")

            // 变量按书源隔离，删除只清自己的。
            let currentURL = store.source(id: originalID)?.sourceURL ?? baseline.sourceURL
            BookSourceVariableStore.shared.setVariable("token-A", key: "token", for: currentURL)
            BookSourceVariableStore.shared.setVariable("token-B", key: "token", for: second.sourceURL)
            store.delete(id: originalID)
            check("删除书源", "\(store.sources.contains { $0.id == originalID })", "false")
            check("删除清理本书源变量",
                  BookSourceVariableStore.shared.variable("token", for: currentURL) ?? "nil", "nil")
            check("删除不动其他书源变量",
                  BookSourceVariableStore.shared.variable("token", for: second.sourceURL) ?? "", "token-B")
            check("删除后其余书源仍在", "\(store.sources.count)", "2")

            // 导出：完整保留规则与 JS，且不写运行期变量。
            let exportTargets = store.sources
            let data = (try? BookSourceMaintenance.exportData(sources: exportTargets)) ?? Data()
            let text = String(data: data, encoding: .utf8) ?? ""
            checkContains("导出包含搜索规则", text, "bookList")
            checkContains("导出包含 JS", text, "function sign")
            checkContains("导出包含请求头", text, "UA-Test")
            check("导出不含运行期变量", text.contains("token-B") ? "含" : "不含", "不含")
            let exported = try? BookSourceParser.parse(data: data, origin: "export.json")
            check("导出可重新导入", "\(exported?.sources.filter(\.isUsable).count ?? 0)", "2")
            check("单条导出文件名",
                  BookSourceMaintenance.exportFilename(sources: [store.sources[0]]).hasSuffix(".json") ? "ok" : "bad",
                  "ok")

            // 删除提示必须说明书架书籍与进度保留。
            let message = BookSourceMaintenance.deletionMessage(for: second, remoteBookCount: 2)
            checkContains("删除提示说明书籍保留", message, "书架里有 2 本")
            checkContains("删除提示说明进度不变", message, "阅读进度不变")

            // 能力概览：只有 searchUrl、没有 ruleSearch 也算可搜索。
            let urlOnly = sampleSource(name: "仅地址源", url: "https://url-only.example")
            check("有 searchUrl 即可搜索",
                  "\(BookSourceMaintenance.canSearch(urlOnly))", "true")
            let noSearchRaw = (try? JSONSerialization.data(withJSONObject:
                ["bookSourceName": "无搜索", "bookSourceUrl": "https://none.example"])) ?? Data()
            let noSearch = BookSource(id: UUID(), name: "无搜索", group: "", sourceURL: "https://none.example",
                                      type: 0, enabled: true, enabledExplore: false, exploreURL: "",
                                      searchURL: "", header: "", comment: "", weight: 0, lastUpdateTime: 0,
                                      importedAt: Date(), collectionName: nil, rawJSON: noSearchRaw)
            check("无搜索规则不参与搜索",
                  "\(BookSourceMaintenance.canSearch(noSearch))", "false")
            check("详情/目录/正文能力识别",
                  "\(BookSourceMaintenance.capabilities(of: urlOnly).hasBookInfo)"
                  + "\(BookSourceMaintenance.capabilities(of: urlOnly).hasToc)"
                  + "\(BookSourceMaintenance.capabilities(of: urlOnly).hasContent)", "truetruetrue")

            // 换一个实例读同一个目录，验证启用状态真的落盘。
            store.flush()
            let reloaded = BookSourceStore(directory: storeDir)
            let reloadedSecond = reloaded.sources.first { $0.sourceURL == "https://second.example" }
            check("换实例仍读到书源", "\(reloaded.sources.count)", "2")
            check("启用状态持久化", "\(reloadedSecond?.enabled ?? false)", "true")
        }

        try? FileManager.default.removeItem(at: storeDir)
        try? FileManager.default.removeItem(at: otherDir)


        print("多书源搜索（M15-B）")

        func makeBook(_ name: String, author: String, url: String,
                      source: BookSource, intro: String = "") -> RemoteBook {
            RemoteBook(sourceID: source.id, name: name, author: author, kind: "",
                       intro: intro, coverURL: "", bookURL: url, lastChapter: "")
        }

        let searchA = sampleSource(name: "搜索源A", url: "https://search-a.example")
        let searchB = sampleSource(name: "搜索源B", url: "https://search-b.example")
        let noRuleRaw = (try? JSONSerialization.data(withJSONObject:
            ["bookSourceName": "无搜索源", "bookSourceUrl": "https://search-none.example"])) ?? Data()
        let noRule = BookSource(id: UUID(), name: "无搜索源", group: "",
                                sourceURL: "https://search-none.example", type: 0,
                                enabled: true, enabledExplore: false, exploreURL: "",
                                searchURL: "", header: "", comment: "", weight: 0,
                                lastUpdateTime: 0, importedAt: Date(),
                                collectionName: nil, rawJSON: noRuleRaw)
        var disabled = sampleSource(name: "停用源", url: "https://search-off.example")
        disabled.enabled = false

        // 候选筛选：停用、无搜索规则都不参与。
        let candidates = MultiSourceSearchEngine.candidates(from: [searchA, disabled, noRule])
        check("候选只含启用且可搜索的书源", "\(candidates.count)", "1")
        check("候选保留启用书源", candidates.first?.name ?? "", "搜索源A")

        // 并发上限：5 个书源、上限 2，峰值不能超过 2。
        let tracker = SearchConcurrencyTracker()
        let many = (1...5).map { sampleSource(name: "并发源\($0)", url: "https://concurrent-\($0).example") }
        let concurrentSummary = await MultiSourceSearchEngine.run(
            keyword: "测试",
            sources: many,
            maxConcurrent: 2,
            searcher: { source, _ in
                await tracker.begin()
                try? await Task.sleep(nanoseconds: 60_000_000)
                await tracker.end()
                return [RemoteBook(sourceID: source.id, name: "结果", author: "作者",
                                   kind: "", intro: "", coverURL: "",
                                   bookURL: "https://concurrent.example/book/1", lastChapter: "")]
            })
        let peak = await tracker.peak
        check("五源全部执行", "\(concurrentSummary.results.count)", "5")
        check("并发峰值不超过上限", peak <= 2 ? "ok" : "峰值 \(peak)", "ok")

        // 单源失败隔离：一个 DNS 失败，其余照常返回。
        let isolated = await MultiSourceSearchEngine.run(
            keyword: "失败隔离",
            sources: [searchA, searchB],
            maxConcurrent: 2,
            searcher: { source, _ in
                if source.id == searchA.id { throw URLError(.cannotFindHost) }
                return [RemoteBook(sourceID: source.id, name: "正常结果", author: "作者",
                                   kind: "", intro: "", coverURL: "",
                                   bookURL: "https://search-b.example/book/1", lastChapter: "")]
            })
        check("失败不影响其他书源", "\(isolated.succeeded)/\(isolated.failed)", "1/1")
        let dnsFailure = isolated.results.first { $0.sourceURL == searchA.sourceURL }?.failure
        check("DNS 失败单独归因", dnsFailure?.label ?? "", "域名解析失败")

        // 空结果与规则失败不能混为一谈。
        let emptyRun = await MultiSourceSearchEngine.run(
            keyword: "空",
            sources: [searchA, searchB],
            searcher: { source, _ in
                if source.id == searchA.id { throw BookSourceServiceError.emptyResult }
                throw BookSourceServiceError.ruleFailed("bookList 为空")
            })
        let emptyLabel = emptyRun.results.first { $0.sourceURL == searchA.sourceURL }?.failure?.label ?? ""
        let ruleLabel = emptyRun.results.first { $0.sourceURL == searchB.sourceURL }?.failure?.label ?? ""
        check("空结果归因为「没有搜索结果」", emptyLabel, "没有搜索结果")
        check("规则失败单独归因", ruleLabel, "搜索规则执行失败")
        check("全部失败可识别", "\(emptyRun.allFailed)", "true")

        // 取消：父任务取消后应尽快返回，未完成的书源计为取消。
        let slowSources = (1...4).map { sampleSource(name: "慢源\($0)", url: "https://slow-\($0).example") }
        let cancelTask = Task {
            await MultiSourceSearchEngine.run(
                keyword: "取消",
                sources: slowSources,
                maxConcurrent: 4,
                searcher: { source, _ in
                    try await Task.sleep(nanoseconds: 2_000_000_000)
                    return [RemoteBook(sourceID: source.id, name: "迟到结果", author: "",
                                       kind: "", intro: "", coverURL: "",
                                       bookURL: "https://slow.example/1", lastChapter: "")]
                })
        }
        try? await Task.sleep(nanoseconds: 80_000_000)
        let cancelStart = Date()
        cancelTask.cancel()
        let cancelledSummary = await cancelTask.value
        let cancelCost = Date().timeIntervalSince(cancelStart)
        check("取消后快速返回", cancelCost < 1.5 ? "ok" : "耗时 \(cancelCost)", "ok")
        check("取消有记录", cancelledSummary.cancelled > 0 ? "有" : "无", "有")

        // 去重：只看「同一书源 + 同一书籍地址」。
        let resultA = RemoteSearchSourceResult(
            sourceID: searchA.id, sourceURL: searchA.sourceURL, sourceName: searchA.name,
            hits: [makeBook("同名书", author: "作者甲", url: "https://a.example/1", source: searchA),
                   makeBook("同名书", author: "作者甲", url: "https://a.example/1", source: searchA),
                   makeBook("同名书", author: "作者乙", url: "https://a.example/2", source: searchA),
                   makeBook("另一本书", author: "作者甲", url: "https://a.example/3", source: searchA)],
            failure: nil, errorText: nil, duration: 0.1)
        let resultB = RemoteSearchSourceResult(
            sourceID: searchB.id, sourceURL: searchB.sourceURL, sourceName: searchB.name,
            hits: [makeBook("同名书", author: "作者甲", url: "https://b.example/1", source: searchB)],
            failure: nil, errorText: nil, duration: 0.2)
        let mergedHits = MultiSourceSearchEngine.hits(from: [resultA, resultB])
        check("同源同址去重", "\(mergedHits.count)", "4")
        check("不同来源同名书各自保留",
              "\(mergedHits.filter { $0.book.name == "同名书" && $0.book.author == "作者甲" }.count)", "2")
        check("同名不同作者不合并",
              "\(mergedHits.filter { $0.book.author == "作者乙" }.count)", "1")
        check("同作者不同作品不合并",
              "\(mergedHits.filter { $0.book.author == "作者甲" }.count)", "3")
        check("结果保留来源名称",
              mergedHits.first { $0.sourceURL == searchB.sourceURL }?.sourceName ?? "", "搜索源B")
        check("结果 ID 带来源",
              mergedHits.first?.id.hasPrefix("https://search-a.example#") ?? false ? "ok" : "bad", "ok")

        // 详情请求必须沿用结果携带的来源与请求对象。
        var specBook = makeBook("POST 书", author: "作者", url: "https://a.example/api/book", source: searchA)
        specBook.requestSpec = LegadoRequestSpec(url: "https://a.example/api/book",
                                                 method: "POST",
                                                 body: #"{"id":42}"#,
                                                 headers: ["X-Token": "t"])
        let specHit = RemoteSearchHit(book: specBook, sourceID: searchA.id,
                                      sourceURL: searchA.sourceURL, sourceName: searchA.name)
        let specLink = RemoteBookLink(book: specHit.book, source: searchA)
        check("详情链接保留来源地址", specLink.sourceURL, "https://search-a.example")
        check("详情链接保留书籍地址", specLink.bookURL, "https://a.example/api/book")
        check("requestSpec 方法传递", specLink.requestSpec?.method ?? "", "POST")
        check("requestSpec body 传递", specLink.requestSpec?.body ?? "", #"{"id":42}"#)
        check("requestSpec headers 传递", specLink.requestSpec?.headers["X-Token"] ?? "", "t")
        check("来源可按 ID 找回", specLink.source(in: [searchA, searchB])?.name ?? "", "搜索源A")

        // 入架去重键：同源同书相同，不同来源同名书不同。
        let linkA1 = RemoteBookLink(book: makeBook("同名书", author: "作者甲",
                                                   url: "https://shared.example/book/1", source: searchA),
                                    source: searchA)
        let linkARepeat = RemoteBookLink(book: makeBook("同名书", author: "作者甲",
                                                        url: "https://shared.example/book/1", source: searchA),
                                         source: searchA)
        let linkBOther = RemoteBookLink(book: makeBook("同名书", author: "作者甲",
                                                       url: "https://shared.example/book/1", source: searchB),
                                        source: searchB)
        check("同源同书入架键相同",
              linkA1.shelfKey == linkARepeat.shelfKey ? "same" : "diff", "same")
        check("不同来源入架键不同",
              linkA1.shelfKey == linkBOther.shelfKey ? "same" : "diff", "diff")

        // 竞态：慢搜索未完成时发起新搜索，旧结果不能覆盖新结果。
        let vm = await MainActor.run {
            MultiSourceSearchViewModel(searcher: { source, keyword in
                let slow = keyword == "慢"
                try await Task.sleep(nanoseconds: slow ? 400_000_000 : 40_000_000)
                return [RemoteBook(sourceID: source.id, name: "结果-" + keyword, author: "作者",
                                   kind: "", intro: "", coverURL: "",
                                   bookURL: "https://race.example/" + keyword, lastChapter: "")]
            }, maxConcurrent: { 2 })
        }
        await MainActor.run {
            vm.keyword = "慢"
            vm.search(sources: [searchA])
        }
        try? await Task.sleep(nanoseconds: 60_000_000)
        await MainActor.run {
            vm.keyword = "快"
            vm.search(sources: [searchA])
        }
        try? await Task.sleep(nanoseconds: 700_000_000)
        let raceNames = await MainActor.run { vm.hits.map { $0.book.name } }
        check("新搜索不被旧结果覆盖", raceNames.joined(separator: "|"), "结果-快")
        let racePhase = await MainActor.run { vm.phase }
        check("竞态结束后为完成态", "\(racePhase)", "finished")

        // 取消：View 层取消后状态应停在「已取消」，不把半成品当成功。
        let cancelVM = await MainActor.run {
            MultiSourceSearchViewModel(searcher: { source, _ in
                try await Task.sleep(nanoseconds: 1_000_000_000)
                return [RemoteBook(sourceID: source.id, name: "不该出现", author: "",
                                   kind: "", intro: "", coverURL: "",
                                   bookURL: "https://cancel.example/1", lastChapter: "")]
            }, maxConcurrent: { 2 })
        }
        await MainActor.run {
            cancelVM.keyword = "取消"
            cancelVM.search(sources: [searchA, searchB])
        }
        try? await Task.sleep(nanoseconds: 80_000_000)
        await MainActor.run { cancelVM.cancel() }
        try? await Task.sleep(nanoseconds: 300_000_000)
        let cancelPhase = await MainActor.run { cancelVM.phase }
        let cancelHits = await MainActor.run { cancelVM.hits.count }
        check("取消后状态为已取消", "\(cancelPhase)", "cancelled")
        check("取消后没有伪造结果", "\(cancelHits)", "0")

    }
}
