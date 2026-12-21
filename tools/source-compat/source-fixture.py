#!/usr/bin/env python3
"""单书源 Fixture 生成、比较与快速验证。

职责边界：
- 这里只编排：校验 JSON、调用现有 run.sh、保存脱敏结果、比较阶段状态。
- 实际请求与解析全部由 run.sh 编译的生产 BookSourceService / Rule Resolver /
  ComicContentService 完成，不另写简化解析器。
"""

from __future__ import annotations

import argparse
import json
import os
import re
import subprocess
import sys
import tempfile
import time
from contextlib import contextmanager
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any, Iterator


ROOT = Path(__file__).resolve().parents[2]
DEFAULT_STORE = ROOT / "tools/source-compat/fixtures/sources"
REPORT_SCHEMA = 1
PRIVACY = "仅保存脱敏地址与解析结果；不保存 Cookie、Token、请求头原文或正文全文"

STAGES = (
    "json",
    "categories",
    "books",
    "search",
    "searchPagination",
    "detail",
    "toc",
    "tocPagination",
    "content",
    "contentPagination",
    "webContext",
    "comic",
)

STAGE_TITLES = {
    "json": "书源 JSON",
    "categories": "分类",
    "books": "列表",
    "search": "搜索",
    "searchPagination": "搜索分页",
    "detail": "详情",
    "toc": "目录",
    "tocPagination": "目录分页",
    "content": "正文",
    "contentPagination": "正文分页",
    "webContext": "WebContext",
    "comic": "漫画图片",
}

IMPACT_RULES = {
    "LegadoCompat.swift": {"json", "books", "search", "detail", "toc", "content"},
    "XPathEngine.swift": {"books", "search", "detail", "toc", "content"},
    "JsoupBridge.swift": {"books", "search", "detail", "toc", "content"},
    "HTMLEngine.swift": {"books", "search", "detail", "toc", "content", "comic"},
    "LegadoRuleEngine.swift": set(STAGES) - {"json", "webContext"},
    "LegadoJavaScriptEngine.swift": {"search", "detail", "toc", "content", "comic"},
    "LegadoJavaRuntime.swift": {"search", "detail", "toc", "content", "comic"},
    "BookSourceNetwork.swift": {"books", "search", "detail", "toc", "content", "comic"},
    "BookSourceNetworkSupport.swift": {"books", "search", "detail", "toc", "content"},
    "BookSourceService.swift": set(STAGES) - {"json", "webContext"},
    "BookSourceParser.swift": {"json"},
    "BookSourceImporter.swift": {"json"},
    "RuntimeInference.swift": {"detail", "toc", "content"},
    "RuntimeInferenceEngine.swift": {"detail", "toc", "content"},
    "ExecutionContext.swift": {"search", "detail", "toc", "content"},
    "TocPagination.swift": {"toc", "tocPagination"},
    "ComicImageListExtractor.swift": {"comic"},
    "ComicContentService.swift": {"comic"},
    "WebContextService.swift": {"webContext"},
    "WebContextSession.swift": {"webContext"},
    "WebContextPool.swift": {"webContext"},
    "WebContextRule.swift": {"webContext", "search", "toc", "content"},
}


@dataclass
class StageDiff:
    stage: str
    before: str
    after: str

    def as_dict(self) -> dict[str, str]:
        return {"stage": self.stage, "before": self.before, "after": self.after}


@dataclass
class Comparison:
    source: str
    result: str
    new_failures: list[StageDiff] = field(default_factory=list)
    recovered: list[StageDiff] = field(default_factory=list)
    changed: list[StageDiff] = field(default_factory=list)
    reason: str = ""
    fixture: str = ""

    def as_dict(self) -> dict[str, Any]:
        return {
            "source": self.source,
            "result": self.result,
            "reason": self.reason,
            "fixture": self.fixture,
            "new_failures": [item.as_dict() for item in self.new_failures],
            "recovered": [item.as_dict() for item in self.recovered],
            "changed": [item.as_dict() for item in self.changed],
        }


