import SwiftUI
import WebKit
import Combine
import os

enum SourceBrowserStatus: Equatable {
    case loading
    case verifyingWebsite
    case waitingForUserAction
    case loaded
    case verificationUnconfirmed
    case synced
    case failed(String)

    var title: String {
        switch self {
        case .loading: return "正在加载"
        case .verifyingWebsite: return "正在进行网站验证"
        case .waitingForUserAction: return "等待用户操作"
        case .loaded: return "页面加载完成"
        case .verificationUnconfirmed: return "验证状态待确认"
        case .synced: return "浏览器会话已同步，请尝试重新请求"
        case .failed(let message): return message.isEmpty ? "加载失败" : "加载失败：\(message)"
        }
    }
}

@MainActor
final class SourceBrowserViewModel: NSObject, ObservableObject {
    let source: BookSource

    @Published private(set) var status: SourceBrowserStatus = .loading
    @Published private(set) var progress: Double = 0
    @Published private(set) var domain = ""
    @Published private(set) var canGoBack = false
    @Published private(set) var canGoForward = false
    @Published private(set) var webView: WKWebView?
    @Published private(set) var diagnosticNotice: String?

    private let logger = Logger(subsystem: "com.swiftread.app", category: "SourceBrowser")
    private var context: SourceBrowserContext?
    private let preferredStartURL: URL?
    private var observations: [NSKeyValueObservation] = []
    private var started = false
    private var closing = false
    private var closed = false
    private var navigationGeneration = 0
    private var activeMainNavigation: WKNavigation?
    private var pendingMainURL: URL?
    private var observedMainURL: URL?
    private var loadStartedAt: Date?
    private var lastProgressBucket = -1
    private var challengeObserved = false
    private var challengeMonitorTask: Task<Void, Never>?
    /// 用户主框架实际打开过的源站域名（包括重定向后的域名）。
    /// 只用于本页 Cookie 对账，不扩大到第三方子资源。
    private var navigationHosts: Set<String> = []

    init(source: BookSource, startURL: URL? = nil) {
        self.source = source
        self.preferredStartURL = startURL
        super.init()
    }

    func start() async {
        guard !started, !closed else { return }
        started = true
        guard let context = await WebContextService.shared.openSourceBrowser(
            source: source,
            startURL: preferredStartURL
        ) else {
            status = .failed("无法确定源站地址")
            return
        }
        guard !closed else {
            WebContextService.shared.closeSourceBrowser(context)
            return
        }
        self.context = context
        domain = context.startURL.host ?? ""
        recordHost(context.startURL)
        logger.info("[SourceBrowser] start url=\(SourceBrowserURLDiagnostics.safeURL(context.startURL), privacy: .public)")

        let view = context.session.makeBrowserWebView(for: source)
        view.navigationDelegate = self
        view.uiDelegate = self
        webView = view
        observe(view)
        loadInitialURL()
    }

    func reload() {
        guard let view = webView else { return }
        if view.url == nil {
            loadInitialURL()
        } else {
            beginMainNavigation(url: view.url, status: .loading)
            activeMainNavigation = view.reload()
            logger.info("[SourceBrowser] reload url=\(SourceBrowserURLDiagnostics.safeURL(view.url), privacy: .public)")
        }
    }

    func loadHome() {
        guard let context else { return }
        let homeURL = SourceBrowserTarget.startURL(for: source) ?? context.startURL
        load(homeURL, label: "home")
    }

    private func loadInitialURL() {
        guard let context else { return }
        load(context.startURL, label: "start")
    }

    private func load(_ url: URL, label: String) {
        guard let webView else { return }
        beginMainNavigation(url: url, status: .loading)
        let request = URLRequest(url: url,
                                 cachePolicy: .reloadIgnoringLocalCacheData,
                                 timeoutInterval: 60)
        activeMainNavigation = webView.load(request)
        logger.info("[SourceBrowser] load\(label.capitalized) url=\(SourceBrowserURLDiagnostics.safeURL(url), privacy: .public)")
    }

    func goBack() {
        guard let view = webView, view.canGoBack else { return }
        beginMainNavigation(url: view.url, status: .loading)
        activeMainNavigation = view.goBack()
    }

