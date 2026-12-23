import Foundation

/// 轻量 HTML DOM。
///
/// 书源规则只需要「按 class / id / 标签取节点，再读文本或属性」这一类能力，
/// 为此引入完整的 HTML 解析库会显著增加体积；这里实现一个容错的分词 + 建树器，
/// 足以覆盖阅读 3.0 默认规则的用法（class.x@tag.a@href、@textNodes、@all 等）。
final class HTMLNode {
    let tag: String
    var attributes: [String: String]
    /// 属性出现顺序（原始 HTML 顺序）。
    ///
    /// 序列化 `outerHTML` 时必须按这个顺序输出：字典本身无序，随意输出会让
    /// `data-page` / `data-page-size` 这类「前缀相同」的属性互换位置，而书源 JS
    /// 常用 `indexOf('data-page="')` + 固定窗口截取，顺序一变就取错值（书海阁
    /// 目录分页拿不到 data-page 就是这样挂的）。
    var attributeOrder: [String] = []
    var children: [HTMLNode] = []
    weak var parent: HTMLNode?
    /// 文本节点内容（tag == "#text"）
    var text: String = ""

    init(tag: String, attributes: [String: String] = [:]) {
        self.tag = tag
        self.attributes = attributes
        self.attributeOrder = attributes.keys.sorted()
    }

    /// 按原始顺序设置属性（解析器使用）。
    func setAttribute(_ name: String, _ value: String) {
        if attributes[name] == nil { attributeOrder.append(name) }
        attributes[name] = value
    }

    var isText: Bool { tag == "#text" }
    var nodeCount: Int {
        var count = 0
        var pending: [HTMLNode] = [self]
        while let node = pending.popLast() {
            count += 1
            pending.append(contentsOf: node.children)
        }
        return count
    }

    var classList: [String] {
        (attributes["class"] ?? "").split(whereSeparator: { $0 == " " || $0 == "\t" || $0 == "\n" }).map(String.init)
    }

    func hasClass(_ name: String) -> Bool {
        classList.contains(name)
    }

    func attribute(_ name: String) -> String? {
        if let value = attributes[name] { return value }
        return attributes.first { $0.key.lowercased() == name.lowercased() }?.value
    }

    /// 所有后代文本（含自身文本），空白折叠后的结果。
    var textContent: String {
        var buffer = ""
        collectText(into: &buffer)
        return HTMLNode.normalize(buffer)
    }

    /// 仅直接文本（不含子元素文本）。
    var ownText: String {
        let raw = children.filter(\.isText).map(\.text).joined()
        return HTMLNode.normalize(raw)
    }

    /// Jsoup `Element.textNodes()` 语义：只取直接文本节点，逐个 trim、过滤空值后换行拼接。
    /// `@textNodes` 不能退化成 `textContent`，否则正文里的段落边界会全部消失。
    var textNodesValue: String {
        children.compactMap { child -> String? in
            guard child.isText else { return nil }
            let value = HTMLNode.normalize(child.text)
            return value.isEmpty ? nil : value
        }.joined(separator: "\n")
    }

    /// Jsoup `Element.text()` 近似语义：块级元素之间补空格，行内文本保持连续。
    /// 只用于规则文本提取；`textContent` 仍保留给 XPath / 现有直接调用。
    var jsoupText: String {
        var buffer = ""
        appendJsoupText(to: &buffer)
        let collapsed = buffer.replacingOccurrences(of: "\u{00A0}", with: " ")
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        return collapsed
    }

    private static let blockTags: Set<String> = [
        "p", "div", "li", "ul", "ol", "dl", "dt", "dd", "table", "tr", "td", "th",
        "section", "article", "blockquote", "h1", "h2", "h3", "h4", "h5", "h6", "br"
    ]

    private func appendJsoupText(to buffer: inout String) {
        if isText {
            buffer += text
            return
        }
        let lowerTag = tag.lowercased()
        if lowerTag == "script" || lowerTag == "style" { return }
        let block = HTMLNode.blockTags.contains(lowerTag)
        if block, !buffer.isEmpty, !buffer.hasSuffix(" ") { buffer += " " }
        for child in children { child.appendJsoupText(to: &buffer) }
        if block, !buffer.hasSuffix(" ") { buffer += " " }
    }

    private func collectText(into buffer: inout String) {
        if isText { buffer += text; return }
        for child in children { child.collectText(into: &buffer) }
    }

