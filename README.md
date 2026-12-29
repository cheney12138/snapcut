<div align="center">

<img src="docs/assets/app-icon.png" width="96" height="96" alt="Snapcut" />

# Snapcut

**为 macOS 15+ 打造的纯离线原生截图、录屏与 AI 视觉工作台**  
纯 Swift 6 + AppKit · 液态玻璃原生交互 · 本地只读 MCP · 边录边说离线转写 · 100% 离线零账号

[![macOS](https://img.shields.io/badge/macOS-15.0%2B-007AFF?style=flat-square&logo=apple&logoColor=white)](https://github.com/cheney12138/snapcut/releases/latest)
[![Release](https://img.shields.io/github/v/release/cheney12138/snapcut?style=flat-square&label=Latest&color=30D158)](https://github.com/cheney12138/snapcut/releases/latest)
[![Offline](https://img.shields.io/badge/Privacy-100%25%20Offline-5856D6?style=flat-square)](#安装与使用须知)
[![MCP](https://img.shields.io/badge/MCP-Local%20Read--Only-0A84FF?style=flat-square)](#面向-coding-agent-的-ai-视觉工作台)

[**下载最新 DMG**](https://github.com/cheney12138/snapcut/releases/latest) · [**AI 工作流与 MCP**](#面向-coding-agent-的-ai-视觉工作台) · [**交互演示页**](docs/index.html) · [**安装须知**](#安装与使用须知) · [**设计 Token**](design/DESIGN_TOKENS.md) · [**更新日志**](CHANGELOG.md)

<br />

<img src="docs/assets/demo-hero.gif" width="840" alt="Snapcut 全流程功能速览" />

</div>

---

## 面向 Coding Agent 的 AI 视觉工作台

Snapcut 不内置聊天套壳、不要求填写 API Key、不上传任何画面，而是把你日常的截图与录屏，变成 **Claude Code / Cursor / Antigravity / Codex / Pi Agent / Windsurf** 等 Agent 低消耗、零污染、可精准定位的本地视觉上下文。

### 1. 一键直发 AI（`⌘↩`）与按宿主自动瘦身
- **智能脱敏 + 直发不污染剪贴板**：编辑态、贴图、磁吸拼贴组及滚动长图均可按 `⌘↩` 一键送入当前 AI 宿主（自动兼容 GUI 贴图与 TUI 终端纯路径），默认自动还原原剪贴板且不污染第三方剪贴板历史；右键或 `⌥⌘↩` 可随时切换目标宿主与档位。
- **按目标自动压图瘦身**：开启后，常规复制/拖拽发给 AI 宿主时自动按「标准 `1568px` / 极省 `1024px`」降采样瘦身（超长竖图自动分段防压扁糊字），而发往微信、飞书、设计工具等非 Agent 应用始终保留 **100% 无损原图**。
- **离线省流审计仪表盘**：设置 →「AI 工作流」内置图片 / 录屏双维度离线审计卡，按今日 / 近 7 天 / 累计统计实测节省的视觉 Token 与传输体积。

### 2. 本地只读 `snapcut-mcp`（三层零浪费漏斗）
内置独立签名 Helper 与防路径漂移入口 `~/.local/bin/snapcut-mcp`，在「设置 → AI 工作流」支持 **一键接入 / 移除 6 大 AI 客户端**（Claude Code、Cursor、Antigravity、Codex、Pi Agent、Windsurf），并自动同步轻量触发 Skill。

遵循 **过滤 → 0 视觉 Token 读文/诊断 → 按需取像素** 的三层漏斗，避免直接把 4K 原图或整段录屏砸进上下文：

| MCP 工具 | 视觉 Token | 核心能力 |
| :--- | :---: | :--- |
| `list_captures` | **0** | 按时间窗（`since_minutes`）、来源 App、是否含文字/标注/星标与游标分页检索最近截图和录屏，自动透出标注文字与页面 URL 线索 |
| `search_visual_memory` | **0** | 跨 OCR 全文、用户标注、窗口标题与**录屏口述转写**关键词秒搜历史记录 |
| `read_capture_text` | **0** | 读截图全文 OCR、标注框内文字与 **Desktop Grab 语义上下文**；对 `.mp4/.mov/.m4v/.gif`（支持直接传本地 `file_path`）执行端侧逐帧运动与卡顿/冻结诊断、点击/双击/拖拽/热键时间轴及**时间对齐口述转写** |
| `get_recording_storyboard` | 按需 | 仅在确需看画面时生成关键帧诊断分镜，支持活跃变化区自动裁剪（`auto_crop` / `suggested_crop_roi`）、局部时间窗密采样（`dense`）、点击/双击/拖拽箭头标注并附带对应时间段口述 |
| `get_capture_image` | 按需 | 按需读取脱敏成品图或原图（支持 `id="latest"` 搭配过滤条件一步直达） |
| `crop_capture` | 按需 | 按归一化坐标只切取局部高分辨率区域，避免重复传输整张屏幕 |
| `request_user_capture` | 按需 | 由 Agent 发起捕获请求，经用户手动框选或录屏确认后再返回结果 |

### 3. 「边录边说」端侧离线语音转写
- **口述复现 Bug，零打字、零聊天框污染**：录屏开启麦克风时通过独立隔离音轨收录人声，结束录制后自动调用 macOS 原生端侧 `SpeechTranscriber` 全离线转写为带精确秒级时间戳的 `<id>.transcript.json`（无需额外下载模型）。
- **只丢路径，AI 自动对齐声画**：把录屏 `.mp4` 路径发给 AI 后，Agent 通过 `read_capture_text(file_path=...)` 一次拿到「画面卡顿/冻结定位 + 交互事件时间轴 + 对应秒数口述内容」，视觉记忆库也支持直接按口述关键词反查录屏。

### 4. 「Desktop Grab」零污染截图语义上下文
- **帮 Coding Agent 快速定位路由与组件**：截图确认瞬间在后台队列（≤120ms 预算，零主线程阻塞、零 120Hz 悬停影响）异步抓取来源页面 URL 与选区内高信号 UI 控件角色/标识（支持 Web `AXDOMIdentifier` 与原生 `AXIdentifier`），随记录保存并在 MCP 中自动透出。
- **严格隐私红线**：绝不读取任何密码框（`AXSecureTextField`）或普通输入框内容；自动剥离 URL 凭据并将 query/fragment 中的 `token` / `key` / `secret` / `auth` / `session` 等敏感参数脱敏为 `[REDACTED]`。

---

## 核心截图、标注与录屏能力

### 1. 120Hz 智能框选、二维码快捷浮条、像素测距与可编辑标注
- **WindowServer 120Hz 硬件级丝滑框选**：自动识别窗口、表格、控件与光学二维码边界，悬停形变全交 Core Animation 渲染服务端硬件插值；像素级放大镜一键取色。
- **二维码悬停液态玻璃快捷浮条**：悬停识别到二维码时，在选区正下方即时浮现单行 38pt 浅色液态玻璃胶囊，一键静默「复制」或「打开链接」，无需落框导出。
- **像素测距与隐私脱敏**：编辑态按住 `⌃` 开启双轴像素测距标尺（单击可落标）；支持马赛克/模糊打码、敏感信息一键脱敏 `⇧M`（支持自定义敏感词与白名单胶囊标签）、箭头、矩形、椭圆、文字、序号、聚光灯、`⌘D` 复刻标注与 `⌘Z` 步步可撤。

<p align="center">
  <img src="docs/assets/demo-annotate.gif" width="780" alt="智能选区取色与快速标注" />
</p>

### 2. 桌面贴图、Vision 逐字划词与端侧离线翻译（`⌘L`）
悬浮贴图支持缩放、半透明对照（`⌥+滚轮` / `D` 50% 对比）与原地无损再标注（`E`）；按 `T` 开启 Vision 逐字划词（代码与日志双击精准选纯数字与标识符，不带引号）；按 `⌘L` 调用 macOS 原生端侧翻译引擎原地对照翻译并一键复制译文。

<p align="center">
  <img src="docs/assets/demo-pin.gif" width="780" alt="桌面贴图逐字划词与半透明对照" />
</p>

### 3. 多图磁吸拼贴 & 跨图连线标注
多张桌面贴图靠近自动磁吸成组，一键合并拼图并在同一画布中完成序号标号与跨图箭头连线；拼贴组同样支持 `⌘↩` 直接整组发给 AI，设计稿对比与评审反馈一步到位。

<p align="center">
  <img src="docs/assets/demo-collage.gif" width="780" alt="多图磁吸拼贴与跨图标注" />
</p>

### 4. 滚动长图预览浮卡 & 结构化表格 OCR
60fps 流式拼接长文档，触底自动弹出浅色磨砂预览浮卡并支持一键复制/贴图/标注/发给 AI（超长竖图发 AI 自动按可读比例分段）；框选任意数据表格按 `O` 离线识别，一键切换并复制真表格排版（粘贴到飞书/Notion 还原表格）、TSV（`⌘T`）或标准 Markdown。

<p align="center">
  <img src="docs/assets/demo-scroll-ocr.gif" width="780" alt="滚动长图拼接与结构化表格 OCR" />
</p>

### 5. 右下角通知与贴图「即拖即插」
截图复制与录屏结束后可直接从右下角悬浮通知或桌面贴图左上角拖入文档/聊天框，内置 `CoreDrag` 双层自愈防卡死；拖入已启用 AI 宿主时自动瘦身，拖入聊天/文档工具保持原图无损。

<p align="center">
  <img src="docs/assets/demo-drag.gif" width="780" alt="右下角通知与桌面贴图直接拖出" />
</p>

### 6. 原生级双屏录屏、实时激光笔画板与 120Hz 视觉记忆库（`⌥⌘V`）
- **追平系统原生帧率的录屏引擎**：WindowServer 零排除硬件快路径消除指针延迟与掉帧，支持**双屏同时录制拼接单 MP4**、5 秒分片防断电损毁、点击涟漪、按键浮标、系统声与麦克风混音（同步驱动边录边说转写）、0ms 后台异步导出及纯 Swift 差分高压缩 GIF89a 编码。
- **MP4 录屏实时画板与本地视频后处理**：录制中按 `⌥D` 呼出实时画板（无留痕彗星激光笔 + 画笔/箭头/矩形，控制条与边框 100% 不入镜）；预览窗支持无损裁剪、三档压缩、`0.5×–2×` 变速不变调导出、抽帧与转 GIF，也可从菜单栏打开任意本地 `.mp4/.mov` 裁剪转 GIF。
- **120Hz 虚拟化视觉记忆库**：可视化网格支持按关键词、来源 App、星标、录屏分类与口述内容秒搜即用，拖拽入框后自动收起；空闲常驻内存压至 **~19 MB**（0% CPU），并内置空闲零开销脱敏黑匣子日志供问题排查一键导出。

<p align="center">
  <img src="docs/assets/demo-record-history.gif" width="780" alt="区域录屏与视觉记忆秒搜" />
</p>

---

## 安装与使用须知

### 系统要求
- **macOS 15.0+**（适配 macOS 26 Liquid Glass）· **Apple Silicon（`arm64`）**

> [!IMPORTANT]
> **首次安装前注意两件事**
>
> 1. **首次打开如提示「无法验证开发者 / 已损坏」**：  
>    Snapcut 为个人开源项目，使用固定自签证书签名（确保升级后权限不失效），未接入 Apple Developer 付费公证。拖入「应用程序」后在终端执行一行即可：
>    ```bash
>    xattr -cr /Applications/Snapcut.app
>    ```
>    也可在「系统设置 → 隐私与安全性」底部点「仍要打开」。
> 2. **芯片架构**：  
>    Releases 预编译包面向 **Apple Silicon（M 系列）**。Intel Mac 用户可自行构建通用包（`MCAK_ARCHS="arm64 x86_64" mcak release <版本>`）或提 [Issue](https://github.com/cheney12138/snapcut/issues/new)。

### 快速开始
1. 前往 [Releases](https://github.com/cheney12138/snapcut/releases/latest) 下载最新 `Snapcut-*.dmg`，拖入 `Applications` 启动。
2. 按首次引导开启 **屏幕录制权限**（必需）；如需控件级智能框选、Desktop Grab 与录屏按键浮标，可按需开启 **辅助功能权限**；如需「边录边说」离线语音转写，录屏开麦时按需授予 **麦克风权限**。
3. 如使用 Claude Code / Cursor / Antigravity / Codex 等工具，打开「设置 → AI 工作流」即可一键接入本地 `snapcut-mcp`。
4. 内置 Sparkle 2 更新检查，有新版本时**非模态浮窗确认后安装**；遇到问题可在「设置 → 关于」一键导出脱敏诊断日志或提交 Issue。

---

<details>
<summary><strong>常用快捷键（默认配置，均可在设置中自定义）</strong></summary>

| 场景 | 快捷键 |
| :--- | :--- |
| 全局操作 | `⌘⇧A` 区域截图 · `⌘⇧S` 全屏截图 · `⌥⌘R` 录视频 · `⌥⌘G` 录 GIF · `⌥⌘V` 视觉记忆库 · `⌥⌘P` 隐藏/恢复全部贴图 · `⌥⌘H` 光标菜单 |
| 编辑画布 | `1`–`8` 切换标注工具 · `⌃` 像素测距标尺 · `⇧M` 一键脱敏 · `⌘D` 复刻标注 · `S` 滚动长图 · `O` 取字 · `⌘T` 复制表格 TSV · `⌘L` 离线翻译 · `P` 贴图 · `⌘↩` 发给 AI · `Return` 复制 · `⌘S` 保存 · `⌘W` / `Esc` 退出 |
| 录屏运行中 | `⌘↩` 停止并保存 · `⌥P` 暂停/继续 · `⌥D` 实时激光笔/画板（`1`–`4` 切工具、`⌥X` 清屏） |
| 桌面贴图 | `E` 原地标注 · `T` 逐字划词 · `⌘L` 离线翻译 · `D` 50% 对比 · `⌘↩` 发给 AI · `⌥/⇧+滚轮` 或 `[` `]` 调透明度 · `⌃+拖拽` 拖出文件 · `⌘W` 关单张 · `⇧⌘W` 关整组 |

</details>

<details>
<summary><strong>从源码构建与工程文档</strong></summary>

需要 Xcode 16+（Swift 6）与 `xcodegen`（`brew install xcodegen`）：

```bash
git clone https://github.com/cheney12138/snapcut.git
cd snapcut
mcak dev                  # 或 make dev && open build/Snapcut.app
bash scripts/test-all.sh  # 运行架构守卫与全量 35 套自动化测试
```

- **设计体系与 Token**：[`design/DESIGN_TOKENS.md`](design/DESIGN_TOKENS.md) · [`design/tokens.css`](design/tokens.css) · [`Sources/UI/DesignTokens.swift`](Sources/UI/DesignTokens.swift)
- **六边形架构规范**：[`docs/05-architecture-hexagonal.md`](docs/05-architecture-hexagonal.md) · [`AGENTS.md`](AGENTS.md)

</details>

---

[更新日志](CHANGELOG.md) · [设计 Token 规范](design/DESIGN_TOKENS.md) · [反馈问题 / 提建议](https://github.com/cheney12138/snapcut/issues/new)
