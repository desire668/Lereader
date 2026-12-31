import Foundation

/// 单个缓存分类的统计结果。
///
/// 全部字段来自**真实磁盘读取**，没有估算、没有占位数字。
struct CacheUsage: Sendable, Equatable {
    let kind: CacheKind
    /// 文件数量。
    var fileCount: Int = 0
    /// 逻辑大小（各文件 size 之和）。
    var bytes: Int64 = 0
    /// 已过期文件数。
    var expiredCount: Int = 0
    /// 已过期文件占用。
    var expiredBytes: Int64 = 0
    /// 最早的最后访问时间（最久没被碰过的文件）。
    var oldestAccess: Date?
    /// 最新的最后访问时间。
    var newestAccess: Date?

    var isEmpty: Bool { fileCount == 0 }

    /// 过期占比（0...1），用于 UI 提示。
    var expiredRatio: Double {
        guard bytes > 0 else { return 0 }
        return Double(expiredBytes) / Double(bytes)
    }
}

/// 一次清理的结果。
///
/// 记录**实际删除**了多少，而不是「宣称删了多少」：
/// 删除失败会进 `failures`，UI 必须如实展示。
struct CacheCleanupReport: Sendable, Equatable {
    let kind: CacheKind
    /// 清理前该分类的大小。
    var bytesBefore: Int64 = 0
    /// 实际删除的字节数（按成功删除的文件累加）。
    var bytesFreed: Int64 = 0
    /// 实际删除的文件数。
    var filesDeleted: Int = 0
    /// 删除失败的文件与原因。
    var failures: [String] = []
    /// 是否因为「文件正在使用」而跳过。
    var skippedInUse: Int = 0

    var didFail: Bool { !failures.isEmpty }

    /// 给 UI 的一句话摘要。
    var summary: String {
        if filesDeleted == 0 && failures.isEmpty {
            return "没有需要清理的文件"
        }
        var text = "已清理 \(filesDeleted) 个文件，释放 \(CacheFormatter.bytes(bytesFreed))"
        if skippedInUse > 0 {
            text += "，跳过 \(skippedInUse) 个使用中的文件"
        }
        if didFail {
            text += "，\(failures.count) 个失败"
        }
        return text
    }
}

/// 字节格式化（缓存页与清理报告共用）。
enum CacheFormatter {
    static func bytes(_ value: Int64) -> String {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        formatter.allowedUnits = [.useKB, .useMB, .useGB]
        formatter.isAdaptive = true
        return formatter.string(fromByteCount: max(0, value))
    }
}

/// 缓存扫描与清理引擎。
///
/// 设计要点：
/// - **纯文件系统操作**，不依赖 UI / 单例状态，可离线测试（传入自定义根目录）；
/// - 所有遍历都在调用方的后台任务里执行，本类不自己起线程；
/// - 「最后访问时间」取文件 `contentModificationDate`：读取命中时由各 loader
///   刷新它，这样 TTL 才是「最后访问」而不是「创建」；
/// - 删除失败不吞掉，进 `failures` 由 UI 展示。
struct CacheScanner: Sendable {
    /// 缓存根目录（`Caches`）。测试可注入临时目录。
    let cachesRoot: URL
    /// EPUB 资源目录（在 Application Support 下，不在 Caches 里）。
    let epubRoot: URL
    /// TXT 索引所在目录（Library）。
    let libraryRoot: URL
    /// 临时目录。
    let temporaryRoot: URL

    init(cachesRoot: URL,
         epubRoot: URL,
         libraryRoot: URL,
         temporaryRoot: URL) {
        self.cachesRoot = cachesRoot
        self.epubRoot = epubRoot
        self.libraryRoot = libraryRoot
        self.temporaryRoot = temporaryRoot
    }

    /// 生产环境默认根目录。
    static func live() -> CacheScanner {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        return CacheScanner(cachesRoot: caches,
                            epubRoot: AppPaths.epubCache,
                            libraryRoot: AppPaths.library,
                            temporaryRoot: FileManager.default.temporaryDirectory)
    }

    // MARK: - 目录解析

