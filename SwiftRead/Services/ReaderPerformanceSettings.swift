import Foundation

/// 阅读器高级设置：搜索 / 目录 / 正文三类请求的并发数与超时时间，以及章节预缓存策略。
///
/// 全部存储在 UserDefaults，键名沿用旧版 `BookSourceRuntime` 的三个键以保证升级兼容；
/// 缺失字段在读取时用默认值补齐（首次安装 `registerDefaults`，旧值越界时钳制）。
/// 修改后立即生效：并发闸门每次 acquire 都读当前值，网络层每次建请求都读当前超时。
struct ReaderPerformanceSettings: Equatable {
    // MARK: - 字段

    /// 同时执行的跨书源搜索请求数上限。1～20，默认 5。
    var searchConcurrency: Int = 5
    /// 单个书源搜索请求的超时秒数。5～60，默认 15。
    var searchTimeout: Int = 15

    /// 单书源内目录相关独立请求（分页目录、章节列表解析）的并发上限。1～10，默认 3。
    var catalogConcurrency: Int = 3
    /// 目录请求超时秒数。5～60，默认 20。
    var catalogTimeout: Int = 20

    /// 正文请求（含预缓存）的全局并发上限。1～8，默认 2。
    var contentConcurrency: Int = 2
    /// 正文请求超时秒数。5～120，默认 30。
    var contentTimeout: Int = 30

    /// 章节预缓存总开关。
    var preloadEnabled: Bool = true
    /// 当前章之后预缓存几章。0～10，默认 3；0 等价于关闭。
    var preloadCount: Int = 3
    /// 预缓存并发数（共享正文并发预算内）。1～3，默认 1。
    var preloadConcurrency: Int = 1

    // MARK: - 漫画图片预缓存

    /// 漫画图片预缓存张数（章内 + 章末各这么多张）。
    ///
    /// 与小说的「章」预缓存分开：漫画一章就是几十张图，按章预取动辄几 MB，
    /// 按「张」控制才能既覆盖翻页等待又不浪费流量。
    /// 0 表示关闭。默认 2。
    var comicPrefetchCount: Int = 2

    /// 是否在章末预取下一话的图片。
    ///
    /// 默认开启：配合「滚到底自动续话」，不预取的话切章会看到整章空白。
    var comicPrefetchNextChapter: Bool = true

    // MARK: - 范围定义（UI 与钳制共用一份）

    static let searchConcurrencyRange = 1...20
    static let searchTimeoutRange = 5...60
    static let catalogConcurrencyRange = 1...10
    static let catalogTimeoutRange = 5...60
    static let contentConcurrencyRange = 1...8
    static let contentTimeoutRange = 5...120
    static let preloadCountOptions = [0, 1, 2, 3, 5, 10]
    static let preloadConcurrencyRange = 1...3
    /// 漫画预缓存张数候选。0 = 关闭。
    static let comicPrefetchCountOptions = [0, 1, 2, 3, 5]

    static let `default` = ReaderPerformanceSettings()
}
