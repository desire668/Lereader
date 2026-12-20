import Foundation

struct BookSourceRequestDescriptor: Codable, Equatable, Hashable, Sendable {
    let url: String
    let method: String
    let bodyFingerprint: String
    let headerFingerprint: String
    let charset: String?
    let responseType: String?
    let contextKey: String
    let taskID: UUID?

    private enum CodingKeys: String, CodingKey {
        case url
        case method
        case bodyFingerprint
        case headerFingerprint
        case charset
        case responseType
        case contextKey
        case taskID
    }

    init(url: String,
         method: String = "GET",
         body: String = "",
         headers: [String: String] = [:],
         charset: String? = nil,
         responseType: String? = nil,
         contextKey: String = "",
         taskID: UUID? = nil) {
        self.url = url
        let normalizedMethod = method.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        self.method = normalizedMethod.isEmpty ? "GET" : normalizedMethod
        var fingerprint = BookSourceStableFingerprint()
        fingerprint.combine(body)
        bodyFingerprint = fingerprint.hex
        var headerFingerprintBuilder = BookSourceStableFingerprint()
        for (name, value) in headers.sorted(by: {
            $0.key.lowercased() < $1.key.lowercased()
        }) {
            headerFingerprintBuilder.combine(name.lowercased())
            headerFingerprintBuilder.combine(value)
        }
        headerFingerprint = headerFingerprintBuilder.hex
        self.charset = charset
        self.responseType = responseType
        self.contextKey = contextKey
        self.taskID = taskID
    }

    /// 兼容 M20/M22 写入的旧上下文记录：新增字段缺失时按空请求补齐，
    /// 不要求用户清理已有的推断存储。
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        url = try container.decode(String.self, forKey: .url)
        method = try container.decodeIfPresent(String.self, forKey: .method) ?? "GET"
        bodyFingerprint = try container.decodeIfPresent(String.self,
                                                        forKey: .bodyFingerprint)
            ?? BookSourceStableFingerprint().hex
        headerFingerprint = try container.decodeIfPresent(String.self,
                                                          forKey: .headerFingerprint)
            ?? BookSourceStableFingerprint().hex
        charset = try container.decodeIfPresent(String.self, forKey: .charset)
        responseType = try container.decodeIfPresent(String.self, forKey: .responseType)
        contextKey = try container.decodeIfPresent(String.self, forKey: .contextKey) ?? ""
        taskID = try container.decodeIfPresent(UUID.self, forKey: .taskID)
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(url, forKey: .url)
        try container.encode(method, forKey: .method)
        try container.encode(bodyFingerprint, forKey: .bodyFingerprint)
        try container.encode(headerFingerprint, forKey: .headerFingerprint)
        try container.encodeIfPresent(charset, forKey: .charset)
        try container.encodeIfPresent(responseType, forKey: .responseType)
        try container.encode(contextKey, forKey: .contextKey)
        try container.encodeIfPresent(taskID, forKey: .taskID)
    }

    var normalizedURL: String {
        BookSourceResponseInferenceAnalyzer.normalizedURL(url)
    }

    /// 分页循环的请求身份。查询参数由 URL 表达，POST 分页则必须额外包含请求体；
    /// 只按 URL 去重会把同一接口的不同页误判成重复请求。
    var requestIdentity: String {
        [normalizedURL, method, bodyFingerprint].joined(separator: "\u{1F}")
    }
}

struct BookSourcePageContextSnapshot: Codable, Equatable, Sendable {
    let pageURL: String?
    let referer: String?
    let finalURL: String?
    let sourceScope: String
    let webContextSessionKey: String?
}

/// 本次请求的不可变执行快照。
struct BookSourceExecutionContext: Equatable, Sendable {
    let id: UUID
    let declaration: BookSourceDeclaration
    let stage: BookSourceBusinessStage
    let scopeKind: RuntimeInferenceScopeKind
    let request: BookSourceRequestDescriptor
    let pageContext: BookSourcePageContextSnapshot?
    let parameters: [String: String]
    let paginationContextKey: String
    let inferences: [RuntimeInferenceRecord]
    let createdAt: Date

