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

    private var windows: [OverlayWindow] = []
    /// 屏幕级 OverlayWindow 复用池（按 displayID 缓存；连续截图 0ms 复用，25s 收缩 33MB 帧缓冲，180s 彻底销毁）
    private var windowPool: [CGDirectDisplayID: OverlayWindow] = [:]
    private var idleEvictTask: Task<Void, Never>?
    private static let idleShrinkDelaySeconds: UInt64 = 25
    private static let idlePoolEvictDelaySeconds: UInt64 = 180
    nonisolated(unsafe) private var displayCacheObserver: NSObjectProtocol?
    private var screenParametersObserver: NSObjectProtocol?
    private var completion: ((Result) -> Void)?
    private var selectionScreen: NSScreen?
    private var selectionRectGlobal: CGRect?
    /// 会话开始时的前台 App（结束时把激活权还给它）
    private var previousApp: NSRunningApplication?
    var previousAppName: String? { previousApp?.localizedName }
    var previousAppBundleID: String? { previousApp?.bundleIdentifier }
    /// 前台 App 的 pid（Int 永不失效；NSRunningApplication 引用在 App 挂起/
    /// 转后台时 isTerminated 语义不可靠——用户病例 7 次 prevAlive=false vs
    /// 2 次 restored 实锤）。归还时按 pid 从 runningApplications 重查活引用。
    private var previousAppPID: Int?
    /// 截图开始时设置窗的真实层级状态（开着就拍进冻结图，可框选截设置面板本身；
    /// 覆盖层盖稳后再于 NSApp.activate 前暂隐；end() / 滚动 / 录屏严格按原始层级还原，杜绝后台设置窗闪现到台前）
    private var settingsPresentationAtCaptureBegin: SettingsCapturePresentation = .notPresent
    /// 本次截图暂隐设置窗时的代际号（用于防过期延迟静默回场误伤用户新打开的设置窗）
    private var settingsCaptureHideGeneration: UInt64?
    /// 上一次会话结束后等待退激活再静默 orderBack 的挂起状态（供快速 Esc→F1 继承）
    private var pendingQuietSettingsPresentation: SettingsCapturePresentation = .notPresent
    private var pendingQuietSettingsHideGeneration: UInt64?
    nonisolated(unsafe) private var quietSettingsRestoreObserver: NSObjectProtocol?
    private var quietSettingsRestoreFallbackWork: DispatchWorkItem?
    /// 进入滚动截图时是否临时恢复了设置窗（供滚动长截设置面板本身；收尾回编辑态时再暂隐）
    private var settingsRestoredForScroll = false
    /// 进入录屏准备态时临时恢复的设置窗 CGWindowID（供录屏框内录设置面板本身；录制期间放行入镜 SCStream）
    private var settingsRestoredForRecordingWindowID: CGWindowID? = nil
    /// 编辑会话（编辑态非空）
    private(set) var editorSession: EditorSession?
    /// 最近一次编辑态导出快照（在 end() 清空 editorSession 前保存，供上层读写可重编矢量层）
    private(set) var lastExportSnapshot: EditableExportSnapshot?
    /// 最近一次导出时的源图逻辑倍率（供 AppCoordinator 按 `imageExportScale` / `imageExportOptions` 精确换算）
    private(set) var lastExportScale: CGFloat?
    /// 最近一次导出时的全局矩形（供 `.pin` 贴图原地落位；开启画框时含外框）
    private(set) var lastSelectionGlobal: CGRect?
    /// 最近一次导出时所在的显示器（供全屏截图贴图 / 屏幕 scale 兜底）
    private(set) var lastExportScreen: NSScreen?
    /// 本次会话是否已把图片直推给 AI（用于 editPin 取消路径跳过 pin.focusWindow()，避免抢回刚切给 Agent 的焦点）
    private(set) var didHandOffToAI: Bool = false
    /// 本次会话是否应遵循 `settings.afterCapture`（仅区域/全屏截图会话为 true，独立重编/贴图再编辑为 false）
    private var honorsAfterCapture = false
    /// 由 MCP `request_user_capture` 触发的顶部人工确认提示语（仅当前会话有效，end() 自动清零）
    private var activeMCPHintText: String?
    private var toolbar: ToolbarPanel?
    /// 冻结帧（每显示器一张，截图时刻的静态画面）
    ///
    /// 架构决策（照 Snow Shot 主流程，docs/research/01-capture.md）：
    /// **先冻结整屏 → 再在静态帧上选区/标注**。收益：
    /// ① 选区期间内容不跳动（视频/动画/光标）；② 覆盖层永不可能入图（拍完才显示窗口）；
    /// ③ 选区调整/重拍/放大镜/取色全部离线可做；④ 松手进编辑态变零延迟（本地裁剪）。
    private(set) var frozenImages: [CGDirectDisplayID: CGImage] = [:]

    /// 滚动截图会话（编辑态 S / 工具栏按钮触发；串行流式增量拼接）
    private var scrollController: ScrollCaptureController?
    private var scrollSelectionRect: CGRect?
    private var scrollScreen: NSScreen?
    /// 采集 HUD（档 1 玻璃面板：呼吸点 + 等宽屏数/像素读数 + 状态提示）
    private var scrollHUD: ScrollCaptureHUDPanel?
    private var scrollBottomDetected = false
    private var scrollBottomWork: DispatchWorkItem?
    /// 双向真实触底/触顶检测（因果一致的墙推 + 橡皮筋回弹双路状态机，纯 Core 域模型驱动）
    private var scrollWheelMonitor: Any?
    private var scrollWheelLocalMonitor: Any?
    private var scrollWheelEverReceived = false
    private var scrollBoundaryDetector = ScrollBoundaryDetector()
    private var scrollBarMonitor: ScrollBarProgressMonitor?
    private var scrollConsecutiveSkippedCount = 0
    private var scrollBoundaryCheckWork: DispatchWorkItem?
    private var scrollBoundaryCheckDeadline: CFAbsoluteTime = 0
    private var scrollBoundaryArmedEdge: ScrollBoundaryEdge?
    private var scrollViewportHeightPx = 1
    private var scrollInContainedRegion = false
    /// 串行流式增量拼接管线（actor 隔离，保证严格按采集顺序处理）
    private var scrollPipeline: ScrollStitchPipeline?
    private var scrollFrameInFlight = false
    private struct BufferedScrollFrame {
        let image: CGImage
        let capturedAt: CFAbsoluteTime
    }
    /// 60fps 突发甩屏防丢帧队列（上限 8 帧，控制尾延迟同时保留最早桥接帧）
    private var scrollFrameQueue: [BufferedScrollFrame] = []
    private static let maxBufferedScrollFrames = 8
    private var scrollSessionToken = 0
    private var scrollAcceptedCount = 0
    private var scrollStitchedHeightPx = 0
    /// 「滚动过快」HUD 提示的回落 work（1.2s）
    private var scrollDroppedHintWork: DispatchWorkItem?
    /// compose 期 Esc 连按计数（3 次 = 强制取消逃生）
    private var scrollEscForceCount = 0
    /// overlay 会话代际（begin/end 各 +1）：compose 异步回填必须同代才有效
    private var overlaySessionEpoch = 0
    /// 选区等待态跨屏光标跟随与按显示器去重的冻结帧/视觉探测任务
    private var isCursorScreenFollowEnabled = false
    private var cursorMoveGlobalMonitor: Any?
    private var cursorMoveLocalMonitor: Any?
    private var cursorFollowTimer: Timer?
    private var displayCaptureTasks: [CGDirectDisplayID: Task<CGImage?, Never>] = [:]
    private var smartVisionTasks: [CGDirectDisplayID: Task<Void, Never>] = [:]
    private var startedSmartVisionDisplays: Set<CGDirectDisplayID> = []
    private var switchingTargetDisplayID: CGDirectDisplayID?
    /// 智能框选：AX 探测会话租约是否已持有（begin/end 成对，编辑态/录屏态提前释放）
    private var smartSessionActive = false
    /// 本次采集是否观测到过真实滚动（净贡献 > 0）：到底自动合成的前置条件——
    /// 从未滚动就静止 ≠ 到底（用户在读屏定位），不能自动合成
    private var scrollEverScrolled = false
    private var scrollInitialSelection: CGRect?

    /// 录屏 / GIF 会话状态
    private var pendingRecordingFormat: RecordingFormat?
    private var recordingPhase: RecordingPhase?
    private var recordingRegionGlobal: CGRect?
    private var recordingScreen: NSScreen?
    private var recordingMultiDisplayLayout: MultiDisplayRecordingLayout?
    private var recordingSelectedDisplayIDs: [CGDirectDisplayID] = []
    private var recordingDualSwappedOrder: Bool = false
    private var savedSingleScreenBeforeDual: (rect: CGRect, screen: NSScreen)?
    private var didNotifyDisplayDisconnect = false
    private var recordingOptions: RecordingOptions = RecordingOptions()
    private var recordingControlBar: RecordingControlBar?
    private var recordingDemoOverlay: RecordingDemoOverlayController?
    private var recordingTelemetryTracker: RecordingTelemetryTracker?
    private var recordingDrawOverlay: RecordingDrawOverlayController?
    private var recordingStopHotKeyID: UInt32?
    private var recordingStopKeypadHotKeyID: UInt32?
    private var recordingPauseHotKeyID: UInt32?
    private var recordingDrawHotKeyID: UInt32?
    private var isStoppingRecording = false
    /// 录前倒计时进行中（防重入：倒计时窗口内再次点「开始录制」直接忽略）
    private var isRecordingCountdownActive = false
    /// 会话级 Carbon Esc 拦截：在 HIToolbox/WindowServer 层直接接管 Esc，
    /// 彻底不依赖 macOS 14+ 协作激活（NSApp.isActive / keyWindow）是否放行，
    /// 重启后首次唤起 0ms 也能一按 Esc 立刻关闭，且绝不漏给底层 App。
    private var overlayEscHotKey: UInt32?
    /// 滚动会话专用热键（终止键 = settings.editorHotkeys["scroll"] + Enter；Esc 由会话级 overlayEscHotKey 统一路由）
    private var scrollFinishHotKey: UInt32?
    private var scrollFinishReturnHotKey: UInt32?
    private var scrollKeypadEnterHotKeyID: UInt32?
    private var scrollSendToAIHotKey: UInt32?
    private var scrollSendToAIKeypadHotKey: UInt32?
    /// 收尾拼接进行中（stop 之后 → 合成结果回填编辑器之前的异步窗口期）：
    /// 此期间编辑器键全部吞掉（OverlayView.keyDown 检查）——editorSession 还挂着
    /// 旧单帧底图，Enter→done / Esc→cancel 会把会话销毁，合成结果将无处回填
    /// （病例：scroll.compose.begin 后 editor.hotkey action=done →
    ///  scroll.compose.fail → scroll.compose.noSession，长图丢失）
    private(set) var isScrollComposing = false

    // MARK: - 会话

    init() {
        displayCacheObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { _ in
            Task {
                await SCKCapture.shared.invalidateDisplayCache()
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

    private func cancelIdleEviction() {
        idleEvictTask?.cancel()
        idleEvictTask = nil
    }

    private func isOverlayIdle(epoch: Int) -> Bool {
        overlaySessionEpoch == epoch
            && windows.isEmpty
            && editorSession == nil
            && scrollController == nil
            && recordingPhase == nil
            && recordingControlBar == nil
    }

    private func scheduleIdleEviction(epoch: Int) {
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

    private func shrinkIdleOverlayWindows() {
        var shrunkCount = 0
        for pooled in windowPool.values where !pooled.isVisible {
            pooled.shrinkBackingStoreForIdle()
            shrunkCount += 1
        }
        Log.event(.overlay, "overlay.pool.shrunk", ["windows": "\(shrunkCount)"])
    }

    private func evictIdleOverlayResources() {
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

    private func acquireOverlayWindow(for screen: NSScreen) -> OverlayWindow {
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
    private func sessionOverlayWindow(for screen: NSScreen) -> OverlayWindow {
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

    private func registerOverlayEscapeHotKey() {
        guard overlayEscHotKey == nil else { return }
        overlayEscHotKey = CarbonHotKeyCenter.shared.register(
            keyCode: kVK_Escape, modifiers: []
        ) { [weak self] in
            self?.handleSessionEscape()
        }
    }

    private func unregisterOverlayEscapeHotKey() {
        CarbonHotKeyCenter.shared.unregister(overlayEscHotKey)
        overlayEscHotKey = nil
    }

    /// 会话级 Esc 统一路由（优先级：拼接逃生 > 滚动取消 > OCR 浮层 > 文字输入 > 退出截图会话）
    private func handleSessionEscape() {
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
        didHandOffToAI = false
        self.completion = completion
        self.activeMCPHintText = mcpHint
        lastExportSnapshot = nil
        lastExportScale = nil
        lastSelectionGlobal = nil
        lastExportScreen = nil
        honorsAfterCapture = (recordingFormat == nil)
        overlaySessionEpoch += 1
        // 补丁 E（reviewer）：防御性清滚动残留（不依赖 coordinator state 门禁——
        // 缺失边①：任何绕过路径留下的吞键/采样/HUD 状态一律清零）
        teardownScrollSession()
        teardownRecordingSession()
        pendingRecordingFormat = recordingFormat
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
    private func startFrozenImageTask(for screen: NSScreen, epoch: Int) -> Task<CGImage?, Never>? {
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
    private func ensureFrozenImage(for screen: NSScreen, epoch: Int) async -> CGImage? {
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

    private var canFollowCursorAcrossScreens: Bool {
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

    private func installCursorScreenFollowMonitor() {
        removeCursorScreenFollowMonitors()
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

    private func stopCursorScreenFollow() {
        isCursorScreenFollowEnabled = false
        switchingTargetDisplayID = nil
        removeCursorScreenFollowMonitors()
    }

    private func removeCursorScreenFollowMonitors() {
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

    private func syncOverlayToMouseScreenIfNeeded() {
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
    private func activateOverlayWindow(on targetScreen: NSScreen, replacing oldWindows: [OverlayWindow]) {
        let newWin = sessionOverlayWindow(for: targetScreen)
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
        ensureActivation(reason: "overlay.show")
        newWin.makeKey()
        _ = newWin.makeFirstResponder(newWin.overlayView)
        newWin.syncInitialCursor()

        for old in oldWindows where old !== newWin {
            old.setDualDisplayQuickHintVisible(false)
            old.parkForScreenSwitch()
            old.orderOut(nil)
        }
        windows = [newWin]

        if let frozen = frozenForVision {
            let epoch = overlaySessionEpoch
            DispatchQueue.main.async { [weak self, weak newWin] in
                MainActor.assumeIsolated {
                    guard let self, let newWin, self.overlaySessionEpoch == epoch else { return }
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

    private func beginSmartSessionIfNeeded() {
        guard !smartSessionActive else { return }
        smartSessionActive = true
        AppCoordinatorShared.deps?.smartElementProber.beginSession()
    }

    /// 提前释放 AX 会话租约（进入编辑/录屏准备态后不再需要探测，避免目标 App 挂着 AX 激活）
    private func endSmartSessionIfNeeded() {
        guard smartSessionActive else { return }
        smartSessionActive = false
        AppCoordinatorShared.deps?.smartElementProber.endSession()
    }

    /// 冻结帧并发视觉探测（不阻塞上屏，主屏优先按需触发，4 条通道真并行发布、消除队头阻塞）：
    /// ① 通道 1（二维码 / 二维条码）：独立探测并第一时间回填；
    /// ② 通道 2（规则视觉矩形）：独立探测并第一时间回填，不再被灰度图与表格链阻塞；
    /// ③ 通道 3（文本行 OCR）：通过共享 `textLinesTask` 探测并第一时间回填；
    /// ④ 通道 4（正交灰度图 + 快速表格 + 文本行精修表格）：灰度图就绪先回填供 AX 验真并直出快速表格，再等待共享 `textLinesTask` 精修无竖线/三线表（结果变化才刷新）；
    /// ⑤ 每次回调都要过 `epoch == overlaySessionEpoch` 与取消校验，杜绝上一会话的迟到结果污染新会话。
    private func startSmartVisionDetectionIfNeeded(frozen: CGImage, screen: NSScreen, window: OverlayWindow) {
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

            // Lane 1：二维码 / 二维条码（~15–35ms，立即回填）
            let barcodesLane = Task { @MainActor [weak self, weak window] in
                let barcodes = await detector.detectBarcodes(in: frozen, screenFrame: screenFrame)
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
        dismissAll()
        frozenImages.removeAll()
        invalidateEditorRulerGrayImage()
        editorSession = nil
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

    // MARK: - 设置窗会话期显隐与无闪烁回场

    private func captureSettingsPresentationAtSessionBegin(frontmostPID: Int?) {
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

    private func hideSettingsForActiveCaptureIfNeeded() {
        guard settingsPresentationAtCaptureBegin.isOpenOnActiveSpace,
              SettingsWindowController.shared.isVisible else {
            return
        }
        settingsCaptureHideGeneration = SettingsWindowController.shared.orderOutForCapture()
    }

    private func cancelQuietSettingsRestore(clearPending: Bool) {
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

    private func scheduleQuietSettingsRestore(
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

    private func flushQuietSettingsRestoreIfEligible(epoch: Int) {
        guard overlaySessionEpoch == epoch,
              windows.isEmpty,
              pendingQuietSettingsPresentation != .notPresent else {
            return
        }
        let expectedGen = pendingQuietSettingsHideGeneration
        cancelQuietSettingsRestore(clearPending: true)
        SettingsWindowController.shared.restoreQuietlyWithoutActivating(expectedHideGeneration: expectedGen)
    }

    private func revealSettingsForLiveCaptureIfNeeded(targetRects: [CGRect]) -> CGWindowID? {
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
    private func restoreFocusRobust() {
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
    private func teardownScrollSession(restoreFrozenBackdrop: Bool = false) {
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

    private func installScrollWheelMonitor() {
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

    private func removeScrollWheelMonitor() {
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
    private func handleGlobalScrollWheel(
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

    private func unregisterScrollHotKeys() {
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

    private func dismissAll() {
        stopCursorScreenFollow()
        for (_, task) in displayCaptureTasks {
            task.cancel()
        }
        displayCaptureTasks.removeAll()
        for (_, task) in smartVisionTasks {
            task.cancel()
        }
        smartVisionTasks.removeAll()
        startedSmartVisionDisplays.removeAll()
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
    }

    /// 焦点归还：accessory App 保持激活却无窗口会吞掉全局键盘事件
    private func restoreFocus() {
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

    private var editorRulerScene: PixelRulerScene?
    private var editorRulerSceneTask: Task<Void, Never>?
    private var editorRulerSceneEpoch: UInt64 = 0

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
    private nonisolated static func buildNativeGrayPlane(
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
    private func toolbarAnchorRectGlobal(for session: EditorSession) -> CGRect {
        toolbarAnchorRectGlobal(for: session.selectionGlobal, session: session)
    }

    private func toolbarAnchorRectGlobal(for selection: CGRect, session: EditorSession) -> CGRect {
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

    // MARK: - 编辑态

    private func enterEditor(base: CGImage, selection: CGRect, screen: NSScreen) {
        stopCursorScreenFollow()
        // 进编辑态后不再需要 AX 探测：立刻释放会话租约（不让目标 App 一直挂 AX 激活状态）
        endSmartSessionIfNeeded()
        // 幂等清理（病例 2026-11-16：enter.fromScroll 在 compose 回退链被调两次
        // ——旧工具栏不拆、双面板 + panel 负坐标）：重入先撤旧编辑视觉。
        // ⚠️ toolbar 实例保留（dismiss 视觉退场后复用——构建 440ms 太贵）
        if editorSession != nil {
            toolbar?.orderOut(nil)
            for window in windows {
                window.exitScrollMode()
                window.overlayView.exitEditorIfNeeded()
            }
        }
        // scale 用实测比例（px/pt），不信任 backingScale（BetterDisplay 病例）
        let realScale = CGFloat(base.width) / max(1, selection.width)
        let session = EditorSession(
            baseImage: base,
            scale: realScale,
            selectionGlobal: selection,
            screen: screen
        )
        invalidateEditorRulerGrayImage()
        editorSession = session

        // 找到选区所在屏的覆盖层窗口，切编辑模式（其他屏维持蒙层）
        for window in windows where window.owningScreen == screen {
            window.enterEditorMode(session: session)
        }

        // 先确保 App 激活与编辑覆盖窗成为 key（避免工具栏先于激活态出场、16ms 后再二次 activate + orderFront 导致玻璃闪一下）
        ensureActivation(reason: "editor.enter")
        if let editorWindow = self.editorWindow() {
            editorWindow.makeKeyAndOrderFront(nil)
            _ = editorWindow.makeFirstResponder(editorWindow.overlayView)
        }

        // 工具栏（复用实例——病例 2026-11-17「回车之后才出现工具栏」：每次
        // 新建 ToolbarPanel 的构建 ~440ms（20 按钮+玻璃+布局），松手→工具栏
        // 可见之间空窗长到用户以为工具栏是回车触发的。复用上次会话的工具栏
        // （configure 重绑 session/place 新位置），首次构建后即 0ms 就位）
        let toolbar = self.toolbar ?? ToolbarPanel()
        toolbar.updateScreen(screen)
        toolbar.configure(
            session: session,
            capabilities: .screenshot,
            onToolChange: { [weak self] in
                self?.editorWindow()?.overlayView.handleToolbarToolChange()
                self?.editorWindow()?.overlayView.syncActiveTextColor()
                self?.editorWindow()?.overlayView.needsDisplay = true
            },
            onAction: { [weak self] action in
                self?.toolbarAction(action)
            }
        )
        // 选中标注的样式实时联动（颜色点选 / 线宽滑杆 / 文字字号）：仅在确实选中某条标注时生效
        toolbar.onStyleChange = { [weak self] colorIndex, strokeWidth, commit in
            self?.editorWindow()?.overlayView.applyStyleChangeToSelectedAnnotation(
                colorIndex: colorIndex,
                strokeWidth: strokeWidth,
                commit: commit
            )
        }
        toolbar.onFontSizeChange = { [weak self] size in
            self?.editorWindow()?.overlayView.applyStyleChangeToSelectedAnnotation(
                fontSize: size,
                commit: true
            )
        }
        // M7：马赛克「像素/模糊」互切、聚光灯「圆角/直角」与压暗浓度互切（二次编辑原地生效）
        toolbar.onRedactStyleChange = { [weak self] style in
            self?.editorWindow()?.overlayView.applyStyleChangeToSelectedAnnotation(
                redactStyle: style,
                commit: true
            )
            self?.editorWindow()?.overlayView.needsDisplay = true
        }
        toolbar.onSpotlightCornerChange = { [weak self] style in
            self?.editorWindow()?.overlayView.applyStyleChangeToSelectedAnnotation(
                spotlightCornerStyle: style,
                commit: true
            )
            self?.editorWindow()?.overlayView.needsDisplay = true
        }
        toolbar.onSpotlightDimChange = { [weak self] value, commit in
            self?.editorWindow()?.overlayView.applyStyleChangeToSelectedAnnotation(
                spotlightDimOpacity: value,
                commit: commit
            )
        }
        toolbar.onDuplicateSelected = { [weak self] in
            _ = self?.editorWindow()?.overlayView.duplicateSelectedAnnotationIfNeeded()
        }
        toolbar.onDeleteSelected = { [weak self] in
            _ = self?.editorWindow()?.overlayView.deleteSelectedAnnotationIfNeeded()
        }
        toolbar.updateBackdropStyle(session.backdropStyle)
        toolbar.aiTargetTooltipProvider = {
            AppCoordinatorShared.coordinator?.aiTargetTooltipText() ?? "发给 AI · ⌘↩（右键切目标）"
        }
        toolbar.onSendToAIContextMenu = { [weak self] anchorView in
            guard let self, let coordinator = AppCoordinatorShared.coordinator else { return }
            coordinator.presentSendToAIMenu(
                anchoredTo: anchorView,
                imagesProvider: { [weak self] in
                    guard let self, let liveSession = self.editorSession else { return [] }
                    self.editorWindow()?.overlayView.flushPendingAnnotationForExport()
                    return [liveSession.renderFinalImage()]
                },
                onBeforeDeliver: { [weak self] in
                    guard let self, let liveSession = self.editorSession else { return }
                    let img = liveSession.renderFinalImage()
                    AppCoordinatorShared.deps?.history.record(img, metadata: self.makeHistoryMetadata(for: liveSession))
                    CaptureSoundPlayer.play()
                    let completion = self.completion
                    self.end(restorePreviousApp: false, restoreSettingsFocus: false)
                    self.completion = nil
                    completion?(.cancelled)
                }
            )
        }
        toolbar.onBackdropStyleChange = { [weak self] newStyle in
            guard let self, let session = self.editorSession else { return }
            session.backdropStyle = newStyle
            self.editorWindow()?.overlayView.needsDisplay = true
            self.toolbar?.reposition(below: self.toolbarAnchorRectGlobal(for: session))
        }
        toolbar.place(below: toolbarAnchorRectGlobal(for: session))
        self.toolbar = toolbar
        Log.event(.editor, "editor.enter", ["pxW": "\(base.width)", "pxH": "\(base.height)"])
        // 次帧键焦兜底：仅在窗口意外失焦时补回 key，正常情况下不重复调用 orderFrontRegardless 惊扰玻璃层
        DispatchQueue.main.async { [weak self] in
            guard let self, self.editorSession != nil,
                  let editorWindow = self.editorWindow() else { return }
            let editorView = editorWindow.overlayView
            if !NSApp.isActive || !editorWindow.isKeyWindow || editorWindow.firstResponder !== editorView {
                self.ensureActivation(reason: "editor.enter")
                editorWindow.makeKeyAndOrderFront(nil)
                _ = editorWindow.makeFirstResponder(editorView)
                self.toolbar?.orderFrontRegardless()
            }
            Log.event(.editor, "editor.focus", [
                "keyWin": "\(editorWindow.isKeyWindow)", "active": "\(NSApp.isActive)",
            ])
        }
    }

    /// 单次轻量激活请求（不轮询、不 sleep；Esc 已由会话级 Carbon 热键独立兜底）
    func ensureActivation(reason: String, attempt: Int = 0) {
        guard NSApp.isActive == false else { return }
        NSApp.activate()
    }

    private func editorWindow() -> OverlayWindow? {
        guard let screen = selectionScreen else { return nil }
        return windows.first { $0.owningScreen == screen }
    }

    func syncToolbarFromEditor() {
        toolbar?.refreshSelectionState(animated: true)
    }

    func toolbarAction(_ action: ToolbarPanel.Action) {
        guard let session = editorSession else { return }
        switch action {
        case .undo:
            editorWindow()?.overlayView.prepareForUndoOrRedo()
            session.store.undo()
            editorWindow()?.overlayView.clampAnnotationSelection()
            refreshToolbar()
            editorWindow()?.overlayView.needsDisplay = true
            Log.event(.editor, "annotate.undo", [
                "canUndo": "\(session.store.canUndo)", "canRedo": "\(session.store.canRedo)",
            ])
        case .redo:
            editorWindow()?.overlayView.prepareForUndoOrRedo()
            session.store.redo()
            editorWindow()?.overlayView.clampAnnotationSelection()
            refreshToolbar()
            editorWindow()?.overlayView.needsDisplay = true
            Log.event(.editor, "annotate.redo", [
                "canUndo": "\(session.store.canUndo)", "canRedo": "\(session.store.canRedo)",
            ])
        case .toggleVisibility:
            session.toolbarVisible.toggle()
            // 键盘高频切换（H）不做入退场动画，零延迟响应（Emil Animation Standards）
            toolbar?.hideTooltip()
            toolbar?.setVisibleInstant(session.toolbarVisible)
            if session.toolbarVisible {
                toolbar?.reposition(below: toolbarAnchorRectGlobal(for: session))
            }
            // 显隐按钮图标同步：隐藏态 = eye.slash，再次点/按 H 唤回时表达「当前收起」
            toolbar?.setToolbarHidden(!session.toolbarVisible)
            Log.event(.editor, "editor.toolbar.\(session.toolbarVisible ? "show" : "hide")")
        case .done:
            perform(action: .copy)
        case .sendToAI:
            performSendToAI()
        case .save:
            perform(action: .save)
        case .cancel:
            perform(action: .cancel)
        case .ocr:
            runOCR(autoTranslate: false)
        case .translate:
            runOCR(autoTranslate: true)
        case .pin:
            pinCurrentImage()
        case .scroll:
            beginScrollCapture()
        case .record:
            beginRecordingFromEditor(format: .mp4)
        case .recordGIF:
            beginRecordingFromEditor(format: .gif)
        case .autoRedact:
            runAutoRedact()
        case .toggleRuler:
            guard let view = editorWindow()?.overlayView else { return }
            let active = view.toggleRulerMode()
            toolbar?.isRulerModeActive = active
            if active {
                view.showEditorToast("像素测距 · 移鼠吸附 / 单击落标尺 / ⇧ 切 px·pt / Esc 退出", duration: 2.2)
            } else {
                view.showEditorToast("已退出像素测距", duration: 1.0)
            }
            Log.event(.editor, "editor.ruler.toggle", ["active": "\(active)"])
        case .toggleBackdrop:
            session.backdropStyle.enabled.toggle()
            toolbar?.updateBackdropStyle(session.backdropStyle)
            toolbar?.reposition(below: toolbarAnchorRectGlobal(for: session))
            editorWindow()?.overlayView.needsDisplay = true
            Log.event(.editor, "backdrop.toggle", [
                "enabled": "\(session.backdropStyle.enabled)",
                "preset": session.backdropStyle.preset.rawValue,
            ])
        }
    }

    private var isAutoRedacting = false

    /// 智能一键脱敏（M1）：本地 Vision 词级定位敏感信息 → 批量生成 `.mosaic` 标注（一次 ⌘Z 整体撤销）
    private func runAutoRedact() {
        guard !isAutoRedacting, let session = editorSession else { return }
        guard let recognizer = AppCoordinatorShared.deps?.textRecognizer else { return }
        editorWindow()?.overlayView.flushPendingAnnotationForExport()

        let config = AppCoordinatorShared.coordinator?.settings.redactionConfig ?? .default
        if config.enabledBuiltInKinds.isEmpty && config.customKeywords.isEmpty && config.customRegexPatterns.isEmpty {
            CaptureToast.show(message: "未启用任何自动脱敏规则，请在设置中开启", status: .warn)
            return
        }

        isAutoRedacting = true
        toolbar?.setAutoRedactBusy(true)
        let baseImage = session.baseImage
        let canvasSize = session.selectionGlobal.size
        let epoch = overlaySessionEpoch

        Task { @MainActor [weak self] in
            defer {
                self?.isAutoRedacting = false
                self?.toolbar?.setAutoRedactBusy(false)
            }
            let regions = (try? await recognizer.detectSensitiveRegions(baseImage, config: config)) ?? []
            guard let self, self.overlaySessionEpoch == epoch, let liveSession = self.editorSession else { return }

            let existingMosaics: [CGRect] = liveSession.store.annotations.compactMap { ann in
                if case .mosaic(let r) = ann.shape { return r }
                return nil
            }

            var newItems: [AnnotationModel] = []
            var flashRects: [CGRect] = []
            let mosaicStroke = max(3.5, liveSession.strokeWidth)

            for region in regions {
                let rect = SensitiveTextDetector.localRect(
                    fromNormalizedTopLeft: region.normalizedRect,
                    canvasSize: canvasSize
                )
                guard rect.width >= 4, rect.height >= 4 else { continue }
                let alreadyCovered = existingMosaics.contains {
                    SensitiveTextDetector.overlapRatio(rect, $0) >= 0.65
                } || flashRects.contains {
                    SensitiveTextDetector.overlapRatio(rect, $0) >= 0.65
                }
                if alreadyCovered { continue }

                newItems.append(AnnotationModel(
                    shape: .mosaic(rect),
                    colorIndex: liveSession.colorIndex,
                    strokeWidth: mosaicStroke,
                    text: nil,
                    index: nil,
                    isAutoRedacted: true,
                    // 智能一键脱敏自动使用当前所选风格（像素 / 模糊）
                    redactStyle: liveSession.redactStyle
                ))
                flashRects.append(rect)
            }

            if !newItems.isEmpty {
                liveSession.store.addBatch(newItems)
                self.toolbar?.refreshSelectionState()
                self.editorWindow()?.overlayView.flashAutoRedactRects(flashRects)
                self.editorWindow()?.overlayView.showEditorToast("已自动脱敏 \(newItems.count) 处 · 单击可取消")
                Log.event(.editor, "redact.applied", [
                    "added": "\(newItems.count)",
                    "detected": "\(regions.count)",
                ])
            } else if !regions.isEmpty {
                self.editorWindow()?.overlayView.showEditorToast("敏感信息已全部脱敏")
            } else {
                self.editorWindow()?.overlayView.showEditorToast("未检测到敏感信息")
            }
        }
    }

    // MARK: - OCR / 贴图（端口驱动）

    private func resolveCaptureContext(
        forGlobalRect rect: CGRect,
        fallbackApp: NSRunningApplication? = nil
    ) -> (sourceApp: String?, sourceBundleID: String?, windowTitle: String?) {
        WindowLocator.captureContext(
            forGlobalRect: rect,
            fallbackApp: fallbackApp ?? previousApp
        )
    }

    private func makeHistoryMetadata(
        for session: EditorSession,
        context: (sourceApp: String?, sourceBundleID: String?, windowTitle: String?)? = nil
    ) -> HistoryCaptureMetadata {
        let ctx = context ?? resolveCaptureContext(forGlobalRect: session.selectionGlobal)
        return HistoryCaptureMetadata(
            sourceApp: ctx.sourceApp,
            sourceBundleID: ctx.sourceBundleID,
            windowTitle: ctx.windowTitle,
            baseImage: session.baseImage,
            canvasSize: session.selectionGlobal.size,
            annotations: session.store.annotations,
            strokeWidth: session.strokeWidth
        )
    }

    /// 取字 / 截图翻译：结构化识别当前合成图（文字 / 二维码 / Markdown 表格）→ 浮层展示（`autoTranslate: true` 时打开即离线翻译）
    private func runOCR(autoTranslate: Bool = false) {
        guard let session = editorSession else { return }
        editorWindow()?.overlayView.flushPendingAnnotationForExport()
        let image = session.renderFinalImage()
        let rect = session.selectionGlobal
        let screen = session.screen
        let recognizer = AppCoordinatorShared.deps?.textRecognizer
        let history = AppCoordinatorShared.deps?.history
        history?.record(image, metadata: makeHistoryMetadata(for: session))
        Log.event(.ocr, "ocr.start", [
            "pxW": "\(image.width)",
            "pxH": "\(image.height)",
            "autoTranslate": autoTranslate ? "1" : "0",
        ])
        Task { @MainActor in
            guard let recognizer else { return }
            let result = (try? await recognizer.recognizeStructured(image))
                ?? StructuredOCRResult(
                    plainText: "",
                    qrCodes: [],
                    markdownTable: nil,
                    tableRowCount: 0,
                    tableColumnCount: 0
                )
            let toolbarRect = (self.toolbar?.isVisible == true) ? self.toolbar?.visibleBarFrameGlobal : nil
            OCRResultPanel.present(
                result: result,
                nearGlobalRect: rect,
                on: screen,
                avoidRect: toolbarRect,
                autoTranslate: autoTranslate
            )
            restoreEditorFocusAfterOCRPanelCloses()
            Log.event(.ocr, "ocr.present", [
                "chars": "\(result.plainText.count)",
                "qrs": "\(result.qrCodes.count)",
                "table": result.markdownTable != nil ? "\(result.tableRowCount)x\(result.tableColumnCount)" : "none",
                "autoTranslate": autoTranslate ? "1" : "0",
            ])
        }
    }

    /// OCR 浮层 makeKey 会拿走编辑器的键盘焦点；浮层关闭（Enter 复制/Esc/orderOut）后
    /// 必须把 key 还给编辑画布，否则随后的 Enter 复制可能失效。
    /// ⚠️ OCR 面板 close() 走 orderOut，不触发 willCloseNotification（只在 NSWindow.close()
    /// 才发），所以监听 didResignKey + isVisible 判断「面板真的收走了」。
    private var ocrCloseObserver: Any?

    private func restoreEditorFocusAfterOCRPanelCloses() {
        ocrCloseObserver.map { NotificationCenter.default.removeObserver($0) }
        ocrCloseObserver = nil
        guard let editorWin = editorWindow() else { return }
        guard let ocrPanel = NSApp.keyWindow, ocrPanel !== editorWin else {
            Log.event(.editor, "editor.focus.ocrNoPanel")
            return
        }
        ocrCloseObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didResignKeyNotification, object: ocrPanel, queue: .main
        ) { [weak self, weak ocrPanel] _ in
            MainActor.assumeIsolated {
                // 只有面板真正收走（orderOut / close）时才把焦点还给编辑器；
                // 面板只是暂时失去 key（如用户点了别的窗口）不动作
                guard let panel = ocrPanel, !panel.isVisible else { return }
                guard let self, let win = self.editorWindow() else { return }
                self.ocrCloseObserver.map { NotificationCenter.default.removeObserver($0) }
                self.ocrCloseObserver = nil
                win.makeKeyAndOrderFront(nil)
                _ = win.makeFirstResponder(win.overlayView)
                Log.event(.editor, "editor.focus.restored", [
                    "keyWin": "\(win.isKeyWindow)", "from": "ocr.close",
                ])
            }
        }
    }

    /// 贴图：把当前合成图钉在屏幕上
    private func pinCurrentImage() {
        guard let session = editorSession else { return }
        editorWindow()?.overlayView.flushPendingAnnotationForExport()
        let image = session.renderFinalImage()
        let rect = toolbarAnchorRectGlobal(for: session)
        AppCoordinatorShared.deps?.history.record(image, metadata: makeHistoryMetadata(for: session))
        PinWindowController.recordExternalFrontmostApp(previousApp)
        let pinned = PinWindowController.pin(image, atGlobalRect: rect, on: session.screen)
        CaptureSoundPlayer.play()
        Log.event(.pin, "pin.wire", ["pxW": "\(image.width)", "pxH": "\(image.height)"])
        let completion = self.completion
        end(restorePreviousApp: false, restoreSettingsFocus: false)
        self.completion = nil
        completion?(.cancelled)
        pinned.focusWindow()
    }

    // MARK: - 智能框选 · 悬停直达（O 取字 / P 贴图，不进编辑态）

    /// 直达动作取图：窗口候选优先 SCK 单窗口截取（被遮挡也正确），
    /// 其余一律先本地裁冻结帧（0ms、所见=所得），最后才兜底实时区域截屏。
    private func captureImageForSmartDirect(
        rect: CGRect,
        on screen: NSScreen,
        windowID: CGWindowID?
    ) async -> CGImage? {
        if let windowID {
            do {
                return try await SCKCapture.shared.captureWindow(windowID: windowID)
            } catch {
                Log.error(.capture, "capture.window.fail", [
                    "err": "\(error.localizedDescription)", "src": "smart.direct",
                ])
                // 回退：冻结帧本地裁剪（窗口被遮挡时会截到遮挡物，但至少有结果）
            }
        }
        if let frozen = cropFrozenImage(selection: rect, screen: screen) { return frozen }
        return try? await CaptureService.captureRegion(rect, on: screen)
    }

    /// 直达动作的历史元数据：没有编辑会话、也没有标注层，只留原图与来源 App
    private func makeSmartDirectHistoryMetadata(for image: CGImage, rect: CGRect) -> HistoryCaptureMetadata {
        let ctx = resolveCaptureContext(forGlobalRect: rect)
        return HistoryCaptureMetadata(
            sourceApp: ctx.sourceApp,
            sourceBundleID: ctx.sourceBundleID,
            windowTitle: ctx.windowTitle,
            baseImage: image,
            canvasSize: rect.size,
            annotations: [],
            strokeWidth: 2
        )
    }

    /// 弹出 AI 宿主/档位切换选单（编辑态 ⌥⌘↵ 共用）
    func presentAIContextMenu() {
        toolbar?.presentAIContextMenu()
    }

    /// 编辑器一键发给 AI：合成图记历史 → 不回弹旧 App 焦点收遮罩 → 交由 AppCoordinator 瘦身并直推
    func performSendToAI(tier: AIImageQualityTier? = nil, pinnedBundleID: String? = nil) {
        guard let session = editorSession else { return }
        editorWindow()?.overlayView.flushPendingAnnotationForExport()
        let image = session.renderFinalImage()
        AppCoordinatorShared.deps?.history.record(image, metadata: makeHistoryMetadata(for: session))
        CaptureSoundPlayer.play()
        Log.event(.editor, "editor.sendToAI", [
            "pxW": "\(image.width)",
            "pxH": "\(image.height)",
        ])
        let completion = self.completion
        end(restorePreviousApp: false, restoreSettingsFocus: false)
        self.completion = nil
        didHandOffToAI = true
        completion?(.cancelled)
        AppCoordinatorShared.coordinator?.deliverImagesToAI(
            [image],
            tier: tier,
            supplementaryText: nil,
            pinnedBundleID: pinnedBundleID,
            expectHistoryPNGMatch: true
        )
    }

    /// 悬停智能框按 ⌘↵：0ms 裁冻结帧 → 收起遮罩 → 直接按 AI 预算瘦身并推送给栈顶 Agent
    func performSmartDirectSendToAI(rect: CGRect, on screen: NSScreen, windowID: CGWindowID?) {
        stopCursorScreenFollow()
        Log.event(.overlay, "overlay.smart.directSendToAI", [
            "rect": "\(Int(rect.minX)),\(Int(rect.minY)),\(Int(rect.width)),\(Int(rect.height))",
            "windowID": windowID.map(String.init) ?? "none",
        ])
        if windowID == nil, let frozen = cropFrozenImage(selection: rect, screen: screen) {
            finishSmartDirectSendToAI(image: frozen, rect: rect)
            return
        }
        let epoch = overlaySessionEpoch
        Task { @MainActor [weak self] in
            guard let self else { return }
            guard let image = await self.captureImageForSmartDirect(rect: rect, on: screen, windowID: windowID) else {
                Log.error(.overlay, "overlay.smart.directSendToAI.noImage", ["windowID": windowID.map(String.init) ?? "none"])
                return
            }
            guard self.overlaySessionEpoch == epoch else { return }
            self.finishSmartDirectSendToAI(image: image, rect: rect)
        }
    }

    private func finishSmartDirectSendToAI(image: CGImage, rect: CGRect) {
        let metadata = makeSmartDirectHistoryMetadata(for: image, rect: rect)
        let completion = self.completion
        end(restorePreviousApp: false, restoreSettingsFocus: false)
        CaptureSoundPlayer.play()
        AppCoordinatorShared.deps?.history.record(image, metadata: metadata)
        Log.event(.overlay, "overlay.smart.directSendToAI.wire", [
            "pxW": "\(image.width)", "pxH": "\(image.height)",
        ])
        self.completion = nil
        didHandOffToAI = true
        completion?(.cancelled)
        AppCoordinatorShared.coordinator?.deliverImagesToAI([image], expectHistoryPNGMatch: true)
    }

    /// 悬停智能框按贴图键：0ms 裁冻结帧 → 立刻收起遮罩 → 贴图上屏（不进编辑态、不闪工具栏）
    func performSmartDirectPin(rect: CGRect, on screen: NSScreen, windowID: CGWindowID?) {
        stopCursorScreenFollow()
        Log.event(.overlay, "overlay.smart.directPin", [
            "rect": "\(Int(rect.minX)),\(Int(rect.minY)),\(Int(rect.width)),\(Int(rect.height))",
            "windowID": windowID.map(String.init) ?? "none",
        ])
        // ⚠️ 必须先拿到 baseImage 再 end()：end() 之后会话状态就作废了
        if windowID == nil, let frozen = cropFrozenImage(selection: rect, screen: screen) {
            finishSmartDirectPin(image: frozen, rect: rect, on: screen)
            return
        }
        let epoch = overlaySessionEpoch
        Task { @MainActor [weak self] in
            guard let self else { return }
            guard let image = await self.captureImageForSmartDirect(rect: rect, on: screen, windowID: windowID) else {
                Log.error(.overlay, "overlay.smart.directPin.noImage", ["windowID": windowID.map(String.init) ?? "none"])
                return
            }
            // 取图期间会话已被 Esc/新截图接管：丢弃迟到结果，绝不拿旧帧去贴图
            guard self.overlaySessionEpoch == epoch else { return }
            self.finishSmartDirectPin(image: image, rect: rect, on: screen)
        }
    }

    private func finishSmartDirectPin(image: CGImage, rect: CGRect, on screen: NSScreen) {
        let metadata = makeSmartDirectHistoryMetadata(for: image, rect: rect)
        PinWindowController.recordExternalFrontmostApp(previousApp)
        let completion = self.completion
        // 先裁图已完成，这里放心收遮罩；焦点暂不切走（贴图要立刻上屏，且避免闪切）
        end(restorePreviousApp: false, restoreSettingsFocus: false)
        let pinned = PinWindowController.pin(image, atGlobalRect: rect, on: screen)
        CaptureSoundPlayer.play()
        AppCoordinatorShared.deps?.history.record(image, metadata: metadata)
        Log.event(.pin, "pin.wire", [
            "pxW": "\(image.width)", "pxH": "\(image.height)", "src": "smart.direct",
        ])
        self.completion = nil
        completion?(.cancelled)   // 唯一出口：AppCoordinator 靠它回到 .idle
        // 贴图上屏后直接持有 key 焦点以即时响应 ⌘W / Esc / T / E / ⌘C，关闭贴图后再自动归还给 lastExternalApp
        pinned.focusWindow()
    }

    /// 悬停智能框按取字键：0ms 裁冻结帧 → 立刻收遮罩（用户立刻看到原画面）
    /// → 异步结构化识别 → 浮层锚在候选旁；浮层关闭后再把焦点还给原 App
    func performSmartDirectOCR(rect: CGRect, on screen: NSScreen, windowID: CGWindowID?) {
        stopCursorScreenFollow()
        Log.event(.overlay, "overlay.smart.directOCR", [
            "rect": "\(Int(rect.minX)),\(Int(rect.minY)),\(Int(rect.width)),\(Int(rect.height))",
            "windowID": windowID.map(String.init) ?? "none",
        ])
        // ⚠️ 必须先拿到 baseImage 再 end()：end() 之后会话状态就作废了
        if windowID == nil, let frozen = cropFrozenImage(selection: rect, screen: screen) {
            finishSmartDirectOCR(image: frozen, rect: rect, on: screen)
            return
        }
        let epoch = overlaySessionEpoch
        Task { @MainActor [weak self] in
            guard let self else { return }
            guard let image = await self.captureImageForSmartDirect(rect: rect, on: screen, windowID: windowID) else {
                Log.error(.overlay, "overlay.smart.directOCR.noImage", ["windowID": windowID.map(String.init) ?? "none"])
                return
            }
            // 取图期间会话已被 Esc/新截图接管：丢弃迟到结果，绝不拿旧帧去取字
            guard self.overlaySessionEpoch == epoch else { return }
            self.finishSmartDirectOCR(image: image, rect: rect, on: screen)
        }
    }

    private func finishSmartDirectOCR(image: CGImage, rect: CGRect, on screen: NSScreen) {
        let metadata = makeSmartDirectHistoryMetadata(for: image, rect: rect)
        let completion = self.completion
        // 先裁图已完成，这里放心收遮罩（浮层不需要遮罩与工具栏）
        end(restorePreviousApp: false, restoreSettingsFocus: false)
        AppCoordinatorShared.deps?.history.record(image, metadata: metadata)
        Log.event(.ocr, "ocr.start", [
            "pxW": "\(image.width)", "pxH": "\(image.height)", "src": "smart.direct",
        ])
        self.completion = nil
        completion?(.cancelled)   // 唯一出口：AppCoordinator 靠它回到 .idle
        guard let recognizer = AppCoordinatorShared.deps?.textRecognizer else {
            restoreFocusRobust()
            return
        }
        Task { @MainActor [weak self] in
            let result = (try? await recognizer.recognizeStructured(image))
                ?? StructuredOCRResult(
                    plainText: "",
                    qrCodes: [],
                    markdownTable: nil,
                    tableRowCount: 0,
                    tableColumnCount: 0
                )
            guard let self else { return }
            // 直达取字没有工具栏，无避让矩形（`avoidRect: nil`）
            OCRResultPanel.present(result: result, nearGlobalRect: rect, on: screen, avoidRect: nil)
            self.restoreFocusAfterSmartDirectOCRPanelCloses()
            Log.event(.ocr, "ocr.present", [
                "chars": "\(result.plainText.count)",
                "qrs": "\(result.qrCodes.count)",
                "table": result.markdownTable != nil ? "\(result.tableRowCount)x\(result.tableColumnCount)" : "none",
                "src": "smart.direct",
            ])
        }
    }

    /// 直达取字的浮层关闭监听（`end()` 已把事件循环还给原 App 但不抢焦点）：
    /// 浮层收走后把键盘焦点优雅还给原 App，而不是让 App 挂着激活却无 key 窗口。
    private var smartDirectOCRCloseObserver: Any?

    private func restoreFocusAfterSmartDirectOCRPanelCloses() {
        smartDirectOCRCloseObserver.map { NotificationCenter.default.removeObserver($0) }
        smartDirectOCRCloseObserver = nil
        guard let panel = NSApp.keyWindow, panel !== editorWindow() else {
            Log.event(.overlay, "overlay.smart.directOCR.noPanel")
            restoreFocusRobust()
            return
        }
        // 会话代际快照：取字浮层开着时用户又按 F1 开新截图 ⇒ 旧回调必须失效，
        // 否则会把焦点从新会话的遮罩窗抢走
        let epoch = overlaySessionEpoch
        smartDirectOCRCloseObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didResignKeyNotification, object: panel, queue: .main
        ) { [weak self, weak panel] _ in
            MainActor.assumeIsolated {
                // 面板只是暂时失去 key（用户点了别的窗口）不动作；真的收走了才归还焦点
                guard let panel, !panel.isVisible else { return }
                guard let self, self.overlaySessionEpoch == epoch else { return }
                self.smartDirectOCRCloseObserver.map { NotificationCenter.default.removeObserver($0) }
                self.smartDirectOCRCloseObserver = nil
                self.restoreFocusRobust()
            }
        }
    }

    /// 工具栏可见性切换（快捷键 H 走这里）
    func toggleToolbarVisibility() {
        toolbarAction(.toggleVisibility)
    }

    // MARK: - 滚动截图（编辑态 S / 工具栏按钮入口；场景 06 规格）

    /// 编辑态进采集态：保留标注会话（Esc 取消要回标注态），工具栏退场，
    /// 覆盖层切滚动模式（区域 outline + 光晕脉动 + 采集 HUD）。
    /// 用户手动滚动下层内容（覆盖层 ignoresMouseEvents 穿透），控制器周期采样。
    func beginScrollCapture() {
        guard editorSession != nil,
              scrollController == nil,
              let rect = selectionRectGlobal,
              let screen = selectionScreen else {
            Log.error(.scroll, "scroll.enter.guard", [
                "hasSession": "\(editorSession != nil)",
                "noController": "\(scrollController == nil)",
                "hasRect": "\(selectionRectGlobal != nil)",
                "hasScreen": "\(selectionScreen != nil)",
            ])
            return
        }
        scrollSessionToken += 1
        scrollFrameInFlight = false
        scrollFrameQueue.removeAll()
        scrollPipeline = ScrollStitchPipeline()
        scrollAcceptedCount = 0
        scrollStitchedHeightPx = 0
        scrollViewportHeightPx = max(1, Int(rect.height * screen.backingScaleFactor))
        scrollSelectionRect = rect
        scrollInitialSelection = rect
        scrollScreen = screen
        scrollBottomDetected = false
        scrollWheelEverReceived = false
        scrollConsecutiveSkippedCount = 0
        scrollBarMonitor?.stop()
        scrollBarMonitor = nil
        scrollBoundaryCheckWork?.cancel()
        scrollBoundaryCheckWork = nil
        scrollBoundaryCheckDeadline = 0
        scrollBoundaryArmedEdge = nil
        scrollBoundaryDetector.reset()
        scrollInContainedRegion = false
        scrollEverScrolled = false

        // 编辑态 UI 退场（会话保留；motion.exit 替代 orderOut 直切）
        toolbar?.hideTooltip()
        toolbar?.dismiss()

        let controller = ScrollCaptureController()
        controller.onFrame = { [weak self] frame in self?.handleScrollFrame(frame) }
        controller.onStop = { count in
            Log.event(.scroll, "scroll.stop", ["frames": "\(count)"])
        }
        controller.onError = { [weak self] error in
            guard let self, self.scrollController != nil else { return }
            CaptureToast.show(message: "滚动截图采集中断：\(error.localizedDescription)", status: .warn)
            self.teardownScrollSession(restoreFrozenBackdrop: true)
            self.scrollSelectionRect = nil
            self.scrollScreen = nil
            self.restoreEditorAfterScrollAbort()
        }
        // 仅当设置窗原本就在前台（或侧边可见）且选区确实落在设置窗上时才请回入镜；
        // 设置窗开在后台被遮挡或不在选区内时绝不把它唤到台前。
        var includedOwnWindowIDs: Set<CGWindowID> = []
        if let settingsWinID = revealSettingsForLiveCaptureIfNeeded(targetRects: [rect]) {
            includedOwnWindowIDs.insert(settingsWinID)
            settingsRestoredForScroll = true
        }

        do {
            try controller.start(region: rect, includedOwnWindowIDs: includedOwnWindowIDs)
            scrollController = controller
            registerScrollHotKeys()
            installScrollWheelMonitor()
            let inProcessProvider: (@MainActor () -> Double?)? = settingsRestoredForScroll
                ? { @MainActor in SettingsWindowController.shared.activeScrollNormalizedProgress(forGlobalRect: rect) }
                : nil
            let barMonitor = ScrollBarProgressMonitor(
                regionGlobal: rect,
                inProcessProgressProvider: inProcessProvider
            )
            let scrollToken = scrollSessionToken
            barMonitor.onSample = { [weak self] progress, timestamp in
                guard let self,
                      self.scrollSessionToken == scrollToken,
                      self.scrollController != nil else { return }
                let queueDrained = !self.scrollFrameInFlight && self.scrollFrameQueue.isEmpty
                let decision = self.scrollBoundaryDetector.recordScrollbar(
                    ScrollScrollbarSample(timestamp: timestamp, normalizedValue: progress),
                    queueDrained: queueDrained
                )
                self.applyScrollBoundaryDecision(decision)
            }
            barMonitor.start()
            scrollBarMonitor = barMonitor
            // 编辑窗口切滚动模式（区域 outline + 光晕脉动；滚动事件穿透下层；采集框固定在真实视口 rect）
            for window in windows where window.owningScreen == screen {
                window.enterScrollMode()
            }
            // 采集 HUD 全程驻留（SCK 已按进程级排除 Snapcut 自身窗口，不会入镜）
            let hud = ScrollCaptureHUDPanel()
            hud.show(below: rect, on: screen)
            hud.update(state: .waiting)
            scrollHUD = hud
            Log.event(.scroll, "scroll.enter", ["rect": "\(Int(rect.width))x\(Int(rect.height))"])
        } catch {
            Log.error(.scroll, "scroll.begin.fail", ["err": error.localizedDescription])
            CaptureToast.show(message: "滚动截图启动失败：\(error.localizedDescription)", status: .warn)
            // reviewer 补丁 D：工具栏/焦点在 try 前已退场——不还原则编辑器
            // 只剩蒙层无 UI（残态僵死）。回滚：清滚动状态 + 恢复工具栏与焦点
            teardownScrollSession(restoreFrozenBackdrop: true)
            scrollSelectionRect = nil
            scrollScreen = nil
            restoreEditorAfterScrollAbort()
        }
    }

    private func restoreEditorAfterScrollAbort() {
        guard let session = editorSession else { return }
        ensureActivation(reason: "scroll.abort")
        if let win = editorWindow() {
            win.makeKeyAndOrderFront(nil)
            _ = win.makeFirstResponder(win.overlayView)
        }
        if session.toolbarVisible {
            toolbar?.place(below: toolbarAnchorRectGlobal(for: session))
            toolbar?.orderFrontRegardless()
        }
    }

    /// 采集态收尾热键：editorHotkeys["scroll"]（默认 s，可自定义/清空）+ Enter 兕底。
    /// ⚠️ 热键活到 compose 完/失败为止（unregister 挪到 enterEditorAfterScroll /
    /// teardownScrollSession）——compose 是 stop 之后的异步窗口期（卡 10s 病例），
    /// stop 时就撤会让用户在整个 compose 期按 Enter/Esc 全无反应。
    /// compose 期间（isScrollComposing）S/Enter/Esc 一律吞掉：Enter=手动收尾只在
    /// 采集态有效；此时 editorSession 还挂着旧底图，任何收尾/取消动作都会把
    /// 合成结果弄丢（病例：scroll.compose.begin 后 editor.hotkey done → noSession）。
    private func registerScrollHotKeys() {
        unregisterScrollHotKeys()
        let center = CarbonHotKeyCenter.shared
        let settings = AppCoordinatorShared.coordinator?.settings ?? AppSettings.defaultSettings
        let combo = settings.editorHotkey(for: "scroll")
        let scrollSpec: HotkeySpec? = !combo.isEmpty ? HotkeySpec.parse(combo, allowBare: true) : nil
        if let spec = scrollSpec {
            scrollFinishHotKey = center.register(
                keyCode: Int(spec.keyCode), modifiers: EditorKeyRouter.nsEventFlags(spec.modifiers)
            ) { [weak self] in self?.finishHotKeyFired() }
        }
        scrollFinishReturnHotKey = center.register(
            keyCode: kVK_Return, modifiers: []
        ) { [weak self] in self?.finishHotKeyFired() }
        scrollKeypadEnterHotKeyID = center.register(
            keyCode: kVK_ANSI_KeypadEnter, modifiers: []
        ) { [weak self] in self?.finishHotKeyFired() }

        let sendCombo = settings.editorHotkey(for: "sendToAI")
        if !sendCombo.isEmpty,
           let sendSpec = HotkeySpec.parse(sendCombo, allowBare: true) {
            let conflictsWithBareReturn = sendSpec.modifiers.isEmpty
                && (Int(sendSpec.keyCode) == kVK_Return || Int(sendSpec.keyCode) == kVK_ANSI_KeypadEnter)
            if !conflictsWithBareReturn && sendSpec != scrollSpec {
                let sendMods = EditorKeyRouter.nsEventFlags(sendSpec.modifiers)
                scrollSendToAIHotKey = center.register(
                    keyCode: Int(sendSpec.keyCode), modifiers: sendMods
                ) { [weak self] in self?.sendToAIHotKeyFired() }
                if Int(sendSpec.keyCode) == kVK_Return {
                    scrollSendToAIKeypadHotKey = center.register(
                        keyCode: kVK_ANSI_KeypadEnter, modifiers: sendMods
                    ) { [weak self] in self?.sendToAIHotKeyFired() }
                }
            }
        }
    }

    /// 收尾热键公共入口：compose 期忽略，采集态手动收尾
    private func finishHotKeyFired() {
        if isScrollComposing {
            Log.event(.scroll, "scroll.composing.ignoreKey", ["key": "enter"])
            return
        }
        finishScrollCapture(mode: .manual)
    }

    /// 滚动采集态直发 AI 热键（默认 ⌘↩）：compose 期忽略，采集态直接走 AI 投递管线
    private func sendToAIHotKeyFired() {
        if isScrollComposing {
            Log.event(.scroll, "scroll.composing.ignoreKey", ["key": "sendToAI"])
            return
        }
        finishScrollCapture(mode: .sendToAI)
    }

    // MARK: 采样帧处理：串行流式增量拼接 + 到底判定

    /// 采样帧串行入口：确保同一时刻仅有一帧进入拼接管线，同时用有界 FIFO 缓冲（上限 24 帧）
    /// 承接 60fps 高速甩屏突发帧，绝不随意覆盖中间重叠帧。
    private func handleScrollFrame(_ frame: CGImage) {
        handleBufferedScrollFrame(
            BufferedScrollFrame(image: frame, capturedAt: CFAbsoluteTimeGetCurrent())
        )
    }

    private func handleBufferedScrollFrame(_ buffered: BufferedScrollFrame) {
        guard scrollController != nil, let pipeline = scrollPipeline else {
            Log.event(.scroll, "scroll.frame.dropAfterStop")
            return
        }
        if scrollFrameInFlight {
            if scrollFrameQueue.count >= Self.maxBufferedScrollFrames {
                if scrollFrameQueue.count >= 2 {
                    scrollFrameQueue.remove(at: 1)
                } else {
                    scrollFrameQueue.removeFirst()
                }
            }
            scrollFrameQueue.append(buffered)
            return
        }
        scrollFrameInFlight = true
        let token = scrollSessionToken
        let frame = buffered.image
        let capturedAt = buffered.capturedAt
        Task.detached(priority: .userInitiated) { [weak self] in
            let outcome = await pipeline.push(frame)
            await MainActor.run {
                guard let self else { return }
                self.scrollFrameInFlight = false
                guard token == self.scrollSessionToken, self.scrollController != nil else {
                    self.scrollFrameQueue.removeAll()
                    return
                }
                self.applyScrollStepOutcome(outcome, capturedAt: capturedAt)
                if !self.scrollFrameQueue.isEmpty {
                    let next = self.scrollFrameQueue.removeFirst()
                    self.handleBufferedScrollFrame(next)
                }
            }
        }
    }

    private func currentHUDState() -> ScrollCaptureHUDPanel.State {
        guard scrollEverScrolled else { return .waiting }
        let screens = Double(scrollStitchedHeightPx) / Double(max(1, scrollViewportHeightPx))
        if scrollInContainedRegion {
            return .contained(screens: screens, heightPx: scrollStitchedHeightPx)
        }
        return .capturing(screens: screens, heightPx: scrollStitchedHeightPx)
    }

    private func applyScrollBoundaryDecision(_ decision: ScrollBoundaryDecision) {
        switch decision {
        case .none:
            scrollBoundaryCheckWork?.cancel()
            scrollBoundaryCheckWork = nil
            scrollBoundaryCheckDeadline = 0
            scrollBoundaryArmedEdge = nil

        case .pending(let edge, let nextCheckIn):
            if scrollBoundaryArmedEdge != edge {
                scrollBoundaryArmedEdge = edge
                var fields = scrollBoundaryDetector.diagnosticFields(at: CFAbsoluteTimeGetCurrent())
                fields["edge"] = edge.rawValue
                Log.event(.scroll, "scroll.bottom.wallArm", fields)
            }
            scheduleScrollBoundaryCheck(after: nextCheckIn)

        case .reached(let edge, let reason):
            scrollBoundaryCheckWork?.cancel()
            scrollBoundaryCheckWork = nil
            scrollBoundaryCheckDeadline = 0
            scrollBoundaryArmedEdge = nil
            detectScrollBottom(isTop: edge == .top, reason: reason.rawValue)

        case .revoke:
            scrollBoundaryCheckWork?.cancel()
            scrollBoundaryCheckWork = nil
            scrollBoundaryCheckDeadline = 0
            scrollBoundaryArmedEdge = nil
            revokeBottomIfNeeded()
        }
    }

    private func scheduleScrollBoundaryCheck(after delay: TimeInterval) {
        let clampedDelay = max(0.02, delay)
        let now = CFAbsoluteTimeGetCurrent()
        let desiredDeadline = now + clampedDelay
        if scrollBoundaryCheckWork != nil, desiredDeadline >= scrollBoundaryCheckDeadline - 0.01 {
            return
        }
        scrollBoundaryCheckWork?.cancel()
        scrollBoundaryCheckDeadline = desiredDeadline
        let token = scrollSessionToken
        let work = DispatchWorkItem { [weak self] in
            guard let self,
                  self.scrollSessionToken == token,
                  self.scrollController != nil
            else {
                return
            }
            self.scrollBoundaryCheckWork = nil
            self.scrollBoundaryCheckDeadline = 0
            let queueDrained = !self.scrollFrameInFlight && self.scrollFrameQueue.isEmpty
            let decision = self.scrollBoundaryDetector.evaluate(
                at: CFAbsoluteTimeGetCurrent(),
                queueDrained: queueDrained
            )
            self.applyScrollBoundaryDecision(decision)
        }
        scrollBoundaryCheckWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + clampedDelay, execute: work)
    }

    private func applyScrollStepOutcome(_ outcome: ScrollStitchPipeline.StepOutcome, capturedAt: CFAbsoluteTime) {
        scrollAcceptedCount = outcome.frameCount
        scrollStitchedHeightPx = outcome.canvasHeight
        if outcome.viewportHeight > 0 {
            scrollViewportHeightPx = outcome.viewportHeight
        }
        scrollEverScrolled = outcome.hasScrolled

        let frameKind: ScrollFrameKind
        switch outcome.status {
        case .firstFrame:
            frameKind = .firstFrame
        case .appended(let growthRows, _):
            frameKind = .appended(growthRows: growthRows)
        case .prepended(let growthRows, _):
            frameKind = .prepended(growthRows: growthRows)
        case .staticFrame:
            frameKind = .staticFrame
        case .contained(let positionY, _):
            frameKind = .contained(positionY: positionY)
        case .skipped:
            frameKind = .skipped
        }

        let observation = ScrollFrameObservation(
            capturedAt: capturedAt,
            processedAt: CFAbsoluteTimeGetCurrent(),
            kind: frameKind,
            viewportPosition: outcome.viewportPosition,
            maxViewportPosition: outcome.maxViewportPosition,
            viewportHeight: outcome.viewportHeight,
            hasScrolled: outcome.hasScrolled,
            queueDrained: !scrollFrameInFlight && scrollFrameQueue.isEmpty
        )
        let wasCalibrated = scrollBoundaryDetector.downSignCalibrated
        let decision = scrollBoundaryDetector.recordFrame(observation)
        if !wasCalibrated && scrollBoundaryDetector.downSignCalibrated {
            Log.event(.scroll, "scroll.wheel.calibrated", [
                "downSign": "\(Int(scrollBoundaryDetector.downSign))",
                "via": scrollBoundaryDetector.lastCalibrationVia ?? "?",
            ])
        }

        switch outcome.status {
        case .firstFrame:
            scrollConsecutiveSkippedCount = 0
            scrollInContainedRegion = false
            Log.event(.scroll, "scroll.frame.n", [
                "n": "1", "pxH": "\(outcome.canvasHeight)", "prepMs": "\(outcome.prepMs)",
            ])
            scrollHUD?.update(state: .waiting)

        case .staticFrame:
            scrollConsecutiveSkippedCount = 0

        case .skipped:
            scrollConsecutiveSkippedCount += 1
            var fields: [String: String] = [
                "afterN": "\(outcome.frameCount)",
                "consec": "\(scrollConsecutiveSkippedCount)",
                "prepMs": "\(outcome.prepMs)",
                "estMs": "\(outcome.estMs)",
            ]
            if let est = outcome.estimate {
                fields["dy"] = "\(est.dy)"
                fields["conf"] = String(format: "%.2f", est.confidence)
                fields["tex"] = "\(est.texturedTiles)"
                fields["mov"] = "\(est.movingTiles)"
                fields["err"] = String(format: "%.3f", est.preciseError)
            }
            Log.event(.scroll, "scroll.frame.skipNoOverlap", fields)
            if scrollWheelEverReceived && scrollConsecutiveSkippedCount >= 2 {
                scrollHUD?.update(state: .dropped)
                scrollDroppedHintWork?.cancel()
                let w = DispatchWorkItem { [weak self] in
                    guard let self, self.scrollController != nil else { return }
                    self.scrollHUD?.update(state: self.currentHUDState())
                }
                scrollDroppedHintWork = w
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.2, execute: w)
            }

        case .appended(let growthRows, let totalHeight):
            scrollConsecutiveSkippedCount = 0
            scrollInContainedRegion = false
            Log.event(.scroll, "scroll.frame.n", [
                "n": "\(outcome.frameCount)",
                "pxH": "\(totalHeight)",
                "growth": "\(growthRows)",
                "prepMs": "\(outcome.prepMs)",
                "estMs": "\(outcome.estMs)",
                "conf": String(format: "%.2f", outcome.estimate?.confidence ?? 0),
                "err": String(format: "%.3f", outcome.estimate?.preciseError ?? 0),
            ])
            scrollHUD?.update(state: currentHUDState())
            scrollHUD?.pulseOnGrowth()

        case .prepended(let growthRows, let totalHeight):
            scrollConsecutiveSkippedCount = 0
            scrollInContainedRegion = false
            Log.event(.scroll, "scroll.frame.n", [
                "n": "\(outcome.frameCount)",
                "pxH": "\(totalHeight)",
                "growth": "\(growthRows)",
                "dir": "up",
                "prepMs": "\(outcome.prepMs)",
                "estMs": "\(outcome.estMs)",
            ])
            scrollHUD?.update(state: currentHUDState())
            scrollHUD?.pulseOnGrowth()

        case .contained(let positionY, let totalHeight):
            scrollConsecutiveSkippedCount = 0
            if !scrollBoundaryDetector.isSuppressingContainedHUD {
                scrollInContainedRegion = true
                Log.event(.scroll, "scroll.frame.contained", [
                    "posY": "\(positionY)",
                    "maxPosY": "\(outcome.maxViewportPosition)",
                    "pxH": "\(totalHeight)",
                    "prepMs": "\(outcome.prepMs)",
                    "estMs": "\(outcome.estMs)",
                ])
                scrollHUD?.update(state: currentHUDState())
            }
        }

        applyScrollBoundaryDecision(decision)
        scrollBarMonitor?.requestSample()
    }

    private func revokeBottomIfNeeded() {
        if scrollBottomDetected {
            scrollBottomWork?.cancel()
            scrollBottomWork = nil
            for window in windows where window.owningScreen == scrollScreen {
                window.clearScrollBottomReached()
            }
            scrollHUD?.setCapturingState()
            Log.event(.scroll, "scroll.bottom.revoked", [:])
        }
        scrollBottomDetected = false
    }

    /// 到底/到顶：底缘 2pt 绿条 + HUD 切确认态 + 0.6s 后自动合成（无需用户动作）。
    private func detectScrollBottom(isTop: Bool = false, reason: String = "wallPush") {
        guard !scrollBottomDetected else { return }
        guard scrollEverScrolled else {
            Log.event(.scroll, "scroll.bottom.skipNoScroll")
            return
        }
        scrollBottomDetected = true
        Log.event(.scroll, "scroll.bottom.detected", [
            "edge": isTop ? "top" : "bottom",
            "reason": reason,
            "frames": "\(scrollAcceptedCount)",
            "pxH": "\(scrollStitchedHeightPx)",
        ])
        for window in windows where window.owningScreen == scrollScreen {
            window.setScrollBottomReached()
        }
        scrollHUD?.setBottomState(isTop: isTop)
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.scrollBottomDetected else { return }
            self.finishScrollCapture(mode: .autoBottom)
        }
        scrollBottomWork = work
        DispatchQueue.main.asyncAfter(
            deadline: .now() + DesignTokens.Scroll.bottomAutoComposeDelay, execute: work
        )
    }

    // MARK: 取消 / 收尾

    /// Esc：直接取消并关闭整个截图会话（不再退回普通框选/编辑面板，一步退出）
    private func cancelScrollCapture() {
        teardownScrollSession()
        scrollSelectionRect = nil
        scrollScreen = nil
        Log.event(.scroll, "scroll.cancel")
        perform(action: .cancel)
    }

    /// OverlayView Esc 驱动：采集态取消并关闭整个截图会话
    func cancelScrollForUser() {
        cancelScrollCapture()
    }

    private enum ScrollFinishMode {
        case manual        // 再按 S / Enter
        case autoBottom    // 到底 0.15s 自动
        case sendToAI      // ⌘↩ 直发 AI
    }

    /// 收尾：0ms 立即撤除前景遮罩，后台静默完成尾帧拼接、历史落盘并分发至长图预览浮卡或 AI 管线
    private func finishScrollCapture(mode: ScrollFinishMode) {
        guard let controller = scrollController, let pipeline = scrollPipeline else { return }
        scrollBottomWork?.cancel()
        scrollBottomWork = nil
        scrollBoundaryCheckWork?.cancel()
        scrollBoundaryCheckWork = nil
        scrollBoundaryCheckDeadline = 0
        scrollBoundaryArmedEdge = nil
        scrollBoundaryDetector.reset()
        scrollDroppedHintWork?.cancel()
        scrollDroppedHintWork = nil
        removeScrollWheelMonitor()
        scrollBarMonitor?.stop()
        scrollBarMonitor = nil
        scrollSessionToken += 1

        let trailingFrames = scrollFrameQueue.map(\.image)
        scrollFrameQueue.removeAll()
        scrollFrameInFlight = false

        let savedViewportHeightPx = scrollViewportHeightPx
        let recordedFrames = scrollAcceptedCount
        let selection = scrollSelectionRect
        let screen = scrollScreen
        let scrollScale = screen.map { max(1, $0.backingScaleFactor) }
        let pinRect = sessionPinRect() ?? selection ?? .zero
        let savedPrevApp = previousApp
        let savedCompletion = self.completion

        controller.stop()
        scrollController = nil
        scrollPipeline = nil
        scrollHUD?.hide()
        scrollHUD = nil
        unregisterScrollHotKeys()
        scrollSelectionRect = nil
        scrollScreen = nil
        scrollInitialSelection = nil
        scrollBottomDetected = false
        scrollConsecutiveSkippedCount = 0
        isScrollComposing = false
        scrollEscForceCount = 0

        guard selection != nil, screen != nil else {
            Log.error(.scroll, "scroll.compose.fail", ["err": "no session geometry"])
            cancelScrollCapture()
            return
        }

        // 绝不先调用 window.exitScrollMode 重绘编辑态「快照框」：直接关闭全部前景覆盖窗并暂不归还焦点，
        // 让屏幕在 0ms 内彻底恢复，随后交由长图浮卡或 deliverImagesToAI 精确控制焦点。
        end(restorePreviousApp: false, restoreSettingsFocus: false)
        self.completion = nil
        savedCompletion?(.cancelled)

        let modeLabel: String
        switch mode {
        case .autoBottom: modeLabel = "auto"
        case .manual: modeLabel = "manual"
        case .sendToAI: modeLabel = "sendToAI"
        }
        Log.event(.scroll, "scroll.compose.begin", [
            "frames": "\(recordedFrames)", "mode": modeLabel,
        ])
        let timeoutNs = UInt64(DesignTokens.Scroll.composeTimeout * 1_000_000_000)
        let composeStart = DispatchTime.now()

        Task { @MainActor in
            enum ComposeOutcome {
                case done(Stitcher.Result)
                case timeout
                case failed(CGImage?)
            }
            let outcome: ComposeOutcome = await withTaskGroup(of: ComposeOutcome.self) { group in
                group.addTask {
                    await Task.detached(priority: .userInitiated) {
                        for frame in trailingFrames {
                            _ = await pipeline.push(frame)
                        }
                        guard await pipeline.hasContent() else {
                            return .failed(nil)
                        }
                        if let result = try? await pipeline.finish() {
                            return .done(result)
                        }
                        let fallback = await pipeline.fallbackFirstFrame()
                        return .failed(fallback)
                    }.value
                }
                group.addTask {
                    try? await Task.sleep(nanoseconds: timeoutNs)
                    return .timeout
                }
                let first = await group.next() ?? ComposeOutcome.timeout
                group.cancelAll()
                return first
            }
            let elapsedMs = Int(
                Double(DispatchTime.now().uptimeNanoseconds - composeStart.uptimeNanoseconds)
                    / 1_000_000
            )

            let finalImage: CGImage?
            let fallbackMessage: String?
            switch outcome {
            case .done(let result):
                Log.event(.scroll, "scroll.compose.done", [
                    "pxW": "\(result.image.width)", "pxH": "\(result.image.height)",
                    "seams": "\(result.seams.count)", "ms": "\(elapsedMs)",
                ])
                finalImage = result.image
                fallbackMessage = nil
            case .timeout:
                Log.error(.scroll, "scroll.compose.fail", [
                    "err": "compose.timeout", "timeoutMs": "\(Int(DesignTokens.Scroll.composeTimeout * 1000))",
                    "ms": "\(elapsedMs)",
                ])
                finalImage = await pipeline.fallbackFirstFrame()
                fallbackMessage = "拼接超时，已回退为单帧"
            case .failed(let fallback):
                Log.error(.scroll, "scroll.compose.fail", [
                    "err": "stitch.noFrames", "ms": "\(elapsedMs)",
                ])
                finalImage = fallback
                fallbackMessage = "滚动拼接未找到重叠内容，已回退为单帧"
            }

            guard let finalImage else {
                if let prev = savedPrevApp,
                   !prev.isTerminated,
                   prev.processIdentifier != NSRunningApplication.current.processIdentifier {
                    _ = prev.activate()
                }
                return
            }

            let ctx = WindowLocator.captureContext(forGlobalRect: pinRect, fallbackApp: savedPrevApp)
            let sourceMeta: HistoryCaptureMetadata? =
                (ctx.sourceApp != nil || ctx.sourceBundleID != nil || ctx.windowTitle != nil)
                ? HistoryCaptureMetadata(
                    sourceApp: ctx.sourceApp,
                    sourceBundleID: ctx.sourceBundleID,
                    windowTitle: ctx.windowTitle
                )
                : nil
            AppCoordinatorShared.deps?.history.record(finalImage, metadata: sourceMeta)

            switch mode {
            case .sendToAI:
                AppCoordinatorShared.coordinator?.deliverImagesToAI(
                    [finalImage],
                    prefix: "sc",
                    expectHistoryPNGMatch: true
                )
            case .manual, .autoBottom:
                AppCoordinatorShared.coordinator?.presentScrollPreview(
                    image: finalImage,
                    scale: scrollScale ?? 2.0,
                    viewportHeightPx: savedViewportHeightPx,
                    sourceApp: ctx.sourceApp,
                    previousApp: savedPrevApp,
                    pinRect: pinRect,
                    preferredScreen: screen,
                    fallbackMessage: fallbackMessage
                )
            }
        }
    }

    /// 滚动前编辑会话的选区（贴图落位用）
    private func sessionPinRect() -> CGRect? {
        editorSession?.selectionGlobal
    }

    /// OverlayView 滚动 HUD 读取（选区全局矩形 / 已抓帧数）
    var scrollSelectionGlobal: CGRect? { scrollSelectionRect }
    var scrollFrameCount: Int { scrollAcceptedCount }

    /// 键盘 Enter / 自测驱动：结束滚动采集（合成长图进标注编辑器）
    func finishScrollForSelfTest() {
        finishScrollCapture(mode: .manual)
    }

    // MARK: - 编辑器内标注落库（OverlayView 手势回调）

    func addAnnotation(_ annotation: AnnotationModel) {
        guard let session = editorSession else { return }
        session.store.add(annotation)
        toolbar?.refreshSelectionState()
        editorWindow()?.overlayView.needsDisplay = true
    }

    func undoAnnotation() { toolbarAction(.undo) }
    func redoAnnotation() { toolbarAction(.redo) }

    /// 热键切工具 / 标注选中态变化后刷新工具栏（含全工具选中态的样式胶囊显隐）
    func refreshToolbar() {
        if let view = editorWindow()?.overlayView {
            toolbar?.annotationSelectionActive = view.shouldShowSelectionPill
            toolbar?.selectedStyle = view.shouldShowSelectionPill ? view.selectedAnnotationStyleContext : nil
            toolbar?.selectedAnnotationGlobalRect = view.shouldShowSelectionPill ? view.selectedAnnotationGlobalRect : nil
        } else {
            toolbar?.annotationSelectionActive = false
            toolbar?.selectedStyle = nil
            toolbar?.selectedAnnotationGlobalRect = nil
        }
        toolbar?.refreshSelectionState()
    }

    /// 编辑画布拖拽标注 / 调整选区期间通知工具栏做碰撞淡隐穿透
    func setEditorCanvasInteractionActive(_ active: Bool) {
        toolbar?.setCanvasDrawingActive(active)
    }

    // MARK: - 导出

    /// 退出截图遮罩但不把焦点还给原 App（用于点击遮罩内链接直接跳往系统设置等外部窗口）
    func cancelWithoutRestoringFocus() {
        Log.event(.overlay, "overlay.cancel", ["restoreFocus": "false"])
        let completion = self.completion
        end(restorePreviousApp: false)
        completion?(.cancelled)
        self.completion = nil
    }

    func perform(action: Action) {
        let settings = AppCoordinatorShared.coordinator?.settings ?? .defaultSettings
        let isPinAfterCopy = honorsAfterCapture && action == .copy && settings.afterCapture == .pin
        let shouldRestorePreviousApp: Bool = switch action {
        case .save:
            false
        case .copy:
            if honorsAfterCapture {
                switch settings.afterCapture {
                case .copy:
                    true
                case .save:
                    settings.filenameStyle != .askEveryTime
                case .pin:
                    false
                }
            } else {
                true
            }
        case .quickSave:
            editorSession != nil && settings.filenameStyle != .askEveryTime
        case .cancel:
            true
        }
        switch action {
        case .cancel:
            Log.event(.overlay, "overlay.cancel")
            lastExportSnapshot = nil
            let completion = self.completion
            end()
            completion?(.cancelled)
            self.completion = nil
        case .copy, .save, .quickSave:
            guard let session = editorSession else {
                // 无编辑会话（还在拖选/确认阶段）：直接按选区导出
                guard let rect = selectionRectGlobal, let screen = selectionScreen else {
                    Log.error(.overlay, "overlay.action.noSelection")
                    let completion = self.completion
                    end()
                    completion?(.cancelled)
                    self.completion = nil
                    return
                }
                lastSelectionGlobal = rect
                lastExportScale = max(1, screen.backingScaleFactor)
                lastExportScreen = screen
                let ctx = resolveCaptureContext(forGlobalRect: rect)
                if isPinAfterCopy {
                    PinWindowController.recordExternalFrontmostApp(previousApp)
                }
                let completion = self.completion
                end(restorePreviousApp: shouldRestorePreviousApp, restoreSettingsFocus: shouldRestorePreviousApp)
                self.completion = nil
                Task {
                    do {
                        let image = try await CaptureService.captureRegion(rect, on: screen)
                        AppCoordinatorShared.deps?.history.record(
                            image,
                            metadata: HistoryCaptureMetadata(
                                sourceApp: ctx.sourceApp,
                                sourceBundleID: ctx.sourceBundleID,
                                windowTitle: ctx.windowTitle,
                                baseImage: image,
                                canvasSize: rect.size,
                                annotations: [],
                                strokeWidth: 2
                            )
                        )
                        switch action {
                        case .copy: completion?(.copy(image))
                        case .save, .quickSave: completion?(.save(image))
                        case .cancel: break
                        }
                    } catch {
                        completion?(.cancelled)
                    }
                }
                return
            }
            // 编辑态：合成导出（编辑器所见 = 导出所得）
            // 病例收口（2026-11-15）：拖拽标注 + 立即导出的 mouseUp/keyDown
            // 竞态——渲染前 flush pending，三个导出点共用同一兜底
            editorWindow()?.overlayView.flushPendingAnnotationForExport()
            let sourceScale = honorsAfterCapture
                ? session.scale
                : max(1, session.screen.backingScaleFactor)
            let ctx = resolveCaptureContext(forGlobalRect: session.selectionGlobal)
            lastExportSnapshot = session.makeExportSnapshot(
                sourceApp: ctx.sourceApp,
                windowTitle: ctx.windowTitle
            )
            lastExportScale = sourceScale
            lastSelectionGlobal = toolbarAnchorRectGlobal(for: session)
            lastExportScreen = session.screen
            let start = DispatchTime.now()
            let finalImage = session.renderFinalImage()
            let elapsedMs = Int(
                Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1_000_000
            )
            Log.event(.editor, "editor.export", [
                "shapes": "\(session.store.annotations.count)",
                "ms": "\(elapsedMs)",
                "pxW": "\(finalImage.width)",
                "pxH": "\(finalImage.height)",
            ])
            AppCoordinatorShared.deps?.history.record(
                finalImage,
                metadata: makeHistoryMetadata(for: session, context: ctx)
            )   // 任何导出都写历史
            if case .quickSave = action {
                let completion = self.completion
                end(restorePreviousApp: shouldRestorePreviousApp, restoreSettingsFocus: shouldRestorePreviousApp)
                self.completion = nil
                completion?(.cancelled)
                AppCoordinatorShared.coordinator?.quickSave(image: finalImage, scale: sourceScale)
                return
            }
            if isPinAfterCopy {
                PinWindowController.recordExternalFrontmostApp(previousApp)
            }
            let completion = self.completion
            end(restorePreviousApp: shouldRestorePreviousApp, restoreSettingsFocus: shouldRestorePreviousApp)
            self.completion = nil
            switch action {
            case .copy: completion?(.copy(finalImage))
            case .save: completion?(.save(finalImage))
            case .quickSave, .cancel: break
            }
        }
    }

    // MARK: - 屏幕录制与 GIF 录制

    /// 从静态编辑器切换进录制准备态：清空静态标注与冻结帧，保留当前选区框并展示录制控制栏
    func beginRecordingFromEditor(format: RecordingFormat) {
        if AppCoordinatorShared.coordinator?.isRecordingExporting == true {
            CaptureToast.show(message: "上一段录屏正在后台导出，请稍候…", status: .warn)
            return
        }
        cancelIdleEviction()
        guard let session = editorSession else { return }
        let rect = session.selectionGlobal
        let screen = session.screen
        OCRResultPanel.dismissIfPresented()
        _ = editorWindow()?.overlayView.cancelActiveTextEditingIfNeeded()
        toolbar?.hideTooltip()
        toolbar?.dismiss()
        editorSession = nil
        frozenImages.removeAll()
        enterRecordingPreparing(format: format, rect: rect, screen: screen)
    }

    private func onlineDisplayDescriptors() -> [DisplayRecordingDescriptor] {
        let screens = NSScreen.screens
        let mainScreen = screens.first
        return screens.compactMap { screen in
            guard let displayID = DisplayRegistry.displayID(of: screen) else { return nil }
            return DisplayRecordingDescriptor(
                displayID: displayID,
                displayName: screen.localizedName,
                frameGlobal: screen.frame,
                backingScale: screen.backingScaleFactor,
                isMain: screen === mainScreen,
                preferDisplayP3: screen.canRepresent(.p3)
            )
        }
    }

    private func buildDualDisplayBarState() -> RecordingControlBar.DualDisplayBarState {
        let descriptors = onlineDisplayDescriptors()
        guard descriptors.count >= 2 else {
            return .unavailable
        }
        let isDual = recordingMultiDisplayLayout != nil
        let selectedSet = Set(recordingSelectedDisplayIDs)
        let items = descriptors.map { d in
            let px = d.nativePixelSize
            return RecordingControlBar.DisplayPickerItem(
                displayID: d.displayID,
                name: d.displayName,
                resolutionText: "\(Int(px.width))×\(Int(px.height))",
                isMain: d.isMain,
                isSelected: selectedSet.contains(d.displayID)
            )
        }
        return RecordingControlBar.DualDisplayBarState(
            isAvailable: true,
            isDualDisplay: isDual,
            dualCanvasWidth: recordingMultiDisplayLayout?.canvasPixelWidth,
            dualCanvasHeight: recordingMultiDisplayLayout?.canvasPixelHeight,
            displays: items,
            isSwappedOrder: recordingDualSwappedOrder
        )
    }

    private func participatingRecordingScreens() -> [NSScreen] {
        if let layout = recordingMultiDisplayLayout {
            let screens = layout.slots.compactMap { DisplayRegistry.screen(forDisplayID: $0.displayID) }
            if !screens.isEmpty { return screens }
        }
        return recordingScreen.map { [$0] } ?? []
    }

    func enterDualDisplayRecordingFromSelection() {
        guard pendingRecordingFormat == .mp4,
              NSScreen.screens.count >= 2,
              recordingPhase == nil,
              !isRecordingCountdownActive else {
            return
        }
        if AppCoordinatorShared.coordinator?.isRecordingExporting == true {
            CaptureToast.show(message: "上一段录屏正在后台导出，请稍候…", status: .warn)
            perform(action: .cancel)
            return
        }
        pendingRecordingFormat = nil
        stopCursorScreenFollow()
        endSmartSessionIfNeeded()
        frozenImages.removeAll()
        for win in windows {
            win.setDualDisplayQuickHintVisible(false)
        }

        let currentScreen = DisplayRegistry.screenAtMouse(preferring: windows.first?.owningScreen)
            ?? windows.first?.owningScreen
            ?? NSScreen.main
            ?? NSScreen.screens.first
        let preferredID = currentScreen.flatMap { DisplayRegistry.displayID(of: $0) }
        let descriptors = onlineDisplayDescriptors()
        let pair = MultiDisplayRecordingLayout.defaultPairSelection(
            from: descriptors,
            preferredPrimaryDisplayID: preferredID
        )
        guard pair.count == 2 else { return }

        if let currentScreen {
            savedSingleScreenBeforeDual = (rect: currentScreen.frame, screen: currentScreen)
        }
        AppCoordinatorShared.didEnterConfirm()
        enterDualDisplayPreparing(
            selectedDisplayIDs: pair,
            preferredPrimaryDisplayID: preferredID,
            swappedOrder: false,
            preserveSavedSingleScreen: true
        )
    }

    private func makeRecordingControlBar(options: RecordingOptions) -> RecordingControlBar {
        RecordingControlBar(
            options: options,
            callbacks: RecordingControlBar.Callbacks(
                onOptionsChanged: { [weak self] updated in
                    guard let self else { return }
                    let qualityChanged = self.recordingOptions.quality != updated.quality
                    self.recordingOptions = updated
                    AppCoordinatorShared.coordinator?.updateRecordingOptions(updated)
                    if qualityChanged, self.recordingMultiDisplayLayout != nil {
                        self.refreshDualDisplayLayoutAndBar(animated: true)
                    }
                    self.focusRecordingPreparingWindowIfNeeded()
                },
                onStart: { [weak self] in
                    self?.startRecordingFromBar()
                },
                onPauseToggle: { [weak self] in
                    self?.togglePauseRecording()
                },
                onStop: { [weak self] in
                    self?.stopRecordingFromBar()
                },
                onCancel: { [weak self] in
                    self?.cancelRecordingSession()
                },
                onKeystrokePermissionNeeded: {
                    CaptureToast.show(message: "按键浮标需要辅助功能权限（不影响鼠标涟漪）", status: .warn)
                    AccessibilityPermission.requestAndOpenSettings()
                },
                onToggleDrawMode: { [weak self] in
                    self?.toggleRecordingDrawMode()
                },
                onSelectDrawTool: { [weak self] tool in
                    self?.recordingDrawOverlay?.setTool(tool)
                },
                onSelectDrawColor: { [weak self] color in
                    self?.recordingDrawOverlay?.setColor(color)
                },
                onDrawUndo: { [weak self] in
                    self?.recordingDrawOverlay?.undo()
                },
                onDrawClear: { [weak self] in
                    self?.recordingDrawOverlay?.clear()
                },
                onToggleDualDisplay: { [weak self] in
                    self?.toggleDualDisplayRecordingMode()
                },
                onSelectDisplayPair: { [weak self] ids in
                    self?.selectDualDisplayPair(ids)
                },
                onToggleSwapDualOrder: { [weak self] in
                    self?.toggleSwapDualDisplayOrder()
                }
            )
        )
    }

    private func enterRecordingPreparing(format: RecordingFormat, rect: CGRect, screen: NSScreen) {
        if AppCoordinatorShared.coordinator?.isRecordingExporting == true {
            CaptureToast.show(message: "上一段录屏正在后台导出，请稍候…", status: .warn)
            perform(action: .cancel)
            return
        }
        stopCursorScreenFollow()
        // 录屏准备态不再需要智能框选：释放 AX 会话租约
        endSmartSessionIfNeeded()
        teardownRecordingSession()
        var opts = AppCoordinatorShared.coordinator?.settings.recordingOptions ?? RecordingOptions()
        opts.format = format
        recordingOptions = opts
        recordingPhase = .preparing
        recordingRegionGlobal = rect
        recordingScreen = screen
        selectionRectGlobal = rect
        selectionScreen = screen

        ensureActivation(reason: "recording.prepare")
        settingsRestoredForRecordingWindowID = revealSettingsForLiveCaptureIfNeeded(targetRects: [rect])
        let targetWin = sessionOverlayWindow(for: screen)
        for win in windows where win !== targetWin {
            win.orderOut(nil)
        }
        windows = [targetWin]
        targetWin.enterRecordingPreparingMode(globalRect: rect)
        targetWin.orderFrontRegardless()
        targetWin.makeKey()
        _ = targetWin.makeFirstResponder(targetWin.overlayView)

        let bar = makeRecordingControlBar(options: opts)
        bar.updateDualDisplayState(buildDualDisplayBarState(), animated: false)
        bar.updateSelectionSize(rect.size, backingScale: screen.backingScaleFactor)
        bar.place(nearGlobalRect: rect, on: screen)
        bar.orderFrontRegardless()
        recordingControlBar = bar
        installRecordingScreenParametersObserver()
        focusRecordingPreparingWindowIfNeeded()
        Log.event(.recording, "recording.prepare", [
            "format": format.rawValue,
            "ptW": "\(Int(rect.width))",
            "ptH": "\(Int(rect.height))",
        ])
    }

    private func enterDualDisplayPreparing(
        selectedDisplayIDs: [CGDirectDisplayID],
        preferredPrimaryDisplayID: CGDirectDisplayID?,
        swappedOrder: Bool,
        preserveSavedSingleScreen: Bool
    ) {
        if AppCoordinatorShared.coordinator?.isRecordingExporting == true {
            CaptureToast.show(message: "上一段录屏正在后台导出，请稍候…", status: .warn)
            perform(action: .cancel)
            return
        }
        stopCursorScreenFollow()
        endSmartSessionIfNeeded()

        let preservedSingle = preserveSavedSingleScreen ? savedSingleScreenBeforeDual : nil
        let existingBar = recordingControlBar
        let existingSettingsWinID = settingsRestoredForRecordingWindowID

        if existingBar == nil {
            teardownRecordingSession()
            recordingOptions = AppCoordinatorShared.coordinator?.settings.recordingOptions ?? RecordingOptions()
        }
        savedSingleScreenBeforeDual = preservedSingle

        if recordingOptions.format != .mp4 {
            recordingOptions.format = .mp4
            AppCoordinatorShared.coordinator?.updateRecordingOptions(recordingOptions)
        }

        let descriptors = onlineDisplayDescriptors()
        guard descriptors.count >= 2 else { return }

        var pairDescriptors: [DisplayRecordingDescriptor] = []
        for id in selectedDisplayIDs {
            if let matched = descriptors.first(where: { $0.displayID == id }),
               !pairDescriptors.contains(where: { $0.displayID == id }) {
                pairDescriptors.append(matched)
            }
        }
        if pairDescriptors.count != 2 {
            let fallbackPair = MultiDisplayRecordingLayout.defaultPairSelection(
                from: descriptors,
                preferredPrimaryDisplayID: preferredPrimaryDisplayID
            )
            pairDescriptors = fallbackPair.compactMap { id in
                descriptors.first(where: { $0.displayID == id })
            }
        }
        guard pairDescriptors.count == 2,
              let layout = MultiDisplayRecordingLayout.plan(
                  displays: pairDescriptors,
                  quality: recordingOptions.quality,
                  swappedOrder: swappedOrder
              ) else {
            return
        }

        recordingPhase = .preparing
        recordingMultiDisplayLayout = layout
        recordingSelectedDisplayIDs = layout.displayIDs
        recordingDualSwappedOrder = swappedOrder

        let mouseScreen = DisplayRegistry.screenAtMouse()
        let mouseID = mouseScreen.flatMap { DisplayRegistry.displayID(of: $0) }
        let anchorDisplayID: CGDirectDisplayID
        if let mouseID, layout.slot(forDisplayID: mouseID) != nil {
            anchorDisplayID = mouseID
        } else if let preferredPrimaryDisplayID, layout.slot(forDisplayID: preferredPrimaryDisplayID) != nil {
            anchorDisplayID = preferredPrimaryDisplayID
        } else {
            anchorDisplayID = layout.primaryDisplayID
        }
        guard let anchorScreen = DisplayRegistry.screen(forDisplayID: anchorDisplayID)
            ?? layout.slots.compactMap({ DisplayRegistry.screen(forDisplayID: $0.displayID) }).first else {
            return
        }

        recordingScreen = anchorScreen
        recordingRegionGlobal = anchorScreen.frame
        selectionScreen = anchorScreen
        selectionRectGlobal = anchorScreen.frame

        ensureActivation(reason: "recording.prepare")
        settingsRestoredForRecordingWindowID = existingSettingsWinID
            ?? revealSettingsForLiveCaptureIfNeeded(targetRects: layout.slots.map(\.sourceFrameGlobal))

        var activeWindows: [OverlayWindow] = []
        var anchorWin: OverlayWindow?
        for (idx, slot) in layout.slots.enumerated() {
            guard let screen = DisplayRegistry.screen(forDisplayID: slot.displayID) else { continue }
            let win = sessionOverlayWindow(for: screen)
            let badge = "屏 \(idx + 1) · \(slot.displayName) · \(Int(slot.sourceFrameGlobal.width))×\(Int(slot.sourceFrameGlobal.height))"
            win.enterDualDisplayPreparingMode(badgeText: badge)
            win.orderFrontRegardless()
            activeWindows.append(win)
            if screen === anchorScreen || DisplayRegistry.displayID(of: screen) == anchorDisplayID {
                anchorWin = win
            }
        }
        for old in windows where !activeWindows.contains(where: { $0 === old }) {
            old.exitRecordingMode()
            old.orderOut(nil)
        }
        windows = activeWindows

        if let anchorWin {
            anchorWin.makeKey()
            _ = anchorWin.makeFirstResponder(anchorWin.overlayView)
        }

        let bar: RecordingControlBar
        let animated: Bool
        if let existingBar {
            bar = existingBar
            animated = true
        } else {
            bar = makeRecordingControlBar(options: recordingOptions)
            recordingControlBar = bar
            animated = false
        }
        bar.updateDualDisplayState(buildDualDisplayBarState(), animated: animated)
        bar.place(nearGlobalRect: anchorScreen.frame, on: anchorScreen, animated: animated)
        bar.orderFrontRegardless()
        installRecordingScreenParametersObserver()
        focusRecordingPreparingWindowIfNeeded()
        Log.event(.recording, "recording.prepare.dual", [
            "displays": layout.displayIDs.map(String.init).joined(separator: ","),
            "canvas": "\(layout.canvasPixelWidth)x\(layout.canvasPixelHeight)",
            "swapped": swappedOrder ? "1" : "0",
        ])
    }

    private func refreshDualDisplayLayoutAndBar(animated: Bool) {
        guard case .preparing = recordingPhase,
              recordingMultiDisplayLayout != nil else {
            return
        }
        let descriptors = onlineDisplayDescriptors()
        let pairDescriptors = recordingSelectedDisplayIDs.compactMap { id in
            descriptors.first(where: { $0.displayID == id })
        }
        guard pairDescriptors.count == 2,
              let layout = MultiDisplayRecordingLayout.plan(
                  displays: pairDescriptors,
                  quality: recordingOptions.quality,
                  swappedOrder: recordingDualSwappedOrder
              ) else {
            return
        }
        recordingMultiDisplayLayout = layout
        recordingControlBar?.updateDualDisplayState(buildDualDisplayBarState(), animated: animated)
    }

    private func toggleDualDisplayRecordingMode() {
        guard case .preparing = recordingPhase, !isRecordingCountdownActive else { return }
        if recordingMultiDisplayLayout != nil {
            downgradeFromDualToSinglePreparing(toastMessage: nil)
            return
        }
        let descriptors = onlineDisplayDescriptors()
        guard descriptors.count >= 2 else { return }
        if let currentRect = recordingRegionGlobal, let currentScreen = recordingScreen {
            savedSingleScreenBeforeDual = (rect: currentRect, screen: currentScreen)
        }
        if recordingOptions.format != .mp4 {
            recordingOptions.format = .mp4
            AppCoordinatorShared.coordinator?.updateRecordingOptions(recordingOptions)
            CaptureToast.show(message: "双屏录制仅支持 MP4，录完可在预览窗裁剪转 GIF", status: .warn)
        }
        let preferredID = recordingScreen.flatMap { DisplayRegistry.displayID(of: $0) }
        let pair = MultiDisplayRecordingLayout.defaultPairSelection(
            from: descriptors,
            preferredPrimaryDisplayID: preferredID
        )
        guard pair.count == 2 else { return }
        enterDualDisplayPreparing(
            selectedDisplayIDs: pair,
            preferredPrimaryDisplayID: preferredID,
            swappedOrder: false,
            preserveSavedSingleScreen: true
        )
    }

    private func selectDualDisplayPair(_ ids: [CGDirectDisplayID]) {
        guard case .preparing = recordingPhase,
              !isRecordingCountdownActive,
              ids.count == 2,
              ids[0] != ids[1] else {
            return
        }
        recordingDualSwappedOrder = false
        enterDualDisplayPreparing(
            selectedDisplayIDs: ids,
            preferredPrimaryDisplayID: ids.first,
            swappedOrder: false,
            preserveSavedSingleScreen: true
        )
    }

    private func toggleSwapDualDisplayOrder() {
        guard case .preparing = recordingPhase,
              !isRecordingCountdownActive,
              recordingSelectedDisplayIDs.count == 2 else {
            return
        }
        recordingDualSwappedOrder.toggle()
        let preferredID = recordingScreen.flatMap { DisplayRegistry.displayID(of: $0) }
        enterDualDisplayPreparing(
            selectedDisplayIDs: recordingSelectedDisplayIDs,
            preferredPrimaryDisplayID: preferredID,
            swappedOrder: recordingDualSwappedOrder,
            preserveSavedSingleScreen: true
        )
    }

    private func downgradeFromDualToSinglePreparing(toastMessage: String?) {
        let targetScreen: NSScreen
        let targetRect: CGRect
        if let saved = savedSingleScreenBeforeDual,
           let savedID = DisplayRegistry.displayID(of: saved.screen),
           let liveScreen = DisplayRegistry.screen(forDisplayID: savedID) {
            targetScreen = liveScreen
            let frame = liveScreen.frame
            let clamped = saved.rect.intersection(frame)
            if clamped.width >= 32, clamped.height >= 32 {
                targetRect = clamped
            } else {
                targetRect = CGRect(
                    x: (frame.minX + frame.width * 0.2).rounded(),
                    y: (frame.minY + frame.height * 0.2).rounded(),
                    width: (frame.width * 0.6).rounded(),
                    height: (frame.height * 0.6).rounded()
                )
            }
        } else if let fallback = NSScreen.main ?? NSScreen.screens.first {
            targetScreen = fallback
            let frame = fallback.frame
            targetRect = CGRect(
                x: (frame.minX + frame.width * 0.2).rounded(),
                y: (frame.minY + frame.height * 0.2).rounded(),
                width: (frame.width * 0.6).rounded(),
                height: (frame.height * 0.6).rounded()
            )
        } else {
            perform(action: .cancel)
            return
        }

        recordingMultiDisplayLayout = nil
        recordingSelectedDisplayIDs = []
        recordingDualSwappedOrder = false
        savedSingleScreenBeforeDual = nil
        recordingPhase = .preparing
        recordingRegionGlobal = targetRect
        recordingScreen = targetScreen
        selectionRectGlobal = targetRect
        selectionScreen = targetScreen

        ensureActivation(reason: "recording.prepare")
        let targetWin = sessionOverlayWindow(for: targetScreen)
        for old in windows where old !== targetWin {
            old.exitRecordingMode()
            old.orderOut(nil)
        }
        windows = [targetWin]
        targetWin.enterRecordingPreparingMode(globalRect: targetRect)
        targetWin.orderFrontRegardless()
        targetWin.makeKey()
        _ = targetWin.makeFirstResponder(targetWin.overlayView)

        recordingControlBar?.updateDualDisplayState(buildDualDisplayBarState(), animated: true)
        recordingControlBar?.updateSelectionSize(targetRect.size, backingScale: targetScreen.backingScaleFactor)
        recordingControlBar?.place(nearGlobalRect: targetRect, on: targetScreen, animated: true)
        recordingControlBar?.orderFrontRegardless()
        focusRecordingPreparingWindowIfNeeded()

        if let toastMessage {
            CaptureToast.show(message: toastMessage, status: .warn)
        }
    }

    private func installRecordingScreenParametersObserver() {
        if let observer = screenParametersObserver {
            NotificationCenter.default.removeObserver(observer)
            screenParametersObserver = nil
        }
        screenParametersObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.handleScreenParametersChangedDuringRecording()
            }
        }
    }

    private func handleScreenParametersChangedDuringRecording() {
        guard let phase = recordingPhase else { return }
        let onlineIDs = Set(NSScreen.screens.compactMap { DisplayRegistry.displayID(of: $0) })

        switch phase {
        case .preparing:
            if recordingMultiDisplayLayout != nil {
                if onlineIDs.count < 2 {
                    downgradeFromDualToSinglePreparing(toastMessage: "外接显示器已断开，已切回单屏录制")
                    return
                }
                let allSelectedOnline = recordingSelectedDisplayIDs.count == 2
                    && recordingSelectedDisplayIDs.allSatisfy { onlineIDs.contains($0) }
                if allSelectedOnline {
                    let preferredID = recordingScreen.flatMap { DisplayRegistry.displayID(of: $0) }
                    enterDualDisplayPreparing(
                        selectedDisplayIDs: recordingSelectedDisplayIDs,
                        preferredPrimaryDisplayID: preferredID,
                        swappedOrder: recordingDualSwappedOrder,
                        preserveSavedSingleScreen: true
                    )
                } else {
                    let descriptors = onlineDisplayDescriptors()
                    let pair = MultiDisplayRecordingLayout.defaultPairSelection(
                        from: descriptors,
                        preferredPrimaryDisplayID: nil
                    )
                    if pair.count == 2 {
                        recordingDualSwappedOrder = false
                        enterDualDisplayPreparing(
                            selectedDisplayIDs: pair,
                            preferredPrimaryDisplayID: pair.first,
                            swappedOrder: false,
                            preserveSavedSingleScreen: true
                        )
                    } else {
                        downgradeFromDualToSinglePreparing(toastMessage: "外接显示器已断开，已切回单屏录制")
                    }
                }
            } else {
                if let currentScreen = recordingScreen,
                   let currentID = DisplayRegistry.displayID(of: currentScreen),
                   !onlineIDs.contains(currentID),
                   let fallback = NSScreen.main ?? NSScreen.screens.first {
                    let f = fallback.frame
                    let fallbackRect = CGRect(
                        x: (f.minX + f.width * 0.2).rounded(),
                        y: (f.minY + f.height * 0.2).rounded(),
                        width: (f.width * 0.6).rounded(),
                        height: (f.height * 0.6).rounded()
                    )
                    enterRecordingPreparing(format: recordingOptions.format, rect: fallbackRect, screen: fallback)
                    return
                }
                recordingControlBar?.updateDualDisplayState(buildDualDisplayBarState(), animated: true)
            }

        case .recording, .paused:
            guard !isStoppingRecording,
                  !didNotifyDisplayDisconnect,
                  let layout = recordingMultiDisplayLayout,
                  let recorder = AppCoordinatorShared.deps?.recording else {
                return
            }
            if let missingSlot = layout.slots.first(where: { !onlineIDs.contains($0.displayID) }) {
                didNotifyDisplayDisconnect = true
                Task { @MainActor in
                    await recorder.handleDisplayDisconnected(
                        missingSlot.displayID,
                        reason: "外接显示器已断开，已保存断连前的录制片段"
                    )
                }
            }

        case .finalizing:
            break
        }
    }

    /// 准备态焦点兜底：在控制栏（nonactivatingPanel）调整选项后确保选区窗保持 keyWindow 与 firstResponder，
    /// 保证任何时候按 Return / KeypadEnter / Esc 都能稳定生效
    func focusRecordingPreparingWindowIfNeeded() {
        guard case .preparing = recordingPhase,
              let screen = recordingScreen else { return }
        let targetID = DisplayRegistry.displayID(of: screen)
        guard let win = windows.first(where: { win in
            if let targetID, let winID = DisplayRegistry.displayID(of: win.owningScreen) {
                return winID == targetID
            }
            return win.owningScreen == screen
        }) else { return }
        ensureActivation(reason: "recording.prepare.focus")
        if !win.isKeyWindow {
            win.makeKey()
        }
        if win.firstResponder !== win.overlayView {
            _ = win.makeFirstResponder(win.overlayView)
        }
    }

    /// 准备态调整选区框时同步更新控制栏像素尺寸与位置
    func updateRecordingRegionGlobal(_ newGlobal: CGRect, on screen: NSScreen) {
        guard case .preparing = recordingPhase else { return }
        recordingRegionGlobal = newGlobal
        recordingScreen = screen
        selectionRectGlobal = newGlobal
        selectionScreen = screen
        recordingControlBar?.updateSelectionSize(newGlobal.size, backingScale: screen.backingScaleFactor)
        recordingControlBar?.place(nearGlobalRect: newGlobal, on: screen)
    }

    func startRecordingFromBar() {
        guard case .preparing = recordingPhase,
              AppCoordinatorShared.deps?.recording != nil else { return }
        // 倒计时窗口内重复触发：直接忽略（否则会叠出两个倒计时）
        guard !isRecordingCountdownActive else { return }

        if let layout = recordingMultiDisplayLayout {
            let anchorScreen = recordingScreen ?? participatingRecordingScreens().first
            guard let anchorScreen else { return }
            guard recordingOptions.countdownSeconds > 0 else {
                launchDualDisplayRecordingNow(layout: layout, anchorScreen: anchorScreen)
                return
            }
            startDualDisplayRecordingCountdown(layout: layout, anchorScreen: anchorScreen)
            return
        }

        guard let rect = recordingRegionGlobal,
              let screen = recordingScreen,
              let displayID = DisplayRegistry.displayID(of: screen) else { return }
        guard recordingOptions.countdownSeconds > 0 else {
            // 未开倒计时：0 延迟直开，行为与历史完全一致
            launchRecordingNow(rect: rect, screen: screen, displayID: displayID)
            return
        }
        startRecordingCountdown(rect: rect, screen: screen, displayID: displayID)
    }

    private func startDualDisplayRecordingCountdown(
        layout: MultiDisplayRecordingLayout,
        anchorScreen: NSScreen
    ) {
        isRecordingCountdownActive = true
        unregisterOverlayEscapeHotKey()
        recordingControlBar?.hideTooltip()
        recordingControlBar?.orderOut(nil)
        for slot in layout.slots {
            if let screen = DisplayRegistry.screen(forDisplayID: slot.displayID) {
                for win in windows where DisplayRegistry.displayID(of: win.owningScreen) == slot.displayID {
                    win.enterRecordingActiveMode(globalRect: screen.frame, paused: false)
                }
            }
        }
        restoreFocusRobust()

        let epoch = overlaySessionEpoch
        let seconds = recordingOptions.countdownSeconds
        let anchorDisplayID = DisplayRegistry.displayID(of: anchorScreen)
        CountdownHUD.start(
            seconds: seconds,
            anchorRect: anchorScreen.frame,
            onFinish: { [weak self] in
                guard let self, self.overlaySessionEpoch == epoch, self.isRecordingCountdownActive else { return }
                self.isRecordingCountdownActive = false
                self.recordingControlBar?.orderFrontRegardless()
                guard let liveLayout = self.recordingMultiDisplayLayout else {
                    self.perform(action: .cancel)
                    return
                }
                let liveAnchor = anchorDisplayID.flatMap { DisplayRegistry.screen(forDisplayID: $0) }
                    ?? self.recordingScreen
                    ?? self.participatingRecordingScreens().first
                guard let liveAnchor else {
                    self.perform(action: .cancel)
                    return
                }
                self.launchDualDisplayRecordingNow(layout: liveLayout, anchorScreen: liveAnchor)
            },
            onCancel: { [weak self] in
                guard let self, self.overlaySessionEpoch == epoch else { return }
                guard self.isRecordingCountdownActive else { return }
                self.isRecordingCountdownActive = false
                self.enterDualDisplayPreparing(
                    selectedDisplayIDs: self.recordingSelectedDisplayIDs,
                    preferredPrimaryDisplayID: anchorDisplayID,
                    swappedOrder: self.recordingDualSwappedOrder,
                    preserveSavedSingleScreen: true
                )
                self.registerOverlayEscapeHotKey()
                Log.event(.recording, "recording.countdown.cancelled")
            }
        )
        Log.event(.recording, "recording.countdown.begin", [
            "seconds": "\(seconds)",
            "mode": "dualDisplay",
        ])
    }

    /// 录前倒计时：先收起控制栏并把 overlay 切成红框透传态，让用户这 3 秒里能直接
    /// 点底层窗口做好演示准备；倒计时结束再走真正的录制启动
    private func startRecordingCountdown(rect: CGRect, screen: NSScreen, displayID: CGDirectDisplayID) {
        isRecordingCountdownActive = true
        // 会话级 Esc 先注销：把 Esc 交给 CountdownHUD 接管（两个 Carbon 热键同注册会抢键）
        unregisterOverlayEscapeHotKey()
        recordingControlBar?.hideTooltip()
        recordingControlBar?.orderOut(nil)
        for win in windows where win.owningScreen == screen {
            win.enterRecordingActiveMode(globalRect: rect, paused: false)
        }
        restoreFocusRobust()

        let epoch = overlaySessionEpoch
        let seconds = recordingOptions.countdownSeconds
        CountdownHUD.start(
            seconds: seconds,
            anchorRect: rect,
            onFinish: { [weak self] in
                guard let self, self.overlaySessionEpoch == epoch, self.isRecordingCountdownActive else { return }
                self.isRecordingCountdownActive = false
                self.recordingControlBar?.orderFrontRegardless()
                guard let liveRect = self.recordingRegionGlobal,
                      let liveScreen = self.recordingScreen,
                      let liveDisplayID = DisplayRegistry.displayID(of: liveScreen) else {
                    self.perform(action: .cancel)
                    return
                }
                self.launchRecordingNow(rect: liveRect, screen: liveScreen, displayID: liveDisplayID)
            },
            onCancel: { [weak self] in
                // 倒计时被 Esc 取消：回到录制准备态（保留选区框与控制栏），并重新接管会话 Esc
                guard let self, self.overlaySessionEpoch == epoch else { return }
                guard self.isRecordingCountdownActive else { return }
                self.isRecordingCountdownActive = false
                self.restoreRecordingPreparingFromCountdown(rect: rect, screen: screen)
            }
        )
        Log.event(.recording, "recording.countdown.begin", [
            "seconds": "\(seconds)",
            "format": recordingOptions.format.rawValue,
        ])
    }

    /// 倒计时取消后的回场：重建准备态选区框 + 控制栏，并重新注册会话级 Esc
    private func restoreRecordingPreparingFromCountdown(rect: CGRect, screen: NSScreen) {
        recordingPhase = .preparing
        recordingRegionGlobal = rect
        recordingScreen = screen
        selectionRectGlobal = rect
        selectionScreen = screen
        for win in windows where win.owningScreen == screen {
            win.enterRecordingPreparingMode(globalRect: rect)
            win.orderFrontRegardless()
            NSApp.activate(ignoringOtherApps: true)
            win.makeKey()
            _ = win.makeFirstResponder(win.overlayView)
        }
        recordingControlBar?.updateSelectionSize(rect.size, backingScale: screen.backingScaleFactor)
        recordingControlBar?.place(nearGlobalRect: rect, on: screen)
        recordingControlBar?.orderFrontRegardless()
        registerOverlayEscapeHotKey()
        Log.event(.recording, "recording.countdown.cancelled")
    }

    /// 真正的录制启动（倒计时结束后或未开倒计时时的同一条路径）
    private func launchRecordingNow(rect: CGRect, screen: NSScreen, displayID: CGDirectDisplayID) {
        guard let recorder = AppCoordinatorShared.deps?.recording else { return }

        // 进入实际录制后立即注销会话级 Esc 热键，绝不拦截用户在其他 App 里按 Esc
        unregisterOverlayEscapeHotKey()

        let settings = AppCoordinatorShared.coordinator?.settings ?? AppSettings.defaultSettings
        // 直接采用控制栏上的音轨开关组合（无声 / 仅系统声 / 仅麦克风 / 系统声+麦克风），不再强制静音
        let effectiveOptions = recordingOptions
        let dest = ExportCoordinator().prepareRecordingOutputURL(
            format: recordingOptions.format,
            settings: settings
        )
        // 若开启鼠标点击涟漪或按键浮标：先于 recorder.start() 上屏透明叠加窗，
        // 把其 CGWindowID 放入 SCContentFilter.exceptingWindows 白名单，实现所见即所得录制。
        recordingDemoOverlay?.stop()
        recordingDemoOverlay = nil
        recordingTelemetryTracker?.cancel()
        recordingTelemetryTracker = nil
        recordingDrawOverlay?.stop()
        recordingDrawOverlay = nil
        unregisterRecordingActiveHotKeys()
        var includedOverlayWindowIDs: [CGWindowID] = []
        if let settingsWinID = settingsRestoredForRecordingWindowID ?? SettingsWindowController.shared.windowID {
            includedOverlayWindowIDs.append(settingsWinID)
        }
        let isMP4 = effectiveOptions.format == .mp4
        if isMP4 {
            let telemetryTracker = RecordingTelemetryTracker()
            telemetryTracker.start(regionGlobal: rect)
            recordingTelemetryTracker = telemetryTracker
            if effectiveOptions.showClickRipple || effectiveOptions.showKeystrokeHUD {
                let demoOverlay = RecordingDemoOverlayController(
                    regionGlobal: rect,
                    showClickRipple: effectiveOptions.showClickRipple,
                    showKeystrokeHUD: effectiveOptions.showKeystrokeHUD
                )
                if let windowID = demoOverlay.start() {
                    includedOverlayWindowIDs.append(windowID)
                }
                recordingDemoOverlay = demoOverlay
            }
            let drawOverlay = RecordingDrawOverlayController(regionGlobal: rect)
            if let drawWindowID = drawOverlay.start() {
                includedOverlayWindowIDs.append(drawWindowID)
            }
            drawOverlay.onStateChanged = { [weak self] state in
                guard let self else { return }
                self.recordingControlBar?.updateLiveAnnotationState(state, animated: true)
                if let screen = self.recordingScreen {
                    for win in self.windows where win.owningScreen == screen {
                        win.setRecordingDrawingMode(state.isDrawingMode)
                    }
                }
            }
            drawOverlay.onExitDrawingModeRequested = { [weak self] in
                self?.setRecordingDrawMode(false)
            }
            recordingDrawOverlay = drawOverlay
            recordingControlBar?.updateLiveAnnotationState(drawOverlay.state, animated: false)
        }

        let request = ScreenRecordingRequest(
            regionGlobal: rect,
            displayID: displayID,
            screenFrame: screen.frame,
            backingScale: screen.backingScaleFactor,
            preferDisplayP3: screen.canRepresent(.p3),
            options: effectiveOptions,
            outputURL: dest.url,
            isTemporaryFile: dest.isTemporary,
            includedOverlayWindowIDs: includedOverlayWindowIDs
        )
        Log.event(.recording, "recording.start.request", [
            "format": effectiveOptions.format.rawValue,
            "systemAudio": effectiveOptions.captureSystemAudio ? "1" : "0",
            "microphone": effectiveOptions.captureMicrophone ? "1" : "0",
            "cursor": effectiveOptions.showCursor ? "1" : "0",
            "ripple": effectiveOptions.showClickRipple ? "1" : "0",
            "keystroke": effectiveOptions.showKeystrokeHUD ? "1" : "0",
            "fps": "\(effectiveOptions.effectiveFPS)",
        ])

        recordingPhase = .recording(elapsed: 0)
        for win in windows where win.owningScreen == screen {
            win.enterRecordingActiveMode(globalRect: rect, paused: false)
        }
        recordingControlBar?.updatePhase(.recording(elapsed: 0), anchorGlobalRect: rect, on: screen)
        // 把焦点归还给用户原本要操作/录制的应用
        restoreFocusRobust()

        let epoch = overlaySessionEpoch
        Task { @MainActor [weak self] in
            do {
                try await recorder.start(request: request) { [weak self] event in
                    guard let self, self.overlaySessionEpoch == epoch else { return }
                    self.handleRecordingEvent(event)
                }
                guard let self, self.overlaySessionEpoch == epoch else { return }
                AppCoordinatorShared.coordinator?.setRecordingActiveState(true)
                self.registerRecordingActiveHotKeys(isMP4: isMP4, allowDraw: isMP4)
            } catch {
                guard let self, self.overlaySessionEpoch == epoch else { return }
                if error is CancellationError {
                    Log.event(.recording, "recording.start.cancelled")
                } else {
                    Log.error(.recording, "recording.start.fail", ["err": error.localizedDescription])
                    CaptureToast.show(message: "无法开始录制：\(error.localizedDescription)", status: .warn)
                }
                AppCoordinatorShared.coordinator?.setRecordingActiveState(false)
                self.perform(action: .cancel)
            }
        }
    }

    private func launchDualDisplayRecordingNow(
        layout: MultiDisplayRecordingLayout,
        anchorScreen: NSScreen
    ) {
        guard let recorder = AppCoordinatorShared.deps?.recording else { return }

        unregisterOverlayEscapeHotKey()
        didNotifyDisplayDisconnect = false

        let settings = AppCoordinatorShared.coordinator?.settings ?? AppSettings.defaultSettings
        var effectiveOptions = recordingOptions
        effectiveOptions.format = .mp4
        let dest = ExportCoordinator().prepareRecordingOutputURL(
            format: .mp4,
            settings: settings
        )

        recordingDemoOverlay?.stop()
        recordingDemoOverlay = nil
        recordingTelemetryTracker?.cancel()
        recordingTelemetryTracker = nil
        recordingDrawOverlay?.stop()
        recordingDrawOverlay = nil
        unregisterRecordingActiveHotKeys()

        let telemetryTracker = RecordingTelemetryTracker()
        telemetryTracker.start(multiDisplayLayout: layout)
        recordingTelemetryTracker = telemetryTracker

        var includedOverlayWindowIDsByDisplay: [CGDirectDisplayID: [CGWindowID]] = [:]
        if effectiveOptions.showClickRipple || effectiveOptions.showKeystrokeHUD {
            var regionsByDisplay: [CGDirectDisplayID: CGRect] = [:]
            for slot in layout.slots {
                regionsByDisplay[slot.displayID] = slot.sourceFrameGlobal
            }
            let demoOverlay = RecordingDemoOverlayController(
                regionsByDisplay: regionsByDisplay,
                primaryDisplayID: layout.primaryDisplayID,
                showClickRipple: effectiveOptions.showClickRipple,
                showKeystrokeHUD: effectiveOptions.showKeystrokeHUD
            )
            let demoWindowIDs = demoOverlay.startMultiDisplay()
            for (displayID, windowID) in demoWindowIDs {
                includedOverlayWindowIDsByDisplay[displayID, default: []].append(windowID)
            }
            recordingDemoOverlay = demoOverlay
        }

        if let settingsWinID = settingsRestoredForRecordingWindowID ?? SettingsWindowController.shared.windowID {
            for slot in layout.slots {
                includedOverlayWindowIDsByDisplay[slot.displayID, default: []].append(settingsWinID)
            }
        }

        let primarySlot = layout.slots[0]
        let primaryScreen = DisplayRegistry.screen(forDisplayID: primarySlot.displayID) ?? anchorScreen
        let request = ScreenRecordingRequest(
            regionGlobal: primaryScreen.frame,
            displayID: primarySlot.displayID,
            screenFrame: primaryScreen.frame,
            backingScale: primaryScreen.backingScaleFactor,
            preferDisplayP3: layout.preferDisplayP3,
            options: effectiveOptions,
            outputURL: dest.url,
            isTemporaryFile: dest.isTemporary,
            multiDisplayLayout: layout,
            includedOverlayWindowIDsByDisplay: includedOverlayWindowIDsByDisplay
        )
        Log.event(.recording, "recording.start.request", [
            "mode": "dualDisplay",
            "format": effectiveOptions.format.rawValue,
            "systemAudio": effectiveOptions.captureSystemAudio ? "1" : "0",
            "microphone": effectiveOptions.captureMicrophone ? "1" : "0",
            "cursor": effectiveOptions.showCursor ? "1" : "0",
            "ripple": effectiveOptions.showClickRipple ? "1" : "0",
            "keystroke": effectiveOptions.showKeystrokeHUD ? "1" : "0",
            "fps": "\(effectiveOptions.effectiveFPS(isDualDisplay: true))",
            "canvas": "\(layout.canvasPixelWidth)x\(layout.canvasPixelHeight)",
        ])

        recordingPhase = .recording(elapsed: 0)
        recordingScreen = anchorScreen
        recordingRegionGlobal = anchorScreen.frame
        for slot in layout.slots {
            if let screen = DisplayRegistry.screen(forDisplayID: slot.displayID) {
                for win in windows where DisplayRegistry.displayID(of: win.owningScreen) == slot.displayID {
                    win.enterRecordingActiveMode(globalRect: screen.frame, paused: false)
                }
            }
        }
        recordingControlBar?.updatePhase(.recording(elapsed: 0), anchorGlobalRect: anchorScreen.frame, on: anchorScreen)
        restoreFocusRobust()

        let epoch = overlaySessionEpoch
        Task { @MainActor [weak self] in
            do {
                try await recorder.start(request: request) { [weak self] event in
                    guard let self, self.overlaySessionEpoch == epoch else { return }
                    self.handleRecordingEvent(event)
                }
                guard let self, self.overlaySessionEpoch == epoch else { return }
                AppCoordinatorShared.coordinator?.setRecordingActiveState(true)
                self.registerRecordingActiveHotKeys(isMP4: true, allowDraw: false)
            } catch {
                guard let self, self.overlaySessionEpoch == epoch else { return }
                if error is CancellationError {
                    Log.event(.recording, "recording.start.cancelled")
                } else {
                    Log.error(.recording, "recording.start.fail", ["err": error.localizedDescription])
                    CaptureToast.show(message: "无法开始录制：\(error.localizedDescription)", status: .warn)
                }
                AppCoordinatorShared.coordinator?.setRecordingActiveState(false)
                self.perform(action: .cancel)
            }
        }
    }

    private func handleRecordingEvent(_ event: ScreenRecordingEvent) {
        if case .interruptedAndSaved(let result, let reason) = event {
            guard !isStoppingRecording else { return }
            isStoppingRecording = true
            let sourceApp = previousAppName
            let sourceBundleID = previousApp?.bundleIdentifier
            let completion = self.completion

            unregisterRecordingActiveHotKeys()
            let telemetry = recordingTelemetryTracker?.finish()
            recordingTelemetryTracker = nil
            recordingDrawOverlay?.stop()
            recordingDrawOverlay = nil
            recordingDemoOverlay?.stop()
            recordingDemoOverlay = nil
            AppCoordinatorShared.coordinator?.setRecordingActiveState(false)
            self.completion = nil
            self.end()
            completion?(.cancelled)

            AppCoordinatorShared.coordinator?.handleRecordingInterruptedAndSaved(
                result,
                reason: reason,
                sourceApp: sourceApp,
                sourceBundleID: sourceBundleID,
                telemetry: telemetry
            )
            return
        }

        guard let rect = recordingRegionGlobal, let screen = recordingScreen else { return }
        switch event {
        case .started:
            recordingPhase = .recording(elapsed: 0)
            recordingControlBar?.updatePhase(.recording(elapsed: 0), anchorGlobalRect: rect, on: screen)
        case .progress(let elapsed):
            recordingPhase = .recording(elapsed: elapsed)
            recordingControlBar?.updatePhase(.recording(elapsed: elapsed), anchorGlobalRect: rect, on: screen)
        case .audioLevels(let system, let microphone):
            // 实时音频电平只驱动控制条上的声波胶囊，不改计时/状态；非录制态由控制条自行放平归零
            recordingControlBar?.updateAudioLevels(system: system, microphone: microphone)
        case .paused(let elapsed):
            recordingPhase = .paused(elapsed: elapsed)
            recordingDemoOverlay?.setPaused(true)
            recordingTelemetryTracker?.setPaused(true)
            let wasDrawing = recordingDrawOverlay?.state.isDrawingMode ?? false
            recordingDrawOverlay?.setPaused(true)
            let activeScreens = participatingRecordingScreens()
            let activeDisplayIDs = Set(activeScreens.compactMap { DisplayRegistry.displayID(of: $0) })
            for win in windows {
                let matchedByID = DisplayRegistry.displayID(of: win.owningScreen).map { activeDisplayIDs.contains($0) } ?? false
                if matchedByID || activeScreens.contains(where: { $0 === win.owningScreen }) {
                    win.setRecordingPaused(true)
                }
            }
            recordingControlBar?.updatePhase(.paused(elapsed: elapsed), anchorGlobalRect: rect, on: screen)
            if wasDrawing {
                restoreFocusRobust()
            }
        case .resumed:
            recordingDemoOverlay?.setPaused(false)
            recordingTelemetryTracker?.setPaused(false)
            recordingDrawOverlay?.setPaused(false)
            let activeScreens = participatingRecordingScreens()
            let activeDisplayIDs = Set(activeScreens.compactMap { DisplayRegistry.displayID(of: $0) })
            for win in windows {
                let matchedByID = DisplayRegistry.displayID(of: win.owningScreen).map { activeDisplayIDs.contains($0) } ?? false
                if matchedByID || activeScreens.contains(where: { $0 === win.owningScreen }) {
                    win.setRecordingPaused(false)
                }
            }
            if case .paused(let elapsed) = recordingPhase {
                recordingPhase = .recording(elapsed: elapsed)
                recordingControlBar?.updatePhase(.recording(elapsed: elapsed), anchorGlobalRect: rect, on: screen)
            }
        case .failed(let message):
            CaptureToast.show(message: "录制中断：\(message)", status: .warn)
            AppCoordinatorShared.coordinator?.setRecordingActiveState(false)
            perform(action: .cancel)
        case .interruptedAndSaved:
            break
        }
    }

    func togglePauseRecording() {
        guard let recorder = AppCoordinatorShared.deps?.recording, recorder.isRecording else { return }
        Task { @MainActor in
            if recorder.isPaused {
                await recorder.resume()
            } else {
                await recorder.pause()
            }
        }
    }

    /// 录制进行中动态全局热键：仅录制期注册，停止/取消/teardown 严格注销，平时零占用
    /// - ⌘↵（Return / KeypadEnter）：停止并保存（避免劫持底层 App 裸 Enter）
    /// - ⌥P：暂停 / 继续
    /// - ⌥D（仅 MP4）：开关屏幕实时标注画笔
    private func registerRecordingActiveHotKeys(isMP4: Bool, allowDraw: Bool = true) {
        unregisterRecordingActiveHotKeys()
        let center = CarbonHotKeyCenter.shared
        recordingStopHotKeyID = center.register(
            keyCode: kVK_Return,
            modifiers: [.command]
        ) { [weak self] in
            self?.stopRecordingFromBar()
        }
        recordingStopKeypadHotKeyID = center.register(
            keyCode: kVK_ANSI_KeypadEnter,
            modifiers: [.command]
        ) { [weak self] in
            self?.stopRecordingFromBar()
        }
        recordingPauseHotKeyID = center.register(
            keyCode: kVK_ANSI_P,
            modifiers: [.option]
        ) { [weak self] in
            self?.togglePauseRecording()
        }
        if isMP4 && allowDraw {
            recordingDrawHotKeyID = center.register(
                keyCode: kVK_ANSI_D,
                modifiers: [.option]
            ) { [weak self] in
                self?.toggleRecordingDrawMode()
            }
        }
    }

    private func unregisterRecordingActiveHotKeys() {
        let center = CarbonHotKeyCenter.shared
        center.unregister(recordingStopHotKeyID)
        center.unregister(recordingStopKeypadHotKeyID)
        center.unregister(recordingPauseHotKeyID)
        center.unregister(recordingDrawHotKeyID)
        recordingStopHotKeyID = nil
        recordingStopKeypadHotKeyID = nil
        recordingPauseHotKeyID = nil
        recordingDrawHotKeyID = nil
    }

    func toggleRecordingDrawMode() {
        guard let drawOverlay = recordingDrawOverlay else { return }
        setRecordingDrawMode(!drawOverlay.state.isDrawingMode)
    }

    func setRecordingDrawMode(_ active: Bool) {
        guard let drawOverlay = recordingDrawOverlay else { return }
        if active {
            guard case .recording = recordingPhase, !isStoppingRecording else { return }
            // 若用户录屏途中切换过其他 App，进入画板前刷新焦点归还目标，退出画板时准确还回当前被录 App
            if !NSApp.isActive,
               let front = NSWorkspace.shared.frontmostApplication,
               front.processIdentifier != NSRunningApplication.current.processIdentifier {
                previousApp = front
                previousAppPID = Int(front.processIdentifier)
            }
            drawOverlay.setDrawingActive(true)
        } else {
            let wasActive = drawOverlay.state.isDrawingMode
            drawOverlay.setDrawingActive(false)
            if wasActive {
                restoreFocusRobust()
            }
        }
    }

    func stopRecordingFromBar() {
        guard !isStoppingRecording,
              let recorder = AppCoordinatorShared.deps?.recording,
              recorder.isRecording else { return }
        isStoppingRecording = true
        let format = recordingOptions.format
        let sourceApp = previousAppName
        let sourceBundleID = previousApp?.bundleIdentifier
        let completion = self.completion

        // 0ms 撤除台前视野（先清录制热键与叠加窗，再调 end() 撤掉选区边框与控制条，
        // 绝不阻塞等待 recorder.stop() 完成；teardownRecordingSession 仅清 UI，绝不调 recorder.cancel()）
        unregisterRecordingActiveHotKeys()
        let telemetry = recordingTelemetryTracker?.finish()
        recordingTelemetryTracker = nil
        recordingDrawOverlay?.stop()
        recordingDrawOverlay = nil
        recordingDemoOverlay?.stop()
        recordingDemoOverlay = nil
        self.completion = nil
        self.end()
        completion?(.cancelled)

        if let coordinator = AppCoordinatorShared.coordinator {
            coordinator.finalizeRecordingInBackground(
                format: format,
                sourceApp: sourceApp,
                sourceBundleID: sourceBundleID,
                telemetry: telemetry
            ) {
                try await recorder.stop()
            }
        } else {
            Task { @MainActor in
                _ = try? await recorder.stop()
            }
        }
    }

    func cancelRecordingSession() {
        // 倒计时中取消：先落旗标再收 HUD，保证其 onCancel 回场不会跟在拆除后抢回准备态
        if isRecordingCountdownActive {
            isRecordingCountdownActive = false
            CountdownHUD.cancelIfActive()
        }
        if recordingPhase != nil, let recorder = AppCoordinatorShared.deps?.recording {
            Task { @MainActor in
                await recorder.cancel()
            }
        }
        AppCoordinatorShared.coordinator?.setRecordingActiveState(false)
        perform(action: .cancel)
    }

    private func teardownRecordingSession() {
        if let observer = screenParametersObserver {
            NotificationCenter.default.removeObserver(observer)
            screenParametersObserver = nil
        }
        if isRecordingCountdownActive {
            isRecordingCountdownActive = false
            CountdownHUD.cancelIfActive()
        }
        isStoppingRecording = false
        didNotifyDisplayDisconnect = false
        settingsRestoredForRecordingWindowID = nil
        recordingPhase = nil
        recordingRegionGlobal = nil
        recordingScreen = nil
        recordingMultiDisplayLayout = nil
        recordingSelectedDisplayIDs = []
        recordingDualSwappedOrder = false
        savedSingleScreenBeforeDual = nil
        recordingDemoOverlay?.stop()
        recordingDemoOverlay = nil
        recordingTelemetryTracker?.cancel()
        recordingTelemetryTracker = nil
        unregisterRecordingActiveHotKeys()
        recordingDrawOverlay?.stop()
        recordingDrawOverlay = nil
        recordingControlBar?.dismiss()
        recordingControlBar = nil
        for win in windows {
            win.exitRecordingMode()
        }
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

/// 串行流式滚动拼接管线：actor 隔离保证任意时刻只处理一帧且严格保序。
private actor ScrollStitchPipeline {
    struct StepOutcome: Sendable {
        let status: Stitcher.PushStatus
        let frameCount: Int
        let canvasHeight: Int
        let viewportHeight: Int
        let viewportPosition: Int
        let maxViewportPosition: Int
        let frameHeight: Int
        let hasScrolled: Bool
        let prepMs: Int
        let estMs: Int
        let estimate: TileMotionEstimator.Estimate?
    }

    private let session: Stitcher.Session = {
        var opts = Stitcher.Options()
        opts.allowInitialRebaseline = true
        return Stitcher.Session(options: opts)
    }()

    func push(_ frame: CGImage) -> StepOutcome {
        let status = session.push(frame)
        return StepOutcome(
            status: status,
            frameCount: session.contributingFrameCount,
            canvasHeight: session.canvasHeight,
            viewportHeight: session.viewportHeight,
            viewportPosition: session.viewportPosition,
            maxViewportPosition: session.maxViewportPosition,
            frameHeight: frame.height,
            hasScrolled: session.hasScrolled,
            prepMs: session.lastPrepMs,
            estMs: session.lastEstMs,
            estimate: session.lastEstimate
        )
    }

    func finish() throws -> Stitcher.Result {
        try session.finish()
    }

    func hasContent() -> Bool {
        session.contributingFrameCount > 0
    }

    func fallbackFirstFrame() -> CGImage? {
        session.firstFrameImage
    }
}