    /// 分类对应的物理目录。`txtIndex` 不是单目录，返回 nil，由专门逻辑处理。
    func directory(for kind: CacheKind) -> URL? {
        switch kind {
        case .comicPages: return cachesRoot.appendingPathComponent("ComicPages", isDirectory: true)
        case .remoteChapters: return cachesRoot.appendingPathComponent("RemoteChapters", isDirectory: true)
        case .paragraphComments: return cachesRoot.appendingPathComponent("ParagraphComments", isDirectory: true)
        case .sourceImages: return cachesRoot.appendingPathComponent("RemoteCovers", isDirectory: true)
        case .epubResources: return epubRoot
        // URLCache 落盘在 `<bundleID>` 子目录里；只统计不直接删（删走系统 API）。
        case .urlCache: return cachesRoot.appendingPathComponent(
            Bundle.main.bundleIdentifier ?? "unknown", isDirectory: true)
        case .temporary: return temporaryRoot
        case .txtIndex: return nil
        }
    }

    // MARK: - 统计

    /// 扫描单个分类。
    ///
    /// - Parameter policy: 过期策略；`nil` 用默认策略。
    func usage(for kind: CacheKind,
               policy: CacheExpirationPolicy? = nil,
               now: Date = Date()) -> CacheUsage {
        let effective = policy ?? CachePolicyDefaults.policy(for: kind)
        if kind == .txtIndex {
            return txtIndexUsage(policy: effective, now: now)
        }
        guard let dir = directory(for: kind) else { return CacheUsage(kind: kind) }
        return directoryUsage(kind: kind, dir: dir, policy: effective, now: now)
    }

    /// 扫描全部分类。
    func usageAll(policies: [CacheKind: CacheExpirationPolicy] = [:],
                  now: Date = Date()) -> [CacheUsage] {
        CacheKind.allCases.map { usage(for: $0, policy: policies[$0], now: now) }
    }

    private func directoryUsage(kind: CacheKind,
                                dir: URL,
                                policy: CacheExpirationPolicy,
                                now: Date) -> CacheUsage {
        var result = CacheUsage(kind: kind)
        // 目录不存在就是 0，不报错（首次安装 / 刚清理过都属正常）。
        guard FileManager.default.fileExists(atPath: dir.path) else { return result }
        guard let enumerator = FileManager.default.enumerator(
            at: dir,
            includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return result }

        for case let url as URL in enumerator {
            guard let values = try? url.resourceValues(
                forKeys: [.fileSizeKey, .isRegularFileKey, .contentModificationDateKey]
            ), values.isRegularFile == true else { continue }
            let size = Int64(values.fileSize ?? 0)
            let accessed = values.contentModificationDate ?? .distantPast
            result.fileCount += 1
            result.bytes += size
            if policy.isExpired(lastAccess: accessed, now: now) {
                result.expiredCount += 1
                result.expiredBytes += size
            }
            if result.oldestAccess == nil || accessed < result.oldestAccess! {
                result.oldestAccess = accessed
            }
            if result.newestAccess == nil || accessed > result.newestAccess! {
                result.newestAccess = accessed
            }
        }
        return result
    }

    /// TXT 索引散落在 Library 根目录，按后缀筛选。
    private func txtIndexUsage(policy: CacheExpirationPolicy, now: Date) -> CacheUsage {
        var result = CacheUsage(kind: .txtIndex)
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: libraryRoot,
            includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return result }

