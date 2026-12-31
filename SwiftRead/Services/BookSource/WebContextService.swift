import Foundation

/// 一次网页上下文执行需要的上下文。
struct WebContextRunContext {
    /// 页面地址（章节页 / 详情页 / 书源首页，由 `WebContextPage.resolve` 选出）。
    var pageURL: String
    var referer: String?
    var source: BookSource?
    var book: [String: String] = [:]
    var chapter: [String: String] = [:]
    /// 额外变量（`{{page}}` 一类由调用方给出）。
    var variables: [String: String] = [:]
    /// 页面加载超时。
    var pageTimeout: TimeInterval = 30
    /// 单轮脚本执行超时。
    var scriptTimeout: TimeInterval = 20
    /// 整个规则的总预算（多轮同步回放共享这份预算）。
    var totalTimeout: TimeInterval = 45
    var maxRounds: Int = WebReplayPlanner.maxRounds
    /// 地址边界（书源是外部输入，不能无条件信任）。
    var securityPolicy: WebContextSecurityPolicy = .standard
    var stage: BookSourceBusinessStage = .other
    var taskID: UUID?
    var requestContextKey: String = ""

    init(pageURL: String,
         referer: String? = nil,
         source: BookSource? = nil,
         book: [String: String] = [:],
         chapter: [String: String] = [:],
         variables: [String: String] = [:],
         pageTimeout: TimeInterval = 30,
         scriptTimeout: TimeInterval = 20,
         totalTimeout: TimeInterval = 45,
         maxRounds: Int = WebReplayPlanner.maxRounds,
         securityPolicy: WebContextSecurityPolicy = .standard,
         stage: BookSourceBusinessStage = .other,
         taskID: UUID? = nil,
         requestContextKey: String = "") {
        self.pageURL = pageURL
        self.referer = referer
        self.source = source
        self.book = book
        self.chapter = chapter
        self.variables = variables
        self.pageTimeout = pageTimeout
        self.scriptTimeout = scriptTimeout
        self.totalTimeout = totalTimeout
        self.maxRounds = maxRounds
        self.securityPolicy = securityPolicy
        self.stage = stage
        self.taskID = taskID
        self.requestContextKey = requestContextKey
    }
}

/// 网页上下文执行结果。
struct WebContextOutput: Equatable {
    /// 规则输出（数组按行拼接，JSON 保持原文）。
    let text: String
    /// 输出形态：string / array / json / html / scalar / empty。
    let kind: String
    /// 实际执行轮数（>1 表示发生过同步请求回放）。
    let rounds: Int
    /// 本轮规则触发的原生请求数。
    let requestCount: Int
    /// 页面 `console.log` / `java.log` 输出（诊断用）。
    let logs: [String]
    /// 数组结果的分项（`kind == "array"` 时非空）。
    ///
    /// 目录类规则拿到的是「一组 HTML 片段」，按行拼接会破坏片段边界，
    /// 因此保留分项，交给 `convertFragments` 逐项解析。
    var items: [String] = []
}

/// 动态页稳定等待的下一步动作。独立成纯函数，便于离线覆盖超时与恢复分支。
enum RenderedPageSettleAction: Equatable {
    case continueWaiting
    case accept
    case finishWithLatest
    case reloadFreshPage
    case fail
}

enum RenderedPageSettlePlanner {
    static func retryTimeout(remaining: TimeInterval,
                             configuredTimeout: TimeInterval,
                             didReload: Bool) -> TimeInterval? {
        guard !didReload, remaining >= 0.1 else { return nil }
        return min(max(1, configuredTimeout), remaining)
    }

    static func action(hasSnapshot: Bool,
                       stableSamples: Int,
                       needsBrowser: Bool,
                       snapshotFailures: Int,
                       deadlinePassed: Bool,
                       didReload: Bool) -> RenderedPageSettleAction {
        if !deadlinePassed {
            if hasSnapshot && !needsBrowser && stableSamples >= 3 {
                return .accept
            }
            if !hasSnapshot && !didReload && snapshotFailures >= 2 {
                return .reloadFreshPage
            }
            return .continueWaiting
        }
        if hasSnapshot {
            return .finishWithLatest
        }
        return didReload ? .fail : .reloadFreshPage
    }
}

