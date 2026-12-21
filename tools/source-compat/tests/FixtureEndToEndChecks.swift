import CoreFoundation
import Foundation
import JavaScriptCore

func firstSource(_ relativePath: String, root: URL) throws -> BookSource {
    try sourceFromFixture(relativePath, root: root)
}

func runE2ENovel(fixtureCase: FixtureCase,
                         root: URL,
                         report: FixtureReport) throws {
    let source = try firstSource(fixtureCase.input, root: root)
    report.check(sampleID: fixtureCase.id, group: fixtureCase.group, stage: fixtureCase.stage,
                 assertion: "sourceCount",
                 actual: "1",
                 expected: "\((fixtureCase.expected["sourceCount"] as? NSNumber)?.intValue ?? 1)")
    let resources = fixtureCase.resources
    let base = URL(string: source.sourceURL)!
    let ruleContext = LegadoRuleContext(source: source, baseURL: base)
    let searchRules = resolvedRules(source: source,
                                    family: "ruleSearch",
                                    stage: .search)
    let searchDocument = HTMLDocument.parse(
        try loadString(resources["search"] ?? "", root: root))
    let searchItems = searchDocument.selectMerged(searchRules["bookList"] ?? "")
    report.check(sampleID: fixtureCase.id, group: fixtureCase.group, stage: fixtureCase.stage,
                 assertion: "search.count",
                 actual: "\(searchItems.count)",
                 expected: "\((fixtureCase.expected["searchCount"] as? NSNumber)?.intValue ?? 0)")
    let searchNames = searchItems.map {
        LegadoRuleEngine.firstValue(searchRules["name"] ?? "", in: [$0], context: ruleContext)
    }
    compareStrings(report: report, fixtureCase: fixtureCase,
                   assertion: "search.names",
                   actual: searchNames,
                   expected: fixtureCase.expected["searchNames"] as? [String] ?? [])
    let searchAuthors = searchItems.map {
        LegadoRuleEngine.firstValue(searchRules["author"] ?? "", in: [$0], context: ruleContext)
    }
    compareStrings(report: report, fixtureCase: fixtureCase,
                   assertion: "search.authors",
                   actual: searchAuthors,
                   expected: fixtureCase.expected["searchAuthors"] as? [String] ?? [])

    let tocRules = resolvedRules(source: source, family: "ruleToc", stage: .toc)
    let tocDocument = HTMLDocument.parse(
        try loadString(resources["toc"] ?? "", root: root))
    let tocItems = tocDocument.selectMerged(tocRules["chapterList"] ?? "")
    report.check(sampleID: fixtureCase.id, group: fixtureCase.group, stage: fixtureCase.stage,
                 assertion: "toc.count",
                 actual: "\(tocItems.count)",
                 expected: "\((fixtureCase.expected["tocCount"] as? NSNumber)?.intValue ?? 0)")
    let tocNames = tocItems.map {
        LegadoRuleEngine.firstValue(tocRules["chapterName"] ?? "", in: [$0], context: ruleContext)
    }
    compareStrings(report: report, fixtureCase: fixtureCase,
                   assertion: "toc.names",
                   actual: tocNames,
                   expected: fixtureCase.expected["tocNames"] as? [String] ?? [])
    let tocURLs = tocItems.map {
        LegadoRuleEngine.firstValue(tocRules["chapterUrl"] ?? "", in: [$0], context: ruleContext)
    }
    compareStrings(report: report, fixtureCase: fixtureCase,
                   assertion: "toc.urls",
                   actual: tocURLs,
                   expected: fixtureCase.expected["tocURLs"] as? [String] ?? [])

    let contentRules = resolvedRules(source: source, family: "ruleContent", stage: .content)
    let contentDocument = HTMLDocument.parse(
        try loadString(resources["content"] ?? "", root: root))
    let rawContent = LegadoRuleEngine.value(contentRules["content"] ?? "",
                                            in: contentDocument,
                                            context: ruleContext)
    let content = HTMLDocument.parse(rawContent).root.plainTextValue
    report.check(sampleID: fixtureCase.id, group: fixtureCase.group, stage: fixtureCase.stage,
                 assertion: "content.text",
                 actual: content,
                 expected: fixtureCase.expected["contentText"] as? String ?? "")
}

