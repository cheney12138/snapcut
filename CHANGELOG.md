# Snapcut Changelog

本文件记录 Snapcut 的所有重要功能演进、体验打磨与缺陷修复，按时间倒序归档，便于回溯决策脉络与定位代码改动。  
规划中的下一阶段需求与代码级任务拆解见：[docs/12-v0.7-roadmap-design.md](docs/12-v0.7-roadmap-design.md)（v0.6.2–v0.7）· [docs/11-v0.5-m6-m7-design.md](docs/11-v0.5-m6-m7-design.md)（v0.5）· [docs/10-v0.4-roadmap-design.md](docs/10-v0.4-roadmap-design.md)（v0.4）。

---

## [0.8.5.1] — 2026-12-27（智能框选二维码悬停液态玻璃快捷浮条）

本补丁版本为智能框选补齐二维码快捷动作能力：悬停命中二维码时无需落框导出，即可在选区下方一键复制内容或直接打开链接。

### 二维码智能框选快捷浮条（`snapcut-mcp 0.8.5.1`）
- **单行 38pt 浅色液态玻璃胶囊**：按 `F1` 悬停命中二维码时，在光圈下方即时浮现单行胶囊（`[图标] 内容预览 | [复制] [打开链接]`），仅对 `http`/`https`/`mailto` 链接展示「打开链接」按钮，并支持光标跨缝移入浮条的桥接保活与点击透传防护。
- **零额外视觉扫描开销 & 静默轻量动作**：直接复用 `VNBarcodeObservation` 识别载荷透传至 `SmartSelectionModel` 并在候选去重合并时完整保留，不增加悬停 Vision 耗时；复制与打开链接保持静默，不触发截图快门音效。

---

## [0.8.5] — 2026-12-27（边录边说离线转写、Desktop Grab 语义上下文、录屏追平原生性能与视觉记忆 120Hz 虚拟化）

本版本围绕「面向 Coding Agent 的零污染多模态上下文」与「极致原生流畅度」双线升级：新增录屏离线「边录边说」转写与截图「Desktop Grab」语义定位线索，全部走本地 `snapcut-mcp` 零输入污染交付；录屏底层打通 WindowServer 零排除硬件快路径追平系统原生 `⌘⇧5` 帧率；视觉记忆升级 120Hz 可视区虚拟化与反闪烁首屏。

### 「边录边说」离线语音转写 & `snapcut-mcp 0.8.5`
- **零打字、零输入污染的 Bug 复现流**：录屏开启麦克风时同步通过独立隔离音轨采集人声，结束后借助 macOS 原生端侧 `SpeechTranscriber` 全离线转写为带精确秒级时间戳的文字并落盘为 `<id>.transcript.json`（不向聊天输入框塞任何多余文本）。
- **一站式零视觉 Token 读录屏**：把 `.mp4` 路径发给 AI 后，Agent 调用 `read_capture_text(file_path=...)` 即可一次性拿到「画面运动与卡顿诊断 + 点击/热键语义时间轴 + 时间对齐口述转写」；调用 `get_recording_storyboard` 时自动附带所选时间窗内的口述片段，历史视觉记忆亦支持直接检索录屏口述内容。
- **录屏运动诊断升级**：优化活跃变化区域（Active BBox）在全屏/大面积动态下的运动密度聚类降级（`suggested_crop_roi`），强化点击/双击/拖拽与快捷键语义时间轴展示。

### 「Desktop Grab」零污染截图语义上下文
- **截图自动附带 UI 定位线索**：框选截图确认瞬间在 `AXElementProber` 专用后台队列异步抓取来源页面 URL 与选区内高信号控件角色/标识（支持 Web `AXDOMIdentifier` 与原生 `AXIdentifier`，总预算 ≤120ms、零主线程阻塞、零 120Hz 悬停热路径污染），随历史落盘为 `<id>.context.json`（随记录删除/淘汰自动清理）。
- **严格隐私红线**：绝不读取任何密码框（`AXSecureTextField`）或普通输入框的 `AXValue`；自动剥离 URL 凭据并将 query/fragment 中 `token` / `key` / `secret` / `auth` / `session` 等敏感参数脱敏为 `[REDACTED]`；无有效线索时静默跳过零落盘噪声。
- **全通道 MCP 透出**：`list_captures` 与 `search_visual_memory` 透出脱敏 `page_url` 与 `ui_control_count`；`read_capture_text`、`get_capture_image`、`crop_capture` 自动附带紧凑 `desktop_grab_context` 线索块，帮 Coding Agent 快速定位页面路由与对应组件。

### 录屏性能追平系统原生 `⌘⇧5` & 视觉记忆 120Hz 重构
- **WindowServer 硬件零排除快路径（`fastPathEmpty`）**：引入录制前自身窗口实时可见性快照与幽灵窗过滤（并全仓统一 `CGWindowID(exactly:)` 防止 `NSNotFound` 溢出），控制条未落入录屏选区时自动走 `SCContentFilter(excludingWindows: [])` 硬件直拷快路径，彻底消除录制液态玻璃等复杂窗口时的指针跟手延迟与掉帧；录制期 4 边外置边框条严格零内侵、演示浮层闲时零可见窗口与 0Hz 功耗、采集队列升级 `.userInteractive` 与 2% ProMotion VSync 节拍余量。
- **视觉记忆 120Hz 虚拟化与反闪烁首屏**：网格列表升级 O(1) 可视区虚拟化（常驻 ≤15 张活跃卡片）与 GPU `CALayer.contents` 直渲染，隐藏顶部分类标签栏冗余滚动条；前 9 张缩略图常驻内存缓存并配合 45ms 反闪烁屏障消除唤起瞬时空白；拖拽图片进入输入框后自动收起面板并修复 `Esc` 收尾。
- **细节手感优化**：设置页「历史保留数量」步进器支持点击直输数字，全仓扩充至 **35 套**并行自动化测试套件。

---

## [0.8.4.1] — 2026-12-24（智能框选 120Hz 硬件级丝滑重构、内存泄漏清零、脱敏交互升级与离线黑匣子日志）

本版本是一次深度性能与可靠性打磨：根治智能框选在 Electron/浏览器复杂页面上的主线程掉帧卡顿并将框选变形升级为 WindowServer 硬件 120Hz 动画，清零工具栏与滚截预览内存泄漏，升级隐私脱敏胶囊输入体验，并引入空闲零后台开销的离线本地诊断黑匣子。

### 智能框选 120Hz 丝滑重构 & 性能提速
- **根治复杂页面悬停主线程卡顿（最高 401ms → <0.02ms）**：为 `OrthogonalGrayImage` 增加随冻结帧生命周期释放的 O(1) 像素边界验真缓存，消除在 Electron/Chromium 深层嵌套页面上反复重算 28 层祖先框的耗时；引入冻结帧级窗口 z-order 内存快照实现悬停零 IPC 查询，`AXElementProber` 增加 `0.08s` 单节点超时防止慢应用拖死，调度中心与高负载下唤起选区不再卡顿。
- **WindowServer 硬件 120Hz `CABasicAnimation` 变形**：将框选蒙层（4 块物理像素对齐纯色层 + 4 块静态缓存圆角楔形）、蓝框与跟随角标整体迁至 Core Animation 渲染服务端 120Hz 硬件插值，变形期间主线程零动画回调开销，`presentation()` 支持半途无缝折返并消除切框蓝边闪灭与 1pt 微抖重启。
- **放大镜与多屏细节优化**：放大镜与选区角标投影迁至 GPU `shadowPath` 并复用像素采样缓冲，同像素移动跳过重绘；打开菜单栏快捷面板后再按 `F1` 立即无闪收起并恢复前台焦点，不再卡顿或连按两次 `Esc`；单屏模式自动关闭多余的 60Hz 跨屏定时器。
- **内存泄漏清零**：修复工具栏按钮闭包循环引用与滚截预览面板显存滞留（消除多次截图后后台内存涨至 380–440 MB 的问题），空闲常驻内存稳定回落。

### 隐私脱敏交互升级 & 日常体验修复
- **脱敏配置升级为胶囊标签输入**：设置 →「导出与脱敏」中的自定义敏感词与脱敏白名单升级为原生 Token 胶囊标签控件（支持回车/逗号分词、退格回删、一键清空），新增内置脱敏分组按需开关与更直观的规则配置。
- **`⌘↩` 自动投递与设置窗焦点修复**：修复截图后 `⌘↩` 发给 AI 偶发误报「光标不在输入框」的问题，加固 Electron / Antigravity 等宿主的自动粘贴稳定性；修复设置面板打开时通过快捷键唤起「视觉记忆」误将设置窗带到台前的问题。

### 轻量离线本地黑匣子日志 & 工程防腐（`snapcut-mcp 0.8.4.1`）
- **空闲 0% CPU 本地黑匣子**：全链路接入脱敏滚动诊断日志（`~/Library/Logs/Snapcut/trace-{current,prev}.jsonl`，2 MB × 2 上限、事件驱动异步落盘、空闲零常驻定时器），自动屏蔽敏感文本、窗口标题、凭据特征与用户名路径。
- **活跃会话卡顿看门狗与一键导出**：仅在截图会话期间监听 `>=120ms` 主线程卡顿并在会话结束记录单行性能汇总；「设置 → 关于 → 问题反馈」新增「导出日志…」一键生成脱敏诊断单文件并在访达中选中。
- **核心模块拆解与架构守卫**：拆解多个超大核心 UI 模块，完善六边形端口棘轮、单文件行数守卫与 33 套并行全量测试套件（`scripts/test-all.sh`），`snapcut-mcp` 同步更新至 `0.8.4.1`。

---

## [0.8.4] — 2026-12-23（双屏同时录制、录屏 LLM 诊断 MCP、菜单栏重构与稳定性修复）

本版本带来双屏同时录制、面向 LLM 的录屏运动诊断三层 MCP 漏斗与图片/录屏分轨省流审计，同时重写菜单栏快捷面板为纯 GPU 单层刚体动效，并重点加固 `⌘↩` AI 自动投递、滚动截图触底判定、设置窗层级与更新弹窗非模态体验。

### 双屏同时录制 & 录屏效率体验
- **双屏同时录制（单 MP4 拼接输出）**：连接多显示器时支持一键同时录制双屏画面，按屏幕拓扑空间拼接合成为单条高清 MP4，同步适配点击涟漪/按键演示层与外接屏热插拔安全收尾。
- **录屏完成单步操作卡**：停止录制后直接展开完整通知操作卡，移除冗余的一级折叠提示；原「预览」按钮升级为一键「复制路径」（点击卡片顶部信息区即开预览），同时支持直接拖出视频文件与右滑关闭。

### 面向 LLM 的录屏诊断 MCP（`snapcut-mcp 0.8.4`）与省流审计
- **录屏三层零浪费诊断漏斗**：新增逐帧运动扫描与卡顿/冻结检测（连续静止帧 + 帧间隔断档）、活跃变化区域（Active Bounding Box）自动裁剪推荐与局部钻取；`read_capture_text` 与 `get_recording_storyboard` 支持直接传入本地 `file_path`（兼容 `.mp4` / `.mov` / `.m4v` / `.gif`，外部视频缓存隔离在系统临时目录零污染原目录）。
- **`⌘↩` 录屏智能诊断分镜**：录屏通过 `⌘↩` 直发 AI 时自动局部放大变化区域并在分镜顶栏烧录运动诊断摘要条，同时为终端类宿主附带紧凑文本摘要。
- **Antigravity MCP 路径修正 & 伴生触发 Skill 自动同步**：修正 Antigravity 全局配置路径为 `~/.gemini/config/mcp_config.json`；一键接入/修复/启动自愈时自动为已接入的 AI 客户端同步轻量 `snapcut/SKILL.md` 触发引导（严守标记不覆盖用户自定义，移除时安全清理）。
- **AI 省流审计拆分图片 / 录屏双维度**：设置 →「AI 工作流」审计仪表盘区分图片与录屏两大场景，更清晰地统计视觉 Token 与体积节省。

### 菜单栏重写与核心交互稳定性修复
- **菜单栏快捷面板纯 GPU 刚体动效重写**：保留 SwiftUI `MenuBarExtra` 状态栏稳定落位，将面板迁至自主托管透明 `TrayPopoverPanel` 并直连 `NSStatusBarButton`，彻底根治容器先出内容后弹、二次点击失步与首开按钮蓝环焦点问题。
- **`⌘↩` 自动投递可靠性加固**：升级为 `AXMenuBar 编辑 → 粘贴` 主通路 + `AXFocusedUIElement` 可编辑区校验 + 剪贴板消费探针，准确区分已粘贴与非输入区未确认态；未合并拼贴组禁止直接发给 AI，避免误发散图并引导先合并拼图。
- **滚动截图与设置窗体验修复**：新增滚动首帧污染自愈及原生/辅助功能滚动条真值触底判定，大幅降低「滚动过快」误报与触底漏截；修复设置面板打开时唤起截图闪现及滚截/录屏误拉前台问题。
- **更新弹窗非模态化 & 只读目录友好引导**：将 Sparkle 的报错、已是最新与安装完成提示替换为原生非模态浮窗，弹窗驻留期间全局截图热键全程可用；若用户直接从 DMG 或只读临时目录启动，点击检查更新时即时提示迁入「应用程序」文件夹并提供一键打开入口。

---

## [0.8.3] — 2026-12-21（拖拽自愈防卡死、滚动触底重构、截图唤起提速与 MCP 智能过滤升级）

本版本重点修复日常高频使用中的稳定性与响应痛点——彻底根治 macOS 系统 `CoreDrag` 丢弃结束回调导致的拖拽永久卡死、重构滚动截图触底/触顶自动收尾状态机、消除偶发 ~0.5 秒唤起延迟，并将 `snapcut-mcp` 升级为更省 Token、支持游标分页与标注框内文字识别的本地视觉记忆桥。

