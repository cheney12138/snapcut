#!/bin/bash
# 按键浮标（Keystroke HUD）的纯 Core 真实验证：
# 编译 KeystrokeFormatter.swift + RecordingModel.swift + 从 Ports.swift 抽出的 HotkeyModifiers + 本目录测试入口
#
# 覆盖 18 个场景（修饰符 Apple 固定排序 ⌃⌥⇧⌘ / 主键统一大写 / 16 个特殊键映射 /
# F1–F12 键码 / 普通字母数字标点单独敲击静默 / 纯 Space 与 ⇧Space 静默而 ⌘␣ ⌃␣ ⌥␣ 显示 /
# 无布局字符时 ANSI 键位回落 / 私用区字符不画豆腐块 / shortcutsOnly=false 全键模式 /
# 同键 1.0s 内合并 ×N / 1.0s 窗口边界 / 最多 2 条裁剪 / 1.4s TTL 过期 /
# 无过期项返回 false / 胶囊 ×N 文案 / RecordingOptions 旧 JSON 缺字段兼容 /
# 新字段编码解码往返）。
#
# 为什么只编这几个文件：KeystrokeFormatter 是纯值 + 纯函数，验证它不需要 AppKit/Carbon；
# 单测一旦拖进 AppKit 就再也没法在普通 swiftc 下跑。HotkeyModifiers 声明在 Ports.swift 里，
# 但 Ports.swift 会连锁拖进 HistoryRecord → AnnotationModel 等与按键无关的领域文件，
# 所以这里用 awk **从真实源文件抽取**该结构体声明（不是手抄副本，端口改了本测试立刻跟着改）。
#
# 双口径：Release (-O 发版同口径) + Debug (-Onone，与 make dev 构建一致)，Swift 6 -warnings-as-errors。
set -euo pipefail
cd "$(dirname "$0")/.."

OUT_DIR=/tmp/keystroke_formatter_test
MOD_CACHE=/tmp/swift_modcache
mkdir -p "$OUT_DIR" "$MOD_CACHE"

# 1. 从 Ports.swift 抽取真实 HotkeyModifiers 声明
EXTRACTED="$OUT_DIR/HotkeyModifiers.swift"
{
    echo "import Foundation"
    echo ""
    awk '/^public struct HotkeyModifiers/,/^}/' Sources/Core/Ports/Ports.swift
} > "$EXTRACTED"

if ! grep -q "public static let command" "$EXTRACTED" \
    || ! grep -q "public static let shift" "$EXTRACTED" \
    || ! grep -q "public static let option" "$EXTRACTED" \
    || ! grep -q "public static let control" "$EXTRACTED"; then
    echo "[test-keystroke] ✗ 从 Ports.swift 抽取 HotkeyModifiers 失败（端口结构变了？）"
    echo "---- 抽到的内容 ----"
    cat "$EXTRACTED"
    exit 1
fi

SRC_FILES=(
    Sources/Core/Domain/KeystrokeFormatter.swift
    Sources/Core/Domain/RecordingModel.swift
    "$EXTRACTED"
    scripts/TestKeystrokeFormatterMain.swift
)

echo "[test-keystroke] 编译 Release (-O, swift-version 6, -warnings-as-errors)..."
swiftc -swift-version 6 -warnings-as-errors -O \
    -module-cache-path "$MOD_CACHE" \
    "${SRC_FILES[@]}" \
    -o "$OUT_DIR/test-keystroke"

echo "[test-keystroke] 运行 Release..."
"$OUT_DIR/test-keystroke"

echo "[test-keystroke] 编译 Debug (-Onone，与 make dev 构建口径一致)..."
swiftc -swift-version 6 -warnings-as-errors -Onone \
    -module-cache-path "$MOD_CACHE" \
    "${SRC_FILES[@]}" \
    -o "$OUT_DIR/test-keystroke-debug"

echo "[test-keystroke] 运行 Debug..."
"$OUT_DIR/test-keystroke-debug"

echo "[test-keystroke] DONE ✅"
