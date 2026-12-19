import Foundation

/// 通用「漫画图片列表」提取。
///
/// 阅读 3.0 没有规定 `ruleContent.content` 的输出形态，真实书源里同时存在：
/// - `<img src="…">` 拼成的 HTML（最常见，含 data-src / data-original 懒加载写法）；
/// - JS 返回的 URL 数组（`["a.jpg", "b.jpg"]`）；
/// - JS / `@json:` 规则返回的 JSON（地址藏在不同的字段名下）；
/// - 一行一个地址的纯文本。
///
/// 这里只按**结构**判断，不认域名、不认书源 ID、不把任何站点的业务字段当固定字段：
/// 已知地址字段名只作为取值优先级提示，取不到时再递归扫全部值。
enum ComicImageListExtractor {

    /// 一条图片引用：地址 + 书源在 URL 后附带 `,{...}` 里声明的请求头。
    struct Reference: Equatable {
        let url: String
        let headers: [String: String]
    }

    /// 图片地址字段的常见命名（Legado 书源生态里的通用写法，不是某个站点专有）。
    static let urlFieldKeys = ["url", "src", "img", "image", "imageurl", "imgurl",
                               "srcurl", "path", "pic", "picture", "original", "origin", "href"]

    /// 懒加载属性：真实地址经常放在这些属性里，`src` 往往只是占位图。
    ///
    /// 顺序有意义：**先看懒加载属性，最后才退回 `src`**。
    /// 真实站点常见写法是 `src="../assets/img-default.jpg" data-original="https://cdn/…/1.jpg"`，
    /// 先取 `src` 会把占位图当成第一张分镜。
    static let lazyAttributes = ["data-original", "data-actualsrc", "data-lazy-src",
                                 "data-real-src", "data-echo", "data-src", "data-url",
                                 "src", "data-srcset", "srcset"]

    /// 占位 / 装饰图特征：站点用来顶位的 loading 图、1px 图、试看提示图。
    ///
    /// 只收「文件名自身就表明不是内容图」的写法，避免误杀正常分镜
    /// （例如单独的 `default` 太宽泛，故意不收）。
    static let placeholderMarkers = ["/skin/images/shikan", "placeholder", "no-image", "noimage",
                                     "blank.gif", "blank.png", "spacer.gif", "loading.gif",
                                     "lazyload.gif", "grey.gif", "transparent.png",
                                     "img-default", "-default.", "_default."]

    // MARK: - 入口

    /// 从规则输出里取有序图片地址。
    ///
    /// - Parameter baseURL: 解析相对地址用的基准（优先章节页地址，其次书源地址）。
    static func imageURLs(fromRaw raw: String, baseURL: String) -> [String] {
        imageReferences(fromRaw: raw, baseURL: baseURL).map(\.url)
    }

    /// 与 `imageURLs` 相同的提取顺序，额外保留每个地址自带的请求头。
    ///
    /// 阅读 3.0 的图片规则会用 `url + ',' + JSON.stringify({headers:...})`
    /// 给图床声明 Referer/UA。这里必须拆掉选项再作为图片地址，否则请求会带着
    /// 整段 JSON 去访问，表现为「正文一张图都显示不出来」。
    static func imageReferences(fromRaw raw: String, baseURL: String) -> [Reference] {
        var seen = Set<String>()
        var output: [Reference] = []
        for candidate in candidates(fromRaw: raw) {
            let spec = LegadoRequestSpec.parse(candidate)
            guard let url = resolve(spec.url, baseURL: baseURL) else { continue }
            guard !isPlaceholder(url) else { continue }
            guard seen.insert(url).inserted else { continue }
            output.append(Reference(url: url, headers: spec.headers))
        }
        return output
    }

    /// 只取候选地址，不做归一化：调用方需要跨页合并时先合并候选、再统一归一化。
    static func candidates(fromRaw raw: String) -> [String] {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return [] }

        let html = htmlImageSources(from: text)
        if !html.isEmpty { return html }

        let json = jsonImageReferences(from: text)
        if !json.isEmpty { return json }

