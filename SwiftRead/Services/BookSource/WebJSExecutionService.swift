#if canImport(WebKit)
import Foundation
import WebKit

/// 网页上下文 JavaScript 执行服务（阅读 3.0 / 阅读 Max 的 `@webjs:` 规则）。
///
/// 与 `LegadoJavaScriptEngine` 的分工必须分清：
/// - `LegadoJavaScriptEngine`：纯 JS 计算（JSContext，无 DOM / location / cookie），
///   处理 `@js:` / `<js>` 规则。
/// - 本服务：需要真实网页上下文的规则（`document` / `location` / `XMLHttpRequest` /
///   `document.cookie`），用于「先加载章节页、在页面里取凭证再请求正文」这类书源。
///
/// 只在规则确实是 `@webjs:` 时才创建 WebView；普通书源零开销。
/// WKWebView 的一切操作都在主线程（本类整体 `@MainActor`），网络等待交给 WKWebView 自己，
/// 不在主线程做同步网络请求。
@MainActor
final class WebJSExecutionService {
    static let shared = WebJSExecutionService()

    /// 页面加载上限。书源 respondTime 常见 60~180 秒，这里取适中值。
    private let navigationTimeout: TimeInterval = 30
    /// 单次脚本执行上限。
    private let scriptTimeout: TimeInterval = 20

    private var webView: WKWebView?
    private var navigationWaiter: NavigationWaiter?
    private var lastLoadedURL: String?

    private static let mobileUserAgent =
        "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 "
        + "(KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1"

    private init() {}