    static func normalize(_ text: String) -> String {
        text.replacingOccurrences(of: "\u{00A0}", with: " ")
            .replacingOccurrences(of: "\r", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// 后代元素（深度优先）。
    func descendants() -> [HTMLNode] {
        var result: [HTMLNode] = []
        for child in children {
            if child.isText { continue }
            result.append(child)
            result.append(contentsOf: child.descendants())
        }
        return result
    }

    var innerHTML: String {
        children.map { $0.outerHTML }.joined()
    }

    func innerHTML(excludingTags tags: Set<String>) -> String {
        children.map { $0.outerHTML(excludingTags: tags) }.joined()
    }

    var outerHTML: String {
        if isText { return text }
        // 按原始属性顺序序列化（见 attributeOrder 注释）。
        let ordered = attributeOrder.isEmpty
            ? attributes.map { ($0.key, $0.value) }
            : attributeOrder.compactMap { key in attributes[key].map { (key, $0) } }
        let attrs = ordered.map { " \($0.0)=\"\($0.1)\"" }.joined()
        let open = "<\(tag)\(attrs)>"
        let close = HTMLDocument.voidTags.contains(tag) ? "" : "</\(tag)>"
        return open + innerHTML + close
    }

    func outerHTML(excludingTags tags: Set<String>) -> String {
        if isText { return text }
        if tags.contains(tag.lowercased()) { return "" }
        let ordered = attributeOrder.isEmpty
            ? attributes.map { ($0.key, $0.value) }
            : attributeOrder.compactMap { key in attributes[key].map { (key, $0) } }
        let attrs = ordered.map { " \($0.0)=\"\($0.1)\"" }.joined()
        let open = "<\(tag)\(attrs)>"
        let close = HTMLDocument.voidTags.contains(tag) ? "" : "</\(tag)>"
        return open + innerHTML(excludingTags: tags) + close
    }
}

final class HTMLDocument {
    let root: HTMLNode

    static let voidTags: Set<String> = [
        "area", "base", "br", "col", "embed", "hr", "img", "input",
        "link", "meta", "param", "source", "track", "wbr"
    ]

    private static let rawTextTags: Set<String> = ["script", "style"]

    init(html: String) {
        root = HTMLNode(tag: "#document")
        build(html)
    }

    static func parse(_ html: String) -> HTMLDocument {
        HTMLDocument(html: html)
    }

    /// 解析片段后作为「单个条目」使用的顶层元素；纯文本片段退回根节点。
    var topLevelElements: [HTMLNode] {
        let elements = root.children.filter { !$0.isText }
        return elements.isEmpty ? [root] : elements
    }

    // MARK: - 建树

    private func build(_ html: String) {
        var stack: [HTMLNode] = [root]
        let scalars = Array(html)
        var index = 0
        var textBuffer = ""

        func flushText() {
            guard !textBuffer.isEmpty else { return }
            let node = HTMLNode(tag: "#text")
            node.text = HTMLDocument.decodeEntities(textBuffer)
            stack.last?.children.append(node)
            node.parent = stack.last
            textBuffer.removeAll(keepingCapacity: true)
        }

        while index < scalars.count {
            let ch = scalars[index]
            if ch != "<" {
                textBuffer.append(ch)
                index += 1
                continue
            }
            // 注释 / DOCTYPE / CDATA
            if index + 3 < scalars.count, scalars[index + 1] == "!", scalars[index + 2] == "-", scalars[index + 3] == "-" {
                flushText()
                var cursor = index + 4
                while cursor + 2 < scalars.count,
                      !(scalars[cursor] == "-" && scalars[cursor + 1] == "-" && scalars[cursor + 2] == ">") {
                    cursor += 1
                }
                index = min(cursor + 3, scalars.count)
                continue
            }
            if index + 1 < scalars.count, scalars[index + 1] == "!" {
                flushText()
                while index < scalars.count, scalars[index] != ">" { index += 1 }
                index = min(index + 1, scalars.count)
                continue
            }
            // 结束标签
            if index + 1 < scalars.count, scalars[index + 1] == "/" {
                flushText()
                var cursor = index + 2
                var name = ""
                while cursor < scalars.count, scalars[cursor] != ">" {
                    name.append(scalars[cursor]); cursor += 1
                }
                let tag = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if let match = stack.lastIndex(where: { $0.tag == tag }), match > 0 {
                    stack.removeSubrange(match...)
                }
                index = min(cursor + 1, scalars.count)
                continue
            }
            // 开始标签
            guard let tagEnd = findTagEnd(scalars, from: index) else {
                textBuffer.append(ch)
                index += 1
                continue
            }
            flushText()
            let raw = String(scalars[(index + 1)..<tagEnd])
            let (tag, attrs, order, selfClosing) = parseTag(raw)
            let node = HTMLNode(tag: tag, attributes: attrs)
            node.attributeOrder = order
            stack.last?.children.append(node)
            node.parent = stack.last
            index = tagEnd + 1
            if !selfClosing && !Self.voidTags.contains(tag) {
                if Self.rawTextTags.contains(tag) {
                    // script/style 原样吞到闭合标签，避免其中的 "<" 打乱结构。
                    var cursor = index
                    var closing = ""
                    while cursor < scalars.count {
                        if scalars[cursor] == "<", cursor + 1 < scalars.count, scalars[cursor + 1] == "/" {
                            var probe = cursor + 2
                            while probe < scalars.count, scalars[probe] != ">" { closing.append(scalars[probe]); probe += 1 }
                            if closing.lowercased() == tag {
                                let content = String(scalars[index..<cursor])
                                if !content.isEmpty {
                                    let textNode = HTMLNode(tag: "#text")
                                    textNode.text = content
                                    node.children.append(textNode)
                                    textNode.parent = node
                                }
                                index = min(probe + 1, scalars.count)
                                break
                            }
                            closing.removeAll()
                        }
                        cursor += 1
                    }
                    if cursor >= scalars.count { index = scalars.count }
                } else {
                    stack.append(node)
                }
            }
        }
        flushText()
    }

    private func findTagEnd(_ scalars: [Character], from start: Int) -> Int? {
        var cursor = start + 1
        var quote: Character?
        while cursor < scalars.count {
            let ch = scalars[cursor]
            if let q = quote {
                if ch == q { quote = nil }
            } else if ch == "\"" || ch == "'" {
                quote = ch
            } else if ch == ">" {
                return cursor
            }
            cursor += 1
        }
        return nil
    }

    private func parseTag(_ raw: String) -> (String, [String: String], [String], Bool) {
        var content = raw
        var selfClosing = false
        if content.hasSuffix("/") {
            selfClosing = true
            content.removeLast()
        }
        var scanner = Array(content)
        var i = 0
        var name = ""
        while i < scanner.count, !scanner[i].isWhitespace {
            name.append(scanner[i]); i += 1
        }
        var attrs: [String: String] = [:]
        var order: [String] = []
        while i < scanner.count {
            while i < scanner.count, scanner[i].isWhitespace { i += 1 }
            guard i < scanner.count else { break }
            var key = ""
            while i < scanner.count, !scanner[i].isWhitespace, scanner[i] != "=" {
                key.append(scanner[i]); i += 1
            }
            while i < scanner.count, scanner[i].isWhitespace { i += 1 }
            var value = ""
            if i < scanner.count, scanner[i] == "=" {
                i += 1
                while i < scanner.count, scanner[i].isWhitespace { i += 1 }
                if i < scanner.count, scanner[i] == "\"" || scanner[i] == "'" {
                    let quote = scanner[i]; i += 1
                    while i < scanner.count, scanner[i] != quote {
                        value.append(scanner[i]); i += 1
                    }
                    if i < scanner.count { i += 1 }
                } else {
                    while i < scanner.count, !scanner[i].isWhitespace {
                        value.append(scanner[i]); i += 1
                    }
                }
            }
            if !key.isEmpty {
                let normalized = key.lowercased()
                // 重复属性按 HTML 语义保留首次出现的位置与值。
                if attrs[normalized] == nil { order.append(normalized) }
                attrs[normalized] = HTMLDocument.decodeEntities(value)
            }
        }
        return (name.lowercased(), attrs, order, selfClosing)
    }

    static func decodeEntities(_ text: String) -> String {
        // 委托给统一的单遍解码器：旧实现逐个 key 循环替换，
        // `&amp;emsp;` 会在先替换 `&amp;` 后被第二轮错误展开成空格。
        HTMLEntity.decode(text)
    }

    // MARK: - 选择器

    /// 选择节点。返回结果集（可能为空）。
    func select(_ selector: String) -> [HTMLNode] {
        var current: [HTMLNode] = [root]
        // 阅读 3.0 的 @CSS: 前缀大小写不敏感。
        var normalized = selector
        while normalized.lowercased().hasPrefix("@css:") {
            normalized = String(normalized.dropFirst(5))
        }
        if XPathEngine.isXPath(normalized) {
            return XPathEngine.evaluate(normalized, in: root)
        }
        // Jsoup / CSS 的逗号选择器是并集（`A, B, C`），不是单个复合选择器。
        // 结果按文档顺序去重；同一元素被多个分支命中只保留一次。
        let groups = Self.splitTopLevel(normalized, separator: ",")
        if groups.count > 1 {
            let collected = groups.flatMap { group -> [HTMLNode] in
                let trimmed = group.trimmingCharacters(in: .whitespacesAndNewlines)
                return trimmed.isEmpty ? [] : select(trimmed)
            }
            return Self.uniqueInDocumentOrder(collected, root: root)
        }
        let steps = normalized.split(separator: "@", omittingEmptySubsequences: false).map(String.init)
        for rawStep in steps {
            let step = rawStep.trimmingCharacters(in: .whitespacesAndNewlines)
            if step.isEmpty { continue }
            if step.lowercased() == "children" {
                current = current.flatMap { $0.children.filter { !$0.isText } }
                continue
            }
            if let extractor = Self.extractor(for: step) {
                return extractor(current)
            }
            current = Self.descendantsMatching(step, in: current)
        }
        return current
    }

    /// 选择节点，支持 `A&&B` 这种多选择器合并（阅读 3.0 的目录规则常用）。
    /// `||` 是回退语义：前一个选择器没有结果时才尝试后一个。
    func selectMerged(_ selector: String) -> [HTMLNode] {
        let alternatives = Self.splitTopLevel(selector, separator: "||")
        if alternatives.count > 1 {
            for alternative in alternatives {
                let selected = selectMerged(alternative)
                if !selected.isEmpty { return selected }
            }
            return []
        }
        let intersections = Self.splitTopLevel(selector, separator: "&&")
        guard intersections.count > 1 else { return select(selector) }
        var merged: [HTMLNode] = []
        for part in intersections {
            let trimmed = part.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            merged.append(contentsOf: select(trimmed))
        }
        var seen = Set<ObjectIdentifier>()
        return merged.filter { seen.insert(ObjectIdentifier($0)).inserted }
    }

    /// 按顶层 `||` / `&&` 切分选择器，保留属性值和伪类括号内的内容。
    private static func splitTopLevel(_ selector: String,
                                      separator: String) -> [String] {
        let separatorChars = Array(separator)
        guard !separatorChars.isEmpty else { return [selector] }
        let chars = Array(selector)
        var parts: [String] = []
        var buffer = ""
        var depth = 0
        var quote: Character?
        var index = 0
        while index < chars.count {
            let ch = chars[index]
            if let activeQuote = quote {
                buffer.append(ch)
                if ch == activeQuote { quote = nil }
                index += 1
                continue
            }
            if ch == "'" || ch == "\"" {
                quote = ch
                buffer.append(ch)
                index += 1
                continue
            }
            if ch == "[" || ch == "(" {
                depth += 1
            } else if ch == "]" || ch == ")" {
                depth = max(0, depth - 1)
            }
            if depth == 0, index + separatorChars.count <= chars.count {
                var matched = true
                for offset in 0..<separatorChars.count
                where chars[index + offset] != separatorChars[offset] {
                    matched = false
                    break
                }
                if matched {
                    parts.append(buffer)
                    buffer = ""
                    index += separatorChars.count
                    continue
                }
            }
            buffer.append(ch)
            index += 1
        }
        parts.append(buffer)
        return parts
    }

    private static func uniqueInDocumentOrder(_ nodes: [HTMLNode],
                                              root: HTMLNode) -> [HTMLNode] {
        let wanted = Set(nodes.map(ObjectIdentifier.init))
        var seen = Set<ObjectIdentifier>()
        var output: [HTMLNode] = []
        for node in [root] + root.descendants() {
            let id = ObjectIdentifier(node)
            if wanted.contains(id), seen.insert(id).inserted {
                output.append(node)
            }
        }
        // 选择器链末端的合成文本节点不在 DOM 树里（例如 `a@href, img@src`），
        // 按原选择器命中顺序补回。
        for node in nodes {
            let id = ObjectIdentifier(node)
            if seen.insert(id).inserted { output.append(node) }
        }
        return output
    }

    /// - Parameter includeSelf: 逐项规则（目录项 / 列表项）求值时，首个步骤允许命中节点自身。
    ///   目录规则常见写法是 `chapterList: ".list li a"` 配 `chapterName: "a@text"`，
    ///   此时节点本身已经是 `<a>`，只在后代里找 `a` 会得到空串。
    static func descendantsMatching(_ step: String,
                                    in nodes: [HTMLNode],
                                    includeSelf: Bool = false) -> [HTMLNode] {
        var normalizedStep = step.trimmingCharacters(in: .whitespacesAndNewlines)
        while normalizedStep.lowercased().hasPrefix("@css:") {
            normalizedStep = String(normalizedStep.dropFirst(5))
        }
        if normalizedStep.lowercased().hasPrefix("css:") {
            normalizedStep = String(normalizedStep.dropFirst(4))
        }
        if normalizedStep.lowercased() == "children" {
            var seen = Set<ObjectIdentifier>()
            return nodes.flatMap { $0.children.filter { !$0.isText } }
                .filter { seen.insert(ObjectIdentifier($0)).inserted }
        }
        // `text.下一章`：按自身文本内容定位元素（阅读 3.0 的文本选择器）。
        // 规则文档写的是「文本内容的一部分」：真实页面常见 `查看更多章节>>`、
        // `作者：天蚕土豆`，精确相等会把整条规则判成未命中。
        if normalizedStep.hasPrefix("text.") {
            let target = String(normalizedStep.dropFirst(5))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !target.isEmpty else { return [] }
            var pool = nodes.flatMap { $0.descendants() }
            if includeSelf { pool = nodes + pool }
            return pool.filter { node in
                let own = node.ownTextForSelector
                return !own.isEmpty && own.localizedCaseInsensitiveContains(target)
            }
        }

        var selector = normalizedStep
        var selectedIndices: [Int]?
        var excludedIndices: [Int]?
        // `tag.tr!0` / `tag.dd!0:1:2:3`：阅读 3.0 用 `!n` 表示排除第 n 个，
        // 目录规则里常见「排除开头若干条非章节项」，必须支持多值，否则整条规则失配。
        if let bang = selector.lastIndex(of: "!"), bang > selector.startIndex {
            let suffix = String(selector[selector.index(after: bang)...])
            if let numbers = parseColonIndexList(suffix) {
                excludedIndices = numbers
                selector = String(selector[..<bang])
                if selector.hasSuffix(".") { selector.removeLast() }
            }
        }
        // 阅读 3.0 的方括号索引：`.row[-1]`、`a[0]`、`.book_other[1]`。
        // 只接受纯整数/冒号索引，属性选择器（`a[href^='/book_']`）保持原样。
        if selector.hasSuffix("]"), let open = selector.lastIndex(of: "["),
           open > selector.startIndex {
            let inner = String(selector[selector.index(after: open)..<selector.index(before: selector.endIndex)])
            if let numbers = parseColonIndexList(inner) {
                selectedIndices = numbers
                selector = String(selector[..<open])
            }
        }
        // 形如 tag.div.0 / span.3:2:0 / span.-1:-3 / .clearfix.1：
        // 末尾点后全部是整数（冒号分隔）时才视为索引，避免误伤 `.item.special`。
        if selectedIndices == nil,
           let dot = selector.range(of: ".", options: .backwards) {
            let suffix = String(selector[dot.upperBound...])
            if let numbers = parseColonIndexList(suffix) {
                selectedIndices = numbers
                selector = String(selector[..<dot.lowerBound])
            }
        }

        // 解析索引后的主体：Legado 的 class.x / id.x / tag.x / text.x 走旧语法，
        // 其余包含 CSS 组合器、属性、伪类或复合 class/id 的写法交给 CSS 引擎。
        let lower = selector.lowercased()
        let isLegacyPrefix = lower.hasPrefix("class.") || lower.hasPrefix("id.")
            || lower.hasPrefix("tag.") || lower.hasPrefix("text.")
        // HTML5 / Jsoup 会为 `<table><tr>...` 补出隐式 `<tbody>`。轻量解析器
        // 不展开这层节点，但 `table@tbody@tr!0` 这类规则依赖它；此处用 table
        // 作为隐式 tbody 的承载节点，让下一步继续在行上选择。
        if lower == "tbody" || lower == "tag.tbody" {
            var output: [HTMLNode] = []
            for node in nodes {
                let explicit = node.descendants().filter {
                    $0.tag.lowercased() == "tbody"
                }
                if !explicit.isEmpty {
                    output.append(contentsOf: explicit)
                } else if node.tag.lowercased() == "table" {
                    output.append(node)
                }
            }
            var seen = Set<ObjectIdentifier>()
            return output.filter { seen.insert(ObjectIdentifier($0)).inserted }
        }
        let looksLikeCSS = !isLegacyPrefix && (
            selector.hasPrefix(".") || selector.hasPrefix("#") || selector.contains(" ")
            || selector.contains("[") || selector.contains(":") || selector.contains("#")
            || selector.contains(">")
            || selector.contains("+") || selector.contains("~")
            || selector.split(separator: ".", omittingEmptySubsequences: false).count > 2
        )

        var matched: [HTMLNode] = []
        if looksLikeCSS {
            matched = CSSSelector.select(selector, in: nodes)
            if includeSelf {
                matched = nodes.filter { CSSSelector.matches($0, expression: selector) } + matched
            }
        } else {
            for node in nodes {
                let pool = node.descendants()
                matched.append(contentsOf: pool.filter { matches($0, step: selector) })
                if includeSelf, matches(node, step: selector) { matched.append(node) }
            }
        }
        // 保持文档顺序并去重
        var seen = Set<ObjectIdentifier>()
        var unique: [HTMLNode] = []
        for node in matched where !seen.contains(ObjectIdentifier(node)) {
            seen.insert(ObjectIdentifier(node)); unique.append(node)
        }
        if let excludedIndices {
            let resolved = Set(excludedIndices.compactMap { resolvedIndex($0, count: unique.count) })
            unique = unique.enumerated().compactMap { resolved.contains($0.offset) ? nil : $0.element }
        }
        if let selectedIndices {
            var output: [HTMLNode] = []
            var used = Set<Int>()
            for value in selectedIndices {
                guard let index = resolvedIndex(value, count: unique.count),
                      used.insert(index).inserted else { continue }
                output.append(unique[index])
            }
            return output
        }
        return unique
    }

    private static func parseColonIndexList(_ text: String) -> [Int]? {
        let parts = text.split(separator: ":", omittingEmptySubsequences: false)
        guard !parts.isEmpty else { return nil }
        var output: [Int] = []
        for part in parts {
            let value = part.trimmingCharacters(in: .whitespaces)
            guard let number = Int(value) else { return nil }
            output.append(number)
        }
        return output.isEmpty ? nil : output
    }

    private static func resolvedIndex(_ value: Int, count: Int) -> Int? {
        let index = value >= 0 ? value : count + value
        return index >= 0 && index < count ? index : nil
    }

    static func matches(_ node: HTMLNode, step: String) -> Bool {
        if step.isEmpty || step == "*" { return true }
        if step.hasPrefix(".") { return node.hasClass(String(step.dropFirst())) }
        if step.hasPrefix("#") { return node.attribute("id") == String(step.dropFirst()) }
        let parts = step.split(separator: ".", maxSplits: 1).map(String.init)
        if parts.count == 2 {
            switch parts[0] {
            case "class":
                let required = parts[1]
                    .split(whereSeparator: { $0.isWhitespace })
                    .map(String.init)
                return !required.isEmpty && required.allSatisfy { node.hasClass($0) }
            case "id": return node.attribute("id") == parts[1]
            case "tag": return node.tag == parts[1].lowercased()
            default: return node.tag == parts[0].lowercased() && node.hasClass(parts[1])
            }
        }
        return node.tag == step.lowercased()
    }

    /// 终止步骤：返回文本或属性。
    static func extractor(for step: String) -> (([HTMLNode]) -> [HTMLNode])? {
        switch step.lowercased() {
        case "text", "textnodes", "owntext", "all", "html", "outerhtml",
             "owetext", "href", "src", "value", "title", "alt":
            break
        default:
            return nil
        }
        return { nodes in
            // 文本类结果用一个合成 text 节点承载，避免调用方再区分类型。
            switch step.lowercased() {
            case "href":
                return nodes.compactMap { node in
                    guard let value = node.attribute("href") else { return nil }
                    return HTMLNode.textNode(HTMLDocument.resolveURL(value, base: node))
                }
            case "src":
                return nodes.compactMap { node in
                    // 懒加载：`src` 是占位图时回退到 data-* 属性，这在书源站点里非常常见。
                    let candidates = ["src", "data-src", "data-original", "data-lazy-src", "data-echo"]
                    var value = ""
                    for key in candidates {
                        guard let raw = node.attribute(key), !raw.isEmpty else { continue }
                        if key == "src", raw.contains("blank") || raw.hasPrefix("data:image") { continue }
                        value = raw
                        break
                    }
                    guard !value.isEmpty else { return nil }
                    return HTMLNode.textNode(HTMLDocument.resolveURL(value, base: node))
                }
            case "html":
                // `<img>` 等空元素没有 innerHTML；书源写 `img@html` 是为了保留
                // 完整标签及 src / data-* 属性，不能因为内部为空就返回空结果。
                let html = nodes.map { node -> String in
                    let inner = node.innerHTML
                    if inner.isEmpty, !node.isText,
                       HTMLDocument.voidTags.contains(node.tag.lowercased()) {
                        return node.outerHTML
                    }
                    return inner
                }.joined()
                return html.isEmpty ? [] : [HTMLNode.textNode(html)]
            case "outerhtml":
                return nodes.map { HTMLNode.textNode($0.outerHTML) }
            case "owntext", "owetext":
                return nodes.map { HTMLNode.textNode($0.ownText) }
            case "all":
                let html = nodes.map(\.outerHTML).joined()
                return html.isEmpty ? [] : [HTMLNode.textNode(html)]
            case "textnodes":
                return nodes.compactMap { node in
                    let value = node.textNodesValue
                    return value.isEmpty ? nil : HTMLNode.textNode(value)
                }
            case "text":
                return nodes.compactMap { node in
                    let value = node.jsoupText
                    return value.isEmpty ? nil : HTMLNode.textNode(value)
                }
            default:
                return nodes.compactMap { node in
                    guard let value = node.attribute(step) else { return nil }
                    return HTMLNode.textNode(value)
                }
            }
        }
    }

    /// 相对地址补全（书源里大量使用相对路径）。
    static func resolveURL(_ value: String, base: HTMLNode) -> String {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return trimmed }
        if trimmed.hasPrefix("http://") || trimmed.hasPrefix("https://") { return trimmed }
        if trimmed.hasPrefix("//") { return "https:" + trimmed }
        // 从节点向上找 <base> 或使用页面地址（由调用方后处理）。
        return trimmed
    }
}

extension HTMLNode {
    /// `text.下一章` 这类文本选择器比较用：实体解码后的自身文本。
    var ownTextForSelector: String {
        HTMLDocument.decodeEntities(ownText).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func textNode(_ text: String) -> HTMLNode {
        let node = HTMLNode(tag: "#text")
        node.text = text
        return node
    }
}

/// CSS 选择器：组合器感知的解析器。
///
/// 支持后代组合（空格）、`>`、`+`、`~` 四种组合器，以及 tag / `.class` / `#id`、
/// 属性选择器、`:eq(n)`、`:contains(text)`、`:not(...)`。
///
/// 阅读 3.0 书源里 `@css:.itemtxt h3 a`、`.list > .item ~ .item`、
/// `.uk-alert-warning:not(div)` 这类写法都很常见；早期实现只做「逐级过滤后代」，
/// `>` `+` `~` 会被当成标签名，`:not(...)` 会被当成类名，整条规则直接失配。
enum CSSSelector {