func runE2EJSON(fixtureCase: FixtureCase,
                        root: URL,
                        report: FixtureReport) throws {
    let source = try firstSource(fixtureCase.input, root: root)
    report.check(sampleID: fixtureCase.id, group: fixtureCase.group, stage: fixtureCase.stage,
                 assertion: "sourceCount",
                 actual: "1",
                 expected: "\((fixtureCase.expected["sourceCount"] as? NSNumber)?.intValue ?? 1)")
    let base = URL(string: source.sourceURL)!
    let emptyDocument = HTMLDocument.parse("")
    let ruleContext = LegadoRuleContext(source: source, baseURL: base)
    let searchRoot = try loadJSON(fixtureCase.resources["search"] ?? "", root: root)
    let searchRules = resolvedRules(source: source, family: "ruleSearch", stage: .search)
    let searchItems = LegadoJSONPath.values(searchRules["bookList"] ?? "$", in: searchRoot)
    report.check(sampleID: fixtureCase.id, group: fixtureCase.group, stage: fixtureCase.stage,
                 assertion: "search.count",
                 actual: "\(searchItems.count)",
                 expected: "\((fixtureCase.expected["searchCount"] as? NSNumber)?.intValue ?? 0)")
    let searchNames = searchItems.map { item in
        LegadoRuleEngine.value(searchRules["name"] ?? "",
                               in: emptyDocument,
                               context: ruleContext,
                               text: LegadoJSONPath.stringify(item) ?? "",
                               item: item)
    }
    compareStrings(report: report, fixtureCase: fixtureCase,
                   assertion: "search.names",
                   actual: searchNames,
                   expected: fixtureCase.expected["searchNames"] as? [String] ?? [])

    let tocRoot = try loadJSON(fixtureCase.resources["toc"] ?? "", root: root)
    let tocRules = resolvedRules(source: source, family: "ruleToc", stage: .toc)
    let tocItems = LegadoJSONPath.values(tocRules["chapterList"] ?? "$", in: tocRoot)
    report.check(sampleID: fixtureCase.id, group: fixtureCase.group, stage: fixtureCase.stage,
                 assertion: "toc.count",
                 actual: "\(tocItems.count)",
                 expected: "\((fixtureCase.expected["tocCount"] as? NSNumber)?.intValue ?? 0)")
    let tocNames = tocItems.map { item in
        LegadoRuleEngine.value(tocRules["chapterName"] ?? "",
                               in: emptyDocument,
                               context: ruleContext,
                               text: LegadoJSONPath.stringify(item) ?? "",
                               item: item)
    }
    compareStrings(report: report, fixtureCase: fixtureCase,
                   assertion: "toc.names",
                   actual: tocNames,
                   expected: fixtureCase.expected["tocNames"] as? [String] ?? [])

    let contentRoot = try loadJSON(fixtureCase.resources["content"] ?? "", root: root)
    let contentRules = resolvedRules(source: source, family: "ruleContent", stage: .content)
    let chapter = LegadoJSONPath.values("$.data.chapter", in: contentRoot).first
    let content = chapter.map { item in
        LegadoRuleEngine.value(contentRules["content"] ?? "",
                               in: emptyDocument,
                               context: ruleContext,
                               text: LegadoJSONPath.stringify(item) ?? "",
                               item: item)
    } ?? ""
    report.check(sampleID: fixtureCase.id, group: fixtureCase.group, stage: fixtureCase.stage,
                 assertion: "content.text",
                 actual: content,
                 expected: fixtureCase.expected["contentText"] as? String ?? "")
    let images = chapter.map { item in
        LegadoRuleEngine.values(contentRules["imageList"] ?? "",
                                in: emptyDocument,
                                context: ruleContext,
                                text: LegadoJSONPath.stringify(item) ?? "",
                                item: item)
    } ?? []
    compareStrings(report: report, fixtureCase: fixtureCase,
                   assertion: "content.images",
                   actual: images,
                   expected: fixtureCase.expected["images"] as? [String] ?? [])
}

