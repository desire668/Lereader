import Foundation
import SwiftData
import CryptoKit
import JavaScriptCore
import CoreFoundation

extension UnitTests {
    @MainActor
    static func runSearchStateTests() async {
        print("M18-G 精确匹配")

        // 需求给定的判定表：只有书名或作者「完整等于」搜索词才算命中。
        let exactCases: [(String, String, String, Bool)] = [
            ("三体", "三体", "刘慈欣", true),
            ("三体", "三体全集", "刘慈欣", false),
            ("三体", "我的三体", "作者A", false),
            ("三体", "作品A", "三体", true),
            ("三体", "作品A", "刘慈欣三体", false),
            ("三体", "三体", "三体", true),
            ("三体", "三 体", "作者A", true),
            ("三体", "三体（全集）", "作者A", false)
        ]
        for (keyword, title, author, expected) in exactCases {
            let actual = ExactMatchPolicy.matches(keyword: keyword, title: title, author: author)
            check("精确匹配｜\(keyword)／\(title)／\(author)", "\(actual)", "\(expected)")
        }

        check("全角字母与半角等价",
              "\(ExactMatchPolicy.matches(keyword: "ABC", title: "ＡＢＣ", author: ""))", "true")
        check("全角标点与半角等价",
              "\(ExactMatchPolicy.matches(keyword: "三体!", title: "三体！", author: ""))", "true")
        check("全角数字与半角等价",
              "\(ExactMatchPolicy.matches(keyword: "第1章", title: "第１章", author: ""))", "true")
        check("中文句号与半角句号等价",
              "\(ExactMatchPolicy.matches(keyword: "三体.", title: "三体。", author: ""))", "true")
        check("首尾空格被忽略",
              "\(ExactMatchPolicy.matches(keyword: "  三体 ", title: "三体", author: ""))", "true")
        check("连续空格被忽略",
              "\(ExactMatchPolicy.matches(keyword: "三   体", title: "三体", author: ""))", "true")
        check("全角空格被忽略",
              "\(ExactMatchPolicy.matches(keyword: "三\u{3000}体", title: "三体", author: ""))", "true")
        check("Unicode 组合字符等价",
              "\(ExactMatchPolicy.matches(keyword: "café", title: "cafe\u{301}", author: ""))", "true")
        check("空搜索词不匹配任何书",
              "\(ExactMatchPolicy.matches(keyword: "   ", title: "三体", author: "刘慈欣"))", "false")
        check("书名为空不匹配",
              "\(ExactMatchPolicy.matches(keyword: "三体", title: "", author: "刘慈欣"))", "false")
        check("作者为空不匹配",
              "\(ExactMatchPolicy.matches(keyword: "三体", title: "作品A", author: ""))", "false")
        check("书名作者都不匹配",
              "\(ExactMatchPolicy.matches(keyword: "三体", title: "作品A", author: "作者B"))", "false")
        check("数字不会被删掉",
              "\(ExactMatchPolicy.matches(keyword: "1984", title: "1984", author: ""))", "true")
        check("数字多一位即不匹配",
              "\(ExactMatchPolicy.matches(keyword: "1984", title: "19845", author: ""))", "false")
        check("书名含标点不会被抹平",
              "\(ExactMatchPolicy.matches(keyword: "三体全集", title: "三体-全集", author: ""))", "false")

        let exactSrc = gSource("精确源", "https://exact.example")
        let keepHit = gHit("三体", "刘慈欣", source: exactSrc, path: "https://exact.example/1")
        let dropHit = gHit("三 体（全集）", "作者A", source: exactSrc, path: "https://exact.example/2")
        let exactKept = ExactMatchPolicy.filter([keepHit, dropHit], keyword: "三体")
        check("精确过滤只留完整匹配", "\(exactKept.count)", "1")
        check("过滤后保留来源归属", exactKept.first?.sourceName ?? "", "精确源")
        check("过滤不改写命中项原始书名", exactKept.first?.book.name ?? "", "三体")
        check("被过滤项原始文本未被改写", dropHit.book.name, "三 体（全集）")
        check("空关键词过滤为空结果",
              "\(ExactMatchPolicy.filter([keepHit], keyword: "  ").count)", "0")

        print("M18-G 搜索范围")

        let gA = gSource("搜索甲", "https://g-a.example")
        let gB = gSource("搜索乙", "https://g-b.example")
        let gOff = gSource("停用丙", "https://g-c.example", enabled: false)
        let gNoRule = gSource("无规则丁", "https://g-d.example", searchURL: "")
        let gAll = [gA, gB, gOff, gNoRule]

        let allRes = SearchScopeResolver.resolve(.allEnabled, all: gAll)
        check("默认范围含启用且可搜索的书源", "\(allRes.sources.count)", "2")
        check("默认范围不含停用书源",
              allRes.sources.contains { $0.id == gOff.id } ? "含" : "不含", "不含")
        check("默认范围不含无搜索规则书源",
              allRes.sources.contains { $0.id == gNoRule.id } ? "含" : "不含", "不含")
        check("默认范围有效", "\(allRes.isValid)", "true")

        let singleRes = SearchScopeResolver.resolve(.source(gB.id), all: gAll)
        check("指定书源只返回一条", "\(singleRes.sources.count)", "1")
        check("指定书源命中正确", singleRes.sources.first?.name ?? "", "搜索乙")

        let disabledRes = SearchScopeResolver.resolve(.source(gOff.id), all: gAll)
        check("停用书源不产出请求源", "\(disabledRes.sources.count)", "0")
        check("停用书源给出原因",
              disabledRes.issue == .sourceDisabled ? "停用" : "无", "停用")

        let missingRes = SearchScopeResolver.resolve(.source(UUID()), all: gAll)
        check("已删除书源判定失效",
              missingRes.issue == .sourceMissing ? "已删除" : "无", "已删除")

        let noRuleRes = SearchScopeResolver.resolve(.source(gNoRule.id), all: gAll)
        check("无搜索规则书源不可用",
              noRuleRes.issue == .sourceNotSearchable ? "不可搜索" : "无", "不可搜索")

        let emptyRes = SearchScopeResolver.resolve(.allEnabled, all: [gOff])
        check("没有可用书源时给出原因",
              emptyRes.issue == .noSources ? "无源" : "无", "无源")

        var renamed = gA
        renamed.name = "搜索甲-改名"
        let renamedRes = SearchScopeResolver.resolve(.source(gA.id), all: [renamed])
        check("书源改名后仍按 ID 命中",
              "\(renamedRes.sources.count)/\(renamedRes.sources.first?.name ?? "")", "1/搜索甲-改名")
        check("范围标题跟随最新名称",
              SearchScopeResolver.title(for: .source(gA.id), all: [renamed]), "搜索甲-改名")
        check("全部书源标题固定", SearchScopeResolver.title(for: .allEnabled, all: gAll), "全部书源")

        check("删除后范围回收为全部书源",
              SearchScopeResolver.sanitized(.source(UUID()), all: gAll) == .allEnabled ? "已回收" : "未回收",
              "已回收")
        check("书源仍在时范围保持不变",
              SearchScopeResolver.sanitized(.source(gA.id), all: gAll) == .source(gA.id) ? "保持" : "变了",
              "保持")

        print("M18-G 多源搜索状态机")

        // 部分失败：DNS 失败的书源单独记录，成功的书源结果照常展示。
        let partialVM = await MainActor.run {
            GlobalSearchViewModel(settings: gSearchSettings(), searcher: { source, keyword in
                if source.id == gA.id { throw URLError(.cannotFindHost) }
                return [gBook(keyword, "作者", source: source,
                              path: "https://g-b.example/1", chapter: "第 9 章")]
            }, maxConcurrent: { 2 })
        }
        await MainActor.run { partialVM.keyword = "三体"; partialVM.search(sources: [gA, gB]) }
        try? await Task.sleep(nanoseconds: 250_000_000)
        let partialHits = await MainActor.run { partialVM.hits.count }
        let partialFailed = await MainActor.run { partialVM.failedResults.count }
        let partialPhase = await MainActor.run { partialVM.phase }
        let partialChapter = await MainActor.run { partialVM.hits.first?.book.lastChapter ?? "" }
        let partialReason = await MainActor.run { partialVM.failedResults.first?.failure?.label ?? "" }
        check("部分成功仍展示结果", "\(partialHits)", "1")
        check("失败书源单独记录", "\(partialFailed)", "1")
        check("部分失败不判为失败态", "\(partialPhase)", "finished")
        check("结果保留最新章节", partialChapter, "第 9 章")
        check("失败原因可定位", partialReason, "域名解析失败")

        // 全部失败：所有书源都失败时必须能被识别，而不是「没有结果」。
        let allFailVM = await MainActor.run {
            GlobalSearchViewModel(settings: gSearchSettings(), searcher: { _, _ in
                throw URLError(.timedOut)
            }, maxConcurrent: { 2 })
        }
        await MainActor.run { allFailVM.keyword = "超时"; allFailVM.search(sources: [gA, gB]) }
        try? await Task.sleep(nanoseconds: 250_000_000)
        let allFailFlag = await MainActor.run { allFailVM.summary?.allFailed ?? false }
        let allFailHits = await MainActor.run { allFailVM.hits.count }
        check("全部失败可识别", "\(allFailFlag)", "true")
        check("全部失败没有伪造结果", "\(allFailHits)", "0")

        // 精确搜索：本地重投影，不追加网络请求。
        let exactTracker = SearchConcurrencyTracker()
        let exactVM = await MainActor.run {
            GlobalSearchViewModel(settings: gSearchSettings(), searcher: { source, _ in
                await exactTracker.begin()
                return [gBook("三体", "刘慈欣", source: source, path: "https://e.example/1"),
                        gBook("三体全集", "刘慈欣", source: source, path: "https://e.example/2"),
                        gBook("作品A", "三体", source: source, path: "https://e.example/3")]
            }, maxConcurrent: { 2 })
        }
        await MainActor.run { exactVM.keyword = "三体"; exactVM.search(sources: [gA]) }
        try? await Task.sleep(nanoseconds: 250_000_000)
        let exactOffCount = await MainActor.run { exactVM.hits.count }
        await MainActor.run { exactVM.exactSearch = true }
        let exactOnCount = await MainActor.run { exactVM.hits.count }
        let exactHidden = await MainActor.run { exactVM.hiddenByExactCount }
        let exactCalls = await exactTracker.calls
        check("精确关闭时保留全部结果", "\(exactOffCount)", "3")
        check("精确开启只留完整匹配", "\(exactOnCount)", "2")
        check("精确过滤提示被过滤条数", "\(exactHidden)", "1")
        check("精确过滤不重新请求网络", "\(exactCalls)", "1")
        await MainActor.run { exactVM.exactSearch = false }
        let exactRestored = await MainActor.run { exactVM.hits.count }
        check("关闭精确恢复全部结果", "\(exactRestored)", "3")

        // 同名词跨书源各自保留，不被合并。
        let twinVM = await MainActor.run {
            GlobalSearchViewModel(settings: gSearchSettings(), searcher: { source, _ in
                [gBook("同名书", "同一个作者", source: source,
                       path: "https://twin.example/\(source.name)")]
            }, maxConcurrent: { 2 })
        }
        await MainActor.run { twinVM.keyword = "同名书"; twinVM.search(sources: [gA, gB]) }
        try? await Task.sleep(nanoseconds: 250_000_000)
        let twinCount = await MainActor.run { twinVM.hits.count }
        let twinSources = await MainActor.run { Set(twinVM.hits.map(\.sourceName)).count }
        check("不同书源同名书各自保留", "\(twinCount)", "2")
        check("两条结果来源不同", "\(twinSources)", "2")

        // 代次校验：慢的旧请求晚到也不能覆盖新搜索。
        let raceVM = await MainActor.run {
            GlobalSearchViewModel(settings: gSearchSettings(), searcher: { source, keyword in
                let slow = keyword == "慢"
                try await Task.sleep(nanoseconds: slow ? 400_000_000 : 40_000_000)
                return [gBook("结果-" + keyword, "作者", source: source,
                              path: "https://race.example/" + keyword)]
            }, maxConcurrent: { 2 })
        }
        await MainActor.run { raceVM.keyword = "慢"; raceVM.search(sources: [gA]) }
        try? await Task.sleep(nanoseconds: 60_000_000)
        await MainActor.run { raceVM.keyword = "快"; raceVM.search(sources: [gA]) }
        try? await Task.sleep(nanoseconds: 700_000_000)
        let gRaceNames = await MainActor.run { raceVM.hits.map(\.book.name).joined(separator: "|") }
        let gRacePhase = await MainActor.run { raceVM.phase }
        let gRaceDone = await MainActor.run { "\(raceVM.completedCount)/\(raceVM.totalCount)" }
        check("新搜索不被旧结果覆盖", gRaceNames, "结果-快")
        check("竞态结束后为完成态", "\(gRacePhase)", "finished")
        check("旧请求不污染进度", gRaceDone, "1/1")

        // 取消：状态停在已取消，不把半成品当成功。
        let gCancelVM = await MainActor.run {
            GlobalSearchViewModel(settings: gSearchSettings(), searcher: { source, _ in
                try await Task.sleep(nanoseconds: 1_000_000_000)
                return [gBook("不该出现", "", source: source, path: "https://cancel.example/1")]
            }, maxConcurrent: { 2 })
        }
        await MainActor.run { gCancelVM.keyword = "取消"; gCancelVM.search(sources: [gA, gB]) }
        try? await Task.sleep(nanoseconds: 80_000_000)
        await MainActor.run { gCancelVM.cancel() }
        try? await Task.sleep(nanoseconds: 350_000_000)
        let gCancelPhase = await MainActor.run { gCancelVM.phase }
        let gCancelHits = await MainActor.run { gCancelVM.hits.count }
        check("取消后状态为已取消", "\(gCancelPhase)", "cancelled")
        check("取消后没有伪造结果", "\(gCancelHits)", "0")

        // 去重：同词同范围连点只发一轮请求；换关键词才重新搜。
        let dedupeTracker = SearchConcurrencyTracker()
        let dedupeVM = await MainActor.run {
            GlobalSearchViewModel(settings: gSearchSettings(), searcher: { source, keyword in
                await dedupeTracker.begin()
                try? await Task.sleep(nanoseconds: 200_000_000)
                return [gBook(keyword, "作者", source: source, path: "https://dup.example/1")]
            }, maxConcurrent: { 2 })
        }
        await MainActor.run {
            dedupeVM.keyword = "重复"
            dedupeVM.search(sources: [gA])
            dedupeVM.search(sources: [gA])
            dedupeVM.search(sources: [gA])
        }
        try? await Task.sleep(nanoseconds: 400_000_000)
        let dedupeCalls = await dedupeTracker.calls
        check("连点只发一次请求", "\(dedupeCalls)", "1")
        await MainActor.run { dedupeVM.keyword = "换词"; dedupeVM.search(sources: [gA]) }
        try? await Task.sleep(nanoseconds: 400_000_000)
        let dedupeCalls2 = await dedupeTracker.calls
        let dedupeNames = await MainActor.run { dedupeVM.hits.map(\.book.name).joined(separator: "|") }
        check("换关键词会重新搜索", "\(dedupeCalls2)", "2")
        check("换关键词结果同步更新", dedupeNames, "换词")

        // 停用 / 删除的书源即使被硬塞进来也不发起请求。
        let offTracker = SearchConcurrencyTracker()
        let offVM = await MainActor.run {
            GlobalSearchViewModel(settings: gSearchSettings(), searcher: { source, keyword in
                await offTracker.begin()
                return [gBook(keyword, "", source: source, path: "https://off.example/1")]
            }, maxConcurrent: { 2 })
        }
        await MainActor.run { offVM.keyword = "停用"; offVM.search(sources: [gOff]) }
        try? await Task.sleep(nanoseconds: 150_000_000)
        let offCalls = await offTracker.calls
        let offPhase = await MainActor.run { offVM.phase }
        check("停用书源不发起请求", "\(offCalls)", "0")
        check("不可搜索时保持未搜索态", "\(offPhase)", "idle")

        // 指定范围只请求一个书源。
        let singleTracker = SearchConcurrencyTracker()
        let singleVM = await MainActor.run {
            GlobalSearchViewModel(settings: gSearchSettings(), searcher: { source, keyword in
                await singleTracker.begin()
                return [gBook(keyword, "作者", source: source, path: "https://single.example/1")]
            }, maxConcurrent: { 2 })
        }
        await MainActor.run {
            singleVM.keyword = "单源"
            singleVM.scope = .source(gB.id)
            singleVM.search(sources: SearchScopeResolver.resolve(.source(gB.id), all: gAll).sources)
        }
        try? await Task.sleep(nanoseconds: 250_000_000)
        let singleCalls = await singleTracker.calls
        let singleNames = await MainActor.run { Set(singleVM.hits.map(\.sourceName)) }
        check("指定范围只请求一个书源", "\(singleCalls)", "1")
        check("指定范围结果只来自该书源", singleNames.joined(separator: ","), "搜索乙")

        // 清空输入：结果、关键词、状态一起归零，不留上一次的残留。
        await MainActor.run { singleVM.keyword = ""; singleVM.reset() }
        let resetPhase = await MainActor.run { singleVM.phase }
        let resetHits = await MainActor.run { singleVM.hits.count }
        let resetKeyword = await MainActor.run { singleVM.appliedKeyword }
        check("清空后回到未搜索态", "\(resetPhase)", "idle")
        check("清空后结果清空", "\(resetHits)", "0")
        check("清空后不再持有旧关键词", resetKeyword, "")

        // MARK: - M18-H 搜索页重构（历史 / 设置 / 置顶优先级）

        print("M18-H 搜索历史")

        var histList: [String] = []
        histList = SearchHistoryStore.updated(histList, recording: "斗破苍穹", limit: 50)
        histList = SearchHistoryStore.updated(histList, recording: "凡人修仙传", limit: 50)
        histList = SearchHistoryStore.updated(histList, recording: "斗破苍穹", limit: 50)
        check("重复关键词移到最前", histList.joined(separator: ","), "斗破苍穹,凡人修仙传")
        check("重复关键词不产生第二条", "\(histList.count)", "2")

        histList = SearchHistoryStore.updated(histList, recording: "  兜底方案  ", limit: 50)
        check("首尾空格被去掉", histList.first ?? "", "兜底方案")
        histList = SearchHistoryStore.updated(histList, recording: "兜底方案 ", limit: 50)
        check("空格不产生重复记录", "\(histList.count)", "3")
        histList = SearchHistoryStore.updated(histList, recording: "兜底 方案", limit: 50)
        check("内部空格同样按同一词处理", histList.first ?? "", "兜底 方案")
        check("内部空格不新增记录", "\(histList.count)", "3")

        check("空关键词不记录",
              "\(SearchHistoryStore.updated(histList, recording: "", limit: 50).count)", "3")
        check("纯空格不记录",
              "\(SearchHistoryStore.updated(histList, recording: "   ", limit: 50).count)", "3")

        var capList: [String] = []
        for index in 1...55 {
            capList = SearchHistoryStore.updated(capList, recording: "词\(index)", limit: 50)
        }
        check("历史上限 50 条", "\(capList.count)", "50")
        check("最新的排最前", capList.first ?? "", "词55")
        check("超过上限丢弃最旧", capList.last ?? "", "词6")

        // 持久化：写进 UserDefaults 后新建实例（等价于重启 App）仍然读得到。
        let historySuiteName = "swiftread.test.search.history"
        let historySuite = UserDefaults(suiteName: historySuiteName)
        historySuite?.removePersistentDomain(forName: historySuiteName)
        let liveHistory = SearchHistoryStore(defaults: historySuite)
        liveHistory.record("三体")
        liveHistory.record("球状闪电")
        let reloadedHistory = SearchHistoryStore(defaults: historySuite)
        check("重启后历史仍在", reloadedHistory.keywords.joined(separator: ","), "球状闪电,三体")
        liveHistory.clear()
        check("清空立即生效", "\(liveHistory.keywords.count)", "0")
        let clearedHistory = SearchHistoryStore(defaults: historySuite)
        check("清空结果已落盘", "\(clearedHistory.keywords.count)", "0")

        print("M18-H 搜索设置")

        let freshSettings = await MainActor.run { SearchSettingsStore(defaults: nil,
                                                                     history: SearchHistoryStore(defaults: nil)) }
        let freshAll = await MainActor.run { freshSettings.searchAllSources }
        let freshPinned = await MainActor.run { freshSettings.pinnedSourceTypes.map(\.rawValue).joined(separator: ",") }
        let freshExact = await MainActor.run { freshSettings.isExactSearchEnabled }
        let freshScope = await MainActor.run { freshSettings.savedScope }
        check("是否搜索全部书源沿用原默认值", "\(freshAll)", "true")
        check("置顶类型默认小说", freshPinned, "text")
        check("精确搜索默认开启", "\(freshExact)", "true")
        check("默认范围是全部书源", freshScope == .allEnabled ? "全部" : "单源", "全部")

        let singleID = UUID()
        await MainActor.run { freshSettings.record(.source(singleID)) }
        let recordedAll = await MainActor.run { freshSettings.searchAllSources }
        let recordedScope = await MainActor.run { freshSettings.savedScope }
        check("关闭全部书源后被记住", "\(recordedAll)", "false")
        check("单一书源范围可还原", recordedScope == .source(singleID) ? "命中" : "丢失", "命中")

        await MainActor.run { freshSettings.record(.allEnabled) }
        let backAll = await MainActor.run { freshSettings.searchAllSources }
        let keptPreferred = await MainActor.run { freshSettings.preferredSourceID }
        check("重新开启全部书源", "\(backAll)", "true")
        check("上次选的单源仍然保留", keptPreferred == singleID ? "保留" : "丢弃", "保留")

        await MainActor.run {
            freshSettings.togglePinned(.comic)
        }
        let bothPinned = await MainActor.run { freshSettings.pinnedSourceTypes.map(\.rawValue).joined(separator: ",") }
        check("支持多类型置顶", bothPinned, "text,comic")
        await MainActor.run { freshSettings.togglePinned(.text) }
        let comicOnly = await MainActor.run { freshSettings.pinnedSourceTypes.map(\.rawValue).joined(separator: ",") }
        check("支持取消置顶", comicOnly, "comic")
        await MainActor.run { freshSettings.togglePinned(.text) }
        let reordered = await MainActor.run { freshSettings.pinnedSourceTypes.map(\.rawValue).joined(separator: ",") }
        check("置顶顺序按勾选先后", reordered, "comic,text")

        // 设置持久化：等价于重启 App。
        let settingsSuiteName = "swiftread.test.search.settings"
        let settingsSuite = UserDefaults(suiteName: settingsSuiteName)
        settingsSuite?.removePersistentDomain(forName: settingsSuiteName)
        let savedSettings = await MainActor.run {
            SearchSettingsStore(defaults: settingsSuite,
                                history: SearchHistoryStore(defaults: settingsSuite))
        }
        await MainActor.run {
            savedSettings.record(.source(singleID))
            savedSettings.togglePinned(.comic)
            savedSettings.isExactSearchEnabled = false
        }
        let restored = await MainActor.run {
            SearchSettingsStore(defaults: settingsSuite,
                                history: SearchHistoryStore(defaults: settingsSuite))
        }
        let restoredScope = await MainActor.run { restored.savedScope }
        let restoredPinned = await MainActor.run { restored.pinnedSourceTypes.map(\.rawValue).joined(separator: ",") }
        let restoredExact = await MainActor.run { restored.isExactSearchEnabled }
        check("重启后搜索范围保持", restoredScope == .source(singleID) ? "保持" : "丢失", "保持")
        check("重启后置顶类型保持", restoredPinned, "text,comic")
        check("重启后精确搜索保持关闭", "\(restoredExact)", "false")

        // 默认范围与「重启后恢复」：全新设置从全部书源开始，保存过的单源范围能还原。
        let defaultScopeSettings = await MainActor.run { gSearchSettings() }
        let defaultScopeVM = await MainActor.run { GlobalSearchViewModel(settings: defaultScopeSettings) }
        let defaultVMScope = await MainActor.run { defaultScopeVM.scope == .allEnabled ? "全部" : "单源" }
        check("搜索页默认搜索全部书源", defaultVMScope, "全部")

        let rememberedSettings = await MainActor.run { gSearchSettings() }
        await MainActor.run { rememberedSettings.record(.source(singleID)) }
        let rememberedVM = await MainActor.run { GlobalSearchViewModel(settings: rememberedSettings) }
        let rememberedScope = await MainActor.run { rememberedVM.scope == .source(singleID) ? "单源" : "全部" }
        check("记住的单源范围可恢复", rememberedScope, "单源")

        print("M18-H 置顶优先级")

        let textPrioritySource = gSource("文本源", "https://prio-text.example")
        let comicPrioritySource = gSource("漫画源", "https://prio-comic.example", type: 2)
        let audioTypeSource = gSource("音频源", "https://prio-audio.example", type: 1)

        check("文本源识别为小说",
              SearchSourceKind.kind(of: textPrioritySource)?.title ?? "-", "小说")
        check("图片源识别为漫画",
              SearchSourceKind.kind(of: comicPrioritySource)?.title ?? "-", "漫画")
        check("音频源不参与置顶",
              SearchSourceKind.kind(of: audioTypeSource) == nil ? "无类型" : "有类型", "无类型")

        let comicFirst = SearchPriority.ordered([textPrioritySource, comicPrioritySource], pinned: [.comic])
        check("置顶漫画时漫画排在前面", comicFirst.map(\.name).joined(separator: ","), "漫画源,文本源")
        check("未置顶类型不会被过滤", "\(comicFirst.count)", "2")

        let textFirst = SearchPriority.ordered([comicPrioritySource, textPrioritySource], pinned: [.text])
        check("默认置顶小说时小说排在前面", textFirst.map(\.name).joined(separator: ","), "文本源,漫画源")

        let unpinned = SearchPriority.ordered([textPrioritySource, comicPrioritySource], pinned: [])
        check("取消全部置顶保持原有顺序", unpinned.map(\.name).joined(separator: ","), "文本源,漫画源")

        let textA = gSource("文本甲", "https://pa.example")
        let textB = gSource("文本乙", "https://pb.example")
        let comicC = gSource("漫画丙", "https://pc.example", type: 2)
        let stableOrder = SearchPriority.ordered([textA, textB, comicC], pinned: [.comic])
        check("同档内保持原顺序", stableOrder.map(\.name).joined(separator: ","), "漫画丙,文本甲,文本乙")

        let kindMap = SourceKindMap(sources: [textA, comicC])
        let textHit = gHit("书甲", "作者", source: textA, path: "https://pa.example/1")
        let comicHit = gHit("书丙", "作者", source: comicC, path: "https://pc.example/1")
        let orderedHits = SearchPriority.ordered([textHit, comicHit], using: kindMap, pinned: [.comic])
        check("结果按置顶类型重排", orderedHits.map(\.sourceName).joined(separator: ","), "漫画丙,文本甲")
        check("重排不丢结果", "\(orderedHits.count)", "2")
        let orderedHitsOff = SearchPriority.ordered([textHit, comicHit], using: kindMap, pinned: [])
        check("无置顶时结果保持返回顺序",
              orderedHitsOff.map(\.sourceName).joined(separator: ","), "文本甲,漫画丙")

        print("M18-H 搜索页状态与优先级")

        // 只输入不提交：不写历史，也不发请求。
        let idleSettings = await MainActor.run { gSearchSettings() }
        let idleTracker = SearchConcurrencyTracker()
        let idleVM = await MainActor.run {
            GlobalSearchViewModel(settings: idleSettings, searcher: { source, keyword in
                await idleTracker.begin()
                return [gBook(keyword, "作者", source: source, path: "https://h.example/1")]
            }, maxConcurrent: { 1 })
        }
        await MainActor.run { idleVM.keyword = "  只输入  " }
        try? await Task.sleep(nanoseconds: 120_000_000)
        let typedHistory = await MainActor.run { idleSettings.history.keywords.count }
        let typedCalls = await idleTracker.calls
        check("仅输入不写历史", "\(typedHistory)", "0")
        check("仅输入不发起请求", "\(typedCalls)", "0")

        await MainActor.run { idleVM.keyword = "   "; idleVM.search(sources: [textA]) }
        try? await Task.sleep(nanoseconds: 120_000_000)
        let blankHistory = await MainActor.run { idleSettings.history.keywords.count }
        check("纯空格提交不写历史", "\(blankHistory)", "0")

        await MainActor.run { idleVM.keyword = "  斗破苍穹  "; idleVM.search(sources: [textA]) }
        try? await Task.sleep(nanoseconds: 250_000_000)
        let submittedHistory = await MainActor.run { idleSettings.history.keywords.joined(separator: ",") }
        check("提交后写入历史（去首尾空格）", submittedHistory, "斗破苍穹")

        await MainActor.run { idleVM.keyword = "凡人修仙传"; idleVM.search(sources: [textA]) }
        try? await Task.sleep(nanoseconds: 250_000_000)
        let secondHistory = await MainActor.run { idleSettings.history.keywords.joined(separator: ",") }
        check("最新搜索排最前", secondHistory, "凡人修仙传,斗破苍穹")

        await MainActor.run { idleVM.keyword = "斗破苍穹"; idleVM.search(sources: [textA]) }
        try? await Task.sleep(nanoseconds: 250_000_000)
        let reorderedHistory = await MainActor.run { idleSettings.history.keywords.joined(separator: ",") }
        check("重搜历史词只移动不新增", reorderedHistory, "斗破苍穹,凡人修仙传")

        // 置顶类型影响下发顺序：并发位只有一个时，先发的一定是置顶类型。
        let orderSettings = await MainActor.run { gSearchSettings(pinned: [.comic]) }
        let orderTracker = SearchCallOrder()
        let orderVM = await MainActor.run {
            GlobalSearchViewModel(settings: orderSettings, searcher: { source, keyword in
                await orderTracker.record(source.name)
                return [gBook(keyword, "作者", source: source, path: "https://o.example/\(source.name)")]
            }, maxConcurrent: { 1 })
        }
        await MainActor.run {
            orderVM.keyword = "书"
            orderVM.search(sources: [textPrioritySource, comicPrioritySource])
        }
        try? await Task.sleep(nanoseconds: 400_000_000)
        let dispatchOrder = await orderTracker.names.joined(separator: ",")
        let dispatchHits = await MainActor.run { orderVM.hits.count }
        check("置顶类型优先下发", dispatchOrder, "漫画源,文本源")
        check("未置顶类型仍参与搜索", "\(dispatchHits)", "2")

        // 结果展示顺序同样按置顶类型重排；切换置顶不重新发请求。
        // 让文本书源先返回、漫画书源后返回，才能验证「重排」而不是「恰好先到」。
        let displaySettings = await MainActor.run { gSearchSettings(pinned: []) }
        let displayTracker = SearchConcurrencyTracker()
        let comicID = comicPrioritySource.id
        let displayVM = await MainActor.run {
            GlobalSearchViewModel(settings: displaySettings, searcher: { source, keyword in
                await displayTracker.begin()
                try? await Task.sleep(nanoseconds: source.id == comicID ? 120_000_000 : 10_000_000)
                return [gBook(keyword, "作者", source: source, path: "https://d.example/\(source.name)")]
            }, maxConcurrent: { 2 })
        }
        await MainActor.run {
            displayVM.keyword = "书"
            displayVM.search(sources: [textPrioritySource, comicPrioritySource])
        }
        try? await Task.sleep(nanoseconds: 400_000_000)
        let plainOrder = await MainActor.run { displayVM.hits.map(\.sourceName).joined(separator: ",") }
        let callsBeforePin = await displayTracker.calls
        check("未置顶时保持返回顺序", plainOrder, "文本源,漫画源")
        await MainActor.run { displaySettings.togglePinned(.comic) }
        let pinnedOrder = await MainActor.run { displayVM.hits.map(\.sourceName).joined(separator: ",") }
        let callsAfterPin = await displayTracker.calls
        check("置顶后结果按类型重排", pinnedOrder, "漫画源,文本源")
        check("置顶不重新请求网络", "\(callsAfterPin)", "\(callsBeforePin)")

        // 精确搜索来自持久化设置：默认开启时只留完整匹配，关闭后全部恢复。
        let exactSettings = await MainActor.run { gSearchSettings(exact: true) }
        let exactDefaultVM = await MainActor.run {
            GlobalSearchViewModel(settings: exactSettings, searcher: { source, _ in
                [gBook("三体", "刘慈欣", source: source, path: "https://ed.example/1"),
                 gBook("三体全集", "刘慈欣", source: source, path: "https://ed.example/2")]
            }, maxConcurrent: { 1 })
        }
        let exactDefaultFlag = await MainActor.run { exactDefaultVM.exactSearch }
        await MainActor.run { exactDefaultVM.keyword = "三体"; exactDefaultVM.search(sources: [textA]) }
        try? await Task.sleep(nanoseconds: 250_000_000)
        let exactDefaultHits = await MainActor.run { exactDefaultVM.hits.count }
        let exactDefaultHidden = await MainActor.run { exactDefaultVM.hiddenByExactCount }
        check("精确搜索默认开启", "\(exactDefaultFlag)", "true")
        check("默认精确过滤生效", "\(exactDefaultHits)", "1")
        check("被过滤条数可见", "\(exactDefaultHidden)", "1")
        await MainActor.run { exactDefaultVM.exactSearch = false }
        let exactPersisted = await MainActor.run { exactSettings.isExactSearchEnabled }
        let exactOffHits = await MainActor.run { exactDefaultVM.hits.count }
        check("关闭精确搜索立即落盘", "\(exactPersisted)", "false")
        check("关闭精确搜索恢复全部结果", "\(exactOffHits)", "2")

    }
}
