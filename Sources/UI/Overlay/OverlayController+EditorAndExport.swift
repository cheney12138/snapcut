import AppKit
import Carbon.HIToolbox
import CoreGraphics

@MainActor
extension OverlayController {
    // MARK: - 编辑态

    func enterEditor(base: CGImage, selection: CGRect, screen: NSScreen) {
        stopCursorScreenFollow()
        // 首次从截图选区进入编辑态时启动 Desktop Grab 语义抓取，并在任务结束后释放 AX 会话租约（保证读到热树）
        if editorSession == nil, honorsAfterCapture {
            if let task = startSemanticContextCapture(forGlobalRect: selection) {
                pendingSemanticContextTask = task
                let epoch = overlaySessionEpoch
                Task { @MainActor [weak self] in
                    _ = await task.value
                    guard let self, self.overlaySessionEpoch == epoch else { return }
                    self.endSmartSessionIfNeeded()
                }
            } else {
                endSmartSessionIfNeeded()
            }
        } else {
            endSmartSessionIfNeeded()
        }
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

    /// 单次轻量前台激活请求（不轮询、不 sleep；同时校验 frontmostApplication，
    /// 杜绝 `.nonactivatingPanel` keyThief 态下 `NSApp.isActive == true` 但进程仍停在非焦点后台 `UserInteractive` 导致的严重降频卡顿）
    func ensureActivation(reason: String, attempt: Int = 0) {
        let ownPID = ProcessInfo.processInfo.processIdentifier
        let isFrontmost = NSWorkspace.shared.frontmostApplication?.processIdentifier == ownPID
        guard !NSApp.isActive || !isFrontmost else { return }
        NSApp.activate(ignoringOtherApps: true)
        if !isFrontmost {
            _ = NSRunningApplication.current.activate()
        }
    }

    func editorWindow() -> OverlayWindow? {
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

    func dismissAISendGuardPanel() {
        aiSendGuardPanel?.dismiss()
        aiSendGuardPanel = nil
    }

    /// 将指定敏感词加入本地脱敏白名单并即时广播变更（绝不记录词条原文到日志）
    func whitelistRedactionToken(_ rawToken: String) {
        let token = rawToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty else { return }
        if let coord = AppCoordinatorShared.coordinator {
            var updated = coord.settings
            updated.redactionConfig.whitelistKeywords.append(token)
            updated.redactionConfig = updated.redactionConfig.sanitized()
            coord.settings = updated
            UserDefaultsSettingsStore().save(updated)
            NotificationCenter.default.post(name: AppNotificationName.redactionConfigDidChange, object: nil)
            Log.event(.editor, "redact.whitelist.add", ["total": "\(updated.redactionConfig.whitelistKeywords.count)"])
        }
    }

    /// 智能一键脱敏（M1）：本地 Vision 词级定位敏感信息 → 批量生成 `.mosaic` 标注（一次 ⌘Z 整体撤销）
    func runAutoRedact() {
        guard !isAutoRedacting, let session = editorSession else { return }
        guard let recognizer = AppCoordinatorShared.deps?.textRecognizer else { return }
        editorWindow()?.overlayView.flushPendingAnnotationForExport()

        let config = AppCoordinatorShared.coordinator?.settings.redactionConfig ?? .default
        if !config.hasAnyActiveRule {
            CaptureToast.show(message: "未启用任何自动脱敏规则，请在设置中开启", status: .warn)
            return
        }

        isAutoRedacting = true
        toolbar?.setAutoRedactBusy(true)
        // 无论当前处于何种工具（包括默认 .none 时按 ⇧M），都立即展示可见扫描态提示
        editorWindow()?.overlayView.showEditorToast("正在本地识别敏感信息…", duration: 0)
        let baseImage = session.baseImage
        let canvasSize = session.selectionGlobal.size
        let epoch = overlaySessionEpoch

        Task { @MainActor [weak self] in
            defer {
                self?.isAutoRedacting = false
                self?.toolbar?.setAutoRedactBusy(false)
            }
            let regions: [DetectedSensitiveRegion]
            do {
                regions = try await recognizer.detectSensitiveRegions(baseImage, config: config)
            } catch {
                guard let self, self.overlaySessionEpoch == epoch else { return }
                self.editorWindow()?.overlayView.showEditorToast("敏感信息识别失败，请重试", duration: 2.2)
                Log.error(.editor, "redact.detect.fail", ["error": error.localizedDescription])
                return
            }
            guard let self, self.overlaySessionEpoch == epoch, let liveSession = self.editorSession else { return }

            let existingMosaics: [CGRect] = liveSession.store.annotations.compactMap { ann in
                if case .mosaic(let r) = ann.shape { return r }
                return nil
            }

            var newItems: [AnnotationModel] = []
            var flashRects: [CGRect] = []
            var kindCounts: [SensitiveKind: Int] = [:]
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
                    // 智能一键脱敏自动使用当前所选风格（像素 / 模糊 / 纯色）
                    redactStyle: liveSession.redactStyle
                ))
                // matchedText 仅存内存供右键菜单预览/加入白名单，绝不写入 AnnotationModel/磁盘/日志
                liveSession.recordAutoRedactMeta(kind: region.kind, matchedText: region.matchedText, rect: rect)
                kindCounts[region.kind, default: 0] += 1
                flashRects.append(rect)
            }

            if !newItems.isEmpty {
                liveSession.store.addBatch(newItems)
                self.toolbar?.refreshSelectionState()
                let breakdown = EditorSession.redactionBreakdownText(from: kindCounts)
                let suffix = liveSession.currentTool == .mosaic
                    ? "单击取消 / 右键豁免"
                    : "右键可豁免"
                let toastText = breakdown.isEmpty
                    ? "已脱敏 \(newItems.count) 处 · \(suffix)"
                    : "已脱敏 \(newItems.count) 处（\(breakdown)）· \(suffix)"
                self.editorWindow()?.overlayView.flashAutoRedactRects(flashRects)
                self.editorWindow()?.overlayView.showEditorToast(toastText, duration: 3.0)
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

    // MARK: - 二维码悬停快捷操作

    func copyDetectedQRCode(_ qr: DetectedQRCode) {
        guard !qr.payload.isEmpty else { return }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(qr.payload, forType: .string)
        Log.event(.ocr, "overlay.qr.copy", [
            "url": qr.isOpenableURL ? "1" : "0",
            "chars": "\(qr.payload.count)",
        ])
        let completion = self.completion
        end(restorePreviousApp: true, restoreSettingsFocus: true)
        self.completion = nil
        completion?(.cancelled)
        CaptureToast.show(
            message: qr.isOpenableURL ? "已复制二维码链接" : "已复制二维码内容",
            status: .ok
        )
    }

    func openDetectedQRCodeURL(_ url: URL) {
        guard let scheme = url.scheme?.lowercased(),
              ["http", "https", "mailto"].contains(scheme) else { return }
        Log.event(.ocr, "overlay.qr.open", ["scheme": scheme])
        let completion = self.completion
        end(restorePreviousApp: false, restoreSettingsFocus: false)
        self.completion = nil
        completion?(.cancelled)
        NSWorkspace.shared.open(url)
    }

    // MARK: - OCR / 贴图（端口驱动）

    func resolveCaptureContext(
        forGlobalRect rect: CGRect,
        fallbackApp: NSRunningApplication? = nil
    ) -> (sourceApp: String?, sourceBundleID: String?, windowTitle: String?) {
        WindowLocator.captureContext(
            forGlobalRect: rect,
            fallbackApp: fallbackApp ?? previousApp
        )
    }

    /// 异步启动 Desktop Grab 语义上下文抓取（全程在 AXElementProber 专用串行队列执行，主线程零 IPC）
    func startSemanticContextCapture(forGlobalRect rect: CGRect) -> Task<CaptureSemanticContextFile?, Never>? {
        guard rect.width >= 4, rect.height >= 4,
              let prober = AppCoordinatorShared.deps?.smartElementProber,
              prober.isAccessibilityTrusted(),
              let mainScreenHeight = NSScreen.screens.first?.frame.height,
              mainScreenHeight > 0 else {
            return nil
        }
        let excludingPID = getpid()
        return Task.detached(priority: .userInitiated) {
            await prober.captureSemanticContext(
                inGlobalRect: rect,
                mainScreenHeight: mainScreenHeight,
                excludingPID: excludingPID
            )
        }
    }

    private nonisolated static func makeSemanticContextProvider(
        from task: Task<CaptureSemanticContextFile?, Never>?
    ) -> (@Sendable () async -> CaptureSemanticContextFile?)? {
        guard let task else { return nil }
        return { await task.value }
    }

    func makeHistoryMetadata(
        for session: EditorSession,
        context: (sourceApp: String?, sourceBundleID: String?, windowTitle: String?)? = nil
    ) -> HistoryCaptureMetadata {
        let ctx = context ?? resolveCaptureContext(forGlobalRect: session.selectionGlobal)
        let semanticTask = pendingSemanticContextTask
        return HistoryCaptureMetadata(
            sourceApp: ctx.sourceApp,
            sourceBundleID: ctx.sourceBundleID,
            windowTitle: ctx.windowTitle,
            baseImage: session.baseImage,
            canvasSize: session.selectionGlobal.size,
            annotations: session.store.annotations,
            strokeWidth: session.strokeWidth,
            semanticContextProvider: Self.makeSemanticContextProvider(from: semanticTask)
        )
    }

    /// 取字 / 截图翻译：结构化识别当前合成图（文字 / 二维码 / Markdown 表格）→ 浮层展示（`autoTranslate: true` 时打开即离线翻译）
    func runOCR(autoTranslate: Bool = false) {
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

    func restoreEditorFocusAfterOCRPanelCloses() {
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
    func pinCurrentImage() {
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
    func captureImageForSmartDirect(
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
    func makeSmartDirectHistoryMetadata(for image: CGImage, rect: CGRect) -> HistoryCaptureMetadata {
        let ctx = resolveCaptureContext(forGlobalRect: rect)
        let semanticTask = startSemanticContextCapture(forGlobalRect: rect)
        return HistoryCaptureMetadata(
            sourceApp: ctx.sourceApp,
            sourceBundleID: ctx.sourceBundleID,
            windowTitle: ctx.windowTitle,
            baseImage: image,
            canvasSize: rect.size,
            annotations: [],
            strokeWidth: 2,
            semanticContextProvider: Self.makeSemanticContextProvider(from: semanticTask)
        )
    }

    /// 弹出 AI 宿主/档位切换选单（编辑态 ⌥⌘↵ 共用）
    func presentAIContextMenu() {
        toolbar?.presentAIContextMenu()
    }

    /// 编辑器一键发给 AI：若开启发送前脱敏守护则先做本地扫描，再合成记历史并直推
    func performSendToAI(tier: AIImageQualityTier? = nil, pinnedBundleID: String? = nil) {
        guard let session = editorSession else { return }
        let guardMode = AppCoordinatorShared.coordinator?.settings.aiSendRedactionGuard ?? .off
        let config = AppCoordinatorShared.coordinator?.settings.redactionConfig ?? .default
        // 关闭或无生效规则时保持 0ms 零额外开销直发
        guard guardMode != .off,
              config.hasAnyActiveRule,
              let recognizer = AppCoordinatorShared.deps?.textRecognizer else {
            completeSendToAI(tier: tier, pinnedBundleID: pinnedBundleID)
            return
        }
        guard !isCheckingAISendRedaction else { return }

        editorWindow()?.overlayView.flushPendingAnnotationForExport()
        let candidateImage = session.renderFinalImage()
        let canvasSize = session.selectionGlobal.size
        let epoch = overlaySessionEpoch
        isCheckingAISendRedaction = true
        editorWindow()?.overlayView.showEditorToast("发给 AI 前正在检查敏感信息…", duration: 0)

        Task { @MainActor [weak self] in
            defer {
                self?.isCheckingAISendRedaction = false
            }
            let regions: [DetectedSensitiveRegion]
            do {
                regions = try await recognizer.detectSensitiveRegions(candidateImage, config: config)
            } catch {
                guard let self, self.overlaySessionEpoch == epoch else { return }
                self.editorWindow()?.overlayView.hideEditorToast()
                Log.error(.editor, "aiSend.redact.detectFail", ["error": error.localizedDescription])
                // OCR 失败绝不永久阻断发送
                self.completeSendToAI(tier: tier, pinnedBundleID: pinnedBundleID)
                return
            }
            guard let self, self.overlaySessionEpoch == epoch, let liveSession = self.editorSession else { return }

            let existingMosaics: [CGRect] = liveSession.store.annotations.compactMap { ann in
                if case .mosaic(let r) = ann.shape { return r }
                return nil
            }
            var pendingHits: [(region: DetectedSensitiveRegion, rect: CGRect)] = []
            var kindCounts: [SensitiveKind: Int] = [:]
            for region in regions {
                let rect = SensitiveTextDetector.localRect(
                    fromNormalizedTopLeft: region.normalizedRect,
                    canvasSize: canvasSize
                )
                guard rect.width >= 4, rect.height >= 4 else { continue }
                let alreadyCovered = existingMosaics.contains {
                    SensitiveTextDetector.overlapRatio(rect, $0) >= 0.65
                } || pendingHits.contains {
                    SensitiveTextDetector.overlapRatio(rect, $0.rect) >= 0.65
                }
                if alreadyCovered { continue }
                pendingHits.append((region, rect))
                kindCounts[region.kind, default: 0] += 1
            }

            guard !pendingHits.isEmpty else {
                self.editorWindow()?.overlayView.hideEditorToast()
                self.completeSendToAI(tier: tier, pinnedBundleID: pinnedBundleID)
                return
            }

            switch guardMode {
            case .off:
                self.editorWindow()?.overlayView.hideEditorToast()
                self.completeSendToAI(tier: tier, pinnedBundleID: pinnedBundleID)
            case .autoRedact:
                self.applyAutoRedactionHits(pendingHits, to: liveSession)
                CaptureToast.show(message: "发给 AI 前已自动脱敏 \(pendingHits.count) 处", status: .ok)
                Log.event(.editor, "aiSend.redact.autoApplied", ["count": "\(pendingHits.count)"])
                self.editorWindow()?.overlayView.hideEditorToast()
                self.completeSendToAI(tier: tier, pinnedBundleID: pinnedBundleID)
            case .warn:
                self.editorWindow()?.overlayView.hideEditorToast()
                self.editorWindow()?.overlayView.flashAutoRedactRects(pendingHits.map(\.rect))
                let breakdown = EditorSession.redactionBreakdownText(from: kindCounts)
                self.presentAISendGuardPanel(
                    count: pendingHits.count,
                    breakdown: breakdown,
                    pendingHits: pendingHits,
                    tier: tier,
                    pinnedBundleID: pinnedBundleID
                )
            }
        }
    }

    func applyAutoRedactionHits(
        _ hits: [(region: DetectedSensitiveRegion, rect: CGRect)],
        to session: EditorSession
    ) {
        let mosaicStroke = max(3.5, session.strokeWidth)
        let items: [AnnotationModel] = hits.map { hit in
            session.recordAutoRedactMeta(kind: hit.region.kind, matchedText: hit.region.matchedText, rect: hit.rect)
            return AnnotationModel(
                shape: .mosaic(hit.rect),
                colorIndex: session.colorIndex,
                strokeWidth: mosaicStroke,
                text: nil,
                index: nil,
                isAutoRedacted: true,
                redactStyle: session.redactStyle
            )
        }
        session.store.addBatch(items)
        toolbar?.refreshSelectionState()
        editorWindow()?.overlayView.needsDisplay = true
    }

    func presentAISendGuardPanel(
        count: Int,
        breakdown: String,
        pendingHits: [(region: DetectedSensitiveRegion, rect: CGRect)],
        tier: AIImageQualityTier?,
        pinnedBundleID: String?
    ) {
        dismissAISendGuardPanel()
        guard let session = editorSession else { return }
        let overlayLevel = editorWindow()?.level ?? .screenSaver
        let panel = AISendRedactionGuardPanel(
            count: count,
            breakdown: breakdown,
            level: NSWindow.Level(rawValue: overlayLevel.rawValue + 1),
            onRedactAndSend: { [weak self] in
                guard let self, let liveSession = self.editorSession else { return }
                self.dismissAISendGuardPanel()
                self.applyAutoRedactionHits(pendingHits, to: liveSession)
                CaptureToast.show(message: "已脱敏 \(count) 处并发给 AI", status: .ok)
                Log.event(.editor, "aiSend.redact.confirmed", ["count": "\(count)"])
                self.completeSendToAI(tier: tier, pinnedBundleID: pinnedBundleID)
            },
            onSendOriginal: { [weak self] in
                guard let self else { return }
                self.dismissAISendGuardPanel()
                Log.event(.editor, "aiSend.redact.skipped", ["count": "\(count)"])
                self.completeSendToAI(tier: tier, pinnedBundleID: pinnedBundleID)
            },
            onCancel: { [weak self] in
                guard let self else { return }
                self.dismissAISendGuardPanel()
                if let win = self.editorWindow() {
                    win.makeKeyAndOrderFront(nil)
                    _ = win.makeFirstResponder(win.overlayView)
                }
                Log.event(.editor, "aiSend.redact.cancelled", ["count": "\(count)"])
            }
        )
        panel.show(centeredAbove: session.selectionGlobal, on: session.screen)
        aiSendGuardPanel = panel
    }

    func completeSendToAI(tier: AIImageQualityTier? = nil, pinnedBundleID: String? = nil) {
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

    func finishSmartDirectSendToAI(image: CGImage, rect: CGRect) {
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

    func finishSmartDirectPin(image: CGImage, rect: CGRect, on screen: NSScreen) {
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

    func finishSmartDirectOCR(image: CGImage, rect: CGRect, on screen: NSScreen) {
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

    func restoreFocusAfterSmartDirectOCRPanelCloses() {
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
                let semanticTask = startSemanticContextCapture(forGlobalRect: rect)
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
                                strokeWidth: 2,
                                semanticContextProvider: Self.makeSemanticContextProvider(from: semanticTask)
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

}

/// 发给 AI 前检测到未遮挡敏感信息时的非模态浮层确认卡（绝不调用 runModal，支持 Return/Esc 快捷决策）
@MainActor
final class AISendRedactionGuardPanel: NSPanel {
    private let onRedactAndSend: () -> Void
    private let onSendOriginal: () -> Void
    private let onCancel: () -> Void
    private var didDismiss = false

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    init(
        count: Int,
        breakdown: String,
        level: NSWindow.Level,
        onRedactAndSend: @escaping () -> Void,
        onSendOriginal: @escaping () -> Void,
        onCancel: @escaping () -> Void
    ) {
        self.onRedactAndSend = onRedactAndSend
        self.onSendOriginal = onSendOriginal
        self.onCancel = onCancel

        super.init(
            contentRect: NSRect(x: 0, y: 0, width: 420, height: 108),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        self.level = level
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        appearance = NSAppearance(named: .darkAqua)

        let container = NSVisualEffectView()
        container.material = .hudWindow
        container.blendingMode = .withinWindow
        container.state = .active
        container.wantsLayer = true
        container.layer?.cornerRadius = 14
        container.layer?.cornerCurve = .continuous
        container.layer?.masksToBounds = true
        container.layer?.borderWidth = 0.75
        container.layer?.borderColor = NSColor.white.withAlphaComponent(0.18).cgColor
        container.translatesAutoresizingMaskIntoConstraints = false

        let root = NSView()
        root.wantsLayer = true
        root.addSubview(container)

        let titleText = breakdown.isEmpty
            ? "发现 \(count) 处疑似敏感信息"
            : "发现 \(count) 处疑似敏感信息（\(breakdown)）"
        let titleLabel = NSTextField(labelWithString: titleText)
        titleLabel.font = .systemFont(ofSize: 13, weight: .semibold)
        titleLabel.textColor = .white.withAlphaComponent(0.95)
        titleLabel.lineBreakMode = .byTruncatingTail

        let subtitleLabel = NSTextField(labelWithString: "截图即将发往 AI，建议先本地脱敏后再发送。")
        subtitleLabel.font = .systemFont(ofSize: 11.5, weight: .regular)
        subtitleLabel.textColor = .white.withAlphaComponent(0.72)

        let textStack = NSStackView(views: [titleLabel, subtitleLabel])
        textStack.orientation = .vertical
        textStack.alignment = .leading
        textStack.spacing = 3

        let icon = NSImageView()
        if let sym = NSImage(systemSymbolName: "exclamationmark.shield.fill", accessibilityDescription: nil) {
            icon.image = sym
            icon.contentTintColor = DesignTokens.statusWarn
        }
        icon.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            icon.widthAnchor.constraint(equalToConstant: 20),
            icon.heightAnchor.constraint(equalToConstant: 20),
        ])

        let headerStack = NSStackView(views: [icon, textStack])
        headerStack.orientation = .horizontal
        headerStack.alignment = .centerY
        headerStack.spacing = 10

        let redactBtn = NSButton(title: "脱敏并发送 (⏎)", target: self, action: #selector(redactTapped))
        redactBtn.bezelStyle = .rounded
        redactBtn.controlSize = .small
        redactBtn.keyEquivalent = "\r"
        if #available(macOS 14.0, *) {
            redactBtn.hasDestructiveAction = false
        }
        redactBtn.contentTintColor = .white
        redactBtn.bezelColor = DesignTokens.accent

        let originalBtn = NSButton(title: "仍发原图", target: self, action: #selector(originalTapped))
        originalBtn.bezelStyle = .rounded
        originalBtn.controlSize = .small

        let cancelBtn = NSButton(title: "取消", target: self, action: #selector(cancelTapped))
        cancelBtn.bezelStyle = .rounded
        cancelBtn.controlSize = .small
        cancelBtn.keyEquivalent = "\u{1b}"

        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)

        let buttonRow = NSStackView(views: [spacer, cancelBtn, originalBtn, redactBtn])
        buttonRow.orientation = .horizontal
        buttonRow.alignment = .centerY
        buttonRow.spacing = 8

        let mainStack = NSStackView(views: [headerStack, buttonRow])
        mainStack.orientation = .vertical
        mainStack.alignment = .leading
        mainStack.spacing = 12
        mainStack.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(mainStack)

        NSLayoutConstraint.activate([
            container.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            container.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            container.topAnchor.constraint(equalTo: root.topAnchor),
            container.bottomAnchor.constraint(equalTo: root.bottomAnchor),

            mainStack.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 16),
            mainStack.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -16),
            mainStack.topAnchor.constraint(equalTo: container.topAnchor, constant: 14),
            mainStack.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -14),

            buttonRow.widthAnchor.constraint(equalTo: mainStack.widthAnchor),
        ])

        contentView = root
        let fit = container.fittingSize
        setContentSize(CGSize(width: max(390, min(520, fit.width)), height: max(96, fit.height)))
    }

    func show(centeredAbove rect: CGRect, on screen: NSScreen) {
        let visible = screen.visibleFrame
        let size = frame.size
        var x = rect.midX - size.width / 2
        x = min(max(x, visible.minX + 12), visible.maxX - size.width - 12)
        var y = rect.maxY + 14
        if y + size.height > visible.maxY - 12 {
            y = max(visible.minY + 12, rect.midY - size.height / 2)
        }
        setFrameOrigin(CGPoint(x: x.rounded(), y: y.rounded()))
        makeKeyAndOrderFront(nil)
    }

    func dismiss() {
        guard !didDismiss else { return }
        didDismiss = true
        orderOut(nil)
    }

    override func cancelOperation(_ sender: Any?) {
        onCancel()
    }

    override func keyDown(with event: NSEvent) {
        switch Int(event.keyCode) {
        case kVK_Return, kVK_ANSI_KeypadEnter:
            onRedactAndSend()
        case kVK_Escape:
            onCancel()
        default:
            super.keyDown(with: event)
        }
    }

    @objc private func redactTapped() {
        onRedactAndSend()
    }

    @objc private func originalTapped() {
        onSendOriginal()
    }

    @objc private func cancelTapped() {
        onCancel()
    }
}
