import SwiftUI
import SwiftData
import UniformTypeIdentifiers
import Combine

enum BookSourceSortMode: String, CaseIterable, Identifiable {
    case smart
    case weight
    case name
    case health

    var id: String { rawValue }

    var title: String {
        switch self {
        case .smart: return "智能排序"
        case .weight: return "按权重排序"
        case .name: return "按名称排序"
        case .health: return "按健康状态排序"
        }
    }
}

/// 书源管理：列表、搜索、启用禁用、编辑、删除、导入与导出。
///
/// 页面分两种模式：
/// - 正常模式：浏览 / 详情 / 单条操作；右上角「+」是唯一的新增书源入口。
/// - 多选模式：选择书源并执行批量启用 / 禁用 / 导出 / 检测 / 删除。
struct BookSourceManagementView: View {
    @Environment(\.modelContext) private var context
    @EnvironmentObject private var appSettings: AppSettings
    @StateObject private var store = BookSourceStore.shared
    @StateObject private var importer = BookSourceImporter.shared
    @StateObject private var diagnostics = BookSourceDiagnostics.shared

    @State private var searchText = ""
    @State private var showFileImporter = false
    @State private var showURLInput = false
    @State private var urlText = ""
    @AppStorage("booksource.management.sort") private var sortModeRaw = BookSourceSortMode.smart.rawValue
    @State private var stateRevision = 0
    @State private var detailSource: BookSource?
    @State private var editingSource: BookSource?
    @State private var deleteTarget: BookSource?
    @State private var exportDocument: BookSourceArchiveDocument?
    @State private var showExporter = false
    @State private var notice: String?
    @State private var exportFilename = "闲阅书源"

    // MARK: 多选状态（唯一事实来源就是 selectedIDs，界面只做映射）
    @State private var isSelectionMode = false
    @State private var selectedIDs: Set<UUID> = []
    /// 待确认的批量删除目标；nil 表示没有弹出确认。
    @State private var batchDeleteTargets: [BookSource]?

    // MARK: 批量检测结果
    @State private var showDetectSummary = false
    /// 书源健康状态筛选（仅多选管理时显示）。
    @State private var healthFilter: HealthFilter = .all

    private enum HealthFilter: String, CaseIterable, Identifiable {
        case all
        case healthy
        case unknown
        case degraded

        var id: String { rawValue }

        var title: String {
            switch self {
            case .all: return "全部"
            case .healthy: return "正常"
            case .unknown: return "未检测"
            case .degraded: return "降级"
            }
        }

        func matches(_ status: BookSourceHealthStatus) -> Bool {
            switch self {
            case .all: return true
            case .healthy: return status == .healthy
            case .unknown: return status == .unknown
            case .degraded: return status == .degraded
            }
        }
    }

    private var accent: Color { Color(hex: appSettings.appAccentHex) }
    private var sortMode: BookSourceSortMode {
        BookSourceSortMode(rawValue: sortModeRaw) ?? .smart
    }

    private var filtered: [BookSource] {
        _ = stateRevision
        let base: [BookSource]
        if searchText.isEmpty {
            base = store.sources
        } else {
            base = store.sources.filter {
                $0.name.localizedCaseInsensitiveContains(searchText)
                    || $0.sourceURL.localizedCaseInsensitiveContains(searchText)
                    || $0.group.localizedCaseInsensitiveContains(searchText)
            }
        }
        let scoped = healthFilter == .all
            ? base
            : base.filter { healthFilter.matches(overallHealth(for: $0)) }
        switch sortMode {
        case .smart:
            return BookSourceScheduler.orderedForManagement(scoped, feature: nil)
        case .weight:
            return scoped.sorted { lhs, rhs in
                let lw = effectiveWeight(for: lhs)
                let rw = effectiveWeight(for: rhs)
                if lw != rw { return lw > rw }
                let lh = overallHealth(for: lhs).scheduleRank
                let rh = overallHealth(for: rhs).scheduleRank
                if lh != rh { return lh < rh }
                return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
            }
        case .name:
            return scoped.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        case .health:
            return scoped.sorted { lhs, rhs in
                let lh = overallHealth(for: lhs).scheduleRank
                let rh = overallHealth(for: rhs).scheduleRank
                if lh != rh { return lh < rh }
                let lw = effectiveWeight(for: lhs)
                let rw = effectiveWeight(for: rhs)
                if lw != rw { return lw > rw }
                return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
            }
        }
    }

