#!/bin/bash
# 视觉记忆库星标置顶 + 按来源 App 过滤的纯 Core 真实验证：编译
# HistoryRecord.swift + scripts/TestHistorySearchMain.swift
#
# 覆盖 13 个场景（星标严格置顶排序 / 有词时 score 优先且同分星标优先 / @star 与 @星标 语法 /
# @App 大小写不敏感子串 / 胶囊 sourceApp 精确匹配 / 胶囊与 @ 语法叠加 / 既有
# filter(_:query:) 零回归等价 / appFacets 排序与截断 / Codable 旧数据兼容 /
# 非星标 LRU 淘汰保护（含星标 200 硬上限）/ sidecar 星标优先保留 / 边界退化）。
#
# 为什么只编 Core 五个文件：HistoryRecord / HistoryRetention 是纯值类型与纯策略，
# 验证它们不需要 AppKit，也不该碰真实 ~/Library/Application Support 里的历史索引。
# HistoryStore 的淘汰与 sidecar 摘除都直接调用这里被测的 HistoryRetention 纯函数。
# 双口径：Release (-O 发版同口径) + Debug (-Onone，与 make dev 构建一致)，Swift 6 -warnings-as-errors。
set -euo pipefail
cd "$(dirname "$0")/.."

OUT_DIR=/tmp/history_search_test
MOD_CACHE=/tmp/swift_modcache
mkdir -p "$OUT_DIR" "$MOD_CACHE"

SRC_FILES=(
    Sources/Core/Domain/RGBAColor.swift
    Sources/Core/Domain/AnnotationModel.swift
    Sources/Core/Domain/CaptureSemanticContextModel.swift
    Sources/Core/Domain/HistoryRecord.swift
    Sources/Core/Shared/Log.swift
    scripts/TestHistorySearchMain.swift
)

echo "[test-history-search] 编译 Release (-O, swift-version 6, -warnings-as-errors)..."
swiftc -swift-version 6 -warnings-as-errors -O \
    -module-cache-path "$MOD_CACHE" \
    "${SRC_FILES[@]}" \
    -o "$OUT_DIR/test-history-search"

echo "[test-history-search] 运行 Release..."
"$OUT_DIR/test-history-search"

echo "[test-history-search] 编译 Debug (-Onone，与 make dev 构建口径一致)..."
swiftc -swift-version 6 -warnings-as-errors -Onone \
    -module-cache-path "$MOD_CACHE" \
    "${SRC_FILES[@]}" \
    -o "$OUT_DIR/test-history-search-debug"

echo "[test-history-search] 运行 Debug..."
"$OUT_DIR/test-history-search-debug"

echo "[test-history-search] DONE ✅"
