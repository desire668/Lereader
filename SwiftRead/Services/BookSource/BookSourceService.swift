import Foundation

/// 发现 / 搜索 / 详情页的远程书籍（不会自动写入本地书架）。
struct RemoteBook: Identifiable, Hashable, Sendable {
    /// 书源内唯一：不同书源的同名书必须区分开。
    var id: String { "\(sourceID.uuidString)#\(bookURL.isEmpty ? name + author : bookURL)" }
    let sourceID: UUID
    let name: String
    let author: String
    let kind: String
    let intro: String
    let coverURL: String
    let bookURL: String
    let lastChapter: String
    /// `bookUrl` 规则返回 `{url, method, body}` 对象时，详情/目录/正文都按这份请求执行。
    var requestSpec: LegadoRequestSpec? = nil

    var displayAuthor: String {
        author.trimmingCharacters(in: .whitespaces).isEmpty ? "未知作者" : author
    }
}

struct RemoteChapter: Identifiable, Hashable, Sendable {
    /// 章节唯一标识。
    ///
    /// 不能只用 URL：像松鹤阅读这种接口型书源，所有章节都是同一个 POST 地址，
    /// 靠 body 里的章节序号区分，只用 URL 会让整本目录在列表里塌成一条。
    var id: String {
        if url.isEmpty { return name }
        if let body = requestSpec?.body, !body.isEmpty { return "\(url)#\(name)#\(body)" }
        return "\(url)#\(name)"
    }
    let name: String
    let url: String
    /// 章节地址本身是请求模板（`地址,{method,body,headers}`，如松鹤阅读的 POST 正文）时，
    /// 逐章请求要复用这份 method/body/headers，不能只拿 URL 去 GET。
    var requestSpec: LegadoRequestSpec? = nil
}

/// 目录为空的真实原因。0 章不等于「规则不匹配」，必须把请求、解析、字段映射分开记录。
enum TocIssue: String, Codable {
    /// 书源没有配置 ruleToc.chapterList
    case noRule = "toc_no_rule"
    /// 有 tocUrl，但无法解析成一次请求（模板为空 / 地址非法）
    case requestNotSent = "toc_request_not_sent"
    /// 目录请求本身失败（超时、HTTP 错误、证书）
    case requestFailed = "toc_request_failed"
    /// 响应拿到了，但既不是可用 HTML 也没有 JSON 结构
    case parseFailed = "toc_parse_failed"
    /// 规则执行成功但命中 0 个章节节点
    case emptyList = "toc_empty_list"
    /// 命中节点但书名/地址字段全部取空
    case fieldMapping = "toc_field_mapping"
    /// 站点确实返回了空目录
    case empty = "toc_empty"

    var label: String {
        switch self {
        case .noRule: return "未配置目录规则"
        case .requestNotSent: return "目录地址未解析"
        case .requestFailed: return "目录请求失败"
        case .parseFailed: return "目录响应无法解析"
        case .emptyList: return "目录节点 0 个"
        case .fieldMapping: return "命中节点但字段为空"
        case .empty: return "站点返回空目录"
        }
    }
}

struct RemoteBookDetail {
    let name: String
    let author: String
    let kind: String
    let intro: String
    let coverURL: String
    let lastChapter: String
    let chapters: [RemoteChapter]
    /// 目录为空时的具体原因（有章节时为 nil）。
    var tocIssue: TocIssue? = nil
    /// 目录请求本身的错误（若有），用于把 403 / 超时 / 证书 分开归因。
    var tocFailure: Error? = nil
    /// 目录分页过程（抓了几页、为什么停、哪些页失败）。单页目录为 nil。
    var tocPagination: TocPaginationReport? = nil
}

/// 一章正文（纯文本）。
struct RemoteChapterContent {
    let title: String
    let text: String
}

enum BookSourceCategoryControl: String, Hashable {
    case url
    case button
    case select
    case toggle
    case text
}

struct BookSourceCategory: Identifiable, Hashable {
    var id: String {
        [name, url, action ?? "", control.rawValue,
         options.joined(separator: "\u{1E}"), selectedValue ?? ""].joined(separator: "\u{1F}")
    }
    let name: String
    let url: String
    let action: String?
    let control: BookSourceCategoryControl
    let options: [String]
    let selectedValue: String?

    init(name: String,
         url: String,
         action: String? = nil,
         control: BookSourceCategoryControl? = nil,
         options: [String] = [],
         selectedValue: String? = nil) {
        self.name = name
        self.url = url
        self.action = action
        let hasAction = !(action?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        self.control = control ?? (hasAction ? .button : .url)
        self.options = options
        self.selectedValue = selectedValue
    }

    var isAction: Bool {
        control == .button
    }

    var isRequestable: Bool {
        control == .url && !url.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var isGroupHeader: Bool {
        control == .url && url.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var displayTitle: String {
        guard let selectedValue, !selectedValue.isEmpty else { return name }
        switch control {
        case .toggle:
            return "\(selectedValue) \(name)"
        case .select, .text:
            return selectedValue == name ? name : "\(name)：\(selectedValue)"
        case .url, .button:
            return name
        }
    }

}

enum BookSourceServiceError: LocalizedError {
    case noExploreRule
    case noSearchRule
    case noContentRule
    case ruleFailed(String)
    case emptyResult
    case unsupported(String)
    /// 书源返回「需要购买 / VIP」标记：不是解析失败，必须单独提示，也不能重试。
    case paidChapter
    /// 站点限流（如「阅读速度过快」）：稍等可自动恢复，不能当成正文，也不能当成永久失败。
    case rateLimited(retryAfter: Int?)
    /// 章节需要登录才能阅读。
    case loginRequired
    /// 需要网页上下文（@webjs）但当前环境不可用。
    case webContextUnavailable(String)

    var errorDescription: String? {
        switch self {
        case .noExploreRule: return "该书源没有配置发现页规则（exploreUrl 或 ruleExplore.bookList 为空）"
        case .noSearchRule: return "该书源没有配置搜索地址（searchUrl 为空）"
        case .noContentRule: return "该书源没有配置正文规则（ruleContent.content 为空）"
        case .ruleFailed(let m): return "书源规则执行失败：\(m)"
        case .emptyResult: return "没有获取到内容，可能是规则不匹配或站点结构已变化"
        case .unsupported(let m): return m
        case .paidChapter: return "本章为付费章节，该书源无法免费取得正文"
        case .rateLimited(let retryAfter):
            if let retryAfter, retryAfter > 0 {
                let minutes = max(1, Int((Double(retryAfter) / 60.0).rounded(.up)))
                return "站点限流：阅读速度过快，约 \(minutes) 分钟后可继续阅读本章"
            }
            return "站点限流：阅读速度过快，请稍后重试本章"
        case .loginRequired: return "本章需要登录该书源站点后才能阅读"
        case .webContextUnavailable(let m): return m
        }
    }
}

/// 书源业务层：分类、书籍列表、搜索、详情、目录、正文。
///
/// 五个阶段共用同一套「取页面 → 选列表 → 逐项求值」流水线，
/// 保证 HTML / JSON / JS 三类书源不会各写一套互不兼容的解析。
final class BookSourceService {
    static let shared = BookSourceService()

    private var categoryCache: [UUID: (date: Date, items: [BookSourceCategory])] = [:]
    private var listCache: [String: (date: Date, items: [RemoteBook])] = [:]
    private let cacheLifetime: TimeInterval = 300

    // MARK: - 分类

    /// 同步解析纯文本 / JSON 分类（管理页概览用）；脚本分类走 `categoriesAsync`。
    func categories(for source: BookSource) -> [BookSourceCategory] {
        if let cached = categoryCache[source.id], Date().timeIntervalSince(cached.date) < cacheLifetime {
            return cached.items
        }
        let raw = source.exploreURL
        guard !LegadoExplore.isScript(raw) else { return [] }
        let items = LegadoExplore.categories(from: raw, source: source)
        categoryCache[source.id] = (Date(), items)
        return items
    }

    /// 异步读取分类：支持 exploreUrl 的 `@js:` / `<js>` 脚本（返回 {title,url} 数组）。
    func categoriesAsync(for source: BookSource) async -> [BookSourceCategory] {
        if let cached = categoryCache[source.id], Date().timeIntervalSince(cached.date) < cacheLifetime {
            return cached.items
        }
        let raw = source.exploreURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return [] }
        let started = Date()

        if LegadoExplore.isScript(raw) {
            guard let code = LegadoRuleEngine.jsBody(raw) else { return [] }
            if let object = LegadoJavaScriptEngine.shared.evaluateJSON(code, source: source) {
                let items = parseCategoryObjects(object, source: source)
                if !items.isEmpty {
                    categoryCache[source.id] = (Date(), items)
                    BookSourceHealthManager.shared.recordSuccess(
                        sourceID: source.id,
                        feature: .explore,
                        latencyMs: healthLatency(since: started))
                    return items
                }
            }
            BookSourceHealthManager.shared.recordFailure(
                sourceID: source.id,
                feature: .explore,
                category: .ruleMismatch)
            return []
        }

        let items = categories(for: source)
        if items.isEmpty {
            BookSourceHealthManager.shared.recordFailure(
                sourceID: source.id,
                feature: .explore,
                category: .ruleMismatch)
        } else {
            BookSourceHealthManager.shared.recordSuccess(
                sourceID: source.id,
                feature: .explore,
                latencyMs: healthLatency(since: started))
        }
        return items
    }

    /// 执行发现控件动作，并让下一次分类读取重新求值。
    ///
    /// `infoMap` 在阅读 3.0 中既供发现脚本读取，也会参与分类地址脚本求值。
    /// 选择 `select` / 切换 `toggle` 时先写入新值，再执行对应的 `action`。
    func performExploreAction(_ action: String,
                              source: BookSource,
                              infoKey: String? = nil,
                              infoValue: String? = nil) async {
        if let infoKey, let infoValue {
            BookSourceVariableStore.shared.setExploreInfoValue(
                infoValue, key: infoKey, for: source.sourceURL)
        }
        let trimmed = action.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            let code = LegadoRuleEngine.jsBody(trimmed) ?? trimmed
            let context = LegadoRuleContext(source: source,
                                            baseURL: URL(string: source.sourceURL))
            _ = LegadoJavaScriptEngine.shared.evaluate(code, result: "", context: context)
        }
        categoryCache[source.id] = nil
        let sourcePrefix = "\(source.id)-"
        listCache = listCache.filter { !$0.key.hasPrefix(sourcePrefix) }
    }

    private func parseCategoryObjects(_ object: Any, source: BookSource) -> [BookSourceCategory] {
        LegadoExplore.categories(fromJSONObject: object, source: source)
    }

    // MARK: - 书源线路刷新（发布页）

    /// 从 `loginUi` 里挑出「发布页 / 线路」相关的按钮动作与输入框默认值。
    ///
    /// 一些书源（漫蛙等）内置线路会失效，书源自己在登录面板里提供「从发布页获取线路」
    /// 按钮；这里把同样的动作搬进无界面兼容层。
    private func sourceLineRefreshActions(_ source: BookSource)
        -> (result: [String: String], actions: [String]) {
        let uiText = source.string("loginUi").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !uiText.isEmpty,
              let data = uiText.data(using: .utf8),
              let entries = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            return ([:], [])
        }
        var resultValues: [String: String] = [:]
        var publishActions: [String] = []
        var probeActions: [String] = []
        var siteActions: [String] = []
        for entry in entries {
            let type = (entry["type"] as? String)?.lowercased() ?? ""
            let action = (entry["action"] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if type == "text" {
                if let name = entry["name"] as? String, let fallback = entry["default"] as? String {
                    resultValues[name] = fallback
                }
            } else if type == "button", !action.isEmpty {
                let label = [entry["name"] as? String ?? "",
                             entry["viewName"] as? String ?? ""].joined(separator: " ")
                if label.contains("发布页") || label.lowercased().contains("publish") {
                    publishActions.append(action)
                } else if label.contains("网站") || action.contains("itchSite") {
                    siteActions.append(action)
                } else if label.contains("延时") || label.contains("测速") || label.contains("线路") {
                    probeActions.append(action)
                }
            }
        }
        // 发布页刷新后直接切到发布页给出的第一个网站线路；只有书源没有网站按钮时
        // 才退回它的测速动作（测速会把被劫持到拦截页的线路误判为可用）。
        let followUp = siteActions.first.map { [$0] } ?? probeActions
        return (resultValues, publishActions + followUp)
    }

    /// 运行书源自带的线路刷新动作（6 小时内只尝试一次）。
    ///
    /// 返回 true 表示确实执行过刷新，调用方可以重试一次原请求。
    @discardableResult
    func refreshSourceLinesIfNeeded(for source: BookSource) async -> Bool {
        let (resultValues, actions) = sourceLineRefreshActions(source)
        guard !actions.isEmpty, !source.string("loginUrl").isEmpty else { return false }
        let store = BookSourceVariableStore.shared
        let stamp = Double(store.variable("__swiftread_line_refresh_at", for: source.sourceURL) ?? "") ?? 0
        if Date().timeIntervalSince1970 - stamp < 6 * 3600 { return false }
        let context = LegadoRuleContext(source: source, baseURL: URL(string: source.sourceURL))
        for action in actions {
            _ = LegadoJavaScriptEngine.shared.evaluateLoginAction(action,
                                                                  source: source,
                                                                  resultValues: resultValues,
                                                                  context: context)
        }
        store.setVariable("\(Int(Date().timeIntervalSince1970))",
                          key: "__swiftread_line_refresh_at",
                          for: source.sourceURL)
        return true
    }

    // MARK: - 分类书籍

    func books(in category: BookSourceCategory,
               source: BookSource,
               page: Int = 1,
               forceRefresh: Bool = false) async throws -> [RemoteBook] {
        do {
            return try await performBooks(in: category, source: source,
                                          page: page, forceRefresh: forceRefresh)
        } catch {
            guard await refreshSourceLinesIfNeeded(for: source) else { throw error }
            return try await performBooks(in: category, source: source,
                                          page: page, forceRefresh: true)
        }
    }

    private func performBooks(in category: BookSourceCategory,
                              source: BookSource,
                              page: Int,
                              forceRefresh: Bool) async throws -> [RemoteBook] {
        let cacheKey = "\(source.id)-\(category.name)-\(category.url)-\(page)"
        if !forceRefresh,
           let cached = listCache[cacheKey],
           Date().timeIntervalSince(cached.date) < cacheLifetime,
           !cached.items.isEmpty {
            return cached.items
        }

        let categoryURL = category.url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !categoryURL.isEmpty else {
            throw BookSourceServiceError.ruleFailed("分类地址为空")
        }
        guard let spec = prepareRequest(categoryURL, source: source, page: page) else {
            throw BookSourceServiceError.ruleFailed("分类地址为空")
        }
        let taskID = UUID()
        let requestContextKey = "explore:\(category.name):\(page)"

        // 阅读 3.0 的 ExploreRule 继承自 SearchRule：ruleExplore 没写的字段回退到 ruleSearch。
        // 继承只发生在原始声明层；运行时自动回退必须与当前发现阶段一致。
        var ruleExplore = resolvedRuleConfiguration(
            family: "ruleSearch",
            source: source,
            stage: .explore,
            taskID: taskID,
            requestURL: spec.url,
            requestContextKey: requestContextKey)
        for (key, value) in resolvedRuleConfiguration(
            family: "ruleExplore",
            source: source,
            stage: .explore,
            taskID: taskID,
            requestURL: spec.url,
            requestContextKey: requestContextKey) where !value.isEmpty {
            ruleExplore[key] = value
        }
        let bookListRule = ruleExplore["bookList"] ?? ""
        guard !bookListRule.isEmpty else {
            throw BookSourceServiceError.noExploreRule
        }
        let started = Date()
        let response: BookSourceResponse
        do {
            let context = LegadoRuleContext(source: source,
                                            baseURL: URL(string: spec.url),
                                            page: page,
                                            stage: .explore,
                                            taskID: taskID,
                                            requestContextKey: requestContextKey)
            response = try await fetchPage(spec: spec,
                                           source: source,
                                           referer: source.sourceURL,
                                           context: context)
        } catch BookSourceNetworkError.emptyResponse {
            // bookList 为 JS 时列表由脚本自行请求（七猫 qmList 等写法），页面空响应不阻断。
            guard LegadoRuleEngine.jsBody(bookListRule) != nil else { throw BookSourceNetworkError.emptyResponse }
            response = BookSourceResponse(data: Data(), text: "",
                                          finalURL: URL(string: spec.url) ?? (URL(string: source.sourceURL) ?? URL(fileURLWithPath: "/")),
                                          statusCode: 200)
        } catch {
            BookSourceHealthManager.shared.record(
                error: error,
                sourceID: source.id,
                feature: .explore,
                latencyMs: healthLatency(since: started))
            throw error
        }
        do {
            let books = try parseBooks(response: response, rule: ruleExplore, source: source)
            guard !books.isEmpty else { throw BookSourceServiceError.emptyResult }
            listCache[cacheKey] = (Date(), books)
            BookSourceHealthManager.shared.recordSuccess(
                sourceID: source.id,
                feature: .explore,
                latencyMs: healthLatency(since: started))
            return books
        } catch {
            BookSourceHealthManager.shared.record(
                error: error,
                sourceID: source.id,
                feature: .explore,
                latencyMs: healthLatency(since: started))
            throw error
        }
    }

    // MARK: - 搜索

    /// 生成搜索请求描述（地址 / 方法 / body / 头）。
    ///
    /// 单独抽出来是为了让「模板求值后的地址」可观测：`searchUrl` 允许写成
    /// `{{(function(){...})()}}` 或 `@js:` 脚本，出问题时必须先看它算出了什么。
    func searchRequest(keyword: String,
                       source: BookSource,
                       page: Int = 1) throws -> LegadoRequestSpec {
        let raw = source.searchURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { throw BookSourceServiceError.noSearchRule }

        // searchUrl 允许写成 JS（返回地址或 `{url, method, body}`），天悦一类的书源就是这种写法。
        var searchTemplate = raw
        if LegadoExplore.isScript(raw) {
            let context = LegadoRuleContext(source: source, baseURL: URL(string: source.sourceURL),
                                            variables: ["key": keyword, "page": "\(page)"])
            guard let code = LegadoRuleEngine.jsBody(raw) else {
                throw BookSourceServiceError.ruleFailed("searchUrl 脚本为空")
            }
            let output = LegadoJavaScriptEngine.shared.evaluate(code, result: keyword, context: context).first ?? ""
            guard !output.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw BookSourceServiceError.ruleFailed("searchUrl 脚本没有返回地址")
            }
            searchTemplate = output
        } else if raw.contains("{{") {
            // `{{...}}` 既可能是变量（`{{key}}`），也可能是内联脚本（IIFE + java.ajax）。
            // 必须在构造请求前求值，否则整段 JS 会被当成 URL 原文发出去。
            let context = LegadoRuleContext(source: source,
                                            baseURL: URL(string: source.sourceURL),
                                            variables: ["key": keyword, "page": "\(page)"])
            searchTemplate = LegadoTemplate.expandAll(raw, keyword: keyword, page: page,
                                                      source: source, context: context)
        }

        var spec = LegadoRequestSpec.objectSpec(from: searchTemplate)
            ?? LegadoRequestSpec.parse(searchTemplate)
        spec = spec.expanded(keyword: keyword, page: page, source: source)
        applyURLScript(to: &spec, source: source, page: page, keyword: keyword)
        guard let absolute = absoluteURL(spec.url, source: source) else {
            throw BookSourceServiceError.ruleFailed("搜索地址无法解析")
        }
        spec.url = absolute.absoluteString
        return spec
    }

    /// 搜索请求的异步入口：在同步版本之上补 `@webjs:` 形态。
    ///
    /// `searchUrl` 写成 `@webjs:` 的书源要求先打开站点页、在页面上下文里算出地址
    /// （地址里常带页面才有的签名 / 令牌）。同步版本无法等待网页加载，因此单独走这里；
    /// 其余写法一律原样交给 `searchRequest`，行为不变。
    func searchRequestAsync(keyword: String,
                            source: BookSource,
                            page: Int = 1) async throws -> LegadoRequestSpec {
        let raw = source.searchURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let webRule = WebContextRule.parse(raw) else {
            return try searchRequest(keyword: keyword, source: source, page: page)
        }
        guard let pageURL = WebContextPage.resolve(bookURL: source.sourceURL,
                                                   sourceURL: source.sourceURL) else {
            throw BookSourceServiceError.webContextUnavailable("书源首页地址无效，无法建立网页上下文")
        }
        let context = WebContextRunContext(pageURL: pageURL,
                                           referer: source.sourceURL,
                                           source: source,
                                           variables: ["key": keyword, "page": "\(page)"],
                                           pageTimeout: TimeInterval(BookSourceRuntime.shared.searchTimeout),
                                           scriptTimeout: TimeInterval(BookSourceRuntime.shared.jsTimeout),
                                           totalTimeout: TimeInterval(BookSourceRuntime.shared.searchTimeout) + 20,
                                           stage: .search)
        let resolved: String
        do {
            resolved = try await WebContextService.shared.resolveURL(rule: webRule, context: context)
        } catch {
            throw BookSourceServiceError.ruleFailed(error.localizedDescription)
        }
        var spec = LegadoRequestSpec.parse(resolved).expanded(keyword: keyword, page: page, source: source)
        applyURLScript(to: &spec, source: source, page: page, keyword: keyword)
        guard let absolute = absoluteURL(spec.url, source: source) else {
            throw BookSourceServiceError.ruleFailed("searchUrl 网页脚本没有返回可用地址")
        }
        spec.url = absolute.absoluteString
        return spec
    }

    /// 执行阅读 3.0 搜索规则。`searchUrl` 支持 `{{key}}` / `{{page}}` 与 `,{...}` 选项块。
    func search(keyword: String,
                source: BookSource,
                page: Int = 1) async throws -> [RemoteBook] {
        let started = Date()
        do {
            let books = try await searchWithLineRefresh(keyword: keyword, source: source, page: page)
            let latency = healthLatency(since: started)
            if books.isEmpty {
                BookSourceHealthManager.shared.record(
                    sourceID: source.id,
                    feature: .search,
                    outcome: .ignored(.emptyContent))
            } else {
                BookSourceHealthManager.shared.recordSuccess(
                    sourceID: source.id,
                    feature: .search,
                    latencyMs: latency)
            }
            return books
        } catch {
            BookSourceHealthManager.shared.record(
                error: error,
                sourceID: source.id,
                feature: .search,
                latencyMs: healthLatency(since: started))
            throw error
        }
    }