    func goForward() {
        guard let view = webView, view.canGoForward else { return }
        beginMainNavigation(url: view.url, status: .loading)
        activeMainNavigation = view.goForward()
    }

    @discardableResult
    func completeVerification() async -> Bool {
        guard !closed else { return false }
        challengeMonitorTask?.cancel()
        let stillChallenge = await detectChallengeState() != .none
        logger.info("[SourceBrowser] completeVerification stillChallenge=\(stillChallenge, privacy: .public)")
        await syncCookies()
        guard !closed else { return false }
        let pageFailed: Bool
        if case .failed = status {
            pageFailed = true
        } else {
            pageFailed = false
        }
        status = .synced
        diagnosticNotice = stillChallenge ? "当前仍停留在验证页" : nil
        return !stillChallenge && !pageFailed
    }

    func close() async {
        guard !closed, !closing else { return }
        closing = true
        challengeMonitorTask?.cancel()
        challengeMonitorTask = nil
        await syncCookies()
        guard !closed else { return }
        closed = true
        observations.removeAll()
        webView?.navigationDelegate = nil
        webView?.uiDelegate = nil
        webView = nil
        if let context {
            WebContextService.shared.closeSourceBrowser(context)
            self.context = nil
        }
        closing = false
    }

    private func syncCookies() async {
        guard let context else { return }
        let cookies = await context.session.snapshotCookies()
        let accepted = WebContextCookieStore.reconcileBrowser(
            cookies,
            source: source,
            store: BookSourceCookieStore.shared,
            additionalHosts: navigationHosts)
        logger.info("[SourceBrowser] cookies snapshot=\(cookies.count) accepted=\(accepted)")
    }

    private func recordHost(_ url: URL?) {
        guard let host = url?.host?.lowercased(), !host.isEmpty else { return }
        navigationHosts.insert(host)
    }

    private func observe(_ view: WKWebView) {
        observations = [
            view.observe(\.estimatedProgress, options: [.new]) { [weak self] view, _ in
                let value = view.estimatedProgress
                Task { @MainActor in self?.updateProgress(value) }
            },
            view.observe(\.canGoBack, options: [.new]) { [weak self] view, _ in
                let value = view.canGoBack
                Task { @MainActor in self?.canGoBack = value }
            },
            view.observe(\.canGoForward, options: [.new]) { [weak self] view, _ in
                let value = view.canGoForward
                Task { @MainActor in self?.canGoForward = value }
            },
            view.observe(\.url, options: [.new]) { [weak self] view, _ in
                let host = view.url?.host ?? ""
                Task { @MainActor in self?.domain = host }
            }
        ]
    }

    private func pageDidFinish(generation: Int) async {
        await syncCookies()
        guard !closed, generation == navigationGeneration else { return }
        let challenge = await detectChallengeState()
        guard !closed, generation == navigationGeneration else { return }
        switch challenge {
        case .none:
            status = challengeObserved ? .verificationUnconfirmed : .loaded
        case .verifying:
            challengeObserved = true
            status = .verifyingWebsite
            startChallengeMonitor(generation: generation)
        case .waitingForUser:
            challengeObserved = true
            status = .waitingForUserAction
            startChallengeMonitor(generation: generation)
        }
    }

