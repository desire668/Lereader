#if canImport(WebKit)
import Foundation
import WebKit
import os

/// 一个书源的网页上下文（一个隐藏的 WKWebView）。
///
/// 职责边界：
/// - **只做机制**：加载页面、执行脚本、读写 Cookie 存储、回收资源；
/// - 规则语义（页面选择、Cookie 同步策略、同步请求回放、输出归一化）在 `WebContextService`；
/// - 页面侧 `java.*` 兼容接口在 `WebContextPrelude`；
/// - 池化与按书源隔离在 `WebContextPool`。
///
/// 线程：整个类 `@MainActor`。WKWebView 的所有创建、加载、求值都必须在主线程，
/// 但**不阻塞主线程**——加载与求值都是回调驱动的 async 方法，页面发起的原生请求
/// 由 `WebContextService.perform` 在非主 actor 上执行网络。
///
/// 并发：同一书源可能同时有正文与预缓存两条链路，必须串行使用同一个 WebView
/// （第二个 `evaluateJavaScript` 会打断第一个）。`withExclusive` 提供异步互斥，
/// 等待者用续体排队，不占用线程。
@MainActor
final class WebContextSession {
    /// 书源标识（书源 URL）。空串表示「无书源的匿名上下文」。
    let sourceKey: String
    let policy: WebContextSecurityPolicy

    /// 页面发起的原生请求由服务层注入（含书源 header、charset、Cookie 策略）。
    var bridgePerform: (@Sendable (WebBridgeRequest) async -> WebBridgeResponse)?

    /// 空闲释放回调（由池设置，用于把本会话从池里摘掉）。
    var onIdleRelease: (@MainActor () -> Void)?

    private(set) var lastUsedAt = Date()

    /// 记录一次使用（池据此刻算「最久未用」）。
    func touch() { lastUsedAt = Date() }

    private var webView: WKWebView?
    private var renderedWebView: WKWebView?
    private var bridge: WebJavaScriptBridge?
    private var browserWebView: WKWebView?
    private let dataStore = WKWebsiteDataStore.nonPersistent()
    private var lastLoadedKey: String?
    private var lastLoadedHeaderFingerprint = ""
    private var idleTask: Task<Void, Never>?

    private var locked = false
    private var closed = false
    private var waiters: [WebContextWaiter] = []

    init(sourceKey: String, policy: WebContextSecurityPolicy = .standard) {
        self.sourceKey = sourceKey
        self.policy = policy
    }

    /// 是否空闲（没有正在执行的规则）。
    var isIdle: Bool { !locked }
    /// 是否已释放（释放后不可再用，池应重建）。
    var isClosed: Bool { closed }
    /// 是否已经创建过 WebView（池化判据）。
    var hasWebView: Bool { webView != nil }
    var hasRenderedWebView: Bool { renderedWebView != nil }
    var hasBrowserView: Bool { browserWebView != nil }
    /// 隐藏规则 WebView 当前最终地址（主框架重定向后可能不同于请求地址）。
    var currentURL: URL? { webView?.url }

    // MARK: - 互斥

    /// 独占使用本会话。同一书源的并发请求在这里排队，避免互相打断。
    ///
    /// 上下文在排队期间被释放（进后台 / 内存告警）时抛出明确错误，
    /// 不让调用方永久等待——重试会由池重建一个干净的上下文。
    func withExclusive<T>(_ body: () async throws -> T) async throws -> T {
        try await acquire()
        defer { release() }
        return try await body()
    }

