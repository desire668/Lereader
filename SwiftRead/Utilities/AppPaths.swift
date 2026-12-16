import Foundation

/// 应用内的持久化路径管理。
enum AppPaths {
    private static let fm = FileManager.default

    static var documents: URL {
        fm.urls(for: .documentDirectory, in: .userDomainMask)[0]
    }

    static var applicationSupport: URL {
        let url = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        ensure(url)
        return url
    }

    /// 导入后书籍文件的归档目录（随 App 备份）。
    static var library: URL {
        let url = documents.appendingPathComponent("Library", isDirectory: true)
        ensure(url)
        return url
    }

    static var covers: URL {
        let url = library.appendingPathComponent("Covers", isDirectory: true)
        ensure(url)
        return url
    }

    /// 用户手动指定的封面（随 App 备份，不与可再生成的缓存一起清理）。
    static var customCovers: URL {
        let url = library.appendingPathComponent("CustomCovers", isDirectory: true)
        ensure(url)
        return url
    }

    /// EPUB 解压缓存目录（可被系统回收，丢失后会自动重新解压）。
    static var epubCache: URL {
        let url = applicationSupport.appendingPathComponent("EPUBCache", isDirectory: true)
        ensure(url)
        return url
    }

    static var fonts: URL {
        let url = documents.appendingPathComponent("Fonts", isDirectory: true)
        ensure(url)
        return url
    }

    /// 自定义阅读主题的背景图目录。
    static var themeBackgrounds: URL {
        let url = applicationSupport.appendingPathComponent("ThemeBackgrounds", isDirectory: true)
        ensure(url)
        return url
    }

    static func ensure(_ url: URL) {
        guard !fm.fileExists(atPath: url.path) else { return }
        try? fm.createDirectory(at: url, withIntermediateDirectories: true)
    }
}
