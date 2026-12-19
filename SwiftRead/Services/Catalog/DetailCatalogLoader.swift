import Foundation

/// 详情页完整目录的加载结果。
struct DetailCatalogResult {
    var entries: [CatalogEntry]
    /// 远程章节原文，供目录页查询正文缓存状态。
    var remoteChapters: [RemoteChapter]
    /// 有旧目录但本次刷新不完整时的提示。
    var warning: String?
    /// 没有任何可展示目录时的失败原因。
    var errorMessage: String?
}

/// 远程书籍详情页的目录加载。
///
/// 与阅读器同一策略：优先本地快照；没有快照才请求一次目录。
/// 不重新下载正文，也不因为打开目录页重置阅读进度。
@MainActor
enum DetailCatalogLoader {
    static func remote(book: Book, link: RemoteBookLink) async -> DetailCatalogResult {
        let bookID = book.id
        let snapshot = await Task.detached(priority: .userInitiated) {
            RemoteCatalogStore.load(bookID: bookID)
        }.value
        if let snapshot,
           snapshot.matches(link: link),
           !snapshot.needsRequestSpecRecovery,
           !snapshot.entries.isEmpty {
            let chapters = snapshot.entries.map(\.remoteChapter)
            return DetailCatalogResult(entries: entries(from: chapters),
                                       remoteChapters: chapters,
                                       warning: nil,
                                       errorMessage: nil)
        }

        do {
            let detail = try await RemoteChapterCache.shared.tableOfContents(link: link)
            guard !detail.chapters.isEmpty else {
                return DetailCatalogResult(entries: [],
                                           remoteChapters: [],
                                           warning: nil,
                                           errorMessage: CatalogDiagnostics.failureMessage(
                                               for: detail.tocIssue,
                                               pagination: detail.tocPagination))
            }
            let chapters = detail.chapters
            Task.detached(priority: .utility) {
                RemoteCatalogStore.recordIfAbsent(chapters: chapters, link: link, bookID: bookID)
            }
            return DetailCatalogResult(entries: entries(from: chapters),
                                       remoteChapters: chapters,
                                       warning: CatalogDiagnostics.paginationWarning(detail.tocPagination),
                                       errorMessage: nil)
        } catch {
            return DetailCatalogResult(entries: [],
                                       remoteChapters: [],
                                       warning: nil,
                                       errorMessage: (error as? LocalizedError)?.errorDescription
                                           ?? error.localizedDescription)
        }
    }

    static func entries(from chapters: [RemoteChapter]) -> [CatalogEntry] {
        chapters.enumerated().map { offset, chapter in
            CatalogEntry(title: chapter.name,
                         level: 1,
                         chapterIndex: offset,
                         chapterKey: chapter.id,
                         href: chapter.url)
        }
    }
}
