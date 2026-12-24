#!/bin/bash
# MCPHelper 端到端集成回归测试（含马赛克防绕过底图 P0 护栏、游标分页、annotation_text 检索与 file_path 护栏）
# 双口径：Release (-O) + Debug (-Onone)，Swift 6 -strict-concurrency=complete -warnings-as-errors。
set -euo pipefail
cd "$(dirname "$0")/.."

source scripts/_core_sources.sh

OUT_DIR=/tmp/mcp_dispatcher_e2e_test
MOD_CACHE=/tmp/swift_modcache
mkdir -p "$OUT_DIR" "$MOD_CACHE"

SRC_FILES=(
    "${SNAPCUT_MCP_HELPER_SOURCES[@]}"
    scripts/TestMCPDispatcherE2EMain.swift
)

echo "[test-mcp-dispatcher-e2e] 编译 Release (-O, swift-version 6, -strict-concurrency=complete, -warnings-as-errors)..."
swiftc -swift-version 6 -strict-concurrency=complete -warnings-as-errors -O \
    -target arm64-apple-macosx15.0 \
    -module-cache-path "$MOD_CACHE" \
    "${SRC_FILES[@]}" \
    -o "$OUT_DIR/test-mcp-dispatcher-e2e"

echo "[test-mcp-dispatcher-e2e] 运行 Release..."
"$OUT_DIR/test-mcp-dispatcher-e2e"

echo "[test-mcp-dispatcher-e2e] 编译 Debug (-Onone, swift-version 6, -strict-concurrency=complete, -warnings-as-errors)..."
swiftc -swift-version 6 -strict-concurrency=complete -warnings-as-errors -Onone \
    -target arm64-apple-macosx15.0 \
    -module-cache-path "$MOD_CACHE" \
    "${SRC_FILES[@]}" \
    -o "$OUT_DIR/test-mcp-dispatcher-e2e-debug"

echo "[test-mcp-dispatcher-e2e] 运行 Debug..."
"$OUT_DIR/test-mcp-dispatcher-e2e-debug"

echo "[test-mcp-dispatcher-e2e] DONE ✅"
