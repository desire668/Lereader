#!/bin/bash
# 离线单元测试：XPath / jsoup / 规则路由 / JSONPath。
# 不访问网络，编译同一套引擎源码后直接跑断言。
set -e

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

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
# M21 书架批量刷新：结果汇总结构（纯数据，不依赖 SwiftData）。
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
cp "$ROOT/tools/source-compat/tests/PurifierTypeStubs.swift" "$WORK/"
cp "$ROOT/SwiftRead/Services/Search/"{SearchScope,ExactMatchPolicy,SearchSourceKind,SearchPriority,SearchHistoryStore,SearchSettingsStore}.swift "$WORK/"
cp "$ROOT/SwiftRead/Views/Search/GlobalSearchViewModel.swift" "$WORK/"
cp "$ROOT/SwiftRead/Services/BookSummaryText.swift" "$WORK/"
cp "$ROOT/SwiftRead/Services/BookDetailInfo.swift" "$WORK/"
# M22 详情页完整目录：目录项身份与状态归因（纯模型，不依赖 SwiftUI）。
cp "$ROOT/SwiftRead/Models/CatalogEntry.swift" "$WORK/"
# 首末章挑选 + TXT 超长章节续段命名（纯 Foundation，可离线断言）。
cp "$ROOT/SwiftRead/TXTParser/"{TXTIndexer,EncodingDetector}.swift "$WORK/"
cp "$ROOT/tools/source-compat/tests/TXTIndexerTestStubs.swift" "$WORK/"
cp "$ROOT/SwiftRead/EPUBParser/HTMLTokenizer.swift" "$WORK/"
cp "$ROOT/SwiftRead/EPUBParser/OPFParser.swift" "$WORK/"
cp "$ROOT/SwiftRead/Services/BookSource/"{LegadoCompat,XPathEngine,JsoupBridge,BookSourceVariableStore,BookSourceRuntime,ContentQuality,HTMLEngine,LegadoRuleEngine,LegadoJavaScriptEngine,LegadoJavaRuntime,BookSourceNetworkSupport,BookSourceNetwork,BookSourceService,BookSourceMaintenance,BookSourceParser,BookSourceStore,BookSourceDiagnosticReport,BookSourceBatchOperations,BookSourceImporter}.swift "$WORK/"
cp "$ROOT/SwiftRead/Services/IncomingFileStager.swift" "$WORK/"
cp "$ROOT/SwiftRead/Services/BookSource/"{BookSourceWeights,BookSourceHealth,BookSourceScheduler,BookSourceHealthProbe}.swift "$WORK/"
cp "$ROOT/SwiftRead/Services/"{BookCoverSupport,BookCoverApplicationService}.swift "$WORK/"
cp "$ROOT/SwiftRead/Services/"{ReaderPerformanceSettings,ReaderPerformanceStore}.swift "$WORK/"
# 书籍删除隔离测试：真实模型 + LibraryStore + 路径安全层，BookFileStore 用测试替身。
cp "$ROOT/SwiftRead/Models/"{Book,ReadingProgress,ReplacementRule,PageContent}.swift "$WORK/"
cp "$ROOT/SwiftRead/Services/"{BookFilePathSafety,LibraryStore}.swift "$WORK/"
cp "$ROOT/SwiftRead/Services/HTMLEntity.swift" "$WORK/"
cp "$ROOT/SwiftRead/Services/BookSource/DeviceVisitorIdentity.swift" "$WORK/"
# 网页上下文（M18-D）：规则识别 / Cookie 策略 / 桥协议 / 页面垫片 / 执行门面（WebKit 部分在 CLI 下不运行，只编译）。
cp "$ROOT/SwiftRead/Services/BookSource/"{WebContextRule,WebCookieJar,WebContextCookieStore,WebContextSecurityPolicy,WebContextRuleSurvey,WebBridgeProtocol,WebContextPrelude,WebContextService,WebContextSession,WebContextPool,WebJavaScriptBridge,SourceBrowserSupport}.swift "$WORK/"
# 漫画源适配：图片正文解析与源类型识别（不依赖 UIKit，可离线编译）。
cp "$ROOT/SwiftRead/Models/ComicChapterContent.swift" "$WORK/"
cp "$ROOT/SwiftRead/Services/BookSource/"{ComicSourceKind,ComicImageListExtractor,ComicImageRequestPolicy,TocPagination}.swift "$WORK/"
cp "$ROOT/SwiftRead/Services/BookSource/ComicContentService.swift" "$WORK/"
# M19 内容类型识别：业务类型模型 / 静态规则识别 / 类型记录存储。
cp "$ROOT/SwiftRead/Models/BookContentKind.swift" "$WORK/"
cp "$ROOT/SwiftRead/Services/BookSource/"{BookContentKindDetector,BookSourceContentKindStore}.swift "$WORK/"
# M20 缓存管理：分类 / 过期策略 / 扫描与清理（纯文件系统，可离线断言）。
cp "$ROOT/SwiftRead/Services/Cache/"{CachePolicy,CacheScanner}.swift "$WORK/"
cp "$ROOT/tools/source-compat/tests/BookFileStoreTestStub.swift" "$WORK/"
cp "$ROOT/tools/source-compat/tests/UnitTests.swift" "$WORK/"

swiftc -Onone -disable-sandbox -o "$WORK/tests" "$WORK"/*.swift
export SWIFTREAD_STATE_DIR="$WORK/state"
SRC_FIXTURES="$ROOT/tools/source-compat/fixtures" "$WORK/tests"
