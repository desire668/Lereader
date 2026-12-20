import Foundation

struct BookSourceRequestDescriptor: Codable, Equatable, Hashable, Sendable {
    let url: String
    let method: String
    let bodyFingerprint: String
    let contextKey: String
    let taskID: UUID?

    init(url: String,
         method: String = "GET",
         body: String = "",
         contextKey: String = "",
         taskID: UUID? = nil) {
        self.url = url
        let normalizedMethod = method.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        self.method = normalizedMethod.isEmpty ? "GET" : normalizedMethod
        var fingerprint = BookSourceStableFingerprint()
        fingerprint.combine(body)
        bodyFingerprint = fingerprint.hex
        self.contextKey = contextKey
        self.taskID = taskID
    }

    var normalizedURL: String {
        BookSourceResponseInferenceAnalyzer.normalizedURL(url)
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
    let request: BookSourceRequestDescriptor
    let pageContext: BookSourcePageContextSnapshot?
    let parameters: [String: String]
    let inferences: [RuntimeInferenceRecord]
    let createdAt: Date

    init(id: UUID = UUID(),
         declaration: BookSourceDeclaration,
         stage: BookSourceBusinessStage,
         request: BookSourceRequestDescriptor,
         pageContext: BookSourcePageContextSnapshot?,
         parameters: [String: String],
         inferences: [RuntimeInferenceRecord],
         createdAt: Date) {
        self.id = id
        self.declaration = declaration
        self.stage = stage
        self.request = request
        self.pageContext = pageContext
        self.parameters = parameters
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
                              taskID: request.taskID)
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
        BookSourceExecutionContext(declaration: declaration,
                                   stage: stage,
                                   request: request,
                                   pageContext: pageContext,
                                   parameters: parameters,
                                   inferences: inferences ?? self.inferences,
                                   createdAt: createdAt)
    }
}

enum ExecutionContextResolver {
    static func makeRequest(url: String,
                            method: String = "GET",
                            body: String = "",
                            contextKey: String = "",
                            taskID: UUID? = nil) -> BookSourceRequestDescriptor {
        BookSourceRequestDescriptor(url: url,
                                    method: method,
                                    body: body,
                                    contextKey: contextKey,
                                    taskID: taskID)
    }

    static func resolve(source: BookSource,
                        stage: BookSourceBusinessStage,
                        request: BookSourceRequestDescriptor,
                        pageContext: BookSourcePageContextSnapshot? = nil,
                        parameters: [String: String] = [:],
                        store: InferenceStore = .shared,
                        at date: Date = Date()) -> BookSourceExecutionContext {
        let declaration = BookSourceDeclaration(source)
        store.invalidate(sourceID: declaration.sourceID,
                         keepingRevision: declaration.revision.value)
        let scope = RuntimeInferenceScope(sourceID: declaration.sourceID,
                                          declarationRevision: declaration.revision.value,
                                          stage: stage,
                                          requestURL: request.url,
                                          requestContextKey: request.contextKey,
                                          taskID: request.taskID)
        let inferences = store.records(for: scope, at: date)
        return BookSourceExecutionContext(declaration: declaration,
                                          stage: stage,
                                          request: request,
                                          pageContext: pageContext,
                                          parameters: parameters,
                                          inferences: inferences,
                                          createdAt: date)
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
    static let minimumFallbackConfidence = 0.6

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
        if supportsInferenceFallback(family: family, stage: context.stage) {
            let fallbacks = context.inferences
                .filter {
                    $0.kind == .ruleFallback
                        && $0.isValid(at: date)
                        && isApplicable($0, to: context)
                        && $0.confidence >= minimumFallbackConfidence
                }
                .sorted { $0.producedAt > $1.producedAt }

            for inference in fallbacks {
                guard let payload = inference.value.objectValue,
                      payload["family"] == family,
                      let field = payload["field"]?
                        .trimmingCharacters(in: .whitespacesAndNewlines),
                      !field.isEmpty,
                      let rule = payload["rule"],
                      !rule.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                      (resolved[field] ?? "")
                        .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    continue
                }
                resolved[field] = rule
                sources[field] = .validatedInference
                applied.append(field)
            }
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
}
