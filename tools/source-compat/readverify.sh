#!/bin/bash
# 远程阅读链路校验（真实网络）：目录 → 首/中/末章正文 → 进度恢复 → 缓存。
# 用法：tools/source-compat/readverify.sh <BookSources.json> [书源名关键字]
set -e

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

cp "$ROOT/SwiftRead/Models/BookSource.swift" "$WORK/"
cp "$ROOT/SwiftRead/Services/BookSource/BookSourceParser.swift" "$WORK/"
cp "$ROOT/SwiftRead/Services/BookSource/"{BookSourceDeclaration,RuntimeInference,RuntimeInferenceEngine,ExecutionContext}.swift "$WORK/"
cp "$ROOT/SwiftRead/Models/BookContentKind.swift" "$WORK/"
cp "$ROOT/SwiftRead/Models/Chapter.swift" "$WORK/"
cp "$ROOT/SwiftRead/Models/RemoteBookLink.swift" "$WORK/"
cp "$ROOT/SwiftRead/Utilities/AppPaths.swift" "$WORK/"
cp "$ROOT/SwiftRead/Services/Remote/RemoteChapterCache.swift" "$WORK/"
cp "$ROOT/SwiftRead/Services/BookSource/"{LegadoCompat,XPathEngine,JsoupBridge,BookSourceVariableStore,BookSourceRuntime,ContentQuality,HTMLEngine,LegadoRuleEngine,LegadoJavaScriptEngine,LegadoJavaRuntime,BookSourceNetworkSupport,BookSourceNetwork,BookSourceService,BookSourcePerformance,BookSourceMaintenance,BookSourceStore,BookSourceContentKindStore}.swift "$WORK/"
cp "$ROOT/SwiftRead/Services/BookSource/"{BookSourceWeights,BookSourceHealth,BookSourceScheduler,BookSourceHealthProbe}.swift "$WORK/"
cp "$ROOT/SwiftRead/Services/HTMLEntity.swift" "$WORK/"
cp "$ROOT/SwiftRead/Services/"{ReaderPerformanceSettings,ReaderPerformanceStore}.swift "$WORK/"
cp "$ROOT/SwiftRead/Services/BookSource/BookContentKindDetector.swift" "$WORK/"
cp "$ROOT/SwiftRead/Services/BookSource/"{TocPagination,DeviceVisitorIdentity}.swift "$WORK/"
cp "$ROOT/SwiftRead/Services/BookSource/"{WebContextRule,WebCookieJar,WebContextCookieStore,WebContextSecurityPolicy,WebContextRuleSurvey,WebBridgeProtocol,WebContextPrelude,WebContextService,WebContextSession,WebContextPool,WebJavaScriptBridge,SourceBrowserSupport}.swift "$WORK/"
cp "$ROOT/tools/source-compat/ReadVerify.swift" "$WORK/"

swiftc -O -o "$WORK/readverify" "$WORK"/*.swift
if [ -n "${READVERIFY_OUTPUT:-}" ]; then
    cp "$WORK/readverify" "$READVERIFY_OUTPUT"
fi
if [ "${READVERIFY_COMPILE_ONLY:-0}" = "1" ]; then
    exit 0
fi
"$WORK/readverify" "$@"