    /// 当前选中的书源，按仓库顺序排列（导出、检测都用它）。
    private var selectedSources: [BookSource] {
        store.sources.filter { selectedIDs.contains($0.id) }
    }

    /// 是否已把当前列表全部选中（决定「全选 / 取消全选」文案）。
    private var isAllSelected: Bool {
        BookSourceBatchOperations.isAllSelected(current: selectedIDs,
                                                visibleIDs: filtered.map(\.id))
    }

    /// 选中书源关联的书架远程书籍总数，用于批量删除确认文案。
    private func remoteBookCount(for targets: [BookSource]) -> Int {
        targets.reduce(0) {
            $0 + RemoteShelfService.count(sourceURL: $1.sourceURL, context: context)
        }
    }

    // MARK: - 列表内容

    @ViewBuilder
    private var listContent: some View {
        if isSelectionMode, diagnostics.isRunning {
            Section {
                detectProgressCell
            }
        }

        if store.sources.isEmpty {
            Section {
                emptyState
            }
        } else {
            Section {
                ForEach(filtered) { source in
                    if isSelectionMode {
                        selectionRow(source)
                    } else {
                        row(source)
                    }
                }
                // 多选模式下禁止滑动删除，避免与选择操作打架。
                .onDelete(perform: isSelectionMode ? nil : handleSwipeDelete)
            } header: {
                listHeader
            }
        }
    }

    private var listHeader: some View {
        HStack {
            if isSelectionMode {
                Text("已选 \(selectedIDs.count) / \(store.sources.count)")
                Spacer()
                healthFilterMenu
            } else {
                Text("已导入 \(store.sources.count) 个书源")
                Spacer()
                Text("已启用 \(store.enabledCount)")
            }
        }
    }