    /// 复合选择器（不含组合器）：`div.a#b[attr=v]:not(.c)`。
    struct Compound {
        var tag: String = ""
        var ids: [String] = []
        var classes: [String] = []
        var attributes: [(name: String, op: String, value: String)] = []
        /// `:not(...)` 内部也是复合选择器：`:not(.hidden)`、`:not([disabled])`、`:not(div.a)`。
        var negatives: [Compound] = []
        var pseudos: [StructuralPseudo] = []
        var eq: Int?
        var contains: String?
        /// 遇到当前引擎不支持的伪类时不能静默当成「匹配所有」。
        var invalid = false
    }

    enum StructuralPseudo {
        case firstChild
        case lastChild
        case onlyChild
        case firstOfType
        case lastOfType
        case onlyOfType
        case nthChild(Int, Int)
        case nthLastChild(Int, Int)
        case nthOfType(Int, Int)
        case nthLastOfType(Int, Int)
        case empty
        case root
    }

    /// 组合器语义（`~` 是「后续所有兄弟」而不是「紧邻下一个」）。
    enum Combinator {
        case descendant
        case child
        case adjacent
        case sibling
    }

    struct Step {
        var combinator: Combinator
        var compound: Compound
    }

    static func select(_ expression: String, in nodes: [HTMLNode]) -> [HTMLNode] {
        let steps = parseSteps(expression)
        guard !steps.isEmpty else { return [] }
        var current: [HTMLNode] = []
        for (index, step) in steps.enumerated() {
            // 首个步骤沿用「在传入节点的后代里找」的语义（与旧实现一致）。
            let candidates = index == 0
                ? nodes.flatMap { $0.descendants() }
                : expand(current, by: step.combinator)
            var matched = candidates.filter { matches($0, compound: step.compound) }
            if let eq = step.compound.eq {
                if eq >= 0, eq < matched.count {
                    matched = [matched[eq]]
                } else if eq < 0, matched.count + eq >= 0 {
                    matched = [matched[matched.count + eq]]
                } else {
                    matched = []
                }
            }
            current = dedupe(matched)
        }
        return current
    }

