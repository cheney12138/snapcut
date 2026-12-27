#!/bin/bash
# 录屏离线语音口述转写纯 Core 单测（Release -O + Debug -Onone 双口径，Swift 6 -strict-concurrency=complete -warnings-as-errors）
set -euo pipefail
cd "$(dirname "$0")/.."

source scripts/_core_sources.sh

OUT_DIR=/tmp/recording_transcript_test
MOD_CACHE=/tmp/swift_modcache
mkdir -p "$OUT_DIR" "$MOD_CACHE"

SRC_FILES=(
    "${SNAPCUT_CORE_MCP_SOURCES[@]}"
    scripts/TestRecordingTranscriptMain.swift
)

echo "[test-recording-transcript] 编译 Release (-O, swift-version 6, -strict-concurrency=complete, -warnings-as-errors)..."
swiftc -swift-version 6 -strict-concurrency=complete -warnings-as-errors -O \
    -module-cache-path "$MOD_CACHE" \
    "${SRC_FILES[@]}" \
    -o "$OUT_DIR/test-recording-transcript"

echo "[test-recording-transcript] 运行 Release..."
"$OUT_DIR/test-recording-transcript"

echo "[test-recording-transcript] 编译 Debug (-Onone, swift-version 6, -strict-concurrency=complete, -warnings-as-errors)..."
swiftc -swift-version 6 -strict-concurrency=complete -warnings-as-errors -Onone \
    -module-cache-path "$MOD_CACHE" \
    "${SRC_FILES[@]}" \
    -o "$OUT_DIR/test-recording-transcript-debug"

echo "[test-recording-transcript] 运行 Debug..."
"$OUT_DIR/test-recording-transcript-debug"

echo "[test-recording-transcript] DONE ✅"
