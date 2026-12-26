import Foundation

/// 命令行兼容性检测：与 App 内 BookSourceDiagnostics 跑同一套引擎源码。
///
/// 为什么单独做一份：App 内的检测跑在模拟器里，同步 JS / 同步 HTTP 会把主线程和
/// 协作线程池占满，28 条书源经常整批卡死。命令行版本没有 UI 约束，3 分钟左右跑完，
/// 检测项、判定标准、归因与 App 内保持一致（同一份 BookSourceService）。
struct StageResult: Codable {
    let key: String
    let title: String
    var status: String   // pass / fail / skip
    var detail: String
    var count: Int
    var milliseconds: Int
    var reason: String?
    var quality: Int?
    var required: Bool = true
    var evidence: [String: String]? = nil
}

/// 书源的静态能力标记。只描述规则声明，不代表本次请求一定命中。
struct SourceCapabilities: Codable {
    let contentKind: String
    let contentKindEvidence: String
    let webContextRequired: Bool
    let webContextStages: [String]
    let comicImageRules: Bool
    let searchPagination: Bool
    let tocPagination: Bool
    let contentPagination: Bool
}

struct SourceReport: Codable {
    let schemaVersion: Int
    let kind: String
    let sourceID: String
    let sourceKey: String
    let name: String
    let sourceURL: String
    let declarationRevision: String
    let capturedAt: String
    let exploreKind: String
    let jsLibBytes: Int
    let capabilities: SourceCapabilities
    var stages: [StageResult]
}

struct SourceFixtureSummary: Codable {
    let pass: Int
    let fail: Int
    let skip: Int
}

struct SourceFixture: Codable {
    let schemaVersion: Int
    let kind: String
    let privacy: String
    let source: SourceReport
    let summary: SourceFixtureSummary
}

@main
struct Harness {
    static let order = ["json", "categories", "books", "cover", "search",
                        "searchPagination", "detail", "toc", "tocPagination",
                        "content", "contentPagination", "webContext", "comic"]

