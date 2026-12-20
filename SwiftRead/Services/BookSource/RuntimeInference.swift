import Foundation

/// 一次书源操作所处的业务阶段。推断结果只在同一阶段内生效。
enum BookSourceBusinessStage: String, Codable, CaseIterable, Sendable {
    case explore
    case search
    case bookInfo
    case toc
    case content
    case comicContent
    case webContext
    case other
}

enum RuntimeInferenceKind: String, Codable, CaseIterable, Sendable {
    case responseMIME
    case responseContentKind
    case responseCharset
    case jsonStructure
    case normalizedURL
    case dynamicPaginationURLs
    case requestMethod
    case pageContext
    case cookieState
    case webContextState
    case ruleFallback
}

enum RuntimeInferenceDataSource: String, Codable, Sendable {
    case requestSpecification
    case responseHeader
    case responseBody
    case networkObservation
    case paginationRule
    case webContext
    case cookieStore
    case ruleFallback
}

/// 推断值保持强类型，避免把 MIME、URL、分页数组混进同一个字符串袋。
struct RuntimeInferenceValue: Codable, Equatable, Sendable {
    let textValue: String?
    let listValue: [String]?
    let numberValue: Double?
    let boolValue: Bool?
    let objectValue: [String: String]?

    static func text(_ value: String) -> RuntimeInferenceValue {
        RuntimeInferenceValue(textValue: value, listValue: nil, numberValue: nil,
                              boolValue: nil, objectValue: nil)
    }

    static func list(_ value: [String]) -> RuntimeInferenceValue {
        RuntimeInferenceValue(textValue: nil, listValue: value, numberValue: nil,
                              boolValue: nil, objectValue: nil)
    }

    static func number(_ value: Double) -> RuntimeInferenceValue {
        RuntimeInferenceValue(textValue: nil, listValue: nil, numberValue: value,
                              boolValue: nil, objectValue: nil)
    }

    static func bool(_ value: Bool) -> RuntimeInferenceValue {
        RuntimeInferenceValue(textValue: nil, listValue: nil, numberValue: nil,
                              boolValue: value, objectValue: nil)
    }

    static func object(_ value: [String: String]) -> RuntimeInferenceValue {
        RuntimeInferenceValue(textValue: nil, listValue: nil, numberValue: nil,
                              boolValue: nil, objectValue: value)
    }
}

enum RuntimeInferenceInvalidationCondition: String, Codable, Sendable {
    case timeToLive
    case declarationRevisionChanged
    case requestScopeChanged
    case explicitInvalidation
}

struct RuntimeInferenceInvalidation: Codable, Equatable, Sendable {
    let validUntil: Date?
    let conditions: [RuntimeInferenceInvalidationCondition]

    static func standard(validUntil: Date) -> RuntimeInferenceInvalidation {
        RuntimeInferenceInvalidation(
            validUntil: validUntil,
            conditions: [.timeToLive, .declarationRevisionChanged,
                         .requestScopeChanged, .explicitInvalidation])
    }

    func isExpired(at date: Date) -> Bool {
        guard conditions.contains(.timeToLive), let validUntil else { return false }
        return date >= validUntil
    }
}

/// 推断的适用边界：书源、声明版本、业务阶段、请求上下文和任务。
struct RuntimeInferenceScope: Codable, Equatable, Hashable, Sendable {
    let sourceID: UUID
    let declarationRevision: String
    let stage: BookSourceBusinessStage
    let requestURL: String
    let requestContextKey: String
    let taskID: UUID?

    init(sourceID: UUID,
         declarationRevision: String,
         stage: BookSourceBusinessStage,
         requestURL: String,
         requestContextKey: String,
         taskID: UUID?) {
        self.sourceID = sourceID
        self.declarationRevision = declarationRevision
        self.stage = stage
        self.requestURL = BookSourceResponseInferenceAnalyzer.normalizedURL(requestURL)
        self.requestContextKey = requestContextKey
        self.taskID = taskID
    }
}

