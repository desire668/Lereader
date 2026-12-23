import Foundation

/// 统一书源调度器。
///
/// 分层比较，不做指标求和：
/// 1. 启用状态（禁用源永不参与自动调度）；
/// 2. 当前功能健康状态：正常 > 未检测 > 降级 > 冷却中；
/// 3. 有效权重（原生 / 系统默认 / 用户自定义）降序；
/// 4. 稳定性（近期成功率、连续失败、平均响应时间）；
/// 5. 原有顺序（稳定排序）。
enum BookSourceScheduler {
    struct Rank: Equatable {
        var enabled: Bool
        var healthRank: Int
        var effectiveWeight: Int
        var recentSuccessRate: Double
        var consecutiveFailures: Int
        var averageLatencyMs: Double
        var originalIndex: Int
    }

    static func ordered(_ sources: [BookSource],
                        feature: BookSourceFeature? = nil,
                        weights: BookSourceWeightStore = .shared,
                        health: BookSourceHealthManager = .shared,
                        now: Date = Date()) -> [BookSource] {
        ordered(sources,
                feature: feature,
                preferences: weights.snapshot(),
                records: health.snapshot(),
                now: now,
                includeDisabled: false)
    }

    /// 管理页排序使用：保留禁用书源，但排在最后。
    static func orderedForManagement(_ sources: [BookSource],
                                     feature: BookSourceFeature? = nil,
                                     weights: BookSourceWeightStore = .shared,
                                     health: BookSourceHealthManager = .shared,
                                     now: Date = Date()) -> [BookSource] {
        ordered(sources,
                feature: feature,
                preferences: weights.snapshot(),
                records: health.snapshot(),
                now: now,
                includeDisabled: true)
    }

    /// 纯函数版本，供离线测试直接注入权重与健康快照。
    static func ordered(_ sources: [BookSource],
                        feature: BookSourceFeature?,
                        preferences: [UUID: BookSourceWeightPreference],
                        records: [UUID: BookSourceHealthRecord],
                        now: Date = Date(),
                        includeDisabled: Bool = false) -> [BookSource] {
        var indexed: [(source: BookSource, rank: Rank)] = []
        indexed.reserveCapacity(sources.count)
        for (index, source) in sources.enumerated() {
            if !includeDisabled && !source.enabled { continue }
            let rank = rank(for: source,
                            feature: feature,
                            preference: preferences[source.id],
                            record: records[source.id],
                            now: now,
                            originalIndex: index)
            indexed.append((source, rank))
        }
        indexed.sort { lhs, rhs in
            compare(lhs.rank, rhs.rank)
        }
        return indexed.map(\.source)
    }

    static func preferredSource(in sources: [BookSource],
                                feature: BookSourceFeature) -> BookSource? {
        ordered(sources, feature: feature).first
    }

    static func rank(for source: BookSource,
                     feature: BookSourceFeature?,
                     preference: BookSourceWeightPreference?,
                     record: BookSourceHealthRecord?,
                     now: Date,
                     originalIndex: Int) -> Rank {
        let effectiveWeight = BookSourceWeightRules.effectiveWeight(for: source,
                                                                    preference: preference)
        guard source.enabled else {
            return Rank(enabled: false,
                        healthRank: BookSourceHealthStatus.disabled.scheduleRank,
                        effectiveWeight: effectiveWeight,
                        recentSuccessRate: 0,
                        consecutiveFailures: 0,
                        averageLatencyMs: 0,
                        originalIndex: originalIndex)
        }
        let status = status(for: source,
                            feature: feature,
                            record: record,
                            now: now)
        let stats = stability(for: record, feature: feature, status: status, now: now)
        return Rank(enabled: true,
                    healthRank: status.scheduleRank,
                    effectiveWeight: effectiveWeight,
                    recentSuccessRate: stats.successRate,
                    consecutiveFailures: stats.consecutiveFailures,
                    averageLatencyMs: stats.averageLatencyMs,
                    originalIndex: originalIndex)
    }

    private static func compare(_ lhs: Rank, _ rhs: Rank) -> Bool {
        if lhs.healthRank != rhs.healthRank {
            return lhs.healthRank < rhs.healthRank
        }
        if lhs.effectiveWeight != rhs.effectiveWeight {
            return lhs.effectiveWeight > rhs.effectiveWeight
        }
        if lhs.recentSuccessRate != rhs.recentSuccessRate {
            return lhs.recentSuccessRate > rhs.recentSuccessRate
        }
        if lhs.consecutiveFailures != rhs.consecutiveFailures {
            return lhs.consecutiveFailures < rhs.consecutiveFailures
        }
        if lhs.averageLatencyMs != rhs.averageLatencyMs {
            return lhs.averageLatencyMs < rhs.averageLatencyMs
        }
        return lhs.originalIndex < rhs.originalIndex
    }

    private static func status(for source: BookSource,
                               feature: BookSourceFeature?,
                               record: BookSourceHealthRecord?,
                               now: Date) -> BookSourceHealthStatus {
        guard source.enabled else { return .disabled }
        guard let record, !record.features.isEmpty else { return .unknown }
        if let feature {
            return record.features[feature]?.status(at: now) ?? .unknown
        }
        let kind = BookContentKindDetector.detectCached(source).kind
        let core = Set(BookSourceFeature.coreHealthFeatures(for: kind))
        let coreStatuses = record.features
            .filter { core.contains($0.key) }
            .values
            .map { $0.status(at: now) }
        if coreStatuses.contains(.coolingDown) { return .coolingDown }
        if coreStatuses.contains(.degraded) { return .degraded }
        if coreStatuses.contains(.healthy) { return .healthy }
        // 与健康度聚合保持同一口径：进不到目录 / 正文且上游已失败 → 降级。
        let upstream = Set(BookSourceFeature.upstreamHealthFeatures(for: kind))
        let upstreamStatuses = record.features
            .filter { upstream.contains($0.key) }
            .values
            .map { $0.status(at: now) }
        if upstreamStatuses.contains(.coolingDown) { return .coolingDown }
        if upstreamStatuses.contains(.degraded) { return .degraded }
        let otherHealthy = record.features
            .filter { $0.key != .image && !core.contains($0.key) }
            .values
            .contains { $0.status(at: now) == .healthy }
        if otherHealthy { return .healthy }
        return .unknown
    }

    private static func stability(for record: BookSourceHealthRecord?,
                                  feature: BookSourceFeature?,
                                  status: BookSourceHealthStatus,
                                  now: Date) -> (successRate: Double,
                                                 consecutiveFailures: Int,
                                                 averageLatencyMs: Double) {
        guard status != .unknown, let record else {
            return (0.5, 0, 0)
        }
        let healths: [BookSourceFeatureHealth]
        if let feature {
            healths = record.features[feature].map { [$0] } ?? []
        } else {
            healths = Array(record.features.filter { $0.key != .image }.values)
        }
        let active = healths.filter { $0.totalRequests > 0 }
        guard !active.isEmpty else { return (0.5, 0, 0) }
        let rateSamples = active.compactMap { $0.recentSuccessRate }
        let successRate = rateSamples.isEmpty
            ? 0.5
            : rateSamples.reduce(0, +) / Double(rateSamples.count)
        let consecutive = active.map(\.consecutiveFailures).max() ?? 0
        let latencySamples = active.map(\.averageLatencyMs).filter { $0 > 0 }
        let latency = latencySamples.isEmpty
            ? 0
            : latencySamples.reduce(0, +) / Double(latencySamples.count)
        return (successRate, consecutive, latency)
    }
}
