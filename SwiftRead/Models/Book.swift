import Foundation
import SwiftData

enum BookFormat: String, Codable, CaseIterable, Sendable {
    case txt
    case epub
    /// 远程书源书籍：没有本地文件，正文按章节请求。
    case remote

    var displayName: String {
        switch self {
        case .txt: return "TXT"
        case .epub: return "EPUB"
        case .remote: return "在线"
        }
    }

    var fileExtension: String { rawValue }

    var isLocalFile: Bool { self != .remote }

    static func detect(from url: URL) -> BookFormat? {
        switch url.pathExtension.lowercased() {
        case "txt", "text": return .txt
        case "epub": return .epub
        default: return nil
        }
    }
}

enum BookSortOrder: String, CaseIterable, Identifiable {
    case recentRead
    case recentlyAdded
    case title
    case progress

    var id: String { rawValue }

    var title: String {
        switch self {
        case .recentRead: return "最近阅读"
        case .recentlyAdded: return "最近添加"
        case .title: return "书名"
        case .progress: return "阅读进度"
        }
    }
}

enum BookOrigin: String, Codable, Sendable {
    case local
    case remote
}

@Model
final class Book {
    @Attribute(.unique) var id: UUID
    var title: String
    var author: String
    var publisher: String
    var fileName: String
    var storedFileName: String
    var formatRaw: String
    var coverFileName: String?
    /// 用户手动选择的封面。旧数据没有该字段时为 nil，原封面字段保持不变。
    var customCoverFileName: String?
    var totalProgress: Double
    var lastReadDate: Date?
    var lastReadChapter: Int
    var lastReadPage: Int
    var lastReadCharOffset: Int
    var isFavorite: Bool
    var addedDate: Date
    var readingSeconds: Double
    var identifier: String
    var language: String
    var totalCharacterCount: Int
    var contentHash: String?
    var settingsData: Data?
    /// 来源：local（TXT/EPUB）或 remote（书源）。旧数据没有该字段时按本地书处理。
    var originRaw: String = BookOrigin.local.rawValue
    /// 远程书籍的书源信息（JSON）。本地书为空。
    var remoteLinkData: Data?
    /// 上次阅读章节的稳定 ID（远程书籍用；本地书为空）。
    var remoteChapterKey: String = ""
    /// 最近一次成功加载的目录章数，供书架显示，不参与阅读逻辑。
    var remoteChapterCount: Int = 0

    init(id: UUID = UUID(),
         title: String,
         author: String = "",
         publisher: String = "",
         fileName: String,
         storedFileName: String,
         format: BookFormat,
         coverFileName: String? = nil,
         identifier: String = "",
         language: String = "",
         totalCharacterCount: Int = 0,
         contentHash: String? = nil,
         origin: BookOrigin = .local) {
        self.id = id
        self.title = title
        self.author = author
        self.publisher = publisher
        self.fileName = fileName
        self.storedFileName = storedFileName
        self.formatRaw = format.rawValue
        self.coverFileName = coverFileName
        self.customCoverFileName = nil
        self.totalProgress = 0
        self.lastReadDate = nil
        self.lastReadChapter = 0
        self.lastReadPage = 0
        self.lastReadCharOffset = 0
        self.isFavorite = false
        self.addedDate = Date()
        self.readingSeconds = 0
        self.identifier = identifier
        self.language = language
        self.totalCharacterCount = totalCharacterCount
        self.contentHash = contentHash
        self.settingsData = nil
        self.originRaw = origin.rawValue
        self.remoteLinkData = nil
        self.remoteChapterKey = ""
        self.remoteChapterCount = 0
    }

    var format: BookFormat { BookFormat(rawValue: formatRaw) ?? .txt }

    var origin: BookOrigin { BookOrigin(rawValue: originRaw) ?? .local }

    var isRemote: Bool { origin == .remote }

    var remoteLink: RemoteBookLink? { RemoteBookLink.decode(remoteLinkData) }

    var displayAuthor: String { author.trimmingCharacters(in: .whitespaces).isEmpty ? "未知作者" : author }

    var hasStarted: Bool { lastReadDate != nil }

    var progressLabel: String {
        hasStarted ? "\(Int((totalProgress * 100).rounded()))%" : "未阅读"
    }

    var settings: ReadingSettings {
        if let data = settingsData,
           let decoded = try? JSONDecoder().decode(ReadingSettings.self, from: data) {
            return decoded
        }
        return ReadingSettings()
    }

    func apply(settings: ReadingSettings) {
        settingsData = try? JSONEncoder().encode(settings)
    }

    var readingTimeLabel: String {
        let minutes = Int(readingSeconds / 60)
        if minutes < 60 { return "\(minutes) 分钟" }
        let hours = minutes / 60
        return "\(hours) 小时 \(minutes % 60) 分钟"
    }
}