func runE2EComic(fixtureCase: FixtureCase,
                         root: URL,
                         report: FixtureReport) throws {
    let source = try firstSource(fixtureCase.input, root: root)
    report.check(sampleID: fixtureCase.id, group: fixtureCase.group, stage: fixtureCase.stage,
                 assertion: "sourceCount",
                 actual: "1",
                 expected: "\((fixtureCase.expected["sourceCount"] as? NSNumber)?.intValue ?? 1)")
    let rules = resolvedRules(source: source, family: "ruleContent", stage: .comicContent)
    let baseURL = fixtureCase.expected["baseURL"] as? String ?? source.sourceURL
    let context = LegadoRuleContext(source: source, baseURL: URL(string: baseURL))
    let document = HTMLDocument.parse(
        try loadString(fixtureCase.resources["content"] ?? "", root: root))
    let raw = LegadoRuleEngine.value(rules["content"] ?? "",
                                     in: document,
                                     context: context)
    let images = ComicImageListExtractor.imageURLs(fromRaw: raw, baseURL: baseURL)
    compareStrings(report: report, fixtureCase: fixtureCase,
                   assertion: "images",
                   actual: images,
                   expected: fixtureCase.expected["images"] as? [String] ?? [])
}

func runTocMerge(fixtureCase: FixtureCase,
                         root: URL,
                         report: FixtureReport) throws {
    guard let object = try loadJSON(fixtureCase.input, root: root) as? [String: Any],
          let pages = object["pages"] as? [[[String: Any]]] else {
        report.fail(sampleID: fixtureCase.id,
                    group: fixtureCase.group,
                    stage: fixtureCase.stage,
                    assertion: "tocInput",
                    error: "pages 结构无效")
        return
    }
    var merger = TocMerger()
    var addedCounts: [Int] = []
    for page in pages {
        let chapters = page.compactMap { item -> RemoteChapter? in
            guard let name = item["name"] as? String,
                  let url = item["url"] as? String else { return nil }
            return RemoteChapter(name: name, url: url)
        }
        addedCounts.append(merger.append(chapters))
    }
    compareStrings(report: report, fixtureCase: fixtureCase,
                   assertion: "merge.addedCounts",
                   actual: addedCounts.map(String.init),
                   expected: (fixtureCase.expected["addedCounts"] as? [Int] ?? []).map(String.init))
    compareStrings(report: report, fixtureCase: fixtureCase,
                   assertion: "merge.names",
                   actual: merger.chapters.map(\.name),
                   expected: fixtureCase.expected["names"] as? [String] ?? [])
    compareStrings(report: report, fixtureCase: fixtureCase,
                   assertion: "merge.urls",
                   actual: merger.chapters.map(\.url),
                   expected: fixtureCase.expected["urls"] as? [String] ?? [])
    compareStrings(report: report, fixtureCase: fixtureCase,
                   assertion: "merge.normalizedURLs",
                   actual: merger.chapters.map { TocMerger.normalizedURL($0.url) },
                   expected: fixtureCase.expected["normalizedURLs"] as? [String] ?? [])
}

final class ExecutionStringLog {
    var values: [String] = []
}

func makeExecutionSource(name: String,
                                 url: String,
                                 header: String = "",
                                 jsLib: String? = nil,
                                 rules: [String: [String: String]] = [:]) -> BookSource {
    var object: [String: Any] = [
        "bookSourceName": name,
        "bookSourceUrl": url,
        "bookSourceType": 0,
        "header": header
    ]
    if let jsLib {
        object["jsLib"] = jsLib
    }
    for (family, fields) in rules {
        object[family] = fields
    }
    let raw = (try? JSONSerialization.data(withJSONObject: object)) ?? Data("{}".utf8)
    return BookSource(id: UUID(),
                      name: name,
                      group: "M23",
                      sourceURL: url,
                      type: 0,
                      enabled: true,
                      enabledExplore: false,
                      exploreURL: "",
                      searchURL: "",
                      header: header,
                      comment: "",
                      weight: 0,
                      lastUpdateTime: 0,
                      importedAt: Date(),
                      collectionName: nil,
                      rawJSON: raw)
}

