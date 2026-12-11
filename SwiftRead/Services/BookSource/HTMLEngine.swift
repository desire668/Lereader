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
        // 阅读 3.0 的 @css: 前缀表示「按 CSS 选择器解析」，去掉 @ 后按普通步骤处理。
        var normalized = selector
        while normalized.hasPrefix("@css:") {
            normalized = "css:" + normalized.dropFirst(5)
        }
        let steps = normalized.split(separator: "@", omittingEmptySubsequences: false).map(String.init)
        for (index, rawStep) in steps.enumerated() {
            let step = rawStep.trimmingCharacters(in: .whitespacesAndNewlines)
            if step.isEmpty { continue }
            if index == 0 {
                current = Self.descendantsMatching(step, in: current)
            } else if let extractor = Self.extractor(for: step) {
                return extractor(current)
            } else {
                current = Self.descendantsMatching(step, in: current)
            }
        }
        return current
    }

    /// 选择节点，支持 `A&&B` 这种多选择器合并（阅读 3.0 的目录规则常用）。
    func selectMerged(_ selector: String) -> [HTMLNode] {
        guard selector.contains("&&") else { return select(selector) }
        var merged: [HTMLNode] = []
        for part in selector.components(separatedBy: "&&") {
            let trimmed = part.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            merged.append(contentsOf: select(trimmed))
        }
        var seen = Set<ObjectIdentifier>()
        return merged.filter { seen.insert(ObjectIdentifier($0)).inserted }
    }

    /// - Parameter includeSelf: 逐项规则（目录项 / 列表项）求值时，首个步骤允许命中节点自身。
    ///   目录规则常见写法是 `chapterList: ".list li a"` 配 `chapterName: "a@text"`，
    ///   此时节点本身已经是 `<a>`，只在后代里找 `a` 会得到空串。
    static func descendantsMatching(_ step: String,
                                    in nodes: [HTMLNode],
                                    includeSelf: Bool = false) -> [HTMLNode] {
        if step.hasPrefix("css:") {
            var matched = CSSSelector.select(String(step.dropFirst(4)), in: nodes)
            if includeSelf {
                let leading = nodes.filter { CSSSelector.matches($0, expression: String(step.dropFirst(4))) }
                matched = leading + matched
            }
            return matched
        }
        // 默认规则同样允许 CSS 后代选择器（`.bookname a`、`.u-list li`）、
        // 属性选择器（`li[class~=volume_chapter]`）、伪类与组合器，这类写法在阅读 3.0 书源里非常普遍。
        // `:not(...)` / `>` / `+` / `~` 必须交给 CSS 引擎：按标签名匹配会整条失配。
        if step.contains(" ") || step.contains("[") || step.contains(":eq(") || step.contains(":contains(")
            || step.contains(":not(") || step.contains(">") || step.contains("+") || step.contains("~") {
            return CSSSelector.select(step, in: nodes)
        }
        // `text.下一章`：按文本内容定位元素（阅读 3.0 的文本选择器）
        if step.hasPrefix("text.") {
            let target = String(step.dropFirst(5))
            let pool = nodes.flatMap { $0.descendants() }
            return pool.filter { $0.ownTextForSelector == target }
        }
        var selector = step
        var index: Int?
        var excluded: [Int] = []
        // `tag.tr!0` / `tag.dd!0:1:2:3`：阅读 3.0 用 `!n` 表示排除第 n 个，
        // 目录规则里常见「排除开头若干条非章节项」，必须支持多值，否则整条规则失配。
        if let bang = selector.lastIndex(of: "!"), bang > selector.startIndex {
            let suffix = String(selector[selector.index(after: bang)...])
            let parts = suffix.components(separatedBy: ":").map { $0.trimmingCharacters(in: .whitespaces) }
            let numbers = parts.compactMap { Int($0) }
            if !numbers.isEmpty, numbers.count == parts.count {
                excluded = numbers
                selector = String(selector[..<bang])
            }
        }
        // 形如 tag.div.0 / div.1 / .clearfix.1：末尾数字是序号。
        // 这里必须按最后一个点截断，不能 split 后重组，否则 `.clearfix.1` 会丢掉前缀的点。
        if let dot = selector.range(of: ".", options: .backwards),
           let number = Int(String(selector[dot.upperBound...])) {
            index = number
            selector = String(selector[..<dot.lowerBound])
        }
        var matched: [HTMLNode] = []
        for node in nodes {
            let pool = node === nodes.first && node.tag == "#document" ? node.descendants() : node.descendants()
            matched.append(contentsOf: pool.filter { matches($0, step: selector) })
            if includeSelf, matches(node, step: selector) { matched.append(node) }
        }
        // 保持文档顺序并去重
        var seen = Set<ObjectIdentifier>()
        var unique: [HTMLNode] = []
        for node in matched where !seen.contains(ObjectIdentifier(node)) {
            seen.insert(ObjectIdentifier(node)); unique.append(node)
        }
        if !excluded.isEmpty {
            // 多个排除项按序号从大到小删除，避免前面的删除让后面的序号错位。
            for value in excluded.sorted(by: >) {
                let offset = value >= 0 ? value : unique.count + value
                if offset >= 0 && offset < unique.count { unique.remove(at: offset) }
            }
        }
        if let index {
            if index >= 0 {
                return index < unique.count ? [unique[index]] : []
            }
            let offset = unique.count + index
            return offset >= 0 && offset < unique.count ? [unique[offset]] : []
        }
        return unique
    }

    static func matches(_ node: HTMLNode, step: String) -> Bool {
        if step.isEmpty || step == "*" { return true }
        if step.hasPrefix(".") { return node.hasClass(String(step.dropFirst())) }
        if step.hasPrefix("#") { return node.attribute("id") == String(step.dropFirst()) }
        let parts = step.split(separator: ".", maxSplits: 1).map(String.init)
        if parts.count == 2 {
            switch parts[0] {
            case "class": return node.hasClass(parts[1])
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
        case "text", "textnodes", "owntext", "all", "html", "outerhtml", "content",
             "href", "src", "value", "title", "alt":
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
                return nodes.map { HTMLNode.textNode($0.innerHTML) }
            case "outerhtml":
                return nodes.map { HTMLNode.textNode($0.outerHTML) }
            case "owntext":
                return nodes.map { HTMLNode.textNode($0.ownText) }
            case "all", "text", "textnodes", "content":
                return nodes.map { HTMLNode.textNode($0.textContent) }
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
        var eq: Int?
        var contains: String?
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
    /// 剩下 tag、`.class`、`#id`。
    static func parseCompound(_ token: String) -> Compound {
        var compound = Compound()
        var body = token

        while let range = body.range(of: ":not(") {
            guard let close = matchingCloseParen(in: body, after: range.upperBound) else { break }
            let inner = String(body[range.upperBound..<close])
            compound.negatives.append(parseCompound(inner))
            body.removeSubrange(range.lowerBound..<body.index(after: close))
        }

        if let eqRange = body.range(of: ":eq("),
           let close = matchingCloseParen(in: body, after: eqRange.upperBound) {
            compound.eq = Int(body[eqRange.upperBound..<close])
            body.removeSubrange(eqRange.lowerBound..<body.index(after: close))
        }
        if let containRange = body.range(of: ":contains("),
           let close = matchingCloseParen(in: body, after: containRange.upperBound) {
            compound.contains = String(body[containRange.upperBound..<close])
                .trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
            body.removeSubrange(containRange.lowerBound..<body.index(after: close))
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
        guard let last = parseSteps(expression).last else { return false }
        return matches(node, compound: last.compound)
    }

    static func matches(_ node: HTMLNode, compound: Compound) -> Bool {
        if let contains = compound.contains, !node.textContent.contains(contains) { return false }
        // `:not(...)`：命中内部选择器的元素直接排除。
        for negative in compound.negatives where matches(node, compound: negative) { return false }
        for (name, op, value) in compound.attributes {
            let actual = node.attribute(name) ?? ""
            switch op {
            // 布尔属性（`disabled`、`hidden`）的值是空串，存在性必须看属性本身，
            // 否则 `:not([disabled])` 会把真正的 disabled 元素当成「没有该属性」。
            case "exists": if node.attribute(name) == nil { return false }
            case "*=": if !actual.contains(value) { return false }
            case "~=": if !actual.split(whereSeparator: { $0 == " " }).contains(Substring(value)) { return false }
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
}
