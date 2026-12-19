<p align="center">
  <img src="docs/screenshots/app-icon.png" width="112" alt="闲阅 App Icon">
</p>

<h1 align="center">闲阅 · Lereader</h1>

<p align="center">
  一个纯本地的 iOS 电子书阅读器，支持 TXT / EPUB 与在线书源（阅读 3.0 规则），排版与主题全部可调。<br>
  没有账号、没有云端——本地书籍与阅读记录只留在这台设备上。
</p>

<p align="center">
  <img src="https://img.shields.io/badge/platform-iOS%2017.0%2B-lightgrey" alt="iOS 17.0+">
  <img src="https://img.shields.io/badge/Swift-5.0-orange" alt="Swift 5.0">
  <img src="https://img.shields.io/badge/UI-SwiftUI%20%2B%20TextKit%202-blue" alt="SwiftUI + TextKit 2">
  <img src="https://img.shields.io/badge/version-1.1.9-green" alt="1.1.9">
  <img src="https://github.com/desire668/Lereader/actions/workflows/release.yml/badge.svg" alt="Build Unsigned IPA">
</p>

## 截图

| 书架 | 阅读 | 设置 |
| :---: | :---: | :---: |
| <img src="docs/screenshots/01-library.png" width="260"> | <img src="docs/screenshots/02-reader.png" width="260"> | <img src="docs/screenshots/03-settings.png" width="260"> |

## 功能

**书架**

- 导入 TXT / EPUB（文件选择器、其它 App 的「用闲阅打开」、文件共享目录）
- 网格 / 列表两种浏览方式，按最近阅读、最近添加、书名、阅读进度排序
- 按书名与作者搜索，只看收藏，重命名，批量管理，删除书籍时一并清掉文件与阅读记录

**TXT / EPUB 解析**

- 自动识别 TXT 编码（UTF-8 / UTF-16 / GB18030 / Big5 等）并按行首正则切分章节，大文件分块索引
- EPUB 解析 OPF / NCX / XHTML / CSS，保留插图与基础排版
- 章节标题可再做一层「标题修正」正则清理

**阅读**

- 分页与滚动两种阅读模式，翻页动画可选；仿真翻页使用系统 `UIPageViewController.pageCurl`（Apple Books 同源内核），支持手指拖动卷曲、松手回弹、单击播放完整卷曲动画
- 全屏九宫格点击翻页：整个屏幕（含正文空白区域）按自定义区域执行上一页 / 下一页 / 菜单，可在阅读设置 → 交互 → 翻页区域中逐格自定义
- 顶部 / 底部工具栏使用随阅读主题适配的毛玻璃材质（系统深色模式下也能保持浅色玻璃）
- 目录（在线书按正文缓存状态灰显未缓存章节）、全文搜索、书签、高亮与笔记、阅读进度与用时统计
- 长按选中文本，使用系统原生菜单复制 / 分享 / 查词典
- 自动隐藏工具栏、阅读时屏幕常亮

**在线书源**

- 导入阅读 3.0（Legado）规则书源，逐源搜索、换源阅读
- 搜索页：固定顶部搜索框、搜索历史（最近优先、去重、上限 50 条）、半屏搜索设置（搜索全部书源 / 置顶站点类型 / 精确搜索），设置改完即记忆
- 发现页只列出「已启用 + 有阅读链路 + 配置了 `exploreUrl`」的书源；书源管理页展示全部已导入书源与真实启用状态
- 网页上下文 `@webjs:`：按书源隔离的 WKWebView 池，页面内可用 `java.ajax` 等兼容接口
- 通用目录分页：`nextTocUrl` 的地址 / 模板 / JS / POST 形态，跨页合并去重保序
- 章节正文两级缓存（磁盘 + 内存），预缓存后续章节并预热排版，翻章即时显示
- 高级设置：搜索 / 目录 / 正文请求并发数与超时时间、章节预缓存数量与并发，全部即时生效

**漫画**

- 漫画书源（`bookSourceType = 2`）：搜索、详情、目录、图片正文与漫画阅读器
- 阅读器支持左右翻页 / 上下滚动、单击显隐工具栏、图片单击预览，右上角封面展开设置面板
- 图片请求走独立会话，不会把书源 Cookie 带到图片 CDN

**排版**

- 内置字体 + 导入 TTF / OTF / TTC / OTC 自定义字体
- 字号、字重、行距、字间距、段间距、段前间距、首行缩进、页边距
- 两端对齐（含中文标点避头尾）与左 / 右 / 居中 / 两端对齐切换
- 章节标题独立样式：字体、字号、对齐、间距
- 页眉页脚：左 / 中 / 右三栏可自由组合书名、章节名、页码、进度、电量、时间，并支持字号、透明度、颜色与分隔线

**主题**

- 内置纯白、米黄、浅绿、夜间、深灰主题
- 自定义主题：背景色、正文色、强调色，以及本地图片作为阅读背景
- 跟随系统深色模式、按时间段自动切换夜间主题、深色主题自动降低亮度

**规则与数据**

