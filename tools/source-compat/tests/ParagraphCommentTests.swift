import Foundation
import CoreGraphics
import Combine

private actor TestQidianCommentTransport: QidianCommentTransport {
    var chapterPayloads: [String: QidianChapterCommentPayload] = [:]
    var pages: [String: ParagraphCommentPage] = [:]
    var chapterCalls = 0
    var pageCalls = 0
    var chapterDelay: UInt64 = 0
    var pageDelay: UInt64 = 0
    var chapterError: ParagraphCommentAPIError?
    var pageError: ParagraphCommentAPIError?

    func setChapterPayload(_ payload: QidianChapterCommentPayload,
                           reference: QidianChapterReference) {
        chapterPayloads[reference.key] = payload
    }

    func setPage(_ page: ParagraphCommentPage,
                 reference: QidianChapterReference,
                 segmentID: Int,
                 pageNumber: Int) {
        pages["\(reference.key)|\(segmentID)|\(pageNumber)"] = page
    }

    func setChapterDelay(_ delay: UInt64) { chapterDelay = delay }
    func setPageDelay(_ delay: UInt64) { pageDelay = delay }
    func setChapterError(_ error: ParagraphCommentAPIError?) { chapterError = error }
    func setPageError(_ error: ParagraphCommentAPIError?) { pageError = error }
    func chapterCallCount() -> Int { chapterCalls }
    func pageCallCount() -> Int { pageCalls }

    func loadChapter(_ reference: QidianChapterReference,
                     timeout: TimeInterval) async throws -> QidianChapterCommentPayload {
        chapterCalls += 1
        if chapterDelay > 0 {
            try await Task.sleep(nanoseconds: chapterDelay)
        }
        if let chapterError { throw chapterError }
        guard let payload = chapterPayloads[reference.key] else {
            throw ParagraphCommentAPIError.invalidResponse
        }
        return payload
    }

    func loadComments(_ reference: QidianChapterReference,
                      segmentID: Int,
                      page: Int,
                      pageSize: Int,
                      timeout: TimeInterval) async throws -> ParagraphCommentPage {
        pageCalls += 1
        if pageDelay > 0 {
            try await Task.sleep(nanoseconds: pageDelay)
        }
        if let pageError { throw pageError }
        guard let result = pages["\(reference.key)|\(segmentID)|\(page)"] else {
            throw ParagraphCommentAPIError.invalidResponse
        }
        return result
    }
}

private final class TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Date

    init(_ value: Date = Date(timeIntervalSince1970: 1_700_000_000)) {
        self.value = value
    }

    var now: Date {
        get {
            lock.lock()
            defer { lock.unlock() }
            return value
        }
        set {
            lock.lock()
            value = newValue
            lock.unlock()
        }
    }
}

private actor TestBookMappingResolver: QidianBookMappingResolving {
    let result: QidianChapterReference?

    init(result: QidianChapterReference? = nil) {
        self.result = result
    }

    func resolveChapter(bookTitle: String,
                        author: String,
                        chapterTitle: String,
                        chapterIndex: Int,
                        timeout: TimeInterval) async throws -> QidianChapterReference? {
        result
    }

    func cancelAll() async {}
}

private actor TestBookMappingTransport: QidianBookMappingTransport {
    var candidates: [QidianBookCandidate] = []
    var catalog: QidianBookCatalog?
    var searchCalls = 0
    var catalogCalls = 0

    func setCandidates(_ candidates: [QidianBookCandidate]) {
        self.candidates = candidates
    }

    func setCatalog(_ catalog: QidianBookCatalog) {
        self.catalog = catalog
    }

    func searchBooks(query: String, timeout: TimeInterval) async throws -> [QidianBookCandidate] {
        searchCalls += 1
        return candidates
    }

    func loadCatalog(bookID: String,
                     title: String,
                     author: String,
                     timeout: TimeInterval) async throws -> QidianBookCatalog {
        catalogCalls += 1
        guard let catalog else { throw ParagraphCommentAPIError.invalidResponse }
        return catalog
    }
}

private actor TestFanqieBookMappingTransport: FanqieBookMappingTransport {
    var candidates: [ParagraphCommentBookCandidate] = []
    var catalog: ParagraphCommentBookCatalog?
    var searchCalls = 0
    var catalogCalls = 0

    func setCandidates(_ candidates: [ParagraphCommentBookCandidate]) {
        self.candidates = candidates
    }

    func setCatalog(_ catalog: ParagraphCommentBookCatalog) {
        self.catalog = catalog
    }

    func searchBooks(query: String, timeout: TimeInterval) async throws -> [ParagraphCommentBookCandidate] {
        searchCalls += 1
        return candidates
    }

    func loadCatalog(bookID: String,
                     title: String,
                     author: String,
                     timeout: TimeInterval) async throws -> ParagraphCommentBookCatalog {
        catalogCalls += 1
        guard let catalog else { throw ParagraphCommentAPIError.invalidResponse }
        return catalog
    }
}

private actor TestParagraphCommentMappingResolver: ParagraphCommentBookMappingResolving {
    let result: ParagraphCommentReference?

    init(result: ParagraphCommentReference? = nil) {
        self.result = result
    }

    func resolveChapter(bookTitle: String,
                        author: String,
                        chapterTitle: String,
                        chapterIndex: Int,
                        timeout: TimeInterval) async throws -> ParagraphCommentReference? {
        result
    }

    func cancelAll() async {}
}

