#!/bin/bash
# 录屏 MCP 面向 LLM 友好升级 Stage 2 端到端单测：
# 合成真实 60fps 1280x720 2.0s H.264 MP4，验证 NV12 扫描、卡顿检测、自动局部裁剪拼图与 .motion.json 缓存
# 双口径：Release (-O) + Debug (-Onone)，Swift 6 -strict-concurrency=complete -warnings-as-errors。
set -euo pipefail
cd "$(dirname "$0")/.."

OUT_DIR=/tmp/recording_motion_e2e_test
MOD_CACHE=/tmp/swift_modcache
mkdir -p "$OUT_DIR" "$MOD_CACHE"

SRC_FILES=(
    Sources/Core/Domain/AIExportPolicy.swift
    Sources/Core/Domain/AISavingsAuditModel.swift
    Sources/Core/Domain/AgentHostModel.swift
    Sources/Core/Domain/AnnotationModel.swift
    Sources/Core/Domain/AnnotationEditing.swift
    Sources/Core/Domain/AnnotationManifestFormatter.swift
    Sources/Core/Domain/RGBAColor.swift
    Sources/Core/Domain/HistoryRecord.swift
    Sources/Core/Domain/RecordingModel.swift
    Sources/Core/Domain/RecordingMotionDiagnostics.swift
    Sources/Core/Domain/RecordingTimelineModel.swift
    Sources/Core/Shared/Log.swift
    Sources/Adapters/Recording/VideoStoryboardGenerator.swift
    MCPHelper/HistoryDiskReader.swift
    scripts/TestRecordingMotionE2EMain.swift
)

echo "[test-recording-motion-e2e] 编译 Release (-O, swift-version 6, -strict-concurrency=complete, -warnings-as-errors)..."
swiftc -swift-version 6 -strict-concurrency=complete -warnings-as-errors -O \
    -target arm64-apple-macosx15.0 \
    -module-cache-path "$MOD_CACHE" \
    "${SRC_FILES[@]}" \
    -o "$OUT_DIR/test-recording-motion-e2e"

echo "[test-recording-motion-e2e] 运行 Release..."
"$OUT_DIR/test-recording-motion-e2e"

echo "[test-recording-motion-e2e] 编译 Debug (-Onone, swift-version 6, -strict-concurrency=complete, -warnings-as-errors)..."
swiftc -swift-version 6 -strict-concurrency=complete -warnings-as-errors -Onone \
    -target arm64-apple-macosx15.0 \
    -module-cache-path "$MOD_CACHE" \
    "${SRC_FILES[@]}" \
    -o "$OUT_DIR/test-recording-motion-e2e-debug"

echo "[test-recording-motion-e2e] 运行 Debug..."
"$OUT_DIR/test-recording-motion-e2e-debug"

echo "[test-recording-motion-e2e] DONE ✅"
