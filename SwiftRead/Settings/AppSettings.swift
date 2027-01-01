import Foundation
import Combine

/// App 外观模式：跟随系统 / 白天 / 深色。
enum AppAppearanceMode: String, Codable, CaseIterable, Identifiable {
    case system
    case light
    case dark

    var id: String { rawValue }

    var title: String {
        switch self {
        case .system: return "跟随系统"
        case .light: return "白天"
        case .dark: return "深色"
        }
    }
}

/// 全局默认设置与夜间模式计划。
@MainActor
final class AppSettings: ObservableObject {
    @Published var defaults: ReadingSettings {
        didSet { persist() }
    }
    /// App 全局主题色（十六进制）。
    @Published var appAccentHex: String {
        didSet { persist() }
    }
    /// App 外观模式，控制应用界面跟随系统或固定白天/深色。
    @Published var appAppearanceMode: AppAppearanceMode {
        didSet { persist() }
    }
    @Published var followSystemAppearance: Bool {
        didSet { persist() }
    }
    @Published var nightScheduleEnabled: Bool {
        didSet { persist() }
    }
    @Published var nightStartHour: Int {
        didSet { persist() }
    }
    @Published var nightEndHour: Int {
        didSet { persist() }
    }
    @Published var nightThemeID: String {
        didSet { persist() }
    }
    @Published var dimBrightnessInDarkTheme: Bool {
        didSet { persist() }
    }
    /// 底部菜单栏隐藏开关：隐藏「发现」Tab。
    @Published var hideDiscoverTab: Bool {
        didSet { persist() }
    }
    /// 底部菜单栏隐藏开关：隐藏「搜索」Tab。
    @Published var hideSearchTab: Bool {
        didSet { persist() }
    }

    private let storageKey = "swiftread.settings.global"

    private struct Snapshot: Codable {
        var defaults: ReadingSettings
        var followSystemAppearance: Bool
        var nightScheduleEnabled: Bool
        var nightStartHour: Int
        var nightEndHour: Int
        var nightThemeID: String
        var dimBrightnessInDarkTheme: Bool
        /// 旧数据中不存在，解码时使用默认值。
        var appAccentHex: String?
        var appAppearanceMode: AppAppearanceMode?
        /// 旧数据中不存在，解码时默认全部显示（false = 不隐藏）。
        var hideDiscoverTab: Bool?
        var hideSearchTab: Bool?
    }

    init() {
        if let data = UserDefaults.standard.data(forKey: storageKey),
           let snapshot = try? JSONDecoder().decode(Snapshot.self, from: data) {
            defaults = Self.migratedHeaderFooter(snapshot.defaults)
            appAccentHex = snapshot.appAccentHex ?? "#2F634F"
            appAppearanceMode = snapshot.appAppearanceMode ?? .system
            followSystemAppearance = snapshot.followSystemAppearance
            nightScheduleEnabled = snapshot.nightScheduleEnabled
            nightStartHour = snapshot.nightStartHour
            nightEndHour = snapshot.nightEndHour
            nightThemeID = snapshot.nightThemeID
            dimBrightnessInDarkTheme = snapshot.dimBrightnessInDarkTheme
            hideDiscoverTab = snapshot.hideDiscoverTab ?? false
            hideSearchTab = snapshot.hideSearchTab ?? false
        } else {
            defaults = ReadingSettings()
            appAccentHex = "#2F634F"
            appAppearanceMode = .system
            followSystemAppearance = false
            nightScheduleEnabled = false
            nightStartHour = 22
            nightEndHour = 7
            nightThemeID = "night"
            dimBrightnessInDarkTheme = false
            hideDiscoverTab = false
            hideSearchTab = false
        }
    }

    /// 旧版本的默认页眉页脚升级为新默认值；用户自定义过的布局保持不变。
    private static func migratedHeaderFooter(_ settings: ReadingSettings) -> ReadingSettings {
        var value = settings
        let isLegacyDefault = value.headerLeft == .chapterTitle
            && value.headerCenter == .none
            && value.headerRight == .none
            && value.footerLeft == .bookTitle
            && value.footerCenter == .none
            && value.footerRight == .progress
        if isLegacyDefault {
            value.headerRight = .time
            value.footerLeft = .batteryIcon
            value.footerCenter = .chapterProgress
        }
        return value
    }

    func isNightTime(now: Date = Date()) -> Bool {
        guard nightScheduleEnabled else { return false }
        let hour = Calendar.current.component(.hour, from: now)
        if nightStartHour == nightEndHour { return false }
        if nightStartHour < nightEndHour {
            return hour >= nightStartHour && hour < nightEndHour
        }
        return hour >= nightStartHour || hour < nightEndHour
    }

    /// 根据系统外观 / 夜间计划计算实际应使用的主题 ID。
    func resolvedThemeID(for settings: ReadingSettings, systemIsDark: Bool) -> String {
        if isNightTime() { return nightThemeID }
        if settings.followsSystemAppearance || followSystemAppearance {
            return systemIsDark ? nightThemeID : settings.themeID
        }
        return settings.themeID
    }

    private func persist() {
        let snapshot = Snapshot(defaults: defaults,
                                followSystemAppearance: followSystemAppearance,
                                nightScheduleEnabled: nightScheduleEnabled,
                                nightStartHour: nightStartHour,
                                nightEndHour: nightEndHour,
                                nightThemeID: nightThemeID,
                                dimBrightnessInDarkTheme: dimBrightnessInDarkTheme,
                                appAccentHex: appAccentHex,
                                appAppearanceMode: appAppearanceMode,
                                hideDiscoverTab: hideDiscoverTab,
                                hideSearchTab: hideSearchTab)
        if let data = try? JSONEncoder().encode(snapshot) {
            UserDefaults.standard.set(data, forKey: storageKey)
        }
    }
}
