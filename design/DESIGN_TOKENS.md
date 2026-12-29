# Snapcut 设计 Token 规范与组件视觉契约

> **代码单一真源**：[`Sources/UI/DesignTokens.swift`](../Sources/UI/DesignTokens.swift)  
> **Web / 展示页样式表**：[`design/tokens.css`](tokens.css)  
> **HTML 展示页源码 & 渲染**：[`design/showcase/`](showcase/)（[`render.sh`](showcase/render.sh) 一键同步重渲全部配图）  
> **适用基线**：macOS 15.0+（含 macOS 26 Liquid Glass 原生适配），同步覆盖至 `v0.8.5.1`

<p align="center">
  <img src="design-tokens-specimen.png" width="900" alt="Snapcut Design Tokens 视觉标本总览" />
</p>

---

## 0. 北极星与四条设计铁律

**北极星：浮层即系统**——每一块浮层、面板与胶囊都应像 macOS 原生绘制，绝不出现拼贴式阴影或廉价发光。

1. **唯一强调色**：全产品唯一主色为 System Blue（亮 `#007AFF` / 暗 `#0A84FF`），禁止给选中态添加蓝色外发光（glow）；选中仅通过实心/柔和蓝底 + 清晰前景表达。
2. **玻璃材质严格分档，杜绝切屏闪跳**：常规浮层按五档配方取值；需恒定浅色的主操作条/内容窗禁用带 `tracksLuma` 自动变色的原生材质，统一走 `fixedLightCrystalBlur` 或 `frostedContentGlass`，确保深浅背景切屏 0 闪烁。
3. **8pt 空间栅格 + 连续曲率圆角**：全部间距落在 `4 / 8 / 12 / 16 / 20 / 24pt`；所有玻璃圆角采用 `.continuous` 超椭圆曲率，外投影由 `OuterShadowView` 双层光学影承担。
4. **物理克制动效**：严格遵循 Emil / Apple Craft 原则——**绝不对 UI 动效使用 `ease-in`**；入/退场与微反馈采用强缓出或临界阻尼曲线，不制造多余橡胶回弹。

---

## 1. 色彩系统

### 1.1 Accent（唯一强调色）

| Token | 亮色（Aqua） | 暗色（DarkAqua） | Swift 真源 (`DesignTokens.*`) | CSS 变量 (`tokens.css`) | 用途 |
| :--- | :--- | :--- | :--- | :--- | :--- |
| `accent` | `#007AFF` | `#0A84FF` | `.accent` | `--dt-accent` / `--dt-accent-dark` | 主动作、选中态、选区蓝框 |
| `accent.hover` | `#1F82FF` | `#2A94FF` | `.accentHover` | `--dt-accent-hover` | 主按钮悬停（+0.12 亮度） |
| `accent.press` | `#0062CC` | `#0060DF` | `.accentPress` | `--dt-accent-press` | 主按钮按下态 |
| `accent.soft` | `rgba(0,122,255,.12)` | `rgba(10,132,255,.16)` | `.accentSoft` | `--dt-accent-soft` | 选中 Tab 底、柔焦底、AI 按钮轻强调 |
| `accent.ring` | `rgba(0,122,255,.55)` | `rgba(10,132,255,.55)` | `.accentRing` | `--dt-accent-ring` | 热键录制态 `1.5pt` 外环 |

### 1.2 Status（语义状态色，仅表状态不做装饰）

| Token | 亮色 | 暗色 | Swift 真源 | CSS 变量 | 典型场景 |
| :--- | :--- | :--- | :--- | :--- | :--- |
| `status.ok` | `#28CD41` | `#30D158` | `.statusOK` | `--dt-ok` / `--dt-ok-dark` | 权限已授权、保存成功、滚动触底绿条 |
| `status.warn` | `#FF9500` | `#FF9F0A` | `.statusWarn` | `--dt-warn` / `--dt-warn-dark` | 权限缺失、降级回退、录屏卡顿告警 |
| `status.error` | `#FF3B30` | `#FF453A` | `.statusError` | `--dt-error` / `--dt-error-dark` | 录制边框、像素测距主轴、热键冲突、危险操作 |

### 1.3 Label（文字层级）

