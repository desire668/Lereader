import Foundation
import JavaScriptCore

struct BookSourceResponse {
    let data: Data
    let text: String
    let finalURL: URL
    let statusCode: Int
}

enum BookSourceNetworkError: LocalizedError {
    case invalidURL(String)
    case httpStatus(Int)
    case emptyResponse
    case decodingFailed
    case transport(String)
    case timeout

    var errorDescription: String? {
        switch self {
        case .invalidURL(let s): return "无效的地址：\(s)"
        case .httpStatus(let code): return "服务器返回 HTTP \(code)"
        case .emptyResponse: return "服务器返回了空内容"
        case .decodingFailed: return "无法解码响应内容（编码不受支持）"
        case .transport(let m): return "网络请求失败：\(m)"
        case .timeout: return "网络请求超时"
        }
    }
}

/// 书源统一网络层：负责请求头、Cookie、GET/POST、编码识别、超时与重定向。
final class BookSourceNetwork {
    static let shared = BookSourceNetwork()

    private let session: URLSession
    private let cookieStorage = HTTPCookieStorage.shared

    private init() {
        let config = URLSessionConfiguration.default
        // 会话级兜底：各请求会按用途（搜索/目录/正文）覆盖 per-request 超时，
        // 这里取最大值保证配置永远不会被会话级设置提前掐断。
        let timeout = TimeInterval(max(BookSourceRuntime.shared.searchTimeout,
                                       BookSourceRuntime.shared.contentTimeout))
        config.timeoutIntervalForRequest = timeout
        config.timeoutIntervalForResource = timeout + 10
        config.httpShouldSetCookies = true
        config.httpCookieAcceptPolicy = .always
        config.httpCookieStorage = .shared
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        session = URLSession(configuration: config)
    }

    /// 书源请求。`charset` 来自书源规则里的编码声明（如 gb2312）。
    /// `bodyData` 为原始字节请求体（java.net.URL 垫片的二进制 POST），优先于 `body`。
    /// `timeout`：本次请求的超时秒数；缺省取正文超时（阅读链路的主体），
    /// 搜索/目录调用方显式传入各自设置，保证三类超时分别真实生效。
    func fetch(urlString: String,
               method: String = "GET",
               body: String? = nil,
               bodyData: Data? = nil,
               headers: [String: String] = [:],
               charset: String? = nil,
               referer: String? = nil,
               timeout: Int? = nil,
               allowChallengeRetry: Bool = true) async throws -> BookSourceResponse {
        guard let url = Self.makeURL(urlString) else {
            throw BookSourceNetworkError.invalidURL(urlString)
        }
        var request = URLRequest(url: url)
        request.httpMethod = method.uppercased() == "POST" ? "POST" : "GET"
        request.timeoutInterval = TimeInterval(timeout ?? BookSourceRuntime.shared.contentTimeout)

        var merged = headers
        // UA 兜底：书源没写 User-Agent 时给一个，避免部分站点直接 403。
        //
        // 刻意**不用**完整的 Safari UA（`...Version/17.0 Mobile/15E148 Safari/604.1`）：
        // 有些站点（墨阁阅读等）会校验「UA 声称是 Safari」与「TLS 指纹不是浏览器」
        // 的矛盾，一旦不符就对搜索/目录/正文一律返回 429，表现为整站取不到内容。
        // 用不带浏览器标识的通用 UA，既满足「有 UA」的站点，也不会触发这类判定。
        if merged.keys.first(where: { $0.lowercased() == "user-agent" }) == nil {
            merged["User-Agent"] = "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X)"
        }
        if let referer, merged.keys.first(where: { $0.lowercased() == "referer" }) == nil {
            merged["Referer"] = referer
        }
        for (key, value) in merged {
            request.setValue(value, forHTTPHeaderField: key)
        }
        if let bodyData, request.httpMethod == "POST" {
            // 二进制请求体（jsLib 的 java.net.URL 垫片）：原样发送，不做任何编码转换。
            request.httpBody = bodyData
            if request.value(forHTTPHeaderField: "Content-Type") == nil {
                request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
            }
        } else if let body, request.httpMethod == "POST" {
            // 中文站点的搜索表单常要求 GBK 编码的请求体，用 UTF-8 提交会得到空结果。
            let encoding = Self.encoding(forName: charset)
            if encoding != .utf8 {
                request.httpBody = Self.percentEncodedForm(body, encoding: encoding)
                if request.value(forHTTPHeaderField: "Content-Type") == nil {
                    request.setValue("application/x-www-form-urlencoded; charset=\(charset ?? "utf-8")",
                                     forHTTPHeaderField: "Content-Type")
                }
            } else {
                request.httpBody = body.data(using: .utf8)
                if request.value(forHTTPHeaderField: "Content-Type") == nil {
                    request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
                }
            }
        }

        do {
            let (data, response) = try await session.data(for: request)
            if let http = response as? HTTPURLResponse, !(200..<400).contains(http.statusCode) {
                throw BookSourceNetworkError.httpStatus(http.statusCode)
            }
            guard !data.isEmpty else { throw BookSourceNetworkError.emptyResponse }
            let finalURL = response.url ?? url
            let text = Self.decode(data, charset: charset, response: response)

            // 部分站点先返回一段「设置 cookie 再 reload」的挑战页（中文站很常见）。
            // 这不是登录验证，而是站点自己的反爬脚本，按其脚本算出的 cookie 重试一次即可。
            if allowChallengeRetry, Self.isCookieChallenge(text),
               let cookies = Self.solveCookieChallenge(text, url: finalURL), !cookies.isEmpty {
                Self.store(cookies: cookies, url: finalURL)
                return try await fetch(urlString: urlString, method: method, body: body,
                                       bodyData: bodyData,
                                       headers: headers, charset: charset, referer: referer,
                                       allowChallengeRetry: false)
            }

            return BookSourceResponse(data: data, text: text, finalURL: finalURL,
                                      statusCode: (response as? HTTPURLResponse)?.statusCode ?? 200)
        } catch let error as BookSourceNetworkError {
            throw error
        } catch let error as URLError where error.code == .timedOut {
            throw BookSourceNetworkError.timeout
        } catch {
            throw BookSourceNetworkError.transport(error.localizedDescription)
        }
    }