    private func detectChallengeState() async -> SourceBrowserChallengeState {
        guard let view = webView else { return .none }
        let url = view.url?.absoluteString
        let script = """
        JSON.stringify({
          title: document.title || '',
          body: ((document.body && document.body.innerText) || '').slice(0, 4000)
        })
        """
        let value = try? await view.evaluateJavaScript(script)
        guard let raw = value as? String,
              let data = raw.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return SourceBrowserChallengeDetector.challengeState(url: url, title: nil, body: nil)
        }
        return SourceBrowserChallengeDetector.challengeState(
            url: url,
            title: object["title"] as? String,
            body: object["body"] as? String)
    }

    private func startChallengeMonitor(generation: Int) {
        challengeMonitorTask?.cancel()
        let startedAt = Date()
        challengeMonitorTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard !Task.isCancelled, let self, !self.closed,
                      generation == self.navigationGeneration else { return }
                let state = await self.detectChallengeState()
                guard !Task.isCancelled, generation == self.navigationGeneration else { return }
                switch state {
                case .none:
                    self.status = .verificationUnconfirmed
                    return
                case .waitingForUser:
                    if self.status != .synced {
                        self.status = .waitingForUserAction
                    }
                case .verifying:
                    if Date().timeIntervalSince(startedAt) >= 2.5,
                       self.status != .synced {
                        self.status = .waitingForUserAction
                    }
                }
            }
        }
    }

    private func beginMainNavigation(url: URL?, status nextStatus: SourceBrowserStatus) {
        navigationGeneration += 1
        challengeMonitorTask?.cancel()
        challengeMonitorTask = nil
        activeMainNavigation = nil
        pendingMainURL = url
        observedMainURL = url
        loadStartedAt = Date()
        lastProgressBucket = -1
        progress = 0
        diagnosticNotice = nil
        status = nextStatus
    }

    private func updateProgress(_ value: Double) {
        progress = value
        let bucket = max(0, min(4, Int((value * 4).rounded(.down))))
        guard bucket != lastProgressBucket else { return }
        lastProgressBucket = bucket
        logger.info("[SourceBrowser] progress=\(bucket * 25, privacy: .public)% url=\(SourceBrowserURLDiagnostics.safeURL(self.webView?.url), privacy: .public)")
    }

    @discardableResult
    private func presentAlert(title: String?,
                              message: String,
                              actions: [UIAlertAction]) -> Bool {
        guard let presenter = topViewController() else { return false }
        let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
        actions.forEach(alert.addAction)
        presenter.present(alert, animated: true)
        return true
    }

    private func topViewController() -> UIViewController? {
        let window = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap { $0.windows }
            .first { $0.isKeyWindow }
        var controller = window?.rootViewController
        while let presented = controller?.presentedViewController {
            controller = presented
        }
        return controller
    }
}

extension SourceBrowserViewModel: WKNavigationDelegate {
    func webView(_ webView: WKWebView,
                 decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard let url = navigationAction.request.url else {
            logger.info("[SourceBrowser] nav decision url=- frame=\(self.frameKind(for: navigationAction).rawValue, privacy: .public) allowed=false reason=invalidURL")
            decisionHandler(.cancel)
            if frameKind(for: navigationAction) == .main {
                status = .failed("无效地址")
            }
            return
        }
        let frame = frameKind(for: navigationAction)
        let decision = SourceBrowserNavigationPolicy.decision(for: url, frame: frame)
        logger.info("[SourceBrowser] nav decision from=\(SourceBrowserURLDiagnostics.safeURL(webView.url), privacy: .public) to=\(SourceBrowserURLDiagnostics.safeURL(url), privacy: .public) frame=\(frame.rawValue, privacy: .public) type=\(self.navigationTypeName(navigationAction.navigationType), privacy: .public) allowed=\(decision.isAllowed, privacy: .public) reason=\(decision.reason, privacy: .public)")
        guard decision.isAllowed else {
            decisionHandler(.cancel)
            switch frame {
            case .main:
                switch decision {
                case .unsupportedScheme:
                    if navigationAction.navigationType == .linkActivated {
                        presentExternalLinkNotice()
                    } else {
                        diagnosticNotice = "已忽略外部链接"
                    }
                case .blockedLocalFile, .blockedPrivateHost, .invalidURL:
                    if let message = decision.userMessage {
                        status = .failed(message)
                        diagnosticNotice = nil
                    }
                case .allow:
                    break
                }
            case .subframe:
                diagnosticNotice = "部分框架无法加载，页面仍可使用"
            case .newWindow:
                if navigationAction.navigationType == .linkActivated,
                   case .unsupportedScheme = decision {
                    presentExternalLinkNotice()
                }
            }
            return
        }
        if frame == .main {
            recordHost(url)
            pendingMainURL = url
        }
        decisionHandler(.allow)
    }

