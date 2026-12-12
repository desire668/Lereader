#if canImport(WebKit)
import Foundation

/// 按书源隔离的网页上下文池。
///
/// 复用与隔离的取舍：
/// - **同书源复用**：连续章节常来自同一页面，复用能省掉一次页面加载；
///   同时正文与预缓存两条链路会排队（`WebContextSession.withExclusive`），
///   不会互相打断对方的脚本。
/// - **跨书源隔离**：不同书源各自持有自己的 WKWebView，页面 DOM、`location`、
///   页面内脚本状态互不可见；书源 A 的页面脚本读不到书源 B 的变量与 Cookie
///   （Cookie 还额外经过 `WebContextCookieStore` 的同源过滤）。
/// - **有界**：同时保留的上下文数量有上限，超出时按「最久未用且空闲」回收；
///   正在执行规则的会被跳过，绝不拆一个正在用的上下文。
///
/// 整个类 `@MainActor`：WKWebView 只能在主线程创建与使用。
@MainActor
final class WebContextPool {
    static let shared = WebContextPool()

    /// 同时保留的上下文上限。正文与预缓存最多并行 2 条，再多就是浪费内存。
    let maxSessions: Int
    /// 空闲多久释放（秒）。
    let idleInterval: TimeInterval

    private var sessions: [String: WebContextSession] = [:]

    init(maxSessions: Int = 2, idleInterval: TimeInterval = 60) {
        self.maxSessions = max(1, maxSessions)
        self.idleInterval = idleInterval
    }

    var sessionCount: Int { sessions.count }

    func sessionKeys() -> [String] {
        sessions.keys.sorted()
    }

    /// 取（或创建）某个书源的上下文。
    func session(for sourceKey: String,
                 policy: WebContextSecurityPolicy = .standard) -> WebContextSession {
        let key = Self.normalizedKey(sourceKey)
        if let existing = sessions[key], !existing.isClosed {
            existing.touch()
            return existing
        }
        sessions.removeValue(forKey: key)
        let created = WebContextSession(sourceKey: key, policy: policy)
        created.onIdleRelease = { [weak self] in
            guard let self else { return }
            let current = self.sessions[key]
            // 只有「同一个实例」才移除：期间可能已经被重建过。
            if current === created {
                self.sessions.removeValue(forKey: key)
            }
        }
        sessions[key] = created
        evictIfNeeded()
        return created
    }

    /// 在某个书源的上下文内独占执行一段工作。
    func withSession<T>(for sourceKey: String,
                        policy: WebContextSecurityPolicy = .standard,
                        _ body: (WebContextSession) async throws -> T) async throws -> T {
        let session = session(for: sourceKey, policy: policy)
        defer { session.scheduleIdleTeardown(after: idleInterval) }
        return try await session.withExclusive { try await body(session) }
    }

    /// 释放某个书源的上下文。
    func release(sourceKey: String) {
        let key = Self.normalizedKey(sourceKey)
        guard let session = sessions.removeValue(forKey: key) else { return }
        session.onIdleRelease = nil
        session.tearDown()
    }

    /// 释放全部上下文（进后台 / 内存告警）。
    func releaseAll() {
        let all = sessions.values
        sessions.removeAll()
        for session in all {
            session.onIdleRelease = nil
            session.tearDown()
        }
    }

    /// 内存告警：只回收空闲上下文，正在执行的保留。
    func handleMemoryPressure() {
        for (key, session) in sessions where session.isIdle {
            sessions.removeValue(forKey: key)
            session.onIdleRelease = nil
            session.tearDown()
        }
    }

    /// 超过上限时，回收「最久未用且空闲」的上下文。
    private func evictIfNeeded() {
        while sessions.count > maxSessions {
            let candidate = sessions
                .filter { $0.value.isIdle }
                .min { $0.value.lastUsedAt < $1.value.lastUsedAt }
            guard let candidate else { return }
            sessions.removeValue(forKey: candidate.key)
            candidate.value.onIdleRelease = nil
            candidate.value.tearDown()
        }
    }

    static func normalizedKey(_ sourceKey: String) -> String {
        let trimmed = sourceKey.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "__anonymous__" : trimmed
    }
}
#endif
