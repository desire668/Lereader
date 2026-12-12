import Foundation

/// 阅读器高级设置的存储层。
///
/// `ReaderPerformanceSettings` 是纯值模型；这里负责 UserDefaults 读写、
/// 旧版 `BookSourceRuntime` 三键的升级兼容（缺键回退旧值）与范围钳制。
/// 各业务模块只从 `BookSourceRuntime` 读取拆分后的参数，保证设置页显示值与运行值一致。
final class ReaderPerformanceStore {
    static let shared = ReaderPerformanceStore()

    private let defaults: UserDefaults

    private enum Key {
        // 新键
        static let searchConcurrency = "reader.perf.searchConcurrency"
        static let searchTimeout = "reader.perf.searchTimeout"
        static let catalogConcurrency = "reader.perf.catalogConcurrency"
        static let catalogTimeout = "reader.perf.catalogTimeout"
        static let contentConcurrency = "reader.perf.contentConcurrency"
        static let contentTimeout = "reader.perf.contentTimeout"
        static let preloadEnabled = "reader.perf.preloadEnabled"
        static let preloadCount = "reader.perf.preloadCount"
        static let preloadConcurrency = "reader.perf.preloadConcurrency"
        static let comicPrefetchCount = "reader.perf.comicPrefetchCount"
        static let comicPrefetchNextChapter = "reader.perf.comicPrefetchNextChapter"
        // 旧版 BookSourceRuntime 的键：未设置新键时作为回退，升级不丢用户配置。
        static let legacyThreads = "booksource.runtime.threads"
        static let legacyTimeout = "booksource.runtime.timeout"
        static let legacyPreload = "booksource.runtime.preload"
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        // 新键从未写入时，从旧键迁移一次；两边都没有才落默认值。
        //
        // 注意判断顺序：必须先跑迁移、再 registerDefaults——registerDefaults 是
        // 进程级全局注册表，注册后 object(forKey:) 永远非 nil，迁移分支会被永久跳过。
        if defaults.object(forKey: Key.searchConcurrency) == nil {
            let legacy = defaults.integer(forKey: Key.legacyThreads)
            defaults.set(legacy > 0 ? min(20, legacy) : ReaderPerformanceSettings.default.searchConcurrency,
                         forKey: Key.searchConcurrency)
        }
        if defaults.object(forKey: Key.searchTimeout) == nil {
            let legacy = defaults.integer(forKey: Key.legacyTimeout)
            defaults.set(legacy > 0 ? legacy : ReaderPerformanceSettings.default.searchTimeout,
                         forKey: Key.searchTimeout)
        }
        if defaults.object(forKey: Key.contentTimeout) == nil {
            let legacy = defaults.integer(forKey: Key.legacyTimeout)
            defaults.set(legacy > 0 ? min(120, max(legacy, ReaderPerformanceSettings.default.contentTimeout)) : ReaderPerformanceSettings.default.contentTimeout,
                         forKey: Key.contentTimeout)
        }
        if defaults.object(forKey: Key.preloadCount) == nil {
            let legacy = defaults.integer(forKey: Key.legacyPreload)
            defaults.set(legacy > 0 ? min(10, legacy) : ReaderPerformanceSettings.default.preloadCount,
                         forKey: Key.preloadCount)
        }
        // 剩余键（目录并发/超时、预缓存开关与并发）没有旧版本对应物，直接注册默认值。
        defaults.register(defaults: [
            Key.catalogConcurrency: ReaderPerformanceSettings.default.catalogConcurrency,
            Key.catalogTimeout: ReaderPerformanceSettings.default.catalogTimeout,
            Key.preloadEnabled: ReaderPerformanceSettings.default.preloadEnabled,
            Key.preloadConcurrency: ReaderPerformanceSettings.default.preloadConcurrency,
        ])
    }

    // MARK: - 读写

    var settings: ReaderPerformanceSettings {
        get {
            var s = ReaderPerformanceSettings()
            s.searchConcurrency = read(Key.searchConcurrency,
                                       range: ReaderPerformanceSettings.searchConcurrencyRange,
                                       fallback: s.searchConcurrency)
            s.searchTimeout = read(Key.searchTimeout,
                                   range: ReaderPerformanceSettings.searchTimeoutRange,
                                   fallback: s.searchTimeout)
            s.catalogConcurrency = read(Key.catalogConcurrency,
                                        range: ReaderPerformanceSettings.catalogConcurrencyRange,
                                        fallback: s.catalogConcurrency)
            s.catalogTimeout = read(Key.catalogTimeout,
                                    range: ReaderPerformanceSettings.catalogTimeoutRange,
                                    fallback: s.catalogTimeout)
            s.contentConcurrency = read(Key.contentConcurrency,
                                        range: ReaderPerformanceSettings.contentConcurrencyRange,
                                        fallback: s.contentConcurrency)
            s.contentTimeout = read(Key.contentTimeout,
                                    range: ReaderPerformanceSettings.contentTimeoutRange,
                                    fallback: s.contentTimeout)
            // bool(forKey:) 对缺失键返回 false，所以开启状态单独判断存在性。
            if defaults.object(forKey: Key.preloadEnabled) != nil {
                s.preloadEnabled = defaults.bool(forKey: Key.preloadEnabled)
            }
            s.preloadCount = read(Key.preloadCount,
                                  range: 0...10,
                                  fallback: s.preloadCount)
            s.preloadConcurrency = read(Key.preloadConcurrency,
                                        range: ReaderPerformanceSettings.preloadConcurrencyRange,
                                        fallback: s.preloadConcurrency)
            s.comicPrefetchCount = read(Key.comicPrefetchCount,
                                        range: 0...5,
                                        fallback: s.comicPrefetchCount)
            if defaults.object(forKey: Key.comicPrefetchNextChapter) != nil {
                s.comicPrefetchNextChapter = defaults.bool(forKey: Key.comicPrefetchNextChapter)
            }
            return s
        }
        set {
            defaults.set(newValue.searchConcurrency, forKey: Key.searchConcurrency)
            defaults.set(newValue.searchTimeout, forKey: Key.searchTimeout)
            defaults.set(newValue.catalogConcurrency, forKey: Key.catalogConcurrency)
            defaults.set(newValue.catalogTimeout, forKey: Key.catalogTimeout)
            defaults.set(newValue.contentConcurrency, forKey: Key.contentConcurrency)
            defaults.set(newValue.contentTimeout, forKey: Key.contentTimeout)
            defaults.set(newValue.preloadEnabled, forKey: Key.preloadEnabled)
            defaults.set(newValue.preloadCount, forKey: Key.preloadCount)
            defaults.set(newValue.preloadConcurrency, forKey: Key.preloadConcurrency)
            defaults.set(newValue.comicPrefetchCount, forKey: Key.comicPrefetchCount)
            defaults.set(newValue.comicPrefetchNextChapter, forKey: Key.comicPrefetchNextChapter)
        }
    }

    /// 恢复默认：只重置本页面的高级设置，不碰其他 UserDefaults 内容。
    func resetToDefault() {
        settings = .default
    }

    private func read(_ key: String, range: ClosedRange<Int>, fallback: Int) -> Int {
        guard defaults.object(forKey: key) != nil else { return fallback }
        let value = defaults.integer(forKey: key)
        // 0 只在范围明确包含 0 时合法（如预缓存数量 0 = 关闭）；否则视为损坏数据回退默认。
        guard value != 0 || range.lowerBound == 0 else { return fallback }
        return min(range.upperBound, max(range.lowerBound, value))
    }
}
