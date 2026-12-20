import Foundation

/// 书源声明内容的稳定修订号。
struct BookSourceDeclarationRevision: Codable, Equatable, Hashable, Sendable {
    let value: String
}

/// 书源原始声明层的不可变快照。
///
/// `rawJSON` 是规则与未知扩展字段的唯一来源；运行时推断只持有该快照的副本，
/// 不持有可写的 `BookSource`，因此不会把请求观测结果写回声明。
struct BookSourceDeclaration: Equatable, Sendable {
    let sourceID: UUID
    let name: String
    let group: String
    let sourceURL: String
    let type: Int
    let enabled: Bool
    let enabledExplore: Bool
    let exploreURL: String
    let searchURL: String
    let header: String
    let comment: String
    let weight: Int
    let lastUpdateTime: Int64
    let rawJSON: Data
    let revision: BookSourceDeclarationRevision

    init(_ source: BookSource) {
        sourceID = source.id
        name = source.name
        group = source.group
        sourceURL = source.sourceURL
        type = source.type
        enabled = source.enabled
        enabledExplore = source.enabledExplore
        exploreURL = source.exploreURL
        searchURL = source.searchURL
        header = source.header
        comment = source.comment
        weight = source.weight
        lastUpdateTime = source.lastUpdateTime
        rawJSON = source.rawJSON
        revision = BookSourceDeclarationRevision(
            value: Self.revisionValue(for: source))
    }

    var cookieScope: String {
        let trimmed = sourceURL.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "id:\(sourceID.uuidString)" : trimmed
    }

    var originIdentifier: String {
        let normalizedURL = sourceURL
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        return "book-source:\(sourceID.uuidString.lowercased()):\(normalizedURL)"
    }

    var jsonObject: [String: Any] {
        (try? JSONSerialization.jsonObject(with: rawJSON)) as? [String: Any] ?? [:]
    }

    func string(_ key: String) -> String {
        if let value = jsonObject[key] as? String { return value }
        if let value = jsonObject[key] as? NSNumber { return value.stringValue }
        return ""
    }

    func declaredRuleDictionary(_ key: String) -> [String: String] {
        guard let dictionary = jsonObject[key] as? [String: Any] else { return [:] }
        return dictionary.reduce(into: [:]) { result, entry in
            if let value = entry.value as? String {
                result[entry.key] = value
            }
        }
    }

    private static func revisionValue(for source: BookSource) -> String {
        var fingerprint = BookSourceStableFingerprint()
        fingerprint.combine(source.name)
        fingerprint.combine(source.group)
        fingerprint.combine(source.sourceURL)
        fingerprint.combine(source.type)
        fingerprint.combine(source.enabled)
        fingerprint.combine(source.enabledExplore)
        fingerprint.combine(source.exploreURL)
        fingerprint.combine(source.searchURL)
        fingerprint.combine(source.header)
        fingerprint.combine(source.comment)
        fingerprint.combine(source.weight)
        fingerprint.combine(source.lastUpdateTime)
        fingerprint.combine(source.rawJSON)
        fingerprint.combine(source.importedAt)
        return "decl-\(fingerprint.hex)"
    }
}

/// 跨进程稳定的 FNV-1a 指纹；Swift `Hasher` 每次启动会随机化，不能作为声明版本。
struct BookSourceStableFingerprint {
    private var value: UInt64 = 14_695_981_039_346_656_037

    mutating func combine(_ data: Data) {
        combine(UInt64(data.count))
        for byte in data {
            value ^= UInt64(byte)
            value &*= 1_099_511_628_211
        }
    }

    mutating func combine(_ text: String) {
        combine(Data(text.utf8))
    }

    mutating func combine(_ number: Int) {
        combine(UInt64(bitPattern: Int64(number)))
    }

    mutating func combine(_ number: Int64) {
        combine(UInt64(bitPattern: number))
    }

    mutating func combine(_ flag: Bool) {
        combine(UInt64(flag ? 1 : 0))
    }

    mutating func combine(_ date: Date) {
        combine(Int64(date.timeIntervalSince1970.rounded(.down)))
    }

    private mutating func combine(_ number: UInt64) {
        var littleEndian = number.littleEndian
        withUnsafeBytes(of: &littleEndian) { bytes in
            for byte in bytes {
                value ^= UInt64(byte)
                value &*= 1_099_511_628_211
            }
        }
    }

    var hex: String {
        let raw = String(value, radix: 16, uppercase: false)
        return String(repeating: "0", count: max(0, 16 - raw.count)) + raw
    }
}
