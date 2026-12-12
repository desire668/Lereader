import SwiftUI
import SwiftData

/// 设置首页：外观 + 五个统一功能入口。
/// 阅读设置直接复用阅读器内的同一个面板与同一套配置。
struct SettingsView: View {
    @EnvironmentObject private var themeManager: ThemeManager
    @EnvironmentObject private var appSettings: AppSettings
    @Query private var rules: [ReplacementRule]

    @State private var showReadingSettings = false
    @State private var showAbout = false
    @StateObject private var sourceStore = BookSourceStore.shared

    var body: some View {
        NavigationStack {
            List {
                // 书源管理固定第一行，位于所有设置项之前。
                Section {
                    NavigationLink {
                        BookSourceManagementView()
                            .environmentObject(appSettings)
                    } label: {
                        entryRow(icon: "server.rack",
                                 title: "书源管理",
                                 subtitle: sourceStore.enabledCount > 0
                                    ? "已启用 \(sourceStore.enabledCount) 个书源"
                                    : "未导入书源")
                    }
                    #if DEBUG
                    // 免点击调试入口：直接推入书源管理页，用于截图验证类型标签。
                    .background(debugOpenSourceManageLink)
                    #endif
                }

                Section {
                    NavigationLink {
                        AppearanceSettingsView()
                    } label: {
                        entryRow(icon: "circle.lefthalf.filled",
                                 title: "外观")
                    }

                    Button {
                        openReadingSettings()
                    } label: {
                        entryRow(icon: "textformat",
                                 title: "阅读设置",
                                 showsChevron: true)
                    }
                    .buttonStyle(.plain)

                    NavigationLink {
                        DirectoryRulesView()
                    } label: {
                        entryRow(icon: "list.bullet.indent",
                                 title: "目录规则")
                    }

                    NavigationLink {
                        ReplacementRulesView()
                    } label: {
                        entryRow(icon: "wand.and.stars",
                                 title: "替换净化",
                                 subtitle: rules.isEmpty ? nil : "\(rules.count) 条规则")
                    }

                    NavigationLink {
                        FontManagementView()
                    } label: {
                        entryRow(icon: "character.cursor.ibeam",
                                 title: "字体管理")
                    }

                    NavigationLink {
                        CacheManagementView()
                    } label: {
                        entryRow(icon: "internaldrive",
                                 title: "缓存管理")
                    }
                    #if DEBUG
                    // 免点击调试入口：直接推入缓存管理页，用于截图验证统计与清理。
                    .background(debugOpenCacheLink)
                    #endif

                    NavigationLink {
                        AdvancedSettingsView()
                    } label: {
                        entryRow(icon: "gearshape.2",
                                 title: "高级设置")
                    }
                    #if DEBUG
                    // 免点击调试入口：直接推入高级设置页，用于截图验证漫画预取选项。
                    .background(debugOpenAdvancedLink)
                    #endif
                }

                Section {
                    Button {
                        showAbout = true
                    } label: {
                        entryRow(icon: "info.circle",
                                 title: "关于闲阅")
                    }
                    .buttonStyle(.plain)
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("设置")
            .navigationBarTitleDisplayMode(.large)
            .sheet(isPresented: $showReadingSettings) {
                ReadingSettingsSheetHost(appSettings: appSettings, themeManager: themeManager)
            }
            .sheet(isPresented: $showAbout) {
                AboutView()
                    .presentationDetents([.medium])
                    .presentationDragIndicator(.visible)
            }
        }
        .tint(Color(hex: appSettings.appAccentHex))
    }

    private func openReadingSettings() {
        showReadingSettings = true
    }

    /// 图标底色统一使用 App 主题色，外观中改主题色后整页同步变化。
    /// 副标题仅用于动态状态（如已启用数量），不放功能介绍。
    private func entryRow(icon: String,
                          title: String,
                          subtitle: String? = nil,
                          showsChevron: Bool = false) -> some View {
        HStack(spacing: 12) {
            Image(systemName: icon)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 28, height: 28)
                .background(Color(hex: appSettings.appAccentHex), in: RoundedRectangle(cornerRadius: 7, style: .continuous))

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 16))
                    .foregroundStyle(.primary)
                if let subtitle {
                    Text(subtitle)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }

            Spacer(minLength: 6)

            if showsChevron {
                Image(systemName: "chevron.right")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(.vertical, 3)
        .contentShape(Rectangle())
    }

    #if DEBUG
    /// 免点击调试入口：开启 `debugOpenSourceManage` 时自动进入书源管理页。
    @ViewBuilder
    private var debugOpenSourceManageLink: some View {
        if UserDefaults.standard.bool(forKey: "debugOpenSourceManage") {
            NavigationLink("", isActive: .constant(true)) {
                BookSourceManagementView()
                    .environmentObject(appSettings)
            }
            .hidden()
        }
    }

    /// 免点击调试入口：开启 `debugOpenAdvanced` 时自动进入高级设置页。
    @ViewBuilder
    private var debugOpenAdvancedLink: some View {
        if UserDefaults.standard.bool(forKey: "debugOpenAdvanced") {
            NavigationLink("", isActive: .constant(true)) {
                AdvancedSettingsView()
            }
            .hidden()
        }
    }

    /// 免点击调试入口：开启 `debugOpenCache` 时自动进入缓存管理页。
    @ViewBuilder
    private var debugOpenCacheLink: some View {
        if UserDefaults.standard.bool(forKey: "debugOpenCache") {
            NavigationLink("", isActive: .constant(true)) {
                CacheManagementView()
                    .environmentObject(appSettings)
            }
            .hidden()
        }
    }
    #endif
}
