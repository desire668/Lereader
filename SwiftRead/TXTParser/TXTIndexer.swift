import Foundation

struct TXTChapterRecord: Codable {
    var title: String
    var level: Int
    var byteStart: Int
    var byteEnd: Int
    var charCount: Int
    var isContinuation: Bool
}

struct TXTIndex: Codable {
    var version: Int
    var encodingRaw: UInt
    var byteLength: Int
    var totalCharacters: Int
    var chapters: [TXTChapterRecord]
    /// 生成索引时使用的目录规则指纹，规则变化后强制重新索引。
    var ruleVersion: String?

    var encoding: String.Encoding { String.Encoding(rawValue: encodingRaw) }
}

/// 流式索引 TXT：逐窗口解码，只保留当前行缓冲，避免整本书常驻内存。
///
/// 切章规则（保证不产生空章节）：
/// 1. 命中章节标题时，若当前章已有正文则在标题行前断开；若当前章只有标题（连续标题），
///    则直接改写当前章标题，不新增记录。
/// 2. 单章超过 `maxChapterCharacters` 时按行断开，续篇标题追加「（续）」；
///    没有章节标题的 TXT 生成「正文 N」章节。
/// 3. 单行超长（整本书没有换行）时按字节比例切成多段，保证单章体积可控。
enum TXTIndexer {
    /// 单章字数上限：控制单章排版耗时与内存峰值。
    static let maxChapterCharacters = 6_000
    /// 单行超长时允许的最大字节数（UTF-8 中文约 3 字节/字，约合 4000 字/章）。
    static let maxLineBytes = 12_000
    static let windowSize = 256 * 1024
    /// v3：修复超长章节续段标题无限叠加「（续）」的问题。
    static let indexVersion = 3