    private func acquire() async throws {
        cancelIdleTeardown()
        if closed { throw WebJSError.scriptFailed("网页上下文已释放，请重试") }
        lastUsedAt = Date()
        if !locked {
            locked = true
            return
        }
        let waiter = WebContextWaiter()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                guard !Task.isCancelled else {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                waiter.attach(continuation)
                waiters.append(waiter)
            }
        } onCancel: {
            Task { @MainActor [weak self, weak waiter] in
                guard let self, let waiter else { return }
                self.cancel(waiter)
            }
        }
        // 醒来时锁由 release() 直接移交，保持 locked = true。
        if closed {
            release()
            throw WebJSError.scriptFailed("网页上下文已释放，请重试")
        }
    }

    private func cancel(_ waiter: WebContextWaiter) {
        guard let index = waiters.firstIndex(where: { $0 === waiter }) else { return }
        waiters.remove(at: index)
        waiter.resume(throwing: CancellationError())
    }

    private func release() {
        lastUsedAt = Date()
        if waiters.isEmpty {
            locked = false
            return
        }
        let next = waiters.removeFirst()
        next.resume()
    }

    // MARK: - 页面加载与执行

    /// 确保页面已加载。同一页面（忽略 fragment）已在上下文里时不重复加载。
    ///
    /// 内容进程被系统回收（WKWebView 的常见故障）时重建 WebView 并重试一次：
    /// 不重试的话用户会看到「取正文一直失败」，直到重启 App 才恢复。
    func loadIfNeeded(urlString: String,
                      referer: String?,
                      headers: [String: String] = [:],
                      sourceName: String? = nil,
                      timeout: TimeInterval = 30) async throws {
        guard let url = BookSourceNetwork.makeURL(urlString) else {
            throw WebJSError.invalidURL(urlString)
        }
        guard policy.allowsNavigation(to: url) else {
            throw WebJSError.blockedURL(urlString)
        }
        let headerFingerprint = Self.headerFingerprint(headers)
        if WebContextPage.shouldReuse(loaded: lastLoadedKey, requested: url.absoluteString),
           lastLoadedHeaderFingerprint == headerFingerprint,
           let view = webView, view.url?.absoluteString == url.absoluteString, !view.isLoading {
            return
        }
        do {
            try await performLoad(url: url, referer: referer, headers: headers,
                                  sourceName: sourceName, timeout: timeout)
        } catch WebJSError.processTerminated {
            dropWebView()
            try await performLoad(url: url, referer: referer, headers: headers,
                                  sourceName: sourceName, timeout: timeout)
        }
    }

    /// 执行一段脚本，返回脚本原始结果（`WebContextScript` 的信封字典）。
    func evaluate(script: String, timeout: TimeInterval = 20) async throws -> Any? {
        guard let view = webView else { throw WebJSError.scriptFailed("网页上下文已释放") }
        let limit = max(0.1, timeout)
        let holder = AnyContinuationHolder()
        let timeoutTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: UInt64(limit * 1_000_000_000))
            holder.fail(WebJSError.timeout("脚本执行超时（\(Int(limit))s）"))
        }
        defer { timeoutTask.cancel() }

        do {
            return try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Any?, Error>) in
                    holder.attach(continuation)
                    view.callAsyncJavaScript(script,
                                             arguments: [:],
                                             in: nil,
                                             in: .page,
                                             completionHandler: { result in
                        switch result {
                        case .success(let value):
                            holder.succeed(value is NSNull ? nil : value)
                        case .failure(let error):
                            holder.fail(WebJSError.scriptFailed(error.localizedDescription))
                        }
                    })
                }
            } onCancel: {
                Task { @MainActor in holder.fail(CancellationError()) }
            }
        } catch {
            // 超时或被取消后无法中断页面里已经开始的同步脚本。
            // 清掉复用标记，下一次调用强制重新加载页面，避免在脏上下文上继续执行。
            lastLoadedKey = nil
            lastLoadedHeaderFingerprint = ""
            throw error
        }
    }

    /// 实际加载一次网页并运行页面自身脚本，供验证页、探测页和 `webView` 请求使用。
    ///
    /// 与 `loadIfNeeded` 不同，此入口不会关闭页面 JavaScript，也不会安装规则消息桥。
    /// 页面稳定后返回执行后的 DOM；仍停留在验证页时由调用方决定是否重试或提示用户。
    func loadRenderedPage(urlString: String,
                          referer: String?,
                          headers: [String: String],
                          sourceName: String?,
                          timeout: TimeInterval = 30,
                          settleTimeout: TimeInterval = 8,
                          script: String? = nil) async throws -> WebContextRenderedPage {
        let overallDeadline = Date().addingTimeInterval(
            max(1, timeout) + max(0, settleTimeout))
        return try await loadRenderedPage(urlString: urlString,
                                          referer: referer,
                                          headers: headers,
                                          sourceName: sourceName,
                                          timeout: timeout,
                                          settleTimeout: settleTimeout,
                                          script: script,
                                          allowsReload: true,
                                          overallDeadline: overallDeadline)
    }

    private func loadRenderedPage(urlString: String,
                                  referer: String?,
                                  headers: [String: String],
                                  sourceName: String?,
                                  timeout: TimeInterval,
                                  settleTimeout: TimeInterval,
                                  script: String?,
                                  allowsReload: Bool,
                                  overallDeadline: Date) async throws -> WebContextRenderedPage {
        guard let url = BookSourceNetwork.makeURL(urlString) else {
            throw WebJSError.invalidURL(urlString)
        }
        guard policy.allowsNavigation(to: url) else {
            throw WebJSError.blockedURL(urlString)
        }
        let remainingBudget = overallDeadline.timeIntervalSinceNow
        guard remainingBudget > 0 else {
            throw WebJSError.timeout("页面加载重试预算已耗尽")
        }
        let navigationTimeout = min(max(1, timeout), remainingBudget)

        let view = reusableRenderedWebView()
        var request = URLRequest(url: url)
        request.timeoutInterval = max(0.1, navigationTimeout)
        var merged = BookSourceHTTPHeaderPolicy.merged(base: headers)
        let userAgent = BookSourceHTTPHeaderPolicy.value(named: "User-Agent", in: merged)
            ?? BookSourceNetwork.defaultUserAgent
        BookSourceNetwork.setHeader("User-Agent", value: userAgent, in: &merged)
        view.customUserAgent = userAgent
        if let referer, !referer.isEmpty,
           BookSourceHTTPHeaderPolicy.value(named: "Referer", in: merged) == nil {
            merged["Referer"] = referer
        }
        for (key, value) in BookSourceHTTPHeaderPolicy.sanitizedForRequest(merged) {
            request.setValue(value, forHTTPHeaderField: key)
        }

        var renderPolicy = policy
        renderPolicy.maxURLLength = max(renderPolicy.maxURLLength, 32_768)
        let waiter = SessionNavigationWaiter(policy: renderPolicy,
                                             requestedURL: url,
                                             sourceName: sourceName,
                                             sourceURL: sourceKey)
        view.navigationDelegate = waiter
        view.load(request)

        let timeoutTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds:
                UInt64(max(0.1, navigationTimeout) * 1_000_000_000))
            waiter.fail(WebJSError.timeout(
                "页面加载超时（\(Int(ceil(navigationTimeout)))s）"))
        }
        defer { timeoutTask.cancel() }
        try await waiter.wait()

        let settleWindow = min(max(0.1, min(settleTimeout, max(1, timeout))),
                               max(0, overallDeadline.timeIntervalSinceNow))
        let deadline = Date().addingTimeInterval(settleWindow)
        var latest: WebContextRenderedPage?
        var stableKey = ""
        var stableSamples = 0
        var snapshotFailures = 0
        var lastSnapshotError: Error?

        while true {
            try Task.checkCancellation()
            let deadlinePassed = Date() >= deadline || Date() >= overallDeadline
            if !deadlinePassed, !view.isLoading {
                do {
                    let snapshot = try await renderedSnapshot(
                        in: view, fallbackURL: url, statusCode: waiter.lastResponseStatus)
                    latest = snapshot
                    snapshotFailures = 0
                    let requirement = BookSourceChallengeDetector.browserLoadRequirement(
                        statusCode: waiter.lastResponseStatus,
                        headers: [:],
                        html: snapshot.html,
                        title: snapshot.title,
                        visibleText: snapshot.visibleText,
                        url: snapshot.finalURL.absoluteString)
                    if !requirement.needsBrowser {
                        let key = [
                            snapshot.finalURL.absoluteString,
                            snapshot.title,
                            "\(snapshot.html.count)",
                            snapshot.visibleText
                        ].joined(separator: "\u{1F}")
                        if key == stableKey {
                            stableSamples += 1
                        } else {
                            stableKey = key
                            stableSamples = 0
                        }
                    } else {
                        stableKey = ""
                        stableSamples = 0
                    }
                } catch {
                    snapshotFailures += 1
                    lastSnapshotError = error
                }
            }

            let requirement = latest.map {
                BookSourceChallengeDetector.browserLoadRequirement(
                    statusCode: $0.statusCode,
                    headers: [:],
                    html: $0.html,
                    title: $0.title,
                    visibleText: $0.visibleText,
                    url: $0.finalURL.absoluteString)
            }
            let action = RenderedPageSettlePlanner.action(
                hasSnapshot: latest != nil,
                stableSamples: stableSamples,
                needsBrowser: requirement?.needsBrowser ?? false,
                snapshotFailures: snapshotFailures,
                deadlinePassed: deadlinePassed,
                didReload: !allowsReload)
            switch action {
            case .accept:
                if let latest {
                    return try await applyingScript(script, to: latest, in: view)
                }
            case .finishWithLatest:
                if let latest {
                    return try await applyingScript(script, to: latest, in: view)
                }
            case .reloadFreshPage:
                let remaining = overallDeadline.timeIntervalSinceNow
                guard let retryTimeout = RenderedPageSettlePlanner.retryTimeout(
                    remaining: remaining,
                    configuredTimeout: timeout,
                    didReload: !allowsReload) else {
                    if let lastSnapshotError {
                        throw WebJSError.timeout(
                            "页面脚本未完成加载（\(lastSnapshotError.localizedDescription)）")
                    }
                    throw WebJSError.timeout("页面加载重试预算已耗尽")
                }
                dropRenderedWebView()
                return try await loadRenderedPage(
                    urlString: url.absoluteString,
                    referer: referer,
                    headers: headers,
                    sourceName: sourceName,
                    timeout: retryTimeout,
                    settleTimeout: min(max(0.1, settleTimeout), retryTimeout),
                    script: script,
                    allowsReload: false,
                    overallDeadline: overallDeadline)
            case .fail:
                if let lastSnapshotError {
                    throw WebJSError.timeout(
                        "页面脚本未完成加载（\(lastSnapshotError.localizedDescription)）")
                }
                throw WebJSError.timeout("页面脚本未完成加载")
            case .continueWaiting:
                break
            }
            try await Task.sleep(nanoseconds: 250_000_000)
        }
    }

    private func applyingScript(_ script: String?,
                                to snapshot: WebContextRenderedPage,
                                in view: WKWebView) async throws -> WebContextRenderedPage {
        guard let script = script?.trimmingCharacters(in: .whitespacesAndNewlines),
              !script.isEmpty else {
            return snapshot
        }
        let value = try? await evaluateJavaScript(script, in: view, timeout: 5)
        return WebContextRenderedPage(html: snapshot.html,
                                      finalURL: snapshot.finalURL,
                                      statusCode: snapshot.statusCode,
                                      title: snapshot.title,
                                      visibleText: snapshot.visibleText,
                                      scriptResult: Self.stringValue(value))
    }

    private func renderedSnapshot(in view: WKWebView,
                                  fallbackURL: URL,
                                  statusCode: Int?) async throws -> WebContextRenderedPage {
        let script = """
        (function () {
          try {
            var body = document.body;
            return JSON.stringify({
              title: document.title || '',
              url: (window.location && window.location.href) || '',
              html: document.documentElement
                ? document.documentElement.outerHTML
                : (body ? body.innerHTML : ''),
              visibleText: body && typeof body.innerText === 'string'
                ? body.innerText.slice(0, 4000)
                : ''
            });
          } catch (e) {
            return JSON.stringify({ title: '', url: '', html: '', visibleText: '' });
          }
        })()
        """
        let raw = try await evaluateJavaScript(script, in: view, timeout: 3)
        guard let text = raw as? String,
              let data = text.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw WebJSError.scriptFailed("无法读取网页内容")
        }
        let rawURL = (object["url"] as? String)
            .flatMap { BookSourceNetwork.makeURL($0) }
            ?? view.url
            ?? fallbackURL
        let html = WebContextSecurityPolicy.truncated(object["html"] as? String ?? "")
        return WebContextRenderedPage(
            html: html,
            finalURL: rawURL,
            statusCode: statusCode,
            title: object["title"] as? String ?? "",
            visibleText: object["visibleText"] as? String ?? "",
            scriptResult: nil)
    }

    private func evaluateJavaScript(_ script: String,
                                    in view: WKWebView,
                                    timeout: TimeInterval) async throws -> Any? {
        let holder = AnyContinuationHolder()
        let limit = max(0.1, timeout)
        let timeoutTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: UInt64(limit * 1_000_000_000))
            holder.fail(WebJSError.timeout("页面脚本执行超时（\(Int(limit))s）"))
        }
        defer { timeoutTask.cancel() }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Any?, Error>) in
                holder.attach(continuation)
                view.evaluateJavaScript(script) { value, error in
                    if let error {
                        holder.fail(WebJSError.scriptFailed(error.localizedDescription))
                    } else {
                        holder.succeed(value is NSNull ? nil : value)
                    }
                }
            }
        } onCancel: {
            Task { @MainActor in holder.fail(CancellationError()) }
        }
    }

    private static func stringValue(_ value: Any?) -> String {
        guard let value else { return "" }
        if let string = value as? String { return string }
        if let number = value as? NSNumber { return number.stringValue }
        if JSONSerialization.isValidJSONObject(value),
           let data = try? JSONSerialization.data(withJSONObject: value),
           let text = String(data: data, encoding: .utf8) {
            return text
        }
        return String(describing: value)
    }

    // MARK: - Cookie 存储

    /// 读出 WebView Cookie 存储里的全部 Cookie（是否允许共享由 `WebContextCookieStore` 决定）。
    func snapshotCookies() async -> [WebCookie] {
        let store = dataStore.httpCookieStore
        let cookies: [HTTPCookie] = await withCheckedContinuation { continuation in
            store.getAllCookies { continuation.resume(returning: $0) }
        }
        return cookies.map(WebCookieJar.cookie(from:))
    }

    /// 把 Cookie 灌进 WebView（登录态、书源 header 里拿到的凭证）。
    func applyCookies(_ cookies: [WebCookie]) async {
        guard !cookies.isEmpty else { return }
        let store = dataStore.httpCookieStore
        for cookie in cookies {
            guard let http = WebCookieJar.httpCookie(from: cookie) else { continue }
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                store.setCookie(http) { continuation.resume() }
            }
        }
    }

    /// 创建供用户手动操作的书源浏览器视图。
    ///
    /// 与隐藏规则上下文共享同一个 `WKWebsiteDataStore`，所以 Cookie、localStorage 与
    /// 站点存储天然属于同一书源；页面启用 JavaScript，但不安装内部消息桥。
    func makeBrowserWebView(for source: BookSource) -> WKWebView {
        let headers = BookSourceService.shared.resolvedHeadersCached(for: source)
        let userAgent = BookSourceHTTPHeaderPolicy.value(named: "User-Agent", in: headers)
            ?? BookSourceNetwork.defaultUserAgent
        if let browserWebView {
            browserWebView.customUserAgent = userAgent
            return browserWebView
        }

        let config = WKWebViewConfiguration()
        config.websiteDataStore = dataStore
        let preferences = WKWebpagePreferences()
        preferences.allowsContentJavaScript = true
        config.defaultWebpagePreferences = preferences
        config.preferences.javaScriptCanOpenWindowsAutomatically = true
        #if os(iOS)
        config.allowsInlineMediaPlayback = true
        #endif

        let view = WKWebView(frame: .zero, configuration: config)
        view.customUserAgent = userAgent
        view.allowsBackForwardNavigationGestures = true
        browserWebView = view
        return view
    }

    /// 关闭人工浏览器视图，保留本会话的数据存储与书源 Cookie。
    func detachBrowserWebView() {
        browserWebView?.stopLoading()
        browserWebView?.navigationDelegate = nil
        browserWebView?.uiDelegate = nil
        browserWebView = nil
    }

    // MARK: - 生命周期

    /// 空闲回收：闲置一段时间后释放 WebView，并通知池摘掉本会话。
    func scheduleIdleTeardown(after interval: TimeInterval) {
        cancelIdleTeardown()
        idleTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(max(1, interval) * 1_000_000_000))
            guard !Task.isCancelled, let self else { return }
            guard self.isIdle else {
                // 有请求正在跑：推迟一轮，避免把正在用的上下文拆掉。
                self.scheduleIdleTeardown(after: interval)
                return
            }
            self.tearDown()
            self.onIdleRelease?()
        }
    }

    func cancelIdleTeardown() {
        idleTask?.cancel()
        idleTask = nil
    }

    /// 释放 WebView。书源 Cookie 已由 `BookSourceCookieStore` 按 scope 持久化，不会因释放而丢失。
    ///
    /// 释放后唤醒所有排队者：它们会拿到「上下文已释放」并立即返回，
    /// 而不是永远卡在互斥队列里。
    func tearDown() {
        cancelIdleTeardown()
        closed = true
        dropWebView()
        dropRenderedWebView()
        detachBrowserWebView()
        while !waiters.isEmpty {
            waiters.removeFirst().resume(throwing: WebJSError.scriptFailed("网页上下文已释放，请重试"))
        }
    }

    // MARK: - 内部

    private func dropWebView() {
        if let view = webView {
            view.stopLoading()
            view.navigationDelegate = nil
            view.configuration.userContentController
                .removeScriptMessageHandler(forName: WebJavaScriptBridge.handlerName)
        }
        webView = nil
        bridge = nil
        lastLoadedKey = nil
        lastLoadedHeaderFingerprint = ""
    }

    private func dropRenderedWebView() {
        renderedWebView?.stopLoading()
        renderedWebView?.navigationDelegate = nil
        renderedWebView = nil
    }

    private func reusableWebView() -> WKWebView {
        if let webView { return webView }
        let config = WKWebViewConfiguration()
        // 每个 WebContext 使用独立的临时数据存储，页面 DOM 与 Cookie 不会跨书源共享。
        // 需要持久化的登录态由 BookSourceCookieStore 按书源 scope 保存，并在加载前显式灌入。
        config.websiteDataStore = dataStore
        // 关闭页面自身的脚本执行。
        //
        // 章节页常塞满广告 / 埋点脚本（含长轮询与重排循环），在 WKWebView 里跑完
        // 会长时间占住 JS 线程，导致随后的脚本执行迟迟不返回（表现为「取正文一直转圈」）。
        // 书源规则只需要 DOM / location / document.cookie / 同步 XHR 这些原生能力。
        let preferences = WKWebpagePreferences()
        preferences.allowsContentJavaScript = false
        config.defaultWebpagePreferences = preferences
        // 不允许页面通过 file:// 读取本地文件（默认即关闭，这里显式声明边界）。
        config.preferences.javaScriptCanOpenWindowsAutomatically = false

        let handler = WebJavaScriptBridge()
        handler.perform = { [weak self] request in
            guard let self else { return .failed }
            guard let perform = await self.bridgePerform else { return .failed }
            return await perform(request)
        }
        config.userContentController.addScriptMessageHandler(handler,
                                                             contentWorld: .page,
                                                             name: WebJavaScriptBridge.handlerName)
        bridge = handler

        let view = WKWebView(frame: CGRect(x: 0, y: 0, width: 390, height: 844),
                             configuration: config)
        view.customUserAgent = BookSourceNetwork.defaultUserAgent
        view.isHidden = true
        webView = view
        return view
    }

    /// 专用于验证页 / 动态页的隐藏 WebView。
    ///
    /// 与规则上下文共用同一书源数据存储，但允许页面自身的 JavaScript 执行；
    /// 不安装内部消息桥，避免页面脚本接触规则桥接能力。
    private func reusableRenderedWebView() -> WKWebView {
        if let renderedWebView { return renderedWebView }
        let config = WKWebViewConfiguration()
        config.websiteDataStore = dataStore
        let preferences = WKWebpagePreferences()
        preferences.allowsContentJavaScript = true
        config.defaultWebpagePreferences = preferences
        config.preferences.javaScriptCanOpenWindowsAutomatically = false

        let view = WKWebView(frame: CGRect(x: 0, y: 0, width: 390, height: 844),
                             configuration: config)
        view.customUserAgent = BookSourceNetwork.defaultUserAgent
        view.isHidden = true
        renderedWebView = view
        return view
    }

    private func performLoad(url: URL,
                             referer: String?,
                             headers: [String: String],
                             sourceName: String?,
                             timeout: TimeInterval) async throws {
        let view = reusableWebView()
        var request = URLRequest(url: url)
        request.timeoutInterval = timeout
        var merged = BookSourceHTTPHeaderPolicy.merged(base: headers)
        let userAgent = BookSourceHTTPHeaderPolicy.value(named: "User-Agent", in: merged)
            ?? BookSourceNetwork.defaultUserAgent
        BookSourceNetwork.setHeader("User-Agent", value: userAgent, in: &merged)
        view.customUserAgent = userAgent
        if let referer, !referer.isEmpty,
           BookSourceHTTPHeaderPolicy.value(named: "Referer", in: merged) == nil {
            merged["Referer"] = referer
        }
        for (key, value) in BookSourceHTTPHeaderPolicy.sanitizedForRequest(merged) {
            request.setValue(value, forHTTPHeaderField: key)
        }

        let waiter = SessionNavigationWaiter(policy: policy,
                                             requestedURL: url,
                                             sourceName: sourceName,
                                             sourceURL: sourceKey)
        view.navigationDelegate = waiter
        view.load(request)

        // 超时用独立计时器触发失败，避免与 WebKit 回调互相等待。
        let timeoutTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: UInt64(max(0.1, timeout) * 1_000_000_000))
            waiter.fail(WebJSError.timeout("页面加载超时（\(Int(timeout))s）"))
        }
        defer { timeoutTask.cancel() }
        do {
            try await waiter.wait()
            lastLoadedKey = WebContextPage.reuseKey(url.absoluteString)
            lastLoadedHeaderFingerprint = Self.headerFingerprint(headers)
            lastUsedAt = Date()
        } catch {
            view.stopLoading()
            view.navigationDelegate = nil
            lastLoadedKey = nil
            lastLoadedHeaderFingerprint = ""
            throw error
        }
    }

    private static func headerFingerprint(_ headers: [String: String]) -> String {
        let canonical = headers
            .map { ($0.key.lowercased(), $0.value) }
            .sorted { $0.0 < $1.0 }
            .map { "\($0.0)=\($0.1)" }
            .joined(separator: "\n")
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in canonical.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x100000001b3
        }
        return String(hash, radix: 16)
    }
}

