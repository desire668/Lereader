import Foundation
import UIKit
import WebKit

/// 统一缓存管理服务。
///
/// 职责：
/// 1. 提供各分类的真实统计（异步、后台线程）；
/// 2. 执行清理并**同步清理对应内存缓存**，避免「磁盘删了但内存还引用」；
/// 3. 安全清理 WebKit —— 只删可再生成的网页缓存，**保留 Cookie 与登录凭证**；
/// 4. 按策略自动清理过期缓存（启动后 / 回前台，带间隔节流）。
///
/// 为什么放在 `@MainActor`：它要操作 `ComicImageMemoryCache` 等 UI 侧也会读的
/// 单例，并给 `@Published` 的 UI 状态赋值。耗时的磁盘遍历全部通过
/// `CacheScanner` 在 detached 任务里完成，主线程只收结果。
@MainActor
final class CacheService: ObservableObject {
    static let shared = CacheService()

    /// 各分类的最新统计。
    @Published private(set) var usages: [CacheKind: CacheUsage] = [:]
    /// 是否正在统计。
    @Published private(set) var isScanning = false
    /// 是否正在清理。
    @Published private(set) var isCleaning = false
    /// 最近一次自动清理的时间。
    @Published private(set) var lastAutoCleanDate: Date?
    /// 最近一次自动清理释放的字节数。
    @Published private(set) var lastAutoCleanFreed: Int64 = 0

    private let scanner: CacheScanner
    private let defaults: UserDefaults
    private var scanTask: Task<Void, Never>?
    /// 自动清理是否正在进行（防重入）。
    ///
    /// 用 Bool 而不是 Task 句柄：这里只需要「别同时跑两个」，
    /// 不需要取消能力（清理要么很快完成，要么本来就该跑完）。
    private var isAutoCleaning = false

    /// 自动清理最小间隔：避免每次回前台都全量扫描。
    private static let autoCleanInterval: TimeInterval = 6 * 3600

    private enum Key {
        static let lastAutoClean = "cache.lastAutoCleanDate"
    }

    init(scanner: CacheScanner = .live(), defaults: UserDefaults = .standard) {
        self.scanner = scanner
        self.defaults = defaults
        self.lastAutoCleanDate = defaults.object(forKey: Key.lastAutoClean) as? Date
    }

    // MARK: - 统计

    /// 重新统计全部分类。
    ///
    /// 磁盘遍历在后台跑；重复调用会取消上一次未完成的扫描，
    /// 避免用户快速进出设置页时堆积任务。
    func refresh() async {
        isScanning = true
        scanTask?.cancel()
        let scanner = self.scanner
        let task = Task.detached(priority: .utility) { () -> [CacheUsage] in
            scanner.usageAll()
        }
        scanTask = Task { [weak self] in
            let result = await task.value
            guard let self, !Task.isCancelled else { return }
            var map: [CacheKind: CacheUsage] = [:]
            for usage in result { map[usage.kind] = usage }
            self.usages = map
            self.isScanning = false
        }
        await scanTask?.value
    }

    /// 磁盘缓存总大小（= 各分类之和，天然不重复）。
    var totalDiskBytes: Int64 {
        usages.values.reduce(0) { $0 + $1.bytes }
    }

    /// 总文件数。
    var totalFileCount: Int {
        usages.values.reduce(0) { $0 + $1.fileCount }
    }

    /// 过期缓存总大小。
    var totalExpiredBytes: Int64 {
        usages.values.reduce(0) { $0 + $1.expiredBytes }
    }

    /// 过期文件总数。
    var totalExpiredCount: Int {
        usages.values.reduce(0) { $0 + $1.expiredCount }
    }

    func usage(_ kind: CacheKind) -> CacheUsage {
        usages[kind] ?? CacheUsage(kind: kind)
    }

    // MARK: - 清理

