import Foundation
import SwiftData
import CryptoKit
import JavaScriptCore
import CoreFoundation

/// 换源提交的假书籍：只实现换源会写的字段，不需要 SwiftData。
final class FakeSwitchBook: RemoteSwitchBook {
    var remoteLinkData: Data?
    var remoteChapterKey: String
    var remoteChapterCount: Int
    var lastReadChapter: Int
    var lastReadCharOffset: Int
    var lastReadPage: Int
    var totalProgress: Double

    init(linkData: Data? = nil, chapterKey: String = "", chapterCount: Int = 0,
         lastReadChapter: Int = 0, offset: Int = 0, page: Int = 0, progress: Double = 0) {
        self.remoteLinkData = linkData
        self.remoteChapterKey = chapterKey
        self.remoteChapterCount = chapterCount
        self.lastReadChapter = lastReadChapter
        self.lastReadCharOffset = offset
        self.lastReadPage = page
        self.totalProgress = progress
    }
}

/// 并发观测：记录同时在跑的搜索数峰值。
actor SearchConcurrencyTracker {
    private var active = 0
    private(set) var peak = 0
    private(set) var calls = 0

    func begin() {
        active += 1
        calls += 1
        peak = max(peak, active)
    }

    func end() { active -= 1 }
}

/// 搜索下发顺序观测：并发位只有一个时，记录的就是真实的发起顺序。
actor SearchCallOrder {
    private(set) var names: [String] = []

    func record(_ name: String) { names.append(name) }
}

final class BookCoverRemovalSpy: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String] = []

    func record(_ name: String) {
        lock.lock()
        storage.append(name)
        lock.unlock()
    }

    var names: [String] {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }
}

final class M25TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: Date

    init(_ date: Date) { storage = date }

    var now: Date {
        get {
            lock.lock()
            defer { lock.unlock() }
            return storage
        }
        set {
            lock.lock()
            storage = newValue
            lock.unlock()
        }
    }

    func advance(_ seconds: TimeInterval) {
        lock.lock()
        storage = storage.addingTimeInterval(seconds)
        lock.unlock()
    }
}

func fileExists(_ url: URL) -> Bool {
    FileManager.default.fileExists(atPath: url.path)
}

func m19Directory(_ tag: String) -> URL {
    FileManager.default.temporaryDirectory
        .appendingPathComponent("bs-m19-\(tag)-\(UUID().uuidString)", isDirectory: true)
}
