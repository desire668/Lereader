#!/bin/bash
# 目录刷新链路校验（真实网络）：真实目录 → 构造变化 → 差异 → 进度迁移 → 新章正文。
# 用法：tools/source-compat/catalogverify.sh <BookSources.json> [书源名关键字] [书名/书籍地址]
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
cp "$ROOT/SwiftRead/Services/Remote/ChapterMatcher.swift" "$WORK/"
cp "$ROOT/SwiftRead/Services/Remote/RemoteSourceSwitch.swift" "$WORK/"
cp "$ROOT/SwiftRead/Services/Remote/RemoteCatalogSnapshot.swift" "$WORK/"
cp "$ROOT/SwiftRead/Services/Remote/RemoteCatalogDiff.swift" "$WORK/"
cp "$ROOT/SwiftRead/Services/Remote/RemoteCatalogRefresh.swift" "$WORK/"
cp "$ROOT/SwiftRead/Services/BookSource/"{LegadoCompat,XPathEngine,JsoupBridge,BookSourceVariableStore,BookSourceRuntime,ContentQuality,HTMLEngine,LegadoRuleEngine,LegadoJavaScriptEngine,LegadoJavaRuntime,BookSourceNetworkSupport,BookSourceNetwork,BookSourceService,BookSourcePerformance,BookSourceMaintenance,BookSourceStore,BookSourceContentKindStore}.swift "$WORK/"
cp "$ROOT/SwiftRead/Services/HTMLEntity.swift" "$WORK/"
cp "$ROOT/SwiftRead/Services/"{ReaderPerformanceSettings,ReaderPerformanceStore}.swift "$WORK/"
cp "$ROOT/SwiftRead/Services/BookSource/BookContentKindDetector.swift" "$WORK/"
cp "$ROOT/SwiftRead/Services/BookSource/"{TocPagination,DeviceVisitorIdentity}.swift "$WORK/"
cp "$ROOT/SwiftRead/Services/BookSource/"{WebContextRule,WebCookieJar,WebContextCookieStore,WebContextSecurityPolicy,WebContextRuleSurvey,WebBridgeProtocol,WebContextPrelude,WebContextService,WebContextSession,WebContextPool,WebJavaScriptBridge}.swift "$WORK/"
cp "$ROOT/tools/source-compat/CatalogVerify.swift" "$WORK/"

swiftc -O -o "$WORK/catalogverify" "$WORK"/*.swift
"$WORK/catalogverify" "$@"