    /// 按组合器把当前节点集合扩展成候选节点。
    private static func expand(_ nodes: [HTMLNode], by combinator: Combinator) -> [HTMLNode] {
        switch combinator {
        case .descendant:
            return nodes.flatMap { $0.descendants() }
        case .child:
            return nodes.flatMap { $0.children.filter { !$0.isText } }
        case .adjacent:
            return nodes.compactMap { nextElementSibling(of: $0) }
        case .sibling:
            return nodes.flatMap { followingSiblings(of: $0) }
        }
    }

    private static func elementSiblings(of node: HTMLNode) -> ([HTMLNode], Int)? {
        guard let parent = node.parent else { return nil }
        let elements = parent.children.filter { !$0.isText }
        guard let index = elements.firstIndex(where: { $0 === node }) else { return nil }
        return (elements, index)
    }

    private static func nextElementSibling(of node: HTMLNode) -> HTMLNode? {
        guard let (elements, index) = elementSiblings(of: node), index + 1 < elements.count else { return nil }
        return elements[index + 1]
    }

    private static func followingSiblings(of node: HTMLNode) -> [HTMLNode] {
        guard let (elements, index) = elementSiblings(of: node), index + 1 < elements.count else { return [] }
        return Array(elements[(index + 1)...])
    }

    private static func dedupe(_ nodes: [HTMLNode]) -> [HTMLNode] {
        var seen = Set<ObjectIdentifier>()
        var output: [HTMLNode] = []
        for node in nodes where seen.insert(ObjectIdentifier(node)).inserted { output.append(node) }
        return output
    }

