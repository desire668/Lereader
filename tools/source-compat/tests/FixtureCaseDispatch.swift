import CoreFoundation
import Foundation
import JavaScriptCore

func runCase(_ fixtureCase: FixtureCase,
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

func loadCases(root: URL) throws -> [FixtureCase] {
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

