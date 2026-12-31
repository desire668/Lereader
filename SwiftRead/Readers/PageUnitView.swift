import SwiftUI
import UIKit
import Combine

/// 阅读页单元：背景 + 页眉 + 正文 + 页脚。
/// 页眉页脚与正文完全分离：正文边距只作用于正文区域，页眉页脚位置固定。
struct PageUnitView: View {
    let snapshot: PageSnapshot
    let settings: ReadingSettings
    let theme: ReadingTheme
    let bookTitle: String
    let author: String
    let pageSize: CGSize
    let containerSize: CGSize
    /// 安全区高度：背景覆盖整屏，正文区域保持在安全区内。
    let contentInsets: EdgeInsets
    let headerHeight: CGFloat
    let footerHeight: CGFloat
    let onTap: (CGPoint, CGSize) -> Void
    let onNote: (NSRange) -> Void
    let onPurify: (String) -> Void
    let onMenuRequest: (String, NSRange, CGRect?) -> Void
    let onMenuDismiss: () -> Void
    let onSelectionChanged: (Bool) -> Void
    let onChromeTap: () -> Void
    var onImageTap: ((ReaderImagePreview, CGRect) -> Void)? = nil
    var onCommentTap: ((ParagraphCommentMarker) -> Void)? = nil

    private var horizontalPadding: CGFloat { 16 }

    var body: some View {
        ZStack {
            // 每一页都自带完整背景（纯色或背景图）。
            // 这样翻页时背景会与正文一起参与同一个动画容器，
            // 不会出现「背景固定在屏幕上、正文单独翻动」的割裂感。
            ThemeBackgroundView(theme: theme)
                .frame(width: containerSize.width, height: containerSize.height)

            // 全屏九宫格点击层：正文左右留白、上下留白、页眉页脚外的空白区域
            // 都由它接收点击并按 tapZones 配置执行翻页/菜单。
            // 正文 UITextView 的 tap 与长按手势仍在正文区域优先生效（cancelsTouchesInView=false，
            // 正文内有选区时直接消费点击），这层只兜底「正文以外的所有位置」。
            Color.clear
                .frame(width: containerSize.width, height: containerSize.height)
                .contentShape(Rectangle())
                .onTapGesture { location in
                    handleBackgroundTap(at: location)
                }

            VStack(spacing: 0) {
                if headerHeight > 0 {
                    headerBar
                        .frame(height: headerHeight)
                        .padding(.leading, contentInsets.leading)
                        .padding(.trailing, contentInsets.trailing)
                        .contentShape(Rectangle())
                        .onTapGesture(perform: onChromeTap)
                }

                HStack(spacing: 0) {
                    Spacer(minLength: 0)
                    PageTextView(attributed: snapshot.attributed,
                                 version: snapshot.version,
                                 topInset: snapshot.topInset,
                                 theme: theme,
                                 selectionEnabled: settings.textSelectionEnabled,
                                 dictionaryEnabled: settings.dictionaryEnabled,
                                 onTap: onTap,
                                 onImageTap: onImageTap,
                                 onNote: onNote,
                                 onPurify: onPurify,
                                 onMenuRequest: onMenuRequest,
                                 onMenuDismiss: onMenuDismiss,
                                 onSelectionChanged: onSelectionChanged,
                                 commentMarkers: snapshot.paragraphCommentMarkers,
                                 commentStyle: ParagraphCommentConfiguration.standard.style,
                                 onCommentTap: onCommentTap)
                        .frame(width: pageSize.width, height: pageSize.height)
                    Spacer(minLength: 0)
                }
                .padding(.leading, CGFloat(settings.leftMargin))
                .padding(.trailing, CGFloat(settings.rightMargin))
                .padding(.top, CGFloat(settings.topMargin))
                .padding(.bottom, CGFloat(settings.bottomMargin))

                if footerHeight > 0 {
                    footerBar
                        .frame(height: footerHeight)
                        .padding(.leading, contentInsets.leading)
                        .padding(.trailing, contentInsets.trailing)
                        .contentShape(Rectangle())
                        .onTapGesture(perform: onChromeTap)
                }
            }
            .padding(.top, contentInsets.top)
            .padding(.bottom, contentInsets.bottom)
            .frame(width: containerSize.width, height: containerSize.height)
        }
    }

