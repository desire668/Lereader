import Foundation
import SwiftData
import CryptoKit
import JavaScriptCore
import CoreFoundation

@main
struct UnitTests {
    static var passed = 0
    static var failed = 0

    static func check(_ name: String, _ actual: String, _ expected: String) {
        if actual == expected {
            passed += 1
            print("  ✓ \(name)")
        } else {
            failed += 1
            print("  ✗ \(name)\n      期望: \(expected)\n      实际: \(actual)")
        }
    }

    static func checkContains(_ name: String, _ actual: String, _ needle: String) {
        if actual.contains(needle) {
            passed += 1
            print("  ✓ \(name)")
        } else {
            failed += 1
            print("  ✗ \(name)\n      期望包含: \(needle)\n      实际: \(actual)")
        }
    }

    static func main() async {
        runIncomingFileTests()
        await runIncomingBookSourceImportTests()
        await runCoreRuleEngineTests()
        await runRemoteBookCacheTests()
        await runSourceManagementTests()
        await runChapterMatchingTests()
        await runCatalogRefreshTests()
        await runEPUBAndDetailTests()
        await runSourceSwitchAndDiscoveryTests()
        await runSearchStateTests()
        await runBatchManagementTests()
        await runJavaRuntimeTests()
        await runSiteAdapterTests()
        await runComicRuleEngineTests()
        await runTocPaginationTests()
        await runWebContextTests()
        await runImportAndContentKindTests()
        await runContentKindFixtureTests()
        await runCacheAndBatchRefreshTests()
        await runGeneralCompatibilityTests()
        await runDynamicPageTests()
        await runCoverReplacementTests()
        await runM25Tests()
        await runDeclarationLayersTests()
        await runM20Tests()
        await runM19NetTests()
        await runM19SemanticFallbackTests()
        await runM18NetTests()
#if PERFORMANCE_REGRESSION
        await runPerformanceRegressionTests()
#endif

        print("\n结果：\(passed) 通过，\(failed) 失败")
        exit(failed == 0 ? 0 : 1)
    }
}
