import SwiftUI
import SwiftData

/// 书架与发现共用的书籍详情页。
///
/// 书架入口传 `.shelf(book)`（本地 TXT / EPUB 与远程书都在此列）；
/// 发现、搜索入口传 `.discover(remoteBook, source)`，未入架时也能查看详情并加入书架。
/// 布局以书架详情页为准：头部、目录、来源与底部操作按钮共用同一套组件。
struct BookDetailView: View {
    enum Source {
        case shelf(Book)
        case discover(RemoteBook, BookSource?)
    }

    private enum PresentedSheet: String, Identifiable {
        case sourceSwitch
        case cover

        var id: String { rawValue }
    }

    let source: Source

    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var context
    @EnvironmentObject private var appSettings: AppSettings
    @Environment(\.colorScheme) private var colorScheme

    @StateObject private var localVM = BookDetailViewModel()
    @StateObject private var kindStore = BookSourceContentKindStore.shared

    @State private var info: BookDetailInfo?
    @State private var isLoadingCatalog = true
    @State private var detailIntro: String?
    @State private var isLoadingSummary = true
    @State private var summaryExpanded = false
    @State private var activeSheet: PresentedSheet?
    @State private var reloadToken = 0
    @State private var showFullCatalog = false
    @State private var pendingReaderTarget: BookDetailReaderTarget?
    @State private var readerTarget: BookDetailReaderTarget?

    @State private var remoteDetail: RemoteBookDetail?
    @State private var isLoadingRemoteDetail = true
    @State private var remoteDetailError: String?
    @State private var shelfBook: Book?
    @State private var isPreparing = false
    @State private var notice: String?
    @State private var showCatalogSheet = false
    @State private var pendingChapter: Int?
    @State private var showRemoveConfirm = false

    private var accent: Color { Color(hex: appSettings.appAccentHex) }
    private var themeText: Color { accent.legibleOnDark(colorScheme == .dark) }

    private var shelfModeBook: Book? {
        if case .shelf(let book) = source { return book }
        return nil
    }

    private var discoverBook: RemoteBook? {
        if case .discover(let book, _) = source { return book }
        return nil
    }

    private var discoverSource: BookSource? {
        if case .discover(_, let source) = source { return source }
        return nil
    }

    private var isShelfMode: Bool { shelfModeBook != nil }

    /// 当前已加入书架的记录：书架入口直接是传入的 `Book`，发现入口按书源 + 地址查库。
    private var currentShelfBook: Book? {
        shelfModeBook ?? shelfBook
    }

    private var isRemote: Bool {
        if let book = shelfModeBook { return book.isRemote }
        return true
    }

    private var currentSource: BookSource? {
        if let book = shelfModeBook {
            return book.remoteLink?.source(in: BookSourceStore.shared.sources)
        }
        if let source = discoverSource { return source }
        return shelfBook?.remoteLink?.source(in: BookSourceStore.shared.sources)
    }

    private var sourceName: String {
        if let name = currentSource?.name, !name.isEmpty { return name }
        if let link = shelfModeBook?.remoteLink ?? shelfBook?.remoteLink {
            return link.sourceName.isEmpty ? "未知书源" : link.sourceName
        }
        if let book = shelfModeBook {
            return book.publisher.isEmpty ? "未知书源" : book.publisher
        }
        return "未知书源"
    }

    private var sourceIsMissing: Bool {
        if let book = shelfModeBook {
            guard let link = book.remoteLink else { return true }
            return link.source(in: BookSourceStore.shared.sources) == nil
        }
        return discoverSource == nil && currentSource == nil
    }

    private var sourceStatusText: String? {
        guard sourceIsMissing else { return nil }
        return currentShelfBook != nil ? "书源已删除，点击更换来源" : "书源已删除"
    }

