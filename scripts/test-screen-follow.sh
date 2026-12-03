#!/bin/bash
# 跨屏跟随解析器纯 Core 单元测试：编译 ScreenFollowResolver.swift + scripts/TestScreenFollowMain.swift
# 覆盖 7 个场景（空/无效列表 / 左右双屏内点 / 共享竖边半开区间 / 副屏底缘与右缘不落空 /
# 共享角点防抖动 / 上下叠放双屏 / 异形错位死区最近欧氏距离兜底）。
set -euo pipefail
cd "$(dirname "$0")/.."

OUT_DIR=/tmp/screen_follow_test
MOD_CACHE=/tmp/swift_modcache
mkdir -p "$OUT_DIR" "$MOD_CACHE"

echo "[test-screen-follow] 编译 Release (-O, swift-version 6, -warnings-as-errors)..."
swiftc -swift-version 6 -warnings-as-errors -O \
    -module-cache-path "$MOD_CACHE" \
    Sources/Core/Domain/ScreenFollowResolver.swift \
    scripts/TestScreenFollowMain.swift \
    -o "$OUT_DIR/test-screen-follow"

echo "[test-screen-follow] 运行 Release..."
"$OUT_DIR/test-screen-follow"

echo "[test-screen-follow] 编译 Debug (-Onone，与 make dev 构建口径一致)..."
swiftc -swift-version 6 -warnings-as-errors -Onone \
    -module-cache-path "$MOD_CACHE" \
    Sources/Core/Domain/ScreenFollowResolver.swift \
    scripts/TestScreenFollowMain.swift \
    -o "$OUT_DIR/test-screen-follow-debug"

echo "[test-screen-follow] 运行 Debug..."
"$OUT_DIR/test-screen-follow-debug"

echo "[test-screen-follow] DONE ✅"
