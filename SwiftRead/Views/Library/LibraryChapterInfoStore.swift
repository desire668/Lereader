import Foundation

/// 书架列表视图的章节信息缓存：每本书只解析一次目录，滚动时不再重复读取 EPUB。
@MainActor
final class LibraryChapterInfoStore: ObservableObject {
    struct Info: Equatable {
        /// 完整章节标题列表，索引与 Book.lastReadChapter 对应。
        let titles: [String]
        let lastTitle: String?
    }

    @Published private(set) var infos: [UUID: Info] = [:]
    @Published private(set) var loading: Set<UUID> = []
    private var failed: Set<UUID> = []

    func info(for id: UUID) -> Info? { infos[id] }
    func isLoading(_ id: UUID) -> Bool { loading.contains(id) }
    func hasFailed(_ id: UUID) -> Bool { failed.contains(id) }

    /// 目录刷新或阅读返回后重新读取一次；远程书只读本地快照，不触发联网。
    func reload(for book: Book) {
        infos.removeValue(forKey: book.id)
        failed.remove(book.id)
        load(for: book)
    }

    /// 只在首次出现时解析一次；失败也会记录，避免滚动时反复尝试。
    func load(for book: Book) {
        let id = book.id
        guard infos[id] == nil, !loading.contains(id), !failed.contains(id) else { return }
        loading.insert(id)
        Task { @MainActor in
            defer { loading.remove(id) }
            // 远程书籍不在这里联网拉目录；优先复用上次打开阅读器 / 详情页时
            // 保存的本地目录快照，这样书架也能显示章节标题。
            if book.isRemote {
                guard let link = book.remoteLink else { return }
                let snapshot = await Task.detached(priority: .utility) {
                    RemoteCatalogStore.load(bookID: id)
                }.value
                guard let snapshot,
                      snapshot.matches(link: link),
                      !snapshot.entries.isEmpty else {
                    failed.insert(id)
                    return
                }
                let titles = snapshot.entries.map(\.name)
                let lastTitle = titles.last(where: { !$0.isEmpty })
                infos[id] = Info(titles: titles, lastTitle: lastTitle)
                return
            }
            // TXT 只读已落盘的索引，不在书架列表里触发大文件重新解析。
            if book.format == .txt {
                guard let index = TXTIndexStore.load(bookID: id),
                      index.version == TXTIndexer.indexVersion,
                      !index.chapters.isEmpty else {
                    failed.insert(id)
                    return
                }
                let titles = index.chapters.map(\.title)
                let lastTitle = index.chapters.last(where: { !$0.isContinuation })?.title
                    ?? index.chapters.last?.title
                infos[id] = Info(titles: titles, lastTitle: lastTitle)
                return
            }
            do {
                let document = try await BookDocumentFactory.makeDocument(for: book)
                let chapters = document.chapters
                let lastTitle = chapters.last(where: { !$0.isContinuation })?.title
                    ?? chapters.last?.title
                infos[id] = Info(titles: chapters.map(\.title), lastTitle: lastTitle)
            } catch {
                failed.insert(id)
            }
        }
    }

    func clear() {
        infos.removeAll()
        loading.removeAll()
        failed.removeAll()
    }
}
