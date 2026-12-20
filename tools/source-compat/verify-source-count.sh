#!/bin/bash
# 只读取证：把磁盘上的 BookSources.json 交给 App 真实仓库代码加载，
# 打印「管理页已导入 / 已启用 / 发现页」三个数字，用于核对界面数字与持久化数据是否一致。
#
# 用法：tools/source-compat/verify-source-count.sh <BookSources.json> [更多路径...]
set -e

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

cp "$ROOT/SwiftRead/Models/BookSource.swift" "$WORK/"
cp "$ROOT/SwiftRead/Models/BookContentKind.swift" "$WORK/"
cp "$ROOT/SwiftRead/Services/BookSource/"{BookSourceStore,BookSourceMaintenance,BookSourceVariableStore}.swift "$WORK/"
cp "$ROOT/SwiftRead/Services/BookSource/"{RuntimeInference,RuntimeInferenceEngine,HTMLEngine}.swift "$WORK/"
cp "$ROOT/SwiftRead/Services/HTMLEntity.swift" "$WORK/"
cp "$ROOT/SwiftRead/Services/"{ReaderPerformanceSettings,ReaderPerformanceStore}.swift "$WORK/"
cp "$ROOT/SwiftRead/Services/BookSource/"{BookContentKindDetector,BookSourceContentKindStore}.swift "$WORK/"

cat > "$WORK/VerifyMain.swift" <<'SWIFT'
import Foundation

@main
struct VerifySourceCount {
    static func main() async {
        let args = CommandLine.arguments.dropFirst()
        guard let path = args.first else {
            print("用法：verify-source-count <BookSources.json>")
            exit(2)
        }
        let directory = URL(fileURLWithPath: path)
        let verbose = args.contains("--verbose")

        await MainActor.run {
            let store = BookSourceStore(directory: directory)
            print("文件：\(path)")
            print("管理页：已导入 \(store.sources.count) 个书源，已启用 \(store.enabledCount) 个")
            print("发现页：\(store.discoverableCount) 个（已启用 且 支持阅读链路：文本 0 / 漫画 2）")

            let unsupported = store.sources.filter { $0.enabled && !$0.supportsDiscovery }
            if !unsupported.isEmpty {
                let types = Dictionary(grouping: unsupported, by: \.type)
                    .map { "\($0.key)×\($0.value.count)" }
                    .sorted()
                    .joined(separator: "，")
                print("未进入发现页的已启用书源：\(unsupported.count) 个（类型 \(types)）")
            }

            if verbose {
                print("")
                for source in store.sources {
                    let state = source.enabled ? "启用" : "禁用"
                    let discover = source.enabled && source.supportsDiscovery ? "发现页可见" : "发现页不可见"
                    print("  - [\(state)] [type \(source.type)] [\(discover)] \(source.name) \(source.sourceURL)")
                }
            }
        }
        exit(0)
    }
}
SWIFT

swiftc -O -disable-sandbox -o "$WORK/verify" "$WORK/BookSource.swift" "$WORK/BookContentKind.swift" \
    "$WORK/BookSourceStore.swift" "$WORK/BookSourceMaintenance.swift" "$WORK/BookSourceVariableStore.swift" \
    "$WORK/RuntimeInference.swift" "$WORK/RuntimeInferenceEngine.swift" \
    "$WORK/HTMLEngine.swift" "$WORK/HTMLEntity.swift" \
    "$WORK/BookContentKindDetector.swift" "$WORK/BookSourceContentKindStore.swift" \
    "$WORK/ReaderPerformanceSettings.swift" "$WORK/ReaderPerformanceStore.swift" "$WORK/VerifyMain.swift"

for target in "$@"; do
    if [ ! -f "$target" ]; then
        echo "跳过（不是文件）：$target"
        continue
    fi
    DIR="$WORK/case-$(echo "$target" | md5 -q 2>/dev/null || echo "$RANDOM")"
    mkdir -p "$DIR"
    cp "$target" "$DIR/BookSources.json"
    echo "================================================================"
    "$WORK/verify" "$DIR" ${VERBOSE:+--verbose}
done
