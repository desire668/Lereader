import Foundation

struct ParagraphCommentMatchResult: Equatable, Sendable {
    let anchors: [ParagraphCommentAnchor]
    let matchedSourceCount: Int
    let matchedReaderCount: Int
    let sourceCount: Int
    let readerCount: Int

    var isReliableMapping: Bool {
        guard sourceCount > 0, readerCount > 0, matchedSourceCount > 0 else { return false }
        let sourceRatio = Double(matchedSourceCount) / Double(sourceCount)
        let readerRatio = Double(matchedReaderCount) / Double(readerCount)
        if sourceCount <= 2 {
            return readerRatio >= 0.5
        }
        return matchedSourceCount >= 3 && sourceRatio >= 0.45 && readerRatio >= 0.45
    }
}

enum ParagraphCommentMatcher {
    static func match(section: ParagraphCommentSection,
                      sourceParagraphs: [QidianSourceParagraph],
                      readerText: String,
                      includeChapterTitle: Bool) -> [ParagraphCommentAnchor] {
        matchWithDiagnostics(section: section,
                             sourceParagraphs: sourceParagraphs,
                             readerText: readerText,
                             includeChapterTitle: includeChapterTitle).anchors
    }

    static func matchWithDiagnostics(section: ParagraphCommentSection,
                                     sourceParagraphs: [QidianSourceParagraph],
                                     readerText: String,
                                     includeChapterTitle: Bool) -> ParagraphCommentMatchResult {
        guard section.enableReview,
              !section.summaries.isEmpty,
              !sourceParagraphs.isEmpty else {
            return ParagraphCommentMatchResult(anchors: [],
                                               matchedSourceCount: 0,
                                               matchedReaderCount: 0,
                                               sourceCount: 0,
                                               readerCount: 0)
        }

        let readerParagraphs = splitReaderParagraphs(readerText)
        guard !readerParagraphs.isEmpty else {
            return ParagraphCommentMatchResult(anchors: [],
                                               matchedSourceCount: 0,
                                               matchedReaderCount: 0,
                                               sourceCount: sourceParagraphs.count,
                                               readerCount: 0)
        }

        let source = deduplicatedSource(sourceParagraphs)
            .map { (paragraph: $0, fingerprint: TextFingerprint($0.text)) }
        let reader = readerParagraphs
            .map { (paragraph: $0, fingerprint: TextFingerprint($0.text)) }

        let pairs = align(source: source,
                          reader: reader,
                          includeChapterTitle: includeChapterTitle)
        let summaryBySegment = Dictionary(grouping: section.summaries, by: \.segmentID)
        var anchors: [ParagraphCommentAnchor] = []
        for pair in pairs {
            let sourceItem = source[pair.sourceIndex].paragraph
            guard let summaries = summaryBySegment[sourceItem.segmentID] else { continue }
            let count = summaries.reduce(0) { $0 + $1.count }
            guard count > 0 else { continue }
            let readerItem = reader[pair.readerIndex].paragraph
            anchors.append(ParagraphCommentAnchor(segmentID: sourceItem.segmentID,
                                                  location: readerItem.range.location,
                                                  length: readerItem.range.length,
                                                  paragraphText: readerItem.text,
                                                  count: count,
                                                  isHot: summaries.contains(where: \.isHot)))
        }
        return ParagraphCommentMatchResult(
            anchors: anchors.sorted { $0.location < $1.location },
            matchedSourceCount: pairs.count,
            matchedReaderCount: Set(pairs.map(\.readerIndex)).count,
            sourceCount: source.count,
            readerCount: reader.count)
    }

    private struct ReaderParagraph {
        let range: NSRange
        let text: String
    }

    private struct AlignedPair {
        let sourceIndex: Int
        let readerIndex: Int
    }

