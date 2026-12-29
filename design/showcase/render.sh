#!/usr/bin/env bash
# 基于 design/tokens.css 批量将 design/showcase/*.html 渲染为 1.5× Retina PNG
# 用法：bash design/showcase/render.sh
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/../.." && pwd)"
SHOWCASE_DIR="$ROOT_DIR/design/showcase"
CHROME="${CHROME:-/Applications/Google Chrome.app/Contents/MacOS/Google Chrome}"

if [ ! -x "$CHROME" ]; then
  echo "error: Chrome not found at $CHROME (set CHROME env var to override)" >&2
  exit 1
fi

render_one() {
  local html="$1"
  local out="$2"
  local size="$3"
  mkdir -p "$(dirname "$out")"
  "$CHROME" \
    --headless=new \
    --screenshot="$out" \
    --window-size="$size" \
    --force-device-scale-factor=1.5 \
    --hide-scrollbars \
    --virtual-time-budget=2500 \
    "file://$html" >/dev/null 2>&1
  local kb
  kb="$(du -h "$out" | awk '{print $1}')"
  echo "✓ $(basename "$html") -> ${out#"$ROOT_DIR/"} (${size} @1.5x, ${kb})"
}

render_one "$SHOWCASE_DIR/00-design-tokens.html"     "$ROOT_DIR/design/design-tokens-specimen.png"    "1680,1120"
render_one "$SHOWCASE_DIR/01-hero.html"              "$ROOT_DIR/docs/assets/showcase-hero.png"        "1680,900"
render_one "$SHOWCASE_DIR/02-ai-mcp-funnel.html"     "$ROOT_DIR/docs/assets/showcase-ai-mcp.png"      "1680,960"
render_one "$SHOWCASE_DIR/03-voice-desktop-grab.html" "$ROOT_DIR/docs/assets/showcase-voice-grab.png" "1680,960"
render_one "$SHOWCASE_DIR/04-native-workbench.html"  "$ROOT_DIR/docs/assets/showcase-workbench.png"   "1680,1040"
