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

/// 仅根据当前可见页面特征判断是否仍停留在挑战页，用于状态提示，不据此宣称验证成功。
enum SourceBrowserChallengeDetector {
    static func looksLikeChallenge(url: String?, title: String?, body: String?) -> Bool {
        let lowerURL = url?.lowercased() ?? ""
        if lowerURL.contains("/cdn-cgi/challenge-platform")
            || lowerURL.contains("challenges.cloudflare.com") {
            return true
        }
        let combined = ((title ?? "") + "\n" + (body ?? "")).lowercased()
        let markers = [
            "just a moment...", "checking your browser",
            "attention required! | cloudflare", "cf-chl",
            "cf-browser-verification", "verify you are human",
            "验证您是人类", "正在检查您的浏览器"
        ]
        return markers.contains(where: { combined.contains($0) })
    }
}
