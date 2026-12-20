import CoreFoundation
import Foundation
#if canImport(FoundationXML)
import FoundationXML
#endif

enum RuntimeInferencePolicy {
    static let minimumBehaviorChangeConfidence = 0.8
    static let highConfidence = 0.85

    static func canChangeBehavior(_ record: RuntimeInferenceRecord) -> Bool {
        canChangeBehavior(confidence: record.confidence)
    }

    static func canChangeBehavior(confidence: Double) -> Bool {
        confidence >= minimumBehaviorChangeConfidence
    }

    static func level(for confidence: Double) -> String {
        if confidence >= highConfidence { return "high" }
        if confidence >= minimumBehaviorChangeConfidence { return "medium" }
        return "low"
    }
}

enum RuntimeInferenceAdoption: String, Codable, Sendable {
    case observed
    case adopted
    case rejectedLowConfidence
    case rejectedOutOfScope
    case rejectedExpired
    case rejectedInvalidPayload
    case overriddenByUser
    case overriddenByDeclaration
    case superseded
}

struct RuntimeInferenceFailure: Codable, Equatable, Sendable {
    let kind: RuntimeInferenceKind
    let reason: String
    let fellBackToDeclaration: Bool
}

struct RuntimeInferenceBatch: Equatable, Sendable {
    let records: [RuntimeInferenceRecord]
    let failures: [RuntimeInferenceFailure]
}

/// 可调试但不保存推断值本身，避免把 Cookie、Token 或响应正文写入日志。
struct RuntimeInferenceAuditEntry: Codable, Equatable, Sendable {
    let timestamp: Date
    let sourceID: UUID
    let sourceName: String
    let stage: BookSourceBusinessStage
    let scopeKind: RuntimeInferenceScopeKind
    let kind: RuntimeInferenceKind
    let dataSource: RuntimeInferenceDataSource
    let confidence: Double
    let evidence: [String]
    let adopted: Bool
    let fellBack: Bool
    let target: String?
    let failureReason: String?
    let requestURL: String
}

final class RuntimeInferenceAuditLog: @unchecked Sendable {
    static let shared = RuntimeInferenceAuditLog()

    private let maxEntries: Int
    private let lock = NSLock()
    private var storage: [RuntimeInferenceAuditEntry] = []

    init(maxEntries: Int = 2_048) {
        self.maxEntries = max(64, maxEntries)
    }

    func append(sourceID: UUID,
                sourceName: String = "",
                stage: BookSourceBusinessStage,
                scopeKind: RuntimeInferenceScopeKind,
                kind: RuntimeInferenceKind,
                dataSource: RuntimeInferenceDataSource,
                confidence: Double,
                evidence: [String],
                adoption: RuntimeInferenceAdoption,
                fellBack: Bool,
                target: String? = nil,
                failureReason: String? = nil,
                requestURL: String,
                timestamp: Date = Date()) {
        let entry = RuntimeInferenceAuditEntry(
            timestamp: timestamp,
            sourceID: sourceID,
            sourceName: sourceName,
            stage: stage,
            scopeKind: scopeKind,
            kind: kind,
            dataSource: dataSource,
            confidence: min(1, max(0, confidence)),
            evidence: evidence,
            adopted: adoption == .adopted,
            fellBack: fellBack,
            target: target,
            failureReason: failureReason,
            requestURL: RuntimeInferenceEngine.sanitizedURL(requestURL))
        lock.lock()
        storage.append(entry)
        if storage.count > maxEntries {
            storage.removeFirst(storage.count - maxEntries)
        }
        lock.unlock()
    }

    func entries(sourceID: UUID? = nil,
                 since: Date? = nil,
                 limit: Int = 512) -> [RuntimeInferenceAuditEntry] {
        lock.lock()
        defer { lock.unlock() }
        var result = storage.filter { entry in
            if let sourceID, entry.sourceID != sourceID { return false }
            if let since, entry.timestamp < since { return false }
            return true
        }
        let clampedLimit = max(0, limit)
        if result.count > clampedLimit {
            result = Array(result.suffix(clampedLimit))
        }
        return result
    }

    func removeAll() {
        lock.lock()
        storage.removeAll()
        lock.unlock()
    }

    var entryCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return storage.count
    }
}

private enum DetectedResponseContentKind: String {
    case html
    case json
    case xml
    case text
    case binary
    case empty

