import Foundation
import UniformTypeIdentifiers
import os.log

/// 外部文件在 App 内暂存后的类型。只用于路由，不改变各导入器的解析逻辑。
enum IncomingFileKind: Equatable {
    case bookSourceJSON
    case book
    case font
}

/// 已复制进 App 沙盒的外部文件。
///
/// 系统通过 `onOpenURL` 交付的 URL 可能受安全作用域和临时生命周期约束。
/// 接收方必须在回调内同步调用 `IncomingFileStager.stage`，后续异步任务只接触这里的
/// `url`；业务结束后调用 `remove()` 删除本次接收专属目录。
struct StagedIncomingFile: Identifiable, Sendable {
    let id: UUID
    let originalName: String
    let sourceKey: String
    let url: URL
    let containerURL: URL
    let declaredContentTypeIdentifier: String?

    func remove() {
        try? FileManager.default.removeItem(at: containerURL)
    }
}

enum IncomingFileError: LocalizedError {
    case missing(String)
    case noPermission(String)
    case empty(String)
    case copyFailed(String, String)
    case readFailed(String, String)

    var errorDescription: String? {
        switch self {
        case .missing(let name):
            return "分享文件不存在：\(name)。请重新分享该文件。"
        case .noPermission(let name):
            return "没有读取分享文件的权限：\(name)。请重新分享并允许访问。"
        case .empty(let name):
            return "文件内容为空：\(name)。"
        case .copyFailed(let name, let detail):
            return "无法复制分享文件：\(name)。\(detail)"
        case .readFailed(let name, let detail):
            return "无法读取分享文件：\(name)。\(detail)"
        }
    }
}

enum IncomingFileStager {
    private static let logger = Logger(subsystem: "com.swiftread.app", category: "FileImport")

    /// 在调用方当前生命周期内完成安全作用域访问、文件协调读取和沙盒复制。
    static func stage(_ sourceURL: URL,
                      stagingRoot: URL? = nil) throws -> StagedIncomingFile {
        let name = displayName(for: sourceURL)
        let accessed = sourceURL.startAccessingSecurityScopedResource()
        defer { if accessed { sourceURL.stopAccessingSecurityScopedResource() } }

        do {
            _ = try sourceURL.checkResourceIsReachable()
        } catch {
            throw mapAccessError(error, name: name)
        }

        let manager = FileManager.default
        guard manager.isReadableFile(atPath: sourceURL.path) else {
            throw IncomingFileError.noPermission(name)
        }

        let declaredType = try? sourceURL.resourceValues(forKeys: [.contentTypeKey]).contentType
        if let size = try? sourceURL.resourceValues(forKeys: [.fileSizeKey]).fileSize,
           size == 0 {
            throw IncomingFileError.empty(name)
        }

        let root: URL
        let container: URL
        do {
            root = stagingRoot ?? defaultStagingRoot()
            try manager.createDirectory(at: root, withIntermediateDirectories: true)
            container = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
            try manager.createDirectory(at: container, withIntermediateDirectories: true)
        } catch {
            throw IncomingFileError.copyFailed(name, error.localizedDescription)
        }

        let destination = container.appendingPathComponent(name)
        do {
            try copyFile(from: sourceURL, to: destination)
            guard manager.fileExists(atPath: destination.path),
                  manager.isReadableFile(atPath: destination.path) else {
                throw IncomingFileError.copyFailed(name, "复制后的文件不可读取。")
            }
            let attributes = try? manager.attributesOfItem(atPath: destination.path)
            let size = (attributes?[.size] as? NSNumber)?.int64Value ?? 0
            guard size > 0 else {
                throw IncomingFileError.empty(name)
            }
            logger.info("staged \(name, privacy: .public), bytes=\(size, privacy: .public)")
            return StagedIncomingFile(id: UUID(),
                                      originalName: name,
                                      sourceKey: sourceURL.standardizedFileURL.path,
                                      url: destination,
                                      containerURL: container,
                                      declaredContentTypeIdentifier: declaredType?.identifier)
        } catch {
            try? manager.removeItem(at: container)
            if let incomingError = error as? IncomingFileError {
                throw incomingError
            }
            throw IncomingFileError.copyFailed(name, error.localizedDescription)
        }
    }

