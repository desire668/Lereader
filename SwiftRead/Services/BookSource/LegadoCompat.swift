import Foundation

// MARK: - 阅读 3.0 规则兼容辅助

/// 书源请求模板（搜索、分类、正文分页共用）。
///
/// 阅读 3.0 允许在 URL 后追加一段 JSON 选项，例如：
/// `https://a.com/s?q={{key}},{"method":"POST","body":"keyword={{key}}","charset":"gbk"}`
/// 这里把这层语法拆出来，避免字符串截取。
struct LegadoRequestSpec: Hashable, Codable, Sendable {
    var url: String
    var method: String = "GET"
    var body: String?
    var charset: String?
    var headers: [String: String] = [:]
    /// 响应体后处理脚本（部分 Legado 书源用 bodyJs 做验证页回放 / 清洗）。
    var bodyJs: String?
    /// 传输失败重试次数。
    var retry: Int?
    /// URL 参数处理完成后的 JS 变换。
    var js: String?
    var type: String?
    var webView: Bool?
    var webJs: String?

    var hasRequestOptions: Bool {
        method != "GET" || body != nil || charset != nil || !headers.isEmpty
            || bodyJs != nil || (retry ?? 0) > 0 || js != nil
            || type != nil || webView == true || webJs != nil
    }

    /// 解析带选项的 URL 模板。
    static func parse(_ raw: String) -> LegadoRequestSpec {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        // 从后向前找能解析成 JSON 对象的 ",{" 位置，避免误切 URL 自身的逗号。
        var searchRange = trimmed.startIndex..<trimmed.endIndex
        while let range = trimmed.range(of: ",{", options: .backwards, range: searchRange) {
            let jsonPart = String(trimmed[range.upperBound...])
            // 书源里 `,{'headers':{...}}` 这种单引号写法很常见，先原样解析，失败再统一换引号。
            if let object = Self.jsonObject("{" + jsonPart) {
                return Self.requestSpec(url: String(trimmed[..<range.lowerBound]),
                                        options: object)
            }
            searchRange = trimmed.startIndex..<range.lowerBound
        }
        // 旧版本曾把整个请求模板当作普通 URL 解析，导致 `,{"headers":...}`
        // 被百分号编码。详情 / 目录地址已持久化时仍要能还原请求规格。
        if let comma = trimmed.lastIndex(of: ",") {
            let encoded = String(trimmed[trimmed.index(after: comma)...])
            if let decoded = encoded.removingPercentEncoding,
               decoded.hasPrefix("{") {
                if let object = Self.jsonObject(decoded) {
                    return Self.requestSpec(url: String(trimmed[..<comma]),
                                            options: object)
                }
            }
        }
        return LegadoRequestSpec(url: trimmed)
    }

    private static func requestSpec(url: String, options: [String: Any]) -> LegadoRequestSpec {
        var spec = LegadoRequestSpec(url: url)
        if let method = options["method"] as? String { spec.method = method.uppercased() }
        if let body = Self.bodyString(options["body"]) { spec.body = body }
        if let charset = options["charset"] as? String { spec.charset = charset }
        if let headers = options["headers"] as? [String: Any] {
            spec.headers = headers.reduce(into: [:]) { $0["\($1.key)"] = "\($1.value)" }
        }
        applyOptions(options, to: &spec)
        return spec
    }

