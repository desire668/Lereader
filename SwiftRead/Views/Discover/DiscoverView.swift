import SwiftUI

/// 发现页首页：已启用书源的入口列表。
///
/// 这里只负责「选哪个书源」：搜索过滤、置顶排序、长按菜单。
/// 书源内部的分类与书籍在 `SourceBrowseView`，两者状态互不影响。
///
/// 展示范围严格限定为 `BookSourceStore.discoverableSources`：禁用的、没有阅读链路的
/// 书源在入口就被排除，搜索、菜单、分类页、单源搜索都不会再看到它们。
/// 发现页与书源管理页读同一份持久化数据，启用状态一变就立即生效。
struct DiscoverView: View {
    @EnvironmentObject private var appSettings: AppSettings
    @StateObject private var store = BookSourceStore.shared

    @State private var query = ""
    @State private var pinnedKeys: [String] = []
    @State private var path: [BookSource] = []
    @State private var searchSource: BookSource?
    @State private var browserSource: BookSource?

    private var accent: Color { Color(hex: appSettings.appAccentHex) }

    /// 发现页数据源：与 `BookSourceStore` 同一份持久化数据派生，不使用快照或独立缓存。
    private var discoverableSources: [BookSource] { store.discoverableSources }

    private var visibleSources: [BookSource] {
        DiscoverSourceCatalog.visibleSources(all: discoverableSources,
                                             query: query,
                                             pinnedKeys: pinnedKeys)
    }

    var body: some View {
        NavigationStack(path: $path) {
            ZStack {
                Color(uiColor: .systemGroupedBackground).ignoresSafeArea()

                VStack(spacing: 0) {
                    searchField
                    if discoverableSources.isEmpty {
                        noSourceState
                    } else if visibleSources.isEmpty {
                        noMatchState
                    } else {
                        sourceList
                    }
                }
            }
            .navigationTitle("发现")
            .navigationBarTitleDisplayMode(.inline)
            .navigationDestination(for: BookSource.self) { source in
                SourceBrowseView(source: source)
                    .environmentObject(appSettings)
            }
            .sheet(item: $searchSource) { source in
                MultiSourceSearchView(lockedSource: source)
                    .environmentObject(appSettings)
            }
            .sheet(item: $browserSource) { source in
                SourceBrowserSheet(source: source)
            }
            .task {
                pinnedKeys = DiscoverPinnedSources.load()
                prunePinnedKeys()
            }
            .onChange(of: store.sources) { _, _ in
                // 书源被删除后清理无效置顶记录；禁用不清理，重新启用要能恢复位置。
                prunePinnedKeys()
                if let searchSource, store.source(id: searchSource.id)?.enabled != true {
                    self.searchSource = nil
                }
            }
        }
        .tint(accent)
    }

    // MARK: - 搜索框

    private var searchField: some View {
        HStack(spacing: 7) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(.secondary)

            TextField("搜索书源名称或描述", text: $query)
                .font(.system(size: 14))
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.search)