| Token | 亮色 | 暗色 | Swift 真源 | CSS 变量 |
| :--- | :--- | :--- | :--- | :--- |
| `label.1` | `rgba(0,0,0,.88)` | `rgba(255,255,255,.94)` | `.label1` | `--dt-label-1` / `--dt-dark-label-1` |
| `label.2` | `rgba(0,0,0,.56)` | `rgba(255,255,255,.64)` | `.label2` | `--dt-label-2` / `--dt-dark-label-2` |
| `label.3` | `rgba(0,0,0,.36)` | `rgba(255,255,255,.40)` | `.label3` | `--dt-label-3` / `--dt-dark-label-3` |
| `label.onAccent` | `#FFFFFF` | `#FFFFFF` | `.labelOnAccent` | `--dt-label-on-accent` |

### 1.4 线、填充与特殊表面色

| Token | 亮色 | 暗色 | Swift 真源 | 用途 |
| :--- | :--- | :--- | :--- | :--- |
| `hair` | `rgba(0,0,0,.10)` | `rgba(255,255,255,.12)` | `.hair` | `0.5pt` 内部分隔线 |
| `stroke` | `rgba(0,0,0,.12)` | `rgba(255,255,255,.14)` | `.stroke` | `0.5pt` 通用容器描边 |
| `settings.cardStroke` | `rgba(0,0,0,.08)` | `rgba(255,255,255,.10)` | `Settings.cardStroke` | 设置分组卡轻描边（区域感非硬盒子） |
| `fill` | `rgba(120,120,128,.12)` | `rgba(120,120,128,.24)` | `.fill` | 输入框 / 下拉 / 次级按钮填充底 |
| `fill.hover` | `rgba(120,120,128,.20)` | `rgba(120,120,128,.36)` | `.fillHover` | 图标按钮 / 行项悬停底 |
| `fill.press` | `rgba(120,120,128,.28)` | `rgba(120,120,128,.46)` | `.fillPress` | 按下态填充底 |
| `fill.kbd` | `rgba(0,0,0,.06)` | `rgba(255,255,255,.07)` | `.fillKbd` | 快捷键键帽胶囊底 |
| `fill.card` | `rgba(0,0,0,.04)` | `rgba(255,255,255,.045)` | `.fillCard` | 设置分组卡与窗底层次差 |
| `capsuleDark` | `rgba(24,24,27,.62)` | `rgba(24,24,27,.62)` | `.capsuleDark` | 选区尺寸角标 / 贴图 HUD 读数 |
| `trayPopoverFill` | `rgba(247,247,250,.94)` | `rgba(28,28,33,.92)` | `.trayPopoverFill` | 托盘快捷面板纯 GPU 单层底（无 `CABackdropLayer` 分层） |
| **标注 5 色板** | `#FF3B30` · `#007AFF` · `#FFCC00` · `#1C1C1E` · `#FFFFFF` | 同左 | 编辑器色板常量 | 箭头 / 矩形 / 椭圆 / 文字 / 序号标注 |

---

## 2. 玻璃材质五档配方（`DesignTokens.Mat`）

| 档位 | Swift 配方 | 外观锚定 | 描边 / 面纱 | 适用场景 |
| :--- | :--- | :--- | :--- | :--- |
| **1 · HUD 暗玻璃** | `glass(material: .hudWindow)` | 窗口钉 `.darkAqua` | `0.5pt stroke` + 顶缘 `inset.hi (α .14)` | Toast 通知、Tooltip、滚动采集 HUD、组框徽标 |
| **2 · 跟随卡片** | `glass(material: .hudWindow)` | 跟随系统外观 | `0.5pt stroke` + 顶缘 `inset.hi (.14 / .55)` | 首次引导卡、独立卡片窗 |
| **3 · 窗体磨砂** | `glass(material: .sidebar)` | 跟随系统外观 | 无硬外框（系统窗口圆角） | 设置窗全窗衬底（避免 `.underWindowBackground` 在透明窗失效） |
| **4 · 恒定浅色高晶玻璃** | `fixedLightCrystalBlur(cornerRadius:tintAlpha:)` | 钉 `.aqua` + `.menu` | **0px 边框** + 纯白提亮面纱（工具栏 `0.08` / QR 浮条 `0.16`） | 主标注工具栏、录屏控制条、二维码悬停快捷浮条 |
| **5 · 均衡磨砂内容窗** | `frostedContentGlass(cornerRadius:tintAlpha:)` | 钉 `.aqua` + `.popover` | `0.75pt` 白 `.76` 描边 + 冷白面纱 `0.36` | 视觉记忆 Spotlight、OCR / 离线翻译面板、滚动长图预览卡 |

