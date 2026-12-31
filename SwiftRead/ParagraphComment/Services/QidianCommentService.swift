import Foundation

protocol ParagraphCommentTransport: Sendable {
    func loadChapter(_ reference: ParagraphCommentReference,
                     timeout: TimeInterval) async throws -> QidianChapterCommentPayload
    func loadComments(_ reference: ParagraphCommentReference,
                      segmentID: Int,
                      page: Int,
                      pageSize: Int,
                      timeout: TimeInterval) async throws -> ParagraphCommentPage
    func loadComments(_ reference: ParagraphCommentReference,
                      segmentID: Int,
                      cursor: String?,
                      page: Int,
                      pageSize: Int,
                      timeout: TimeInterval) async throws -> ParagraphCommentPage
}

extension ParagraphCommentTransport {
    func loadComments(_ reference: ParagraphCommentReference,
                      segmentID: Int,
                      cursor: String?,
                      page: Int,
                      pageSize: Int,
                      timeout: TimeInterval) async throws -> ParagraphCommentPage {
        try await loadComments(reference,
                               segmentID: segmentID,
                               page: page,
                               pageSize: pageSize,
                               timeout: timeout)
    }
}

typealias QidianCommentTransport = ParagraphCommentTransport

actor ParagraphCommentService {
    static let shared = ParagraphCommentService(transports: [
        .qidian: QidianWebCommentTransport(),
        .fanqie: FanqieWebCommentTransport()
    ])

    private struct InFlight<Value: Sendable> {
        let token: UUID
        let task: Task<Value, Error>
    }

    private let transports: [ParagraphCommentProvider: any ParagraphCommentTransport]
    private var chapterTasks: [String: InFlight<QidianChapterCommentPayload>] = [:]
    private var pageTasks: [String: InFlight<ParagraphCommentPage>] = [:]

    init(transport: any ParagraphCommentTransport,
         provider: ParagraphCommentProvider = .qidian) {
        self.transports = [provider: transport]
    }

    init(transports: [ParagraphCommentProvider: any ParagraphCommentTransport]) {
        self.transports = transports
    }

    func loadChapter(_ reference: ParagraphCommentReference,
                     timeout: TimeInterval = 15) async throws -> QidianChapterCommentPayload {
        let key = reference.key
        if let existing = chapterTasks[key] {
            let value = try await existing.task.value
            try Task.checkCancellation()
            return value
        }

        let token = UUID()
        guard let transport = transports[reference.provider] else {
            throw ParagraphCommentAPIError.unsupportedProvider
        }
        let task = Task {
            try await transport.loadChapter(reference, timeout: timeout)
        }
        chapterTasks[key] = InFlight(token: token, task: task)
        do {
            let value = try await task.value
            if chapterTasks[key]?.token == token { chapterTasks[key] = nil }
            try Task.checkCancellation()
            return value
        } catch {
            if chapterTasks[key]?.token == token { chapterTasks[key] = nil }
            throw error
        }
    }

    func loadComments(_ reference: ParagraphCommentReference,
                      segmentID: Int,
                      page: Int,
                      pageSize: Int,
                      cursor: String? = nil,
                      timeout: TimeInterval = 15) async throws -> ParagraphCommentPage {
        let safePage = max(1, page)
        let safeSize = max(1, pageSize)
        let key = "\(reference.key)|\(segmentID)|\(safePage)|\(safeSize)|\(cursor ?? "")"
        if let existing = pageTasks[key] {
            let value = try await existing.task.value
            try Task.checkCancellation()
            return value
        }

        let token = UUID()
        guard let transport = transports[reference.provider] else {
            throw ParagraphCommentAPIError.unsupportedProvider
        }
        let task = Task {
            try await transport.loadComments(reference,
                                             segmentID: segmentID,
                                             cursor: cursor,
                                             page: safePage,
                                             pageSize: safeSize,
                                             timeout: timeout)
        }
        pageTasks[key] = InFlight(token: token, task: task)
        do {
            let value = try await task.value
            if pageTasks[key]?.token == token { pageTasks[key] = nil }
            try Task.checkCancellation()
            return value
        } catch {
            if pageTasks[key]?.token == token { pageTasks[key] = nil }
            throw error
        }
    }

    func cancelChapter(_ reference: ParagraphCommentReference) {
        chapterTasks.removeValue(forKey: reference.key)?.task.cancel()
    }

    func cancelComments(_ reference: ParagraphCommentReference,
                        segmentID: Int,
                        page: Int,
                        pageSize: Int,
                        cursor: String? = nil) {
        let key = "\(reference.key)|\(segmentID)|\(max(1, page))|\(max(1, pageSize))|\(cursor ?? "")"
        pageTasks.removeValue(forKey: key)?.task.cancel()
    }

    func cancelAll() {
        chapterTasks.values.forEach { $0.task.cancel() }
        pageTasks.values.forEach { $0.task.cancel() }
        chapterTasks.removeAll()
        pageTasks.removeAll()
    }
}

