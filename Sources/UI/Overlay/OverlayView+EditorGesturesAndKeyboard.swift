import AppKit
import Carbon.HIToolbox
import CoreGraphics

@MainActor
extension OverlayView {
    // MARK: - 编辑态手势（标注绘制）

    func handleEditorMouseDown(_ point: CGPoint, event: NSEvent) {
        Log.event(.editor, "editor.mousedown", [
            "pt": "\(Int(point.x)),\(Int(point.y))",
            "tool": editorSession?.currentTool.label ?? "none",
            "contains": "\(editorRectLocal.contains(point))",
            "clicks": "\(event.clickCount)",
        ])
        guard let session = editorSession else { return }

        // 1) 手柄优先：拖手柄改选区（Snow Shot 同款「快速选区修改」）
        if let edge = SelectionGeometry.edge(atLocal: point, in: editorRectLocal) {
            editGesture = .resize(edge: edge, startRect: editorRectLocal)
            controller.setEditorCanvasInteractionActive(true)
            Log.event(.overlay, "selection.resize.begin", ["edge": "\(edge)"])
            return
        }

        // 2) 空格 + 选区内拖拽 = 整体移动（保留）
        if spacePressed && editorRectLocal.contains(point) {
            editGesture = .move(startRect: editorRectLocal, startPoint: point)
            controller.setEditorCanvasInteractionActive(true)
            return
        }

        // 3) 常规标注：点击在选区外忽略（R7：移出选区不生效）
        guard editorRectLocal.contains(point) else { return }

        let annotPt = localToAnnotation(point)

        // 3.2) 像素测距模式（F6）：单击直接定格吸附标尺，拖拽 ≥ 4pt 自动回落轴对齐手拉标尺
        if isRulerActive {
            rulerMouseDownStart = annotPt
            rulerMouseDownProbe = currentRulerProbe
            shiftKeyHeldInEditor = event.modifierFlags.contains(.shift)
            return
        }

        // 3.5) 双击任意已有 `.text` 标注 = 原地改字（全工具态可用；已有输入框时不抢）
        if textField == nil,
           event.clickCount >= 2,
           let idx = hitTestExistingAnnotation(at: annotPt, for: session.currentTool),
           case .text = session.store.annotations[idx].shape {
            beginInlineReeditText(atIndex: idx)
            return
        }

        // 3.6) 智能混合编辑：任意工具下（textField == nil）均可点选/拖动/缩放已有标注，点击空白立即顺滑画新标注
        if textField == nil {
            // 新的手势开始：丢掉上一轮可能残留的样式预览快照
            stylePreviewSnapshot = nil
            // ① 当前选中标注的操控柄优先（贴着角/端点的拖拽走缩放，不切走当前画笔）
            if let sel = selectedAnnotationIndex, session.store.annotations.indices.contains(sel) {
                let annot = session.store.annotations[sel]
                if let handle = AnnotationEditorGeometry.hitTestHandle(
                    at: annotPt, for: annot, textSize: measuredTextSize(for: annot)
                ) {
                    selectedAnnotationIndex = sel
                    suppressSelectionPillForSequence = false
                    editGesture = .editAnnotation(
                        index: sel,
                        handle: handle,
                        startPoint: annotPt,
                        initialAnnotation: annot,
                        preMutationSnapshot: session.store.annotations
                    )
                    Log.event(.editor, "editor.annotation.handle", ["handle": "\(handle)"])
                    needsDisplay = true
                    controller.refreshToolbar()
                    return
                }
            }
            // ② 本体命中：单击选中（按住同一手势即可直接拖走，保留当前画笔激活态）
            // 例外：`.mosaic` 工具下点中自动脱敏块仍走「单击取消该处脱敏」专属手势，与 pointingHand 光标提示一致
            if let idx = hitTestExistingAnnotation(at: annotPt, for: session.currentTool),
               !(session.currentTool == .mosaic && session.store.annotations[idx].isAutoRedacted) {
                let annot = session.store.annotations[idx]
                selectedAnnotationIndex = idx
                hoveredAnnotationIndex = idx
                hoveredAnnotationHandle = .body
                suppressSelectionPillForSequence = false
                editGesture = .editAnnotation(
                    index: idx,
                    handle: .body,
                    startPoint: annotPt,
                    initialAnnotation: annot,
                    preMutationSnapshot: session.store.annotations
                )
                Log.event(.editor, "editor.annotation.select", ["index": "\(idx)", "shape": "\(annot.shape)"])
                needsDisplay = true
                controller.refreshToolbar()
                return
            }
            // ③ 点击空白处：清选中后直接继续走下面工具分支，不吞掉这次点击/起拖
            if selectedAnnotationIndex != nil {
                selectedAnnotationIndex = nil
                hoveredAnnotationIndex = nil
                hoveredAnnotationHandle = nil
                suppressSelectionPillForSequence = false
                needsDisplay = true
                controller.refreshToolbar()
            }
        } else if session.currentTool != .text {
            commitTextFieldIfNeeded()
            return
        }

        switch session.currentTool {
        case .none:
            handleSelectionToolMouseDown(at: point, annotationPoint: annotPt, clickCount: event.clickCount)
        case .text:
            beginTextEditing(at: annotPt)
        case .sequence:
            controller.addAnnotation(AnnotationModel(
                shape: .sequence(anchor: annotPt),
                colorIndex: session.colorIndex,
                strokeWidth: session.strokeWidth,
                index: session.store.nextSequenceNumber()
            ))
            selectedAnnotationIndex = session.store.annotations.count - 1
            suppressSelectionPillForSequence = true
            controller.refreshToolbar()
        case .arrow:
            pendingStartPoint = localToAnnotation(point)
            pendingAnnotation = AnnotationModel(
                shape: .arrow(from: localToAnnotation(point), to: localToAnnotation(point)),
                colorIndex: session.colorIndex, strokeWidth: session.strokeWidth, text: nil, index: nil
            )
            controller.setEditorCanvasInteractionActive(true)
        case .rect, .mosaic, .spotlight:
            Log.event(.editor, "editor.shape.begin", [
            "tool": session.currentTool.label,
            "a0": "\(localToAnnotation(point))",
            "erl": "\(Int(editorRectLocal.minX)),\(Int(editorRectLocal.minY)),\(Int(editorRectLocal.width)),\(Int(editorRectLocal.height))",
        ])
            pendingStartPoint = localToAnnotation(point)
            let startRect = CGRect(origin: point, size: .zero)
            let initialShape: AnnotationModel.Shape
            switch session.currentTool {
            case .mosaic: initialShape = .mosaic(annotationRect(startRect))
            case .spotlight: initialShape = .spotlight(annotationRect(startRect))
            default: initialShape = .rect(annotationRect(startRect))
            }
            pendingAnnotation = AnnotationModel(
                shape: initialShape,
                colorIndex: session.colorIndex,
                strokeWidth: session.strokeWidth,
                text: nil,
                index: nil,
                // 新画标注直接采用当前会话风格（马赛克像素/模糊、聚光灯圆角/压暗浓度）
                redactStyle: session.redactStyle,
                spotlightCornerStyle: session.spotlightCornerStyle,
                spotlightDimOpacity: session.spotlightDimOpacity
            )
            controller.setEditorCanvasInteractionActive(true)
        case .highlight:
            pendingStartPoint = localToAnnotation(point)
            pendingAnnotation = AnnotationModel(
                shape: .highlight(from: localToAnnotation(point), to: localToAnnotation(point)),
                colorIndex: session.colorIndex, strokeWidth: session.strokeWidth, text: nil, index: nil
            )
            controller.setEditorCanvasInteractionActive(true)
        case .ellipse:
            // 圆心圈选：按下点 = 圆心，拖动半径实时更新
            pendingStartPoint = localToAnnotation(point)
            let c = localToAnnotation(point)
            pendingAnnotation = AnnotationModel(
                shape: .ellipse(center: c, radiusX: 0, radiusY: 0),
                colorIndex: session.colorIndex, strokeWidth: session.strokeWidth, text: nil, index: nil
            )
            controller.setEditorCanvasInteractionActive(true)
        }
        needsDisplay = true
    }

    /// `.none` 工具态空白处手势（独立图双击缩放 / 拖动整体移动选区；操控柄与本体命中已在前置智能混合路由处理）
    func handleSelectionToolMouseDown(at point: CGPoint, annotationPoint annotPt: CGPoint, clickCount: Int) {
        if isStandaloneImage && clickCount >= 2 {
            toggleStandaloneDoubleClickZoom(at: point)
            return
        }
        // 无工具默认态（用户裁定）：拖动 = 整体移动选区（不用按空格）
        editGesture = .move(startRect: editorRectLocal, startPoint: point)
        controller.setEditorCanvasInteractionActive(true)
    }

    func syncToolbarForLiveSelection() {
        guard let screen = hostScreen ?? NSScreen.main else { return }
        controller.repositionToolbar(forLiveSelectionGlobal: convertToGlobalRect(editorRectLocal), on: screen)
    }

