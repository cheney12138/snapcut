#!/bin/bash
# 录屏实时画板（LiveAnnotationModel）纯 Core 真实验证：
# 编译 Sources/Core/Domain/LiveAnnotationModel.swift + scripts/TestLiveAnnotationMain.swift
# 双口径：Release (-O) + Debug (-Onone)，Swift 6 (-swift-version 6 -warnings-as-errors)。
set -euo pipefail
cd "$(dirname "$0")/.."

OUT_DIR=/tmp/live_annotation_test
MOD_CACHE=/tmp/swift_modcache
mkdir -p "$OUT_DIR" "$MOD_CACHE"

SRC_FILES=(
    Sources/Core/Domain/LiveAnnotationModel.swift
    scripts/TestLiveAnnotationMain.swift
)

echo "[test-live-annotation] 编译 Release (-O, swift-version 6, -warnings-as-errors)..."
swiftc -swift-version 6 -warnings-as-errors -O \
    -module-cache-path "$MOD_CACHE" \
    "${SRC_FILES[@]}" \
    -o "$OUT_DIR/test-live-annotation"

echo "[test-live-annotation] 运行 Release..."
"$OUT_DIR/test-live-annotation"

echo "[test-live-annotation] 编译 Debug (-Onone)..."
swiftc -swift-version 6 -warnings-as-errors -Onone \
    -module-cache-path "$MOD_CACHE" \
    "${SRC_FILES[@]}" \
    -o "$OUT_DIR/test-live-annotation-debug"

echo "[test-live-annotation] 运行 Debug..."
"$OUT_DIR/test-live-annotation-debug"

echo "[test-live-annotation] DONE ✅"
