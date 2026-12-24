#!/bin/bash
# 本地离线黑匣子（Log + TraceLogRedactor + LocalTraceLogSink + SessionHitchWatchdog）独立单测：
# 双口径：Release (-O) + Debug (-Onone)，Swift 6 -strict-concurrency=complete -warnings-as-errors。
set -euo pipefail
cd "$(dirname "$0")/.."

OUT_DIR=/tmp/trace_log_test
MOD_CACHE=/tmp/swift_modcache
mkdir -p "$OUT_DIR" "$MOD_CACHE"

source scripts/_core_sources.sh

SRC_FILES=(
    "${SNAPCUT_CORE_PORTS_SOURCES[@]}"
    Sources/Adapters/Diagnostics/SessionHitchWatchdog.swift
    Sources/Adapters/Diagnostics/LocalTraceLogSink.swift
    scripts/TestTraceLogMain.swift
)

echo "[test-trace-log] 编译 Release (-O, swift-version 6, -strict-concurrency=complete, -warnings-as-errors)..."
swiftc -swift-version 6 -strict-concurrency=complete -warnings-as-errors -O \
    -module-cache-path "$MOD_CACHE" \
    "${SRC_FILES[@]}" \
    -o "$OUT_DIR/test-trace-log"

echo "[test-trace-log] 运行 Release..."
"$OUT_DIR/test-trace-log"

echo "[test-trace-log] 编译 Debug (-Onone, swift-version 6, -strict-concurrency=complete, -warnings-as-errors)..."
swiftc -swift-version 6 -strict-concurrency=complete -warnings-as-errors -Onone \
    -module-cache-path "$MOD_CACHE" \
    "${SRC_FILES[@]}" \
    -o "$OUT_DIR/test-trace-log-debug"

echo "[test-trace-log] 运行 Debug..."
"$OUT_DIR/test-trace-log-debug"

echo "[test-trace-log] DONE ✅"