typealias QidianCommentService = ParagraphCommentService

enum QidianCommentResponseParser {
    static func decodeSummary(_ data: Data) throws -> ParagraphCommentSection {
        let envelope: ParagraphCommentAPIEnvelope<ParagraphCommentSummaryData>
        do {
            envelope = try JSONDecoder().decode(
                ParagraphCommentAPIEnvelope<ParagraphCommentSummaryData>.self,
                from: data)
        } catch {
            throw ParagraphCommentAPIError.invalidResponse
        }
        try validate(envelope)
        guard let payload = envelope.data else {
            throw ParagraphCommentAPIError.invalidResponse
        }
        let summaries = payload.enableReview ? payload.list : []
        return ParagraphCommentSection(enableReview: payload.enableReview,
                                       summaries: summaries)
    }

    static func decodeList(_ data: Data) throws -> ParagraphCommentPage {
        let envelope: ParagraphCommentAPIEnvelope<ParagraphCommentListData>
        do {
            envelope = try JSONDecoder().decode(
                ParagraphCommentAPIEnvelope<ParagraphCommentListData>.self,
                from: data)
        } catch {
            throw ParagraphCommentAPIError.invalidResponse
        }
        try validate(envelope)
        guard let payload = envelope.data else {
            throw ParagraphCommentAPIError.invalidResponse
        }
        return ParagraphCommentPage(total: max(payload.total, payload.list.count),
                                    isEnd: payload.isEnd || payload.list.isEmpty,
                                    comments: payload.list)
    }

    private static func validate<T>(_ envelope: ParagraphCommentAPIEnvelope<T>) throws {
        guard let code = envelope.code else { return }
        guard code == 0 else {
            if code == 1403 {
                throw ParagraphCommentAPIError.csrfRequired
            }
            throw ParagraphCommentAPIError.api(code: code,
                                               message: envelope.msg ?? "")
        }
    }
}

struct QidianWebCommentTransport: QidianCommentTransport {
    func loadChapter(_ reference: QidianChapterReference,
                     timeout: TimeInterval) async throws -> QidianChapterCommentPayload {
        let summaryURL = try makeURL(path: "/webcommon/chapterreview/reviewsummary",
                                     query: [
                                        URLQueryItem(name: "bookId", value: reference.bookID),
                                        URLQueryItem(name: "chapterId", value: reference.chapterID)
                                     ])
        let script = chapterScript(apiURL: summaryURL)
        let result = try await run(script: script, reference: reference, timeout: timeout)
        guard let status = result.status else {
            throw ParagraphCommentAPIError.invalidResponse
        }
        guard status == 200 else {
            if status == 202 || status == 403 {
                throw ParagraphCommentAPIError.browserVerificationRequired
            }
            throw ParagraphCommentAPIError.httpStatus(status)
        }
        let body = result.body ?? ""
        let section: ParagraphCommentSection
        do {
            section = try QidianCommentResponseParser.decodeSummary(Data(body.utf8))
        } catch let error as ParagraphCommentAPIError where error == .csrfRequired {
            let retried = try await run(script: script,
                                        reference: reference,
                                        timeout: timeout,
                                        settleTimeout: 8)
            guard let status = retried.status else {
                throw ParagraphCommentAPIError.invalidResponse
            }
            guard status == 200 else {
                if status == 202 || status == 403 {
                    throw ParagraphCommentAPIError.browserVerificationRequired
                }
                throw ParagraphCommentAPIError.httpStatus(status)
            }
            section = try QidianCommentResponseParser.decodeSummary(
                Data((retried.body ?? "").utf8))
        }
        let paragraphs = (result.paragraphs ?? []).compactMap { item -> QidianSourceParagraph? in
            guard let segmentID = item.segmentID,
                  let text = item.text?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !text.isEmpty else { return nil }
            return QidianSourceParagraph(segmentID: segmentID,
                                         text: text,
                                         isTitle: item.isTitle ?? (segmentID == 0))
        }
        return QidianChapterCommentPayload(section: section,
                                           sourceParagraphs: paragraphs)
    }

