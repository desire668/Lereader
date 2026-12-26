import Foundation
import JavaScriptCore
import CryptoKit
import Compression
import CommonCrypto
import CoreGraphics
import ImageIO

/// 阅读 3.0 书源 jsLib 的 Java 运行时垫片。
///
/// 大量 APP 接口型书源（七猫 / 番茄 / 酷狗等）的 jsLib 直接使用 Rhino 的
/// `Packages.java.*` 互操作：MessageDigest 签名、javax.crypto AES、BigInteger
/// DH 密钥交换、java.util.Base64、java.net.URL 自带 HTTP 等。JavaScriptCore
/// 没有这些运行时，不垫就会在 jsLib 加载阶段抛 ReferenceError/TypeError，
/// 表现为「searchUrl 脚本没有返回地址」「解析 0 结果」。
///
/// 约定：JS 侧的「字节数组」一律是 0–255 的普通数组；Java byte 的有符号语义
/// 由源码自己的 `& 0xff` 兼容。
enum LegadoJavaRuntime {

    // MARK: - 安装

    /// 先跑 JS 垫片（建立命名空间与 API），再挂原生桥，最后书源 jsLib 才能安全求值。
    static func install(in js: JSContext, source: BookSource?) {
        js.evaluateScript(prelude)
        installNativeBridges(in: js, source: source)
    }

    // MARK: - 原生桥

    private static func installNativeBridges(in js: JSContext, source: BookSource?) {
        guard let java = js.objectForKeyedSubscript("java") else { return }

        // JS→Swift 字节转换必须手工做：JSC 的自动 [Int] 桥接在元素为 double
        // （如 charCodeAt 返回值）或 NSNull 时会直接 Fatal crash。
        func toBytes(_ value: Any) -> [UInt8] {
            if let array = value as? [Any] {
                return array.compactMap { element in
                    if let number = element as? NSNumber { return UInt8(truncatingIfNeeded: number.intValue) }
                    if let double = element as? Double { return UInt8(truncatingIfNeeded: Int(double)) }
                    return nil
                }
            }
            // JSC 把 Uint8Array 桥接成 `{0:.., 1:..}` 字典（imageDecode 的 result 就是
            // Uint8Array，书源脚本直接交给 Cipher.doFinal），按数字下标还原成字节数组。
            if let dict = value as? [String: Any] {
                let indexed = dict.compactMap { key, element -> (Int, UInt8)? in
                    guard let index = Int(key) else { return nil }
                    if let number = element as? NSNumber {
                        return (index, UInt8(truncatingIfNeeded: number.intValue))
                    }
                    if let double = element as? Double {
                        return (index, UInt8(truncatingIfNeeded: Int(double)))
                    }
                    return nil
                }
                return indexed.sorted { $0.0 < $1.0 }.map { $0.1 }
            }
            return []
        }

        // __digest(algo, bytes)：MD5 / SHA-1 / SHA-256 / SHA-384 / SHA-512。
        let digest: @convention(block) (String, Any) -> [Int] = { algo, input in
            let data = Data(toBytes(input))
            let out: Data
            switch algo.uppercased() {
            case "MD5": out = Data(Insecure.MD5.hash(data: data))
            case "SHA-1", "SHA1": out = Data(Insecure.SHA1.hash(data: data))
            case "SHA-256": out = Data(SHA256.hash(data: data))
            case "SHA-384": out = Data(SHA384.hash(data: data))
            case "SHA-512": out = Data(SHA512.hash(data: data))
            default: return []
            }
            return out.map { Int($0) }
        }
        java.setObject(digest, forKeyedSubscript: "__digest" as NSString)

        // __aes(mode, encrypt, keyBytes, ivBytes, dataBytes)：AES-CBC/ECB + PKCS7。
        let aes: @convention(block) (String, Bool, Any, Any, Any) -> [Int] = { mode, encrypt, key, iv, data in
            let keyBytes = toBytes(key)
            let dataBytes = toBytes(data)
            // JS 侧 null/undefined → NSNull；只有拿到真数组才作为 IV 使用。
            let ivBytes = (iv as? [Any]).map { toBytes($0) } ?? nil
            let upper = mode.uppercased()
            // NoPadding 常见于 jsLib 自己做填充的场景（如番茄 FQ_pad），
            // 强制 PKCS7 会多出一个块导致服务端解密失败。
            guard let out = Self.aes(data: dataBytes, key: keyBytes, iv: ivBytes,
                                     encrypt: encrypt, ecb: upper.contains("ECB"),
                                     pkcs7: !upper.contains("NOPADDING")) else { return [] }
            return out.map { Int($0) }
        }
        java.setObject(aes, forKeyedSubscript: "__aes" as NSString)

        // __gzip(compress, bytes)：GZIPOutputStream / GZIPInputStream 的原生实现。
        let gzip: @convention(block) (Bool, Any) -> [Int] = { compress, input in
            let data = Data(toBytes(input))
            guard let out = compress ? Self.gzipCompress(data) : Self.gzipDecompress(data) else { return [] }
            return out.map { Int($0) }
        }
        java.setObject(gzip, forKeyedSubscript: "__gzip" as NSString)

        // __encodeBytes(text, charset) / __decodeBytes(bytes, charset)。
        let encode: @convention(block) (String, String) -> [Int] = { text, charset in
            guard let data = Self.encodeData(text, charsetName: charset) else { return [] }
            return data.map { Int($0) }
        }
        java.setObject(encode, forKeyedSubscript: "__encodeBytes" as NSString)

        let decode: @convention(block) (Any, String) -> String = { bytes, charset in
            let data = Data(toBytes(bytes))
            return Self.decodeData(data, charsetName: charset)
        }
        java.setObject(decode, forKeyedSubscript: "__decodeBytes" as NSString)

        // __randomBytes(n)：SecureRandom / UUID 用。
        let random: @convention(block) (Int) -> [Int] = { count in
            var buffer = [UInt8](repeating: 0, count: max(0, count))
            let status = SecRandomCopyBytes(kSecRandomDefault, buffer.count, &buffer)
            if status != errSecSuccess {
                for i in buffer.indices { buffer[i] = UInt8.random(in: 0...255) }
            }
            return buffer.map { Int($0) }
        }
        java.setObject(random, forKeyedSubscript: "__randomBytes" as NSString)

        // __httpBytes(url, method, bodyBytesJSON, headersJSON)：java.net.URL 的同步 HTTP。
        // 请求体是原始字节数组（jsLib 常发 gzip/加密二进制），必须按字节直传，
        // 不能经 UTF-8 字符串往返。返回 JSON 字符串 {code, body, headers}；
        // gzip 已由网络层解压，Content-Encoding 返回空。
        let http: @convention(block) (String, String, String, String) -> String = { url, method, bodyJSON, headersJSON in
            // 请求头同样走动态解析结果：header 是 JS 的书源（韩国漫画 8357）缺 Accept-Language
            // 会直接 404，这里必须与 java.ajax 保持一致的取头方式。
            var headers = source.map { BookSourceService.shared.resolvedHeadersCached(for: $0) } ?? [:]
            if let data = headersJSON.data(using: .utf8),
               let extra = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                let override = extra.reduce(into: [String: String]()) {
                    $0["\($1.key)"] = "\($1.value)"
                }
                headers = BookSourceNetwork.mergeHeaders(base: headers, override: override)
            }
            var bodyData: Data?
            if let data = bodyJSON.data(using: .utf8),
               let bytes = try? JSONSerialization.jsonObject(with: data) as? [Any],
               !bytes.isEmpty {
                bodyData = Data(bytes.compactMap { ($0 as? NSNumber).map { UInt8(truncatingIfNeeded: $0.intValue) } })
            }
            var payload: [String: Any] = ["code": 0, "body": "", "headers": [String: String]()]
            do {
                let response = try BookSourceNetwork.shared.fetchSyncResponse(urlString: url,
                                                                              method: method,
                                                                              bodyData: bodyData,
                                                                              headers: headers,
                                                                              referer: source?.sourceURL,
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
                    payload["code"] = -1
                    payload["body"] = ""
                    payload["error"] = error.localizedDescription
                }
            } catch {
                payload["code"] = -1
                payload["body"] = ""
                payload["error"] = error.localizedDescription
            }
            guard let data = try? JSONSerialization.data(withJSONObject: payload),
                  let text = String(data: data, encoding: .utf8) else { return "{\"code\":-1,\"body\":\"\"}" }
            return text
        }
        java.setObject(http, forKeyedSubscript: "__httpBytes" as NSString)

