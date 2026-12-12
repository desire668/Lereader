import Foundation
import SwiftData

/// 把远程书籍落到书架的唯一入口。
///
/// 发现页的「加入书架」、后续的换源/批量收藏都应走这里，保证：
/// - 同一书源下的同一本书只保留一条；
/// - 封面存成本地文件，书架与阅读器都能离线显示；
/// - `remoteLinkData` 保存书源 URL 与请求对象，书源 ID 变化后仍能找回。
@MainActor
enum RemoteShelfService {
    /// 同一书源 + 同一书籍地址视为同一本。
    static func existing(source: BookSource, bookURL: String, context: ModelContext) -> Book? {
        let target = "\(source.sourceURL)#\(bookURL)"
        let descriptor = FetchDescriptor<Book>(predicate: #Predicate { $0.originRaw == "remote" })
        let all = (try? context.fetch(descriptor)) ?? []
        return all.first { $0.remoteLink?.shelfKey == target }
    }

    /// 书架中来自某个书源的远程书籍数量，用于删除前的范围提示。
    static func count(sourceURL: String, context: ModelContext) -> Int {
        let descriptor = FetchDescriptor<Book>(predicate: #Predicate { $0.originRaw == "remote" })
        let all = (try? context.fetch(descriptor)) ?? []
        return all.filter { $0.remoteLink?.sourceURL == sourceURL }.count
    }

    /// 书源改了名称或地址后，同步书架里引用的来源信息。
    ///
    /// 只改写 `RemoteBookLink` 里的来源字段：书籍地址与阅读进度保持不变，章节正文
    /// 会按新的「书源地址 + 书籍地址」缓存键重新取一次（旧缓存由缓存清理入口回收）。
    /// 不改的话，按 `sourceURL` 兜底解析会全部失效。
    static func migrateLinks(from old: BookSource, to new: BookSource, context: ModelContext) {
        guard old.sourceURL != new.sourceURL || old.name != new.name else { return }
        let descriptor = FetchDescriptor<Book>(predicate: #Predicate { $0.originRaw == "remote" })
        let all = (try? context.fetch(descriptor)) ?? []
        var changed = false
        for book in all {
            guard var link = book.remoteLink, link.sourceID == old.id else { continue }
            let previous = link
            link.sourceURL = new.sourceURL
            link.sourceName = new.name
            book.remoteLinkData = link.encoded()
            // 缓存目录按「书源地址 + 书籍地址」哈希，地址一换旧目录就再也没人引用它，
            // 删书时也只能清到新目录。这里顺手把旧目录删掉，避免缓存越积越多。
            if previous.sourceURL != link.sourceURL {
                RemoteChapterCacheDisk.remove(link: previous)
            }
            changed = true
        }
        if changed { try? context.save() }
    }

    /// 书源类型变更后，同步书架里已有书籍的 `isComic` 标记。
    ///
    /// 场景：用户把某书源手动改成漫画（或改回小说）后，之前入架的书还带着
    /// 旧的 `isComic`，打开时会进错阅读器。这里按新类型重写标记。
    ///
    /// 只动 `isComic`，不碰书籍地址、目录、进度、缓存 —— 类型变了不代表内容变了。
    static func syncComicFlag(for source: BookSource, kind: BookContentKind, context: ModelContext) {
        let descriptor = FetchDescriptor<Book>(predicate: #Predicate { $0.originRaw == "remote" })
        let all = (try? context.fetch(descriptor)) ?? []
        let expected = kind == .comic
        var changed = false
        for book in all {
            guard var link = book.remoteLink,
                  link.sourceID == source.id || link.sourceURL == source.sourceURL else { continue }
            guard link.isComic != expected else { continue }
            link.isComic = expected
            book.remoteLinkData = link.encoded()
            changed = true
        }
        if changed { try? context.save() }
    }

    @discardableResult
    static func add(book: RemoteBook,
                    detail: RemoteBookDetail?,
                    source: BookSource,
                    context: ModelContext) async -> Book? {
        if let existing = existing(source: source, bookURL: book.bookURL, context: context) {
            if let detail, existing.remoteChapterCount != detail.chapters.count {
                existing.remoteChapterCount = detail.chapters.count
                try? context.save()
            }
            return existing
        }

        let link = RemoteBookLink(book: book, source: source)
        let shelf = Book(title: detail?.name ?? book.name,
                         author: detail?.author ?? book.author,
                         publisher: source.name,
                         fileName: "",
                         storedFileName: "",
                         format: .remote,
                         identifier: book.bookURL,
                         origin: .remote)
        shelf.remoteLinkData = link.encoded()
        shelf.remoteChapterCount = detail?.chapters.count ?? 0
        context.insert(shelf)

        // 封面存本地：书架滚动与阅读器都不该为一张封面反复联网。
        let cover = detail?.coverURL.isEmpty == false ? (detail?.coverURL ?? "") : book.coverURL
        if !cover.isEmpty {
            let referer = book.bookURL.isEmpty ? source.sourceURL : book.bookURL
            if let image = await BookSourceImageLoader.shared.image(for: cover,
                                                                    sourceID: source.id,
                                                                    referer: referer),
               let name = BookFileStore.saveCover(image, bookID: shelf.id) {
                shelf.coverFileName = name
            }
        }
        do {
            try context.save()
            return shelf
        } catch {
            context.rollback()
            return nil
        }
    }
}
