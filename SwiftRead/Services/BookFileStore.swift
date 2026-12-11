import Foundation
import UIKit

enum BookFileStore {
    static func storedURL(for book: Book) -> URL {
        AppPaths.library.appendingPathComponent(book.storedFileName)
    }

    static func coverURL(for book: Book) -> URL? {
        guard let name = book.coverFileName else { return nil }
        let url = AppPaths.covers.appendingPathComponent(name)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    static func destinationURL(bookID: UUID, format: BookFormat) -> URL {
        AppPaths.library.appendingPathComponent("\(bookID.uuidString).\(format.fileExtension)")
    }

    static func saveCover(_ image: UIImage, bookID: UUID) -> String? {
        guard let data = image.jpegData(compressionQuality: 0.9) else { return nil }
        let name = "\(bookID.uuidString).jpg"
        let url = AppPaths.covers.appendingPathComponent(name)
        do {
            try data.write(to: url, options: .atomic)
            return name
        } catch {
            return nil
        }
    }

    static func saveCoverData(_ data: Data, bookID: UUID) -> String? {
        guard let image = UIImage(data: data) else { return nil }
        return saveCover(image, bookID: bookID)
    }

    static func deleteFiles(for book: Book) {
        // 远程书籍没有本地文件；记录里的文件名不合法（空名/带路径/越界）时一律放弃，
        // 绝不允许把整个书库目录连同其他书籍的文件一起删掉。
        if let fileURL = BookFilePathSafety.storedFileDeletionURL(storedFileName: book.storedFileName,
                                                                  isRemote: book.isRemote) {
            try? FileManager.default.removeItem(at: fileURL)
        }
        if let cover = BookFilePathSafety.coverDeletionURL(coverFileName: book.coverFileName ?? "") {
            try? FileManager.default.removeItem(at: cover)
        }
        TXTIndexStore.remove(bookID: book.id)
        ChapterLayoutStore.remove(bookID: book.id)
        RemoteCatalogStore.remove(bookID: book.id)
        ComicReaderPreferences.shared.clearPosition(bookID: book.id)
        if let link = book.remoteLink {
            RemoteChapterCacheDisk.remove(link: link)
            // 漫画图片缓存按「书源 + 漫画 ID」分目录，删书时一并清掉，
            // 否则长漫画的几十上百张图会长期占着磁盘。
            if let comicID = ComicSourceKind.comicID(fromBookURL: link.bookURL) {
                ComicImageLoader.shared.removeDiskCache(sourceURL: link.sourceURL, comicID: comicID)
            }
        }
    }
}

@MainActor
enum BookDocumentFactory {
    static func makeDocument(for book: Book) async throws -> BookDocument {
        // 远程书籍没有本地文件，必须在检查文件之前分流，否则会被判成「文件已删除」。
        if book.isRemote {
            guard let link = book.remoteLink else {
                throw RemoteReadError.sourceMissing(book.title)
            }
            return try await RemoteBookDocument.open(bookID: book.id,
                                                     title: book.title,
                                                     link: link)
        }
        let url = BookFileStore.storedURL(for: book)
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw BookDocumentError.fileNotFound
        }
        switch book.format {
        case .txt:
            return try await TXTDocument.open(bookID: book.id,
                                              url: url,
                                              title: book.title,
                                              author: book.author,
                                              cachedIndex: TXTIndexStore.load(bookID: book.id))
        case .epub:
            return try EPUBDocument(bookID: book.id,
                                    url: url,
                                    fallbackTitle: book.title,
                                    fallbackAuthor: book.author)
        case .remote:
            // 上面已处理；保留分支是为了让新增格式在编译期被检查到。
            throw RemoteReadError.sourceMissing(book.title)
        }
    }
}
