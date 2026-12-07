#!/bin/bash
# 直接录 GIF 管线（OptimizedGIFEncoder + SCKScreenRecorder 源码守卫）真实验证：
# 编译 OptimizedGIFEncoder + scripts/TestGIFRecorderMain.swift
#
# 双口径：Release (-O) + Debug (-Onone，与 make dev 构建口径一致)，Swift 6 -warnings-as-errors。
set -euo pipefail
cd "$(dirname "$0")/.."

OUT_DIR=/tmp/gif_recorder_test
MOD_CACHE=/tmp/swift_modcache
mkdir -p "$OUT_DIR" "$MOD_CACHE"

SRC_FILES=(
    Sources/Adapters/Recording/OptimizedGIFEncoder.swift
    scripts/TestGIFRecorderMain.swift
)

echo "[test-gif-recorder] 编译 Release (-O, swift-version 6, -warnings-as-errors)..."
swiftc -swift-version 6 -warnings-as-errors -O \
    -target arm64-apple-macosx15.0 \
    -module-cache-path "$MOD_CACHE" \
    "${SRC_FILES[@]}" \
    -o "$OUT_DIR/test-gif-recorder"

echo "[test-gif-recorder] 运行 Release..."
"$OUT_DIR/test-gif-recorder"

echo "[test-gif-recorder] 编译 Debug (-Onone，与 make dev 构建口径一致)..."
swiftc -swift-version 6 -warnings-as-errors -Onone -D DEBUG \
    -target arm64-apple-macosx15.0 \
    -module-cache-path "$MOD_CACHE" \
    "${SRC_FILES[@]}" \
    -o "$OUT_DIR/test-gif-recorder-debug"

echo "[test-gif-recorder] 运行 Debug..."
"$OUT_DIR/test-gif-recorder-debug"

echo "[test-gif-recorder] DONE ✅"