struct RuntimeInferenceRecord: Codable, Equatable, Sendable {
    let scope: RuntimeInferenceScope
    let kind: RuntimeInferenceKind
    let value: RuntimeInferenceValue
    let confidence: Double
    let producedAt: Date
    let dataSource: RuntimeInferenceDataSource
    let invalidation: RuntimeInferenceInvalidation

    init(scope: RuntimeInferenceScope,
         kind: RuntimeInferenceKind,
         value: RuntimeInferenceValue,
         confidence: Double,
         producedAt: Date,
         dataSource: RuntimeInferenceDataSource,
         invalidation: RuntimeInferenceInvalidation) {
        self.scope = scope
        self.kind = kind
        self.value = value
        self.confidence = min(1, max(0, confidence))
        self.producedAt = producedAt
        self.dataSource = dataSource
        self.invalidation = invalidation
    }

    func isValid(at date: Date) -> Bool {
        !invalidation.isExpired(at: date)
    }
}

/// 进程内运行时推断仓库。
///
/// 仅保存当前进程的请求观测、自动回退与任务分页结果；不写书源 JSON，
/// 不跨进程持久化，因此不会把一次请求的结果变成书源永久配置。
final class InferenceStore: @unchecked Sendable {
    static let shared = InferenceStore()

    let defaultLifetime: TimeInterval
    private let maxEntries: Int
    private let lock = NSLock()
    private var storage: [String: RuntimeInferenceRecord] = [:]

    init(defaultLifetime: TimeInterval = 300, maxEntries: Int = 2_048) {
        self.defaultLifetime = max(1, defaultLifetime)
        self.maxEntries = max(16, maxEntries)
    }

    func record(_ record: RuntimeInferenceRecord) {
        lock.lock()
        storage[key(for: record)] = record
        evictIfNeededLocked()
        lock.unlock()
    }

    func record(_ records: [RuntimeInferenceRecord]) {
        guard !records.isEmpty else { return }
        lock.lock()
        for record in records {
            storage[key(for: record)] = record
        }
        evictIfNeededLocked()
        lock.unlock()
    }

    func records(for scope: RuntimeInferenceScope,
                 at date: Date = Date()) -> [RuntimeInferenceRecord] {
        lock.lock()
        removeExpiredLocked(at: date)
        let matches = storage.values.filter {
            $0.scope == scope && $0.isValid(at: date)
        }
        lock.unlock()
        return matches.sorted {
            if $0.kind.rawValue == $1.kind.rawValue {
                return $0.producedAt > $1.producedAt
            }
            return $0.kind.rawValue < $1.kind.rawValue
        }
    }

    func latest(kind: RuntimeInferenceKind,
                for scope: RuntimeInferenceScope,
                at date: Date = Date()) -> RuntimeInferenceRecord? {
        records(for: scope, at: date)
            .first { $0.kind == kind }
    }

    func invalidate(sourceID: UUID) {
        lock.lock()
        storage = storage.filter { $0.value.scope.sourceID != sourceID }
        lock.unlock()
    }

    func invalidate(sourceID: UUID, keepingRevision revision: String) {
        lock.lock()
        storage = storage.filter {
            $0.value.scope.sourceID != sourceID
                || $0.value.scope.declarationRevision == revision
        }
        lock.unlock()
    }

    @discardableResult
    func removeExpired(at date: Date = Date()) -> Int {
        lock.lock()
        let before = storage.count
        removeExpiredLocked(at: date)
        let removed = before - storage.count
        lock.unlock()
        return removed
    }

    func removeAll() {
        lock.lock()
        storage.removeAll()
        lock.unlock()
    }

