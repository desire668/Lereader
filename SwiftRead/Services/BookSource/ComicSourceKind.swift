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
    ///
    /// **不要再用 `source.type == 2` 直接判断**：大量漫画源（例如松子漫画）
    /// 把 `bookSourceType` 声明为 0，只看该字段会把漫画送进小说排版引擎。
    /// 这里改为走统一的内容类型识别（手动覆盖 → 声明 → 规则特征），
    /// 是「是否为漫画」的唯一权威判定。
    @MainActor
    static func isComic(_ source: BookSource) -> Bool {
        BookSourceContentKindStore.shared.kind(of: source) == .comic
    }

    // MARK: - 站点无关的稳定键

    /// 漫画的稳定键：只由书籍地址决定，**不要求地址符合某种形态**。
    ///
    /// 以前这里用 `/comic/(\d+)` 提取「漫画 ID」，地址结构不同的漫画源会被直接判为
    /// 「无法识别漫画 ID」而整章失败；现在只取一个稳定哈希，既保证同一本书得到同一个键，
    /// 也不对站点地址做任何假设。
    static func stableComicKey(bookURL: String) -> String {
        let trimmed = bookURL.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "" : "b" + fnv1a(trimmed)
    }

    /// 章节的稳定键：用 `RemoteChapter.id`（章节地址 + 名称 + 请求体），
    /// 保证同一本书里不同章节的缓存键不会相同。
    static func stableChapterKey(_ chapter: RemoteChapter) -> String {
        let key = chapter.id.trimmingCharacters(in: .whitespacesAndNewlines)
        return key.isEmpty ? "" : "c" + fnv1a(key)
    }

    /// FNV-1a 64 位：不引第三方依赖，结果稳定、够短，适合做缓存键。
    private static func fnv1a(_ text: String) -> String {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in text.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x1000_0000_01b3
        }
        return String(hash, radix: 16)
    }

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
    /// 实际站点返回的形态比「三种」多，全部交给通用归一化处理：
    /// - `//host/path.jpg`：协议相对 → 补 `https:`
    /// - `/upload/x.jpg`：站内绝对路径 → 补站点域名
    /// - `../x.jpg`、`./x.jpg`、`x.jpg`：相对当前页解析
    /// - HTML 实体（`&amp;`）、JSON 转义（`\/`）、带空格等非法字符
    /// - `data:` / `javascript:`：不是可请求的图片，直接丢弃
    static func absoluteImageURL(_ raw: String, siteURL: String) -> String? {
        ComicImageListExtractor.resolve(raw, baseURL: siteURL)
    }

    /// 是否占位图（试看提示 / loading / 1px 占位）。
    ///
    /// 判定放在 `ComicImageListExtractor`：那里收的是多家站点的写法，
    /// 而不是某一个站点的固定路径。
    static func isPlaceholderImage(_ url: String) -> Bool {
        ComicImageListExtractor.isPlaceholder(url)
    }

    // MARK: - 图片列表整理

    /// 把原始图片地址列表整理成最终可用的有序地址。
    ///
    /// 顺序必须严格保持接口返回顺序——漫画分镜顺序错了整章就读不通。
    /// 因此这里只做「跳过」不做「排序」，并用 seen 集合去掉重复地址。
    static func normalizedImageURLs(_ raw: [String], siteURL: String) -> [String] {
        ComicImageListExtractor.normalized(raw, baseURL: siteURL)
    }
}
