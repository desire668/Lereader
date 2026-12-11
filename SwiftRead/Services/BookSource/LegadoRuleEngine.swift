import Foundation

/// 规则求值上下文。
struct LegadoRuleContext {
    var source: BookSource
    var baseURL: URL?
    var variables: [String: String] = [:]
    /// 当前分析的书籍（详情/目录/正文规则里可用 key、bookUrl 等）
    var book: [String: String] = [:]
    /// 当前章节（正文规则里可用 chapter.title / chapter.url）
    var chapter: [String: String] = [:]
    var page: Int = 1
}

/// 阅读 3.0 默认规则引擎。
///
/// 支持：
/// - 选择器：`class.x@tag.a@href`、`.x`、`#x`、`tag.div.0@text`、`@textNodes`、`@all`
/// - 正则：`选择器##正则##替换`
/// - 多规则：`规则1||规则2`
/// - 合并：`规则1&&规则2`
/// - JSON：`$.data.list[*].name`
/// - JS：`@js:...` / `<js>...</js>`
enum LegadoRuleEngine {

    static func value(_ rule: String,
                      in document: HTMLDocument,
                      context: LegadoRuleContext,
                      text: String? = nil,
                      item: Any? = nil) -> String {
        values(rule, in: document, context: context, text: text, item: item).first ?? ""
    }