/// 一次真实网页渲染后的页面快照。
struct WebContextRenderedPage: Sendable {
    let html: String
    let finalURL: URL
    let statusCode: Int?
    let title: String
    let visibleText: String
    let scriptResult: String?
}

#if canImport(WebKit)
/// 一次内置书源浏览器会话。由 `WebContextService` 创建和释放，不另建 WebView 池。
struct SourceBrowserContext {
    let source: BookSource
    let startURL: URL
    let session: WebContextSession
}
#endif

enum WebContextError: LocalizedError, Equatable {
    case invalidPageURL(String)
    case blockedURL(String)
    case unavailable
    case scriptFailed(String)
    case replayExhausted(String)
    case emptyResult
    case verificationRequired(String)

    var errorDescription: String? {
        switch self {
        case .invalidPageURL(let url): return "网页上下文地址无效：\(url)"
        case .blockedURL(let url): return "网页上下文拒绝访问该地址：\(url)"
        case .unavailable: return "当前环境不支持网页上下文规则"
        case .scriptFailed(let message): return "网页脚本执行失败：\(message)"
        case .replayExhausted(let message): return message
        case .emptyResult: return "网页规则没有返回内容"
        case .verificationRequired:
            return "网站要求完成网页验证，请打开书源网页完成验证后重试"
        }
    }
}

/// 系统前后台状态（只区分「要不要立刻释放网页上下文」）。
enum WebContextScenePhase {
    case active
    case inactive
    case background
}

/// 网页上下文执行服务：小说与漫画书源共用的统一入口。
///
/// 分层（自上而下）：
/// 1. `WebContextService`（本类）：规则语义 —— 页面选择、凭证策略、同步请求回放、输出归一化；
/// 2. `WebContextPool` / `WebContextSession`：按书源隔离的 WebView 池与单上下文机制；
/// 3. `WebJavaScriptBridge` + `WebContextPrelude`：页面侧 `java.*` 兼容接口与消息桥；
/// 4. `WebContextCookieStore` / `WebContextSecurityPolicy`：凭证同步与地址边界。
///
/// 只有规则确实是 `@webjs:` 才会走到这里；`@js:` / `<js>` 仍然走
/// `LegadoJavaScriptEngine`（JavaScriptCore），普通书源零额外开销。
@MainActor
final class WebContextService {
    static let shared = WebContextService()

    private init() {}

    // MARK: - 入口

    /// 执行一条网页上下文规则。
    func execute(rule: WebContextRule, context: WebContextRunContext) async throws -> WebContextOutput {
        try await execute(code: rule.body, context: context)
    }

    /// 执行一段网页上下文脚本。
    func execute(code: String, context: WebContextRunContext) async throws -> WebContextOutput {
        let trimmed = code.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw WebContextError.emptyResult }
        guard let page = WebContextPage.normalize(context.pageURL) else {
            throw WebContextError.invalidPageURL(context.pageURL)
        }
        guard context.securityPolicy.allowsNavigation(to: page) else {
            throw WebContextError.blockedURL(page.absoluteString)
        }