    private var displayTitle: String {
        if let book = shelfModeBook { return book.title }
        if let name = remoteDetail?.name.trimmingCharacters(in: .whitespacesAndNewlines),
           !name.isEmpty {
            return name
        }
        if let title = shelfBook?.title, !title.isEmpty { return title }
        return discoverBook?.name ?? ""
    }

    private var displayAuthor: String {
        if let book = shelfModeBook { return book.displayAuthor }
        let raw = remoteDetail?.author ?? shelfBook?.author ?? discoverBook?.author ?? ""
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "未知作者" : trimmed
    }

    private var summaryText: String? {
        if let book = shelfModeBook {
            return book.isRemote
                ? normalizedIntro(detailIntro ?? book.remoteLink?.intro)
                : localVM.summary
        }
        return normalizedIntro(remoteDetail?.intro ?? shelfBook?.remoteLink?.intro ?? discoverBook?.intro)
    }

    private var summaryLoading: Bool {
        if let book = shelfModeBook {
            return book.isRemote ? isLoadingSummary : localVM.isLoadingCatalog
        }
        return isLoadingRemoteDetail
    }

    private var headerCover: BookDetailHeaderCover {
        if let book = currentShelfBook { return .book(book) }
        if let book = discoverBook {
            return .remote(urlString: remoteDetail?.coverURL ?? book.coverURL,
                           sourceID: book.sourceID,
                           referer: book.bookURL)
        }
        return .remote(urlString: "", sourceID: nil, referer: nil)
    }

    private var coverTapAction: (() -> Void)? {
        guard currentShelfBook != nil else { return nil }
        return { activeSheet = .cover }
    }

    private var catalogInfo: BookDetailInfo? {
        if let book = shelfModeBook {
            return book.isRemote ? info : localVM.info
        }
        return info
    }

    private var catalogLoading: Bool {
        if let book = shelfModeBook {
            return book.isRemote ? isLoadingCatalog : localVM.isLoadingCatalog
        }
        return isLoadingCatalog
    }

    private var detailError: String? {
        isShelfMode ? nil : remoteDetailError
    }

