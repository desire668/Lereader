import Foundation
import UIKit

// 报告结构（DiagnosticStage / SourceDiagnosticReport）定义在
// BookSourceDiagnosticReport.swift：它们被批量汇总与离线测试共用，不能依赖 UIKit。

/// 书源兼容性检测器。
///
/// 对每个书源真实跑完整链路：JSON → 分类 → 列表 → 封面 → 搜索 → 详情 → 目录 → 正文。
/// 每一步单独计时、单独记错，避免把「请求失败 / 规则不匹配 / JS 异常」混成同一个空结果。
@MainActor
final class BookSourceDiagnostics: ObservableObject {
    static let shared = BookSourceDiagnostics()

    enum StageKey: String, CaseIterable {
        case json, categories, books, cover, search, detail, toc, content

        var title: String {
            switch self {
            case .json: return "JSON 解析"
            case .categories: return "分类获取"
            case .books: return "书籍列表"
            case .cover: return "封面加载"
            case .search: return "搜索"
            case .detail: return "详情"
            case .toc: return "目录"
            case .content: return "正文"
            }
        }
    }

    @Published private(set) var isRunning = false
    @Published private(set) var finished = 0
    @Published private(set) var total = 0
    @Published private(set) var reports: [SourceDiagnosticReport] = []
    @Published private(set) var currentName = ""
    /// 用户主动取消标记。检测批次之间检查，已开始的批次会跑完当前一批。
    @Published private(set) var isCancelled = false

    /// 取消整轮检测。单个书源失败不会中断批次，这里是显式的用户取消。
    func cancelRun() {
        guard isRunning else { return }
        isCancelled = true
    }

    /// 单步超时。网络慢的站点不应拖垮整轮检测。
    nonisolated private static let stageTimeout: TimeInterval = 12
    /// 同时检测的书源数量（每个书源内部仍是串行，避免对同一站点并发打太多请求）。
    private let sourceConcurrency = 4

