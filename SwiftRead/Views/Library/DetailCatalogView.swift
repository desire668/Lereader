import SwiftUI

/// 从详情页选择章节后的阅读起点。
struct DetailCatalogSelection: Equatable {
    var chapter: Int
    var offset: Int
    /// 远程章节稳定 ID；本地书为 nil。
    var chapterKey: String?
}

/// 详情页的完整目录。
///
/// 数据来源与阅读器一致：远程书优先本地目录快照，本地书复用已解析的文档目录。
/// 列表本身是 `CatalogList`，与阅读器共用同一套搜索、当前章高亮与滚动定位。
struct DetailCatalogView: View {
    let book: Book
    /// 详情页已经解析好的本地文档；传入后直接复用，不重新解析整本书。
    let document: BookDocument?
    let onSelect: (DetailCatalogSelection) -> Void

    @StateObject private var vm: DetailCatalogViewModel
    @EnvironmentObject private var appSettings: AppSettings
    @Environment(\.colorScheme) private var colorScheme
    @State private var isOpening = false

    init(book: Book,
         document: BookDocument? = nil,
         onSelect: @escaping (DetailCatalogSelection) -> Void) {
        self.book = book
        self.document = document
        self.onSelect = onSelect
        _vm = StateObject(wrappedValue: DetailCatalogViewModel(book: book, document: document))
    }

    private var accent: Color {
        Color(hex: appSettings.appAccentHex).legibleOnDark(colorScheme == .dark)
    }

    var body: some View {
        Group {
            switch vm.state {
            case .loading:
                CatalogStateView(state: .loading)
            case .empty:
                CatalogStateView(state: .empty)
            case .failed(let message):
                CatalogStateView(state: .failed(message)) {
                    Task { await vm.reload() }
                }
            case .loaded:
                CatalogList(entries: vm.entries,
                            currentKey: vm.currentKey,
                            currentIndex: vm.currentIndex,
                            accent: accent,
                            cachedChapterIndexes: vm.cachedChapterIndexes,
                            searchPrompt: "搜索章节",
                            footerNote: vm.warning) { entry in
                    guard !isOpening, let selection = vm.selection(for: entry) else { return }
                    isOpening = true
                    onSelect(selection)
                }
            }
        }
        .navigationTitle("目录")
        .navigationBarTitleDisplayMode(.inline)
        .task { await vm.load() }
    }
}

/// 详情页目录的数据加载。
@MainActor
final class DetailCatalogViewModel: ObservableObject {
    let book: Book

    @Published private(set) var state: CatalogLoadState = .loading
    @Published private(set) var entries: [CatalogEntry] = []
    @Published private(set) var cachedChapterIndexes: Set<Int>?
    @Published private(set) var warning: String?

    private var document: BookDocument?
    private var remoteChapters: [RemoteChapter] = []
    private var loadedBookID: UUID?

    init(book: Book, document: BookDocument? = nil) {
        self.book = book
        self.document = document
    }

    var currentKey: String? {
        if isComic {
            return ComicReaderPreferences.shared.loadPosition(bookID: book.id)?.chapterKey
        }
        if book.isRemote, !book.remoteChapterKey.isEmpty {
            return book.remoteChapterKey
        }
        return nil
    }

    var currentIndex: Int? {
        guard book.isRemote else {
            return book.hasStarted ? book.lastReadChapter : nil
        }
        if let position = ComicReaderPreferences.shared.loadPosition(bookID: book.id) {
            return position.chapterIndex
        }
        return book.hasStarted ? book.lastReadChapter : nil
    }

    private var isComic: Bool {
        guard book.isRemote, let link = book.remoteLink else { return false }
        return link.resolvedIsComic(sources: BookSourceStore.shared.sources)
    }

    func load() async {
        guard loadedBookID != book.id else { return }
        loadedBookID = book.id
        state = .loading

        if book.isRemote {
            await loadRemote()
        } else {
            await loadLocal()
        }
    }

    /// 失败后的重试：允许重新取一次目录，而不是被首次加载的标记挡住。
    func reload() async {
        loadedBookID = nil
        await load()
    }

    func selection(for entry: CatalogEntry) -> DetailCatalogSelection? {
        guard let chapter = entry.chapterIndex else { return nil }
        var offset = 0
        if let document, let location = document.location(forHref: entry.href) {
            offset = location.characterOffset
        }
        return DetailCatalogSelection(chapter: chapter,
                                      offset: offset,
                                      chapterKey: entry.chapterKey)
    }

