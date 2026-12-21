import CoreFoundation
import Foundation
import JavaScriptCore

func loadData(_ relativePath: String, root: URL) throws -> Data {
    try Data(contentsOf: root.appendingPathComponent(relativePath))
}

func loadString(_ relativePath: String, root: URL) throws -> String {
    guard let text = String(data: try loadData(relativePath, root: root), encoding: .utf8) else {
        throw NSError(domain: "M21Fixtures", code: 1,
                      userInfo: [NSLocalizedDescriptionKey: "UTF-8 解码失败：\(relativePath)"])
    }
    return text
}

func loadJSON(_ relativePath: String, root: URL) throws -> Any {
    try JSONSerialization.jsonObject(with: loadData(relativePath, root: root),
                                     options: [.fragmentsAllowed])
}

func jsonText(_ value: Any) -> String {
    if let text = value as? String { return text }
    if let number = value as? NSNumber { return number.stringValue }
    if value is NSNull { return "" }
    if JSONSerialization.isValidJSONObject(value),
       let data = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]),
       let text = String(data: data, encoding: .utf8) {
        return text
    }
    return "\(value)"
}

func normalizedJSONText(_ value: Any) -> String {
    guard JSONSerialization.isValidJSONObject(value),
          let data = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]),
          let text = String(data: data, encoding: .utf8) else {
        return "invalid-json"
    }
    return text
}

func makeFixtureSource(baseURL: String) -> BookSource {
    let object: [String: Any] = [
        "bookSourceName": "M21 Fixture Source",
        "bookSourceUrl": baseURL,
        "bookSourceType": 0
    ]
    let raw = (try? JSONSerialization.data(withJSONObject: object)) ?? Data()
    return BookSource(id: UUID(),
                      name: "M21 Fixture Source",
                      group: "M21",
                      sourceURL: baseURL,
                      type: 0,
                      enabled: true,
                      enabledExplore: false,
                      exploreURL: "",
                      searchURL: "",
                      header: "",
                      comment: "",
                      weight: 0,
                      lastUpdateTime: 0,
                      importedAt: Date(timeIntervalSince1970: 1_700_000_000),
                      collectionName: nil,
                      rawJSON: raw)
}

func sourceFromFixture(_ relativePath: String,
                               root: URL) throws -> BookSource {
    let data = try loadData(relativePath, root: root)
    let preview = try BookSourceParser.parse(data: data, origin: relativePath)
    guard let parsed = preview.sources.first else {
        throw NSError(domain: "M21Fixtures", code: 2,
                      userInfo: [NSLocalizedDescriptionKey: "样本没有可导入书源：\(relativePath)"])
    }
    return BookSource(id: parsed.id,
                      name: parsed.name,
                      group: parsed.group,
                      sourceURL: parsed.sourceURL,
                      type: parsed.type,
                      enabled: parsed.enabled,
                      enabledExplore: false,
                      exploreURL: "",
                      searchURL: "",
                      header: "",
                      comment: "",
                      weight: 0,
                      lastUpdateTime: 0,
                      importedAt: Date(timeIntervalSince1970: 1_700_000_000),
                      collectionName: nil,
                      rawJSON: parsed.rawJSON)
}

func resolvedRules(source: BookSource,
                           family: String,
                           stage: BookSourceBusinessStage) -> [String: String] {
    let request = ExecutionContextResolver.makeRequest(
        url: source.sourceURL,
        contextKey: "fixture:\(family):\(stage.rawValue)",
        taskID: UUID())
    let store = InferenceStore(defaultLifetime: 1, maxEntries: 32)
    let context = ExecutionContextResolver.resolve(source: source,
                                                   stage: stage,
                                                   request: request,
                                                   store: store)
    return RuleConfigurationResolver.resolve(family: family, in: context).resolved
}

func businessStage(_ raw: String?) -> BookSourceBusinessStage {
    guard let raw, let stage = BookSourceBusinessStage(rawValue: raw) else {
        return .other
    }
    return stage
}