    private var healthFilterMenu: some View {
        Menu {
            ForEach(HealthFilter.allCases) { option in
                Button {
                    healthFilter = option
                } label: {
                    if healthFilter == option {
                        Label(option.title, systemImage: "checkmark")
                    } else {
                        Text(option.title)
                    }
                }
            }
        } label: {
            HStack(spacing: 3) {
                Text(healthFilter == .all ? "筛选" : healthFilter.title)
                    .font(.system(size: 13, weight: .medium))
                Image(systemName: "chevron.down")
                    .font(.system(size: 9, weight: .semibold))
            }
            .foregroundStyle(healthFilter == .all ? Color.secondary : accent)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("筛选书源状态")
    }

    var body: some View {
        List {
            listContent
        }
        .listStyle(.insetGrouped)
        .navigationTitle("书源管理")
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $searchText, placement: .navigationBarDrawer(displayMode: .always), prompt: "搜索书源名称 / 地址")
        .onChange(of: store.sources) { _, newValue in
            // 书源集合发生变化（导入覆盖、外部删除）后，清掉已不存在的选中状态。
            selectedIDs = BookSourceBatchOperations.prunedSelection(current: selectedIDs,
                                                                    existingIDs: Set(newValue.map(\.id)))
        }
        .onReceive(NotificationCenter.default.publisher(for: BookSourceHealthManager.didChangeNotification)) { _ in
            stateRevision &+= 1
        }
        .onReceive(NotificationCenter.default.publisher(for: BookSourceWeightStore.didChangeNotification)) { _ in
            stateRevision &+= 1
        }
        .toolbar { toolbarContent }
        .safeAreaInset(edge: .bottom) {
            if isSelectionMode {
                batchActionBar
            }
        }
        // 证书签名 IPA 下 SwiftUI fileImporter 选择文件后回调不触发，
        // 改用 UIKit 原生选择器；文件先复制进沙盒再交给导入服务。
        .sheet(isPresented: $showFileImporter) {
            UIKitDocumentPicker(types: [.json],
                                allowMultiple: false,
                                onPick: { files in
                                    showFileImporter = false
                                    guard let file = files.first else { return }
                                    let url = file.url
                                    Task {
                                        await importer.importFromFile(url: url)
                                    }
                                },
                                onCancel: { showFileImporter = false })
        }
        .sheet(isPresented: $showURLInput) {
            urlInputSheet
        }
        .sheet(item: $detailSource) { source in
            BookSourceDetailView(source: source)
                .environmentObject(appSettings)
        }
        .sheet(item: $editingSource) { source in
            BookSourceEditView(source: source)
                .environmentObject(appSettings)
        }
        .sheet(isPresented: $showDetectSummary) {
            BookSourceBatchDetectSheet(diagnostics: diagnostics,
                                       onFinished: { showDetectSummary = false })
                .environmentObject(appSettings)
        }
        .alert("删除书源？", isPresented: Binding(get: { deleteTarget != nil },
                                                set: { if !$0 { deleteTarget = nil } }),
               presenting: deleteTarget) { source in
            Button("删除", role: .destructive) {
                store.delete(id: source.id)
                selectedIDs.remove(source.id)
                deleteTarget = nil
            }
            Button("取消", role: .cancel) { deleteTarget = nil }
        } message: { source in
            Text(BookSourceMaintenance.deletionMessage(for: source,
                                                      remoteBookCount: RemoteShelfService.count(sourceURL: source.sourceURL,
                                                                                                context: context)))
        }
        .alert("删除所选书源？", isPresented: Binding(get: { batchDeleteTargets != nil },
                                                set: { if !$0 { batchDeleteTargets = nil } }),
               presenting: batchDeleteTargets) { targets in
            Button("删除 \(targets.count) 个书源", role: .destructive) {
                performBatchDelete(targets)
                batchDeleteTargets = nil
            }
            Button("取消", role: .cancel) { batchDeleteTargets = nil }
        } message: { targets in
            Text(BookSourceBatchOperations.deletionMessage(sourceNames: targets.map(\.name),
                                                          remoteBookCount: remoteBookCount(for: targets)))
        }
        .fileExporter(isPresented: $showExporter,
                      document: exportDocument,
                      contentType: .json,
                      defaultFilename: exportFilename) { result in
            switch result {
            case .success:
                notice = "已导出 \(exportFilename)。导出的 JSON 可以重新导入。"
            case .failure(let error):
                notice = "导出失败：\(error.localizedDescription)"
            }
        }
        .alert("提示", isPresented: Binding(get: { notice != nil },
                                          set: { if !$0 { notice = nil } })) {
            Button("好") { notice = nil }
        } message: {
            Text(notice ?? "")
        }
    }

