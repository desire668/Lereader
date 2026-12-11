import Foundation

/// 漫画章节正文（图片列表）解析。
///
/// 与小说正文的分界线：
/// - 小说：`BookSourceService.content(...)` → `RemoteChapterContent.text`
/// - 漫画：本类型 `content(...)` → `ComicChapterContent.imageURLs`
///
/// 漫画源的 `ruleContent.content` 是一段 JS，返回拼好的 `<img>` HTML。这里**不把 HTML
/// 当正文**，而是：
/// 1. 用与小说完全相同的规则求值链路执行那段 JS（复用 JS 引擎、java.ajax、书源变量）；
/// 2. 从输出里只抽取 `<img src>`，转成有序图片地址数组；
/// 3. 识别 VIP 标记（书源脚本会追加一段固定提示文字），标记为受限而不是解析失败。
///
/// 这样既保留了书源原始规则（不重写、不硬编码站点接口），又让漫画走图片链路。
struct ComicContentService {

    /// 书源脚本在 VIP 章节追加的提示文案特征（与 8357 的规则一致，同时兼容同类站点写法）。
    static let lockedMarkers = [
        "【需登录/付费】",
        "阅币/VIP",
        "仅能试看",
        "请先在书源登录页登录"
    ]

    /// 书源脚本取不到内容时返回的失败文案特征。
    static let failureMarkers = [
        "【解析失败】",
        "本章未取到图片"
    ]

    private let service: BookSourceService

    init(service: BookSourceService = .shared) {
        self.service = service
    }

    // MARK: - 入口

