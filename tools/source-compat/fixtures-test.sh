#!/bin/bash
# M21 离线 Fixture 回归：调用生产解析器，请求样本由本地 Mock HTTP 服务承载。
set -e

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
WORK="$(mktemp -d)"
PORT_FILE="$WORK/port"
SERVER_PID=""
cleanup() {
  if [ -n "$SERVER_PID" ]; then
    kill "$SERVER_PID" 2>/dev/null || true
    wait "$SERVER_PID" 2>/dev/null || true
  fi
  rm -rf "$WORK"
}
trap cleanup EXIT

python3 "$ROOT/tools/source-compat/m21-mock-server.py" "$PORT_FILE" &
SERVER_PID=$!
for _ in $(seq 1 100); do
  if [ -s "$PORT_FILE" ]; then break; fi
  sleep 0.05
done
if [ ! -s "$PORT_FILE" ]; then
  echo "M21 mock server did not start" >&2
  exit 1
fi
PORT="$(cat "$PORT_FILE")"

cp "$ROOT/SwiftRead/Models/BookSource.swift" "$WORK/"
cp "$ROOT/SwiftRead/Services/BookSource/"{BookSourceDeclaration,RuntimeInference,RuntimeInferenceEngine,ExecutionContext}.swift "$WORK/"
cp "$ROOT/SwiftRead/Models/TapZoneSettings.swift" "$WORK/"
cp "$ROOT/SwiftRead/Models/Chapter.swift" "$WORK/"
cp "$ROOT/SwiftRead/Readers/ReaderChapterRefresh.swift" "$WORK/"
cp "$ROOT/SwiftRead/Models/RemoteBookLink.swift" "$WORK/"
cp "$ROOT/SwiftRead/Utilities/AppPaths.swift" "$WORK/"
cp "$ROOT/SwiftRead/Services/Remote/"{RemoteChapterCache,RemoteSearchService,ChapterMatcher,RemoteSourceSwitch,RemoteSourceMatchPolicy,RemoteCatalogSnapshot,RemoteCatalogDiff,RemoteCatalogRefresh,RemoteCatalogBatchResult}.swift "$WORK/"
cp "$ROOT/SwiftRead/Views/Discover/MultiSourceSearchViewModel.swift" "$WORK/"
cp "$ROOT/SwiftRead/Views/Library/RemoteBookSourceSearchViewModel.swift" "$WORK/"
cp "$ROOT/SwiftRead/Services/Discover/"{DiscoverPinnedSources,DiscoverSourceCatalog}.swift "$WORK/"
cp "$ROOT/SwiftRead/Views/Discover/SourceBrowseViewModel.swift" "$WORK/"
cp "$ROOT/SwiftRead/Services/FontWeightLogic.swift" "$WORK/"
cp "$ROOT/SwiftRead/EPUBParser/"{EPUBPath,EPUBImageSource}.swift "$WORK/"
cp "$ROOT/SwiftRead/Services/"{StringNormalization,TextPurifier,BookSummaryText,BookDetailInfo}.swift "$WORK/"
cp "$ROOT/tools/source-compat/tests/PurifierTypeStubs.swift" "$WORK/"
cp "$ROOT/SwiftRead/Services/Search/"{SearchScope,ExactMatchPolicy,SearchSourceKind,SearchPriority,SearchHistoryStore,SearchSettingsStore}.swift "$WORK/"
cp "$ROOT/SwiftRead/Views/Search/GlobalSearchViewModel.swift" "$WORK/"
cp "$ROOT/SwiftRead/Models/CatalogEntry.swift" "$WORK/"
cp "$ROOT/SwiftRead/TXTParser/"{TXTIndexer,EncodingDetector}.swift "$WORK/"
cp "$ROOT/tools/source-compat/tests/TXTIndexerTestStubs.swift" "$WORK/"
cp "$ROOT/SwiftRead/EPUBParser/"{HTMLTokenizer,OPFParser}.swift "$WORK/"
cp "$ROOT/SwiftRead/Services/BookSource/"{LegadoCompat,XPathEngine,JsoupBridge,BookSourceVariableStore,BookSourceRuntime,ContentQuality,HTMLEngine,LegadoRuleEngine,LegadoJavaScriptEngine,LegadoJavaRuntime,BookSourceNetworkSupport,BookSourceNetwork,BookSourceService,BookSourceMaintenance,BookSourceParser,BookSourceStore,BookSourceDiagnosticReport,BookSourceBatchOperations,BookSourceImporter}.swift "$WORK/"
if [ -f "$ROOT/SwiftRead/Services/BookSource/BookSourcePerformance.swift" ]; then
  cp "$ROOT/SwiftRead/Services/BookSource/BookSourcePerformance.swift" "$WORK/"
fi
cp "$ROOT/SwiftRead/Services/IncomingFileStager.swift" "$WORK/"
cp "$ROOT/SwiftRead/Services/BookSource/"{BookSourceWeights,BookSourceHealth,BookSourceScheduler,BookSourceHealthProbe}.swift "$WORK/"
cp "$ROOT/SwiftRead/Services/"{BookCoverSupport,BookCoverApplicationService,ReaderPerformanceSettings,ReaderPerformanceStore}.swift "$WORK/"
cp "$ROOT/SwiftRead/Models/"{Book,ReadingProgress,ReplacementRule,PageContent}.swift "$WORK/"
cp "$ROOT/SwiftRead/Services/"{BookFilePathSafety,LibraryStore,HTMLEntity}.swift "$WORK/"
cp "$ROOT/SwiftRead/Services/BookSource/DeviceVisitorIdentity.swift" "$WORK/"
cp "$ROOT/SwiftRead/Services/BookSource/"{WebContextRule,WebCookieJar,WebContextCookieStore,WebContextSecurityPolicy,WebContextRuleSurvey,WebBridgeProtocol,WebContextPrelude,WebContextService,WebContextSession,WebContextPool,WebJavaScriptBridge,SourceBrowserSupport}.swift "$WORK/"
cp "$ROOT/SwiftRead/Models/ComicChapterContent.swift" "$WORK/"
cp "$ROOT/SwiftRead/Services/BookSource/"{ComicSourceKind,ComicImageListExtractor,ComicImageRequestPolicy,TocPagination,ComicContentService}.swift "$WORK/"
cp "$ROOT/SwiftRead/Models/BookContentKind.swift" "$WORK/"
cp "$ROOT/SwiftRead/Services/BookSource/"{BookContentKindDetector,BookSourceContentKindStore}.swift "$WORK/"
cp "$ROOT/SwiftRead/Services/Cache/"{CachePolicy,CacheScanner}.swift "$WORK/"
cp "$ROOT/tools/source-compat/tests/BookFileStoreTestStub.swift" "$WORK/"
cp "$ROOT/tools/source-compat/tests/"Fixture*.swift "$WORK/"

swiftc -Onone -disable-sandbox -o "$WORK/fixture-tests" "$WORK"/*.swift
export SWIFTREAD_STATE_DIR="$WORK/state"
M21_FIXTURES="$ROOT/tools/source-compat/fixtures/m21" \
M21_MOCK_URL="http://127.0.0.1:$PORT" \
"$WORK/fixture-tests"
