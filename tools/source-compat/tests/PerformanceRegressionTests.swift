import Foundation
import SwiftData
import CryptoKit
import JavaScriptCore
import CoreFoundation

extension UnitTests {
    static func runPerformanceRegressionTests() async {
        print("性能与 JSContext 回归")
        let sourceURL = "https://perf.example"
        let jsLib = "function kbNovel(x) { return '<p>' + x + '</p>'; }"
        let raw = try! JSONSerialization.data(withJSONObject: ["jsLib": jsLib])
        let source = BookSource(id: UUID(), name: "性能源", group: "", sourceURL: sourceURL,
                                type: 0, enabled: true, enabledExplore: false,
                                exploreURL: "", searchURL: "", header: "", comment: "",
                                weight: 0, lastUpdateTime: 0, importedAt: Date(),
                                collectionName: nil, rawJSON: raw)
        let bookURL = "https://perf.example/book/1"
        let context = LegadoRuleContext(source: source, baseURL: URL(string: bookURL),
                                        book: ["name": "性能书", "bookUrl": bookURL,
                                               "origin": bookURL],
                                        chapter: ["title": "第一章"])

        let batch = LegadoJavaScriptEngine.shared.evaluateBatch(
            "var out = result + (globalThis.__srBatchLeak || ''); globalThis.__srBatchLeak = 1; out;",
            inputs: [(result: "A", object: nil), (result: "B", object: nil)],
            context: context)
        check("批量 JS 逐项执行且清理新增全局变量",
              batch.map { $0.first ?? "" }.joined(separator: "|"),
              "A|B")

        let jsonText = "{\"data\":{\"content\":\"正文内容\"}}"
        let json = try! JSONSerialization.jsonObject(with: Data(jsonText.utf8))
        let content = BookSourceService.shared.extractContentText(
            "$.data.content@js:kbNovel(result)",
            document: HTMLDocument.parse(jsonText),
            rawText: jsonText,
            json: json,
            context: context)
        check("JSONPath 后的 @js 正文规则继续执行", content, "正文内容")

        let store = BookSourceVariableStore.shared
        store.setScopedVariable("book-42", key: "sid", for: sourceURL, bookKey: bookURL)
        let expanded = LegadoRuleEngine.expandTemplates(
            "sid={{book.sid}}", item: nil, document: nil, context: context) ?? ""
        let jsBook = LegadoJavaScriptEngine.shared
            .evaluate("book.sid", result: "", context: context).first ?? ""
        check("目录 @put 变量可供模板直读", expanded, "sid=book-42")
        check("目录 @put 变量可供 JS book 对象读取", jsBook, "book-42")
        store.removeScopedVariable("sid", for: sourceURL, bookKey: bookURL)

        let monitor = BookSourcePerformanceMonitor.shared
        monitor.reset()
        let token = monitor.begin(stage: .chapterPreload, sourceID: source.id.uuidString,
                                  bookName: "性能书", chapterName: "第一章", inputBytes: 10)
        usleep(1_000)
        monitor.end(token, outputBytes: 20, nodeCount: 1)
        let event = monitor.recentEvents(stage: .chapterPreload,
                                         sourceID: source.id.uuidString).last
        check("统一性能事件记录阶段与字节数",
              "\(event?.inputBytes ?? -1)-\(event?.outputBytes ?? -1)-\(event?.nodeCount ?? -1)",
              "10-20-1")

        await MainActor.run {
            let pool = WebContextPool(maxSessions: 2)
            _ = pool.session(for: "pool-a")
            _ = pool.session(for: "pool-b")
            pool.release(sourceKey: "pool-a")
            check("WebContext 创建计数", "\(pool.createdSessionCount)", "2")
            check("WebContext 释放计数", "\(pool.releasedSessionCount)", "1")
            pool.releaseAll()
            check("WebContext 全部释放计数", "\(pool.releasedSessionCount)", "2")
        }
    }
}
