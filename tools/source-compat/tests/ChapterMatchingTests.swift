import Foundation
import SwiftData
import CryptoKit
import JavaScriptCore
import CoreFoundation

extension UnitTests {
    @MainActor
    static func runChapterMatchingTests() async {
        print("M16 章节匹配")

        func titlesOf(_ names: [String]) -> [String] { names }

        // 完全一致
        let m1 = ChapterMatcher.match(originTitle: "第1章 陨落的天才", originIndex: 0, originTotal: 3,
                                      targetTitles: titlesOf(["第1章 陨落的天才", "第2章 斗气"]))
        check("完全一致标题", m1.kind.rawValue, "exact")
        check("完全一致索引", "\(m1.targetIndex ?? -1)", "0")
        check("完全一致可信度", "\(m1.confidence)", "1.0")
        check("完全一致无需确认", "\(m1.kind.needsConfirmation)", "false")

        // 编号写法差异（中文数字 / 阿拉伯数字）
        let m2 = ChapterMatcher.match(originTitle: "第一章 陨落的天才", originIndex: 0, originTotal: 2,
                                      targetTitles: titlesOf(["第1章 陨落的天才", "第2章 斗气"]))
        check("中文数字与阿拉伯数字", m2.kind.rawValue, "normalized")
        check("规范化匹配索引", "\(m2.targetIndex ?? -1)", "0")

        // 标点与空格差异
        let m3 = ChapterMatcher.match(originTitle: "第1章：陨落的天才", originIndex: 0, originTotal: 2,
                                      targetTitles: titlesOf(["第1章 陨落的天才", "第2章 斗气"]))
        check("标点差异可匹配", m3.kind.rawValue, "normalized")

        // 卷名前缀
        let m4 = ChapterMatcher.match(originTitle: "【第一卷】第1章 陨落的天才", originIndex: 0, originTotal: 2,
                                      targetTitles: titlesOf(["第1章 陨落的天才", "第2章 斗气"]))
        check("卷名差异可匹配", m4.kind.rawValue, "normalized")

        // 章节号不同、标题高度相似：只能算模糊匹配，必须用户确认
        let m5 = ChapterMatcher.match(originTitle: "第12章 风起云涌的时刻", originIndex: 11, originTotal: 20,
                                      targetTitles: titlesOf(["第11章 风起云涌的时刻啊"]))
        check("编号变化只算模糊", m5.kind.rawValue, "fuzzy")
        check("模糊匹配需要确认", "\(m5.kind.needsConfirmation)", "true")

        // 编号不同但标题完全一致且有两个候选：宁可标歧义，不自动挑
        let m5b = ChapterMatcher.match(originTitle: "第12章 夜行", originIndex: 3, originTotal: 20,
                                       targetTitles: titlesOf(["第11章 夜行", "第13章 夜行"]))
        check("编号不同同名双候选为歧义", m5b.kind.rawValue, "ambiguous")

        // 相似度足够高才算 fuzzy
        let m6 = ChapterMatcher.match(originTitle: "第10章 风起云涌的时刻", originIndex: 5, originTotal: 20,
                                      targetTitles: titlesOf(["第11章 风起云涌的时刻啊", "第12章 无关章节"]))
        check("相似标题达到阈值", m6.kind.rawValue, "fuzzy")

        // 相似度不足 → unmatched
        let m7 = ChapterMatcher.match(originTitle: "第1章 开始", originIndex: 0, originTotal: 3,
                                      targetTitles: titlesOf(["第2章 结束", "第3章 后记"]))
        check("低相似度不匹配", m7.kind.rawValue, "unmatched")
        check("未匹配没有索引", "\(m7.targetIndex == nil)", "true")

        // 多个同名章节、没有上下文 → ambiguous，不能直接取第一个
        let m8 = ChapterMatcher.match(originTitle: "序章", originIndex: 0, originTotal: 3,
                                      targetTitles: titlesOf(["序章", "序章", "第1章 开始"]))
        check("同名章节无上下文为歧义", m8.kind.rawValue, "ambiguous")
        check("歧义保留候选", "\(m8.candidates.count)", "2")
        check("歧义不给索引", "\(m8.targetIndex == nil)", "true")

        // 同名章节 + 下一章能对上 → 可以定位，但可信度要低于完全一致
        let m9 = ChapterMatcher.match(originTitle: "序章", originIndex: 0, originTotal: 3,
                                      previousTitle: nil, nextTitle: "第1章 开始",
                                      targetTitles: titlesOf(["序章", "序章", "第1章 开始"]))
        check("上下文可消除同名歧义", m9.kind.rawValue, "exact")
        check("上下文选中正确条目", "\(m9.targetIndex ?? -1)", "1")

        // 章节合并 / 拆分
        let m10 = ChapterMatcher.match(originTitle: "第5章 决战", originIndex: 4, originTotal: 10,
                                       targetTitles: titlesOf(["第5章 决战 上", "第5章 决战 下"]))
        check("疑似拆分标记歧义", m10.kind.rawValue, "ambiguous")

        let m11 = ChapterMatcher.match(originTitle: "决战", originIndex: 4, originTotal: 10,
                                       targetTitles: titlesOf(["决战 上"]))
        check("无编号的拆分也可识别", m11.kind.rawValue, "ambiguous")

        // 两个候选相似度接近 → ambiguous
        let m12 = ChapterMatcher.match(originTitle: "第10章 风起云涌", originIndex: 9, originTotal: 20,
                                       targetTitles: titlesOf(["第11章 风起云涌", "第12章 风起云涌"]))
        check("相似候选并列标记歧义", m12.kind.rawValue, "ambiguous")

        // 空输入
        let m13 = ChapterMatcher.match(originTitle: "", originIndex: 0, originTotal: 1,
                                       targetTitles: titlesOf(["第1章"]))
        check("空标题不匹配", m13.kind.rawValue, "unmatched")
        let m14 = ChapterMatcher.match(originTitle: "第1章 开始", originIndex: 0, originTotal: 1,
                                       targetTitles: [])
        check("空目录不匹配", m14.kind.rawValue, "unmatched")

        // 手动选章
        let manualMatch = ChapterMatcher.manual(index: 2, targetTitles: titlesOf(["一", "二", "三"]),
                                                reason: "用户选择")
        check("手动选择类型", manualMatch.kind.rawValue, "manual")
        check("手动选择需要确认", "\(manualMatch.kind.needsConfirmation)", "true")
        check("手动选择索引", "\(manualMatch.targetIndex ?? -1)", "2")

        // 规范化辅助
        check("提取阿拉伯章节号", "\(ChapterMatcher.chapterNumber("第012章 起步") ?? -1)", "12")
        check("提取中文章节号", "\(ChapterMatcher.chapterNumber("第一百二十三章 终局") ?? -1)", "123")
        check("核心标题去卷名", ChapterMatcher.coreTitle("【第二卷】第3章 雨夜"), "雨夜")

        print("M16 换源候选与提交")

        let currentSource = sampleSource(name: "当前源", url: "https://cur.example")
        let validTarget = sampleSource(name: "目标源", url: "https://next.example")
        var disabledTarget = sampleSource(name: "停用源", url: "https://off.example")
        disabledTarget.enabled = false
        let audioTarget = BookSource(id: UUID(), name: "音频源", group: "", sourceURL: "https://audio.example",
                                     type: 1, enabled: true, enabledExplore: false, exploreURL: "",
                                     searchURL: "https://audio.example/s?q={{key}}", header: "", comment: "",
                                     weight: 0, lastUpdateTime: 0, importedAt: Date(),
                                     collectionName: nil, rawJSON: validTarget.rawJSON)
        let noSearchRaw = (try? JSONSerialization.data(withJSONObject:
            ["bookSourceName": "无搜索", "bookSourceUrl": "https://nosearch.example"])) ?? Data()
        let noSearchTarget = BookSource(id: UUID(), name: "无搜索", group: "",
                                        sourceURL: "https://nosearch.example", type: 0,
                                        enabled: true, enabledExplore: false, exploreURL: "",
                                        searchURL: "", header: "", comment: "", weight: 0,
                                        lastUpdateTime: 0, importedAt: Date(),
                                        collectionName: nil, rawJSON: noSearchRaw)

        let switchCandidates = RemoteSourceSwitchService.candidateSources(
            all: [currentSource, validTarget, disabledTarget, audioTarget, noSearchTarget],
            excludingSourceURL: currentSource.sourceURL)
        check("候选只留可搜索文本源", "\(switchCandidates.count)", "1")
        check("候选不包含当前来源", switchCandidates.first?.sourceURL ?? "", "https://next.example")
        check("停用源不作为候选", "\(switchCandidates.contains { $0.name == "停用源" })", "false")
        check("音频源不作为候选", "\(switchCandidates.contains { $0.name == "音频源" })", "false")
        check("无搜索规则不作为候选", "\(switchCandidates.contains { $0.name == "无搜索" })", "false")

        // 当前书源已删除（列表里没有那个 URL）时，仍有其他候选可选。
        let candidatesWhenMissing = RemoteSourceSwitchService.candidateSources(
            all: [validTarget, disabledTarget], excludingSourceURL: "https://deleted.example")
        check("原书源删除后仍可换源", "\(candidatesWhenMissing.count)", "1")

        // 换源前两道守卫：不联网就能判定
        let originLink = RemoteBookLink(sourceID: currentSource.id,
                                        sourceURL: currentSource.sourceURL,
                                        sourceName: currentSource.name,
                                        bookURL: "https://cur.example/book/1",
                                        bookName: "测试书", author: "作者")
        let origin = SourceSwitchOrigin(link: originLink, chapterKey: "https://cur.example/c/0#第1章 起",
                                        chapterIndex: 0, chapterCount: 10, characterOffset: 120)
        check("原章节标题从稳定 ID 提取", origin.chapterTitle, "第1章 起")

        var originRemoteBook = RemoteBook(sourceID: currentSource.id, name: "测试书", author: "作者",
                                          kind: "", intro: "", coverURL: "",
                                          bookURL: "https://cur.example/book/1", lastChapter: "")
        originRemoteBook.requestSpec = nil

        do {
            _ = try await RemoteSourceSwitchService.prepare(origin: origin, book: originRemoteBook,
                                                            targetSource: currentSource)
            check("同书源被拒绝", "没有报错", "应报错")
        } catch let error as RemoteSourceSwitchError {
            check("同书源被拒绝", "\(error)", "\(RemoteSourceSwitchError.sameSource)")
        } catch {
            check("同书源被拒绝", "\(error)", "\(RemoteSourceSwitchError.sameSource)")
        }

        let expectedNotSearchable = "\(RemoteSourceSwitchError.targetNotSearchable(noSearchTarget.name))"
        do {
            _ = try await RemoteSourceSwitchService.prepare(origin: origin, book: originRemoteBook,
                                                            targetSource: noSearchTarget)
            check("无搜索规则源被拒绝", "没有报错", "应报错")
        } catch let error as RemoteSourceSwitchError {
            check("无搜索规则源被拒绝", "\(error)", expectedNotSearchable)
        } catch {
            check("无搜索规则源被拒绝", "\(error)", expectedNotSearchable)
        }

        // 提交：字段替换、快照回滚
        func chapters(_ names: [String]) -> [RemoteChapter] {
            names.enumerated().map { RemoteChapter(name: $0.element,
                                                   url: "https://next.example/c/\($0.offset)") }
        }
        func plan(match: ChapterMatchResult,
                  offset: Int,
                  chapterList: [RemoteChapter]? = nil) -> RemoteSourceSwitchPlan {
            let list = chapterList ?? chapters(["第1章 起", "第2章 承", "第3章 转"])
            let target = RemoteBook(sourceID: validTarget.id, name: "测试书", author: "作者",
                                    kind: "", intro: "", coverURL: "",
                                    bookURL: "https://next.example/book/1", lastChapter: "")
            let link = RemoteBookLink(book: target, source: validTarget)
            return RemoteSourceSwitchPlan(targetSourceID: validTarget.id,
                                          targetSourceURL: validTarget.sourceURL,
                                          targetSourceName: validTarget.name,
                                          targetBook: target,
                                          targetChapters: list,
                                          match: match,
                                          preservedOffset: offset,
                                          newLink: link)
        }

        let exactMatch = ChapterMatcher.match(originTitle: "第2章 承", originIndex: 1, originTotal: 10,
                                              targetTitles: ["第1章 起", "第2章 承", "第3章 转"])
        let exactPlan = plan(match: exactMatch, offset: 88)
        let fake = FakeSwitchBook(linkData: originLink.encoded(),
                                  chapterKey: "https://cur.example/c/0#第1章 起",
                                  chapterCount: 10, lastReadChapter: 0, offset: 120,
                                  page: 3, progress: 0.05)
        let snapshot = RemoteSwitchCommit.apply(exactPlan, to: fake)
        check("提交换章节索引", "\(fake.lastReadChapter)", "1")
        check("提交换章节键", fake.remoteChapterKey, exactPlan.targetChapters[1].id)
        check("提交换目录章数", "\(fake.remoteChapterCount)", "3")
        check("精确匹配保留章内位置", "\(fake.lastReadCharOffset)", "88")
        check("提交重置页码", "\(fake.lastReadPage)", "0")
        check("提交估算进度", "\(fake.totalProgress)", "\(1.0 / 3.0)")
        let decodedLink = RemoteBookLink.decode(fake.remoteLinkData)
        check("提交写入新来源", decodedLink?.sourceURL ?? "", "https://next.example")
        check("提交保留书籍地址", decodedLink?.bookURL ?? "", "https://next.example/book/1")

        RemoteSwitchCommit.restore(snapshot, to: fake)
        check("回滚来源", RemoteBookLink.decode(fake.remoteLinkData)?.sourceURL ?? "", "https://cur.example")
        check("回滚章节键", fake.remoteChapterKey, "https://cur.example/c/0#第1章 起")
        check("回滚索引", "\(fake.lastReadChapter)", "0")
        check("回滚位置", "\(fake.lastReadCharOffset)", "120")
        check("回滚章数", "\(fake.remoteChapterCount)", "10")

        // 模糊匹配不保留章内位置
        let fuzzyMatch = ChapterMatchResult(kind: .fuzzy, targetIndex: 2, targetTitle: "第3章 转",
                                            confidence: 0.9, reason: "相似", candidates: [])
        let fuzzyPlan = plan(match: fuzzyMatch, offset: 0)
        let fake2 = FakeSwitchBook(chapterKey: "old", chapterCount: 10, lastReadChapter: 0,
                                   offset: 500, page: 4, progress: 0.1)
        _ = RemoteSwitchCommit.apply(fuzzyPlan, to: fake2)
        check("模糊匹配从章首开始", "\(fake2.lastReadCharOffset)", "0")

        // 未匹配不写任何字段
        let unmatchedPlan = plan(match: .unmatched("找不到"), offset: 0)
        let fake3 = FakeSwitchBook(chapterKey: "old-key", chapterCount: 10, lastReadChapter: 2,
                                   offset: 10, page: 1, progress: 0.2)
        _ = RemoteSwitchCommit.apply(unmatchedPlan, to: fake3)
        check("未匹配不修改来源", "\(fake3.remoteLinkData == nil)", "true")
        check("未匹配不修改索引", "\(fake3.lastReadChapter)", "2")
        check("未匹配不修改章节键", fake3.remoteChapterKey, "old-key")

        // 计划进度估算
        let firstMatch = ChapterMatcher.manual(index: 0, targetTitles: ["一", "二"], reason: "x")
        let firstPlan = plan(match: firstMatch, offset: 0)
        check("首章进度为零", "\(firstPlan.estimatedProgress)", "0.0")

        print("M16 缓存隔离")

        let chap = RemoteChapter(name: "第1章", url: "https://cdn.example/read/1")
        let oldLink = RemoteBookLink(sourceID: currentSource.id, sourceURL: currentSource.sourceURL,
                                     sourceName: currentSource.name,
                                     bookURL: "https://cur.example/book/1", bookName: "测试书")
        let newLink = RemoteBookLink(sourceID: validTarget.id, sourceURL: validTarget.sourceURL,
                                     sourceName: validTarget.name,
                                     bookURL: "https://cur.example/book/1", bookName: "测试书")
        check("换源后缓存键不同",
              RemoteChapterCache.cacheKey(chapter: chap, link: oldLink)
                == RemoteChapterCache.cacheKey(chapter: chap, link: newLink) ? "same" : "diff", "diff")
        check("换源后缓存目录不同",
              RemoteChapterCache.bookFolder(link: oldLink) == RemoteChapterCache.bookFolder(link: newLink) ? "same" : "diff",
              "diff")
        var postChap = RemoteChapter(name: "第1章", url: "https://cdn.example/read/1")
        postChap.requestSpec = LegadoRequestSpec(url: postChap.url, method: "POST", body: #"{"seq":[1]}"#)
        check("同址不同 POST body 不共用缓存",
              RemoteChapterCache.cacheKey(chapter: chap, link: oldLink)
                == RemoteChapterCache.cacheKey(chapter: postChap, link: oldLink) ? "same" : "diff", "diff")
        check("缓存键包含来源地址",
              RemoteChapterCache.cacheKey(chapter: chap, link: oldLink).hasPrefix("https://cur.example|") ? "yes" : "no",
              "yes")

        // MARK: - M17：远程目录刷新与章节同步
    }
}
