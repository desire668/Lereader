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
        // 识别放到后台线程做（全量 200+ 书源约 250 ms），主线程只写结果：
        // 在 App.init 里同步跑会直接把冷启动拖慢，用户看到的是「点了图标没反应」。
        // 渲染路径上的类型判定走 `detectCached`（进程级缓存），
        // 即使补全还没跑完也不会重复识别。
        // App.init 在主线程执行但不在 MainActor 隔离域内，取 @MainActor 的
        // store 需要显式声明；`backfillInBackground` 内部自己起后台任务，
        // 这里只做一次轻量的「挑待补列表 + 派发」，不会阻塞启动。
        MainActor.assumeIsolated {
            BookSourceContentKindStore.shared
                .backfillInBackground(BookSourceStore.shared.sources)
        }
        // 启动后延迟清理过期缓存：让首帧先渲染完再扫磁盘，
        // 避免冷启动时和书架加载抢 IO。间隔节流由 service 内部负责。
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            await CacheService.shared.autoCleanIfNeeded()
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
                        BookSourceWeightStore.shared.flush()
                        BookSourceHealthManager.shared.flush()
                    }
                    // 回前台时按策略清理过期缓存。
                    // 内部有 6 小时间隔节流，不会每次切前台都全量扫描；
                    // 清理本身在后台线程跑，不阻塞界面。
                    if phase == .active {
                        Task { await CacheService.shared.autoCleanIfNeeded() }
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
