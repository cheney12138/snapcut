# 发版与自动更新（Sparkle 2 & `mcak`）

> 谁要发版，只看这一页就够。先过「版本号与准出规矩」，再跑 `mcak release <版本号>` → 上传两个资产 + 打 Git Tag。

## 一、版本号分级与发版节奏规矩

自 `0.7.0.1` 起**永久停用四段版本号**（如 `0.6.1.5`、`0.7.0.1`），对外版本严格遵循三段 SemVer（`MAJOR.MINOR.PATCH`）：

| 版本位 | 示例 | 定位与准入内容 | 建议节奏 |
| :--- | :--- | :--- | :--- |
| **本地开发构建**<br>（不升对外版本） | `0.8.0 (20261213xxxx)` | 日常 `mcak dev` 自己跑、半成品能力、视觉与手感微调。**绝对不推线上 `appcast`** | 随时 |
| **Patch 小版本**<br>（`0.X.Y`） | `0.8.0 → 0.8.1` | **只放修复与体感急救**：崩溃、核心链路打断（如截图重复触发、TCC 浮窗错位、多屏贴图漂移、录屏导出损坏）、明显 UI 错位或热键冲突。**不夹带新大模块，严禁再出四段号** | 紧急 P0 当天发；常规小修攒 3~5 个、**每周最多 1 次** |
| **Minor 功能版本**<br>（`0.X.0`） | `0.7.0.1 → 0.8.0` | **成体系的完整 Milestone 能力**：能用一句话讲清楚的新卖点，**本机至少先跑 2~3 天真实狗粮**（覆盖日常截图、录屏、贴图、剪贴板），且可同步配合一次对外发布/宣传 | **每 2~4 周 1 次** |
| **Major 正式版**<br>（`1.0.0`） | `1.0.0` | **五大核心支柱定型**（截图与智能框选 / 标注与贴图 / 录屏与 GIF / 视觉与文本记忆库 / 本地脱敏与导出）、多屏与双权限边界经外部用户长期验证、配置与本地存储结构不再破坏性大改 | 长期里程碑 |

### 四条发版硬纪律

1. **版本双轨唯一真源**：人类版本号（`MARKETING_VERSION` / `CFBundleShortVersionString`）只写三段 `X.Y.Z`；Sparkle 比大小的构建号（`CURRENT_PROJECT_VERSION` → `CFBundleVersion`）由 `mcak release` 自动生成 12 位时间戳 `YYYYMMDDHHMM`，绝不手改局部 `Info.plist`。
2. **准出闸门（少一项不出包）**：
   - `git status` 工作区干净（不混入无关实验文件或半成品）；
   - 顺序跑通 `./scripts/check-architecture.sh` 与受影响的 `scripts/test-*.sh`（Release `-O` + Debug `-Onone` 双口径 Swift 6 零警告）；
   - `mcak doctor` 校验通过（固定开发证书 `Snapcut Local Dev`、无 `cdhash`、EdDSA 密钥完整）。
3. **统一 `mcak` 发版 + 必打 Git Tag**：
   - 统一走 `mcak release <版本号>` 出包，绝不手工拼 DMG / `appcast.xml`；
   - 每次线上发布必须同时挂 `Snapcut-<版本>.dmg` 与 `appcast.xml` 到最新 GitHub Release、打规范 tag（如 `v0.8.0`）、把改号提交推回 `main`，并校验线上 `appcast.xml`；
   - GitHub Release Notes **只写 3~5 条用户能直接感知的变化**，完整技术改动归档到 `CHANGELOG.md` 并附 `compare` 链接。
4. **发版与对外宣传解耦**：Patch 版静默推 Sparkle 即可，Minor 版跑满 2~3 天狗粮稳了再统一发版并对齐更新 `README` / 宣传视频，避免刚发完内容又大改功能的内耗。

## 二、一句话架构

```
mcak release 0.8.0
   ├─ 架构守卫（scripts/check-architecture.sh）
   ├─ 写版本号与 12 位时间戳构建号进 project.yml（唯一真源）→ xcodegen generate
   ├─ Release 构建 + 固定开发证书重签名（断言无 cdhash）+ DMG
   ├─ sign_update（EdDSA 私钥在钥匙串 account=snapcut）→ 签名
   └─ 生成 appcast.xml（版本/构建号/最低系统/URL 全部实测写入，产物在 ~/Desktop/Snapcut/）
        ↓
   传 DMG + appcast.xml 到 GitHub Releases（最新那一版）并打 v0.8.0 tag
        ↓
   App 内 SPUUpdater 读
   https://github.com/cheney12138/snapcut/releases/latest/download/appcast.xml
```

