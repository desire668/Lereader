import Foundation

/// 目录分页引擎的公共类型。
///
/// 阅读 3.0 的目录分页只有一种规则来源（`ruleToc.nextTocUrl`），但它可能表现为
/// 选择器、模板、JS、JSON 路径或整段地址数组；分页循环本身与这些形态解耦，
/// 统一由这里的报告类型 + `TocMerger` 描述「抓了几页、为什么停、合成了什么」。

/// 一页目录的抓取产物（已解析的原文 + 最终地址 + 状态码 + JSON 视图）。
struct TocFetchedPage {
    let text: String
    let finalURL: URL
    let statusCode: Int
    /// 响应体是 JSON 时的解析结果；HTML 页为 nil。
    let json: Any?
}

/// 分页终止原因。
///
/// 不能只用「章节数变少」判断结束：站点忽略分页参数、返回同一份数据时章节数并不变化。
enum TocStopReason: String, Codable, Sendable {
    /// 队列里没有更多下一页地址（正常结束）
    case exhausted = "toc_pages_exhausted"
    /// 达到单次抓取的页数上限，可能还有后续页
    case pageLimit = "toc_page_limit"
    /// 连续多页没有新增章节：站点忽略分页参数或已在重复返回同一页
    case noProgress = "toc_page_no_progress"
    /// 调用方取消（切换书籍 / 页面关闭）
    case cancelled = "toc_cancelled"

    var label: String {
        switch self {
        case .exhausted: return "目录已取全"
        case .pageLimit: return "达到分页上限"
        case .noProgress: return "后续页没有新增章节"
        case .cancelled: return "目录加载已取消"
        }
    }
}

/// 分页过程记录：让「目录为什么只有这么多章」可诊断。
struct TocPaginationReport: Codable, Sendable, Equatable {
    /// 除首页外实际成功抓取的页数。
    var additionalPages: Int = 0
    /// 首页 + 追加页。
    var totalPages: Int { additionalPages + 1 }
    /// 请求失败、但被跳过的页地址（失败不丢弃已取得的章节）。
    var failedPages: [String] = []
    /// 与已访问地址重复、被跳过的页地址。
    var skippedPages: [String] = []
    /// 走了重试且最终成功的页数（网络抖动，不影响结果）。
    var retriedPages: Int = 0
    var stop: TocStopReason = .exhausted
    /// 达到上限时仍有未抓的下一页（UI / 诊断可据此提示）。
    var hasMore: Bool = false

    var isEmpty: Bool {
        additionalPages == 0 && failedPages.isEmpty && skippedPages.isEmpty && stop == .exhausted
    }
}

/// 目录多页合并器。
///
/// 规则：
/// - **保序**：按抓取顺序追加，不排序、不重排；
/// - **稳定身份**：`规范化地址 + 章节名`（地址本身是 POST 模板时再加 body），
///   因此「同名不同地址」「同地址不同名」都不会被误合并；
/// - **地址规范化**：仅做不改变语义的归一（去空白、协议/主机小写、去默认端口、去空 fragment），
///   不动查询串，避免把分页参数不同的章节合成一条。
struct TocMerger {
    private(set) var chapters: [RemoteChapter] = []
    private var seen: Set<String> = []

    init(seed: [RemoteChapter] = []) {
        _ = append(seed)
    }

    /// 追加一页章节，返回真正新增的条数。
    @discardableResult
    mutating func append(_ incoming: [RemoteChapter]) -> Int {
        var added = 0
        for chapter in incoming {
            let key = Self.identity(chapter)
            guard seen.insert(key).inserted else { continue }
            chapters.append(chapter)
            added += 1
        }
        return added
    }

    /// 合并完成后的最终顺序：`-` 前缀的倒序目录在这里一次性倒转。
    ///
    /// 分页时每页都按站点原始顺序解析（`applyOrder: false`），否则
    /// 「页 1 倒序 + 页 2 倒序」拼出来的整体顺序是乱的。
    static func finalOrder(_ chapters: [RemoteChapter], descending: Bool) -> [RemoteChapter] {
        descending ? chapters.reversed() : chapters
    }

    func contains(_ chapter: RemoteChapter) -> Bool {
        seen.contains(Self.identity(chapter))
    }

    /// 章节稳定身份：地址 + 名称（+ POST body）。
    static func identity(_ chapter: RemoteChapter) -> String {
        let url = normalizedURL(chapter.url)
        let body = chapter.requestSpec?.body ?? ""
        return body.isEmpty ? "\(url)\u{1}\(chapter.name)" : "\(url)\u{1}\(chapter.name)\u{1}\(body)"
    }

    /// 地址归一：只做语义不变的整理。
    ///
    /// 用字符串处理而不是 `URLComponents`：书源地址里常见未编码的中文与 `&amp;`，
    /// 重建 components 会把它们改写成别的形态，反而破坏请求。
    static func normalizedURL(_ raw: String) -> String {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return "" }
        // 空 fragment（`...#`）不参与身份。
        while text.hasSuffix("#") { text.removeLast() }

        guard var components = URLComponents(string: text) else { return text }
        if let scheme = components.scheme { components.scheme = scheme.lowercased() }
        if let host = components.host { components.host = host.lowercased() }
        // 默认端口去掉：`https://a.com:443/x` 与 `https://a.com/x` 是同一页。
        if (components.scheme == "https" && components.port == 443)
            || (components.scheme == "http" && components.port == 80) {
            components.port = nil
        }
        return components.string ?? text
    }
}

/// 目录分页的硬性上限（与站点无关，只防失控）。
enum TocPaginationLimits {
    /// 单次详情请求除首页外最多抓多少页。
    ///
    /// 20 页在「每页 20 章」的小说源上只能拿到 400 章，长书会缺章；
    /// 配合「连续空页」「地址重复」「取消」三重终止，40 页是安全且够用的上限。
    static let maxPages = 40
    /// 连续多少页没有新增章节就判定结束（站点忽略分页参数时的主要信号）。
    static let emptyPageTolerance = 2
    /// 单页失败后的重试次数（只对瞬时失败生效）。
    static let pageRetries = 1
}
