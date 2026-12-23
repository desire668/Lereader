import Foundation

/// 书源的健康度维度。各功能独立统计，互不污染。
enum BookSourceFeature: String, Codable, CaseIterable, Hashable, Sendable {
    case explore
    case search
    case bookInfo
    case toc
    case content
    case comicDetail
    case comicToc
    case comicContent
    case image

    var title: String {
        switch self {
        case .explore: return "发现分类"
        case .search: return "搜索"
        case .bookInfo: return "书籍详情"
        case .toc: return "章节目录"
        case .content: return "小说正文"
        case .comicDetail: return "漫画详情"
        case .comicToc: return "漫画目录"
        case .comicContent: return "漫画章节"
        case .image: return "图片加载"
        }
    }

    /// 决定书源整体是否降级的核心阅读功能项。
    ///
    /// 小说只看目录与正文；漫画只看漫画目录与漫画章节。发现、搜索、详情、
    /// 图片以及另一条链路的正文失败，都不把整体健康度拖成降级。
    static func coreHealthFeatures(for kind: BookContentKind) -> [BookSourceFeature] {
        switch kind {
        case .comic: return [.comicToc, .comicContent]
        case .novel, .unknown: return [.toc, .content]
        }
    }

    /// 进入核心阅读项之前必须经过的上游功能项。
    ///
    /// 这些项失败时目录与正文根本不会被请求，拿不到任何核心项记录；
    /// 健康度不能因此停在「未检测」，要按「进不到正文」判为降级。
    static func upstreamHealthFeatures(for kind: BookContentKind) -> [BookSourceFeature] {
        switch kind {
        case .comic: return [.explore, .search, .comicDetail]
        case .novel, .unknown: return [.explore, .search, .bookInfo]
        }
    }
}

enum BookSourceHealthStatus: String, Codable, CaseIterable, Sendable {
    case healthy
    case degraded
    case coolingDown
    case unknown
    case disabled

    var title: String {
        switch self {
        case .healthy: return "正常"
        case .degraded: return "降级"
        case .coolingDown: return "冷却中"
        case .unknown: return "未检测"
        case .disabled: return "已禁用"
        }
    }

    /// 调度分层：正常 > 未检测 > 降级 > 冷却中 > 禁用。
    var scheduleRank: Int {
        switch self {
        case .healthy: return 0
        case .unknown: return 1
        case .degraded: return 2
        case .coolingDown: return 3
        case .disabled: return 4
        }
    }
}

enum BookSourceHealthErrorCategory: String, Codable, Sendable {
    case cancelled
    case offline
    case dns
    case timeout
    case network
    case http403
    case http429
    case http5xx
    case http4xx
    case authentication
    case certificate
    case ruleMismatch
    case emptyContent
    case invalidConfiguration
    case unknown

    var title: String {
        switch self {
        case .cancelled: return "已取消"
        case .offline: return "设备离线"
        case .dns: return "域名解析失败"
        case .timeout: return "请求超时"
        case .network: return "网络连接失败"
        case .http403: return "HTTP 403"
        case .http429: return "HTTP 429"
        case .http5xx: return "服务器错误"
        case .http4xx: return "HTTP 4xx"
        case .authentication: return "需要登录"
        case .certificate: return "证书错误"
        case .ruleMismatch: return "规则不匹配"
        case .emptyContent: return "内容为空"
        case .invalidConfiguration: return "书源配置缺失"
        case .unknown: return "未知错误"
        }
    }

    /// 不计入失败惩罚的结果：取消、设备断网/DNS、限流、鉴权与缺规则。
    var isNeutral: Bool {
        switch self {
        case .cancelled, .offline, .dns, .http429,
             .authentication, .invalidConfiguration:
            return true
        default:
            return false
        }
    }
}

enum BookSourceHealthOutcome: Equatable, Sendable {
    case success(latencyMs: Int)
    case failure(BookSourceHealthErrorCategory)
    case ignored(BookSourceHealthErrorCategory)
}