    /// 搜索失败（内置线路失效）时先尝试书源自带的线路刷新，再重试一次。
    private func searchWithLineRefresh(keyword: String,
                                       source: BookSource,
                                       page: Int) async throws -> [RemoteBook] {
        do {
            return try await performSearch(keyword: keyword, source: source, page: page)
        } catch {
            guard await refreshSourceLinesIfNeeded(for: source) else { throw error }
            return try await performSearch(keyword: keyword, source: source, page: page)
        }
    }

    private func performSearch(keyword: String,
                               source: BookSource,
                               page: Int) async throws -> [RemoteBook] {
        let spec = try await searchRequestAsync(keyword: keyword, source: source, page: page)
        let taskID = UUID()
        let requestContextKey = "search:\(page)"

        // 搜索规则可能整段写在 ruleSearch 里，也可能只写了分类规则；缺字段时回退到 ruleExplore。
        var ruleSearch = resolvedRuleConfiguration(
            family: "ruleSearch",
            source: source,
            stage: .search,
            taskID: taskID,
            requestURL: spec.url,
            requestContextKey: requestContextKey)
        for (key, value) in resolvedRuleConfiguration(
            family: "ruleExplore",
            source: source,
            stage: .search,
            taskID: taskID,
            requestURL: spec.url,
            requestContextKey: requestContextKey)
        where (ruleSearch[key] ?? "").isEmpty && !value.isEmpty {
            ruleSearch[key] = value
        }
        guard !(ruleSearch["bookList"] ?? "").isEmpty else {
            throw BookSourceServiceError.ruleFailed("书源没有配置 ruleSearch.bookList")
        }

        let context = LegadoRuleContext(source: source,
                                        baseURL: URL(string: spec.url),
                                        variables: ["key": keyword, "page": "\(page)"],
                                        page: page,
                                        stage: .search,
                                        taskID: taskID,
                                        requestContextKey: requestContextKey)
        let response = try await fetchPage(spec: spec,
                                           source: source,
                                           referer: source.sourceURL,
                                           timeout: BookSourceRuntime.shared.searchTimeout,
                                           context: context)
        if response.finalURL.scheme?.lowercased() == "data" {
            return (try? parseBooks(response: response, rule: ruleSearch, source: source)) ?? []
        }
        let books = try parseBooks(response: response, rule: ruleSearch, source: source)
        guard !books.isEmpty else { throw BookSourceServiceError.emptyResult }
        return books
    }

    // MARK: - 详情与目录

    func detail(for book: RemoteBook,
                source: BookSource,
                contentKind: BookContentKind? = nil) async throws -> RemoteBookDetail {
        do {
            return try await loadDetail(for: book, source: source, includeCatalog: true,
                                        contentKind: contentKind)
        } catch {
            guard await refreshSourceLinesIfNeeded(for: source) else { throw error }
            return try await loadDetail(for: book, source: source, includeCatalog: true,
                                        contentKind: contentKind)
        }
    }

    /// 只取书籍详情页的元信息（书名、作者、类型、简介、封面、最新章），不解析目录。
    ///
    /// 书架详情页展示简介时使用：搜索列表里的 `intro` 往往只是站点标签，
    /// 完整简介在书籍详情页；为了它重抓整本目录没有必要。
    func bookInfo(for book: RemoteBook,
                  source: BookSource,
                  contentKind: BookContentKind? = nil) async throws -> RemoteBookDetail {
        try await loadDetail(for: book, source: source, includeCatalog: false, contentKind: contentKind)
    }

