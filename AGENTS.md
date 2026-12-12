# 闲阅（SwiftRead）开发规范

## UI 文案规范（长期有效，所有新页面与改动必须遵守）

1. **默认只显示功能名称和必要控件**：新增功能不加副标题、不加解释性小字、不加按钮说明。
2. 判断原则：**如果没有这行文字，用户仍然能够理解和正确使用该功能，就必须删除。**
3. 不重复描述按钮或开关名称已经表达的含义（如「跟随系统深色模式」下不再写"系统切换深色时自动使用夜间主题"）。
4. 禁止把冗余文案换形式保留：灰色小字、更小字体、括号备注、卡片底部描述、重复 tooltip、占位文本。
5. **允许保留的说明**（仅限以下几类，且尽量精简到一句）：
   - 风险 / 数据安全提示（如"清理范围仅包含可再生成的缓存…书籍原文件不会被删除"）
   - 权限申请说明、隐私说明
   - 有实际意义的错误信息与操作失败的解决建议
   - 输入框的必要格式提示（如"可用 $1 引用捕获组"）
   - 有歧义的特殊行为说明（如"左右点击都翻到下一页，中间点击显隐菜单"）
   - 非直观的语义界定（如"规则只影响显示，不修改书籍原始文件"）
6. 界面文案删除后同步调整间距与布局，不留空白，不让页面松散；保持现有设计语言，不改配色主题。
7. 修改现有页面时，不得重新引入已清理的冗余备注；发现新冗余顺手清理。

## 其他约定

- 构建：`xcodebuild -project SwiftRead.xcodeproj -scheme SwiftRead -destination 'platform=iOS Simulator,name=iPhone 17 Pro' OTHER_SWIFT_FLAGS='-disable-sandbox'`（`-disable-sandbox` 规避本机 Xcode 26.5 宏插件沙箱问题）。
- 离线单测：`tools/source-compat/test.sh`（1640 项检查）。
- 远程正文链路约定：标题去重只在 `RemoteChapterMapper`（远程层）做；TXT / EPUB 不受影响。
- 发现页范围只由 `BookSourceStore.discoverableSources` 定义：`enabled` + 文本(0)/漫画(2) + `exploreUrl` 非空；
  书源管理页的「可浏览发现」标签与发现页共用 `BookSource.hasExploreEntry`，不要各写一套判定。
- 网页上下文（`@webjs:`）统一走 `WebContextService`（池化 + 页面垫片 + 同步回放），
  小说与漫画共用；`@js:` / `<js>` 仍由 `LegadoJavaScriptEngine` 执行，不要混用。
- `@webjs` 规则分布审计：`python3 tools/source-compat/audit-webjs.py`（只读）。
- 小说/漫画类型判定只走 `BookContentKindDetector` + `BookSourceContentKindStore`：
  优先级为「手动覆盖 → bookSourceType 声明 → 规则特征」。
  **不要再用 `source.type == 2` 判断漫画**（大量漫画源声明为 0）；
  `bookSourceType` 原始值必须原样保留，识别结果单独存在
  `BookSourceContentKind.json`，不改书源 JSON。
  漫画链路真实验证：`tools/source-compat/kindverify.sh`。
- 类型判定的高频路径（`supportsDiscovery` / `canSearch*` / `SearchSourceKind.kind`）
  必须走 `BookContentKindDetector.detectCached`（进程级 NSLock 缓存，
  指纹含 `type` + rawJSON 首尾采样）。**不要在渲染路径直接调 `detect`**：
  单源 1.2 ms × 200 源，一次切页就是几百毫秒。
  书架按 URL 找书源用 `BookSourceStore.source(url:)`（O(1) 索引），
  不要 `sources.first { ... }` 线性扫。
- 缓存管理统一走 `Services/Cache/`：`CacheKind` 定义「哪些目录算缓存」，
  `CacheScanner` 负责真实扫描/清理（纯文件系统，可离线测），
  `CacheService` 负责内存缓存协调、WebKit 安全清理与自动清理调度。
  **新增缓存目录必须加进 `CacheKind`**，否则用户在缓存页看不到、也清不掉。
- WebKit 清理只删 `DiskCache` / `MemoryCache` / `OfflineWebApplicationCache`，
  **禁止用 `allWebsiteDataTypes()`**：那会连书源登录 Cookie 一起删掉，
  破坏 M18-D 的网页上下文隔离，且用户完全看不出是清缓存导致的。
- 缓存过期按「文件 mtime = 最后访问时间」算：读命中时必须刷新 mtime
  （见 `ComicImageLoader.readDisk` / `BookSourceImageLoader.readDisk`），
  否则 TTL 退化成「按创建时间」，长期追更的书会被误删。