def slug(text: str) -> str:
    cleaned = re.sub(r"[^a-zA-Z0-9._-]+", "-", text.strip().lower())
    return cleaned.strip("-")[:80] or "source"


def load_json(path: Path) -> Any:
    with path.open(encoding="utf-8") as handle:
        return json.load(handle)


def dump_json(path: Path, value: Any) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    with path.open("w", encoding="utf-8") as handle:
        json.dump(value, handle, ensure_ascii=False, indent=2, sort_keys=True)
        handle.write("\n")


def validate_source(path: Path) -> tuple[int, list[str]]:
    """结构校验；不替代生产 BookSourceParser，只提前给出可读错误。"""
    try:
        data = load_json(path)
    except json.JSONDecodeError as exc:
        return 0, [f"JSON 无效：{exc}"]
    except OSError as exc:
        return 0, [f"无法读取：{exc}"]

    items: list[Any]
    if isinstance(data, list):
        items = data
    elif isinstance(data, dict):
        items = [data]
    else:
        return 0, ["根节点必须是书源对象或书源数组"]

    errors: list[str] = []
    for index, item in enumerate(items):
        prefix = f"#{index + 1}"
        if not isinstance(item, dict):
            errors.append(f"{prefix} 不是 JSON 对象")
            continue
        if not str(item.get("bookSourceName") or "").strip():
            errors.append(f"{prefix} 缺少 bookSourceName")
        if not str(item.get("bookSourceUrl") or "").strip():
            errors.append(f"{prefix} 缺少 bookSourceUrl")
        rules = [
            key for key in ("ruleExplore", "ruleSearch", "ruleBookInfo", "ruleToc", "ruleContent")
            if isinstance(item.get(key), dict) and item[key]
        ]
        if not rules:
            errors.append(f"{prefix} 没有任何规则组")
    return len(items), errors


def harness_environment(store: Path) -> dict[str, str]:
    env = os.environ.copy()
    env["SOURCE_FIXTURE_DIR"] = str(store)
    env["LC_ALL"] = "en_US.UTF-8"
    env["LANG"] = "en_US.UTF-8"
    return env


def run_harness(source_file: Path, filter_text: str, store: Path,
                report_path: Path) -> int:
    command = ["bash", str(ROOT / "tools/source-compat/run.sh"),
               str(source_file), str(report_path), filter_text]
    return subprocess.run(command, cwd=ROOT, env=harness_environment(store),
                          check=False).returncode


def local_mock_base(source_file: Path) -> str:
    try:
        data = load_json(source_file)
    except (json.JSONDecodeError, OSError):
        return ""
    items = data if isinstance(data, list) else [data]
    for item in items:
        if isinstance(item, dict):
            url = str(item.get("bookSourceUrl") or "")
            if url.startswith("http://127.0.0.1:0"):
                return "http://127.0.0.1:0"
    return ""


def start_mock_server() -> tuple[subprocess.Popen[Any], str]:
    with tempfile.NamedTemporaryFile(prefix="source-fixture-port-", delete=False) as handle:
        port_file = Path(handle.name)
    process = subprocess.Popen(
        [sys.executable, str(ROOT / "tools/source-compat/m21-mock-server.py"),
         str(port_file)],
        cwd=ROOT,
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL)
    for _ in range(100):
        if port_file.exists() and port_file.stat().st_size:
            return process, f"http://127.0.0.1:{port_file.read_text().strip()}"
        if process.poll() is not None:
            break
        time.sleep(0.05)
    process.terminate()
    raise RuntimeError("本地 Mock 服务未启动")


def rewrite_local_base(source_file: Path, target: Path, base: str) -> Path:
    data = load_json(source_file)
    text = json.dumps(data, ensure_ascii=False, indent=2)
    target.write_text(text.replace("http://127.0.0.1:0", base), encoding="utf-8")
    return target


