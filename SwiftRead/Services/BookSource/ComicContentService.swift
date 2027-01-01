import Foundation

/// 漫画章节正文（图片列表）解析。
///
/// 与小说正文的分界线：
/// - 小说：`BookSourceService.content(...)` → `RemoteChapterContent.text`
/// - 漫画：本类型 `content(...)` → `ComicChapterContent.imageURLs`
///
/// 漫画源的 `ruleContent.content` 输出形态并不统一（阅读 3.0 没有规定）：
/// JS 拼好的 `<img>` HTML、JS 返回的 URL 数组、`@json:` 返回的 JSON、纯文本地址行。
/// 这里**不把输出当正文**，而是：
/// 1. 用与小说完全相同的规则求值链路执行规则（复用 JS 引擎、java.ajax、书源变量、请求模板）；
/// 2. 支持 `ruleContent.nextContentUrl` 的分页正文（多页图片按页序拼接）；
/// 3. 交给 `ComicImageListExtractor` 按结构抽图片地址（不看站点、不看书源 ID）；
/// 4. 识别 VIP 标记（书源脚本会追加提示文字），标记为受限而不是解析失败。
struct ComicContentService {

    /// 书源脚本在 VIP 章节追加的提示文案特征（书源脚本层面的通用写法，不是站点域名判断）。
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

    /// 单章最多拼接的正文页数（`nextContentUrl`）。与小说正文的上限保持一致。
    static let maxContentPages = 8

    private let service: BookSourceService
    private let chapterCache: ComicChapterCache

    init(service: BookSourceService = .shared,
         chapterCache: ComicChapterCache = .shared) {
        self.service = service
        self.chapterCache = chapterCache
    }

    // MARK: - 入口

    /// 取一章漫画图片。
    ///
    /// - 不抛错：失败原因通过 `ComicContentResult.error` 返回，调用方可以按类型分别提示。
    ///   这与小说正文不同（小说用 throw），因为漫画的「受限章节」是正常业务状态，
    ///   不应该被当成异常冒泡到阅读器的错误页。
    func content(for chapter: RemoteChapter,
                 book: RemoteBook,
                 source: BookSource,
                 forceRefresh: Bool = false) async -> ComicContentResult {
        let key = Self.cacheKey(chapter: chapter, book: book, source: source)
        if !forceRefresh, let cached = chapterCache.cachedContent(forKey: key),
           !ComicImageRequestPolicy.hasExpiredSignedURL(cached.imageURLs) {
            return ComicContentResult(content: cached)
        }
        let started = Date()
        let result = await performContent(for: chapter, book: book, source: source)
        if let content = result.content, !content.isLocked, !content.imageURLs.isEmpty {
            chapterCache.store(content, forKey: key)
        }
        recordHealth(result, source: source, started: started)
        return result
    }

    /// 只读章节清单缓存（不发网络）。阅读器用它在进入章节前同步判断能否直接出图。
    func cachedContent(for chapter: RemoteChapter,
                       book: RemoteBook,
                       source: BookSource) -> ComicChapterContent? {
        guard let cached = chapterCache.cachedContent(
            forKey: Self.cacheKey(chapter: chapter, book: book, source: source)),
              !ComicImageRequestPolicy.hasExpiredSignedURL(cached.imageURLs) else {
            return nil
        }
        return cached
    }

    static func cacheKey(chapter: RemoteChapter,
                         book: RemoteBook,
                         source: BookSource) -> String {
        let comicKey = ComicSourceKind.stableComicKey(bookURL: book.bookURL)
        let chapterKey = ComicSourceKind.stableChapterKey(chapter)
        return ComicChapterCache.key(sourceURL: source.sourceURL,
                                     comicKey: comicKey,
                                     chapterKey: chapterKey)
    }

