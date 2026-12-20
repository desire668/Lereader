import CoreFoundation
import Foundation
import JavaScriptCore

private final class FixtureFailure {
    let sampleID: String
    let group: String
    let stage: String
    let assertion: String
    let expected: String
    let actual: String

    init(sampleID: String,
         group: String,
         stage: String,
         assertion: String,
         expected: String,
         actual: String) {
        self.sampleID = sampleID
        self.group = group
        self.stage = stage
        self.assertion = assertion
        self.expected = expected
        self.actual = actual
    }
}

private final class FixtureReport {
    private(set) var assertionCount = 0
    private(set) var assertionPassed = 0
    private(set) var assertionFailed = 0
    private let groupOrder = [
        "Parser Unit Tests",
        "Rule Compatibility Tests",
        "Request Compatibility Tests",
        "WebContext Tests",
        "End-to-End Offline Tests",
        "Regression Tests",
        "Runtime Inference Tests",
        "Request Execution Stability Tests"
    ]
    private var samples: [String: (group: String, stage: String, failed: Bool)] = [:]
    private var groupAssertionCounts: [String: Int] = [:]
    private(set) var failures: [FixtureFailure] = []

    func check(sampleID: String,
               group: String,
               stage: String,
               assertion: String,
               actual: String,
               expected: String) {
        assertionCount += 1
        groupAssertionCounts[group, default: 0] += 1
        if samples[sampleID] == nil {
            samples[sampleID] = (group, stage, false)
        }
        if actual == expected {
            assertionPassed += 1
            return
        }
        assertionFailed += 1
        samples[sampleID]?.failed = true
        failures.append(FixtureFailure(sampleID: sampleID,
                                       group: group,
                                       stage: stage,
                                       assertion: assertion,
                                       expected: expected,
                                       actual: actual))
    }

    func fail(sampleID: String,
              group: String,
              stage: String,
              assertion: String,
              error: String) {
        check(sampleID: sampleID,
              group: group,
              stage: stage,
              assertion: assertion,
              actual: error,
              expected: "success")
    }

    func finish() -> Int32 {
        let failedSamples = samples.values.filter(\.failed).count
        let passedSamples = samples.count - failedSamples
        print("M21 Fixture Summary")
        print("assertions_total=\(assertionCount) assertions_passed=\(assertionPassed) assertions_failed=\(assertionFailed)")
        print("samples_total=\(samples.count) samples_passed=\(passedSamples) samples_failed=\(failedSamples)")
        for group in groupOrder {
            let groupSamples = samples.filter { $0.value.group == group }
            let groupPassed = groupSamples.filter { !$0.value.failed }.count
            let groupAssertions = groupAssertionCounts[group, default: 0]
            print("group=\"\(group)\" samples_total=\(groupSamples.count) samples_passed=\(groupPassed) assertions_total=\(groupAssertions)")
        }
        if failures.isEmpty {
            print("failures=none")
            return 0
        }
        print("failures=\(failures.count)")
        for failure in failures {
            print("FAIL sample=\"\(failure.sampleID)\" group=\"\(failure.group)\" stage=\"\(failure.stage)\" assertion=\"\(failure.assertion)\" expected=\"\(failure.expected)\" actual=\"\(failure.actual)\"")
        }
        return 1
    }

}

private final class WebSinkBox {
    var json = ""
    var count = 0
}

private struct FixtureCase {
    let id: String
    let group: String
    let stage: String
    let probe: String
    let input: String
    let resources: [String: String]
    let expected: [String: Any]
}

private func loadData(_ relativePath: String, root: URL) throws -> Data {
    try Data(contentsOf: root.appendingPathComponent(relativePath))
}

private func loadString(_ relativePath: String, root: URL) throws -> String {
    guard let text = String(data: try loadData(relativePath, root: root), encoding: .utf8) else {
        throw NSError(domain: "M21Fixtures", code: 1,
                      userInfo: [NSLocalizedDescriptionKey: "UTF-8 解码失败：\(relativePath)"])
    }
    return text
}

private func loadJSON(_ relativePath: String, root: URL) throws -> Any {
    try JSONSerialization.jsonObject(with: loadData(relativePath, root: root),
                                     options: [.fragmentsAllowed])
}

private func jsonText(_ value: Any) -> String {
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

private func normalizedJSONText(_ value: Any) -> String {
    guard JSONSerialization.isValidJSONObject(value),
          let data = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]),
          let text = String(data: data, encoding: .utf8) else {
        return "invalid-json"
    }
    return text
}

