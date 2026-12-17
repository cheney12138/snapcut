#!/bin/bash
# AI 工作流导出策略、Agent 宿主模型与偏好设置纯 Core 单测（Release -O + Debug -Onone 双口径，Swift 6 -warnings-as-errors）
set -euo pipefail
cd "$(dirname "$0")/.."

OUT_DIR=/tmp/ai_workflow_core_test
MOD_CACHE=/tmp/swift_modcache
mkdir -p "$OUT_DIR" "$MOD_CACHE"

SRC_FILES=(
    Sources/Core/Domain/AIExportPolicy.swift
    Sources/Core/Domain/AgentHostModel.swift
    scripts/TestAIWorkflowCoreMain.swift
)

echo "[test-ai-workflow-core] 编译 Release (-O, swift-version 6, -warnings-as-errors)..."
swiftc -swift-version 6 -warnings-as-errors -O \
    -module-cache-path "$MOD_CACHE" \
    "${SRC_FILES[@]}" \
    -o "$OUT_DIR/test-ai-workflow-core"

echo "[test-ai-workflow-core] 运行 Release..."
"$OUT_DIR/test-ai-workflow-core"

echo "[test-ai-workflow-core] 编译 Debug (-Onone, swift-version 6, -warnings-as-errors)..."
swiftc -swift-version 6 -warnings-as-errors -Onone \
    -module-cache-path "$MOD_CACHE" \
    "${SRC_FILES[@]}" \
    -o "$OUT_DIR/test-ai-workflow-core-debug"

echo "[test-ai-workflow-core] 运行 Debug..."
"$OUT_DIR/test-ai-workflow-core-debug"

echo "[test-ai-workflow-core] DONE ✅"