    var mimeType: String? {
        switch self {
        case .html: return "text/html"
        case .json: return "application/json"
        case .xml: return "application/xml"
        case .text: return "text/plain"
        case .binary: return "application/octet-stream"
        case .empty: return nil
        }
    }
}

private struct ContentDetection {
    let kind: DetectedResponseContentKind
    let confidence: Double
    let dataSource: RuntimeInferenceDataSource
    let evidence: [String]
}

private struct JSONInspection {
    var root = "scalar"
    var maxDepth = 0
    var objectCount = 0
    var arrayCount = 0
    var fieldCount = 0
    var itemCount = 0
    var largestStringLength = 0
    var rootFields: [String] = []

    var structure: [String: String] {
        var result = [
            "root": root,
            "maxDepth": "\(maxDepth)",
            "objectCount": "\(objectCount)",
            "arrayCount": "\(arrayCount)",
            "largestStringLength": "\(largestStringLength)"
        ]
        if root == "object" {
            result["fieldCount"] = "\(fieldCount)"
            result["fields"] = rootFields.prefix(8).joined(separator: ",")
        } else if root == "array" {
            result["itemCount"] = "\(itemCount)"
        }
        return result
    }
}

private final class XMLStructureDelegate: NSObject, XMLParserDelegate {
    var rootName = ""
    var elementCount = 0
    var maxDepth = 0
    private var depth = 0

    func parser(_ parser: XMLParser,
                didStartElement elementName: String,
                namespaceURI: String?,
                qualifiedName qName: String?,
                attributes attributeDict: [String: String] = [:]) {
        if rootName.isEmpty { rootName = elementName }
        elementCount += 1
        depth += 1
        maxDepth = max(maxDepth, depth)
    }

    func parser(_ parser: XMLParser,
                didEndElement elementName: String,
                namespaceURI: String?,
                qualifiedName qName: String?) {
        depth = max(0, depth - 1)
    }
}

