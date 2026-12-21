import Foundation
import SwiftData
import CryptoKit
import JavaScriptCore
import CoreFoundation

extension UnitTests {
    @MainActor
    static func runIncomingBookSourceImportTests() async {
        print("文件分享书源导入")
        let manager = FileManager.default
        let root = manager.temporaryDirectory
            .appendingPathComponent("swiftread-incoming-import-\(UUID().uuidString)", isDirectory: true)
        let sourceDirectory = root.appendingPathComponent("Sources", isDirectory: true)
        let stagingRoot = root.appendingPathComponent("Staging", isDirectory: true)
        let storeDirectory = root.appendingPathComponent("Store", isDirectory: true)
        try? manager.createDirectory(at: sourceDirectory, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: root) }

        let importer = BookSourceImporter(store: BookSourceStore(directory: storeDirectory))

        func importJSON(_ text: String, fileName: String) async {
            let sourceURL = sourceDirectory.appendingPathComponent(fileName)
            guard let data = text.data(using: .utf8) else { return }
            try? data.write(to: sourceURL)
            guard let staged = try? IncomingFileStager.stage(sourceURL, stagingRoot: stagingRoot) else {
                check("暂存 \(fileName)", "failed", "ok")
                return
            }
            defer { staged.remove() }
            await importer.importStagedFile(staged)
        }

        await importJSON("""
        {"bookSourceName":"单条书源","bookSourceUrl":"https://single.example","bookSourceType":0}
        """, fileName: "单个 书源.json")
        check("单条书源进入现有导入服务",
              "\(importer.preview?.sources.count ?? -1)-\(importer.preview?.kind == .single ? "single" : "other")",
              "1-single")
        check("中文文件名保留为来源名",
              importer.preview?.origin ?? "",
              "单个 书源.json")
        importer.cancelPreview()

        await importJSON("""
        [
          {"bookSourceName":"数组甲","bookSourceUrl":"https://array-a.example"},
          {"bookSourceName":"数组乙","bookSourceUrl":"https://array-b.example"}
        ]
        """, fileName: "多书源数组.json")
        check("书源数组按集合导入",
              "\(importer.preview?.sources.count ?? -1)-\(importer.preview?.kind == .collection ? "collection" : "other")",
              "2-collection")
        importer.cancelPreview()

        await importJSON("""
        {"name":"合集甲","sources":[
          {"bookSourceName":"集合内书源","bookSourceUrl":"https://collection.example"}
        ]}
        """, fileName: "书源集合.json")
        check("集合包装格式保持兼容",
              "\(importer.preview?.sources.first?.name ?? "")-\(importer.preview?.collectionName ?? "")",
              "集合内书源-合集甲")
        importer.cancelPreview()

        await importJSON("""
        {"bookSourceName":"Legado 兼容源","bookSourceUrl":"https://legado.example",
         "bookSourceType":0,"enabled":false,"ruleSearch":{"bookList":"//a"}}
        """, fileName: "阅读3.0.json")
        check("Legado 字段与启用状态原样保留",
              "\(importer.preview?.sources.first?.name ?? "")-\(importer.preview?.sources.first?.enabled == false ? "disabled" : "enabled")",
              "Legado 兼容源-disabled")
        importer.cancelPreview()

        await importJSON("{broken json", fileName: "格式错误.json")
        checkContains("JSON 格式错误单独提示",
                      importer.alert?.message ?? "",
                      "不是有效的 JSON")
        importer.alert = nil

        await importJSON("{\"hello\":\"world\"}", fileName: "非书源.json")
        checkContains("有效 JSON 非书源单独提示",
                      importer.alert?.message ?? "",
                      "bookSourceName")
        importer.alert = nil
    }
}