@contextmanager
def mock_input(source_file: Path, workdir: Path) -> Iterator[Path]:
    """含本地占位地址的书源改写为真实 Mock 端口，其余原样使用。

    书源本身始终使用 `http://127.0.0.1:0` 占位提交到 Git，端口在运行时替换，
    这样 Fixture 键与声明指纹都不会因为端口变化而漂移。
    """
    if not local_mock_base(source_file):
        yield source_file
        return
    process, base = start_mock_server()
    try:
        yield rewrite_local_base(source_file, workdir / "source.local.json", base)
    finally:
        process.terminate()
        try:
            process.wait(timeout=5)
        except subprocess.TimeoutExpired:
            process.kill()


def stage_map(report: dict[str, Any]) -> dict[str, dict[str, Any]]:
    return {stage["key"]: stage for stage in report.get("stages", [])}


def fixture_path(store: Path, report: dict[str, Any]) -> Path:
    return store / f"{report.get('sourceKey') or slug(report.get('name', 'source'))}.json"


def compare(before: dict[str, Any], after: dict[str, Any], fixture: Path) -> Comparison:
    old = stage_map(before.get("source", before))
    new = stage_map(after)
    comparison = Comparison(source=after.get("name", ""), result="pass",
                            fixture=str(fixture.relative_to(ROOT)))
    for stage in STAGES:
        old_status = old.get(stage, {}).get("status", "missing")
        new_status = new.get(stage, {}).get("status", "missing")
        if old_status == new_status:
            continue
        diff = StageDiff(stage, old_status, new_status)
        comparison.changed.append(diff)
        if new_status == "fail":
            comparison.new_failures.append(diff)
        if old_status == "fail" and new_status == "pass":
            comparison.recovered.append(diff)
    # 当前失败必须独立统计：基线本身就是失败时状态不变，
    # 只看「变化」会把 `fail → fail` 当成通过，等于把失败藏起来。
    current_failures = [stage for stage in STAGES
                        if new.get(stage, {}).get("status") == "fail"]
    if comparison.new_failures:
        comparison.result = "fail"
        comparison.reason = "出现新的失败阶段"
    elif current_failures:
        comparison.result = "fail"
        names = "、".join(STAGE_TITLES.get(stage, stage) for stage in current_failures)
        comparison.reason = f"沿用基线失败：{names}"
    elif comparison.recovered:
        comparison.reason = "有失败阶段恢复"
    else:
        comparison.reason = "阶段状态无变化"
    return comparison


def parse_impact_files(values: list[str]) -> set[str]:
    stages: set[str] = set()
    for value in values:
        for chunk in re.split(r"[,\s]+", value):
            if not chunk:
                continue
            stages.update(IMPACT_RULES.get(Path(chunk).name, set()))
    return stages


def unknown_impact_files(values: list[str]) -> list[str]:
    """改动文件里没有映射到任何解析阶段的那些。

    这些文件不影响书源链路（UI、数据库等）。调用方要显式跳过 Fixture 选测，
    而不是把「没有影响面」误当成「影响全部」。
    """
    unknown = []
    for value in values:
        for chunk in re.split(r"[,\s]+", value):
            if chunk and not IMPACT_RULES.get(Path(chunk).name):
                unknown.append(chunk)
    return unknown


def git_changed_files(base: str) -> list[str]:
    result = subprocess.run(
        ["git", "diff", "--name-only", base, "--", "SwiftRead", "tools/source-compat"],
        cwd=ROOT, text=True, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
        check=False)
    return [line.strip() for line in result.stdout.splitlines() if line.strip()]


