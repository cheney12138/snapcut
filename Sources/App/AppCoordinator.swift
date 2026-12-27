import AppKit
import ApplicationServices
import Carbon.HIToolbox
import ImageIO
import UniformTypeIdentifiers

extension OfflineSpeechTranscriber: SpeechTranscribing {}

/// 应用状态机（docs/03 §4.1 的 v0.1 子集）
///
/// idle --热键/托盘--> overlay(选区中) --松手--> confirm(待 Enter/⌘S/Esc) --> exporting --> idle
enum AppState: String {
    case idle
    case countdown
    case overlay
    case confirm
    case exporting
}

@MainActor
final class AppCoordinator {
    private(set) var state: AppState = .idle {
        didSet {
            guard oldValue != state else { return }
            Log.event(.app, "state.\(state.rawValue)", ["from": oldValue.rawValue])
        }
    }

    /// 合成根：唯一构造适配器的地方（六边形架构的 composition root）
    let deps: Dependencies = {
        MainActor.assumeIsolated { Dependencies.live() }
    }()
    /// 本地离线语音转写端口（默认直连 `OfflineSpeechTranscriber.shared`）
    private let speechTranscriber: any SpeechTranscribing = OfflineSpeechTranscriber.shared
    private let tray = StatusItemController()
    private let hotkeyCenter = CarbonHotKeyCenter.shared
    private let exporter = ExportCoordinator()
    private var overlayController: OverlayController?
    private var pinKeyLocalMonitor: Any?
    private var textClipboardObserver: NSObjectProtocol?
    private var lastCaptureEndedAt: DispatchTime?

    private func finishExportToIdle() {
        state = .idle
        lastCaptureEndedAt = .now()
        overlayController?.clearLastExportSnapshot()
    }

    /// 用户设置（设置面板写入 UserDefaults，启动时读取；保存后实时回灌并同步 MCP 桥接状态）
    var settings: AppSettings = AppSettings.defaultSettings {
        didSet {
            if oldValue.aiWorkflowConfig.mcpEnabled != settings.aiWorkflowConfig.mcpEnabled {
                syncMCPBridgeServerState()
            }
        }
    }

    /// 权限门禁镜像到 UserDefaults（@AppStorage 桥）：Tahoe MenuBarExtra .menu
    /// content 是快照，只有 @AppStorage 写入能触发菜单重建。翻转时才写。
    private func syncPermissionMirror() {
        let g = deps.permission.isGranted()
        if UserDefaults.standard.bool(forKey: "app.perm.granted") != g {
            UserDefaults.standard.set(g, forKey: "app.perm.granted")
            Log.event(.permission, "permission.mirror", ["granted": "\(g)"])
        }
    }