    /// 取一章漫画图片。
    ///
    /// - 不抛错：失败原因通过 `ComicContentResult.error` 返回，调用方可以按类型分别提示。
    ///   这与小说正文不同（小说用 throw），因为漫画的「受限章节」是正常业务状态，
    ///   不应该被当成异常冒泡到阅读器的错误页。
    func content(for chapter: RemoteChapter,
                 book: RemoteBook,
                 source: BookSource) async -> ComicContentResult {
        let comicID = ComicSourceKind.comicID(fromBookURL: book.bookURL)
        let chapterID = ComicSourceKind.chapterID(fromChapterURL: chapter.url)

        guard let comicID else {
            return ComicContentResult(error: .missingComicId)
        }
        guard let chapterID else {
            return ComicContentResult(error: .missingChapterId)
        }

        let rule = source.ruleDictionary("ruleContent")
        let contentRule = (rule["content"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !contentRule.isEmpty else {
            return ComicContentResult(error: .emptyImageList)
        }

        // 直接复用小说正文的规则求值链路：JS 规则、java.ajax、书源变量、
        // `{{...}}` 模板全部照旧执行，保证「不重写书源规则」。
        let raw: String
        do {
            let text = try await evaluateContentRule(contentRule,
                                                     chapter: chapter,
                                                     book: book,
                                                     source: source)
            raw = text
        } catch {
            return ComicContentResult(error: .requestFailed(error.localizedDescription))
        }

        return Self.parse(raw: raw,
                          chapter: chapter,
                          comicID: comicID,
                          chapterID: chapterID,
                          siteURL: source.sourceURL)
    }

    // MARK: - 规则求值

    /// 执行 `ruleContent.content`，拿到脚本输出的 HTML / 纯文本。
    private func evaluateContentRule(_ contentRule: String,
                                     chapter: RemoteChapter,
                                     book: RemoteBook,
                                     source: BookSource) async throws -> String {
        // 章节页地址可能带请求模板（POST 等），与小说正文一样先展开成一次请求。
        guard !chapter.url.isEmpty else {
            throw ComicContentError.missingChapterId
        }
        let spec = LegadoRequestSpec.parse(chapter.url)
        let requestURL = spec.url.isEmpty ? chapter.url : spec.url

        let response: BookSourceResponse
        do {
            response = try await service.fetchRawPage(url: requestURL,
                                                      method: spec.method,
                                                      body: spec.body,
                                                      charset: spec.charset,
                                                      extraHeaders: spec.headers,
                                                      source: source,
                                                      referer: book.bookURL.isEmpty ? source.sourceURL : book.bookURL,
                                                      timeout: BookSourceRuntime.shared.contentTimeout)
        } catch BookSourceNetworkError.emptyResponse {
            // 章节页取不到时，JS 规则仍可能只靠接口拿图（本源的图片接口独立于章节页）。
            // 给脚本一个空 result 继续执行，而不是直接失败。
            response = BookSourceResponse(data: Data(),
                                          text: "",
                                          finalURL: URL(string: requestURL) ?? URL(fileURLWithPath: "/"),
                                          statusCode: 200)
        }

        let document = HTMLDocument.parse(response.text)
        let context = LegadoRuleContext(source: source,
                                        baseURL: response.finalURL,
                                        book: ["name": book.name,
                                               "author": book.author,
                                               "bookUrl": book.bookURL,
                                               "origin": book.bookURL],
                                        chapter: ["title": chapter.name, "url": chapter.url])
        // 规则求值与小说正文完全一致：`LegadoRuleEngine.values` 会识别 `<js>` / `@js:`，
        // 并注入 book / baseUrl / java.ajax，书源脚本无需任何改写。
        let values = LegadoRuleEngine.values(contentRule, in: document, context: context)
        return values.joined(separator: "\n")
    }

    // MARK: - 输出解析

    /// 把脚本输出解析成图片列表 / 受限 / 失败。
    static func parse(raw: String,
                      chapter: RemoteChapter,
                      comicID: String,
                      chapterID: String,
                      siteURL: String) -> ComicContentResult {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else {
            return ComicContentResult(error: .emptyImageList)
        }

        // 1) 抽出 <img src="...">（顺序即分镜顺序）。
        let rawImages = extractImageSources(from: text)
        let images = ComicSourceKind.normalizedImageURLs(rawImages, siteURL: siteURL)

        // 2) 受限判定：脚本命中 VIP 文案，或占位图之后的图片被站点截断。
        let locked = isLockedOutput(text)
        let notice = locked ? lockedNotice(from: text) : nil

        if images.isEmpty {
            // 受限且一张真实图都没有：这是「需要登录」，不是「解析失败」。
            if locked {
                return ComicContentResult(content: ComicChapterContent(sourceId: siteURL,
                                                                      comicId: comicID,
                                                                      chapterId: chapterID,
                                                                      chapterName: chapter.name,
                                                                      imageURLs: [],
                                                                      isLocked: true,
                                                                      lockedNotice: notice),
                                          error: .locked(notice: notice ?? defaultLockedNotice))
            }
            if isFailureOutput(text) {
                return ComicContentResult(error: .emptyImageList)
            }
            return ComicContentResult(error: .emptyImageList)
        }

        let content = ComicChapterContent(sourceId: siteURL,
                                          comicId: comicID,
                                          chapterId: chapterID,
                                          chapterName: chapter.name,
                                          imageURLs: images,
                                          isLocked: locked,
                                          lockedNotice: notice)
        return ComicContentResult(content: content)
    }

    /// 从 HTML / 纯文本里按出现顺序取 `<img src>`。
    ///
    /// 用 HTML 解析器而不是正则，避免属性顺序、单双引号、`data-src` 之类的写法差异；
    /// 解析器拿不到（脚本返回的不是合法 HTML）时再退回正则兜底。
    static func extractImageSources(from text: String) -> [String] {
        var output: [String] = []
        let document = HTMLDocument.parse(text)
        for node in document.select("img") {
            // 懒加载站点会把真实地址放在 data-src / data-original，src 是占位图。
            for key in ["src", "data-src", "data-original", "data-url"] {
                if let value = node.attribute(key), !value.isEmpty {
                    output.append(value)
                    break
                }
            }
        }
        if !output.isEmpty { return output }

        // 兜底：解析器没识别出节点（片段不完整 / 转义过的 HTML）。
        guard let regex = try? NSRegularExpression(pattern: #"<img[^>]+src\s*=\s*["']([^"']+)["']"#,
                                                   options: [.caseInsensitive]) else { return [] }
        let range = NSRange(location: 0, length: (text as NSString).length)
        for match in regex.matches(in: text, range: range) {
            guard match.numberOfRanges > 1, let captured = Range(match.range(at: 1), in: text) else { continue }
            output.append(String(text[captured]))
        }
        return output
    }

    /// 输出是否表示「需要登录 / 付费」。
    static func isLockedOutput(_ text: String) -> Bool {
        lockedMarkers.contains { text.contains($0) }
    }

    /// 输出是否是脚本自带的「解析失败」提示（不是正文）。
    static func isFailureOutput(_ text: String) -> Bool {
        failureMarkers.contains { text.contains($0) }
    }

    /// 从脚本输出里取出站点/书源给出的受限说明文字。
    static func lockedNotice(from text: String) -> String? {
        let document = HTMLDocument.parse(text)
        let plain = document.root.plainTextValue
        for line in plain.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            if lockedMarkers.contains(where: { trimmed.contains($0) }) {
                return trimmed
            }
        }
        // 没有可读行时回退固定说明，保证用户看到的是「需要登录」而不是空白。
        return isLockedOutput(text) ? defaultLockedNotice : nil
    }

    static let defaultLockedNotice =
        "本章为阅币/VIP 章节，当前仅能试看。请在书源登录页登录会员账号后重新打开本章。"
}
