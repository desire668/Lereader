import Foundation

/// `@webjs:` 规则：脚本必须在**真实网页上下文**（WKWebView）里执行，而不是 JSContext。
///
/// 与 `@js:` / `<js>` 的分界（不改写规则，只做识别）：
/// - `@js:`：纯计算，可用 `java.ajax` 同步取数据，但没有 `document` / `location` / Cookie；
/// - `@webjs:`：需要页面本身（DOM、location、站点自己写进页面的凭证、同步 XHR）。
///
/// 解析规则保持极简：只认前缀与 `<webjs>` 包裹两种写法，其余一律返回 nil，
/// 避免把普通规则误判成网页上下文规则（误判会平白多开一个 WebView）。
struct WebContextRule: Equatable {
    /// 前缀写法，用于诊断与错误提示。
    enum Flavor: String, Equatable {
        /// `@webjs:...`（阅读 Max 与部分阅读 3.0 书源的写法，大小写不敏感）
        case prefixed = "@webjs:"
        /// `<webjs>...</webjs>`（与 `<js>` 对称的包裹写法）
        case block = "<webjs>"
    }

    /// 脚本本体（已剥离前缀 / 包裹标签）。
    let body: String
    let flavor: Flavor
    /// 原始规则文本（诊断用，保留用户书写形态）。
    let raw: String

    static let prefix = "@webjs:"
    static let openTag = "<webjs>"
    static let closeTag = "</webjs>"

    /// 识别网页上下文规则。空白脚本视为「等同于空规则」，返回 nil 让调用方走原有空值分支。
    static func parse(_ rule: String) -> WebContextRule? {
        let trimmed = rule.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let lower = trimmed.lowercased()
        if lower.hasPrefix(prefix) {
            let body = String(trimmed.dropFirst(prefix.count))
            guard !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            return WebContextRule(body: body, flavor: .prefixed, raw: trimmed)
        }
        if lower.hasPrefix(openTag) {
            var body = String(trimmed.dropFirst(openTag.count))
            if let end = body.lowercased().range(of: closeTag) {
                body = String(body[..<end.lowerBound])
            }
            guard !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            return WebContextRule(body: body, flavor: .block, raw: trimmed)
        }
        return nil
    }

    static func isWebContextRule(_ rule: String) -> Bool {
        parse(rule) != nil
    }

    /// 规则里是否夹带了 `@webjs:`（仅是诊断用：整条规则链里出现网页上下文段时，
    /// 诊断报告要提示「该规则无法离线求值」，而不是简单报「选择器命中 0 项」）。
    static func containsWebContext(_ rule: String) -> Bool {
        rule.lowercased().contains(prefix)
    }

    /// 脚本字面量里是否依赖浏览器环境（诊断 / 测试用，不参与执行决策）。
    var needsBrowserGlobals: Bool {
        let lower = body.lowercased()
        let markers = ["document.", "location.", "window.", "xmlhttprequest", "fetch(",
                       "document.cookie", "${document", "getelementsby"]
        return markers.contains { lower.contains($0) }
    }
}

/// 网页上下文规则要在「哪一页」上执行。
///
/// 书源的一条规则可能出现在搜索、目录、正文任意一层，页面地址的来源因此不同。
/// 这里把「候选地址 → 第一个可用地址」的判定集中一处，避免各调用点各写一套兜底顺序。
enum WebContextPage {
    /// 页面地址候选顺序：章节页 → 书籍详情页 → 书源首页。
    ///
    /// 正文规则绝大多数需要章节页（凭证是在章节页续期的）；搜索 / 分类规则没有章节，
    /// 退到书源首页；详情规则退到书籍页。顺序固定，测试可断言。
    static let candidateOrder = ["chapter", "book", "source"]

    /// 解析页面地址。全部候选都不可用时返回 nil。
    static func resolve(chapterURL: String = "",
                        bookURL: String = "",
                        sourceURL: String = "") -> String? {
        for candidate in [chapterURL, bookURL, sourceURL] {
            let trimmed = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, let url = normalize(trimmed) else { continue }
            return url.absoluteString
        }
        return nil
    }

    /// 规范化页面地址：去掉 fragment（同一页的不同锚点不应触发重新加载）。
    ///
    /// 相对地址在这里补全不了（没有 base），一律返回 nil，由调用方回退到下一候选。
    static func normalize(_ urlString: String) -> URL? {
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.hasPrefix("#") { return nil }
        guard var components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = components.host, !host.isEmpty else { return nil }
        components.fragment = nil
        components.scheme = scheme
        return components.url
    }

    /// 页面复用键：协议 + 主机 + 端口 + 路径 + 查询，忽略 fragment。
    ///
    /// 值相同即认为「同一个页面上下文」，可以直接复用已加载的 WebView；
    /// 连续章节常来自同一接口页，复用能省掉一次页面加载。
    static func reuseKey(_ urlString: String) -> String {
        guard let url = normalize(urlString) else {
            return urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        var key = "\(url.scheme ?? "https")://\(url.host ?? "")"
        if let port = url.port { key += ":\(port)" }
        key += url.path.isEmpty ? "/" : url.path
        if let query = url.query, !query.isEmpty { key += "?\(query)" }
        return key
    }

    static func shouldReuse(loaded: String?, requested: String) -> Bool {
        guard let loaded, !loaded.isEmpty else { return false }
        return reuseKey(loaded) == reuseKey(requested)
    }
}