/// 可被取消的独占锁等待者。续体只会被恢复一次。
@MainActor
private final class WebContextWaiter {
    private var continuation: CheckedContinuation<Void, Error>?
    private var finished = false

    func attach(_ continuation: CheckedContinuation<Void, Error>) {
        if finished {
            continuation.resume(throwing: CancellationError())
            return
        }
        self.continuation = continuation
    }

    func resume() {
        guard !finished else { return }
        finished = true
        let continuation = continuation
        self.continuation = nil
        continuation?.resume()
    }

    func resume(throwing error: Error) {
        guard !finished else { return }
        finished = true
        let continuation = continuation
        self.continuation = nil
        continuation?.resume(throwing: error)
    }
}

/// 单次 await 的续体持有器：保证只 resume 一次（回调与超时竞争）。
@MainActor
private final class AnyContinuationHolder {
    private var continuation: CheckedContinuation<Any?, Error>?
    private var finished = false

    func attach(_ continuation: CheckedContinuation<Any?, Error>) {
        if finished {
            continuation.resume(throwing: WebJSError.scriptFailed("已结束"))
            return
        }
        self.continuation = continuation
    }

    func succeed(_ value: Any?) {
        guard !finished else { return }
        finished = true
        continuation?.resume(returning: value)
        continuation = nil
    }

