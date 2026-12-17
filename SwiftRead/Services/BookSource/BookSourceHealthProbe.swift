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

    private static func record(source: BookSource,
                               outcome: BookSourceHealthOutcome,
                               latencyMs: Int) {
        BookSourceHealthManager.shared.record(sourceID: source.id,
                                              feature: probeFeature(for: source),
                                              outcome: outcome)
    }
}
