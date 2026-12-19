import SwiftUI
import SwiftData

// MARK: - 远程详情

struct RemoteBookDetailView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var context
    @EnvironmentObject private var appSettings: AppSettings
    @Environment(\.colorScheme) private var colorScheme

    let book: RemoteBook
    let source: BookSource?

    @State private var detail: RemoteBookDetail?
    @State private var isLoading = true
    @State private var errorMessage: String?
    @State private var shelfBook: Book?
    @State private var readerTarget: ReaderOpenTarget?
    @State private var isPreparing = false
    @State private var notice: String?
    /// 完整目录
    @State private var showCatalog = false
    /// 目录里点了某一章，等 Sheet 收起后再入架 / 打开阅读器。
    @State private var pendingChapter: Int?

    private var accent: Color { Color(hex: appSettings.appAccentHex) }
    /// 深色模式下主题色发暗，目录按钮统一用提亮后的版本。
    private var themeText: Color { accent.legibleOnDark(colorScheme == .dark) }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    header
                    statusArea
                    actionArea
                    Text(LegadoTextNormalizer.normalizeIntro(detail?.intro ?? book.intro))
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                        .lineSpacing(3)
                    chapterPreview
                }
                .padding(18)
            }
            .navigationTitle("书籍详情")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
            .task {
                await load()
                shelfBook = findOnShelf()
            }
            .sheet(isPresented: $showCatalog, onDismiss: openPendingChapter) {
                RemoteCatalogSheet(chapters: detail?.chapters ?? [],
                                   currentChapterKey: shelfBook?.remoteChapterKey) { index in
                    pendingChapter = index
                }
                .environmentObject(appSettings)
            }
            .fullScreenCover(item: $readerTarget) { target in
                ReaderLauncher(book: target.book, startChapter: target.chapter)
            }
        }
        .tint(accent)
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 14) {
            RemoteCoverView(urlString: detail?.coverURL ?? book.coverURL, compact: true,
                            sourceID: book.sourceID, referer: book.bookURL)
                .frame(width: 92, height: 130)
            VStack(alignment: .leading, spacing: 6) {
                Text(detail?.name ?? book.name)
                    .font(.system(size: 18, weight: .semibold))
                Text(detail?.author ?? book.author)
                    .font(.system(size: 12.5))
                    .foregroundStyle(.secondary)
                if let kind = detail?.kind ?? Optional(book.kind), !kind.isEmpty {
                    Text(kind)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                }
                if let sourceName = source?.name {
                    Text("书源：\(sourceName)")
                        .font(.system(size: 11))
                        .foregroundStyle(.tertiary)
                }
                Spacer(minLength: 0)
            }
            Spacer(minLength: 0)
        }
    }

    @ViewBuilder
    private var statusArea: some View {
        if isLoading {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("正在读取详情…").font(.system(size: 12)).foregroundStyle(.secondary)
            }
        } else if let errorMessage {
            VStack(alignment: .leading, spacing: 6) {
                Text("详情加载失败").font(.system(size: 13, weight: .medium))
                Text(errorMessage).font(.system(size: 11.5)).foregroundStyle(.secondary)
                Button("重试") { Task { await load() } }
                    .font(.system(size: 12))
                    .foregroundStyle(accent)
            }
        }
        if let notice {
            Text(notice)
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
        }
    }

    private var actionArea: some View {
        HStack(spacing: 10) {
            if shelfBook != nil {
                Label("已在书架", systemImage: "checkmark.circle.fill")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            } else {
                Button {
                    Task { await addToShelf(openAfterAdd: false) }
                } label: {
                    Text(isPreparing ? "加入中…" : "加入书架")
                        .font(.system(size: 14, weight: .medium))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 9)
                }
                .buttonStyle(.bordered)
                .disabled(isPreparing)
            }

            Button {
                Task { await addToShelf(openAfterAdd: true) }
            } label: {
                Text("开始阅读")
                    .font(.system(size: 14, weight: .semibold))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 9)
            }
            .buttonStyle(.borderedProminent)
            .disabled(isPreparing || (detail?.chapters.isEmpty ?? true))
        }
    }

    @ViewBuilder
    private var chapterPreview: some View {
        if let chapters = detail?.chapters, !chapters.isEmpty {
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 8) {
                    Text("目录")
                        .font(.system(size: 13, weight: .semibold))
                    Spacer(minLength: 0)
                    // 章节数放在右侧按钮上，点开才是完整目录。
                    Button {
                        showCatalog = true
                    } label: {
                        HStack(spacing: 3) {
                            Text("共 \(chapters.count) 章")
                                .font(.system(size: 12))
                            Image(systemName: "chevron.right")
                                .font(.system(size: 9, weight: .semibold))
                        }
                        .foregroundStyle(themeText)
                        .padding(.vertical, 4)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("查看完整目录，共 \(chapters.count) 章")
                }
                .padding(.vertical, 2)

                chapterRow(index: 0, chapter: chapters[0], tag: "第一章")

                if chapters.count > 1 {
                    Divider().opacity(0.5)
                    chapterRow(index: chapters.count - 1,
                               chapter: chapters[chapters.count - 1],
                               tag: "最新")
                }
            }
            .padding(.top, 4)
        }
    }

    private func chapterRow(index: Int, chapter: RemoteChapter, tag: String) -> some View {
        Button {
            pendingChapter = index
            Task { await openChapter(index) }
        } label: {
            HStack(spacing: 8) {
                Text(tag)
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .fixedSize()
                    .frame(width: 34, alignment: .leading)
                Text(chapter.name)
                    .font(.system(size: 12.5))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Spacer(minLength: 6)
                Image(systemName: "chevron.right")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.tertiary)
            }
            .padding(.vertical, 9)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityHint("进入正文阅读该章")
    }

    private func load() async {
        isLoading = true
        errorMessage = nil
        guard let source else {
            isLoading = false
            return
        }
        do {
            detail = try await BookSourceService.shared.detail(for: book, source: source)
            isLoading = false
        } catch {
            isLoading = false
            errorMessage = error.localizedDescription
        }
    }

    // MARK: - 书架

    /// 书架里同一书源下的同一本书只保留一条；书源与书籍地址是唯一键。
    private func findOnShelf() -> Book? {
        guard let source else { return nil }
        return RemoteShelfService.existing(source: source, bookURL: book.bookURL, context: context)
    }

    private func addToShelf(openAfterAdd: Bool) async {
        guard !isPreparing else { return }
        if let existing = findOnShelf() {
            shelfBook = existing
            if openAfterAdd { readerTarget = ReaderOpenTarget(book: existing, chapter: nil) }
            return
        }
        guard let source else {
            notice = "找不到书源，无法加入书架。"
            return
        }
        isPreparing = true
        notice = nil
        defer { isPreparing = false }

        if let shelf = await RemoteShelfService.add(book: book, detail: detail,
                                                    source: source, context: context) {
            shelfBook = shelf
            if openAfterAdd { readerTarget = ReaderOpenTarget(book: shelf, chapter: nil) }
        } else {
            notice = "加入书架失败，请稍后重试。"
        }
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
        if let existing = findOnShelf() {
            shelfBook = existing
            readerTarget = ReaderOpenTarget(book: existing, chapter: index)
            return
        }
        guard let source else {
            notice = "找不到书源，无法打开正文。"
            return
        }
        isPreparing = true
        notice = nil
        defer { isPreparing = false }
        if let shelf = await RemoteShelfService.add(book: book, detail: detail,
                                                    source: source, context: context) {
            shelfBook = shelf
            readerTarget = ReaderOpenTarget(book: shelf, chapter: index)
        } else {
            notice = "加入书架失败，无法打开正文。"
        }
    }
}

/// 打开阅读器的目标：书籍 + 起始章节（nil 表示继续上次进度）。
private struct ReaderOpenTarget: Identifiable {
    let id = UUID()
    let book: Book
    let chapter: Int?
}
