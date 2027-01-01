import Foundation
import SwiftData

@Model
final class ReadingProgress {
    @Attribute(.unique) var bookID: UUID
    var chapterIndex: Int
    var pageIndex: Int
    var scrollOffset: Double
    var progress: Double
    var characterOffset: Int
    var lastUpdated: Date

    init(bookID: UUID,
         chapterIndex: Int = 0,
         pageIndex: Int = 0,
         scrollOffset: Double = 0,
         progress: Double = 0,
         characterOffset: Int = 0) {
        self.bookID = bookID
        self.chapterIndex = chapterIndex
        self.pageIndex = pageIndex
        self.scrollOffset = scrollOffset
        self.progress = progress
        self.characterOffset = characterOffset
        self.lastUpdated = Date()
    }
}

/// 全文搜索的一条命中结果。
struct SearchResult: Identifiable, Hashable {
    let id = UUID()
    let chapterIndex: Int
    let chapterTitle: String
    let location: Int
    let length: Int
    let snippet: String
    let matchText: String
}
