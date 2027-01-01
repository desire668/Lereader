import SwiftUI
import UIKit
import Photos

/// 长按选字「分享」时传给书摘卡片的数据。
struct ShareQuotePayload: Identifiable {
    let id = UUID()
    let text: String
    let bookTitle: String
    let author: String
    let backgroundHex: String
    let textHex: String
    let secondaryTextHex: String
    let accentHex: String
    let date: Date
}

/// 把选中的文字渲染成日历样式的书摘图片（3:4 竖版）。
enum ShareQuoteCardRenderer {
    static let canvas = CGSize(width: 1080, height: 1440)

    static func render(_ payload: ShareQuotePayload) -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        return UIGraphicsImageRenderer(size: canvas, format: format).image { _ in
            draw(payload)
        }
    }

    private static func draw(_ payload: ShareQuotePayload) {
        let bounds = CGRect(origin: .zero, size: canvas)
        let paper = UIColor(hex: payload.backgroundHex)
        let ink = UIColor(hex: payload.textHex)
        let secondary = UIColor(hex: payload.secondaryTextHex)
        let accent = UIColor(hex: payload.accentHex)

        paper.setFill()
        UIRectFill(bounds)

        // 细边框，像一页撕下来的日历纸。
        let frame = UIBezierPath(roundedRect: bounds.insetBy(dx: 36, dy: 36), cornerRadius: 32)
        frame.lineWidth = 2
        ink.withAlphaComponent(0.08).setStroke()
        frame.stroke()

        let margin: CGFloat = 96
        let contentWidth = canvas.width - margin * 2

        // 顶部日历日期：大号日 + 年月 / 星期。
        let components = Calendar.current.dateComponents([.year, .month, .day, .weekday], from: payload.date)
        let year = components.year ?? 2026
        let month = components.month ?? 1
        let day = components.day ?? 1
        let weekdays = ["星期日", "星期一", "星期二", "星期三", "星期四", "星期五", "星期六"]
        let weekdayIndex = min(max((components.weekday ?? 1) - 1, 0), weekdays.count - 1)

        let dayText = "\(day)" as NSString
        let dayAttributes: [NSAttributedString.Key: Any] = [
            .font: UIFont.systemFont(ofSize: 168, weight: .bold),
            .foregroundColor: ink
        ]
        let daySize = dayText.size(withAttributes: dayAttributes)
        dayText.draw(at: CGPoint(x: margin - 6, y: 66), withAttributes: dayAttributes)

        let dateX = margin + max(daySize.width, 96) + 30
        ("\(year)年\(month)月" as NSString).draw(
            at: CGPoint(x: dateX, y: 116),
            withAttributes: [
                .font: UIFont.systemFont(ofSize: 38, weight: .semibold),
                .foregroundColor: ink
            ])
        (weekdays[weekdayIndex] as NSString).draw(
            at: CGPoint(x: dateX, y: 178),
            withAttributes: [
                .font: UIFont.systemFont(ofSize: 30, weight: .regular),
                .foregroundColor: secondary
            ])

        drawLine(from: CGPoint(x: margin, y: 312), to: CGPoint(x: canvas.width - margin, y: 312),
                 color: ink.withAlphaComponent(0.12), width: 1.5)

        // 装饰引号
        ("“" as NSString).draw(
            at: CGPoint(x: margin - 16, y: 336),
            withAttributes: [
                .font: quoteFont(size: 150),
                .foregroundColor: accent.withAlphaComponent(0.24)
            ])

        // 书摘正文：字号随长度自适应，超长时末尾截断。
        let quote = payload.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let textRect = CGRect(x: margin, y: 486, width: contentWidth, height: 640)
        drawingQuote(quote, in: textRect, ink: ink).draw(
            with: textRect,
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            context: nil)

        drawLine(from: CGPoint(x: margin, y: 1170), to: CGPoint(x: canvas.width - margin, y: 1170),
                 color: ink.withAlphaComponent(0.08), width: 1.5)

        // 底部书名与作者
        let title = payload.bookTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        let author = payload.author.trimmingCharacters(in: .whitespacesAndNewlines)
        let footerWidth = contentWidth - 130
        var footerY: CGFloat = 1204
        if !title.isEmpty {
            let paragraph = NSMutableParagraphStyle()
            paragraph.lineBreakMode = .byTruncatingTail
            ("《\(title)》" as NSString).draw(
                with: CGRect(x: margin, y: footerY, width: footerWidth, height: 50),
                options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine],
                attributes: [
                    .font: UIFont.systemFont(ofSize: 36, weight: .semibold),
                    .foregroundColor: ink,
                    .paragraphStyle: paragraph
                ],
                context: nil)
            footerY += 56
        }
        if !author.isEmpty {
            (author as NSString).draw(
                with: CGRect(x: margin, y: footerY, width: footerWidth, height: 40),
                options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine],
                attributes: [
                    .font: UIFont.systemFont(ofSize: 28, weight: .regular),
                    .foregroundColor: secondary
                ],
                context: nil)
        }

        // 右下角品牌名
        let brand = "闲阅" as NSString
        let brandAttributes: [NSAttributedString.Key: Any] = [
            .font: UIFont.systemFont(ofSize: 28, weight: .semibold),
            .foregroundColor: accent
        ]
        let brandSize = brand.size(withAttributes: brandAttributes)
        brand.draw(at: CGPoint(x: canvas.width - margin - brandSize.width, y: 1212),
                   withAttributes: brandAttributes)
    }

    private static func drawLine(from start: CGPoint, to end: CGPoint, color: UIColor, width: CGFloat) {
        let path = UIBezierPath()
        path.move(to: start)
        path.addLine(to: end)
        path.lineWidth = width
        color.setStroke()
        path.stroke()
    }

    private static func quoteFont(size: CGFloat) -> UIFont {
        if let songti = UIFont(name: "STSongti-SC-Regular", size: size) { return songti }
        if let songti = UIFont(name: "Songti SC", size: size) { return songti }
        if let descriptor = UIFont.systemFont(ofSize: size).fontDescriptor.withDesign(.serif) {
            return UIFont(descriptor: descriptor, size: size)
        }
        return UIFont.systemFont(ofSize: size)
    }

    private static func attributedQuote(_ text: String, size: CGFloat, ink: UIColor) -> NSAttributedString {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = size * 0.4
        paragraph.paragraphSpacing = size * 0.25
        paragraph.lineBreakMode = .byWordWrapping
        return NSAttributedString(string: text, attributes: [
            .font: quoteFont(size: size),
            .foregroundColor: ink,
            .paragraphStyle: paragraph
        ])
    }

    private static func height(of attributed: NSAttributedString, width: CGFloat) -> CGFloat {
        ceil(attributed.boundingRect(with: CGSize(width: width, height: .greatestFiniteMagnitude),
                                     options: [.usesLineFragmentOrigin, .usesFontLeading],
                                     context: nil).height)
    }

    private static func drawingQuote(_ text: String, in rect: CGRect, ink: UIColor) -> NSAttributedString {
        guard !text.isEmpty else { return NSAttributedString() }
        for size in stride(from: CGFloat(54), through: 28, by: -2) {
            let candidate = attributedQuote(text, size: size, ink: ink)
            if height(of: candidate, width: rect.width) <= rect.height {
                return candidate
            }
        }
        let minSize: CGFloat = 28
        var low = 0
        var high = text.count
        while low < high {
            let mid = (low + high + 1) / 2
            let candidate = attributedQuote(String(text.prefix(mid)) + "…", size: minSize, ink: ink)
            if height(of: candidate, width: rect.width) <= rect.height {
                low = mid
            } else {
                high = mid - 1
            }
        }
        let truncated = low > 0 ? String(text.prefix(low)) + "…" : "…"
        return attributedQuote(truncated, size: minSize, ink: ink)
    }
}