def write_markdown(path: Path, comparisons: list[Comparison], mode: str,
                   elapsed: float, failures: int, skips: int) -> None:
    lines = [
        "# 书源适配快速验证",
        "",
        f"- 模式：`{mode}`",
        f"- 结果：**{'PASS' if failures == 0 else 'FAIL'}**",
        f"- 书源：{len(comparisons)}",
        f"- 失败：{failures}",
        f"- 跳过：{skips}",
        f"- 耗时：{elapsed:.1f}s",
        "",
        "| 书源 | 结果 | 说明 |",
        "| --- | --- | --- |",
    ]
    for item in comparisons:
        lines.append(f"| {item.source} | {item.result} | {item.reason} |")
    changed = [item for item in comparisons if item.changed]
    if changed:
        lines.extend(["", "## 阶段变化", ""])
        for item in changed:
            for diff in item.changed:
                lines.append(
                    f"- `{item.source}` / {STAGE_TITLES.get(diff.stage, diff.stage)}："
                    f"`{diff.before}` → `{diff.after}`")
    new_failures = [item for item in comparisons if item.new_failures]
    if new_failures:
        lines.extend(["", "## 新增失败", ""])
        for item in new_failures:
            for diff in item.new_failures:
                lines.append(
                    f"- `{item.source}` / {STAGE_TITLES.get(diff.stage, diff.stage)}："
                    f"`{diff.before}` → `{diff.after}`")
    recovered = [item for item in comparisons if item.recovered]
    if recovered:
        lines.extend(["", "## 已恢复", ""])
        for item in recovered:
            for diff in item.recovered:
                lines.append(
                    f"- `{item.source}` / {STAGE_TITLES.get(diff.stage, diff.stage)}："
                    f"`{diff.before}` → `{diff.after}`")
    lines.extend([
        "",
        "## 边界",
        "",
        "- 这是「实时基线 + 影响面选测」：Fixture 记录阶段结果与脱敏元数据，",
        "  不是完整响应快照，不能离线回放该站点。",
        "- 通用离线解析回归仍由 M21 `fixtures-test.sh` 承担。",
        "- `skip/environment` 表示 CLI 缺少 WKWebView，需要在模拟器或真机验证。",
    ])
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text("\n".join(lines) + "\n", encoding="utf-8")


def select_sources(store: Path, filters: list[str], impacted: set[str]) -> list[Path]:
    files = sorted(store.glob("*.json"))
    if filters:
        selected = []
        for path in files:
            report = load_json(path)
            source = report.get("source", {})
            haystack = " ".join(str(source.get(key, "")) for key in
                                ("name", "sourceURL", "sourceKey"))
            if any(text.lower() in haystack.lower() for text in filters):
                selected.append(path)
        return selected
    if impacted:
        selected = []
        for path in files:
            report = load_json(path)
            stages = stage_map(report.get("source", {}))
            # Harness 为每个书源都输出全部阶段；只有「真实执行过」的阶段
            # （pass / fail，或 required 的 skip）才算这个书源覆盖了该能力，
            # 否则影响面会退化成「全选」。
            if any(stage in stages and is_exercised(stages[stage]) for stage in impacted):
                selected.append(path)
        return selected
    return files


def is_exercised(stage: dict[str, Any]) -> bool:
    """这个阶段是否真的在该书源上执行过。

    `required: false` + `count: 0` 是「该源没有这项能力」，
    例如漫画源的 `content`、未声明 `@webjs` 的 `webContext`，
    不能因为它状态是 pass / skip 就认为覆盖了该能力。

    例外：`reason == "environment"` 的跳过恰恰证明该源**需要**这项能力
    （例如 `@webjs:` 正文需要 WKWebView），只是 CLI 无法执行，
    这类阶段必须能被影响面命中，否则改了 WebContext 反而漏测。
    """
    status = stage.get("status")
    if status == "skip" and stage.get("reason") == "environment":
        return True
    if status not in ("pass", "fail"):
        return False
    return bool(stage.get("required")) or int(stage.get("count") or 0) > 0