func inferenceScopeKind(_ raw: String?) -> RuntimeInferenceScopeKind? {
    guard let raw else { return nil }
    return RuntimeInferenceScopeKind(rawValue: raw)
}

func stringHeaders(_ value: Any?) -> [String: String] {
    guard let dictionary = value as? [String: Any] else { return [:] }
    return dictionary.reduce(into: [:]) { result, entry in
        if let text = entry.value as? String {
            result[entry.key] = text
        }
    }
}

func decodeGB18030(_ data: Data) -> String? {
    let encoding = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(
        CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)))
    return String(data: data, encoding: encoding)
}

func inferenceCheckValue(_ check: [String: String],
                                 records: [RuntimeInferenceRecord]) -> String {
    guard let rawKind = check["kind"],
          let kind = RuntimeInferenceKind(rawValue: rawKind),
          let record = records.last(where: { $0.kind == kind }),
          let field = check["field"] else {
        return "missing"
    }
    switch field {
    case "text":
        return record.value.textValue ?? "missing"
    case "list":
        return record.value.listValue?.joined(separator: "|") ?? "missing"
    case "confidence":
        return String(format: "%.2f", record.confidence)
    case "dataSource":
        return record.dataSource.rawValue
    case "evidence":
        return record.evidence.contains(check["contains"] ?? "") ? "true" : "false"
    default:
        if field.hasPrefix("object.") {
            let key = check["key"] ?? String(field.dropFirst("object.".count))
            return record.value.objectValue?[key] ?? "missing"
        }
        return "unsupported-field:\(field)"
    }
}

func compareResultChecks(report: FixtureReport,
                                 fixtureCase: FixtureCase,
                                 actual: [String: String],
                                 expectedValue: Any?) {
    let expected = expectedValue as? [String: String] ?? [:]
    for key in expected.keys.sorted() {
        report.check(sampleID: fixtureCase.id,
                     group: fixtureCase.group,
                     stage: fixtureCase.stage,
                     assertion: key,
                     actual: actual[key] ?? "missing",
                     expected: expected[key] ?? "missing")
    }
}

