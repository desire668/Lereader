import Foundation
import CryptoKit

struct BookCoverCandidate: Identifiable, Hashable, Sendable {
    let hit: RemoteSearchHit
    let coverURL: String

    var id: String { hit.id }

    var referer: String {
        let bookURL = hit.book.bookURL.trimmingCharacters(in: .whitespacesAndNewlines)
        return bookURL.isEmpty ? hit.sourceURL : bookURL
    }
}

enum BookCoverSearchPolicy {
    @MainActor
    static func novelSources(_ sources: [BookSource],
                             kindStore: BookSourceContentKindStore) -> [BookSource] {
        let filtered = sources.filter { source in
            BookSourceMaintenance.canSearch(source, kind: kindStore.kind(of: source))
        }
        return BookSourceScheduler.ordered(filtered, feature: .search)
    }

    static func resolvedCoverURL(raw: String,
                                 bookURL: String,
                                 sourceURL: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let absolute = httpURL(trimmed) { return absolute }

        for baseText in [bookURL, sourceURL] {
            let baseText = baseText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let base = URL(string: baseText),
                  let resolved = URL(string: trimmed, relativeTo: base)?.absoluteURL,
                  let value = httpURL(resolved.absoluteString) else { continue }
            return value
        }
        return nil
    }

    static func candidates(from results: [RemoteSearchSourceResult],
                           keyword: String) -> [BookCoverCandidate] {
        let query = SearchTextNormalizer.normalize(keyword)
        guard !query.isEmpty else { return [] }
        var seen = Set<String>()
        var output: [BookCoverCandidate] = []
        for hit in MultiSourceSearchEngine.hits(from: results)
        where SearchTextNormalizer.normalize(hit.book.name) == query {
            guard let coverURL = resolvedCoverURL(raw: hit.book.coverURL,
                                                  bookURL: hit.book.bookURL,
                                                  sourceURL: hit.sourceURL),
                  seen.insert(coverURL).inserted else { continue }
            output.append(BookCoverCandidate(hit: hit, coverURL: coverURL))
        }
        return output
    }

    private static func httpURL(_ raw: String) -> String? {
        guard let url = URL(string: raw),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = url.host,
              !host.isEmpty else { return nil }
        return url.absoluteString
    }
}

enum BookCoverStorage {
    static func originalFileName(bookID: UUID) -> String {
        "\(bookID.uuidString).jpg"
    }

    static func customFileName(bookID: UUID, data: Data) -> String {
        let digest = SHA256.hash(data: data)
            .map { String(format: "%02x", $0) }
            .joined()
            .prefix(16)
        return "custom-\(bookID.uuidString)-\(digest).jpg"
    }

    static func activeFileName(customCoverFileName: String?,
                               coverFileName: String?) -> String? {
        usable(customCoverFileName) ?? usable(coverFileName)
    }

    static func fileNamesToDelete(customCoverFileName: String?,
                                  coverFileName: String?) -> [String] {
        var seen = Set<String>()
        var names: [String] = []
        for name in [usable(customCoverFileName), usable(coverFileName)].compactMap({ $0 })
        where seen.insert(name).inserted {
            names.append(name)
        }
        return names
    }

    static func saveOriginalData(_ data: Data,
                                 bookID: UUID,
                                 root: URL = AppPaths.covers) -> String? {
        write(data, name: originalFileName(bookID: bookID), root: root)
    }

    static func saveCustomData(_ data: Data,
                               bookID: UUID,
                               root: URL = AppPaths.customCovers) -> String? {
        write(data, name: customFileName(bookID: bookID, data: data), root: root)
    }

    static func deleteFile(named name: String, root: URL) -> Bool {
        guard let url = BookFilePathSafety.coverDeletionURL(coverFileName: name,
                                                            coversRoot: root),
              FileManager.default.fileExists(atPath: url.path) else { return false }
        do {
            try FileManager.default.removeItem(at: url)
            return true
        } catch {
            return false
        }
    }

    static func deleteBookCovers(bookID: UUID,
                                 customCoverFileName: String?,
                                 coverFileName: String?,
                                 originalRoot: URL = AppPaths.covers,
                                 customRoot: URL = AppPaths.customCovers) {
        if let custom = usable(customCoverFileName) {
            _ = deleteFile(named: custom, root: customRoot)
        }
        if let original = usable(coverFileName) {
            _ = deleteFile(named: original, root: originalRoot)
        }

        let prefix = "custom-\(bookID.uuidString)-"
        if let files = try? FileManager.default.contentsOfDirectory(
            at: customRoot,
            includingPropertiesForKeys: nil
        ) {
            for file in files where file.lastPathComponent.hasPrefix(prefix) {
                try? FileManager.default.removeItem(at: file)
            }
        }
    }

    private static func write(_ data: Data, name: String, root: URL) -> String? {
        do {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            try data.write(to: root.appendingPathComponent(name), options: .atomic)
            return name
        } catch {
            return nil
        }
    }

    private static func usable(_ name: String?) -> String? {
        guard let name,
              !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return name
    }
}