    var recordCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return storage.count
    }

    private func key(for record: RuntimeInferenceRecord) -> String {
        var components = [
            record.scope.sourceID.uuidString,
            record.scope.declarationRevision,
            record.scope.stage.rawValue,
            record.scope.requestContextKey,
            record.scope.taskID?.uuidString ?? "-",
            record.scope.requestURL,
            record.kind.rawValue
        ]
        if record.kind == .ruleFallback {
            components.append(valueFingerprint(record.value))
        }
        return components.joined(separator: "\u{1F}")
    }

    private func valueFingerprint(_ value: RuntimeInferenceValue) -> String {
        let payload: String
        if let object = value.objectValue {
            payload = object.sorted { $0.key < $1.key }
                .map { "\($0.key)=\($0.value)" }
                .joined(separator: "\u{1E}")
        } else if let list = value.listValue {
            payload = list.joined(separator: "\u{1E}")
        } else if let text = value.textValue {
            payload = text
        } else if let number = value.numberValue {
            payload = "\(number)"
        } else {
            payload = "\(value.boolValue ?? false)"
        }
        var hash: UInt64 = 14_695_981_039_346_656_037
        for byte in payload.utf8 {
            hash ^= UInt64(byte)
            hash &*= 1_099_511_628_211
        }
        return String(hash, radix: 16)
    }

    private func removeExpiredLocked(at date: Date) {
        storage = storage.filter { !$0.value.invalidation.isExpired(at: date) }
    }

    private func evictIfNeededLocked() {
        guard storage.count > maxEntries else { return }
        let ordered = storage.sorted { $0.value.producedAt < $1.value.producedAt }
        let removeCount = storage.count - maxEntries
        for entry in ordered.prefix(removeCount) {
            storage.removeValue(forKey: entry.key)
        }
    }
}

struct BookSourceResponseInferenceInput {
    let data: Data
    let text: String
    let headers: [String: String]
    let finalURL: String
    let requestMethod: String
    let requestedCharset: String?
    let cookieScope: String?
}

/// 响应观测器：只生成带来源和失效条件的推断记录，不修改请求或书源声明。
enum BookSourceResponseInferenceAnalyzer {
    static let accessControlKey = "response"

    static func inspect(scope: RuntimeInferenceScope,
                        input: BookSourceResponseInferenceInput,
                        producedAt: Date = Date(),
                        lifetime: TimeInterval? = nil) -> [RuntimeInferenceRecord] {
        let expiresAt = producedAt.addingTimeInterval(lifetime ?? InferenceStore.shared.defaultLifetime)
        let invalidation = RuntimeInferenceInvalidation.standard(validUntil: expiresAt)
        var records: [RuntimeInferenceRecord] = []

        let headerMIME = mimeType(from: input.headers)
        let contentKind = detectContentKind(data: input.data, text: input.text)
        let inferredMIME = headerMIME
            ?? mimeType(for: contentKind)
        if let inferredMIME {
            records.append(record(
                scope: scope,
                kind: .responseMIME,
                value: .text(inferredMIME),
                confidence: headerMIME == nil ? 0.82 : 1,
                producedAt: producedAt,
                dataSource: headerMIME == nil ? .responseBody : .responseHeader,
                invalidation: invalidation))
        }

        records.append(record(
            scope: scope,
            kind: .responseContentKind,
            value: .text(contentKind.rawValue),
            confidence: contentKind == .empty ? 1 : 0.96,
            producedAt: producedAt,
            dataSource: .responseBody,
            invalidation: invalidation))

        if let charset = inferredCharset(
            data: input.data,
            explicit: input.requestedCharset,
            headers: input.headers) {
            records.append(record(
                scope: scope,
                kind: .responseCharset,
                value: .text(charset.name),
                confidence: charset.confidence,
                producedAt: producedAt,
                dataSource: charset.dataSource,
                invalidation: invalidation))
        }

        if contentKind == .json,
           let structure = jsonStructure(from: input.data) {
            records.append(record(
                scope: scope,
                kind: .jsonStructure,
                value: .object(structure),
                confidence: 0.98,
                producedAt: producedAt,
                dataSource: .responseBody,
                invalidation: invalidation))
        }

        let normalized = normalizedURL(input.finalURL)
        if !normalized.isEmpty {
            records.append(record(
                scope: scope,
                kind: .normalizedURL,
                value: .text(normalized),
                confidence: 1,
                producedAt: producedAt,
                dataSource: .networkObservation,
                invalidation: invalidation))
        }

        let method = input.requestMethod.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        if !method.isEmpty {
            records.append(record(
                scope: scope,
                kind: .requestMethod,
                value: .text(method),
                confidence: 1,
                producedAt: producedAt,
                dataSource: .requestSpecification,
                invalidation: invalidation))
        }

        if let scopeValue = input.cookieScope?.trimmingCharacters(in: .whitespacesAndNewlines),
           !scopeValue.isEmpty {
            let host = URL(string: input.finalURL)?.host?.lowercased() ?? ""
            records.append(record(
                scope: scope,
                kind: .cookieState,
                value: .object(["scope": scopeValue, "host": host]),
                confidence: 1,
                producedAt: producedAt,
                dataSource: .cookieStore,
                invalidation: invalidation))
        }
        return records
    }

