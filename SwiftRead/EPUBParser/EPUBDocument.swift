import Foundation
import UIKit

@MainActor
final class EPUBDocument: BookDocument {
    let bookID: UUID
    let displayTitle: String
    let format: BookFormat = .epub
    private(set) var chapters: [Chapter]
    let toc: [TOCItem]
    let metadata: EPUBMetadata
    let coverImageData: Data?

    /// 详情页用：目录标题优先取 OPF 的 TOC（真实目录），
    /// 回退到 spine 章节名（其中可能混有封面页的兜底标题）。
    var catalogTitles: [String] {
        toc.isEmpty ? chapters.map(\.title) : toc.map(\.title)
    }

    /// 详情页用的简介。OPF 里没有 `dc:description` 时返回 nil，由界面显示「暂无简介」。
    var summary: String? {
        let text = metadata.summary.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }

    private let zip: ZipArchive
    private let opfPath: String
    private let manifest: [String: OPFParser.ManifestItem]
    private let spineHrefs: [String]
    private let stylesheet: CSSStylesheet
    private let chapterIndexByPath: [String: Int]
    private var contentCache: [String: ChapterContent] = [:]
    private var imageCache: [String: UIImage] = [:]
    /// 全屏查看用的高清图缓存，条目很少，关闭查看器时清空。
    private var fullScreenImageCache: [String: UIImage] = [:]
    private var textPurifier: (@Sendable (String) -> String)?

    func setTextPurifier(_ purifier: ((String) -> String)?) {
        textPurifier = purifier
        // 规则变化后必须从原始 EPUB 内容重新解析，避免净化结果被二次处理。
        contentCache.removeAll()
    }

    var totalCharacters: Int { chapters.reduce(0) { $0 + $1.charCount } }