    // MARK: - Cookie 挑战页

    /// 判断是否是「设置 cookie 后 reload」的挑战页。
    static func isCookieChallenge(_ html: String) -> Bool {
        guard html.utf8.count < 4000 else { return false }
        let lower = html.lowercased()
        return lower.contains("document.cookie") && lower.contains("location.reload")
    }

    /// 执行页面自带的 cookie 脚本，取出要写入的键值。
    ///
    /// 只做「把站点自己的脚本文本跑一遍」这件事，不构造任何伪造凭据，
    /// 也不绕过登录状态；算不出来就返回 nil，由上层按站点拦截处理。
    static func solveCookieChallenge(_ html: String, url: URL) -> [String: String]? {
        guard let scriptStart = html.range(of: "<script>"),
              let scriptEnd = html.range(of: "</script>", range: scriptStart.upperBound..<html.endIndex) else {
            return nil
        }
        let code = String(html[scriptStart.upperBound..<scriptEnd.lowerBound])
        guard let js = JSContext() else { return nil }

        // 用一个最小的 document/location 垫片承接脚本写入的 cookie，
        // 不能按 `;` 正则切分——cookie 值本身常带 `; expires=` 这类属性。
        js.evaluateScript("""
        var __cookies = [];
        var __body = { innerHTML: '' };
        var document = { body: __body, cookie: '' };
        Object.defineProperty(document, 'cookie', {
            get: function () { return __cookies.join('; '); },
            set: function (v) { __cookies.push(String(v)); }
        });
        var location = { reload: function () {}, href: '', replace: function () {} };
        var window = this;
        """)
        js.evaluateScript(code)

        guard let raw = js.objectForKeyedSubscript("__cookies")?.toArray() as? [String] else { return nil }
        var cookies: [String: String] = [:]
        for item in raw {
            // 一条 Set-Cookie 形如 `name=value; expires=...; path=/`，只取第一段。
            let head = item.components(separatedBy: ";").first ?? item
            guard let equals = head.firstIndex(of: "=") else { continue }
            let name = String(head[..<equals]).trimmingCharacters(in: .whitespaces)
            let value = String(head[head.index(after: equals)...]).trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty, !value.isEmpty else { continue }
            cookies[name] = value
        }
        return cookies.isEmpty ? nil : cookies
    }

    static func store(cookies: [String: String], url: URL) {
        guard let host = url.host else { return }
        for (name, value) in cookies {
            var properties: [HTTPCookiePropertyKey: Any] = [
                .name: name,
                .value: value,
                .domain: host,
                .path: "/",
            ]
            properties[.expires] = Date().addingTimeInterval(86_400)
            if let cookie = HTTPCookie(properties: properties) {
                HTTPCookieStorage.shared.setCookie(cookie)
            }
        }
    }

    /// 同步请求（供 JS 的 `java.ajax` 使用，必须在后台线程调用）。
    func fetchSync(urlString: String,
                   headers: [String: String] = [:],
                   charset: String? = nil) throws -> String {
        try fetchSyncResponse(urlString: urlString, headers: headers, charset: charset).text
    }

    /// 同步请求并返回完整响应（`java.get/post` 需要状态码与正文）。
    func fetchSyncResponse(urlString: String,
                           method: String = "GET",
                           body: String? = nil,
                           bodyData: Data? = nil,
                           headers: [String: String] = [:],
                           charset: String? = nil,
                           referer: String? = nil) throws -> BookSourceResponse {
        var result: Result<BookSourceResponse, Error>?
        let semaphore = DispatchSemaphore(value: 0)
        Task.detached {
            do {
                let response = try await BookSourceNetwork.shared.fetch(urlString: urlString,
                                                                        method: method,
                                                                        body: body,
                                                                        bodyData: bodyData,
                                                                        headers: headers,
                                                                        charset: charset,
                                                                        referer: referer)
                result = .success(response)
            } catch {
                result = .failure(error)
            }
            semaphore.signal()
        }
        // 必须带超时：JS 里的 java.ajax 是同步调用的，站点无响应时不能把执行线程永久挂住。
        // JS 里的同步请求比普通请求多给 5 秒余量，但同样受「超时时间」设置支配。
        let syncTimeout = TimeInterval(max(BookSourceRuntime.shared.searchTimeout,
                                           BookSourceRuntime.shared.contentTimeout)) + 5
        if semaphore.wait(timeout: .now() + syncTimeout) == .timedOut {
            throw BookSourceNetworkError.timeout
        }
        switch result {
        case .success(let response): return response
        case .failure(let error): throw error
        case .none: throw BookSourceNetworkError.transport("请求未完成")
        }
    }