        // java.getCookie / java.setCookie：阅读 3.0 的 Cookie 读写入口。
        //
        // 大量书源的 `header` 规则第一行就是 `java.getCookie(baseUrl)` 把登录态拼进
        // 请求头（韩国漫画 8357 即是如此）。这个函数缺失时脚本会在第一行抛
        // TypeError，**整个 header 对象都拿不到**，表现为所有请求裸奔：
        // 需要 Accept-Language 等头的站点直接 404，看起来像「书源失效」。
        let getCookie: @convention(block) (String) -> String = { urlString in
            let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return "" }
            // 书源常传站点根地址（可能没有结尾斜杠）或章节页地址，都按 host 匹配。
            let url = URL(string: trimmed) ?? URL(string: trimmed + "/")
            guard let url else { return "" }
            return BookSourceCookieStore.shared.cookieHeader(for: url, scope: source?.cookieScope)
        }
        java.setObject(getCookie, forKeyedSubscript: "__getCookie" as NSString)

        // java.setCookie(url, value)：把 `name=value; name2=value2` 写入 Cookie 存储，
        // 供登录后脚本或书源变量回写使用。
        let setCookie: @convention(block) (String, String) -> Void = { urlString, value in
            guard let url = URL(string: urlString), url.host != nil else { return }
            let cookies = WebCookieJar.parseHeaderValue(value, url: url)
            BookSourceCookieStore.shared.store(cookies, scope: source?.cookieScope)
        }
        java.setObject(setCookie, forKeyedSubscript: "__setCookie" as NSString)

        // cookie.* 原生钩子（API 已由垫片定义在全局 cookie 对象上）。
        if let cookie = js.objectForKeyedSubscript("cookie") {
            let removeCookie: @convention(block) (String) -> Bool = { urlString in
                guard let url = URL(string: urlString), url.host != nil else { return false }
                let existing = BookSourceCookieStore.shared.cookies(for: url, scope: source?.cookieScope)
                guard !existing.isEmpty else { return false }
                BookSourceCookieStore.shared.removeAll(for: url, scope: source?.cookieScope)
                return true
            }
            cookie.setObject(removeCookie, forKeyedSubscript: "__remove" as NSString)

            let getKey: @convention(block) (String, String) -> String = { urlString, name in
                guard let url = URL(string: urlString) else { return "" }
                return BookSourceCookieStore.shared.cookies(for: url, scope: source?.cookieScope)
                    .first { $0.name == name }?.value ?? ""
            }
            cookie.setObject(getKey, forKeyedSubscript: "__getKey" as NSString)

            let getAll: @convention(block) (String) -> String = { urlString in
                guard let url = URL(string: urlString) else { return "" }
                return BookSourceCookieStore.shared.cookieHeader(for: url, scope: source?.cookieScope)
            }
            cookie.setObject(getAll, forKeyedSubscript: "__getAll" as NSString)
        }

        // cache.* 原生钩子：借 BookSourceVariableStore 的独立作用域，带分钟过期。
        if let cache = js.objectForKeyedSubscript("cache") {
            let store = BookSourceVariableStore.shared
            let put: @convention(block) (String, String, Double) -> Void = { key, value, minutes in
                if minutes > 0 {
                    let expiry = Date().addingTimeInterval(minutes * 60).timeIntervalSince1970
                    store.setVariable("\(Int(expiry))\u{1f}\(value)", key: key, for: Self.cacheScope)
                } else {
                    store.setVariable(value, key: key, for: Self.cacheScope)
                }
            }
            cache.setObject(put, forKeyedSubscript: "__put" as NSString)

            let get: @convention(block) (String) -> String = { key in
                guard let raw = store.variable(key, for: Self.cacheScope) else { return "" }
                guard let separator = raw.firstIndex(of: "\u{1f}") else { return raw }
                let expiry = Double(raw[..<separator]).map { TimeInterval($0) } ?? 0
                guard expiry > Date().timeIntervalSince1970 else {
                    store.removeVariable(key, for: Self.cacheScope)
                    return ""
                }
                return String(raw[raw.index(after: separator)...])
            }
            cache.setObject(get, forKeyedSubscript: "__get" as NSString)
        }

        // ---- Android 图形（ruleContent.imageDecode 的 BitmapFactory / Bitmap / Canvas）----
        let graphics = AndroidGraphicsRegistry()
        let bitmapDecode: @convention(block) (JSValue, Int, Int) -> Int = { value, offset, length in
            let bytes = jsBytes(from: value, offset: offset, length: length)
            guard !bytes.isEmpty else { return 0 }
            return graphics.decode(Data(bytes))
        }
        java.setObject(bitmapDecode, forKeyedSubscript: "__bitmapDecode" as NSString)
        let bitmapCreate: @convention(block) (Int, Int) -> Int = { width, height in
            graphics.create(width: width, height: height)
        }
        java.setObject(bitmapCreate, forKeyedSubscript: "__bitmapCreate" as NSString)
        let bitmapWidth: @convention(block) (Int) -> Int = { graphics.width($0) }
        java.setObject(bitmapWidth, forKeyedSubscript: "__bitmapWidth" as NSString)
        let bitmapHeight: @convention(block) (Int) -> Int = { graphics.height($0) }
        java.setObject(bitmapHeight, forKeyedSubscript: "__bitmapHeight" as NSString)
        let bitmapDraw: @convention(block) (Int, Int, Int, Int, Int, Int, Int, Int, Int, Int) -> Void = {
            dst, src, sx, sy, right, bottom, dx, dy, dRight, dBottom in
            graphics.draw(dst: dst, src: src,
                          sx: sx, sy: sy, right: right, bottom: bottom,
                          dx: dx, dy: dy, dRight: dRight, dBottom: dBottom)
        }
        java.setObject(bitmapDraw, forKeyedSubscript: "__bitmapDraw" as NSString)
        let bitmapCompress: @convention(block) (Int, String, Int) -> Any = { [weak js] handle, format, quality in
            guard let js,
                  let data = graphics.compress(handle, format: format, quality: quality),
                  let array = makeUint8Array(data, in: js) else {
                return NSNull()
            }
            return array
        }
        java.setObject(bitmapCompress, forKeyedSubscript: "__bitmapCompress" as NSString)
        let bitmapRecycle: @convention(block) (Int) -> Void = { graphics.recycle($0) }
        java.setObject(bitmapRecycle, forKeyedSubscript: "__bitmapRecycle" as NSString)
    }

    /// cache 命名空间（与书源变量隔离，跨书源独立）。
    static let cacheScope = "__legado_cache__"

    // MARK: - JS 垫片

    private static let prelude = """
    (function () {
        function enc(text, charset) { return java.__encodeBytes(String(text), String(charset || 'UTF-8')); }
        function dec(bytes, charset) { return java.__decodeBytes(bytes || [], String(charset || 'UTF-8')); }

        // ---- 字节工具 ----
        function b64encode(bytes) {
            var table = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/';
            var out = '';
            for (var i = 0; i < bytes.length; i += 3) {
                var b0 = bytes[i] & 255, b1 = i + 1 < bytes.length ? bytes[i + 1] & 255 : NaN,
                    b2 = i + 2 < bytes.length ? bytes[i + 2] & 255 : NaN;
                out += table.charAt(b0 >> 2);
                out += isNaN(b1) ? table.charAt((b0 & 3) << 4) : table.charAt(((b0 & 3) << 4) | (b1 >> 4));
                out += isNaN(b1) ? '=' : (isNaN(b2) ? table.charAt((b1 & 15) << 2) : table.charAt(((b1 & 15) << 2) | (b2 >> 6)));
                out += isNaN(b2) ? '=' : table.charAt(b2 & 63);
            }
            return out;
        }
        function b64decode(str) {
            var table = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/';
            var s = String(str).replace(/\\s+/g, '').replace(/=+$/, '');
            var out = [], buffer = 0, bits = 0;
            for (var i = 0; i < s.length; i++) {
                var v = table.indexOf(s.charAt(i));
                if (v < 0) continue;
                buffer = (buffer << 6) | v; bits += 6;
                if (bits >= 8) { bits -= 8; out.push((buffer >> bits) & 255); }
            }
            return out;
        }
        function hexBytes(hex) {
            var s = String(hex === undefined || hex === null ? '' : hex).replace(/\\s+/g, '');
            var out = [];
            for (var i = 0; i + 1 < s.length; i += 2) {
                var v = parseInt(s.slice(i, i + 2), 16);
                if (!isNaN(v)) out.push(v & 255);
            }
            return out;
        }

        // ---- java.lang.String ----
        function JString(a, b) {
            if (a && a.__isJString) { this.__str = a.__str; return; }
            if (Array.isArray(a)) {
                var name = (typeof b === 'string') ? b : (b && b.name) || 'UTF-8';
                this.__str = dec(a, name);
                return;
            }
            this.__str = String(a);
        }
        Object.defineProperty(JString.prototype, '__isJString', { value: true });
        JString.prototype.toString = function () { return this.__str; };
        JString.prototype.getBytes = function (charset) {
            var name = (typeof charset === 'string' || charset === undefined || charset === null) ? (charset || 'UTF-8') : charset.name;
            return enc(this.__str, name);
        };
        JString.prototype.length = function () { return this.__str.length; };
        JString.prototype.trim = function () { return this.__str.trim(); };

        // ---- Charset ----
        var Charset = { forName: function (name) { return { name: String(name) }; } };

        // ---- MessageDigest（支持 update 累积 + digest）----
        function MessageDigest(algo) {
            this.__algo = String(algo).toUpperCase();
            this.__buf = [];
        }
        MessageDigest.prototype.update = function (a, off, len) {
            var arr = Array.isArray(a) ? a : enc(String(a), 'UTF-8');
            var start = off || 0, end = (len !== undefined && len !== null) ? start + len : arr.length;
            for (var i = start; i < end; i++) this.__buf.push(arr[i] & 255);
            return this;
        };
        MessageDigest.prototype.digest = function (a) {
            if (a !== undefined && a !== null) this.update(a);
            var out = java.__digest(this.__algo, this.__buf);
            this.__buf = [];
            return out;
        };
        MessageDigest.getInstance = function (algo) { return new MessageDigest(algo); };

        // ---- javax.crypto ----
        function SecretKeySpec(bytes, alg) {
            this.__bytes = (bytes || []).map(function (x) { return x & 255; });
            this.__alg = alg;
        }
        SecretKeySpec.prototype.getEncoded = function () { return this.__bytes.slice(); };
        function IvParameterSpec(bytes) { this.__bytes = (bytes || []).map(function (x) { return x & 255; }); }
        function Cipher() {}
        Cipher.ENCRYPT_MODE = 1;
        Cipher.DECRYPT_MODE = 2;
        Cipher.getInstance = function (transform) { var c = new Cipher(); c.__t = String(transform); return c; };
        Cipher.prototype.init = function (mode, keySpec, ivSpec) {
            this.__mode = mode;
            this.__key = keySpec && keySpec.__bytes;
            this.__iv = ivSpec && ivSpec.__bytes;
        };
        Cipher.prototype.doFinal = function (data) {
            // Uint8Array（imageDecode 的 result）不是 Array.isArray，但同样是字节数组。
            var bytes;
            if (data && typeof data === 'object' && typeof data.length === 'number') {
                bytes = [];
                for (var i = 0; i < data.length; i++) bytes.push(data[i] & 255);
            } else {
                bytes = enc(String(data), 'UTF-8');
            }
            return java.__aes(this.__t, this.__mode === Cipher.ENCRYPT_MODE,
                              this.__key || [], this.__iv || null, bytes);
        };

        // ---- java.util.Base64 ----
        var Base64 = {
            getEncoder: function () {
                return {
                    encodeToString: function (bytes) { return b64encode(bytes); },
                    encode: function (bytes) { return b64encode(bytes); }
                };
            },
            getDecoder: function () {
                return { decode: function (s) { return b64decode(s); } };
            }
        };

        // ---- BigInteger（基于 BigInt）----
        function bigValue(o) {
            if (o instanceof BigInteger) return o.v;
            if (typeof o === 'bigint') return o;
            if (typeof o === 'number') return BigInt(Math.round(o));
            try { return BigInt(String(o)); } catch (e) { return 0n; }
        }
        function parseBig(s, radix) {
            var str = String(s).trim();
            var neg = str.charAt(0) === '-';
            if (str.charAt(0) === '+' || neg) str = str.slice(1);
            var v;
            if (radix === 16) { v = str ? BigInt('0x' + str) : 0n; }
            else if (radix === 2) { v = str ? BigInt('0b' + str) : 0n; }
            else if (radix === 8) { v = str ? BigInt('0o' + str) : 0n; }
            else if (radix === 10) { v = BigInt(str || '0'); }
            else {
                v = 0n; var r = BigInt(radix);
                for (var i = 0; i < str.length; i++) {
                    var c = parseInt(str.charAt(i), radix);
                    if (isNaN(c)) return 0n;
                    v = v * r + BigInt(c);
                }
            }
            return neg ? -v : v;
        }
        function bigToString(v, radix) {
            var r = radix || 10;
            if (r === 10) return v.toString();
            var neg = v < 0n; var x = neg ? -v : v;
            var digits = '0123456789abcdefghijklmnopqrstuvwxyz';
            if (x === 0n) return '0';
            var out = ''; var R = BigInt(r);
            while (x > 0n) { out = digits.charAt(Number(x % R)) + out; x /= R; }
            return neg ? '-' + out : out;
        }
        function BigInteger(a, b) {
            if (a instanceof BigInteger) { this.v = a.v; return; }
            if (typeof a === 'bigint') { this.v = a; return; }
            if (typeof a === 'number') {
                if (Array.isArray(b)) {
                    // new BigInteger(signum, byteArray)
                    var hex = b.map(function (x) { return ('0' + (x & 255).toString(16)).slice(-2); }).join('');
                    this.v = hex ? BigInt('0x' + hex) : 0n;
                    return;
                }
                if (b && typeof b === 'object') {
                    // new BigInteger(bitLength, SecureRandom)
                    var n = Math.max(1, Math.round(a));
                    var bytes = java.__randomBytes(Math.ceil(n / 8));
                    var bits = bytes.map(function (x) { return ('0' + x.toString(16)).slice(-2); }).join('');
                    this.v = BigInt('0x' + bits) >> BigInt(8 * Math.ceil(n / 8) - n);
                    return;
                }
                this.v = BigInt(Math.round(a));
                return;
            }
            this.v = parseBig(a, (typeof b === 'number') ? b : 10);
        }
        BigInteger.prototype.toString = function (radix) { return bigToString(this.v, radix); };
        BigInteger.prototype.subtract = function (o) { return new BigInteger(this.v - bigValue(o)); };
        BigInteger.prototype.add = function (o) { return new BigInteger(this.v + bigValue(o)); };
        BigInteger.prototype.multiply = function (o) { return new BigInteger(this.v * bigValue(o)); };
        BigInteger.prototype.divide = function (o) { return new BigInteger(this.v / bigValue(o)); };
        BigInteger.prototype.mod = function (o) {
            var m = bigValue(o); if (m === 0n) return new BigInteger(0n);
            var r = this.v % m; if (r < 0n) r += (m < 0n ? -m : m);
            return new BigInteger(r);
        };
        BigInteger.prototype.remainder = BigInteger.prototype.mod;
        BigInteger.prototype.compareTo = function (o) {
            var d = this.v - bigValue(o);
            return d < 0n ? -1 : (d > 0n ? 1 : 0);
        };
        BigInteger.prototype.equals = function (o) { return this.v === bigValue(o); };
        BigInteger.prototype.max = function (o) { return this.v >= bigValue(o) ? this : o; };
        BigInteger.prototype.min = function (o) { return this.v <= bigValue(o) ? this : o; };
        BigInteger.prototype.not = function () { return new BigInteger(~this.v); };
        BigInteger.prototype.and = function (o) { return new BigInteger(this.v & bigValue(o)); };
        BigInteger.prototype.or = function (o) { return new BigInteger(this.v | bigValue(o)); };
        BigInteger.prototype.shiftRight = function (n) { return new BigInteger(this.v >> BigInt(n)); };
        BigInteger.prototype.shiftLeft = function (n) { return new BigInteger(this.v << BigInt(n)); };
        BigInteger.prototype.testBit = function (n) { return ((this.v >> BigInt(n)) & 1n) === 1n; };
        BigInteger.prototype.modPow = function (e, m) {
            var mod = bigValue(m); if (mod === 0n) return new BigInteger(0n);
            var base = ((this.v % mod) + mod) % mod;
            var exp = bigValue(e); var result = 1n;
            while (exp > 0n) {
                if (exp & 1n) result = result * base % mod;
                base = base * base % mod;
                exp >>= 1n;
            }
            return new BigInteger(result);
        };
        BigInteger.prototype.toByteArray = function () {
            var x = this.v; var out = [];
            if (x === 0n) return [0];
            while (x > 0n) { out.unshift(Number(x & 255n)); x >>= 8n; }
            return out;
        };
        BigInteger.ONE = new BigInteger(1);
        BigInteger.ZERO = new BigInteger(0);
        BigInteger.TEN = new BigInteger(10);
        BigInteger.valueOf = function (n) { return new BigInteger(n); };

        // ---- SecureRandom / UUID / Collections ----
        function SecureRandom() {}
        SecureRandom.prototype.generateSeed = function (n) { return java.__randomBytes(n); };
        SecureRandom.prototype.nextBytes = function (b) {
            var bytes = java.__randomBytes(b.length);
            for (var i = 0; i < b.length; i++) b[i] = bytes[i];
        };

        var UUID = { randomUUID: function () {
            var b = java.__randomBytes(16);
            b[6] = (b[6] & 15) | 64; b[8] = (b[8] & 63) | 128;
            var h = b.map(function (x) { return ('0' + x.toString(16)).slice(-2); }).join('');
            return h.slice(0, 8) + '-' + h.slice(8, 12) + '-' + h.slice(12, 16) + '-' + h.slice(16, 20) + '-' + h.slice(20);
        } };

        function javaListInitial(initial) {
            if (Array.isArray(initial)) return initial.slice();
            try {
                if (initial && typeof initial.toArray === 'function') {
                    return Array.prototype.slice.call(initial.toArray());
                }
            } catch (e) {}
            return [];
        }

        function JavaList(initial) {
            var list = javaListInitial(initial);
            function method(name, fn) {
                Object.defineProperty(list, name, {
                    value: fn, enumerable: false, configurable: true, writable: true
                });
            }
            method('add', function (a, b) {
                if (arguments.length > 1) {
                    var index = Number(a);
                    if (isNaN(index) || index < 0) index = 0;
                    if (index > list.length) index = list.length;
                    list.splice(index, 0, b);
                    return;
                }
                list.push(a);
                return true;
            });
            method('addAll', function (values) {
                var index = null;
                if (arguments.length > 1) {
                    index = Number(values);
                    values = arguments[1];
                }
                var source = javaListInitial(values);
                var before = list.length;
                if (index !== null && !isNaN(index)) {
                    index = Math.max(0, Math.min(index, list.length));
                    list.splice.apply(list, [index, 0].concat(source));
                } else {
                    for (var i = 0; i < source.length; i++) list.push(source[i]);
                }
                return list.length !== before;
            });
            method('get', function (index) { return list[index]; });
            method('set', function (index, value) {
                var previous = list[index];
                list[index] = value;
                return previous;
            });
            method('remove', function (value) {
                if (typeof value === 'number') return list.splice(value, 1)[0];
                var index = list.indexOf(value);
                if (index < 0) return false;
                list.splice(index, 1);
                return true;
            });
            method('size', function () { return list.length; });
            method('isEmpty', function () { return list.length === 0; });
            method('clear', function () { list.length = 0; });
            method('contains', function (value) { return list.indexOf(value) >= 0; });
            method('indexOf', function (value) { return list.indexOf(value); });
            method('lastIndexOf', function (value) { return list.lastIndexOf(value); });
            method('iterator', function () {
                var cursor = 0;
                var last = -1;
                return {
                    hasNext: function () { return cursor < list.length; },
                    next: function () { last = cursor; return list[cursor++]; },
                    remove: function () {
                        if (last < 0) return;
                        list.splice(last, 1);
                        cursor = last;
                        last = -1;
                    }
                };
            });
            method('listIterator', list.iterator);
            method('toArray', function () { return list.slice(); });
            method('subList', function (from, to) {
                return JavaList(list.slice(Number(from) || 0, Number(to)));
            });
            method('toString', function () {
                return '[' + list.map(function (value) { return String(value); }).join(', ') + ']';
            });
            return list;
        }

        function JavaSet(initial) {
            var values = [];
            var input = javaListInitial(initial);
            for (var i = 0; i < input.length; i++) {
                if (values.indexOf(input[i]) < 0) values.push(input[i]);
            }
            function method(name, fn) {
                Object.defineProperty(values, name, {
                    value: fn, enumerable: false, configurable: true, writable: true
                });
            }
            method('add', function (value) {
                if (values.indexOf(value) >= 0) return false;
                values.push(value);
                return true;
            });
            method('addAll', function (other) {
                var source = javaListInitial(other);
                var changed = false;
                for (var i = 0; i < source.length; i++) {
                    if (values.indexOf(source[i]) < 0) {
                        values.push(source[i]);
                        changed = true;
                    }
                }
                return changed;
            });
            method('contains', function (value) { return values.indexOf(value) >= 0; });
            method('remove', function (value) {
                var index = values.indexOf(value);
                if (index < 0) return false;
                values.splice(index, 1);
                return true;
            });
            method('size', function () { return values.length; });
            method('isEmpty', function () { return values.length === 0; });
            method('clear', function () { values.length = 0; });
            method('iterator', function () {
                var cursor = 0;
                return {
                    hasNext: function () { return cursor < values.length; },
                    next: function () { return values[cursor++]; },
                    remove: function () {}
                };
            });
            method('toArray', function () { return values.slice(); });
            method('toString', function () {
                return '[' + values.map(function (value) { return String(value); }).join(', ') + ']';
            });
            return values;
        }

        function JavaMap(initial) {
            var data = {};
            var methods = {};
            var map = new Proxy(data, {
                get: function (target, property) {
                    if (property === 'toJSON') return function () { return target; };
                    if (Object.prototype.hasOwnProperty.call(methods, property)) {
                        return methods[property];
                    }
                    return target[property];
                }
            });
            function own(key) {
                return Object.prototype.hasOwnProperty.call(data, key);
            }
            function method(name, fn) {
                methods[name] = fn;
            }
            if (initial && typeof initial === 'object' && !Array.isArray(initial)) {
                for (var initialKey in initial) {
                    if (Object.prototype.hasOwnProperty.call(initial, initialKey)) {
                        data[initialKey] = initial[initialKey];
                    }
                }
            }
            method('put', function (key, value) {
                var k = String(key);
                var previous = own(k) ? data[k] : null;
                data[k] = value;
                return previous;
            });
            method('putIfAbsent', function (key, value) {
                var k = String(key);
                if (own(k)) return data[k];
                data[k] = value;
                return null;
            });
            method('get', function (key) {
                var k = String(key);
                return own(k) ? data[k] : null;
            });
            method('getOrDefault', function (key, fallback) {
                var k = String(key);
                return own(k) ? data[k] : fallback;
            });
            method('containsKey', function (key) { return own(String(key)); });
            method('containsValue', function (value) {
                var keys = Object.keys(data);
                for (var i = 0; i < keys.length; i++) {
                    if (data[keys[i]] === value) return true;
                }
                return false;
            });
            method('remove', function (key) {
                var k = String(key);
                var previous = own(k) ? data[k] : null;
                delete data[k];
                return previous;
            });
            method('putAll', function (other) {
                if (!other || typeof other !== 'object') return;
                var keys = Object.keys(other);
                for (var i = 0; i < keys.length; i++) data[keys[i]] = other[keys[i]];
            });
            method('size', function () { return Object.keys(data).length; });
            method('isEmpty', function () { return Object.keys(data).length === 0; });
            method('clear', function () {
                var keys = Object.keys(data);
                for (var i = 0; i < keys.length; i++) delete data[keys[i]];
            });
            method('keySet', function () { return JavaSet(Object.keys(data)); });
            method('values', function () {
                var output = [];
                var keys = Object.keys(data);
                for (var i = 0; i < keys.length; i++) output.push(data[keys[i]]);
                return JavaList(output);
            });
            method('entrySet', function () {
                var output = [];
                var keys = Object.keys(data);
                for (var i = 0; i < keys.length; i++) {
                    (function (key) {
                        var entry = { key: key, value: data[key] };
                        Object.defineProperty(entry, 'getKey', {
                            value: function () { return key; },
                            enumerable: false
                        });
                        Object.defineProperty(entry, 'getValue', {
                            value: function () { return data[key]; },
                            enumerable: false
                        });
                        output.push(entry);
                    })(keys[i]);
                }
                return JavaSet(output);
            });
            method('toString', function () {
                var keys = Object.keys(data);
                var pairs = [];
                for (var i = 0; i < keys.length; i++) {
                    pairs.push(keys[i] + '=' + String(data[keys[i]]));
                }
                return '{' + pairs.join(', ') + '}';
            });
            return map;
        }

        var Arrays = {
            copyOfRange: function (arr, from, to) {
                var a = arr || [], out = [];
                for (var i = from; i < to; i++) out.push(i < a.length ? (a[i] & 255) : 0);
                return out;
            },
            copyOf: function (arr, n) { return Arrays.copyOfRange(arr, 0, n); },
            asList: function () { return JavaList(Array.prototype.slice.call(arguments)); }
        };

        // ---- java.net.URL + IO 流 ----
        function LineStream(body) {
            this.__lines = String(body).split('\\n');
            this.__i = 0;
        }
        LineStream.prototype.readLine = function () {
            if (this.__i >= this.__lines.length) return null;
            var line = this.__lines[this.__i++];
            if (line.charAt(line.length - 1) === '\\r') line = line.slice(0, -1);
            return line;
        };
        LineStream.prototype.close = function () { this.__i = this.__lines.length; };

        function Connection(url) {
            this.__url = String(url);
            this.__headers = {};
            this.__method = 'GET';
            this.__body = [];
            this.__resp = null;
        }
        Connection.prototype.setRequestMethod = function (m) { this.__method = String(m).toUpperCase(); };
        Connection.prototype.setDoOutput = function () {};
        Connection.prototype.setDoInput = function () {};
        Connection.prototype.setInstanceFollowRedirects = function () {};
        Connection.prototype.setRequestProperty = function (k, v) { this.__headers[String(k)] = String(v); };
        Connection.prototype.addRequestProperty = Connection.prototype.setRequestProperty;
        Connection.prototype.setConnectTimeout = function () {};
        Connection.prototype.setReadTimeout = function () {};
        Connection.prototype.setUseCaches = function () {};
        Connection.prototype.connect = function () {};
        Connection.prototype.getOutputStream = function () {
            var self = this;
            return {
                write: function (a, off, len) {
                    var arr = Array.isArray(a) ? a : [];
                    var start = off || 0, count = (len !== undefined && len !== null) ? len : arr.length - start;
                    for (var i = 0; i < count; i++) self.__body.push(arr[start + i] & 255);
                },
                flush: function () {}, close: function () {}
            };
        };
        Connection.prototype.__send = function () {
            if (this.__resp) return this.__resp;
            var raw;
            try { raw = java.__httpBytes(this.__url, this.__method, JSON.stringify(this.__body), JSON.stringify(this.__headers)); }
            catch (e) { raw = '{"code":-1,"body":""}'; }
            try { this.__resp = JSON.parse(raw) || { code: -1, body: '' }; }
            catch (e) { this.__resp = { code: -1, body: '' }; }
            return this.__resp;
        };
        Connection.prototype.getResponseCode = function () { return this.__send().code; };
        Connection.prototype.getHeaderField = function (k) {
            if (String(k).toLowerCase() === 'content-encoding') return '';  // gzip 已在原生层解压
            var h = this.__send().headers || {};
            return h[String(k)] || null;
        };
        Connection.prototype.getInputStream = function () { return new LineStream(this.__send().body || ''); };
        Connection.prototype.getErrorStream = function () { return this.getInputStream(); };
        Connection.prototype.disconnect = function () {};
        Connection.prototype.getContentEncoding = function () { return ''; };

        function URL(url) { this.__url = String(url); }
        URL.prototype.openConnection = function () { return new Connection(this.__url); };
        URL.prototype.toString = function () { return this.__url; };

        // java.lang.StringBuilder / StringBuffer：jsLib 用 BufferedReader 读流时逐行 append。
        function JavaStringBuilder(initial) {
            this.__text = (initial === undefined || initial === null) ? '' : String(initial);
        }
        JavaStringBuilder.prototype.append = function (value) {
            this.__text += (value === undefined || value === null) ? 'null' : String(value);
            return this;
        };
        JavaStringBuilder.prototype.insert = function (index, value) {
            var i = Math.max(0, Math.min(this.__text.length, Number(index) || 0));
            this.__text = this.__text.slice(0, i) + String(value) + this.__text.slice(i);
            return this;
        };
        JavaStringBuilder.prototype.delete = function (start, end) {
            var s = Math.max(0, Math.min(this.__text.length, Number(start) || 0));
            var e = (end === undefined || end === null) ? this.__text.length : Math.max(s, Math.min(this.__text.length, Number(end) || 0));
            this.__text = this.__text.slice(0, s) + this.__text.slice(e);
            return this;
        };
        JavaStringBuilder.prototype.deleteCharAt = function (index) {
            var i = Number(index) || 0;
            if (i >= 0 && i < this.__text.length) {
                this.__text = this.__text.slice(0, i) + this.__text.slice(i + 1);
            }
            return this;
        };
        JavaStringBuilder.prototype.reverse = function () {
            this.__text = this.__text.split('').reverse().join('');
            return this;
        };
        JavaStringBuilder.prototype.charAt = function (index) { return this.__text.charAt(Number(index) || 0); };
        JavaStringBuilder.prototype.length = function () { return this.__text.length; };
        JavaStringBuilder.prototype.setLength = function (n) {
            var length = Math.max(0, Number(n) || 0);
            this.__text = length <= this.__text.length ? this.__text.slice(0, length) : this.__text + new Array(length - this.__text.length + 1).join('\\0');
        };
        JavaStringBuilder.prototype.setCharAt = function (index, value) {
            var i = Number(index) || 0;
            if (i >= 0 && i < this.__text.length) {
                this.__text = this.__text.slice(0, i) + String(value).charAt(0) + this.__text.slice(i + 1);
            }
        };
        JavaStringBuilder.prototype.toString = function () { return this.__text; };

        function ByteArrayOutputStream() { this.__buf = []; }
        ByteArrayOutputStream.prototype.write = function (a, off, len) {
            // 接受普通数组与 TypedArray（原生桥返回 Uint8Array，避免大图逐字节桥接）。
            var arr = (a && typeof a.length === 'number') ? a : [];
            var start = off || 0, count = (len !== undefined && len !== null) ? len : arr.length - start;
            for (var i = 0; i < count; i++) this.__buf.push(arr[start + i] & 255);
        };
        ByteArrayOutputStream.prototype.toByteArray = function () { return this.__buf.slice(); };
        ByteArrayOutputStream.prototype.toString = function (charset) { return dec(this.__buf, charset); };
        ByteArrayOutputStream.prototype.close = function () {};
        ByteArrayOutputStream.prototype.size = function () { return this.__buf.length; };

        // ---- 命名空间：引用既有全局对象，缺失才新建（避免 var 提升遮蔽全局）----
        var Packages = (globalThis.Packages && typeof globalThis.Packages === 'object') ? globalThis.Packages : {};
        Packages.java = Packages.java || {};
        Packages.java.lang = Packages.java.lang || {};
        Packages.java.lang.String = JString;
        Packages.java.lang.StringBuilder = JavaStringBuilder;
        Packages.java.lang.StringBuffer = JavaStringBuilder;
        Packages.java.nio = Packages.java.nio || {};
        Packages.java.nio.charset = Packages.java.nio.charset || {};
        Packages.java.nio.charset.Charset = Charset;
        Packages.java.security = Packages.java.security || {};
        Packages.java.security.MessageDigest = MessageDigest;
        Packages.java.security.SecureRandom = SecureRandom;
        Packages.java.util = Packages.java.util || {};
        Packages.java.util.Base64 = Base64;
        Packages.java.util.UUID = UUID;
        Packages.java.util.Arrays = Arrays;
        Packages.java.util.ArrayList = JavaList;
        Packages.java.util.LinkedList = JavaList;
        Packages.java.util.Vector = JavaList;
        Packages.java.util.Stack = JavaList;
        Packages.java.util.HashMap = JavaMap;
        Packages.java.util.LinkedHashMap = JavaMap;
        Packages.java.util.TreeMap = JavaMap;
        Packages.java.util.Hashtable = JavaMap;
        Packages.java.util.HashSet = JavaSet;
        Packages.java.util.LinkedHashSet = JavaSet;
        Packages.java.util.Collections = {
            emptyList: function () { return JavaList(); },
            singletonList: function (value) { return JavaList([value]); },
            unmodifiableList: function (value) { return value; },
            emptyMap: function () { return JavaMap(); },
            singletonMap: function (key, value) {
                var map = JavaMap();
                map.put(key, value);
                return map;
            },
            unmodifiableMap: function (value) { return value; },
            emptySet: function () { return JavaSet(); },
            singleton: function (value) { return JavaSet([value]); },
            unmodifiableSet: function (value) { return value; }
        };
        Packages.java.math = Packages.java.math || {};
        Packages.java.math.BigInteger = BigInteger;
        Packages.java.net = Packages.java.net || {};
        Packages.java.net.URL = URL;
        Packages.java.io = Packages.java.io || {};
        Packages.java.io.ByteArrayOutputStream = ByteArrayOutputStream;
        Packages.java.io.BufferedReader = function (r) { this.__r = r; };
        Packages.java.io.BufferedReader.prototype.readLine = function () { return this.__r.readLine ? this.__r.readLine() : null; };
        Packages.java.io.BufferedReader.prototype.close = function () { if (this.__r && this.__r.close) this.__r.close(); };
        Packages.java.io.InputStreamReader = function (s) { this.__s = s; };
        Packages.java.io.InputStreamReader.prototype.readLine = function () { return this.__s.readLine ? this.__s.readLine() : null; };
        Packages.java.io.InputStreamReader.prototype.close = function () { if (this.__s && this.__s.close) this.__s.close(); };
        Packages.java.util.zip = Packages.java.util.zip || {};
        Packages.java.util.zip.GZIPInputStream = function (s) {
            if (s && s.__buf !== undefined && Array.isArray(s.__buf)) return new LineStream(dec(java.__gzip(false, s.__buf), 'UTF-8'));
            return s;
        };
        Packages.java.util.zip.GZIPOutputStream = function (bos) {
            return {
                write: function (a, off, len) {
                    var arr = Array.isArray(a) ? a : [];
                    var start = off || 0, count = (len !== undefined && len !== null) ? len : arr.length - start;
                    for (var i = 0; i < count; i++) bos.__buf.push(arr[start + i] & 255);
                },
                close: function () { bos.__buf = java.__gzip(true, bos.__buf); },
                flush: function () {}
            };
        };
        Packages.javax = Packages.javax || {};
        Packages.javax.crypto = Packages.javax.crypto || {};
        Packages.javax.crypto.Cipher = Cipher;
        Packages.javax.crypto.spec = Packages.javax.crypto.spec || {};
        Packages.javax.crypto.spec.SecretKeySpec = SecretKeySpec;
        Packages.javax.crypto.spec.IvParameterSpec = IvParameterSpec;
        Packages.android = Packages.android || {};
        Packages.android.util = Packages.android.util || {};
        Packages.android.util.Base64 = {
            decode: function (s, flags) { return b64decode(s); },
            encodeToString: function (bytes, flags) { return b64encode(bytes); }
        };

        // ---- Android 图形垫片：ruleContent.imageDecode（图片条带还原等）----
        // 禁漫等漫画源用 BitmapFactory.decodeByteArray + Bitmap.createBitmap +
        // Canvas.drawBitmap(srcRect, dstRect) + Bitmap.compress 还原打乱的图片。
        // 原生实现由 java.__bitmap* 提供（CoreGraphics / ImageIO）。
        Packages.android.graphics = Packages.android.graphics || {};
        (function () {
            var G = Packages.android.graphics;
            function AndroidBitmap(handle) { this.__handle = handle; }
            AndroidBitmap.prototype.getWidth = function () { return java.__bitmapWidth(this.__handle); };
            AndroidBitmap.prototype.getHeight = function () { return java.__bitmapHeight(this.__handle); };
            AndroidBitmap.prototype.getConfig = function () { return G.Bitmap.Config.ARGB_8888; };
            AndroidBitmap.prototype.compress = function (format, quality, out) {
                var bytes = java.__bitmapCompress(this.__handle, String(format || 'PNG'), Number(quality) || 100);
                if (!bytes || !bytes.length) return false;
                out.write(bytes, 0, bytes.length);
                return true;
            };
            AndroidBitmap.prototype.recycle = function () { java.__bitmapRecycle(this.__handle); };
            G.Bitmap = {
                Config: { ARGB_8888: 'ARGB_8888', RGB_565: 'RGB_565', ARGB_4444: 'ARGB_4444' },
                CompressFormat: { PNG: 'PNG', JPEG: 'JPEG', WEBP: 'WEBP' },
                createBitmap: function (w, h, cfg) {
                    var handle = java.__bitmapCreate(Number(w) || 0, Number(h) || 0);
                    return handle > 0 ? new AndroidBitmap(handle) : null;
                }
            };
            G['Bitmap$Config'] = G.Bitmap.Config;
            G.BitmapFactory = {
                decodeByteArray: function (bytes, offset, length) {
                    var handle = java.__bitmapDecode(bytes, Number(offset) || 0, Number(length) || 0);
                    return handle > 0 ? new AndroidBitmap(handle) : null;
                }
            };
            G.Rect = function (left, top, right, bottom) {
                this.left = Number(left) || 0;
                this.top = Number(top) || 0;
                this.right = Number(right) || 0;
                this.bottom = Number(bottom) || 0;
            };
            G.Canvas = function (bitmap) { this.__bitmap = bitmap; };
            G.Canvas.prototype.drawBitmap = function (src, srcRect, dstRect, paint) {
                if (!this.__bitmap || !src || !srcRect || !dstRect) return;
                java.__bitmapDraw(this.__bitmap.__handle, src.__handle,
                    srcRect.left, srcRect.top, srcRect.right, srcRect.bottom,
                    dstRect.left, dstRect.top, dstRect.right, dstRect.bottom);
            };
        })();

        // java / javax 与 Packages 镜像（部分书源不带 Packages 前缀）。
        var java = (globalThis.java && typeof globalThis.java === 'object') ? globalThis.java : {};
        java.lang = Packages.java.lang;
        java.nio = Packages.java.nio;
        java.security = Packages.java.security;
        java.math = Packages.java.math;
        java.net = Packages.java.net;
        java.io = Packages.java.io;
        java.util = Packages.java.util;
        var javax = (globalThis.javax && typeof globalThis.javax === 'object') ? globalThis.javax : {};
        javax.crypto = Packages.javax.crypto;
        if (javax.crypto && javax.crypto.spec === undefined) javax.crypto.spec = Packages.javax.crypto.spec;

        // cookie API（阅读 3.0 的 CookieStore）
        var cookie = (globalThis.cookie && typeof globalThis.cookie === 'object') ? globalThis.cookie : {};
        cookie.removeCookie = function (url) { return cookie.__remove ? !!cookie.__remove(String(url)) : false; };
        cookie.getKey = function (url, key) { return cookie.__getKey ? cookie.__getKey(String(url), String(key)) : ''; };
        cookie.get = function (url) { return cookie.__getAll ? cookie.__getAll(String(url)) : ''; };

        // java.getCookie / java.setCookie：header 规则里最常见的 Cookie 读取写法。
        // 必须挂在 java 上（而不是只挂 cookie.*），否则 `var ck = java.getCookie(...)`
        // 会直接抛 TypeError 并把整个 header 脚本带崩，最终所有请求都不带请求头。
        java.getCookie = function (url) {
            if (typeof java.__getCookie === 'function') { return String(java.__getCookie(String(url)) || ''); }
            return cookie.get(String(url));
        };
        java.setCookie = function (url, value) {
            if (typeof java.__setCookie === 'function') { java.__setCookie(String(url), String(value)); }
        };
        cookie.getCookie = java.getCookie;
        cookie.setCookie = java.setCookie;

        // cache API（阅读 3.0 的 CacheManager：put 分钟数为过期时长）
        var cache = (globalThis.cache && typeof globalThis.cache === 'object') ? globalThis.cache : {};
        cache.put = function (key, value, minutes) {
            if (!cache.__put) return value;
            cache.__put(String(key), (value === undefined || value === null) ? '' : String(value), Number(minutes) || 0);
            return value;
        };
        cache.get = function (key) { return cache.__get ? cache.__get(String(key)) : ''; };

        // java.createSymmetricCrypto（阅读 3.0 对称加密 API）
        function hexOf(bytes) {
            var out = '';
            for (var i = 0; i < bytes.length; i++) { var v = bytes[i] & 255; out += (v < 16 ? '0' : '') + v.toString(16); }
            return out;
        }
        java.hexDecodeToByteArray = function (hex) { return hexBytes(hex); };
        java.hexDecodeToString = function (hex) { return dec(hexBytes(hex), 'UTF-8'); };
        java.hexEncodeToString = function (value) {
            var bytes = Array.isArray(value) ? value : enc(String(value), 'UTF-8');
            return hexOf(bytes);
        };
        // 阅读 3.0 的 java.* 字节工具：漫画解密规则常用
        // `strToBytes(..., 'ISO-8859-1')` / `bytesToStr(...)` / `base64DecodeToByteArray`
        // 先取出 IV 与密文，再交给 createSymmetricCrypto。
        function toJavaBytes(value, charset) {
            if (Array.isArray(value)) {
                var copy = [];
                for (var i = 0; i < value.length; i++) copy.push(Number(value[i]) & 255);
                return copy;
            }
            if (value === undefined || value === null) return [];
            return enc(String(value), charset || 'UTF-8');
        }
        java.strToBytes = function (value, charset) {
            return toJavaBytes(value, charset);
        };
        java.bytesToStr = function (bytes, charset) {
            if (!Array.isArray(bytes)) return bytes === undefined || bytes === null ? '' : String(bytes);
            return dec(bytes, charset || 'UTF-8');
        };
        java.base64DecodeToByteArray = function (value, flags) {
            var text = String(value === undefined || value === null ? '' : value).replace(/\\s+/g, '');
            var f = Number(flags) || 0;
            if ((f & 8) !== 0) text = text.replace(/-/g, '+').replace(/_/g, '/');
            while (text.length % 4 !== 0) text += '=';
            return b64decode(text);
        };
        java.base64EncodeToString = function (value, flags) {
            var bytes = toJavaBytes(value);
            var out = b64encode(bytes);
            var f = Number(flags) || 0;
            if ((f & 1) !== 0) out = out.replace(/=+$/, '');
            if ((f & 8) !== 0) out = out.replace(/\\+/g, '-').replace(/\\//g, '_');
            return out;
        };
        java.createSymmetricCrypto = function (transformation, key, iv) {
            // key / iv 既可能是字符串，也可能是 strToBytes 得到的字节数组；
            // 直接 String(数组) 会变成 "116,72,..."，密钥长度立刻不对。
            var kb = toJavaBytes(key, 'UTF-8');
            var ib = (iv === undefined || iv === null) ? null : toJavaBytes(iv, 'UTF-8');
            function run(mode, bytes) { return java.__aes(String(transformation), mode, kb, ib, bytes); }
            function looksBase64(str) { return /^[A-Za-z0-9+/=\\s]+$/.test(str) && str.length % 4 === 0; }
            return {
                encrypt: function (data) { return run(true, enc(String(data), 'UTF-8')); },
                encryptBase64: function (data) { return b64encode(run(true, enc(String(data), 'UTF-8'))); },
                encryptHex: function (data) { return hexOf(run(true, enc(String(data), 'UTF-8'))); },
                encryptStr: function (data) { return dec(run(true, enc(String(data), 'UTF-8')), 'UTF-8'); },
                decrypt: function (bytes) { return run(false, bytes); },
                decryptBase64: function (data) { return run(false, b64decode(String(data))); },
                // 兼容两种输入：Base64 密文（最常见）与 ISO-8859-1 原始串。
                decryptStr: function (data) {
                    var str = String(data);
                    var bytes = looksBase64(str) ? b64decode(str) : enc(str, 'ISO-8859-1');
                    var out = dec(run(false, bytes), 'UTF-8');
                    if (!out && looksBase64(str)) out = dec(run(false, enc(str, 'ISO-8859-1')), 'UTF-8');
                    return out;
                },
                decryptStrBase64: function (data) { return dec(run(false, b64decode(String(data))), 'UTF-8'); }
            };
        };

        // java.getElements（Legado 通用 API）：对当前页面执行 CSS 选择器，
        // 返回元素 outerHTML 数组——书源常用 `list.join('')` 拼回 HTML 片段
        // 再交给后续选择器（全本小说等）。
        java.getElements = function (selector) {
            var html = '';
            try {
                if (typeof src !== 'undefined' && src) html = String(src);
                else if (typeof result !== 'undefined' && result) html = String(result);
            } catch (e) { html = ''; }
            if (!html) return [];
            try {
                if (__dom && typeof __dom.__legadoSelect === 'function') {
                    return __dom.__legadoSelect(html, String(selector)) || [];
                }
                var root = __dom.__parse(html);
                var picked = __dom.__select(root, String(selector));
                if (!picked) return [];
                return picked.split(',').filter(function (h) { return h !== ''; })
                    .map(function (h) { return __dom.__outerHtml(parseInt(h, 10)); });
            } catch (e) { return []; }
        };

        // java.toNumChapter：把「第十二章」中的中文数字转成阿拉伯数字。
        // 这是 Legado JsExtensions 的标准 API，书源可能直接调用它清洗章节名。
        java.toNumChapter = function (s) {
            if (s === null || s === undefined) return null;
            var text = String(s);
            var match = text.match(/(第)(.+?)(章)/);
            if (!match) return text;
            var raw = match[2];
            if (/^\\d+$/.test(raw)) return match[1] + String(parseInt(raw, 10)) + match[3];
            var digits = { '零': 0, '〇': 0, '一': 1, '二': 2, '两': 2, '三': 3,
                           '四': 4, '五': 5, '六': 6, '七': 7, '八': 8, '九': 9 };
            var units = { '十': 10, '百': 100, '千': 1000 };
            var total = 0, section = 0, number = 0, seen = false;
            for (var i = 0; i < raw.length; i++) {
                var ch = raw.charAt(i);
                if (Object.prototype.hasOwnProperty.call(digits, ch)) {
                    number = digits[ch];
                    seen = true;
                } else if (Object.prototype.hasOwnProperty.call(units, ch)) {
                    var unit = units[ch];
                    if (number === 0) number = 1;
                    section += number * unit;
                    number = 0;
                    seen = true;
                } else if (ch === '万') {
                    section = (section + number) * 10000;
                    total += section;
                    section = 0;
                    number = 0;
                    seen = true;
                } else {
                    return text;
                }
            }
            if (!seen) return text;
            var converted = total + section + number;
            return match[1] + String(converted) + match[3];
        };

        // java.encodeURI / decodeURI（URLEncoder 语义：空格转 +，支持 GBK 等显式字符集）
        java.encodeURI = function (s, charset) {
            var bytes = java.__encodeBytes(String(s), String(charset || 'UTF-8'));
            var out = '';
            for (var i = 0; i < bytes.length; i++) {
                var b = Number(bytes[i]) & 255;
                if ((b >= 48 && b <= 57) || (b >= 65 && b <= 90) || (b >= 97 && b <= 122)
                    || b === 45 || b === 46 || b === 95 || b === 42) {
                    out += String.fromCharCode(b);
                } else if (b === 32) {
                    out += '+';
                } else {
                    var hex = b.toString(16).toUpperCase();
                    out += '%' + (hex.length < 2 ? '0' + hex : hex);
                }
            }
            return out;
        };
        java.decodeURI = function (s, charset) {
            var text = String(s).replace(/\\+/g, ' ');
            var bytes = [];
            for (var i = 0; i < text.length; i++) {
                if (text.charAt(i) === '%' && i + 2 < text.length) {
                    var value = parseInt(text.substring(i + 1, i + 3), 16);
                    if (!isNaN(value)) {
                        bytes.push(value);
                        i += 2;
                        continue;
                    }
                }
                bytes.push(text.charCodeAt(i) & 255);
            }
            return java.__decodeBytes(bytes, String(charset || 'UTF-8'));
        };

        // 写回全局，供书源 jsLib 引用。
        globalThis.Packages = Packages;
        globalThis.java = java;
        globalThis.javax = javax;
        globalThis.cookie = cookie;
        globalThis.cache = cache;
    })();
    """

    // MARK: - Swift 密码学辅助

    static func aes(data: [UInt8], key: [UInt8], iv: [UInt8]?, encrypt: Bool, ecb: Bool,
                    pkcs7: Bool = true) -> [UInt8]? {
        guard !key.isEmpty, key.count == 16 || key.count == 24 || key.count == 32 else { return nil }
        var outLength = 0
        // 注意：NSMutableData(capacity:) 的 length 是 0，CCCrypt 的输出容量必须单独给。
        let capacity = data.count + (pkcs7 ? kCCBlockSizeAES128 : 0)
        guard let buffer = NSMutableData(capacity: capacity) else { return nil }
        var options: UInt32 = pkcs7 ? UInt32(kCCOptionPKCS7Padding) : 0
        if ecb { options |= UInt32(kCCOptionECBMode) }
        let status = CCCrypt(encrypt ? CCOperation(kCCEncrypt) : CCOperation(kCCDecrypt),
                             CCAlgorithm(kCCAlgorithmAES128),
                             options,
                             key, key.count,
                             ecb ? nil : (iv ?? [UInt8](repeating: 0, count: kCCBlockSizeAES128)),
                             data, data.count,
                             buffer.mutableBytes, capacity,
                             &outLength)
        guard status == kCCSuccess, outLength > 0 else { return nil }
        let bytes = UnsafeBufferPointer(start: buffer.bytes.assumingMemoryBound(to: UInt8.self),
                                        count: outLength)
        return Array(bytes)
    }

    static func gzipCompress(_ data: Data) -> Data? {
        let header = Data([0x1f, 0x8b, 0x08, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0xff])
        guard let deflated = rawDeflate(data) else { return nil }
        return header + deflated + crc32(data) + isize(data.count)
    }

    static func gzipDecompress(_ data: Data) -> Data? {
        // 最小 gzip 头解析（10 字节 + 可选字段），标准场景 FLG=0。
        guard data.count > 18, data.prefix(3) == Data([0x1f, 0x8b, 0x08]) else { return nil }
        let flags = data[data.startIndex + 3]
        var offset = data.startIndex + 10
        if flags & 0x04 != 0 { // FEXTRA
            guard offset + 2 <= data.endIndex else { return nil }
            let xlen = Int(data[offset]) | (Int(data[data.index(after: offset)]) << 8)
            offset = data.index(offset, offsetBy: 2 + xlen)
        }
        if flags & 0x08 != 0 { // FNAME
            while offset < data.endIndex, data[offset] != 0 { offset = data.index(after: offset) }
            offset = data.index(after: offset)
        }
        if flags & 0x10 != 0 { // FCOMMENT
            while offset < data.endIndex, data[offset] != 0 { offset = data.index(after: offset) }
            offset = data.index(after: offset)
        }
        if flags & 0x02 != 0 { offset = data.index(offset, offsetBy: 2) } // FHCRC
        guard offset < data.endIndex else { return nil }
        return rawInflate(data[offset...])
    }

    private static func rawDeflate(_ data: Data) -> Data? {
        guard !data.isEmpty else { return Data() }
        let capacity = data.count + 64
        var destination = Data(count: capacity)
        let written = destination.withUnsafeMutableBytes { destPtr -> Int in
            data.withUnsafeBytes { srcPtr -> Int in
                compression_encode_buffer(destPtr.bindMemory(to: UInt8.self).baseAddress!, capacity,
                                          srcPtr.bindMemory(to: UInt8.self).baseAddress!, data.count,
                                          nil, COMPRESSION_ZLIB)
            }
        }
        guard written > 0 else { return nil }
        return destination.prefix(written)
    }

    private static func rawInflate(_ data: Data) -> Data? {
        var capacity = max(data.count * 8, 4096)
        for _ in 0..<4 {
            var destination = Data(count: capacity)
            let written = destination.withUnsafeMutableBytes { destPtr -> Int in
                data.withUnsafeBytes { srcPtr -> Int in
                    compression_decode_buffer(destPtr.bindMemory(to: UInt8.self).baseAddress!, capacity,
                                              srcPtr.bindMemory(to: UInt8.self).baseAddress!, data.count,
                                              nil, COMPRESSION_ZLIB)
                }
            }
            if written > 0, written < capacity { return destination.prefix(written) }
            capacity *= 4
        }
        return nil
    }

    private static func crc32(_ data: Data) -> Data {
        var crc: UInt32 = 0xFFFFFFFF
        for byte in data {
            crc ^= UInt32(byte)
            for _ in 0..<8 {
                crc = (crc & 1) != 0 ? (crc >> 1) ^ 0xEDB88320 : crc >> 1
            }
        }
        crc = ~crc
        return withUnsafeBytes(of: crc.littleEndian) { Data($0) }
    }

    private static func isize(_ count: Int) -> Data {
        withUnsafeBytes(of: UInt32(truncatingIfNeeded: count).littleEndian) { Data($0) }
    }

    // MARK: - 编解码辅助

    static func encodeData(_ text: String, charsetName: String) -> Data? {
        let name = charsetName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if name.contains("iso-8859-1") || name.contains("latin1") {
            var bytes: [UInt8] = []
            for scalar in text.unicodeScalars {
                if scalar.value < 256 { bytes.append(UInt8(scalar.value)) }
                else { return text.data(using: .utf8) }
            }
            return Data(bytes)
        }
        let encoding = BookSourceNetwork.encoding(forName: name.isEmpty ? nil : name)
        return text.data(using: encoding)
    }

    static func decodeData(_ data: Data, charsetName: String) -> String {
        let name = charsetName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if name.contains("iso-8859-1") || name.contains("latin1") {
            return String(data.map { Character(UnicodeScalar($0)) })
        }
        return BookSourceNetwork.decode(data, charset: name.isEmpty ? nil : name, response: nil)
    }
}