    func webView(_ webView: WKWebView,
                 decidePolicyFor navigationResponse: WKNavigationResponse,
                 decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
        let statusCode = (navigationResponse.response as? HTTPURLResponse)?.statusCode
        logger.info("[SourceBrowser] response url=\(SourceBrowserURLDiagnostics.safeURL(navigationResponse.response.url), privacy: .public) main=\(navigationResponse.isForMainFrame, privacy: .public) status=\(statusCode ?? -1, privacy: .public) mime=\(navigationResponse.response.mimeType ?? "-", privacy: .public)")
        decisionHandler(.allow)
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        navigationGeneration += 1
        challengeMonitorTask?.cancel()
        activeMainNavigation = navigation
        observedMainURL = pendingMainURL ?? webView.url
        let url = observedMainURL ?? webView.url
        pendingMainURL = nil
        recordHost(url)
        loadStartedAt = Date()
        lastProgressBucket = -1
        progress = 0
        diagnosticNotice = nil
        status = .loading
        logger.info("[SourceBrowser] nav start url=\(SourceBrowserURLDiagnostics.safeURL(url), privacy: .public)")
    }

    func webView(_ webView: WKWebView,
                 didReceiveServerRedirectForProvisionalNavigation navigation: WKNavigation!) {
        let from = observedMainURL ?? webView.url
        let to = webView.url
        observedMainURL = to
        recordHost(to)
        logger.info("[SourceBrowser] server redirect from=\(SourceBrowserURLDiagnostics.safeURL(from), privacy: .public) to=\(SourceBrowserURLDiagnostics.safeURL(to), privacy: .public)")
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        guard activeMainNavigation == nil || navigation === activeMainNavigation else { return }
        logger.info("[SourceBrowser] commit url=\(SourceBrowserURLDiagnostics.safeURL(webView.url), privacy: .public)")
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        if let activeMainNavigation, navigation !== activeMainNavigation {
            logger.debug("[SourceBrowser] ignore subframe finish url=\(SourceBrowserURLDiagnostics.safeURL(webView.url), privacy: .public)")
            return
        }
        activeMainNavigation = nil
        let from = observedMainURL
        let finalURL = webView.url
        if let from, let finalURL,
           SourceBrowserURLDiagnostics.safeURL(from) != SourceBrowserURLDiagnostics.safeURL(finalURL) {
            logger.info("[SourceBrowser] client redirect from=\(SourceBrowserURLDiagnostics.safeURL(from), privacy: .public) to=\(SourceBrowserURLDiagnostics.safeURL(finalURL), privacy: .public)")
        }
        observedMainURL = finalURL
        domain = finalURL?.host ?? domain
        recordHost(finalURL)
        updateProgress(1)
        canGoBack = webView.canGoBack
        canGoForward = webView.canGoForward
        let elapsed = loadStartedAt.map { Int(Date().timeIntervalSince($0) * 1000) } ?? 0
        logger.info("[SourceBrowser] nav finish url=\(SourceBrowserURLDiagnostics.safeURL(finalURL), privacy: .public) elapsedMs=\(elapsed, privacy: .public)")
        let generation = navigationGeneration
        Task { await pageDidFinish(generation: generation) }
    }

    func webView(_ webView: WKWebView,
                 didFail navigation: WKNavigation!,
                 withError error: Error) {
        handleFailure(error, navigation: navigation, phase: "didFail", webView: webView)
    }

    func webView(_ webView: WKWebView,
                 didFailProvisionalNavigation navigation: WKNavigation!,
                 withError error: Error) {
        handleFailure(error, navigation: navigation,
                      phase: "didFailProvisionalNavigation", webView: webView)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        challengeMonitorTask?.cancel()
        activeMainNavigation = nil
        diagnosticNotice = nil
        status = .failed("网页内容进程已终止，请刷新")
        logger.error("[SourceBrowser] content process terminated url=\(SourceBrowserURLDiagnostics.safeURL(webView.url), privacy: .public)")
    }

    private func handleFailure(_ error: Error,
                               navigation: WKNavigation?,
                               phase: String,
                               webView: WKWebView) {
        let ns = error as NSError
        let kind = SourceBrowserFailureClassifier.classify(error)
        let main = isMainFailure(navigation, webView: webView)
        logger.error("[SourceBrowser] nav fail phase=\(phase, privacy: .public) main=\(main, privacy: .public) url=\(SourceBrowserURLDiagnostics.safeURL(webView.url), privacy: .public) domain=\(ns.domain, privacy: .public) code=\(ns.code, privacy: .public) kind=\(String(describing: kind), privacy: .public)")
        guard let message = kind.message else { return }
        if main {
            challengeMonitorTask?.cancel()
            activeMainNavigation = nil
            diagnosticNotice = nil
            status = .failed(message)
        } else {
            diagnosticNotice = "部分框架加载失败，页面仍可使用"
        }
    }