    func handleEditorDragged(_ point: CGPoint) {
        switch editGesture {
        case .resize(let edge, let startRect):
            if isStandaloneImage, let session = editorSession {
                let (minW, maxW, nativeW, aspect) = standaloneWidthBounds(for: session)
                editorRectLocal = SelectionGeometry.resizedAspectLocked(
                    startRect, edge: edge, to: point, aspect: aspect,
                    minWidth: minW, maxWidth: maxW
                )
                let pct = Int(round((editorRectLocal.width / max(1, nativeW)) * 100))
                showStandaloneZoomHUD("\(pct)%")
            } else {
                editorRectLocal = SelectionGeometry.resized(
                    startRect, edge: edge, to: point, limit: bounds
                )
            }
            syncToolbarForLiveSelection()
            needsDisplay = true
            return
        case .move(let startRect, let startPoint):
            let delta = CGSize(width: point.x - startPoint.x, height: point.y - startPoint.y)
            if isStandaloneImage {
                editorRectLocal = SelectionGeometry.movedPartiallyVisible(startRect, by: delta, in: bounds)
            } else {
                editorRectLocal = SelectionGeometry.moved(startRect, by: delta, limit: bounds)
            }
            syncToolbarForLiveSelection()
            needsDisplay = true
            return
        case .editAnnotation(let index, let handle, let startPoint, let initialAnnotation, _):
            // 已画标注二次编辑：每帧用「按下快照 + 累计 delta」重算，幂等无漂移
            let annotPt = localToAnnotation(point)
            let delta = CGSize(width: annotPt.x - startPoint.x, height: annotPt.y - startPoint.y)
            if hypot(delta.width, delta.height) > 2 {
                controller.setEditorCanvasInteractionActive(true)
            }
            let updated = AnnotationEditorGeometry.transformed(
                initialAnnotation, handle: handle, delta: delta
            )
            editorSession?.store.previewReplace(at: index, with: updated)
            needsDisplay = true
            return
        case .none:
            break
        }

        // 像素测距拖拽回落（F6）：按下后位移 ≥ 4pt 自动转为轴对齐自由手拉标尺
        if let start = rulerMouseDownStart, let session = editorSession {
            let a = localToAnnotation(point)
            if pendingAnnotation != nil || hypot(a.x - start.x, a.y - start.y) >= 4 {
                let snapped = PixelRulerProbe.axisSnappedLine(from: start, to: a)
                let showPx = NSEvent.modifierFlags.contains(.shift)
                shiftKeyHeldInEditor = showPx
                pendingStartPoint = snapped.from
                pendingAnnotation = AnnotationModel(
                    shape: .ruler(from: snapped.from, to: snapped.to),
                    colorIndex: session.colorIndex,
                    strokeWidth: 2,
                    rulerShowPixels: showPx
                )
                controller.setEditorCanvasInteractionActive(true)
                needsDisplay = true
            }
            return
        }

        guard var pending = pendingAnnotation else { return }
        let a = localToAnnotation(point)
        switch pending.shape {
        case .arrow(_, _):
            pending.shape = .arrow(from: pendingStartPoint ?? a, to: a)
        case .highlight(let from, _):
            pending.shape = .highlight(from: from, to: a)
        case .rect:
            pending.shape = .rect(rectFromPoints(pendingStartPoint ?? a, a))
        case .mosaic:
            pending.shape = .mosaic(rectFromPoints(pendingStartPoint ?? a, a))
        case .spotlight:
            // ⇧ 锁正方形（与矩形工具同款体验）
            pending.shape = .spotlight(rectFromPoints(
                pendingStartPoint ?? a, a,
                lockSquare: NSEvent.modifierFlags.contains(.shift)
            ))
        case .ellipse(let center, _, _):
            pending.shape = .ellipse(
                center: center,
                radiusX: a.x - center.x,
                radiusY: a.y - center.y
            )
        default:
            break
        }
        pendingAnnotation = pending
        needsDisplay = true
    }

    // MARK: - 选区调整提交

    /// 当前选区在会话里的本地坐标（Y 向下），用于算标注平移量
    func sessionLocalRect() -> CGRect {
        guard let session = editorSession, let frame = window?.frame else { return .zero }
        let g = session.selectionGlobal
        return CGRect(
            x: g.minX - frame.minX,
            y: frame.maxY - g.maxY,
            width: g.width, height: g.height
        )
    }

    /// 选区调整后夺回键盘路由（病例：拖手柄后 frontmost 变回终端 App，
    /// 之后的 Enter/Esc/方向键全部落到别的 App，编辑器看起来"僵死"）
    func reclaimKeyboard() {
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
        window?.makeFirstResponder(self)
        controller.ensureActivation(reason: "selection.adjust")
        Log.event(.editor, "editor.focus.reclaim", [
            "active": "\(NSApp.isActive)",
            "keyWin": "\(window?.isKeyWindow ?? false)",
            "front": NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "?",
        ])
    }

    /// 将选区对齐到屏幕物理像素格（如 2x Retina 按 0.5pt 取整），保证裁剪与 1:1 绘制零亚像素偏移
    func snapToPixelGrid(_ rect: CGRect) -> CGRect {
        guard !isStandaloneImage else { return rect }
        let scale = max(1, window?.backingScaleFactor ?? 2)
        let invScale = 1.0 / scale
        let minX = max(0, (rect.minX * scale).rounded() * invScale)
        let minY = max(0, (rect.minY * scale).rounded() * invScale)
        let maxX = min(bounds.width, (rect.maxX * scale).rounded() * invScale)
        let maxY = min(bounds.height, (rect.maxY * scale).rounded() * invScale)
        return CGRect(
            x: minX,
            y: minY,
            width: max(invScale, maxX - minX),
            height: max(invScale, maxY - minY)
        )
    }

    func commitSelectionResize() {
        guard editorSession != nil, let screen = hostScreen else { return }
        let oldLocal = sessionLocalRect()
        editorRectLocal = snapToPixelGrid(editorRectLocal)
        let newLocal = editorRectLocal
        let offset = SelectionGeometry.annotationOffset(old: oldLocal, new: newLocal)
        let global = convertToGlobalRect(newLocal)
        controller.adjustSelection(to: global, on: screen, annotationOffset: offset)
        reclaimKeyboard()
        Log.event(.overlay, "selection.resize.commit", [
            "ptW": "\(Int(newLocal.width))", "ptH": "\(Int(newLocal.height))",
        ])
    }

    func commitSelectionMove() {
        guard editorSession != nil, let screen = hostScreen else { return }
        let oldLocal = sessionLocalRect()
        editorRectLocal = snapToPixelGrid(editorRectLocal)
        let newLocal = editorRectLocal
        let offset = SelectionGeometry.annotationOffset(old: oldLocal, new: newLocal)
        let global = convertToGlobalRect(newLocal)
        controller.adjustSelection(to: global, on: screen, annotationOffset: offset)
        reclaimKeyboard()
    }

    /// 取色闭环：采样冻结帧光标处像素 → 记录历史 → 按当前格式写剪贴板 → 音效 + 色卡轻提示 → 按需结束会话
    func copyColorUnderCursor(keepOverlayOpen: Bool = false) {
        guard let sampler = frozenSampler, let frozen = frozenImage else { return }
        let px = Int(cursorLocal.x / max(1, bounds.width) * CGFloat(frozen.width))
        let py = Int(cursorLocal.y / max(1, bounds.height) * CGFloat(frozen.height))
        guard let rgba = sampler.rgba(x: px, y: py) else { return }
        let updatedStack = ColorHistoryStore.record(
            r: UInt8(clamping: rgba.r),
            g: UInt8(clamping: rgba.g),
            b: UInt8(clamping: rgba.b)
        )
        recentColorHistory = updatedStack.entries
        let formatted = sampler.formatted(x: px, y: py, format: colorCopyFormat)
        let secondary = sampler.secondaryInfo(x: px, y: py, format: colorCopyFormat)
        _ = AppCoordinatorShared.deps?.clipboard.writeText(formatted)
        CaptureSoundPlayer.play()
        Log.event(.overlay, "overlay.copyColor", [
            "format": colorCopyFormat.rawValue,
            "value": formatted,
            "x": "\(px)", "y": "\(py)",
            "continuous": "\(keepOverlayOpen)",
        ])
        if keepOverlayOpen {
            if usesGPUSelectionChrome {
                syncMagnifier()
            } else {
                needsDisplay = true
            }
        } else {
            controller.perform(action: .cancel)
        }
        CaptureToast.showColorCopied(
            formatted: formatted,
            secondary: secondary,
            r: rgba.r, g: rgba.g, b: rgba.b
        )
    }

    /// 复刻选中标注（⌘D）；返回 true = 消费此次按键
    @discardableResult
    func duplicateSelectedAnnotationIfNeeded() -> Bool {
        guard phase == .editing,
              !scrollMode,
              recordingMode == .none,
              textField == nil,
              editingTextAnnotationIndex == nil,
              let session = editorSession,
              let idx = selectedAnnotationIndex,
              let newIdx = session.duplicateAnnotation(at: idx) else {
            return false
        }
        selectedAnnotationIndex = newIdx
        hoveredAnnotationIndex = newIdx
        hoveredAnnotationHandle = .body
        suppressSelectionPillForSequence = false
        stylePreviewSnapshot = nil
        controller.refreshToolbar()
        needsDisplay = true
        Log.event(.editor, "editor.annotation.duplicate", [
            "from": "\(idx)",
            "to": "\(newIdx)",
        ])
        return true
    }

