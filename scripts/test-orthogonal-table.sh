#!/bin/bash
# 正交网格表格分析器像素级真实验证：编译 SmartSelectionModel.swift + OrthogonalTableGridAnalyzer.swift + scripts/TestOrthogonalTableGridMain.swift
set -euo pipefail
cd "$(dirname "$0")/.."

OUT_DIR=/tmp/orthogonal_table_test
MOD_CACHE=/tmp/swift_modcache
mkdir -p "$OUT_DIR" "$MOD_CACHE"

echo "[test-orthogonal-table] 编译 Release (-O, swift-version 6, -warnings-as-errors)..."
swiftc -swift-version 6 -warnings-as-errors -O \
    -module-cache-path "$MOD_CACHE" \
    Sources/Core/Domain/SmartSelectionModel.swift \
    Sources/Core/Domain/OrthogonalTableGridAnalyzer.swift \
    scripts/TestOrthogonalTableGridMain.swift \
    -o "$OUT_DIR/test-orthogonal-table"

echo "[test-orthogonal-table] 运行 Release..."
"$OUT_DIR/test-orthogonal-table"

echo "[test-orthogonal-table] 编译 Debug (-Onone，与 make dev 构建口径一致)..."
swiftc -swift-version 6 -warnings-as-errors -Onone \
    -module-cache-path "$MOD_CACHE" \
    Sources/Core/Domain/SmartSelectionModel.swift \
    Sources/Core/Domain/OrthogonalTableGridAnalyzer.swift \
    scripts/TestOrthogonalTableGridMain.swift \
    -o "$OUT_DIR/test-orthogonal-table-debug"

echo "[test-orthogonal-table] 运行 Debug..."
"$OUT_DIR/test-orthogonal-table-debug"

echo "[test-orthogonal-table] DONE ✅"
