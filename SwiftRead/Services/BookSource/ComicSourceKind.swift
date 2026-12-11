import Foundation

/// 漫画书源的识别与图片正文解析。
///
/// 阅读 3.0 用 `bookSourceType` 区分内容形态：0 文本、1 音频、2 图片。
/// 漫画源（type=2）的 `ruleContent.content` 返回的是一组 `<img>`，必须走图片链路，
/// 不能交给小说排版引擎。
enum ComicSourceKind {
    /// 站点约定的占位图：试看结束处放一张「试看」提示图，不是真实画面。
    static let placeholderImagePath = "/skin/images/shikan.png"

    /// 书源是否漫画源。
    static func isComic(_ source: BookSource) -> Bool { source.type == 2 }

    /// 从书籍详情地址里取漫画 ID（`/comic/3359` → `3359`）。
    static func comicID(fromBookURL url: String) -> String? {
        firstNumber(in: url, pattern: #"/comic/(\d+)"#)
    }

    /// 从章节地址里取章节 ID（`/view/63590.html` → `63590`）。
    static func chapterID(fromChapterURL url: String) -> String? {
        firstNumber(in: url, pattern: #"/view/(\d+)"#)
    }

    private static func firstNumber(in text: String, pattern: String) -> String? {
        guard !text.isEmpty,
              let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        let range = NSRange(location: 0, length: (text as NSString).length)
        guard let match = regex.firstMatch(in: text, range: range),
              match.numberOfRanges > 1,
              let captured = Range(match.range(at: 1), in: text) else { return nil }
        let value = String(text[captured])
        return value.isEmpty ? nil : value
    }

    // MARK: - 图片地址归一化

    /// 把接口返回的图片地址变成可直接请求的绝对地址。
    ///
    /// 站点返回三种形态，必须都处理：
    /// - `//host/path.jpg`：协议相对地址 → 补 `https:`
    /// - `/upload/x.jpg`：站内绝对路径 → 补站点域名
    /// - `https://...`：已经是完整地址，原样保留
    static func absoluteImageURL(_ raw: String, siteURL: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.hasPrefix("http://") || trimmed.hasPrefix("https://") { return trimmed }
        if trimmed.hasPrefix("//") { return "https:" + trimmed }
        if trimmed.hasPrefix("/") {
            let base = siteURL.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !base.isEmpty else { return nil }
            return base.hasSuffix("/") ? base + String(trimmed.dropFirst()) : base + trimmed
        }
        // 相对文件名（少见）：按站点根拼接。
        guard !siteURL.isEmpty else { return nil }
        return siteURL.hasSuffix("/") ? siteURL + trimmed : siteURL + "/" + trimmed
    }

    /// 是否占位图（试看提示）。必须在归一化前后都能识别，所以按路径片段判断。
    static func isPlaceholderImage(_ url: String) -> Bool {
        url.contains(placeholderImagePath)
    }

    // MARK: - 图片列表整理

    /// 把原始图片地址列表整理成最终可用的有序地址。
    ///
    /// 顺序必须严格保持接口返回顺序——漫画分镜顺序错了整章就读不通。
    /// 因此这里只做「跳过」不做「排序」，并用 seen 集合去掉重复地址。
    static func normalizedImageURLs(_ raw: [String], siteURL: String) -> [String] {
        var seen = Set<String>()
        var output: [String] = []
        for item in raw {
            guard let absolute = absoluteImageURL(item, siteURL: siteURL) else { continue }
            guard !isPlaceholderImage(absolute) else { continue }
            guard seen.insert(absolute).inserted else { continue }
            output.append(absolute)
        }
        return output
    }
}