    /// ⇧C：轮换取色格式（HEX → RGB → HSL）并落盘，不关遮罩（可直接接着取下一个颜色）
    func cycleColorCopyFormat() {
        colorCopyFormat = colorCopyFormat.next()
        ColorCopyFormat.persisted = colorCopyFormat
        if usesGPUSelectionChrome {
            syncMagnifier()
        } else {
            needsDisplay = true
        }
        Log.event(.overlay, "overlay.colorFormat", ["format": colorCopyFormat.rawValue])
    }

    /// 方向键微调选中标注；返回 true = 吃掉这次方向键（不动整个选区框）
    @discardableResult
    func nudgeSelectedAnnotation(dx: CGFloat, dy: CGFloat) -> Bool {
        guard let session = editorSession,
              let idx = selectedAnnotationIndex,
              session.store.annotations.indices.contains(idx) else { return false }
        let moved = session.store.annotations[idx].offsetBy(dx: dx, dy: dy)
        session.store.replace(at: idx, with: moved)
        controller.refreshToolbar()
        needsDisplay = true
        return true
    }

    /// 删除选中标注（Delete / ⌦ / 浮条删除按钮）；返回 true = 吃掉这次按键
    @discardableResult
    func deleteSelectedAnnotationIfNeeded() -> Bool {
        guard let session = editorSession,
              let idx = selectedAnnotationIndex,
              session.store.annotations.indices.contains(idx) else { return false }
        let removed = session.store.annotations[idx]
        guard session.store.remove(at: idx) else { return false }
        if removed.isAutoRedacted, case .mosaic(let r) = removed.shape {
            session.removeAutoRedactMeta(for: r)
        }
        selectedAnnotationIndex = nil
        hoveredAnnotationIndex = nil
        hoveredAnnotationHandle = nil
        suppressSelectionPillForSequence = false
        stylePreviewSnapshot = nil
        controller.refreshToolbar()
        needsDisplay = true
        Log.event(.editor, "editor.annotation.delete", ["index": "\(idx)"])
        return true
    }

    /// 跨工具右键菜单：仅在编辑态命中任意 `.mosaic` 标注时弹出脱敏/打码上下文菜单；其余区域保留默认右键行为
    override func rightMouseDown(with event: NSEvent) {
        guard phase == .editing,
              !scrollMode,
              recordingMode == .none,
              textField == nil,
              editingTextAnnotationIndex == nil,
              let session = editorSession else {
            super.rightMouseDown(with: event)
            return
        }
        let point = convert(event.locationInWindow, from: nil)
        guard editorRectLocal.contains(point) else {
            super.rightMouseDown(with: event)
            return
        }
        let annotPt = localToAnnotation(point)
        guard let hitIndex = session.store.annotations.indices.reversed().first(where: { idx in
            if case .mosaic(let r) = session.store.annotations[idx].shape {
                return r.contains(annotPt)
            }
            return false
        }) else {
            super.rightMouseDown(with: event)
            return
        }
        let item = session.store.annotations[hitIndex]
        guard case .mosaic(let hitRect) = item.shape else {
            super.rightMouseDown(with: event)
            return
        }
        presentMosaicContextMenu(for: item, index: hitIndex, rect: hitRect, event: event)
    }

