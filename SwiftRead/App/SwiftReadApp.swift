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
        // 书源内容类型补全：给升级前导入、还没有类型记录的书源跑一次识别。
        // 可重复执行（已有记录一律跳过，手动覆盖保留），不会产生重复数据。
        //
        // App.init 在主线程执行但不在 MainActor 隔离域内，而类型存储是
        // @MainActor 的；用 assumeIsolated 显式声明「确实在主线程」，
        // 既避免编译错误，也不需要为一次同步补全额外起 Task 打乱启动顺序。
        MainActor.assumeIsolated {
            let sources = BookSourceStore.shared.sources
            let kindStore = BookSourceContentKindStore.shared
            let added = kindStore.backfill(sources)
            kindStore.prune(keeping: sources)
            if added > 0 {
                Logger(subsystem: "com.swiftread.app", category: "BookSource")
                    .info("backfilled content kind for \(added, privacy: .public) source(s)")
            }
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