### 稳定性与交互体验修复
- **拖拽出图双层自愈防卡死**：修复向 Antigravity、Cursor、Chrome、飞书等应用拖图时，若底层 macOS `CoreDrag` 偶发 `-1850` 丢弃 `endedAt` 回调导致通知栏、视觉记忆与贴图后续拖拽全部锁死的问题；新增新手势即时回收与松手 `1.8s` 轻量活性看门狗（空闲零唤醒）。
- **滚动截图触底 / 触顶状态机重构**：引入帧采集时间戳因果对齐与「持续撞墙推 + 橡皮筋回弹沉降」双通道判定，彻底消除两指换气停顿误早停与触底回弹死等 3 秒的问题，并过滤触控板离手反向微抖与错误方向标定。
- **截图唤起响应提速**：缓存 ScreenCaptureKit `SCContentFilter` 避免每次唤起重复枚举窗口与 `tccd` 校验，并行预建隐藏选区窗，并将闲置回收升级为两级策略（`25s` 释放 33MB 显存缓冲 / `180s` 完整回收），延后副屏预热与首帧重计算，消除偶发 ~0.5 秒出框延迟。
- **拼贴组直发 AI 与标注胶囊防遮挡**：磁吸拼贴组新增组顶栏「发给 AI」按钮，贴图与拼贴组统一支持 `⌘↩` 发整组拼图给 AI（`⌥⌘↩` / 右键可切宿主或仅发单张）；编辑态标注属性胶囊固定锚定在主工具栏外侧，不再跳到画布标注旁遮挡画面。

### 本地只读 MCP 升级（`snapcut-mcp 0.8.3`）
- **零视觉 Token 读文与 `latest` 一步直达**：新增 `read_capture_text` 工具与 `initialize.instructions` 三层省流引导，支持省略 `id` 或传 `id="latest"` 搭配 `since_minutes` / `has_text` / `has_annotations` / `starred_only` / `app` / `text_mode` 一把精准筛出目标截图。
- **游标分页与清晰总数语义**：`list_captures` 与 `search_visual_memory` 新增 `before`（支持捕获 ID 与带时区 ISO-8601 时间）与 `offset` 分页参数，返回真实 `total`、`has_more`、`next_before` / `next_offset`。
- **用户标注文本化 + 框内独立 OCR（`annotation_text`）**：文本框标注即时入库，矩形/椭圆/聚光灯/高亮框自动对底图对应区域执行独立 OCR（存在马赛克脱敏时改用成品图严防泄露），列表直接透出 `annotation_text` 并提升检索权重，启动时自动后台补齐存量标注。
- **真实窗口标题、本地时间与多行预览**：全路径截图自动采集选区命中窗口的真实 `window_title`，所有 MCP 返回新增本机时区 `created_at_local`，`ocr_preview` 保留原始换行不再压成单行。

---

## [0.8.2] — 2026-12-17（AI 视觉工作台、按目标瘦身与审计、极速轻量化）

本版本将 Snapcut 升级为 **AI-Native 视觉工作台**——零联网、零 API Key、无内置套壳聊天框，打通向 Antigravity、Claude Code、Cursor、Codex、Pi 等主力 Agent 的双向视觉交付；同时新增按目标智能瘦身与省流审计、本地只读 MCP 一键接入、离线翻译、像素测距标尺，并将后台常驻内存压降至 ~19 MB。

### AI 视觉工作台与本地只读 MCP
- **一键直发 AI（`⌘↩`）与两档智能压图**：新增 **标准 1568px / 极省 1024px** 压缩档位，自动适配 GUI 贴图与 TUI 终端纯路径粘贴，编辑态与贴图均支持 `⌘↩` 直发（右键可随时切换目标宿主与档位）；默认开启「不污染剪贴板」，自动粘贴完成后还原原剪贴板且不写入第三方历史；加固 Electron/Chromium 宿主焦点恢复与自动粘贴稳定性。
- **复制 / 拖拽按目标自动瘦身**：开启后，常规 `⌘C → ⌘V` 与从通知/贴图/视觉记忆拖图进入已启用 Agent 宿主时自动按 AI 档位降采样并转 JPEG 瘦身（兼容 Maccy 等第三方剪贴板管理器，附防体积反涨与小图无操作短路保护），发往微信、飞书、设计工具等非 Agent 应用始终保持 100% 无损原图。
- **AI 瘦身审计仪表盘**：设置 →「AI 工作流」顶部新增本机离线统计卡，按今日 / 近 7 天 / 累计汇总视觉 Token 与实测传输体积节省，覆盖直发 / 粘贴 / 拖拽 / 分镜 / MCP 全通道与近期明细。
- **滚动长图预览浮卡与超长图分段保真**：滚动结束弹出浅色磨砂长图浮卡，支持 1:1 丝滑浏览及一键复制/贴图/标注/保存/发给 AI；滚动采集中按 `⌘↩` 直接收尾直发；超长竖图发给 AI 时自动按页高分段切片，避免文字被压糊。
- **录屏 / GIF 智能关键帧分镜**：MP4 录制默认零权限静默记录选区内点击与热键轨迹，录屏与 GIF 预览窗均支持一键生成带点击标号与时间戳的分镜拼图并直推给 Agent。
- **本地只读 MCP 一键接入（`snapcut-mcp`）**：内置独立 MCP Helper 与防路径漂移稳定入口 `~/.local/bin/snapcut-mcp`，支持 Antigravity、Claude Code、Pi Agent、Codex、Cursor、Windsurf 一键接入与移除，供 Agent 按需检索视觉记忆、读取原图/底图、局部裁切、生成分镜及人工框选确认后即时取图。

### 智能框选、离线翻译与像素测距
- **光学二维码框选与 4 路并行识别**：新增二维码/条码光学检测并保护视觉媒体不被透明容器过滤，悬停识别稳定不闪烁。
- **端侧离线翻译（`⌘L`）**：基于 macOS 原生端侧翻译引擎，支持编辑器 `•••` 菜单、快捷键 `⌘L` 及贴图右键即时翻译，优化磨砂结果面板可读性。
- **像素测距标尺（编辑态按住 `⌃`）**：精准锁定表格单元格与容器边界，提供清晰非重叠双轴像素测距，单击落标为矢量标注。

### 截图效率、界面重设计与极致轻量化
- **导出、脱敏与高频工具打磨**：新增 **PNG / JPEG / HEIC** 导出格式与 **1× 逻辑尺寸**预设、自定义隐私脱敏规则与白名单、跨会话记忆标注样式、`⌘D` 快速复刻标注（序号自动顺延）、`⌘T` 一键复制表格 TSV、视频抽帧高清导出、连续取色与配置 JSON 导入导出。
- **控制中心菜单栏与液态玻璃设置窗**：菜单栏面板升级为 2×2 高频操作磁贴 + 紧凑工具列表并居中下拉；设置面板统一液态玻璃视觉、单色线框图标与弹簧动效，滚动长图与录屏均支持正常截取设置窗口。
- **内存瘦身 ~95% 与设置秒开**：后台常驻内存由 ~420 MB 压降至 **~19 MB**（空闲 0% CPU、0 轮询唤醒）；选区窗口按需创建并空闲回收、TIFF 按需合成、OCR 零字图持久化避免重启重复加载 Vision 模型，设置页改为按页懒加载与后台异步扫描，切换零卡顿。
- **内嵌 Helper 签名加固**：`snapcut-mcp` Helper 纳入同证书重签校验，确保持久稳定的代码签名与自动更新体验。

---

## [0.7.0.1] — 2026-12-08（权限拖拽浮窗双权限同步优化、单实例防线与截图保存状态机加固）

### 缺陷修复 & 体验优化（Fixed / Changed）
- **权限拖拽浮窗适配双权限并与系统设置窗口严格同步**：
  - 修复 [PermissionDragOverlay.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/UI/Permission/PermissionDragOverlay.swift) 旧标题闸要求 `kCGWindowName` 含「设置/settings」的问题：授完屏幕录制权限后标题解锁为「辅助功能 / Accessibility」等子页名导致第二个权限（辅助功能）拖拽浮窗被误拦；现彻底移除标题关键词过滤，改以进程形态、主窗层与尺寸门槛（`640×440`）精准识别主窗。
  - 移除盲等固定秒数，升级为 `NSWorkspace` 激活/失活/退出通知驱动 + 50ms 三态探测：仅在系统设置位于前台可见且前方无系统 TCC 确认弹窗遮挡时先定位再同步显现（绝不抢先出现或悬停在其他 App 之上）；系统设置退出 `0ms` 销毁、关窗 `0ms` 隐藏并在 `0.3s` 确认后彻底销毁，切走/冷启动超时自动收起不留后台定时器；轮询间隔缩至 `1s`。
  - [OverlayController.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/UI/Overlay/OverlayController.swift) 与 [OverlayWindow.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/UI/Overlay/OverlayWindow.swift) 新增 `cancelWithoutRestoringFocus()`，点击选区顶部「去开启辅助功能」提示条退出遮罩后不再回抢焦点压盖刚打开的系统设置。