    func fail(_ error: Error) {
        guard !finished else { return }
        finished = true
        continuation?.resume(throwing: error)
        continuation = nil
    }
}

/// 页面导航策略与完成等待。
///
/// 安全边界在这里生效：主框架只允许 http(s)、且默认拒绝内网地址；
/// 站内的第三方子资源不受影响（否则页面会加载不全）。
@MainActor
private final class SessionNavigationWaiter: NSObject, WKNavigationDelegate {
    private let policy: WebContextSecurityPolicy
    private let requestedURL: URL
    private let sourceName: String?
    private let sourceURL: String?
    private let startedAt = Date()
    private let logger = Logger(subsystem: "com.swiftread.app", category: "BookSourceWebContext")
    private var continuation: CheckedContinuation<Void, Error>?
    private var finished = false
    private var result: Result<Void, Error>?
    private var responseStatus: Int?
    private var redirectedURL: String?

    var lastResponseStatus: Int? { responseStatus }

    init(policy: WebContextSecurityPolicy,
         requestedURL: URL,
         sourceName: String?,
         sourceURL: String?) {
        self.policy = policy
        self.requestedURL = requestedURL
        self.sourceName = sourceName
        self.sourceURL = sourceURL
    }

    func wait() async throws {
        if let result { return try result.get() }
        try await withCheckedThrowingContinuation { continuation in
            if let result = self.result {
                continuation.resume(with: result)
                return
            }
            self.continuation = continuation
        }
    }