- 替换净化：普通文本 / 正则、全局或仅当前书籍、实时预览、规则导入导出（JSON）；规则编译一次复用，后台执行不阻塞阅读
- 目录规则：章节识别与标题修正，可排序、启停、恢复默认
- 缓存管理：分类查看占用并安全清理，不触碰书籍与阅读数据
- 外观：白天 / 深色 / 跟随系统，六种主题色全 App 联动

本地书籍的数据保存在本机：书籍文件在 App 沙盒内，书架、书签、笔记与规则使用 SwiftData / UserDefaults 持久化。在线书源功能需要访问对应书站网络。

## 技术栈

| 层 | 实现 |
| --- | --- |
| UI | SwiftUI（`NavigationStack` / `TabView`），阅读页玻璃材质使用 `UIVisualEffectView` + 绝对材质 `UIBlurEffect` |
| 排版 | TextKit 2 / CoreText 自定义渲染，`Paginator` 负责分页与页码 |
| 数据 | SwiftData（Book / ReadingProgress / Bookmark / Highlight / ReplacementRule），`UserDefaults` + JSON 存设置与自定义主题 |
| 解析 | 自研 TXT 编码探测与章节索引、EPUB（ZIP / OPF / NCX / XHTML / CSS）解析 |

## 项目结构

```
SwiftRead/
├── App/            应用入口
├── Models/         数据模型（书籍、章节、阅读设置、主题、规则）
├── Readers/        阅读器：分页、滚动、排版渲染、玻璃材质
├── TXTParser/      TXT 编码探测、章节识别、索引
├── EPUBParser/     EPUB / ZIP / OPF / XHTML / CSS 解析
├── Services/       书架、导入、缓存、字体、封面、数据持久化
├── Settings/       设置读写与阅读设置面板的数据适配
├── ThemeManager/   主题与自定义背景管理
├── Utilities/      路径与颜色工具
├── Views/          书架、阅读、书签、设置各页面
└── Resources/      Assets、App Icon
Supporting/Info.plist
docs/screenshots/   README 截图
```

## 构建

需要 Xcode 15 及以上（iOS 17.0 SDK）。

```bash
git clone https://github.com/desire668/Lereader.git
cd Lereader
open SwiftRead.xcodeproj
```

选中 `SwiftRead` target → Signing & Capabilities → 选择自己的 Team，然后运行到真机或模拟器。

命令行构建（模拟器）：

```bash
xcodebuild -project SwiftRead.xcodeproj -scheme SwiftRead \
  -configuration Debug \
  -destination 'platform=iOS Simulator,name=iPhone 17 Pro' build
```

## 未签名 IPA

仓库内置 GitHub Actions 工作流（`.github/workflows/release.yml`）：推送 `v*` 形式的 tag 时，会在 macOS runner 上以 `CODE_SIGNING_ALLOWED=NO` 编译 Release 版本，把 `.app` 打成未签名 `.ipa` 并作为 Release 附件发布；也可以在 Actions 页面手动触发，仅下载构建产物。

```bash
git tag v1.1.9
git push origin v1.1.9
```

产物名为 `Lereader-1.1.9-unsigned.ipa`，**未签名，不能直接安装**，需要自行用 AltStore / Sideloadly / TrollStore 等工具重签后安装，或使用自己的开发者证书签名。

## 版本

当前版本 **1.1.9**（`MARKETING_VERSION = 1.1.9`，`CURRENT_PROJECT_VERSION = 21`）。

v1.1.9：

- 完善阅读 3.0 发现页兼容：支持脚本分类、宽松 JSON、`select` / `toggle` / `text` 控件与按钮动作，修复爱丽丝书屋等书源没有可用分类的问题
- 完善详情与正文兼容：支持 `init` / `@put` 流水线、JSON 字段规则和语义化页面兜底，修复 69 书吧、起点中文网、楠楠漫画、星星小说网、八零小说等书源的获取、目录与图片显示问题
- 修复在线书入架后封面丢失、简介不完整或变成首页的问题，并统一清理简介中的 `<br>`、`/n`、`&lrm;` 与零宽方向符

v1.1.8：

- 新增书源网站验证辅助浏览器：支持 Cloudflare 页面加载、跨域跳转、持久化会话、状态诊断与 Cookie 同步，验证后可自动返回并重试章节
- 完善阅读 3.0 书源兼容层：兼容请求规格与无 `$` JSONPath，修复章节正文提取、变量读写和失败状态识别
- 修复七猫小说发现页频道 / 筛选按钮被误当成分类请求的问题，并改善内置浏览器与书源网络稳定性

v1.1.7：

- 新增书源权重与健康调度：识别 Legado 原生 `weight`，支持自定义权重覆盖，按功能维度记录健康度、冷却与恢复，书源管理页支持排序、查看与重置
- 新增封面更换：详情页点击封面按精确书名从已启用小说书源搜索，本地与在线书籍均支持，自定义封面独立保存并可恢复原始封面
- 修复书架书籍详情页串页，以及书源网络请求中的请求头、Cookie、重定向、编码、重试与 WebContext 稳定性问题

