import Foundation

// MARK: - 失败分类

/// 单个书源的搜索失败原因。
///
/// 不能把所有失败都说成「没有结果」：DNS、连接、HTTP、超时、规则、空结果、取消
/// 是六种完全不同的状态，用户要据此决定换书源还是改规则。
enum SearchSourceFailure: String, Sendable {
    case cancelled
    case timeout
    case dns
    case offline
    case network
    case http
    case blocked
    case authenticationRequired
    case certificate
    case rule
    case empty
    case unknown

    var label: String {
        switch self {
        case .cancelled: return "已取消"
        case .timeout: return "请求超时"
        case .dns: return "域名解析失败"
        case .offline: return "网络不可用"
        case .network: return "网络连接失败"
        case .http: return "服务器返回错误"
        case .blocked: return "被站点拦截"
        case .authenticationRequired: return "需要登录"
        case .certificate: return "证书校验失败"
        case .rule: return "搜索规则执行失败"
        case .empty: return "没有搜索结果"
        case .unknown: return "未知错误"
        }
    }

    static func classify(_ error: Error) -> SearchSourceFailure {
        if error is CancellationError { return .cancelled }
        if let urlError = error as? URLError {
            switch urlError.code {
            case .cancelled: return .cancelled
            case .timedOut: return .timeout
            case .cannotFindHost, .dnsLookupFailed:
                return .dns
            case .notConnectedToInternet, .dataNotAllowed:
                return .offline
            case .cannotConnectToHost, .networkConnectionLost:
                return .network
            case .secureConnectionFailed, .serverCertificateUntrusted,
                 .serverCertificateHasBadDate, .serverCertificateHasUnknownRoot,
                 .serverCertificateNotYetValid:
                return .certificate
            default: return .unknown
            }
        }
        if let network = error as? BookSourceNetworkError {
            switch network {
            case .cancelled: return .cancelled
            case .timeout: return .timeout
            case .dnsFailure: return .dns
            case .offline: return .offline
            case .tlsFailure: return .certificate
            case .connectionLost, .cannotConnect, .redirectFailed, .transport:
                return .network
            case .httpStatus(let code):
                if code == 401 || code == 407 { return .authenticationRequired }
                if code == 403 || code == 429 { return .blocked }
                return .http
            case .httpResponse(let failure):
                if failure.statusCode == 401 || failure.statusCode == 407 {
                    return .authenticationRequired
                }
                if failure.statusCode == 403 || failure.statusCode == 429 {
                    return .blocked
                }
                return .http
            case .invalidURL: return .rule
            case .emptyResponse: return .empty
            case .decodingFailed: return .unknown
            }
        }
        if let service = error as? BookSourceServiceError {
            switch service {
            case .emptyResult: return .empty
            case .paidChapter: return .rule
            case .rateLimited: return .blocked
            case .loginRequired: return .authenticationRequired
            case .webContextUnavailable: return .rule
            case .noSearchRule, .noExploreRule, .noContentRule, .ruleFailed, .unsupported:
                return .rule
            }
        }
        return .unknown
    }
}

// MARK: - 结果模型

/// 一个书源的搜索结局。成功与失败都要保留来源，失败不能被吞掉。
struct RemoteSearchSourceResult: Identifiable, Sendable {
    let sourceID: UUID
    let sourceURL: String
    let sourceName: String
    let hits: [RemoteBook]
    let failure: SearchSourceFailure?
    let errorText: String?
    let duration: TimeInterval

    var id: String { sourceURL }
    var isSuccess: Bool { failure == nil }
}

/// 搜索结果条目。
///
/// `id` 由「书源地址 + 书籍地址」组成，不带书源 ID：书源被删除后重新导入会换 ID，
/// 但同一本书仍然应该指向同一条结果。空地址（极少见）才退回书名 + 作者。
struct RemoteSearchHit: Identifiable, Hashable, Sendable {
    let book: RemoteBook
    let sourceID: UUID
    let sourceURL: String
    let sourceName: String

    var id: String {
        let bookKey = book.bookURL.isEmpty ? "\(book.name)|\(book.author)" : book.bookURL
        return "\(sourceURL)#\(bookKey)"
    }
}

/// 一次搜索的汇总。
struct MultiSourceSearchSummary: Sendable {
    var total = 0
    var succeeded = 0
    var failed = 0
    var cancelled = 0
    var results: [RemoteSearchSourceResult] = []

    var hitCount: Int { results.reduce(0) { $0 + $1.hits.count } }
    var allFailed: Bool { total > 0 && succeeded == 0 && cancelled == 0 }
}

// MARK: - 搜索引擎

/// 多书源并发搜索。
///
/// 只做三件事：筛候选、限并发下发、把每个书源的结局原样带回。
/// 具体怎么解析搜索页仍然由 `BookSourceService.search` 负责，这里不碰规则。
enum MultiSourceSearchEngine {
    /// 单书源搜索函数。抽成参数后，离线测试可以注入假实现，不需要联网。
    typealias Searcher = @Sendable (BookSource, String) async throws -> [RemoteBook]

