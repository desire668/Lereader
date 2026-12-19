import SwiftUI
import SwiftData

/// 书架里远程书籍的详情页。
///
/// 不改阅读进度。打开详情时只自动修复缺失的封面与简介；书源切换仍由用户主动进入
/// M16 的换源流程，那里的事务、匹配与回滚都由既有实现负责。
struct RemoteShelfDetailView: View {
    private enum PresentedSheet: String, Identifiable {
        case sourceSwitch
        case cover

        var id: String { rawValue }
    }

    @Bindable var book: Book

    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var context
    @EnvironmentObject private var appSettings: AppSettings
    @Environment(\.colorScheme) private var colorScheme

    @State private var info: BookDetailInfo?
    @State private var isLoadingCatalog = true
    /// 书籍详情页规则返回的完整简介。搜索列表里的 `link.intro` 往往只是站点标签。
    @State private var detailIntro: String?
    @State private var isLoadingSummary = false
    @State private var summaryExpanded = false
    @State private var activeSheet: PresentedSheet?
    /// 换源返回后自增，触发重新读取来源与目录。
    @State private var reloadToken = 0
    /// 打开完整目录页。
    @State private var showFullCatalog = false
    /// 从目录选中的章节；非 nil 时打开阅读器。
    @State private var readerTarget: ShelfReaderTarget?
    @State private var pendingReaderTarget: ShelfReaderTarget?

    private var accent: Color { Color(hex: appSettings.appAccentHex) }
    private var themeText: Color { accent.legibleOnDark(colorScheme == .dark) }
    private var link: RemoteBookLink? { book.remoteLink }

    private var sourceName: String {
        link?.sourceName ?? (book.publisher.isEmpty ? "未知书源" : book.publisher)
    }