    /// 启动静默预热（不抢焦点）：
    /// 1. 已授权时预热 SCShareableContent XPC 连接（消除重启后首次 F1 115ms 冷启动开销）；
    /// 2. 预建 OverlayController 与可复用 ToolbarPanel（消除首次框选松手时的工具栏冷构建卡顿）。
    func warmupAfterLaunch() {
        if overlayController == nil {
            overlayController = OverlayController()
        }
        overlayController?.warmup()
        if deps.permission.isGranted() {
            Task.detached(priority: .utility) {
                await SCKCapture.shared.warmup()
            }
        }
        Log.event(.app, "app.warmup.ready", ["granted": "\(deps.permission.isGranted())"])
        if settings.autoIndexHistoryOCR {
            Task(priority: .background) { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(2.5))
                guard !Task.isCancelled, let self, self.settings.autoIndexHistoryOCR else { return }
                HistoryStore.shared.backfillMissingOCRIfNeeded()
            }
        }
    }

    func start() {
        AppCoordinatorShared.coordinator = self
        AppCoordinatorShared.deps = deps
        UserDefaults.standard.set(false, forKey: "app.recording.active")
        TCCPermission.preflight()
        // 菜单门禁初值（@AppStorage 桥；翻转时写 → 菜单重建）
        syncPermissionMirror()
        settings = UserDefaultsSettingsStore().load()
        HistoryStore.shared.maxItems = max(1, settings.historyLimit)
        HistoryStore.shared.textRecognizer = deps.textRecognizer
        HistoryStore.shared.autoIndexOCREnabled = settings.autoIndexHistoryOCR
        HistoryStore.shared.onItemsChanged = {
            HistorySpotlightPanel.shared.reloadIfVisible()
        }
        syncTextClipboardStoreSettings()
        if textClipboardObserver == nil {
            textClipboardObserver = NotificationCenter.default.addObserver(
                forName: TextClipboardStore.didChangeNotification,
                object: nil,
                queue: .main
            ) { _ in
                Task { @MainActor in
                    HistorySpotlightPanel.shared.reloadIfVisible()
                }
            }
        }
        // 启动即同步「按时间自动清理」档位并清一次（默认 .never ⇒ 零删除）
        applyHistoryAutoCleanSettings()
        Log.event(.app, "settings.applied", [
            "afterCapture": settings.afterCapture.rawValue,
            "historyLimit": "\(settings.historyLimit)",
            "autoIndexOCR": "\(settings.autoIndexHistoryOCR)",
            "hotkeyRegion": settings.hotkeyRegion,
            "hotkeyFullScreen": settings.hotkeyFullScreen,
            "hotkeyHistorySpotlight": settings.hotkeyHistorySpotlight,
            "hotkeyTextClipboard": settings.hotkeyTextClipboard,
        ])
        // 外部剪贴板智能感知：微信/飞书里复制的含文字图片 → 轻提示「贴图划词 / 提取文字」
        startClipboardImageWatcher()
        syncMCPBridgeServerState()
        scheduleSelfTestIfRequested()
        tray.setup(coordinator: self)
        registerCaptureHotkeys()
        installPinShortcutMonitor()
        presentOnboardingIfNeeded()
        ensureKeepAlive()
        // 坑 33 终极形态：AppKit「StatusBar 0 terminating on removal」——MenuBarExtra
        // 的 status item 被 ControlCenter 驱逐（assertion invalidated）时，AppKit
        // 走 sudden termination 路径自动终止 App。ProcessInfo 禁用后，即使 item
        // 被逐，App 持续运行，item 通常会被 CC 重新接纳（assertion 重建）。
        // 禁止系统 App Nap（保留 OS 定时合并）：防止后台菜单栏 App 进入低功耗休眠后
        // 延迟或堆积 Carbon 全局热键事件（解决「按好几次 F1 没反应、随后瞬间连发」病例）
        keepAwakeActivity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiatedAllowingIdleSystemSleep],
            reason: "Global screenshot hotkeys require instant wakeup"
        )
        ProcessInfo.processInfo.disableSuddenTermination()
        ProcessInfo.processInfo.disableAutomaticTermination("snapcut-menubar")
    }

    private var keepAwakeActivity: NSObjectProtocol?

    /// 坑 33（启动即退·第三形态）：MenuBarExtra-only + LSUIElement 的 SwiftUI App，
    /// 在「无可见窗口」（权限已 granted、引导跳过）时 run loop 自动结束退出——
    /// 之前所有"活着"的实例都是因为碰巧有引导窗/设置窗挂着。
    /// 解法：常驻一枚 1×1 全透明工具窗（不抢焦点、不进任务切换）钉住 run loop。
    private var keepAliveWindow: NSWindow?
    private func ensureKeepAlive() {
        guard keepAliveWindow == nil else { return }
        let w = NSWindow(
            contentRect: NSRect(x: -10, y: -10, width: 1, height: 1),
            styleMask: [.borderless], backing: .buffered, defer: false
        )
        w.isOpaque = false
        w.backgroundColor = .clear
        w.alphaValue = 0
        w.level = .floating
        w.ignoresMouseEvents = true
        w.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        w.orderFrontRegardless()
        keepAliveWindow = w
        Log.event(.app, "app.keepAlive")
    }

    // MARK: - 首次运行引导（权限前置）

    private var onboardingWindow: OnboardingWindow?
    private var onboardingPollTimer: Timer?
    private static let onboardingKey = "onboarding.completed"

    /// 首启或权限缺失时展示引导卡：把「授权」放在用户第一次想截图之前
    /// 引导卡展示逻辑（用户裁定 2026-11-15，对齐 glance）：
    /// **未授权就弹**——completed 标记只用于「授权完成后别再打扰」，不作为豁免条件。
    /// 用户授权被系统重置（tccutil / requirement 变化）时引导会重新出现，这是正确行为。
    private func presentOnboardingIfNeeded() {
        let granted = deps.permission.isGranted()
        guard !granted else {
            Log.event(.app, "onboarding.skip", ["reason": "granted"])
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
            guard let self else { return }
            var created: OnboardingWindow?
            created = OnboardingWindow(
                permissionGranted: granted,
                onPermissionTap: { [weak self] in
                    self?.deps.permission.request()
                    Log.event(.app, "onboarding.permissionTap")
                    // 去授权后引导卡已让位（orderOut）；轮询授权结果：
                    // granted → 自动完成引导（用户不用再点「开始使用」——
                    // 隐藏中的卡对用户是「点完就没了」的轻体验）；
                    // 注意屏幕录制授权需重启进程才生效，轮询到的是 request()
                    // 触发的 TCC 判定（未重启恒 false）→ 90s 未变即停轮询，
                    // 下次启动引导卡会再出现（glance 式）提示重启生效。
                    var tick = 0
                    let pollTimer = Timer(timeInterval: 2.0, repeats: true) { _ in
                        MainActor.assumeIsolated {
                            tick += 1
                            guard let self, let t = self.onboardingPollTimer else { return }
                            if self.deps.permission.isGranted() {
                                t.invalidate()
                                self.onboardingPollTimer = nil
                                UserDefaults.standard.set(true, forKey: Self.onboardingKey)
                                self.onboardingWindow?.dismissAnimated()
                                self.onboardingWindow = nil
                                Log.event(.app, "onboarding.finish", ["granted": "true", "via": "poll"])
                            } else if tick > 45 {
                                t.invalidate()
                                self.onboardingPollTimer = nil
                            }
                        }
                    }
                    RunLoop.main.add(pollTimer, forMode: .common)
                    self?.onboardingPollTimer = pollTimer
                },
                onFinish: { [weak self] in
                    UserDefaults.standard.set(true, forKey: Self.onboardingKey)
                    created?.dismissAnimated()
                    self?.onboardingWindow = nil
                    Log.event(.app, "onboarding.finish", ["granted": "\(self?.deps.permission.isGranted() ?? false)"])
                }
            )
            guard let window = created else { return }
            self.onboardingWindow = window
            window.showCentered(on: DisplayRegistry.screenAtMouse() ?? NSScreen.main ?? NSScreen.screens[0])
            Log.event(.app, "onboarding.show", ["granted": "\(granted)"])
        }
    }

    /// 按用户设置注册截图与视觉记忆全局热键（解析失败回落默认 ⌘⇧A / ⌘⇧S / ⌥⌘V）
    /// 热键 id（设置保存后重注册用——病例「改完不生效」：
    /// 注册只在启动，改键要重启才生效）
    private var regionHotKeyID: UInt32?
    /// 兜底热键只注册一次（rebind 重跑 registerCaptureHotkeys 时防 -9878 重复）
    private var everRegisteredFallbacks = false
    private var fullHotKeyID: UInt32?
    private var historySpotlightHotKeyID: UInt32?
    private var textClipboardHotKeyID: UInt32?
    private var recordGIFHotKeyID: UInt32?
    private var recordVideoHotKeyID: UInt32?

    /// 设置保存后立即重建工具栏（工具栏大小档位 / 按钮排序即时生效，无需重启）
    func invalidateToolbar() {
        overlayController?.invalidateToolbar()
    }

    /// 同步文本剪贴板设置到持久化存储层（启动 & 设置变更时调用）
    private func syncTextClipboardStoreSettings() {
        TextClipboardStore.shared.isEnabled = settings.textClipboardEnabled
        TextClipboardStore.shared.maxItems = max(
            AppSettings.textClipboardLimitRange.lowerBound,
            settings.textClipboardLimit
        )
        TextClipboardStore.shared.ignoredApps = settings.textClipboardIgnoredApps
    }

    /// 设置保存后重绑定（SettingsWindowController.persist 回灌时调）
    func rebindCaptureHotkeys() {
        hotkeyCenter.unregister(regionHotKeyID)
        hotkeyCenter.unregister(fullHotKeyID)
        hotkeyCenter.unregister(historySpotlightHotKeyID)
        hotkeyCenter.unregister(textClipboardHotKeyID)
        hotkeyCenter.unregister(recordGIFHotKeyID)
        hotkeyCenter.unregister(recordVideoHotKeyID)
        regionHotKeyID = nil
        fullHotKeyID = nil
        historySpotlightHotKeyID = nil
        textClipboardHotKeyID = nil
        recordGIFHotKeyID = nil
        recordVideoHotKeyID = nil
        registerCaptureHotkeys()

        HistoryStore.shared.maxItems = max(1, settings.historyLimit)
        HistoryStore.shared.autoIndexOCREnabled = settings.autoIndexHistoryOCR
        if settings.autoIndexHistoryOCR {
            HistoryStore.shared.backfillMissingOCRIfNeeded()
        }
        syncTextClipboardStoreSettings()
        // 设置变更后即时生效：同步自动清理档位 + 立刻清一次过期非星标条目
        applyHistoryAutoCleanSettings()
        // 设置面板切换「外部复制含文字图片时轻提示」或「文本剪贴板历史」后即时生效（无需重启）
        ClipboardImageWatcher.shared.configure(
            imagePromptEnabled: settings.smartClipboardImagePrompt,
            textHistoryEnabled: settings.textClipboardEnabled
        )

        Log.event(.hotkey, "hotkey.rebind", [
            "region": settings.hotkeyRegion,
            "full": settings.hotkeyFullScreen,
            "spotlight": settings.hotkeyHistorySpotlight,
            "textClipboard": settings.hotkeyTextClipboard,
            "recVideo": settings.hotkeyRecordVideo,
            "recGIF": settings.hotkeyRecordGIF,
        ])
    }

    private func registerCaptureHotkeys() {
        let region = HotkeySpec.parse(settings.hotkeyRegion) ?? HotkeySpec(keyCode: UInt32(kVK_ANSI_A), modifiers: [.command, .shift])
        let full = HotkeySpec.parse(settings.hotkeyFullScreen) ?? HotkeySpec(keyCode: UInt32(kVK_ANSI_S), modifiers: [.command, .shift])
        let spotlight = HotkeySpec.parse(settings.hotkeyHistorySpotlight) ?? HotkeySpec(keyCode: UInt32(kVK_ANSI_V), modifiers: [.option, .command])
        let recVideo = HotkeySpec.parse(settings.hotkeyRecordVideo) ?? HotkeySpec(keyCode: UInt32(kVK_ANSI_R), modifiers: [.option, .command])
        let recGIF = HotkeySpec.parse(settings.hotkeyRecordGIF) ?? HotkeySpec(keyCode: UInt32(kVK_ANSI_G), modifiers: [.option, .command])
        regionHotKeyID = hotkeyCenter.register(keyCode: region.keyCode, modifiers: region.modifiers) { [weak self] in
            self?.beginRegionCapture(source: "hotkey")
        }
        fullHotKeyID = hotkeyCenter.register(keyCode: full.keyCode, modifiers: full.modifiers) { [weak self] in
            self?.beginFullScreenCapture()
        }
        historySpotlightHotKeyID = hotkeyCenter.register(keyCode: spotlight.keyCode, modifiers: spotlight.modifiers) { [weak self] in
            self?.toggleHistorySpotlight()
        }
        let trimmedTextClipboardHotkey = settings.hotkeyTextClipboard.trimmingCharacters(in: .whitespacesAndNewlines)
        if settings.textClipboardEnabled, !trimmedTextClipboardHotkey.isEmpty {
            let textClipboard = HotkeySpec.parse(trimmedTextClipboardHotkey)
                ?? HotkeySpec(keyCode: UInt32(kVK_ANSI_V), modifiers: [.control, .command])
            textClipboardHotKeyID = hotkeyCenter.register(
                keyCode: textClipboard.keyCode,
                modifiers: textClipboard.modifiers
            ) { [weak self] in
                self?.toggleTextClipboardSpotlight()
            }
        }
        recordVideoHotKeyID = hotkeyCenter.register(keyCode: recVideo.keyCode, modifiers: recVideo.modifiers) { [weak self] in
            self?.beginRegionRecording(format: .mp4)
        }
        recordGIFHotKeyID = hotkeyCenter.register(keyCode: recGIF.keyCode, modifiers: recGIF.modifiers) { [weak self] in
            self?.beginRegionRecording(format: .gif)
        }
        // ⚠️ 兜底热键（⌥⌘H / ⌃⌥D / ⌥⌘, / ⌥⌘P）只注册一次——rebind 不会走这里
        guard !everRegisteredFallbacks else { return }
        everRegisteredFallbacks = true
        // 兜底可达性（菜单栏满时图标会被系统隐藏，实测连最小 App 也不显示）：
        // ⌥⌘H 在光标处弹出完整菜单，⌥⌘, 直接开设置
        deps.hotkeys.register(keyCode: UInt32(kVK_ANSI_H), modifiers: [.option, .command]) { [weak self] in
            self?.tray.showMenuAtCursor()
        }
        // 延时截图（默认 3 秒）：⌃⌥D
        deps.hotkeys.register(keyCode: UInt32(kVK_ANSI_D), modifiers: [.control, .option]) { [weak self] in
            self?.beginDelayedCapture(seconds: 3)
        }
        // 兜底可达性：菜单栏满时托盘图标可能被系统整体隐藏（tray.hidden.overflow 病例），
        // ⌥⌘, 直接打开设置窗口，保证无图标也能进设置
        deps.hotkeys.register(
            keyCode: UInt32(kVK_ANSI_Comma), modifiers: [.option, .command]
        ) {
            Log.event(.hotkey, "hotkey.settings", ["key": "opt-cmd-comma"])
            SettingsWindowController.shared.show(store: UserDefaultsSettingsStore())
        }
        // 贴图 Boss Key（一键隐藏/恢复全部贴图）：⌥⌘P
        deps.hotkeys.register(
            keyCode: UInt32(kVK_ANSI_P), modifiers: [.option, .command]
        ) { [weak self] in
            self?.toggleAllPinsVisibility()
        }
    }

    func teardown() {
        MCPBridgeServer.shared.stop()
        hotkeyCenter.teardown()
        if let monitor = pinKeyLocalMonitor {
            NSEvent.removeMonitor(monitor)
            pinKeyLocalMonitor = nil
        }
        if let textClipboardObserver {
            NotificationCenter.default.removeObserver(textClipboardObserver)
            self.textClipboardObserver = nil
        }
    }

    private func installPinShortcutMonitor() {
        if let existing = pinKeyLocalMonitor {
            NSEvent.removeMonitor(existing)
            pinKeyLocalMonitor = nil
        }
        pinKeyLocalMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            if PinWindowController.matchesSendToAIHotkey(event) {
                let handled = MainActor.assumeIsolated { () -> Bool in
                    guard let self,
                          NSApp.isActive,
                          !OCRResultPanel.isPresented,
                          self.state == .idle,
                          !(NSApp.keyWindow?.windowController is CollageEditorWindowController)
                    else { return false }
                    if let key = NSApp.keyWindow,
                       key.isVisible,
                       key.canBecomeKey,
                       !(key is PinWindow),
                       !(key is GroupBorderPanel),
                       !(key is GroupBackdropPanel) {
                        return false
                    }
                    return PinWindowController.handleActiveSendToAIShortcut()
                }
                return handled ? nil : event
            }
            let mods = event.modifierFlags.intersection([.command, .option, .control, .shift])
            guard mods == .command || mods == [.command, .shift] else { return event }
            let isW = Int(event.keyCode) == kVK_ANSI_W
                || event.charactersIgnoringModifiers?.lowercased() == "w"
            guard isW else { return event }
            let closeGroup = mods.contains(.shift)
            let handled = MainActor.assumeIsolated { () -> Bool in
                guard let self, NSApp.isActive else { return false }
                if !closeGroup, OCRResultPanel.isPresented {
                    OCRResultPanel.dismissIfPresented()
                    return true
                }
                if !closeGroup, self.overlayController?.handleSessionCloseShortcut() == true {
                    return true
                }
                if !closeGroup,
                   let collage = NSApp.keyWindow?.windowController as? CollageEditorWindowController {
                    collage.toolbarAction(.cancel)
                    return true
                }
                guard self.state == .idle else { return false }
                if let border = NSApp.keyWindow as? GroupBorderPanel {
                    border.onCloseGroup?()
                    return true
                }
                if let backdrop = NSApp.keyWindow as? GroupBackdropPanel {
                    backdrop.onCloseGroup?()
                    return true
                }
                return PinWindowController.handleActiveCloseShortcut(closeGroup: closeGroup)
            }
            return handled ? nil : event
        }
    }

    // MARK: - 截图入口（热键 / 托盘菜单共用）

    /// TCC 防重弹闸（用户实报「点打开系统设置后框还要弹 1-2 次」）：
    /// 授权后未重启进程期间，再触发截图会让 SCK/WindowServer 再次请求录屏
    /// 权限 → TCC 又弹一次。此时直接用系统通知提示重启，不进截图流程。
    private func ensureCaptureReadiness() -> Bool {
        // 门禁语义（用户三次重申，TCCPermission.swift 注释里早写了但没实现）：
        // **未授权时快捷键/菜单不进截图流程，直接弹引导卡**（引导卡上
        // 「去授权」才是唯一的授权入口）——而不是唤起选区面板再让 SCK
        // 在半路弹 TCC 框（用户实报「快捷键唤起了面板、TCC 框又弹」）。
        let granted = deps.permission.isGranted()
        if granted {
            syncPermissionMirror()
            return true
        }

        // 系统设置里已开但进程未重启：提示重启（防 TCC 重弹）
        if permissionPromptWindowActive {
            Log.event(.app, "capture.blocked.pendingRestart")
            CaptureToast.show(message: "权限已开启，重启 Snapcut 后生效", status: .warn)
            return false
        }

        // 未授权 → 弹引导卡（唯一授权路径），拦下截图
        Log.event(.app, "capture.blocked.unauthorized")
        presentOnboardingForce()
        return false
    }

    /// 托盘「去授权」入口：弹引导卡（引导卡上的「去授权」按钮是唯一授权路径）
    func presentOnboardingFromTray() {
        presentOnboardingForce()
    }

    /// 强制弹引导卡（未授权门禁触发；已开着则前置聚焦）
    private func presentOnboardingForce() {
        if let window = onboardingWindow, window.isVisible {
            window.makeKeyAndOrderFront(nil)
            return
        }
        presentOnboardingIfNeeded()
    }

    private var permissionPromptWindowActive = false
    /// 由 permission.request 路径调用：标记 TCC 弹框窗口期（5 分钟）
    func markPermissionPromptShown() {
        permissionPromptWindowActive = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 300) { [weak self] in
            self?.permissionPromptWindowActive = false
        }
    }

    /// 滚动长图轻量预览浮卡入口（手动收尾 / 到底自动收尾统一弹出，提供复制 / 贴图 / 编辑 / 保存 / 发给 AI）
    func presentScrollPreview(
        image: CGImage,
        scale: CGFloat,
        viewportHeightPx: Int,
        sourceApp: String?,
        previousApp: NSRunningApplication?,
        pinRect: CGRect,
        preferredScreen: NSScreen?,
        fallbackMessage: String?
    ) {
        let payload = ScrollPreviewPanel.Payload(
            image: image,
            scale: scale,
            viewportHeightPx: viewportHeightPx,
            sourceApp: sourceApp,
            fallbackMessage: fallbackMessage
        )
        let restorePreviousApp: () -> Void = {
            if let prev = previousApp,
               !prev.isTerminated,
               prev.processIdentifier != NSRunningApplication.current.processIdentifier {
                _ = prev.activate()
            }
        }
        let callbacks = ScrollPreviewPanel.Callbacks(
            onCopy: { [weak self] img in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    _ = await ClipboardWriter.writeImageAsync(
                        img,
                        scale: scale,
                        exportScale: self.settings.imageExportScale
                    )
                    CaptureSoundPlayer.play()
                    restorePreviousApp()
                    self.showCopyToast(image: img, snapshot: nil, message: "长图已复制")
                }
            },
            onPin: { img in
                PinWindowController.recordExternalFrontmostApp(previousApp)
                if let targetScreen = preferredScreen ?? DisplayRegistry.screenAtMouse() ?? NSScreen.main ?? NSScreen.screens.first {
                    let pinned = PinWindowController.pin(img, atGlobalRect: pinRect, on: targetScreen)
                    CaptureSoundPlayer.play()
                    pinned.focusWindow()
                }
            },
            onEdit: { [weak self] img in
                self?.openStandaloneEditor(image: img, preferredScreen: preferredScreen)
            },
            onSave: { [weak self] img in
                self?.quickSaveScroll(image: img, scale: scale)
            },
            onSendToAI: { [weak self] img in
                guard let self else { return }
                self.deliverImagesToAI(
                    [img],
                    prefix: "sc",
                    originalBytesOverride: Self.recentHistoryPNGBytes(matching: img),
                    expectHistoryPNGMatch: true
                )
            },
            onSendToAIContextMenu: { [weak self] anchorView, img in
                self?.presentSendToAIMenuForScroll(anchoredTo: anchorView, image: img)
            },
            onDismissWithoutAction: {
                restorePreviousApp()
            },
            aiTargetTooltipProvider: { [weak self] in
                self?.aiTargetTooltipText() ?? "发给 AI · ⌘↩（右键切目标）"
            },
            aiSliceSummaryProvider: { [weak self] img in
                let tier = self?.settings.aiWorkflowConfig.defaultTier ?? .standard
                let plan = AIExportPolicy.planTallImageSlices(
                    pixelWidth: img.width,
                    pixelHeight: img.height,
                    tier: tier
                )
                return plan.isSliced ? "AI 分 \(plan.cropRects.count) 段" : nil
            }
        )
        ScrollPreviewPanel.shared.show(payload: payload, callbacks: callbacks)
    }

    /// 滚动长图的保存面板入口（ScrollController 调；exporter 私有经此转发）
    func quickSaveScroll(image: CGImage, scale: CGFloat? = nil) {
        exporter.savePanel(image, scale: scale, options: settings.imageExportOptions)
    }

    /// 区域截图与全屏截图完成后的统一导出路由（遵循 `settings.afterCapture` 与导出格式/分辨率策略）
    private func handleCapturedImageExport(_ result: OverlayController.Result, isFullScreen: Bool) {
        switch result {
        case .copy(let image):
            state = .exporting
            let exportScreen = overlayController?.lastExportScreen
                ?? DisplayRegistry.screenAtMouse()
                ?? NSScreen.main
                ?? NSScreen.screens.first
            let exportScale = overlayController?.lastExportScale
                ?? exportScreen.map { max(1, $0.backingScaleFactor) }
            let snapshot = overlayController?.lastExportSnapshot
            switch settings.afterCapture {
            case .copy:
                exporter.copyToClipboard(
                    image,
                    scale: exportScale,
                    exportScale: settings.imageExportScale
                )
                // 复制反馈（设置可关）：右下角 toast，不抢焦点。
                // 点击 toast → 恢复干净底图 + 矢量标注继续重编
                showCopyToast(image: image, snapshot: snapshot)
            case .save:
                performQuickSave(image: image, scale: exportScale, alwaysFinishToIdle: true)
                return
            case .pin:
                let targetRect: CGRect?
                if !isFullScreen,
                   let selectionGlobal = overlayController?.lastSelectionGlobal,
                   selectionGlobal.width > 1,
                   selectionGlobal.height > 1 {
                    targetRect = selectionGlobal
                } else if let screen = exportScreen {
                    targetRect = centeredPinRect(for: image, on: screen, maxRatio: isFullScreen ? 0.70 : 0.72)
                } else {
                    targetRect = nil
                }
                if let targetRect {
                    deps.pinning.pin(image, atGlobalRect: targetRect)
                    CaptureSoundPlayer.play()
                }
            }
        case .save(let image):
            state = .exporting
            let exportScreen = overlayController?.lastExportScreen
                ?? DisplayRegistry.screenAtMouse()
                ?? NSScreen.main
                ?? NSScreen.screens.first
            let exportScale = overlayController?.lastExportScale
                ?? exportScreen.map { max(1, $0.backingScaleFactor) }
            exporter.savePanel(
                image,
                scale: exportScale,
                options: settings.imageExportOptions
            ) { [weak self] _ in
                self?.finishExportToIdle()
            }
            return
        case .cancelled:
            break
        }
        finishExportToIdle()
    }

    func beginRegionCapture(source: String = "unknown") {
        let pid = "\(ProcessInfo.processInfo.processIdentifier)"
        if state == .overlay {
            // 已在选区态时再次按 F1：若光标移到了另一块屏则直接切换屏幕重开，
            // 若在同屏则立刻提至最前并刷新十字准星与放大镜，绝不静默丢弃让用户以为卡死
            Log.event(.app, "capture.refocus", ["source": source, "pid": pid])
            overlayController?.refocusOrSwitchScreenForCapture()
            return
        }
        guard state == .idle else {
            Log.event(.app, "capture.ignored", [
                "state": state.rawValue,
                "source": source,
                "pid": pid,
            ])
            return
        }
        if source != "delayed" && source != "selftest", let endedAt = lastCaptureEndedAt {
            let elapsedNs = DispatchTime.now().uptimeNanoseconds - endedAt.uptimeNanoseconds
            if elapsedNs < 180_000_000 {
                let elapsedMs = Int(elapsedNs / 1_000_000)
                Log.event(.app, "capture.debounced", [
                    "source": source,
                    "elapsedMs": "\(elapsedMs)",
                    "pid": pid,
                ])
                return
            }
        }
        if HistorySpotlightPanel.shared.isVisible {
            HistorySpotlightPanel.shared.dismissWithoutRestoringFocus()
        }
        guard ensureCaptureReadiness() else { return }
        Log.event(.app, "capture.begin", ["source": source, "pid": pid])
        state = .overlay
        if overlayController == nil {
            overlayController = OverlayController()
        }
        let started = DispatchTime.now()
        overlayController?.begin { [weak self] result in
            self?.handleCapturedImageExport(result, isFullScreen: false)
        }
        let elapsedMs = Int(Double(DispatchTime.now().uptimeNanoseconds - started.uptimeNanoseconds) / 1_000_000)
        if elapsedMs > 50 {
            Log.error(.overlay, "overlay.open.slow", ["ms": "\(elapsedMs)"])
        }
    }

    // MARK: - 屏幕录制与 GIF 录制

    private(set) var isRecordingActive = false
    private(set) var isRecordingExporting = false

    /// 托盘/全局热键直接进入框选录制（再次触发热键可停止正在进行的录制）
    func beginRegionRecording(format: RecordingFormat) {
        if isRecordingActive {
            stopActiveRecording()
            return
        }
        if isRecordingExporting {
            CaptureToast.show(message: "上一段录屏正在后台导出，请稍候…", status: .warn)
            return
        }
        guard state == .idle else {
            Log.event(.recording, "recording.ignored", ["state": state.rawValue])
            return
        }
        if HistorySpotlightPanel.shared.isVisible {
            HistorySpotlightPanel.shared.dismissWithoutRestoringFocus()
        }
        if TrayPopoverController.shared.isPresentedOrClosing {
            TrayPopoverController.shared.dismiss(animated: false, reason: "beginRecording")
        }
        guard ensureCaptureReadiness() else { return }
        state = .overlay
        if overlayController == nil {
            overlayController = OverlayController()
        }
        overlayController?.beginForRecording(format: format) { [weak self] _ in
            self?.state = .idle
        }
    }

    func stopActiveRecording() {
        overlayController?.stopRecordingFromBar()
    }

    func cancelActiveRecording() {
        overlayController?.cancelRecordingSession()
    }

    func setRecordingActiveState(_ active: Bool) {
        isRecordingActive = active
        if UserDefaults.standard.bool(forKey: "app.recording.active") != active {
            UserDefaults.standard.set(active, forKey: "app.recording.active")
        }
    }

    func updateRecordingOptions(_ options: RecordingOptions) {
        settings.recordingOptions = options
        UserDefaultsSettingsStore().save(settings)
    }

    private func resolvedRecordingSource(
        appOverride sourceAppOverride: String? = nil,
        bundleIDOverride sourceBundleIDOverride: String? = nil
    ) -> (app: String?, bundleID: String?) {
        let ownBundleID = Bundle.main.bundleIdentifier
        let validBundleOverride: String? = {
            guard let trimmed = sourceBundleIDOverride?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !trimmed.isEmpty,
                  trimmed != ownBundleID else {
                return nil
            }
            return trimmed
        }()

        if let override = sourceAppOverride?.trimmingCharacters(in: .whitespacesAndNewlines),
           !override.isEmpty,
           override != "Snapcut" {
            return (override, validBundleOverride)
        }
        if let name = overlayController?.previousAppName?.trimmingCharacters(in: .whitespacesAndNewlines),
           !name.isEmpty,
           name != "Snapcut" {
            let bundle = overlayController?.previousAppBundleID?.trimmingCharacters(in: .whitespacesAndNewlines)
            let validBundle = (bundle?.isEmpty == false && bundle != ownBundleID) ? bundle : nil
            return (name, validBundle)
        }
        if let front = NSWorkspace.shared.frontmostApplication,
           front.processIdentifier != NSRunningApplication.current.processIdentifier,
           let name = front.localizedName?.trimmingCharacters(in: .whitespacesAndNewlines),
           !name.isEmpty {
            let bundle = front.bundleIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines)
            let validBundle = (bundle?.isEmpty == false && bundle != ownBundleID) ? bundle : nil
            return (name, validBundle)
        }
        return (nil, validBundleOverride)
    }

    /// 录屏点击停止后立刻接管后台异步收尾：台前边框与控制条已 0ms 撤场，
    /// 仅在屏幕右下角展示不抢焦点的轻量状态胶囊，完成后自动弹通知并入库视觉记忆
    func finalizeRecordingInBackground(
        format: RecordingFormat,
        sourceApp: String?,
        sourceBundleID: String? = nil,
        telemetry: RecordingTelemetryFile? = nil,
        stopAction: @escaping @MainActor () async throws -> RecordingResult
    ) {
        guard !isRecordingExporting else { return }
        isRecordingExporting = true
        setRecordingActiveState(false)
        CaptureToast.showPending(message: format == .gif ? "正在后台导出 GIF…" : "正在后台保存视频…")

        Task { @MainActor [weak self] in
            defer { self?.isRecordingExporting = false }
            do {
                let result = try await stopAction()
                guard let self else {
                    CaptureToast.dismissCurrent()
                    return
                }
                self.handleRecordingCompleted(
                    result,
                    sourceAppOverride: sourceApp,
                    sourceBundleIDOverride: sourceBundleID,
                    telemetry: telemetry
                )
            } catch {
                Log.error(.recording, "recording.stop.fail", ["err": error.localizedDescription])
                CaptureToast.show(message: "录制导出失败：\(error.localizedDescription)", status: .warn)
            }
        }
    }

    func handleRecordingInterruptedAndSaved(
        _ result: RecordingResult,
        reason: String,
        sourceApp: String?,
        sourceBundleID: String?,
        telemetry: RecordingTelemetryFile?
    ) {
        setRecordingActiveState(false)
        Log.event(.recording, "recording.interruptedAndSaved", [
            "reason": reason,
            "format": result.format.rawValue,
            "bytes": "\(result.fileSizeBytes)",
        ])
        CaptureToast.show(message: reason, status: .warn)
        handleRecordingCompleted(
            result,
            sourceAppOverride: sourceApp,
            sourceBundleIDOverride: sourceBundleID,
            telemetry: telemetry,
            toastDelay: result.isTemporaryFile ? 0 : 2.0
        )
    }

    func handleRecordingCompleted(
        _ result: RecordingResult,
        sourceAppOverride: String? = nil,
        sourceBundleIDOverride: String? = nil,
        telemetry: RecordingTelemetryFile? = nil,
        toastDelay: TimeInterval = 0
    ) {
        let resolvedSource = resolvedRecordingSource(
            appOverride: sourceAppOverride,
            bundleIDOverride: sourceBundleIDOverride
        )
        let sourceApp = resolvedSource.app
        let resolvedBundleID = resolvedSource.bundleID
        exporter.finalizeAskEveryTimeRecording(result) { [weak self] finalResult in
            guard let self, let finalResult else {
                if let micURL = result.isolatedMicAudioURL {
                    try? FileManager.default.removeItem(at: micURL)
                }
                CaptureToast.dismissCurrent()
                return
            }
            CaptureSoundPlayer.play()
            HistoryStore.shared.recordMedia(finalResult, sourceApp: sourceApp, sourceBundleID: resolvedBundleID)
            if finalResult.format == .mp4, let telemetry {
                self.deps.history.saveRecordingTelemetry(telemetry, forFileURL: finalResult.fileURL)
            }
            if finalResult.format == .mp4, let micURL = finalResult.isolatedMicAudioURL {
                let transcriber = self.speechTranscriber
                let targetFileURL = finalResult.fileURL
                Task.detached(priority: .utility) { [weak self] in
                    defer { try? FileManager.default.removeItem(at: micURL) }
                    if let transcript = await transcriber.transcribe(
                        mediaURL: micURL,
                        preferredLocaleIdentifier: nil,
                        audioSourceLabel: "isolated_mic"
                    ) {
                        await MainActor.run { [weak self] in
                            self?.deps.history.saveRecordingTranscript(transcript, forFileURL: targetFileURL)
                            Log.event(.recording, "recording.transcript.done", [
                                "engine": transcript.engine,
                                "segments": "\(transcript.segments.count)",
                                "hasSpeech": "\(transcript.hasSpeech)",
                            ])
                        }
                    }
                }
            } else if let micURL = finalResult.isolatedMicAudioURL ?? result.isolatedMicAudioURL {
                try? FileManager.default.removeItem(at: micURL)
            }

            let copyFile: @MainActor (URL) -> Void = { [weak self] url in
                self?.copyFileToClipboard(url)
            }
            let revealInFinder: @MainActor (URL) -> Void = { [weak self] url in
                self?.revealFileInFinder(url)
            }
            let copyPath: @MainActor (URL) -> Void = { [weak self] url in
                self?.copyFilePathToClipboard(url)
            }
            let discardFile: @MainActor (URL) -> Void = { [weak self] url in
                self?.deleteFileWithToast(url, successMessage: "已删除本次录制")
            }

            let presentToast: @MainActor () -> Void = { [weak self] in
                CaptureToast.showRecording(
                    finalResult,
                    onCopyFile: copyFile,
                    onRevealInFinder: revealInFinder,
                    onCopyPath: copyPath,
                    onOpen: { [weak self] _ in
                        guard let self else { return }
                        if finalResult.format == .gif {
                            self.presentGIFPreview(for: finalResult, discardSuccessMessage: "已删除本次录制")
                        } else {
                            self.presentVideoPreview(for: finalResult, isExternal: false)
                        }
                    },
                    onDiscard: discardFile
                )
            }

            if toastDelay > 0 {
                DispatchQueue.main.asyncAfter(deadline: .now() + toastDelay) {
                    MainActor.assumeIsolated {
                        presentToast()
                    }
                }
            } else {
                presentToast()
            }
        }
    }

    /// 托盘入口：打开本地视频文件进行裁剪或转 GIF（绝不覆写、绝不删除用户原文件）
    func openLocalVideoForTrimOrGIF() {
        NSApp.activate(ignoringOtherApps: true)
        let panel = NSOpenPanel()
        panel.title = "打开视频裁剪 / 转 GIF"
        panel.prompt = "打开"
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.allowedContentTypes = [.mpeg4Movie, .quickTimeMovie, .movie]

        guard panel.runModal() == .OK, let url = panel.url else { return }

        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let result = try await self.deps.videoPostProcessor.describeVideo(url: url)
                Log.event(.recording, "recording.externalVideo.open", [
                    "ext": url.pathExtension.lowercased(),
                    "px": "\(result.pixelWidth)x\(result.pixelHeight)",
                    "duration": String(format: "%.2f", result.duration),
                ])
                self.presentVideoPreview(for: result, isExternal: true)
            } catch {
                Log.error(.recording, "recording.externalVideo.fail", [
                    "err": error.localizedDescription,
                ])
                CaptureToast.show(message: "无法打开视频：\(error.localizedDescription)", status: .warn)
            }
        }
    }

    private func presentVideoPreview(for result: RecordingResult, isExternal: Bool) {
        let deps = self.deps
        let recordingOptions = self.settings.recordingOptions
        let gifOptions = GIFConversionOptions(
            fps: max(10, min(20, recordingOptions.gifFPS)),
            maxDimension: recordingOptions.gifScale1x ? 960 : 1440
        )

        let copyFile: (URL) -> Void = { [weak self] url in
            self?.copyFileToClipboard(url)
        }
        let revealInFinder: (URL) -> Void = { [weak self] url in
            self?.revealFileInFinder(url)
        }
        let discardRecordingFile: (URL) -> Void = { [weak self] url in
            self?.deleteFileWithToast(url, successMessage: "已删除本次录制")
        }
        let openGIFPreview: (RecordingResult) -> Void = { [weak self] gifResult in
            self?.presentGIFPreview(
                for: gifResult,
                discardSuccessMessage: isExternal ? "已删除生成的 GIF" : "已删除本次录制"
            )
        }
        let onDiscard: ((URL) -> Void)? = isExternal ? nil : discardRecordingFile
        let onTrim: (RecordingResult, VideoTrimRange) async throws -> RecordingResult = { [weak self] current, range in
            let destination = isExternal
                ? Self.uniqueSiblingURL(
                    for: current.fileURL,
                    suffix: "-trimmed",
                    fileExtension: "mp4"
                )
                : current.fileURL
            let trimmed = try await deps.videoPostProcessor.trimMP4(
                sourceURL: current.fileURL,
                range: range,
                destinationURL: destination
            )
            Log.event(.recording, isExternal ? "recording.trim.external" : "recording.trim.rewrite", [
                "duration": String(format: "%.2f", trimmed.duration),
                "bytes": "\(trimmed.fileSizeBytes)",
            ])
            await MainActor.run { [weak self] in
                if !isExternal {
                    self?.deps.history.invalidateRecordingTranscript(forFileURL: trimmed.fileURL)
                }
                HistoryStore.shared.recordMedia(trimmed, sourceApp: nil)
            }
            return trimmed
        }
        let onConvertToGIF: (
            RecordingResult, VideoTrimRange, @escaping @Sendable (Double) -> Void
        ) async throws -> RecordingResult = { current, range, progress in
            let destination = Self.uniqueSiblingURL(
                for: current.fileURL,
                fileExtension: "gif"
            )
            let gifResult = try await deps.videoPostProcessor.convertMP4ToGIF(
                sourceURL: current.fileURL,
                range: range,
                options: gifOptions,
                destinationURL: destination,
                onProgress: progress
            )
            Log.event(.recording, "recording.convertGIF.write", [
                "bytes": "\(gifResult.fileSizeBytes)",
                "frames": "\(gifResult.frameCount)",
            ])
            await MainActor.run {
                HistoryStore.shared.recordMedia(gifResult, sourceApp: nil)
            }
            return gifResult
        }
        let onExportMP4: (
            RecordingResult, VideoTrimRange, VideoExportOptions, @escaping @Sendable (Double) -> Void
        ) async throws -> RecordingResult = { current, range, options, progress in
            let destination = Self.uniqueSiblingURL(
                for: current.fileURL,
                suffix: options.filenameSuffix,
                fileExtension: "mp4"
            )
            let exported = try await deps.videoPostProcessor.exportMP4(
                sourceURL: current.fileURL,
                range: range,
                options: options,
                destinationURL: destination,
                onProgress: progress
            )
            Log.event(.recording, "recording.exportMP4.ok", [
                "preset": options.preset.rawValue,
                "rate": String(format: "%.2f", options.effectivePlaybackRate),
                "stripAudio": "\(options.stripAudio)",
                "duration": String(format: "%.2f", exported.duration),
                "bytes": "\(exported.fileSizeBytes)",
            ])
            await MainActor.run {
                HistoryStore.shared.recordMedia(exported, sourceApp: nil)
                CaptureToast.show(message: "已导出 MP4（\(exported.formattedSize)）", status: .ok)
            }
            return exported
        }

        let postProcessor = deps.videoPostProcessor
        let onExtractFrame: @Sendable (URL, TimeInterval) async throws -> CGImage = { url, time in
            try await postProcessor.extractFrame(from: url, at: time)
        }
        let onCaptureFrame: (CGImage, VideoPreviewPanel.FrameCaptureAction) -> Void = { [weak self] frameImage, action in
            guard let self else { return }
            switch action {
            case .copy:
                self.exporter.copyToClipboard(
                    frameImage,
                    scale: nil,
                    exportScale: self.settings.imageExportScale
                )
                self.deps.history.record(frameImage)
                CaptureToast.show(
                    message: "已复制当前画面帧（\(frameImage.width)×\(frameImage.height)）",
                    status: .ok
                )
            case .pin:
                if let screen = DisplayRegistry.screenAtMouse() ?? NSScreen.main ?? NSScreen.screens.first {
                    let pinRect = self.centeredPinRect(for: frameImage, on: screen, maxRatio: 0.72)
                    self.deps.pinning.pin(frameImage, atGlobalRect: pinRect)
                    CaptureSoundPlayer.play()
                    self.deps.history.record(frameImage)
                    CaptureToast.show(message: "已将当前画面帧贴到屏幕", status: .ok)
                } else {
                    CaptureToast.show(message: "未找到可用显示器，无法贴图", status: .warn)
                }
            case .annotate:
                guard self.state == .idle else {
                    CaptureToast.show(message: "当前正在进行其他截图或编辑，请完成后再试", status: .warn)
                    return
                }
                VideoPreviewPanel.shared.dismiss()
                self.openStandaloneEditor(image: frameImage)
            }
        }

        let onGenerateStoryboard: (
            RecordingResult, VideoTrimRange, Int, [VideoFrameDeltaSample]?, Bool
        ) async throws -> StoryboardOutput = { [weak self] current, range, maxFrames, precomputedDeltas, showClickMarkers in
            let (events, sourceApp, tier) = await MainActor.run { () -> ([RecordingTelemetryEvent], String?, AIImageQualityTier) in
                guard let self else { return ([], nil, .standard) }
                let loadedEvents = self.deps.history.loadRecordingTelemetry(forFileURL: current.fileURL)?.events ?? []
                let targetPath = current.fileURL.standardizedFileURL.path
                let matchedSourceApp = HistoryStore.shared.records().first { record in
                    record.mediaFileURL?.standardizedFileURL.path == targetPath
                }?.sourceApp
                return (loadedEvents, matchedSourceApp, self.settings.aiWorkflowConfig.defaultTier)
            }
            return try await postProcessor.generateStoryboard(
                sourceURL: current.fileURL,
                range: range,
                maxFrames: maxFrames,
                events: events,
                precomputedDeltas: precomputedDeltas,
                showClickMarkers: showClickMarkers,
                sourceApp: sourceApp,
                tier: tier
            )
        }
        let onSendStoryboardToAI: (StoryboardOutput, Bool) -> Void = { [weak self] output, includeTimeline in
            guard let self else { return }
            VideoPreviewPanel.shared.dismiss()
            let frameW = result.pixelWidth > 0 ? result.pixelWidth : output.image.width
            let frameH = result.pixelHeight > 0 ? result.pixelHeight : output.image.height
            let audit = Self.storyboardAuditOverrides(
                sourceURL: result.fileURL,
                frameWidth: frameW,
                frameHeight: frameH,
                frameCount: output.frames.count,
                fallbackBytes: result.fileSizeBytes,
                isAutoCropped: output.appliedCropROI != nil
            )
            let targetHost = self.deps.agentDeliverer.preferredHost(
                pinnedBundleID: nil,
                settings: self.settings.aiWorkflowConfig
            )
            let supplementary = self.recordingStoryboardSupplementaryText(
                output: output,
                fileURL: result.fileURL,
                range: VideoTrimRange.full(duration: max(0.1, output.diagnostics?.durationSeconds ?? result.duration)),
                includeTimeline: includeTimeline,
                isTUI: targetHost?.mode == .tuiFilePath
            )
            self.deliverImagesToAI(
                [output.image],
                prefix: "sb",
                supplementaryText: supplementary,
                channel: .storyboard,
                originalPixelSizeOverride: audit.pixelSize,
                originalTokensOverride: audit.originalTokens,
                originalBytesOverride: audit.originalBytes,
                itemCountOverride: audit.itemCount,
                mediaKind: audit.mediaKind,
                detailNote: audit.detailNote
            )
        }
        let onCopyStoryboardImage: (CGImage) -> Void = { [weak self] image in
            guard let self else { return }
            self.exporter.copyToClipboard(image, scale: 1.0, exportScale: .native)
            CaptureToast.show(message: "已复制 AI 分镜图（\(image.width)×\(image.height)）", status: .ok)
        }
        let onCopyStoryboardPath: (StoryboardOutput, Bool) -> Void = { [weak self] output, includeTimeline in
            guard let self else { return }
            let frameW = result.pixelWidth > 0 ? result.pixelWidth : output.image.width
            let frameH = result.pixelHeight > 0 ? result.pixelHeight : output.image.height
            let audit = Self.storyboardAuditOverrides(
                sourceURL: result.fileURL,
                frameWidth: frameW,
                frameHeight: frameH,
                frameCount: output.frames.count,
                fallbackBytes: result.fileSizeBytes,
                isAutoCropped: output.appliedCropROI != nil
            )
            let supplementary = self.recordingStoryboardSupplementaryText(
                output: output,
                fileURL: result.fileURL,
                range: VideoTrimRange.full(duration: max(0.1, output.diagnostics?.durationSeconds ?? result.duration)),
                includeTimeline: includeTimeline,
                isTUI: true
            )
            self.copyShortPathsForAI(
                [output.image],
                prefix: "sb",
                supplementaryText: supplementary,
                channel: .storyboard,
                originalPixelSizeOverride: audit.pixelSize,
                originalTokensOverride: audit.originalTokens,
                originalBytesOverride: audit.originalBytes,
                itemCountOverride: audit.itemCount,
                mediaKind: audit.mediaKind,
                detailNote: audit.detailNote
            )
        }
        let aiTargetButtonTitleProvider: () -> String? = { [weak self] in
            guard let self,
                  let host = self.deps.agentDeliverer.preferredHost(
                    pinnedBundleID: nil,
                    settings: self.settings.aiWorkflowConfig
                  ) else {
                return nil
            }
            return "发给 \(host.displayName) (\(host.mode.shortLabel))"
        }

        let onQuickSendVideoToAI: (RecordingResult, VideoTrimRange) -> Void = { [weak self] current, range in
            self?.deliverRecordingToAI(fileURL: current.fileURL, trimRange: range)
        }
        let onSendVideoToAIContextMenu: (
            NSView, RecordingResult, VideoTrimRange, StoryboardOutput?, Bool
        ) -> Void = { [weak self] anchorView, current, range, currentStoryboard, includeTimeline in
            self?.presentSendToAIMenuForVideo(
                anchoredTo: anchorView,
                result: current,
                range: range,
                currentStoryboard: currentStoryboard,
                includeTimeline: includeTimeline
            )
        }

        let callbacks = VideoPreviewPanel.Callbacks(
            onCopyFile: copyFile,
            onRevealInFinder: revealInFinder,
            onDiscard: onDiscard,
            onTrim: onTrim,
            onConvertToGIF: onConvertToGIF,
            onExportMP4: onExportMP4,
            onOpenGIFPreview: openGIFPreview,
            onExtractFrame: onExtractFrame,
            onCaptureFrame: onCaptureFrame,
            onGenerateStoryboard: onGenerateStoryboard,
            onSendStoryboardToAI: onSendStoryboardToAI,
            onCopyStoryboardImage: onCopyStoryboardImage,
            onCopyStoryboardPath: onCopyStoryboardPath,
            aiTargetButtonTitleProvider: { aiTargetButtonTitleProvider() ?? "发给 AI" },
            onQuickSendVideoToAI: onQuickSendVideoToAI,
            onSendToAIContextMenu: onSendVideoToAIContextMenu
        )
        VideoPreviewPanel.shared.show(result: result, callbacks: callbacks)
    }

    /// 统一 GIF 预览窗入口（录屏完成、MP4 转 GIF 与历史回看共用，共享同一条 AI 分镜发送与右键选单管线）
    private func presentGIFPreview(for result: RecordingResult, discardSuccessMessage: String) {
        GIFPreviewPanel.shared.show(
            result: result,
            callbacks: GIFPreviewPanel.Callbacks(
                onCopyFile: { [weak self] url in
                    self?.copyFileToClipboard(url)
                },
                onRevealInFinder: { [weak self] url in
                    self?.revealFileInFinder(url)
                },
                onDiscard: { [weak self] url in
                    self?.deleteFileWithToast(url, successMessage: discardSuccessMessage)
                },
                onSendToAI: { [weak self] url in
                    self?.deliverGIFToAI(fileURL: url)
                },
                onSendToAIContextMenu: { [weak self] anchorView, url in
                    self?.presentSendToAIMenuForGIF(anchoredTo: anchorView, fileURL: url)
                },
                aiTargetTooltipProvider: { [weak self] in
                    self?.aiTargetTooltipText() ?? "发给 AI · ⌘↩（右键切目标）"
                }
            )
        )
    }

    private func copyFileToClipboard(_ url: URL) {
        _ = deps.clipboard.writeFileURL(url)
        CaptureToast.show(message: "已复制文件到剪贴板", status: .ok)
    }

    private func copyFilePathToClipboard(_ url: URL) {
        _ = deps.clipboard.writeText(url.path)
        Log.event(.recording, "recording.toast.copyPath", ["ext": url.pathExtension.lowercased()])
        CaptureToast.show(message: "已复制路径", status: .ok)
    }

    private func revealFileInFinder(_ url: URL) {
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    private func deleteFileWithToast(_ url: URL, successMessage: String) {
        do {
            try FileManager.default.removeItem(at: url)
            HistoryStore.shared.removeMediaRecord(forFileURL: url)
            Log.event(.recording, "recording.discard.ok")
            CaptureToast.show(message: successMessage, status: .ok)
        } catch {
            Log.error(.recording, "recording.discard.fail", ["err": error.localizedDescription])
            CaptureToast.show(message: "删除失败：\(error.localizedDescription)", status: .warn)
        }
    }

    private static func uniqueSiblingURL(
        for sourceURL: URL,
        suffix: String = "",
        fileExtension: String
    ) -> URL {
        let dir = sourceURL.deletingLastPathComponent()
        let stem = sourceURL.deletingPathExtension().lastPathComponent
        let plain = dir.appendingPathComponent("\(stem)\(suffix)").appendingPathExtension(fileExtension)
        guard FileManager.default.fileExists(atPath: plain.path) else { return plain }
        let unique = "\(Int(Date().timeIntervalSince1970))-\(Int.random(in: 100...999))"
        return dir.appendingPathComponent("\(stem)\(suffix)-\(unique)").appendingPathExtension(fileExtension)
    }

    /// 呼出或收起视觉记忆库 Spotlight 搜索面板（⌥⌘V / 托盘入口共用）
    func toggleHistorySpotlight() {
        if HistorySpotlightPanel.shared.isVisible {
            if HistorySpotlightPanel.shared.currentTab == .visual {
                HistorySpotlightPanel.shared.dismiss()
            } else {
                HistorySpotlightPanel.shared.switchTab(to: .visual)
            }
            return
        }
        guard state == .idle else {
            Log.event(.history, "history.spotlight.ignored", ["state": state.rawValue])
            return
        }
        if TrayPopoverController.shared.isPresentedOrClosing {
            TrayPopoverController.shared.dismiss(animated: false, reason: "historySpotlight")
        }
        HistorySpotlightPanel.shared.show(
            callbacks: makeHistorySpotlightCallbacks(),
            initialTab: .visual
        )
    }

    /// 呼出或收起文本剪贴板历史 Spotlight 搜索面板（⌃⌘V / 托盘入口共用）
    func toggleTextClipboardSpotlight() {
        guard settings.textClipboardEnabled else {
            CaptureToast.show(message: "文本剪贴板历史默认关闭，可在设置 → 通用中按需开启", status: .warn)
            return
        }
        if HistorySpotlightPanel.shared.isVisible {
            if HistorySpotlightPanel.shared.currentTab == .text {
                HistorySpotlightPanel.shared.dismiss()
            } else {
                HistorySpotlightPanel.shared.switchTab(to: .text)
            }
            return
        }
        guard state == .idle else {
            Log.event(.clipboard, "text_clipboard.spotlight.ignored", ["state": state.rawValue])
            return
        }
        if TrayPopoverController.shared.isPresentedOrClosing {
            TrayPopoverController.shared.dismiss(animated: false, reason: "textClipboardSpotlight")
        }
        HistorySpotlightPanel.shared.show(
            callbacks: makeHistorySpotlightCallbacks(),
            initialTab: .text
        )
    }

    /// 直达「录屏 / GIF 历史」筛选视图（托盘快捷菜单 / ⌥⌘H / 设置面板共用）
    func openRecordingsHistory() {
        if HistorySpotlightPanel.shared.isVisible {
            if TrayPopoverController.shared.isPresentedOrClosing {
                TrayPopoverController.shared.dismiss(animated: false, reason: "recordingsHistory")
            }
            if HistorySpotlightPanel.shared.currentTab != .visual {
                HistorySpotlightPanel.shared.switchTab(to: .visual)
            }
            HistorySpotlightPanel.shared.setRecordingsFilter(true)
            return
        }
        guard state == .idle else {
            Log.event(.history, "history.spotlight.ignored", ["state": state.rawValue])
            return
        }
        if TrayPopoverController.shared.isPresentedOrClosing {
            TrayPopoverController.shared.dismiss(animated: false, reason: "recordingsHistory")
        }
        HistorySpotlightPanel.shared.show(
            callbacks: makeHistorySpotlightCallbacks(),
            initialRecordingsOnly: true
        )
    }

    private func makeHistorySpotlightCallbacks() -> HistorySpotlightPanel.Callbacks {
        HistorySpotlightPanel.Callbacks(
            loadRecords: {
                HistoryStore.shared.records()
            },
            cachedThumbnail: { record, maxSize in
                HistoryStore.shared.cachedThumbnail(forRecordID: record.id, maxSize: maxSize)
            },
            loadThumbnailAsync: { record, maxSize in
                await HistoryStore.shared.loadThumbnailAsync(
                    forRecordID: record.id,
                    pixelSize: CGSize(width: record.width, height: record.height),
                    maxSize: maxSize
                )
            },
            onCopyImage: { [weak self] record in
                guard let self else { return }
                let copied = HistoryStore.shared.copyToPasteboard(id: record.id)
                guard copied else {
                    CaptureToast.show(message: "无法读取历史截图", status: .warn)
                    return
                }
                guard self.settings.showCopyNotification else { return }
                if let fullImage = HistoryStore.shared.loadFullImage(for: record.id) {
                    let recordID = record.id
                    CaptureToast.show(image: fullImage, onClick: { [weak self] in
                        guard let self else { return }
                        if let editable = HistoryStore.shared.loadEditableSession(for: recordID) {
                            self.reopenEditor(
                                image: editable.baseImage,
                                initialAnnotations: editable.payload.annotations,
                                savedCanvasSize: editable.payload.canvasSize
                            )
                        } else {
                            self.reopenEditor(image: fullImage)
                        }
                    })
                } else {
                    CaptureToast.show(message: "已复制到剪贴板", status: .ok)
                }
            },
            onReopenEdit: { [weak self] record in
                guard let self else { return }
                if let editable = HistoryStore.shared.loadEditableSession(for: record.id) {
                    self.reopenEditor(
                        image: editable.baseImage,
                        initialAnnotations: editable.payload.annotations,
                        savedCanvasSize: editable.payload.canvasSize
                    )
                } else if let fullImage = HistoryStore.shared.loadFullImage(for: record.id) {
                    self.reopenEditor(image: fullImage)
                } else {
                    CaptureToast.show(message: "无法读取历史截图", status: .warn)
                }
            },
            onPin: { [weak self] record in
                guard let self else { return }
                guard let img = HistoryStore.shared.loadFullImage(for: record.id) else {
                    CaptureToast.show(message: "无法读取历史截图", status: .warn)
                    return
                }
                guard let screen = DisplayRegistry.screenAtMouse() else { return }
                let visible = screen.visibleFrame
                let backing = max(1, screen.backingScaleFactor)
                let logicalW = max(1, CGFloat(img.width) / backing)
                let logicalH = max(1, CGFloat(img.height) / backing)
                let fit = min(1.0, min((visible.width * 0.75) / logicalW, (visible.height * 0.75) / logicalH))
                let w = max(1, (logicalW * fit).rounded())
                let h = max(1, (logicalH * fit).rounded())
                let rect = CGRect(
                    x: (visible.midX - w / 2).rounded(),
                    y: (visible.midY - h / 2).rounded(),
                    width: w,
                    height: h
                )
                self.deps.pinning.pin(img, atGlobalRect: rect)
            },
            onCopyOCRText: { [weak self] record in
                guard let self else { return }
                if !record.ocrText.isEmpty {
                    self.deps.clipboard.writeText(record.ocrText)
                    _ = TextClipboardStore.shared.record(
                        text: record.ocrText,
                        sourceApp: "Snapcut",
                        sourceBundleID: Bundle.main.bundleIdentifier,
                        origin: .snapcutOCR
                    )
                    CaptureToast.show(message: "已复制识别文字")
                } else {
                    CaptureToast.show(message: "该截图暂无可复制文字", status: .warn)
                }
            },
            // 拖出到 Finder/飞书等：只给文件路径，UI 层不直连 HistoryStore
            fileURLForRecord: { record in
                if record.isMediaRecording {
                    guard let url = record.mediaFileURL,
                          FileManager.default.fileExists(atPath: url.path) else { return nil }
                    return url
                }
                return HistoryStore.shared.imageFileURL(for: record.id)
            },
            onToggleStar: { record in
                HistoryStore.shared.toggleStar(id: record.id)
            },
            onSearch: { criteria in
                HistoryStore.shared.search(criteria: criteria)
            },
            appFacetsProvider: {
                HistoryStore.shared.appFacets(limit: 6)
            },
            onDeleteRecord: { record in
                HistoryStore.shared.delete(id: record.id)
            },
            onClearHistory: { includeStarred in
                self.clearHistory(includeStarred: includeStarred)
            },
            onOpenMedia: { [weak self] record in
                guard let self else { return }
                guard let url = record.mediaFileURL,
                      FileManager.default.fileExists(atPath: url.path) else {
                    CaptureToast.show(message: "原视频文件已移动或删除", status: .warn)
                    return
                }
                if record.mediaKind == .gif {
                    let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
                    let diskSize = (attrs?[.size] as? NSNumber)?.int64Value ?? record.mediaFileSizeBytes ?? 0
                    let thumbCGImage = HistoryStore.shared.loadFullImage(for: record.id)
                    let gifResult = RecordingResult(
                        format: .gif,
                        fileURL: url,
                        pixelWidth: record.width,
                        pixelHeight: record.height,
                        duration: record.mediaDuration ?? 0,
                        fileSizeBytes: diskSize,
                        frameCount: 0,
                        thumbnail: thumbCGImage
                    )
                    self.presentGIFPreview(for: gifResult, discardSuccessMessage: "已删除 GIF 文件")
                } else {
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        do {
                            let described = try await self.deps.videoPostProcessor.describeVideo(url: url)
                            self.presentVideoPreview(for: described, isExternal: true)
                        } catch {
                            Log.error(.recording, "recording.historyVideo.fail", [
                                "err": error.localizedDescription,
                            ])
                            CaptureToast.show(message: "无法打开视频：\(error.localizedDescription)", status: .warn)
                        }
                    }
                }
            },
            onCopyMediaFile: { [weak self] record in
                guard let self else { return }
                guard let url = record.mediaFileURL,
                      FileManager.default.fileExists(atPath: url.path) else {
                    CaptureToast.show(message: "原视频文件已移动或删除", status: .warn)
                    return
                }
                self.copyFileToClipboard(url)
            },
            onRevealMediaInFinder: { [weak self] record in
                guard let self else { return }
                guard let url = record.mediaFileURL,
                      FileManager.default.fileExists(atPath: url.path) else {
                    CaptureToast.show(message: "原视频文件已移动或删除", status: .warn)
                    return
                }
                self.revealFileInFinder(url)
            },
            onSendToAI: { [weak self] records in
                self?.deliverHistoryRecordsToAI(records)
            },
            textCallbacks: makeTextClipboardCallbacks()
        )
    }

    // MARK: - AI 工作流（F1 上下文瘦身 + GUI/TUI 双协议直推）

    /// 动态生成工具栏「发给 AI」悬停提示文案（含当前活跃目标宿主与快捷键）
    func aiTargetTooltipText() -> String {
        let hotkey = HotkeySpec.compactDisplay(settings.editorHotkey(for: "sendToAI"))
        let suffix = hotkey.isEmpty ? "（右键切目标）" : " · \(hotkey)（右键切目标）"
        if let host = deps.agentDeliverer.preferredHost(pinnedBundleID: nil, settings: settings.aiWorkflowConfig) {
            return "发给 \(host.displayName) (\(host.mode.shortLabel))\(suffix)"
        }
        return "发给 AI\(suffix)"
    }

    /// 供贴图等右键菜单展示当前默认宿主短标签
    func preferredAIHostLabel() -> String? {
        guard let host = deps.agentDeliverer.preferredHost(pinnedBundleID: nil, settings: settings.aiWorkflowConfig) else {
            return nil
        }
        return "\(host.displayName) · \(host.mode.shortLabel)"
    }

    /// 弹出轻量 AI 目标与档位切换选单（截图工具栏右键 / ⌥⌘↵ 共用）
    func presentSendToAIMenu(
        anchoredTo anchorView: NSView,
        imagesProvider: @escaping @MainActor () -> [CGImage],
        onBeforeDeliver: (@MainActor () -> Void)? = nil
    ) {
        presentUnifiedSendToAIMenu(
            anchoredTo: anchorView,
            deliverAction: { [weak self] tier, pinnedBundleID in
                guard let self else { return }
                let images = imagesProvider()
                guard !images.isEmpty else { return }
                onBeforeDeliver?()
                self.deliverImagesToAI(
                    images,
                    tier: tier,
                    supplementaryText: nil,
                    pinnedBundleID: pinnedBundleID
                )
            },
            copyShortPathAction: { [weak self] tier in
                guard let self else { return }
                let images = imagesProvider()
                guard !images.isEmpty else { return }
                onBeforeDeliver?()
                self.copyShortPathsForAI(images, tier: tier)
            }
        )
    }

    /// 录屏预览窗统一右键 / ⌥⌘↵ 宿主选单（与截图编辑器共用同一套目标选择与现场收录逻辑）
    private func presentSendToAIMenuForVideo(
        anchoredTo anchorView: NSView,
        result: RecordingResult,
        range: VideoTrimRange,
        currentStoryboard: StoryboardOutput?,
        includeTimeline: Bool
    ) {
        presentUnifiedSendToAIMenu(
            anchoredTo: anchorView,
            deliverAction: { [weak self] tier, pinnedBundleID in
                guard let self else { return }
                VideoPreviewPanel.shared.dismiss()
                if let currentStoryboard {
                    let frameW = result.pixelWidth > 0 ? result.pixelWidth : currentStoryboard.image.width
                    let frameH = result.pixelHeight > 0 ? result.pixelHeight : currentStoryboard.image.height
                    let audit = Self.storyboardAuditOverrides(
                        sourceURL: result.fileURL,
                        frameWidth: frameW,
                        frameHeight: frameH,
                        frameCount: currentStoryboard.frames.count,
                        fallbackBytes: result.fileSizeBytes,
                        isAutoCropped: currentStoryboard.appliedCropROI != nil
                    )
                    let targetHost = self.deps.agentDeliverer.preferredHost(
                        pinnedBundleID: pinnedBundleID,
                        settings: self.settings.aiWorkflowConfig
                    )
                    let supplementary = self.recordingStoryboardSupplementaryText(
                        output: currentStoryboard,
                        fileURL: result.fileURL,
                        range: range,
                        includeTimeline: includeTimeline,
                        isTUI: targetHost?.mode == .tuiFilePath
                    )
                    self.deliverImagesToAI(
                        [currentStoryboard.image],
                        tier: tier,
                        prefix: "sb",
                        supplementaryText: supplementary,
                        pinnedBundleID: pinnedBundleID,
                        channel: .storyboard,
                        originalPixelSizeOverride: audit.pixelSize,
                        originalTokensOverride: audit.originalTokens,
                        originalBytesOverride: audit.originalBytes,
                        itemCountOverride: audit.itemCount,
                        mediaKind: audit.mediaKind,
                        detailNote: audit.detailNote
                    )
                } else {
                    self.deliverRecordingToAI(
                        fileURL: result.fileURL,
                        trimRange: range,
                        tier: tier,
                        pinnedBundleID: pinnedBundleID
                    )
                }
            },
            copyShortPathAction: { [weak self] tier in
                guard let self else { return }
                VideoPreviewPanel.shared.dismiss()
                if let currentStoryboard {
                    let frameW = result.pixelWidth > 0 ? result.pixelWidth : currentStoryboard.image.width
                    let frameH = result.pixelHeight > 0 ? result.pixelHeight : currentStoryboard.image.height
                    let audit = Self.storyboardAuditOverrides(
                        sourceURL: result.fileURL,
                        frameWidth: frameW,
                        frameHeight: frameH,
                        frameCount: currentStoryboard.frames.count,
                        fallbackBytes: result.fileSizeBytes,
                        isAutoCropped: currentStoryboard.appliedCropROI != nil
                    )
                    let supplementary = self.recordingStoryboardSupplementaryText(
                        output: currentStoryboard,
                        fileURL: result.fileURL,
                        range: range,
                        includeTimeline: includeTimeline,
                        isTUI: true
                    )
                    self.copyShortPathsForAI(
                        [currentStoryboard.image],
                        tier: tier,
                        prefix: "sb",
                        supplementaryText: supplementary,
                        channel: .storyboard,
                        originalPixelSizeOverride: audit.pixelSize,
                        originalTokensOverride: audit.originalTokens,
                        originalBytesOverride: audit.originalBytes,
                        itemCountOverride: audit.itemCount,
                        mediaKind: audit.mediaKind,
                        detailNote: audit.detailNote
                    )
                } else {
                    self.deliverRecordingToAI(
                        fileURL: result.fileURL,
                        trimRange: range,
                        tier: tier,
                        copyShortPathOnly: true
                    )
                }
            }
        )
    }

    /// GIF 预览窗统一右键 / ⌥⌘↵ 宿主选单（与截图编辑器共用同一套目标选择与现场收录逻辑）
    private func presentSendToAIMenuForGIF(
        anchoredTo anchorView: NSView,
        fileURL: URL
    ) {
        presentUnifiedSendToAIMenu(
            anchoredTo: anchorView,
            deliverAction: { [weak self] tier, pinnedBundleID in
                guard let self else { return }
                GIFPreviewPanel.shared.dismiss()
                self.deliverGIFToAI(fileURL: fileURL, tier: tier, pinnedBundleID: pinnedBundleID)
            },
            copyShortPathAction: { [weak self] tier in
                guard let self else { return }
                GIFPreviewPanel.shared.dismiss()
                self.deliverGIFToAI(fileURL: fileURL, tier: tier, copyShortPathOnly: true)
            }
        )
    }

    /// 长图预览浮卡右键 / ⌥⌘↵ 宿主与档位选单
    private func presentSendToAIMenuForScroll(anchoredTo anchorView: NSView, image: CGImage) {
        let cachedBytes = Self.recentHistoryPNGBytes(matching: image)
        presentUnifiedSendToAIMenu(
            anchoredTo: anchorView,
            deliverAction: { [weak self] tier, pinnedBundleID in
                guard let self else { return }
                ScrollPreviewPanel.shared.dismiss(restoreFocus: false)
                self.deliverImagesToAI(
                    [image],
                    tier: tier,
                    prefix: "sc",
                    pinnedBundleID: pinnedBundleID,
                    originalBytesOverride: cachedBytes,
                    expectHistoryPNGMatch: true
                )
            },
            copyShortPathAction: { [weak self] tier in
                guard let self else { return }
                ScrollPreviewPanel.shared.dismiss(restoreFocus: false)
                self.copyShortPathsForAI(
                    [image],
                    tier: tier,
                    prefix: "sc",
                    originalBytesOverride: cachedBytes,
                    expectHistoryPNGMatch: true
                )
            }
        )
    }

    /// 全局唯一 AI 投递选单构建器（截图、MP4、GIF 共用，含「现场一键收录当前前台 App 为宿主」）
    private func presentUnifiedSendToAIMenu(
        anchoredTo anchorView: NSView,
        deliverAction: @escaping @MainActor (_ tier: AIImageQualityTier, _ pinnedBundleID: String?) -> Void,
        copyShortPathAction: @escaping @MainActor (_ tier: AIImageQualityTier) -> Void
    ) {
        let aiConfig = settings.aiWorkflowConfig
        let activeHosts = deps.agentDeliverer.activeHosts(settings: aiConfig)
        let preferred = deps.agentDeliverer.preferredHost(pinnedBundleID: nil, settings: aiConfig)

        let menu = NSMenu(title: "发给 AI")
        menu.autoenablesItems = false
        let bridge = AIMenuActionBridge()

        let header = NSMenuItem(title: "选择投递目标", action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)

        if activeHosts.isEmpty {
            let emptyItem = NSMenuItem(title: "未检测到运行中的 Agent 宿主", action: nil, keyEquivalent: "")
            emptyItem.isEnabled = false
            menu.addItem(emptyItem)
        } else {
            for host in activeHosts {
                let item = bridge.makeItem(
                    title: "\(host.displayName)（\(host.mode.displayName)）",
                    symbol: host.mode == .tuiFilePath ? "terminal" : "macwindow"
                ) {
                    deliverAction(aiConfig.defaultTier, host.bundleIdentifier)
                }
                if preferred?.bundleIdentifier.lowercased() == host.bundleIdentifier.lowercased() {
                    item.state = .on
                }
                menu.addItem(item)
            }
        }

        // 现场一键收录：若触发截图/预览前的最近前台 App 不在已启用宿主中，直接在选单里提供收录并立即发送
        if let recentApp = AgentHostTracker.shared.mostRecentExternalApp() {
            let recentKey = recentApp.bundleIdentifier.lowercased()
            let alreadyActive = activeHosts.contains { $0.bundleIdentifier.lowercased() == recentKey }
            if !alreadyActive {
                menu.addItem(.separator())
                let addParent = NSMenuItem(
                    title: "将「\(recentApp.displayName)」加入宿主并发送",
                    action: nil,
                    keyEquivalent: ""
                )
                addParent.image = TBIcon.symbolImage(named: "plus.circle", pointSize: 13, weight: .medium, hierarchical: false)
                let sub = NSMenu(title: "选择协议")
                sub.autoenablesItems = false
                sub.addItem(bridge.makeItem(title: "作为终端 / TUI（粘贴短路径）", symbol: "terminal") { [weak self] in
                    guard let self else { return }
                    self.registerCustomAgentHost(
                        bundleIdentifier: recentApp.bundleIdentifier,
                        displayName: recentApp.displayName,
                        mode: .tuiFilePath
                    )
                    deliverAction(self.settings.aiWorkflowConfig.defaultTier, recentApp.bundleIdentifier)
                })
                sub.addItem(bridge.makeItem(title: "作为桌面应用 / GUI（粘贴图片）", symbol: "macwindow") { [weak self] in
                    guard let self else { return }
                    self.registerCustomAgentHost(
                        bundleIdentifier: recentApp.bundleIdentifier,
                        displayName: recentApp.displayName,
                        mode: .guiImage
                    )
                    deliverAction(self.settings.aiWorkflowConfig.defaultTier, recentApp.bundleIdentifier)
                })
                addParent.submenu = sub
                menu.addItem(addParent)
            }
        }

        menu.addItem(.separator())

        for tier in AIImageQualityTier.allCases {
            let item = bridge.makeItem(
                title: "按「\(tier.displayName)」发送",
                symbol: tier == .standard ? "photo" : "arrow.down.right.and.arrow.up.left"
            ) {
                deliverAction(tier, nil)
            }
            if tier == aiConfig.defaultTier {
                item.state = .on
            }
            menu.addItem(item)
        }

        menu.addItem(.separator())
        menu.addItem(bridge.makeItem(title: "仅复制短路径（不切窗）", symbol: "doc.on.clipboard") {
            copyShortPathAction(aiConfig.defaultTier)
        })

        menu.addItem(bridge.makeItem(title: "AI 工作流设置…", symbol: "gearshape") {
            SettingsWindowController.shared.show(store: UserDefaultsSettingsStore())
        })

        let anchorPoint = NSPoint(x: 0, y: anchorView.bounds.minY - 4)
        _ = withExtendedLifetime(bridge) {
            menu.popUp(positioning: nil, at: anchorPoint, in: anchorView)
        }
    }

    /// 现场将指定 App 收录为已启用的 Agent 宿主并落盘，同时热刷新已打开的设置页
    private func registerCustomAgentHost(
        bundleIdentifier: String,
        displayName: String,
        mode: AgentDeliveryMode
    ) {
        let trimmedID = bundleIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedID.isEmpty else { return }
        let isBuiltIn = AgentHostRegistry.builtInRules.contains {
            $0.bundleIdentifier.caseInsensitiveCompare(trimmedID) == .orderedSame
        }
        let rule = AgentHostRule(
            bundleIdentifier: trimmedID,
            displayName: displayName,
            mode: mode,
            isEnabled: true,
            isBuiltIn: isBuiltIn
        )
        var config = settings.aiWorkflowConfig
        config.hostOverrides.removeAll {
            $0.bundleIdentifier.caseInsensitiveCompare(trimmedID) == .orderedSame
        }
        config.hostOverrides.append(rule)
        settings.aiWorkflowConfig = config.sanitized()
        UserDefaultsSettingsStore().save(settings)
        SettingsWindowController.shared.reloadAIWorkflowIfLoaded()
        Log.event(.app, "ai.host.quickRegister", [
            "bundle": trimmedID,
            "mode": mode.rawValue,
        ])
    }

    /// 统一录屏 → AI 分镜直推入口（按默认设置生成分镜，全部汇流至 `deliverImagesToAI`）
    func deliverRecordingToAI(
        fileURL: URL,
        trimRange: VideoTrimRange? = nil,
        tier: AIImageQualityTier? = nil,
        pinnedBundleID: String? = nil,
        copyShortPathOnly: Bool = false
    ) {
        let aiConfig = settings.aiWorkflowConfig
        let resolvedTier = tier ?? aiConfig.defaultTier
        let maxFrames = aiConfig.storyboardDefaultFrameCount
        let showClicks = aiConfig.storyboardShowClickMarker
        let includeTimeline = aiConfig.storyboardIncludeTimelineInTUI
        let postProcessor = deps.videoPostProcessor
        let events = deps.history.loadRecordingTelemetry(forFileURL: fileURL)?.events ?? []
        let targetPath = fileURL.standardizedFileURL.path
        let matchedRecord = HistoryStore.shared.records().first {
            $0.mediaFileURL?.standardizedFileURL.path == targetPath
        }
        let sourceApp = matchedRecord?.sourceApp
        let captureID = matchedRecord?.id

        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let effectiveRange: VideoTrimRange
                let describedInfo: RecordingResult?
                if let trimRange {
                    effectiveRange = trimRange
                    if let matchedRecord, matchedRecord.width > 0, matchedRecord.height > 0 {
                        describedInfo = nil
                    } else {
                        describedInfo = try? await postProcessor.describeVideo(url: fileURL)
                    }
                } else {
                    let info = try await postProcessor.describeVideo(url: fileURL)
                    effectiveRange = VideoTrimRange(start: 0, end: max(0.1, info.duration), totalDuration: max(0.1, info.duration))
                    describedInfo = info
                }
                let output = try await postProcessor.generateStoryboard(
                    sourceURL: fileURL,
                    range: effectiveRange,
                    maxFrames: maxFrames,
                    events: events,
                    precomputedDeltas: nil,
                    showClickMarkers: showClicks,
                    sourceApp: sourceApp,
                    tier: resolvedTier,
                    autoCrop: true,
                    includeDiagnosticHeader: true
                )
                let frameW: Int = {
                    if let describedInfo, describedInfo.pixelWidth > 0 { return describedInfo.pixelWidth }
                    if let matchedRecord, matchedRecord.width > 0 { return matchedRecord.width }
                    return output.image.width
                }()
                let frameH: Int = {
                    if let describedInfo, describedInfo.pixelHeight > 0 { return describedInfo.pixelHeight }
                    if let matchedRecord, matchedRecord.height > 0 { return matchedRecord.height }
                    return output.image.height
                }()
                let audit = Self.storyboardAuditOverrides(
                    sourceURL: fileURL,
                    frameWidth: frameW,
                    frameHeight: frameH,
                    frameCount: output.frames.count,
                    fallbackBytes: matchedRecord?.mediaFileSizeBytes,
                    isAutoCropped: output.appliedCropROI != nil
                )
                let targetHost = self.deps.agentDeliverer.preferredHost(
                    pinnedBundleID: pinnedBundleID,
                    settings: aiConfig
                )
                let supplementary = Self.recordingStoryboardSupplementaryText(
                    output: output,
                    range: effectiveRange,
                    events: events,
                    sourceApp: sourceApp,
                    captureID: captureID,
                    includeTimeline: includeTimeline,
                    isTUI: copyShortPathOnly || targetHost?.mode == .tuiFilePath
                )
                if copyShortPathOnly {
                    self.copyShortPathsForAI(
                        [output.image],
                        tier: resolvedTier,
                        prefix: "sb",
                        supplementaryText: supplementary,
                        autoSliceTallImages: false,
                        channel: .storyboard,
                        originalPixelSizeOverride: audit.pixelSize,
                        originalTokensOverride: audit.originalTokens,
                        originalBytesOverride: audit.originalBytes,
                        itemCountOverride: audit.itemCount,
                        mediaKind: audit.mediaKind,
                        detailNote: audit.detailNote
                    )
                } else {
                    self.deliverImagesToAI(
                        [output.image],
                        tier: resolvedTier,
                        prefix: "sb",
                        supplementaryText: supplementary,
                        pinnedBundleID: pinnedBundleID,
                        autoSliceTallImages: false,
                        channel: .storyboard,
                        originalPixelSizeOverride: audit.pixelSize,
                        originalTokensOverride: audit.originalTokens,
                        originalBytesOverride: audit.originalBytes,
                        itemCountOverride: audit.itemCount,
                        mediaKind: audit.mediaKind,
                        detailNote: audit.detailNote
                    )
                }
            } catch {
                Log.error(.export, "ai.videoQuickSend.fail", ["err": error.localizedDescription])
                CaptureToast.show(message: "生成录屏分镜失败：\(error.localizedDescription)", status: .warn)
            }
        }
    }

    /// 统一 GIF → AI 分镜直推入口（抽关键帧复用同一接触表渲染，汇流至 `deliverImagesToAI`）
    func deliverGIFToAI(
        fileURL: URL,
        tier: AIImageQualityTier? = nil,
        pinnedBundleID: String? = nil,
        copyShortPathOnly: Bool = false
    ) {
        let aiConfig = settings.aiWorkflowConfig
        let resolvedTier = tier ?? aiConfig.defaultTier
        let maxFrames = aiConfig.storyboardDefaultFrameCount
        let postProcessor = deps.videoPostProcessor
        let targetPath = fileURL.standardizedFileURL.path
        let matchedRecord = HistoryStore.shared.records().first {
            $0.mediaFileURL?.standardizedFileURL.path == targetPath
        }
        let sourceApp = matchedRecord?.sourceApp
        let headerSize: CGSize? = {
            if let matchedRecord, matchedRecord.width > 0, matchedRecord.height > 0 {
                return CGSize(width: matchedRecord.width, height: matchedRecord.height)
            }
            return Self.imagePixelSizeFromHeader(at: fileURL)
        }()

        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let output = try await postProcessor.generateGIFStoryboard(
                    sourceURL: fileURL,
                    maxFrames: maxFrames,
                    sourceApp: sourceApp,
                    tier: resolvedTier
                )
                let frameW = max(1, Int((headerSize?.width ?? CGFloat(output.image.width)).rounded()))
                let frameH = max(1, Int((headerSize?.height ?? CGFloat(output.image.height)).rounded()))
                let audit = Self.storyboardAuditOverrides(
                    sourceURL: fileURL,
                    frameWidth: frameW,
                    frameHeight: frameH,
                    frameCount: output.frames.count,
                    fallbackBytes: matchedRecord?.mediaFileSizeBytes
                )
                if copyShortPathOnly {
                    self.copyShortPathsForAI(
                        [output.image],
                        tier: resolvedTier,
                        prefix: "gif",
                        autoSliceTallImages: false,
                        channel: .storyboard,
                        originalPixelSizeOverride: audit.pixelSize,
                        originalTokensOverride: audit.originalTokens,
                        originalBytesOverride: audit.originalBytes,
                        itemCountOverride: audit.itemCount,
                        mediaKind: audit.mediaKind,
                        detailNote: audit.detailNote
                    )
                } else {
                    self.deliverImagesToAI(
                        [output.image],
                        tier: resolvedTier,
                        prefix: "gif",
                        pinnedBundleID: pinnedBundleID,
                        autoSliceTallImages: false,
                        channel: .storyboard,
                        originalPixelSizeOverride: audit.pixelSize,
                        originalTokensOverride: audit.originalTokens,
                        originalBytesOverride: audit.originalBytes,
                        itemCountOverride: audit.itemCount,
                        mediaKind: audit.mediaKind,
                        detailNote: audit.detailNote
                    )
                }
            } catch {
                Log.error(.export, "ai.gifQuickSend.fail", ["err": error.localizedDescription])
                CaptureToast.show(message: "生成 GIF 分镜失败：\(error.localizedDescription)", status: .warn)
            }
        }
    }

    /// 历史面板统一发给 AI（支持单选/多选截图、MP4 录屏、GIF 动图及混合批量，全部收口进 `deliverImagesToAI`）
    func deliverHistoryRecordsToAI(
        _ records: [HistoryRecord],
        tier: AIImageQualityTier? = nil,
        pinnedBundleID: String? = nil
    ) {
        guard !records.isEmpty else { return }
        if records.count == 1, let only = records.first, only.isMediaRecording {
            guard let url = only.mediaFileURL, FileManager.default.fileExists(atPath: url.path) else {
                CaptureToast.show(message: "原录制文件已移动或删除", status: .warn)
                return
            }
            if only.mediaKind == .gif {
                deliverGIFToAI(fileURL: url, tier: tier, pinnedBundleID: pinnedBundleID)
            } else {
                deliverRecordingToAI(fileURL: url, tier: tier, pinnedBundleID: pinnedBundleID)
            }
            return
        }

        let aiConfig = settings.aiWorkflowConfig
        let resolvedTier = tier ?? aiConfig.defaultTier
        let maxFrames = aiConfig.storyboardDefaultFrameCount
        let showClicks = aiConfig.storyboardShowClickMarker
        let postProcessor = deps.videoPostProcessor

        Task { @MainActor [weak self] in
            guard let self else { return }
            var images: [CGImage] = []
            var totalOriginalBytes = 0
            var hasAllOriginalBytes = true
            var totalOriginalTokens = 0
            var totalItemCount = 0
            var imageCount = 0
            var storyboardFrameCount = 0
            var hasMediaStoryboard = false
            var firstImageOriginalSize: CGSize?

            for record in records {
                switch record.mediaKind {
                case .image:
                    if let full = HistoryStore.shared.loadFullImage(for: record.id) {
                        images.append(full)
                        if firstImageOriginalSize == nil {
                            firstImageOriginalSize = CGSize(width: full.width, height: full.height)
                        }
                        totalOriginalTokens += AIExportPolicy.estimateTokens(width: full.width, height: full.height)
                        totalItemCount += 1
                        imageCount += 1
                        if let pngURL = HistoryStore.shared.imageFileURL(for: record.id),
                           let bytes = Self.fileSizeBytes(at: pngURL) {
                            totalOriginalBytes += bytes
                        } else {
                            hasAllOriginalBytes = false
                        }
                    }
                case .gif:
                    if let url = record.mediaFileURL, FileManager.default.fileExists(atPath: url.path),
                       let output = try? await postProcessor.generateGIFStoryboard(
                           sourceURL: url,
                           maxFrames: maxFrames,
                           sourceApp: record.sourceApp,
                           tier: resolvedTier
                       ) {
                        images.append(output.image)
                        hasMediaStoryboard = true
                        let headerSize = (record.width > 0 && record.height > 0)
                            ? CGSize(width: record.width, height: record.height)
                            : Self.imagePixelSizeFromHeader(at: url)
                        let frameW = max(1, Int((headerSize?.width ?? CGFloat(output.image.width)).rounded()))
                        let frameH = max(1, Int((headerSize?.height ?? CGFloat(output.image.height)).rounded()))
                        let audit = Self.storyboardAuditOverrides(
                            sourceURL: url,
                            frameWidth: frameW,
                            frameHeight: frameH,
                            frameCount: output.frames.count,
                            fallbackBytes: record.mediaFileSizeBytes
                        )
                        if firstImageOriginalSize == nil {
                            firstImageOriginalSize = audit.pixelSize
                        }
                        totalOriginalTokens += audit.originalTokens
                        totalItemCount += audit.itemCount
                        storyboardFrameCount += audit.itemCount
                        if let bytes = audit.originalBytes {
                            totalOriginalBytes += bytes
                        } else {
                            hasAllOriginalBytes = false
                        }
                    }
                case .video:
                    if let url = record.mediaFileURL, FileManager.default.fileExists(atPath: url.path),
                       let info = try? await postProcessor.describeVideo(url: url) {
                        let duration = max(0.1, info.duration)
                        let events = self.deps.history.loadRecordingTelemetry(forFileURL: url)?.events ?? []
                        if let output = try? await postProcessor.generateStoryboard(
                            sourceURL: url,
                            range: VideoTrimRange(start: 0, end: duration, totalDuration: duration),
                            maxFrames: maxFrames,
                            events: events,
                            precomputedDeltas: nil,
                            showClickMarkers: showClicks,
                            sourceApp: record.sourceApp,
                            tier: resolvedTier
                        ) {
                            images.append(output.image)
                            hasMediaStoryboard = true
                            let frameW = info.pixelWidth > 0 ? info.pixelWidth : (record.width > 0 ? record.width : output.image.width)
                            let frameH = info.pixelHeight > 0 ? info.pixelHeight : (record.height > 0 ? record.height : output.image.height)
                            let audit = Self.storyboardAuditOverrides(
                                sourceURL: url,
                                frameWidth: frameW,
                                frameHeight: frameH,
                                frameCount: output.frames.count,
                                fallbackBytes: record.mediaFileSizeBytes
                            )
                            if firstImageOriginalSize == nil {
                                firstImageOriginalSize = audit.pixelSize
                            }
                            totalOriginalTokens += audit.originalTokens
                            totalItemCount += audit.itemCount
                            storyboardFrameCount += audit.itemCount
                            if let bytes = audit.originalBytes {
                                totalOriginalBytes += bytes
                            } else {
                                hasAllOriginalBytes = false
                            }
                        }
                    }
                }
            }
            guard !images.isEmpty else {
                CaptureToast.show(message: "无法读取选中记录（文件可能已移动或删除）", status: .warn)
                return
            }
            let originalBytesOverride: Int? = (hasAllOriginalBytes && totalOriginalBytes > 0) ? totalOriginalBytes : nil
            let channel: AISavingsChannel = hasMediaStoryboard ? .storyboard : .direct
            let mediaKind: AISavingsMediaKind = hasMediaStoryboard ? .recording : .image
            let detailNote: String? = hasMediaStoryboard
                ? (imageCount > 0 ? "\(imageCount) 图 · \(storyboardFrameCount) 帧分镜" : "\(storyboardFrameCount) 帧分镜")
                : nil
            self.deliverImagesToAI(
                images,
                tier: resolvedTier,
                pinnedBundleID: pinnedBundleID,
                channel: channel,
                originalPixelSizeOverride: firstImageOriginalSize,
                originalTokensOverride: totalOriginalTokens,
                originalBytesOverride: originalBytesOverride,
                itemCountOverride: hasMediaStoryboard ? totalItemCount : nil,
                mediaKind: mediaKind,
                detailNote: detailNote
            )
        }
    }

    /// 核心 AI 投递入口：后台按预算瘦身（超长竖图可自动切片）→ 按目标宿主 GUI/TUI 双协议投递 → 清晰 Toast 反馈
    func deliverImagesToAI(
        _ images: [CGImage],
        tier: AIImageQualityTier? = nil,
        prefix: String = "s",
        supplementaryText: String? = nil,
        pinnedBundleID: String? = nil,
        autoSliceTallImages: Bool = true,
        channel: AISavingsChannel = .direct,
        originalPixelSizeOverride: CGSize? = nil,
        originalTokensOverride: Int? = nil,
        originalBytesOverride: Int? = nil,
        itemCountOverride: Int? = nil,
        expectHistoryPNGMatch: Bool = false,
        mediaKind: AISavingsMediaKind? = nil,
        detailNote: String? = nil
    ) {
        guard !images.isEmpty else { return }
        let aiConfig = settings.aiWorkflowConfig
        let resolvedTier = tier ?? aiConfig.defaultTier
        let optimizer = deps.aiOptimizer
        let deliverer = deps.agentDeliverer
        let initiatedAt = Date()

        Task { @MainActor in
            let artifacts: [AIOptimizedImageArtifact]
            do {
                artifacts = try await Task.detached(priority: .userInitiated) {
                    try images.flatMap { image in
                        try optimizer.optimizeForDelivery(
                            image,
                            tier: resolvedTier,
                            prefix: prefix,
                            allowTallSlicing: autoSliceTallImages
                        )
                    }
                }.value
            } catch {
                Log.error(.export, "ai.optimize.fail", ["err": error.localizedDescription])
                CaptureToast.show(message: "AI 图片瘦身失败：\(error.localizedDescription)", status: .warn)
                return
            }

            let outcome = await deliverer.deliver(
                artifacts: artifacts,
                supplementaryText: supplementaryText,
                pinnedBundleID: pinnedBundleID,
                settings: aiConfig
            )
            let originalTokens = Self.resolvedOriginalTokens(
                images: images,
                override: originalTokensOverride
            )
            let targetHostName = outcome.targetHostName
                ?? (outcome.status == .fallbackCopiedOnly ? "剪贴板" : "Agent")
            if outcome.status != .activatedPasteUnconfirmed {
                Self.recordAISavingsAudit(
                    images: images,
                    artifacts: artifacts,
                    tier: resolvedTier,
                    channel: channel,
                    targetHostName: targetHostName,
                    targetBundleID: outcome.targetBundleID,
                    optimizedBytes: outcome.byteCount,
                    optimizedTokens: outcome.estimatedTokens,
                    originalPixelSizeOverride: originalPixelSizeOverride,
                    originalTokens: originalTokens,
                    originalBytesOverride: originalBytesOverride,
                    itemCountOverride: itemCountOverride,
                    expectHistoryPNGMatch: expectHistoryPNGMatch,
                    initiatedAt: initiatedAt,
                    mediaKind: mediaKind,
                    detailNote: detailNote
                )
            }

            let kbText = Self.formatAIByteCount(outcome.byteCount)
            let countPrefix: String
            if images.count == 1 && artifacts.count > 1 {
                countPrefix = "自动切 \(artifacts.count) 段 · "
            } else if artifacts.count > 1 {
                countPrefix = "\(artifacts.count) 张 · "
            } else {
                countPrefix = ""
            }
            switch outcome.status {
            case .pastedToHost:
                let host = outcome.targetHostName ?? "Agent"
                let message = AISavingsFormatter.formatDeliveryToast(
                    hostName: host,
                    countPrefix: countPrefix,
                    optimizedBytes: outcome.byteCount,
                    originalTokens: originalTokens,
                    optimizedTokens: outcome.estimatedTokens
                )
                CaptureToast.show(message: message, status: .ok)
            case .activatedPasteUnconfirmed:
                let host = outcome.targetHostName ?? "Agent"
                let kindLabel = outcome.targetMode == .tuiFilePath ? "路径" : "图片"
                CaptureToast.show(
                    message: "已切回 \(host)，当前页未定位到输入框 · \(kindLabel)已放剪贴板，点输入框按 ⌘V",
                    status: .warn
                )
            case .copiedAndActivated:
                let host = outcome.targetHostName ?? "Agent"
                let kindLabel = outcome.targetMode == .tuiFilePath ? "路径" : "图片"
                CaptureToast.show(
                    message: "已复制\(kindLabel)并切回 \(host)，按 ⌘V 粘贴（开启辅助功能可自动粘贴）",
                    status: .ok
                )
            case .fallbackCopiedOnly:
                CaptureToast.show(
                    message: "未检测到 Agent 窗口，已按 AI 标准压图复制（\(countPrefix)\(kbText)）",
                    status: .ok
                )
            }
        }
    }

    /// 仅瘦身落盘并复制短路径到剪贴板（不切窗、不模拟粘贴；超长竖图可自动切片）
    func copyShortPathsForAI(
        _ images: [CGImage],
        tier: AIImageQualityTier? = nil,
        prefix: String = "s",
        supplementaryText: String? = nil,
        autoSliceTallImages: Bool = true,
        channel: AISavingsChannel = .direct,
        originalPixelSizeOverride: CGSize? = nil,
        originalTokensOverride: Int? = nil,
        originalBytesOverride: Int? = nil,
        itemCountOverride: Int? = nil,
        expectHistoryPNGMatch: Bool = false,
        mediaKind: AISavingsMediaKind? = nil,
        detailNote: String? = nil
    ) {
        guard !images.isEmpty else { return }
        let aiConfig = settings.aiWorkflowConfig
        let resolvedTier = tier ?? aiConfig.defaultTier
        let optimizer = deps.aiOptimizer
        let initiatedAt = Date()

        Task { @MainActor in
            do {
                let artifacts = try await Task.detached(priority: .userInitiated) {
                    try images.flatMap { image in
                        try optimizer.optimizeForDelivery(
                            image,
                            tier: resolvedTier,
                            prefix: prefix,
                            allowTallSlicing: autoSliceTallImages
                        )
                    }
                }.value
                var payload = aiConfig.tuiPathTemplate.format(paths: artifacts.map(\.fileURL.path))
                if let trimmed = supplementaryText?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !trimmed.isEmpty {
                    payload += "\n\(trimmed)\n"
                }
                _ = ClipboardWriter.writeText(payload)
                let totalBytes = artifacts.reduce(0) { $0 + $1.byteCount }
                let totalOptimizedTokens = artifacts.reduce(0) { $0 + $1.estimatedTokens }
                let originalTokens = Self.resolvedOriginalTokens(
                    images: images,
                    override: originalTokensOverride
                )
                Self.recordAISavingsAudit(
                    images: images,
                    artifacts: artifacts,
                    tier: resolvedTier,
                    channel: channel,
                    targetHostName: "短路径复制",
                    targetBundleID: nil,
                    optimizedBytes: totalBytes,
                    optimizedTokens: totalOptimizedTokens,
                    originalPixelSizeOverride: originalPixelSizeOverride,
                    originalTokens: originalTokens,
                    originalBytesOverride: originalBytesOverride,
                    itemCountOverride: itemCountOverride,
                    expectHistoryPNGMatch: expectHistoryPNGMatch,
                    initiatedAt: initiatedAt,
                    mediaKind: mediaKind,
                    detailNote: detailNote
                )
                let shortPath = artifacts.first?.fileURL.path ?? ""
                let kbText = Self.formatAIByteCount(totalBytes)
                let message: String
                if images.count == 1 && artifacts.count > 1 {
                    message = "已复制 \(artifacts.count) 段短路径（\(kbText)）"
                } else {
                    let suffix = artifacts.count > 1 ? "等 \(artifacts.count) 条路径" : shortPath
                    message = "已复制短路径 \(suffix)（\(kbText)）"
                }
                CaptureToast.show(message: message, status: .ok)
            } catch {
                Log.error(.export, "ai.copyPath.fail", ["err": error.localizedDescription])
                CaptureToast.show(message: "生成短路径失败：\(error.localizedDescription)", status: .warn)
            }
        }
    }

    private static func resolvedOriginalTokens(images: [CGImage], override: Int?) -> Int {
        override ?? images.reduce(0) {
            $0 + AIExportPolicy.estimateTokens(width: $1.width, height: $1.height)
        }
    }

    private static func recordAISavingsAudit(
        images: [CGImage],
        artifacts: [AIOptimizedImageArtifact],
        tier: AIImageQualityTier,
        channel: AISavingsChannel,
        targetHostName: String,
        targetBundleID: String?,
        optimizedBytes: Int,
        optimizedTokens: Int,
        originalPixelSizeOverride: CGSize?,
        originalTokens: Int,
        originalBytesOverride: Int?,
        itemCountOverride: Int?,
        expectHistoryPNGMatch: Bool,
        initiatedAt: Date,
        mediaKind: AISavingsMediaKind? = nil,
        detailNote: String? = nil
    ) {
        let originalWidth = originalPixelSizeOverride.map { max(1, Int($0.width.rounded())) }
            ?? (images.first?.width ?? 1)
        let originalHeight = originalPixelSizeOverride.map { max(1, Int($0.height.rounded())) }
            ?? (images.first?.height ?? 1)
        let optimizedWidth = artifacts.first?.pixelWidth ?? originalWidth
        let optimizedHeight = artifacts.count > 1
            ? artifacts.reduce(0) { $0 + $1.pixelHeight }
            : (artifacts.first?.pixelHeight ?? originalHeight)
        let effectiveItemCount = itemCountOverride ?? max(1, artifacts.count)
        let resolvedMediaKind = mediaKind ?? (channel == .storyboard ? .recording : .image)
        let trimmedNote = detailNote?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedDetailNote: String? = {
            if let trimmedNote, !trimmedNote.isEmpty {
                return trimmedNote
            }
            if resolvedMediaKind == .recording && channel == .storyboard {
                return "\(effectiveItemCount) 帧分镜"
            }
            return nil
        }()
        let resolvedOriginalBytes = originalBytesOverride ?? (
            (expectHistoryPNGMatch && images.count == 1)
                ? recentHistoryPNGBytes(matching: images[0], createdAfter: initiatedAt.addingTimeInterval(-2.0))
                : nil
        )
        let record = AISavingsRecord(
            channel: channel,
            targetHostName: targetHostName,
            targetBundleID: targetBundleID,
            tier: tier,
            originalWidth: originalWidth,
            originalHeight: originalHeight,
            optimizedWidth: optimizedWidth,
            optimizedHeight: optimizedHeight,
            originalBytes: resolvedOriginalBytes,
            optimizedBytes: optimizedBytes,
            originalTokens: originalTokens,
            optimizedTokens: optimizedTokens,
            itemCount: effectiveItemCount,
            mediaKind: resolvedMediaKind,
            detailNote: resolvedDetailNote
        )
        AISavingsAuditStore.shared.recordAndBackfillOriginalBytesIfNeeded(
            record,
            sourceImageForFallback: (resolvedOriginalBytes == nil && !expectHistoryPNGMatch && images.count == 1) ? images.first : nil,
            expectHistoryPNGMatch: expectHistoryPNGMatch && resolvedOriginalBytes == nil && images.count == 1
        )
    }

    private func recordingStoryboardSupplementaryText(
        output: StoryboardOutput,
        fileURL: URL,
        range: VideoTrimRange,
        includeTimeline: Bool,
        isTUI: Bool
    ) -> String? {
        guard includeTimeline || isTUI else { return nil }
        let events = deps.history.loadRecordingTelemetry(forFileURL: fileURL)?.events ?? []
        let targetPath = fileURL.standardizedFileURL.path
        let matchedRecord = HistoryStore.shared.records().first {
            $0.mediaFileURL?.standardizedFileURL.path == targetPath
        }
        return Self.recordingStoryboardSupplementaryText(
            output: output,
            range: range,
            events: events,
            sourceApp: matchedRecord?.sourceApp,
            captureID: matchedRecord?.id,
            includeTimeline: includeTimeline,
            isTUI: isTUI
        )
    }

    private static func recordingStoryboardSupplementaryText(
        output: StoryboardOutput,
        range: VideoTrimRange,
        events: [RecordingTelemetryEvent],
        sourceApp: String?,
        captureID: String?,
        includeTimeline: Bool,
        isTUI: Bool
    ) -> String? {
        guard includeTimeline || isTUI else { return nil }
        guard let diagnostics = output.diagnostics else {
            return output.timelineSummary
        }
        let motionSummary = RecordingMotionAnalyzer.renderSummaryText(
            diagnostics: diagnostics,
            range: range,
            events: events,
            sourceApp: sourceApp,
            captureID: captureID,
            includeFrameTable: false
        )
        return output.timelineSummary + "\n\n" + motionSummary
    }

    private static func storyboardAuditOverrides(
        sourceURL: URL,
        frameWidth: Int,
        frameHeight: Int,
        frameCount: Int,
        fallbackBytes: Int64? = nil,
        isAutoCropped: Bool = false
    ) -> (
        pixelSize: CGSize,
        originalTokens: Int,
        originalBytes: Int?,
        itemCount: Int,
        mediaKind: AISavingsMediaKind,
        detailNote: String
    ) {
        let safeW = max(1, frameWidth)
        let safeH = max(1, frameHeight)
        let safeCount = max(1, frameCount)
        let originalTokens = safeCount * AIExportPolicy.estimateTokens(width: safeW, height: safeH)
        let diskBytes = fileSizeBytes(at: sourceURL) ?? fallbackBytes.flatMap { $0 > 0 ? Int($0) : nil }
        let detailNote = isAutoCropped ? "\(safeCount) 帧分镜 · 局部放大" : "\(safeCount) 帧分镜"
        return (
            pixelSize: CGSize(width: safeW, height: safeH),
            originalTokens: originalTokens,
            originalBytes: diskBytes,
            itemCount: safeCount,
            mediaKind: .recording,
            detailNote: detailNote
        )
    }

    private static func recentHistoryPNGBytes(
        matching image: CGImage,
        createdAfter earliestDate: Date? = nil
    ) -> Int? {
        let cutoff = earliestDate ?? Date().addingTimeInterval(-600)
        for record in HistoryStore.shared.records().prefix(5) {
            guard record.mediaKind == .image,
                  record.width == image.width,
                  record.height == image.height,
                  record.createdAt >= cutoff,
                  let url = HistoryStore.shared.imageFileURL(for: record.id),
                  let bytes = fileSizeBytes(at: url) else {
                continue
            }
            return bytes
        }
        return nil
    }

    private static func fileSizeBytes(at url: URL) -> Int? {
        guard let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize, size > 0 else {
            return nil
        }
        return size
    }

    private static func imagePixelSizeFromHeader(at url: URL) -> CGSize? {
        let sourceOptions: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let source = CGImageSourceCreateWithURL(url as CFURL, sourceOptions as CFDictionary),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = props[kCGImagePropertyPixelWidth] as? NSNumber,
              let height = props[kCGImagePropertyPixelHeight] as? NSNumber,
              width.intValue > 0,
              height.intValue > 0 else {
            return nil
        }
        return CGSize(width: width.intValue, height: height.intValue)
    }

    private static func formatAIByteCount(_ bytes: Int) -> String {
        if bytes >= 1_048_576 {
            return String(format: "%.1f MB", Double(bytes) / 1_048_576.0)
        }
        return "\(max(1, Int((Double(bytes) / 1024.0).rounded()))) KB"
    }

    // MARK: - 本地只读 MCP 人类在环桥接（F3）

    /// 按 `settings.aiWorkflowConfig.mcpEnabled` 同步启停 `0600` 本地 Unix Socket 桥接
    func syncMCPBridgeServerState() {
        MCPSymlinkManager.healSymlinkIfPresentOnLaunch()
        if settings.aiWorkflowConfig.mcpEnabled {
            MCPBridgeServer.shared.start { [weak self] request in
                guard let self else {
                    return MCPCaptureIPCResponse(
                        requestID: request.requestID,
                        status: "error",
                        errorMessage: "Snapcut coordinator unavailable"
                    )
                }
                return await self.handleMCPCaptureRequest(request)
            }
        } else {
            MCPBridgeServer.shared.stop()
        }
    }

    /// 处理来自 `snapcut-mcp` 的 `request_user_capture`：强制弹出人工选区遮罩，绝不静默偷截
    private func handleMCPCaptureRequest(_ request: MCPCaptureIPCRequest) async -> MCPCaptureIPCResponse {
        guard settings.aiWorkflowConfig.mcpEnabled else {
            return MCPCaptureIPCResponse(
                requestID: request.requestID,
                status: "error",
                errorMessage: "Local MCP bridge is disabled in Settings"
            )
        }
        guard state == .idle, !isRecordingActive, !isRecordingExporting else {
            return MCPCaptureIPCResponse(
                requestID: request.requestID,
                status: "busy",
                errorMessage: "Snapcut is currently busy with another capture session"
            )
        }
        guard ensureCaptureReadiness() else {
            return MCPCaptureIPCResponse(
                requestID: request.requestID,
                status: "error",
                errorMessage: "Screen capture permission is not granted"
            )
        }

        let timeoutSec = MCPProtocol.clampTimeoutSeconds(request.timeoutSeconds)
        let hintText = request.hint?.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveHint = (hintText?.isEmpty == false) ? hintText! : "请框选要提供给 AI 的区域"
        let beforeIDs = Set(HistoryStore.shared.records().map(\.id))

        if HistorySpotlightPanel.shared.isVisible {
            HistorySpotlightPanel.shared.dismissWithoutRestoringFocus()
        }
        if TrayPopoverController.shared.isPresentedOrClosing {
            TrayPopoverController.shared.dismiss(animated: false, reason: "mcpCapture")
        }

        if overlayController == nil {
            overlayController = OverlayController()
        }

        if request.mode == "recording" {
            state = .overlay
            overlayController?.begin(
                recordingFormat: .mp4,
                mcpHint: effectiveHint
            ) { [weak self] _ in
                self?.state = .idle
            }

            let deadline = Date().addingTimeInterval(TimeInterval(timeoutSec))
            while Date() < deadline {
                if let created = HistoryStore.shared.records().first(where: {
                    $0.mediaKind == .video && !beforeIDs.contains($0.id)
                }) {
                    return MCPCaptureIPCResponse(
                        requestID: request.requestID,
                        status: "ok",
                        captureID: created.id
                    )
                }
                if state == .idle && !isRecordingActive && !isRecordingExporting {
                    try? await Task.sleep(for: .milliseconds(250))
                    if let created = HistoryStore.shared.records().first(where: {
                        $0.mediaKind == .video && !beforeIDs.contains($0.id)
                    }) {
                        return MCPCaptureIPCResponse(
                            requestID: request.requestID,
                            status: "ok",
                            captureID: created.id
                        )
                    }
                    return MCPCaptureIPCResponse(
                        requestID: request.requestID,
                        status: "cancelled"
                    )
                }
                try? await Task.sleep(for: .milliseconds(100))
            }
            overlayController?.cancelRecordingSession()
            return MCPCaptureIPCResponse(
                requestID: request.requestID,
                status: "cancelled",
                errorMessage: "Timed out waiting for user recording"
            )
        }

        state = .overlay
        let captureSucceeded: Bool = await withCheckedContinuation { continuation in
            var resumed = false
            let finishOnce: @MainActor (Bool) -> Void = { ok in
                guard !resumed else { return }
                resumed = true
                continuation.resume(returning: ok)
            }

            let timeoutTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(timeoutSec))
                guard !Task.isCancelled, !resumed else { return }
                self?.overlayController?.perform(action: .cancel)
                finishOnce(false)
            }

            overlayController?.begin(mcpHint: effectiveHint) { [weak self] result in
                timeoutTask.cancel()
                guard let self else {
                    finishOnce(false)
                    return
                }
                let ok: Bool
                switch result {
                case .copy, .save:
                    ok = true
                case .cancelled:
                    ok = false
                }
                self.handleCapturedImageExport(result, isFullScreen: false)
                finishOnce(ok)
            }
        }

        guard captureSucceeded else {
            return MCPCaptureIPCResponse(
                requestID: request.requestID,
                status: "cancelled"
            )
        }

        let waitDeadline = Date().addingTimeInterval(2.0)
        while Date() < waitDeadline {
            if let created = HistoryStore.shared.records().first(where: { !beforeIDs.contains($0.id) }) {
                let pngURL = HistoryStore.shared.imageFileURL(for: created.id)
                if pngURL != nil {
                    return MCPCaptureIPCResponse(
                        requestID: request.requestID,
                        status: "ok",
                        captureID: created.id
                    )
                }
            }
            try? await Task.sleep(for: .milliseconds(50))
        }

        if let latest = HistoryStore.shared.records().first(where: { !beforeIDs.contains($0.id) }) {
            return MCPCaptureIPCResponse(
                requestID: request.requestID,
                status: "ok",
                captureID: latest.id
            )
        }
        return MCPCaptureIPCResponse(
            requestID: request.requestID,
            status: "error",
            errorMessage: "Capture completed but history entry was not written"
        )
    }

    private func makeTextClipboardCallbacks() -> HistorySpotlightPanel.TextCallbacks {
        HistorySpotlightPanel.TextCallbacks(
            loadRecords: {
                TextClipboardStore.shared.records()
            },
            onSearch: { criteria in
                TextClipboardStore.shared.search(criteria: criteria)
            },
            appFacetsProvider: {
                TextClipboardStore.shared.appFacets(limit: 5)
            },
            onCopyText: { [weak self] record, directPaste in
                guard let self else { return }
                guard TextClipboardStore.shared.copyToPasteboard(id: record.id) != nil else {
                    CaptureToast.show(message: "无法复制文本", status: .warn)
                    return
                }
                if directPaste && AXIsProcessTrusted() {
                    let showNotify = self.settings.showCopyNotification
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.09) {
                        MainActor.assumeIsolated {
                            let ok = ClipboardWriter.simulateCommandVPasteIfTrusted()
                            if showNotify {
                                CaptureToast.show(message: ok ? "已粘贴文本" : "已复制文本")
                            }
                        }
                    }
                } else if self.settings.showCopyNotification {
                    CaptureToast.show(message: "已复制文本")
                }
            },
            onToggleStar: { record in
                TextClipboardStore.shared.toggleStar(id: record.id)
            },
            onDeleteRecord: { record in
                TextClipboardStore.shared.delete(id: record.id)
            },
            onClearHistory: { [weak self] includeStarred in
                self?.clearTextClipboardHistory(includeStarred: includeStarred) ?? 0
            },
            onOpenURL: { url in
                _ = NSWorkspace.shared.open(url)
            },
            isTextHistoryEnabled: { [weak self] in
                self?.settings.textClipboardEnabled ?? true
            },
            prefersDirectPaste: { [weak self] in
                self?.settings.textClipboardDirectPaste ?? false
            },
            canDirectPaste: {
                AXIsProcessTrusted()
            },
            onCopyFormattedText: { [weak self] text, toastMessage in
                guard let self else { return }
                if ClipboardWriter.writeText(text) {
                    if self.settings.showCopyNotification {
                        CaptureToast.show(message: toastMessage)
                    }
                } else {
                    CaptureToast.show(message: "复制失败", status: .warn)
                }
            }
        )
    }

    // MARK: - 视觉记忆历史 & 文本剪贴板历史手动清理 / 自动清理（设置页与浮窗共用口径）

    /// 历史库快照计数（设置页「手动清理历史」副标题用）
    func historyStats() -> (total: Int, starred: Int) {
        let records = HistoryStore.shared.records()
        let starred = records.reduce(0) { $0 + ($1.isStarred ? 1 : 0) }
        return (records.count, starred)
    }

    /// 手动批量清理历史，返回实际移除条数（UI 用它弹精确提示）
    @discardableResult
    func clearHistory(includeStarred: Bool) -> Int {
        let removed = HistoryStore.shared.clearAll(includeStarred: includeStarred)
        Log.event(.history, "history.clear.manual", [
            "includeStarred": "\(includeStarred)",
            "removed": "\(removed)",
        ])
        return removed
    }

    /// 手动批量清理文本剪贴板历史，返回实际移除条数并刷新可见面板
    @discardableResult
    func clearTextClipboardHistory(includeStarred: Bool) -> Int {
        let removed = TextClipboardStore.shared.clearAll(includeStarred: includeStarred)
        HistorySpotlightPanel.shared.reloadIfVisible()
        Log.event(.clipboard, "text_clipboard.clear.manual", [
            "includeStarred": "\(includeStarred)",
            "removed": "\(removed)",
        ])
        return removed
    }

    /// 把设置里的自动清理档位同步到存储层，并立即尝试清理一次
    @discardableResult
    func applyHistoryAutoCleanSettings() -> Int {
        HistoryStore.shared.autoCleanDays = settings.historyAutoCleanDays.rawValue
        let removed = HistoryStore.shared.pruneExpiredIfNeeded()
        let textRemoved = TextClipboardStore.shared.pruneExpired(
            maxAgeDays: settings.textClipboardAutoCleanDays.days
        )
        Log.event(.history, "history.auto_clean.applied", [
            "days": "\(settings.historyAutoCleanDays.rawValue)",
            "removed": "\(removed)",
            "textDays": "\(settings.textClipboardAutoCleanDays.days)",
            "textRemoved": "\(textRemoved)",
        ])
        return removed
    }

    /// 全局隐藏/恢复全部贴图（Boss Key ⌥⌘P / 托盘入口共用）
    func toggleAllPinsVisibility() {
        guard PinWindowController.hasLivePins else {
            Log.event(.pin, "pin.bossKey.noop")
            return
        }
        let hidden = PinWindowController.toggleAllVisibility()
        CaptureToast.show(message: hidden ? "已隐藏全部贴图（再按 ⌥⌘P 唤回）" : "已恢复全部贴图")
    }

    // MARK: - 外部剪贴板图片智能感知（微信/飞书复制图片的轻提示入口）

    /// 启动外部剪贴板监听：只监听粘贴板计数变化，命中「图片 + 文字/二维码」才提示，
    /// 截图/编辑进行中（state != idle）直接跳过，绝不打断手上的活
    private func startClipboardImageWatcher() {
        let watcher = ClipboardImageWatcher.shared
        watcher.isBusyProvider = { [weak self] in (self?.state ?? .idle) != .idle }
        watcher.onDetected = { [weak self] detected in
            self?.handleClipboardImageDetected(detected)
        }
        watcher.onExternalTextCopied = { text, pasteboardTypes, sourceAppName, sourceBundleID in
            _ = TextClipboardStore.shared.record(
                text: text,
                sourceApp: sourceAppName,
                sourceBundleID: sourceBundleID,
                origin: .systemCopy,
                pasteboardTypes: pasteboardTypes
            )
        }
        watcher.configure(
            imagePromptEnabled: settings.smartClipboardImagePrompt,
            textHistoryEnabled: settings.textClipboardEnabled
        )
        Log.event(.clipboard, "clipboard.watch.start", [
            "enabled": "\(settings.smartClipboardImagePrompt)",
            "textEnabled": "\(settings.textClipboardEnabled)",
        ])
    }

    /// 检测到外部剪贴板图片：右下角轻提示（贴图划词 / 提取文字两个入口）
    private func handleClipboardImageDetected(_ detected: ClipboardDetectedImage) {
        guard state == .idle else {
            Log.event(.clipboard, "clipboard.detected.ignored", ["state": state.rawValue])
            return
        }
        Log.event(.clipboard, "clipboard.detected", [
            "hasText": "\(detected.hasText)",
            "hasQR": "\(detected.hasQR)",
            "chars": "\(detected.charCount)",
            "pxW": "\(detected.image.width)",
            "pxH": "\(detected.image.height)",
        ])
        CaptureToast.showClipboardImageDetected(
            thumbnail: detected.image,
            pixelSize: CGSize(width: detected.image.width, height: detected.image.height),
            hasText: detected.hasText,
            hasQR: detected.hasQR,
            charCount: detected.charCount,
            onPinLiveText: { [weak self] in
                self?.pinDetectedClipboardImage(detected)
            },
            onExtractOCR: { [weak self] in
                self?.openStructuredOCR(for: detected.image)
            }
        )
    }

    /// 托盘 / 兜底菜单入口：把剪贴板图片贴到屏幕上并立刻进入实况文本划词态
    func pinClipboardImageWithLiveText() {
        guard let image = ClipboardImageReader.readImage() else {
            CaptureToast.show(message: "剪贴板中无可用图片", status: .warn)
            return
        }
        guard let screen = clipboardTargetScreen() else { return }
        let rect = centeredPinRect(for: image, on: screen)
        PinWindowController.pin(
            image,
            atGlobalRect: rect,
            on: screen,
            initialLiveTextAnalysis: nil,
            activateLiveTextImmediately: true
        )
        Log.event(.clipboard, "clipboard.pin", [
            "src": "clipboard",
            "pxW": "\(image.width)",
            "pxH": "\(image.height)",
        ])
    }

    /// 轻提示「贴图划词」：直接透传已经分析好的实况文本结果，避免二次跑 Vision
    private func pinDetectedClipboardImage(_ detected: ClipboardDetectedImage) {
        guard let screen = clipboardTargetScreen() else { return }
        let rect = centeredPinRect(for: detected.image, on: screen)
        PinWindowController.pin(
            detected.image,
            atGlobalRect: rect,
            on: screen,
            initialLiveTextAnalysis: detected.analysis,
            activateLiveTextImmediately: true
        )
        Log.event(.clipboard, "clipboard.pin.detected", [
            "hasText": "\(detected.hasText)",
            "chars": "\(detected.charCount)",
        ])
    }

    /// 托盘 / 兜底菜单入口：直接对剪贴板图片做结构化 OCR（识别结果浮层）
    func ocrClipboardImage() {
        guard let image = ClipboardImageReader.readImage() else {
            CaptureToast.show(message: "剪贴板中无可用图片", status: .warn)
            return
        }
        openStructuredOCR(for: image)
    }

    /// 结构化 OCR 统一出口（克隆贴图取字面板同款浮层语义）
    private func openStructuredOCR(for image: CGImage) {
        guard let screen = clipboardTargetScreen() else { return }
        let visible = screen.visibleFrame
        let anchorRect = CGRect(
            x: (visible.midX - 160).rounded(),
            y: (visible.midY - 120).rounded(),
            width: 320,
            height: 240
        )
        Log.event(.ocr, "ocr.start", [
            "pxW": "\(image.width)",
            "pxH": "\(image.height)",
            "src": "clipboard",
        ])
        Task { @MainActor in
            do {
                let result = try await deps.textRecognizer.recognizeStructured(image)
                NSApp.activate()
                OCRResultPanel.present(
                    result: result,
                    nearGlobalRect: anchorRect,
                    on: screen,
                    avoidRect: nil
                )
            } catch {
                Log.error(.ocr, "ocr.fail", ["src": "clipboard", "err": error.localizedDescription])
                CaptureToast.show(message: "文字识别失败：\(error.localizedDescription)", status: .warn)
            }
        }
    }

    /// 光标所在屏（兜底主屏 / 首屏）——与视觉记忆面板贴图同一判据
    private func clipboardTargetScreen() -> NSScreen? {
        DisplayRegistry.screenAtMouse()
    }

    /// 屏幕可见区居中、按给定比例上限缩放后的初始贴图矩形（像素 → 逻辑点）
    private func centeredPinRect(for image: CGImage, on screen: NSScreen, maxRatio: CGFloat = 0.75) -> CGRect {
        let visible = screen.visibleFrame
        let backing = max(1, screen.backingScaleFactor)
        let logicalW = max(1, CGFloat(image.width) / backing)
        let logicalH = max(1, CGFloat(image.height) / backing)
        let fit = min(1.0, min((visible.width * maxRatio) / logicalW, (visible.height * maxRatio) / logicalH))
        let w = max(1, (logicalW * fit).rounded())
        let h = max(1, (logicalH * fit).rounded())
        return CGRect(
            x: (visible.midX - w / 2).rounded(),
            y: (visible.midY - h / 2).rounded(),
            width: w,
            height: h
        )
    }

    func showCopyToast(
        image: CGImage,
        snapshot: EditableExportSnapshot?,
        message: String = "已复制到剪贴板"
    ) {
        guard settings.showCopyNotification else { return }
        CaptureToast.show(image: image, message: message, onClick: { [weak self] in
            if let snapshot, !snapshot.annotations.isEmpty {
                self?.reopenEditor(
                    image: snapshot.baseImage,
                    initialAnnotations: snapshot.annotations,
                    savedCanvasSize: snapshot.canvasSize
                )
            } else {
                self?.reopenEditor(image: image)
            }
        })
    }

    /// 外源图 / 拼贴合成图统一无边框标注编辑器入口（复用 overlay + Liquid Glass 工具栏）
    func openStandaloneEditor(
        image: CGImage,
        preferredScreen: NSScreen? = nil,
        preferredRect: CGRect? = nil
    ) {
        reopenEditor(image: image, preferredScreen: preferredScreen, preferredRect: preferredRect)
    }

    /// toast 点击重开编辑 / 历史重编 / 拼贴合并编辑（复用 overlay 生命周期，回车/导出走同一 completion 链）
    private func reopenEditor(
        image: CGImage,
        initialAnnotations: [AnnotationModel]? = nil,
        savedCanvasSize: CGSize? = nil,
        preferredScreen: NSScreen? = nil,
        preferredRect: CGRect? = nil
    ) {
        guard state == .idle else {
            Log.event(.app, "toast.reopen.ignored", ["state": state.rawValue])
            return
        }
        state = .confirm
        if overlayController == nil {
            overlayController = OverlayController()
        }
        overlayController?.openEditor(
            image: image,
            initialAnnotations: initialAnnotations,
            savedCanvasSize: savedCanvasSize,
            preferredScreen: preferredScreen,
            preferredRect: preferredRect,
            completion: { [weak self] result in
            guard let self else { return }
            switch result {
            case .copy(let img):
                self.state = .exporting
                let exportScale = self.overlayController?.lastExportScale
                    ?? preferredScreen?.backingScaleFactor
                    ?? DisplayRegistry.screenAtMouse()?.backingScaleFactor
                self.exporter.copyToClipboard(
                    img,
                    scale: exportScale,
                    exportScale: self.settings.imageExportScale
                )
                let snapshot = self.overlayController?.lastExportSnapshot
                self.showCopyToast(image: img, snapshot: snapshot)
            case .save(let img):
                self.state = .exporting
                let exportScale = self.overlayController?.lastExportScale
                    ?? preferredScreen?.backingScaleFactor
                    ?? DisplayRegistry.screenAtMouse()?.backingScaleFactor
                self.exporter.savePanel(
                    img,
                    scale: exportScale,
                    options: self.settings.imageExportOptions
                ) { [weak self] _ in
                    self?.finishExportToIdle()
                }
                return
            case .cancelled:
                break
            }
            self.finishExportToIdle()
        })
    }

    /// 贴图原地无损标注（v0.6）：复用完整编辑器，完成后把贴图原地换图并复制。
    ///
    /// - 贴图窗先临时下屏（不从 live 移除、不拆拼贴组、不动缩放/透明度），取消则原样回来；
    /// - 传入 `editableBaseImage` + 上一轮的标注层 ⇒ 之前画上去的箭头/矩形/文字还能继续改；
    /// - 复制 / 保存成功后把新图 + 新快照回写给贴图，支持反复无损再编辑。
    func editPin(_ pin: PinWindowController) {
        guard state == .idle else {
            Log.event(.app, "pin.edit.ignored", ["state": state.rawValue])
            return
        }
        // 划词态先退出：编辑器里不需要贴图的实况文本覆盖层
        if pin.isLiveTextActive { pin.setLiveTextActive(false) }
        state = .confirm
        if overlayController == nil {
            overlayController = OverlayController()
        }
        let baseImage = pin.editableBaseImage ?? pin.image
        pin.setHiddenForEditing(true)
        Log.event(.app, "pin.edit.begin", [
            "pxW": "\(baseImage.width)",
            "pxH": "\(baseImage.height)",
            "reused": "\(!(pin.editableAnnotations?.isEmpty ?? true))",
        ])
        overlayController?.openEditor(
            image: baseImage,
            initialAnnotations: pin.editableAnnotations,
            savedCanvasSize: pin.editableCanvasSize,
            preferredScreen: pin.currentScreen,
            preferredRect: pin.currentFrameGlobal,
            completion: { [weak self, weak pin] result in
                guard let self else { return }
                // 取消 / 贴图已被关掉：都只把贴图还回屏幕，内容一动不动
                guard let pin else {
                    self.finishExportToIdle()
                    return
                }
                let snapshot = self.overlayController?.lastExportSnapshot
                let outcome: String
                let pinScreenScale = pin.currentScreen?.backingScaleFactor
                switch result {
                case .copy(let image):
                    outcome = "copy"
                    self.state = .exporting
                    let exportScale = self.overlayController?.lastExportScale
                        ?? pinScreenScale
                        ?? DisplayRegistry.screenAtMouse()?.backingScaleFactor
                    pin.applyEditedImage(image, snapshot: snapshot, hudText: "已更新并复制")
                    pin.setHiddenForEditing(false)
                    pin.focusWindow()
                    self.exporter.copyToClipboard(
                        image,
                        scale: exportScale,
                        exportScale: self.settings.imageExportScale
                    )
                case .save(let image):
                    outcome = "save"
                    self.state = .exporting
                    let exportScale = self.overlayController?.lastExportScale
                        ?? pinScreenScale
                        ?? DisplayRegistry.screenAtMouse()?.backingScaleFactor
                    pin.applyEditedImage(image, snapshot: snapshot, hudText: "已更新并保存")
                    pin.setHiddenForEditing(false)
                    self.exporter.savePanel(
                        image,
                        scale: exportScale,
                        options: self.settings.imageExportOptions
                    ) { [weak self] _ in
                        self?.finishExportToIdle()
                    }
                    Log.event(.app, "pin.edit.finish", ["result": outcome])
                    return
                case .cancelled:
                    outcome = "cancelled"
                    pin.setHiddenForEditing(false)
                    if self.overlayController?.didHandOffToAI != true {
                        pin.focusWindow()
                    }
                }
                Log.event(.app, "pin.edit.finish", ["result": outcome])
                self.finishExportToIdle()
            }
        )
    }

    /// 快速保存（编辑器内 ⌘⌥S）：按设置的目录与文件名规则直接落盘
    func quickSave(image: CGImage, scale: CGFloat? = nil) {
        performQuickSave(
            image: image,
            scale: scale ?? overlayController?.lastExportScale,
            alwaysFinishToIdle: false
        )
    }

    private func performQuickSave(image: CGImage, scale: CGFloat?, alwaysFinishToIdle: Bool) {
        let dirName = (settings.saveDirectoryPath as NSString).lastPathComponent
        let showNotify = settings.showCopyNotification
        let isAskEveryTime = settings.filenameStyle == .askEveryTime
        if !alwaysFinishToIdle, isAskEveryTime {
            state = .exporting
        }
        exporter.quickSave(
            image,
            settings: settings,
            scale: scale,
            sourceApp: overlayController?.previousAppName
        ) { [weak self] saved in
            if alwaysFinishToIdle || isAskEveryTime {
                self?.finishExportToIdle()
            }
            guard saved, showNotify else { return }
            let message = isAskEveryTime ? "已保存截图" : "已保存到 \(dirName)"
            CaptureToast.show(image: image, message: message)
        }
    }

    /// 延时截图（F8）：倒计时结束后走区域截图（屏幕在倒计时结束时才冻结）
    func beginDelayedCapture(seconds: Int) {
        guard state == .idle else {
            Log.event(.app, "capture.ignored", ["state": state.rawValue])
            return
        }
        if HistorySpotlightPanel.shared.isVisible {
            HistorySpotlightPanel.shared.dismissWithoutRestoringFocus()
        }
        if TrayPopoverController.shared.isPresentedOrClosing {
            TrayPopoverController.shared.dismiss(animated: false, reason: "delayedCapture")
        }
        state = .countdown
        CountdownHUD.start(seconds: seconds) { [weak self] in
            Log.event(.app, "countdown.finished")
            guard let self else { return }
            self.state = .idle
            self.beginRegionCapture(source: "delayed")
        } onCancel: { [weak self] in
            Log.event(.app, "countdown.cancelled")
            self?.state = .idle
        }
    }

    /// 全屏截图（⌘⇧S）：不做选区，直接整屏进编辑态
    func beginFullScreenCapture() {
        guard state == .idle else {
            Log.event(.app, "capture.ignored", ["state": state.rawValue])
            return
        }
        if HistorySpotlightPanel.shared.isVisible {
            HistorySpotlightPanel.shared.dismissWithoutRestoringFocus()
        }
        guard ensureCaptureReadiness() else { return }
        state = .overlay
        if overlayController == nil {
            overlayController = OverlayController()
        }
        overlayController?.beginFullScreen { [weak self] result in
            self?.handleCapturedImageExport(result, isFullScreen: true)
        }
    }

    // 供 OverlayController 汇报 confirm 态（松手后）
    func didEnterConfirm() {
        state = .confirm
    }
}


