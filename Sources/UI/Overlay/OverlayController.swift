import AppKit
import Carbon.HIToolbox
import CoreGraphics

/// 覆盖层控制器：每屏一窗，管理 选区 → 编辑 → 导出 全会话
///
/// 会话流（v0.2 起）：
/// 1. begin：蒙层 + 拖选
/// 2. 松手 didSelect：**立即冻结底图**（工具栏出现前，保证 UI 不入图）
/// 3. 进入编辑态：选区显示冻结底图 + 标注交互 + 工具栏
/// 4. Enter/双击/按钮：底图+标注合成 → 剪贴板/保存
@MainActor
final class OverlayController {
    enum Result {
        case copy(CGImage)
        case save(CGImage)
        case cancelled
    }

    enum Action {
        case copy
        case save
        case quickSave
        case cancel
    }

    var windows: [OverlayWindow] = []
    /// 屏幕级 OverlayWindow 复用池（按 displayID 缓存；连续截图 0ms 复用，2s 收缩 29.5MB 帧缓冲，180s 彻底销毁）
    var windowPool: [CGDirectDisplayID: OverlayWindow] = [:]
    var idleEvictTask: Task<Void, Never>?
    static let idleShrinkDelaySeconds: UInt64 = 2
    static let idlePoolEvictDelaySeconds: UInt64 = 180
    /// 会话开始冻结画面时抓拍的单次窗口 z-order 内存快照（悬停零 WindowServer IPC）
    var cachedWindowSnapshot: WindowSnapshot?
    nonisolated(unsafe) var displayCacheObserver: NSObjectProtocol?
    var screenParametersObserver: NSObjectProtocol?
    var completion: ((Result) -> Void)?
    var selectionScreen: NSScreen?
    var selectionRectGlobal: CGRect?
    /// 会话开始时的前台 App（结束时把激活权还给它）
    var previousApp: NSRunningApplication?
    var previousAppName: String? { previousApp?.localizedName }
    var previousAppBundleID: String? { previousApp?.bundleIdentifier }
    /// 前台 App 的 pid（Int 永不失效；NSRunningApplication 引用在 App 挂起/
    /// 转后台时 isTerminated 语义不可靠——用户病例 7 次 prevAlive=false vs
    /// 2 次 restored 实锤）。归还时按 pid 从 runningApplications 重查活引用。
    var previousAppPID: Int?
    /// 截图开始时设置窗的真实层级状态（开着就拍进冻结图，可框选截设置面板本身；
    /// 覆盖层盖稳后再于 NSApp.activate 前暂隐；end() / 滚动 / 录屏严格按原始层级还原，杜绝后台设置窗闪现到台前）
    var settingsPresentationAtCaptureBegin: SettingsCapturePresentation = .notPresent
    /// 本次截图暂隐设置窗时的代际号（用于防过期延迟静默回场误伤用户新打开的设置窗）
    var settingsCaptureHideGeneration: UInt64?
    /// 上一次会话结束后等待退激活再静默 orderBack 的挂起状态（供快速 Esc→F1 继承）
    var pendingQuietSettingsPresentation: SettingsCapturePresentation = .notPresent
    var pendingQuietSettingsHideGeneration: UInt64?
    nonisolated(unsafe) var quietSettingsRestoreObserver: NSObjectProtocol?
    var quietSettingsRestoreFallbackWork: DispatchWorkItem?
    /// 进入滚动截图时是否临时恢复了设置窗（供滚动长截设置面板本身；收尾回编辑态时再暂隐）
    var settingsRestoredForScroll = false
    /// 进入录屏准备态时临时恢复的设置窗 CGWindowID（供录屏框内录设置面板本身；录制期间放行入镜 SCStream）
    var settingsRestoredForRecordingWindowID: CGWindowID? = nil
    /// 编辑会话（编辑态非空）
    var editorSession: EditorSession?
    /// 最近一次编辑态导出快照（在 end() 清空 editorSession 前保存，供上层读写可重编矢量层）
    var lastExportSnapshot: EditableExportSnapshot?
    /// 最近一次导出时的源图逻辑倍率（供 AppCoordinator 按 `imageExportScale` / `imageExportOptions` 精确换算）
    var lastExportScale: CGFloat?
    /// 最近一次导出时的全局矩形（供 `.pin` 贴图原地落位；开启画框时含外框）
    var lastSelectionGlobal: CGRect?
    /// 最近一次导出时所在的显示器（供全屏截图贴图 / 屏幕 scale 兜底）
    var lastExportScreen: NSScreen?
    /// 本次会话是否已把图片直推给 AI（用于 editPin 取消路径跳过 pin.focusWindow()，避免抢回刚切给 Agent 的焦点）
    var didHandOffToAI: Bool = false
    /// 自动脱敏与 AI 发前敏感检查运行态
    var isAutoRedacting = false
    var isCheckingAISendRedaction = false
    var aiSendGuardPanel: AISendRedactionGuardPanel?
    /// OCR 浮层关闭监听（编辑态 & 悬停直达取字）
    var ocrCloseObserver: Any?
    var smartDirectOCRCloseObserver: Any?
    /// 本次会话是否应遵循 `settings.afterCapture`（仅区域/全屏截图会话为 true，独立重编/贴图再编辑为 false）
    var honorsAfterCapture = false
    /// 由 MCP `request_user_capture` 触发的顶部人工确认提示语（仅当前会话有效，end() 自动清零）
    var activeMCPHintText: String?
    var toolbar: ToolbarPanel?
    /// 冻结帧（每显示器一张，截图时刻的静态画面）
    ///
    /// 架构决策（照 Snow Shot 主流程，docs/research/01-capture.md）：
    /// **先冻结整屏 → 再在静态帧上选区/标注**。收益：
    /// ① 选区期间内容不跳动（视频/动画/光标）；② 覆盖层永不可能入图（拍完才显示窗口）；
    /// ③ 选区调整/重拍/放大镜/取色全部离线可做；④ 松手进编辑态变零延迟（本地裁剪）。
    var frozenImages: [CGDirectDisplayID: CGImage] = [:]

    /// 滚动截图会话（编辑态 S / 工具栏按钮触发；串行流式增量拼接）
    var scrollController: ScrollCaptureController?
    var scrollSelectionRect: CGRect?
    var scrollScreen: NSScreen?
    /// 采集 HUD（档 1 玻璃面板：呼吸点 + 等宽屏数/像素读数 + 状态提示）
    var scrollHUD: ScrollCaptureHUDPanel?
    var scrollBottomDetected = false
    var scrollBottomWork: DispatchWorkItem?
    /// 双向真实触底/触顶检测（因果一致的墙推 + 橡皮筋回弹双路状态机，纯 Core 域模型驱动）
    var scrollWheelMonitor: Any?
    var scrollWheelLocalMonitor: Any?
    var scrollWheelEverReceived = false
    var scrollBoundaryDetector = ScrollBoundaryDetector()
    var scrollBarMonitor: ScrollBarProgressMonitor?
    var scrollConsecutiveSkippedCount = 0
    var scrollBoundaryCheckWork: DispatchWorkItem?
    var scrollBoundaryCheckDeadline: CFAbsoluteTime = 0
    var scrollBoundaryArmedEdge: ScrollBoundaryEdge?
    var scrollViewportHeightPx = 1
    var scrollInContainedRegion = false
    /// 串行流式增量拼接管线（actor 隔离，保证严格按采集顺序处理）
    var scrollPipeline: ScrollStitchPipeline?
    var scrollFrameInFlight = false
    struct BufferedScrollFrame {
        let image: CGImage
        let capturedAt: CFAbsoluteTime
    }
    /// 60fps 突发甩屏防丢帧队列（上限 8 帧，控制尾延迟同时保留最早桥接帧）
    var scrollFrameQueue: [BufferedScrollFrame] = []
    static let maxBufferedScrollFrames = 8
    var scrollSessionToken = 0
    var scrollAcceptedCount = 0
    var scrollStitchedHeightPx = 0
    /// 「滚动过快」HUD 提示的回落 work（1.2s）
    var scrollDroppedHintWork: DispatchWorkItem?
    /// compose 期 Esc 连按计数（3 次 = 强制取消逃生）
    var scrollEscForceCount = 0
    /// overlay 会话代际（begin/end 各 +1）：compose 异步回填必须同代才有效
    var overlaySessionEpoch = 0
    /// 选区等待态跨屏光标跟随与按显示器去重的冻结帧/视觉探测任务
    var isCursorScreenFollowEnabled = false
    var cursorMoveGlobalMonitor: Any?
    var cursorMoveLocalMonitor: Any?
    var cursorFollowTimer: Timer?
    var displayCaptureTasks: [CGDirectDisplayID: Task<CGImage?, Never>] = [:]
    var smartVisionTasks: [CGDirectDisplayID: Task<Void, Never>] = [:]
    var startedSmartVisionDisplays: Set<CGDirectDisplayID> = []
    var switchingTargetDisplayID: CGDirectDisplayID?
    /// 智能框选：AX 探测会话租约是否已持有（begin/end 成对，编辑态/录屏态提前释放）
    var smartSessionActive = false
    /// 选区确认瞬间发起的 Desktop Grab 语义上下文任务（end() 仅置 nil 不取消，保证后台落盘可完成）
    var pendingSemanticContextTask: Task<CaptureSemanticContextFile?, Never>?
    /// 本次采集是否观测到过真实滚动（净贡献 > 0）：到底自动合成的前置条件——
    /// 从未滚动就静止 ≠ 到底（用户在读屏定位），不能自动合成
    var scrollEverScrolled = false
    var scrollInitialSelection: CGRect?