    private var sourceIsMissing: Bool {
        guard let link else { return true }
        return link.source(in: BookSourceStore.shared.sources) == nil
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    detailHeader
                    infoSection
                    catalogSection
                    sourceSection
                }
                .padding(.horizontal, 18)
                .padding(.bottom, 30)
            }
            .background(Color(uiColor: .systemGroupedBackground))
            .navigationTitle("书籍详情")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button {
                        dismiss()
                    } label: {
                        Label("返回", systemImage: "chevron.left")
                    }
                }
            }
            // 同一详情页可能被复用到另一本书；任务必须同时绑定书籍身份，
            // 否则换书后不会重新读取，页面会残留上一本的章节数与进度。
            .task(id: DetailLoadKey(bookID: book.id, reloadToken: reloadToken)) {
                await load()
            }
            .navigationDestination(isPresented: $showFullCatalog) {
                DetailCatalogView(book: book) { selection in
                    pendingReaderTarget = ShelfReaderTarget(book: book,
                                                            chapter: selection.chapter,
                                                            chapterKey: selection.chapterKey,
                                                            offset: selection.offset)
                    showFullCatalog = false
                }
                // 导航目标可能被复用；按书 ID 重建，目录页的加载状态不会串到下一本。
                .id(book.id)
                .environmentObject(appSettings)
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
                    RemoteBookSourceSearchSheet(book: book) {
                        reloadToken += 1
                    }
                    .environmentObject(appSettings)
                case .cover:
                    BookCoverSearchView(book: book)
                        .environmentObject(appSettings)
                }
            }
        }
        .tint(accent)
    }

    private var detailHeader: some View {
        BookDetailHeader(book: book,
                         statusText: book.isRemote ? "在线" : "本地",
                         summary: intro,
                         isLoadingSummary: isLoadingSummary,
                         accent: accent,
                         themeText: themeText,
                         summaryExpanded: $summaryExpanded,
                         onCoverTap: { activeSheet = .cover }) {
            displayKindRow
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
                    return (link?.isComic ?? false) ? .comic : .novel
                }
                return BookSourceContentKindStore.shared.record(for: source).effectiveKind == .comic
                    ? .comic
                    : .novel
            },
            set: { newValue in
                guard let source = currentSource else { return }
                let override: BookContentKindOverride = newValue == .comic ? .comic : .novel
                BookSourceContentKindStore.shared.setOverride(override, for: source)
                // 类型变了要同步书架里这本书的 isComic，否则打开时还走旧阅读器。
                let kind = BookSourceContentKindStore.shared.kind(of: source)
                RemoteShelfService.syncComicFlag(for: source, kind: kind, context: context)
            }
        )
    }

    /// 这本书当前对应的书源对象。
    private var currentSource: BookSource? {
        link?.source(in: BookSourceStore.shared.sources)
    }

    private var intro: String? {
        let source = detailIntro ?? link?.intro ?? ""
        let text = LegadoTextNormalizer.normalizeIntro(source)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }

    // MARK: - 书籍信息

    private var infoSection: some View {
        card {
            Text("书籍信息")
                .font(.system(size: 13, weight: .semibold))

            if let info {
                progressRow(info)
                Divider().opacity(0.5)
                infoRow("章节数量", isLoadingCatalog ? "读取中…" : info.chapterCountText)
                infoRow("加入书架", info.addedDateText)
                infoRow("最近阅读", info.lastReadText)
            } else {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("正在读取书籍信息…")
                        .font(.system(size: 12.5))
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private func progressRow(_ info: BookDetailInfo) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                Text("阅读进度")
                    .font(.system(size: 12.5))
                    .foregroundStyle(.secondary)
                Spacer(minLength: 0)
                Text(info.progressText)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(info.progressFraction > 0 ? accent : Color.secondary)
                    .monospacedDigit()
            }
            GeometryReader { proxy in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.primary.opacity(0.10))
                    Capsule()
                        .fill(accent)
                        .frame(width: max(0, proxy.size.width * info.progressFraction))
                }
            }
            .frame(height: 4)
        }
    }

    private func infoRow(_ title: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(title)
                .font(.system(size: 12.5))
                .foregroundStyle(.secondary)
            Spacer(minLength: 12)
            Text(value)
                .font(.system(size: 12.5))
                .foregroundStyle(.primary)
                .multilineTextAlignment(.trailing)
        }
    }

    // MARK: - 目录

    private var catalogSection: some View {
        card {
            HStack(spacing: 8) {
                Text("目录")
                    .font(.system(size: 13, weight: .semibold))
                Spacer(minLength: 0)
                CatalogHeaderLink(color: themeText) {
                    showFullCatalog = true
                }
            }

            if isLoadingCatalog {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("正在读取目录…")
                        .font(.system(size: 12.5))
                        .foregroundStyle(.secondary)
                }
            } else if let info, info.chapterCountText != BookDetailInfo.noChapters {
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

    // MARK: - 来源（进入换源）

    private var sourceSection: some View {
        Button {
            activeSheet = .sourceSwitch
        } label: {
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
                    Text(sourceIsMissing ? "书源已删除，点击更换来源" : "点击更换书源")
                        .font(.system(size: 11))
                        .foregroundStyle(sourceIsMissing ? Color.orange : Color.secondary)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                }

                Spacer(minLength: 0)

                Image(systemName: "chevron.right")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.tertiary)
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .glassSurface(corner: 18)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    // MARK: - 卡片

    private func card<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 11) {
            content()
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassSurface(corner: 18)
    }

    // MARK: - 数据

    private func load() async {
        let bookID = book.id
        let sourceURL = link?.sourceURL
        info = nil
        isLoadingCatalog = true
        detailIntro = nil
        isLoadingSummary = true

        // 目录优先用当前来源的本地快照；换源后快照还属于旧来源，必须重新取一次，
        // 否则详情页会显示上一家书源的章节名。
        let resolved = await RemoteShelfDetailLoader.resolve(book: book)
        guard book.id == bookID, link?.sourceURL == sourceURL, !Task.isCancelled else { return }
        let built = BookDetailInfo.build(from: BookDetailInput(
            formatName: "在线",
            fileSizeBytes: nil,
            chapterCount: resolved.chapterCount,
            firstChapterTitle: resolved.span.first,
            lastChapterTitle: resolved.span.last,
            addedDate: book.addedDate,
            lastReadDate: book.lastReadDate,
            progress: book.totalProgress,
            hasStarted: book.hasStarted))
        info = built
        isLoadingCatalog = false

        // 文档摘要（首次打开远程书时目录详情已顺带返回）先直接展示；
        // 仍再请求一次详情页元信息并回写，修复旧书架里残留的占位封面与残缺简介。
        // 只取详情页元信息，绝不重抓目录或正文。
        if let summary = resolved.summary?.trimmingCharacters(in: .whitespacesAndNewlines),
           !summary.isEmpty {
            detailIntro = summary
            isLoadingSummary = false
        }

        guard let bookLink = link, let source = currentSource else {
            isLoadingSummary = false
            return
        }
        do {
            let detail = try await BookSourceService.shared.bookInfo(for: bookLink.remoteBook,
                                                                     source: source)
            guard book.id == bookID, link?.sourceURL == sourceURL, !Task.isCancelled else { return }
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
            guard book.id == bookID, link?.sourceURL == sourceURL, !Task.isCancelled else { return }
            // 请求失败时保留 `link.intro`，不能把简介清空成「暂无简介」。
            isLoadingSummary = false
        }
    }
}

/// 详情页加载任务的身份：书换了或换源后都要重新读取。
private struct DetailLoadKey: Equatable {
    let bookID: UUID
    let reloadToken: Int
}

/// 远程详情页的目录解析。
///
/// 规则：只有「快照存在且来源地址与当前书籍一致」才直接使用，
/// 否则重新读一次目录（复用远程阅读的文档打开能力，只取章节标题，不加载正文）。
struct ShelfReaderTarget: Identifiable {
    let id = UUID()
    let book: Book
    let chapter: Int?
    let chapterKey: String?
    let offset: Int?
}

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