        return plainTextReferences(from: text)
    }

    /// 归一化 + 过滤 + 保序去重。
    static func normalized(_ candidates: [String], baseURL: String) -> [String] {
        var seen = Set<String>()
        var output: [String] = []
        for raw in candidates {
            guard let url = resolve(raw, baseURL: baseURL) else { continue }
            guard !isPlaceholder(url) else { continue }
            guard seen.insert(url).inserted else { continue }
            output.append(url)
        }
        return output
    }

    /// 多页（`nextContentUrl`）合并：按页顺序拼接并去重，保持每页内部顺序。
    static func merged(_ pages: [[String]]) -> [String] {
        var seen = Set<String>()
        var output: [String] = []
        for page in pages {
            for url in page where seen.insert(url).inserted {
                output.append(url)
            }
        }
        return output
    }

    // MARK: - HTML

    /// 从 HTML 片段里按出现顺序取 `<img>` 地址。
    ///
    /// 用解析器而不是正则：属性顺序、单双引号、懒加载属性都能统一处理；
    /// 解析器拿不到节点（片段不完整 / 转义过）时再退回正则兜底。
    static func htmlImageSources(from text: String) -> [String] {
        var output: [String] = []
        let document = HTMLDocument.parse(text)
        let nodes = document.select("img")
        let scanned = scannedImageValues(from: text)
        for (index, node) in nodes.enumerated() {
            var resolved = imageAttribute(of: node)
            // 未转义 JSON 引号会让属性在 `,{` 处被截断；按同一顺序的扫描结果补回完整选项。
            if let value = resolved, Self.looksTruncatedURLOptions(value),
               index < scanned.count, let full = scanned[index] {
                resolved = full
            }
            if let value = resolved, !value.isEmpty {
                output.append(value)
            }
        }
        if !output.isEmpty { return output }
        return regexImageSources(from: text)
    }

    /// 扫描 `<img>` 上的图片属性。
    ///
    /// 书源 JS 常直接拼 `<img src="URL,{"headers":{"Referer":"..."}}">`，
    /// JSON 里的双引号没有做 HTML 转义，交给标准解析器会在第一个引号处截断。
    /// 这里对 `,{...}` 做括号配对，保证整段选项完整取出后再交给 LegadoRequestSpec。
    private static func scannedImageValues(from text: String) -> [String?] {
        guard text.range(of: "<img", options: .caseInsensitive) != nil else { return [] }
        var output: [String?] = []
        var searchStart = text.startIndex
        while searchStart < text.endIndex,
              let open = text.range(of: "<img", options: .caseInsensitive,
                                    range: searchStart..<text.endIndex) {
            guard let close = text[open.upperBound...].firstIndex(of: ">") else { break }
            let tag = String(text[open.lowerBound...close])
            output.append(scannedAttributeValue(in: tag))
            searchStart = text.index(after: close)
        }
        return output
    }

    private static func looksTruncatedURLOptions(_ value: String) -> Bool {
        guard value.contains(",{") else { return false }
        return !value.hasSuffix("}")
    }

    private static func scannedAttributeValue(in tag: String) -> String? {
        for key in lazyAttributes where key != "srcset" && key != "data-srcset" {
            var searchStart = tag.startIndex
            while let range = tag.range(of: key, options: .caseInsensitive,
                                        range: searchStart..<tag.endIndex) {
                searchStart = range.upperBound
                // `src` 不能命中 `data-src` 的后半段；属性名左侧必须是空白。
                if range.lowerBound > tag.startIndex {
                    let previous = tag[tag.index(before: range.lowerBound)]
                    if !previous.isWhitespace { continue }
                }
                var cursor = range.upperBound
                while cursor < tag.endIndex, tag[cursor].isWhitespace {
                    cursor = tag.index(after: cursor)
                }
                guard cursor < tag.endIndex, tag[cursor] == "=" else { continue }
                cursor = tag.index(after: cursor)
                while cursor < tag.endIndex, tag[cursor].isWhitespace {
                    cursor = tag.index(after: cursor)
                }
                guard cursor < tag.endIndex, tag[cursor] == "\"" || tag[cursor] == "'" else {
                    return nil
                }
                let quote = tag[cursor]
                let valueStart = tag.index(after: cursor)
                var index = valueStart
                while index < tag.endIndex {
                    if tag[index] == "," {
                        var optionStart = tag.index(after: index)
                        while optionStart < tag.endIndex, tag[optionStart].isWhitespace {
                            optionStart = tag.index(after: optionStart)
                        }
                        if optionStart < tag.endIndex, tag[optionStart] == "{",
                           let optionEnd = balancedBraceEnd(in: tag, from: optionStart) {
                            let value = String(tag[valueStart..<optionEnd])
                            return HTMLEntity.decode(value)
                        }
                    }
                    if tag[index] == quote {
                        let value = String(tag[valueStart..<index])
                        return value.isEmpty ? nil : HTMLEntity.decode(value)
                    }
                    index = tag.index(after: index)
                }
                return nil
            }
        }
        return nil
    }

    /// 从 `{` 开始找到配对的 `}`（含），跳过 JSON 字符串里的括号与转义。
    private static func balancedBraceEnd(in text: String,
                                         from start: String.Index) -> String.Index? {
        var depth = 0
        var quote: Character?
        var escaped = false
        var index = start
        while index < text.endIndex {
            let character = text[index]
            if let activeQuote = quote {
                if escaped {
                    escaped = false
                } else if character == "\\" {
                    escaped = true
                } else if character == activeQuote {
                    quote = nil
                }
            } else if character == "\"" || character == "'" {
                quote = character
            } else if character == "{" {
                depth += 1
            } else if character == "}" {
                depth -= 1
                if depth == 0 { return text.index(after: index) }
            }
            index = text.index(after: index)
        }
        return nil
    }

    /// 取一个 `<img>` 节点上最像「真实图片地址」的属性值。
    static func imageAttribute(of node: HTMLNode) -> String? {
        for key in lazyAttributes where key != "srcset" && key != "data-srcset" {
            if let value = node.attribute(key)?.trimmingCharacters(in: .whitespacesAndNewlines),
               !value.isEmpty, !value.hasPrefix("data:") {
                return value
            }
        }
        // `srcset="a.jpg 1x, b.jpg 2x"`：取第一个候选。
        for key in ["data-srcset", "srcset"] {
            if let raw = node.attribute(key)?.trimmingCharacters(in: .whitespacesAndNewlines),
               let first = raw.components(separatedBy: ",").first {
                let value = first.components(separatedBy: " ").first ?? first
                if !value.isEmpty { return value }
            }
        }
        return nil
    }

    private static func regexImageSources(from text: String) -> [String] {
        let attributes = lazyAttributes
            .map { NSRegularExpression.escapedPattern(for: $0) }
            .joined(separator: "|")
        let pattern = "<img[^>]+(?:\(attributes))\\s*=\\s*[\"']([^\"']+)[\"']"
        guard let regex = try? NSRegularExpression(pattern: pattern,
                                                   options: [.caseInsensitive]) else { return [] }
        let range = NSRange(location: 0, length: (text as NSString).length)
        return regex.matches(in: text, range: range).compactMap { match in
            guard match.numberOfRanges > 1, let captured = Range(match.range(at: 1), in: text) else {
                return nil
            }
            let value = String(text[captured])
            return value.isEmpty || value.hasPrefix("data:") ? nil : value
        }
    }

    // MARK: - JSON

    /// 从 JSON 输出里递归收集图片地址：数组字符串、对象字段、嵌套结构都认。
    static func jsonImageReferences(from text: String) -> [String] {
        guard text.hasPrefix("[") || text.hasPrefix("{"),
              let data = text.data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
        else { return [] }
        return collect(root).filter(isImageReference)
    }

    private static func collect(_ value: Any) -> [String] {
        if let string = value as? String { return [string] }
        if let array = value as? [Any] { return array.flatMap { collect($0) } }
        if let dict = value as? [String: Any] {
            // 先按通用地址字段取，命中即返回：图片对象通常还有其他字段（宽高、序号），
            // 全部扫一遍会把 `name`、`id` 之类的值也当成地址。
            let lowered = Dictionary(dict.map { ($0.key.lowercased(), $0.value) },
                                     uniquingKeysWith: { first, _ in first })
            for key in urlFieldKeys {
                if let child = lowered[key] {
                    let refs = collect(child).filter(isImageReference)
                    if !refs.isEmpty { return refs }
                }
            }
            // 字段名不标准时按顺序扫全部值，交给 `isImageReference` 判定像不像地址。
            return dict.keys.sorted().flatMap { collect(dict[$0]!) }
        }
        return []
    }

    // MARK: - 纯文本

    /// 一行一个地址（`@json:$.images[*]`、JS 返回数组被引擎拼成换行文本时都是这种形态）。
    static func plainTextReferences(from text: String) -> [String] {
        text.components(separatedBy: .newlines)
            .flatMap { line -> [String] in
                // 有些书源把地址拼在一行里用逗号/空格分隔，只在像地址时才拆。
                let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { return [] }
                if trimmed.contains(" ") { return trimmed.components(separatedBy: " ") }
                return [trimmed]
            }
            .filter(isImageReference)
    }

    /// 是否像一条图片地址：有图片扩展名，或以 http(s) / 协议相对 / 站内绝对路径开头。
    static func isImageReference(_ raw: String) -> Bool {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, value.count <= 2048 else { return false }
        guard !value.contains(where: { $0.isWhitespace || $0.isNewline }) else { return false }
        let lower = value.lowercased()
        if lower.hasPrefix("data:") || lower.hasPrefix("javascript:") || lower.hasPrefix("about:")
            || lower.hasPrefix("blob:") || lower.hasPrefix("#") {
            return false
        }
        let extensions = [".jpg", ".jpeg", ".png", ".webp", ".gif", ".bmp", ".avif", ".jxl", ".svg"]
        let path = lower.components(separatedBy: "?").first ?? lower
        if extensions.contains(where: { path.hasSuffix($0) }) { return true }
        if lower.hasPrefix("http://") || lower.hasPrefix("https://") || lower.hasPrefix("//") {
            return true
        }
        return value.hasPrefix("/") && value.count > 3
    }

    // MARK: - 地址归一化

    /// 把规则给出的地址变成可直接请求的绝对地址。
    ///
    /// 覆盖：HTML 实体（`&amp;`）、JSON 转义（`\/`）、协议相对、站内绝对、
    /// `./` 与 `../` 相对目录、带空格等非法字符、`data:` 内联图。
    static func resolve(_ raw: String, baseURL: String) -> String? {
        // 地址可能带阅读 3.0 的 `,{method,headers,...}` 选项，先拆出真正的 URL。
        let stripped = LegadoRequestSpec.parse(raw).url
        var value = HTMLEntity.decode(stripped).trimmingCharacters(in: .whitespacesAndNewlines)
        value = value.replacingOccurrences(of: "\\/", with: "/")
        // 规则里偶尔会把地址再用引号包一层（`'https://…'` / `"https://…"`）。
        value = value.trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
        guard !value.isEmpty else { return nil }
        let lower = value.lowercased()
        if lower.hasPrefix("data:") || lower.hasPrefix("javascript:")
            || lower.hasPrefix("about:") || lower.hasPrefix("blob:") {
            return nil
        }
        if value.hasPrefix("//") { return "https:" + encodeIllegalCharacters(value) }
        if lower.hasPrefix("http://") || lower.hasPrefix("https://") {
            return encodeIllegalCharacters(value)
        }
        guard let base = URL(string: baseURL) else { return nil }
        // `URL(string:relativeTo:)` 负责 ./ ../ 与站内绝对路径的补全。
        guard let resolved = URL(string: value, relativeTo: base)?.absoluteString else { return nil }
        return encodeIllegalCharacters(resolved)
    }

    /// 只处理「空格等 URL 里不允许的字符」，不重编码已存在的 `%XX`。
    private static func encodeIllegalCharacters(_ value: String) -> String {
        guard value.contains(where: { $0 == " " || $0 == "\n" || $0 == "\t" }) else { return value }
        return value.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? value
    }

    /// 是否占位图（试看提示 / loading / 1px 占位）。
    static func isPlaceholder(_ url: String) -> Bool {
        let lower = url.lowercased()
        return placeholderMarkers.contains { lower.contains($0) }
    }
}
