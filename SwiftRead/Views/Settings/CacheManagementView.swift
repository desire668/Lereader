import SwiftUI

/// 缓存管理：展示真实占用、按大类分组、分类清理与一键清理。
///
/// 不触碰任何用户数据 —— 可清理范围由 `CacheKind` 从类型层面限定，
/// 书籍原文件、书源 JSON、Cookie、进度、书签、笔记都不在其中。
struct CacheManagementView: View {
    @EnvironmentObject private var appSettings: AppSettings
    @StateObject private var service = CacheService.shared
    @State private var showClearAllConfirm = false
    @State private var pendingKind: CacheKind?
    @State private var showCleanExpiredConfirm = false
    @State private var message: String?

    /// 强调色跟随「外观 → 主题色」。
    private var accent: Color { Color(hex: appSettings.appAccentHex) }

    private var isWorking: Bool { service.isScanning || service.isCleaning }

    var body: some View {
        List {
            overviewSection
            groupSections
            actionsSection
            if isWorking {
                workingSection
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("缓存管理")
        .navigationBarTitleDisplayMode(.inline)
        .task { await service.refresh() }
        .refreshable { await service.refresh() }
        .confirmationDialog(clearAllTitle,
                            isPresented: $showClearAllConfirm,
                            titleVisibility: .visible) {
            Button("清理全部缓存", role: .destructive) {
                Task { await clearAll() }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("将清理漫画图片、章节正文、书源图片、EPUB 解析、TXT 索引、网络缓存和临时文件。\n\n不会删除：书籍原文件、书源与 Cookie、阅读进度、书签、笔记、字体与主题。")
        }
        .confirmationDialog(pendingKind.map { "清理「\($0.title)」？" } ?? "清理缓存",
                            isPresented: Binding(get: { pendingKind != nil },
                                                 set: { if !$0 { pendingKind = nil } }),
                            titleVisibility: .visible) {
            Button("清理", role: .destructive) {
                guard let kind = pendingKind else { return }
                pendingKind = nil
                Task { await clean(kind) }
            }
            Button("取消", role: .cancel) { pendingKind = nil }
        } message: {
            Text(pendingKind.map { "清理后重新\($0.group == .comic ? "阅读" : "浏览")时会重新下载。" } ?? "")
        }
        .confirmationDialog(expiredTitle,
                            isPresented: $showCleanExpiredConfirm,
                            titleVisibility: .visible) {
            Button("清理过期缓存", role: .destructive) {
                Task { await cleanExpired() }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("只删除超过保留期的缓存文件，未过期的缓存不受影响。")
        }
        .alert("提示", isPresented: Binding(get: { message != nil },
                                          set: { if !$0 { message = nil } })) {
            Button("好") { message = nil }
        } message: {
            Text(message ?? "")
        }
    }

    // MARK: - 总览

    private var overviewSection: some View {
        Section {
            HStack(alignment: .center, spacing: 14) {
                ZStack {
                    Circle()
                        .fill(accent.opacity(0.1))
                        .frame(width: 54, height: 54)
                    Image(systemName: "internaldrive")
                        .font(.system(size: 22, weight: .light))
                        .foregroundStyle(accent)
                }
                VStack(alignment: .leading, spacing: 3) {
                    Text("磁盘缓存总占用")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                    Text(CacheFormatter.bytes(service.totalDiskBytes))
                        .font(.system(size: 24, weight: .semibold, design: .rounded))
                        .monospacedDigit()
                }
                Spacer()
                VStack(alignment: .trailing, spacing: 3) {
                    Text("\(service.totalFileCount) 个文件")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                    if service.totalExpiredBytes > 0 {
                        Text("过期 \(CacheFormatter.bytes(service.totalExpiredBytes))")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.orange)
                            .monospacedDigit()
                    }
                }
            }
            .padding(.vertical, 4)

            if let last = service.lastAutoCleanDate {
                infoRow("最近自动清理", value: relativeText(last))
            } else {
                infoRow("最近自动清理", value: "尚未执行")
            }
        } footer: {
            Text("清理范围仅包含可再生成的缓存。书籍原文件、书源与 Cookie、阅读进度、书签、笔记、字体与主题均不会被删除。")
        }
    }

    // MARK: - 分类

    /// 按大类分组展示，组内只显示实际存在的分类，不编造数据。
    @ViewBuilder
    private var groupSections: some View {
        ForEach(CacheGroup.allCases) { group in
            let kinds = CacheKind.allCases.filter { $0.group == group }
            if !kinds.isEmpty {
                Section {
                    ForEach(kinds) { kind in
                        categoryRow(kind)
                    }
                } header: {
                    Text(group.title)
                } footer: {
                    Text(group.detail)
                }
            }
        }
    }

    private func categoryRow(_ kind: CacheKind) -> some View {
        let usage = service.usage(kind)
        return HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(kind.title)
                        .font(.system(size: 15))
                    if usage.expiredCount > 0 {
                        Text("\(usage.expiredCount) 过期")
                            .font(.system(size: 10, weight: .medium))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.orange.opacity(0.15), in: Capsule())
                            .foregroundStyle(.orange)
                    }
                }
                Text(subtitle(for: kind, usage: usage))
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            Spacer(minLength: 6)
            VStack(alignment: .trailing, spacing: 2) {
                Text(CacheFormatter.bytes(usage.bytes))
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                if usage.fileCount > 0 {
                    Text("\(usage.fileCount) 个文件")
                        .font(.system(size: 10))
                        .foregroundStyle(.tertiary)
                        .monospacedDigit()
                }
            }
            Button {
                pendingKind = kind
            } label: {
                Text("清理")
                    .font(.system(size: 12, weight: .medium))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(Color.primary.opacity(0.06), in: Capsule())
            }
            .buttonStyle(.plain)
            .disabled(isWorking || usage.fileCount == 0)
        }
        .padding(.vertical, 2)
    }

