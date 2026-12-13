import SwiftUI
import SwiftData

/// 书架里远程书籍的详情页。
///
/// 只读：不写 `Book`、不改阅读进度。唯一的写操作发生在用户主动点「书籍来源」
/// 进入 M16 的换源流程，那里的事务、匹配与回滚都由既有实现负责。
struct RemoteShelfDetailView: View {
    @Bindable var book: Book

    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var context
    @EnvironmentObject private var appSettings: AppSettings

    @State private var info: BookDetailInfo?
    @State private var isLoadingCatalog = true
    @State private var summaryExpanded = false
    /// 打开半屏换源 Sheet（与阅读器「更多 - 换源」同一个界面）。
    @State private var showSourceSwitch = false
    /// 换源返回后自增，触发重新读取来源与目录。
    @State private var reloadToken = 0

    private var accent: Color { Color(hex: appSettings.appAccentHex) }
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
                    coverHeader
                    titleBlock
                    summarySection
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
            .task(id: reloadToken) { await load() }
            .sheet(isPresented: $showSourceSwitch) {
                RemoteBookSourceSearchSheet(book: book) {
                    reloadToken += 1
                }
                .environmentObject(appSettings)
            }
        }
        .tint(accent)
    }

    // MARK: - 封面

    private var coverHeader: some View {
        ZStack {
            if let image = CoverImageCache.image(for: book) {
                // 背景用同一张封面模糊铺底。
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
                    .frame(maxWidth: .infinity)
                    .frame(height: 238)
                    .clipped()
                    .blur(radius: 26, opaque: true)
                    .overlay(Color.black.opacity(0.22))

                // 前景保持原始比例完整显示，不拉伸、不裁切。
                Image(uiImage: image)
                    .resizable()
                    .scaledToFit()
                    .frame(maxHeight: 210)
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .shadow(color: .black.opacity(0.32), radius: 16, y: 8)
                    .padding(.vertical, 14)
            } else {
                BookCoverView(book: book)
                    .frame(width: 140, height: 210)
                    .padding(.vertical, 14)
                    .background(Color.black.opacity(0.06))
            }
        }
        .frame(maxWidth: .infinity)
        .frame(height: 238)
        .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
    }

    // MARK: - 标题

    private var titleBlock: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(book.title)
                .font(.system(size: 21, weight: .semibold))
                .lineSpacing(3)
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: 8) {
                Text(book.displayAuthor)
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)

                Text("在线")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(accent)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(accent.opacity(0.14), in: Capsule())
            }
        }
    }

    // MARK: - 简介

    private var summarySection: some View {
        card {
            Text("简介")
                .font(.system(size: 13, weight: .semibold))

            if let intro, !intro.isEmpty {
                Text(intro)
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
                    .lineSpacing(4)
                    .lineLimit(summaryExpanded ? nil : 4)
                    .animation(.easeInOut(duration: 0.2), value: summaryExpanded)

                if intro.count > 120 {
                    Button {
                        withAnimation(.easeInOut(duration: 0.22)) {
                            summaryExpanded.toggle()
                        }
                    } label: {
                        HStack(spacing: 3) {
                            Text(summaryExpanded ? "收起" : "展开")
                            Image(systemName: summaryExpanded ? "chevron.up" : "chevron.down")
                                .font(.system(size: 9, weight: .semibold))
                        }
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(accent)
                    }
                    .buttonStyle(.plain)
                }
            } else {
                Text(BookDetailInfo.noSummary)
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
            }

            // 类型兜底：自动识别不准时，用户可在此把这本书按小说 / 漫画打开。
            // 直接跟着简介放在同一张卡里，避免为一个小开关再开一张卡片。
            Divider().opacity(0.5)
            displayKindRow
        }
    }

    /// 手动指定这本书按文本还是漫画显示。
    ///
    /// 兜底入口：识别算法判错时用户能自己纠正，且改动会写回书源级覆盖
    /// （同一书源的其他书一起生效），不必逐本设置。
    private var displayKindRow: some View {
        HStack(spacing: 10) {
            Text("书籍类型")
                .font(.system(size: 13))

            Spacer(minLength: 8)

            Picker("", selection: displayKindBinding) {
                ForEach(BookContentKindOverride.allCases, id: \.self) { option in
                    Text(option.title).tag(option)
                }
            }
            .pickerStyle(.segmented)
            .frame(maxWidth: 210)
        }
    }

    /// 读写书源级的手动覆盖。
    ///
    /// 书源已被删除时退化为「只读」：没有书源对象就无处落库，
    /// 此时显示当前判定结果并禁用选择器，避免用户以为设置成功了。
    private var displayKindBinding: Binding<BookContentKindOverride> {
        Binding(
            get: {
                guard let source = currentSource else { return .auto }
                return BookSourceContentKindStore.shared.record(for: source).override
            },
            set: { newValue in
                guard let source = currentSource else { return }
                BookSourceContentKindStore.shared.setOverride(newValue, for: source)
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
        let text = link?.intro.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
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
            Text("目录")
                .font(.system(size: 13, weight: .semibold))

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
                Text("完整目录请在阅读器中查看")
                    .font(.system(size: 11))
                    .foregroundStyle(.tertiary)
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
            showSourceSwitch = true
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
        isLoadingCatalog = true

        // 目录优先用当前来源的本地快照；换源后快照还属于旧来源，必须重新取一次，
        // 否则详情页会显示上一家书源的章节名。
        let resolved = await RemoteShelfDetailLoader.resolve(book: book)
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
    }

    static func resolve(book: Book) async -> Resolved {
        let link = book.remoteLink
        if let snapshot = RemoteCatalogStore.load(bookID: book.id),
           !snapshot.entries.isEmpty,
           snapshot.sourceURL == link?.sourceURL {
            let titles = snapshot.entries.map(\.name)
            return Resolved(chapterCount: snapshot.count,
                            span: ChapterSpan.resolve(from: titles))
        }

        if let document = try? await BookDocumentFactory.makeDocument(for: book) {
            return Resolved(chapterCount: document.chapters.count,
                            span: ChapterSpan.resolve(from: document.catalogTitles))
        }

        return Resolved(chapterCount: book.remoteChapterCount,
                        span: ChapterSpan.Span(first: nil, last: nil))
    }
}
