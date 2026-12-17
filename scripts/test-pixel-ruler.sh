#!/bin/bash
# 像素标尺探测引擎真实验证：编译 OrthogonalTableGridAnalyzer.swift + PixelRulerProbe.swift + scripts/TestPixelRulerMain.swift
#
# 双口径：Release (-O) + Debug (-Onone，与 make dev 构建口径一致)，Swift 6 -warnings-as-errors。
set -euo pipefail
cd "$(dirname "$0")/.."

OUT_DIR=/tmp/pixel_ruler_test
MOD_CACHE=/tmp/swift_modcache
mkdir -p "$OUT_DIR" "$MOD_CACHE"

SRC_FILES=(
    Sources/Core/Domain/SmartSelectionModel.swift
    Sources/Core/Domain/OrthogonalTableGridAnalyzer.swift
    Sources/Core/Domain/PixelRulerProbe.swift
    scripts/TestPixelRulerMain.swift
)

echo "[test-pixel-ruler] 编译 Release (-O, swift-version 6, -warnings-as-errors)..."
swiftc -swift-version 6 -warnings-as-errors -O \
    -module-cache-path "$MOD_CACHE" \
    "${SRC_FILES[@]}" \
    -o "$OUT_DIR/test-pixel-ruler"

echo "[test-pixel-ruler] 运行 Release..."
"$OUT_DIR/test-pixel-ruler"

echo "[test-pixel-ruler] 编译 Debug (-Onone，与 make dev 构建口径一致)..."
swiftc -swift-version 6 -warnings-as-errors -Onone \
    -module-cache-path "$MOD_CACHE" \
    "${SRC_FILES[@]}" \
    -o "$OUT_DIR/test-pixel-ruler-debug"

echo "[test-pixel-ruler] 运行 Debug..."
"$OUT_DIR/test-pixel-ruler-debug"

echo "[test-pixel-ruler] DONE ✅"