    // MARK: - 解析

    /// 把表达式切成「组合器 + 复合选择器」序列。
    ///
    /// 括号 / 方括号 / 引号内的空格与 `>` `+` `~` 必须原样保留：
    /// `[title="a > b"]`、`:not([href*="~"])` 都是合法写法。
    static func parseSteps(_ expression: String) -> [Step] {
        var steps: [Step] = []
        var buffer = ""
        var pending: Combinator?
        var depth = 0
        var quote: Character?

        func flush() {
            let text = buffer.trimmingCharacters(in: .whitespacesAndNewlines)
            buffer = ""
            guard !text.isEmpty else { return }
            steps.append(Step(combinator: steps.isEmpty ? .descendant : (pending ?? .descendant),
                              compound: parseCompound(text)))
            pending = nil
        }

        for ch in expression {
            if let activeQuote = quote {
                buffer.append(ch)
                if ch == activeQuote { quote = nil }
                continue
            }
            switch ch {
            case "\"", "'":
                quote = ch
                buffer.append(ch)
            case "(", "[":
                depth += 1
                buffer.append(ch)
            case ")", "]":
                depth -= 1
                buffer.append(ch)
            case " ", "\t", "\n", "\r":
                if depth == 0 { flush() } else { buffer.append(ch) }
            case ">", "+", "~":
                if depth == 0 {
                    flush()
                    pending = ch == ">" ? .child : (ch == "+" ? .adjacent : .sibling)
                } else {
                    buffer.append(ch)
                }
            default:
                buffer.append(ch)
            }
        }
        flush()
        return steps
    }