    func run(sources: [BookSource], keyword: String? = nil) async {
        guard !isRunning else { return }
        isRunning = true
        isCancelled = false
        finished = 0
        reports = []
        total = sources.count
        let keyword = keyword?.trimmingCharacters(in: .whitespacesAndNewlines)
        // 类型判定统一走 BookSourceContentKindStore（手动覆盖 → 声明 → 规则）。
        let kinds = Dictionary(uniqueKeysWithValues: sources.map {
            ($0.id, BookSourceContentKindStore.shared.kind(of: $0))
        })

        var index = 0
        while index < sources.count {
            if isCancelled { break }
            let slice = Array(sources[index..<min(index + sourceConcurrency, sources.count)])
            currentName = slice.map(\.name).joined(separator: "、")

            // 每条书源跑在独立的非结构化任务里，只用轮询等待：
            // 结构化并发在退出时会等所有子任务，一旦某条规则卡死整轮就永远收不回来。
            let box = ReportBox()
            let tasks = slice.map { source in
                Task.detached(priority: .userInitiated) {
                    let report = await Self.diagnose(source: source,
                                                     keyword: keyword,
                                                     kind: kinds[source.id] ?? .novel)
                    box.store(report)
                }
            }
            let deadline = Date().addingTimeInterval(150)
            while box.count < tasks.count && Date() < deadline {
                try? await Task.sleep(nanoseconds: 400_000_000)
            }
            tasks.forEach { $0.cancel() }
            let done = box.snapshot()
            reports.append(contentsOf: done.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending })
            // 超时未返回的书源补一条说明，避免报告里凭空少一条。
            for source in slice where !done.contains(where: { $0.sourceID == source.id.uuidString }) {
                let report = timeoutReport(for: source)
                reports.append(report)
                BookSourceHealthProbe.record(report: report, for: source)
            }
            finished += slice.count
            index += sourceConcurrency
            exportFiles()
        }
        reports.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        isRunning = false
        currentName = ""
        exportFiles()
    }

    /// 取消后未检测的书源没有报告，界面据此区分「已检完」与「被取消」。
    var unfinishedCount: Int {
        guard isCancelled || isRunning else { return 0 }
        return max(total - reports.count, 0)
    }

    private func timeoutReport(for source: BookSource) -> SourceDiagnosticReport {
        let stages = StageKey.allCases.map { key in
            DiagnosticStage(key: key.rawValue, title: key.title, status: .fail,
                            detail: "整条链路超时未返回（>150s）", count: 0, milliseconds: 0,
                            reason: "timeout")
        }
        return SourceDiagnosticReport(sourceID: source.id.uuidString,
                                      name: source.name,
                                      sourceURL: source.sourceURL,
                                      exploreKind: "—",
                                      jsLibBytes: source.string("jsLib").utf8.count,
                                      stages: stages)
    }

    // MARK: - 单源检测

    /// 单源全链路检测入口：详情页「重新检测」与批量检测共用。
    nonisolated static func diagnoseSingle(source: BookSource,
                                           kind: BookContentKind,
                                           keyword: String? = nil) async -> SourceDiagnosticReport {
        await diagnose(source: source, keyword: keyword, kind: kind)
    }

    nonisolated private static func diagnose(source: BookSource,
                                             keyword: String?,
                                             kind: BookContentKind) async -> SourceDiagnosticReport {
        var stages: [DiagnosticStage] = []

        // 1) JSON 解析
        let raw = source.jsonObject
        let ruleGroups = ["ruleExplore", "ruleSearch", "ruleBookInfo", "ruleToc", "ruleContent"]
            .filter { (raw[$0] as? [String: Any])?.isEmpty == false }
        let jsLibBytes = source.string("jsLib").utf8.count
        if raw.isEmpty {
            stages.append(.init(key: "json", title: StageKey.json.title, status: .fail,
                                detail: "原始 JSON 无法解析", count: 0, milliseconds: 0))
        } else {
            let detail = "规则组 \(ruleGroups.count)/5" + (jsLibBytes > 0 ? " · jsLib \(jsLibBytes) B" : "")
            stages.append(.init(key: "json", title: StageKey.json.title,
                                status: ruleGroups.isEmpty ? .fail : .pass,
                                detail: detail, count: ruleGroups.count, milliseconds: 0))
        }

        // 2) 分类
        let exploreRaw = source.exploreURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let exploreKind: String
        if LegadoExplore.isScript(exploreRaw) {
            exploreKind = "JS 脚本"
        } else if exploreRaw.hasPrefix("[") || exploreRaw.hasPrefix("{") {
            exploreKind = "JSON 数组"
        } else if exploreRaw.isEmpty {
            exploreKind = "无"
        } else {
            exploreKind = "行文本"
        }

        var categories: [BookSourceCategory] = []
        if exploreRaw.isEmpty {
            stages.append(.init(key: "categories", title: StageKey.categories.title, status: .skip,
                                detail: "未配置 exploreUrl", count: 0, milliseconds: 0))
        } else {
            let outcome = await Self.timed {
                await Self.service.categoriesAsync(for: source)
            }
            categories = outcome.value ?? []
            stages.append(Self.stage(key: .categories,
                                ok: !categories.isEmpty,
                                detail: categories.isEmpty
                                    ? "解析到 0 个分类（\(exploreKind)）"
                                    : "\(categories.count) 个分类，首个：\(categories.first?.name ?? "")",
                                count: categories.count,
                                ms: outcome.ms,
                                reason: Self.classify(outcome.error)))
        }

        // 3) 书籍列表
        var books: [RemoteBook] = []
        // 分类的「全部 / 首页」项常常是空 URL，落到书源首页后没有列表节点。
        // 检测时按顺序最多试 3 个真实分类，避免把「首个分类是首页」误判成书源不可用。
        let candidates = categories.filter(\.isRequestable).prefix(3)
        if !candidates.isEmpty {
            var lastOutcome: Outcome<[RemoteBook]>?
            for category in candidates {
                let outcome = await Self.timed {
                    try await Self.service.books(in: category, source: source, page: 1, forceRefresh: true)
                }
                lastOutcome = outcome
                if let value = outcome.value, !value.isEmpty {
                    books = value
                    break
                }
            }
            let outcome = lastOutcome ?? Outcome(value: [], error: nil, ms: 0)
            stages.append(Self.stage(key: .books,
                                ok: !books.isEmpty,
                                detail: books.isEmpty
                                    ? Self.errorText(outcome.error, fallback: "0 本")
                                    : "\(books.count) 本，首本：\(books.first?.name ?? "")",
                                count: books.count,
                                ms: outcome.ms,
                                reason: Self.classify(outcome.error)))
        } else {
            stages.append(.init(key: "books", title: StageKey.books.title, status: .skip,
                                detail: "没有可用分类", count: 0, milliseconds: 0))
        }

        // 4) 封面
        if let book = books.first {
            if book.coverURL.isEmpty {
                stages.append(.init(key: "cover", title: StageKey.cover.title, status: .fail,
                                    detail: "列表未返回封面地址", count: 0, milliseconds: 0))
            } else {
                let url = book.coverURL
                let referer = book.bookURL.isEmpty ? source.sourceURL : book.bookURL
                let outcome = await Self.timed {
                    await BookSourceImageLoader.shared.load(urlString: url,
                                                            sourceID: source.id,
                                                            referer: referer,
                                                            useCache: false)
                }
                let result = outcome.value
                let size = result?.bytes ?? 0
                let ok = (result?.image != nil)
                stages.append(Self.stage(key: .cover,
                                    ok: ok,
                                    detail: ok
                                        ? "\(url.prefix(56)) · \(size / 1024) KB"
                                        : (result?.failure?.rawValue ?? outcome.error?.localizedDescription ?? "图片解码失败"),
                                    count: size,
                                    ms: outcome.ms,
                                    reason: ok ? nil : Self.coverReason(result?.failure)))
            }
        } else {
            stages.append(.init(key: "cover", title: StageKey.cover.title, status: .skip,
                                detail: "没有书籍可测", count: 0, milliseconds: 0))
        }

        // 5) 搜索（用列表里第一本书的书名作为关键词，保证是真实可命中的查询）
        if source.searchURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            stages.append(.init(key: "search", title: StageKey.search.title, status: .skip,
                                detail: "未配置 searchUrl", count: 0, milliseconds: 0))
        } else {
            // 列表里的书名常带「(1-175)」「[精校]」这类后缀，直接用整串搜索会命中 0 条，
            // 检测时先去掉括号后缀并截断，才是在模拟真实用户的搜索行为。
            let rawQuery = keyword ?? books.first?.name ?? "小说"
            let query = Self.searchKeyword(from: rawQuery)
            let outcome = await Self.timed {
                try await Self.service.search(keyword: query, source: source)
            }
            let hits = outcome.value ?? []
            stages.append(Self.stage(key: .search,
                                ok: !hits.isEmpty,
                                detail: hits.isEmpty
                                    ? Self.errorText(outcome.error, fallback: "0 条结果")
                                    : "关键词「\(query)」→ \(hits.count) 条，首条：\(hits.first?.name ?? "")",
                                count: hits.count,
                                ms: outcome.ms,
                                reason: Self.classify(outcome.error)))
        }

        // 6) 详情 / 7) 目录 / 8) 正文
        if let book = books.first {
            let detailOutcome = await Self.timed {
                try await Self.service.detail(for: book, source: source, contentKind: kind)
            }
            let detail = detailOutcome.value
            stages.append(Self.stage(key: .detail,
                                ok: detail != nil,
                                detail: detail.map {
                                    "书名 \($0.name) · 作者 \($0.author.isEmpty ? "空" : $0.author) · 简介 \($0.intro.count) 字"
                                } ?? Self.errorText(detailOutcome.error, fallback: "详情为空"),
                                count: detail?.intro.count ?? 0,
                                ms: detailOutcome.ms,
                                reason: Self.classify(detailOutcome.error)))

            let chapters = detail?.chapters ?? []
            let tocIssue = detail?.tocIssue
            stages.append(Self.stage(key: .toc,
                                ok: !chapters.isEmpty,
                                detail: chapters.isEmpty
                                    ? "目录 0 章（\(tocIssue?.label ?? "原因未知")）"
                                    : "\(chapters.count) 章，首章：\(chapters.first?.name ?? "")",
                                count: chapters.count,
                                ms: detailOutcome.ms,
                                reason: chapters.isEmpty
                                    ? (detail?.tocFailure.map(Self.classify) ?? Self.tocReason(tocIssue))
                                    : nil))

            if let chapter = chapters.first {
                if kind == .comic {
                    // 漫画正文是图片列表，走漫画链路并记 comicContent，而不是小说 content。
                    let started = Date()
                    let result = await ComicContentService().content(for: chapter,
                                                                     book: book,
                                                                     source: source)
                    let ms = Int(Date().timeIntervalSince(started) * 1000)
                    let images = result.content?.imageURLs ?? []
                    let locked = result.content?.isLocked == true
                    let ok = !images.isEmpty || locked
                    let detail: String
                    if let error = result.error {
                        detail = error.errorDescription ?? "未取到图片"
                    } else if locked {
                        detail = result.content?.lockedNotice ?? "受限章节"
                    } else {
                        detail = "\(images.count) 张图片，首张：\(images.first ?? "")"
                    }
                    stages.append(Self.stage(key: .content,
                                             ok: ok,
                                             detail: detail,
                                             count: images.count,
                                             ms: ms,
                                             reason: ok ? nil : Self.comicContentReason(result.error)))
                } else {
                    let contentOutcome = await Self.timed {
                        try await Self.service.content(for: chapter, book: book, source: source)
                    }
                    let text = contentOutcome.value?.text ?? ""
                    let quality = ContentQuality.evaluate(text, chapterTitle: chapter.name, bookTitle: book.name)
                    // 只看字数的老标准会让「上一章 / 目录 / 下一页」这类导航块蒙混过关，
                    // 这里要求质量分至少达到 warning 下限，并把具体问题写进报告。
                    let ok = !text.isEmpty && quality.verdict != .fail
                    let detail: String
                    if text.isEmpty {
                        detail = Self.errorText(contentOutcome.error, fallback: "正文为空")
                    } else {
                        detail = "\(quality.characters) 字 / \(quality.paragraphs) 段 · 质量 \(quality.score) 分"
                            + (quality.issues.isEmpty ? "" : " · " + quality.summary)
                            + " · 开头：\(text.prefix(18))…"
                    }
                    stages.append(Self.stage(key: .content,
                                             ok: ok,
                                             detail: detail,
                                             count: quality.characters,
                                             ms: contentOutcome.ms,
                                             reason: ok ? nil : (quality.verdict == .fail ? "engine" : nil),
                                             quality: quality.score))
                }
            } else {
                stages.append(.init(key: "content", title: StageKey.content.title, status: .skip,
                                    detail: "没有章节可测", count: 0, milliseconds: 0))
            }
        } else {
            for key in [StageKey.detail, .toc, .content] {
                stages.append(.init(key: key.rawValue, title: key.title, status: .skip,
                                    detail: "没有书籍可测", count: 0, milliseconds: 0))
            }
        }

        // 保证八项顺序固定
        let ordered = StageKey.allCases.compactMap { key in stages.first { $0.key == key.rawValue } }
        let report = SourceDiagnosticReport(sourceID: source.id.uuidString,
                                            name: source.name,
                                            sourceURL: source.sourceURL,
                                            exploreKind: exploreKind,
                                            jsLibBytes: jsLibBytes,
                                            stages: ordered)
        // 检测结果直接写入健康度：服务调用顺带记录的中性结果（如搜索无结果）
        // 或单次失败不会让整体状态脱离「未检测」，检测完成必须立即体现结论。
        BookSourceHealthProbe.record(report: report, for: source)
        return report
    }

    // MARK: - 封面

    /// 把书名整理成适合搜索的关键词。
    nonisolated static func searchKeyword(from name: String) -> String {
        var text = name
        if let range = text.range(of: "\\s*[（(\\[【][^）)\\]】]*[）)\\]】]\\s*$",
                                  options: .regularExpression) {
            text = String(text[..<range.lowerBound])
        }
        text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.count > 12 { text = String(text.prefix(12)) }
        return text.isEmpty ? name : text
    }

    nonisolated private static func coverReason(_ failure: BookSourceImageLoader.Failure?) -> String {
        switch failure {
        case .antiLeech: return "blocked"
        case .http: return "site"
        case .timeout: return "timeout"
        case .transport: return "network"
        case .decode: return "site"
        case .badURL, .emptyURL: return "engine"
        case .none: return "engine"
        }
    }

    nonisolated private static func comicContentReason(_ error: ComicContentError?) -> String {
        switch error {
        case .requestFailed: return "network"
        case .missingComicId, .missingChapterId: return "engine"
        case .invalidResponse, .emptyImageList, .chapterNotFound: return "site"
        case .locked: return "auth"
        case .none: return "engine"
        }
    }

    // MARK: - 工具

    nonisolated private static var service: BookSourceService { BookSourceService.shared }

    nonisolated private static func errorText(_ error: Error?, fallback: String) -> String {
        guard let error else { return fallback }
        if let network = error as? BookSourceNetworkError,
           network.httpFailure != nil {
            return network.diagnosticDescription
        }
        return error.localizedDescription
    }

    private struct Outcome<T> {
        var value: T?
        var error: Error?
        var ms: Int
    }

    nonisolated private static func timed<T>(_ operation: @escaping () async throws -> T) async -> Outcome<T> {
        let start = Date()
        do {
            let value = try await withTimeout(stageTimeout, operation)
            return Outcome(value: value, error: nil, ms: Int(Date().timeIntervalSince(start) * 1000))
        } catch {
            return Outcome(value: nil, error: error, ms: Int(Date().timeIntervalSince(start) * 1000))
        }
    }

    /// 跨任务收集检测结果（非结构化任务 + 轮询等待）。
    private final class ReportBox: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [SourceDiagnosticReport] = []

        var count: Int {
            lock.lock(); defer { lock.unlock() }
            return items.count
        }

        func store(_ report: SourceDiagnosticReport) {
            lock.lock(); items.append(report); lock.unlock()
        }

        func snapshot() -> [SourceDiagnosticReport] {
            lock.lock(); defer { lock.unlock() }
            return items
        }
    }

    /// 非结构化超时：结构化的 TaskGroup 在退出时会等待所有子任务，
    /// 一旦某个规则卡在同步 JS 或 DNS 上就永远收不回来（检测会一直停在某一批）。
    nonisolated private static func withTimeout<T>(_ seconds: TimeInterval,
                                                  _ operation: @escaping () async throws -> T) async throws -> T {
        let gate = ResumeGate()
        return try await withCheckedThrowingContinuation { continuation in
            let work = Task.detached {
                do {
                    let value = try await operation()
                    if gate.claim() { continuation.resume(returning: value) }
                } catch {
                    if gate.claim() { continuation.resume(throwing: error) }
                }
            }
            // 计时器必须放在 GCD：书源引擎里有同步 JS 与同步 HTTP，会占住协作线程池，
            // 超时任务如果也排在协作池上就永远轮不到，检测会整批卡死。
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + seconds) {
                if gate.claim() {
                    work.cancel()
                    continuation.resume(throwing: BookSourceServiceError.ruleFailed("超时（\(Int(seconds)) 秒）"))
                }
            }
        }
    }

    /// 保证 continuation 只被恢复一次（结果与超时竞争）。
    private final class ResumeGate: @unchecked Sendable {
        private let lock = NSLock()
        private var used = false
        func claim() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            if used { return false }
            used = true
            return true
        }
    }

    nonisolated private static func stage(key: StageKey,
                       ok: Bool,
                       detail: String,
                       count: Int,
                       ms: Int,
                       reason: String? = nil,
                       quality: Int? = nil) -> DiagnosticStage {
        DiagnosticStage(key: key.rawValue, title: key.title,
                        status: ok ? .pass : .fail,
                        detail: detail, count: count, milliseconds: ms,
                        reason: ok ? nil : (reason ?? "engine"),
                        quality: quality)
    }

    /// 目录 0 章按产生原因归因：请求失败看具体错误，规则解析/字段映射算引擎，真空目录算站点。
    nonisolated static func tocReason(_ issue: TocIssue?) -> String {
        switch issue {
        case .requestFailed: return "network"
        case .requestNotSent, .noRule, .emptyList, .fieldMapping, .parseFailed: return "engine"
        case .empty: return "site"
        case .none: return "engine"
        }
    }

    /// 把错误归到「引擎 / 网络 / 站点 / 拦截 / 证书 / 超时」之一。
    ///
    /// 这一步的意义是：报告不能把站点 403、证书无效算成引擎缺陷，
    /// 也不能把引擎的选择器缺陷说成「站点结构变化」。
    nonisolated static func classify(_ error: Error?) -> String {
        BookSourceFailureAttribution.classify(error)
    }

    // MARK: - 导出

    /// 把检测结果写到 Documents，便于导出与回归比对。
    private func exportFiles() {
        let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        if let data = try? encoder.encode(reports) {
            try? data.write(to: dir.appendingPathComponent("书源兼容性检测.json"), options: .atomic)
        }
        var lines: [String] = []
        lines.append("| 书源 | JSON | 分类 | 列表 | 封面 | 搜索 | 详情 | 目录 | 正文 |")
        lines.append("|---|---|---|---|---|---|---|---|---|")
        for report in reports {
            var row = ["| \(report.name)"]
            for key in StageKey.allCases {
                row.append(report.stage(key.rawValue)?.statusText ?? "-")
            }
            lines.append(row.joined(separator: " | ") + " |")
        }
        let text = lines.joined(separator: "\n")
        try? text.write(to: dir.appendingPathComponent("书源兼容性检测.md"),
                        atomically: true, encoding: .utf8)
    }
}
