import SwiftUI

/// 搜索设置半屏面板。
///
/// 只放三项设置，顺序固定：是否搜索全部书源 / 搜索置顶站点类型 / 精确搜索。
/// 搜索历史不在这里 —— 它属于搜索页面本身。
///
/// 所有值都直接读写 `SearchSettingsStore`（改完即落盘），
/// 搜索范围用绑定同步搜索页当前状态，关闭面板不会丢设置，也不会出现两边不一致。
struct SearchSettingsSheet: View {
    @Binding var scope: SearchScope
    let sources: [BookSource]

    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @EnvironmentObject private var appSettings: AppSettings
    @ObservedObject private var settings = SearchSettingsStore.shared

    @State private var showScopePicker = false

    private var accent: Color { Color(hex: appSettings.appAccentHex) }
    private var themeText: Color { accent.legibleOnDark(colorScheme == .dark) }

    private var searchableSources: [BookSource] {
        MultiSourceSearchEngine.candidates(from: sources)
    }

    var body: some View {
        NavigationStack {
            List {
                allSourcesSection
                pinnedSection
                exactSection
            }
            .listStyle(.insetGrouped)
            .navigationTitle("搜索设置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
            .sheet(isPresented: $showScopePicker) {
                SearchScopePickerView(sources: sources, scope: $scope)
                    .environmentObject(appSettings)
                    .presentationDetents([.medium, .large])
                    .presentationDragIndicator(.visible)
            }
        }
        .tint(themeText)
    }

    // MARK: - 第一行：是否搜索全部书源

    /// 原有功能：开关直接映射搜索页现有的 `SearchScope`（全部 / 单个书源），
    /// 不新建第二套搜索范围设置。关闭时默认沿用上次选的书源，没有就取第一个可搜索的。
    private var allSourcesBinding: Binding<Bool> {
        Binding(get: { scope == .allEnabled },
                set: { isAll in
                    if isAll {
                        scope = .allEnabled
                    } else if let first = searchableSources.first {
                        scope = .source(first.id)
                    }
                })
    }

    private var allSourcesSection: some View {
        Section {
            Toggle(isOn: allSourcesBinding) {
                Text("搜索全部书源")
                    .font(.system(size: 15))
            }
            .disabled(searchableSources.isEmpty)

            if scope != .allEnabled {
                Button {
                    showScopePicker = true
                } label: {
                    HStack(spacing: 8) {
                        Text("搜索范围")
                            .font(.system(size: 15))
                            .foregroundStyle(.primary)
                        Spacer(minLength: 8)
                        Text(SearchScopeResolver.title(for: scope, all: sources))
                            .font(.system(size: 15))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        Image(systemName: "chevron.right")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(.tertiary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("搜索范围：\(SearchScopeResolver.title(for: scope, all: sources))，轻点更改")
            }
        }
    }

    // MARK: - 第二部分：搜索置顶站点类型

    private var pinnedSection: some View {
        Section {
            HStack(spacing: 8) {
                ForEach(SearchSourceKind.displayOrder(pinned: settings.pinnedSourceTypes)) { kind in
                    kindChip(kind)
                }
                Spacer(minLength: 0)
            }
            .padding(.vertical, 2)
        } header: {
            Text("搜索置顶站点类型")
        } footer: {
            Text("只影响搜索顺序，未置顶的类型照常参与搜索。")
                .font(.system(size: 11))
        }
    }

    private func kindChip(_ kind: SearchSourceKind) -> some View {
        let pinned = settings.isPinned(kind)
        return Button {
            settings.togglePinned(kind)
        } label: {
            HStack(spacing: 4) {
                if pinned {
                    Image(systemName: "checkmark")
                        .font(.system(size: 10, weight: .bold))
                }
                Text(kind.title)
                    .font(.system(size: 13, weight: pinned ? .medium : .regular))
            }
            .foregroundStyle(pinned ? Color.white : Color.primary)
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(pinned ? accent : Color.primary.opacity(0.06), in: Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(kind.title)
        .accessibilityAddTraits(pinned ? [.isButton, .isSelected] : .isButton)
    }

    // MARK: - 第三部分：精确搜索

    private var exactSection: some View {
        Section {
            Toggle(isOn: $settings.isExactSearchEnabled) {
                Text("精确搜索")
                    .font(.system(size: 15))
            }
        }
    }
}
