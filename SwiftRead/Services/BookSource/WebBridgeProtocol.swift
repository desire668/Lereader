import Foundation

/// 网页上下文里由脚本发起的一次原生请求（`java.ajax` / `java.get` / `java.post`）。
///
/// `raw` 原样保留脚本传入的字符串：它是「地址」或「地址 + `,{...}` 选项块」，
/// 由 `LegadoRequestSpec.parse` 统一解析。缓存键也用原串，
/// 这样页面侧（JS）与原生侧（Swift）不需要各自实现一套地址规范化就能对齐。
struct WebBridgeRequest: Equatable, Hashable {
    enum Kind: String, Equatable, Hashable {
        case ajax
        case get
        case post
    }

    let kind: Kind
    /// 脚本传入的原始描述（`url` 或 `url,{"method":"POST","body":"..."}`）。
    let raw: String

    init(kind: Kind = .ajax, raw: String) {
        self.kind = kind
        self.raw = raw
    }

    var trimmedRaw: String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// 缓存键：动作 + 原始描述。同一描述只请求一次。
    var cacheKey: String {
        "\(kind.rawValue)\u{1f}\(trimmedRaw)"
    }

    var isEmpty: Bool { trimmedRaw.isEmpty }
}

/// 一次原生请求的结果（注入回页面供同步回放使用）。
struct WebBridgeResponse: Equatable {
    var code: Int
    var body: String
    var headers: [String: String]
    var error: String?

    init(code: Int = 0, body: String = "", headers: [String: String] = [:], error: String? = nil) {
        self.code = code
        self.body = body
        self.headers = headers
        self.error = error
    }

    static let failed = WebBridgeResponse(code: -1, body: "", headers: [:], error: "请求失败")
    static let timeout = WebBridgeResponse(code: -1, body: "", headers: [:], error: "请求超时")

    /// 注入到页面 `__sr.cache` 的 JSON 形态。
    var cacheEntry: [String: Any] {
        var entry: [String: Any] = ["code": code, "body": body, "headers": headers]
        if let error { entry["error"] = error }
        return entry
    }
}

/// 页面脚本执行后回传的「信封」。
///
/// 不能只回传一个字符串：一轮同步脚本可能
/// 1) 需要原生补发若干请求（`pending`）；
/// 2) 写入了书源变量（`puts`）；
/// 3) 写入了 Cookie（`setCookies`）；
/// 4) 抛了异常（`error`）。
/// 这些语义必须在同一份结果里原子地交回原生，否则「脚本成功但变量丢失」
/// 或「变量写进了一半」这类问题会静默发生。
struct WebScriptEnvelope {
    /// 结果值的类型：string / scalar / html / array / json / empty。
    var kind: String
    /// 字符串结果，或数组结果的元素（按顺序，尚未拼接）。
    var value: Any?
    var pending: [WebBridgeRequest]
    var puts: [String: String]
    var removes: [String]
    var setCookies: [WebCookieWrite]
    var logs: [String]
    var error: String?
    var round: Int

    init(kind: String = "empty",
         value: Any? = nil,
         pending: [WebBridgeRequest] = [],
         puts: [String: String] = [:],
         removes: [String] = [],
         setCookies: [WebCookieWrite] = [],
         logs: [String] = [],
         error: String? = nil,
         round: Int = 1) {
        self.kind = kind
        self.value = value
        self.pending = pending
        self.puts = puts
        self.removes = removes
        self.setCookies = setCookies
        self.logs = logs
        self.error = error
        self.round = round
    }

    /// 规则输出文本。
    ///
    /// - 数组 → 每项一行（漫画图片列表、多地址规则都是这种形态）；
    /// - JSON → 原始 JSON 文本（`@webjs` 返回对象时由调用方决定怎么解析）；
    /// - 其他 → 字符串。
    var text: String {
        switch kind {
        case "array":
            let items = (value as? [Any]) ?? []
            return items.map(Self.text(of:)).joined(separator: "\n")
        case "json":
            guard let value else { return "" }
            return Self.jsonString(value)
        default:
            return Self.text(of: value)
        }
    }

