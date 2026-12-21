import CoreFoundation
import Foundation
import JavaScriptCore

import CoreFoundation
import Foundation
import JavaScriptCore

final class FixtureFailure {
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

final class FixtureReport {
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

final class WebSinkBox {
    var json = ""
    var count = 0
}

struct FixtureCase {
    let id: String
    let group: String
    let stage: String
    let probe: String
    let input: String
    let resources: [String: String]
    let expected: [String: Any]
}