    private func frameKind(for action: WKNavigationAction) -> SourceBrowserNavigationFrame {
        guard let frame = action.targetFrame else { return .newWindow }
        return frame.isMainFrame ? .main : .subframe
    }

    private func isMainFailure(_ navigation: WKNavigation?, webView: WKWebView) -> Bool {
        if let activeMainNavigation {
            guard let navigation else { return true }
            return navigation === activeMainNavigation
        }
        return webView.url == nil
    }

    private func navigationTypeName(_ type: WKNavigationType) -> String {
        switch type {
        case .linkActivated: return "link"
        case .formSubmitted: return "form"
        case .backForward: return "history"
        case .reload: return "reload"
        case .formResubmitted: return "formResubmit"
        case .other: return "other"
        @unknown default: return "unknown"
        }
    }

    private func presentExternalLinkNotice() {
        _ = presentAlert(title: nil,
                         message: "内置浏览器不支持该外部链接，已保留当前页面。",
                         actions: [UIAlertAction(title: "好", style: .default)])
    }
}

extension SourceBrowserViewModel: WKUIDelegate {
    func webView(_ webView: WKWebView,
                 createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction,
                 windowFeatures: WKWindowFeatures) -> WKWebView? {
        guard let url = navigationAction.request.url else { return nil }
        let decision = SourceBrowserNavigationPolicy.decision(for: url, frame: .newWindow)
        logger.info("[SourceBrowser] create webview url=\(SourceBrowserURLDiagnostics.safeURL(url), privacy: .public) allowed=\(decision.isAllowed, privacy: .public) type=\(self.navigationTypeName(navigationAction.navigationType), privacy: .public)")
        guard decision.isAllowed,
              url.scheme?.lowercased() == "http" || url.scheme?.lowercased() == "https" else {
            return nil
        }
        recordHost(url)
        pendingMainURL = url
        observedMainURL = url
        navigationGeneration += 1
        status = .loading
        webView.load(URLRequest(url: url))
        return nil
    }

    func webView(_ webView: WKWebView,
                 runJavaScriptAlertPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo,
                 completionHandler: @escaping () -> Void) {
        let presented = presentAlert(title: nil, message: message, actions: [
            UIAlertAction(title: "好", style: .default) { _ in completionHandler() }
        ])
        if !presented { completionHandler() }
    }

    func webView(_ webView: WKWebView,
                 runJavaScriptConfirmPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo,
                 completionHandler: @escaping (Bool) -> Void) {
        let presented = presentAlert(title: nil, message: message, actions: [
            UIAlertAction(title: "取消", style: .cancel) { _ in completionHandler(false) },
            UIAlertAction(title: "好", style: .default) { _ in completionHandler(true) }
        ])
        if !presented { completionHandler(false) }
    }

    func webView(_ webView: WKWebView,
                 runJavaScriptTextInputPanelWithPrompt prompt: String,
                 defaultText: String?,
                 initiatedByFrame frame: WKFrameInfo,
                 completionHandler: @escaping (String?) -> Void) {
        guard let presenter = topViewController() else {
            completionHandler(nil)
            return
        }
        let alert = UIAlertController(title: nil, message: prompt, preferredStyle: .alert)
        alert.addTextField { field in field.text = defaultText }
        alert.addAction(UIAlertAction(title: "取消", style: .cancel) { _ in
            completionHandler(nil)
        })
        alert.addAction(UIAlertAction(title: "好", style: .default) { [weak alert] _ in
            completionHandler(alert?.textFields?.first?.text)
        })
        presenter.present(alert, animated: true)
    }
}

struct SourceBrowserWebView: UIViewRepresentable {
    let webView: WKWebView

    func makeUIView(context: Context) -> WKWebView { webView }
    func updateUIView(_ uiView: WKWebView, context: Context) {}
}