/// 书摘图片预览：可保存到相册或调用系统分享。
struct ShareQuoteSheet: View {
    let payload: ShareQuotePayload

    @Environment(\.dismiss) private var dismiss
    @State private var image: UIImage?
    @State private var isSaving = false
    @State private var toast: String?
    @State private var errorMessage: String?

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                Spacer(minLength: 12)
                if let image {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFit()
                        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                        .shadow(color: .black.opacity(0.16), radius: 16, x: 0, y: 8)
                        .padding(.horizontal, 28)
                        .overlay(alignment: .bottom) {
                            if let toast {
                                Text(toast)
                                    .font(.system(size: 12, weight: .medium))
                                    .padding(.horizontal, 14)
                                    .padding(.vertical, 7)
                                    .background(.black.opacity(0.72), in: Capsule())
                                    .foregroundStyle(.white)
                                    .padding(.bottom, 12)
                                    .transition(.opacity)
                            }
                        }
                } else {
                    ProgressView()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                Spacer(minLength: 12)

                HStack(spacing: 12) {
                    Button {
                        saveToAlbum()
                    } label: {
                        Label("保存到相册", systemImage: "square.and.arrow.down")
                            .font(.system(size: 15, weight: .semibold))
                            .frame(maxWidth: .infinity)
                            .frame(height: 46)
                    }
                    .buttonStyle(.bordered)
                    .disabled(image == nil || isSaving)

                    if let image {
                        ShareLink(item: Image(uiImage: image),
                                  preview: SharePreview("书摘", image: Image(uiImage: image))) {
                            Label("分享", systemImage: "square.and.arrow.up")
                                .font(.system(size: 15, weight: .semibold))
                                .frame(maxWidth: .infinity)
                                .frame(height: 46)
                        }
                        .buttonStyle(.borderedProminent)
                    }
                }
                .padding(.horizontal, 24)
                .padding(.top, 12)
                .padding(.bottom, 18)
            }
            .navigationTitle("分享书摘")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { dismiss() }
                }
            }
        }
        .tint(Color(hex: payload.accentHex))
        .task {
            if image == nil {
                image = ShareQuoteCardRenderer.render(payload)
            }
        }
        .alert("提示", isPresented: Binding(get: { errorMessage != nil },
                                         set: { if !$0 { errorMessage = nil } })) {
            Button("好") { errorMessage = nil }
        } message: {
            Text(errorMessage ?? "")
        }
    }

    private func saveToAlbum() {
        guard let image, !isSaving else { return }
        isSaving = true
        Task {
            let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
            guard status == .authorized || status == .limited else {
                isSaving = false
                errorMessage = "没有相册写入权限，请在系统设置中允许「闲阅」添加照片"
                return
            }
            do {
                try await PHPhotoLibrary.shared().performChanges {
                    PHAssetChangeRequest.creationRequestForAsset(from: image)
                }
                isSaving = false
                showToast("已保存到相册")
            } catch {
                isSaving = false
                errorMessage = "保存失败：\(error.localizedDescription)"
            }
        }
    }

    private func showToast(_ text: String) {
        withAnimation(.easeInOut(duration: 0.15)) { toast = text }
        Task {
            try? await Task.sleep(nanoseconds: 1_400_000_000)
            await MainActor.run {
                withAnimation(.easeInOut(duration: 0.2)) { toast = nil }
            }
        }
    }
}