    static func values(_ rule: String,
                       in document: HTMLDocument,
                       context: LegadoRuleContext,
                       text: String? = nil,
                       item: Any? = nil) -> [String] {
        var trimmed = rule.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        // `@get:{key}`：整规则为变量取值（Legado 通用语法，优质粉鲍等短剧集书源使用）。
        if let getKey = BookSourceService.getRuleKey(trimmed) {
            let scope = context.source.sourceURL
            let stored = BookSourceVariableStore.shared.variable(getKey, for: scope) ?? ""
            return stored.isEmpty ? [] : [stored]
        }
        // `@put:{key:value}` 后缀：剥离后求值主规则，并把 value 存入变量。
        // value 是对同一文档的独立求值，可立即执行（与主规则求值顺序无关）。
        if let parsed = BookSourceService.splitPutRule(trimmed) {
            let scope = context.source.sourceURL
            let value: String
            if let putRule = parsed.put.rule {
                value = values(putRule, in: document, context: context).first ?? ""
            } else {
                value = parsed.put.literal ?? ""
            }
            BookSourceVariableStore.shared.setVariable(value, key: parsed.put.key, for: scope)
            trimmed = parsed.main
        }
        // 阅读 3.0 的 `{{...}}` 模板：先展开再按普通规则处理。
        if let expanded = expandTemplates(trimmed, item: item, document: document, context: context) {
            trimmed = expanded
        }
        // XPath 走独立引擎，不能丢给 CSS 解析器。
        if XPathEngine.isXPath(trimmed) {
            let (selector, xpathRegex, xpathReplacement) = splitRegex(trimmed)
            var output = XPathEngine.evaluate(selector, in: document.root).map { $0.textContent }
            if let xpathRegex {
                output = output.map { applyRegex($0, pattern: xpathRegex, replacement: xpathReplacement) }
            }
            return output.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
        }
        if let js = jsBody(trimmed) {
            // 逐项 JSON 求值（目录项 / 列表项）时 `result` 必须是对象。
            if let item, !(item is String) {
                return LegadoJavaScriptEngine.shared.evaluateRule(js, item: item, context: context)
            }
            return LegadoJavaScriptEngine.shared.evaluateRule(js,
                                                              document: document,
                                                              text: text,
                                                              context: context)
        }
        // `@json:`：直接对响应 JSON 求值（列表 / 目录 / 正文规则里都有这种写法）。
        if let path = jsonRulePath(trimmed) {
            return jsonPathValues(path, text: text ?? document.root.textContent)
        }
        // 规则本身是 HTML 片段（`<p>{{$.data.Content}}</p>`）：模板展开后直接按 HTML 取文本，
        // 不能再送进选择器解析——`<p>...` 不是合法选择器，结果必然是空。
        if trimmed.hasPrefix("<") {
            let plain = HTMLDocument.parse(trimmed).root.plainTextValue
            return plain.isEmpty ? [] : [plain]
        }
        // 规则链末尾的 `@js:`（例如 `img@src@js:getCover(result)`）：
        // 先取前面的结果，再把它作为 result 交给 JS。
        if let jsRange = trimmed.range(of: "@js:") {
            let prefix = String(trimmed[..<jsRange.lowerBound])
            let js = String(trimmed[jsRange.upperBound...])
            let base = prefix.isEmpty ? [] : values(prefix, in: document, context: context, text: text, item: item)
            return LegadoJavaScriptEngine.shared.evaluateRule(js,
                                                              document: nil,
                                                              text: base.joined(separator: "\n"),
                                                              context: context)
        }
        // 多规则：|| 依次兜底
        if trimmed.contains("||") {
            for part in trimmed.components(separatedBy: "||") {
                let result = values(part, in: document, context: context, text: text, item: item)
                    .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
                if !result.isEmpty { return result }
            }
            return []
        }
        if trimmed.contains("&&") {
            var merged: [String] = []
            for part in trimmed.components(separatedBy: "&&") {
                merged.append(contentsOf: values(part, in: document, context: context, text: text, item: item))
            }
            return merged.filter { !$0.isEmpty }
        }

        let (selector, regex, replacement) = splitRegex(trimmed)

        var result: [String]
        if selector.hasPrefix("$") {
            result = jsonPathValues(selector, text: text ?? document.root.textContent)
        } else if let (nodeSelector, attribute) = splitAttributeStep(selector),
                  attributeSteps.contains(attribute.lowercased()) {
            // 选择器末尾是属性名（`img@src`、`class.content@tag.img@data-original`）：
            // 图片规则普遍这么写，只取 textContent 会得到一堆空串。
            let nodes = document.select(nodeSelector)
            let attributeValues = nodes.compactMap { $0.attribute(attribute) }
                .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            result = attributeValues.isEmpty ? nodes.map { $0.textContent } : attributeValues
        } else {
            let nodes = document.select(selector)
            result = nodes.map { $0.textContent }
            // 选择器直接以 @ 结尾的终止符（例如单独一条 "text"）已由 select 处理。
            if result.isEmpty, let text, !text.isEmpty {
                // 部分规则直接作用在纯文本上（例如 chapterName = "text"）。
                result = [text]
            }
        }

        if let regex {
            result = result.map { applyRegex($0, pattern: regex, replacement: replacement) }
        }
        return result.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    /// 在指定节点集合上求值（目录项、书籍列表项内部字段）。
    static func values(_ rule: String,
                       in nodes: [HTMLNode],
                       context: LegadoRuleContext) -> [String] {
        var trimmed = rule.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        // `@get:{key}` / `@put:{key:value}`：Legado 变量语法（详见 document 版说明）。
        // @get 取不到时回退当前书名——短剧集书源的 t 会被列表逐项覆盖。
        if let getKey = BookSourceService.getRuleKey(trimmed) {
            let scope = context.source.sourceURL
            let stored = BookSourceVariableStore.shared.variable(getKey, for: scope) ?? ""
            if !stored.isEmpty { return [stored] }
            let fallback = context.book["name"] ?? ""
            return fallback.isEmpty ? [] : [fallback]
        }
        if let parsed = BookSourceService.splitPutRule(trimmed) {
            let scope = context.source.sourceURL
            let value: String
            if let putRule = parsed.put.rule {
                value = values(putRule, in: nodes, context: context).first ?? ""
            } else {
                value = parsed.put.literal ?? ""
            }
            BookSourceVariableStore.shared.setVariable(value, key: parsed.put.key, for: scope)
            trimmed = parsed.main
        }
        if let expanded = expandTemplates(trimmed, item: nil, document: nil, context: context) {
            trimmed = expanded
        }
        if XPathEngine.isXPath(trimmed) {
            let (selector, xpathRegex, xpathReplacement) = splitRegex(trimmed)
            var output: [String] = []
            for node in nodes {
                output.append(contentsOf: XPathEngine.evaluate(selector, in: node).map { $0.textContent })
            }
            if let xpathRegex {
                output = output.map { applyRegex($0, pattern: xpathRegex, replacement: xpathReplacement) }
            }
            return output.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
        }
        if let js = jsBody(trimmed) {
            return LegadoJavaScriptEngine.shared.evaluateRule(js,
                                                              nodes: nodes,
                                                              text: nil,
                                                              context: context)
        }
        if let path = jsonRulePath(trimmed) {
            return jsonPathValues(path, text: nodes.map(\.outerHTML).joined())
        }
        if let jsRange = trimmed.range(of: "@js:") {
            let prefix = String(trimmed[..<jsRange.lowerBound])
            let js = String(trimmed[jsRange.upperBound...])
            let base = prefix.isEmpty ? [] : values(prefix, in: nodes, context: context)
            return LegadoJavaScriptEngine.shared.evaluateRule(js,
                                                              document: nil,
                                                              text: base.joined(separator: "\n"),
                                                              context: context)
        }
        if trimmed.contains("||") {
            for part in trimmed.components(separatedBy: "||") {
                let result = values(part, in: nodes, context: context)
                    .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
                if !result.isEmpty { return result }
            }
            return []
        }
        let (selector, regex, replacement) = splitRegex(trimmed)
        let steps = selector.split(separator: "@", omittingEmptySubsequences: false).map(String.init)

        var result: [String] = []
        var firstStepIsExtractor = false
        if let first = steps.first,
           let extractor = HTMLDocument.extractor(for: first.trimmingCharacters(in: .whitespaces)) {
            firstStepIsExtractor = true
            let extracted = extractor(nodes)
            result = extracted.map { $0.textContent }
        }
        if !firstStepIsExtractor {
            var current = nodes
            var output: [String] = []
            var isFirstNodeStep = true
            for step in steps {
                let s = step.trimmingCharacters(in: .whitespacesAndNewlines)
                if s.isEmpty { continue }
                if !isFirstNodeStep, let extractor = HTMLDocument.extractor(for: s) {
                    output = extractor(current).map { $0.textContent }
                    break
                }
                // 末步是属性名（`img@data-src`、`[property=og:image]@content`）时直接取属性，
                // 不能当成标签名去找。
                if !isFirstNodeStep,
                   !current.isEmpty,
                   current.contains(where: { $0.attribute(s) != nil }) {
                    output = current.compactMap { $0.attribute(s) }
                    break
                }
                // 首个步骤允许命中节点自身：`chapterList` 已选到 `<a>`、
                // `chapterName` 又写 `a@text` 时，只在后代里找会得到空串。
                current = HTMLDocument.descendantsMatching(s, in: current, includeSelf: isFirstNodeStep)
                isFirstNodeStep = false
            }
            result = output.isEmpty ? current.map { $0.textContent } : output
        }
        if let regex {
            result = result.map { applyRegex($0, pattern: regex, replacement: replacement) }
        }
        return result.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    // MARK: - 模板

    /// 展开 `{{...}}` 模板。没有模板时返回 nil，避免无谓的字符串改写。
    ///
    /// 支持：
    /// - `{{$.bookId}}`：当前书籍/条目对象的 JSONPath
    /// - `{{source.getKey()}}` / `{{source.bookSourceUrl}}` / `{{source.name}}`
    /// - `{{java.xxx(...)}}`：内联 JS 表达式
    /// - `{{@@选择器@属性}}`：在当前文档上取值的表达式
    static func expandTemplates(_ rule: String,
                                item: Any?,
                                document: HTMLDocument?,
                                context: LegadoRuleContext) -> String? {
        guard rule.contains("{{") else { return nil }
        guard let regex = try? NSRegularExpression(pattern: "\\{\\{(.+?)\\}\\}",
                                                   options: [.dotMatchesLineSeparators]) else { return nil }
        let matches = regex.matches(in: rule, range: NSRange(location: 0, length: (rule as NSString).length))
        guard !matches.isEmpty else { return nil }

        var result = rule
        for match in matches.reversed() {
            guard match.numberOfRanges > 1,
                  let innerRange = Range(match.range(at: 1), in: rule) else { continue }
            let inner = String(rule[innerRange]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard let value = templateValue(inner, item: item, document: document, context: context) else { continue }
            if let fullRange = Range(match.range(at: 0), in: result) {
                result.replaceSubrange(fullRange, with: value)
            }
        }
        return result == rule ? nil : result
    }

    private static func templateValue(_ expression: String,
                                      item: Any?,
                                      document: HTMLDocument?,
                                      context: LegadoRuleContext) -> String? {
        if expression.hasPrefix("$") {
            guard let item else { return "" }
            // 模板里也可能带 `##正则##替换`，例如 `{{$.updated##T.*}}`。
            let (path, regex, replacement) = splitRegex(expression)
            // 命中的是数组（如正文 `$.data.Content[0].Content`）时按段落拼接，
            // 只取第一个元素会把整章正文截成一段。
            let values = LegadoJSONPath.values(path, in: item)
                .flatMap { value -> [Any] in
                    if let array = value as? [Any] { return array }
                    return [value]
                }
                .compactMap { LegadoJSONPath.stringify($0) }
            var value = values.joined(separator: "\n")
            if let regex, !regex.isEmpty {
                value = applyRegex(value, pattern: regex, replacement: replacement)
            }
            return value
        }
        if expression.hasPrefix("@@") {
            guard let document else { return "" }
            var body = String(expression.dropFirst(2))
            var attribute = "text"
            if let at = body.lastIndex(of: "@") {
                attribute = String(body[body.index(after: at)...])
                body = String(body[..<at])
            }
            // `[property~=update_time|status|category]`：多值取并集
            var selectors = [body]
            if let tilde = body.range(of: "~="), body.hasSuffix("]") {
                let valueStart = tilde.upperBound
                let valueEnd = body.index(before: body.endIndex)
                let values = body[valueStart..<valueEnd].components(separatedBy: "|")
                if values.count > 1 {
                    selectors = values.map { "[property~=\($0)]" }
                }
            }
            var collected: [String] = []
            for selector in selectors {
                let nodes = document.select(selector)
                if attribute == "text" {
                    collected.append(contentsOf: nodes.map { $0.textContent })
                } else {
                    collected.append(contentsOf: nodes.compactMap { $0.attribute(attribute) })
                }
            }
            return collected.filter { !$0.isEmpty }.joined(separator: "\n")
        }
        // `{{@json:$.data.id}}`：详情 / 目录地址模板里常见，按 JSONPath 在当前对象上取值。
        if expression.hasPrefix("@json:") {
            guard let item, let path = jsonRulePath(expression) else { return "" }
            let values = LegadoJSONPath.stringValues(path, in: item)
            return values.joined(separator: "\n")
        }
        if expression.hasPrefix("source.") {
            let name = String(expression.dropFirst(7))
            switch name {
            case "getKey()", "bookSourceUrl", "key": return context.source.sourceURL
            case "name", "getName()", "bookSourceName": return context.source.name
            case "getHeaderMap()": return context.source.header
            default:
                // `source.getVariable('token')`：直接读持久化变量，避免模板退化成空串。
                if name.hasPrefix("getVariable("), name.hasSuffix(")") {
                    var key = String(name.dropFirst("getVariable(".count).dropLast())
                    key = key.trimmingCharacters(in: .whitespaces)
                        .trimmingCharacters(in: CharacterSet(charactersIn: "'\""))
                    return BookSourceVariableStore.shared.variable(key, for: context.source.sourceURL) ?? ""
                }
                return ""
            }
        }
        if expression.hasPrefix("java.") || expression.hasPrefix("(") {
            return LegadoJavaScriptEngine.shared.evaluate(expression, result: "", context: context).first ?? ""
        }
        // `{{baseUrl.match(/bookId=(\d+)/)[1]}}`：逐章模板里非常常见。
        // 这类表达式只依赖页面地址，用原生正则求值，避免上万章时每章都新建一次 JSContext。
        if let value = baseURLExpression(expression, base: context.baseURL?.absoluteString ?? "") {
            return value
        }
        // 其余表达式按 JS 求值：`{{book.name}}` 这类写法在目录/正文模板里也会出现。
        return LegadoJavaScriptEngine.shared.evaluate(expression, result: "", context: context).first ?? ""
    }

    /// 求值只依赖 baseUrl 的模板表达式；不是这类表达式时返回 nil。
    static func baseURLExpression(_ expression: String, base: String) -> String? {
        let text = expression.trimmingCharacters(in: .whitespacesAndNewlines)
        if text == "baseUrl" || text == "String(baseUrl)" { return base }
        guard let call = text.range(of: "baseUrl.match(") else { return nil }
        var rest = text[call.upperBound...]
        if rest.hasPrefix("String(baseUrl).match(") { rest = rest.dropFirst("String(baseUrl).match(".count) }
        guard rest.hasPrefix("/") else { return nil }
        let body = rest.dropFirst()
        // 找到未转义的结尾斜杠。
        var pattern = ""
        var escaped = false
        var cursor = body.startIndex
        var closed = false
        while cursor < body.endIndex {
            let ch = body[cursor]
            if escaped {
                pattern.append(ch)
                escaped = false
            } else if ch == "\\" {
                pattern.append(ch)
                escaped = true
            } else if ch == "/" {
                closed = true
                break
            } else {
                pattern.append(ch)
            }
            cursor = body.index(after: cursor)
        }
        guard closed else { return nil }
        let tail = body[body.index(after: cursor)...]
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: base, range: NSRange(location: 0, length: (base as NSString).length)) else {
            return ""
        }
        // `)[1]` 取捕获组，否则取整段匹配。
        var group = 0
        if let bracket = tail.range(of: "["), let close = tail[bracket.upperBound...].firstIndex(of: "]") {
            group = Int(tail[bracket.upperBound..<close]) ?? 0
        }
        guard group < match.numberOfRanges else { return "" }
        let range = match.range(at: group)
        guard range.location != NSNotFound else { return "" }
        return (base as NSString).substring(with: range)
    }

    // MARK: - 解析辅助

    /// 选择器末尾可能是一个属性名（`img@src`），这里把它拆出来。
    ///
    /// 只在尾部命中白名单属性时生效：`text` / `html` / `all` 这类是取值终止符，不是属性。
    static let attributeSteps: Set<String> = ["src", "href", "content", "title", "alt", "value",
                                             "poster", "srcset", "action", "contenturl",
                                             "data-src", "data-original", "data-url", "data-lazy-src",
                                             "data-actualsrc", "data-echo", "data-real-src"]

    static func splitAttributeStep(_ selector: String) -> (String, String)? {
        // 多规则（`&&` / `||`）不拆：属性步骤只出现在单条选择器链上。
        guard !selector.contains("&&"), !selector.contains("||") else { return nil }
        guard let at = selector.lastIndex(of: "@") else { return nil }
        let attribute = String(selector[selector.index(after: at)...])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !attribute.isEmpty, !attribute.contains(" ") else { return nil }
        let head = String(selector[..<at]).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !head.isEmpty else { return nil }
        return (head, attribute)
    }

    /// 识别 `@json:` 前缀：返回可用的 JSONPath（书源省略 `$` 时补上）。
    static func jsonRulePath(_ rule: String) -> String? {
        guard rule.hasPrefix("@json:") else { return nil }
        var path = String(rule.dropFirst("@json:".count))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !path.isEmpty else { return nil }
        if !path.hasPrefix("$") { path = "$." + path }
        return path
    }

    static func jsBody(_ rule: String) -> String? {
        if rule.hasPrefix("@js:") { return String(rule.dropFirst(4)) }
        if rule.hasPrefix("@JS:") { return String(rule.dropFirst(4)) }
        if rule.hasPrefix("<js>") {
            var body = String(rule.dropFirst(4))
            if let range = body.range(of: "</js>") { body = String(body[..<range.lowerBound]) }
            return body
        }
        return nil
    }

    /// `<js>...</js>` 后尾随的规则段（如 `<js>...</js>ul li a` 的 `ul li a`）。
    /// 仅 `<js>` 包裹形式存在尾随段；`@js:` 无。返回 nil 表示无尾随段。
    static func jsRemainder(_ rule: String) -> String? {
        guard rule.hasPrefix("<js>"), let range = rule.range(of: "</js>") else { return nil }
        let rest = String(rule[range.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
        return rest.isEmpty ? nil : rest
    }

    static func splitRegex(_ rule: String) -> (String, String?, String?) {
        let parts = rule.components(separatedBy: "##")
        if parts.count >= 2 {
            let selector = parts[0]
            let pattern = parts[1]
            let replacement = parts.count >= 3 ? parts[2] : ""
            return (selector, pattern.isEmpty ? nil : pattern, replacement)
        }
        return (rule, nil, nil)
    }

    static func applyRegex(_ text: String, pattern: String, replacement: String?) -> String {
        guard !pattern.isEmpty else { return text }
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.dotMatchesLineSeparators]) else {
            return text
        }
        let range = NSRange(location: 0, length: (text as NSString).length)
        if let replacement, !replacement.isEmpty {
            return regex.stringByReplacingMatches(in: text, range: range, withTemplate: replacement)
        }
        return regex.stringByReplacingMatches(in: text, range: range, withTemplate: "")
    }

    /// 极简 JSONPath：`$.a.b[0].c`、`$.a[*].b`。
    static func jsonPathValues(_ path: String, text: String) -> [String] {
        guard let data = text.data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) else {
            return []
        }
        // 递归下降 `$..field`：简易 token 解析不支持，交给完整 JSONPath 实现。
        if path.contains("..") {
            return LegadoJSONPath.stringValues(path, in: root)
        }
        var current: [Any] = [root]
        var body = path
        if body.hasPrefix("$") { body.removeFirst() }
        if body.hasPrefix(".") { body.removeFirst() }

        // 拆分为 a / [0] / [*] 片段
        var tokens: [String] = []
        var buffer = ""
        for ch in body {
            if ch == "." {
                if !buffer.isEmpty { tokens.append(buffer); buffer = "" }
            } else if ch == "[" {
                if !buffer.isEmpty { tokens.append(buffer); buffer = "" }
                buffer.append(ch)
            } else if ch == "]" {
                buffer.append(ch)
                tokens.append(buffer); buffer = ""
            } else {
                buffer.append(ch)
            }
        }
        if !buffer.isEmpty { tokens.append(buffer) }

        for token in tokens {
            if token.hasPrefix("[") {
                let inner = token.dropFirst().dropLast()
                if inner == "*" {
                    var next: [Any] = []
                    for item in current {
                        if let array = item as? [Any] { next.append(contentsOf: array) }
                        else if let dict = item as? [String: Any] { next.append(contentsOf: dict.values) }
                    }
                    current = next
                } else if let index = Int(inner) {
                    current = current.compactMap { item in
                        guard let array = item as? [Any], index < array.count else { return nil }
                        return array[index]
                    }
                }
            } else {
                current = current.compactMap { ($0 as? [String: Any])?[token] }
            }
        }
        return current.map { value in
            if let s = value as? String { return s }
            if let n = value as? NSNumber { return n.stringValue }
            if let dict = value as? [String: Any] {
                return (try? JSONSerialization.data(withJSONObject: dict)).flatMap { String(data: $0, encoding: .utf8) } ?? ""
            }
            return String(describing: value)
        }
    }
}
