import Foundation
import SwiftData
import CryptoKit
import JavaScriptCore
import CoreFoundation

let fixtureHTML = """
<html><body>
  <div id="content" class="box main">
    <p class="line">第一段</p>
    <p class="line">第二段</p>
    <a href="/book/1.html" title="书一">书一</a>
    <a href="https://example.com/book/2.html">书二</a>
  </div>
  <div class="item" data-id="42"><span class="name">条目</span></div>
  <div class="item special"><span class="name">条目二</span></div>
</body></html>
"""

func imageKey(_ raw: String, base: String = "OEBPS/text/c1.xhtml") -> String {
    switch EPUBImageSource.resolve(raw, baseFile: base) {
    case .bundled(let key): return "bundled:" + key
    case .inline(let data): return "inline:\(data.count)"
    case .remote(let url): return "remote:" + url
    case .invalid: return "invalid"
    }
}

private let fixturesDirectory = ProcessInfo.processInfo.environment["SRC_FIXTURES"]
    ?? (FileManager.default.currentDirectoryPath + "/tools/source-compat/fixtures")

func fixture(_ name: String) -> Data? {
    let url = URL(fileURLWithPath: fixturesDirectory).appendingPathComponent(name)
    return try? Data(contentsOf: url)
}

func fixtureSources(_ name: String) -> [[String: Any]] {
    guard let data = fixture(name) else { return [] }
    let json = (try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]))
    if let array = json as? [[String: Any]] { return array }
    if let dict = json as? [String: Any] { return [dict] }
    return []
}

func fixtureSource(_ dict: [String: Any]) -> BookSource? {
    guard let raw = try? JSONSerialization.data(withJSONObject: dict),
          let name = dict["bookSourceName"] as? String,
          let url = dict["bookSourceUrl"] as? String else { return nil }
    return BookSource(id: UUID(), name: name, group: "漫画", sourceURL: url,
                      type: dict["bookSourceType"] as? Int ?? 0,
                      enabled: true, enabledExplore: true,
                      exploreURL: dict["exploreUrl"] as? String ?? "",
                      searchURL: dict["searchUrl"] as? String ?? "",
                      header: dict["header"] as? String ?? "",
                      comment: "", weight: 0, lastUpdateTime: 0,
                      importedAt: Date(), collectionName: nil, rawJSON: raw)
}
