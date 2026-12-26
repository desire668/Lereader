import Foundation
import JavaScriptCore
import CryptoKit

/// 书源 JS 执行日志（供错误提示与排查）。
@MainActor
final class LegadoExecutionLog: ObservableObject {
    static let shared = LegadoExecutionLog()
    @Published private(set) var entries: [String] = []

    func append(_ message: String) {
        let stamp = DateFormatter.localizedString(from: Date(), dateStyle: .none, timeStyle: .medium)
        entries.append("[\(stamp)] \(message)")
        if entries.count > 200 { entries.removeFirst(entries.count - 200) }
    }

    func clear() { entries.removeAll() }
}

/// 阅读 3.0 的 JavaScriptCore 执行环境。
///
/// 说明：阅读 3.0 的 JS 是同步风格（`java.ajax` 直接返回结果），而 iOS 的网络请求是异步的。
/// 这里通过后台线程 + 信号量把异步请求桥接成同步调用；JS 一律在专用串行队列执行，
/// 不接触主线程，并设置 8 秒执行上限，避免死循环拖死 App。
final class LegadoJavaScriptEngine {
    static let shared = LegadoJavaScriptEngine()

    private let queue = DispatchQueue(label: "com.swiftread.legado.js", qos: .userInitiated, attributes: .concurrent)
    /// 单次 JS 执行上限：跟随「超时时间」设置，避免上千章目录在慢网下被判成空。
    private var timeout: TimeInterval { TimeInterval(BookSourceRuntime.shared.jsTimeout) }

    /// JS 的 `JSON.stringify` 会把 `/` 转义成 `\/`，直接拿去构造 URL 会失败，
    /// 这里只对 JSON 文本做还原，普通文本原样返回。
    static func normalizeJSON(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("{") || trimmed.hasPrefix("[") else { return text }
        return text.replacingOccurrences(of: "\\/", with: "/")
    }

    func evaluateRule(_ code: String,
                      document: HTMLDocument?,
                      text: String?,
                      context: LegadoRuleContext) -> [String] {
        // 显式传入的 text 优先：JSON 接口类书源（漫画正文、目录接口）的 `src` / `result`
        // 必须是原始响应体，而 `HTMLDocument.parse(json)` 的 outerHTML 带了包装节点。
        let html = text ?? document?.root.outerHTML ?? ""
        guard !html.isEmpty else { return [] }
        return evaluate(code, result: html, context: context)
    }

    func evaluateRule(_ code: String,
                      nodes: [HTMLNode],
                      text: String?,
                      context: LegadoRuleContext) -> [String] {
        let html = nodes.map(\.outerHTML).joined()
        let resultNode = nodes.count == 1 && Self.prefersElementResult(code) ? nodes[0] : nil
        return evaluate(code,
                        result: html.isEmpty ? (text ?? "") : html,
                        resultObject: nil,
                        resultNode: resultNode,
                        context: context)
    }

    /// 逐项 JSON 规则：`result` 绑成对象（`result.id` / `result.name` 这类写法要求它是对象）。
    func evaluateRule(_ code: String, item: Any, context: LegadoRuleContext) -> [String] {
        evaluate(code, result: LegadoJSONPath.stringify(item) ?? "", resultObject: item, context: context)
    }

    func evaluate(_ code: String, result input: String, context: LegadoRuleContext) -> [String] {
        evaluate(code, result: input, resultObject: nil, context: context,
                 preserveEmpty: false)
    }

    /// `bodyJs` 需要区分「脚本显式返回空串」与「脚本抛异常/无返回值」。
    func evaluateBodyScript(_ code: String,
                            result input: String,
                            context: LegadoRuleContext) -> String? {
        evaluate(code, result: input, resultObject: nil, context: context,
                 preserveEmpty: true).first
    }

    /// 列表级脚本：`result` 绑成「节点 HTML 数组」。
    ///
    /// 阅读 3.0 的列表规则 `选择器@js:脚本` 里，`result` 是选中的 Elements，
    /// 脚本普遍写 `Array.from(result).filter(...)`。绑成单个拼接字符串会让
    /// `Array.from` 拆成字符数组，整条规则静默失效。
    func evaluate(_ code: String, resultItems: [String], context: LegadoRuleContext) -> [String] {
        evaluate(code,
                 result: resultItems.joined(),
                 resultObject: nil,
                 resultItems: resultItems,
                 context: context,
                 preserveEmpty: false)
    }

    func evaluate(_ code: String,
                  result input: String,
                  resultObject: Any?,
                  resultItems: [String]? = nil,
                  resultNode: HTMLNode? = nil,
                  context: LegadoRuleContext,
                  preserveEmpty: Bool = false) -> [String] {
        var output: [String] = []
        let semaphore = DispatchSemaphore(value: 0)
        let trimmed = code.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        let performance = BookSourcePerformanceMonitor.shared.begin(
            stage: .javaScript,
            sourceID: context.source.id.uuidString,
            bookName: context.book["name"] ?? "",
            chapterName: context.chapter["title"] ?? "",
            inputBytes: input.utf8.count)

        queue.async {
            autoreleasepool {
            let js = JSContext()!
            var logs: [String] = []
            var hadException = false
            js.exceptionHandler = { _, exception in
                hadException = true
                if let message = exception?.toString() {
                    logs.append("JS 异常: " + message)
                }
            }

            let consoleLog: @convention(block) (String) -> Void = { message in
                logs.append(message)
            }
            if let console = js.objectForKeyedSubscript("console") {
                console.setObject(consoleLog, forKeyedSubscript: "log" as NSString)
            } else {
                let console = JSValue(newObjectIn: js)
                console?.setObject(consoleLog, forKeyedSubscript: "log" as NSString)
                js.setObject(console, forKeyedSubscript: "console" as NSString)
            }

            js.setObject(input, forKeyedSubscript: "result" as NSString)
            // 逐项 JSON 规则（目录项 / 列表项）里 `result` 是对象而不是字符串：
            // 书源普遍写 `result.id`、`result.name`，绑成字符串只会得到 undefined。
            if let resultObject {
                js.setObject(resultObject, forKeyedSubscript: "result" as NSString)
            }
            // 列表级脚本里 `result` 是节点集合（Elements）：必须绑成数组，
            // `Array.from(result)` / `result.map(...)` 才有意义。
            if let resultItems {
                let array = JSValue(newArrayIn: js)
                for (index, item) in resultItems.enumerated() {
                    array?.setObject(item, atIndexedSubscript: index)
                }
                js.setObject(array, forKeyedSubscript: "result" as NSString)
            }
            // 阅读 3.0 的 JS 规则里 `src` 表示「当前页面的源码」，正文规则常用
            // `src.match(/token=.../)` 这类写法，不注入会直接抛 ReferenceError。
            js.setObject(input, forKeyedSubscript: "src" as NSString)
            js.setObject(context.baseURL?.absoluteString ?? "", forKeyedSubscript: "baseUrl" as NSString)
            js.setObject(context.page, forKeyedSubscript: "page" as NSString)
            js.setObject(context.source.name, forKeyedSubscript: "sourceName" as NSString)
            self.installBookObject(in: js, context: context)
            self.installChapterObject(in: js, context: context)
            js.setObject(context.variables, forKeyedSubscript: "vars" as NSString)
            // 阅读 3.0 的脚本直接引用 `key` / `page`，不注入会抛 ReferenceError（不是 undefined）。
            for (name, value) in context.variables {
                js.setObject(value, forKeyedSubscript: name as NSString)
            }
            self.installJavaBridge(in: js, source: context.source, context: context)
            self.installPolyfills(in: js)
            LegadoJavaRuntime.install(in: js, source: context.source)
            let domRegistry = JsoupBridge.install(in: js)
            if let resultNode {
                let handle = domRegistry.handle(for: resultNode)
                if let element = js.evaluateScript(
                    "org.jsoup.Jsoup.__elementFromHandle(\(handle))") {
                    js.setObject(element, forKeyedSubscript: "result" as NSString)
                }
            }
            self.installExploreInfoMap(in: js, source: context.source)
            self.installScriptLibrary(in: js, source: context.source, context: context)

            let value = js.evaluateScript(trimmed)
            self.persistExploreInfoMap(from: js, source: context.source)
            var explicitResult = false
            if let value, !value.isUndefined, !value.isNull {
                explicitResult = true
                if value.isArray {
                    // 数组元素必须优先按「JS 侧 toString」取值，不能用 toArray()：
                    //
                    // 书源常返回 Jsoup 元素数组（`var out=[]; out.push(sel.get(i)); out;`），
                    // 韩国漫画 8357 的搜索规则就是这样。Jsoup 外壳的 toString 定义成
                    // `outerHtml`，能还原 HTML；而 toArray() 会把外壳对象桥接成
                    // `{"hasClass":{},"__handle":1,...}` 这种字典，HTML 全丢，
                    // 后续选择器自然取不到任何内容。
                    let length = Int(value.objectForKeyedSubscript("length")?.toInt32() ?? 0)
                    if length > 0 {
                        var items: [String] = []
                        for index in 0..<length {
                            guard let element = value.objectAtIndexedSubscript(index),
                                  !element.isUndefined, !element.isNull else { continue }
                            // 字符串元素：JSON 还原（`\/` → `/`）。
                            if element.isString {
                                let text = element.toString() ?? ""
                                if !text.isEmpty { items.append(Self.normalizeJSON(text)) }
                                continue
                            }
                            // JavaMap 等带 `toJSON` 的对象：Rhino 的 Map.toString() 是
                            // `{k=v}` 而非 JSON，必须走 JSON.stringify（禁漫等 jsLib 的
                            // 书目 / 章节列表就是 ArrayList<LinkedHashMap>）。
                            if let json = Self.toJSONText(element, in: js) {
                                items.append(json)
                                continue
                            }
                            // 对象/数组元素：先看 JS 侧 toString 是否有意义
                            // （Jsoup 外壳返回 outerHtml；普通对象返回 [object Object]）。
                            let stringified = element.toString() ?? ""
                            if !stringified.isEmpty,
                               stringified != "undefined",
                               stringified != "[object Object]" {
                                items.append(Self.normalizeJSON(stringified))
                                continue
                            }
                            // 纯数据对象（`[{url, method}]`）：转成 JSON 文本。
                            if let array = value.toArray(),
                               index < array.count,
                               JSONSerialization.isValidJSONObject(array[index]),
                               let data = try? JSONSerialization.data(withJSONObject: array[index]),
                               let json = String(data: data, encoding: .utf8) {
                                items.append(Self.normalizeJSON(json))
                            }
                        }
                        output = items.filter { !$0.isEmpty }
                    }
                } else {
                    let jsonText = Self.toJSONText(value, in: js)
                    let string = value.toString() ?? ""
                    if let jsonText {
                        output = [jsonText]
                    } else if string == "[object Object]" {
                        // 表达式返回对象（`{{({url:'...',method:'POST'})}}`、`@js:` 返回对象）：
                        // 转成 JSON 文本，调用方才有可用的值；直接给 "[object Object]" 等于丢结果。
                        js.setObject(value, forKeyedSubscript: "__value" as NSString)
                        if let json = js.evaluateScript("JSON.stringify(__value)")?.toString(),
                           json != "undefined", !json.isEmpty {
                            output = [Self.normalizeJSON(json)]
                        }
                    } else if !string.isEmpty, string != "undefined" {
                        output = [Self.normalizeJSON(string)]
                    } else if preserveEmpty, !hadException {
                        output = [""]
                    }
                }
            }
            if output.isEmpty, !explicitResult,
               let fallback = js.objectForKeyedSubscript("result"),
               !fallback.isUndefined, !fallback.isNull {
                let string = fallback.toString() ?? ""
                if !string.isEmpty, string != input { output = [string] }
            }
            if !logs.isEmpty {
                Task { @MainActor in
                    logs.forEach { LegadoExecutionLog.shared.append($0) }
                }
            }
            semaphore.signal()
            }
        }

        if semaphore.wait(timeout: .now() + timeout) == .timedOut {
            Task { @MainActor in
                LegadoExecutionLog.shared.append("JS 执行超时（>\(Int(timeout))s），已放弃本次规则")
            }
            BookSourcePerformanceMonitor.shared.end(
                performance,
                error: WebJSError.timeout("脚本执行超时（\(Int(timeout))s）"))
            return []
        }
        BookSourcePerformanceMonitor.shared.end(
            performance,
            outputBytes: output.reduce(0) { $0 + $1.utf8.count },
            nodeCount: output.count)
        return output
    }

