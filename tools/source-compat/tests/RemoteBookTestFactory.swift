import Foundation
import SwiftData
import CryptoKit
import JavaScriptCore
import CoreFoundation

func gBook(_ name: String, _ author: String,
           source: BookSource, path: String, chapter: String = "") -> RemoteBook {
    RemoteBook(sourceID: source.id, name: name, author: author, kind: "",
               intro: "", coverURL: "", bookURL: path, lastChapter: chapter)
}

func gHit(_ title: String, _ author: String, source: BookSource,
          path: String = "https://g.example/book/1") -> RemoteSearchHit {
    RemoteSearchHit(book: gBook(title, author, source: source, path: path),
                    sourceID: source.id, sourceURL: source.sourceURL, sourceName: source.name)
}

final class FakeProvider: RemoteChapterProviding, @unchecked Sendable {
    var toc: RemoteBookDetail
    var texts: [String: String]
    var failOnce: Set<String> = []
    var delayNanoseconds: UInt64 = 0
    private let lock = NSLock()
    private var callLog: [RemoteChapter] = []
    private var failed: Set<String> = []

    init(toc: RemoteBookDetail, texts: [String: String]) {
        self.toc = toc
        self.texts = texts
    }

    var calls: [RemoteChapter] {
        lock.lock(); defer { lock.unlock() }
        return callLog
    }

    func tableOfContents(link: RemoteBookLink) async throws -> RemoteBookDetail { toc }

    func chapterText(_ chapter: RemoteChapter, link: RemoteBookLink) async throws -> String {
        lock.lock()
        callLog.append(chapter)
        let shouldFail = failOnce.contains(chapter.id) && !failed.contains(chapter.id)
        if shouldFail { failed.insert(chapter.id) }
        lock.unlock()
        if delayNanoseconds > 0 {
            try? await Task.sleep(nanoseconds: delayNanoseconds)
        }
        if shouldFail { throw URLError(.notConnectedToInternet) }
        return texts[chapter.id] ?? ""
    }
}

/// C3 测试用：构造一条远程搜索结果。
func remoteBook(_ name: String, author: String, source: BookSource,
                       chapter: String = "", suffix: String = "1") -> RemoteBook {
    RemoteBook(sourceID: source.id, name: name, author: author, kind: "",
               intro: "", coverURL: "",
               bookURL: "https://switch.example/\(source.name)/\(suffix)",
               lastChapter: chapter)
}

/// C3 测试用：一套不联网的半屏换源 ViewModel。
@MainActor
func makeSwitchVM(searcher: @escaping MultiSourceSearchEngine.Searcher,
                         toc: @escaping RemoteBookSourceSearchViewModel.TocLoader = { _, _ in [] })
-> RemoteBookSourceSearchViewModel {
    RemoteBookSourceSearchViewModel(
        bookTitle: "斗破苍穹",
        author: "天蚕土豆",
        currentSourceURL: "https://switch-a.example",
        currentSourceName: "书源甲",
        currentLatestChapter: "第1655章 尾声",
        searcher: searcher,
        tocLoader: toc,
        maxConcurrent: { 2 })
}

func gateRun(limit: Int) async -> (peak: Int, completed: Int) {
    let lock = NSLock()
    var active = 0
    var peak = 0
    var waiters: [CheckedContinuation<Void, Never>] = []

    func acquire() async {
        lock.lock()
        if active < limit {
            active += 1
            peak = max(peak, active)
            lock.unlock()
            return
        }
        lock.unlock()
        await withCheckedContinuation { continuation in
            lock.lock()
            if active < limit {
                active += 1
                peak = max(peak, active)
                lock.unlock()
                continuation.resume()
            } else {
                waiters.append(continuation)
                lock.unlock()
            }
        }
    }

    func release() {
        lock.lock()
        if let next = waiters.first {
            waiters.removeFirst()
            lock.unlock()
            next.resume()
            return
        }
        active = max(0, active - 1)
        lock.unlock()
    }

    await withTaskGroup(of: Void.self) { group in
        for _ in 0..<30 {
            group.addTask {
                await acquire()
                try? await Task.sleep(nanoseconds: 20_000_000)
                release()
            }
        }
    }
    return (peak, 30)
}