    static func text(of value: Any?) -> String {
        switch value {
        case nil, is NSNull:
            return ""
        case let string as String:
            return string
        case let array as [Any]:
            return array.map { text(of: $0) }.joined(separator: "\n")
        case let number as NSNumber:
            return number.stringValue
        case let dict as [String: Any]:
            return jsonString(dict)
        default:
            return "\(value!)"
        }
    }

    static func jsonString(_ value: Any) -> String {
        guard JSONSerialization.isValidJSONObject(value),
              let data = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]),
              let text = String(data: data, encoding: .utf8) else {
            return "\(value)"
        }
        return text
    }
}

/// 脚本通过 `java.setCookie(url, value)` 写入的一条凭证。
struct WebCookieWrite: Equatable {
    let url: String
    let value: String
}

/// 页面 ↔ 原生 的协议编解码。
enum WebBridgeProtocol {

    static let handlerName = "swiftreadWebContext"
    /// 单条原生请求的超时（秒）。
    static let callTimeout: TimeInterval = 12

    /// 解析脚本侧发来的调用（`postMessage({action, payload})`）。
    ///
    /// 返回 nil 表示消息不可识别，必须回一个明确的错误而不是静默丢弃：
    /// 静默会让页面侧 Promise 永远 pending，规则整体卡到超时。
    static func decodeRequest(_ body: Any) -> WebBridgeRequest? {
        guard let dict = body as? [String: Any] else { return nil }
        let action = (dict["action"] as? String)?.lowercased() ?? "ajax"
        let payload = dict["payload"]
        let raw: String
        if let text = payload as? String {
            raw = text
        } else if let spec = payload as? [String: Any] {
            raw = (spec["raw"] as? String) ?? ""
        } else {
            raw = ""
        }
        guard !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        let kind: WebBridgeRequest.Kind
        switch action {
        case "get", "getasync": kind = .get
        case "post", "postasync": kind = .post
        default: kind = .ajax
        }
        return WebBridgeRequest(kind: kind, raw: raw)
    }

    /// 原生 → 页面的应答 JSON。
    static func encode(response: WebBridgeResponse) -> [String: Any] {
        var payload: [String: Any] = [
            "code": response.code,
            "body": response.body,
            "headers": response.headers
        ]
        if let error = response.error { payload["error"] = error }
        return payload
    }

    /// 解码页面回传的执行信封。类型不合法时返回 nil（调用方按脚本失败处理）。
    static func decodeEnvelope(_ value: Any?) -> WebScriptEnvelope? {
        guard let dict = value as? [String: Any] else { return nil }
        var envelope = WebScriptEnvelope()
        envelope.kind = (dict["kind"] as? String) ?? "empty"
        envelope.value = dict["value"]
        envelope.error = dict["error"] as? String
        envelope.round = (dict["round"] as? NSNumber)?.intValue ?? 1
        envelope.logs = (dict["logs"] as? [String]) ?? []
        if let puts = dict["puts"] as? [String: String] {
            envelope.puts = puts
        } else if let puts = dict["puts"] as? [String: Any] {
            envelope.puts = puts.reduce(into: [:]) { $0[$1.key] = "\($1.value)" }
        }
        envelope.removes = (dict["removes"] as? [String]) ?? []
        envelope.pending = ((dict["pending"] as? [[String: Any]]) ?? []).compactMap { item in            let raw = (item["raw"] as? String) ?? ""
            guard !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            let kind = WebBridgeRequest.Kind(rawValue: (item["kind"] as? String) ?? "ajax") ?? .ajax
            return WebBridgeRequest(kind: kind, raw: raw)
        }
        envelope.setCookies = ((dict["setCookies"] as? [[String: Any]]) ?? []).compactMap { item in
            guard let url = item["url"] as? String, let value = item["value"] as? String else { return nil }
            return WebCookieWrite(url: url, value: value)
        }
        return envelope
    }
}

/// 单次桥调用的超时判定（纯值类型，测试无需真实等待）。
struct WebBridgeDeadline: Equatable {
    let startedAt: Date
    let timeout: TimeInterval

    func remaining(at now: Date = Date()) -> TimeInterval {
        max(0, timeout - now.timeIntervalSince(startedAt))
    }

    func isExpired(at now: Date = Date()) -> Bool {
        remaining(at: now) <= 0
    }
}