/// 把请求层 / 规则层的错误翻译为健康度事件。
enum BookSourceHealthClassifier {
    static func outcome(for error: Error,
                        feature: BookSourceFeature,
                        latencyMs: Int) -> BookSourceHealthOutcome {
        if error is CancellationError { return .ignored(.cancelled) }
        if let serviceError = error as? BookSourceServiceError {
            switch serviceError {
            case .emptyResult:
                let category: BookSourceHealthErrorCategory = .emptyContent
                if feature == .search || feature == .explore {
                    return .ignored(category)
                }
                return .failure(category)
            case .paidChapter, .loginRequired:
                return .ignored(.authentication)
            case .rateLimited:
                return .ignored(.http429)
            case .noExploreRule, .noSearchRule, .noContentRule, .unsupported:
                return .ignored(.invalidConfiguration)
            case .ruleFailed, .webContextUnavailable:
                return .failure(.ruleMismatch)
            }
        }
        let category = category(for: error)
        if category.isNeutral {
            return .ignored(category)
        }
        return .failure(category)
    }

    static func category(for error: Error) -> BookSourceHealthErrorCategory {
        if error is CancellationError { return .cancelled }
        if let urlError = error as? URLError {
            switch urlError.code {
            case .cancelled: return .cancelled
            case .timedOut: return .timeout
            case .notConnectedToInternet, .dataNotAllowed: return .offline
            case .cannotFindHost, .dnsLookupFailed: return .dns
            case .networkConnectionLost, .cannotConnectToHost: return .network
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
                return category(forStatusCode: code)
            case .httpResponse(let failure):
                return category(forStatusCode: failure.statusCode)
            case .invalidURL: return .invalidConfiguration
            case .emptyResponse: return .emptyContent
            case .decodingFailed: return .ruleMismatch
            }
        }
        if let service = error as? BookSourceServiceError {
            switch service {
            case .emptyResult: return .emptyContent
            case .paidChapter, .loginRequired: return .authentication
            case .rateLimited: return .http429
            case .noExploreRule, .noSearchRule, .noContentRule, .unsupported:
                return .invalidConfiguration
            case .ruleFailed, .webContextUnavailable:
                return .ruleMismatch
            }
        }
        return .unknown
    }

    static func category(forStatusCode code: Int) -> BookSourceHealthErrorCategory {
        if code == 401 || code == 407 { return .authentication }
        if code == 403 { return .http403 }
        if code == 429 { return .http429 }
        if code >= 500 { return .http5xx }
        if code >= 400 { return .http4xx }
        return .unknown
    }

    static func outcome(forMessage message: String,
                        feature: BookSourceFeature) -> BookSourceHealthOutcome {
        let lower = message.lowercased()
        let category: BookSourceHealthErrorCategory
        if lower.contains("取消") || lower.contains("cancel") {
            category = .cancelled
        } else if lower.contains("超时") || lower.contains("timed out") || lower.contains("timeout") {
            category = .timeout
        } else if lower.contains("403") {
            category = .http403
        } else if lower.contains("429") {
            category = .http429
        } else if lower.contains("500") || lower.contains("502")
                    || lower.contains("503") || lower.contains("504")
                    || lower.contains("服务器错误") {
            category = .http5xx
        } else if lower.contains("解析失败") || lower.contains("没有取到")
                    || lower.contains("无法解析") {
            category = feature == .comicContent ? .emptyContent : .ruleMismatch
        } else if lower.contains("域名") || lower.contains("dns") {
            category = .dns
        } else if lower.contains("网络不可用") || lower.contains("offline") {
            category = .offline
        } else if lower.contains("连接") || lower.contains("network") {
            category = .network
        } else {
            category = .unknown
        }
        return category.isNeutral ? .ignored(category) : .failure(category)
    }
}

struct BookSourceRecentOutcome: Codable, Equatable, Sendable {
    let date: Date
    let success: Bool
}

struct BookSourceFeatureHealth: Codable, Equatable, Sendable {
    var totalRequests = 0
    var successes = 0
    var failures = 0
    var ignored = 0
    var consecutiveFailures = 0
    var consecutiveSuccesses = 0
    var lastSuccessAt: Date?
    var lastFailureAt: Date?
    var lastRequestAt: Date?
    var averageLatencyMs: Double = 0
    var lastErrorCategory: BookSourceHealthErrorCategory?
    var cooldownUntil: Date?
    var cooldownLevel = 0
    var requiresRecovery = false
    var recentOutcomes: [BookSourceRecentOutcome] = []