    /// 清理单个分类。
    ///
    /// - Parameter onlyExpired: true 只清过期文件。
    /// - Returns: 实际清理报告（真实删除结果）。
    @discardableResult
    func clean(_ kind: CacheKind, onlyExpired: Bool) async -> CacheCleanupReport {
        isCleaning = true
        defer { isCleaning = false }

        // 1) 先取消相关预取 / 停止继续下载，避免「边删边下」。
        await prepareForCleanup(kind)

        // 2) 磁盘清理放后台。
        let scanner = self.scanner
        let limit = onlyExpired ? nil : CachePolicyDefaults.byteLimit(for: kind)
        let protected: Set<String> = onlyExpired ? protectedPaths(for: kind) : []
        let report = await Task.detached(priority: .utility) {
            scanner.clean(kind: kind,
                          onlyExpired: onlyExpired,
                          protectedPaths: protected,
                          byteLimit: limit)
        }.value

        // 3) 同步内存缓存：磁盘删了，内存不能还留着旧图。
        await clearMemoryCache(for: kind)

        // 4) 重新统计，让 UI 显示真实结果。
        await refresh()
        return report
    }

    /// 清理全部可再生成缓存。返回每个分类的报告。
    ///
    /// 不含 WebKit Cookie、书源、书籍原文件、进度、书签、笔记 —— 那些不在
    /// `CacheKind` 里，从类型层面就杜绝了误删。
    func cleanAll() async -> [CacheCleanupReport] {
        var reports: [CacheCleanupReport] = []
        for kind in CacheKind.allCases {
            reports.append(await clean(kind, onlyExpired: false))
        }
        // WebKit 单独处理：只删可再生成的资源缓存。
        await cleanWebResources()
        await refresh()
        return reports
    }

    /// 清理所有分类的过期文件。
    func cleanExpired() async -> [CacheCleanupReport] {
        var reports: [CacheCleanupReport] = []
        for kind in CacheKind.allCases where CachePolicyDefaults.policy(for: kind) != .never {
            reports.append(await clean(kind, onlyExpired: true))
        }
        await refresh()
        return reports
    }

    // MARK: - 自动清理

    /// 按策略自动清理过期缓存。
    ///
    /// 触发时机由调用方决定（启动后 / 回前台），内部再按
    /// `autoCleanInterval` 节流，避免频繁全量扫描。
    /// - Parameter force: true 忽略节流（测试 / 手动触发用）。
    @discardableResult
    func autoCleanIfNeeded(force: Bool = false, now: Date = Date()) async -> Int64 {
        if !force, let last = lastAutoCleanDate,
           now.timeIntervalSince(last) < Self.autoCleanInterval {
            return 0
        }
        guard !isAutoCleaning else { return 0 }
        isAutoCleaning = true
        defer { isAutoCleaning = false }

        var freed: Int64 = 0
        for kind in CacheKind.allCases {
            guard CachePolicyDefaults.policy(for: kind) != .never else { continue }
            let scanner = self.scanner
            // 自动清理同时处理两件事：
            // 1) 删过期文件；
            // 2) 超过容量上限时按 LRU 淘汰（只对配了上限的分类）。
            let limit = CachePolicyDefaults.byteLimit(for: kind)
            let protected = protectedPaths(for: kind)
            let report = await Task.detached(priority: .utility) {
                scanner.clean(kind: kind,
                              onlyExpired: true,
                              protectedPaths: protected,
                              byteLimit: limit)
            }.value
            if report.filesDeleted > 0 {
                await clearMemoryCache(for: kind)
            }
            freed += report.bytesFreed
        }

        lastAutoCleanDate = now
        lastAutoCleanFreed = freed
        defaults.set(now, forKey: Key.lastAutoClean)
        if freed > 0 { await refresh() }
        return freed
    }

    // MARK: - WebKit 安全清理