    func fail(_ error: Error) { complete(.failure(error)) }

    private func complete(_ result: Result<Void, Error>) {
        guard !finished else { return }
        finished = true
        self.result = result
        let pending = continuation
        continuation = nil
        switch result {
        case .success: pending?.resume()
        case .failure(let error): pending?.resume(throwing: error)
        }
    }

    func webView(_ webView: WKWebView,
                 decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard let url = navigationAction.request.url else {
            decisionHandler(.cancel)
            complete(.failure(WebJSError.invalidURL("空地址")))
            return
        }
        // 只校验主框架导航：iframe / 图片 / 脚本等子资源保持默认策略，否则页面会残缺。
        if navigationAction.targetFrame?.isMainFrame ?? true {
            if url.absoluteString != requestedURL.absoluteString,
               redirectedURL == nil {
                redirectedURL = url.absoluteString
            }
            guard policy.allowsNavigation(to: url) else {
                decisionHandler(.cancel)
                complete(.failure(WebJSError.blockedURL(url.absoluteString)))
                return
            }
            if let currentURL = webView.url, !BookSourceRedirectPolicy.sameOrigin(currentURL, url) {
                let original = navigationAction.request.allHTTPHeaderFields ?? [:]
                let sanitized = BookSourceRedirectPolicy.sanitizedHeaders(
                    original, from: currentURL, to: url)
                if sanitized != original {
                    // 跨域跳转不把书源 Cookie / Authorization 带到第三方域名。
                    // 取消当前导航后以净化后的请求重新加载，避免把敏感头交给网页进程。
                    decisionHandler(.cancel)
                    var request = navigationAction.request
                    BookSourceHTTPHeaderPolicy.apply(sanitized, to: &request)
                    webView.load(request)
                    return
                }
            }
        }
        decisionHandler(.allow)
    }