- **单实例防线、保存面板状态机与触发遥测加固**：
  - [project.yml](file:///Users/qianyuchen/work/screenshot/snapcut/project.yml)、[Info.plist](file:///Users/qianyuchen/work/screenshot/snapcut/Resources/Info.plist) 与 [AppDelegate.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/App/AppDelegate.swift) 启用 `LSMultipleInstancesProhibited` 并在启动首行检测已有活跃实例，杜绝多开争抢热键与重复弹选区。
  - [AppCoordinator.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/App/AppCoordinator.swift) 与 [OverlayController.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/UI/Overlay/OverlayController.swift) 修复所有 `NSSavePanel` 异步路径提前归 `.idle` 以及 80ms 后 `restoreFocusRobust()` 抢夺保存面板焦点的问题；同时为 `beginRegionCapture(source:)`（同步覆盖 [StatusItemController.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/UI/Tray/StatusItemController.swift) 与 [TrayMenu.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/UI/Tray/TrayMenu.swift)）补齐来源/PID 日志与 180ms 退出防抖。

---

## [0.7.0] — 2026-12-07（录屏实时画板与无留痕激光笔、视频压缩与倍速导出、录屏历史并入视觉记忆、极速后台异步导出与全链路键盘回车确认）

### 新增功能 & 体验优化（Added / Changed / Fixed）
- **MP4 5 秒分片防损毁 & 轻量视频压缩/倍速导出（M8）**：
  - [SCKScreenRecorder.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/Adapters/Recording/SCKScreenRecorder.swift) 默认启用 `movieFragmentInterval = 5s` 分片写入，录屏中途意外强退或断电仍可正常播放与裁剪前段画面。
  - [RecordingModel.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/Core/Domain/RecordingModel.swift)、[Ports.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/Core/Ports/Ports.swift)、[VideoPostProcessor.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/Adapters/Recording/VideoPostProcessor.swift) 与 [VideoPreviewPanel.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/UI/Recording/VideoPreviewPanel.swift) 新增「导出…」紧凑浮层：支持 `原画` / `1080p 轻量` / `720p 极小` 三档压缩、`0.5×–2×` 变速不变调导出（`.timeDomain`）、移除音轨静音导出、实时体积与时长预估及进度显示；产物始终写为同目录新文件，绝不覆写原片。
- **MP4 录屏实时画板与无留痕演示激光笔（M9）**：
  - 新增纯领域状态机 [LiveAnnotationModel.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/Core/Domain/LiveAnnotationModel.swift) 与 SCK 白名单透明画板 [RecordingDrawOverlayController.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/UI/Recording/RecordingDrawOverlayController.swift)，联动 [RecordingControlBar.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/UI/Recording/RecordingControlBar.swift)、[RecordingOverlayViews.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/UI/Recording/RecordingOverlayViews.swift)、[OverlayWindow.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/UI/Overlay/OverlayWindow.swift) 与 [OverlayController.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/UI/Overlay/OverlayController.swift)：
    - MP4 录制期间按 `⌥D` 或点击控制条画笔键切入画板态（选区边框切换为标注蓝，控制条原地弹簧展开紧凑工具组，控制条与边框 100% 排除不入镜）；
    - **激光笔（`1`）**专注实时演示：悬停带发光圆点、拖动拉出 `0.35s` 短彗星拖尾，松手瞬间消散不留痕、不污染撤销栈；**画笔（`2`）/ 箭头（`3`）/ 矩形（`4`）**松手持久留痕并支持 `⌘Z` 撤销与 `⌥X` 清屏；
    - GIF 录制模式自动隐藏画板与点击涟漪/按键浮标，保持轻量流畅不掉帧。
- **录屏历史并入视觉记忆库 & 快捷/设置直达入口（M10）**：
  - [HistoryRecord.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/Core/Domain/HistoryRecord.swift) 与 [HistoryStore.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/Adapters/History/HistoryStore.swift) 扩展 `.video` / `.gif` 记录（100% 向后兼容旧 `index.json`，仅保存轻量 JPEG 缩略图不拷贝原视频，通知/预览窗点「丢弃」同步清理索引）。
  - [HistorySpotlightPanel.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/UI/History/HistorySpotlightPanel.swift) 新增「录屏 N」胶囊（支持 `@rec` / `@录屏` / `@gif` 与文件名搜索）、卡片右下角时长/格式毛玻璃角标、`Return` 直开预览、`⌘C` 复制文件、直接拖拽拖出原视频及缺失文件温和提示；同时大瘦身视觉记忆底栏（去除左右重复提示，右侧改为无常驻白框的轻量 Ghost 按钮）。
  - 菜单栏控制中心（[TrayMenu.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/UI/Tray/TrayMenu.swift)）、`⌥⌘H` 光标菜单（[StatusItemController.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/UI/Tray/StatusItemController.swift)）与设置面板（[SettingsWindowController.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/UI/Settings/SettingsWindowController.swift)）均新增「**录屏 / GIF 历史**」直达入口。
- **GIF 录制崩溃修复、编码 19× 提速与 0ms 后台异步导出**：
  - [SCKScreenRecorder.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/Adapters/Recording/SCKScreenRecorder.swift) 直接录 GIF 路径彻底移除易在大分辨率多帧下卡顿并触发 `ImageIO` `hist3d` `SIGSEGV` 的旧路径，全面切换至纯 Swift [OptimizedGIFEncoder.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/Adapters/Recording/OptimizedGIFEncoder.swift)（新增 `UInt64` 双像素静止跳过、全热循环指针化、1280px 长边上限与 512 MB 封顶均匀抽稀，Release 61 帧 `1086×1280` 编码低至 `90ms`）。
  - [OverlayController.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/UI/Overlay/OverlayController.swift)、[AppCoordinator.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/App/AppCoordinator.swift) 与 [CaptureToast.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/UI/Notification/CaptureToast.swift) 实现录屏停止 0ms 立即撤除选区边框与顶层控制条，转入后台异步导出并在右下角展示不抢焦点的轻量状态胶囊，完成后自动弹通知并入库。
- **全项目键盘回车确认与快捷键管线统一**：
  - 录屏运行中新增 `⌘↵` 停止并保存、`⌥P` 暂停/继续（绝不劫持裸 `Enter` 干扰底层应用）；录屏准备态强化焦点确保 `Return` 稳健开录；录前倒计时新增 `Return` 跳过倒计时立即开录；
  - `VideoPreviewPanel` 补齐 `Return` 分级确认（导出浮层→导出 MP4 / 已裁剪→应用裁剪 / 常态→复制文件）与 `⌘C`；`GIFPreviewPanel` 补齐 `Return` 与 `⌘C`；
  - 全链路统一主键盘 `Return` 与小键盘 `KeypadEnter`（滚动长图、热键匹配与设置录制框）；拼贴编辑器提前拦截 `⌘Z`/`⌘⇧Z`/`⌘S` 防被 `UndoManager` 吞掉，退出弹窗 `Esc` 绑定「继续编辑」；OCR 纯二维码回车同步复制内容；拼贴组补齐 `Return` 与 `⌘C`；设置窗补齐 `⌘W` / `Esc` 关闭。

---

## [0.6.1.5] — 2026-12-06（本地视频裁剪与转 GIF、纯 Swift 差分压缩 GIF 引擎、播放器音量/倍速控制与皮克斯台灯聚光灯图标）

### 新增功能 & 体验优化（Added / Changed / Fixed）
- **支持打开任意本地视频裁剪与转 GIF（外部文件无损安全保护）**：
  - 在菜单栏控制中心（[TrayMenu.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/UI/Tray/TrayMenu.swift)）与 `⌥⌘H` 光标兜底菜单（[StatusItemController.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/UI/Tray/StatusItemController.swift)）的「搜索视觉记忆」下方同步新增「**打开视频裁剪 / 转 GIF…**」入口，支持选择 `.mp4` / `.mov` 等本地视频复用液态玻璃预览与双柄裁剪工作流。
  - 在 [Ports.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/Core/Ports/Ports.swift)、[VideoPostProcessor.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/Adapters/Recording/VideoPostProcessor.swift)、[AppCoordinator.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/App/AppCoordinator.swift) 与 [VideoPreviewPanel.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/UI/Recording/VideoPreviewPanel.swift) 补齐 `describeVideo(url:)` 与外部文件安全保护：打开外部视频时自动隐藏底栏红色「丢弃」钮防误删原片，应用裁剪另存为同目录不重名 `*-trimmed.mp4` 绝不覆写原文件。
- **纯 Swift 原生高压缩 GIF89a 编码器（录屏体积直降 3×）**：
  - 新增零外部依赖的 [OptimizedGIFEncoder.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/Adapters/Recording/OptimizedGIFEncoder.swift) 并接入 [VideoPostProcessor.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/Adapters/Recording/VideoPostProcessor.swift)（保留系统 `ImageIO` 异常自动回落兜底）：支持流式相邻静止帧像素去重合并时长、12 帧采样 + 空间通道中点切分 255 色全局调色板（人眼绿通道加权匹配，保真小面积高亮 UI 色彩）、脏矩形透明差分编码与严格对齐 GIF89a 规范的变长 LZW 压缩，实测 10 秒录屏转 GIF 体积较原 `ImageIO` 缩小约 `3×`。
- **视频预览播放页新增音量调节滑块与倍速切换**：
  - 升级 [VideoPreviewPanel.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/UI/Recording/VideoPreviewPanel.swift)：新增液态玻璃一体化音量胶囊（扬声器图标点击静音/恢复 + 细轨拖拽 `0%–100%` 实时调音，保留 `M` 键静音）及倍速循环切换按钮（`0.5× / 1× / 1.25× / 1.5× / 2×`，非 `1×` 蓝色轻强调，支持 `[` / `]` 快捷键调速，暂停续播/裁剪循环/拖拽进度后均稳定保持当前倍速）。
- **聚光灯图标升级 & GIF 预览窗精准居中修复**：
  - [TBIcon.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/UI/Editor/TBIcon.swift) 与 [ToolbarPanel.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/UI/Editor/ToolbarPanel.swift) 将聚光灯图标升级为苹果原生 SF Symbols 皮克斯折臂台灯造型 `lamp.desk`，工具栏、拼贴编辑器与偏好设置同步生效。
  - 修复 [GIFPreviewPanel.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/UI/Recording/GIFPreviewPanel.swift) 中 `NSImageView` 加载大图 GIF 后默认 `intrinsicContentSize` 反向撑破窗口导致弹窗向右上偏移的问题，现所有尺寸 GIF 预览窗均稳稳居中于当前屏幕。

---

## [0.6.1.4] — 2026-12-05（多屏贴图精准落位、录屏导出控制条自适应伸缩与全链路稳定性加固）

### 缺陷修复 & 体验优化（Fixed / Changed）
- **多屏贴图精准落位（根治副屏贴图跑到另一块屏/出屏）**：
  - 修复 [PinWindowController.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/Adapters/Pin/PinWindowController.swift) 初始化 `PinWindow` 时将 AppKit 全局坐标传给带 `screen:` 参数构造器导致二次叠加 `screen.frame.origin` 的核心缺陷，并补齐显式全局 frame 锚定与异常跨屏自愈；同时修复副屏贴图按 `E` 进入原地标注因先 `orderOut` 导致编辑器跳回主屏的问题。
  - 在纯 Core [ScreenFollowResolver.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/Core/Domain/ScreenFollowResolver.swift) 新增 `resolveDisplayID(for:screens:preferredDisplayID:)`（按最大交集面积选屏）与 5 组多屏回归单测（[TestScreenFollowMain.swift](file:///Users/qianyuchen/work/screenshot/snapcut/scripts/TestScreenFollowMain.swift)），并在 [DisplayRegistry.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/UI/Platform/DisplayRegistry.swift)、[PortConformances.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/Adapters/PortConformances.swift)、[PinAssembleEngine.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/Adapters/Pin/PinAssembleEngine.swift)、[PinMagnetRegistry.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/Adapters/Pin/PinMagnetRegistry.swift)、[OverlayWindow.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/UI/Overlay/OverlayWindow.swift)、[AppCoordinator.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/App/AppCoordinator.swift) 与 [CollageEditorWindowController.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/UI/CollageEditor/CollageEditorWindowController.swift) 全链路统一多屏解析，彻底消除接缝 1pt 擦边误命中主屏。
- **录屏控制条导出态自适应宽度 & 录屏/预览链路全面修复**：
  - 优化 [RecordingControlBar.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/UI/Recording/RecordingControlBar.swift)：阶段切到「已暂停」「正在导出…」或计时器变宽时自动触发液态玻璃弹簧伸缩，优化左侧状态圆点光学内边距（彻底解决「正在导出…」左侧黄点贴边裁切），禁用态屏蔽按钮悬停与提示，并为控制条 Tooltip 增加屏幕边界钳制。
  - 修复 [SCKScreenRecorder.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/Adapters/Recording/SCKScreenRecorder.swift) 重建录制请求漏传 `includedOverlayWindowIDs`（鼠标点击涟漪与按键浮标现已正常录进 MP4/GIF）、补齐 `AVAssetWriter` 状态校验与半截文件清理、修复异步启动窗口期取消导致后台永续录制锁死。
  - 修复 [VideoPreviewPanel.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/UI/Recording/VideoPreviewPanel.swift) 与 [GIFPreviewPanel.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/UI/Recording/GIFPreviewPanel.swift) Retina 宽扁/窄高选区 2× 比例失真、`GIFPreviewPanel` 后台误吞 `Space`/`Esc`、转 GIF 处理中播放快捷键绕过及小尺寸底栏省略号，双预览窗补齐 `⌘W` 关闭。
- **编辑器、贴图、通知、设置与热键稳定性加固**：
  - [OverlayController.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/UI/Overlay/OverlayController.swift) 与 [AppCoordinator.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/App/AppCoordinator.swift)：补齐异步截屏代际校验与失败收尾、`openEditor`/倒计时缺屏保护、滚动报错恢复冻结底图防穿底、延时倒计时状态占位（防 `Esc` 热键冲突）、设置窗截图后不打入后台、Spotlight 开着按截图热键不抢焦点。
  - [OverlayWindow.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/UI/Overlay/OverlayWindow.swift)、[CollageEditorWindowController.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/UI/CollageEditor/CollageEditorWindowController.swift) 与 [AnnotationModel.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/Core/Domain/AnnotationModel.swift)：导出前自动提交活跃文字输入并补齐 `.ellipse` 落库；选区平移同步更新撤销/重做历史快照，消除 `⌘Z` 坐标错位。
  - [CaptureToast.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/UI/Notification/CaptureToast.swift)、[OCRResultPanel.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/Adapters/OCR/OCRResultPanel.swift)、[GroupBorderPanel.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/Adapters/Pin/GroupBorderPanel.swift)、[PinMagnetRegistry.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/Adapters/Pin/PinMagnetRegistry.swift)、[SettingsWindowController.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/UI/Settings/SettingsWindowController.swift)、[ExportCoordinator.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/UI/Export/ExportCoordinator.swift)、[HistorySpotlightPanel.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/UI/History/HistorySpotlightPanel.swift)、[ToolbarPanel.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/UI/Editor/ToolbarPanel.swift) 与 [CarbonHotKeyCenter.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/Adapters/Hotkey/CarbonHotKeyCenter.swift)：修复旧 Toast 误取消新定时器、补齐 OCR 浮层 `⌘A` 与历史窗 `⌘W`、修复 Boss Key 焦点归还与防托盘反弹、拼贴顶栏屏顶边界钳制、纯二维码防误进空划词态、标注改宽高比后同步缩放基准、设置页热键合法性校验与全槽位判重、导出写入失败提示与文件名清洗。

---

## [0.6.1.3] — 2026-12-04（菜单栏控制中心快捷面板、编辑态 `⌘W` 关闭、设置一键 Issue、剪贴板识图默认关闭与静态交互演示页）

### 新增功能 & 体验优化（Added / Changed / Fixed）
- **菜单栏快捷菜单重设计为 macOS 控制中心风格 `.window` 面板**：
  - 升级 [SnapcutApp.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/App/SnapcutApp.swift) 与 [TrayMenu.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/UI/Tray/TrayMenu.swift)：采用对齐 [DesignTokens.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/UI/DesignTokens.swift) 的 `300pt` 快捷弹窗，含品牌顶栏（图标 + 版本胶囊 + 「更新」按钮）、场景动态条（录制中 / 未授权 / 剪贴板图片按需浮现）、2×2 高频操作磁贴（截取区域 / 全屏 / 录制视频 / 录制 GIF，带 SF Symbols 与等宽键帽徽章）、次级快捷行与底栏，点击截屏前自动关闭面板防止穿帮；同步为 [StatusItemController.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/UI/Tray/StatusItemController.swift) `⌥⌘H` 光标兜底菜单补齐 SF Symbols 图标。
- **编辑态全路径支持 `⌘W` 一键关闭**：
  - 升级 [OverlayController.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/UI/Overlay/OverlayController.swift)、[OverlayWindow.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/UI/Overlay/OverlayWindow.swift)、[AppCoordinator.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/App/AppCoordinator.swift)、[CollageEditorWindowController.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/UI/CollageEditor/CollageEditorWindowController.swift) 与 [OCRResultPanel.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/Adapters/OCR/OCRResultPanel.swift)：截图选区、截图编辑态、贴图原地标注、文字输入中、拼贴编辑器、OCR 浮层以及焦点落在工具栏/浮条时按 `⌘W` 均可立即干净关闭退出。
- **设置面板新增「一键 Issue」反馈入口 & 剪贴板复制图片自动识图改为默认关闭**：
  - [SettingsWindowController.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/UI/Settings/SettingsWindowController.swift) 在「关于 → 系统权限」下方新增「问题反馈 / 一键提交 Issue」卡片，点击自动携带 Snapcut 版本、macOS 版本与芯片架构打开 GitHub Issue 页面。
  - [AppSettings.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/Core/Domain/AppSettings.swift)、[ClipboardImageWatcher.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/Adapters/Clipboard/ClipboardImageWatcher.swift) 与 [UserDefaultsSettingsStore.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/Adapters/Settings/UserDefaultsSettingsStore.swift) 将「剪贴板复制图片自动识图提示」默认改为关闭（老用户升级一次性迁至默认关闭，后续手动开启永久保留），并将开关移至「通用 → 反馈」分组下方便查找。
- **零构建高仿真静态交互演示网页**：
  - 新增 [docs/index.html](file:///Users/qianyuchen/work/screenshot/snapcut/docs/index.html)（可直接用于 GitHub Pages）：完整模拟 macOS 桌面与 5 大可上手试玩场景（智能框选与外侧防遮挡标注画布、桌面贴图与逐字精准划词、滚动长截图自动拼接与右滑通知、视觉记忆库实时 OCR 检索、控制中心菜单栏面板与录屏控制条）。

---

## [0.6.1.2] — 2026-12-04（贴图逐字精准划词、细长贴图比例修复、标注浮条外侧防遮挡与 Esc 退场零闪烁）

### 视觉与交互优化 & 缺陷修复（Changed / Fixed）
- **贴图精准逐字划词与中英混排 OCR 引擎升级**：
  - 新增纯 Core 逐字符选区引擎 [LiveTextSelectionModel.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/Core/Domain/LiveTextSelectionModel.swift) 与 9 组双口径单测 [test-live-text.sh](file:///Users/qianyuchen/work/screenshot/snapcut/scripts/test-live-text.sh)，重构 [PinLiveTextOverlay.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/Adapters/Pin/PinLiveTextOverlay.swift) 并联动 [PinContentView.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/Adapters/Pin/PinContentView.swift)、[PinWindowController.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/Adapters/Pin/PinWindowController.swift)、[ClipboardImageWatcher.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/Adapters/Clipboard/ClipboardImageWatcher.swift) 与 [TextRecognizer.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/Adapters/OCR/TextRecognizer.swift)：
    - 移除 VisionKit 黑盒与 `.dataDetectors`（彻底消除 8~10 位业务 ID 被误判为电话号码及外层虚线框干扰），切至 Vision `VNRecognizeTextRequest`（显式 `["zh-Hans", "en-US"]` + `usesLanguageCorrection = false` + `minimumTextHeight = 0`），中英混排与纯代码均输出原生逐字符精确包围盒；
    - 支持字符边界 1:1 拖选、代码/数字智能双击分词（双击 `"21373780"` 精准只选 `21373780` 不带引号）、三击整视觉行选中、中文 `NLTokenizer` 分词，并对纯 ASCII 代码行 1:1 还原偶发全角标点（含汉字行原样保留中文标点）。
- **细长单行截图贴图严格 1:1 保持原始比例**：
  - 修复 [PinWindowController.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/Adapters/Pin/PinWindowController.swift) `aspectSafeRect`：宽高比一致性判定改为相对误差 `≤ 4%` 且取消回退分支独立的 `max(60, ...)` 单边硬钳制，解决单行细长截图直接贴图被纵向拉高变形的问题。
- **颜色 / 粗细浮条三层避让交互（告别遮挡截图底部）**：
  - 新增纯 Core 布局策略 [ToolbarPlacementPolicy.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/Core/Domain/ToolbarPlacementPolicy.swift) 与 7 组双口径单测 [test-toolbar-placement.sh](file:///Users/qianyuchen/work/screenshot/snapcut/scripts/test-toolbar-placement.sh)，升级 [ToolbarPanel.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/UI/Editor/ToolbarPanel.swift)、[OverlayWindow.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/UI/Overlay/OverlayWindow.swift) 与 [OverlayController.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/UI/Overlay/OverlayController.swift)：
    - 颜色/粗细/字号/马赛克/聚光灯浮条与画框浮条改为**外侧优先**（主栏在框下方时往下展开、主栏在框上方时往上展开，提示泡同步朝外弹出）；
    - 近底边截图下方放不下「主栏 + 浮条」而上方空间充足时，主栏直接落位框上方不跳动；
    - 全屏/极限贴边导致浮条或主栏与选区重叠时，画布拖拽标注期间自动淡隐并穿透鼠标，松手即恢复。
- **消除 `Esc` 退出截图时工具栏闪烁**：
  - 优化 [ToolbarPanel.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/UI/Editor/ToolbarPanel.swift) `dismiss(immediate:)` 与 [OverlayController.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/UI/Overlay/OverlayController.swift) `end()` 退场时序：原生 Liquid Glass 同步撤场并提前至暗色蒙层撤除之前，杜绝 macOS 26 `NSGlassEffectView` 离屏光栅闪白与焦点切换材质重绘。

---

## [0.6.1.1] — 2026-12-03（滚动截屏 0ms 零闪框后台收尾、自动更新强制前台弹窗确认）

### 视觉与交互优化 & 缺陷修复（Changed / Fixed）
- **滚动截屏收尾 0ms 前景退场 + 后台异步编码导出**：
  - 重构 [OverlayController.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/UI/Overlay/OverlayController.swift) `finishScrollCapture`：收尾瞬间直接撤除前景遮罩与采集 HUD（不再先退回静态编辑态重绘首帧「快照框」），并将触底确认与绿条停留总等待从 `~1.0s` 收紧至 `~0.37s`（[DesignTokens.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/UI/DesignTokens.swift)）。
  - 升级 [ClipboardWriter.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/Adapters/Clipboard/ClipboardWriter.swift) 新增 `writeImageAsync`（后台线程 `ImageIO` PNG 编码，超 800 万像素长图省去上百 MB 未压缩 TIFF 拷贝，主线程仅 `< 2ms` 提交句柄），并为 [CaptureToast.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/UI/Notification/CaptureToast.swift) 缩略图补齐超长图轻量降采样（拖出文件仍保持无损原图）。
- **软件更新锁定「前台弹窗由用户确认」，严禁静默升级**：
  - [project.yml](file:///Users/qianyuchen/work/screenshot/snapcut/project.yml) 与 [SparkleUpdater.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/Adapters/Update/SparkleUpdater.swift) 显式写入 `SUAllowsAutomaticUpdates = false` / `SUAutomaticallyUpdate = false` 并强制 `automaticallyDownloadsUpdates = false`，隐藏「今后自动下载并安装」复选框；同时在后台定时查到新版本且处于空闲态时主动前置更新确认窗，避免 `LSUIElement` 菜单栏应用将更新弹窗压在其他软件背后。

---

## [0.6.1] — 2026-12-03（选区态跨屏光标跟随、贴图 `⌘W` 关闭闭环、右下角通知右滑移除与 `×` 按钮优化）

### 视觉与交互优化 & 缺陷修复（Changed / Fixed）
- **选区等待态跨屏幕光标实时跟随与邻屏静默预热**：
  - 新增纯 Core 多屏命中解析器 [ScreenFollowResolver.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/Core/Domain/ScreenFollowResolver.swift) 与 7 组双口径单测 [test-screen-follow.sh](file:///Users/qianyuchen/work/screenshot/snapcut/scripts/test-screen-follow.sh)，扩展 [DisplayRegistry.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/UI/Platform/DisplayRegistry.swift) 采用「半开区间命中 → 外沿闭区间命中（共享角点防抖）→ 最近欧氏距离兜底」，根治副屏最底缘/最右缘 1px 落空误回退主屏。
  - 升级 [OverlayController.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/UI/Overlay/OverlayController.swift) 与 [OverlayWindow.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/UI/Overlay/OverlayWindow.swift)：首屏保持单屏优先 0ms 上屏，后台静默预捕其余屏幕冻结帧、放大镜采样缓冲与智能框选缓存；选区等待态移动鼠标跨屏时 0ms 同步切换覆盖窗（先上新窗接管 `keyWindow` 再挂起旧窗，起拖/进编辑/退场即刻卸载监听）。
- **桌面贴图与拼贴组 `⌘W` / `⇧⌘W` 关闭快捷键及焦点顺延闭环**：
  - 升级 [PinWindow.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/Adapters/Pin/PinWindow.swift)、[PinWindowController.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/Adapters/Pin/PinWindowController.swift)、[PinContentView.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/Adapters/Pin/PinContentView.swift)、[GroupBorderPanel.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/Adapters/Pin/GroupBorderPanel.swift) 与 [AppCoordinator.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/App/AppCoordinator.swift)：支持 `⌘W` 关闭当前贴图（含实况文本划词态）、`⇧⌘W`（或聚焦拼贴组托盘/顶栏按 `⌘W`）关闭整组，右键菜单同步展示快捷键提示；截图按 `P` 贴出或原地标注退出后保持贴图聚焦，多张贴图支持连续按 `⌘W` 逐张关闭，末张关闭后自动归还外部前台应用焦点。
- **右下角通知卡片移除歧义 `>` 箭头，新增右上角 `×` 与原生右滑移除**：
  - 重构 [CaptureToast.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/UI/Notification/CaptureToast.swift)：移除截图与录屏通知右侧易被误解为收起的 `chevron.right`（`>`），为截图、录屏、取色等通知统一补齐右上角 `ToastCloseButton`（`×`），并引入 `ToastSwipeController` 支持触控板双指右滑（自动兼容自然滚动开关）与鼠标右拖 120Hz 跟手渐隐移除，同时与左侧缩略图拖出 PNG 文件零冲突。
- **视觉记忆库搜索框可读性微调**：[HistorySpotlightPanel.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/UI/History/HistorySpotlightPanel.swift) 提升通透液态玻璃下搜索图标与占位文字对比度并增加柔白光学背晕。

---

## [0.6.0] — 2026-12-01（贴图原地无损标注与透明度闭环、录前 3 秒倒计时与三档压缩画质、120Hz 灵动玻璃形变动效）

### 新增功能（Added）
- **贴图增强：透明度全手势闭环 + 贴图原地无损标注**
  - **透明度闭环**：[PinWindowController.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/Adapters/Pin/PinWindowController.swift) 与 [PinContentView.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/Adapters/Pin/PinContentView.swift) 扩展支持 `⌥ / ⇧ + 滚轮` 平滑调节透明度（`20%–100%`）、`[` / `]` 键盘每次 ±10% 柔和微调、`0` 复位 100%，并在右键菜单新增「透明度」5 档预设子菜单（`100% / 80% / 60% / 40% / 25%`）与手势提示。
  - **原地无损标注**：贴图右上角悬停新增 `PinHoverEditButton` 铅笔按钮，支持按 `E` 或右键「标注 / 编辑贴图 (E)」触发 [AppCoordinator.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/App/AppCoordinator.swift) `editPin(_:)` 直接在贴图原位呼出完整编辑器；回车原地换图并复制、保存原地更新并落盘、`Esc` 原样恢复，保留原始底图与矢量标注层供反复无损续编，并自动刷新后台实况文本分析。
- **录屏增强：录前 3 秒倒计时 + MP4 三档压缩画质**
  - **三档画质模型与编码接入**：[RecordingModel.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/Core/Domain/RecordingModel.swift) 新增 `RecordingQuality`（`高清 / 标准 / 轻量`）与 `RecordingGeometry.targetMP4BitRate(...)`（`.compact` 轻量档对超 1440px 选区自动等比偶数缩放至 `≤ 1440px`），[SCKScreenRecorder.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/Adapters/Recording/SCKScreenRecorder.swift) 接入动态码率编码，[TestVideoTrimMain.swift](file:///Users/qianyuchen/work/screenshot/snapcut/scripts/TestVideoTrimMain.swift) 扩充至 16 组双口径单测。
  - **录前 3 秒倒计时**：[CountdownHUD.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/UI/Notification/CountdownHUD.swift) 支持 `anchorRect` 居中定位在录制选区正中与缩放淡变跳字，[RecordingControlBar.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/UI/Recording/RecordingControlBar.swift) 新增 `高清 / 标准 / 轻量` 胶囊与 `3s` 倒计时开关，[OverlayController.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/UI/Overlay/OverlayController.swift) 实现倒计时期间底层透传操作、`Esc` 退回准备态与归零无缝启录。

### 视觉与交互优化 & 文档（Changed）
- **录屏 / GIF 控制栏 120Hz 灵动玻璃弹簧形变动效**：[RecordingControlBar.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/UI/Recording/RecordingControlBar.swift) 解除玻璃条本体与透明 `NSWindow` 水平宽度锁，引入弱代理 `CADisplayLink`（60–120Hz）半隐式欧拉弹簧引擎，实现 GIF ↔ 视频、切画质、开录收缩时的丝滑双向可打断形变，配套 `BarFormatSegment` 弹簧滑块与开关按钮微弹过渡。
- **聚光灯图标升级为 Apple 原生 SF Symbol**：[TBIcon.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/UI/Editor/TBIcon.swift) 与 [ToolbarPanel.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/UI/Editor/ToolbarPanel.swift) 将 `.spotlight` 图标统一切换为原生分层图标 `light.overhead.left`，与全栏 SF Symbols 线宽与视觉语言 100% 一致。
- **产品级 README**：新增 [README.md](file:///Users/qianyuchen/work/screenshot/snapcut/README.md) 与高清图标资源 [docs/assets/app-icon.png](file:///Users/qianyuchen/work/screenshot/snapcut/docs/assets/app-icon.png)。

---

## [0.5.0] — 2026-11-30（录屏演示增强、聚光灯与模糊打码、视觉记忆星标过滤与清理、通透玻璃 OCR 面板）

### 新增功能（Added）
- **M6 · #8 录屏演示增强（鼠标点击涟漪 + 按键浮标 Keystroke HUD）**
  - **纯 Core 快捷键格式化与时间线引擎**：新增 [KeystrokeFormatter.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/Core/Domain/KeystrokeFormatter.swift)（Apple 修饰键序 `⌃⌥⇧⌘`、特殊键符号映射、默认 `shortcutsOnly` 静默普通打字防泄露明文、1.0s 同键连按 `×N` 合并、最多 2 枚胶囊与 1.4s TTL 自动过期）及 18 组双口径单测 [test-keystroke-formatter.sh](file:///Users/qianyuchen/work/screenshot/snapcut/scripts/test-keystroke-formatter.sh)；扩展 [RecordingModel.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/Core/Domain/RecordingModel.swift) 与 [Ports.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/Core/Ports/Ports.swift)（`includedOverlayWindowIDs`）。
  - **所见即所得白名单叠加窗**：新增 [RecordingDemoOverlayController.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/UI/Recording/RecordingDemoOverlayController.swift) 并升级 [SCKScreenRecorder.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/Adapters/Recording/SCKScreenRecorder.swift)（`SCContentFilter(excludingApplications:exceptingWindows:)` 仅放行演示叠加窗，控制条与红框 100% 不入镜）、[RecordingControlBar.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/UI/Recording/RecordingControlBar.swift) 与 [OverlayController.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/UI/Overlay/OverlayController.swift)：点击涟漪 0 权限开箱即用（左键系统蓝 / 右键琥珀橙 / 拖拽跟随光点），按键浮标检测 `IsSecureEventInputEnabled()` 遇密码框自动静默，MP4 与 GIF 同源录制零掉帧。
- **M7 · #7 聚光灯（Spotlight 压暗高亮）& 高斯模糊打码**
  - **Core 模型与二次编辑全闭环**：扩展 [AnnotationModel.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/Core/Domain/AnnotationModel.swift)（`RedactStyle` 像素/模糊、`SpotlightCornerStyle` 圆角/直角、`Shape.spotlight(CGRect)`、压暗浓度 `spotlightDimOpacity`，Codable 100% 兼容旧存档）与 [AnnotationEditing.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/Core/Domain/AnnotationEditing.swift)，[test-annotation-editing.sh](file:///Users/qianyuchen/work/screenshot/snapcut/scripts/test-annotation-editing.sh) 扩充至 18 组双口径单测。
  - **唯一真相源渲染与二级浮岛交互**：升级 [CGRenderer.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/UI/Annotate/CGRenderer.swift)（共享 Metal `CIContext` + `clampedToExtent()` 防黑边局部高斯模糊；`.evenOdd` 奇偶填充规则实现多块聚光灯联合挖空不叠黑 + `1pt` 内发丝边，矢量标注永远叠于暗罩之上）、[EditorSession.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/UI/Editor/EditorSession.swift)（工具 `8` 聚光灯）、[EditorKeyRouter.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/UI/Editor/EditorKeyRouter.swift)、[TBIcon.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/UI/Editor/TBIcon.swift)、[ToolbarPanel.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/UI/Editor/ToolbarPanel.swift)（`5 马赛克` 二级胶囊内置 `[像素 | 模糊]` 切换且联动智能一键脱敏；`8 聚光灯` 胶囊调 `[圆角 | 直角]` 与 30%–80% 压暗浓度）与 [OverlayWindow.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/UI/Overlay/OverlayWindow.swift)。
- **M7 · #9 视觉记忆库星标置顶、来源 App 过滤、单条删除与手动/自动清理**
  - **纯 Core 检索与保留策略**：扩展 [HistoryRecord.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/Core/Domain/HistoryRecord.swift)（`isStarred`、`HistoryFilterCriteria`、`HistoryAppFacet`、`HistoryRetention` 防淘汰与超期清理策略）、[AppSettings.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/Core/Domain/AppSettings.swift)（`HistoryAutoCleanDays`：`不清理 / 7 天 / 30 天 / 90 天`、`toggleStar: cmd+s`、`delete: cmd+delete`），新增 15 组双口径单测 [test-history-search.sh](file:///Users/qianyuchen/work/screenshot/snapcut/scripts/test-history-search.sh)。
  - **持久化、浮窗与设置页闭环**：升级 [HistoryStore.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/Adapters/History/HistoryStore.swift)（星标免普通 LRU 淘汰与自动过期保护、单条 `delete(id:)`、按作用域 `clearAll(includeStarred:)`）、[HistorySpotlightPanel.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/UI/History/HistorySpotlightPanel.swift)（搜索栏下方 `32pt` 胶囊过滤条 `全部 / ★ 星标 / 高频前 6 来源 App` + `@App`/`@star` 搜索叠加、卡片右上角星标圆钮与 `⌘S` 置顶、右键「删除」/ `⌘⌫` 单条删除、底栏「清理」菜单）与 [SettingsWindowController.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/UI/Settings/SettingsWindowController.swift)（新增「自动清理过期记录」与「手动清理历史」行）。

### 视觉与交互优化 & 缺陷修复（Changed / Fixed）
- **结构化 OCR 通透液态玻璃面板 & 表格多行折行单元格合并**：升级 [OCRResultPanel.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/Adapters/OCR/OCRResultPanel.swift) 与 [OCRDocumentRenderer.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/Adapters/OCR/OCRDocumentRenderer.swift)（原生 `.clear` 液态玻璃 + `OuterShadowView` 双层投影、去竖线横发丝表、Markdown 轻语法高亮与极轻底衬、4+ 列宽表最大宽度放宽至 `680pt`）；[TextRecognizer.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/Adapters/OCR/TextRecognizer.swift) 新增 `< 2ms` 纯 CoreGraphics 表格横分隔线检测，[StructuredOCR.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/Core/Domain/StructuredOCR.swift) 实现「横线主导 + 无横线纯几何/语境兜底」双模多行单元格合并与中英文自然拼接（[test-structured-ocr.sh](file:///Users/qianyuchen/work/screenshot/snapcut/scripts/test-structured-ocr.sh) 扩至 13 组场景全绿）。
- **修复打码二级浮岛隐藏滑杆误截点击**：[ToolbarPanel.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/UI/Editor/ToolbarPanel.swift) 为 `TBStrokeSlider` / `TBColorButton` / `BackdropOptionPillButton` 补齐 `isHiddenOrHasHiddenAncestor` 命中与悬停保护并开启 `detachesHiddenViews`，根治点击 `[模糊]` 时被隐藏态聚光灯压暗滑杆截获事件的问题。

---

## [0.4.0] — 2026-11-28（智能框选 4 级表格识别、标注二次编辑、拖拽出图、取色闭环与录屏裁剪转 GIF）

### 新增功能（Added）
- **智能框选（Smart Selection）与 4 级表格精准识别**
  - **纯 Core 候选栈融合与仲裁引擎**：新增 [SmartSelectionModel.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/Core/Domain/SmartSelectionModel.swift)（11 档候选类型含 `tableCell` / `tableRow` / `tableColumn` / `table` / `listItem` / `element` / `visualRect` / `textLine` 等）、[Ports.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/Core/Ports/Ports.swift) 扩展 `SmartElementProbing` / `SmartVisionDetecting`，及 16 组双口径自动化单测 [test-smart-selection.sh](file:///Users/qianyuchen/work/screenshot/snapcut/scripts/test-smart-selection.sh)。
  - **跨进程 AX + 冻结帧视觉双轨探测**：新增 [AXElementProber.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/Adapters/SmartSelect/AXElementProber.swift)（穿透自身全屏遮罩、`80ms` IPC 超时、独立串行队列、对 Electron/WebView/原生 App 通用会话级懒激活 `AXManualAccessibility` 与退场自动恢复、缺 `AXColumn` 时零 IPC 几何合成列矩形）与 [VisionSmartDetector.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/Adapters/SmartSelect/VisionSmartDetector.swift)（异步探测文本行、视觉大矩形与基于灰度栅格投影的**视觉表格网格切分**，覆盖图片内静态表格与无 AX 权限场景）。
  - **0ms 极速交互**：[OverlayController.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/UI/Overlay/OverlayController.swift) 与 [OverlayWindow.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/UI/Overlay/OverlayWindow.swift) 实现 0ms 阻塞上屏、160ms 平滑变形框、**单击智能框 0ms 秒进编辑态**、按住 `Option` 临时关闭智能框选、表格内默认优先选中单元格（贴表格外缘 8pt 吸附整表，滚轮 `单元格 → 行 → 列 → 整表` 逐级切换）与克制纯尺寸角标。
- **v0.4 一期 #1 · 已画标注二次编辑（Select / Move / Reshape / 原地改字 / 样式联动）**
  - 新增纯 Core 几何引擎 [AnnotationEditing.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/Core/Domain/AnnotationEditing.swift)（含 `AnnotationTextMetrics` 基线精确包围盒、7 种 Shape 操控柄与描边环穿透命中、拖拽变换纯函数）并扩展 [AnnotationModel.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/Core/Domain/AnnotationModel.swift) 的 `previewReplace` / `commitMutation` / `replace` / `remove` / `updateStyle`；新增 16 组独立单测 [test-annotation-editing.sh](file:///Users/qianyuchen/work/screenshot/snapcut/scripts/test-annotation-editing.sh)。
  - 更新 [OverlayWindow.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/UI/Overlay/OverlayWindow.swift)、[OverlayController.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/UI/Overlay/OverlayController.swift) 与 [ToolbarPanel.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/UI/Editor/ToolbarPanel.swift)：无工具态单击选中标注拖拽平移/拉柄调形、双击文字标注原地无偏移改字、选中时自动浮出颜色/线宽胶囊实时调样式（单次 `⌘Z` 撤销）、`Delete` 单条删除、方向键微调标注位置、`Esc` 优先退选中态。
- **v0.4 一期 #2 · 随手拖拽出图（Drag-out）**
  - 新增共享原生文件拖拽底座 [ImageDragHelper.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/UI/Export/ImageDragHelper.swift)（标准 `public.file-url` 负载 + 144dpi 临时 PNG 滚动保留 24 份 + 文件名安全闸门，零重编码 APFS 硬链接清洗含 `:` 的历史 ISO8601 文件名以兼容大象/飞书/微信/浏览器）。
  - 打通三处入口：桌面贴图左上角悬停「拖出」胶囊与 `⌃+拖拽`（[PinContentView.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/Adapters/Pin/PinContentView.swift)、[PinWindowController.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/Adapters/Pin/PinWindowController.swift)）、视觉记忆库卡片直拖原图（[HistorySpotlightPanel.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/UI/History/HistorySpotlightPanel.swift)、[HistoryStore.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/Adapters/History/HistoryStore.swift)、[AppCoordinator.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/App/AppCoordinator.swift)）与右下角导出 Toast 卡片直拖（[CaptureToast.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/UI/Notification/CaptureToast.swift)）。
- **v0.4 一期 #3 · 选区放大镜多格式取色闭环（`C` + `⇧C` + 色卡 Toast）**
  - 扩展 [FrozenSampler.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/UI/Overlay/FrozenSampler.swift) 新增 `ColorCopyFormat`（`HEX` / `RGB` / `HSL` 轮换与持久化）与等宽不跳动放大镜底栏；[OverlayWindow.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/UI/Overlay/OverlayWindow.swift) 支持选区态 `⇧C` 实时切换格式、`C` 复制并弹出 [CaptureToast.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/UI/Notification/CaptureToast.swift) 圆角色卡芯片轻提示。
- **v0.4 二期 #5 · 录屏预览窗头尾快速裁剪 + MP4 一键转 GIF**
  - 新增纯 Core 裁剪区间模型 `VideoTrimRange` / `GIFConversionOptions`（[RecordingModel.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/Core/Domain/RecordingModel.swift)）、`VideoPostProcessing` 端口（[Ports.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/Core/Ports/Ports.swift)）与 12 组双口径单测 [test-video-trim.sh](file:///Users/qianyuchen/work/screenshot/snapcut/scripts/test-video-trim.sh)。
  - 新增 [VideoPostProcessor.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/Adapters/Recording/VideoPostProcessor.swift)（接入 [PortConformances.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/Adapters/PortConformances.swift)）：`AVAssetExportPresetPassthrough` 优先无损快裁（失败自动降级重导出并清理半成品，支持同路径原子就地替换），以及双趟 `AVAssetReader` 顺序解码流式 MP4 转循环 GIF（完整兼容 VFR 静止画面与 B 帧，60 秒硬上限 + 20–60 秒自动温和降帧缩边、450 帧封顶与取消清理）。
  - 升级 [VideoPreviewPanel.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/UI/Recording/VideoPreviewPanel.swift) 与 [AppCoordinator.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/App/AppCoordinator.swift)：进度条新增磨砂白左右头尾裁剪柄（拖动实时预览首/尾帧、自动在裁剪区间内循环播放、顶栏实时显示保留区间），裁剪后浮现「应用裁剪」原地替换并重播，「转 GIF」自动按当前裁剪区间转换带实时百分比进度并无缝切换至内置 `GIFPreviewPanel`。
- **v0.4 二期 #6 · 智能框选悬停按 `O`/`P` 一步直达 + 键盘 `↑`/`↓` 切层**
  - 更新 [OverlayWindow.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/UI/Overlay/OverlayWindow.swift) 与 [OverlayController.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/UI/Overlay/OverlayController.swift)：悬停命中智能框选（或贴边全屏）时，按 `↑`/`↓` 逐级外扩/内缩候选层；直接按 `O`（或用户自定义取字键）跳过编辑态直出结构化 OCR 面板、按 `P`（或自定义贴图键）0ms 裁冻结帧直接贴图上屏并写入历史记录。

### 视觉与交互优化 & 缺陷修复（Changed / Fixed）
- **辅助功能权限完整引导与拖拽授权浮窗**：[TCCPermission.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/Adapters/Permission/TCCPermission.swift)、[SettingsWindowController.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/UI/Settings/SettingsWindowController.swift)、[PermissionDragOverlay.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/UI/Permission/PermissionDragOverlay.swift) 与 [DragSourceCoordinator.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/UI/Permission/DragSourceCoordinator.swift) 补齐设置页「辅助功能」权限状态与「去授权…」入口、截图遮罩可关闭顶部提示条及 `TargetPermission.accessibility` 拖拽授权浮窗（实时轮询 `AXIsProcessTrusted()`）。
- **设置面板四页顶栏统一固定对齐**：[SettingsWindowController.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/UI/Settings/SettingsWindowController.swift) 将四个分页重构为 `installFixedHeaderPage`（标题固定在 `top + 46pt` 与左侧「设置」齐平，仅下方卡片区滚动，关闭 `automaticallyAdjustsContentInsets`）。
- **根治截图回车复制误触发外部剪贴板 OCR 提示**：[ClipboardWriter.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/Adapters/Clipboard/ClipboardWriter.swift) 与 [ClipboardImageWatcher.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/Adapters/Clipboard/ClipboardImageWatcher.swift) 建立四层自写拦截（私有 pasteboard 标记 `app.snapcut.own-clipboard-write`、同步推进游标、取消在途探测与 3 秒同尺寸冷却指纹）。
- **托盘菜单精简**：[TrayMenu.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/UI/Tray/TrayMenu.swift) 与 [StatusItemController.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/UI/Tray/StatusItemController.swift) 移除多余的「隐藏/显示全部贴图」菜单项（保留 `⌥⌘P` 快捷键能力）。

---

## [0.3.0] — 2026-11-28（区域录屏 GIF/MP4、双路实时混音、结构化 OCR 与贴图实况文本）

### 新增功能（Added）
- **外部剪贴板图片智能感知 & 工具栏瘦身**
  - 新增 [ClipboardImageWatcher.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/Adapters/Clipboard/ClipboardImageWatcher.swift) 与全链路 `ClipboardWriter.markOwnWrite()` 自写过滤：0.6s 轻量监听系统剪贴板外部复制图片（兼容像素图与 Finder 静态图片文件，排除 GIF 动图与 `< 48px` 小图标），复用共享 `VisionKit` 后台静默探测，**仅当检测到文字或二维码时**轻浮提示（纯表情包/照片 0 打扰）。
  - 扩展 [CaptureToast.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/UI/Notification/CaptureToast.swift) 新增外部图片轻提示卡片（缩略图 +「贴图划词」/「提取排版」双钮 + 4.5s 自动淡出与悬停暂停）；点「贴图划词」直接透传预分析 `ImageAnalysis` 给 [PinWindowController.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/Adapters/Pin/PinWindowController.swift)，0ms 瞬间直达原生实况文本划词态。
  - [ToolbarPanel.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/UI/Editor/ToolbarPanel.swift)：从主栏移除「取字 (`O`)」按钮保持精简，将其收进 `•••` 更多菜单留后门并保留快捷键 `O`。
  - [AppSettings.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/Core/Domain/AppSettings.swift)、[SettingsWindowController.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/UI/Settings/SettingsWindowController.swift)、[TrayMenu.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/UI/Tray/TrayMenu.swift)、[StatusItemController.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/UI/Tray/StatusItemController.swift) 与 [AppCoordinator.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/App/AppCoordinator.swift)：新增「通用 ▸ 外部复制含文字图片时轻提示」开关，以及托盘与 `⌥⌘H` 光标菜单的动态剪贴板图片快捷入口。
- **桌面贴图原生实况文本（macOS VisionKit Live Text）**
  - 新增 [PinLiveTextOverlay.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/Adapters/Pin/PinLiveTextOverlay.swift) 并升级 [PinWindow.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/Adapters/Pin/PinWindow.swift)、[PinContentView.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/Adapters/Pin/PinContentView.swift) 与 [PinWindowController.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/Adapters/Pin/PinWindowController.swift)：贴图弹出后后台共享 `ImageAnalyzer` 静默分析文字与二维码；检测到文字时右上角悬停按钮组于关闭键左侧柔显同源 `text.viewfinder` 圆钮（或按 `T` / 右键切换），0ms 瞬间开启非翻转坐标像素级贴合的原生 `ImageAnalysisOverlayView` 图上逐字划词与 Data Detectors。
  - 划词态保留滚轮/双指缩放与 `⌘+拖` 移动，窗口级 `performKeyEquivalent` 兜底无主菜单栏下的 `⌘C` 复制选中文字、`⌘A` 全选与 `Esc` 先退出划词再关贴图；右键菜单同步直达「结构化取字…」呼出 Markdown/真表格面板。
- **结构化 OCR 文档识别、原生富文本预览与多格式剪贴板（零 WebView）**
  - **纯 Core 结构化文档引擎**：扩展 [StructuredOCR.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/Core/Domain/StructuredOCR.swift) 与 [TextRecognizer.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/Adapters/OCR/TextRecognizer.swift)，基于 Vision 归一化包围盒 0ms 本地解析出 `OCRDocument` AST（`H1/H2` 标题、自然段软换行合并与空行/缩进/短行拆段、无序/有序列表含二级嵌套与悬挂折行归并、以及**图文/表格混排局部表格切片**），一键输出 GFM Markdown、安全转义语义 HTML 与干净纯文本；新增独立自动化验证脚本 [test-structured-ocr.sh](file:///Users/qianyuchen/work/screenshot/snapcut/scripts/test-structured-ocr.sh)（Release & Debug 9×2 场景全绿）。
  - **原生富文本渲染与双格式剪贴板**：新建 [OCRDocumentRenderer.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/Adapters/OCR/OCRDocumentRenderer.swift) 并升级 [OCRResultPanel.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/Adapters/OCR/OCRResultPanel.swift)，直接复用原生 `NSTextView`（`NSAttributedString` + `NSTextList` + `NSTextTable`）呈现所见即所得排版；仅在检出真实文档结构时于标题栏右侧显示明暗自适应 `[ 排版 | Markdown ]` 切换胶囊（支持 `⌘M` 瞬切，普通单段纯文本零打扰）；「排版」态整篇或**局部划选 `⌘C`** 均原子写入 `HTML + RTF + 纯文本`（粘进飞书 / Notion / Word / 备忘录直接还原真表格与真列表），底部双按钮支持一步直出排版或 Markdown 且完整保留手动编辑修订。
- **区域 GIF 录制与带双路实时混音的 MP4 录屏（六边形完整闭环，Wave 1–3）**
  - **Core 领域与端口**：新增纯 Core 模型 [RecordingModel.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/Core/Domain/RecordingModel.swift)（`RecordingFormat` / `RecordingOptions` / `RecordingPhase` / `RecordingResult` / `RecordingGeometry` 偶数像素与 1x 缩放对齐），扩展 [AppSettings.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/Core/Domain/AppSettings.swift) 持久化录制参数与全局/编辑器热键（默认 `⌥⌘R` / `⌥⌘G`、编辑器 `R` / `G`），并在 [Ports.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/Core/Ports/Ports.swift) 定义 `ScreenRecording`、`ScreenRecordingEvent.audioLevels(system:microphone:)` 与 `ClipboardWriting.writeFileURL(_:)`。
  - **采集、归一化与双路实时混音适配器**：新增 [SCKScreenRecorder.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/Adapters/Recording/SCKScreenRecorder.swift)、[AudioFormatNormalizer.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/Adapters/Recording/AudioFormatNormalizer.swift) 与 [AudioTrackMixer.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/Adapters/Recording/AudioTrackMixer.swift)：
    - 基于 `SCStream` 进程级排除 Snapcut 自身浮层不入镜；GIF 走独立串行编码队列 `gifEncodeQueue` + `CGImageDestination` 流式写盘（`10–24 fps`、1x 轻量 / 原画质、真实帧间时长）；
    - MP4 走 `AVAssetWriter` H.264 硬件编码（`30/60 fps`、偶数像素铺满、静止画面尾帧补齐）；支持自由独立开关系统声音与麦克风，任意源设备经 `AudioFormatNormalizer` 归一化为 `48kHz / 2ch / Float32`（单声道双耳居中、热插拔自动重建转换器）；
    - **Wave 3 双路实时混音 & 主时钟校准**：系统声与麦克风同时开启时，由 `AudioTrackMixer` 基于首帧视频 `anchorPTS` 以整数采样索引实时混成**单条全平台兼容 160kbps Stereo AAC 音轨**（1024-sample AAC 原生帧长连续输出、60ms 非阻塞抖动窗热插拔静音兜底、`±2.5ms` 包边界微抖动吸附、`knee=0.85 → ceiling=0.99` `tanh` 软削波防爆音）；完善 `pause()` 尾音冲刷、`resume()` 跨暂停滞留包拦截 + 重采样器 `flushState()` 以及 `finalizeMP4()` 音画联合收口；新增独立自动化验证脚本 [test-audio-mixer.sh](file:///Users/qianyuchen/work/screenshot/snapcut/scripts/test-audio-mixer.sh)（Release & Debug 8×2 真实 PCM 波形场景全绿）。
  - **多入口、统一视觉控制栏与实时波形动效**：主工具栏动作区提供「录制视频 (`R`)」、`•••` 更多菜单提供「录制 GIF (`G`)」（拼贴编辑器通过 `Capabilities.supportsRecording` 屏蔽），托盘菜单与 `⌥⌘H` 兜底菜单提供直接入口与录制中「停止/放弃」项，设置 ▸ 快捷键面板补齐全部录屏热键配置；[RecordingControlBar.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/UI/Recording/RecordingControlBar.swift) 全面 1:1 对齐 `ToolbarPanel` 视觉 token（同心圆角、无边框尺寸标签、等宽定宽防 `30/60 fps` 切换位移、`TBIconButton` 同款内嵌高亮）；录制态配备手机风格红环红方停止按钮与加宽 5 柱对称灵动岛声波徽章（混音前独立采集系统声蓝 / 麦克风绿电平，互不污染）。
  - **内置 HUD 预览窗与可点击动作 Toast**：新增深色 HUD 磨砂玻璃内置播放器 [GIFPreviewPanel.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/UI/Recording/GIFPreviewPanel.swift) 与 [VideoPreviewPanel.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/UI/Recording/VideoPreviewPanel.swift)（MP4 支持 `AVPlayer` 循环播放、进度条拖拽寻址、`Space`/`←`/`→`/`M`/`Esc` 快捷键，以及关闭/丢弃前立即释放文件句柄）；[CaptureToast.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/UI/Notification/CaptureToast.swift) 弹出可点击展开的完成卡片，提供「复制文件」「访达」「预览」「丢弃」快捷操作。
  - 涉及文件：`Sources/Core/Domain/RecordingModel.swift`、`Sources/Core/Domain/AppSettings.swift`、`Sources/Core/Ports/Ports.swift`、`Sources/Core/Shared/Log.swift`、`Sources/Adapters/Recording/SCKScreenRecorder.swift`、`Sources/Adapters/Recording/AudioFormatNormalizer.swift`、`Sources/Adapters/Recording/AudioTrackMixer.swift`、`Sources/Adapters/Clipboard/ClipboardWriter.swift`、`Sources/Adapters/PortConformances.swift`、`Sources/UI/Recording/RecordingControlBar.swift`、`Sources/UI/Recording/RecordingOverlayViews.swift`、`Sources/UI/Recording/GIFPreviewPanel.swift`、`Sources/UI/Recording/VideoPreviewPanel.swift`、`Sources/UI/Editor/TBIcon.swift`、`Sources/UI/Editor/ToolbarPanel.swift`、`Sources/UI/Editor/EditorKeyRouter.swift`、`Sources/UI/CollageEditor/CollageEditorWindowController.swift`、`Sources/UI/Overlay/OverlayWindow.swift`、`Sources/UI/Overlay/OverlayController.swift`、`Sources/UI/Export/ExportCoordinator.swift`、`Sources/UI/Notification/CaptureToast.swift`、`Sources/UI/Tray/TrayMenu.swift`、`Sources/UI/Tray/StatusItemController.swift`、`Sources/UI/Settings/SettingsWindowController.swift`、`Sources/App/AppCoordinator.swift`、`scripts/TestAudioMixerMain.swift`、`scripts/test-audio-mixer.sh`、`project.yml`

### 缺陷修复（Fixed）
- **视觉记忆（Spotlight）冷启动首开卡顿与连按秒关根治（1.46s → < 30ms）**：
  - [HistoryStore.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/Adapters/History/HistoryStore.swift)、[HistorySpotlightPanel.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/UI/History/HistorySpotlightPanel.swift)、[AppCoordinator.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/App/AppCoordinator.swift)：将弹窗同步遍历解码 30 张 4K/长图 PNG 改为「纯内存缓存 0 I/O 瞬弹 + 后台 4 并发首屏前 9 张优先异步渐进补图（`kCGImageSourceShouldCacheImmediately`）+ 冷启动 1.2s 后后台低优先级静默预热首屏 9 张缩略图」，彻底消除首次唤起卡顿 1.5s 及卡顿期间重复按键导致的闪退感。
- **录制控制栏分隔线显色与光学间距优化**：
  - [RecordingControlBar.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/UI/Recording/RecordingControlBar.swift)：分隔线改为明暗自适应 `BarHairlineView`（修复深色系统下在浅色玻璃上画出隐身白线的问题），将录制态控制键收进紧凑 `actionsRow` 并按光学留白平衡声波胶囊与暂停键间距。
- **滚动截图来回滚动防重复拼接、触底自动完成加固与防跳顶闪屏**：
  - [Stitcher.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/Core/Domain/Stitcher.swift)：废除用剥离顶栏后的 `CanvasWindow` 切片作为主参考，改为维护原始关键帧档案（上限 12 帧，保留顶/底锚点）+ 主位移估计始终基于相邻原始帧（保留 sticky header/sidebar 屏蔽）+ 顶/底边界防重闸门与向下滚动后严格 `Prepend` 守卫，彻底消除固定侧栏与高重复表格页来回滚动时的位置漂移与重复拼接。
  - [OverlayController.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/UI/Overlay/OverlayController.swift) & [OverlayWindow.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/UI/Overlay/OverlayWindow.swift)：修复 4K 60fps 队列持续非空导致触底自动完成饿死的问题（改为 `0.36s` 零增长 + 静态撞墙帧蓄力触发）；放宽边界容差（64–220px 兼容橡皮筋回弹）；退出滚动完成/清理时不再恢复冻结的页面顶部背景，彻底消除触底自动完成瞬间“跳回页面顶部再闪回底部”的闪烁；同时支持拖拽框选期间直接按 `Enter`/`⌘S`/编辑热键即时提交选区（绕开 macOS 三指拖移抬手延迟）。
  - [TestStitchMain.swift](file:///Users/qianyuchen/work/screenshot/snapcut/scripts/TestStitchMain.swift)：新增用例 13（固定顶栏 + 固定左侧栏 + 重复表格剧烈来回滚动），Release & Debug 13 个用例全部通过。

---

## [0.2.0] — 2026-11-22（可分发：发版流水线 + 自动更新）

### 新增功能（Added）
- **自动更新（Sparkle 2 + EdDSA appcast）**：新增 `AppUpdating` 端口与 `SparkleUpdater` 适配器（appcast 走 GitHub Releases 的 `latest` 指针，公钥写死 `SUPublicEDKey`，私钥在本机钥匙串 account `snapcut`），入口三处：菜单栏「检查更新…」、⌥⌘H 光标兜底菜单、设置 ▸ 关于「检查更新 / 每日自动检查」卡。
  - 后台 App（`LSUIElement`）必须显式声明 gentle reminders，否则 Sparkle 会警告"用户不会注意到更新提示"且后台发现的更新弹不出来 —— `GentleReminderDelegate` 补齐并逐事件落日志（`update.scheduled` / `update.willShow` / `update.sessionFinished`）。
  - 涉及文件：`Sources/Core/Ports/Ports.swift`、`Sources/Adapters/Update/SparkleUpdater.swift`、`Sources/Adapters/PortConformances.swift`、`Sources/UI/Settings/SettingsWindowController.swift`、`Sources/UI/Tray/TrayMenu.swift`、`Sources/UI/Tray/StatusItemController.swift`、`project.yml`
- **发版流水线（一条命令出可分发包）**：`scripts/release.sh <版本号>` = 架构守卫 → 写版本号进 `project.yml`（唯一真源）+ 构建号用时间戳 → `xcodegen generate` → Release(arm64) 构建 + 本地证书重签名（含内嵌 Sparkle.framework）→ DMG → `sign_update` EdDSA 签名 → 自写 `appcast.xml`；`scripts/make-dmg.sh` 单独出包并断言版本号/公钥长度/签名有效性；`make release VERSION=x.y.z` 收口。
  - 不用 Sparkle 的 `generate_appcast`：它会在缺公钥时**静默**生成没有 `edSignature` 的 appcast（更新永远"已是最新"且查不出原因）。
  - 文档：`docs/08-release-and-autoupdate.md`（发版四步 / 版本号口径 / 两道签名校验 / 密钥管理 / 症状→排查表 / 本地端到端验证）。

---

## [Unreleased] — 2026-11-20 ~ 2026-11-21（v0.2 体验精修与架构收口）

### 新增功能（Added）
- **M4 · 贴图工作台 & 结构化取字（完成 `T4.1`–`T4.4`）**
  - **贴图全局隐藏/唤回（Boss Key `⌥⌘P`）**：新增 `PinWindowController.toggleAllVisibility()` 与 `PinMagnetRegistry.setAllGroupPanelsHidden(_:)`，一键隐藏/原位恢复全部桌面贴图、拼贴磨砂玻璃托盘与顶栏（完整保留分组、坐标与透明度），同步接入全局热键 `⌥⌘P` 及托盘菜单入口。
  - **拼贴顶栏一键复制拼图**：在 `GroupBorderPanel` 顶栏新增「复制」快捷按钮（`doc.on.doc`），复用 `PinAssembleEngine.compose` 一步合成写入剪贴板与历史记录并弹出可点开重编的 Toast，不销毁桌面拼贴组。
  - **贴图 50% 重叠对比模式**：新增 `PinWindowController.toggleCompareOpacity()` / `resetOpacity()`，支持右键菜单「对比模式 50% (D)」及快捷键 `D` / `5` 瞬切 50%↔100% 透明度、`0` 复位 100%（带 HUD 反馈）。
  - **取字结构化识别（二维码直达 + Markdown 表格复制）**：新增纯 Core `StructuredOCR`（安全协议 URL 校验 + 几何列聚类 GFM Markdown 表格识别，7/7 单测通过）；`TextRecognizer.recognizeStructured` 单次并发执行文本 OCR 与 QR 码检测；`OCRResultPanel` 自动展示二维码动作条（打开链接 / 复制二维码，纯二维码截图紧凑无空正文）与底部「复制 Markdown 表格」按钮。
  - 涉及文件：`Sources/Core/Domain/StructuredOCR.swift`、`Sources/Core/Ports/Ports.swift`、`Sources/Adapters/PortConformances.swift`、`Sources/Adapters/OCR/TextRecognizer.swift`、`Sources/Adapters/OCR/OCRResultPanel.swift`、`Sources/Adapters/Pin/PinWindowController.swift`、`Sources/Adapters/Pin/PinMagnetRegistry.swift`、`Sources/Adapters/Pin/GroupBorderPanel.swift`、`Sources/Adapters/Pin/PinContentView.swift`、`Sources/UI/Overlay/OverlayController.swift`、`Sources/UI/CollageEditor/CollageEditorWindowController.swift`、`Sources/UI/Tray/TrayMenu.swift`、`Sources/UI/Tray/StatusItemController.swift`、`Sources/App/AppCoordinator.swift`
- **M3 · 克制的一键画框美化（Smart Backdrop，完成 `T3.1`–`T3.4`）**
  - 新增纯 Core `BackdropStyle` 模型与 `BackdropLayout` 画布几何引擎（6 套 Apple 风格克制预设：浅雾灰/柔白/深曜石/暖霞/森海/冰蓝，3 档边距 24/40/64pt，`自动`/`16:9`/`4:3` 精确居中，偏好记忆且新截图默认关闭不打扰极速裸截图；独立单测通过）。
  - 扩展 `CGRenderer` 新增边缘主色采样均衡（`detectEdgeColor` + `effectiveBalanceInset`）与 1x/2x Retina 无锯齿画框渲染管线（`renderWithBackdrop`：线性渐变底 + 双层 Apple 柔影 + 连续圆角裁切 + 0.5pt 发丝边，预览与导出共用同一几何与绘制路径）。
  - 编辑器工具栏新增 `sparkles.rectangle.stack` 画框美化按钮与快捷键 `B` 瞬切，并仅在开启时于主栏上方轻浮展示 `.clear` Liquid Glass 单行微调胶囊 `SmartBackdropPillPanel`（色板圆点 / 边距 / 比例 / 均衡留白开关，智能避让智能打码胶囊），标注交互仍在原图坐标零偏移工作且所见即所得导出。
  - 涉及文件：`Sources/Core/Domain/BackdropStyle.swift`、`Sources/UI/Annotate/CGRenderer.swift`、`Sources/UI/Editor/TBIcon.swift`、`Sources/UI/Editor/ToolbarPanel.swift`、`Sources/UI/Editor/EditorSession.swift`、`Sources/UI/Overlay/OverlayWindow.swift`、`Sources/UI/Overlay/OverlayController.swift`、`Sources/UI/CollageEditor/CollageEditorWindowController.swift`
- **M2 · 视觉记忆库 & 可反悔矢量重编（Visual Memory，完成 `T2.1`–`T2.5`）**
  - 扩展纯 Core `AnnotationModel` 与全部 7 种 `Shape` 支持 `Codable`/`Sendable` 往返无损序列化，并在 `AnnotationStore` 新增 `restore(annotations:)` 逐条重建撤销栈；新增纯 Core `HistoryRecord`、`EditableSessionPayload`、`HistoryCaptureMetadata` 与 `HistorySearch`（多词 AND 过滤 + 相关度/时间排序 + 命中摘要提取，独立单测通过）。
  - 升级 `HistoryStore`：完整兼容存量 30 条旧历史索引，最近 20 条带标注导出自动保存 `<id>.base.png` + `<id>.annotations.json` 可重编 sidecar；新增低优先级串行后台 Vision OCR 索引队列与启动后低优先级存量补齐（不抢占前台截屏与启动 CPU）。
  - 新增明暗自适应 Liquid Glass 速搜浮窗 `HistorySpotlightPanel`（默认全局热键 `⌥⌘V` 及托盘入口）：3 列缩略图流、可重编角标、命中文本强调高亮与全键盘导航（`↑↓←→` 选卡、`↩` 复制原图、`⌘E` 重新编辑、`⌘P` 贴图、`⌘C` 复制识别文字、`Esc` 退出并归还焦点）。
  - 实现非破坏性矢量重编：点击刚复制的 Toast 或从视觉记忆按 `⌘E` 重开时自动按比例还原干净底图与全部矢量标注层，支持直接 `⌘Z` 逐条撤销与继续追加。
  - 设置窗口「通用 → 历史」新增「后台自动识别历史文字」开关，「快捷键 → 全局热键」新增「视觉记忆搜索」自定义录制与全量热键冲突检测（即时重绑生效）。
  - 涉及文件：`Sources/Core/Domain/AnnotationModel.swift`、`Sources/Core/Domain/HistoryRecord.swift`、`Sources/Core/Domain/AppSettings.swift`、`Sources/Core/Ports/Ports.swift`、`Sources/Adapters/History/HistoryStore.swift`、`Sources/UI/History/HistorySpotlightPanel.swift`、`Sources/UI/Editor/EditorSession.swift`、`Sources/UI/Overlay/OverlayController.swift`、`Sources/UI/Settings/SettingsWindowController.swift`、`Sources/UI/Tray/TrayMenu.swift`、`Sources/UI/Tray/StatusItemController.swift`、`Sources/App/AppCoordinator.swift`
- **M1 · 智能一键脱敏（Auto-Redact，完成 `T1.1`–`T1.4`）**
  - 新增纯 Core 本地敏感信息检测引擎 `SensitiveTextDetector`（覆盖邮箱、中国/国际手机号、OpenAI/Anthropic/GitHub/AWS/阿里云/腾讯云/Slack API Key、Bearer Token、JWT、URL/配置密钥值、IPv4 地址与 18 位身份证号，排除 `127.0.0.1` / `0.0.0.0` 及占位示例，重叠自动去重；独立 7/7 单测通过）。
  - 扩展 `TextRecognizing` 端口与 `TextRecognizer.detectSensitiveRegions`：本地离线 Vision OCR 关闭语言纠错以原样保留密钥串，通过 `candidate.boundingBox(for:)` 精准定位词级包围盒，不误盖同行正常文字。
  - 扩展 `AnnotationStore` 批处理提交 `addBatch(_:)` 与单项点消 `removeAutoRedacted(at:)`：一次 `⌘Z` 整体撤销整轮自动脱敏，也支持在马赛克工具下悬停虚线高亮 + 单击取消某处误遮（同样可 `⌘Z` 恢复）。
  - 新增仅在选中马赛克工具时于其上方轻浮出现的 Liquid Glass 胶囊 `✦ 智能打码 ⇧M`（亦可在编辑态任意时刻按 `⇧M` 直接触发），命中后短暂闪现轻蓝轮廓并弹出顶部结果提示，不入导出图。
  - 涉及文件：`Sources/Core/Domain/SensitiveTextDetector.swift`、`Sources/Core/Ports/Ports.swift`、`Sources/Adapters/OCR/TextRecognizer.swift`、`Sources/Adapters/PortConformances.swift`、`Sources/Core/Domain/AnnotationModel.swift`、`Sources/UI/Editor/ToolbarPanel.swift`、`Sources/UI/Overlay/OverlayController.swift`、`Sources/UI/Overlay/OverlayWindow.swift`、`Sources/UI/CollageEditor/CollageEditorWindowController.swift`
- **开机自动启动设置项（原生登录项）**
  - 新增基于 macOS `SMAppService.mainApp` 的登录项适配器，以系统真实登录项状态为唯一真相源；若处于 `.requiresApproval` 则展示一键跳转「系统设置 → 登录项」。
  - 在设置窗口「通用」页顶部新增「启动 · 登录时自动启动」卡片，并为设置页补齐透明 `NSScrollView` 顶部对齐滚动容器。
  - 涉及文件：`Sources/Adapters/Settings/LaunchAtLoginManager.swift`、`Sources/UI/Settings/SettingsWindowController.swift`
- **贴图与拼贴交互重构（松手吸附 + 柔和智能对齐 + 磨砂玻璃托盘）**
  - 彻底移除拖中位置劫持与磁滞死区：单卡拖动全程 1:1 自由跟随；靠近他卡进入吸附区仅展示不拦截鼠标的纯视觉鬼影框与参考线，松手后 `160ms easeOutStrong` 顺滑滑入成组。
  - 新增柔和边/中线对齐（上/下/中 Y、左/右/中 X 仅在 `≤16pt` 内轻吸对齐并显示参考线，用户刻意错位时不强行拉齐）。
  - 组内单卡直接拖离超过 `44pt` 自动自然脱离组（托盘柔淡提示），不再强依赖 `⌥+拖`。
  - 取消单卡 9pt 不透明白垫与成组尺寸跳变，改为底层统一 `.popover` 通透磨砂玻璃托盘（`GroupBackdropPanel`，透明度 `0.72` + 独立 `0.5pt` 发丝边框）+ 顶部悬浮玻璃胶囊（`已拼贴 · N 张 | 合并拼图 | 拆分 | ×`），支持 `Esc` 关闭整组。
  - 点击「合并拼图」改为原位无缝进入一体化无边框 Apple 编辑器（替代旧版暗色标题栏 `CollageEditorWindowController`）。
  - 涉及文件：`Sources/Core/Domain/MagnetGroup.swift`、`Sources/Adapters/Pin/SnapFeel.swift`、`Sources/Adapters/Pin/GroupBorderPanel.swift`、`Sources/Adapters/Pin/PinMagnetRegistry.swift`、`Sources/Adapters/Pin/PinWindowController.swift`、`Sources/Adapters/Pin/PinContentView.swift`、`Sources/Adapters/Pin/PinAssembleEngine.swift`、`Sources/UI/Overlay/OverlayController.swift`、`Sources/App/AppCoordinator.swift`
- **单屏聚焦唤起 & 边缘触发全屏**
  - 唤起区域截图时仅锁定鼠标当前所在显示器（不再打扰另一块外接/内建屏），且默认不自动框选全屏，仅当鼠标贴近屏幕边缘时平滑变形进入整屏预览。
  - 涉及文件：`Sources/UI/Overlay/OverlayController.swift`、`Sources/UI/Overlay/OverlayWindow.swift`

### 视觉与交互优化（Changed）
- **唤起窗口多屏居中、视觉记忆面板快捷键自定义、托盘精简与延时倒计时去白角**
  - 新增 `DisplayRegistry.screenAtMouse()` / `centerOrigin(for:on:)`：`HistorySpotlightPanel`、`SettingsWindowController`、`CountdownHUD` 与 `OnboardingWindow` 统一在光标当前所在显示器上正居中唤起。
  - `AppSettings` 新增 `spotlightHotkeys`（`copyImage` / `reopenEdit` / `pin` / `copyOCR`），设置窗口「快捷键」页新增「视觉记忆面板（搜索浮窗内生效）」分组支持自定义录入与冲突校验（支持 `Return` 与 `F1`–`F12`），`HistorySpotlightPanel` 底部键帽提示、右键菜单与按键分发实时同步用户自定义配置。
  - 移除托盘菜单中与视觉记忆面板重复的「历史记录」30 条文本子菜单，保留更丰富的「搜索视觉记忆」入口。
  - 重构 `CountdownHUD` 为 `DesignTokens.Mat.liquidGlass` + `OuterShadowView`（`hasShadow = false`），彻底消除延时倒计时卡片圆角四周残留的白色直角伪影，改用明暗自适应文本色保证白底/暗底皆清晰可读。
  - 视觉记忆面板升级为**高晶液态玻璃**（`DesignTokens.Mat.crystalGlassTint` `α=0.42` 对齐工具栏通透度并锁定 `.aqua` 明亮质感，去除所有外沿白线，纯靠 `OuterShadowView` 双层投影与原生玻璃折射切分明暗背景，卡片改用清透纯白晶面衬底）；底部快捷键键帽徽章（`SpotlightKbdCapsule`）、快捷操作按钮与条数徽标保持不透明实底胶囊（`α=0.96~0.98` + 高对比深墨字色），保证底层文字不透字干扰阅读。
  - **补全真实「截图音效」实现**：新增 `CaptureSoundPlayer` 优先加载 macOS 原生系统截图快门音 `Screen Capture.aif`（回落 `Grab.aif` / `Tink`），在区域/全屏/滚动/拼贴的复制、保存、快速保存与贴图导出完成时刻读取 `AppSettings.playCaptureSound` 播控，在设置开启开关时同时触发一次试听反馈。
  - **滚动截图引擎升级为 `SCStream` 60fps 连续流（根治高速滚动「滚动过快」断层）**：
    - 重构 [ScrollCaptureController.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/Adapters/Scroll/ScrollCaptureController.swift) 放弃早期的 `SCScreenshotManager.captureImage` 120ms 串行轮询（实测仅 ~7fps），改用 ScreenCaptureKit **`SCStream` 60fps 连续视频流**（GPU 侧按 `sourceRect` 直接裁剪、进程级排除自身浮层、`CVPixelBuffer` sRGB 零阻塞拷贝），静止时 0 推帧 0 功耗，滑动瞬间跑满 60fps，允许的滑动速度上限提升约 8 倍。
    - [OverlayController.swift](file:///Users/qianyuchen/work/screenshot/snapcut/Sources/UI/Overlay/OverlayController.swift) 将单槽 `scrollPendingFrame` 升级为有界 FIFO 队列（上限 `24` 帧）承接高速甩屏突发帧、在 `finishScrollCapture` 收尾时先排空尾部缓冲帧再合成，并为 60fps 边界撞墙自动收尾新增 `0.32s + ≥4 帧` 时间门控防误触。
    - 修复长图/独立编辑器双指缩放时工具栏随非居中缩放锚点不断向左/侧方漂移的问题：`zoomStandaloneSelection(to:)` 缩放与平移过程中保持工具栏稳妥锚定不动，同时 `ToolbarPanel.originBelow` 对跨屏超大画布改用可视交集中心定位。
  - **工具栏排版与连续线宽回归（滚动截图移至取字前 + 无极粗细滑杆）**：
    - 将「滚动截图」（`206`）从标注工具区移至工具栏后段「取字（OCR）」按钮正前方，`AppSettings.defaultToolbarOrder` / `toolbarOrderSafe()` 与设置页「工具栏排序」同步精简为纯标注工具 `1–7`。
    - 将线宽控件由细/中/粗 3 档圆点重构为自定义苹果风格连续无极滑杆 `TBStrokeSlider`（下限保持 `2.0pt` 对齐原「细」档，连续调节上限至 `10.0pt`，支持点击跳转、顺滑拖拽与滚轮精细微调并实时浮显 `线宽 X.X pt`），序号徽标 `CGRenderer.drawSequenceBadge` 同步改为连续线宽缩放映射。
  - **工具栏与悬浮浮层彻底告别深浅变化与闪烁并恢复 `1/2/3/4` 滑移动效**：
    - 移除 `ToolbarPanel` 根据截屏背景亮度实时切换 `.aqua`/`.darkAqua` 的逻辑；针对 macOS 26 原生 `NSGlassEffectView` 内部硬编码 `CABackdropLayer.tracksLuma = 1` 引起的跨 App（Antigravity → CatPaw IDE）首帧闪跳，改用基于 `.aqua` `.menu` 澄澈模糊 + `.continuous` 超椭圆 9-slice 蒙版 + 微白晶透提亮（`tintAlpha: 0.08`）的 `DesignTokens.Mat.fixedLightCrystalBlur`，并将工具栏及附属胶囊交互前景置入同级 `.aqua` 前景宿主，兼顾高通透晶体质感、零闪烁、零图标反色。
    - 排查发现系统「减弱动态效果」开启时 `TBSelectionIndicatorView` 与 `playSelectPop()` 屏蔽了所有工具切滑动效：现将工具栏内微小选中滑移胶囊（`toolPill` / `colorRing` / `strokePill`）与微弹反馈解耦于全局 `reduceMotion`，并提升浅色态 `toolPill` 对比度（`α=0.20 / 0.34`），`1/2/3/4` 切换工具的物理弹簧滑移动效全面恢复。
  - 涉及文件：`Sources/Core/Domain/HotkeySpec.swift`、`Sources/Core/Domain/AppSettings.swift`、`Sources/UI/DesignTokens.swift`、`Sources/UI/Platform/DisplayRegistry.swift`、`Sources/UI/History/HistorySpotlightPanel.swift`、`Sources/UI/Settings/SettingsWindowController.swift`、`Sources/App/AppCoordinator.swift`、`Sources/UI/Tray/TrayMenu.swift`、`Sources/UI/Tray/StatusItemController.swift`、`Sources/UI/Notification/CountdownHUD.swift`、`Sources/UI/Export/CaptureSoundPlayer.swift`、`Sources/UI/Export/ExportCoordinator.swift`、`Sources/UI/Overlay/OverlayController.swift`、`Sources/UI/Overlay/OverlayWindow.swift`、`Sources/UI/Editor/ToolbarPanel.swift`、`Sources/UI/CollageEditor/CollageEditorWindowController.swift`
- **工具栏与悬浮胶囊 Liquid Glass 光学悬浮升级（紧贴接触影 + 柔和抬升影 + 稳定主题锁定）**
  - 移除人造黑色边框线与遮罩底色层，保持 `.clear` 原生液态玻璃的纯粹光学通透感，不靠画线强化边框；适度提升 `floatingGlassTint`（亮/暗 `α=0.42`）让通透玻璃本体与浅灰遮罩清晰拉开层次。
  - 修复 AppKit `NSViewBackingLayer` 在 `addSubview` 时按 `NSView.shadow == nil` 强制将 `layer.shadowOpacity` 清零导致投影完全失效的根因：新增 `OuterShadowView`，改由独立子 `CALayer` 承载阴影并覆盖全窗口外围留白区，以 `RoundedRectangle(style: .continuous)` `.evenOdd` 蒙版把玻璃圆角内部 100% 镂空。
  - 双层真实光学阴影参数：**紧贴接触影**（`radius 1.2pt / offset(0, -0.5) / 亮 α=0.34 暗 α=0.54`）紧贴 `.continuous` 边缘形成物理接触微缝，**柔和抬升影**（`radius 8.5pt / offset(0, -3) / 内收 1.5×1pt / 亮 α=0.18 暗 α=0.34`）收拢在底部托起玻璃，避免阴影向顶缘与两侧过度扩散，圆角零多余灰边、内部 100% 纯净不染黑。
  - 修复主题明暗跳变：在进入编辑态时对原始未压暗屏幕冻结帧做 `8×8` 快速亮度采样，一次性锁定本次会话的 `appearance`（浅色画面锁 `.aqua`、深色画面锁 `.darkAqua`），消除 `OverlayWindow` 半透明压暗把浅色页面推到 `CABackdropLayer.tracksLuma` 50% 阈值附近导致的深浅主题反复横跳。
  - 涉及文件：`Sources/UI/DesignTokens.swift`、`Sources/UI/Editor/ToolbarPanel.swift`、`Sources/UI/Overlay/OverlayController.swift`、`Sources/UI/Overlay/OverlayWindow.swift`、`Sources/Adapters/Pin/GroupBorderPanel.swift`
- **macOS 26 原生 Liquid Glass 玻璃态重构与工具栏三档尺寸（`NSGlassEffectView`）**
  - 在 `DesignTokens.Mat` 新增 `liquidGlass(cornerRadius:style:tintColor:fallbackMaterial:)` 与 `floatingGlassTint`：macOS 26+ 使用原生 `NSGlassEffectView` 的 **`.clear` 清透液态玻璃** + 极淡明暗自适应微着色，并移除非激活浮窗上的 `contentView.layer.transform` 缩放（解决 `.regular` 在 `nonactivatingPanel` 下退化为不透明实色雾面的问题）；macOS 15 自动回退 `AdaptiveGlassView`。
  - 新增 `AppSettings.ToolbarSize` 三档尺寸设置：**紧凑（`30pt` 按钮 / `44pt` 高）· 标准（默认，`36pt` 按钮 / `50pt` 高）· 大号（`42pt` 按钮 / `58pt` 高）**，在设置窗口「通用 → 截图」提供分段开关，修改后通过 `invalidateToolbar()` 下次唤起即时生效（无需重启）。
  - 同步升级主工具栏 `ToolbarPanel`、马赛克上下文胶囊 `SmartRedactPillPanel`、文字浮动字号条 `FontSizeBarView`、拼贴顶栏 `GroupBorderPanel` 与拼贴磨砂玻璃托盘 `GroupBackdropPanel` 为 `.clear` 原生液态玻璃。
  - 涉及文件：`Sources/Core/Domain/AppSettings.swift`、`Sources/UI/DesignTokens.swift`、`Sources/UI/Editor/ToolbarPanel.swift`、`Sources/UI/Overlay/OverlayWindow.swift`、`Sources/UI/Overlay/OverlayController.swift`、`Sources/Adapters/Pin/GroupBorderPanel.swift`、`Sources/UI/Settings/SettingsWindowController.swift`、`Sources/App/AppCoordinator.swift`
- **全产品 Apple Liquid Glass 质感与动效体系**
  - 引入 `AdaptiveGlassView`（缓存 9-slice `maskImage` 消除磨砂圆角白块、自适应 0.5pt 发丝边、对称顶缘镜面高光）、`TactilePress` 按压触觉反馈与 `Motion.easeOutStrong` 曲线，清除全仓拖沓 `.easeIn` 退场动画。
  - 工具栏 16 枚手绘位图全面替换为原生 Apple SF Symbols；线宽滑块升级为 Apple Markup 风格 3 档圆点（`2/4/6pt`）；新增工具/颜色/粗细 3 组弹性滑动选中指示器；修正 macOS 26 `NSButton.alignmentRectInsets` 导致的蓝底选中块竖向拉高问题。
  - 涉及文件：`Sources/UI/DesignTokens.swift`、`Sources/UI/Editor/TBIcon.swift`、`Sources/UI/Editor/ToolbarPanel.swift`、`Sources/UI/Notification/CaptureToast.swift`、`Sources/UI/Scroll/ScrollCaptureViews.swift`、`Sources/UI/Overlay/FrozenSampler.swift`
- **取字（OCR）浮层重做**
  - 窗口层级升至 `.screenSaver + 3` 并精准避让工具栏可视区域（单行矮选区顺排工具栏下方或选区上方，高选区底缘避开工具栏），支持拖拽标题栏挪开对照原文；重构卡片排版、舒适行距与局部选词复制逻辑。
  - 涉及文件：`Sources/Adapters/OCR/OCRResultPanel.swift`、`Sources/UI/Editor/ToolbarPanel.swift`、`Sources/UI/Overlay/OverlayController.swift`
- **序号与文字标注视觉升级**
  - 序号徽章改为联动 3 档粗细（`24 / 28 / 32pt`）的 Apple / CleanShot 风格圆标（外白隔离环 + 向下柔影 + 微渐变 + `SF Pro Rounded Bold` 基于 `useGlyphPathBounds` 精确光学居中）。
  - 文字工具浮动字号条改为 `30pt` Liquid Glass 胶囊（`12 · 14 · 17 · 21` + 弹性滑块）；输入框支持自适应宽高、柔和对比衬底、虚线语义边框、实时同步工具栏改色与零基线跳动落盘；落盘文字增加克制可读性微影。
  - 涉及文件：`Sources/UI/Annotate/CGRenderer.swift`、`Sources/UI/Overlay/OverlayWindow.swift`、`Sources/UI/Editor/ToolbarPanel.swift`

### 性能与缺陷修复（Fixed）
- **视觉记忆库（`HistorySpotlightPanel`）搜索框宽度塌缩、无光标与外阴影缺失修复**
  - 修复搜索框 `trailingAnchor` 误用 `lessThanOrEqualTo` 导致空文本时宽度塌缩至 `~10pt`（占位符不可见、输入中文被裁切、右侧点击无法命中输入框）的问题：改为 `equalTo` 铺满整栏并降低水平拥挤优先级，右侧徽标与清除按钮收拢进自适应 `NSStackView`。
  - 移除 `SpotlightPanelWindow` 冗余 `.nonactivatingPanel` 标记，改用 `NSApp.activate(ignoringOtherApps: true)` + 次 tick 焦点兜底 + 整栏点击聚焦与 `iBeam` 光标，并显式设置高亮插入点光标色；同时接入 `OuterShadowView`（`Spec.spotlight`）为视觉记忆浮窗补齐 `.continuous` 镂空双层阴影。
  - 涉及文件：`Sources/UI/History/HistorySpotlightPanel.swift`、`Sources/UI/DesignTokens.swift`
- **滚动长图与贴图缩放拉伸模糊**
  - 重写 `PinWindow.constrainFrameRect`、新增 WindowServer `14400px` 位图安全上限与等比缩放几何；独立外源图（Toast 重开/长图/拼图）支持等比 8 手柄缩放、光标锚点滚轮/捏合缩放与双击 `适配 ↔ 1:1`。
  - 涉及文件：`Sources/Core/Domain/AnnotationModel.swift`、`Sources/Core/Domain/SelectionGeometry.swift`、`Sources/UI/Editor/EditorSession.swift`、`Sources/Adapters/Pin/PinWindow.swift`、`Sources/Adapters/Pin/PinWindowController.swift`、`Sources/UI/Overlay/OverlayWindow.swift`
- **重启后首次热键唤起卡顿 & Esc 关不掉**
  - 新增会话级 Carbon `Esc` 热键接管、禁用后台 App Nap（`ProcessInfo.beginActivity`）、缓存已授权 TCC 结果、离屏预热并按 `displayID` 池化复用 `OverlayWindow`、后移 `NSApp.activate()` 避免冷启动 ViewBridge 阻塞截帧、冻结底图改为 GPU `CALayer` 托管。
  - 涉及文件：`Sources/Adapters/Permission/TCCPermission.swift`、`Sources/Adapters/Capture/SCKCapture.swift`、`Sources/Adapters/Hotkey/CarbonHotKeyCenter.swift`、`Sources/App/AppCoordinator.swift`、`Sources/App/AppDelegate.swift`、`Sources/UI/Overlay/OverlayController.swift`、`Sources/UI/Overlay/OverlayWindow.swift`
- **移动/缩放选区框时背后文字轻微变形**
  - 移除拖动选框期间 `liveFrozenCrop()` 逐帧 CPU 裁剪与 `.none` 最近邻重采样，改由蒙层 `.clear` 挖空直接透出底层绝对静止的 GPU `frozenBackdropView`（过滤改为 `.linear`），并保持标注/边框/手柄全程稳定显示。
  - 涉及文件：`Sources/UI/Overlay/OverlayWindow.swift`
- **工具栏数字快捷键与视觉顺序错位（按 `2→3` 跳到第 4 项）**
  - 改为按 `toolbarOrderSafe()` 从左到右动态映射 `1–7`，并同步 Tooltip 快捷键编号。
  - 涉及文件：`Sources/UI/Editor/EditorKeyRouter.swift`、`Sources/UI/Editor/ToolbarPanel.swift`
- **文字工具回车落盘后 `⌘Z` 无法撤销**
  - 在 `OverlayView` 重写 `performKeyEquivalent(with:)` 优先接管编辑器 `⌘` 组合热键，避免被 `NSTextField` 激活过的系统菜单 `Edit → Undo` 吞键；提交时优先读取 `fieldEditor.string` 并显式 `endEditing(for:)` 稳妥归还焦点。
  - 涉及文件：`Sources/UI/Overlay/OverlayWindow.swift`

---

## [0.2.0-wip] — 2026-11-14 ~ 2026-11-19（基础闭环与滚动引擎）

- 完成六边形架构搭建（`Core/Domain`、`Core/Ports`、`Adapters`、`UI`）与固定证书签名流程。
- 实现区域/全屏/延时截图、7 种标注工具、Vision 本地 OCR、贴图 Pin、历史记录、自定义快捷键与工具栏排序、首次权限引导卡、Toast 点击重开编辑。
- 完成流式增量滚动截图拼接引擎（`Stitcher` + `TileMotionEstimator` + `ScrollCaptureController`）与 12 项回归单测。