    /// 在 `pageURL` 的网页上下文里执行 `code`，返回脚本结果。
    ///
    /// - 脚本里可用 `location` / `document` / `XMLHttpRequest` / `fetch` 等浏览器 API。
    /// - 返回值为脚本最后表达式的字符串形式（与阅读的 `result` 语义一致：
    ///   书源脚本通常直接 `return ...` 或把结果赋给 `result`，这里两种都兜住）。
    func run(code: String,
             pageURL: String,
             referer: String? = nil,
             timeout: TimeInterval? = nil) async throws -> String {
        guard !code.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return "" }
        let view = reusableWebView()
        try await load(view, urlString: pageURL, referer: referer,
                       timeout: timeout ?? navigationTimeout)
        try Task.checkCancellation()
        return try await evaluate(view, code: code, timeout: timeout ?? scriptTimeout)
    }

    /// 释放 WebView（App 进入后台或需要回收内存时调用）。
    func tearDown() {
        webView?.stopLoading()
        webView?.navigationDelegate = nil
        webView = nil
        navigationWaiter = nil
        lastLoadedURL = nil
    }

    // MARK: - WebView 生命周期

    private func reusableWebView() -> WKWebView {
        if let webView { return webView }
        let config = WKWebViewConfiguration()
        // 默认持久化 Cookie 存储：书源的阅读凭证就存在 Cookie 里，
        // 后续章节与下次启动都能直接复用，不必每章重新换证。
        config.websiteDataStore = .default()
        // 关闭页面自身的脚本执行。
        //
        // 书海阁等站点的章节页塞满了广告 / 埋点脚本（含长轮询与重排循环），
        // 在 WKWebView 里跑完会长时间占住 JS 线程，导致随后的 evaluateJavaScript
        // 迟迟不返回（表现为「取正文一直转圈」）。书源规则只需要
        // `location` / `document.cookie` / `XMLHttpRequest` 这些原生 API，
        // 不需要站点脚本；关掉后页面 4 秒内就绪，脚本执行与同步 XHR 均正常。
        let preferences = WKWebpagePreferences()
        preferences.allowsContentJavaScript = false
        config.defaultWebpagePreferences = preferences
        let view = WKWebView(frame: CGRect(x: 0, y: 0, width: 390, height: 844),
                             configuration: config)
        view.customUserAgent = Self.mobileUserAgent
        view.isHidden = true
        webView = view
        return view
    }

    private func load(_ view: WKWebView,
                      urlString: String,
                      referer: String?,
                      timeout: TimeInterval) async throws {
        guard let url = URL(string: urlString), url.scheme != nil else {
            throw WebJSError.invalidURL(urlString)
        }
        // 同一页面已在上下文里（连续章节常复用同页）时不重复加载。
        if lastLoadedURL == urlString, view.url?.absoluteString == urlString, !view.isLoading {
            return
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = timeout
        request.setValue(Self.mobileUserAgent, forHTTPHeaderField: "User-Agent")
        if let referer, !referer.isEmpty {
            request.setValue(referer, forHTTPHeaderField: "Referer")
        }

        let waiter = NavigationWaiter()
        navigationWaiter = waiter
        view.navigationDelegate = waiter
        view.load(request)

        // 超时用独立计时器触发 waiter 失败，避免 TaskGroup 与 WKWebView 回调互相等待。
        let timeoutTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
            waiter.fail(WebJSError.timeout("页面加载超时（\(Int(timeout))s）"))
        }
        defer { timeoutTask.cancel() }
        try await waiter.wait()
        lastLoadedURL = urlString
    }

    private func evaluate(_ view: WKWebView, code: String, timeout: TimeInterval) async throws -> String {
        let holder = ContinuationHolder()
        let timeoutTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
            holder.fail(WebJSError.timeout("脚本执行超时（\(Int(timeout))s）"))
        }
        defer { timeoutTask.cancel() }
        return try await withCheckedThrowingContinuation { continuation in
            holder.attach(continuation)
            view.evaluateJavaScript(code) { result, error in
                if let error {
                    holder.fail(WebJSError.scriptFailed(error.localizedDescription))
                } else if let text = result as? String {
                    holder.succeed(text)
                } else if let result, !(result is NSNull) {
                    holder.succeed("\(result)")
                } else {
                    holder.succeed("")
                }
            }
        }
    }

    /// 单次 await 的续体持有器：保证只 resume 一次（回调与超时竞争）。
    @MainActor
    private final class ContinuationHolder {
        private var continuation: CheckedContinuation<String, Error>?
        private var finished = false

        func attach(_ continuation: CheckedContinuation<String, Error>) {
            if finished {
                continuation.resume(throwing: WebJSError.scriptFailed("已结束"))
                return
            }
            self.continuation = continuation
        }

        func succeed(_ value: String) {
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

    /// 页面导航等待器：把 WKNavigationDelegate 回调转成一次 await。
    @MainActor
    private final class NavigationWaiter: NSObject, WKNavigationDelegate {
        private var continuation: CheckedContinuation<Void, Error>?
        private var finished = false

        func wait() async throws {
            if finished { return }
            try await withCheckedThrowingContinuation { continuation in
                self.continuation = continuation
            }
        }

        func fail(_ error: Error) { complete(.failure(error)) }

        private func complete(_ result: Result<Void, Error>) {
            guard !finished else { return }
            finished = true
            let pending = continuation
            continuation = nil
            switch result {
            case .success: pending?.resume()
            case .failure(let error): pending?.resume(throwing: error)
            }
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            complete(.success(()))
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            complete(.failure(WebJSError.navigationFailed(error.localizedDescription)))
        }

        func webView(_ webView: WKWebView,
                     didFailProvisionalNavigation navigation: WKNavigation!,
                     withError error: Error) {
            // -999 是「被新导航取消」，属于正常替换，不当失败。
            let ns = error as NSError
            if ns.code == NSURLErrorCancelled { return }
            complete(.failure(WebJSError.navigationFailed(error.localizedDescription)))
        }
    }
}

enum WebJSError: LocalizedError {
    case invalidURL(String)
    case navigationFailed(String)
    case scriptFailed(String)
    case timeout(String)

    var errorDescription: String? {
        switch self {
        case .invalidURL(let url): return "网页上下文地址无效：\(url)"
        case .navigationFailed(let message): return "网页加载失败：\(message)"
        case .scriptFailed(let message): return "网页脚本执行失败：\(message)"
        case .timeout(let message): return message
        }
    }
}
#endif
