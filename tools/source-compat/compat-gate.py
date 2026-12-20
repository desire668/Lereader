#!/usr/bin/env python3
"""M25 compatibility quality gate.

The repository already has three executable offline suites. This script does not
reimplement them. It runs them, preserves their raw output, produces a stable
JSON/Markdown report, and compares the current failure set with a committed
baseline so old failures cannot hide new regressions.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import re
import subprocess
import sys
import time
from dataclasses import dataclass
from pathlib import Path
from typing import Any, Iterable


ROOT = Path(__file__).resolve().parents[2]
REPORT_SCHEMA = 1

SUITES = (
    {
        "id": "offline-unit",
        "name": "Offline Unit",
        "command": ("bash", "tools/source-compat/test.sh"),
        "modules": [
            "SourceDeclaration",
            "RuntimeInference",
            "ExecutionContext",
            "CSS",
            "XPath",
            "JSONPath",
            "Request",
            "WebContext (controllable)",
            "Remote books",
            "Comic",
        ],
    },
    {
        "id": "offline-fixtures",
        "name": "Offline Fixtures",
        "command": ("bash", "tools/source-compat/fixtures-test.sh"),
        "modules": ["All Fixtures"],
    },
    {
        "id": "network-mock",
        "name": "Local Mock HTTP",
        "command": ("bash", "tools/source-compat/network-test.sh"),
        "modules": ["Request", "Cookie isolation"],
    },
)

REQUIRED_COVERAGE = {
    "SourceDeclaration": ("offline-unit", "书源声明 / 运行时推断 / 执行上下文分层"),
    "RuntimeInference": ("offline-fixtures", "Runtime Inference Tests"),
    "ExecutionContext": ("offline-fixtures", "Request Execution Stability Tests"),
    "CSS": ("offline-unit", "M23 CSS 选择器与提取"),
    "XPath": ("offline-unit", "XPath"),
    "JSONPath": ("offline-unit", "JSONPath"),
    "Request": ("offline-unit", "M23 请求描述与网络工具"),
    "WebContext": ("offline-fixtures", "WebContext Tests"),
    "Remote books": ("offline-unit", "远程书籍适配（M14）"),
    "Comic": ("offline-unit", "通用漫画兼容层（M18）"),
}

DATA_GUARDS = (
    "tools/source-compat/fixtures/source-1174.json",
    "tools/source-compat/fixtures/source-8357.json",
    "tools/source-compat/fixtures/source-regression-suite.json",
    "tools/source-compat/fixtures/json-novel-samples.json",
)

UNIT_SECTION = re.compile(r"^\s{0,8}(?:——\s*)?(.+?)(?:\s*——)?\s*$")
UNIT_FAILURE = re.compile(r"^\s*✗\s+(.+?)\s*$")
UNIT_EXPECTED = re.compile(r"^\s*期望(?:包含)?:\s*(.*)$")
UNIT_ACTUAL = re.compile(r"^\s*实际:\s*(.*)$")
UNIT_SUMMARY = re.compile(r"结果：(\d+) 通过，(\d+) 失败")
NETWORK_FAILURE = re.compile(r"^FAIL (.+?): expected=(.*?) actual=(.*)$")
NETWORK_SUMMARY = re.compile(r"结果：(\d+) 通过，(\d+) 失败")
FIXTURE_ASSERTIONS = re.compile(
    r"assertions_total=(\d+) assertions_passed=(\d+) assertions_failed=(\d+)"
)
FIXTURE_SAMPLES = re.compile(
    r"samples_total=(\d+) samples_passed=(\d+) samples_failed=(\d+)"
)
FIXTURE_GROUP = re.compile(
    r'group="([^"]+)" samples_total=(\d+) samples_passed=(\d+) assertions_total=(\d+)'
)
FIXTURE_FAILURE = re.compile(
    r'^FAIL sample="([^"]+)" group="([^"]+)" stage="([^"]+)" '
    r'assertion="([^"]+)" expected="(.*)" actual="(.*)"$'
)


@dataclass(frozen=True)
class Failure:
    suite: str
    module: str
    name: str
    expected: str
    actual: str

    @property
    def key(self) -> str:
        return "\x1f".join((self.suite, self.module, self.name))

    def as_dict(self) -> dict[str, str]:
        return {
            "key": self.key,
            "suite": self.suite,
            "module": self.module,
            "name": self.name,
            "expected": self.expected,
            "actual": self.actual,
        }


@dataclass
class SuiteResult:
    suite_id: str
    name: str
    command: list[str]
    returncode: int
    duration_seconds: float
    passed: int = 0
    failed: int = 0
    total: int = 0
    samples_total: int | None = None
    samples_passed: int | None = None
    samples_failed: int | None = None
    groups: list[dict[str, Any]] | None = None
    failures: list[Failure] | None = None
    output: str = ""
    parse_error: str | None = None

    def as_dict(self) -> dict[str, Any]:
        data: dict[str, Any] = {
            "id": self.suite_id,
            "name": self.name,
            "command": self.command,
            "returncode": self.returncode,
            "duration_seconds": round(self.duration_seconds, 3),
            "passed": self.passed,
            "failed": self.failed,
            "total": self.total,
            "parse_error": self.parse_error,
        }
        if self.samples_total is not None:
            data["samples"] = {
                "total": self.samples_total,
                "passed": self.samples_passed,
                "failed": self.samples_failed,
            }
        if self.groups is not None:
            data["groups"] = self.groups
        return data


def run_suite(spec: dict[str, Any]) -> SuiteResult:
    started = time.monotonic()
    process = subprocess.run(
        list(spec["command"]),
        cwd=ROOT,
        text=True,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        env={**os.environ, "LC_ALL": "en_US.UTF-8", "LANG": "en_US.UTF-8"},
        check=False,
    )
    duration = time.monotonic() - started
    result = SuiteResult(
        suite_id=spec["id"],
        name=spec["name"],
        command=list(spec["command"]),
        returncode=process.returncode,
        duration_seconds=duration,
        output=process.stdout,
    )
    if spec["id"] == "offline-fixtures":
        parse_fixtures(result)
    elif spec["id"] == "network-mock":
        parse_network(result)
    else:
        parse_units(result)
    if result.returncode != 0 and result.failed == 0 and result.parse_error is None:
        result.parse_error = (
            f"suite exited {result.returncode} without a parseable failure; "
            "this is treated as an infrastructure or crash failure"
        )
    return result


def parse_units(result: SuiteResult) -> None:
    section = "unclassified"
    failures: list[Failure] = []
    current: dict[str, Any] | None = None
    for line in result.output.splitlines():
        match = UNIT_SUMMARY.search(line)
        if match:
            result.passed = int(match.group(1))
            result.failed = int(match.group(2))
            result.total = result.passed + result.failed
            continue
        match = UNIT_FAILURE.match(line)
        if match:
            if current is not None:
                failures.append(to_unit_failure(result.suite_id, current))
            current = {"section": section, "name": match.group(1),
                       "expected": "", "actual": ""}
            continue
        if current is not None:
            match = UNIT_EXPECTED.match(line)
            if match:
                current["expected"] = match.group(1)
                continue
            match = UNIT_ACTUAL.match(line)
            if match:
                current["actual"] = match.group(1)
                continue
            if line.startswith("  ✓") or line.startswith("  ✗"):
                failures.append(to_unit_failure(result.suite_id, current))
                current = None
        if line and not line.startswith((" ", "\t")):
            if any(marker in line for marker in (
                ".swift", "warning:", "note:", "|", "```", "^", "[#", "/var/",
                "结果：", "/", "[", "~",
            )):
                continue
            candidate = line.strip("— ").strip()
            if candidate:
                section = candidate
    if current is not None:
        failures.append(to_unit_failure(result.suite_id, current))
    result.failures = failures
    if result.total == 0:
        result.parse_error = "missing Offline Unit summary"


def to_unit_failure(suite: str, raw: dict[str, Any]) -> Failure:
    return Failure(
        suite=suite,
        module=raw["section"],
        name=raw["name"],
        expected=raw["expected"],
        actual=raw["actual"],
    )


def parse_network(result: SuiteResult) -> None:
    failures: list[Failure] = []
    for line in result.output.splitlines():
        match = NETWORK_SUMMARY.search(line)
        if match:
            result.passed = int(match.group(1))
            result.failed = int(match.group(2))
            result.total = result.passed + result.failed
            continue
        match = NETWORK_FAILURE.match(line)
        if match:
            failures.append(Failure(
                suite=result.suite_id,
                module="Local Mock HTTP",
                name=match.group(1),
                expected=match.group(2),
                actual=match.group(3),
            ))
    result.failures = failures
    if result.total == 0:
        result.parse_error = "missing Local Mock HTTP summary"


def parse_fixtures(result: SuiteResult) -> None:
    failures: list[Failure] = []
    groups: list[dict[str, Any]] = []
    for line in result.output.splitlines():
        match = FIXTURE_ASSERTIONS.search(line)
        if match:
            result.passed = int(match.group(2))
            result.failed = int(match.group(3))
            result.total = int(match.group(1))
            continue
        match = FIXTURE_SAMPLES.search(line)
        if match:
            result.samples_total = int(match.group(1))
            result.samples_passed = int(match.group(2))
            result.samples_failed = int(match.group(3))
            continue
        match = FIXTURE_GROUP.search(line)
        if match:
            groups.append({
                "name": match.group(1),
                "samples_total": int(match.group(2)),
                "samples_passed": int(match.group(3)),
                "assertions_total": int(match.group(4)),
            })
            continue
        match = FIXTURE_FAILURE.search(line)
        if match:
            failures.append(Failure(
                suite=result.suite_id,
                module=match.group(2),
                name=f"{match.group(1)} / {match.group(3)} / {match.group(4)}",
                expected=match.group(5),
                actual=match.group(6),
            ))
    result.groups = groups
    result.failures = failures
    if result.total == 0:
        result.parse_error = "missing Fixture assertion summary"
    elif result.samples_total == 0:
        result.parse_error = "fixture suite reported zero samples"


def load_baseline(path: Path) -> dict[str, Any]:
    if not path.exists():
        return {"schema_version": REPORT_SCHEMA, "failures": [], "data_guards": {}}
    data = json.loads(path.read_text(encoding="utf-8"))
    if data.get("schema_version") != REPORT_SCHEMA:
        raise ValueError(
            f"unsupported baseline schema {data.get('schema_version')}; "
            f"expected {REPORT_SCHEMA}"
        )
    return data


def sha256(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as handle:
        for chunk in iter(lambda: handle.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def data_guards() -> dict[str, str]:
    guards: dict[str, str] = {}
    for relative in DATA_GUARDS:
        path = ROOT / relative
        if not path.exists():
            raise FileNotFoundError(f"required data guard is missing: {relative}")
        guards[relative] = sha256(path)
    return guards


def check_coverage(results: Iterable[SuiteResult]) -> list[str]:
    outputs = {result.suite_id: result.output for result in results}
    missing = []
    for module, (suite_id, marker) in REQUIRED_COVERAGE.items():
        if marker not in outputs.get(suite_id, ""):
            missing.append(module)
    return missing


def compare(baseline: dict[str, Any],
            current: Iterable[Failure]) -> tuple[list[Failure], list[Failure]]:
    old = {entry["key"] for entry in baseline.get("failures", [])}
    now = list(current)
    current_keys = {failure.key for failure in now}
    new = [failure for failure in now if failure.key not in old]
    resolved = [entry for entry in baseline.get("failures", [])
                if entry["key"] not in current_keys]
    resolved_failures = [
        Failure(
            suite=entry["suite"],
            module=entry["module"],
            name=entry["name"],
            expected=entry.get("expected", ""),
            actual=entry.get("actual", ""),
        )
        for entry in resolved
    ]
    return new, resolved_failures


def markdown_report(report: dict[str, Any]) -> str:
    totals = report["totals"]
    lines = [
        "# Compatibility Quality Gate",
        "",
        f"- Commit: `{report['commit']}`",
        f"- Result: **{'PASS' if report['passed'] else 'FAIL'}**",
        f"- Tests: {totals['total']} total, {totals['passed']} passed, {totals['failed']} failed",
        f"- New failures: {totals['new_failures']}",
        f"- Resolved failures: {totals['resolved_failures']}",
        f"- Baseline failures: {totals['baseline_failures']}",
        "",
        "## Suites",
        "",
        "| Suite | Total | Passed | Failed | Duration |",
        "| --- | ---: | ---: | ---: | ---: |",
    ]
    for suite in report["suites"]:
        lines.append(
            f"| {suite['name']} | {suite['total']} | {suite['passed']} | "
            f"{suite['failed']} | {suite['duration_seconds']:.2f}s |"
        )
    lines.extend([
        "",
        "## Modules",
        "",
        ", ".join(report["coverage"]["required"]),
        "",
    ])
    if report["coverage"]["missing"]:
        lines.append("Missing coverage markers: " + ", ".join(report["coverage"]["missing"]))
        lines.append("")
    if report["new_failures"]:
        lines.extend(["## New Failures", ""])
        for failure in report["new_failures"]:
            lines.append(
                f"- `{failure['module']}` / {failure['name']}: "
                f"expected `{failure['expected']}`, actual `{failure['actual']}`"
            )
        lines.append("")
    if report["resolved_failures"]:
        lines.extend(["## Resolved Failures", ""])
        for failure in report["resolved_failures"]:
            lines.append(f"- `{failure['module']}` / {failure['name']}")
        lines.append("")
    if report["failures"]:
        lines.extend(["## Current Failures", ""])
        for failure in report["failures"]:
            lines.append(
                f"- `{failure['suite']}` / `{failure['module']}` / {failure['name']}: "
                f"expected `{failure['expected']}`, actual `{failure['actual']}`"
            )
        lines.append("")
    if report["errors"]:
        lines.extend(["## Gate Errors", ""])
        lines.extend(f"- {error}" for error in report["errors"])
        lines.append("")
    return "\n".join(lines)


def commit_id() -> str:
    return subprocess.run(
        ["git", "rev-parse", "HEAD"],
        cwd=ROOT, text=True, stdout=subprocess.PIPE, check=True,
    ).stdout.strip()


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--baseline",
                        default="tools/source-compat/ci/baseline.json")
    parser.add_argument("--report-dir", default="artifacts/compat-ci")
    parser.add_argument("--write-baseline", action="store_true")
    parser.add_argument("--skip-xcode-build", action="store_true")
    args = parser.parse_args()

    report_dir = ROOT / args.report_dir
    report_dir.mkdir(parents=True, exist_ok=True)
    baseline_path = ROOT / args.baseline
    baseline = load_baseline(baseline_path)

    errors: list[str] = []
    results: list[SuiteResult] = []
    try:
        guards = data_guards()
    except Exception as exc:  # noqa: BLE001 - report guard failure as a gate error
        guards = {}
        errors.append(str(exc))
    baseline_guards = baseline.get("data_guards", {})
    for path, digest in guards.items():
        old = baseline_guards.get(path)
        if old and old != digest:
            errors.append(
                f"original source data changed: {path} ({old[:12]} -> {digest[:12]})"
            )

    for spec in SUITES:
        print(f"::group::{spec['name']}", flush=True)
        result = run_suite(spec)
        results.append(result)
        print(result.output, flush=True)
        print(f"::endgroup::", flush=True)
        raw_path = report_dir / f"{spec['id']}.log"
        raw_path.write_text(result.output, encoding="utf-8")
        if result.parse_error:
            errors.append(f"{spec['name']}: {result.parse_error}")
        if result.returncode != 0 and result.failed == 0:
            errors.append(
                f"{spec['name']}: process failed without an assertion failure "
                f"(exit {result.returncode})"
            )

    if not args.skip_xcode_build:
        print("::group::Debug Simulator Build", flush=True)
        build = subprocess.run(
            [
                "xcodebuild", "-project", "SwiftRead.xcodeproj",
                "-scheme", "SwiftRead", "-destination",
                "generic/platform=iOS Simulator",
                "OTHER_SWIFT_FLAGS=-disable-sandbox", "build",
            ],
            cwd=ROOT, text=True, stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT, check=False,
        )
        (report_dir / "debug-build.log").write_text(build.stdout, encoding="utf-8")
        print(build.stdout, flush=True)
        print("::endgroup::", flush=True)
        if build.returncode != 0:
            errors.append(f"Debug simulator build failed (exit {build.returncode})")

    failures = [failure for result in results for failure in (result.failures or [])]
    new_failures, resolved_failures = compare(baseline, failures)
    missing_coverage = check_coverage(results)

    totals = {
        "total": sum(result.total for result in results),
        "passed": sum(result.passed for result in results),
        "failed": len(failures),
        "baseline_failures": len(baseline.get("failures", [])),
        "new_failures": len(new_failures),
        "resolved_failures": len(resolved_failures),
    }
    passed = (
        not errors
        and not new_failures
        and not missing_coverage
        and all(result.returncode == 0 for result in results)
    )
    report: dict[str, Any] = {
        "schema_version": REPORT_SCHEMA,
        "commit": commit_id(),
        "generated_at": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
        "passed": passed,
        "totals": totals,
        "coverage": {
            "required": list(REQUIRED_COVERAGE),
            "missing": missing_coverage,
        },
        "data_guards": guards,
        "suites": [result.as_dict() for result in results],
        "failures": [failure.as_dict() for failure in failures],
        "new_failures": [failure.as_dict() for failure in new_failures],
        "resolved_failures": [failure.as_dict() for failure in resolved_failures],
        "errors": errors,
    }
    report_path = report_dir / "report.json"
    report_path.write_text(
        json.dumps(report, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
    markdown_path = report_dir / "report.md"
    markdown_path.write_text(markdown_report(report), encoding="utf-8")

    if args.write_baseline:
        baseline_path.parent.mkdir(parents=True, exist_ok=True)
        baseline_data = {
            "schema_version": REPORT_SCHEMA,
            "description": (
                "Known compatibility failures. New failures always fail the gate; "
                "remove entries only when the corresponding test is fixed."
            ),
            "failures": report["failures"],
            "data_guards": guards,
        }
        baseline_path.write_text(
            json.dumps(baseline_data, ensure_ascii=False, indent=2) + "\n",
            encoding="utf-8")

    print(markdown_report(report), flush=True)
    return 0 if passed else 1


if __name__ == "__main__":
    sys.exit(main())