extension UnitTests {
    @MainActor
    static func runParagraphCommentTests() async {
        print("\n—— 段评：API / 匹配 / 缓存 / 状态 ——")
        await runAPITests()
        runFanqieProtocolTests()
        runMatcherTests()
        await runCacheTests()
        await runStateTests()
        await runFanqieDetectionTests()
        await runDetailStateTests()
        await runBookMappingTests()
        runConfigurationTests()
    }

    private static func runAPITests() async {
        print("\n—— 段评 API 解析 ——")
        do {
            let json = """
            {"code":0,"data":{"enableReview":true,"list":[
              {"segmentId":1,"reviewNum":4,"isHotSegment":false},
              {"segmentId":-1,"reviewNum":13,"isHotSegment":true}
            ]}}
            """
            let section = try QidianCommentResponseParser.decodeSummary(Data(json.utf8))
            check("摘要正常解析数量", "\(section.summaries.count)", "2")
            check("摘要 -1 映射标题段 0", "\(section.summaries[1].segmentID)", "0")
            check("摘要评论数", "\(section.count(for: 1))", "4")
            check("摘要热门标记", "\(section.summaries[1].isHot)", "true")
        } catch {
            check("摘要正常解析", "\(error)", "success")
        }

        do {
            let json = """
            {"code":0,"data":{"total":2,"isEnd":true,"list":[
              {"reviewId":"1","content":"只有内容"},
              {"reviewId":2,"nickName":"书友甲","likeCount":"7","createTime":1746704011,
               "essenceStatus":1,"rootReviewReplyCount":3,"content":"另一条"}
            ]}}
            """
            let page = try QidianCommentResponseParser.decodeList(Data(json.utf8))
            check("列表缺失字段仍解析两条", "\(page.comments.count)", "2")
            check("列表数字字符串转 Int", "\(page.comments[1].likeCount)", "7")
            check("列表时间兼容数字", "\(page.comments[1].timeText ?? "")", "1746704011")
            check("列表精华标记", "\(page.comments[1].isEssence)", "true")
            check("列表回复数", "\(page.comments[1].replyCount)", "3")
            check("列表缺失昵称回退", "\(page.comments[0].displayName)", "书友")
        } catch {
            check("列表缺失字段解析", "\(error)", "success")
        }

        do {
            let json = #"{"code":0,"data":{"total":0,"isEnd":true,"list":[]}}"#
            let page = try QidianCommentResponseParser.decodeList(Data(json.utf8))
            check("空评论列表正常解析", "\(page.comments.isEmpty)", "true")
            check("空评论列表视为结束", "\(page.isEnd)", "true")
        } catch {
            check("空评论列表解析", "\(error)", "success")
        }

        do {
            _ = try QidianCommentResponseParser.decodeSummary(Data("not-json".utf8))
            check("异常 JSON 抛错", "false", "true")
        } catch let error as ParagraphCommentAPIError {
            check("异常 JSON 抛错", "\(error == .invalidResponse)", "true")
        } catch {
            check("异常 JSON 抛错类型", "\(error)", "invalidResponse")
        }

        do {
            let reference = QidianChapterReference(bookID: "1043182343",
                                                   chapterID: "824380554")
            let transport = TestQidianCommentTransport()
            await transport.setChapterError(.httpStatus(500))
            let service = QidianCommentService(transport: transport)
            do {
                _ = try await service.loadChapter(reference)
                check("HTTP 错误抛出", "false", "true")
            } catch let error as ParagraphCommentAPIError {
                check("HTTP 错误信息", error.errorDescription ?? "", "段评服务返回 HTTP 500")
            } catch {
                check("HTTP 错误抛出", "\(error)", "ParagraphCommentAPIError")
            }
        }

        do {
            let reference = QidianChapterReference(bookID: "1043182343",
                                                   chapterID: "824380554")
            let transport = TestQidianCommentTransport()
            await transport.setChapterDelay(150_000_000)
            let service = QidianCommentService(transport: transport)
            let task = Task { try await service.loadChapter(reference) }
            try? await Task.sleep(nanoseconds: 20_000_000)
            await service.cancelChapter(reference)
            do {
                _ = try await task.value
                check("取消在途请求", "false", "true")
            } catch {
                check("取消在途请求", "\(error is CancellationError || (error as? ParagraphCommentAPIError) == .cancelled)", "true")
            }
        }

        do {
            let reference = QidianChapterReference(bookID: "1043182343",
                                                   chapterID: "824380554")
            let transport = TestQidianCommentTransport()
            let payload = QidianChapterCommentPayload(
                section: ParagraphCommentSection(summaries: [.init(segmentID: 1, count: 2)]),
                sourceParagraphs: [.init(segmentID: 1, text: "正文")])
            await transport.setChapterPayload(payload, reference: reference)
            await transport.setChapterDelay(60_000_000)
            let service = QidianCommentService(transport: transport)
            async let first = service.loadChapter(reference)
            async let second = service.loadChapter(reference)
            _ = try? await (first, second)
            let calls = await transport.chapterCallCount()
            check("同章节并发摘要只请求一次", "\(calls)", "1")
        }
    }

