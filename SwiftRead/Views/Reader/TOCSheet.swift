import SwiftUI

struct TOCSheet: View {
    @ObservedObject var vm: ReaderViewModel
    let onSelect: (TOCItem) -> Void
    @EnvironmentObject private var appSettings: AppSettings
    @Environment(\.colorScheme) private var colorScheme

    private var accent: Color {
        Color(hex: appSettings.appAccentHex).legibleOnDark(colorScheme == .dark)
    }

    private var items: [TOCItem] {
        if let epub = vm.document as? EPUBDocument, !epub.toc.isEmpty {
            return epub.toc
        }
        return vm.chapters
            .filter { !$0.isContinuation }
            .map { TOCItem(title: $0.title, href: $0.href ?? "", level: $0.level, chapterIndex: $0.index) }
    }

    /// 阅读器统一目录模型：远程书带稳定章节 ID，本地书回退索引。
    private var entries: [CatalogEntry] {
        items.map { item in
            CatalogEntry(title: item.title,
                         level: item.level,
                         chapterIndex: item.chapterIndex,
                         chapterKey: item.chapterIndex.flatMap(vm.stableChapterKey(at:)),
                         href: item.href)
        }
    }

    private var currentKey: String? {
        vm.stableChapterKey(at: vm.currentChapter)
    }

    var body: some View {
        NavigationStack {
            CatalogList(entries: entries,
                        currentKey: currentKey,
                        currentIndex: vm.currentChapter,
                        accent: accent,
                        cachedChapterIndexes: vm.cachedChapterIndexes) { entry in
                guard let index = entry.chapterIndex else { return }
                onSelect(TOCItem(title: entry.title,
                                 href: entry.href,
                                 level: entry.level,
                                 chapterIndex: index))
            }
            .onAppear { Task { await vm.refreshTOCCacheStates() } }
            .navigationTitle("目录")
            .navigationBarTitleDisplayMode(.inline)
        }
        .tint(accent)
    }
}
