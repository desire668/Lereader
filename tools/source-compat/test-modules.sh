#!/bin/bash
# 分层离线单测：quick <模块文件> / module <功能组> / full / all。
# 所有测试文件共享同一套离线支持设施，按模块选择参与编译的测试源文件。
set -e

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
TESTS="$ROOT/tools/source-compat/tests"
MODE="${1:-full}"
TARGET="${2:-}"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

ALL_MODULES=(
  CoreRuleEngineTests
  RemoteBookCacheTests
  SourceManagementTests
  ChapterMatchingTests
  CatalogRefreshTests
  EPUBAndDetailTests
  SourceSwitchAndDiscoveryTests
  SearchStateTests
  BatchManagementTests
  JavaRuntimeTests
  SiteAdapterTests
  ComicRuleEngineTests
  TocPaginationTests
  WebContextTests
  ImportAndContentKindTests
  ContentKindFixtureTests
  CacheAndBatchRefreshTests
  GeneralCompatibilityTests
  DynamicPageTests
  CoverReplacementTests
  SourceWeightTests
  DeclarationLayersTests
  BookSourceNetworkTests
  BookSourceCompatibilityTests
  BookSourceSemanticFallbackTests
  BookSourceInferenceTests
  IncomingFileTests
  BookSourceImportTests
  ComicGestureTests
  ParagraphCommentTests
)
if [ -f "$TESTS/PerformanceRegressionTests.swift" ]; then
  ALL_MODULES+=(PerformanceRegressionTests)
fi

module_group() {
  case "$1" in
    core) echo "CoreRuleEngineTests ChapterMatchingTests" ;;
    network) echo "BookSourceNetworkTests BookSourceCompatibilityTests SourceManagementTests SearchStateTests" ;;
    catalog) echo "CatalogRefreshTests TocPaginationTests SourceSwitchAndDiscoveryTests" ;;
    content) echo "RemoteBookCacheTests ComicRuleEngineTests DynamicPageTests CoverReplacementTests" ;;
    web) echo "WebContextTests" ;;
    inference) echo "BookSourceInferenceTests DeclarationLayersTests SourceWeightTests ContentKindFixtureTests ImportAndContentKindTests" ;;
    compatibility) echo "GeneralCompatibilityTests SiteAdapterTests JavaRuntimeTests EPUBAndDetailTests BatchManagementTests CacheAndBatchRefreshTests" ;;
    import) echo "IncomingFileTests BookSourceImportTests" ;;
    performance) echo "PerformanceRegressionTests" ;;
    *) return 1 ;;
  esac
}

if [ "$MODE" = "list" ]; then
  printf '%s\n' "${ALL_MODULES[@]}"
  exit 0
fi

SELECTED=()
case "$MODE" in
  quick)
    [ -n "$TARGET" ] || { echo "用法: test-modules.sh quick <ModuleName>" >&2; exit 2; }
    [ -f "$TESTS/$TARGET.swift" ] || { echo "未知模块: $TARGET" >&2; exit 2; }
    SELECTED=("$TARGET")
    ;;
  module)
    [ -n "$TARGET" ] || { echo "用法: test-modules.sh module <core|network|catalog|content|web|inference|compatibility|import|performance>" >&2; exit 2; }
    GROUP="$(module_group "$TARGET")" || { echo "未知功能组: $TARGET" >&2; exit 2; }
    read -r -a SELECTED <<< "$GROUP"
    ;;
  full)
    SELECTED=("${ALL_MODULES[@]}")
    ;;
  all)
    "$0" full
    "$ROOT/tools/source-compat/fixtures-test.sh"
    exit $?
    ;;
  *)
    echo "用法: test-modules.sh [quick <模块>|module <功能组>|full|all|list]" >&2
    exit 2
    ;;
esac