func executionConfig(_ fixtureCase: FixtureCase,
                             root: URL) throws -> [String: Any] {
    guard let object = try loadJSON(fixtureCase.input, root: root) as? [String: Any] else {
        throw NSError(domain: "M23Fixtures", code: 1,
                      userInfo: [NSLocalizedDescriptionKey: "execution config 无效"])
    }
    return object
}

func executionTemplate(_ config: [String: Any],
                               _ key: String,
                               mockBase: String) -> String {
    (config[key] as? String ?? "")
        .replacingOccurrences(of: "__MOCK__", with: mockBase)
}

func executionResponseHeaders(_ response: BookSourceResponse) -> [String: String] {
    guard let object = try? JSONSerialization.jsonObject(with: response.data)
        as? [String: Any],
          let headers = object["headers"] as? [String: Any] else {
        return [:]
    }
    return headers.reduce(into: [:]) { result, pair in
        result[pair.key.lowercased()] = "\(pair.value)"
    }
}

func fetchExecutionEcho(service: BookSourceService,
                                spec: LegadoRequestSpec,
                                source: BookSource,
                                context: LegadoRuleContext) async throws -> [String: String] {
    let response = try await service.fetchRawPage(spec: spec,
                                                  source: source,
                                                  referer: nil,
                                                  timeout: 5,
                                                  context: context)
    return executionResponseHeaders(response)
}

func executionNetworkOutcome(url: String, timeout: Int = 5) async -> String {
    do {
        _ = try await BookSourceNetwork.shared.fetch(urlString: url,
                                                     timeout: timeout,
                                                     retry: 0)
        return "success"
    } catch let error as BookSourceNetworkError {
        switch error {
        case .timeout: return "timeout"
        case .cancelled: return "cancelled"
        default: return "error"
        }
    } catch {
        return "error"
    }
}

func executionSyncOutcome(url: String, timeout: Int = 5) -> String {
    do {
        _ = try BookSourceNetwork.shared.fetchSyncResponse(urlString: url,
                                                           retry: 0,
                                                           timeout: timeout)
        return "success"
    } catch let error as BookSourceNetworkError {
        switch error {
        case .timeout: return "timeout"
        case .cancelled: return "cancelled"
        default: return "error"
        }
    } catch {
        return "error"
    }
}