    func presentMosaicContextMenu(
        for item: AnnotationModel,
        index: Int,
        rect: CGRect,
        event: NSEvent
    ) {
        guard let session = editorSession else { return }
        let menu = NSMenu()
        menu.autoenablesItems = false
        let target = MosaicContextMenuTarget()
        activeMosaicMenuTarget = target

        func addAction(title: String, enabled: Bool = true, state: NSControl.StateValue = .off, handler: @escaping @MainActor () -> Void) {
            let menuItem = NSMenuItem(title: title, action: #selector(MosaicContextMenuTarget.invoke(_:)), keyEquivalent: "")
            menuItem.target = target
            menuItem.isEnabled = enabled
            menuItem.state = state
            let key = target.register(handler)
            menuItem.representedObject = key
            menu.addItem(menuItem)
        }

        if item.isAutoRedacted {
            let meta = session.autoRedactMeta(for: rect)
            let headerTitle: String
            if let meta {
                if let masked = EditorSession.maskedPreviewText(for: meta) {
                    headerTitle = "自动脱敏 · \(meta.kind.displayName) (\(masked))"
                } else {
                    headerTitle = "自动脱敏 · \(meta.kind.displayName)"
                }
            } else {
                headerTitle = "自动脱敏"
            }
            let header = NSMenuItem(title: headerTitle, action: nil, keyEquivalent: "")
            header.isEnabled = false
            menu.addItem(header)
            menu.addItem(.separator())

            addAction(title: "取消此次打码") { [weak self] in
                guard let self, let liveSession = self.editorSession,
                      liveSession.store.annotations.indices.contains(index) else { return }
                let targetItem = liveSession.store.annotations[index]
                if liveSession.store.remove(at: index) {
                    if case .mosaic(let r) = targetItem.shape {
                        liveSession.removeAutoRedactMeta(for: r)
                    }
                    self.clearSelectionAfterMosaicRemoval()
                    self.showEditorToast("已取消该处脱敏")
                    Log.event(.editor, "redact.removeSingle", ["source": "contextMenu"])
                }
            }

            let whitelistToken = meta?.matchedText?.trimmingCharacters(in: .whitespacesAndNewlines)
            let canWhitelist = (whitelistToken?.isEmpty == false)
            addAction(title: "豁免此词（加入白名单）", enabled: canWhitelist) { [weak self] in
                guard let self, let token = whitelistToken, !token.isEmpty else { return }
                self.removeMatchingAutoRedactedMosaics(token: token, fallbackIndex: index, fallbackRect: rect)
                self.controller.whitelistRedactionToken(token)
                self.showEditorToast("已将此项加入脱敏白名单", duration: 2.2)
            }

            let hasAnyAuto = session.store.annotations.contains { ann in
                if case .mosaic = ann.shape { return ann.isAutoRedacted }
                return false
            }
            if hasAnyAuto {
                addAction(title: "撤销全部本次脱敏") { [weak self] in
                    self?.removeAllAutoRedactedMosaics()
                }
            }

            menu.addItem(.separator())
            let styleHeader = NSMenuItem(title: "切换遮挡样式", action: nil, keyEquivalent: "")
            styleHeader.isEnabled = false
            menu.addItem(styleHeader)
            let styles: [(AnnotationModel.RedactStyle, String)] = [
                (.pixelate, "像素"),
                (.blur, "模糊"),
                (.solid, "纯色"),
            ]
            for (style, title) in styles {
                addAction(title: title, state: item.redactStyle == style ? .on : .off) { [weak self] in
                    guard let self, let liveSession = self.editorSession,
                          liveSession.store.annotations.indices.contains(index) else { return }
                    liveSession.store.updateStyle(at: index, redactStyle: style)
                    self.controller.refreshToolbar()
                    self.needsDisplay = true
                }
            }
        } else {
            let header = NSMenuItem(title: "打码区域", action: nil, keyEquivalent: "")
            header.isEnabled = false
            menu.addItem(header)
            menu.addItem(.separator())
            let styles: [(AnnotationModel.RedactStyle, String)] = [
                (.pixelate, "像素"),
                (.blur, "模糊"),
                (.solid, "纯色"),
            ]
            for (style, title) in styles {
                addAction(title: title, state: item.redactStyle == style ? .on : .off) { [weak self] in
                    guard let self, let liveSession = self.editorSession,
                          liveSession.store.annotations.indices.contains(index) else { return }
                    liveSession.store.updateStyle(at: index, redactStyle: style)
                    self.controller.refreshToolbar()
                    self.needsDisplay = true
                }
            }
            menu.addItem(.separator())
            addAction(title: "删除打码") { [weak self] in
                guard let self, let liveSession = self.editorSession,
                      liveSession.store.annotations.indices.contains(index) else { return }
                if liveSession.store.remove(at: index) {
                    self.clearSelectionAfterMosaicRemoval()
                    Log.event(.editor, "editor.annotation.delete", ["index": "\(index)", "source": "contextMenu"])
                }
            }
        }

        NSMenu.popUpContextMenu(menu, with: event, for: self)
        activeMosaicMenuTarget = nil
    }

    func clearSelectionAfterMosaicRemoval() {
        selectedAnnotationIndex = nil
        hoveredAnnotationIndex = nil
        hoveredAnnotationHandle = nil
        hoveredAutoRedactRect = nil
        suppressSelectionPillForSequence = false
        stylePreviewSnapshot = nil
        controller.refreshToolbar()
        needsDisplay = true
    }

    func removeMatchingAutoRedactedMosaics(token: String, fallbackIndex: Int, fallbackRect: CGRect) {
        guard let session = editorSession else { return }
        let needle = token.lowercased()
        var indicesToRemove: [Int] = []
        var rectsToRemove: [CGRect] = []
        for idx in session.store.annotations.indices {
            let ann = session.store.annotations[idx]
            guard ann.isAutoRedacted, case .mosaic(let r) = ann.shape else { continue }
            if let metaToken = session.autoRedactMeta(for: r)?.matchedText?.lowercased(), metaToken == needle {
                indicesToRemove.append(idx)
                rectsToRemove.append(r)
            }
        }
        if !indicesToRemove.contains(fallbackIndex),
           session.store.annotations.indices.contains(fallbackIndex) {
            indicesToRemove.append(fallbackIndex)
            rectsToRemove.append(fallbackRect)
        }
        for idx in indicesToRemove.sorted(by: >) {
            _ = session.store.remove(at: idx)
        }
        for r in rectsToRemove {
            session.removeAutoRedactMeta(for: r)
        }
        clearSelectionAfterMosaicRemoval()
    }

    func removeAllAutoRedactedMosaics() {
        guard let session = editorSession else { return }
        let indicesToRemove = session.store.annotations.indices.filter { idx in
            let ann = session.store.annotations[idx]
            if case .mosaic = ann.shape { return ann.isAutoRedacted }
            return false
        }
        guard !indicesToRemove.isEmpty else { return }
        for idx in indicesToRemove.sorted(by: >) {
            _ = session.store.remove(at: idx)
        }
        session.clearAutoRedactMeta()
        clearSelectionAfterMosaicRemoval()
        showEditorToast("已撤销全部自动脱敏（\(indicesToRemove.count) 处）", duration: 2.0)
        Log.event(.editor, "redact.removeAll", ["count": "\(indicesToRemove.count)"])
    }

    /// 键盘微调选区（编辑态方向键）
    func nudgeSelection(dx: CGFloat, dy: CGFloat) {
        let newLocal = isStandaloneImage
            ? SelectionGeometry.movedPartiallyVisible(editorRectLocal, by: CGSize(width: dx, height: dy), in: bounds)
            : SelectionGeometry.nudged(editorRectLocal, dx: dx, dy: dy, limit: bounds)
        guard newLocal != editorRectLocal else { return }
        editorRectLocal = newLocal
        needsDisplay = true
        commitSelectionMove()
    }

    var phaseLabel: String {
        if scrollMode { return "scroll" }
        switch recordingMode {
        case .preparing: return "rec-prep"
        case .active: return "rec-active"
        case .none: break
        }
        switch phase {
        case .waitingForDrag: return "wait"
        case .dragging: return "drag"
        case .confirmed: return "confirm"
        case .editing: return "edit"
        }
    }

    func handleEditorMouseUp(_ point: CGPoint) {
        defer { controller.setEditorCanvasInteractionActive(false) }
        // 已画标注二次编辑：拖拽结束 → 整段拖拽只压一步撤销（单步 ⌘Z）
        if case .editAnnotation(let idx, _, _, let initialAnnotation, let preMutationSnapshot) = editGesture {
            if let liveSession = editorSession {
                if initialAnnotation.isAutoRedacted,
                   case .mosaic(let oldRect) = initialAnnotation.shape,
                   liveSession.store.annotations.indices.contains(idx),
                   case .mosaic(let newRect) = liveSession.store.annotations[idx].shape {
                    liveSession.updateAutoRedactMetaRect(from: oldRect, to: newRect)
                }
                liveSession.store.commitMutation(previousAnnotations: preMutationSnapshot)
            }
            editGesture = .none
            pendingAnnotation = nil
            stylePreviewSnapshot = nil
            controller.setEditorCanvasInteractionActive(false)
            controller.refreshToolbar()
            needsDisplay = true
            return
        }
        // 选区调整提交：重裁底图 + 平移标注 + 工具栏跟随
        if case .none = editGesture {} else {
            if case .move = editGesture {
                // 移动不改尺寸 → 不重裁，只更新全局选区
                commitSelectionMove()
            } else {
                commitSelectionResize()
            }
            editGesture = .none
            pendingAnnotation = nil
            needsDisplay = true
            return
        }
        if rulerMouseDownStart != nil {
            let probe = rulerMouseDownProbe
            rulerMouseDownStart = nil
            rulerMouseDownProbe = nil
            if pendingAnnotation != nil {
                _ = finalizePendingAnnotation(at: point)
                return
            }
            if let session = editorSession, let span = probe?.primary {
                let showPx = NSEvent.modifierFlags.contains(.shift)
                let ruler = AnnotationModel(
                    shape: .ruler(from: span.from, to: span.to),
                    colorIndex: session.colorIndex,
                    strokeWidth: 2,
                    rulerShowPixels: showPx
                )
                controller.addAnnotation(ruler)
                selectedAnnotationIndex = session.store.annotations.count - 1
                suppressSelectionPillForSequence = false
                controller.refreshToolbar()
                needsDisplay = true
                Log.event(.editor, "editor.ruler.stamp", [
                    "axis": span.axis.rawValue,
                    "pt": "\(span.lengthPt)",
                    "pxMode": "\(showPx)",
                ])
            }
            return
        }
        _ = finalizePendingAnnotation(at: point)
    }

    /// 拖拽标注定稿（mouseUp 正常路径与导出 flush 共用）：
    /// 返回 true = 有标注落库。非法几何（箭头/高亮 <4pt、矩形 <3px）视为
    /// 用户放弃，静默丢弃。
    /// 收口背景（用户病例 2026-11-15）：拖完箭头立即按 Enter，导出图无箭头
    /// ——mouseUp 与 keyDown 的事件时序在触摸板上不可靠，渲染前必须 flush。
    @discardableResult
    func finalizePendingAnnotation(at point: CGPoint) -> Bool {
        guard let pending = pendingAnnotation, let session = editorSession else { return false }
        let a = localToAnnotation(point)
        var final = pending
        switch pending.shape {
        case .arrow(let from, _):
            let start = pendingStartPoint ?? from
            if hypot(a.x - start.x, a.y - start.y) < 4 { pendingAnnotation = nil; needsDisplay = true; return false }
            final.shape = .arrow(from: start, to: a)
        case .highlight(let from, _):
            if hypot(a.x - from.x, a.y - from.y) < 4 { pendingAnnotation = nil; needsDisplay = true; return false }
            final.shape = .highlight(from: from, to: a)
        case .ruler(let from, _):
            let start = pendingStartPoint ?? from
            let snapped = PixelRulerProbe.axisSnappedLine(from: start, to: a)
            if hypot(snapped.to.x - snapped.from.x, snapped.to.y - snapped.from.y) < 4 {
                pendingAnnotation = nil
                pendingStartPoint = nil
                needsDisplay = true
                return false
            }
            final.shape = .ruler(from: snapped.from, to: snapped.to)
            final.rulerShowPixels = NSEvent.modifierFlags.contains(.shift)
        case .rect:
            let rect = rectFromPoints(pendingStartPoint ?? a, a)
            if rect.width < 3 || rect.height < 3 { pendingAnnotation = nil; needsDisplay = true; return false }
            final.shape = .rect(rect)
        case .mosaic:
            let rect = rectFromPoints(pendingStartPoint ?? a, a)
            if rect.width < 3 || rect.height < 3 {
                pendingAnnotation = nil
                pendingStartPoint = nil
                // 单击已有「自动脱敏」块：精准取消该处打码（压撤销栈，⌘Z 可恢复）
                let hitAutoRect = session.store.autoRedactedRect(at: a)
                if session.store.removeAutoRedacted(at: a) {
                    if let hitAutoRect {
                        session.removeAutoRedactMeta(for: hitAutoRect)
                    }
                    // 删除会让后续下标整体前移：选中态直接清掉（绝不让虚线框套在别的标注上）
                    selectedAnnotationIndex = nil
                    hoveredAnnotationIndex = nil
                    hoveredAnnotationHandle = nil
                    hoveredAutoRedactRect = nil
                    controller.refreshToolbar()
                    showEditorToast("已取消该处脱敏")
                    Log.event(.editor, "redact.removeSingle", [:])
                }
                needsDisplay = true
                return false
            }
            final.shape = .mosaic(rect)
        case .spotlight:
            let rect = rectFromPoints(
                pendingStartPoint ?? a, a,
                lockSquare: NSEvent.modifierFlags.contains(.shift)
            )
            if rect.width < 3 || rect.height < 3 { pendingAnnotation = nil; needsDisplay = true; return false }
            final.shape = .spotlight(rect)
        case .ellipse(let center, let rx, let ry):
            if abs(rx) < 2 || abs(ry) < 2 { pendingAnnotation = nil; needsDisplay = true; return false }
            final.shape = .ellipse(center: center, radiusX: rx, radiusY: ry)
        default: return false
        }
        Log.event(.editor, "editor.shape.commit", [
            "shape": "\(final.shape)", "color": "\(final.color)",
        ])
        controller.addAnnotation(final)
        selectedAnnotationIndex = session.store.annotations.count - 1
        suppressSelectionPillForSequence = false
        pendingAnnotation = nil
        pendingStartPoint = nil
        controller.refreshToolbar()
        needsDisplay = true
        return true
    }

    /// 导出前统一 flush（唯一收口点，OverlayController 各导出路径调用）。
    /// 病例二轮（2026-11-15 实录）：拖到 (273,103) 立即 Enter——mouseUp 缺席，
    /// flush 用 cursorLocal（mouseMoved 旧值，≈起点）重算 → hypot<4 判「用户
    /// 放弃」drop。正确语义：pendingAnnotation 的 shape 已随每次 drag 更新
    /// （draw 渲染的就是它 = 用户所见），直接提交 pending 即可。
    func flushPendingAnnotationForExport() {
        defer { controller.setEditorCanvasInteractionActive(false) }
        commitTextFieldIfNeeded()
        guard let pending = pendingAnnotation, editorSession != nil else { return }
        // 合法性只对「零尺寸」形状丢弃；已拖出的几何（drag 更新过）直接落库
        var final = pending
        switch pending.shape {
        case .arrow(let from, let to):
            if hypot(to.x - from.x, to.y - from.y) < 4 {
                Log.event(.editor, "editor.shape.flush.drop", [:])
                cancelPendingLocal()
                return
            }
            final.shape = .arrow(from: from, to: to)
        case .highlight(let from, let to):
            if hypot(to.x - from.x, to.y - from.y) < 4 {
                Log.event(.editor, "editor.shape.flush.drop", [:])
                cancelPendingLocal()
                return
            }
            final.shape = .highlight(from: from, to: to)
        case .ruler(let from, let to):
            if hypot(to.x - from.x, to.y - from.y) < 4 {
                Log.event(.editor, "editor.shape.flush.drop", [:])
                cancelPendingLocal()
                return
            }
            final.shape = .ruler(from: from, to: to)
        case .rect(let r), .mosaic(let r), .spotlight(let r):
            if r.width < 3 || r.height < 3 {
                Log.event(.editor, "editor.shape.flush.drop", [:])
                cancelPendingLocal()
                return
            }
            final.shape = pending.shape
        case .ellipse(let center, let rx, let ry):
            if abs(rx) < 2 || abs(ry) < 2 {
                Log.event(.editor, "editor.shape.flush.drop", [:])
                cancelPendingLocal()
                return
            }
            final.shape = .ellipse(center: center, radiusX: rx, radiusY: ry)
        default:
            return
        }
        Log.event(.editor, "editor.shape.commit", [
            "shape": "\(final.shape)", "color": "\(final.color)", "via": "flush",
        ])
        controller.addAnnotation(final)
        pendingAnnotation = nil
        pendingStartPoint = nil
        needsDisplay = true
    }

    func cancelPendingLocal() {
        controller.setEditorCanvasInteractionActive(false)
        pendingAnnotation = nil
        pendingStartPoint = nil
        needsDisplay = true
    }

    // MARK: - 文字输入

    /// 4 档字号（与 session.textFontSize 同源）
    static let textFontSizes: [Int] = [12, 14, 17, 21]

    func beginTextEditing(at annotationPoint: CGPoint, prefill: String = "") {
        commitTextFieldIfNeeded()
        if editingTextAnnotationIndex == nil, selectedAnnotationIndex != nil {
            selectedAnnotationIndex = nil
            suppressSelectionPillForSequence = false
            hoveredAnnotationIndex = nil
            hoveredAnnotationHandle = nil
            controller.refreshToolbar()
        }

        let pointSize = CGFloat(editorSession?.textFontSize ?? OverlayView.textFontSizes[1])
        let localPoint = annotationToLocal(annotationPoint)
        let font = NSFont.systemFont(ofSize: pointSize, weight: .semibold)
        let fieldHeight = Self.preferredTextFieldHeight(for: font)
        let initialWidth = Self.preferredTextFieldWidth(text: prefill, font: font, maxWidth: max(96, editorRectLocal.maxX - localPoint.x - 4))
        // 使输入框内文字基线与点击处自然对齐，减少提交瞬间的位移跳动
        let originX = min(max(localPoint.x - GlassTextField.padX, editorRectLocal.minX + 2), max(editorRectLocal.minX + 2, editorRectLocal.maxX - initialWidth - 2))
        let originY = min(max(localPoint.y - fieldHeight / 2, editorRectLocal.minY + 2), max(editorRectLocal.minY + 2, editorRectLocal.maxY - fieldHeight - 2))

        let field = GlassTextField(frame: NSRect(
            x: originX.rounded(),
            y: originY.rounded(),
            width: initialWidth,
            height: fieldHeight
        ))
        field.font = font
        let paletteColor = currentAnnotationColor()
        field.textColor = paletteColor
        field.annotationColor = paletteColor
        field.refreshPlaceholder()
        field.target = self
        field.action = #selector(textFieldCommit(_:))
        field.delegate = self
        addSubview(field)
        playTextFieldEntrance(field)
        textField = field
        // 原地改字：预填原文字（必须在 becomeFirstResponder 之前写入，fieldEditor 才会带上内容）
        if !prefill.isEmpty { field.stringValue = prefill }
        window?.makeFirstResponder(field)
        if !prefill.isEmpty,
           let editor = window?.fieldEditor(false, for: field) as? NSTextView {
            // 全选：直接键入即整段覆盖
            editor.selectAll(nil)
        }
        installFontSizePicker(near: field.frame)
        textFieldAnchor = annotationPoint
    }

    /// 双击已有 `.text` 标注 = 原地改字：预填原文字并全选，Enter 提交（单步可 ⌘Z）/ Esc 原样恢复
    func beginInlineReeditText(atIndex index: Int) {
        guard let session = editorSession, session.store.annotations.indices.contains(index) else { return }
        let annot = session.store.annotations[index]
        guard case .text(let anchor) = annot.shape, let text = annot.text, !text.isEmpty else { return }

        // 先收掉可能存在的上一只输入框（幂等），再标记「这一条正在原地改字」
        commitTextFieldIfNeeded()
        selectedAnnotationIndex = index
        editingTextAnnotationIndex = index
        suppressSelectionPillForSequence = false
        // 工具栏同步该标注的样式：改字同时可换色 / 改字号
        let slot = ((annot.colorIndex % AnnotationModel.palette.count) + AnnotationModel.palette.count)
            % AnnotationModel.palette.count
        session.colorIndex = slot
        session.textFontSize = Self.nearestTextFontSize(to: annot.fontSize)
        controller.refreshToolbar()   // 同步颜色/字号档位，同时收起样式胶囊（改字时输入框+字号条已够）

        // 输入框垂直居中于落点 → 把落点落在文字真实垂直中点上（而不是顶边），改字前后零跳动
        //
        // 逆运算（与 `beginTextEditing` / `commitTextFieldIfNeeded` 精确互逆）：
        //   begin:  originX = placement.x - padX            originY = placement.y - fieldHeight / 2
        //   commit: anchor.x = field.minX + padX + 2        anchor.y = field.minY + topInset + ascender
        // 而 topInset = (fieldHeight - (ascender - descender)) / 2，即输入框内文字基线相对框顶的偏移。
        // 因此零位移落点：
        //   placement.x = anchor.x - 2
        //   placement.y = anchor.y - (ascender + descender) / 2   （descender 为负值 ⇒ 正好是基线上方的垂直中点）
        let placementFont = NSFont.systemFont(ofSize: CGFloat(session.textFontSize), weight: .semibold)
        let placement = CGPoint(
            x: anchor.x - 2,
            y: anchor.y - (placementFont.ascender + placementFont.descender) / 2
        )
        beginTextEditing(at: placement, prefill: text)
        needsDisplay = true
        Log.event(.editor, "editor.text.reedit", [
            "index": "\(index)",
            "chars": "\(text.count)",
            "size": "\(Int(annot.fontSize))",
        ])
    }

    /// 现有字号归一到最近的 4 档（12/14/17/21）
    static func nearestTextFontSize(to fontSize: CGFloat) -> Int {
        textFontSizes.min { abs(CGFloat($0) - fontSize) < abs(CGFloat($1) - fontSize) }
            ?? textFontSizes[1]
    }

    /// 供工具栏点选颜色或字号时实时同步正在输入中的文字颜色、字号与浮条选中态
    func syncActiveTextColor() {
        guard let field = textField as? GlassTextField else { return }
        let color = currentAnnotationColor()
        field.textColor = color
        field.annotationColor = color
        if let size = editorSession?.textFontSize {
            let targetFont = NSFont.systemFont(ofSize: CGFloat(size), weight: .semibold)
            if field.font?.pointSize != targetFont.pointSize {
                field.font = targetFont
                resizeActiveTextField()
            }
            if let idx = Self.textFontSizes.firstIndex(of: size) {
                fontSizePicker?.select(index: idx, animated: true)
            }
        }
        field.refreshPlaceholder()
        if let editor = window?.fieldEditor(false, for: field) as? NSTextView {
            editor.insertionPointColor = color
        }
    }

    func currentAnnotationColor() -> NSColor {
        if let colorIndex = editorSession?.colorIndex, AnnotationModel.palette.indices.contains(colorIndex) {
            return NSColor(cgColor: AnnotationModel.palette[colorIndex].cgColor) ?? .systemRed
        }
        return .systemRed
    }

    static func preferredTextFieldHeight(for font: NSFont) -> CGFloat {
        ceil(font.ascender - font.descender) + GlassTextField.padY * 2 + 4
    }

    static func preferredTextFieldWidth(text: String, font: NSFont, maxWidth: CGFloat) -> CGFloat {
        let sample = text.isEmpty ? "输入文字…" : text
        let measured = (sample as NSString).size(withAttributes: [.font: font]).width
        let desired = ceil(measured) + GlassTextField.padX * 2 + 18
        return min(max(desired, 92), max(92, maxWidth))
    }

    /// 随输入内容或字号切换平滑自适应文本框宽高，紧贴文字不占满屏空白
    func resizeActiveTextField() {
        guard let field = textField as? GlassTextField, let font = field.font else { return }
        let liveText = (window?.fieldEditor(false, for: field) as? NSTextView)?.string ?? field.stringValue
        let maxW = max(96, editorRectLocal.maxX - field.frame.minX - 4)
        let newW = Self.preferredTextFieldWidth(text: liveText, font: font, maxWidth: maxW)
        let newH = Self.preferredTextFieldHeight(for: font)
        var next = field.frame
        let midY = next.midY
        next.size.width = newW
        next.size.height = newH
        next.origin.y = min(max((midY - newH / 2).rounded(), editorRectLocal.minY + 2), max(editorRectLocal.minY + 2, editorRectLocal.maxY - newH - 2))
        if abs(next.width - field.frame.width) >= 1 || abs(next.height - field.frame.height) >= 1 {
            field.frame = next
            repositionFontSizePicker(near: next)
        }
    }

    /// 文字件入场（motion.enter 缩小版）：fade + 轻浮 5pt，0.18s easeOutStrong
    func playTextFieldEntrance(_ view: NSView) {
        let finalFrame = view.frame
        let reduce = DesignTokens.Motion.reduceMotion
        if !reduce {
            view.frame = finalFrame.offsetBy(dx: 0, dy: 5)
        }
        view.alphaValue = 0
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.18
            ctx.timingFunction = DesignTokens.Motion.easeOutStrong
            if !reduce { view.animator().setFrameOrigin(finalFrame.origin) }
            view.animator().alphaValue = 1
        }
    }