    func loadComments(_ reference: QidianChapterReference,
                      segmentID: Int,
                      page: Int,
                      pageSize: Int,
                      timeout: TimeInterval) async throws -> ParagraphCommentPage {
        let listURL = try makeURL(path: "/webcommon/chapterreview/reviewlist",
                                  query: [
                                    URLQueryItem(name: "bookId", value: reference.bookID),
                                    URLQueryItem(name: "chapterId", value: reference.chapterID),
                                    URLQueryItem(name: "page", value: "\(max(1, page))"),
                                    URLQueryItem(name: "pageSize", value: "\(max(1, pageSize))"),
                                    URLQueryItem(name: "segmentId",
                                                 value: "\(segmentID == 0 ? -1 : segmentID)"),
                                    URLQueryItem(name: "type", value: "2")
                                  ])
        let script = requestScript(apiURL: listURL)
        let result = try await run(script: script, reference: reference, timeout: timeout)
        guard let status = result.status else {
            throw ParagraphCommentAPIError.invalidResponse
        }
        guard status == 200 else {
            if status == 202 || status == 403 {
                throw ParagraphCommentAPIError.browserVerificationRequired
            }
            throw ParagraphCommentAPIError.httpStatus(status)
        }
        do {
            return try QidianCommentResponseParser.decodeList(
                Data((result.body ?? "").utf8))
        } catch let error as ParagraphCommentAPIError where error == .csrfRequired {
            let retried = try await run(script: script,
                                        reference: reference,
                                        timeout: timeout,
                                        settleTimeout: 8)
            guard let status = retried.status else {
                throw ParagraphCommentAPIError.invalidResponse
            }
            guard status == 200 else {
                if status == 202 || status == 403 {
                    throw ParagraphCommentAPIError.browserVerificationRequired
                }
                throw ParagraphCommentAPIError.httpStatus(status)
            }
            return try QidianCommentResponseParser.decodeList(
                Data((retried.body ?? "").utf8))
        }
    }

    private struct ScriptResult: Decodable {
        let status: Int?
        let body: String?
        let paragraphs: [ScriptParagraph]?
        let error: String?
    }

    private struct ScriptParagraph: Decodable {
        let segmentID: Int?
        let text: String?
        let isTitle: Bool?
    }