    // MARK: - 工具栏

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        if isSelectionMode {
            ToolbarItem(placement: .topBarTrailing) {
                Button("取消") { exitSelectionMode() }
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button(isAllSelected ? "取消全选" : "全选") { toggleSelectAll() }
                    .disabled(filtered.isEmpty)
            }
        } else {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    enterSelectionMode()
                } label: {
                    Image(systemName: "checklist")
                }
                .disabled(store.sources.isEmpty)
                .accessibilityLabel("批量管理")
            }
            ToolbarItem(placement: .topBarTrailing) {
                moreMenu
            }
        }
    }

    /// 右上角「更多」：排序、导入与导出统一收在这里。
    private var moreMenu: some View {
        Menu {
            Menu {
                Picker("排序方式", selection: $sortModeRaw) {
                    ForEach(BookSourceSortMode.allCases) { mode in
                        Text(mode.title).tag(mode.rawValue)
                    }
                }
            } label: {
                Label("排序", systemImage: "arrow.up.arrow.down")
            }
            Button {
                showFileImporter = true
            } label: {
                Label("从文件导入", systemImage: "doc.badge.plus")
            }
            Button {
                urlText = ""
                showURLInput = true
            } label: {
                Label("从网络地址导入", systemImage: "link")
            }
            Divider()
            Button {
                export(sources: store.sources)
            } label: {
                Label("导出全部（\(store.sources.count)）", systemImage: "square.and.arrow.up")
            }
            .disabled(store.sources.isEmpty)
            if !searchText.isEmpty {
                Button {
                    export(sources: filtered)
                } label: {
                    Label("导出当前筛选（\(filtered.count)）", systemImage: "line.3.horizontal.decrease.circle")
                }
                .disabled(filtered.isEmpty)
            }
        } label: {
            Image(systemName: "ellipsis.circle")
        }
        .accessibilityLabel("更多")
    }

    // MARK: - 多选

    private func enterSelectionMode() {
        isSelectionMode = true
        selectedIDs = []
        healthFilter = .all
    }

    private func exitSelectionMode() {
        isSelectionMode = false
        selectedIDs = []
        healthFilter = .all
    }

    private func toggleSelection(_ id: UUID) {
        selectedIDs = BookSourceBatchOperations.toggledSelection(current: selectedIDs, id: id)
    }

    private func toggleSelectAll() {
        let visible = filtered.map(\.id)
        if BookSourceBatchOperations.isAllSelected(current: selectedIDs, visibleIDs: visible) {
            selectedIDs = BookSourceBatchOperations.deselectAll(current: selectedIDs, visibleIDs: visible)
        } else {
            selectedIDs = BookSourceBatchOperations.selectAll(current: selectedIDs, visibleIDs: visible)
        }
    }

    // MARK: - 批量操作

    private func enableSelected() {
        guard !selectedIDs.isEmpty else { return }
        let changed = store.setEnabled(true, for: selectedIDs)
        notice = changed > 0
            ? "已启用 \(changed) 个书源，发现页与全局搜索会立即使用它们。"
            : "所选书源本来就是启用状态。"
    }

    private func disableSelected() {
        guard !selectedIDs.isEmpty else { return }
        let changed = store.setEnabled(false, for: selectedIDs)
        notice = changed > 0
            ? "已禁用 \(changed) 个书源，它们不再参与发现与搜索。"
            : "所选书源本来就是禁用状态。"
    }

    private func exportSelected() {
        export(sources: selectedSources)
    }

    private func detectSelected() {
        let sources = selectedSources
        guard !sources.isEmpty, !diagnostics.isRunning else { return }
        showDetectSummary = true
        Task { await diagnostics.run(sources: sources) }
    }

    private func performBatchDelete(_ targets: [BookSource]) {
        let ids = Set(targets.map(\.id))
        guard !ids.isEmpty else { return }
        store.delete(ids: ids)
        // 清掉已经失效的选择状态，剩下的选中项继续保留在多选模式里。
        selectedIDs.subtract(ids)
        notice = "已删除 \(ids.count) 个书源。书架书籍、阅读进度与章节缓存均保留。"
    }

    private func handleSwipeDelete(_ indexes: IndexSet) {
        let targets = indexes.map { filtered[$0] }
        store.delete(ids: Set(targets.map(\.id)))
        selectedIDs.subtract(Set(targets.map(\.id)))
    }

    // MARK: - 导出

    private func export(sources: [BookSource]) {
        guard !sources.isEmpty else {
            notice = "没有可导出的书源。"
            return
        }
        do {
            let data = try BookSourceMaintenance.exportData(sources: sources)
            exportFilename = BookSourceMaintenance.exportFilename(sources: sources)
            exportDocument = BookSourceArchiveDocument(data: data)
            showExporter = true
        } catch {
            notice = error.localizedDescription
        }
    }

    // MARK: - 添加

    private var urlInputSheet: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("https://… 或 yuedu://…", text: $urlText, axis: .vertical)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .lineLimit(2...4)
                        .keyboardType(.URL)
                } header: {
                    Text("书源地址")
                } footer: {
                    Text("支持单条书源、书源合集与 yuedu:// 一键导入链接。")
                }
            }
            .navigationTitle("网络导入")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { showURLInput = false; urlText = "" }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("导入") {
                        let text = urlText
                        showURLInput = false
                        urlText = ""
                        Task { await importer.importFromURL(text) }
                    }
                    .disabled(urlText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
        .presentationDetents([.height(280)])
    }

    // MARK: - 行（正常模式）

    private func row(_ source: BookSource) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: source.enabledExplore ? "book.pages" : "book.closed")
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(source.enabled ? accent : Color.secondary)
                .frame(width: 26, height: 26)
                .background((source.enabled ? accent : Color.secondary).opacity(0.12),
                            in: RoundedRectangle(cornerRadius: 7, style: .continuous))

            VStack(alignment: .leading, spacing: 4) {
                Text(source.name)
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)

                HStack(spacing: 6) {
                    tag(Self.typeLabel(for: source), color: .secondary)
                    if let collection = source.collectionName {
                        tag("集合：\(collection)", color: accent)
                    } else {
                        tag("单条书源", color: .secondary)
                    }
                    if !source.group.isEmpty {
                        tag(source.group, color: .secondary)
                    }
                }

                if !source.sourceURL.isEmpty {
                    Text(source.sourceURL)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }

                HStack(spacing: 6) {
                    tag(weightTagText(for: source), color: .secondary)
                    tag("有效 \(effectiveWeight(for: source))", color: accent)
                    tag(overallHealth(for: source).title, color: healthColor(for: source))
                }

                Text(statusText(for: source))
                    .font(.system(size: 11))
                    .foregroundStyle(source.enabled ? accent : Color.secondary)

                Text(lastSuccessText(for: source))
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }

            Spacer(minLength: 4)

            Toggle("", isOn: Binding(
                get: { source.enabled },
                set: { store.setEnabled($0, for: source.id) }
            ))
            .labelsHidden()
            .tint(accent)
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
        .onTapGesture { detailSource = source }
        // 长按直接进入多选并选中这一条，符合列表管理的常见习惯。
        .onLongPressGesture(minimumDuration: 0.4) {
            enterSelectionMode()
            selectedIDs.insert(source.id)
        }
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            Button(role: .destructive) {
                deleteTarget = source
            } label: {
                Label("删除", systemImage: "trash")
            }
            Button {
                editingSource = source
            } label: {
                Label("编辑", systemImage: "pencil")
            }
            .tint(.orange)
            Button {
                export(sources: [source])
            } label: {
                Label("导出", systemImage: "square.and.arrow.up")
            }
            .tint(.blue)
        }
    }

    // MARK: - 行（多选模式）

    private func selectionRow(_ source: BookSource) -> some View {
        let isSelected = selectedIDs.contains(source.id)
        return HStack(alignment: .top, spacing: 12) {
            Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                .font(.system(size: 20, weight: .medium))
                .foregroundStyle(isSelected ? accent : Color.secondary.opacity(0.55))
                .frame(width: 28, height: 28)
                .animation(.easeInOut(duration: 0.12), value: isSelected)

            VStack(alignment: .leading, spacing: 4) {
                Text(source.name)
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)

                if !source.sourceURL.isEmpty {
                    Text(source.sourceURL)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }

                Text(source.enabled ? "已启用" : "已禁用")
                    .font(.system(size: 11))
                    .foregroundStyle(source.enabled ? accent : Color.secondary)

                Text("权重 \(effectiveWeight(for: source)) · \(overallHealth(for: source).title)")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }

            Spacer(minLength: 4)
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
        .onTapGesture { toggleSelection(source.id) }
        .opacity(isSelected ? 1 : 0.82)
    }

    private func statusText(for source: BookSource) -> String {
        let capabilities = BookSourceMaintenance.capabilities(of: source)
        if !source.enabled { return "已禁用 · 不参与发现与搜索" }
        var parts = ["已启用"]
        if capabilities.hasExplore { parts.append("可浏览发现") }
        if capabilities.canSearch { parts.append("可搜索") }
        if parts.count == 1 { parts.append("未配置发现与搜索规则") }
        return parts.joined(separator: " · ")
    }

    private func effectiveWeight(for source: BookSource) -> Int {
        BookSourceWeightStore.shared.effectiveWeight(for: source)
    }

    private func weightTagText(for source: BookSource) -> String {
        if let native = BookSourceWeightRules.nativeWeight(of: source) {
            return "原生 \(native)"
        }
        return "原生 —"
    }

    private func overallHealth(for source: BookSource) -> BookSourceHealthStatus {
        BookSourceHealthManager.shared.overallStatus(sourceID: source.id,
                                                     enabled: source.enabled)
    }

    private func healthColor(for source: BookSource) -> Color {
        switch overallHealth(for: source) {
        case .healthy: return .green
        case .degraded: return .orange
        case .coolingDown: return .red
        case .unknown: return .secondary
        case .disabled: return .secondary
        }
    }

    private func lastSuccessText(for source: BookSource) -> String {
        let dates = BookSourceHealthManager.shared.record(for: source.id)?
            .features.values.compactMap(\.lastSuccessAt) ?? []
        guard let latest = dates.max() else { return "最近成功 无" }
        return "最近成功 " + latest.formatted(.dateTime.month(.twoDigits)
            .day(.twoDigits).hour().minute())
    }

    private func tag(_ text: String, color: Color) -> some View {
        Text(text)
            .font(.system(size: 10))
            .foregroundStyle(color)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(color.opacity(0.10), in: Capsule())
    }

    /// 书源类型标签：显示**识别后的业务类型**，而不是原始 `bookSourceType`。
    ///
    /// 松子漫画声明为 0（文本），但业务上是漫画源；按原始字段显示「文本」
    /// 会让用户以为识别错了。手动覆盖优先于自动识别。
    private static func typeLabel(for source: BookSource) -> String {
        let record = BookSourceContentKindStore.shared.record(for: source)
        switch record.effectiveKind {
        case .novel: return "小说"
        case .comic: return "漫画"
        case .unknown:
            // 未识别时退回原始字段，至少让用户知道书源声明了什么。
            return "未识别（声明 \(source.type)）"
        }
    }

    private var emptyState: some View {
        VStack(spacing: 10) {
            Image(systemName: "books.vertical")
                .font(.system(size: 34, weight: .light))
                .foregroundStyle(accent)
            Text("还没有书源")
                .font(.system(size: 15, weight: .medium))
            Text("点击右上角「更多」，从文件或网络地址导入阅读 3.0 书源")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 26)
    }

    // MARK: - 批量操作栏

    private var batchActionBar: some View {
        VStack(spacing: 0) {
            Divider()
            HStack(spacing: 14) {
                Text("已选 \(selectedIDs.count)")
                    .font(.system(size: 12, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)

                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 20) {
                        batchBarButton("启用所选", "checkmark.circle") { enableSelected() }
                        batchBarButton("禁用所选", "minus.circle") { disableSelected() }
                        batchBarButton("导出所选", "square.and.arrow.up") { exportSelected() }
                        batchBarButton("检测所选", "waveform.path.ecg") { detectSelected() }
                            .disabled(selectedIDs.isEmpty || diagnostics.isRunning)
                        batchBarButton("删除所选", "trash", role: .destructive) {
                            batchDeleteTargets = selectedSources
                        }
                    }
                    .padding(.vertical, 2)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
        }
        .background(.bar)
    }

    private func batchBarButton(_ title: String,
                                _ symbol: String,
                                role: ButtonRole? = nil,
                                action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: symbol)
                .font(.system(size: 13, weight: .medium))
        }
        .buttonStyle(.borderless)
        .tint(role == .destructive ? .red : accent)
        .disabled(selectedIDs.isEmpty)
        .accessibilityLabel(title)
    }

    // MARK: - 批量检测进度（列表内）

    private var detectProgressCell: some View {
        VStack(alignment: .leading, spacing: 8) {
            ProgressView(value: Double(diagnostics.finished),
                         total: Double(max(diagnostics.total, 1)))
                .tint(accent)
            Text("\(diagnostics.finished)/\(diagnostics.total) · \(diagnostics.currentName)")
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .padding(.vertical, 4)
    }
}