            if !query.isEmpty {
                Button {
                    query = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 14))
                        .foregroundStyle(.tertiary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("清空搜索")
            }
        }
        .padding(.horizontal, 12)
        .frame(height: 38)
        .background(Color.primary.opacity(0.06),
                    in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .padding(.horizontal, 16)
        .padding(.top, 6)
        .padding(.bottom, 8)
    }

    // MARK: - 列表

    private var sourceList: some View {
        List {
            ForEach(visibleSources) { source in
                VStack(spacing: 0) {
                    sourceRow(source)
                    Divider()
                        .opacity(0.45)
                        .padding(.leading, 60)
                }
                .listRowInsets(EdgeInsets())
                .listRowSeparator(.hidden)
                .listRowBackground(Color.clear)
                .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                    sourceSwipeActions(source)
                }
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .contentMargins(.bottom, 96, for: .scrollContent)
        .scrollDismissesKeyboard(.immediately)
    }

    private func sourceRow(_ source: BookSource) -> some View {
        let pinned = DiscoverSourceCatalog.isPinned(source, pinnedKeys: pinnedKeys)
        return HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(accent.opacity(0.12))
                Text(initial(of: source.name))
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(accent)
            }
            .frame(width: 34, height: 34)

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 5) {
                    Text(source.name)
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    if pinned {
                        Image(systemName: "pin.fill")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(accent)
                    }
                }
                Text(description(of: source))
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 8)

            Image(systemName: "chevron.right")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.tertiary)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 11)
        .contentShape(Rectangle())
        .onTapGesture { path.append(source) }
        // 长按菜单用系统 contextMenu：动画与系统菜单（如书架「更多」按钮）完全一致。
        .contextMenu { sourceContextMenu(source) }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
        .accessibilityHint("轻点浏览该书源的分类，长按或左滑更多操作")
    }

    private func initial(of name: String) -> String {
        String(name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(1))
    }

    private func description(of source: BookSource) -> String {
        let group = source.displayGroup
        let comment = source.comment.trimmingCharacters(in: .whitespacesAndNewlines)
        return comment.isEmpty ? group : "\(group) · \(comment)"
    }

    // MARK: - 长按菜单

    /// 系统 contextMenu 菜单项（系统自带「取消」，动画与系统菜单一致）。
    @ViewBuilder
    private func sourceContextMenu(_ source: BookSource) -> some View {
        let pinned = DiscoverSourceCatalog.isPinned(source, pinnedKeys: pinnedKeys)
        Button {
            pinAction(source)
        } label: {
            Label(pinned ? "取消置顶" : "置顶",
                  systemImage: pinned ? "pin.slash" : "pin")
        }
        Button {
            searchAction(source)
        } label: {
            Label("使用此源搜索", systemImage: "magnifyingglass")
        }
        Button {
            browserSource = source
        } label: {
            Label("打开源网址", systemImage: "globe")
        }
        Button {
            disableAction(source)
        } label: {
            Label("禁用", systemImage: "power")
        }
    }

    /// 左滑动作：置顶 / 使用此源搜索 / 禁用，与长按菜单共用同一套动作。
    @ViewBuilder
    private func sourceSwipeActions(_ source: BookSource) -> some View {
        let pinned = DiscoverSourceCatalog.isPinned(source, pinnedKeys: pinnedKeys)
        Button {
            pinAction(source)
        } label: {
            Label(pinned ? "取消置顶" : "置顶",
                  systemImage: pinned ? "pin.slash" : "pin")
        }
        .tint(accent)
        Button {
            searchAction(source)
        } label: {
            Label("搜索", systemImage: "magnifyingglass")
        }
        .tint(.blue)
        Button {
            disableAction(source)
        } label: {
            Label("禁用", systemImage: "power")
        }
        .tint(.orange)
    }

    // MARK: - 书源动作

    private func pinAction(_ source: BookSource) {
        togglePin(source)
    }

    private func searchAction(_ source: BookSource) {
        searchSource = source
    }

    private func disableAction(_ source: BookSource) {
        // 真实落盘禁用：书源管理页同步显示禁用，发现页随即移除，全局搜索不再使用。
        store.setEnabled(false, for: source.id)
    }

    // MARK: - 置顶

    private func togglePin(_ source: BookSource) {
        var keys = DiscoverPinnedSources.toggled(source.dedupeKey, in: pinnedKeys)
        keys = DiscoverSourceCatalog.cleanedPinnedKeys(keys, allSources: store.sources)
        pinnedKeys = keys
        DiscoverPinnedSources.save(keys)
    }

    private func prunePinnedKeys() {
        let cleaned = DiscoverSourceCatalog.cleanedPinnedKeys(pinnedKeys, allSources: store.sources)
        guard cleaned != pinnedKeys else { return }
        pinnedKeys = cleaned
        DiscoverPinnedSources.save(cleaned)
    }

    // MARK: - 空状态

    private var noMatchState: some View {
        VStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 26, weight: .light))
                .foregroundStyle(.tertiary)
            Text("没有找到匹配的书源")
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var noSourceState: some View {
        VStack(spacing: 14) {
            Image(systemName: "tray.and.arrow.down")
                .font(.system(size: 34, weight: .light))
                .foregroundStyle(accent)
            Text("还没有启用的书源")
                .font(.system(size: 16, weight: .medium))
            Text("先在「设置 → 书源管理」导入阅读 3.0 书源，\n启用后即可在这里按书源浏览。")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .lineSpacing(3)
            NavigationLink {
                BookSourceManagementView()
                    .environmentObject(appSettings)
            } label: {
                Text("前往书源管理")
                    .font(.system(size: 14, weight: .semibold))
                    .padding(.horizontal, 20)
                    .padding(.vertical, 10)
                    .background(accent, in: Capsule())
                    .foregroundStyle(.white)
            }
            .padding(.top, 4)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