        for url in files where Self.isTXTIndexFile(url) {
            guard let values = try? url.resourceValues(
                forKeys: [.fileSizeKey, .contentModificationDateKey]
            ) else { continue }
            let size = Int64(values.fileSize ?? 0)
            let accessed = values.contentModificationDate ?? .distantPast
            result.fileCount += 1
            result.bytes += size
            if policy.isExpired(lastAccess: accessed, now: now) {
                result.expiredCount += 1
                result.expiredBytes += size
            }
            if result.oldestAccess == nil || accessed < result.oldestAccess! {
                result.oldestAccess = accessed
            }
            if result.newestAccess == nil || accessed > result.newestAccess! {
                result.newestAccess = accessed
            }
        }
        return result
    }

    static func isTXTIndexFile(_ url: URL) -> Bool {
        let name = url.lastPathComponent
        return name.hasSuffix(".txtindex.json") || name.hasSuffix(".pages.json")
    }

    // MARK: - 清理

    /// 清理指定分类。
    ///
    /// - Parameter onlyExpired: true 只删过期文件；false 全删。
    /// - Parameter protectedPaths: 正在使用、不允许删的文件（阅读中打开的那张图等）。
    /// - Parameter byteLimit: 给了就做容量清理（先过期、后 LRU）。
    func clean(kind: CacheKind,
               onlyExpired: Bool,
               policy: CacheExpirationPolicy? = nil,
               protectedPaths: Set<String> = [],
               byteLimit: Int64? = nil,
               now: Date = Date()) -> CacheCleanupReport {
        let effective = policy ?? CachePolicyDefaults.policy(for: kind)
        var report = CacheCleanupReport(kind: kind)

        if kind == .urlCache {
            // URLCache 的落盘目录不允许直接删（会破坏系统索引），
            // 由调用方走 `URLCache.shared.removeAllCachedResponses()`。
            return report
        }

        let targets: [(URL, Int64, Date)]
        if kind == .txtIndex {
            targets = txtIndexFiles()
        } else if let dir = directory(for: kind) {
            targets = files(in: dir)
        } else {
            return report
        }
        // 清理前大小直接由已枚举的文件累加，不再重复遍历一次目录。
        report.bytesBefore = targets.reduce(Int64(0)) { $0 + $1.1 }

        // 决定删哪些。
        var toDelete: [(URL, Int64)] = []
        if onlyExpired {
            for (url, size, accessed) in targets where effective.isExpired(lastAccess: accessed, now: now) {
                toDelete.append((url, size))
            }
        } else {
            toDelete = targets.map { ($0.0, $0.1) }
        }

        // 容量超限：先删过期的（已在上面），再按 LRU 补足。
        //
        // 只在「不是全删」时才做容量裁剪：
        // `onlyExpired == false` 已经要删光全部分类，再算容量没有意义，
        // 硬算会把 `remaining` 算成 0 而跳过 LRU，逻辑看起来对、行为却矛盾。
        if let limit = byteLimit, onlyExpired {
            let total = targets.reduce(Int64(0)) { $0 + $1.1 }
            if total > limit {
                let alreadyFreed = toDelete.reduce(Int64(0)) { $0 + $1.1 }
                var remaining = total - alreadyFreed
                if remaining > limit {
                    // 用路径字符串判断「是否已选中」：`URL` 的 `==` 对
                    // `file:///a/b` 与 `file:///a/b/` 之类差异敏感，
                    // 在这里会导致同一个文件被重复加入删除列表。
                    var selectedPaths = Set(toDelete.map { $0.0.path })
                    // 按最后访问时间升序（最久没碰的优先）。
                    let candidates = targets.sorted { $0.2 < $1.2 }
                    for item in candidates {
                        guard remaining > limit else { break }
                        guard !selectedPaths.contains(item.0.path) else { continue }
                        toDelete.append((item.0, item.1))
                        selectedPaths.insert(item.0.path)
                        remaining -= item.1
                    }
                }
            }
        }

        // 执行删除。
        //
        // 路径比较用 `standardizedFileURL.path`：`FileManager.enumerator` 在
        // 某些沙箱路径下会返回带 `/private` 前缀的 URL，与调用方传入的
        // `protectedPaths` 字符串不一致，直接比较会漏掉保护、误删使用中的文件。
        let protectedNormalized = Set(protectedPaths.map {
            URL(fileURLWithPath: $0).standardizedFileURL.path
        })
        for (url, size) in toDelete {
            if protectedNormalized.contains(url.standardizedFileURL.path) {
                report.skippedInUse += 1
                continue
            }
            do {
                try FileManager.default.removeItem(at: url)
                report.filesDeleted += 1
                report.bytesFreed += size
            } catch {
                report.failures.append("\(url.lastPathComponent)：\(error.localizedDescription)")
            }
        }
        return report
    }

    /// 列出目录下所有普通文件（路径、大小、最后访问时间）。
    private func files(in dir: URL) -> [(URL, Int64, Date)] {
        guard FileManager.default.fileExists(atPath: dir.path),
              let enumerator = FileManager.default.enumerator(
                at: dir,
                includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey, .contentModificationDateKey],
                options: [.skipsHiddenFiles]
              ) else { return [] }
        var result: [(URL, Int64, Date)] = []
        for case let url as URL in enumerator {
            guard let values = try? url.resourceValues(
                forKeys: [.fileSizeKey, .isRegularFileKey, .contentModificationDateKey]
            ), values.isRegularFile == true else { continue }
            result.append((url, Int64(values.fileSize ?? 0),
                           values.contentModificationDate ?? .distantPast))
        }
        return result
    }

    private func txtIndexFiles() -> [(URL, Int64, Date)] {
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: libraryRoot,
            includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }
        return files.filter(Self.isTXTIndexFile).compactMap { url in
            guard let values = try? url.resourceValues(
                forKeys: [.fileSizeKey, .contentModificationDateKey]
            ) else { return nil }
            return (url, Int64(values.fileSize ?? 0),
                    values.contentModificationDate ?? .distantPast)
        }
    }
}
