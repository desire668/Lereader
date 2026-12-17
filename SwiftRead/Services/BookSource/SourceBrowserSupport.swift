import Foundation

/// 书源浏览器默认地址选择。
///
/// 优先使用书源声明的 baseUrl；baseUrl 缺失或不可用时，只从书源配置里的静态站点地址
/// 提取 origin，不把搜索地址、分类地址或具体章节地址当作首页加载。
enum SourceBrowserTarget {
    static func startURL(for source: BookSource,
                         policy: WebContextSecurityPolicy = .standard) -> URL? {
        if let base = validBaseURL(source.sourceURL, policy: policy) {
            return base
        }
        for candidate in [source.string("loginUrl"), source.exploreURL, source.searchURL] {
            if let origin = firstValidOrigin(in: candidate, policy: policy) {
                return origin
            }
        }
        return nil
    }

    /// 章节请求被验证页拦截时，优先从失败的章节地址开始验证；
    /// 地址不安全或不可用时再安全回退到书源首页。
    static func startURL(for source: BookSource,
                         preferredURL: URL?,
                         policy: WebContextSecurityPolicy = .standard) -> URL? {
        if let preferredURL,
           let scheme = preferredURL.scheme?.lowercased(),
           scheme == "http" || scheme == "https",
           policy.allows(preferredURL) {
            var components = URLComponents(url: preferredURL, resolvingAgainstBaseURL: false)
            components?.fragment = nil
            if let normalized = components?.url {
                return normalized
            }
        }
        return startURL(for: source, policy: policy)
    }

    private static func validBaseURL(_ raw: String,
                                     policy: WebContextSecurityPolicy) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !trimmed.contains("{{"),
              !trimmed.contains("}}"),
              let url = BookSourceNetwork.makeURL(trimmed),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              policy.allows(url) else { return nil }
        var components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        components?.fragment = nil
        return components?.url
    }

    private static func firstValidOrigin(in raw: String,
                                         policy: WebContextSecurityPolicy) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let direct = validBaseURL(trimmed, policy: policy),
           let origin = origin(of: direct, policy: policy) {
            return origin
        }

        let pattern = #"https?://[^\s<>"']+"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        let range = NSRange(trimmed.startIndex..<trimmed.endIndex, in: trimmed)
        for match in regex.matches(in: trimmed, range: range) {
            guard let swiftRange = Range(match.range, in: trimmed) else { continue }
            let candidate = String(trimmed[swiftRange])
                .trimmingCharacters(in: CharacterSet(charactersIn: "),.;"))
            guard let url = BookSourceNetwork.makeURL(candidate),
                  let origin = origin(of: url, policy: policy) else { continue }
            return origin
        }
        return nil
    }

    private static func origin(of url: URL,
                               policy: WebContextSecurityPolicy) -> URL? {
        guard let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = url.host,
              !host.isEmpty else { return nil }
        var components = URLComponents()
        components.scheme = scheme
        components.host = host
        components.port = url.port
        components.path = "/"
        guard let origin = components.url, policy.allows(origin) else { return nil }
        return origin
    }
}

enum SourceBrowserNavigationFrame: String, Equatable {
    case main
    case subframe
    case newWindow
}

enum SourceBrowserNavigationDecision: Equatable {
    case allow
    case invalidURL
    case blockedLocalFile
    case blockedPrivateHost
    case unsupportedScheme(String)

    var isAllowed: Bool { self == .allow }

    var reason: String {
        switch self {
        case .allow: return "allow"
        case .invalidURL: return "invalidURL"
        case .blockedLocalFile: return "blockedLocalFile"
        case .blockedPrivateHost: return "blockedPrivateHost"
        case .unsupportedScheme(let scheme): return "unsupportedScheme:\(scheme)"
        }
    }

    var userMessage: String? {
        switch self {
        case .allow: return nil
        case .invalidURL: return "无效地址"
        case .blockedLocalFile: return "已阻止访问本地文件"
        case .blockedPrivateHost: return "已阻止访问本机或内网地址"
        case .unsupportedScheme: return "不支持该地址类型，已保留当前页面"
        }
    }
}

/// 人工浏览器与 `@webjs` 规则采用不同的导航边界。
///
/// 规则来自可导入的外部 JSON，必须保留 4KB 上限；人工浏览器跳转来自网站自身，
/// Cloudflare 的挑战地址可能超过 4KB，并会创建 `about:blank` / `blob:` 子框架。
/// 这里只拒绝本地文件和本机/内网 HTTP(S) 地址，不把普通网页导航误判为书源请求。
enum SourceBrowserNavigationPolicy {
    static func decision(for url: URL?,
                         frame: SourceBrowserNavigationFrame,
                         policy: WebContextSecurityPolicy = .standard) -> SourceBrowserNavigationDecision {
        guard let url,
              let scheme = url.scheme?.lowercased(),
              !scheme.isEmpty else { return .invalidURL }
        switch scheme {
        case "file":
            return .blockedLocalFile
        case "http", "https":
            guard let host = url.host?.lowercased(), !host.isEmpty else {
                return .invalidURL
            }
            if !policy.allowsLocalNetwork && WebContextSecurityPolicy.isPrivateHost(host) {
                return .blockedPrivateHost
            }
            return .allow
        case "about", "blob", "data", "javascript":
            // 这些 scheme 都只在 WKWebView 的网页进程中执行；浏览器未安装原生桥，
            // 网页无法借此访问闲阅内部能力。外部 App scheme 不在此列。
            return .allow
        default:
            return .unsupportedScheme(scheme)
        }
    }
}