    /// 录屏 / GIF 会话状态
    var pendingRecordingFormat: RecordingFormat?
    var recordingPhase: RecordingPhase?
    var recordingRegionGlobal: CGRect?
    var recordingScreen: NSScreen?
    var recordingMultiDisplayLayout: MultiDisplayRecordingLayout?
    var recordingSelectedDisplayIDs: [CGDirectDisplayID] = []
    var recordingDualSwappedOrder: Bool = false
    var savedSingleScreenBeforeDual: (rect: CGRect, screen: NSScreen)?
    var didNotifyDisplayDisconnect = false
    var recordingOptions: RecordingOptions = RecordingOptions()
    var recordingControlBar: RecordingControlBar?
    var recordingDemoOverlay: RecordingDemoOverlayController?
    var recordingTelemetryTracker: RecordingTelemetryTracker?
    var recordingDrawOverlay: RecordingDrawOverlayController?
    var recordingBorderStrips: RecordingBorderStripController?
    var recordingIncludedOverlayWindowIDs: [CGWindowID] = []
    var recordingControlBarIntersectsRegion = false
    var recordingStopHotKeyID: UInt32?
    var recordingStopKeypadHotKeyID: UInt32?
    var recordingPauseHotKeyID: UInt32?
    var recordingDrawHotKeyID: UInt32?
    var isStoppingRecording = false
    /// 录前倒计时进行中（防重入：倒计时窗口内再次点「开始录制」直接忽略）
    var isRecordingCountdownActive = false
    /// 会话级 Carbon Esc 拦截：在 HIToolbox/WindowServer 层直接接管 Esc，
    /// 彻底不依赖 macOS 14+ 协作激活（NSApp.isActive / keyWindow）是否放行，
    /// 重启后首次唤起 0ms 也能一按 Esc 立刻关闭，且绝不漏给底层 App。
    var overlayEscHotKey: UInt32?
    /// 滚动会话专用热键（终止键 = settings.editorHotkeys["scroll"] + Enter；Esc 由会话级 overlayEscHotKey 统一路由）
    var scrollFinishHotKey: UInt32?
    var scrollFinishReturnHotKey: UInt32?
    var scrollKeypadEnterHotKeyID: UInt32?
    var scrollSendToAIHotKey: UInt32?
    var scrollSendToAIKeypadHotKey: UInt32?
    /// 收尾拼接进行中（stop 之后 → 合成结果回填编辑器之前的异步窗口期）：
    /// 此期间编辑器键全部吞掉（OverlayView.keyDown 检查）——editorSession 还挂着
    /// 旧单帧底图，Enter→done / Esc→cancel 会把会话销毁，合成结果将无处回填
    /// （病例：scroll.compose.begin 后 editor.hotkey action=done →
    ///  scroll.compose.fail → scroll.compose.noSession，长图丢失）
    var isScrollComposing = false
    /// 黑匣子会话诊断字段（仅活跃会话期有效，空闲零开销）
    private var activeTraceSessionID: String?
    private var activeTraceStartUptimeNs: UInt64 = 0
    private var activeTraceFreezeMs: Int = -1
    private var activeTraceTrayDismissed = false
    private var activeTraceFrontmostAtOpen: Bool?
    private var activeTraceKeyWinAtOpen: Bool?

    // MARK: - 会话

