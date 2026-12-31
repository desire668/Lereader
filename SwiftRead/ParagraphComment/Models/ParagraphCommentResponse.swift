import Foundation

enum ParagraphCommentDecoding {
    static func string<K: CodingKey>(_ container: KeyedDecodingContainer<K>, _ key: K) -> String? {
        if let value = try? container.decodeIfPresent(String.self, forKey: key) {
            return value
        }
        if let value = try? container.decodeIfPresent(Int64.self, forKey: key) {
            return String(value)
        }
        if let value = try? container.decodeIfPresent(Double.self, forKey: key) {
            return String(value)
        }
        if let value = try? container.decodeIfPresent(Bool.self, forKey: key) {
            return value ? "true" : "false"
        }
        return nil
    }

    static func int<K: CodingKey>(_ container: KeyedDecodingContainer<K>, _ key: K) -> Int? {
        if let value = try? container.decodeIfPresent(Int.self, forKey: key) {
            return value
        }
        if let value = try? container.decodeIfPresent(Double.self, forKey: key) {
            return Int(value)
        }
        if let value = try? container.decodeIfPresent(String.self, forKey: key) {
            return Int(value.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        if let value = try? container.decodeIfPresent(Bool.self, forKey: key) {
            return value ? 1 : 0
        }
        return nil
    }

    static func bool<K: CodingKey>(_ container: KeyedDecodingContainer<K>, _ key: K) -> Bool? {
        if let value = try? container.decodeIfPresent(Bool.self, forKey: key) {
            return value
        }
        if let value = try? container.decodeIfPresent(Int.self, forKey: key) {
            return value != 0
        }
        if let value = try? container.decodeIfPresent(String.self, forKey: key) {
            switch value.lowercased() {
            case "true", "1", "yes": return true
            case "false", "0", "no": return false
            default: return nil
            }
        }
        return nil
    }

    static func stableHash(_ text: String) -> String {
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in text.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x100000001b3
        }
        return String(hash, radix: 16)
    }
}

enum ParagraphCommentJSONValue: Codable, Sendable {
    case string(String)
    case number(Double)
    case bool(Bool)
    case object([String: ParagraphCommentJSONValue])
    case array([ParagraphCommentJSONValue])
    case null

    init(from decoder: Decoder) throws {
        if let keyed = try? decoder.container(keyedBy: DynamicCodingKey.self) {
            var object: [String: ParagraphCommentJSONValue] = [:]
            for key in keyed.allKeys {
                object[key.stringValue] = try keyed.decode(ParagraphCommentJSONValue.self, forKey: key)
            }
            self = .object(object)
            return
        }
        if var unkeyed = try? decoder.unkeyedContainer() {
            var array: [ParagraphCommentJSONValue] = []
            while !unkeyed.isAtEnd {
                array.append(try unkeyed.decode(ParagraphCommentJSONValue.self))
            }
            self = .array(array)
            return
        }
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let value = try? container.decode(Bool.self) {
            self = .bool(value)
        } else if let value = try? container.decode(String.self) {
            self = .string(value)
        } else if let value = try? container.decode(Double.self) {
            self = .number(value)
        } else {
            self = .null
        }
    }

    func encode(to encoder: Encoder) throws {
        switch self {
        case .string(let value):
            var container = encoder.singleValueContainer()
            try container.encode(value)
        case .number(let value):
            var container = encoder.singleValueContainer()
            try container.encode(value)
        case .bool(let value):
            var container = encoder.singleValueContainer()
            try container.encode(value)
        case .object(let value):
            var container = encoder.container(keyedBy: DynamicCodingKey.self)
            for (key, item) in value {
                try container.encode(item, forKey: DynamicCodingKey(key))
            }
        case .array(let value):
            var container = encoder.unkeyedContainer()
            for item in value {
                try container.encode(item)
            }
        case .null:
            var container = encoder.singleValueContainer()
            try container.encodeNil()
        }
    }

    func decoded<T: Decodable>(_ type: T.Type) throws -> T {
        let data = try JSONEncoder().encode(self)
        return try JSONDecoder().decode(type, from: data)
    }
}

private struct DynamicCodingKey: CodingKey {
    let stringValue: String
    let intValue: Int?

    init(_ string: String) {
        self.stringValue = string
        self.intValue = nil
    }

    init?(stringValue: String) {
        self.init(stringValue)
    }

    init?(intValue: Int) {
        self.stringValue = String(intValue)
        self.intValue = intValue
    }
}

struct LossyDecodableArray<Element: Decodable>: Decodable {
    let elements: [Element]

    init(from decoder: Decoder) throws {
        let raw = try [ParagraphCommentJSONValue](from: decoder)
        self.elements = raw.compactMap { try? $0.decoded(Element.self) }
    }
}

struct ParagraphCommentAPIEnvelope<Payload: Decodable>: Decodable {
    let code: Int?
    let msg: String?
    let data: Payload?

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.code = ParagraphCommentDecoding.int(container, .code)
        self.msg = ParagraphCommentDecoding.string(container, .msg)
        self.data = try? container.decodeIfPresent(Payload.self, forKey: .data)
    }

    private enum CodingKeys: String, CodingKey {
        case code, msg, data
    }
}

struct ParagraphCommentSummaryData: Decodable {
    let enableReview: Bool
    let list: [ParagraphCommentSummary]

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.enableReview = ParagraphCommentDecoding.bool(container, .enableReview) ?? true
        self.list = (try? container.decode(LossyDecodableArray<ParagraphCommentSummary>.self,
                                           forKey: .list))?.elements ?? []
    }

    private enum CodingKeys: String, CodingKey {
        case enableReview, list
    }
}

struct ParagraphCommentListData: Decodable {
    let total: Int
    let isEnd: Bool
    let list: [ParagraphComment]

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.total = max(0, ParagraphCommentDecoding.int(container, .total) ?? 0)
        self.isEnd = ParagraphCommentDecoding.bool(container, .isEnd) ?? false
        self.list = (try? container.decode(LossyDecodableArray<ParagraphComment>.self,
                                           forKey: .list))?.elements ?? []
    }

    private enum CodingKeys: String, CodingKey {
        case total, isEnd, list
    }
}

struct ParagraphCommentChapterPayload: Equatable, Sendable {
    let section: ParagraphCommentSection
    let sourceParagraphs: [QidianSourceParagraph]
}

typealias QidianChapterCommentPayload = ParagraphCommentChapterPayload

enum ParagraphCommentAPIError: LocalizedError, Equatable {
    case invalidResponse
    case httpStatus(Int)
    case api(code: Int, message: String)
    case unsupportedProvider
    case csrfRequired
    case browserVerificationRequired
    case timeout
    case cancelled
    case network(String)

    var errorDescription: String? {
        switch self {
        case .invalidResponse:
            return "段评数据格式异常"
        case .httpStatus(let code):
            return "段评服务返回 HTTP \(code)"
        case .api(_, let message):
            let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? "段评服务暂时不可用" : trimmed
        case .unsupportedProvider:
            return "未找到匹配的起点或番茄章节"
        case .csrfRequired:
            return "段评服务需要浏览器验证"
        case .browserVerificationRequired:
            return "需要完成网站验证后重试"
        case .timeout:
            return "段评加载超时"
        case .cancelled:
            return "段评请求已取消"
        case .network(let message):
            return message.isEmpty ? "网络连接失败" : "网络连接失败：\(message)"
        }
    }
}
