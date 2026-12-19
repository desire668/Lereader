import Foundation

/// 正文刷新后的阅读位置恢复策略（纯计算，便于离线验证）。
enum ReaderChapterRefreshPosition {
    /// 刷新前用于定位的字符锚点：优先保留尚未消费的锚点，其次当前页起点。
    static func anchor(pageRange: NSRange?,
                       pendingAnchor: Int?,
                       storedOffset: Int,
                       storedChapterMatches: Bool) -> Int {
        if let pendingAnchor, pendingAnchor >= 0 { return pendingAnchor }
        if let pageRange { return max(0, pageRange.location) }
        return storedChapterMatches ? max(0, storedOffset) : 0
    }

    /// 在新分页结果中定位字符锚点；锚点越界时安全落到最后一页，不跳回第一章。
    static func pageIndex(for anchor: Int, in ranges: [NSRange]) -> Int {
        guard !ranges.isEmpty else { return 0 }
        let target = max(0, anchor)
        if let index = ranges.firstIndex(where: { NSLocationInRange(target, $0) }) {
            return index
        }
        if let index = ranges.firstIndex(where: { $0.location > target }) {
            return max(0, index - 1)
        }
        return ranges.count - 1
    }
}

/// 本地文档的章节正文缓存失效策略：只丢弃指定章节，保留其他章节。
enum ChapterContentCacheRefresh {
    static func invalidate(chapterIndex: Int, in cache: inout [String: ChapterContent]) {
        let prefix = "\(chapterIndex)-"
        cache = cache.filter { !$0.key.hasPrefix(prefix) }
    }
}