func runInferenceResponse(fixtureCase: FixtureCase,
                                  root: URL,
                                  report: FixtureReport) throws {
    let expected = fixtureCase.expected
    let encoded = try loadString(fixtureCase.input, root: root)
        .trimmingCharacters(in: .whitespacesAndNewlines)
    let data: Data
    if expected["base64"] as? Bool == true {
        guard let decoded = Data(base64Encoded: encoded,
                                 options: [.ignoreUnknownCharacters]) else {
            throw NSError(domain: "M22Fixtures", code: 10,
                          userInfo: [NSLocalizedDescriptionKey: "Base64 解码失败"])
        }
        data = decoded
    } else {
        data = try loadData(fixtureCase.input, root: root)
    }
    let text: String
    if let encoding = expected["decodedEncoding"] as? String,
       encoding.lowercased().contains("gb") {
        text = decodeGB18030(data) ?? String(decoding: data, as: UTF8.self)
    } else {
        text = String(data: data, encoding: .utf8)
            ?? String(decoding: data, as: UTF8.self)
    }
    let finalURL = expected["finalURL"] as? String ?? "https://fixture.example/"
    let stage = businessStage(expected["stage"] as? String ?? fixtureCase.stage)
    let scope = RuntimeInferenceScope(
        sourceID: UUID(uuidString: "00000000-0000-0000-0000-000000000022")!,
        declarationRevision: "fixture-declaration",
        stage: stage,
        requestURL: finalURL,
        requestContextKey: "fixture:\(fixtureCase.id)",
        taskID: UUID(uuidString: "00000000-0000-0000-0000-000000000023")!,
        scopeKind: inferenceScopeKind(expected["scopeKind"] as? String))
    let batch = RuntimeInferenceEngine.inspectResponse(
        scope: scope,
        input: BookSourceResponseInferenceInput(
            data: data,
            text: text,
            headers: stringHeaders(expected["headers"]),
            finalURL: finalURL,
            requestMethod: expected["method"] as? String ?? "GET",
            requestedCharset: expected["requestedCharset"] as? String,
            cookieScope: expected["cookieScope"] as? String),
        producedAt: Date(timeIntervalSince1970: 1_720_000_000),
        lifetime: 60)
    let checks = (expected["recordChecks"] as? [[String: Any]])?.map { raw -> [String: String] in
        raw.reduce(into: [:]) { result, entry in
            if let value = entry.value as? String {
                result[entry.key] = value
            }
        }
    } ?? []
    for check in checks {
        let actual = inferenceCheckValue(check, records: batch.records)
        report.check(sampleID: fixtureCase.id,
                     group: fixtureCase.group,
                     stage: fixtureCase.stage,
                     assertion: "\(check["kind"] ?? "unknown").\(check["field"] ?? "unknown")",
                     actual: actual,
                     expected: check["expected"] ?? "missing")
    }
    if let expectedFailureCount = expected["failureCount"] as? NSNumber {
        report.check(sampleID: fixtureCase.id,
                     group: fixtureCase.group,
                     stage: fixtureCase.stage,
                     assertion: "failureCount",
                     actual: "\(batch.failures.count)",
                     expected: "\(expectedFailureCount.intValue)")
    }
    if let expectedPreferredKind = expected["preferredContentKind"] as? String {
        report.check(
            sampleID: fixtureCase.id,
            group: fixtureCase.group,
            stage: fixtureCase.stage,
            assertion: "preferredContentKind",
            actual: RuntimeInferenceEngine.preferredContentKind(in: batch.records) ?? "",
            expected: expectedPreferredKind)
    }
}

