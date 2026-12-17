import SwiftUI
import WebKit
import Combine

enum SourceBrowserStatus: Equatable {
    case loading
    case loaded
    case waitingForVerification
    case synced
    case error(String)

    var title: String {
        switch self {
        case .loading: return "正在加载"
        case .loaded: return "页面加载完成"
        case .waitingForVerification: return "等待用户完成网站验证"
        case .synced: return "浏览器会话已同步，可以尝试重新请求。"
        case .error(let message): return message.isEmpty ? "网络错误" : "网络错误：\(message)"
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

    private var context: SourceBrowserContext?
    private var observations: [NSKeyValueObservation] = []
    private var started = false
    private var closing = false
    private var closed = false
    private var navigationGeneration = 0
    /// 用户主框架实际打开过的源站域名（包括重定向后的域名）。
    /// 只用于本页 Cookie 对账，不扩大到第三方子资源。
    private var navigationHosts: Set<String> = []

    init(source: BookSource) {
        self.source = source
        super.init()
    }

    func start() async {
        guard !started, !closed else { return }
        started = true
        guard let context = await WebContextService.shared.openSourceBrowser(source: source) else {
            status = .error("无法确定源站地址")
            return
        }
        guard !closed else {
            WebContextService.shared.closeSourceBrowser(context)
            return
        }
        self.context = context
        domain = context.startURL.host ?? ""
        recordHost(context.startURL)

        let view = context.session.makeBrowserWebView(for: source)
        view.navigationDelegate = self
        view.uiDelegate = self
        webView = view
        observe(view)
        loadHome()
    }

    func reload() {
        guard let view = webView else { return }
        if view.url == nil {
            loadHome()
        } else {
            navigationGeneration += 1
            status = .loading
            view.reload()
        }
    }

    func loadHome() {
        guard let context else { return }
        navigationGeneration += 1
        status = .loading
        progress = 0
        webView?.load(URLRequest(url: context.startURL, cachePolicy: .reloadIgnoringLocalCacheData,
                                timeoutInterval: 60))
    }

    func goBack() {
        guard let view = webView, view.canGoBack else { return }
        view.goBack()
    }

    func goForward() {
        guard let view = webView, view.canGoForward else { return }
        view.goForward()
    }

    func completeVerification() async {
        guard !closed else { return }
        await syncCookies()
        guard !closed else { return }
        status = .synced
    }

    func close() async {
        guard !closed, !closing else { return }
        closing = true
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
        _ = WebContextCookieStore.reconcileBrowser(
            cookies,
            source: source,
            store: BookSourceCookieStore.shared,
            additionalHosts: navigationHosts)
    }

    private func recordHost(_ url: URL?) {
        guard let host = url?.host?.lowercased(), !host.isEmpty else { return }
        navigationHosts.insert(host)
    }

    private func observe(_ view: WKWebView) {
        observations = [
            view.observe(\.estimatedProgress, options: [.new]) { [weak self] view, _ in
                let value = view.estimatedProgress
                Task { @MainActor in self?.progress = value }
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
        let challenge = await detectChallenge()
        guard !closed, generation == navigationGeneration else { return }
        status = challenge ? .waitingForVerification : .loaded
    }

    private func detectChallenge() async -> Bool {
        guard let view = webView else { return false }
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
            return SourceBrowserChallengeDetector.looksLikeChallenge(url: url, title: nil, body: nil)
        }
        return SourceBrowserChallengeDetector.looksLikeChallenge(
            url: url,
            title: object["title"] as? String,
            body: object["body"] as? String)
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
            decisionHandler(.cancel)
            return
        }
        guard WebContextSecurityPolicy.standard.allowsNavigation(to: url) else {
            decisionHandler(.cancel)
            status = .error("已阻止访问该地址")
            return
        }
        if navigationAction.targetFrame?.isMainFrame ?? true {
            recordHost(url)
        }
        decisionHandler(.allow)
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        navigationGeneration += 1
        recordHost(webView.url)
        status = .loading
    }

    func webView(_ webView: WKWebView,
                 didReceiveServerRedirectForProvisionalNavigation navigation: WKNavigation!) {
        recordHost(webView.url)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        domain = webView.url?.host ?? domain
        recordHost(webView.url)
        progress = 1
        canGoBack = webView.canGoBack
        canGoForward = webView.canGoForward
        let generation = navigationGeneration
        Task { await pageDidFinish(generation: generation) }
    }

    func webView(_ webView: WKWebView,
                 didFail navigation: WKNavigation!,
                 withError error: Error) {
        handleFailure(error)
    }

    func webView(_ webView: WKWebView,
                 didFailProvisionalNavigation navigation: WKNavigation!,
                 withError error: Error) {
        handleFailure(error)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        status = .error("网页内容进程已终止，请刷新")
    }

    private func handleFailure(_ error: Error) {
        let ns = error as NSError
        guard ns.code != NSURLErrorCancelled else { return }
        status = .error(ns.localizedDescription)
    }
}

extension SourceBrowserViewModel: WKUIDelegate {
    func webView(_ webView: WKWebView,
                 createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction,
                 windowFeatures: WKWindowFeatures) -> WKWebView? {
        guard let url = navigationAction.request.url,
              WebContextSecurityPolicy.standard.allowsNavigation(to: url) else { return nil }
        recordHost(url)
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

    init(source: BookSource) {
        _vm = StateObject(wrappedValue: SourceBrowserViewModel(source: source))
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
                    Task { await vm.completeVerification() }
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
            Text(vm.status.title)
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
                .lineLimit(2)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .background(Color(uiColor: .secondarySystemBackground))
    }

    private var statusIcon: String {
        switch vm.status {
        case .loading: return "clock"
        case .loaded: return "checkmark.circle"
        case .waitingForVerification: return "hand.raised"
        case .synced: return "checkmark.circle.fill"
        case .error: return "exclamationmark.triangle"
        }
    }

    private var statusColor: Color {
        switch vm.status {
        case .loading, .loaded, .waitingForVerification: return .secondary
        case .synced: return .green
        case .error: return .orange
        }
    }
}