enum RuntimeInferenceEngine {
    static func inspectResponse(scope: RuntimeInferenceScope,
                                input: BookSourceResponseInferenceInput,
                                producedAt: Date = Date(),
                                lifetime: TimeInterval? = nil) -> RuntimeInferenceBatch {
        let expiresAt = producedAt.addingTimeInterval(lifetime ?? InferenceStore.shared.defaultLifetime)
        let invalidation = RuntimeInferenceInvalidation.standard(validUntil: expiresAt)
        var records: [RuntimeInferenceRecord] = []
        var failures: [RuntimeInferenceFailure] = []

        let headerMIME = mimeType(from: input.headers)
        let detection = detectContentKind(data: input.data, text: input.text)
        var contentEvidence = detection.evidence
        if let headerMIME, let bodyMIME = detection.kind.mimeType,
           headerMIME != bodyMIME,
           !headerMIME.contains("octet-stream") {
            contentEvidence.append("mime-body-conflict:\(headerMIME)->\(bodyMIME)")
        }

        let responseMIME = headerMIME ?? detection.kind.mimeType
        if let responseMIME {
            records.append(makeRecord(
                scope: scope,
                kind: .responseMIME,
                value: .text(responseMIME),
                confidence: headerMIME == nil
                    ? min(0.82, detection.confidence)
                    : 1,
                producedAt: producedAt,
                dataSource: headerMIME == nil ? .responseBody : .responseHeader,
                invalidation: invalidation,
                evidence: headerMIME == nil
                    ? ["inferred-from:\(detection.kind.rawValue)"]
                    : ["http-content-type"]))
        }

        records.append(makeRecord(
            scope: scope,
            kind: .responseContentKind,
            value: .text(detection.kind.rawValue),
            confidence: detection.confidence,
            producedAt: producedAt,
            dataSource: detection.dataSource,
            invalidation: invalidation,
            evidence: contentEvidence))

        if let charset = inferCharset(data: input.data,
                                      explicit: input.requestedCharset,
                                      headers: input.headers,
                                      contentKind: detection.kind) {
            records.append(makeRecord(
                scope: scope,
                kind: .responseCharset,
                value: .text(charset.name),
                confidence: charset.confidence,
                producedAt: producedAt,
                dataSource: charset.dataSource,
                invalidation: invalidation,
                evidence: charset.evidence))
        } else if !input.data.isEmpty,
                  detection.kind != .binary,
                  detection.kind != .empty {
            failures.append(RuntimeInferenceFailure(
                kind: .responseCharset,
                reason: "charset-inference-failed",
                fellBackToDeclaration: true))
        }

        switch detection.kind {
        case .json:
            if let inspection = inspectJSON(input.data) {
                records.append(makeRecord(
                    scope: scope,
                    kind: .jsonStructure,
                    value: .object(inspection.structure),
                    confidence: 0.98,
                    producedAt: producedAt,
                    dataSource: .responseBody,
                    invalidation: invalidation,
                    evidence: ["json-parse-success", "root:\(inspection.root)"]))
                if scope.stage == .content || scope.stage == .comicContent {
                    records.append(makeRecord(
                        scope: scope,
                        kind: .contentStructure,
                        value: .object(contentStructure(from: inspection)),
                        confidence: 0.88,
                        producedAt: producedAt,
                        dataSource: .contentStructure,
                        invalidation: invalidation,
                        evidence: ["json-parse-success", "max-depth:\(inspection.maxDepth)"]))
                }
            } else {
                failures.append(RuntimeInferenceFailure(
                    kind: .jsonStructure,
                    reason: "json-parse-failed",
                    fellBackToDeclaration: true))
            }
        case .xml:
            if let result = inspectXML(text: input.text) {
                records.append(makeRecord(
                    scope: scope,
                    kind: .xmlStructure,
                    value: .object(result),
                    confidence: 0.96,
                    producedAt: producedAt,
                    dataSource: .documentStructure,
                    invalidation: invalidation,
                    evidence: ["xml-parse-success", "root:\(result["root"] ?? "")"]))
            } else {
                failures.append(RuntimeInferenceFailure(
                    kind: .xmlStructure,
                    reason: "xml-parse-failed",
                    fellBackToDeclaration: true))
            }
        case .html:
            inspectDocument(scope: scope,
                            text: input.text,
                            baseURL: input.finalURL,
                            producedAt: producedAt,
                            invalidation: invalidation,
                            records: &records,
                            failures: &failures)
        case .text, .binary, .empty:
            if scope.stage == .content || scope.stage == .comicContent,
               detection.kind == .text {
                let plain = input.text.trimmingCharacters(in: .whitespacesAndNewlines)
                records.append(makeRecord(
                    scope: scope,
                    kind: .contentStructure,
                    value: .object([
                        "kind": "text",
                        "lineCount": "\(plain.components(separatedBy: .newlines).count)",
                        "textLength": "\(plain.count)"
                    ]),
                    confidence: 0.72,
                    producedAt: producedAt,
                    dataSource: .contentStructure,
                    invalidation: invalidation,
                    evidence: ["plain-text-structure"]))
            }
        }

        let normalized = BookSourceResponseInferenceAnalyzer.normalizedURL(input.finalURL)
        if !normalized.isEmpty {
            records.append(makeRecord(
                scope: scope,
                kind: .normalizedURL,
                value: .text(normalized),
                confidence: 1,
                producedAt: producedAt,
                dataSource: .networkObservation,
                invalidation: invalidation,
                evidence: ["url-components-normalized"]))
        }

        let method = input.requestMethod.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        if !method.isEmpty {
            records.append(makeRecord(
                scope: scope,
                kind: .requestMethod,
                value: .text(method),
                confidence: 1,
                producedAt: producedAt,
                dataSource: .requestSpecification,
                invalidation: invalidation,
                evidence: ["request-spec"]))
        }

        if let scopeValue = input.cookieScope?.trimmingCharacters(in: .whitespacesAndNewlines),
           !scopeValue.isEmpty {
            let host = URL(string: input.finalURL)?.host?.lowercased() ?? ""
            records.append(makeRecord(
                scope: scope,
                kind: .cookieState,
                value: .object(["scope": scopeValue, "host": host]),
                confidence: 1,
                producedAt: producedAt,
                dataSource: .cookieStore,
                invalidation: invalidation,
                evidence: ["cookie-scope-observed"]))
        }

        let audit = RuntimeInferenceAuditLog.shared
        for record in records {
            audit.append(sourceID: scope.sourceID,
                         stage: scope.stage,
                         scopeKind: scope.scopeKind,
                         kind: record.kind,
                         dataSource: record.dataSource,
                         confidence: record.confidence,
                         evidence: record.evidence,
                         adoption: .observed,
                         fellBack: false,
                         requestURL: scope.requestURL,
                         timestamp: producedAt)
        }
        for failure in failures {
            audit.append(sourceID: scope.sourceID,
                         stage: scope.stage,
                         scopeKind: scope.scopeKind,
                         kind: failure.kind,
                         dataSource: .responseBody,
                         confidence: 0,
                         evidence: [failure.reason],
                         adoption: .rejectedInvalidPayload,
                         fellBack: failure.fellBackToDeclaration,
                         failureReason: failure.reason,
                         requestURL: scope.requestURL,
                         timestamp: producedAt)
        }
        return RuntimeInferenceBatch(records: records, failures: failures)
    }

