#!/bin/bash
# 六边形架构与工程防腐守卫：依赖方向只能向内 + 兼容性红线 + 拆分文件防反弹
#
#   UI / Adapters  →  Core/Ports  →  Core/Domain
#
# 规则：
#   1. Sources/Core/** 禁止 import AppKit/UIKit/ScreenCaptureKit/Vision/Carbon/UniformTypeIdentifiers，且禁止引用 UI 层符号（如 EditorSession）
#   2. Sources/UI/** 禁止 import ScreenCaptureKit / Vision（必须走端口）
#   3. Sources/** 与 MCPHelper/** 禁止 isolated deinit（守卫 LSMinimumSystemVersion: 15.0 兼容）
#   4. 棘轮守卫：禁止新增 UI 文件绕过 Ports 直连具体 Adapter 类（仅放行历史存量白名单）
#   5. 拆分防反弹：已拆分核心 UI 模块单文件不得回涨超过 2,200 行
set -uo pipefail
fail=0
viol() { echo "  ✗ $1"; fail=1; }

echo "arch · Core 纯净性"
for f in $(find Sources/Core -name "*.swift" 2>/dev/null); do
  bad=$(grep -E "^import (AppKit|UIKit|ScreenCaptureKit|Vision|Carbon|UniformTypeIdentifiers)" "$f" | tr '\n' ' ')
  if [ -n "$bad" ]; then viol "$f 违规导入: $bad"; fi
  if grep -vE '^[[:space:]]*//' "$f" | grep -Eq '\bEditorSession\b'; then
    viol "$f 违规反向引用 UI 类型 EditorSession（Core 不得依赖 UI）"
  fi
done

echo "arch · UI 不得直连外部能力"
for f in $(find Sources/UI -name "*.swift" 2>/dev/null); do
  bad=$(grep -E "^import (ScreenCaptureKit|Vision)" "$f" | tr '\n' ' ')
  if [ -n "$bad" ]; then viol "$f 违规导入: $bad（应走 Core/Ports）"; fi
done

echo "arch · macOS 15.0 部署兼容（禁止 isolated deinit）"
for f in $(find Sources MCPHelper -name "*.swift" 2>/dev/null); do
  if grep -Eq '\bisolated[[:space:]]+deinit\b' "$f"; then
    viol "$f 含 isolated deinit（会破坏 macOS 15.0–15.3 兼容，请改用 nonisolated(unsafe) + deinit）"
  fi
done

echo "arch · UI → 具体 Adapter 棘轮守卫 & 拆分文件防反弹"
python3 - <<'PY' || fail=1
import os, re, sys

root = os.getcwd()
# 历史存量基线（只允许缩减，禁止新增文件绕过 Ports 直连具体 Adapter）
baseline_ui_adapter_files = {
    "Sources/UI/CollageEditor/CollageEditorWindowController.swift",
    "Sources/UI/DesignTokens.swift",
    "Sources/UI/Export/ExportCoordinator.swift",
    "Sources/UI/Export/ImageDragHelper.swift",
    "Sources/UI/History/HistoryCardView.swift",
    "Sources/UI/History/HistorySpotlightPanel.swift",
    "Sources/UI/Notification/CaptureToast.swift",
    "Sources/UI/Notification/CountdownHUD.swift",
    "Sources/UI/Overlay/OverlayController+EditorAndExport.swift",
    "Sources/UI/Overlay/OverlayController+Recording.swift",
    "Sources/UI/Overlay/OverlayController+ScrollCapture.swift",
    "Sources/UI/Overlay/OverlayController.swift",
    "Sources/UI/Overlay/OverlayView+Rendering.swift",
    "Sources/UI/Overlay/OverlayWindow.swift",
    "Sources/UI/Recording/RecordingControlBar.swift",
    "Sources/UI/Scroll/ScrollPreviewPanel.swift",
    "Sources/UI/Settings/SettingsWindowController+AIWorkflowTab.swift",
    "Sources/UI/Settings/SettingsWindowController+ExportPrivacyTab.swift",
    "Sources/UI/Settings/SettingsWindowController+GeneralAndToolbarTabs.swift",
    "Sources/UI/Settings/SettingsWindowController.swift",
    "Sources/UI/Tray/StatusItemController.swift",
    "Sources/UI/Tray/TrayMenu.swift",
}

adapter_classes = set()
for dp, _, fns in os.walk(os.path.join(root, "Sources/Adapters")):
    for fn in fns:
        if not fn.endswith(".swift"): continue
        txt = open(os.path.join(dp, fn), encoding="utf-8", errors="ignore").read()
        for m in re.findall(r'^(?:final )?(?:class|struct|enum|actor)\s+([A-Z]\w+)', txt, re.M):
            adapter_classes.add(m)

bad = 0
for dp, _, fns in os.walk(os.path.join(root, "Sources/UI")):
    for fn in fns:
        if not fn.endswith(".swift"): continue
        fp = os.path.join(dp, fn)
        rel = os.path.relpath(fp, root)
        txt = open(fp, encoding="utf-8", errors="ignore").read()
        matched = [cls for cls in sorted(adapter_classes) if re.search(rf'\b{re.escape(cls)}\b', txt)]
        if matched and rel not in baseline_ui_adapter_files:
            print(f"  ✗ {rel} 新增直连具体 Adapter（{', '.join(matched[:4])}），请改走 Core/Ports")
            bad += 1

# 已拆分模块单文件行数上限（防止上帝文件回涨）
watched_prefixes = (
    "Sources/UI/Settings/SettingsWindowController",
    "Sources/UI/Overlay/Overlay",
    "Sources/UI/History/HistorySpotlight",
    "Sources/UI/History/HistoryCardView",
)
max_lines = 2200
for dp, _, fns in os.walk(os.path.join(root, "Sources/UI")):
    for fn in fns:
        if not fn.endswith(".swift"): continue
        fp = os.path.join(dp, fn)
        rel = os.path.relpath(fp, root)
        if rel.startswith(watched_prefixes):
            n = sum(1 for _ in open(fp, encoding="utf-8", errors="ignore"))
            if n > max_lines:
                print(f"  ✗ {rel} 行数回涨至 {n} 行（上限 {max_lines}），请继续按职责拆分")
                bad += 1

sys.exit(1 if bad else 0)
PY

if [ "$fail" -ne 0 ]; then
  echo "arch · 失败：架构或防腐守卫未通过（详见上）"
  exit 1
fi
echo "arch · ✓ Core $(find Sources/Core -name '*.swift' | wc -l | tr -d ' ') 个文件纯净，UI/兼容/棘轮/行数守卫全部通过"
