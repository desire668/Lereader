#!/bin/bash
# M19 书源内容类型识别 + 漫画正文链路真实网络验证。
# 用法：tools/source-compat/kindverify.sh <BookSources.json> [书源名关键字] [搜索关键词]
set -e

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

cp "$ROOT/SwiftRead/Models/BookSource.swift" "$WORK/"
cp "$ROOT/SwiftRead/Services/BookSource/"{BookSourceDeclaration,RuntimeInference,RuntimeInferenceEngine,ExecutionContext}.swift "$WORK/"
cp "$ROOT/SwiftRead/Models/BookContentKind.swift" "$WORK/"
cp "$ROOT/SwiftRead/Models/Chapter.swift" "$WORK/"
cp "$ROOT/SwiftRead/Models/ComicChapterContent.swift" "$WORK/"
cp "$ROOT/SwiftRead/Models/RemoteBookLink.swift" "$WORK/"
cp "$ROOT/SwiftRead/Services/Remote/RemoteChapterCache.swift" "$WORK/"
cp "$ROOT/SwiftRead/Services/BookSource/"{LegadoCompat,XPathEngine,JsoupBridge,BookSourceVariableStore,BookSourceRuntime,ContentQuality,HTMLEngine,LegadoRuleEngine,LegadoJavaScriptEngine,LegadoJavaRuntime,BookSourceNetworkSupport,BookSourceNetwork,BookSourceService,BookSourcePerformance,BookSourceMaintenance,BookSourceParser,BookSourceStore,BookSourceImporter,BookSourceBatchOperations,BookSourceDiagnosticReport}.swift "$WORK/"
cp "$ROOT/SwiftRead/Services/BookSource/"{ComicSourceKind,ComicImageListExtractor,ComicImageRequestPolicy,TocPagination,ComicContentService}.swift "$WORK/"
cp "$ROOT/SwiftRead/Services/BookSource/"{BookContentKindDetector,BookSourceContentKindStore}.swift "$WORK/"
cp "$ROOT/SwiftRead/Services/HTMLEntity.swift" "$WORK/"
cp "$ROOT/SwiftRead/Services/"{ReaderPerformanceSettings,ReaderPerformanceStore}.swift "$WORK/"
cp "$ROOT/SwiftRead/Services/BookSource/DeviceVisitorIdentity.swift" "$WORK/"
cp "$ROOT/SwiftRead/Services/BookSource/"{WebContextRule,WebCookieJar,WebContextCookieStore,WebContextSecurityPolicy,WebContextRuleSurvey,WebBridgeProtocol,WebContextPrelude,WebContextService,WebContextSession,WebContextPool,WebJavaScriptBridge}.swift "$WORK/"
cp "$ROOT/tools/source-compat/KindVerify.swift" "$WORK/"

swiftc -O -o "$WORK/kindverify" "$WORK"/*.swift
"$WORK/kindverify" "$@"
