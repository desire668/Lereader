#!/bin/bash
# 目录链路探针：打印某条书源的详情响应、tocUrl 求值、chapterList 命中情况。
# 用法：tools/source-compat/probe.sh <BookSources.json> <书源名关键字> [输出目录]
set -e

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

cp "$ROOT/SwiftRead/Models/BookSource.swift" "$WORK/"
cp "$ROOT/SwiftRead/Services/BookSource/"{BookSourceDeclaration,RuntimeInference,RuntimeInferenceEngine,ExecutionContext}.swift "$WORK/"
cp "$ROOT/SwiftRead/Models/BookContentKind.swift" "$WORK/"
cp "$ROOT/SwiftRead/Models/Chapter.swift" "$WORK/"
cp "$ROOT/SwiftRead/Models/RemoteBookLink.swift" "$WORK/"
cp "$ROOT/SwiftRead/Utilities/AppPaths.swift" "$WORK/"
cp "$ROOT/SwiftRead/Services/Remote/RemoteChapterCache.swift" "$WORK/"
cp "$ROOT/SwiftRead/Services/BookSource/"{LegadoCompat,XPathEngine,JsoupBridge,BookSourceVariableStore,BookSourceRuntime,ContentQuality,HTMLEngine,LegadoRuleEngine,LegadoJavaScriptEngine,LegadoJavaRuntime,BookSourceNetworkSupport,BookSourceNetwork,BookSourceService,BookSourcePerformance,BookSourceMaintenance,BookSourceStore,BookSourceContentKindStore}.swift "$WORK/"
cp "$ROOT/SwiftRead/Services/HTMLEntity.swift" "$WORK/"
cp "$ROOT/SwiftRead/Services/"{ReaderPerformanceSettings,ReaderPerformanceStore}.swift "$WORK/"
cp "$ROOT/SwiftRead/Services/BookSource/BookContentKindDetector.swift" "$WORK/"
cp "$ROOT/SwiftRead/Services/BookSource/"{TocPagination,DeviceVisitorIdentity}.swift "$WORK/"
cp "$ROOT/SwiftRead/Services/BookSource/"{BookSourceWeights,BookSourceHealth,BookSourceScheduler,BookSourceHealthProbe}.swift "$WORK/"
cp "$ROOT/SwiftRead/Services/BookSource/"{WebContextRule,WebCookieJar,WebContextCookieStore,WebContextSecurityPolicy,WebContextRuleSurvey,WebBridgeProtocol,WebContextPrelude,WebContextService,WebContextSession,WebContextPool,WebJavaScriptBridge,SourceBrowserSupport}.swift "$WORK/"
cp "$ROOT/tools/source-compat/Probe.swift" "$WORK/"

swiftc -O -o "$WORK/probe" "$WORK"/*.swift
"$WORK/probe" "$@"
