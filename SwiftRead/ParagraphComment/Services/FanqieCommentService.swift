import Foundation

enum FanqieCommentResponseParser {
    static func decodeSummary(_ data: Data) throws -> ParagraphCommentSection {
        let root = try decodeRoot(data)
        return try decodeSummary(root)
    }

    static func decodeSummary(_ root: ParagraphCommentJSONValue) throws -> ParagraphCommentSection {
        try validate(root)
        let raw = root["data"]?["data"]?.fanqieObject ?? [:]
        let summaries = raw.compactMap { key, value -> ParagraphCommentSummary? in
            guard let paraIndex = Int(key),
                  let count = value["count"]?.fanqieInt,
                  count > 0 else { return nil }
            return ParagraphCommentSummary(
                segmentID: paraIndex + 1,
                count: count,
                isHot: value["hot"]?.fanqieBool ?? false)
        }
        .sorted { $0.segmentID < $1.segmentID }
        let enabled = root["data"]?["enable_review"]?.fanqieBool ?? true
        return ParagraphCommentSection(enableReview: enabled, summaries: summaries)
    }

    static func decodeList(_ data: Data) throws -> ParagraphCommentPage {
        let root = try decodeRoot(data)
        return try decodeList(root)
    }

    static func decodeList(_ root: ParagraphCommentJSONValue) throws -> ParagraphCommentPage {
        try validate(root)
        guard let payload = root["data"] else {
            throw ParagraphCommentAPIError.invalidResponse
        }
        let info = payload["common_list_info"]
        let items = payload["data_list"]?.fanqieArray ?? []
        let comments = items.compactMap(parseComment)
        let total = max(info?["total"]?.fanqieInt ?? 0, comments.count)
        let cursor = info?["cursor"]?.fanqieString ?? ""
        let hasMore = info?["has_more"]?.fanqieBool ?? false
        let isEnd = !hasMore || cursor.isEmpty || comments.isEmpty
        return ParagraphCommentPage(
            total: total,
            isEnd: isEnd,
            comments: comments,
            nextCursor: isEnd ? nil : cursor)
    }

    private static func decodeRoot(_ data: Data) throws -> ParagraphCommentJSONValue {
        do {
            return try JSONDecoder().decode(ParagraphCommentJSONValue.self, from: data)
        } catch {
            throw ParagraphCommentAPIError.invalidResponse
        }
    }

    private static func validate(_ root: ParagraphCommentJSONValue) throws {
        guard let code = root["code"]?.fanqieInt else { return }
        guard code == 0 else {
            throw ParagraphCommentAPIError.api(
                code: code,
                message: root["message"]?.fanqieString
                    ?? root["msg"]?.fanqieString
                    ?? "")
        }
    }

    private static func parseComment(_ item: ParagraphCommentJSONValue) -> ParagraphComment? {
        let comment = item["comment"] ?? item
        let common = comment["common"] ?? comment["Common"]
        let content = common?["content"]
        guard let text = content?["text"]?.fanqieString,
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }
        let userInfo = common?["user_info"]
        let baseInfo = userInfo?["base_info"]
        let stat = comment["stat"]
        let commentID = comment["comment_id"]?.fanqieString
            ?? "fanqie-\(ParagraphCommentDecoding.stableHash(text))"
        let timestamp = common?["create_timestamp"]?.fanqieInt
        return ParagraphComment(
            id: commentID,
            userID: baseInfo?["user_id"]?.fanqieString,
            nickname: baseInfo?["user_name"]?.fanqieString,
            content: text,
            likeCount: stat?["digg_count"]?.fanqieInt ?? 0,
            timeText: timestamp.map(Self.formatTimestamp),
            avatarURL: baseInfo?["user_avatar"]?.fanqieString,
            replyCount: stat?["reply_count"]?.fanqieInt ?? 0,
            isAuthor: userInfo?["user_tag"]?["is_author"]?.fanqieBool ?? false)
    }

    private static func formatTimestamp(_ timestamp: Int) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withFullDate]
        formatter.timeZone = TimeZone(secondsFromGMT: 8 * 60 * 60)
        return formatter.string(from: Date(timeIntervalSince1970: TimeInterval(timestamp)))
    }
}

struct FanqieWebCommentTransport: ParagraphCommentTransport {
    private let api: FanqieSignedAPI
    private let content: any FanqieContentLoading

    init() {
        let api = FanqieSignedAPI()
        self.api = api
        self.content = FanqieContentService(api: api)
    }

    init(api: FanqieSignedAPI,
         content: any FanqieContentLoading) {
        self.api = api
        self.content = content
    }

    func loadChapter(_ reference: ParagraphCommentReference,
                     timeout: TimeInterval) async throws -> ParagraphCommentChapterPayload {
        let response = try await api.get(
            path: "/novel/commentapi/idea/list/\(reference.chapterID)/v1/",
            extraQuery: [("compliance_status", "1")],
            timeout: timeout)
        let section = try FanqieCommentResponseParser.decodeSummary(response)
        guard section.enableReview, !section.summaries.isEmpty else {
            return ParagraphCommentChapterPayload(section: section,
                                                  sourceParagraphs: [])
        }
        let paragraphs = try await content.sourceParagraphs(
            bookID: reference.bookID,
            chapterID: reference.chapterID,
            timeout: timeout)
        return ParagraphCommentChapterPayload(section: section,
                                              sourceParagraphs: paragraphs)
    }

    func loadComments(_ reference: ParagraphCommentReference,
                      segmentID: Int,
                      page: Int,
                      pageSize: Int,
                      timeout: TimeInterval) async throws -> ParagraphCommentPage {
        try await loadComments(reference,
                               segmentID: segmentID,
                               cursor: nil,
                               page: page,
                               pageSize: pageSize,
                               timeout: timeout)
    }

    func loadComments(_ reference: ParagraphCommentReference,
                      segmentID: Int,
                      cursor: String?,
                      page: Int,
                      pageSize: Int,
                      timeout: TimeInterval) async throws -> ParagraphCommentPage {
        let body: [String: Any] = [
            "chapter_id": reference.chapterID,
            "comment_source": 2,
            "comment_type": 1,
            "group_type": 15,
            "count": max(1, pageSize),
            "sort": 1,
            "cursor": cursor ?? "",
            "business_param": [
                "book_id": reference.bookID,
                "item_version": "0",
                "para_index": max(0, segmentID - 1)
            ]
        ]
        let bodyData: Data
        do {
            bodyData = try JSONSerialization.data(withJSONObject: body, options: [])
        } catch {
            throw ParagraphCommentAPIError.invalidResponse
        }
        let response = try await api.post(
            path: "/novel/commentapi/comment/list/\(reference.chapterID)/v1/",
            extraQuery: [("compliance_status", "1")],
            body: bodyData,
            timeout: timeout)
        return try FanqieCommentResponseParser.decodeList(response)
    }
}