def run_generation(args: argparse.Namespace) -> int:
    source_file = Path(args.source).resolve()
    store = Path(args.store).resolve() if args.store else DEFAULT_STORE
    count, errors = validate_source(source_file)
    if errors:
        for error in errors:
            print(f"✗ {error}")
        print(f"JSON 有效条目：{count}")
        return 1
    if count == 0:
        print("✗ 没有书源")
        return 1

    store.mkdir(parents=True, exist_ok=True)
    started = time.monotonic()
    with tempfile.TemporaryDirectory(prefix="source-fixture-") as tmp:
        with mock_input(source_file, Path(tmp)) as harness_input:
            raw_report = Path(tmp) / "report.json"
            code = run_harness(harness_input, args.filter, store, raw_report)
            if code != 0:
                print(f"✗ Harness 失败（exit {code}）")
                return code
            reports = load_json(raw_report) if raw_report.exists() else []
    if not isinstance(reports, list) or not reports:
        print("✗ Harness 没有产出报告")
        return 1

    print(f"JSON 条目：{count}")
    for report in reports:
        stages = stage_map(report)
        failed = [key for key in STAGES if stages.get(key, {}).get("status") == "fail"]
        skipped = [key for key in STAGES if stages.get(key, {}).get("status") == "skip"]
        status = "PASS" if not failed else "FAIL"
        print(f"{status} {report.get('name')} → {fixture_path(store, report)}")
        print(f"  失败：{', '.join(failed) or '无'}")
        print(f"  跳过：{', '.join(skipped) or '无'}")
    print(f"耗时：{time.monotonic() - started:.1f}s")
    return 0


def run_full_regression() -> int:
    """全量回归：复用既有离线套件，不另写一套测试。"""
    commands = [
        ("M21 Fixtures 全量回归", ["bash", "tools/source-compat/fixtures-test.sh"]),
        ("离线单测", ["bash", "tools/source-compat/test.sh"]),
    ]
    failures = 0
    for title, command in commands:
        print(f"\n▶ {title}：{' '.join(command)}")
        result = subprocess.run(command, cwd=ROOT, check=False)
        if result.returncode != 0:
            failures += 1
            print(f"✗ {title} 失败（exit {result.returncode}）")
        else:
            print(f"✓ {title} 通过")
    return failures


