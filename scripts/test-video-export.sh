#!/bin/bash
# M8 视频导出（压缩 / 变速 / 静音 / 分片防损毁）真实验证：
# 编译 Core + OptimizedGIFEncoder + VideoPostProcessor + scripts/TestVideoExportMain.swift
#
# 双口径：Release (-O) + Debug (-Onone，与 make dev 构建口径一致)，Swift 6 -warnings-as-errors。
set -euo pipefail
cd "$(dirname "$0")/.."

OUT_DIR=/tmp/video_export_test
MOD_CACHE=/tmp/swift_modcache
mkdir -p "$OUT_DIR" "$MOD_CACHE"

SRC_FILES=(
    Sources/Core/Domain/AnnotationModel.swift
    Sources/Core/Domain/CaptureSemanticContextModel.swift
    Sources/Core/Domain/HistoryRecord.swift
    Sources/Core/Domain/ImageExportPolicy.swift
    Sources/Core/Domain/OrthogonalTableGridAnalyzer.swift
    Sources/Core/Domain/RGBAColor.swift
    Sources/Core/Domain/RecordingModel.swift
    Sources/Core/Domain/MultiDisplayRecordingModel.swift
    Sources/Core/Domain/SensitiveTextDetector.swift
    Sources/Core/Domain/SmartSelectionModel.swift
    Sources/Core/Domain/StructuredOCR.swift
    Sources/Core/Domain/AIExportPolicy.swift
    Sources/Core/Domain/AgentHostModel.swift
    Sources/Core/Domain/RecordingTranscriptModel.swift
    Sources/Core/Domain/RecordingMotionDiagnostics.swift
    Sources/Core/Domain/RecordingTimelineModel.swift
    Sources/Core/Ports/Ports.swift
    Sources/Core/Shared/Log.swift
    Sources/Adapters/Recording/OptimizedGIFEncoder.swift
    Sources/Adapters/Recording/VideoStoryboardGenerator.swift
    Sources/Adapters/Recording/VideoPostProcessor.swift
    scripts/TestVideoExportMain.swift
)

echo "[test-video-export] 编译 Release (-O, swift-version 6, -warnings-as-errors)..."
swiftc -swift-version 6 -warnings-as-errors -O \
    -target arm64-apple-macosx15.0 \
    -module-cache-path "$MOD_CACHE" \
    "${SRC_FILES[@]}" \
    -o "$OUT_DIR/test-video-export"

echo "[test-video-export] 运行 Release..."
"$OUT_DIR/test-video-export"

echo "[test-video-export] 编译 Debug (-Onone，与 make dev 构建口径一致)..."
swiftc -swift-version 6 -warnings-as-errors -Onone \
    -target arm64-apple-macosx15.0 \
    -module-cache-path "$MOD_CACHE" \
    "${SRC_FILES[@]}" \
    -o "$OUT_DIR/test-video-export-debug"

echo "[test-video-export] 运行 Debug..."
"$OUT_DIR/test-video-export-debug"

echo "[test-video-export] DONE ✅"