    init(bookID: UUID, url: URL, fallbackTitle: String, fallbackAuthor: String) throws {
        let archive = try ZipArchive(url: url)
        self.zip = archive
        self.bookID = bookID

        guard let containerXML = try? archive.string(for: "META-INF/container.xml"),
              let rootPath = Self.rootfilePath(in: containerXML) else {
            throw BookDocumentError.corruptedFile("缺少 container.xml")
        }
        self.opfPath = rootPath

        guard let opfString = try? archive.string(for: rootPath) else {
            throw BookDocumentError.corruptedFile("缺少 OPF 文件")
        }
        let opf = OPFParser()
        guard opf.parse(xml: opfString) else {
            throw BookDocumentError.corruptedFile("OPF 解析失败")
        }
        self.manifest = opf.manifest

        let spineHrefs = opf.spine.compactMap { id -> String? in
            guard let item = opf.manifest[id], !item.href.isEmpty else { return nil }
            return EPUBPath.resolve(item.href, relativeTo: rootPath)
        }
        guard !spineHrefs.isEmpty else {
            throw BookDocumentError.corruptedFile("EPUB 中没有可阅读的章节")
        }
        self.spineHrefs = spineHrefs

        // 合并所有 CSS
        let cssText = opf.manifest.values
            .filter { $0.mediaType.contains("css") || $0.href.lowercased().hasSuffix(".css") }
            .compactMap { try? archive.string(for: EPUBPath.resolve($0.href, relativeTo: rootPath)) }
            .joined(separator: "\n")
        self.stylesheet = CSSStylesheet(css: cssText)

        // 目录：EPUB3 nav 优先，回退到 NCX
        var rawTOC: [TOCItem] = []
        if let navItem = opf.manifest.values.first(where: {
            $0.properties.split(separator: " ").contains("nav") || $0.properties.contains("nav")
        }) {
            let navPath = EPUBPath.resolve(navItem.href, relativeTo: rootPath)
            if let navHTML = try? archive.string(for: navPath) {
                rawTOC = EPUBNavParser.parse(navHTML).map { item in
                    var copy = item
                    copy.href = EPUBPath.resolveHref(item.href, relativeTo: navPath)
                    return copy
                }
            }
        }
        if rawTOC.isEmpty, let tocID = opf.tocID, let ncxItem = opf.manifest[tocID] {
            let ncxPath = EPUBPath.resolve(ncxItem.href, relativeTo: rootPath)
            if let ncxData = try? archive.data(for: ncxPath) {
                rawTOC = NCXParser().parse(ncxData).map { item in
                    var copy = item
                    copy.href = EPUBPath.resolveHref(item.href, relativeTo: ncxPath)
                    return copy
                }
            }
        }

        // 目录标题异常修正规则（只改显示标题，不影响 href、章节索引与跳转）。
        if !rawTOC.isEmpty {
            rawTOC = rawTOC.map { item in
                var copy = item
                copy.title = DirectoryRuleStore.shared.applyTitleCorrections(item.title, scope: .epub)
                return copy
            }
        }

        var titleByPath: [String: String] = [:]
        var levelByPath: [String: Int] = [:]
        for item in rawTOC {
            let path = EPUBPath.split(item.href).path
            if titleByPath[path] == nil || EPUBPath.split(item.href).fragment.isEmpty {
                titleByPath[path] = item.title
                levelByPath[path] = item.level
            }
        }

        var indexByPath: [String: Int] = [:]
        var builtChapters: [Chapter] = []
        for (index, href) in spineHrefs.enumerated() {
            let path = EPUBPath.split(href).path
            indexByPath[path] = index
            let fallback = spineHrefs.count == 1 ? fallbackTitle : "第 \(index + 1) 节"
            let title = titleByPath[path]?.trimmed ?? fallback
            let estimate = (archive.entries[path]?.uncompressedSize ?? 0) / 3
            builtChapters.append(Chapter(index: index,
                                         title: title.isEmpty ? fallback : title,
                                         level: (levelByPath[path] ?? 0),
                                         charCount: estimate,
                                         href: href))
        }
        self.chapters = builtChapters
        self.chapterIndexByPath = indexByPath

        var mappedTOC = rawTOC.map { item -> TOCItem in
            var copy = item
            let path = EPUBPath.split(item.href).path
            copy.chapterIndex = indexByPath[path]
            return copy
        }
        if mappedTOC.isEmpty {
            mappedTOC = builtChapters.map { chapter in
                TOCItem(title: chapter.title, href: chapter.href ?? "", level: chapter.level, chapterIndex: chapter.index)
            }
        }
        self.toc = mappedTOC.filter { $0.chapterIndex != nil }

        var meta = opf.metadata
        if meta.title.isEmpty { meta.title = fallbackTitle }
        if meta.author.isEmpty { meta.author = fallbackAuthor }
        self.metadata = meta
        self.displayTitle = meta.title

        // 封面：依次尝试 EPUB3 cover-image、EPUB2 meta/guide、文件名启发式，并支持封面 XHTML 内嵌图片。
        let imageExtensions: Set<String> = ["jpg", "jpeg", "png", "gif", "webp", "heic"]
        func loadCoverData(_ href: String) -> Data? {
            let resolved = EPUBPath.resolve(href, relativeTo: rootPath)
            guard let data = try? archive.data(for: resolved) else { return nil }
            if UIImage(data: data) != nil { return data }

            let ext = (resolved as NSString).pathExtension.lowercased()
            guard ["xhtml", "html", "htm"].contains(ext),
                  let html = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) else {
                return nil
            }
            let patterns = [
                "(?is)<img[^>]+src\\s*=\\s*[\"']([^\"']+)[\"']",
                "(?is)<image[^>]+(?:xlink:href|href)\\s*=\\s*[\"']([^\"']+)[\"']"
            ]
            for pattern in patterns {
                guard let regex = try? NSRegularExpression(pattern: pattern) else { continue }
                guard let match = regex.firstMatch(in: html, range: NSRange(location: 0, length: (html as NSString).length)) else { continue }
                var src = (html as NSString).substring(with: match.range(at: 1))
                    .replacingOccurrences(of: "&amp;", with: "&")
                src = src.removingPercentEncoding ?? src
                let imagePath = EPUBPath.resolve(src, relativeTo: resolved)
                if let imageData = try? archive.data(for: imagePath), UIImage(data: imageData) != nil {
                    return imageData
                }
            }
            return nil
        }

