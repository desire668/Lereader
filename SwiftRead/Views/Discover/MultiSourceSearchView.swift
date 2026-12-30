import SwiftUI
import SwiftData

/// 多书源搜索页。
///
/// 输入书名或作者后按提交键开始搜索，同时向所有「已启用 + 有搜索规则」的书源发请求；
/// 结果按书源分列，来源名称始终可见，同名书不会跨书源合并。
struct MultiSourceSearchView: View {
    /// 单源搜索：非 nil 时只搜这一个书源，且不会因为全局配置扩大搜索范围。
    /// 传 nil（默认）保持原有的全部已启用书源搜索。
    var lockedSource: BookSource? = nil

    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var context
    @EnvironmentObject private var appSettings: AppSettings
    @StateObject private var store = BookSourceStore.shared
    @StateObject private var vm = MultiSourceSearchViewModel()

    @State private var detail: SearchDetailTarget?
    /// 锁定书源在使用过程中被停用：停止搜索并提示，不自动重新启用。
    @State private var lockedSourceDisabled = false

    private var accent: Color { Color(hex: appSettings.appAccentHex) }

    /// 参与本轮搜索的书源范围：锁定时永远只有一个，且必须是「当前仍启用」的那一份。
    private var activeSources: [BookSource] {
        guard let lockedSource else { return store.sources }
        return store.sources.filter { $0.id == lockedSource.id && $0.enabled }
    }

    private var searchableSources: [BookSource] { MultiSourceSearchEngine.candidates(from: activeSources) }

    private var isLocked: Bool { lockedSource != nil }
    private var lockedSourceLive: BookSource? { lockedSource.flatMap { locked in activeSources.first } }

    var body: some View {
        NavigationStack {
            List {
                if isLocked {
                    lockedBanner
                }
                if let lockedSource, lockedSourceLive == nil {
                    emptySection(icon: "antenna.radiowaves.left.and.right.slash",
                                 title: "书源已停用",
                                 message: "《\(lockedSource.name)》已被停用或删除，无法搜索。请返回书源管理重新启用。")
                } else if !isLocked, store.sources.isEmpty {
                    emptySection(icon: "books.vertical",
                                 title: "还没有书源",
                                 message: "请先在「设置 - 书源管理」导入阅读 3.0 书源，再回来搜索。")
                } else if searchableSources.isEmpty {
                    emptySection(icon: "magnifyingglass",
                                 title: "没有可搜索的书源",
                                 message: "已导入 \(store.sources.count) 个书源，但都没有配置搜索地址或搜索规则。请先启用具备搜索能力的书源。")
                } else {
                    statusSection
                    resultsSection
                    failureSection
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle(isLocked ? "单源搜索" : "搜索")
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $vm.keyword,
                        placement: .navigationBarDrawer(displayMode: .always),
                        prompt: "书名或作者")
            .onSubmit(of: .search) { startSearch() }
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("关闭") {
                        vm.cancel()
                        dismiss()
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    if vm.phase == .searching {
                        Button("取消搜索") { vm.cancel() }
                            .foregroundStyle(accent)
                    } else {
                        Button {
                            startSearch()
                        } label: {
                            Image(systemName: "magnifyingglass")
                        }
                        .disabled(vm.keyword.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                  || searchableSources.isEmpty)
                    }
                }
            }
            .sheet(item: $detail) { target in
                BookDetailView(source: .discover(target.book, target.source))
                    .environmentObject(appSettings)
            }
            .onChange(of: store.sources) { _, _ in
                guard let lockedSource else { return }
                if store.source(id: lockedSource.id)?.enabled != true {
                    vm.cancel()
                    lockedSourceDisabled = true
                }
            }
            .onDisappear { vm.cancel() }
        }
        .tint(accent)
    }

