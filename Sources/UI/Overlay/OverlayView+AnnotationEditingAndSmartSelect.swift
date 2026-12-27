import AppKit
import Carbon.HIToolbox
import CoreGraphics

@MainActor
extension OverlayView {
    // MARK: - 已画标注二次编辑（悬停 / 选中 / 操控柄 / 样式）

    /// 文字命中框实测尺寸（宽 + 字形高）：与 `CGRenderer.drawText` 完全同字体，保证命中框与视觉像素 100% 对齐
    /// （Core 侧不碰字体，尺寸由 UI 量好传回；空文本返回 nil 让 Core 走启发式估宽）
    /// 唯一真源是 `measuredTextMetrics(for:)`，不另外再用 `NSString.size` 量（那还含行距，口径会漂）
    nonisolated func measuredTextSize(for annotation: AnnotationModel) -> CGSize? {
        guard let metrics = measuredTextMetrics(for: annotation) else { return nil }
        return CGSize(width: metrics.width, height: metrics.height)
    }

    /// 文字排版度量（宽 + 上伸 + 下伸）：与 `CGRenderer.drawText` **完全一致**的字体与 CTLine 量法
    ///
    /// 病例：`.text` 的 anchor 是 CoreText 的**基线**，字形向上延伸 ascent、向下延伸 descent。
    /// 旧实现把 anchor 当左上角 ⇒ 蓝色选中虚线框/悬停框/命中框整体比文字低一整个字高，永远对不齐。
    /// 这里用同一支 `NSFont.systemFont(ofSize:weight: .semibold)` + `CTLineGetTypographicBounds`
    /// 量出精确的 (width, ascent, descent)，交给 Core 按基线口径出框，蓝框与字形像素 1:1 严丝合缝。
    nonisolated func measuredTextMetrics(for annotation: AnnotationModel) -> AnnotationTextMetrics? {
        guard case .text = annotation.shape,
              let text = annotation.text, !text.isEmpty else { return nil }
        let font = NSFont.systemFont(ofSize: annotation.fontSize, weight: .semibold)
        let attributed = NSAttributedString(string: text, attributes: [.font: font])
        let line = CTLineCreateWithAttributedString(attributed)
        var ascent: CGFloat = 0
        var descent: CGFloat = 0
        let width = CGFloat(CTLineGetTypographicBounds(line, &ascent, &descent, nil))
        return AnnotationTextMetrics(width: width, ascent: ascent, descent: descent)
    }

    /// 是否有「已选中标注」（工具栏据此在选中态浮出样式胶囊）
    var hasSelectedAnnotation: Bool {
        guard phase == .editing, textField == nil, editingTextAnnotationIndex == nil else { return false }
        return selectedAnnotationIndex != nil
    }

    /// 是否允许弹出就近选中样式浮条（刚放完序号时暂时抑制，避免遮挡继续放下一枚序号）
    var shouldShowSelectionPill: Bool {
        hasSelectedAnnotation && !suppressSelectionPillForSequence
    }

    /// 当前选中标注的样式上下文（供浮条按「选中标注自身」呈献颜色/线宽/字号/马赛克/聚光灯选项）
    var selectedAnnotationStyleContext: ToolbarPanel.SelectionStyleContext? {
        guard phase == .editing,
              editingTextAnnotationIndex == nil,
              let session = editorSession,
              let idx = selectedAnnotationIndex,
              session.store.annotations.indices.contains(idx) else { return nil }
        let annotation = session.store.annotations[idx]
        let slot = ((annotation.colorIndex % AnnotationModel.palette.count) + AnnotationModel.palette.count)
            % AnnotationModel.palette.count
        var context = ToolbarPanel.SelectionStyleContext()
        switch annotation.shape {
        case .text:
            context.isText = true
            context.colorIndex = slot
            context.textFontSize = Self.nearestTextFontSize(to: annotation.fontSize)
        case .mosaic:
            context.isMosaic = true
            context.redactStyle = annotation.redactStyle
            context.strokeWidth = annotation.strokeWidth
            context.mosaicStrokeWidth = annotation.strokeWidth
        case .spotlight:
            context.isSpotlight = true
            context.spotlightCornerStyle = annotation.spotlightCornerStyle
            context.spotlightDimOpacity = annotation.spotlightDimOpacity
        case .arrow, .rect, .ellipse, .highlight, .sequence, .ruler:
            context.colorIndex = slot
            context.strokeWidth = annotation.strokeWidth
        }
        return context
    }

    /// 统一标注本体命中助手：画图工具激活时实体块仅命中描边环（内部穿透以支持亮区/框内叠画）
    func hitTestExistingAnnotation(at annotPt: CGPoint, for tool: EditorSession.Tool) -> Int? {
        guard let session = editorSession else { return nil }
        return AnnotationEditorGeometry.hitTestBody(
            at: annotPt,
            in: session.store.annotations,
            textMetricsProvider: { [self] in self.measuredTextMetrics(for: $0) },
            solidShapesBorderOnly: tool != .none
        )
    }

    /// 当前选中标注在 AppKit 全局坐标下的轴对齐包框（供属性/操作浮条就近定位）
    var selectedAnnotationGlobalRect: CGRect? {
        guard phase == .editing,
              editingTextAnnotationIndex == nil,
              let session = editorSession,
              let idx = selectedAnnotationIndex,
              session.store.annotations.indices.contains(idx) else { return nil }
        let annotBox = annotationFrameRect(for: session.store.annotations[idx])
        let localRect = CGRect(origin: annotationToLocal(annotBox.origin), size: annotBox.size)
        return convertToGlobalRect(localRect)
    }

    /// 离开已有标注回到空白画布时恢复对应光标（`.none` 独立图恢复 `.openHand`，其余恢复 `.crosshair`）
    func restoreEditorEmptySpaceCursor() {
        guard hoverEdge == nil, hoveredAutoRedactRect == nil else { return }
        if isStandaloneImage, editorSession?.currentTool == EditorSession.Tool.none {
            NSCursor.openHand.set()
        } else {
            NSCursor.crosshair.set()
        }
    }

