import Foundation

struct BookSourceProbeResult: Equatable, Sendable {
    let success: Bool
    let category: BookSourceHealthErrorCategory?
    let latencyMs: Int
    let message: String
}

/// 单书源轻量可用性检测：只发一次无副作用的站点请求，不跑搜索 / 目录 / 正文全链路。
enum BookSourceHealthProbe {
    static func probe(source: BookSource) async -> BookSourceProbeResult {
        let url = source.sourceURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !url.isEmpty, BookSourceNetwork.makeURL(url) != nil else {
            let outcome = BookSourceHealthOutcome.ignored(.invalidConfiguration)
            record(source: source, outcome: outcome, latencyMs: 0)
            return BookSourceProbeResult(success: false,
                                         category: .invalidConfiguration,
                                         latencyMs: 0,
                                         message: "书源地址无效")
        }
        let started = Date()
        do {
            _ = try await BookSourceNetwork.shared.fetch(
                urlString: url,
                headers: BookSourceService.shared.resolvedHeaders(for: source),
                referer: source.sourceURL,
                timeout: 12,
                retry: 1,
                cookieScope: source.cookieScope
            )
            let latency = max(1, Int(Date().timeIntervalSince(started) * 1000))
            record(source: source, outcome: .success(latencyMs: latency), latencyMs: latency)
            return BookSourceProbeResult(success: true,
                                         category: nil,
                                         latencyMs: latency,
                                         message: "连接正常")
        } catch {
            let latency = max(1, Int(Date().timeIntervalSince(started) * 1000))
            let outcome = BookSourceHealthClassifier.outcome(for: error,
                                                             feature: probeFeature(for: source),
                                                             latencyMs: latency)
            record(source: source, outcome: outcome, latencyMs: latency)
            let category = BookSourceHealthClassifier.category(for: error)
            return BookSourceProbeResult(success: false,
                                         category: category,
                                         latencyMs: latency,
                                         message: category.title)
        }
    }

    static func probeFeature(for source: BookSource) -> BookSourceFeature {
        if BookSourceMaintenance.canSearchAny(source) { return .search }
        if source.hasExploreEntry { return .explore }
        if BookSourceMaintenance.capabilities(of: source).hasBookInfo { return .bookInfo }
        return .search
    }

    /// 把一次批量检测的结果写入健康度。
    ///
    /// 批量检测此前只依赖各阶段服务调用顺带上报，搜索无结果、单次失败等
    /// 中性或不足两次的结果不会改变「未检测」状态。这里复用单源探测的
    /// 功能归类和健康记录入口，让检测完成后健康度立即反映检测结论。
    static func record(report: SourceDiagnosticReport, for source: BookSource) {
        // 只有 JSON 解析这一项可测时没有实际请求，不据此判定书源健康。
        let testedNetwork = report.stages.contains { $0.key != "json" && $0.status != .skip }
        guard report.scored > 0, testedNetwork else { return }
        let feature = probeFeature(for: source)
        if report.failCount == 0 {
            let latency = report.stages.reduce(0) { $0 + max(0, $1.milliseconds) }
            BookSourceHealthManager.shared.recordSuccess(sourceID: source.id,
                                                         feature: feature,
                                                         latencyMs: latency)
            return
        }
        let reason = report.stages.first { $0.status == .fail }?.reason
        BookSourceHealthManager.shared.recordFailure(sourceID: source.id,
                                                     feature: feature,
                                                     category: category(forReason: reason))
    }

    static func category(forReason reason: String?) -> BookSourceHealthErrorCategory {
        switch reason {
        case "timeout": return .timeout
        case "network": return .network
        case "blocked": return .http403
        case "certificate": return .certificate
        case "auth", "login_required", "paid": return .authentication
        case "rate_limited": return .http429
        case "engine": return .ruleMismatch
        case "unsupported": return .invalidConfiguration
        case "cancelled": return .cancelled
        case "site": return .emptyContent
        default: return .unknown
        }
    }

    private static func record(source: BookSource,
                               outcome: BookSourceHealthOutcome,
                               latencyMs: Int) {
        BookSourceHealthManager.shared.record(sourceID: source.id,
                                              feature: probeFeature(for: source),
                                              outcome: outcome)
    }
}