- **macOS 26 原生容器**：`Mat.liquidGlass(cornerRadius:style:tintColor:)` 在 macOS 26+ 使用 `NSGlassEffectView`（子视图必须放进 `contentView`），macOS 15 自动回落 `AdaptiveGlassView`。
- **9-slice 连续圆角蒙版**：`Mat.roundedMaskImage(cornerRadius:)` 使用 `RoundedRectangle(style: .continuous)` 裁剪 `NSVisualEffectView.maskImage`，彻底消除系统亮/暗色下的四角白块与晕边。
- **顶缘镜面高光（`Inset.installHighlight`）**：`1pt` 横向渐变层（`locations: [0, 0.12, 0.88, 1]`），暗外观白 `α .14` / 亮外观白 `α .55`；实心 Accent 控件取 `strongAlpha = 0.18`。

---

## 3. 双层光学投影（`OuterShadowView` & `DesignTokens.Shadow`）

为绕开 AppKit 对子视图 `shadowOpacity` 清零的限制并贴近原生 Liquid Glass 光学层次，浮层使用 `OuterShadowView` 独立承载「紧贴接触影 + 柔散环境影」，并以 `.evenOdd` 蒙版把玻璃内部 100% 镂空。

| 档位 (`OuterShadowView.Spec`) | 接触影 `(radius, offsetY, α亮/α暗)` | 环境影 `(radius, offsetY, inset, α亮/α暗)` | 适用界面 |
| :--- | :--- | :--- | :--- |
| `.toolbar` | `r 1.2, y -0.5, .34 / .54` | `r 8.5, y -3.0, inset(1.5,1.0), .18 / .34` | 标注工具栏、录屏控制条、QR 快捷浮条 |
| `.pill` | `r 1.1, y -0.5, .32 / .52` | `r 6.5, y -2.5, inset(1.0,0.8), .17 / .32` | 轻量悬浮胶囊、二级属性浮条 |
| `.spotlight` | `r 1.3, y -0.5, .32 / .54` | `r 12.0, y -5.0, inset(2.0,1.5), .20 / .38` | 视觉记忆、OCR/翻译窗、滚动预览卡 |
| `.popover` | `r 1.1, y -0.5, .20 / .46` | `r 11.5, y -5.0, inset(2.0,1.5), .17 / .36` | 菜单栏控制中心（非对称留白 上10/左右18/下26） |

其他投影常量：`Shadow.float`（接触 `r4/y-1/α.14` + 环境 `r24/y-10/α.22`）、`Shadow.card`（`r16/y-6/α.24`）、`Shadow.knob`（`r3/y-1/α.45`）。

---

## 4. 圆角阶、8pt 栅格与工具栏同心度量

### 4.1 圆角（`DesignTokens.Radius`）

| Token | pt | 用途 |
| :--- | :---: | :--- |
| `r.xs` | `4` | 徽标内元素、微状态点 |
| `r.kbd` | `5` | 快捷键键帽胶囊 |
| `r.sm` | `6` | 缩略图、输入框、下拉框 |
| `r.md` / `assemble` | `7` | `28pt` 图标按钮、拼贴「合成」按钮 |
| `primaryButton` | `8` | 引导卡主按钮 |
| `hudSmall` | `9` | 滚动采集小 HUD |
| `r.lg` | `10` | 设置分组卡、纯文案 Toast |
| `badge` | `11` | `22pt` 高胶囊徽标、二维码悬停浮条 |
| `collageFrame` | `12` | 磁吸拼贴组框 |
| `r.xl` | `14` | 常规工具栏、图片 Toast、菜单栏控制中心 |
| `r.xxl` | `16` | 引导卡、大号工具栏、滚动预览卡 |

### 4.2 间距（`DesignTokens.Spacing`）
`s1 = 4pt` · `s2 = 8pt` · `s3 = 12pt` · `s4 = 16pt` · `s5 = 20pt` · `s6 = 24pt`。

### 4.3 工具栏三档同心圆角（`DesignTokens.Toolbar.Metrics`）