    private static func jsonObject(_ text: String) -> [String: Any]? {
        if let data = text.data(using: .utf8),
           let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            return object
        }
        let normalized = text.replacingOccurrences(of: "'", with: "\"")
        guard let data = normalized.data(using: .utf8) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    /// `body` 既可能是字符串，也可能是 JSON 对象/数组（阅读 3.0 允许直接写对象，
    /// 松鹤阅读的章节接口就是这种写法）。对象形式必须序列化成 JSON 文本再发送。
    static func bodyString(_ value: Any?) -> String? {
        if let text = value as? String { return text }
        guard let value, JSONSerialization.isValidJSONObject(value),
              let data = try? JSONSerialization.data(withJSONObject: value) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    /// 从 `{url, method, body, headers, charset}` 对象构造请求（阅读 3.0 的 bookUrl 对象形式）。
    static func fromObject(_ object: [String: Any]) -> LegadoRequestSpec? {
        let urlKeys = ["url", "bookUrl", "href"]
        var url = ""
        for key in urlKeys {
            if let value = object[key] as? String, !value.isEmpty { url = value; break }
        }
        guard !url.isEmpty else { return nil }
        var spec = LegadoRequestSpec(url: url)
        if let method = object["method"] as? String { spec.method = method.uppercased() }
        if let body = bodyString(object["body"]) { spec.body = body }
        if let charset = object["charset"] as? String { spec.charset = charset }
        if let headers = object["headers"] as? [String: Any] {
            spec.headers = headers.reduce(into: [:]) { $0["\($1.key)"] = "\($1.value)" }
        }
        applyOptions(object, to: &spec)
        return spec
    }

    private static func applyOptions(_ object: [String: Any], to spec: inout LegadoRequestSpec) {
        if let bodyJs = object["bodyJs"] as? String, !bodyJs.isEmpty { spec.bodyJs = bodyJs }
        if let js = object["js"] as? String, !js.isEmpty { spec.js = js }
        if let type = object["type"] as? String, !type.isEmpty { spec.type = type }
        if let webJs = object["webJs"] as? String, !webJs.isEmpty { spec.webJs = webJs }
        if let retry = object["retry"] as? NSNumber {
            spec.retry = retry.intValue
        } else if let retry = object["retry"] as? String {
            spec.retry = Int(retry)
        }
        if let webView = object["webView"] as? Bool {
            spec.webView = webView
        } else if let webView = object["webView"] as? String {
            spec.webView = !webView.isEmpty && webView.lowercased() != "false"
        }
    }

    /// 规则返回的是「对象形式地址」时解析成请求；不是对象则返回 nil。
    static func objectSpec(from text: String) -> LegadoRequestSpec? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("{"), trimmed.hasSuffix("}") else { return nil }
        guard let data = trimmed.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        return fromObject(object)
    }

    /// 把 JSON 数组文本（`["a","b"]` 或 `[{url:...}]`）展开成多个请求。
    static func specs(fromJSONArray text: String) -> [LegadoRequestSpec] {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("["),
              let data = trimmed.data(using: .utf8),
              let array = try? JSONSerialization.jsonObject(with: data) as? [Any] else {
            return []
        }
        return array.compactMap { element in
            if let string = element as? String {
                return LegadoRequestSpec(url: string)
            }
            if let dict = element as? [String: Any] {
                return fromObject(dict)
            }
            return nil
        }
    }

    /// 替换 `{{key}}` / `{{page}}` 等变量。
    func expanded(keyword: String?, page: Int, source: BookSource) -> LegadoRequestSpec {
        var copy = self
        copy.url = LegadoTemplate.expand(url, keyword: keyword, page: page, source: source)
        if let body {
            copy.body = LegadoTemplate.expand(body, keyword: keyword, page: page, source: source)
        }
        if let bodyJs {
            copy.bodyJs = LegadoTemplate.expand(bodyJs, keyword: keyword, page: page, source: source)
        }
        if let js {
            copy.js = LegadoTemplate.expand(js, keyword: keyword, page: page, source: source)
        }
        if let webJs {
            copy.webJs = LegadoTemplate.expand(webJs, keyword: keyword, page: page, source: source)
        }
        copy.headers = headers.mapValues {
            LegadoTemplate.expand($0, keyword: keyword, page: page, source: source)
        }
        return copy
    }
}

