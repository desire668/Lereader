import Foundation

struct ParagraphComment: Codable, Hashable, Identifiable, Sendable {
    let id: String
    let userID: String?
    let nickname: String?
    let content: String
    let likeCount: Int
    let timeText: String?
    let location: String?
    let avatarURL: String?
    let replyCount: Int
    let isEssence: Bool
    let isRise: Bool
    let isAuthor: Bool

    init(id: String,
         userID: String? = nil,
         nickname: String? = nil,
         content: String,
         likeCount: Int = 0,
         timeText: String? = nil,
         location: String? = nil,
         avatarURL: String? = nil,
         replyCount: Int = 0,
         isEssence: Bool = false,
         isRise: Bool = false,
         isAuthor: Bool = false) {
        self.id = id
        self.userID = userID
        self.nickname = nickname
        self.content = content
        self.likeCount = max(0, likeCount)
        self.timeText = timeText
        self.location = location
        self.avatarURL = avatarURL
        self.replyCount = max(0, replyCount)
        self.isEssence = isEssence
        self.isRise = isRise
        self.isAuthor = isAuthor
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let content = ParagraphCommentDecoding.string(container, .content) ?? ""
        let userID = ParagraphCommentDecoding.string(container, .userId)
        let timeText = ParagraphCommentDecoding.string(container, .createTime)
        let reviewID = ParagraphCommentDecoding.string(container, .reviewId)
        let fallback = [userID ?? "", timeText ?? "", content].joined(separator: "|")
        self.id = reviewID?.isEmpty == false
            ? reviewID!
            : "fallback-\(ParagraphCommentDecoding.stableHash(fallback))"
        self.userID = userID
        self.nickname = ParagraphCommentDecoding.string(container, .nickName)
        self.content = content
        self.likeCount = max(0, ParagraphCommentDecoding.int(container, .likeCount) ?? 0)
        self.timeText = timeText
        self.location = ParagraphCommentDecoding.string(container, .ipAddress)
        self.avatarURL = ParagraphCommentDecoding.string(container, .avatar)
        self.replyCount = max(0, ParagraphCommentDecoding.int(container, .rootReviewReplyCount) ?? 0)
        self.isEssence = ParagraphCommentDecoding.bool(container, .essenceStatus) ?? false
        self.isRise = ParagraphCommentDecoding.bool(container, .riseStatus) ?? false
        self.isAuthor = ParagraphCommentDecoding.bool(container, .isAuthor) ?? false
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .reviewId)
        try container.encodeIfPresent(userID, forKey: .userId)
        try container.encodeIfPresent(avatarURL, forKey: .avatar)
        try container.encodeIfPresent(nickname, forKey: .nickName)
        try container.encode(content, forKey: .content)
        try container.encodeIfPresent(timeText, forKey: .createTime)
        try container.encodeIfPresent(location, forKey: .ipAddress)
        try container.encode(likeCount, forKey: .likeCount)
        try container.encode(replyCount, forKey: .rootReviewReplyCount)
        try container.encode(isEssence, forKey: .essenceStatus)
        try container.encode(isRise, forKey: .riseStatus)
        try container.encode(isAuthor, forKey: .isAuthor)
    }

    private enum CodingKeys: String, CodingKey {
        case reviewId, userId, avatar, nickName, content, level, createTime
        case ipAddress, likeCount, rootReviewReplyCount, essenceStatus, riseStatus
        case isAuthor
    }

    var displayName: String {
        let trimmed = nickname?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? "书友" : trimmed
    }

    var tags: [String] {
        var result: [String] = []
        if isAuthor { result.append("作者") }
        if isEssence { result.append("精华") }
        if isRise { result.append("狂飙") }
        return result
    }
}

struct ParagraphCommentSummary: Codable, Hashable, Sendable {
    let segmentID: Int
    let count: Int
    let isHot: Bool

    init(segmentID: Int, count: Int, isHot: Bool = false) {
        self.segmentID = segmentID == -1 ? 0 : segmentID
        self.count = max(0, count)
        self.isHot = isHot
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let rawSegment = ParagraphCommentDecoding.int(container, .segmentId) ?? -1
        self.segmentID = rawSegment == -1 ? 0 : rawSegment
        self.count = max(0, ParagraphCommentDecoding.int(container, .reviewNum) ?? 0)
        self.isHot = ParagraphCommentDecoding.bool(container, .isHotSegment) ?? false
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(segmentID == 0 ? -1 : segmentID, forKey: .segmentId)
        try container.encode(count, forKey: .reviewNum)
        try container.encode(isHot, forKey: .isHotSegment)
    }

    private enum CodingKeys: String, CodingKey {
        case segmentId, reviewNum, isHotSegment
    }
}

struct ParagraphCommentPage: Codable, Equatable, Sendable {
    var total: Int
    var isEnd: Bool
    var comments: [ParagraphComment]
    var nextCursor: String?

    init(total: Int = 0,
         isEnd: Bool = true,
         comments: [ParagraphComment] = [],
         nextCursor: String? = nil) {
        self.total = max(0, total)
        self.isEnd = isEnd
        self.comments = comments
        self.nextCursor = nextCursor
    }
}

/// 与段评平台无关的源文段落。起点把标题记为 0、正文从 1 开始；
/// 番茄在接入层同样补一个标题段，使现有匹配器无需区分平台。
struct QidianSourceParagraph: Codable, Equatable, Sendable {
    let segmentID: Int
    let text: String
    let isTitle: Bool

    init(segmentID: Int, text: String, isTitle: Bool = false) {
        self.segmentID = segmentID == -1 ? 0 : segmentID
        self.text = text
        self.isTitle = isTitle
    }
}

typealias ParagraphCommentSourceParagraph = QidianSourceParagraph

struct ParagraphCommentAnchor: Equatable, Sendable {
    let segmentID: Int
    let location: Int
    let length: Int
    let paragraphText: String
    let count: Int
    let isHot: Bool

    var range: NSRange { NSRange(location: location, length: length) }
}

struct ParagraphCommentMarker: Identifiable, Equatable, Sendable {
    let bookID: UUID
    let reference: ParagraphCommentReference
    let segmentID: Int
    let localLocation: Int
    let localLength: Int
    let paragraphText: String
    let count: Int
    let isHot: Bool
    let chapterTitle: String

    var id: String {
        "\(bookID.uuidString)|\(reference.key)|\(segmentID)|\(localLocation)|\(localLength)"
    }

    var localRange: NSRange {
        NSRange(location: localLocation, length: localLength)
    }
}