v1.1.6：

- 完善阅读 3.0 书源通用兼容层：请求对象完整保留 `bodyJs` / `js` / `type` / `retry` / `webView` / `webJs`
- 支持 `book.putVariable` / `book.getVariable` 书籍级变量，按「书源 + 书籍」隔离，删除书源时一并清理
- 选择器补齐 `@CSS:` 大小写、复合选择器、属性正则与结构伪类，新增 `@textNodes` / `@html` / `@all` 输出
- 修复 `@textNodes` 正文被压成一段、JS 内 `##` 被误当正则后缀、目录与搜索多链接取错等问题
- 补齐编码识别、表单体编码、请求头合并与瞬时故障重试

v1.1.5：

- 修复横屏阅读时顶部页眉被屏幕圆角裁切、只显示下半截的问题；页眉页脚同时避开横屏左右安全区
- 修复横屏翻页偶尔丢失页尾文字的问题，分页范围完整覆盖正文，旋转后按真实排版尺寸重新分页并保持原阅读位置
- 漫画图片移除双击放大，改为双指捏合临时缩放，松开双指平滑还原，不影响纵向滚动与工具栏点击

v1.1.4：

- 书籍详情页新增「查看全部目录」，完整复用阅读器目录的搜索、排序与当前章节定位，可从任意章节直接开始阅读
- 远程小说、远程漫画与本地 TXT / EPUB 的目录跳章分别走原有阅读链路，章节身份按稳定 ID 匹配
- 详情页顶部改为左侧封面、右侧书籍信息；去掉封面模糊背景，在线 / 本地状态移到作者右侧
- 书籍类型只保留「小说 / 漫画」，自动识别结果直接作为选中位置，不再显示单独的自动选项
- 简介完整展示并移到封面与类型下方：默认三行，超出在末尾展开 / 收起；书架详情会按详情页规则补全简介
- 修复详情页首章 / 最新章识别、同名章节误匹配，以及本地书与在线书详情互相串状态的问题

v1.1.3：

- 书架下拉刷新：一次检查所有远程小说与漫画的目录更新，只刷目录不下载正文；单本失败不影响其他书，失败如实报出
- 目录刷新保护阅读进度：当前章节与章内位置不变，无法定位时保留原进度只更新目录基线
- 修复漫画纵向阅读的图片间隙，图片连续贴合成长页
- 修复章末多余留白与图片加载前后的布局跳动
- 详情页「显示为」改为「书籍类型」

v1.1.2：

- 小说源 / 漫画源通用识别：`bookSourceType` 写成 0 的漫画源不再被当成小说，「声明优先、强漫画证据可推翻」；识别结果单独存放，无迁移风险
- 详情页「显示为」兜底：书源级手动指定小说 / 漫画，切换后同步书架已有书籍
- 漫画自动续话：条漫滚到底自动进下一话，单页模式加哨兵页
- 漫画图片预缓存：章内与章末各预取 N 张（默认 2），高级设置可调
- 缓存管理重构：漫画图片缓存纳入统计与清理，建立过期策略（漫画 30 天 / 章节 7 天）与容量上限，自动清理在启动与回前台触发
- 修复：清理 Web 缓存会删掉书源登录 Cookie；类型识别挂在渲染路径导致切页卡顿（4.2 秒 → 23 毫秒）

v1.1.1：

- 漫画书源：`bookSourceType = 2` 的搜索、详情、目录、图片正文与漫画阅读器（左右翻页 / 上下滚动、图片预览、封面展开设置面板）
- `@webjs:` 网页上下文：WKWebView 池化、页面 `java.*` 垫片、`java.ajax` 同步回放、Cookie 只在书源主域内同步，小说与漫画共用
- 通用目录分页：地址 / 模板 / JS / POST 分页，跨页去重保序、倒序目录、空页终止与取消
- 规则引擎补齐：`{{...}}` 内联模板、逐项 `@js` 的 result 语义、CSS `:not()` 与 `~`
- 搜索页重构：搜索历史、固定顶部搜索框、半屏搜索设置（全部书源 / 置顶站点类型 / 精确搜索）
- 书源管理「已启用」按真实状态统计；发现页只列真正配置了 `exploreUrl` 的书源

v1.1.0：

- 书源正文链路修复：整站 429、卷标题被当成章节、提示文案被当成正文、旧失败缓存挡住重试、发现页封面溢出

主要更新（v1.0.2 → v1.1.0）：

- 在线书源：书源导入与搜索、换源阅读、章节预缓存与排版预热
- 高级设置：搜索 / 目录 / 正文并发与超时、章节预缓存策略
- 仿真翻页（`UIPageViewController.pageCurl`）与全屏九宫格点击翻页区域
- 阅读页目录按正文缓存状态灰显
- 替换净化性能优化与缓存管理增强

## 说明

- 本项目仅用于个人阅读与学习，请阅读你有权访问的书籍内容。
- 书籍、阅读记录与设置全部保存在本机，卸载 App 会一并删除。
