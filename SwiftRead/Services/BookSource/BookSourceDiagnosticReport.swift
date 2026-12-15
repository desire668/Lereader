import Foundation

/// 书源兼容性检测结果中的单个测试项。
///
/// 独立成 Foundation-only 文件：报告结构被批量检测汇总（离线测试）与
/// 检测器（UIKit 环境）共同使用，不能拖上 UIKit。
struct DiagnosticStage: Codable, Identifiable {
    enum Status: String, Codable {
        case pass
        case fail
        case skip
    }

    var id: String { key }
    let key: String
    let title: String
    var status: Status
    var detail: String
    var count: Int
    var milliseconds: Int
    /// 失败归因：engine / network / site / blocked / certificate / timeout / unsupported / auth
    var reason: String? = nil
    /// 正文质量分（仅正文项有值，0～100）
    var quality: Int? = nil

    var symbol: String {
        switch status {
        case .pass: return "checkmark.circle.fill"
        case .fail: return "xmark.circle.fill"
        case .skip: return "minus.circle"
        }
    }

    var statusText: String {
        switch status {
        case .pass: return "成功"
        case .fail: return reasonLabel ?? "失败"
        case .skip: return "未配置"
        }
    }

    /// 归因的中文说明，报告与界面都用它，避免把「站点 403」写成「引擎缺陷」。
    var reasonLabel: String? {
        switch reason {
        case "engine": return "引擎问题"
        case "network": return "网络错误"
        case "site": return "站点异常"
        case "blocked": return "站点拦截"
        case "certificate": return "证书无效"
        case "timeout": return "超时"
        case "cancelled": return "已取消"
        case "unsupported": return "能力未实现"
        case "auth": return "需要登录"
        default: return nil
        }
    }
}

/// 单个书源的八项检测报告。
struct SourceDiagnosticReport: Codable, Identifiable {
    var id: String { sourceID }
    let sourceID: String
    let name: String
    let sourceURL: String
    /// 分类来源：行文本 / JSON 数组 / JS 脚本 / 无
    let exploreKind: String
    let jsLibBytes: Int
    var stages: [DiagnosticStage]

    func stage(_ key: String) -> DiagnosticStage? {
        stages.first { $0.key == key }
    }

    var passCount: Int { stages.filter { $0.status == .pass }.count }
    var failCount: Int { stages.filter { $0.status == .fail }.count }
    /// 八项里未配置的项不计入分母。
    var scored: Int { stages.filter { $0.status != .skip }.count }
}