// MARK: - 自测钩子（--selftest：真实链路自动跑一轮，验证用，非 mock）

extension AppCoordinator {
    /// 用法：Snapcut.app/Contents/MacOS/Snapcut --selftest
    /// 流程：启动 2s 后自动开始选区会话 → 模拟拖选主屏 (100,100)-(500,400) → 1s 后 Enter
    /// 全链路真实（SCK 截屏 + 剪贴板写入），结束后记录焦点状态供日志验证。
    fileprivate func scheduleSelfTestIfRequested() {
        if CommandLine.arguments.contains("--selftest-settings") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) {
                Log.event(.app, "selftest.settings")
                SettingsWindowController.shared.show(store: UserDefaultsSettingsStore())
            }
            return
        }
        if CommandLine.arguments.contains("--selftest-tray") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) { [weak self] in
                self?.tray.selfTestDumpHistoryMenu()
            }
            return
        }
        if CommandLine.arguments.contains("--selftest-collage") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                Log.event(.app, "selftest.collage")
                // 新拼贴自测（贴图磁吸链）：种两张纯色贴图 pin，手动落位到磁吸阈值内，
                // 验证 PinMagnetRegistry snap → 组框 → （不自动 assemble，视觉验收人工判）
                func sample(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, w: Int, h: Int) -> CGImage? {
                    guard let space = CGColorSpace(name: CGColorSpace.sRGB),
                          let ctx = CGContext(
                        data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                        space: space,
                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                    ) else { return nil }
                    ctx.setFillColor(CGColor(srgbRed: r, green: g, blue: b, alpha: 1))
                    ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
                    return ctx.makeImage()
                }
                let screen = NSScreen.main?.frame ?? .zero
                let ptScale = NSScreen.main?.backingScaleFactor ?? 2
                if let a = sample(0.20, 0.55, 0.95, w: 640, h: 400) {
                    AppCoordinatorShared.deps?.pinning.pin(a, atGlobalRect: CGRect(
                        x: screen.midX - 330, y: screen.midY - 100,
                        width: 320, height: 200))
                }
                if let b = sample(0.95, 0.62, 0.18, w: 520, h: 360) {
                    AppCoordinatorShared.deps?.pinning.pin(b, atGlobalRect: CGRect(
                        // 预贴边：b 左缘 = a 右缘 + 16pt gutter（屏 point）
                        x: screen.midX - 330 + 320 + 16, y: screen.midY - 100,
                        width: 260, height: 180))
                }
                _ = ptScale
            }
            return
        }
        guard CommandLine.arguments.contains("--selftest") else { return }
        Log.event(.app, "selftest.requested")
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
            guard let self, self.state == .idle else { return }
            self.beginRegionCapture(source: "selftest")
            // 等覆盖层出现后，模拟一次拖选 + Enter（走真实 didSelect/perform 管线）
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                guard let self else { return }
                guard let overlay = self.overlayController,
                      let screen = NSScreen.main else { return }
                let rect = CGRect(x: 100, y: screen.frame.height - 400, width: 400, height: 300)
                overlay.simulateSelection(rect: rect, on: screen)
                // 等编辑态就绪（底图冻结 + 工具栏出现）后，落几个真实标注再导出
                DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
                    guard let self, let session = self.overlayController?.editorSession else { return }
                    session.store.add(AnnotationModel(
                        shape: .arrow(from: CGPoint(x: 40, y: 30), to: CGPoint(x: 200, y: 180)),
                        colorIndex: 0, strokeWidth: 2, text: nil, index: nil))
                    session.store.add(AnnotationModel(
                        shape: .rect(CGRect(x: 50, y: 60, width: 120, height: 80)),
                        colorIndex: 1, strokeWidth: 2, text: nil, index: nil))
                    session.store.add(AnnotationModel(
                        shape: .text(anchor: CGPoint(x: 60, y: 100)), colorIndex: 0,
                        strokeWidth: 2, text: "Snapcut selftest", index: nil))
                    session.store.add(AnnotationModel(
                        shape: .sequence(anchor: CGPoint(x: 150, y: 50)), colorIndex: 4,
                        strokeWidth: 2, text: nil, index: session.store.consumeSequenceNumber()))
                    session.store.add(AnnotationModel(
                        shape: .mosaic(CGRect(x: 180, y: 120, width: 90, height: 60)),
                        colorIndex: 0, strokeWidth: 2, text: nil, index: nil))
                    Log.event(.app, "selftest.annotationsAdded", ["count": "5"])
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                        _ = self?.overlayController?.performForSelfTest(.copy)
                        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) {
                            let active = NSApp.isActive
                            let front = NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "?"
                            Log.event(.app, "selftest.done", [
                                "isActive": "\(active)",
                                "frontmost": front,
                            ])
                        }
                    }
                }
            }
        }
    }
}

/// NSMenu 临时闭包桥接（由 popUp 同步生命周期持有，零全局状态泄漏）
@MainActor
private final class AIMenuActionBridge: NSObject {
    private var handlers: [Int: @MainActor () -> Void] = [:]
    private var nextTag = 1

    func makeItem(title: String, symbol: String? = nil, handler: @escaping @MainActor () -> Void) -> NSMenuItem {
        let tag = nextTag
        nextTag += 1
        handlers[tag] = handler
        let item = NSMenuItem(title: title, action: #selector(invoke(_:)), keyEquivalent: "")
        item.tag = tag
        item.target = self
        if let symbol {
            item.image = TBIcon.symbolImage(named: symbol, pointSize: 13, weight: .medium, hierarchical: false)
        }
        return item
    }

    @objc private func invoke(_ sender: NSMenuItem) {
        handlers[sender.tag]?()
    }
}
