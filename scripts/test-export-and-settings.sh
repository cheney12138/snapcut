#!/bin/bash
# 导出策略、取色历史栈与设置导入导出纯 Core 单测（Release -O + Debug -Onone 双口径，Swift 6 -warnings-as-errors）
set -euo pipefail
cd "$(dirname "$0")/.."

OUT_DIR=/tmp/export_and_settings_test
MOD_CACHE=/tmp/swift_modcache
mkdir -p "$OUT_DIR" "$MOD_CACHE"

SRC_FILES=(
    Sources/Core/Domain/ImageExportPolicy.swift
    Sources/Core/Domain/ColorHistoryModel.swift
    Sources/Core/Domain/SensitiveTextDetector.swift
    Sources/Core/Domain/RecordingModel.swift
    Sources/Core/Domain/AIExportPolicy.swift
    Sources/Core/Domain/AgentHostModel.swift
    Sources/Core/Domain/AppSettings.swift
    Sources/Core/Domain/AppSettingsTransfer.swift
    scripts/TestExportAndSettingsMain.swift
)

echo "[test-export-and-settings] 编译 Release (-O, swift-version 6, -warnings-as-errors)..."
swiftc -swift-version 6 -warnings-as-errors -O \
    -module-cache-path "$MOD_CACHE" \
    "${SRC_FILES[@]}" \
    -o "$OUT_DIR/test-export-and-settings"

echo "[test-export-and-settings] 运行 Release..."
"$OUT_DIR/test-export-and-settings"

echo "[test-export-and-settings] 编译 Debug (-Onone, swift-version 6, -warnings-as-errors)..."
swiftc -swift-version 6 -warnings-as-errors -Onone \
    -module-cache-path "$MOD_CACHE" \
    "${SRC_FILES[@]}" \
    -o "$OUT_DIR/test-export-and-settings-debug"

echo "[test-export-and-settings] 运行 Debug..."
"$OUT_DIR/test-export-and-settings-debug"

echo "[test-export-and-settings] DONE ✅"