    /// 带 `toJSON` 的 JS 对象（JavaMap / 自定义对象）转成 JSON 文本。
    ///
    /// Rhino 的 `java.util.LinkedHashMap.toString()` 是 `{k=v}`，不是 JSON；
    /// 书源 jsLib 常把书目 / 章节塞进 JavaMap 再放进 ArrayList 返回，直接取
    /// `toString()` 会让 Swift 侧解析不到字段。Jsoup 外壳没有 `toJSON`，仍走
    /// 原来的 `toString()`（outerHtml）分支。
    private static func toJSONText(_ value: JSValue, in js: JSContext) -> String? {
        let toJSON = value.objectForKeyedSubscript("toJSON")
        guard let toJSON, !toJSON.isUndefined, !toJSON.isNull else { return nil }
        // 只接管 JavaMap 这类键值容器（带 put/get）；Date 等自带 toJSON 的对象
        // 仍保持原来的 toString() 语义。
        let get = value.objectForKeyedSubscript("get")
        let put = value.objectForKeyedSubscript("put")
        guard let get, let put,
              !get.isUndefined, !get.isNull, !put.isUndefined, !put.isNull else { return nil }
        js.setObject(value, forKeyedSubscript: "__srToJSONValue" as NSString)
        guard let json = js.evaluateScript("JSON.stringify(__srToJSONValue)")?.toString(),
              !json.isEmpty, json != "undefined" else { return nil }
        return normalizeJSON(json)
    }

