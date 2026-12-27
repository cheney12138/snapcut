import AppKit
import Carbon.HIToolbox
import CoreGraphics

@MainActor
extension OverlayController {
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

    func onlineDisplayDescriptors() -> [DisplayRecordingDescriptor] {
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

    func buildDualDisplayBarState() -> RecordingControlBar.DualDisplayBarState {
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

    func participatingRecordingScreens() -> [NSScreen] {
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

    func makeRecordingControlBar(options: RecordingOptions) -> RecordingControlBar {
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

    func enterRecordingPreparing(format: RecordingFormat, rect: CGRect, screen: NSScreen) {
        if AppCoordinatorShared.coordinator?.isRecordingExporting == true {
            CaptureToast.show(message: "上一段录屏正在后台导出，请稍候…", status: .warn)
            perform(action: .cancel)
            return
        }
        stopCursorScreenFollow()
        // 录屏准备态不再需要智能框选与冻结帧：释放 AX 会话租约、取消在途采集/Vision 并清空缓存纹理
        endSmartSessionIfNeeded()
        for (_, task) in displayCaptureTasks {
            task.cancel()
        }
        displayCaptureTasks.removeAll()
        cancelSmartVisionTasks()
        frozenImages.removeAll()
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

    func enterDualDisplayPreparing(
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
        for (_, task) in displayCaptureTasks {
            task.cancel()
        }
        displayCaptureTasks.removeAll()
        cancelSmartVisionTasks()
        frozenImages.removeAll()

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

    func refreshDualDisplayLayoutAndBar(animated: Bool) {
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

    func toggleDualDisplayRecordingMode() {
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

    func selectDualDisplayPair(_ ids: [CGDirectDisplayID]) {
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

    func toggleSwapDualDisplayOrder() {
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

    func downgradeFromDualToSinglePreparing(toastMessage: String?) {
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

    func installRecordingScreenParametersObserver() {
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

    func handleScreenParametersChangedDuringRecording() {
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

    func startDualDisplayRecordingCountdown(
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
        for win in windows { win.orderOut(nil) }
        let dualRegions = layout.slots.compactMap { slot -> (rect: CGRect, screenFrame: CGRect)? in
            guard let screen = DisplayRegistry.screen(forDisplayID: slot.displayID) else { return nil }
            return (rect: screen.frame, screenFrame: screen.frame)
        }
        showRecordingBorderStrips(regions: dualRegions, mode: .recording)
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
                self.recordingBorderStrips?.stop()
                self.recordingBorderStrips = nil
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
    func startRecordingCountdown(rect: CGRect, screen: NSScreen, displayID: CGDirectDisplayID) {
        isRecordingCountdownActive = true
        // 会话级 Esc 先注销：把 Esc 交给 CountdownHUD 接管（两个 Carbon 热键同注册会抢键）
        unregisterOverlayEscapeHotKey()
        recordingControlBar?.hideTooltip()
        recordingControlBar?.orderOut(nil)
        for win in windows where win.owningScreen == screen {
            win.enterRecordingActiveMode(globalRect: rect, paused: false)
        }
        for win in windows { win.orderOut(nil) }
        showRecordingBorderStrips(regions: [(rect: rect, screenFrame: screen.frame)], mode: .recording)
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
    func restoreRecordingPreparingFromCountdown(rect: CGRect, screen: NSScreen) {
        recordingBorderStrips?.stop()
        recordingBorderStrips = nil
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
    func launchRecordingNow(rect: CGRect, screen: NSScreen, displayID: CGDirectDisplayID) {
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
            recordingControlBar?.updateLiveAnnotationState(LiveAnnotationBoardState(), animated: false)
        }
        recordingIncludedOverlayWindowIDs = includedOverlayWindowIDs

        recordingPhase = .recording(elapsed: 0)
        for win in windows where win.owningScreen == screen {
            win.enterRecordingActiveMode(globalRect: rect, paused: false)
        }
        for win in windows { win.orderOut(nil) }
        showRecordingBorderStrips(regions: [(rect: rect, screenFrame: screen.frame)], mode: .recording)
        recordingControlBar?.updatePhase(.recording(elapsed: 0), anchorGlobalRect: rect, on: screen)

        let controlBarWindowID = recordingControlBar?.panelWindowID
        let controlBarIntersects = recordingControlBar?.targetVisualFrameGlobal.intersects(rect) ?? false
        recordingControlBarIntersectsRegion = controlBarIntersects

        let request = ScreenRecordingRequest(
            regionGlobal: rect,
            displayID: displayID,
            screenFrame: screen.frame,
            backingScale: screen.backingScaleFactor,
            preferDisplayP3: screen.canRepresent(.p3),
            options: effectiveOptions,
            outputURL: dest.url,
            isTemporaryFile: dest.isTemporary,
            includedOverlayWindowIDs: includedOverlayWindowIDs,
            controlBarWindowID: controlBarWindowID,
            controlBarIntersectsRegion: controlBarIntersects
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

        recordingControlBar?.onVisualFrameChanged = { [weak self] visualRect in
            guard let self,
                  self.recordingMultiDisplayLayout == nil,
                  let rect = self.recordingRegionGlobal,
                  let phase = self.recordingPhase,
                  let recorder = AppCoordinatorShared.deps?.recording,
                  recorder.isRecording else {
                return
            }
            switch phase {
            case .recording, .paused:
                break
            case .preparing, .finalizing:
                return
            }
            let intersects = visualRect.intersects(rect)
            guard intersects != self.recordingControlBarIntersectsRegion else { return }
            self.recordingControlBarIntersectsRegion = intersects
            let barWindowID = self.recordingControlBar?.panelWindowID
            Task { @MainActor in
                await recorder.updateControlBarIntersectsRegion(intersects, windowID: barWindowID)
            }
        }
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

    func launchDualDisplayRecordingNow(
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
        for win in windows { win.orderOut(nil) }
        let dualRegions = layout.slots.compactMap { slot -> (rect: CGRect, screenFrame: CGRect)? in
            guard let screen = DisplayRegistry.screen(forDisplayID: slot.displayID) else { return nil }
            return (rect: screen.frame, screenFrame: screen.frame)
        }
        showRecordingBorderStrips(regions: dualRegions, mode: .recording)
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

    func handleRecordingEvent(_ event: ScreenRecordingEvent) {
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
            recordingBorderStrips?.stop()
            recordingBorderStrips = nil
            recordingIncludedOverlayWindowIDs.removeAll()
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
            updateRecordingBorderStripsMode()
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
            updateRecordingBorderStripsMode()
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
    func registerRecordingActiveHotKeys(isMP4: Bool, allowDraw: Bool = true) {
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

    func unregisterRecordingActiveHotKeys() {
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

    func showRecordingBorderStrips(
        regions: [(rect: CGRect, screenFrame: CGRect)],
        mode: RecordingRegionBorderView.BorderMode
    ) {
        if recordingBorderStrips == nil {
            recordingBorderStrips = RecordingBorderStripController()
        }
        recordingBorderStrips?.show(regions: regions, mode: mode)
    }

    func updateRecordingBorderStripsMode() {
        guard let strips = recordingBorderStrips else { return }
        if case .paused = recordingPhase {
            strips.setMode(.paused)
        } else if recordingDrawOverlay?.state.isDrawingMode == true {
            strips.setMode(.annotating)
        } else {
            strips.setMode(.recording)
        }
    }

    func toggleRecordingDrawMode() {
        if let drawOverlay = recordingDrawOverlay {
            setRecordingDrawMode(!drawOverlay.state.isDrawingMode)
        } else {
            setRecordingDrawMode(true)
        }
    }

    func setRecordingDrawMode(_ active: Bool) {
        if active {
            guard case .recording = recordingPhase,
                  !isStoppingRecording,
                  recordingOptions.format == .mp4,
                  recordingMultiDisplayLayout == nil,
                  let rect = recordingRegionGlobal else {
                return
            }
            if recordingDrawOverlay == nil {
                let drawOverlay = RecordingDrawOverlayController(regionGlobal: rect)
                drawOverlay.onStateChanged = { [weak self] state in
                    guard let self else { return }
                    self.recordingControlBar?.updateLiveAnnotationState(state, animated: true)
                    self.updateRecordingBorderStripsMode()
                }
                drawOverlay.onExitDrawingModeRequested = { [weak self] in
                    self?.setRecordingDrawMode(false)
                }
                recordingDrawOverlay = drawOverlay
                if let drawWindowID = drawOverlay.start() {
                    if !recordingIncludedOverlayWindowIDs.contains(drawWindowID) {
                        recordingIncludedOverlayWindowIDs.append(drawWindowID)
                    }
                    let ids = recordingIncludedOverlayWindowIDs
                    Task { @MainActor in
                        await AppCoordinatorShared.deps?.recording.updateIncludedOverlayWindowIDs(ids)
                    }
                }
            }
            // 若用户录屏途中切换过其他 App，进入画板前刷新焦点归还目标，退出画板时准确还回当前被录 App
            if !NSApp.isActive,
               let front = NSWorkspace.shared.frontmostApplication,
               front.processIdentifier != NSRunningApplication.current.processIdentifier {
                previousApp = front
                previousAppPID = Int(front.processIdentifier)
            }
            recordingDrawOverlay?.setDrawingActive(true)
        } else {
            guard let drawOverlay = recordingDrawOverlay else { return }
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
        recordingBorderStrips?.stop()
        recordingBorderStrips = nil
        recordingIncludedOverlayWindowIDs.removeAll()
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

    func teardownRecordingSession() {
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
        recordingBorderStrips?.stop()
        recordingBorderStrips = nil
        recordingIncludedOverlayWindowIDs.removeAll()
        recordingControlBarIntersectsRegion = false
        recordingControlBar?.onVisualFrameChanged = nil
        recordingControlBar?.dismiss()
        recordingControlBar = nil
        for win in windows {
            win.exitRecordingMode()
        }
    }
}
