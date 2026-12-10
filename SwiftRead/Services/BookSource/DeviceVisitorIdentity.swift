import Foundation

/// 书源请求头里的「访客身份」本地化。
///
/// 背景：部分书源（如墨阁阅读）把访客 ID 写死在 `header` 里，例如
/// `{"X-Moge-Visitor":"a0c6b1..."}`。服务端按这个 ID 计阅读额度，
/// 于是全站所有用户共用一份配额，很快就一起被限流（HTTP 429 /
/// `pace_visitor_hour`），表现为「正文永远取不到」。
///
/// 处理方式：把这类**写死的访客 ID** 替换成「本机生成、持久保存」的独立 ID，
/// 让每台设备有自己的额度。判定条件刻意收紧，避免误改正常书源：
/// - 头名必须命中访客类语义（visitor / device / client-id 等），
/// - 且值必须是**硬编码的字面量**（不含 `{{...}}` 模板、不以 `@js` 开头），
///   书源自己用脚本或变量生成的值一律不动。
///
/// 换源时按书源地址隔离：同一个站点的多个线路共用一份 ID（它们额度互通），
/// 不同站点互不影响。
enum DeviceVisitorIdentity {
    /// 视为「访客身份」的头名（小写比较，去分隔符后包含匹配）。
    private static let visitorHeaderKeys = [
        "x-moge-visitor", "x-visitor", "x-visitor-id", "visitor", "visitorid",
        "x-device-id", "x-deviceid", "device-id", "deviceid",
        "x-client-id", "x-clientid", "client-id", "clientid",
        "x-guest-id", "guest-id", "guestid"
    ]

    /// 变量键前缀：按站点归档，便于与书源自身变量区分。
    private static let variablePrefix = "__deviceVisitor."

    /// 把请求头里的硬编码访客 ID 换成本机 ID。其余头原样返回。
    static func applyingDeviceScope(to headers: [String: String],
                                    source: BookSource) -> [String: String] {
        guard !headers.isEmpty else { return headers }
        var result = headers
        for (key, value) in headers {
            guard isVisitorHeader(key), isLiteralIdentity(value) else { continue }
            result[key] = deviceVisitorID(for: source)
        }
        return result
    }

    /// 本机的访客 ID：首次生成后持久化，App 重启、换源重进都复用同一个。
    static func deviceVisitorID(for source: BookSource) -> String {
        let scope = scopeKey(for: source)
        let store = BookSourceVariableStore.shared
        let key = variablePrefix + "id"
        if let existing = store.variable(key, for: scope), existing.count >= 8 {
            return existing
        }
        let fresh = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        store.setVariable(fresh, key: key, for: scope)
        return fresh
    }

    /// 测试用：清掉某书源已生成的设备 ID（验证「清除后能重新获取」）。
    static func resetDeviceVisitorID(for source: BookSource) {
        BookSourceVariableStore.shared.removeVariable(variablePrefix + "id", for: scopeKey(for: source))
    }

    /// 同一站点的不同线路共用额度，按主机名归档；主机名取不到时退回书源地址。
    private static func scopeKey(for source: BookSource) -> String {
        if let host = URL(string: source.sourceURL)?.host, !host.isEmpty {
            return "deviceVisitor@" + host.lowercased()
        }
        return "deviceVisitor@" + source.sourceURL
    }

    private static func isVisitorHeader(_ key: String) -> Bool {
        let normalized = key.lowercased()
            .replacingOccurrences(of: "_", with: "-")
            .trimmingCharacters(in: .whitespaces)
        return visitorHeaderKeys.contains(normalized)
    }

    /// 只替换「写死的字面量」：模板（`{{...}}`）、脚本（`@js:` / `<js>`）交给书源自己算。
    private static func isLiteralIdentity(_ value: String) -> Bool {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 8 else { return false }
        if trimmed.contains("{{") || trimmed.contains("}}") { return false }
        let lower = trimmed.lowercased()
        if lower.hasPrefix("@js:") || lower.hasPrefix("<js>") || lower.hasPrefix("@webjs:") { return false }
        return true
    }
}
