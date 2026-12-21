import CoreFoundation
import Foundation
import JavaScriptCore

@main
struct M21FixtureRunner {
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
