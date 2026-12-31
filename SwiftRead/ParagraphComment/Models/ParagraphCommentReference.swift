import Foundation

enum ParagraphCommentProvider: String, Codable, Hashable, Sendable {
    case qidian
    case fanqie

    var displayName: String {
        switch self {
        case .qidian: return "起点"
        case .fanqie: return "番茄"
        }
    }
}

struct ParagraphCommentReference: Codable, Hashable, Sendable {
    let provider: ParagraphCommentProvider
    let bookID: String
    let chapterID: String

    init(provider: ParagraphCommentProvider = .qidian,
         bookID: String,
         chapterID: String) {
        self.provider = provider
        self.bookID = bookID
        self.chapterID = chapterID
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.provider = try container.decodeIfPresent(ParagraphCommentProvider.self,
                                                      forKey: .provider) ?? .qidian
        self.bookID = try container.decode(String.self, forKey: .bookID)
        self.chapterID = try container.decode(String.self, forKey: .chapterID)
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(provider, forKey: .provider)
        try container.encode(bookID, forKey: .bookID)
        try container.encode(chapterID, forKey: .chapterID)
    }

    private enum CodingKeys: String, CodingKey {
        case provider, bookID, chapterID
    }

    var key: String { "\(provider.rawValue):\(bookID):\(chapterID)" }

    var chapterPageURL: URL {
        switch provider {
        case .qidian:
            return URL(string: "https://www.qidian.com/chapter/\(bookID)/\(chapterID)/")!
        case .fanqie:
            return URL(string: "https://fanqienovel.com/reader/\(chapterID)")!
        }
    }

    var referer: String {
        switch provider {
        case .qidian:
            return chapterPageURL.absoluteString
        case .fanqie:
            return "https://fanqienovel.com/page/\(bookID)"
        }
    }

    static func resolve(link: RemoteBookLink,
                        chapterHref: String?) -> ParagraphCommentReference? {
        if let qidian = resolve(provider: .qidian,
                                bookURL: link.bookURL,
                                chapterURL: chapterHref,
                                baseURL: link.sourceURL) {
            return qidian
        }
        return resolve(provider: .fanqie,
                       bookURL: link.bookURL,
                       chapterURL: chapterHref,
                       baseURL: link.sourceURL)
    }

    static func resolve(bookURL: String,
                        chapterURL: String?,
                        baseURL: String? = nil) -> ParagraphCommentReference? {
        resolve(provider: .qidian,
                bookURL: bookURL,
                chapterURL: chapterURL,
                baseURL: baseURL)
    }

    static func resolve(provider: ParagraphCommentProvider,
                        bookURL: String,
                        chapterURL: String?,
                        baseURL: String? = nil) -> ParagraphCommentReference? {
        guard let chapter = absoluteURL(chapterURL, base: baseURL),
              let host = chapter.host?.lowercased() else { return nil }
        switch provider {
        case .qidian:
            return resolveQidian(bookURL: bookURL, chapter: chapter, host: host, baseURL: baseURL)
        case .fanqie:
            return resolveFanqie(bookURL: bookURL, chapter: chapter, host: host, baseURL: baseURL)
        }
    }

    private static func resolveQidian(bookURL: String,
                                      chapter: URL,
                                      host: String,
                                      baseURL: String?) -> ParagraphCommentReference? {
        guard isQidianHost(host) else { return nil }
        let chapterIDs = qidianIDs(in: chapter)
        guard let chapterID = chapterIDs.chapter else { return nil }

        let book = absoluteURL(bookURL, base: baseURL)
        let bookID = book.flatMap { url -> String? in
            guard let host = url.host?.lowercased(), isQidianHost(host) else { return nil }
            return qidianIDs(in: url).book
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
        return ParagraphCommentReference(provider: .qidian,
                                         bookID: resolvedBookID,
                                         chapterID: chapterID)
    }

    private static func resolveFanqie(bookURL: String,
                                      chapter: URL,
                                      host: String,
                                      baseURL: String?) -> ParagraphCommentReference? {
        guard isFanqieHost(host) else { return nil }
        let chapterIDs = fanqieIDs(in: chapter)
        guard let chapterID = chapterIDs.chapter else { return nil }

        let book = absoluteURL(bookURL, base: baseURL)
        let bookID = book.flatMap { url -> String? in
            guard let host = url.host?.lowercased(), isFanqieHost(host) else { return nil }
            return fanqieIDs(in: url).book
        }
        guard let bookID else { return nil }
        if let chapterBookID = chapterIDs.book, chapterBookID != bookID { return nil }
        return ParagraphCommentReference(provider: .fanqie,
                                         bookID: bookID,
                                         chapterID: chapterID)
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

    private static func isFanqieHost(_ host: String) -> Bool {
        host == "fanqienovel.com" || host.hasSuffix(".fanqienovel.com")
    }

    private static func qidianIDs(in url: URL) -> (book: String?, chapter: String?) {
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

    private static func fanqieIDs(in url: URL) -> (book: String?, chapter: String?) {
        let parts = url.pathComponents.filter { $0 != "/" && !$0.isEmpty }
        var bookID: String?
        var chapterID: String?
        if let index = parts.firstIndex(of: "page"),
           parts.indices.contains(index + 1),
           isNumeric(parts[index + 1]) {
            bookID = parts[index + 1]
        }
        if let index = parts.firstIndex(of: "reader"),
           parts.indices.contains(index + 1),
           isNumeric(parts[index + 1]) {
            chapterID = parts[index + 1]
        }
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        if bookID == nil {
            bookID = items.first(where: { $0.name == "bookId" || $0.name == "book_id" })?.value
        }
        if chapterID == nil {
            chapterID = items.first(where: { $0.name == "itemId" || $0.name == "item_id" })?.value
        }
        return (bookID.flatMap { isNumeric($0) ? $0 : nil },
                chapterID.flatMap { isNumeric($0) ? $0 : nil })
    }

    private static func isNumeric(_ value: String) -> Bool {
        !value.isEmpty && value.allSatisfy(\.isNumber)
    }
}

typealias QidianChapterReference = ParagraphCommentReference
