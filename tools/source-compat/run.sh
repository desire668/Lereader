#!/bin/bash
# 书源兼容性检测（命令行版）
#
# 用法：tools/source-compat/run.sh <BookSources.json> [输出.json] [书源过滤]
#
# 这个脚本把 App 里的书源引擎源码与 Harness.swift 一起编译成 macOS 命令行工具，
# 用真实网络跑完 8 项检测。因为是同一份引擎代码，结果与 App 内「兼容性检测」一致，
# 但没有 UI 与主线程约束，28 条书源约 3 分钟跑完。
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
cp "$ROOT/SwiftRead/Services/BookSource/"{LegadoCompat,XPathEngine,JsoupBridge,BookSourceVariableStore,BookSourceRuntime,ContentQuality,HTMLEngine,LegadoRuleEngine,LegadoJavaScriptEngine,LegadoJavaRuntime,BookSourceNetworkSupport,BookSourceNetwork,BookSourceService,BookSourcePerformance,BookSourceMaintenance,BookSourceParser,BookSourceStore,BookSourceContentKindStore,BookSourceDiagnosticReport}.swift "$WORK/"
cp "$ROOT/SwiftRead/Services/HTMLEntity.swift" "$WORK/"
cp "$ROOT/SwiftRead/Services/"{ReaderPerformanceSettings,ReaderPerformanceStore}.swift "$WORK/"
cp "$ROOT/SwiftRead/Services/BookSource/BookContentKindDetector.swift" "$WORK/"
cp "$ROOT/SwiftRead/Services/BookSource/"{TocPagination,DeviceVisitorIdentity}.swift "$WORK/"
cp "$ROOT/SwiftRead/Services/BookSource/"{BookSourceWeights,BookSourceHealth,BookSourceScheduler,BookSourceHealthProbe}.swift "$WORK/"
cp "$ROOT/SwiftRead/Services/BookSource/"{WebContextRule,WebCookieJar,WebContextCookieStore,WebContextSecurityPolicy,WebContextRuleSurvey,WebBridgeProtocol,WebContextPrelude,WebContextService,WebContextSession,WebContextPool,WebJavaScriptBridge,SourceBrowserSupport}.swift "$WORK/"
cp "$ROOT/SwiftRead/Models/ComicChapterContent.swift" "$WORK/"
cp "$ROOT/SwiftRead/Services/BookSource/"{ComicSourceKind,ComicImageListExtractor,ComicImageRequestPolicy,ComicContentService}.swift "$WORK/"
cp "$ROOT/SwiftRead/Services/BookSource/ComicChapterCache.swift" "$WORK/"
cp "$ROOT/SwiftRead/Services/Cache/CachePolicy.swift" "$WORK/"
cp "$ROOT/tools/source-compat/Harness.swift" "$WORK/"

swiftc -O -o "$WORK/harness" "$WORK"/*.swift
"$WORK/harness" "$@"