    init(id: UUID = UUID(),
         declaration: BookSourceDeclaration,
         stage: BookSourceBusinessStage,
         request: BookSourceRequestDescriptor,
         pageContext: BookSourcePageContextSnapshot?,
         parameters: [String: String],
         inferences: [RuntimeInferenceRecord],
         createdAt: Date,
         scopeKind: RuntimeInferenceScopeKind? = nil,
         paginationContextKey: String = "") {
        self.id = id
        self.declaration = declaration
        self.stage = stage
        self.scopeKind = scopeKind ?? RuntimeInferenceScope.inferredScopeKind(
            stage: stage,
            requestURL: request.url,
            requestContextKey: request.contextKey)
        self.request = request
        self.pageContext = pageContext
        self.parameters = parameters
        self.paginationContextKey = paginationContextKey
        self.inferences = inferences
        self.createdAt = createdAt
    }

    var cookieScope: String { declaration.cookieScope }

    var inferenceScope: RuntimeInferenceScope {
        RuntimeInferenceScope(sourceID: declaration.sourceID,
                              declarationRevision: declaration.revision.value,
                              stage: stage,
                              requestURL: request.url,
                              requestContextKey: request.contextKey,
                              taskID: request.taskID,
                              scopeKind: scopeKind,
                              paginationContextKey: paginationContextKey,
                              webContextSessionKey: normalizedSessionKey)
    }

    func latestInference(_ kind: RuntimeInferenceKind,
                         at date: Date = Date()) -> RuntimeInferenceRecord? {
        inferences.filter {
            $0.kind == kind && $0.isValid(at: date) && $0.scope == inferenceScope
        }.max { $0.producedAt < $1.producedAt }
    }

    func resolvedRules(family: String,
                       userOverrides: [String: String] = [:],
                       defaults: [String: String] = [:],
                       at date: Date = Date()) -> BookSourceRuleResolution {
        RuleConfigurationResolver.resolve(family: family,
                                          in: self,
                                          userOverrides: userOverrides,
                                          defaults: defaults,
                                          at: date)
    }

    func replacing(pageContext: BookSourcePageContextSnapshot?,
                   inferences: [RuntimeInferenceRecord]? = nil) -> BookSourceExecutionContext {
        BookSourceExecutionContext(id: id,
                                   declaration: declaration,
                                   stage: stage,
                                   request: request,
                                   pageContext: pageContext,
                                   parameters: parameters,
                                   inferences: inferences ?? self.inferences,
                                   createdAt: createdAt,
                                   scopeKind: scopeKind,
                                   paginationContextKey: paginationContextKey)
    }

    /// 为 WebKit 渲染结果补上会话作用域。普通 HTTP 与网页上下文可能有相同 URL，
    /// 但页面状态和失效条件不同，必须在写入推断前明确绑定。
    func binding(webContextSessionKey: String?) -> BookSourceExecutionContext {
        guard let webContextSessionKey else { return self }
        let normalized = webContextSessionKey
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else { return self }
        let snapshot = BookSourcePageContextSnapshot(
            pageURL: pageContext?.pageURL ?? request.url,
            referer: pageContext?.referer,
            finalURL: pageContext?.finalURL,
            sourceScope: pageContext?.sourceScope ?? declaration.cookieScope,
            webContextSessionKey: normalized)
        return replacing(pageContext: snapshot)
    }

    private var normalizedSessionKey: String? {
        guard let key = pageContext?.webContextSessionKey?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              !key.isEmpty else {
            return nil
        }
        return key
    }
}

enum ExecutionContextResolver {
    static func makeRequest(url: String,
                            method: String = "GET",
                            body: String = "",
                            headers: [String: String] = [:],
                            charset: String? = nil,
                            responseType: String? = nil,
                            contextKey: String = "",
                            taskID: UUID? = nil) -> BookSourceRequestDescriptor {
        BookSourceRequestDescriptor(url: url,
                                    method: method,
                                    body: body,
                                    headers: headers,
                                    charset: charset,
                                    responseType: responseType,
                                    contextKey: contextKey,
                                    taskID: taskID)
    }