    /// 锁定书源时明确写出书名源，避免用户以为还在做多源搜索。
    @ViewBuilder
    private var lockedBanner: some View {
        if let lockedSource {
            Section {
                HStack(spacing: 9) {
                    Image(systemName: "lock.fill")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(accent)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("仅搜索书源：\(lockedSource.name)")
                            .font(.system(size: 12.5, weight: .medium))
                            .lineLimit(1)
                        Text(lockedSourceLive == nil ? "该书源当前不可用" : "不会请求其他书源")
                            .font(.system(size: 11))
                            .foregroundStyle(lockedSourceLive == nil ? Color.orange : Color.secondary)
                    }
                    Spacer(minLength: 0)
                }
                .padding(.vertical, 2)
            }
        }
    }

    // MARK: - 状态

    @ViewBuilder
    private var statusSection: some View {
        switch vm.phase {
        case .idle:
            // 单源模式顶部已有「仅搜索书源」横幅，这里不再重复说明；
            // 只在多源模式展示搜索范围，以及书源被停用时的必要警告。
            if !isLocked || lockedSourceDisabled {
                Section {
                    VStack(alignment: .leading, spacing: 6) {
                        if !isLocked {
                            Text("将同时搜索 \(searchableSources.count) 个已启用书源")
                                .font(.system(size: 13, weight: .medium))
                        }
                        if lockedSourceDisabled {
                            Text("当前书源已停用，搜索已停止。返回后重新启用再试。")
                                .font(.system(size: 11.5))
                                .foregroundStyle(Color.orange)
                        }
                    }
                    .padding(.vertical, 6)
                }
            }
        case .searching:
            Section {
                HStack(spacing: 10) {
                    ProgressView().controlSize(.small)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("正在搜索…（\(vm.completedCount)/\(vm.totalCount)）")
                            .font(.system(size: 13, weight: .medium))
                        Text("已完成 \(vm.hits.count) 条结果，其余书源仍在请求")
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                }
                .padding(.vertical, 2)
            }
        case .finished, .cancelled:
            if let summary = vm.summary {
                Section {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(headline(summary))
                            .font(.system(size: 13, weight: .medium))
                        Text(detailLine(summary))
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 2)
                }
            }
        }
    }

    private func headline(_ summary: MultiSourceSearchSummary) -> String {
        if vm.phase == .cancelled { return "搜索已取消，以下是已返回的结果" }
        if summary.allFailed { return "所有书源都没有搜到结果" }
        if summary.hitCount == 0 { return "没有找到相关书籍" }
        return "共 \(vm.hits.count) 条结果，来自 \(summary.succeeded) 个书源"
    }

    private func detailLine(_ summary: MultiSourceSearchSummary) -> String {
        var parts: [String] = []
        parts.append("成功 \(summary.succeeded)")
        if summary.failed > 0 { parts.append("失败 \(summary.failed)") }
        if summary.cancelled > 0 { parts.append("取消 \(summary.cancelled)") }
        if summary.total > summary.succeeded + summary.failed + summary.cancelled {
            parts.append("未开始 \(summary.total - summary.succeeded - summary.failed - summary.cancelled)")
        }
        return parts.joined(separator: " · ")
    }

    // MARK: - 结果

    @ViewBuilder
    private var resultsSection: some View {
        if !vm.sourceGroups.isEmpty {
            ForEach(vm.sourceGroups) { group in
                Section {
                    ForEach(group.hits) { hit in
                        row(hit)
                    }
                } header: {
                    HStack {
                        Text(group.sourceName)
                        Spacer()
                        Text("\(group.hits.count) 条")
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    private func row(_ hit: RemoteSearchHit) -> some View {
        Button {
            open(hit)
        } label: {
            // 与全局搜索共用同一行组件：来源标记、最新章节、封面加载行为完全一致。
            SearchResultRow(hit: hit, accent: accent, showsIntro: true)
        }
        .buttonStyle(.plain)
    }

    // MARK: - 失败

    @ViewBuilder
    private var failureSection: some View {
        if !vm.failedResults.isEmpty {
            Section {
                ForEach(vm.failedResults) { result in
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 6) {
                            Text(result.sourceName)
                                .font(.system(size: 13, weight: .medium))
                                .lineLimit(1)
                            Spacer(minLength: 0)
                            Text(result.failure?.label ?? "失败")
                                .font(.system(size: 11))
                                .foregroundStyle(.orange)
                        }
                        if let text = result.errorText, !text.isEmpty {
                            Text(text)
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                        }
                    }
                    .padding(.vertical, 2)
                }
            } header: {
                Text("失败的书源")
            } footer: {
                Text("单个书源失败不影响其他书源。")
                    .font(.system(size: 10.5))
            }
        }
    }

    private func emptySection(icon: String, title: String, message: String) -> some View {
        Section {
            VStack(spacing: 9) {
                Image(systemName: icon)
                    .font(.system(size: 30, weight: .light))
                    .foregroundStyle(accent)
                Text(title).font(.system(size: 15, weight: .medium))
                Text(message)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 24)
        }
    }

    // MARK: - 动作

    private func startSearch() {
        let keyword = vm.keyword
        guard !keyword.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        vm.search(sources: activeSources)
    }

    private func open(_ hit: RemoteSearchHit) {
        guard let source = vm.source(for: hit) else { return }
        detail = SearchDetailTarget(book: hit.book, source: source)
    }
}