    static func index(data: Data,
                      matcher: HeadingMatcher = .current(),
                      ruleVersion: String = DirectoryRuleStore.shared.versionToken) throws -> TXTIndex {
        guard !data.isEmpty else { throw BookDocumentError.corruptedFile("文件为空") }
        let encoding = TextEncodingDetector.detect(data)
        // 拒绝二进制文件（扩展名被改成 .txt 的 PDF/图片等），避免导入后满屏乱码。
        try validatePlainText(data: data, encoding: encoding)
        let unit = (encoding == .utf16LittleEndian || encoding == .utf16BigEndian) ? 2 : 1
        let total = data.count
        var records: [TXTChapterRecord] = []

        // 当前章节状态
        var title = "正文 1"
        var level = 1
        var chapterStart = 0
        var chapterChars = 0
        /// 排除标题行之外的正文文字字数，用于判断「只有标题的空章节」。
        var bodyChars = 0
        var hasChapters = false
        var continuation = false
        /// 续段的原始章名与序号。续段标题必须从原始章名重建，
        /// 不能在上一段已带「（续）」的标题上继续追加。
        var continuationBaseTitle = "正文 1"
        var continuationIndex = 0
        var virtualIndex = 1
        /// 全文有效文字数量，用于拒绝「只有空白」的空文件。
        var meaningfulCharacters = 0

        func closeChapter(upTo end: Int) {
            let clamped = min(max(end, chapterStart), total)
            guard clamped > chapterStart, chapterChars > 0 else { return }
            records.append(TXTChapterRecord(title: title,
                                            level: level,
                                            byteStart: chapterStart,
                                            byteEnd: clamped,
                                            charCount: chapterChars,
                                            isContinuation: continuation))
            chapterChars = 0
            bodyChars = 0
        }

        func beginChapter(at start: Int,
                          newTitle: String,
                          newLevel: Int,
                          isContinuation: Bool) {
            chapterStart = min(max(start, 0), total)
            title = newTitle
            level = newLevel
            chapterChars = 0
            bodyChars = 0
            continuation = isContinuation
            if !isContinuation {
                continuationBaseTitle = newTitle
                continuationIndex = 0
            }
        }

        /// 续段标题：首段「（续）」，之后「（续 2）」「（续 3）」……
        func nextContinuationTitle() -> String {
            continuationIndex += 1
            return continuationIndex == 1
                ? continuationBaseTitle + "（续）"
                : continuationBaseTitle + "（续 \(continuationIndex)）"
        }

        func appendLine(_ rawLine: String, start: Int, end: Int) {
            // BOM 会被解码到第一行开头，先剥离，否则首个章节标题识别不到。
            let line = rawLine.hasPrefix("\u{FEFF}") ? String(rawLine.dropFirst()) : rawLine
            let lineLength = line.utf16.count + 1

            // 单行超长（例如整本 TXT 没有换行）：按字节比例切分，避免生成巨型章节。
            if end - start > maxLineBytes {
                meaningfulCharacters += max(1, line.trimmed.count)
                closeChapter(upTo: start)
                splitOversizedLine(start: start,
                                   end: end,
                                   firstTitle: title,
                                   fallbackLevel: level,
                                   continuationTitle: { nextContinuationTitle() },
                                   into: &records)
                if hasChapters {
                    beginChapter(at: end,
                                 newTitle: nextContinuationTitle(),
                                 newLevel: level,
                                 isContinuation: true)
                } else {
                    virtualIndex += 1
                    beginChapter(at: end,
                                 newTitle: "正文 \(virtualIndex)",
                                 newLevel: 1,
                                 isContinuation: false)
                }
                return
            }

            let trimmed = line.trimmed
            if !trimmed.isEmpty { meaningfulCharacters += trimmed.count }
            if let heading = matcher.match(trimmed) {
                if bodyChars == 0 {
                    // 还没有正文：直接把本章标题改成新标题（连续标题 / 卷首空行）。
                    if chapterChars == 0 {
                        chapterStart = start
                    }
                    title = heading.title
                    level = heading.level
                    hasChapters = true
                    continuation = false
                    continuationBaseTitle = heading.title
                    continuationIndex = 0
                    chapterChars += lineLength
                } else {
                    closeChapter(upTo: start)
                    beginChapter(at: start,
                                 newTitle: heading.title,
                                 newLevel: heading.level,
                                 isContinuation: false)
                    hasChapters = true
                    chapterChars = lineLength
                }
                return
            }

            chapterChars += lineLength
            if !trimmed.isEmpty { bodyChars += lineLength }

            if chapterChars >= maxChapterCharacters, end > chapterStart {
                closeChapter(upTo: end)
                if hasChapters {
                    beginChapter(at: end,
                                 newTitle: nextContinuationTitle(),
                                 newLevel: level,
                                 isContinuation: true)
                } else {
                    virtualIndex += 1
                    beginChapter(at: end,
                                 newTitle: "正文 \(virtualIndex)",
                                 newLevel: 1,
                                 isContinuation: false)
                }
            }
        }

        // MARK: 逐行扫描

        var position = 0
        var carryText = ""
        var carryStart = -1

        while position < total {
            let proposedEnd = min(position + windowSize, total)
            var decodeEnd = proposedEnd
            if proposedEnd < total {
                decodeEnd = lineBoundaryEnd(data: data,
                                            from: position,
                                            proposedEnd: proposedEnd,
                                            encoding: encoding,
                                            unit: unit)
            }

            var decoded: String?
            var consumedEnd = decodeEnd
            while consumedEnd > position {
                if let text = String(data: data[position..<consumedEnd], encoding: encoding) {
                    decoded = text
                    break
                }
                consumedEnd -= unit
                if decodeEnd - consumedEnd > 16 { break }
            }
            guard let text = decoded, consumedEnd > position else {
                position = max(proposedEnd, position + unit)
                continue
            }

            let newlines = newlineOffsets(data: data,
                                          from: position,
                                          to: consumedEnd,
                                          encoding: encoding,
                                          unit: unit)
            if newlines.isEmpty {
                // 整个窗口没有换行：先缓存，等后续窗口补上换行再落行。
                if carryStart < 0 { carryStart = position }
                carryText += text
                position = consumedEnd
                continue
            }

            let combined = carryText.isEmpty ? text : carryText + text
            let segments = combined.components(separatedBy: "\n")
            var lineStart = carryStart >= 0 ? carryStart : position
            let completeLines = min(newlines.count, segments.count)
            for index in 0..<completeLines {
                let lineEnd = min(newlines[index] + unit, total)
                appendLine(segments[index], start: lineStart, end: lineEnd)
                lineStart = lineEnd
            }

            if segments.count > completeLines {
                let tail = segments[completeLines]
                if tail.isEmpty {
                    carryText = ""
                    carryStart = -1
                } else {
                    carryText = tail
                    carryStart = lineStart
                }
            } else {
                carryText = ""
                carryStart = -1
            }
            position = consumedEnd
        }

        if carryStart >= 0 {
            appendLine(carryText, start: carryStart, end: total)
        }

        closeChapter(upTo: total)

        guard meaningfulCharacters > 0 else {
            throw BookDocumentError.corruptedFile("文件没有可阅读的正文")
        }

        // 丢弃零长度 / 纯空白的章节，保证目录中每一项都能读到正文。
        records = records.filter { $0.byteEnd > $0.byteStart }
        if records.isEmpty {
            // 全文无法按行解析（例如全篇无换行且解码异常）：整篇作为一章兜底。
            let fallbackCount = total
            records = [TXTChapterRecord(title: "正文",
                                        level: 1,
                                        byteStart: 0,
                                        byteEnd: total,
                                        charCount: fallbackCount,
                                        isContinuation: false)]
        }

        // 兜底：最后一个章节必须覆盖到文件末尾，避免尾部内容丢失。
        if let last = records.last, last.byteEnd < total {
            records[records.count - 1].byteEnd = total
        }

        let totalCharacters = records.reduce(0) { $0 + $1.charCount }
        return TXTIndex(version: indexVersion,
                        encodingRaw: encoding.rawValue,
                        byteLength: total,
                        totalCharacters: totalCharacters,
                        chapters: records,
                        ruleVersion: ruleVersion)
    }