    private static func runFanqieProtocolTests() {
        print("\n—— 番茄协议 / 签名 / 解析 ——")
        let sm3 = FanqieSM3.hash(Data("abc".utf8)).map { String(format: "%02x", $0) }.joined()
        check("SM3 与标准向量一致", sm3,
              "66c7f0f462eeedd9d1f2d46bdc10e4e24167c4875cf2f7a2297da02b8f4ba8e0")
        check("Ladon 签名与参考实现一致",
              FanqieCrypto.encryptLadon(khronos: 1_700_000_000,
                                        random4: Data([1, 2, 3, 4])),
              "AQIDBKM7Y7bWnOIUXmTybD6/MpE3JPGNck2f59CGav2m8lR+")
        check("Argus 签名与参考实现一致",
              FanqieCrypto.encryptArgus(query: "a=1&b=2",
                                        timestamp: 1_700_000_000,
                                        deviceID: "1234567890",
                                        randValue: 123_456_789),
              "8oHL+riIqJzBdbkZ88a6AUP+QKFPUHX/Hh7suO3YVZcXTqSfA/s9ctC2UFPUSOPr11awQcKOtWnOw2mtU66aTp/sMoqS7P/rwGzfl3G7ECrkf/nHYCUy2eJkw+4t4gKZKkwCv/u00SLn3Jd6KidTQ6mHOy5N1F7G3bHzmWn33gR5XQWkDGRaQxmDos4gLw2l2K0AS1p84wJOVnjNfQGeo4Kp9Qa8uSZKd8x6rF2rQx7HXia9nVZDVoDvzng1ZBWNNK8=")

        do {
            let json = """
            {"code":0,"data":{"data":{"0":{"count":2554,"hot":"0"},"1":{"count":364,"hot":"1"}}}}
            """
            let section = try FanqieCommentResponseParser.decodeSummary(Data(json.utf8))
            check("番茄段评统计段落数", "\(section.summaries.count)", "2")
            check("番茄段评索引偏移 +1", "\(section.count(for: 1))\(section.count(for: 2))",
                  "2554364")
            check("番茄段评热门标记", "\(section.summaries[1].isHot)", "true")
        } catch {
            check("番茄段评统计解析", "\(error)", "success")
        }

        do {
            let json = """
            {"code":0,"data":{"common_list_info":{"cursor":"20","has_more":true,"total":42},"data_list":[{"comment":{"comment_id":"7269817237559935744","common":{"content":{"text":"在看亿遍"},"create_timestamp":1692636381,"user_info":{"base_info":{"user_id":"1","user_name":"玖小羡","user_avatar":"http://avatar"},"user_tag":{"is_author":true}}},"stat":{"digg_count":4,"reply_count":16}}}]}}
            """
            let page = try FanqieCommentResponseParser.decodeList(Data(json.utf8))
            check("番茄评论列表解析", "\(page.comments.count)", "1")
            check("番茄评论正文", page.comments.first?.content ?? "", "在看亿遍")
            check("番茄评论作者标记", "\(page.comments.first?.isAuthor ?? false)", "true")
            check("番茄评论点赞回复", "\(page.comments.first?.likeCount ?? 0):\(page.comments.first?.replyCount ?? 0)", "4:16")
            check("番茄评论游标分页", "\(page.total):\(page.isEnd):\(page.nextCursor ?? "")", "42:false:20")
        } catch {
            check("番茄评论列表解析", "\(error)", "success")
        }

        let html = """
        <h1 idx="10000">第1章 标题</h1><p idx="0">第一段</p><p></p><p idx="1">第二段 &amp; 测试</p>
        """
        let paragraphs = FanqieContentService.extractParagraphs(html: html)
        check("番茄正文段落提取", "\(paragraphs.count)", "2")
        check("番茄正文段评索引", paragraphs.map(\.segmentID).map(String.init).joined(separator: ","), "1,2")
        check("番茄正文实体解码", paragraphs.last?.text ?? "", "第二段 & 测试")

        do {
            let data = Data(#"{"bookID":"1","chapterID":"2"}"#.utf8)
            let reference = try JSONDecoder().decode(ParagraphCommentReference.self, from: data)
            check("旧缓存引用默认起点", reference.provider.rawValue, "qidian")
        } catch {
            check("旧缓存引用解码", "\(error)", "success")
        }
    }

    @MainActor
    private static func runFanqieDetectionTests() async {
        print("\n—— 起点 / 番茄自动检测与回退 ——")
        let link = RemoteBookLink(sourceID: UUID(),
                                  sourceURL: "https://fanqienovel.com",
                                  sourceName: "番茄",
                                  bookURL: "https://fanqienovel.com/page/6569998018232192008",
                                  bookName: "测试书")
        let resolved = ParagraphCommentReference.resolve(
            link: link,
            chapterHref: "https://fanqienovel.com/reader/6570539844882137603")
        check("番茄章节自动识别",
              "\(resolved?.provider.rawValue ?? ""):\(resolved?.bookID ?? ""):\(resolved?.chapterID ?? "")",
              "fanqie:6569998018232192008:6570539844882137603")

        let suite = "paragraph-fanqie-tests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = ParagraphCommentSettingsStore(defaults: defaults, keyPrefix: "pf.")
        let bookID = UUID()
        store.setEnabled(true, bookID: bookID)
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("paragraph-fanqie-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = ParagraphCommentCache(root: root)
        let qidianReference = ParagraphCommentReference(provider: .qidian,
                                                        bookID: "1043182343",
                                                        chapterID: "824380554")
        let fanqieReference = ParagraphCommentReference(provider: .fanqie,
                                                        bookID: "6569998018232192008",
                                                        chapterID: "6570539844882137603")
        let qidianTransport = TestQidianCommentTransport()
        let fanqieTransport = TestQidianCommentTransport()
        await qidianTransport.setChapterPayload(
            QidianChapterCommentPayload(
                section: ParagraphCommentSection(summaries: [.init(segmentID: 1, count: 2)]),
                sourceParagraphs: [.init(segmentID: 1, text: "起点完全不同的正文")]),
            reference: qidianReference)
        await fanqieTransport.setChapterPayload(
            QidianChapterCommentPayload(
                section: ParagraphCommentSection(summaries: [.init(segmentID: 2, count: 3)]),
                sourceParagraphs: [.init(segmentID: 1, text: "第一段正文。"),
                                   .init(segmentID: 2, text: "第二段正文。")]),
            reference: fanqieReference)
        let service = ParagraphCommentService(transports: [.qidian: qidianTransport,
                                                           .fanqie: fanqieTransport])
        let coordinator = ParagraphCommentCoordinator(
            bookID: bookID,
            settings: store,
            cache: cache,
            service: service,
            mappingService: TestParagraphCommentMappingResolver(result: qidianReference),
            fanqieMappingService: TestParagraphCommentMappingResolver(result: fanqieReference))
        coordinator.load(link: nil,
                         bookTitle: "测试书",
                         author: "测试作者",
                         chapterIndex: 0,
                         chapterHref: nil,
                         chapterTitle: "第一章",
                         includeChapterTitle: false,
                         readerText: "第一段正文。\n第二段正文。")
        for _ in 0..<50 where coordinator.anchors.isEmpty {
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        check("起点不可靠时回退番茄段评", "\(coordinator.anchors.count)", "1")
        check("回退后记录番茄来源", coordinator.currentReference?.provider.rawValue ?? "", "fanqie")
        check("段评锚点计数正确", "\(coordinator.anchors.first?.count ?? 0)", "3")
    }

    private static func runMatcherTests() {
        print("\n—— 段评段落匹配 ——")
        let source = [
            QidianSourceParagraph(segmentID: 0, text: "第三章 魔门作风", isTitle: true),
            QidianSourceParagraph(segmentID: 1, text: "　　当吕阳走出静室的时候。"),
            QidianSourceParagraph(segmentID: 2, text: "　　吕阳顿时心中一惊。")
        ]
        let section = ParagraphCommentSection(summaries: [
            .init(segmentID: 1, count: 4),
            .init(segmentID: 2, count: 2)
        ])
        let reader = "第三章 魔门作风\n当吕阳走出静室的时候。\n吕阳顿时心中一惊。"
        let anchors = ParagraphCommentMatcher.match(section: section,
                                                    sourceParagraphs: source,
                                                    readerText: reader,
                                                    includeChapterTitle: true)
        let firstMatchedText = (reader as NSString)
            .substring(with: anchors.first?.range ?? NSRange())
        check("正常段落匹配数量", "\(anchors.count)", "2")
        check("正常段落匹配第一条计数", "\(anchors.first?.count ?? 0)", "4")
        check("正常段落匹配位置不串段", firstMatchedText, "当吕阳走出静室的时候。")

        let duplicateSource = [
            QidianSourceParagraph(segmentID: 1, text: "重复的原文"),
            QidianSourceParagraph(segmentID: 2, text: "中间段落"),
            QidianSourceParagraph(segmentID: 3, text: "重复的原文")
        ]
        let duplicateReader = "重复的原文\n中间段落\n重复的原文"
        let duplicateSection = ParagraphCommentSection(summaries: [
            .init(segmentID: 1, count: 2),
            .init(segmentID: 3, count: 5)
        ])
        let duplicateAnchors = ParagraphCommentMatcher.match(section: duplicateSection,
                                                             sourceParagraphs: duplicateSource,
                                                             readerText: duplicateReader,
                                                             includeChapterTitle: false)
        check("重复原文按顺序区分数量", "\(duplicateAnchors.map(\.count))", "[2, 5]")
        check("重复原文落到不同段落",
              "\(duplicateAnchors.map(\.location).count == Set(duplicateAnchors.map(\.location)).count)",
              "true")

        let punctuationSource = [
            QidianSourceParagraph(segmentID: 1, text: "“你好，世界！”"),
            QidianSourceParagraph(segmentID: 2, text: "A&amp;B &lt;测试&gt;")
        ]
        let punctuationReader = "\"你好,世界!\"\nA&B <测试>"
        let punctuationAnchors = ParagraphCommentMatcher.match(
            section: ParagraphCommentSection(summaries: [
                .init(segmentID: 1, count: 1),
                .init(segmentID: 2, count: 1)
            ]),
            sourceParagraphs: punctuationSource,
            readerText: punctuationReader,
            includeChapterTitle: false)
        check("全半角标点差异可匹配", "\(punctuationAnchors.count)", "2")

        let purifiedSource = [
            QidianSourceParagraph(segmentID: 1, text: "第一段正文。"),
            QidianSourceParagraph(segmentID: 2, text: "广告段落。"),
            QidianSourceParagraph(segmentID: 3, text: "第三段正文，内容略有变化。")
        ]
        let purifiedReader = "第一段正文。\n第三段正文,内容略有变化。"
        let purifiedAnchors = ParagraphCommentMatcher.match(
            section: ParagraphCommentSection(summaries: [.init(segmentID: 3, count: 7)]),
            sourceParagraphs: purifiedSource,
            readerText: purifiedReader,
            includeChapterTitle: false)
        check("净化删段后仍匹配后续段", "\(purifiedAnchors.first?.count ?? 0)", "7")
        check("净化删段后位置正确",
              "\((purifiedReader as NSString).substring(with: purifiedAnchors.first?.range ?? NSRange()))",
              "第三段正文,内容略有变化。")

        let failed = ParagraphCommentMatcher.match(
            section: ParagraphCommentSection(summaries: [.init(segmentID: 1, count: 9)]),
            sourceParagraphs: [.init(segmentID: 1, text: "完全不同的原文内容")],
            readerText: "另一本小说毫不相干的正文",
            includeChapterTitle: false)
        check("无法可靠匹配时放弃气泡", "\(failed.isEmpty)", "true")

        let multi = ParagraphCommentMatcher.match(
            section: ParagraphCommentSection(summaries: [.init(segmentID: 1, count: 11)]),
            sourceParagraphs: [.init(segmentID: 1, text: "同一段原文")],
            readerText: "同一段原文",
            includeChapterTitle: false)
        check("同一段多条评论显示总数", "\(multi.first?.count ?? 0)", "11")

        let splitSource = [
            QidianSourceParagraph(segmentID: 1, text: "第一句。第二句。第三句。"),
            QidianSourceParagraph(segmentID: 2, text: "第二段。")
        ]
        let splitReader = "第一句。\n第二句。\n第三句。\n第二段。"
        let splitResult = ParagraphCommentMatcher.matchWithDiagnostics(
            section: ParagraphCommentSection(summaries: [
                .init(segmentID: 1, count: 5),
                .init(segmentID: 2, count: 3)
            ]),
            sourceParagraphs: splitSource,
            readerText: splitReader,
            includeChapterTitle: false)
        check("起点整段对第三方拆行可匹配", "\(splitResult.anchors.map(\.count))", "[5, 3]")
        check("拆行映射通过可靠性校验", "\(splitResult.isReliableMapping)", "true")
        let thirdReaderRange = (splitReader as NSString).range(of: "第三句。")
        check("拆行段评落在整段末尾",
              "\(splitResult.anchors.first.map { $0.location + $0.length } ?? 0)",
              "\(NSMaxRange(thirdReaderRange))")

        let mergedReader = "第一句。\n第二句。\n第三句。\n第二段。\n额外章节一。\n额外章节二。\n额外章节三。"
        let mergedResult = ParagraphCommentMatcher.matchWithDiagnostics(
            section: ParagraphCommentSection(summaries: [
                .init(segmentID: 1, count: 5),
                .init(segmentID: 2, count: 3)
            ]),
            sourceParagraphs: splitSource,
            readerText: mergedReader,
            includeChapterTitle: false)
        check("书源合并后续章节时仍可信", "\(mergedResult.isReliableMapping)", "true")
        check("合并章节不污染额外段落", "\(mergedResult.anchors.count)", "2")
    }

    private static func runCacheTests() async {
        print("\n—— 段评缓存 ——")
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("paragraph-comments-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let clock = TestClock()
        var configuration = ParagraphCommentConfiguration.standard
        configuration.cacheTTL = 10
        let cache = ParagraphCommentCache(root: root,
                                          configuration: configuration,
                                          now: { clock.now })
        let bookID = UUID()
        let reference = QidianChapterReference(bookID: "1043182343", chapterID: "824380554")
        let snapshot = ParagraphCommentSnapshot(
            reference: reference,
            section: ParagraphCommentSection(summaries: [.init(segmentID: 1, count: 4)]),
            sourceParagraphs: [.init(segmentID: 1, text: "正文")])

        await cache.save(snapshot, bookID: bookID, reference: reference)
        let loaded = await cache.load(bookID: bookID, reference: reference)
        check("缓存保存后可读取", "\(loaded?.snapshot.section.count(for: 1) ?? 0)", "4")
        check("新写入缓存未过期", "\(loaded?.isExpired ?? true)", "false")

        let fileURL = await cache.fileURL(bookID: bookID, reference: reference)
        let firstModified = (try? FileManager.default.attributesOfItem(atPath: fileURL.path)[.modificationDate]
            as? Date) ?? .distantPast
        clock.now = clock.now.addingTimeInterval(3)
        _ = await cache.load(bookID: bookID, reference: reference)
        let refreshed = (try? FileManager.default.attributesOfItem(atPath: fileURL.path)[.modificationDate]
            as? Date) ?? .distantPast
        check("读取命中刷新 mtime", "\(refreshed > firstModified)", "true")

        clock.now = clock.now.addingTimeInterval(11)
        let expired = await cache.load(bookID: bookID, reference: reference)
        check("超过 TTL 标记过期", "\(expired?.isExpired ?? false)", "true")
        check("过期缓存仍可回退展示", "\(expired?.snapshot.section.count(for: 1) ?? 0)", "4")

        let otherBook = UUID()
        let isolated = await cache.load(bookID: otherBook, reference: reference)
        check("不同书籍缓存隔离", "\(isolated == nil)", "true")
        let otherChapter = QidianChapterReference(bookID: "1043182343", chapterID: "824379142")
        let chapterIsolated = await cache.load(bookID: bookID, reference: otherChapter)
        check("不同章节缓存隔离", "\(chapterIsolated == nil)", "true")
    }

    @MainActor
    private static func runStateTests() async {
        print("\n—— 段评状态与书籍隔离 ——")
        let suite = "paragraph-comment-tests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = ParagraphCommentSettingsStore(defaults: defaults,
                                                  keyPrefix: "pc.")
        let firstBook = UUID()
        let secondBook = UUID()
        check("段评默认关闭", "\(store.isEnabled(bookID: firstBook))", "false")
        store.setEnabled(true, bookID: firstBook)
        check("当前书籍开启", "\(store.isEnabled(bookID: firstBook))", "true")
        check("其他书籍不受影响", "\(store.isEnabled(bookID: secondBook))", "false")
        let reloaded = ParagraphCommentSettingsStore(defaults: defaults,
                                                     keyPrefix: "pc.")
        check("退出重进状态保持", "\(reloaded.isEnabled(bookID: firstBook))", "true")

        let recursiveRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("paragraph-recursion-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: recursiveRoot) }
        let recursiveTransport = TestQidianCommentTransport()
        let recursiveCache = ParagraphCommentCache(root: recursiveRoot)
        let recursiveService = QidianCommentService(transport: recursiveTransport)
        store.setEnabled(true, bookID: secondBook)
        let localCoordinator = ParagraphCommentCoordinator(bookID: secondBook,
                                                           settings: store,
                                                           cache: recursiveCache,
                                                           service: recursiveService,
                                                           mappingService: TestBookMappingResolver(),
                                                           fanqieMappingService: TestBookMappingResolver())
        var refreshes = 0
        var recursionCancellables = Set<AnyCancellable>()
        localCoordinator.$anchors
            .dropFirst()
            .sink { _ in
                refreshes += 1
                localCoordinator.load(link: nil,
                                      bookTitle: "本地书",
                                      author: "",
                                      chapterIndex: 0,
                                      chapterHref: nil,
                                      chapterTitle: "本地章节",
                                      includeChapterTitle: false,
                                      readerText: "本地正文")
            }
            .store(in: &recursionCancellables)
        localCoordinator.load(link: nil,
                              bookTitle: "本地书",
                              author: "",
                              chapterIndex: 0,
                              chapterHref: nil,
                              chapterTitle: "本地章节",
                              includeChapterTitle: false,
                              readerText: "本地正文")
        check("未支持书籍不递归刷新", "\(refreshes <= 1)", "true")
        check("未支持书籍不显示气泡", "\(localCoordinator.anchors.isEmpty)", "true")

        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("paragraph-coordinator-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = ParagraphCommentCache(root: root)
        let transport = TestQidianCommentTransport()
        let reference = QidianChapterReference(bookID: "1043182343", chapterID: "824380554")
        let payload = QidianChapterCommentPayload(
            section: ParagraphCommentSection(summaries: [.init(segmentID: 1, count: 4)]),
            sourceParagraphs: [.init(segmentID: 1, text: "当吕阳走出静室的时候。")])
        await transport.setChapterPayload(payload, reference: reference)
        let service = QidianCommentService(transport: transport)
        let coordinator = ParagraphCommentCoordinator(bookID: firstBook,
                                                       settings: store,
                                                       cache: cache,
                                                       service: service)
        let link = RemoteBookLink(sourceID: UUID(),
                                  sourceURL: "https://www.qidian.com",
                                  sourceName: "起点",
                                  bookURL: "https://www.qidian.com/book/1043182343/",
                                  bookName: "测试书")
        coordinator.load(link: link,
                         bookTitle: "测试书",
                         author: "",
                         chapterIndex: 0,
                         chapterHref: reference.chapterPageURL.absoluteString,
                         chapterTitle: "第三章 魔门作风",
                         includeChapterTitle: false,
                         readerText: "当吕阳走出静室的时候。")
        for _ in 0..<30 where coordinator.anchors.isEmpty {
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        check("开启后加载当前章节段评", "\(coordinator.anchors.count)", "1")
        coordinator.setEnabled(false)
        check("关闭后立即隐藏气泡", "\(coordinator.anchors.isEmpty)", "true")
        check("关闭不删除已缓存数据",
              "\((await cache.load(bookID: firstBook, reference: reference)) != nil)", "true")
        check("关闭状态按书籍保存", "\(store.isEnabled(bookID: firstBook))", "false")
        coordinator.setEnabled(true)
        coordinator.load(link: link,
                         bookTitle: "测试书",
                         author: "",
                         chapterIndex: 0,
                         chapterHref: reference.chapterPageURL.absoluteString,
                         chapterTitle: "第三章 魔门作风",
                         includeChapterTitle: false,
                         readerText: "当吕阳走出静室的时候。")
        for _ in 0..<30 where coordinator.anchors.isEmpty {
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        let callsAfterCache = await transport.chapterCallCount()
        check("重新开启优先命中缓存", "\(callsAfterCache)", "1")
        check("开启后显示加载提示", "\(coordinator.completionNotice?.message ?? "")", "已加载 1 段段评")
        let noticeID = coordinator.completionNotice?.id
        coordinator.load(link: link,
                         bookTitle: "测试书",
                         author: "",
                         chapterIndex: 0,
                         chapterHref: reference.chapterPageURL.absoluteString,
                         chapterTitle: "第三章 魔门作风（刷新）",
                         includeChapterTitle: false,
                         readerText: "当吕阳走出静室的时候。")
        for _ in 0..<30 where coordinator.anchors.isEmpty {
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        check("开启提示只触发一次", "\(coordinator.completionNotice?.id == noticeID)", "true")
    }

    private static func runConfigurationTests() {
        print("\n—— 段评气泡样式与配置 ——")
        let rounded = ParagraphCommentStyle.rounded.size(for: 4)
        let capsule = ParagraphCommentStyle.capsule.size(for: 4)
        let dialogue = ParagraphCommentStyle.dialogue.size(for: 4)
        check("三种样式尺寸不同", "\(rounded != capsule && capsule != dialogue)", "true")
        check("胶囊更小", "\(capsule.height < rounded.height)", "true")
        check("对话气泡有尾部", "\(ParagraphCommentStyle.dialogue.tailHeight > 0)", "true")
        check("评论总数完整显示", "\(ParagraphCommentStyle.label(for: 5250))", "5250")
        check("五位数计数气泡仍适配段首缩进",
              "\(ParagraphCommentStyle.rounded.size(for: 11917).width <= 38)",
              "true")
        check("气泡样式选项数量", "\(ParagraphCommentStyle.allCases.count)", "3")
        check("气泡样式名称",
              ParagraphCommentStyle.allCases.map(\.title).joined(separator: ","),
              "圆角,胶囊,对话")
        check("配置默认分页大小", "\(ParagraphCommentConfiguration.standard.pageSize)", "20")

        let indentStart = CGRect(x: 38, y: 20, width: 12, height: 22)
        let indentOrigin = ParagraphCommentBubblePlacement.origin(
            startRect: indentStart,
            endRect: nil,
            textWidth: 320,
            bubbleSize: rounded)
        check("段首缩进空白可放气泡且不遮字",
              "\((indentOrigin?.x ?? 999) + rounded.width <= indentStart.minX)",
              "true")

        let endStart = CGRect(x: 0, y: 20, width: 12, height: 22)
        let endRect = CGRect(x: 280, y: 20, width: 12, height: 22)
        let endOrigin = ParagraphCommentBubblePlacement.origin(
            startRect: endStart,
            endRect: endRect,
            textWidth: 320,
            bubbleSize: capsule)
        check("段末行尾空白可放气泡且不遮字",
              "\((endOrigin?.x ?? 0) >= endRect.maxX)",
              "true")

        let bothOrigin = ParagraphCommentBubblePlacement.origin(
            startRect: indentStart,
            endRect: endRect,
            textWidth: 320,
            bubbleSize: rounded)
        check("段末与段首都可放时优先段末",
              "\((bothOrigin?.x ?? 0) >= endRect.maxX)",
              "true")

        let cramped = ParagraphCommentBubblePlacement.origin(
            startRect: endStart,
            endRect: CGRect(x: 300, y: 20, width: 20, height: 22),
            textWidth: 320,
            bubbleSize: dialogue)
        check("没有安全空白时不绘制气泡", "\(cramped == nil)", "true")

        let link = RemoteBookLink(sourceID: UUID(),
                                  sourceURL: "https://www.qidian.com",
                                  sourceName: "起点",
                                  bookURL: "https://www.qidian.com/book/1043182343/",
                                  bookName: "测试书")
        let resolved = QidianChapterReference.resolve(
            link: link,
            chapterHref: "https://read.qidian.com/chapter/1043182343/824380554")
        check("起点章节标识解析", "\(resolved?.bookID ?? ""):\(resolved?.chapterID ?? "")",
              "1043182343:824380554")
        check("非起点章节拒绝映射",
              "\(QidianChapterReference.resolve(link: link, chapterHref: "https://example.com/chapter/1/2") == nil)",
              "true")
        let mismatched = QidianChapterReference.resolve(
            bookURL: "https://www.qidian.com/book/1043182343/",
            chapterURL: "https://www.qidian.com/chapter/999/824380554/")
        check("书号不一致拒绝映射", "\(mismatched == nil)", "true")
    }

    @MainActor
    private static func runDetailStateTests() async {
        print("\n—— 段评半屏状态与分页 ——")
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("paragraph-detail-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = ParagraphCommentCache(root: root)
        let transport = TestQidianCommentTransport()
        let reference = QidianChapterReference(bookID: "1043182343", chapterID: "824380554")
        let bookID = UUID()
        let marker = ParagraphCommentMarker(bookID: bookID,
                                            reference: reference,
                                            segmentID: 1,
                                            localLocation: 0,
                                            localLength: 8,
                                            paragraphText: "当吕阳走出静室的时候。",
                                            count: 3,
                                            isHot: false,
                                            chapterTitle: "第三章 魔门作风")
        let first = ParagraphCommentPage(total: 3,
                                         isEnd: false,
                                         comments: [
                                            .init(id: "1", nickname: "甲", content: "第一条"),
                                            .init(id: "2", nickname: "乙", content: "第二条")
                                         ])
        let second = ParagraphCommentPage(total: 3,
                                          isEnd: true,
                                          comments: [.init(id: "3", nickname: "丙", content: "第三条")])
        await transport.setPage(first, reference: reference, segmentID: 1, pageNumber: 1)
        await transport.setPage(second, reference: reference, segmentID: 1, pageNumber: 2)
        let service = QidianCommentService(transport: transport)
        let model = ParagraphCommentDetailModel(marker: marker,
                                                cache: cache,
                                                service: service)
        model.loadIfNeeded()
        for _ in 0..<30 where model.isLoading {
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        check("半屏首屏加载评论", "\(model.comments.count)", "2")
        check("半屏分页可继续加载", "\(model.canLoadMore)", "true")
        model.loadMore()
        for _ in 0..<30 where model.isLoadingMore {
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        check("加载更多追加评论", "\(model.comments.count)", "3")
        check("分页结束后关闭加载更多", "\(model.canLoadMore)", "false")

        let emptyReference = QidianChapterReference(bookID: "1043182343", chapterID: "824379142")
        let emptyMarker = ParagraphCommentMarker(bookID: bookID,
                                                 reference: emptyReference,
                                                 segmentID: 1,
                                                 localLocation: 0,
                                                 localLength: 4,
                                                 paragraphText: "空段落",
                                                 count: 0,
                                                 isHot: false,
                                                 chapterTitle: "第二章")
        await transport.setPage(ParagraphCommentPage(total: 0, isEnd: true, comments: []),
                                reference: emptyReference,
                                segmentID: 1,
                                pageNumber: 1)
        let emptyModel = ParagraphCommentDetailModel(marker: emptyMarker,
                                                     cache: cache,
                                                     service: service)
        emptyModel.loadIfNeeded()
        for _ in 0..<30 where emptyModel.isLoading {
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        check("空评论状态无错误", "\(emptyModel.comments.isEmpty && emptyModel.errorMessage == nil)", "true")

        let errorReference = QidianChapterReference(bookID: "1043182343", chapterID: "824469356")
        let errorMarker = ParagraphCommentMarker(bookID: bookID,
                                                 reference: errorReference,
                                                 segmentID: 1,
                                                 localLocation: 0,
                                                 localLength: 4,
                                                 paragraphText: "失败段落",
                                                 count: 1,
                                                 isHot: false,
                                                 chapterTitle: "第四章")
        await transport.setPageError(.httpStatus(503))
        let errorModel = ParagraphCommentDetailModel(marker: errorMarker,
                                                     cache: cache,
                                                     service: service)
        errorModel.loadIfNeeded()
        for _ in 0..<30 where errorModel.isLoading {
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        check("失败状态提供错误提示", "\(errorModel.errorMessage != nil)", "true")
        check("失败后允许重试", "\(errorModel.comments.isEmpty)", "true")
    }

    private static func runBookMappingTests() async {
        print("\n—— 本地 / 第三方书籍起点映射 ——")
        let candidates = [
            QidianBookCandidate(bookID: "1010868264", title: "诡秘之主", author: "爱潜水的乌贼"),
            QidianBookCandidate(bookID: "1048814518", title: "诡秘之主：星之彩", author: "森火地岩"),
            QidianBookCandidate(bookID: "1047654482", title: "星河之主", author: "烽仙")
        ]
        let selected = QidianBookSelector.select(from: candidates,
                                                 bookTitle: "诡秘之主",
                                                 author: "爱潜水的乌贼")
        check("按书名作者选择正确起点书", "\(selected?.bookID ?? "")", "1010868264")
        check("错误作者不强行匹配",
              "\(QidianBookSelector.select(from: candidates, bookTitle: "诡秘之主", author: "不存在") == nil)",
              "true")

        let catalog = QidianBookCatalog(
            bookID: "1010868264",
            title: "诡秘之主",
            author: "爱潜水的乌贼",
            chapters: [
                .init(chapterID: "402733549", title: "第一章 绯红", index: 0),
                .init(chapterID: "402760766", title: "第二章 情况", index: 1),
                .init(chapterID: "402761081", title: "第三章 梅丽莎（第一更求推荐票）", index: 2)
            ])
        let first = QidianChapterTitleMatcher.select(from: catalog,
                                                      chapterTitle: "第一章 绯红",
                                                      chapterIndex: 0)
        check("本地章节标题匹配起点目录", "\(first?.chapterID ?? "")", "402733549")
        let numbered = QidianChapterTitleMatcher.select(from: catalog,
                                                        chapterTitle: "第3章 梅丽莎",
                                                        chapterIndex: 2)
        check("阿拉伯数字章节号可匹配中文序号", "\(numbered?.chapterID ?? "")", "402761081")
        let volumePrefixed = QidianChapterTitleMatcher.select(from: catalog,
                                                              chapterTitle: "【第一卷】第1章 绯红",
                                                              chapterIndex: 0)
        check("书源卷前缀章节标题可匹配起点目录",
              "\(volumePrefixed?.chapterID ?? "")",
              "402733549")

        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("qidian-mapping-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let transport = TestBookMappingTransport()
        await transport.setCandidates(candidates)
        await transport.setCatalog(catalog)
        let mappingCache = QidianBookMappingCache(root: root)
        let service = QidianBookMappingService(transport: transport, cache: mappingCache)
        let resolved = try? await service.resolveChapter(bookTitle: "诡秘之主",
                                                         author: "爱潜水的乌贼",
                                                         chapterTitle: "第一章 绯红",
                                                         chapterIndex: 0)
        check("映射服务生成起点章节标识",
              "\(resolved?.bookID ?? ""):\(resolved?.chapterID ?? "")",
              "1010868264:402733549")
        _ = try? await service.resolveChapter(bookTitle: "诡秘之主",
                                              author: "爱潜水的乌贼",
                                              chapterTitle: "第一章 绯红",
                                              chapterIndex: 0)
        let searches = await transport.searchCalls
        let catalogs = await transport.catalogCalls
        check("书籍映射与目录缓存复用", "\(searches):\(catalogs)", "1:1")
    }
}