    private var loadKey: String {
        switch source {
        case .shelf(let book):
            return "shelf-\(book.id.uuidString)-\(reloadToken)"
        case .discover(let book, let source):
            return "discover-\(book.id)-\(source?.id.uuidString ?? "none")-\(reloadToken)"
        }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    detailHeader
                    actionBar
                    if let error = detailError {
                        errorSection(error)
                    }
                    catalogSection
                    if isRemote {
                        sourceSection
                    }
                    if let notice {
                        Text(notice)
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.horizontal, 18)
                .padding(.top, 4)
                .padding(.bottom, 24)
            }
            .background(Color(uiColor: .systemGroupedBackground))
            .navigationTitle("书籍详情")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { toolbarContent }
            .task(id: loadKey) { await load() }
            .navigationDestination(isPresented: $showFullCatalog) {
                if let book = shelfModeBook {
                    DetailCatalogView(book: book, document: localVM.document) { selection in
                        pendingReaderTarget = BookDetailReaderTarget(book: book,
                                                                     chapter: selection.chapter,
                                                                     chapterKey: selection.chapterKey,
                                                                     offset: selection.offset)
                        showFullCatalog = false
                    }
                    // 导航目标可能被复用；按书 ID 重建，目录页的加载状态不会串到下一本。
                    .id(book.id)
                    .environmentObject(appSettings)
                }
            }
            // 目录页退出动画结束后再全屏打开阅读器，避免两个转场互相打断。
            .onChange(of: showFullCatalog) { _, presented in
                guard !presented, let target = pendingReaderTarget else { return }
                pendingReaderTarget = nil
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                    readerTarget = target
                }
            }
            .fullScreenCover(item: $readerTarget) { target in
                ReaderLauncher(book: target.book,
                               startChapter: target.chapter,
                               startChapterKey: target.chapterKey,
                               startOffset: target.offset)
            }
            .sheet(item: $activeSheet) { sheet in
                switch sheet {
                case .sourceSwitch:
                    if let book = currentShelfBook {
                        RemoteBookSourceSearchSheet(book: book) {
                            reloadToken += 1
                        }
                        .environmentObject(appSettings)
                    }
                case .cover:
                    if let book = currentShelfBook {
                        BookCoverSearchView(book: book)
                            .environmentObject(appSettings)
                    }
                }
            }
            .sheet(isPresented: $showCatalogSheet, onDismiss: openPendingChapter) {
                RemoteCatalogSheet(chapters: remoteDetail?.chapters ?? [],
                                   currentChapterKey: currentShelfBook?.remoteChapterKey) { index in
                    pendingChapter = index
                }
                .environmentObject(appSettings)
            }
            .alert("移除《\(displayTitle)》？", isPresented: $showRemoveConfirm) {
                Button("移除书架", role: .destructive) { removeFromShelf() }
                Button("取消", role: .cancel) {}
            } message: {
                Text("阅读进度与书签会一并删除。")
            }
        }
        .tint(accent)
    }

    // MARK: - 顶部

    private var detailHeader: some View {
        BookDetailHeader(cover: headerCover,
                         title: displayTitle,
                         author: displayAuthor,
                         statusText: isRemote ? "在线" : "本地",
                         formatText: isRemote ? nil : localVM.info?.formatText,
                         summary: summaryText,
                         isLoadingSummary: summaryLoading,
                         accent: accent,
                         themeText: themeText,
                         summaryExpanded: $summaryExpanded,
                         onCoverTap: coverTapAction) {
            if isRemote {
                displayKindRow
            }
        }
    }

    /// 指定这本书按文本还是漫画显示。
    ///
    /// 自动识别不再作为独立选项：识别结果直接体现为分段控件的选中位置，
    /// 用户点击后写回书源级覆盖（同一书源的其他书一起生效）。
    private var displayKindRow: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("书籍类型")
                .font(.system(size: 12))
                .fontWeight(.semibold)

            Picker("", selection: displayKindBinding) {
                ForEach([BookContentKind.novel, .comic], id: \.self) { kind in
                    Text(kind.title).tag(kind)
                }
            }
            .pickerStyle(.segmented)
            .frame(maxWidth: .infinity)
            .disabled(currentSource == nil)
        }
    }

    /// 读写书源级的手动覆盖。
    ///
    /// 书源已被删除时退化为「只读」：没有书源对象就无处落库，
    /// 此时显示当前判定结果并禁用选择器，避免用户以为设置成功了。
    private var displayKindBinding: Binding<BookContentKind> {
        Binding(
            get: {
                guard let source = currentSource else {
                    return (currentShelfBook?.remoteLink?.isComic ?? false) ? .comic : .novel
                }
                return kindStore.record(for: source).effectiveKind == .comic
                    ? .comic
                    : .novel
            },
            set: { newValue in
                guard let source = currentSource else { return }
                let override: BookContentKindOverride = newValue == .comic ? .comic : .novel
                kindStore.setOverride(override, for: source)
                // 类型变了要同步书架里这本书的 isComic，否则打开时还走旧阅读器。
                let kind = kindStore.kind(of: source)
                RemoteShelfService.syncComicFlag(for: source, kind: kind, context: context)
            }
        )
    }

    // MARK: - 目录

    private var catalogSection: some View {
        card {
            HStack(spacing: 8) {
                Text("目录")
                    .font(.system(size: 13, weight: .semibold))
                Spacer(minLength: 0)
                CatalogHeaderLink(color: themeText) {
                    openCatalog()
                }
            }

            if catalogLoading {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("正在读取目录…")
                        .font(.system(size: 12.5))
                        .foregroundStyle(.secondary)
                }
            } else if let info = catalogInfo, info.chapterCountText != BookDetailInfo.noChapters {
                chapterRow("首章", info.firstChapterText)
                chapterRow("最新章", info.lastChapterText)
            } else {
                Text(BookDetailInfo.noCatalog)
                    .font(.system(size: 12.5))
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func chapterRow(_ label: String, _ title: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(label)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .frame(width: 40, alignment: .leading)
            Text(title)
                .font(.system(size: 12.5))
                .foregroundStyle(.primary)
                .lineLimit(2)
            Spacer(minLength: 0)
        }
    }

    private func openCatalog() {
        if shelfModeBook != nil {
            showFullCatalog = true
        } else {
            showCatalogSheet = true
        }
    }

    // MARK: - 来源

    private var sourceSection: some View {
        Group {
            if isShelfMode, currentShelfBook != nil {
                Button {
                    activeSheet = .sourceSwitch
                } label: {
                    sourceCardContent(showChevron: true)
                }
                .buttonStyle(.plain)
            } else {
                sourceCardContent(showChevron: false)
            }
        }
    }

    private func sourceCardContent(showChevron: Bool) -> some View {
        HStack(spacing: 12) {
            Image(systemName: "antenna.radiowaves.left.and.right")
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(accent)
                .frame(width: 22)

            VStack(alignment: .leading, spacing: 3) {
                Text("书籍来源")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                Text(sourceName)
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                if let status = sourceStatusText {
                    Text(status)
                        .font(.system(size: 11))
                        .foregroundStyle(Color.orange)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                }
            }

            Spacer(minLength: 0)

            if showChevron {
                Image(systemName: "chevron.right")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassSurface(corner: 18)
        .contentShape(Rectangle())
    }

    private func errorSection(_ message: String) -> some View {
        card {
            VStack(alignment: .leading, spacing: 6) {
                Text("详情加载失败")
                    .font(.system(size: 13, weight: .medium))
                Text(message)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                Button("重试") {
                    Task { await load() }
                }
                .font(.system(size: 12))
                .foregroundStyle(accent)
            }
        }
    }

    // MARK: - 操作按钮

    private var actionBar: some View {
        HStack(spacing: 10) {
            shelfActionButton
            readActionButton
        }
    }

    private var isOnShelf: Bool { currentShelfBook != nil }
    private var hasStarted: Bool { currentShelfBook?.hasStarted ?? false }

    private var shelfActionTitle: String {
        if isPreparing, !isOnShelf { return "加入中…" }
        return isOnShelf ? "移除书架" : "加入书架"
    }

    private var shelfActionButton: some View {
        Button {
            if isOnShelf {
                showRemoveConfirm = true
            } else {
                Task { await addToShelf(openAfterAdd: false) }
            }
        } label: {
            Label(shelfActionTitle, systemImage: isOnShelf ? "minus.circle" : "plus.circle")
                .frame(maxWidth: .infinity)
                .padding(.vertical, 4)
                .lineLimit(1)
        }
        .glassActionButtonStyle(prominent: false, tint: .primary)
        .disabled(isPreparing)
        .frame(maxWidth: .infinity)
    }

    private var canRead: Bool {
        if currentShelfBook != nil { return true }
        guard remoteDetail != nil else { return false }
        return !(remoteDetail?.chapters.isEmpty ?? true)
    }

    private var readActionButton: some View {
        Button {
            Task { await openReader() }
        } label: {
            Label(hasStarted ? "继续阅读" : "开始阅读", systemImage: "book")
                .frame(maxWidth: .infinity)
                .padding(.vertical, 4)
                .lineLimit(1)
        }
        .glassActionButtonStyle(prominent: true, tint: accent)
        .disabled(isPreparing || !canRead)
        .frame(maxWidth: .infinity)
    }

    // MARK: - 卡片容器

    private func card<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 11) {
            content()
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassSurface(corner: 18)
    }

    // MARK: - 工具栏

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        if isShelfMode {
            ToolbarItem(placement: .cancellationAction) {
                Button {
                    dismiss()
                } label: {
                    Label("返回", systemImage: "chevron.left")
                }
            }
        } else {
            ToolbarItem(placement: .confirmationAction) {
                Button("完成") { dismiss() }
            }
        }
    }

    // MARK: - 数据加载

    private func load() async {
        switch source {
        case .shelf(let book):
            if book.isRemote {
                await loadRemoteShelf(book)
            } else {
                await localVM.load(book: book)
            }
        case .discover(let book, let source):
            await loadDiscover(book, source: source)
        }
    }

    private func loadRemoteShelf(_ book: Book) async {
        let bookID = book.id
        let sourceURL = book.remoteLink?.sourceURL
        info = nil
        isLoadingCatalog = true
        detailIntro = nil
        isLoadingSummary = true

        // 目录优先用当前来源的本地快照；换源后快照还属于旧来源，必须重新取一次，
        // 否则详情页会显示上一家书源的章节名。
        let resolved = await RemoteShelfDetailLoader.resolve(book: book)
        guard book.id == bookID, book.remoteLink?.sourceURL == sourceURL, !Task.isCancelled else { return }
        info = BookDetailInfo.build(from: BookDetailInput(
            formatName: "在线",
            fileSizeBytes: nil,
            chapterCount: resolved.chapterCount,
            firstChapterTitle: resolved.span.first,
            lastChapterTitle: resolved.span.last,
            addedDate: book.addedDate,
            lastReadDate: book.lastReadDate,
            progress: book.totalProgress,
            hasStarted: book.hasStarted))
        isLoadingCatalog = false

        // 文档摘要（首次打开远程书时目录详情已顺带返回）先直接展示；
        // 仍再请求一次详情页元信息并回写，修复旧书架里残留的占位封面与残缺简介。
        // 只取详情页元信息，绝不重抓目录或正文。
        if let summary = resolved.summary?.trimmingCharacters(in: .whitespacesAndNewlines),
           !summary.isEmpty {
            detailIntro = summary
            isLoadingSummary = false
        }

        guard let bookLink = book.remoteLink, let source = currentSource else {
            isLoadingSummary = false
            return
        }
        do {
            let detail = try await BookSourceService.shared.bookInfo(for: bookLink.remoteBook,
                                                                     source: source)
            guard book.id == bookID, book.remoteLink?.sourceURL == sourceURL, !Task.isCancelled else { return }
            let summary = detail.intro.trimmingCharacters(in: .whitespacesAndNewlines)
            if !summary.isEmpty,
               detailIntro == nil || LegadoTextNormalizer.isCompleteIntro(summary) {
                detailIntro = summary
            }
            isLoadingSummary = false
            _ = await RemoteShelfService.refreshMetadata(book: book,
                                                          detail: detail,
                                                          source: source,
                                                          context: context)
        } catch {
            guard book.id == bookID, book.remoteLink?.sourceURL == sourceURL, !Task.isCancelled else { return }
            // 请求失败时保留 `link.intro`，不能把简介清空成「暂无简介」。
            isLoadingSummary = false
        }
    }

    private func loadDiscover(_ book: RemoteBook, source: BookSource?) async {
        isLoadingCatalog = true
        isLoadingSummary = true
        isLoadingRemoteDetail = true
        remoteDetailError = nil
        remoteDetail = nil
        info = nil
        shelfBook = source.flatMap {
            RemoteShelfService.existing(source: $0, bookURL: book.bookURL, context: context)
        }

        guard let source else {
            isLoadingCatalog = false
            isLoadingSummary = false
            isLoadingRemoteDetail = false
            remoteDetailError = "找不到书源，无法加载详情。"
            return
        }

        do {
            let detail = try await BookSourceService.shared.detail(for: book, source: source)
            guard !Task.isCancelled else { return }
            remoteDetail = detail
            let span = ChapterSpan.resolve(from: detail.chapters.map(\.name))
            info = BookDetailInfo.build(from: BookDetailInput(
                formatName: "在线",
                fileSizeBytes: nil,
                chapterCount: detail.chapters.count,
                firstChapterTitle: span.first,
                lastChapterTitle: span.last,
                addedDate: Date(),
                lastReadDate: nil,
                progress: 0,
                hasStarted: false))
            isLoadingCatalog = false
            isLoadingSummary = false
            isLoadingRemoteDetail = false
        } catch {
            guard !Task.isCancelled else { return }
            isLoadingCatalog = false
            isLoadingSummary = false
            isLoadingRemoteDetail = false
            remoteDetailError = error.localizedDescription
        }
    }

    private func normalizedIntro(_ raw: String?) -> String? {
        let text = LegadoTextNormalizer.normalizeIntro(raw ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }

    // MARK: - 书架操作

    private func addToShelf(openAfterAdd: Bool) async {
        guard !isPreparing else { return }
        if let existing = currentShelfBook {
            if openAfterAdd {
                readerTarget = BookDetailReaderTarget(book: existing,
                                                      chapter: nil,
                                                      chapterKey: nil,
                                                      offset: nil)
            }
            return
        }
        guard case .discover(let book, let source) = self.source else { return }
        guard let source else {
            notice = "找不到书源，无法加入书架。"
            return
        }
        isPreparing = true
        notice = nil
        defer { isPreparing = false }

        if let shelf = await RemoteShelfService.add(book: book,
                                                    detail: remoteDetail,
                                                    source: source,
                                                    context: context) {
            shelfBook = shelf
            if openAfterAdd {
                readerTarget = BookDetailReaderTarget(book: shelf,
                                                      chapter: nil,
                                                      chapterKey: nil,
                                                      offset: nil)
            }
        } else {
            notice = "加入书架失败，请稍后重试。"
        }
    }

    private func removeFromShelf() {
        guard let book = currentShelfBook else { return }
        CoverImageCache.clear()
        let removed = LibraryStore.delete([book], context: context)
        guard removed else {
            notice = "移除书架失败，请稍后重试。"
            return
        }
        notice = nil
        if isShelfMode {
            dismiss()
        } else {
            shelfBook = nil
        }
    }

    private func openReader() async {
        guard !isPreparing else { return }
        if let existing = currentShelfBook {
            readerTarget = BookDetailReaderTarget(book: existing,
                                                  chapter: nil,
                                                  chapterKey: nil,
                                                  offset: nil)
            return
        }
        await addToShelf(openAfterAdd: true)
    }

    // MARK: - 目录跳章

    /// Sheet 收起后再打开阅读器：在弹层动画期间直接 fullScreenCover 会被系统吞掉。
    private func openPendingChapter() {
        guard let index = pendingChapter else { return }
        pendingChapter = nil
        Task { await openChapter(index) }
    }

    /// 直接读某一章：已入架就直接开，未入架先按现有流程入架再开。
    /// 传入章节索引给阅读器，不改写书架里的阅读进度（进度由阅读器自己保存）。
    private func openChapter(_ index: Int) async {
        guard !isPreparing else { return }
        pendingChapter = nil
        if let existing = currentShelfBook {
            readerTarget = BookDetailReaderTarget(book: existing,
                                                  chapter: index,
                                                  chapterKey: nil,
                                                  offset: nil)
            return
        }
        guard case .discover(let book, let source) = self.source else { return }
        guard let source else {
            notice = "找不到书源，无法打开正文。"
            return
        }
        isPreparing = true
        notice = nil
        defer { isPreparing = false }
        if let shelf = await RemoteShelfService.add(book: book,
                                                    detail: remoteDetail,
                                                    source: source,
                                                    context: context) {
            shelfBook = shelf
            readerTarget = BookDetailReaderTarget(book: shelf,
                                                  chapter: index,
                                                  chapterKey: nil,
                                                  offset: nil)
        } else {
            notice = "加入书架失败，无法打开正文。"
        }
    }
}

private struct BookDetailReaderTarget: Identifiable {
    let id = UUID()
    let book: Book
    let chapter: Int?
    let chapterKey: String?
    let offset: Int?
}

/// 详情页数据加载。
///
/// 只读：不写 `Book`、不改阅读进度、不更新最近阅读时间。
@MainActor
final class BookDetailViewModel: ObservableObject {
    @Published private(set) var info: BookDetailInfo?
    @Published private(set) var summary: String?
    @Published private(set) var isLoadingCatalog = true
    /// 本地书解析后的文档，完整目录页直接复用，避免再次解析。
    private(set) var document: BookDocument?

    private var loadedBookID: UUID?

    func load(book: Book) async {
        guard loadedBookID != book.id else { return }
        loadedBookID = book.id
        summary = nil
        document = nil

        // 先出不需要解析文档的字段，页面不空白。
        let fileSize = Self.fileSize(of: book)
        info = Self.makeInfo(book: book, fileSize: fileSize, chapterCount: 0, span: ChapterSpan.Span(first: nil, last: nil))
        isLoadingCatalog = true

        defer { isLoadingCatalog = false }

        do {
            let document = try await BookDocumentFactory.makeDocument(for: book)
            guard loadedBookID == book.id else { return }
            self.document = document
            let span = ChapterSpan.resolve(from: document.catalogTitles)
            summary = document.summary
            info = Self.makeInfo(book: book,
                                 fileSize: fileSize,
                                 chapterCount: document.chapters.count,
                                 span: span)
        } catch {
            // 目录读不到不影响其它字段：保持「暂无章节」，由界面给出空状态。
            guard loadedBookID == book.id else { return }
            info = Self.makeInfo(book: book, fileSize: fileSize, chapterCount: 0,
                                 span: ChapterSpan.Span(first: nil, last: nil))
        }
    }

    private static func makeInfo(book: Book,
                                 fileSize: Int64?,
                                 chapterCount: Int,
                                 span: ChapterSpan.Span) -> BookDetailInfo {
        BookDetailInfo.build(from: BookDetailInput(
            formatName: book.format.displayName,
            fileSizeBytes: fileSize,
            chapterCount: chapterCount,
            firstChapterTitle: span.first,
            lastChapterTitle: span.last,
            addedDate: book.addedDate,
            lastReadDate: book.lastReadDate,
            progress: book.totalProgress,
            hasStarted: book.hasStarted))
    }

    private static func fileSize(of book: Book) -> Int64? {
        let url = BookFileStore.storedURL(for: book)
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = attributes[.size] as? NSNumber else { return nil }
        return size.int64Value
    }
}

/// 远程详情页的目录解析。
///
/// 规则：只有「快照存在且来源地址与当前书籍一致」才直接使用，
/// 否则重新读一次目录（复用远程阅读的文档打开能力，只取章节标题，不加载正文）。
@MainActor
enum RemoteShelfDetailLoader {
    struct Resolved {
        var chapterCount: Int
        var span: ChapterSpan.Span
        var summary: String?
    }

    static func resolve(book: Book) async -> Resolved {
        let link = book.remoteLink
        if let snapshot = RemoteCatalogStore.load(bookID: book.id),
           !snapshot.entries.isEmpty,
           snapshot.sourceURL == link?.sourceURL {
            let titles = snapshot.entries.map(\.name)
            return Resolved(chapterCount: snapshot.count,
                            span: ChapterSpan.resolve(from: titles),
                            summary: nil)
        }

        if let document = try? await BookDocumentFactory.makeDocument(for: book) {
            return Resolved(chapterCount: document.chapters.count,
                            span: ChapterSpan.resolve(from: document.catalogTitles),
                            summary: document.summary)
        }

        return Resolved(chapterCount: book.remoteChapterCount,
                        span: ChapterSpan.Span(first: nil, last: nil),
                        summary: nil)
    }
}