    private func run(script: String,
                     reference: QidianChapterReference,
                     timeout: TimeInterval,
                     settleTimeout: TimeInterval = 4) async throws -> ScriptResult {
        let page: WebContextRenderedPage
        do {
            page = try await WebContextService.shared.renderPage(
                urlString: reference.chapterPageURL.absoluteString,
                source: nil,
                referer: reference.referer,
                headers: [
                    "Accept": "text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8",
                    "Accept-Language": "zh-CN,zh;q=0.9",
                    "User-Agent": "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) "
                        + "AppleWebKit/537.36 (KHTML, like Gecko) "
                        + "Chrome/135.0.0.0 Safari/537.36"
                ],
                timeout: timeout,
                settleTimeout: min(settleTimeout, timeout),
                script: script,
                sessionKey: "paragraph-comments:qidian")
        } catch is CancellationError {
            throw ParagraphCommentAPIError.cancelled
        } catch let error as WebContextError {
            switch error {
            case .verificationRequired:
                throw ParagraphCommentAPIError.browserVerificationRequired
            case .invalidPageURL, .blockedURL:
                throw ParagraphCommentAPIError.network(error.localizedDescription)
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
        let raw = page.scriptResult?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard let data = raw.data(using: .utf8),
              let result = try? JSONDecoder().decode(ScriptResult.self, from: data) else {
            throw ParagraphCommentAPIError.invalidResponse
        }
        if let error = result.error, !error.isEmpty {
            throw ParagraphCommentAPIError.network(error)
        }
        return result
    }

    private func chapterScript(apiURL: URL) -> String {
        """
        (function () {
          try {
            \(signedRequestFunction())
            var api = request(\(quoted(apiURL.absoluteString)));
            var paragraphs = [];
            var title = document.querySelector('h1[data-index]');
            if (title) {
              var clone = title.cloneNode(true);
              var reviews = clone.querySelectorAll('.review');
              for (var r = 0; r < reviews.length; r++) { reviews[r].remove(); }
              var titleText = (clone.textContent || '').trim();
              if (titleText) { paragraphs.push({ segmentID: 0, text: titleText, isTitle: true }); }
            }
            var main = document.querySelector('main[id^="c-"]') || document.querySelector('main.content');
            if (main) {
              var nodes = main.querySelectorAll('.content-text[data-index]');
              for (var i = 0; i < nodes.length; i++) {
                var node = nodes[i];
                var segment = parseInt(node.getAttribute('data-index') || '', 10);
                var text = (node.textContent || '').trim();
                if (!isNaN(segment) && text) {
                  paragraphs.push({ segmentID: segment, text: text, isTitle: false });
                }
              }
            }
            return JSON.stringify({ status: api.status, body: api.body, paragraphs: paragraphs });
          } catch (e) {
            return JSON.stringify({ status: 0, body: '', paragraphs: [], error: String(e) });
          }
        })()
        """
    }

    private func requestScript(apiURL: URL) -> String {
        """
        (function () {
          try {
            \(signedRequestFunction())
            var api = request(\(quoted(apiURL.absoluteString)));
            return JSON.stringify({ status: api.status, body: api.body, paragraphs: [] });
          } catch (e) {
            return JSON.stringify({ status: 0, body: '', paragraphs: [], error: String(e) });
          }
        })()
        """
    }

    private func signedRequestFunction() -> String {
        """
        function cookie(name) {
          var match = document.cookie.match('(^|; )' + name + '=([^;]*)');
          return match ? decodeURIComponent(match[2]) : '';
        }
        function token() {
          var value = cookie('_csrfToken');
          if (!value) {
            var alphabet = 'abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789';
            value = '';
            for (var i = 0; i < 40; i++) {
              value += alphabet[Math.floor(Math.random() * alphabet.length)];
            }
            document.cookie = '_csrfToken=' + value + '; path=/; domain=.qidian.com';
          }
          return value;
        }
        function request(url) {
          var csrf = token();
          var time = Math.floor(Date.now() / 1000);
          var sign = (window.Fock && window.Fock.sign)
            ? window.Fock.sign(String(time) + csrf)
            : '';
          var xhr = new XMLHttpRequest();
          xhr.open('GET', url + (url.indexOf('?') >= 0 ? '&' : '?') + '_csrfToken=' + encodeURIComponent(csrf), false);
          xhr.setRequestHeader('Accept', 'application/json, text/plain, */*');
          xhr.setRequestHeader('X-D', '0');
          if (sign) {
            xhr.setRequestHeader('X-Yuew-time', String(time));
            xhr.setRequestHeader('X-Yuew-sign', sign);
          }
          xhr.send(null);
          return { status: xhr.status, body: xhr.responseText || '' };
        }
        """
    }

    private func makeURL(path: String, query: [URLQueryItem]) throws -> URL {
        var components = URLComponents()
        components.scheme = "https"
        components.host = "www.qidian.com"
        components.path = path
        components.queryItems = query
        guard let url = components.url else {
            throw ParagraphCommentAPIError.invalidResponse
        }
        return url
    }

    private func quoted(_ value: String) -> String {
        guard let data = try? JSONEncoder().encode(value),
              let text = String(data: data, encoding: .utf8) else {
            return "\"\""
        }
        return text
    }
}
