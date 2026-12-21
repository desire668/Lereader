import Foundation
import SwiftData
import CryptoKit
import JavaScriptCore
import CoreFoundation

func gSource(_ name: String,
             _ url: String,
             enabled: Bool = true,
             searchURL: String = "https://g.example/search?q={{key}}",
             type: Int = 0) -> BookSource {
    let raw = (try? JSONSerialization.data(withJSONObject:
        ["bookSourceName": name,
         "bookSourceUrl": url,
         "bookSourceType": type])) ?? Data()
    return BookSource(id: UUID(), name: name, group: "测试组", sourceURL: url, type: type,
                      enabled: enabled, enabledExplore: false, exploreURL: "",
                      searchURL: searchURL, header: "", comment: "", weight: 0,
                      lastUpdateTime: 0, importedAt: Date(), collectionName: nil, rawJSON: raw)
}

/// 搜索设置的内存实例：不写 UserDefaults，各用例之间互不影响。
/// 精确搜索默认关掉 —— 需要它的用例自己打开，避免默认值变化掩盖过滤行为。
@MainActor
func gSearchSettings(exact: Bool = false,
                     pinned: [SearchSourceKind] = SearchPriority.defaultPinned) -> SearchSettingsStore {
    let settings = SearchSettingsStore(defaults: nil, history: SearchHistoryStore(defaults: nil))
    settings.isExactSearchEnabled = exact
    for kind in settings.pinnedSourceTypes { settings.togglePinned(kind) }
    for kind in pinned { settings.togglePinned(kind) }
    return settings
}

func sampleRaw(name: String, url: String,
               search: String = "https://demo.example/search?q={{key}}") -> Data {
    let dict: [String: Any] = [
        "bookSourceName": name,
        "bookSourceUrl": url,
        "bookSourceGroup": "测试组",
        "searchUrl": search,
        "ruleSearch": ["bookList": "class.book@tag.li", "name": "tag.a@text"],
        "ruleBookInfo": ["name": "tag.h1@text"],
        "ruleToc": ["chapterList": "id.list@tag.a"],
        "ruleContent": ["content": "id.content@html"],
        "header": "{\"User-Agent\":\"UA-Test\"}",
        "jsLib": "function sign(a){return a}"
    ]
    return (try? JSONSerialization.data(withJSONObject: dict)) ?? Data()
}

func sampleSource(name: String, url: String, enabled: Bool = true,
                  exploreURL: String? = nil) -> BookSource {
    BookSource(id: UUID(), name: name, group: "测试组", sourceURL: url, type: 0,
               enabled: enabled, enabledExplore: true,
               exploreURL: exploreURL ?? (url + "/explore"),
               searchURL: "https://demo.example/search?q={{key}}", header: "",
               comment: "", weight: 0, lastUpdateTime: 0, importedAt: Date(),
               collectionName: nil, rawJSON: sampleRaw(name: name, url: url))
}

func m23Source(_ name: String,
               url: String,
               type: Int = 0,
               search: [String: String] = [:],
               info: [String: String] = [:],
               toc: [String: String] = [:],
               content: [String: String] = [:]) -> BookSource {
    var dict: [String: Any] = [
        "bookSourceName": name,
        "bookSourceUrl": url,
        "bookSourceType": type,
        "enabled": true
    ]
    if !search.isEmpty { dict["ruleSearch"] = search }
    if !info.isEmpty { dict["ruleBookInfo"] = info }
    if !toc.isEmpty { dict["ruleToc"] = toc }
    if !content.isEmpty { dict["ruleContent"] = content }
    let raw = (try? JSONSerialization.data(withJSONObject: dict)) ?? Data()
    return BookSource(id: UUID(), name: name, group: "", sourceURL: url, type: type,
                      enabled: true, enabledExplore: false, exploreURL: "",
                      searchURL: "", header: "", comment: "", weight: 0,
                      lastUpdateTime: 0, importedAt: Date(), collectionName: nil,
                      rawJSON: raw)
}

func m19Source(_ name: String,
               type: Int = 0,
               search: [String: String] = [:],
               explore: [String: String] = [:],
               toc: [String: String] = [:],
               content: [String: String] = [:],
               bookUrlPattern: String = "") -> BookSource {
    var dict: [String: Any] = [
        "bookSourceName": name,
        "bookSourceUrl": "https://\(name.lowercased()).example",
        "bookSourceType": type,
        "enabled": true
    ]
    if !search.isEmpty { dict["ruleSearch"] = search }
    if !explore.isEmpty { dict["ruleExplore"] = explore }
    if !toc.isEmpty { dict["ruleToc"] = toc }
    if !content.isEmpty { dict["ruleContent"] = content }
    if !bookUrlPattern.isEmpty { dict["bookUrlPattern"] = bookUrlPattern }
    let data = (try? JSONSerialization.data(withJSONObject: dict)) ?? Data()
    return BookSource(id: UUID(), name: name, group: "",
                      sourceURL: "https://\(name.lowercased()).example",
                      type: type, enabled: true, enabledExplore: true,
                      exploreURL: explore.isEmpty ? "" : "https://x.example/list?page={{page}}",
                      searchURL: search.isEmpty ? "" : "https://x.example/search?q={{key}}",
                      header: "", comment: "", weight: 0, lastUpdateTime: 0,
                      importedAt: Date(), collectionName: nil, rawJSON: data)
}

func makeSongziSource() -> BookSource {
    let songziContent = """
    <js>
    var h = String(java.ajax(baseUrl));
    var m = h.match(/id="songzi-mobile-reader-state">([\\s\\S]*?)<\\/script>/);
    if (!m) { "正文获取失败" } else {
      var j = JSON.parse(m[1]);
      var imgs = (j.chapter && j.chapter.images) ? j.chapter.images : [];
      if (imgs.length === 0) { "本章暂无图片" } else {
        var out = [];
        for (var i = 0; i < imgs.length; i++) { out.push('<img src="' + imgs[i] + '"/>'); }
        out.join("\\n")
      }
    }
    </js>
    """
    let songziToc = """
    <js>
    var h = String(java.ajax(baseUrl));
    var m = h.match(/id="songzi-mobile-detail-state">([\\s\\S]*?)<\\/script>/);
    var arr = [];
    if (m) {
      var j = JSON.parse(m[1]);
      var chs = j.chapters || [];
      var s = "";
      for (var i = 0; i < chs.length; i++) { s += '<a href="/read/' + chs[i].id + '/">' + chs[i].name + '</a>'; }
      var els = org.jsoup.Jsoup.parse(s, baseUrl).select("a");
      for (var k = 0; k < els.size(); k++) { arr.push(els.get(k)); }
    }
    arr
    </js>
    """
    let comicList: [String: String] = [
        "bookList": "a.comic-card", "bookUrl": "@href",
        "coverUrl": "img@src", "name": "strong@text"
    ]
    return m19Source("松子漫画", type: 0,
                     search: comicList, explore: comicList,
                     toc: ["chapterList": songziToc,
                           "chapterName": "@text", "chapterUrl": "@href"],
                     content: ["content": songziContent],
                     bookUrlPattern: #"https://songzimanhua\.com/book/\d+/?$"#)
}