struct SourceBrowserSheet: View {
    @Environment(\.dismiss) private var dismiss
    @StateObject private var vm: SourceBrowserViewModel
    private let onVerified: (() -> Void)?

    init(source: BookSource,
         startURL: URL? = nil,
         onVerified: (() -> Void)? = nil) {
        _vm = StateObject(wrappedValue: SourceBrowserViewModel(source: source,
                                                              startURL: startURL))
        self.onVerified = onVerified
    }

    var body: some View {
        VStack(spacing: 0) {
            topBar
            addressBar
            Divider()
            webArea
            Divider()
            statusBar
        }
        .background(Color(uiColor: .systemBackground))
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        .task { await vm.start() }
        .onDisappear {
            Task { await vm.close() }
        }
    }

    private var topBar: some View {
        HStack(spacing: 12) {
            Button {
                Task {
                    await vm.close()
                    dismiss()
                }
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 14, weight: .semibold))
                    .frame(width: 32, height: 32)
            }
            .accessibilityLabel("关闭")

            Text(vm.source.name)
                .font(.system(size: 15, weight: .semibold))
                .lineLimit(1)

            Spacer(minLength: 8)

            Button {
                vm.reload()
            } label: {
                Image(systemName: "arrow.clockwise")
                    .font(.system(size: 14, weight: .semibold))
                    .frame(width: 32, height: 32)
            }
            .disabled(vm.webView == nil)
            .accessibilityLabel("刷新")

            Menu {
                Button {
                    vm.goBack()
                } label: {
                    Label("后退", systemImage: "chevron.left")
                }
                .disabled(!vm.canGoBack)

                Button {
                    vm.goForward()
                } label: {
                    Label("前进", systemImage: "chevron.right")
                }
                .disabled(!vm.canGoForward)

                Divider()
                Button {
                    vm.loadHome()
                } label: {
                    Label("源站首页", systemImage: "house")
                }
                .disabled(vm.webView == nil)
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 15, weight: .semibold))
                    .frame(width: 32, height: 32)
            }
            .accessibilityLabel("更多")
        }
        .padding(.horizontal, 12)
        .frame(height: 50)
    }

    private var addressBar: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "globe")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.secondary)
                Text(vm.domain.isEmpty ? "—" : vm.domain)
                    .font(.system(size: 12, weight: .medium))
                    .lineLimit(1)
                    .textSelection(.enabled)
                Spacer(minLength: 8)
                Button("完成验证") {
                    Task {
                        if await vm.completeVerification() {
                            onVerified?()
                            dismiss()
                        }
                    }
                }
                .font(.system(size: 12, weight: .semibold))
                .disabled(vm.webView == nil)
            }
            .padding(.horizontal, 14)
            .frame(height: 38)

            ProgressView(value: max(0, min(1, vm.progress)))
                .progressViewStyle(.linear)
                .opacity(vm.status == .loading ? 1 : 0)
                .frame(height: 2)
        }
    }

    @ViewBuilder
    private var webArea: some View {
        if let webView = vm.webView {
            SourceBrowserWebView(webView: webView)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            VStack(spacing: 10) {
                ProgressView()
                Text(vm.status.title)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 24)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private var statusBar: some View {
        HStack(spacing: 8) {
            Image(systemName: statusIcon)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(statusColor)
            VStack(alignment: .leading, spacing: 1) {
                Text(vm.status.title)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                if let notice = vm.diagnosticNotice {
                    Text(notice)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .background(Color(uiColor: .secondarySystemBackground))
    }

    private var statusIcon: String {
        switch vm.status {
        case .loading: return "clock"
        case .verifyingWebsite: return "checkmark.shield"
        case .waitingForUserAction: return "hand.tap"
        case .loaded: return "checkmark.circle"
        case .verificationUnconfirmed: return "questionmark.circle"
        case .synced: return "checkmark.circle.fill"
        case .failed: return "exclamationmark.triangle"
        }
    }

    private var statusColor: Color {
        switch vm.status {
        case .loading, .loaded, .verifyingWebsite, .waitingForUserAction,
             .verificationUnconfirmed:
            return .secondary
        case .synced: return .green
        case .failed: return .orange
        }
    }
}