    /// 接口响应是否为 `{"code":200,"data":[]}` 这种“成功但空数据”的壳。
    static func isSoftEmptyAPIEnvelope(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("{"), trimmed.count <= 4096,
              let data = trimmed.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return false
        }
        let code = (object["code"] as? NSNumber)?.stringValue ?? (object["code"] as? String) ?? ""
        guard code == "200", let payload = object["data"] as? [Any], payload.isEmpty else {
            return false
        }
        return true
    }

    /// 地址的 host 是否属于书源 jsLib 自己声明的线路表（`hostList()`，至少两条）。
    static func isMirrorHost(_ urlString: String, js: JSContext) -> Bool {
        guard let host = URL(string: urlString)?.host?.lowercased(), !host.isEmpty else { return false }
        let escaped = host.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "'", with: "\\'")
        let script = """
        (function () {
            try {
                if (typeof hostList !== 'function') return '';
                var list = hostList();
                if (!list || list.length < 2) return '';
                for (var i = 0; i < list.length; i++) {
                    if (String(list[i]).toLowerCase() === '\(escaped)') return '1';
                }
                return '';
            } catch (e) { return ''; }
        })()
        """
        return js.evaluateScript(script)?.toString() == "1"
    }

    /// `ruleContent.imageDecode`：把图片原始字节交给书源脚本还原（条带还原 / 解密）。
    ///
    /// 阅读 3.0 约定：`result` 是图片字节数组，`src` 是图片地址，脚本返回还原后的字节。
    /// 失败（超时 / 异常 / 非字节返回值）返回 nil，调用方继续使用原始字节。
    func evaluateImageDecode(_ code: String,
                             data: Data,
                             src: String,
                             context: LegadoRuleContext) -> Data? {
        evaluateBinaryRule(code, data: data, src: src, context: context, asStream: false)
    }

    /// `coverDecodeJs`（Legado 字段）：封面图片解码。
    ///
    /// 与 `imageDecode` 的区别是 `result` 为可 `read(buf)` 的字节流（脚本里常见的
    /// `result.read(buf)` + `ByteArrayOutputStream` 读法），返回解码后的字节。
    func evaluateCoverDecode(_ code: String,
                             data: Data,
                             src: String,
                             context: LegadoRuleContext) -> Data? {
        evaluateBinaryRule(code, data: data, src: src, context: context, asStream: true)
    }

    private func evaluateBinaryRule(_ code: String,
                                    data: Data,
                                    src: String,
                                    context: LegadoRuleContext,
                                    asStream: Bool) -> Data? {
        let trimmed = code.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !data.isEmpty else { return nil }
        var output: Data?
        let semaphore = DispatchSemaphore(value: 0)
        let performance = BookSourcePerformanceMonitor.shared.begin(
            stage: .javaScript,
            sourceID: context.source.id.uuidString,
            bookName: context.book["name"] ?? "",
            chapterName: context.chapter["title"] ?? "",
            inputBytes: data.count)

        queue.async {
            autoreleasepool {
                let js = JSContext()!
                var logs: [String] = []
                js.exceptionHandler = { _, exception in
                    if let message = exception?.toString() { logs.append("JS 异常: " + message) }
                }
                let consoleLog: @convention(block) (String) -> Void = { message in
                    logs.append(message)
                }
                if let console = js.objectForKeyedSubscript("console") {
                    console.setObject(consoleLog, forKeyedSubscript: "log" as NSString)
                } else {
                    let console = JSValue(newObjectIn: js)
                    console?.setObject(consoleLog, forKeyedSubscript: "log" as NSString)
                    js.setObject(console, forKeyedSubscript: "console" as NSString)
                }
                if let bytes = LegadoJavaRuntime.makeUint8Array(data, in: js) {
                    if asStream {
                        // coverDecodeJs 的 result 是 InputStream：read(buf) 把字节写进 buf。
                        js.setObject(bytes, forKeyedSubscript: "__srDecodeBytes" as NSString)
                        js.evaluateScript("""
                        (function () {
                            var bytes = __srDecodeBytes, offset = 0;
                            globalThis.result = {
                                read: function (buf) {
                                    var remain = bytes.length - offset;
                                    if (remain <= 0) return -1;
                                    var count = Math.min(remain, buf.length);
                                    for (var i = 0; i < count; i++) buf[i] = bytes[offset + i];
                                    offset += count;
                                    return count;
                                },
                                close: function () {}
                            };
                        })();
                        """)
                    } else {
                        js.setObject(bytes, forKeyedSubscript: "result" as NSString)
                    }
                }
                js.setObject(src, forKeyedSubscript: "src" as NSString)
                js.setObject(context.baseURL?.absoluteString ?? src, forKeyedSubscript: "baseUrl" as NSString)
                js.setObject(context.page, forKeyedSubscript: "page" as NSString)
                js.setObject(context.source.name, forKeyedSubscript: "sourceName" as NSString)
                self.installBookObject(in: js, context: context)
                self.installChapterObject(in: js, context: context)
                js.setObject(context.variables, forKeyedSubscript: "vars" as NSString)
                for (name, value) in context.variables {
                    js.setObject(value, forKeyedSubscript: name as NSString)
                }
                self.installJavaBridge(in: js, source: context.source, context: context)
                self.installPolyfills(in: js)
                LegadoJavaRuntime.install(in: js, source: context.source)
                JsoupBridge.install(in: js)
                self.installExploreInfoMap(in: js, source: context.source)
                self.installScriptLibrary(in: js, source: context.source, context: context)

                if let value = js.evaluateScript(trimmed), !value.isUndefined, !value.isNull {
                    output = Self.decodedData(from: value, in: js)
                }
                if !logs.isEmpty {
                    Task { @MainActor in
                        logs.forEach { LegadoExecutionLog.shared.append($0) }
                    }
                }
                semaphore.signal()
            }
        }

        if semaphore.wait(timeout: .now() + timeout) == .timedOut {
            Task { @MainActor in
                LegadoExecutionLog.shared.append("JS 执行超时（>\(Int(timeout))s），已放弃本次规则")
            }
            BookSourcePerformanceMonitor.shared.end(
                performance,
                error: WebJSError.timeout("脚本执行超时（\(Int(timeout))s）"))
            return nil
        }
        BookSourcePerformanceMonitor.shared.end(
            performance,
            outputBytes: output?.count ?? 0,
            nodeCount: 1)
        return output
    }

    /// 把 imageDecode 的 JS 返回值（Uint8Array / 普通数组）转成 Data。
    private static func decodedData(from value: JSValue, in js: JSContext) -> Data? {
        let context = js.jsGlobalContextRef!
        if JSValueGetTypedArrayType(context, value.jsValueRef, nil) != kJSTypedArrayTypeNone,
           let object = JSValueToObject(context, value.jsValueRef, nil) {
            let length = Int(JSObjectGetTypedArrayByteLength(context, object, nil))
            guard length > 0, let pointer = JSObjectGetTypedArrayBytesPtr(context, object, nil) else {
                return nil
            }
            return Data(bytes: pointer, count: length)
        }
        if value.isArray {
            // 普通数组先转 Uint8Array 再按内存读取，避免百万级元素逐个桥接。
            js.setObject(value, forKeyedSubscript: "__srDecodedBytes" as NSString)
            guard let converted = js.evaluateScript(
                "(function(){var a=__srDecodedBytes;var u=new Uint8Array(a.length);u.set(a);return u;})()"),
                !converted.isUndefined, !converted.isNull,
                let object = JSValueToObject(context, converted.jsValueRef, nil) else { return nil }
            let length = Int(JSObjectGetTypedArrayByteLength(context, object, nil))
            guard length > 0, let pointer = JSObjectGetTypedArrayBytesPtr(context, object, nil) else {
                return nil
            }
            return Data(bytes: pointer, count: length)
        }
        return nil
    }

    /// 运行书源 `loginUrl` 脚本里的登录面板动作（无界面场景，例如「从发布页获取线路」）。
    ///
    /// 脚本与 `jsLib` 同在一个上下文：`source` / `result` / `java` 都已注入，
    /// 动作里通过 `source.setVariable` 写回的配置会落进书源变量存储。
    func evaluateLoginAction(_ action: String,
                             source: BookSource,
                             resultValues: [String: String],
                             context: LegadoRuleContext) -> String {
        let trimmed = action.trimmingCharacters(in: .whitespacesAndNewlines)
        let loginScript = source.string("loginUrl").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !loginScript.isEmpty else { return "" }
        var output = ""
        let semaphore = DispatchSemaphore(value: 0)
        queue.async {
            autoreleasepool {
                let js = JSContext()!
                var logs: [String] = []
                js.exceptionHandler = { _, exception in
                    if let message = exception?.toString() { logs.append("JS 异常: " + message) }
                }
                let consoleLog: @convention(block) (String) -> Void = { message in
                    logs.append(message)
                }
                if let console = js.objectForKeyedSubscript("console") {
                    console.setObject(consoleLog, forKeyedSubscript: "log" as NSString)
                } else {
                    let console = JSValue(newObjectIn: js)
                    console?.setObject(consoleLog, forKeyedSubscript: "log" as NSString)
                    js.setObject(console, forKeyedSubscript: "console" as NSString)
                }
                // 登录面板的输入框值：脚本用 result.get(key) 或 result[key] 读取。
                let resultObject = JSValue(newObjectIn: js)
                for (key, value) in resultValues {
                    resultObject?.setObject(value, forKeyedSubscript: key as NSString)
                }
                let resultGet: @convention(block) (String) -> String = { key in
                    resultValues[String(key)] ?? ""
                }
                resultObject?.setObject(resultGet, forKeyedSubscript: "get" as NSString)
                js.setObject(resultObject, forKeyedSubscript: "result" as NSString)
                js.setObject("", forKeyedSubscript: "src" as NSString)
                js.setObject(source.sourceURL, forKeyedSubscript: "baseUrl" as NSString)
                js.setObject(context.page, forKeyedSubscript: "page" as NSString)
                js.setObject(source.name, forKeyedSubscript: "sourceName" as NSString)
                self.installBookObject(in: js, context: context)
                self.installChapterObject(in: js, context: context)
                js.setObject(context.variables, forKeyedSubscript: "vars" as NSString)
                self.installJavaBridge(in: js, source: source, context: context)
                self.installPolyfills(in: js)
                LegadoJavaRuntime.install(in: js, source: source)
                JsoupBridge.install(in: js)
                self.installExploreInfoMap(in: js, source: source)
                self.installScriptLibrary(in: js, source: source, context: context)
                js.evaluateScript(loginScript)
                if let value = js.evaluateScript(trimmed), !value.isUndefined, !value.isNull {
                    output = value.toString() ?? ""
                }
                if !logs.isEmpty {
                    Task { @MainActor in
                        logs.forEach { LegadoExecutionLog.shared.append($0) }
                    }
                }
                semaphore.signal()
            }
        }
        _ = semaphore.wait(timeout: .now() + max(timeout, 30))
        return output
    }

    /// 纯节点规则里，书源常用 `result.parent()` / `result.select(...)` 等 Jsoup Element API。
    /// 这类脚本不能只收到 HTML 字符串；普通字符串脚本仍保持原有 result 语义。
    private static func prefersElementResult(_ code: String) -> Bool {
        let lower = code.lowercased()
        let markers = [
            "result.parent(", "result.select(", "result.selectfirst(",
            "result.tagname(", "result.previouselementsibling(",
            "result.nextelementsibling(", "result.attr(", "result.hasattr(",
            "result.hasclass(", "result.children(", "result.child(",
            "result.first(", "result.last(", "result.size(", "result.get(",
            "result.text(", "result.owntext(", "result.html(",
            "result.outerhtml(", "result.id(", "result.val("
        ]
        return markers.contains { lower.contains($0) }
    }

    /// 同一规则连续处理多个 JSON 项时复用同一个 JSContext。
    ///
    /// 大型目录常见写法是逐章执行 `$.chapterTitle@js:kbTocName(result)`。
    /// 若每一项都新建 JSContext 并重新注入 jsLib，章节数会把编译与桥接成本线性放大。
    /// 这里仍逐项执行原规则，只把上下文和 jsLib 初始化移到循环外；规则体通过直接 eval
    /// 在函数作用域内运行，顶层 `var` / `function` 不会串到下一项。
    func evaluateBatch(_ code: String,
                       inputs: [(result: String, object: Any?)],
                       context: LegadoRuleContext,
                       preserveEmpty: Bool = false) -> [[String]] {
        guard !inputs.isEmpty else { return [] }
        let trimmed = code.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return Array(repeating: [], count: inputs.count) }

        var outputs = Array(repeating: [String](), count: inputs.count)
        let semaphore = DispatchSemaphore(value: 0)
        let performance = BookSourcePerformanceMonitor.shared.begin(
            stage: .javaScript,
            sourceID: context.source.id.uuidString,
            bookName: context.book["name"] ?? "",
            chapterName: context.chapter["title"] ?? "",
            inputBytes: inputs.reduce(0) { $0 + $1.result.utf8.count })
        let worker = DispatchWorkItem {
            autoreleasepool {
                let js = JSContext()!
                var logs: [String] = []
                var hadException = false
                js.exceptionHandler = { _, exception in
                    hadException = true
                    if let message = exception?.toString() {
                        logs.append("JS 异常: " + message)
                    }
                }
                let consoleLog: @convention(block) (String) -> Void = { message in
                    logs.append(message)
                }
                if let console = js.objectForKeyedSubscript("console") {
                    console.setObject(consoleLog, forKeyedSubscript: "log" as NSString)
                } else {
                    let console = JSValue(newObjectIn: js)
                    console?.setObject(consoleLog, forKeyedSubscript: "log" as NSString)
                    js.setObject(console, forKeyedSubscript: "console" as NSString)
                }

                js.setObject(context.baseURL?.absoluteString ?? "",
                             forKeyedSubscript: "baseUrl" as NSString)
                js.setObject(context.page, forKeyedSubscript: "page" as NSString)
                js.setObject(context.source.name,
                             forKeyedSubscript: "sourceName" as NSString)
                js.setObject(context.variables, forKeyedSubscript: "vars" as NSString)
                for (name, value) in context.variables {
                    js.setObject(value, forKeyedSubscript: name as NSString)
                }
                self.installJavaBridge(in: js, source: context.source, context: context)
                self.installPolyfills(in: js)
                LegadoJavaRuntime.install(in: js, source: context.source)
                JsoupBridge.install(in: js)
                self.installExploreInfoMap(in: js, source: context.source)
                self.installScriptLibrary(in: js, source: context.source, context: context)
                js.setObject(trimmed, forKeyedSubscript: "__swiftreadRuleCode" as NSString)
                js.evaluateScript("""
                globalThis.__swiftreadBatchEvaluate = function () {
                    var __swiftreadKeep = Object.create(null);
                    var __swiftreadKeys = Object.getOwnPropertyNames(globalThis);
                    for (var __swiftreadIndex = 0;
                         __swiftreadIndex < __swiftreadKeys.length;
                         __swiftreadIndex++) {
                        __swiftreadKeep[__swiftreadKeys[__swiftreadIndex]] = true;
                    }
                    var __swiftreadValue = eval(__swiftreadRuleCode);
                    var __swiftreadAfter = Object.getOwnPropertyNames(globalThis);
                    for (var __swiftreadNext = 0;
                         __swiftreadNext < __swiftreadAfter.length;
                         __swiftreadNext++) {
                        var __swiftreadName = __swiftreadAfter[__swiftreadNext];
                        if (!__swiftreadKeep[__swiftreadName]) {
                            try { delete globalThis[__swiftreadName]; } catch (e) {}
                        }
                    }
                    return __swiftreadValue;
                };
                """)
                for (index, input) in inputs.enumerated() {
                    hadException = false
                    js.setObject(input.result, forKeyedSubscript: "result" as NSString)
                    if let object = input.object {
                        js.setObject(object, forKeyedSubscript: "result" as NSString)
                    }
                    js.setObject(input.result, forKeyedSubscript: "src" as NSString)
                    js.setObject(context.baseURL?.absoluteString ?? "",
                                 forKeyedSubscript: "baseUrl" as NSString)
                    js.setObject(context.page, forKeyedSubscript: "page" as NSString)
                    js.setObject(context.source.name,
                                 forKeyedSubscript: "sourceName" as NSString)
                    js.setObject(context.variables, forKeyedSubscript: "vars" as NSString)
                    self.installBookObject(in: js, context: context)
                    self.installChapterObject(in: js, context: context)
                    for (name, value) in context.variables {
                        js.setObject(value, forKeyedSubscript: name as NSString)
                    }

                    let value = js.evaluateScript("__swiftreadBatchEvaluate()")
                    outputs[index] = Self.extractOutput(from: value,
                                                        in: js,
                                                        input: input.result,
                                                        preserveEmpty: preserveEmpty,
                                                        hadException: hadException)
                }
                self.persistExploreInfoMap(from: js, source: context.source)
                if !logs.isEmpty {
                    Task { @MainActor in
                        logs.forEach { LegadoExecutionLog.shared.append($0) }
                    }
                }
                semaphore.signal()
            }
        }
        queue.async(execute: worker)

        if semaphore.wait(timeout: .now() + timeout) == .timedOut {
            worker.cancel()
            Task { @MainActor in
                LegadoExecutionLog.shared.append(
                    "JS 批量执行超时（>\(Int(timeout))s），已放弃本次规则")
            }
            BookSourcePerformanceMonitor.shared.end(
                performance,
                nodeCount: inputs.count,
                error: WebJSError.timeout("脚本批量执行超时（\(Int(timeout))s）"))
            return Array(repeating: [], count: inputs.count)
        }
        let outputBytes = outputs.reduce(0) { total, values in
            total + values.reduce(0) { $0 + $1.utf8.count }
        }
        BookSourcePerformanceMonitor.shared.end(
            performance,
            outputBytes: outputBytes,
            nodeCount: inputs.count)
        return outputs
    }

    private static func extractOutput(from value: JSValue?,
                                      in js: JSContext,
                                      input: String,
                                      preserveEmpty: Bool,
                                      hadException: Bool) -> [String] {
        var output: [String] = []
        var explicitResult = false
        if let value, !value.isUndefined, !value.isNull {
            explicitResult = true
            if value.isArray {
                let length = Int(value.objectForKeyedSubscript("length")?.toInt32() ?? 0)
                if length > 0 {
                    var items: [String] = []
                    for index in 0..<length {
                        guard let element = value.objectAtIndexedSubscript(index),
                              !element.isUndefined, !element.isNull else { continue }
                        if element.isString {
                            let text = element.toString() ?? ""
                            if !text.isEmpty { items.append(normalizeJSON(text)) }
                            continue
                        }
                        if let json = toJSONText(element, in: js) {
                            items.append(json)
                            continue
                        }
                        let stringified = element.toString() ?? ""
                        if !stringified.isEmpty,
                           stringified != "undefined",
                           stringified != "[object Object]" {
                            items.append(normalizeJSON(stringified))
                            continue
                        }
                        if let array = value.toArray(),
                           index < array.count,
                           JSONSerialization.isValidJSONObject(array[index]),
                           let data = try? JSONSerialization.data(withJSONObject: array[index]),
                           let json = String(data: data, encoding: .utf8) {
                            items.append(normalizeJSON(json))
                        }
                    }
                    output = items.filter { !$0.isEmpty }
                }
            } else {
                let jsonText = toJSONText(value, in: js)
                let string = value.toString() ?? ""
                if let jsonText {
                    output = [jsonText]
                } else if string == "[object Object]" {
                    js.setObject(value, forKeyedSubscript: "__value" as NSString)
                    if let json = js.evaluateScript("JSON.stringify(__value)")?.toString(),
                       json != "undefined", !json.isEmpty {
                        output = [normalizeJSON(json)]
                    }
                } else if !string.isEmpty, string != "undefined" {
                    output = [normalizeJSON(string)]
                } else if preserveEmpty, !hadException {
                    output = [""]
                }
            }
        }
        if output.isEmpty, !explicitResult,
           let fallback = js.objectForKeyedSubscript("result"),
           !fallback.isUndefined, !fallback.isNull {
            let string = fallback.toString() ?? ""
            if !string.isEmpty, string != input { output = [string] }
        }
        return output
    }

    /// `book` 在 Legado 里既是当前书籍对象，也是书籍级变量入口。
    /// 变量作用域按「书源 + 书籍地址」隔离，避免不同书之间串值。
    private func installBookObject(in js: JSContext, context: LegadoRuleContext) {
        let bookObject = JSValue(newObjectIn: js)
        for (key, value) in context.book {
            bookObject?.setObject(value, forKeyedSubscript: key as NSString)
        }
        let sourceKey = context.source.sourceURL
        let bookKey = context.book["bookUrl"] ?? context.book["origin"] ?? ""
        let store = BookSourceVariableStore.shared
        let stored = bookKey.isEmpty
            ? store.all(for: sourceKey)
            : store.allBookVariables(for: sourceKey, bookKey: bookKey)
        for (key, value) in stored where context.book[key] == nil {
            bookObject?.setObject(value, forKeyedSubscript: key as NSString)
        }
        let getVariable: @convention(block) (String) -> String = { key in
            store.bookVariable(key, for: sourceKey, bookKey: bookKey) ?? ""
        }
        let putVariable: @convention(block) (String, String) -> String = { key, value in
            store.setBookVariable(value, key: key, for: sourceKey, bookKey: bookKey)
        }
        let removeVariable: @convention(block) (String) -> Void = { key in
            store.removeBookVariable(key, for: sourceKey, bookKey: bookKey)
        }
        bookObject?.setObject(getVariable, forKeyedSubscript: "getVariable" as NSString)
        bookObject?.setObject(putVariable, forKeyedSubscript: "putVariable" as NSString)
        bookObject?.setObject(putVariable, forKeyedSubscript: "setVariable" as NSString)
        bookObject?.setObject(removeVariable, forKeyedSubscript: "removeVariable" as NSString)
        bookObject?.setObject(getVariable, forKeyedSubscript: "get" as NSString)
        bookObject?.setObject(putVariable, forKeyedSubscript: "put" as NSString)
        js.setObject(bookObject, forKeyedSubscript: "book" as NSString)
    }

    /// `chapter` 是 Legado JS 规则里的当前章节对象。书籍字段规则阶段为空对象，
    /// 正文与分页阶段至少包含 `title` / `url`；不注入会让规则里的 `chapter.title`
    /// 直接抛 ReferenceError，依赖它做标题清理、请求参数的脚本会静默降级。
    private func installChapterObject(in js: JSContext, context: LegadoRuleContext) {
        let chapterObject = JSValue(newObjectIn: js)
        for (key, value) in context.chapter {
            chapterObject?.setObject(value, forKeyedSubscript: key as NSString)
        }
        js.setObject(chapterObject, forKeyedSubscript: "chapter" as NSString)
    }

    /// 执行返回结构化数据的脚本（exploreUrl 的分组数组）。
    /// 兼容三种写法：直接返回数组、把结果放进 `result`、最后用 JSON.stringify 返回字符串。
    func evaluateJSON(_ code: String, source: BookSource? = nil) -> Any? {
        var output: Any?
        let semaphore = DispatchSemaphore(value: 0)
        let trimmed = code.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        queue.async {
            autoreleasepool {
            let js = JSContext()!
            var errors: [String] = []
            js.exceptionHandler = { _, exception in
                if let message = exception?.toString() { errors.append("JS 异常: " + message) }
            }
            let consoleLog: @convention(block) (String) -> Void = { message in
                errors.append(message)
            }
            let console = JSValue(newObjectIn: js)
            console?.setObject(consoleLog, forKeyedSubscript: "log" as NSString)
            js.setObject(console, forKeyedSubscript: "console" as NSString)
            js.setObject("", forKeyedSubscript: "result" as NSString)
            js.setObject("", forKeyedSubscript: "src" as NSString)
            js.setObject(source?.sourceURL ?? "", forKeyedSubscript: "baseUrl" as NSString)
            js.setObject(source?.name ?? "", forKeyedSubscript: "sourceName" as NSString)
            self.installJavaBridge(in: js, source: source)
            self.installPolyfills(in: js)
            LegadoJavaRuntime.install(in: js, source: source)
            js.setObject("1", forKeyedSubscript: "page" as NSString)
            JsoupBridge.install(in: js)
            self.installExploreInfoMap(in: js, source: source)
            if let source { self.installScriptLibrary(in: js, source: source) }

            var jsonString: String?
            let value = js.evaluateScript(trimmed)
            self.persistExploreInfoMap(from: js, source: source)
            if let value, !value.isUndefined, !value.isNull {
                if value.isString {
                    jsonString = value.toString()
                } else {
                    js.setObject(value, forKeyedSubscript: "__v" as NSString)
                    jsonString = js.evaluateScript("JSON.stringify(__v)")?.toString()
                }
            }
            if jsonString == nil || jsonString == "undefined" || jsonString == "null" {
                for name in ["result", "sort", "list"] {
                    if let variable = js.objectForKeyedSubscript(name), !variable.isUndefined, !variable.isNull {
                        js.setObject(variable, forKeyedSubscript: "__v" as NSString)
                        if let string = js.evaluateScript("JSON.stringify(__v)")?.toString(),
                           string != "undefined", string != "null" {
                            jsonString = string
                            break
                        }
                    }
                }
            }
            if let jsonString, let data = jsonString.data(using: .utf8),
               let object = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) {
                output = object
            }
            if !errors.isEmpty {
                Task { @MainActor in errors.forEach { LegadoExecutionLog.shared.append($0) } }
            }
            semaphore.signal()
            }
        }
        _ = semaphore.wait(timeout: .now() + timeout)
        return output
    }

    // MARK: - java.* 兼容层

    /// 阅读 3.0 的发现页控件状态。`infoMap` 不是普通临时对象：
    /// 脚本写入后必须跨 JSContext 保留，下一次刷新分类和动作脚本才能读到同一个值。
    private func installExploreInfoMap(in js: JSContext, source: BookSource?) {
        let store = BookSourceVariableStore.shared
        let values = source.map { store.exploreInfo(for: $0.sourceURL) } ?? [:]
        let map = JSValue(newObjectIn: js)!
        for (key, value) in values {
            map.setObject(value, forKeyedSubscript: key as NSString)
        }
        js.setObject(map, forKeyedSubscript: "__swiftreadExploreInfoMap" as NSString)
        js.evaluateScript("""
        (function () {
            var map = __swiftreadExploreInfoMap || {};
            Object.defineProperty(map, 'get', {
                enumerable: false, configurable: true,
                value: function () {
                    if (arguments.length === 0) { return map; }
                    return map[String(arguments[0])];
                }
            });
            Object.defineProperty(map, 'put', {
                enumerable: false, configurable: true,
                value: function (key, value) {
                    map[String(key)] = value === undefined || value === null ? '' : String(value);
                    return value;
                }
            });
            Object.defineProperty(map, 'remove', {
                enumerable: false, configurable: true,
                value: function (key) {
                    var value = map[String(key)];
                    delete map[String(key)];
                    return value;
                }
            });
            Object.defineProperty(map, 'set', {
                enumerable: false, configurable: true,
                value: function (value) {
                    var keys = Object.keys(map);
                    for (var i = 0; i < keys.length; i++) { delete map[keys[i]]; }
                    if (value) {
                        for (var key in value) {
                            if (Object.prototype.hasOwnProperty.call(value, key)) {
                                map[key] = value[key] === undefined ? '' : String(value[key]);
                            }
                        }
                    }
                    return map;
                }
            });
            Object.defineProperty(map, 'save', {
                enumerable: false, configurable: true,
                value: function () { return true; }
            });
            globalThis.infoMap = map;
        })();
        """)
    }

    /// JS 执行结束后把 infoMap 同步回书源级存储；没有变化时存储层会跳过落盘。
    private func persistExploreInfoMap(from js: JSContext, source: BookSource?) {
        guard let source,
              let json = js.evaluateScript("JSON.stringify(globalThis.infoMap || {})")?.toString(),
              let data = json.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return
        }
        var values: [String: String] = [:]
        for (key, value) in object {
            if let string = value as? String {
                values[key] = string
            } else if let number = value as? NSNumber {
                values[key] = number.stringValue
            }
        }
        BookSourceVariableStore.shared.setExploreInfo(values, for: source.sourceURL)
    }

    /// 注入 `Packages.*` 等运行时垫片。
    ///
    /// 阅读 3.0 的部分书源会用 `new Packages.java.util.ArrayList()` 收集结果，
    /// JavaScriptCore 没有这个命名空间，不垫就会立刻抛异常。
    private func installPolyfills(in js: JSContext) {
        let prelude = """
        var Packages = (typeof Packages === 'undefined') ? {} : Packages;
        Packages.java = Packages.java || {};
        Packages.java.util = Packages.java.util || {};
        Packages.java.util.Arrays = { asList: function () { return Array.prototype.slice.call(arguments); } };
        Packages.java.lang = Packages.java.lang || {};
        Packages.java.lang.String = String;
        Packages.java.lang.System = { currentTimeMillis: function () { return Date.now(); } };
        // JsonPath：书源常用 `Packages.com.jayway.jsonpath.JsonPath.read(json, '$.x')`
        // 从 JSON 字符串里取值（书海阁的简介规则靠它读 ld+json）。
        // 必须挂到 globalThis 上：后续 LegadoJavaRuntime 的 prelude 会用 globalThis.Packages
        // 重建命名空间，用局部 `var Packages` 赋值会被遮蔽掉。
        globalThis.Packages = Packages;
        Packages.com = Packages.com || {};
        Packages.com.jayway = Packages.com.jayway || {};
        Packages.com.jayway.jsonpath = Packages.com.jayway.jsonpath || {};
        Packages.com.jayway.jsonpath.JsonPath = {
            read: function (jsonText, path) {
                if (typeof java.__jsonpath !== 'function') { return null; }
                var value = java.__jsonpath(String(jsonText), String(path));
                return (value === undefined) ? null : value;
            }
        };
        globalThis.com = globalThis.com || {};
        globalThis.com.jayway = Packages.com.jayway;
        var java = (typeof java === 'undefined') ? {} : java;
        // 合并原生桥（ajax / getString / __jsonpath 等）：放在 runtime 建命名空间之前，
        // 既保留原生实现，又不覆盖 java.lang / java.nio 等包。
        if (typeof __javaBridge !== 'undefined' && __javaBridge) {
            for (var __k in __javaBridge) { java[__k] = __javaBridge[__k]; }
        }
        globalThis.java = java;
        java.util = java.util || Packages.java.util;
        java.lang = java.lang || Packages.java.lang;
        // 书源变量：由原生 BookSourceVariableStore 提供，跨 JSContext / App 重启保持。
        java.get = function (a, b) {
            if (b === undefined) { return java.__get ? java.__get(String(a)) : ''; }
            return __resp(java.__http('GET', String(a), '', JSON.stringify(b || {})));
        };
        java.put = function (key, value) {
            var v = (value === undefined || value === null) ? '' : String(value);
            if (java.__put) { java.__put(String(key), v); }
            return value;
        };
        java.remove = function (key) { if (java.__remove) { java.__remove(String(key)); } };
        java.refreshExplore = function () {};
        // source.getVariable / putVariable / setVariable / removeVariable（阅读 3.0 的常见写法）
        // 阅读 3.0 无参 getVariable() / 单参 setVariable(value) 读写「整段书源变量」；
        // 现有按 key 读写写法继续保留，二者共用持久化作用域。
        if (typeof source !== 'undefined' && source) {
            var __sourceVariableKey = '__swiftread_legado_source_variable__';
            source.getVariable = function (key) {
                if (arguments.length === 0 || key === undefined || key === null) {
                    return source.get ? source.get(__sourceVariableKey) : '';
                }
                return source.get ? source.get(String(key)) : '';
            };
            source.putVariable = function (key, value) {
                if (arguments.length < 2) { return source.setVariable(key); }
                return source.setVariable(key, value);
            };
            source.setVariable = function () {
                if (arguments.length === 0) {
                    if (source.put) { source.put(__sourceVariableKey, ''); }
                    return '';
                }
                if (arguments.length === 1) {
                    var whole = (arguments[0] === undefined || arguments[0] === null)
                        ? '' : String(arguments[0]);
                    if (source.put) { source.put(__sourceVariableKey, whole); }
                    return arguments[0];
                }
                if (source.put) { source.put(String(arguments[0]), arguments[1]); }
                return arguments[1];
            };
            source.removeVariable = function (key) {
                if (arguments.length === 0 || key === undefined || key === null) {
                    if (source.remove) { source.remove(__sourceVariableKey); }
                } else {
                    if (source.remove) { source.remove(String(key)); }
                }
            };
        }
        function __resp(raw) {
            var o = {};
            try { o = JSON.parse(raw) || {}; } catch (e) { o = {}; }
            return {
                code: o.code || 0,
                body: function () { return o.body || ''; },
                headers: function () { return o.headers || {}; },
                url: function () { return o.url || ''; },
                toString: function () { return o.body || ''; }
            };
        }
        java.post = function (url, body, headers) {
            return __resp(java.__http('POST', String(url), String(body === undefined ? '' : body),
                                      JSON.stringify(headers || {})));
        };
        // 阅读 3.0 的 `java.connect(url, header, timeout)`：返回 StrResponse 风格对象
        // （body()/code()/headers()/url()/callTime()）。漫蛙等源的线路探测 / 发布页抓取用。
        java.connect = function (url, header, timeout) {
            var started = new Date().getTime();
            var headerText = '{}';
            if (typeof header === 'string' && header) {
                headerText = header;
            } else if (header && typeof header === 'object') {
                headerText = JSON.stringify(header);
            }
            var timeoutMs = Number(timeout) || 0;
            var raw = (timeoutMs > 0 && typeof java.__httpTimed === 'function')
                ? java.__httpTimed('GET', String(url || ''), '', headerText, timeoutMs)
                : java.__http('GET', String(url || ''), '', headerText);
            var response = __resp(raw);
            var elapsed = new Date().getTime() - started;
            return {
                code: function () { return response.code; },
                body: function () { return response.body(); },
                headers: function () { return response.headers(); },
                url: function () { return response.url(); },
                callTime: function () { return elapsed; },
                toString: function () { return response.body(); }
            };
        };
        java.startBrowserAwait = function (url) {
            if (typeof java.__browserFetch !== 'function') { return __resp('{}'); }
            return __resp(java.__browserFetch(String(url === undefined ? '' : url), ''));
        };
        java.webView = function (a, b, c) {
            var pageURL = '';
            var script = '';
            if (arguments.length >= 3) {
                pageURL = String(b || a || '');
                script = c === undefined || c === null ? '' : String(c);
            } else if (arguments.length === 2) {
                var first = String(a || '');
                if (/^https?:\\/\\//i.test(first)) {
                    pageURL = first;
                    script = b === undefined || b === null ? '' : String(b);
                } else {
                    pageURL = String(b || '');
                    script = first;
                }
            } else if (arguments.length === 1) {
                pageURL = String(a || '');
            }
            if (!pageURL || typeof java.__browserFetch !== 'function') { return ''; }
            var raw = java.__browserFetch(pageURL, script);
            try {
                var response = JSON.parse(raw) || {};
                return script ? String(response.result || '') : String(response.body || '');
            } catch (e) {
                return '';
            }
        };
        java.setContent = function (content) {
            var value = content === undefined || content === null ? '' : String(content);
            if (typeof result !== 'undefined') { result = value; }
            if (typeof src !== 'undefined') { src = value; }
            return value;
        };
        java.initUrl = function () {};
        java.refreshTocUrl = function () {};
        java.toast = java.toast || function () {};
        java.longToast = java.longToast || function () {};
        java.log = function (m) { if (typeof console !== 'undefined' && console.log) console.log(m); };
        java.timeFormat = function (ts) {
            var d = new Date(Number(ts) || 0);
            if (isNaN(d.getTime())) return '';
            return d.getFullYear() + '/' + (d.getMonth() + 1) + '/' + d.getDate();
        };
        // 部分书源 jsLib 提供 rateLimit(ms) 做请求节流；jsLib 站点失效后
        // 规则会因 ReferenceError 整段失败，这里提供无副作用兜底（jsLib 定义会覆盖它）。
        if (typeof globalThis.rateLimit !== 'function') {
            globalThis.rateLimit = function () { return ''; };
        }
        """
        js.evaluateScript(prelude)
    }

    /// 注入 `jsLib`（书源自带的工具函数库）。
    ///
    /// 阅读 3.0 书源大量依赖 jsLib 里的 `cover()`、`words()`、`getCover()` 等函数，
    /// 不注入的话这些规则会直接抛 `xxx is not defined`，表现为「分类能取、封面/详情为空」。
    private func installScriptLibrary(in js: JSContext,
                                      source: BookSource,
                                      context: LegadoRuleContext? = nil) {
        let library = source.string("jsLib").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !library.isEmpty else { return }
        // 阅读 3.0 的 jsLib 是 JSON Map：key 为库名，value 是 JS 代码或远程地址。
        // 只把整段当 JS 执行会让 `{"utils":"https://..."}` 直接语法错误，所有依赖
        // utils 的搜索 / 正文规则都拿不到函数。
        if let entries = Self.scriptLibraryEntries(library) {
            for entry in entries {
                let value = entry.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !value.isEmpty else { continue }
                if let urlString = Self.scriptLibraryURL(value, source: source) {
                    let code = Self.remoteScript(urlString: urlString,
                                                 source: source,
                                                 context: context)
                    guard !code.isEmpty else { continue }
                    js.evaluateScript(code)
                } else {
                    js.evaluateScript(value)
                }
            }
            return
        }
        js.evaluateScript(library)
    }

    private static let scriptCacheLock = NSLock()
    /// 远程 jsLib 内容缓存；空串表示拉取失败（返回错误页 / 超时），本次进程内不再重试。
    private static var scriptCache: [String: String] = [:]

    private static func scriptLibraryEntries(_ library: String) -> [String]? {
        guard let data = library.data(using: .utf8),
              let raw = try? JSONSerialization.jsonObject(with: data),
              let object = raw as? [String: Any] else { return nil }
        let values = object.values.compactMap { $0 as? String }
        guard !values.isEmpty, values.count == object.count else { return nil }
        return object.keys.sorted().compactMap { object[$0] as? String }
    }

    private static func scriptLibraryURL(_ value: String, source: BookSource) -> String? {
        let lower = value.lowercased()
        if lower.hasPrefix("http://") || lower.hasPrefix("https://") { return value }
        if value.hasPrefix("//") { return "https:" + value }
        return nil
    }

    private static func remoteScript(urlString: String,
                                     source: BookSource,
                                     context: LegadoRuleContext?) -> String {
        let cookieRevision = BookSourceCookieStore.shared.revision
        let declarationRevision = BookSourceDeclaration(source).revision.value
        let cacheKey = [
            source.cookieScope,
            declarationRevision,
            "\(cookieRevision)",
            urlString
        ].joined(separator: "\u{1F}")
        scriptCacheLock.lock()
        if let cached = scriptCache[cacheKey] {
            scriptCacheLock.unlock()
            return cached
        }
        scriptCacheLock.unlock()

        var code = ""
        do {
            let response = try BookSourceNetwork.shared.fetchSyncResponse(
                urlString: urlString,
                headers: BookSourceService.shared.resolvedHeadersCached(
                    for: source, context: context),
                referer: context?.baseURL?.absoluteString ?? source.sourceURL,
                retry: 0,
                timeout: 5,
                cookieScope: source.cookieScope,
                sourceName: source.name)
            let text = response.text.trimmingCharacters(in: .whitespacesAndNewlines)
            // 过期 jsLib 域名常见「域名出售 / 404」HTML，不能当 JS 执行。
            if (200..<300).contains(response.statusCode),
               !text.isEmpty, !text.hasPrefix("<") {
                code = text
            }
        } catch {
            code = ""
        }
        scriptCacheLock.lock()
        scriptCache[cacheKey] = code
        scriptCacheLock.unlock()
        return code
    }

    private func installJavaBridge(in js: JSContext,
                                   source: BookSource?,
                                   context: LegadoRuleContext? = nil) {
        let java = JSValue(newObjectIn: js)
        // 请求头必须走「执行 header 脚本后的结果」，不能用原始 JSON 文本：
        // 韩国漫画 8357 的 header 是 JS（读 Cookie + 拼 Accept-Language），站点缺这个头
        // 一律 404。若这里只 parseHeaders(原始串)，java.ajax 的每个请求都会裸奔失败。
        let baseHeaders = source.map {
            BookSourceService.shared.resolvedHeadersCached(for: $0, context: context)
        } ?? [:]
        let referer = context?.baseURL?.absoluteString ?? source?.sourceURL
        // 阅读 3.0 的 `java.ajax` 只有一个字符串参数，但地址后面可以跟一段 JSON 选项：
        // `java.ajax(url + "," + JSON.stringify({method:"POST", body:"...", headers:{...}}))`。
        // 书旗这类纯 APP 接口书源的所有请求都走这个写法，把整串当 URL 会直接失败。
        let ajax: @convention(block) (String) -> String = { [weak js] raw in
            var spec = LegadoRequestSpec.parse(raw)
            if let source,
               let js = spec.js?.trimmingCharacters(in: .whitespacesAndNewlines),
               !js.isEmpty {
                var jsContext = context ?? LegadoRuleContext(source: source,
                                                             baseURL: URL(string: source.sourceURL))
                jsContext.baseURL = jsContext.baseURL ?? URL(string: source.sourceURL)
                if let output = LegadoJavaScriptEngine.shared
                    .evaluate(js, result: spec.url, context: jsContext).first,
                   !output.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    spec.url = output.trimmingCharacters(in: .whitespacesAndNewlines)
                }
            }
            if BookSourceNetwork.makeURL(spec.url) == nil,
               let base = context?.baseURL ?? source.flatMap({ BookSourceNetwork.makeURL($0.sourceURL) }),
               let absolute = URL(string: spec.url, relativeTo: base)
                   .flatMap(BookSourceURLValidator.validated)?.absoluteString {
                spec.url = absolute
            }
            let headers = BookSourceNetwork.mergeHeaders(base: baseHeaders,
                                                         override: spec.headers)
            let charset = spec.charset ?? source?.string("charset")
            let canRender = spec.method.uppercased() == "GET"
                && spec.body == nil
                && (spec.type?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
            func renderedResponse() -> BookSourceResponse? {
                guard canRender,
                      let page = LegadoJavaScriptEngine.renderPageSynchronously(
                        urlString: spec.url,
                        source: source,
                        referer: context?.baseURL?.absoluteString ?? referer,
                        headers: headers) else {
                    return nil
                }
                return BookSourceResponse(data: Data(page.html.utf8),
                                          text: page.html,
                                          finalURL: page.finalURL,
                                          statusCode: page.statusCode ?? 200)
            }
            func applyBody(_ response: BookSourceResponse) -> String {
                guard let bodyJs = spec.bodyJs, let source else { return response.text }
                var bodyContext = context ?? LegadoRuleContext(source: source,
                                                               baseURL: response.finalURL)
                bodyContext.baseURL = response.finalURL
                return LegadoJavaScriptEngine.shared.evaluateBodyScript(
                    bodyJs, result: response.text, context: bodyContext) ?? response.text
            }
            // 部分接口书源（禁漫等）的镜像会对个别条目返回 `{"code":200,"data":[]}` 的
            // “成功但空数据”壳。书源自己的线路轮询只看 code，不会切线路；这里把空壳
            // 当作该线路不可用（返回空串），让书源脚本继续尝试下一条线路。
            func finalize(_ text: String) -> String {
                if LegadoJavaScriptEngine.isSoftEmptyAPIEnvelope(text),
                   let js, LegadoJavaScriptEngine.isMirrorHost(spec.url, js: js) {
                    return ""
                }
                return text
            }

            if spec.webView == true, let rendered = renderedResponse() {
                return finalize(applyBody(rendered))
            }
            do {
                let response = try BookSourceNetwork.shared.fetchSyncResponse(urlString: spec.url,
                                                                             method: spec.method,
                                                                             body: spec.body,
                                                                             headers: headers,
                                                                             charset: charset,
                                                                             referer: referer,
                                                                             retry: spec.retry,
                                                                             cookieScope: source?.cookieScope,
                                                                             sourceName: source?.name,
                                                                             allowUnsafeMethodRetry: spec.retry != nil,
                                                                             responseType: spec.type)
                if BookSourceChallengeDetector.browserLoadRequirement(
                    statusCode: response.statusCode,
                    headers: response.headers,
                    body: response.text).needsBrowser,
                   let rendered = renderedResponse() {
                    return finalize(applyBody(rendered))
                }
                return finalize(applyBody(response))
            } catch let error as BookSourceNetworkError {
                if let failure = error.httpFailure {
                    if failure.category == .challenge,
                       let rendered = renderedResponse() {
                        return finalize(applyBody(rendered))
                    }
                    return finalize(failure.responseBody ?? "")
                }
                return ""
            } catch {
                return ""
            }
        }
        let browserFetch: @convention(block) (String, String) -> String = { rawURL, rawScript in
            var target = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !target.isEmpty else {
                return LegadoJavaScriptEngine.browserPayload(
                    code: -1, body: "", url: "", result: "")
            }
            if BookSourceNetwork.makeURL(target) == nil,
               let base = context?.baseURL
                    ?? source.flatMap({ BookSourceNetwork.makeURL($0.sourceURL) }),
               let absolute = URL(string: target, relativeTo: base)
                    .flatMap(BookSourceURLValidator.validated)?.absoluteString {
                target = absolute
            }
            let script = rawScript.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let page = LegadoJavaScriptEngine.renderPageSynchronously(
                urlString: target,
                source: source,
                referer: context?.baseURL?.absoluteString ?? referer,
                headers: baseHeaders,
                script: script.isEmpty ? nil : script) else {
                return LegadoJavaScriptEngine.browserPayload(
                    code: -1, body: "", url: target, result: "")
            }
            return LegadoJavaScriptEngine.browserPayload(
                code: page.statusCode ?? 200,
                body: page.html,
                url: page.finalURL.absoluteString,
                result: page.scriptResult ?? "")
        }
        // HTTP 响应对象：阅读 3.0 的 `java.get/post` 返回结构，调用方会 `.body()`。
        func performHTTPRequest(method: String, url: String, body: String,
                                headersJSON: String, timeoutMilliseconds: Int = 0) -> String {
            var headers = baseHeaders
            if let data = headersJSON.data(using: .utf8),
               let extra = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                let override = extra.reduce(into: [String: String]()) {
                    $0["\($1.key)"] = "\($1.value)"
                }
                headers = BookSourceNetwork.mergeHeaders(base: headers, override: override)
            }
            var payload: [String: Any] = ["code": 0, "body": "", "headers": [String: String]()]
            do {
                let timeoutSeconds: Int? = timeoutMilliseconds > 0
                    ? max(1, timeoutMilliseconds / 1000)
                    : nil
                let response = try BookSourceNetwork.shared.fetchSyncResponse(urlString: url,
                                                                             method: method,
                                                                             body: body.isEmpty ? nil : body,
                                                                             headers: headers,
                                                                             referer: referer,
                                                                             timeout: timeoutSeconds,
                                                                             cookieScope: source?.cookieScope,
                                                                             sourceName: source?.name)
                payload["code"] = response.statusCode
                payload["body"] = response.text
                payload["headers"] = response.headers
            } catch let error as BookSourceNetworkError {
                payload["headers"] = [String: String]()
                if let failure = error.httpFailure {
                    payload["code"] = failure.statusCode
                    payload["body"] = failure.responseBody ?? ""
                } else {
                    payload["body"] = ""
                    payload["code"] = -1
                    payload["error"] = error.localizedDescription
                }
            } catch {
                payload["body"] = ""
                payload["code"] = -1
                payload["error"] = error.localizedDescription
            }
            guard let data = try? JSONSerialization.data(withJSONObject: payload),
                  let text = String(data: data, encoding: .utf8) else { return "{\"code\":-1,\"body\":\"\"}" }
            return text
        }
        let httpRequest: @convention(block) (String, String, String, String) -> String = { method, url, body, headersJSON in
            performHTTPRequest(method: method, url: url, body: body, headersJSON: headersJSON)
        }
        let httpRequestTimed: @convention(block) (String, String, String, String, Int) -> String = {
            method, url, body, headersJSON, timeoutMilliseconds in
            performHTTPRequest(method: method, url: url, body: body,
                               headersJSON: headersJSON,
                               timeoutMilliseconds: timeoutMilliseconds)
        }
        // 书源对象：`source.getKey()`、`source.name`；变量读写由 JS 包装调用 java.__get/__put。
        if let source {
            let sourceObject = JSValue(newObjectIn: js)
            let getKey: @convention(block) () -> String = { source.sourceURL }
            let getName: @convention(block) () -> String = { source.name }
            sourceObject?.setObject(source.sourceURL, forKeyedSubscript: "bookSourceUrl" as NSString)
            sourceObject?.setObject(source.name, forKeyedSubscript: "bookSourceName" as NSString)
            // 阅读 3.0 的 source 是完整书源对象：jsLib 常读 bookSourceComment（乐读把
            // 搜索 URL 构造代码放在备注里 eval）、bookSourceGroup、key 等字段。
            sourceObject?.setObject(source.comment, forKeyedSubscript: "bookSourceComment" as NSString)
            sourceObject?.setObject(source.group, forKeyedSubscript: "bookSourceGroup" as NSString)
            sourceObject?.setObject(source.sourceURL, forKeyedSubscript: "key" as NSString)
            sourceObject?.setObject(getKey, forKeyedSubscript: "getKey" as NSString)
            sourceObject?.setObject(getName, forKeyedSubscript: "getName" as NSString)
            js.setObject(sourceObject, forKeyedSubscript: "source" as NSString)

            // 变量作用域按 bookSourceUrl 隔离：不同书源即使同名键也互不影响。
            let scope = source.sourceURL
            let store = BookSourceVariableStore.shared
            let sourceGetVar: @convention(block) (String) -> String = { key in
                store.variable(key, for: scope) ?? ""
            }
            let sourcePutVar: @convention(block) (String, String) -> String = { key, value in
                store.setVariable(value, key: key, for: scope)
            }
            let sourceRemoveVar: @convention(block) (String) -> Void = { key in
                store.removeVariable(key, for: scope)
            }
            // 阅读 3.0 的 `source.get(key)` / `source.put(key, value)` 是 jsLib 里的常用写法，
            // 不少书源用它保存站点地址、token 等，缺了会静默回退到默认值。
            sourceObject?.setObject(sourceGetVar, forKeyedSubscript: "get" as NSString)
            sourceObject?.setObject(sourcePutVar, forKeyedSubscript: "put" as NSString)
            sourceObject?.setObject(sourceRemoveVar, forKeyedSubscript: "remove" as NSString)

            // `java.get/java.put` 在书籍规则里按「书源 + 书籍地址」隔离；
            // 没有书籍上下文时继续写书源级变量，兼容发现/搜索和全局 token。
            let bookKey = context?.bookScopeKey
            let getVar: @convention(block) (String) -> String = { key in
                store.scopedVariable(key, for: scope, bookKey: bookKey) ?? ""
            }
            let putVar: @convention(block) (String, String) -> String = { key, value in
                store.setScopedVariable(value, key: key, for: scope, bookKey: bookKey)
            }
            let removeVar: @convention(block) (String) -> Void = { key in
                store.removeScopedVariable(key, for: scope, bookKey: bookKey)
            }
            java?.setObject(getVar, forKeyedSubscript: "__get" as NSString)
            java?.setObject(putVar, forKeyedSubscript: "__put" as NSString)
            java?.setObject(removeVar, forKeyedSubscript: "__remove" as NSString)
        }
        java?.setObject(httpRequest, forKeyedSubscript: "__http" as NSString)
        java?.setObject(httpRequestTimed, forKeyedSubscript: "__httpTimed" as NSString)
        let base64Decode: @convention(block) (String) -> String = { value in
            guard let data = Data(base64Encoded: value) else { return "" }
            return String(data: data, encoding: .utf8) ?? ""
        }
        let base64Encode: @convention(block) (String) -> String = { value in
            Data(value.utf8).base64EncodedString()
        }
        let urlEncode: @convention(block) (String) -> String = { value in
            value.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? value
        }
        let md5: @convention(block) (String) -> String = { value in
            let digest = Insecure.MD5.hash(data: Data(value.utf8))
            return digest.map { String(format: "%02x", $0) }.joined()
        }
        let html2Text: @convention(block) (String) -> String = { value in
            HTMLDocument.parse(value).root.textContent
        }
        // `java.getString(选择器[, 节点])`：阅读 3.0 允许把节点或 HTML 片段作为第二个参数
        //（分卷目录类书源写 `java.getString("text", voList[index])`），
        // 只支持单参数时这些规则会静默取到空串。
        let getString: @convention(block) (String, JSValue) -> String = { [weak js] selector, target in
            let html = (target.isUndefined || target.isNull)
                ? (js.map { self.inputProxy($0) } ?? "")
                : (target.toString() ?? "")
            return LegadoJavaScriptEngine.selectorText(selector,
                                                       in: HTMLDocument.parse(html),
                                                       context: context)
        }
        // JsonPath 桥：`Packages.com.jayway.jsonpath.JsonPath.read(json, path)`。
        // 返回 JSON 编码的值（字符串带引号，对象/数组为 JSON），由 JS 侧原样转交；
        // 取不到时返回 NSNull 让 JS 得到 null。
        let jsonPathRead: @convention(block) (String, String) -> Any = { jsonText, path in
            guard let data = jsonText.data(using: .utf8),
                  let root = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) else {
                return NSNull()
            }
            let values = LegadoJSONPath.values(path, in: root)
            guard let first = values.first else { return NSNull() }
            if let string = first as? String { return string }
            if JSONSerialization.isValidJSONObject(first),
               let encoded = try? JSONSerialization.data(withJSONObject: first),
               let text = String(data: encoded, encoding: .utf8) {
                return text
            }
            return LegadoJSONPath.stringify(first) ?? NSNull()
        }
        let t2s: @convention(block) (String) -> String = { value in
            value.applyingTransform(
                StringTransform(rawValue: "Traditional-Simplified"),
                reverse: false
            ) ?? value
        }
        let s2t: @convention(block) (String) -> String = { value in
            value.applyingTransform(
                StringTransform(rawValue: "Simplified-Traditional"),
                reverse: false
            ) ?? value
        }
        let webViewUA: @convention(block) () -> String = {
            BookSourceNetwork.defaultUserAgent
        }

        java?.setObject(ajax, forKeyedSubscript: "ajax" as NSString)
        java?.setObject(browserFetch, forKeyedSubscript: "__browserFetch" as NSString)
        java?.setObject(base64Decode, forKeyedSubscript: "base64Decode" as NSString)
        java?.setObject(base64Encode, forKeyedSubscript: "base64Encode" as NSString)
        java?.setObject(urlEncode, forKeyedSubscript: "urlEncode" as NSString)
        java?.setObject(md5, forKeyedSubscript: "md5Encode" as NSString)
        java?.setObject(html2Text, forKeyedSubscript: "htmlFormat" as NSString)
        java?.setObject(getString, forKeyedSubscript: "getString" as NSString)
        java?.setObject(jsonPathRead, forKeyedSubscript: "__jsonpath" as NSString)
        java?.setObject(t2s, forKeyedSubscript: "t2s" as NSString)
        java?.setObject(s2t, forKeyedSubscript: "s2t" as NSString)
        java?.setObject(webViewUA, forKeyedSubscript: "getWebViewUA" as NSString)
        // 桥对象先放进 `__javaBridge` 暂存：installPolyfills 会把它合并进 globalThis.java，
        // 直接 setObject("java") 会覆盖 LegadoJavaRuntime 后续建立的 java 命名空间。
        js.setObject(java, forKeyedSubscript: "__javaBridge" as NSString)
    }

    /// 把真实网页渲染桥接成 Legado JS 所需的同步调用。
    ///
    /// JS 在专用后台队列执行；这里只阻塞该队列，WebKit 的 `@MainActor` 工作仍在主线程
    /// 异步完成。若调用方本身在主线程序列上，直接返回 nil，避免把 UI 线程锁死。
    private static func renderPageSynchronously(urlString: String,
                                                source: BookSource?,
                                                referer: String?,
                                                headers: [String: String],
                                                script: String? = nil) -> WebContextRenderedPage? {
        #if canImport(WebKit)
        guard !Thread.isMainThread else { return nil }
        let semaphore = DispatchSemaphore(value: 0)
        let box = LegadoWebPageResultBox()
        var resolvedSource = source
        resolvedSource?.header = ""
        let renderSource = resolvedSource
        let task = Task { @MainActor in
            defer { semaphore.signal() }
            do {
                let page = try await WebContextService.shared.renderPage(
                    urlString: urlString,
                    source: renderSource,
                    referer: referer,
                    headers: headers,
                    timeout: TimeInterval(max(5, min(BookSourceRuntime.shared.jsTimeout, 30))),
                    settleTimeout: 8,
                    script: script)
                box.store(.success(page))
            } catch {
                box.store(.failure(error))
            }
        }
        let budget = TimeInterval(max(4, min(BookSourceRuntime.shared.jsTimeout - 2, 24)))
        let deadline = Date().addingTimeInterval(budget)
        while true {
            if Task.isCancelled {
                task.cancel()
                return nil
            }
            let remaining = deadline.timeIntervalSinceNow
            if remaining <= 0 {
                task.cancel()
                return nil
            }
            if semaphore.wait(timeout: .now() + min(0.05, remaining)) == .success {
                break
            }
        }
        return try? box.result()?.get()
        #else
        return nil
        #endif
    }

    private static func browserPayload(code: Int,
                                       body: String,
                                       url: String,
                                       result: String) -> String {
        let payload: [String: Any] = [
            "code": code,
            "body": body,
            "url": url,
            "result": result,
            "headers": [String: String]()
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: payload),
              let text = String(data: data, encoding: .utf8) else {
            return "{\"code\":-1,\"body\":\"\",\"url\":\"\",\"result\":\"\"}"
        }
        return text
    }

    private func inputProxy(_ js: JSContext) -> String {
        js.objectForKeyedSubscript("result")?.toString() ?? ""
    }

    /// `java.getString` 的选择器语义：终止符（text / textNodes / @attr）与普通 CSS 都要支持。
    static func selectorText(_ selector: String,
                             in document: HTMLDocument,
                             context: LegadoRuleContext? = nil) -> String {
        let trimmed = selector.trimmingCharacters(in: .whitespacesAndNewlines)
        if let context {
            let values = LegadoRuleEngine.values(trimmed, in: [document.root], context: context)
            if !values.isEmpty { return values.joined(separator: "\n") }
        }
        switch trimmed.lowercased() {
        case "text", "@text", "all":
            return document.root.textContent
        case "owntext", "textnodes", "@owntext":
            return document.root.ownText
        case "html", "@html":
            return document.root.innerHTML
        default:
            if trimmed.hasPrefix("@") {
                return document.root.attribute(String(trimmed.dropFirst())) ?? ""
            }
            return document.select(trimmed).map(\.textContent).joined()
        }
    }
}

private final class LegadoWebPageResultBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Result<WebContextRenderedPage, Error>?

    func store(_ result: Result<WebContextRenderedPage, Error>) {
        lock.lock()
        value = result
        lock.unlock()
    }

    func result() -> Result<WebContextRenderedPage, Error>? {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}
