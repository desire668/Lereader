import Foundation
import Combine
import os.log

/// 统一导入服务：本地文件、系统分享、网络 URL、yuedu:// 深链最终都走这里。
@MainActor
final class BookSourceImporter: ObservableObject {
    static let shared = BookSourceImporter()

    /// 待用户确认的导入预览（RootTabView 监听并弹出确认界面）。
    @Published var preview: BookSourceImportPreview?
    @Published var isWorking = false
    @Published var statusText = ""
    @Published var alert: ImportAlert?

    struct ImportAlert: Identifiable {
        let id = UUID()
        let title: String
        let message: String
    }

    /// 落库目标。默认共享仓库；单测可注入临时目录的仓库，验证真实的导入→落盘链路。
    private let store: BookSourceStore

    init(store: BookSourceStore = .shared) {
        self.store = store
    }

    // MARK: - 入口

    /// 本地文件导入（文件选择器或系统分享）。
    func importFromFile(url: URL) async {
        let staged: StagedIncomingFile
        do {
            staged = try IncomingFileStager.stage(url)
        } catch {
            reportIncomingFileError(error)
            return
        }
        defer { staged.remove() }
        await importStagedFile(staged)
    }

    /// 解析已经复制进 App 沙盒的分享文件。
    ///
    /// 外部分享入口必须先在 `onOpenURL` 回调内同步调用 `IncomingFileStager.stage`，
    /// 再把返回的副本交给本方法；本方法不会接触系统临时 URL。
    func importStagedFile(_ file: StagedIncomingFile) async {
        statusText = "正在读取文件…"
        isWorking = true
        defer { isWorking = false }

        let importLog = Logger(subsystem: "com.swiftread.app", category: "Import")
        importLog.info("parser input file: \(file.originalName, privacy: .public)")
        guard FileManager.default.fileExists(atPath: file.url.path) else {
            importLog.fault("staged file missing before parse")
            reportIncomingFileError(IncomingFileError.missing(file.originalName))
            return
        }
        guard FileManager.default.isReadableFile(atPath: file.url.path) else {
            importLog.error("staged file unreadable")
            reportIncomingFileError(IncomingFileError.noPermission(file.originalName))
            return
        }

        do {
            let data = try Data(contentsOf: file.url)
            guard !data.isEmpty else {
                throw IncomingFileError.empty(file.originalName)
            }
            let parsed = try BookSourceParser.parse(data: data, origin: file.originalName)
            importLog.info("parser completed: \(parsed.sources.count, privacy: .public) source(s)")
            present(parsed)
        } catch let error as BookSourceImportError {
            reportIncomingFileError(error)
        } catch let error as IncomingFileError {
            reportIncomingFileError(error)
        } catch {
            reportIncomingFileError(IncomingFileError.readFailed(file.originalName,
                                                                 error.localizedDescription))
        }
    }

    func reportIncomingFileError(_ error: Error) {
        let message = (error as? LocalizedError)?.errorDescription
            ?? error.localizedDescription
        Logger(subsystem: "com.swiftread.app", category: "Import")
            .error("import failed: \(message, privacy: .public)")
        alert = ImportAlert(title: "导入失败", message: message)
    }