private func makeFixtureSource(baseURL: String) -> BookSource {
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

private func sourceFromFixture(_ relativePath: String,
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

private func resolvedRules(source: BookSource,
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

private func businessStage(_ raw: String?) -> BookSourceBusinessStage {
    guard let raw, let stage = BookSourceBusinessStage(rawValue: raw) else {
        return .other
    }
    return stage
}

private func inferenceScopeKind(_ raw: String?) -> RuntimeInferenceScopeKind? {
    guard let raw else { return nil }
    return RuntimeInferenceScopeKind(rawValue: raw)
}

private func stringHeaders(_ value: Any?) -> [String: String] {
    guard let dictionary = value as? [String: Any] else { return [:] }
    return dictionary.reduce(into: [:]) { result, entry in
        if let text = entry.value as? String {
            result[entry.key] = text
        }
    }
}

private func decodeGB18030(_ data: Data) -> String? {
    let encoding = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(
        CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)))
    return String(data: data, encoding: encoding)
}

private func inferenceCheckValue(_ check: [String: String],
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

private func compareResultChecks(report: FixtureReport,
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

private func runInferenceResponse(fixtureCase: FixtureCase,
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

private func runInferenceResolution(fixtureCase: FixtureCase,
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

private func runInferenceAudit(fixtureCase: FixtureCase,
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

private func makeInferenceScope(source: BookSource,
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

@MainActor
private func runInferenceInvalidation(fixtureCase: FixtureCase,
                                      root: URL,
                                      report: FixtureReport) async throws {
    let scenario = fixtureCase.expected["scenario"] as? String ?? ""
    let now = Date(timeIntervalSince1970: 1_720_000_000)
    let taskID = UUID(uuidString: "00000000-0000-0000-0000-000000000027")!
    let source = try sourceFromFixture(fixtureCase.input, root: root)
    var actual: [String: String] = [:]

    switch scenario {
    case "ttl":
        let store = InferenceStore(defaultLifetime: 60, maxEntries: 128)
        let scope = makeInferenceScope(source: source, stage: .search,
                                       url: "https://fixture.example/ttl",
                                       contextKey: "ttl", taskID: taskID)
        store.record(RuntimeInferenceRecord(
            scope: scope,
            kind: .responseMIME,
            value: .text("application/json"),
            confidence: 1,
            producedAt: now,
            dataSource: .responseHeader,
            invalidation: .standard(validUntil: now.addingTimeInterval(10))))
        actual["before"] = store.latest(kind: .responseMIME, for: scope,
                                        at: now.addingTimeInterval(9)) == nil
            ? "expired" : "active"
        actual["removed"] = "\(store.removeExpired(at: now.addingTimeInterval(10)))"
        actual["after"] = store.latest(kind: .responseMIME, for: scope,
                                       at: now.addingTimeInterval(10)) == nil
            ? "expired" : "active"
        actual["remaining"] = "\(store.recordCount)"

    case "response-type-change":
        let store = InferenceStore(defaultLifetime: 60, maxEntries: 128)
        let scope = makeInferenceScope(source: source, stage: .search,
                                       url: "https://fixture.example/change",
                                       contextKey: "change", taskID: taskID)
        let otherScope = makeInferenceScope(source: source, stage: .search,
                                            url: "https://fixture.example/change",
                                            contextKey: "other", taskID: taskID)
        let invalidation = RuntimeInferenceInvalidation.standard(
            validUntil: now.addingTimeInterval(60))
        store.record(RuntimeInferenceRecord(
            scope: scope, kind: .responseContentKind, value: .text("json"),
            confidence: 0.98, producedAt: now, dataSource: .responseBody,
            invalidation: invalidation, evidence: ["json"]))
        store.record(RuntimeInferenceRecord(
            scope: scope, kind: .jsonStructure, value: .object(["root": "object"]),
            confidence: 0.98, producedAt: now, dataSource: .responseBody,
            invalidation: invalidation))
        store.record(RuntimeInferenceRecord(
            scope: scope, kind: .ruleFallback,
            value: .object(["family": "ruleSearch", "field": "name", "rule": "class.old"]),
            confidence: 0.95, producedAt: now, dataSource: .ruleFallback,
            invalidation: invalidation))
        store.record(RuntimeInferenceRecord(
            scope: otherScope, kind: .jsonStructure, value: .object(["root": "object"]),
            confidence: 0.98, producedAt: now, dataSource: .responseBody,
            invalidation: invalidation))
        store.record(RuntimeInferenceRecord(
            scope: scope, kind: .responseContentKind, value: .text("html"),
            confidence: 0.97, producedAt: now.addingTimeInterval(1),
            dataSource: .documentStructure, invalidation: invalidation))
        let records = store.records(for: scope, at: now.addingTimeInterval(1))
        actual["contentKind"] = store.latest(kind: .responseContentKind,
                                             for: scope, at: now.addingTimeInterval(1))?
            .value.textValue ?? "missing"
        actual["dependents"] = records.contains { $0.kind == .jsonStructure }
            ? "present" : "removed"
        actual["fallback"] = records.contains { $0.kind == .ruleFallback }
            ? "present" : "removed"
        actual["otherScope"] = store.latest(kind: .jsonStructure,
                                            for: otherScope, at: now.addingTimeInterval(1)) == nil
            ? "missing" : "present"

    case "reimport":
        let store = InferenceStore(defaultLifetime: 600, maxEntries: 128)
        let originalDeclaration = BookSourceDeclaration(source)
        let url = "https://fixture.example/reimport"
        let oldScope = makeInferenceScope(source: source, stage: .search,
                                          url: url, contextKey: "reimport", taskID: taskID)
        store.record(RuntimeInferenceRecord(
            scope: oldScope, kind: .ruleFallback,
            value: .object(["family": "ruleSearch", "field": "name", "rule": "class.old"]),
            confidence: 0.95, producedAt: now, dataSource: .ruleFallback,
            invalidation: .standard(validUntil: now.addingTimeInterval(600))))
        var reimported = source
        reimported.importedAt = source.importedAt.addingTimeInterval(1)
        let reimportedDeclaration = BookSourceDeclaration(reimported)
        let context = ExecutionContextResolver.resolve(
            source: reimported,
            stage: .search,
            request: ExecutionContextResolver.makeRequest(
                url: url, contextKey: "reimport", taskID: taskID),
            store: store,
            at: now.addingTimeInterval(1))
        actual["revision"] = reimportedDeclaration.revision.value == originalDeclaration.revision.value
            ? "same" : "changed"
        actual["rawJSON"] = reimported.rawJSON == source.rawJSON ? "unchanged" : "changed"
        actual["inferences"] = "\(context.inferences.count)"

    case "reimport-store":
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("m22-inference-\(UUID().uuidString)",
                                    isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let sourceStore = BookSourceStore(directory: directory)
        _ = sourceStore.apply(candidates: [source], policy: .overwrite)
        guard let stored = sourceStore.sources.first else {
            actual["error"] = "stored-source-missing"
            break
        }
        let url = "https://fixture.example/reimport-store"
        let scope = makeInferenceScope(
            source: stored, stage: .search, url: url,
            contextKey: "reimport-store", taskID: taskID)
        InferenceStore.shared.record(RuntimeInferenceRecord(
            scope: scope, kind: .responseMIME, value: .text("application/json"),
            confidence: 1, producedAt: now, dataSource: .responseHeader,
            invalidation: .standard(validUntil: now.addingTimeInterval(600))))
        defer { InferenceStore.shared.invalidate(sourceID: stored.id) }
        var incoming = source
        incoming.id = UUID()
        let outcome = sourceStore.apply(candidates: [incoming], policy: .overwrite)
        sourceStore.flush()
        guard let current = sourceStore.sources.first else {
            actual["error"] = "reimported-source-missing"
            break
        }
        let reloadedStore = BookSourceStore(directory: directory)
        actual["replaced"] = "\(outcome.replaced)"
        actual["idPreserved"] = current.id == stored.id ? "true" : "false"
        actual["rawJSON"] = current.rawJSON == stored.rawJSON ? "unchanged" : "changed"
        actual["revision"] = BookSourceDeclaration(current).revision.value
            == BookSourceDeclaration(stored).revision.value ? "same" : "changed"
        actual["revisionAfterReload"] = reloadedStore.sources.first.map {
            BookSourceDeclaration($0).revision.value
                == BookSourceDeclaration(current).revision.value
        } == true ? "same" : "changed"
        actual["inference"] = InferenceStore.shared.latest(
            kind: .responseMIME, for: scope, at: now) == nil ? "removed" : "present"

    case "url-scope":
        let store = InferenceStore(defaultLifetime: 600, maxEntries: 128)
        let original = makeInferenceScope(
            source: source, stage: .search,
            url: "https://fixture.example/books?page=1",
            contextKey: "url", taskID: taskID)
        let changed = makeInferenceScope(
            source: source, stage: .search,
            url: "https://fixture.example/books?page=2",
            contextKey: "url", taskID: taskID)
        store.record(RuntimeInferenceRecord(
            scope: original, kind: .responseMIME, value: .text("application/json"),
            confidence: 1, producedAt: now, dataSource: .responseHeader,
            invalidation: .standard(validUntil: now.addingTimeInterval(600))))
        actual["original"] = store.latest(kind: .responseMIME, for: original, at: now) == nil
            ? "missing" : "present"
        actual["changedURL"] = store.latest(kind: .responseMIME, for: changed, at: now) == nil
            ? "missing" : "present"

    case "pagination-scope":
        let store = InferenceStore(defaultLifetime: 600, maxEntries: 128)
        let original = makeInferenceScope(
            source: source, stage: .content,
            url: "https://fixture.example/chapter",
            contextKey: "chapter:101", taskID: taskID,
            paginationContextKey: "chapter:101:page:1",
            scopeKind: .chapter)
        let changed = makeInferenceScope(
            source: source, stage: .content,
            url: "https://fixture.example/chapter",
            contextKey: "chapter:101", taskID: taskID,
            paginationContextKey: "chapter:101:page:2",
            scopeKind: .chapter)
        store.record(BookSourceResponseInferenceAnalyzer.dynamicPaginationRecord(
            scope: original,
            urls: ["https://fixture.example/chapter?page=2"],
            producedAt: now,
            lifetime: 600))
        actual["original"] = store.latest(kind: .dynamicPaginationURLs,
                                          for: original, at: now) == nil
            ? "missing" : "present"
        actual["changedPagination"] = store.latest(kind: .dynamicPaginationURLs,
                                                   for: changed, at: now) == nil
            ? "missing" : "present"

    case "web-session":
        let store = InferenceStore(defaultLifetime: 600, maxEntries: 128)
        let other = makeFixtureSource(baseURL: "https://other.example")
        let currentScope = makeInferenceScope(
            source: source, stage: .content,
            url: "https://fixture.example/web",
            contextKey: "web", taskID: taskID,
            webContextSessionKey: source.cookieScope,
            scopeKind: .request)
        let otherScope = makeInferenceScope(
            source: other, stage: .content,
            url: "https://other.example/web",
            contextKey: "web", taskID: taskID,
            webContextSessionKey: other.cookieScope,
            scopeKind: .request)
        let invalidation = RuntimeInferenceInvalidation.standard(
            validUntil: now.addingTimeInterval(600))
        store.record(RuntimeInferenceRecord(
            scope: currentScope, kind: .pageContextRequirement,
            value: .object(["required": "true"]), confidence: 0.92,
            producedAt: now, dataSource: .documentStructure,
            invalidation: invalidation))
        store.record(RuntimeInferenceRecord(
            scope: otherScope, kind: .pageContextRequirement,
            value: .object(["required": "true"]), confidence: 0.92,
            producedAt: now, dataSource: .documentStructure,
            invalidation: invalidation))
        store.invalidateWebContextSession(sourceKey: source.cookieScope)
        actual["rebuiltSource"] = store.latest(kind: .pageContextRequirement,
                                               for: currentScope, at: now) == nil
            ? "removed" : "present"
        actual["unrelatedSource"] = store.latest(kind: .pageContextRequirement,
                                                 for: otherScope, at: now) == nil
            ? "missing" : "present"

    case "legacy-codable":
        let sourceID = UUID(uuidString: "00000000-0000-0000-0000-000000000028")!
        let object: [String: Any] = [
            "scope": [
                "sourceID": sourceID.uuidString,
                "declarationRevision": "decl-legacy",
                "stage": "search",
                "requestURL": "HTTPS://LEGACY.EXAMPLE:443/api?q=1#",
                "requestContextKey": "legacy",
                "taskID": NSNull()
            ],
            "kind": "responseMIME",
            "value": ["textValue": "application/json"],
            "confidence": 1,
            "producedAt": 0,
            "dataSource": "responseHeader",
            "invalidation": [
                "validUntil": 3600,
                "conditions": ["timeToLive", "declarationRevisionChanged",
                               "requestScopeChanged", "explicitInvalidation"]
            ]
        ]
        let data = try JSONSerialization.data(withJSONObject: object)
        let record = try JSONDecoder().decode(RuntimeInferenceRecord.self, from: data)
        let roundTripData = try JSONEncoder().encode(record)
        let roundTrip = try JSONDecoder().decode(RuntimeInferenceRecord.self,
                                                 from: roundTripData)
        actual["scopeKind"] = record.scope.scopeKind.rawValue
        actual["pagination"] = record.scope.paginationContextKey.isEmpty
            ? "empty" : "present"
        actual["webSession"] = record.scope.webContextSessionKey == nil
            ? "nil" : "present"
        actual["evidence"] = "\(record.evidence.count)"
        actual["normalizedURL"] = record.scope.requestURL
        actual["roundTrip"] = roundTrip == record ? "ok" : "mismatch"

    default:
        actual = ["scenario": "unsupported:\(scenario)"]
    }
    compareResultChecks(report: report,
                        fixtureCase: fixtureCase,
                        actual: actual,
                        expectedValue: fixtureCase.expected["checks"])
}

private func runInferenceConcurrency(fixtureCase: FixtureCase,
                                     root: URL,
                                     report: FixtureReport) async throws {
    let jsonData = try loadData(fixtureCase.input, root: root)
    let htmlPath = fixtureCase.resources["html"] ?? "html/search-basic.html"
    let htmlData = try loadData(htmlPath, root: root)
    let jsonText = String(decoding: jsonData, as: UTF8.self)
    let htmlText = String(decoding: htmlData, as: UTF8.self)
    let sourceA = makeFixtureSource(baseURL: "https://concurrent-a.fixture.example")
    let sourceB = makeFixtureSource(baseURL: "https://concurrent-b.fixture.example")
    let sourceC = makeFixtureSource(baseURL: "https://concurrent-c.fixture.example")
    let store = InferenceStore(defaultLifetime: 600, maxEntries: 4_096)
    let now = Date(timeIntervalSince1970: 1_720_000_000)
    let taskID = UUID(uuidString: "00000000-0000-0000-0000-000000000029")!
    let requestURL = "https://shared.fixture.example/api"
    let headers = ["Content-Type": "application/json; charset=utf-8"]

    await withTaskGroup(of: Void.self) { group in
        for index in 0..<40 {
            group.addTask {
                let producedAt = now.addingTimeInterval(Double(index) * 0.001)
                let scopeA = makeInferenceScope(
                    source: sourceA, stage: .search, url: requestURL,
                    contextKey: "job:\(index)", taskID: taskID, scopeKind: .search)
                let scopeB = makeInferenceScope(
                    source: sourceB, stage: .search, url: requestURL,
                    contextKey: "job:\(index)", taskID: taskID, scopeKind: .search)
                let batchA = RuntimeInferenceEngine.inspectResponse(
                    scope: scopeA,
                    input: BookSourceResponseInferenceInput(
                        data: jsonData, text: jsonText, headers: headers,
                        finalURL: requestURL, requestMethod: "GET",
                        requestedCharset: nil, cookieScope: sourceA.cookieScope),
                    producedAt: producedAt, lifetime: 600)
                let batchB = RuntimeInferenceEngine.inspectResponse(
                    scope: scopeB,
                    input: BookSourceResponseInferenceInput(
                        data: htmlData, text: htmlText, headers: [:],
                        finalURL: requestURL, requestMethod: "GET",
                        requestedCharset: nil, cookieScope: sourceB.cookieScope),
                    producedAt: producedAt, lifetime: 600)
                store.record(batchA.records)
                store.record(batchB.records)
            }
        }
        await group.waitForAll()
    }

    var contentIsolated = true
    var structureIsolated = true
    for index in 0..<40 {
        let scopeA = makeInferenceScope(
            source: sourceA, stage: .search, url: requestURL,
            contextKey: "job:\(index)", taskID: taskID, scopeKind: .search)
        let scopeB = makeInferenceScope(
            source: sourceB, stage: .search, url: requestURL,
            contextKey: "job:\(index)", taskID: taskID, scopeKind: .search)
        if store.latest(kind: .responseContentKind, for: scopeA, at: now)?
            .value.textValue != "json"
            || store.latest(kind: .responseContentKind, for: scopeB, at: now)?
            .value.textValue != "html" {
            contentIsolated = false
        }
        if store.latest(kind: .jsonStructure, for: scopeA, at: now)?
            .value.objectValue?["root"] != "object"
            || store.latest(kind: .htmlStructure, for: scopeB, at: now) == nil {
            structureIsolated = false
        }
    }

    let chapterScopeA = makeInferenceScope(
        source: sourceC, stage: .content, url: "https://concurrent-c.fixture.example/chapter",
        contextKey: "chapter", taskID: taskID,
        paginationContextKey: "chapter:101:page:1", scopeKind: .chapter)
    let chapterScopeB = makeInferenceScope(
        source: sourceC, stage: .content, url: "https://concurrent-c.fixture.example/chapter",
        contextKey: "chapter", taskID: taskID,
        paginationContextKey: "chapter:102:page:1", scopeKind: .chapter)
    store.record(BookSourceResponseInferenceAnalyzer.dynamicPaginationRecord(
        scope: chapterScopeA,
        urls: ["https://concurrent-c.fixture.example/chapter?chapter=101&page=2"],
        producedAt: now, lifetime: 600))
    store.record(BookSourceResponseInferenceAnalyzer.dynamicPaginationRecord(
        scope: chapterScopeB,
        urls: ["https://concurrent-c.fixture.example/chapter?chapter=102&page=2"],
        producedAt: now, lifetime: 600))
    let pagesA = store.latest(kind: .dynamicPaginationURLs,
                              for: chapterScopeA, at: now)?.value.listValue ?? []
    let pagesB = store.latest(kind: .dynamicPaginationURLs,
                              for: chapterScopeB, at: now)?.value.listValue ?? []
    let paginationIsolated = pagesA.count == 1
        && pagesB.count == 1
        && pagesA.allSatisfy { $0.contains("chapter=101") }
        && pagesB.allSatisfy { $0.contains("chapter=102") }
    compareResultChecks(
        report: report,
        fixtureCase: fixtureCase,
        actual: [
            "sourceContent": contentIsolated ? "isolated" : "mixed",
            "sourceStructure": structureIsolated ? "isolated" : "mixed",
            "chapterPagination": paginationIsolated ? "isolated" : "mixed"
        ],
        expectedValue: fixtureCase.expected["checks"])
}

private func compareStrings(report: FixtureReport,
                            fixtureCase: FixtureCase,
                            assertion: String,
                            actual: [String],
                            expected: [String]) {
    report.check(sampleID: fixtureCase.id,
                 group: fixtureCase.group,
                 stage: fixtureCase.stage,
                 assertion: "\(assertion).count",
                 actual: "\(actual.count)",
                 expected: "\(expected.count)")
    let count = min(actual.count, expected.count)
    for index in 0..<count {
        report.check(sampleID: fixtureCase.id,
                     group: fixtureCase.group,
                     stage: fixtureCase.stage,
                     assertion: "\(assertion)[\(index)]",
                     actual: actual[index],
                     expected: expected[index])
    }
}

private func runHTMLRule(fixtureCase: FixtureCase,
                         root: URL,
                         report: FixtureReport) throws {
    let html = try loadString(fixtureCase.input, root: root)
    let expected = fixtureCase.expected
    let base = expected["baseURL"] as? String ?? "https://fixture.example/"
    let source = makeFixtureSource(baseURL: base)
    let context = LegadoRuleContext(source: source, baseURL: URL(string: base))
    let document = HTMLDocument.parse(html)
    var items: [HTMLNode] = [document.root]

    if let itemRule = expected["itemRule"] as? String {
        items = document.selectMerged(itemRule)
    }
    if let itemCount = expected["itemCount"] as? NSNumber {
        report.check(sampleID: fixtureCase.id,
                     group: fixtureCase.group,
                     stage: fixtureCase.stage,
                     assertion: "itemCount",
                     actual: "\(items.count)",
                     expected: "\(itemCount.intValue)")
    }

    for field in (expected["itemFields"] as? [[String: Any]]) ?? [] {
        guard let rule = field["rule"] as? String else { continue }
        let name = field["name"] as? String ?? "itemField"
        let expectedValues = (field["values"] as? [String]) ?? []
        let actualValues = items.map {
            LegadoRuleEngine.firstValue(rule, in: [$0], context: context)
        }
        compareStrings(report: report,
                       fixtureCase: fixtureCase,
                       assertion: "itemFields.\(name)",
                       actual: actualValues,
                       expected: expectedValues)
    }

    for field in (expected["documentFields"] as? [[String: Any]]) ?? [] {
        guard let rule = field["rule"] as? String,
              let expectedValue = field["value"] as? String else { continue }
        let name = field["name"] as? String ?? "documentField"
        let actualValue = LegadoRuleEngine.firstValue(rule, in: document, context: context)
        report.check(sampleID: fixtureCase.id,
                     group: fixtureCase.group,
                     stage: fixtureCase.stage,
                     assertion: "documentFields.\(name)",
                     actual: actualValue,
                     expected: expectedValue)
    }

    for field in (expected["documentValues"] as? [[String: Any]]) ?? [] {
        guard let rule = field["rule"] as? String else { continue }
        let name = field["name"] as? String ?? "documentValues"
        let expectedValues = (field["values"] as? [String]) ?? []
        let actualValues = LegadoRuleEngine.values(rule, in: document, context: context)
        compareStrings(report: report,
                       fixtureCase: fixtureCase,
                       assertion: "documentValues.\(name)",
                       actual: actualValues,
                       expected: expectedValues)
    }

    for field in (expected["plainTextFields"] as? [[String: Any]]) ?? [] {
        guard let rule = field["rule"] as? String,
              let expectedValue = field["value"] as? String else { continue }
        let name = field["name"] as? String ?? "plainText"
        let raw = LegadoRuleEngine.value(rule, in: document, context: context)
        let actualValue = HTMLDocument.parse(raw).root.plainTextValue
        report.check(sampleID: fixtureCase.id,
                     group: fixtureCase.group,
                     stage: fixtureCase.stage,
                     assertion: "plainTextFields.\(name)",
                     actual: actualValue,
                     expected: expectedValue)
    }

    for field in (expected["resolveFields"] as? [[String: Any]]) ?? [] {
        guard let rule = field["rule"] as? String,
              let expectedValue = field["value"] as? String else { continue }
        let name = field["name"] as? String ?? "resolveField"
        let raw = LegadoRuleEngine.firstValue(rule, in: document, context: context)
        let actualValue = BookSourceService().resolve(raw, base: URL(string: base))
        report.check(sampleID: fixtureCase.id,
                     group: fixtureCase.group,
                     stage: fixtureCase.stage,
                     assertion: "resolveFields.\(name)",
                     actual: actualValue,
                     expected: expectedValue)
    }
}

private func runJSONRule(fixtureCase: FixtureCase,
                         root: URL,
                         report: FixtureReport) throws {
    let expected = fixtureCase.expected
    let base = expected["baseURL"] as? String ?? "https://json.fixture.example/"
    let object = try loadJSON(fixtureCase.input, root: root)
    let source = makeFixtureSource(baseURL: base)
    let context = LegadoRuleContext(source: source, baseURL: URL(string: base))
    let emptyDocument = HTMLDocument.parse("")
    let itemPath = expected["itemPath"] as? String ?? "$"
    let items = LegadoJSONPath.values(itemPath, in: object)

    if let itemCount = expected["itemCount"] as? NSNumber {
        report.check(sampleID: fixtureCase.id,
                     group: fixtureCase.group,
                     stage: fixtureCase.stage,
                     assertion: "itemCount",
                     actual: "\(items.count)",
                     expected: "\(itemCount.intValue)")
    }

    for field in (expected["itemFields"] as? [[String: Any]]) ?? [] {
        guard let rule = field["rule"] as? String else { continue }
        let name = field["name"] as? String ?? "itemField"
        let expectedValues = (field["values"] as? [String]) ?? []
        let actualValues = items.map { item -> String in
            if rule.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("$") {
                return LegadoJSONPath.stringValues(rule, in: item).first ?? ""
            }
            let raw = LegadoJSONPath.stringify(item) ?? ""
            return LegadoRuleEngine.value(rule,
                                          in: emptyDocument,
                                          context: context,
                                          text: raw,
                                          item: item)
        }
        compareStrings(report: report,
                       fixtureCase: fixtureCase,
                       assertion: "itemFields.\(name)",
                       actual: actualValues,
                       expected: expectedValues)
    }

    for field in (expected["directValues"] as? [[String: Any]]) ?? [] {
        guard let path = field["path"] as? String else { continue }
        let name = field["name"] as? String ?? "directValues"
        let expectedValues = (field["values"] as? [String]) ?? []
        let actualValues = LegadoJSONPath.stringValues(path, in: object)
        compareStrings(report: report,
                       fixtureCase: fixtureCase,
                       assertion: "directValues.\(name)",
                       actual: actualValues,
                       expected: expectedValues)
    }

    for field in (expected["filterPaths"] as? [[String: Any]]) ?? [] {
        guard let path = field["path"] as? String else { continue }
        let expectedValues = (field["values"] as? [String]) ?? []
        let actualValues = LegadoJSONPath.values(path, in: object).compactMap {
            LegadoRuleEngine.value("$.name",
                                   in: emptyDocument,
                                   context: context,
                                   text: LegadoJSONPath.stringify($0) ?? "",
                                   item: $0)
        }
        compareStrings(report: report,
                       fixtureCase: fixtureCase,
                       assertion: "filterPaths.\(path)",
                       actual: actualValues,
                       expected: expectedValues)
    }

    for field in (expected["rawTypes"] as? [[String: Any]]) ?? [] {
        guard let path = field["path"] as? String else { continue }
        let value = LegadoJSONPath.values(path, in: object).first
        let actualType: String
        if value == nil || value is NSNull {
            actualType = "null"
        } else if let number = value as? NSNumber,
                  CFGetTypeID(number) == CFBooleanGetTypeID() {
            actualType = "boolean"
        } else if value is NSNumber {
            actualType = "number"
        } else if value is String {
            actualType = "string"
        } else if value is [Any] {
            actualType = "array"
        } else if value is [String: Any] {
            actualType = "object"
        } else {
            actualType = "unknown"
        }
        report.check(sampleID: fixtureCase.id,
                     group: fixtureCase.group,
                     stage: fixtureCase.stage,
                     assertion: "rawTypes.\(path).type",
                     actual: actualType,
                     expected: field["type"] as? String ?? "")
        report.check(sampleID: fixtureCase.id,
                     group: fixtureCase.group,
                     stage: fixtureCase.stage,
                     assertion: "rawTypes.\(path).string",
                     actual: value.map { LegadoJSONPath.stringify($0) ?? "" } ?? "",
                     expected: field["string"] as? String ?? "")
    }

    for structure in (expected["alternateStructures"] as? [[String: Any]]) ?? [] {
        guard let path = structure["itemPath"] as? String else { continue }
        let name = structure["name"] as? String ?? "alternate"
        let structureItems = LegadoJSONPath.values(path, in: object)
        if let count = structure["itemCount"] as? NSNumber {
            report.check(sampleID: fixtureCase.id,
                         group: fixtureCase.group,
                         stage: fixtureCase.stage,
                         assertion: "alternateStructures.\(name).count",
                         actual: "\(structureItems.count)",
                         expected: "\(count.intValue)")
        }
        let actualValues = structureItems.map { item in
            LegadoRuleEngine.value("$.title",
                                   in: emptyDocument,
                                   context: context,
                                   text: LegadoJSONPath.stringify(item) ?? "",
                                   item: item)
        }
        compareStrings(report: report,
                       fixtureCase: fixtureCase,
                       assertion: "alternateStructures.\(name).values",
                       actual: actualValues,
                       expected: (structure["values"] as? [String]) ?? [])
    }
}

private func normalizedQuery(_ value: Any?) -> [String: [String]] {
    guard let dictionary = value as? [String: Any] else { return [:] }
    return dictionary.reduce(into: [:]) { result, entry in
        if let values = entry.value as? [String] {
            result[entry.key] = values
        } else if let values = entry.value as? [Any] {
            result[entry.key] = values.map { "\($0)" }
        } else {
            result[entry.key] = ["\(entry.value)"]
        }
    }
}

private func queryText(_ query: [String: [String]]) -> String {
    normalizedJSONText(query)
}

private func runRequestSpec(fixtureCase: FixtureCase,
                            root: URL,
                            report: FixtureReport) throws {
    let raw = try loadString(fixtureCase.input, root: root)
    let expected = fixtureCase.expected
    let keyword = expected["keyword"] as? String
    let page = (expected["page"] as? NSNumber)?.intValue ?? 1
    let source = makeFixtureSource(baseURL: expected["url"] as? String ?? "https://fixture.example")
    guard let parsed = LegadoRequestSpec.objectSpec(from: raw) else {
        report.fail(sampleID: fixtureCase.id,
                    group: fixtureCase.group,
                    stage: fixtureCase.stage,
                    assertion: "objectSpec",
                    error: "nil")
        return
    }
    let spec = parsed.expanded(keyword: keyword, page: page, source: source)
    report.check(sampleID: fixtureCase.id, group: fixtureCase.group, stage: fixtureCase.stage,
                 assertion: "url",
                 actual: spec.url,
                 expected: expected["url"] as? String ?? "")
    report.check(sampleID: fixtureCase.id, group: fixtureCase.group, stage: fixtureCase.stage,
                 assertion: "method",
                 actual: spec.method,
                 expected: expected["method"] as? String ?? "")
    report.check(sampleID: fixtureCase.id, group: fixtureCase.group, stage: fixtureCase.stage,
                 assertion: "charset",
                 actual: spec.charset ?? "",
                 expected: expected["charset"] as? String ?? "")
    let expectedHeaders = expected["headers"] as? [String: String] ?? [:]
    for (name, value) in expectedHeaders.sorted(by: { $0.key < $1.key }) {
        report.check(sampleID: fixtureCase.id, group: fixtureCase.group, stage: fixtureCase.stage,
                     assertion: "headers.\(name)",
                     actual: spec.headers[name] ?? "",
                     expected: value)
    }
    if let expectedBody = expected["bodyJSON"] {
        let parsedBody = spec.body.flatMap {
            try? JSONSerialization.jsonObject(with: Data($0.utf8),
                                              options: [.fragmentsAllowed])
        }
        report.check(sampleID: fixtureCase.id, group: fixtureCase.group, stage: fixtureCase.stage,
                     assertion: "bodyJSON",
                     actual: parsedBody.map(normalizedJSONText) ?? "invalid-json",
                     expected: normalizedJSONText(expectedBody))
    }
}

private func runRequestTransport(fixtureCase: FixtureCase,
                                 root: URL,
                                 mockBase: String?,
                                 report: FixtureReport) async throws {
    guard let mockBase, !mockBase.isEmpty else {
        report.fail(sampleID: fixtureCase.id,
                    group: fixtureCase.group,
                    stage: fixtureCase.stage,
                    assertion: "mockServer",
                    error: "M21_MOCK_URL 未设置")
        return
    }
    let expected = fixtureCase.expected
    let keyword = expected["keyword"] as? String
    let page = (expected["page"] as? NSNumber)?.intValue ?? 1
    let raw = try loadString(fixtureCase.input, root: root)
    let source = makeFixtureSource(baseURL: mockBase)
    let spec = LegadoRequestSpec.parse(raw)
        .expanded(keyword: keyword, page: page, source: source)
    guard spec.url.hasPrefix(mockBase) else {
        report.fail(sampleID: fixtureCase.id,
                    group: fixtureCase.group,
                    stage: fixtureCase.stage,
                    assertion: "requestURL",
                    error: "模板未指向本地 mock：\(spec.url)")
        return
    }

    let cookieDirectory = FileManager.default.temporaryDirectory
        .appendingPathComponent("m21-cookies-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: cookieDirectory,
                                            withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: cookieDirectory) }
    let cookieStore = BookSourceCookieStore(directory: cookieDirectory)
    let network = BookSourceNetwork(cookieStore: cookieStore)
    let response = try await network.fetch(urlString: spec.url,
                                           method: spec.method,
                                           body: spec.body,
                                           headers: spec.headers,
                                           charset: spec.charset,
                                           timeout: 5,
                                           retry: 0,
                                           cookieScope: source.cookieScope)
    if let expectedResponseText = expected["responseText"] as? String {
        report.check(sampleID: fixtureCase.id, group: fixtureCase.group, stage: fixtureCase.stage,
                     assertion: "responseText",
                     actual: response.text,
                     expected: expectedResponseText)
        return
    }

    guard let echoed = try JSONSerialization.jsonObject(with: response.data) as? [String: Any] else {
        report.fail(sampleID: fixtureCase.id,
                    group: fixtureCase.group,
                    stage: fixtureCase.stage,
                    assertion: "echoJSON",
                    error: response.text)
        return
    }
    report.check(sampleID: fixtureCase.id, group: fixtureCase.group, stage: fixtureCase.stage,
                 assertion: "network.method",
                 actual: echoed["method"] as? String ?? "",
                 expected: expected["method"] as? String ?? "")
    report.check(sampleID: fixtureCase.id, group: fixtureCase.group, stage: fixtureCase.stage,
                 assertion: "network.path",
                 actual: echoed["path"] as? String ?? "",
                 expected: expected["path"] as? String ?? "")
    if let expectedQuery = expected["query"] as? [String: Any] {
        report.check(sampleID: fixtureCase.id, group: fixtureCase.group, stage: fixtureCase.stage,
                     assertion: "network.query",
                     actual: queryText(normalizedQuery(echoed["query"])),
                     expected: queryText(normalizedQuery(expectedQuery)))
    }
    if let expectedBody = expected["body"] as? String {
        report.check(sampleID: fixtureCase.id, group: fixtureCase.group, stage: fixtureCase.stage,
                     assertion: "network.body",
                     actual: echoed["body"] as? String ?? "",
                     expected: expectedBody)
    }
    if let expectedBody = expected["bodyJSON"] {
        let parsedBody = (echoed["body"] as? String).flatMap {
            try? JSONSerialization.jsonObject(with: Data($0.utf8),
                                              options: [.fragmentsAllowed])
        }
        report.check(sampleID: fixtureCase.id, group: fixtureCase.group, stage: fixtureCase.stage,
                     assertion: "network.bodyJSON",
                     actual: parsedBody.map(normalizedJSONText) ?? "invalid-json",
                     expected: normalizedJSONText(expectedBody))
    }
    let actualHeaders = echoed["headers"] as? [String: String] ?? [:]
    let expectedHeaders = expected["headers"] as? [String: String] ?? [:]
    for (name, value) in expectedHeaders.sorted(by: { $0.key < $1.key }) {
        report.check(sampleID: fixtureCase.id, group: fixtureCase.group, stage: fixtureCase.stage,
                     assertion: "network.headers.\(name.lowercased())",
                     actual: actualHeaders[name.lowercased()] ?? "",
                     expected: value)
    }
}

private func makeDOMStub(textBySelector: [String: String],
                         title: String,
                         cookie: String,
                         outerHTML: String) -> String {
    let selectorJSON = normalizedJSONText(textBySelector)
    let titleLiteral = jsStringLiteral(title)
    let cookieLiteral = jsStringLiteral(cookie)
    let htmlLiteral = jsStringLiteral(outerHTML)
    return """
    (function () {
      var textMap = \(selectorJSON);
      var title = \(titleLiteral);
      var cookie = \(cookieLiteral);
      var outer = \(htmlLiteral);
      function makeNode(selector) {
        return {
          textContent: textMap[selector] || '',
          getAttribute: function (name) { return name === 'data-selector' ? selector : null; },
          querySelectorAll: function () { return []; },
          querySelector: function () { return null; },
          childNodes: []
        };
      }
      function makeHolder() {
        var holder = { _html: '' };
        holder.querySelectorAll = function () { return []; };
        holder.querySelector = function () { return null; };
        holder.getAttribute = function () { return null; };
        holder.childNodes = [];
        Object.defineProperty(holder, 'innerHTML', {
          get: function () { return holder._html; },
          set: function (value) { holder._html = String(value); }
        });
        Object.defineProperty(holder, 'textContent', {
          get: function () { return holder._html.replace(/<[^>]*>/g, ''); }
        });
        return holder;
      }
      globalThis.document = {
        title: title,
        cookie: cookie,
        textContent: '',
        documentElement: { outerHTML: outer },
        querySelectorAll: function (selector) {
          return Object.prototype.hasOwnProperty.call(textMap, selector)
            ? [makeNode(selector)] : [];
        },
        querySelector: function (selector) {
          return Object.prototype.hasOwnProperty.call(textMap, selector)
            ? makeNode(selector) : null;
        },
        createElement: function () { return makeHolder(); },
        getElementsByTagName: function () { return []; }
      };
    })();
    """
}

private func jsStringLiteral(_ value: String) -> String {
    guard let data = try? JSONSerialization.data(withJSONObject: value,
                                                 options: [.fragmentsAllowed]),
          let text = String(data: data, encoding: .utf8) else {
        return "\"\""
    }
    return text
}

private func evaluateWebEnvelope(context: JSContext,
                                 script: String) -> [String: Any]? {
    context.evaluateScript(script)
    if let exception = context.exception {
        return ["__exception": exception.toString() ?? "unknown"]
    }
    guard let sinkJSON = context.objectForKeyedSubscript("__m21SinkValue")?.toString(),
          let data = sinkJSON.data(using: .utf8),
          let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
        return nil
    }
    context.setObject("", forKeyedSubscript: "__m21SinkValue" as NSString)
    return object
}

private func runWebScript(fixtureCase: FixtureCase,
                          root: URL,
                          report: FixtureReport) throws {
    let html = try loadString(fixtureCase.input, root: root)
    let expected = fixtureCase.expected
    let source = makeFixtureSource(baseURL: "https://fixture.example")
    let ruleContext = LegadoRuleContext(source: source,
                                        baseURL: URL(string: "https://fixture.example/page"))
    let document = HTMLDocument.parse(html)
    guard let userRule = expected["userRule"] as? String else {
        report.fail(sampleID: fixtureCase.id,
                    group: fixtureCase.group,
                    stage: fixtureCase.stage,
                    assertion: "userRule",
                    error: "missing")
        return
    }
    let userCode = LegadoRuleEngine.value(userRule, in: document, context: ruleContext)
    let actualTitle = LegadoRuleEngine.firstValue("tag.title@text",
                                                  in: document,
                                                  context: ruleContext)
    report.check(sampleID: fixtureCase.id, group: fixtureCase.group, stage: fixtureCase.stage,
                 assertion: "documentTitle",
                 actual: actualTitle,
                 expected: expected["documentTitle"] as? String ?? "")

    var textBySelector: [String: String] = [:]
    for selector in (expected["domSelectors"] as? [String]) ?? [] {
        textBySelector[selector] = LegadoRuleEngine.firstValue("\(selector)@text",
                                                                in: document,
                                                                context: ruleContext)
    }
    let documentCookie = expected["documentCookie"] as? String ?? ""
    let domStub = makeDOMStub(textBySelector: textBySelector,
                              title: actualTitle,
                              cookie: documentCookie,
                              outerHTML: html)

    var cookies: [WebCookie] = []
    if let setCookie = expected["setCookie"] as? String {
        let cookieURL = URL(string: expected["cookieURL"] as? String
                            ?? "https://fixture.example/")!
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        cookies = WebCookieJar.parseSetCookie(setCookie, url: cookieURL, now: now)
        report.check(sampleID: fixtureCase.id, group: fixtureCase.group, stage: fixtureCase.stage,
                     assertion: "cookie.count",
                     actual: "\(cookies.count)",
                     expected: "1")
        report.check(sampleID: fixtureCase.id, group: fixtureCase.group, stage: fixtureCase.stage,
                     assertion: "cookie.header",
                     actual: WebCookieJar.header(for: cookieURL, cookies: cookies, now: now),
                     expected: "sid=fixture-session")
    }

    let js = JSContext()!
    let sinkBox = WebSinkBox()
    let sink: @convention(block) (String) -> Void = { value in
        sinkBox.json = value
        sinkBox.count += 1
        js.setObject(value, forKeyedSubscript: "__m21SinkValue" as NSString)
    }
    js.setObject(sink, forKeyedSubscript: "__srSink" as NSString)
    js.evaluateScript(domStub)
    js.evaluateScript("globalThis.__m21SinkValue = '';")

    let variables = expected["variables"] as? [String: String] ?? [:]
    let bootstrap = WebContextScript.bootstrap(
        pageURL: "https://fixture.example/page",
        round: 1,
        sourceKey: "https://fixture.example",
        sourceName: "M21 Fixture Source",
        variables: variables,
        cookies: cookies,
        cache: [:])
    let script = WebContextScript.wrapper(bootstrap: bootstrap, userCode: userCode)
    guard let envelopeJSON = evaluateWebEnvelope(context: js, script: script),
          let envelope = WebBridgeProtocol.decodeEnvelope(envelopeJSON) else {
        report.fail(sampleID: fixtureCase.id,
                    group: fixtureCase.group,
                    stage: fixtureCase.stage,
                    assertion: "webEnvelope",
                    error: js.exception?.toString() ?? "empty")
        return
    }
    report.check(sampleID: fixtureCase.id, group: fixtureCase.group, stage: fixtureCase.stage,
                 assertion: "webEnvelope.error",
                 actual: envelope.error ?? "",
                 expected: "")
    report.check(sampleID: fixtureCase.id, group: fixtureCase.group, stage: fixtureCase.stage,
                 assertion: "webEnvelope.pendingCount",
                 actual: "\(envelope.pending.count)",
                 expected: "\((expected["pendingCount"] as? NSNumber)?.intValue ?? -1)")

    if let replay = expected["replay"] as? [String: Any] {
        let kind = WebBridgeRequest.Kind(rawValue: replay["kind"] as? String ?? "ajax") ?? .ajax
        let raw = replay["raw"] as? String ?? ""
        let request = WebBridgeRequest(kind: kind, raw: raw)
        report.check(sampleID: fixtureCase.id, group: fixtureCase.group, stage: fixtureCase.stage,
                     assertion: "replay.pending.kind",
                     actual: envelope.pending.first?.kind.rawValue ?? "",
                     expected: kind.rawValue)
        report.check(sampleID: fixtureCase.id, group: fixtureCase.group, stage: fixtureCase.stage,
                     assertion: "replay.pending.raw",
                     actual: envelope.pending.first?.raw ?? "",
                     expected: raw)
        let response = WebBridgeResponse(code: (replay["code"] as? NSNumber)?.intValue ?? 0,
                                         body: replay["body"] as? String ?? "")
        let firstPlan = WebReplayPlanner.step(pending: envelope.pending,
                                              cache: [:],
                                              round: 1)
        let firstPlanCount: Int
        if case .fetch(let requests) = firstPlan {
            firstPlanCount = requests.count
        } else {
            firstPlanCount = -1
        }
        report.check(sampleID: fixtureCase.id, group: fixtureCase.group, stage: fixtureCase.stage,
                     assertion: "replay.firstPlan",
                     actual: "\(firstPlanCount)",
                     expected: "1")
        let cache = [request.cacheKey: response]
        let secondPlan = WebReplayPlanner.step(pending: envelope.pending,
                                               cache: cache,
                                               round: 2)
        let secondPlanFinished: Bool
        if case .finished = secondPlan {
            secondPlanFinished = true
        } else {
            secondPlanFinished = false
        }
        report.check(sampleID: fixtureCase.id, group: fixtureCase.group, stage: fixtureCase.stage,
                     assertion: "replay.secondPlan",
                     actual: "\(secondPlanFinished)",
                     expected: "true")
        let replayBootstrap = WebContextScript.bootstrap(
            pageURL: "https://fixture.example/page",
            round: 2,
            sourceKey: "https://fixture.example",
            sourceName: "M21 Fixture Source",
            variables: variables,
            cookies: cookies,
            cache: cache)
        let replayScript = WebContextScript.wrapper(bootstrap: replayBootstrap, userCode: userCode)
        guard let replayJSON = evaluateWebEnvelope(context: js, script: replayScript),
              let replayed = WebBridgeProtocol.decodeEnvelope(replayJSON) else {
            report.fail(sampleID: fixtureCase.id,
                        group: fixtureCase.group,
                        stage: fixtureCase.stage,
                        assertion: "replayedEnvelope",
                        error: js.exception?.toString() ?? "empty")
            return
        }
        report.check(sampleID: fixtureCase.id, group: fixtureCase.group, stage: fixtureCase.stage,
                     assertion: "replayedEnvelope.pendingCount",
                     actual: "\(replayed.pending.count)",
                     expected: "0")
        report.check(sampleID: fixtureCase.id, group: fixtureCase.group, stage: fixtureCase.stage,
                     assertion: "value",
                     actual: replayed.text,
                     expected: expected["value"] as? String ?? "")
    } else {
        report.check(sampleID: fixtureCase.id, group: fixtureCase.group, stage: fixtureCase.stage,
                     assertion: "value",
                     actual: envelope.text,
                     expected: expected["value"] as? String ?? "")
    }

    if let timeout = expected["timeout"] as? [String: Any] {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        var callbackCount = 0
        let registry = WebPendingBridgeCalls()
        let deadline = WebBridgeDeadline(
            startedAt: now,
            timeout: timeout["timeoutSeconds"] as? TimeInterval ?? 10)
        _ = registry.register(id: "fixture-timeout", deadline: deadline) { _ in
            callbackCount += 1
        }
        let elapsed = timeout["elapsedSeconds"] as? TimeInterval ?? 11
        let expired = registry.expire(at: now.addingTimeInterval(elapsed))
        report.check(sampleID: fixtureCase.id, group: fixtureCase.group, stage: fixtureCase.stage,
                     assertion: "timeout.expiredCount",
                     actual: "\(expired.count)",
                     expected: "\((timeout["expiredCount"] as? NSNumber)?.intValue ?? 1)")
        report.check(sampleID: fixtureCase.id, group: fixtureCase.group, stage: fixtureCase.stage,
                     assertion: "timeout.callbackCount",
                     actual: "\(callbackCount)",
                     expected: "1")
        let exhaustedPlan = WebReplayPlanner.step(pending: envelope.pending,
                                                  cache: [:],
                                                  round: WebReplayPlanner.maxRounds)
        let exhausted: Bool
        if case .exhausted = exhaustedPlan {
            exhausted = true
        } else {
            exhausted = false
        }
        report.check(sampleID: fixtureCase.id, group: fixtureCase.group, stage: fixtureCase.stage,
                     assertion: "timeout.plannerExhausted",
                     actual: "\(exhausted)",
                     expected: "\((timeout["plannerExhausted"] as? Bool) ?? true)")
    }
}

private func firstSource(_ relativePath: String, root: URL) throws -> BookSource {
    try sourceFromFixture(relativePath, root: root)
}

private func runE2ENovel(fixtureCase: FixtureCase,
                         root: URL,
                         report: FixtureReport) throws {
    let source = try firstSource(fixtureCase.input, root: root)
    report.check(sampleID: fixtureCase.id, group: fixtureCase.group, stage: fixtureCase.stage,
                 assertion: "sourceCount",
                 actual: "1",
                 expected: "\((fixtureCase.expected["sourceCount"] as? NSNumber)?.intValue ?? 1)")
    let resources = fixtureCase.resources
    let base = URL(string: source.sourceURL)!
    let ruleContext = LegadoRuleContext(source: source, baseURL: base)
    let searchRules = resolvedRules(source: source,
                                    family: "ruleSearch",
                                    stage: .search)
    let searchDocument = HTMLDocument.parse(
        try loadString(resources["search"] ?? "", root: root))
    let searchItems = searchDocument.selectMerged(searchRules["bookList"] ?? "")
    report.check(sampleID: fixtureCase.id, group: fixtureCase.group, stage: fixtureCase.stage,
                 assertion: "search.count",
                 actual: "\(searchItems.count)",
                 expected: "\((fixtureCase.expected["searchCount"] as? NSNumber)?.intValue ?? 0)")
    let searchNames = searchItems.map {
        LegadoRuleEngine.firstValue(searchRules["name"] ?? "", in: [$0], context: ruleContext)
    }
    compareStrings(report: report, fixtureCase: fixtureCase,
                   assertion: "search.names",
                   actual: searchNames,
                   expected: fixtureCase.expected["searchNames"] as? [String] ?? [])
    let searchAuthors = searchItems.map {
        LegadoRuleEngine.firstValue(searchRules["author"] ?? "", in: [$0], context: ruleContext)
    }
    compareStrings(report: report, fixtureCase: fixtureCase,
                   assertion: "search.authors",
                   actual: searchAuthors,
                   expected: fixtureCase.expected["searchAuthors"] as? [String] ?? [])

    let tocRules = resolvedRules(source: source, family: "ruleToc", stage: .toc)
    let tocDocument = HTMLDocument.parse(
        try loadString(resources["toc"] ?? "", root: root))
    let tocItems = tocDocument.selectMerged(tocRules["chapterList"] ?? "")
    report.check(sampleID: fixtureCase.id, group: fixtureCase.group, stage: fixtureCase.stage,
                 assertion: "toc.count",
                 actual: "\(tocItems.count)",
                 expected: "\((fixtureCase.expected["tocCount"] as? NSNumber)?.intValue ?? 0)")
    let tocNames = tocItems.map {
        LegadoRuleEngine.firstValue(tocRules["chapterName"] ?? "", in: [$0], context: ruleContext)
    }
    compareStrings(report: report, fixtureCase: fixtureCase,
                   assertion: "toc.names",
                   actual: tocNames,
                   expected: fixtureCase.expected["tocNames"] as? [String] ?? [])
    let tocURLs = tocItems.map {
        LegadoRuleEngine.firstValue(tocRules["chapterUrl"] ?? "", in: [$0], context: ruleContext)
    }
    compareStrings(report: report, fixtureCase: fixtureCase,
                   assertion: "toc.urls",
                   actual: tocURLs,
                   expected: fixtureCase.expected["tocURLs"] as? [String] ?? [])

    let contentRules = resolvedRules(source: source, family: "ruleContent", stage: .content)
    let contentDocument = HTMLDocument.parse(
        try loadString(resources["content"] ?? "", root: root))
    let rawContent = LegadoRuleEngine.value(contentRules["content"] ?? "",
                                            in: contentDocument,
                                            context: ruleContext)
    let content = HTMLDocument.parse(rawContent).root.plainTextValue
    report.check(sampleID: fixtureCase.id, group: fixtureCase.group, stage: fixtureCase.stage,
                 assertion: "content.text",
                 actual: content,
                 expected: fixtureCase.expected["contentText"] as? String ?? "")
}

private func runE2EJSON(fixtureCase: FixtureCase,
                        root: URL,
                        report: FixtureReport) throws {
    let source = try firstSource(fixtureCase.input, root: root)
    report.check(sampleID: fixtureCase.id, group: fixtureCase.group, stage: fixtureCase.stage,
                 assertion: "sourceCount",
                 actual: "1",
                 expected: "\((fixtureCase.expected["sourceCount"] as? NSNumber)?.intValue ?? 1)")
    let base = URL(string: source.sourceURL)!
    let emptyDocument = HTMLDocument.parse("")
    let ruleContext = LegadoRuleContext(source: source, baseURL: base)
    let searchRoot = try loadJSON(fixtureCase.resources["search"] ?? "", root: root)
    let searchRules = resolvedRules(source: source, family: "ruleSearch", stage: .search)
    let searchItems = LegadoJSONPath.values(searchRules["bookList"] ?? "$", in: searchRoot)
    report.check(sampleID: fixtureCase.id, group: fixtureCase.group, stage: fixtureCase.stage,
                 assertion: "search.count",
                 actual: "\(searchItems.count)",
                 expected: "\((fixtureCase.expected["searchCount"] as? NSNumber)?.intValue ?? 0)")
    let searchNames = searchItems.map { item in
        LegadoRuleEngine.value(searchRules["name"] ?? "",
                               in: emptyDocument,
                               context: ruleContext,
                               text: LegadoJSONPath.stringify(item) ?? "",
                               item: item)
    }
    compareStrings(report: report, fixtureCase: fixtureCase,
                   assertion: "search.names",
                   actual: searchNames,
                   expected: fixtureCase.expected["searchNames"] as? [String] ?? [])

    let tocRoot = try loadJSON(fixtureCase.resources["toc"] ?? "", root: root)
    let tocRules = resolvedRules(source: source, family: "ruleToc", stage: .toc)
    let tocItems = LegadoJSONPath.values(tocRules["chapterList"] ?? "$", in: tocRoot)
    report.check(sampleID: fixtureCase.id, group: fixtureCase.group, stage: fixtureCase.stage,
                 assertion: "toc.count",
                 actual: "\(tocItems.count)",
                 expected: "\((fixtureCase.expected["tocCount"] as? NSNumber)?.intValue ?? 0)")
    let tocNames = tocItems.map { item in
        LegadoRuleEngine.value(tocRules["chapterName"] ?? "",
                               in: emptyDocument,
                               context: ruleContext,
                               text: LegadoJSONPath.stringify(item) ?? "",
                               item: item)
    }
    compareStrings(report: report, fixtureCase: fixtureCase,
                   assertion: "toc.names",
                   actual: tocNames,
                   expected: fixtureCase.expected["tocNames"] as? [String] ?? [])

    let contentRoot = try loadJSON(fixtureCase.resources["content"] ?? "", root: root)
    let contentRules = resolvedRules(source: source, family: "ruleContent", stage: .content)
    let chapter = LegadoJSONPath.values("$.data.chapter", in: contentRoot).first
    let content = chapter.map { item in
        LegadoRuleEngine.value(contentRules["content"] ?? "",
                               in: emptyDocument,
                               context: ruleContext,
                               text: LegadoJSONPath.stringify(item) ?? "",
                               item: item)
    } ?? ""
    report.check(sampleID: fixtureCase.id, group: fixtureCase.group, stage: fixtureCase.stage,
                 assertion: "content.text",
                 actual: content,
                 expected: fixtureCase.expected["contentText"] as? String ?? "")
    let images = chapter.map { item in
        LegadoRuleEngine.values(contentRules["imageList"] ?? "",
                                in: emptyDocument,
                                context: ruleContext,
                                text: LegadoJSONPath.stringify(item) ?? "",
                                item: item)
    } ?? []
    compareStrings(report: report, fixtureCase: fixtureCase,
                   assertion: "content.images",
                   actual: images,
                   expected: fixtureCase.expected["images"] as? [String] ?? [])
}

private func runE2EComic(fixtureCase: FixtureCase,
                         root: URL,
                         report: FixtureReport) throws {
    let source = try firstSource(fixtureCase.input, root: root)
    report.check(sampleID: fixtureCase.id, group: fixtureCase.group, stage: fixtureCase.stage,
                 assertion: "sourceCount",
                 actual: "1",
                 expected: "\((fixtureCase.expected["sourceCount"] as? NSNumber)?.intValue ?? 1)")
    let rules = resolvedRules(source: source, family: "ruleContent", stage: .comicContent)
    let baseURL = fixtureCase.expected["baseURL"] as? String ?? source.sourceURL
    let context = LegadoRuleContext(source: source, baseURL: URL(string: baseURL))
    let document = HTMLDocument.parse(
        try loadString(fixtureCase.resources["content"] ?? "", root: root))
    let raw = LegadoRuleEngine.value(rules["content"] ?? "",
                                     in: document,
                                     context: context)
    let images = ComicImageListExtractor.imageURLs(fromRaw: raw, baseURL: baseURL)
    compareStrings(report: report, fixtureCase: fixtureCase,
                   assertion: "images",
                   actual: images,
                   expected: fixtureCase.expected["images"] as? [String] ?? [])
}

private func runTocMerge(fixtureCase: FixtureCase,
                         root: URL,
                         report: FixtureReport) throws {
    guard let object = try loadJSON(fixtureCase.input, root: root) as? [String: Any],
          let pages = object["pages"] as? [[[String: Any]]] else {
        report.fail(sampleID: fixtureCase.id,
                    group: fixtureCase.group,
                    stage: fixtureCase.stage,
                    assertion: "tocInput",
                    error: "pages 结构无效")
        return
    }
    var merger = TocMerger()
    var addedCounts: [Int] = []
    for page in pages {
        let chapters = page.compactMap { item -> RemoteChapter? in
            guard let name = item["name"] as? String,
                  let url = item["url"] as? String else { return nil }
            return RemoteChapter(name: name, url: url)
        }
        addedCounts.append(merger.append(chapters))
    }
    compareStrings(report: report, fixtureCase: fixtureCase,
                   assertion: "merge.addedCounts",
                   actual: addedCounts.map(String.init),
                   expected: (fixtureCase.expected["addedCounts"] as? [Int] ?? []).map(String.init))
    compareStrings(report: report, fixtureCase: fixtureCase,
                   assertion: "merge.names",
                   actual: merger.chapters.map(\.name),
                   expected: fixtureCase.expected["names"] as? [String] ?? [])
    compareStrings(report: report, fixtureCase: fixtureCase,
                   assertion: "merge.urls",
                   actual: merger.chapters.map(\.url),
                   expected: fixtureCase.expected["urls"] as? [String] ?? [])
    compareStrings(report: report, fixtureCase: fixtureCase,
                   assertion: "merge.normalizedURLs",
                   actual: merger.chapters.map { TocMerger.normalizedURL($0.url) },
                   expected: fixtureCase.expected["normalizedURLs"] as? [String] ?? [])
}

private final class ExecutionStringLog {
    var values: [String] = []
}

private func makeExecutionSource(name: String,
                                 url: String,
                                 header: String = "",
                                 jsLib: String? = nil,
                                 rules: [String: [String: String]] = [:]) -> BookSource {
    var object: [String: Any] = [
        "bookSourceName": name,
        "bookSourceUrl": url,
        "bookSourceType": 0,
        "header": header
    ]
    if let jsLib {
        object["jsLib"] = jsLib
    }
    for (family, fields) in rules {
        object[family] = fields
    }
    let raw = (try? JSONSerialization.data(withJSONObject: object)) ?? Data("{}".utf8)
    return BookSource(id: UUID(),
                      name: name,
                      group: "M23",
                      sourceURL: url,
                      type: 0,
                      enabled: true,
                      enabledExplore: false,
                      exploreURL: "",
                      searchURL: "",
                      header: header,
                      comment: "",
                      weight: 0,
                      lastUpdateTime: 0,
                      importedAt: Date(),
                      collectionName: nil,
                      rawJSON: raw)
}

private func executionConfig(_ fixtureCase: FixtureCase,
                             root: URL) throws -> [String: Any] {
    guard let object = try loadJSON(fixtureCase.input, root: root) as? [String: Any] else {
        throw NSError(domain: "M23Fixtures", code: 1,
                      userInfo: [NSLocalizedDescriptionKey: "execution config 无效"])
    }
    return object
}

private func executionTemplate(_ config: [String: Any],
                               _ key: String,
                               mockBase: String) -> String {
    (config[key] as? String ?? "")
        .replacingOccurrences(of: "__MOCK__", with: mockBase)
}

private func executionResponseHeaders(_ response: BookSourceResponse) -> [String: String] {
    guard let object = try? JSONSerialization.jsonObject(with: response.data)
        as? [String: Any],
          let headers = object["headers"] as? [String: Any] else {
        return [:]
    }
    return headers.reduce(into: [:]) { result, pair in
        result[pair.key.lowercased()] = "\(pair.value)"
    }
}

private func fetchExecutionEcho(service: BookSourceService,
                                spec: LegadoRequestSpec,
                                source: BookSource,
                                context: LegadoRuleContext) async throws -> [String: String] {
    let response = try await service.fetchRawPage(spec: spec,
                                                  source: source,
                                                  referer: nil,
                                                  timeout: 5,
                                                  context: context)
    return executionResponseHeaders(response)
}

private func executionNetworkOutcome(url: String, timeout: Int = 5) async -> String {
    do {
        _ = try await BookSourceNetwork.shared.fetch(urlString: url,
                                                     timeout: timeout,
                                                     retry: 0)
        return "success"
    } catch let error as BookSourceNetworkError {
        switch error {
        case .timeout: return "timeout"
        case .cancelled: return "cancelled"
        default: return "error"
        }
    } catch {
        return "error"
    }
}

private func executionSyncOutcome(url: String, timeout: Int = 5) -> String {
    do {
        _ = try BookSourceNetwork.shared.fetchSyncResponse(urlString: url,
                                                           retry: 0,
                                                           timeout: timeout)
        return "success"
    } catch let error as BookSourceNetworkError {
        switch error {
        case .timeout: return "timeout"
        case .cancelled: return "cancelled"
        default: return "error"
        }
    } catch {
        return "error"
    }
}

private func runExecutionRequestLifecycle(fixtureCase: FixtureCase,
                                          root: URL,
                                          mockBase: String?,
                                          report: FixtureReport) async throws {
    guard let mockBase, !mockBase.isEmpty else {
        report.fail(sampleID: fixtureCase.id,
                    group: fixtureCase.group,
                    stage: fixtureCase.stage,
                    assertion: "mockServer",
                    error: "M21_MOCK_URL 未设置")
        return
    }
    let config = try executionConfig(fixtureCase, root: root)
    let service = BookSourceService()
    var actual: [String: String] = [:]

    // 同一书源的两个并发请求使用不同 page/key；动态 header 必须在各自上下文中求值。
    let contextRule = executionTemplate(config, "headerContextRule", mockBase: mockBase)
    let contextSource = makeExecutionSource(
        name: "M23 Header Context",
        url: "https://m23-header-context.example/\(UUID().uuidString)",
        header: contextRule)
    let contextA = LegadoRuleContext(source: contextSource,
                                     baseURL: URL(string: mockBase),
                                     variables: ["key": "alpha"],
                                     page: 2,
                                     stage: .search,
                                     taskID: UUID(),
                                     requestContextKey: "search:alpha:2")
    let contextB = LegadoRuleContext(source: contextSource,
                                     baseURL: URL(string: mockBase),
                                     variables: ["key": "beta"],
                                     page: 3,
                                     stage: .content,
                                     taskID: UUID(),
                                     requestContextKey: "content:beta:3")
    let contextSpec = LegadoRequestSpec(url: mockBase + "/echo-delay?ms=0")
    async let contextFetchA = fetchExecutionEcho(service: service, spec: contextSpec,
                                                 source: contextSource, context: contextA)
    async let contextFetchB = fetchExecutionEcho(service: service, spec: contextSpec,
                                                 source: contextSource, context: contextB)
    let (contextHeadersA, contextHeadersB) = try await (contextFetchA, contextFetchB)
    let directHeaders = service.resolvedHeaders(for: contextSource, context: contextA)
    actual["headerContext"] = [
        "\(directHeaders["X-Page"] ?? "missing"):\(directHeaders["X-Key"] ?? "missing")",
        "\(contextHeadersA["x-page"] ?? "missing"):\(contextHeadersA["x-key"] ?? "missing")",
        "\(contextHeadersB["x-page"] ?? "missing"):\(contextHeadersB["x-key"] ?? "missing")"
    ].joined(separator: "|")

    // 声明版本变化后，同一 source id 的缓存头必须立即失效。
    let cacheSource = makeExecutionSource(
        name: "M23 Header Cache",
        url: "https://m23-header-cache.example/\(UUID().uuidString)",
        header: config["headerCacheV1"] as? String ?? "")
    let firstCache = service.resolvedHeadersCached(for: cacheSource)["X-Cache"] ?? "missing"
    var changedCacheSource = cacheSource
    changedCacheSource.header = config["headerCacheV2"] as? String ?? ""
    let secondCache = service.resolvedHeadersCached(for: changedCacheSource)["X-Cache"]
        ?? "missing"
    actual["headerCache"] = "\(firstCache)->\(secondCache)"

    let legacyDescriptorJSON = """
        {"url":"https://m23-legacy.example/api","method":"POST","bodyFingerprint":"legacy","contextKey":"search:q:1"}
        """
    if let legacyData = legacyDescriptorJSON.data(using: .utf8),
       let legacy = try? JSONDecoder().decode(BookSourceRequestDescriptor.self,
                                               from: legacyData) {
        actual["descriptorMigration"] = [
            legacy.method,
            legacy.charset ?? "nil",
            legacy.responseType ?? "nil",
            legacy.headerFingerprint.isEmpty ? "empty" : "set",
            legacy.requestIdentity.isEmpty ? "empty" : "set"
        ].joined(separator: "|")
    } else {
        actual["descriptorMigration"] = "decode-failed"
    }
    let roundTripDescriptor = BookSourceRequestDescriptor(
        url: "https://m23-roundtrip.example/api",
        method: "POST",
        body: "page=2",
        headers: ["X-Token": "abc"],
        charset: "GBK",
        responseType: "json",
        contextKey: "content:chapter:2",
        taskID: UUID())
    if let encoded = try? JSONEncoder().encode(roundTripDescriptor),
       let decoded = try? JSONDecoder().decode(BookSourceRequestDescriptor.self,
                                               from: encoded),
       decoded == roundTripDescriptor {
        actual["descriptorRoundTrip"] = "ok"
    } else {
        actual["descriptorRoundTrip"] = "mismatch"
    }

    // 两个书源并发请求同一主机：显式 Header 与各自作用域的 Cookie 不得串用。
    let cookieDirectory = FileManager.default.temporaryDirectory
        .appendingPathComponent("m23-cookies-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: cookieDirectory,
                                            withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: cookieDirectory) }
    let cookieStore = BookSourceCookieStore(directory: cookieDirectory)
    let cookieURL = URL(string: mockBase + "/echo-delay?ms=140")!
    let host = cookieURL.host ?? "127.0.0.1"
    let now = Date()
    _ = cookieStore.store([
        WebCookie(name: "stored", value: "scope-a", domain: host, path: "/",
                  expires: now.addingTimeInterval(3600), hostOnly: true)
    ], scope: "scope-a", now: now)
    _ = cookieStore.store([
        WebCookie(name: "stored", value: "scope-b", domain: host, path: "/",
                  expires: now.addingTimeInterval(3600), hostOnly: true)
    ], scope: "scope-b", now: now)
    let network = BookSourceNetwork(cookieStore: cookieStore)
    let sourceHeaderA = config["sourceHeaderA"] as? String ?? "{}"
    let sourceHeaderB = config["sourceHeaderB"] as? String ?? "{}"
    func networkHeaders(sourceHeader: String, scope: String) async throws -> [String: String] {
        let response = try await network.fetch(
            urlString: cookieURL.absoluteString,
            headers: service.parseHeaders(sourceHeader),
            timeout: 5,
            retry: 0,
            cookieScope: scope)
        return executionResponseHeaders(response)
    }
    async let isolatedA = networkHeaders(sourceHeader: sourceHeaderA, scope: "scope-a")
    async let isolatedB = networkHeaders(sourceHeader: sourceHeaderB, scope: "scope-b")
    let (networkA, networkB) = try await (isolatedA, isolatedB)
    actual["sourceIsolation"] = [
        "\(networkA["x-source"] ?? "missing"):\(networkA["cookie"] ?? "missing")",
        "\(networkB["x-source"] ?? "missing"):\(networkB["cookie"] ?? "missing")"
    ].joined(separator: "|")

    let delayedURL = mockBase + "/echo-delay?ms=1500"
    actual["timeout"] = await executionNetworkOutcome(url: delayedURL, timeout: 1)
    let cancelTask = Task { await executionNetworkOutcome(url: delayedURL, timeout: 5) }
    try? await Task.sleep(nanoseconds: 120_000_000)
    cancelTask.cancel()
    actual["cancel"] = await cancelTask.value
    let syncCancelTask = Task.detached {
        executionSyncOutcome(url: delayedURL, timeout: 5)
    }
    try? await Task.sleep(nanoseconds: 120_000_000)
    syncCancelTask.cancel()
    actual["syncCancel"] = await syncCancelTask.value

    // 同一远程 jsLib URL 在不同书源下必须使用各自 Header 获取，不能跨源共享缓存。
    let caseID = UUID().uuidString
    let scriptURL = executionTemplate(config, "scriptURLTemplate", mockBase: mockBase)
        .replacingOccurrences(of: "__CASE__", with: caseID)
    let scriptKey = config["scriptLibraryKey"] as? String ?? "fixture"
    let libraryData = try JSONSerialization.data(withJSONObject: [scriptKey: scriptURL])
    let library = String(data: libraryData, encoding: .utf8) ?? "{}"
    let scriptSourceA = makeExecutionSource(
        name: "M23 Script A",
        url: "https://m23-script-a.example/\(caseID)",
        header: config["scriptHeaderA"] as? String ?? "{}",
        jsLib: library)
    let scriptSourceB = makeExecutionSource(
        name: "M23 Script B",
        url: "https://m23-script-b.example/\(caseID)",
        header: config["scriptHeaderB"] as? String ?? "{}",
        jsLib: library)
    let scriptMarker = "\(scriptKey)Marker()"
    let markerA = LegadoJavaScriptEngine.shared.evaluate(
        scriptMarker,
        result: "",
        context: LegadoRuleContext(source: scriptSourceA,
                                   baseURL: URL(string: scriptSourceA.sourceURL))).first ?? ""
    let markerB = LegadoJavaScriptEngine.shared.evaluate(
        scriptMarker,
        result: "",
        context: LegadoRuleContext(source: scriptSourceB,
                                   baseURL: URL(string: scriptSourceB.sourceURL))).first ?? ""
    actual["scriptIsolation"] = "\(markerA)|\(markerB)"

    compareResultChecks(report: report,
                        fixtureCase: fixtureCase,
                        actual: actual,
                        expectedValue: fixtureCase.expected["checks"])
}

private func runExecutionPagination(fixtureCase: FixtureCase,
                                    root: URL,
                                    mockBase: String?,
                                    report: FixtureReport) async throws {
    guard let mockBase, !mockBase.isEmpty else {
        report.fail(sampleID: fixtureCase.id,
                    group: fixtureCase.group,
                    stage: fixtureCase.stage,
                    assertion: "mockServer",
                    error: "M21_MOCK_URL 未设置")
        return
    }
    let config = try executionConfig(fixtureCase, root: root)
    let rule = executionTemplate(config, "postPaginationRule", mockBase: mockBase)
    let service = BookSourceService()
    let sourceURL = "https://m23-pagination.example/\(UUID().uuidString)"
    let source = makeExecutionSource(
        name: "M23 Pagination",
        url: sourceURL,
        rules: [
            "ruleToc": [
                "chapterList": "a",
                "chapterName": "a@text"
            ],
            "ruleContent": [
                "content": "#content@text",
                "nextContentUrl": rule
            ]
        ])
    let pagedURL = URL(string: mockBase + "/paged")!
    let emptyDocument = HTMLDocument.parse("")
    let pageContext = LegadoRuleContext(source: source,
                                        baseURL: pagedURL,
                                        page: 2,
                                        stage: .toc)
    let generated = service.pageRequests(rule: rule,
                                         document: emptyDocument,
                                         context: pageContext,
                                         base: pagedURL,
                                         source: source,
                                         limit: 8)
    var actual: [String: String] = [
        "postPageCount": "\(generated.count)",
        "postBodies": generated.compactMap(\.body).joined(separator: "|")
    ]

    let fetchedBodies = ExecutionStringLog()
    let book = RemoteBook(sourceID: source.id,
                          name: "M23",
                          author: "",
                          kind: "",
                          intro: "",
                          coverURL: "",
                          bookURL: mockBase + "/book",
                          lastChapter: "")
    let tocOutcome = await service.paginateTableOfContents(
        seed: [],
        rule: rule,
        document: emptyDocument,
        json: nil,
        base: pagedURL,
        source: source,
        book: book,
        applyOrder: true,
        pageLimit: 8,
        pageRetries: 0,
        fetch: { spec, _ in
            fetchedBodies.values.append(spec.body ?? "")
            return TocFetchedPage(text: "<html></html>",
                                  finalURL: URL(string: spec.url) ?? pagedURL,
                                  statusCode: 200,
                                  json: nil)
        })
    actual["tocFetchedBodies"] = fetchedBodies.values.joined(separator: "|")
    actual["tocChapterCount"] = "\(tocOutcome.chapters.count)"

    let chapterSpec = LegadoRequestSpec(url: mockBase + "/paged",
                                        method: "POST",
                                        body: "page=1")
    let chapter = RemoteChapter(name: "第一章",
                                url: mockBase + "/paged",
                                requestSpec: chapterSpec)
    let novel = try await service.content(for: chapter, book: book, source: source)
    actual["contentText"] = novel.text

    let comicSource = makeExecutionSource(
        name: "M23 Comic Pagination",
        url: "https://m23-comic-pagination.example/\(UUID().uuidString)",
        rules: [
            "ruleContent": [
                "content": "#pics img@src",
                "nextContentUrl": executionTemplate(
                    config, "comicPaginationRule", mockBase: mockBase)
            ]
        ])
    let comicBook = RemoteBook(sourceID: comicSource.id,
                               name: "M23 Comic",
                               author: "",
                               kind: "",
                               intro: "",
                               coverURL: "",
                               bookURL: mockBase + "/comic-book",
                               lastChapter: "")
    let comicChapter = RemoteChapter(
        name: "第一话",
        url: mockBase + "/comic",
        requestSpec: LegadoRequestSpec(url: mockBase + "/comic",
                                       method: "POST",
                                       body: "page=1"))
    let comic = await ComicContentService(service: service)
        .content(for: comicChapter, book: comicBook, source: comicSource)
    let imagePaths = (comic.content?.imageURLs ?? []).map {
        URL(string: $0)?.path ?? $0
    }
    actual["comicImages"] = imagePaths.joined(separator: "|")
    actual["comicError"] = comic.error == nil ? "none" : "\(comic.error!)"

    compareResultChecks(report: report,
                        fixtureCase: fixtureCase,
                        actual: actual,
                        expectedValue: fixtureCase.expected["checks"])
}

private func runCase(_ fixtureCase: FixtureCase,
                     root: URL,
                     mockBase: String?,
                     report: FixtureReport) async {
    do {
        switch fixtureCase.probe {
        case "html-rule":
            try runHTMLRule(fixtureCase: fixtureCase, root: root, report: report)
        case "json-rule":
            try runJSONRule(fixtureCase: fixtureCase, root: root, report: report)
        case "request-spec":
            try runRequestSpec(fixtureCase: fixtureCase, root: root, report: report)
        case "request-transport":
            try await runRequestTransport(fixtureCase: fixtureCase,
                                          root: root,
                                          mockBase: mockBase,
                                          report: report)
        case "web-script":
            try runWebScript(fixtureCase: fixtureCase, root: root, report: report)
        case "e2e-novel":
            try runE2ENovel(fixtureCase: fixtureCase, root: root, report: report)
        case "e2e-json":
            try runE2EJSON(fixtureCase: fixtureCase, root: root, report: report)
        case "e2e-comic":
            try runE2EComic(fixtureCase: fixtureCase, root: root, report: report)
        case "toc-merge":
            try runTocMerge(fixtureCase: fixtureCase, root: root, report: report)
        case "inference-response":
            try runInferenceResponse(fixtureCase: fixtureCase, root: root, report: report)
        case "inference-resolution":
            try runInferenceResolution(fixtureCase: fixtureCase, root: root, report: report)
        case "inference-audit":
            try runInferenceAudit(fixtureCase: fixtureCase, root: root, report: report)
        case "inference-invalidation":
            try await runInferenceInvalidation(fixtureCase: fixtureCase,
                                               root: root,
                                               report: report)
        case "inference-concurrency":
            try await runInferenceConcurrency(fixtureCase: fixtureCase,
                                              root: root,
                                              report: report)
        case "execution-request-lifecycle":
            try await runExecutionRequestLifecycle(fixtureCase: fixtureCase,
                                                   root: root,
                                                   mockBase: mockBase,
                                                   report: report)
        case "execution-pagination":
            try await runExecutionPagination(fixtureCase: fixtureCase,
                                             root: root,
                                             mockBase: mockBase,
                                             report: report)
        default:
            report.fail(sampleID: fixtureCase.id,
                        group: fixtureCase.group,
                        stage: fixtureCase.stage,
                        assertion: "probe",
                        error: "未知 probe：\(fixtureCase.probe)")
        }
    } catch {
        report.fail(sampleID: fixtureCase.id,
                    group: fixtureCase.group,
                    stage: fixtureCase.stage,
                    assertion: "execution",
                    error: String(describing: error))
    }
}

private func loadCases(root: URL) throws -> [FixtureCase] {
    let manifestURL = root.appendingPathComponent("manifest.json")
    guard let manifest = try JSONSerialization.jsonObject(with: Data(contentsOf: manifestURL))
        as? [String: Any],
          let catalogs = manifest["caseCatalogs"] as? [String] else {
        throw NSError(domain: "M21Fixtures", code: 3,
                      userInfo: [NSLocalizedDescriptionKey: "manifest.json 无效"])
    }
    var cases: [FixtureCase] = []
    var identifiers = Set<String>()
    for catalogPath in catalogs {
        guard let catalog = try loadJSON(catalogPath, root: root) as? [String: Any],
              let rawCases = catalog["cases"] as? [[String: Any]] else {
            throw NSError(domain: "M21Fixtures", code: 4,
                          userInfo: [NSLocalizedDescriptionKey: "用例目录无效：\(catalogPath)"])
        }
        for rawCase in rawCases {
            let required = ["id", "group", "stage", "probe", "input", "expected",
                            "technologies", "capabilities", "sourceCategory", "privacy"]
            let missing = required.filter { key in
                guard let value = rawCase[key] else { return true }
                if let array = value as? [Any] { return array.isEmpty }
                if let text = value as? String { return text.isEmpty }
                return false
            }
            guard missing.isEmpty,
                  let id = rawCase["id"] as? String,
                  let group = rawCase["group"] as? String,
                  let stage = rawCase["stage"] as? String,
                  let probe = rawCase["probe"] as? String,
                  let input = rawCase["input"] as? String,
                  let expected = rawCase["expected"] as? [String: Any] else {
                throw NSError(domain: "M21Fixtures", code: 5,
                              userInfo: [NSLocalizedDescriptionKey:
                                            "用例元数据不完整：\(rawCase["id"] ?? catalogPath)，缺少 \(missing)"])
            }
            guard identifiers.insert(id).inserted else {
                throw NSError(domain: "M21Fixtures", code: 6,
                              userInfo: [NSLocalizedDescriptionKey: "用例 ID 重复：\(id)"])
            }
            cases.append(FixtureCase(id: id,
                                     group: group,
                                     stage: stage,
                                     probe: probe,
                                     input: input,
                                     resources: rawCase["resources"] as? [String: String] ?? [:],
                                     expected: expected))
        }
    }
    if let expectedCount = manifest["expectedCaseCount"] as? NSNumber,
       cases.count != expectedCount.intValue {
        throw NSError(domain: "M21Fixtures", code: 7,
                      userInfo: [NSLocalizedDescriptionKey:
                                    "manifest 声明 \(expectedCount.intValue) 个用例，实际加载 \(cases.count) 个"])
    }
    return cases
}

@main
private struct M21FixtureRunner {
    static func main() async {
        let fixturesPath = ProcessInfo.processInfo.environment["M21_FIXTURES"]
            ?? (FileManager.default.currentDirectoryPath
                + "/tools/source-compat/fixtures/m21")
        let root = URL(fileURLWithPath: fixturesPath, isDirectory: true)
        let mockBase = ProcessInfo.processInfo.environment["M21_MOCK_URL"]
        let report = FixtureReport()
        do {
            let cases = try loadCases(root: root)
            if cases.isEmpty {
                report.fail(sampleID: "manifest",
                            group: "Parser Unit Tests",
                            stage: "load",
                            assertion: "cases",
                            error: "empty")
            }
            for fixtureCase in cases {
                await runCase(fixtureCase,
                              root: root,
                              mockBase: mockBase,
                              report: report)
            }
            exit(report.finish())
        } catch {
            report.fail(sampleID: "manifest",
                        group: "Parser Unit Tests",
                        stage: "load",
                        assertion: "load",
                        error: String(describing: error))
            exit(report.finish())
        }
    }
}
