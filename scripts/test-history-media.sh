#!/bin/bash
# 录屏历史并入视觉记忆库（M10）的纯 Core 真实验证：编译
# HistoryRecord.swift + scripts/TestHistoryMediaMain.swift
#
# 覆盖 7 个场景：
#   1) 旧版无 mediaKind/mediaFilePath/mediaDuration/mediaFileSizeBytes 的 index.json 100% 无损解码；
#   2) 新版含 .video / .gif 字段的 HistoryRecord 编码与往返解码；
#   3) criteria.recordingsOnly = true 仅返回 .video 和 .gif；
#   4) @rec / @录屏 / @video / @gif 过滤与 @App 叠加；
#   5) 录屏 + 星标组合过滤；
#   6) 按文件名 / 格式词（mp4 / gif / 录屏 / 文件名片段）搜索命中录屏；
#   7) M10 六边形红线与接线契约审计。
#
# 双口径：Release (-O) + Debug (-Onone)，Swift 6 -warnings-as-errors。
set -euo pipefail
cd "$(dirname "$0")/.."

OUT_DIR=/tmp/history_media_test
MOD_CACHE=/tmp/swift_modcache
mkdir -p "$OUT_DIR" "$MOD_CACHE"

SRC_FILES=(
    Sources/Core/Domain/RGBAColor.swift
    Sources/Core/Domain/AnnotationModel.swift
    Sources/Core/Domain/CaptureSemanticContextModel.swift
    Sources/Core/Domain/HistoryRecord.swift
    Sources/Core/Shared/Log.swift
    scripts/TestHistoryMediaMain.swift
)

echo "[test-history-media] 编译 Release (-O, swift-version 6, -warnings-as-errors)..."
swiftc -swift-version 6 -warnings-as-errors -O \
    -module-cache-path "$MOD_CACHE" \
    "${SRC_FILES[@]}" \
    -o "$OUT_DIR/test-history-media"

echo "[test-history-media] 运行 Release..."
"$OUT_DIR/test-history-media"

echo "[test-history-media] 编译 Debug (-Onone，与 make dev 构建口径一致)..."
swiftc -swift-version 6 -warnings-as-errors -Onone \
    -module-cache-path "$MOD_CACHE" \
    "${SRC_FILES[@]}" \
    -o "$OUT_DIR/test-history-media-debug"

echo "[test-history-media] 运行 Debug..."
"$OUT_DIR/test-history-media-debug"

echo "[test-history-media] DONE ✅"
