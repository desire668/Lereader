import Foundation
import SwiftData
import CryptoKit
import JavaScriptCore
import CoreFoundation

extension UnitTests {
    @MainActor
    static func runDeclarationLayersTests() async {
        print("\n—— 书源声明 / 运行时推断 / 执行上下文分层 ——")

        func dataLayerSource(_ name: String,
                             url: String,
                             searchList: String = "class.search-item",
                             tocList: String = "class.toc-item",
                             contentRule: String = "id.content@text",
                             extra: [String: Any] = [:]) -> BookSource {
            var object: [String: Any] = [
                "bookSourceName": name,
                "bookSourceUrl": url,
                "bookSourceType": 0,
                "ruleSearch": [
                    "bookList": searchList,
                    "name": "@text"
                ],
                "ruleToc": [
                    "chapterList": tocList,
                    "chapterName": "@text",
                    "chapterUrl": "@href"
                ],
                "ruleContent": [
                    "content": contentRule
                ]
            ]
            for (key, value) in extra { object[key] = value }
            let raw = (try? JSONSerialization.data(withJSONObject: object)) ?? Data()
            return BookSource(id: UUID(), name: name, group: "分层测试",
                              sourceURL: url, type: 0, enabled: true,
                              enabledExplore: false, exploreURL: "",
                              searchURL: url + "/search?q={{key}}",
                              header: "", comment: "", weight: 0,
                              lastUpdateTime: 0, importedAt: Date(timeIntervalSince1970: 1_700_000_000),
                              collectionName: nil, rawJSON: raw)
        }

        let dataLayerBase = dataLayerSource(
            "分层测试源",
            url: "https://layers.example",
            extra: ["xExtension": ["retained": true]])
        let originalDataLayerSource = dataLayerBase
        let dataLayerDeclaration = BookSourceDeclaration(dataLayerBase)
        let originalDataLayerRaw = dataLayerBase.rawJSON
        let dataLayerTask = UUID()
        let dataLayerNow = Date(timeIntervalSince1970: 1_700_000_000)
        let dataLayerStore = InferenceStore(defaultLifetime: 60, maxEntries: 128)
        let dataLayerRevision = dataLayerDeclaration.revision.value

        let metadataURL = "HTTPS://LAYERS.EXAMPLE:443/search?q=a#"
        let metadataScope = RuntimeInferenceScope(
            sourceID: dataLayerBase.id,
            declarationRevision: dataLayerRevision,
            stage: .search,
            requestURL: metadataURL,
            requestContextKey: "search:1",
            taskID: dataLayerTask)
        let metadataRecord = RuntimeInferenceRecord(
            scope: metadataScope,
            kind: .ruleFallback,
            value: .object(["family": "ruleSearch",
                            "field": "placeholder",
                            "rule": "class.inferred"]),
            confidence: 0.9,
            producedAt: dataLayerNow,
            dataSource: .ruleFallback,
            invalidation: .standard(validUntil: dataLayerNow.addingTimeInterval(60)))
        dataLayerStore.record(metadataRecord)
        let searchExecutionContext = ExecutionContextResolver.resolve(
            source: dataLayerBase,
            stage: .search,
            request: ExecutionContextResolver.makeRequest(
                url: metadataURL,
                method: "POST",
                body: "q=a",
                contextKey: "search:1",
                taskID: dataLayerTask),
            pageContext: BookSourcePageContextSnapshot(
                pageURL: metadataURL,
                referer: "https://layers.example",
                finalURL: nil,
                sourceScope: dataLayerBase.cookieScope,
                webContextSessionKey: nil),
            parameters: ["page": "1", "key": "a"],
            store: dataLayerStore,
            at: dataLayerNow)

        check("M20-D 原始声明与执行快照相互独立",
              dataLayerBase == originalDataLayerSource ? "same" : "changed",
              "same")
        check("M20-D 原始 JSON 字节保持不变",
              dataLayerDeclaration.rawJSON == originalDataLayerRaw ? "same" : "changed",
              "same")
        check("M20-D 未知扩展字段保留",
              ((dataLayerDeclaration.jsonObject["xExtension"] as? [String: Bool])?["retained"] == true)
                ? "true" : "false",
              "true")
        let hasStableOrigin = dataLayerDeclaration.originIdentifier
            .contains(dataLayerBase.id.uuidString.lowercased())
        let hasStableRevision = dataLayerDeclaration.revision.value.hasPrefix("decl-")
        check("M20-D 声明具有稳定来源与版本标识",
              "\(hasStableOrigin)-\(hasStableRevision)",
              "true-true")
        check("M20-D 推断快照包含来源与置信度",
              "\(searchExecutionContext.inferences.first?.dataSource.rawValue ?? "")-"
                + "\(searchExecutionContext.inferences.first?.confidence ?? -1)",
              "ruleFallback-0.9")
        check("M20-D 推断作用域归一化 URL",
              metadataScope.requestURL,
              "https://layers.example/search?q=a")
        check("M20-D 自动回退只补规则空字段",
              RuleConfigurationResolver.resolve(family: "ruleSearch",
                                                in: searchExecutionContext,
                                                at: dataLayerNow)["placeholder"],
              "class.inferred")
        check("M20-D 自动回退不覆盖声明字段",
              RuleConfigurationResolver.resolve(
                family: "ruleSearch",
                in: ExecutionContextResolver.resolve(
                    source: dataLayerBase,
                    stage: .search,
                    request: ExecutionContextResolver.makeRequest(
                        url: metadataURL,
                        contextKey: "search:1",
                        taskID: UUID()),
                    store: dataLayerStore,
                    at: dataLayerNow),
                at: dataLayerNow)["bookList"],
              "class.search-item")
        let explicitResolution = RuleConfigurationResolver.resolve(
            family: "ruleSearch",
            in: searchExecutionContext,
            userOverrides: ["bookList": "class.user-explicit", "name": ""],
            defaults: ["defaultOnly": "class.default"],
            at: dataLayerNow)
        check("M20-D 用户显式配置优先于原始声明",
              explicitResolution["bookList"],
              "class.user-explicit")
        check("M20-D 空用户配置不覆盖原始声明",
              explicitResolution["name"],
              "@text")
        check("M20-D 通用默认值只补缺失字段",
              explicitResolution["defaultOnly"],
              "class.default")

        let crossStageTask = UUID()
        let crossStageSearchScope = RuntimeInferenceScope(
            sourceID: dataLayerBase.id,
            declarationRevision: dataLayerRevision,
            stage: .search,
            requestURL: "https://layers.example/search?q=cross",
            requestContextKey: "cross-search",
            taskID: crossStageTask)
        dataLayerStore.record(RuntimeInferenceRecord(
            scope: crossStageSearchScope,
            kind: .ruleFallback,
            value: .object(["family": "ruleToc",
                            "field": "chapterList",
                            "rule": "class.search-must-not-touch-toc"]),
            confidence: 1,
            producedAt: dataLayerNow,
            dataSource: .ruleFallback,
            invalidation: .standard(validUntil: dataLayerNow.addingTimeInterval(60))))
        let tocAfterSearch = RuleConfigurationResolver.resolve(
            family: "ruleToc",
            in: ExecutionContextResolver.resolve(
                source: dataLayerBase,
                stage: .toc,
                request: ExecutionContextResolver.makeRequest(
                    url: "https://layers.example/search?q=cross",
                    contextKey: "cross-toc",
                    taskID: crossStageTask),
                store: dataLayerStore,
                at: dataLayerNow),
            at: dataLayerNow)
        check("M20-D 搜索推断不影响目录规则",
              tocAfterSearch["chapterList"],
              "class.toc-item")

        let crossStageTocScope = RuntimeInferenceScope(
            sourceID: dataLayerBase.id,
            declarationRevision: dataLayerRevision,
            stage: .toc,
            requestURL: "https://layers.example/book/1",
            requestContextKey: "cross-toc",
            taskID: crossStageTask)
        dataLayerStore.record(RuntimeInferenceRecord(
            scope: crossStageTocScope,
            kind: .ruleFallback,
            value: .object(["family": "ruleContent",
                            "field": "content",
                            "rule": "id.toc-must-not-touch-content"]),
            confidence: 1,
            producedAt: dataLayerNow,
            dataSource: .ruleFallback,
            invalidation: .standard(validUntil: dataLayerNow.addingTimeInterval(60))))
        let contentAfterToc = RuleConfigurationResolver.resolve(
            family: "ruleContent",
            in: ExecutionContextResolver.resolve(
                source: dataLayerBase,
                stage: .content,
                request: ExecutionContextResolver.makeRequest(
                    url: "https://layers.example/book/1",
                    contextKey: "cross-content",
                    taskID: crossStageTask),
                store: dataLayerStore,
                at: dataLayerNow),
            at: dataLayerNow)
        check("M20-D 目录推断不影响正文规则",
              contentAfterToc["content"],
              "id.content@text")

        let expiryTask = UUID()
        let expiryScope = RuntimeInferenceScope(
            sourceID: dataLayerBase.id,
            declarationRevision: dataLayerRevision,
            stage: .search,
            requestURL: "https://layers.example/search?q=expiry",
            requestContextKey: "expiry",
            taskID: expiryTask)
        let expiryRecord = RuntimeInferenceRecord(
            scope: expiryScope,
            kind: .ruleFallback,
            value: .object(["family": "ruleSearch",
                            "field": "expiringField",
                            "rule": "class.expires"]),
            confidence: 0.9,
            producedAt: dataLayerNow,
            dataSource: .ruleFallback,
            invalidation: .standard(validUntil: dataLayerNow.addingTimeInterval(5)))
        dataLayerStore.record(expiryRecord)
        let beforeExpiry = RuleConfigurationResolver.resolve(
            family: "ruleSearch",
            in: ExecutionContextResolver.resolve(
                source: dataLayerBase,
                stage: .search,
                request: ExecutionContextResolver.makeRequest(
                    url: expiryScope.requestURL,
                    contextKey: "expiry",
                    taskID: expiryTask),
                store: dataLayerStore,
                at: dataLayerNow.addingTimeInterval(4)),
            at: dataLayerNow.addingTimeInterval(4))
        let afterExpiry = RuleConfigurationResolver.resolve(
            family: "ruleSearch",
            in: ExecutionContextResolver.resolve(
                source: dataLayerBase,
                stage: .search,
                request: ExecutionContextResolver.makeRequest(
                    url: expiryScope.requestURL,
                    contextKey: "expiry",
                    taskID: expiryTask),
                store: dataLayerStore,
                at: dataLayerNow.addingTimeInterval(5)),
            at: dataLayerNow.addingTimeInterval(5))
        check("M20-D 有效期内使用推断",
              beforeExpiry["expiringField"],
              "class.expires")
        check("M20-D 过期推断不再生效",
              afterExpiry["expiringField"],
              "")

        let editedSource = dataLayerSource(
            "分层测试源",
            url: "https://layers.example",
            searchList: "class.search-after-edit",
            extra: ["xExtension": ["retained": true]])
        var edited = editedSource
        edited.id = dataLayerBase.id
        var editedObject = edited.jsonObject
        editedObject["bookSourceComment"] = "用户重新编辑规则"
        edited.rawJSON = (try? JSONSerialization.data(withJSONObject: editedObject)) ?? Data()
        let editedDeclaration = BookSourceDeclaration(edited)
        let revisionTask = UUID()
        dataLayerStore.record(RuntimeInferenceRecord(
            scope: RuntimeInferenceScope(
                sourceID: dataLayerBase.id,
                declarationRevision: dataLayerRevision,
                stage: .search,
                requestURL: "https://layers.example/search?q=revision",
                requestContextKey: "revision",
                taskID: revisionTask),
            kind: .ruleFallback,
            value: .object(["family": "ruleSearch",
                            "field": "editedFallback",
                            "rule": "class.old-inference"]),
            confidence: 1,
            producedAt: dataLayerNow,
            dataSource: .ruleFallback,
            invalidation: .standard(validUntil: dataLayerNow.addingTimeInterval(600))))
        let revisionContext = ExecutionContextResolver.resolve(
            source: edited,
            stage: .search,
            request: ExecutionContextResolver.makeRequest(
                url: "https://layers.example/search?q=revision",
                contextKey: "revision",
                taskID: revisionTask),
            store: dataLayerStore,
            at: dataLayerNow.addingTimeInterval(1))
        check("M20-D 编辑后声明修订号变化",
              editedDeclaration.revision.value == dataLayerRevision ? "same" : "changed",
              "changed")
        let editedFallbackAfterEdit = RuleConfigurationResolver.resolve(
            family: "ruleSearch",
            in: revisionContext,
            at: dataLayerNow.addingTimeInterval(1))["editedFallback"]
        check("M20-D 编辑后旧推断不生效",
              "\(editedFallbackAfterEdit)-"
                + "\(revisionContext.inferences.count)",
              "-0")

        let analyzerTask = UUID()
        let analyzerScope = RuntimeInferenceScope(
            sourceID: dataLayerBase.id,
            declarationRevision: dataLayerRevision,
            stage: .search,
            requestURL: "https://layers.example/api/list",
            requestContextKey: "analyzer",
            taskID: analyzerTask)
        let analyzerJSON = Data(#"{"data":{"books":[{"name":"甲"}]}}"#.utf8)
        let analyzerRecords = BookSourceResponseInferenceAnalyzer.inspect(
            scope: analyzerScope,
            input: BookSourceResponseInferenceInput(
                data: analyzerJSON,
                text: String(decoding: analyzerJSON, as: UTF8.self),
                headers: ["Content-Type": "application/json; charset=utf-8"],
                finalURL: "HTTPS://LAYERS.EXAMPLE:443/api/list#",
                requestMethod: "post",
                requestedCharset: nil,
                cookieScope: dataLayerBase.cookieScope),
            producedAt: dataLayerNow,
            lifetime: 60)
        func analyzerValue(_ kind: RuntimeInferenceKind) -> String {
            analyzerRecords.first { $0.kind == kind }?.value.textValue ?? ""
        }
        check("M20-D 响应 MIME 来自响应头",
              analyzerValue(.responseMIME),
              "application/json")
        check("M20-D 响应内容检测为 JSON",
              analyzerValue(.responseContentKind),
              "json")
        check("M20-D 响应字符集来自 Content-Type",
              analyzerValue(.responseCharset),
              "utf-8")
        check("M20-D JSON 结构特征独立保存",
              analyzerRecords.first { $0.kind == .jsonStructure }?
                .value.objectValue?["root"] ?? "",
              "object")
        check("M20-D 归一化 URL 是观测结果",
              analyzerValue(.normalizedURL),
              "https://layers.example/api/list")
        check("M20-D 实际请求方式独立记录",
              analyzerValue(.requestMethod),
              "POST")
        check("M20-D Cookie 状态仅保存隔离作用域",
              analyzerRecords.first { $0.kind == .cookieState }?
                .value.objectValue?["scope"] ?? "",
              dataLayerBase.cookieScope)
        check("M20-D 推断带失效条件",
              "\(analyzerRecords.first?.invalidation.conditions.contains(.declarationRevisionChanged) ?? false)-"
                + "\(analyzerRecords.first?.invalidation.conditions.contains(.timeToLive) ?? false)",
              "true-true")

        let concurrentStore = InferenceStore(defaultLifetime: 600, maxEntries: 512)
        let concurrentA = dataLayerSource("并发甲", url: "https://concurrent-a.example")
        let concurrentB = dataLayerSource("并发乙", url: "https://concurrent-b.example")
        let concurrentRevisionA = BookSourceDeclaration(concurrentA).revision.value
        let concurrentRevisionB = BookSourceDeclaration(concurrentB).revision.value
        let concurrentTask = UUID()
        await withTaskGroup(of: Void.self) { group in
            for index in 0..<60 {
                group.addTask {
                    for (source, revision, label) in [
                        (concurrentA, concurrentRevisionA, "A"),
                        (concurrentB, concurrentRevisionB, "B")
                    ] {
                        let scope = RuntimeInferenceScope(
                            sourceID: source.id,
                            declarationRevision: revision,
                            stage: .search,
                            requestURL: "https://shared.example/request",
                            requestContextKey: "job:\(index)",
                            taskID: concurrentTask)
                        concurrentStore.record(RuntimeInferenceRecord(
                            scope: scope,
                            kind: .responseMIME,
                            value: .text("\(label)-\(index)"),
                            confidence: 1,
                            producedAt: dataLayerNow,
                            dataSource: .responseHeader,
                            invalidation: .standard(
                                validUntil: dataLayerNow.addingTimeInterval(600))))
                    }
                }
            }
            await group.waitForAll()
        }
        var concurrentIsolated = true
        for index in 0..<60 {
            let scopeA = RuntimeInferenceScope(
                sourceID: concurrentA.id,
                declarationRevision: concurrentRevisionA,
                stage: .search,
                requestURL: "https://shared.example/request",
                requestContextKey: "job:\(index)",
                taskID: concurrentTask)
            let scopeB = RuntimeInferenceScope(
                sourceID: concurrentB.id,
                declarationRevision: concurrentRevisionB,
                stage: .search,
                requestURL: "https://shared.example/request",
                requestContextKey: "job:\(index)",
                taskID: concurrentTask)
            if concurrentStore.latest(kind: .responseMIME, for: scopeA, at: dataLayerNow)?
                .value.textValue != "A-\(index)"
                || concurrentStore.latest(kind: .responseMIME, for: scopeB, at: dataLayerNow)?
                .value.textValue != "B-\(index)" {
                concurrentIsolated = false
                break
            }
        }
        check("M20-D 两个书源并发请求互不污染",
              concurrentIsolated ? "isolated" : "mixed",
              "isolated")

        let chaptersSource = dataLayerSource("分页隔离", url: "https://chapters.example")
        let chaptersRevision = BookSourceDeclaration(chaptersSource).revision.value
        let paginationStore = InferenceStore(defaultLifetime: 600, maxEntries: 128)
        let chapterTaskA = UUID()
        let chapterTaskB = UUID()
        let chapterScopeA = RuntimeInferenceScope(
            sourceID: chaptersSource.id,
            declarationRevision: chaptersRevision,
            stage: .content,
            requestURL: "https://chapters.example/api/chapter",
            requestContextKey: "chapter:101",
            taskID: chapterTaskA)
        let chapterScopeB = RuntimeInferenceScope(
            sourceID: chaptersSource.id,
            declarationRevision: chaptersRevision,
            stage: .content,
            requestURL: "https://chapters.example/api/chapter",
            requestContextKey: "chapter:102",
            taskID: chapterTaskB)
        paginationStore.record(BookSourceResponseInferenceAnalyzer.dynamicPaginationRecord(
            scope: chapterScopeA,
            urls: ["/api/chapter?chapter=101&page=2",
                   "/api/chapter?chapter=101&page=3"],
            producedAt: dataLayerNow,
            lifetime: 600))
        paginationStore.record(BookSourceResponseInferenceAnalyzer.dynamicPaginationRecord(
            scope: chapterScopeB,
            urls: ["/api/chapter?chapter=102&page=2"],
            producedAt: dataLayerNow,
            lifetime: 600))
        let paginationA = paginationStore.latest(kind: .dynamicPaginationURLs,
                                                for: chapterScopeA,
                                                at: dataLayerNow)?
            .value.listValue ?? []
        let paginationB = paginationStore.latest(kind: .dynamicPaginationURLs,
                                                for: chapterScopeB,
                                                at: dataLayerNow)?
            .value.listValue ?? []
        let paginationOnlyA = paginationA.allSatisfy { $0.contains("chapter=101") }
        let paginationOnlyB = paginationB.allSatisfy { $0.contains("chapter=102") }
        check("M20-D 不同章节分页状态隔离",
              "\(paginationA.count)-\(paginationB.count)-"
                + "\(paginationOnlyA)-\(paginationOnlyB)",
              "2-1-true-true")

        let snapshotA = ExecutionContextResolver.resolve(
            source: chaptersSource,
            stage: .content,
            request: ExecutionContextResolver.makeRequest(
                url: "https://chapters.example/chapter/101",
                contextKey: "chapter:101",
                taskID: chapterTaskA),
            parameters: ["chapter": "101"],
            store: paginationStore,
            at: dataLayerNow)
        let snapshotB = ExecutionContextResolver.resolve(
            source: chaptersSource,
            stage: .content,
            request: ExecutionContextResolver.makeRequest(
                url: "https://chapters.example/chapter/102",
                contextKey: "chapter:102",
                taskID: chapterTaskB),
            parameters: ["chapter": "102"],
            store: paginationStore,
            at: dataLayerNow)
        check("M20-D 每次请求执行快照身份唯一",
              snapshotA.id == snapshotB.id ? "same" : "unique",
              "unique")
        let snapshotChapterA = snapshotA.parameters["chapter"] ?? ""
        let snapshotChapterB = snapshotB.parameters["chapter"] ?? ""
        check("M20-D 请求参数随快照隔离",
              "\(snapshotChapterA)-\(snapshotChapterB)",
              "101-102")

        let exported = (try? BookSourceMaintenance.exportData(sources: [dataLayerBase])) ?? Data()
        let exportedObjects = ((try? JSONSerialization.jsonObject(with: exported)) as? [[String: Any]]) ?? []
        let exportedObject = exportedObjects.first ?? [:]
        let exportedRules = exportedObject["ruleToc"] as? [String: Any] ?? [:]
        let exportedExtension = exportedObject["xExtension"] as? [String: Bool] ?? [:]
        check("M20-D 导出保留未知扩展字段",
              exportedExtension["retained"] == true ? "true" : "false",
              "true")
        check("M20-D 导出保留原始目录规则",
              exportedRules["chapterList"] as? String ?? "",
              "class.toc-item")
        let reimported = (try? BookSourceParser.parse(data: exported, origin: "m20-data-layer.json"))?
            .sources.first
        let reimportedObject = reimported.flatMap {
            (try? JSONSerialization.jsonObject(with: $0.rawJSON)) as? [String: Any]
        } ?? [:]
        let reimportedToc = reimportedObject["ruleToc"] as? [String: Any] ?? [:]
        check("M20-D 导出后重新解析规则一致",
              reimportedToc["chapterList"] as? String ?? "",
              "class.toc-item")

        let webRule = WebContextRule.parse("@webjs:return document.title")
        let webContext = WebContextRunContext(
            pageURL: "https://layers.example/book/1",
            referer: "https://layers.example",
            source: dataLayerBase,
            stage: .bookInfo,
            taskID: UUID(),
            requestContextKey: "web:book")
        check("M20-D WebContext 规则解析不受分层影响",
              webRule?.body ?? "",
              "return document.title")
        check("M20-D WebContext 仍按书源隔离作用域",
              "\(webContext.source?.cookieScope ?? "")-"
                + "\(webContext.stage.rawValue)-"
                + "\(webContext.requestContextKey)",
              "https://layers.example-bookInfo-web:book")
        check("M20-D WebContext 页面归一化保持不变",
              WebContextPage.normalize("https://layers.example/book/1#top")?.absoluteString ?? "",
              "https://layers.example/book/1")

        let comicSource = dataLayerSource(
            "离线漫画源",
            url: "https://comic-layer.example",
            contentRule: "class.page img@src")
        let comicRuleContext = ExecutionContextResolver.resolve(
            source: comicSource,
            stage: .comicContent,
            request: ExecutionContextResolver.makeRequest(
                url: "https://comic-layer.example/chapter/1",
                contextKey: "comic:1",
                taskID: UUID()),
            store: InferenceStore(defaultLifetime: 60, maxEntries: 32),
            at: dataLayerNow)
        let comicContentRule = RuleConfigurationResolver.resolve(
            family: "ruleContent",
            in: comicRuleContext,
            at: dataLayerNow)["content"]
        let comicImages = ComicImageListExtractor.imageReferences(
            fromRaw: "<div class=\"page\"><img src=\"/1.jpg\"><img src=\"/2.jpg\"></div>",
            baseURL: "https://comic-layer.example/chapter/1")
        check("M20-D 漫画正文规则保持原始声明",
              comicContentRule,
              "class.page img@src")
        check("M20-D 漫画图片解析链路保持可用",
              "\(comicImages.count)-\(comicImages.last?.url ?? "")",
              "2-https://comic-layer.example/2.jpg")
        let remoteBook = RemoteBook(sourceID: comicSource.id,
                                    name: "远程书",
                                    author: "作者",
                                    kind: "漫画",
                                    intro: "",
                                    coverURL: "",
                                    bookURL: "https://comic-layer.example/book/1",
                                    lastChapter: "")
        check("M20-D 远程书籍模型保持关联",
              "\(remoteBook.sourceID == comicSource.id)-\(remoteBook.bookURL)",
              "true-https://comic-layer.example/book/1")

        dataLayerStore.removeAll()
        concurrentStore.removeAll()
        paginationStore.removeAll()
    }
}
