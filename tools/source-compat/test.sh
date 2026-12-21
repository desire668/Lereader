#!/bin/bash
# 兼容入口：默认跑完整离线单测；参数原样转交分层测试入口。
set -e

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
if [ "$#" -eq 0 ]; then
  exec "$ROOT/tools/source-compat/test-modules.sh" full
fi
exec "$ROOT/tools/source-compat/test-modules.sh" "$@"
