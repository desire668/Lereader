import Foundation
import ImageIO

/// 真实漫画书源端到端检查（联网，不属于离线测试）。
///
/// 走的是 App 里同一条链路：`BookSourceService.search` → `detail`（含目录）
/// → `ComicContentService.content`（图片列表）→ 用图片请求策略真的下载一张。
///
/// 用法：tools/source-compat/live-comic.sh <书源JSON路径> [关键词] [源名称过滤]
@main
struct LiveComicChecks {
    static var passed = 0
    static var failed = 0

    static func check(_ name: String, _ ok: Bool, _ detail: String = "") {
        if ok {
            passed += 1
            print("  ✓ \(name)\(detail.isEmpty ? "" : " — \(detail)")")
        } else {
            failed += 1
            print("  ✗ \(name)\(detail.isEmpty ? "" : " — \(detail)")")
        }
    }

    static func main() async {
        let args = CommandLine.arguments
        let path = args.count > 1 ? args[1] : "tools/source-compat/fixtures/source-1174.json"
        let keyword = args.count > 2 ? args[2] : "海贼"
        let nameFilter = args.count > 3 ? args[3] : ""
        // 规则引擎是小说 / 漫画共用的：`novel` 参数把文本书源也拉进来做回归。
        let includeNovel = args.count > 4 && args[4] == "novel"

        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
              let json = (try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])) else {
            print("无法读取书源 JSON：\(path)")
            exit(2)
        }
        let rawSources: [[String: Any]] = (json as? [[String: Any]]) ?? (json as? [String: Any]).map { [$0] } ?? []
        let sources = rawSources.compactMap { item -> BookSource? in
            guard let raw = try? JSONSerialization.data(withJSONObject: item),
                  let name = item["bookSourceName"] as? String,
                  let url = item["bookSourceUrl"] as? String else { return nil }
            return BookSource(id: UUID(), name: name, group: "live", sourceURL: url,
                              type: item["bookSourceType"] as? Int ?? 0,
                              enabled: true, enabledExplore: true,
                              exploreURL: item["exploreUrl"] as? String ?? "",
                              searchURL: item["searchUrl"] as? String ?? "",
                              header: item["header"] as? String ?? "",
                              comment: "", weight: 0, lastUpdateTime: 0,
                              importedAt: Date(), collectionName: nil, rawJSON: raw)
        }.filter { source in
            (includeNovel || ComicSourceKind.isComic(source))
                && (nameFilter.isEmpty || source.name.contains(nameFilter))
                && !source.searchURL.isEmpty
        }

        print("真实漫画源检查：\(path)")
        print("漫画源 \(sources.count) 个，关键词「\(keyword)」\n")
        guard !sources.isEmpty else {
            print("没有可用的漫画源样本")
            exit(2)
        }

        for source in sources {
            print("▶ \(source.name)  \(source.sourceURL)")
            do {
                // `searchUrl` 由模板/脚本生成时，先把算出来的地址打出来：
                // 模板求值失败的第一现场就是这里（地址里残留 `{{` 或整段 JS）。
                if source.searchURL.contains("{{") {
                    let templateContext = LegadoRuleContext(source: source,
                                                            baseURL: URL(string: source.sourceURL),
                                                            variables: ["key": keyword, "page": "1"])
                    let expanded = LegadoRuleEngine.expandTemplates(source.searchURL,
                                                                    item: nil,
                                                                    document: nil,
                                                                    context: templateContext)
                    print("    模板展开：\((expanded ?? "<nil>").prefix(220))")
                    let spec = try BookSourceService.shared.searchRequest(keyword: keyword, source: source)
                    let clean = spec.url.contains("{{") ? "模板未求值" : "已求值"
                    print("    模板搜索地址（\(clean)）：\(spec.url.prefix(200))")
                }
                let books = try await BookSourceService.shared.search(keyword: keyword, source: source)
                check("搜索返回结果", !books.isEmpty, "\(books.count) 本")
                guard let book = books.first else { continue }
                print("    首本：\(book.name) / \(book.author) / \(book.bookURL)")

                let detail = try await BookSourceService.shared.detail(for: book, source: source)
                check("目录解析到章节", !detail.chapters.isEmpty,
                      "\(detail.chapters.count) 章，封面=\(detail.coverURL.isEmpty ? "空" : "有")"
                      + (detail.tocIssue.map { "，原因=\($0.rawValue)" } ?? "")
                      + (detail.tocFailure.map { "，错误=\($0.localizedDescription)" } ?? ""))
                let uniqueKeys = Set(detail.chapters.map { TocMerger.identity($0) }).count
                check("目录无重复章节", uniqueKeys == detail.chapters.count,
                      "唯一 \(uniqueKeys) / 共 \(detail.chapters.count)")
                if let pages = detail.tocPagination {
                    print("    目录分页：首页 1 + 追加 \(pages.additionalPages) 页，终止=\(pages.stop.rawValue)"
                          + (pages.hasMore ? "（还有更多）" : "")
                          + (pages.failedPages.isEmpty ? "" : "，失败 \(pages.failedPages.count) 页")
                          + (pages.skippedPages.isEmpty ? "" : "，跳过重复 \(pages.skippedPages.count) 页"))
                } else {
                    print("    目录分页：规则未配置 nextTocUrl（单页目录）")
                }
                guard let chapter = detail.chapters.first else { continue }
                print("    首章：\(chapter.name) / \(chapter.url)")

                if !ComicSourceKind.isComic(source) {
                    // 小说源：正文走文本链路，验证的是同一套规则引擎语义。
                    let chapterText = try await BookSourceService.shared.content(for: chapter,
                                                                                 book: book,
                                                                                 source: source)
                    let body = chapterText.text
                    check("正文解析出文本", body.count > 50, "\(body.count) 字")
                    print("    正文开头：\(body.prefix(50).replacingOccurrences(of: "\n", with: " "))")
                    continue
                }

                let result = await ComicContentService().content(for: chapter, book: book, source: source)
                let images = result.content?.imageURLs ?? []
                if let error = result.error {
                    print("    取图失败：\(error.errorDescription ?? "未知")")
                }
                check("章节解析出图片", !images.isEmpty, "\(images.count) 张")
                guard let firstImage = images.first else { continue }
                print("    首图：\(firstImage.prefix(120))")

                // 用与 App 相同的图片请求策略真的下一张，验证 Header / Referer 可用。
                let plan = ComicImageRequestPolicy.plan(
                    imageURL: firstImage,
                    sourceHeaders: BookSourceService.shared.resolvedHeaders(for: source),
                    sourceURL: source.sourceURL,
                    referer: chapter.url)
                var request = URLRequest(url: URL(string: firstImage)!)
                request.timeoutInterval = 20
                request.httpShouldHandleCookies = false
                for (name, value) in plan.headers {
                    request.setValue(value, forHTTPHeaderField: name)
                }
                var (imageData, response) = try await URLSession.shared.data(for: request)
                var status = (response as? HTTPURLResponse)?.statusCode ?? 0
                if status == 400 || status == 403 ||
                    ComicImageRequestPolicy.isHTMLResponse(
                        mimeType: (response as? HTTPURLResponse)?.mimeType,
                        bodyPrefix: imageData) {
                    var retry = URLRequest(url: URL(string: firstImage)!)
                    retry.timeoutInterval = 20
                    retry.httpShouldHandleCookies = false
                    for (name, value) in plan.retryHeaders {
                        retry.setValue(value, forHTTPHeaderField: name)
                    }
                    (imageData, response) = try await URLSession.shared.data(for: retry)
                    status = (response as? HTTPURLResponse)?.statusCode ?? 0
                }
                check("首图可下载", status == 200 && !imageData.isEmpty,
                      "HTTP \(status)，\(imageData.count) 字节")
                check("图片是字节而不是拦截页",
                      !ComicImageRequestPolicy.isHTMLResponse(mimeType: (response as? HTTPURLResponse)?.mimeType,
                                                               bodyPrefix: imageData))
                let decodable = CGImageSourceCreateWithData(imageData as CFData, nil).flatMap {
                    CGImageSourceCreateImageAtIndex($0, 0, nil)
                } != nil
                check("首图可解码", decodable)
            } catch {
                print("    链路异常：\(error.localizedDescription)")
                check("端到端链路可用", false, error.localizedDescription)
            }
            print("")
        }

        print("结果：\(passed) 通过，\(failed) 失败")
        exit(failed == 0 ? 0 : 1)
    }
}