    static let maxRecentSamples = 20
    static let staleInterval: TimeInterval = 14 * 24 * 60 * 60

    var recentSuccessCount: Int {
        recentOutcomes.filter(\.success).count
    }

    var recentFailureCount: Int {
        recentOutcomes.filter { !$0.success }.count
    }

    var recentSuccessRate: Double? {
        guard !recentOutcomes.isEmpty else { return nil }
        return Double(recentSuccessCount) / Double(recentOutcomes.count)
    }

    func status(at now: Date) -> BookSourceHealthStatus {
        guard totalRequests > 0 else { return .unknown }
        if let last = lastRequestAt, now.timeIntervalSince(last) > Self.staleInterval {
            return .unknown
        }
        if let until = cooldownUntil, until > now {
            return .coolingDown
        }
        if consecutiveFailures >= 2 || requiresRecovery {
            return .degraded
        }
        if successes > 0 { return .healthy }
        // 失败过但从未成功：已经检测过且没通过，不能显示成「未检测」。
        return failures > 0 ? .degraded : .unknown
    }
}

struct BookSourceHealthRecord: Codable, Equatable, Sendable {
    let sourceID: UUID
    var features: [BookSourceFeature: BookSourceFeatureHealth]

    init(sourceID: UUID, features: [BookSourceFeature: BookSourceFeatureHealth] = [:]) {
        self.sourceID = sourceID
        self.features = features
    }

    enum CodingKeys: String, CodingKey {
        case sourceID
        case features
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        sourceID = try container.decode(UUID.self, forKey: .sourceID)
        let raw = try container.decode([String: BookSourceFeatureHealth].self, forKey: .features)
        var decoded: [BookSourceFeature: BookSourceFeatureHealth] = [:]
        for (key, value) in raw {
            if let feature = BookSourceFeature(rawValue: key) {
                decoded[feature] = value
            }
        }
        features = decoded
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(sourceID, forKey: .sourceID)
        var raw: [String: BookSourceFeatureHealth] = [:]
        for (feature, value) in features {
            raw[feature.rawValue] = value
        }
        try container.encode(raw, forKey: .features)
    }

    var latestError: BookSourceHealthErrorCategory? {
        features.values
            .compactMap { health in
                health.lastErrorCategory.map { (health.lastFailureAt ?? health.lastRequestAt ?? .distantPast, $0) }
            }
            .max { $0.0 < $1.0 }?
            .1
    }

    static func cooldownDuration(forLevel level: Int) -> TimeInterval {
        let step = max(level, 1) - 1
        let seconds = 300.0 * pow(3.0, Double(min(step, 8)))
        return min(seconds, 6 * 60 * 60)
    }
}

/// 书源健康度管理器：按功能维度记录结果，独立持久化。
///
/// 线程安全，可在搜索 / 详情 / 目录 / 正文 / 漫画链路中直接同步上报；
/// 落盘做 0.6 秒防抖合并，避免每次请求都写文件。
final class BookSourceHealthManager {
    static let shared = BookSourceHealthManager()
    static let didChangeNotification = Notification.Name("BookSourceHealthDidChange")

    private let lock = NSLock()
    private var records: [UUID: BookSourceHealthRecord] = [:]
    private let fileURL: URL
    private let queue = DispatchQueue(label: "com.swiftread.booksource.health", qos: .utility)
    private let now: () -> Date
    private var pendingSave: DispatchWorkItem?
    private var notificationScheduled = false

    private convenience init() {
        self.init(directory: nil)
    }

    init(directory: URL?, now: @escaping () -> Date = Date.init) {
        let base = directory ?? BookSourceWeightStore.defaultDirectory()
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        fileURL = base.appendingPathComponent("health.json")
        self.now = now
        load()
    }

    // MARK: - 上报

