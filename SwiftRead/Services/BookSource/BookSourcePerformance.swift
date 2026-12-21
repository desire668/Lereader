import Foundation
import os
#if canImport(Darwin)
import Darwin
#endif

enum BookSourcePerformanceStage: String, Codable, CaseIterable, Sendable {
    case sourceRequest = "source_request"
    case htmlFetch = "html_fetch"
    case domBuild = "dom_build"
    case ruleEvaluate = "rule_evaluate"
    case javaScript = "javascript"
    case detailModel = "detail_model"
    case tocParse = "toc_parse"
    case tocMerge = "toc_merge"
    case contentExtract = "content_extract"
    case contentClean = "content_clean"
    case textLayout = "text_layout"
    case chapterPreload = "chapter_preload"
}

struct BookSourcePerformanceEvent: Codable, Equatable, Sendable {
    let sourceID: String
    let bookName: String
    let chapterName: String
    let stage: BookSourcePerformanceStage
    let thread: String
    let startedAt: Date
    let endedAt: Date
    let durationMilliseconds: Double
    let inputBytes: Int
    let outputBytes: Int
    let nodeCount: Int
    let memoryBytes: UInt64
    let error: String?
}

struct BookSourcePerformanceToken: Sendable {
    let signpostID: OSSignpostID
    let stage: BookSourcePerformanceStage
    let sourceID: String
    let bookName: String
    let chapterName: String
    let startedAt: Date
    let inputBytes: Int
}

/// 书源链路的统一阶段计时与 os_signpost 出口。
///
/// 事件同时写入 Apple 的 points-of-interest 时间线和内存环形缓冲；
/// 后者让命令行兼容性工具、离线单测能直接断言各阶段确实产生记录。
final class BookSourcePerformanceMonitor: @unchecked Sendable {
    static let shared = BookSourcePerformanceMonitor()

    private let lock = NSLock()
    private let signpostLog = OSLog(subsystem: "com.swiftread.app",
                                    category: .pointsOfInterest)
    private var storage: [BookSourcePerformanceEvent] = []
    private let limit = 600

    func begin(stage: BookSourcePerformanceStage,
               sourceID: String,
               bookName: String = "",
               chapterName: String = "",
               inputBytes: Int = 0) -> BookSourcePerformanceToken {
        let id = OSSignpostID(log: signpostLog)
        os_signpost(.begin, log: signpostLog, name: "BookSourceStage",
                    signpostID: id,
                    "stage=%{public}@ source=%{public}@",
                    stage.rawValue as NSString, sourceID as NSString)
        return BookSourcePerformanceToken(signpostID: id,
                                          stage: stage,
                                          sourceID: sourceID,
                                          bookName: bookName,
                                          chapterName: chapterName,
                                          startedAt: Date(),
                                          inputBytes: inputBytes)
    }

    func end(_ token: BookSourcePerformanceToken,
             outputBytes: Int = 0,
             nodeCount: Int = 0,
             error: Error? = nil) {
        let endedAt = Date()
        os_signpost(.end, log: signpostLog, name: "BookSourceStage",
                    signpostID: token.signpostID,
                    "stage=%{public}@ ms=%{public}d",
                    token.stage.rawValue as NSString,
                    Int32(endedAt.timeIntervalSince(token.startedAt) * 1000))
        let event = BookSourcePerformanceEvent(
            sourceID: token.sourceID,
            bookName: token.bookName,
            chapterName: token.chapterName,
            stage: token.stage,
            thread: Self.threadName(),
            startedAt: token.startedAt,
            endedAt: endedAt,
            durationMilliseconds: endedAt.timeIntervalSince(token.startedAt) * 1000,
            inputBytes: token.inputBytes,
            outputBytes: outputBytes,
            nodeCount: nodeCount,
            memoryBytes: Self.memoryBytes(),
            error: error.map { ($0 as? LocalizedError)?.errorDescription ?? $0.localizedDescription })
        lock.lock()
        storage.append(event)
        if storage.count > limit {
            storage.removeFirst(storage.count - limit)
        }
        lock.unlock()
    }

    func record(stage: BookSourcePerformanceStage,
                sourceID: String,
                bookName: String = "",
                chapterName: String = "",
                startedAt: Date,
                endedAt: Date = Date(),
                inputBytes: Int = 0,
                outputBytes: Int = 0,
                nodeCount: Int = 0,
                error: Error? = nil) {
        let token = BookSourcePerformanceToken(signpostID: OSSignpostID(log: signpostLog),
                                               stage: stage,
                                               sourceID: sourceID,
                                               bookName: bookName,
                                               chapterName: chapterName,
                                               startedAt: startedAt,
                                               inputBytes: inputBytes)
        os_signpost(.event, log: signpostLog, name: "BookSourceStage",
                    "stage=%{public}@ source=%{public}@ ms=%{public}d",
                    stage.rawValue as NSString, sourceID as NSString,
                    Int32(endedAt.timeIntervalSince(startedAt) * 1000))
        let event = BookSourcePerformanceEvent(
            sourceID: token.sourceID,
            bookName: bookName,
            chapterName: chapterName,
            stage: stage,
            thread: Self.threadName(),
            startedAt: startedAt,
            endedAt: endedAt,
            durationMilliseconds: endedAt.timeIntervalSince(startedAt) * 1000,
            inputBytes: inputBytes,
            outputBytes: outputBytes,
            nodeCount: nodeCount,
            memoryBytes: Self.memoryBytes(),
            error: error.map { ($0 as? LocalizedError)?.errorDescription ?? $0.localizedDescription })
        lock.lock()
        storage.append(event)
        if storage.count > limit {
            storage.removeFirst(storage.count - limit)
        }
        lock.unlock()
    }

    func recentEvents(stage: BookSourcePerformanceStage? = nil,
                      sourceID: String? = nil) -> [BookSourcePerformanceEvent] {
        lock.lock()
        defer { lock.unlock() }
        return storage.filter { event in
            (stage == nil || event.stage == stage)
                && (sourceID == nil || event.sourceID == sourceID)
        }
    }

    func reset() {
        lock.lock()
        storage.removeAll()
        lock.unlock()
    }

    private static func threadName() -> String {
        if Thread.isMainThread { return "main" }
        return Thread.current.name ?? "background"
    }

    private static func memoryBytes() -> UInt64 {
        #if canImport(Darwin)
        var info = mach_task_basic_info()
        var count = mach_msg_type_number_t(
            MemoryLayout<mach_task_basic_info>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
            }
        }
        return result == KERN_SUCCESS ? UInt64(info.resident_size) : 0
        #else
        return 0
        #endif
    }
}