    func webView(_ webView: WKWebView,
                 decidePolicyFor navigationResponse: WKNavigationResponse,
                 decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
        if navigationResponse.isForMainFrame,
           let http = navigationResponse.response as? HTTPURLResponse {
            responseStatus = http.statusCode
        }
        decisionHandler(.allow)
    }

    func webView(_ webView: WKWebView,
                 didReceiveServerRedirectForProvisionalNavigation navigation: WKNavigation!) {
        redirectedURL = webView.url?.absoluteString ?? redirectedURL
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        complete(.success(()))
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        completeNavigationFailure(error, webView: webView, phase: "didFail")
    }

    func webView(_ webView: WKWebView,
                 didFailProvisionalNavigation navigation: WKNavigation!,
                 withError error: Error) {
        // -999 是「被新导航取消」，属于正常替换，不当失败。
        let ns = error as NSError
        if ns.code == NSURLErrorCancelled { return }
        completeNavigationFailure(error, webView: webView,
                                  phase: "didFailProvisionalNavigation")
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        complete(.failure(WebJSError.processTerminated))
    }

    private func completeNavigationFailure(_ error: Error,
                                           webView: WKWebView,
                                           phase: String) {
        let diagnostic = BookSourceNetworkErrorMapper.diagnostic(
            for: error,
            sourceName: sourceName,
            sourceURL: sourceURL,
            requestURL: requestedURL.absoluteString,
            method: "GET",
            channel: .webView,
            durationMs: max(0, Int(Date().timeIntervalSince(startedAt) * 1000)),
            httpStatus: responseStatus,
            finalURL: webView.url?.absoluteString,
            navigationPhase: phase,
            navigationResponseStatus: responseStatus,
            redirectedURL: redirectedURL)
        logger.error("[BookSourceRequest] \(diagnostic.logSummary, privacy: .public)")
        let ns = error as NSError
        complete(.failure(WebJSError.navigationFailed(
            "\(ns.localizedDescription)（\(ns.domain) \(ns.code)）")))
    }
}

enum WebJSError: LocalizedError {
    case invalidURL(String)
    case blockedURL(String)
    case navigationFailed(String)
    case scriptFailed(String)
    case timeout(String)
    /// 内容进程被系统回收（可重建重试）。
    case processTerminated

    var errorDescription: String? {
        switch self {
        case .invalidURL(let url): return "网页上下文地址无效：\(url)"
        case .blockedURL(let url): return "网页上下文拒绝访问该地址：\(url)"
        case .navigationFailed(let message): return "网页加载失败：\(message)"
        case .scriptFailed(let message): return "网页脚本执行失败：\(message)"
        case .timeout(let message): return message
        case .processTerminated: return "网页内容进程已终止"
        }
    }
}
#endif
