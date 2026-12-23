#!/bin/bash
# 双屏同时录制 Pure Core 领域模型 + 端口契约单元测试：
# 编译 Core/Domain + Core/Ports + scripts/TestMultiDisplayRecordingMain.swift
# 双口径：Release (-O) + Debug (-Onone)，Swift 6 -strict-concurrency=complete -warnings-as-errors。
set -euo pipefail
cd "$(dirname "$0")/.."

OUT_DIR=/tmp/multi_display_recording_test
MOD_CACHE=/tmp/swift_modcache
mkdir -p "$OUT_DIR" "$MOD_CACHE"

SRC_FILES=(
    Sources/Core/Domain/AIExportPolicy.swift
    Sources/Core/Domain/AgentHostModel.swift
    Sources/Core/Domain/AnnotationModel.swift
    Sources/Core/Domain/HistoryRecord.swift
    Sources/Core/Domain/ImageExportPolicy.swift
    Sources/Core/Domain/MultiDisplayRecordingModel.swift
    Sources/Core/Domain/OrthogonalTableGridAnalyzer.swift
    Sources/Core/Domain/RGBAColor.swift
    Sources/Core/Domain/RecordingModel.swift
    Sources/Core/Domain/RecordingMotionDiagnostics.swift
    Sources/Core/Domain/RecordingTimelineModel.swift
    Sources/Core/Domain/SensitiveTextDetector.swift
    Sources/Core/Domain/SmartSelectionModel.swift
    Sources/Core/Domain/StructuredOCR.swift
    Sources/Core/Ports/Ports.swift
    Sources/Core/Shared/Log.swift
    scripts/TestMultiDisplayRecordingMain.swift
)

echo "[test-multi-display-recording] 编译 Release (-O, swift-version 6, -strict-concurrency=complete, -warnings-as-errors)..."
swiftc -swift-version 6 -strict-concurrency=complete -warnings-as-errors -O \
    -target arm64-apple-macosx15.0 \
    -module-cache-path "$MOD_CACHE" \
    "${SRC_FILES[@]}" \
    -o "$OUT_DIR/test-multi-display-recording"

echo "[test-multi-display-recording] 运行 Release..."
"$OUT_DIR/test-multi-display-recording"

echo "[test-multi-display-recording] 编译 Debug (-Onone, swift-version 6, -strict-concurrency=complete, -warnings-as-errors)..."
swiftc -swift-version 6 -strict-concurrency=complete -warnings-as-errors -Onone \
    -target arm64-apple-macosx15.0 \
    -module-cache-path "$MOD_CACHE" \
    "${SRC_FILES[@]}" \
    -o "$OUT_DIR/test-multi-display-recording-debug"

echo "[test-multi-display-recording] 运行 Debug..."
"$OUT_DIR/test-multi-display-recording-debug"

echo "[test-multi-display-recording] DONE ✅"
