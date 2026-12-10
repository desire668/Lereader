import SwiftUI
import SwiftData

/// 远程封面：带内存缓存与占位图，避免滚动时反复请求。
struct RemoteCoverView: View {
    let urlString: String
    var compact: Bool = false
    /// 书源上下文：封面请求要带上该书的 UA / Referer，否则会遇到反盗链 HTML。
    var sourceID: UUID? = nil
    var referer: String? = nil
    @State private var image: UIImage?
    @State private var failed = false

    var body: some View {
        // 尺寸由调用方的 frame 决定，图片必须在这里就裁剪到容器内：
        // 之前 `.fill` 的图片会撑大 ZStack 再整体裁剪，导致封面溢出到相邻行。
        Color.primary.opacity(0.06)
            .overlay {
                if let image {
                    Image(uiImage: image)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                } else {
                    Image(systemName: failed ? "book.closed" : "photo")
                        .font(.system(size: compact ? 16 : 22, weight: .light))
                        .foregroundStyle(.tertiary)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: compact ? 6 : 8, style: .continuous))
            .contentShape(RoundedRectangle(cornerRadius: compact ? 6 : 8, style: .continuous))
            .task(id: urlString) { await load() }
    }

    private func load() async {
        failed = false
        image = nil
        guard !urlString.isEmpty else {
            failed = true
            return
        }
        let loaded = await BookSourceImageLoader.shared
            .image(for: urlString, sourceID: sourceID, referer: referer)
        if let loaded {
            image = loaded
        } else {
            failed = true
        }
    }
}

final class RemoteImageCache {
    static let shared = RemoteImageCache()
    private let cache = NSCache<NSURL, UIImage>()

    private init() { cache.countLimit = 200 }

    func image(for url: URL) -> UIImage? { cache.object(forKey: url as NSURL) }
    func store(_ image: UIImage, for url: URL) { cache.setObject(image, forKey: url as NSURL) }
}
