import Foundation

struct QidianChapterReference: Codable, Hashable, Sendable {
    let bookID: String
    let chapterID: String

    var key: String { "\(bookID):\(chapterID)" }

    var chapterPageURL: URL {
        URL(string: "https://www.qidian.com/chapter/\(bookID)/\(chapterID)/")!
    }

    var referer: String { chapterPageURL.absoluteString }

    static func resolve(link: RemoteBookLink,
                        chapterHref: String?) -> QidianChapterReference? {
        resolve(bookURL: link.bookURL,
                chapterURL: chapterHref,
                baseURL: link.sourceURL)
    }

    static func resolve(bookURL: String,
                        chapterURL: String?,
                        baseURL: String? = nil) -> QidianChapterReference? {
        guard let chapter = absoluteURL(chapterURL, base: baseURL),
              let host = chapter.host?.lowercased(),
              isQidianHost(host) else { return nil }
        let chapterIDs = ids(in: chapter)
        guard let chapterID = chapterIDs.chapter else { return nil }

        let book = absoluteURL(bookURL, base: baseURL)
        let bookID = book.flatMap { url -> String? in
            guard let host = url.host?.lowercased(), isQidianHost(host) else { return nil }
            return ids(in: url).book
        }

        let resolvedBookID: String
        if let chapterBookID = chapterIDs.book {
            if let bookID, bookID != chapterBookID { return nil }
            resolvedBookID = chapterBookID
        } else if let bookID {
            resolvedBookID = bookID
        } else {
            return nil
        }
        return QidianChapterReference(bookID: resolvedBookID, chapterID: chapterID)
    }

    private static func absoluteURL(_ raw: String?, base: String?) -> URL? {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else { return nil }
        if raw.hasPrefix("//"), let url = URL(string: "https:" + raw) {
            return url
        }
        if let url = URL(string: raw), url.scheme != nil {
            return url
        }
        guard let baseURL = base.flatMap(URL.init(string:)) else { return nil }
        return URL(string: raw, relativeTo: baseURL)?.absoluteURL
    }

    private static func isQidianHost(_ host: String) -> Bool {
        host == "qidian.com" || host.hasSuffix(".qidian.com")
    }

    private static func ids(in url: URL) -> (book: String?, chapter: String?) {
        let parts = url.pathComponents.filter { $0 != "/" && !$0.isEmpty }
        var bookID: String?
        var chapterID: String?
        if let bookIndex = parts.firstIndex(where: { $0 == "book" || $0 == "info" }),
           parts.indices.contains(bookIndex + 1),
           isNumeric(parts[bookIndex + 1]) {
            bookID = parts[bookIndex + 1]
        }
        if let chapterIndex = parts.firstIndex(of: "chapter") {
            let numbers = parts[(chapterIndex + 1)...].filter(isNumeric)
            if numbers.count >= 2 {
                bookID = numbers[0]
                chapterID = numbers[1]
            } else if numbers.count == 1 {
                chapterID = numbers[0]
            }
        }
        return (bookID, chapterID)
    }

    private static func isNumeric(_ value: String) -> Bool {
        !value.isEmpty && value.allSatisfy(\.isNumber)
    }
}
