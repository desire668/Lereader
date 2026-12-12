import Foundation

/// 网页上下文的地址与数据边界。
///
/// 书源是**外部输入**（用户可以导入任意 JSON），规则里的地址不能无条件相信。
/// 这里把「允许什么」收在一处，供主框架导航、同步请求回放、异步消息桥统一调用：
/// - 只允许 `http` / `https`：`file:` / `data:` / `javascript:` / 自定义 scheme
///   既可能读到本地文件，也可能触发 App 别的功能，一律拒绝；
/// - 默认拒绝本机与内网地址（localhost、127/8、10/8、172.16/12、192.168/16、
///   169.254/16、`*.local`、IPv6 回环与唯一本地地址）：网页脚本不该被用来探测用户局域网；
/// - 拒绝超长地址（> 4096 字符）：通常是脚本拼错的症状，放行只会白等一次超时。
///
/// 需要访问内网调试地址时，显式打开 `allowsLocalNetwork`（设置里没有暴露，
/// 仅供单测与排障使用，避免默认行为被悄悄放宽）。
struct WebContextSecurityPolicy: Equatable {
    var allowsLocalNetwork: Bool = false
    var maxURLLength: Int = 4096
    /// 允许的 scheme（小写）。
    var allowedSchemes: Set<String> = ["http", "https"]

    static let standard = WebContextSecurityPolicy()

    /// 规则地址是否允许发起请求。
    func allows(_ urlString: String) -> Bool {
        guard let url = URL(string: urlString) else { return false }
        return allows(url)
    }

    func allows(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(),
              allowedSchemes.contains(scheme) else { return false }
        guard let host = url.host?.lowercased(), !host.isEmpty else { return false }
        guard url.absoluteString.count <= maxURLLength else { return false }
        if allowsLocalNetwork { return true }
        return !Self.isPrivateHost(host)
    }

    /// 主框架导航是否允许（比请求校验更严：不允许跳到非 http(s) 页面）。
    func allowsNavigation(to url: URL) -> Bool {
        allows(url)
    }

    /// 本机 / 内网主机判定。
    static func isPrivateHost(_ host: String) -> Bool {
        let name = host.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        if name.isEmpty { return true }
        if name == "localhost" || name.hasSuffix(".localhost") { return true }
        if name.hasSuffix(".local") || name.hasSuffix(".internal") { return true }

        // IPv6：回环（::1）与唯一本地地址（fc00::/7）、链路本地（fe80::/10）。
        if name.contains(":") {
            if name == "::1" || name == "::" { return true }
            if name.hasPrefix("fc") || name.hasPrefix("fd") { return true }
            if name.hasPrefix("fe8") || name.hasPrefix("fe9") || name.hasPrefix("fea") || name.hasPrefix("feb") {
                return true
            }
            if name.hasPrefix("::ffff:") { return isPrivateHost(String(name.dropFirst(7))) }
            return false
        }

        let parts = name.split(separator: ".").map { Int($0) }
        guard parts.count == 4, parts.allSatisfy({ $0 != nil }) else { return false }
        let octets = parts.map { $0! }
        guard octets.allSatisfy({ (0...255).contains($0) }) else { return false }
        switch octets[0] {
        case 0, 10, 127: return true
        case 169: return octets[1] == 254
        case 172: return (16...31).contains(octets[1])
        case 192: return octets[1] == 168
        case 100: return (64...127).contains(octets[1])   // 运营商级 NAT
        default: return false
        }
    }

    /// 把响应体截断到上限，避免站点返回巨大页面把内存打爆（书源正文通常远小于此）。
    static func truncated(_ text: String, limit: Int = 4 * 1024 * 1024) -> String {
        guard text.utf8.count > limit else { return text }
        let data = Data(text.utf8.prefix(limit))
        return String(decoding: data, as: UTF8.self)
    }
}
