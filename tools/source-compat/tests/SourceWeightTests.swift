import Foundation
import SwiftData
import CryptoKit
import JavaScriptCore
import CoreFoundation

extension UnitTests {
    @MainActor
    static func runM25Tests() async {
        print("\n—— M25 书源权重与智能健康调度 ——")

        func m25Source(_ name: String,
                       _ url: String,
                       weight: Int? = nil,
                       enabled: Bool = true) -> BookSource {
            var object: [String: Any] = [
                "bookSourceName": name,
                "bookSourceUrl": url,
                "bookSourceType": 0,
                "searchUrl": url + "/search?q={{key}}",
                "ruleSearch": ["bookList": "class.item"],
                "ruleBookInfo": ["name": "tag.h1@text"],
                "ruleToc": ["chapterList": "class.chapter"],
                "ruleContent": ["content": "id.content@html"]
            ]
            if let weight { object["weight"] = weight }
            let raw = (try? JSONSerialization.data(withJSONObject: object)) ?? Data()
            return BookSource(id: UUID(), name: name, group: "", sourceURL: url, type: 0,
                              enabled: enabled, enabledExplore: false, exploreURL: "",
                              searchURL: url + "/search?q={{key}}", header: "", comment: "",
                              weight: weight ?? 0, lastUpdateTime: 0, importedAt: Date(),
                              collectionName: nil, rawJSON: raw)
        }

        func m25FeatureHealth(successes: Int = 0,
                              failures: Int = 0,
                              consecutiveFailures: Int = 0,
                              consecutiveSuccesses: Int = 0,
                              latency: Double = 0,
                              requiresRecovery: Bool = false,
                              cooldownUntil: Date? = nil,
                              at date: Date) -> BookSourceFeatureHealth {
            var health = BookSourceFeatureHealth()
            health.totalRequests = successes + failures
            health.successes = successes
            health.failures = failures
            health.consecutiveFailures = consecutiveFailures
            health.consecutiveSuccesses = consecutiveSuccesses
            health.lastRequestAt = date
            health.lastSuccessAt = successes > 0 ? date : nil
            health.lastFailureAt = failures > 0 ? date : nil
            health.averageLatencyMs = latency
            health.requiresRecovery = requiresRecovery
            health.cooldownUntil = cooldownUntil
            health.recentOutcomes = Array(repeating: BookSourceRecentOutcome(date: date, success: true),
                                          count: successes)
                + Array(repeating: BookSourceRecentOutcome(date: date, success: false),
                        count: failures)
            return health
        }

        func m25OutcomeTag(_ outcome: BookSourceHealthOutcome) -> String {
            switch outcome {
            case .success: return "success"
            case .failure(let category): return "failure:\(category.rawValue)"
            case .ignored(let category): return "ignored:\(category.rawValue)"
            }
        }

        // 原生权重识别：只认 weight，不把 sourceWeight / customOrder 当权重。
        let nativeWeightPayload: [String: Any] = [
            "bookSourceName": "权重识别源",
            "bookSourceUrl": "https://m25-weight.example",
            "weight": 72,
            "sourceWeight": 99,
            "customOrder": 5
        ]
        let nativeWeightRaw = (try? JSONSerialization.data(withJSONObject: nativeWeightPayload)) ?? Data()
        check("M25 读取原生 weight 字段",
              "\(BookSourceWeightRules.nativeWeight(inJSON: nativeWeightRaw) ?? -1)",
              "72")
        let noWeightRaw = Data(#"{"bookSourceName":"无权重","bookSourceUrl":"https://m25-noweight.example"}"#.utf8)
        check("M25 缺省 weight 返回 nil",
              BookSourceWeightRules.nativeWeight(inJSON: noWeightRaw) == nil ? "nil" : "unexpected",
              "nil")
        let unknownFieldRaw = Data(#"{"sourceWeight":90,"customOrder":20}"#.utf8)
        check("M25 未知扩展字段不误认为权重",
              BookSourceWeightRules.nativeWeight(inJSON: unknownFieldRaw) == nil ? "nil" : "unexpected",
              "nil")
        let clampedRaw = Data(#"{"weight":150}"#.utf8)
        check("M25 超范围原生权重截断到 99",
              "\(BookSourceWeightRules.nativeWeight(inJSON: clampedRaw) ?? -1)",
              "99")

        // 权重优先级：原生权重为默认；系统默认/自定义只有用户显式选择才覆盖。
        let weightSource = m25Source("权重源", "https://m25-priority.example", weight: 80)
        check("M25 默认使用原生权重",
              "\(BookSourceWeightRules.effectiveWeight(for: weightSource, preference: nil))",
              "80")
        let systemDefaultWeight = BookSourceWeightRules.effectiveWeight(
            for: weightSource,
            preference: BookSourceWeightPreference(mode: .systemDefault))
        let customOverrideWeight = BookSourceWeightRules.effectiveWeight(
            for: weightSource,
            preference: BookSourceWeightPreference(mode: .custom, customWeight: 25))
        let fallbackWeight = BookSourceWeightRules.effectiveWeight(
            for: m25Source("无原生权重", "https://m25-fallback.example"),
            preference: nil)
        check("M25 显式选择系统默认权重覆盖原生", "\(systemDefaultWeight)", "0")
        check("M25 显式自定义权重覆盖原生", "\(customOverrideWeight)", "25")
        check("M25 无原生权重回退系统默认", "\(fallbackWeight)", "0")

        // 自定义权重独立持久化、重启恢复、恢复默认。
        let weightStateDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("m25-weights-\(UUID().uuidString)", isDirectory: true)
        let weightStoreA = BookSourceWeightStore(directory: weightStateDir)
        let weightID = UUID()
        check("M25 自定义权重默认跟随原生",
              weightStoreA.preference(for: weightID).mode.rawValue,
              "native")
        weightStoreA.setPreference(BookSourceWeightPreference(mode: .custom, customWeight: 120),
                                   for: weightID)
        check("M25 自定义权重范围截断",
              "\(weightStoreA.preference(for: weightID).customWeight)",
              "99")
        weightStoreA.flush()
        let weightStoreB = BookSourceWeightStore(directory: weightStateDir)
        check("M25 自定义权重重启保留",
              "\(weightStoreB.preference(for: weightID).mode.rawValue)-\(weightStoreB.preference(for: weightID).customWeight)",
              "custom-99")
        weightStoreB.reset(weightID)
        weightStoreB.flush()
        check("M25 恢复默认权重清空覆盖",
              BookSourceWeightStore(directory: weightStateDir).preference(for: weightID).mode.rawValue,
              "native")
        try? FileManager.default.removeItem(at: weightStateDir)

        // 健康度状态机：单次失败不降级，两次降级，三次冷却，冷却后逐步恢复。
        let healthDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("m25-health-\(UUID().uuidString)", isDirectory: true)
        let clock = M25TestClock(Date(timeIntervalSince1970: 2_000_000))
        let health = BookSourceHealthManager(directory: healthDir, now: { clock.now })
        let healthID = UUID()
        check("M25 首次请求前状态未知",
              health.status(sourceID: healthID, feature: .search).rawValue,
              "unknown")
        health.record(sourceID: healthID, feature: .search, outcome: .success(latencyMs: 120))
        check("M25 首次成功进入正常",
              health.status(sourceID: healthID, feature: .search).rawValue,
              "healthy")
        let firstFailID = UUID()
        health.record(sourceID: firstFailID, feature: .search, outcome: .failure(.timeout))
        check("M25 首次失败显示降级而不是未检测",
              health.status(sourceID: firstFailID, feature: .search).rawValue,
              "degraded")
        check("M25 成功记录最近成功时间",
              health.featureHealth(sourceID: healthID, feature: .search)?.lastSuccessAt != nil ? "yes" : "no",
              "yes")
        health.record(sourceID: healthID, feature: .search, outcome: .failure(.timeout))
        check("M25 单次失败不立即降级",
              health.status(sourceID: healthID, feature: .search).rawValue,
              "healthy")
        health.record(sourceID: healthID, feature: .search, outcome: .failure(.timeout))
        check("M25 连续两次失败进入降级",
              health.status(sourceID: healthID, feature: .search).rawValue,
              "degraded")
        health.record(sourceID: healthID, feature: .search, outcome: .failure(.http403))
        check("M25 连续三次失败进入冷却",
              health.status(sourceID: healthID, feature: .search).rawValue,
              "coolingDown")
        check("M25 连续失败累计成功/失败次数",
              "\(health.featureHealth(sourceID: healthID, feature: .search)?.successes ?? -1)/\(health.featureHealth(sourceID: healthID, feature: .search)?.failures ?? -1)",
              "1/3")
        clock.advance(301)
        check("M25 冷却结束后回到降级可尝试",
              health.status(sourceID: healthID, feature: .search).rawValue,
              "degraded")
        health.record(sourceID: healthID, feature: .search, outcome: .success(latencyMs: 80))
        check("M25 恢复期一次成功仍为降级",
              health.status(sourceID: healthID, feature: .search).rawValue,
              "degraded")
        health.record(sourceID: healthID, feature: .search, outcome: .success(latencyMs: 90))
        check("M25 连续成功恢复健康",
              health.status(sourceID: healthID, feature: .search).rawValue,
              "healthy")

        // 冷却时间逐步递增。
        let coolID = UUID()
        for _ in 0..<3 {
            health.record(sourceID: coolID, feature: .toc, outcome: .failure(.http5xx))
        }
        let firstCooldown = health.featureHealth(sourceID: coolID, feature: .toc)?
            .cooldownUntil?.timeIntervalSince(clock.now) ?? -1
        clock.advance(301)
        health.record(sourceID: coolID, feature: .toc, outcome: .failure(.http5xx))
        let secondCooldown = health.featureHealth(sourceID: coolID, feature: .toc)?
            .cooldownUntil?.timeIntervalSince(clock.now) ?? -1
        check("M25 首次冷却约 5 分钟",
              abs(firstCooldown - 300) < 2 ? "ok" : "\(firstCooldown)",
              "ok")
        check("M25 再次失败冷却时间递增",
              secondCooldown > firstCooldown ? "ok" : "\(secondCooldown)",
              "ok")
        check("M25 冷却后再次失败重新进入冷却",
              health.status(sourceID: coolID, feature: .toc).rawValue,
              "coolingDown")

        // 中性错误不惩罚：取消、离线、DNS、429、鉴权、缺规则。
        let neutralID = UUID()
        health.record(error: CancellationError(), sourceID: neutralID, feature: .search, latencyMs: 1)
        health.record(error: URLError(.notConnectedToInternet), sourceID: neutralID,
                      feature: .search, latencyMs: 1)
        health.record(error: URLError(.cannotFindHost), sourceID: neutralID,
                      feature: .search, latencyMs: 1)
        health.record(error: BookSourceNetworkError.httpStatus(429), sourceID: neutralID,
                      feature: .search, latencyMs: 1)
        health.record(error: BookSourceNetworkError.httpStatus(401), sourceID: neutralID,
                      feature: .search, latencyMs: 1)
        health.record(error: BookSourceServiceError.noSearchRule, sourceID: neutralID,
                      feature: .search, latencyMs: 1)
        let neutralHealth = health.featureHealth(sourceID: neutralID, feature: .search)
        check("M25 中性错误不计失败",
              "\(neutralHealth?.failures ?? -1)-\(neutralHealth?.ignored ?? -1)",
              "0-6")
        check("M25 中性错误不降级",
              health.status(sourceID: neutralID, feature: .search).rawValue,
              "unknown")

        // 错误分类覆盖 403 / 500 / 超时 / 规则 / 空正文 / 空搜索。
        check("M25 403 归因为 http403",
              m25OutcomeTag(BookSourceHealthClassifier.outcome(
                  for: BookSourceNetworkError.httpStatus(403), feature: .search, latencyMs: 1)),
              "failure:http403")
        check("M25 500 归因为 http5xx",
              m25OutcomeTag(BookSourceHealthClassifier.outcome(
                  for: BookSourceNetworkError.httpStatus(500), feature: .search, latencyMs: 1)),
              "failure:http5xx")
        check("M25 超时归因为 timeout",
              m25OutcomeTag(BookSourceHealthClassifier.outcome(
                  for: BookSourceNetworkError.timeout, feature: .content, latencyMs: 1)),
              "failure:timeout")
        check("M25 规则失败归因为 ruleMismatch",
              m25OutcomeTag(BookSourceHealthClassifier.outcome(
                  for: BookSourceServiceError.ruleFailed("x"), feature: .content, latencyMs: 1)),
              "failure:ruleMismatch")
        check("M25 搜索无结果是中性事件",
              m25OutcomeTag(BookSourceHealthClassifier.outcome(
                  for: BookSourceServiceError.emptyResult, feature: .search, latencyMs: 1)),
              "ignored:emptyContent")
        check("M25 正文为空计为失败",
              m25OutcomeTag(BookSourceHealthClassifier.outcome(
                  for: BookSourceServiceError.emptyResult, feature: .content, latencyMs: 1)),
              "failure:emptyContent")
        check("M25 设备离线归因为中性离线",
              m25OutcomeTag(BookSourceHealthClassifier.outcome(
                  for: URLError(.notConnectedToInternet), feature: .search, latencyMs: 1)),
              "ignored:offline")
        check("M25 DNS 失败归因为中性 DNS",
              m25OutcomeTag(BookSourceHealthClassifier.outcome(
                  for: URLError(.dnsLookupFailed), feature: .search, latencyMs: 1)),
              "ignored:dns")
        check("M25 HTTP 429 归因为中性限流",
              m25OutcomeTag(BookSourceHealthClassifier.outcome(
                  for: BookSourceNetworkError.httpStatus(429), feature: .search, latencyMs: 1)),
              "ignored:http429")

        // 功能独立性。
        let featureID = UUID()
        health.record(sourceID: featureID, feature: .search, outcome: .success(latencyMs: 50))
        health.record(sourceID: featureID, feature: .content, outcome: .failure(.emptyContent))
        health.record(sourceID: featureID, feature: .content, outcome: .failure(.emptyContent))
        check("M25 搜索成功不被正文失败污染",
              health.status(sourceID: featureID, feature: .search).rawValue,
              "healthy")
        check("M25 正文失败独立降级",
              health.status(sourceID: featureID, feature: .content).rawValue,
              "degraded")
        let comicHealthID = UUID()
        health.record(sourceID: comicHealthID, feature: .comicDetail, outcome: .success(latencyMs: 40))
        health.record(sourceID: comicHealthID, feature: .comicContent, outcome: .failure(.emptyContent))
        health.record(sourceID: comicHealthID, feature: .comicContent, outcome: .failure(.emptyContent))
        check("M25 漫画详情成功不被图片列表失败污染",
              "\(health.status(sourceID: comicHealthID, feature: .comicDetail).rawValue)-\(health.status(sourceID: comicHealthID, feature: .comicContent).rawValue)",
              "healthy-degraded")
        let imageOnlyID = UUID()
        health.record(sourceID: imageOnlyID, feature: .comicDetail, outcome: .success(latencyMs: 40))
        health.record(sourceID: imageOnlyID, feature: .image, outcome: .failure(.http403))
        health.record(sourceID: imageOnlyID, feature: .image, outcome: .failure(.http403))
        check("M25 图片失败不拖累书源整体健康",
              health.overallStatus(sourceID: imageOnlyID, enabled: true).rawValue,
              "healthy")
        let imageOnlyNoCoreID = UUID()
        health.record(sourceID: imageOnlyNoCoreID, feature: .image, outcome: .failure(.http403))
        health.record(sourceID: imageOnlyNoCoreID, feature: .image, outcome: .failure(.http403))
        check("M25 仅图片维度不决定整体健康",
              health.overallStatus(sourceID: imageOnlyNoCoreID, enabled: true).rawValue,
              "unknown")
        // 漫画源不因小说正文失败而降级；小说源只有目录 / 正文失败才降级。
        let comicNovelContentFailID = UUID()
        health.record(sourceID: comicNovelContentFailID, feature: .content, outcome: .failure(.emptyContent))
        health.record(sourceID: comicNovelContentFailID, feature: .content, outcome: .failure(.emptyContent))
        check("M25 漫画源小说正文失败不降级",
              health.overallStatus(sourceID: comicNovelContentFailID, enabled: true, kind: .comic).rawValue,
              "unknown")
        health.record(sourceID: comicNovelContentFailID, feature: .comicContent, outcome: .success(latencyMs: 50))
        check("M25 漫画源正文正常即正常",
              health.overallStatus(sourceID: comicNovelContentFailID, enabled: true, kind: .comic).rawValue,
              "healthy")

        let novelSearchFailID = UUID()
        health.record(sourceID: novelSearchFailID, feature: .search, outcome: .failure(.timeout))
        health.record(sourceID: novelSearchFailID, feature: .search, outcome: .failure(.timeout))
        health.record(sourceID: novelSearchFailID, feature: .bookInfo, outcome: .failure(.ruleMismatch))
        health.record(sourceID: novelSearchFailID, feature: .bookInfo, outcome: .failure(.ruleMismatch))
        health.record(sourceID: novelSearchFailID, feature: .toc, outcome: .success(latencyMs: 40))
        health.record(sourceID: novelSearchFailID, feature: .content, outcome: .success(latencyMs: 60))
        check("M25 小说源搜索与详情失败不降级",
              health.overallStatus(sourceID: novelSearchFailID, enabled: true, kind: .novel).rawValue,
              "healthy")
        health.record(sourceID: novelSearchFailID, feature: .toc, outcome: .failure(.emptyContent))
        health.record(sourceID: novelSearchFailID, feature: .toc, outcome: .failure(.emptyContent))
        check("M25 小说源目录失败才降级",
              health.overallStatus(sourceID: novelSearchFailID, enabled: true, kind: .novel).rawValue,
              "degraded")

        // 卡在发现 / 搜索、根本没请求到目录与正文：属于进不到正文，判为降级。
        let stuckAtSearchID = UUID()
        health.record(sourceID: stuckAtSearchID, feature: .search, outcome: .failure(.ruleMismatch))
        health.record(sourceID: stuckAtSearchID, feature: .search, outcome: .failure(.ruleMismatch))
        check("M25 卡在搜索未到正文判为降级",
              health.overallStatus(sourceID: stuckAtSearchID, enabled: true, kind: .novel).rawValue,
              "degraded")
        let stuckAtExploreID = UUID()
        health.record(sourceID: stuckAtExploreID, feature: .explore, outcome: .failure(.emptyContent))
        health.record(sourceID: stuckAtExploreID, feature: .explore, outcome: .failure(.emptyContent))
        check("M25 卡在发现未到正文判为降级",
              health.overallStatus(sourceID: stuckAtExploreID, enabled: true, kind: .novel).rawValue,
              "degraded")
        let stuckComicID = UUID()
        health.record(sourceID: stuckComicID, feature: .comicDetail, outcome: .failure(.ruleMismatch))
        health.record(sourceID: stuckComicID, feature: .comicDetail, outcome: .failure(.ruleMismatch))
        check("M25 漫画卡在详情判为降级",
              health.overallStatus(sourceID: stuckComicID, enabled: true, kind: .comic).rawValue,
              "degraded")

        // 规范：长时间未使用回归 Unknown；持久化重启保留；重置与删除清理。
        let staleID = UUID()
        health.record(sourceID: staleID, feature: .explore, outcome: .success(latencyMs: 20))
        clock.advance(15 * 24 * 60 * 60)
        check("M25 长时间未使用回归未知",
              health.status(sourceID: staleID, feature: .explore).rawValue,
              "unknown")
        health.flush()
        let reloadedHealth = BookSourceHealthManager(directory: healthDir, now: { clock.now })
        check("M25 健康记录重启后保留",
              "\(reloadedHealth.featureHealth(sourceID: healthID, feature: .search)?.successes ?? -1)",
              "3")
        reloadedHealth.reset(sourceID: healthID)
        reloadedHealth.reset(sourceID: healthID, feature: .image)
        check("M25 重置健康记录清空",
              reloadedHealth.record(for: healthID) == nil ? "cleared" : "kept",
              "cleared")
        try? FileManager.default.removeItem(at: healthDir)

        // 调度排序：健康优先、权重次之、稳定性再次、同层保持原顺序。
        let now = Date(timeIntervalSince1970: 3_000_000)
        let lowWeight = m25Source("低权重", "https://m25-sched-low.example", weight: 10)
        let highWeight = m25Source("高权重", "https://m25-sched-high.example", weight: 80)
        let midWeight = m25Source("中权重", "https://m25-sched-mid.example", weight: 40)
        let weightOrder = BookSourceScheduler.ordered(
            [lowWeight, highWeight, midWeight],
            feature: .search,
            preferences: [:],
            records: [:],
            now: now)
        check("M25 同健康状态按原生权重降序",
              weightOrder.map(\.name).joined(separator: "|"),
              "高权重|中权重|低权重")

        let healthyRecord = BookSourceHealthRecord(
            sourceID: lowWeight.id,
            features: [.search: m25FeatureHealth(successes: 1, consecutiveSuccesses: 1, at: now)])
        let degradedRecord = BookSourceHealthRecord(
            sourceID: highWeight.id,
            features: [.search: m25FeatureHealth(failures: 2,
                                                 consecutiveFailures: 2,
                                                 requiresRecovery: true,
                                                 at: now)])
        let healthOrder = BookSourceScheduler.ordered(
            [highWeight, lowWeight],
            feature: .search,
            preferences: [:],
            records: [lowWeight.id: healthyRecord, highWeight.id: degradedRecord],
            now: now)
        check("M25 正常书源优先于高权重异常书源",
              healthOrder.first?.name ?? "",
              "低权重")

        let customPrefs: [UUID: BookSourceWeightPreference] = [
            lowWeight.id: BookSourceWeightPreference(mode: .custom, customWeight: 90),
            highWeight.id: BookSourceWeightPreference(mode: .systemDefault)
        ]
        let customOrder = BookSourceScheduler.ordered(
            [highWeight, midWeight, lowWeight],
            feature: .search,
            preferences: customPrefs,
            records: [:],
            now: now)
        check("M25 自定义权重覆盖原生权重",
              customOrder.first?.name ?? "",
              "低权重")
        check("M25 系统默认权重覆盖原生权重",
              customOrder.last?.name ?? "",
              "高权重")

        let disabledSource = m25Source("禁用源", "https://m25-sched-off.example",
                                       weight: 99, enabled: false)
        let autoOrder = BookSourceScheduler.ordered(
            [disabledSource, lowWeight],
            feature: .search,
            preferences: [:],
            records: [:],
            now: now)
        check("M25 禁用书源不参与自动调度",
              autoOrder.contains { $0.id == disabledSource.id } ? "included" : "excluded",
              "excluded")
        let managementOrder = BookSourceScheduler.orderedForManagement(
            [disabledSource, lowWeight],
            feature: nil,
            weights: BookSourceWeightStore(directory: FileManager.default.temporaryDirectory
                .appendingPathComponent("m25-mgmt-\(UUID().uuidString)", isDirectory: true)),
            health: BookSourceHealthManager(directory: FileManager.default.temporaryDirectory
                .appendingPathComponent("m25-mgmt-h-\(UUID().uuidString)", isDirectory: true),
                now: { now }),
            now: now)
        check("M25 管理页保留禁用源并排在末尾",
              managementOrder.last?.id == disabledSource.id ? "last" : "not-last",
              "last")

        let stableA = m25Source("稳定A", "https://m25-stable-a.example", weight: 30)
        let stableB = m25Source("稳定B", "https://m25-stable-b.example", weight: 30)
        let stableC = m25Source("稳定C", "https://m25-stable-c.example", weight: 30)
        let m25StableOrder = BookSourceScheduler.ordered(
            [stableC, stableA, stableB],
            feature: .search,
            preferences: [:],
            records: [:],
            now: now)
        check("M25 相同权重保持原顺序",
              m25StableOrder.map(\.name).joined(separator: "|"),
              "稳定C|稳定A|稳定B")

        let rateGood = m25Source("高成功率", "https://m25-rate-good.example", weight: 30)
        let rateBad = m25Source("低成功率", "https://m25-rate-bad.example", weight: 30)
        let rateRecords = [
            rateGood.id: BookSourceHealthRecord(
                sourceID: rateGood.id,
                features: [.search: m25FeatureHealth(successes: 4, failures: 1,
                                                     consecutiveSuccesses: 1,
                                                     latency: 900, at: now)]),
            rateBad.id: BookSourceHealthRecord(
                sourceID: rateBad.id,
                features: [.search: m25FeatureHealth(successes: 1, failures: 1,
                                                     consecutiveSuccesses: 1,
                                                     latency: 10, at: now)])
        ]
        let rateOrder = BookSourceScheduler.ordered(
            [rateBad, rateGood],
            feature: .search,
            preferences: [:],
            records: rateRecords,
            now: now)
        check("M25 成功率优先于响应速度",
              rateOrder.first?.id == rateGood.id ? "good" : "bad",
              "good")

        let featureA = m25Source("搜索健康", "https://m25-feature-a.example", weight: 30)
        let featureB = m25Source("正文故障", "https://m25-feature-b.example", weight: 30)
        let featureRecords = [
            featureA.id: BookSourceHealthRecord(
                sourceID: featureA.id,
                features: [.search: m25FeatureHealth(successes: 1, consecutiveSuccesses: 1, at: now)]),
            featureB.id: BookSourceHealthRecord(
                sourceID: featureB.id,
                features: [.content: m25FeatureHealth(failures: 2, consecutiveFailures: 2, at: now)])
        ]
        let searchScheduled = BookSourceScheduler.ordered(
            [featureB, featureA],
            feature: .search,
            preferences: [:],
            records: featureRecords,
            now: now)
        let contentScheduled = BookSourceScheduler.ordered(
            [featureA, featureB],
            feature: .content,
            preferences: [:],
            records: featureRecords,
            now: now)
        check("M25 按功能维度选择健康来源",
              "\(searchScheduled.first?.id == featureA.id)-\(contentScheduled.first?.id == featureA.id)",
              "true-true")

        // 导入、导出、覆盖更新：原生权重保留，不把自定义覆盖写进书源 JSON。
        let importDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("m25-import-\(UUID().uuidString)", isDirectory: true)
        let importPayload: [[String: Any]] = [
            [
                "bookSourceName": "权重源甲",
                "bookSourceUrl": "https://m25-import-a.example",
                "bookSourceType": 0,
                "searchUrl": "https://m25-import-a.example/s?q={{key}}",
                "ruleSearch": ["bookList": "class.item"],
                "weight": 77
            ],
            [
                "bookSourceName": "权重源乙",
                "bookSourceUrl": "https://m25-import-b.example",
                "bookSourceType": 0,
                "searchUrl": "https://m25-import-b.example/s?q={{key}}",
                "ruleSearch": ["bookList": "class.item"]
            ]
        ]
        let importData = (try? JSONSerialization.data(withJSONObject: importPayload)) ?? Data()
        await MainActor.run {
            let store = BookSourceStore(directory: importDir)
            let importer = BookSourceImporter(store: store)
            guard let preview = try? BookSourceParser.parse(data: importData, origin: "m25.json") else {
                check("M25 书源权重测试可解析", "parse-failed", "ok")
                return
            }
            let outcome = importer.commit(preview: preview,
                                          selected: Set(preview.sources.map(\.id)),
                                          policy: .skip)
            check("M25 权重书源导入两条", "\(outcome.added)", "2")
            let importedA = store.sources.first { $0.sourceURL == "https://m25-import-a.example" }
            let importedB = store.sources.first { $0.sourceURL == "https://m25-import-b.example" }
            check("M25 导入保留原生权重",
                  "\(importedA?.weight ?? -1)-\(importedB?.weight ?? -1)",
                  "77-0")

            let exportData = (try? BookSourceMaintenance.exportData(sources: store.sources)) ?? Data()
            let exported = ((try? JSONSerialization.jsonObject(with: exportData)) as? [[String: Any]]) ?? []
            let exportedA = exported.first { ($0["bookSourceUrl"] as? String) == "https://m25-import-a.example" }
            check("M25 导出保留原生权重",
                  "\(exportedA?["weight"] as? Int ?? -1)",
                  "77")

            weightStoreA.setPreference(BookSourceWeightPreference(mode: .custom, customWeight: 11),
                                       for: importedA?.id ?? UUID())
            let exportAfterOverride = (try? BookSourceMaintenance.exportData(sources: store.sources)) ?? Data()
            let exportedAfter = ((try? JSONSerialization.jsonObject(with: exportAfterOverride)) as? [[String: Any]]) ?? []
            let exportedAAfter = exportedAfter.first { ($0["bookSourceUrl"] as? String) == "https://m25-import-a.example" }
            check("M25 自定义权重不写入导出 JSON",
                  "\(exportedAAfter?["weight"] as? Int ?? -1)",
                  "77")

            // 覆盖导入：新定义没写 weight 时保留旧权重；写了新 weight 时更新。
            let updateWithoutWeight: [[String: Any]] = [
                [
                    "bookSourceName": "权重源甲更新",
                    "bookSourceUrl": "https://m25-import-a.example",
                    "bookSourceType": 0,
                    "searchUrl": "https://m25-import-a.example/s?q={{key}}",
                    "ruleSearch": ["bookList": "class.item"]
                ]
            ]
            if let data = try? JSONSerialization.data(withJSONObject: updateWithoutWeight),
               let preview = try? BookSourceParser.parse(data: data, origin: "update.json") {
                importer.commit(preview: preview,
                                selected: Set(preview.sources.map(\.id)),
                                policy: .overwrite)
            }
            let afterUpdate = store.sources.first { $0.sourceURL == "https://m25-import-a.example" }
            check("M25 覆盖更新不丢失原权重",
                  "\(afterUpdate?.weight ?? -1)-\(BookSourceWeightRules.nativeWeight(of: afterUpdate ?? importedA!) ?? -1)",
                  "77-77")

            let updateWithWeight: [[String: Any]] = [
                [
                    "bookSourceName": "权重源甲再更新",
                    "bookSourceUrl": "https://m25-import-a.example",
                    "bookSourceType": 0,
                    "searchUrl": "https://m25-import-a.example/s?q={{key}}",
                    "ruleSearch": ["bookList": "class.item"],
                    "weight": 88
                ]
            ]
            if let data = try? JSONSerialization.data(withJSONObject: updateWithWeight),
               let preview = try? BookSourceParser.parse(data: data, origin: "update2.json") {
                importer.commit(preview: preview,
                                selected: Set(preview.sources.map(\.id)),
                                policy: .overwrite)
            }
            let afterWeightUpdate = store.sources.first { $0.sourceURL == "https://m25-import-a.example" }
            check("M25 覆盖更新保留新权重",
                  "\(afterWeightUpdate?.weight ?? -1)",
                  "88")
            check("M25 覆盖更新保留书源标识",
                  afterWeightUpdate?.id == importedA?.id ? "kept" : "changed",
                  "kept")
        }
        try? FileManager.default.removeItem(at: importDir)

        // 多书源搜索按调度顺序执行；单个失败不阻断其他书源。
        let searchHigh = m25Source("M25搜索高权", "https://m25-run-high.example", weight: 80)
        let searchMid = m25Source("M25搜索中权", "https://m25-run-mid.example", weight: 40)
        let searchLow = m25Source("M25搜索低权", "https://m25-run-low.example", weight: 10)
        for source in [searchHigh, searchMid, searchLow] {
            BookSourceWeightStore.shared.reset(source.id)
            BookSourceHealthManager.shared.remove(sourceID: source.id)
        }
        let runOrder = SearchCallOrder()
        let scheduledRun = await MultiSourceSearchEngine.run(
            keyword: "测试",
            sources: [searchLow, searchMid, searchHigh],
            maxConcurrent: 1,
            searcher: { source, _ in
                await runOrder.record(source.name)
                if source.id == searchHigh.id {
                    throw URLError(.timedOut)
                }
                return [RemoteBook(sourceID: source.id, name: "结果", author: "作者",
                                   kind: "", intro: "", coverURL: "",
                                   bookURL: source.sourceURL + "/book/1", lastChapter: "")]
            })
        let runNames = await runOrder.names
        check("M25 搜索按权重顺序下发",
              runNames.joined(separator: "|"),
              "M25搜索高权|M25搜索中权|M25搜索低权")
        check("M25 搜索单源失败不影响其他源",
              "\(scheduledRun.results.count)-\(scheduledRun.failed)-\(scheduledRun.succeeded)",
              "3-1-2")
        check("M25 搜索结果保持调度顺序",
              scheduledRun.results.map(\.sourceName).joined(separator: "|"),
              "M25搜索高权|M25搜索中权|M25搜索低权")
        for source in [searchHigh, searchMid, searchLow] {
            BookSourceWeightStore.shared.reset(source.id)
            BookSourceHealthManager.shared.remove(sourceID: source.id)
        }

        // 换源候选按调度排序，且当前手动来源绝不会被当作自动替换目标。
        let manualCurrent = m25Source("手动来源", "https://m25-manual-current.example", weight: 99)
        let switchHigh = m25Source("换源高权", "https://m25-switch-high.example", weight: 70)
        let switchLow = m25Source("换源低权", "https://m25-switch-low.example", weight: 20)
        BookSourceWeightStore.shared.reset(switchHigh.id)
        BookSourceWeightStore.shared.reset(switchLow.id)
        BookSourceWeightStore.shared.setPreference(
            BookSourceWeightPreference(mode: .native), for: switchHigh.id)
        let switchOrder = RemoteSourceSwitchService.candidateSources(
            all: [manualCurrent, switchLow, switchHigh],
            excludingSourceURL: manualCurrent.sourceURL)
        check("M25 换源候选按调度权重排序",
              switchOrder.first?.name ?? "",
              "换源高权")
        check("M25 手动当前来源不被自动列入替换",
              switchOrder.contains { $0.sourceURL == manualCurrent.sourceURL } ? "included" : "excluded",
              "excluded")
        BookSourceWeightStore.shared.reset(switchHigh.id)
        BookSourceWeightStore.shared.reset(switchLow.id)
    }
}
