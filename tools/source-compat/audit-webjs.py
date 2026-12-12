#!/usr/bin/env python3
"""审计书源里 @webjs: 规则的分布（只读，不联网）。

用途：
- 导入一批书源前，先看清「哪些位置用了网页上下文规则」，避免上线后才发现
  某条书源的目录 / 搜索地址依赖页面上下文；
- 与 App 内的 `WebContextRuleSurvey` 保持同一套位置划分。

用法：
  python3 tools/source-compat/audit-webjs.py                     # 审计 fixtures 目录
  python3 tools/source-compat/audit-webjs.py path/to/*.json ...  # 审计指定文件

输出：每个书源一行（仅列命中的位置），最后给出位置分布统计。
"""

import json
import os
import sys

# 与 Swift 侧 WebContextRuleSlot 对齐
SLOTS = [
    ("searchURL", "搜索地址", True),
    ("exploreURL", "发现地址", False),
    ("tocURL", "目录地址", True),
    ("chapterList", "目录列表", False),
    ("nextTocURL", "目录翻页", False),
    ("content", "正文", True),
    ("nextContentURL", "正文翻页", False),
    ("bookInfoField", "详情字段", True),
]
DETAIL_FIELDS = ["init", "name", "author", "kind", "intro", "coverUrl", "lastChapter"]


def is_webjs(value):
    if not isinstance(value, str):
        return None
    text = value.strip()
    lower = text.lower()
    if lower.startswith("@webjs:"):
        return "prefixed"
    if lower.startswith("<webjs>"):
        return "block"
    return None


def surveys(source):
    hits = {}

    def inspect(key, value):
        flavor = is_webjs(value)
        if flavor:
            hits.setdefault(key, flavor)

    inspect("searchURL", source.get("searchUrl"))
    inspect("exploreURL", source.get("exploreUrl"))

    info = source.get("ruleBookInfo") or {}
    if isinstance(info, dict):
        inspect("tocURL", info.get("tocUrl"))
        for field in DETAIL_FIELDS:
            inspect("bookInfoField", info.get(field))

    toc = source.get("ruleToc") or {}
    if isinstance(toc, dict):
        inspect("chapterList", toc.get("chapterList"))
        inspect("nextTocURL", toc.get("nextTocUrl"))

    content = source.get("ruleContent") or {}
    if isinstance(content, dict):
        inspect("content", content.get("content"))
        inspect("nextContentURL", content.get("nextContentUrl"))

    return hits


def load_sources(path):
    with open(path, "r", encoding="utf-8") as handle:
        data = json.load(handle)
    if isinstance(data, list):
        return [item for item in data if isinstance(item, dict)]
    if isinstance(data, dict):
        if isinstance(data.get("bookSources"), list):
            return [item for item in data["bookSources"] if isinstance(item, dict)]
        return [data]
    return []


def main(argv):
    targets = argv[1:]
    if not targets:
        base = os.path.join(os.path.dirname(os.path.abspath(__file__)), "fixtures")
        targets = [os.path.join(base, name) for name in sorted(os.listdir(base))
                   if name.endswith(".json")]
    if not targets:
        print("没有可审计的 JSON 文件")
        return 0

    labels = {key: (label, supported) for key, label, supported in SLOTS}
    counter = {}
    total_sources = 0
    flagged = 0

    for path in targets:
        if not os.path.isfile(path):
            print(f"跳过（不是文件）：{path}")
            continue
        try:
            sources = load_sources(path)
        except Exception as error:  # noqa: BLE001 - 审计脚本不因坏文件中断
            print(f"跳过（解析失败）{path}：{error}")
            continue
        if not sources:
            continue
        print(f"\n{os.path.basename(path)}（{len(sources)} 个书源）")
        for source in sources:
            total_sources += 1
            hits = surveys(source)
            if not hits:
                continue
            flagged += 1
            name = source.get("bookSourceName") or "(未命名)"
            url = source.get("bookSourceUrl") or ""
            parts = []
            for key, flavor in hits.items():
                label, supported = labels.get(key, (key, False))
                counter[key] = counter.get(key, 0) + 1
                parts.append(f"{label}{'' if supported else '（未接入）'}[{flavor}]")
            print(f"  - {name} {url}")
            print(f"      {'，'.join(parts)}")

    print("\n位置分布：")
    if not counter:
        print("  未发现 @webjs 规则")
    else:
        for key, label, supported in SLOTS:
            count = counter.get(key, 0)
            if count:
                mark = "" if supported else "（未接入）"
                print(f"  {label}{mark}: {count}")
    print(f"\n合计：{total_sources} 个书源，命中 {flagged} 个")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
