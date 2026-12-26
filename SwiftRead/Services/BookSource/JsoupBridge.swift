import Foundation
import JavaScriptCore

/// JS 与 HTML DOM 之间的句柄表。
///
/// JavaScriptCore 里直接暴露 Swift 对象容易踩内存与生命周期问题，这里用「整数句柄 + 原生函数」
/// 的方式：每个 JSContext 自带一张表，句柄只在本 context 内有效，context 释放后表随之释放。
final class DOMRegistry {
    private var nodes: [HTMLNode] = []
    private var handles: [ObjectIdentifier: Int] = [:]

    func handle(for node: HTMLNode) -> Int {
        let key = ObjectIdentifier(node)
        if let existing = handles[key] { return existing }
        nodes.append(node)
        let index = nodes.count - 1
        handles[key] = index
        return index
    }

    func node(_ handle: Int) -> HTMLNode? {
        guard handle >= 0, handle < nodes.count else { return nil }
        return nodes[handle]
    }
}

/// `org.jsoup.*` 兼容层。
///
/// 书源里的用法基本是 `org.jsoup.Jsoup.parse(html).select("...")`，
/// 所以这里提供 `Jsoup.parse` 与 `Element/Elements` 常用方法的 JS 外壳，
/// 底层复用项目已有的 HTMLEngine，不引入第二套 HTML 解析器。
enum JsoupBridge {

    @discardableResult
    static func install(in js: JSContext) -> DOMRegistry {
        let registry = DOMRegistry()

        let parse: @convention(block) (String) -> Int = { html in
            registry.handle(for: HTMLDocument.parse(html).root)
        }
        let select: @convention(block) (Int, String) -> String = { handle, selector in
            guard let node = registry.node(handle) else { return "" }
            // 保留 `>` / `+` / `~` 组合器，交给组合器感知的 CSS 引擎。
            let result = CSSSelector.select(selector, in: [node])
            return result.map { String(registry.handle(for: $0)) }.joined(separator: ",")
        }
        // java.getElements 使用 Legado 规则链（class.x@tag.a@href / @CSS: / children），
        // 不能和 jsoup 的纯 CSS select 混用。
        let legadoSelect: @convention(block) (String, String) -> [String] = { html, selector in
            let document = HTMLDocument.parse(html)
            return document.select(selector).map(\.outerHTML)
        }
        let text: @convention(block) (Int) -> String = { handle in
            registry.node(handle)?.jsoupText ?? ""
        }
        let ownText: @convention(block) (Int) -> String = { handle in
            registry.node(handle)?.ownText ?? ""
        }
        let innerHTML: @convention(block) (Int) -> String = { handle in
            registry.node(handle)?.innerHTML ?? ""
        }
        let outerHTML: @convention(block) (Int) -> String = { handle in
            registry.node(handle)?.outerHTML ?? ""
        }
        let attribute: @convention(block) (Int, String) -> String = { handle, name in
            registry.node(handle)?.attribute(name) ?? ""
        }
        let hasAttribute: @convention(block) (Int, String) -> Bool = { handle, name in
            registry.node(handle)?.attribute(name) != nil
        }
        let hasClass: @convention(block) (Int, String) -> Bool = { handle, name in
            registry.node(handle)?.hasClass(name) ?? false
        }
        let tagName: @convention(block) (Int) -> String = { handle in
            registry.node(handle)?.tag ?? ""
        }
        let children: @convention(block) (Int) -> String = { handle in
            guard let node = registry.node(handle) else { return "" }
            return node.children.filter { !$0.isText }
                .map { String(registry.handle(for: $0)) }
                .joined(separator: ",")
        }
        let parent: @convention(block) (Int) -> Int = { handle in
            guard let node = registry.node(handle), let p = node.parent else { return -1 }
            return registry.handle(for: p)
        }
        let nextElement: @convention(block) (Int) -> Int = { handle in
            guard let node = registry.node(handle),
                  let parent = node.parent,
                  let index = parent.children.firstIndex(where: { $0 === node }) else { return -1 }
            for next in parent.children[(index + 1)...] where !next.isText {
                return registry.handle(for: next)
            }
            return -1
        }

        if let dom = JSValue(newObjectIn: js) {
            dom.setObject(parse, forKeyedSubscript: "__parse" as NSString)
            dom.setObject(select, forKeyedSubscript: "__select" as NSString)
            dom.setObject(legadoSelect, forKeyedSubscript: "__legadoSelect" as NSString)
            dom.setObject(text, forKeyedSubscript: "__text" as NSString)
            dom.setObject(ownText, forKeyedSubscript: "__ownText" as NSString)
            dom.setObject(innerHTML, forKeyedSubscript: "__html" as NSString)
            dom.setObject(outerHTML, forKeyedSubscript: "__outerHtml" as NSString)
            dom.setObject(attribute, forKeyedSubscript: "__attr" as NSString)
            dom.setObject(hasAttribute, forKeyedSubscript: "__hasAttr" as NSString)
            dom.setObject(hasClass, forKeyedSubscript: "__hasClass" as NSString)
            dom.setObject(tagName, forKeyedSubscript: "__tag" as NSString)
            dom.setObject(children, forKeyedSubscript: "__children" as NSString)
            dom.setObject(parent, forKeyedSubscript: "__parent" as NSString)
            dom.setObject(nextElement, forKeyedSubscript: "__next" as NSString)
            js.setObject(dom, forKeyedSubscript: "__dom" as NSString)
        }

        js.evaluateScript(facade)
        return registry
    }

