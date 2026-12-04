#!/bin/bash
# 工具栏与二级属性浮条三层定位策略纯 Core 单元测试：
# 编译 ToolbarPlacementPolicy.swift + scripts/TestToolbarPlacementMain.swift
# 覆盖 7 个场景（普通居中 0 重叠 / 双浮条向下堆叠 / 近底边预留翻上 / 拼贴窗向上 /
# 顶边紧拼贴窗翻下 / 全屏贴底内翻与拖拽淡隐 / 外侧不足安全翻转与屏幕边界夹紧）。
set -euo pipefail
cd "$(dirname "$0")/.."

OUT_DIR=/tmp/toolbar_placement_test
MOD_CACHE=/tmp/swift_modcache
mkdir -p "$OUT_DIR" "$MOD_CACHE"

echo "[test-toolbar-placement] 编译 Release (-O, swift-version 6, -warnings-as-errors)..."
swiftc -swift-version 6 -warnings-as-errors -O \
    -module-cache-path "$MOD_CACHE" \
    Sources/Core/Domain/ToolbarPlacementPolicy.swift \
    scripts/TestToolbarPlacementMain.swift \
    -o "$OUT_DIR/test-toolbar-placement"

echo "[test-toolbar-placement] 运行 Release..."
"$OUT_DIR/test-toolbar-placement"

echo "[test-toolbar-placement] 编译 Debug (-Onone，与 make dev 构建口径一致)..."
swiftc -swift-version 6 -warnings-as-errors -Onone \
    -module-cache-path "$MOD_CACHE" \
    Sources/Core/Domain/ToolbarPlacementPolicy.swift \
    scripts/TestToolbarPlacementMain.swift \
    -o "$OUT_DIR/test-toolbar-placement-debug"

echo "[test-toolbar-placement] 运行 Debug..."
"$OUT_DIR/test-toolbar-placement-debug"

echo "[test-toolbar-placement] DONE ✅"
