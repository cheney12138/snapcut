#!/bin/bash
# 文本剪贴板历史纯 Core 领域模型单测（Release -O + Debug -Onone 双口径，Swift 6 -warnings-as-errors）
set -euo pipefail
cd "$(dirname "$0")/.."

OUT_DIR=/tmp/text_clipboard_test
MOD_CACHE=/tmp/swift_modcache
mkdir -p "$OUT_DIR" "$MOD_CACHE"

SRC_FILES=(
    Sources/Core/Domain/TextClipboardRecord.swift
    Sources/Core/Domain/TextClipboardJSONInspector.swift
    scripts/TestTextClipboardMain.swift
)

echo "[test-text-clipboard] 编译 Release (-O, swift-version 6, -warnings-as-errors)..."
swiftc -swift-version 6 -warnings-as-errors -O \
    -module-cache-path "$MOD_CACHE" \
    "${SRC_FILES[@]}" \
    -o "$OUT_DIR/test-text-clipboard"

echo "[test-text-clipboard] 运行 Release..."
"$OUT_DIR/test-text-clipboard"

echo "[test-text-clipboard] 编译 Debug (-Onone，与 make dev 构建口径一致)..."
swiftc -swift-version 6 -warnings-as-errors -Onone \
    -module-cache-path "$MOD_CACHE" \
    "${SRC_FILES[@]}" \
    -o "$OUT_DIR/test-text-clipboard-debug"

echo "[test-text-clipboard] 运行 Debug..."
"$OUT_DIR/test-text-clipboard-debug"

echo "[test-text-clipboard] DONE ✅"