    static func preferredContentKind(in records: [RuntimeInferenceRecord]) -> String? {
        records
            .filter { $0.kind == .responseContentKind
                && RuntimeInferencePolicy.canChangeBehavior($0) }
            .max { $0.producedAt < $1.producedAt }?
            .value.textValue
    }

    static func invalidatedByResponseTypeChange(_ old: RuntimeInferenceRecord,
                                                newKind: RuntimeInferenceKind,
                                                newValue: RuntimeInferenceValue) -> Bool {
        guard old.kind == newKind,
              old.kind == .responseContentKind || old.kind == .responseCharset else {
            return false
        }
        return old.value != newValue
    }

    static func sanitizedURL(_ raw: String) -> String {
        guard var components = URLComponents(string: raw) else {
            return raw.components(separatedBy: CharacterSet(charactersIn: "?#")).first ?? ""
        }
        components.user = nil
        components.password = nil
        components.fragment = nil
        if let items = components.queryItems {
            components.queryItems = items.map {
                URLQueryItem(name: $0.name, value: $0.value == nil ? nil : "***")
            }
        }
        return components.string ?? ""
    }

    private static func makeRecord(scope: RuntimeInferenceScope,
                                   kind: RuntimeInferenceKind,
                                   value: RuntimeInferenceValue,
                                   confidence: Double,
                                   producedAt: Date,
                                   dataSource: RuntimeInferenceDataSource,
                                   invalidation: RuntimeInferenceInvalidation,
                                   evidence: [String]) -> RuntimeInferenceRecord {
        RuntimeInferenceRecord(scope: scope,
                               kind: kind,
                               value: value,
                               confidence: confidence,
                               producedAt: producedAt,
                               dataSource: dataSource,
                               invalidation: invalidation,
                               evidence: evidence)
    }

    private static func mimeType(from headers: [String: String]) -> String? {
        guard let contentType = headers.first(where: {
            $0.key.lowercased() == "content-type"
        })?.value else { return nil }
        let mime = contentType.components(separatedBy: ";").first?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased() ?? ""
        return mime.isEmpty ? nil : mime
    }