enum SourceBrowserFailureKind: Equatable {
    case cancelled
    case policyInterrupted
    case offline
    case connection
    case tls
    case timeout
    case redirect
    case invalidURL
    case other

    var message: String? {
        switch self {
        case .cancelled, .policyInterrupted: return nil
        case .offline: return "网络连接已断开"
        case .connection: return "无法连接网站"
        case .tls: return "TLS 连接失败"
        case .timeout: return "加载超时"
        case .redirect: return "重定向失败"
        case .invalidURL: return "无效地址"
        case .other: return "网页加载失败"
        }
    }
}

enum SourceBrowserFailureClassifier {
    static func classify(_ error: Error) -> SourceBrowserFailureKind {
        let ns = error as NSError
        if ns.domain == "WebKitErrorDomain" && ns.code == 102 {
            return .policyInterrupted
        }
        guard ns.domain == NSURLErrorDomain else { return .other }
        switch ns.code {
        case NSURLErrorCancelled:
            return .cancelled
        case NSURLErrorNotConnectedToInternet:
            return .offline
        case NSURLErrorNetworkConnectionLost, NSURLErrorCannotFindHost,
             NSURLErrorCannotConnectToHost, NSURLErrorDNSLookupFailed:
            return .connection
        case NSURLErrorSecureConnectionFailed, NSURLErrorServerCertificateHasBadDate,
             NSURLErrorServerCertificateUntrusted, NSURLErrorServerCertificateHasUnknownRoot,
             NSURLErrorServerCertificateNotYetValid, NSURLErrorClientCertificateRejected,
             NSURLErrorClientCertificateRequired,
             NSURLErrorAppTransportSecurityRequiresSecureConnection:
            return .tls
        case NSURLErrorTimedOut:
            return .timeout
        case NSURLErrorHTTPTooManyRedirects, NSURLErrorRedirectToNonExistentLocation:
            return .redirect
        case NSURLErrorBadURL, NSURLErrorUnsupportedURL:
            return .invalidURL
        default:
            return .other
        }
    }
}

enum SourceBrowserURLDiagnostics {
    /// 日志中不输出完整查询值、userinfo、data/javascript 正文或自定义 scheme 参数。
    static func safeURL(_ url: URL?) -> String {
        guard let url else { return "-" }
        let raw = url.absoluteString
        switch url.scheme?.lowercased() ?? "" {
        case "http", "https":
            return BookSourceURLSanitizer.safe(url)
        case "about":
            return ["about:blank", "about:srcdoc"].contains(raw.lowercased())
                ? raw.lowercased() : "about:<redacted>"
        case "blob":
            let embedded = String(raw.dropFirst("blob:".count))
            if let target = URL(string: embedded),
               let scheme = target.scheme?.lowercased(),
               scheme == "http" || scheme == "https" {
                return "blob:\(BookSourceURLSanitizer.safe(target))"
            }
            return "blob:<redacted>"
        case "data":
            return "data:<redacted>"
        case "javascript":
            return "javascript:<redacted>"
        default:
            let scheme = url.scheme?.lowercased() ?? "none"
            return "\(scheme):<redacted>"
        }
    }
}

enum SourceBrowserChallengeState: Equatable {
    case none
    case verifying
    case waitingForUser
}

/// 仅根据当前可见页面特征判断验证阶段，用于状态提示，不据此宣称验证成功。
enum SourceBrowserChallengeDetector {
    static func challengeState(url: String?,
                               title: String?,
                               body: String?) -> SourceBrowserChallengeState {
        let lowerURL = url?.lowercased() ?? ""
        let combined = ((title ?? "") + "\n" + (body ?? "")).lowercased()
        let waitingMarkers = [
            "confirm you are human", "verify you are human",
            "确认您是真人", "验证您是人类", "请完成安全验证", "请勾选"
        ]
        if waitingMarkers.contains(where: { combined.contains($0) }) {
            return .waitingForUser
        }
        let verifyingMarkers = [
            "just a moment...", "checking your browser",
            "checking if the site connection is secure",
            "正在进行安全验证", "正在进行安全检查", "正在检查您的浏览器",
            "verifying you are human", "attention required! | cloudflare",
            "cf-chl", "cf-browser-verification", "security check"
        ]
        if verifyingMarkers.contains(where: { combined.contains($0) }) {
            return .verifying
        }
        if lowerURL.contains("/cdn-cgi/challenge-platform")
            || lowerURL.contains("challenges.cloudflare.com") {
            return .verifying
        }
        return .none
    }

    static func looksLikeChallenge(url: String?, title: String?, body: String?) -> Bool {
        challengeState(url: url, title: title, body: body) != .none
    }
}
