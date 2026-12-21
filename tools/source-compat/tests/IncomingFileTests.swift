import Foundation
import SwiftData
import CryptoKit
import JavaScriptCore
import CoreFoundation

extension UnitTests {
    static func runIncomingFileTests() {
        print("文件分享接收")
        let manager = FileManager.default
        let root = manager.temporaryDirectory
            .appendingPathComponent("swiftread-incoming-\(UUID().uuidString)", isDirectory: true)
        let sourceDirectory = root.appendingPathComponent("Sources", isDirectory: true)
        let stagingRoot = root.appendingPathComponent("Staging", isDirectory: true)
        try? manager.createDirectory(at: sourceDirectory, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: root) }

        let sourceJSON = """
        [{"bookSourceName":"测试书源","bookSourceUrl":"https://incoming.example","bookSourceType":0}]
        """.data(using: .utf8)!
        let specialName = "我的 书源 #1（合集）.json"
        let specialURL = sourceDirectory.appendingPathComponent(specialName)
        try? sourceJSON.write(to: specialURL)

        do {
            let staged = try IncomingFileStager.stage(specialURL, stagingRoot: stagingRoot)
            check("中文空格特殊字符文件名原样保留", staged.originalName, specialName)
            check("复制后的内容一致", (try? Data(contentsOf: staged.url)) == sourceJSON ? "same" : "different", "same")
            check("复制后的文件存在且可读",
                  manager.fileExists(atPath: staged.url.path) && manager.isReadableFile(atPath: staged.url.path)
                    ? "yes" : "no",
                  "yes")
            check("JSON 扩展名识别为书源",
                  String(describing: IncomingFileClassifier.kind(sourceURL: specialURL, stagedFile: staged)),
                  "bookSourceJSON")
            staged.remove()
            check("任务完成后清理专属目录",
                  manager.fileExists(atPath: staged.containerURL.path) ? "exists" : "removed",
                  "removed")
        } catch {
            check("暂存有效 JSON", "failed: \(error.localizedDescription)", "ok")
        }

        let noExtensionURL = sourceDirectory.appendingPathComponent("来自第三方分享")
        try? sourceJSON.write(to: noExtensionURL)
        do {
            let staged = try IncomingFileStager.stage(noExtensionURL, stagingRoot: stagingRoot)
            check("无扩展名时按内容识别书源 JSON",
                  String(describing: IncomingFileClassifier.kind(sourceURL: noExtensionURL, stagedFile: staged)),
                  "bookSourceJSON")
            staged.remove()
        } catch {
            check("无扩展名书源可暂存", "failed: \(error.localizedDescription)", "ok")
        }

        let textURL = sourceDirectory.appendingPathComponent("普通 文本.txt")
        try? "这是一本普通小说，不是书源 JSON。".data(using: .utf8)!.write(to: textURL)
        do {
            let staged = try IncomingFileStager.stage(textURL, stagingRoot: stagingRoot)
            check("普通文本不会误判为书源 JSON",
                  String(describing: IncomingFileClassifier.kind(sourceURL: textURL, stagedFile: staged)),
                  "book")
            staged.remove()
        } catch {
            check("普通文本可暂存", "failed: \(error.localizedDescription)", "ok")
        }

        let emptyURL = sourceDirectory.appendingPathComponent("空书源.json")
        try? Data().write(to: emptyURL)
        do {
            _ = try IncomingFileStager.stage(emptyURL, stagingRoot: stagingRoot)
            check("空文件错误可区分", "staged", "empty")
        } catch IncomingFileError.empty {
            check("空文件错误可区分", "empty", "empty")
        } catch {
            check("空文件错误可区分", String(describing: error), "empty")
        }

        let missingURL = sourceDirectory.appendingPathComponent("不存在.json")
        do {
            _ = try IncomingFileStager.stage(missingURL, stagingRoot: stagingRoot)
            check("缺失文件错误可区分", "staged", "missing")
        } catch IncomingFileError.missing {
            check("缺失文件错误可区分", "missing", "missing")
        } catch {
            check("缺失文件错误可区分", String(describing: error), "missing")
        }

        let blockedRoot = sourceDirectory.appendingPathComponent("不是目录")
        try? Data([0x01]).write(to: blockedRoot)
        do {
            _ = try IncomingFileStager.stage(specialURL, stagingRoot: blockedRoot)
            check("复制失败错误可区分", "staged", "copyFailed")
        } catch IncomingFileError.copyFailed {
            check("复制失败错误可区分", "copyFailed", "copyFailed")
        } catch {
            check("复制失败错误可区分", String(describing: error), "copyFailed")
        }
    }
}
