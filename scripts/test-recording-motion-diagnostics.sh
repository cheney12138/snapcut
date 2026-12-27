#!/bin/bash
# 录屏运动诊断、双模卡顿检测与 MCP 升级纯 Core 单测（Release -O + Debug -Onone 双口径，Swift 6 -strict-concurrency=complete -warnings-as-errors）
set -euo pipefail
cd "$(dirname "$0")/.."

OUT_DIR=/tmp/recording_motion_diagnostics_test
MOD_CACHE=/tmp/swift_modcache
mkdir -p "$OUT_DIR" "$MOD_CACHE"

SRC_FILES=(
    Sources/Core/Domain/RecordingModel.swift
    Sources/Core/Domain/RecordingTranscriptModel.swift
    Sources/Core/Domain/AIExportPolicy.swift
    Sources/Core/Domain/RecordingMotionDiagnostics.swift
    Sources/Core/Domain/RecordingTimelineModel.swift
    Sources/Core/Domain/MCPProtocolModel.swift
    scripts/TestRecordingMotionDiagnosticsMain.swift
)

echo "[test-recording-motion-diagnostics] 编译 Release (-O, swift-version 6, -strict-concurrency=complete, -warnings-as-errors)..."
swiftc -swift-version 6 -strict-concurrency=complete -warnings-as-errors -O \
    -module-cache-path "$MOD_CACHE" \
    "${SRC_FILES[@]}" \
    -o "$OUT_DIR/test-recording-motion-diagnostics"

echo "[test-recording-motion-diagnostics] 运行 Release..."
"$OUT_DIR/test-recording-motion-diagnostics"

echo "[test-recording-motion-diagnostics] 编译 Debug (-Onone, swift-version 6, -strict-concurrency=complete, -warnings-as-errors)..."
swiftc -swift-version 6 -strict-concurrency=complete -warnings-as-errors -Onone \
    -module-cache-path "$MOD_CACHE" \
    "${SRC_FILES[@]}" \
    -o "$OUT_DIR/test-recording-motion-diagnostics-debug"

echo "[test-recording-motion-diagnostics] 运行 Debug..."
"$OUT_DIR/test-recording-motion-diagnostics-debug"

echo "[test-recording-motion-diagnostics] DONE ✅"
