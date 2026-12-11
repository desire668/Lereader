import SwiftUI
import SwiftData

/// 书签聚合页：汇总所有书籍的书签，支持筛选、排序、跳转与删除。
struct BookmarksView: View {
    @EnvironmentObject private var themeManager: ThemeManager
    @EnvironmentObject private var appSettings: AppSettings
    @Environment(\.modelContext) private var context

    @Query(sort: \Bookmark.createdAt, order: .reverse) private var bookmarks: [Bookmark]
    @Query(sort: \Highlight.createdAt, order: .reverse) private var highlights: [Highlight]
    @Query private var books: [Book]

    @State private var filterBookID: UUID?
    @State private var ascending = false
    @State private var mode: CollectionMode = .bookmarks
    @State private var readerTarget: BookmarkReaderTarget?
    @State private var deleteTarget: Bookmark?
    @State private var deleteNoteTarget: Highlight?
    @State private var alertMessage: String?

    private enum CollectionMode: String, CaseIterable, Identifiable {
        case bookmarks = "书签"
        case notes = "笔记"
        var id: String { rawValue }
    }

    private var notes: [Highlight] {
        highlights.filter { !$0.note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }

    private var bookMap: [UUID: Book] {
        Dictionary(uniqueKeysWithValues: books.map { ($0.id, $0) })
    }

    private var booksWithItems: [Book] {
        let ids = Set(bookmarks.map(\.bookID)).union(notes.map(\.bookID))
        return books.filter { ids.contains($0.id) }
            .sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    }

    private var visibleBookmarks: [Bookmark] {
        var result = bookmarks
        if let filterBookID {
            result = result.filter { $0.bookID == filterBookID }
        }
        result.sort { ascending ? $0.createdAt < $1.createdAt : $0.createdAt > $1.createdAt }
        return result
    }

    private var visibleNotes: [Highlight] {
        var result = notes
        if let filterBookID {
            result = result.filter { $0.bookID == filterBookID }
        }
        result.sort { ascending ? $0.createdAt < $1.createdAt : $0.createdAt > $1.createdAt }
        return result
    }

    var body: some View {
        NavigationStack {
            ZStack {
                // 与设置页一致的系统分组背景，深色模式下为纯黑。
                Color(uiColor: .systemGroupedBackground)
                    .ignoresSafeArea()

                content
            }
            .navigationTitle("书签与笔记")
            .navigationBarTitleDisplayMode(.large)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Picker("按书籍筛选", selection: $filterBookID) {
                            Text("全部书籍").tag(UUID?.none)
                            ForEach(booksWithItems) { book in
                                Text(book.title).tag(Optional(book.id))
                            }
                        }
                        Picker("时间排序", selection: $ascending) {
                            Text("最新优先").tag(false)
                            Text("最早优先").tag(true)
                        }
                    } label: {
                        Image(systemName: "line.3.horizontal.decrease.circle")
                    }
                    .accessibilityLabel("筛选与排序")
                }
            }
            .confirmationDialog(deleteTarget == nil ? "删除书签" : "删除这条书签？",
                                isPresented: Binding(get: { deleteTarget != nil },
                                                     set: { if !$0 { deleteTarget = nil } }),
                                titleVisibility: .visible) {
                Button("删除", role: .destructive) {
                    if let bookmark = deleteTarget {
                        delete(bookmark)
                    }
                    deleteTarget = nil
                }
                Button("取消", role: .cancel) { deleteTarget = nil }
            } message: {
                Text(deleteTarget?.previewText ?? "")
            }
            .confirmationDialog(deleteNoteTarget == nil ? "删除笔记" : "删除这条笔记？",
                                isPresented: Binding(get: { deleteNoteTarget != nil },
                                                     set: { if !$0 { deleteNoteTarget = nil } }),
                                titleVisibility: .visible) {
                Button("删除", role: .destructive) {
                    if let note = deleteNoteTarget {
                        delete(note)
                    }
                    deleteNoteTarget = nil
                }
                Button("取消", role: .cancel) { deleteNoteTarget = nil }
            } message: {
                Text(deleteNoteTarget?.note ?? "")
            }
            .alert("提示", isPresented: Binding(get: { alertMessage != nil },
                                              set: { if !$0 { alertMessage = nil } })) {
                Button("好") { alertMessage = nil }
            } message: {
                Text(alertMessage ?? "")
            }
            .fullScreenCover(item: $readerTarget) { target in
                ReaderLauncher(book: target.book,
                               startChapter: target.chapterIndex,
                               startOffset: target.location)
                    .environmentObject(themeManager)
                    .environmentObject(appSettings)
            }
        }
        .tint(Color(hex: appSettings.appAccentHex))
    }

    @ViewBuilder
    private var content: some View {
        if bookmarks.isEmpty && notes.isEmpty {
            emptyState
        } else {
            VStack(spacing: 0) {
                Picker("", selection: $mode) {
                    Text("书签 \(bookmarks.count)").tag(CollectionMode.bookmarks)
                    Text("笔记 \(notes.count)").tag(CollectionMode.notes)
                }
                .pickerStyle(.segmented)
                .padding(.horizontal, 16)
                .padding(.vertical, 8)

                switch mode {
                case .bookmarks:
                    if visibleBookmarks.isEmpty {
                        filteredEmpty(symbol: "bookmark.slash", text: "这本书还没有书签")
                    } else {
                        bookmarkList
                    }
                case .notes:
                    if visibleNotes.isEmpty {
                        filteredEmpty(symbol: "note.text", text: "这本书还没有笔记")
                    } else {
                        noteList
                    }
                }
            }
        }
    }

    private var bookmarkList: some View {
        List {
            ForEach(visibleBookmarks) { bookmark in
                row(bookmark)
                    .listRowBackground(Color(uiColor: .secondarySystemGroupedBackground))
                    .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                        Button(role: .destructive) {
                            deleteTarget = bookmark
                        } label: {
                            Label("删除", systemImage: "trash")
                        }
                    }
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
    }

    private var noteList: some View {
        List {
            ForEach(visibleNotes) { note in
                noteRow(note)
                    .listRowBackground(Color(uiColor: .secondarySystemGroupedBackground))
                    .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                        Button(role: .destructive) {
                            deleteNoteTarget = note
                        } label: {
                            Label("删除", systemImage: "trash")
                        }
                    }
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
    }

    private func filteredEmpty(symbol: String, text: String) -> some View {
        VStack(spacing: 10) {
            Image(systemName: symbol)
                .font(.system(size: 26, weight: .light))
                .foregroundStyle(.secondary)
            Text(text)
                .font(.system(size: 14))
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func row(_ bookmark: Bookmark) -> some View {
        Button {
            open(bookmark)
        } label: {
            VStack(alignment: .leading, spacing: 7) {
                HStack(spacing: 6) {
                    Text(bookMap[bookmark.bookID]?.title ?? "未知书籍")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(Color(hex: appSettings.appAccentHex))
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    Text(Self.dateFormatter.string(from: bookmark.createdAt))
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
                Text(bookmark.chapterTitle)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Text(bookmark.previewText.isEmpty ? "（无摘要）" : bookmark.previewText)
                    .font(.system(size: 14))
                    .foregroundStyle(.primary)
                    .lineLimit(3)
                    .multilineTextAlignment(.leading)
            }
            .padding(.vertical, 4)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .contextMenu {
            Button {
                open(bookmark)
            } label: {
                Label("跳转到书签", systemImage: "arrowshape.turn.up.right")
            }
            Button(role: .destructive) {
                deleteTarget = bookmark
            } label: {
                Label("删除书签", systemImage: "trash")
            }
        }
    }

    private func noteRow(_ note: Highlight) -> some View {
        Button {
            open(note)
        } label: {
            VStack(alignment: .leading, spacing: 7) {
                HStack(spacing: 6) {
                    Text(bookMap[note.bookID]?.title ?? "未知书籍")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(Color(hex: appSettings.appAccentHex))
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    Text(Self.dateFormatter.string(from: note.createdAt))
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
                Text(note.note)
                    .font(.system(size: 14))
                    .foregroundStyle(.primary)
                    .lineLimit(4)
                    .multilineTextAlignment(.leading)
                HStack(alignment: .top, spacing: 4) {
                    Image(systemName: "quote.opening")
                        .font(.system(size: 9))
                        .foregroundStyle(.tertiary)
                    Text(note.text)
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
                Text("第 \(note.chapterIndex + 1) 章")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
            }
            .padding(.vertical, 4)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .contextMenu {
            Button {
                open(note)
            } label: {
                Label("跳转到笔记", systemImage: "arrowshape.turn.up.right")
            }
            Button(role: .destructive) {
                deleteNoteTarget = note
            } label: {
                Label("删除笔记", systemImage: "trash")
            }
        }
    }

    private var emptyState: some View {
        VStack(spacing: 16) {
            ZStack {
                RoundedRectangle(cornerRadius: 24, style: .continuous)
                    .fill(Color.secondary.opacity(0.10))
                    .frame(width: 96, height: 96)
                Image(systemName: "bookmark")
                    .font(.system(size: 38, weight: .ultraLight))
                    .foregroundStyle(.secondary)
            }
            VStack(spacing: 6) {
                Text("还没有书签或笔记")
                    .font(.system(size: 18, weight: .semibold))
                Text("阅读时可添加书签或笔记\n它们会集中显示在这里")
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .lineSpacing(3)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func open(_ bookmark: Bookmark) {
        guard let book = bookMap[bookmark.bookID] else {
            alertMessage = "这本书已从书架删除，无法跳转。"
            return
        }
        readerTarget = BookmarkReaderTarget(book: book,
                                            chapterIndex: bookmark.chapterIndex,
                                            location: bookmark.location)
    }

    private func delete(_ bookmark: Bookmark) {
        context.delete(bookmark)
        try? context.save()
    }

    private func open(_ note: Highlight) {
        guard let book = bookMap[note.bookID] else {
            alertMessage = "这本书已从书架删除，无法跳转。"
            return
        }
        readerTarget = BookmarkReaderTarget(book: book,
                                            chapterIndex: note.chapterIndex,
                                            location: note.location)
    }

    private func delete(_ note: Highlight) {
        context.delete(note)
        try? context.save()
    }

    private static let dateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "yyyy/MM/dd HH:mm"
        return formatter
    }()
}

struct BookmarkReaderTarget: Identifiable {
    let id = UUID()
    let book: Book
    let chapterIndex: Int
    let location: Int
}