    private static func detectContentKind(data: Data, text: String) -> ContentDetection {
        if data.isEmpty, text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return ContentDetection(kind: .empty,
                                    confidence: 1,
                                    dataSource: .responseBody,
                                    evidence: ["empty-body"])
        }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = trimmed.lowercased()
        if looksBinary(data) {
            return ContentDetection(kind: .binary,
                                    confidence: 0.96,
                                    dataSource: .responseBody,
                                    evidence: ["binary-byte-pattern"])
        }
        if lower.hasPrefix("{") || lower.hasPrefix("["),
           inspectJSON(data) != nil {
            return ContentDetection(kind: .json,
                                    confidence: 0.98,
                                    dataSource: .responseBody,
                                    evidence: ["json-parse-success"])
        }
        if lower.hasPrefix("<?xml"), inspectXML(text: trimmed) != nil {
            return ContentDetection(kind: .xml,
                                    confidence: 0.96,
                                    dataSource: .documentStructure,
                                    evidence: ["xml-parse-success"])
        }
        let document = HTMLDocument.parse(trimmed)
        let nodes = document.root.descendants()
        let knownHTMLTags: Set<String> = [
            "html", "head", "body", "div", "p", "article", "section",
            "ul", "ol", "li", "a", "img", "script", "span", "h1", "h2"
        ]
        let recognized = nodes.filter { knownHTMLTags.contains($0.tag) }.count
        let hasDocumentTag = nodes.contains {
            $0.tag == "html" || $0.tag == "body" || $0.tag == "head"
        }
        if lower.hasPrefix("<!doctype html")
            || (hasDocumentTag && recognized >= 2) {
            return ContentDetection(kind: .html,
                                    confidence: 0.97,
                                    dataSource: .documentStructure,
                                    evidence: ["html-dom-parse", "elements:\(nodes.count)"])
        }
        if recognized >= 2, lower.contains("</") {
            return ContentDetection(kind: .html,
                                    confidence: 0.9,
                                    dataSource: .documentStructure,
                                    evidence: ["html-tags-recognized:\(recognized)"])
        }
        if lower.hasPrefix("<"), inspectXML(text: trimmed) != nil {
            return ContentDetection(kind: .xml,
                                    confidence: 0.92,
                                    dataSource: .documentStructure,
                                    evidence: ["xml-parse-success"])
        }
        if lower.contains("<"), lower.contains(">"), lower.contains("</") {
            return ContentDetection(kind: .html,
                                    confidence: 0.55,
                                    dataSource: .stringHeuristic,
                                    evidence: ["markup-string-heuristic"])
        }
        return ContentDetection(kind: .text,
                                confidence: 0.72,
                                dataSource: .responseBody,
                                evidence: ["no-structured-marker"])
    }

    private static func looksBinary(_ data: Data) -> Bool {
        guard !data.isEmpty else { return false }
        let prefix = data.prefix(512)
        if prefix.contains(0) { return true }
        let controlCount = prefix.reduce(into: 0) { count, byte in
            if byte < 0x09 || (byte > 0x0D && byte < 0x20) { count += 1 }
        }
        return controlCount > max(1, prefix.count / 10)
    }

    private static func inferCharset(data: Data,
                                     explicit: String?,
                                     headers: [String: String],
                                     contentKind: DetectedResponseContentKind)
    -> (name: String,
        confidence: Double,
        dataSource: RuntimeInferenceDataSource,
        evidence: [String])? {
        if let value = explicit?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty {
            return (value, 1, .requestSpecification, ["explicit-charset"])
        }
        let contentType = headers.first(where: {
            $0.key.lowercased() == "content-type"
        })?.value
        if let value = BookSourceResponseInferenceAnalyzer.charsetFromContentType(contentType) {
            return (value, 0.96, .responseHeader, ["content-type-charset"])
        }
        if contentKind == .html,
           let value = BookSourceResponseInferenceAnalyzer.sniffHTMLCharset(data) {
            return (value, 0.86, .responseBody, ["html-meta-charset"])
        }
        guard !data.isEmpty else { return nil }
        if String(data: data, encoding: .utf8) != nil {
            return ("utf-8", 0.72, .responseBody, ["utf8-decode-success"])
        }
        let gbEncoding = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(
            CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)))
        if String(data: data, encoding: gbEncoding) != nil {
            return ("gb18030", 0.35, .stringHeuristic,
                    ["utf8-decode-failed", "gb18030-decode-success"])
        }
        return nil
    }

    private static func inspectJSON(_ data: Data) -> JSONInspection? {
        guard let object = try? JSONSerialization.jsonObject(with: data,
                                                             options: [.fragmentsAllowed]) else {
            return nil
        }
        var inspection = JSONInspection()
        inspectJSONValue(object, depth: 1, root: true, into: &inspection)
        return inspection
    }

    private static func inspectJSONValue(_ value: Any,
                                         depth: Int,
                                         root: Bool,
                                         into inspection: inout JSONInspection) {
        inspection.maxDepth = max(inspection.maxDepth, depth)
        if let dictionary = value as? [String: Any] {
            inspection.objectCount += 1
            if root {
                inspection.root = "object"
                let keys = dictionary.keys.sorted()
                inspection.fieldCount = keys.count
                inspection.rootFields = keys
            }
            for key in dictionary.keys.sorted() {
                if let child = dictionary[key] {
                    inspectJSONValue(child, depth: depth + 1, root: false, into: &inspection)
                }
            }
            return
        }
        if let array = value as? [Any] {
            inspection.arrayCount += 1
            if root {
                inspection.root = "array"
                inspection.itemCount = array.count
            }
            for child in array {
                inspectJSONValue(child, depth: depth + 1, root: false, into: &inspection)
            }
            return
        }
        if root {
            inspection.root = "scalar"
        }
        if let string = value as? String {
            inspection.largestStringLength = max(inspection.largestStringLength, string.count)
        }
    }

    private static func contentStructure(from inspection: JSONInspection) -> [String: String] {
        [
            "kind": "json",
            "root": inspection.root,
            "maxDepth": "\(inspection.maxDepth)",
            "objectCount": "\(inspection.objectCount)",
            "arrayCount": "\(inspection.arrayCount)",
            "largestStringLength": "\(inspection.largestStringLength)"
        ]
    }

    private static func inspectXML(text: String) -> [String: String]? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("<"),
              let data = trimmed.data(using: .utf8) else {
            return nil
        }
        let delegate = XMLStructureDelegate()
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        guard parser.parse(), !delegate.rootName.isEmpty else { return nil }
        return [
            "root": delegate.rootName,
            "elementCount": "\(delegate.elementCount)",
            "maxDepth": "\(delegate.maxDepth)"
        ]
    }

    private static func inspectDocument(scope: RuntimeInferenceScope,
                                        text: String,
                                        baseURL: String,
                                        producedAt: Date,
                                        invalidation: RuntimeInferenceInvalidation,
                                        records: inout [RuntimeInferenceRecord],
                                        failures: inout [RuntimeInferenceFailure]) {
        let document = HTMLDocument.parse(text)
        let nodes = document.root.descendants()
        let scripts = nodes.filter { $0.tag == "script" }
        let links = nodes.filter { $0.tag == "a" }
        let images = nodes.filter { $0.tag == "img" }
        let paragraphs = nodes.filter { $0.tag == "p" }

        records.append(makeRecord(
            scope: scope,
            kind: .htmlStructure,
            value: .object([
                "elements": "\(nodes.count)",
                "links": "\(links.count)",
                "images": "\(images.count)",
                "scripts": "\(scripts.count)",
                "paragraphs": "\(paragraphs.count)"
            ]),
            confidence: 0.97,
            producedAt: producedAt,
            dataSource: .documentStructure,
            invalidation: invalidation,
            evidence: ["html-dom-parse", "elements:\(nodes.count)"]))

        if let embedded = embeddedJSON(in: scripts) {
            records.append(makeRecord(
                scope: scope,
                kind: .jsonStructure,
                value: .object(embedded.inspection.structure),
                confidence: 0.94,
                producedAt: producedAt,
                dataSource: .embeddedJSON,
                invalidation: invalidation,
                evidence: ["embedded-json", embedded.evidence]))
        } else if scripts.contains(where: {
            ($0.attribute("type") ?? "").lowercased().contains("json")
        }) {
            failures.append(RuntimeInferenceFailure(
                kind: .jsonStructure,
                reason: "embedded-json-parse-failed",
                fellBackToDeclaration: true))
        }

        if scope.stage == .toc {
            inspectChapterLinks(scope: scope,
                                links: links,
                                baseURL: baseURL,
                                producedAt: producedAt,
                                invalidation: invalidation,
                                records: &records)
        }
        if scope.stage == .toc || scope.stage == .content || scope.stage == .comicContent {
            inspectPagination(scope: scope,
                              links: links,
                              baseURL: baseURL,
                              producedAt: producedAt,
                              invalidation: invalidation,
                              records: &records)
        }
        if scope.stage == .content || scope.stage == .comicContent {
            let plain = visibleText(document.root)
            let lines = plain.components(separatedBy: .newlines)
                .filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
            records.append(makeRecord(
                scope: scope,
                kind: .contentStructure,
                value: .object([
                    "kind": "html",
                    "paragraphCount": "\(paragraphs.count)",
                    "imageCount": "\(images.count)",
                    "lineCount": "\(lines.count)",
                    "textLength": "\(plain.trimmingCharacters(in: .whitespacesAndNewlines).count)"
                ]),
                confidence: 0.9,
                producedAt: producedAt,
                dataSource: .contentStructure,
                invalidation: invalidation,
                evidence: ["html-content-structure", "paragraphs:\(paragraphs.count)"]))
        }
        inspectPageContext(scope: scope,
                           document: document,
                           scripts: scripts,
                           producedAt: producedAt,
                           invalidation: invalidation,
                           records: &records)
    }

    private static func embeddedJSON(in scripts: [HTMLNode])
    -> (inspection: JSONInspection, evidence: String)? {
        for script in scripts {
            let type = (script.attribute("type") ?? "").lowercased()
            let identifier = (script.attribute("id") ?? "").lowercased()
            let isJSONBlock = type.contains("json") || identifier == "__next_data__"
            guard isJSONBlock else { continue }
            let raw = script.textContent.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let data = raw.data(using: .utf8),
                  let inspection = inspectJSON(data) else {
                continue
            }
            let label = !type.isEmpty ? "script-type:\(type)" : "script-id:\(identifier)"
            return (inspection, label)
        }
        return nil
    }

    private static func inspectChapterLinks(scope: RuntimeInferenceScope,
                                            links: [HTMLNode],
                                            baseURL: String,
                                            producedAt: Date,
                                            invalidation: RuntimeInferenceInvalidation,
                                            records: inout [RuntimeInferenceRecord]) {
        let chapterPattern = #"第\s*[0-9零一二三四五六七八九十百千万两]+\s*[章节卷回部篇]"#
        let chapterRegex = try? NSRegularExpression(pattern: chapterPattern,
                                                    options: [.caseInsensitive])
        var urls: [String] = []
        var seen = Set<String>()
        var textMatches = 0
        var candidates = 0
        for link in links {
            guard let href = link.attribute("href"),
                  let resolved = resolveURL(href, baseURL: baseURL) else { continue }
            let label = link.textContent.trimmingCharacters(in: .whitespacesAndNewlines)
            let lower = label.lowercased()
            let range = NSRange(location: 0, length: (label as NSString).length)
            let hasChapterText = chapterRegex?.firstMatch(in: label,
                                                         options: [],
                                                         range: range) != nil
                || lower.range(of: #"chapter\s*\d+"#, options: .regularExpression) != nil
            let hrefLower = href.lowercased()
            let hasChapterHref = hrefLower.contains("/chapter/")
                || hrefLower.contains("/read/")
                || hrefLower.contains("chapterid=")
            guard hasChapterText || hasChapterHref else { continue }
            candidates += 1
            if hasChapterText { textMatches += 1 }
            if seen.insert(resolved).inserted {
                urls.append(resolved)
            }
        }
        guard !urls.isEmpty else { return }
        let ratio = candidates > 0 ? Double(textMatches) / Double(candidates) : 0
        let confidence: Double
        if urls.count >= 3, ratio >= 0.8 {
            confidence = 0.92
        } else if urls.count >= 2 {
            confidence = 0.82
        } else {
            confidence = 0.58
        }
        records.append(makeRecord(
            scope: scope,
            kind: .dynamicChapterLinks,
            value: .list(urls),
            confidence: confidence,
            producedAt: producedAt,
            dataSource: .documentStructure,
            invalidation: invalidation,
            evidence: ["chapter-links:\(urls.count)",
                       "chapter-text:\(textMatches)",
                       "link-candidates:\(candidates)"]))
    }

    private static func inspectPagination(scope: RuntimeInferenceScope,
                                          links: [HTMLNode],
                                          baseURL: String,
                                          producedAt: Date,
                                          invalidation: RuntimeInferenceInvalidation,
                                          records: inout [RuntimeInferenceRecord]) {
        struct Candidate {
            let url: String
            let confidence: Double
            let evidence: [String]
        }
        var candidates: [Candidate] = []
        for link in links {
            guard let href = link.attribute("href"),
                  let url = resolveURL(href, baseURL: baseURL) else { continue }
            let rel = (link.attribute("rel") ?? "").lowercased()
            let classes = link.hasClass("next")
                || link.classList.contains(where: { $0.lowercased().contains("next") })
            let label = link.textContent.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let isNextLabel = ["下一页", "下页", "后一页", "next", "next page"].contains(label)
            let isLoadMore = label.contains("加载更多") || label == "more"
            let confidence: Double
            var evidence: [String] = []
            if rel.split(separator: " ").contains("next") {
                confidence = 0.96
                evidence = ["rel-next"]
            } else if classes && isNextLabel {
                confidence = 0.93
                evidence = ["next-class", "next-label"]
            } else if isNextLabel {
                confidence = 0.82
                evidence = ["next-label"]
            } else if isLoadMore {
                confidence = 0.62
                evidence = ["load-more-label"]
            } else {
                continue
            }
            candidates.append(Candidate(url: url,
                                        confidence: confidence,
                                        evidence: evidence))
        }
        guard let best = candidates.enumerated().max(by: { lhs, rhs in
            if lhs.element.confidence == rhs.element.confidence {
                return lhs.offset > rhs.offset
            }
            return lhs.element.confidence < rhs.element.confidence
        })?.element else {
            return
        }
        records.append(makeRecord(
            scope: scope,
            kind: .inferredPaginationURLs,
            value: .list([best.url]),
            confidence: best.confidence,
            producedAt: producedAt,
            dataSource: .documentStructure,
            invalidation: invalidation,
            evidence: best.evidence + ["candidates:\(candidates.count)"]))
    }

    private static func inspectPageContext(scope: RuntimeInferenceScope,
                                           document: HTMLDocument,
                                           scripts: [HTMLNode],
                                           producedAt: Date,
                                           invalidation: RuntimeInferenceInvalidation,
                                           records: inout [RuntimeInferenceRecord]) {
        let scriptText = scripts.map(\.textContent).joined(separator: "\n").lowercased()
        let bodyText = visibleText(document.root)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let networkSignals = ["fetch(", "xmlhttprequest", "$.ajax", "axios.", "java.ajax("]
            .filter { scriptText.contains($0) }
        let domSignals = ["document.write", "innerhtml", "createelement", "reactdom", "hydration"]
            .filter { scriptText.contains($0) }
        let required: Bool
        let confidence: Double
        var evidence = [
            "scripts:\(scripts.count)",
            "static-text-length:\(bodyText.count)"
        ]
        if !networkSignals.isEmpty, bodyText.count < 80 {
            required = true
            confidence = 0.92
            evidence.append("runtime-network-call")
            evidence.append("empty-content-root")
        } else if !networkSignals.isEmpty {
            required = true
            confidence = 0.78
            evidence.append("runtime-network-call")
        } else if !domSignals.isEmpty, bodyText.count < 80 {
            required = true
            confidence = 0.82
            evidence.append("runtime-dom-write")
            evidence.append("empty-content-root")
        } else if bodyText.isEmpty, !scripts.isEmpty {
            required = true
            confidence = 0.7
            evidence.append("script-only-page")
        } else {
            required = false
            confidence = 0.92
            evidence.append("static-content-present")
        }
        records.append(makeRecord(
            scope: scope,
            kind: .pageContextRequirement,
            value: .object([
                "required": required ? "true" : "false",
                "scriptCount": "\(scripts.count)",
                "bodyTextLength": "\(bodyText.count)"
            ]),
            confidence: confidence,
            producedAt: producedAt,
            dataSource: .documentStructure,
            invalidation: invalidation,
            evidence: evidence))
    }

    private static func visibleText(_ root: HTMLNode) -> String {
        var buffer = ""
        appendVisibleText(root, to: &buffer)
        var lines: [String] = []
        for rawLine in buffer.components(separatedBy: .newlines) {
            let line = rawLine.replacingOccurrences(of: "\u{00A0}", with: " ")
                .trimmingCharacters(in: .whitespaces)
            if line.isEmpty {
                if lines.last?.isEmpty == false {
                    lines.append("")
                }
            } else {
                lines.append(line)
            }
        }
        return lines.joined(separator: "\n")
            .trimmingCharacters(in: .newlines)
    }

    private static func appendVisibleText(_ node: HTMLNode, to buffer: inout String) {
        if node.isText {
            buffer += node.text
            return
        }
        let tag = node.tag.lowercased()
        if tag == "script" || tag == "style" {
            return
        }
        if tag == "br" {
            buffer += "\n"
            return
        }
        let blockTags: Set<String> = [
            "p", "div", "h1", "h2", "h3", "h4", "h5", "h6",
            "li", "tr", "blockquote", "section", "article", "dd", "dt"
        ]
        let isBlock = blockTags.contains(tag)
        if isBlock, !buffer.hasSuffix("\n") {
            buffer += "\n"
        }
        for child in node.children {
            appendVisibleText(child, to: &buffer)
        }
        if isBlock, !buffer.hasSuffix("\n") {
            buffer += "\n"
        }
    }

    private static func resolveURL(_ raw: String, baseURL: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !trimmed.hasPrefix("#") else { return nil }
        let lower = trimmed.lowercased()
        guard !lower.hasPrefix("javascript:"),
              !lower.hasPrefix("mailto:"),
              !lower.hasPrefix("tel:") else {
            return nil
        }
        if let url = URL(string: trimmed), let scheme = url.scheme,
           scheme.lowercased() == "http" || scheme.lowercased() == "https" {
            return BookSourceResponseInferenceAnalyzer.normalizedURL(url.absoluteString)
        }
        guard let base = URL(string: baseURL),
              let resolved = URL(string: trimmed, relativeTo: base)?.absoluteURL,
              let scheme = resolved.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            return nil
        }
        return BookSourceResponseInferenceAnalyzer.normalizedURL(resolved.absoluteString)
    }
}