    func record(sourceID: UUID,
                feature: BookSourceFeature,
                outcome: BookSourceHealthOutcome) {
        let date = now()
        lock.lock()
        var record = records[sourceID] ?? BookSourceHealthRecord(sourceID: sourceID)
        var health = record.features[feature] ?? BookSourceFeatureHealth()

        switch outcome {
        case .success(let latencyMs):
            health.totalRequests += 1
            health.successes += 1
            health.consecutiveSuccesses += 1
            health.consecutiveFailures = 0
            health.lastSuccessAt = date
            health.lastRequestAt = date
            if latencyMs > 0 {
                let sample = Double(latencyMs)
                health.averageLatencyMs = health.averageLatencyMs <= 0
                    ? sample
                    : health.averageLatencyMs * 0.7 + sample * 0.3
            }
            appendSample(true, at: date, to: &health)
            if health.requiresRecovery && health.consecutiveSuccesses >= 2 {
                health.requiresRecovery = false
                health.cooldownLevel = 0
                health.cooldownUntil = nil
            }
        case .failure(let category):
            health.totalRequests += 1
            health.failures += 1
            health.consecutiveFailures += 1
            health.consecutiveSuccesses = 0
            health.lastFailureAt = date
            health.lastRequestAt = date
            health.lastErrorCategory = category
            appendSample(false, at: date, to: &health)
            if health.consecutiveFailures >= 2 {
                health.requiresRecovery = true
            }
            if health.consecutiveFailures >= 3 {
                if let until = health.cooldownUntil, until > date {
                    // 冷却中再次失败不重复叠加截止时间。
                } else {
                    health.cooldownLevel += 1
                    let duration = BookSourceHealthRecord.cooldownDuration(forLevel: health.cooldownLevel)
                    health.cooldownUntil = date.addingTimeInterval(duration)
                }
            }
        case .ignored(let category):
            health.totalRequests += 1
            health.ignored += 1
            health.lastRequestAt = date
            if category != .cancelled {
                health.lastErrorCategory = category
            }
        }

        record.features[feature] = health
        records[sourceID] = record
        let snapshot = records
        scheduleSaveLocked(snapshot)
        lock.unlock()
        notifyChange()
    }

    func record(error: Error,
                sourceID: UUID,
                feature: BookSourceFeature,
                latencyMs: Int) {
        let outcome = BookSourceHealthClassifier.outcome(for: error,
                                                         feature: feature,
                                                         latencyMs: latencyMs)
        record(sourceID: sourceID, feature: feature, outcome: outcome)
    }

    func recordSuccess(sourceID: UUID,
                       feature: BookSourceFeature,
                       latencyMs: Int) {
        record(sourceID: sourceID,
               feature: feature,
               outcome: .success(latencyMs: latencyMs))
    }

    func recordFailure(sourceID: UUID,
                       feature: BookSourceFeature,
                       category: BookSourceHealthErrorCategory) {
        let outcome: BookSourceHealthOutcome = category.isNeutral
            ? .ignored(category)
            : .failure(category)
        record(sourceID: sourceID, feature: feature, outcome: outcome)
    }

    // MARK: - 查询

    func record(for sourceID: UUID) -> BookSourceHealthRecord? {
        lock.lock()
        defer { lock.unlock() }
        return records[sourceID]
    }

    func featureHealth(sourceID: UUID,
                       feature: BookSourceFeature) -> BookSourceFeatureHealth? {
        record(for: sourceID)?.features[feature]
    }

    func snapshot() -> [UUID: BookSourceHealthRecord] {
        lock.lock()
        defer { lock.unlock() }
        return records
    }

    func status(sourceID: UUID,
                feature: BookSourceFeature,
                enabled: Bool = true) -> BookSourceHealthStatus {
        guard enabled else { return .disabled }
        guard let health = featureHealth(sourceID: sourceID, feature: feature) else {
            return .unknown
        }
        return health.status(at: now())
    }

