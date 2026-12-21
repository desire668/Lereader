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
    private(set) var createdSessionCount = 0
    private(set) var releasedSessionCount = 0
    /// 每个书源当前正在执行的工作数。新建会话尚未进入 `withExclusive` 的瞬间也在租约内，
    /// 不允许被容量淘汰误删。
    private var leases: [String: Int] = [:]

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
        InferenceStore.shared.invalidateWebContextSession(sourceKey: key)
        // 先为即将创建的会话腾出空间，再插入。若现有会话都在忙，允许短暂超过上限，
        // 等租约结束后由 `evictIfNeeded` 回收，而不是淘汰刚创建且尚未加锁的新会话。
        evictIfNeeded(reservingNewSession: true)
        let created = WebContextSession(sourceKey: key, policy: policy)
        created.onIdleRelease = { [weak self] in
            guard let self else { return }
            let current = self.sessions[key]
            // 只有「同一个实例」才移除：期间可能已经被重建过。
            if current === created {
                self.sessions.removeValue(forKey: key)
                self.releasedSessionCount += 1
                InferenceStore.shared.invalidateWebContextSession(sourceKey: key)
            }
        }
        sessions[key] = created
        createdSessionCount += 1
        return created
    }

    /// 在某个书源的上下文内独占执行一段工作。
    func withSession<T>(for sourceKey: String,
                        policy: WebContextSecurityPolicy = .standard,
                        _ body: (WebContextSession) async throws -> T) async throws -> T {
        let session = session(for: sourceKey, policy: policy)
        let key = Self.normalizedKey(sourceKey)
        leases[key, default: 0] += 1
        defer {
            let remaining = max(0, (leases[key] ?? 1) - 1)
            if remaining == 0 {
                leases.removeValue(forKey: key)
                session.scheduleIdleTeardown(after: idleInterval)
            } else {
                leases[key] = remaining
            }
            evictIfNeeded()
        }
        return try await session.withExclusive { try await body(session) }
    }

    /// 为内置浏览器保留一个书源会话。
    ///
    /// 浏览器由用户控制，可能长时间停留在验证码或登录页，不能占用规则执行锁；
    /// 但必须持有一份池租约，避免其它书源打开时被容量回收或空闲计时拆掉。
    func acquireBrowserSession(for sourceKey: String,
                               policy: WebContextSecurityPolicy = .standard) -> WebContextSession {
        let session = session(for: sourceKey, policy: policy)
        let key = Self.normalizedKey(sourceKey)
        leases[key, default: 0] += 1
        session.cancelIdleTeardown()
        session.touch()
        return session
    }

    /// 浏览器关闭后释放租约。会话本身仍留在池中，直到正常空闲回收。
    func releaseBrowserSession(for sourceKey: String) {
        let key = Self.normalizedKey(sourceKey)
        let remaining = max(0, (leases[key] ?? 1) - 1)
        if remaining == 0 {
            leases.removeValue(forKey: key)
        } else {
            leases[key] = remaining
        }
        guard remaining == 0, let session = sessions[key] else { return }
        session.scheduleIdleTeardown(after: idleInterval)
        evictIfNeeded()
    }

    /// 释放某个书源的上下文。
    func release(sourceKey: String) {
        let key = Self.normalizedKey(sourceKey)
        guard let session = sessions.removeValue(forKey: key) else { return }
        session.onIdleRelease = nil
        session.tearDown()
        releasedSessionCount += 1
        InferenceStore.shared.invalidateWebContextSession(sourceKey: key)
    }

    /// 释放全部上下文（进后台 / 内存告警）。
    func releaseAll() {
        let all = sessions
        sessions.removeAll()
        for (key, session) in all {
            session.onIdleRelease = nil
            session.tearDown()
            releasedSessionCount += 1
            InferenceStore.shared.invalidateWebContextSession(sourceKey: key)
        }
    }

    /// 回收没有租约的空闲上下文。
    ///
    /// 进后台时使用：正在执行的规则和用户仍打开着的书源浏览器都持有租约，
    /// 不能因为 App 切后台就拆掉验证页面及其隔离数据存储。
    func releaseIdleSessions() {
        let idle = sessions.filter {
            $0.value.isIdle && (leases[$0.key] ?? 0) == 0
        }
        for (key, session) in idle {
            sessions.removeValue(forKey: key)
            session.onIdleRelease = nil
            session.tearDown()
            releasedSessionCount += 1
            InferenceStore.shared.invalidateWebContextSession(sourceKey: key)
        }
    }

    /// 内存告警：只回收空闲上下文，正在执行的保留。
    func handleMemoryPressure() {
        releaseIdleSessions()
    }

    /// 超过上限时，回收「最久未用且空闲」的上下文。
    private func evictIfNeeded(reservingNewSession: Bool = false) {
        let target = reservingNewSession ? maxSessions - 1 : maxSessions
        while sessions.count > target {
            let candidate = sessions
                .filter { $0.value.isIdle && (leases[$0.key] ?? 0) == 0 }
                .min { $0.value.lastUsedAt < $1.value.lastUsedAt }
            guard let candidate else { return }
            sessions.removeValue(forKey: candidate.key)
            candidate.value.onIdleRelease = nil
            candidate.value.tearDown()
            releasedSessionCount += 1
            InferenceStore.shared.invalidateWebContextSession(sourceKey: candidate.key)
        }
    }

    static func normalizedKey(_ sourceKey: String) -> String {
        let trimmed = sourceKey.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "__anonymous__" : trimmed
    }
}
#endif