    /// 纯 JS 外壳：把原生句柄包装成 jsoup 风格的链式 API。
    private static let facade = """
    var __dom = (typeof __dom === 'undefined') ? {} : __dom;
    var org = (typeof org === 'undefined') ? {} : org;
    org.jsoup = org.jsoup || {};
    (function () {
        function element(handle) {
            return {
                __handle: handle,
                select: function (selector) { return list(__dom.__select(handle, String(selector))); },
                selectFirst: function (selector) {
                    var result = this.select(selector);
                    return result.length ? result[0] : null;
                },
                text: function () { return __dom.__text(handle); },
                ownText: function () { return __dom.__ownText(handle); },
                html: function () { return __dom.__html(handle); },
                outerHtml: function () { return __dom.__outerHtml(handle); },
                attr: function (name) {
                    name = String(name);
                    return __dom.__hasAttr(handle, name) ? __dom.__attr(handle, name) : null;
                },
                hasAttr: function (name) { return __dom.__hasAttr(handle, String(name)); },
                hasClass: function (name) { return __dom.__hasClass(handle, String(name)); },
                id: function () { return __dom.__attr(handle, 'id') || ''; },
                tagName: function () { return __dom.__tag(handle); },
                val: function () { return __dom.__attr(handle, 'value') || ''; },
                children: function () { return list(__dom.__children(handle)); },
                child: function (index) { return this.children()[index] || null; },
                first: function () { var c = this.children(); return c[0] || null; },
                last: function () { var c = this.children(); return c[c.length - 1] || null; },
                size: function () { return this.children().length; },
                get: function (index) { return this.children()[index] || null; },
                parent: function () { var p = __dom.__parent(handle); return p >= 0 ? element(p) : null; },
                nextElementSibling: function () { var n = __dom.__next(handle); return n >= 0 ? element(n) : null; },
                body: function () { return this; },
                toString: function () { return __dom.__outerHtml(handle); }
            };
        }
        function list(raw) {
            var parts = raw ? String(raw).split(',') : [];
            var array = [];
            for (var i = 0; i < parts.length; i++) {
                if (parts[i] !== '') { array.push(element(Number(parts[i]))); }
            }
            return decorateList(array);
        }
        function decorateList(array) {
            Object.defineProperties(array, {
                size: { value: function () { return this.length; } },
                get: { value: function (index) { return this[index] || null; } },
                eq: {
                    value: function (index) {
                        var resolved = Number(index);
                        if (resolved < 0) { resolved += this.length; }
                        return decorateList(resolved >= 0 && resolved < this.length
                            ? [this[resolved]] : []);
                    }
                },
                first: { value: function () { return this[0] || null; } },
                last: { value: function () { return this[this.length - 1] || null; } },
                text: {
                    value: function () {
                        return this.map(function (e) { return e.text(); }).join(' ');
                    }
                },
                attr: { value: function (name) { return this.length ? this[0].attr(name) : null; } },
                html: { value: function () { return this.length ? this[0].html() : ''; } }
            });
            return array;
        }
        org.jsoup.Jsoup = {
            parse: function (html) { return element(__dom.__parse(String(html))); },
            parseBodyFragment: function (html) { return element(__dom.__parse(String(html))); },
            parseBodyFragmentRelaxed: function (html) { return element(__dom.__parse(String(html))); },
            __elementFromHandle: function (handle) { return element(Number(handle)); }
        };
        // Rhino 书源常用 `Packages.org.jsoup.Jsoup.parse(...)`（绅士漫画等），
        // 把同一份外壳挂到 Packages 命名空间下，避免被当成未定义包。
        var __pkgs = (typeof globalThis !== 'undefined' && globalThis.Packages)
            ? globalThis.Packages
            : (typeof Packages !== 'undefined' ? Packages : null);
        if (__pkgs) {
            __pkgs.org = __pkgs.org || {};
            __pkgs.org.jsoup = org.jsoup;
        }
    })();
    """
}