func runInferenceResolution(fixtureCase: FixtureCase,
                                    root: URL,
                                    report: FixtureReport) throws {
    let expected = fixtureCase.expected
    let source = try sourceFromFixture(fixtureCase.input, root: root)
    let declaration = BookSourceDeclaration(source)
    let stage = businessStage(expected["stage"] as? String ?? fixtureCase.stage)
    let family = expected["family"] as? String ?? "ruleSearch"
    let url = expected["url"] as? String ?? source.sourceURL
    let contextKey = expected["contextKey"] as? String ?? "fixture:resolution"
    let paginationKey = expected["paginationContextKey"] as? String ?? ""
    let webSessionKey = expected["webContextSessionKey"] as? String
    let now = Date(timeIntervalSince1970: 1_720_000_000)
    let taskID = UUID(uuidString: "00000000-0000-0000-0000-000000000024")!
    let request = ExecutionContextResolver.makeRequest(
        url: url,
        contextKey: contextKey,
        taskID: taskID)
    let pageContext = BookSourcePageContextSnapshot(
        pageURL: url,
        referer: nil,
        finalURL: nil,
        sourceScope: source.cookieScope,
        webContextSessionKey: webSessionKey)
    let baseContext = BookSourceExecutionContext(
        declaration: declaration,
        stage: stage,
        request: request,
        pageContext: pageContext,
        parameters: [:],
        inferences: [],
        createdAt: now,
        paginationContextKey: paginationKey)
    let currentScope = baseContext.inferenceScope

    var records: [RuntimeInferenceRecord] = []
    for (index, raw) in (expected["fallbacks"] as? [[String: Any]] ?? []).enumerated() {
        let targetStage = businessStage(raw["scopeStage"] as? String ?? stage.rawValue)
        let targetScope = RuntimeInferenceScope(
            sourceID: declaration.sourceID,
            declarationRevision: raw["scopeRevision"] as? String ?? declaration.revision.value,
            stage: targetStage,
            requestURL: raw["requestURL"] as? String ?? currentScope.requestURL,
            requestContextKey: raw["contextKey"] as? String ?? currentScope.requestContextKey,
            taskID: taskID,
            scopeKind: inferenceScopeKind(raw["scopeKind"] as? String),
            paginationContextKey: raw["paginationContextKey"] as? String
                ?? currentScope.paginationContextKey,
            webContextSessionKey: raw["webContextSessionKey"] as? String
                ?? currentScope.webContextSessionKey)
        let fallbackFamily = raw["family"] as? String ?? family
        let field = raw["field"] as? String ?? ""
        var payload = ["family": fallbackFamily, "field": field]
        if let rule = raw["rule"] as? String, !rule.isEmpty {
            payload["rule"] = rule
        }
        let confidence = (raw["confidence"] as? NSNumber)?.doubleValue ?? 0
        let expires = (raw["expired"] as? Bool) == true ? -1 : 60
        records.append(RuntimeInferenceRecord(
            scope: targetScope,
            kind: .ruleFallback,
            value: .object(payload),
            confidence: confidence,
            producedAt: now.addingTimeInterval(-Double(index)),
            dataSource: .ruleFallback,
            invalidation: .standard(validUntil: now.addingTimeInterval(Double(expires))),
            evidence: ["fixture-rule-fallback"]))
    }
    let context = BookSourceExecutionContext(
        declaration: declaration,
        stage: stage,
        request: request,
        pageContext: pageContext,
        parameters: [:],
        inferences: records,
        createdAt: now,
        paginationContextKey: paginationKey)
    RuntimeInferenceAuditLog.shared.removeAll()
    let userOverrides = expected["userOverrides"] as? [String: String] ?? [:]
    let defaults = expected["defaults"] as? [String: String] ?? [:]
    let resolution = RuleConfigurationResolver.resolve(
        family: family,
        in: context,
        userOverrides: userOverrides,
        defaults: defaults,
        at: now)

    for (field, value) in (expected["expectedResolved"] as? [String: String] ?? [:]).sorted(by: {
        $0.key < $1.key
    }) {
        report.check(sampleID: fixtureCase.id,
                     group: fixtureCase.group,
                     stage: fixtureCase.stage,
                     assertion: "resolved.\(field)",
                     actual: resolution.resolved[field] ?? "",
                     expected: value)
    }
    for (field, value) in (expected["expectedSources"] as? [String: String] ?? [:]).sorted(by: {
        $0.key < $1.key
    }) {
        report.check(sampleID: fixtureCase.id,
                     group: fixtureCase.group,
                     stage: fixtureCase.stage,
                     assertion: "source.\(field)",
                     actual: resolution.valueSources[field]?.rawValue ?? "missing",
                     expected: value)
    }
    let expectedApplied = expected["expectedApplied"] as? [String] ?? []
    compareStrings(report: report,
                   fixtureCase: fixtureCase,
                   assertion: "appliedFallbackFields",
                   actual: resolution.appliedFallbackFields,
                   expected: expectedApplied)

    let entries = RuntimeInferenceAuditLog.shared.entries(sourceID: declaration.sourceID)
    let expectedAudit = expected["expectedAudit"] as? [String] ?? []
    report.check(sampleID: fixtureCase.id,
                 group: fixtureCase.group,
                 stage: fixtureCase.stage,
                 assertion: "audit.count",
                 actual: "\(entries.count)",
                 expected: "\(expectedAudit.count)")
    for index in 0..<min(entries.count, expectedAudit.count) {
        let entry = entries[index]
        let actual = "\(entry.adopted)|\(entry.failureReason ?? "")"
        report.check(sampleID: fixtureCase.id,
                     group: fixtureCase.group,
                     stage: fixtureCase.stage,
                     assertion: "audit[\(index)]",
                     actual: actual,
                     expected: expectedAudit[index])
    }
    let encodedText = String(data: (try? JSONEncoder().encode(entries)) ?? Data(),
                             encoding: .utf8) ?? ""
    for forbidden in expected["forbiddenAuditText"] as? [String] ?? [] {
        report.check(sampleID: fixtureCase.id,
                     group: fixtureCase.group,
                     stage: fixtureCase.stage,
                     assertion: "audit.forbidden.\(forbidden)",
                     actual: encodedText.contains(forbidden) ? "present" : "absent",
                     expected: "absent")
    }
}