- **更新源**：仓库里 `SUFeedURL` 写死 `releases/latest/download/appcast.xml`。
  「latest」是 GitHub 的指针 ⇒ **每次发版只需把两个资产挂到最新 release 上，URL 永不改**。
- **可信性**：EdDSA（Ed25519）签名，公钥在 `Info.plist` 的 `SUPublicEDKey`，
  私钥在本机钥匙串。**不需要 $99 开发者账号**，安全性不依赖 Apple。
- **端口**：UI 只认 `AppUpdating`（`Sources/Core/Ports/Ports.swift`），
  Sparkle 只出现在 `Sources/Adapters/Update/SparkleUpdater.swift`。
  入口三处：菜单栏「检查更新…」、⌥⌘H 兜底菜单、设置 ▸ 关于 ▸ 检查更新…。

## 三、发版五步（`mcak` 统一口径）

```bash
cd ~/work/screenshot/snapcut
git status && mcak doctor                                    # 1. 工作区干净 + 签名/更新链体检
./scripts/check-architecture.sh                              # 2. 顺序跑通架构守卫与受影响单测
mcak release 0.8.0                                           # 3. 出包 + 签名 + 生成 appcast（产物在 ~/Desktop/Snapcut/）
gh release create v0.8.0 \
  ~/Desktop/Snapcut/Snapcut-0.8.0.dmg \
  ~/Desktop/Snapcut/appcast.xml \
  --title "Snapcut 0.8.0" --notes "…"                        # 4. 发布（DMG + appcast 必须同时挂在最新 release，自动创建 v0.8.0 tag）
git commit -am "chore: 发版 0.8.0" && git push               # 5. 提交版本号变更（否则下次从旧号涨）
```

> 若需打 Apple Silicon + Intel 通用包，附加 `MCAK_ARCHS="arm64 x86_64"`；若需走代理拉取依赖或检查线上 appcast，附加 `MCAK_PROXY=http://127.0.0.1:7890`。

**发版说明只写 3~5 条用户能直接感知的变化**；完整改动交给 `CHANGELOG.md` 与 compare 链接：
`https://github.com/cheney12138/snapcut/compare/v上一版...v0.8.0`

发完自查（别信"应该没问题"）：

```bash
mcak update status
curl -sL https://github.com/cheney12138/snapcut/releases/latest/download/appcast.xml | grep -c edSignature  # 必须是 1
curl -sIL https://github.com/cheney12138/snapcut/releases/latest/download/appcast.xml | head -1             # 200
/usr/libexec/PlistBuddy -c "Print :SUPublicEDKey" build/Snapcut.app/Contents/Info.plist | tr -d '\n' | wc -c # 44
```

## 四、版本号口径

| 位置 | 谁写 | 说明 |
|---|---|---|
| `project.yml` → `MARKETING_VERSION` | `mcak release` 改写 | 人类看的三段式版本，如 `0.8.0`（严禁四段号） |
| `project.yml` → `CFBundleShortVersionString` | 同上 | 进 Info.plist 的那个 |
| `project.yml` → `CURRENT_PROJECT_VERSION` | **`mcak release` 自动**（`date +%Y%m%d%H%M`） | Sparkle 比大小的**构建号**，必须单调递增；用时间戳杜绝"忘了涨" |
| `Info.plist` → `CFBundleVersion` | 绑定 `$(CURRENT_PROJECT_VERSION)` | **必须显式绑**，见下方病例 |

⚠️ **`CFBundleVersion` 必须绑 `$(CURRENT_PROJECT_VERSION)`**（2026-11-22 实锤）：
`project.yml` 的 `info.properties` 里不写这一项，xcodegen 会落默认值 **`1`**，
而 appcast 的 `sparkle:version` 是时间戳 ⇒ 每个包在 Sparkle 眼里都「比已装的更新」
⇒ 用户每次检查都被提示升级、装完还提示（无限升级循环）。`make-dmg.sh` 已加断言：
`CFBundleVersion` 必须是 12 位时间戳，否则拒绝出包。

⚠️ **不要**用 PlistBuddy 去写某个局部 Info.plist —— `Resources/Info.plist` 是
`xcodegen` 从 `project.yml` 生成的，手改会被下次 `xcodegen generate` 抹掉。
（glance 的病例：PlistBuddy 报错被 `|| true` 吞掉，结果包永远叫旧版本名。）

## 五、为什么要签名（Sparkle 的两道校验）

1. **EdDSA 签名**（`sparkle:edSignature`）：证明这个 DMG 是我们发的。缺它 Sparkle
   **静默忽略**该 item —— 用户点检查更新永远说"已是最新"，且沿 appcast 一路查都看不出问题。
   所以脚本**不用** `generate_appcast`（它会在缺公钥时静默生成无签名的 XML），
   而是显式 `sign_update` + 自己拼 XML。