    private static func splitReaderParagraphs(_ text: String) -> [ReaderParagraph] {
        let string = text as NSString
        guard string.length > 0 else { return [] }
        var result: [ReaderParagraph] = []
        var cursor = 0
        while cursor < string.length {
            let search = NSRange(location: cursor, length: string.length - cursor)
            let newline = string.range(of: "\n", options: [], range: search)
            let end = newline.location == NSNotFound ? string.length : newline.location
            if end > cursor {
                let range = NSRange(location: cursor, length: end - cursor)
                let raw = string.substring(with: range)
                if !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    result.append(ReaderParagraph(range: range, text: raw))
                }
            }
            if newline.location == NSNotFound { break }
            cursor = newline.location + newline.length
        }
        return result
    }

    private static func deduplicatedSource(_ source: [QidianSourceParagraph]) -> [QidianSourceParagraph] {
        var seen = Set<Int>()
        var result: [QidianSourceParagraph] = []
        for item in source {
            guard !item.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  seen.insert(item.segmentID).inserted else { continue }
            result.append(item)
        }
        return result
    }

    private static func align(source: [(paragraph: QidianSourceParagraph, fingerprint: TextFingerprint)],
                              reader: [(paragraph: ReaderParagraph, fingerprint: TextFingerprint)],
                              includeChapterTitle: Bool) -> [AlignedPair] {
        let sourceCount = source.count
        let readerCount = reader.count
        guard sourceCount > 0, readerCount > 0 else { return [] }

        let gapPenalty = 0.28
        let negativeInfinity = -Double.greatestFiniteMagnitude
        var scores = Array(repeating: Array(repeating: negativeInfinity, count: readerCount + 1),
                           count: sourceCount + 1)
        var moves = Array(repeating: Array(repeating: Int8(0), count: readerCount + 1),
                          count: sourceCount + 1)
        scores[0][0] = 0
        for index in 1...sourceCount {
            scores[index][0] = scores[index - 1][0] - gapPenalty
            moves[index][0] = 1
        }
        for index in 1...readerCount {
            scores[0][index] = scores[0][index - 1] - gapPenalty
            moves[0][index] = 2
        }

        for sourceIndex in 1...sourceCount {
            let sourceItem = source[sourceIndex - 1]
            for readerIndex in 1...readerCount {
                let readerItem = reader[readerIndex - 1]
                var best = scores[sourceIndex - 1][readerIndex] - gapPenalty
                var move: Int8 = 1

                let skipReader = scores[sourceIndex][readerIndex - 1] - gapPenalty
                if skipReader > best {
                    best = skipReader
                    move = 2
                }

                let expectedIndex = expectedReaderIndex(for: sourceItem.paragraph.segmentID,
                                                        includeChapterTitle: includeChapterTitle)
                let similarity: Double
                if sourceItem.paragraph.segmentID == 0 && !includeChapterTitle {
                    similarity = 0
                } else {
                    similarity = self.similarity(sourceItem.fingerprint, readerItem.fingerprint)
                }
                let distance = expectedIndex.map { abs($0 - (readerIndex - 1)) }
                let threshold = distance == 0 ? 0.70 : 0.82
                if similarity >= threshold {
                    let proximity = distance.map { max(0, 0.06 - Double(min($0, 6)) * 0.01) } ?? 0
                    let matched = scores[sourceIndex - 1][readerIndex - 1]
                        + similarity + proximity
                    if matched >= best {
                        best = matched
                        move = 3
                    }
                }
                scores[sourceIndex][readerIndex] = best
                moves[sourceIndex][readerIndex] = move
            }
        }

        var pairs: [AlignedPair] = []
        var sourceIndex = sourceCount
        var readerIndex = readerCount
        while sourceIndex > 0 || readerIndex > 0 {
            let move = moves[sourceIndex][readerIndex]
            switch move {
            case 3:
                pairs.append(AlignedPair(sourceIndex: sourceIndex - 1,
                                         readerIndex: readerIndex - 1))
                sourceIndex -= 1
                readerIndex -= 1
            case 1:
                sourceIndex -= 1
            case 2:
                readerIndex -= 1
            default:
                sourceIndex = 0
                readerIndex = 0
            }
        }
        return pairs.reversed()
    }

    private static func expectedReaderIndex(for segmentID: Int,
                                            includeChapterTitle: Bool) -> Int? {
        if segmentID <= 0 {
            return includeChapterTitle ? 0 : nil
        }
        return includeChapterTitle ? segmentID : segmentID - 1
    }

    private struct TextFingerprint {
        let normalized: String
        let bigrams: Set<String>
        let length: Int

        init(_ raw: String) {
            let value = ParagraphCommentMatcher.normalize(raw)
            self.normalized = value
            let characters = Array(value)
            self.length = characters.count
            if characters.count < 2 {
                self.bigrams = Set(characters.map(String.init))
            } else {
                var grams = Set<String>()
                for index in 0..<(characters.count - 1) {
                    grams.insert(String(characters[index...index + 1]))
                }
                self.bigrams = grams
            }
        }
    }

    private static func similarity(_ lhs: TextFingerprint, _ rhs: TextFingerprint) -> Double {
        if lhs.length == 0 || rhs.length == 0 { return 0 }
        if lhs.normalized == rhs.normalized { return 1 }
        let denominator = lhs.bigrams.count + rhs.bigrams.count
        guard denominator > 0 else { return 0 }
        let intersection = lhs.bigrams.intersection(rhs.bigrams).count
        let dice = Double(intersection * 2) / Double(denominator)
        let lengthRatio = Double(min(lhs.length, rhs.length)) / Double(max(lhs.length, rhs.length))
        return dice * 0.8 + lengthRatio * 0.2
    }

    static func normalize(_ raw: String) -> String {
        var value = HTMLEntity.containsKnownEntity(raw) ? HTMLEntity.decode(raw) : raw
        if value.contains("<") {
            value = value.replacingOccurrences(of: "<[^>]*>",
                                               with: "",
                                               options: [.regularExpression, .caseInsensitive])
        }
        value = value.replacingOccurrences(of: "\u{00A0}", with: " ")
            .replacingOccurrences(of: "\u{3000}", with: " ")
            .replacingOccurrences(of: "\u{200B}", with: "")
            .replacingOccurrences(of: "\u{FEFF}", with: "")
        value = value.applyingTransform(.fullwidthToHalfwidth, reverse: false) ?? value
        let punctuation: [Character: Character] = [
            "，": ",", "。": ".", "！": "!", "？": "?", "；": ";", "：": ":",
            "（": "(", "）": ")", "【": "[", "】": "]", "《": "<", "》": ">",
            "“": "\"", "”": "\"", "‘": "'", "’": "'", "、": ",",
            "…": ".", "—": "-"
        ]
        let normalizedCharacters = value.lowercased().map { punctuation[$0] ?? $0 }
        return String(normalizedCharacters.filter { !$0.isWhitespace })
    }
}
