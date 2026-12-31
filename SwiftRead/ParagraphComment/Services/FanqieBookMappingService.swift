import Foundation

protocol FanqieBookMappingTransport: Sendable {
    func searchBooks(query: String, timeout: TimeInterval) async throws -> [ParagraphCommentBookCandidate]
    func loadCatalog(bookID: String,
                     title: String,
                     author: String,
                     timeout: TimeInterval) async throws -> ParagraphCommentBookCatalog
}

actor FanqieBookMappingService: ParagraphCommentBookMappingResolving {
    static let shared = FanqieBookMappingService(transport: FanqieWebBookMappingTransport())

    private struct InFlight {
        let token: UUID
        let task: Task<ParagraphCommentReference?, Error>
    }

    private let transport: any FanqieBookMappingTransport
    private let cache: QidianBookMappingCache
    private var tasks: [String: InFlight] = [:]

    init(transport: any FanqieBookMappingTransport,
         cache: QidianBookMappingCache = .shared) {
        self.transport = transport
        self.cache = cache
    }

    func resolveChapter(bookTitle: String,
                        author: String,
                        chapterTitle: String,
                        chapterIndex: Int,
                        timeout: TimeInterval = 20) async throws -> ParagraphCommentReference? {
        let titleKey = ParagraphCommentMatcher.normalize(bookTitle)
        guard !titleKey.isEmpty else { return nil }
        let authorKey = ParagraphCommentMatcher.normalize(author)
        let queryKey = "fanqie|\(titleKey)|\(authorKey)"
        let taskKey = "\(queryKey)|\(chapterIndex)|\(ParagraphCommentMatcher.normalize(chapterTitle))"
        if let existing = tasks[taskKey] {
            let value = try await existing.task.value
            try Task.checkCancellation()
            return value
        }

        let token = UUID()
        let transport = self.transport
        let cache = self.cache
        let task = Task {
            try await Self.resolve(bookTitle: bookTitle,
                                   author: author,
                                   chapterTitle: chapterTitle,
                                   chapterIndex: chapterIndex,
                                   queryKey: queryKey,
                                   timeout: timeout,
                                   transport: transport,
                                   cache: cache)
        }
        tasks[taskKey] = InFlight(token: token, task: task)
        do {
            let value = try await task.value
            if tasks[taskKey]?.token == token { tasks[taskKey] = nil }
            try Task.checkCancellation()
            return value
        } catch {
            if tasks[taskKey]?.token == token { tasks[taskKey] = nil }
            throw error
        }
    }

    func cancelAll() {
        tasks.values.forEach { $0.task.cancel() }
        tasks.removeAll()
    }

    private static func resolve(bookTitle: String,
                                author: String,
                                chapterTitle: String,
                                chapterIndex: Int,
                                queryKey: String,
                                timeout: TimeInterval,
                                transport: any FanqieBookMappingTransport,
                                cache: QidianBookMappingCache) async throws -> ParagraphCommentReference? {
        try Task.checkCancellation()
        var candidate = await cache.loadCandidate(queryKey: queryKey)
        if candidate == nil {
            var results = try await transport.searchBooks(query: bookTitle, timeout: timeout)
            if results.isEmpty, !author.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                results = try await transport.searchBooks(query: "\(bookTitle) \(author)",
                                                          timeout: timeout)
            }
            candidate = QidianBookSelector.select(from: results,
                                                  bookTitle: bookTitle,
                                                  author: author)
            if let candidate {
                await cache.saveCandidate(candidate, queryKey: queryKey)
            }
        }
        guard let candidate else { return nil }

        try Task.checkCancellation()
        var catalog = await cache.loadCatalog(bookID: candidate.bookID, namespace: "fanqie")
        if catalog == nil {
            catalog = try await transport.loadCatalog(bookID: candidate.bookID,
                                                      title: candidate.title,
                                                      author: candidate.author,
                                                      timeout: timeout)
            if let catalog {
                await cache.saveCatalog(catalog, namespace: "fanqie")
            }
        }
        guard let catalog,
              let chapter = QidianChapterTitleMatcher.select(from: catalog,
                                                             chapterTitle: chapterTitle,
                                                             chapterIndex: chapterIndex) else {
            return nil
        }
        return ParagraphCommentReference(provider: .fanqie,
                                         bookID: candidate.bookID,
                                         chapterID: chapter.chapterID)
    }
}

struct FanqieWebBookMappingTransport: FanqieBookMappingTransport {
    private let http: any FanqieHTTPClient

    init(http: any FanqieHTTPClient = FanqieURLSessionClient()) {
        self.http = http
    }

