import Foundation
import SwiftData
import CryptoKit
import JavaScriptCore
import CoreFoundation

extension UnitTests {
    @MainActor
    static func runCoverReplacementTests() async {
        print("\n—— M24 书籍详情更换封面 ——")

        func coverSource(_ name: String,
                         _ url: String,
                         type: Int = 0,
                         enabled: Bool = true,
                         searchable: Bool = true) -> BookSource {
            let searchURL = searchable ? "\(url)/search?q={{key}}" : ""
            let object: [String: Any] = [
                "bookSourceName": name,
                "bookSourceUrl": url,
                "bookSourceType": type,
                "searchUrl": searchURL
            ]
            let raw = (try? JSONSerialization.data(withJSONObject: object)) ?? Data()
            return BookSource(id: UUID(), name: name, group: "", sourceURL: url,
                              type: type, enabled: enabled, enabledExplore: false,
                              exploreURL: "", searchURL: searchURL, header: "",
                              comment: "", weight: 0, lastUpdateTime: 0,
                              importedAt: Date(), collectionName: nil, rawJSON: raw)
        }

        func coverHit(_ title: String,
                      author: String = "作者",
                      source: BookSource,
                      path: String,
                      cover: String) -> RemoteSearchHit {
            let book = RemoteBook(sourceID: source.id, name: title, author: author,
                                  kind: "", intro: "", coverURL: cover,
                                  bookURL: path, lastChapter: "")
            return RemoteSearchHit(book: book, sourceID: source.id,
                                   sourceURL: source.sourceURL, sourceName: source.name)
        }

        func coverCandidate(_ title: String,
                            source: BookSource,
                            path: String,
                            cover: String) -> BookCoverCandidate {
            let hit = coverHit(title, source: source, path: path, cover: cover)
            return BookCoverCandidate(hit: hit, coverURL: cover)
        }

        let coverSourceA = coverSource("封面源A", "https://cover-a.example")
        let coverSourceB = coverSource("封面源B", "https://cover-b.example")

        // 小说源候选：复用业务类型（含手动覆盖），排除停用、漫画、无搜索规则。
        let coverKindDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("m24-kind-\(UUID().uuidString)", isDirectory: true)
        await MainActor.run {
            let kindStore = BookSourceContentKindStore(directory: coverKindDir)
            let disabled = coverSource("停用源", "https://cover-off.example", enabled: false)
            let comic = coverSource("漫画源", "https://cover-comic.example", type: 2)
            let noSearch = coverSource("无搜索", "https://cover-none.example", searchable: false)
            let manualComic = coverSource("手动漫画", "https://cover-manual-comic.example")
            kindStore.setOverride(.comic, for: manualComic)
            let manualNovel = coverSource("手动小说", "https://cover-manual-novel.example", type: 2)
            kindStore.setOverride(.novel, for: manualNovel)

            let selected = BookCoverSearchPolicy.novelSources(
                [coverSourceA, coverSourceB, disabled, comic, noSearch, manualComic, manualNovel],
                kindStore: kindStore)
            let names = Set(selected.map(\.name))
            check("M24 封面搜索只含启用小说源",
                  "\(selected.count)-\(names.contains("封面源A"))-\(names.contains("封面源B"))",
                  "3-true-true")
            check("M24 封面搜索排除禁用/漫画/无搜索源",
                  "\(names.contains("停用源"))-\(names.contains("漫画源"))-\(names.contains("无搜索"))",
                  "false-false-false")
            check("M24 封面搜索遵循手动类型覆盖",
                  "\(names.contains("手动漫画"))-\(names.contains("手动小说"))",
                  "false-true")
        }
        try? FileManager.default.removeItem(at: coverKindDir)

        // 图片地址归一化与封面结果过滤、去重。
        check("M24 封面根相对地址解析",
              BookCoverSearchPolicy.resolvedCoverURL(raw: "/covers/1.jpg",
                                                     bookURL: "https://m.example/book/1",
                                                     sourceURL: "https://m.example") ?? "",
              "https://m.example/covers/1.jpg")
        check("M24 封面目录相对地址解析",
              BookCoverSearchPolicy.resolvedCoverURL(raw: "../cover.jpg",
                                                     bookURL: "https://m.example/books/1/",
                                                     sourceURL: "https://m.example") ?? "",
              "https://m.example/books/cover.jpg")
        check("M24 封面协议相对地址解析",
              BookCoverSearchPolicy.resolvedCoverURL(raw: "//cdn.example.com/c.jpg",
                                                     bookURL: "https://m.example/book/1",
                                                     sourceURL: "https://m.example") ?? "",
              "https://cdn.example.com/c.jpg")
        check("M24 封面非法协议过滤",
              BookCoverSearchPolicy.resolvedCoverURL(raw: "javascript:alert(1)",
                                                     bookURL: "https://m.example/book/1",
                                                     sourceURL: "https://m.example") ?? "",
              "")

        let coverResultA = RemoteSearchSourceResult(
            sourceID: coverSourceA.id,
            sourceURL: coverSourceA.sourceURL,
            sourceName: coverSourceA.name,
            hits: [
                coverHit("甲",
                         source: coverSourceA,
                         path: "https://a.example/book/1",
                         cover: "https://img.example/1.jpg").book,
                coverHit("甲",
                         source: coverSourceA,
                         path: "https://a.example/book/1",
                         cover: "https://img.example/1.jpg").book,
                coverHit("甲全集",
                         source: coverSourceA,
                         path: "https://a.example/book/1b",
                         cover: "https://img.example/3.jpg").book,
                coverHit("同封面另一本",
                         source: coverSourceA,
                         path: "https://a.example/book/2",
                         cover: "https://img.example/1.jpg").book,
                coverHit("无封面",
                         source: coverSourceA,
                         path: "https://a.example/book/3",
                         cover: "").book,
                coverHit("别的书",
                         author: "甲",
                         source: coverSourceA,
                         path: "https://a.example/book/3b",
                         cover: "https://img.example/6.jpg").book,
                coverHit("丙",
                         source: coverSourceA,
                         path: "https://a.example/book/4",
                         cover: "/covers/4.jpg").book,
                coverHit("Re：Zero",
                         source: coverSourceA,
                         path: "https://a.example/book/5",
                         cover: "https://img.example/7.jpg").book
            ],
            failure: nil, errorText: nil, duration: 0.1)
        let coverResultB = RemoteSearchSourceResult(
            sourceID: coverSourceB.id,
            sourceURL: coverSourceB.sourceURL,
            sourceName: coverSourceB.name,
            hits: [
                coverHit("跨源同封面",
                         source: coverSourceB,
                         path: "https://b.example/book/1",
                         cover: "https://img.example/1.jpg").book,
                coverHit("丁",
                         source: coverSourceB,
                         path: "https://b.example/book/2",
                         cover: "https://img.example/2.jpg").book
            ],
            failure: nil, errorText: nil, duration: 0.2)
        let coverCandidates = BookCoverSearchPolicy.candidates(
            from: [coverResultA, coverResultB],
            keyword: "甲")
        check("M24 封面搜索只保留书名精确匹配",
              coverCandidates.map(\.hit.book.name).joined(separator: "|"),
              "甲")
        check("M24 封面精确搜索过滤无封面",
              "\(coverCandidates.contains { $0.hit.book.name == "无封面" })",
              "false")
        check("M24 封面精确搜索排除仅作者匹配",
              "\(coverCandidates.contains { $0.hit.book.name == "别的书" })",
              "false")
        check("M24 封面重复地址只保留一条",
              "\(coverCandidates.filter { $0.coverURL == "https://img.example/1.jpg" }.count)",
              "1")

        let exactLongTitle = BookCoverSearchPolicy.candidates(
            from: [coverResultA, coverResultB],
            keyword: "甲全集")
        check("M24 封面精确搜索保留完整同名书",
              exactLongTitle.map(\.hit.book.name).joined(separator: "|"),
              "甲全集")

        let exactRelative = BookCoverSearchPolicy.candidates(
            from: [coverResultA, coverResultB],
            keyword: "丙")
        check("M24 封面精确搜索结果解析相对地址",
              exactRelative.map(\.coverURL).joined(separator: "|"),
              "https://a.example/covers/4.jpg")

        let exactNormalized = BookCoverSearchPolicy.candidates(
            from: [coverResultA, coverResultB],
            keyword: " re: zero ")
        check("M24 封面精确搜索规范化全角与空白",
              exactNormalized.map(\.hit.book.name).joined(separator: "|"),
              "Re：Zero")

        let emptyKeywordCovers = BookCoverSearchPolicy.candidates(
            from: [coverResultA, coverResultB],
            keyword: "   ")
        check("M24 封面精确搜索空关键词无结果",
              "\(emptyKeywordCovers.count)",
              "0")

        // 复用现有多源搜索引擎：部分源失败时其余结果仍可展示。
        let coverSearchSummary = await MultiSourceSearchEngine.run(
            keyword: "封面测试",
            sources: [coverSourceA, coverSourceB],
            maxConcurrent: 2,
            searcher: { source, _ in
                if source.id == coverSourceA.id { throw URLError(.timedOut) }
                return [RemoteBook(sourceID: source.id, name: "可下载封面", author: "作者",
                                   kind: "", intro: "",
                                   coverURL: "https://img.example/ok.jpg",
                                   bookURL: "https://cover-b.example/book/9",
                                   lastChapter: "")]
            })
        let partialCovers = BookCoverSearchPolicy.candidates(
            from: coverSearchSummary.results,
            keyword: "可下载封面")
        check("M24 单书源失败不影响其他封面",
              "\(partialCovers.count)-\(coverSearchSummary.failed)",
              "1-1")
        check("M24 封面搜索保留失败原因",
              coverSearchSummary.results.first { $0.sourceURL == coverSourceA.sourceURL }?
                  .failure?.label ?? "",
              "请求超时")

        // 真实搜索解析链路：相对封面地址按响应页面地址归一化。
        let m24HTML = """
        <div class="item"><a href="/book/1"><img src="/covers/1.jpg"></a><span class="name">封面书</span></div>
        """
        let m24DataURL = "data:text/html;base64," + Data(m24HTML.utf8).base64EncodedString()
        let m24Dict: [String: Any] = [
            "bookSourceName": "封面解析源",
            "bookSourceUrl": "https://m24-cover.example",
            "bookSourceType": 0,
            "searchUrl": m24DataURL,
            "ruleSearch": [
                "bookList": "class.item",
                "name": "class.name@text",
                "bookUrl": "tag.a@href",
                "coverUrl": "tag.img@src"
            ]
        ]
        let m24Source = BookSource(
            id: UUID(), name: "封面解析源", group: "",
            sourceURL: "https://m24-cover.example", type: 0,
            enabled: true, enabledExplore: false, exploreURL: "",
            searchURL: m24DataURL, header: "", comment: "", weight: 0,
            lastUpdateTime: 0, importedAt: Date(), collectionName: nil,
            rawJSON: (try? JSONSerialization.data(withJSONObject: m24Dict)) ?? Data())
        let m24Hits = (try? await BookSourceService.shared.search(
            keyword: "封面", source: m24Source)) ?? []
        check("M24 搜索结果相对封面地址归一化",
              m24Hits.first?.coverURL ?? "",
              "https://m24-cover.example/covers/1.jpg")

        // 文件存储：稳定命名、去重、独立目录与删书清理。
        let coverRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("m24-cover-files-\(UUID().uuidString)", isDirectory: true)
        let originalRoot = coverRoot.appendingPathComponent("Covers", isDirectory: true)
        let customRoot = coverRoot.appendingPathComponent("CustomCovers", isDirectory: true)
        let fileBookID = UUID()
        let otherBookID = UUID()
        let dataOne = Data("cover-one".utf8)
        let dataTwo = Data("cover-two".utf8)
        let customOne = BookCoverStorage.saveCustomData(dataOne, bookID: fileBookID, root: customRoot) ?? ""
        let customOneAgain = BookCoverStorage.saveCustomData(dataOne, bookID: fileBookID, root: customRoot) ?? ""
        let customTwo = BookCoverStorage.saveCustomData(dataTwo, bookID: fileBookID, root: customRoot) ?? ""
        let otherCustom = BookCoverStorage.saveCustomData(dataOne, bookID: otherBookID, root: customRoot) ?? ""
        let originalFile = BookCoverStorage.saveOriginalData(dataOne, bookID: fileBookID, root: originalRoot) ?? ""
        check("M24 相同封面内容稳定同名", customOne == customOneAgain ? "same" : "different", "same")
        check("M24 不同封面内容文件名不同", customOne != customTwo ? "different" : "same", "different")
        check("M24 不同书籍封面文件名不同", customOne != otherCustom ? "different" : "same", "different")
        check("M24 自定义封面独立目录保存",
              FileManager.default.fileExists(atPath: customRoot.appendingPathComponent(customOne).path)
                ? "ok" : "missing", "ok")
        check("M24 原封面保持在原目录",
              FileManager.default.fileExists(atPath: originalRoot.appendingPathComponent(originalFile).path)
                ? "ok" : "missing", "ok")

        BookCoverStorage.deleteBookCovers(bookID: fileBookID,
                                          customCoverFileName: customTwo,
                                          coverFileName: originalFile,
                                          originalRoot: originalRoot,
                                          customRoot: customRoot)
        let remainingCustom = (try? FileManager.default.contentsOfDirectory(atPath: customRoot.path)) ?? []
        let remainingOriginal = (try? FileManager.default.contentsOfDirectory(atPath: originalRoot.path)) ?? []
        check("M24 删书清理本书全部自定义封面变体",
              remainingCustom.contains(customOne) || remainingCustom.contains(customTwo)
                ? "leftover" : "clean", "clean")
        check("M24 删书清理原封面", remainingOriginal.isEmpty ? "clean" : "leftover", "clean")
        check("M24 删书不误删其他书籍封面",
              remainingCustom == [otherCustom] ? "kept" : remainingCustom.joined(separator: ","),
              "kept")
        try? FileManager.default.removeItem(at: coverRoot)

        // SwiftData 持久化：TXT / EPUB / 在线书均独立保存自定义封面，原字段不变。
        let candidateTxt = coverCandidate("TXT 书", source: coverSourceA,
                                          path: "https://txt.example/book/1",
                                          cover: "https://img.example/txt.jpg")
        let candidateEpub = coverCandidate("EPUB 书", source: coverSourceA,
                                           path: "https://epub.example/book/1",
                                           cover: "https://img.example/epub.jpg")
        let candidateRemote = coverCandidate("在线书", source: coverSourceA,
                                             path: "https://remote.example/book/1",
                                             cover: "https://img.example/remote.jpg")

        await Task { @MainActor in
            do {
                let schema = Schema([Book.self, Bookmark.self, Highlight.self,
                                     ReadingProgress.self, ReplacementRule.self])
                let container = try ModelContainer(
                    for: schema,
                    configurations: ModelConfiguration(isStoredInMemoryOnly: true))
                let context = ModelContext(container)
                context.autosaveEnabled = false

                let txt = Book(title: "TXT 书", author: "TXT 作者",
                               fileName: "txt.txt", storedFileName: "txt.txt",
                               format: .txt, coverFileName: "txt-original.jpg")
                txt.lastReadChapter = 3
                txt.totalProgress = 0.42
                let epub = Book(title: "EPUB 书", author: "EPUB 作者",
                                fileName: "epub.epub", storedFileName: "epub.epub",
                                format: .epub, coverFileName: "epub-original.jpg")
                let remote = Book(title: "在线书", author: "在线作者",
                                  fileName: "", storedFileName: "",
                                  format: .remote, coverFileName: "remote-original.jpg",
                                  origin: .remote)
                remote.publisher = coverSourceA.name
                remote.remoteLinkData = RemoteBookLink(
                    sourceID: coverSourceA.id,
                    sourceURL: coverSourceA.sourceURL,
                    sourceName: coverSourceA.name,
                    bookURL: "https://remote.example/book/1",
                    bookName: "在线书",
                    author: "在线作者",
                    coverURL: "https://source.example/original.jpg").encoded()
                context.insert(txt)
                context.insert(epub)
                context.insert(remote)
                try context.save()

                let savedBytes = Data("cover-v1".utf8)
                let service = BookCoverApplicationService(
                    downloader: { _ in .data(savedBytes) },
                    saver: { data, bookID in
                        "custom-\(bookID.uuidString)-\(data.count).jpg"
                    },
                    remover: { _ in true })

                let txtOutcome = await service.apply(candidateTxt, to: txt, context: context)
                let epubOutcome = await service.apply(candidateEpub, to: epub, context: context)
                let remoteOutcome = await service.apply(candidateRemote, to: remote, context: context)
                check("M24 TXT 更换封面成功", "\(txtOutcome)", "success")
                check("M24 EPUB 更换封面成功", "\(epubOutcome)", "success")
                check("M24 在线小说更换封面成功", "\(remoteOutcome)", "success")

                let txtID = txt.id
                let epubID = epub.id
                let remoteID = remote.id
                let txtCustom = txt.customCoverFileName ?? ""
                let epubCustom = epub.customCoverFileName ?? ""
                let remoteCustom = remote.customCoverFileName ?? ""

                let reopened = ModelContext(container)
                func find(_ id: UUID, in context: ModelContext) -> Book? {
                    let descriptor = FetchDescriptor<Book>(predicate: #Predicate { $0.id == id })
                    return (try? context.fetch(descriptor))?.first
                }

                let freshTxt = find(txtID, in: reopened)
                let freshEpub = find(epubID, in: reopened)
                let freshRemote = find(remoteID, in: reopened)
                check("M24 TXT 自定义封面重启后仍在",
                      freshTxt?.customCoverFileName == txtCustom ? "persisted" : "lost",
                      "persisted")
                check("M24 EPUB 自定义封面重启后仍在",
                      freshEpub?.customCoverFileName == epubCustom ? "persisted" : "lost",
                      "persisted")
                check("M24 在线书自定义封面重启后仍在",
                      freshRemote?.customCoverFileName == remoteCustom ? "persisted" : "lost",
                      "persisted")
                check("M24 TXT 原始封面字段不变",
                      freshTxt?.coverFileName ?? "", "txt-original.jpg")
                check("M24 EPUB 原始封面字段不变",
                      freshEpub?.coverFileName ?? "", "epub-original.jpg")
                check("M24 在线书原封面字段不变",
                      freshRemote?.coverFileName ?? "", "remote-original.jpg")
                check("M24 在线书源封面地址不变",
                      freshRemote?.remoteLink?.coverURL ?? "",
                      "https://source.example/original.jpg")
                check("M24 更换封面不改阅读进度",
                      "\(freshTxt?.lastReadChapter ?? -1)-\(freshTxt?.totalProgress ?? -1)",
                      "3-0.42")

                if let freshRemote {
                    freshRemote.coverFileName = "source-refreshed-original.jpg"
                    try reopened.save()
                }
                let afterSourceUpdate = ModelContext(container)
                let updatedRemote = find(remoteID, in: afterSourceUpdate)
                check("M24 书源更新后自定义封面不被覆盖",
                      updatedRemote?.customCoverFileName == remoteCustom ? "kept" : "lost",
                      "kept")
                check("M24 自定义封面优先级高于书源封面",
                      BookCoverStorage.activeFileName(
                          customCoverFileName: updatedRemote?.customCoverFileName,
                          coverFileName: updatedRemote?.coverFileName) ?? "",
                      remoteCustom)

                if let freshTxt {
                    let previous = freshTxt.customCoverFileName
                    let failing = BookCoverApplicationService(
                        downloader: { _ in .failure("图片访问被拒绝（HTTP 403）") },
                        saver: { _, _ in "should-not-save.jpg" },
                        remover: { _ in true })
                    let failure = await failing.apply(candidateTxt,
                                                      to: freshTxt,
                                                      context: reopened)
                    check("M24 图片下载失败保留原封面",
                          failure == .failure("图片访问被拒绝（HTTP 403）")
                            && freshTxt.customCoverFileName == previous ? "kept" : "changed",
                          "kept")
                }

                let removalSpy = BookCoverRemovalSpy()
                let restoreService = BookCoverApplicationService(
                    downloader: { _ in .failure("unused") },
                    saver: { _, _ in nil },
                    remover: { name in
                        removalSpy.record(name)
                        return true
                    })
                if let freshTxt {
                    let restored = restoreService.restoreOriginal(for: freshTxt,
                                                                  context: reopened)
                    check("M24 TXT 恢复原封面成功", "\(restored)", "success")
                }
                if let updatedRemote {
                    let restored = restoreService.restoreOriginal(for: updatedRemote,
                                                                  context: afterSourceUpdate)
                    check("M24 在线书恢复原封面成功", "\(restored)", "success")
                }

                let finalContext = ModelContext(container)
                let finalTxt = find(txtID, in: finalContext)
                let finalEpub = find(epubID, in: finalContext)
                let finalRemote = find(remoteID, in: finalContext)
                check("M24 TXT 恢复后清空自定义并保留原封面",
                      "\(finalTxt?.customCoverFileName == nil)-\(finalTxt?.coverFileName ?? "")",
                      "true-txt-original.jpg")
                check("M24 在线书恢复后回到书源封面",
                      "\(finalRemote?.customCoverFileName == nil)-\(finalRemote?.coverFileName ?? "")",
                      "true-source-refreshed-original.jpg")
                check("M24 EPUB 自定义封面不受其他书恢复影响",
                      finalEpub?.customCoverFileName == epubCustom ? "kept" : "lost",
                      "kept")
                check("M24 更换和恢复封面不立即删除仍可能被界面引用的旧文件",
                      removalSpy.names.isEmpty ? "retained" : "removed",
                      "retained")
            } catch {
                check("M24 封面持久化测试环境初始化", "\(error)", "无错误")
            }
        }.value
    }
}
