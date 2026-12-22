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
        let transform = BookSourceMaintenance.domainReplacer(from: old.sourceURL,
                                                             to: new.sourceURL)
        let descriptor = FetchDescriptor<Book>(predicate: #Predicate { $0.originRaw == "remote" })
        let all = (try? context.fetch(descriptor)) ?? []
        var changed = false
        for book in all {
            guard var link = book.remoteLink, link.sourceID == old.id else { continue }
            let previous = link
            link.sourceURL = new.sourceURL
            link.sourceName = new.name
            // 书源换域名时，书籍地址 / 封面 / 请求规格里的旧域名一并迁走，
            // 否则已有书架书籍仍会请求旧域名。
            link.bookURL = transform(previous.bookURL)
            link.coverURL = transform(previous.coverURL)
            link.requestSpec = previous.requestSpec.map {
                BookSourceMaintenance.migratedRequestSpec($0, using: transform)
            }
            book.remoteLinkData = link.encoded()
            if book.identifier == previous.bookURL {
                book.identifier = link.bookURL
            }
            // 缓存目录按「书源地址 + 书籍地址」哈希，地址一换旧目录就再也没人引用它，
            // 删书时也只能清到新目录。这里顺手把旧目录删掉，避免缓存越积越多。
            if previous.sourceURL != link.sourceURL || previous.bookURL != link.bookURL {
                RemoteChapterCacheDisk.remove(link: previous)
            }
            migrateCatalogSnapshot(bookID: book.id, from: previous, to: link, transform: transform)
            changed = true
        }
        if changed { try? context.save() }
    }

    /// 迁移目录基线里记录的旧域名，保留离线目录可用性与章节请求规格。
    private static func migrateCatalogSnapshot(bookID: UUID,
                                               from oldLink: RemoteBookLink,
                                               to newLink: RemoteBookLink,
                                               transform: (String) -> String) {
        guard let snapshot = RemoteCatalogStore.load(bookID: bookID),
              snapshot.matches(link: oldLink) else { return }
        let entries = snapshot.entries.map { entry -> RemoteCatalogEntry in
            var updated = entry
            updated.url = transform(entry.url)
            updated.requestBody = entry.requestBody.map(transform)
            updated.requestSpec = entry.requestSpec.map {
                BookSourceMaintenance.migratedRequestSpec($0, using: transform)
            }
            return updated
        }
        let migrated = RemoteCatalogSnapshot(sourceURL: newLink.sourceURL,
                                             bookURL: newLink.bookURL,
                                             savedAt: snapshot.savedAt,
                                             entries: entries,
                                             chapterRequestsPersisted: snapshot.chapterRequestsPersisted)
        RemoteCatalogStore.save(migrated, bookID: bookID)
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
        let existing = existing(source: source, bookURL: book.bookURL, context: context)
        var link = existing?.remoteLink ?? RemoteBookLink(book: book, source: source)
        let previousLink = link
        if let detail {
            link.mergeMetadata(name: detail.name,
                               author: detail.author,
                               coverURL: detail.coverURL,
                               intro: detail.intro)
        }

        let shelf: Book
        var changed = existing == nil
        if let existing {
            shelf = existing
            shelf.title = link.bookName
            shelf.author = link.author
            shelf.publisher = source.name
        } else {
            shelf = Book(title: link.bookName,
                         author: link.author,
                         publisher: source.name,
                         fileName: "",
                         storedFileName: "",
                         format: .remote,
                         identifier: book.bookURL,
                         origin: .remote)
            context.insert(shelf)
        }

        let chapterCount = detail?.chapters.count ?? shelf.remoteChapterCount
        if shelf.remoteChapterCount != chapterCount {
            shelf.remoteChapterCount = chapterCount
            changed = true
        }

        // 封面存本地：书架滚动与阅读器都不该为一张封面反复联网。
        // 详情页给出的封面与搜索结果不同，或旧封面尚未落盘时重新下载。
        let coverURLChanged = previousLink.coverURL != link.coverURL
        let localCoverMissing = BookFileStore.coverURL(for: shelf) == nil
        if !link.coverURL.isEmpty,
           existing == nil || coverURLChanged || localCoverMissing {
            if let name = await downloadCover(link: link, source: source, bookID: shelf.id) {
                shelf.coverFileName = name
                CoverImageCache.clear()
                changed = true
            } else if coverURLChanged, !previousLink.coverURL.isEmpty {
                // 新地址暂时下载失败时保留旧地址，下次打开仍会识别到地址变化并重试。
                link.coverURL = previousLink.coverURL
            }
        }

        if previousLink != link || existing == nil {
            shelf.remoteLinkData = link.encoded()
            changed = true
        }
        if let detail, !detail.chapters.isEmpty {
            RemoteCatalogStore.recordIfAbsent(chapters: detail.chapters,
                                              link: link,
                                              bookID: shelf.id)
        }
        guard changed else { return shelf }
        do {
            try context.save()
            return shelf
        } catch {
            context.rollback()
            return nil
        }
    }

    /// 把详情页补全的元信息写回已有书架记录，供详情页打开时修复旧数据。
    ///
    /// 只补缺失或质量更好的字段，不清空已有封面和简介；封面地址变化时重新落盘。
    @discardableResult
    static func refreshMetadata(book: Book,
                                detail: RemoteBookDetail,
                                source: BookSource,
                                context: ModelContext) async -> Bool {
        guard var link = book.remoteLink else { return false }
        let previousLink = link
        link.mergeMetadata(name: detail.name,
                           author: detail.author,
                           coverURL: detail.coverURL,
                           intro: detail.intro)

        var changed = false
        let coverURLChanged = previousLink.coverURL != link.coverURL
        let localCoverMissing = BookFileStore.coverURL(for: book) == nil
        if !link.coverURL.isEmpty, coverURLChanged || localCoverMissing {
            if let name = await downloadCover(link: link, source: source, bookID: book.id) {
                book.coverFileName = name
                CoverImageCache.clear()
                changed = true
            } else if coverURLChanged, !previousLink.coverURL.isEmpty {
                link.coverURL = previousLink.coverURL
            }
        }

        if previousLink != link {
            book.remoteLinkData = link.encoded()
            changed = true
        }
        if book.title != link.bookName {
            book.title = link.bookName
            changed = true
        }
        if book.author != link.author {
            book.author = link.author
            changed = true
        }
        if book.publisher != source.name {
            book.publisher = source.name
            changed = true
        }
        guard changed else { return false }
        do {
            try context.save()
            return true
        } catch {
            return false
        }
    }

    /// 修复旧版本入架时被详情规则误写成「首页」「返回」等导航文案的书名。
    ///
    /// 只处理确实带有远程来源、且书名是导航文案的书；正常书名不会触发网络请求。
    /// 修复结果仍走 `refreshMetadata` 的合并规则，不会覆盖用户后来改过的书名。
    static func repairNavigationTitles(books: [Book],
                                       context: ModelContext) async {
        let targets = books.filter { book in
            guard book.isRemote, let link = book.remoteLink else { return false }
            // 两处都仍是导航文案才说明是旧数据；只要用户改过书架书名就不碰。
            return LegadoTextNormalizer.isNavigationLabel(link.bookName)
                && LegadoTextNormalizer.isNavigationLabel(book.title)
        }
        guard !targets.isEmpty else { return }

        for book in targets {
            guard !Task.isCancelled, let link = book.remoteLink,
                  let source = link.source(in: BookSourceStore.shared.sources) else { continue }
            guard let detail = try? await BookSourceService.shared.bookInfo(
                for: link.remoteBook,
                source: source
            ), !detail.name.isEmpty,
                !LegadoTextNormalizer.isNavigationLabel(detail.name) else {
                continue
            }
            _ = await refreshMetadata(book: book,
                                      detail: detail,
                                      source: source,
                                      context: context)
        }
    }

    private static func downloadCover(link: RemoteBookLink,
                                      source: BookSource,
                                      bookID: UUID) async -> String? {
        guard !link.coverURL.isEmpty else { return nil }
        let referer = link.bookURL.isEmpty ? source.sourceURL : link.bookURL
        guard let image = await BookSourceImageLoader.shared.image(for: link.coverURL,
                                                                    sourceID: source.id,
                                                                    referer: referer) else {
            return nil
        }
        return BookFileStore.saveCover(image, bookID: bookID)
    }
}
