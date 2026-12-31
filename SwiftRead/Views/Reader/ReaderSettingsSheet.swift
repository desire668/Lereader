import SwiftUI
import UniformTypeIdentifiers
import CoreText
import PhotosUI

struct ReaderSettingsSheet: View {
    @ObservedObject var vm: ReaderSettingsModel
    @EnvironmentObject private var themeManager: ThemeManager
    @EnvironmentObject private var appSettings: AppSettings
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase

    @State private var tab: SettingsTab = .typography
    @State private var commitTask: Task<Void, Never>?
    @State private var showFontImporter = false
    @State private var showTapZoneEditor = false
    @State private var themeEditorRequest: ThemeEditorRequest?
    @State private var fontImportMessage: String?
    @ObservedObject private var fontRegistry = FontRegistry.shared

    /// 字体文件选择器支持的类型，复用字体管理页的同一套类型。
    private var fontContentTypes: [UTType] { FontRegistry.importContentTypes }

    /// 当前系统缺失的首选预设字体（会使用回退字体）。
    private var unavailablePresetFonts: [ReaderFontStyle] {
        ReaderFontStyle.selectablePresets.filter { style in
            guard style != .system, style != .custom,
                  let primary = style.familyCandidates.first else { return false }
            return UIFont.fontNames(forFamilyName: primary).isEmpty
        }
    }

    private enum SettingsTab: String, CaseIterable, Identifiable {
        case typography = "排版"
        case theme = "主题"
        case transition = "翻页"
        case headerFooter = "页眉页脚"
        case title = "标题"
        case interaction = "交互"

        var id: String { rawValue }

