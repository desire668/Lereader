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
    case htmlStructure
    case xmlStructure
    case normalizedURL
    case dynamicChapterLinks
    case dynamicPaginationURLs
    case inferredPaginationURLs
    case contentStructure
    case requestMethod
    case pageContext
    case pageContextRequirement
    case cookieState
    case webContextState
    case ruleFallback
}

enum RuntimeInferenceScopeKind: String, Codable, CaseIterable, Sendable {
    case source
    case search
    case detail
    case toc
    case content
    case request
    case chapter
}

enum RuntimeInferenceDataSource: String, Codable, Sendable {
    case requestSpecification
    case responseHeader
    case responseBody
    case documentStructure
    case embeddedJSON
    case contentStructure
    case networkObservation
    case paginationRule
    case webContext
    case cookieStore
    case ruleFallback
    case stringHeuristic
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
    case sourceReimported
    case requestScopeChanged
    case responseTypeChanged
    case paginationContextChanged
    case webContextSessionChanged
    case explicitInvalidation
}

struct RuntimeInferenceInvalidation: Codable, Equatable, Sendable {
    let validUntil: Date?
    let conditions: [RuntimeInferenceInvalidationCondition]

    static func standard(validUntil: Date) -> RuntimeInferenceInvalidation {
        RuntimeInferenceInvalidation(
            validUntil: validUntil,
            conditions: [.timeToLive, .declarationRevisionChanged,
                         .sourceReimported, .requestScopeChanged,
                         .responseTypeChanged, .paginationContextChanged,
                         .webContextSessionChanged, .explicitInvalidation])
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
    let scopeKind: RuntimeInferenceScopeKind
    let requestURL: String
    let requestContextKey: String
    let taskID: UUID?
    let paginationContextKey: String
    let webContextSessionKey: String?

    private enum CodingKeys: String, CodingKey {
        case sourceID
        case declarationRevision
        case stage
        case scopeKind
        case requestURL
        case requestContextKey
        case taskID
        case paginationContextKey
        case webContextSessionKey
    }

    init(sourceID: UUID,
         declarationRevision: String,
         stage: BookSourceBusinessStage,
         requestURL: String,
         requestContextKey: String,
         taskID: UUID?,
         scopeKind: RuntimeInferenceScopeKind? = nil,
         paginationContextKey: String = "",
         webContextSessionKey: String? = nil) {
        self.sourceID = sourceID
        self.declarationRevision = declarationRevision
        self.stage = stage
        self.requestURL = BookSourceResponseInferenceAnalyzer.normalizedURL(requestURL)
        self.requestContextKey = requestContextKey
        self.taskID = taskID
        self.scopeKind = scopeKind ?? Self.inferredScopeKind(
            stage: stage,
            requestURL: requestURL,
            requestContextKey: requestContextKey)
        self.paginationContextKey = paginationContextKey
        self.webContextSessionKey = webContextSessionKey
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        sourceID = try container.decode(UUID.self, forKey: .sourceID)
        declarationRevision = try container.decode(String.self,
                                                    forKey: .declarationRevision)
        stage = try container.decode(BookSourceBusinessStage.self, forKey: .stage)
        let encodedURL = try container.decode(String.self, forKey: .requestURL)
        requestURL = BookSourceResponseInferenceAnalyzer.normalizedURL(encodedURL)
        requestContextKey = try container.decode(String.self, forKey: .requestContextKey)
        taskID = try container.decodeIfPresent(UUID.self, forKey: .taskID)
        scopeKind = try container.decodeIfPresent(RuntimeInferenceScopeKind.self,
                                                  forKey: .scopeKind)
            ?? Self.inferredScopeKind(stage: stage,
                                      requestURL: encodedURL,
                                      requestContextKey: requestContextKey)
        paginationContextKey = try container.decodeIfPresent(String.self,
                                                             forKey: .paginationContextKey) ?? ""
        webContextSessionKey = try container.decodeIfPresent(String.self,
                                                             forKey: .webContextSessionKey)
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(sourceID, forKey: .sourceID)
        try container.encode(declarationRevision, forKey: .declarationRevision)
        try container.encode(stage, forKey: .stage)
        try container.encode(scopeKind, forKey: .scopeKind)
        try container.encode(requestURL, forKey: .requestURL)
        try container.encode(requestContextKey, forKey: .requestContextKey)
        try container.encodeIfPresent(taskID, forKey: .taskID)
        try container.encode(paginationContextKey, forKey: .paginationContextKey)
        try container.encodeIfPresent(webContextSessionKey, forKey: .webContextSessionKey)
    }

    static func inferredScopeKind(stage: BookSourceBusinessStage,
                                  requestURL: String,
                                  requestContextKey: String) -> RuntimeInferenceScopeKind {
        switch stage {
        case .search:
            return .search
        case .bookInfo:
            return .detail
        case .toc:
            return .toc
        case .content, .comicContent:
            return requestContextKey.lowercased().hasPrefix("chapter:") ? .chapter : .content
        case .explore:
            return .source
        case .webContext, .other:
            let hasURL = !requestURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            let hasContext = !requestContextKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            return !hasURL && !hasContext ? .source : .request
        }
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
    let evidence: [String]

    private enum CodingKeys: String, CodingKey {
        case scope
        case kind
        case value
        case confidence
        case producedAt
        case dataSource
        case invalidation
        case evidence
    }

    init(scope: RuntimeInferenceScope,
         kind: RuntimeInferenceKind,
         value: RuntimeInferenceValue,
         confidence: Double,
         producedAt: Date,
         dataSource: RuntimeInferenceDataSource,
         invalidation: RuntimeInferenceInvalidation,
         evidence: [String] = []) {
        self.scope = scope
        self.kind = kind
        self.value = value
        self.confidence = min(1, max(0, confidence))
        self.producedAt = producedAt
        self.dataSource = dataSource
        self.invalidation = invalidation
        self.evidence = evidence
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        scope = try container.decode(RuntimeInferenceScope.self, forKey: .scope)
        kind = try container.decode(RuntimeInferenceKind.self, forKey: .kind)
        value = try container.decode(RuntimeInferenceValue.self, forKey: .value)
        confidence = min(1, max(0, try container.decode(Double.self, forKey: .confidence)))
        producedAt = try container.decode(Date.self, forKey: .producedAt)
        dataSource = try container.decode(RuntimeInferenceDataSource.self, forKey: .dataSource)
        invalidation = try container.decode(RuntimeInferenceInvalidation.self,
                                            forKey: .invalidation)
        evidence = try container.decodeIfPresent([String].self, forKey: .evidence) ?? []
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(scope, forKey: .scope)
        try container.encode(kind, forKey: .kind)
        try container.encode(value, forKey: .value)
        try container.encode(confidence, forKey: .confidence)
        try container.encode(producedAt, forKey: .producedAt)
        try container.encode(dataSource, forKey: .dataSource)
        try container.encode(invalidation, forKey: .invalidation)
        try container.encode(evidence, forKey: .evidence)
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
        storeLocked(record)
        evictIfNeededLocked()
        lock.unlock()
    }

    func record(_ records: [RuntimeInferenceRecord]) {
        guard !records.isEmpty else { return }
        lock.lock()
        for record in records {
            storeLocked(record)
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

    func invalidateWebContextSession(sourceKey: String) {
        let normalized = sourceKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else { return }
        lock.lock()
        let matchingScopes = Set(storage.values.compactMap { record -> RuntimeInferenceScope? in
            if record.scope.webContextSessionKey == normalized {
                return record.scope
            }
            guard record.kind == .webContextState,
                  record.value.objectValue?["cookieScope"] == normalized else {
                return nil
            }
            return record.scope
        })
        if !matchingScopes.isEmpty {
            storage = storage.filter { !matchingScopes.contains($0.value.scope) }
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
            record.scope.scopeKind.rawValue,
            record.scope.requestContextKey,
            record.scope.taskID?.uuidString ?? "-",
            record.scope.requestURL,
            record.scope.paginationContextKey,
            record.scope.webContextSessionKey ?? "-",
            record.kind.rawValue
        ]
        if record.kind == .ruleFallback {
            components.append(valueFingerprint(record.value))
        }
        return components.joined(separator: "\u{1F}")
    }

    private func storeLocked(_ record: RuntimeInferenceRecord) {
        let recordKey = key(for: record)
        if let previous = storage[recordKey],
           previous.value != record.value,
           record.kind == .responseContentKind || record.kind == .responseCharset {
            invalidateDependentsLocked(for: record.scope)
        }
        storage[recordKey] = record
    }

    private func invalidateDependentsLocked(for scope: RuntimeInferenceScope) {
        let dependentKinds: Set<RuntimeInferenceKind> = [
            .jsonStructure,
            .htmlStructure,
            .xmlStructure,
            .dynamicChapterLinks,
            .dynamicPaginationURLs,
            .inferredPaginationURLs,
            .contentStructure,
            .pageContextRequirement,
            .ruleFallback
        ]
        storage = storage.filter {
            $0.value.scope != scope || !dependentKinds.contains($0.value.kind)
        }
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
        RuntimeInferenceEngine.inspectResponse(
            scope: scope,
            input: input,
            producedAt: producedAt,
            lifetime: lifetime).records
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
            invalidation: .standard(validUntil: expiresAt),
            evidence: ["rule-provided-pagination-queue"])
    }

    static func record(scope: RuntimeInferenceScope,
                       kind: RuntimeInferenceKind,
                       value: RuntimeInferenceValue,
                       confidence: Double,
                       producedAt: Date = Date(),
                       dataSource: RuntimeInferenceDataSource,
                       invalidation: RuntimeInferenceInvalidation? = nil,
                       evidence: [String] = []) -> RuntimeInferenceRecord {
        let fallbackInvalidation = RuntimeInferenceInvalidation.standard(
            validUntil: producedAt.addingTimeInterval(InferenceStore.shared.defaultLifetime))
        return RuntimeInferenceRecord(scope: scope,
                                      kind: kind,
                                      value: value,
                                      confidence: confidence,
                                      producedAt: producedAt,
                                      dataSource: dataSource,
                                      invalidation: invalidation ?? fallbackInvalidation,
                                      evidence: evidence)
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

}