        var coverCandidates: [String] = []
        if let cover = opf.manifest.values.first(where: { $0.properties.lowercased().contains("cover-image") }) {
            coverCandidates.append(cover.href)
        }
        if let id = opf.coverID, let item = opf.manifest[id] {
            coverCandidates.append(item.href)
        }
        if let guideCoverHref = opf.guideCoverHref {
            coverCandidates.append(guideCoverHref)
        }
        if let item = opf.manifest.values.first(where: { item in
            let id = item.id.lowercased()
            let href = item.href.lowercased()
            return item.mediaType.hasPrefix("image/") && (id.contains("cover") || href.contains("cover"))
        }) {
            coverCandidates.append(item.href)
        }
        if let item = opf.manifest.values.first(where: {
            let id = $0.id.lowercased()
            let href = $0.href.lowercased()
            return (id == "cover" || href.contains("cover")) &&
                imageExtensions.contains(($0.href as NSString).pathExtension.lowercased())
        }) {
            coverCandidates.append(item.href)
        }

        self.coverImageData = coverCandidates.lazy.compactMap { loadCoverData($0) }.first
    }

    func content(of chapterIndex: Int, includeChapterTitle: Bool) async throws -> ChapterContent {
        guard chapterIndex >= 0, chapterIndex < spineHrefs.count else {
            throw BookDocumentError.corruptedFile("章节不存在")
        }
        try Task.checkCancellation()
        let content = try parseContentSync(chapterIndex: chapterIndex, includeTitle: includeChapterTitle)
        chapters[chapterIndex].charCount = max(content.characterCount, 1)
        return content
    }

    func refreshContent(of chapterIndex: Int, includeChapterTitle: Bool) async throws -> ChapterContent {
        ChapterContentCacheRefresh.invalidate(chapterIndex: chapterIndex, in: &contentCache)
        return try await content(of: chapterIndex, includeChapterTitle: includeChapterTitle)
    }

    func search(query: String, progress: @escaping (Double) -> Void) async -> [SearchResult] {
        let trimmed = query.trimmed
        guard !trimmed.isEmpty else { return [] }
        var results: [SearchResult] = []
        let total = max(chapters.count, 1)

        for index in 0..<chapters.count {
            if Task.isCancelled { break }
            progress(Double(index) / Double(total))
            guard let content = try? await content(of: index, includeChapterTitle: true) else { continue }
            let text = content.plainText as NSString
            guard text.length > 0 else { continue }
            var searchRange = NSRange(location: 0, length: text.length)
            var matches = 0
            while searchRange.length > 0, matches < 30 {
                let found = text.range(of: trimmed, options: [.caseInsensitive], range: searchRange)
                if found.location == NSNotFound { break }
                results.append(SearchResult(chapterIndex: index,
                                            chapterTitle: chapters[index].title,
                                            location: found.location,
                                            length: found.length,
                                            snippet: TXTDocument.snippet(in: text, around: found),
                                            matchText: trimmed))
                matches += 1
                let next = NSMaxRange(found)
                if next >= text.length { break }
                searchRange = NSRange(location: next, length: text.length - next)
            }
            if results.count >= 300 { break }
        }
        progress(1)
        return results
    }

    func location(forHref href: String) -> (chapterIndex: Int, characterOffset: Int)? {
        let path = EPUBPath.split(href).path
        let fragment = EPUBPath.split(href).fragment
        guard let chapterIndex = chapterIndexByPath[path] else { return nil }
        guard !fragment.isEmpty else { return (chapterIndex, 0) }
        guard let content = try? parseContentSync(chapterIndex: chapterIndex, includeTitle: true) else {
            return (chapterIndex, 0)
        }
        return (chapterIndex, content.anchors[fragment] ?? 0)
    }

    private func parseContentSync(chapterIndex: Int, includeTitle: Bool) throws -> ChapterContent {
        let key = "\(chapterIndex)-\(includeTitle ? 1 : 0)"
        if let cached = contentCache[key] { return cached }

        let href = spineHrefs[chapterIndex]
        guard let html = try? zip.string(for: href) else { throw BookDocumentError.fileNotFound }
        let parser = XHTMLParser(stylesheet: stylesheet,
                                 maxImageWidth: 540,
                                 imageLoader: { [weak self] source in
                                     self?.imageResult(for: source, relativeTo: href)
                                         ?? .failed(source: source)
                                 },
                                 textTransform: textPurifier)
        let output = parser.parse(html)
        var attributed = output.attributed
        var anchors = output.anchors
        if includeTitle, !output.hasHeading, attributed.length > 0 {
            let title = chapters[chapterIndex].title
            if !title.isEmpty {
                let header = ChapterHeaderMarker.generatedHeader(title: title)
                if header.length > 0 {
                    let combined = NSMutableAttributedString(attributedString: header)
                    combined.append(attributed)
                    attributed = combined
                    anchors = anchors.mapValues { $0 + header.length }
                }
            }
        } else if includeTitle {
            // 把章节开头的 Logo 与标题段落标记为阅读器自己的标题组件，
            // 后续标题样式只作用于该组件，不触碰正文中的其它标题元素。
            let marked = NSMutableAttributedString(attributedString: attributed)
            if ChapterHeaderMarker.markExistingHeader(in: marked) {
                attributed = marked
            }
        }
        let content = ChapterContent(chapterIndex: chapterIndex,
                                     title: chapters[chapterIndex].title,
                                     attributed: attributed,
                                     plainText: attributed.string,
                                     anchors: anchors)
        if contentCache.count > 20 { contentCache.removeAll() }
        contentCache["\(chapterIndex)-\(includeTitle ? 1 : 0)"] = content
        return content
    }

    // MARK: - 图片

    /// 正文内联图：按需读取、按最长边降采样后缓存。
    private func imageResult(for source: String, relativeTo baseFile: String) -> XHTMLParser.ImageLoadResult {
        switch EPUBImageSource.resolve(source, baseFile: baseFile) {
        case .invalid:
            // 空 src、脚本伪协议等不是真正的图片引用，不占版面。
            return .ignored
        case .remote(let url):
            // EPUB 规范不允许外链图片，实际存在时也不可能离线读到，给出占位而不是静默丢弃。
            return .failed(source: url)
        case .inline(let data):
            guard let image = EPUBImageDecoder.decode(data, maxPixelSize: EPUBImageDecoder.inlineMaxPixelSize) else {
                return .failed(source: "data:image")
            }
            // 内嵌图没有可再次读取的路径，全屏查看直接用已解码的这张。
            return .loaded(image, source: nil)
        case .bundled(let key):
            let cacheKey = "\(key)|\(EPUBImageDecoder.inlineMaxPixelSize)"
            if let cached = imageCache[cacheKey] {
                return .loaded(cached, source: key)
            }
            guard let data = try? zip.data(for: key) else {
                return .failed(source: key)
            }
            guard let image = EPUBImageDecoder.decode(data, maxPixelSize: EPUBImageDecoder.inlineMaxPixelSize) else {
                return .failed(source: key)
            }
            if imageCache.count > 24 { imageCache.removeAll() }
            imageCache[cacheKey] = image
            return .loaded(image, source: key)
        }
    }

    /// 全屏查看时按需取更大的版本；读不到时返回 nil，由界面沿用内联图。
    func image(forResolvedKey key: String, maxPixelSize: Int) async -> UIImage? {
        let cacheKey = "\(key)|\(maxPixelSize)"
        if let cached = fullScreenImageCache[cacheKey] { return cached }
        guard let data = try? zip.data(for: key),
              let image = EPUBImageDecoder.decode(data, maxPixelSize: maxPixelSize) else { return nil }
        if fullScreenImageCache.count > 4 { fullScreenImageCache.removeAll() }
        fullScreenImageCache[cacheKey] = image
        return image
    }

    /// 关闭全屏查看后释放高清缓存。
    func releaseFullScreenImages() {
        fullScreenImageCache.removeAll()
    }

    static func rootfilePath(in containerXML: String) -> String? {
        if let regex = try? NSRegularExpression(pattern: "full-path\\s*=\\s*[\"']([^\"']+)[\"']") {
            let ns = containerXML as NSString
            if let match = regex.firstMatch(in: containerXML, range: NSRange(location: 0, length: ns.length)) {
                return ns.substring(with: match.range(at: 1)).removingPercentEncoding
            }
        }
        return nil
    }
}
