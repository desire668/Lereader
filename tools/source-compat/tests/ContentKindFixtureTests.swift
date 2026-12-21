import Foundation
import SwiftData
import CryptoKit
import JavaScriptCore
import CoreFoundation

extension UnitTests {
    @MainActor
    static func runContentKindFixtureTests() async {
        print("\n—— M19B 声明/推断分层与离线兼容夹具 ——")

        BookContentKindDetector.clearCache()
        let regressionData = fixture("source-regression-suite.json") ?? Data()
        let regressionPreview = try? BookSourceParser.parse(data: regressionData,
                                                            origin: "构建内置夹具")
        let regressionSources: [BookSource] = (regressionPreview?.sources ?? []).map { parsed in
            BookSource(id: parsed.id, name: parsed.name, group: parsed.group,
                       sourceURL: parsed.sourceURL, type: parsed.type,
                       enabled: parsed.enabled, enabledExplore: true,
                       exploreURL: "", searchURL: "", header: "", comment: "",
                       weight: 0, lastUpdateTime: 0, importedAt: Date(),
                       collectionName: nil, rawJSON: parsed.rawJSON)
        }
        check("典型书源夹具载入 6 个", "\(regressionSources.count)", "6")

        let cuoceng = regressionSources.first { $0.name == "错层小说" }
        let fixtureJSONNovel = regressionSources.first { $0.name == "JSON 接口小说" }
        let fixtureRuleComic = regressionSources.first { $0.name == "规则识别漫画" }
        let fixtureDeclaredComic = regressionSources.first { $0.name == "显式图片声明" }
        let missingWithRules = regressionSources.first { $0.name == "缺失声明但规则明确" }
        let missingWithoutRules = regressionSources.first { $0.name == "缺失声明且无规则" }

        let cuocengLayers = cuoceng.map { BookContentKindDetector.inspect($0) }
        check("错层原始声明为显式文本", cuocengLayers?.declaration.kind.rawValue ?? "", "text")
        check("错层规则层独立推断为小说",
              cuocengLayers?.inference.inferredKind.rawValue ?? "", "novel")
        check("错层最终解析为小说", cuocengLayers?.result.kind.rawValue ?? "", "novel")
        check("错层原始 bookSourceType 仍保留 0", "\(cuoceng?.type ?? -1)", "0")
        check("错层规则打分不混入声明层",
              "\((cuocengLayers?.inference.novelScore ?? 0) > 0)", "true")

        let comicLayers = fixtureRuleComic.map { BookContentKindDetector.inspect($0) }
        check("声明 0 + 强漫画规则：声明层仍是文本",
              comicLayers?.declaration.kind.rawValue ?? "", "text")
        check("声明 0 + 强漫画规则：推断层是漫画",
              comicLayers?.inference.inferredKind.rawValue ?? "", "comic")
        check("声明 0 + 强漫画规则：最终解析为漫画",
              comicLayers?.result.kind.rawValue ?? "", "comic")

        let declaredLayers = fixtureDeclaredComic.map { BookContentKindDetector.inspect($0) }
        check("type=2 声明层为图片", declaredLayers?.declaration.kind.rawValue ?? "", "image")
        check("规则推断不覆盖图片声明",
              declaredLayers?.result.kind.rawValue ?? "", "comic")

        let missingLayers = missingWithRules.map { BookContentKindDetector.inspect($0) }
        check("缺失 bookSourceType 不再伪装成显式 0",
              missingLayers?.declaration.kind.rawValue ?? "", "unspecified")
        check("缺失声明可由明确规则推断为小说",
              missingLayers?.result.kind.rawValue ?? "", "novel")
        let emptyLayers = missingWithoutRules.map { BookContentKindDetector.inspect($0) }
        check("缺失声明且无规则时保持 unknown",
              emptyLayers?.result.kind.rawValue ?? "", "unknown")

        let expectedKinds = [
            "错层小说": "novel",
            "JSON 接口小说": "novel",
            "规则识别漫画": "comic",
            "显式图片声明": "comic",
            "缺失声明但规则明确": "novel",
            "缺失声明且无规则": "unknown"
        ]
        let batchStable = regressionSources.allSatisfy { source in
            BookContentKindDetector.inspect(source).result.kind.rawValue
                == (expectedKinds[source.name] ?? "")
        }
        check("批量解析互不污染", "\(batchStable)", "true")

        // 分层记录：手动覆盖只改变最终结果，不回写声明层和推断层。
        do {
            let dir = m19Directory("kind-layers")
            let layers = await MainActor.run { () -> [String] in
                let store = BookSourceContentKindStore(directory: dir)
                guard let source = fixtureRuleComic else { return ["missing"] }
                store.setOverride(.novel, for: source)
                let record = store.record(for: source)
                return [record.declaration.kind.rawValue,
                        record.inference.inferredKind.rawValue,
                        record.resolved.kind.rawValue,
                        record.resolved.evidence.rawValue]
            }
            check("手动覆盖不改写声明层", layers[0], "text")
            check("手动覆盖不改写推断层", layers[1], "comic")
            check("手动覆盖只影响最终解析", layers[2], "novel")
            check("手动覆盖依据明确", layers[3], "manual")
        }

        // 旧版 BookSourceContentKind.json 只有 detected 字段，必须仍可读取。
        do {
            let dir = m19Directory("kind-legacy")
            let key = cuoceng.map { BookSourceContentKindStore.key(for: $0) } ?? ""
            let legacy: [String: Any] = [
                key: [
                    "detected": [
                        "kind": "novel",
                        "evidence": "ruleNovel",
                        "signals": ["legacy"]
                    ],
                    "override": "comic",
                    "updatedAt": 0
                ]
            ]
            if let data = try? JSONSerialization.data(withJSONObject: legacy) {
                try? FileManager.default.createDirectory(at: dir,
                                                         withIntermediateDirectories: true)
                try? data.write(to: dir.appendingPathComponent("BookSourceContentKind.json"))
            }
            let migrated = await MainActor.run { () -> [String] in
                guard let source = cuoceng else { return ["missing"] }
                let store = BookSourceContentKindStore(directory: dir)
                let record = store.record(for: source)
                return [record.override.rawValue,
                        record.declaration.kind.rawValue,
                        record.inference.inferredKind.rawValue,
                        record.effectiveKind.rawValue]
            }
            check("旧记录保留手动覆盖", migrated[0], "comic")
            check("旧记录重算声明层", migrated[1], "text")
            check("旧记录重算推断层", migrated[2], "novel")
            check("旧记录最终类型不丢", migrated[3], "comic")
        }

        // 错层真实规则 + 正常业务页 HTML（不包含任何挑战页或凭证）。
        if let source = cuoceng,
           let exploreHTML = fixture("cuoceng-explore-sample.html")
            .flatMap({ String(data: $0, encoding: .utf8) }),
           let tocHTML = fixture("cuoceng-toc-sample.html")
            .flatMap({ String(data: $0, encoding: .utf8) }),
           let chapterHTML = fixture("cuoceng-chapter-sample.html")
            .flatMap({ String(data: $0, encoding: .utf8) }) {
            let base = URL(string: "https://m.cuoceng.com/")
            let context = LegadoRuleContext(source: source, baseURL: base)
            let exploreRules = source.ruleDictionary("ruleExplore")
            let exploreDoc = HTMLDocument.parse(exploreHTML)
            let cards = exploreDoc.selectMerged(exploreRules["bookList"] ?? "")
            check("错层夹具解析 2 本书", "\(cards.count)", "2")
            if let first = cards.first {
                check("错层书名规则",
                      LegadoRuleEngine.firstValue(exploreRules["name"] ?? "",
                                                  in: [first], context: context),
                      "山海旧事")
                check("错层 bookUrl 规则",
                      LegadoRuleEngine.firstValue(exploreRules["bookUrl"] ?? "",
                                                  in: [first], context: context),
                      "/book/1001.html")
                check("错层作者 contains 规则",
                      LegadoRuleEngine.firstValue(exploreRules["author"] ?? "",
                                                  in: [first], context: context),
                      "作者：林间客")
                check("错层简介前缀清理",
                      LegadoRuleEngine.firstValue(exploreRules["intro"] ?? "",
                                                  in: [first], context: context),
                      "少年从旧城出发，寻找失落的山海图。")
                check("错层最新章节规则",
                      LegadoRuleEngine.firstValue(exploreRules["lastChapter"] ?? "",
                                                  in: [first], context: context),
                      "第20章 长夜将明")
            }

            let tocRules = source.ruleDictionary("ruleToc")
            let tocDoc = HTMLDocument.parse(tocHTML)
            let chapters = tocDoc.selectMerged(tocRules["chapterList"] ?? "")
            check("错层目录规则解析 3 章", "\(chapters.count)", "3")
            if let first = chapters.first {
                check("错层章节名规则",
                      LegadoRuleEngine.firstValue(tocRules["chapterName"] ?? "",
                                                  in: [first], context: context),
                      "第1章 旧城")
                check("错层章节地址规则",
                      LegadoRuleEngine.firstValue(tocRules["chapterUrl"] ?? "",
                                                  in: [first], context: context),
                      "/book/1001/2001.html")
            }

            let contentRules = source.ruleDictionary("ruleContent")
            let chapterDoc = HTMLDocument.parse(chapterHTML)
            let content = LegadoRuleEngine.value(contentRules["content"] ?? "",
                                                 in: chapterDoc, context: context)
            checkContains("错层正文 HTML 保留段落",
                          content, "<p>雨从黄昏一直下到深夜")
            checkContains("错层正文不丢后续段落",
                          content, "只有一盏将熄未熄的灯")
            check("错层正文解析后类型仍为小说",
                  BookContentKindDetector.inspect(source).result.kind.rawValue,
                  "novel")
        } else {
            check("错层 HTML 夹具已载入", "false", "true")
        }

        // 典型 JSON 接口样本：同一份书源同时覆盖列表、目录和正文规则。
        if let source = fixtureJSONNovel,
           let jsonData = fixture("json-novel-samples.json") {
            let root = (try? JSONSerialization.jsonObject(with: jsonData)) as? [String: Any]
            if let root,
               let listRoot = root["list"],
               let detailRoot = root["detail"],
               let contentRoot = root["content"] {
            let context = LegadoRuleContext(source: source,
                                            baseURL: URL(string: "https://json-novel.example/"))
            let emptyDocument = HTMLDocument.parse("")
            let listItems = LegadoJSONPath.values("$.data.books[*]", in: listRoot)
            check("JSON 列表解析 2 本书", "\(listItems.count)", "2")
            if let first = listItems.first {
                let raw = LegadoJSONPath.stringify(first) ?? ""
                check("JSON 书名字段",
                      LegadoRuleEngine.value("$.name", in: emptyDocument,
                                             context: context, text: raw, item: first),
                      "云上书院")
                check("JSON 作者字段",
                      LegadoRuleEngine.value("$.author", in: emptyDocument,
                                             context: context, text: raw, item: first),
                      "沈青")
                check("JSON 书籍地址字段",
                      LegadoRuleEngine.value("$.url", in: emptyDocument,
                                             context: context, text: raw, item: first),
                      "/book/88")
            }

            let chapterItems = LegadoJSONPath.values("$.data.chapters[*]", in: detailRoot)
            check("JSON 目录解析 2 章", "\(chapterItems.count)", "2")
            if let first = chapterItems.first {
                let raw = LegadoJSONPath.stringify(first) ?? ""
                check("JSON 章节名字段",
                      LegadoRuleEngine.value("$.title", in: emptyDocument,
                                             context: context, text: raw, item: first),
                      "第1章 入山")
                check("JSON 章节地址字段",
                      LegadoRuleEngine.value("$.url", in: emptyDocument,
                                             context: context, text: raw, item: first),
                      "/read/88/1")
            }

            let contentRaw = LegadoJSONPath.stringify(contentRoot) ?? ""
            let content = LegadoRuleEngine.value("$.data.content", in: emptyDocument,
                                                 context: context, text: contentRaw)
            checkContains("JSON 正文解析第一段", content, "清晨的钟声越过山脊。")
            checkContains("JSON 正文解析第二段", content, "先生在廊下展开一卷旧书。")
            check("JSON 样本解析后类型仍为小说",
                  BookContentKindDetector.inspect(source).result.kind.rawValue,
                  "novel")
            } else {
                check("JSON 夹具结构有效", "false", "true")
            }
        } else {
            check("JSON 夹具已载入", "false", "true")
        }

        // 动态页快照失败后的恢复决策（错层挑战脚本占用 JS 线程时走这条路径）。
        let firstSnapshotFailure = RenderedPageSettlePlanner.action(
            hasSnapshot: false, stableSamples: 0, needsBrowser: false,
            snapshotFailures: 1, deadlinePassed: false, didReload: false)
        check("动态页首次快照失败继续等待",
              firstSnapshotFailure == .continueWaiting ? "yes" : "no", "yes")
        let secondSnapshotFailure = RenderedPageSettlePlanner.action(
            hasSnapshot: false, stableSamples: 0, needsBrowser: false,
            snapshotFailures: 2, deadlinePassed: false, didReload: false)
        check("动态页连续快照失败时干净重载",
              secondSnapshotFailure == .reloadFreshPage ? "yes" : "no", "yes")
        let retryFailure = RenderedPageSettlePlanner.action(
            hasSnapshot: false, stableSamples: 0, needsBrowser: false,
            snapshotFailures: 2, deadlinePassed: true, didReload: true)
        check("重载仍失败时终止而不是无限重试",
              retryFailure == .fail ? "yes" : "no", "yes")
        let stableSnapshot = RenderedPageSettlePlanner.action(
            hasSnapshot: true, stableSamples: 3, needsBrowser: false,
            snapshotFailures: 0, deadlinePassed: false, didReload: false)
        check("动态页 DOM 连续稳定后接受",
              stableSnapshot == .accept ? "yes" : "no", "yes")
        let challengeSnapshot = RenderedPageSettlePlanner.action(
            hasSnapshot: true, stableSamples: 0, needsBrowser: true,
            snapshotFailures: 0, deadlinePassed: true, didReload: false)
        check("验证页快照交给上层验证提示",
              challengeSnapshot == .finishWithLatest ? "yes" : "no", "yes")
        check("重载等待只使用剩余预算",
              RenderedPageSettlePlanner.retryTimeout(
                remaining: 5, configuredTimeout: 30, didReload: false) == 5
                ? "yes" : "no",
              "yes")
        check("重载等待不超过配置值",
              RenderedPageSettlePlanner.retryTimeout(
                remaining: 30, configuredTimeout: 8, didReload: false) == 8
                ? "yes" : "no",
              "yes")
        check("重载后不再获得第二次预算",
              RenderedPageSettlePlanner.retryTimeout(
                remaining: 30, configuredTimeout: 8, didReload: true) == nil
                ? "yes" : "no",
              "yes")
        check("总预算耗尽后不再重载",
              RenderedPageSettlePlanner.retryTimeout(
                remaining: 0, configuredTimeout: 8, didReload: false) == nil
                ? "yes" : "no",
              "yes")
        BookContentKindDetector.clearCache()

        // 搜索资格：漫画源可参与漫画搜索，但不作为小说换源目标
        let songzi = makeSongziSource()
        let blankSource = m19Source("空规则源")
        check("松子漫画可参与漫画搜索",
              "\(BookSourceMaintenance.canSearchComic(songzi, kind: .comic))", "true")
        check("松子漫画不作为小说换源目标",
              "\(BookSourceMaintenance.canSearch(songzi, kind: .comic))", "false")
        check("漫画源可参与跨源搜索",
              "\(BookSourceMaintenance.canSearchAny(songzi, kind: .comic))", "true")
        check("未识别源不参与搜索",
              "\(BookSourceMaintenance.canSearchAny(blankSource, kind: .unknown))", "false")

        // MARK: - M20 缓存管理
    }
}