    /// 解析单个复合选择器：剥离 `:not(...)` / `:eq(n)` / `:contains(...)` / 属性选择器，
    /// 以及标准结构伪类；剩下 tag、`.class`、`#id`。
    static func parseCompound(_ token: String) -> Compound {
        var compound = Compound()
        var body = token

        while let range = body.range(of: ":not(", options: .caseInsensitive) {
            guard let close = matchingCloseParen(in: body, after: range.upperBound) else { break }
            let inner = String(body[range.upperBound..<close])
            compound.negatives.append(parseCompound(inner))
            body.removeSubrange(range.lowerBound..<body.index(after: close))
        }

        if let eqRange = body.range(of: ":eq(", options: .caseInsensitive),
           let close = matchingCloseParen(in: body, after: eqRange.upperBound) {
            compound.eq = Int(body[eqRange.upperBound..<close])
            body.removeSubrange(eqRange.lowerBound..<body.index(after: close))
        }
        if let containRange = body.range(of: ":contains(", options: .caseInsensitive),
           let close = matchingCloseParen(in: body, after: containRange.upperBound) {
            compound.contains = String(body[containRange.upperBound..<close])
                .trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
            body.removeSubrange(containRange.lowerBound..<body.index(after: close))
        }

        // 结构伪类：tr:not(:first-child)、p:nth-of-type(1) 等。
        let pseudoPattern = #":(nth-child|nth-last-child|nth-of-type|nth-last-of-type|first-child|last-child|only-child|first-of-type|last-of-type|only-of-type|empty|root)(?:\(([^)]*)\))?"#
        if let regex = try? NSRegularExpression(pattern: pseudoPattern, options: [.caseInsensitive]) {
            let matches = regex.matches(in: body,
                                        range: NSRange(location: 0, length: (body as NSString).length))
            for match in matches.reversed() {
                guard let fullRange = Range(match.range(at: 0), in: body) else { continue }
                let nameRange = Range(match.range(at: 1), in: body)
                let name = nameRange.map { String(body[$0]).lowercased() } ?? ""
                let argument: String? = match.range(at: 2).location == NSNotFound
                    ? nil
                    : Range(match.range(at: 2), in: body).map { String(body[$0]) }
                if let pseudo = parseStructuralPseudo(name: name, argument: argument) {
                    compound.pseudos.append(pseudo)
                } else {
                    compound.invalid = true
                }
                body.removeSubrange(fullRange)
            }
        }

        // 属性选择器：`ul[class="novel_list"]`、`a[href*=book]`、`li[class~=chapter]`
        while let open = body.firstIndex(of: "["),
              let close = matchingCloseBracket(in: body, after: body.index(after: open)) {
            let inner = String(body[body.index(after: open)..<close])
            if let equals = inner.firstIndex(of: "=") {
                var name = String(inner[..<equals]).trimmingCharacters(in: .whitespaces)
                var op = "="
                // `[class~=chapter_list]` 按空格分词匹配，目录规则里非常常见。
                if let last = name.last, "*^$~".contains(last) {
                    op = String(last) + "="
                    name.removeLast()
                }
                var value = String(inner[inner.index(after: equals)...])
                    .trimmingCharacters(in: .whitespaces)
                value = value.trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
                compound.attributes.append((name, op, value))
            } else if !inner.trimmingCharacters(in: .whitespaces).isEmpty {
                compound.attributes.append((inner.trimmingCharacters(in: .whitespaces), "exists", ""))
            }
            body.removeSubrange(open...close)
        }

        // 剩余部分：`div.a#b` → tag + classes + ids。
        var tag = ""
        var cursor = body.startIndex
        while cursor < body.endIndex {
            let ch = body[cursor]
            if ch == "." || ch == "#" {
                var next = body.index(after: cursor)
                var name = ""
                while next < body.endIndex, body[next] != ".", body[next] != "#" {
                    name.append(body[next])
                    next = body.index(after: next)
                }
                if ch == "." { compound.classes.append(name) } else { compound.ids.append(name) }
                cursor = next
            } else {
                tag.append(ch)
                cursor = body.index(after: cursor)
            }
        }
        compound.tag = tag.trimmingCharacters(in: .whitespaces)
        // 还有未识别的 `:pseudo` 时明确判为不匹配，避免把不支持的语法当成普通标签名。
        if compound.tag.contains(":") {
            compound.invalid = true
            compound.tag = compound.tag.components(separatedBy: ":").first ?? ""
        }

        // 阅读 3.0 的 `class.x` / `id.x` / `tag.div` 写法：首个点号前是类别名而不是标签名。
        if compound.tag == "class", !compound.classes.isEmpty {
            compound.tag = ""
        } else if compound.tag == "id", let first = compound.classes.first {
            compound.ids.append(first)
            compound.classes.removeFirst()
            compound.tag = ""
        } else if compound.tag == "tag", let first = compound.classes.first {
            compound.tag = first
            compound.classes.removeFirst()
        }
        return compound
    }

