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
/// 阅读 3.0 的 `exploreUrl` 支持以下写法：
/// 1. 逐行 `分类名::地址`
/// 2. JSON 数组 `[{"title":"玄幻","url":"/sort/1/{{page}}.html"}]`
/// 3. 分组 JSON 数组 `[[{...}],[{...}]]`（每组一行）
/// 4. 返回上述数组的 JS 脚本，并可携带 `select` / `toggle` / `text` 等发现控件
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
        // 阅读 3.0 按 `&&`（含 `&&&`）或换行切分。书海阁等书源把全部分类写在一行，
        // 只按换行切会退化成 1 个分类，后续分类被吞进同一个地址。
        let lines = raw.replacingOccurrences(of: "&{2,}", with: "\n", options: .regularExpression)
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
        let root: Any
        if let data = raw.data(using: .utf8),
           let parsed = try? JSONSerialization.jsonObject(with: data,
                                                          options: [.fragmentsAllowed]) {
            root = parsed
        } else if let normalized = normalizeLenientJSON(raw),
                  let data = normalized.data(using: .utf8),
                  let parsed = try? JSONSerialization.jsonObject(with: data,
                                                                 options: [.fragmentsAllowed]) {
            root = parsed
        } else {
            return nil
        }
        return categories(fromJSONObject: root, source: source)
    }

    /// 把脚本或 JSON 返回的数组（允许嵌套分组）统一转成分类项。
    static func categories(fromJSONObject node: Any,
                           source: BookSource,
                           infoMap: [String: String]? = nil) -> [BookSourceCategory] {
        let info = infoMap ?? BookSourceVariableStore.shared.exploreInfo(for: source.sourceURL)
        var items: [BookSourceCategory] = []
        collectCategories(node, into: &items, source: source, infoMap: info)
        return items
    }

    private static func collectCategories(_ node: Any,
                                          into items: inout [BookSourceCategory],
                                          source: BookSource,
                                          infoMap: [String: String]) {
        if let array = node as? [Any] {
            for element in array {
                if let dict = element as? [String: Any] {
                    if let category = category(from: dict, source: source, infoMap: infoMap) {
                        items.append(category)
                    } else {
                        collectWrappedCategories(dict, into: &items,
                                                 source: source, infoMap: infoMap)
                    }
                } else if element is [Any] || element is [String: Any] {
                    collectCategories(element, into: &items, source: source, infoMap: infoMap)
                }
            }
        } else if let dict = node as? [String: Any] {
            if let category = category(from: dict, source: source, infoMap: infoMap) {
                items.append(category)
            } else {
                collectWrappedCategories(dict, into: &items, source: source, infoMap: infoMap)
            }
        }
    }

    private static func collectWrappedCategories(_ dict: [String: Any],
                                                   into items: inout [BookSourceCategory],
                                                   source: BookSource,
                                                   infoMap: [String: String]) {
        for key in ["data", "list", "items", "result"] {
            guard let nested = dict[key], nested is [Any] || nested is [String: Any] else {
                continue
            }
            collectCategories(nested, into: &items, source: source, infoMap: infoMap)
            break
        }
    }

    /// 统一解析发现列表项。
    ///
    /// - `button` / `select` / `toggle` / `text` 是发现页控件，不发起分类请求。
    /// - 显式 `url: ""` 是分组标题，保留为空以便界面只读展示。
    /// - 其他缺失 url 的旧书源仍保留首页回退兼容。
    static func category(from dict: [String: Any],
                         source: BookSource,
                         infoMap: [String: String]? = nil) -> BookSourceCategory? {
        let rawTitle = stringValue(dict["title"]) ?? stringValue(dict["name"]) ?? ""
        let title = rawTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { return nil }
        let rawURL = stringValue(dict["url"])?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let action = stringValue(dict["action"])?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let kind = (stringValue(dict["type"]) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        let hasAction = !(action?.isEmpty ?? true)
        let explicitControl = BookSourceCategoryControl(rawValue: kind)
        let control: BookSourceCategoryControl
        if let explicitControl {
            control = explicitControl
        } else if hasAction {
            // 旧书源省略 type、只写 action 时按按钮处理。
            control = .button
        } else {
            control = .url
        }
        let interactive = control != .url
        let url: String
        if interactive {
            url = ""
        } else if let rawURL {
            url = rawURL
        } else {
            url = source.sourceURL
        }
        let options: [String]
        if let rawOptions = dict["chars"] as? [Any] {
            options = rawOptions.compactMap { stringValue($0) }
        } else {
            options = []
        }
        let state = infoMap ?? BookSourceVariableStore.shared.exploreInfo(for: source.sourceURL)
        let preferred = state[title]?.isEmpty == false
            ? state[title]
            : stringValue(dict["default"])
        let selected: String?
        switch control {
        case .select, .toggle:
            if let preferred, options.isEmpty || options.contains(preferred) {
                selected = preferred
            } else {
                selected = options.first
            }
        case .text:
            selected = preferred
        case .url, .button:
            selected = nil
        }
        return BookSourceCategory(name: title,
                                  url: url,
                                  action: hasAction ? action : nil,
                                  control: control,
                                  options: options,
                                  selectedValue: selected)
    }

    private static func stringValue(_ value: Any?) -> String? {
        switch value {
        case let string as String:
            return string
        case let number as NSNumber:
            return number.stringValue
        default:
            return nil
        }
    }

    /// 阅读 3.0 的 Gson 默认会宽松解析单引号、未加引号的键和尾逗号。
    /// 静态 exploreUrl 不走 JS，这里做等价的语法归一化，避免把合法分类误判为 0 个。
    static func normalizeLenientJSON(_ input: String) -> String? {
        let chars = Array(input)
        var output = ""
        var quote: Character?
        var escaped = false
        var index = 0

        while index < chars.count {
            let char = chars[index]
            if let activeQuote = quote {
                if escaped {
                    if activeQuote == "'" {
                        if char == "'" {
                            output.append("'")
                        } else if char == "\"" {
                            output.append("\\\"")
                        } else {
                            output.append("\\")
                            output.append(char)
                        }
                    } else {
                        output.append("\\")
                        output.append(char)
                    }
                    escaped = false
                    index += 1
                    continue
                }
                if char == "\\" {
                    escaped = true
                    index += 1
                    continue
                }
                if char == activeQuote {
                    output.append("\"")
                    quote = nil
                    index += 1
                    continue
                }
                if activeQuote == "'" {
                    switch char {
                    case "\"": output.append("\\\"")
                    case "\n": output.append("\\n")
                    case "\r": output.append("\\r")
                    case "\t": output.append("\\t")
                    default: output.append(char)
                    }
                } else {
                    output.append(char)
                }
                index += 1
                continue
            }

            if char == "\"" || char == "'" {
                quote = char
                output.append("\"")
                index += 1
                continue
            }
            if char == "/", index + 1 < chars.count {
                if chars[index + 1] == "/" {
                    index += 2
                    while index < chars.count, chars[index] != "\n" { index += 1 }
                    output.append(" ")
                    continue
                }
                if chars[index + 1] == "*" {
                    index += 2
                    while index + 1 < chars.count,
                          !(chars[index] == "*" && chars[index + 1] == "/") {
                        index += 1
                    }
                    index = min(index + 2, chars.count)
                    output.append(" ")
                    continue
                }
            }
            if char == "," {
                var lookahead = index + 1
                while lookahead < chars.count,
                      chars[lookahead].isWhitespace {
                    lookahead += 1
                }
                if lookahead < chars.count,
                   chars[lookahead] == "]" || chars[lookahead] == "}" {
                    index += 1
                    continue
                }
            }
            if isIdentifierStart(char) {
                var end = index + 1
                while end < chars.count, isIdentifierPart(chars[end]) { end += 1 }
                var lookahead = end
                while lookahead < chars.count, chars[lookahead].isWhitespace { lookahead += 1 }
                if lookahead < chars.count, chars[lookahead] == ":" {
                    output.append("\"")
                    output.append(contentsOf: chars[index..<end])
                    output.append("\"")
                    index = end
                    continue
                }
            }
            output.append(char)
            index += 1
        }
        return quote == nil ? output : nil
    }

    private static func isIdentifierStart(_ char: Character) -> Bool {
        char == "_" || char == "$" || char.isLetter
    }

    private static func isIdentifierPart(_ char: Character) -> Bool {
        isIdentifierStart(char) || char.isNumber || char == "-"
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
        var output: [String] = []
        for value in values(path, in: object) {
            appendStringValues(value, to: &output)
        }
        return output
    }

    /// 数组在 Legado 规则里是逐项结果（最终按换行拼接），不能整段 JSON
    /// 当成一个字符串交给后续 JS；`split("\n")` 类规则依赖这里的展开。
    private static func appendStringValues(_ value: Any, to output: inout [String]) {
        if let array = value as? [Any] {
            for element in array {
                appendStringValues(element, to: &output)
            }
        } else if let text = stringify(value) {
            output.append(text)
        }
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
                // `.*` 是 Legado 书源常见的通配写法，和 `[*]` 等价。
                let next = body.index(after: index)
                if next < body.endIndex, body[next] == "*" {
                    tokens.append(.wildcard)
                    index = body.index(after: next)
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

// MARK: - 正文容器兜底

/// 当声明规则没有命中正文时，从页面结构里找出最可能的正文容器。
///
/// 只处理「规则失效 / 站点改版」这一种情况：优先选择段落断裂多、链接密度低、
/// 文本量大的容器，并排除导航、页脚、侧栏等页面外壳。找不到足够证据时返回 nil，
/// 绝不把整页导航当成正文。
enum LegadoContentFallback {
    private static let chromeTags: Set<String> = [
        "header", "nav", "footer", "aside", "script", "style", "form", "select"
    ]
    private static let candidateTags: Set<String> = [
        "div", "article", "section", "main", "td", "dd", "pre"
    ]

    static func text(in document: HTMLDocument) -> String? {
        var candidates: [(node: HTMLNode, text: String, score: Int)] = []
        for node in [document.root] + document.root.descendants() {
            let tag = node.tag.lowercased()
            guard candidateTags.contains(tag), !isInsideChrome(node) else { continue }
            let plain = contentText(of: node)
            guard plain.count >= minimumCharacters else { continue }
            let breaks = paragraphBreaks(in: node)
            guard breaks >= 3 else { continue }
            let linkLength = linkTextLength(in: node)
            // 链接密度必须按**整个容器**算：只算正文段落的长度会让带导航的整页
            // 容器看起来「链接占比很低」，正是「兜底把页头页脚当正文」的成因。
            let containerLength = node.plainTextValue.count
            guard Double(linkLength) / Double(max(containerLength, 1)) <= 0.2 else { continue }
            let score = plain.count + breaks * 40 - linkLength * 3
            candidates.append((node, plain, score))
        }
        guard !candidates.isEmpty else { return nil }

        // 同一段正文会同时命中父容器和子容器。取「文本量接近最高分、且层级最深」的节点：
        // 父容器只是多包了一层外壳，不因为它更长就胜出；反过来，如果子容器只覆盖
        // 正文的一部分，文本量会明显偏低，此时仍由父容器胜出。
        let best = candidates.max { $0.score < $1.score }!
        let viable = candidates.filter { Double($0.text.count) >= Double(best.text.count) * 0.6 }
        let deepest = viable.filter { candidate in
            !viable.contains { other in
                other.node !== candidate.node
                    && isDescendant(other.node, of: candidate.node)
            }
        }
        return (deepest.isEmpty ? [best] : deepest).max { $0.score < $1.score }?.text
    }

    /// 兜底正文的最小长度。
    ///
    /// 刻意保持很低的门槛：短章节、诗歌、人物介绍、只有几行的简介都可能只有几十字，
    /// 用固定 300 / 120 字会把它们判成「没有正文」，站点改版时整章直接报错。
    /// 真正的噪声由段落数、链接密度、页面外壳排除来挡，长度只负责挡掉空容器。
    private static let minimumCharacters = 50

    /// 取容器正文，并剥掉容器内部的页面外壳（页头、导航、页脚、侧栏）。
    private static func contentText(of node: HTMLNode) -> String {
        var buffer = ""
        appendContentText(node, to: &buffer)
        return normalize(buffer)
    }

    private static func appendContentText(_ node: HTMLNode, to buffer: inout String) {
        if node.isText {
            buffer += node.text
            return
        }
        let name = node.tag.lowercased()
        if chromeTags.contains(name) || name == "script" || name == "style" { return }
        if name == "br" {
            buffer += "\n"
            return
        }
        let blockTags: Set<String> = ["p", "div", "h1", "h2", "h3", "h4", "h5", "h6",
                                      "li", "tr", "blockquote", "section", "article",
                                      "dd", "dt", "pre"]
        let isBlock = blockTags.contains(name)
        if isBlock, !buffer.hasSuffix("\n") { buffer += "\n" }
        for child in node.children { appendContentText(child, to: &buffer) }
        if isBlock, !buffer.hasSuffix("\n") { buffer += "\n" }
    }

    /// 与 `plainTextValue` 相同的段落折叠，但作用在已剥离外壳的文本上。
    private static func normalize(_ buffer: String) -> String {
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

    private static func paragraphBreaks(in node: HTMLNode) -> Int {
        var count = 0
        for child in node.descendants() {
            let tag = child.tag.lowercased()
            if tag == "br" || tag == "p" || tag == "dd" || tag == "blockquote" {
                count += 1
            }
        }
        return count
    }

    private static func linkTextLength(in node: HTMLNode) -> Int {
        node.descendants()
            .filter { $0.tag == "a" }
            .reduce(0) { $0 + $1.plainTextValue.trimmingCharacters(in: .whitespacesAndNewlines).count }
    }

    private static func isInsideChrome(_ node: HTMLNode) -> Bool {
        var current: HTMLNode? = node
        while let candidate = current {
            if chromeTags.contains(candidate.tag.lowercased()) { return true }
            current = candidate.parent
        }
        return false
    }

    private static func isDescendant(_ node: HTMLNode, of ancestor: HTMLNode) -> Bool {
        var current = node.parent
        while let parent = current {
            if parent === ancestor { return true }
            current = parent.parent
        }
        return false
    }
}

// MARK: - 简介文本规整

/// 书籍简介常同时混有 HTML、字面量转义和网页空白：
/// - `@html` 规则会留下 `<br>` / `<p>`；
/// - JSON 接口会把换行返回成 `\\n`；
/// - 部分规则用 `/n` 代替换行，或插入零宽字符占位。
///
/// 这里只做展示层规整，不改原始规则与缓存。不能用 `jsoupText`——它会把所有空白
/// 折叠成空格，恰好丢掉简介需要的段落边界。
enum LegadoTextNormalizer {
    private static let residualBreakRegex = try? NSRegularExpression(
        pattern: "</?br\\b[^>]*>",
        options: [.caseInsensitive]
    )

    private static let navigationLabels: Set<String> = [
        "首页", "主页", "返回", "目录", "章节目录", "书架", "我的书架",
        "搜索", "分类", "排行", "排行榜", "登录", "注册", "更多",
        "上一页", "下一页", "home", "back", "menu", "catalog", "bookshelf",
        "search", "login", "register"
    ]

    static func normalizeIntro(_ raw: String) -> String {
        guard !raw.isEmpty else { return "" }
        var text = decodeLiteralLineBreaks(raw)
        text = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .replacingOccurrences(of: "\u{200B}", with: "")
            .replacingOccurrences(of: "\u{FEFF}", with: "")
        if text.contains("<") || text.contains("&") {
            text = HTMLDocument.parse(text).root.plainTextValue
        } else {
            text = HTMLNode.normalize(text)
        }
        // `&lt;br&gt;` 经 HTML 解码后会变成普通文本里的 `<br>`，不会再被解析成换行。
        // 只处理明确的 br 标签，避免把简介中的数学比较符误当成 HTML。
        text = replaceResidualBreaks(text)
        // 实体解码后还可能生成字面量 `\\n` 或 `/n`，因此在提取纯文本后再规整一次。
        text = decodeLiteralLineBreaks(text)
        text = strippingInvisibleFormatting(text)
        return normalizeLines(text)
    }

    /// 书源规则改版后偶尔会命中页头 / 页脚的导航文案，而不是书籍标题。
    /// 这类值虽然非空，但不能覆盖搜索结果里已有的书名。
    static func isNavigationLabel(_ raw: String) -> Bool {
        let text = normalizeIntro(raw)
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        return !text.isEmpty && navigationLabels.contains(text)
    }

    /// 判断简介规则是否真正拿到了正文，而不只是模板标签。
    ///
    /// 部分书源会把简介拼成“书名：… / 作者：… / 简介：…”的模板；站点改版后
    /// 选择器全部落空，模板仍会输出数行非空标签。若只判断结果是否为空，
    /// 这种残缺内容会挡住详情页的语义兜底。
    static func isCompleteIntro(_ raw: String) -> Bool {
        let text = normalizeIntro(raw)
        guard !text.isEmpty else { return false }
        let lines = text.components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !lines.isEmpty else { return false }

        let labelOnlyCount = lines.filter(isLabelOnlyIntroLine).count
        let contentCount = lines.count - labelOnlyCount
        if labelOnlyCount == 0 { return true }
        if contentCount == 0 { return false }
        return !(labelOnlyCount >= 2 && contentCount <= labelOnlyCount)
    }

    private static let introLabelUnits = CharacterSet(
        charactersIn: "天字本卷章次个万人页部条"
    )

    private static func isLabelOnlyIntroLine(_ line: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        if ["简介", "内容简介", "作品简介", "书籍简介"].contains(trimmed) {
            return true
        }
        guard let colon = trimmed.firstIndex(where: { $0 == ":" || $0 == "：" }) else {
            return false
        }
        let value = trimmed[trimmed.index(after: colon)...]
        return !value.unicodeScalars.contains { scalar in
            !CharacterSet.whitespacesAndNewlines.contains(scalar)
                && !CharacterSet.punctuationCharacters.contains(scalar)
                && !CharacterSet.symbols.contains(scalar)
                && !introLabelUnits.contains(scalar)
        }
    }

    private static func decodeLiteralLineBreaks(_ raw: String) -> String {
        let text = raw
            .replacingOccurrences(of: "\\r\\n", with: "\n")
            .replacingOccurrences(of: "\\n", with: "\n")
            .replacingOccurrences(of: "\\r", with: "\n")
        guard text.contains("/n") else { return text }

        let characters = Array(text)
        var output = ""
        var index = 0
        while index < characters.count {
            if characters[index] == "/", index + 1 < characters.count,
               characters[index + 1] == "n",
               !isPathSegment(characters, slashIndex: index) {
                output.append("\n")
                index += 2
                continue
            }
            output.append(characters[index])
            index += 1
        }
        return output
    }

    private static func replaceResidualBreaks(_ text: String) -> String {
        guard text.contains("<"), let regex = residualBreakRegex else { return text }
        let range = NSRange(location: 0, length: (text as NSString).length)
        return regex.stringByReplacingMatches(in: text, range: range, withTemplate: "\n")
    }

    /// 方向控制符、零宽空格和 BOM 在简介里不可见，部分书源却会用实体显式写入。
    private static func strippingInvisibleFormatting(_ text: String) -> String {
        guard text.unicodeScalars.contains(where: { isInvisibleFormatting($0) }) else {
            return text
        }
        var lines: [String] = []
        var skipBlankAfterRemovedLine = false
        for line in text.components(separatedBy: "\n") {
            let hadInvisible = line.unicodeScalars.contains(where: isInvisibleFormatting)
            var stripped = ""
            for scalar in line.unicodeScalars where !isInvisibleFormatting(scalar) {
                stripped.unicodeScalars.append(scalar)
            }
            // 书源常把 `&lrm;` 单独放一行；只删字符会留下空行，整行去掉更接近原意。
            if hadInvisible,
               !line.trimmingCharacters(in: .whitespaces).isEmpty,
               stripped.trimmingCharacters(in: .whitespaces).isEmpty {
                // HTML 提取会在这类占位行前后各留一个换行，去掉占位行后
                // 还会剩一条空行；它只是排版残留，不是作者分段。
                if lines.last?.isEmpty == true { lines.removeLast() }
                skipBlankAfterRemovedLine = true
                continue
            }
            if skipBlankAfterRemovedLine, stripped.trimmingCharacters(in: .whitespaces).isEmpty {
                skipBlankAfterRemovedLine = false
                continue
            }
            skipBlankAfterRemovedLine = false
            lines.append(stripped)
        }
        return lines.joined(separator: "\n")
    }

    private static func isInvisibleFormatting(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x200B, 0x200E, 0x200F, 0x202A...0x202E, 0x2060, 0x2066...0x2069, 0xFEFF:
            return true
        default:
            return false
        }
    }

    /// `https://site/news`、`/novel/1`、`foo/bar/nbaz` 中的 `/n` 是路径，
    /// 不能当成错写的换行；独立的 `/n` 或 `Hello/nWorld` 才按换行处理。
    private static func isPathSegment(_ characters: [Character], slashIndex: Int) -> Bool {
        var start = slashIndex
        while start > 0, !characters[start - 1].isWhitespace { start -= 1 }
        var end = slashIndex + 2
        while end < characters.count, !characters[end].isWhitespace { end += 1 }

        let token = String(characters[start..<end])
        let lower = token.lowercased()
        if lower.contains("://") || lower.hasPrefix("www.") {
            return true
        }

        let before = String(characters[start..<slashIndex])
        let after = String(characters[(slashIndex + 2)..<end])
        if let firstSlash = token.firstIndex(of: "/") {
            let prefix = String(token[..<firstSlash])
            if prefix.contains(".") {
                return true
            }
        }
        if slashIndex == start, token.hasPrefix("/") {
            return looksLikePathChunk(after)
        }
        return before.contains("/")
            && looksLikePathChunk(before)
            && looksLikePathChunk(after)
    }

    private static func looksLikePathChunk(_ value: String) -> Bool {
        !value.isEmpty && value.unicodeScalars.allSatisfy {
            $0.isASCII && !CharacterSet.whitespacesAndNewlines.contains($0)
        }
    }

    private static func normalizeLines(_ text: String) -> String {
        var lines: [String] = []
        for raw in text.components(separatedBy: "\n") {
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
}

// MARK: - 现代语义化页面兜底

/// 部分站点改版后仍把数据直接渲染在 HTML 里，只是 class 从旧站点的
/// `list-group` / `rec_rullist` 换成了 `book-card` / `book-feature` 等语义化结构。
/// 旧书源规则的 XPath 必然命中 0 个节点，但页面本身完全可用。
///
/// 这里只做「结构识别」兜底，不识别站点域名：有明确书名、详情链接和卡片证据才采纳，
/// 并仅在配置规则没有产出时启用，避免覆盖正常书源。
enum LegadoSemanticFallback {
    struct Detail {
        let name: String
        let author: String
        let kind: String
        let intro: String
        let coverURL: String
        let lastChapter: String
    }

    private static let bookPathHints = [
        "/book/", "/books/", "/novel/", "/novels/", "/story/", "/stories/",
        "/detail/", "/info/", "/xiaoshuo/", "/txt/", "/shu/"
    ]
    private static let bookCardClassHints: Set<String> = [
        "book-card", "book-item", "book-feature", "book-result", "book-entry",
        "novel-item", "novel-card", "search-result", "search-book"
    ]
    private static let titleClassHints: Set<String> = [
        "book-title", "booktitle", "book-name", "bookname",
        "novel-title", "novelname", "title", "name"
    ]
    private static let authorClassHints: Set<String> = [
        "author", "writer", "byline"
    ]
    private static let introClassHints: Set<String> = [
        "summary", "synopsis", "intro", "introduction",
        "description", "excerpt", "abstract", "desc"
    ]
    private static let coverClassHints: Set<String> = [
        "cover", "book-cover", "novel-cover"
    ]
    private static let chapterClassHints: Set<String> = [
        "chapter-list", "chapter-row", "chapter-item", "chapter-link",
        "catalog-list", "catalog-row", "catalog-item",
        "toc-list", "toc-row", "mulu-list"
    ]
    private static let chapterPathHints = [
        "/read/", "/chapter/", "/chapters/", "/content/", "/epub/"
    ]
    private static let catalogPathHints: Set<String> = [
        "catalog", "catalogue", "toc", "chapterlist", "chapter-list",
        "chapter_list", "chapters", "all-chapters", "contents"
    ]
    private static let catalogLabelHints: Set<String> = [
        "目录", "章节目录", "完整目录", "全部目录", "查看目录", "查看全部目录",
        "查看完整目录", "分卷目录", "目录列表", "全部章节", "查看全部章节",
        "catalog", "catalogue", "toc", "contents", "tableofcontents", "chapters"
    ]
    private static let catalogAttributeHints = [
        "catalog", "catalogue", "toc", "mulu", "chapterlist",
        "chapter-list", "allchapters", "all-chapters", "fullcatalog", "contents"
    ]

    static func books(in document: HTMLDocument,
                      base: URL,
                      source: BookSource) -> [RemoteBook] {
        struct Candidate {
            let container: HTMLNode
            let anchor: HTMLNode
            let url: URL
            let title: String
            let author: String
            let kind: String
            let intro: String
            let coverURL: String
            let lastChapter: String
            let score: Int
        }

        var byURL: [String: Candidate] = [:]
        var order: [String] = []
        for anchor in document.root.descendants() where anchor.tag == "a" {
            guard !isInsideChrome(anchor),
                  let url = resolvedURL(anchor.attribute("href"), base: base),
                  !isUtilityURL(url) else { continue }
            let bookish = isBookDetailURL(url)
            let anchorHasCard = classMatches(anchor, hints: bookCardClassHints)
                || ancestorMatches(anchor, hints: bookCardClassHints, depth: 2)
            guard bookish || anchorHasCard else { continue }

            let container = bestCardContainer(for: anchor, url: url, pageBase: base)
            let title = extractedTitle(from: container,
                                       anchor: anchor,
                                       bookish: bookish)
            guard !title.isEmpty,
                  isPlausibleBookTitle(title) else { continue }
            let author = extractedAuthor(from: container)
            let intro = LegadoTextNormalizer.normalizeIntro(extractedIntro(from: container))
            let cover = extractedCover(from: container, base: base)
            let kind = extractedKind(from: container)
            let lastChapter = firstClassText(
                in: container,
                hints: ["last-chapter", "latest-chapter", "lastchapter", "newest-chapter"],
                maxLength: 120
            )
            var score = bookish ? 2 : 0
            score += 3
            if !author.isEmpty { score += 2 }
            if !intro.isEmpty { score += 2 }
            if !cover.isEmpty { score += 1 }
            if !kind.isEmpty { score += 1 }
            if classMatches(container, hints: bookCardClassHints) { score += 2 }
            // 非标准路径至少要有卡片语义或两样元信息，防止把普通内容链接误判成书。
            guard bookish || score >= 6 else { continue }

            let key = canonicalURLKey(url)
            let candidate = Candidate(container: container, anchor: anchor, url: url,
                                      title: title, author: author, kind: kind,
                                      intro: intro, coverURL: cover,
                                      lastChapter: lastChapter, score: score)
            if let existing = byURL[key] {
                if score > existing.score { byURL[key] = candidate }
            } else {
                byURL[key] = candidate
                order.append(key)
            }
            if order.count >= 200 { break }
        }

        return order.compactMap { key in
            guard let item = byURL[key] else { return nil }
            return RemoteBook(sourceID: source.id,
                              name: item.title,
                              author: item.author,
                              kind: item.kind,
                              intro: item.intro,
                              coverURL: item.coverURL,
                              bookURL: item.url.absoluteString,
                              lastChapter: item.lastChapter)
        }
    }

    static func detail(in document: HTMLDocument, base: URL) -> Detail? {
        let all = [document.root] + document.root.descendants()

        let title = all.compactMap { node -> String? in
            guard ["h1", "h2"].contains(node.tag) else { return nil }
            let text = collapsed(node.jsoupText)
            guard isPlausibleBookTitle(text) else { return nil }
            return text
        }.first ?? ""

        var author = ""
        var kind = ""
        for node in all {
            let text = collapsed(node.jsoupText)
            guard !text.isEmpty, text.count <= 100 else { continue }
            if author.isEmpty,
               classMatches(node, hints: authorClassHints),
               ["p", "span", "a", "div", "li"].contains(node.tag) {
                author = stripAuthorPrefix(text)
            }
            if author.isEmpty,
               classMatches(node, hints: ["credit", "meta-item", "book-meta"]),
               text.hasPrefix("作者") {
                author = stripAuthorPrefix(text)
            }
            if kind.isEmpty,
               classMatches(node, hints: ["category", "genre", "kind"]),
               text.count <= 60 {
                kind = stripLabelPrefix(text, labels: ["分类", "类别", "类型"])
            }
            if kind.isEmpty,
               classMatches(node, hints: ["credit", "meta-item", "book-meta"]),
               text.hasPrefix("分类") {
                kind = stripLabelPrefix(text, labels: ["分类", "类别", "类型"])
            }
            if !author.isEmpty && !kind.isEmpty { break }
        }

        let intro = preferredIntro(in: document)
        let cover = extractedCover(from: document.root, base: base)
        let lastChapter = firstClassText(
            in: document.root,
            hints: ["last-chapter", "latest-chapter", "lastchapter", "newest-chapter"],
            maxLength: 120
        )

        guard !title.isEmpty || !author.isEmpty || !intro.isEmpty || !cover.isEmpty else {
            return nil
        }
        return Detail(name: title, author: author, kind: kind, intro: intro,
                      coverURL: cover, lastChapter: lastChapter)
    }

    static func chapters(in document: HTMLDocument,
                         book: RemoteBook,
                         base: URL) -> [RemoteChapter] {
        let bookKey = canonicalURLKey(URL(string: book.bookURL, relativeTo: base) ?? base)
        struct Candidate {
            let chapter: RemoteChapter
            let strong: Bool
        }
        var seen = Set<String>()
        var candidates: [Candidate] = []
        for anchor in document.root.descendants() where anchor.tag == "a" {
            guard !isInsideChrome(anchor),
                  let url = resolvedURL(anchor.attribute("href"), base: base),
                  !isUtilityURL(url),
                  canonicalURLKey(url) != bookKey else { continue }
            let path = url.path.lowercased()
            let strong = chapterPathHints.contains(where: path.contains)
            let chapterContext = ancestorMatches(anchor, hints: chapterClassHints, depth: 4)
                || classMatches(anchor, hints: chapterClassHints)
            guard strong || chapterContext else { continue }
            guard !isBookDetailURL(url) || chapterContext else { continue }

            var name = firstClassText(
                in: anchor,
                hints: ["chapter-title", "chapter-name", "title", "name"],
                maxLength: 160
            )
            if name.isEmpty { name = cleanedChapterText(collapsed(anchor.jsoupText)) }
            guard !name.isEmpty, name.count <= 160 else { continue }
            let key = canonicalURLKey(url)
            guard seen.insert(key).inserted else { continue }
            candidates.append(Candidate(
                chapter: RemoteChapter(name: name, url: url.absoluteString),
                strong: strong
            ))
        }
        guard !candidates.isEmpty else { return [] }
        let hasRepeatedStructure = candidates.count >= 2
        guard hasRepeatedStructure || candidates.contains(where: \.strong) else { return [] }
        return candidates.map(\.chapter)
    }

    /// 从详情页里找出独立的完整目录入口。
    ///
    /// 移动站点常在详情页只展示最新几章，并把完整目录放在「目录 / 分卷目录」链接后。
    /// 这里只识别有明确目录语义的链接，普通章节、书籍详情和导航区链接都不参与。
    static func catalogEntry(in document: HTMLDocument, base: URL) -> URL? {
        struct Candidate {
            let url: URL
            let score: Int
        }

        var best: Candidate?
        for anchor in document.root.descendants() where anchor.tag == "a" {
            guard !isInsideChrome(anchor),
                  let url = resolvedURL(anchor.attribute("href"), base: base),
                  !isUtilityURL(url),
                  canonicalURLKey(url) != canonicalURLKey(base) else { continue }

            let path = url.path.lowercased()
            guard !path.contains("/chapter/"),
                  !path.contains("/read/"),
                  !path.contains("/content/") else { continue }

            var score = catalogLabelScore(collapsed(anchor.jsoupText))
            let segments = path.split(separator: "/").map(String.init)
            if let last = segments.last, catalogPathHints.contains(last) {
                score += 5
            }
            if let queryItems = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems {
                for item in queryItems {
                    let key = item.name.lowercased()
                    if catalogPathHints.contains(key)
                        || key == "chapterlist"
                        || key == "chapter_list" {
                        score += 4
                        break
                    }
                }
            }
            let identity = [
                anchor.attribute("id"),
                anchor.attribute("title"),
                anchor.attribute("aria-label"),
                anchor.attribute("class")
            ].compactMap { $0?.lowercased() }.joined(separator: " ")
            if catalogAttributeHints.contains(where: identity.contains) {
                score += 3
            }
            guard score > 0 else { continue }
            if score > (best?.score ?? 0) {
                best = Candidate(url: url, score: score)
            }
        }
        return best?.url
    }

    private static func catalogLabelScore(_ raw: String) -> Int {
        let value = collapsed(raw)
            .lowercased()
            .replacingOccurrences(of: " ", with: "")
            .trimmingCharacters(in: CharacterSet(charactersIn: "›»>…"))
        guard !value.isEmpty, value.count <= 20 else { return 0 }
        if catalogLabelHints.contains(value) { return 5 }
        if value.hasSuffix("目录") && value.count <= 12 { return 4 }
        if value.contains("全部章节") && value.count <= 12 { return 4 }
        return 0
    }

    // MARK: - 卡片字段

    private static func bestCardContainer(for anchor: HTMLNode,
                                          url: URL,
                                          pageBase: URL) -> HTMLNode {
        var best = anchor
        var bestScore = cardSignalScore(anchor, anchor: anchor, url: url,
                                        pageBase: pageBase)
        var current = anchor.parent
        var depth = 0
        while let node = current, depth < 4 {
            let tag = node.tag.lowercased()
            if tag == "body" || tag == "html" || tag == "#document" { break }
            if containsOtherBookLink(in: node, besides: url, pageBase: pageBase) { break }
            let score = cardSignalScore(node, anchor: anchor, url: url,
                                        pageBase: pageBase)
            if score > bestScore {
                best = node
                bestScore = score
            }
            current = node.parent
            depth += 1
        }
        return best
    }

    private static func containsOtherBookLink(in container: HTMLNode,
                                              besides url: URL,
                                              pageBase: URL) -> Bool {
        var unique = Set<String>()
        for node in container.descendants() where node.tag == "a" {
            guard let link = resolvedURL(node.attribute("href"), base: pageBase),
                  isBookDetailURL(link) else { continue }
            let key = canonicalURLKey(link)
            if key != canonicalURLKey(url) { unique.insert(key) }
            if !unique.isEmpty { return true }
        }
        return false
    }

    private static func cardSignalScore(_ node: HTMLNode,
                                        anchor: HTMLNode,
                                        url: URL,
                                        pageBase: URL) -> Int {
        var score = 0
        if !extractedTitle(from: node, anchor: anchor, bookish: isBookDetailURL(url)).isEmpty {
            score += 3
        }
        if classMatches(node, hints: bookCardClassHints) { score += 2 }
        if !extractedAuthor(from: node).isEmpty { score += 2 }
        if !extractedIntro(from: node).isEmpty { score += 1 }
        if !extractedKind(from: node).isEmpty { score += 1 }
        if !extractedCover(from: node, base: pageBase).isEmpty { score += 1 }
        return score
    }

    private static func extractedTitle(from container: HTMLNode,
                                       anchor: HTMLNode,
                                       bookish: Bool) -> String {
        let elements = [container] + container.descendants()
        if let heading = elements.first(where: { node in
            ["h1", "h2", "h3", "h4", "h5", "h6"].contains(node.tag)
                && !collapsed(node.jsoupText).isEmpty
        }) {
            return collapsed(heading.jsoupText)
        }
        if let titled = elements.first(where: { node in
            classMatches(node, hints: titleClassHints) && !collapsed(node.jsoupText).isEmpty
        }) {
            return collapsed(titled.jsoupText)
        }
        if let title = anchor.attribute("title"),
           !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return collapsed(title)
        }
        if let image = elements.first(where: { $0.tag == "img" }),
           let alt = image.attribute("alt"), !alt.isEmpty {
            return collapsed(alt)
        }
        guard bookish else { return "" }
        let text = collapsed(anchor.jsoupText)
        guard text.count <= 80,
              !text.contains("作者"),
              !text.contains("简介") else { return "" }
        return text
    }

    private static func extractedAuthor(from container: HTMLNode) -> String {
        let value = firstClassText(in: container, hints: authorClassHints, maxLength: 80)
        if !value.isEmpty {
            let cleaned = stripAuthorPrefix(value)
            if !cleaned.isEmpty { return cleaned }
        }
        for node in [container] + container.descendants() {
            let text = collapsed(node.jsoupText)
            guard text.count <= 80, text.hasPrefix("作者") else { continue }
            let cleaned = stripAuthorPrefix(text)
            if !cleaned.isEmpty { return cleaned }
        }
        return ""
    }

    private static func extractedIntro(from container: HTMLNode) -> String {
        LegadoTextNormalizer.normalizeIntro(
            bestText(in: container,
                     hints: introClassHints,
                     maxLength: 2_000,
                     preserveLines: true)
        )
    }

    private static func extractedKind(from container: HTMLNode) -> String {
        let category = bestText(in: container,
                                hints: ["category", "genre", "kind"],
                                maxLength: 60)
        if !category.isEmpty {
            return category
        }
        var tags: [String] = []
        for node in [container] + container.descendants() {
            guard classMatches(node, hints: ["work-tag", "book-tag", "tag-item"]) else {
                continue
            }
            let text = collapsed(node.jsoupText)
            guard !text.isEmpty, text.count <= 30, !tags.contains(text) else { continue }
            tags.append(text)
            if tags.count >= 8 { break }
        }
        return tags.joined(separator: ",")
    }

    private static func extractedCover(from container: HTMLNode, base: URL) -> String {
        let elements = [container] + container.descendants()
        let covered = elements.filter { classMatches($0, hints: coverClassHints) }
        for scope in covered + elements {
            let images = scope.tag == "img" ? [scope] : scope.descendants().filter { $0.tag == "img" }
            for image in images {
                if let value = imageSource(image), !value.isEmpty {
                    return resolvedURLString(value, base: base)
                }
            }
            if !covered.contains(where: { $0 === scope }) { break }
        }
        return ""
    }

    private static func preferredIntro(in document: HTMLDocument) -> String {
        let domIntro = extractedIntro(from: document.root)
        let metaIntro = metaDescription(in: document)
        if LegadoTextNormalizer.isCompleteIntro(domIntro) {
            if !metaIntro.isEmpty,
               domIntro.count < 24,
               metaIntro.count >= domIntro.count * 2 {
                return metaIntro
            }
            return domIntro
        }
        return metaIntro.isEmpty ? domIntro : metaIntro
    }

    private static func metaDescription(in document: HTMLDocument) -> String {
        let keys = ["og:description", "twitter:description", "description"]
        let metas = ([document.root] + document.root.descendants()).filter { $0.tag == "meta" }
        for key in keys {
            for node in metas {
                let property = (node.attribute("property")
                    ?? node.attribute("name")
                    ?? node.attribute("itemprop")
                    ?? "").lowercased()
                guard property == key,
                      let content = node.attribute("content") else { continue }
                let text = LegadoTextNormalizer.normalizeIntro(content)
                if LegadoTextNormalizer.isCompleteIntro(text) {
                    return text
                }
            }
        }
        return ""
    }

    private static func bestText(in container: HTMLNode,
                                 hints: Set<String>,
                                 maxLength: Int,
                                 preserveLines: Bool = false) -> String {
        let candidates = ([container] + container.descendants())
            .filter { !isInsideChrome($0) && classMatches($0, hints: hints) }
            .compactMap { node -> (node: HTMLNode, text: String)? in
                let text = preserveLines
                    ? node.plainTextValue.trimmingCharacters(in: .whitespacesAndNewlines)
                    : collapsed(node.jsoupText)
                guard !text.isEmpty, text.count <= maxLength else { return nil }
                return (node, text)
            }
        guard !candidates.isEmpty else { return "" }

        // 简介常同时挂在“简介容器”和内部段落上。父容器往往还包含标签或
        // “简介”标题；当它的大部分文本已由子节点覆盖时，优先取子节点。
        let leafLike = candidates.filter { candidate in
            !candidates.contains { other in
                other.node !== candidate.node
                    && other.text.count * 100 >= candidate.text.count * 65
                    && isDescendant(other.node, of: candidate.node)
            }
        }
        return (leafLike.isEmpty ? candidates : leafLike)
            .max(by: { $0.text.count < $1.text.count })?.text ?? ""
    }

    private static func isDescendant(_ node: HTMLNode, of ancestor: HTMLNode) -> Bool {
        var current = node.parent
        while let parent = current {
            if parent === ancestor { return true }
            current = parent.parent
        }
        return false
    }

    private static func firstClassText(in container: HTMLNode,
                                       hints: Set<String>,
                                       maxLength: Int) -> String {
        for node in [container] + container.descendants() {
            guard classMatches(node, hints: hints) else { continue }
            let text = collapsed(node.jsoupText)
            guard !text.isEmpty, text.count <= maxLength else { continue }
            return text
        }
        return ""
    }

    // MARK: - 结构识别

    private static func classMatches(_ node: HTMLNode,
                                     hints: Set<String>) -> Bool {
        for token in node.classList {
            let lower = token.lowercased()
            for hint in hints {
                if lower == hint
                    || lower.hasPrefix(hint + "__")
                    || lower.hasPrefix(hint + "-")
                    || lower.hasPrefix(hint + "_")
                    || lower.contains("-" + hint)
                    || lower.contains("_" + hint) {
                    return true
                }
            }
        }
        return false
    }

    private static func ancestorMatches(_ node: HTMLNode,
                                        hints: Set<String>,
                                        depth: Int) -> Bool {
        var current = node.parent
        var remaining = depth
        while let candidate = current, remaining > 0 {
            if classMatches(candidate, hints: hints) { return true }
            current = candidate.parent
            remaining -= 1
        }
        return false
    }

    private static func isBookDetailURL(_ url: URL) -> Bool {
        let path = url.path.lowercased()
        let listingRoots = ["sort", "category", "categories", "class", "filter",
                            "search", "list", "rank", "ranking", "top", "library"]
        let components = path.split(separator: "/").map(String.init)
        if components.contains(where: { component in
            listingRoots.contains { root in
                guard component.hasPrefix(root) else { return false }
                let suffix = component.dropFirst(root.count)
                    .drop(while: { $0 == "-" || $0 == "_" })
                return suffix.isEmpty || suffix.allSatisfy(\.isNumber)
            }
        }) {
            return false
        }
        if bookPathHints.contains(where: path.contains) { return true }
        if path.hasPrefix("/book.") || path.hasPrefix("/novel.") { return true }
        if (path.contains("book") || path.contains("novel")),
           url.query?.lowercased().contains("id=") == true {
            return true
        }
        return false
    }

    private static func isUtilityURL(_ url: URL) -> Bool {
        let path = url.path.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if path.isEmpty { return true }
        return ["login", "register", "search", "bookshelf", "ranking", "rankings",
                "author", "community", "privacy", "terms"].contains(path)
    }

    private static func isInsideChrome(_ node: HTMLNode) -> Bool {
        var current: HTMLNode? = node
        while let candidate = current {
            if ["header", "nav", "footer"].contains(candidate.tag.lowercased()) {
                return true
            }
            current = candidate.parent
        }
        return false
    }

    private static func resolvedURL(_ raw: String?, base: URL) -> URL? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !trimmed.hasPrefix("#"),
              !trimmed.lowercased().hasPrefix("javascript:"),
              !trimmed.lowercased().hasPrefix("mailto:") else { return nil }
        guard let url = URL(string: trimmed, relativeTo: base)?.absoluteURL else { return nil }
        let scheme = url.scheme?.lowercased() ?? ""
        guard scheme == "http" || scheme == "https" else { return nil }
        return url
    }

    private static func resolvedURLString(_ raw: String, base: URL) -> String {
        resolvedURL(raw, base: base)?.absoluteString ?? raw
    }

    private static func canonicalURLKey(_ url: URL) -> String {
        var components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        components?.fragment = nil
        var value = components?.string ?? url.absoluteString
        while value.hasSuffix("/") { value.removeLast() }
        return value.lowercased()
    }

    private static func imageSource(_ image: HTMLNode) -> String? {
        // 懒加载页面的 `src` 常是站点占位图，真实封面在 data-* 属性里。
        for name in ["data-original", "data-actualsrc", "data-lazy-src",
                     "data-real-src", "data-echo", "data-src", "data-url", "src"] {
            if let value = image.attribute(name)?
                .trimmingCharacters(in: .whitespacesAndNewlines),
               !value.isEmpty,
               !value.lowercased().hasPrefix("data:image/svg") {
                return value
            }
        }
        if let srcset = image.attribute("srcset") ?? image.attribute("data-srcset") {
            let first = srcset.components(separatedBy: ",").first?
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .components(separatedBy: .whitespaces).first
            if let first, !first.isEmpty { return first }
        }
        return nil
    }

    private static func isPlausibleBookTitle(_ raw: String) -> Bool {
        let text = collapsed(raw)
        guard !text.isEmpty, text.count <= 160 else { return false }
        if LegadoTextNormalizer.isNavigationLabel(text) { return false }
        if text == "作品简介" || text == "章节目录" || text == "目录" { return false }
        if text.hasPrefix("作者") || text.contains(" · ") && text.contains("字") {
            return false
        }
        return true
    }

    private static func stripAuthorPrefix(_ raw: String) -> String {
        var value = collapsed(raw)
        for prefix in ["作者：", "作者:", "作者 "] where value.hasPrefix(prefix) {
            value = String(value.dropFirst(prefix.count))
            break
        }
        return value.trimmingCharacters(in: CharacterSet(charactersIn: "·|/ "))
    }

    private static func stripLabelPrefix(_ raw: String, labels: [String]) -> String {
        var value = collapsed(raw)
        for label in labels {
            for separator in ["：", ":", " "] where value.hasPrefix(label + separator) {
                value = String(value.dropFirst(label.count + separator.count))
                return value.trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        return value
    }

    private static func cleanedChapterText(_ raw: String) -> String {
        let text = collapsed(raw)
        guard let range = text.range(
            of: #"\s*[·，,]?\s*\d[\d,，.]*\s*字.*$"#,
            options: .regularExpression
        ) else { return text }
        return String(text[..<range.lowerBound])
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func collapsed(_ raw: String) -> String {
        raw.replacingOccurrences(of: "\u{00A0}", with: " ")
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
