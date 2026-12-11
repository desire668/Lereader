import SwiftUI

/// 搜索范围选择器。
///
/// 只列本地已有的书源，不发任何网络请求：启用、可搜索的可以选；
/// 已禁用与没有搜索规则的照样列出，但明确标注状态且不可选，
/// 避免用户以为「书源消失了」。
struct SearchScopePickerView: View {
    let sources: [BookSource]
    @Binding var scope: SearchScope

    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var appSettings: AppSettings
    @Environment(\.colorScheme) private var colorScheme
    @State private var query = ""

    private var accent: Color { Color(hex: appSettings.appAccentHex) }
    /// 深色模式下用提亮后的主题色，勾选与图标才看得清。
    private var themeText: Color { accent.legibleOnDark(colorScheme == .dark) }

    private var searchableSources: [BookSource] {
        MultiSourceSearchEngine.candidates(from: sources)
    }

    private var enabledButNotSearchable: [BookSource] {
        // 漫画源（2）同样可搜索，这里与 `canSearch` 的判定保持一致。
        sources.filter { $0.enabled && ($0.type == 0 || $0.type == 2) && !BookSourceMaintenance.canSearch($0) }
    }

    private var disabledSources: [BookSource] {
        sources.filter { !$0.enabled && ($0.type == 0 || $0.type == 2) }
    }

    private var visibleSearchable: [BookSource] { matched(searchableSources) }
    private var visibleNotSearchable: [BookSource] { matched(enabledButNotSearchable) }
    private var visibleDisabled: [BookSource] { matched(disabledSources) }

    private func matched(_ list: [BookSource]) -> [BookSource] {
        let key = query.trimmed
        guard !key.isEmpty else { return list }
        return list.filter {
            $0.name.localizedCaseInsensitiveContains(key)
            || $0.group.localizedCaseInsensitiveContains(key)
            || $0.comment.localizedCaseInsensitiveContains(key)
        }
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    allSourcesRow
                } footer: {
                    Text("只包含已启用且配置了搜索规则的书源。")
                        .font(.system(size: 11))
                }

                if !visibleSearchable.isEmpty {
                    Section("已启用") {
                        ForEach(visibleSearchable) { source in
                            row(source, selectable: true, note: nil)
                        }
                    }
                }

                if !visibleNotSearchable.isEmpty {
                    Section("已启用但不可搜索") {
                        ForEach(visibleNotSearchable) { source in
                            row(source, selectable: false, note: "无搜索规则")
                        }
                    }
                }

                if !visibleDisabled.isEmpty {
                    Section("已禁用") {
                        ForEach(visibleDisabled) { source in
                            row(source, selectable: false, note: "已禁用")
                        }
                    }
                }

                if sources.isEmpty {
                    Section {
                        Text("还没有导入书源。请先在「设置 - 书源管理」导入阅读 3.0 书源。")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .listStyle(.insetGrouped)
            .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "筛选书源")
            .navigationTitle("搜索范围")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
        .tint(themeText)
    }

    // MARK: - 行

    private var allSourcesRow: some View {
        Button {
            scope = .allEnabled
            dismiss()
        } label: {
            HStack(spacing: 11) {
                Image(systemName: "square.stack.3d.up")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(themeText)
                    .frame(width: 22)
                VStack(alignment: .leading, spacing: 2) {
                    Text("全部书源")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(.primary)
                    Text("\(searchableSources.count) 个可搜索书源")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                if scope == .allEnabled {
                    Image(systemName: "checkmark")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(themeText)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func row(_ source: BookSource, selectable: Bool, note: String?) -> some View {
        let selected = scope == .source(source.id)
        return Button {
            guard selectable else { return }
            scope = .source(source.id)
            dismiss()
        } label: {
            HStack(spacing: 11) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(source.name)
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(selectable ? Color.primary : Color.secondary)
                        .lineLimit(2)
                    Text(subtitle(of: source, note: note))
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
                if let note {
                    Text(note)
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.primary.opacity(0.06), in: Capsule())
                } else if selected {
                    Image(systemName: "checkmark")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(themeText)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!selectable)
    }

    private func subtitle(of source: BookSource, note: String?) -> String {
        let group = source.displayGroup
        if note != nil { return group }
        let comment = source.comment.trimmed
        return comment.isEmpty ? group : "\(group) · \(comment)"
    }
}