2. **代码签名一致性**：Sparkle 会比对**新旧 App 的代码签名身份**，不一致直接拒绝安装。
   因此 DMG 里的 app 必须用与开发构建**同一把**本地证书
   （`Snapcut Local Dev`，`38E79C98…`）重签名 —— `make-dmg.sh` 里做了，且签完 `--verify` 断言。

## 六、首次安装的摩擦（不买公证的代价）

未公证 ⇒ 从浏览器下载的 DMG 带 quarantine，首次打开会被系统拦两次
（「未打开」弹窗 → 系统设置 ▸ 隐私与安全性 ▸ 「仍要打开」）。
**痛只有一次**：Sparkle 自己下载的更新不会被隔离。
与 glance 同一决策（见 glance `docs/adr/0010-distribution-accepts-one-manual-first-launch.md`），
不追求"陌生用户零摩擦安装"。

## 七、密钥管理

```bash
# 查看公钥（私钥不动，已发布的 appcast 不用重签）
~/Library/Caches/snapcut-sparkle/bin/generate_keys -p --account snapcut
```

- 首次生成（已完成，2026-11-22）：`generate_keys --account snapcut`
  → 公钥 `HPUWkxnBC8OSpRsBmjfnRLPgRrcswiAJvHEzOguw9oQ=` 写进 `project.yml` 的 `SUPublicEDKey`。
- 换机器/CI：`generate_keys -x <file>` 导出私钥 → 目标机 `-f <file>` 导入；
  或发版时用 `SNAPCUT_ED_KEY=<私钥文件> bash scripts/release.sh …` 走 `--ed-key-file`。
- **私钥丢了不是灾难**：重新生成一对 → 换 `SUPublicEDKey` → 发一版需要**手动安装**的包，
  之后新包就能继续自动更新（老版本客户端会因公钥不匹配而拒绝，必须手动装一次）。

## 八、排查（症状 → 查什么）

| 症状 | 先查 |
|---|---|
| 点「检查更新」永远"已是最新" | `grep edSignature ~/Desktop/appcast.xml`（缺签名 = 该 item 被忽略） |
| 手动检查报错 404 | `curl -sIL …/releases/latest/download/appcast.xml`；appcast 是否挂在**最新**那一版 |
| 更新下载完装不上（更新窗自己消失、版本不动、Autoupdate 常驻不退） | App 的退出被拦了。Sparkle 要 App 退出才能替换 .app；`applicationShouldTerminate` 里必须放行 **quit Apple Event**（本项目 2026-11-22 就卡在这：自装的 NSAppleEventManager handler 不触发，改成在 terminate 现场看 `currentAppleEvent`） |
| 每次检查都提示有新版、装完还提示 | `CFBundleVersion` 是不是默认值 `1`：`/usr/libexec/PlistBuddy -c "Print :CFBundleVersion" <app>/Contents/Info.plist` |
| 新旧包签名不一致 | `codesign -dv --verbose=2 <app>` 两边比身份/团队 |
| App 启动就弹窗说更新器不可用 | `SUPublicEDKey` 必须 44 字符 base64（43 字符解不出 32 字节） |
| 后台发现新版本但不弹 | 后台 App 必须实现 gentle reminders（`GentleReminderDelegate`），否则 Sparkle 判定"用户不会注意到" |

日志在 Console：`process == "Snapcut"` 里搜 `(Sparkle)`。我们自己埋的事件：
`update.check` / `update.autoChecks` / `update.scheduled` / `update.willShow` / `update.sessionFinished`。

## 九、本地端到端验证（想确认整条链路没断时）

真实链路 = **装旧版 → 点检查更新 → 它把自己换成新版**。步骤：

1. 临时把 `project.yml` 版本改成旧号（如 `0.1.9`）→ `make dev` → `./scripts/restart.sh`
2. 收藏 → 点「检查更新…」→ 应出现 Sparkle 的更新窗口，显示新版本与 Release notes
3. 安装后 App 自动重启，版本号变新 ⇒ 签名校验、下载、替换、重启全通

**2026-11-22 实测记录（完整走通）**：把版本降到 `0.1.9` / 构建 `202611010000` → `make dev`
→ 点「检查更新…」→ Sparkle 弹「Snapcut 0.2.0 is now available—you have 0.1.9」→ 点 Install
→ 日志 `OK: EdDSA signature is correct for update` → 提取替换 → 自动重启 →
`build/Snapcut.app` 的版本变成 `0.2.0` / 构建 `202611221335`。整条链路（feed 解析、
版本比较、签名校验、替换、重启）全通。
