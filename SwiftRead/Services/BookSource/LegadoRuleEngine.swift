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
    var stage: BookSourceBusinessStage = .other
    var taskID: UUID? = nil
    var requestContextKey: String = ""

    /// 当前书籍变量作用域；搜索/发现等无书籍上下文时为空，继续使用书源级变量。
    var bookScopeKey: String? {
        let key = book["bookUrl"] ?? book["origin"] ?? ""
        return key.isEmpty ? nil : key
    }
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
        values(rule, in: document, context: context, text: text, item: item)
            .joined(separator: "\n")
    }

    /// 与 Legado `AnalyzeRule.getString(rule, isUrl = true)` 对齐：
    /// 普通选择器/属性规则命中多个节点时取首个非空结果（对应 `getString0`），
    /// 而不是像文本字段那样把多值用换行拼成一个 URL。经过 `@js:` / `<js>`
    /// 流水线时，每一步同样只把首个非空结果交给下游，避免脚本把多个链接拼成非法地址。
    static func firstValue(_ rule: String,
                           in document: HTMLDocument,
                           context: LegadoRuleContext,
                           text: String? = nil,
                           item: Any? = nil) -> String {
        values(rule, in: document, context: context, text: text, item: item, firstOnly: true)
            .first { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty } ?? ""
    }

    static func values(_ rule: String,
                       in document: HTMLDocument,
                       context: LegadoRuleContext,
                       text: String? = nil,
                       item: Any? = nil,
                       firstOnly: Bool = false) -> [String] {
        let started = Date()
        let pseudo = regexPseudo(rule)
        let parsed = splitJSRegexSuffix(pseudo.rule)
        let segments = splitSourceRule(parsed.rule)
        var output: [String]
        if segments.contains(where: { if case .js = $0 { return true }; return false }) {
            let evaluated = evaluatePipeline(segments, in: document, context: context,
                                             text: text, item: item, firstOnly: firstOnly)
            output = applyRuleRegex(evaluated, pattern: parsed.regex,
                                    replacement: parsed.replacement)
        } else {
            output = valuesDirect(pseudo.rule, in: document, context: context, text: text, item: item)
        }
        output = applyRegexPseudo(output, patterns: pseudo.patterns)
        if firstOnly { output = firstNonEmpty(output) }
        BookSourcePerformanceMonitor.shared.record(
            stage: .ruleEvaluate,
            sourceID: context.source.id.uuidString,
            bookName: context.book["name"] ?? "",
            chapterName: context.chapter["title"] ?? "",
            startedAt: started,
            inputBytes: text?.utf8.count ?? rule.utf8.count,
            outputBytes: output.reduce(0) { $0 + $1.utf8.count },
            nodeCount: output.count)
        return output
    }

    private static func valuesDirect(_ rule: String,
                                     in document: HTMLDocument,
                                     context: LegadoRuleContext,
                                     text: String? = nil,
                                     item: Any? = nil) -> [String] {
        var trimmed = rule.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        // `@get:{key}`：整规则为变量取值（Legado 通用语法，优质粉鲍等短剧集书源使用）。
        if let getKey = BookSourceService.getRuleKey(trimmed) {
            let scope = context.source.sourceURL
            let stored = BookSourceVariableStore.shared.scopedVariable(
                getKey, for: scope, bookKey: context.bookScopeKey) ?? ""
            return stored.isEmpty ? [] : [stored]
        }
        // `@put:{key:value}` 后缀：剥离后求值主规则，并把 value 存入变量。
        // value 是对同一文档的独立求值，可立即执行（与主规则求值顺序无关）。
        if let parsed = BookSourceService.splitPutRules(trimmed) {
            let scope = context.source.sourceURL
            for put in parsed.puts {
                let putValue: String
                if let putRule = put.rule {
                    if putRule.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("$"),
                       let item, !(item is String) {
                        putValue = LegadoJSONPath.stringValues(putRule, in: item)
                            .joined(separator: "\n")
                    } else {
                        putValue = self.value(putRule, in: document, context: context,
                                              text: text, item: item)
                    }
                } else {
                    putValue = put.literal ?? ""
                }
                BookSourceVariableStore.shared.setScopedVariable(
                    putValue, key: put.key, for: scope, bookKey: context.bookScopeKey)
            }
            trimmed = parsed.main
            if trimmed.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                if let text, !text.isEmpty { return [text] }
                let html = document.root.outerHTML
                return html.isEmpty ? [] : [html]
            }
        }
        // 阅读 3.0 的 `{{...}}` 模板：先展开再按普通规则处理。
        // 模板本身可能带 `##正则##替换`；先按模板边界拆出外层正则，避免把模板结果
        //（例如简介中的换行/标点）误当成选择器，或把模板里的 `##` 误拆。
        let templateRegex = splitTemplateAwareRegex(trimmed)
        let templateBody = templateRegex.regex != nil ? templateRegex.body : trimmed
        let templateDriven = isTemplateDrivenRule(templateBody)
        let resolvedPattern = expandTemplateFragment(templateRegex.regex, item: item,
                                                     document: document, context: context)
        let resolvedReplacement = expandTemplateFragment(templateRegex.replacement, item: item,
                                                         document: document, context: context)
        var templateBase = templateBody
        if let expanded = expandTemplates(templateBody, item: item, document: document, context: context) {
            if templateDriven {
                var value = expanded
                if let pattern = resolvedPattern {
                    value = applyRegex(value, pattern: pattern, replacement: resolvedReplacement)
                }
                let final = value.trimmingCharacters(in: .whitespacesAndNewlines)
                return final.isEmpty ? [] : [final]
            }
            templateBase = expanded
        } else if templateDriven {
            return []
        }
        if let pattern = resolvedPattern {
            trimmed = templateBase + "##" + pattern + "##" + (resolvedReplacement ?? "")
        } else {
            trimmed = templateBase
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
        if let jsRange = trimmed.range(of: "@js:", options: .caseInsensitive) {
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
                  isAttributeStep(attribute) {
            // 选择器末尾是属性名（`img@src`、`class.content@tag.img@data-original`）：
            // 图片规则普遍这么写，只取 textContent 会得到一堆空串。
            let nodes = document.select(nodeSelector)
            let attributeValues = nodes.compactMap { $0.attribute(attribute) }
                .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            result = attributeValues.isEmpty ? nodes.map { $0.textContent } : attributeValues
        } else {
            let nodes = document.select(selector)
            // 选择器末步可能是 `@textNodes` / `@html`，返回的合成文本节点里含有
            // 段落换行或 HTML；不能再经过 jsoupText 的空白折叠，否则正文会被压成一段。
            result = nodes.map { $0.isText ? $0.textContent : $0.jsoupText }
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
                       context: LegadoRuleContext,
                       firstOnly: Bool = false) -> [String] {
        let started = Date()
        let pseudo = regexPseudo(rule)
        let parsed = splitJSRegexSuffix(pseudo.rule)
        let segments = splitSourceRule(parsed.rule)
        var output: [String]
        if segments.contains(where: { if case .js = $0 { return true }; return false }) {
            let evaluated = evaluatePipeline(segments, in: nodes, context: context,
                                             firstOnly: firstOnly)
            output = applyRuleRegex(evaluated, pattern: parsed.regex,
                                    replacement: parsed.replacement)
        } else {
            output = valuesDirect(pseudo.rule, in: nodes, context: context)
        }
        output = applyRegexPseudo(output, patterns: pseudo.patterns)
        if firstOnly { output = firstNonEmpty(output) }
        BookSourcePerformanceMonitor.shared.record(
            stage: .ruleEvaluate,
            sourceID: context.source.id.uuidString,
            bookName: context.book["name"] ?? "",
            chapterName: context.chapter["title"] ?? "",
            startedAt: started,
            inputBytes: rule.utf8.count,
            outputBytes: output.reduce(0) { $0 + $1.utf8.count },
            nodeCount: nodes.count)
        return output
    }

    static func value(_ rule: String,
                      in nodes: [HTMLNode],
                      context: LegadoRuleContext) -> String {
        values(rule, in: nodes, context: context).joined(separator: "\n")
    }

    static func firstValue(_ rule: String,
                           in nodes: [HTMLNode],
                           context: LegadoRuleContext) -> String {
        values(rule, in: nodes, context: context, firstOnly: true)
            .first { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty } ?? ""
    }

    private static func valuesDirect(_ rule: String,
                                     in nodes: [HTMLNode],
                                     context: LegadoRuleContext) -> [String] {
        var trimmed = rule.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        // `@get:{key}` / `@put:{key:value}`：Legado 变量语法（详见 document 版说明）。
        // @get 取不到时回退当前书名——短剧集书源的 t 会被列表逐项覆盖。
        if let getKey = BookSourceService.getRuleKey(trimmed) {
            let scope = context.source.sourceURL
            let stored = BookSourceVariableStore.shared.scopedVariable(
                getKey, for: scope, bookKey: context.bookScopeKey) ?? ""
            if !stored.isEmpty { return [stored] }
            let fallback = context.book["name"] ?? ""
            return fallback.isEmpty ? [] : [fallback]
        }
        if let parsed = BookSourceService.splitPutRules(trimmed) {
            let scope = context.source.sourceURL
            for put in parsed.puts {
                let putValue: String
                if let putRule = put.rule {
                    putValue = self.value(putRule, in: nodes, context: context)
                } else {
                    putValue = put.literal ?? ""
                }
                BookSourceVariableStore.shared.setScopedVariable(
                    putValue, key: put.key, for: scope, bookKey: context.bookScopeKey)
            }
            trimmed = parsed.main
            if trimmed.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let html = nodes.map(\.outerHTML).joined()
                return html.isEmpty ? [] : [html]
            }
        }
        let templateRegex = splitTemplateAwareRegex(trimmed)
        let templateBody = templateRegex.regex != nil ? templateRegex.body : trimmed
        let templateDriven = isTemplateDrivenRule(templateBody)
        let templateDocument = (templateBody.contains("{{@@")
            || (templateRegex.regex ?? "").contains("{{@@")
            || (templateRegex.replacement ?? "").contains("{{@@"))
            ? HTMLDocument.parse(nodes.map(\.outerHTML).joined())
            : nil
        let resolvedPattern = expandTemplateFragment(templateRegex.regex, item: nil,
                                                     document: templateDocument, context: context)
        let resolvedReplacement = expandTemplateFragment(templateRegex.replacement, item: nil,
                                                         document: templateDocument, context: context)
        var templateBase = templateBody
        if templateBody.contains("{{") {
            // 逐项规则里的 `{{@@selector}}` 也要在当前节点上求值；把节点包成文档，
            // 不能传 nil，否则整段模板会被求值成空串。
            if let expanded = expandTemplates(templateBody, item: nil,
                                              document: templateDocument, context: context) {
                if templateDriven {
                    var value = expanded
                    if let pattern = resolvedPattern {
                        value = applyRegex(value, pattern: pattern, replacement: resolvedReplacement)
                    }
                    let final = value.trimmingCharacters(in: .whitespacesAndNewlines)
                    return final.isEmpty ? [] : [final]
                }
                templateBase = expanded
            } else if templateDriven {
                return []
            }
        }
        if let pattern = resolvedPattern {
            trimmed = templateBase + "##" + pattern + "##" + (resolvedReplacement ?? "")
        } else {
            trimmed = templateBase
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
        if let jsRange = trimmed.range(of: "@js:", options: .caseInsensitive) {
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
        if trimmed.contains("&&") {
            var merged: [String] = []
            for part in trimmed.components(separatedBy: "&&") {
                merged.append(contentsOf: values(part, in: nodes, context: context))
            }
            return merged.filter { !$0.isEmpty }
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
            if result.isEmpty,
               let descendantValue = firstDescendantAttribute(
                   first.trimmingCharacters(in: .whitespaces), in: nodes) {
                result = [descendantValue]
            }
        }
        if !firstStepIsExtractor {
            // 逐项规则的步骤里允许出现空步骤（`@href` → ["", "href"]）：
            // 空步骤表示「当前节点自身」，所以必须按「有实际意义的步骤」判断首尾。
            let meaningful = steps.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            var current = nodes
            var output: [String] = []
            var consumedNodeStep = false
            // 属性步骤（`a@title`、`img@src`）取不到属性时必须返回空值：
            // 回退成元素文字会把导航链接（`<a href="/">首页</a>`）当成书名/地址。
            var attributeExtractionFailed = false
            for (index, s) in meaningful.enumerated() {
                let isLast = index == meaningful.count - 1
                if consumedNodeStep, let extractor = HTMLDocument.extractor(for: s) {
                    let extracted = extractor(current).map { $0.textContent }
                    if extracted.isEmpty, isAttributeStep(s) { attributeExtractionFailed = true }
                    output = extracted
                    break
                }
                // 属性步骤：`@href` / `@data-title`（当前节点自身）与 `img@data-src`（末步）。
                // 不是末步时不按属性处理，避免把同名的标签选择器判成属性。
                if isLast,
                   !current.isEmpty,
                   current.contains(where: { $0.attribute(s) != nil }) {
                    output = current.compactMap { $0.attribute(s) }
                    break
                }
                // 末步是纯属性规则（`@href` / `@src`）但当前节点没有该属性：
                // 在后代里找第一个带该属性的节点。
                //
                // 这条分支是必需的：目录 JS 常返回 `<a href="...">名称</a>` 这样的
                // HTML 片段，`convertFragments` 会把它解析成 `#document` 根节点，
                // 根节点本身没有 href。若直接退回 `textContent`，
                // `@href` 就会返回章节名（松子漫画的章节地址变成「详情页 + 章节名」，
                // 打开正文时拿到详情页，报「没有取到任何图片」）。
                if isLast,
                   !consumedNodeStep,
                   s.hasPrefix("@") || ["href", "src", "data-src", "data-original", "content"]
                       .contains(s),
                   let descendantValue = firstDescendantAttribute(s, in: current) {
                    output = [descendantValue]
                    break
                }
                // 首步就是终止符（`@href`、`@src`、`text`）：直接作用于当前节点。
                if !consumedNodeStep, let extractor = HTMLDocument.extractor(for: s), !current.isEmpty {
                    output = extractor(current).map { $0.textContent }
                    break
                }
                // 首个步骤允许命中节点自身：`chapterList` 已选到 `<a>`、
                // `chapterName` 又写 `a@text` 时，只在后代里找会得到空串。
                current = HTMLDocument.descendantsMatching(s, in: current, includeSelf: !consumedNodeStep)
                consumedNodeStep = true
            }
            if attributeExtractionFailed {
                result = []
            } else {
                result = output.isEmpty ? current.map { $0.jsoupText } : output
            }
        }
        if let regex {
            result = result.map { applyRegex($0, pattern: regex, replacement: replacement) }
        }
        return result.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    // MARK: - 规则分段

    enum RuleSegment {
        case rule(String)
        case js(String)
    }

    /// Legado 的 `##正则##替换` 作用于整条规则的最终结果；当规则里含 JS 时，
    /// 正则后缀不属于 JS 源码，必须在执行脚本前拆出来（否则 `@js:` 会把后缀吞进 JS）。
    private static func splitJSRegexSuffix(_ rule: String)
        -> (rule: String, regex: String?, replacement: String?) {
        let tagOpen = rule.range(of: "<js>", options: .caseInsensitive)
        let jsPrefix = rule.range(of: "@js:", options: .caseInsensitive)
        if let open = tagOpen,
           (jsPrefix == nil || open.lowerBound < jsPrefix!.lowerBound),
           let close = rule.range(of: "</js>", options: .caseInsensitive,
                                  range: open.upperBound..<rule.endIndex) {
            let suffixStart = close.upperBound
            if let hash = rule.range(of: "##", range: suffixStart..<rule.endIndex) {
                let body = String(rule[..<hash.lowerBound])
                let parts = String(rule[hash.upperBound...]).components(separatedBy: "##")
                return (body, parts.first, parts.count > 1 ? parts[1] : "")
            }
        }
        guard let jsRange = jsPrefix else {
            return (rule, nil, nil)
        }
        let tailStart = jsRange.upperBound
        let delimiters = jsRegexDelimiters(in: rule, from: tailStart)
        guard !delimiters.isEmpty else { return (rule, nil, nil) }
        // 阅读允许省略末尾替换段：`@js:...##正则` 等价于替换为空串。
        // 若把单个 `##` 留给 JSContext，会直接报 Invalid character: '#'。
        if delimiters.count == 1 {
            let hash = delimiters[0]
            let body = String(rule[..<hash.lowerBound])
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let pattern = String(rule[hash.upperBound...])
            return (body, pattern.isEmpty ? nil : pattern, "")
        }
        let patternStart = delimiters[delimiters.count - 2]
        let patternEnd = delimiters[delimiters.count - 1]
        let pattern = String(rule[patternStart.upperBound..<patternEnd.lowerBound])
        let replacement = String(rule[patternEnd.upperBound...])
        let body = String(rule[..<patternStart.lowerBound])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return (body, pattern.isEmpty ? nil : pattern, replacement)
    }

    /// 找到 JS 代码中不在字符串、模板字符串、正则字面量或注释里的 `##`。
    /// 这些 `##` 才是 Legado 的正则后缀分隔符，字符串里的 `##` 不能拆。
    private static func jsRegexDelimiters(in code: String,
                                          from start: String.Index) -> [Range<String.Index>] {
        enum ScanState {
            case normal, singleQuote, doubleQuote, template
            case lineComment, blockComment, regex, regexClass
        }
        var result: [Range<String.Index>] = []
        var state: ScanState = .normal
        var index = start
        var lastSignificant: Character = "("

        func skipEscape(_ position: String.Index) -> String.Index {
            let next = code.index(after: position)
            return next < code.endIndex ? code.index(after: next) : code.endIndex
        }

        while index < code.endIndex {
            let ch = code[index]
            switch state {
            case .normal:
                if ch == "'" {
                    state = .singleQuote
                    index = code.index(after: index)
                    continue
                }
                if ch == "\"" {
                    state = .doubleQuote
                    index = code.index(after: index)
                    continue
                }
                if ch == "`" {
                    state = .template
                    index = code.index(after: index)
                    continue
                }
                if ch == "/" {
                    let next = code.index(after: index)
                    if next < code.endIndex {
                        let nextCh = code[next]
                        if nextCh == "/" {
                            state = .lineComment
                            index = code.index(after: next)
                            continue
                        }
                        if nextCh == "*" {
                            state = .blockComment
                            index = code.index(after: next)
                            continue
                        }
                        if canStartRegex(in: code, at: index, lastSignificant: lastSignificant) {
                            state = .regex
                            index = next
                            continue
                        }
                    }
                }
                if ch == "#" {
                    let next = code.index(after: index)
                    if next < code.endIndex, code[next] == "#" {
                        result.append(index..<code.index(after: next))
                        index = code.index(after: next)
                        lastSignificant = "#"
                        continue
                    }
                }
                if !ch.isWhitespace { lastSignificant = ch }
                index = code.index(after: index)
            case .singleQuote:
                if ch == "\\" {
                    index = skipEscape(index)
                } else {
                    if ch == "'" { state = .normal; lastSignificant = "'" }
                    index = code.index(after: index)
                }
            case .doubleQuote:
                if ch == "\\" {
                    index = skipEscape(index)
                } else {
                    if ch == "\"" { state = .normal; lastSignificant = "\"" }
                    index = code.index(after: index)
                }
            case .template:
                if ch == "\\" {
                    index = skipEscape(index)
                } else {
                    if ch == "`" { state = .normal; lastSignificant = "`" }
                    index = code.index(after: index)
                }
            case .lineComment:
                if ch == "\n" { state = .normal; lastSignificant = "(" }
                index = code.index(after: index)
            case .blockComment:
                if ch == "*" {
                    let next = code.index(after: index)
                    if next < code.endIndex, code[next] == "/" {
                        state = .normal
                        index = code.index(after: next)
                        continue
                    }
                }
                index = code.index(after: index)
            case .regex:
                if ch == "\\" {
                    index = skipEscape(index)
                } else {
                    if ch == "[" { state = .regexClass }
                    else if ch == "/" { state = .normal; lastSignificant = "/" }
                    index = code.index(after: index)
                }
            case .regexClass:
                if ch == "\\" {
                    index = skipEscape(index)
                } else {
                    if ch == "]" { state = .regex }
                    index = code.index(after: index)
                }
            }
        }
        return result
    }

    private static func canStartRegex(in code: String,
                                      at slash: String.Index,
                                      lastSignificant: Character) -> Bool {
        if lastSignificant.isLetter || lastSignificant.isNumber
            || lastSignificant == "_" || lastSignificant == "$" {
            var cursor = slash
            while cursor > code.startIndex {
                let previous = code.index(before: cursor)
                if code[previous].isWhitespace { cursor = previous } else { break }
            }
            let wordEnd = cursor
            while cursor > code.startIndex {
                let previous = code.index(before: cursor)
                let ch = code[previous]
                if ch.isLetter || ch.isNumber || ch == "_" || ch == "$" {
                    cursor = previous
                } else {
                    break
                }
            }
            let word = String(code[cursor..<wordEnd])
            let keywords: Set<String> = [
                "return", "case", "throw", "typeof", "instanceof", "in", "of",
                "delete", "void", "yield", "await", "else", "do"
            ]
            return keywords.contains(word)
        }
        if [")", "]", "}", "'", "\"", "`"].contains(lastSignificant) { return false }
        return true
    }

    private static func applyRuleRegex(_ values: [String],
                                       pattern: String?,
                                       replacement: String?) -> [String] {
        guard let pattern, !pattern.isEmpty else { return values }
        return values.map { applyRegex($0, pattern: pattern, replacement: replacement) }
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    /// Legado `AnalyzeRule.splitSourceRule` 语义：`<js>...</js>` 可夹在规则链中，
    /// `@js:` 消费其后的全部内容；其余片段仍按普通选择器/JSONPath/正则求值。
    static func splitSourceRule(_ rule: String) -> [RuleSegment] {
        guard !rule.isEmpty else { return [] }
        let templates = templateSegments(rule)
        let putRanges = putRuleRanges(rule)
        func insideTemplate(_ index: String.Index) -> Bool {
            templates.contains { $0.range.contains(index) }
        }
        func insidePut(_ index: String.Index) -> Bool {
            putRanges.contains { $0.contains(index) }
        }
        var output: [RuleSegment] = []
        var cursor = rule.startIndex
        while cursor < rule.endIndex {
            let remaining = rule[cursor...]
            let jsPrefix = remaining.range(of: "@js:", options: .caseInsensitive)
            let tagOpen = remaining.range(of: "<js>", options: .caseInsensitive)
            var next: (kind: Int, range: Range<String.Index>)?
            for candidate in [(1, jsPrefix), (2, tagOpen)] {
                guard let range = candidate.1,
                      !insideTemplate(range.lowerBound),
                      !insidePut(range.lowerBound) else { continue }
                if next == nil || range.lowerBound < next!.range.lowerBound {
                    next = (candidate.0, range)
                }
            }
            guard let found = next else {
                let rest = String(rule[cursor...]).trimmingCharacters(in: .whitespacesAndNewlines)
                if !rest.isEmpty { output.append(.rule(rest)) }
                break
            }
            let prefix = String(rule[cursor..<found.range.lowerBound])
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !prefix.isEmpty { output.append(.rule(prefix)) }
            if found.kind == 1 {
                output.append(.js(String(rule[found.range.upperBound...])))
                break
            }
            let bodyStart = found.range.upperBound
            if let close = rule.range(of: "</js>", options: .caseInsensitive,
                                      range: bodyStart..<rule.endIndex) {
                output.append(.js(String(rule[bodyStart..<close.lowerBound])))
                cursor = close.upperBound
            } else {
                output.append(.js(String(rule[bodyStart...])))
                break
            }
        }
        return output
    }

    /// `@put:{...}` 的规则值本身可以是 `@js:` / `<js>`，这些脚本属于变量赋值，
    /// 不是主规则流水线的后续阶段。找出范围让 `splitSourceRule` 跳过它们。
    private static func putRuleRanges(_ rule: String) -> [Range<String.Index>] {
        var ranges: [Range<String.Index>] = []
        var cursor = rule.startIndex
        while cursor < rule.endIndex,
              let open = rule.range(of: "@put:{", range: cursor..<rule.endIndex) {
            var depth = 1
            var index = open.upperBound
            var quote: Character?
            var escaped = false
            var close: String.Index?
            while index < rule.endIndex {
                let character = rule[index]
                if let activeQuote = quote {
                    if escaped {
                        escaped = false
                    } else if character == "\\" {
                        escaped = true
                    } else if character == activeQuote {
                        quote = nil
                    }
                    index = rule.index(after: index)
                    continue
                }
                if character == "\"" || character == "'" {
                    quote = character
                } else if character == "{" {
                    depth += 1
                } else if character == "}" {
                    depth -= 1
                    if depth == 0 {
                        close = index
                        break
                    }
                }
                index = rule.index(after: index)
            }
            guard let close else { break }
            let end = rule.index(after: close)
            ranges.append(open.lowerBound..<end)
            cursor = end
        }
        return ranges
    }

    private static func evaluatePipeline(_ segments: [RuleSegment],
                                         in document: HTMLDocument,
                                         context: LegadoRuleContext,
                                         text: String?,
                                         item: Any?,
                                         firstOnly: Bool) -> [String] {
        var currentDocument = document
        var currentText = text
        var currentItem = item
        var output: [String] = []
        for (index, segment) in segments.enumerated() {
            switch segment {
            case .rule(let rule):
                if index == 0 {
                    output = valuesDirect(rule, in: currentDocument, context: context,
                                          text: currentText, item: currentItem)
                } else {
                    let input = output.joined(separator: "\n")
                    currentDocument = HTMLDocument.parse(input)
                    currentText = input
                    currentItem = nil
                    output = valuesDirect(rule, in: currentDocument, context: context,
                                          text: currentText, item: nil)
                }
            case .js(let code):
                if index == 0 {
                    if let currentItem, !(currentItem is String) {
                        output = LegadoJavaScriptEngine.shared.evaluateRule(code,
                                                                            item: currentItem,
                                                                            context: context)
                    } else {
                        output = LegadoJavaScriptEngine.shared.evaluateRule(code,
                                                                            document: currentDocument,
                                                                            text: currentText,
                                                                            context: context)
                    }
                } else {
                    output = LegadoJavaScriptEngine.shared.evaluateRule(
                        code,
                        document: nil,
                        text: output.joined(separator: "\n"),
                        context: context
                    )
                }
            }
            if firstOnly { output = firstNonEmpty(output) }
        }
        return output
    }

    private static func evaluatePipeline(_ segments: [RuleSegment],
                                         in nodes: [HTMLNode],
                                         context: LegadoRuleContext,
                                         firstOnly: Bool) -> [String] {
        var output: [String] = []
        for (index, segment) in segments.enumerated() {
            switch segment {
            case .rule(let rule):
                if index == 0 {
                    output = valuesDirect(rule, in: nodes, context: context)
                } else {
                    let input = output.joined(separator: "\n")
                    let document = HTMLDocument.parse(input)
                    output = valuesDirect(rule, in: document, context: context, text: input)
                }
            case .js(let code):
                if index == 0 {
                    output = LegadoJavaScriptEngine.shared.evaluateRule(code,
                                                                        nodes: nodes,
                                                                        text: nil,
                                                                        context: context)
                } else {
                    output = LegadoJavaScriptEngine.shared.evaluateRule(
                        code,
                        document: nil,
                        text: output.joined(separator: "\n"),
                        context: context
                    )
                }
            }
            if firstOnly { output = firstNonEmpty(output) }
        }
        return output
    }

    private static func firstNonEmpty(_ values: [String]) -> [String] {
        values.first { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .map { [$0] } ?? []
    }

    // MARK: - 模板

    /// 把模板之外的外层 `##正则##替换` 拆出来。
    ///
    /// `{{@@selector@attr##regex##repl}}` 里的 `##` 属于模板表达式本身，不能在这里拆。
    private static func splitTemplateAwareRegex(_ rule: String)
        -> (body: String, regex: String?, replacement: String?) {
        guard rule.contains("##") else { return (rule, nil, nil) }
        let templates = templateSegments(rule)
        func insideTemplate(_ index: String.Index) -> Bool {
            templates.contains { $0.range.contains(index) }
        }
        var delimiters: [Range<String.Index>] = []
        var searchStart = rule.startIndex
        while searchStart < rule.endIndex,
              let range = rule.range(of: "##", range: searchStart..<rule.endIndex) {
            if !insideTemplate(range.lowerBound) { delimiters.append(range) }
            searchStart = range.upperBound
        }
        guard let first = delimiters.first else { return (rule, nil, nil) }
        let body = String(rule[..<first.lowerBound])
        if let second = delimiters.dropFirst().first {
            let pattern = String(rule[first.upperBound..<second.lowerBound])
            let replacement = String(rule[second.upperBound...])
            return (body, pattern, replacement)
        }
        let pattern = String(rule[first.upperBound...])
        return (body, pattern, "")
    }

    private static func expandTemplateFragment(_ fragment: String?,
                                               item: Any?,
                                               document: HTMLDocument?,
                                               context: LegadoRuleContext) -> String? {
        guard let fragment, fragment.contains("{{") else { return fragment }
        return expandTemplates(fragment, item: item, document: document,
                               context: context) ?? fragment
    }

    /// 规则是否由模板直接产出值（而不是“模板拼进选择器后再选择”）。
    private static func isTemplateDrivenRule(_ rule: String) -> Bool {
        guard rule.contains("{{") else { return false }
        let templates = templateSegments(rule)
        guard !templates.isEmpty else { return false }
        var remainder = rule
        for template in templates.reversed() {
            remainder.removeSubrange(template.range)
        }
        let text = remainder.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty { return true }
        let structuralMarkers = [
            "@", "##", "&&", "||", "[", "]", "#", ">",
            "~=", ":eq(", ":contains(", ":not(", ":nth-"
        ]
        if structuralMarkers.contains(where: { text.contains($0) }) { return false }
        let lower = text.lowercased()
        if lower.hasPrefix("class.") || lower.hasPrefix("tag.")
            || lower.hasPrefix("id.") || lower.hasPrefix("text.")
            || lower.hasPrefix("@css:") || lower.hasPrefix("css:")
            || lower.hasPrefix("//") || lower.hasPrefix("$") {
            return false
        }
        return true
    }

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
        let segments = templateSegments(rule)
        guard !segments.isEmpty else {
            // `{{` 存在但没有成对闭合：保留原文，并把情况写进执行日志（不静默吞掉）。
            logTemplateIssue("模板表达式未闭合，已跳过求值：\(rule.prefix(120))")
            return nil
        }
        // 整条规则就是一个模板时按「列表」语义求值（`{{["a","b"]}}` → 多值）；
        // 模板嵌在 URL 里时只取第一个值，否则会拼出带换行的非法地址。
        let wholeRule = segments.count == 1
            && rule.trimmingCharacters(in: .whitespacesAndNewlines) == String(rule[segments[0].range])
        var result = rule
        for segment in segments.reversed() {
            let expression = segment.expression.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let value = templateValue(expression, item: item, document: document,
                                            context: context, joined: wholeRule) else {
                continue
            }
            result.replaceSubrange(segment.range, with: value)
        }
        return result == rule ? nil : result
    }

    /// 扫描 `{{...}}` 片段，返回（范围, 表达式），按出现顺序。
    ///
    /// 不能用非贪婪正则：`{{(function(){if(a){return "x"}})()}}` 里函数体末尾的
    /// `}}` 会被当成模板结束，表达式被截成语法错误；`{{"a}}b"}}` 这种字符串内的
    /// `}}` 同样会提前截断。这里按花括号深度 + 字符串字面量（含转义）扫描。
    static func templateSegments(_ text: String) -> [(range: Range<String.Index>, expression: String)] {
        var segments: [(Range<String.Index>, String)] = []
        var cursor = text.startIndex
        while cursor < text.endIndex {
            guard text[cursor] == "{" else {
                cursor = text.index(after: cursor)
                continue
            }
            let second = text.index(after: cursor)
            guard second < text.endIndex, text[second] == "{" else {
                cursor = text.index(after: cursor)
                continue
            }
            let bodyStart = text.index(after: second)
            var scan = bodyStart
            var depth = 0
            var quote: Character?
            var lastSignificant: Character?
            var closing: String.Index?
            while scan < text.endIndex {
                let ch = text[scan]
                if let activeQuote = quote {
                    if ch == "\\" {
                        scan = text.index(after: scan)
                        if scan < text.endIndex { scan = text.index(after: scan) }
                        continue
                    }
                    if ch == activeQuote { quote = nil }
                    if !ch.isWhitespace { lastSignificant = ch }
                    scan = text.index(after: scan)
                    continue
                }
                if ch == "/" {
                    let next = text.index(after: scan)
                    if next < text.endIndex, text[next] == "/" {
                        // 行注释：整行跳过，注释里的 `}}` 不是模板结束。
                        while scan < text.endIndex, text[scan] != "\n" {
                            scan = text.index(after: scan)
                        }
                        continue
                    }
                    if next < text.endIndex, text[next] == "*" {
                        // 块注释：跳到 `*/`。
                        var cursor = text.index(after: next)
                        while cursor < text.endIndex {
                            if text[cursor] == "*" {
                                let after = text.index(after: cursor)
                                if after < text.endIndex, text[after] == "/" {
                                    cursor = text.index(after: after)
                                    break
                                }
                            }
                            cursor = text.index(after: cursor)
                        }
                        scan = cursor
                        continue
                    }
                    // 正则字面量：`/href="..." class="search"/` 里的引号与 `{}` 不是字符串/代码块，
                    // 按引号处理会把整段表达式截断（毒牙的 searchUrl 正是这种写法）。
                    if regexPrefixCharacters.contains(lastSignificant ?? " ") {
                        scan = skipRegexLiteral(text, from: scan)
                        lastSignificant = "/"
                        continue
                    }
                }
                if ch == "\"" || ch == "'" || ch == "`" {
                    quote = ch
                } else if ch == "{" {
                    depth += 1
                } else if ch == "}" {
                    if depth > 0 {
                        depth -= 1
                    } else {
                        let next = text.index(after: scan)
                        if next < text.endIndex, text[next] == "}" {
                            closing = scan
                            break
                        }
                    }
                }
                if !ch.isWhitespace { lastSignificant = ch }
                scan = text.index(after: scan)
            }
            guard let end = closing else { break }
            let segmentEnd = text.index(after: text.index(after: end))
            segments.append((cursor..<segmentEnd, String(text[bodyStart..<end])))
            cursor = segmentEnd
        }
        return segments
    }

    /// 可以出现在正则字面量之前的字符（`( , = : [ ! & | ? { } ; + - * % ~ ^`）。
    static let regexPrefixCharacters = Set("(,=:[!&|?{};+-*%~^".map { $0 })

    /// 从正则字面量的起始 `/` 跳到结束 `/`（含 flags）；识别失败时只前进一个字符。
    static func skipRegexLiteral(_ text: String, from open: String.Index) -> String.Index {
        let fallback = text.index(after: open)
        var cursor = text.index(after: open)
        var escaped = false
        var inClass = false
        while cursor < text.endIndex {
            let ch = text[cursor]
            if escaped {
                escaped = false
            } else if ch == "\\" {
                escaped = true
            } else if ch == "\n" {
                // 正则不能跨行：这不是正则字面量，按除号处理。
                return fallback
            } else if inClass {
                if ch == "]" { inClass = false }
            } else if ch == "[" {
                inClass = true
            } else if ch == "/" {
                cursor = text.index(after: cursor)
                while cursor < text.endIndex, text[cursor].isLetter {
                    cursor = text.index(after: cursor)
                }
                return cursor
            }
            cursor = text.index(after: cursor)
        }
        return fallback
    }

    /// 模板/脚本求值失败的诊断入口（避免异常被静默吞掉）。
    static func logTemplateIssue(_ message: String) {
        Task { @MainActor in LegadoExecutionLog.shared.append(message) }
    }

    private static func templateValue(_ expression: String,
                                      item: Any?,
                                      document: HTMLDocument?,
                                      context: LegadoRuleContext,
                                      joined: Bool = false) -> String? {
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
            // `{{@@选择器@属性##正则##替换}}` 内部就是一条完整 Legado 规则，
            // 不能按最后一个 `@` 硬拆，否则 `##正则##替换` 会被误当成属性名。
            let inner = String(expression.dropFirst(2))
            return values(inner, in: document, context: context).joined(separator: "\n")
        }
        // `{{@json:$.data.id}}`：详情 / 目录地址模板里常见，按 JSONPath 在当前对象上取值。
        if expression.lowercased().hasPrefix("@json:") {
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
                    let argument = String(name.dropFirst("getVariable(".count).dropLast())
                        .trimmingCharacters(in: .whitespaces)
                    guard !argument.isEmpty else {
                        return BookSourceVariableStore.shared.sourceVariable(
                            for: context.source.sourceURL)
                    }
                    let key = argument
                        .trimmingCharacters(in: CharacterSet(charactersIn: "'\""))
                    return BookSourceVariableStore.shared.variable(key, for: context.source.sourceURL) ?? ""
                }
                return ""
            }
        }
        if expression.hasPrefix("book.") || expression.hasPrefix("chapter.") {
            let parts = expression.split(separator: ".", maxSplits: 1)
            guard parts.count == 2 else { return "" }
            let key = String(parts[1])
            if parts[0] == "book" {
                if let value = context.book[key], !value.isEmpty { return value }
                return BookSourceVariableStore.shared.scopedVariable(
                    key,
                    for: context.source.sourceURL,
                    bookKey: context.bookScopeKey) ?? ""
            }
            return context.chapter[key] ?? ""
        }
        if expression.hasPrefix("java.") || expression.hasPrefix("(") {
            return evaluateTemplateExpression(expression, context: context, joined: joined)
        }
        // `{{baseUrl.match(/bookId=(\d+)/)[1]}}`：逐章模板里非常常见。
        // 这类表达式只依赖页面地址，用原生正则求值，避免上万章时每章都新建一次 JSContext。
        if let value = baseURLExpression(expression, base: context.baseURL?.absoluteString ?? "") {
            return value
        }
        // 其余表达式按 JS 求值：`{{book.name}}` 这类写法在目录/正文模板里也会出现。
        return evaluateTemplateExpression(expression, context: context, joined: joined)
    }

    /// 模板表达式求值：IIFE / `java.xxx()` / 取值表达式走同一条 JS 通道。
    ///
    /// 异常不会静默丢弃——JS 引擎本身会记录 `JS 异常: ...`，这里再补一条带表达式的记录，
    /// 否则书源表现为「搜索地址为空」，却没有可诊断的线索。
    private static func evaluateTemplateExpression(_ expression: String,
                                                  context: LegadoRuleContext,
                                                  joined: Bool = false) -> String {
        let output = LegadoJavaScriptEngine.shared.evaluate(expression, result: "", context: context)
        if joined, output.count > 1 {
            return output.joined(separator: "\n")
        }
        guard let value = output.first else {
            if expression.contains("(") {
                logTemplateIssue("模板表达式没有返回值：\(expression.prefix(160))")
            }
            return ""
        }
        return value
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
    /// 尾部是常见属性名或 `data-*` / `aria-*` 时按属性取值；
    /// `text` / `html` / `all` 这类是取值终止符，不在这里处理。
    static let attributeSteps: Set<String> = ["src", "href", "content", "title", "alt", "value",
                                             "poster", "srcset", "action", "contenturl",
                                             "style", "class", "id", "name", "type", "rel",
                                             "target", "width", "height", "datetime", "loading",
                                             "role", "lang",
                                             "data-src", "data-original", "data-url", "data-lazy-src",
                                             "data-actualsrc", "data-echo", "data-real-src",
                                             "data-srcset"]

    static func isAttributeStep(_ attribute: String) -> Bool {
        let lower = attribute.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return attributeSteps.contains(lower)
            || lower.hasPrefix("data-") || lower.hasPrefix("aria-")
    }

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
        guard rule.lowercased().hasPrefix("@json:") else { return nil }
        var path = String(rule.dropFirst("@json:".count))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !path.isEmpty else { return nil }
        if !path.hasPrefix("$") { path = "$." + path }
        return path
    }

    static func jsBody(_ rule: String) -> String? {
        let trimmed = rule.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = trimmed.lowercased()
        if lower.hasPrefix("@js:") { return String(trimmed.dropFirst(4)) }
        if lower.hasPrefix("<js>") {
            var body = String(trimmed.dropFirst(4))
            if let range = body.range(of: "</js>", options: .caseInsensitive) {
                body = String(body[..<range.lowerBound])
            }
            return body
        }
        return nil
    }

    /// 规则整体是否就是一个地址 / 请求描述，而不是选择器。
    ///
    /// `nextTocUrl` / `nextContentUrl` 常见写法是 `/toc/{{page}}.html`、`?page=2`、
    /// 甚至整段 `url,{method:POST,body:...}`。这类规则必须直接当请求构造，
    /// 送进选择器求值只会命中 0 个节点（表现为「没有下一页」）。
    static func looksLikeRequestRule(_ rule: String) -> Bool {
        let text = rule.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return false }
        if text.hasPrefix("http://") || text.hasPrefix("https://") { return true }
        if text.hasPrefix("//") || text.hasPrefix("/") { return true }
        // 对象形式的请求描述（`{"url":...}`）与 JSON 数组（多页地址）。
        if text.hasPrefix("{") || text.hasPrefix("[") { return true }
        return false
    }

    /// 列表级 `@js:` 后缀：`选择器@js:脚本`。
    ///
    /// 返回 (选择器, 脚本)；规则本身以 `@js:` 开头时返回 nil——那是「整个响应当输入」的
    /// 整段脚本形态，由 `jsBody` 处理，两者不能混为一谈。
    static func listScript(_ rule: String) -> (selector: String, js: String)? {
        guard let range = rule.range(of: "@js:", options: .caseInsensitive),
              range.lowerBound != rule.startIndex else { return nil }
        let selector = String(rule[..<range.lowerBound])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let js = String(rule[range.upperBound...])
        guard !selector.isEmpty,
              !js.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return (selector, js)
    }

    /// `<js>...</js>` 后尾随的规则段（如 `<js>...</js>ul li a` 的 `ul li a`）。
    /// 仅 `<js>` 包裹形式存在尾随段；`@js:` 无。返回 nil 表示无尾随段。
    static func jsRemainder(_ rule: String) -> String? {
        guard rule.lowercased().hasPrefix("<js>"),
              let range = rule.range(of: "</js>", options: .caseInsensitive) else { return nil }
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

    /// 阅读 3.0 的 `:regex('pattern')`：对取值结果再做一次正则提取（有捕获组时取组 1）。
    ///
    /// 书源里两种位置都会出现：
    /// - 选择器段：`td.info_text:regex('状态：(.*?)')@text`
    /// - 终止符之后：`span.list-author-1@text:regex('作者：(.*?)')`
    /// 它不是 CSS 伪类，不能交给选择器解析，必须先剥出来、在取值完成后统一应用。
    static func regexPseudo(_ rule: String) -> (rule: String, patterns: [String]) {
        guard rule.range(of: ":regex(", options: .caseInsensitive) != nil else {
            return (rule, [])
        }
        var patterns: [String] = []
        var output = ""
        var cursor = rule.startIndex
        while cursor < rule.endIndex,
              let open = rule.range(of: ":regex(", options: .caseInsensitive,
                                    range: cursor..<rule.endIndex) {
            // `<js>` / `@js:` 里的同名文本是脚本代码，不能当伪类剥掉。
            let prefix = rule[..<open.lowerBound]
            let inScript = (prefix.range(of: "<js>", options: .backwards) != nil
                && prefix.range(of: "</js>", options: .backwards) == nil)
                || prefix.range(of: "@js:", options: .backwards) != nil
            guard !inScript, let pattern = regexPseudoArgument(rule, from: open.upperBound) else {
                output += rule[cursor..<open.upperBound]
                cursor = open.upperBound
                continue
            }
            patterns.append(pattern.value)
            output += rule[cursor..<open.lowerBound]
            cursor = rule.index(after: pattern.end)
        }
        output += rule[cursor...]
        return (output, patterns)
    }

    /// 从 `:regex(` 之后取参数，按括号深度找结尾，并去掉成对引号。
    private static func regexPseudoArgument(_ rule: String,
                                            from start: String.Index)
        -> (value: String, end: String.Index)? {
        var depth = 1
        var quote: Character?
        var escaped = false
        var index = start
        var close: String.Index?
        while index < rule.endIndex {
            let ch = rule[index]
            if let active = quote {
                if escaped {
                    escaped = false
                } else if ch == "\\" {
                    escaped = true
                } else if ch == active {
                    quote = nil
                }
            } else if ch == "'" || ch == "\"" {
                quote = ch
            } else if ch == "(" {
                depth += 1
            } else if ch == ")" {
                depth -= 1
                if depth == 0 { close = index; break }
            }
            index = rule.index(after: index)
        }
        guard let close else { return nil }
        var value = String(rule[start..<close]).trimmingCharacters(in: .whitespacesAndNewlines)
        if value.count >= 2,
           (value.hasPrefix("'") && value.hasSuffix("'"))
            || (value.hasPrefix("\"") && value.hasSuffix("\"")) {
            value = String(value.dropFirst().dropLast())
        }
        return (value, close)
    }

    /// 依序应用 `:regex(...)` 的图案；没有命中视为该条取值无效（返回空串后被过滤）。
    static func applyRegexPseudo(_ values: [String], patterns: [String]) -> [String] {
        guard !patterns.isEmpty else { return values }
        return values.map { value in
            var text = value
            for pattern in patterns {
                guard !pattern.isEmpty,
                      let regex = try? NSRegularExpression(pattern: pattern) else { continue }
                let range = NSRange(location: 0, length: (text as NSString).length)
                guard let match = regex.firstMatch(in: text, range: range) else { return "" }
                let group = match.numberOfRanges > 1 ? 1 : 0
                let groupRange = match.range(at: group)
                if groupRange.location != NSNotFound, groupRange.length > 0 {
                    text = (text as NSString).substring(with: groupRange)
                    continue
                }
                // 书源最常见的写法是 `作者：(.*?)`：惰性组后面没有任何锚点，正则引擎会匹配
                // 空串，直接取组 1 永远是空。这里按作者意图兜底为「紧跟匹配之后的非空白片段」，
                // 既能让 `作者：鸭九九ya` 取到值，也不会把后面 `状态：...` 一起吞进来。
                let fullRange = match.range(at: 0)
                guard fullRange.location != NSNotFound else { return "" }
                let tail = (text as NSString).substring(from: fullRange.location + fullRange.length)
                let trimmed = tail.drop(while: { $0.isWhitespace })
                let run = trimmed.prefix(while: { !$0.isWhitespace })
                guard !run.isEmpty else { return "" }
                text = String(run)
            }
            return text
        }.filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }

    /// 在后代里找第一个带指定属性的节点，返回该属性值。
    ///
    /// 用于「末步是纯属性规则（`@href` / `@src`）但当前节点本身没有该属性」的场景：
    /// 目录 JS 返回的 HTML 片段会被解析成 `#document` 根节点，`<a href>` 是它的
    /// 后代。此时必须往下找，不能退回文本 —— 否则 `@href` 会返回章节名。
    ///
    /// 按文档顺序做广度优先，保证「第一个」语义稳定（多个 `<a>` 时取最靠前的）。
    private static func firstDescendantAttribute(_ name: String,
                                                 in nodes: [HTMLNode]) -> String? {
        var queue = nodes
        var index = 0
        while index < queue.count {
            let node = queue[index]
            index += 1
            if let value = node.attribute(name), !value.isEmpty { return value }
            queue.append(contentsOf: node.children)
            // 极端深树保护：漫画站目录可达数百章，这里给一个上限避免异常页面拖死。
            if queue.count > 20_000 { break }
        }
        return nil
    }

    static func applyRegex(_ text: String, pattern: String, replacement: String?) -> String {
        guard !pattern.isEmpty else { return text }
        // 阅读的 `##正则##` 与 `replaceRegex` 沿用 Kotlin Regex 的默认 flags：
        // `.` 不跨行；确实需要跨行时必须由规则显式写 `(?s)`。
        // 不能默认开启 dotAll，否则 `第.*?章.*` 之类只清洗标题的正则会把后续整章吞掉。
        guard let regex = try? NSRegularExpression(pattern: pattern, options: []) else {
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
            } else if token == "*" {
                var next: [Any] = []
                for item in current {
                    if let array = item as? [Any] { next.append(contentsOf: array) }
                    else if let dict = item as? [String: Any] { next.append(contentsOf: dict.values) }
                }
                current = next
            } else {
                current = current.compactMap { ($0 as? [String: Any])?[token] }
            }
        }
        var output: [String] = []
        for value in current {
            if let array = value as? [Any] {
                output.append(contentsOf: array.compactMap { LegadoJSONPath.stringify($0) })
            } else if let text = LegadoJSONPath.stringify(value) {
                output.append(text)
            }
        }
        return output
    }
}