    // MARK: - 九宫格点击

    /// 空白区域点击：坐标换算成九宫格区域，查配置执行对应动作。
    ///
    /// 页眉/页脚条自身的 onTapGesture 优先消费（工具栏显隐语义保留）；
    /// 走到这里说明点击落在页眉页脚以外或其行内的空白处。
    private func handleBackgroundTap(at location: CGPoint) {
        let ratioX = min(max(location.x / max(containerSize.width, 1), 0), 0.999)
        let ratioY = min(max(location.y / max(containerSize.height, 1), 0), 0.999)
        let zone = settings.tapZones.zone(at: ratioX, ratioY: ratioY)
        switch settings.tapZones.action(for: zone) {
        case .previous:
            onTap(CGPoint(x: 0, y: containerSize.height / 2), containerSize)
        case .next:
            onTap(CGPoint(x: containerSize.width, y: containerSize.height / 2), containerSize)
        case .menu:
            onChromeTap()
        case .none2:
            break
        }
    }

    // MARK: - 页眉

    private var headerBar: some View {
        ZStack {
            HStack(spacing: 10) {
                headerContent(snapshot.headerContent(settings.headerLeft, bookTitle: bookTitle, author: author),
                              alignment: .leading)
                Spacer(minLength: 8)
                headerContent(snapshot.headerContent(settings.headerRight, bookTitle: bookTitle, author: author),
                              alignment: .trailing)
            }
            headerContent(snapshot.headerContent(settings.headerCenter, bookTitle: bookTitle, author: author),
                          alignment: .center)
        }
        .padding(.horizontal, horizontalPadding)
        .overlay(alignment: .bottom) {
            if settings.headerDivider {
                Rectangle()
                    .fill(theme.divider)
                    .frame(height: 0.5)
                    .padding(.horizontal, horizontalPadding)
            }
        }
    }

    private func headerContent(_ content: HeaderFooterContent, alignment: Alignment) -> some View {
        contentView(content,
                    fontSize: max(9, CGFloat(settings.headerFontSize)),
                    color: color(for: settings.headerColorHex).opacity(settings.headerOpacity),
                    alignment: alignment)
    }

    // MARK: - 页脚

    private var footerBar: some View {
        ZStack {
            HStack(spacing: 10) {
                footerContent(snapshot.headerContent(settings.footerLeft, bookTitle: bookTitle, author: author),
                              alignment: .leading)
                Spacer(minLength: 8)
                footerContent(snapshot.headerContent(settings.footerRight, bookTitle: bookTitle, author: author),
                              alignment: .trailing)
            }
            footerContent(snapshot.headerContent(settings.footerCenter, bookTitle: bookTitle, author: author),
                          alignment: .center)
        }
        .padding(.horizontal, horizontalPadding)
        .overlay(alignment: .top) {
            if settings.footerDivider {
                Rectangle()
                    .fill(theme.divider)
                    .frame(height: 0.5)
                    .padding(.horizontal, horizontalPadding)
            }
        }
    }

    private func footerContent(_ content: HeaderFooterContent, alignment: Alignment) -> some View {
        contentView(content,
                    fontSize: max(9, CGFloat(settings.footerFontSize)),
                    color: color(for: settings.footerColorHex).opacity(settings.footerOpacity),
                    alignment: alignment)
    }

    @ViewBuilder
    private func contentView(_ content: HeaderFooterContent,
                             fontSize: CGFloat,
                             color: Color,
                             alignment: Alignment) -> some View {
        switch content {
        case .text(let text):
            Text(text)
                .font(.system(size: fontSize))
                .foregroundStyle(color)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
                .frame(maxWidth: .infinity, alignment: alignment)
        case .battery(let style):
            BatteryBadge(style: style, fontSize: fontSize, color: color)
                .frame(maxWidth: .infinity, alignment: alignment)
        }
    }

