#!/bin/bash
# 双屏合画像素合成器离线单测（无需 SCStream 或双屏硬件）：
# 编译 MultiDisplayRecordingModel + RecordingModel + MultiDisplayFrameCompositor + TestMultiDisplayCompositorMain
# 双口径：Release (-O) + Debug (-Onone)，Swift 6 -strict-concurrency=complete -warnings-as-errors。
set -euo pipefail
cd "$(dirname "$0")/.."

OUT_DIR=/tmp/multi_display_compositor_test
MOD_CACHE=/tmp/swift_modcache
mkdir -p "$OUT_DIR" "$MOD_CACHE"

SRC_FILES=(
    Sources/Core/Domain/MultiDisplayRecordingModel.swift
    Sources/Core/Domain/RecordingModel.swift
    Sources/Adapters/Recording/MultiDisplayFrameCompositor.swift
    scripts/TestMultiDisplayCompositorMain.swift
)

FRAMEWORKS=(
    -framework CoreImage
    -framework Metal
    -framework CoreVideo
    -framework CoreGraphics
)

echo "[test-multi-display-compositor] 编译 Release (-O, swift-version 6, -strict-concurrency=complete, -warnings-as-errors)..."
swiftc -swift-version 6 -strict-concurrency=complete -warnings-as-errors -O \
    -target arm64-apple-macosx15.0 \
    -module-cache-path "$MOD_CACHE" \
    "${FRAMEWORKS[@]}" \
    "${SRC_FILES[@]}" \
    -o "$OUT_DIR/test-multi-display-compositor"

echo "[test-multi-display-compositor] 运行 Release..."
"$OUT_DIR/test-multi-display-compositor"

echo "[test-multi-display-compositor] 编译 Debug (-Onone, swift-version 6, -strict-concurrency=complete, -warnings-as-errors)..."
swiftc -swift-version 6 -strict-concurrency=complete -warnings-as-errors -Onone \
    -target arm64-apple-macosx15.0 \
    -module-cache-path "$MOD_CACHE" \
    "${FRAMEWORKS[@]}" \
    "${SRC_FILES[@]}" \
    -o "$OUT_DIR/test-multi-display-compositor-debug"

echo "[test-multi-display-compositor] 运行 Debug..."
"$OUT_DIR/test-multi-display-compositor-debug"

echo "[test-multi-display-compositor] DONE ✅"