    /// 网络 URL 导入（管理页面输入框）。
    func importFromURL(_ raw: String) async {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            alert = ImportAlert(title: "地址为空", message: "请输入书源 JSON 的地址。")
            return
        }
        // 用户也可能直接粘贴 yuedu:// 链接，这里自动转交深链处理。
        if let url = URL(string: trimmed), let scheme = url.scheme?.lowercased(),
           scheme != "http", scheme != "https" {
            if scheme == "yuedu" || scheme == "legado" {
                await importFromDeepLink(url)
            } else {
                alert = ImportAlert(title: "不支持的地址", message: "仅支持 http / https 地址或 yuedu:// 一键导入链接。")
            }
            return
        }
        await downloadAndParse(trimmed)
    }

    /// yuedu://booksource/importonline?src=...
    func importFromDeepLink(_ url: URL) async {
        switch DeepLinkRouter.route(url) {
        case .bookSourceImport(let src):
            await downloadAndParse(src)
        case .failure(let message):
            alert = ImportAlert(title: "链接无法识别", message: message)
        }
    }

    /// 统一下载 + 解析。
    private func downloadAndParse(_ urlString: String) async {
        guard let url = BookSourceNetwork.makeURL(urlString), let scheme = url.scheme?.lowercased() else {
            alert = ImportAlert(title: "地址无效", message: "无法识别的地址：\(urlString)")
            return
        }
        guard scheme == "http" || scheme == "https" else {
            alert = ImportAlert(title: "协议不支持", message: "书源地址必须是 http 或 https，当前为 \(scheme)://。")
            return
        }

        isWorking = true
        statusText = "正在下载书源…"
        defer { isWorking = false }

        do {
            let response = try await BookSourceNetwork.shared.fetch(urlString: url.absoluteString)
            statusText = "正在解析书源…"
            // 内容必须是 JSON；下载到 HTML 错误页时给出明确提示。
            let parsed = try BookSourceParser.parse(data: response.data, origin: url.absoluteString)
            present(parsed)
        } catch let error as BookSourceImportError {
            alert = ImportAlert(title: "导入失败", message: error.errorDescription ?? "未知错误")
        } catch {
            alert = ImportAlert(title: "下载失败", message: error.localizedDescription)
        }
    }

    private func present(_ parsed: BookSourceImportPreview) {
        // 整份文件没有一条可用书源时，直接说明原因，不让用户面对空预览。
        if parsed.sources.allSatisfy({ !$0.isUsable }), let fatal = parsed.fatalError {
            alert = ImportAlert(title: "没有可导入的书源", message: fatal)
            statusText = ""
            return
        }
        var duplicateNames: [String] = []
        let existing = store.existingKeys()
        for item in parsed.sources where item.isUsable {
            let key = BookSourceMaintenance.key(url: item.sourceURL, name: item.name)
            if existing.contains(key) { duplicateNames.append(item.name) }
        }
        preview = BookSourceImportPreview(kind: parsed.kind,
                                          collectionName: parsed.collectionName,
                                          origin: parsed.origin,
                                          sources: parsed.sources,
                                          duplicateNames: duplicateNames,
                                          fatalError: parsed.fatalError)
        statusText = ""
    }

    // MARK: - 落库

    /// 把预览中选中的书源写入仓库。
    ///
    /// 重复条目按用户选择的策略处理：跳过则保留本地版本，覆盖则替换定义但保留书源标识。
    /// 无效条目不会进入 `selected`，但会计入结果，避免「导入 20 条只说成功 3 条」。
    @discardableResult
    func commit(preview: BookSourceImportPreview,
                selected: Set<UUID>,
                policy: BookSourceDuplicatePolicy = .skip) -> BookSourceImportOutcome {
        let items = preview.sources.filter { selected.contains($0.id) && $0.isUsable }
        let invalid = preview.sources.filter { !$0.isUsable }.count
        let models = items.map { item in
            BookSource(id: UUID(),
                       name: item.name,
                       group: item.group,
                       sourceURL: item.sourceURL,
                       type: item.type,
                       enabled: item.enabled,
                       enabledExplore: sourceBool(item.rawJSON, "enabledExplore")
                           ?? !sourceField(item.rawJSON, "exploreUrl").isEmpty,
                       exploreURL: sourceField(item.rawJSON, "exploreUrl"),
                       searchURL: sourceField(item.rawJSON, "searchUrl"),
                       header: sourceField(item.rawJSON, "header"),
                       comment: sourceField(item.rawJSON, "bookSourceComment"),
                       weight: BookSourceWeightRules.nativeWeight(inJSON: item.rawJSON) ?? 0,
                       lastUpdateTime: 0,
                       importedAt: Date(),
                       collectionName: preview.kind == .collection ? preview.collectionName : nil,
                       rawJSON: item.rawJSON)
        }
        let outcome = store.apply(candidates: models,
                                  policy: policy,
                                  invalidCount: invalid)
        self.preview = nil
        var message = outcome.summary
        if outcome.replaced > 0 {
            message += "\n已覆盖的书源保留原有标识与启用状态，书架书籍和阅读进度不受影响。"
        }
        alert = ImportAlert(title: outcome.didChange ? "导入完成" : "没有新增书源", message: message)
        return outcome
    }

    func cancelPreview() {
        preview = nil
    }

    private func sourceField(_ data: Data, _ key: String) -> String {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return "" }
        return object[key] as? String ?? ""
    }

    private func sourceBool(_ data: Data, _ key: String) -> Bool? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        if let value = object[key] as? Bool { return value }
        if let value = object[key] as? NSNumber { return value.boolValue }
        if let value = object[key] as? String {
            switch value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            case "true", "1", "yes": return true
            case "false", "0", "no": return false
            default: return nil
            }
        }
        return nil
    }
}

/// yuedu:// 深链路由。
enum DeepLinkRouter {
    enum Route {
        case bookSourceImport(src: String)
        case failure(String)
    }

    static func route(_ url: URL) -> Route {
        guard let scheme = url.scheme?.lowercased(), scheme == "yuedu" || scheme == "legado" else {
            return .failure("不是书源导入链接（scheme 应为 yuedu）。")
        }
        let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        let host = (components?.host ?? "").lowercased()
        let path = (components?.path ?? "").lowercased()

        // 兼容 yuedu://booksource/importonline 与 yuedu://importonline?src=
        var isImport = false
        if host == "booksource" && (path == "/importonline" || path == "/import") { isImport = true }
        if host == "importonline" { isImport = true }
        if path == "/booksource/importonline" { isImport = true }
        guard isImport else {
            return .failure("暂不支持的链接路径：\(host)\(path)。当前仅支持 booksource/importonline。")
        }

        // URLComponents 会自动做百分号解码；若 URL 本身非法（例如含未编码空格），退回手动解析。
        let items = components?.queryItems ?? manualQueryItems(url)
        guard let raw = items.first(where: { $0.name == "src" })?.value,
              !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return .failure("链接缺少 src 参数，无法确定要下载的书源地址。")
        }

        let src = BookSourceNetwork.unescapeMarkdown(raw)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard let target = URL(string: src), let targetScheme = target.scheme?.lowercased() else {
            return .failure("src 不是有效的地址：\(src)")
        }
        guard targetScheme == "http" || targetScheme == "https" else {
            return .failure("src 只支持 http / https，当前为 \(targetScheme)://")
        }
        return .bookSourceImport(src: target.absoluteString)
    }

    /// 兜底解析：不依赖 `?src=` 字符串截取，按 & 分段后只取 src 参数。
    private static func manualQueryItems(_ url: URL) -> [URLQueryItem] {
        let absolute = url.absoluteString
        guard let questionMark = absolute.firstIndex(of: "?") else { return [] }
        let query = String(absolute[absolute.index(after: questionMark)...])
        return query.split(separator: "&").compactMap { pair in
            let parts = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2 else { return nil }
            let name = String(parts[0])
            let value = String(parts[1]).removingPercentEncoding ?? String(parts[1])
            return URLQueryItem(name: name, value: value)
        }
    }
}
