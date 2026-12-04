#!/bin/bash
# 实况文本精准划词纯 Core 单元测试：编译 LiveTextSelectionModel.swift + scripts/TestLiveTextSelectionMain.swift
# 覆盖 7 个场景（引号内纯数字精准拖选 / 双击按词边界 / 反向跨行拖选 /
# 同视觉行排序空格衔接与三击整行 / 全选与空边界 / 选区矩形零横向外扩 / 中文回调分词）。
set -euo pipefail
cd "$(dirname "$0")/.."

OUT_DIR=/tmp/live_text_test
MOD_CACHE=/tmp/swift_modcache
mkdir -p "$OUT_DIR" "$MOD_CACHE"

echo "[test-live-text] 编译 Release (-O, swift-version 6, -warnings-as-errors)..."
swiftc -swift-version 6 -warnings-as-errors -O \
    -module-cache-path "$MOD_CACHE" \
    Sources/Core/Domain/LiveTextSelectionModel.swift \
    scripts/TestLiveTextSelectionMain.swift \
    -o "$OUT_DIR/test-live-text"

echo "[test-live-text] 运行 Release..."
"$OUT_DIR/test-live-text"

echo "[test-live-text] 编译 Debug (-Onone，与 make dev 构建口径一致)..."
swiftc -swift-version 6 -warnings-as-errors -Onone \
    -module-cache-path "$MOD_CACHE" \
    Sources/Core/Domain/LiveTextSelectionModel.swift \
    scripts/TestLiveTextSelectionMain.swift \
    -o "$OUT_DIR/test-live-text-debug"

echo "[test-live-text] 运行 Debug..."
"$OUT_DIR/test-live-text-debug"

echo "[test-live-text] DONE ✅"