/// 模板变量替换。
enum LegadoTemplate {
    /// 变量替换 + `{{...}}` 表达式求值。
    ///
    /// `searchUrl` 允许直接写成内联脚本（`{{(function(){ ... return url })()}}`）：
    /// 只做字面量替换的话，整段 JS 会被当成 URL 原文发出去，搜索必然是空结果。
    static func expandAll(_ text: String,
                          keyword: String?,
                          page: Int,
                          source: BookSource,
                          context: LegadoRuleContext) -> String {
        var output = expand(text, keyword: keyword, page: page, source: source)
        guard output.contains("{{") else { return output }
        if let expanded = LegadoRuleEngine.expandTemplates(output, item: nil, document: nil, context: context) {
            output = expanded
        }
        return output
    }

    static func expand(_ text: String, keyword: String?, page: Int, source: BookSource) -> String {
        var result = text
        result = result.replacingOccurrences(of: "{{page}}", with: "\(page)")
        result = result.replacingOccurrences(of: "{{baseUrl}}", with: source.sourceURL)
        result = result.replacingOccurrences(of: "{{sourceUrl}}", with: source.sourceURL)
        if let keyword {
            result = result.replacingOccurrences(of: "{{key}}", with: keyword)
            // 部分书源会写 {{key}} 的编码形式；统一按 URL 查询串规则编码，已编码的不会二次编码。
            let encoded = keyword.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? keyword
            result = result.replacingOccurrences(of: "{{keyEncode}}", with: encoded)
        }
        return result
    }
}

// MARK: - exploreUrl 解析

/// 发现页分类解析。
///
/// 阅读 3.0 的 `exploreUrl` 有三种合法写法，早期版本只处理了第一种，
/// 导致大量书源在发现页空白：
/// 1. 逐行 `分类名::地址`
/// 2. JSON 数组 `[{"title":"玄幻","url":"/sort/1/{{page}}.html"}]`
/// 3. 分组 JSON 数组 `[[{...}],[{...}]]`（每组一行）
enum LegadoExplore {

    static func isScript(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = trimmed.lowercased()
        return lower.hasPrefix("@js:") || lower.hasPrefix("<js>")
    }

    /// 从 exploreUrl 解析分类（不含 JS 分支）。
    static func categories(from raw: String, source: BookSource) -> [BookSourceCategory] {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        if trimmed.hasPrefix("[") || trimmed.hasPrefix("{") {
            if let items = parseJSONCategories(trimmed, source: source), !items.isEmpty {
                return items
            }
        }
        return parseLineCategories(trimmed, source: source)
    }

