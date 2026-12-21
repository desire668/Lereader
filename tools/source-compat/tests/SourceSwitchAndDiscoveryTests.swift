import Foundation
import SwiftData
import CryptoKit
import JavaScriptCore
import CoreFoundation

extension UnitTests {
    @MainActor
    static func runSourceSwitchAndDiscoveryTests() async {
        print("半屏换源（M18-C3）")

        let swA = sampleSource(name: "书源甲", url: "https://switch-a.example")
        let swB = sampleSource(name: "书源乙", url: "https://switch-b.example")
        let swC = sampleSource(name: "书源丙", url: "https://switch-c.example")
        let swD = sampleSource(name: "书源丁", url: "https://switch-d.example")
        let swOff = sampleSource(name: "停用源", url: "https://switch-off.example", enabled: false)

        let dupHits = [remoteBook("斗破苍穹", author: "天蚕土豆", source: swB,
                                  chapter: "第1663章 新书大主宰已发"),
                       remoteBook("斗破苍穹", author: "天蚕土豆", source: swB,
                                  chapter: "第1663章 新书大主宰已发")]
        let rematchHits = [remoteBook("斗破苍穹", author: "某同人作者", source: swC)]

        let switchVM = await makeSwitchVM(searcher: { source, _ in
            switch source.sourceURL {
            case swB.sourceURL: return dupHits
            case swC.sourceURL: return rematchHits
            default: return []
            }
        })
        await switchVM.begin(sources: [swA, swB, swC, swD, swOff])
        try? await Task.sleep(nanoseconds: 400_000_000)
        let vmPhase = await switchVM.phase
        check("搜索结束进入完成态", "\(vmPhase)", "completed")
        let vmTotal = await switchVM.totalCount
        check("当前来源与停用源不占搜索任务", "\(vmTotal)", "3")
        let vmDone = await switchVM.completedCount
        check("完成任务数与任务总数一致", "\(vmDone)", "3")
        let vmFound = await switchVM.foundCount
        check("同名不同作者被过滤", "\(vmFound)", "1")
        let vmRows = await switchVM.rows
        check("当前来源占一行且置顶", "\(vmRows.count)-\(vmRows.first?.isCurrent ?? false)", "2-true")
        check("当前来源书名与最新章", "\(vmRows.first?.sourceName ?? "")|\(vmRows.first?.chapterText ?? "")",
              "书源甲|第1655章 尾声")
        check("结果只带书源名与最新章节",
              "\(vmRows.last?.sourceName ?? "")|\(vmRows.last?.chapterText ?? "")",
              "书源乙|第1663章 新书大主宰已发")
        check("同一书源同一本书不重复", "\(vmRows.filter { $0.sourceURL == swB.sourceURL }.count)", "1")
        let vmProgress = await switchVM.progressFraction
        check("进度分数完整", String(format: "%.2f", vmProgress), "1.00")

        // 搜索页没带最新章节：按需拉目标目录；拉不到显示「暂无章节信息」。
        let tocHit = [remoteBook("斗破苍穹", author: "天蚕土豆", source: swB, chapter: "")]
        let tocLoaded = await makeSwitchVM(searcher: { source, _ in
            source.sourceURL == swB.sourceURL ? tocHit : []
        }, toc: { _, _ in ["第一章 陨落的天才", "第1663章 新书大主宰已发"] })
        await tocLoaded.begin(sources: [swA, swB])
        try? await Task.sleep(nanoseconds: 400_000_000)
        let tocRows = await tocLoaded.rows
        check("无目录摘要时回落到目标目录最后一章", tocRows.last?.chapterText ?? "",
              "第1663章 新书大主宰已发")

        let tocFailed = await makeSwitchVM(searcher: { source, _ in
            [remoteBook("斗破苍穹", author: "天蚕土豆", source: source, chapter: "")]
        }, toc: { _, _ in throw URLError(.timedOut) })
        await tocFailed.begin(sources: [swA, swB])
        try? await Task.sleep(nanoseconds: 400_000_000)
        let failedRows = await tocFailed.rows
        check("目录取不到时显示暂无章节信息", failedRows.last?.chapterText ?? "", "暂无章节信息")

        // 停止：取消未完成任务，保留已有结果。
        let slowVM = await makeSwitchVM(searcher: { source, _ in
            try await Task.sleep(nanoseconds: 1_500_000_000)
            return [remoteBook("斗破苍穹", author: "天蚕土豆", source: source, chapter: "慢结果")]
        })
        await slowVM.begin(sources: [swA, swB, swC])
        try? await Task.sleep(nanoseconds: 80_000_000)
        await slowVM.stop()
        let stopPhase = await slowVM.phase
        check("停止后状态为已停止", "\(stopPhase)", "stopped")

        // 重新搜索：清空上一轮结果与进度。
        await switchVM.restart(sources: [swA, swB])
        try? await Task.sleep(nanoseconds: 300_000_000)
        let restartRows = await switchVM.rows
        check("重新搜索不混入上一轮结果", "\(restartRows.count)", "2")

        // 只点当前来源：不产生换源。
        await switchVM.select(restartRows[0]) { _, _ in 999 }
        let afterCurrent = await switchVM.phase
        check("点击当前来源不触发换源", "\(afterCurrent)", "completed")

        // 正常换源：成功状态与章节数。
        await switchVM.select(restartRows[1]) { _, _ in 1663 }
        let okPhase = await switchVM.phase
        check("换源成功状态", "\(okPhase)", "switchSucceeded")
        let okName = await switchVM.switchedSourceName
        let okCount = await switchVM.switchedChapterCount
        check("成功后记录来源与章数", "\(okName ?? "")|\(okCount)", "书源乙|1663")

        // 换源失败：保留搜索结果，可重试。
        let failVM = await makeSwitchVM(searcher: { source, _ in
            [remoteBook("斗破苍穹", author: "天蚕土豆", source: source,
                        chapter: "第1663章 新书大主宰已发")]
        })
        await failVM.begin(sources: [swA, swB])
        try? await Task.sleep(nanoseconds: 300_000_000)
        let failRows = await failVM.rows
        await failVM.select(failRows[1]) { _, _ in throw RemoteSourceSwitchError.tocEmpty }
        let failPhase = await failVM.phase
        check("换源失败状态", "\(failPhase)", "switchFailed")
        let failText = await failVM.failureText ?? ""
        checkContains("失败提示保留原书源", failText, "已保留原书源")
        let failRowCount = await failVM.rows.count
        check("失败后结果仍可重试", "\(failRowCount)", "2")

        // 没有其他可用书源。
        let emptyVM = await makeSwitchVM(searcher: { _, _ in [] })
        await emptyVM.begin(sources: [swA, swOff])
        let emptyPhase = await emptyVM.phase
        check("没有候选来源时为失败态", "\(emptyPhase)", "failed")
        let emptyText = await emptyVM.failureText ?? ""
        checkContains("没有候选来源的提示", emptyText, "没有其他可用书源")

        // 13. 首末章挑选：跳过封面、封底与前置内容
        let jianlai = ["剑来", "知我", "剑来", "少年无恙", "浩然天下堪舆图",
                       "第一卷 笼中雀", "第一章 惊蛰", "第二章 开门",
                       "第一千二百七十四章 也曾少年思无邪", "封底"]
        let span = ChapterSpan.resolve(from: jianlai)
        check("首章跳过前置内容", span.first ?? "nil", "第一章 惊蛰")
        check("末章跳过封底", span.last ?? "nil", "第一千二百七十四章 也曾少年思无邪")

        let plain = ChapterSpan.resolve(from: ["第一章 起", "第二章 承", "第三章 转"])
        check("无边界页时取首项", plain.first ?? "nil", "第一章 起")
        check("无边界页时取末项", plain.last ?? "nil", "第三章 转")

        let unnumbered = ChapterSpan.resolve(from: ["序章", "尾声"])
        check("没有章节号时取首项", unnumbered.first ?? "nil", "序章")
        check("没有章节号时取末项", unnumbered.last ?? "nil", "尾声")

        let onlyBoundary = ChapterSpan.resolve(from: ["封面", "封底"])
        check("全是边界页时回退原始", onlyBoundary.first ?? "nil", "封面")
        check("全是边界页时末项回退", onlyBoundary.last ?? "nil", "封底")

        let emptySpan = ChapterSpan.resolve(from: [])
        check("空目录无首章", emptySpan.first ?? "nil", "nil")
        check("空目录无末章", emptySpan.last ?? "nil", "nil")

        let singleSpan = ChapterSpan.resolve(from: ["第一章 唯一"])
        check("单章首末相同", (singleSpan.first ?? "") == (singleSpan.last ?? "") ? "same" : "diff", "same")

        check("英文 Chapter 也识别", ChapterSpan.isChapterLike("Chapter 12 The End") ? "yes" : "no", "yes")
        check("封面被识别为边界页", ChapterSpan.isBoundaryPage("封面") ? "yes" : "no", "yes")
        check("正文标题不是边界页", ChapterSpan.isBoundaryPage("第一章 惊蛰") ? "yes" : "no", "no")

        // 阿拉伯数字编号（漫画源常见「001 穿越成烂人」）不能被漏判，
        // 否则会退回目录首末项，把中间的公告当成首章 / 最新章。
        let numberedComic = ["人设物料", "预告！", "001 穿越成烂人", "002 绝杀开新局",
                             "006扶腰壮胆韩良臣", "单行本第二卷发售！", "231 落雕"]
        check("阿拉伯编号识别为首章",
              ChapterSpan.isChapterLike("001 穿越成烂人") ? "yes" : "no", "yes")
        check("无空格编号也识别",
              ChapterSpan.isChapterLike("006扶腰壮胆韩良臣") ? "yes" : "no", "yes")
        check("第N话漫画章节识别",
              ChapterSpan.isChapterLike("第1话 征服这城市的女人吧") ? "yes" : "no", "yes")
        let comicSpan = ChapterSpan.resolve(from: numberedComic)
        check("漫画首章不取公告", comicSpan.first ?? "nil", "001 穿越成烂人")
        check("漫画最新章不取公告", comicSpan.last ?? "nil", "231 落雕")
        check("日期类标题不误判为章节",
              ChapterSpan.isChapterLike("2026年12月13日") ? "yes" : "no", "no")

        // TXT 超长章节续段：标题只能从原章名重建，不能逐段叠加「（续）」。
        let oversizedTXTBody = String(repeating: "这是一段很长的正文。\n", count: 2000)
        let longTXT = "第一章 收伏\n" + oversizedTXTBody
        if let longIndex = try? TXTIndexer.index(data: Data(longTXT.utf8)) {
            let titles = longIndex.chapters.map(\.title)
            check("超长章节产生续段", "\(titles.count > 1)", "true")
            check("续段标题从原章名重建", titles.count > 1 ? titles[1] : "nil", "第一章 收伏（续）")
            check("第三段序号递增", titles.count > 2 ? titles[2] : "nil", "第一章 收伏（续 2）")
            let duplicated = titles.contains { $0.components(separatedBy: "（续）").count > 2 }
            check("续段不重复叠加", "\(duplicated)", "false")
            check("续段被识别为续章",
                  ChapterSpan.isContinuationTitle(titles.count > 1 ? titles[1] : "") ? "yes" : "no", "yes")
            let longSpan = ChapterSpan.resolve(from: titles)
            check("首末章跳过续段", longSpan.last ?? "nil", "第一章 收伏")
        } else {
            check("超长章节索引", "failed", "ok")
        }

        // 8. 多张图片对应关系：不同路径必须得到不同资源标识（缓存不串图）
        let keyA = imageKey("../pic/one.png")
        let keyB = imageKey("../pic/two.png")
        check("不同图片得到不同标识", "\(keyA != keyB)", "true")
        check("同一图片标识稳定", "\(keyA == imageKey("../pic/one.png"))", "true")
        check("同名不同目录不混用",
              "\(imageKey("../pic/a.png") != imageKey("../other/a.png"))", "true")

        check("末尾追加不算乱序",
              "\(RemoteCatalogDiff.longestIncreasingSubsequence([0, 1, 2, 3]).count)", "4")
        check("交换两章只有一个乱序项",
              "\(RemoteCatalogDiff.longestIncreasingSubsequence([0, 2, 1]).count)", "2")
        check("逆序只需保留一个",
              "\(RemoteCatalogDiff.longestIncreasingSubsequence([2, 1, 0]).count)", "1")

        // 16. 发现页：已启用书源过滤、关键词搜索、置顶排序（M18-E）
        print("发现页（M18-E）")

        func discoverSource(_ name: String, url: String, group: String = "",
                            comment: String = "", enabled: Bool = true,
                            type: Int = 0, exploreURL: String? = nil) -> BookSource {
            BookSource(id: UUID(), name: name, group: group, sourceURL: url, type: type,
                       enabled: enabled, enabledExplore: true,
                       exploreURL: exploreURL ?? (url + "/explore"),
                       searchURL: "https://demo.example/search?q={{key}}", header: "",
                       comment: comment, weight: 0, lastUpdateTime: 0,
                       importedAt: Date(), collectionName: nil,
                       rawJSON: Data(#"{"bookSourceType":\#(type)}"#.utf8))
        }

        let srcAlpha = discoverSource("速读谷子", url: "https://alpha.example", group: "精品")
        let srcBeta = discoverSource("松鹤阅读", url: "https://beta.example", group: "综合", comment: "稳定")
        let srcGamma = discoverSource("书旗小说", url: "https://gamma.example", group: "精品")
        let srcOff = discoverSource("已停用源", url: "https://off.example", enabled: false)
        let srcAudio = discoverSource("听书源", url: "https://audio.example", type: 1)
        let allSources = [srcAlpha, srcBeta, srcGamma, srcOff, srcAudio]

        let visibleAll = DiscoverSourceCatalog.visibleSources(all: allSources, query: "", pinnedKeys: [])
        check("只显示已启用文本书源", "\(visibleAll.count)", "3")
        check("禁用书源不可见", "\(visibleAll.contains { $0.sourceURL == srcOff.sourceURL })", "false")
        check("非文本书源不可见", "\(visibleAll.contains { $0.sourceURL == srcAudio.sourceURL })", "false")
        check("保持书源原有顺序",
              visibleAll.map(\.name).joined(separator: "|"), "速读谷子|松鹤阅读|书旗小说")

        check("按名称搜索",
              DiscoverSourceCatalog.visibleSources(all: allSources, query: "速读", pinnedKeys: []).map(\.name).joined(separator: "|"),
              "速读谷子")
        check("按分组搜索",
              DiscoverSourceCatalog.visibleSources(all: allSources, query: "精品", pinnedKeys: []).map(\.name).joined(separator: "|"),
              "速读谷子|书旗小说")
        check("按备注搜索",
              DiscoverSourceCatalog.visibleSources(all: allSources, query: "稳定", pinnedKeys: []).map(\.name).joined(separator: "|"),
              "松鹤阅读")
        let alphaHits = DiscoverSourceCatalog.visibleSources(
            all: [discoverSource("Alpha Read", url: "https://x.example")],
            query: "alpha", pinnedKeys: []).count
        check("搜索忽略大小写", "\(alphaHits)", "1")
        let trimmedHits = DiscoverSourceCatalog.visibleSources(
            all: allSources, query: "  速读  ", pinnedKeys: []).count
        check("搜索忽略首尾空格", "\(trimmedHits)", "1")
        let disabledHits = DiscoverSourceCatalog.visibleSources(
            all: allSources, query: "已停用", pinnedKeys: []).count
        check("搜索不会搜出禁用书源", "\(disabledHits)", "0")
        let noHits = DiscoverSourceCatalog.visibleSources(
            all: allSources, query: "不存在的书源", pinnedKeys: []).count
        check("没有匹配时为空", "\(noHits)", "0")
        let clearedHits = DiscoverSourceCatalog.visibleSources(
            all: allSources, query: "   ", pinnedKeys: []).count
        check("清空搜索恢复全部", "\(clearedHits)", "3")

        // 置顶：顺序来自置顶记录，未置顶保持原序
        let pinAlpha = srcAlpha.dedupeKey
        let pinGamma = srcGamma.dedupeKey
        let pinnedOnce = DiscoverSourceCatalog.visibleSources(all: allSources, query: "",
                                                              pinnedKeys: [pinGamma])
        check("置顶书源排最前", pinnedOnce.map(\.name).joined(separator: "|"),
              "书旗小说|速读谷子|松鹤阅读")
        let pinnedTwice = DiscoverSourceCatalog.visibleSources(all: allSources, query: "",
                                                               pinnedKeys: [pinGamma, pinAlpha])
        check("多个置顶保持置顶顺序", pinnedTwice.map(\.name).joined(separator: "|"),
              "书旗小说|速读谷子|松鹤阅读")

        var pins: [String] = []
        pins = DiscoverPinnedSources.toggled(pinAlpha, in: pins)
        pins = DiscoverPinnedSources.toggled(pinGamma, in: pins)
        check("置顶记录保持用户顺序", pins.joined(separator: ","), "\(pinAlpha),\(pinGamma)")
        pins = DiscoverPinnedSources.toggled(pinAlpha, in: pins)
        check("再次置顶即取消", pins.joined(separator: ","), pinGamma)
        check("取消置顶后回到自然顺序",
              DiscoverSourceCatalog.visibleSources(all: allSources, query: "", pinnedKeys: pins)
                .map(\.name).joined(separator: "|"),
              "书旗小说|速读谷子|松鹤阅读")
        check("置顶键不重复",
              "\(DiscoverPinnedSources.toggled(pinGamma, in: [pinGamma]).filter { $0 == pinGamma }.count)", "0")

        // 禁用：记录保留、不参与排序；重新启用恢复位置
        let disabledAlpha = discoverSource("速读谷子", url: "https://alpha.example", enabled: false)
        let withDisabled = [disabledAlpha, srcBeta, srcGamma]
        check("置顶书源被禁用后隐藏",
              DiscoverSourceCatalog.visibleSources(all: withDisabled, query: "", pinnedKeys: [pinAlpha])
                .map(\.name).joined(separator: "|"),
              "松鹤阅读|书旗小说")
        check("禁用不删除置顶记录",
              DiscoverSourceCatalog.cleanedPinnedKeys([pinAlpha, pinGamma], allSources: withDisabled)
                .joined(separator: ","),
              "\(pinAlpha),\(pinGamma)")
        check("重新启用后恢复置顶位置",
              DiscoverSourceCatalog.visibleSources(all: allSources, query: "", pinnedKeys: [pinAlpha, pinGamma])
                .map(\.name).joined(separator: "|"),
              "速读谷子|书旗小说|松鹤阅读")
        check("删除书源后清理置顶记录",
              DiscoverSourceCatalog.cleanedPinnedKeys([pinAlpha, pinGamma], allSources: [srcBeta])
                .joined(separator: ","), "")
        check("同名但地址不同的书源各自独立",
              "\(srcAlpha.dedupeKey != discoverSource("速读谷子", url: "https://alpha2.example").dedupeKey)", "true")

        // 置顶偏好落盘
        let pinSuite = "M18E-Tests-\(UUID().uuidString)"
        if let pinDefaults = UserDefaults(suiteName: pinSuite) {
            DiscoverPinnedSources.save([pinAlpha, pinGamma], to: pinDefaults)
            check("置顶写入 UserDefaults",
                  DiscoverPinnedSources.load(from: pinDefaults).joined(separator: ","),
                  "\(pinAlpha),\(pinGamma)")
            UserDefaults().removePersistentDomain(forName: pinSuite)
        }

        // 17. 单书源分类页状态：分类隔离、竞态、禁用即停
        actor CallLog {
            private var categoriesCalls = 0
            private var booksCalls: [String] = []
            func noteCategories() { categoriesCalls += 1 }
            func noteBooks(_ name: String) { booksCalls.append(name) }
            var books: [String] { booksCalls }
            var categoryCount: Int { categoriesCalls }
        }

        func browseCategories() -> [BookSourceCategory] {
            [BookSourceCategory(name: "玄幻", url: "https://demo.example/1"),
             BookSourceCategory(name: "都市", url: "https://demo.example/2")]
        }

        let browseLog = CallLog()
        let browseVM = await MainActor.run {
            SourceBrowseViewModel(source: srcAlpha,
                                  defaults: UserDefaults(suiteName: "M18E-browse-\(UUID().uuidString)")!,
                                  categoriesLoader: { _ in
                                      await browseLog.noteCategories()
                                      return browseCategories()
                                  },
                                  booksLoader: { category, _, _, _ in
                                      await browseLog.noteBooks(category.name)
                                      // 都市故意慢，用来制造「旧请求晚到」的竞态
                                      if category.name == "都市" {
                                          try await Task.sleep(nanoseconds: 300_000_000)
                                      }
                                      return [RemoteBook(sourceID: srcAlpha.id, name: "书-\(category.name)",
                                                         author: "作者", kind: "", intro: "",
                                                         coverURL: "", bookURL: "https://demo.example/b/\(category.name)",
                                                         lastChapter: "")]
                                  })
        }
        await browseVM.start()
        let firstCategory = await browseVM.selectedCategory?.name ?? "nil"
        check("默认选中第一个可请求分类", firstCategory, "玄幻")
        let firstBooks = await browseVM.books.map(\.name).joined(separator: ",")
        check("默认分类加载书籍", firstBooks, "书-玄幻")

        // 竞态：先切到慢分类（都市），80ms 后再切回快分类（玄幻），
        // 慢请求晚到必须被丢弃，最终不能停在旧分类的书上。
        let slowSwitch = Task { await browseVM.select(BookSourceCategory(name: "都市", url: "https://demo.example/2")) }
        try? await Task.sleep(nanoseconds: 80_000_000)
        await browseVM.select(BookSourceCategory(name: "玄幻", url: "https://demo.example/1"))
        let fastBooks = await browseVM.books.map(\.name).joined(separator: ",")
        check("快分类立即显示", fastBooks, "书-玄幻")
        _ = await slowSwitch.value
        try? await Task.sleep(nanoseconds: 100_000_000)
        let raceBooks = await browseVM.books.map(\.name).joined(separator: ",")
        check("旧分类结果不覆盖新分类", raceBooks, "书-玄幻")
        let raceCategory = await browseVM.selectedCategory?.name ?? "nil"
        check("竞态后选中分类正确", raceCategory, "玄幻")
        let callList = await browseLog.books
        // 玄幻(初始) + 都市(切换)；切回玄幻直接恢复分页状态，不再重新请求。
        check("切回已加载分类不重复请求", "\(callList.count)", "2")

        // 分页状态恢复：切回玄幻时书籍原样回来，页码进度保留
        let restoredBooks = await browseVM.books.map(\.name).joined(separator: ",")
        check("切回分类恢复已加载书籍", restoredBooks, "书-玄幻")
        let restoredHasMore = await MainActor.run { browseVM.hasMore }
        check("切回分类保留翻页进度", "\(restoredHasMore)", "true")

        // 禁用：停止请求、清空数据
        await MainActor.run { browseVM.markSourceUnavailable() }
        let unavailable = await MainActor.run { browseVM.isUnavailable }
        check("书源禁用后进入不可用状态", "\(unavailable)", "true")
        await browseVM.select(BookSourceCategory(name: "都市", url: "https://demo.example/2"))
        let afterDisableCalls = await browseLog.books.count
        check("禁用后不再发请求", "\(afterDisableCalls)", "2")
        let clearedBooks = await browseVM.books.count
        check("禁用后清空书籍", "\(clearedBooks)", "0")

        // 记住上次分类
        let browseSuite = "M18E-restore-\(UUID().uuidString)"
        let restoreDefaults = UserDefaults(suiteName: browseSuite)!
        restoreDefaults.set("都市", forKey: "discover.category.\(srcAlpha.dedupeKey)")
        let restoreVM = await MainActor.run {
            SourceBrowseViewModel(source: srcAlpha, defaults: restoreDefaults,
                                  categoriesLoader: { _ in browseCategories() },
                                  booksLoader: { category, _, _, _ in
                                      [RemoteBook(sourceID: srcAlpha.id, name: "书-\(category.name)",
                                                  author: "", kind: "", intro: "", coverURL: "",
                                                  bookURL: "https://demo.example/b/\(category.name)",
                                                  lastChapter: "")]
                                  })
        }
        await restoreVM.start()
        let restoredCategory = await restoreVM.selectedCategory?.name ?? "nil"
        check("返回同一书源恢复上次分类", restoredCategory, "都市")
        UserDefaults().removePersistentDomain(forName: browseSuite)

        // 18. 发现页无限滚动分页：逐页追加、去重、并发保护、失败重试、状态隔离
        actor PageLog {
            private var pages: [Int] = []
            func note(_ page: Int) { pages.append(page) }
            var recorded: [Int] { pages }
        }

        func pgPageBooks(_ source: BookSource, _ tag: String, from: Int, to: Int) -> [RemoteBook] {
            (from..<to).map { i in
                RemoteBook(sourceID: source.id, name: "书-\(tag)-\(i)", author: "作者", kind: "",
                           intro: "", coverURL: "", bookURL: "https://demo.example/b/\(tag)/\(i)",
                           lastChapter: "")
            }
        }

        let pgPageLog = PageLog()
        let pgPageVM = await MainActor.run {
            SourceBrowseViewModel(source: srcAlpha,
                                  defaults: UserDefaults(suiteName: "M18E-page-\(UUID().uuidString)")!,
                                  categoriesLoader: { _ in
                                      [BookSourceCategory(name: "排行", url: "https://demo.example/rank_{{page}}.html")]
                                  },
                                  booksLoader: { _, source, page, _ in
                                      await pgPageLog.note(page)
                                      switch page {
                                      case 1: return pgPageBooks(source, "p", from: 0, to: 20)
                                      case 2: return pgPageBooks(source, "p", from: 20, to: 40)
                                      case 3: return pgPageBooks(source, "p", from: 40, to: 60)
                                      default: throw BookSourceServiceError.emptyResult
                                      }
                                  })
        }
        await pgPageVM.start()
        let pgPage1Count = await pgPageVM.books.count
        check("分页第一页加载", "\(pgPage1Count)", "20")
        let pgPage1HasMore = await pgPageVM.hasMore
        check("第一页后还有更多", "\(pgPage1HasMore)", "true")

        await pgPageVM.loadMore()
        let pgPage2Count = await pgPageVM.books.count
        check("滚动加载第二页", "\(pgPage2Count)", "40")
        let pgAfterPage2 = await pgPageLog.recorded
        check("第二页请求页码递增", "\(pgAfterPage2)", "[1, 2]")

        await pgPageVM.loadMore()
        let pgPage3Count = await pgPageVM.books.count
        check("继续加载第三页", "\(pgPage3Count)", "60")
        let pgPage3IDs = await pgPageVM.books.map(\.id)
        check("逐页追加无重复书籍", "\(Set(pgPage3IDs).count)", "60")

        await pgPageVM.loadMore()
        let pgEndHasMore = await pgPageVM.hasMore
        let pgEndCount = await pgPageVM.books.count
        check("到达最后一页停止", "\(pgEndHasMore)", "false")
        check("到头时保留已有书籍", "\(pgEndCount)", "60")
        await pgPageVM.loadMore()
        let pgFinalCalls = await pgPageLog.recorded
        check("没有更多后不再发请求", "\(pgFinalCalls)", "[1, 2, 3, 4]")

        // 下一页整页都是已加载过的书（站点重复返回旧内容）→ 去重后判定到头
        let pgDupLog = PageLog()
        let pgDupVM = await MainActor.run {
            SourceBrowseViewModel(source: srcAlpha,
                                  defaults: UserDefaults(suiteName: "M18E-dup-\(UUID().uuidString)")!,
                                  categoriesLoader: { _ in
                                      [BookSourceCategory(name: "重复", url: "https://demo.example/dup_{{page}}.html")]
                                  },
                                  booksLoader: { _, source, page, _ in
                                      await pgDupLog.note(page)
                                      if page == 1 { return pgPageBooks(source, "d", from: 0, to: 20) }
                                      return pgPageBooks(source, "d", from: 0, to: 20)
                                  })
        }
        await pgDupVM.start()
        await pgDupVM.loadMore()
        let pgDupCount = await pgDupVM.books.count
        let pgDupHasMore = await pgDupVM.hasMore
        check("下一页重复书籍去重", "\(pgDupCount)", "20")
        check("重复页判定没有更多", "\(pgDupHasMore)", "false")

        // 并发保护：快速滑动连续触发只发一次请求
        let pgSlowLog = PageLog()
        let pgSlowVM = await MainActor.run {
            SourceBrowseViewModel(source: srcAlpha,
                                  defaults: UserDefaults(suiteName: "M18E-slow-\(UUID().uuidString)")!,
                                  categoriesLoader: { _ in
                                      [BookSourceCategory(name: "慢页", url: "https://demo.example/slow_{{page}}.html")]
                                  },
                                  booksLoader: { _, source, page, _ in
                                      await pgSlowLog.note(page)
                                      if page == 1 { return pgPageBooks(source, "s", from: 0, to: 20) }
                                      if page == 2 {
                                          try await Task.sleep(nanoseconds: 150_000_000)
                                          return pgPageBooks(source, "s", from: 20, to: 40)
                                      }
                                      throw BookSourceServiceError.emptyResult
                                  })
        }
        await pgSlowVM.start()
        async let firstLoad = pgSlowVM.loadMore()
        async let secondLoad = pgSlowVM.loadMore()
        _ = await (firstLoad, secondLoad)
        let pgSlowCalls = await pgSlowLog.recorded
        let pgSlowCount = await pgSlowVM.books.count
        check("并发触发只请求一次下一页", "\(pgSlowCalls)", "[1, 2]")
        check("并发下书籍不重复", "\(pgSlowCount)", "40")

        // 失败：保留已有书籍，滚动不自动重试，手动重试恢复
        let pgFailLog = PageLog()
        let pgFailVM = await MainActor.run {
            SourceBrowseViewModel(source: srcAlpha,
                                  defaults: UserDefaults(suiteName: "M18E-fail-\(UUID().uuidString)")!,
                                  categoriesLoader: { _ in
                                      [BookSourceCategory(name: "会挂", url: "https://demo.example/fail_{{page}}.html")]
                                  },
                                  booksLoader: { _, source, page, _ in
                                      await pgFailLog.note(page)
                                      let page2Tries = await pgFailLog.recorded.filter { $0 == 2 }.count
                                      if page == 1 { return pgPageBooks(source, "f", from: 0, to: 20) }
                                      if page == 2 && page2Tries == 1 {
                                          throw BookSourceServiceError.ruleFailed("网络错误")
                                      }
                                      if page == 2 { return pgPageBooks(source, "f", from: 20, to: 40) }
                                      throw BookSourceServiceError.emptyResult
                                  })
        }
        await pgFailVM.start()
        await pgFailVM.loadMore()
        let pgFailCount = await pgFailVM.books.count
        let pgFailError = await pgFailVM.nextPageError
        check("下一页失败保留已有书籍", "\(pgFailCount)", "20")
        check("下一页失败给出重试标记", "\(pgFailError?.isEmpty == false)", "true")
        await pgFailVM.loadMore()
        let pgFailCalls = await pgFailLog.recorded
        check("失败后滚动不自动重试", "\(pgFailCalls)", "[1, 2]")
        await pgFailVM.retryNextPage()
        let pgRetryCount = await pgFailVM.books.count
        let pgRetryError = await pgFailVM.nextPageError
        check("手动重试成功追加下一页", "\(pgRetryCount)", "40")
        check("重试成功后清除失败标记", "\(pgRetryError == nil)", "true")

        // 分类隔离：每个分类独立页码，切走再切回恢复进度
        actor KeyLog {
            private var keys: [String] = []
            func note(_ key: String) { keys.append(key) }
            var recorded: [String] { keys }
        }
        let pgIsoLog = KeyLog()
        let pgIsoVM = await MainActor.run {
            SourceBrowseViewModel(source: srcAlpha,
                                  defaults: UserDefaults(suiteName: "M18E-iso-\(UUID().uuidString)")!,
                                  categoriesLoader: { _ in
                                      [BookSourceCategory(name: "玄幻", url: "https://demo.example/rank_{{page}}.html"),
                                       BookSourceCategory(name: "都市", url: "https://demo.example/city_{{page}}.html")]
                                  },
                                  booksLoader: { category, source, page, _ in
                                      await pgIsoLog.note("\(category.name)#\(page)")
                                      if page > 2 { throw BookSourceServiceError.emptyResult }
                                      let base = category.name == "玄幻" ? 0 : 100
                                      let start = base + (page - 1) * 20
                                      return pgPageBooks(source, category.name, from: start, to: start + 20)
                                  })
        }
        await pgIsoVM.start()
        await pgIsoVM.loadMore()
        await pgIsoVM.select(BookSourceCategory(name: "都市", url: "https://demo.example/city_{{page}}.html"))
        let pgIsoCityCount = await pgIsoVM.books.count
        check("切换分类显示新分类第一页", "\(pgIsoCityCount)", "20")
        let pgIsoCityFirst = await pgIsoVM.books.first?.name ?? ""
        check("新分类是自己的书", pgIsoCityFirst, "书-都市-100")
        await pgIsoVM.loadMore()
        let pgIsoCityPage2 = await pgIsoVM.books.count
        check("新分类独立翻页", "\(pgIsoCityPage2)", "40")
        await pgIsoVM.select(BookSourceCategory(name: "玄幻", url: "https://demo.example/rank_{{page}}.html"))
        let pgIsoBackCount = await pgIsoVM.books.count
        check("切回原分类恢复分页状态", "\(pgIsoBackCount)", "40")
        await pgIsoVM.loadMore()
        let pgIsoEndHasMore = await pgIsoVM.hasMore
        check("恢复后页码接着走", "\(pgIsoEndHasMore)", "false")
        let pgIsoKeys = await pgIsoLog.recorded
        check("各分类页码请求独立", "\(pgIsoKeys)", "[\"玄幻#1\", \"玄幻#2\", \"都市#1\", \"都市#2\", \"玄幻#3\"]")

        // 单页分类：地址不随页码变化，不再发无效请求
        let pgSingleLog = PageLog()
        let pgSingleVM = await MainActor.run {
            SourceBrowseViewModel(source: srcAlpha,
                                  defaults: UserDefaults(suiteName: "M18E-single-\(UUID().uuidString)")!,
                                  categoriesLoader: { _ in
                                      [BookSourceCategory(name: "单页", url: "https://demo.example/all")]
                                  },
                                  booksLoader: { _, source, page, _ in
                                      await pgSingleLog.note(page)
                                      if page == 1 { return pgPageBooks(source, "one", from: 0, to: 20) }
                                      throw BookSourceServiceError.emptyResult
                                  })
        }
        await pgSingleVM.start()
        await pgSingleVM.loadMore()
        let pgSingleHasMore = await pgSingleVM.hasMore
        let pgSingleCalls = await pgSingleLog.recorded
        check("单页分类判定没有更多", "\(pgSingleHasMore)", "false")
        check("单页分类不发无效请求", "\(pgSingleCalls)", "[1]")

        // 分类为空：不请求书籍
        let emptyLog = CallLog()
        let emptyCategoriesVM = await MainActor.run {
            SourceBrowseViewModel(source: srcBeta,
                                  defaults: UserDefaults(suiteName: "M18E-empty-\(UUID().uuidString)")!,
                                  categoriesLoader: { _ in [] },
                                  booksLoader: { category, _, _, _ in
                                      await emptyLog.noteBooks(category.name)
                                      return []
                                  })
        }
        await emptyCategoriesVM.start()
        let emptyCategories = await emptyCategoriesVM.categories.count
        let emptyCalls = await emptyLog.books.count
        check("没有分类时不请求书籍", "\(emptyCategories)-\(emptyCalls)", "0-0")

        // 分类加载失败：给出失败标记，重试后恢复
        let flakyLog = CallLog()
        let flakyVM = await MainActor.run {
            SourceBrowseViewModel(source: srcGamma,
                                  defaults: UserDefaults(suiteName: "M18E-flaky-\(UUID().uuidString)")!,
                                  categoriesLoader: { _ in browseCategories() },
                                  booksLoader: { category, _, _, _ in
                                      await flakyLog.noteBooks(category.name)
                                      if await flakyLog.books.count == 1 {
                                          throw BookSourceServiceError.ruleFailed("第一次失败")
                                      }
                                      return [RemoteBook(sourceID: srcGamma.id, name: "重试成功",
                                                         author: "", kind: "", intro: "", coverURL: "",
                                                         bookURL: "https://demo.example/retry",
                                                         lastChapter: "")]
                                  })
        }
        await flakyVM.start()
        let failedMessage = await flakyVM.errorMessage ?? ""
        checkContains("加载失败保留错误信息", failedMessage, "第一次失败")
        await flakyVM.reload()
        let retried = await flakyVM.books.map(\.name).joined(separator: ",")
        check("重试后恢复内容", retried, "重试成功")
    }
}