func runExecutionRequestLifecycle(fixtureCase: FixtureCase,
                                          root: URL,
                                          mockBase: String?,
                                          report: FixtureReport) async throws {
    guard let mockBase, !mockBase.isEmpty else {
        report.fail(sampleID: fixtureCase.id,
                    group: fixtureCase.group,
                    stage: fixtureCase.stage,
                    assertion: "mockServer",
                    error: "M21_MOCK_URL 未设置")
        return
    }
    let config = try executionConfig(fixtureCase, root: root)
    let service = BookSourceService()
    var actual: [String: String] = [:]

    // 同一书源的两个并发请求使用不同 page/key；动态 header 必须在各自上下文中求值。
    let contextRule = executionTemplate(config, "headerContextRule", mockBase: mockBase)
    let contextSource = makeExecutionSource(
        name: "M23 Header Context",
        url: "https://m23-header-context.example/\(UUID().uuidString)",
        header: contextRule)
    let contextA = LegadoRuleContext(source: contextSource,
                                     baseURL: URL(string: mockBase),
                                     variables: ["key": "alpha"],
                                     page: 2,
                                     stage: .search,
                                     taskID: UUID(),
                                     requestContextKey: "search:alpha:2")
    let contextB = LegadoRuleContext(source: contextSource,
                                     baseURL: URL(string: mockBase),
                                     variables: ["key": "beta"],
                                     page: 3,
                                     stage: .content,
                                     taskID: UUID(),
                                     requestContextKey: "content:beta:3")
    let contextSpec = LegadoRequestSpec(url: mockBase + "/echo-delay?ms=0")
    async let contextFetchA = fetchExecutionEcho(service: service, spec: contextSpec,
                                                 source: contextSource, context: contextA)
    async let contextFetchB = fetchExecutionEcho(service: service, spec: contextSpec,
                                                 source: contextSource, context: contextB)
    let (contextHeadersA, contextHeadersB) = try await (contextFetchA, contextFetchB)
    let directHeaders = service.resolvedHeaders(for: contextSource, context: contextA)
    actual["headerContext"] = [
        "\(directHeaders["X-Page"] ?? "missing"):\(directHeaders["X-Key"] ?? "missing")",
        "\(contextHeadersA["x-page"] ?? "missing"):\(contextHeadersA["x-key"] ?? "missing")",
        "\(contextHeadersB["x-page"] ?? "missing"):\(contextHeadersB["x-key"] ?? "missing")"
    ].joined(separator: "|")

    // 声明版本变化后，同一 source id 的缓存头必须立即失效。
    let cacheSource = makeExecutionSource(
        name: "M23 Header Cache",
        url: "https://m23-header-cache.example/\(UUID().uuidString)",
        header: config["headerCacheV1"] as? String ?? "")
    let firstCache = service.resolvedHeadersCached(for: cacheSource)["X-Cache"] ?? "missing"
    var changedCacheSource = cacheSource
    changedCacheSource.header = config["headerCacheV2"] as? String ?? ""
    let secondCache = service.resolvedHeadersCached(for: changedCacheSource)["X-Cache"]
        ?? "missing"
    actual["headerCache"] = "\(firstCache)->\(secondCache)"

    let legacyDescriptorJSON = """
        {"url":"https://m23-legacy.example/api","method":"POST","bodyFingerprint":"legacy","contextKey":"search:q:1"}
        """
    if let legacyData = legacyDescriptorJSON.data(using: .utf8),
       let legacy = try? JSONDecoder().decode(BookSourceRequestDescriptor.self,
                                               from: legacyData) {
        actual["descriptorMigration"] = [
            legacy.method,
            legacy.charset ?? "nil",
            legacy.responseType ?? "nil",
            legacy.headerFingerprint.isEmpty ? "empty" : "set",
            legacy.requestIdentity.isEmpty ? "empty" : "set"
        ].joined(separator: "|")
    } else {
        actual["descriptorMigration"] = "decode-failed"
    }
    let roundTripDescriptor = BookSourceRequestDescriptor(
        url: "https://m23-roundtrip.example/api",
        method: "POST",
        body: "page=2",
        headers: ["X-Token": "abc"],
        charset: "GBK",
        responseType: "json",
        contextKey: "content:chapter:2",
        taskID: UUID())
    if let encoded = try? JSONEncoder().encode(roundTripDescriptor),
       let decoded = try? JSONDecoder().decode(BookSourceRequestDescriptor.self,
                                               from: encoded),
       decoded == roundTripDescriptor {
        actual["descriptorRoundTrip"] = "ok"
    } else {
        actual["descriptorRoundTrip"] = "mismatch"
    }

    // 两个书源并发请求同一主机：显式 Header 与各自作用域的 Cookie 不得串用。
    let cookieDirectory = FileManager.default.temporaryDirectory
        .appendingPathComponent("m23-cookies-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: cookieDirectory,
                                            withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: cookieDirectory) }
    let cookieStore = BookSourceCookieStore(directory: cookieDirectory)
    let cookieURL = URL(string: mockBase + "/echo-delay?ms=140")!
    let host = cookieURL.host ?? "127.0.0.1"
    let now = Date()
    _ = cookieStore.store([
        WebCookie(name: "stored", value: "scope-a", domain: host, path: "/",
                  expires: now.addingTimeInterval(3600), hostOnly: true)
    ], scope: "scope-a", now: now)
    _ = cookieStore.store([
        WebCookie(name: "stored", value: "scope-b", domain: host, path: "/",
                  expires: now.addingTimeInterval(3600), hostOnly: true)
    ], scope: "scope-b", now: now)
    let network = BookSourceNetwork(cookieStore: cookieStore)
    let sourceHeaderA = config["sourceHeaderA"] as? String ?? "{}"
    let sourceHeaderB = config["sourceHeaderB"] as? String ?? "{}"
    func networkHeaders(sourceHeader: String, scope: String) async throws -> [String: String] {
        let response = try await network.fetch(
            urlString: cookieURL.absoluteString,
            headers: service.parseHeaders(sourceHeader),
            timeout: 5,
            retry: 0,
            cookieScope: scope)
        return executionResponseHeaders(response)
    }
    async let isolatedA = networkHeaders(sourceHeader: sourceHeaderA, scope: "scope-a")
    async let isolatedB = networkHeaders(sourceHeader: sourceHeaderB, scope: "scope-b")
    let (networkA, networkB) = try await (isolatedA, isolatedB)
    actual["sourceIsolation"] = [
        "\(networkA["x-source"] ?? "missing"):\(networkA["cookie"] ?? "missing")",
        "\(networkB["x-source"] ?? "missing"):\(networkB["cookie"] ?? "missing")"
    ].joined(separator: "|")

    let delayedURL = mockBase + "/echo-delay?ms=1500"
    actual["timeout"] = await executionNetworkOutcome(url: delayedURL, timeout: 1)
    let cancelTask = Task { await executionNetworkOutcome(url: delayedURL, timeout: 5) }
    try? await Task.sleep(nanoseconds: 120_000_000)
    cancelTask.cancel()
    actual["cancel"] = await cancelTask.value
    let syncCancelTask = Task.detached {
        executionSyncOutcome(url: delayedURL, timeout: 5)
    }
    try? await Task.sleep(nanoseconds: 120_000_000)
    syncCancelTask.cancel()
    actual["syncCancel"] = await syncCancelTask.value

    // 同一远程 jsLib URL 在不同书源下必须使用各自 Header 获取，不能跨源共享缓存。
    let caseID = UUID().uuidString
    let scriptURL = executionTemplate(config, "scriptURLTemplate", mockBase: mockBase)
        .replacingOccurrences(of: "__CASE__", with: caseID)
    let scriptKey = config["scriptLibraryKey"] as? String ?? "fixture"
    let libraryData = try JSONSerialization.data(withJSONObject: [scriptKey: scriptURL])
    let library = String(data: libraryData, encoding: .utf8) ?? "{}"
    let scriptSourceA = makeExecutionSource(
        name: "M23 Script A",
        url: "https://m23-script-a.example/\(caseID)",
        header: config["scriptHeaderA"] as? String ?? "{}",
        jsLib: library)
    let scriptSourceB = makeExecutionSource(
        name: "M23 Script B",
        url: "https://m23-script-b.example/\(caseID)",
        header: config["scriptHeaderB"] as? String ?? "{}",
        jsLib: library)
    let scriptMarker = "\(scriptKey)Marker()"
    let markerA = LegadoJavaScriptEngine.shared.evaluate(
        scriptMarker,
        result: "",
        context: LegadoRuleContext(source: scriptSourceA,
                                   baseURL: URL(string: scriptSourceA.sourceURL))).first ?? ""
    let markerB = LegadoJavaScriptEngine.shared.evaluate(
        scriptMarker,
        result: "",
        context: LegadoRuleContext(source: scriptSourceB,
                                   baseURL: URL(string: scriptSourceB.sourceURL))).first ?? ""
    actual["scriptIsolation"] = "\(markerA)|\(markerB)"

    compareResultChecks(report: report,
                        fixtureCase: fixtureCase,
                        actual: actual,
                        expectedValue: fixtureCase.expected["checks"])
}

