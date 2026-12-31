#!/bin/bash
# 真实漫画书源端到端检查（联网）：搜索 → 目录 → 正文图片 → 下载首图。
# 与离线测试分开：test.sh 不联网，这个脚本必须联网，失败不代表回归。
#
# 用法：tools/source-compat/live-comic.sh [书源JSON路径] [关键词] [源名称过滤]
set -e

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

cp "$ROOT/SwiftRead/Models/BookSource.swift" "$WORK/"
cp "$ROOT/SwiftRead/Services/BookSource/"{BookSourceDeclaration,RuntimeInference,RuntimeInferenceEngine,ExecutionContext}.swift "$WORK/"
cp "$ROOT/SwiftRead/Models/BookContentKind.swift" "$WORK/"
cp "$ROOT/SwiftRead/Models/TapZoneSettings.swift" "$WORK/"
cp "$ROOT/SwiftRead/Models/Chapter.swift" "$WORK/"
cp "$ROOT/SwiftRead/Models/RemoteBookLink.swift" "$WORK/"
cp "$ROOT/SwiftRead/Models/ComicChapterContent.swift" "$WORK/"
cp "$ROOT/SwiftRead/Models/"{ReplacementRule,PageContent}.swift "$WORK/"
cp "$ROOT/SwiftRead/Utilities/AppPaths.swift" "$WORK/"
cp "$ROOT/SwiftRead/Services/Remote/RemoteChapterCache.swift" "$WORK/"
cp "$ROOT/SwiftRead/Services/Remote/RemoteSearchService.swift" "$WORK/"
cp "$ROOT/SwiftRead/Services/Remote/ChapterMatcher.swift" "$WORK/"
cp "$ROOT/SwiftRead/Services/Remote/RemoteSourceMatchPolicy.swift" "$WORK/"
cp "$ROOT/SwiftRead/Services/StringNormalization.swift" "$WORK/"
cp "$ROOT/SwiftRead/Services/TextPurifier.swift" "$WORK/"
cp "$ROOT/SwiftRead/Services/HTMLEntity.swift" "$WORK/"
cp "$ROOT/tools/source-compat/tests/PurifierTypeStubs.swift" "$WORK/"
cp "$ROOT/SwiftRead/Services/Search/"{SearchScope,ExactMatchPolicy,SearchSourceKind,SearchPriority,SearchHistoryStore,SearchSettingsStore}.swift "$WORK/"
cp "$ROOT/SwiftRead/Views/Search/GlobalSearchViewModel.swift" "$WORK/"
cp "$ROOT/SwiftRead/Services/BookSource/"{ComicSourceKind,ComicImageListExtractor,ComicImageRequestPolicy,ComicContentService,TocPagination}.swift "$WORK/"
cp "$ROOT/SwiftRead/Services/BookSource/ComicChapterCache.swift" "$WORK/"
cp "$ROOT/SwiftRead/Services/Cache/CachePolicy.swift" "$WORK/"
cp "$ROOT/SwiftRead/Services/BookSource/"{LegadoCompat,XPathEngine,JsoupBridge,BookSourceVariableStore,BookSourceRuntime,ContentQuality,HTMLEngine,LegadoRuleEngine,LegadoJavaScriptEngine,LegadoJavaRuntime,BookSourceNetworkSupport,BookSourceNetwork,BookSourceService,BookSourcePerformance,BookSourceMaintenance,BookSourceParser,BookSourceStore,BookSourceDiagnosticReport,BookSourceBatchOperations}.swift "$WORK/"
cp "$ROOT/SwiftRead/Services/BookSource/"{BookSourceWeights,BookSourceHealth,BookSourceScheduler,BookSourceHealthProbe}.swift "$WORK/"
cp "$ROOT/SwiftRead/Services/"{ReaderPerformanceSettings,ReaderPerformanceStore}.swift "$WORK/"
cp "$ROOT/SwiftRead/Services/BookSource/"{WebContextRule,WebContextSession,WebJavaScriptBridge,WebContextPool,WebContextCookieStore,WebContextSecurityPolicy,WebContextPrelude,WebBridgeProtocol,WebCookieJar,WebContextService,SourceBrowserSupport,DeviceVisitorIdentity}.swift "$WORK/"
cp "$ROOT/SwiftRead/Services/BookSource/"{BookContentKindDetector,BookSourceContentKindStore}.swift "$WORK/"
cp "$ROOT/tools/source-compat/tests/LiveComicChecks.swift" "$WORK/"

swiftc -O -disable-sandbox -o "$WORK/live" "$WORK"/*.swift
"$WORK/live" "$@"
