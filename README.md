<div align="center">

<img src="docs/assets/app-icon.png" width="96" height="96" alt="Snapcut" />

# Snapcut

**为 macOS 15+ 打造的轻量原生截图与录屏工作台**  
纯 Swift 6 + AppKit · 液态玻璃原生交互 · 100% 本地离线，无账号、不联网

[![macOS](https://img.shields.io/badge/macOS-15.0%2B-007AFF?style=flat-square&logo=apple&logoColor=white)](https://github.com/cheney12138/snapcut/releases/latest)
[![Release](https://img.shields.io/github/v/release/cheney12138/snapcut?style=flat-square&label=Latest&color=30D158)](https://github.com/cheney12138/snapcut/releases/latest)
[![Offline](https://img.shields.io/badge/Privacy-100%25%20Offline-5856D6?style=flat-square)](#安装与使用须知)

[**下载最新 DMG**](https://github.com/cheney12138/snapcut/releases/latest) · [**交互演示页**](docs/index.html) · [**安装须知**](#安装与使用须知) · [**提交反馈**](https://github.com/cheney12138/snapcut/issues/new) · [**更新日志**](CHANGELOG.md)

<br />

<img src="docs/assets/demo-hero.gif" width="840" alt="Snapcut 全流程功能速览" />

</div>

---

## 核心功能

### 1. 智能框选、像素取色与可二次编辑标注
自动识别窗口、表格与界面控件边框，像素级放大镜一键取色；支持马赛克/模糊打码（含敏感信息一键脱敏 `⇧M`）、箭头、矩形、文字、聚光灯与画框美化，所有标注随时拖动修改、`⌘Z` 步步可撤。

<p align="center">
  <img src="docs/assets/demo-annotate.gif" width="780" alt="智能选区取色与快速标注" />
</p>

### 2. 桌面贴图 & Vision 逐字精准划词
悬浮贴图支持缩放、半透明对照（`⌥+滚轮` / `D` 50% 对比）与原地无损再标注（`E`）；按 `T` 开启 Vision 逐字划词，代码或日志双击精准选纯数字与标识符（不带引号），直接对照代码排错。

<p align="center">
  <img src="docs/assets/demo-pin.gif" width="780" alt="桌面贴图逐字划词与半透明对照" />
</p>

### 3. 多图磁吸拼贴 & 跨图连线标注
多张桌面贴图靠近自动磁吸成组，一键合并拼图并在同一画布中完成序号标号与跨图箭头连线，设计稿对比、评审反馈一步到位。

<p align="center">
  <img src="docs/assets/demo-collage.gif" width="780" alt="多图磁吸拼贴与跨图标注" />
</p>

### 4. 滚动长图 & 结构化表格 OCR
60fps 流式拼接长文档并实时展示进度，0ms 后台导出；框选任意数据表格按 `O` 离线识别，一键切换并复制排版（粘贴到飞书/Notion 还原真表格）或标准 Markdown。

<p align="center">
  <img src="docs/assets/demo-scroll-ocr.gif" width="780" alt="滚动长图拼接与结构化表格 OCR" />
</p>

### 5. 右下角通知与贴图左上角「拖出」，即拖即插
截图复制后可从右下角悬浮通知缩略图直接拖入文档/聊天框，桌面贴图左上角同样提供「拖出」胶囊，无需保存中转文件即可直接发图。

<p align="center">
  <img src="docs/assets/demo-drag.gif" width="780" alt="右下角通知与桌面贴图直接拖出" />
</p>

### 6. 区域录屏 & 视觉记忆库（`⌥⌘V`）
支持 MP4 / GIF 区域录屏、系统声与麦克风混音、点击涟漪与按键浮标，结束后的右下角通知支持一键复制文件、访达定位、预览与丢弃；历史截图自动建立本地 OCR 全文索引，按关键词或来源 App 秒搜即用。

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
2. 按首次引导开启 **屏幕录制权限**（必需）；如需控件级智能框选与录屏按键浮标，可按需开启 **辅助功能权限**。
3. 内置 Sparkle 2 更新检查，有新版本时**前台弹窗确认后安装**；遇到问题可在「设置 → 关于 → 一键 Issue」快速反馈。

---

<details>
<summary><strong>常用快捷键（默认配置，均可在设置中自定义）</strong></summary>

| 场景 | 快捷键 |
| :--- | :--- |
| 全局操作 | `⌘⇧A` 区域截图 · `⌘⇧S` 全屏截图 · `⌥⌘R` 录视频 · `⌥⌘G` 录 GIF · `⌥⌘V` 视觉记忆库 · `⌥⌘P` 隐藏/恢复全部贴图 |
| 编辑画布 | `1`–`8` 切换标注工具 · `⇧M` 一键脱敏 · `S` 滚动长图 · `O` 取字 · `P` 贴图 · `Return` 复制 · `⌘S` 保存 · `⌘W` / `Esc` 退出 |
| 桌面贴图 | `E` 原地标注 · `T` 逐字划词 · `D` 50% 对比 · `⌥/⇧+滚轮` 或 `[` `]` 调透明度 · `⌃+拖拽` 拖出文件 · `⌘W` 关单张 · `⇧⌘W` 关整组 |

</details>

<details>
<summary><strong>从源码构建</strong></summary>

需要 Xcode 16+（Swift 6）与 `xcodegen`（`brew install xcodegen`）：

```bash
git clone https://github.com/cheney12138/snapcut.git
cd snapcut
mcak dev    # 或 make dev && open build/Snapcut.app
```

</details>

---

[更新日志](CHANGELOG.md) · [反馈问题 / 提建议](https://github.com/cheney12138/snapcut/issues/new)
