import SwiftUI

/// 设置 → 外观：App 主题色与白天/深色外观。
/// 白天使用蜡笔风阅读插画，深色使用少女捧书图标。
struct AppearanceSettingsView: View {
    @EnvironmentObject private var appSettings: AppSettings
    @Environment(\.colorScheme) private var colorScheme

    private let accentOptions: [(hex: String, name: String)] = [
        ("#2F634F", "松绿"),
        ("#3C6E8F", "黛蓝"),
        ("#7A5AA8", "藤紫"),
        ("#B47A34", "赭石"),
        ("#B4506A", "绯红"),
        ("#1F2937", "墨黑")
    ]

    private var followsSystem: Binding<Bool> {
        Binding(
            get: { appSettings.appAppearanceMode == .system },
            set: { value in
                if value {
                    appSettings.appAppearanceMode = .system
                } else {
                    appSettings.appAppearanceMode = colorScheme == .dark ? .dark : .light
                }
            }
        )
    }

    var body: some View {
        List {
            Section {
                Toggle("跟随系统白天黑夜", isOn: followsSystem)
                HStack(spacing: 12) {
                    appearanceCard(mode: .light,
                                   image: "AppearanceDay",
                                   title: "白天",
                                   symbol: "sun.max.fill")
                    appearanceCard(mode: .dark,
                                   image: "AppearanceNight",
                                   title: "深色",
                                   symbol: "moon.stars.fill")
                }
                .padding(.vertical, 6)
                .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 8, trailing: 16))
            } header: {
                Text("外观模式")
            }

            Section {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 66), spacing: 14)], spacing: 14) {
                    ForEach(accentOptions, id: \.hex) { option in
                        accentSwatch(hex: option.hex, name: option.name)
                    }
                }
                .padding(.vertical, 6)
            } header: {
                Text("主题色")
            }

            Section {
                Toggle("隐藏「发现」", isOn: $appSettings.hideDiscoverTab)
                Toggle("隐藏「搜索」", isOn: $appSettings.hideSearchTab)
            } header: {
                Text("底部菜单栏")
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("外观")
        .navigationBarTitleDisplayMode(.inline)
    }

    // MARK: - 外观卡片

    private func appearanceCard(mode: AppAppearanceMode,
                                image: String,
                                title: String,
                                symbol: String) -> some View {
        let effective: AppAppearanceMode = appSettings.appAppearanceMode == .system
            ? (colorScheme == .dark ? .dark : .light)
            : appSettings.appAppearanceMode
        let isActive = effective == mode
        let isChosen = appSettings.appAppearanceMode == mode

        return Button {
            appSettings.appAppearanceMode = mode
        } label: {
            ZStack(alignment: .bottomLeading) {
                Image(image)
                    .resizable()
                    .scaledToFill()
                    .frame(maxWidth: .infinity)
                    .frame(height: 150)
                    .clipped()

                LinearGradient(colors: [.clear, .black.opacity(0.62)],
                               startPoint: .center,
                               endPoint: .bottom)

                HStack(spacing: 5) {
                    Image(systemName: symbol)
                        .font(.system(size: 12, weight: .semibold))
                    Text(title)
                        .font(.system(size: 13, weight: .semibold))
                    if appSettings.appAppearanceMode == .system && isActive {
                        Text("跟随系统")
                            .font(.system(size: 9.5))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(.white.opacity(0.22), in: Capsule())
                    }
                }
                .foregroundStyle(.white)
                .padding(10)
            }
            .frame(height: 150)
            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(isChosen ? Color(hex: appSettings.appAccentHex) : Color.clear,
                                  lineWidth: 2.5)
            )
            .overlay(alignment: .topTrailing) {
                if isChosen {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 18))
                        .symbolRenderingMode(.palette)
                        .foregroundStyle(.white, Color(hex: appSettings.appAccentHex))
                        .padding(8)
                }
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(title)外观")
        .accessibilityAddTraits(isChosen ? .isSelected : [])
    }

    // MARK: - 主题色

    private func accentSwatch(hex: String, name: String) -> some View {
        let selected = appSettings.appAccentHex.caseInsensitiveCompare(hex) == .orderedSame
        return Button {
            appSettings.appAccentHex = hex
        } label: {
            VStack(spacing: 6) {
                ZStack {
                    Circle()
                        .fill(Color(hex: hex))
                        .frame(width: 40, height: 40)
                    if selected {
                        Image(systemName: "checkmark")
                            .font(.system(size: 15, weight: .bold))
                            .foregroundStyle(.white)
                    }
                }
                .overlay(
                    Circle()
                        .strokeBorder(Color.primary.opacity(selected ? 0.25 : 0.08), lineWidth: 1)
                        .frame(width: 40, height: 40)
                )
                Text(name)
                    .font(.system(size: 10.5, weight: selected ? .semibold : .regular))
                    .foregroundStyle(selected ? Color(hex: hex) : .secondary)
            }
            .frame(maxWidth: .infinity)
        }
        .buttonStyle(.plain)
    }
}
