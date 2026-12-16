#if canImport(WebKit)
import Foundation
import WebKit

/// 页面 → 原生 的消息桥（`java.ajaxAsync` / `java.getAsync` / `java.postAsync`）。
///
/// 为什么不是同步桥：`WKScriptMessageHandler` 只能异步回复，页面侧的
/// `postMessage` 返回的是 Promise。因此：
/// - 异步脚本用 `await java.ajaxAsync(...)`，由本桥直接回值；
/// - 同步脚本由 `WebReplayPlanner` 做「记录 → 原生预取 → 重跑」，
///   不依赖本桥（详见 `WebContextPrelude` 注释）。
///
/// 每个调用必须**恰好回复一次**：页面 Promise 只有收到回复才会 settle，
/// 漏回会让整条规则卡到超时；重复回会让 WebKit 抛异常。
/// 超时与真实回调会竞争，由 `WebPendingBridgeCalls` 去重。
final class WebJavaScriptBridge: NSObject, WKScriptMessageHandlerWithReply {
    static let handlerName = WebBridgeProtocol.handlerName

    /// 实际执行请求（由 `WebContextService` 注入：复用书源 header / charset / Cookie）。
    var perform: (@Sendable (WebBridgeRequest) async -> WebBridgeResponse)?

    private let pending = WebPendingBridgeCalls()
    private let taskLock = NSLock()
    private var performTasks: [String: WebBridgeTaskSlot] = [:]

    /// 未完成的调用数（诊断 / 测试用）。
    var pendingCount: Int { pending.pendingCount }
    var completedCount: Int { pending.completedCount }
    var timeoutCount: Int { pending.timeoutCount }

    func userContentController(_ userContentController: WKUserContentController,
                               didReceive message: WKScriptMessage,
                               replyHandler: @escaping (Any?, String?) -> Void) {
        guard let request = WebBridgeProtocol.decodeRequest(message.body),
              let perform else {
            replyHandler(nil, "无法识别的网页请求")
            return
        }
        let id = UUID().uuidString
        let deadline = WebBridgeDeadline(startedAt: Date(),
                                         timeout: WebBridgeProtocol.callTimeout)
        let registered = pending.register(id: id, deadline: deadline) { response in
            replyHandler(WebBridgeProtocol.encode(response: response), nil)
        }
        guard registered else {
            replyHandler(nil, "网页请求重复")
            return
        }
        let timeoutTask = Task {
            try? await Task.sleep(nanoseconds: UInt64(WebBridgeProtocol.callTimeout * 1_000_000_000))
            guard !Task.isCancelled else { return }
            if self.pending.finish(id: id, response: .timeout) {
                self.cancelTask(id: id)
            }
        }
        let slot = WebBridgeTaskSlot()
        taskLock.lock()
        performTasks[id] = slot
        taskLock.unlock()
        let work = Task {
            let response = await perform(request)
            timeoutTask.cancel()
            _ = self.pending.finish(id: id, response: response)
            self.removeTask(id: id)
            slot.finish()
        }
        slot.set(work)
    }

    private func cancelTask(id: String) {
        taskLock.lock()
        let slot = performTasks.removeValue(forKey: id)
        taskLock.unlock()
        slot?.cancel()
    }

    private func removeTask(id: String) {
        taskLock.lock()
        performTasks.removeValue(forKey: id)
        taskLock.unlock()
    }
}

private final class WebBridgeTaskSlot: @unchecked Sendable {
    private let lock = NSLock()
    private var task: Task<Void, Never>?
    private var finished = false

    func set(_ task: Task<Void, Never>) {
        lock.lock()
        if finished {
            lock.unlock()
            task.cancel()
            return
        }
        self.task = task
        lock.unlock()
    }

    func cancel() {
        lock.lock()
        let task = task
        self.task = nil
        lock.unlock()
        task?.cancel()
    }

    func finish() {
        lock.lock()
        finished = true
        task = nil
        lock.unlock()
    }
}
#endif