func runInferenceAudit(fixtureCase: FixtureCase,
                               root: URL,
                               report: FixtureReport) throws {
    let sourceID = UUID(uuidString: "00000000-0000-0000-0000-000000000025")!
    let secretURL = "https://fixture.example/api?token=top-secret&page=2"
    let scope = RuntimeInferenceScope(
        sourceID: sourceID,
        declarationRevision: "audit-declaration",
        stage: .search,
        requestURL: secretURL,
        requestContextKey: "audit",
        taskID: UUID(uuidString: "00000000-0000-0000-0000-000000000026")!)
    let data = try loadData(fixtureCase.input, root: root)
    RuntimeInferenceAuditLog.shared.removeAll()
    _ = RuntimeInferenceEngine.inspectResponse(
        scope: scope,
        input: BookSourceResponseInferenceInput(
            data: data,
            text: String(decoding: data, as: UTF8.self),
            headers: [
                "Content-Type": "application/json; charset=utf-8",
                "Authorization": "Bearer bearer-secret",
                "Cookie": "SESSION=cookie-secret"
            ],
            finalURL: secretURL,
            requestMethod: "GET",
            requestedCharset: nil,
            cookieScope: "https://fixture.example/inference"),
        producedAt: Date(timeIntervalSince1970: 1_720_000_000),
        lifetime: 60)
    let entries = RuntimeInferenceAuditLog.shared.entries(sourceID: sourceID)
    let encoded = String(data: (try? JSONEncoder().encode(entries)) ?? Data(),
                         encoding: .utf8) ?? ""
    let sensitive = ["top-secret", "bearer-secret", "cookie-secret"]
    let kinds = Set(entries.map(\.kind))
    let metadataComplete = !entries.isEmpty && entries.allSatisfy {
        $0.stage == .search
            && $0.scopeKind == .search
            && (0...1).contains($0.confidence)
            && !$0.evidence.isEmpty
    }
    let actual = [
        "hasEntries": entries.isEmpty ? "false" : "true",
        "sourceMatches": entries.allSatisfy { $0.sourceID == sourceID } ? "true" : "false",
        "maskedURL": entries.allSatisfy {
            $0.requestURL.contains("token=***") && !$0.requestURL.contains("top-secret")
        } ? "true" : "false",
        "observedOnly": entries.allSatisfy { !$0.adopted } ? "true" : "false",
        "secretLeaked": sensitive.contains(where: { encoded.contains($0) }) ? "true" : "false",
        "metadataComplete": metadataComplete ? "true" : "false",
        "coreKindsPresent": kinds.contains(.responseMIME)
            && kinds.contains(.responseContentKind) ? "true" : "false"
    ]
    compareResultChecks(report: report,
                        fixtureCase: fixtureCase,
                        actual: actual,
                        expectedValue: fixtureCase.expected["checks"])
}

func makeInferenceScope(source: BookSource,
                                stage: BookSourceBusinessStage,
                                url: String,
                                contextKey: String,
                                taskID: UUID,
                                paginationContextKey: String = "",
                                webContextSessionKey: String? = nil,
                                scopeKind: RuntimeInferenceScopeKind? = nil) -> RuntimeInferenceScope {
    RuntimeInferenceScope(
        sourceID: source.id,
        declarationRevision: BookSourceDeclaration(source).revision.value,
        stage: stage,
        requestURL: url,
        requestContextKey: contextKey,
        taskID: taskID,
        scopeKind: scopeKind,
        paginationContextKey: paginationContextKey,
        webContextSessionKey: webContextSessionKey)
}