cp "$ROOT/SwiftRead/Models/BookSource.swift" "$WORK/"
cp "$ROOT/SwiftRead/Services/BookSource/"{BookSourceDeclaration,RuntimeInference,RuntimeInferenceEngine,ExecutionContext}.swift "$WORK/"
cp "$ROOT/SwiftRead/Models/TapZoneSettings.swift" "$WORK/"
cp "$ROOT/SwiftRead/Models/Chapter.swift" "$WORK/"
cp "$ROOT/SwiftRead/Readers/ReaderChapterRefresh.swift" "$WORK/"
cp "$ROOT/SwiftRead/Models/RemoteBookLink.swift" "$WORK/"
cp "$ROOT/SwiftRead/Utilities/AppPaths.swift" "$WORK/"
cp "$ROOT/SwiftRead/Services/Remote/RemoteChapterCache.swift" "$WORK/"
cp "$ROOT/SwiftRead/Services/Remote/RemoteSearchService.swift" "$WORK/"
cp "$ROOT/SwiftRead/Services/Remote/ChapterMatcher.swift" "$WORK/"
cp "$ROOT/SwiftRead/Services/Remote/RemoteSourceSwitch.swift" "$WORK/"
cp "$ROOT/SwiftRead/Services/Remote/RemoteSourceMatchPolicy.swift" "$WORK/"
cp "$ROOT/SwiftRead/Services/Remote/RemoteCatalogSnapshot.swift" "$WORK/"
cp "$ROOT/SwiftRead/Services/Remote/RemoteCatalogDiff.swift" "$WORK/"
cp "$ROOT/SwiftRead/Services/Remote/RemoteCatalogRefresh.swift" "$WORK/"
cp "$ROOT/SwiftRead/Services/Remote/RemoteCatalogBatchResult.swift" "$WORK/"
cp "$ROOT/SwiftRead/Views/Discover/MultiSourceSearchViewModel.swift" "$WORK/"
cp "$ROOT/SwiftRead/Views/Library/RemoteBookSourceSearchViewModel.swift" "$WORK/"
cp "$ROOT/SwiftRead/Services/Discover/DiscoverPinnedSources.swift" "$WORK/"
cp "$ROOT/SwiftRead/Services/Discover/DiscoverSourceCatalog.swift" "$WORK/"
cp "$ROOT/SwiftRead/Views/Discover/SourceBrowseViewModel.swift" "$WORK/"
cp "$ROOT/SwiftRead/Services/FontWeightLogic.swift" "$WORK/"
cp "$ROOT/SwiftRead/EPUBParser/EPUBPath.swift" "$WORK/"
cp "$ROOT/SwiftRead/EPUBParser/EPUBImageSource.swift" "$WORK/"
cp "$ROOT/SwiftRead/Services/StringNormalization.swift" "$WORK/"
cp "$ROOT/SwiftRead/Services/TextPurifier.swift" "$WORK/"
cp "$ROOT/SwiftRead/Services/Search/"{SearchScope,ExactMatchPolicy,SearchSourceKind,SearchPriority,SearchHistoryStore,SearchSettingsStore}.swift "$WORK/"
cp "$ROOT/SwiftRead/Views/Search/GlobalSearchViewModel.swift" "$WORK/"
cp "$ROOT/SwiftRead/Services/BookSummaryText.swift" "$WORK/"
cp "$ROOT/SwiftRead/Services/BookDetailInfo.swift" "$WORK/"
cp "$ROOT/SwiftRead/Models/CatalogEntry.swift" "$WORK/"
cp "$ROOT/SwiftRead/TXTParser/"{TXTIndexer,EncodingDetector}.swift "$WORK/"
cp "$ROOT/SwiftRead/EPUBParser/HTMLTokenizer.swift" "$WORK/"
cp "$ROOT/SwiftRead/EPUBParser/OPFParser.swift" "$WORK/"
cp "$ROOT/SwiftRead/Services/BookSource/"{LegadoCompat,XPathEngine,JsoupBridge,BookSourceVariableStore,BookSourceRuntime,ContentQuality,HTMLEngine,LegadoRuleEngine,LegadoJavaScriptEngine,LegadoJavaRuntime,BookSourceNetworkSupport,BookSourceNetwork,BookSourceService,BookSourceMaintenance,BookSourceParser,BookSourceStore,BookSourceDiagnosticReport,BookSourceBatchOperations,BookSourceImporter}.swift "$WORK/"
if [ -f "$ROOT/SwiftRead/Services/BookSource/BookSourcePerformance.swift" ]; then
  cp "$ROOT/SwiftRead/Services/BookSource/BookSourcePerformance.swift" "$WORK/"