// MARK: - 批量检测结果页

/// 批量检测的汇总浮层：运行中显示进度，结束后显示通过 / 失败 / 不支持统计与失败归因，
/// 并可进入完整兼容性检测报告页查看逐项细节。
struct BookSourceBatchDetectSheet: View {
    @ObservedObject var diagnostics: BookSourceDiagnostics
    var onFinished: () -> Void

    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var appSettings: AppSettings
    @State private var showFullReport = false

    private var summary: BookSourceBatchOperations.DetectSummary {
        BookSourceBatchOperations.detectSummary(reports: diagnostics.reports)
    }

    var body: some View {
        NavigationStack {
            Group {
                if diagnostics.isRunning {
                    runningView
                } else if diagnostics.reports.isEmpty {
                    VStack(spacing: 8) {
                        Image(systemName: "waveform.path.ecg")
                            .font(.system(size: 30, weight: .light))
                            .foregroundStyle(.secondary)
                        Text(diagnostics.isCancelled ? "检测已取消" : "没有检测结果")
                            .font(.system(size: 14, weight: .medium))
                    }
                } else {
                    resultListView
                }
            }
            .navigationTitle("批量检测")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if diagnostics.isRunning {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("取消检测") { diagnostics.cancelRun() }
                    }
                } else {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("完成") { dismiss(); onFinished() }
                    }
                }
            }
            .navigationDestination(isPresented: $showFullReport) {
                BookSourceCompatibilityView()
            }
        }
        .tint(Color(hex: appSettings.appAccentHex))
        .interactiveDismissDisabled(diagnostics.isRunning)
    }

    private var runningView: some View {
        VStack(spacing: 14) {
            ProgressView(value: Double(diagnostics.finished),
                         total: Double(max(diagnostics.total, 1)))
                .padding(.horizontal, 40)
            Text("\(diagnostics.finished)/\(diagnostics.total) · \(diagnostics.currentName)")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
            Button("取消检测", role: .destructive) { diagnostics.cancelRun() }
                .font(.system(size: 13))
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var resultListView: some View {
        List {
            Section {
                VStack(alignment: .leading, spacing: 6) {
                    Text(BookSourceBatchOperations.summaryLine(summary,
                                                              unfinished: diagnostics.unfinishedCount))
                        .font(.system(size: 14, weight: .semibold))
                    let reasons = summary.reasonCounts.sorted { $0.key < $1.key }
                    if !reasons.isEmpty {
                        Text("失败原因：" + reasons.map {
                            "\(BookSourceBatchOperations.reasonLabel($0.key)) × \($0.value)"
                        }.joined(separator: "，"))
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                    }
                    if diagnostics.unfinishedCount > 0 {
                        Text("检测被取消，\(diagnostics.unfinishedCount) 个书源未完成检测。")
                            .font(.system(size: 11.5))
                            .foregroundStyle(.orange)
                    }
                }
                .padding(.vertical, 2)
            }

            Section("各书源结果") {
                ForEach(diagnostics.reports) { report in
                    HStack(spacing: 10) {
                        Image(systemName: report.failCount == 0
                              ? (report.scored == 0 ? "minus.circle" : "checkmark.circle.fill")
                              : "xmark.circle.fill")
                            .foregroundStyle(report.failCount == 0
                                             ? (report.scored == 0 ? Color.secondary : Color.green)
                                             : Color.red)
                            .font(.system(size: 14))
                        VStack(alignment: .leading, spacing: 2) {
                            Text(report.name)
                                .font(.system(size: 13.5, weight: .medium))
                                .lineLimit(1)
                            Text(report.failCount == 0
                                 ? (report.scored == 0 ? "未配置可检测的规则" : "\(report.passCount)/\(report.scored) 项通过")
                                 : (firstFailureLabel(report) + " · \(report.passCount)/\(report.scored) 项通过"))
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                        }
                        Spacer(minLength: 0)
                    }
                }
            }

            Section {
                Button {
                    showFullReport = true
                } label: {
                    Label("查看详细报告", systemImage: "doc.text.magnifyingglass")
                }
            } footer: {
                Text("检测失败不会自动禁用或删除书源。")
            }
        }
        .listStyle(.insetGrouped)
    }

    private func firstFailureLabel(_ report: SourceDiagnosticReport) -> String {
        if let stage = report.stages.first(where: { $0.status == .fail }) {
            let reason = stage.reason.map(BookSourceBatchOperations.reasonLabel) ?? "失败"
            return reason + "：" + stage.detail
        }
        return "失败"
    }
}

// MARK: - 编辑

struct BookSourceEditView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var context
    @EnvironmentObject private var appSettings: AppSettings
    @StateObject private var store = BookSourceStore.shared
    @StateObject private var kindStore = BookSourceContentKindStore.shared

    let source: BookSource
    @State private var name: String
    @State private var group: String
    @State private var url: String
    @State private var kindOverride: BookContentKindOverride
    @State private var errorMessage: String?

    init(source: BookSource) {
        self.source = source
        _name = State(initialValue: source.name)
        _group = State(initialValue: source.group)
        _url = State(initialValue: source.sourceURL)
        _kindOverride = State(initialValue: BookSourceContentKindStore.shared
            .record(for: source).override)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("基本信息") {
                    TextField("书源名称", text: $name)
                    TextField("分组", text: $group)
                    TextField("书源地址", text: $url)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                }

                Section("内容类型") {
                    Picker("内容类型", selection: $kindOverride) {
                        ForEach(BookContentKindOverride.allCases, id: \.self) { option in
                            Text(option.title).tag(option)
                        }
                    }
                    .pickerStyle(.segmented)
                    // 自动识别结果展示在下方：用户需要知道「自动」意味着什么。
                    // 这不是冗余说明，而是选择「自动」时的必要信息。
                    if kindOverride == .auto {
                        HStack(spacing: 6) {
                            Text("识别为")
                                .font(.system(size: 12))
                                .foregroundStyle(.secondary)
                            Text(detectedRecord.resolved.kind.title)
                                .font(.system(size: 12, weight: .medium))
                            Text(detectedRecord.resolved.evidence.title)
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                Section {
                    Text("规则来自原始 JSON，这里只可修改名称、分组、地址与内容类型。")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                    Text("修改地址时会同步更新书架里来自该书源的书籍，阅读进度不变。")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle("编辑书源")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") { save() }
                        .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .alert("无法保存", isPresented: Binding(get: { errorMessage != nil },
                                                  set: { if !$0 { errorMessage = nil } })) {
                Button("好") { errorMessage = nil }
            } message: {
                Text(errorMessage ?? "")
            }
        }
        .tint(Color(hex: appSettings.appAccentHex))
    }

    /// 当前书源的自动识别记录（不受本地未保存的 override 影响）。
    private var detectedRecord: BookSourceContentKindStore.Record {
        kindStore.record(for: source)
    }

    private func save() {
        // 校验放在保存时而不是输入时，避免用户边打字边被报错打断。
        if let problem = BookSourceMaintenance.editValidation(name: name,
                                                              url: url,
                                                              existing: store.sources,
                                                              originalID: source.id) {
            errorMessage = problem
            return
        }
        let trimmedURL = url.trimmingCharacters(in: .whitespacesAndNewlines)
        // 更换域名时同步迁移规则里的旧域名、分类 / 搜索地址与请求头。
        var updated = BookSourceMaintenance.migratedSource(source, toURL: trimmedURL)
        updated.name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        updated.group = group.trimmingCharacters(in: .whitespacesAndNewlines)
        store.update(updated)
        // 地址或名称变了，书架里的 RemoteBookLink 要跟着改，否则按 URL 兜底会失效。
        RemoteShelfService.migrateLinks(from: source, to: updated, context: context)
        if source.sourceURL != updated.sourceURL {
            let transform = BookSourceMaintenance.domainReplacer(from: source.sourceURL,
                                                                 to: updated.sourceURL)
            // 变量按地址归档：连键带值一起迁，值里的旧域名也替换掉。
            BookSourceVariableStore.shared.migrateScope(from: source.sourceURL,
                                                        to: updated.sourceURL,
                                                        transformValue: transform)
            // Cookie 同样按地址归档，域名跟着一起迁移，登录态不会因换域名丢失。
            BookSourceCookieStore.shared.migrateScope(from: source.cookieScope,
                                                      to: updated.cookieScope,
                                                      rewritingDomain: transform)
        }
        // 类型覆盖按「新地址」落库：地址变了以后识别记录也要跟着搬，
        // 否则用户的手动选择会留在旧键上，等于白设。
        kindStore.setOverride(kindOverride, for: updated)
        kindStore.prune(keeping: store.sources)
        // 类型变了要同步书架里已有的书籍，否则旧书还按旧类型进阅读器。
        RemoteShelfService.syncComicFlag(for: updated, kind: kindStore.kind(of: updated), context: context)
        dismiss()
    }
}
