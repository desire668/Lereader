import Foundation
import Combine

/// 外部文件统一入口。
/// File App「打开方式」、系统分享菜单、拖拽等场景都会通过 `onOpenURL` 把文件 URL 交给 App。
/// URL 在进入本入口前已同步复制到 App 沙盒；这里只保存自有副本，由书架页消费。
@MainActor
final class ExternalOpenCenter: ObservableObject {
    static let shared = ExternalOpenCenter()

    /// 待处理的沙盒副本（按到达顺序）。
    @Published private(set) var pending: [StagedIncomingFile] = []
    private var recentSources: [String: Date] = [:]

    private init() {}

    /// 领取一次处理权。同一来源在冷启动 + onOpenURL 场景可能被系统重复投递。
    func claim(_ file: StagedIncomingFile) -> Bool {
        let now = Date()
        recentSources = recentSources.filter { now.timeIntervalSince($0.value) < 2 }
        if recentSources[file.sourceKey] != nil {
            return false
        }
        recentSources[file.sourceKey] = now
        return true
    }

    func enqueue(_ file: StagedIncomingFile) {
        guard claim(file) else {
            file.remove()
            return
        }
        pending.append(file)
    }

    /// 取出全部待处理文件并清空队列。
    func drain() -> [StagedIncomingFile] {
        let files = pending
        pending.removeAll()
        return files
    }
}
