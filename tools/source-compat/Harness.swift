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
}

struct SourceReport: Codable {
    let sourceID: String
    let name: String
    let sourceURL: String
    let exploreKind: String
    let jsLibBytes: Int
    var stages: [StageResult]
}

@main
struct Harness {
    static let order = ["json", "categories", "books", "cover", "search", "detail", "toc", "content"]

    static func main() async {
        let args = CommandLine.arguments
        guard args.count >= 2 else {
            print("usage: harness <BookSources.json> [output.json]")
            exit(1)
        }
        let outputPath = args.count >= 3 ? args[2] : "/tmp/compat-out.json"
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: args[1])) else {
            print("cannot read \(args[1])")
            exit(1)
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let sources = try? decoder.decode([BookSource].self, from: data) else {
            print("cannot decode sources")
            exit(1)
        }
        print("loaded \(sources.count) sources")

        var reports: [SourceReport] = []
        for (index, source) in sources.enumerated() {
            print("[\(index + 1)/\(sources.count)] \(source.name)")
            let report = await diagnose(source)
            reports.append(report)
            print("    " + report.stages.map { "\($0.key)=\($0.status)" }.joined(separator: " "))
            if let encoded = try? JSONEncoder().encode(reports) {
                try? encoded.write(to: URL(fileURLWithPath: outputPath))
            }
        }
        print("done → \(outputPath)")
    }

    // MARK: - 单源检测

    static func diagnose(_ source: BookSource) async -> SourceReport {
        var stages: [StageResult] = []
        let raw = source.jsonObject
        let groups = ["ruleExplore", "ruleSearch", "ruleBookInfo", "ruleToc", "ruleContent"]
            .filter { (raw[$0] as? [String: Any])?.isEmpty == false }
        let jsLib = source.string("jsLib").utf8.count
        stages.append(StageResult(key: "json", title: "JSON 解析",
                                  status: raw.isEmpty ? "fail" : (groups.isEmpty ? "fail" : "pass"),
                                  detail: "规则组 \(groups.count)/5" + (jsLib > 0 ? " · jsLib \(jsLib)B" : ""),
                                  count: groups.count, milliseconds: 0,
                                  reason: raw.isEmpty ? "engine" : nil, quality: nil))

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
                                      reason: nil, quality: nil))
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
                    books = value
                    break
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
                                      reason: nil, quality: nil))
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
                                          reason: "engine", quality: nil))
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
                                      reason: nil, quality: nil))
        }

        if source.searchURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            stages.append(StageResult(key: "search", title: "搜索", status: "skip",
                                      detail: "未配置 searchUrl", count: 0, milliseconds: 0,
                                      reason: nil, quality: nil))
        } else if let outcome = searchOutcome {
            stages.append(result("search", "搜索", !hits.isEmpty,
                                 hits.isEmpty ? (outcome.error ?? "0 条结果")
                                    : "「\(searchQuery)」→ \(hits.count) 条，首条：\(hits.first!.name)",
                                 hits.count, outcome))
        } else {
            stages.append(StageResult(key: "search", title: "搜索", status: "skip",
                                      detail: "未执行搜索", count: 0, milliseconds: 0,
                                      reason: nil, quality: nil))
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

            if let chapter = chapters.first {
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
                                          reason: nil, quality: nil))
            }
        } else {
            for (key, title) in [("detail", "详情"), ("toc", "目录"), ("content", "正文")] {
                stages.append(StageResult(key: key, title: title, status: "skip",
                                          detail: "没有书籍可测", count: 0, milliseconds: 0,
                                          reason: nil, quality: nil))
            }
        }

        let ordered = order.compactMap { key in stages.first { $0.key == key } }
        return SourceReport(sourceID: source.id.uuidString, name: source.name,
                            sourceURL: source.sourceURL, exploreKind: exploreKind,
                            jsLibBytes: jsLib, stages: ordered)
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
            return Outcome(value: nil,
                           error: (error as? LocalizedError)?.errorDescription ?? error.localizedDescription,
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
        if let net = error as? BookSourceNetworkError {
            switch net {
            case .cancelled: return "cancelled"
            case .timeout: return "timeout"
            case .httpStatus(let code): return (code == 403 || code == 429) ? "blocked" : "site"
            case .emptyResponse, .decodingFailed: return "site"
            case .invalidURL: return "engine"
            case .transport(let message):
                let lower = message.lowercased()
                if lower.contains("certificate") || lower.contains("ssl") || lower.contains("tls") {
                    return "certificate"
                }
                return "network"
            }
        }
        if let service = error as? BookSourceServiceError {
            switch service {
            case .noExploreRule, .noSearchRule, .noContentRule, .unsupported, .webContextUnavailable:
                return "unsupported"
            case .emptyResult: return "engine"
            case .paidChapter: return "paid"
            case .rateLimited: return "rate_limited"
            case .loginRequired: return "login_required"
            case .ruleFailed(let message):
                let lower = message.lowercased()
                if lower.contains("超时") { return "timeout" }
                if lower.contains("http 4") { return "site" }
                if lower.contains("证书") { return "certificate" }
                if lower.contains("网络请求失败") { return "network" }
                return "engine"
            }
        }
        let text = error.localizedDescription.lowercased()
        if text.contains("超时") || text.contains("timed out") { return "timeout" }
        if text.contains("certificate") { return "certificate" }
        return "engine"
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
                    if box.claim() {
                        continuation.resume(throwing: BookSourceServiceError.ruleFailed(
                            (error as? LocalizedError)?.errorDescription ?? error.localizedDescription))
                    }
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
}