    private static func parseStructuralPseudo(name: String, argument: String?) -> StructuralPseudo? {
        switch name {
        case "first-child": return .firstChild
        case "last-child": return .lastChild
        case "only-child": return .onlyChild
        case "first-of-type": return .firstOfType
        case "last-of-type": return .lastOfType
        case "only-of-type": return .onlyOfType
        case "empty": return .empty
        case "root": return .root
        case "nth-child":
            return parseAnPlusB(argument).map { .nthChild($0.0, $0.1) }
        case "nth-last-child":
            return parseAnPlusB(argument).map { .nthLastChild($0.0, $0.1) }
        case "nth-of-type":
            return parseAnPlusB(argument).map { .nthOfType($0.0, $0.1) }
        case "nth-last-of-type":
            return parseAnPlusB(argument).map { .nthLastOfType($0.0, $0.1) }
        default:
            return nil
        }
    }

    /// 解析 `An+B`（含 odd / even），返回 (a, b)。
    private static func parseAnPlusB(_ raw: String?) -> (Int, Int)? {
        guard let raw else { return nil }
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !text.isEmpty else { return nil }
        if text == "odd" { return (2, 1) }
        if text == "even" { return (2, 0) }
        if let number = Int(text) { return (0, number) }
        let compact = text.replacingOccurrences(of: " ", with: "")
        if compact == "n" { return (1, 0) }
        if compact == "-n" { return (-1, 0) }
        if compact == "n+" || compact == "n-" { return nil }
        if let nRange = compact.range(of: "n") {
            let aText = String(compact[..<nRange.lowerBound])
            let bText = String(compact[nRange.upperBound...])
            let a: Int
            if aText.isEmpty || aText == "+" {
                a = 1
            } else if aText == "-" {
                a = -1
            } else if let value = Int(aText) {
                a = value
            } else {
                return nil
            }
            if bText.isEmpty { return (a, 0) }
            guard let b = Int(bText) else { return nil }
            return (a, b)
        }
        return nil
    }

    /// 从 `(` 之后开始，找与之配对的 `)`（跳过引号内的括号）。
    private static func matchingCloseParen(in text: String, after start: String.Index) -> String.Index? {
        var depth = 1
        var quote: Character?
        var cursor = start
        while cursor < text.endIndex {
            let ch = text[cursor]
            if let activeQuote = quote {
                if ch == activeQuote { quote = nil }
            } else if ch == "\"" || ch == "'" {
                quote = ch
            } else if ch == "(" {
                depth += 1
            } else if ch == ")" {
                depth -= 1
                if depth == 0 { return cursor }
            }
            cursor = text.index(after: cursor)
        }
        return nil
    }

    private static func matchingCloseBracket(in text: String, after start: String.Index) -> String.Index? {
        var quote: Character?
        var cursor = start
        while cursor < text.endIndex {
            let ch = text[cursor]
            if let activeQuote = quote {
                if ch == activeQuote { quote = nil }
            } else if ch == "\"" || ch == "'" {
                quote = ch
            } else if ch == "]" {
                return cursor
            }
            cursor = text.index(after: cursor)
        }
        return nil
    }

    // MARK: - 匹配