// MARK: - Android 图形垫片

/// `ruleContent.imageDecode` 用到的 Android 图形最小实现（BitmapFactory / Bitmap / Canvas）。
///
/// 部分漫画源（禁漫等）把图片按条带打乱后返回，再在 imageDecode 里用 Android 的
/// `BitmapFactory.decodeByteArray` + `Bitmap.createBitmap` + `Canvas.drawBitmap`
/// 重新拼合。这里用 CoreGraphics / ImageIO 实现同样的语义：
/// - `decode`：解码成 CGImage；
/// - `create`：创建 ARGB_8888 画布；
/// - `draw`：把源位图的某个矩形（左上原点）搬到目标位图的指定矩形（左上原点）；
/// - `compress`：输出 PNG / JPEG 字节。
///
/// 每个 JSContext 各自持有一个 registry（由原生 block 捕获），随上下文释放。
private final class AndroidGraphicsRegistry {
    private var images: [Int: CGImage] = [:]
    private var contexts: [Int: CGContext] = [:]
    private var nextHandle = 1

    func decode(_ data: Data) -> Int {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return 0 }
        return store(image)
    }

    func create(width: Int, height: Int) -> Int {
        guard width > 0, height > 0, width <= 12000, height <= 60000 else { return 0 }
        guard let context = CGContext(data: nil, width: width, height: height,
                                      bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
            return 0
        }
        let handle = nextHandle
        nextHandle += 1
        contexts[handle] = context
        return handle
    }

    func width(_ handle: Int) -> Int {
        images[handle]?.width ?? contexts[handle]?.width ?? 0
    }

    func height(_ handle: Int) -> Int {
        images[handle]?.height ?? contexts[handle]?.height ?? 0
    }

    func draw(dst: Int, src: Int,
              sx: Int, sy: Int, right: Int, bottom: Int,
              dx: Int, dy: Int, dRight: Int, dBottom: Int) {
        guard let context = contexts[dst], let image = images[src] else { return }
        let sourceLeft = max(0, sx), sourceTop = max(0, sy)
        let cropWidth = min(right, image.width) - sourceLeft
        let cropHeight = min(bottom, image.height) - sourceTop
        guard cropWidth > 0, cropHeight > 0,
              let cropped = image.cropping(to: CGRect(x: sourceLeft, y: sourceTop,
                                                      width: cropWidth, height: cropHeight)) else { return }
        let targetWidth = dRight - dx, targetHeight = dBottom - dy
        guard targetWidth > 0, targetHeight > 0 else { return }
        // Android Rect 是左上原点；CGBitmapContext 默认左下原点，需要翻转 y。
        let target = CGRect(x: dx, y: context.height - dBottom,
                            width: targetWidth, height: targetHeight)
        context.draw(cropped, in: target)
    }

    func compress(_ handle: Int, format: String, quality: Int) -> Data? {
        let image: CGImage?
        if let stored = images[handle] {
            image = stored
        } else {
            image = contexts[handle]?.makeImage()
        }
        guard let image else { return nil }
        let upper = format.uppercased()
        let type: CFString = (upper.contains("JPEG") || upper.contains("JPG"))
            ? "public.jpeg" as CFString
            : "public.png" as CFString
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output, type, 1, nil) else {
            return nil
        }
        let clamped = Double(max(0, min(100, quality))) / 100.0
        CGImageDestinationAddImage(destination, image,
                                   [kCGImageDestinationLossyCompressionQuality: clamped] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return output as Data
    }

    func recycle(_ handle: Int) {
        images.removeValue(forKey: handle)
        contexts.removeValue(forKey: handle)
    }

    private func store(_ image: CGImage) -> Int {
        let handle = nextHandle
        nextHandle += 1
        images[handle] = image
        return handle
    }
}