def run_verify(args: argparse.Namespace) -> int:
    store = Path(args.store).resolve() if args.store else DEFAULT_STORE
    if not store.exists():
        print(f"✗ Fixture 目录不存在：{store}")
        return 1

    changed = args.changed
    if not changed and args.base:
        changed = git_changed_files(args.base)
        print(f"影响面：git diff --name-only {args.base} → {len(changed)} 个文件")
        for name in changed:
            print(f"  · {name}")
    impacted = parse_impact_files(changed)
    if changed and not impacted:
        print("改动文件都不在解析链路影响面内，跳过 Fixture 选测：")
        for name in unknown_impact_files(changed):
            print(f"  · {name}")
        if args.full:
            return 0 if run_full_regression() == 0 else 1
        print("如需全量回归，加 --full。")
        return 0
    selected = select_sources(store, args.source, impacted)
    if not selected:
        if impacted:
            print("没有 Fixture 覆盖受影响的阶段："
                  + "、".join(STAGE_TITLES.get(stage, stage) for stage in sorted(impacted)))
            print("这说明现有样本源都没有该能力，需要补一个覆盖该阶段的样本源。")
            return 1
        print("✗ 没有匹配的 Fixture；先运行 --generate")
        return 1

    # 每个 Fixture 对应的原始书源从 source URL 或显式文件读取；离线回放不支持
    # 真实站点请求，因此这里只支持已有 `--input` 的实时复验。
    if not args.input:
        print("实时复验需要 --input <书源 JSON>；Fixture 本身用于保存基线与影响面索引。")
        print(f"已选择 {len(selected)} 个 Fixture：")
        for path in selected:
            report = load_json(path).get("source", {})
            print(f"  · {report.get('name')} ({report.get('sourceKey')})")
        return 0

    input_path = Path(args.input).resolve()
    count, errors = validate_source(input_path)
    if errors:
        for error in errors:
            print(f"✗ {error}")
        return 1

    started = time.monotonic()
    comparisons: list[Comparison] = []
    with tempfile.TemporaryDirectory(prefix="source-verify-") as tmp:
        with mock_input(input_path, Path(tmp)) as harness_input:
            raw_report = Path(tmp) / "report.json"
            code = run_harness(harness_input, args.filter, store, raw_report)
            if code != 0:
                print(f"✗ Harness 失败（exit {code}）")
                return code
            reports = load_json(raw_report) if raw_report.exists() else []
    for report in reports if isinstance(reports, list) else []:
        path = fixture_path(store, report)
        if not path.exists():
            print(f"· 新书源，无历史基线：{report.get('name')}")
            continue
        before = load_json(path)
        comparison = compare(before, report, path)
        comparisons.append(comparison)
        if args.update:
            fixture = {
                "schemaVersion": REPORT_SCHEMA,
                "kind": "source-compat-fixture",
                "privacy": PRIVACY,
                "source": report,
                "summary": summary_of(report),
            }
            dump_json(path, fixture)

    failures = sum(1 for item in comparisons if item.result == "fail")
    new_failures = sum(len(item.new_failures) for item in comparisons)
    skips = sum(
        1 for path in selected
        for stage in stage_map(load_json(path).get("source", {})).values()
        if stage.get("status") == "skip")
    elapsed = time.monotonic() - started
    report_dir = Path(args.report_dir).resolve() if args.report_dir else ROOT / "artifacts/source-fixture"
    dump_json(report_dir / "report.json", {
        "schemaVersion": REPORT_SCHEMA,
        "mode": "incremental",
        "elapsedSeconds": round(elapsed, 2),
        "failures": failures,
        "newFailures": new_failures,
        "sources": [item.as_dict() for item in comparisons],
    })
    write_markdown(report_dir / "report.md", comparisons, "incremental",
                   elapsed, failures, skips)
    print(f"结果：{len(comparisons)} 个书源，{failures} 个失败（其中新增 {new_failures} 个阶段）")
    print(f"报告：{report_dir / 'report.md'}")
    if failures:
        return 1
    if args.full:
        full_failures = run_full_regression()
        if full_failures:
            print(f"全量回归：{full_failures} 个套件失败")
            return 1
        print("全量回归：全部通过")
    return 0


def summary_of(report: dict[str, Any]) -> dict[str, int]:
    stages = report.get("stages", [])
    return {
        "pass": sum(1 for stage in stages if stage.get("status") == "pass"),
        "fail": sum(1 for stage in stages if stage.get("status") == "fail"),
        "skip": sum(1 for stage in stages if stage.get("status") == "skip"),
    }


def main() -> int:
    parser = argparse.ArgumentParser(description="单书源 Fixture 快速验证")
    sub = parser.add_subparsers(dest="command", required=True)

    generate = sub.add_parser("generate", help="生成/更新单书源 Fixture")
    generate.add_argument("--source", required=True, help="书源 JSON 文件")
    generate.add_argument("--filter", default="", help="只跑名称/地址匹配的书源")
    generate.add_argument("--store", default=str(DEFAULT_STORE))

    verify = sub.add_parser("verify", help="比较当前结果与 Fixture")
    verify.add_argument("--input", help="当前书源 JSON；不传只列出影响面")
    verify.add_argument("--source", action="append", default=[], help="按名称/地址筛选 Fixture")
    verify.add_argument("--changed", nargs="*", default=[], help="改动文件，用于推导影响阶段")
    verify.add_argument("--base", default="", help="Git 基线；未传 --changed 时自动取改动文件")
    verify.add_argument("--full", action="store_true",
                        help="受影响 Fixture 通过后再跑全量离线回归")
    verify.add_argument("--filter", default="", help="传给 Harness 的书源过滤")
    verify.add_argument("--store", default=str(DEFAULT_STORE))
    verify.add_argument("--update", action="store_true", help="确认后更新 Fixture")
    verify.add_argument("--report-dir", default="")

    args = parser.parse_args()
    if args.command == "generate":
        return run_generation(args)
    return run_verify(args)


if __name__ == "__main__":
    sys.exit(main())
