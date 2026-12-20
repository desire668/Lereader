#!/bin/bash
# 本地 Mock HTTP Server 协议回归测试（不访问外网）。
set -e

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
WORK="$(mktemp -d)"
PORT_FILE="$WORK/port"
SERVER_PID=""
cleanup() {
  if [ -n "$SERVER_PID" ]; then
    kill "$SERVER_PID" 2>/dev/null || true
    wait "$SERVER_PID" 2>/dev/null || true
  fi
  rm -rf "$WORK"
}
trap cleanup EXIT

python3 "$ROOT/tools/source-compat/mock-http-server.py" "$PORT_FILE" &
SERVER_PID=$!
for _ in $(seq 1 100); do
  if [ -s "$PORT_FILE" ]; then break; fi
  sleep 0.05
done
if [ ! -s "$PORT_FILE" ]; then
  echo "mock server did not start" >&2
  exit 1
fi
PORT="$(cat "$PORT_FILE")"

cp "$ROOT/SwiftRead/Services/ReaderPerformanceSettings.swift" "$WORK/"
cp "$ROOT/SwiftRead/Services/ReaderPerformanceStore.swift" "$WORK/"
cp "$ROOT/SwiftRead/Models/BookSource.swift" "$WORK/"
cp "$ROOT/SwiftRead/Models/BookContentKind.swift" "$WORK/"
cp "$ROOT/SwiftRead/Services/BookSource/RuntimeInference.swift" "$WORK/"
cp "$ROOT/SwiftRead/Services/BookSource/RuntimeInferenceEngine.swift" "$WORK/"
cp "$ROOT/SwiftRead/Services/HTMLEntity.swift" "$WORK/"
cp "$ROOT/SwiftRead/Services/BookSource/"{BookContentKindDetector,XPathEngine,HTMLEngine,WebContextSecurityPolicy,SourceBrowserSupport,BookSourceRuntime,WebCookieJar,BookSourceNetworkSupport,BookSourceNetwork}.swift "$WORK/"
cp "$ROOT/tools/source-compat/NetworkTestHarness.swift" "$WORK/"

swiftc -Onone -disable-sandbox -o "$WORK/network-tests" "$WORK"/*.swift
"$WORK/network-tests" "http://127.0.0.1:$PORT"