    /// 参与搜索的候选：已启用、文本类型、有搜索入口。
    static func candidates(from sources: [BookSource]) -> [BookSource] {
        // 文本源与漫画源都可参与搜索：搜索结果各自进入自己的详情/阅读链路。
        // 注意：小说「换源」不能用这份候选（见 `RemoteSourceSwitchService`），
        // 那里必须限定文本书源。
        sources.filter { BookSourceMaintenance.canSearchAny($0) }
    }

    /// 执行搜索。
    ///
    /// - `maxConcurrent`：同时在跑的书源数上限，由调用方传入运行时的并发设置；
    /// - `limitPerSource`：每个书源保留的结果数，只影响展示，不修改解析结果；
    /// - `onSourceFinished`：每完成一个书源回调一次，用于增量展示。
    static func run(keyword: String,
                    sources: [BookSource],
                    limitPerSource: Int = 30,
                    maxConcurrent: Int = 4,
                    orderByScheduler: Bool = true,
                    searcher: @escaping Searcher,
                    onSourceFinished: (@Sendable (RemoteSearchSourceResult) async -> Void)? = nil) async -> MultiSourceSearchSummary {
        var summary = MultiSourceSearchSummary()
        let filtered = candidates(from: sources)
        let candidates = orderByScheduler
            ? BookSourceScheduler.ordered(filtered, feature: .search)
            : filtered
        summary.total = candidates.count
        guard !candidates.isEmpty else { return summary }
        let order = Dictionary(uniqueKeysWithValues: candidates.enumerated().map { ($1.id, $0) })

        let limit = max(1, limitPerSource)
        let width = max(1, maxConcurrent)

        await withTaskGroup(of: RemoteSearchSourceResult.self) { group in
            var next = 0

            func addTask(_ source: BookSource) {
                group.addTask {
                    if Task.isCancelled {
                        return RemoteSearchSourceResult(sourceID: source.id,
                                                        sourceURL: source.sourceURL,
                                                        sourceName: source.name,
                                                        hits: [],
                                                        failure: .cancelled,
                                                        errorText: nil,
                                                        duration: 0)
                    }
                    let started = Date()
                    do {
                        let books = try await searcher(source, keyword)
                        let duration = Date().timeIntervalSince(started)
                        return RemoteSearchSourceResult(sourceID: source.id,
                                                        sourceURL: source.sourceURL,
                                                        sourceName: source.name,
                                                        hits: Array(books.prefix(limit)),
                                                        failure: nil,
                                                        errorText: nil,
                                                        duration: duration)
                    } catch {
                        let duration = Date().timeIntervalSince(started)
                        let failure: SearchSourceFailure = error is CancellationError ? .cancelled : .classify(error)
                        return RemoteSearchSourceResult(sourceID: source.id,
                                                        sourceURL: source.sourceURL,
                                                        sourceName: source.name,
                                                        hits: [],
                                                        failure: failure,
                                                        errorText: error.localizedDescription,
                                                        duration: duration)
                    }
                }
            }

            while next < min(width, candidates.count) {
                addTask(candidates[next])
                next += 1
            }

            while let result = await group.next() {
                summary.results.append(result)
                if result.failure == .cancelled {
                    summary.cancelled += 1
                } else if result.isSuccess {
                    summary.succeeded += 1
                } else {
                    summary.failed += 1
                }
                if let onSourceFinished { await onSourceFinished(result) }
                if Task.isCancelled {
                    group.cancelAll()
                    summary.cancelled += candidates.count - next
                    break
                }
                if next < candidates.count {
                    addTask(candidates[next])
                    next += 1
                }
            }
        }

        summary.results.sort {
            (order[$0.sourceID] ?? Int.max) < (order[$1.sourceID] ?? Int.max)
        }
        return summary
    }

    // MARK: - 合并与去重

    /// 把各书源结果摊平成展示条目。
    ///
    /// 去重只在「同一书源 + 同一书籍地址」内进行：
    /// - 不同书源的同名书必须各自保留，否则用户看不到换源选择；
    /// - 同名不同作者、同作者不同作品都不能被合并。
    static func hits(from results: [RemoteSearchSourceResult]) -> [RemoteSearchHit] {
        var seen = Set<String>()
        var output: [RemoteSearchHit] = []
        for result in results where result.isSuccess {
            for book in result.hits {
                let hit = RemoteSearchHit(book: book,
                                          sourceID: result.sourceID,
                                          sourceURL: result.sourceURL,
                                          sourceName: result.sourceName)
                if seen.insert(hit.id).inserted {
                    output.append(hit)
                }
            }
        }
        return output
    }
}