extension LegadoJavaRuntime {
    /// 读取 JS 侧的字节数组（支持 Uint8Array / 普通数组）。
    fileprivate static func jsBytes(from value: JSValue, offset: Int, length: Int) -> [UInt8] {
        guard !value.isUndefined, !value.isNull else { return [] }
        let start = max(0, offset)
        if let js = value.context {
            let context = js.jsGlobalContextRef!
            if JSValueGetTypedArrayType(context, value.jsValueRef, nil) != kJSTypedArrayTypeNone,
               let object = JSValueToObject(context, value.jsValueRef, nil) {
                let byteLength = Int(JSObjectGetTypedArrayByteLength(context, object, nil))
                if let pointer = JSObjectGetTypedArrayBytesPtr(context, object, nil), byteLength > 0 {
                    let from = min(start, byteLength)
                    let count = max(0, min(length, byteLength - from))
                    guard count > 0 else { return [] }
                    let base = pointer.assumingMemoryBound(to: UInt8.self).advanced(by: from)
                    return Array(UnsafeBufferPointer(start: base, count: count))
                }
            }
        }
        guard let array = value.toArray() else { return [] }
        let from = min(start, array.count)
        let count = max(0, min(length, array.count - from))
        guard count > 0 else { return [] }
        var bytes: [UInt8] = []
        bytes.reserveCapacity(count)
        for index in from..<(from + count) {
            if let number = array[index] as? NSNumber {
                bytes.append(UInt8(truncatingIfNeeded: number.intValue))
            }
        }
        return bytes
    }

    /// 把 Data 写成 JS 的 Uint8Array（避免逐字节桥接）。
    static func makeUint8Array(_ data: Data, in js: JSContext) -> JSValue? {
        guard let value = js.evaluateScript("new Uint8Array(\(data.count))") else { return nil }
        guard !data.isEmpty else { return value }
        let context = js.jsGlobalContextRef!
        guard let object = JSValueToObject(context, value.jsValueRef, nil),
              let pointer = JSObjectGetTypedArrayBytesPtr(context, object, nil) else { return nil }
        data.withUnsafeBytes { raw in
            if let base = raw.baseAddress { memcpy(pointer, base, data.count) }
        }
        return value
    }
}
