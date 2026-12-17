#!/bin/bash
# AI 省流审计纯 Core 模型单测（Release -O + Debug -Onone 双口径，Swift 6 -warnings-as-errors）
set -euo pipefail
cd "$(dirname "$0")/.."

OUT_DIR=/tmp/ai_savings_audit_test
MOD_CACHE=/tmp/swift_modcache
mkdir -p "$OUT_DIR" "$MOD_CACHE"

SRC_FILES=(
    Sources/Core/Domain/AIExportPolicy.swift
    Sources/Core/Domain/AISavingsAuditModel.swift
    scripts/TestAISavingsAuditMain.swift
)

echo "[test-ai-savings-audit] 编译 Release (-O, swift-version 6, -warnings-as-errors)..."
swiftc -swift-version 6 -warnings-as-errors -O \
    -module-cache-path "$MOD_CACHE" \
    "${SRC_FILES[@]}" \
    -o "$OUT_DIR/test-ai-savings-audit"

echo "[test-ai-savings-audit] 运行 Release..."
"$OUT_DIR/test-ai-savings-audit"

echo "[test-ai-savings-audit] 编译 Debug (-Onone, swift-version 6, -warnings-as-errors)..."
swiftc -swift-version 6 -warnings-as-errors -Onone \
    -module-cache-path "$MOD_CACHE" \
    "${SRC_FILES[@]}" \
    -o "$OUT_DIR/test-ai-savings-audit-debug"

echo "[test-ai-savings-audit] 运行 Debug..."
"$OUT_DIR/test-ai-savings-audit-debug"

echo "[test-ai-savings-audit] DONE ✅"