    /// 全工具态悬停反馈：选中标注的操控柄 → `.crosshair`，任意已有标注本体 → `.openHand`
    func updateAnnotationHover(at local: CGPoint) {
        guard phase == .editing,
              !scrollMode,
              recordingMode == .none,
              textField == nil,
              editingTextAnnotationIndex == nil,
              let session = editorSession,
              case .none = editGesture,
              hoverEdge == nil,
              hoveredAutoRedactRect == nil,
              editorRectLocal.contains(local) else {
            clearAnnotationHover()
            return
        }
        let annotPt = localToAnnotation(local)
        var nextHandle: AnnotationHandle?
        var nextIndex: Int?
        if let sel = selectedAnnotationIndex, session.store.annotations.indices.contains(sel) {
            let annot = session.store.annotations[sel]
            if let handle = AnnotationEditorGeometry.hitTestHandle(
                at: annotPt, for: annot, textSize: measuredTextSize(for: annot)
            ) {
                nextIndex = sel
                nextHandle = handle
            }
        }
        if nextHandle == nil,
           let idx = hitTestExistingAnnotation(at: annotPt, for: session.currentTool) {
            nextIndex = idx
            nextHandle = .body
        }
        let hadHover = hoveredAnnotationIndex != nil || hoveredAnnotationHandle != nil
        let changed = nextIndex != hoveredAnnotationIndex || nextHandle != hoveredAnnotationHandle
        hoveredAnnotationIndex = nextIndex
        hoveredAnnotationHandle = nextHandle
        if let nextHandle {
            if case .body = nextHandle {
                NSCursor.openHand.set()
            } else {
                NSCursor.crosshair.set()
            }
        } else if hadHover, hoverEdge == nil, hoveredAutoRedactRect == nil {
            restoreEditorEmptySpaceCursor()
        }
        if changed { needsDisplay = true }
    }

    func clearAnnotationHover() {
        guard hoveredAnnotationIndex != nil || hoveredAnnotationHandle != nil else { return }
        hoveredAnnotationIndex = nil
        hoveredAnnotationHandle = nil
        restoreEditorEmptySpaceCursor()
        needsDisplay = true
    }

    /// 会话级 Esc 路由调用：已选中标注则先只取消选中（不关截图），返回 true = 吃掉了这次 Esc
    func dismissAnnotationSelectionIfNeeded() -> Bool {
        guard phase == .editing, selectedAnnotationIndex != nil else { return false }
        selectedAnnotationIndex = nil
        suppressSelectionPillForSequence = false
        hoveredAnnotationIndex = nil
        hoveredAnnotationHandle = nil
        needsDisplay = true
        controller.refreshToolbar()
        Log.event(.editor, "editor.annotation.deselect", ["via": "esc"])
        return true
    }

    /// undo / redo / 删除后做边界校验（下标漂移越界就清选中，绝不画 ghost 手柄）
    func clampAnnotationSelection() {
        guard let idx = selectedAnnotationIndex else { return }
        guard let session = editorSession, session.store.annotations.indices.contains(idx) else {
            selectedAnnotationIndex = nil
            suppressSelectionPillForSequence = false
            hoveredAnnotationIndex = nil
            hoveredAnnotationHandle = nil
            needsDisplay = true
            controller.refreshToolbar()
            return
        }
    }

    /// 工具栏换工具：真正换成「画图工具」时清掉标注选中（避免虚线框与新手势抢优先）
    func handleToolbarToolChange() {
        guard let session = editorSession else { return }
        let tool = session.currentTool
        guard tool != lastKnownTool else { return }
        lastKnownTool = tool
        clampAnnotationSelection()
        if tool != .mosaic {
            hoveredAutoRedactRect = nil
        }
        if tool != .none {
            selectedAnnotationIndex = nil
            suppressSelectionPillForSequence = false
            hoveredAnnotationIndex = nil
            hoveredAnnotationHandle = nil
            needsDisplay = true
            controller.refreshToolbar()
        } else {
            if hoveredAnnotationIndex == nil {
                restoreEditorEmptySpaceCursor()
            }
            needsDisplay = true
        }
    }

    /// 工具栏改颜色 / 线宽 / 字号 / 打码风格 / 聚光灯形态与浓度 → 实时套到当前选中的标注（可单步 ⌘Z 撤销）
    /// - `commit == false`：滑杆拖动中的逐帧预览（不压撤销栈）
    /// - `commit == true`：颜色点选 / 胶囊切换 / 滑杆松手，整段拖动只占一步撤销
    func applyStyleChangeToSelectedAnnotation(
        colorIndex: Int? = nil,
        strokeWidth: CGFloat? = nil,
        fontSize: Int? = nil,
        redactStyle: AnnotationModel.RedactStyle? = nil,
        spotlightCornerStyle: AnnotationModel.SpotlightCornerStyle? = nil,
        spotlightDimOpacity: CGFloat? = nil,
        commit: Bool = true
    ) {
        guard let session = editorSession,
              let index = selectedAnnotationIndex,
              session.store.annotations.indices.contains(index) else {
            stylePreviewSnapshot = nil
            return
        }
        var updated = session.store.annotations[index]
        if let colorIndex { updated.colorIndex = colorIndex }
        if let strokeWidth { updated.strokeWidth = strokeWidth }
        if let fontSize { updated.fontSize = CGFloat(fontSize) }
        if let redactStyle { updated.redactStyle = redactStyle }
        if let spotlightCornerStyle { updated.spotlightCornerStyle = spotlightCornerStyle }
        if let spotlightDimOpacity { updated.spotlightDimOpacity = spotlightDimOpacity }

        guard commit else {
            if stylePreviewSnapshot?.index != index { stylePreviewSnapshot = (index, session.store.annotations) }
            if updated != session.store.annotations[index] {
                session.store.previewReplace(at: index, with: updated)
                needsDisplay = true
            }
            return
        }

        if let snapshot = stylePreviewSnapshot, snapshot.index == index {
            // 拖动中：先把最终值落到预览（不压栈），再把「拖动前快照」整体压一步
            session.store.previewReplace(at: index, with: updated)
            session.store.commitMutation(previousAnnotations: snapshot.annotations)
            stylePreviewSnapshot = nil
        } else {
            stylePreviewSnapshot = nil
            session.store.updateStyle(
                at: index,
                colorIndex: colorIndex,
                strokeWidth: strokeWidth,
                fontSize: fontSize.map { CGFloat($0) },
                redactStyle: redactStyle,
                spotlightCornerStyle: spotlightCornerStyle,
                spotlightDimOpacity: spotlightDimOpacity
            )
        }
        controller.refreshToolbar()
        needsDisplay = true
    }

