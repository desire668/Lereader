import Foundation
import SwiftData
import CryptoKit
import JavaScriptCore
import CoreFoundation

extension UnitTests {
    @MainActor
    static func runBatchManagementTests() async {
        print("阶段 F 书源批量管理")

        func fSource(_ name: String, _ url: String, enabled: Bool = true) -> BookSource {
            let object: [String: Any] = [
                "bookSourceName": name,
                "bookSourceUrl": url,
                "searchUrl": "https://batch-search.example/q={{key}}",
                "ruleSearch": ["bookList": "//div[@class='item']", "name": "//h3/text()"],
                "ruleToc": ["chapterList": "//ul/li"],
                "ruleContent": ["content": "//div[@id='content']/text()"],
                "header": "{\"User-Agent\":\"UA-Test\"}",
                "jsLib": "function sign(input) { return input; }",
            ]
            let rawJSON = (try? JSONSerialization.data(withJSONObject: object)) ?? Data()
            return BookSource(id: UUID(), name: name, group: "批量组", sourceURL: url, type: 0,
                              enabled: enabled, enabledExplore: true, exploreURL: "",
                              searchURL: "https://batch-search.example/q={{key}}",
                              header: "", comment: "", weight: 0, lastUpdateTime: 0,
                              importedAt: Date(), collectionName: nil, rawJSON: rawJSON)
        }

        let batchDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("bs-batch-\(UUID().uuidString)", isDirectory: true)

        let batchResult = await MainActor.run { () -> (BookSourceStore, BookSource, BookSource, BookSource, BookSource) in
            let store = BookSourceStore(directory: batchDir)
            let s1 = fSource("批量一", "https://f1.example")
            let s2 = fSource("批量二", "https://f2.example", enabled: false)
            let s3 = fSource("批量三", "https://f3.example")
            let s4 = fSource("批量四", "https://f4.example")
            store.apply(candidates: [s1, s2, s3, s4], policy: .skip)
            check("批量测试前置数量", "\(store.sources.count)", "4")

            // 批量启用：混合状态里只改禁用的那条，未选中的不动。
            let enabledChanged = store.setEnabled(true, for: [s1.id, s2.id, s4.id])
            check("批量启用只改禁用项", "\(enabledChanged)", "1")
            check("批量启用生效", "\(store.source(id: s2.id)?.enabled ?? true)", "true")
            check("批量启用不影响未选中", "\(store.source(id: s3.id)?.enabled ?? false)", "true")

            // 批量禁用：未选中的保持启用。
            let disabledChanged = store.setEnabled(false, for: [s1.id, s2.id])
            check("批量禁用数量", "\(disabledChanged)", "2")
            check("批量禁用生效", "\(store.source(id: s1.id)?.enabled ?? true)", "false")
            check("批量禁用不影响未选中", "\(store.source(id: s4.id)?.enabled ?? false)", "true")

            // 批量删除：只删选中的，未选中的书源与其配置保留。
            store.delete(ids: [s1.id, s2.id])
            check("批量删除移除选中项",
                  "\(store.sources.contains { $0.id == s1.id } || store.sources.contains { $0.id == s2.id })",
                  "false")
            check("批量删除不影响未选中", "\(store.sources.count)", "2")

            // 批量导出所选：字段必须完整且能重新导入。
            let selected = store.sources.filter { $0.id == s3.id || $0.id == s4.id }
            let data = (try? BookSourceMaintenance.exportData(sources: selected)) ?? Data()
            let text = String(data: data, encoding: .utf8) ?? ""
            checkContains("批量导出保留搜索规则", text, "bookList")
            checkContains("批量导出保留目录规则", text, "chapterList")
            checkContains("批量导出保留正文规则", text, "content")
            checkContains("批量导出保留请求头", text, "UA-Test")
            checkContains("批量导出保留 jsLib", text, "function sign")
            let reimported = try? BookSourceParser.parse(data: data, origin: "batch-export.json")
            check("批量导出可重新导入",
                  "\(reimported?.sources.filter(\.isUsable).count ?? 0)", "2")

            // 重新导入后落库：原有书源按去重键跳过，不产生重复数据。
            let roundTrip = reimported?.sources.filter(\.isUsable).map { item in
                BookSource(id: UUID(), name: item.name, group: item.group, sourceURL: item.sourceURL,
                           type: item.type, enabled: item.enabled, enabledExplore: true,
                           exploreURL: "", searchURL: item.sourceURL, header: "", comment: "",
                           weight: 0, lastUpdateTime: 0, importedAt: Date(),
                           collectionName: nil, rawJSON: item.rawJSON)
            } ?? []
            let outcome = store.apply(candidates: roundTrip, policy: .skip)
            check("导出再导入不产生重复", outcome.summary, "跳过重复 2。")

            return (store, s1, s2, s3, s4)
        }
        storeFlushAndCleanup: do {
            let (store, s1, s2, s3, s4) = batchResult
            store.flush()
            // 启用 / 禁用批量操作必须真正落盘：新实例读出来状态一致。
            let reloaded = BookSourceStore(directory: batchDir)
            check("批量禁用状态已持久化",
                  "\(reloaded.sources.first { $0.id == s3.id }?.enabled ?? false)", "true")
            check("批量删除已持久化",
                  "\(reloaded.sources.contains { $0.id == s1.id || $0.id == s2.id })", "false")
        }
        try? FileManager.default.removeItem(at: batchDir)

        // 批量删除提示：写清数量、书籍保留与进度不变。
        let batchMessage = BookSourceBatchOperations.deletionMessage(
            sourceNames: ["批量三", "批量四"], remoteBookCount: 3)
        checkContains("批量删除提示说明数量", batchMessage, "2 个书源")
        checkContains("批量删除提示说明书籍保留", batchMessage, "3 本")
        checkContains("批量删除提示说明进度不变", batchMessage, "阅读进度不变")
        let singleBatchMessage = BookSourceBatchOperations.deletionMessage(
            sourceNames: ["批量三"], remoteBookCount: 0)
        checkContains("单条批量删除提示用书名", singleBatchMessage, "《批量三》")
        checkContains("无书架书籍时的说明", singleBatchMessage, "没有来自")

        // 多选集合语义：与界面共用 BookSourceBatchOperations 的实现。
        let idA = UUID()
        let idB = UUID()
        let idC = UUID()
        check("多选切换选中", "\(BookSourceBatchOperations.toggledSelection(current: [], id: idA).contains(idA))", "true")
        check("多选切换取消", "\(BookSourceBatchOperations.toggledSelection(current: [idA], id: idA).isEmpty)", "true")
        let allIDs = [idA, idB, idC]
        check("全选包含全部可见项",
              "\(BookSourceBatchOperations.isAllSelected(current: BookSourceBatchOperations.selectAll(current: [], visibleIDs: allIDs), visibleIDs: allIDs))",
              "true")
        check("取消全选清空可见项",
              "\(BookSourceBatchOperations.deselectAll(current: Set(allIDs), visibleIDs: allIDs).isEmpty)",
              "true")
        check("部分选中不算全选",
              "\(BookSourceBatchOperations.isAllSelected(current: [idA], visibleIDs: allIDs))",
              "false")
        check("空列表不算全选",
              "\(BookSourceBatchOperations.isAllSelected(current: [], visibleIDs: []))",
              "false")
        check("清理失效选中",
              "\(BookSourceBatchOperations.prunedSelection(current: [idA, idB, idC], existingIDs: [idB]).count)",
              "1")

        // 批量检测结果汇总：区分通过 / 失败 / 不支持，并按归因统计失败原因。
        let stageKeys = ["json", "categories", "books", "cover", "search", "detail", "toc", "content"]
        func fStage(_ key: String, _ status: DiagnosticStage.Status, reason: String? = nil) -> DiagnosticStage {
            DiagnosticStage(key: key, title: key, status: status, detail: "细节",
                            count: 0, milliseconds: 0, reason: reason)
        }
        func fReport(_ name: String, stages: [DiagnosticStage]) -> SourceDiagnosticReport {
            SourceDiagnosticReport(sourceID: name, name: name, sourceURL: "https://\(name).example",
                                   exploreKind: "无", jsLibBytes: 0, stages: stages)
        }
        let detectSummary = BookSourceBatchOperations.detectSummary(reports: [
            fReport("全过源", stages: stageKeys.map { fStage($0, .pass) }),
            fReport("超时源", stages: stageKeys.map {
                fStage($0, $0 == "search" ? .fail : .pass, reason: "timeout")
            }),
            fReport("被拦源", stages: stageKeys.map {
                fStage($0, $0 == "json" ? .pass : ($0 == "books" ? .fail : .skip), reason: "blocked")
            }),
            fReport("空配置源", stages: stageKeys.map { fStage($0, .skip) }),
        ])
        check("汇总总数", "\(detectSummary.total)", "4")
        check("汇总通过数", "\(detectSummary.allPassed)", "1")
        check("汇总失败数", "\(detectSummary.failed)", "2")
        check("汇总不支持数", "\(detectSummary.notSupported)", "1")
        check("失败归因统计超时", "\(detectSummary.reasonCounts["timeout"] ?? 0)", "1")
        check("失败归因统计拦截", "\(detectSummary.reasonCounts["blocked"] ?? 0)", "1")
        check("归因中文标签超时", BookSourceBatchOperations.reasonLabel("timeout"), "超时")
        check("归因中文标签拦截", BookSourceBatchOperations.reasonLabel("blocked"), "站点拒绝访问")
        check("归因中文标签兜底", BookSourceBatchOperations.reasonLabel("unknown-x"), "其他异常")
        checkContains("汇总一行说明含通过数", BookSourceBatchOperations.summaryLine(detectSummary), "通过 1")
        checkContains("汇总一行说明含总数", BookSourceBatchOperations.summaryLine(detectSummary), "共 4")
        checkContains("汇总一行说明含未检完", BookSourceBatchOperations.summaryLine(detectSummary, unfinished: 1), "未检完 1")

        // MARK: 替换净化引擎（TextPurifierEngine）

        func rule(_ find: String,
                  _ replacement: String,
                  matchType: ReplacementMatchType = .plainText,
                  name: String = "测试规则") -> ReplacementRulePayload {
            ReplacementRulePayload(id: UUID(),
                                   name: name,
                                   findText: find,
                                   replacementText: replacement,
                                   matchType: matchType,
                                   scope: .global,
                                   bookID: nil,
                                   orderIndex: 0,
                                   updatedAt: Date())
        }

        // 《斗破苍穹》场景：段落以字面量 &emsp; 实体开头。
        func doupoChapter(paragraphs: Int) -> String {
            var lines = ["第一章 陨落的天才"]
            for i in 0..<paragraphs {
                lines.append("&emsp;&emsp;萧炎看着面前的一切，面色渐渐凝重。第\(i)段，斗气大陆风起云涌。")
            }
            return lines.joined(separator: "\n")
        }

        // 1) &emsp;&emsp; 删除规则
        let emspOutcome = TextPurifierEngine(rules: [rule("&emsp;&emsp;", "")]).apply(to: doupoChapter(paragraphs: 55))
        check("emsp规则不再卡死：匹配数", "\(emspOutcome.matchCount)", "55")
        check("emsp规则不再卡死：实体清除", "\((emspOutcome.text as NSString).range(of: "&emsp;").location == NSNotFound)", "true")
        checkContains("emsp规则：正文保留", emspOutcome.text, "陨落的天才")

        // 2) 单个 &emsp; 与 3) 连续多个 &emsp;
        let purSingle = TextPurifierEngine(rules: [rule("&emsp;", "　")]).apply(to: "&emsp;正文")
        check("单个emsp替换", purSingle.text, "　正文")
        let purMany = TextPurifierEngine(rules: [rule("&emsp;", "")]).apply(to: String(repeating: "&emsp;", count: 500) + "正文")
        check("连续500个emsp清除", "\(purMany.text.hasSuffix("正文") && !purMany.text.contains("&emsp;"))", "true")

        // 4) 普通中文文本不受影响
        let untouched = TextPurifierEngine(rules: [rule("&emsp;&emsp;", "")]).apply(to: "这一段没有任何实体标记的中文正文。")
        check("普通中文原样保留", untouched.text, "这一段没有任何实体标记的中文正文。")
        check("普通中文匹配数为0", "\(untouched.matchCount)", "0")

        // 6) 空替换规则自动跳过
        let emptyRule = TextPurifierEngine(rules: [rule("", "x"), rule("&emsp;", "")]).apply(to: "&emsp;正文")
        check("空规则被跳过", emptyRule.text, "正文")

        // 7) 无效正则安全处理：正文原样，带错误提示
        let badRegex = TextPurifierEngine(rules: [rule("a(b", "x", matchType: .regularExpression)]).apply(to: "原始正文")
        check("无效正则正文原样", badRegex.text, "原始正文")
        checkContains("无效正则有错误提示", badRegex.errorMessage ?? "", "正则语法错误")

        // 8) 多条替换规则按顺序执行
        let multi = TextPurifierEngine(rules: [rule("甲", "乙"), rule("乙", "丙")]).apply(to: "甲丁")
        check("多条规则顺序执行", multi.text, "丙丁")

        // 9) 互相冲突 / 自引用的替换规则不无限循环
        //    a→ab（替换结果包含查找内容）、ab→a、x→xx 三种组合都必须终止。
        let grow = TextPurifierEngine(rules: [rule("a", "ab")]).apply(to: "aaaa")
        check("自增长规则终止", "\(grow.text)", "abababab")
        let shrink = TextPurifierEngine(rules: [rule("ab", "a")]).apply(to: "aabb")
        check("自缩短规则终止", "\(shrink.text.count > 0)", "true")
        let selfRef = TextPurifierEngine(rules: [rule("x", "xx")]).apply(to: String(repeating: "x", count: 5000))
        check("自引用规则受上限保护", "\(selfRef.errorMessage == nil)", "true")

        // 正则路径：空匹配模式不循环，替换模板生效
        let emptyMatch = TextPurifierEngine(rules: [rule("a*", "[\\(0)]", matchType: .regularExpression)]).apply(to: "abc")
        check("正则空匹配安全", emptyMatch.text, "[(0)][(0)]b[(0)]c[(0)]")
        let literalRegex = TextPurifierEngine(rules: [rule("&emsp;&emsp;", "", matchType: .regularExpression)]).apply(to: "&emsp;&emsp;正文")
        check("正则emsp字面量", literalRegex.text, "正文")

        // 10) 性能：1万 / 5万 / 10万 / 20万字符，&emsp;&emsp; 删除规则。
        //     单遍线性实现下应远低于 1 秒；超时/匹配上限保护兜底。
        for size in [10_000, 50_000, 100_000, 200_000] {
            let paragraphCount = size / 50
            let big = doupoChapter(paragraphs: paragraphCount)
            let t0 = Date()
            let outcome = TextPurifierEngine(rules: [rule("&emsp;&emsp;", "")]).apply(to: big)
            let ms = Date().timeIntervalSince(t0) * 1000
            check("净化性能 \(size) 字符",
                  "\(outcome.matchCount > 0 && ms < 1000)",
                  "true")
            print("      ↳ \(size) 字符，\(outcome.matchCount) 处替换，耗时 \(String(format: "%.1f", ms))ms")
        }

        // 净化失败保留原文：正则路径超时返回原始正文（用超长文本触发正则长度上限）
        let overLimit = TextPurifierEngine(rules: [rule("&emsp;&emsp;", "", matchType: .regularExpression)])
            .apply(to: String(repeating: "&emsp;萧炎", count: 40_000))
        checkContains("超长文本正则跳过并保留原文", overLimit.errorMessage ?? "", "文本过长")
        check("超长文本未净化但保留", "\(overLimit.text.contains("萧炎"))", "true")

        // ===== 章节标题去重（RemoteChapterMapper，斗破苍穹场景）=====
        let dedupTitle = "第一章 陨落的天才"
        func dedup(_ body: String, title: String = dedupTitle) -> String {
            RemoteChapterMapper.strippingDuplicateTitle(from: body, title: title)
        }
        // 正文开头相同标题 → 删除（阅读器自己会插入标题）
        check("去重：开头相同标题", dedup("第一章 陨落的天才\n萧炎望着天空。"), "萧炎望着天空。")
        // 开头两次相同标题 → 全删
        check("去重：两次相同标题", dedup("第一章 陨落的天才\n第一章 陨落的天才\n萧炎望着天空。"), "萧炎望着天空。")
        // 序号与章名拆两行 → 拼接匹配删除
        check("去重：标题拆两行", dedup("第一章\n陨落的天才\n萧炎望着天空。"), "萧炎望着天空。")
        // 全角空格 / 不同空格 / HTML 实体 / 标签
        check("去重：全角空格", dedup("第一章　陨落的天才\n萧炎望着天空。"), "萧炎望着天空。")
        check("去重：HTML实体", dedup("&emsp;第一章&nbsp;陨落的天才\n萧炎望着天空。"), "萧炎望着天空。")
        check("去重：标题含标签", dedup("<h1>第一章 陨落的天才</h1>\n萧炎望着天空。"), "萧炎望着天空。")
        check("去重：全角数字", dedup("第１章　陨落的天才\n萧炎望着天空。", title: "第1章 陨落的天才"), "萧炎望着天空。")
        check("去重：半角冒号", dedup("第一章:陨落的天才\n萧炎望着天空。", title: "第一章：陨落的天才"), "萧炎望着天空。")
        // 标题前空白行 → 跳过空白正确识别
        check("去重：标题前空白行", dedup("\n\n  \n第一章 陨落的天才\n萧炎望着天空。"), "萧炎望着天空。")
        // 防误删：部分相似 / 仅章节号相同 / 中段同名 / 无标题
        check("保留：部分相似", dedup("第一章 陨落的天才萧炎\n萧炎望着天空。"), "第一章 陨落的天才萧炎\n萧炎望着天空。")
        check("保留：仅章节号相同", dedup("第一章 萧炎出世\n萧炎望着天空。"), "第一章 萧炎出世\n萧炎望着天空。")
        check("保留：中段标题", dedup("萧炎望着天空。\n第一章 陨落的天才\n继续。"), "萧炎望着天空。\n第一章 陨落的天才\n继续。")
        check("保留：无标题正文", dedup("萧炎望着天空。\n继续。"), "萧炎望着天空。\n继续。")
        check("保留：空标题", dedup("第一章 陨落的天才\n正文", title: "  "), "第一章 陨落的天才\n正文")

        // ===== 19. 书籍删除隔离（P0 数据安全）=====
        // 背景：远程书 storedFileName 为空串，删除时 storedURL 会解析成整个书库目录，
        // 一删就把所有本地书文件 + 全部封面一起删掉。这里验证路径安全层与数据库删除隔离。
        print("\n—— 19. 书籍删除隔离 ——")

        // 19a. 文件路径安全校验：非法/越界文件名一律拒绝生成删除路径
        let safetyRoot = URL(fileURLWithPath: "/tmp/delete-test-library", isDirectory: true)
        check("安全层：远程书拒绝删除文件", "\(BookFilePathSafety.storedFileDeletionURL(storedFileName: "", isRemote: true, libraryRoot: safetyRoot) == nil)", "true")
        check("安全层：空文件名拒绝（旧 Bug 场景）", "\(BookFilePathSafety.storedFileDeletionURL(storedFileName: "", isRemote: false, libraryRoot: safetyRoot) == nil)", "true")
        check("安全层：上级目录引用拒绝", "\(BookFilePathSafety.storedFileDeletionURL(storedFileName: "../escape.txt", isRemote: false, libraryRoot: safetyRoot) == nil)", "true")
        check("安全层：子路径拒绝", "\(BookFilePathSafety.storedFileDeletionURL(storedFileName: "sub/x.txt", isRemote: false, libraryRoot: safetyRoot) == nil)", "true")
        check("安全层：家目录展开拒绝", "\(BookFilePathSafety.storedFileDeletionURL(storedFileName: "~/.zshrc", isRemote: false, libraryRoot: safetyRoot) == nil)", "true")
        check("安全层：合法文件名放行", "\(BookFilePathSafety.storedFileDeletionURL(storedFileName: "uuid.txt", isRemote: false, libraryRoot: safetyRoot)?.lastPathComponent ?? "")", "uuid.txt")
        check("安全层：封面越界名拒绝", "\(BookFilePathSafety.coverDeletionURL(coverFileName: "../x.jpg", coversRoot: safetyRoot) == nil)", "true")
        check("安全层：封面空名拒绝", "\(BookFilePathSafety.coverDeletionURL(coverFileName: "", coversRoot: safetyRoot) == nil)", "true")
        check("安全层：封面合法名放行", "\(BookFilePathSafety.coverDeletionURL(coverFileName: "uuid.jpg", coversRoot: safetyRoot)?.lastPathComponent ?? "")", "uuid.jpg")

        // 19b. 数据库删除隔离：SwiftData 内存库 + 真实 LibraryStore
        await MainActor.run {
            do {
                let schema = Schema([Book.self, Bookmark.self, Highlight.self, ReadingProgress.self, ReplacementRule.self])
                let container = try ModelContainer(for: schema, configurations: ModelConfiguration(isStoredInMemoryOnly: true))
                let context = ModelContext(container)
                context.autosaveEnabled = false
                BookFileStore.reset()

                func shelf(_ title: String, _ format: BookFormat, origin: BookOrigin, source: String) -> Book {
                    let book = Book(title: title,
                                    fileName: origin == .remote ? "" : "\(title).\(format.fileExtension)",
                                    storedFileName: origin == .remote ? "" : "\(UUID().uuidString).\(format.fileExtension)",
                                    format: format,
                                    origin: origin)
                    book.publisher = source
                    context.insert(book)
                    context.insert(ReadingProgress(bookID: book.id, chapterIndex: 1))
                    context.insert(Bookmark(bookID: book.id, chapterIndex: 0, pageIndex: 0, location: 0, chapterTitle: "章一", previewText: "文"))
                    context.insert(ReplacementRule(name: "r-\(title)-\(source)", findText: "a", replacementText: "b",
                                                   scope: .currentBook, bookID: book.id.uuidString))
                    return book
                }

                func count(origin: BookOrigin? = nil, format: BookFormat? = nil, title: String? = nil) -> Int {
                    let all = (try? context.fetch(FetchDescriptor<Book>())) ?? []
                    return all.filter { book in
                        (origin == nil || book.origin == origin) &&
                        (format == nil || book.format == format) &&
                        (title == nil || book.title == title)
                    }.count
                }
                func countModel<T: PersistentModel>(_ type: T.Type) -> Int {
                    (try? context.fetch(FetchDescriptor<T>()))?.count ?? 0
                }

                // 测试数据：3 本地 TXT + 3 本地 EPUB + 5 本在线（含同名对）
                let txtDoupo = shelf("斗破苍穹", .txt, origin: .local, source: "本地")
                shelf("平凡的世界", .txt, origin: .local, source: "本地")
                shelf("三体", .txt, origin: .local, source: "本地")
                shelf("斗破苍穹", .epub, origin: .local, source: "本地")
                shelf("明朝那些事儿", .epub, origin: .local, source: "本地")
                let epubHuozhe = shelf("活着", .epub, origin: .local, source: "本地")
                let remoteDoupoA = shelf("斗破苍穹", .remote, origin: .remote, source: "书源A")
                let remoteDoupoB = shelf("斗破苍穹", .remote, origin: .remote, source: "书源B")
                let remoteFanren = shelf("凡人修仙传", .remote, origin: .remote, source: "书源A")
                shelf("三体", .remote, origin: .remote, source: "书源B")
                shelf("诡秘之主", .remote, origin: .remote, source: "书源C")

                let beforeRules = countModel(ReplacementRule.self) // 11 本书规则 + 1 全局
                context.insert(ReplacementRule(name: "global", findText: "a", replacementText: "b", scope: .global))
                try context.save()

                check("初始：本地 TXT 数量", "\(count(origin: .local, format: .txt))", "3")
                check("初始：本地 EPUB 数量", "\(count(origin: .local, format: .epub))", "3")
                check("初始：在线书籍数量", "\(count(origin: .remote))", "5")
                check("初始：阅读进度数量", "\(countModel(ReadingProgress.self))", "11")
                check("初始：书签数量", "\(countModel(Bookmark.self))", "11")
                check("初始：替换规则数量", "\(countModel(ReplacementRule.self))", "12")

                // 删除一本在线书：只允许影响这一本书
                LibraryStore.delete(remoteDoupoA, context: context)
                check("删在线书：在线数量 5→4", "\(count(origin: .remote))", "4")
                check("删在线书：本地 TXT 全部保留", "\(count(origin: .local, format: .txt))", "3")
                check("删在线书：本地 EPUB 全部保留", "\(count(origin: .local, format: .epub))", "3")
                check("删在线书：其他在线书保留（同名不同源）", "\(count(origin: .remote, title: "斗破苍穹"))", "1")
                check("删在线书：与本地同名 TXT 保留", "\(count(origin: .local, format: .txt, title: "斗破苍穹"))", "1")
                check("删在线书：与本地同名 EPUB 不受影响", "\(count(origin: .local, format: .epub, title: "斗破苍穹"))", "1")
                check("删在线书：进度只剩该书", "\(countModel(ReadingProgress.self))", "10")
                check("删在线书：书签只剩该书", "\(countModel(Bookmark.self))", "10")
                check("删在线书：书籍规则删除 1 条", "\(countModel(ReplacementRule.self))", "11")
                let globalAlive = ((try? context.fetch(FetchDescriptor<ReplacementRule>())) ?? [])
                    .contains { $0.scopeRaw == ReplacementScope.global.rawValue }
                check("删在线书：全局规则保留", "\(globalAlive)", "true")
                check("删在线书：文件清理只针对该书", "\(BookFileStore.deletedBookIDs)", "[\(remoteDoupoA.id)]")
                let doupoBAlive = (try? context.fetch(FetchDescriptor<Book>()))?.contains { $0 === remoteDoupoB } ?? false
                check("删在线书：书源B的同名书仍在", "\(doupoBAlive)", "true")

                // 删除一本本地 TXT：其他本地书与其他在线书不受影响
                LibraryStore.delete(txtDoupo, context: context)
                check("删TXT：本地 TXT 3→2", "\(count(origin: .local, format: .txt))", "2")
                check("删TXT：在线数量不变", "\(count(origin: .remote))", "4")
                check("删TXT：EPUB 不变", "\(count(origin: .local, format: .epub))", "3")
                check("删TXT：同名 EPUB 保留", "\(count(origin: .local, format: .epub, title: "斗破苍穹"))", "1")

                // 多选删除：只删明确选中的两本
                LibraryStore.delete([epubHuozhe, remoteFanren], context: context)
                check("多选删除：EPUB 3→2", "\(count(origin: .local, format: .epub))", "2")
                check("多选删除：在线 4→3", "\(count(origin: .remote))", "3")
                check("多选删除：进度 9→7", "\(countModel(ReadingProgress.self))", "7")
                check("多选删除：书签 9→7", "\(countModel(Bookmark.self))", "7")
                check("多选删除：文件清理共 4 次（4 本书）", "\(BookFileStore.deletedBookIDs.count)", "4")

                // 删除后重新打开（新 context）：删除结果正确持久化
                let fresh = ModelContext(container)
                let freshBooks = (try? fresh.fetch(FetchDescriptor<Book>())) ?? []
                check("重开验证：剩余书籍 7 本", "\(freshBooks.count)", "7")
                check("重开验证：已删书不在库中", "\(freshBooks.contains { $0.title == "活着" || $0.title == "凡人修仙传" })", "false")
                check("重开验证：同名书两源只剩书源B", "\(freshBooks.filter { $0.title == "斗破苍穹" && $0.origin == .remote }.count)", "1")
            } catch {
                check("删除隔离测试环境初始化", "\(error)", "无错误")
            }
        }

        // ===== 20. HTML 实体统一解码 =====
        print("\n—— 20. HTML 实体统一解码 ——")
        func unescape(_ s: String) -> String {
            s.replacingOccurrences(of: "\u{3000}", with: "⟦全角⟧")
                .replacingOccurrences(of: "\u{2002}", with: "⟦半宽⟧")
                .replacingOccurrences(of: "\u{2003}", with: "⟦EM⟧")
                .replacingOccurrences(of: "\u{00A0}", with: "⟦NBSP⟧")
                .replacingOccurrences(of: "\u{2009}", with: "⟦细⟧")
        }
        func checkEntity(_ name: String, _ input: String, _ expected: String) {
            check(name, unescape(HTMLEntity.decode(input)), unescape(expected))
        }
        checkEntity("emsp → 全角空格", "&emsp;", "\u{3000}")
        checkEntity("emsp 连续两个", "&emsp;&emsp;", "\u{3000}\u{3000}")
        checkEntity("emsp 连续三个", "&emsp;&emsp;&emsp;", "\u{3000}\u{3000}\u{3000}")
        checkEntity("ensp → 半角宽空格", "&ensp;", "\u{2002}")
        checkEntity("nbsp → 不换行空格", "&nbsp;", "\u{00A0}")
        checkEntity("nbsp 连续两个", "&nbsp;&nbsp;", "\u{00A0}\u{00A0}")
        checkEntity("十进制实体 &#8195;", "&#8195;", "\u{2003}")
        checkEntity("十六进制实体 &#x2003;", "&#x2003;", "\u{2003}")
        checkEntity("十六进制大写 &#X3000;", "&#X3000;", "\u{3000}")
        checkEntity("十进制 &#160;", "&#160;", "\u{00A0}")
        checkEntity("&amp; → &", "&amp;", "&")
        checkEntity("&lt;/&gt;", "&lt;a&gt;", "<a>")
        checkEntity("&quot;/&apos;", "&quot;x&quot;", "\"x\"")
        checkEntity("&hellip; → …", "&hellip;&hellip;", "……")
        checkEntity("&mdash;/&middot;", "&mdash;&middot;", "—·")
        checkEntity("大小写不敏感", "&EMSP;&Nbsp;", "\u{3000}\u{00A0}")
        checkEntity("&lrm; → 左到右标记", "&lrm;", "\u{200E}")
        checkEntity("&rlm; → 右到左标记", "&rlm;", "\u{200F}")
        checkEntity("&sol; → 斜杠", "&sol;", "/")
        // 关键防双重解码用例
        checkEntity("&amp;emsp; 保留字面", "&amp;emsp;", "&emsp;")
        checkEntity("&amp;amp;emsp; 单遍展开", "&amp;amp;emsp;", "&amp;emsp;")
        checkEntity("&amp;lt; 保留字面", "&amp;lt;", "&lt;")
        checkEntity("未知实体原样保留", "&foobar;x", "&foobar;x")
        checkEntity("缺分号畸形原样保留", "&emsp x", "&emsp x")
        checkEntity("普通中文原样", "萧炎望着天空", "萧炎望着天空")
        checkEntity("已解码正文不变化", "\u{3000}\u{3000}萧炎", "\u{3000}\u{3000}萧炎")
        checkEntity("普通 & 符号不误伤", "A & B 公司", "A & B 公司")
        checkEntity("正文混排", "第一段&emsp;&emsp;正文&hellip;", "第一段\u{3000}\u{3000}正文…")
        check("检测：含已知实体", "\(HTMLEntity.containsKnownEntity("x&emsp;y"))", "true")
        check("检测：数字实体", "\(HTMLEntity.containsKnownEntity("x&#8195;y"))", "true")
        check("检测：纯中文跳过", "\(HTMLEntity.containsKnownEntity("萧炎望着天空"))", "false")
        check("检测：普通 & 跳过", "\(HTMLEntity.containsKnownEntity("A & B"))", "false")
        // 三处既有解码器统一委托后行为一致
        check("HTMLEngine 委托", unescape(HTMLDocument.decodeEntities("&emsp;&emsp;缩进")), "⟦全角⟧⟦全角⟧缩进")
        check("HTMLEngine 委托：单遍", unescape(HTMLDocument.decodeEntities("&amp;emsp;")), "&emsp;")
        check("EPUB Tokenizer 委托", unescape(HTMLTokenizer.decodeEntities("&emsp;&ensp;缩进")), "⟦全角⟧⟦半宽⟧缩进")
        check("BookSummaryText 委托", unescape(HTMLTextExtractor.decodeEntities(in: "&emsp;简介")), "⟦全角⟧简介")

    }
}
