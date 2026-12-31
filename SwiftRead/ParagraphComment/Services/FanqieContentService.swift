import Compression
import Foundation

protocol FanqieContentLoading: Sendable {
    func sourceParagraphs(bookID: String,
                          chapterID: String,
                          timeout: TimeInterval) async throws -> [ParagraphCommentSourceParagraph]
}

actor FanqieContentService: FanqieContentLoading {
    static let shared = FanqieContentService()

    private struct KeyCache: Codable {
        let key: String
        let savedAt: TimeInterval
    }

    private let api: FanqieSignedAPI
    private let root: URL
    private let now: @Sendable () -> Date
    private let keyTTL: TimeInterval
    private var cachedKey: KeyCache?

    init(api: FanqieSignedAPI = FanqieSignedAPI(),
         root: URL? = nil,
         keyTTL: TimeInterval = 7 * 24 * 60 * 60,
         now: @escaping @Sendable () -> Date = { Date() }) {
        self.api = api
        if let root {
            self.root = root
        } else {
            self.root = AppPaths.applicationSupport
                .appendingPathComponent("Fanqie", isDirectory: true)
        }
        self.keyTTL = keyTTL
        self.now = now
    }

    func sourceParagraphs(bookID: String,
                          chapterID: String,
                          timeout: TimeInterval = 20) async throws -> [ParagraphCommentSourceParagraph] {
        var key = try await contentKey(forceRefresh: false, timeout: timeout)
        for attempt in 0..<2 {
            let item = try await batchFull(bookID: bookID,
                                           chapterID: chapterID,
                                           timeout: timeout)
            if let html = decodeChapterHTML(item, key: key) {
                let paragraphs = Self.extractParagraphs(html: html)
                if !paragraphs.isEmpty { return paragraphs }
            }
            guard attempt == 0 else { break }
            key = try await contentKey(forceRefresh: true, timeout: timeout)
        }
        throw ParagraphCommentAPIError.invalidResponse
    }

    private func contentKey(forceRefresh: Bool,
                            timeout: TimeInterval) async throws -> String {
        if !forceRefresh, let cachedKey {
            if keyTTL <= 0 || now().timeIntervalSince1970 - cachedKey.savedAt < keyTTL {
                return cachedKey.key
            }
        }
        if !forceRefresh, let diskKey = loadKeyFromDisk() {
            cachedKey = diskKey
            return diskKey.key
        }
        let key = try await registerKey(timeout: timeout)
        let entry = KeyCache(key: key, savedAt: now().timeIntervalSince1970)
        cachedKey = entry
        saveKeyToDisk(entry)
        return key
    }

    private func registerKey(timeout: TimeInterval) async throws -> String {
        let device = try await api.currentDevice()
        let ivText = FanqieCrypto.randomHex(8)
        let iv = Data(ivText.utf8)
        guard let deviceBytes = Self.decimalLE64(device.deviceID) else {
            throw ParagraphCommentAPIError.invalidResponse
        }
        let payload = deviceBytes + Data(repeating: 0, count: 8)
        guard let encrypted = FanqieCrypto.aesCBC(data: payload,
                                                  key: FanqieCrypto.hardcodedContentKey,
                                                  iv: iv,
                                                  encrypt: true) else {
            throw ParagraphCommentAPIError.invalidResponse
        }
        let content = (iv + encrypted).base64EncodedString()
        let body: [String: Any] = ["content": content, "keyver": 1]
        let bodyData: Data
        do {
            bodyData = try JSONSerialization.data(withJSONObject: body, options: [])
        } catch {
            throw ParagraphCommentAPIError.invalidResponse
        }
        let response = try await api.post(path: "/reading/crypt/registerkey",
                                          body: bodyData,
                                          timeout: timeout)
        guard let encoded = response["data"]?["key"]?.fanqieString,
              let raw = Data(base64Encoded: encoded),
              raw.count > 16 else {
            throw ParagraphCommentAPIError.invalidResponse
        }
        let ivData = Data(raw.prefix(16))
        let cipher = Data(raw.dropFirst(16))
        guard let plain = FanqieCrypto.aesCBC(data: cipher,
                                              key: FanqieCrypto.hardcodedContentKey,
                                              iv: ivData,
                                              encrypt: false),
              !plain.isEmpty else {
            throw ParagraphCommentAPIError.invalidResponse
        }
        return plain.map { String(format: "%02X", $0) }.joined()
    }

    private func batchFull(bookID: String,
                           chapterID: String,
                           timeout: TimeInterval) async throws -> ParagraphCommentJSONValue {
        let response = try await api.get(
            path: "/reading/reader/batch_full/v",
            extraQuery: [
                ("item_ids", chapterID),
                ("key_register_ts", "0"),
                ("book_id", bookID),
                ("req_type", "1")
            ],
            timeout: timeout)
        guard let data = response["data"] else {
            throw ParagraphCommentAPIError.invalidResponse
        }
        var item = data[chapterID]
        if item == nil, let object = data.fanqieObject, let first = object.values.first {
            item = first
        }
        if let list = item?.fanqieArray, let first = list.first {
            item = first
        }
        guard let item else {
            throw ParagraphCommentAPIError.invalidResponse
        }
        return item
    }

    private func decodeChapterHTML(_ item: ParagraphCommentJSONValue,
                                   key: String) -> String? {
        guard let content = item["content"]?.fanqieString
                ?? item["origin_content"]?.fanqieString,
              !content.isEmpty,
              content != "Invalid" else { return nil }
        let cryptStatus = item["crypt_status"]?.fanqieInt ?? 0
        let compressStatus = item["compress_status"]?.fanqieInt ?? 0
        let raw: Data
        if cryptStatus == 0, !key.isEmpty {
            guard let decoded = Self.decryptContent(content, keyHex: key) else { return nil }
            raw = decoded
        } else {
            raw = Data(content.utf8)
        }
        let decompressed = Self.maybeDecompress(raw, compressStatus: compressStatus)
        return String(data: decompressed, encoding: .utf8)
    }

    private func loadKeyFromDisk() -> KeyCache? {
        let url = root.appendingPathComponent("v1key.json")
        guard let data = try? Data(contentsOf: url),
              let entry = try? JSONDecoder().decode(KeyCache.self, from: data) else {
            return nil
        }
        if keyTTL > 0, now().timeIntervalSince1970 - entry.savedAt >= keyTTL {
            return nil
        }
        return entry
    }

    private func saveKeyToDisk(_ entry: KeyCache) {
        do {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let url = root.appendingPathComponent("v1key.json")
            let data = try JSONEncoder().encode(entry)
            try data.write(to: url, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600],
                                                   ofItemAtPath: url.path)
        } catch {
            // 密钥缓存失败时下次重新注册。
        }
    }

    private static func decryptContent(_ base64: String, keyHex: String) -> Data? {
        guard let raw = Data(base64Encoded: base64),
              raw.count > 16,
              let key = dataFromHex(keyHex) else { return nil }
        return FanqieCrypto.aesCBC(data: Data(raw.dropFirst(16)),
                                   key: key,
                                   iv: Data(raw.prefix(16)),
                                   encrypt: false)
    }

    private static func maybeDecompress(_ data: Data, compressStatus: Int) -> Data {
        if data.count > 18, data.prefix(3) == Data([0x1f, 0x8b, 0x08]) {
            if let inflated = gzipDecompress(data) { return inflated }
        }
        if data.count > 6, data.first == 0x78 {
            if let inflated = inflateRaw(Data(data.dropFirst(2).dropLast(4))) {
                return inflated
            }
        }
        if compressStatus > 0, let inflated = inflateRaw(data) {
            return inflated
        }
        return data
    }

    private static func gzipDecompress(_ data: Data) -> Data? {
        guard data.count > 18, data.prefix(3) == Data([0x1f, 0x8b, 0x08]) else { return nil }
        let bytes = [UInt8](data)
        let flags = bytes[3]
        var offset = 10
        if flags & 0x04 != 0 {
            guard offset + 2 <= bytes.count else { return nil }
            let xlen = Int(bytes[offset]) | (Int(bytes[offset + 1]) << 8)
            offset += 2 + xlen
        }
        if flags & 0x08 != 0 {
            while offset < bytes.count, bytes[offset] != 0 { offset += 1 }
            offset += 1
        }
        if flags & 0x10 != 0 {
            while offset < bytes.count, bytes[offset] != 0 { offset += 1 }
            offset += 1
        }
        if flags & 0x02 != 0 { offset += 2 }
        guard offset + 8 <= bytes.count else { return nil }
        return inflateRaw(Data(bytes[offset..<(bytes.count - 8)]))
    }

    private static func inflateRaw(_ data: Data) -> Data? {
        guard !data.isEmpty else { return Data() }
        var capacity = max(data.count * 8, 4096)
        for _ in 0..<5 {
            var output = Data(count: capacity)
            let written = output.withUnsafeMutableBytes { destination in
                data.withUnsafeBytes { source in
                    compression_decode_buffer(
                        destination.bindMemory(to: UInt8.self).baseAddress!,
                        capacity,
                        source.bindMemory(to: UInt8.self).baseAddress!,
                        data.count,
                        nil,
                        COMPRESSION_ZLIB)
                }
            }
            if written > 0, written < capacity {
                return Data(output.prefix(written))
            }
            capacity *= 4
        }
        return nil
    }

    static func extractParagraphs(html: String) -> [ParagraphCommentSourceParagraph] {
        var result: [ParagraphCommentSourceParagraph] = []
        guard let paragraphRegex = try? NSRegularExpression(
            pattern: #"<p([^>]*)>(.*?)</p>"#,
            options: [.caseInsensitive, .dotMatchesLineSeparators]),
              let indexRegex = try? NSRegularExpression(pattern: #"idx="(\d+)""#,
                                                        options: [.caseInsensitive]) else {
            return result
        }
        let ns = html as NSString
        let matches = paragraphRegex.matches(in: html,
                                             range: NSRange(location: 0, length: ns.length))
        var sequence = 0
        for match in matches {
            guard match.numberOfRanges >= 3 else { continue }
            let attributes = ns.substring(with: match.range(at: 1))
            let inner = ns.substring(with: match.range(at: 2))
            var text = inner.replacingOccurrences(of: #"<[^>]+>"#,
                                                  with: "",
                                                  options: .regularExpression)
            text = HTMLEntity.decode(text)
                .replacingOccurrences(of: "\u{00A0}", with: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            let attributeNS = attributes as NSString
            let index: Int
            if let indexMatch = indexRegex.firstMatch(
                in: attributes,
                range: NSRange(location: 0, length: attributeNS.length)),
               indexMatch.numberOfRanges >= 2,
               let parsed = Int(attributeNS.substring(with: indexMatch.range(at: 1))) {
                index = parsed
            } else {
                index = sequence
            }
            result.append(ParagraphCommentSourceParagraph(segmentID: index + 1,
                                                          text: text,
                                                          isTitle: false))
            sequence += 1
        }
        return result
    }

    private static func decimalLE64(_ value: String) -> Data? {
        guard !value.isEmpty, value.allSatisfy(\.isNumber) else { return nil }
        var digits = value.map { Int(String($0))! }
        var bytes: [UInt8] = []
        for _ in 0..<8 {
            var carry = 0
            var quotient: [Int] = []
            for digit in digits {
                let number = carry * 10 + digit
                let next = number / 256
                carry = number % 256
                if !quotient.isEmpty || next != 0 {
                    quotient.append(next)
                }
            }
            bytes.append(UInt8(carry))
            digits = quotient
        }
        return Data(bytes)
    }

    private static func dataFromHex(_ value: String) -> Data? {
        let characters = Array(value)
        guard characters.count % 2 == 0 else { return nil }
        var bytes: [UInt8] = []
        var index = 0
        while index < characters.count {
            guard let byte = UInt8(String(characters[index...index + 1]), radix: 16) else {
                return nil
            }
            bytes.append(byte)
            index += 2
        }
        return Data(bytes)
    }
}