    private static func defaultStagingRoot() -> URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory,
                                               in: .userDomainMask)[0]
        return support
            .appendingPathComponent("ImportStaging", isDirectory: true)
            .appendingPathComponent("Incoming", isDirectory: true)
    }

    private static func displayName(for url: URL) -> String {
        let raw = url.lastPathComponent
        let sanitized = raw.replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "\0", with: "")
        if sanitized.isEmpty || sanitized == "." || sanitized == ".." {
            return "未命名文件"
        }
        return sanitized
    }

    private static func mapAccessError(_ error: Error, name: String) -> IncomingFileError {
        let nsError = error as NSError
        if nsError.domain == NSCocoaErrorDomain {
            if nsError.code == NSFileReadNoSuchFileError || nsError.code == NSFileNoSuchFileError {
                return .missing(name)
            }
            if nsError.code == NSFileReadNoPermissionError {
                return .noPermission(name)
            }
        }
        if nsError.domain == NSPOSIXErrorDomain {
            if nsError.code == Int(ENOENT) || nsError.code == Int(ENOTDIR) {
                return .missing(name)
            }
            if nsError.code == Int(EACCES) || nsError.code == Int(EPERM) {
                return .noPermission(name)
            }
        }
        return .readFailed(name, error.localizedDescription)
    }

    private static func copyFile(from source: URL, to destination: URL) throws {
        let manager = FileManager.default
        var coordinationError: NSError?
        var copyError: Error?
        var copied = false

        NSFileCoordinator().coordinate(readingItemAt: source,
                                       options: [],
                                       error: &coordinationError) { readable in
            do {
                try manager.copyItem(at: readable, to: destination)
                copied = true
            } catch {
                copyError = error
            }
        }
        if copied { return }
        if let copyError { throw copyError }

        // 部分 App 自己生成的沙盒文件不参与 NSFileCoordinator，直接复制兜底。
        if coordinationError != nil {
            try? manager.removeItem(at: destination)
            do {
                try manager.copyItem(at: source, to: destination)
                return
            } catch {
                if let coordinationError { throw coordinationError }
                throw error
            }
        }
        throw CocoaError(.fileReadUnknown)
    }
}

/// 结合 UTI、MIME、扩展名和内容判断外部文件类型。
///
/// `.json` / `public.json` / `application/json` 直接进入书源导入；扩展名或类型
/// 不标准时，只有内容能被现有 `BookSourceParser` 解析出可用书源才按 JSON 路由，
/// 普通文本不会仅因以 `{` 或 `[` 开头就被误判。
enum IncomingFileClassifier {
    static func kind(sourceURL: URL, stagedFile: StagedIncomingFile) -> IncomingFileKind {
        let ext = sourceURL.pathExtension.lowercased()
        let declared = stagedFile.declaredContentTypeIdentifier.flatMap(UTType.init)

        if ext == "json" || isJSONType(declared) {
            return .bookSourceJSON
        }
        if ["ttf", "otf", "ttc", "otc"].contains(ext) || declared?.conforms(to: .font) == true {
            return .font
        }
        if ["txt", "text", "epub"].contains(ext)
            || declared?.conforms(to: .plainText) == true
            || isEPUBType(declared) {
            return .book
        }
        if looksLikeBookSourceJSON(at: stagedFile.url) {
            return .bookSourceJSON
        }
        return .book
    }

    /// 暂存失败时用于决定是否展示书源导入错误，避免把普通书籍错误弹到书源页。
    static func isLikelyBookSourceJSON(_ url: URL) -> Bool {
        if url.pathExtension.lowercased() == "json" { return true }
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        let type = try? url.resourceValues(forKeys: [.contentTypeKey]).contentType
        return isJSONType(type)
    }

    private static func isJSONType(_ type: UTType?) -> Bool {
        guard let type else { return false }
        if type.conforms(to: .json) { return true }
        guard let mime = type.preferredMIMEType?.lowercased() else { return false }
        return mime == "application/json" || mime.hasSuffix("+json")
    }

    private static func isEPUBType(_ type: UTType?) -> Bool {
        guard let type else { return false }
        if type.identifier == "org.idpf.epub-container" { return true }
        guard let epub = UTType("org.idpf.epub-container") else { return false }
        return type.conforms(to: epub)
    }

    private static func looksLikeBookSourceJSON(at url: URL) -> Bool {
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe),
              !data.isEmpty,
              let preview = try? BookSourceParser.parse(data: data, origin: url.lastPathComponent) else {
            return false
        }
        return preview.sources.contains(where: \.isUsable)
    }
}
