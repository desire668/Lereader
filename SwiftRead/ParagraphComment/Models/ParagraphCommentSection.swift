import Foundation

struct ParagraphCommentSection: Codable, Equatable, Sendable {
    var enableReview: Bool
    var summaries: [ParagraphCommentSummary]

    init(enableReview: Bool = true, summaries: [ParagraphCommentSummary] = []) {
        self.enableReview = enableReview
        self.summaries = summaries
    }

    var totalCount: Int {
        summaries.reduce(0) { $0 + $1.count }
    }

    func count(for segmentID: Int) -> Int {
        summaries.first(where: { $0.segmentID == segmentID })?.count ?? 0
    }
}

struct ParagraphCommentSnapshot: Codable, Equatable, Sendable {
    var reference: ParagraphCommentReference
    var section: ParagraphCommentSection
    var sourceParagraphs: [QidianSourceParagraph]
    var pages: [String: ParagraphCommentPage]
    var fetchedAt: Date

    init(reference: ParagraphCommentReference,
         section: ParagraphCommentSection,
         sourceParagraphs: [QidianSourceParagraph],
         pages: [String: ParagraphCommentPage] = [:],
         fetchedAt: Date = Date()) {
        self.reference = reference
        self.section = section
        self.sourceParagraphs = sourceParagraphs
        self.pages = pages
        self.fetchedAt = fetchedAt
    }

    static func pageKey(segmentID: Int, page: Int) -> String {
        "\(segmentID):\(max(1, page))"
    }

    func page(segmentID: Int, page: Int) -> ParagraphCommentPage? {
        pages[Self.pageKey(segmentID: segmentID, page: page)]
    }

    mutating func setPage(_ page: ParagraphCommentPage, segmentID: Int, pageNumber: Int) {
        pages[Self.pageKey(segmentID: segmentID, page: pageNumber)] = page
        fetchedAt = Date()
    }
}

struct ParagraphCommentLoadNotice: Identifiable, Equatable, Sendable {
    let id = UUID()
    let message: String
}
