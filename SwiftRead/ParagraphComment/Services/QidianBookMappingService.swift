import Foundation

protocol QidianBookMappingTransport: Sendable {
    func searchBooks(query: String, timeout: TimeInterval) async throws -> [QidianBookCandidate]
    func loadCatalog(bookID: String,
                     title: String,
                     author: String,
                     timeout: TimeInterval) async throws -> QidianBookCatalog
}

protocol ParagraphCommentBookMappingResolving: Sendable {
    func resolveChapter(bookTitle: String,
                        author: String,
                        chapterTitle: String,
                        chapterIndex: Int,
                        timeout: TimeInterval) async throws -> QidianChapterReference?
    func cancelAll() async
}

typealias QidianBookMappingResolving = ParagraphCommentBookMappingResolving

actor QidianBookMappingService: QidianBookMappingResolving {
    static let shared = QidianBookMappingService(transport: QidianWebBookMappingTransport())

    private struct InFlight {
        let token: UUID
        let task: Task<QidianChapterReference?, Error>
    }

    private let transport: any QidianBookMappingTransport
    private let cache: QidianBookMappingCache
    private var tasks: [String: InFlight] = [:]

    init(transport: any QidianBookMappingTransport,
         cache: QidianBookMappingCache = .shared) {
        self.transport = transport
        self.cache = cache
    }

    func resolveChapter(bookTitle: String,
                        author: String,
                        chapterTitle: String,
                        chapterIndex: Int,
                        timeout: TimeInterval = 20) async throws -> QidianChapterReference? {
        let titleKey = ParagraphCommentMatcher.normalize(bookTitle)
        guard !titleKey.isEmpty else { return nil }
        let queryKey = "\(titleKey)|\(ParagraphCommentMatcher.normalize(author))"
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
                                transport: any QidianBookMappingTransport,
                                cache: QidianBookMappingCache) async throws -> QidianChapterReference? {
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
        var catalog = await cache.loadCatalog(bookID: candidate.bookID)
        if catalog == nil {
            catalog = try await transport.loadCatalog(bookID: candidate.bookID,
                                                      title: candidate.title,
                                                      author: candidate.author,
                                                      timeout: timeout)
            if let catalog {
                await cache.saveCatalog(catalog)
            }
        }
        guard let catalog,
              let chapter = QidianChapterTitleMatcher.select(from: catalog,
                                                             chapterTitle: chapterTitle,
                                                             chapterIndex: chapterIndex) else {
            return nil
        }
        return QidianChapterReference(bookID: candidate.bookID,
                                      chapterID: chapter.chapterID)
    }
}

struct QidianWebBookMappingTransport: QidianBookMappingTransport {
    func searchBooks(query: String,
                     timeout: TimeInterval) async throws -> [QidianBookCandidate] {
        let encoded = query.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? query
        var components = URLComponents()
        components.scheme = "https"
        components.host = "www.qidian.com"
        components.percentEncodedPath = "/so/\(encoded).html"
        guard let url = components.url else {
            throw ParagraphCommentAPIError.invalidResponse
        }
        let script = """
        (function () {
          try {
            var map = {};
            var links = document.querySelectorAll('a[href*="/book/"]');
            for (var i = 0; i < links.length; i++) {
              var link = links[i];
              var href = link.getAttribute('href') || '';
              var match = href.match(/\\/book\\/(\\d+)/);
              if (!match) { continue; }
              var id = match[1];
              var text = (link.textContent || '').trim()
                .replace(/在线阅读$/, '').trim();
              if (!text || text.length > 80
                  || /^(书籍详情|加入书架|最新章节|目录)$/.test(text)) { continue; }
              var box = link;
              var author = '';
              for (var depth = 0; depth < 6 && box; depth++, box = box.parentElement) {
                var authorLink = box.querySelector('a[href*="/author/"]');
                if (authorLink) {
                  author = (authorLink.textContent || '').trim();
                  break;
                }
              }
              var existing = map[id];
              if (!existing || text.length < existing.title.length) {
                map[id] = { bookID: id, title: text,
                  author: author || (existing ? existing.author : '') };
              } else if (!existing.author && author) {
                existing.author = author;
              }
            }
            var items = [];
            for (var key in map) { if (map.hasOwnProperty(key)) { items.push(map[key]); } }
            return JSON.stringify({ items: items });
          } catch (e) {
            return JSON.stringify({ items: [], error: String(e) });
          }
        })()
        """
        let raw = try await run(script: script, url: url, timeout: timeout)
        let payload = try JSONDecoder().decode(SearchPayload.self, from: Data(raw.utf8))
        if let error = payload.error, !error.isEmpty {
            throw ParagraphCommentAPIError.network(error)
        }
        return payload.items
    }