| 档位 | 按钮边长 | 图标字号 | 容器内边距 `(H/V)` | 总高 | 外圆角 | 内胶囊圆角 | 色点边长 |
| :--- | :---: | :---: | :---: | :---: | :---: | :---: | :---: |
| `compact` | `30pt` | `15.5pt` | `10 / 7pt` | `44pt` | `12pt` | `7pt` | `13pt` |
| `regular` | `36pt` | `17.5pt` | `12 / 7pt` | `50pt` | `14pt` | `8.5pt` | `15pt` |
| `large` | `42pt` | `20.0pt` | `14 / 8pt` | `58pt` | `16pt` | `10pt` | `17pt` |

---

## 5. 字阶与控件尺寸

| 字阶 (`DesignTokens.Font`) | 规格 | 用途 |
| :--- | :--- | :--- |
| `title` | `15pt / semibold` | 引导卡标题、拼贴窗标题 |
| `head` | `13pt / semibold` | Toast 主文、分组主行 |
| `body` | `13pt / regular` | 设置项正文、面板内容 |
| `note` / `noteSemibold` | `11pt / regular & semibold` | 辅助说明、尺寸行、分组标题 |
| `caption` | `10.5pt / medium` | 徽标、Tooltip、选区尺寸角标 |
| `kbd` | `11pt / medium` | 键帽胶囊、热键录制器 |
| `monoDigit(size)` | `monospacedDigitSystemFont` | 一切数字/尺寸/倒计时/耗时（强制 `tabular-nums`） |

核心控件尺寸（`DesignTokens.Control`）：`ctl.h = 28pt` · `ctl.hSm = 22pt` · `ctl.hLg = 34pt` · `iconS = 16pt` · `recorderMinWidth = 96pt` · `slider = 76×20pt`。

---

## 6. 动效曲线与触觉反馈（`DesignTokens.Motion` & `TactilePress`）

| Token | 时长 | 曲线 / 行为 | 用途 |
| :--- | :---: | :--- | :--- |
| `easeOutStrong` | — | `cubic-bezier(0.23, 1, 0.32, 1)` | 入场、退场、微反馈首选（起步即响应） |
| `easeInOutStrong` | — | `cubic-bezier(0.77, 0, 0.175, 1)` | 屏内位移与形变 |
| `springTimingFunction` | `0.22s` | `cubic-bezier(0.22, 1, 0.36, 1)` | 临界阻尼工具栏 / 浮层落位（无廉价回弹） |
| `enter` / `enterCenter` | `0.22s` / `0.24s` | 上升 `8pt` + `scale(0.97/0.96 → 1)` + 淡入 | 贴边浮层 / 居中引导卡入场 |
| `exit` | `0.14s` | `easeOutStrong` + 下沉 `4pt` + `scale(→ 0.97)` + 淡出 | 一切退场（严禁 `ease-in` 拖尾或 `orderOut` 硬切） |
| `press` (`TactilePress`) | `0.12s` | `easeOutStrong` + 中心锚点 `scale(0.97)` | 按钮按压微触觉反馈 |
| `hover` / `crossfade` | `0.14s` / `0.15s` | `ease-out`（不位移） | 悬停底色切换 / 设置 Tab 交叉淡化 |
| `pulse` | `1.6s` | `ease-in-out` 往复 `α .35 ↔ .70` | 滚动采集边缘光晕 |

---

## 7. 核心组件 1:1 视觉契约速查

