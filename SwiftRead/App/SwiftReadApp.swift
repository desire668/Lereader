import SwiftUI
import UIKit
import os.log

@main
struct SwiftReadApp: App {
    @StateObject private var themeManager = ThemeManager()
    @StateObject private var appSettings = AppSettings()
    @Environment(\.scenePhase) private var scenePhase
    private let container = PersistenceController.shared

    init() {
        // 自定义字体只在当前进程内注册，冷启动后必须先注册再排版，
        // 否则打开书籍时 UIFont(name:) 取不到字体会被回退成系统字体。
        FontRegistry.shared.loadIfNeeded()
        // 书架自愈：移除「记录还在、书籍文件已不存在」的本地书，
        // 避免书架上残留一本打开即报「找不到书籍文件」的幽灵书。
        let removed = LibraryStore.purgeMissingLocalBooks(context: container.mainContext)
        if removed > 0 {
            Logger(subsystem: "com.swiftread.app", category: "Library")
                .info("purged \(removed, privacy: .public) book(s) with missing files")
        }
    }

    var body: some Scene {
        WindowGroup {
            RootTabView()
                .environmentObject(themeManager)
                .environmentObject(appSettings)
                // 网页上下文（@webjs 书源）持有隐藏的 WKWebView：进后台与内存告警时回收，
                // 不影响阅读中的请求（凭证在 Cookie 存储里，重进页面会自动重建）。
                .onChange(of: scenePhase) { _, phase in
                    WebContextService.shared.handleScenePhase(Self.webPhase(phase))
                    // 书源仓库的写入是异步落盘的：进后台时确认写完，
                    // 避免「刚导入 13 个、切走就杀进程」丢掉最后一批书源。
                    if phase == .background {
                        BookSourceStore.shared.flush()
                    }
                }
                .onReceive(NotificationCenter.default.publisher(
                    for: UIApplication.didReceiveMemoryWarningNotification)) { _ in
                    WebContextService.shared.handleMemoryPressure()
                }
        }
        .modelContainer(container)
    }

    private static func webPhase(_ phase: ScenePhase) -> WebContextScenePhase {
        switch phase {
        case .active: return .active
        case .background: return .background
        default: return .inactive
        }
    }
}
