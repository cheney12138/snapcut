#!/bin/bash
# Snapcut MCP 协议核心领域模型纯 Core 单测（Release -O + Debug -Onone 双口径，Swift 6 -warnings-as-errors）
set -euo pipefail
cd "$(dirname "$0")/.."

OUT_DIR=/tmp/mcp_protocol_test
MOD_CACHE=/tmp/swift_modcache
mkdir -p "$OUT_DIR" "$MOD_CACHE"

SRC_FILES=(
    Sources/Core/Domain/AIExportPolicy.swift
    Sources/Core/Domain/RecordingModel.swift
    Sources/Core/Domain/RecordingMotionDiagnostics.swift
    Sources/Core/Domain/RecordingTimelineModel.swift
    Sources/Core/Domain/MCPProtocolModel.swift
    scripts/TestMCPProtocolMain.swift
)

echo "[test-mcp-protocol] 编译 Release (-O, swift-version 6, -warnings-as-errors)..."
swiftc -swift-version 6 -warnings-as-errors -O \
    -module-cache-path "$MOD_CACHE" \
    "${SRC_FILES[@]}" \
    -o "$OUT_DIR/test-mcp-protocol"

echo "[test-mcp-protocol] 运行 Release..."
"$OUT_DIR/test-mcp-protocol"

echo "[test-mcp-protocol] 编译 Debug (-Onone, swift-version 6, -warnings-as-errors)..."
swiftc -swift-version 6 -warnings-as-errors -Onone \
    -module-cache-path "$MOD_CACHE" \
    "${SRC_FILES[@]}" \
    -o "$OUT_DIR/test-mcp-protocol-debug"

echo "[test-mcp-protocol] 运行 Debug..."
"$OUT_DIR/test-mcp-protocol-debug"

echo "[test-mcp-protocol] DONE ✅"
