import Foundation

/// 书源里可能写成 `@webjs:` 的规则位置。
///
/// 说明：`@webjs:` 不只在正文规则里出现。实际书源里它出现在
/// 搜索地址（页面内签名）、目录地址、详情字段、正文、漫画图片列表等位置。
/// 这张表把「分布」与「支持状态」分开记录，避免出现
/// 「某处静默不生效，用户以为是站点坏了」。
enum WebContextRuleSlot: String, CaseIterable {
    case searchURL
    case exploreURL
    case tocURL
    case chapterList
    case nextTocURL
    case content
    case nextContentURL
    case bookInfoField

    var label: String {
        switch self {
        case .searchURL: return "搜索地址"
        case .exploreURL: return "发现地址"
        case .tocURL: return "目录地址"
        case .chapterList: return "目录列表"
        case .nextTocURL: return "目录翻页"
        case .content: return "正文"
        case .nextContentURL: return "正文翻页"
        case .bookInfoField: return "详情字段"
        }
    }

    /// 已经接入网页上下文的位置。
    static let supported: Set<WebContextRuleSlot> = [.searchURL, .tocURL, .chapterList, .content, .bookInfoField]

    /// 识别到但目前**不走**网页上下文的位置（保持原有同步链路）。
    ///
    /// 这几处都是「翻页 / 发现」类规则：需要把脚本结果当作**后续请求的地址**，
    /// 而分页链路是逐页同步求值的，接入网页上下文要每页再开一次页面上下文，
    /// 收益与风险都不划算。识别出来而不是静默忽略，
    /// 是为了让诊断能直接告诉用户「这条书源为什么没有生效」。
    static let unsupported: Set<WebContextRuleSlot> = [.exploreURL, .nextTocURL, .nextContentURL]
}

/// 书源规则分布审计（纯逻辑，可离线断言）。
///
/// 用途：
/// 1. 单测断言「哪种写法会走网页上下文」；
/// 2. 诊断页告诉用户某条书源依赖了哪些网页上下文规则、是否已支持；
/// 3. 批量导入时统计一批书源里 `@webjs` 的分布（见 `slots(in:)` 的批量入口）。
struct WebContextRuleSurvey {
    let slot: WebContextRuleSlot
    let flavor: WebContextRule.Flavor

    /// 一条书源里所有 `@webjs` 位置。
    static func surveys(in source: BookSource) -> [WebContextRuleSurvey] {
        var result: [WebContextRuleSurvey] = []
        func inspect(_ rule: String?, _ slot: WebContextRuleSlot) {
            guard let rule, let parsed = WebContextRule.parse(rule) else { return }
            result.append(WebContextRuleSurvey(slot: slot, flavor: parsed.flavor))
        }

        inspect(source.searchURL, .searchURL)
        inspect(source.exploreURL, .exploreURL)

        let bookInfo = source.ruleDictionary("ruleBookInfo")
        inspect(bookInfo["tocUrl"], .tocURL)
        let detailFields = ["init", "name", "author", "kind", "intro", "coverUrl", "lastChapter"]
        for field in detailFields {
            inspect(bookInfo[field], .bookInfoField)
        }

        let toc = source.ruleDictionary("ruleToc")
        inspect(toc["chapterList"], .chapterList)
        inspect(toc["nextTocUrl"], .nextTocURL)

        let content = source.ruleDictionary("ruleContent")
        inspect(content["content"], .content)
        inspect(content["nextContentUrl"], .nextContentURL)

        return result
    }

    static func slots(in source: BookSource) -> [WebContextRuleSlot] {
        var seen = Set<WebContextRuleSlot>()
        return surveys(in: source).compactMap { seen.insert($0.slot).inserted ? $0.slot : nil }
    }

    /// 识别到但暂未接入的规则位置。
    static func unsupportedSlots(in source: BookSource) -> [WebContextRuleSlot] {
        slots(in: source).filter { WebContextRuleSlot.unsupported.contains($0) }
    }

    /// 是否完全不需要网页上下文（普通书源必须走这条分支，保持零额外开销）。
    static func needsWebContext(_ source: BookSource) -> Bool {
        !slots(in: source).isEmpty
    }

    /// 批量统计：返回「位置 → 书源数量」。
    static func distribution(in sources: [BookSource]) -> [WebContextRuleSlot: Int] {
        var counter: [WebContextRuleSlot: Int] = [:]
        for source in sources {
            for slot in slots(in: source) {
                counter[slot, default: 0] += 1
            }
        }
        return counter
    }

    /// 一行诊断文案（不含 Cookie 值等敏感内容）。
    static func summary(for source: BookSource) -> String {
        let found = slots(in: source)
        guard !found.isEmpty else { return "未使用网页上下文规则" }
        let supported = found.filter { WebContextRuleSlot.supported.contains($0) }
            .map(\.label).sorted()
        let unsupported = found.filter { WebContextRuleSlot.unsupported.contains($0) }
            .map(\.label).sorted()
        var parts: [String] = []
        if !supported.isEmpty { parts.append("已支持：\(supported.joined(separator: "、"))") }
        if !unsupported.isEmpty { parts.append("未接入：\(unsupported.joined(separator: "、"))") }
        return parts.joined(separator: "；")
    }
}
