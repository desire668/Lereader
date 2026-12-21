import Foundation
import SwiftData
import CryptoKit
import JavaScriptCore
import CoreFoundation

extension UnitTests {
    @MainActor
    static func runCatalogRefreshTests() async {
        print("M17 目录基线")

        let m17Root = FileManager.default.temporaryDirectory
            .appendingPathComponent("m17-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: m17Root, withIntermediateDirectories: true)
        let m17Source = sampleSource(name: "目录源", url: "https://catalog.example")
        let m17BookID = UUID()
        let m17Link = RemoteBookLink(sourceID: m17Source.id,
                                     sourceURL: m17Source.sourceURL,
                                     sourceName: m17Source.name,
                                     bookURL: "https://catalog.example/book/1",
                                     bookName: "目录测试书")

        func catEntry(_ name: String, _ url: String, body: String? = nil) -> RemoteCatalogEntry {
            RemoteCatalogEntry(name: name, url: url, requestBody: body)
        }

        func cat(_ name: String, _ url: String, body: String? = nil) -> RemoteChapter {
            var chapter = RemoteChapter(name: name, url: url)
            if let body {
                chapter.requestSpec = LegadoRequestSpec(url: url, method: "POST", body: body)
            }
            return chapter
        }

        enum TocFailure: Sendable {
            case cancel
            case network
        }

        func saveBase(_ chapters: [RemoteChapter], bookID: UUID? = nil) {
            _ = RemoteCatalogStore.save(RemoteCatalogSnapshot(link: m17Link, chapters: chapters),
                                        bookID: bookID ?? m17BookID,
                                        root: m17Root)
        }

        func planOf(_ chapters: [RemoteChapter],
                    key: String,
                    index: Int = 0,
                    offset: Int = 0,
                    verify: Bool = true,
                    length: Int? = nil,
                    lengthFailure: Bool = false,
                    failure: TocFailure? = nil,
                    bookID: UUID? = nil) async throws -> RemoteCatalogRefreshPlan {
            try await RemoteCatalogRefreshService.prepare(
                bookID: bookID ?? m17BookID,
                link: m17Link,
                chapterKey: key,
                storedIndex: index,
                offset: offset,
                baselineRoot: m17Root,
                verifyOffset: verify,
                tocFetcher: { _ in
                    switch failure {
                    case .cancel: throw CancellationError()
                    case .network: throw URLError(.notConnectedToInternet)
                    case nil: break
                    }
                    return RemoteBookDetail(name: "目录测试书",
                                            author: "作者",
                                            kind: "",
                                            intro: "",
                                            coverURL: "",
                                            lastChapter: chapters.last?.name ?? "",
                                            chapters: chapters)
                },
                chapterLengthFetcher: { _, _ in
                    if lengthFailure { throw URLError(.timedOut) }
                    return length ?? 99999
                })
        }


        let baseChapters = [cat("第1章 起", "https://c.example/c1"),
                            cat("第2章 承", "https://c.example/c2"),
                            cat("第3章 转", "https://c.example/c3")]
        saveBase(baseChapters)

        let loadedBase = RemoteCatalogStore.load(bookID: m17BookID, root: m17Root)
        check("基线可读回", "\(loadedBase?.count ?? -1)", "3")
        check("基线保存时间存在", "\(loadedBase?.savedAt != nil)", "true")
        check("基线指纹稳定",
              "\(loadedBase?.fingerprint == RemoteCatalogStore.load(bookID: m17BookID, root: m17Root)?.fingerprint)",
              "true")
        check("章节 id 与 RemoteChapter 一致",
              catEntry("第1章 起", "https://c.example/c1").id,
              RemoteChapter(name: "第1章 起", url: "https://c.example/c1").id)
        check("anchor 不含章节名",
              catEntry("第2章 承", "https://c.example/c2").anchor,
              "https://c.example/c2")
        var postEntryChapter = cat("第5章 试", "https://p.example/read", body: #"{"seq":1}"#)
        check("POST 章节 id 含请求体",
              RemoteCatalogEntry(postEntryChapter).id,
              "https://p.example/read#第5章 试#" + #"{"seq":1}"#)
        check("POST 章节 anchor 含请求体",
              RemoteCatalogEntry(postEntryChapter).anchor,
              "https://p.example/read#" + #"{"seq":1}"#)
        let renamedPostChapter = cat("第5章 试炼", "https://p.example/read", body: #"{"seq":1}"#)
        check("改名不改 anchor",
              RemoteCatalogEntry(renamedPostChapter).anchor,
              catEntry("第5章 试", "https://p.example/read", body: #"{"seq":1}"#).anchor)
        let otherSourceLink = RemoteBookLink(sourceID: m17Source.id,
                                             sourceURL: "https://other.example",
                                             sourceName: "别的源",
                                             bookURL: m17Link.bookURL,
                                             bookName: "目录测试书")
        check("基线不跨书源复用", "\(loadedBase?.matches(link: otherSourceLink) ?? true)", "false")
        check("已有基线不重复写入",
              "\(RemoteCatalogStore.recordIfAbsent(chapters: baseChapters, link: m17Link, bookID: m17BookID, root: m17Root))",
              "false")
        check("打开阅读器不覆盖已有基线",
              "\(RemoteCatalogStore.recordIfAbsent(chapters: [cat("第1章 起", "https://c.example/c1")], link: m17Link, bookID: m17BookID, root: m17Root))",
              "false")
        check("基线仍保留原章数",
              "\(RemoteCatalogStore.load(bookID: m17BookID, root: m17Root)?.count ?? -1)", "3")
        let reclaimID = UUID()
        _ = RemoteCatalogStore.save(RemoteCatalogSnapshot(link: m17Link, chapters: baseChapters),
                                    bookID: reclaimID,
                                    root: m17Root)
        check("换源后旧基线被替换",
              "\(RemoteCatalogStore.recordIfAbsent(chapters: baseChapters, link: otherSourceLink, bookID: reclaimID, root: m17Root))",
              "true")

        // 七猫等 APP 接口书源的章节地址是 data URL + type:qm，快照必须保留完整请求规格，
        // 否则第二次打开书籍时正文规则会把明文当成十六进制解析，显示「没有获取到内容」。
        let qmChapterURL = "data:;base64,MTcxMDQ4NjAyMDAwMDEvNjkxNWE3MGY5MGY2Y2QxYWNlY2ZkOGQ1M2ZlMDcxZmMvMA=="
        let qmSpec = LegadoRequestSpec(url: qmChapterURL, method: "GET", type: "qm")
        let qmChapterID = UUID()
        let qmChapter = RemoteChapter(name: "第1章 起点", url: qmChapterURL, requestSpec: qmSpec)
        _ = RemoteCatalogStore.save(RemoteCatalogSnapshot(link: m17Link, chapters: [qmChapter]),
                                    bookID: qmChapterID,
                                    root: m17Root)
        let qmLoaded = RemoteCatalogStore.load(bookID: qmChapterID, root: m17Root)
        check("七猫快照保留章节 type 规格",
              qmLoaded?.entries.first?.remoteChapter.requestSpec?.type ?? "",
              "qm")
        check("七猫快照无需恢复",
              "\(qmLoaded?.needsRequestSpecRecovery ?? true)", "false")
        check("七猫章节稳定 ID 不变",
              qmLoaded?.entries.first?.id ?? "",
              qmChapter.id)
        check("七猫章节 anchor 不变",
              qmLoaded?.entries.first?.anchor ?? "",
              qmChapterURL)

        // 旧版快照没有 requestSpec / chapterRequestsPersisted 字段：data URL 章节要触发一次恢复。
        let legacyID = UUID()
        let legacySnapshot = RemoteCatalogSnapshot(
            sourceURL: m17Link.sourceURL,
            bookURL: m17Link.bookURL,
            savedAt: Date(),
            entries: [RemoteCatalogEntry(name: "第1章 旧缓存", url: qmChapterURL)],
            chapterRequestsPersisted: nil)
        _ = RemoteCatalogStore.save(legacySnapshot, bookID: legacyID, root: m17Root)
        check("旧版 data URL 快照需要恢复",
              "\(RemoteCatalogStore.load(bookID: legacyID, root: m17Root)?.needsRequestSpecRecovery ?? false)",
              "true")
        check("旧版快照恢复时允许覆盖",
              "\(RemoteCatalogStore.recordIfAbsent(chapters: [qmChapter], link: m17Link, bookID: legacyID, root: m17Root))",
              "true")
        let recovered = RemoteCatalogStore.load(bookID: legacyID, root: m17Root)
        check("恢复后快照保留 type 规格",
              recovered?.entries.first?.remoteChapter.requestSpec?.type ?? "",
              "qm")
        check("恢复后不再触发恢复",
              "\(recovered?.needsRequestSpecRecovery ?? true)", "false")
        check("恢复后不重复覆盖",
              "\(RemoteCatalogStore.recordIfAbsent(chapters: [qmChapter], link: m17Link, bookID: legacyID, root: m17Root))",
              "false")
        check("普通 HTTP 快照不需要恢复",
              "\(RemoteCatalogStore.load(bookID: m17BookID, root: m17Root)?.needsRequestSpecRecovery ?? true)",
              "false")
        let legacyPostID = UUID()
        let legacyPost = RemoteCatalogSnapshot(
            sourceURL: m17Link.sourceURL,
            bookURL: m17Link.bookURL,
            savedAt: Date(),
            entries: [RemoteCatalogEntry(name: "第2章 旧 POST",
                                         url: "data:text/plain;base64,eyJzZXEiOjF9",
                                         requestBody: #"{"seq":1}"#)],
            chapterRequestsPersisted: nil)
        _ = RemoteCatalogStore.save(legacyPost, bookID: legacyPostID, root: m17Root)
        check("旧版 POST 快照可按请求体恢复，不触发恢复",
              "\(RemoteCatalogStore.load(bookID: legacyPostID, root: m17Root)?.needsRequestSpecRecovery ?? true)",
              "false")

        print("M17 目录差异")

        do {
            let plan = try await planOf(baseChapters, key: baseChapters[1].id, index: 1, offset: 120)
            check("完全一致：无变化", "\(plan.diff?.hasChanges ?? true)", "false")
            check("完全一致：未变化章数", "\(plan.diff?.unchangedCount ?? -1)", "3")
            check("完全一致：匹配为 exact", plan.progress.match.kind.rawValue, "exact")
            check("完全一致：保留偏移", "\(plan.progress.newOffset)", "120")
            check("完全一致：策略保留", plan.progress.policy.rawValue, "preserved")
            check("完全一致：同锚点不校验长度", "\(plan.progress.verifiedLength == nil)", "true")
        } catch {
            check("完全一致：不应报错", "\(error)", "成功")
        }

        let addedChapters = baseChapters + [cat("第4章 合", "https://c.example/c4")]
        do {
            let plan = try await planOf(addedChapters, key: baseChapters[1].id, index: 1, offset: 50)
            check("新增章节：计数", "\(plan.diff?.added.count ?? -1)", "1")
            check("新增章节：不算顺序变化", "\(plan.diff?.reordered.count ?? -1)", "0")
            check("新增章节：新总数", "\(plan.newCount)", "4")
            check("新增章节：原章节仍匹配", plan.progress.match.kind.rawValue, "exact")
        } catch {
            check("新增章节：不应报错", "\(error)", "成功")
        }

        do {
            let plan = try await planOf([baseChapters[0], baseChapters[2]],
                                        key: baseChapters[1].id, index: 1, offset: 300)
            check("删除章节：计数", "\(plan.diff?.removed.count ?? -1)", "1")
            check("删除当前章：识别为已删除", "\(plan.progress.originRemoved)", "true")
            check("删除当前章：定位到原上一章", plan.progress.policy.rawValue, "locatedAtPrevious")
            check("删除当前章：新索引", "\(plan.progress.newIndex ?? -1)", "0")
            check("删除当前章：从章首开始", "\(plan.progress.newOffset)", "0")
        } catch {
            check("删除章节：不应报错", "\(error)", "成功")
        }

        do {
            let plan = try await planOf([baseChapters[1], baseChapters[2]],
                                        key: baseChapters[0].id, index: 0, offset: 66)
            check("首章被删：无上一章时用下一章", plan.progress.policy.rawValue, "locatedAtNext")
            check("首章被删：新索引", "\(plan.progress.newIndex ?? -1)", "0")
        } catch {
            check("首章被删：不应报错", "\(error)", "成功")
        }

        do {
            let renamed = [baseChapters[0],
                           cat("第2章 承（修订）", "https://c.example/c2"),
                           baseChapters[2]]
            let plan = try await planOf(renamed, key: baseChapters[1].id, index: 1, offset: 88)
            check("标题变化：计入改名", "\(plan.diff?.renamed.count ?? -1)", "1")
            check("标题变化：不算增删",
                  "\((plan.diff?.added.count ?? 0) + (plan.diff?.removed.count ?? 0))", "0")
            check("标题变化：按章节地址匹配", plan.progress.match.kind.rawValue, "exact")
            check("标题变化：偏移保留", "\(plan.progress.newOffset)", "88")
            check("标题变化：采用新名称", plan.chapters[1].name, "第2章 承（修订）")
        } catch {
            check("标题变化：不应报错", "\(error)", "成功")
        }

        do {
            saveBase([cat("第1章 起", "https://w.example/1")])
            let plan = try await planOf([cat("第1章&nbsp; 起", "https://w.example/1")],
                                        key: "https://w.example/1#第1章 起",
                                        index: 0)
            check("只差空白的标题不算改名", "\(plan.diff?.renamed.count ?? -1)", "0")
            check("只差空白视为未变化", "\(plan.diff?.hasChanges ?? true)", "false")
        } catch {
            check("空白差异：不应报错", "\(error)", "成功")
        }

        do {
            saveBase(baseChapters)
            let reordered = [baseChapters[0], baseChapters[2], baseChapters[1]]
            let plan = try await planOf(reordered, key: baseChapters[1].id, index: 1, offset: 10)
            check("顺序调整：计数", "\(plan.diff?.reordered.count ?? -1)", "1")
            check("顺序调整：不算增删",
                  "\((plan.diff?.added.count ?? 0) + (plan.diff?.removed.count ?? 0))", "0")
            check("顺序调整：未变化章数", "\(plan.diff?.unchangedCount ?? -1)", "2")
            check("顺序调整：进度跟随章节", "\(plan.progress.newIndex ?? -1)", "2")
        } catch {
            check("顺序调整：不应报错", "\(error)", "成功")
        }

        do {
            let old = (1...5).map { cat("第\($0)章", "https://m.example/\($0)") }
            saveBase(old)
            let inserted = [cat("第0章 上", "https://m.example/0a"),
                            cat("第0章 下", "https://m.example/0b")] + old
            let plan = try await planOf(inserted, key: old[2].id, index: 2, offset: 321)
            check("中间章节刷新：索引跟随", "\(plan.progress.newIndex ?? -1)", "4")
            check("中间章节刷新：偏移保留", "\(plan.progress.newOffset)", "321")
            check("中间章节刷新：策略保留", plan.progress.policy.rawValue, "preserved")
            check("中间章节刷新：可直接提交", "\(plan.canCommit)", "true")
        } catch {
            check("中间章节刷新：不应报错", "\(error)", "成功")
        }

        do {
            let mapping = RemoteCatalogChapterMappingService.map(
                oldEntries: baseChapters.map(RemoteCatalogEntry.init),
                newChapters: [baseChapters[2], baseChapters[0], baseChapters[1]]
            )
            check("章节映射：旧首章映射到新索引 1",
                  "\(mapping.newIndex(forOldIndex: 0) ?? -1)", "1")
            check("章节映射：旧末章映射到新索引 0",
                  "\(mapping.newIndex(forOldIndex: 2) ?? -1)", "0")
        }

        do {
            saveBase(baseChapters)
            let relocated = [baseChapters[0],
                             cat("第2章 承", "https://c.example/c2-v2"),
                             baseChapters[2]]
            let plan = try await planOf(relocated, key: baseChapters[1].id, index: 1, offset: 500,
                                        length: 400)
            check("地址变化：计入 relocation", "\(plan.diff?.relocated.count ?? -1)", "1")
            check("地址变化：算作改动", "\(plan.diff?.hasChanges ?? false)", "true")
            check("地址变化：偏移按新正文收敛", "\(plan.progress.newOffset)", "400")
            check("地址变化：记录新正文长度", "\(plan.progress.verifiedLength ?? -1)", "400")
            check("地址变化：仍然保留章内位置", plan.progress.policy.rawValue, "preserved")
        } catch {
            check("地址变化：不应报错", "\(error)", "成功")
        }

        do {
            saveBase([cat("第5章 试", "https://p.example/read", body: #"{"seq":1}"#)])
            let changedBody = [cat("第5章 试", "https://p.example/read", body: #"{"seq":2}"#)]
            let plan = try await planOf(changedBody, key: "https://p.example/read#第5章 试#" + #"{"seq":1}"#)
            check("请求参数变化：计入 relocation", "\(plan.diff?.relocated.count ?? -1)", "1")
            check("请求参数变化：不算一删一增",
                  "\((plan.diff?.added.count ?? 0) + (plan.diff?.removed.count ?? 0))", "0")
        } catch {
            check("请求参数变化：不应报错", "\(error)", "成功")
        }

        do {
            saveBase([cat("第1章 序", "https://d.example/1"), cat("第2章 试炼", "https://d.example/2")])
            let duplicated = [cat("第1章 序", "https://d.example/1"),
                              cat("第2章 试炼", "https://d.example/2a"),
                              cat("第9章 试炼", "https://d.example/9")]
            let plan = try await planOf(duplicated, key: "https://d.example/2#第2章 试炼", index: 1)
            check("同名多候选：不合并", "\(plan.diff?.relocated.count ?? -1)", "0")
            check("同名多候选：标不确定", "\((plan.diff?.uncertain.count ?? 0) > 0)", "true")
            check("同名多候选：删除项仍在", "\(plan.diff?.removed.count ?? -1)", "1")
            check("同名多候选：新增项仍在", "\(plan.diff?.added.count ?? -1)", "2")
        } catch {
            check("同名多候选：不应报错", "\(error)", "成功")
        }

        do {
            let mergeSplit = ChapterMatcher.match(originTitle: "第5章 决战",
                                                  originIndex: 4,
                                                  originTotal: 20,
                                                  targetTitles: ["第6章 决战 上", "第6章 决战 下"])
            check("合并拆分判为歧义", mergeSplit.kind.rawValue, "ambiguous")
        }

        print("M17 进度迁移")

        do {
            saveBase([cat("第1章 序", "https://e.example/1"),
                      cat("第2章 试炼", "https://e.example/2"),
                      cat("第3章 尾", "https://e.example/3")])
            let ambiguous = [cat("第5章 试炼", "https://e.example/5a"),
                             cat("第5章 试炼", "https://e.example/5b")]
            let plan = try await planOf(ambiguous, key: "https://e.example/2#第2章 试炼", index: 1)
            check("同名多候选：按顺序匹配", "\(plan.progress.newIndex ?? -1)", "0")
            check("同名多候选：直接保留进度", plan.progress.policy.rawValue, "preserved")
            check("同名多候选：可直接提交", "\(plan.canCommit)", "true")
        } catch {
            check("同名多候选：不应报错", "\(error)", "成功")
        }

        do {
            let old = [cat("第1话", "https://comic.example/1"),
                       cat("第2话", "https://comic.example/2")]
            saveBase(old)
            let new = [cat("第1话", "https://comic.example/1-v2"),
                       cat("第2话", "https://comic.example/2-v2"),
                       cat("第2话", "https://comic.example/2-extra")]
            let plan = try await planOf(new, key: old[1].id, index: 1, offset: 0)
            check("漫画同名章：按顺序取第一个候选",
                  "\(plan.progress.newIndex ?? -1)", "1")
            check("漫画同名章：可直接提交", "\(plan.canCommit)", "true")
            check("漫画同名章：保留全部新章", "\(plan.newCount)", "3")
        } catch {
            check("漫画同名章：不应报错", "\(error)", "成功")
        }

        do {
            saveBase([cat("第1章 孤章", "https://f.example/1")])
            let plan = try await planOf([cat("第9章 无关", "https://f.example/9")],
                                        key: "https://f.example/1#第1章 孤章", index: 0)
            check("未匹配且无邻章：保留旧进度", plan.progress.policy.rawValue, "keptOld")
            check("未匹配：不跳第一章", "\(plan.progress.newIndex == nil)", "true")
            check("未匹配：仍可直接更新目录", "\(plan.canCommit)", "true")
            let fake = FakeSwitchBook(chapterKey: "https://f.example/1#第1章 孤章",
                                      chapterCount: 1,
                                      lastReadChapter: 0,
                                      offset: 42,
                                      page: 2,
                                      progress: 0.4)
            _ = RemoteCatalogCommit.apply(plan, to: fake)
            check("未匹配：保留原章节键", fake.remoteChapterKey,
                  "https://f.example/1#第1章 孤章")
            check("未匹配：保留原偏移", "\(fake.lastReadCharOffset)", "42")
            check("未匹配：保留原页码", "\(fake.lastReadPage)", "2")
        } catch {
            check("未匹配：不应报错", "\(error)", "成功")
        }

        do {
            saveBase([cat("第12章 风雪夜归人", "https://i.example/12")])
            let plan = try await planOf([cat("第45章 风雪夜归人啊", "https://i.example/45")],
                                        key: "https://i.example/12#第12章 风雪夜归人",
                                        index: 0,
                                        offset: 700)
            check("模糊匹配：类型", plan.progress.match.kind.rawValue, "fuzzy")
            check("模糊匹配：从章首开始", "\(plan.progress.newOffset)", "0")
            check("模糊匹配：策略为归零", plan.progress.policy.rawValue, "dropped")
            check("模糊匹配：可直接提交", "\(plan.canCommit)", "true")
        } catch {
            check("模糊匹配：不应报错", "\(error)", "成功")
        }

        do {
            saveBase([cat("第2章 承", "https://j.example/c2")])
            let plan = try await planOf([cat("第2章 承", "https://j.example/c2-new")],
                                        key: "https://j.example/c2#第2章 承",
                                        index: 0,
                                        offset: 500,
                                        lengthFailure: true)
            check("校验失败仍可刷新", "\(plan.newCount)", "1")
            check("校验失败保留原偏移", "\(plan.progress.newOffset)", "500")
            checkContains("校验失败有说明", plan.progress.note, "未能校验")
            check("校验失败不标记已验证", "\(plan.progress.verifiedLength == nil)", "true")
        } catch {
            check("校验失败：不应报错", "\(error)", "成功")
        }

        check("偏移收敛到正文长度",
              "\(RemoteProgressMigrationService.clampOffset(900, textLength: 500))", "500")
        check("偏移不越界时保持",
              "\(RemoteProgressMigrationService.clampOffset(88, textLength: 500))", "88")
        check("空正文保留原偏移",
              "\(RemoteProgressMigrationService.clampOffset(88, textLength: 0))", "88")
        check("邻章兜底只认唯一同名",
              "\(RemoteProgressMigrationService.uniqueIndex(for: "第2章 承", in: ["第1章 起", "第2章 承"]) ?? -1)",
              "1")
        check("邻章兜底拒绝多候选",
              "\(RemoteProgressMigrationService.uniqueIndex(for: "第2章 承", in: ["第2章 承", "第2章 承"]) == nil)",
              "true")

        print("M17 目录校验")

        do {
            _ = try await planOf([], key: baseChapters[0].id)
            check("空目录被拒绝", "没有报错", "应报错")
        } catch {
            checkContains("空目录给出原因", error.localizedDescription, "没有取到目录")
            check("空目录不覆盖旧基线",
                  "\(RemoteCatalogStore.load(bookID: m17BookID, root: m17Root)?.count ?? -1)",
                  "1")
        }

        do {
            _ = try await planOf([cat("", "https://g.example/1")], key: baseChapters[0].id)
            check("缺章节名被拒绝", "没有报错", "应报错")
        } catch {
            checkContains("缺章节名给出原因", error.localizedDescription, "没有章节名")
        }

        do {
            _ = try await planOf([cat("第1章 甲", "https://g.example/2"),
                                  cat("第1章 甲", "https://g.example/2")],
                                 key: baseChapters[0].id)
            check("重复章节被拒绝", "没有报错", "应报错")
        } catch {
            checkContains("重复章节给出原因", error.localizedDescription, "重复")
        }

        let shrinkBase = (1...20).map { cat("第\($0)章 内\($0)", "https://h.example/\($0)") }
        let shrinkNew = (1...5).map { cat("第\($0)章 内\($0)", "https://h.example/\($0)") }
        do {
            saveBase(shrinkBase)
            _ = try await planOf(shrinkNew, key: "https://h.example/1#第1章 内1")
            check("章数异常减少被拒绝", "没有报错", "应报错")
        } catch {
            check("章数异常减少不要求确认",
                  "\((error as? RemoteCatalogRefreshError)?.errorDescription?.contains("已保留原目录") ?? false)",
                  "true")
            check("异常目录不覆盖旧基线",
                  "\(RemoteCatalogStore.load(bookID: m17BookID, root: m17Root)?.count ?? -1)",
                  "20")
        }

        do {
            _ = try await planOf(baseChapters, key: baseChapters[0].id, failure: .network)
            check("请求失败被上报", "没有报错", "应报错")
        } catch {
            checkContains("请求失败给出原因", error.localizedDescription, "获取目录失败")
            check("请求失败不覆盖旧基线",
                  "\(RemoteCatalogStore.load(bookID: m17BookID, root: m17Root)?.count ?? -1)",
                  "20")
        }

        do {
            _ = try await planOf(baseChapters, key: baseChapters[0].id, failure: .cancel)
            check("取消被上报", "没有报错", "应报错")
        } catch {
            check("取消有独立文案", error.localizedDescription, "目录刷新已取消。")
        }

        do {
            let freshID = UUID()
            let fresh = try await planOf(baseChapters, key: baseChapters[0].id, offset: 10, bookID: freshID)
            check("首次刷新无基线", "\(fresh.diff == nil)", "true")
            check("首次刷新按标题定位", fresh.progress.match.kind.rawValue, "exact")
            check("首次刷新原章数为零", "\(fresh.previousCount)", "0")
        } catch {
            check("首次刷新：不应报错", "\(error)", "成功")
        }

        do {
            let foreignID = UUID()
            _ = RemoteCatalogStore.save(RemoteCatalogSnapshot(link: otherSourceLink, chapters: baseChapters),
                                        bookID: foreignID,
                                        root: m17Root)
            let plan = try await planOf(baseChapters, key: baseChapters[0].id, bookID: foreignID)
            check("其他书源的基线不参与比对", "\(plan.diff == nil)", "true")
        } catch {
            check("其他书源基线：不应报错", "\(error)", "成功")
        }

        print("M17 提交与回滚")

        // 前面几组用例把基线换成了别的目录，这里恢复成本组要用的三章。
        saveBase(baseChapters)

        do {
            let plan = try await planOf(baseChapters, key: baseChapters[1].id, index: 1, offset: 120)
            let fake = FakeSwitchBook(chapterKey: baseChapters[1].id,
                                      chapterCount: 3,
                                      lastReadChapter: 1,
                                      offset: 120,
                                      page: 5,
                                      progress: 0.3)
            let snapshot = RemoteCatalogCommit.apply(plan, to: fake)
            check("提交后章数", "\(fake.remoteChapterCount)", "3")
            check("提交后章节键", fake.remoteChapterKey, baseChapters[1].id)
            check("提交后索引", "\(fake.lastReadChapter)", "1")
            check("提交后偏移", "\(fake.lastReadCharOffset)", "120")
            check("提交后页码归零", "\(fake.lastReadPage)", "0")
            check("提交不改书源绑定", "\(fake.remoteLinkData == nil)", "true")

            // 模拟 context.save 失败后的回滚
            RemoteCatalogCommit.restore(snapshot, to: fake)
            check("回滚章节键", fake.remoteChapterKey, baseChapters[1].id)
            check("回滚页码", "\(fake.lastReadPage)", "5")
            check("回滚偏移", "\(fake.lastReadCharOffset)", "120")
            check("回滚进度", "\(fake.totalProgress)", "0.3")
        } catch {
            check("提交：不应报错", "\(error)", "成功")
        }

        do {
            let plan = try await planOf(addedChapters, key: baseChapters[1].id, index: 1, offset: 60)
            let fake = FakeSwitchBook(chapterKey: baseChapters[1].id,
                                      chapterCount: 3,
                                      lastReadChapter: 1,
                                      offset: 60,
                                      page: 3,
                                      progress: 0.3)
            _ = RemoteCatalogCommit.apply(plan, to: fake)
            check("新增章节：直接提交新章数", "\(fake.remoteChapterCount)", "4")
            check("新增章节：进度索引不变", "\(fake.lastReadChapter)", "1")
            check("新增章节：章节键不变", fake.remoteChapterKey, baseChapters[1].id)
            check("新增章节：偏移不变", "\(fake.lastReadCharOffset)", "60")
        } catch {
            check("新增章节：不应报错", "\(error)", "成功")
        }

        do {
            let reordered = [baseChapters[0], baseChapters[2], baseChapters[1]]
            let plan = try await planOf(reordered,
                                        key: baseChapters[1].id,
                                        index: 1,
                                        offset: 66)
            let fake = FakeSwitchBook(chapterKey: baseChapters[1].id,
                                      chapterCount: 3,
                                      lastReadChapter: 1,
                                      offset: 66,
                                      page: 2,
                                      progress: 0.3)
            _ = RemoteCatalogCommit.apply(plan, to: fake)
            check("顺序变化：按 URL 跟随章节", "\(fake.lastReadChapter)", "2")
            check("顺序变化：章节键保持", fake.remoteChapterKey, baseChapters[1].id)
            check("顺序变化：偏移保持", "\(fake.lastReadCharOffset)", "66")
        } catch {
            check("顺序变化：不应报错", "\(error)", "成功")
        }

        print("M17 缓存剪枝")

        do {
            let cacheDir = m17Root.appendingPathComponent("cache", isDirectory: true)
            let keptChapter = cat("第1章 起", "https://k.example/c1")
            let staleChapter = cat("第2章 承", "https://k.example/c2")
            let provider = FakeProvider(toc: RemoteBookDetail(name: "目录测试书",
                                                            author: "",
                                                            kind: "",
                                                            intro: "",
                                                            coverURL: "",
                                                            lastChapter: "",
                                                            chapters: [keptChapter, staleChapter]),
                                        texts: [keptChapter.id: String(repeating: "正文", count: 100),
                                                staleChapter.id: String(repeating: "旧文", count: 100)])
            let cache = RemoteChapterCache(provider: provider, directory: cacheDir)
            _ = try? await cache.text(for: keptChapter, link: m17Link)
            _ = try? await cache.text(for: staleChapter, link: m17Link)

            let otherBookLink = RemoteBookLink(sourceID: m17Source.id,
                                               sourceURL: m17Link.sourceURL,
                                               sourceName: m17Link.sourceName,
                                               bookURL: "https://catalog.example/book/2",
                                               bookName: "另一本")
            _ = try? await cache.text(for: keptChapter, link: otherBookLink)

            func cacheFile(_ chapter: RemoteChapter, _ link: RemoteBookLink) -> URL {
                RemoteChapterCache.fileURL(key: RemoteChapterCache.cacheKey(chapter: chapter, link: link),
                                           link: link,
                                           root: cacheDir)
            }
            let keptFile = cacheFile(keptChapter, m17Link)
            let staleFile = cacheFile(staleChapter, m17Link)
            let otherFile = cacheFile(keptChapter, otherBookLink)
            check("缓存文件已写盘", "\(fileExists(keptFile) && fileExists(staleFile))", "true")

            let result = await cache.prune(link: m17Link, keeping: [keptChapter.id])
            check("只删失效章节缓存", "\(result.diskRemoved)", "1")
            check("有效章节缓存保留", "\(fileExists(keptFile))", "true")
            check("失效章节缓存已删", "\(fileExists(staleFile))", "false")
            check("其他书缓存不受影响", "\(fileExists(otherFile))", "true")
            check("内存同步清理", "\(result.memory)", "1")
            check("内存保留有效章节",
                  await cache.cachedText(for: keptChapter, link: m17Link) != nil ? "true" : "false",
                  "true")
        }

        print("M17 并发与顺序算法")

        let gateBookID = UUID()
        let gateResults = await MainActor.run { () -> (Bool, Bool, Bool) in
            let first = RemoteCatalogRefreshGate.begin(gateBookID)
            let second = RemoteCatalogRefreshGate.begin(gateBookID)
            RemoteCatalogRefreshGate.end(gateBookID)
            let third = RemoteCatalogRefreshGate.begin(gateBookID)
            RemoteCatalogRefreshGate.end(gateBookID)
            return (first, second, third)
        }
        check("首次刷新可加锁", "\(gateResults.0)", "true")
        check("重复刷新被拦截", "\(gateResults.1)", "false")
        check("结束后可再次加锁", "\(gateResults.2)", "true")

        // MARK: - 字体字重（M18-B1）
    }
}