    func searchBooks(query: String,
                     timeout: TimeInterval) async throws -> [ParagraphCommentBookCandidate] {
        var components = URLComponents()
        components.scheme = "https"
        components.host = "novel.snssdk.com"
        components.path = "/api/novel/channel/homepage/search/search/v1/"
        components.queryItems = [
            URLQueryItem(name: "aid", value: "1967"),
            URLQueryItem(name: "app_name", value: "novelapp"),
            URLQueryItem(name: "device_platform", value: "android"),
            URLQueryItem(name: "version_code", value: "57700"),
            URLQueryItem(name: "update_version_code", value: "57700"),
            URLQueryItem(name: "channel", value: "0"),
            URLQueryItem(name: "version_name", value: "5.7.7"),
            URLQueryItem(name: "q", value: query),
            URLQueryItem(name: "count", value: "10"),
            URLQueryItem(name: "offset", value: "0")
        ]
        guard let url = components.url else {
            throw ParagraphCommentAPIError.invalidResponse
        }
        let data = try await get(url: url,
                                 referer: "https://api.fanqiesdk.com/",
                                 timeout: timeout)
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let payload = object["data"] as? [String: Any] else {
            throw ParagraphCommentAPIError.invalidResponse
        }
        let items = (payload["ret_data"] as? [[String: Any]])
            ?? (payload["book_data"] as? [[String: Any]])
            ?? []
        var result: [ParagraphCommentBookCandidate] = []
        var seen = Set<String>()
        for item in items {
            guard let bookID = stringValue(item["book_id"] ?? item["id"]),
                  seen.insert(bookID).inserted else { continue }
            let title = stringValue(item["title"] ?? item["book_name"]) ?? ""
            let author = stringValue(item["author"]) ?? ""
            result.append(ParagraphCommentBookCandidate(bookID: bookID,
                                                        title: title,
                                                        author: author))
        }
        return result
    }

    func loadCatalog(bookID: String,
                     title: String,
                     author: String,
                     timeout: TimeInterval) async throws -> ParagraphCommentBookCatalog {
        guard let url = URL(string: "https://fanqienovel.com/api/reader/directory/detail?bookId=\(bookID)&enter_from=0") else {
            throw ParagraphCommentAPIError.invalidResponse
        }
        let data = try await get(url: url,
                                 referer: "https://fanqienovel.com/",
                                 timeout: timeout)
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let payload = object["data"] as? [String: Any] else {
            throw ParagraphCommentAPIError.invalidResponse
        }
        let volumes = payload["chapterListWithVolume"] as? [[Any]] ?? []
        var chapters: [ParagraphCommentCatalogChapter] = []
        for volume in volumes {
            for raw in volume {
                guard let item = raw as? [String: Any],
                      let itemID = stringValue(item["itemId"]),
                      !itemID.isEmpty else { continue }
                let chapterTitle = stringValue(item["title"]) ?? ""
                let index = intValue(item["realChapterOrder"]) ?? chapters.count
                chapters.append(ParagraphCommentCatalogChapter(chapterID: itemID,
                                                               title: chapterTitle,
                                                               index: index))
            }
        }
        return ParagraphCommentBookCatalog(bookID: bookID,
                                           title: title,
                                           author: author,
                                           chapters: chapters)
    }

    private func get(url: URL,
                     referer: String,
                     timeout: TimeInterval) async throws -> Data {
        var request = URLRequest(url: url)
        request.setValue(
            "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 "
                + "(KHTML, like Gecko) Chrome/126.0.0.0 Safari/537.36",
            forHTTPHeaderField: "User-Agent")
        request.setValue(referer, forHTTPHeaderField: "Referer")
        request.setValue("application/json, text/plain, */*", forHTTPHeaderField: "Accept")
        let data: Data
        let response: HTTPURLResponse
        do {
            (data, response) = try await http.data(for: request, timeout: timeout)
        } catch is CancellationError {
            throw ParagraphCommentAPIError.cancelled
        } catch let error as URLError where error.code == .timedOut {
            throw ParagraphCommentAPIError.timeout
        } catch {
            throw ParagraphCommentAPIError.network(error.localizedDescription)
        }
        guard response.statusCode == 200 else {
            throw ParagraphCommentAPIError.httpStatus(response.statusCode)
        }
        return data
    }

    private func stringValue(_ value: Any?) -> String? {
        if let string = value as? String { return string }
        if let number = value as? NSNumber { return number.stringValue }
        return nil
    }

    private func intValue(_ value: Any?) -> Int? {
        if let number = value as? NSNumber { return number.intValue }
        if let string = value as? String { return Int(string) }
        return nil
    }
}