    /// 只清理**可再生成**的网页缓存，保留 Cookie / localStorage / 登录凭证。
    ///
    /// 为什么不能沿用旧的 `allWebsiteDataTypes()`：M18-D 的书源网页上下文
    /// 依赖 `WKWebsiteDataStore.default()` 里的 Cookie 做登录态同步，
    /// 全量删除会把用户的书源登录凭证一起清掉，之后所有需要登录的书源
    /// 都会静默失败 —— 而且用户完全看不出是「清缓存」导致的。
    ///
    /// 保留的类型：cookie、localStorage、sessionStorage（部分书源把 token
    /// 存在这里）、indexedDB（书源变量可能落在这）。
    /// 清理的类型：磁盘 / 内存缓存、离线 Web 应用缓存。
    func cleanWebResources() async {
        let removable: Set<String> = [
            WKWebsiteDataTypeDiskCache,
            WKWebsiteDataTypeMemoryCache,
            WKWebsiteDataTypeOfflineWebApplicationCache,
        ]
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            WKWebsiteDataStore.default().removeData(ofTypes: removable,
                                                    modifiedSince: .distantPast) {
                continuation.resume()
            }
        }
    }

    /// WebKit 缓存占用（可清理部分）。
    ///
    /// `WKWebsiteDataStore` 不提供同步大小查询，只能异步取记录累加。
    /// 返回 0 表示「无记录」，不是「一定没有占用」—— UI 需如实标注。
    func webCacheBytes() async -> Int64 {
        let types: Set<String> = [
            WKWebsiteDataTypeDiskCache,
            WKWebsiteDataTypeMemoryCache,
            WKWebsiteDataTypeOfflineWebApplicationCache,
        ]
        let records = await withCheckedContinuation { (continuation: CheckedContinuation<[WKWebsiteDataRecord], Never>) in
            WKWebsiteDataStore.default().fetchDataRecords(ofTypes: types) { records in
                continuation.resume(returning: records)
            }
        }
        // WKWebsiteDataRecord 不暴露字节数，只能按记录数给出「有/无」。
        // 这里返回记录数作为可清理条目的信号，大小交给 UI 标注「不可精确统计」。
        return Int64(records.count)
    }

    // MARK: - 内部

    /// 自动清理时需要跳过的文件：小说正文只保护当前阅读的那一章。
    private func protectedPaths(for kind: CacheKind) -> Set<String> {
        switch kind {
        case .remoteChapters:
            return RemoteChapterReadProtection.shared.protectedPaths()
        case .paragraphComments:
            return []
        default:
            return []
        }
    }

    /// 清理前的准备工作：停止相关下载与预取，避免边删边下。
    private func prepareForCleanup(_ kind: CacheKind) async {
        switch kind {
        case .comicPages:
            // 停止漫画预取与进行中的图片请求。
            ComicImageLoader.shared.cancelPrefetch()
            await ComicImageLoader.shared.cancelAll()
        case .remoteChapters:
            // 正文缓存没有常驻下载任务，无需额外处理。
            break
        case .paragraphComments:
            await QidianCommentService.shared.cancelAll()
            await QidianBookMappingService.shared.cancelAll()
            await FanqieBookMappingService.shared.cancelAll()
            await ParagraphCommentCache.shared.removeAllMemory()
            await QidianBookMappingCache.shared.removeAllMemory()
        case .sourceImages:
            break
        default:
            break
        }
    }

    /// 同步清理对应内存缓存。
    private func clearMemoryCache(for kind: CacheKind) async {
        switch kind {
        case .comicPages:
            ComicImageMemoryCache.shared.removeAll()
            ComicChapterCache.shared.removeAllMemory()
        case .sourceImages:
            BookSourceImageLoader.shared.clearMemory()
            CoverImageCache.clear()
        case .urlCache:
            URLCache.shared.removeAllCachedResponses()
        case .paragraphComments:
            await ParagraphCommentCache.shared.removeAllMemory()
            await QidianBookMappingCache.shared.removeAllMemory()
        default:
            break
        }
    }
}