    static func dynamicPaginationRecord(scope: RuntimeInferenceScope,
                                        urls: [String],
                                        producedAt: Date = Date(),
                                        lifetime: TimeInterval? = nil) -> RuntimeInferenceRecord {
        let expiresAt = producedAt.addingTimeInterval(lifetime ?? InferenceStore.shared.defaultLifetime)
        return record(
            scope: scope,
            kind: .dynamicPaginationURLs,
            value: .list(urls.map(normalizedURL).filter { !$0.isEmpty }),
            confidence: 0.9,
            producedAt: producedAt,
            dataSource: .paginationRule,
            invalidation: .standard(validUntil: expiresAt))
    }

    static func record(scope: RuntimeInferenceScope,
                       kind: RuntimeInferenceKind,
                       value: RuntimeInferenceValue,
                       confidence: Double,
                       producedAt: Date = Date(),
                       dataSource: RuntimeInferenceDataSource,
                       invalidation: RuntimeInferenceInvalidation? = nil) -> RuntimeInferenceRecord {
        let fallbackInvalidation = RuntimeInferenceInvalidation.standard(
            validUntil: producedAt.addingTimeInterval(InferenceStore.shared.defaultLifetime))
        return RuntimeInferenceRecord(scope: scope,
                                      kind: kind,
                                      value: value,
                                      confidence: confidence,
                                      producedAt: producedAt,
                                      dataSource: dataSource,
                                      invalidation: invalidation ?? fallbackInvalidation)
    }

    static func normalizedURL(_ raw: String) -> String {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return "" }
        while text.hasSuffix("#") { text.removeLast() }