    private func color(for hex: String?) -> Color {
        guard let hex, !hex.isEmpty else { return theme.secondaryColor }
        return Color(hex: hex)
    }
}

/// 页眉页脚内容：纯文本或实时电量。
enum HeaderFooterContent {
    enum BatteryStyle: Equatable {
        case level
        case icon
        case iconWithText
    }

    case text(String)
    case battery(BatteryStyle)
}

/// 电量徽标，监听系统电量与充电状态变化。
private struct BatteryBadge: View {
    let style: HeaderFooterContent.BatteryStyle
    let fontSize: CGFloat
    let color: Color

    @State private var level: Float = UIDevice.current.batteryLevel
    @State private var batteryState: UIDevice.BatteryState = UIDevice.current.batteryState

    var body: some View {
        HStack(spacing: 3) {
            if style != .level {
                Image(systemName: symbolName)
                    .font(.system(size: fontSize))
            }
            if style != .icon {
                Text(percentText)
                    .font(.system(size: fontSize))
                    .monospacedDigit()
            }
        }
        .foregroundStyle(color)
        .onAppear {
            UIDevice.current.isBatteryMonitoringEnabled = true
            refresh()
        }
        .onReceive(NotificationCenter.default.publisher(for: UIDevice.batteryLevelDidChangeNotification)) { _ in
            refresh()
        }
        .onReceive(NotificationCenter.default.publisher(for: UIDevice.batteryStateDidChangeNotification)) { _ in
            refresh()
        }
    }

    private func refresh() {
        level = UIDevice.current.batteryLevel
        batteryState = UIDevice.current.batteryState
    }

    private var percentText: String {
        guard level >= 0 else { return "--" }
        return "\(Int((level * 100).rounded()))%"
    }

    private var symbolName: String {
        if batteryState == .charging || batteryState == .full {
            if batteryState == .charging, UIImage(systemName: "battery.100percent.bolt") != nil {
                return "battery.100percent.bolt"
            }
            return "battery.100percent"
        }
        guard level >= 0 else { return "battery.100percent" }
        switch level {
        case ..<0.125: return "battery.0percent"
        case ..<0.375: return "battery.25percent"
        case ..<0.625: return "battery.50percent"
        case ..<0.875: return "battery.75percent"
        default: return "battery.100percent"
        }
    }
}


// MARK: - 页眉页脚内容解析

private extension PageSnapshot {
    func headerContent(_ item: HeaderFooterItem,
                       bookTitle: String,
                       author: String) -> HeaderFooterContent {
        switch item {
        case .none:
            return .text("")
        case .bookTitle:
            return .text(bookTitle)
        case .author:
            return .text(author)
        case .chapterTitle:
            return .text(chapterTitle)
        case .chapterNumber:
            return .text("第 \(chapterIndex + 1) / \(chapterCount) 章")
        case .chapterProgress:
            return .text("\(pageIndex + 1) / \(pageCount)")
        case .progress:
            return .text("\(Int((overallProgress * 100).rounded()))%")
        case .date:
            return .text(Self.dateFormatter.string(from: Date()))
        case .time:
            return .text(Self.timeFormatter.string(from: Date()))
        case .weekday:
            return .text(Self.weekdayFormatter.string(from: Date()))
        case .totalPages:
            return .text("共 \(pageCount) 页")
        case .batteryLevel:
            return .battery(.level)
        case .batteryIcon:
            return .battery(.icon)
        case .batteryIconText:
            return .battery(.iconWithText)
        }
    }

    static let dateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "yyyy年M月d日"
        return formatter
    }()

    static let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "HH:mm"
        return formatter
    }()

    static let weekdayFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "EEEE"
        return formatter
    }()
}
