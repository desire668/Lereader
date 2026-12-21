import Foundation
import SwiftData
import CryptoKit
import JavaScriptCore
import CoreFoundation

extension UnitTests {
    static func runM19SemanticFallbackTests() async {
        print("\n—— M19 现代页面语义兜底 ——")
        let base = URL(string: "https://www.alicesw5.homes/search?category=25")!
        let source = BookSource(
            id: UUID(), name: "语义兜底源", group: "",
            sourceURL: "https://www.alicesw5.homes", type: 0,
            enabled: true, enabledExplore: true, exploreURL: "",
            searchURL: "", header: "", comment: "", weight: 0,
            lastUpdateTime: 0, importedAt: Date(), collectionName: nil,
            rawJSON: Data("{}".utf8))

        let listHTML = #"""
        <html><body>
          <header><a href="/books/999">站内推荐</a></header>
          <nav><a href="/login">登录</a><a href="/search">搜索</a></nav>
          <main>
            <article class="book-feature">
              <a class="book-feature__link" href="/books/653014">
                <div class="book-feature__cover"><img src="/media/cover-a.jpg" alt=""></div>
                <div class="book-feature__info">
                  <h3 class="book-title book-feature__title">贞子的爱</h3>
                  <p class="book-feature__author">作者：小文</p>
                  <p class="book-feature__meta book-meta">奇幻 · 12万字 · 连载</p>
                  <p class="book-feature__summary">一封来自雪夜的来信。</p>
                  <p class="work-tags"><span class="work-tag">奇幻</span><span class="work-tag">悬疑</span></p>
                </div>
              </a>
            </article>
            <article class="book-feature">
              <a class="book-feature__link" href="/books/653015">
                <div class="book-feature__cover"><img data-src="/media/cover-b.jpg"></div>
                <div class="book-feature__info">
                  <h3 class="book-title book-feature__title">长夜行者</h3>
                  <p class="book-feature__author">林川</p>
                  <p class="book-feature__meta book-meta">科幻 · 连载</p>
                </div>
              </a>
            </article>
          </main>
          <footer><a href="/privacy">隐私政策</a></footer>
        </body></html>
        """#
        let books = LegadoSemanticFallback.books(
            in: HTMLDocument.parse(listHTML), base: base, source: source)
        check("M19 语义兜底识别新版书籍卡片数量", "\(books.count)", "2")
        check("M19 语义兜底保留书名", books.first?.name ?? "", "贞子的爱")
        check("M19 语义兜底保留作者", books.first?.author ?? "", "小文")
        check("M19 语义兜底保留新版书籍地址",
              books.first?.bookURL ?? "",
              "https://www.alicesw5.homes/books/653014")
        check("M19 语义兜底保留简介", books.first?.intro ?? "", "一封来自雪夜的来信。")
        check("M19 语义兜底保留标签", books.first?.kind ?? "", "奇幻,悬疑")
        check("M19 语义兜底解析懒加载封面",
              books.last?.coverURL ?? "",
              "https://www.alicesw5.homes/media/cover-b.jpg")
        check("M19 语义兜底排除导航页脚链接", "\(books.count)", "2")

        let detailHTML = #"""
        <html><body>
          <main>
            <h1 class="page_title__4Sgj6">贞子的爱</h1>
            <p class="page_author__x">作者：小文</p>
            <p class="book-meta">分类：奇幻</p>
            <p id="book-summary" class="page_summary__rvrcK">一封来自雪夜的来信。</p>
            <div class="book-cover page_cover___5FK2">
              <img src="https://img.example/cover-a.jpg">
            </div>
            <p class="latest-chapter">最新章节：第 4 章 归途</p>
          </main>
        </body></html>
        """#
        let detail = LegadoSemanticFallback.detail(
            in: HTMLDocument.parse(detailHTML),
            base: URL(string: "https://www.alicesw5.homes/books/653014")!)
        check("M19 语义兜底识别详情书名", detail?.name ?? "", "贞子的爱")
        check("M19 语义兜底识别详情作者", detail?.author ?? "", "小文")
        check("M19 语义兜底识别详情分类", detail?.kind ?? "", "奇幻")
        check("M19 语义兜底识别详情简介", detail?.intro ?? "", "一封来自雪夜的来信。")
        check("M19 语义兜底识别详情封面",
              detail?.coverURL ?? "",
              "https://img.example/cover-a.jpg")
        check("M19 语义兜底识别最新章节", detail?.lastChapter ?? "", "最新章节：第 4 章 归途")

        let chaptersHTML = #"""
        <html><body>
          <div class="ChapterList_container__x">
            <a class="ChapterList_row__yAf4E CatalogHover_entry__ArNFN" href="/read/34949898">
              <span class="ChapterList_title__lKOhT">第 1 章 雪夜</span>
              <span class="ChapterList_meta__NecW6">5,389 字 · 刚刚</span>
            </a>
            <a class="ChapterList_row__yAf4E CatalogHover_entry__ArNFN" href="/read/34949899">
              <span class="ChapterList_title__lKOhT">第 2 章 来信</span>
              <span class="ChapterList_meta__NecW6">4,821 字 · 昨天</span>
            </a>
          </div>
          <a class="related-book" href="/books/999">无关书籍</a>
        </body></html>
        """#
        let tocRaw = try! JSONSerialization.data(withJSONObject: [
            "ruleToc": ["chapterList": "//div[@class='clearfix rec_rullist']/ul"]
        ])
        let tocSource = BookSource(
            id: UUID(), name: "旧目录规则源", group: "",
            sourceURL: "https://www.alicesw5.homes", type: 0,
            enabled: true, enabledExplore: true, exploreURL: "",
            searchURL: "", header: "", comment: "", weight: 0,
            lastUpdateTime: 0, importedAt: Date(), collectionName: nil,
            rawJSON: tocRaw)
        let book = RemoteBook(
            sourceID: tocSource.id, name: "贞子的爱", author: "小文",
            kind: "", intro: "", coverURL: "",
            bookURL: "https://www.alicesw5.homes/books/653014", lastChapter: "")
        let toc = try? await BookSourceService.shared.chapters(
            inHTML: chaptersHTML,
            source: tocSource,
            book: book,
            base: URL(string: "https://www.alicesw5.homes/books/653014")!)
        check("M19 旧目录规则无命中时语义兜底", "\(toc?.chapters.count ?? -1)", "2")
        check("M19 语义兜底章节名不夹带字数",
              toc?.chapters.first?.name ?? "",
              "第 1 章 雪夜")
        check("M19 语义兜底章节地址补全",
              toc?.chapters.first?.url ?? "",
              "https://www.alicesw5.homes/read/34949898")
        check("M19 语义兜底目录不误收书籍链接",
              "\(toc?.chapters.count ?? -1)", "2")

        let priorityHTML = #"""
        <div class="old-catalog">
          <a href="/read/1"><span class="chapter-title">第 1 章 规则命中</span></a>
        </div>
        <a class="ChapterList_row__yAf4E" href="/read/2">
          <span class="ChapterList_title__lKOhT">第 2 章 兜底项</span>
        </a>
        """#
        let priorityRaw = try! JSONSerialization.data(withJSONObject: [
            "ruleToc": ["chapterList": "//div[@class='old-catalog']//a"]
        ])
        let prioritySource = BookSource(
            id: UUID(), name: "目录规则优先源", group: "",
            sourceURL: "https://www.alicesw5.homes", type: 0,
            enabled: true, enabledExplore: true, exploreURL: "",
            searchURL: "", header: "", comment: "", weight: 0,
            lastUpdateTime: 0, importedAt: Date(), collectionName: nil,
            rawJSON: priorityRaw)
        let priorityToc = try? await BookSourceService.shared.chapters(
            inHTML: priorityHTML,
            source: prioritySource,
            book: book,
            base: URL(string: "https://www.alicesw5.homes/books/653014")!)
        check("M19 配置目录规则优先于语义兜底",
              "\(priorityToc?.chapters.count ?? -1)",
              "1")
        check("M19 规则命中时无需回退",
              priorityToc?.chapters.first?.url ?? "",
              "https://www.alicesw5.homes/read/1")

        let mobileDetailHTML = #"""
        <html><body>
          <main>
            <a id="details-menu"
               href="//m.qidian.com/book/1049003034/catalog/"
               title="分卷目录">
              <div class="title">目录</div>
            </a>
            <div class="detail__chapters">
              <a class="detail__chapters-item" href="/chapter/1049003034/1/aaa/">第1章 初见</a>
              <a class="detail__chapters-item" href="/chapter/1049003034/2/bbb/">第2章 夜行</a>
              <a class="detail__chapters-item" href="/chapter/1049003034/3/ccc/">第3章 归途</a>
            </div>
          </main>
        </body></html>
        """#
        let mobileDetailBase = URL(string: "https://m.qidian.com/book/1049003034/")!
        let mobileCatalogEntry = LegadoSemanticFallback.catalogEntry(
            in: HTMLDocument.parse(mobileDetailHTML),
            base: mobileDetailBase)
        let mobileCatalogEntryValue = mobileCatalogEntry?.absoluteString ?? "nil"
        check("M19 移动详情识别完整目录入口",
              mobileCatalogEntryValue,
              "https://m.qidian.com/book/1049003034/catalog/")

        let mobileCatalogHTML = #"""
        <html><body>
          <main class="catalog">
            <div class="chapterItemWrapperExpand_1x6xn_1281">
              <a class="chapterItem_1x6xn_579" href="/chapter/1049003034/1/aaa/">第1章 初见</a>
              <a class="chapterItem_1x6xn_579" href="/chapter/1049003034/2/bbb/">第2章 夜行</a>
              <a class="chapterItem_1x6xn_579" href="/chapter/1049003034/3/ccc/">第3章 归途</a>
              <a class="chapterItem_1x6xn_579" href="/chapter/1049003034/3/ccc/">第3章 归途</a>
            </div>
          </main>
        </body></html>
        """#
        let qidianBook = RemoteBook(
            sourceID: tocSource.id, name: "有仙则名", author: "作者",
            kind: "", intro: "", coverURL: "",
            bookURL: mobileDetailBase.absoluteString, lastChapter: "")
        let mobileToc = try? await BookSourceService.shared.chapters(
            inHTML: mobileCatalogHTML,
            source: tocSource,
            book: qidianBook,
            base: mobileCatalogEntry!)
        check("M19 新目录页提取完整章节", "\(mobileToc?.chapters.count ?? -1)", "3")
        check("M19 最新章首尾重复只保留一次",
              mobileToc?.chapters.map(\.name).joined(separator: ",") ?? "",
              "第1章 初见,第2章 夜行,第3章 归途")
        check("M19 完整目录保留哈希类名下的章节地址",
              mobileToc?.chapters.last?.url ?? "",
              "https://m.qidian.com/chapter/1049003034/3/ccc/")

        let ordinaryDetail = HTMLDocument.parse("""
        <main>
          <a href="/book/1049003034/">书籍详情</a>
          <a href="/chapter/1049003034/1/aaa/">第1章 初见</a>
        </main>
        """)
        let ordinaryCatalogEntry = LegadoSemanticFallback.catalogEntry(
            in: ordinaryDetail,
            base: mobileDetailBase)
        let ordinaryCatalogEntryValue = ordinaryCatalogEntry?.absoluteString ?? "nil"
        check("M19 普通书籍与章节链接不误判目录入口",
              ordinaryCatalogEntryValue,
              "nil")

        let headerCatalog = HTMLDocument.parse("""
        <header><a href="/book/1049003034/catalog/">目录</a></header>
        """)
        let headerCatalogEntry = LegadoSemanticFallback.catalogEntry(
            in: headerCatalog,
            base: mobileDetailBase)
        let headerCatalogEntryValue = headerCatalogEntry?.absoluteString ?? "nil"
        check("M19 导航区目录链接不误判完整目录入口",
              headerCatalogEntryValue,
              "nil")
        let currentCatalogPage = URL(string: "https://m.qidian.com/book/1049003034/catalog/")!
        let currentCatalogEntry = LegadoSemanticFallback.catalogEntry(
            in: HTMLDocument.parse(#"<main><a href="/book/1049003034/catalog/">目录</a></main>"#),
            base: currentCatalogPage)
        let currentCatalogEntryValue = currentCatalogEntry?.absoluteString ?? "nil"
        check("M19 指向当前页的目录链接不重复抓取",
              currentCatalogEntryValue,
              "nil")

        let jsonPipelineRaw = try! JSONSerialization.data(withJSONObject: [
            "ruleToc": [
                "chapterList": #"""
                @js:
                var out = new Packages.java.util.ArrayList();
                var items = JSON.parse(String(result)).data.chapters || [];
                for (var i = 0; i < items.length; i++) {
                    out.add(JSON.stringify({
                        "t": String(items[i].title),
                        "u": String(items[i].chapter_no)
                    }));
                }
                out;
                """#,
                "chapterName": "$.t",
                "chapterUrl": "$.u\n@js: 'https://www.alicesw5.homes/api/v1/chapters/' + result;"
            ]
        ])
        let jsonPipelineSource = BookSource(
            id: UUID(), name: "JSON 字段流水线源", group: "",
            sourceURL: "https://www.alicesw5.homes", type: 0,
            enabled: true, enabledExplore: true, exploreURL: "",
            searchURL: "", header: "", comment: "", weight: 0,
            lastUpdateTime: 0, importedAt: Date(), collectionName: nil,
            rawJSON: jsonPipelineRaw)
        let jsonPipelineText = #"""
        {"data":{"chapters":[
          {"title":"第 1 章 雪夜","chapter_no":"34949898"},
          {"title":"第 2 章 来信","chapter_no":"34949899"}
        ]}}
        """#
        let jsonPipelineValue = try? JSONSerialization.jsonObject(
            with: Data(jsonPipelineText.utf8))
        let jsonPipelineToc = try? await BookSourceService.shared.chapters(
            inHTML: jsonPipelineText,
            source: jsonPipelineSource,
            book: book,
            base: URL(string: "https://www.alicesw5.homes/api/v1/books/653014/chapters")!,
            json: jsonPipelineValue)
        check("M19 JSON 字段流水线保留目录数量",
              "\(jsonPipelineToc?.chapters.count ?? -1)",
              "2")
        check("M19 JSON 字段流水线拼接章节地址",
              jsonPipelineToc?.chapters.first?.url ?? "",
              "https://www.alicesw5.homes/api/v1/chapters/34949898")
    }
}
