import Foundation

/// 目录列表的一项。
///
/// 阅读器、漫画阅读器和详情页共用同一份模型，避免各写一套章节身份判定。
/// 远程章节优先用稳定 ID（`RemoteChapter.id`），本地书才退回章节索引；
/// 同名不同地址的章节不会因为标题相同而被误认为同一章。
struct CatalogEntry: Identifiable, Hashable, Sendable {
    let id: String
    let title: String
    let level: Int
    let chapterIndex: Int?
    let chapterKey: String?
    let href: String

    init(title: String,
         level: Int = 0,
         chapterIndex: Int?,
         chapterKey: String? = nil,
         href: String = "") {
        let key = chapterKey?.trimmingCharacters(in: .whitespacesAndNewlines)
        let stableKey = (key?.isEmpty == false) ? key : nil
        self.title = title
        self.level = level
        self.chapterIndex = chapterIndex
        self.chapterKey = stableKey
        self.href = href
        if let stableKey {
            self.id = "key|\(stableKey)|\(chapterIndex ?? -1)"
        } else {
            self.id = "idx|\(chapterIndex ?? -1)|\(href)|\(title)|\(level)"
        }
    }

    /// 是否是当前阅读章节。
    ///
    /// 有稳定 ID 时只认 ID：目录重排、搜索过滤后仍然准确；
    /// 只有本地书（没有稳定 ID）才按索引匹配。
    func matchesCurrent(chapterKey: String?, chapterIndex: Int?) -> Bool {
        let key = chapterKey?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let key, !key.isEmpty {
            guard let ownKey = self.chapterKey, !ownKey.isEmpty else { return false }
            return ownKey == key
        }
        guard let chapterIndex else { return false }
        return self.chapterIndex == chapterIndex
    }
}

/// 目录为空 / 失败时的归因文案。
///
/// 网络失败不能显示成「暂无目录」：两者的用户动作完全不同。
enum CatalogDiagnostics {
    static func message(for issue: TocIssue?) -> String {
        guard let issue else { return "目录为空" }
        switch issue {
        case .empty, .emptyList:
            return "目录为空"
        case .noRule:
            return "书源没有配置目录规则"
        case .requestNotSent:
            return "目录地址无法解析"
        case .requestFailed:
            return "目录请求失败，请检查网络后重试"
        case .parseFailed:
            return "目录响应无法解析"
        case .fieldMapping:
            return "目录节点缺少章节名或地址"
        }
    }

    /// 是否属于「请求 / 解析失败」，需要给用户重试入口。
    static func isFailure(_ issue: TocIssue?) -> Bool {
        guard let issue else { return false }
        switch issue {
        case .noRule, .requestNotSent, .requestFailed, .parseFailed, .fieldMapping:
            return true
        case .empty, .emptyList:
            return false
        }
    }

    /// 没有任何章节可展示时的归因。
    ///
    /// 首页为空但分页请求失败，仍然是网络失败，不能显示成「目录为空」；
    /// 只有书源确实返回空目录时才返回 nil，由调用方展示空状态。
    static func failureMessage(for issue: TocIssue?,
                               pagination: TocPaginationReport?) -> String? {
        if isFailure(issue) {
            return message(for: issue)
        }
        if let pagination, !pagination.failedPages.isEmpty {
            return "目录请求失败，请检查网络后重试"
        }
        return nil
    }

    /// 目录分页不完整时的提示；完整目录不显示任何额外说明。
    static func paginationWarning(_ report: TocPaginationReport?) -> String? {
        guard let report else { return nil }
        if !report.failedPages.isEmpty {
            return "有 \(report.failedPages.count) 页目录加载失败，已显示其余章节"
        }
        if report.hasMore {
            return "目录达到分页上限，可能还有更多章节"
        }
        return nil
    }
}