    // MARK: - 远程

    private func loadRemote() async {
        guard let link = book.remoteLink else {
            state = .failed(RemoteReadError.sourceMissing(book.title).errorDescription ?? "找不到书源")
            return
        }
        if isComic {
            await loadRemoteComic(link: link)
            return
        }
        let result = await DetailCatalogLoader.remote(book: book, link: link)
        remoteChapters = result.remoteChapters
        warning = result.warning

        if let message = result.errorMessage {
            state = .failed(message)
            return
        }
        entries = result.entries
        guard !entries.isEmpty else {
            state = .empty
            return
        }
        state = .loaded
        await loadRemoteCacheStates(link: link)
    }

    /// 漫画目录不能套用小说的「正文缓存灰显」，也不能用小说文档打开流程。
    private func loadRemoteComic(link: RemoteBookLink) async {
        let bookID = book.id
        let snapshot = await Task.detached(priority: .userInitiated) {
            RemoteCatalogStore.load(bookID: bookID)
        }.value
        if let snapshot,
           snapshot.matches(link: link),
           !snapshot.needsRequestSpecRecovery,
           !snapshot.entries.isEmpty {
            remoteChapters = snapshot.entries.map(\.remoteChapter)
            entries = DetailCatalogLoader.entries(from: remoteChapters)
            state = .loaded
            return
        }
        do {
            guard let source = link.source(in: BookSourceStore.shared.sources) else {
                state = .failed(RemoteReadError.sourceMissing(link.sourceName).errorDescription ?? "找不到书源")
                return
            }
            let detail = try await BookSourceService.shared.detail(for: link.remoteBook, source: source)
            guard !detail.chapters.isEmpty else {
                if let message = CatalogDiagnostics.failureMessage(for: detail.tocIssue,
                                                                   pagination: detail.tocPagination) {
                    state = .failed(message)
                } else {
                    state = .empty
                }
                return
            }
            remoteChapters = detail.chapters
            entries = DetailCatalogLoader.entries(from: detail.chapters)
            warning = CatalogDiagnostics.paginationWarning(detail.tocPagination)
            state = .loaded
            let chapters = detail.chapters
            Task.detached(priority: .utility) {
                RemoteCatalogStore.recordIfAbsent(chapters: chapters, link: link, bookID: bookID)
            }
        } catch {
            state = .failed((error as? LocalizedError)?.errorDescription ?? error.localizedDescription)
        }
    }

    /// 远程小说目录里灰显未缓存正文的章节；漫画的正文是图片，不套用文本缓存状态。
    private func loadRemoteCacheStates(link: RemoteBookLink) async {
        guard !isComic, !remoteChapters.isEmpty else { return }
        let indexes = Array(remoteChapters.indices)
        let states = await RemoteChapterCache.shared.cachedStates(chapters: remoteChapters,
                                                                  link: link,
                                                                  indexes: indexes)
        var cached = Set(states.filter { $0.value }.map(\.key))
        if let currentIndex, remoteChapters.indices.contains(currentIndex) {
            cached.insert(currentIndex)
        }
        cachedChapterIndexes = cached
    }

    // MARK: - 本地

    private func loadLocal() async {
        if let document {
            apply(document: document)
            return
        }
        do {
            let document = try await BookDocumentFactory.makeDocument(for: book)
            self.document = document
            apply(document: document)
        } catch {
            state = .failed((error as? LocalizedError)?.errorDescription ?? error.localizedDescription)
        }
    }

    private func apply(document: BookDocument) {
        if let epub = document as? EPUBDocument, !epub.toc.isEmpty {
            entries = epub.toc.compactMap { item in
                guard let index = item.chapterIndex else { return nil }
                return CatalogEntry(title: item.title,
                                    level: item.level,
                                    chapterIndex: index,
                                    chapterKey: nil,
                                    href: item.href)
            }
        } else {
            entries = document.chapters
                .filter { !$0.isContinuation }
                .map { chapter in
                    CatalogEntry(title: chapter.title,
                                 level: chapter.level,
                                 chapterIndex: chapter.index,
                                 chapterKey: nil,
                                 href: chapter.href ?? "")
                }
        }
        state = entries.isEmpty ? .empty : .loaded
    }
}
