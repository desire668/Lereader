import Foundation

struct QidianBookCandidate: Codable, Equatable, Sendable {
    let bookID: String
    let title: String
    let author: String
}

struct QidianCatalogChapter: Codable, Equatable, Sendable {
    let chapterID: String
    let title: String
    let index: Int
}

struct QidianBookCatalog: Codable, Equatable, Sendable {
    let bookID: String
    let title: String
    let author: String
    let chapters: [QidianCatalogChapter]
}

typealias ParagraphCommentBookCandidate = QidianBookCandidate
typealias ParagraphCommentCatalogChapter = QidianCatalogChapter
typealias ParagraphCommentBookCatalog = QidianBookCatalog

enum QidianBookSelector {
    static func select(from candidates: [QidianBookCandidate],
                       bookTitle: String,
                       author: String) -> QidianBookCandidate? {
        let targetTitle = ParagraphCommentMatcher.normalize(bookTitle)
        let targetAuthor = ParagraphCommentMatcher.normalize(author)
        guard !targetTitle.isEmpty, !candidates.isEmpty else { return nil }

        let scored = candidates.map { candidate -> (candidate: QidianBookCandidate, score: Double) in
            let candidateTitle = ParagraphCommentMatcher.normalize(candidate.title)
            let titleScore: Double
            if candidateTitle == targetTitle {
                titleScore = 1
            } else if !candidateTitle.isEmpty,
                      candidateTitle.contains(targetTitle) || targetTitle.contains(candidateTitle) {
                let ratio = Double(min(candidateTitle.count, targetTitle.count))
                    / Double(max(candidateTitle.count, targetTitle.count))
                titleScore = ratio >= 0.65 ? 0.84 : 0
            } else {
                titleScore = 0
            }

            let candidateAuthor = ParagraphCommentMatcher.normalize(candidate.author)
            let authorScore: Double
            if targetAuthor.isEmpty {
                authorScore = 0.5
            } else if candidateAuthor == targetAuthor {
                authorScore = 1
            } else if !candidateAuthor.isEmpty,
                      candidateAuthor.contains(targetAuthor) || targetAuthor.contains(candidateAuthor) {
                authorScore = 0.8
            } else {
                authorScore = 0
            }
            return (candidate, titleScore * 2 + authorScore)
        }
        .sorted { $0.score > $1.score }

        guard let first = scored.first else { return nil }
        let firstTitle = ParagraphCommentMatcher.normalize(first.candidate.title)
        guard firstTitle == targetTitle
            || firstTitle.contains(targetTitle)
            || targetTitle.contains(firstTitle) else { return nil }
        let firstAuthor = ParagraphCommentMatcher.normalize(first.candidate.author)
        if !targetAuthor.isEmpty, !firstAuthor.isEmpty, firstAuthor != targetAuthor {
            let candidateAuthor = firstAuthor
            guard candidateAuthor.contains(targetAuthor) || targetAuthor.contains(candidateAuthor) else {
                return nil
            }
        }
        if scored.count > 1,
           abs(scored[0].score - scored[1].score) < 0.04,
           scored[0].candidate.bookID != scored[1].candidate.bookID {
            return nil
        }
        return first.candidate
    }
}

enum QidianChapterTitleMatcher {
    static func select(from catalog: QidianBookCatalog,
                       chapterTitle: String,
                       chapterIndex: Int) -> QidianCatalogChapter? {
        let target = parse(chapterTitle)
        guard !target.fullKey.isEmpty, !catalog.chapters.isEmpty else { return nil }
        var scored: [(chapter: QidianCatalogChapter, score: Double)] = []

        for chapter in catalog.chapters {
            let candidate = parse(chapter.title)
            var score = 0.0
            if target.fullKey == candidate.fullKey {
                score = 1
            } else if let targetNumber = target.number,
                      let candidateNumber = candidate.number,
                      targetNumber == candidateNumber {
                let similarity = similarity(target.bodyKey, candidate.bodyKey)
                if !target.bodyKey.isEmpty, target.bodyKey == candidate.bodyKey {
                    score = 1
                } else if similarity >= 0.55 {
                    score = 0.75 + similarity * 0.25
                }
            } else if target.number == nil, !target.bodyKey.isEmpty,
                      target.bodyKey == candidate.bodyKey {
                score = 0.86
            }
            guard score > 0 else { continue }
            let distance = abs(chapter.index - chapterIndex)
            if distance == 0 {
                score += 0.04
            } else if distance <= 2 {
                score += 0.02
            }
            scored.append((chapter, score))
        }

        scored.sort { $0.score > $1.score }
        guard let first = scored.first, first.score >= 0.8 else { return nil }
        if scored.count > 1, abs(scored[0].score - scored[1].score) < 0.05 {
            return nil
        }
        return first.chapter
    }

