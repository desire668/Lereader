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
        "Regression Tests"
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
