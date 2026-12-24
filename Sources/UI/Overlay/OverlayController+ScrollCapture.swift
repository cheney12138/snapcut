import AppKit
import Carbon.HIToolbox
import CoreGraphics

@MainActor
extension OverlayController {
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

    func restoreEditorAfterScrollAbort() {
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
    func registerScrollHotKeys() {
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
    func finishHotKeyFired() {
        if isScrollComposing {
            Log.event(.scroll, "scroll.composing.ignoreKey", ["key": "enter"])
            return
        }
        finishScrollCapture(mode: .manual)
    }

    /// 滚动采集态直发 AI 热键（默认 ⌘↩）：compose 期忽略，采集态直接走 AI 投递管线
    func sendToAIHotKeyFired() {
        if isScrollComposing {
            Log.event(.scroll, "scroll.composing.ignoreKey", ["key": "sendToAI"])
            return
        }
        finishScrollCapture(mode: .sendToAI)
    }

    // MARK: 采样帧处理：串行流式增量拼接 + 到底判定

    /// 采样帧串行入口：确保同一时刻仅有一帧进入拼接管线，同时用有界 FIFO 缓冲（上限 24 帧）
    /// 承接 60fps 高速甩屏突发帧，绝不随意覆盖中间重叠帧。
    func handleScrollFrame(_ frame: CGImage) {
        handleBufferedScrollFrame(
            BufferedScrollFrame(image: frame, capturedAt: CFAbsoluteTimeGetCurrent())
        )
    }

    func handleBufferedScrollFrame(_ buffered: BufferedScrollFrame) {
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

    func currentHUDState() -> ScrollCaptureHUDPanel.State {
        guard scrollEverScrolled else { return .waiting }
        let screens = Double(scrollStitchedHeightPx) / Double(max(1, scrollViewportHeightPx))
        if scrollInContainedRegion {
            return .contained(screens: screens, heightPx: scrollStitchedHeightPx)
        }
        return .capturing(screens: screens, heightPx: scrollStitchedHeightPx)
    }

    func applyScrollBoundaryDecision(_ decision: ScrollBoundaryDecision) {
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

    func scheduleScrollBoundaryCheck(after delay: TimeInterval) {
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

    func applyScrollStepOutcome(_ outcome: ScrollStitchPipeline.StepOutcome, capturedAt: CFAbsoluteTime) {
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

    func revokeBottomIfNeeded() {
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
    func detectScrollBottom(isTop: Bool = false, reason: String = "wallPush") {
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
    func cancelScrollCapture() {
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

    enum ScrollFinishMode {
        case manual        // 再按 S / Enter
        case autoBottom    // 到底 0.15s 自动
        case sendToAI      // ⌘↩ 直发 AI
    }

    /// 收尾：0ms 立即撤除前景遮罩，后台静默完成尾帧拼接、历史落盘并分发至长图预览浮卡或 AI 管线
    func finishScrollCapture(mode: ScrollFinishMode) {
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
    func sessionPinRect() -> CGRect? {
        editorSession?.selectionGlobal
    }

    /// OverlayView 滚动 HUD 读取（选区全局矩形 / 已抓帧数）
    var scrollSelectionGlobal: CGRect? { scrollSelectionRect }
    var scrollFrameCount: Int { scrollAcceptedCount }

    /// 键盘 Enter / 自测驱动：结束滚动采集（合成长图进标注编辑器）
    func finishScrollForSelfTest() {
        finishScrollCapture(mode: .manual)
    }

}

/// 串行流式滚动拼接管线：actor 隔离保证任意时刻只处理一帧且严格保序。
actor ScrollStitchPipeline {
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

