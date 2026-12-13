import SwiftUI

/// 远程书籍的完整目录。
///
/// 详情页只放「第一章 + 最新一章」两行，完整目录在这里按需展开：
/// 支持筛选、标出上次读到的一章，点任意章节直接进正文。
/// 入架与打开阅读器仍由详情页负责，这里只回传章节索引。
struct RemoteCatalogSheet: View {
    let chapters: [RemoteChapter]
    /// 书架里记录的当前章节（`RemoteChapter.id`）；对不上就不标，绝不猜。
    var currentChapterKey: String?
    var onSelect: (Int) -> Void

    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var appSettings: AppSettings
    @Environment(\.colorScheme) private var colorScheme

    private var accent: Color { Color(hex: appSettings.appAccentHex) }
    private var themeText: Color { accent.legibleOnDark(colorScheme == .dark) }

    var body: some View {
        NavigationStack {
            CatalogList(entries: DetailCatalogLoader.entries(from: chapters),
                        currentKey: currentChapterKey,
                        currentIndex: nil,
                        accent: themeText,
                        cachedChapterIndexes: nil,
                        searchPrompt: "筛选章节") { entry in
                guard let index = entry.chapterIndex else { return }
                onSelect(index)
                dismiss()
            }
            .navigationTitle("目录")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("关闭") { dismiss() }
                }
            }
        }
        .tint(themeText)
    }
}