/// 异步回调和超时的统一登记处。
///
/// 关键约束：**每个续体只能 resume 一次**。WKWebView 的回调与本地超时计时器会竞争，
/// 谁先到谁完成，后到者必须被忽略——否则会 “SWIFT TASK CONTINUATION MISUSE” 崩溃。
final class WebPendingBridgeCalls {
    private struct Call {
        var deadline: WebBridgeDeadline
        var reply: (WebBridgeResponse) -> Void
    }

    private let lock = NSLock()
    private var calls: [String: Call] = [:]
    private var finished = Set<String>()
    private(set) var completedCount = 0
    private(set) var timeoutCount = 0

    var pendingCount: Int {
        lock.lock(); defer { lock.unlock() }
        return calls.count
    }

    /// 登记一次调用。同一 id 重复登记返回 false。
    @discardableResult
    func register(id: String,
                  deadline: WebBridgeDeadline,
                  reply: @escaping (WebBridgeResponse) -> Void) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard calls[id] == nil, !finished.contains(id) else { return false }
        calls[id] = Call(deadline: deadline, reply: reply)
        return true
    }

    /// 完成一次调用。已完成后到者返回 false（被忽略）。
    @discardableResult
    func finish(id: String, response: WebBridgeResponse) -> Bool {
        lock.lock()
        guard let call = calls.removeValue(forKey: id) else {
            lock.unlock()
            return false
        }
        finished.insert(id)
        completedCount += 1
        lock.unlock()
        call.reply(response)
        return true
    }

    /// 到期未返回的调用按超时完成，返回被超时的 id。
    @discardableResult
    func expire(at now: Date = Date()) -> [String] {
        lock.lock()
        let expiredIDs = calls.filter { $0.value.deadline.isExpired(at: now) }.map(\.key)
        let expired = expiredIDs.compactMap { calls.removeValue(forKey: $0) }
        for id in expiredIDs { finished.insert(id) }
        timeoutCount += expired.count
        lock.unlock()
        for call in expired { call.reply(.timeout) }
        return expiredIDs
    }
}

/// 同步脚本的「记录 → 回放」决策。
///
/// 背景：阅读 3.0 的 `java.ajax` 是**同步**调用，而 WKWebView 的原生消息桥只能是异步的。
/// 这里用两段式解决：
/// 1. 第一轮：脚本里的 `java.ajax` 拿不到数据，只把请求记进 `pending`；
/// 2. 原生按 `pending` 把响应取回来注入缓存，再重跑同一段脚本——这一轮 `java.ajax`
///    直接命中缓存，同步语义成立。
/// 地址依赖上一轮响应的脚本最多再迭代一轮（上限 `maxRounds`）；仍不收敛就如实失败，
/// 提示改用 `await java.ajaxAsync`，不做假成功。
enum WebReplayPlanner {
    /// 最多执行轮数（含首轮）。
    static let maxRounds = 3
    /// 单轮最多补发的请求数：防止脚本 for 循环里拼出上百个地址把网络打满。
    static let maxRequestsPerRound = 12

    enum Step: Equatable {
        /// 没有待补请求，脚本已收敛。
        case finished
        /// 需要补发这些请求后重跑。
        case fetch([WebBridgeRequest])
        /// 无法在限额内收敛，附带用户可读原因。
        case exhausted(String)
    }

    static func step(pending: [WebBridgeRequest],
                     cache: [String: WebBridgeResponse],
                     round: Int) -> Step {
        var seen = Set<String>()
        var missing: [WebBridgeRequest] = []
        for request in pending where !request.isEmpty {
            guard seen.insert(request.cacheKey).inserted else { continue }
            if cache[request.cacheKey] != nil { continue }
            missing.append(request)
        }
        if missing.isEmpty { return .finished }
        if round >= maxRounds {
            return .exhausted("网页规则里的同步请求在 \(maxRounds) 轮内没有收敛（地址依赖上一次响应），请改用 await java.ajaxAsync")
        }
        if missing.count > maxRequestsPerRound {
            return .exhausted("网页规则单轮发起 \(missing.count) 个同步请求，超过上限 \(maxRequestsPerRound)")
        }
        return .fetch(missing)
    }
}