    static func resolve(source: BookSource,
                        stage: BookSourceBusinessStage,
                        request: BookSourceRequestDescriptor,
                        pageContext: BookSourcePageContextSnapshot? = nil,
                        parameters: [String: String] = [:],
                        scopeKind: RuntimeInferenceScopeKind? = nil,
                        paginationContextKey: String = "",
                        store: InferenceStore = .shared,
                        at date: Date = Date()) -> BookSourceExecutionContext {
        let declaration = BookSourceDeclaration(source)
        store.invalidate(sourceID: declaration.sourceID,
                         keepingRevision: declaration.revision.value)
        let resolvedScopeKind = scopeKind ?? RuntimeInferenceScope.inferredScopeKind(
            stage: stage,
            requestURL: request.url,
            requestContextKey: request.contextKey)
        let sessionKey = pageContext?.webContextSessionKey?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let scope = RuntimeInferenceScope(sourceID: declaration.sourceID,
                                          declarationRevision: declaration.revision.value,
                                          stage: stage,
                                          requestURL: request.url,
                                          requestContextKey: request.contextKey,
                                          taskID: request.taskID,
                                          scopeKind: resolvedScopeKind,
                                          paginationContextKey: paginationContextKey,
                                          webContextSessionKey: sessionKey?.isEmpty == false
                                            ? sessionKey : nil)
        let inferences = store.records(for: scope, at: date)
        return BookSourceExecutionContext(declaration: declaration,
                                          stage: stage,
                                          request: request,
                                          pageContext: pageContext,
                                          parameters: parameters,
                                          inferences: inferences,
                                          createdAt: date,
                                          scopeKind: resolvedScopeKind,
                                          paginationContextKey: paginationContextKey)
    }
}

extension LegadoRequestSpec {
    /// 去重与已访问集合使用的稳定身份，不包含临时请求头与 Cookie。
    var requestIdentity: String {
        BookSourceRequestDescriptor(url: url,
                                    method: method,
                                    body: body ?? "").requestIdentity
    }

    static func requestIdentity(url: String,
                                method: String = "GET",
                                body: String = "") -> String {
        BookSourceRequestDescriptor(url: url,
                                    method: method,
                                    body: body).requestIdentity
    }
}

enum BookSourceRuleValueSource: String, Equatable, Sendable {
    case explicitUser
    case declaration
    case validatedInference
    case defaultValue
}

struct BookSourceRuleResolution: Equatable, Sendable {
    let declared: [String: String]
    let resolved: [String: String]
    let valueSources: [String: BookSourceRuleValueSource]
    let appliedFallbackFields: [String]

    subscript(_ key: String) -> String {
        resolved[key] ?? ""
    }
}

/// 规则配置的字段语义解析器。
///
/// 显式用户覆盖 → 原始声明 → 同阶段且已验证的自动回退 → 通用默认值。
/// 自动回退只能补声明中的空字段，永不会覆盖已有规则，也不会跨业务阶段生效。
enum RuleConfigurationResolver {
    static let minimumFallbackConfidence =
        RuntimeInferencePolicy.minimumBehaviorChangeConfidence

    static func resolve(family: String,
                        in context: BookSourceExecutionContext,
                        userOverrides: [String: String] = [:],
                        defaults: [String: String] = [:],
                        at date: Date = Date()) -> BookSourceRuleResolution {
        let declared = context.declaration.declaredRuleDictionary(family)
        var resolved = declared
        var sources = declared.reduce(into: [String: BookSourceRuleValueSource]()) {
            $0[$1.key] = .declaration
        }

        for (key, value) in userOverrides
        where !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            resolved[key] = value
            sources[key] = .explicitUser
        }

