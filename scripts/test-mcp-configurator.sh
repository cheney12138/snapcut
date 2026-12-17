#!/bin/bash
# Snapcut MCP 客户端配置器纯 Core 单测（Release -O + Debug -Onone 双口径，Swift 6 -warnings-as-errors）
set -euo pipefail
cd "$(dirname "$0")/.."

OUT_DIR=/tmp/mcp_configurator_test
MOD_CACHE=/tmp/swift_modcache
mkdir -p "$OUT_DIR" "$MOD_CACHE"
trap 'rm -rf "$OUT_DIR"' EXIT

SRC_FILES=(
    Sources/Core/Domain/MCPClientConfigurator.swift
    scripts/TestMCPClientConfiguratorMain.swift
)

echo "[test-mcp-configurator] 编译 Release (-O, swift-version 6, -warnings-as-errors)..."
swiftc -swift-version 6 -warnings-as-errors -O \
    -module-cache-path "$MOD_CACHE" \
    "${SRC_FILES[@]}" \
    -o "$OUT_DIR/test-mcp-configurator"

echo "[test-mcp-configurator] 运行 Release..."
"$OUT_DIR/test-mcp-configurator"

echo "[test-mcp-configurator] 编译 Debug (-Onone, swift-version 6, -warnings-as-errors)..."
swiftc -swift-version 6 -warnings-as-errors -Onone \
    -module-cache-path "$MOD_CACHE" \
    "${SRC_FILES[@]}" \
    -o "$OUT_DIR/test-mcp-configurator-debug"

echo "[test-mcp-configurator] 运行 Debug..."
"$OUT_DIR/test-mcp-configurator-debug"

echo "[test-mcp-configurator] DONE ✅"