    /// 分类副标题：优先显示策略与最近访问，避免只堆一句静态文案。
    private func subtitle(for kind: CacheKind, usage: CacheUsage) -> String {
        let policy = CachePolicyDefaults.policy(for: kind)
        var parts: [String] = []
        if let ttl = policy.timeToLive {
            parts.append("保留 \(policy.title)")
        } else {
            parts.append(policy.title)
        }
        if let oldest = usage.oldestAccess, usage.fileCount > 0 {
            parts.append("最久 \(relativeText(oldest))")
        }
        return parts.joined(separator: " · ")
    }

    // MARK: - 操作

    private var actionsSection: some View {
        Section {
            Button {
                showCleanExpiredConfirm = true
            } label: {
                HStack {
                    Text("清理过期缓存")
                    Spacer()
                    if service.totalExpiredBytes > 0 {
                        Text(CacheFormatter.bytes(service.totalExpiredBytes))
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                }
            }
            .disabled(isWorking || service.totalExpiredCount == 0)

            Button(role: .destructive) {
                showClearAllConfirm = true
            } label: {
                Text("清理全部缓存")
            }
            .disabled(isWorking)
        } header: {
            Text("批量操作")
        }
    }

    private var workingSection: some View {
        Section {
            HStack(spacing: 10) {
                ProgressView()
                Text(service.isCleaning ? "正在清理…" : "正在统计…")
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func infoRow(_ title: String, value: String) -> some View {
        HStack {
            Text(title)
                .font(.system(size: 13))
            Spacer()
            Text(value)
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .monospacedDigit()
        }
    }

    private func relativeText(_ date: Date) -> String {
        let seconds = Date().timeIntervalSince(date)
        // 刚执行完（或时钟微抖动导致「未来」）时，`RelativeDateTimeFormatter`
        // 会输出 "in 0 sec." 这种未来时态，读起来像 bug。
        // 一小时内统一用「X 分钟前 / 刚刚」，更符合用户对「多久前」的直觉。
        if seconds < 60 { return "刚刚" }
        if seconds < 3600 { return "\(Int(seconds / 60)) 分钟前" }
        if seconds < 86400 { return "\(Int(seconds / 3600)) 小时前" }
        return "\(Int(seconds / 86400)) 天前"
    }

    private var clearAllTitle: String {
        "清理全部缓存（\(CacheFormatter.bytes(service.totalDiskBytes))）？"
    }

    private var expiredTitle: String {
        "清理过期缓存（\(CacheFormatter.bytes(service.totalExpiredBytes))）？"
    }

    // MARK: - 动作

    private func clean(_ kind: CacheKind) async {
        let report = await service.clean(kind, onlyExpired: false)
        message = "「\(kind.title)」\(report.summary)"
    }

    private func cleanExpired() async {
        let reports = await service.cleanExpired()
        let freed = reports.reduce(Int64(0)) { $0 + $1.bytesFreed }
        let deleted = reports.reduce(0) { $0 + $1.filesDeleted }
        let failed = reports.reduce(0) { $0 + $1.failures.count }
        if deleted == 0 && failed == 0 {
            message = "没有过期缓存需要清理。"
        } else {
            var text = "已清理 \(deleted) 个过期文件，释放 \(CacheFormatter.bytes(freed))。"
            if failed > 0 { text += "\n\(failed) 个文件删除失败。" }
            message = text
        }
    }

    private func clearAll() async {
        let reports = await service.cleanAll()
        let freed = reports.reduce(Int64(0)) { $0 + $1.bytesFreed }
        let deleted = reports.reduce(0) { $0 + $1.filesDeleted }
        let failed = reports.reduce(0) { $0 + $1.failures.count }
        var text = "已清理 \(deleted) 个文件，释放 \(CacheFormatter.bytes(freed))。"
        if failed > 0 { text += "\n\(failed) 个文件删除失败，可稍后重试。" }
        message = text
    }
}