        var symbol: String {
            switch self {
            case .typography: return "textformat"
            case .theme: return "paintpalette"
            case .transition: return "rectangle.on.rectangle"
            case .headerFooter: return "rectangle.topthird.inset.filled"
            case .title: return "textformat.size"
            case .interaction: return "hand.tap"
            }
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            tabBar
            Divider().opacity(0.4)
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    switch tab {
                    case .typography: typographyPanel
                    case .theme: themePanel
                    case .transition: transitionPanel
                    case .headerFooter: headerFooterPanel
                    case .title: chapterTitlePanel
                    case .interaction: interactionPanel
                    }
                }
                .padding(.horizontal, 20)
                .padding(.top, 18)
                .padding(.bottom, 40)
            }
        }
        .background(vm.theme.background)
        .foregroundStyle(vm.theme.textColor)
        .environment(\.colorScheme, vm.theme.isDark ? .dark : .light)
        .onAppear {
            fontRegistry.loadIfNeeded()
        }
        .onDisappear {
            // 关闭面板时把还在防抖队列里的修改立刻落盘，
            // 否则拖动滑块后马上退出会丢失字号/字重等设置。
            flushCommit()
        }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active { flushCommit() }
        }
        // 证书签名 IPA 下 SwiftUI fileImporter 选择文件后回调不触发，
        // 改用 UIKit 原生选择器；文件先复制进沙盒再交给字体注册器。
        .sheet(isPresented: $showFontImporter) {
            UIKitDocumentPicker(types: fontContentTypes,
                                allowMultiple: false,
                                onPick: { files in
                                    showFontImporter = false
                                    guard let file = files.first else { return }
                                    if fontRegistry.importFont(from: file.url) {
                                        if let entry = fontRegistry.fonts.last,
                                           let family = fontRegistry.family(for: entry),
                                           let face = fontRegistry.representativeFace(for: family) {
                                            vm.applySettings { settings in
                                                settings.fontID = .custom
                                                settings.customFontPostScriptName = face.postScriptName
                                            }
                                            fontImportMessage = "字体已导入并应用（\(family.weightSummary)）"
                                        } else {
                                            fontImportMessage = "字体已导入"
                                        }
                                    } else {
                                        fontImportMessage = fontRegistry.lastImportError
                                            ?? "字体导入失败，请检查文件是否有效"
                                    }
                                },
                                onCancel: { showFontImporter = false })
        }
        .sheet(item: $themeEditorRequest) { request in
            CustomThemeEditor(themeManager: themeManager, editing: request.theme) { theme in
                vm.applySettings { $0.themeID = theme.id }
                themeEditorRequest = nil
            }
            .presentationDetents([.height(460)])
            .presentationBackground(.regularMaterial)
            .presentationDragIndicator(.visible)
        }
        .sheet(isPresented: $showTapZoneEditor) {
            TapZoneEditorView(vm: vm, theme: vm.theme)
                .environment(\.colorScheme, vm.theme.isDark ? .dark : .light)
        }
        .alert("提示", isPresented: Binding(get: { fontImportMessage != nil },
                                           set: { if !$0 { fontImportMessage = nil } })) {
            Button("好") { fontImportMessage = nil }
        } message: {
            Text(fontImportMessage ?? "")
        }
    }

    private var tabBar: some View {
        HStack(spacing: 0) {
            ForEach(SettingsTab.allCases) { item in
                Button {
                    withAnimation(.easeInOut(duration: 0.18)) { tab = item }
                } label: {
                    VStack(spacing: 4) {
                        Image(systemName: item.symbol)
                            .font(.system(size: 15, weight: .medium))
                            .frame(height: 17)
                        Text(item.rawValue)
                            .font(.system(size: 10.5, weight: tab == item ? .semibold : .regular))
                            .lineLimit(1)
                            .minimumScaleFactor(0.75)
                            .frame(height: 14)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 8)
                    .background(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .fill(tab == item ? vm.accent.opacity(0.14) : Color.clear)
                    )
                    .foregroundStyle(tab == item ? vm.accent : vm.theme.secondaryColor)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 12)
        .padding(.top, 10)
        .padding(.bottom, 8)
    }

    // MARK: - 排版

    private var typographyPanel: some View {
        VStack(alignment: .leading, spacing: 22) {
            section("字体") {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 10) {
                        ForEach(ReaderFontStyle.selectablePresets) { font in
                            fontChip(font)
                        }
                        ForEach(fontRegistry.families) { family in
                            customFontChip(family)
                        }
                        Button {
                            showFontImporter = true
                        } label: {
                            VStack(spacing: 4) {
                                Image(systemName: "plus")
                                    .font(.system(size: 14, weight: .semibold))
                                Text("导入")
                                    .font(.system(size: 10))
                            }
                            .frame(width: 58, height: 54)
                            .background(
                                RoundedRectangle(cornerRadius: 12, style: .continuous)
                                    .strokeBorder(Color.primary.opacity(0.16), style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
                            )
                            .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(.vertical, 2)
                }
                if !unavailablePresetFonts.isEmpty {
                    Text("系统未提供 \(unavailablePresetFonts.map(\.displayName).joined(separator: "、"))，已使用相近字体替代")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
            }

            section("字号与字重") {
                HStack(spacing: 14) {
                    Button {
                        vm.applySettings { $0.fontSize = max(12, $0.fontSize - 1) }
                    } label: {
                        Image(systemName: "textformat.size.smaller")
                            .frame(width: 34, height: 34)
                            .background(Color.primary.opacity(0.06), in: Circle())
                    }
                    .buttonStyle(.plain)

                    Slider(value: liveBinding(\.fontSize), in: 12...40, step: 1)
                        .tint(vm.accent)

                    Button {
                        vm.applySettings { $0.fontSize = min(40, $0.fontSize + 1) }
                    } label: {
                        Image(systemName: "textformat.size.larger")
                            .frame(width: 34, height: 34)
                            .background(Color.primary.opacity(0.06), in: Circle())
                    }
                    .buttonStyle(.plain)

                    Text("\(Int(vm.settings.fontSize)) pt")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                        .frame(width: 48, alignment: .trailing)
                }

                sliderRow(title: "字重", value: liveBinding(\.fontWeight), range: -0.4...0.8, valueText: fontWeightText)
                if let hint = customWeightHint {
                    Text(hint)
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                        .padding(.leading, 2)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            section("段落") {
                sliderRow(title: "行距", value: lineHeightBinding, range: 1.0...3.0,
                          valueText: { String(format: "×%.1f", $0) })
                sliderRow(title: "字间距", value: liveBinding(\.letterSpacing), range: -1...5,
                          valueText: { String(format: "%.1f pt", $0) })
                sliderRow(title: "段间距", value: liveBinding(\.paragraphSpacing), range: 0...3,
                          valueText: { String(format: "%.1f em", $0) })
                sliderRow(title: "段前间距", value: liveBinding(\.paragraphSpacingBefore), range: 0...1.5,
                          valueText: { String(format: "%.1f em", $0) })
                sliderRow(title: "首行缩进", value: liveBinding(\.firstLineIndent), range: 0...3,
                          valueText: { String(format: "%.1f 字", $0) })

                toggleRow(title: "两端对齐",
                          isOn: liveToggleBinding(\.justifyEnabled))

                if !vm.settings.justifyEnabled {
                    HStack(spacing: 8) {
                        Text("对齐").font(.system(size: 13))
                        Spacer()
                        ForEach(ParagraphAlignment.allCases.filter { $0 != .justified }) { alignment in
                            Button {
                                vm.applySettings { $0.alignment = alignment }
                            } label: {
                                Image(systemName: alignment.symbolName)
                                    .font(.system(size: 14))
                                    .frame(width: 34, height: 30)
                                    .background(
                                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                                            .fill(vm.settings.alignment == alignment
                                                  ? vm.accent.opacity(0.16)
                                                  : vm.theme.textColor.opacity(0.06))
                                    )
                                    .foregroundStyle(vm.settings.alignment == alignment ? vm.accent : vm.theme.secondaryColor)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }

                Button {
                    vm.applySettings { settings in
                        let defaults = ReadingSettings()
                        settings.fontSize = defaults.fontSize
                        settings.fontWeight = defaults.fontWeight
                        settings.lineSpacing = defaults.lineSpacing
                        settings.letterSpacing = defaults.letterSpacing
                        settings.paragraphSpacing = defaults.paragraphSpacing
                        settings.paragraphSpacingBefore = defaults.paragraphSpacingBefore
                        settings.firstLineIndent = defaults.firstLineIndent
                        settings.justifyEnabled = defaults.justifyEnabled
                        settings.alignment = defaults.alignment
                    }
                } label: { resetLabel("恢复字号与段落默认") }
                .buttonStyle(.plain)
            }

            section("页边距") {
                sliderRow(title: "左边距", value: liveBinding(\.leftMargin), range: 0...60,
                          valueText: { "\(Int($0)) pt" })
                sliderRow(title: "右边距", value: liveBinding(\.rightMargin), range: 0...60,
                          valueText: { "\(Int($0)) pt" })
                sliderRow(title: "正文上边距", value: liveBinding(\.topMargin), range: 0...60,
                          valueText: { "\(Int($0)) pt" })
                sliderRow(title: "正文下边距", value: liveBinding(\.bottomMargin), range: 0...60,
                          valueText: { "\(Int($0)) pt" })
                sliderRow(title: "最大宽度", value: liveBinding(\.maxContentWidth), range: 320...900,
                          valueText: { "\(Int($0)) pt" })
                Text("页边距只影响正文区域，页眉页脚位置不变。")
                    .font(.system(size: 11))
                    .foregroundStyle(vm.theme.secondaryColor)

                toggleRow(title: "显示章节标题", isOn: liveToggleBinding(\.showChapterTitle))

                Button {
                    vm.applySettings { settings in
                        let defaults = ReadingSettings()
                        settings.leftMargin = defaults.leftMargin
                        settings.rightMargin = defaults.rightMargin
                        settings.topMargin = defaults.topMargin
                        settings.bottomMargin = defaults.bottomMargin
                        settings.maxContentWidth = defaults.maxContentWidth
                    }
                } label: {
                    resetLabel("恢复默认边距")
                }
                .buttonStyle(.plain)
            }
        }
    }

    /// 行高倍数 1.0–3.0 与内部 lineSpacing 值互转。
    private var lineHeightBinding: Binding<Double> {
        Binding(
            get: { 1 + vm.settings.lineSpacing },
            set: { value in
                vm.settings.lineSpacing = max(0, value - 1)
                scheduleCommit()
            }
        )
    }

    private func fontChip(_ font: ReaderFontStyle) -> some View {
        let selected = vm.settings.fontID == font
        return Button {
            vm.applySettings {
                $0.fontID = font
                $0.customFontPostScriptName = nil
            }
        } label: {
            VStack(spacing: 3) {
                Text(font.sampleText)
                    .font(Font(FontProvider.font(settings: settingsWithFont(font), size: 17) as CTFont))
                Text(font.displayName)
                    .font(.system(size: 10))
            }
            .frame(width: 58, height: 54)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(selected ? vm.accent.opacity(0.16) : Color.primary.opacity(0.045))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(selected ? vm.accent : Color.clear, lineWidth: 1.2)
            )
            .foregroundStyle(selected ? vm.accent : Color.primary)
        }
        .buttonStyle(.plain)
    }

    /// 自定义字体按字族展示一张芯片；字重由下方滑块控制，渲染时再挑具体字面。
    private func customFontChip(_ family: FontFamilyInfo) -> some View {
        let face = fontRegistry.representativeFace(for: family)
        let postScript = face?.postScriptName ?? family.faces.first?.postScriptName
        let selected = vm.settings.fontID == .custom &&
            vm.settings.customFontPostScriptName.map { name in
                family.faces.contains { $0.postScriptName == name }
            } ?? false
        return Button {
            vm.applySettings {
                $0.fontID = .custom
                $0.customFontPostScriptName = postScript
            }
        } label: {
            VStack(spacing: 3) {
                Text("字")
                    .font(Font(FontProvider.customFace(
                        postScriptName: postScript,
                        size: 17,
                        weight: UIFont.Weight(rawValue: CGFloat(vm.settings.fontWeight))
                    ) as CTFont))
                Text(family.name)
                    .font(.system(size: 10))
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
            }
            .frame(width: 58, height: 54)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(selected ? vm.accent.opacity(0.16) : Color.primary.opacity(0.045))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(selected ? vm.accent : Color.clear, lineWidth: 1.2)
            )
            .foregroundStyle(selected ? vm.accent : Color.primary)
        }
        .buttonStyle(.plain)
    }

    /// 当前自定义字体的真实字重情况：单字面字体如实说明加粗是合成的。
    private var customWeightHint: String? {
        guard vm.settings.fontID == .custom,
              let name = vm.settings.customFontPostScriptName,
              let family = fontRegistry.families.first(where: { family in
                  family.faces.contains { $0.postScriptName == name }
              })
        else { return nil }
        if family.isVariable {
            return "\(family.name)：可变字重 \(family.weightSummary)，滑块直接驱动变体轴，超出范围按上下限截断"
        }
        if family.isSingleFace {
            return "\(family.name)：\(family.weightSummary)，调粗会变粗但字面仍是同一个，调细无效"
        }
        return "\(family.name)：\(family.weightSummary)，滑块在真实字面之间切换，超出最粗时补少量合成"
    }

    private func settingsWithFont(_ font: ReaderFontStyle) -> ReadingSettings {
        var settings = vm.settings
        settings.fontID = font
        return settings
    }

    // MARK: - 主题

    private var themePanel: some View {
        VStack(alignment: .leading, spacing: 20) {
            section("主题色卡") {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 68), spacing: 12)], spacing: 14) {
                    ForEach(themeManager.allThemes) { theme in
                        themeSwatch(theme)
                    }
                    Button {
                        themeEditorRequest = ThemeEditorRequest(theme: nil)
                    } label: {
                        VStack(spacing: 6) {
                            ZStack {
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .strokeBorder(Color.primary.opacity(0.18), style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
                                    .frame(height: 58)
                                Image(systemName: "plus")
                                    .font(.system(size: 16, weight: .medium))
                                    .foregroundStyle(.secondary)
                            }
                            Text("自定义").font(.system(size: 10)).foregroundStyle(.secondary)
                        }
                    }
                    .buttonStyle(.plain)
                }
            }

            section("段评气泡") {
                HStack(spacing: 10) {
                    ForEach(ParagraphCommentStyle.allCases) { style in
                        bubbleStyleChip(style)
                    }
                }
            }

            section("夜间与外观") {
                toggleRow(title: "跟随系统深色模式",
                          isOn: Binding(get: { vm.settings.followsSystemAppearance },
                                        set: { value in
                                            vm.applySettings { $0.followsSystemAppearance = value }
                                            appSettings.followSystemAppearance = value
                                        }))
                toggleRow(title: "定时切换夜间主题",
                          isOn: Binding(get: { appSettings.nightScheduleEnabled },
                                        set: { value in
                                            appSettings.nightScheduleEnabled = value
                                            vm.refreshForThemeChange()
                                        }))
                if appSettings.nightScheduleEnabled {
                    HStack {
                        Text("夜间时段").font(.system(size: 13))
                        Spacer()
                        HourStepper(hour: Binding(get: { appSettings.nightStartHour },
                                                  set: { appSettings.nightStartHour = $0; vm.refreshForThemeChange() }))
                        Text("至").font(.system(size: 12)).foregroundStyle(.secondary)
                        HourStepper(hour: Binding(get: { appSettings.nightEndHour },
                                                  set: { appSettings.nightEndHour = $0; vm.refreshForThemeChange() }))
                    }
                }
                HStack {
                    Text("夜间主题").font(.system(size: 13))
                    Spacer()
                    Picker("", selection: Binding(get: { appSettings.nightThemeID },
                                                  set: { appSettings.nightThemeID = $0; vm.refreshForThemeChange() })) {
                        ForEach(themeManager.allThemes.filter { $0.isDark || !$0.isBuiltIn }) { theme in
                            Text(theme.name).tag(theme.id)
                        }
                    }
                    .pickerStyle(.menu)
                    .labelsHidden()
                }
                toggleRow(title: "深色主题降低亮度",
                          isOn: Binding(get: { appSettings.dimBrightnessInDarkTheme },
                                        set: { appSettings.dimBrightnessInDarkTheme = $0 }))
            }
        }
    }

    private func themeSwatch(_ theme: ReadingTheme) -> some View {
        let selected = displayedThemeID == theme.id
        return Button {
            vm.applySettings { $0.themeID = theme.id }
        } label: {
            VStack(spacing: 6) {
                ZStack {
                    ThemeBackgroundView(theme: theme)
                        .frame(height: 58)
                    Text("文")
                        .font(.system(size: 20, weight: .medium))
                        .foregroundStyle(theme.textColor)
                }
                .frame(height: 58)
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(theme.divider, lineWidth: 0.8)
                )
                .overlay(alignment: .topTrailing) {
                    if selected {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 14))
                            .foregroundStyle(theme.accent)
                            .background(Circle().fill(theme.background))
                            .offset(x: 4, y: -4)
                    }
                }
                Text(theme.name)
                    .font(.system(size: 10, weight: selected ? .semibold : .regular))
                    .foregroundStyle(selected ? vm.accent : .secondary)
            }
        }
        .buttonStyle(.plain)
        .contextMenu {
            if !theme.isBuiltIn {
                Button {
                    themeEditorRequest = ThemeEditorRequest(theme: theme)
                } label: {
                    Label("重命名 / 编辑主题", systemImage: "pencil")
                }
                Button(role: .destructive) {
                    themeManager.delete(theme)
                    if vm.settings.themeID == theme.id { vm.applySettings { $0.themeID = "sepia" } }
                } label: {
                    Label("删除自定义主题", systemImage: "trash")
                }
            }
        }
    }

    private func bubbleStyleChip(_ style: ParagraphCommentStyle) -> some View {
        let selected = vm.settings.paragraphCommentStyle == style
        return Button {
            vm.applySettings { $0.paragraphCommentStyle = style }
        } label: {
            VStack(spacing: 8) {
                ParagraphCommentBubble(count: 128, style: style, theme: vm.theme)
                    .frame(height: 24)
                Text(style.title)
                    .font(.system(size: 11, weight: selected ? .semibold : .regular))
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 10)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(selected ? vm.accent.opacity(0.16) : vm.theme.textColor.opacity(0.05))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(selected ? vm.accent : Color.clear, lineWidth: 1.2)
            )
            .foregroundStyle(selected ? vm.accent : vm.theme.secondaryColor)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(style.title)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var displayedThemeID: String {
        appSettings.resolvedThemeID(for: vm.settings, systemIsDark: vm.systemIsDark)
    }

    // MARK: - 翻页

    private var transitionPanel: some View {
        VStack(alignment: .leading, spacing: 20) {
            section("阅读模式") {
                Picker("", selection: Binding(get: { vm.settings.readingMode },
                                              set: { value in
                                                  vm.applySettings { $0.readingMode = value }
                                              })) {
                    ForEach(ReadingMode.allCases) { mode in
                        Text(mode.title).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
            }

            section("翻页动画") {
                LazyVGrid(columns: [GridItem(.flexible(), spacing: 12), GridItem(.flexible(), spacing: 12)], spacing: 12) {
                    ForEach(PageTransitionType.allCases) { type in
                        transitionCard(type)
                    }
                }
                .opacity(vm.settings.readingMode == .scroll ? 0.4 : 1)
                .disabled(vm.settings.readingMode == .scroll)
            }
        }
    }

    private func transitionCard(_ type: PageTransitionType) -> some View {
        let selected = vm.settings.transitionType == type
        return Button {
            vm.applySettings { $0.transitionType = type }
        } label: {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: type.symbolName)
                    .font(.system(size: 20, weight: .light))
                    .frame(width: 30, height: 30)
                    .foregroundStyle(selected ? vm.accent : .secondary)
                VStack(alignment: .leading, spacing: 3) {
                    Text(type.title)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.primary)
                }
                Spacer(minLength: 0)
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(selected ? vm.accent.opacity(0.12) : Color.primary.opacity(0.04))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(selected ? vm.accent : Color.clear, lineWidth: 1.2)
            )
        }
        .buttonStyle(.plain)
    }

    // MARK: - 标题

    private var chapterTitlePanel: some View {
        VStack(alignment: .leading, spacing: 22) {
            section("章节间距") {
                sliderRow(title: "标题上边距",
                          value: chapterTitleBinding(\.titleTopSpacing),
                          range: 0...100,
                          valueText: { "\(Int($0)) pt" })
                sliderRow(title: "标题下边距",
                          value: chapterTitleBinding(\.titleBottomSpacing),
                          range: 0...120,
                          valueText: { "\(Int($0)) pt" })
                sliderRow(title: "章节序号间距",
                          value: chapterTitleBinding(\.numberNameSpacing),
                          range: 0...40,
                          valueText: { "\(Int($0)) pt" })
            }

            section("标题字体") {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("标题字体").font(.system(size: 13))
                        Spacer()
                        Text(currentTitleFontName)
                            .font(.system(size: 12))
                            .foregroundStyle(vm.theme.secondaryColor)
                    }
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            titleFontChip("跟随正文",
                                          selected: vm.settings.chapterTitle.followsBodyFont) {
                                vm.settings.chapterTitle.followsBodyFont = true
                                scheduleCommit()
                            }
                            titleFontChip("系统默认",
                                          selected: !vm.settings.chapterTitle.followsBodyFont &&
                                          vm.settings.chapterTitle.resolvedTitleFontID == .system) {
                                vm.settings.chapterTitle.followsBodyFont = false
                                vm.settings.chapterTitle.titleFontID = .system
                                vm.settings.chapterTitle.titleCustomFontPostScriptName = nil
                                scheduleCommit()
                            }
                            ForEach(ReaderFontStyle.selectablePresets.filter { $0 != .system }) { font in
                                titleFontChip(font.displayName,
                                              selected: !vm.settings.chapterTitle.followsBodyFont &&
                                              vm.settings.chapterTitle.resolvedTitleFontID == font,
                                              previewFont: FontProvider.font(fontID: font,
                                                                             customFontPostScriptName: nil,
                                                                             size: 13,
                                                                             weight: vm.settings.chapterTitle.fontWeight.uiWeight)) {
                                    vm.settings.chapterTitle.followsBodyFont = false
                                    vm.settings.chapterTitle.titleFontID = font
                                    vm.settings.chapterTitle.titleCustomFontPostScriptName = nil
                                    scheduleCommit()
                                }
                            }
                            ForEach(fontRegistry.families) { family in
                                let face = fontRegistry.representativeFace(for: family)
                                titleFontChip(family.name,
                                              selected: !vm.settings.chapterTitle.followsBodyFont &&
                                              vm.settings.chapterTitle.resolvedTitleFontID == .custom &&
                                              (vm.settings.chapterTitle.titleCustomFontPostScriptName.map { name in
                                                  family.faces.contains { $0.postScriptName == name }
                                              } ?? false),
                                              previewFont: FontProvider.font(fontID: .custom,
                                                                             customFontPostScriptName: face?.postScriptName,
                                                                             size: 13,
                                                                             weight: vm.settings.chapterTitle.fontWeight.uiWeight)) {
                                    vm.settings.chapterTitle.followsBodyFont = false
                                    vm.settings.chapterTitle.titleFontID = .custom
                                    vm.settings.chapterTitle.titleCustomFontPostScriptName = face?.postScriptName
                                    scheduleCommit()
                                }
                            }
                        }
                    }
                    Text("章节标题预览：天地玄黄，宇宙洪荒 Aa 123")
                        .font(Font(titlePreviewFont(size: 18) as CTFont))
                        .foregroundStyle(vm.theme.textColor)
                        .lineLimit(2)
                }

                sliderRow(title: "标题字号",
                          value: chapterTitleBinding(\.fontSize),
                          range: 16...40,
                          valueText: { "\(Int($0)) pt" })

                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("标题字重").font(.system(size: 13))
                        Spacer()
                        Text(vm.settings.chapterTitle.fontWeight.title)
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(vm.theme.secondaryColor)
                    }
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(ChapterTitleWeight.allCases) { weight in
                                Button {
                                    vm.settings.chapterTitle.fontWeight = weight
                                    scheduleCommit()
                                } label: {
                                    Text(weight.title)
                                        .font(.system(size: 12, weight: swiftWeight(weight)))
                                        .padding(.horizontal, 12)
                                        .padding(.vertical, 7)
                                        .background(
                                            RoundedRectangle(cornerRadius: 9, style: .continuous)
                                                .fill(vm.settings.chapterTitle.fontWeight == weight
                                                      ? vm.accent.opacity(0.16)
                                                      : vm.theme.textColor.opacity(0.06))
                                        )
                                        .foregroundStyle(vm.settings.chapterTitle.fontWeight == weight
                                                         ? vm.accent
                                                         : vm.theme.textColor)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                }

                sliderRow(title: "标题行高",
                          value: chapterTitleBinding(\.lineHeight),
                          range: 1.0...2.5,
                          valueText: { String(format: "×%.1f", $0) })

                HStack(spacing: 8) {
                    Text("标题对齐").font(.system(size: 13))
                    Spacer()
                    ForEach(ChapterTitleAlignment.allCases) { alignment in
                        Button {
                            vm.settings.chapterTitle.alignment = alignment
                            scheduleCommit()
                        } label: {
                            Image(systemName: alignmentSymbol(alignment))
                                .font(.system(size: 14))
                                .frame(width: 38, height: 30)
                                .background(
                                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                                        .fill(vm.settings.chapterTitle.alignment == alignment
                                              ? vm.accent.opacity(0.16)
                                              : vm.theme.textColor.opacity(0.06))
                                )
                                .foregroundStyle(vm.settings.chapterTitle.alignment == alignment
                                                 ? vm.accent
                                                 : vm.theme.secondaryColor)
                        }
                        .buttonStyle(.plain)
                    }
                }

                Button {
                    vm.applySettings { settings in
                        settings.chapterTitle = ChapterTitleSettings()
                    }
                } label: { resetLabel("恢复标题默认") }
                .buttonStyle(.plain)
            }
        }
    }

    private var currentTitleFontName: String {
        let title = vm.settings.chapterTitle
        if title.followsBodyFont {
            return "跟随正文（\(vm.settings.fontID == .custom ? "自定义" : vm.settings.fontID.displayName)）"
        }
        switch title.resolvedTitleFontID {
        case .system:
            return "系统默认"
        case .custom:
            if let name = title.titleCustomFontPostScriptName,
               let family = fontRegistry.families.first(where: { family in
                   family.faces.contains { $0.postScriptName == name }
               }) {
                return family.name
            }
            return "字体已缺失，已回退系统"
        default:
            return title.resolvedTitleFontID.displayName
        }
    }

    private func titlePreviewFont(size: CGFloat) -> UIFont {
        let title = vm.settings.chapterTitle
        if title.followsBodyFont {
            return FontProvider.font(settings: vm.settings, size: size, weight: title.fontWeight.uiWeight)
        }
        return FontProvider.font(fontID: title.resolvedTitleFontID,
                                 customFontPostScriptName: title.titleCustomFontPostScriptName,
                                 size: size,
                                 weight: title.fontWeight.uiWeight)
    }

    private func titleFontChip(_ title: String,
                               selected: Bool,
                               previewFont: UIFont? = nil,
                               action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(previewFont.map { Font($0 as CTFont) } ?? .system(size: 12.5))
                .padding(.horizontal, 11)
                .padding(.vertical, 7)
                .background(
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .fill(selected ? vm.accent.opacity(0.16) : vm.theme.textColor.opacity(0.06))
                )
                .foregroundStyle(selected ? vm.accent : vm.theme.textColor)
        }
        .buttonStyle(.plain)
    }

    private func alignmentSymbol(_ alignment: ChapterTitleAlignment) -> String {
        switch alignment {
        case .leading: return "text.alignleft"
        case .center: return "text.aligncenter"
        case .trailing: return "text.alignright"
        }
    }

    private func swiftWeight(_ weight: ChapterTitleWeight) -> Font.Weight {
        switch weight {
        case .light: return .light
        case .regular: return .regular
        case .medium: return .medium
        case .semibold: return .semibold
        case .bold: return .bold
        case .heavy: return .heavy
        }
    }

    private func chapterTitleBinding<T>(_ keyPath: WritableKeyPath<ChapterTitleSettings, T>) -> Binding<T> {
        Binding(
            get: { vm.settings.chapterTitle[keyPath: keyPath] },
            set: { value in
                vm.settings.chapterTitle[keyPath: keyPath] = value
                scheduleCommit()
            }
        )
    }

    // MARK: - 页眉页脚

    private var headerFooterPanel: some View {
        VStack(alignment: .leading, spacing: 22) {
            section("页眉") {
                toggleRow(title: "显示页眉", isOn: liveToggleBinding(\.showHeader))
                itemPicker("左侧内容", selection: liveBinding(\.headerLeft), footerOnly: false)
                itemPicker("中间内容", selection: liveBinding(\.headerCenter), footerOnly: false)
                itemPicker("右侧内容", selection: liveBinding(\.headerRight), footerOnly: false)
                sliderRow(title: "字号", value: liveBinding(\.headerFontSize), range: 8...18,
                          valueText: { "\(Int($0)) pt" })
                sliderRow(title: "不透明度", value: liveBinding(\.headerOpacity), range: 0.2...1,
                          valueText: { "\(Int(($0 * 100).rounded()))%" })
                toggleRow(title: "分隔线", isOn: liveToggleBinding(\.headerDivider))
                colorRow(title: "文字颜色", hex: headerColorBinding)
                Button {
                    vm.applySettings { settings in
                        let defaults = ReadingSettings()
                        settings.headerLeft = defaults.headerLeft
                        settings.headerCenter = defaults.headerCenter
                        settings.headerRight = defaults.headerRight
                        settings.headerFontSize = defaults.headerFontSize
                        settings.headerOpacity = defaults.headerOpacity
                        settings.headerColorHex = nil
                        settings.headerDivider = defaults.headerDivider
                    }
                } label: { resetLabel("恢复页眉默认") }
                .buttonStyle(.plain)
            }

            section("页脚") {
                toggleRow(title: "显示页脚", isOn: liveToggleBinding(\.showFooter))
                itemPicker("左侧内容", selection: liveBinding(\.footerLeft), footerOnly: true)
                itemPicker("中间内容", selection: liveBinding(\.footerCenter), footerOnly: true)
                itemPicker("右侧内容", selection: liveBinding(\.footerRight), footerOnly: true)
                sliderRow(title: "字号", value: liveBinding(\.footerFontSize), range: 8...18,
                          valueText: { "\(Int($0)) pt" })
                sliderRow(title: "不透明度", value: liveBinding(\.footerOpacity), range: 0.2...1,
                          valueText: { "\(Int(($0 * 100).rounded()))%" })
                toggleRow(title: "分隔线", isOn: liveToggleBinding(\.footerDivider))
                colorRow(title: "文字颜色", hex: footerColorBinding)
                Button {
                    vm.applySettings { settings in
                        let defaults = ReadingSettings()
                        settings.footerLeft = defaults.footerLeft
                        settings.footerCenter = defaults.footerCenter
                        settings.footerRight = defaults.footerRight
                        settings.footerFontSize = defaults.footerFontSize
                        settings.footerOpacity = defaults.footerOpacity
                        settings.footerColorHex = nil
                        settings.footerDivider = defaults.footerDivider
                    }
                } label: { resetLabel("恢复页脚默认") }
                .buttonStyle(.plain)
            }

                .font(.system(size: 11))
                .foregroundStyle(vm.theme.secondaryColor)
        }
    }

    private var headerColorBinding: Binding<String?> {
        Binding(get: { vm.settings.headerColorHex },
                set: { value in vm.applySettings { $0.headerColorHex = value } })
    }

    private var footerColorBinding: Binding<String?> {
        Binding(get: { vm.settings.footerColorHex },
                set: { value in vm.applySettings { $0.footerColorHex = value } })
    }

    private func itemPicker(_ title: String,
                            selection: Binding<HeaderFooterItem>,
                            footerOnly: Bool) -> some View {
        HStack {
            Text(title).font(.system(size: 13))
            Spacer()
            Picker("", selection: selection) {
                ForEach(HeaderFooterItem.groupedItems) { group in
                    let items = group.items.filter { footerOnly || !$0.footerOnly }
                    if !items.isEmpty {
                        Section(group.title) {
                            ForEach(items) { item in
                                Text(item.title).tag(item)
                            }
                        }
                    }
                }
            }
            .pickerStyle(.menu)
            .labelsHidden()
            .tint(vm.accent)
        }
    }

    private func colorRow(title: String, hex: Binding<String?>) -> some View {
        HStack(spacing: 8) {
            Text(title).font(.system(size: 13))
            Spacer()
            colorChip(label: "主题", value: nil, selection: hex)
            ForEach(["#6B7280", "#7A4B3C", "#2F634F", "#1F2937"], id: \.self) { value in
                colorChip(label: "", value: value, selection: hex)
            }
        }
    }

    private func colorChip(label: String, value: String?, selection: Binding<String?>) -> some View {
        let selected = selection.wrappedValue == value
        return Button {
            selection.wrappedValue = value
        } label: {
            ZStack {
                Circle()
                    .fill(value.map { Color(hex: $0) } ?? vm.theme.secondaryColor)
                    .frame(width: 24, height: 24)
                if selected {
                    Circle()
                        .strokeBorder(vm.accent, lineWidth: 2)
                        .frame(width: 30, height: 30)
                }
                if label.isEmpty == false {
                    Text(label)
                        .font(.system(size: 9))
                        .foregroundStyle(vm.theme.secondaryColor)
                }
            }
            .frame(width: 32, height: 32)
        }
        .buttonStyle(.plain)
    }

    // MARK: - 交互

    private var interactionPanel: some View {
        VStack(alignment: .leading, spacing: 22) {
            section("文本选择") {
                toggleRow(title: "长按选择文本",
                          isOn: liveToggleBinding(\.textSelectionEnabled))
                toggleRow(title: "查词典",
                          isOn: liveToggleBinding(\.dictionaryEnabled))
                Text("翻译由系统选择菜单提供，未接入自定义翻译服务。")
                    .font(.system(size: 11))
                    .foregroundStyle(vm.theme.secondaryColor)
            }

            section("手势") {
                Button {
                    showTapZoneEditor = true
                } label: {
                    HStack {
                        Text("翻页区域")
                            .font(.system(size: 13))
                        Spacer()
                        Text(tapZoneSummary)
                            .font(.system(size: 11.5))
                            .foregroundStyle(vm.theme.secondaryColor)
                        Image(systemName: "chevron.right")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(vm.theme.secondaryColor.opacity(0.6))
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                toggleRow(title: "自动隐藏工具栏", isOn: liveToggleBinding(\.autoHideToolbar))
                toggleRow(title: "阅读时屏幕常亮", isOn: liveToggleBinding(\.keepScreenAwake))
                toggleRow(title: "自动调节亮度", isOn: liveToggleBinding(\.brightnessFollowTheme))
            }

            section("还原") {
                Button {
                    vm.applySettings { settings in
                        let themeID = settings.themeID
                        let mode = settings.readingMode
                        let transition = settings.transitionType
                        settings = AppSettings().defaults
                        settings.themeID = themeID
                        settings.readingMode = mode
                        settings.transitionType = transition
                    }
                } label: {
                    HStack {
                        Image(systemName: "arrow.counterclockwise")
                        Text("全部恢复默认")
                        Spacer()
                    }
                    .font(.system(size: 13))
                    .padding(.vertical, 12)
                    .padding(.horizontal, 14)
                    .background(vm.theme.textColor.opacity(0.06), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
                .buttonStyle(.plain)

                Text("恢复排版与交互设置；主题、翻页方式与阅读模式不变。")
                    .font(.system(size: 11))
                    .foregroundStyle(vm.theme.secondaryColor)
            }
        }
    }

    /// 九宫格配置摘要：默认布局显示「左翻上/右翻下」，自定义后显示「自定义」。
    private var tapZoneSummary: String {
        let zones = vm.settings.tapZones
        let d = TapZoneSettings.default
        if zones == d { return "左上一页 · 右下一页" }
        return "自定义"
    }

    private func resetLabel(_ title: String) -> some View {        HStack(spacing: 6) {
            Image(systemName: "arrow.counterclockwise")
            Text(title)
            Spacer()
        }
        .font(.system(size: 12))
        .foregroundStyle(vm.accent)
        .padding(.vertical, 10)
        .padding(.horizontal, 12)
        .background(vm.accent.opacity(0.08), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    // MARK: - 通用组件

    private func section<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(vm.theme.secondaryColor)
                .textCase(.uppercase)
                .tracking(0.6)
            content()
        }
    }

    private func sliderRow(title: String,
                           value: Binding<Double>,
                           range: ClosedRange<Double>,
                           valueText: @escaping (Double) -> String) -> some View {
        VStack(spacing: 2) {
            HStack {
                Text(title).font(.system(size: 13))
                Spacer()
                Text(valueText(value.wrappedValue))
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
            Slider(value: value, in: range)
                .tint(vm.accent)
        }
    }

    private func toggleRow(title: String, subtitle: String? = nil, isOn: Binding<Bool>) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 13))
                if let subtitle {
                    Text(subtitle).font(.system(size: 11)).foregroundStyle(.secondary)
                }
            }
            Spacer()
            Toggle("", isOn: isOn)
                .labelsHidden()
                .tint(vm.accent)
        }
    }

    private func percentText(_ value: Double) -> String {
        "\(Int((value * 100).rounded()))%"
    }

    private func fontWeightText(_ value: Double) -> String {
        switch value {
        case ..<(-0.1): return "细"
        case ..<0.15: return "常规"
        case ..<0.4: return "中等"
        default: return "粗"
        }
    }

    private func liveBinding<T>(_ keyPath: WritableKeyPath<ReadingSettings, T>) -> Binding<T> {
        Binding(
            get: { vm.settings[keyPath: keyPath] },
            set: { newValue in
                vm.settings[keyPath: keyPath] = newValue
                scheduleCommit()
            }
        )
    }

    private func liveToggleBinding(_ keyPath: WritableKeyPath<ReadingSettings, Bool>) -> Binding<Bool> {
        Binding(
            get: { vm.settings[keyPath: keyPath] },
            set: { newValue in
                vm.settings[keyPath: keyPath] = newValue
                vm.commitLiveSettings()
            }
        )
    }

    private func scheduleCommit() {
        commitTask?.cancel()
        commitTask = Task {
            try? await Task.sleep(nanoseconds: 140_000_000)
            guard !Task.isCancelled else { return }
            await MainActor.run { vm.commitLiveSettings() }
        }
    }

    /// 立即提交防抖队列中的修改（关闭面板 / 进入后台时调用）。
    private func flushCommit() {
        commitTask?.cancel()
        commitTask = nil
        vm.commitLiveSettings()
    }
}

