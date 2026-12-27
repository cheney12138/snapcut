#!/bin/bash
# 录屏 AI 分镜规划、自适应网格与遥测模型纯 Core 单测（Release -O + Debug -Onone 双口径，Swift 6 -warnings-as-errors）
set -euo pipefail
cd "$(dirname "$0")/.."

OUT_DIR=/tmp/storyboard_planner_test
MOD_CACHE=/tmp/swift_modcache
mkdir -p "$OUT_DIR" "$MOD_CACHE"

SRC_FILES=(
    Sources/Core/Domain/RecordingModel.swift
    Sources/Core/Domain/RecordingTranscriptModel.swift
    Sources/Core/Domain/AIExportPolicy.swift
    Sources/Core/Domain/RecordingMotionDiagnostics.swift
    Sources/Core/Domain/RecordingTimelineModel.swift
    scripts/TestStoryboardPlannerMain.swift
)

echo "[test-storyboard-planner] 编译 Release (-O, swift-version 6, -warnings-as-errors)..."
swiftc -swift-version 6 -warnings-as-errors -O \
    -module-cache-path "$MOD_CACHE" \
    "${SRC_FILES[@]}" \
    -o "$OUT_DIR/test-storyboard-planner"

echo "[test-storyboard-planner] 运行 Release..."
"$OUT_DIR/test-storyboard-planner"

echo "[test-storyboard-planner] 编译 Debug (-Onone, swift-version 6, -warnings-as-errors)..."
swiftc -swift-version 6 -warnings-as-errors -Onone \
    -module-cache-path "$MOD_CACHE" \
    "${SRC_FILES[@]}" \
    -o "$OUT_DIR/test-storyboard-planner-debug"

echo "[test-storyboard-planner] 运行 Debug..."
"$OUT_DIR/test-storyboard-planner-debug"

echo "[test-storyboard-planner] DONE ✅"
