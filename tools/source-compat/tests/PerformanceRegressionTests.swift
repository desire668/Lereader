import Foundation
import SwiftData
import CryptoKit
import JavaScriptCore
import CoreFoundation

private final class CancellationProbeProvider: RemoteChapterProviding, @unchecked Sendable {
    private let lock = NSLock()
    private var startedCount = 0
    private var cancelledCount = 0

    var started: Int {
        lock.lock(); defer { lock.unlock() }
        return startedCount
    }

    var cancelled: Int {
        lock.lock(); defer { lock.unlock() }
        return cancelledCount
    }

    func tableOfContents(link: RemoteBookLink) async throws -> RemoteBookDetail {
        RemoteBookDetail(name: "", author: "", kind: "", intro: "", coverURL: "",
                         lastChapter: "", chapters: [])
    }

    func chapterText(_ chapter: RemoteChapter, link: RemoteBookLink) async throws -> String {
        lock.lock()
        startedCount += 1
        lock.unlock()
        do {
            try await Task.sleep(nanoseconds: 2_000_000_000)
            return String(repeating: "正文", count: 200)
        } catch {
            lock.lock()
            cancelledCount += 1
            lock.unlock()
            throw error
        }
    }
}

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

        let paraText = #"{"body":{"content":"<p>第一段</p><p>第二段</p>"}}"#
        let paraJSON = try! JSONSerialization.jsonObject(with: Data(paraText.utf8))
        let paraContent = BookSourceService.shared.extractContentText(
            #"$.body.content<js>var re=/<p\b[^>]*>([\s\S]*?)<\/p>/gi,m,out=[];while((m=re.exec(String(result||"")))!==null){out.push(m[1]);}out.join("\n");</js>"#,
            document: HTMLDocument.parse(paraText),
            rawText: paraText,
            json: paraJSON,
            context: context)
        check("JSONPath 后接 <js> 正文规则", paraContent, "第一段\n第二段")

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

        let cancellationProvider = CancellationProbeProvider()
        let cancellationDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("remote-cancel-\(UUID().uuidString)", isDirectory: true)
        let cancellationCache = RemoteChapterCache(provider: cancellationProvider,
                                                   directory: cancellationDirectory)
        let cancellationChapter = RemoteChapter(name: "取消测试",
                                                url: "https://perf.example/read/cancel")
        let cancellationLink = RemoteBookLink(sourceID: UUID(),
                                              sourceURL: "https://perf.example",
                                              sourceName: "性能源",
                                              bookURL: "https://perf.example/book/cancel",
                                              bookName: "性能书")
        let firstWaiter = Task {
            try await cancellationCache.text(for: cancellationChapter, link: cancellationLink)
        }
        let secondWaiter = Task {
            try await cancellationCache.text(for: cancellationChapter, link: cancellationLink)
        }
        for _ in 0..<100 where cancellationProvider.started == 0 {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        try? await Task.sleep(nanoseconds: 50_000_000)
        firstWaiter.cancel()
        try? await Task.sleep(nanoseconds: 100_000_000)
        check("取消一个等待者不会中止其他等待者", "\(cancellationProvider.cancelled)", "0")
        secondWaiter.cancel()
        _ = await firstWaiter.result
        _ = await secondWaiter.result
        try? await Task.sleep(nanoseconds: 100_000_000)
        check("最后一个等待者取消会中止底层正文请求",
              "\(cancellationProvider.cancelled)", "1")
    }
}