        #if canImport(WebKit)
        let started = Date()
        do {
            let output = try await runOnSession(code: trimmed, page: page, context: context)
            recordRuntimeState(context: context, page: page,
                               output: output, error: nil, started: started)
            return output
        } catch {
            recordRuntimeState(context: context, page: page,
                               output: nil, error: error, started: started)
            throw error
        }
        #else
        throw WebContextError.unavailable
        #endif
    }

    private func recordRuntimeState(context: WebContextRunContext,
                                    page: URL,
                                    output: WebContextOutput?,
                                    error: Error?,
                                    started: Date) {
        guard let source = context.source else { return }
        let declaration = BookSourceDeclaration(source)
        let now = Date()
        let stage = context.stage == .other ? .webContext : context.stage
        let requestContextKey = context.requestContextKey.isEmpty
            ? "web:\(page.absoluteString)"
            : context.requestContextKey
        let scope = RuntimeInferenceScope(
            sourceID: declaration.sourceID,
            declarationRevision: declaration.revision.value,
            stage: stage,
            requestURL: page.absoluteString,
            requestContextKey: requestContextKey,
            taskID: context.taskID ?? UUID())
        let invalidation = RuntimeInferenceInvalidation.standard(
            validUntil: now.addingTimeInterval(InferenceStore.shared.defaultLifetime))
        let duration = max(0, Int(now.timeIntervalSince(started) * 1000))
        var state: [String: String] = [
            "status": error == nil ? "succeeded" : "failed",
            "pageURL": page.absoluteString,
            "durationMs": "\(duration)",
            "cookieScope": declaration.cookieScope
        ]
        if let output {
            state["rounds"] = "\(output.rounds)"
            state["requestCount"] = "\(output.requestCount)"
        }
        let records = [
            BookSourceResponseInferenceAnalyzer.record(
                scope: scope,
                kind: .webContextState,
                value: .object(state),
                confidence: error == nil ? 1 : 0.5,
                producedAt: now,
                dataSource: .webContext,
                invalidation: invalidation),
            BookSourceResponseInferenceAnalyzer.record(
                scope: scope,
                kind: .pageContext,
                value: .object([
                    "pageURL": page.absoluteString,
                    "referer": context.referer ?? ""
                ]),
                confidence: 1,
                producedAt: now,
                dataSource: .webContext,
                invalidation: invalidation)
        ]
        InferenceStore.shared.record(records)
    }

    /// 把规则结果当作地址使用（`searchUrl` / `tocUrl` 的 `@webjs` 形态）。
    func resolveURL(rule: WebContextRule, context: WebContextRunContext) async throws -> String {
        let output = try await execute(rule: rule, context: context)
        var text = output.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw WebContextError.emptyResult }
        // 脚本常把地址包在引号里（`return '"https://..."'`）。
        if text.count >= 2,
           (text.hasPrefix("\"") && text.hasSuffix("\"")) ||
           (text.hasPrefix("'") && text.hasSuffix("'")) {
            text = String(text.dropFirst().dropLast())
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// 前后台切换：进后台只回收没有租约的空闲上下文。
    ///
    /// 用户正在操作的内置浏览器持有一份租约，不能因切后台被销毁；
    /// 普通规则上下文没有租约，仍会立即释放。
    func handleScenePhase(_ phase: WebContextScenePhase) {
        #if canImport(WebKit)
        if phase == .background {
            WebContextPool.shared.releaseIdleSessions()
        }
        #endif
    }

    /// 内存警告时只回收空闲上下文，正在执行的保留。
    func handleMemoryPressure() {
        #if canImport(WebKit)
        WebContextPool.shared.handleMemoryPressure()
        #endif
    }

    /// 释放某个书源的上下文（书源被删除 / 退出登录）。
    func release(sourceKey: String) {
        #if canImport(WebKit)
        WebContextPool.shared.release(sourceKey: sourceKey)
        #endif
    }

    /// 统一入口：为书源打开内置浏览器上下文，并灌入该书源已有 Cookie。
    ///
    /// 会话来自 `WebContextPool`，与 `@webjs` 规则上下文共用同一份隔离数据存储。
    #if canImport(WebKit)
    func openSourceBrowser(source: BookSource,
                           startURL preferredURL: URL? = nil) async -> SourceBrowserContext? {
        guard let startURL = SourceBrowserTarget.startURL(for: source,
                                                          preferredURL: preferredURL) else {
            return nil
        }
        let session = WebContextPool.shared.acquireBrowserSession(
            for: source.cookieScope,
            policy: .standard)
        let hosts = Set([startURL.host].compactMap { $0?.lowercased() })
        let seed = WebContextCookieStore.browserSeed(source: source,
                                                     store: BookSourceCookieStore.shared,
                                                     additionalHosts: hosts)
        if !seed.isEmpty { await session.applyCookies(seed) }
        return SourceBrowserContext(source: source, startURL: startURL, session: session)
    }

    /// 关闭浏览器视图并归还池租约；书源 Cookie 与上下文继续保留。
    func closeSourceBrowser(_ context: SourceBrowserContext) {
        context.session.detachBrowserWebView()
        WebContextPool.shared.releaseBrowserSession(for: context.source.cookieScope)
    }

    /// 执行一次真实网页渲染，返回页面脚本运行后的最终 DOM。
    ///
    /// 普通 `@js:` 规则仍由 `LegadoJavaScriptEngine` 执行；该入口只负责
    /// “需要页面自身 JavaScript 才能完成加载”的请求（验证页、探测页、
    /// 请求选项 `webView: true`），不承载普通书源规则语义。
    func renderPage(urlString: String,
                    source: BookSource?,
                    referer: String? = nil,
                    headers: [String: String] = [:],
                    timeout: TimeInterval = 30,
                    settleTimeout: TimeInterval = 8,
                    script: String? = nil,
                    sessionKey: String? = nil) async throws -> WebContextRenderedPage {
        guard let page = WebContextPage.normalize(urlString) else {
            throw WebContextError.invalidPageURL(urlString)
        }
        guard WebContextSecurityPolicy.standard.allowsNavigation(to: page) else {
            throw WebContextError.blockedURL(page.absoluteString)
        }
        let baseHeaders = source.map {
            BookSourceService.shared.resolvedHeadersCached(for: $0)
        } ?? [:]
        let mergedHeaders = BookSourceNetwork.mergeHeaders(base: baseHeaders, override: headers)
        let sourceKey = sessionKey ?? source?.cookieScope ?? ""

        return try await WebContextPool.shared.withSession(
            for: sourceKey, policy: .standard
        ) { session in
            let initialHosts = Set([page.host].compactMap { $0?.lowercased() })
            let seed: [WebCookie]
            if let source {
                seed = WebContextCookieStore.browserSeed(
                    source: source,
                    store: BookSourceCookieStore.shared,
                    additionalHosts: initialHosts)
            } else {
                seed = []
            }
            if !seed.isEmpty { await session.applyCookies(seed) }

            var snapshot = try await session.loadRenderedPage(
                urlString: page.absoluteString,
                referer: referer,
                headers: mergedHeaders,
                sourceName: source?.name,
                timeout: timeout,
                settleTimeout: settleTimeout,
                script: script)
            await commitRenderedCookies(session,
                                        source: source,
                                        page: page,
                                        finalURL: snapshot.finalURL)

            var requirement = BookSourceChallengeDetector.browserLoadRequirement(
                statusCode: snapshot.statusCode,
                headers: [:],
                html: snapshot.html,
                title: snapshot.title,
                visibleText: snapshot.visibleText,
                url: snapshot.finalURL.absoluteString)

            // 书源首页与验证/内容域可能不同。首轮跳转后按实际域名重新灌一次 Cookie，
            // 避免属于跳转域的 cf_clearance 因初始地址不匹配而被漏掉。
            if requirement.needsBrowser,
               snapshot.finalURL.host?.lowercased() != page.host?.lowercased(),
               let source {
                let refreshed = WebContextCookieStore.seed(
                    for: snapshot.finalURL,
                    source: source,
                    store: BookSourceCookieStore.shared)
                if !refreshed.isEmpty {
                    await session.applyCookies(refreshed)
                    snapshot = try await session.loadRenderedPage(
                        urlString: snapshot.finalURL.absoluteString,
                        referer: referer,
                        headers: mergedHeaders,
                        sourceName: source.name,
                        timeout: timeout,
                        settleTimeout: settleTimeout,
                        script: script)
                    await commitRenderedCookies(session,
                                                source: source,
                                                page: page,
                                                finalURL: snapshot.finalURL)
                    requirement = BookSourceChallengeDetector.browserLoadRequirement(
                        statusCode: snapshot.statusCode,
                        headers: [:],
                        html: snapshot.html,
                        title: snapshot.title,
                        visibleText: snapshot.visibleText,
                        url: snapshot.finalURL.absoluteString)
                }
            }

            if requirement.needsBrowser {
                throw WebContextError.verificationRequired(snapshot.finalURL.absoluteString)
            }
            return snapshot
        }
    }

    private func commitRenderedCookies(_ session: WebContextSession,
                                       source: BookSource?,
                                       page: URL,
                                       finalURL: URL) async {
        guard source != nil else { return }
        let cookies = await session.snapshotCookies()
        guard !cookies.isEmpty else { return }
        let hosts = Set([page.host, finalURL.host]
            .compactMap { $0?.lowercased() })
        WebContextCookieStore.commit(cookies,
                                     source: source,
                                     store: BookSourceCookieStore.shared,
                                     additionalHosts: hosts)
    }
    #endif

    // MARK: - 执行主流程

    #if canImport(WebKit)
    private func runOnSession(code: String,
                              page: URL,
                              context: WebContextRunContext) async throws -> WebContextOutput {
        let sourceKey = context.source?.cookieScope ?? ""
        let pool = WebContextPool.shared
        return try await pool.withSession(for: sourceKey, policy: context.securityPolicy) { session in
            // 1) 凭证种子：只灌入本书源域的 Cookie（`WebContextCookieStore` 的同源策略）。
            let seeded = WebContextCookieStore.seed(for: page,
                                                    source: context.source,
                                                    store: BookSourceCookieStore.shared)
            if !seeded.isEmpty { await session.applyCookies(seeded) }

            // 2) 页面加载（同页复用；内容进程终止时重建重试一次）。
            let headers = context.source.map { BookSourceService.shared.resolvedHeadersCached(for: $0) } ?? [:]
            try await session.loadIfNeeded(urlString: page.absoluteString,
                                           referer: context.referer,
                                           headers: headers,
                                           sourceName: context.source?.name,
                                           timeout: context.pageTimeout)

            // 3) 页面加载后站点常会续期凭证：只回灌本书源域的 Cookie，
            //    第三方域（广告 / 统计）的 Cookie 留在 WebView 里，不进 App 请求头。
            let loadedPage = session.currentURL ?? page
            let pageHosts = Set([page.host, loadedPage.host]
                .compactMap { $0?.lowercased() })
            let pageCookies = await session.snapshotCookies()
            if !pageCookies.isEmpty {
                WebContextCookieStore.commit(pageCookies, source: context.source,
                                             store: BookSourceCookieStore.shared,
                                             additionalHosts: pageHosts)
            }
            // 脚本可见范围同样只限本书源域：`java.getCookie()` 读不到别的书源的凭证。
            let cookies = WebContextCookieStore.visible(WebCookieJar.merge(seeded, pageCookies),
                                                        source: context.source,
                                                        additionalHosts: pageHosts)

            // 4) 书源变量（jsLib 常把 token / 站点地址存在这里）。
            let variables = Self.variableSnapshot(for: context.source, extra: context.variables)

            // 5) 同步请求回放循环。
            var cache: [String: WebBridgeResponse] = [:]
            var requestCount = 0
            var allLogs: [String] = []
            var lastEnvelope: WebScriptEnvelope?
            let limit = max(1, min(context.maxRounds, WebReplayPlanner.maxRounds))
            let deadline = Date().addingTimeInterval(context.totalTimeout)

            session.bridgePerform = { request in
                await Self.perform(request,
                                   source: context.source,
                                   referer: context.referer ?? context.source?.sourceURL,
                                   policy: context.securityPolicy)
            }
            defer { session.bridgePerform = nil }

            for round in 1...limit {
                try Task.checkCancellation()
                let remaining = deadline.timeIntervalSinceNow
                guard remaining > 0.5 else {
                    throw WebContextError.scriptFailed("网页规则总耗时超过 \(Int(context.totalTimeout))s")
                }

                let bootstrap = WebContextScript.bootstrap(pageURL: page.absoluteString,
                                                           round: round,
                                                           sourceKey: sourceKey,
                                                           sourceName: context.source?.name ?? "",
                                                           variables: variables,
                                                           cookies: cookies,
                                                           cache: cache,
                                                           headers: headers)
                let script = WebContextScript.wrapper(bootstrap: bootstrap, userCode: code)
                let raw = try await session.evaluate(script: script,
                                                     timeout: min(context.scriptTimeout, remaining))
                guard let envelope = WebBridgeProtocol.decodeEnvelope(raw) else {
                    throw WebContextError.scriptFailed("网页脚本没有返回可识别的结果")
                }
                lastEnvelope = envelope
                allLogs.append(contentsOf: envelope.logs)
                // 副作用每轮落地：脚本可能先写变量再发请求，第二轮依赖这份变量。
                let writtenCookies = Self.apply(envelope, source: context.source,
                                                additionalHosts: pageHosts)
                if !writtenCookies.isEmpty {
                    await session.applyCookies(writtenCookies)
                }

                if let error = envelope.error, !error.isEmpty {
                    throw WebContextError.scriptFailed(error)
                }

                switch WebReplayPlanner.step(pending: envelope.pending, cache: cache, round: round) {
                case .finished:
                    guard !envelope.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                        throw WebContextError.emptyResult
                    }
                    return WebContextOutput(text: envelope.text,
                                            kind: envelope.kind,
                                            rounds: round,
                                            requestCount: requestCount,
                                            logs: allLogs,
                                            items: Self.items(of: envelope))
                case .fetch(let requests):
                    requestCount += requests.count
                    for request in requests {
                        cache[request.cacheKey] = await Self.perform(request,
                                                                     source: context.source,
                                                                     referer: context.referer ?? context.source?.sourceURL,
                                                                     policy: context.securityPolicy)
                    }
                case .exhausted(let message):
                    throw WebContextError.replayExhausted(message)
                }
            }
            if let lastEnvelope {
                return WebContextOutput(text: lastEnvelope.text,
                                        kind: lastEnvelope.kind,
                                        rounds: limit,
                                        requestCount: requestCount,
                                        logs: allLogs,
                                        items: Self.items(of: lastEnvelope))
            }
            throw WebContextError.replayExhausted("网页规则在 \(limit) 轮内没有返回结果")
        }
    }

    /// 数组结果的分项（非数组返回空）。
    private static func items(of envelope: WebScriptEnvelope) -> [String] {
        guard envelope.kind == "array", let list = envelope.value as? [Any] else { return [] }
        return list.map(WebScriptEnvelope.text(of:))
    }

    /// 把信封里的副作用（变量 / Cookie / 日志）落到真实存储。
    private static func apply(_ envelope: WebScriptEnvelope,
                              source: BookSource?,
                              additionalHosts: Set<String> = []) -> [WebCookie] {
        var appliedCookies: [WebCookie] = []
        if let source {
            let scope = source.sourceURL
            for (key, value) in envelope.puts {
                BookSourceVariableStore.shared.setVariable(value, key: key, for: scope)
            }
            for key in envelope.removes {
                BookSourceVariableStore.shared.removeVariable(key, for: scope)
            }
        }
        if !envelope.setCookies.isEmpty {
            var cookies: [WebCookie] = []
            for write in envelope.setCookies {
                guard let url = WebContextPage.normalize(write.url)
                        ?? source.flatMap({ WebContextPage.normalize($0.sourceURL) }) else { continue }
                cookies.append(contentsOf: WebCookieJar.parseHeaderValue(write.value, url: url))
            }
            if !cookies.isEmpty {
                // 脚本写的 Cookie 同样只回灌本书源域。
                WebContextCookieStore.commit(cookies, source: source,
                                             store: BookSourceCookieStore.shared,
                                             additionalHosts: additionalHosts)
                appliedCookies = WebContextCookieStore.syncable(
                    cookies, source: source, additionalHosts: additionalHosts)
            }
        }
        if !envelope.logs.isEmpty {
            for line in envelope.logs where !line.isEmpty {
                LegadoExecutionLog.shared.append("[webjs] \(line)")
            }
        }
        return appliedCookies
    }

    /// 执行一条页面发起的原生请求（`java.ajax` / `java.get` / `java.post`）。
    ///
    /// 走与普通书源请求完全相同的网络层：书源 header 规则、charset、Cookie 存储都复用，
    /// 不另起一套请求实现。地址先过安全策略：非 http(s)、内网地址、超长地址一律拒绝。
    nonisolated static func perform(_ request: WebBridgeRequest,
                                    source: BookSource?,
                                    referer: String?,
                                    policy: WebContextSecurityPolicy = .standard) async -> WebBridgeResponse {
        var spec = LegadoRequestSpec.parse(request.raw)
        if let source {
            let base = URL(string: source.sourceURL)
            if let js = spec.js?.trimmingCharacters(in: .whitespacesAndNewlines),
               !js.isEmpty {
                let context = LegadoRuleContext(source: source, baseURL: base)
                if let output = LegadoJavaScriptEngine.shared
                    .evaluate(js, result: spec.url, context: context).first,
                   !output.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    spec.url = output.trimmingCharacters(in: .whitespacesAndNewlines)
                }
            }
            if let base,
               let absolute = URL(string: spec.url, relativeTo: base)
                   .flatMap(BookSourceURLValidator.validated)?.absoluteString {
                spec.url = absolute
            }
        }
        guard !spec.url.isEmpty else { return .failed }
        guard policy.allows(spec.url) else {
            return WebBridgeResponse(code: -1, body: "", headers: [:],
                                     error: "网页上下文拒绝访问该地址：\(spec.url)")
        }

        let baseHeaders = source.map { BookSourceService.shared.resolvedHeadersCached(for: $0) } ?? [:]
        let headers = BookSourceNetwork.mergeHeaders(base: baseHeaders, override: spec.headers)

        do {
            let response = try await BookSourceNetwork.shared.fetch(
                urlString: spec.url,
                method: spec.method,
                body: spec.body,
                headers: headers,
                charset: spec.charset ?? source?.string("charset"),
                referer: referer,
                timeout: Int(WebBridgeProtocol.callTimeout.rounded()),
                retry: spec.retry,
                cookieScope: source?.cookieScope,
                sourceName: source?.name,
                allowUnsafeMethodRetry: spec.retry != nil)
            var body = response.text
            if let bodyJs = spec.bodyJs,
               let source,
               !bodyJs.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let context = LegadoRuleContext(source: source, baseURL: response.finalURL)
                if let output = LegadoJavaScriptEngine.shared
                    .evaluateBodyScript(bodyJs, result: body, context: context) {
                    body = output
                }
            }
            return WebBridgeResponse(code: response.statusCode,
                                     body: WebContextSecurityPolicy.truncated(body),
                                     headers: [:])
        } catch let error as BookSourceNetworkError {
            if let failure = error.httpFailure {
                return WebBridgeResponse(code: failure.statusCode,
                                         body: WebContextSecurityPolicy.truncated(
                                            failure.responseBody ?? ""),
                                         headers: [:])
            }
            return WebBridgeResponse(code: -1, body: "", headers: [:],
                                     error: error.localizedDescription)
        } catch {
            return WebBridgeResponse(code: -1, body: "", headers: [:], error: error.localizedDescription)
        }
    }

    private static func variableSnapshot(for source: BookSource?, extra: [String: String]) -> [String: String] {
        var variables = source.map {
            BookSourceVariableStore.shared.webContextVariables(for: $0.sourceURL)
        } ?? [:]
        for (key, value) in extra { variables[key] = value }
        return variables
    }
    #endif
}