    /// 文字件退场：fade 0.12s strong ease-out（杜绝 ease-in）
    func fadeOutTextField(_ view: NSView) {
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.12
            ctx.timingFunction = DesignTokens.Motion.easeOutStrong
            view.animator().alphaValue = 0
        }, completionHandler: { view.removeFromSuperview() })
    }

    /// 撤销/重做前清理瞬态预览快照与未提交的内联文本编辑（避免半截状态污染撤销栈或残留在画布上）
    func prepareForUndoOrRedo() {
        stylePreviewSnapshot = nil
        if textField != nil || editingTextAnnotationIndex != nil {
            cancelTextEditing()
        }
    }

    /// Esc 取消文字输入：先彻底结束 fieldEditor 编辑态，再让框与字号条 fade 退场
    func cancelTextEditing() {
        // 原地改字取消：store 里从未动过原文字，清下标即原样恢复显示（绝不闪一下空框）
        if editingTextAnnotationIndex != nil {
            editingTextAnnotationIndex = nil
            needsDisplay = true
            controller.refreshToolbar()
            Log.event(.editor, "editor.text.reedit.cancel", [:])
        }
        guard let field = textField else {
            removeFontSizePicker()
            return
        }
        textField = nil
        textFieldAnchor = nil
        field.delegate = nil
        field.target = nil
        window?.endEditing(for: field)
        fadeOutTextField(field)
        removeFontSizePicker()
        reclaimEditorFirstResponderAfterText()
    }

    /// 浮动 4 档字号选择条（12 / 14 / 17 / 21）：贴在输入框上方 8pt，放不下翻下方
    func installFontSizePicker(near fieldFrame: NSRect) {
        let sizes = OverlayView.textFontSizes
        let selectedIndex = sizes.firstIndex(of: editorSession?.textFontSize ?? 14) ?? 1
        let bar = FontSizeBarView(sizes: sizes, selectedIndex: selectedIndex)
        bar.onSelect = { [weak self] index in
            guard let self, sizes.indices.contains(index) else { return }
            let size = sizes[index]
            self.editorSession?.textFontSize = size
            let newFont = NSFont.systemFont(ofSize: CGFloat(size), weight: .semibold)
            self.textField?.font = newFont
            (self.textField as? GlassTextField)?.refreshPlaceholder()
            self.resizeActiveTextField()
            if let tf = self.textField {
                self.window?.makeFirstResponder(tf)
            }
            self.controller.syncToolbarFromEditor()
            Log.event(.editor, "editor.text.fontSize", ["size": "\(size)"])
        }
        let size = FontSizeBarView.preferredSize(buttonCount: sizes.count)
        bar.frame = CGRect(origin: fontSizePickerOrigin(size: size, near: fieldFrame), size: size)
        addSubview(bar)
        playTextFieldEntrance(bar)
        fontSizePicker = bar
    }

    func repositionFontSizePicker(near fieldFrame: NSRect) {
        guard let picker = fontSizePicker else { return }
        let origin = fontSizePickerOrigin(size: picker.frame.size, near: fieldFrame)
        picker.setFrameOrigin(origin)
    }

    func fontSizePickerOrigin(size: CGSize, near fieldFrame: NSRect) -> CGPoint {
        let aboveY = fieldFrame.minY - 8 - size.height
        var origin = CGPoint(x: fieldFrame.minX, y: aboveY >= editorRectLocal.minY + 4 ? aboveY : fieldFrame.maxY + 8)
        origin.x = min(max(origin.x, 6), bounds.width - size.width - 6)
        origin.y = min(max(origin.y, 6), bounds.height - size.height - 6)
        return CGPoint(x: origin.x.rounded(), y: origin.y.rounded())
    }

    @objc func textFieldCommit(_ sender: NSTextField?) {
        commitTextFieldIfNeeded()
    }

    func commitTextFieldIfNeeded() {
        guard let field = textField, let session = editorSession else { return }
        // 在 doCommandBy(insertNewline:) 回调时机，field.stringValue 尚未从 fieldEditor 同步，
        // 必须优先读取正在编辑中的 NSTextView.string
        let text = (window?.fieldEditor(false, for: field) as? NSTextView)?.string ?? field.stringValue
        let font = field.font ?? NSFont.systemFont(ofSize: CGFloat(session.textFontSize), weight: .semibold)
        // 按输入框内文字的真实排版基线反推标注落点，提交瞬间文字零跳动
        let textVisualHeight = font.ascender - font.descender
        let topInset = (field.frame.height - textVisualHeight) / 2
        let committedLocal = CGPoint(
            x: field.frame.minX + GlassTextField.padX + 2,
            y: field.frame.minY + topInset + font.ascender
        )
        let committedAnchor = localToAnnotation(committedLocal)
        // 原地改字：记下目标下标（下面的清理会一并清掉这个标记）
        let reeditIndex = editingTextAnnotationIndex
        editingTextAnnotationIndex = nil

        // 先清空引用并脱离 fieldEditor，防止 endEditing 触发重入，也不让退场动画中的旧输入框残留焦点
        textField = nil
        textFieldAnchor = nil
        field.delegate = nil
        field.target = nil
        window?.endEditing(for: field)

        fadeOutTextField(field)
        removeFontSizePicker()

        if let reeditIndex {
            commitInlineReeditText(
                atIndex: reeditIndex,
                text: text,
                colorIndex: session.colorIndex,
                fontSize: CGFloat(session.textFontSize)
            )
            reclaimEditorFirstResponderAfterText()
            return
        }

        if !text.isEmpty {
            controller.addAnnotation(AnnotationModel(
                shape: .text(anchor: committedAnchor),
                colorIndex: session.colorIndex,
                strokeWidth: session.strokeWidth,
                text: text,
                index: nil,
                fontSize: CGFloat(session.textFontSize)
            ))
            selectedAnnotationIndex = session.store.annotations.count - 1
            suppressSelectionPillForSequence = false
            controller.refreshToolbar()
            needsDisplay = true
        }
        reclaimEditorFirstResponderAfterText()
    }

    /// 原地改字提交：空文本 = 删掉该条；否则用新文字/颜色/字号回写（保留原 anchor，提交瞬间文字零跳动）
    /// 两条路径都只占一步撤销（remove / replace 内部自己压栈）
    func commitInlineReeditText(
        atIndex index: Int,
        text: String,
        colorIndex: Int,
        fontSize: CGFloat
    ) {
        guard let session = editorSession, session.store.annotations.indices.contains(index) else {
            selectedAnnotationIndex = nil
            needsDisplay = true
            return
        }
        let original = session.store.annotations[index]
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            session.store.remove(at: index)
            selectedAnnotationIndex = nil
            suppressSelectionPillForSequence = false
            Log.event(.editor, "editor.text.reedit.remove", ["index": "\(index)"])
        } else {
            var updated = original
            updated.text = text
            updated.colorIndex = colorIndex
            updated.fontSize = fontSize
            // shape 保持原 `.text(anchor:)` 不变：锚点不漂移，改完字原位不位移
            session.store.replace(at: index, with: updated)
            selectedAnnotationIndex = index
            suppressSelectionPillForSequence = false
            Log.event(.editor, "editor.text.reedit.commit", [
                "index": "\(index)",
                "chars": "\(text.count)",
                "size": "\(Int(fontSize))",
            ])
        }
        controller.refreshToolbar()
        needsDisplay = true
    }

    /// 结束文字输入后把键盘焦点稳妥交回 OverlayView（含当前 doCommandBy 回退后的下一个 runloop tick 兜底）
    func reclaimEditorFirstResponderAfterText() {
        window?.makeFirstResponder(self)
        DispatchQueue.main.async { [weak self] in
            guard let self, self.textField == nil, self.phase == .editing else { return }
            self.window?.makeFirstResponder(self)
        }
    }

    /// Esc/提交后一并拆掉浮动字号条（fade 0.12s）
    func removeFontSizePicker() {
        guard let picker = fontSizePicker else { return }
        fontSizePicker = nil
        fadeOutTextField(picker)
    }

    override func keyUp(with event: NSEvent) {
        if Int(event.keyCode) == kVK_Space {
            spacePressed = false
            return
        }
        super.keyUp(with: event)
    }

    // MARK: - 键盘

    /// 优先拦截 ⌘ 组合快捷键（如 ⌘W 关闭 / ⌘Z 撤销 / ⌘⇧Z 重做 / ⌘S 保存 / ⌘⌥S 快存）：
    /// 使用文字工具触发过 NSTextField 后，macOS 的系统菜单 Edit → Undo 与窗口残留 UndoManager
    /// 会在 keyDown 之前于 performKeyEquivalent 阶段吞掉 ⌘Z；在这里先一步接管，彻底解决回车后 ⌘Z 失效。
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if controller.isScrollComposing { return true }
        let mods = event.modifierFlags.intersection([.command, .option, .control, .shift])
        let isW = Int(event.keyCode) == kVK_ANSI_W
            || event.charactersIgnoringModifiers?.lowercased() == "w"
        if mods == .command, isW, controller.handleSessionCloseShortcut() {
            return true
        }
        // 正在打字时把 ⌘A/⌘C/⌘V/⌘Z 留给文字输入框自己处理
        if textField != nil { return super.performKeyEquivalent(with: event) }
        // 选区阶段 ⌥C 连续取色（macOS 下 ⌥C 输入字符为 ç，必须用 keyCode 判定）
        let inSelectionPhase: Bool = {
            switch phase {
            case .waitingForDrag, .dragging: return true
            default: return false
            }
        }()
        if inSelectionPhase, !scrollMode, recordingMode == .none,
           mods == .option, event.keyCode == UInt16(kVK_ANSI_C) {
            copyColorUnderCursor(keepOverlayOpen: true)
            return true
        }
        guard event.modifierFlags.contains(.command) else {
            return super.performKeyEquivalent(with: event)
        }
        if phase == .editing, !scrollMode, recordingMode == .none,
           mods == .command, event.keyCode == UInt16(kVK_ANSI_D),
           duplicateSelectedAnnotationIfNeeded() {
            return true
        }
        if Int(event.keyCode) == kVK_ANSI_S,
           event.modifierFlags.contains(.option) {
            if case .dragging = phase, commitDraggingSelection(via: "keyQuickSave") {
                ignoreNextMouseUpAfterEarlyCommit = true
            }
            if recordingMode == .none, phase == .editing || phase == .confirmed {
                controller.perform(action: .quickSave)
                return true
            }
        }
        // 编辑态 ⌥⌘↵：弹出 AI 目标宿主与压图档位选单
        if (Int(event.keyCode) == kVK_Return || Int(event.keyCode) == kVK_ANSI_KeypadEnter),
           event.modifierFlags.intersection([.command, .option, .control, .shift]) == [.command, .option],
           recordingMode == .none, !scrollMode, phase == .editing {
            controller.presentAIContextMenu()
            return true
        }
        if case .dragging = phase,
           EditorKeyRouter.matchHotkey(event) != nil,
           commitDraggingSelection(via: "keyEquivalent") {
            ignoreNextMouseUpAfterEarlyCommit = true
        }
        if phase == .waitingForDrag, handleSmartDirectHotkey(event) {
            return true
        }
        if phase == .editing, let action = matchEditorHotkey(event) {
            performEditorHotkeyAction(action)
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    /// 智能框选悬停态直达取字（O） / 贴图（P 或用户自定义组合键如 ⌘T）：
    /// 同时被 `performKeyEquivalent`（⌘ 组合键入口）与 `keyDown`（裸键入口）调用，
    /// 完整尊重 `settings.editorHotkeys` 的自定义绑定（无论裸键还是带 ⌘/⌥/⌃）。
    func handleSmartDirectHotkey(_ event: NSEvent) -> Bool {
        guard phase == .waitingForDrag, !scrollMode, recordingMode == .none,
              let screen = hostScreen else { return false }
        guard let hotkey = EditorKeyRouter.matchHotkey(event),
              hotkey == "ocr" || hotkey == "pin" || hotkey == "sendToAI" else { return false }
        // 悬停目标：屏幕四边 → 整屏；否则当前智能候选层（窗口候选才带 windowID）
        var targetRect: CGRect?
        var windowID: CGWindowID?
        if edgeFullScreenHover {
            targetRect = screen.frame
        } else if let candidate = smartActiveCandidate {
            targetRect = candidate.rectGlobal
            windowID = Self.isWindowKind(candidate.kind) ? candidate.windowID : nil
        }
        guard let targetRect else { return false }
        if hotkey == "ocr" {
            controller.performSmartDirectOCR(rect: targetRect, on: screen, windowID: windowID)
        } else if hotkey == "pin" {
            controller.performSmartDirectPin(rect: targetRect, on: screen, windowID: windowID)
        } else {
            controller.performSmartDirectSendToAI(rect: targetRect, on: screen, windowID: windowID)
        }
        return true
    }

    override func keyDown(with event: NSEvent) {
        Log.logger(.overlay).debug("evt=overlay.keyDown key=\(event.keyCode, privacy: .public) phase=\(self.phaseLabel, privacy: .public)")
        // 拼接窗口期（scroll 停采后 → 长图回填前的异步间隙）：所有键吞掉。
        // 此时 editorSession 还挂着旧单帧底图，Enter→done / Esc→cancel 会把会话
        // 销毁 ⇒ 合成结果无处回填（scroll.compose.noSession 病例）。
        if controller.isScrollComposing { return }
        if case .active = recordingMode { return }
        if case .preparing = recordingMode {
            switch Int(event.keyCode) {
            case kVK_Escape:
                controller.cancelRecordingSession()
            case kVK_Return, kVK_ANSI_KeypadEnter:
                controller.startRecordingFromBar()
            case kVK_LeftArrow, kVK_RightArrow, kVK_UpArrow, kVK_DownArrow:
                if isDualDisplayFullScreenPreparing { break }
                let step: CGFloat = event.modifierFlags.contains(.shift) ? 10 : 1
                let dx: CGFloat = Int(event.keyCode) == kVK_LeftArrow ? -step : (Int(event.keyCode) == kVK_RightArrow ? step : 0)
                let dy: CGFloat = Int(event.keyCode) == kVK_UpArrow ? -step : (Int(event.keyCode) == kVK_DownArrow ? step : 0)
                let moved = SelectionGeometry.nudged(recordingRectLocal, dx: dx, dy: dy, limit: bounds)
                if moved != recordingRectLocal {
                    recordingRectLocal = moved
                    if let screen = hostScreen {
                        controller.updateRecordingRegionGlobal(convertToGlobalRect(moved), on: screen)
                    }
                    needsDisplay = true
                }
            default:
                break
            }
            return
        }
        if event.keyCode == UInt16(kVK_ANSI_D),
           phase == .waitingForDrag,
           !scrollMode,
           recordingMode == .none,
           dualDisplayQuickHintVisible,
           event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty {
            controller.enterDualDisplayRecordingFromSelection()
            return
        }
        // 文字输入态：普通键给输入框（first responder 已是 field，事件不会到这）
        // C：选区阶段复制光标处像素颜色（取色器语义），随后结束会话
        let inSelectionPhase: Bool = {
            switch phase {
            case .waitingForDrag, .dragging: return true
            default: return false
            }
        }()
        if event.keyCode == UInt16(kVK_ANSI_C), inSelectionPhase, !scrollMode, recordingMode == .none {
            let mods = event.modifierFlags.intersection([.command, .option, .control, .shift])
            // ⇧C = 轮换取色格式（HEX → RGB → HSL，不关遮罩）；⌥C = 连续取色不退场；裸 C = 复制并退场
            // （macOS 下 ⌥C 产生字符 ç，必须按 keyCode 判定）
            if mods == .shift {
                cycleColorCopyFormat()
                return
            } else if mods == .option {
                copyColorUnderCursor(keepOverlayOpen: true)
                return
            } else if mods.isEmpty {
                copyColorUnderCursor(keepOverlayOpen: false)
                return
            }
        }
        // 编辑态 ⌘D 复刻选中标注（兜底未走 performKeyEquivalent 的直达 keyDown）
        if phase == .editing, !scrollMode, recordingMode == .none, textField == nil,
           event.keyCode == UInt16(kVK_ANSI_D),
           event.modifierFlags.intersection([.command, .option, .control, .shift]) == .command,
           duplicateSelectedAnnotationIfNeeded() {
            return
        }
        // 智能框选态：↑ 向外扩一层 / ↓ 向内缩一层（单元格 → 行 → 列 → 整表 → 窗口），
        // 与滚轮切层同一套语义、同一个 `smartLayerUserPinned` 记忆（切换后不被异步回填抢回默认层）
        if phase == .waitingForDrag, !scrollMode, recordingMode == .none,
           !edgeFullScreenHover, smartStack.candidates.count > 1,
           event.modifierFlags.intersection([.command, .option, .control]).isEmpty {
            switch Int(event.keyCode) {
            case kVK_UpArrow:
                stepSmartLayer(by: 1, via: "key")
                return
            case kVK_DownArrow:
                stepSmartLayer(by: -1, via: "key")
                return
            default:
                break
            }
        }
        // 智能框选态：悬停候选上直接按取字键 / 贴图键一步直达（裸键走这里，⌘ 组合键已由 performKeyEquivalent 接管）
        if phase == .waitingForDrag, handleSmartDirectHotkey(event) {
            return
        }
        // 空格：编辑态临时切「整体移动」（按下期间有效）
        if Int(event.keyCode) == kVK_Space {
            if phase == .editing { spacePressed = true }
            return
        }
        // 方向键：编辑态微调（有选中标注 → 只挪该标注；否则挪整个选区框。Shift = 10pt）
        if phase == .editing, [kVK_LeftArrow, kVK_RightArrow, kVK_UpArrow, kVK_DownArrow].contains(Int(event.keyCode)) {
            let step: CGFloat = event.modifierFlags.contains(.shift) ? 10 : 1
            var dx: CGFloat = 0
            var dy: CGFloat = 0
            switch Int(event.keyCode) {
            case kVK_LeftArrow: dx = -step
            case kVK_RightArrow: dx = step
            case kVK_UpArrow: dy = -step
            case kVK_DownArrow: dy = step
            default: break
            }
            if !nudgeSelectedAnnotation(dx: dx, dy: dy) {
                nudgeSelection(dx: dx, dy: dy)
            }
            return
        }
        // 兜底：若系统三指拖移未下发离手触控事件，用户已拖出有效选区并在 0.5s 合成 mouseUp 间隙内
        // 直接按回车/快捷键（如 Return / ⌘S / P / O / S / R / G），立刻落定选区并同步执行该按键动作，绝不吞键！
        if case .dragging = phase,
           selectionLocal.width >= minSelectionSize,
           selectionLocal.height >= minSelectionSize {
            let code = Int(event.keyCode)
            let isReturn = (code == kVK_Return || code == kVK_ANSI_KeypadEnter)
            let isQuickSave = (code == kVK_ANSI_S && event.modifierFlags.contains(.command) && event.modifierFlags.contains(.option))
            let isEditorKey = EditorKeyRouter.matchHotkey(event) != nil
            if isReturn || isQuickSave || isEditorKey {
                if commitDraggingSelection(via: "keyDown") {
                    ignoreNextMouseUpAfterEarlyCommit = true
                    // 若本次是从录屏/GIF 入口框选，已切进准备态，停留在准备态不触发截图保存
                    if recordingMode != .none {
                        return
                    }
                }
            }
        }
        // 选中标注 + 无修饰 Delete/⌦：优先于自定义热键直删，全工具态 100% 可用
        if phase == .editing, !scrollMode, recordingMode == .none,
           textField == nil, editingTextAnnotationIndex == nil,
           selectedAnnotationIndex != nil,
           event.modifierFlags.intersection([.command, .option, .control]).isEmpty,
           (Int(event.keyCode) == kVK_Delete || Int(event.keyCode) == kVK_ForwardDelete),
           deleteSelectedAnnotationIfNeeded() {
            return
        }
        // 编辑器自定义热键（工具栏后半段 8 动作，settings.editorHotkeys）：
        // 匹配优先于下述系统语义（Return/Esc 先走文字输入态，S 滚动/⌘⌥S 快存
        // 等内置键序保留——自定义组合撞内置键时内置先行，设置页有冲突提示）。
        // （分发逻辑在 EditorKeyRouter：拼贴合成编辑宿主共用）
        if let action = matchEditorHotkey(event) {
            performEditorHotkeyAction(action)
            return
        }

        switch Int(event.keyCode) {
        case kVK_Escape:
            if scrollMode {
                // 采集态 Esc = 取消滚动采集（丢帧回标注态），不是取消整个截图会话
                controller.cancelScrollForUser()
                return
            }
            if textField != nil {
                // 文字输入态的 Esc：取消文字（R4 语义在编辑器内优先作用于文字）
                cancelTextEditing()
                window?.makeFirstResponder(self)
                return
            }
            // 像素测距锁定态：Esc 先退测距模式（不关截图）
            if exitRulerModeIfNeeded() { return }
            // 已选中标注：Esc 先只取消选中（不关截图）
            if dismissAnnotationSelectionIfNeeded() { return }
            // 有激活画图工具：Esc 先退回无工具纯移动态（方便整体挪选区），再按一次才退出截图
            if controller.exitActiveDrawingToolIfNeeded() { return }
            controller.perform(action: .cancel)
        case kVK_Delete, kVK_ForwardDelete:
            // 选中标注 + Delete/⌦ = 删除该条（可 ⌘Z 恢复）
            if phase == .editing, textField == nil, editingTextAnnotationIndex == nil,
               deleteSelectedAnnotationIfNeeded() { return }
            super.keyDown(with: event)
        case kVK_Return, kVK_ANSI_KeypadEnter:
            if scrollMode {
                controller.finishScrollForSelfTest()
                return
            }
            if phase == .editing {
                if textField != nil { commitTextFieldIfNeeded(); return }
                controller.perform(action: .copy)
            } else if phase == .confirmed {
                controller.perform(action: .copy)
            } else if phase == .waitingForDrag, edgeFullScreenHover {
                pickFullDisplay()
            } else if phase == .waitingForDrag, let candidate = smartActiveCandidate {
                pickSmartCandidate(candidate)
            }
        case kVK_ANSI_S:
            // ⌘⌥S 快存（内置语义，不走热键体系）；⌘S 保存与裸 S 滚动截图
            // 均已并入 settings.editorHotkeys（EditorKeyRouter 分发，见上方 match）
            if event.modifierFlags.contains(.command), event.modifierFlags.contains(.option),
               phase == .editing || phase == .confirmed {
                controller.perform(action: .quickSave)
            } else {
                super.keyDown(with: event)
            }
        default:
            // ⇧M：编辑器内一键智能脱敏（无需先点马赛克工具也可随手触发）
            if phase == .editing, textField == nil,
               Int(event.keyCode) == kVK_ANSI_M,
               event.modifierFlags.contains(.shift),
               !event.modifierFlags.contains(.command) {
                controller.toolbarAction(.autoRedact)
                return
            }
            // B：编辑器内切换克制画框美化（Smart Backdrop）
            if phase == .editing, !scrollMode, textField == nil,
               Int(event.keyCode) == kVK_ANSI_B,
               event.modifierFlags.intersection([.command, .option, .control]).isEmpty {
                controller.toolbarAction(.toggleBackdrop)
                return
            }
            // 热键 1-8 直选工具（R6）；再按同键取消回 .none（用户裁定
            // 2026-11-16：默认无工具拖动=移动选区，数字键即取即还）
            if phase == .editing,
               let tool = toolFor(keyCode: Int(event.keyCode)) {
                editorSession?.currentTool = (editorSession?.currentTool == tool) ? .none : tool
                handleToolbarToolChange()
                controller.refreshToolbar()
                needsDisplay = true
                return
            }
            super.keyDown(with: event)
        }
    }

// MARK: 编辑器自定义热键（工具栏后半段）

    /// event → 组合串 → settings.editorHotkeys 反查 action key。
    /// 仅编辑/确认阶段且无文字输入时生效（文字输入态的键必须给输入框）。
    func matchEditorHotkey(_ event: NSEvent) -> String? {
        guard textField == nil, phase == .editing || phase == .confirmed, !scrollMode, recordingMode == .none else { return nil }
        return EditorKeyRouter.matchHotkey(event)
    }

    func performEditorHotkeyAction(_ actionKey: String) {
        EditorKeyRouter.perform(actionKey, actions: editorKeyActions)
    }

    func toolFor(keyCode: Int) -> EditorSession.Tool? {
        EditorKeyRouter.tool(for: keyCode)
    }

}