    private struct ParsedTitle {
        let number: Int?
        let bodyKey: String
        let fullKey: String
    }

    private static func parse(_ raw: String) -> ParsedTitle {
        let withoutNotes = raw.replacingOccurrences(
            of: #"[（(][^）)]*[）)]"#,
            with: "",
            options: [.regularExpression])
        // 部分书源（如书旗）会在章节名开头带上「【第一卷】」这样的卷标记，
        // 起点目录里没有该前缀，需要先剥离再解析章节号与标题。
        let normalized = ParagraphCommentMatcher.normalize(withoutNotes)
            .replacingOccurrences(of: #"^\[[^\]]*\]"#,
                                  with: "",
                                  options: [.regularExpression])
        guard let regex = try? NSRegularExpression(
            pattern: #"^第([0-9零〇一二两三四五六七八九十百千万]+)[章节回卷](.*)$"#) else {
            return ParsedTitle(number: nil, bodyKey: normalized, fullKey: normalized)
        }
        let string = normalized as NSString
        let range = NSRange(location: 0, length: string.length)
        guard let match = regex.firstMatch(in: normalized, range: range),
              match.numberOfRanges >= 3 else {
            return ParsedTitle(number: nil, bodyKey: normalized, fullKey: normalized)
        }
        let numberText = string.substring(with: match.range(at: 1))
        let body = string.substring(with: match.range(at: 2))
        return ParsedTitle(number: parseNumber(numberText),
                           bodyKey: body,
                           fullKey: normalized)
    }

    private static func parseNumber(_ text: String) -> Int? {
        if let value = Int(text) { return value }
        let digits: [Character: Int] = [
            "零": 0, "〇": 0, "一": 1, "二": 2, "两": 2, "三": 3,
            "四": 4, "五": 5, "六": 6, "七": 7, "八": 8, "九": 9
        ]
        let units: [Character: Int] = ["十": 10, "百": 100, "千": 1000, "万": 10000]
        var total = 0
        var section = 0
        var number = 0
        var sawDigit = false
        for character in text {
            if let digit = digits[character] {
                number = digit
                sawDigit = true
            } else if let unit = units[character] {
                sawDigit = true
                if unit == 10_000 {
                    section = (section + number) * unit
                    total += section
                    section = 0
                } else {
                    section += (number == 0 ? 1 : number) * unit
                }
                number = 0
            } else {
                return nil
            }
        }
        guard sawDigit else { return nil }
        return total + section + number
    }

    private static func similarity(_ lhs: String, _ rhs: String) -> Double {
        if lhs == rhs { return 1 }
        guard !lhs.isEmpty, !rhs.isEmpty else { return 0 }
        let left = bigrams(lhs)
        let right = bigrams(rhs)
        guard !left.isEmpty, !right.isEmpty else { return 0 }
        let intersection = left.intersection(right).count
        return Double(intersection * 2) / Double(left.count + right.count)
    }

    private static func bigrams(_ value: String) -> Set<String> {
        let characters = Array(value)
        guard characters.count >= 2 else { return Set(characters.map(String.init)) }
        var result = Set<String>()
        for index in 0..<(characters.count - 1) {
            result.insert(String(characters[index...index + 1]))
        }
        return result
    }
}