    func loadCatalog(bookID: String,
                     title: String,
                     author: String,
                     timeout: TimeInterval) async throws -> QidianBookCatalog {
        guard let url = URL(string: "https://www.qidian.com/book/\(bookID)/catalog/") else {
            throw ParagraphCommentAPIError.invalidResponse
        }
        let script = """
        (function () {
          try {
            var bookID = \(quoted(bookID));
            var seen = {};
            var items = [];
            var links = document.querySelectorAll('a[href*="/chapter/' + bookID + '/"]');
            for (var i = 0; i < links.length; i++) {
              var link = links[i];
              var href = link.getAttribute('href') || '';
              var match = href.match(/\\/chapter\\/[^\\/]+\\/(\\d+)/);
              if (!match) { continue; }
              var chapterID = match[1];
              var text = (link.textContent || '').trim();
              if (!text || text.length > 160 || seen[chapterID]) { continue; }
              seen[chapterID] = true;
              items.push({ chapterID: chapterID, title: text, index: items.length });
            }
            return JSON.stringify({ items: items });
          } catch (e) {
            return JSON.stringify({ items: [], error: String(e) });
          }
        })()
        """
        let raw = try await run(script: script, url: url, timeout: timeout)
        let payload = try JSONDecoder().decode(CatalogPayload.self, from: Data(raw.utf8))
        if let error = payload.error, !error.isEmpty {
            throw ParagraphCommentAPIError.network(error)
        }
        return QidianBookCatalog(bookID: bookID,
                                 title: title,
                                 author: author,
                                 chapters: payload.items)
    }

    private struct SearchPayload: Decodable {
        let items: [QidianBookCandidate]
        let error: String?
    }

    private struct CatalogPayload: Decodable {
        let items: [QidianCatalogChapter]
        let error: String?
    }

    private func run(script: String,
                     url: URL,
                     timeout: TimeInterval) async throws -> String {
        let page: WebContextRenderedPage
        do {
            page = try await WebContextService.shared.renderPage(
                urlString: url.absoluteString,
                source: nil,
                headers: desktopHeaders,
                timeout: timeout,
                settleTimeout: min(4, timeout),
                script: script,
                sessionKey: "paragraph-comments:qidian")
        } catch is CancellationError {
            throw ParagraphCommentAPIError.cancelled
        } catch let error as WebContextError {
            switch error {
            case .verificationRequired:
                throw ParagraphCommentAPIError.browserVerificationRequired
            default:
                let text = error.localizedDescription
                if text.localizedCaseInsensitiveContains("超时") {
                    throw ParagraphCommentAPIError.timeout
                }
                throw ParagraphCommentAPIError.network(text)
            }
        } catch {
            throw ParagraphCommentAPIError.network(error.localizedDescription)
        }
        let result = page.scriptResult?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !result.isEmpty else {
            throw ParagraphCommentAPIError.invalidResponse
        }
        return result
    }

    private var desktopHeaders: [String: String] {
        [
            "Accept": "text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8",
            "Accept-Language": "zh-CN,zh;q=0.9",
            "User-Agent": "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) "
                + "AppleWebKit/537.36 (KHTML, like Gecko) "
                + "Chrome/135.0.0.0 Safari/537.36"
        ]
    }

    private func quoted(_ value: String) -> String {
        guard let data = try? JSONEncoder().encode(value),
              let text = String(data: data, encoding: .utf8) else {
            return "\"\""
        }
        return text
    }
}