    private static func parseLineCategories(_ raw: String, source: BookSource) -> [BookSourceCategory] {
        var items: [BookSourceCategory] = []
        // 阅读 3.0 的 exploreUrl 支持两种分隔：换行，以及单行内的 `&&&`。
        // 书海阁等书源把全部分类写在一行用 `&&&` 串起来，只按换行切会退化成 1 个分类
        //（第一段的 `::` 之后全是 URL，后续分类被吞进同一个地址）。
        let lines = raw.replacingOccurrences(of: "&&&", with: "\n")
            .components(separatedBy: .newlines)
        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let parts = trimmed.components(separatedBy: "::")
            guard parts.count >= 2 else { continue }
            let name = parts[0].trimmingCharacters(in: .whitespaces)
            let url = parts[1...].joined(separator: "::").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else { continue }
            items.append(BookSourceCategory(name: name,
                                            url: url.isEmpty ? source.sourceURL : url))
        }
        return items
    }

    private static func parseJSONCategories(_ raw: String, source: BookSource) -> [BookSourceCategory]? {
        guard let data = raw.data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) else {
            return nil
        }
        var items: [BookSourceCategory] = []
        collectCategories(root, into: &items, source: source)
        return items
    }

    private static func collectCategories(_ node: Any, into items: inout [BookSourceCategory], source: BookSource) {
        if let array = node as? [Any] {
            for element in array {
                if let dict = element as? [String: Any] {
                    if let category = category(from: dict, source: source) {
                        items.append(category)
                    }
                } else if element is [Any] {
                    collectCategories(element, into: &items, source: source)
                }
            }
        } else if let dict = node as? [String: Any] {
            if let category = category(from: dict, source: source) {
                items.append(category)
            }
        }
    }

    /// 统一解析发现列表项。
    ///
    /// - `action` / `type: button` 是交互按钮，不是分类请求；不能把缺失的 url 回退成首页。
    /// - 显式 `url: ""` 是分组标题，保留为空以便界面只读展示。
    /// - 其他缺失 url 的旧书源仍保留首页回退兼容。
    static func category(from dict: [String: Any],
                         source: BookSource) -> BookSourceCategory? {
        let rawTitle = (dict["title"] as? String) ?? (dict["name"] as? String) ?? ""
        let title = rawTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { return nil }
        let rawURL = (dict["url"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let action = (dict["action"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let kind = ((dict["type"] as? String) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        let interactive = kind == "button" || !(action?.isEmpty ?? true)
        let url: String
        if interactive {
            url = ""
        } else if let rawURL {
            url = rawURL
        } else {
            url = source.sourceURL
        }
        return BookSourceCategory(name: title,
                                  url: url,
                                  action: action?.isEmpty == true ? nil : action)
    }
}

// MARK: - JSONPath

/// 阅读 3.0 的 JSON 规则子集：`$.a.b`、`$.a[0]`、`$.a[*].b`、`$.a.b[*]`。
/// 与 HTML 选择器分开实现，避免把 JSON 当文本用正则硬拆。
enum LegadoJSONPath {
    /// 取所有命中值（保持数组顺序）。
    static func values(_ path: String, in object: Any) -> [Any] {
        let tokens = tokenize(path)
        var current: [Any] = [object]
        for token in tokens {
            var next: [Any] = []
            for item in current {
                switch token {
                case .key(let name):
                    if let dict = item as? [String: Any], let value = dict[name] {
                        next.append(value)
                    }
                case .index(let index):
                    if let array = item as? [Any], index >= 0, index < array.count {
                        next.append(array[index])
                    }
                case .wildcard:
                    if let array = item as? [Any] { next.append(contentsOf: array) }
                    else if let dict = item as? [String: Any] { next.append(contentsOf: dict.values) }
                case .recursive(let name):
                    collectRecursive(name, in: item, into: &next)
                case .filter(let field, let value, let negate):
                    // 过滤表达式作用在数组上，保留匹配（或不匹配）的元素。
                    let pool: [Any]
                    if let array = item as? [Any] { pool = array }
                    else if let array = item as? [[String: Any]] { pool = array }
                    else { pool = [] }
                    for element in pool {
                        guard let dict = element as? [String: Any] else { continue }
                        let actual = LegadoJSONPath.stringify(dict[field] ?? "") ?? ""
                        let matched = actual == value
                        if matched != negate { next.append(dict) }
                    }
                }
            }
            current = next
        }
        return current
    }

    static func stringValues(_ path: String, in object: Any) -> [String] {
        values(path, in: object).compactMap(stringify)
    }

    static func stringify(_ value: Any) -> String? {
        switch value {
        case let s as String: return s
        case let n as NSNumber: return n.stringValue
        case is NSNull: return nil
        case let dict as [String: Any]:
            guard let data = try? JSONSerialization.data(withJSONObject: dict) else { return nil }
            return String(data: data, encoding: .utf8)
        case let array as [Any]:
            guard let data = try? JSONSerialization.data(withJSONObject: array) else { return nil }
            return String(data: data, encoding: .utf8)
        default: return "\(value)"
        }
    }

    private enum Token {
        case key(String)
        case index(Int)
        case wildcard
        case recursive(String)
        /// `[?(@.field == 'value')]`：字段过滤，negate 表示 `!=`
        case filter(String, String, Bool)
    }

    private static func tokenize(_ path: String) -> [Token] {
        var body = path
        if body.hasPrefix("$") { body.removeFirst() }
        var tokens: [Token] = []
        var buffer = ""
        var index = body.startIndex
        while index < body.endIndex {
            let ch = body[index]
            if ch == "." {
                if !buffer.isEmpty { tokens.append(.key(buffer)); buffer = "" }
                // `..name` 递归下降
                if body.index(after: index) < body.endIndex, body[body.index(after: index)] == "." {
                    index = body.index(index, offsetBy: 2)
                    var name = ""
                    while index < body.endIndex, body[index] != ".", body[index] != "[" {
                        name.append(body[index]); index = body.index(after: index)
                    }
                    if !name.isEmpty { tokens.append(.recursive(name)) }
                    continue
                }
            } else if ch == "[" {
                if !buffer.isEmpty { tokens.append(.key(buffer)); buffer = "" }
                guard let close = body[index...].firstIndex(of: "]") else { break }
                let inner = String(body[body.index(after: index)..<close])
                    .trimmingCharacters(in: CharacterSet(charactersIn: "'\""))
                if inner == "*" {
                    tokens.append(.wildcard)
                } else if inner.hasPrefix("?(") {
                    if let token = parseFilter(inner) { tokens.append(token) }
                } else if let number = Int(inner) {
                    tokens.append(.index(number))
                } else if !inner.isEmpty {
                    tokens.append(.key(inner))
                }
                index = close
            } else {
                buffer.append(ch)
            }
            index = body.index(after: index)
        }
        if !buffer.isEmpty { tokens.append(.key(buffer)) }
        return tokens
    }

    /// 解析 `?(@.field == 'value')` / `?(@.field != 'value')`。
    private static func parseFilter(_ inner: String) -> Token? {
        var body = inner
        if body.hasPrefix("?(") { body = String(body.dropFirst(2)) }
        if body.hasSuffix(")") { body = String(body.dropLast()) }
        let negate = body.contains("!=")
        let separator = negate ? "!=" : "=="
        let parts = body.components(separatedBy: separator)
        guard parts.count == 2 else { return nil }
        var field = parts[0].trimmingCharacters(in: .whitespaces)
        if field.hasPrefix("@.") { field = String(field.dropFirst(2)) }
        var value = parts[1].trimmingCharacters(in: .whitespaces)
        value = value.trimmingCharacters(in: CharacterSet(charactersIn: "'\""))
        guard !field.isEmpty else { return nil }
        return .filter(field, value, negate)
    }

    private static func collectRecursive(_ name: String, in node: Any, into output: inout [Any]) {
        if let dict = node as? [String: Any] {
            if let value = dict[name] { output.append(value) }
            for value in dict.values { collectRecursive(name, in: value, into: &output) }
        } else if let array = node as? [Any] {
            for element in array { collectRecursive(name, in: element, into: &output) }
        }
    }
}

// MARK: - 正文纯文本

extension HTMLNode {
    /// 带段落结构的纯文本：块级标签换行，`<br>` 换行，其余按行内文本拼接。
    /// 正文规则普遍用 `@html` 取内容，直接 `textContent` 会把所有段落粘成一行。
    var plainTextValue: String {
        var buffer = ""
        appendPlainText(to: &buffer)
        // 折叠多余空行，但保留段落分隔。
        var lines: [String] = []
        for raw in buffer.components(separatedBy: "\n") {
            let line = raw.replacingOccurrences(of: "\u{00A0}", with: " ")
                .trimmingCharacters(in: .whitespaces)
            if line.isEmpty {
                if lines.last?.isEmpty == false { lines.append("") }
            } else {
                lines.append(line)
            }
        }
        return lines.joined(separator: "\n").trimmingCharacters(in: .newlines)
    }

    private func appendPlainText(to buffer: inout String) {
        if isText {
            buffer += text
            return
        }
        let name = tag.lowercased()
        if name == "script" || name == "style" { return }
        if name == "br" {
            buffer += "\n"
            return
        }
        let blockTags: Set<String> = ["p", "div", "h1", "h2", "h3", "h4", "h5", "h6",
                                      "li", "tr", "blockquote", "section", "article", "dd", "dt"]
        let isBlock = blockTags.contains(name)
        if isBlock, !buffer.hasSuffix("\n") { buffer += "\n" }
        for child in children { child.appendPlainText(to: &buffer) }
        if isBlock, !buffer.hasSuffix("\n") { buffer += "\n" }
    }
}