    static func main() async {
        let args = CommandLine.arguments
        guard args.count >= 2 else {
            print("usage: harness <BookSources.json> [output.json] [filter]")
            exit(1)
        }
        let outputPath = args.count >= 3 ? args[2] : "/tmp/compat-out.json"
        let filter = args.count >= 4 ? args[3] : ""
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: args[1])) else {
            print("cannot read \(args[1])")
            exit(1)
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let sources: [BookSource]
        do {
            sources = try loadSources(data: data)
        } catch {
            print("cannot decode sources: \(error.localizedDescription)")
            exit(1)
        }
        let selected = sources.filter { matchesFilter($0, filter: filter) }
        print("loaded \(sources.count) sources, selected \(selected.count)")
        if selected.isEmpty {
            print("no source matched filter: \(filter)")
            exit(2)
        }

        let fixtureDirectory = ProcessInfo.processInfo.environment["SOURCE_FIXTURE_DIR"]
        if let fixtureDirectory, !fixtureDirectory.isEmpty {
            try? FileManager.default.createDirectory(
                atPath: fixtureDirectory,
                withIntermediateDirectories: true)
        }

        var reports: [SourceReport] = []
        for (index, source) in selected.enumerated() {
            print("[\(index + 1)/\(selected.count)] \(source.name)")
            let report = await diagnose(source)
            reports.append(report)
            print("    " + report.stages.map { "\($0.key)=\($0.status)" }.joined(separator: " "))
            if let encoded = try? JSONEncoder().encode(reports) {
                try? encoded.write(to: URL(fileURLWithPath: outputPath))
            }
            if let fixtureDirectory, !fixtureDirectory.isEmpty {
                writeFixture(report, directory: fixtureDirectory)
            }
        }
        print("done → \(outputPath)")
    }

    // MARK: - 单源检测

    static func diagnose(_ source: BookSource) async -> SourceReport {
        var stages: [StageResult] = []
        let capabilities = sourceCapabilities(for: source)
        let raw = source.jsonObject
        let groups = ["ruleExplore", "ruleSearch", "ruleBookInfo", "ruleToc", "ruleContent"]
            .filter { (raw[$0] as? [String: Any])?.isEmpty == false }
        let jsLib = source.string("jsLib").utf8.count
        stages.append(StageResult(key: "json", title: "JSON 解析",
                                  status: raw.isEmpty ? "fail" : (groups.isEmpty ? "fail" : "pass"),
                                  detail: "规则组 \(groups.count)/5" + (jsLib > 0 ? " · jsLib \(jsLib)B" : ""),
                                  count: groups.count, milliseconds: 0,
                                  reason: raw.isEmpty ? "engine" : nil, quality: nil,
                                  evidence: ["groups": "\(groups.count)", "jsLibBytes": "\(jsLib)"]))

        let exploreRaw = source.exploreURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let exploreKind: String
        if LegadoExplore.isScript(exploreRaw) { exploreKind = "JS 脚本" }
        else if exploreRaw.hasPrefix("[") || exploreRaw.hasPrefix("{") { exploreKind = "JSON 数组" }
        else if exploreRaw.isEmpty { exploreKind = "无" }
        else { exploreKind = "行文本" }

        var categories: [BookSourceCategory] = []
        if exploreRaw.isEmpty {
            stages.append(StageResult(key: "categories", title: "分类获取", status: "skip",
                                      detail: "未配置 exploreUrl", count: 0, milliseconds: 0,
                                      reason: nil, quality: nil, required: false))
        } else {
            let outcome = await timed { await BookSourceService.shared.categoriesAsync(for: source) }
            categories = outcome.value ?? []
            stages.append(result("categories", "分类获取", !categories.isEmpty,
                                 categories.isEmpty ? "解析到 0 个分类（\(exploreKind)）"
                                    : "\(categories.count) 个分类，首个：\(categories.first!.name)",
                                 categories.count, outcome))
        }

        var books: [RemoteBook] = []
        // 与 App 内一致：首个分类若是「全部 / 首页」（空 URL），返回 0 本时继续试后面的分类。
        // 自定义布局书源（七猫等）的频道头分类 URL 是书源根，属于占位——优先测真实地址。
        let host = source.sourceURL
        let preferred = categories.filter { !$0.url.isEmpty && $0.url != host }
        let candidates = Array((preferred.isEmpty ? categories.filter { !$0.url.isEmpty } : preferred).prefix(3))
        if !candidates.isEmpty {
            var lastOutcome: Outcome<[RemoteBook]>?
            for category in candidates {
                let outcome = await timed {
                    try await BookSourceService.shared.books(in: category, source: source, page: 1, forceRefresh: true)
                }
                lastOutcome = outcome
                if let value = outcome.value, !value.isEmpty {
                    // 登录提示 / 收藏入口等占位条目没有真实书籍地址，不能用来验证详情与阅读链路。
                    let usable = value.filter {
                        !$0.bookURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    }
                    if !usable.isEmpty {
                        books = usable
                        break
                    }
                }
            }
            let outcome = lastOutcome ?? Outcome(value: [], error: nil, reason: nil, ms: 0)
            stages.append(result("books", "书籍列表", !books.isEmpty,
                                 books.isEmpty ? (outcome.error ?? "0 本")
                                    : "\(books.count) 本，首本：\(books.first!.name)",
                                 books.count, outcome))
        } else {
            stages.append(StageResult(key: "books", title: "书籍列表", status: "skip",
                                      detail: "没有可用分类", count: 0, milliseconds: 0,
                                      reason: nil, quality: nil, required: false))
        }

        // 搜索型书源（没有 exploreUrl）或发现页失败时，用搜索命中继续验证
        // 详情、目录和正文，避免整条阅读链路因为发现入口缺失而被跳过。
        var searchOutcome: Outcome<[RemoteBook]>?
        var hits: [RemoteBook] = []
        var searchQuery = ""
        if !source.searchURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let ruleKeyword = source.ruleDictionary("ruleSearch")["checkKeyWord"]?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let query = ruleKeyword.isEmpty
                ? searchKeyword(from: books.first?.name ?? "小说")
                : ruleKeyword
            searchQuery = query
            let outcome = await timed { try await BookSourceService.shared.search(keyword: query, source: source) }
            searchOutcome = outcome
            hits = outcome.value ?? []
            if books.isEmpty, let hit = hits.first {
                books = [hit]
            }
        }

        if let book = books.first {
            var coverURL = book.coverURL
            if coverURL.isEmpty,
               let detail = try? await BookSourceService.shared.detail(for: book, source: source) {
                coverURL = detail.coverURL
            }
            if coverURL.isEmpty {
                stages.append(StageResult(key: "cover", title: "封面加载", status: "fail",
                                          detail: "列表与详情均未返回封面地址", count: 0, milliseconds: 0,
                                          reason: "engine", quality: nil, required: false))
            } else {
                let referer = book.bookURL.isEmpty ? source.sourceURL : book.bookURL
                let outcome = await timed { try await checkCover(coverURL, source: source, referer: referer) }
                let bytes = outcome.value ?? 0
                stages.append(result("cover", "封面加载", bytes > 0,
                                     bytes > 0
                                        ? "\(coverURL.prefix(64)) · \(String(format: "%.0f", Double(bytes) / 1024))KB"
                                        : (outcome.error ?? "图片解码失败"),
                                     bytes, outcome))
            }
        } else {
            stages.append(StageResult(key: "cover", title: "封面加载", status: "skip",
                                      detail: "没有书籍可测", count: 0, milliseconds: 0,
                                      reason: nil, quality: nil, required: false))
        }

        if source.searchURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            stages.append(StageResult(key: "search", title: "搜索", status: "skip",
                                      detail: "未配置 searchUrl", count: 0, milliseconds: 0,
                                      reason: nil, quality: nil, required: false))
        } else if let outcome = searchOutcome {
            stages.append(result("search", "搜索", !hits.isEmpty,
                                 hits.isEmpty ? (outcome.error ?? "0 条结果")
                                    : "「\(searchQuery)」→ \(hits.count) 条，首条：\(hits.first!.name)",
                                 hits.count, outcome))
        } else {
            stages.append(StageResult(key: "search", title: "搜索", status: "skip",
                                      detail: "未执行搜索", count: 0, milliseconds: 0,
                                      reason: nil, quality: nil, required: false))
        }

        if capabilities.searchPagination,
           !source.searchURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            var paginationQuery = searchQuery
            var paginationHits = hits
            var outcome = await timed {
                try await BookSourceService.shared.search(keyword: paginationQuery,
                                                          source: source,
                                                          page: 2)
            }
            var page2 = outcome.value ?? []
            // 关键词太窄（书名全名 / checkKeyWord 只有一页结果）时第 2 页本来就为空，
            // 换一个常见字重试，避免把「结果只有一页」误判成分页规则失效。
            if page2.isEmpty {
                let fallbackKeyword = "的"
                let retryHits = (await timed {
                    try await BookSourceService.shared.search(keyword: fallbackKeyword,
                                                              source: source, page: 1)
                }).value ?? []
                if !retryHits.isEmpty {
                    let retryOutcome = await timed {
                        try await BookSourceService.shared.search(keyword: fallbackKeyword,
                                                                  source: source, page: 2)
                    }
                    if let retryPage2 = retryOutcome.value, !retryPage2.isEmpty {
                        paginationQuery = fallbackKeyword
                        paginationHits = retryHits
                        outcome = retryOutcome
                        page2 = retryPage2
                    }
                }
            }
            let page1IDs = Set(paginationHits.map(\.id))
            let distinct = page2.filter { !page1IDs.contains($0.id) }.count
            stages.append(result("searchPagination", "搜索分页",
                                 !page2.isEmpty,
                                 page2.isEmpty
                                    ? (outcome.error ?? "第 2 页 0 条")
                                    : "「\(paginationQuery)」第 2 页 \(page2.count) 条，新增 \(distinct) 条",
                                 page2.count, outcome))
        } else {
            stages.append(StageResult(key: "searchPagination", title: "搜索分页",
                                      status: "skip",
                                      detail: capabilities.searchPagination
                                        ? "未配置 searchUrl" : "未声明页码模板",
                                      count: 0, milliseconds: 0, reason: nil, quality: nil,
                                      required: false))
        }

        if let book = books.first {
            let outcome = await timed { try await BookSourceService.shared.detail(for: book, source: source) }
            let detail = outcome.value
            stages.append(result("detail", "详情", detail != nil,
                                 detail.map { "书名 \($0.name) · 作者 \($0.author.isEmpty ? "空" : $0.author) · 简介 \($0.intro.count) 字" }
                                    ?? (outcome.error ?? "详情为空"),
                                 detail?.intro.count ?? 0, outcome))

            let chapters = detail?.chapters ?? []
            let tocIssue = detail?.tocIssue
            let tocReasons: [TocIssue: String] = [
                .requestFailed: detail?.tocFailure.map(classify) ?? "network",
                .requestNotSent: "engine", .noRule: "engine",
                .emptyList: "engine", .fieldMapping: "engine",
                .parseFailed: "engine", .empty: "site"
            ]
            var tocStage = result("toc", "目录", !chapters.isEmpty,
                                  chapters.isEmpty
                                    ? "目录 0 章（\(tocIssue?.label ?? "原因未知")）"
                                    : "\(chapters.count) 章，首章：\(chapters.first!.name)",
                                  chapters.count, outcome)
            if chapters.isEmpty { tocStage.reason = tocReasons[tocIssue ?? .emptyList] ?? "engine" }
            stages.append(tocStage)

            if capabilities.tocPagination {
                if let pagination = detail?.tocPagination {
                    stages.append(StageResult(
                        key: "tocPagination", title: "目录分页", status: "pass",
                        detail: "共 \(pagination.totalPages) 页，追加 \(pagination.additionalPages) 页"
                            + (pagination.hasMore ? "（仍有后续页）" : ""),
                        count: pagination.totalPages, milliseconds: 0,
                        reason: nil, quality: nil,
                        evidence: ["stop": pagination.stop.rawValue,
                                   "failedPages": "\(pagination.failedPages.count)"]))
                } else {
                    stages.append(StageResult(key: "tocPagination", title: "目录分页",
                                              status: "skip",
                                              detail: "声明了 nextTocUrl，但本次目录未触发分页",
                                              count: 0, milliseconds: 0, reason: nil,
                                              quality: nil))
                }
            } else {
                stages.append(StageResult(key: "tocPagination", title: "目录分页",
                                          status: "skip", detail: "未声明 nextTocUrl",
                                          count: 0, milliseconds: 0, reason: nil, quality: nil,
                                          required: false))
            }

            if capabilities.contentKind == BookContentKind.comic.rawValue {
                stages.append(StageResult(key: "content", title: "正文", status: "skip",
                                          detail: "漫画源走图片链路，见 comic 检查",
                                          count: 0, milliseconds: 0, reason: nil, quality: nil,
                                          required: false))
            } else if WebContextRule.isWebContextRule(
                        source.ruleDictionary("ruleContent")["content"] ?? "") {
                // CLI 没有 WKWebView：这类正文只能在模拟器 / 真机验证，
                // 记为环境跳过，不能算解析失败。
                stages.append(StageResult(key: "content", title: "正文", status: "skip",
                                          detail: "正文规则是 @webjs:；CLI 无 WKWebView，需模拟器/真机验证",
                                          count: 0, milliseconds: 0, reason: "environment",
                                          quality: nil, required: false))
            } else if let chapter = chapters.first {
                let contentOutcome = await timed {
                    try await BookSourceService.shared.content(for: chapter, book: book, source: source)
                }
                let text = contentOutcome.value?.text ?? ""
                let quality = ContentQuality.evaluate(text, chapterTitle: chapter.name, bookTitle: book.name)
                let ok = !text.isEmpty && quality.verdict != .fail
                let detailText: String
                if text.isEmpty {
                    detailText = contentOutcome.error ?? "正文为空"
                } else {
                    detailText = "\(quality.characters) 字 / \(quality.paragraphs) 段 · 质量 \(quality.score) 分"
                        + (quality.issues.isEmpty ? "" : " · " + quality.summary)
                        + " · 开头：\(text.prefix(18))…"
                }
                var stage = result("content", "正文", ok, detailText, quality.characters, contentOutcome)
                stage.quality = quality.score
                stages.append(stage)
            } else {
                stages.append(StageResult(key: "content", title: "正文", status: "skip",
                                          detail: "没有章节可测", count: 0, milliseconds: 0,
                                          reason: nil, quality: nil, required: false))
            }

            if capabilities.contentPagination,
               capabilities.contentKind != BookContentKind.comic.rawValue,
               let chapter = chapters.first {
                let pagination = await checkContentPagination(chapter: chapter,
                                                              book: book,
                                                              source: source)
                stages.append(StageResult(key: "contentPagination", title: "正文分页",
                                          status: pagination.status,
                                          detail: pagination.detail,
                                          count: pagination.count,
                                          milliseconds: pagination.milliseconds,
                                          reason: pagination.reason, quality: nil))
            } else {
                stages.append(StageResult(key: "contentPagination", title: "正文分页",
                                          status: "skip",
                                          detail: capabilities.contentPagination
                                            ? "漫画源不适用" : "未声明 nextContentUrl",
                                          count: 0, milliseconds: 0, reason: nil, quality: nil,
                                          required: false))
            }

            if capabilities.contentKind == BookContentKind.comic.rawValue
                || capabilities.comicImageRules {
                if let chapter = chapters.first {
                    let comic = await ComicContentService(service: .shared)
                        .content(for: chapter, book: book, source: source)
                    let images = comic.content?.imageURLs ?? []
                    stages.append(StageResult(
                        key: "comic", title: "漫画图片",
                        status: images.isEmpty ? "fail" : "pass",
                        detail: images.isEmpty
                            ? (comic.error?.localizedDescription ?? "图片列表为空")
                            : "\(images.count) 张，首张：\(images.first!.prefix(64))",
                        count: images.count, milliseconds: 0,
                        reason: images.isEmpty ? "engine" : nil, quality: nil,
                        evidence: ["locked": "\(comic.content?.isLocked ?? false)"]))
                } else {
                    stages.append(StageResult(key: "comic", title: "漫画图片", status: "skip",
                                              detail: "没有章节可测", count: 0,
                                              milliseconds: 0, reason: nil, quality: nil,
                                              required: false))
                }
            } else {
                stages.append(StageResult(key: "comic", title: "漫画图片", status: "skip",
                                          detail: "未识别到漫画图片规则", count: 0,
                                          milliseconds: 0, reason: nil, quality: nil,
                                          required: false))
            }
        } else {
            for (key, title) in [("detail", "详情"), ("toc", "目录"), ("content", "正文")] {
                stages.append(StageResult(key: key, title: title, status: "skip",
                                          detail: "没有书籍可测", count: 0, milliseconds: 0,
                                          reason: nil, quality: nil, required: false))
            }
            for (key, title) in [("tocPagination", "目录分页"),
                                 ("contentPagination", "正文分页"),
                                 ("comic", "漫画图片")] {
                stages.append(StageResult(key: key, title: title, status: "skip",
                                          detail: "没有书籍可测", count: 0,
                                          milliseconds: 0, reason: nil, quality: nil,
                                          required: false))
            }
        }

        if capabilities.webContextRequired {
            stages.append(StageResult(
                key: "webContext", title: "WebContext",
                status: "skip",
                detail: "规则声明需要网页上下文；CLI 无 WKWebView，需模拟器/真机验证",
                count: capabilities.webContextStages.count, milliseconds: 0,
                reason: "environment", quality: nil,
                evidence: ["stages": capabilities.webContextStages.joined(separator: ",")]))
        } else {
            stages.append(StageResult(key: "webContext", title: "WebContext",
                                      status: "pass", detail: "规则未声明 @webjs",
                                      count: 0, milliseconds: 0, reason: nil, quality: nil,
                                      required: false))
        }

        let ordered = order.compactMap { key in
            stages.first { $0.key == key }.map(sanitized)
        }
        return SourceReport(schemaVersion: 1,
                            kind: "source-compat-report",
                            sourceID: source.id.uuidString,
                            sourceKey: sourceKey(for: source),
                            name: source.name,
                            sourceURL: sanitizedURL(source.sourceURL),
                            declarationRevision: BookSourceDeclaration(source).revision.value,
                            capturedAt: ISO8601DateFormatter().string(from: Date()),
                            exploreKind: exploreKind,
                            jsLibBytes: jsLib,
                            capabilities: capabilities,
                            stages: ordered)
    }

    /// 阶段文本里的本地 Mock 端口统一归一化，保证 Fixture 跨运行可比。
    static func sanitized(_ stage: StageResult) -> StageResult {
        var copy = stage
        copy.detail = sanitizedDetail(stage.detail)
        if let evidence = stage.evidence {
            copy.evidence = evidence.mapValues(sanitizedDetail)
        }
        return copy
    }

    // MARK: - 工具

    struct Outcome<T> {
        var value: T?
        var error: String?
        var reason: String?
        var ms: Int
    }

    static func timed<T>(_ operation: @escaping () async throws -> T) async -> Outcome<T> {
        let start = Date()
        do {
            let value = try await withTimeout(20, operation)
            return Outcome(value: value, error: nil, reason: nil,
                           ms: Int(Date().timeIntervalSince(start) * 1000))
        } catch {
            let message: String
            if let network = error as? BookSourceNetworkError,
               network.httpFailure != nil {
                message = network.diagnosticDescription
            } else {
                message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            }
            return Outcome(value: nil,
                           error: message,
                           reason: classify(error),
                           ms: Int(Date().timeIntervalSince(start) * 1000))
        }
    }

    static func result<T>(_ key: String, _ title: String, _ ok: Bool,
                          _ detail: String, _ count: Int, _ outcome: Outcome<T>) -> StageResult {
        StageResult(key: key, title: title, status: ok ? "pass" : "fail",
                    detail: detail, count: count, milliseconds: outcome.ms,
                    reason: ok ? nil : (outcome.reason ?? "engine"), quality: nil)
    }

    /// 与 App 内 BookSourceDiagnostics.classify 保持一致的归因规则。
    static func classify(_ error: Error) -> String {
        BookSourceFailureAttribution.classify(error)
    }

    static func withTimeout<T>(_ seconds: TimeInterval,
                               _ operation: @escaping () async throws -> T) async throws -> T {
        let box = Box()
        return try await withCheckedThrowingContinuation { continuation in
            Task {
                do {
                    let value = try await operation()
                    if box.claim() { continuation.resume(returning: value) }
                } catch {
                    if box.claim() { continuation.resume(throwing: error) }
                }
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + seconds) {
                if box.claim() {
                    continuation.resume(throwing: BookSourceServiceError.ruleFailed("超时 \(Int(seconds))s"))
                }
            }
        }
    }

    final class Box: @unchecked Sendable {
        private let lock = NSLock()
        private var used = false
        func claim() -> Bool {
            lock.lock(); defer { lock.unlock() }
            if used { return false }
            used = true
            return true
        }
    }

    static func searchKeyword(from name: String) -> String {
        var text = name
        if let range = text.range(of: "\\s*[（(\\[【][^）)\\]】]*[）)\\]】]\\s*$", options: .regularExpression) {
            text = String(text[..<range.lowerBound])
        }
        text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.count > 12 { text = String(text.prefix(12)) }
        return text.isEmpty ? name : text
    }

    /// 与 App 内 BookSourceImageLoader 相同的判定思路：带书源上下文取图，
    /// 先看 HTTP 状态，再按文件头判断是不是真的图片（HTML 反盗链会被识别出来）。
    static func checkCover(_ urlString: String, source: BookSource, referer: String) async throws -> Int {
        var headers = BookSourceService.shared.resolvedHeaders(for: source)
        if headers.keys.first(where: { $0.lowercased() == "user-agent" }) == nil {
            headers["User-Agent"] = "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1"
        }
        let response = try await BookSourceNetwork.shared.fetch(urlString: urlString,
                                                                headers: headers,
                                                                referer: referer)
        guard response.statusCode < 400 else {
            throw BookSourceServiceError.ruleFailed("HTTP \(response.statusCode)")
        }
        guard isImage(response.data) else {
            let head = String(data: response.data.prefix(40), encoding: .utf8) ?? ""
            if head.lowercased().contains("<html") || head.lowercased().contains("<!doctype") {
                throw BookSourceServiceError.ruleFailed("返回内容不是图片（反盗链页面）")
            }
            throw BookSourceServiceError.ruleFailed("返回内容不是图片（\(response.data.count)B）")
        }
        return response.data.count
    }

    static func isImage(_ data: Data) -> Bool {
        guard data.count > 12 else { return false }
        let bytes = [UInt8](data.prefix(12))
        if bytes[0] == 0xFF, bytes[1] == 0xD8 { return true }                       // JPEG
        if bytes[0] == 0x89, bytes[1] == 0x50, bytes[2] == 0x4E, bytes[3] == 0x47 { return true } // PNG
        if bytes[0] == 0x47, bytes[1] == 0x49, bytes[2] == 0x46 { return true }      // GIF
        if bytes[0] == 0x42, bytes[1] == 0x4D { return true }                        // BMP
        if bytes[0] == 0x52, bytes[1] == 0x49, bytes[2] == 0x46, bytes[3] == 0x46,
           bytes[8] == 0x57, bytes[9] == 0x45, bytes[10] == 0x42, bytes[11] == 0x50 { return true } // WEBP
        return false
    }

    // MARK: - 能力声明与 Fixture

    /// 同时接受 App 导出的 `[BookSource]` 与阅读 3.0 原始书源 JSON。
    ///
    /// 原始 JSON 没有 `rawJSON` 包装字段，必须先走生产 `BookSourceParser` 与
    /// `BookSourceImporter` 的同一套字段映射，不能在这里另写解析。
    static func loadSources(data: Data) throws -> [BookSource] {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        if let stored = try? decoder.decode([BookSource].self, from: data) {
            return stored
        }
        let preview = try BookSourceParser.parse(data: data, origin: "fixture")
        let imported = preview.sources.filter(\.isUsable).map { parsed in
            // 身份必须跨进程稳定：UUID 随机、导入时间取当前时刻都会让每次运行
            // 得到不同的 `declarationRevision` 和 `sourceID`，Fixture 永远在抖。
            let identity = "\(parsed.name)\u{1f}\(parsed.sourceURL)"
            return BookSource(id: stableUUID(identity),
                       name: parsed.name,
                       group: parsed.group,
                       sourceURL: parsed.sourceURL,
                       type: parsed.type,
                       enabled: parsed.enabled,
                       enabledExplore: parsed.enabled,
                       exploreURL: field(parsed.rawJSON, "exploreUrl"),
                       searchURL: field(parsed.rawJSON, "searchUrl"),
                       header: field(parsed.rawJSON, "header"),
                       comment: field(parsed.rawJSON, "bookSourceComment"),
                       weight: BookSourceWeightRules.nativeWeight(inJSON: parsed.rawJSON) ?? 0,
                       lastUpdateTime: 0,
                       importedAt: Date(timeIntervalSince1970: 0),
                       collectionName: nil,
                       rawJSON: parsed.rawJSON)
        }
        guard !imported.isEmpty else { throw BookSourceImportError.noValidSource }
        return imported
    }

    /// 由文本指纹派生 UUID（FNV-1a 128 位），只用于 CLI Fixture 的稳定身份。
    static func stableUUID(_ text: String) -> UUID {
        let bytes = Array(text.utf8)
        var hash = [UInt8](repeating: 0, count: 16)
        let seeds: [UInt64] = [14_695_981_039_346_656_037, 10_995_116_282_111,
                               1_099_511_628_211, 14_695_981_039]
        for (slot, seed) in seeds.enumerated() {
            var value = seed
            for (index, byte) in bytes.enumerated() {
                value ^= UInt64(byte) &+ UInt64(index & 0xff)
                value &*= 1_099_511_628_211
            }
            for offset in 0..<4 {
                hash[slot * 4 + offset] = UInt8((value >> (8 * UInt64(offset))) & 0xff)
            }
        }
        // 置为 RFC 4122 v4 形态，避免被当成非法 UUID 字符串。
        hash[6] = (hash[6] & 0x0f) | 0x40
        hash[8] = (hash[8] & 0x3f) | 0x80
        let uuid = uuid_t(hash[0], hash[1], hash[2], hash[3], hash[4], hash[5], hash[6], hash[7],
                          hash[8], hash[9], hash[10], hash[11], hash[12], hash[13], hash[14], hash[15])
        return UUID(uuid: uuid)
    }

    private static func field(_ data: Data, _ key: String) -> String {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return ""
        }
        if let text = object[key] as? String { return text }
        if let number = object[key] as? NSNumber { return number.stringValue }
        return ""
    }

    static func sourceCapabilities(for source: BookSource) -> SourceCapabilities {
        let kind = BookContentKindDetector.detectCached(source)
        let rules = ["ruleExplore", "ruleSearch", "ruleBookInfo", "ruleToc", "ruleContent"]
        var webStages: [String] = []
        for family in rules {
            let dictionary = source.ruleDictionary(family)
            if dictionary.values.contains(where: { WebContextRule.containsWebContext($0) }) {
                webStages.append(family)
            }
        }
        if WebContextRule.isWebContextRule(source.searchURL) {
            webStages.append("searchUrl")
        }
        if WebContextRule.isWebContextRule(source.exploreURL) {
            webStages.append("exploreUrl")
        }
        let search = source.ruleDictionary("ruleSearch")
        let toc = source.ruleDictionary("ruleToc")
        let content = source.ruleDictionary("ruleContent")
        return SourceCapabilities(
            contentKind: kind.kind.rawValue,
            contentKindEvidence: kind.evidence.rawValue,
            webContextRequired: !webStages.isEmpty,
            webContextStages: webStages,
            comicImageRules: !(content["imageList"] ?? "").isEmpty
                || !(content["imageUrl"] ?? "").isEmpty,
            searchPagination: source.searchURL.contains("{{page}}")
                || source.searchURL.contains("{{ page }}")
                // JS 页码表达式：`{{20*(page-1)}}`、`{{page == 1 ? ...}}` 等。
                || source.searchURL.range(of: #"\{\{[^}]*\bpage\b[^}]*\}\}"#,
                                          options: .regularExpression) != nil
                || !(search["nextPage"] ?? "").isEmpty,
            tocPagination: !(toc["nextTocUrl"] ?? "").isEmpty,
            contentPagination: !(content["nextContentUrl"] ?? "").isEmpty)
    }

    static func checkContentPagination(chapter: RemoteChapter,
                                       book: RemoteBook,
                                       source: BookSource) async -> StageResult {
        let started = Date()
        let rules = BookSourceService.shared.resolvedRuleConfiguration(
            family: "ruleContent",
            source: source,
            stage: .content,
            taskID: UUID(),
            requestURL: chapter.url,
            requestContextKey: "chapter:\(chapter.id)")
        guard let rule = rules["nextContentUrl"], !rule.isEmpty else {
            return StageResult(key: "contentPagination", title: "正文分页", status: "skip",
                               detail: "未声明 nextContentUrl", count: 0,
                               milliseconds: 0, reason: nil, quality: nil,
                               required: false)
        }
        guard let spec = BookSourceService.shared.prepareRequest(
                chapter.url, source: source, base: chapter.requestSpec) else {
            return StageResult(key: "contentPagination", title: "正文分页", status: "fail",
                               detail: "章节地址无法解析", count: 0,
                               milliseconds: 0, reason: "engine", quality: nil)
        }
        do {
            let response = try await BookSourceNetwork.shared.fetch(
                urlString: spec.url,
                method: spec.method,
                body: spec.body,
                headers: BookSourceService.shared.resolvedHeaders(for: source),
                charset: spec.charset ?? source.string("charset"),
                referer: book.bookURL.isEmpty ? source.sourceURL : book.bookURL,
                timeout: BookSourceRuntime.shared.contentTimeout)
            let document = HTMLDocument.parse(response.text)
            let context = LegadoRuleContext(source: source,
                                            baseURL: response.finalURL,
                                            book: ["name": book.name,
                                                   "author": book.author,
                                                   "bookUrl": book.bookURL],
                                            chapter: ["title": chapter.name,
                                                      "url": chapter.url],
                                            page: 2,
                                            stage: .content,
                                            taskID: UUID(),
                                            requestContextKey: "chapter:\(chapter.id)")
            let queue = BookSourceService.shared.pageRequests(
                rule: rule,
                document: document,
                context: context,
                base: response.finalURL,
                source: source,
                limit: 8,
                responseText: response.text)
            let ms = Int(Date().timeIntervalSince(started) * 1000)
            return StageResult(
                key: "contentPagination", title: "正文分页",
                status: queue.isEmpty ? "fail" : "pass",
                detail: queue.isEmpty
                    ? "正文页已取到，但 nextContentUrl 没有生成后续请求"
                    : "生成 \(queue.count) 个后续请求，首个：\(queue[0].url.prefix(80))",
                count: queue.count, milliseconds: ms,
                reason: queue.isEmpty ? "engine" : nil, quality: nil,
                evidence: ["method": queue.first?.method ?? "GET"])
        } catch {
            let ms = Int(Date().timeIntervalSince(started) * 1000)
            return StageResult(key: "contentPagination", title: "正文分页", status: "fail",
                               detail: (error as? LocalizedError)?.errorDescription
                                    ?? error.localizedDescription,
                               count: 0, milliseconds: ms,
                               reason: classify(error), quality: nil)
        }
    }

    static func matchesFilter(_ source: BookSource, filter: String) -> Bool {
        let needle = filter.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else { return true }
        return source.name.localizedCaseInsensitiveContains(needle)
            || source.sourceURL.localizedCaseInsensitiveContains(needle)
            || sourceKey(for: source).localizedCaseInsensitiveContains(needle)
    }

    /// Fixture 文件键：主机名 + 书源名，保证同一主机下的多个书源不会互相覆盖。
    ///
    /// 本地 Mock 服务每次启动都换端口，端口不能进键，否则每次生成都是新文件。
    /// 没有主机名时退回声明指纹，至少保证同名书源仍然可区分。
    static func sourceKey(for source: BookSource) -> String {
        let namePart = slug(source.name)
        guard let host = URL(string: source.sourceURL)?.host, !host.isEmpty else {
            let fingerprint = BookSourceDeclaration(source).revision.value
                .replacingOccurrences(of: "decl-", with: "")
            return "source-\(fingerprint.prefix(12))"
        }
        let lowered = host.lowercased()
        if lowered == "127.0.0.1" || lowered == "localhost" || lowered == "::1" {
            return namePart
        }
        let safeHost = slug(lowered)
        return "\(safeHost)-\(namePart)"
    }

    /// 文件系统安全的短标识：保留字母（含中文）与数字，其余折叠成单个 `-`。
    static func slug(_ text: String) -> String {
        var output = ""
        var pendingDash = false
        for scalar in text.lowercased().unicodeScalars {
            let isWord = CharacterSet.alphanumerics.contains(scalar)
                || scalar == "_" || scalar == "." || scalar == "-"
            if isWord {
                if pendingDash, !output.isEmpty { output.append("-") }
                pendingDash = false
                output.unicodeScalars.append(scalar)
            } else {
                pendingDash = true
            }
        }
        let trimmed = output.trimmingCharacters(in: CharacterSet(charactersIn: "-."))
        return trimmed.isEmpty ? "source" : String(trimmed.prefix(60))
    }

    /// Fixture 中只保存脱敏地址：移除 query，避免把 token / 登录参数写进 Git。
    ///
    /// 本地 Mock 端口每次运行都不同，必须归一化成 `:0`，否则 Fixture 永远在抖。
    static func sanitizedURL(_ raw: String) -> String {
        guard var components = URLComponents(string: raw) else { return raw }
        components.query = nil
        components.fragment = nil
        components.user = nil
        components.password = nil
        if isLoopback(components.host) { components.port = 0 }
        return components.string ?? raw
    }

    static func isLoopback(_ host: String?) -> Bool {
        guard let host = host?.lowercased() else { return false }
        return host == "127.0.0.1" || host == "localhost" || host == "::1"
    }

    /// 诊断文本里可能带完整地址（封面、图片首张），同样要把 Mock 端口抹平。
    static func sanitizedDetail(_ text: String) -> String {
        guard text.contains("127.0.0.1:") || text.contains("localhost:") else { return text }
        return text
            .replacingOccurrences(of: "http://127.0.0.1:\\d+",
                                  with: "http://127.0.0.1:0",
                                  options: .regularExpression)
            .replacingOccurrences(of: "http://localhost:\\d+",
                                  with: "http://127.0.0.1:0",
                                  options: .regularExpression)
    }

    static func writeFixture(_ report: SourceReport, directory: String) {
        let summary = SourceFixtureSummary(
            pass: report.stages.filter { $0.status == "pass" }.count,
            fail: report.stages.filter { $0.status == "fail" }.count,
            skip: report.stages.filter { $0.status == "skip" }.count)
        let fixture = SourceFixture(
            schemaVersion: 1,
            kind: "source-compat-fixture",
            privacy: "仅保存脱敏地址与解析结果；不保存 Cookie、Token、请求头原文或正文全文",
            source: report,
            summary: summary)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(fixture) else { return }
        let path = URL(fileURLWithPath: directory, isDirectory: true)
            .appendingPathComponent("\(report.sourceKey).json")
        try? data.write(to: path, options: .atomic)
    }
}