    /// 判断单个节点是否满足一条选择器表达式（逐项规则需要包含节点自身时使用）。
    static func matches(_ node: HTMLNode, expression: String) -> Bool {
        let steps = parseSteps(expression)
        guard !steps.isEmpty else { return false }
        return matchesChain(node, steps: steps, index: steps.count - 1)
    }

    private static func matchesChain(_ node: HTMLNode,
                                     steps: [Step],
                                     index: Int) -> Bool {
        guard index >= 0, index < steps.count,
              matches(node, compound: steps[index].compound) else {
            return false
        }
        guard index > 0 else { return true }
        switch steps[index].combinator {
        case .descendant:
            var ancestor = node.parent
            while let current = ancestor {
                if matchesChain(current, steps: steps, index: index - 1) { return true }
                ancestor = current.parent
            }
            return false
        case .child:
            guard let parent = node.parent else { return false }
            return matchesChain(parent, steps: steps, index: index - 1)
        case .adjacent:
            guard let sibling = previousElementSibling(of: node) else { return false }
            return matchesChain(sibling, steps: steps, index: index - 1)
        case .sibling:
            var sibling = previousElementSibling(of: node)
            while let current = sibling {
                if matchesChain(current, steps: steps, index: index - 1) { return true }
                sibling = previousElementSibling(of: current)
            }
            return false
        }
    }

    private static func previousElementSibling(of node: HTMLNode) -> HTMLNode? {
        guard let (elements, index) = elementSiblings(of: node), index > 0 else { return nil }
        return elements[index - 1]
    }

    static func matches(_ node: HTMLNode, compound: Compound) -> Bool {
        if compound.invalid { return false }
        if let contains = compound.contains, !node.textContent.contains(contains) { return false }
        // `:not(...)`：命中内部选择器的元素直接排除。
        for negative in compound.negatives where matches(node, compound: negative) { return false }
        for pseudo in compound.pseudos where !matches(node, pseudo: pseudo) { return false }
        for (name, op, value) in compound.attributes {
            let actual = node.attribute(name) ?? ""
            switch op {
            // 布尔属性（`disabled`、`hidden`）的值是空串，存在性必须看属性本身，
            // 否则 `:not([disabled])` 会把真正的 disabled 元素当成「没有该属性」。
            case "exists": if node.attribute(name) == nil { return false }
            case "*=": if !actual.contains(value) { return false }
            case "~=": if !matchesTildeAttribute(actual, pattern: value) { return false }
            case "^=": if !actual.hasPrefix(value) { return false }
            case "$=": if !actual.hasSuffix(value) { return false }
            default: if actual.caseInsensitiveCompare(value) != .orderedSame { return false }
            }
        }
        for id in compound.ids where node.attribute("id") != id { return false }
        for cls in compound.classes where !node.hasClass(cls) { return false }
        let tag = compound.tag
        if tag.isEmpty || tag == "*" { return true }
        return node.tag == tag.lowercased()
    }

    /// Legado 使用 Jsoup，`[attr~=regex]` 的 `~=` 是正则匹配（不是 CSS 分词）。
    /// 为兼容既有的简单标识符用法，没有正则元字符时仍按空白分词匹配。
    private static func matchesTildeAttribute(_ actual: String, pattern: String) -> Bool {
        let metacharacters = CharacterSet(charactersIn: "|.*+?^$()[]{}\\")
        if pattern.rangeOfCharacter(from: metacharacters) != nil {
            if let regex = try? NSRegularExpression(pattern: pattern),
               regex.firstMatch(in: actual,
                                range: NSRange(location: 0, length: (actual as NSString).length)) != nil {
                return true
            }
        }
        return actual.split(whereSeparator: { $0.isWhitespace }).contains(Substring(pattern))
    }

    private static func matches(_ node: HTMLNode, pseudo: StructuralPseudo) -> Bool {
        switch pseudo {
        case .firstChild:
            guard let (_, index) = elementSiblings(of: node) else { return false }
            return index == 0
        case .lastChild:
            guard let (elements, index) = elementSiblings(of: node) else { return false }
            return index == elements.count - 1
        case .onlyChild:
            guard let (elements, index) = elementSiblings(of: node) else { return false }
            return elements.count == 1 && index == 0
        case .firstOfType:
            guard let (elements, index) = elementSiblings(of: node) else { return false }
            return elements.firstIndex(where: { $0.tag == node.tag }) == index
        case .lastOfType:
            guard let (elements, index) = elementSiblings(of: node) else { return false }
            return elements.lastIndex(where: { $0.tag == node.tag }) == index
        case .onlyOfType:
            guard let (elements, index) = elementSiblings(of: node) else { return false }
            return elements.filter { $0.tag == node.tag }.count == 1 && index >= 0
        case .nthChild(let a, let b):
            guard let (_, index) = elementSiblings(of: node) else { return false }
            return matchesAnPlusB(position: index + 1, a: a, b: b)
        case .nthLastChild(let a, let b):
            guard let (elements, index) = elementSiblings(of: node) else { return false }
            return matchesAnPlusB(position: elements.count - index, a: a, b: b)
        case .nthOfType(let a, let b):
            guard let position = ofTypePosition(node, fromEnd: false) else { return false }
            return matchesAnPlusB(position: position, a: a, b: b)
        case .nthLastOfType(let a, let b):
            guard let position = ofTypePosition(node, fromEnd: true) else { return false }
            return matchesAnPlusB(position: position, a: a, b: b)
        case .empty:
            return !node.children.contains { child in
                child.isText ? !child.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty : true
            }
        case .root:
            return node.parent?.tag == "#document"
        }
    }

    private static func ofTypePosition(_ node: HTMLNode, fromEnd: Bool) -> Int? {
        guard let (elements, index) = elementSiblings(of: node) else { return nil }
        let sameType = elements.enumerated().filter { $0.element.tag == node.tag }
        guard let position = sameType.firstIndex(where: { $0.offset == index }) else { return nil }
        return fromEnd ? sameType.count - position : position + 1
    }

    private static func matchesAnPlusB(position: Int, a: Int, b: Int) -> Bool {
        if a == 0 { return position == b }
        let difference = position - b
        guard difference % a == 0 else { return false }
        let n = difference / a
        return n >= 0
    }
}
