#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

SRC_FILES=(
    "$ROOT/Sources/Core/Domain/SettingsCapturePolicy.swift"
    "$ROOT/scripts/TestSettingsCapturePolicyMain.swift"
)

echo "[1/2] Release 构建并运行 SettingsCapturePolicy 测试..."
swiftc -O -swift-version 6 -strict-concurrency=complete \
    "${SRC_FILES[@]}" \
    -o "$TMP_DIR/test-settings-capture-policy-release"
"$TMP_DIR/test-settings-capture-policy-release"

echo "[2/2] Debug 构建并运行 SettingsCapturePolicy 测试..."
swiftc -Onone -swift-version 6 -strict-concurrency=complete \
    "${SRC_FILES[@]}" \
    -o "$TMP_DIR/test-settings-capture-policy-debug"
"$TMP_DIR/test-settings-capture-policy-debug"
