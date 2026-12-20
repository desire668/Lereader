#!/bin/bash
# Local entry point for the same quality gate used by GitHub Actions.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
cd "$ROOT"

exec python3 tools/source-compat/compat-gate.py "$@"
