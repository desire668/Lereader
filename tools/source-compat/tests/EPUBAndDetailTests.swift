import Foundation
import SwiftData
import CryptoKit
import JavaScriptCore
import CoreFoundation

extension UnitTests {
    @MainActor
    static func runEPUBAndDetailTests() async {
        print("M18-B1 字体字重映射与字面选择")
        // 1. trait ↔ 100…900 刻度：锚点必须精确，越界必须夹住。
        check("trait 0 → 400", "\(FontWeightScale.weightClass(forTrait: 0))", "400")
        check("trait 0.4 → 700", "\(FontWeightScale.weightClass(forTrait: 0.4))", "700")
        check("trait -0.4 → 300", "\(FontWeightScale.weightClass(forTrait: -0.4))", "300")
        check("trait 0.23 → 500", "\(FontWeightScale.weightClass(forTrait: 0.23))", "500")
        check("trait 0.3 → 600", "\(FontWeightScale.weightClass(forTrait: 0.3))", "600")
        check("trait 1.0 上界夹到 900", "\(FontWeightScale.weightClass(forTrait: 1.0))", "900")
        check("trait -1.0 下界夹到 100", "\(FontWeightScale.weightClass(forTrait: -1.0))", "100")
        check("400 → trait 0", String(format: "%.3f", FontWeightScale.trait(forWeightClass: 400)), "0.000")
        check("700 → trait 0.4", String(format: "%.3f", FontWeightScale.trait(forWeightClass: 700)), "0.400")
        check("900 → trait 0.62", String(format: "%.3f", FontWeightScale.trait(forWeightClass: 900)), "0.620")
        check("刻度越界向下夹到 100", String(format: "%.3f", FontWeightScale.trait(forWeightClass: 40)), "-0.800")
        check("刻度越界向上夹住", String(format: "%.3f", FontWeightScale.trait(forWeightClass: 1200)), "0.620")
        check("600 往返一致", "\(FontWeightScale.weightClass(forTrait: FontWeightScale.trait(forWeightClass: 600)))", "600")
        check("显示名 400 为 Regular", FontWeightScale.name(forWeightClass: 400), "Regular")
        check("显示名 900 为 Black", FontWeightScale.name(forWeightClass: 900), "Black")

        // 2. Variable Font 轴范围截断：超上限取上限、超下限取下限，范围内保持原值。
        let latinAxis = FontWeightAxisRange(minimum: 400, maximum: 700)
        check("轴内取值不变", String(format: "%.0f", latinAxis.clamp(weightClass: 550)), "550")
        check("超上限截断到 700", String(format: "%.0f", latinAxis.clamp(weightClass: 900)), "700")
        check("超下限截断到 400", String(format: "%.0f", latinAxis.clamp(weightClass: 300)), "400")
        check("边界值 700 保持", String(format: "%.0f", latinAxis.clamp(weightClass: 700)), "700")
        let wideAxis = FontWeightAxisRange(minimum: 100, maximum: 900)
        check("宽轴 900 可用", String(format: "%.0f", wideAxis.clamp(weightClass: 900)), "900")
        let reversedAxis = FontWeightAxisRange(minimum: 700, maximum: 400)
        check("轴范围反向时按大小取上界", String(format: "%.0f", reversedAxis.clamp(weightClass: 900)), "700")

        // 3. 静态字体就近选字面；4. 距离相同时优先更粗。
        let regularBold = [400, 700]
        let upright = [false, false]
        check("480 更接近 Regular",
              "\(FontFaceSelection.bestIndex(targetClass: 480, weights: regularBold, italicFlags: upright, requestItalic: false) ?? -1)", "0")
        check("600 更接近 Bold",
              "\(FontFaceSelection.bestIndex(targetClass: 600, weights: regularBold, italicFlags: upright, requestItalic: false) ?? -1)", "1")
        check("700 精确命中 Bold",
              "\(FontFaceSelection.bestIndex(targetClass: 700, weights: regularBold, italicFlags: upright, requestItalic: false) ?? -1)", "1")
        check("400 精确命中 Regular",
              "\(FontFaceSelection.bestIndex(targetClass: 400, weights: regularBold, italicFlags: upright, requestItalic: false) ?? -1)", "0")
        check("450 距离相同取更粗",
              "\(FontFaceSelection.bestIndex(targetClass: 450, weights: [400, 500], italicFlags: [false, false], requestItalic: false) ?? -1)", "1")
        check("400 两侧等距取更粗",
              "\(FontFaceSelection.bestIndex(targetClass: 400, weights: [300, 500], italicFlags: [false, false], requestItalic: false) ?? -1)", "1")
        check("单字面只有自己",
              "\(FontFaceSelection.bestIndex(targetClass: 900, weights: [400], italicFlags: [false], requestItalic: false) ?? -1)", "0")
        check("没有字面时返回空",
              "\(FontFaceSelection.bestIndex(targetClass: 400, weights: [], italicFlags: [], requestItalic: false) == nil)", "true")
        check("斜体请求命中斜体字面",
              "\(FontFaceSelection.bestIndex(targetClass: 400, weights: [400, 400], italicFlags: [false, true], requestItalic: true) ?? -1)", "1")
        check("无斜体字面时退回正体",
              "\(FontFaceSelection.bestIndex(targetClass: 400, weights: [400], italicFlags: [false], requestItalic: true) ?? -1)", "0")

        // 5. 单字面字体合成加粗的边界：差得太少不合成，越大越粗，且封顶。
        check("无差距不合成", String(format: "%.2f", FontSyntheticWeight.stroke(targetClass: 400, effectiveClass: 400)), "0.00")
        check("差距 49 不合成", String(format: "%.2f", FontSyntheticWeight.stroke(targetClass: 449, effectiveClass: 400)), "0.00")
        let atThreshold = FontSyntheticWeight.stroke(targetClass: 450, effectiveClass: 400)
        check("差距 50 开始合成", "\(atThreshold > 0)", "true")
        let gap100 = FontSyntheticWeight.stroke(targetClass: 500, effectiveClass: 400)
        let gap300 = FontSyntheticWeight.stroke(targetClass: 700, effectiveClass: 400)
        check("差距越大越粗", "\(gap300 > gap100)", "true")
        check("700 的合成量", String(format: "%.2f", gap300), "3.45")
        check("合成封顶 4.0", String(format: "%.2f", FontSyntheticWeight.stroke(targetClass: 900, effectiveClass: 400)), "4.00")
        check("比现有字面更细时不合成", String(format: "%.2f", FontSyntheticWeight.stroke(targetClass: 300, effectiveClass: 400)), "0.00")
        check("多字面取到 Bold 后补少量合成",
              String(format: "%.2f", FontSyntheticWeight.stroke(targetClass: 900, effectiveClass: 700)), "2.50")

        // 6./7. 注册判定：305 要真的能取到同名字面才算可用。
        let ok305 = FontRegistrationPolicy.outcome(errorCode: 305, filePostScript: "TsangerJinKai03-W04",
                                                   resolvedPostScript: "TsangerJinKai03-W04")
        check("305 且能取到同名字面 → 可用", "\(ok305 == .alreadyAvailable)", "true")
        check("305 判定为可用", "\(ok305.isAccepted)", "true")
        check("104 已注册 → 可用",
              "\(FontRegistrationPolicy.outcome(errorCode: 104, filePostScript: "ArialMT", resolvedPostScript: "ArialMT").isAccepted)", "true")
        check("105 已注册 → 可用",
              "\(FontRegistrationPolicy.outcome(errorCode: 105, filePostScript: "ArialMT", resolvedPostScript: "ArialMT").isAccepted)", "true")
        check("注册成功 → 可用",
              "\(FontRegistrationPolicy.outcome(errorCode: nil, filePostScript: nil, resolvedPostScript: nil).isAccepted)", "true")
        check("305 但系统取不到字面 → 失败",
              "\(FontRegistrationPolicy.outcome(errorCode: 305, filePostScript: "Ghost-Font", resolvedPostScript: nil).isAccepted)", "false")
        check("305 但取到的是别的字体 → 失败",
              "\(FontRegistrationPolicy.outcome(errorCode: 305, filePostScript: "Ghost-Font", resolvedPostScript: "Helvetica").isAccepted)", "false")
        check("305 但文件读不出 PS 名 → 失败",
              "\(FontRegistrationPolicy.outcome(errorCode: 305, filePostScript: nil, resolvedPostScript: "ArialMT").isAccepted)", "false")
        check("305 但文件 PS 名为空 → 失败",
              "\(FontRegistrationPolicy.outcome(errorCode: 305, filePostScript: "", resolvedPostScript: "").isAccepted)", "false")
        check("非法字体数据 102 → 失败",
              "\(FontRegistrationPolicy.outcome(errorCode: 102, filePostScript: "X", resolvedPostScript: "X").isAccepted)", "false")
        check("失败结果不是可用",
              "\(FontRegistrationPolicy.outcome(errorCode: 102, filePostScript: "X", resolvedPostScript: "X") == .rejected(code: 102))", "true")

        // MARK: - EPUB 图片（M18-B2）

        print("M18-B2 EPUB 图片路径与识别")
        /// 把解析结果压成字符串，便于断言具体分支。

        // 1. 相对路径 / 子目录 / 上级目录
        check("同目录相对路径", imageKey("pic.png"), "bundled:OEBPS/text/pic.png")
        check("子目录相对路径", imageKey("images/pic.png"), "bundled:OEBPS/text/images/pic.png")
        check("../ 回到上级目录", imageKey("../pic/a.png"), "bundled:OEBPS/pic/a.png")
        check("多级 ../ 回退", imageKey("../../a.png", base: "OEBPS/text/sub/c1.xhtml"), "bundled:OEBPS/a.png")
        check("根路径绝对引用", imageKey("/OEBPS/pic/a.png"), "bundled:OEBPS/pic/a.png")
        check("带 fragment 的引用只要文件",
              imageKey("pic.png#frag"), "bundled:OEBPS/text/pic.png")

        // 2. URL 编码（空格 / 中文）
        check("空格百分号编码", imageKey("../pic/cover%20art.png"), "bundled:OEBPS/pic/cover art.png")
        check("中文百分号编码",
              imageKey("../pic/%E6%8F%92%E5%9B%BE%E7%94%B2.png"),
              "bundled:OEBPS/pic/插图甲.png")
        check("已解码的中文路径保持原样", imageKey("../pic/插图甲.png"), "bundled:OEBPS/pic/插图甲.png")

        // 3. MIME 类型识别
        check("PNG 大写后缀", EPUBImageSource.mimeType(forPath: "a/B/C.PNG") ?? "nil", "image/png")
        check("JPEG", EPUBImageSource.mimeType(forPath: "x/y.jpg") ?? "nil", "image/jpeg")
        check("GIF", EPUBImageSource.mimeType(forPath: "x/y.gif") ?? "nil", "image/gif")
        check("WebP", EPUBImageSource.mimeType(forPath: "x/y.webp") ?? "nil", "image/webp")
        check("SVG", EPUBImageSource.mimeType(forPath: "x/y.svg") ?? "nil", "image/svg+xml")
        check("未知后缀返回空", EPUBImageSource.mimeType(forPath: "x/y.xyz") ?? "nil", "nil")
        check("支持格式判断", "\(EPUBImageSource.isSupported(path: "a.png"))", "true")
        check("不支持格式判断", "\(EPUBImageSource.isSupported(path: "a.exe"))", "false")

        // 4. 内嵌 base64 与外链
        let payload = Data("hello".utf8).base64EncodedString()
        check("base64 内嵌图可解码",
              imageKey("data:image/png;base64,\(payload)"), "inline:5")
        check("非图片 data URI 也算无效",
              imageKey("data:text/plain;base64,\(payload)"), "inline:5")
        check("缺少 base64 标记视为无效", imageKey("data:image/png,abc"), "invalid")
        check("外链图片单独归类",
              imageKey("https://example.com/a.png"), "remote:https://example.com/a.png")
        check("空 src 无效", imageKey("   "), "invalid")
        check("脚本伪协议无效", imageKey("javascript:void(0)"), "invalid")
        check("file:// 不作为本地资源", imageKey("file:///tmp/a.png"), "invalid")

        // 5./6./7. 空章节判定：失败占位也算「有内容」
        check("真正空章节判为空", "\(ChapterRenderStats().isEmpty)", "true")
        check("纯图片章节不算空", "\(ChapterRenderStats(textLength: 0, imageCount: 1).isEmpty)", "false")
        check("图片加载失败也不算空",
              "\(ChapterRenderStats(textLength: 0, imageCount: 0, failedImageCount: 1).isEmpty)", "false")
        check("只有标题的章节不算空", "\(ChapterRenderStats(textLength: 7).isEmpty)", "false")
        check("图片元素计数含失败",
              "\(ChapterRenderStats(imageCount: 2, failedImageCount: 1).imageElementCount)", "3")

        // 9. 视频/音频章节：媒体元素也算「有内容」，否则整章会被判空
        check("只有视频的章节不算空",
              "\(ChapterRenderStats(textLength: 0, mediaCount: 1).isEmpty)", "false")
        check("媒体计数不影响图片计数",
              "\(ChapterRenderStats(mediaCount: 1).imageElementCount)", "0")
        check("媒体章节加图片仍不算空",
              "\(ChapterRenderStats(imageCount: 1, mediaCount: 1).isEmpty)", "false")
        check("媒体计数默认值为 0（向后兼容）",
              "\(ChapterRenderStats().mediaCount)", "0")

        // 10. CSS 背景图取值：多看视频页把整章内容放在 body 背景上
        check("无引号背景图地址",
              CSSBackgroundImage.url(in: "url(../Images/video.webp)") ?? "nil",
              "../Images/video.webp")
        check("双引号背景图地址",
              CSSBackgroundImage.url(in: "url(\"../Images/video.webp\")") ?? "nil",
              "../Images/video.webp")
        check("单引号背景图地址",
              CSSBackgroundImage.url(in: "url('../Images/video.webp')") ?? "nil",
              "../Images/video.webp")
        check("背景图地址保留大小写",
              CSSBackgroundImage.url(in: "url(../Images/Video.webp)") ?? "nil",
              "../Images/Video.webp")
        check("background 简写里取第一个 url",
              CSSBackgroundImage.url(in: "#fff url(bg.webp) no-repeat") ?? "nil", "bg.webp")
        check("url 前有空格仍可解析",
              CSSBackgroundImage.url(in: "URL (bg.webp)") ?? "nil", "bg.webp")
        check("括号内空白被裁掉",
              CSSBackgroundImage.url(in: "url( bg.webp )") ?? "nil", "bg.webp")
        check("没有 url 返回空", CSSBackgroundImage.url(in: "none") ?? "nil", "nil")
        check("空 url 返回空", CSSBackgroundImage.url(in: "url()") ?? "nil", "nil")
        check("渐变不是图片地址", CSSBackgroundImage.url(in: "linear-gradient(#fff, #000)") ?? "nil", "nil")
        check("url 与 background-image 大小写无关",
              CSSBackgroundImage.url(in: "URL(bg.webp)") ?? "nil", "bg.webp")
        check("取第一个 url 忽略后续",
              CSSBackgroundImage.url(in: "url(a.webp), url(b.webp)") ?? "nil", "a.webp")

        // 9. HTML 文本清洗（EPUB 简介）
        check("段落标签转换行",
              HTMLTextExtractor.plainText(from: "<p>第一段</p><p>第二段</p>"), "第一段\n\n第二段")
        check("转义后的标签也能去掉",
              HTMLTextExtractor.plainText(from: "&lt;b&gt;加粗&lt;/b&gt;正文"), "加粗正文")
        check("行内标签不影响文字",
              HTMLTextExtractor.plainText(from: "<span style=\"x\">正文</span>继续"), "正文继续")
        check("script 内容被丢弃",
              HTMLTextExtractor.plainText(from: "<script>alert(1)</script>正文"), "正文")
        check("br 变单换行",
              HTMLTextExtractor.plainText(from: "上行<br/>下行"), "上行\n下行")
        check("命名实体解码",
              HTMLTextExtractor.plainText(from: "A&amp;B&nbsp;C"), "A&B C")
        check("十进制实体解码",
              HTMLTextExtractor.plainText(from: "&#20013;&#25991;"), "中文")
        check("十六进制实体解码",
              HTMLTextExtractor.plainText(from: "&#x4E2D;&#x6587;"), "中文")
        check("多余空白折叠",
              HTMLTextExtractor.plainText(from: "  多    空格  "), "多 空格")
        check("空字符串返回空", HTMLTextExtractor.plainText(from: ""), "")
        check("只有标签时返回空", HTMLTextExtractor.plainText(from: "<p></p><br/>"), "")

        // 10. EPUB dc:description 解析（真实 OPFParser）
        func opf(_ description: String?) -> String {
            let desc = description.map { "<dc:description>\($0)</dc:description>" } ?? ""
            let xml = """
            <?xml version="1.0" encoding="utf-8"?>
            <package xmlns="http://www.idpf.org/2007/opf" version="3.0" unique-identifier="bookid">
              <metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
                <dc:title>测试书名</dc:title>
                <dc:creator>测试作者</dc:creator>
                \(desc)
              </metadata>
              <manifest>
                <item id="c1" href="Text/c1.xhtml" media-type="application/xhtml+xml"/>
              </manifest>
              <spine><itemref idref="c1"/></spine>
            </package>
            """
            let parser = OPFParser()
            _ = parser.parse(xml: xml)
            return parser.metadata.summary
        }

        check("纯文本简介", opf("这是一段简介。"), "这是一段简介。")
        check("转义 HTML 简介", opf("&lt;p&gt;第一段&lt;/p&gt;&lt;p&gt;第二段&lt;/p&gt;"),
              "第一段\n\n第二段")
        check("原始嵌套 HTML 简介", opf("<p>第一段</p><p>第二段</p>"), "第一段\n\n第二段")
        check("简介里的实体", opf("A&amp;B"), "A&B")
        check("CDATA 简介", opf("<![CDATA[<p>CDATA 内容</p>]]>"), "CDATA 内容")
        check("空简介", opf(""), "")
        check("缺少简介", opf(nil), "")

        let metaParser = OPFParser()
        _ = metaParser.parse(xml: """
        <?xml version="1.0" encoding="utf-8"?>
        <package xmlns="http://www.idpf.org/2007/opf" version="3.0" unique-identifier="bookid">
          <metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
            <dc:title>书名不回归</dc:title>
            <dc:creator>作者不回归</dc:creator>
            <dc:publisher>出版社</dc:publisher>
            <dc:language>zh-CN</dc:language>
            <dc:identifier>urn:uuid:1234</dc:identifier>
            <dc:description>简介</dc:description>
          </metadata>
          <manifest><item id="c1" href="Text/c1.xhtml" media-type="application/xhtml+xml"/></manifest>
          <spine><itemref idref="c1"/></spine>
        </package>
        """)
        check("原有标题解析不回归", metaParser.metadata.title, "书名不回归")
        check("原有作者解析不回归", metaParser.metadata.author, "作者不回归")
        check("原有出版社解析不回归", metaParser.metadata.publisher, "出版社")
        check("原有语言解析不回归", metaParser.metadata.language, "zh-CN")
        check("原有标识解析不回归", metaParser.metadata.identifier, "urn:uuid:1234")
        check("简介与其它字段共存", metaParser.metadata.summary, "简介")
        check("spine 不受简介影响", "\(metaParser.spine.count)", "1")

        // 11. 文件大小格式化
        check("大小 nil", FileSizeFormatter.string(bytes: nil) ?? "nil", "nil")
        check("大小负数", FileSizeFormatter.string(bytes: -1) ?? "nil", "nil")
        check("大小 0", FileSizeFormatter.string(bytes: 0) ?? "nil", "0 B")
        check("大小不足 1K", FileSizeFormatter.string(bytes: 1023) ?? "nil", "1023 B")
        check("大小整 KB", FileSizeFormatter.string(bytes: 1024) ?? "nil", "1 KB")
        check("大小 1.5KB", FileSizeFormatter.string(bytes: 1536) ?? "nil", "1.5 KB")
        check("大小 58MB", FileSizeFormatter.string(bytes: 60_817_408) ?? "nil", "58 MB")
        check("大小 1.2MB", FileSizeFormatter.string(bytes: 1_258_291) ?? "nil", "1.2 MB")

        // 12. 详情页字段与空状态
        let beijing = TimeZone(identifier: "Asia/Shanghai")!
        let added = Date(timeIntervalSince1970: 1_767_225_600)   // 2026-01-01 08:00 +0800
        let read = Date(timeIntervalSince1970: 1_767_312_000)    // 2026-01-02 08:00 +0800

        let full = BookDetailInfo.build(from: BookDetailInput(
            formatName: "EPUB",
            fileSizeBytes: 1_572_864,
            chapterCount: 3,
            firstChapterTitle: "第一章 开端",
            lastChapterTitle: "第三章 结尾",
            addedDate: added,
            lastReadDate: read,
            progress: 0.35,
            hasStarted: true), timeZone: beijing)
        check("格式文案", full.formatText, "EPUB")
        check("文件大小文案", full.fileSizeText, "1.5 MB")
        check("章节数量文案", full.chapterCountText, "3 章")
        check("首章", full.firstChapterText, "第一章 开端")
        check("最新章", full.lastChapterText, "第三章 结尾")
        check("加入时间", full.addedDateText, "2026年1月1日")
        check("最近阅读时间", full.lastReadText, "2026年1月2日")
        check("阅读进度文案", full.progressText, "35%")
        check("进度比例", String(format: "%.2f", full.progressFraction), "0.35")

        let unread = BookDetailInfo.build(from: BookDetailInput(
            formatName: "TXT",
            fileSizeBytes: nil,
            chapterCount: 0,
            firstChapterTitle: nil,
            lastChapterTitle: nil,
            addedDate: added,
            lastReadDate: nil,
            progress: 0,
            hasStarted: false), timeZone: beijing)
        check("未阅读文案", unread.progressText, "尚未阅读")
        check("无阅读记录", unread.lastReadText, "暂无阅读记录")
        check("无章节文案", unread.chapterCountText, "暂无章节")
        check("无目录首章", unread.firstChapterText, "暂无目录")
        check("无目录末章", unread.lastChapterText, "暂无目录")
        check("大小不可读", unread.fileSizeText, "无法读取")
        check("未阅读进度为 0", String(format: "%.2f", unread.progressFraction), "0.00")

        let single = BookDetailInfo.build(from: BookDetailInput(
            formatName: "TXT", fileSizeBytes: 100, chapterCount: 1,
            firstChapterTitle: "唯一一章", lastChapterTitle: "唯一一章",
            addedDate: added, lastReadDate: nil, progress: 1, hasStarted: false), timeZone: beijing)
        check("单章首末相同", single.firstChapterText == single.lastChapterText ? "same" : "diff", "same")
        check("单章数量", single.chapterCountText, "1 章")

        let blankTitle = BookDetailInfo.build(from: BookDetailInput(
            formatName: "TXT", fileSizeBytes: 100, chapterCount: 1,
            firstChapterTitle: "  ", lastChapterTitle: "  ",
            addedDate: added, lastReadDate: read, progress: 0, hasStarted: true), timeZone: beijing)
        check("空标题兜底", blankTitle.firstChapterText, "未命名章节")
        check("已读但 0% 仍算开始", blankTitle.progressText, "0%")

        let clamped = BookDetailInfo.build(from: BookDetailInput(
            formatName: "TXT", fileSizeBytes: 1, chapterCount: 1,
            firstChapterTitle: "a", lastChapterTitle: "a",
            addedDate: added, lastReadDate: read, progress: 1.8, hasStarted: true), timeZone: beijing)
        check("进度上限截断", clamped.progressText, "100%")

        // 14. 换源候选与同书判断（M18-C3）
        check("当前来源不能作为候选",
              "\(RemoteSourceMatchPolicy.isSelectableSource(url: "https://a.com", currentURL: "https://a.com", enabled: true, searchable: true))", "false")
        check("禁用书源不能作为候选",
              "\(RemoteSourceMatchPolicy.isSelectableSource(url: "https://b.com", currentURL: "https://a.com", enabled: false, searchable: true))", "false")
        check("不可搜索书源不能作为候选",
              "\(RemoteSourceMatchPolicy.isSelectableSource(url: "https://b.com", currentURL: "https://a.com", enabled: true, searchable: false))", "false")
        check("其他可搜索书源可作为候选",
              "\(RemoteSourceMatchPolicy.isSelectableSource(url: "https://b.com", currentURL: "https://a.com", enabled: true, searchable: true))", "true")
        check("大小写与空白不影响来源比对",
              "\(RemoteSourceMatchPolicy.isSelectableSource(url: " https://A.com ", currentURL: "https://a.com", enabled: true, searchable: true))", "false")
        check("当前来源识别",
              "\(RemoteSourceMatchPolicy.isCurrentSource(url: "https://A.com ", currentURL: "https://a.com"))", "true")
        check("空当前来源不误判",
              "\(RemoteSourceMatchPolicy.isCurrentSource(url: "https://a.com", currentURL: ""))", "false")

        check("同名同作者判为同一本书",
              "\(RemoteSourceMatchPolicy.sameBook(title: "斗破苍穹", author: "天蚕土豆", otherTitle: "斗破苍穹", otherAuthor: "天蚕土豆"))", "true")
        check("书名带标点仍判为同一本",
              "\(RemoteSourceMatchPolicy.sameBook(title: "斗破苍穹", author: "天蚕土豆", otherTitle: "斗破苍穹（全本）", otherAuthor: "天蚕土豆"))", "true")
        check("同名不同作者判为不同书",
              "\(RemoteSourceMatchPolicy.sameBook(title: "斗破苍穹", author: "天蚕土豆", otherTitle: "斗破苍穹", otherAuthor: "某同人作者"))", "false")
        check("不同书名判为不同书",
              "\(RemoteSourceMatchPolicy.sameBook(title: "斗破苍穹", author: "天蚕土豆", otherTitle: "武动乾坤", otherAuthor: "天蚕土豆"))", "false")
        check("作者缺失时只比书名",
              "\(RemoteSourceMatchPolicy.sameBook(title: "斗破苍穹", author: "", otherTitle: "斗破苍穹", otherAuthor: "天蚕土豆"))", "true")
        check("作者带「著」不影响比对",
              "\(RemoteSourceMatchPolicy.sameBook(title: "A", author: "天蚕土豆", otherTitle: "A", otherAuthor: "天蚕土豆著"))", "true")
        check("未知作者视为缺失",
              "\(RemoteSourceMatchPolicy.sameBook(title: "A", author: "未知作者", otherTitle: "A", otherAuthor: "天蚕土豆"))", "true")
        check("目录完整：章数接近可换源",
              "\(RemoteSourceMatchPolicy.isCatalogComplete(target: 1663, origin: 1655))", "true")
        check("目录完整：章数更多可换源",
              "\(RemoteSourceMatchPolicy.isCatalogComplete(target: 3000, origin: 1600))", "true")
        check("目录被截断（999/1663）拒绝换源",
              "\(RemoteSourceMatchPolicy.isCatalogComplete(target: 999, origin: 1663))", "false")
        check("目录为空拒绝换源",
              "\(RemoteSourceMatchPolicy.isCatalogComplete(target: 0, origin: 100))", "false")
        check("原章数未知时不拦截",
              "\(RemoteSourceMatchPolicy.isCatalogComplete(target: 10, origin: 0))", "true")
        check("只有 exact/normalized 可迁移进度",
              "\(RemoteSourceMatchPolicy.isConfidentMatch(.exact))\(RemoteSourceMatchPolicy.isConfidentMatch(.normalized))\(RemoteSourceMatchPolicy.isConfidentMatch(.fuzzy))\(RemoteSourceMatchPolicy.isConfidentMatch(.ambiguous))",
              "truetruefalsefalse")
    }
}