| 组件 | 真源路径 | 关键视觉不变量 |
| :--- | :--- | :--- |
| **标注主工具栏** | `Sources/UI/Editor/ToolbarPanel.swift` | `fixedLightCrystalBlur(tintAlpha: 0.08)`（0px 边框）+ `OuterShadowView(.toolbar)`；4 组纯 SF Symbols；「发给 AI」与主动作「复制」右置；上方 `10pt` 深色 `ToolbarTooltipWindow` |
| **智能光圈与选区** | `Sources/UI/Overlay/OverlayView+Rendering.swift` | 4 块 `rgba(0,0,0,.32)` 蒙层 + `1.5pt #007AFF` 边框 + 8 个 `10pt` 白色圆柄；悬停框选形变全交 WindowServer 120Hz 硬件 `CABasicAnimation`；左上深胶囊标明元素类型与尺寸 |
| **二维码悬停快捷浮条** | `Sources/UI/Overlay/OverlayQRQuickActionView.swift` | `38pt` 单行浅色液态玻璃胶囊（`r = 11pt`，`fixedLightCrystalBlur(tintAlpha: 0.16)`，`shadowPadding = 18pt`）：`[qrcode.viewfinder] 截断载荷 | [复制] [打开链接]`；仅 `http`/`https`/`mailto` 展示「打开链接」；支持光标跨缝桥接保活，动作静默无快门音 |
| **像素测距标尺 (`⌃`)** | `Sources/UI/Overlay/OverlayView+Rendering.swift` | 主轴实线 `#FF3B30` + T 型端帽 + 红胶囊读数（白描边）；次轴虚线 `rgba(255,59,48,.32)` + 深玻璃读数；`4×4` 白心红边锚点 |
| **离线翻译 (`⌘L`)** | `Sources/Adapters/OCR/OCRResultPanel.swift` | 在 `.aqua` 均衡磨砂 `OCRResultPanel` 内原地切为译文，顶部提示 `识别结果 → 译文`，底部 `语言对 · ⌘L 回原文` + 蓝柔底「原文」按钮 + 蓝实心「复制译文」 |
| **双屏录屏 & 控制条** | `Sources/UI/Recording/RecordingControlBar.swift` | 录制期无暗蒙层，4 边外置 `3pt rgba(255,59,48,.92)` 零内侵边框；浅色高晶控制条支持单/双屏切换与录制态紧凑胶囊（呼吸红点 + 计时 + 音浪 + 停止） |
| **滚动长图预览卡** | `Sources/UI/Scroll/ScrollPreviewPanel.swift` | 触底 2pt 绿条自动合成 → `.aqua` 均衡磨砂浮卡（`r = 16pt`），展示来源/尺寸/屏数与蓝色「AI 分 N 段」徽标，右下提供「发给 AI `⌘↩`」与实心蓝「复制」 |
| **录屏完成通知卡** | `Sources/UI/Notification/CaptureToast.swift` | 暗 HUD 玻璃直接展开完整操作卡：`42×42` 缩略图 + `MP4/GIF` 徽标 + 文件名与元信息 + 底部常显 4 胶囊（`复制文件` 蓝、`访达`、`复制路径`、`丢弃` 红），支持直接拖出视频 |
| **录屏诊断分镜图** | `Sources/Adapters/Recording/VideoStoryboardGenerator.swift` | `#181A1F` 画布 + 顶栏琥珀色卡顿告警条（`#34220C` / `#FFB340`）+ `#101216` 等宽帧头 + 同心双环点击准星（外白内红）与双击双环 / 拖拽路径箭头 |
| **AI 省流审计卡** | `Sources/UI/Settings/AISavingsAuditCardView.swift` | `.aqua` 浅磨砂卡 + 双层 `GlassSegmentedControl`（`全部\|图片\|录屏` × `今日\|近 7 天\|累计`）+ 双主指标（已省视觉 Token / 传输体积）+ `7pt` 实发/截省进度条 |
| **菜单栏控制中心** | `Sources/UI/Tray/TrayMenu.swift` | `300pt` 宽纯 GPU 单层刚体面板（`trayPopoverFill`，`r = 14pt`）+ `OuterShadowView(.popover)`；2×2 高频磁贴 + 视觉记忆/延时/视频裁剪次级行 + 底部设置与退出 |

---

## 8. 维护约定与已沉淀的 macOS 26 避坑病例

- **同步顺序**：调整任意颜色、圆角、投影或动效时，先修改 [`Sources/UI/DesignTokens.swift`](../Sources/UI/DesignTokens.swift)，再同步更新本文件与 [`design/tokens.css`](tokens.css)。
- **避坑 1（`tracksLuma` 闪跳）**：macOS 26 原生 `NSGlassEffectView` 内部 `CABackdropLayer.tracksLuma = 1` 在切换深色 IDE 时会首帧跳色；恒定浅色条必须使用 `fixedLightCrystalBlur`。
- **避坑 2（`.underWindowBackground` 失效）**：透明无不透明背景窗体上 `.underWindowBackground` 在 macOS 26 会穿透底层文字；设置类窗体统一改用 `.sidebar`。
- **避坑 3（四角白边与阴影清零）**：`NSVisualEffectView` 必须绑定 `Mat.roundedMaskImage(cornerRadius:)` 裁连续圆角；玻璃外投影一律通过独立子层 `OuterShadowView` 绘制。
