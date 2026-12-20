import Foundation

@main
struct NetworkTestHarness {
    static func main() async {
        guard CommandLine.arguments.count >= 2 else {
            print("usage: network-tests <base-url>")
            exit(2)
        }
        let base = CommandLine.arguments[1]
        let cookieDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("m18-net-mock-\(UUID().uuidString)", isDirectory: true)
        let cookieStore = BookSourceCookieStore(directory: cookieDirectory)
        let network = BookSourceNetwork(cookieStore: cookieStore)
        var passed = 0
        var failed = 0

        func check(_ name: String, _ actual: String, _ expected: String) {
            if actual == expected {
                passed += 1
            } else {
                failed += 1
                print("FAIL \(name): expected=\(expected) actual=\(actual)")
            }
        }

        func json(_ response: BookSourceResponse) -> [String: Any] {
            (try? JSONSerialization.jsonObject(with: Data(response.text.utf8))) as? [String: Any] ?? [:]
        }

        func headers(_ object: [String: Any]) -> [String: String] {
            (object["headers"] as? [String: String]) ?? [:]
        }

        func hex(_ data: Data) -> String {
            data.map { String(format: "%02x", $0) }.joined()
        }

        do {
            let response = try await network.fetch(
                urlString: base + "/echo",
                headers: ["X-Custom": "yes", "User-Agent": "UA-TEST", "Host": "ignored.example"],
                retry: 0,
                cookieScope: "scope:a")
            let object = json(response)
            let responseHeaders = headers(object)
            check("GET method", object["method"] as? String ?? "", "GET")
            check("GET custom header", responseHeaders["x-custom"] ?? "", "yes")
            check("GET source user-agent", responseHeaders["user-agent"] ?? "", "UA-TEST")
            check("GET Host not overridden", responseHeaders["host"] == "ignored.example" ? "bad" : "ok", "ok")
        } catch {
            check("GET request", "error:\(error)", "success")
        }

        do {
            let body = #"{"q":"中文"}"#
            let response = try await network.fetch(
                urlString: base + "/echo", method: "POST", body: body,
                headers: ["Content-Type": "application/json; charset=utf-8"],
                retry: 0)
            let object = json(response)
            check("POST JSON method", object["method"] as? String ?? "", "POST")
            check("POST JSON body",
                  String(data: Data(hexString: object["body_hex"] as? String ?? ""),
                         encoding: .utf8) ?? "",
                  body)
        } catch {
            check("POST JSON request", "error:\(error)", "success")
        }

        do {
            let form = "q=中文&p=2"
            let response = try await network.fetch(
                urlString: base + "/echo", method: "POST", body: form,
                headers: ["Content-Type": "application/x-www-form-urlencoded"],
                charset: "gbk", retry: 0)
            let object = json(response)
            let expectedHex = hex(BookSourceNetwork.encodedBody(
                form, contentType: "application/x-www-form-urlencoded", charset: "gbk") ?? Data())
            check("POST GBK 表单编码", object["body_hex"] as? String ?? "", expectedHex)
        } catch {
            check("POST GBK form request", "error:\(error)", "success")
        }

        do {
            _ = try await network.fetch(urlString: base + "/set-cookie",
                                        retry: 0, cookieScope: "scope:a")
            let a = try await network.fetch(urlString: base + "/echo",
                                            retry: 0, cookieScope: "scope:a")
            let b = try await network.fetch(urlString: base + "/echo",
                                            retry: 0, cookieScope: "scope:b")
            let aHeaders = headers(json(a))
            let bHeaders = headers(json(b))
            let aCookie = aHeaders["cookie"] ?? ""
            check("Cookie Set-Cookie 首条保存并回传",
                  aCookie.contains("sid=scope-a") ? "yes" : "no", "yes")
            check("Cookie 多 Set-Cookie 均保存",
                  aCookie.contains("theme=dark") ? "yes" : "no", "yes")
            check("Cookie 不同 scope 隔离", bHeaders["cookie"] ?? "", "")

            let override = try await network.fetch(
                urlString: base + "/echo",
                headers: ["Cookie": "sid=explicit"],
                retry: 0,
                cookieScope: "scope:a")
            let overrideCookie = headers(json(override))["cookie"] ?? ""
            check("Cookie 显式头覆盖同源库值",
                  overrideCookie.contains("sid=explicit")
                    && !overrideCookie.contains("sid=scope-a") ? "yes" : "no", "yes")
            check("Cookie 显式头保留其他库 Cookie",
                  overrideCookie.contains("theme=dark") ? "yes" : "no", "yes")
        } catch {
            check("Cookie scope request", "error:\(error)", "success")
        }

        do {
            _ = try await network.fetch(urlString: base + "/set-cookie",
                                        retry: 0, cookieScope: "image-source")
            let response = try await network.fetchBinary(
                urlString: base + "/image-check",
                headers: ["Referer": "https://cover.example/book/1"],
                cookieScope: "image-source")
            check("图片 Referer 与 Cookie 正常下载",
                  response.statusCode == 200 && response.data.starts(with: Data([0x89, 0x50, 0x4E, 0x47]))
                    ? "ok" : "failed", "ok")
        } catch {
            check("图片 Referer 与 Cookie 请求", "error:\(error)", "success")
        }

        do {
            let response = try await network.fetch(
                urlString: base + "/redirect302", method: "POST", body: "a=1",
                headers: ["Content-Type": "application/x-www-form-urlencoded"],
                retry: 0)
            let object = json(response)
            check("302 POST 转 GET", object["method"] as? String ?? "", "GET")
            check("302 不携带 POST 体", object["body_hex"] as? String ?? "", "")
            check("302 重定向链记录", "\(response.redirectChain.count)", "1")
        } catch {
            check("302 request", "error:\(error)", "success")
        }

        do {
            let response = try await network.fetch(
                urlString: base + "/redirect307", method: "POST", body: "a=1",
                headers: ["Content-Type": "application/x-www-form-urlencoded"],
                retry: 0, allowUnsafeMethodRetry: true)
            let object = json(response)
            check("307 保持 POST", object["method"] as? String ?? "", "POST")
            check("307 保持请求体", String(data: Data(hexString: object["body_hex"] as? String ?? ""),
                                          encoding: .utf8) ?? "", "a=1")
        } catch {
            check("307 request", "error:\(error)", "success")
        }

        do {
            let response = try await network.fetch(
                urlString: base + "/cross-redirect",
                headers: [
                    "Authorization": "Bearer SECRET",
                    "Cookie": "sid=SECRET",
                    "Referer": base + "/private/path?token=SECRET"
                ],
                retry: 0)
            let responseHeaders = headers(json(response))
            check("跨域重定向到达目标主机",
                  response.finalURL.host ?? "", "localhost")
            check("跨域重定向链记录",
                  response.redirectChain.first?.toURL.contains("localhost") == true ? "yes" : "no",
                  "yes")
            check("跨域重定向移除 Authorization",
                  responseHeaders["authorization"] == nil ? "removed" : "leaked", "removed")
            check("跨域重定向移除 Cookie",
                  responseHeaders["cookie"] == nil ? "removed" : "leaked", "removed")
            check("跨域重定向 Referer 仅 origin",
                  responseHeaders["referer"] ?? "", base)
        } catch {
            check("cross-origin redirect", "error:\(error)", "success")
        }

        do {
            _ = try await network.fetch(urlString: base + "/redirect403",
                                        headers: ["Authorization": "Bearer SECRET"],
                                        retry: 0)
            check("403 应抛错", "success", "error")
        } catch let error as BookSourceNetworkError {
            if case .httpResponse(let failure) = error {
                check("403 保留状态码", "\(failure.statusCode)", "403")
                check("403 保留重定向链", "\(failure.redirectChain.count)", "1")
                check("403 WAF 分类", failure.category.rawValue, "challenge")
                check("403 保留正文摘要",
                      failure.bodyExcerpt.contains("captcha") ? "yes" : "no", "yes")
                check("403 保留完整响应正文",
                      failure.responseBody?.contains("TAIL-MARKER") == true ? "yes" : "no",
                      "yes")
                check("403 保留 Content-Type",
                      failure.contentType?.contains("text/html") == true ? "yes" : "no", "yes")
                check("403 请求头已脱敏",
                      failure.requestHeaders.values.contains("Bearer SECRET") ? "leaked" : "safe",
                      "safe")
            } else {
                check("403 错误类型", "\(error)", "httpResponse")
            }
        } catch {
            check("403 unexpected error", "\(error)", "httpResponse")
        }

        do {
            _ = try await network.fetch(urlString: base + "/status429", retry: 0)
            check("429 应抛错", "success", "error")
        } catch let error as BookSourceNetworkError {
            check("429 状态码", "\(error.statusCode ?? -1)", "429")
            check("429 Retry-After", "\(error.retryAfterSeconds ?? -1)", "0")
        } catch {
            check("429 unexpected error", "\(error)", "httpResponse")
        }

        do {
            _ = try await network.fetch(urlString: base + "/status403", retry: 0)
            check("普通 403 应抛错", "success", "error")
        } catch let error as BookSourceNetworkError {
            if case .httpResponse(let failure) = error {
                check("普通 403 不冒充 WAF 挑战",
                      failure.category.rawValue, "forbidden")
                check("普通 403 保留验证码正文",
                      failure.bodyExcerpt.contains("captcha") ? "yes" : "no", "yes")
            } else {
                check("普通 403 错误类型", "\(error)", "httpResponse")
            }
        } catch {
            check("普通 403 unexpected error", "\(error)", "httpResponse")
        }

        do {
            let response = try await network.fetch(
                urlString: base + "/flaky?case=get", retry: 1)
            check("GET 503 有限重试成功", "\(response.statusCode)", "200")
        } catch {
            check("GET 503 retry", "error:\(error)", "success")
        }

        do {
            let response = try await network.fetch(
                urlString: base + "/flaky429", retry: 1)
            check("GET 429 有限重试成功", "\(response.statusCode)", "200")
        } catch {
            check("GET 429 retry", "error:\(error)", "success")
        }

        do {
            _ = try await network.fetch(
                urlString: base + "/flaky-post?case=no-retry",
                method: "POST", body: "a=1", retry: nil)
            check("POST 默认不重试 503", "success", "error")
        } catch let error as BookSourceNetworkError {
            check("POST 默认不重试保留 503", "\(error.statusCode ?? -1)", "503")
        } catch {
            check("POST no retry unexpected", "\(error)", "httpResponse")
        }

        do {
            let response = try await network.fetch(
                urlString: base + "/flaky-post?case=retry",
                method: "POST", body: "a=1", retry: 1,
                allowUnsafeMethodRetry: true)
            check("只读调用方可允许 POST 重试", "\(response.statusCode)", "200")
        } catch {
            check("POST explicit retry", "error:\(error)", "success")
        }

        do {
            _ = try await network.fetch(urlString: base + "/redirect-loop", retry: 0)
            check("无限重定向应失败", "success", "error")
        } catch let error as BookSourceNetworkError {
            if case .redirectFailed = error {
                check("无限重定向分类", "redirect", "redirect")
            } else {
                check("无限重定向分类", "\(error)", "redirect")
            }
        } catch {
            check("无限重定向 unexpected", "\(error)", "redirectFailed")
        }

        do {
            let response = try await network.fetch(urlString: base + "/gbk", retry: 0)
            check("GBK 响应解码", response.text, "中文GBK")
        } catch {
            check("GBK request", "error:\(error)", "success")
        }

        do {
            _ = try await network.fetch(urlString: base + "/empty", retry: 0)
            check("204 空响应应抛错", "success", "error")
        } catch let error as BookSourceNetworkError {
            if case .emptyResponse = error {
                check("空响应分类", "empty", "empty")
            } else {
                check("空响应分类", "\(error)", "empty")
            }
        } catch {
            check("empty unexpected", "\(error)", "emptyResponse")
        }

        do {
            _ = try await network.fetch(urlString: base + "/drop", retry: 0)
            check("连接中断应失败", "success", "error")
        } catch let error as BookSourceNetworkError {
            switch error {
            case .connectionLost: check("连接中断分类", "connectionLost", "connectionLost")
            case .transport: check("连接中断分类", "transport", "connectionLost")
            default: check("连接中断分类", "\(error)", "connectionLost")
            }
        } catch {
            check("drop unexpected", "\(error)", "connectionLost")
        }

        do {
            let response = try await network.fetch(
                urlString: base + "/slow", timeout: 5, retry: 0)
            check("慢请求准备", "\(response.statusCode)", "200")
        } catch {
            check("slow request setup", "error:\(error)", "success")
        }

        do {
            _ = try await network.fetch(urlString: base + "/slow?timeout=1", timeout: 1, retry: 0)
            check("请求超时应失败", "success", "error")
        } catch let error as BookSourceNetworkError {
            if case .timeout = error {
                check("请求超时分类", "timeout", "timeout")
            } else {
                check("请求超时分类", "\(error)", "timeout")
            }
        } catch {
            check("请求超时 unexpected", "\(error)", "timeout")
        }

        let cancelled = Task { () -> Bool in
            do {
                _ = try await network.fetch(urlString: base + "/slow?cancel=1",
                                            timeout: 5, retry: 0)
                return false
            } catch let error as BookSourceNetworkError {
                if case .cancelled = error { return true }
                return false
            } catch {
                return false
            }
        }
        try? await Task.sleep(nanoseconds: 80_000_000)
        cancelled.cancel()
        let didCancel = await cancelled.value
        check("请求取消分类", didCancel ? "cancelled" : "not-cancelled", "cancelled")

        await withTaskGroup(of: Bool.self) { group in
            for index in 0..<12 {
                group.addTask {
                    do {
                        let response = try await network.fetch(
                            urlString: base + "/echo",
                            headers: ["X-Request": "\(index)"],
                            retry: 0,
                            cookieScope: "parallel:\(index)")
                        let object = (try? JSONSerialization.jsonObject(
                            with: Data(response.text.utf8))) as? [String: Any]
                        let responseHeaders = object?["headers"] as? [String: String]
                        return responseHeaders?["x-request"] == "\(index)"
                    } catch {
                        return false
                    }
                }
            }
            var allOK = true
            for await ok in group { allOK = allOK && ok }
            check("并发请求头上下文隔离", allOK ? "isolated" : "polluted", "isolated")
        }

        try? FileManager.default.removeItem(at: cookieDirectory)
        print("结果：\(passed) 通过，\(failed) 失败")
        exit(failed == 0 ? 0 : 1)
    }
}

private extension Data {
    init(hexString: String) {
        var bytes: [UInt8] = []
        var index = hexString.startIndex
        while index < hexString.endIndex {
            let next = hexString.index(index, offsetBy: 2, limitedBy: hexString.endIndex) ?? hexString.endIndex
            let byte = String(hexString[index..<next])
            bytes.append(UInt8(byte, radix: 16) ?? 0)
            index = next
        }
        self.init(bytes)
    }
}