        guard var components = URLComponents(string: text) else { return text }
        if let scheme = components.scheme { components.scheme = scheme.lowercased() }
        if let host = components.host { components.host = host.lowercased() }
        if (components.scheme == "https" && components.port == 443)
            || (components.scheme == "http" && components.port == 80) {
            components.port = nil
        }
        return components.string ?? text
    }

    static func charsetFromContentType(_ contentType: String?) -> String? {
        guard let contentType else { return nil }
        for part in contentType.components(separatedBy: ";").dropFirst() {
            let trimmed = part.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.lowercased().hasPrefix("charset=") else { continue }
            let value = String(trimmed.dropFirst("charset=".count))
                .trimmingCharacters(in: CharacterSet(charactersIn: " \t\r\n\"'"))
            if !value.isEmpty { return value }
        }
        return nil
    }

    static func sniffHTMLCharset(_ data: Data) -> String? {
        let prefix = String(decoding: data.prefix(16_384), as: UTF8.self)
        let patterns = [
            #"<meta\b[^>]*?charset\s*=\s*["']?\s*([A-Za-z0-9._-]+)"#,
            #"<\?xml\b[^>]*?encoding\s*=\s*["']([A-Za-z0-9._-]+)["']"#
        ]
        let range = NSRange(location: 0, length: (prefix as NSString).length)
        for pattern in patterns {
            guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
                  let match = regex.firstMatch(in: prefix, options: [], range: range),
                  match.numberOfRanges > 1,
                  let valueRange = Range(match.range(at: 1), in: prefix) else {
                continue
            }
            let name = String(prefix[valueRange])
                .trimmingCharacters(in: CharacterSet(charactersIn: " \t\r\n\"'"))
            if !name.isEmpty { return name }
        }
        return nil
    }

    private enum ResponseContentKind: String {
        case html, json, xml, text, binary, empty
    }

    private static func record(scope: RuntimeInferenceScope,
                               kind: RuntimeInferenceKind,
                               value: RuntimeInferenceValue,
                               confidence: Double,
                               producedAt: Date,
                               dataSource: RuntimeInferenceDataSource,
                               invalidation: RuntimeInferenceInvalidation) -> RuntimeInferenceRecord {
        RuntimeInferenceRecord(scope: scope,
                               kind: kind,
                               value: value,
                               confidence: confidence,
                               producedAt: producedAt,
                               dataSource: dataSource,
                               invalidation: invalidation)
    }

    private static func detectContentKind(data: Data, text: String) -> ResponseContentKind {
        if data.isEmpty, text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return .empty
        }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = trimmed.lowercased()
        if lower.hasPrefix("<?xml") { return .xml }
        if lower.hasPrefix("{") || lower.hasPrefix("["),
           let jsonData = trimmed.data(using: .utf8),
           (try? JSONSerialization.jsonObject(with: jsonData,
                                              options: [.fragmentsAllowed])) != nil {
            return .json
        }
        if lower.hasPrefix("<!doctype html")
            || lower.hasPrefix("<html")
            || lower.contains("<head")
            || lower.contains("<body")
            || (lower.contains("<") && lower.contains(">") && lower.contains("</")) {
            return .html
        }
        if looksBinary(data) { return .binary }
        return .text
    }

    private static func looksBinary(_ data: Data) -> Bool {
        guard !data.isEmpty else { return false }
        let prefix = data.prefix(512)
        if prefix.contains(0) { return true }
        let controlCount = prefix.reduce(into: 0) { count, byte in
            if byte < 0x09 || (byte > 0x0D && byte < 0x20) { count += 1 }
        }
        return controlCount > max(1, prefix.count / 10)
    }

    private static func mimeType(from headers: [String: String]) -> String? {
        guard let contentType = headers.first(where: {
            $0.key.lowercased() == "content-type"
        })?.value else { return nil }
        let mime = contentType.components(separatedBy: ";").first?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased() ?? ""
        return mime.isEmpty ? nil : mime
    }

    private static func mimeType(for kind: ResponseContentKind) -> String? {
        switch kind {
        case .html: return "text/html"
        case .json: return "application/json"
        case .xml: return "application/xml"
        case .text: return "text/plain"
        case .binary: return "application/octet-stream"
        case .empty: return nil
        }
    }

    private static func inferredCharset(data: Data,
                                        explicit: String?,
                                        headers: [String: String])
    -> (name: String, confidence: Double, dataSource: RuntimeInferenceDataSource)? {
        if let value = explicit?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty {
            return (value, 1, .requestSpecification)
        }
        let contentType = headers.first(where: {
            $0.key.lowercased() == "content-type"
        })?.value
        if let value = charsetFromContentType(contentType) {
            return (value, 0.95, .responseHeader)
        }
        if let value = sniffHTMLCharset(data) {
            return (value, 0.85, .responseBody)
        }
        guard !data.isEmpty else { return nil }
        if String(data: data, encoding: .utf8) != nil {
            return ("utf-8", 0.65, .responseBody)
        }
        return ("gb18030", 0.45, .responseBody)
    }

    private static func jsonStructure(from data: Data) -> [String: String]? {
        guard let object = try? JSONSerialization.jsonObject(with: data,
                                                             options: [.fragmentsAllowed]) else {
            return nil
        }
        if let dictionary = object as? [String: Any] {
            let keys = dictionary.keys.sorted()
            return [
                "root": "object",
                "fieldCount": "\(keys.count)",
                "fields": keys.prefix(8).joined(separator: ",")
            ]
        }
        if let array = object as? [Any] {
            return [
                "root": "array",
                "itemCount": "\(array.count)"
            ]
        }
        return nil
    }
}