    init() {
        displayCacheObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task {
                await SCKCapture.shared.invalidateDisplayCache()
            }
            MainActor.assumeIsolated {
                guard let self else { return }
                if NSScreen.screens.count > 1 {
                    if self.canFollowCursorAcrossScreens && self.cursorFollowTimer == nil {
                        self.installCursorScreenFollowMonitor()
                    }
                } else {
                    self.removeCursorScreenFollowMonitors()
                }
            }
        }
    }

    deinit {
        if let observer = displayCacheObserver {
            NotificationCenter.default.removeObserver(observer)
        }
        if let observer = quietSettingsRestoreObserver {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    /// 启动后离屏静默预热（绝不抢前台焦点）：
    /// 仅轻量触发输入源元数据加载，避免冷启动即常驻分配 33–90 MB 4K 覆盖层 GPU 显存与工具栏面板。
    func warmup() {
        // 轻量触发输入源元数据加载（不激活 App、不抢焦点），缓解重启首次 key 窗时的 IMK 冷加载阻塞
        _ = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue()
    }

    func cancelIdleEviction() {
        idleEvictTask?.cancel()
        idleEvictTask = nil
    }

    func isOverlayIdle(epoch: Int) -> Bool {
        overlaySessionEpoch == epoch
            && windows.isEmpty
            && editorSession == nil
            && scrollController == nil
            && recordingPhase == nil
            && recordingControlBar == nil
    }

    func scheduleIdleEviction(epoch: Int) {
        cancelIdleEviction()
        idleEvictTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: Self.idleShrinkDelaySeconds * 1_000_000_000)
            guard !Task.isCancelled, let self, self.isOverlayIdle(epoch: epoch) else {
                return
            }
            self.shrinkIdleOverlayWindows()

            let remainingSeconds = Self.idlePoolEvictDelaySeconds > Self.idleShrinkDelaySeconds
                ? Self.idlePoolEvictDelaySeconds - Self.idleShrinkDelaySeconds
                : 0
            if remainingSeconds > 0 {
                try? await Task.sleep(nanoseconds: remainingSeconds * 1_000_000_000)
            }
            guard !Task.isCancelled, self.isOverlayIdle(epoch: epoch) else {
                return
            }
            self.idleEvictTask = nil
            self.evictIdleOverlayResources()
        }
    }

    func shrinkIdleOverlayWindows() {
        var shrunkCount = 0
        for pooled in windowPool.values where !pooled.isVisible {
            pooled.shrinkBackingStoreForIdle()
            shrunkCount += 1
        }
        Log.event(.overlay, "overlay.pool.shrunk", ["windows": "\(shrunkCount)"])
    }

    func evictIdleOverlayResources() {
        let evictedCount = windowPool.count
        for pooled in windowPool.values {
            pooled.orderOut(nil)
            pooled.close()
        }
        windowPool.removeAll(keepingCapacity: false)
        toolbar?.hideTooltip()
        toolbar?.orderOut(nil)
        toolbar?.close()
        toolbar = nil
        Log.event(.overlay, "overlay.pool.evicted", ["windows": "\(evictedCount)"])
    }

    func acquireOverlayWindow(for screen: NSScreen) -> OverlayWindow {
        cancelIdleEviction()
        let win: OverlayWindow
        if let displayID = DisplayRegistry.displayID(of: screen) {
            if let pooled = windowPool[displayID] {
                pooled.prepareForReuse(screen: screen)
                win = pooled
            } else {
                let created = OverlayWindow(screen: screen, controller: self)
                windowPool[displayID] = created
                win = created
            }
        } else {
            win = OverlayWindow(screen: screen, controller: self)
        }
        win.setMCPHintBanner(activeMCPHintText)
        return win
    }

    /// 会话内复用或创建覆盖层窗口：不调用 prepareForReuse，保留本轮后台预热好的冻结帧、采样器与智能框选缓存
    func sessionOverlayWindow(for screen: NSScreen) -> OverlayWindow {
        cancelIdleEviction()
        let win: OverlayWindow
        if let displayID = DisplayRegistry.displayID(of: screen) {
            if let pooled = windowPool[displayID] {
                pooled.syncScreenGeometry(screen)
                _ = pooled.makeFirstResponder(pooled.overlayView)
                win = pooled
            } else {
                let created = OverlayWindow(screen: screen, controller: self)
                windowPool[displayID] = created
                win = created
            }
        } else {
            win = OverlayWindow(screen: screen, controller: self)
        }
        win.setMCPHintBanner(activeMCPHintText)
        return win
    }

    /// 设置中修改了工具栏大小或按钮排序后立即失效缓存工具栏，下次按 F1 即刻生效（无需重启）
    func invalidateToolbar() {
        toolbar?.hideTooltip()
        toolbar?.orderOut(nil)
        toolbar?.close()
        toolbar = nil
    }

    /// 清空最近一次编辑态导出快照（供 AppCoordinator.finishExportToIdle 在导出闭环后立即释放高清 CGImage）
    func clearLastExportSnapshot() {
        lastExportSnapshot = nil
    }

    func registerOverlayEscapeHotKey() {
        guard overlayEscHotKey == nil else { return }
        overlayEscHotKey = CarbonHotKeyCenter.shared.register(
            keyCode: kVK_Escape, modifiers: []
        ) { [weak self] in
            self?.handleSessionEscape()
        }
    }

    func unregisterOverlayEscapeHotKey() {
        CarbonHotKeyCenter.shared.unregister(overlayEscHotKey)
        overlayEscHotKey = nil
    }

    /// 会话级 Esc 统一路由（优先级：拼接逃生 > 滚动取消 > OCR 浮层 > 文字输入 > 退出截图会话）
    func handleSessionEscape() {
        if isScrollComposing {
            scrollEscForceCount += 1
            Log.event(.scroll, "scroll.composing.ignoreKey", [
                "key": "esc", "force": "\(scrollEscForceCount)/3",
            ])
            if scrollEscForceCount >= 3 {
                teardownScrollSession()
                perform(action: .cancel)
            }
            return
        }
        if scrollController != nil {
            cancelScrollCapture()
            return
        }
        if case .preparing = recordingPhase {
            cancelRecordingSession()
            return
        }
        if OCRResultPanel.isPresented {
            OCRResultPanel.dismissIfPresented()
            return
        }
        for window in windows {
            if window.overlayView.cancelActiveTextEditingIfNeeded() {
                return
            }
        }
        // 已选中标注：Esc 先只取消选中（不关截图）
        for window in windows {
            if window.overlayView.dismissAnnotationSelectionIfNeeded() {
                return
            }
        }
        // 有激活画图工具：Esc 先退回无工具纯移动态（方便整体挪选区），再按一次才退出截图
        if exitActiveDrawingToolIfNeeded() {
            return
        }
        perform(action: .cancel)
    }

    /// 有激活画图工具：Esc 先退回无工具纯移动态（方便整体挪选区），再按一次才退出截图
    @discardableResult
    func exitActiveDrawingToolIfNeeded() -> Bool {
        guard let session = editorSession, session.currentTool != .none else { return false }
        let previousTool = session.currentTool
        session.currentTool = .none
        editorWindow()?.overlayView.handleToolbarToolChange()
        refreshToolbar()
        Log.event(.editor, "editor.tool.exitByEsc", ["from": previousTool.label])
        return true
    }

    /// 会话级 `⌘W` 关闭（标准 macOS 关窗语义：优先关顶层 OCR 浮层，否则直接退出当前选区/编辑/录屏准备/滚动会话）。
    /// 返回 `true` 表示已接管并消费；返回 `false` 表示当前无活跃可关闭会话（或正在录屏中不误拦）。
    @discardableResult
    func handleSessionCloseShortcut() -> Bool {
        guard !windows.isEmpty || editorSession != nil || scrollController != nil || recordingPhase != nil else {
            return false
        }
        if isScrollComposing {
            return true
        }
        if isRecordingCountdownActive {
            cancelRecordingSession()
            return true
        }
        if let recordingPhase {
            switch recordingPhase {
            case .preparing:
                cancelRecordingSession()
                return true
            case .recording, .paused, .finalizing:
                return false
            }
        }
        if OCRResultPanel.isPresented {
            OCRResultPanel.dismissIfPresented()
            return true
        }
        if scrollController != nil {
            cancelScrollCapture()
            return true
        }
        for window in windows {
            _ = window.overlayView.cancelActiveTextEditingIfNeeded()
        }
        perform(action: .cancel)
        return true
    }

    /// 从外源图片重开编辑器（toast 点击重开 / 拼贴合并后直接编辑共用）：
    /// 不拍屏（图已有）——若传入原位 `preferredRect` 且完整落在可视区内，直接原位无缝切换为无边框 Apple 标注画布；
    /// 否则按屏幕 backingScale 与可视区居中适配，并弹出一体化 Liquid Glass 工具栏（彻底告别笨重黑标题栏窗）。
    func openEditor(
        image: CGImage,
        initialAnnotations: [AnnotationModel]? = nil,
        savedCanvasSize: CGSize? = nil,
        preferredScreen: NSScreen? = nil,
        preferredRect: CGRect? = nil,
        completion: @escaping (Result) -> Void
    ) {
        cancelIdleEviction()
        didHandOffToAI = false
        self.completion = completion
        lastExportSnapshot = nil
        lastExportScale = nil
        lastSelectionGlobal = nil
        lastExportScreen = nil
        honorsAfterCapture = false
        overlaySessionEpoch += 1
        stopCursorScreenFollow()
        teardownScrollSession()
        editorSession = nil
        pendingSemanticContextTask = nil
        toolbar?.hideTooltip()
        toolbar?.orderOut(nil)
        dismissAll()
        frozenImages.removeAll()
        guard let screen = preferredScreen ?? DisplayRegistry.screenAtMouse() else {
            self.completion = nil
            completion(.cancelled)
            return
        }
        previousApp = NSWorkspace.shared.frontmostApplication
        previousAppPID = previousApp.map { Int($0.processIdentifier) }
        captureSettingsPresentationAtSessionBegin(frontmostPID: previousAppPID)
        registerOverlayEscapeHotKey()

        // 按屏幕原生点尺寸适配可视区（留出下方工具栏空间），若传入 preferredRect 则优先原位无缝衔接
        let visible = screen.visibleFrame
        let backing = max(1, screen.backingScaleFactor)
        let logicalW = CGFloat(image.width) / backing
        let logicalH = CGFloat(image.height) / backing
        let toolbarReserve = DesignTokens.Toolbar.height + 20
        let maxW = visible.width * 0.88
        let maxH = max(200, visible.height * 0.84 - toolbarReserve)
        let fit = min(1.0, min(maxW / max(1, logicalW), maxH / max(1, logicalH)))
        let w = max(80, (logicalW * fit).rounded())
        let h = max(80, (logicalH * fit).rounded())

        let selection: CGRect
        if let pref = preferredRect {
            let minX = visible.minX + 16
            let maxX = max(minX, visible.maxX - w - 16)
            let minY = visible.minY + toolbarReserve
            let maxY = max(minY, visible.maxY - h - 16)
            let x = min(max(pref.midX - w / 2, minX), maxX).rounded()
            let y = min(max(pref.midY - h / 2, minY), maxY).rounded()
            selection = CGRect(x: x, y: y, width: w, height: h)
        } else {
            let centerY = visible.midY + DesignTokens.Toolbar.height * 0.4
            let minY = max(visible.minY + toolbarReserve, centerY - h / 2)
            let clampedMinY = min(minY, visible.maxY - h - 16)
            selection = CGRect(
                x: (visible.midX - w / 2).rounded(),
                y: clampedMinY.rounded(),
                width: w,
                height: h
            )
        }

        let window = acquireOverlayWindow(for: screen)
        window.orderFrontRegardless()
        hideSettingsForActiveCaptureIfNeeded()
        if TrayPopoverController.shared.isPresentedOrClosing {
            TrayPopoverController.shared.dismiss(animated: false, reason: "openEditor")
        }
        ensureActivation(reason: "toast.reopen")
        windows.append(window)
        window.makeKey()

        selectionScreen = screen
        selectionRectGlobal = selection
        AppCoordinatorShared.didEnterConfirm()
        enterEditor(base: image, selection: selection, screen: screen)
        if let initialAnnotations, !initialAnnotations.isEmpty, let session = editorSession {
            session.restoreAnnotations(initialAnnotations, savedCanvasSize: savedCanvasSize)
            toolbar?.refreshSelectionState()
            editorWindow()?.overlayView.needsDisplay = true
            Log.event(.editor, "editor.restore.annotations", ["count": "\(initialAnnotations.count)"])
            let hintKey = "snapcut.hint.editableAnnotations.v1"
            if !UserDefaults.standard.bool(forKey: hintKey) {
                UserDefaults.standard.set(true, forKey: hintKey)
                editorWindow()?.overlayView.showEditorToast(
                    "已有标注可继续编辑：点选可拖拽改样式、复刻 (⌘D) 或删除",
                    duration: 4.5
                )
                Log.event(.editor, "editor.hint.editableAnnotations.shown")
            }
        }
        Log.event(.app, "toast.reopen.editor", [
            "pxW": "\(image.width)", "pxH": "\(image.height)",
            "ptW": "\(Int(w))", "ptH": "\(Int(h))",
        ])
    }

    func beginForRecording(format: RecordingFormat, completion: @escaping (Result) -> Void) {
        if AppCoordinatorShared.coordinator?.isRecordingExporting == true {
            CaptureToast.show(message: "上一段录屏正在后台导出，请稍候…", status: .warn)
            completion(.cancelled)
            return
        }
        cancelIdleEviction()
        begin(recordingFormat: format, completion: completion, onShown: nil)
    }

    func begin(
        recordingFormat: RecordingFormat? = nil,
        followMouseAcrossScreens: Bool = true,
        mcpHint: String? = nil,
        completion: @escaping (Result) -> Void,
        onShown: (() -> Void)? = nil
    ) {
        cancelIdleEviction()
        if activeTraceSessionID != nil {
            finishActiveTraceSession()
        }
        let traceSID = Log.beginSession(prefix: recordingFormat == nil ? "cap" : "rec")
        activeTraceSessionID = traceSID
        activeTraceStartUptimeNs = DispatchTime.now().uptimeNanoseconds
        activeTraceFreezeMs = -1
        activeTraceTrayDismissed = false
        activeTraceFrontmostAtOpen = nil
        activeTraceKeyWinAtOpen = nil
        AppCoordinatorShared.deps?.diagnostics.startSessionWatchdog(sessionID: traceSID)
        didHandOffToAI = false
        self.completion = completion
        self.activeMCPHintText = mcpHint
        lastExportSnapshot = nil
        lastExportScale = nil
        lastSelectionGlobal = nil
        lastExportScreen = nil
        honorsAfterCapture = (recordingFormat == nil)
        pendingSemanticContextTask = nil
        overlaySessionEpoch += 1
        // 补丁 E（reviewer）：防御性清滚动残留（不依赖 coordinator state 门禁——
        // 缺失边①：任何绕过路径留下的吞键/采样/HUD 状态一律清零）
        teardownScrollSession()
        teardownRecordingSession()
        pendingRecordingFormat = recordingFormat
        if recordingFormat != nil, TrayPopoverController.shared.isPresentedOrClosing {
            TrayPopoverController.shared.dismiss(animated: false, reason: "recordingBegin")
            activeTraceTrayDismissed = true
        }
        // 用户裁定 2026-11-22：设置窗在冻结期间保持可见——它会被一起拍进冻结图，
        // 用户可以直接框选截设置面板本身（旧实现 begin 时先退场 ⇒ 永远截不到）。
        // 冻结完成后先让 OverlayWindow（.screenSaver 层级）盖住屏幕，再在 NSApp.activate() 前暂隐设置窗，
        // 避免前台设置窗闪隐，同时杜绝 .regular 激活连坐把后台设置窗顶前台。
        previousApp = NSWorkspace.shared.frontmostApplication
        if let prev = previousApp {
            previousAppPID = Int(prev.processIdentifier)
            Log.event(.app, "focus.begin.record", [
                "pid": "\(previousAppPID ?? -1)",
                "bundle": prev.bundleIdentifier ?? "?",
                "active": "\(NSApp.isActive)",
            ])
        } else {
            previousAppPID = nil
            Log.event(.app, "focus.begin.record", ["pid": "-1", "bundle": "nil"])
        }
        captureSettingsPresentationAtSessionBegin(frontmostPID: previousAppPID)
        editorSession = nil
        toolbar?.hideTooltip()
        toolbar?.orderOut(nil)
        if ScrollPreviewPanel.shared.isVisible {
            ScrollPreviewPanel.shared.dismiss(restoreFocus: false)
        }
        dismissAll()
        frozenImages.removeAll()
        // 智能框选：重新租用 AX 探测会话
        beginSmartSessionIfNeeded()
        // 立刻注册会话级 Carbon Esc 热键：即使 macOS 14+ 暂未授予激活态，Esc 也能 0ms 可靠退出
        registerOverlayEscapeHotKey()

        if followMouseAcrossScreens {
            isCursorScreenFollowEnabled = true
            installCursorScreenFollowMonitor()
        }

        // 仅锁定鼠标当前所在屏幕（不覆盖另一块外接/内建屏，冻结耗时也减半）
        // 注意：不再在 captureDisplay 之前同步调用 NSApp.activate()，消除首次冷启动 ViewBridgeAuxiliary 35ms 抢跑阻塞
        let targetScreen = DisplayRegistry.screenAtMouse()

        // 冻结优先：窗口先不上屏（此刻若有窗口会被自己拍进去），拍完立刻上屏（零 sleep 门闩）
        let epoch = overlaySessionEpoch
        Task { [weak self] in
            guard let self else { return }
            let start = DispatchTime.now()
            let primaryFreeze: Task<CGImage?, Never>? = targetScreen.flatMap { screen in
                self.startFrozenImageTask(for: screen, epoch: epoch)
            }
            // 与 SCK 异步抓帧并行预建或还原隐藏空壳窗口（不 orderFront、不显示，绝不会入镜）
            if let screen = targetScreen,
               let targetID = DisplayRegistry.displayID(of: screen) {
                if let pooled = self.windowPool[targetID] {
                    if !pooled.isVisible, pooled.frame != screen.frame {
                        pooled.syncScreenGeometry(screen)
                    }
                } else {
                    self.windowPool[targetID] = OverlayWindow(screen: screen, controller: self)
                }
            }
            if let screen = targetScreen, primaryFreeze != nil {
                _ = await self.ensureFrozenImage(for: screen, epoch: epoch)
            }
            // 若用户在冻结几十毫秒内已按 Esc 取消，直接丢弃，绝不迟到弹窗
            guard epoch == self.overlaySessionEpoch else { return }
            if self.settingsPresentationAtCaptureBegin.isOpenOnActiveSpace,
               SettingsWindowController.shared.isVisibleOnActiveSpace,
               let settingsScreen = SettingsWindowController.shared.window?.screen,
               let settingsID = DisplayRegistry.displayID(of: settingsScreen),
               settingsID != targetScreen.flatMap({ DisplayRegistry.displayID(of: $0) }) {
                _ = await self.ensureFrozenImage(for: settingsScreen, epoch: epoch)
                guard epoch == self.overlaySessionEpoch else { return }
            }
            let presentScreen = (followMouseAcrossScreens
                ? DisplayRegistry.screenAtMouse(preferring: targetScreen)
                : targetScreen) ?? targetScreen
            if let presentScreen,
               DisplayRegistry.displayID(of: presentScreen) != targetScreen.flatMap({ DisplayRegistry.displayID(of: $0) }) {
                _ = await self.ensureFrozenImage(for: presentScreen, epoch: epoch)
                guard epoch == self.overlaySessionEpoch else { return }
            }
            let freezeMs = Int(
                Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1_000_000
            )
            if self.activeTraceSessionID == traceSID {
                self.activeTraceFreezeMs = freezeMs
            }
            // 画面刚冻结时抓拍一次窗口 z-order 内存快照，供本轮全部屏幕悬停 0 IPC 命中
            self.cachedWindowSnapshot = WindowSnapshot.capture(excludingPID: getpid())
            if let presentScreen {
                self.activateOverlayWindow(on: presentScreen, replacing: self.windows)
            } else {
                self.hideSettingsForActiveCaptureIfNeeded()
            }
            let elapsedMs = Int(
                Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1_000_000
            )
            Log.event(.overlay, "overlay.open", [
                "screens": "1/\(NSScreen.screens.count)",
                "ms": "\(elapsedMs)",
                "freezeMs": "\(freezeMs)",
                "frozen": "\(self.frozenImages.count)",
            ])
            onShown?()

            guard followMouseAcrossScreens else { return }
            try? await Task.sleep(nanoseconds: 350_000_000)
            guard !Task.isCancelled, epoch == self.overlaySessionEpoch, self.canFollowCursorAcrossScreens else {
                return
            }
            let presentID = presentScreen.flatMap { DisplayRegistry.displayID(of: $0) }
            for sibling in NSScreen.screens {
                guard !Task.isCancelled, epoch == self.overlaySessionEpoch, self.canFollowCursorAcrossScreens else {
                    break
                }
                guard let siblingID = DisplayRegistry.displayID(of: sibling), siblingID != presentID else {
                    continue
                }
                _ = await self.ensureFrozenImage(for: sibling, epoch: epoch)
            }
        }
    }

    /// 已处于选区态时再次按下区域截图热键：
    /// - 若光标已移至另一台显示器，优先走跨屏跟随秒切，否则自动切到光标当前屏重冻并展示；
    /// - 若仍在当前屏，立刻把覆盖层提到最前并刷新光标位置、十字准星与放大镜。
    func refocusOrSwitchScreenForCapture() {
        guard editorSession == nil,
              scrollController == nil,
              recordingPhase == nil,
              !isRecordingCountdownActive else {
            return
        }
        let targetScreen = DisplayRegistry.screenAtMouse(preferring: windows.first?.owningScreen)
        if let targetScreen, let existing = windows.first,
           DisplayRegistry.displayID(of: existing.owningScreen) != DisplayRegistry.displayID(of: targetScreen) {
            if canFollowCursorAcrossScreens {
                syncOverlayToMouseScreenIfNeeded()
                return
            }
            if let savedCompletion = completion {
                Log.event(.overlay, "overlay.switchScreen")
                begin(recordingFormat: pendingRecordingFormat, completion: savedCompletion)
                return
            }
        }
        for win in windows {
            win.orderFrontRegardless()
            win.makeKey()
            win.syncInitialCursor()
        }
        Log.event(.overlay, "overlay.refocus")
    }

    /// 按显示器启动去重冻结帧采集任务（在 @MainActor 上直接算出物理像素尺寸，立即在后台并发抓帧）
    func startFrozenImageTask(for screen: NSScreen, epoch: Int) -> Task<CGImage?, Never>? {
        guard epoch == overlaySessionEpoch,
              let displayID = DisplayRegistry.displayID(of: screen) else {
            return nil
        }
        if let cached = frozenImages[displayID] {
            return Task.detached(priority: .userInitiated) { () -> CGImage? in cached }
        }
        if let inflight = displayCaptureTasks[displayID] {
            return inflight
        }
        let pixelSize = CGSize(
            width: screen.frame.width * screen.backingScaleFactor,
            height: screen.frame.height * screen.backingScaleFactor
        )
        let task = Task.detached(priority: .userInitiated) { () -> CGImage? in
            do {
                return try await SCKCapture.shared.captureDisplay(displayID: displayID, pixelSize: pixelSize)
            } catch {
                Log.error(.capture, "freeze.fail", [
                    "display": "\(displayID)", "err": "\(error)",
                ])
                return nil
            }
        }
        displayCaptureTasks[displayID] = task
        return task
    }

    /// 按显示器去重采集冻结帧（防快速甩鼠重复屏捕）
    func ensureFrozenImage(for screen: NSScreen, epoch: Int) async -> CGImage? {
        guard epoch == overlaySessionEpoch,
              let displayID = DisplayRegistry.displayID(of: screen) else {
            return nil
        }
        if let cached = frozenImages[displayID] {
            return cached
        }
        let task = displayCaptureTasks[displayID] ?? startFrozenImageTask(for: screen, epoch: epoch)
        guard let task else { return nil }
        let image = await task.value
        if epoch == overlaySessionEpoch {
            displayCaptureTasks[displayID] = nil
        }
        guard epoch == overlaySessionEpoch, let image else {
            return nil
        }
        frozenImages[displayID] = image
        return image
    }

    var canFollowCursorAcrossScreens: Bool {
        guard isCursorScreenFollowEnabled,
              editorSession == nil,
              scrollController == nil,
              !isScrollComposing,
              recordingPhase == nil,
              !isRecordingCountdownActive,
              NSEvent.pressedMouseButtons == 0 else {
            return false
        }
        return windows.allSatisfy { $0.overlayView.isWaitingForDrag }
    }

    func installCursorScreenFollowMonitor() {
        removeCursorScreenFollowMonitors()
        // 单屏无需跨屏跟随：避免选区悬停期无谓的 60Hz 定时器唤醒与全局/本地 mouseMoved 监听
        guard NSScreen.screens.count > 1 else {
            return
        }
        let mask: NSEvent.EventTypeMask = [.mouseMoved, .mouseEntered, .mouseExited]
        cursorMoveGlobalMonitor = NSEvent.addGlobalMonitorForEvents(matching: mask) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.syncOverlayToMouseScreenIfNeeded()
            }
        }
        cursorMoveLocalMonitor = NSEvent.addLocalMonitorForEvents(matching: mask) { [weak self] event in
            MainActor.assumeIsolated {
                self?.syncOverlayToMouseScreenIfNeeded()
            }
            return event
        }
        // 60Hz 零权限坐标心跳兜底（仅在选区等待态存活 1~3 秒，起拖/进编辑/Esc 即刻销毁）：
        // 覆盖副屏空桌面或未订阅 mouseMoved 的窗口在无「输入监控」权限时不派发全局 mouseMoved 的盲区。
        let timer = Timer(timeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.syncOverlayToMouseScreenIfNeeded()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        cursorFollowTimer = timer
    }

    func stopCursorScreenFollow() {
        isCursorScreenFollowEnabled = false
        switchingTargetDisplayID = nil
        removeCursorScreenFollowMonitors()
    }

    func removeCursorScreenFollowMonitors() {
        cursorFollowTimer?.invalidate()
        cursorFollowTimer = nil
        if let monitor = cursorMoveGlobalMonitor {
            NSEvent.removeMonitor(monitor)
            cursorMoveGlobalMonitor = nil
        }
        if let local = cursorMoveLocalMonitor {
            NSEvent.removeMonitor(local)
            cursorMoveLocalMonitor = nil
        }
    }

    func handleOverlayMouseExited() {
        syncOverlayToMouseScreenIfNeeded()
        DispatchQueue.main.async { [weak self] in
            self?.syncOverlayToMouseScreenIfNeeded()
        }
    }

    func syncOverlayToMouseScreenIfNeeded() {
        guard canFollowCursorAcrossScreens, let currentWin = windows.first else { return }
        let currentScreen = currentWin.owningScreen
        // 屏内高频移动零分配快路径（4 次浮点比较即返，不触碰 NSScreen.screens）
        let mouse = NSEvent.mouseLocation
        let curFrame = currentScreen.frame
        if mouse.x >= curFrame.minX, mouse.x < curFrame.maxX,
           mouse.y > curFrame.minY, mouse.y <= curFrame.maxY {
            switchingTargetDisplayID = nil
            return
        }
        // 单屏场景（含主屏底缘 y == 0 / 右缘 x == maxX 边界）：直接短路，绝不落入 DisplayRegistry.screenAtMouse()
        guard NSScreen.screens.count > 1 else {
            switchingTargetDisplayID = nil
            return
        }
        guard let targetScreen = DisplayRegistry.screenAtMouse(preferring: currentScreen),
              let targetID = DisplayRegistry.displayID(of: targetScreen) else {
            return
        }
        let currentID = DisplayRegistry.displayID(of: currentScreen)
        guard targetID != currentID else {
            switchingTargetDisplayID = nil
            return
        }

        if frozenImages[targetID] != nil {
            switchingTargetDisplayID = nil
            activateOverlayWindow(on: targetScreen, replacing: windows)
            Log.event(.overlay, "overlay.followScreen", [
                "from": "\(currentID ?? 0)",
                "to": "\(targetID)",
                "mode": "cached",
            ])
            return
        }

        guard switchingTargetDisplayID != targetID else { return }
        switchingTargetDisplayID = targetID
        let epoch = overlaySessionEpoch
        Task { [weak self] in
            guard let self else { return }
            _ = await self.ensureFrozenImage(for: targetScreen, epoch: epoch)
            if self.switchingTargetDisplayID == targetID {
                self.switchingTargetDisplayID = nil
            }
            guard epoch == self.overlaySessionEpoch, self.canFollowCursorAcrossScreens else { return }
            let latestScreen = DisplayRegistry.screenAtMouse()
            let latestID = latestScreen.flatMap { DisplayRegistry.displayID(of: $0) }
            if latestID == targetID {
                self.activateOverlayWindow(on: targetScreen, replacing: self.windows)
                Log.event(.overlay, "overlay.followScreen", [
                    "from": "\(currentID ?? 0)",
                    "to": "\(targetID)",
                    "mode": "async",
                ])
            } else {
                self.syncOverlayToMouseScreenIfNeeded()
            }
        }
    }

    /// 激活目标屏覆盖窗并挂起旧屏覆盖窗：先让新窗上屏接管 key 焦点，再撤旧窗，保证 accessory App 焦点不断流
    func activateOverlayWindow(on targetScreen: NSScreen, replacing oldWindows: [OverlayWindow]) {
        let newWin = sessionOverlayWindow(for: targetScreen)
        if cachedWindowSnapshot == nil {
            cachedWindowSnapshot = WindowSnapshot.capture(excludingPID: getpid())
        }
        newWin.setWindowSnapshot(cachedWindowSnapshot)
        let showDualQuickHint = (pendingRecordingFormat == .mp4 && NSScreen.screens.count >= 2)
        newWin.setDualDisplayQuickHintVisible(showDualQuickHint)
        var frozenForVision: CGImage?
        if let displayID = DisplayRegistry.displayID(of: targetScreen),
           let frozen = frozenImages[displayID] {
            newWin.installFrozenImage(frozen)
            frozenForVision = frozen
        }
        newWin.displayIfNeeded()
        newWin.orderFrontRegardless()
        // OverlayWindow（.screenSaver 层级）已盖住冻结画面，先于 NSApp.activate() 暂隐设置窗：
        // 同屏零闪烁交接，同时杜绝 .regular 激活把设置窗顶到其他屏幕或前台。
        hideSettingsForActiveCaptureIfNeeded()
        if TrayPopoverController.shared.isPresentedOrClosing {
            TrayPopoverController.shared.dismiss(animated: false, reason: "captureOverlay")
            activeTraceTrayDismissed = true
        }
        ensureActivation(reason: "overlay.show")
        newWin.makeKey()
        _ = newWin.makeFirstResponder(newWin.overlayView)
        newWin.syncInitialCursor()
        if let sid = activeTraceSessionID {
            let ownPID = ProcessInfo.processInfo.processIdentifier
            let frontmostNow = (NSWorkspace.shared.frontmostApplication?.processIdentifier == ownPID)
            let keyWinNow = newWin.isKeyWindow
            activeTraceFrontmostAtOpen = frontmostNow
            activeTraceKeyWinAtOpen = keyWinNow
            // NSApp.activate() 经 launchservicesd/WindowServer 异步提交（约 3~12ms）；
            // 同步快照为 false 时延后 50ms 复采样真实落定态，仍为 false 则如实暴露真实激活失败。
            if !frontmostNow || !keyWinNow {
                let epoch = overlaySessionEpoch
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
                    MainActor.assumeIsolated {
                        guard let self,
                              self.overlaySessionEpoch == epoch,
                              self.activeTraceSessionID == sid else {
                            return
                        }
                        if self.activeTraceFrontmostAtOpen == false {
                            self.activeTraceFrontmostAtOpen = (NSWorkspace.shared.frontmostApplication?.processIdentifier == ownPID)
                        }
                        if self.activeTraceKeyWinAtOpen == false,
                           let currentWin = self.windows.first {
                            self.activeTraceKeyWinAtOpen = currentWin.isKeyWindow
                        }
                    }
                }
            }
        }

        for old in oldWindows where old !== newWin {
            old.setDualDisplayQuickHintVisible(false)
            old.parkForScreenSwitch()
            old.orderOut(nil)
        }
        windows = [newWin]

        if pendingRecordingFormat == nil, let frozen = frozenForVision {
            let epoch = overlaySessionEpoch
            DispatchQueue.main.async { [weak self, weak newWin] in
                MainActor.assumeIsolated {
                    guard let self, let newWin,
                          self.overlaySessionEpoch == epoch,
                          self.pendingRecordingFormat == nil else { return }
                    self.startSmartVisionDetectionIfNeeded(
                        frozen: frozen,
                        screen: newWin.owningScreen,
                        window: newWin
                    )
                }
            }
        }
    }

    // MARK: - 智能框选（AX 会话 + 异步视觉探测）

    func beginSmartSessionIfNeeded() {
        guard !smartSessionActive else { return }
        smartSessionActive = true
        AppCoordinatorShared.deps?.smartElementProber.beginSession()
    }

    /// 提前释放 AX 会话租约（进入编辑/录屏准备态后不再需要探测，避免目标 App 挂着 AX 激活）
    func endSmartSessionIfNeeded() {
        guard smartSessionActive else { return }
        smartSessionActive = false
        AppCoordinatorShared.deps?.smartElementProber.endSession()
    }

    func cancelSmartVisionTasks() {
        for (_, task) in smartVisionTasks {
            task.cancel()
        }
        smartVisionTasks.removeAll()
        startedSmartVisionDisplays.removeAll()
    }

    /// 冻结帧并发视觉探测（不阻塞上屏，主屏优先按需触发，4 条通道真并行发布、消除队头阻塞）：
    /// ① 通道 1（二维码 / 二维条码）：独立探测并第一时间回填；
    /// ② 通道 2（规则视觉矩形）：独立探测并第一时间回填，不再被灰度图与表格链阻塞；
    /// ③ 通道 3（文本行 OCR）：通过共享 `textLinesTask` 探测并第一时间回填；
    /// ④ 通道 4（正交灰度图 + 快速表格 + 文本行精修表格）：灰度图就绪先回填供 AX 验真并直出快速表格，再等待共享 `textLinesTask` 精修无竖线/三线表（结果变化才刷新）；
    /// ⑤ 每次回调都要过 `epoch == overlaySessionEpoch` 与取消校验，杜绝上一会话的迟到结果污染新会话。
    func startSmartVisionDetectionIfNeeded(frozen: CGImage, screen: NSScreen, window: OverlayWindow) {
        guard pendingRecordingFormat == nil else { return }
        guard let displayID = DisplayRegistry.displayID(of: screen),
              !startedSmartVisionDisplays.contains(displayID),
              let detector = AppCoordinatorShared.deps?.smartVisionDetector else {
            return
        }
        startedSmartVisionDisplays.insert(displayID)
        smartVisionTasks[displayID]?.cancel()
        let epoch = overlaySessionEpoch
        let screenFrame = screen.frame
        smartVisionTasks[displayID] = Task { [weak self, weak window] in
            let textLinesTask = Task {
                await detector.detectTextLines(in: frozen, screenFrame: screenFrame)
            }

            // Lane 1：二维码 / 二维条码（~15–35ms，立即回填含解码载荷）
            let barcodesLane = Task { @MainActor [weak self, weak window] in
                let barcodes = await detector.detectBarcodesWithPayload(in: frozen, screenFrame: screenFrame)
                guard !Task.isCancelled, let self, self.overlaySessionEpoch == epoch else { return }
                window?.updateSmartVisionBarcodes(barcodes)
                Log.event(.overlay, "overlay.smart.barcodes", ["count": "\(barcodes.count)"])
            }

            // Lane 2：规则视觉矩形（~35ms，不再被灰度图与表格链阻塞）
            let visualRectsLane = Task { @MainActor [weak self, weak window] in
                let visualRects = await detector.detectVisualRects(in: frozen, screenFrame: screenFrame)
                guard !Task.isCancelled, let self, self.overlaySessionEpoch == epoch else { return }
                window?.updateSmartVisionRects(visualRects)
                Log.event(.overlay, "overlay.smart.visualRects", ["count": "\(visualRects.count)"])
            }

            // Lane 3：文本行 OCR（与 Lane 4 共享同一次 OCR 结果）
            let textLinesLane = Task { @MainActor [weak self, weak window] in
                let textLines = await textLinesTask.value
                guard !Task.isCancelled, let self, self.overlaySessionEpoch == epoch else { return }
                window?.updateSmartVisionTextLines(textLines)
                Log.event(.overlay, "overlay.smart.textLines", ["count": "\(textLines.count)"])
            }

            // Lane 4：1x 正交灰度图 → 快速表格 → 文本行精修表格（让路 70ms + .utility 优先级，避免抢占首帧与轻量视觉探测）
            let tablesLane = Task(priority: .utility) { @MainActor [weak self, weak window] in
                try? await Task.sleep(nanoseconds: 70_000_000)
                guard !Task.isCancelled, let self, self.overlaySessionEpoch == epoch else { return }
                let gray = await detector.makeOrthogonalGrayImage(in: frozen, screenFrame: screenFrame)
                guard !Task.isCancelled, self.overlaySessionEpoch == epoch else { return }
                window?.updateSmartOrthogonalGray(gray)

                var fastTables: [DetectedVisualTable] = []
                if let gray {
                    let detectedFastTables = await detector.detectVisualTables(
                        in: frozen,
                        screenFrame: screenFrame,
                        textLines: [],
                        candidateRects: [],
                        precomputedGray: gray
                    )
                    guard !Task.isCancelled, self.overlaySessionEpoch == epoch else { return }
                    fastTables = detectedFastTables
                    if !fastTables.isEmpty {
                        window?.updateSmartVisionTables(fastTables)
                    }
                    Log.event(.overlay, "overlay.smart.tables.fast", ["count": "\(fastTables.count)"])
                }

                let textLines = await textLinesTask.value
                guard !Task.isCancelled, self.overlaySessionEpoch == epoch else { return }
                if !textLines.isEmpty, let gray {
                    let refinedTables = await detector.detectVisualTables(
                        in: frozen,
                        screenFrame: screenFrame,
                        textLines: textLines,
                        candidateRects: [],
                        precomputedGray: gray
                    )
                    guard !Task.isCancelled, self.overlaySessionEpoch == epoch else { return }
                    if refinedTables != fastTables {
                        window?.updateSmartVisionTables(refinedTables)
                        Log.event(.overlay, "overlay.smart.tables", ["count": "\(refinedTables.count)"])
                    }
                }
            }

            await withTaskCancellationHandler {
                defer {
                    textLinesTask.cancel()
                    barcodesLane.cancel()
                    visualRectsLane.cancel()
                    textLinesLane.cancel()
                    tablesLane.cancel()
                }
                _ = await barcodesLane.value
                _ = await visualRectsLane.value
                _ = await textLinesLane.value
                _ = await tablesLane.value
            } onCancel: {
                textLinesTask.cancel()
                barcodesLane.cancel()
                visualRectsLane.cancel()
                textLinesLane.cancel()
                tablesLane.cancel()
            }
        }
    }

    /// 从冻结帧本地裁剪（零延迟、零二次屏捕）
    func cropFrozenImage(selection: CGRect, screen: NSScreen) -> CGImage? {
        guard let displayID = DisplayRegistry.displayID(of: screen),
              let frozen = frozenImages[displayID] else { return nil }
        let px = CoordinateConverter.pixelRect(
            selection: selection, onScreen: screen,
            imageWidth: frozen.width, imageHeight: frozen.height
        )
        return frozen.cropping(to: px)
    }

    /// 全屏截图入口（⌘⇧S / 托盘「截取全屏」）：覆盖层一出现就命中鼠标所在显示器整屏
    func beginFullScreen(completion: @escaping (Result) -> Void) {
        let target = DisplayRegistry.screenAtMouse()
        begin(followMouseAcrossScreens: false, completion: completion) { [weak self] in
            guard let self, let target else { return }
            for window in self.windows where window.owningScreen == target {
                window.pickFullDisplay()
            }
            // 其他屏的蒙层立刻撤掉（全屏会话只覆盖一块屏）
            for window in self.windows where window.owningScreen != target {
                window.orderOut(nil)
                window.close()
            }
            self.windows.removeAll { $0.owningScreen != target }
            Log.event(.overlay, "overlay.fullscreen.begin", [
                "screen": "\(Int(target.frame.width))x\(Int(target.frame.height))",
            ])
        }
    }

    /// 结束整个截图会话。
    /// - Parameter restorePreviousApp: 是否把键盘焦点还给原 App（默认是）。
    ///   智能框选直达动作传 `false`：接下来要展示 OCR 浮层 / 贴图，
    ///   焦点必须留在本 App，否则浮层拿不到键盘（归还时机由调用方自己安排）。
    func end(restorePreviousApp: Bool = true, restoreSettingsFocus: Bool = true) {
        finishActiveTraceSession()
        overlaySessionEpoch += 1
        let endEpoch = overlaySessionEpoch
        unregisterOverlayEscapeHotKey()
        endSmartSessionIfNeeded()
        // 保留 toolbar 实例供下次 0ms 复用；先于蒙层同步撤场，与截图蒙层在同一帧干净消失、杜绝闪白
        toolbar?.setCanvasDrawingActive(false)
        toolbar?.dismiss(immediate: true)
        let savedSettingsPresentation = settingsPresentationAtCaptureBegin
        let savedHideGeneration = settingsCaptureHideGeneration
        settingsPresentationAtCaptureBegin = .notPresent
        settingsCaptureHideGeneration = nil
        cancelQuietSettingsRestore(clearPending: true)
        let settingsRestoreAction = SettingsCapturePolicy.restoreActionOnEnd(
            presentation: savedSettingsPresentation,
            restorePreviousApp: restorePreviousApp,
            restoreSettingsFocus: restoreSettingsFocus
        )
        // 若设置窗原本就是前台聚焦窗且本次需要回到它：在撤掉 .screenSaver 遮罩之前同步原位请回，
        // 遮罩撤场瞬间设置窗已就位，零底图闪穿；
        // 若走延后静默回场（例如刚在滚动/录屏期间临时放回过设置窗），先同步暂隐避免随后预览浮卡/AI 激活把它顶到台前。
        var effectiveHideGeneration = savedHideGeneration
        if settingsRestoreAction == .restoreFrontmostBeforeDismiss {
            SettingsWindowController.shared.restoreAfterCapture()
        } else if settingsRestoreAction == .deferQuietOrderBack,
                  SettingsWindowController.shared.isVisible {
            effectiveHideGeneration = SettingsWindowController.shared.orderOutForCapture()
        }
        dismissAISendGuardPanel()
        dismissAll()
        frozenImages.removeAll()
        invalidateEditorRulerGrayImage()
        editorSession?.clearAutoRedactMeta()
        editorSession = nil
        pendingSemanticContextTask = nil
        isAutoRedacting = false
        isCheckingAISendRedaction = false
        pendingRecordingFormat = nil
        ocrCloseObserver.map { NotificationCenter.default.removeObserver($0) }
        ocrCloseObserver = nil
        smartDirectOCRCloseObserver.map { NotificationCenter.default.removeObserver($0) }
        smartDirectOCRCloseObserver = nil
        teardownScrollSession()
        teardownRecordingSession()
        honorsAfterCapture = false
        activeMCPHintText = nil
        // 设置窗原本只是开在后台、或本次交由 AI/贴图/OCR/预览浮卡接管焦点：
        // 绝不立刻 makeKeyAndOrderFront（会先闪现台前 80ms 再被原 App 盖住），
        // 也绝不在 NSApp.isActive 且无 key 窗瞬间 orderBack（防 AppKit 自动提权）；
        // 延后到 Snapcut 退激活后再静默 orderBack(nil)。
        if settingsRestoreAction == .deferQuietOrderBack {
            scheduleQuietSettingsRestore(
                presentation: savedSettingsPresentation,
                hideGeneration: effectiveHideGeneration,
                epoch: endEpoch
            )
        }
        scheduleIdleEviction(epoch: endEpoch)
        let ownPID = Int(NSRunningApplication.current.processIdentifier)
        let previousAppIsSelf = (previousAppPID == nil || previousAppPID == ownPID)
        if SettingsCapturePolicy.shouldSkipExternalFocusRestore(
            presentation: savedSettingsPresentation,
            restorePreviousApp: restorePreviousApp,
            restoreSettingsFocus: restoreSettingsFocus,
            previousAppIsSelf: previousAppIsSelf
        ) {
            return
        }
        // 仅当 80ms 后未开启新截图会话时才归还焦点，杜绝快速 Esc→F1 场景旧回调抢走新会话焦点
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { [weak self] in
            guard let self, self.overlaySessionEpoch == endEpoch, self.windows.isEmpty else { return }
            self.restoreFocusRobust()
        }
    }

    private func finishActiveTraceSession() {
        guard let sid = activeTraceSessionID else { return }
        activeTraceSessionID = nil
        if let activeWin = windows.first {
            if activeTraceFrontmostAtOpen == false {
                let ownPID = ProcessInfo.processInfo.processIdentifier
                activeTraceFrontmostAtOpen = (NSWorkspace.shared.frontmostApplication?.processIdentifier == ownPID)
            }
            if activeTraceKeyWinAtOpen == false {
                activeTraceKeyWinAtOpen = activeWin.isKeyWindow
            }
        }
        let hitch = AppCoordinatorShared.deps?.diagnostics.stopSessionWatchdog() ?? SessionHitchMetrics()
        let physMB = AppCoordinatorShared.deps?.diagnostics.currentPhysicalMemoryMB() ?? -1
        let durMs = activeTraceStartUptimeNs > 0
            ? Int((DispatchTime.now().uptimeNanoseconds &- activeTraceStartUptimeNs) / 1_000_000)
            : -1
        let frontmostStr = activeTraceFrontmostAtOpen.map { $0 ? "true" : "false" } ?? "unknown"
        let keyWinStr = activeTraceKeyWinAtOpen.map { $0 ? "true" : "false" } ?? "unknown"
        Log.notice(.overlay, "overlay.session.summary", [
            "durMs": "\(durMs)",
            "freezeMs": "\(activeTraceFreezeMs)",
            "frontmost": frontmostStr,
            "keyWin": keyWinStr,
            "trayDismissed": "\(activeTraceTrayDismissed)",
            "hitches": "\(hitch.hitchCount)",
            "maxHitchMs": "\(hitch.maxHitchMs)",
            "physMB": "\(physMB)",
            "screens": "\(NSScreen.screens.count)",
        ])
        Log.endSession(sid)
        AppCoordinatorShared.deps?.diagnostics.flushAsync()
    }

    // MARK: - 设置窗会话期显隐与无闪烁回场

    func captureSettingsPresentationAtSessionBegin(frontmostPID: Int?) {
        let pendingPresentation = pendingQuietSettingsPresentation
        let pendingHideGen = pendingQuietSettingsHideGeneration
        cancelQuietSettingsRestore(clearPending: true)
        let liveSnapshot = SettingsWindowController.shared.capturePresentation(frontmostPID: frontmostPID)
        let resolved = SettingsCapturePolicy.resolveBeginPresentation(
            existing: settingsPresentationAtCaptureBegin,
            pendingQuietPresentation: pendingPresentation,
            liveSnapshot: liveSnapshot
        )
        settingsPresentationAtCaptureBegin = resolved
        if settingsCaptureHideGeneration == nil, pendingPresentation != .notPresent {
            settingsCaptureHideGeneration = pendingHideGen
        }
        if resolved != .notPresent {
            Log.event(.app, "settings.capture.state", ["state": resolved.rawValue])
        }
    }

    func hideSettingsForActiveCaptureIfNeeded() {
        guard settingsPresentationAtCaptureBegin.isOpenOnActiveSpace,
              SettingsWindowController.shared.isVisible else {
            return
        }
        settingsCaptureHideGeneration = SettingsWindowController.shared.orderOutForCapture()
    }

    func cancelQuietSettingsRestore(clearPending: Bool) {
        if let observer = quietSettingsRestoreObserver {
            NotificationCenter.default.removeObserver(observer)
            quietSettingsRestoreObserver = nil
        }
        quietSettingsRestoreFallbackWork?.cancel()
        quietSettingsRestoreFallbackWork = nil
        if clearPending {
            pendingQuietSettingsPresentation = .notPresent
            pendingQuietSettingsHideGeneration = nil
        }
    }

    func scheduleQuietSettingsRestore(
        presentation: SettingsCapturePresentation,
        hideGeneration: UInt64?,
        epoch: Int
    ) {
        cancelQuietSettingsRestore(clearPending: true)
        pendingQuietSettingsPresentation = presentation
        pendingQuietSettingsHideGeneration = hideGeneration

        if !NSApp.isActive {
            flushQuietSettingsRestoreIfEligible(epoch: epoch)
            return
        }

        quietSettingsRestoreObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didResignActiveNotification,
            object: NSApp,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.flushQuietSettingsRestoreIfEligible(epoch: epoch)
            }
        }

        let fallback = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self,
                      self.overlaySessionEpoch == epoch,
                      self.windows.isEmpty,
                      self.pendingQuietSettingsPresentation != .notPresent else {
                    return
                }
                if !NSApp.isActive {
                    self.flushQuietSettingsRestoreIfEligible(epoch: epoch)
                    return
                }
                // 若当前仍有贴图 / 预览浮卡 / 保存面板 / 弹窗等可聚焦的 Snapcut 活跃窗口，继续等待退激活后再静默回场，
                // 避免在这些面板触发 NSApp.activate() 时把设置窗连带顶到台前（忽略不可聚焦的 Toast/状态栏窗）。
                let settingsWin = SettingsWindowController.shared.window
                let hasActiveInteractiveWindow = NSApp.modalWindow != nil
                    || NSApp.keyWindow != nil
                    || NSApp.windows.contains(where: { win in
                        guard win.isVisible, win !== settingsWin, win.canBecomeKey else { return false }
                        let cls = NSStringFromClass(type(of: win))
                        return !cls.contains("StatusBar") && !cls.contains("MenuBarExtra") && !cls.contains("TrayPopover")
                    })
                guard !hasActiveInteractiveWindow else { return }
                self.flushQuietSettingsRestoreIfEligible(epoch: epoch)
            }
        }
        quietSettingsRestoreFallbackWork = fallback
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.50, execute: fallback)
    }

    func flushQuietSettingsRestoreIfEligible(epoch: Int) {
        guard overlaySessionEpoch == epoch,
              windows.isEmpty,
              pendingQuietSettingsPresentation != .notPresent else {
            return
        }
        let expectedGen = pendingQuietSettingsHideGeneration
        cancelQuietSettingsRestore(clearPending: true)
        SettingsWindowController.shared.restoreQuietlyWithoutActivating(expectedHideGeneration: expectedGen)
    }

    func revealSettingsForLiveCaptureIfNeeded(targetRects: [CGRect]) -> CGWindowID? {
        guard settingsPresentationAtCaptureBegin.isOpenOnActiveSpace,
              let settingsFrame = SettingsWindowController.shared.windowFrameGlobal else {
            return nil
        }
        let intersects = targetRects.contains { $0.intersects(settingsFrame) }
        switch SettingsCapturePolicy.liveCaptureRevealAction(
            presentation: settingsPresentationAtCaptureBegin,
            settingsFrameIntersectsTarget: intersects
        ) {
        case .none:
            return nil
        case .orderFront:
            return SettingsWindowController.shared.restoreForScrollCapture(orderFront: true)
        case .orderBack:
            return SettingsWindowController.shared.restoreForScrollCapture(orderFront: false)
        }
    }

    /// 焦点归还的诊断 + 修正（用户病例 2026-11-16：「Esc 退出后应把焦点还给
    /// 台前 App」却走了 deactivate 兜底）——begin 时记录的 frontmost 在归
    /// 还时可能已失效（挂起/无窗口的 App yield 无效果）。改为：归还时优先
    /// 取「当时的」frontmostApplication（若 Snapcut 已 inactive 则它就是该
    /// 还给的人），record 兜底。
    func restoreFocusRobust() {
        // 延后窗口内若用户已手动切换 App，不打扰（frontmost 已不是自己）
        guard NSApp.isActive else { return }
        if NSApp.keyWindow is PinWindow
            || NSApp.keyWindow is NSSavePanel
            || NSApp.modalWindow != nil
            || NSApp.windows.contains(where: { $0 is NSSavePanel && $0.isVisible }) {
            return
        }
        // 病例（hadPrev=true prevAlive=false 二报）：记录的前台 App 引用已失效
        // （TUI 重启/pid 复用）——失效时回落「当前」frontmost（Snapcut 退激活
        // 后它就是正主），而不是直接 deactivate 吞掉焦点
        let prev: NSRunningApplication? = {
            // ① pid 重查（记录值永真：pid 不随 App 状态变化失效）
            let ownPID = Int(NSRunningApplication.current.processIdentifier)
            if let pid = previousAppPID, pid != ownPID,
               let live = NSWorkspace.shared.runningApplications.first(where: { $0.processIdentifier == pid }),
               !live.isTerminated {
                return live
            }
            // ② 引用兜底
            if let p = previousApp, !p.isTerminated,
               p.processIdentifier != NSRunningApplication.current.processIdentifier {
                return p
            }
            // ③ 当前 frontmost（App inactive 后它是正主）
            if let c = NSWorkspace.shared.frontmostApplication, !c.isTerminated,
               c.processIdentifier != NSRunningApplication.current.processIdentifier {
                return c
            }
            return nil
        }()
        if let prev {
            // 窗口级归还（用户病例 2026-11-16 终报「红绿灯都没亮」）：yieldActivation
            // 只把 App 激活，prev 的窗口不变 key（红绿灯灰、TUI 收不到键盘）。
            // activate() 走完整激活链（App + key 窗），实测把 TUI 连窗拉回。
            _ = prev.activate()
            Log.event(.app, "focus.restored", ["to": prev.bundleIdentifier ?? "?", "via": "activate"])
        } else if !SettingsWindowController.shared.isVisible {
            NSApp.deactivate()
            let pidMatched = previousAppPID.flatMap { pid in
                NSWorkspace.shared.runningApplications.contains { $0.processIdentifier == pid }
            } ?? false
            Log.event(.app, "focus.deactivated", [
                "hadPrev": "\(previousApp != nil)",
                "prevAlive": "\(previousApp?.isTerminated ?? false)",
                "pid": "\(previousAppPID ?? -1)",
                "pidMatched": "\(pidMatched)",
            ])
        }
    }

    /// 无条件拆滚动会话资源（热键/HUD/采样器/滚轮监听）；不影响编辑会话
    func teardownScrollSession(restoreFrozenBackdrop: Bool = false) {
        isScrollComposing = false
        scrollEscForceCount = 0
        scrollSessionToken += 1
        scrollFrameInFlight = false
        scrollFrameQueue.removeAll()
        scrollPipeline = nil
        scrollBoundaryCheckWork?.cancel()
        scrollBoundaryCheckWork = nil
        scrollBoundaryCheckDeadline = 0
        scrollBoundaryArmedEdge = nil
        scrollBoundaryDetector.reset()
        unregisterScrollHotKeys()
        removeScrollWheelMonitor()
        scrollBarMonitor?.stop()
        scrollBarMonitor = nil
        scrollBottomWork?.cancel()
        scrollBottomWork = nil
        scrollController?.stop()
        scrollController = nil
        scrollHUD?.hide()
        scrollHUD = nil
        scrollAcceptedCount = 0
        scrollStitchedHeightPx = 0
        scrollViewportHeightPx = 1
        scrollDroppedHintWork?.cancel()
        scrollDroppedHintWork = nil
        scrollInitialSelection = nil
        scrollBottomDetected = false
        scrollWheelEverReceived = false
        scrollConsecutiveSkippedCount = 0
        scrollInContainedRegion = false
        scrollEverScrolled = false
        // 焦点屏语义：滚动态只可能挂在 scrollScreen 上，其余屏窗口不换态
        // （防御：scrollScreen 为空时仍全量清扫，保证会话结束无残留）
        let focal = scrollScreen
        for window in windows where focal == nil || window.owningScreen == focal {
            window.exitScrollMode(restoreFrozenBackdrop: restoreFrozenBackdrop)
        }
        if settingsRestoredForScroll {
            settingsRestoredForScroll = false
            // 若仍处于编辑会话（长图回填或取消滚动回原编辑器），重新暂隐设置窗防遮挡；
            // 若是 end() 触发的清理（editorSession == nil），则交由 end() 末尾正常请回设置窗。
            if editorSession != nil, !windows.isEmpty {
                settingsCaptureHideGeneration = SettingsWindowController.shared.orderOutForCapture()
            }
        }
    }

    func installScrollWheelMonitor() {
        removeScrollWheelMonitor()
        scrollWheelMonitor = NSEvent.addGlobalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
            let deltaY = Double(event.scrollingDeltaY)
            let isMomentum = !event.momentumPhase.isEmpty
            let isDiscreteMouse = !event.hasPreciseScrollingDeltas
            let isGestureEnd = event.phase == .ended
                || event.phase == .cancelled
                || event.momentumPhase == .ended
                || event.momentumPhase == .cancelled
            guard abs(deltaY) >= 0.15 || isGestureEnd else { return }
            MainActor.assumeIsolated {
                self?.handleGlobalScrollWheel(
                    deltaY: deltaY,
                    isMomentum: isMomentum,
                    isDiscreteMouse: isDiscreteMouse,
                    isGestureEnd: isGestureEnd
                )
            }
        }
        scrollWheelLocalMonitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
            let deltaY = Double(event.scrollingDeltaY)
            let isMomentum = !event.momentumPhase.isEmpty
            let isDiscreteMouse = !event.hasPreciseScrollingDeltas
            let isGestureEnd = event.phase == .ended
                || event.phase == .cancelled
                || event.momentumPhase == .ended
                || event.momentumPhase == .cancelled
            if abs(deltaY) >= 0.15 || isGestureEnd {
                MainActor.assumeIsolated {
                    self?.handleGlobalScrollWheel(
                        deltaY: deltaY,
                        isMomentum: isMomentum,
                        isDiscreteMouse: isDiscreteMouse,
                        isGestureEnd: isGestureEnd
                    )
                }
            }
            return event
        }
    }

    func removeScrollWheelMonitor() {
        if let monitor = scrollWheelMonitor {
            NSEvent.removeMonitor(monitor)
            scrollWheelMonitor = nil
        }
        if let local = scrollWheelLocalMonitor {
            NSEvent.removeMonitor(local)
            scrollWheelLocalMonitor = nil
        }
    }

    /// 监听全局滚轮/触控板手势（支持双向：从上往下滑触底 & 从下往上滑触顶）：
    /// 中途停下来看屏（无滚轮输入）绝不误判到底，随时允许按 Enter 结束。
    func handleGlobalScrollWheel(
        deltaY: Double,
        isMomentum: Bool,
        isDiscreteMouse: Bool,
        isGestureEnd: Bool
    ) {
        guard scrollController != nil else { return }
        if !scrollWheelEverReceived, abs(deltaY) >= 0.15 {
            scrollWheelEverReceived = true
            Log.event(.scroll, "scroll.wheel.first", ["deltaY": String(format: "%.2f", deltaY)])
        }
        let sample = ScrollWheelSample(
            timestamp: CFAbsoluteTimeGetCurrent(),
            rawDeltaY: deltaY,
            isMomentum: isMomentum,
            isDiscreteMouse: isDiscreteMouse,
            isGestureEnd: isGestureEnd
        )
        let queueDrained = !scrollFrameInFlight && scrollFrameQueue.isEmpty
        let decision = scrollBoundaryDetector.recordWheel(sample, queueDrained: queueDrained)
        applyScrollBoundaryDecision(decision)
        scrollBarMonitor?.requestSample()
    }

    func unregisterScrollHotKeys() {
        let center = CarbonHotKeyCenter.shared
        center.unregister(scrollFinishHotKey)
        center.unregister(scrollFinishReturnHotKey)
        center.unregister(scrollKeypadEnterHotKeyID)
        center.unregister(scrollSendToAIHotKey)
        center.unregister(scrollSendToAIKeypadHotKey)
        scrollFinishHotKey = nil
        scrollFinishReturnHotKey = nil
        scrollKeypadEnterHotKeyID = nil
        scrollSendToAIHotKey = nil
        scrollSendToAIKeypadHotKey = nil
    }

    func dismissAll() {
        stopCursorScreenFollow()
        for (_, task) in displayCaptureTasks {
            task.cancel()
        }
        displayCaptureTasks.removeAll()
        cancelSmartVisionTasks()
        endSmartSessionIfNeeded()
        for window in windows {
            window.orderOut(nil)
            let isPooled = windowPool.values.contains { $0 === window }
            if !isPooled {
                window.close()
            }
        }
        windows.removeAll()
        let activeIDs = Set(NSScreen.screens.compactMap { DisplayRegistry.displayID(of: $0) })
        for displayID in Array(windowPool.keys) {
            guard let pooled = windowPool[displayID] else { continue }
            pooled.orderOut(nil)
            if activeIDs.contains(displayID), let currentScreen = DisplayRegistry.screen(forDisplayID: displayID) {
                pooled.prepareForReuse(screen: currentScreen)
            } else {
                pooled.close()
                windowPool.removeValue(forKey: displayID)
            }
        }
        selectionScreen = nil
        selectionRectGlobal = nil
        cachedWindowSnapshot = nil
    }

    /// 焦点归还：accessory App 保持激活却无窗口会吞掉全局键盘事件
    func restoreFocus() {
        guard NSApp.isActive else { return }
        if let prev = previousApp, !prev.isTerminated,
           prev.processIdentifier != NSRunningApplication.current.processIdentifier {
            NSApp.yieldActivation(to: prev)
            Log.event(.app, "focus.restored", ["to": prev.bundleIdentifier ?? "?"])
        } else {
            // selftest 直跑（previousApp=自己）等边缘情况：无条件退出激活，
            // 保证结束后键盘焦点不悬空
            NSApp.deactivate()
            Log.event(.app, "focus.deactivated")
        }
    }

    // MARK: - 拖选完成（OverlayView 回调）

    /// 松手确认：冻结底图并进入编辑态（若从录屏/GIF 入口触发则直接进入录制准备态）
    func didSelect(rect: CGRect, on screen: NSScreen, windowID: CGWindowID? = nil) {
        stopCursorScreenFollow()
        selectionScreen = screen
        selectionRectGlobal = rect
        let px = CoordinateConverter.pixelRect(selection: rect, onScreen: screen)
        Log.event(.overlay, "overlay.commit", [
            "rectPt": "\(Int(rect.minX)),\(Int(rect.minY)),\(Int(rect.width)),\(Int(rect.height))",
            "rectPx": "\(Int(px.minX)),\(Int(px.minY)),\(Int(px.width)),\(Int(px.height))",
            "displayId": "\(DisplayRegistry.displayID(of: screen).map(String.init) ?? "?")",
        ])
        AppCoordinatorShared.didEnterConfirm()

        if let recFormat = pendingRecordingFormat {
            pendingRecordingFormat = nil
            enterRecordingPreparing(format: recFormat, rect: rect, screen: screen)
            return
        }

        // 窗口截图：走 SCK 单窗口滤镜（拿窗口自身内容，被遮挡也正确）
        // ⚡ 其余走冻结帧本地裁剪（零延迟，所见=所得）
        if let windowID {
            let epoch = overlaySessionEpoch
            Task { [weak self] in
                guard let self else { return }
                do {
                    let base = try await SCKCapture.shared.captureWindow(windowID: windowID)
                    guard self.overlaySessionEpoch == epoch else { return }
                    self.enterEditor(base: base, selection: rect, screen: screen)
                } catch {
                    guard self.overlaySessionEpoch == epoch else { return }
                    Log.error(.capture, "capture.window.fail", ["err": "\(error.localizedDescription)"])
                    // 回退：冻结帧本地裁剪（窗口被遮挡时会截到遮挡物，但至少有结果）
                    if let frozen = self.cropFrozenImage(selection: rect, screen: screen) {
                        self.enterEditor(base: frozen, selection: rect, screen: screen)
                    } else {
                        TCCPermission.openSystemSettings()
                        self.perform(action: .cancel)
                    }
                }
            }
            return
        }
        if let frozen = cropFrozenImage(selection: rect, screen: screen) {
            Log.event(.overlay, "overlay.commit.frozen", [
                "pxW": "\(frozen.width)", "pxH": "\(frozen.height)",
            ])
            enterEditor(base: frozen, selection: rect, screen: screen)
            return
        }
        let epoch = overlaySessionEpoch
        Task { [weak self] in
            guard let self else { return }
            do {
                let base = try await CaptureService.captureRegion(rect, on: screen)
                guard self.overlaySessionEpoch == epoch else { return }
                self.enterEditor(base: base, selection: rect, screen: screen)
            } catch {
                guard self.overlaySessionEpoch == epoch else { return }
                // 截屏失败（权限等）：走引导并清理遮罩与全局热键
                TCCPermission.openSystemSettings()
                self.perform(action: .cancel)
            }
        }
    }

    // MARK: - 选区调整（编辑态拖手柄 / 方向键）

    /// 选区变更：
    /// - 冻结桌面态：从冻结帧重裁底图，标注按 `annotationOffset` 平移「钉在屏幕原位置」；
    /// - 独立外源图态（Toast 重开 / 长图编辑，frozenImages 为空）：等比缩放/平移视口，
    ///   底图像素保持完整原图分辨率、既有标注随视口等比缩放，彻底杜绝 `selection.adjust.noFrozen` 与拉伸模糊。
    func adjustSelection(to newGlobal: CGRect, on screen: NSScreen, annotationOffset: CGSize) {
        guard let session = editorSession else { return }
        if frozenImages.isEmpty {
            session.applyViewportTransform(newSelection: newGlobal)
            selectionRectGlobal = newGlobal
            editorWindow()?.overlayView.needsDisplay = true
            toolbar?.reposition(below: toolbarAnchorRectGlobal(for: session))
            return
        }
        let old = session.selectionGlobal
        let sizeUnchanged = abs(newGlobal.width - old.width) < 0.5
            && abs(newGlobal.height - old.height) < 0.5

        // 始终重裁（用户病例 2026-11-17「移动框直接给我移动贴图了」：尺寸不变
        // 时跳过重裁 → 底图保持旧位置内容跟着框平移 = 一张贴图在屏上飘。
        // 冻结帧是全屏的——框移到哪就裁哪的真实画面）
        var base = session.baseImage
        if let cropped = cropFrozenImage(selection: newGlobal, screen: screen) {
            base = cropped
        } else if !sizeUnchanged {
            Log.error(.overlay, "selection.adjust.noFrozen")
            return
        }
        session.applySelectionChange(
            newSelection: newGlobal, newBase: base, annotationOffset: annotationOffset
        )
        invalidateEditorRulerGrayImage()
        selectionRectGlobal = newGlobal
        // 编辑画布跟随新选区（视图侧自己算过一次，这里以 controller 为准再同步）
        editorWindow()?.overlayView.needsDisplay = true
        toolbar?.reposition(below: toolbarAnchorRectGlobal(for: session))
    }

    /// 独立外源图编辑态实时滚轮/捏合缩放：同步视口与标注缩放；工具栏保持原位稳妥锚定，不随缩放锚点左右漂移
    func zoomStandaloneSelection(to newGlobal: CGRect) {
        guard let session = editorSession, frozenImages.isEmpty else { return }
        session.applyViewportTransform(newSelection: newGlobal)
        invalidateEditorRulerGrayImage()
        selectionRectGlobal = newGlobal
    }

    // MARK: - 像素测距 1x 表格结构 + 原生 Retina 亚像素精修场景缓存（F6）

    var editorRulerScene: PixelRulerScene?
    var editorRulerSceneTask: Task<Void, Never>?
    var editorRulerSceneEpoch: UInt64 = 0

    func invalidateEditorRulerGrayImage() {
        editorRulerSceneEpoch &+= 1
        editorRulerSceneTask?.cancel()
        editorRulerSceneTask = nil
        editorRulerScene = nil
    }

    /// 返回当前编辑底图的像素标尺探测场景（1x 双通道灰度 + 表格单元格预检 + Retina 原生灰度精修平面）；
    /// 未就绪时在后台异步构建一次，就绪后自动通知画布重绘（120Hz 零主线程卡顿）
    func currentEditorRulerScene() -> PixelRulerScene? {
        if let cached = editorRulerScene {
            return cached
        }
        guard editorRulerSceneTask == nil,
              let session = editorSession,
              let detector = AppCoordinatorShared.deps?.smartVisionDetector else {
            return nil
        }
        let epoch = editorRulerSceneEpoch
        let baseImage = session.baseImage
        let logicalSize = session.selectionGlobal.size
        let logicalFrame = CGRect(origin: .zero, size: logicalSize)
        editorRulerSceneTask = Task { @MainActor [weak self] in
            guard let gray = await detector.makeOrthogonalGrayImage(in: baseImage, screenFrame: logicalFrame) else {
                self?.editorRulerSceneTask = nil
                return
            }
            let scene = await Task.detached(priority: .userInitiated) { () -> PixelRulerScene in
                let nativePlane = Self.buildNativeGrayPlane(from: baseImage, logicalSize: logicalSize)
                return PixelRulerScene(gray: gray, nativePlane: nativePlane)
            }.value
            guard let self, self.editorRulerSceneEpoch == epoch, !Task.isCancelled else { return }
            self.editorRulerSceneTask = nil
            self.editorRulerScene = scene
            Log.event(.editor, "editor.ruler.sceneReady", [
                "w": "\(gray.width)",
                "h": "\(gray.height)",
                "cells": "\(scene.cellRects.count)",
                "native": scene.nativePlane != nil ? "1" : "0",
            ])
            self.editorWindow()?.overlayView.rulerGrayImageDidBecomeReady()
        }
        return nil
    }

    /// 兼容旧调用点：返回已构建的 1x 对比度保留灰度图
    func currentEditorRulerGrayImage() -> OrthogonalGrayImage? {
        currentEditorRulerScene()?.gray
    }

    /// 在后台提取原生 Retina 单通道 Y-down 亮度平面（供亚像素边缘精修，使 2x 屏测距精确至 0.5pt / 1px）
    nonisolated static func buildNativeGrayPlane(
        from image: CGImage,
        logicalSize: CGSize
    ) -> PixelRulerNativeGrayPlane? {
        let pxW = image.width
        let pxH = image.height
        guard pxW > 8, pxH > 8, pxW <= 4800, pxH <= 4800,
              logicalSize.width > 0, logicalSize.height > 0 else {
            return nil
        }
        let scaleX = CGFloat(pxW) / logicalSize.width
        let scaleY = CGFloat(pxH) / logicalSize.height
        // 仅在 1.25x 以上高分屏且纵横缩放一致时构建；1x 屏直接使用 OrthogonalGrayImage 即可
        guard abs(scaleX - scaleY) < 0.15, scaleX >= 1.25 else {
            return nil
        }
        var buffer = [UInt8](repeating: 255, count: pxW * pxH)
        let drawn = buffer.withUnsafeMutableBytes { raw -> Bool in
            guard let ctx = CGContext(
                data: raw.baseAddress,
                width: pxW,
                height: pxH,
                bitsPerComponent: 8,
                bytesPerRow: pxW,
                space: CGColorSpaceCreateDeviceGray(),
                bitmapInfo: CGBitmapInfo(rawValue: 0).rawValue
            ) else { return false }
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: pxW, height: pxH))
            return true
        }
        guard drawn else { return nil }
        return PixelRulerNativeGrayPlane(width: pxW, height: pxH, scale: scaleX, luma: buffer)
    }

    func setRulerModeFromOverlay(_ active: Bool) {
        toolbar?.isRulerModeActive = active
    }

    /// 选区移动/缩放/平移过程中实时让工具栏（及附属胶囊）同步跟随当前全局选区
    func repositionToolbar(forLiveSelectionGlobal globalRect: CGRect, on screen: NSScreen) {
        guard let session = editorSession else { return }
        toolbar?.updateScreen(screen)
        toolbar?.reposition(below: toolbarAnchorRectGlobal(for: globalRect, session: session))
    }

    /// 工具栏定位与贴图落位参考的全局矩形（开启画框时返回画框外沿全局矩形，否则返回选区全局矩形）
    func toolbarAnchorRectGlobal(for session: EditorSession) -> CGRect {
        toolbarAnchorRectGlobal(for: session.selectionGlobal, session: session)
    }

    func toolbarAnchorRectGlobal(for selection: CGRect, session: EditorSession) -> CGRect {
        guard let layout = session.currentBackdropLayout(for: selection.size) else {
            return selection
        }
        return CGRect(
            x: selection.minX - layout.imageRect.minX,
            y: selection.maxY + layout.imageRect.minY - layout.canvasSize.height,
            width: layout.canvasSize.width,
            height: layout.canvasSize.height
        )
    }

}

/// v0.1 简化桥：OverlayView → AppCoordinator（避免循环持有）
@MainActor
enum AppCoordinatorShared {
    static weak var coordinator: AppCoordinator?
    /// C3⇄C2 拼贴合并挂点（协议见 Sources/UI/Collage/CollageMergeTarget.swift）：
    /// 合成根注入的依赖（端口集合）；只有 AppCoordinator 写，其余只读
    @MainActor static var deps: Dependencies?
    static func didEnterConfirm() {
        coordinator?.didEnterConfirm()
    }
}

// MARK: - 自测入口（真实管线，仅供 --selftest 驱动）

extension OverlayController {
    /// 模拟一次拖选完成（走与真实 mouseUp 相同的 didSelect 管线）
    func simulateSelection(rect: CGRect, on screen: NSScreen) {
        Log.event(.app, "selftest.simulateSelection")
        didSelect(rect: rect, on: screen)
    }

    func performForSelfTest(_ action: Action) {
        perform(action: action)
    }
}

