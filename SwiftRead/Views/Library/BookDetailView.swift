import SwiftUI
import SwiftData

/// 本地 TXT / EPUB 书籍详情页。
///
/// 数据全部来自现有模型与文件：`Book` 的元信息、落盘文件大小、文档目录。
/// 不写库、不更新阅读进度、不触发导入。
struct BookDetailView: View {
    @Bindable var book: Book

    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var appSettings: AppSettings
    @Environment(\.colorScheme) private var colorScheme
    @StateObject private var vm = BookDetailViewModel()
    @State private var showFullCatalog = false
    @State private var pendingReaderTarget: LocalReaderTarget?
    @State private var readerTarget: LocalReaderTarget?
    @State private var summaryExpanded = false
    @State private var showCoverSearch = false

    private var accent: Color { Color(hex: appSettings.appAccentHex) }
    private var themeText: Color { accent.legibleOnDark(colorScheme == .dark) }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    detailHeader
                    infoSection
                    catalogSection
                }
                .padding(.horizontal, 18)
                .padding(.bottom, 32)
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
                            .labelStyle(.titleAndIcon)
                    }
                }
            }
            .task(id: book.id) { await vm.load(book: book) }
            .navigationDestination(isPresented: $showFullCatalog) {
                DetailCatalogView(book: book, document: vm.document) { selection in
                    pendingReaderTarget = LocalReaderTarget(book: book,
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
            .sheet(isPresented: $showCoverSearch) {
                BookCoverSearchView(book: book)
                    .environmentObject(appSettings)
            }
        }
        .tint(accent)
    }

    private var detailHeader: some View {
        BookDetailHeader(book: book,
                         statusText: "本地",
                         formatText: vm.info?.formatText,
                         summary: vm.summary,
                         isLoadingSummary: vm.isLoadingCatalog,
                         accent: accent,
                         themeText: themeText,
                         summaryExpanded: $summaryExpanded,
                         onCoverTap: { showCoverSearch = true }) {
            EmptyView()
        }
    }

    // MARK: - 详细信息

    private var infoSection: some View {
        card {
            Text("书籍信息")
                .font(.system(size: 13, weight: .semibold))

            if let info = vm.info {
                progressRow(info)
                Divider().opacity(0.5)
                infoRow("文件大小", info.fileSizeText)
                infoRow("章节数量", vm.isLoadingCatalog ? "读取中…" : info.chapterCountText)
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

    // MARK: - 目录（只展示首末章）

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

            if let info = vm.info {
                if vm.isLoadingCatalog {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("正在读取目录…")
                            .font(.system(size: 12.5))
                            .foregroundStyle(.secondary)
                    }
                } else if info.chapterCountText == BookDetailInfo.noChapters {
                    Text(BookDetailInfo.noCatalog)
                        .font(.system(size: 12.5))
                        .foregroundStyle(.secondary)
                } else {
                    chapterRow("首章", info.firstChapterText)
                    chapterRow("最新章", info.lastChapterText)
                }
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

    // MARK: - 卡片容器

    private func card<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 11) {
            content()
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassSurface(corner: 18)
    }
}

private struct LocalReaderTarget: Identifiable {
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
