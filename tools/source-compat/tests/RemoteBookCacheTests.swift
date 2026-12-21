import Foundation
import SwiftData
import CryptoKit
import JavaScriptCore
import CoreFoundation

extension UnitTests {
    @MainActor
    static func runRemoteBookCacheTests() async {
        print("远程书籍适配（M14）")
        let linkA = RemoteBookLink(sourceID: UUID(),
                                   sourceURL: "https://a.example",
                                   sourceName: "源A",
                                   bookURL: "https://a.example/book/1",
                                   bookName: "同名书",
                                   author: "作者甲")
        let decoded = RemoteBookLink.decode(linkA.encoded())
        check("链接可编码解码", decoded?.bookURL ?? "", "https://a.example/book/1")
        check("书架去重键含书源", linkA.shelfKey, "https://a.example#https://a.example/book/1")

        let getChapter = RemoteChapter(name: "第1章 起", url: "https://a.example/read/1")
        var postChapter = RemoteChapter(name: "第2章 承", url: "https://a.example/api/read")
        postChapter.requestSpec = LegadoRequestSpec(url: "https://a.example/api/read",
                                                    method: "POST",
                                                    body: #"{"seq":[2]}"#,
                                                    headers: ["Q-GUID": "x"])
        let mapped = RemoteChapterMapper.chapters(from: [getChapter, postChapter])
        check("章节索引连续", mapped.map { "\($0.index)" }.joined(separator: ","), "0,1")
        check("章节标题映射", mapped.map(\.title).joined(separator: "|"), "第1章 起|第2章 承")
        check("章节 URL 保留", mapped[1].href ?? "", "https://a.example/api/read")
        check("章节 ID 不塌成同一条",
              getChapter.id == postChapter.id ? "相同" : "不同", "不同")
        check("章节 ID 含请求体",
              postChapter.id.contains("seq") ? "是" : "否", "是")

        check("按章节 ID 恢复位置",
              "\(ChapterLocator.index(preferredKey: postChapter.id, storedIndex: 0, chapterKeys: [getChapter.id, postChapter.id]))",
              "1")
        check("ID 不存在时退回索引",
              "\(ChapterLocator.index(preferredKey: "已删除的章节", storedIndex: 1, chapterKeys: [getChapter.id, postChapter.id]))",
              "1")
        check("索引越界收敛",
              "\(ChapterLocator.index(preferredKey: nil, storedIndex: 9, chapterKeys: [getChapter.id]))",
              "0")
        check("空目录返回 0",
              "\(ChapterLocator.index(preferredKey: "x", storedIndex: 3, chapterKeys: []))",
              "0")
        check("正文归一化",
              RemoteChapterMapper.normalize("第一段\r\n\r\n第二段\u{3000}结束"),
              "第一段\n第二段  结束")

        // 缓存键必须区分书源与书籍，否则不同书的同名字段会互相覆盖。
        let linkB = RemoteBookLink(sourceID: UUID(), sourceURL: "https://b.example",
                                   sourceName: "源B", bookURL: "https://b.example/book/1",
                                   bookName: "同名书")
        check("不同书源键不同",
              RemoteChapterCache.cacheKey(chapter: getChapter, link: linkA)
                == RemoteChapterCache.cacheKey(chapter: getChapter, link: linkB) ? "相同" : "不同",
              "不同")
        let linkA2 = RemoteBookLink(sourceID: linkA.sourceID, sourceURL: linkA.sourceURL,
                                    sourceName: linkA.sourceName,
                                    bookURL: "https://a.example/book/2", bookName: "另一本")
        check("不同书籍键不同",
              RemoteChapterCache.cacheKey(chapter: getChapter, link: linkA)
                == RemoteChapterCache.cacheKey(chapter: getChapter, link: linkA2) ? "相同" : "不同",
              "不同")

        let toc = RemoteBookDetail(name: "同名书", author: "作者甲", kind: "", intro: "",
                                   coverURL: "", lastChapter: "",
                                   chapters: [getChapter, postChapter])
        let remoteDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("remote-cache-\(UUID().uuidString)", isDirectory: true)
        let provider = FakeProvider(toc: toc, texts: [getChapter.id: "第一段\n第二段",
                                                      postChapter.id: "第二章正文"])
        let cache = RemoteChapterCache(provider: provider, directory: remoteDir)

        do {
                let text = try await cache.text(for: postChapter, link: linkA)
                check("缓存读到正文", text, "第二章正文")
                let received = provider.calls.last
                check("逐章 POST 请求被完整保留", received?.requestSpec?.method ?? "", "POST")
                check("逐章请求 body 保留",
                      received?.requestSpec?.body?.contains("seq") == true ? "是" : "否", "是")
                check("逐章请求 headers 保留",
                      received?.requestSpec?.headers["Q-GUID"] ?? "", "x")

                let again = try await cache.text(for: postChapter, link: linkA)
                check("二次读取命中缓存", again, "第二章正文")
                check("同一章只请求一次", "\(provider.calls.count)", "1")

                // 并发请求同一章：应合并成一次。
                let chapter2 = RemoteChapter(name: "第3章", url: "https://a.example/read/3")
                provider.texts[chapter2.id] = "第三章正文"
                provider.delayNanoseconds = 120_000_000
                async let r1 = cache.text(for: chapter2, link: linkA)
                async let r2 = cache.text(for: chapter2, link: linkA)
                async let r3 = cache.text(for: chapter2, link: linkA)
                let values = try await [r1, r2, r3]
                check("并发请求合并", "\(values.count)", "3")
                check("并发只发一次请求", "\(provider.calls.filter { $0.id == chapter2.id }.count)", "1")

                // 失败不落盘：第一次抛错，第二次重试成功。
                let flaky = RemoteChapter(name: "第4章", url: "https://a.example/read/4")
                provider.texts[flaky.id] = "重试后的正文"
                provider.failOnce.insert(flaky.id)
                var firstFailed = false
                do { _ = try await cache.text(for: flaky, link: linkA) } catch { firstFailed = true }
                check("首次失败会抛出", firstFailed ? "是" : "否", "是")
                let retried = try? await cache.text(for: flaky, link: linkA)
                check("失败后重试成功", retried ?? "", "重试后的正文")

                // 空正文不缓存：再读仍会请求。
                let blank = RemoteChapter(name: "第5章", url: "https://a.example/read/5")
                _ = try? await cache.text(for: blank, link: linkA)
                _ = try? await cache.text(for: blank, link: linkA)
                check("空正文不落盘", "\(provider.calls.filter { $0.id == blank.id }.count)", "2")

                // 磁盘缓存：新实例（模拟重启）不再请求站点。
                _ = try? await cache.text(for: getChapter, link: linkA)
                let cache2 = RemoteChapterCache(provider: provider, directory: remoteDir)
                let before = provider.calls.count
                let fromDisk = try? await cache2.text(for: getChapter, link: linkA)
                check("重启后命中磁盘缓存", fromDisk ?? "", "第一段\n第二段")
                check("磁盘命中不发请求", "\(provider.calls.count - before)", "0")

                let cache3 = RemoteChapterCache(provider: provider, directory: remoteDir)
                await cache.removeCache(link: linkA)
                let afterClear = provider.calls.count
                _ = try? await cache3.text(for: getChapter, link: linkA)
                check("删书清缓存后会重新请求",
                      "\(provider.calls.count - afterClear)", "1")
        } catch {
            check("缓存流程异常", "\(error)", "")
        }

        print("M14 正文刷新")
        do {
            let refreshedChapter = RemoteChapter(name: "第8章", url: "https://a.example/read/8")
            provider.texts[refreshedChapter.id] = "刷新前旧正文"
            let beforeRefresh = try await cache.text(for: refreshedChapter, link: linkA)
            check("刷新前已有正文缓存", beforeRefresh, "刷新前旧正文")

            provider.texts[refreshedChapter.id] = "刷新后新正文"
            let callsBefore = provider.calls.filter { $0.id == refreshedChapter.id }.count
            let refreshed = try await cache.refreshText(for: refreshedChapter, link: linkA)
            check("刷新绕过内存与磁盘缓存", refreshed, "刷新后新正文")
            check("刷新真正重新请求书源",
                  "\(provider.calls.filter { $0.id == refreshedChapter.id }.count - callsBefore)",
                  "1")
            check("刷新成功覆盖内存缓存",
                  await cache.cachedText(for: refreshedChapter, link: linkA) ?? "",
                  "刷新后新正文")
            let diskReader = RemoteChapterCache(provider: provider, directory: remoteDir)
            let refreshedFromDisk = try await diskReader.text(for: refreshedChapter, link: linkA)
            check("刷新成功覆盖磁盘缓存", refreshedFromDisk, "刷新后新正文")

            _ = try await cache.text(for: postChapter, link: linkA)
            let otherChapterCalls = provider.calls.filter { $0.id == postChapter.id }.count
            _ = try await cache.text(for: postChapter, link: linkA)
            check("刷新不影响其他章节缓存",
                  "\(provider.calls.filter { $0.id == postChapter.id }.count - otherChapterCalls)",
                  "0")

            let sameURLOtherBook = RemoteChapter(name: refreshedChapter.name,
                                                 url: refreshedChapter.url)
            provider.texts[sameURLOtherBook.id] = "另一本书的正文"
            _ = try await cache.refreshText(for: sameURLOtherBook, link: linkA2)
            check("相同章节地址在不同书籍中缓存隔离",
                  RemoteChapterCache.cacheKey(chapter: refreshedChapter, link: linkA)
                    == RemoteChapterCache.cacheKey(chapter: sameURLOtherBook, link: linkA2)
                    ? "相同" : "不同",
                  "不同")
            let originalStill = try await cache.text(for: refreshedChapter, link: linkA)
            check("刷新其他书不覆盖当前书缓存", originalStill, "刷新后新正文")

            let uncachedChapter = RemoteChapter(name: "第9章", url: "https://a.example/read/9")
            provider.texts[uncachedChapter.id] = "无缓存也能刷新"
            let uncached = try await cache.refreshText(for: uncachedChapter, link: linkA)
            check("当前章节无缓存时刷新成功", uncached, "无缓存也能刷新")

            let failureChapter = RemoteChapter(name: "第10章", url: "https://a.example/read/10")
            provider.texts[failureChapter.id] = "失败时保留的旧正文"
            _ = try await cache.text(for: failureChapter, link: linkA)
            provider.failOnce.insert(failureChapter.id)
            var refreshFailed = false
            do {
                _ = try await cache.refreshText(for: failureChapter, link: linkA)
            } catch {
                refreshFailed = true
            }
            check("刷新失败抛出错误", refreshFailed ? "是" : "否", "是")
            let fallbackText = try await cache.text(for: failureChapter, link: linkA)
            check("刷新失败保留旧章节缓存", fallbackText, "失败时保留的旧正文")

            let concurrentChapter = RemoteChapter(name: "第11章", url: "https://a.example/read/11")
            provider.texts[concurrentChapter.id] = "连续刷新只请求一次"
            provider.delayNanoseconds = 120_000_000
            async let refreshOne = cache.refreshText(for: concurrentChapter, link: linkA)
            async let refreshTwo = cache.refreshText(for: concurrentChapter, link: linkA)
            let concurrentValues = try await [refreshOne, refreshTwo]
            provider.delayNanoseconds = 0
            check("连续点击刷新合并请求",
                  "\(provider.calls.filter { $0.id == concurrentChapter.id }.count)",
                  "1")
            check("连续刷新结果一致", concurrentValues[0], concurrentValues[1])

            let postCallsBefore = provider.calls.filter { $0.id == postChapter.id }.count
            _ = try await cache.refreshText(for: postChapter, link: linkA)
            let refreshCall = provider.calls.last
            check("刷新保留章节请求参数", refreshCall?.requestSpec?.method ?? "", "POST")
            check("刷新保留章节请求体",
                  refreshCall?.requestSpec?.body?.contains("seq") == true ? "是" : "否",
                  "是")
            check("刷新重新发出请求",
                  "\(provider.calls.filter { $0.id == postChapter.id }.count - postCallsBefore)",
                  "1")

            var webChapter = RemoteChapter(name: "第12章 WebContext",
                                           url: "https://a.example/web/read/12")
            webChapter.requestSpec = LegadoRequestSpec(
                url: webChapter.url,
                webView: true,
                webJs: "document.querySelector('#content').innerHTML")
            provider.texts[webChapter.id] = "WebContext 旧正文"
            _ = try await cache.text(for: webChapter, link: linkA)
            provider.texts[webChapter.id] = "WebContext 刷新后的正文"
            let webCallsBefore = provider.calls.filter { $0.id == webChapter.id }.count
            let webRefreshed = try await cache.refreshText(for: webChapter, link: linkA)
            let webRefreshCall = provider.calls.last
            check("WebContext 章节刷新重新请求",
                  "\(provider.calls.filter { $0.id == webChapter.id }.count - webCallsBefore)",
                  "1")
            check("WebContext 章节刷新保留 webView 标记",
                  webRefreshCall?.requestSpec?.webView == true ? "是" : "否",
                  "是")
            check("WebContext 章节刷新保留 webJs 脚本",
                  webRefreshCall?.requestSpec?.webJs ?? "",
                  "document.querySelector('#content').innerHTML")
            check("WebContext 章节刷新得到新正文", webRefreshed, "WebContext 刷新后的正文")

            let reenterCache = RemoteChapterCache(provider: provider, directory: remoteDir)
            let afterReenter = try await reenterCache.text(for: refreshedChapter, link: linkA)
            check("刷新后退出重进仍读新正文", afterReenter, "刷新后新正文")
        } catch {
            check("正文刷新流程异常", "\(error)", "")
        }

        print("正文刷新位置恢复")
        let pageAnchor = ReaderChapterRefreshPosition.anchor(
            pageRange: NSRange(location: 120, length: 10),
            pendingAnchor: nil,
            storedOffset: 300,
            storedChapterMatches: true)
        check("刷新锚点优先当前页起点",
              "\(pageAnchor)",
              "120")
        let pendingRefreshAnchor = ReaderChapterRefreshPosition.anchor(
            pageRange: NSRange(location: 120, length: 10),
            pendingAnchor: 80,
            storedOffset: 300,
            storedChapterMatches: true)
        check("刷新锚点保留待消费位置",
              "\(pendingRefreshAnchor)",
              "80")
        let storedRefreshAnchor = ReaderChapterRefreshPosition.anchor(
            pageRange: nil,
            pendingAnchor: nil,
            storedOffset: 300,
            storedChapterMatches: true)
        check("刷新无页锚点时回退存储偏移",
              "\(storedRefreshAnchor)",
              "300")
        let foreignRefreshAnchor = ReaderChapterRefreshPosition.anchor(
            pageRange: nil,
            pendingAnchor: nil,
            storedOffset: 300,
            storedChapterMatches: false)
        check("刷新不把其他章节偏移带进来",
              "\(foreignRefreshAnchor)",
              "0")
        let refreshedRanges = [NSRange(location: 0, length: 100),
                               NSRange(location: 100, length: 100),
                               NSRange(location: 200, length: 50)]
        check("刷新后定位原字符位置",
              "\(ReaderChapterRefreshPosition.pageIndex(for: 150, in: refreshedRanges))", "1")
        check("刷新后正文变短落末页",
              "\(ReaderChapterRefreshPosition.pageIndex(for: 999, in: refreshedRanges))", "2")
        check("刷新后无分页安全返回首页",
              "\(ReaderChapterRefreshPosition.pageIndex(for: 150, in: []))", "0")

        var localCache: [String: ChapterContent] = [
            "1-0": ChapterContent(chapterIndex: 1, title: "", attributed: NSAttributedString(string: "旧"),
                                  plainText: "旧", anchors: [:]),
            "1-1": ChapterContent(chapterIndex: 1, title: "", attributed: NSAttributedString(string: "旧"),
                                  plainText: "旧", anchors: [:]),
            "2-0": ChapterContent(chapterIndex: 2, title: "", attributed: NSAttributedString(string: "保留"),
                                  plainText: "保留", anchors: [:])
        ]
        ChapterContentCacheRefresh.invalidate(chapterIndex: 1, in: &localCache)
        check("TXT 刷新只清当前章节两种标题缓存", "\(localCache.count)", "1")
        check("TXT 刷新保留其他章节缓存", localCache["2-0"]?.plainText ?? "", "保留")

        try? FileManager.default.removeItem(at: remoteDir)

        print("M17 旧错误正文缓存失效")
        do {
            let badCacheDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("remote-bad-cache-\(UUID().uuidString)", isDirectory: true)
            let badChapter = RemoteChapter(name: "第6章", url: "https://a.example/read/6")
            let badProvider = FakeProvider(
                toc: RemoteBookDetail(name: "缓存修复书", author: "", kind: "", intro: "",
                                      coverURL: "", lastChapter: "",
                                      chapters: [badChapter]),
                texts: [badChapter.id: "这一章已经恢复正常，正文内容来自重新请求。"])
            let badCache = RemoteChapterCache(provider: badProvider, directory: badCacheDir)
            let badFile = RemoteChapterCache.fileURL(
                key: RemoteChapterCache.cacheKey(chapter: badChapter, link: linkA),
                link: linkA, root: badCacheDir)
            try FileManager.default.createDirectory(at: badFile.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
            try "七猫服务器未返回本章正文：参数错误".write(to: badFile, atomically: true, encoding: .utf8)

            let recovered = try await badCache.text(for: badChapter, link: linkA)
            check("旧错误缓存失效后重新取正文",
                  recovered, "这一章已经恢复正常，正文内容来自重新请求。")
            check("旧错误缓存触发一次重取",
                  "\(badProvider.calls.filter { $0.id == badChapter.id }.count)", "1")

            let freshBad = RemoteChapter(name: "第7章", url: "https://a.example/read/7")
            badProvider.texts[freshBad.id] = "七猫服务器未返回本章正文：参数错误"
            var rejected = false
            do {
                _ = try await badCache.text(for: freshBad, link: linkA)
            } catch {
                rejected = true
            }
            check("接口错误新响应不落缓存", rejected ? "true" : "false", "true")
            let freshFile = RemoteChapterCache.fileURL(
                key: RemoteChapterCache.cacheKey(chapter: freshBad, link: linkA),
                link: linkA, root: badCacheDir)
            check("接口错误新响应无缓存文件",
                  FileManager.default.fileExists(atPath: freshFile.path) ? "true" : "false",
                  "false")
            try? FileManager.default.removeItem(at: badCacheDir)
        } catch {
            check("旧错误缓存流程异常", "\(error)", "")
        }

    }
}