/// 打开自定义主题编辑器：`theme == nil` 表示新建。
struct ThemeEditorRequest: Identifiable {
    let id = UUID()
    let theme: ReadingTheme?
}

struct HourStepper: View {
    @Binding var hour: Int

    var body: some View {
        HStack(spacing: 6) {
            Button {
                hour = (hour + 23) % 24
            } label: {
                Image(systemName: "minus")
                    .font(.system(size: 10, weight: .semibold))
            }
            .buttonStyle(.plain)
            Text(String(format: "%02d:00", hour))
                .font(.system(size: 12, weight: .medium))
                .monospacedDigit()
                .frame(width: 44)
            Button {
                hour = (hour + 1) % 24
            } label: {
                Image(systemName: "plus")
                    .font(.system(size: 10, weight: .semibold))
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(Color.primary.opacity(0.06), in: Capsule())
    }
}

/// 自定义主题编辑器：新建与编辑共用同一套状态。
/// 修改检测基于「原始快照 vs 当前编辑值」，颜色比较统一换算成 UIColor，
/// 避免 #7a5c3e / #7A5C3E 这类大小写差异导致「改了颜色却判定未修改」。
struct CustomThemeEditor: View {
    @ObservedObject var themeManager: ThemeManager
    /// nil 表示新建；非 nil 表示编辑已有自定义主题（主题 ID 保持不变）。
    let editing: ReadingTheme?
    let onSave: (ReadingTheme) -> Void
    @Environment(\.dismiss) private var dismiss

    private struct Snapshot: Equatable {
        var name: String
        var backgroundHex: String
        var textHex: String
        var accentHex: String
        var isDark: Bool
        var backgroundImageName: String?
    }

    @State private var name: String
    @State private var backgroundHex: String
    @State private var textHex: String
    @State private var accentHex: String
    @State private var isDark: Bool
    @State private var backgroundImageName: String?
    @State private var backgroundPreview: UIImage?
    @State private var photoItem: PhotosPickerItem?
    /// 本次编辑中新写入的背景图，取消时清理。
    @State private var createdImages: [String] = []
    /// 本次编辑中被替换/移除的背景图，保存成功后再删除文件。
    @State private var pendingDeletions: [String] = []
    @State private var original: Snapshot

    init(themeManager: ThemeManager, editing: ReadingTheme?, onSave: @escaping (ReadingTheme) -> Void) {
        self.themeManager = themeManager
        self.editing = editing
        self.onSave = onSave
        let theme = editing
        let snapshot = Snapshot(name: theme?.name ?? "我的主题",
                                backgroundHex: theme?.backgroundHex ?? "#F6EFE1",
                                textHex: theme?.textHex ?? "#3B342A",
                                accentHex: theme?.accentHex ?? "#7A5C3E",
                                isDark: theme?.isDark ?? false,
                                backgroundImageName: theme?.backgroundImageName)
        _name = State(initialValue: snapshot.name)
        _backgroundHex = State(initialValue: snapshot.backgroundHex)
        _textHex = State(initialValue: snapshot.textHex)
        _accentHex = State(initialValue: snapshot.accentHex)
        _isDark = State(initialValue: snapshot.isDark)
        _backgroundImageName = State(initialValue: snapshot.backgroundImageName)
        _backgroundPreview = State(initialValue: snapshot.backgroundImageName.flatMap { ThemeBackgroundStore.image(named: $0) })
        _original = State(initialValue: snapshot)
    }

    private var trimmedName: String {
        name.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// 是否有有效修改：新建时只要名称非空即可保存；编辑时名称、颜色、深色标记、背景图任一变化即为已修改。
    private var isDirty: Bool {
        guard editing != nil else { return true }
        if trimmedName != original.name { return true }
        if isDark != original.isDark { return true }
        if backgroundImageName != original.backgroundImageName { return true }
        return !sameColor(backgroundHex, original.backgroundHex)
            || !sameColor(textHex, original.textHex)
            || !sameColor(accentHex, original.accentHex)
    }

    private var canSave: Bool {
        !trimmedName.isEmpty && isDirty
    }

    private func sameColor(_ lhs: String, _ rhs: String) -> Bool {
        UIColor(hex: lhs).isEqual(UIColor(hex: rhs))
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 18) {
                HStack(spacing: 14) {
                    previewCard

                    VStack(spacing: 12) {
                        HStack {
                            Text("名称").font(.system(size: 13))
                            Spacer()
                            TextField("主题名称", text: $name)
                                .multilineTextAlignment(.trailing)
                                .font(.system(size: 13))
                                .submitLabel(.done)
                        }
                        ColorPicker("背景色", selection: colorBinding($backgroundHex), supportsOpacity: false)
                            .font(.system(size: 13))
                        ColorPicker("文字色", selection: colorBinding($textHex), supportsOpacity: false)
                            .font(.system(size: 13))
                        ColorPicker("强调色", selection: colorBinding($accentHex), supportsOpacity: false)
                            .font(.system(size: 13))
                        HStack(spacing: 12) {
                            PhotosPicker(selection: $photoItem, matching: .images) {
                                Label(backgroundImageName == nil ? "选择背景图" : "更换背景图",
                                      systemImage: "photo")
                                    .font(.system(size: 13))
                            }
                            if backgroundImageName != nil {
                                Button {
                                    removeBackgroundImage()
                                } label: {
                                    Text("移除")
                                        .font(.system(size: 12))
                                        .foregroundStyle(.red)
                                }
                                .buttonStyle(.plain)
                            }
                            Spacer()
                        }
                        Toggle("深色主题", isOn: $isDark)
                            .font(.system(size: 13))
                    }
                }

                Spacer(minLength: 0)

                Button(action: save) {
                    Text(editing == nil ? "保存并使用" : "保存修改")
                        .font(.system(size: 15, weight: .semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 13)
                        .background(canSave ? Color(hex: accentHex) : Color.primary.opacity(0.10),
                                    in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                        .foregroundStyle(canSave ? Color(hex: backgroundHex) : Color.secondary)
                }
                .buttonStyle(.plain)
                .disabled(!canSave)
            }
            .padding(20)
            .navigationTitle(editing == nil ? "自定义主题" : "编辑主题")
            .navigationBarTitleDisplayMode(.inline)
            .onChange(of: backgroundHex) { _, newValue in
                // 背景色变化后自动同步深浅标记，但仍允许用户手动覆盖。
                isDark = UIColor(hex: newValue).relativeLuminance < 0.42
            }
            .onChange(of: photoItem) { _, item in
                guard let item else { return }
                Task {
                    guard let data = try? await item.loadTransferable(type: Data.self),
                          let image = UIImage(data: data),
                          let savedName = ThemeBackgroundStore.save(image: image) else { return }
                    await MainActor.run {
                        replaceBackgroundImage(with: savedName, preview: ThemeBackgroundStore.image(named: savedName))
                    }
                }
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { cancel() }
                }
            }
            .onDisappear {
                // 用户未保存就关闭（下拉手势等）时清理临时文件。
                if !didSave { cleanupCreatedImages() }
            }
        }
        .interactiveDismissDisabled(false)
    }

    @State private var didSave = false

    private var previewCard: some View {
        ZStack {
            Color(hex: backgroundHex)
            if let image = backgroundPreview {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
                Color(hex: backgroundHex).opacity(isDark ? 0.62 : 0.55)
            }
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.black.opacity(0.08), lineWidth: 0.8)
            VStack(spacing: 6) {
                Text(trimmedName.isEmpty ? "未命名" : trimmedName)
                    .font(.system(size: 15, weight: .semibold))
                    .lineLimit(2)
                    .multilineTextAlignment(.center)
                Text("预览文字").font(.system(size: 11))
                Capsule()
                    .fill(Color(hex: accentHex))
                    .frame(width: 46, height: 3)
                    .padding(.top, 2)
            }
            .padding(8)
            .foregroundStyle(Color(hex: textHex))
        }
        .frame(width: 96, height: 122)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    // MARK: - 背景图

    private func replaceBackgroundImage(with name: String, preview: UIImage?) {
        if let old = backgroundImageName {
            pendingDeletions.append(old)
            createdImages.removeAll { $0 == old }
        }
        createdImages.append(name)
        backgroundImageName = name
        backgroundPreview = preview
    }

    private func removeBackgroundImage() {
        if let old = backgroundImageName {
            pendingDeletions.append(old)
            createdImages.removeAll { $0 == old }
        }
        backgroundImageName = nil
        backgroundPreview = nil
        photoItem = nil
    }

    private func cleanupCreatedImages() {
        for name in createdImages {
            ThemeBackgroundStore.delete(named: name)
        }
        createdImages.removeAll()
    }

    private func flushPendingDeletions() {
        for name in pendingDeletions where name != backgroundImageName {
            ThemeBackgroundStore.delete(named: name)
        }
        pendingDeletions.removeAll()
    }

    // MARK: - 保存

    private func save() {
        guard canSave else { return }
        let secondary = UIColor(hex: textHex)
            .blended(with: UIColor(hex: backgroundHex), ratio: 0.42)
            .hexString

        let theme: ReadingTheme
        if var existing = editing {
            // 原地更新：主题 ID 不变，不会产生重复主题，背景图与既有引用都保留。
            existing.name = trimmedName
            existing.backgroundHex = backgroundHex
            existing.textHex = textHex
            existing.secondaryTextHex = secondary
            existing.accentHex = accentHex
            existing.isDark = isDark
            existing.backgroundImageName = backgroundImageName
            themeManager.update(existing)
            theme = existing
        } else {
            theme = themeManager.addCustom(name: trimmedName,
                                           background: backgroundHex,
                                           text: textHex,
                                           secondary: secondary,
                                           accent: accentHex,
                                           isDark: isDark,
                                           backgroundImageName: backgroundImageName)
        }
        didSave = true
        createdImages.removeAll()
        flushPendingDeletions()
        // 保存成功后回到「未修改」状态，再次打开时按钮不会误启用。
        original = Snapshot(name: trimmedName,
                            backgroundHex: backgroundHex,
                            textHex: textHex,
                            accentHex: accentHex,
                            isDark: isDark,
                            backgroundImageName: backgroundImageName)
        onSave(theme)
    }

    private func cancel() {
        cleanupCreatedImages()
        dismiss()
    }

    private func colorBinding(_ hex: Binding<String>) -> Binding<Color> {
        Binding(
            get: { Color(hex: hex.wrappedValue) },
            set: { hex.wrappedValue = UIColor($0).hexString }
        )
    }
}