        var applied: [String] = []
        let fallbackEnabled = supportsInferenceFallback(family: family, stage: context.stage)
        let fallbacks = context.inferences
            .filter { $0.kind == .ruleFallback }
            .sorted { $0.producedAt > $1.producedAt }
        for inference in fallbacks {
            guard inference.isValid(at: date) else {
                audit(inference,
                      in: context,
                      adoption: .rejectedExpired,
                      target: family,
                      failureReason: "inference-expired",
                      at: date)
                continue
            }
            guard isApplicable(inference, to: context) else {
                audit(inference,
                      in: context,
                      adoption: .rejectedOutOfScope,
                      target: family,
                      failureReason: "scope-mismatch",
                      at: date)
                continue
            }
            guard fallbackEnabled else {
                audit(inference,
                      in: context,
                      adoption: .rejectedOutOfScope,
                      target: family,
                      failureReason: "stage-or-family-mismatch",
                      at: date)
                continue
            }
            guard inference.confidence >= minimumFallbackConfidence else {
                audit(inference,
                      in: context,
                      adoption: .rejectedLowConfidence,
                      target: family,
                      failureReason: "confidence-below-threshold",
                      at: date)
                continue
            }
            guard let payload = inference.value.objectValue,
                  payload["family"] == family,
                  let field = payload["field"]?
                    .trimmingCharacters(in: .whitespacesAndNewlines),
                  !field.isEmpty,
                  let rule = payload["rule"],
                  !rule.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                audit(inference,
                      in: context,
                      adoption: .rejectedInvalidPayload,
                      target: family,
                      failureReason: "invalid-rule-fallback-payload",
                      at: date)
                continue
            }
            let target = "\(family).\(field)"
            let current = (resolved[field] ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !current.isEmpty {
                let adoption: RuntimeInferenceAdoption
                let failureReason: String
                switch sources[field] {
                case .explicitUser:
                    adoption = .overriddenByUser
                    failureReason = "user-override-present"
                case .validatedInference:
                    adoption = .superseded
                    failureReason = "higher-priority-inference-applied"
                case .declaration, .defaultValue, .none:
                    adoption = .overriddenByDeclaration
                    failureReason = "declared-rule-present"
                }
                audit(inference,
                      in: context,
                      adoption: adoption,
                      target: target,
                      failureReason: failureReason,
                      at: date)
                continue
            }
            resolved[field] = rule
            sources[field] = .validatedInference
            applied.append(field)
            audit(inference,
                  in: context,
                  adoption: .adopted,
                  target: target,
                  at: date)
        }

        for (key, value) in defaults
        where (resolved[key] ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            resolved[key] = value
            sources[key] = .defaultValue
        }

        return BookSourceRuleResolution(declared: declared,
                                        resolved: resolved,
                                        valueSources: sources,
                                        appliedFallbackFields: applied)
    }

    private static func isApplicable(_ inference: RuntimeInferenceRecord,
                                     to context: BookSourceExecutionContext) -> Bool {
        inference.scope == context.inferenceScope
            && inference.scope.stage == context.stage
            && inference.scope.declarationRevision == context.declaration.revision.value
    }

    private static func supportsInferenceFallback(family: String,
                                                  stage: BookSourceBusinessStage) -> Bool {
        switch stage {
        case .explore:
            return family == "ruleExplore" || family == "ruleSearch"
        case .search:
            return family == "ruleSearch" || family == "ruleExplore"
        case .bookInfo:
            return family == "ruleBookInfo"
        case .toc:
            return family == "ruleToc"
        case .content, .comicContent:
            return family == "ruleContent"
        case .webContext, .other:
            return false
        }
    }

    private static func audit(_ inference: RuntimeInferenceRecord,
                              in context: BookSourceExecutionContext,
                              adoption: RuntimeInferenceAdoption,
                              target: String?,
                              failureReason: String? = nil,
                              at timestamp: Date? = nil) {
        let fellBack = adoption != .adopted
        RuntimeInferenceAuditLog.shared.append(
            sourceID: context.declaration.sourceID,
            sourceName: context.declaration.name,
            stage: context.stage,
            scopeKind: inference.scope.scopeKind,
            kind: inference.kind,
            dataSource: inference.dataSource,
            confidence: inference.confidence,
            evidence: inference.evidence,
            adoption: adoption,
            fellBack: fellBack,
            target: target,
            failureReason: failureReason,
            requestURL: inference.scope.requestURL,
            timestamp: timestamp ?? context.createdAt)
    }
}