fi
cp "$ROOT/SwiftRead/Services/IncomingFileStager.swift" "$WORK/"
cp "$ROOT/SwiftRead/Services/BookSource/"{BookSourceWeights,BookSourceHealth,BookSourceScheduler,BookSourceHealthProbe}.swift "$WORK/"
cp "$ROOT/SwiftRead/Services/"{BookCoverSupport,BookCoverApplicationService}.swift "$WORK/"
cp "$ROOT/SwiftRead/Services/"{ReaderPerformanceSettings,ReaderPerformanceStore}.swift "$WORK/"
cp "$ROOT/SwiftRead/Models/"{Book,ReadingProgress,ReplacementRule,PageContent}.swift "$WORK/"
cp "$ROOT/SwiftRead/Services/"{BookFilePathSafety,LibraryStore}.swift "$WORK/"
cp "$ROOT/SwiftRead/Services/HTMLEntity.swift" "$WORK/"
cp "$ROOT/SwiftRead/Services/BookSource/DeviceVisitorIdentity.swift" "$WORK/"
cp "$ROOT/SwiftRead/Services/BookSource/"{WebContextRule,WebCookieJar,WebContextCookieStore,WebContextSecurityPolicy,WebContextRuleSurvey,WebBridgeProtocol,WebContextPrelude,WebContextService,WebContextSession,WebContextPool,WebJavaScriptBridge,SourceBrowserSupport}.swift "$WORK/"
cp "$ROOT/SwiftRead/Models/ComicChapterContent.swift" "$WORK/"
cp "$ROOT/SwiftRead/Services/BookSource/ComicChapterCache.swift" "$WORK/"
cp "$ROOT/SwiftRead/Readers/Comic/ComicGesturePolicy.swift" "$WORK/"
cp "$ROOT/SwiftRead/Services/BookSource/"{ComicSourceKind,ComicImageListExtractor,ComicImageRequestPolicy,TocPagination}.swift "$WORK/"
cp "$ROOT/SwiftRead/Services/BookSource/ComicContentService.swift" "$WORK/"
cp "$ROOT/SwiftRead/Models/BookContentKind.swift" "$WORK/"
cp "$ROOT/SwiftRead/Services/BookSource/"{BookContentKindDetector,BookSourceContentKindStore}.swift "$WORK/"
cp "$ROOT/SwiftRead/ParagraphComment/Models/"*.swift "$WORK/"
cp "$ROOT/SwiftRead/ParagraphComment/Services/"*.swift "$WORK/"
cp "$ROOT/SwiftRead/ParagraphComment/Support/"*.swift "$WORK/"
cp "$ROOT/SwiftRead/Services/Cache/"{CachePolicy,CacheScanner}.swift "$WORK/"
cp "$TESTS/"{PurifierTypeStubs,BookFileStoreTestStub,TXTIndexerTestStubs}.swift "$WORK/"
cp "$TESTS/"{OfflineTestSupport,BookSourceTestFactory,RemoteBookTestFactory,TestFixtures}.swift "$WORK/"

function_name() {
  case "$1" in
    BookSourceNetworkTests) echo "runM18NetTests" ;;
    BookSourceCompatibilityTests) echo "runM19NetTests" ;;
    BookSourceSemanticFallbackTests) echo "runM19SemanticFallbackTests" ;;
    BookSourceInferenceTests) echo "runM20Tests" ;;
    IncomingFileTests) echo "runIncomingFileTests" ;;
    BookSourceImportTests) echo "runIncomingBookSourceImportTests" ;;
    SourceWeightTests) echo "runM25Tests" ;;
    *) echo "run$1" ;;
  esac
}

CALLS=""
for module in "${SELECTED[@]}"; do
  cp "$TESTS/$module.swift" "$WORK/"
  function="$(function_name "$module")"
  if [ "$function" = "runIncomingFileTests" ]; then
    CALLS+="        $function()"$'\n'
  else
    CALLS+="        await $function()"$'\n'
  fi
done

cat > "$WORK/UnitTestRunner.generated.swift" <<EOF
import Foundation

@main
struct UnitTests {
    static var passed = 0
    static var failed = 0

    static func check(_ name: String, _ actual: String, _ expected: String) {
        if actual == expected {
            passed += 1
            print("  ✓ \\(name)")
        } else {
            failed += 1
            print("  ✗ \\(name)\\n      期望: \\(expected)\\n      实际: \\(actual)")
        }
    }

    static func checkContains(_ name: String, _ actual: String, _ needle: String) {
        if actual.contains(needle) {
            passed += 1
            print("  ✓ \\(name)")
        } else {
            failed += 1
            print("  ✗ \\(name)\\n      期望包含: \\(needle)\\n      实际: \\(actual)")
        }
    }

    static func main() async {
${CALLS}
        print("\\n结果：\\(passed) 通过，\\(failed) 失败")
        exit(failed == 0 ? 0 : 1)
    }
}
EOF

START="$(date +%s)"
if [ "${SOURCE_COMPAT_TEST_TYPECHECK_ONLY:-0}" = "1" ]; then
  swiftc -Onone -disable-sandbox -typecheck "$WORK"/*.swift
  END="$(date +%s)"
  echo "类型检查：$((END - START))s，模块数：${#SELECTED[@]}"
  exit 0
fi
swiftc -Onone -disable-sandbox -o "$WORK/tests" "$WORK"/*.swift
END="$(date +%s)"
echo "编译：$((END - START))s，模块数：${#SELECTED[@]}"
if [ -n "${SOURCE_COMPAT_TEST_OUTPUT:-}" ]; then
  cp "$WORK/tests" "$SOURCE_COMPAT_TEST_OUTPUT"
fi
if [ "${SOURCE_COMPAT_TEST_COMPILE_ONLY:-0}" = "1" ]; then
  exit 0
fi

export SWIFTREAD_STATE_DIR="$WORK/state"
START="$(date +%s)"
SRC_FIXTURES="$ROOT/tools/source-compat/fixtures" "$WORK/tests"
END="$(date +%s)"
echo "执行：$((END - START))s"