    /// 采样前 8KB，控制字符或替换字符过多时判定为非纯文本。
    private static func validatePlainText(data: Data, encoding: String.Encoding) throws {
        let sample = data.prefix(8 * 1024)
        guard let text = String(data: sample, encoding: encoding),
              !text.isEmpty else { return }
        var suspicious = 0
        var total = 0
        for scalar in text.unicodeScalars {
            total += 1
            let value = scalar.value
            if value == 0xFFFD { suspicious += 1; continue }
            if value < 0x20, value != 0x0A, value != 0x0D, value != 0x09 {
                suspicious += 1
            }
        }
        guard total > 0 else { return }
        if Double(suspicious) / Double(total) > 0.02 {
            throw BookDocumentError.corruptedFile("文件不是纯文本，仅支持 TXT 与 EPUB")
        }
    }

    // MARK: - 超长行切分

    private static func splitOversizedLine(start: Int,
                                           end: Int,
                                           firstTitle: String,
                                           fallbackLevel: Int,
                                           continuationTitle: () -> String,
                                           into records: inout [TXTChapterRecord]) {
        let byteLength = end - start
        guard byteLength > 0 else { return }
        let pieces = max(1, Int(ceil(Double(byteLength) / Double(maxLineBytes))))
        let charsPerPiece = max(1, (byteLength / pieces) / 2)
        for index in 0..<pieces {
            let pieceStart = start + byteLength * index / pieces
            let pieceEnd = index == pieces - 1 ? end : start + byteLength * (index + 1) / pieces
            guard pieceEnd > pieceStart else { continue }
            records.append(TXTChapterRecord(title: index == 0 ? firstTitle : continuationTitle(),
                                            level: fallbackLevel,
                                            byteStart: pieceStart,
                                            byteEnd: pieceEnd,
                                            charCount: charsPerPiece,
                                            isContinuation: index > 0))
        }
    }

    // MARK: - 字节扫描

    private static func lineBoundaryEnd(data: Data,
                                        from start: Int,
                                        proposedEnd: Int,
                                        encoding: String.Encoding,
                                        unit: Int) -> Int {
        var index = proposedEnd - unit
        if unit == 2 { index -= (index - start) % 2 }
        while index >= start {
            if isNewline(data: data, at: index, encoding: encoding) { return index + unit }
            index -= unit
        }
        return proposedEnd
    }

    private static func newlineOffsets(data: Data,
                                       from start: Int,
                                       to end: Int,
                                       encoding: String.Encoding,
                                       unit: Int) -> [Int] {
        guard end > start else { return [] }
        var offsets: [Int] = []
        data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> Void in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            var index = start
            while index < end - unit + 1 {
                if unit == 1 {
                    if base[index] == 0x0A { offsets.append(index) }
                    index += 1
                } else {
                    if encoding == .utf16LittleEndian {
                        if base[index] == 0x0A, index + 1 < end, base[index + 1] == 0x00 {
                            offsets.append(index)
                        }
                    } else if base[index] == 0x00, index + 1 < end, base[index + 1] == 0x0A {
                        offsets.append(index)
                    }
                    index += 2
                }
            }
        }
        return offsets
    }

    private static func isNewline(data: Data, at index: Int, encoding: String.Encoding) -> Bool {
        guard index >= 0, index < data.count else { return false }
        switch encoding {
        case .utf16BigEndian:
            return index + 1 < data.count && data[index] == 0x00 && data[index + 1] == 0x0A
        case .utf16LittleEndian:
            return index + 1 < data.count && data[index] == 0x0A && data[index + 1] == 0x00
        default:
            return data[index] == 0x0A
        }
    }
}