    func overallStatus(sourceID: UUID,
                       enabled: Bool,
                       kind: BookContentKind = .unknown,
                       at date: Date? = nil) -> BookSourceHealthStatus {
        guard enabled else { return .disabled }
        guard let record = record(for: sourceID), !record.features.isEmpty else {
            return .unknown
        }
        let date = date ?? now()
        let core = Set(BookSourceFeature.coreHealthFeatures(for: kind))
        let coreStatuses = record.features
            .filter { core.contains($0.key) }
            .values
            .map { $0.status(at: date) }
        if coreStatuses.contains(.coolingDown) { return .coolingDown }
        if coreStatuses.contains(.degraded) { return .degraded }
        if coreStatuses.contains(.healthy) { return .healthy }
        // 核心项没有任何结论（卡在发现 / 搜索，根本没请求到目录与正文）时，
        // 上游已经失败就不能停在「未检测」，按「进不到正文」判为降级。
        let upstream = Set(BookSourceFeature.upstreamHealthFeatures(for: kind))
        let upstreamStatuses = record.features
            .filter { upstream.contains($0.key) }
            .values
            .map { $0.status(at: date) }
        if upstreamStatuses.contains(.coolingDown) { return .coolingDown }
        if upstreamStatuses.contains(.degraded) { return .degraded }
        // 核心项还没检测过时，其他非图片功能正常也视为正常。
        let otherHealthy = record.features
            .filter { $0.key != .image && !core.contains($0.key) }
            .values
            .contains { $0.status(at: date) == .healthy }
        if otherHealthy { return .healthy }
        return .unknown
    }

    // MARK: - 重置与清理

    func reset(sourceID: UUID) {
        lock.lock()
        let removed = records.removeValue(forKey: sourceID) != nil
        let snapshot = records
        if removed { scheduleSaveLocked(snapshot) }
        lock.unlock()
        guard removed else { return }
        notifyChange()
    }

    func reset(sourceID: UUID, feature: BookSourceFeature) {
        lock.lock()
        var record = records[sourceID]
        let removed = record?.features.removeValue(forKey: feature) != nil
        if let updated = record {
            records[sourceID] = updated.features.isEmpty ? nil : updated
        }
        let snapshot = records
        if removed { scheduleSaveLocked(snapshot) }
        lock.unlock()
        guard removed else { return }
        notifyChange()
    }

    func remove(sourceID: UUID) {
        reset(sourceID: sourceID)
    }

    func flush() {
        lock.lock()
        pendingSave?.cancel()
        pendingSave = nil
        let snapshot = records
        lock.unlock()
        queue.sync {
            write(snapshot)
        }
    }

    // MARK: - 内部

    private func appendSample(_ success: Bool,
                              at date: Date,
                              to health: inout BookSourceFeatureHealth) {
        health.recentOutcomes.append(BookSourceRecentOutcome(date: date, success: success))
        if health.recentOutcomes.count > BookSourceFeatureHealth.maxRecentSamples {
            health.recentOutcomes.removeFirst(health.recentOutcomes.count
                - BookSourceFeatureHealth.maxRecentSamples)
        }
    }

    private func scheduleSaveLocked(_ snapshot: [UUID: BookSourceHealthRecord]) {
        pendingSave?.cancel()
        let item = DispatchWorkItem { [weak self] in
            self?.queue.async { self?.write(snapshot) }
        }
        pendingSave = item
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.6, execute: item)
    }

    private func write(_ snapshot: [UUID: BookSourceHealthRecord]) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(Array(snapshot.values)) else { return }
        try? data.write(to: fileURL, options: .atomic)
    }

    private func load() {
        guard let data = try? Data(contentsOf: fileURL) else { return }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let decoded = try? decoder.decode([BookSourceHealthRecord].self, from: data) else {
            return
        }
        var loaded: [UUID: BookSourceHealthRecord] = [:]
        for record in decoded {
            loaded[record.sourceID] = record
        }
        lock.lock()
        records = loaded
        lock.unlock()
    }

    private func notifyChange() {
        lock.lock()
        if notificationScheduled {
            lock.unlock()
            return
        }
        notificationScheduled = true
        lock.unlock()
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.lock.lock()
            self.notificationScheduled = false
            self.lock.unlock()
            NotificationCenter.default.post(name: Self.didChangeNotification, object: nil)
        }
    }
}
