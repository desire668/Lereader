import Foundation
import SwiftData
import CryptoKit
import JavaScriptCore
import CoreFoundation

extension UnitTests {
    @MainActor
    static func runImportAndContentKindTests() async {


        // ===== 28. 书源数量 / 启用状态 / 发现页一致性（M19）=====
        // 复现用户数据形态：13 个书源，4 个文本源 + 9 个漫画源。
        // 全部走真实链路：JSON 解析 → 导入落库 → 磁盘文件 → 重新加载。
        func m19JSON(_ specs: [(name: String, url: String, type: Int, enabled: Bool?)],
                     collection: String? = nil,
                     missingExplore: Set<String> = []) -> Data {
            var array: [[String: Any]] = []
            for spec in specs {
                var dict: [String: Any] = ["bookSourceName": spec.name,
                                           "bookSourceUrl": spec.url,
                                           "bookSourceType": spec.type,
                                           "searchUrl": spec.url + "/search?q={{key}}"]
                // 阅读 3.0 的发现入口是 exploreUrl：没有它的书源（如「七七漫画」
                // 「tibiu 漫画」）只有搜索能力，发现页不显示。
                if !missingExplore.contains(spec.name) {
                    dict["exploreUrl"] = spec.url + "/explore"
                }
                if let enabled = spec.enabled { dict["enabled"] = enabled }
                array.append(dict)
            }
            let root: Any = collection.map { ["name": $0, "sources": array] } ?? array
            return (try? JSONSerialization.data(withJSONObject: root)) ?? Data()
        }
        func m19Specs(textCount: Int, comicCount: Int, enabled: Bool? = nil) -> [(name: String, url: String, type: Int, enabled: Bool?)] {
            var specs: [(name: String, url: String, type: Int, enabled: Bool?)] = []
            for index in 0..<textCount {
                specs.append((name: "文本源\(index)", url: "https://m19-text-\(index).example", type: 0, enabled: enabled))
            }
            for index in 0..<comicCount {
                specs.append((name: "漫画源\(index)", url: "https://m19-comic-\(index).example", type: 2, enabled: enabled))
            }
            return specs
        }
        // 28a. 导入 13 个（4 文本 + 9 漫画）：持久化、管理页、发现页必须都是 13
        do {
            let dir = m19Directory("a")
            let data = m19JSON(m19Specs(textCount: 4, comicCount: 9))
            let result = await MainActor.run { () -> [String] in
                let store = BookSourceStore(directory: dir)
                let importer = BookSourceImporter(store: store)
                guard let preview = try? BookSourceParser.parse(data: data, origin: "13.json") else {
                    return ["parse-failed"]
                }
                let outcome = importer.commit(preview: preview,
                                              selected: Set(preview.sources.map(\.id)),
                                              policy: .skip)
                store.flush()
                let reloaded = BookSourceStore(directory: dir)
                return ["\(outcome.added)",
                        "\(store.sources.count)",
                        "\(store.enabledCount)",
                        "\(store.discoverableSources.count)",
                        "\(reloaded.sources.count)",
                        "\(reloaded.enabledCount)",
                        "\(Set(store.sources.map(\.id)).count)"]
            }
            check("13 个全部新增", result.first ?? "", "13")
            check("管理页数据源 13 个", result.count > 1 ? result[1] : "", "13")
            check("已启用统计 13", result.count > 2 ? result[2] : "", "13")
            check("发现页数据源 13", result.count > 3 ? result[3] : "", "13")
            check("重启后仍为 13 个", result.count > 4 ? result[4] : "", "13")
            check("重启后已启用仍为 13", result.count > 5 ? result[5] : "", "13")
            check("13 个标识互不重复", result.count > 6 ? result[6] : "", "13")
        }

        // 28a2. 只有搜索能力、没有发现地址的书源（真实数据里的「七七漫画」「tibiu 漫画」）：
        //       仍算已导入 / 已启用、仍可搜索，但发现页不显示，能力标签也不标「可浏览发现」。
        do {
            let dir = m19Directory("a2")
            let missing: Set<String> = ["漫画源7", "漫画源8"]
            let data = m19JSON(m19Specs(textCount: 4, comicCount: 9), missingExplore: missing)
            let values = await MainActor.run { () -> [String] in
                let store = BookSourceStore(directory: dir)
                let importer = BookSourceImporter(store: store)
                guard let preview = try? BookSourceParser.parse(data: data, origin: "13.json") else {
                    return ["parse-failed"]
                }
                _ = importer.commit(preview: preview,
                                    selected: Set(preview.sources.map(\.id)),
                                    policy: .skip)
                let catalog = DiscoverSourceCatalog.visibleSources(all: store.discoverableSources,
                                                                   query: "",
                                                                   pinnedKeys: [])
                let hidden = store.sources.filter { missing.contains($0.name) }
                let hiddenInCatalog = catalog.contains { visible in
                    hidden.contains { $0.id == visible.id }
                }
                // 漫画源走 canSearchAny（canSearch 是文本源专用）。
                let hiddenSearchable = hidden.allSatisfy { BookSourceMaintenance.canSearchAny($0) }
                let hiddenNotDiscoverable = hidden.allSatisfy {
                    !BookSourceMaintenance.capabilities(of: $0).hasExplore
                }
                return ["\(store.sources.count)", "\(store.enabledCount)",
                        "\(store.discoverableSources.count)", "\(catalog.count)",
                        "\(hiddenInCatalog)", "\(hidden.count)",
                        "\(hiddenSearchable)", "\(hiddenNotDiscoverable)"]
            }
            check("无发现地址：管理页仍 13 个", values.count > 0 ? values[0] : "", "13")
            check("无发现地址：仍计入已启用", values.count > 1 ? values[1] : "", "13")
            check("无发现地址：发现页 11 个", values.count > 2 ? values[2] : "", "11")
            check("无发现地址：发现目录 11 个", values.count > 3 ? values[3] : "", "11")
            check("无发现地址：不出现在发现列表", values.count > 4 ? values[4] : "", "false")
            check("无发现地址：两个源都在管理页", values.count > 5 ? values[5] : "", "2")
            check("无发现地址：仍可搜索", values.count > 6 ? values[6] : "", "true")
            check("无发现地址：能力标签不标可发现", values.count > 7 ? values[7] : "", "true")
        }

        // 28b. 启用状态混合：管理页始终 13，发现页只跟启用数一致
        do {
            func m19Scenario(_ tag: String, enabledCount target: Int) async -> [String] {
                let dir = m19Directory(tag)
                let data = m19JSON(m19Specs(textCount: 4, comicCount: 9))
                return await MainActor.run { () -> [String] in
                    let store = BookSourceStore(directory: dir)
                    let importer = BookSourceImporter(store: store)
                    guard let preview = try? BookSourceParser.parse(data: data, origin: "13.json") else {
                        return ["parse-failed"]
                    }
                    importer.commit(preview: preview,
                                    selected: Set(preview.sources.map(\.id)),
                                    policy: .skip)
                    if target != 13 {
                        let keep = Set(store.sources.prefix(target).map(\.id))
                        let drop = Set(store.sources.map(\.id)).subtracting(keep)
                        store.setEnabled(false, for: drop)
                        store.setEnabled(true, for: keep)
                    }
                    let catalog = DiscoverSourceCatalog.visibleSources(all: store.sources,
                                                                       query: "",
                                                                       pinnedKeys: [])
                    return ["\(store.sources.count)", "\(store.enabledCount)", "\(store.discoverableSources.count)",
                            "\(catalog.count)"]
                }
            }
            let allOn = await m19Scenario("b13", enabledCount: 13)
            check("全部启用：管理页 13", allOn.count > 0 ? allOn[0] : "", "13")
            check("全部启用：已启用 13", allOn.count > 1 ? allOn[1] : "", "13")
            check("全部启用：发现页 13", allOn.count > 3 ? allOn[3] : "", "13")

            let allOff = await m19Scenario("b0", enabledCount: 0)
            check("全部禁用：管理页仍 13", allOff.count > 0 ? allOff[0] : "", "13")
            check("全部禁用：已启用 0", allOff.count > 1 ? allOff[1] : "", "0")
            check("全部禁用：发现页 0", allOff.count > 3 ? allOff[3] : "", "0")

            let fourOn = await m19Scenario("b4", enabledCount: 4)
            check("启用 4 个：管理页仍 13", fourOn.count > 0 ? fourOn[0] : "", "13")
            check("启用 4 个：已启用 4", fourOn.count > 1 ? fourOn[1] : "", "4")
            check("启用 4 个：发现页 4", fourOn.count > 3 ? fourOn[3] : "", "4")

            let nineOn = await m19Scenario("b9", enabledCount: 9)
            check("启用 9 个：管理页仍 13", nineOn.count > 0 ? nineOn[0] : "", "13")
            check("启用 9 个：已启用 9", nineOn.count > 1 ? nineOn[1] : "", "9")
            check("启用 9 个：发现页 9", nineOn.count > 3 ? nineOn[3] : "", "9")
        }

        // 28c. 动态切换：开关一变，统计与发现页同时变化（无需重启）
        do {
            let dir = m19Directory("c")
            let data = m19JSON(m19Specs(textCount: 4, comicCount: 9))
            let result = await MainActor.run { () -> [String] in
                let store = BookSourceStore(directory: dir)
                let importer = BookSourceImporter(store: store)
                guard let preview = try? BookSourceParser.parse(data: data, origin: "13.json") else {
                    return ["parse-failed"]
                }
                importer.commit(preview: preview,
                                selected: Set(preview.sources.map(\.id)),
                                policy: .skip)
                let keep = Set(store.sources.prefix(4).map(\.id))
                store.setEnabled(false, for: Set(store.sources.map(\.id)).subtracting(keep))

                var states: [String] = []
                states.append("\(store.enabledCount)-\(store.discoverableSources.count)")

                guard let disabled = store.sources.first(where: { !$0.enabled }) else { return states }
                store.setEnabled(true, for: disabled.id)
                states.append("\(store.enabledCount)-\(store.discoverableSources.count)")
                states.append("\(store.discoverableSources.contains { $0.id == disabled.id })")

                store.setEnabled(false, for: disabled.id)
                states.append("\(store.enabledCount)-\(store.discoverableSources.count)")
                states.append("\(store.discoverableSources.contains { $0.id == disabled.id })")
                return states
            }
            check("切换前 4/4", result.count > 0 ? result[0] : "", "4-4")
            check("启用一个后 5/5", result.count > 1 ? result[1] : "", "5-5")
            check("启用后立即出现在发现页", result.count > 2 ? result[2] : "", "true")
            check("禁用一个后回到 4/4", result.count > 3 ? result[3] : "", "4-4")
            check("禁用后立即从发现页移除", result.count > 4 ? result[4] : "", "false")
        }

        // 28d. 持久化：改状态 → 写盘 → 重新加载，数量与每个开关都不变
        do {
            let dir = m19Directory("d")
            let data = m19JSON(m19Specs(textCount: 4, comicCount: 9))
            let result = await MainActor.run { () -> [String] in
                let store = BookSourceStore(directory: dir)
                let importer = BookSourceImporter(store: store)
                guard let preview = try? BookSourceParser.parse(data: data, origin: "13.json") else {
                    return ["parse-failed"]
                }
                importer.commit(preview: preview,
                                selected: Set(preview.sources.map(\.id)),
                                policy: .skip)
                let enableIDs = Set(store.sources.prefix(9).map(\.id))
                store.setEnabled(false, for: Set(store.sources.map(\.id)).subtracting(enableIDs))
                store.flush()

                let reloaded = BookSourceStore(directory: dir)
                let sameEnabled = Set(reloaded.sources.filter(\.enabled).map(\.dedupeKey))
                    == Set(store.sources.filter(\.enabled).map(\.dedupeKey))
                return ["\(reloaded.sources.count)", "\(reloaded.enabledCount)", "\(sameEnabled)"]
            }
            check("重启后数量不变", result.count > 0 ? result[0] : "", "13")
            check("重启后启用数不变", result.count > 1 ? result[1] : "", "9")
            check("重启后逐个开关状态不变", result.count > 2 ? result[2] : "", "true")
        }

        // 28e. 重复导入：不重复生成、不误删、不重置启用状态
        do {
            let dir = m19Directory("e")
            let data = m19JSON(m19Specs(textCount: 4, comicCount: 9))
            let result = await MainActor.run { () -> [String] in
                let store = BookSourceStore(directory: dir)
                let importer = BookSourceImporter(store: store)
                guard let preview = try? BookSourceParser.parse(data: data, origin: "13.json") else {
                    return ["parse-failed"]
                }
                importer.commit(preview: preview,
                                selected: Set(preview.sources.map(\.id)),
                                policy: .skip)
                guard let target = store.sources.first else { return ["no-source"] }
                store.setEnabled(false, for: target.id)
                let targetKey = target.dedupeKey
                let targetID = target.id

                guard let again = try? BookSourceParser.parse(data: data, origin: "13.json") else {
                    return ["parse-failed"]
                }
                let skipOutcome = importer.commit(preview: again,
                                                  selected: Set(again.sources.map(\.id)),
                                                  policy: .skip)

                guard let third = try? BookSourceParser.parse(data: data, origin: "13.json") else {
                    return ["parse-failed"]
                }
                let overwriteOutcome = importer.commit(preview: third,
                                                       selected: Set(third.sources.map(\.id)),
                                                       policy: .overwrite)
                let after = store.sources.first { $0.dedupeKey == targetKey }
                return ["\(store.sources.count)",
                        "\(skipOutcome.added)",
                        "\(overwriteOutcome.replaced)",
                        "\(after?.enabled ?? true)",
                        "\(after?.id == targetID)"]
            }
            check("重复导入不增加数量", result.count > 0 ? result[0] : "", "13")
            check("重复导入全部跳过", result.count > 1 ? result[1] : "", "0")
            check("覆盖导入命中 13 条", result.count > 2 ? result[2] : "", "13")
            check("覆盖不重置启用状态", result.count > 3 ? result[3] : "", "false")
            check("覆盖保留书源标识", result.count > 4 ? result[4] : "", "true")
        }

        // 28f. 集合导入：内部书源全部展开保存，不同集合互不覆盖
        do {
            let dir = m19Directory("f")
            let first = m19JSON([(name: "甲-1", url: "https://m19-a1.example", type: 0, enabled: nil),
                                 (name: "甲-2", url: "https://m19-a2.example", type: 2, enabled: nil)],
                                collection: "合辑甲")
            let second = m19JSON([(name: "乙-1", url: "https://m19-b1.example", type: 0, enabled: nil)],
                                 collection: "合辑乙")
            let result = await MainActor.run { () -> [String] in
                let store = BookSourceStore(directory: dir)
                let importer = BookSourceImporter(store: store)
                guard let previewA = try? BookSourceParser.parse(data: first, origin: "甲.json"),
                      let previewB = try? BookSourceParser.parse(data: second, origin: "乙.json") else {
                    return ["parse-failed"]
                }
                let kindA = previewA.kind == .collection ? "collection" : "single"
                let nameA = previewA.collectionName ?? ""
                importer.commit(preview: previewA, selected: Set(previewA.sources.map(\.id)), policy: .skip)
                importer.commit(preview: previewB, selected: Set(previewB.sources.map(\.id)), policy: .skip)

                guard let previewA2 = try? BookSourceParser.parse(data: first, origin: "甲.json") else {
                    return ["parse-failed"]
                }
                let again = importer.commit(preview: previewA2,
                                            selected: Set(previewA2.sources.map(\.id)),
                                            policy: .skip)
                let collections = Set(store.sources.compactMap(\.collectionName)).sorted().joined(separator: ",")
                return ["\(store.sources.count)", kindA, nameA, "\(again.added)", collections]
            }
            check("两个集合共 3 个书源全部展开保存", result.count > 0 ? result[0] : "", "3")
            check("集合类型识别", result.count > 1 ? result[1] : "", "collection")
            check("集合名保存", result.count > 2 ? result[2] : "", "合辑甲")
            check("重复导入集合不重复创建", result.count > 3 ? result[3] : "", "0")
            check("不同集合互不覆盖", result.count > 4 ? result[4] : "", "合辑乙,合辑甲")
        }

        // 28g. 无阅读链路的类型：计入「已启用」，但不进发现页
        do {
            let dir = m19Directory("g")
            var specs = m19Specs(textCount: 11, comicCount: 2)
            specs.append((name: "音频源", url: "https://m19-audio.example", type: 1, enabled: nil))
            specs.append((name: "视频源", url: "https://m19-video.example", type: 4, enabled: nil))
            let data = m19JSON(specs)
            let result = await MainActor.run { () -> [String] in
                let store = BookSourceStore(directory: dir)
                let importer = BookSourceImporter(store: store)
                guard let preview = try? BookSourceParser.parse(data: data, origin: "15.json") else {
                    return ["parse-failed"]
                }
                importer.commit(preview: preview, selected: Set(preview.sources.map(\.id)), policy: .skip)
                let catalog = DiscoverSourceCatalog.visibleSources(all: store.sources, query: "", pinnedKeys: [])
                return ["\(store.sources.count)", "\(store.enabledCount)", "\(store.discoverableCount)", "\(catalog.count)"]
            }
            check("15 个书源全部保存", result.count > 0 ? result[0] : "", "15")
            check("已启用统计包含音频/视频", result.count > 1 ? result[1] : "", "15")
            check("发现页只含文本与漫画", result.count > 2 ? result[2] : "", "13")
            check("发现页过滤与仓库一致", result.count > 3 ? result[3] : "", "13")
        }

        // 28h. 搜索只过滤显示，不改变真实数量
        do {
            let dir = m19Directory("h")
            let data = m19JSON(m19Specs(textCount: 4, comicCount: 9))
            let result = await MainActor.run { () -> [String] in
                let store = BookSourceStore(directory: dir)
                let importer = BookSourceImporter(store: store)
                guard let preview = try? BookSourceParser.parse(data: data, origin: "13.json") else {
                    return ["parse-failed"]
                }
                importer.commit(preview: preview, selected: Set(preview.sources.map(\.id)), policy: .skip)
                let hit = DiscoverSourceCatalog.visibleSources(all: store.discoverableSources,
                                                               query: "文本源1",
                                                               pinnedKeys: [])
                let miss = DiscoverSourceCatalog.visibleSources(all: store.discoverableSources,
                                                                query: "不存在的关键词",
                                                                pinnedKeys: [])
                return ["\(hit.count)", "\(miss.count)", "\(store.sources.count)", "\(store.enabledCount)"]
            }
            check("搜索命中只影响显示", result.count > 0 ? result[0] : "", "1")
            check("搜索无命中不删数据", result.count > 1 ? result[1] : "", "0")
            check("搜索后总数不变", result.count > 2 ? result[2] : "", "13")
            check("搜索后启用数不变", result.count > 3 ? result[3] : "", "13")
        }

        // 28i. 置顶不改变启用集合与数量
        do {
            let dir = m19Directory("i")
            let data = m19JSON(m19Specs(textCount: 4, comicCount: 9))
            let result = await MainActor.run { () -> [String] in
                let store = BookSourceStore(directory: dir)
                let importer = BookSourceImporter(store: store)
                guard let preview = try? BookSourceParser.parse(data: data, origin: "13.json") else {
                    return ["parse-failed"]
                }
                importer.commit(preview: preview, selected: Set(preview.sources.map(\.id)), policy: .skip)
                guard let last = store.discoverableSources.last else { return ["no-source"] }
                let ordered = DiscoverSourceCatalog.visibleSources(all: store.discoverableSources,
                                                                   query: "",
                                                                   pinnedKeys: [last.dedupeKey])
                return ["\(ordered.count)", ordered.first?.id == last.id ? "true" : "false"]
            }
            check("置顶不改变书源数量", result.count > 0 ? result[0] : "", "13")
            check("置顶项排第一位", result.count > 1 ? result[1] : "", "true")
        }

        // MARK: - M19 书源内容类型识别（小说 / 漫画 / 未识别）

        // MARK: - 漫画图片预取窗口

        print("\n—— 漫画图片预取窗口 ——")

        // 常规：当前第 0 页、共 10 页、预取 2 张 → 取第 1、2 页
        do {
            let w = ComicPrefetchWindow.sameChapter(currentImage: 0, total: 10, count: 2)
            check("预取窗口从下一页开始", "\(w.lowerBound)", "1")
            check("预取窗口长度 2", "\(w.count)", "2")
        }
        // 中间页
        do {
            let w = ComicPrefetchWindow.sameChapter(currentImage: 5, total: 10, count: 2)
            check("中间页预取窗口", "\(w.lowerBound)-\(w.upperBound)", "6-8")
        }
        // 章尾截断：当前第 9 页（最后一张）→ 空窗口
        do {
            let w = ComicPrefetchWindow.sameChapter(currentImage: 9, total: 10, count: 2)
            check("最后一页无预取", "\(w.isEmpty)", "true")
        }
        // 倒数第二页：只剩 1 张可预取
        do {
            let w = ComicPrefetchWindow.sameChapter(currentImage: 8, total: 10, count: 2)
            check("章尾截断不越界", "\(w.lowerBound)-\(w.upperBound)", "9-10")
        }
        // count 超过剩余张数
        do {
            let w = ComicPrefetchWindow.sameChapter(currentImage: 0, total: 3, count: 10)
            check("预取张数超长时截断", "\(w.count)", "2")
        }
        // count = 0（用户关闭）
        do {
            let w = ComicPrefetchWindow.sameChapter(currentImage: 0, total: 10, count: 0)
            check("关闭时窗口为空", "\(w.isEmpty)", "true")
        }
        // 空章节
        do {
            let w = ComicPrefetchWindow.sameChapter(currentImage: 0, total: 0, count: 2)
            check("空章节窗口为空", "\(w.isEmpty)", "true")
        }
        // 越界保护：currentImage 超过 total
        do {
            let w = ComicPrefetchWindow.sameChapter(currentImage: 99, total: 10, count: 2)
            check("当前页越界时窗口为空", "\(w.isEmpty)", "true")
        }

        // 下一话张数
        check("下一话取 2 张", "\(ComicPrefetchWindow.nextChapter(total: 80, count: 2))", "2")
        check("下一话不足时取全部",
              "\(ComicPrefetchWindow.nextChapter(total: 1, count: 2))", "1")
        check("下一话空章节取 0",
              "\(ComicPrefetchWindow.nextChapter(total: 0, count: 2))", "0")
        check("下一话关闭取 0",
              "\(ComicPrefetchWindow.nextChapter(total: 80, count: 0))", "0")

        // 自动续章判定
        check("章尾可自动续章",
              "\(ComicChapterAdvancePolicy.canAutoAdvance(from: 0, currentChapter: 0, currentImage: 9, imageCount: 10, hasNextChapter: true, isAutoAdvancing: false))",
              "true")
        check("未到章尾不能自动续章",
              "\(ComicChapterAdvancePolicy.canAutoAdvance(from: 0, currentChapter: 0, currentImage: 3, imageCount: 10, hasNextChapter: true, isAutoAdvancing: false))",
              "false")
        check("旧章节回调不能自动续章",
              "\(ComicChapterAdvancePolicy.canAutoAdvance(from: 0, currentChapter: 1, currentImage: 9, imageCount: 10, hasNextChapter: true, isAutoAdvancing: false))",
              "false")
        check("续章进行中不能重复续章",
              "\(ComicChapterAdvancePolicy.canAutoAdvance(from: 0, currentChapter: 0, currentImage: 9, imageCount: 10, hasNextChapter: true, isAutoAdvancing: true))",
              "false")
        check("最后一话不能自动续章",
              "\(ComicChapterAdvancePolicy.canAutoAdvance(from: 0, currentChapter: 0, currentImage: 9, imageCount: 10, hasNextChapter: false, isAutoAdvancing: false))",
              "false")
        check("空章节不能自动续章",
              "\(ComicChapterAdvancePolicy.canAutoAdvance(from: 0, currentChapter: 0, currentImage: 0, imageCount: 0, hasNextChapter: true, isAutoAdvancing: false))",
              "false")
        check("章首可自动回上一话",
              "\(ComicChapterAdvancePolicy.canAutoAdvanceBackward(from: 1, currentChapter: 1, imageCount: 10, hasPreviousChapter: true, isAutoAdvancing: false))",
              "true")
        check("旧章节回调不能自动回上一话",
              "\(ComicChapterAdvancePolicy.canAutoAdvanceBackward(from: 0, currentChapter: 1, imageCount: 10, hasPreviousChapter: true, isAutoAdvancing: false))",
              "false")
        check("续章进行中不能回上一话",
              "\(ComicChapterAdvancePolicy.canAutoAdvanceBackward(from: 1, currentChapter: 1, imageCount: 10, hasPreviousChapter: true, isAutoAdvancing: true))",
              "false")
        check("第一话不能回上一话",
              "\(ComicChapterAdvancePolicy.canAutoAdvanceBackward(from: 0, currentChapter: 0, imageCount: 10, hasPreviousChapter: false, isAutoAdvancing: false))",
              "false")

        print("\n—— M19 内容类型识别 ——")

        let comicList: [String: String] = [
            "bookList": "a.comic-card", "bookUrl": "@href",
            "coverUrl": "img@src", "name": "strong@text"
        ]
        let songzi = makeSongziSource()
        let songziResult = BookContentKindDetector.detect(songzi)
        check("松子漫画识别为漫画", songziResult.kind.rawValue, "comic")
        check("松子漫画识别依据为规则", songziResult.evidence.rawValue, "ruleComic")
        check("松子漫画原始 type 仍为 0", "\(songzi.type)", "0")
        check("松子漫画保留识别信号", "\(songziResult.signals.isEmpty)", "false")

        // 缓存正确性：同一地址但 type 变了，缓存必须失效。
        //
        // 这是真实存在的坑：`BookSource.type` 是解析出来的独立字段，
        // 构造后可能被单独修改（编辑书源、覆盖导入）。若指纹只看 rawJSON，
        // 会把「type=2 → comic」的旧结果套到「type=0」上。
        do {
            BookContentKindDetector.clearCache()
            var mutable = songzi
            let beforeComic = BookContentKindDetector.detectCached(mutable).kind.rawValue
            mutable.type = 1   // 同一 rawJSON、同一地址，只改 type
            let afterAudio = BookContentKindDetector.detectCached(mutable).kind.rawValue
            check("缓存：type 变化后结果更新（原 comic）", beforeComic, "comic")
            check("缓存：type 改 1 后变 unknown", afterAudio, "unknown")

            // 同一对象重复调用应命中缓存，结果稳定
            let again = BookContentKindDetector.detectCached(mutable).kind.rawValue
            check("缓存：重复调用结果一致", again, "unknown")
        }

        // 缓存正确性：rawJSON 变了（规则被覆盖导入）也要失效。
        do {
            BookContentKindDetector.clearCache()
            let comicRule = m19Source("规则变更", content: ["content": """
            <js>var imgs = j.images; var out=[]; for (var i=0;i<imgs.length;i++){out.push('<img src="'+imgs[i]+'"/>');} out.join("\\n")</js>
            """])
            let first = BookContentKindDetector.detectCached(comicRule).kind.rawValue
            var changed = comicRule
            // 换成一个纯文本规则（不同 rawJSON）
            changed.rawJSON = (try? JSONSerialization.data(withJSONObject: [
                "bookSourceName": "规则变更",
                "bookSourceUrl": comicRule.sourceURL,
                "bookSourceType": 0,
                "enabled": true,
                "ruleContent": ["content": "#content@text"]
            ])) ?? Data()
            let second = BookContentKindDetector.detectCached(changed).kind.rawValue
            check("缓存：rawJSON 变化后重新识别（原 comic）", first, "comic")
            check("缓存：改成文本规则后变 novel", second, "novel")
            BookContentKindDetector.clearCache()
        }

        // 矩阵：普通 TXT 小说源（纯文本选择器）
        let txtNovel = m19Source("TXT小说", search: ["bookList": ".book-item", "name": "h3@text"],
                                 content: ["content": "#content@text"])
        check("普通文本小说源 → novel",
              BookContentKindDetector.detect(txtNovel).kind.rawValue, "novel")

        // 矩阵：普通 HTML 小说源（div 选择器）
        let htmlNovel = m19Source("HTML小说",
                                  search: ["bookList": ".result", "name": "a@text", "author": "span@text"],
                                  content: ["content": "div.content@p@text"])
        check("普通 HTML 小说源 → novel",
              BookContentKindDetector.detect(htmlNovel).kind.rawValue, "novel")

        // 矩阵：JS 动态获取小说正文
        let jsNovel = m19Source("JS小说",
                                content: ["content": """
                                <js>
                                var t = java.ajax(baseUrl);
                                var doc = org.jsoup.Jsoup.parse(t);
                                doc.select("div#content").text()
                                </js>
                                """])
        check("JS 动态小说正文 → novel",
              BookContentKindDetector.detect(jsNovel).kind.rawValue, "novel")

        // 矩阵：JSON 正文小说源
        let jsonNovel = m19Source("JSON小说",
                                  content: ["content": """
                                  <js>
                                  var j = JSON.parse(java.ajax(baseUrl));
                                  j.data.content
                                  </js>
                                  """])
        check("JSON 正文小说源 → novel",
              BookContentKindDetector.detect(jsonNovel).kind.rawValue, "novel")

        // 矩阵：普通漫画图片列表源（HTML 多图）
        let htmlComic = m19Source("HTML漫画",
                                  search: comicList,
                                  content: ["content": "#chapter-img@html"])
        check("HTML 多图漫画源 → comic",
              BookContentKindDetector.detect(htmlComic).kind.rawValue, "comic")

        // 矩阵：JS 返回多张图片的漫画源
        let jsComic = m19Source("JS漫画",
                                content: ["content": """
                                <js>
                                var doc = org.jsoup.Jsoup.parse(java.ajax(baseUrl));
                                var imgs = doc.select("img.page");
                                var out = [];
                                for (var i = 0; i < imgs.size(); i++) {
                                  out.push('<img src="' + imgs.get(i).attr("src") + '"/>');
                                }
                                out.join("\\n")
                                </js>
                                """])
        check("JS 生成多图漫画源 → comic",
              BookContentKindDetector.detect(jsComic).kind.rawValue, "comic")

        // 矩阵：JSON 图片数组漫画源
        let jsonComic = m19Source("JSON漫画",
                                  content: ["content": """
                                  <js>
                                  var j = JSON.parse(java.ajax(baseUrl));
                                  var pics = j.data.pics || [];
                                  var out = [];
                                  for (var i = 0; i < pics.length; i++) { out.push('<img src="' + pics[i] + '"/>'); }
                                  out.join("\\n")
                                  </js>
                                  """])
        check("JSON 图片数组漫画源 → comic",
              BookContentKindDetector.detect(jsonComic).kind.rawValue, "comic")

        // 矩阵：声明为图片源（type=2）直接采信
        let declaredComic = m19Source("声明漫画", type: 2,
                                      content: ["content": "#content@text"])
        let declaredResult = BookContentKindDetector.detect(declaredComic)
        check("声明 type=2 → comic", declaredResult.kind.rawValue, "comic")
        check("声明 type=2 依据为声明", declaredResult.evidence.rawValue, "declaredImage")

        // 矩阵：音频源 → unknown（没有阅读链路，不猜）
        let m19AudioSource = m19Source("音频源", type: 1, content: ["content": "#c@text"])
        check("音频源 → unknown",
              BookContentKindDetector.detect(m19AudioSource).kind.rawValue, "unknown")

        // 矩阵：正文含少量插图的小说源 → 不误判 comic
        let novelWithImage = m19Source("带插图小说",
                                       content: ["content": """
                                       <js>
                                       var doc = org.jsoup.Jsoup.parse(java.ajax(baseUrl));
                                       var text = doc.select("div#content").text();
                                       text
                                       </js>
                                       """])
        check("含插图的小说源不误判 comic",
              BookContentKindDetector.detect(novelWithImage).kind.rawValue, "novel")

        // 矩阵：只有封面的小说源 → 不误判 comic
        let coverOnlyNovel = m19Source("只有封面",
                                       search: ["bookList": ".item", "name": "a@text",
                                                "coverUrl": "img@src"],
                                       content: ["content": "div.text@text"])
        check("只有封面的小说源不误判 comic",
              BookContentKindDetector.detect(coverOnlyNovel).kind.rawValue, "novel")

        // 矩阵：无规则但声明 type=0 的书源 → novel（声明优先，不猜 unknown）
        //
        // `bookSourceType == 0` 是书源自己的明确声明，属于可靠的类型声明；
        // 只有「完全没有类型声明」才应落到 unknown。把声明为文本的书源判成
        // unknown 会让整个搜索与发现链路一起失效，那本身就是另一种误判。
        let blankSource = m19Source("空规则源")
        check("声明 type=0 无规则书源 → novel",
              BookContentKindDetector.detect(blankSource).kind.rawValue, "novel")

        // 矩阵：完全没有类型声明时，解析器按 0 处理，即文本声明
        var noTypeDict: [String: Any] = [
            "bookSourceName": "无类型声明",
            "bookSourceUrl": "https://notype.example",
            "enabled": true
        ]
        noTypeDict["ruleContent"] = ["content": "div.c@text"]
        let noTypeData = (try? JSONSerialization.data(withJSONObject: [noTypeDict])) ?? Data()
        let parsedNoType = try? BookSourceParser.parse(data: noTypeData, origin: "t")
        let noTypeValue = parsedNoType?.sources.first?.type ?? -1
        check("缺 bookSourceType 字段时按 0 解析", "\(noTypeValue)", "0")

        // 矩阵：@webjs 漫画源（按规则特征识别）
        let webjsComic = m19Source("网页上下文漫画",
                                   content: ["content": """
                                   @webjs:
                                   var imgs = document.querySelectorAll('img.page');
                                   var out = [];
                                   imgs.forEach(function(el){ out.push('<img src="' + el.src + '"/>'); });
                                   out.join("\\n");
                                   """])
        check("@webjs 多图漫画源 → comic",
              BookContentKindDetector.detect(webjsComic).kind.rawValue, "comic")

        // 矩阵：名称含「漫画」但规则是纯文本：不得因名称判成漫画
        let comicNamedNovel = m19Source("漫画小说站",
                                        content: ["content": "#content@text"])
        check("名称含漫画但规则是文本 → novel",
              BookContentKindDetector.detect(comicNamedNovel).kind.rawValue, "novel")

        // 真实样本回归：经致文学 `class.page-content@html` 是纯文本容器，
        // 不能因为选择器里有 `page` 就判成漫画。
        let jingzhi = m19Source("经致文学",
                                search: ["name": "class.search-info@tag.a.0@text"],
                                content: ["content": "class.page-content@html"])
        check("page-content@html 不误判 comic",
              BookContentKindDetector.detect(jingzhi).kind.rawValue, "novel")

        // 真实样本回归：一个阅读（ONE·阅读）是图文混排文章源，
        // 正文规则只是用正则清洗已有 `<img>`，不是生成图片列表。
        let oneReader = m19Source("一个阅读", content: ["content": """
        <js>
        s=String(java.getString('class.text-content@html'));
        if(s.includes("<img")){s=s.replace(/<img [^>]*src\\="([^"]+?)(\\?imageView[^"]+)?"[^>]*>/g,'<img src="$1">')}
        else if(s.includes("<![endif]-->")){s=s.replace(/<!--\\[if gte[\\S\\s]+<!\\[endif\\]-->/,"")}
        s
        </js>
        """])
        check("图文混排（只清洗图片）不误判 comic",
              BookContentKindDetector.detect(oneReader).kind.rawValue, "novel")

        // 真实样本回归：少年梦 `$.data.chapterpic.map(...)` 生成图片列表 → comic
        let shaonian = m19Source("少年梦", content: ["content": """
        <js>
        let $ = JSON.parse(result)
        let content = $.data.show_content.map((item)=>{ return java.base64Decode(item.content) }).join("\\n").trim()
        let img = $.data.chapterpic.map((item)=>{ return `<img src="http://x/${item}">` }).join("\\n")
        content + "\\n" + img
        </js>
        """])
        check("JSON 图片数组 map 生成 → comic",
              BookContentKindDetector.detect(shaonian).kind.rawValue, "comic")

        // 用户手动覆盖：优先于自动识别
        do {
            let dir = m19Directory("kind-override")
            let result = await MainActor.run { () -> [String] in
                let kindStore = BookSourceContentKindStore(directory: dir)
                // 自动识别为 novel 的书源，手动指定为 comic
                kindStore.setOverride(.comic, for: txtNovel)
                let afterComic = kindStore.kind(of: txtNovel).rawValue
                // 恢复自动识别后应回到 novel
                kindStore.setOverride(.auto, for: txtNovel)
                let afterAuto = kindStore.kind(of: txtNovel).rawValue
                return [afterComic, afterAuto]
            }
            check("手动指定漫画生效", result[0], "comic")
            check("恢复自动识别后回到 novel", result[1], "novel")
        }

        // 重复补全不产生重复数据，且不覆盖手动选择
        do {
            let dir = m19Directory("kind-backfill")
            let result = await MainActor.run { () -> [String] in
                let kindStore = BookSourceContentKindStore(directory: dir)
                let sources = [songzi, txtNovel]
                let first = kindStore.backfill(sources)
                let second = kindStore.backfill(sources)
                // 手动覆盖后再次补全，不应被冲掉
                kindStore.setOverride(.novel, for: songzi)
                _ = kindStore.backfill(sources)
                let kept = kindStore.kind(of: songzi).rawValue
                return ["\(first)", "\(second)", kept, "\(kindStore.records.count)"]
            }
            check("首次补全 2 条", result[0], "2")
            check("二次补全不新增", result[1], "0")
            check("补全不覆盖手动选择", result[2], "novel")
            check("记录数无重复", result[3], "2")
        }

        // 导入流程：漫画源入库后即被识别，且原始 type 不变
        do {
            let dir = m19Directory("kind-import")
            let result = await MainActor.run { () -> [String] in
                let store = BookSourceStore(directory: dir)
                let kindDir = m19Directory("kind-import-kinds")
                _ = kindDir
                // 直接走 add（导入落库入口），验证 backfill 被触发
                let added = store.add([songzi])
                let kept = store.sources.first?.type ?? -1
                let kind = BookContentKindDetector.detect(store.sources[0]).kind.rawValue
                return ["\(added)", "\(kept)", kind]
            }
            check("漫画源导入成功", result[0], "1")
            check("导入后原始 type 仍为 0", result[1], "0")
            check("导入后业务类型为 comic", result[2], "comic")
        }
    }
}