func runExecutionPagination(fixtureCase: FixtureCase,
                                    root: URL,
                                    mockBase: String?,
                                    report: FixtureReport) async throws {
    guard let mockBase, !mockBase.isEmpty else {
        report.fail(sampleID: fixtureCase.id,
                    group: fixtureCase.group,
                    stage: fixtureCase.stage,
                    assertion: "mockServer",
                    error: "M21_MOCK_URL 未设置")
        return
    }
    let config = try executionConfig(fixtureCase, root: root)
    let rule = executionTemplate(config, "postPaginationRule", mockBase: mockBase)
    let service = BookSourceService()
    let sourceURL = "https://m23-pagination.example/\(UUID().uuidString)"
    let source = makeExecutionSource(
        name: "M23 Pagination",
        url: sourceURL,
        rules: [
            "ruleToc": [
                "chapterList": "a",
                "chapterName": "a@text"
            ],
            "ruleContent": [
                "content": "#content@text",
                "nextContentUrl": rule
            ]
        ])
    let pagedURL = URL(string: mockBase + "/paged")!
    let emptyDocument = HTMLDocument.parse("")
    let pageContext = LegadoRuleContext(source: source,
                                        baseURL: pagedURL,
                                        page: 2,
                                        stage: .toc)
    let generated = service.pageRequests(rule: rule,
                                         document: emptyDocument,
                                         context: pageContext,
                                         base: pagedURL,
                                         source: source,
                                         limit: 8)
    var actual: [String: String] = [
        "postPageCount": "\(generated.count)",
        "postBodies": generated.compactMap(\.body).joined(separator: "|")
    ]

    let fetchedBodies = ExecutionStringLog()
    let book = RemoteBook(sourceID: source.id,
                          name: "M23",
                          author: "",
                          kind: "",
                          intro: "",
                          coverURL: "",
                          bookURL: mockBase + "/book",
                          lastChapter: "")
    let tocOutcome = await service.paginateTableOfContents(
        seed: [],
        rule: rule,
        document: emptyDocument,
        json: nil,
        base: pagedURL,
        source: source,
        book: book,
        applyOrder: true,
        pageLimit: 8,
        pageRetries: 0,
        fetch: { spec, _ in
            fetchedBodies.values.append(spec.body ?? "")
            return TocFetchedPage(text: "<html></html>",
                                  finalURL: URL(string: spec.url) ?? pagedURL,
                                  statusCode: 200,
                                  json: nil)
        })
    actual["tocFetchedBodies"] = fetchedBodies.values.joined(separator: "|")
    actual["tocChapterCount"] = "\(tocOutcome.chapters.count)"

    let chapterSpec = LegadoRequestSpec(url: mockBase + "/paged",
                                        method: "POST",
                                        body: "page=1")
    let chapter = RemoteChapter(name: "第一章",
                                url: mockBase + "/paged",
                                requestSpec: chapterSpec)
    let novel = try await service.content(for: chapter, book: book, source: source)
    actual["contentText"] = novel.text

    let comicSource = makeExecutionSource(
        name: "M23 Comic Pagination",
        url: "https://m23-comic-pagination.example/\(UUID().uuidString)",
        rules: [
            "ruleContent": [
                "content": "#pics img@src",
                "nextContentUrl": executionTemplate(
                    config, "comicPaginationRule", mockBase: mockBase)
            ]
        ])
    let comicBook = RemoteBook(sourceID: comicSource.id,
                               name: "M23 Comic",
                               author: "",
                               kind: "",
                               intro: "",
                               coverURL: "",
                               bookURL: mockBase + "/comic-book",
                               lastChapter: "")
    let comicChapter = RemoteChapter(
        name: "第一话",
        url: mockBase + "/comic",
        requestSpec: LegadoRequestSpec(url: mockBase + "/comic",
                                       method: "POST",
                                       body: "page=1"))
    let comic = await ComicContentService(service: service)
        .content(for: comicChapter, book: comicBook, source: comicSource)
    let imagePaths = (comic.content?.imageURLs ?? []).map {
        URL(string: $0)?.path ?? $0
    }
    actual["comicImages"] = imagePaths.joined(separator: "|")
    actual["comicError"] = comic.error == nil ? "none" : "\(comic.error!)"

    compareResultChecks(report: report,
                        fixtureCase: fixtureCase,
                        actual: actual,
                        expectedValue: fixtureCase.expected["checks"])
}

