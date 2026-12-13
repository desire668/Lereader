import SwiftUI

/// 阅读器统一入口：按书籍类型分流到漫画或小说阅读器。
///
/// 设计目标：**小说链路零改动**。
/// 所有原本直接 `ReaderContainerView(book:)` 的入口都改成走这里，
/// 内部只在「确认是漫画」时才转向 `ComicReaderView`，其余情况
/// 原样构造 `ReaderContainerView`，参数与行为完全一致。
///
/// 判定依据见 `RemoteBookLink.resolvedIsComic(sources:)`：
/// 入架时记录的 `isComic` 优先，旧数据回退到当前书源类型。
struct ReaderLauncher: View {
    let book: Book
    var startChapter: Int? = nil
    /// 远程章节稳定 ID；与 `startChapter` 同时传入时优先按 ID 定位。
    var startChapterKey: String? = nil
    var startOffset: Int? = nil

    @StateObject private var store = BookSourceStore.shared

    private var link: RemoteBookLink? { book.remoteLink }

    /// 是否漫画：本地 TXT / EPUB 永远是小说。
    private var isComic: Bool {
        guard book.isRemote, let link else { return false }
        return link.resolvedIsComic(sources: store.sources)
    }

    /// 漫画需要的书源对象（找不到就退回小说链路，由它给出「书源已删除」提示）。
    private var comicSource: BookSource? {
        guard let link else { return nil }
        return link.source(in: store.sources)
    }

    var body: some View {
        if isComic, let link, let source = comicSource {
            ComicReaderView(book: book,
                            link: link,
                            source: source,
                            startChapter: startChapter,
                            startChapterKey: startChapterKey)
        } else {
            ReaderContainerView(book: book,
                                startChapter: startChapter,
                                startChapterKey: startChapterKey,
                                startOffset: startOffset)
        }
    }
}