    // MARK: - URL / 编码

    /// 兼容带反斜杠的复制文本（`https\://host\/path`），但只在确实不是合法 URL 时处理。
    static func makeURL(_ raw: String) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let url = URL(string: trimmed), url.scheme != nil { return url }
        let unescaped = unescapeMarkdown(trimmed)
        if unescaped != trimmed, let url = URL(string: unescaped), url.scheme != nil { return url }
        // 没有 scheme 时按相对地址补全，交由调用方拼接。
        return nil
    }

    /// 仅去掉 Markdown 转义形式（`\:` `\/` `\.` `\?` `\=`），不动其它反斜杠，避免破坏参数内容。
    static func unescapeMarkdown(_ text: String) -> String {
        var result = ""
        var iterator = text.makeIterator()
        while let ch = iterator.next() {
            if ch == "\\" {
                if let next = iterator.next() {
                    if ":/ .?=&".contains(next) {
                        result.append(next)
                    } else {
                        result.append(ch)
                        result.append(next)
                    }
                } else {
                    result.append(ch)
                }
            } else {
                result.append(ch)
            }
        }
        return result
    }

    static func resolve(_ path: String, base: URL) -> String {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("http://") || trimmed.hasPrefix("https://") { return trimmed }
        if trimmed.hasPrefix("//") { return (base.scheme ?? "https") + ":" + trimmed }
        return URL(string: trimmed, relativeTo: base)?.absoluteString ?? trimmed
    }

    static func decode(_ data: Data, charset: String?, response: URLResponse?) -> String {
        if let charset, let text = decode(data, encodingName: charset) { return text }
        if let response = response as? HTTPURLResponse,
           let name = response.textEncodingName,
           let text = decode(data, encodingName: name) {
            return text
        }
        // 优先 UTF-8，失败后按常见中文编码回退。
        if let text = String(data: data, encoding: .utf8) { return text }
        if let text = decode(data, encodingName: "gb18030") { return text }
        return String(decoding: data, as: UTF8.self)
    }

    /// 表单体百分号编码：按目标字符集编码字节后再转义，保留 `&` `=` 分隔符。
    static func percentEncodedForm(_ body: String, encoding: String.Encoding) -> Data? {
        var output = ""
        for pair in body.components(separatedBy: "&") {
            if !output.isEmpty { output += "&" }
            let parts = pair.components(separatedBy: "=")
            var converted: [String] = []
            for part in parts {
                let data = part.data(using: encoding) ?? Data(part.utf8)
                var encoded = ""
                for byte in data {
                    let scalar = Character(UnicodeScalar(byte))
                    if byte < 128, scalar.isLetter || scalar.isNumber
                        || "-._~*".contains(scalar) {
                        encoded.append(scalar)
                    } else if byte == 32 {
                        encoded += "+"
                    } else {
                        encoded += String(format: "%%%02X", byte)
                    }
                }
                converted.append(encoded)
            }
            output += converted.joined(separator: "=")
        }
        return output.data(using: .utf8)
    }

    static func encoding(forName name: String?) -> String.Encoding {
        guard let name else { return .utf8 }
        let lower = name.lowercased()
        switch lower {
        case "gb2312", "gbk", "gb18030", "gb_2312-80":
            let cf = CFStringConvertEncodingToNSStringEncoding(
                CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue))
            return String.Encoding(rawValue: cf)
        case "big5", "big-5":
            let cf = CFStringConvertEncodingToNSStringEncoding(
                CFStringEncoding(CFStringEncodings.big5.rawValue))
            return String.Encoding(rawValue: cf)
        default:
            return .utf8
        }
    }

    static func decode(_ data: Data, encodingName: String) -> String? {
        let name = encodingName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let cfEncoding: CFStringEncoding
        switch name {
        case "gb2312", "gbk", "gb18030", "gb_2312-80":
            cfEncoding = CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)
        case "big5", "big-5":
            cfEncoding = CFStringEncoding(CFStringEncodings.big5.rawValue)
        case "utf-8", "utf8":
            return String(data: data, encoding: .utf8)
        case "unicode", "utf-16", "utf16":
            return String(data: data, encoding: .utf16)
        case "iso-8859-1", "latin1":
            return String(data: data, encoding: .isoLatin1)
        default:
            return String(data: data, encoding: .utf8)
        }
        let encoding = CFStringConvertEncodingToNSStringEncoding(cfEncoding)
        return String(data: data, encoding: String.Encoding(rawValue: encoding))
    }
}
