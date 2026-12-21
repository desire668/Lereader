import CoreFoundation
import Foundation
import JavaScriptCore

@MainActor
func runInferenceInvalidation(fixtureCase: FixtureCase,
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

func runInferenceConcurrency(fixtureCase: FixtureCase,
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

func compareStrings(report: FixtureReport,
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

func runHTMLRule(fixtureCase: FixtureCase,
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

func runJSONRule(fixtureCase: FixtureCase,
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

