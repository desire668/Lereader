import Foundation

/// 统一缓存分类。
///
/// 与旧的 `CacheCategory`（含闭包的展示模型）分开：这里是**纯数据**分类，
/// 描述「有哪些缓存、存在哪、怎么过期」，不含任何清理副作用，
/// 因此可以被离线单测直接断言，也能被统计 / 清理 / 过期三条路径共用。
///
/// 命名刻意与目录一一对应：一个分类 = 一个物理目录（或一组明确的文件），
/// 保证「总大小 = 各分类之和」不会因为目录重叠而重复计算。
enum CacheKind: String, CaseIterable, Identifiable, Sendable {
    /// 漫画章节图片（`Caches/ComicPages`）。
    case comicPages
    /// 远程章节正文（`Caches/RemoteChapters`）。
    case remoteChapters
    /// 起点段评摘要、段落映射与已加载评论页（`Caches/ParagraphComments`）。
    case paragraphComments
    /// 书源封面 / 书源图片（`Caches/RemoteCovers`）。
    case sourceImages
    /// EPUB 解压资源（`Application Support/EPUBCache`）。
    case epubResources
    /// TXT 章节索引与分页（`Library/*.txtindex.json`、`*.pages.json`）。
    case txtIndex
    /// 系统 URLCache 落盘数据。
    case urlCache
    /// 应用临时目录。
    case temporary

    var id: String { rawValue }

    /// 展示名。
    var title: String {
        switch self {
        case .comicPages: return "漫画图片缓存"
        case .remoteChapters: return "章节正文缓存"
        case .paragraphComments: return "段评缓存"
        case .sourceImages: return "书源图片缓存"
        case .epubResources: return "EPUB 解析缓存"
        case .txtIndex: return "TXT 章节索引"
        case .urlCache: return "网络缓存"
        case .temporary: return "临时文件"
        }
    }

    /// 归属大类，用于 UI 分组。
    var group: CacheGroup {
        switch self {
        case .comicPages: return .comic
        case .remoteChapters, .paragraphComments: return .novel
        case .sourceImages: return .shared
        case .epubResources, .txtIndex: return .novel
        case .urlCache, .temporary: return .other
        }
    }

    /// 是否属于「可再生成的缓存」。
    ///
    /// 全部为 true —— 本枚举刻意只收录可安全清理的目录。
    /// 用户数据（书籍原文件、封面原图、书源 JSON、Cookie、进度、书签、笔记）
    /// **不允许**出现在这里，避免将来有人顺手把它们加进「清理全部」。
    var isRegenerable: Bool { true }
}

/// 缓存归属大类。
enum CacheGroup: String, CaseIterable, Identifiable, Sendable {
    case comic
    case novel
    case shared
    case other

    var id: String { rawValue }

    var title: String {
        switch self {
        case .comic: return "漫画缓存"
        case .novel: return "小说缓存"
        case .shared: return "通用图片缓存"
        case .other: return "其他缓存"
        }
    }

    var detail: String {
        switch self {
        case .comic: return "漫画章节图片，清理后重新阅读会重新下载"
        case .novel: return "远程章节正文、EPUB 资源与 TXT 索引"
        case .shared: return "书源封面与书源图片，清理后浏览时重新下载"
        case .other: return "系统网络缓存与临时文件"
        }
    }
}

/// 缓存过期策略。
///
/// 关键点：TTL 一律从**最后访问时间**算，不是创建时间。
/// 只看创建时间会让「长期在追的连载」被误删 —— 用户明明每周都在读，
/// 但文件是三个月前建的。访问时间取「文件修改时间」，读取命中时刷新。
enum CacheExpirationPolicy: Sendable, Equatable {
    /// 不自动过期，只能手动清理。
    case never
    /// 最后访问后 N 天过期。
    case daysAfterLastAccess(Int)
    /// 最后访问后 N 小时过期。
    case hoursAfterLastAccess(Int)

    /// 过期阈值（秒）。`never` 返回 nil。
    var timeToLive: TimeInterval? {
        switch self {
        case .never: return nil
        case .daysAfterLastAccess(let days):
            guard days > 0 else { return nil }
            return TimeInterval(days) * 24 * 3600
        case .hoursAfterLastAccess(let hours):
            guard hours > 0 else { return nil }
            return TimeInterval(hours) * 3600
        }
    }

    /// 给定「最后访问时间」，判断在 `now` 是否已过期。
    ///
    /// 边界语义：**恰好等于 TTL 视为已过期**。
    /// 这样「刚好到期」的文件会被清掉，不会因为毫秒级误差一直卡在边界上。
    func isExpired(lastAccess: Date, now: Date = Date()) -> Bool {
        guard let ttl = timeToLive else { return false }
        return now.timeIntervalSince(lastAccess) >= ttl
    }

    /// 展示文案。
    var title: String {
        switch self {
        case .never: return "不自动清理"
        case .daysAfterLastAccess(let days): return "\(days) 天未访问"
        case .hoursAfterLastAccess(let hours): return "\(hours) 小时未访问"
        }
    }
}

/// 各类缓存的默认策略。
///
/// 值来自任务要求与现有实现的核实结果：
/// - 章节正文沿用已有的 7 天（`RemoteChapterCache` 默认 TTL），不擅自改动；
/// - 漫画图片保留 7 天，超过 1 GB 时按最后访问时间清理最久未访问的文件；
/// - 书源图片保留 30 天；
/// - EPUB / TXT 索引是「打开即重建」的派生物，给它 30 天足够宽松；
/// - 网络缓存与临时文件交给系统与 HTTP 语义，不设 TTL，只按容量清理。
enum CachePolicyDefaults {
    static func policy(for kind: CacheKind) -> CacheExpirationPolicy {
        switch kind {
        case .comicPages: return .daysAfterLastAccess(7)
        case .remoteChapters: return .daysAfterLastAccess(7)
        case .paragraphComments: return .hoursAfterLastAccess(12)
        case .sourceImages: return .daysAfterLastAccess(30)
        case .epubResources: return .daysAfterLastAccess(30)
        case .txtIndex: return .daysAfterLastAccess(30)
        case .urlCache: return .never
        case .temporary: return .hoursAfterLastAccess(24)
        }
    }

    /// 分类容量上限（字节）。超过后先清过期，再按 LRU 淘汰。
    ///
    /// 只给「可能无限增长」的图片类设上限；正文缓存本身有 TTL，不额外限制，
    /// 避免用户离线读的书被容量策略删掉。
    static func byteLimit(for kind: CacheKind) -> Int64? {
        switch kind {
        case .comicPages: return 1024 * 1024 * 1024  // 1 GB
        case .sourceImages: return 200 * 1024 * 1024 // 200 MB
        default: return nil
        }
    }
}
