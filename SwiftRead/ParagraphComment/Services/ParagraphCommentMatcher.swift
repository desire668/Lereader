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
            return matchedSourceCount == sourceCount
        }
        return matchedSourceCount >= 3 && sourceRatio >= 0.6 && readerRatio >= 0.15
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

        let groups = align(source: source,
                           reader: reader,
                           includeChapterTitle: includeChapterTitle)
        let summaryBySegment = Dictionary(grouping: section.summaries, by: \.segmentID)
        var anchors: [ParagraphCommentAnchor] = []
        for group in groups {
            let sourceItem = source[group.sourceIndex].paragraph
            guard let summaries = summaryBySegment[sourceItem.segmentID] else { continue }
            let count = summaries.reduce(0) { $0 + $1.count }
            guard count > 0 else { continue }
            let firstReader = reader[group.readerStart].paragraph
            let lastReader = reader[group.readerEnd - 1].paragraph
            let range = NSRange(location: firstReader.range.location,
                                length: NSMaxRange(lastReader.range) - firstReader.range.location)
            anchors.append(ParagraphCommentAnchor(segmentID: sourceItem.segmentID,
                                                  location: range.location,
                                                  length: range.length,
                                                  paragraphText: sourceItem.text
                                                    .trimmingCharacters(in: .whitespacesAndNewlines),
                                                  count: count,
                                                  isHot: summaries.contains(where: \.isHot)))
        }
        return ParagraphCommentMatchResult(
            anchors: anchors.sorted { $0.location < $1.location },
            matchedSourceCount: groups.count,
            matchedReaderCount: groups.reduce(0) { $0 + ($1.readerEnd - $1.readerStart) },
            sourceCount: source.count,
            readerCount: reader.count)
    }

    private struct ReaderParagraph {
        let range: NSRange
        let text: String
    }

    private struct AlignedGroup {
        let sourceIndex: Int
        let readerStart: Int
        let readerEnd: Int
    }

    private struct ReaderGroup {
        let start: Int
        let end: Int
        let range: NSRange
        let fingerprint: TextFingerprint
    }

    private struct BackPointer {
        let previousSource: Int
        let previousReader: Int
        let groupLength: Int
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
                              includeChapterTitle: Bool) -> [AlignedGroup] {
        let sourceCount = source.count
        let readerCount = reader.count
        guard sourceCount > 0, readerCount > 0 else { return [] }

        let gapPenalty = 0.28
        let negativeInfinity = -Double.greatestFiniteMagnitude
        var scores = Array(repeating: Array(repeating: negativeInfinity, count: readerCount + 1),
                           count: sourceCount + 1)
        var backPointers = Array(
            repeating: Array(repeating: BackPointer(previousSource: 0,
                                                    previousReader: 0,
                                                    groupLength: 0),
                             count: readerCount + 1),
            count: sourceCount + 1)
        scores[0][0] = 0

        let maximumGroupLength = min(24, readerCount)
        let groupsByStart: [[ReaderGroup]] = (0..<readerCount).map { start in
            var groups: [ReaderGroup] = []
            var normalized = ""
            let limit = min(maximumGroupLength, readerCount - start)
            for length in 1...limit {
                let item = reader[start + length - 1]
                normalized += item.fingerprint.normalized
                let range = NSRange(
                    location: reader[start].paragraph.range.location,
                    length: NSMaxRange(item.paragraph.range)
                        - reader[start].paragraph.range.location)
                groups.append(ReaderGroup(start: start,
                                          end: start + length,
                                          range: range,
                                          fingerprint: TextFingerprint(normalized: normalized)))
            }
            return groups
        }

        for sourceIndex in 0...sourceCount {
            for readerIndex in 0...readerCount {
                let current = scores[sourceIndex][readerIndex]
                guard current > negativeInfinity / 2 else { continue }

                if sourceIndex < sourceCount {
                    let skipped = current - gapPenalty
                    if skipped > scores[sourceIndex + 1][readerIndex] {
                        scores[sourceIndex + 1][readerIndex] = skipped
                        backPointers[sourceIndex + 1][readerIndex] =
                            BackPointer(previousSource: sourceIndex,
                                        previousReader: readerIndex,
                                        groupLength: 0)
                    }
                }
                if readerIndex < readerCount {
                    let skipped = current - gapPenalty
                    if skipped > scores[sourceIndex][readerIndex + 1] {
                        scores[sourceIndex][readerIndex + 1] = skipped
                        backPointers[sourceIndex][readerIndex + 1] =
                            BackPointer(previousSource: sourceIndex,
                                        previousReader: readerIndex,
                                        groupLength: 0)
                    }
                }

                guard sourceIndex < sourceCount, readerIndex < readerCount else { continue }
                let sourceItem = source[sourceIndex]
                let expectedIndex = expectedReaderIndex(
                    for: sourceItem.paragraph.segmentID,
                    includeChapterTitle: includeChapterTitle)
                for group in groupsByStart[readerIndex] {
                    let similarity: Double
                    if sourceItem.paragraph.segmentID == 0 && !includeChapterTitle {
                        similarity = 0
                    } else {
                        similarity = self.similarity(sourceItem.fingerprint, group.fingerprint)
                    }
                    let groupLength = group.end - group.start
                    let threshold: Double
                    if groupLength > 1 {
                        threshold = 0.84
                    } else if expectedIndex == group.start {
                        threshold = 0.70
                    } else {
                        threshold = 0.82
                    }
                    guard similarity >= threshold else { continue }
                    let proximity: Double
                    if groupLength > 1 {
                        proximity = 0.02
                    } else {
                        let distance = expectedIndex.map { abs($0 - group.start) }
                        proximity = distance.map {
                            max(0, 0.06 - Double(min($0, 6)) * 0.01)
                        } ?? 0
                    }
                    let matched = current + similarity + proximity
                    if matched > scores[sourceIndex + 1][group.end] {
                        scores[sourceIndex + 1][group.end] = matched
                        backPointers[sourceIndex + 1][group.end] =
                            BackPointer(previousSource: sourceIndex,
                                        previousReader: readerIndex,
                                        groupLength: groupLength)
                    }
                }
            }
        }

        var groups: [AlignedGroup] = []
        var sourceIndex = sourceCount
        var readerIndex = readerCount
        while sourceIndex > 0 || readerIndex > 0 {
            let pointer = backPointers[sourceIndex][readerIndex]
            if pointer.groupLength > 0 {
                groups.append(AlignedGroup(sourceIndex: sourceIndex - 1,
                                           readerStart: readerIndex - pointer.groupLength,
                                           readerEnd: readerIndex))
            } else if pointer.previousSource == sourceIndex,
                      pointer.previousReader == readerIndex {
                break
            }
            sourceIndex = pointer.previousSource
            readerIndex = pointer.previousReader
        }
        return groups.reversed()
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
            self.init(normalized: ParagraphCommentMatcher.normalize(raw))
        }

        init(normalized value: String) {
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