    private func performContent(for chapter: RemoteChapter,
                                book: RemoteBook,
                                source: BookSource) async -> ComicContentResult {
        // 稳定键只要求「同一本书 / 同一章得到同一个键」，不对地址形态做任何假设。
        let comicKey = ComicSourceKind.stableComicKey(bookURL: book.bookURL)
        let chapterKey = ComicSourceKind.stableChapterKey(chapter)

        let taskID = UUID()
        let requestContextKey = "comic-chapter:\(chapterKey)"
        let rule = service.resolvedRuleConfiguration(
            family: "ruleContent",
            source: source,
            stage: .comicContent,
            taskID: taskID,
            requestURL: chapter.url.isEmpty ? book.bookURL : chapter.url,
            requestContextKey: requestContextKey)
        let contentRule = (rule["content"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !contentRule.isEmpty else {
            return ComicContentResult(error: .emptyImageList)
        }

        // `@webjs:` 正文规则：图片地址只能从页面上下文里拿（站点要求页面内凭证 / 签名）。
        // 与小说正文走同一个 `WebContextService`，不另写一套网页执行逻辑。
        if let webRule = WebContextRule.parse(contentRule) {
            return await webContextContent(rule: webRule,
                                           chapter: chapter,
                                           book: book,
                                           source: source,
                                           taskID: taskID,
                                           requestContextKey: requestContextKey)
        }

        // 章节地址可能是 POST 模板（`地址,{method,body,headers}`），
        // 目录给出的 `requestSpec` 也必须一并复用，否则接口型漫画源只能拿到首页。
        guard !chapter.url.isEmpty,
              let spec = service.prepareRequest(chapter.url, source: source, base: chapter.requestSpec) else {
            return ComicContentResult(error: .requestFailed("章节地址为空或无法解析"))
        }

        let referer = book.bookURL.isEmpty ? source.sourceURL : book.bookURL
        let selfFetchingRule = LegadoRuleEngine.jsBody(contentRule) != nil
        guard var first = await fetch(spec: spec, source: source, referer: referer,
                                      book: book, chapter: chapter,
                                      taskID: taskID,
                                      requestContextKey: requestContextKey,
                                      allowErrorBody: selfFetchingRule) else {
            return ComicContentResult(error: .requestFailed("章节页请求失败"))
        }

        // 规则求值与小说正文完全一致（`<js>` / `@js:` / `@json:` / 选择器 / 模板），
        // 拿到输出后再按结构抽图片——不能直接把章节页 HTML 当图片列表。
        let replaceRegex = rule["replaceRegex"]
        var text = BookSourceService.applyReplaceRegex(evaluate(contentRule, page: first),
                                                       rule: replaceRegex,
                                                       context: first.context)
        var references = ComicImageListExtractor.imageReferences(fromRaw: text,
                                                                 baseURL: first.finalURL)
        var images = references.map(\.url)
        var imageHeaders: [String: [String: String]] = [:]
        for reference in references where !reference.headers.isEmpty {
            imageHeaders[reference.url] = reference.headers
        }

        // 有些接口会把带旧 auth_key 的图片地址缓存下来（漫客栈的 format=1&quality=1
        // 就曾返回已过期签名）。发现图片签名失效时，给章节页加 cache-buster 重取一次，
        // 让站点重新签发图片地址；不写站点域名判断，任何带签名查询参数的源都适用。
        if ComicImageRequestPolicy.hasExpiredSignedURL(images),
           let refreshedURL = ComicImageRequestPolicy.cacheBustedURL(spec.url),
           refreshedURL != spec.url {
            var refreshedSpec = spec
            refreshedSpec.url = refreshedURL
            if let refreshed = await fetch(spec: refreshedSpec, source: source, referer: referer,
                                            book: book, chapter: chapter,
                                            taskID: taskID,
                                            requestContextKey: requestContextKey,
                                            allowErrorBody: selfFetchingRule) {
                let refreshedText = BookSourceService.applyReplaceRegex(
                    evaluate(contentRule, page: refreshed),
                    rule: replaceRegex,
                    context: refreshed.context)
                let refreshedReferences = ComicImageListExtractor.imageReferences(
                    fromRaw: refreshedText,
                    baseURL: refreshed.finalURL)
                let refreshedImages = refreshedReferences.map(\.url)
                if !refreshedImages.isEmpty {
                    first = refreshed
                    text = refreshedText
                    references = refreshedReferences
                    images = refreshedImages
                    imageHeaders = [:]
                    for reference in refreshedReferences where !reference.headers.isEmpty {
                        imageHeaders[reference.url] = reference.headers
                    }
                }
            }
        }

        var visited = Set([spec.requestIdentity])
        var pages = 1

        // 正文分页：`nextContentUrl` 可能是选择器、地址、地址数组或对象数组。
        if let nextRule = rule["nextContentUrl"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !nextRule.isEmpty {
            var nextRuleContext = first.context
            nextRuleContext.page = 2
            var queue = service.pageRequests(rule: nextRule,
                                             document: first.document,
                                             context: nextRuleContext,
                                             base: URL(string: first.finalURL) ?? URL(fileURLWithPath: "/"),
                                             source: source,
                                             limit: Self.maxContentPages)
            service.recordDynamicPaginationQueue(queue,
                                                 source: source,
                                                 stage: .comicContent,
                                                 taskID: taskID,
                                                 requestURL: spec.url,
                                                 requestContextKey: requestContextKey)
            while pages < Self.maxContentPages, !queue.isEmpty {
                if Task.isCancelled { break }
                let next = queue.removeFirst()
                guard visited.insert(next.requestIdentity).inserted else { continue }
                guard var page = await fetch(spec: next, source: source, referer: spec.url,
                                             book: book, chapter: chapter,
                                             taskID: taskID,
                                             requestContextKey: requestContextKey,
                                             allowErrorBody: selfFetchingRule) else { continue }
                pages += 1
                page.context.page = pages + 1
                let pageText = BookSourceService.applyReplaceRegex(evaluate(contentRule, page: page),
                                                                   rule: replaceRegex,
                                                                   context: page.context)
                references = ComicImageListExtractor.imageReferences(fromRaw: pageText,
                                                                     baseURL: page.finalURL)
                images = ComicImageListExtractor.merged([images, references.map(\.url)])
                for reference in references where !reference.headers.isEmpty {
                    imageHeaders[reference.url] = reference.headers
                }
                text += "\n" + pageText
                // 下一页规则可能要在新页面上重新求值（相对地址 / 页码递增）。
                queue.append(contentsOf: service.pageRequests(rule: nextRule,
                                                              document: page.document,
                                                              context: page.context,
                                                              base: URL(string: page.finalURL) ?? URL(fileURLWithPath: "/"),
                                                              source: source,
                                                              limit: Self.maxContentPages - pages))
                service.recordDynamicPaginationQueue(queue,
                                                     source: source,
                                                     stage: .comicContent,
                                                     taskID: taskID,
                                                     requestURL: page.finalURL,
                                                     requestContextKey: requestContextKey)
            }
        }

        // 受限判定：脚本命中 VIP 文案，或占位图之后的图片被站点截断。
        let locked = Self.isLockedOutput(text)
        let notice = locked ? Self.lockedNotice(from: text) : nil

        if images.isEmpty {
            // 受限且一张真实图都没有：这是「需要登录」，不是「解析失败」。
            if locked {
                return ComicContentResult(content: ComicChapterContent(sourceId: source.sourceURL,
                                                                      comicId: comicKey,
                                                                      chapterId: chapterKey,
                                                                      chapterName: chapter.name,
                                                                      imageURLs: [],
                                                                      isLocked: true,
                                                                      lockedNotice: notice),
                                          error: .locked(notice: notice ?? Self.defaultLockedNotice))
            }
            return ComicContentResult(error: .emptyImageList)
        }

        return ComicContentResult(content: ComicChapterContent(sourceId: source.sourceURL,
                                                              comicId: comicKey,
                                                              chapterId: chapterKey,
                                                              chapterName: chapter.name,
                                                              imageURLs: images,
                                                              imageHeaders: imageHeaders.isEmpty ? nil : imageHeaders,
                                                              isLocked: locked,
                                                              lockedNotice: notice))
    }

    private func recordHealth(_ result: ComicContentResult,
                              source: BookSource,
                              started: Date) {
        let latency = max(0, Int(Date().timeIntervalSince(started) * 1000))
        let outcome: BookSourceHealthOutcome
        if let error = result.error {
            switch error {
            case .locked:
                outcome = .ignored(.authentication)
            case .chapterNotFound:
                outcome = .ignored(.emptyContent)
            case .requestFailed(let detail):
                outcome = BookSourceHealthClassifier.outcome(forMessage: detail,
                                                             feature: .comicContent)
            case .missingComicId, .missingChapterId:
                outcome = .failure(.ruleMismatch)
            case .invalidResponse, .emptyImageList:
                outcome = .failure(.emptyContent)
            }
        } else if result.content?.isLocked == true {
            outcome = .ignored(.authentication)
        } else {
            outcome = .success(latencyMs: latency)
        }
        BookSourceHealthManager.shared.record(sourceID: source.id,
                                              feature: .comicContent,
                                              outcome: outcome)
    }

    // MARK: - 规则求值

    /// 网页上下文正文（`@webjs:`）：在页面里跑脚本，把输出按图片列表解析。
    ///
    /// 这条链路与小说正文完全同源（同一个 `WebContextService`、同一套 Cookie 策略、
    /// 同一套超时与回放），区别只在最后一步：漫画把输出抽成图片地址，
    /// 小说把输出当正文文本。
    ///
    /// `nextContentUrl` 在 `@webjs:` 规则下不参与分页：脚本自己负责取全所有图片
    ///（页面上下文里的分页规则普遍是脚本内循环，逐页再开网页既慢又容易错）。
    private func webContextContent(rule: WebContextRule,
                                   chapter: RemoteChapter,
                                   book: RemoteBook,
                                   source: BookSource,
                                   taskID: UUID? = nil,
                                   requestContextKey: String = "") async -> ComicContentResult {
        // 章节地址可能是 POST 模板（`地址,{method,body}`）：先按书源规则展开成真实地址，
        // 再交给网页上下文；展开失败时退回书籍页 / 书源首页。
        let chapterURL: String
        if chapter.url.isEmpty {
            chapterURL = ""
        } else if let spec = service.prepareRequest(chapter.url, source: source, base: chapter.requestSpec) {
            chapterURL = spec.url
        } else {
            chapterURL = ""
        }
        guard let pageURL = WebContextPage.resolve(chapterURL: chapterURL,
                                                   bookURL: book.bookURL,
                                                   sourceURL: source.sourceURL) else {
            return ComicContentResult(error: .requestFailed("章节地址为空或无法解析"))
        }
        let referer = book.bookURL.isEmpty ? source.sourceURL : book.bookURL
        let context = WebContextRunContext(
            pageURL: pageURL,
            referer: referer,
            source: source,
            book: ["name": book.name,
                   "author": book.author,
                   "bookUrl": book.bookURL,
                   "origin": book.bookURL],
            chapter: ["title": chapter.name, "url": chapter.url],
            pageTimeout: TimeInterval(BookSourceRuntime.shared.contentTimeout),
            scriptTimeout: TimeInterval(BookSourceRuntime.shared.jsTimeout),
            totalTimeout: TimeInterval(BookSourceRuntime.shared.contentTimeout) + 20,
            stage: .comicContent,
            taskID: taskID,
            requestContextKey: requestContextKey)

        let output: String
        do {
            output = try await WebContextService.shared.execute(rule: rule, context: context).text
        } catch {
            return ComicContentResult(error: .requestFailed(error.localizedDescription))
        }
        return Self.parse(raw: output,
                          chapter: chapter,
                          comicID: ComicSourceKind.stableComicKey(bookURL: book.bookURL),
                          chapterID: ComicSourceKind.stableChapterKey(chapter),
                          siteURL: source.sourceURL,
                          pageURL: pageURL)
    }

    /// 一次章节页请求的结果（文档、规则上下文、最终地址）。
    struct Page {
        var text: String
        var document: HTMLDocument
        var context: LegadoRuleContext
        var finalURL: String
    }

    /// 请求一页并构建规则上下文（与小说正文完全同源）。
    private func fetch(spec: LegadoRequestSpec,
                       source: BookSource,
                       referer: String?,
                       book: RemoteBook,
                       chapter: RemoteChapter,
                       taskID: UUID? = nil,
                       requestContextKey: String = "",
                       allowErrorBody: Bool = false) async -> Page? {
        let requestContext = LegadoRuleContext(
            source: source,
            baseURL: URL(string: spec.url),
            book: ["name": book.name,
                   "author": book.author,
                   "bookUrl": book.bookURL,
                   "origin": book.bookURL],
            chapter: ["title": chapter.name, "url": chapter.url],
            stage: .comicContent,
            taskID: taskID,
            requestContextKey: requestContextKey)
        let response: BookSourceResponse
        do {
            response = try await service.fetchRawPage(
                spec: spec,
                source: source,
                referer: referer,
                timeout: BookSourceRuntime.shared.contentTimeout,
                context: requestContext
            )
        } catch BookSourceNetworkError.emptyResponse {
            // 章节页取不到时，JS 规则仍可能只靠独立接口拿图（图片接口与章节页分离的站点）。
            // 给脚本一个空 result 继续执行，而不是直接失败。
            response = BookSourceResponse(data: Data(),
                                          text: "",
                                          finalURL: URL(string: spec.url) ?? URL(fileURLWithPath: "/"),
                                          statusCode: 200)
        } catch let error as BookSourceNetworkError {
            // 章节接口用签名头单独请求时，书源脚本自己会再取一次正文（漫蛙等）：
            // 带响应体的 HTTP 错误仍交给脚本求值，由脚本决定是否能拿到图片。
            if allowErrorBody, let failure = error.httpFailure,
               let body = failure.responseBody,
               !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
               let finalURL = URL(string: failure.finalURL) ?? URL(string: spec.url) {
                response = BookSourceResponse(data: Data(body.utf8), text: body,
                                              finalURL: finalURL, statusCode: failure.statusCode)
            } else {
                return nil
            }
        } catch {
            return nil
        }
        let document = HTMLDocument.parse(response.text)
        var context = requestContext
        context.baseURL = response.finalURL
        return Page(text: response.text,
                    document: document,
                    context: context,
                    finalURL: response.finalURL.absoluteString)
    }

    /// 执行 `ruleContent.content`，拿到规则输出（HTML / 文本 / JSON 字符串）。
    ///
    /// 响应体本身是 JSON 时把原文交给脚本（接口型漫画源的 `src` / `result` 就是它）；
    /// HTML 响应不传 text，避免选择器落空时把整页 HTML 当图片列表。
    private func evaluate(_ rule: String, page: Page) -> String {
        let trimmed = page.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let isJSONBody = trimmed.hasPrefix("{") || trimmed.hasPrefix("[")
        let values = LegadoRuleEngine.values(rule,
                                             in: page.document,
                                             context: page.context,
                                             text: isJSONBody ? page.text : nil)
        return values.joined(separator: "\n")
    }

    // MARK: - 输出解析

    /// 把规则输出解析成图片列表 / 受限 / 失败。
    ///
    /// - Parameter pageURL: 相对图片地址的基准（章节页地址）；缺省按书源地址解析。
    static func parse(raw: String,
                      chapter: RemoteChapter,
                      comicID: String,
                      chapterID: String,
                      siteURL: String,
                      pageURL: String? = nil) -> ComicContentResult {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else {
            return ComicContentResult(error: .emptyImageList)
        }

        let base = pageURL?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let resolvedBase = base.isEmpty ? siteURL : base

        // 1) 按结构抽图片地址（HTML / JSON / 地址行都认），顺序即分镜顺序。
        let references = ComicImageListExtractor.imageReferences(fromRaw: text,
                                                                 baseURL: resolvedBase)
        let images = references.map(\.url)
        var imageHeaders: [String: [String: String]] = [:]
        for reference in references where !reference.headers.isEmpty {
            imageHeaders[reference.url] = reference.headers
        }

        // 2) 受限判定：脚本命中 VIP 文案。
        let locked = isLockedOutput(text)
        let notice = locked ? lockedNotice(from: text) : nil

        if images.isEmpty {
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
                                          imageHeaders: imageHeaders.isEmpty ? nil : imageHeaders,
                                          isLocked: locked,
                                          lockedNotice: notice)
        return ComicContentResult(content: content)
    }

    /// 从 HTML / 纯文本里按出现顺序取 `<img src>`（保留给旧调用方与测试）。
    static func extractImageSources(from text: String) -> [String] {
        ComicImageListExtractor.htmlImageSources(from: text)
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
