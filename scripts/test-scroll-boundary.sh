#!/bin/bash
# 滚动触底/触顶状态机单元测试：编译 ScrollBoundaryDetector.swift + scripts/TestScrollBoundaryMain.swift
# 双口径：Release (-O) + Debug (-Onone)，Swift 6 strict concurrency + -warnings-as-errors。
set -euo pipefail
cd "$(dirname "$0")/.."

OUT_DIR=/tmp/scroll_boundary_test
MOD_CACHE=/tmp/swift_modcache
mkdir -p "$OUT_DIR" "$MOD_CACHE"

SRC_FILES=(
    Sources/Core/Domain/ScrollBoundaryDetector.swift
    scripts/TestScrollBoundaryMain.swift
)

echo "[test-scroll-boundary] 编译 Release (-O, swift-version 6, -strict-concurrency=complete, -warnings-as-errors)..."
swiftc -swift-version 6 -strict-concurrency=complete -warnings-as-errors -O \
    -module-cache-path "$MOD_CACHE" \
    "${SRC_FILES[@]}" \
    -o "$OUT_DIR/test-scroll-boundary"

echo "[test-scroll-boundary] 运行 Release..."
"$OUT_DIR/test-scroll-boundary"

echo "[test-scroll-boundary] 编译 Debug (-Onone)..."
swiftc -swift-version 6 -strict-concurrency=complete -warnings-as-errors -Onone \
    -module-cache-path "$MOD_CACHE" \
    "${SRC_FILES[@]}" \
    -o "$OUT_DIR/test-scroll-boundary-debug"

echo "[test-scroll-boundary] 运行 Debug..."
"$OUT_DIR/test-scroll-boundary-debug"

echo "[test-scroll-boundary] DONE ✅"