    private func loadDetail(for book: RemoteBook,
                            source: BookSource,
                            includeCatalog: Bool,
                            contentKind: BookContentKind? = nil) async throws -> RemoteBookDetail {
        guard !book.bookURL.isEmpty, let spec = prepareRequest(book.bookURL,
                                                                source: source,
                                                                base: book.requestSpec) else {
            throw BookSourceServiceError.ruleFailed("书籍地址为空")
        }
        let detailTaskID = UUID()
        let detailRequestContextKey = "book:\(book.bookURL):detail"
        let tocTaskID = UUID()
        let tocRequestContextKey = "book:\(book.bookURL):toc"
        let info = resolvedRuleConfiguration(
            family: "ruleBookInfo",
            source: source,
            stage: .bookInfo,
            taskID: detailTaskID,
            requestURL: spec.url,
            requestContextKey: detailRequestContextKey)
        let resolvedKind = contentKind ?? BookContentKindDetector.detectCached(source).kind
        let detailFeature: BookSourceFeature = resolvedKind == .comic ? .comicDetail : .bookInfo
        let tocFeature: BookSourceFeature = resolvedKind == .comic ? .comicToc : .toc
        let detailStarted = Date()
        let detailContext = LegadoRuleContext(
            source: source,
            baseURL: URL(string: spec.url),
            book: ["name": book.name, "author": book.author,
                   "bookUrl": book.bookURL, "origin": book.bookURL],
            stage: .bookInfo,
            taskID: detailTaskID,
            requestContextKey: detailRequestContextKey
        )
        let response: BookSourceResponse
        do {
            response = try await fetchPage(spec: spec,
                                           source: source,
                                           referer: source.sourceURL,
                                           timeout: BookSourceRuntime.shared.catalogTimeout,
                                           context: detailContext)
        } catch let error as BookSourceNetworkError {
            // 阅读 3.0 的详情规则拿到的是响应体，不因 HTTP 状态码中断：不少接口书源
            // （漫蛙等）的详情规则本身会再带签名请求一次。这里对「有响应体 + 详情规则
            // 含 JS」的错误响应继续走规则求值，其余错误仍然直接抛出。
            let body = error.httpFailure?.responseBody ?? ""
            let hasScriptRule = info.values.contains { LegadoRuleEngine.jsBody($0) != nil }
            guard !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  hasScriptRule,
                  let failure = error.httpFailure,
                  let finalURL = URL(string: failure.finalURL) ?? URL(string: spec.url) else {
                BookSourceHealthManager.shared.record(
                    error: error,
                    sourceID: source.id,
                    feature: detailFeature,
                    latencyMs: healthLatency(since: detailStarted))
                throw error
            }
            response = BookSourceResponse(data: Data(body.utf8), text: body,
                                          finalURL: finalURL, statusCode: failure.statusCode)
        } catch {
            BookSourceHealthManager.shared.record(
                error: error,
                sourceID: source.id,
                feature: detailFeature,
                latencyMs: healthLatency(since: detailStarted))
            throw error
        }
        var detailText = response.text
        var document = parseDocument(detailText, source: source, bookName: book.name)
        let detailBase = resolutionBase(for: response, source: source)
        let context = LegadoRuleContext(source: source, baseURL: detailBase,
                                        book: ["name": book.name, "author": book.author,
                                               "bookUrl": book.bookURL, "origin": book.bookURL],
                                        stage: .bookInfo,
                                        taskID: detailTaskID,
                                        requestContextKey: detailRequestContextKey)
        let detailRuleCount = ["name", "author", "kind", "intro", "coverUrl", "lastChapter"]
            .filter { !(info[$0] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .count

        // 详情响应可能是 JSON（APP 接口型书源），规则里的 `$.name` 直接在对象上求值，
        // 不能指望 HTML 解析器把 JSON 当成页面文本。`ruleBookInfo.init` 是阅读 3.0
        // 的「初始化规则」：它的结果会成为后续所有详情规则的根对象。
        var jsonRoot = Self.jsonValue(from: detailText)
        if let initRule = info["init"]?.trimmingCharacters(in: .whitespacesAndNewlines), !initRule.isEmpty {
            if let result = evaluateInitRule(initRule, json: jsonRoot, document: document,
                                             raw: detailText, context: context) {
                if let value = result.jsonRoot {
                    jsonRoot = value
                }
                if let content = result.content, !content.isEmpty, content != detailText {
                    detailText = content
                    document = HTMLDocument.parse(content)
                    if jsonRoot == nil {
                        jsonRoot = Self.jsonValue(from: content)
                    }
                }
            }
        }

        // 详情字段也可能写成 `@webjs:`（站点把书名 / 简介放在页面脚本里算）。
        // 统一走异步入口：非网页上下文规则的行为完全不变。
        let nameResult = await detailValueAsync(info["name"], json: jsonRoot, document: document,
                                                context: context, fallback: book.name, book: book)
        let authorResult = await detailValueAsync(info["author"], json: jsonRoot, document: document,
                                                  context: context, fallback: book.author, book: book)
        let kindResult = await detailValueAsync(info["kind"], json: jsonRoot, document: document,
                                                context: context, fallback: book.kind, book: book)
        let introResult = await detailValueAsync(info["intro"], json: jsonRoot, document: document,
                                                 context: context, fallback: book.intro, book: book)
        let coverResult = await detailValueAsync(info["coverUrl"], json: jsonRoot, document: document,
                                                 context: context, fallback: book.coverURL, book: book)
        let lastChapterResult = await detailValueAsync(info["lastChapter"], json: jsonRoot,
                                                       document: document, context: context,
                                                       fallback: book.lastChapter, book: book)
        let semantic = LegadoSemanticFallback.detail(in: document, base: detailBase)
        var semanticMatched = false
        var name = nameResult.value
        if !nameResult.matched, let value = semantic?.name, !value.isEmpty {
            name = value
            semanticMatched = true
        } else if LegadoTextNormalizer.isNavigationLabel(name),
                  let value = semantic?.name,
                  !value.isEmpty,
                  !LegadoTextNormalizer.isNavigationLabel(value) {
            name = value
            semanticMatched = true
        }
        // 极端的旧页面连标题节点都没有时，至少保留搜索结果里的书名，
        // 不能让「首页」「返回」这类导航文案落进书架。
        if LegadoTextNormalizer.isNavigationLabel(name),
           !book.name.isEmpty,
           !LegadoTextNormalizer.isNavigationLabel(book.name) {
            name = book.name
        }
        var author = authorResult.value
        if !authorResult.matched, let value = semantic?.author, !value.isEmpty {
            author = value
            semanticMatched = true
        }
        var kind = kindResult.value
        if !kindResult.matched, let value = semantic?.kind, !value.isEmpty {
            kind = value
            semanticMatched = true
        }
        let ruleIntroComplete = introResult.matched
            && LegadoTextNormalizer.isCompleteIntro(introResult.value)
        var intro = introResult.value
        if !ruleIntroComplete,
           let value = semantic?.intro,
           !value.isEmpty,
           intro.isEmpty || LegadoTextNormalizer.isCompleteIntro(value) {
            intro = value
            semanticMatched = true
        }
        var coverRaw = coverResult.value
        if !coverResult.matched, let value = semantic?.coverURL, !value.isEmpty {
            coverRaw = value
            semanticMatched = true
        }
        if coverRaw.isEmpty {
            // 部分书源没有配封面规则，站点一般会提供 og:image，这里做一次通用兜底。
            coverRaw = LegadoRuleEngine.value("[property=\"og:image\"]@content", in: document, context: context)
            if !coverRaw.isEmpty { semanticMatched = true }
        }
        var lastChapter = lastChapterResult.value
        if !lastChapterResult.matched,
           let value = semantic?.lastChapter, !value.isEmpty {
            lastChapter = value
            semanticMatched = true
        }
        intro = LegadoTextNormalizer.normalizeIntro(intro)

        let detailMatched = [nameResult.matched, authorResult.matched, kindResult.matched,
                             ruleIntroComplete, coverResult.matched,
                             lastChapterResult.matched].contains(true)
            || semanticMatched
        if detailMatched {
            BookSourceHealthManager.shared.recordSuccess(
                sourceID: source.id,
                feature: detailFeature,
                latencyMs: healthLatency(since: detailStarted))
        } else if detailRuleCount > 0 {
            BookSourceHealthManager.shared.recordFailure(
                sourceID: source.id,
                feature: detailFeature,
                category: .ruleMismatch)
        } else {
            BookSourceHealthManager.shared.record(
                sourceID: source.id,
                feature: detailFeature,
                outcome: .ignored(.invalidConfiguration))
        }

        if !includeCatalog {
            let modelStarted = Date()
            let detail = RemoteBookDetail(name: name, author: author, kind: kind, intro: intro,
                                          coverURL: resolve(coverRaw, base: detailBase),
                                          lastChapter: lastChapter,
                                          chapters: [])
            recordDetailModel(detail, source: source, book: book, startedAt: modelStarted)
            return detail
        }

        // 目录可能在本页，也可能在单独一页（ruleBookInfo.tocUrl 给出跳转地址）。
        let tocStarted = Date()
        var tocDocument = document
        var tocBase = response.finalURL
        var tocJSON = jsonRoot
        var tocInitialSpec = spec
        var tocReferer = source.sourceURL
        // 目录页原始文本：接口型目录（JSON 响应）的 JS 分页规则要读它。
        var tocText: String? = jsonRoot == nil ? nil : detailText
        var tocIssue: TocIssue?
        var tocFailure: Error?

        if let tocRule = info["tocUrl"]?.trimmingCharacters(in: .whitespacesAndNewlines), !tocRule.isEmpty {
            let target = await tocRequestTargetAsync(tocRule, jsonRoot: jsonRoot,
                                                     document: document, context: context,
                                                     book: book)
            if target.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                tocIssue = .requestNotSent
            } else if let tocSpec = tocSpec(from: target, source: source, base: response.finalURL) {
                // 只有 URL、方法、请求体都相同时才复用详情响应。POST 接口常把
                // 详情和目录放在同一地址，只比较 URL 会直接丢掉目录请求。
                if tocSpec.requestIdentity != spec.requestIdentity {
                    do {
                        let tocContext = LegadoRuleContext(
                            source: source,
                            baseURL: URL(string: tocSpec.url),
                            book: ["name": book.name, "author": book.author,
                                   "bookUrl": book.bookURL, "origin": book.bookURL],
                            stage: .toc,
                            taskID: tocTaskID,
                            requestContextKey: tocRequestContextKey
                        )
                        let tocResponse = try await fetchPage(spec: tocSpec,
                                                              source: source,
                                                              referer: spec.url,
                                                              timeout: BookSourceRuntime.shared.catalogTimeout,
                                                              context: tocContext)
                        var accepted = tocResponse
                        if !Self.isUsableTOCPage(tocResponse.text) {
                            accepted = try await retryEmptyTOCPage(
                                spec: tocSpec,
                                source: source,
                                referer: spec.url,
                                context: tocContext,
                                previous: tocResponse)
                        }
                        // 接口书源（禁漫等）的镜像会返回 `{"code":200,"data":[]}` 的空壳：
                        // 书源脚本把空数组当有效数据，不会走自己的「重新请求目录」兜底。
                        // 这里按空响应交给规则，让脚本重新请求（并可切到其他镜像）。
                        let softEmpty = LegadoJavaScriptEngine.isSoftEmptyAPIEnvelope(accepted.text)
                        let tocPayload = softEmpty ? "" : accepted.text
                        tocDocument = parseDocument(tocPayload, source: source, bookName: book.name)
                        tocBase = accepted.finalURL
                        tocJSON = Self.jsonValue(from: tocPayload)
                        tocText = tocPayload
                        tocInitialSpec = tocSpec
                        tocReferer = spec.url
                    } catch {
                        // 目录页失败时退回本页解析，避免整条详情链断掉；
                        // 但失败原因必须留下，不能记成「规则不匹配」。
                        tocIssue = .requestFailed
                        tocFailure = error
                    }
                }
            } else {
                tocIssue = .requestNotSent
            }
        }

        let tocRule = resolvedRuleConfiguration(
            family: "ruleToc",
            source: source,
            stage: .toc,
            taskID: tocTaskID,
            requestURL: tocBase.absoluteString,
            requestContextKey: tocRequestContextKey)
        let tocListRule = (tocRule["chapterList"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        // `-` 前缀表示倒序目录。多页时必须「整本」倒序：逐页倒序再拼接会乱序，
        // 因此先按页序解析、抓完所有页后统一 reverse 一次。
        let descendingTOC = tocListRule.hasPrefix("-")

        let tocParseStarted = Date()
        var parsed = try await parseChaptersUsingRules(document: tocDocument,
                                                       json: tocJSON,
                                                       base: tocBase,
                                                       source: source,
                                                       book: book,
                                                       applyOrder: !descendingTOC,
                                                       responseText: tocText ?? detailText,
                                                       configuredRule: tocRule)
        if parsed.chapters.isEmpty,
           Self.isHTMLResponseText(tocText ?? detailText),
           let desktopSpec = desktopHTMLRetrySpec(tocInitialSpec, source: source,
                                                  context: LegadoRuleContext(
                                                    source: source,
                                                    baseURL: URL(string: tocInitialSpec.url),
                                                    book: ["name": book.name,
                                                           "author": book.author,
                                                           "bookUrl": book.bookURL,
                                                           "origin": book.bookURL],
                                                    stage: .toc)) {
            do {
                let desktopContext = LegadoRuleContext(
                    source: source,
                    baseURL: URL(string: desktopSpec.url),
                    book: ["name": book.name, "author": book.author,
                           "bookUrl": book.bookURL, "origin": book.bookURL],
                    stage: .toc,
                    taskID: tocTaskID,
                    requestContextKey: tocRequestContextKey
                )
                let desktopResponse = try await fetchPage(
                    spec: desktopSpec,
                    source: source,
                    referer: tocReferer,
                    timeout: BookSourceRuntime.shared.catalogTimeout,
                    context: desktopContext)
                let desktopDocument = parseDocument(desktopResponse.text,
                                                    source: source, bookName: book.name)
                let desktopJSON = Self.jsonValue(from: desktopResponse.text)
                let desktopParsed = try await parseChaptersUsingRules(
                    document: desktopDocument,
                    json: desktopJSON,
                    base: desktopResponse.finalURL,
                    source: source,
                    book: book,
                    applyOrder: !descendingTOC,
                    responseText: desktopResponse.text,
                    configuredRule: tocRule)
                if desktopParsed.chapters.count > parsed.chapters.count {
                    tocDocument = desktopDocument
                    tocBase = desktopResponse.finalURL
                    tocJSON = desktopJSON
                    tocText = desktopResponse.text
                    tocInitialSpec = desktopSpec
                    parsed = desktopParsed
                    tocIssue = nil
                }
            } catch {
                // 桌面版回退失败时继续使用原响应，后续仍可走语义目录兜底。
            }
        }
        if parsed.chapters.isEmpty {
            let fallback = semanticFallbackChapters(document: tocDocument,
                                                    base: tocBase,
                                                    source: source,
                                                    book: book,
                                                    applyOrder: !descendingTOC,
                                                    rule: tocRule)
            if !fallback.isEmpty {
                parsed = (fallback, nil)
            }
            // 配置规则没有命中，而页面又给出了独立的「目录 / 分卷目录」入口时，
            // 继续抓一次完整目录页。移动端详情页常只展示最新三章，不能把它当整本目录。
            if let entry = LegadoSemanticFallback.catalogEntry(in: tocDocument, base: tocBase),
               let entrySpec = tocSpec(from: entry.absoluteString, source: source, base: tocBase) {
                do {
                    let catalogContext = LegadoRuleContext(
                        source: source,
                        baseURL: URL(string: entrySpec.url),
                        book: ["name": book.name, "author": book.author,
                               "bookUrl": book.bookURL, "origin": book.bookURL],
                        stage: .toc,
                        taskID: tocTaskID,
                        requestContextKey: tocRequestContextKey
                    )
                    let catalogResponse = try await fetchPage(
                        spec: entrySpec,
                        source: source,
                        referer: tocBase.absoluteString,
                        timeout: BookSourceRuntime.shared.catalogTimeout,
                        context: catalogContext)
                    var accepted = catalogResponse
                    if !Self.isUsableTOCPage(catalogResponse.text) {
                        accepted = try await retryEmptyTOCPage(
                            spec: entrySpec,
                            source: source,
                            referer: tocBase.absoluteString,
                            context: catalogContext,
                            previous: catalogResponse)
                    }
                    let catalogDocument = parseDocument(accepted.text, source: source, bookName: book.name)
                    let catalogBase = accepted.finalURL
                    let catalogJSON = Self.jsonValue(from: accepted.text)
                    let catalogParsed = try await parseChapters(
                        document: catalogDocument,
                        json: catalogJSON,
                        base: catalogBase,
                        source: source,
                        book: book,
                        applyOrder: !descendingTOC,
                        responseText: accepted.text,
                        tocRule: tocRule)
                    if catalogParsed.chapters.count > parsed.chapters.count {
                        tocDocument = catalogDocument
                        tocBase = catalogBase
                        tocJSON = catalogJSON
                        tocText = accepted.text
                        tocInitialSpec = entrySpec
                        parsed = catalogParsed
                        tocIssue = nil
                    } else if parsed.chapters.isEmpty, let issue = catalogParsed.issue {
                        tocIssue = issue
                    }
                } catch {
                    if parsed.chapters.isEmpty {
                        tocIssue = .requestFailed
                        tocFailure = error
                    }
                }
            }
        }
        var chapters = parsed.chapters
        if chapters.isEmpty, let issue = parsed.issue {
            tocIssue = issue
        }
        BookSourcePerformanceMonitor.shared.record(
            stage: .tocParse,
            sourceID: source.id.uuidString,
            bookName: book.name,
            startedAt: tocParseStarted,
            inputBytes: (tocText ?? detailText).utf8.count,
            outputBytes: chapters.reduce(0) { $0 + $1.name.utf8.count + $1.url.utf8.count },
            nodeCount: chapters.count)

        // 多页目录：规则形态可能是地址、地址数组、对象数组、JSON 路径或 JS，
        // 统一交给 `paginateTableOfContents`（队列 + 已访问去重 + 终止原因记录）。
        var pagination: TocPaginationReport?
        if let nextRule = tocRule["nextTocUrl"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !nextRule.isEmpty {
            let outcome = await paginateTableOfContents(seed: chapters,
                                                        rule: nextRule,
                                                        document: tocDocument,
                                                        json: tocJSON,
                                                        base: tocBase,
                                                        source: source,
                                                        book: book,
                                                        applyOrder: !descendingTOC,
                                                        responseText: tocText,
                                                        taskID: tocTaskID,
                                                        initialRequest: tocInitialSpec)
            chapters = outcome.chapters
            pagination = outcome.report
        }
        // 倒序目录在「全部页合并完之后」一次性倒转，保证跨页顺序正确。
        let mergeStarted = Date()
        chapters = TocMerger.finalOrder(chapters, descending: descendingTOC)
        BookSourcePerformanceMonitor.shared.record(
            stage: .tocMerge,
            sourceID: source.id.uuidString,
            bookName: book.name,
            startedAt: mergeStarted,
            outputBytes: chapters.reduce(0) { $0 + $1.name.utf8.count + $1.url.utf8.count },
            nodeCount: chapters.count)

        let tocLatency = healthLatency(since: tocStarted)
        if !chapters.isEmpty {
            BookSourceHealthManager.shared.recordSuccess(
                sourceID: source.id,
                feature: tocFeature,
                latencyMs: tocLatency)
        } else if let tocFailure {
            BookSourceHealthManager.shared.record(
                error: tocFailure,
                sourceID: source.id,
                feature: tocFeature,
                latencyMs: tocLatency)
        } else {
            switch tocIssue {
            case .noRule?, .requestNotSent?:
                BookSourceHealthManager.shared.record(
                    sourceID: source.id,
                    feature: tocFeature,
                    outcome: .ignored(.invalidConfiguration))
            case .requestFailed?:
                BookSourceHealthManager.shared.recordFailure(
                    sourceID: source.id,
                    feature: tocFeature,
                    category: .network)
            case .parseFailed?, .emptyList?, .fieldMapping?:
                BookSourceHealthManager.shared.recordFailure(
                    sourceID: source.id,
                    feature: tocFeature,
                    category: .ruleMismatch)
            case .empty?, nil:
                BookSourceHealthManager.shared.recordFailure(
                    sourceID: source.id,
                    feature: tocFeature,
                    category: .emptyContent)
            }
        }

        let modelStarted = Date()
        let detail = RemoteBookDetail(name: name, author: author, kind: kind, intro: intro,
                                      coverURL: resolve(coverRaw, base: detailBase),
                                      lastChapter: lastChapter,
                                      chapters: chapters,
                                      tocIssue: chapters.isEmpty ? tocIssue : nil,
                                      tocFailure: chapters.isEmpty ? tocFailure : nil,
                                      tocPagination: pagination)
        BookSourcePerformanceMonitor.shared.record(
            stage: .detailModel,
            sourceID: source.id.uuidString,
            bookName: book.name,
            startedAt: modelStarted,
            outputBytes: [name, author, kind, intro, lastChapter].reduce(0) { $0 + $1.utf8.count }
                + chapters.reduce(0) { $0 + $1.name.utf8.count + $1.url.utf8.count },
            nodeCount: chapters.count)
        return detail
    }

    private func recordDetailModel(_ detail: RemoteBookDetail,
                                   source: BookSource,
                                   book: RemoteBook,
                                   startedAt: Date) {
        BookSourcePerformanceMonitor.shared.record(
            stage: .detailModel,
            sourceID: source.id.uuidString,
            bookName: book.name,
            startedAt: startedAt,
            outputBytes: [detail.name, detail.author, detail.kind, detail.intro, detail.lastChapter]
                .reduce(0) { $0 + $1.utf8.count })
    }

    func chapters(for book: RemoteBook, source: BookSource) async throws -> [RemoteChapter] {
        let detail = try await detail(for: book, source: source)
        return detail.chapters
    }

    /// 详情字段求值（异步入口）：`@webjs:` 走网页上下文，其余与同步版本完全一致。
    private func detailValueAsync(_ rule: String?,
                                  json: Any?,
                                  document: HTMLDocument,
                                  context: LegadoRuleContext,
                                  fallback: String,
                                  book: RemoteBook) async -> (value: String, matched: Bool) {
        guard let rule = rule?.trimmingCharacters(in: .whitespacesAndNewlines), !rule.isEmpty else {
            return (fallback, false)
        }
        guard let webRule = WebContextRule.parse(rule) else {
            let value = ruleValue(rule, json: json, document: document, context: context)
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            return (trimmed.isEmpty ? fallback : value, !trimmed.isEmpty)
        }
        guard let pageURL = WebContextPage.resolve(bookURL: book.bookURL,
                                                   sourceURL: context.source.sourceURL) else {
            return (fallback, false)
        }
        let runContext = WebContextRunContext(pageURL: pageURL,
                                              referer: context.source.sourceURL,
                                              source: context.source,
                                              book: context.book,
                                              chapter: context.chapter,
                                              pageTimeout: TimeInterval(BookSourceRuntime.shared.catalogTimeout),
                                              scriptTimeout: TimeInterval(BookSourceRuntime.shared.jsTimeout),
                                              totalTimeout: TimeInterval(BookSourceRuntime.shared.catalogTimeout) + 20,
                                              stage: .bookInfo)
        guard let output = try? await WebContextService.shared.execute(rule: webRule, context: runContext) else {
            return (fallback, false)
        }
        let value = output.text.trimmingCharacters(in: .whitespacesAndNewlines)
        return (value.isEmpty ? fallback : value, !value.isEmpty)
    }

    /// 详情字段求值：JSON 根存在时优先按 JSONPath 走，否则按 HTML 规则。
    private func detailValue(_ rule: String?,
                             json: Any?,
                             document: HTMLDocument,
                             context: LegadoRuleContext,
                             fallback: String) -> String {
        guard let rule = rule?.trimmingCharacters(in: .whitespacesAndNewlines), !rule.isEmpty else {
            return fallback
        }
        let value = ruleValue(rule, json: json, document: document, context: context)
        return value.isEmpty ? fallback : value
    }

    /// 解析 `@put:{key:value}` 后缀：返回（剥离后缀的主规则, 待存变量）。
    /// 兼容 `@put:{bid:$.id}`、`@put:{"bid":"$.id"}` 与 `@put:{host:example.com}`。
    /// 解析不出有效结构时返回 nil（主规则保持原样）。
    static func splitPutRule(_ rule: String) -> (main: String,
                                                  put: (key: String, rule: String?, literal: String?))? {
        guard let parsed = splitPutRules(rule), let first = parsed.puts.first else { return nil }
        return (parsed.main, first)
    }

    static func splitPutRules(_ rule: String) -> (main: String,
                                                   puts: [(key: String, rule: String?, literal: String?)])? {
        guard let putRange = rule.range(of: "@put:{") else { return nil }
        let bodyStart = putRange.upperBound
        guard let close = matchingBrace(in: rule, from: bodyStart) else { return nil }
        let body = String(rule[bodyStart..<close])
        let puts = splitTopLevel(body).compactMap(parsePutPair)
        guard !puts.isEmpty else { return nil }
        let afterClose = rule.index(after: close)
        let main = String(rule[..<putRange.lowerBound]) + String(rule[afterClose...])
        return (main, puts)
    }

    private static func parsePutPair(_ raw: String) -> (key: String, rule: String?, literal: String?)? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let colon = trimmed.firstIndex(of: ":") else { return nil }
        let key = unquotePutValue(String(trimmed[..<colon]))
        guard !key.isEmpty else { return nil }
        let rawValue = String(trimmed[trimmed.index(after: colon)...])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let value = unquotePutValue(rawValue)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if value.isEmpty { return (key, nil, "") }
        // 阅读 3.0 的 `@put:{"key":"rule"}` 中，JSON 引号内仍是规则；
        // 例如 69 书吧写的是 `"n":"[property$=book_name]@content"`。
        // 不带引号的 `key:literal` 才按字面量兼容。
        if let first = rawValue.first, first == "\"" || first == "'" {
            return (key, value, nil)
        }
        if value.hasPrefix("@js:") || value.hasPrefix("@JS:")
            || value.hasPrefix("@json:") || value.hasPrefix("@JSON:")
            || value.hasPrefix("@get:") || value.hasPrefix("@put:")
            || value.hasPrefix("@CSS:") || value.hasPrefix("@css:") {
            return (key, value, nil)
        }
        if value.hasPrefix("@@") {
            return (key, String(value.dropFirst()), nil)
        }
        if value.hasPrefix("@") {
            return (key, String(value.dropFirst()), nil)
        }
        if value.hasPrefix("$") || value.hasPrefix("<js>") || value.hasPrefix("<JS>")
            || value.contains("{{") {
            return (key, value, nil)
        }
        return (key, nil, value)
    }

    private static func unquotePutValue(_ raw: String) -> String {
        var value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard value.count >= 2, let first = value.first, let last = value.last,
              first == last, first == "\"" || first == "'" else {
            return value
        }
        value.removeFirst()
        value.removeLast()
        if first == "\"" {
            let escaped = "\"\(value)\""
            if let data = escaped.data(using: .utf8),
               let decoded = try? JSONSerialization.jsonObject(with: data) as? String {
                return decoded
            }
        }
        return value
    }

    /// `@get:{key}` 整规则：返回变量名；非该形态返回 nil。
    static func getRuleKey(_ rule: String) -> String? {
        let trimmed = rule.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("@get:{"), let close = trimmed.firstIndex(of: "}") else { return nil }
        let key = String(trimmed[trimmed.index(trimmed.startIndex, offsetBy: 6)..<close])
        return key.isEmpty ? nil : key
    }

    /// 展开地址 / 请求体里的内联 `@get:{key}`。
    ///
    /// Legado 既支持整条规则就是 `@get:{key}`，也支持把它嵌在 URL 查询串里
    /// （`...&comic_id=@get:{comic_id}`）。后者以前会被原样发到网络层。
    static func expandGetVariables(_ text: String,
                                   source: BookSource,
                                   bookKey: String? = nil) -> String {
        guard text.range(of: "@get:{", options: .caseInsensitive) != nil else { return text }
        var result = text
        while let open = result.range(of: "@get:{", options: .caseInsensitive) {
            guard let close = result[open.upperBound...].firstIndex(of: "}") else { break }
            let key = String(result[open.upperBound..<close])
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let value = BookSourceVariableStore.shared.scopedVariable(
                key, for: source.sourceURL, bookKey: bookKey) ?? ""
            let end = result.index(after: close)
            result.replaceSubrange(open.lowerBound..<end, with: value)
        }
        return result
    }

    /// Legado 单花括号模板：`{$.bookId}` → item 上的 JSONPath 取值。
    /// 任一占位符取不到时返回 nil（保持原规则，交给后续分支兜底）。
    static func expandSingleBrace(_ rule: String, item: Any) -> String? {
        guard let regex = try? NSRegularExpression(pattern: "\\{([^{}]+)\\}") else { return nil }
        let range = NSRange(location: 0, length: (rule as NSString).length)
        let matches = regex.matches(in: rule, range: range)
        guard !matches.isEmpty else { return nil }
        var result = rule
        for match in matches.reversed() {
            guard match.numberOfRanges > 1,
                  let innerRange = Range(match.range(at: 1), in: rule) else { continue }
            let inner = String(rule[innerRange]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard inner.hasPrefix("$") else { continue }
            let value = LegadoJSONPath.stringValues(inner, in: item).first ?? ""
            guard !value.isEmpty else { return nil }
            if let fullRange = Range(match.range(at: 0), in: result) {
                result.replaceSubrange(fullRange, with: value)
            }
        }
        return result == rule ? nil : result
    }

    private func ruleValue(_ rule: String,
                           json: Any?,
                           document: HTMLDocument,
                           context: LegadoRuleContext) -> String {
        let trimmed = rule.trimmingCharacters(in: .whitespacesAndNewlines)
        // `@get:{key}`：整规则为变量取值（Legado 通用语法，优质粉鲍等短剧集书源使用）。
        if let getKey = Self.getRuleKey(trimmed) {
            let scope = context.source.sourceURL
            return BookSourceVariableStore.shared.scopedVariable(
                getKey, for: scope, bookKey: context.bookScopeKey) ?? ""
        }
        // `@put:{key:value}` 后缀：主规则照常求值，同时把 value 存入变量。
        // value 以 `@` 开头时表示按选择器规则再求值（如 `@@h3.-1@text`）。
        var working = trimmed
        var pendingPuts: [(key: String, rule: String?, literal: String?)] = []
        if let parsed = Self.splitPutRules(trimmed) {
            pendingPuts = parsed.puts
            working = parsed.main
        }
        let (path, regex, replacement) = LegadoRuleEngine.splitRegex(working)
        func finish(_ value: String) -> String {
            var result = value
            if let regex, !regex.isEmpty {
                result = LegadoRuleEngine.applyRegex(result, pattern: regex, replacement: replacement)
            }
            return result.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        func storePutsIfPending() {
            guard !pendingPuts.isEmpty else { return }
            let scope = context.source.sourceURL
            for put in pendingPuts {
                let value: String
                if let putRule = put.rule {
                    value = ruleValue(putRule, json: json, document: document, context: context)
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                } else {
                    value = put.literal ?? ""
                }
                BookSourceVariableStore.shared.setScopedVariable(
                    value, key: put.key, for: scope, bookKey: context.bookScopeKey)
            }
        }
        defer { storePutsIfPending() }
        if path.hasPrefix("$"), let json {
            return finish(LegadoJSONPath.stringValues(Self.normalizedJSONPath(path), in: json).first ?? "")
        }
        // 详情规则把 JSON 根对象作为 item 传入：`{{$..theme}}` 这类模板规则需要它
        // 才能取值（HTML 文档本身没有 JSON 字段）。`{"code":200,"data":[]}` 空壳不算
        // 有效数据，继续按 HTML 空文档处理，让书源脚本走自己的补请求分支。
        var ruleItem: Any?
        if let json {
            let serialized = LegadoJSONPath.stringify(json) ?? ""
            ruleItem = LegadoJavaScriptEngine.isSoftEmptyAPIEnvelope(serialized) ? nil : json
        }
        let htmlValue = LegadoRuleEngine.value(working, in: document, context: context,
                                               item: ruleItem)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if !htmlValue.isEmpty { return htmlValue }
        // HTML 分支取空后回退 JSON 裸字段（`author`/`intro` 等 APP 接口书源写法）。
        if let json, !path.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let bare = finish(LegadoJSONPath.stringValues("$." + Self.normalizedJSONPath(path), in: json).first ?? "")
            if !bare.isEmpty { return bare }
        }
        return htmlValue
    }

    private struct InitRuleResult {
        let jsonRoot: Any?
        let content: String?
    }

    /// 执行 `ruleBookInfo.init`。
    ///
    /// 阅读 3.0 的初始化规则不是单个脚本：它可能是 `@put:{...}`，也可能是
    /// `@js` / `<js>` 与 `@put` 组成的多段流水线（例如先 `java.setContent()`，
    /// 再保存字段，最后返回处理后的页面）。这里统一走规则引擎，JS 返回 JSON
    /// 时作为后续字段的根对象，返回 HTML 时作为后续详情规则的新文档。
    private func evaluateInitRule(_ rule: String,
                                  json: Any?,
                                  document: HTMLDocument,
                                  raw: String,
                                  context: LegadoRuleContext) -> InitRuleResult? {
        let lower = rule.lowercased()
        let pipeline = lower.contains("@js:")
            || lower.contains("<js>")
            || rule.contains("@put:")
            || rule.contains("@get:")
            || rule.contains("{{")
        if pipeline {
            let output = LegadoRuleEngine.value(rule, in: document, context: context,
                                                text: raw)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if let value = Self.jsonValue(from: output) {
                return InitRuleResult(jsonRoot: value, content: nil)
            }
            return output.isEmpty ? nil : InitRuleResult(jsonRoot: nil, content: output)
        }
        guard let path = Self.initJSONPath(rule), let json else { return nil }
        guard let value = LegadoJSONPath.values(path, in: json).first else { return nil }
        return InitRuleResult(jsonRoot: value, content: nil)
    }

    /// `init` 的 JSONPath 允许省略 `$`（七猫写作 `data.book`），统一补成标准路径。
    static func initJSONPath(_ rule: String) -> String? {
        let (path, _, _) = LegadoRuleEngine.splitRegex(rule)
        guard !path.isEmpty else { return nil }
        return path.hasPrefix("$") ? path : "$." + path
    }

    /// 解析 JSON 文本；不是合法 JSON 时返回 nil（HTML 页面不应被当成 JSON 处理）。
    private static func jsonValue(from text: String) -> Any? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("{") || trimmed.hasPrefix("[") else { return nil }
        guard let data = trimmed.data(using: .utf8) else { return nil }
        return try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
    }

    /// 把 `ruleBookInfo.tocUrl` 求值成「请求描述」。
    ///
    /// 它可能是三种写法：
    /// 1. 普通选择器（`#list@href`）→ 需要先解析相对地址；
    /// 2. 完整地址模板（`https://.../all?bookId={{$..id}}`）→ 直接构造请求；
    /// 3. 带选项的地址（`地址,{method,body,headers}` / `@put:{...}`）→ 交给 LegadoRequestSpec。
    func tocRequestTarget(_ rule: String,
                                  jsonRoot: Any?,
                                  document: HTMLDocument,
                                  context: LegadoRuleContext) -> String {
        // `@put:{bid:$..resourceID}`：阅读 3.0 在发请求前把值写进书源变量，先摘掉这段副作用。
        var text = extractPutSegments(rule, json: jsonRoot, document: document, context: context)
        if text.contains("{{") {
            text = LegadoRuleEngine.expandTemplates(text, item: jsonRoot,
                                                    document: document, context: context) ?? text
        }
        text = Self.expandGetVariables(text, source: context.source,
                                       bookKey: context.bookScopeKey)
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        // 阅读 3.0 约定：地址前加 `:` 表示直接使用该地址（不拼接书源地址）。
        // 得间等 APP 接口书源的 `tocUrl` 会写成 `:https://...`。
        let direct = Self.stripDirectURLPrefix(trimmed)
        if direct.hasPrefix("$") {
            guard let jsonRoot else { return "" }
            let (path, regex, replacement) = LegadoRuleEngine.splitRegex(direct)
            var value = LegadoJSONPath.stringValues(path, in: jsonRoot).first ?? ""
            if let regex, !regex.isEmpty {
                value = LegadoRuleEngine.applyRegex(value, pattern: regex, replacement: replacement)
            }
            return value.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if looksLikeRequestTemplate(direct) { return direct }
        // 阅读 3.0 的 `tocUrl` 使用 `getString(..., isUrl = true)`：
        // 选择器命中多个链接时取第一个，不能把多个地址按换行拼成一个无效 URL。
        return LegadoRuleEngine.firstValue(direct, in: document, context: context)
    }

    /// 阅读 3.0 地址规则的前导 `:` 表示「直接使用该地址」。
    static func stripDirectURLPrefix(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix(":") else { return trimmed }
        return String(trimmed.dropFirst()).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// `ruleBookInfo.tocUrl` 的异步入口：`@webjs:` 形态先在网页上下文里算出目录地址。
    ///
    /// 目录地址写成网页脚本的书源，签名 / 令牌同样只能从页面里拿；
    /// 非 `@webjs:` 规则原样交给同步版本，行为完全不变。
    func tocRequestTargetAsync(_ rule: String,
                               jsonRoot: Any?,
                               document: HTMLDocument,
                               context: LegadoRuleContext,
                               book: RemoteBook) async -> String {
        guard let webRule = WebContextRule.parse(rule) else {
            return tocRequestTarget(rule, jsonRoot: jsonRoot, document: document, context: context)
        }
        guard let pageURL = WebContextPage.resolve(bookURL: book.bookURL,
                                                   sourceURL: context.source.sourceURL) else {
            return ""
        }
        let runContext = WebContextRunContext(pageURL: pageURL,
                                              referer: context.source.sourceURL,
                                              source: context.source,
                                              book: context.book,
                                              chapter: context.chapter,
                                              pageTimeout: TimeInterval(BookSourceRuntime.shared.catalogTimeout),
                                              scriptTimeout: TimeInterval(BookSourceRuntime.shared.jsTimeout),
                                              totalTimeout: TimeInterval(BookSourceRuntime.shared.catalogTimeout) + 20,
                                              stage: .toc)
        return (try? await WebContextService.shared.resolveURL(rule: webRule, context: runContext)) ?? ""
    }

    private func looksLikeRequestTemplate(_ text: String) -> Bool {
        if text.hasPrefix("http://") || text.hasPrefix("https://") { return true }
        // `选择器@href##$##,{"charset":"gbk"}` 里的 `,{` 属于正则替换结果，
        // 不是整条规则就是 URL；只有选项前的头部本身像地址时才按请求模板处理。
        if let options = text.range(of: ",{") {
            let head = String(text[..<options.lowerBound])
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if head.hasPrefix("http://") || head.hasPrefix("https://")
                || (head.hasPrefix("/") && !head.hasPrefix("//")) {
                return true
            }
        }
        if text.contains("@put:") { return true }
        // 相对路径（`/book/1.html`）直接当请求地址；`//div` 是 XPath，`xxx@href` 是选择器，都要排除。
        if text.hasPrefix("/"), !text.hasPrefix("//"), !text.contains("@"), !text.contains("##") {
            return true
        }
        return false
    }

    private func tocSpec(from target: String, source: BookSource, base: URL) -> LegadoRequestSpec? {
        let trimmed = target.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.hasPrefix("http://") || trimmed.hasPrefix("https://") || trimmed.contains(",{") {
            return prepareRequest(trimmed, source: source)
        }
        guard let absolute = resolveTOCURL(trimmed, base: base) else { return nil }
        return prepareRequest(absolute.absoluteString, source: source)
    }

    /// 摘出 `@put:{key:规则,...}` 片段并把值写入书源变量，返回去掉该片段后的字符串。
    func extractPutSegments(_ rule: String,
                                    json: Any?,
                                    document: HTMLDocument,
                                    context: LegadoRuleContext) -> String {
        var text = rule
        while let parsed = Self.splitPutRules(text) {
            for put in parsed.puts {
                let value: String
                if let putRule = put.rule {
                    value = ruleValue(putRule, json: json, document: document, context: context)
                } else {
                    value = put.literal ?? ""
                }
                BookSourceVariableStore.shared.setScopedVariable(
                    value, key: put.key, for: context.source.sourceURL,
                    bookKey: context.bookScopeKey)
            }
            text = parsed.main
        }
        return text
    }

    private static func matchingBrace(in text: String, from start: String.Index) -> String.Index? {
        var depth = 1
        var index = start
        var quote: Character?
        var escaped = false
        while index < text.endIndex {
            let ch = text[index]
            if let activeQuote = quote {
                if escaped {
                    escaped = false
                } else if ch == "\\" {
                    escaped = true
                } else if ch == activeQuote {
                    quote = nil
                }
                index = text.index(after: index)
                continue
            }
            if ch == "\"" || ch == "'" {
                quote = ch
            } else if ch == "{" {
                depth += 1
            } else if ch == "}" {
                depth -= 1
                if depth == 0 { return index }
            }
            index = text.index(after: index)
        }
        return nil
    }

    /// 按顶层逗号切分（跳过 `{}` / `[]` / 引号里的逗号）。
    private static func splitTopLevel(_ text: String) -> [String] {
        var parts: [String] = []
        var buffer = ""
        var depth = 0
        var quote: Character?
        var escaped = false
        for ch in text {
            if let q = quote {
                buffer.append(ch)
                if escaped {
                    escaped = false
                } else if ch == "\\" {
                    escaped = true
                } else if ch == q {
                    quote = nil
                }
                continue
            }
            switch ch {
            case "\"", "'":
                quote = ch
                buffer.append(ch)
            case "{", "[":
                depth += 1
                buffer.append(ch)
            case "}", "]":
                depth -= 1
                buffer.append(ch)
            case "," where depth == 0:
                parts.append(buffer)
                buffer = ""
            default:
                buffer.append(ch)
            }
        }
        if !buffer.trimmingCharacters(in: .whitespaces).isEmpty { parts.append(buffer) }
        return parts
    }

    /// 从一份页面源码解析目录（诊断入口：走与 `detail` 完全相同的规则链路）。
    ///
    /// 用于书源诊断与离线回归：不需要真的把详情页请求一遍，也能看到目录规则算出了什么。
    func chapters(inHTML html: String,
                  source: BookSource,
                  book: RemoteBook,
                  base: URL,
                  json: Any? = nil,
                  applyOrder: Bool = true) async throws -> (chapters: [RemoteChapter], issue: TocIssue?) {
        try await parseChapters(document: HTMLDocument.parse(html),
                                json: json,
                                base: base,
                                source: source,
                                book: book,
                                applyOrder: applyOrder,
                                responseText: html)
    }

    /// 直接按响应文本解析书籍列表（离线测试 / 内部复用）。
    ///
    /// 与网络入口共用 `parseBooks`，不写缓存、不记健康度。
    func books(inResponse text: String,
               source: BookSource,
               base: URL,
               rule: [String: String]? = nil) throws -> [RemoteBook] {
        let response = BookSourceResponse(data: Data(text.utf8), text: text,
                                          finalURL: base, statusCode: 200)
        let resolved = rule ?? source.ruleDictionary("ruleSearch")
        return try parseBooks(response: response, rule: resolved, source: source)
    }

    private func parseChapters(document: HTMLDocument,
                               json: Any?,
                               base: URL,
                               source: BookSource,
                               book: RemoteBook,
                               applyOrder: Bool = true,
                               responseText: String? = nil,
                               tocRule: [String: String]? = nil) async throws -> (chapters: [RemoteChapter], issue: TocIssue?) {
        let resolvedRule = tocRule ?? source.ruleDictionary("ruleToc")
        let configured = try await parseChaptersUsingRules(
            document: document,
            json: json,
            base: base,
            source: source,
            book: book,
            applyOrder: applyOrder,
            responseText: responseText,
            configuredRule: resolvedRule
        )
        guard configured.chapters.isEmpty else { return configured }

        let listRule = resolvedRule["chapterList"]?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !listRule.isEmpty else { return configured }

        let fallback = semanticFallbackChapters(document: document,
                                                base: base,
                                                source: source,
                                                book: book,
                                                applyOrder: applyOrder,
                                                rule: resolvedRule)
        guard !fallback.isEmpty else { return configured }
        return (fallback, nil)
    }

    private func semanticFallbackChapters(document: HTMLDocument,
                                          base: URL,
                                          source: BookSource,
                                          book: RemoteBook,
                                          applyOrder: Bool,
                                          rule: [String: String]? = nil) -> [RemoteChapter] {
        let listRule = (rule ?? source.ruleDictionary("ruleToc"))["chapterList"]?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !listRule.isEmpty else { return [] }
        let fallback = LegadoSemanticFallback.chapters(in: document, book: book, base: base)
        let reversed = listRule.hasPrefix("-") && applyOrder
        return reversed ? Array(fallback.reversed()) : fallback
    }

    private func parseChaptersUsingRules(document: HTMLDocument,
                                         json: Any?,
                                         base: URL,
                                         source: BookSource,
                                         book: RemoteBook,
                                         applyOrder: Bool = true,
                                         responseText: String? = nil,
                                         configuredRule: [String: String]? = nil) async throws -> (chapters: [RemoteChapter], issue: TocIssue?) {
        let rule = configuredRule ?? source.ruleDictionary("ruleToc")
        var listRule = (rule["chapterList"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !listRule.isEmpty else { return ([], .noRule) }
        // 阅读 3.0 约定：章节目录规则前加 `-` 表示倒序（从最新章到最旧章）。
        var reversedOrder = false
        if listRule.hasPrefix("-") {
            reversedOrder = true
            listRule = String(listRule.dropFirst()).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        // 多页目录必须按「整本」倒序，而不是每页各倒一次：页 1 [100..91] + 页 2 [90..81]
        // 逐页倒序再拼接会得到 91..100,81..90 这种乱序。分页调用方传 applyOrder: false，
        // 抓完全部页后整体 reverse 一次。
        func ordered(_ chapters: [RemoteChapter]) -> [RemoteChapter] {
            guard applyOrder else { return chapters }
            return reversedOrder ? chapters.reversed() : chapters
        }
        let nameRule = rule["chapterName"] ?? "text"
        let urlRule = rule["chapterUrl"] ?? "href"
        // 分卷目录的卷标题标记（如墨阁的 `$.isVolume`）：命中即跳过，避免卷名被当成章节。
        let volumeRule = (rule["isVolume"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let context = LegadoRuleContext(source: source, baseURL: base,
                                        book: ["name": book.name, "author": book.author,
                                               "bookUrl": book.bookURL, "origin": book.bookURL])

        // 0) `<js>...</js>` 后接 JSONPath（七猫等 APP 接口书源的组合写法）：
        //    先执行 JS（副作用可写书源变量，返回值即响应文本），再把剩余路径
        //    作用于 JS 返回的 JSON 文本。
        var effectiveListRule = listRule
        var effectiveJSON = json
        if let jsRange = listRule.range(of: "</js>", options: .caseInsensitive) {
            let jsPart = String(listRule[..<jsRange.upperBound])
            let remainder = String(listRule[jsRange.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
            if let js = LegadoRuleEngine.jsBody(jsPart), !remainder.isEmpty,
               Self.normalizedJSONPath(remainder).hasPrefix("$") || Self.looksJSONPath(remainder) {
                let input = LegadoJSONPath.stringify(json) ?? document.root.outerHTML
                let output = LegadoJavaScriptEngine.shared.evaluate(js, result: input, context: context).first ?? ""
                if let parsed = Self.jsonValue(from: output) {
                    effectiveJSON = parsed
                    effectiveListRule = remainder
                }
            }
        }

        // 1) JSON 目录：`$.rows` / `$.data.chapterList[*]` / 相对路径 `data.chapter_lists` / `result.xxx`。
        if effectiveJSON == nil {
            let normalized = Self.normalizedJSONPath(effectiveListRule)
            if normalized.hasPrefix("$") || Self.looksJSONPath(normalized) {
                return ([], .parseFailed)
            }
        }
        if let jsonRoot = effectiveJSON, Self.isJSONListRule(effectiveListRule) {
            let items = Self.jsonListItems(rule: effectiveListRule, in: jsonRoot)
            guard !items.isEmpty else { return ([], .emptyList) }
            let batchedNames = batchedJSONFieldValues(nameRule, items: items, context: context)
            let batchedURLs = batchedJSONFieldValues(urlRule, items: items, context: context)
            let batchedVolumes = volumeRule.isEmpty
                ? nil
                : batchedJSONFieldValues(volumeRule, items: items, context: context)
            var chapters: [RemoteChapter] = []
            for (index, item) in items.enumerated() {
                if let chapter = makeChapter(fromJSON: item, nameRule: nameRule, urlRule: urlRule,
                                             context: context, base: base,
                                             fallbackURL: book.bookURL,
                                             volumeRule: volumeRule,
                                             precomputedName: batchedNames?[index],
                                             precomputedURL: batchedURLs?[index],
                                             precomputedVolume: batchedVolumes?[index]) {
                    chapters.append(chapter)
                }
            }
            return ordered(chapters).isEmpty ? ([], .fieldMapping) : (ordered(chapters), nil)
        }

        // 2) 列表级规则：三种形态共用同一套「片段 → 章节」解析。
        //    - `@webjs:`：页面上下文里跑脚本（需要 DOM / 站点凭证的目录）；
        //    - `选择器@js:脚本`：选择器命中的节点以 HTML 数组形式绑给脚本；
        //    - 普通选择器：直接取节点。
        var nodes: [HTMLNode] = []
        if let webRule = WebContextRule.parse(listRule) {
            guard let pageURL = WebContextPage.resolve(bookURL: book.bookURL,
                                                       sourceURL: source.sourceURL) else {
                return ([], .requestNotSent)
            }
            let runContext = WebContextRunContext(
                pageURL: pageURL,
                referer: source.sourceURL,
                source: source,
                book: ["name": book.name, "author": book.author,
                       "bookUrl": book.bookURL, "origin": book.bookURL],
                pageTimeout: TimeInterval(BookSourceRuntime.shared.catalogTimeout),
                scriptTimeout: TimeInterval(BookSourceRuntime.shared.jsTimeout),
                totalTimeout: TimeInterval(BookSourceRuntime.shared.catalogTimeout) + 20,
                stage: .toc)
            guard let output = try? await WebContextService.shared.execute(rule: webRule, context: runContext) else {
                return ([], .parseFailed)
            }
            let fragments = output.items.isEmpty ? [output.text] : output.items
            let converted = convertFragments(fragments,
                                             nameRule: nameRule,
                                             urlRule: urlRule,
                                             context: context,
                                             base: URL(string: pageURL) ?? base,
                                             volumeRule: volumeRule,
                                             remainder: nil)
            if !converted.chapters.isEmpty { return (ordered(converted.chapters), nil) }
            nodes = converted.nodes
            if nodes.isEmpty { return ([], .fieldMapping) }
        } else if let pipeline = evaluateListRulePipeline(
            listRule,
            document: document,
            context: context,
            responseText: responseText ?? json.flatMap { LegadoJSONPath.stringify($0) }
        ) {
            let fragments = pipeline.fragments
                .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            let converted = convertFragments(fragments,
                                             nameRule: nameRule,
                                             urlRule: urlRule,
                                             context: context,
                                             base: base,
                                             volumeRule: volumeRule,
                                             remainder: nil)
            if !converted.chapters.isEmpty { return (ordered(converted.chapters), nil) }
            nodes = converted.nodes
            if nodes.isEmpty { nodes = pipeline.nodes }
            if nodes.isEmpty { return ([], .fieldMapping) }
        } else {
            nodes = document.selectMerged(listRule)
        }

        // 3) 目录用 JS 生成时，脚本可能返回 HTML 片段数组，也可能返回结构化对象数组。
        //    `<js>...</js>selector` 形式的尾随选择器需作用于 JS 输出的 HTML（全本小说等写法）。
        if nodes.isEmpty, let js = LegadoRuleEngine.jsBody(listRule) {
            let remainder = LegadoRuleEngine.jsRemainder(listRule)
            let fragments = LegadoJavaScriptEngine.shared
                .evaluate(js, result: responseText ?? document.root.outerHTML, context: context)
                .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            let converted = convertFragments(fragments,
                                             nameRule: nameRule,
                                             urlRule: urlRule,
                                             context: context,
                                             base: base,
                                             volumeRule: volumeRule,
                                             remainder: remainder)
            if !converted.chapters.isEmpty { return (ordered(converted.chapters), nil) }
            nodes = converted.nodes
            if nodes.isEmpty { return ([], .fieldMapping) }
        }
        guard !nodes.isEmpty else { return ([], .emptyList) }

        // 3) HTML 目录节点。
        var chapters: [RemoteChapter] = []
        for node in nodes {
            let name = LegadoRuleEngine.value(nameRule, in: [node], context: context)
            let href = LegadoRuleEngine.value(urlRule, in: [node], context: context)
            guard !name.isEmpty else { continue }
            chapters.append(RemoteChapter(name: name, url: resolve(href, base: base)))
        }
        if chapters.isEmpty { return ([], .fieldMapping) }
        return (ordered(chapters), nil)
    }

    /// 把脚本产出的片段整理成章节或节点。
    ///
    /// 片段可能是 JSON 对象、JSON 数组，也可能是 HTML 片段（`<li>...</li>`）：
    /// 分卷目录类书源的列表脚本返回 `[{href,text,volume}]`，其余仍返回 HTML 片段。
    /// `remainder` 是 `<js>...</js>选择器` 里的尾随选择器。
    private func convertFragments(_ fragments: [String],
                                  nameRule: String,
                                  urlRule: String,
                                  context: LegadoRuleContext,
                                  base: URL,
                                  volumeRule: String?,
                                  remainder: String?) -> (chapters: [RemoteChapter], nodes: [HTMLNode]) {
        var chapters: [RemoteChapter] = []
        var nodes: [HTMLNode] = []
        for fragment in fragments {
            guard let data = fragment.data(using: .utf8) else { continue }
            if let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                if let chapter = makeChapter(fromJSON: object, nameRule: nameRule, urlRule: urlRule,
                                             context: context, base: base,
                                             volumeRule: volumeRule) {
                    chapters.append(chapter)
                }
            } else if let array = try? JSONSerialization.jsonObject(with: data) as? [Any] {
                for element in array {
                    guard let dict = element as? [String: Any] else { continue }
                    if let chapter = makeChapter(fromJSON: dict, nameRule: nameRule, urlRule: urlRule,
                                                 context: context, base: base,
                                                 volumeRule: volumeRule) {
                        chapters.append(chapter)
                    }
                }
            } else {
                let parsed = HTMLDocument.parse(fragment)
                // 尾随选择器命中时用它取节点；否则取片段顶层元素（单个 `<a>`/`<dd>`
                // 不能再包一层 #document，否则 `href` 这类首步属性规则取不到）。
                let selected = (remainder.flatMap { parsed.selectMerged($0) }) ?? []
                nodes.append(contentsOf: selected.isEmpty ? parsed.topLevelElements : selected)
            }
        }
        return (chapters, nodes)
    }

    /// 执行列表级规则中的 JS 分段流水线：
    /// - `选择器\n<js>...</js>`：选择器结果以 HTML 数组交给脚本；
    /// - `<js>...</js>选择器`：脚本输出 HTML 后再套选择器；
    /// - `选择器@js:脚本`：与前者同源，统一走分段执行。
    /// 返回 nil 表示规则不含 JS 分段，调用方继续走普通选择器。
    private func evaluateListRulePipeline(_ rule: String,
                                          document: HTMLDocument,
                                          context: LegadoRuleContext,
                                          responseText: String? = nil)
        -> (nodes: [HTMLNode], fragments: [String])? {
        let segments = LegadoRuleEngine.splitSourceRule(rule)
        guard segments.contains(where: { if case .js = $0 { return true }; return false }) else {
            return nil
        }
        var nodes: [HTMLNode]?
        var fragments: [String]?
        for (index, segment) in segments.enumerated() {
            switch segment {
            case .rule(let selector):
                if index == 0 {
                    nodes = document.selectMerged(selector)
                    fragments = nil
                } else if let existing = nodes {
                    nodes = existing.flatMap { node in
                        HTMLDocument.descendantsMatching(selector, in: [node], includeSelf: true)
                    }
                    fragments = nil
                } else if let existing = fragments {
                    var selected: [HTMLNode] = []
                    for fragment in existing {
                        selected.append(contentsOf: HTMLDocument.parse(fragment).selectMerged(selector))
                    }
                    nodes = selected
                    fragments = nil
                }
            case .js(let code):
                if index == 0 {
                    let input = responseText ?? document.root.outerHTML
                    fragments = LegadoJavaScriptEngine.shared.evaluate(code, result: input, context: context)
                    nodes = nil
                } else if let existing = nodes {
                    fragments = LegadoJavaScriptEngine.shared.evaluate(
                        code,
                        resultItems: existing.map(\.outerHTML),
                        context: context
                    )
                    nodes = nil
                } else if let existing = fragments {
                    fragments = LegadoJavaScriptEngine.shared.evaluate(
                        code,
                        resultItems: existing,
                        context: context
                    )
                }
            }
        }
        return (nodes ?? [], fragments ?? [])
    }

    /// JSON 目录项 → 章节模型；地址是请求模板时一并保存请求描述。
    func makeChapter(fromJSON item: Any,
                     nameRule: String,
                     urlRule: String,
                     context: LegadoRuleContext,
                     base: URL,
                     fallbackURL: String = "",
                     volumeRule: String? = nil,
                     precomputedName: String? = nil,
                     precomputedURL: String? = nil,
                     precomputedVolume: String? = nil) -> RemoteChapter? {
        let name = (precomputedName ?? jsonFieldValue(nameRule, item: item, context: context))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return nil }
        var rawURL = (precomputedURL ?? jsonFieldValue(urlRule, item: item, context: context))
            .trimmingCharacters(in: .whitespacesAndNewlines)

        // 卷标题（分卷目录里的「第一卷：xxx」）不是章节：书源用 isVolume 标记，
        // 这类条目没有自己的正文地址。必须整条跳过，不能回退成书页地址——
        // 否则阅读页会拿详情页去套正文规则，显示「没有获取到内容」。
        if let volumeRule, !volumeRule.isEmpty,
           isTruthy(precomputedVolume ?? jsonFieldValue(volumeRule, item: item, context: context)) {
            return nil
        }
        if rawURL.isEmpty, isVolumeLikeItem(item, name: name) { return nil }

        // 单页型书源（优质粉鲍等短剧集）：列表只有占位项、无 chapterUrl 规则，
        // 章节地址回退到书页本身。
        if rawURL.isEmpty { rawURL = fallbackURL }
        guard !rawURL.isEmpty else { return nil }
        var spec = LegadoRequestSpec.objectSpec(from: rawURL) ?? LegadoRequestSpec.parse(rawURL)
        if let absolute = URL(string: spec.url, relativeTo: base)?.absoluteString {
            spec.url = absolute
        }
        let needsSpec = spec.hasRequestOptions
        return RemoteChapter(name: name, url: spec.url, requestSpec: needsSpec ? spec : nil)
    }

    /// 书源用 `true` / `1` / `"true"` 等标记的布尔字段。
    private func isTruthy(_ value: String) -> Bool {
        let lower = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return ["true", "1", "yes", "y", "是"].contains(lower)
    }

    /// 没有 `isVolume` 规则时，按条目字段与名称兜底识别卷标题。
    ///
    /// 只在「确实没有章节地址」时才调用，因此不会误伤正常的单页型书源：
    /// 那些书源的列表项同样没有地址，但名称不是卷名样式，且通常带正文标记。
    private func isVolumeLikeItem(_ item: Any, name: String) -> Bool {
        guard let dict = item as? [String: Any] else { return false }
        // 站点常见的卷标记字段
        for key in ["isVolume", "volume", "isVolumeTitle"] {
            if let flag = dict[key] as? Bool, flag { return true }
            if let text = dict[key] as? String, isTruthy(text) { return true }
            if let number = dict[key] as? NSNumber, number.boolValue { return true }
        }
        // 站点把卷条目的 kind 标成 volume（本条目 no=0、url 为空）
        if let kind = dict["kind"] as? String, kind.lowercased().contains("volume") { return true }
        // 名称样式兜底：以「第X卷」开头、且**不含章节正文标识**。
        // 只靠名字太容易误伤（有书把第一章叫「第一卷 风起」），所以还要求
        // 条目自身缺少章节常见字段（no / url / readable / wordCount 全无）。
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        let looksLikeVolumeTitle = trimmed.hasPrefix("第") && trimmed.contains("卷") && trimmed.count <= 24
        guard looksLikeVolumeTitle else { return false }
        let hasChapterFields = dict.keys.contains { key in
            ["no", "url", "readable", "wordCount", "wordcount", "index"].contains(key.lowercased())
        }
        // 有章节字段但没有 url，说明是站点自己的结构差异，交给上层按空地址跳过即可，
        // 不能凭名字判定成卷，避免误删真实章节。
        return !hasChapterFields
    }

    /// 下一页目录请求：JSON 路径直接给出地址数组，其余交给 pageRequests。
    /// 目录分页的抓取产物提供者（生产走真实网络，测试注入桩）。
    typealias TocPageFetcher = (LegadoRequestSpec, String) async throws -> TocFetchedPage

    /// 通用目录分页执行器。
    ///
    /// 只做四件事：按 `nextTocUrl` 规则排队 → 逐页抓取 → 交给 `TocMerger` 合并 → 记录终止原因。
    /// 小说与漫画共用同一条链路，不含任何站点判断。
    ///
    /// 终止条件（缺一不可）：
    /// - 队列为空（没有更多下一页）；
    /// - 下一页地址与已访问页重复（规则打转 / 站点忽略分页参数）；
    /// - 连续 `emptyPageTolerance` 页没有新增章节（数据没变，继续抓没有意义）；
    /// - 页数上限（`pageLimit`，同时把 `hasMore` 标出来）；
    /// - 调用方取消。
    func paginateTableOfContents(seed: [RemoteChapter],
                                 rule: String,
                                 document: HTMLDocument,
                                 json: Any?,
                                 base: URL,
                                 source: BookSource,
                                 book: RemoteBook,
                                 applyOrder: Bool,
                                 responseText: String? = nil,
                                 pageLimit: Int = TocPaginationLimits.maxPages,
                                 pageRetries: Int = TocPaginationLimits.pageRetries,
                                 fetch: TocPageFetcher? = nil,
                                 taskID: UUID? = nil,
                                 initialRequest: LegadoRequestSpec? = nil)
        async -> (chapters: [RemoteChapter], report: TocPaginationReport) {
        var merger = TocMerger(seed: seed)
        var report = TocPaginationReport()
        guard pageLimit > 0 else {
            report.stop = .pageLimit
            report.hasMore = true
            return (merger.chapters, report)
        }

        let scopeBook = ["name": book.name, "bookUrl": book.bookURL]
        let paginationTaskID = taskID ?? UUID()
        let requestContextKey = "toc:\(book.bookURL)"
        let configuredRule = resolvedRuleConfiguration(
            family: "ruleToc",
            source: source,
            stage: .toc,
            taskID: paginationTaskID,
            requestURL: base.absoluteString,
            requestContextKey: requestContextKey)
        func makeContext(baseURL: URL, page: Int) -> LegadoRuleContext {
            LegadoRuleContext(source: source,
                              baseURL: baseURL,
                              book: scopeBook,
                              page: page,
                              stage: .toc,
                              taskID: paginationTaskID,
                              requestContextKey: requestContextKey)
        }

        // 首页已是第 1 页：第一批「下一页」按第 2 页求值，`{{page}}` 类模板才有意义。
        var queue = nextTocRequests(rule: rule,
                                    document: document,
                                    json: json,
                                    context: makeContext(baseURL: base, page: 2),
                                    base: base,
                                    source: source,
                                    limit: pageLimit,
                                    responseText: responseText)
        recordDynamicPaginationQueue(queue,
                                     source: source,
                                     stage: .toc,
                                     taskID: paginationTaskID,
                                     requestURL: base.absoluteString,
                                     requestContextKey: requestContextKey)
        var visited: Set<String> = [
            LegadoRequestSpec.requestIdentity(url: base.absoluteString)
        ]
        if let initialRequest {
            visited.insert(initialRequest.requestIdentity)
        }
        var pageNumber = 1
        var emptyStreak = 0
        let referer = book.bookURL.isEmpty ? source.sourceURL : book.bookURL
        let loadPage: TocPageFetcher = fetch ?? { spec, referer in
            try await self.fetchTocPage(spec, referer: referer, source: source,
                                        book: book, page: pageNumber,
                                        taskID: paginationTaskID,
                                        requestContextKey: requestContextKey)
        }

        while !queue.isEmpty {
            if Task.isCancelled {
                report.stop = .cancelled
                break
            }
            if report.additionalPages >= pageLimit {
                report.stop = .pageLimit
                report.hasMore = true
                break
            }

            let next = queue.removeFirst()
            let key = next.requestIdentity
            guard visited.insert(key).inserted else {
                // 与当前页 / 已抓页相同：跳过，避免在同一个地址上打转。
                report.skippedPages.append(next.url)
                continue
            }

            pageNumber += 1
            // 单页失败先重试一次（超时 / 传输 / 5xx）；403、404 这类换个时间也一样的错误不重试。
            var fetched: TocFetchedPage?
            var failure: Error?
            var usedRetry = false
            for attempt in 0...max(0, pageRetries) {
                do {
                    fetched = try await loadPage(next, referer)
                    failure = nil
                    if attempt > 0 { usedRetry = true }
                    break
                } catch let error where Self.isCancellationError(error) {
                    failure = CancellationError()
                    break
                } catch {
                    failure = error
                    if attempt < pageRetries, Self.isRetryableTOCFailure(error) { continue }
                    break
                }
            }
            if Task.isCancelled {
                report.stop = .cancelled
                break
            }
            guard let page = fetched else {
                report.failedPages.append(next.url)
                if let failure, Self.isCancellationError(failure) {
                    report.stop = .cancelled
                    break
                }
                continue
            }
            report.additionalPages += 1
            if usedRetry { report.retriedPages += 1 }
            do {
                let pageDocument = HTMLDocument.parse(page.text)
                let pageJSON = page.json ?? Self.jsonValue(from: page.text)
                let parsed = try await parseChapters(document: pageDocument,
                                                     json: pageJSON,
                                                     base: page.finalURL,
                                                     source: source,
                                                     book: book,
                                                     applyOrder: applyOrder,
                                                     responseText: page.text,
                                                     tocRule: configuredRule)
                let added = merger.append(parsed.chapters)
                emptyStreak = added == 0 ? emptyStreak + 1 : 0
                if emptyStreak >= TocPaginationLimits.emptyPageTolerance {
                    report.stop = .noProgress
                    break
                }
                // 下一页可能要在新页面上重新求值（页内「下一页」链接 / 相对地址）。
                queue.append(contentsOf: nextTocRequests(rule: rule,
                                                         document: pageDocument,
                                                         json: pageJSON,
                                                         context: makeContext(baseURL: page.finalURL,
                                                                              page: pageNumber + 1),
                                                         base: page.finalURL,
                                                         source: source,
                                                         // 用完整上限求值：若下一页真的存在，
                                                         // 顶部检查会给出 `.pageLimit` + hasMore，
                                                         // 而不是把「还有更多」误报成「已取全」。
                                                         limit: max(pageLimit, 1),
                                                         responseText: page.text))
                recordDynamicPaginationQueue(queue,
                                             source: source,
                                             stage: .toc,
                                             taskID: paginationTaskID,
                                             requestURL: page.finalURL.absoluteString,
                                             requestContextKey: requestContextKey)
            } catch let error where Self.isCancellationError(error) {
                report.stop = .cancelled
                break
            } catch {
                // 解析失败同样不丢弃已取到的章节：记录地址后继续处理队列里其它页。
                report.failedPages.append(next.url)
            }
        }
        return (merger.chapters, report)
    }

    /// 目录页失败是否值得重试：超时 / 传输错误 / 5xx / 429 视为瞬时失败，
    /// 403 / 404 / 地址非法重试也没有意义。
    static func isRetryableTOCFailure(_ error: Error) -> Bool {
        guard let network = error as? BookSourceNetworkError else { return true }
        switch network {
        case .timeout, .transport, .emptyResponse, .connectionLost,
             .cannotConnect, .dnsFailure, .offline:
            return true
        case .invalidURL, .decodingFailed, .cancelled:
            return false
        case .tlsFailure, .redirectFailed:
            return false
        case .httpStatus(let code):
            return code >= 500 || code == 408 || code == 429
        case .httpResponse(let failure):
            return failure.statusCode >= 500 || failure.statusCode == 408
                || failure.statusCode == 429
        }
    }

    /// 目录响应是否「可解析」：空串、纯空白、空壳脚本页都视为无效。
    ///
    /// 这类响应 HTTP 状态正常，网络层不会重试，但业务层一定拿不到章节。
    static func isUsableTOCPage(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        if trimmed.hasPrefix("{") || trimmed.hasPrefix("[") { return true }
        guard trimmed.contains("<") else { return false }
        let document = HTMLDocument.parse(trimmed)
        // 空壳页常见形态是只有 script/style，解析后「有节点」但没有任何可读内容。
        if !document.select("a").isEmpty { return true }
        return !document.root.jsoupText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// 规则未命中时的桌面 UA 回退条件。
    ///
    /// 不覆盖书源显式声明的 UA，也不重放带请求体的请求；只有普通 GET HTML
    /// 页面才值得再取一次另一套响应式 DOM。
    static func isHTMLResponseText(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.hasPrefix("{"), !trimmed.hasPrefix("[") else {
            return false
        }
        return trimmed.contains("<")
    }

    static func desktopHTMLRetrySpec(_ spec: LegadoRequestSpec,
                                     effectiveHeaders: [String: String])
        -> LegadoRequestSpec? {
        guard spec.method.uppercased() == "GET",
              spec.body == nil,
              spec.webView != true,
              BookSourceNetwork.headerValue("User-Agent", in: effectiveHeaders) == nil else {
            return nil
        }
        var retry = spec
        retry.headers["User-Agent"] = BookSourceNetwork.desktopFallbackUserAgent
        return retry
    }

    private func desktopHTMLRetrySpec(_ spec: LegadoRequestSpec,
                                      source: BookSource,
                                      context: LegadoRuleContext) -> LegadoRequestSpec? {
        let baseHeaders = resolvedHeadersCached(for: source, context: context)
        let effectiveHeaders = BookSourceNetwork.mergeHeaders(base: baseHeaders,
                                                              override: spec.headers)
        return Self.desktopHTMLRetrySpec(spec, effectiveHeaders: effectiveHeaders)
    }

    /// 独立目录页返回空壳时做一次有界重试。
    ///
    /// 只用于 `tocUrl` / 语义目录入口这类「明确是目录页」的请求；
    /// 详情页本身不重试，避免正常详情页（正文在别处）被重复请求。
    func retryEmptyTOCPage(spec: LegadoRequestSpec,
                           source: BookSource,
                           referer: String?,
                           context: LegadoRuleContext,
                           previous: BookSourceResponse) async throws -> BookSourceResponse {
        guard TocPaginationLimits.emptyPageRetries > 0 else { return previous }
        var last = previous
        for _ in 0..<TocPaginationLimits.emptyPageRetries {
            try Task.checkCancellation()
            guard let retried = try? await fetchPage(
                spec: spec,
                source: source,
                referer: referer,
                timeout: BookSourceRuntime.shared.catalogTimeout,
                context: context) else {
                continue
            }
            last = retried
            if Self.isUsableTOCPage(retried.text) { return retried }
        }
        return last
    }

    private static func isCancellationError(_ error: Error) -> Bool {
        if error is CancellationError { return true }
        if let network = error as? BookSourceNetworkError,
           case .cancelled = network {
            return true
        }
        return false
    }

    /// 抓取一页目录（生产实现）。
    private func fetchTocPage(_ spec: LegadoRequestSpec,
                              referer: String?,
                              source: BookSource,
                              book: RemoteBook,
                              page: Int,
                              taskID: UUID? = nil,
                              requestContextKey: String = "") async throws -> TocFetchedPage {
        let context = LegadoRuleContext(source: source,
                                        baseURL: URL(string: spec.url),
                                        book: ["name": book.name, "author": book.author,
                                               "bookUrl": book.bookURL, "origin": book.bookURL],
                                        page: page,
                                        stage: .toc,
                                        taskID: taskID,
                                        requestContextKey: requestContextKey)
        let response = try await fetchPage(spec: spec,
                                           source: source,
                                           referer: referer,
                                           timeout: BookSourceRuntime.shared.catalogTimeout,
                                           context: context)
        return TocFetchedPage(text: response.text,
                              finalURL: response.finalURL,
                              statusCode: response.statusCode,
                              json: Self.jsonValue(from: response.text))
    }

    private func nextTocRequests(rule: String,
                                 document: HTMLDocument,
                                 json: Any?,
                                 context: LegadoRuleContext,
                                 base: URL,
                                 source: BookSource,
                                 limit: Int,
                                 responseText: String? = nil) -> [LegadoRequestSpec] {
        guard limit > 0 else { return [] }
        if rule.hasPrefix("$"), let json {
            var output: [LegadoRequestSpec] = []
            var seen = Set<String>()
            for text in LegadoJSONPath.stringValues(rule, in: json) {
                var spec = LegadoRequestSpec.objectSpec(from: text) ?? LegadoRequestSpec.parse(text)
                if let absolute = URL(string: spec.url, relativeTo: base)?.absoluteString {
                    spec.url = absolute
                }
                guard seen.insert(spec.requestIdentity).inserted else { continue }
                output.append(spec)
                if output.count >= limit { break }
            }
            return output
        }
        return pageRequests(rule: rule, document: document, context: context,
                            base: base, source: source, limit: limit,
                            responseText: responseText)
    }

    // MARK: - 正文

    /// 取一章正文。支持 `ruleContent.nextContentUrl` 的翻页拼接。
    func content(for chapter: RemoteChapter,
                 book: RemoteBook,
                 source: BookSource) async throws -> RemoteChapterContent {
        let started = Date()
        do {
            let result = try await contentWithBookStateRetry(for: chapter, book: book, source: source)
            BookSourceHealthManager.shared.recordSuccess(
                sourceID: source.id,
                feature: .content,
                latencyMs: healthLatency(since: started))
            return result
        } catch {
            BookSourceHealthManager.shared.record(
                error: error,
                sourceID: source.id,
                feature: .content,
                latencyMs: healthLatency(since: started))
            throw error
        }
    }

    /// 目录快照可能来自旧版本，当前书籍的 `@put` 变量（例如接口型书源的书籍 ID）
    /// 还没初始化。正文规则取到空/错误提示时刷新一次详情，让详情规则重新写入
    /// 当前书籍变量后再重试，避免其他书的值串进来后直接判失败。
    private func contentWithBookStateRetry(for chapter: RemoteChapter,
                                           book: RemoteBook,
                                           source: BookSource) async throws -> RemoteChapterContent {
        do {
            return try await performContent(for: chapter, book: book, source: source)
        } catch let error as BookSourceServiceError where Self.shouldRefreshBookState(for: error) {
            _ = try? await loadDetail(for: book, source: source, includeCatalog: false)
            return try await performContent(for: chapter, book: book, source: source)
        }
    }

    private static func shouldRefreshBookState(for error: BookSourceServiceError) -> Bool {
        if case .emptyResult = error { return true }
        return false
    }

    private func performContent(for chapter: RemoteChapter,
                                book: RemoteBook,
                                source: BookSource) async throws -> RemoteChapterContent {
        let taskID = UUID()
        let requestContextKey = "chapter:\(chapter.id)"
        var rule = resolvedRuleConfiguration(
            family: "ruleContent",
            source: source,
            stage: .content,
            taskID: taskID,
            requestURL: chapter.url.isEmpty ? book.bookURL : chapter.url,
            requestContextKey: requestContextKey)
        var contentRule = rule["content"] ?? ""
        guard !contentRule.isEmpty else { throw BookSourceServiceError.noContentRule }

        // `@webjs:` 规则必须先在章节页的网页上下文里跑脚本（取阅读凭证 + 请求正文），
        // 普通 HTTP 请求无法替代：书海阁的 queryReadPage 要求页面上下文里 renew 出的
        // Cookie 与 X-Browser-Token，直连一律 400。
        if let webCode = Self.webJSBody(contentRule) {
            return try await webJSContent(code: webCode,
                                          chapter: chapter,
                                          book: book,
                                          source: source,
                                          rule: rule,
                                          taskID: taskID,
                                          requestContextKey: requestContextKey)
        }

        guard !chapter.url.isEmpty,
              let spec = prepareRequest(chapter.url, source: source, base: chapter.requestSpec) else {
            throw BookSourceServiceError.ruleFailed("章节地址为空")
        }
        rule = resolvedRuleConfiguration(
            family: "ruleContent",
            source: source,
            stage: .content,
            taskID: taskID,
            requestURL: spec.url,
            requestContextKey: requestContextKey)
        contentRule = rule["content"] ?? ""

        let contentContext = LegadoRuleContext(
            source: source,
            baseURL: URL(string: spec.url),
            book: ["name": book.name, "author": book.author,
                   "bookUrl": book.bookURL, "origin": book.bookURL],
            chapter: ["title": chapter.name, "url": chapter.url],
            stage: .content,
            taskID: taskID,
            requestContextKey: requestContextKey
        )
        var response = try await fetchPage(spec: spec,
                                           source: source,
                                           referer: book.bookURL.isEmpty ? source.sourceURL : book.bookURL,
                                           timeout: BookSourceRuntime.shared.contentTimeout,
                                           context: contentContext)
        var document = parseDocument(response.text, source: source,
                                     bookName: book.name, chapterName: chapter.name)
        var context = LegadoRuleContext(source: source, baseURL: response.finalURL,
                                        book: ["name": book.name, "author": book.author,
                                               "bookUrl": book.bookURL, "origin": book.bookURL],
                                        chapter: ["title": chapter.name, "url": chapter.url],
                                        stage: .content,
                                        taskID: taskID,
                                        requestContextKey: requestContextKey)

        // 正文响应也可能是 JSON（松鹤阅读的章节接口），模板 `{{$.data...}}` 需要对象根。
        var contentJSON = Self.jsonValue(from: response.text)
        let extractStarted = Date()
        var text = extractContentText(contentRule, document: document, rawText: response.text,
                                      json: contentJSON, context: context)
        // 声明规则没命中（站点改版 / 容器 ID 拼写变化）时，按页面结构找一次正文容器。
        // 只接受段落充分、链接密度低的容器，绝不把整页导航当正文。
        if Self.isWeakChapterText(text),
           let fallback = LegadoContentFallback.text(in: document) {
            text = fallback
        }
        if (Self.isWeakChapterText(text)
            || Self.isNonChapterBody(text, json: contentJSON)
            || Self.isSerializedResponseText(text)),
           let desktopSpec = desktopHTMLRetrySpec(spec, source: source,
                                                  context: contentContext) {
            if let desktopResponse = try? await fetchPage(
                spec: desktopSpec,
                source: source,
                referer: book.bookURL.isEmpty ? source.sourceURL : book.bookURL,
                timeout: BookSourceRuntime.shared.contentTimeout,
                context: contentContext) {
                let desktopDocument = parseDocument(
                    desktopResponse.text, source: source,
                    bookName: book.name, chapterName: chapter.name)
                let desktopJSON = Self.jsonValue(from: desktopResponse.text)
                let desktopContext = LegadoRuleContext(
                    source: source,
                    baseURL: desktopResponse.finalURL,
                    book: ["name": book.name, "author": book.author,
                           "bookUrl": book.bookURL, "origin": book.bookURL],
                    chapter: ["title": chapter.name, "url": chapter.url],
                    stage: .content,
                    taskID: taskID,
                    requestContextKey: requestContextKey)
                var desktopText = extractContentText(
                    contentRule, document: desktopDocument,
                    rawText: desktopResponse.text, json: desktopJSON,
                    context: desktopContext)
                if Self.isWeakChapterText(desktopText),
                   let fallback = LegadoContentFallback.text(in: desktopDocument) {
                    desktopText = fallback
                }
                if !Self.isWeakChapterText(desktopText),
                   !Self.isNonChapterBody(desktopText, json: desktopJSON),
                   !Self.isSerializedResponseText(desktopText) {
                    response = desktopResponse
                    document = desktopDocument
                    contentJSON = desktopJSON
                    context = desktopContext
                    text = desktopText
                }
            }
        }
        BookSourcePerformanceMonitor.shared.record(
            stage: .contentExtract,
            sourceID: source.id.uuidString,
            bookName: book.name,
            chapterName: chapter.name,
            startedAt: extractStarted,
            inputBytes: response.text.utf8.count,
            outputBytes: text.utf8.count,
            nodeCount: document.root.nodeCount)
        // 有些站点在「限流 / 需登录 / 正在补章」时仍返回 200，并把提示文案塞进正文字段
        //（墨阁阅读的 `$.text` 就是这样）。这类文案不是正文：必须在落缓存前拦掉，
        // 否则用户看到的是「阅读速度过快」而不是小说内容，且会被当成正常正文缓存下来。
        try Self.throwIfNotChapterBody(text, json: contentJSON)
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw BookSourceServiceError.emptyResult
        }

        // 正文分页：nextContentUrl 可能是单页地址、地址数组或对象数组，逐页拼接（最多 8 页）。
        if let nextRule = rule["nextContentUrl"], !nextRule.isEmpty {
            var document = document
            var baseURL = response.finalURL
            var nextRuleContext = context
            nextRuleContext.page = 2
            var queue = pageRequests(rule: nextRule, document: document, context: nextRuleContext,
                                     base: baseURL, source: source, limit: 8)
            recordDynamicPaginationQueue(queue,
                                         source: source,
                                         stage: .content,
                                         taskID: taskID,
                                         requestURL: spec.url,
                                         requestContextKey: requestContextKey)
            var visited = Set([spec.requestIdentity])
            var pages = 0
            while !queue.isEmpty && pages < 8 {
                try Task.checkCancellation()
                let next = queue.removeFirst()
                guard visited.insert(next.requestIdentity).inserted else { continue }
                pages += 1
                let nextContext = LegadoRuleContext(
                    source: source,
                    baseURL: URL(string: next.url),
                    book: ["name": book.name, "author": book.author,
                           "bookUrl": book.bookURL, "origin": book.bookURL],
                    chapter: ["title": chapter.name, "url": chapter.url],
                    page: pages + 1,
                    stage: .content,
                    taskID: taskID,
                    requestContextKey: requestContextKey
                )
                let nextResponse: BookSourceResponse
                do {
                    nextResponse = try await fetchPage(spec: next,
                                                       source: source,
                                                       referer: spec.url,
                                                       timeout: BookSourceRuntime.shared.contentTimeout,
                                                       context: nextContext)
                } catch let error where Self.isCancellationError(error) {
                    throw CancellationError()
                } catch {
                    continue
                }
                let nextDocument = parseDocument(nextResponse.text,
                                                 source: source,
                                                 bookName: book.name,
                                                 chapterName: chapter.name)
                context.baseURL = nextResponse.finalURL
                context.page = pages + 2
                let extraStarted = Date()
                let extra = extractContentText(contentRule, document: nextDocument,
                                               rawText: nextResponse.text,
                                               json: Self.jsonValue(from: nextResponse.text),
                                               context: context)
                if extra.isEmpty { continue }
                BookSourcePerformanceMonitor.shared.record(
                    stage: .contentExtract,
                    sourceID: source.id.uuidString,
                    bookName: book.name,
                    chapterName: chapter.name,
                    startedAt: extraStarted,
                    inputBytes: nextResponse.text.utf8.count,
                    outputBytes: extra.utf8.count,
                    nodeCount: nextDocument.root.nodeCount)
                text += "\n" + extra
                document = nextDocument
                baseURL = nextResponse.finalURL
                queue.append(contentsOf: pageRequests(rule: nextRule,
                                                      document: nextDocument,
                                                      context: context,
                                                      base: baseURL,
                                                      source: source,
                                                      limit: 8 - pages))
                recordDynamicPaginationQueue(queue,
                                             source: source,
                                             stage: .content,
                                             taskID: taskID,
                                             requestURL: baseURL.absoluteString,
                                             requestContextKey: requestContextKey)
            }
        }

        var title = chapter.name
        if let titleRule = rule["title"], !titleRule.isEmpty {
            let value = LegadoRuleEngine.value(titleRule, in: document, context: context)
            if !value.isEmpty { title = value }
        }
        let cleanStarted = Date()
        let cleanInputBytes = text.utf8.count
        text = Self.applyReplaceRegex(text, rule: rule["replaceRegex"], context: context)
        let normalized = normalizeContent(text)
        BookSourcePerformanceMonitor.shared.record(
            stage: .contentClean,
            sourceID: source.id.uuidString,
            bookName: book.name,
            chapterName: title,
            startedAt: cleanStarted,
            inputBytes: cleanInputBytes,
            outputBytes: normalized.utf8.count,
            nodeCount: normalized.split(separator: "\n").count)
        return RemoteChapterContent(title: title, text: normalized)
    }

    // MARK: - 网页上下文正文（@webjs）

    /// 识别 `@webjs:` 规则体。阅读 Max 用 `@webjs:`，部分书源写 `@webJs:`，都按小写匹配。
    ///
    /// 识别逻辑已统一到 `WebContextRule`（小说正文、漫画图片、searchUrl、tocUrl 共用），
    /// 这里保留旧入口只为兼容既有调用点与测试。
    static func webJSBody(_ rule: String) -> String? {
        WebContextRule.parse(rule)?.body
    }

    /// 在章节页的网页上下文里执行规则脚本，把结果转成正文。
    ///
    /// 与普通正文链路的分工：
    /// - 页面加载、Cookie、renew 换证、取正文接口全部由书源脚本自己完成（不改写规则）；
    /// - 这里只负责把脚本结果（HTML / 纯文本 / 付费标记）翻译成 `RemoteChapterContent`；
    /// - 脚本返回空串时按「获取失败」抛出，不落缓存，重进本章可重试。
    private func webJSContent(code: String,
                              chapter: RemoteChapter,
                              book: RemoteBook,
                              source: BookSource,
                              rule: [String: String],
                              taskID: UUID? = nil,
                              requestContextKey: String = "") async throws -> RemoteChapterContent {
        guard !chapter.url.isEmpty else { throw BookSourceServiceError.ruleFailed("章节地址为空") }
        // 章节地址可能是 POST 模板：先按书源规则展开成真实地址（不联网），
        // 再交给统一页面选择：章节页 → 详情页 → 书源首页。
        let chapterURL = prepareRequest(chapter.url, source: source, base: chapter.requestSpec)?.url
            ?? resolve(chapter.url, base: BookSourceNetwork.makeURL(source.sourceURL))
        guard let pageURL = WebContextPage.resolve(chapterURL: chapterURL,
                                                   bookURL: book.bookURL,
                                                   sourceURL: source.sourceURL) else {
            throw BookSourceServiceError.ruleFailed("章节地址无法建立网页上下文")
        }
        let referer = book.bookURL.isEmpty ? source.sourceURL : book.bookURL
        let runContext = WebContextRunContext(
            pageURL: pageURL,
            referer: referer,
            source: source,
            book: ["name": book.name, "author": book.author,
                   "bookUrl": book.bookURL, "origin": book.bookURL],
            chapter: ["title": chapter.name, "url": chapter.url],
            pageTimeout: TimeInterval(BookSourceRuntime.shared.contentTimeout),
            scriptTimeout: TimeInterval(BookSourceRuntime.shared.jsTimeout),
            totalTimeout: TimeInterval(BookSourceRuntime.shared.contentTimeout) + 20,
            stage: .content,
            taskID: taskID,
            requestContextKey: requestContextKey)

        let output: String
        do {
            output = try await WebContextService.shared.execute(code: code, context: runContext).text
        } catch {
            throw BookSourceServiceError.ruleFailed(error.localizedDescription)
        }
        let trimmed = output.trimmingCharacters(in: .whitespacesAndNewlines)
        // 脚本用空串表示「没取到」：按失败处理，交给阅读器提示并允许重试。
        guard !trimmed.isEmpty else { throw BookSourceServiceError.emptyResult }
        // 付费标记：书源脚本会返回一句固定提示文字，不能当成正文展示。
        if Self.isPaidChapterMarker(trimmed) {
            throw BookSourceServiceError.paidChapter
        }

        // 脚本返回的可能是 HTML 片段（contentHtml）或纯文本，按是否含标签分流。
        let text: String
        if trimmed.contains("<") && trimmed.contains(">") {
            text = HTMLDocument.parse(trimmed).root.plainTextValue
        } else {
            text = HTMLEntity.decode(trimmed)
        }
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw BookSourceServiceError.emptyResult
        }

        var title = chapter.name
        // 书源若另配了 title 规则，取章节页 DOM 求值；没配就沿用目录里的标题，
        // 不为一个标题再发一次网络请求。
        if let titleRule = rule["title"], !titleRule.isEmpty,
           let pageDocument = await cachedChapterDocument(pageURL, source: source) {
            let context = LegadoRuleContext(source: source, baseURL: URL(string: pageURL),
                                            book: ["name": book.name, "author": book.author,
                                                   "bookUrl": book.bookURL, "origin": book.bookURL],
                                            chapter: ["title": chapter.name, "url": chapter.url])
            let value = LegadoRuleEngine.value(titleRule, in: pageDocument, context: context)
            if !value.isEmpty { title = value }
        }
        return RemoteChapterContent(title: title, text: normalizeContent(text))
    }

    /// 付费章节提示文字判定（书源脚本返回的固定文案，不是正文）。
    static func isPaidChapterMarker(_ text: String) -> Bool {
        let compact = text.replacingOccurrences(of: " ", with: "")
        guard compact.count <= 80 else { return false }
        let markers = ["付费章节", "本章为付费", "需要购买", "VIP章节", "订阅本章", "无法免费取得"]
        return markers.contains { compact.contains($0) }
    }

    /// 正文接口返回「非正文提示」时抛出对应的语义化错误。
    ///
    /// 部分站点（墨阁阅读等）在限流、未登录、章节待补时依然返回 HTTP 200，
    /// 并把提示文案放进正文同样的字段里。`$.text` 这类规则会「成功」取到这段话，
    /// 于是阅读页显示「阅读速度过快 / 本章暂时锁定」而不是小说。
    /// 这里按**站点自带的语义字段**优先判定，再退回文案特征，避免误伤正常正文：
    /// - JSON 里 `paceLimited` / `transient` + `code` 这类结构化标记；
    /// - 文案仅在「很短 + 命中强特征词」时才认定（正常章节不会这么短）。
    static func throwIfNotChapterBody(_ text: String, json: Any?) throws {
        let compact = text.replacingOccurrences(of: " ", with: "")
            .replacingOccurrences(of: "\n", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        // 长文本一律当正文放过：限流/登录提示都只有一两百字，真实章节远长于此。
        guard compact.count <= 400 else { return }

        // 1) 结构化标记（最可靠）
        if let dict = json as? [String: Any] {
            let code = (dict["code"] as? String) ?? ""
            let paceLimited = (dict["paceLimited"] as? Bool) ?? false
            if paceLimited || code.hasPrefix("pace_") {
                let retry = (dict["retryAfter"] as? NSNumber)?.intValue
                    ?? (dict["retryAfter"] as? Int)
                throw BookSourceServiceError.rateLimited(retryAfter: retry)
            }
            if code == "need_login" || code == "login_required" || code == "needLogin" {
                throw BookSourceServiceError.loginRequired
            }
            if code == "content_unavailable" || code == "chapter_unavailable" {
                // 站点自己说「这一章还在补」：属于临时性失败，按限流同类的可重试错误处理。
                throw BookSourceServiceError.rateLimited(retryAfter: (dict["retryAfter"] as? NSNumber)?.intValue)
            }
        }

        // 2) 文案特征（站点没有结构化字段时的兜底）
        let rateMarkers = ["阅读速度过快", "pace_visitor", "请等待约", "稍后刷新本章", "正在补，还没拿到可读正文"]
        if rateMarkers.contains(where: { compact.contains($0) }) {
            throw BookSourceServiceError.rateLimited(retryAfter: nil)
        }
        let loginMarkers = ["本章暂时锁定", "登录后即可继续读", "需要登录后阅读", "请先登录",
                            "登录后可使用此功能", "立即登录"]
        if loginMarkers.contains(where: { compact.contains($0) }) {
            throw BookSourceServiceError.loginRequired
        }
        // 接口型书源把章节接口错误当普通字符串返回（如七猫的
        // 「七猫服务器未返回本章正文：章节内容获取失败」）。这类短文案不是正文，
        // 不能落缓存，也不能因为 URL 为空/规则命中而误判成正常章节。
        let chapterErrorMarkers = [
            "未返回本章正文", "章节内容获取失败", "正文获取失败",
            "获取章节失败", "章节获取失败", "验签失败"
        ]
        if chapterErrorMarkers.contains(where: { compact.contains($0) })
            || (compact.count <= 40 && compact.contains("参数错误")) {
            throw BookSourceServiceError.emptyResult
        }
    }

    static func isNonChapterBody(_ text: String, json: Any?) -> Bool {
        do {
            try throwIfNotChapterBody(text, json: json)
            return false
        } catch {
            return true
        }
    }

    /// 规则脚本没解开接口响应时，可能把整段 JSON 当字符串返回。
    /// 正常章节正文几乎不会以 JSON 对象开头，这种情况应尝试另一套页面。
    static func isSerializedResponseText(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.hasPrefix(#"{"#) || trimmed.hasPrefix("[{")
    }

    /// 章节页的 DOM（供 @webjs 规则里的 title 等选择器使用）。
    /// 取不到时返回 nil，正文不受影响。
    private func cachedChapterDocument(_ url: String, source: BookSource) async -> HTMLDocument? {
        guard let response = try? await fetchPage(url: url,
                                                  method: "GET",
                                                  body: nil,
                                                  charset: nil,
                                                  extraHeaders: [:],
                                                  source: source,
                                                  referer: nil,
                                                  timeout: 12) else { return nil }
        return HTMLDocument.parse(response.text)
    }

    /// 把分页规则解析成一组请求：
    /// - 普通选择器 / `@js:` 返回单个地址
    /// - JS 返回数组（`["u1","u2"]`）或对象数组（`[{url, method, body}]`）
    /// - 空值表示没有下一页
    /// 生成后续页请求（正文/漫画分页共用）。
    func pageRequests(rule: String,
                              document: HTMLDocument,
                              context: LegadoRuleContext,
                              base: URL,
                              source: BookSource,
                              limit: Int,
                              responseText: String? = nil) -> [LegadoRequestSpec] {
        guard limit > 0 else { return [] }
        var output: [LegadoRequestSpec] = []
        var seen = Set<String>()

        // 整条规则就是地址时直接构造请求：模板展开后不再送进选择器
        //（`/toc/{{page}}.html` 当选择器求值会命中 0 个节点）。
        let expandedRule = LegadoRuleEngine.expandTemplates(rule, item: nil,
                                                            document: document,
                                                            context: context) ?? rule
        // 接口型目录（响应是 JSON）的 `<js>` / `@js:` 分页规则读的是**原始响应**：
        // `result.match(/"totalPage":(\d+)/)` 在 HTML 包装后的文本上匹配不到。
        // 只对 JS 形态传原始文本——选择器规则传了会退化成「把整页当下一页地址」。
        let scriptText = LegadoRuleEngine.jsBody(rule) != nil ? responseText : nil
        let values = LegadoRuleEngine.looksLikeRequestRule(expandedRule)
            ? [expandedRule]
            : LegadoRuleEngine.values(rule, in: document, context: context, text: scriptText)
        for raw in values {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            var candidates: [LegadoRequestSpec] = []
            if trimmed.hasPrefix("[") {
                candidates = LegadoRequestSpec.specs(fromJSONArray: trimmed)
            } else if let spec = LegadoRequestSpec.objectSpec(from: trimmed) {
                candidates = [spec]
            } else {
                // `地址,{method:POST,body:...,headers:{...}}` 这类请求描述必须解析出
                // method / body / 头，不能只留下地址（否则分页请求全变成裸 GET）。
                candidates = [LegadoRequestSpec.parse(trimmed)]
            }
            for spec in candidates {
                // 用 prepareRequest 展开后的完整描述，而不是原始候选：
                // 它会补全 method / body / headers，并把地址补成绝对地址。
                guard let resolved = prepareRequest(spec.url, source: source,
                                                    page: context.page, base: spec,
                                                    baseURL: base),
                      URL(string: resolved.url) != nil else { continue }
                let absolute = resolved.url
                guard seen.insert(resolved.requestIdentity).inserted else { continue }
                var final = resolved
                final.url = absolute
                output.append(final)
                if output.count >= limit { return output }
            }
        }
        return output
    }

    func extractContentText(_ rule: String,
                            document: HTMLDocument,
                            rawText: String,
                            json: Any?,
                            context: LegadoRuleContext) -> String {
        // 正文规则常常命中多个段落（`.content p@html`），阅读 3.0 会把整组结果拼成一段；
        // 只取第一条会让 118 段的章节只剩一句，长度与质量检测都会误判。
        // `$` 开头的正文规则（含 `$..field` 递归下降）直接在响应 JSON 上求值，
        // 简易 token 解析不支持 `..`，必须走完整 JSONPath 实现。
        let trimmedRule = rule.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasRulePipeline = LegadoRuleEngine.splitSourceRule(trimmedRule).count > 1
        let values: [String]
        if trimmedRule.hasPrefix("$"), !hasRulePipeline, let json {
            values = LegadoJSONPath.stringValues(rule, in: json)
        } else {
            let needsRawResponse = LegadoRuleEngine.jsBody(trimmedRule) != nil
                || hasRulePipeline
                || trimmedRule.lowercased().hasPrefix("@json:")
            values = LegadoRuleEngine.values(rule, in: document, context: context,
                                             text: needsRawResponse ? rawText : nil,
                                             item: json)
        }
        guard !values.isEmpty else { return "" }
        let raw = values.joined(separator: "\n")
        // 规则返回 HTML（`@html` / `@all`）时按块级标签转换段落，纯文本直接归一化。
        // HTML 路径的实体由解析器在文本节点上解码；纯文本/JSON 路径没有解析器代劳，
        // 必须在这里解码一次，否则 `&emsp;&emsp;` 会原样直达阅读页与缓存。
        if raw.contains("<") && raw.contains(">") {
            return HTMLDocument.parse(raw).root.plainTextValue
        }
        return HTMLEntity.decode(raw)
    }

    private func normalizeContent(_ text: String) -> String {
        text.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\u{3000}", with: "  ")
            .components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .joined(separator: "\n")
    }

    /// 规则产出的正文是否「弱到需要结构兜底」：空串，或只有一句导航 / 提示。
    ///
    /// 不按书源名、也不按固定字数阈值判断：只要规则结果明显不像一章正文，
    /// 就允许页面结构给出一份更强候选；兜底候选本身还会再做链接密度与段落检查。
    static func isWeakChapterText(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return true }
        let compact = trimmed.filter { !$0.isWhitespace && !$0.isNewline }
        guard compact.count < 80 else { return false }
        let navigation = ["上一章", "下一章", "上一页", "下一页", "目录", "书架",
                          "加入书签", "投推荐票", "返回", "首页", "登录", "注册"]
        return navigation.contains { trimmed.contains($0) }
    }

    /// `ruleContent.replaceRegex` 是阅读 3.0 的正文清洗规则，格式为
    /// `##正则##替换`（也兼容直接写正则、替换为空串）。
    static func applyReplaceRegex(_ text: String,
                                  rule: String?,
                                  context: LegadoRuleContext? = nil) -> String {
        guard let rule = rule?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rule.isEmpty else { return text }
        if let js = LegadoRuleEngine.jsBody(rule), let context {
            return LegadoJavaScriptEngine.shared.evaluateBodyScript(
                js, result: text, context: context) ?? text
        }
        if rule.contains("##") {
            let (_, pattern, replacement) = LegadoRuleEngine.splitRegex(rule)
            guard let pattern, !pattern.isEmpty else { return text }
            return LegadoRuleEngine.applyRegex(text, pattern: pattern,
                                               replacement: replacement)
        }
        return LegadoRuleEngine.applyRegex(text, pattern: rule, replacement: "")
    }

    // MARK: - 通用：列表解析

    /// `result` / `result.xxx`（Legado 的 JSON 对象属性链写法，追光阅读等书源使用）
    /// 归一化为标准 JSONPath：`result` → `$.result`、`result.a.b` → `$.result.a.b`；
    /// 其余规则原样返回。
    static func normalizedJSONPath(_ rule: String) -> String {
        var trimmed = rule.trimmingCharacters(in: .whitespacesAndNewlines)
        // `@json:` 前缀就是「按 JSONPath 取值」，列表 / 目录 / 字段规则里都有这种写法。
        // 不剥离的话整串会被当成 HTML 选择器，命中 0 个节点，表现为「没有获取到内容」。
        if trimmed.lowercased().hasPrefix("@json:") {
            trimmed = String(trimmed.dropFirst("@json:".count))
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if trimmed == "result" { return "$.result" }
        if trimmed.hasPrefix("result.") { return "$." + trimmed }
        return trimmed
    }

    /// 从 JSON 响应里解析列表规则。
    ///
    /// 列表规则也遵循 Legado 的多规则语义：`||` 依次兜底，`&&` 合并多个列表；
    /// `.*` / `[*]` 都会展开成逐项对象。
    private static func jsonListItems(rule: String, in json: Any) -> [Any] {
        for alternative in rule.components(separatedBy: "||") {
            var merged: [Any] = []
            for part in alternative.components(separatedBy: "&&") {
                let normalized = normalizedJSONPath(part)
                guard normalized.hasPrefix("$") || looksJSONPath(normalized) else { continue }
                let path = normalized.hasPrefix("$") ? normalized : "$." + normalized
                for value in LegadoJSONPath.values(path, in: json) {
                    if let array = value as? [Any] {
                        merged.append(contentsOf: array)
                    } else {
                        merged.append(value)
                    }
                }
            }
            if !merged.isEmpty { return merged }
        }
        return []
    }

    private static func isJSONListRule(_ rule: String) -> Bool {
        let lower = rule.lowercased()
        guard !lower.contains("@js:"), !lower.contains("<js>") else { return false }
        for alternative in rule.components(separatedBy: "||") {
            let first = alternative.components(separatedBy: "&&").first ?? alternative
            let normalized = normalizedJSONPath(first)
            if normalized.hasPrefix("$") || looksJSONPath(normalized) { return true }
        }
        return false
    }

    /// 响应为 JSON 时，`data.books`、`rows`、`list[0].items` 这类不带 `$` 的
    /// 相对路径按 JSONPath 处理；含 CSS/XPath/JS 特征的规则不算。
    static func looksJSONPath(_ rule: String) -> Bool {
        let trimmed = rule.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.hasPrefix("$") else { return false }
        if trimmed.contains("@") || trimmed.contains(":") || trimmed.contains(" ")
            || trimmed.contains(">") || trimmed.contains("##") {
            return false
        }
        let cssPrefixes = ["class.", "tag.", "id.", "text.", "children.", "textNodes", "#", "."]
        if cssPrefixes.contains(where: { trimmed.hasPrefix($0) }) { return false }
        return trimmed.contains(".") || trimmed.contains("[")
    }

    /// 列表解析主流程：一次处理 HTML 选择器 / JSONPath / JS 三类 `bookList`。
    private func parseBooks(response: BookSourceResponse,
                            rule: [String: String],
                            source: BookSource) throws -> [RemoteBook] {
        let bookListRule = (rule["bookList"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !bookListRule.isEmpty else { throw BookSourceServiceError.noExploreRule }

        let base = resolutionBase(for: response, source: source)
        let context = LegadoRuleContext(source: source, baseURL: base)
        let trimmedText = response.text.trimmingCharacters(in: .whitespacesAndNewlines)

        // 0) `<js>...</js>` 后接 JSONPath（拷贝漫画等 APP 接口书源）：
        //    先执行 JS（如繁简转换），再把剩余路径作用于 JS 返回的 JSON 文本。
        var effectiveListRule = bookListRule
        var effectiveJSON: Any?
        if let jsRange = bookListRule.range(of: "</js>", options: .caseInsensitive) {
            let jsPart = String(bookListRule[..<jsRange.upperBound])
            let remainder = String(bookListRule[jsRange.upperBound...])
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if let js = LegadoRuleEngine.jsBody(jsPart), !remainder.isEmpty,
               Self.normalizedJSONPath(remainder).hasPrefix("$") || Self.looksJSONPath(remainder) {
                let output = LegadoJavaScriptEngine.shared
                    .evaluate(js, result: response.text, context: context).first ?? ""
                if let parsed = Self.jsonValue(from: output) {
                    effectiveJSON = parsed
                    effectiveListRule = remainder
                }
            }
        }

        // 1) JSON 列表：`$.data.list[*]`；响应为 JSON 时 `data.books` 这类
        //    不带 `$` 的相对路径也走 JSON 分支（七猫等 APP 接口书源的写法）。
        let rawJSON = effectiveJSON ?? trimmedText.data(using: .utf8).flatMap {
            try? JSONSerialization.jsonObject(with: $0, options: [.fragmentsAllowed])
        }
        if let json = rawJSON, Self.isJSONListRule(effectiveListRule) {
            // `$.data.books` 命中的是整个数组：展开成逐项对象再建书（与目录解析一致）。
            let items = Self.jsonListItems(rule: effectiveListRule, in: json)
            let batchedKeys = ["name", "author", "kind", "intro", "coverUrl", "bookUrl", "lastChapter"]
            var batched: [String: [String]] = [:]
            for key in batchedKeys {
                guard let fieldRule = rule[key], !fieldRule.isEmpty,
                      let values = batchedJSONFieldValues(fieldRule, items: items, context: context) else {
                    continue
                }
                batched[key] = values
            }
            let books = items.enumerated().compactMap { index, item -> RemoteBook? in
                var precomputed: [String: String] = [:]
                for key in batchedKeys {
                    if let value = batched[key]?[index] { precomputed[key] = value }
                }
                return makeBook(fromJSON: item, rule: rule, context: context, source: source,
                                base: base, precomputed: precomputed)
            }
            if !books.isEmpty { return books }
        }

        // 2) JS 列表流水线：`选择器\n<js>...</js>` / `<js>...</js>选择器` / `@js:`。
        //    先按分段执行，再把脚本产出的 HTML / JSON 片段交给统一建书流程。
        let document = parseDocument(response.text, source: source)
        if let pipeline = evaluateListRulePipeline(bookListRule,
                                                   document: document,
                                                   context: context,
                                                   responseText: response.text) {
            var books: [RemoteBook] = []
            if !pipeline.nodes.isEmpty {
                books = pipeline.nodes.compactMap { node in
                    makeBook(fromNode: node, rule: rule, context: context,
                             source: source, base: base)
                }
            }
            for fragment in pipeline.fragments
                where !fragment.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                guard let data = fragment.data(using: .utf8),
                      let object = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) else {
                    let parsed = HTMLDocument.parse(fragment)
                    for node in parsed.topLevelElements {
                        if let book = makeBook(fromNode: node, rule: rule, context: context,
                                               source: source, base: base) {
                            books.append(book)
                        }
                    }
                    continue
                }
                if let dict = object as? [String: Any] {
                    if let book = makeBook(fromJSON: dict, rule: rule, context: context,
                                           source: source, base: base) {
                        books.append(book)
                    }
                } else if let array = object as? [Any] {
                    for element in array {
                        if let dict = element as? [String: Any],
                           let book = makeBook(fromJSON: dict, rule: rule, context: context,
                                               source: source, base: base) {
                            books.append(book)
                        }
                    }
                }
            }
            if !books.isEmpty { return books }
            // 旧 XPath 未命中时，再识别页面里的语义化书籍卡片（article / book-item 等）。
            // 只在规则产出为空时启用，不会改变已经正常解析的书源。
            return LegadoSemanticFallback.books(in: document, base: base, source: source)
        }

        // 3) HTML 选择器
        let nodes = document.selectMerged(bookListRule)
        let configured = nodes.compactMap { node in
            makeBook(fromNode: node, rule: rule, context: context,
                     source: source, base: base)
        }
        let semantic = LegadoSemanticFallback.books(in: document, base: base, source: source)
        if !configured.isEmpty {
            if shouldPreferSemanticBooks(configured: configured, semantic: semantic) {
                return semantic
            }
            return configured
        }
        guard !semantic.isEmpty else { throw BookSourceServiceError.emptyResult }
        return semantic
    }

    /// 列表规则命中筛选表格、章节链接等非书籍行时，结果仍可能非空但完全不可用。
    /// 若其中过半名称已经明显是章节标题/导航项，而页面存在同等规模的语义化书籍列表，
    /// 则采用结构兜底，避免把“最新章节”或筛选按钮当成书名。
    private func shouldPreferSemanticBooks(configured: [RemoteBook],
                                           semantic: [RemoteBook]) -> Bool {
        guard !configured.isEmpty, !semantic.isEmpty else { return false }
        let suspicious = configured.filter { book in
            LegadoTextNormalizer.isNavigationLabel(book.name)
                || looksLikeChapterTitle(book.name)
        }.count
        let suspiciousRatio = Double(suspicious) / Double(configured.count)
        let semanticEnough = semantic.count >= max(1, configured.count / 2)
        return suspiciousRatio >= 0.5 && semanticEnough
    }

    private func looksLikeChapterTitle(_ title: String) -> Bool {
        let text = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text.count <= 120 else { return false }
        return text.range(
            of: #"第\s*[0-9零一二两三四五六七八九十百千万]+\s*[章节回集话]"#,
            options: .regularExpression) != nil
    }

    private func makeBook(fromNode node: HTMLNode,
                          rule: [String: String],
                          context: LegadoRuleContext,
                          source: BookSource,
                          base: URL) -> RemoteBook? {
        func value(_ key: String) -> String {
            guard let ruleText = rule[key], !ruleText.isEmpty else { return "" }
            return LegadoRuleEngine.value(ruleText, in: [node], context: context)
        }
        let name = value("name").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return nil }
        let coverRaw = value("coverUrl")
        // Legado 搜索结果的 bookUrl 走 `getString(..., isUrl = true)`：
        // 容器里有多个 `<a>`（封面、书名、最新章节）时取第一个链接。
        let bookRaw = LegadoRuleEngine.firstValue(rule["bookUrl"] ?? "", in: [node],
                                                  context: context)
        let target = resolvedBookTarget(bookRaw, base: base)
        return RemoteBook(sourceID: source.id,
                          name: name,
                          author: value("author"),
                          kind: value("kind"),
                          intro: LegadoTextNormalizer.normalizeIntro(value("intro")),
                          coverURL: resolve(coverRaw, base: base),
                          bookURL: target.url,
                          lastChapter: value("lastChapter"),
                          requestSpec: target.requestSpec)
    }

    private func makeBook(fromJSON item: Any,
                          rule: [String: String],
                          context: LegadoRuleContext,
                          source: BookSource,
                          base: URL,
                          precomputed: [String: String]? = nil) -> RemoteBook? {
        // 列表项的 @put 必须落到当前书籍作用域：搜索分页会继续写同一书源变量，
        // 若全写在书源级，后搜索的另一本书会覆盖当前书的 comic_id / token。
        let preliminaryRaw = precomputed?["bookUrl"]
            ?? (rule["bookUrl"].map { jsonFieldValue($0, item: item, context: context) } ?? "")
        let preliminaryTarget: (url: String, requestSpec: LegadoRequestSpec?) = preliminaryRaw.isEmpty
            ? ("", nil)
            : resolvedBookTarget(preliminaryRaw, base: base)
        var itemContext = context
        if !preliminaryTarget.url.isEmpty {
            itemContext.book["bookUrl"] = preliminaryTarget.url
            itemContext.book["origin"] = preliminaryTarget.url
        }
        func value(_ key: String) -> String {
            if let precomputed, let value = precomputed[key] { return value }
            guard let ruleText = rule[key], !ruleText.isEmpty else { return "" }
            return jsonFieldValue(ruleText, item: item, context: itemContext)
        }
        let name = value("name").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return nil }
        let target = preliminaryTarget.url.isEmpty
            ? resolvedBookTarget(value("bookUrl"), base: base)
            : preliminaryTarget
        return RemoteBook(sourceID: source.id,
                          name: name,
                          author: value("author"),
                          kind: value("kind"),
                          intro: LegadoTextNormalizer.normalizeIntro(value("intro")),
                          coverURL: resolve(value("coverUrl"), base: base),
                          bookURL: target.url,
                          lastChapter: value("lastChapter"),
                          requestSpec: target.requestSpec)
    }

    /// 列表里的 `bookUrl` 既可能是普通地址，也可能以 `,{method,body,headers}`
    /// 或对象形式携带整份请求规格。先拆规格再解析地址，避免把 JSON 拼进 URL。
    func resolvedBookTarget(_ raw: String,
                            base: URL?) -> (url: String, requestSpec: LegadoRequestSpec?) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return ("", nil) }
        let objectSpec = LegadoRequestSpec.objectSpec(from: trimmed)
        var spec = objectSpec ?? LegadoRequestSpec.parse(trimmed)
        let hasSpec = objectSpec != nil || spec.hasRequestOptions
        let url = resolve(spec.url, base: base)
        guard hasSpec else { return (url, nil) }
        spec.url = url
        return (url, spec)
    }

    /// JSON 书籍对象上的字段求值：兼容 `$.name`、`name` 与 `@js:` 三种写法。
    ///
    /// 批量入口只接管可由同一段 JS 逐项求值的简单规则；模板、变量读写、正则后缀
    /// 仍走原来的单项链路，避免改变规则语义。
    private func batchedJSONFieldValues(_ rule: String,
                                        items: [Any],
                                        context: LegadoRuleContext) -> [String]? {
        let trimmed = rule.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = trimmed.lowercased()
        guard !trimmed.isEmpty, !items.isEmpty,
              !trimmed.contains("{{"), !trimmed.contains("@put:"), !trimmed.contains("@get:"),
              !trimmed.contains("##"),
              // 批量 JS 共用一个上下文，无法按列表项隔离书籍变量；带副作用的脚本
              // 必须退回逐项求值（漫客栈的 name 规则会写 comic_id）。
              !lower.contains(".put("), !lower.contains(".get(") else {
            return nil
        }
        let segments = LegadoRuleEngine.splitSourceRule(trimmed)
        let inputs: [(result: String, object: Any?)]
        let code: String
        switch segments.count {
        case 1:
            guard case .js(let js) = segments[0] else { return nil }
            code = js
            inputs = items.map { item in
                (LegadoJSONPath.stringify(item) ?? "", item)
            }
        case 2:
            guard case .rule(let selector) = segments[0],
                  case .js(let js) = segments[1] else {
                return nil
            }
            code = js
            inputs = items.map { item in
                let value = evaluateJSONFieldRule(selector, item: item, context: context)
                return (value, nil)
            }
        default:
            return nil
        }

        let outputs = LegadoJavaScriptEngine.shared.evaluateBatch(code,
                                                                  inputs: inputs,
                                                                  context: context)
        guard outputs.contains(where: { !$0.isEmpty }) else { return nil }
        return outputs.map { ($0.first ?? "").trimmingCharacters(in: .whitespacesAndNewlines) }
    }

    private func jsonFieldValue(_ rule: String, item: Any, context: LegadoRuleContext) -> String {
        var trimmed = rule.trimmingCharacters(in: .whitespacesAndNewlines)
        func resolved(_ value: String) -> String {
            Self.expandGetVariables(
                value.trimmingCharacters(in: .whitespacesAndNewlines),
                source: context.source,
                bookKey: context.bookScopeKey)
        }
        // JSON 字段同样支持 `@put:{key:rule}` 副作用；主规则为空时只写变量，
        // 不能把整个响应对象当作字段值返回（武芊漫画的 comic_id 就是这种写法）。
        if let parsed = Self.splitPutRules(trimmed) {
            for put in parsed.puts {
                let value: String
                if let putRule = put.rule {
                    value = jsonFieldValue(putRule, item: item, context: context)
                } else {
                    value = put.literal ?? ""
                }
                BookSourceVariableStore.shared.setScopedVariable(
                    value, key: put.key, for: context.source.sourceURL,
                    bookKey: context.bookScopeKey)
            }
            trimmed = parsed.main.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { return "" }
        }
        // `@get:{key}`：整规则为变量取值（优质粉鲍等短剧集书源的章节名写法）。
        // 列表逐项求值会互相覆盖变量；取不到时回退当前书名（短剧集的 t 即书名）。
        if let getKey = Self.getRuleKey(trimmed) {
            let scope = context.source.sourceURL
            let stored = BookSourceVariableStore.shared.scopedVariable(
                getKey, for: scope, bookKey: context.bookScopeKey) ?? ""
            if !stored.isEmpty { return stored }
            return context.book["name"] ?? ""
        }
        if let expanded = LegadoRuleEngine.expandTemplates(trimmed, item: item, document: nil, context: context) {
            // 模板展开后已经是具体地址（bookUrl 常见写法）就直接返回，
            // 不能再当成 JSONPath 重新求值一次，否则会得到空串。
            let concrete = expanded.trimmingCharacters(in: .whitespacesAndNewlines)
            if concrete.contains("://") || concrete.hasPrefix("/") {
                return resolved(concrete)
            }
            trimmed = expanded
        }
        // Legado 单花括号模板：`{$.bookId}` → item 上的 JSONPath 取值
        // （追光阅读等 APP 接口书源的 bookUrl 写法；`{{...}}` 已由上面处理）。
        if trimmed.contains("{"), !trimmed.contains("{{"),
           let expanded = Self.expandSingleBrace(trimmed, item: item) {
            let concrete = expanded.trimmingCharacters(in: .whitespacesAndNewlines)
            if concrete.contains("://") || concrete.hasPrefix("/") {
                return resolved(concrete)
            }
            trimmed = concrete
        }
        // 地址字段可能只含内联 `@get:{key}`（没有 `{{...}}` 模板）；它必须原样
        // 进入请求层，不能继续按 JSONPath / 选择器求值。
        let lower = trimmed.lowercased()
        let startsWithAddress = lower.hasPrefix("http://")
            || lower.hasPrefix("https://")
            || (trimmed.hasPrefix("/") && !trimmed.hasPrefix("//"))
            || trimmed.contains(",{")
        if !trimmed.contains("{{"), !lower.contains("@js:"), !lower.contains("<js>"),
           startsWithAddress {
            return resolved(trimmed)
        }
        let segments = LegadoRuleEngine.splitSourceRule(trimmed)
        if segments.count > 1,
           segments.contains(where: { if case .js = $0 { return true }; return false }) {
            var current = LegadoJSONPath.stringify(item) ?? ""
            var resultIsText = false
            for segment in segments {
                switch segment {
                case .rule(let selector):
                    current = evaluateJSONFieldRule(selector, item: item, context: context)
                    resultIsText = true
                case .js(let code):
                    current = LegadoJavaScriptEngine.shared
                        .evaluate(code,
                                  result: current,
                                  resultObject: resultIsText ? nil : item,
                                  context: context)
                        .first ?? ""
                    resultIsText = true
                }
            }
            return resolved(current)
        }
        return resolved(evaluateJSONFieldRule(trimmed, item: item, context: context))
    }

    private func evaluateJSONFieldRule(_ rule: String,
                                       item: Any,
                                       context: LegadoRuleContext) -> String {
        let trimmed = rule.trimmingCharacters(in: .whitespacesAndNewlines)
        let (body, regex, replacement) = LegadoRuleEngine.splitRegex(trimmed)
        var result = ""

        if let js = LegadoRuleEngine.jsBody(body) {
            let input = LegadoJSONPath.stringify(item) ?? ""
            result = LegadoJavaScriptEngine.shared
                .evaluate(js, result: input, resultObject: item, context: context).first ?? ""
        } else if body.contains("||") {
            for part in body.components(separatedBy: "||") {
                let value = evaluateJSONFieldRule(part, item: item, context: context)
                if !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    result = value
                    break
                }
            }
        } else if body.contains("&&") {
            result = body.components(separatedBy: "&&")
                .map { evaluateJSONFieldRule($0, item: item, context: context) }
                .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
                .joined(separator: "\n")
        } else if let path = LegadoRuleEngine.jsonRulePath(body) {
            result = LegadoJSONPath.stringValues(path, in: item).first ?? ""
        } else if body.hasPrefix("$") {
            result = LegadoJSONPath.stringValues(body, in: item).first ?? ""
        } else if let dict = item as? [String: Any], let raw = dict[body] {
            result = LegadoJSONPath.stringify(raw) ?? ""
        } else if let dict = item as? [String: Any], let raw = dict[body.components(separatedBy: ".").first ?? body] {
            result = LegadoJSONPath.stringify(raw) ?? ""
        } else {
            result = LegadoJSONPath.stringValues("$." + body, in: item).first ?? ""
        }

        if let regex, !regex.isEmpty {
            result = LegadoRuleEngine.applyRegex(result, pattern: regex, replacement: replacement)
        }
        return result.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - 通用：网络

    private func parseDocument(_ text: String,
                               source: BookSource,
                               bookName: String = "",
                               chapterName: String = "") -> HTMLDocument {
        let started = Date()
        let document = HTMLDocument.parse(text)
        BookSourcePerformanceMonitor.shared.record(
            stage: .domBuild,
            sourceID: source.id.uuidString,
            bookName: bookName,
            chapterName: chapterName,
            startedAt: started,
            inputBytes: text.utf8.count,
            outputBytes: text.utf8.count,
            nodeCount: document.root.nodeCount)
        return document
    }

    func resolvedRuleConfiguration(family: String,
                                   source: BookSource,
                                   stage: BookSourceBusinessStage,
                                   taskID: UUID?,
                                   requestURL: String,
                                   requestContextKey: String) -> [String: String] {
        let request = ExecutionContextResolver.makeRequest(
            url: requestURL,
            contextKey: requestContextKey,
            taskID: taskID)
        let context = ExecutionContextResolver.resolve(source: source,
                                                       stage: stage,
                                                       request: request)
        return RuleConfigurationResolver.resolve(family: family, in: context).resolved
    }

    private func makeExecutionContext(for spec: LegadoRequestSpec,
                                      source: BookSource,
                                      referer: String?,
                                      ruleContext: LegadoRuleContext?,
                                      headers: [String: String],
                                      webContextSessionKey: String? = nil) -> BookSourceExecutionContext {
        let taskID = ruleContext?.taskID ?? UUID()
        let contextKey: String
        if let supplied = ruleContext?.requestContextKey, !supplied.isEmpty {
            contextKey = supplied
        } else if let chapterURL = ruleContext?.chapter["url"], !chapterURL.isEmpty {
            contextKey = "chapter:\(chapterURL)"
        } else if let bookURL = ruleContext?.book["bookUrl"], !bookURL.isEmpty {
            contextKey = "book:\(bookURL)"
        } else {
            contextKey = "request"
        }
        let request = ExecutionContextResolver.makeRequest(
            url: spec.url,
            method: spec.method,
            body: spec.body ?? "",
            headers: headers,
            charset: spec.charset ?? source.string("charset"),
            responseType: spec.type,
            contextKey: contextKey,
            taskID: taskID)
        var parameters = ruleContext?.variables ?? [:]
        parameters["page"] = "\(ruleContext?.page ?? 1)"
        if let bookURL = ruleContext?.book["bookUrl"], !bookURL.isEmpty {
            parameters["bookUrl"] = bookURL
        }
        if let chapterURL = ruleContext?.chapter["url"], !chapterURL.isEmpty {
            parameters["chapterUrl"] = chapterURL
        }
        let pageContext = BookSourcePageContextSnapshot(
            pageURL: spec.url,
            referer: referer,
            finalURL: nil,
            sourceScope: source.cookieScope,
            webContextSessionKey: webContextSessionKey)
        return ExecutionContextResolver.resolve(
            source: source,
            stage: ruleContext?.stage ?? .other,
            request: request,
            pageContext: pageContext,
            parameters: parameters)
    }

    @discardableResult
    private func recordResponseInference(_ response: BookSourceResponse,
                                         spec: LegadoRequestSpec,
                                         source: BookSource,
                                         executionContext: BookSourceExecutionContext)
    -> BookSourceResponse {
        let input = BookSourceResponseInferenceInput(
            data: response.data,
            text: response.text,
            headers: response.headers,
            finalURL: response.finalURL.absoluteString,
            requestMethod: spec.method,
            requestedCharset: spec.charset ?? source.string("charset"),
            cookieScope: source.cookieScope)
        let records = BookSourceResponseInferenceAnalyzer.inspect(
            scope: executionContext.inferenceScope,
            input: input,
            producedAt: Date(),
            lifetime: InferenceStore.shared.defaultLifetime)
        InferenceStore.shared.record(records)
        return response
    }

    func recordDynamicPaginationQueue(_ queue: [LegadoRequestSpec],
                                      source: BookSource,
                                      stage: BookSourceBusinessStage,
                                      taskID: UUID?,
                                      requestURL: String,
                                      requestContextKey: String) {
        guard !queue.isEmpty else { return }
        let declaration = BookSourceDeclaration(source)
        let scope = RuntimeInferenceScope(
            sourceID: declaration.sourceID,
            declarationRevision: declaration.revision.value,
            stage: stage,
            requestURL: requestURL,
            requestContextKey: requestContextKey,
            taskID: taskID)
        let record = BookSourceResponseInferenceAnalyzer.dynamicPaginationRecord(
            scope: scope,
            urls: queue.map(\.url),
            lifetime: InferenceStore.shared.defaultLifetime)
        InferenceStore.shared.record(record)
    }

    /// 统一执行一份完整请求描述：动态 header + 规则 header 合并、编码、重试、bodyJs。
    private func fetchPage(spec: LegadoRequestSpec,
                           source: BookSource,
                           referer: String?,
                           timeout: Int? = nil,
                           context: LegadoRuleContext? = nil) async throws -> BookSourceResponse {
        let headerContext = context ?? LegadoRuleContext(
            source: source,
            baseURL: URL(string: spec.url) ?? BookSourceNetwork.makeURL(source.sourceURL))
        let baseHeaders = resolvedHeadersCached(for: source, context: headerContext)
        let headers = BookSourceNetwork.mergeHeaders(base: baseHeaders,
                                                     override: spec.headers)
        let executionContext = makeExecutionContext(for: spec,
                                                    source: source,
                                                    referer: referer,
                                                    ruleContext: headerContext,
                                                    headers: headers)
        let canRender = spec.method.uppercased() == "GET"
            && spec.body == nil
            && (spec.type?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        let fetchStarted = Date()
        let inputBytes = spec.body?.utf8.count ?? 0
        let sourceID = source.id.uuidString
        let bookName = headerContext.book["name"] ?? ""
        let chapterName = headerContext.chapter["title"] ?? ""
        func recordFetch(_ response: BookSourceResponse) {
            BookSourcePerformanceMonitor.shared.record(
                stage: .sourceRequest, sourceID: sourceID, bookName: bookName,
                chapterName: chapterName, startedAt: fetchStarted,
                inputBytes: inputBytes, outputBytes: response.data.count)
            BookSourcePerformanceMonitor.shared.record(
                stage: .htmlFetch, sourceID: sourceID, bookName: bookName,
                chapterName: chapterName, startedAt: fetchStarted,
                inputBytes: inputBytes, outputBytes: response.text.utf8.count)
        }

        if spec.webView == true, canRender {
            do {
                let rendered = try await fetchRenderedPage(spec: spec,
                                                           source: source,
                                                           referer: referer,
                                                           headers: headers,
                                                           timeout: timeout)
                let response = applyBodyJs(spec.bodyJs, to: rendered,
                                           source: source, context: context)
                recordFetch(response)
                return recordResponseInference(response,
                                               spec: spec,
                                               source: source,
                                               executionContext: executionContext.binding(
                                                   webContextSessionKey: source.cookieScope))
            } catch where Task.isCancelled || Self.isCancellationError(error) {
                throw CancellationError()
            } catch {
                if let webError = error as? WebContextError,
                   case .verificationRequired = webError {
                    throw challengeFailure(spec: spec,
                                           source: source,
                                           response: nil,
                                           headers: headers)
                }
                throw error
            }
        }

        do {
            let response = try await BookSourceNetwork.shared.fetch(
                urlString: spec.url,
                method: spec.method,
                body: spec.body,
                headers: headers,
                charset: spec.charset ?? source.string("charset"),
                referer: referer,
                timeout: timeout,
                retry: spec.retry,
                cookieScope: source.cookieScope,
                sourceName: source.name,
                // 搜索、详情、目录、正文都属于只读书源请求，允许网络层按有限策略重试 POST。
                allowUnsafeMethodRetry: true,
                responseType: spec.type
            )

            if canRender,
               BookSourceChallengeDetector.browserLoadRequirement(
                    statusCode: response.statusCode,
                    headers: response.headers,
                    body: response.text).needsBrowser {
                do {
                    let rendered = try await fetchRenderedPage(spec: spec,
                                                               source: source,
                                                               referer: referer,
                                                               headers: headers,
                                                               timeout: timeout)
                    let renderedResponse = applyBodyJs(spec.bodyJs, to: rendered,
                                                       source: source, context: context)
                    recordFetch(renderedResponse)
                    return recordResponseInference(renderedResponse,
                                                   spec: spec,
                                                   source: source,
                                                   executionContext: executionContext.binding(
                                                       webContextSessionKey: source.cookieScope))
                } catch where Task.isCancelled || Self.isCancellationError(error) {
                    throw CancellationError()
                } catch {
                    throw challengeFailure(spec: spec,
                                           source: source,
                                           response: response,
                                           headers: headers)
                }
            }
            let processed = applyBodyJs(spec.bodyJs, to: response,
                                        source: source, context: context)
            recordFetch(processed)
            return recordResponseInference(processed,
                                           spec: spec,
                                           source: source,
                                           executionContext: executionContext)
        } catch let error as BookSourceNetworkError {
            if canRender, error.httpFailure?.category == .challenge {
                do {
                    let rendered = try await fetchRenderedPage(spec: spec,
                                                               source: source,
                                                               referer: referer,
                                                               headers: headers,
                                                               timeout: timeout)
                    let renderedResponse = applyBodyJs(spec.bodyJs, to: rendered,
                                                       source: source, context: context)
                    recordFetch(renderedResponse)
                    return recordResponseInference(renderedResponse,
                                                   spec: spec,
                                                   source: source,
                                                   executionContext: executionContext.binding(
                                                       webContextSessionKey: source.cookieScope))
                } catch where Task.isCancelled || Self.isCancellationError(error) {
                    throw CancellationError()
                } catch {
                    throw error
                }
            }
            BookSourcePerformanceMonitor.shared.record(
                stage: .sourceRequest, sourceID: sourceID, bookName: bookName,
                chapterName: chapterName, startedAt: fetchStarted,
                inputBytes: inputBytes, error: error)
            throw error
        }
    }

    /// 通过页面自身 JavaScript 完成挑战 / 探测脚本后再取 DOM。
    private func fetchRenderedPage(spec: LegadoRequestSpec,
                                   source: BookSource,
                                   referer: String?,
                                   headers: [String: String],
                                   timeout: Int?) async throws -> BookSourceResponse {
        // 调用方已经按当前执行上下文解析并合并过请求头。清空副本中的 header 规则，
        // 防止 WebContextService 再取一份其他页面的缓存头，把动态键残留到本次页面。
        var renderSource = source
        renderSource.header = ""
        let page = try await WebContextService.shared.renderPage(
            urlString: spec.url,
            source: renderSource,
            referer: referer,
            headers: headers,
            timeout: TimeInterval(timeout ?? BookSourceRuntime.shared.contentTimeout))
        let html = page.html.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !html.isEmpty else { throw WebContextError.emptyResult }
        return BookSourceResponse(data: Data(html.utf8),
                                  text: html,
                                  finalURL: page.finalURL,
                                  statusCode: page.statusCode ?? 200)
    }

    private func challengeFailure(spec: LegadoRequestSpec,
                                  source: BookSource,
                                  response: BookSourceResponse?,
                                  headers: [String: String]) -> BookSourceNetworkError {
        let text = response?.text ?? ""
        let statusCode = response?.statusCode ?? 403
        let responseHeaders = response?.headers ?? [:]
        let failure = BookSourceHTTPFailure(
            statusCode: statusCode,
            method: spec.method,
            url: spec.url,
            finalURL: response?.finalURL.absoluteString ?? spec.url,
            contentType: BookSourceHTTPHeaderPolicy.value(named: "Content-Type",
                                                          in: responseHeaders),
            category: .challenge,
            retryAfterSeconds: nil,
            redirectChain: response?.redirectChain ?? [],
            requestHeaders: BookSourceHTTPHeaderPolicy.redacted(headers),
            responseHeaders: BookSourceHTTPHeaderPolicy.redacted(responseHeaders),
            bodyExcerpt: BookSourceNetworkErrorMapper.bodyExcerpt(text),
            responseBody: text)
        return .httpResponse(failure)
    }

    private func applyBodyJs(_ code: String?,
                             to response: BookSourceResponse,
                             source: BookSource,
                             context: LegadoRuleContext?) -> BookSourceResponse {
        guard let code = code?.trimmingCharacters(in: .whitespacesAndNewlines),
              !code.isEmpty else {
            return response
        }
        var bodyContext = context ?? LegadoRuleContext(source: source,
                                                       baseURL: response.finalURL)
        bodyContext.baseURL = response.finalURL
        guard let output = LegadoJavaScriptEngine.shared.evaluateBodyScript(
            code, result: response.text, context: bodyContext) else {
            return response
        }
        return BookSourceResponse(data: Data(output.utf8),
                                  text: output,
                                  finalURL: response.finalURL,
                                  statusCode: response.statusCode,
                                  headers: response.headers,
                                  redirectChain: response.redirectChain)
    }

    private func fetchPage(url: String,
                           method: String = "GET",
                           body: String? = nil,
                           charset: String? = nil,
                           extraHeaders: [String: String] = [:],
                           source: BookSource,
                           referer: String?,
                           timeout: Int? = nil) async throws -> BookSourceResponse {
        let spec = LegadoRequestSpec(url: url,
                                     method: method,
                                     body: body,
                                     charset: charset,
                                     headers: extraHeaders)
        return try await fetchPage(spec: spec, source: source, referer: referer,
                                   timeout: timeout)
    }

    /// 取一次原始页面（漫画正文等外部链路复用）。
    ///
    /// 与内部 `fetchPage` 同源同语义：请求头走 `header` 规则求值结果，
    /// 保证动态 header 书源不会因为调用方不同而丢失请求头。
    func fetchRawPage(spec: LegadoRequestSpec,
                      source: BookSource,
                      referer: String?,
                      timeout: Int? = nil,
                      context: LegadoRuleContext? = nil) async throws -> BookSourceResponse {
        try await fetchPage(spec: spec, source: source, referer: referer,
                            timeout: timeout, context: context)
    }

    func fetchRawPage(url: String,
                      method: String = "GET",
                      body: String? = nil,
                      charset: String? = nil,
                      extraHeaders: [String: String] = [:],
                      source: BookSource,
                      referer: String?,
                      timeout: Int? = nil) async throws -> BookSourceResponse {
        let spec = LegadoRequestSpec(url: url,
                                     method: method,
                                     body: body,
                                     charset: charset,
                                     headers: extraHeaders)
        return try await fetchRawPage(spec: spec, source: source, referer: referer,
                                      timeout: timeout)
    }

    // MARK: - 辅助

    private func healthLatency(since started: Date) -> Int {
        max(0, Int(Date().timeIntervalSince(started) * 1000))
    }

    func expandPage(_ url: String, page: Int, source: BookSource) -> String {
        var result = url
        // <首页后缀,后续页后缀>：例如 <,index_{{page}}.html>
        if let start = result.firstIndex(of: "<"), let end = result.lastIndex(of: ">"), start < end {
            let inside = String(result[result.index(after: start)..<end])
            let parts = inside.components(separatedBy: ",")
            let prefix = String(result[..<start])
            let suffix = String(result[result.index(after: end)...])
            if page <= 1 {
                result = prefix + (parts.first ?? "") + suffix
            } else {
                let template = parts.count > 1 ? parts[1] : (parts.first ?? "")
                result = prefix + template.replacingOccurrences(of: "{{page}}", with: "\(page)") + suffix
            }
        }
        result = result.replacingOccurrences(of: "{{page}}", with: "\(page)")
        result = result.replacingOccurrences(of: "{{baseUrl}}", with: source.sourceURL)
        return result
    }

    private func absoluteURL(_ path: String, source: BookSource, baseURL: URL? = nil) -> URL? {
        if let url = BookSourceNetwork.makeURL(path) { return url }
        guard let base = baseURL ?? BookSourceNetwork.makeURL(source.sourceURL) else { return nil }
        return URL(string: path, relativeTo: base).flatMap(BookSourceURLValidator.validated)
    }

    private func resolveTOCURL(_ value: String, base: URL) -> URL? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains("\n") else { return nil }
        if trimmed.lowercased().hasPrefix("data:") {
            return BookSourceNetwork.makeURL(trimmed)
        }
        if trimmed.hasPrefix("http://") || trimmed.hasPrefix("https://") {
            return BookSourceNetwork.makeURL(trimmed)
        }
        guard trimmed.contains("/") || trimmed.contains(".htm") || trimmed.contains(".php") else {
            return nil
        }
        return URL(string: trimmed, relativeTo: base).flatMap(BookSourceURLValidator.validated)
    }

    func resolve(_ path: String, base: URL?) -> String {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        if trimmed.lowercased().hasPrefix("data:") { return trimmed }
        let requestURL = LegadoRequestSpec.parse(trimmed).url
        if requestURL.hasPrefix("http://") || requestURL.hasPrefix("https://") {
            return BookSourceNetwork.makeURL(requestURL)?.absoluteString ?? ""
        }
        if requestURL.hasPrefix("//") {
            return BookSourceNetwork.makeURL("https:" + requestURL)?.absoluteString ?? ""
        }
        guard let base else { return requestURL }
        return URL(string: requestURL, relativeTo: base)
            .flatMap(BookSourceURLValidator.validated)?.absoluteString ?? ""
    }

    private func resolutionBase(for response: BookSourceResponse,
                                source: BookSource) -> URL {
        let scheme = response.finalURL.scheme?.lowercased()
        if scheme == "http" || scheme == "https",
           let valid = BookSourceURLValidator.validated(response.finalURL) {
            return valid
        }
        if let sourceURL = BookSourceNetwork.makeURL(source.sourceURL),
           let sourceScheme = sourceURL.scheme?.lowercased(),
           sourceScheme == "http" || sourceScheme == "https" {
            return sourceURL
        }
        return response.finalURL
    }

    /// 解析书源请求头。`header` 既可以是 JSON，也可以是返回 JSON 字符串的 JS（阅读 3.0 允许）。
    ///
    /// JS 形态可能读取 `page`、关键词、书籍或章节变量，因此调用方有执行上下文时
    /// 必须一并传入；不能把某次搜索解析出的请求头复用到目录或另一本书。
    func resolvedHeaders(for source: BookSource,
                         context: LegadoRuleContext? = nil) -> [String: String] {
        let raw = source.header.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return [:] }
        guard LegadoExplore.isScript(raw) else {
            return DeviceVisitorIdentity.applyingDeviceScope(to: parseHeaders(raw), source: source)
        }
        let resolutionKey = headerCacheKey(for: source, context: context)
        guard beginHeaderResolution(resolutionKey) else {
            return parseHeaders(raw)
        }
        defer { endHeaderResolution(resolutionKey) }
        return resolveHeadersWithoutTracking(for: source, context: context)
    }

    private func resolveHeadersWithoutTracking(for source: BookSource,
                                               context: LegadoRuleContext?) -> [String: String] {
        let raw = source.header.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return [:] }
        guard LegadoExplore.isScript(raw), let code = LegadoRuleEngine.jsBody(raw) else {
            return DeviceVisitorIdentity.applyingDeviceScope(to: parseHeaders(raw), source: source)
        }
        let effectiveContext = context ?? LegadoRuleContext(
            source: source,
            baseURL: BookSourceNetwork.makeURL(source.sourceURL))
        let text = LegadoJavaScriptEngine.shared.evaluate(
            code, result: "", context: effectiveContext).first ?? ""
        return DeviceVisitorIdentity.applyingDeviceScope(to: parseHeaders(text), source: source)
    }

    // MARK: - 请求头缓存（供 JS 桥复用）

    private struct HeaderCacheEntry {
        let sourceID: UUID
        let date: Date
        let declarationRevision: String
        let cookieRevision: Int
        let headers: [String: String]
    }

    private var headerCache: [String: HeaderCacheEntry] = [:]
    private let headerCacheLifetime: TimeInterval = 60
    private let headerCacheLimit = 64
    private let headerLock = NSLock()
    private var headerResolvingKeys: Set<String> = []

    /// 带短时缓存的请求头解析。
    ///
    /// `java.ajax` / `java.get` 这类 JS 桥在每次脚本执行时都要一份请求头，
    /// 而 header 规则本身是 JS（可能读 Cookie）。若每次都现场求值，一层脚本里
    /// 的每个 ajax 都要新建一次 JSContext；更重要的是桥安装阶段求值会递归。
    ///
    /// 缓存按「声明版本 + 上下文指纹 + Cookie 版本 + 书源变量快照」区分，
    /// 规则更新、分页/书籍变化或 Cookie 变化都会自然失效。
    /// 重入检测按完整上下文键区分：同书源不同分页/章节可并发解析，
    /// 只有同一上下文经 JS 桥再次回到 Header 解析时才退回原始规则。
    func resolvedHeadersCached(for source: BookSource) -> [String: String] {
        resolvedHeadersCached(for: source, context: nil)
    }

    func resolvedHeadersCached(for source: BookSource,
                               context: LegadoRuleContext?) -> [String: String] {
        let cacheKey = headerCacheKey(for: source, context: context)
        let declarationRevision = BookSourceDeclaration(source).revision.value
        let cookieRevision = BookSourceCookieStore.shared.revision
        headerLock.lock()
        if let cached = headerCache[cacheKey],
           Date().timeIntervalSince(cached.date) < headerCacheLifetime,
           cached.declarationRevision == declarationRevision,
           cached.cookieRevision == cookieRevision {
            headerLock.unlock()
            return cached.headers
        }
        if headerResolvingKeys.contains(cacheKey) {
            headerLock.unlock()
            // 重入：同一上下文正在解析 header，退回原始解析避免无限递归。
            return parseHeaders(source.header)
        }
        headerResolvingKeys.insert(cacheKey)
        headerLock.unlock()

        defer { endHeaderResolution(cacheKey) }
        let headers = resolveHeadersWithoutTracking(for: source, context: context)

        headerLock.lock()
        headerCache[cacheKey] = HeaderCacheEntry(
            sourceID: source.id,
            date: Date(),
            declarationRevision: declarationRevision,
            cookieRevision: cookieRevision,
            headers: headers)
        pruneHeaderCacheLocked()
        headerLock.unlock()
        return headers
    }

    private func headerCacheKey(for source: BookSource,
                                context: LegadoRuleContext?) -> String {
        var fingerprint = BookSourceStableFingerprint()
        fingerprint.combine(source.cookieScope)
        let effective = context ?? LegadoRuleContext(
            source: source,
            baseURL: BookSourceNetwork.makeURL(source.sourceURL))
        fingerprint.combine(effective.baseURL?.absoluteString ?? "")
        fingerprint.combine(effective.stage.rawValue)
        fingerprint.combine(effective.page)
        fingerprint.combine(effective.requestContextKey)
        combine(effective.variables, into: &fingerprint)
        combine(effective.book, into: &fingerprint)
        combine(effective.chapter, into: &fingerprint)
        combine(BookSourceVariableStore.shared.webContextVariables(
            for: source.cookieScope), into: &fingerprint)
        return source.id.uuidString + "\u{1F}" + fingerprint.hex
    }

    private func combine(_ values: [String: String],
                         into fingerprint: inout BookSourceStableFingerprint) {
        for key in values.keys.sorted() {
            fingerprint.combine(key)
            fingerprint.combine(values[key] ?? "")
        }
    }

    private func beginHeaderResolution(_ key: String) -> Bool {
        headerLock.lock()
        defer { headerLock.unlock() }
        guard !headerResolvingKeys.contains(key) else { return false }
        headerResolvingKeys.insert(key)
        return true
    }

    private func endHeaderResolution(_ key: String) {
        headerLock.lock()
        headerResolvingKeys.remove(key)
        headerLock.unlock()
    }

    private func pruneHeaderCacheLocked() {
        guard headerCache.count > headerCacheLimit else { return }
        let ordered = headerCache.sorted { $0.value.date < $1.value.date }
        for item in ordered.prefix(headerCache.count - headerCacheLimit) {
            headerCache.removeValue(forKey: item.key)
        }
    }

    /// 书源规则变更后让请求头缓存失效。
    func invalidateHeaderCache(for sourceID: UUID) {
        headerLock.lock()
        headerCache = headerCache.filter { $0.value.sourceID != sourceID }
        headerLock.unlock()
    }

    /// 书源定义（尤其是地址 / 规则）变更后让分类、列表与请求头缓存整体失效。
    func invalidateCaches(for sourceID: UUID) {
        categoryCache[sourceID] = nil
        let prefix = "\(sourceID)-"
        listCache = listCache.filter { !$0.key.hasPrefix(prefix) }
        invalidateHeaderCache(for: sourceID)
    }

    /// 地址规则本身是脚本时（`<js>...</js>` / `@js:`）求值成真实地址。
    ///
    /// 阅读 3.0 允许把「地址」写成一段 JS，动态拼 `page` 等参数：
    /// 韩国漫画（8357）的 exploreUrl 每一项都是
    /// `<js>"https://...&page=" + (parseInt(page || 1) - 1) + "&line=16"</js>`。
    ///
    /// 之前这里只走 `expandTemplates`（仅识别 `{{...}}`），整串 `<js>...` 会被
    /// 当成 URL 原样送进网络层，于是「分类地址为空 / 请求失败」。
    /// 现在先判断是否脚本并求值，非脚本规则原样返回。
    private func evaluateScriptURL(_ raw: String,
                                   context: LegadoRuleContext,
                                   page: Int) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return raw }

        // 整条规则就是脚本：求值结果直接作为地址。
        if let js = LegadoRuleEngine.jsBody(trimmed) {
            // jsBody 覆盖 `@js:` 与 `<js>...</js>` 两种写法。
            // 地址脚本里可能出现尾随的 `,{...}` 请求选项，交给后续解析处理。
            let output = LegadoJavaScriptEngine.shared
                .evaluate(js, result: "", context: context)
                .first ?? ""
            let result = output.trimmingCharacters(in: .whitespacesAndNewlines)
            return result.isEmpty ? trimmed : result
        }
        // 地址后接 `<js>...</js>` / `@js:`（拷贝漫画等）：先展开模板得到地址，
        // 再把地址作为 result 交给脚本加工（例如拼接分页查询参数）。
        let segments = LegadoRuleEngine.splitSourceRule(trimmed)
        if segments.count > 1,
           segments.contains(where: { if case .js = $0 { return true }; return false }) {
            var current = ""
            for segment in segments {
                switch segment {
                case .rule(let rule):
                    let expanded = LegadoRuleEngine.expandTemplates(rule, item: nil, document: nil,
                                                                    context: context) ?? rule
                    current = expanded.trimmingCharacters(in: .whitespacesAndNewlines)
                case .js(let code):
                    let output = LegadoJavaScriptEngine.shared
                        .evaluate(code, result: current, context: context)
                        .first ?? ""
                    let value = output.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !value.isEmpty { current = value }
                }
            }
            return current.isEmpty ? raw : current
        }
        return raw
    }

    /// 把书源里的地址变成一次真实请求：展开模板 → 展开分页 → 解析 `,{...}` 选项 → 补全相对地址。
    /// 分类、详情、目录、正文都走这里，保证 POST 接口类书源不会被当成 GET 页面。
    /// 把书源里的地址变成一次真实请求（漫画正文等外部链路复用）。
    func prepareRequest(_ raw: String,
                                source: BookSource,
                                page: Int = 1,
                                keyword: String? = nil,
                                base: LegadoRequestSpec? = nil,
                                baseURL: URL? = nil) -> LegadoRequestSpec? {
        // 页码必须进上下文：`{{page}}` / `{{page-1}}` / `{{page == 1 ? ...}}`
        // 这类模板由 expandTemplates 按 JS 求值，上下文里写死 page=1
        // 会让所有翻页请求塌缩成第一页（expandPage 再替换时占位符已经没了）。
        let resolvedBase = baseURL ?? BookSourceNetwork.makeURL(source.sourceURL)
        let context = LegadoRuleContext(source: source, baseURL: resolvedBase, page: page)
        var expanded = evaluateScriptURL(raw, context: context, page: page)
        expanded = LegadoRuleEngine.expandTemplates(expanded, item: nil, document: nil, context: context) ?? expanded
        // 先处理 `<首页后缀,后续页后缀>` 这种分页写法，再交给 URL 选项解析。
        expanded = expandPage(expanded, page: page, source: source)
        expanded = Self.stripDirectURLPrefix(expanded)
        var spec = base ?? LegadoRequestSpec.parse(expanded)
        if let base {
            // 对象形式已带 method/body，只用水合后的地址覆盖 url，避免把 body 丢掉。
            spec.url = expanded
            spec.headers = base.headers
        }
        spec = spec.expanded(keyword: keyword, page: page, source: source)
        applyURLScript(to: &spec, source: source, page: page, keyword: keyword,
                       baseURL: resolvedBase)
        spec.url = Self.expandGetVariables(spec.url, source: source)
        if let body = spec.body {
            spec.body = Self.expandGetVariables(body, source: source)
        }
        spec.headers = spec.headers.mapValues {
            Self.expandGetVariables($0, source: source)
        }
        guard let url = absoluteURL(spec.url, source: source, baseURL: resolvedBase) else { return nil }
        spec.url = url.absoluteString
        return spec
    }

    private func applyURLScript(to spec: inout LegadoRequestSpec,
                                source: BookSource,
                                page: Int,
                                keyword: String?,
                                baseURL: URL? = nil) {
        guard let js = spec.js?.trimmingCharacters(in: .whitespacesAndNewlines),
              !js.isEmpty else { return }
        var variables: [String: String] = ["page": "\(page)"]
        if let keyword { variables["key"] = keyword }
        let context = LegadoRuleContext(source: source,
                                        baseURL: baseURL ?? BookSourceNetwork.makeURL(source.sourceURL),
                                        variables: variables,
                                        page: page)
        if let output = LegadoJavaScriptEngine.shared
            .evaluate(js, result: spec.url, context: context).first,
           !output.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            spec.url = output.trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    func parseHeaders(_ raw: String) -> [String: String] {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [:] }
        var object: [String: Any]?
        if let data = trimmed.data(using: .utf8),
           let parsed = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            object = parsed
        } else if let normalized = LegadoExplore.normalizeLenientJSON(trimmed),
                  let data = normalized.data(using: .utf8),
                  let parsed = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            object = parsed
        }
        guard let object else { return [:] }
        return object.reduce(into: [:]) { $0["\($1.key)"] = "\($1.value)" }
    }
}

extension BookSource {
    static var placeholder: BookSource {
        BookSource(id: UUID(), name: "", group: "", sourceURL: "", type: 0,
                   enabled: false, enabledExplore: false, exploreURL: "", searchURL: "",
                   header: "", comment: "", weight: 0, lastUpdateTime: 0,
                   importedAt: Date(), collectionName: nil, rawJSON: Data("{}".utf8))
    }
}
