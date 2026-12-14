#!/bin/bash
# 分页完整性测试：编译真实的 Paginator + 真实 UITextView 渲染，在模拟器里跑。
#
# 为什么单独一个脚本：UIKit 排版必须在模拟器运行，不能并入纯 Foundation 的
# `test.sh`。覆盖竖屏 / 横屏 / 小屏 / 大字号 / 大行距 / 超长段落 / 连续换行 /
# Emoji / 旋转锚点 / 缓存签名。
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
DEVICE="${PAGINATION_SIMULATOR:-iPhone 17 Pro}"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

cp "$ROOT/SwiftRead/Readers/Paginator.swift" "$WORK/"
cp "$ROOT/tools/source-compat/tests/PaginationIntegrity.swift" "$WORK/"

ARCH="$(uname -m)"
if [ "$ARCH" = "arm64" ]; then
  TARGET="arm64-apple-ios17.0-simulator"
else
  TARGET="x86_64-apple-ios17.0-simulator"
fi

xcrun -sdk iphonesimulator swiftc -O -parse-as-library \
  -target "$TARGET" \
  "$WORK/Paginator.swift" "$WORK/PaginationIntegrity.swift" \
  -o "$WORK/pagination-integrity"

xcrun simctl boot "$DEVICE" 2>/dev/null || true
xcrun simctl bootstatus "$DEVICE" -b >/dev/null
xcrun simctl spawn "$DEVICE" "$WORK/pagination-integrity"