    /// 马赛克工具下悬停在自动脱敏块上时，高亮轻虚线轮廓并切换手型光标，直觉提示「单击可取消该处脱敏」
    func updateHoverAutoRedact(at local: CGPoint) {
        let nextRect: CGRect?
        if let session = editorSession,
           session.currentTool == .mosaic,
           hoverEdge == nil,
           editorRectLocal.contains(local) {
            nextRect = session.store.autoRedactedRect(at: localToAnnotation(local))
        } else {
            nextRect = nil
        }
        guard nextRect != hoveredAutoRedactRect else { return }
        hoveredAutoRedactRect = nextRect
        if nextRect != nil {
            NSCursor.pointingHand.set()
        } else if hoverEdge == nil {
            NSCursor.crosshair.set()
        }
        needsDisplay = true
    }

    /// 一键脱敏命中后短暂闪一下轻蓝轮廓（~0.55s，不入导出图）
    func flashAutoRedactRects(_ rects: [CGRect]) {
        autoRedactFlashWork?.cancel()
        flashedAutoRedactRects = rects
        needsDisplay = true
        let work = DispatchWorkItem { [weak self] in
            self?.flashedAutoRedactRects = []
            self?.needsDisplay = true
        }
        autoRedactFlashWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.55, execute: work)
    }

    /// 编辑器画布顶部轻提示胶囊（默认 1.6s 后自动收起；`duration <= 0` 常驻直到新提示替换或调用 `hideEditorToast()`）
    func showEditorToast(_ text: String, duration: TimeInterval = 1.6) {
        editorToastWork?.cancel()
        editorToastWork = nil
        editorToastText = text
        needsDisplay = true
        guard duration > 0 else { return }
        let work = DispatchWorkItem { [weak self] in
            self?.editorToastText = nil
            self?.editorToastWork = nil
            self?.needsDisplay = true
        }
        editorToastWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + duration, execute: work)
    }

    func hideEditorToast() {
        editorToastWork?.cancel()
        editorToastWork = nil
        guard editorToastText != nil else { return }
        editorToastText = nil
        needsDisplay = true
    }

    /// 编辑态：光标是否压在手柄上（决定光标形状 + 手柄高亮）
    func updateHoverEdge(at local: CGPoint) {
        let isRecPrep = (recordingMode == .preparing)
        let rect = isRecPrep ? recordingRectLocal : editorRectLocal
        let edge: SelectionEdge? = (rect.width >= SelectionGeometry.handleVisibilityThreshold
            || rect.height >= SelectionGeometry.handleVisibilityThreshold)
            ? SelectionGeometry.edge(atLocal: local, in: rect)
            : nil
        if isRecPrep {
            hoverEdge = edge
            if let edge {
                switch edge {
                case .left, .right: NSCursor.resizeLeftRight.set()
                case .top, .bottom: NSCursor.resizeUpDown.set()
                case .topLeft, .bottomRight, .topRight, .bottomLeft: NSCursor.crosshair.set()
                }
            } else if rect.contains(local) {
                NSCursor.openHand.set()
            } else {
                NSCursor.arrow.set()
            }
            needsDisplay = true
            return
        }
        guard edge != hoverEdge else { return }
        hoverEdge = edge
        if let edge {
            switch edge {
            case .left, .right: NSCursor.resizeLeftRight.set()
            case .top, .bottom: NSCursor.resizeUpDown.set()
            case .topLeft, .bottomRight: NSCursor.crosshair.set()
            case .topRight, .bottomLeft: NSCursor.crosshair.set()
            }
        } else if isStandaloneImage, editorSession?.currentTool == EditorSession.Tool.none, editorRectLocal.contains(local) {
            NSCursor.openHand.set()
        } else {
            NSCursor.crosshair.set()
        }
        needsDisplay = true
    }

    // MARK: - 独立外源图滚轮/捏合缩放与平移

    override func scrollWheel(with event: NSEvent) {
        // 智能框选态：滚轮 = 切候选层级（向内缩 / 向外扩），不让滚轮穿透
        if phase == .waitingForDrag, !scrollMode, recordingMode == .none,
           !edgeFullScreenHover, smartStack.candidates.count > 1 {
            handleSmartLayerScroll(event)
            return
        }
        guard phase == .editing, !scrollMode, isStandaloneImage else {
            super.scrollWheel(with: event)
            return
        }
        let anchor = convert(event.locationInWindow, from: nil)
        if event.modifierFlags.contains(.shift) {
            let dx = event.hasPreciseScrollingDeltas ? event.scrollingDeltaX : event.scrollingDeltaX * 14
            let dy = event.hasPreciseScrollingDeltas ? event.scrollingDeltaY : event.scrollingDeltaY * 14
            panStandalone(dx: dx, dy: dy)
            return
        }
        guard event.momentumPhase.isEmpty else { return }
        let deltaY = event.scrollingDeltaY
        guard deltaY != 0 else { return }
        let factor: CGFloat
        if event.hasPreciseScrollingDeltas {
            let clamped = min(max(deltaY, -40), 40)
            factor = pow(1.008, clamped)
        } else {
            let clamped = min(max(deltaY, -5), 5)
            factor = pow(1.12, clamped)
        }
        applyStandaloneZoom(factor: factor, anchor: anchor)
    }

    /// 滚轮切层：向上滚动 = 增大层级（向外扩，如 文字行 → 控件 → 区域 → 窗口），
    /// 向下滚动 = 减小层级（向内缩）。惯性尾帧直接忽略，避免一滑跳好几层。
    func handleSmartLayerScroll(_ event: NSEvent) {
        guard event.momentumPhase.isEmpty else { return }
        let deltaY = event.hasPreciseScrollingDeltas ? event.scrollingDeltaY : event.scrollingDeltaY * 12
        guard deltaY != 0 else { return }
        smartScrollAccumulator += deltaY
        let threshold: CGFloat = 12
        guard abs(smartScrollAccumulator) >= threshold else { return }
        let step: Int = smartScrollAccumulator > 0 ? 1 : -1
        smartScrollAccumulator = 0
        stepSmartLayer(by: step, via: "scroll")
    }

    /// 智能框选切层（滚轮 / ↑↓ 共用）：step > 0 向外扩一层，step < 0 向内缩一层。
    /// 切层后置 `smartLayerUserPinned`——后续异步 AX/Vision 回填不再把层级抢回默认值。
    func stepSmartLayer(by step: Int, via source: String) {
        let count = smartStack.candidates.count
        guard count > 1 else { return }
        let next = min(max(smartCandidateIndex + step, 0), count - 1)
        guard next != smartCandidateIndex else { return }
        smartCandidateIndex = next
        smartLayerUserPinned = true
        applySmartHoverTarget(animate: true)
        Log.event(.overlay, "overlay.smart.layer", [
            "index": "\(next + 1)/\(count)",
            "kind": smartActiveCandidate?.kind.displayName ?? "?",
            "via": source,
        ])
    }

    override func magnify(with event: NSEvent) {
        guard phase == .editing, !scrollMode, isStandaloneImage else {
            super.magnify(with: event)
            return
        }
        let factor = max(0.2, 1 + event.magnification)
        applyStandaloneZoom(factor: factor, anchor: convert(event.locationInWindow, from: nil))
    }

    func standaloneWidthBounds(for session: EditorSession) -> (minW: CGFloat, maxW: CGFloat, nativeW: CGFloat, aspect: CGFloat) {
        let backing = max(1, window?.backingScaleFactor ?? 2)
        let imgW = max(1, CGFloat(session.baseImage.width))
        let imgH = max(1, CGFloat(session.baseImage.height))
        let aspect = imgW / imgH
        let nativeW = imgW / backing
        let maxSafeDimPt = min(7200.0, 14400.0 / backing)
        let maxWByHeight = maxSafeDimPt * aspect
        let maxW = max(nativeW, min(max(nativeW * 2.5, bounds.width * 2.0), min(maxSafeDimPt, maxWByHeight)))
        let minW = min(max(80.0, nativeW * 0.1), maxW)
        return (minW, maxW, nativeW, aspect)
    }

    func applyStandaloneZoom(factor: CGFloat, anchor: CGPoint) {
        guard let session = editorSession, factor > 0 else { return }
        let (minW, maxW, nativeW, aspect) = standaloneWidthBounds(for: session)
        let oldRect = editorRectLocal
        guard oldRect.width > 0, oldRect.height > 0 else { return }
        let newW = min(max(oldRect.width * factor, minW), maxW)
        guard abs(newW - oldRect.width) > 0.25 else { return }
        let newH = newW / aspect
        let u = (anchor.x - oldRect.minX) / oldRect.width
        let v = (anchor.y - oldRect.minY) / oldRect.height
        let newRect = CGRect(
            x: anchor.x - u * newW,
            y: anchor.y - v * newH,
            width: newW,
            height: newH
        )
        editorRectLocal = SelectionGeometry.movedPartiallyVisible(newRect, by: .zero, in: bounds)
        controller.zoomStandaloneSelection(to: convertToGlobalRect(editorRectLocal))
        let pct = Int(round((editorRectLocal.width / max(1, nativeW)) * 100))
        showStandaloneZoomHUD("\(pct)%")
        needsDisplay = true
    }

    func panStandalone(dx: CGFloat, dy: CGFloat) {
        guard editorSession != nil else { return }
        let next = SelectionGeometry.movedPartiallyVisible(editorRectLocal, by: CGSize(width: dx, height: dy), in: bounds)
        guard next != editorRectLocal else { return }
        editorRectLocal = next
        controller.zoomStandaloneSelection(to: convertToGlobalRect(editorRectLocal))
        syncToolbarForLiveSelection()
        needsDisplay = true
    }

    func toggleStandaloneDoubleClickZoom(at point: CGPoint) {
        guard let session = editorSession else { return }
        let (_, maxW, nativeW, aspect) = standaloneWidthBounds(for: session)
        let fitRect = standaloneFitRectLocal.width > 10 ? standaloneFitRectLocal : editorRectLocal
        let isNearFit = abs(editorRectLocal.width - fitRect.width) < 6
        if isNearFit && nativeW > fitRect.width * 1.15 {
            let targetW = min(nativeW, maxW)
            let targetH = targetW / aspect
            let u = (point.x - editorRectLocal.minX) / max(1, editorRectLocal.width)
            let v = (point.y - editorRectLocal.minY) / max(1, editorRectLocal.height)
            let zoomed = CGRect(x: point.x - u * targetW, y: point.y - v * targetH, width: targetW, height: targetH)
            editorRectLocal = SelectionGeometry.movedPartiallyVisible(zoomed, by: .zero, in: bounds)
            controller.zoomStandaloneSelection(to: convertToGlobalRect(editorRectLocal))
            showStandaloneZoomHUD("1:1")
        } else {
            editorRectLocal = fitRect
            controller.zoomStandaloneSelection(to: convertToGlobalRect(editorRectLocal))
            let pct = Int(round((fitRect.width / max(1, nativeW)) * 100))
            showStandaloneZoomHUD("\(pct)%")
        }
        needsDisplay = true
    }

    func showStandaloneZoomHUD(_ text: String) {
        standaloneZoomHudText = text
        standaloneZoomHudWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.standaloneZoomHudText = nil
            self?.needsDisplay = true
        }
        standaloneZoomHudWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0, execute: work)
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        if let qrView = qrQuickActionView, qrView.isShowingCard {
            let local = convert(event.locationInWindow, from: nil)
            if qrView.isPointOverCard(local) {
                return
            }
        }
        if hoveredLocalRect != nil || !smartStack.isEmpty || edgeFullScreenHover {
            clearHover()
        }
        if isWaitingForDrag {
            controller.handleOverlayMouseExited()
        }
    }

    // MARK: - 智能框选（实时候选栈 / 滚轮切层）

    /// 智框状态彻底重置（窗口复用：新会话新冻结帧，视觉缓存一并清空）
    func resetSmartSelectionState() {
        smartProbeTask?.cancel()
        smartProbeTask = nil
        smartProbeEpoch &+= 1
        latestAXCandidates = []
        latestWindowCandidate = nil
        smartStack = .empty
        smartCandidateIndex = 0
        smartLayerUserPinned = false
        smartScrollAccumulator = 0
        smartTextLines = []
        smartVisualRects = []
        smartBarcodes = []
        smartVisualTables = []
        smartGrayImage = nil
        hoveredLocalRect = nil
        edgeFullScreenHover = false
    }

    /// 视觉探测回填：文本行（最早就绪的一层）
    func updateSmartVisionTextLines(_ lines: [CGRect]) {
        smartTextLines = lines
        refreshSmartStackAfterVisionUpdate()
    }

    /// 视觉探测回填：控件 / 区域
    func updateSmartVisionRects(_ rects: [CGRect]) {
        smartVisualRects = rects
        refreshSmartStackAfterVisionUpdate()
    }

    /// 视觉探测回填：二维码 / 二维条码（光学验真 + 可选解码载荷）
    func updateSmartVisionBarcodes(_ barcodes: [DetectedSmartBarcode]) {
        smartBarcodes = barcodes
        refreshSmartStackAfterVisionUpdate()
    }

    /// 视觉探测回填：表格结构（单元格 / 行 / 列）
    func updateSmartVisionTables(_ tables: [DetectedVisualTable]) {
        smartVisualTables = tables
        refreshSmartStackAfterVisionUpdate()
    }

    /// 视觉探测回填：1x 对比度保留灰度图（AX 可见边界验真）
    func updateSmartOrthogonalGray(_ gray: OrthogonalGrayImage?) {
        smartGrayImage = gray
        refreshSmartStackAfterVisionUpdate()
    }

    /// 新视觉结果到达时，若仍在选区悬停态，立即用缓存重算当前光标处候选栈并平滑过渡
    func refreshSmartStackAfterVisionUpdate() {
        guard phase == .waitingForDrag, !edgeFullScreenHover, recordingMode == .none else { return }
        guard !NSEvent.modifierFlags.contains(.option), let frame = window?.frame else { return }
        let global = CGPoint(x: frame.minX + cursorLocal.x, y: frame.maxY - cursorLocal.y)
        rebuildSmartStack(atGlobalPoint: global, screenFrame: frame, resetIndex: false)
    }

    /// 用「当前缓存的文本行 + 识别区域 + 二维码 + 表格结构 + AX 控件 + 窗口」重算候选栈，并平滑变形到当前层级
    func rebuildSmartStack(atGlobalPoint global: CGPoint, screenFrame: CGRect, resetIndex: Bool) {
        let stack = SmartCandidateResolver.buildStack(
            atGlobalPoint: global,
            screenFrame: screenFrame,
            textLines: smartTextLines,
            visualRects: smartVisualRects,
            detectedBarcodes: smartBarcodes,
            visualTables: smartVisualTables,
            axCandidates: latestAXCandidates,
            windowCandidate: latestWindowCandidate,
            grayImage: smartGrayImage
        )
        let count = stack.candidates.count
        if resetIndex {
            smartLayerUserPinned = false
            smartCandidateIndex = count > 0 ? min(max(stack.defaultIndex, 0), count - 1) : 0
        } else if !smartLayerUserPinned {
            // 异步 AX / Vision 到达且用户尚未滚轮切层时，跟随解析器算出的最优默认层级
            smartCandidateIndex = count > 0 ? min(max(stack.defaultIndex, 0), count - 1) : 0
        } else {
            smartCandidateIndex = count > 0 ? min(max(smartCandidateIndex, 0), count - 1) : 0
        }
        smartStack = stack
        applySmartHoverTarget(animate: true)
    }

    private func maxEdgeDelta(_ a: CGRect, _ b: CGRect) -> CGFloat {
        max(
            abs(a.minX - b.minX),
            max(abs(a.minY - b.minY), max(abs(a.maxX - b.maxX), abs(a.maxY - b.maxY)))
        )
    }

    /// 当前层级候选 → 悬停高亮矩形（Render-Server CABasicAnimation 120Hz 硬件平滑变形）
    func applySmartHoverTarget(animate: Bool) {
        guard let candidate = smartActiveCandidate, let frame = window?.frame else {
            hoveredLocalRect = nil
            requestHoverRedraw(includeHover: true, animated: false)
            return
        }
        let next = localRect(fromGlobal: candidate.rectGlobal, frame: frame)
        if let existing = hoveredLocalRect, maxEdgeDelta(next, existing) < 1.5 {
            // 仅在角标文案变化（异步候选数量/类型补齐）或二维码载荷到达时刷新；忽略 <1.5pt 微抖动避免重启 160ms 变形动画
            let nextLabel = hoverBadgeLabel(candidate: candidate, rect: existing)
            let qrPayloadChanged = candidate.isBarcode
                && candidate.barcodePayload != nil
                && qrQuickActionView?.currentPayload != candidate.barcodePayload
            if nextLabel != selectionBadgeView?.currentText || qrPayloadChanged {
                requestHoverRedraw(includeHover: true, animated: false)
            }
            return
        }
        hoveredLocalRect = next
        requestHoverRedraw(includeHover: true, animated: animate)
    }

    /// 异步 AX 探测控件候选（防乱序：代际 + 态 + Option 校验，过期结果一律丢弃）
    func startSmartProbeTask(atGlobalPoint global: CGPoint) {
        smartProbeEpoch &+= 1
        let epoch = smartProbeEpoch
        smartProbeTask?.cancel()
        smartProbeTask = nil
        guard let prober = AppCoordinatorShared.deps?.smartElementProber else { return }
        if cachedMainScreenHeight <= 0 {
            refreshCachedMainScreenHeight()
        }
        let mainHeight = cachedMainScreenHeight
        smartProbeTask = Task { [weak self] in
            // 45ms 防抖：快速扫屏时取消 95% 中途 AX IPC，视觉候选与内存窗口快照仍为 0ms 即时响应
            try? await Task.sleep(nanoseconds: 45_000_000)
            guard !Task.isCancelled else { return }
            let shouldProbe: Bool = {
                guard let view = self,
                      epoch == view.smartProbeEpoch,
                      view.phase == .waitingForDrag,
                      !view.edgeFullScreenHover,
                      !NSEvent.modifierFlags.contains(.option) else { return false }
                return true
            }()
            guard shouldProbe else { return }
            let axCandidates = await prober.probe(
                atGlobalPoint: global,
                mainScreenHeight: mainHeight,
                excludingPID: getpid()
            )
            guard let self, !Task.isCancelled, epoch == self.smartProbeEpoch,
                  self.phase == .waitingForDrag,
                  !self.edgeFullScreenHover,
                  !NSEvent.modifierFlags.contains(.option),
                  let frame = self.window?.frame else { return }
            self.latestAXCandidates = axCandidates
            self.rebuildSmartStack(atGlobalPoint: global, screenFrame: frame, resetIndex: false)
        }
    }

    /// 鼠标位置的智能候选探测（三层融合，越内层越优先，滚轮可切层）：
    /// - 鼠标靠近屏幕四边（≤14pt）：框体平滑变形为整屏预览（单击/Enter 框选整屏）；
    /// - 屏内：文本行 / AX 控件 / 识别区域 / 窗口 由 SmartCandidateResolver 融合成候选栈，
    ///   视觉结果与窗口候选都走同步缓存（0ms 响应），只有 AX 探测是异步回填。
    func updateHover(at local: CGPoint, force: Bool = false) {
        // Option 按住 = 临时禁用智能框选（保留手动拖选）
        if NSEvent.modifierFlags.contains(.option) {
            clearHover()
            return
        }
        let edgeMargin: CGFloat = 14
        let nearEdge = local.x <= edgeMargin
            || local.x >= bounds.width - edgeMargin
            || local.y <= edgeMargin
            || local.y >= bounds.height - edgeMargin

        if nearEdge {
            if !edgeFullScreenHover {
                edgeFullScreenHover = true
                // 整屏预览是最高层级：撤掉智能候选与在途 AX 探测
                smartProbeTask?.cancel()
                smartProbeTask = nil
                smartProbeEpoch &+= 1
                latestAXCandidates = []
                latestWindowCandidate = nil
                smartStack = .empty
                smartCandidateIndex = 0
                smartScrollAccumulator = 0
                hoveredLocalRect = bounds
                syncSelectionChromeAndScheduleMorphIfNeeded(animated: true)
            }
            return
        }

        let leavingEdge = edgeFullScreenHover
        if leavingEdge {
            edgeFullScreenHover = false
        }

        let now = CACurrentMediaTime()
        let moved = abs(local.x - hoverProbePoint.x) > 2.5 || abs(local.y - hoverProbePoint.y) > 2.5
        guard leavingEdge || moved || force || now - hoverProbeTime > 0.08 else { return }
        hoverProbePoint = local
        hoverProbeTime = now
        guard let frame = window?.frame else { return }
        let global = CGPoint(x: frame.minX + local.x, y: frame.maxY - local.y)

        // ① 窗口命中最便宜：优先查会话开始抓拍的 WindowSnapshot（纯内存 O(N)，零 WindowServer IPC）
        // 快照存在但返回 nil 说明光标在空白桌面壁纸上，不再回退同步 CGWindowListCopyWindowInfo IPC
        let hitWindow = cachedWindowSnapshot != nil
            ? cachedWindowSnapshot?.window(atGlobalPoint: global)
            : WindowLocator.window(atGlobalPoint: global, excludingPID: getpid())
        latestWindowCandidate = hitWindow.map { win in
            SmartSelectionCandidate(
                rectGlobal: win.rectGlobal,
                kind: .window,
                windowID: win.windowID,
                ownerName: win.ownerName,
                title: win.title
            )
        }

        // ② 点已移出上一轮 AX 候选范围：立刻丢弃，绝不让过期控件框跟着光标跑；
        // 若光标已离开上一轮的 AX 单元格（但仍落在外层 AXRow/AXTable 内），清掉旧 cell/row/column，
        // 让缓存的 smartVisualTables 立即 0ms 切到新单元格，同时保留外层非表格单元候选待新 AX 回填。
        if !latestAXCandidates.isEmpty {
            if !latestAXCandidates.contains(where: { $0.rectGlobal.contains(global) }) {
                latestAXCandidates = []
            } else if latestAXCandidates.contains(where: { $0.kind == .tableCell }),
                      !latestAXCandidates.contains(where: { $0.kind == .tableCell && $0.rectGlobal.contains(global) }) {
                latestAXCandidates = latestAXCandidates.filter { candidate in
                    candidate.kind != .tableCell
                        && candidate.kind != .tableRow
                        && candidate.kind != .tableColumn
                        && candidate.rectGlobal.contains(global)
                }
            }
        }

        // ③ 文本行 / 识别区域 / 窗口都是已缓存结果：同步重算，0ms 出框
        rebuildSmartStack(atGlobalPoint: global, screenFrame: frame, resetIndex: true)
        if leavingEdge {
            syncSelectionChromeAndScheduleMorphIfNeeded(animated: true)
        }
        // ④ AX 控件候选异步补齐（同点同代位合并后仍走平滑过渡）
        startSmartProbeTask(atGlobalPoint: global)
    }

    /// AppKit 全局矩形（Y 向上）→ 视图本地矩形（Y 向下）
    func localRect(fromGlobal rect: CGRect, frame: CGRect) -> CGRect {
        CGRect(
            x: rect.minX - frame.minX,
            y: frame.maxY - rect.maxY,
            width: rect.width,
            height: rect.height
        )
    }

    /// Option 键：选区阶段按住临时禁用智能框选；编辑态按住 ⌃ 临时开启像素测距、⇧ 实时切换 pt/px
    override func flagsChanged(with event: NSEvent) {
        super.flagsChanged(with: event)
        if phase == .editing, !scrollMode, recordingMode == .none, textField == nil {
            let newCtrl = event.modifierFlags.contains(.control)
            let newShift = event.modifierFlags.contains(.shift)
            let wasActive = isRulerActive
            controlKeyHeldInEditor = newCtrl
            shiftKeyHeldInEditor = newShift
            let nowActive = isRulerActive
            if nowActive {
                updateRulerProbe(at: cursorLocal)
                needsDisplay = true
            } else if wasActive {
                currentRulerProbe = nil
                needsDisplay = true
            }
            return
        }
        guard phase == .waitingForDrag, !scrollMode, recordingMode == .none else { return }
        if event.modifierFlags.contains(.option) {
            smartProbeTask?.cancel()
            smartProbeTask = nil
            smartProbeEpoch &+= 1
            latestAXCandidates = []
            latestWindowCandidate = nil
            smartStack = .empty
            smartCandidateIndex = 0
            smartScrollAccumulator = 0
            hoveredLocalRect = nil
            edgeFullScreenHover = false
            syncSelectionChromeAndScheduleMorphIfNeeded(animated: false)
        } else {
            updateHover(at: cursorLocal, force: true)
        }
    }

    func clearHover() {
        smartProbeTask?.cancel()
        smartProbeTask = nil
        smartProbeEpoch &+= 1
        latestAXCandidates = []
        latestWindowCandidate = nil
        smartStack = .empty
        smartCandidateIndex = 0
        smartLayerUserPinned = false
        smartScrollAccumulator = 0
        // 文本行/识别区域是「冻结帧级」缓存，与光标无关——这里刻意保留，
        // 否则 Option 临时开关或鼠标移出再回来就要重新等 20-40ms 才出框
        edgeFullScreenHover = false
        hoveredLocalRect = nil
        if usesGPUSelectionChrome {
            syncSelectionChromeAndScheduleMorphIfNeeded(animated: false)
        } else {
            qrQuickActionView?.hide()
            needsDisplay = true
        }
    }

    // MARK: - 光标

    override func resetCursorRects() {
        if case .preparing = recordingMode {
            if isDualDisplayFullScreenPreparing {
                addCursorRect(bounds, cursor: .arrow)
                return
            }
            addCursorRect(recordingRectLocal, cursor: .openHand)
            addCursorRect(bounds.minus(recordingRectLocal), cursor: .arrow)
            return
        }
        switch phase {
        case .editing:
            addCursorRect(editorRectLocal, cursor: .crosshair)
            addCursorRect(bounds.minus(editorRectLocal), cursor: .arrow)
        default:
            addCursorRect(bounds, cursor: .crosshair)
        }
    }

    // MARK: - 手势

    /// 窗层兜底起拖（幂等）：down/drag 到达窗时若还没起拖就立即起。
    /// 覆盖两种丢 mouseDown 的时序：①冻结窗口期按下（窗未上屏）；②按下落在
    /// keyWin=false 的窗（AppKit 丢弃到 responder 但拖拽会话仍喂窗）。
    /// 由 OverlayWindow.sendEvent 调用（窗层事件总闸）；view 自己的
    /// mouseDown 正常路径不受影响（phase guard 幂等）。
    func beginDragIfNeeded(from point: CGPoint) {
        guard phase == .waitingForDrag else { return }
        if shouldShowAXHint, axHintBannerRect?.contains(point) == true { return }
        if dualDisplayQuickHintVisible, dualDisplayQuickBannerRect?.contains(point) == true { return }
        ignoreNextMouseUpAfterEarlyCommit = false
        phase = .dragging(start: point)
        selectionLocal = CGRect(origin: point, size: .zero)
        Log.event(.overlay, "overlay.drag.recover", ["pt": "\(Int(point.x)),\(Int(point.y))"])
        syncSelectionChromeAndScheduleMorphIfNeeded(animated: false)
        syncMagnifier()
    }

    override func mouseDown(with event: NSEvent) {
        super.mouseDown(with: event)
        ignoreNextMouseUpAfterEarlyCommit = false
        let point = convert(event.locationInWindow, from: nil)
        Log.event(.overlay, "overlay.mousedown", [
            "phase": phaseLabel, "pt": "\(Int(point.x)),\(Int(point.y))",
        ])
        if case .preparing = recordingMode {
            if isDualDisplayFullScreenPreparing {
                return
            }
            if let edge = SelectionGeometry.edge(atLocal: point, in: recordingRectLocal) {
                editGesture = .resize(edge: edge, startRect: recordingRectLocal)
            } else if recordingRectLocal.contains(point) {
                editGesture = .move(startRect: recordingRectLocal, startPoint: point)
            }
            return
        }
        switch phase {
        case .waitingForDrag:
            if dualDisplayQuickHintVisible,
               let dualBanner = dualDisplayQuickBannerRect,
               dualBanner.contains(point) {
                controller.enterDualDisplayRecordingFromSelection()
                return
            }
            // 辅助功能轻提示条优先吃点击：点主区 = 退出截图并直达授权；点 × = 不再提示
            // （两条路径都不进入拖选，也不影响后续继续截图）
            if shouldShowAXHint, let banner = axHintBannerRect, banner.contains(point) {
                if let closeRect = axHintCloseRect, closeRect.contains(point) {
                    dismissAccessibilityHint()
                } else {
                    activateAccessibilityHint()
                }
                return
            }
            // 智能框选（用户裁定）：单击 = 直接确认当前智能候选 0ms 秒进编辑态，
            // 因此这里不再做「双击=全屏」的双击分流（全屏走边缘 ≤14pt 悬停单击 / Enter / 快捷键）；
            // 按下即进入框选，拖动仍可自由改选区。
            phase = .dragging(start: point)
            selectionLocal = CGRect(origin: point, size: .zero)
            window?.makeKey()
            syncSelectionChromeAndScheduleMorphIfNeeded(animated: false)
            syncMagnifier()
        case .confirmed:
            // 双击=copy 已移除（用户裁定 2026-11-17「我还没 Enter，贴图就不要
            // 生成」——确认动作只走 Enter/工具栏按钮，鼠标双击不得隐式完成）
            break
        case .editing:
            handleEditorMouseDown(point, event: event)
        case .dragging:
            break
        }
    }

    override func mouseDragged(with event: NSEvent) {
        super.mouseDragged(with: event)
        draggedEventCount += 1
        if case .preparing = recordingMode {
            if isDualDisplayFullScreenPreparing {
                return
            }
            let point = convert(event.locationInWindow, from: nil)
            switch editGesture {
            case .resize(let edge, let startRect):
                recordingRectLocal = SelectionGeometry.resized(startRect, edge: edge, to: point, limit: bounds)
            case .move(let startRect, let startPoint):
                let delta = CGSize(width: point.x - startPoint.x, height: point.y - startPoint.y)
                recordingRectLocal = SelectionGeometry.moved(startRect, by: delta, limit: bounds)
            case .none, .editAnnotation:
                return
            }
            if let screen = hostScreen {
                controller.updateRecordingRegionGlobal(convertToGlobalRect(recordingRectLocal), on: screen)
            }
            needsDisplay = true
            return
        }
        switch phase {
        case .dragging(let start):
            let point = convert(event.locationInWindow, from: nil)
            var clamped = CGPoint(
                x: min(max(point.x, 0), bounds.width),
                y: min(max(point.y, 0), bounds.height)
            )
            // Shift：锁 1:1（以按下点为锚，取较短边，方向跟随鼠标）
            if event.modifierFlags.contains(.shift) {
                let dx = clamped.x - start.x
                let dy = clamped.y - start.y
                let side = min(abs(dx), abs(dy))
                clamped = CGPoint(
                    x: start.x + (dx < 0 ? -side : side),
                    y: start.y + (dy < 0 ? -side : side)
                )
            }
            cursorLocal = clamped
            selectionLocal = CGRect(
                x: min(start.x, clamped.x),
                y: min(start.y, clamped.y),
                width: abs(clamped.x - start.x),
                height: abs(clamped.y - start.y)
            )
            syncSelectionChromeAndScheduleMorphIfNeeded(animated: false)
            syncMagnifier()
        case .editing:
            handleEditorDragged(convert(event.locationInWindow, from: nil))
        default:
            break
        }
    }

    override func mouseUp(with event: NSEvent) {
        super.mouseUp(with: event)
        if ignoreNextMouseUpAfterEarlyCommit {
            ignoreNextMouseUpAfterEarlyCommit = false
            controller.setEditorCanvasInteractionActive(false)
            Log.event(.overlay, "overlay.mouseup.ignoredAfterEarlyCommit", ["phase": phaseLabel])
            return
        }
        if case .preparing = recordingMode {
            if isDualDisplayFullScreenPreparing {
                return
            }
            commitRecordingEditGestureIfNeeded()
            return
        }
        switch phase {
        case .dragging:
            Log.event(.overlay, "overlay.mouseup", [
                "sel": "\(Int(selectionLocal.minX)),\(Int(selectionLocal.minY)),\(Int(selectionLocal.width)),\(Int(selectionLocal.height))",
                "phase": phaseLabel,
                "objId": "\(Unmanaged.passUnretained(self).toOpaque())",
            ])
            if selectionLocal.width < minSelectionSize || selectionLocal.height < minSelectionSize {
                phase = .waitingForDrag
                selectionLocal = .zero
                syncSelectionChromeAndScheduleMorphIfNeeded(animated: false)
                syncMagnifier()
                // 单击（未拖动）确认：边缘全屏 → 整屏；否则当前智能候选 → 0ms 秒进编辑态
                if edgeFullScreenHover {
                    pickFullDisplay()
                } else if let candidate = smartActiveCandidate {
                    pickSmartCandidate(candidate)
                }
                return
            }
            _ = commitDraggingSelection(via: "mouseUp")
        case .editing:
            handleEditorMouseUp(convert(event.locationInWindow, from: nil))
        default:
            break
        }
    }

    /// 统一提交当前拖选框（mouseUp / 拖拽期直接按 Enter 或快捷键共用）
    @discardableResult
    func commitDraggingSelection(via: String) -> Bool {
        guard case .dragging = phase,
              selectionLocal.width >= minSelectionSize,
              selectionLocal.height >= minSelectionSize else {
            return false
        }
        Log.event(.overlay, "overlay.drag.commit", [
            "via": via,
            "sel": "\(Int(selectionLocal.minX)),\(Int(selectionLocal.minY)),\(Int(selectionLocal.width)),\(Int(selectionLocal.height))",
        ])
        selectionLocal = snapToPixelGrid(selectionLocal)
        phase = .confirmed
        syncSelectionChromeAndScheduleMorphIfNeeded(animated: false)
        syncMagnifier()
        // 松手即激活：capture 冻结 ~100-200ms 期间用户可能已按键，
        // 未激活 App 的键盘事件全给前台 App（用户实报：Enter/Esc 无响应）
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
        window?.makeFirstResponder(self)
        let globalRect = convertToGlobalRect(selectionLocal)
        guard let screen = hostScreen ?? NSScreen.main ?? NSScreen.screens.first else { return false }
        controller.didSelect(rect: globalRect, on: screen)
        return true
    }

    func commitRecordingEditGestureIfNeeded() {
        if case .none = editGesture { return }
        recordingRectLocal = snapToPixelGrid(recordingRectLocal)
        editGesture = .none
        if let screen = hostScreen {
            controller.updateRecordingRegionGlobal(convertToGlobalRect(recordingRectLocal), on: screen)
        }
        needsDisplay = true
    }

    // MARK: - 整窗 / 全屏采集

    /// 智能候选确认（单击 / Enter 共用）：
    /// - 直接裁冻结帧（windowID=nil）= 0ms 秒进编辑态，不用等屏捕；
    /// - 只有 `.window` 层拿 windowID 走 SCK 单窗口滤镜（被遮挡也正确）。
    func pickSmartCandidate(_ target: SmartSelectionCandidate) {
        guard let screen = hostScreen else { return }
        if let frame = window?.frame {
            selectionLocal = snapToPixelGrid(CGRect(
                x: target.rectGlobal.minX - frame.minX,
                y: frame.maxY - target.rectGlobal.maxY,
                width: target.rectGlobal.width,
                height: target.rectGlobal.height
            ))
        }
        phase = .confirmed
        syncSelectionChromeAndScheduleMorphIfNeeded(animated: false)
        syncMagnifier()
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
        window?.makeFirstResponder(self)
        Log.event(.overlay, "overlay.pick.smart", [
            "kind": target.kind.displayName,
            "owner": target.ownerName,
            "title": target.title,
            "size": "\(Int(target.rectGlobal.width))x\(Int(target.rectGlobal.height))",
            "layer": "\(smartCandidateIndex + 1)/\(max(1, smartStack.candidates.count))",
        ])
        if Self.isWindowKind(target.kind), let windowID = target.windowID {
            controller.didSelect(rect: target.rectGlobal, on: screen, windowID: windowID)
        } else {
            // 文本行 / 控件 / 区域 / 识别块：直接裁冻结帧，0ms 进编辑态（所见 = 所得）
            controller.didSelect(rect: target.rectGlobal, on: screen, windowID: nil)
        }
    }

    func pickFullDisplay() {
        guard let screen = hostScreen else { return }
        selectionLocal = bounds
        phase = .confirmed
        syncSelectionChromeAndScheduleMorphIfNeeded(animated: false)
        syncMagnifier()
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
        window?.makeFirstResponder(self)
        Log.event(.overlay, "overlay.pick.fullscreen", [
            "screen": "\(Int(screen.frame.width))x\(Int(screen.frame.height))",
        ])
        controller.didSelect(rect: screen.frame, on: screen)
    }

    /// 外部入口（热键 ⌘⇧S / 托盘菜单）：直接整屏
    func pickFullDisplayExternally() {
        guard phase == .waitingForDrag else { return }
        pickFullDisplay()
    }

}
