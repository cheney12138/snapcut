import AppKit
import Carbon.HIToolbox
import CoreGraphics

/// 拼贴合成编辑宿主（设计定稿 §1.4）：点「⟐ 合成整体」后的标注编辑窗口。
///
/// EditorSession = baseImage + AnnotationStore + 渲染参数，renderFinalImage()
/// 独立可用 ⇒ 整体复用；ToolbarPanel.configure 直接驱动 undo/redo/工具/颜色/粗细。
/// 与 Overlay 编辑器的差异只有三点：
/// 1. 宿主窗是普通标题窗（非全屏覆盖层），底图 = 组合成图（虚拟 selectionGlobal）
/// 2. ToolbarPanel.place(aboveGlobal:) 贴窗顶
/// 3. 键盘路由走共享 EditorKeyRouter + 本视图的 Esc/Enter 内置语义
///
/// onAction 语义映射（裁决书）：
/// - done → renderFinalImage + 复制（ExportCoordinator 链路）
/// - save → savePanel；cancel → 确认后关窗（合成图已丢弃，回不到组）
/// - pin → 合成图（含标注）重新 pin 回桌面，继续参与下一轮磁吸
@MainActor
final class CollageEditorWindowController: NSWindowController, NSWindowDelegate {
    /// 存活实例（窗口关闭前防 ARC 回收，同 PinWindowController 模式）
    private static var live: [CollageEditorWindowController] = []

    private let session: EditorSession
    private let hostScreen: NSScreen
    /// 内容视图读取（标注手势/绘制用；session 本体保持不可变引用）
    var editorSession: EditorSession { session }
    private var toolbar: ToolbarPanel?
    private let exporter = ExportCoordinator()
    private var isAutoRedacting = false
    /// 显示缩放（窗口内容小于图像 point 尺寸时 < 1；标注坐标 = 本地 / displayScale）
    let displayScale: CGFloat
    let imagePtSize: CGSize

    private var editorView: CollageEditorContentView? {
        window?.contentView as? CollageEditorContentView
    }

    /// 入口：PinMagnetRegistry.assemble 合成后调用
    static func present(composite: CGImage, pxScale: CGFloat) {
        guard let controller = CollageEditorWindowController(composite: composite, pxScale: pxScale) else {
            Log.error(.editor, "collage.editor.fail", ["reason": "init"])
            return
        }
        live.append(controller)
        controller.showWindow()
        Log.event(.editor, "collage.editor.open", [
            "pxW": "\(composite.width)",
            "pxH": "\(composite.height)",
        ])
    }

    private init?(composite: CGImage, pxScale: CGFloat) {
        // 像素 → point：pxScale 由烤图方透传（union 所在屏的 backingScaleFactor，
        // 多屏时与 NSScreen.main 不同——错猜会让标注/马赛克整体错位）
        let screen = DisplayRegistry.screenAtMouse() ?? NSScreen.main ?? NSScreen.screens.first
        let ptSize = CGSize(
            width: CGFloat(composite.width) / pxScale,
            height: CGFloat(composite.height) / pxScale
        )
        guard ptSize.width >= 1, ptSize.height >= 1 else { return nil }
        self.imagePtSize = ptSize
        // 显示尺寸夹取：超过可视区 85% 等比缩小（内容视图绘制/手势按 displayScale 换算）
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let maxW = visible.width * 0.85
        let maxH = visible.height * 0.85
        self.displayScale = min(
            1, maxW / ptSize.width, maxH / ptSize.height
        )

        // 虚拟 selectionGlobal = 图像 point 尺寸（scale = px/pt = pxScale）
        guard let hostScreen = screen else { return nil }
        self.hostScreen = hostScreen
        self.session = EditorSession(
            baseImage: composite,
            scale: pxScale,
            selectionGlobal: CGRect(origin: .zero, size: ptSize),
            screen: hostScreen
        )

        let contentSize = CGSize(
            width: ptSize.width * displayScale,
            height: ptSize.height * displayScale
        )
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: contentSize),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = "Snapcut 拼贴 · 标注"
        // 坑（同 CollageWindowController/ToolbarPanel）：不钉 appearance 浅色系统
        // 下控件解析成浅色，深底画布上不可读
        window.appearance = NSAppearance(named: .darkAqua)
        window.isReleasedWhenClosed = false
        window.backgroundColor = .windowBackgroundColor
        window.collectionBehavior = [.fullScreenAuxiliary]
        window.setFrameOrigin(DisplayRegistry.centerOrigin(for: window.frame.size, on: hostScreen))

        let view = CollageEditorContentView(frame: NSRect(origin: .zero, size: contentSize))
        window.contentView = view
        // self 转移必须在 super.init 之后（Swift 初始化完备性）；controller
        // 回接与 firstResponder 挂到 showWindow 阶段做
        super.init(window: window)
        view.controller = self
        window.delegate = self
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("CollageEditorWindowController 只走 present 创建") }

    private func showWindow() {
        guard let window else { return }
        window.setFrameOrigin(DisplayRegistry.centerOrigin(for: window.frame.size, on: hostScreen))
        window.initialFirstResponder = editorView
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        setupToolbar()
        // ToolbarPanel 创建/orderFront 会偷 key 态（OverlayController.enterEditor 同款
        // 病例）：延后一个 runloop tick 夺回 key + first responder
        DispatchQueue.main.async { [weak self] in
            guard let self, let window = self.window else { return }
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
            if let view = window.contentView {
                _ = window.makeFirstResponder(view)
            }
            self.toolbar?.orderFrontRegardless()
            Log.event(.editor, "collage.editor.focus", ["keyWin": "\(window.isKeyWindow)"])
        }
    }

    /// 工具栏（EditorSession/ToolbarPanel 零改动复用）
    private func setupToolbar() {
        guard let window else { return }
        let toolbar = ToolbarPanel()
        toolbar.updateScreen(window.screen ?? NSScreen.main ?? NSScreen.screens[0])
        toolbar.configure(
            session: session,
            capabilities: .collage,
            onToolChange: { [weak self] in self?.editorView?.needsDisplay = true },
            onAction: { [weak self] action in self?.toolbarAction(action) }
        )
        toolbar.updateBackdropStyle(session.backdropStyle)
        toolbar.aiTargetTooltipProvider = {
            AppCoordinatorShared.coordinator?.aiTargetTooltipText() ?? "发给 AI · ⌘↩（右键切目标）"
        }
        toolbar.onSendToAIContextMenu = { [weak self] anchorView in
            guard let self, let coordinator = AppCoordinatorShared.coordinator else { return }
            coordinator.presentSendToAIMenu(
                anchoredTo: anchorView,
                imagesProvider: { [weak self] in
                    guard let self else { return [] }
                    self.editorView?.flushPendingAnnotationForExport()
                    return [self.session.renderFinalImage()]
                },
                onBeforeDeliver: { [weak self] in
                    guard let self else { return }
                    let image = self.session.renderFinalImage()
                    AppCoordinatorShared.deps?.history.record(image)
                    CaptureSoundPlayer.play()
                    self.closeEditor()
                }
            )
        }
        toolbar.onBackdropStyleChange = { [weak self] newStyle in
            guard let self else { return }
            self.session.backdropStyle = newStyle
            self.editorView?.needsDisplay = true
        }
        // 贴窗顶（合成窗场景；place(below:) 语义不适合标题窗）
        toolbar.place(aboveGlobal: window.frame)
        toolbar.orderFrontRegardless()
        self.toolbar = toolbar
    }

    // MARK: - ToolbarPanel.Action 语义映射

    func toolbarAction(_ action: ToolbarPanel.Action) {
        switch action {
        case .undo:
            session.store.undo()
            refreshAfterStoreChange("annotate.undo")
        case .redo:
            session.store.redo()
            refreshAfterStoreChange("annotate.redo")
        case .toggleVisibility:
            session.toolbarVisible.toggle()
            toolbar?.hideTooltip()
            toolbar?.setVisibleInstant(session.toolbarVisible)
            if session.toolbarVisible {
                repositionToolbar()
            }
            toolbar?.setToolbarHidden(!session.toolbarVisible)
            Log.event(.editor, "editor.toolbar.\(session.toolbarVisible ? "show" : "hide")")
        case .done:
            exportAndClose(mode: .copy)
        case .sendToAI:
            editorView?.flushPendingAnnotationForExport()
            let image = session.renderFinalImage()
            AppCoordinatorShared.deps?.history.record(image)
            CaptureSoundPlayer.play()
            closeEditor()
            AppCoordinatorShared.coordinator?.deliverImagesToAI([image], supplementaryText: nil)
        case .save:
            exportAndClose(mode: .save)
        case .cancel:
            confirmCancel()
        case .ocr:
            runOCR()
        case .translate:
            runOCR(autoTranslate: true)
        case .pin:
            pinComposite()
        case .toggleBackdrop:
            session.backdropStyle.enabled.toggle()
            toolbar?.updateBackdropStyle(session.backdropStyle)
            editorView?.needsDisplay = true
            Log.event(.editor, "backdrop.toggle", [
                "enabled": "\(session.backdropStyle.enabled)",
                "preset": session.backdropStyle.preset.rawValue,
                "host": "collage",
            ])
        case .autoRedact:
            runAutoRedact()
        case .scroll, .record, .recordGIF, .toggleRuler:
            // 滚动截图、录屏与像素测距由截图主编辑器承载
            break
        }
    }

    private func refreshAfterStoreChange(_ evt: String) {
        toolbar?.refreshSelectionState()
        editorView?.needsDisplay = true
        Log.event(.editor, evt, [
            "canUndo": "\(session.store.canUndo)", "canRedo": "\(session.store.canRedo)",
        ])
    }

    /// 标注落库（内容视图手势回调）
    func addAnnotation(_ annotation: AnnotationModel) {
        session.store.add(annotation)
        toolbar?.refreshSelectionState()
        editorView?.needsDisplay = true
    }

    // MARK: - 导出 / 收尾

    private enum ExportMode { case copy, save }

    /// renderFinalImage（底图 + 马赛克像素化 + CGRenderer.composite 矢量标注）
    /// → 既有导出链路（矩阵 PNG：间隙背景色 + 标注已烤入）
    private func exportAndClose(mode: ExportMode) {
        editorView?.flushPendingAnnotationForExport()
        let image = session.renderFinalImage()
        AppCoordinatorShared.deps?.history.record(image)
        switch mode {
        case .copy:
            AppCoordinatorShared.deps?.clipboard.writeImage(image)
            CaptureSoundPlayer.play()
            let settings = AppCoordinatorShared.coordinator?.settings ?? .defaultSettings
            if settings.showCopyNotification {
                CaptureToast.show(image: image)
            }
            Log.event(.editor, "collage.editor.copy", [
                "pxW": "\(image.width)", "pxH": "\(image.height)",
            ])
        case .save:
            exporter.savePanel(image)
        }
        closeEditor()
    }

    /// cancel 弹确认（裁决：合成图已丢弃，回不到组）
    private func confirmCancel() {
        // 文字输入态的 Esc 先取消输入（与 Overlay 编辑器一致）
        if editorView?.cancelTextEditingIfNeeded() == true { return }
        let alert = NSAlert()
        alert.messageText = "放弃这张拼贴？"
        alert.informativeText = "关闭后合成图与标注将丢弃，成员贴图已收编、无法回到拼贴组。"
        alert.addButton(withTitle: "放弃并关闭")
        let continueButton = alert.addButton(withTitle: "继续编辑")
        continueButton.keyEquivalent = "\u{1b}"
        alert.alertStyle = .warning
        let response = alert.runModal()
        if response == .alertFirstButtonReturn {
            Log.event(.editor, "collage.editor.cancel")
            closeEditor()
        }
    }

    /// 合成图（含标注）重新 pin 回桌面（闭环：还能继续参与下一轮磁吸）
    private func pinComposite() {
        editorView?.flushPendingAnnotationForExport()
        let image = session.renderFinalImage()
        AppCoordinatorShared.deps?.history.record(image)
        guard let window, let view = editorView else { return }
        let screenRect = window.convertToScreen(view.convert(view.bounds, to: nil))
        // reviewer 补丁：pin 契约是 rect.size × backingScale == 像素尺寸——
        // 显示可能整体缩小（displayScale<1），按图像 point 尺寸落位才 1:1
        let pinSize = session.currentBackdropLayout(for: imagePtSize)?.canvasSize ?? imagePtSize
        let rect = CGRect(origin: screenRect.origin, size: pinSize)
        AppCoordinatorShared.deps?.pinning.pin(image, atGlobalRect: rect)
        CaptureSoundPlayer.play()
        Log.event(.pin, "collage.editor.pin", [
            "pxW": "\(image.width)", "pxH": "\(image.height)",
        ])
        closeEditor()
    }

    /// 取字 / 离线翻译（复用 Vision 端口 + OCRResultPanel）
    private func runOCR(autoTranslate: Bool = false) {
        editorView?.flushPendingAnnotationForExport()
        let image = session.renderFinalImage()
        AppCoordinatorShared.deps?.history.record(image)
        guard let window, let deps = AppCoordinatorShared.deps else { return }
        Log.event(.ocr, "ocr.start", ["pxW": "\(image.width)", "pxH": "\(image.height)"])
        let rect = window.frame
        let screen = window.screen ?? NSScreen.main ?? NSScreen()
        Task { @MainActor in
            let result = (try? await deps.textRecognizer.recognizeStructured(image))
                ?? StructuredOCRResult(
                    plainText: "",
                    qrCodes: [],
                    markdownTable: nil,
                    tableRowCount: 0,
                    tableColumnCount: 0
                )
            OCRResultPanel.present(
                result: result,
                nearGlobalRect: rect,
                on: screen,
                autoTranslate: autoTranslate
            )
            Log.event(.ocr, "ocr.present", [
                "chars": "\(result.plainText.count)",
                "qrs": "\(result.qrCodes.count)",
                "table": result.markdownTable != nil ? "\(result.tableRowCount)x\(result.tableColumnCount)" : "none",
            ])
        }
    }

    /// 智能一键脱敏（与截图主编辑器同源：本地 Vision 词级定位 → 批量生成 `.mosaic` 标注，一次 ⌘Z 整体撤销）
    private func runAutoRedact() {
        guard !isAutoRedacting else { return }
        guard let recognizer = AppCoordinatorShared.deps?.textRecognizer else { return }
        editorView?.flushPendingAnnotationForExport()

        let config = AppCoordinatorShared.coordinator?.settings.redactionConfig ?? .default
        if !config.hasAnyActiveRule {
            CaptureToast.show(message: "未启用任何自动脱敏规则，请在设置中开启", status: .warn)
            return
        }

        isAutoRedacting = true
        toolbar?.setAutoRedactBusy(true)
        editorView?.showEditorToast("正在本地识别敏感信息…", duration: 0)
        let baseImage = session.baseImage
        let canvasSize = imagePtSize

        Task { @MainActor [weak self] in
            defer {
                self?.isAutoRedacting = false
                self?.toolbar?.setAutoRedactBusy(false)
            }
            let regions: [DetectedSensitiveRegion]
            do {
                regions = try await recognizer.detectSensitiveRegions(baseImage, config: config)
            } catch {
                guard let self else { return }
                self.editorView?.showEditorToast("敏感信息识别失败，请重试", duration: 2.2)
                CaptureToast.show(message: "敏感信息识别失败，请重试", status: .warn)
                Log.error(.editor, "collage.redact.detect.fail", ["error": error.localizedDescription])
                return
            }
            guard let self else { return }

            let existingMosaics: [CGRect] = self.session.store.annotations.compactMap { ann in
                if case .mosaic(let r) = ann.shape { return r }
                return nil
            }

            var newItems: [AnnotationModel] = []
            var flashRects: [CGRect] = []
            var kindCounts: [SensitiveKind: Int] = [:]
            let mosaicStroke = max(3.5, self.session.strokeWidth)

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
                    colorIndex: self.session.colorIndex,
                    strokeWidth: mosaicStroke,
                    text: nil,
                    index: nil,
                    isAutoRedacted: true,
                    redactStyle: self.session.redactStyle
                ))
                self.session.recordAutoRedactMeta(kind: region.kind, matchedText: region.matchedText, rect: rect)
                kindCounts[region.kind, default: 0] += 1
                flashRects.append(rect)
            }

            if !newItems.isEmpty {
                self.session.store.addBatch(newItems)
                self.refreshAfterStoreChange("collage.redact.applied")
                self.editorView?.flashAutoRedactRects(flashRects)
                let breakdown = EditorSession.redactionBreakdownText(from: kindCounts)
                let message = breakdown.isEmpty
                    ? "已脱敏 \(newItems.count) 处"
                    : "已脱敏 \(newItems.count) 处（\(breakdown)）"
                self.editorView?.showEditorToast(message, duration: 2.8)
                CaptureToast.show(message: message, status: .ok)
                Log.event(.editor, "collage.redact.applied", [
                    "added": "\(newItems.count)",
                    "detected": "\(regions.count)",
                ])
            } else if !regions.isEmpty {
                self.editorView?.showEditorToast("敏感信息已全部脱敏")
                CaptureToast.show(message: "敏感信息已全部脱敏", status: .ok)
            } else {
                self.editorView?.showEditorToast("未检测到敏感信息")
                CaptureToast.show(message: "未检测到敏感信息", status: .ok)
            }
        }
    }

    func closeEditor() {
        toolbar?.orderOut(nil)
        toolbar = nil
        session.clearAutoRedactMeta()
        window?.orderOut(nil)
        Self.live.removeAll { $0 === self }
        Log.event(.editor, "collage.editor.close")
    }

    // MARK: - NSWindowDelegate

    func windowDidMove(_ notification: Notification) {
        repositionToolbar()
    }

    func windowDidResize(_ notification: Notification) {
        repositionToolbar()
    }

    func windowWillClose(_ notification: Notification) {
        closeEditor()
    }

    private func repositionToolbar() {
        guard let window, let toolbar else { return }
        toolbar.updateScreen(window.screen ?? NSScreen.main ?? NSScreen.screens[0])
        toolbar.reposition(aboveGlobal: window.frame)
    }

    // MARK: - EditorKeyRouter 动作集（内容视图 keyDown 用）

    var keyActions: EditorKeyRouter.Actions {
        EditorKeyRouter.Actions(
            undo: { [weak self] in self?.toolbarAction(.undo) },
            redo: { [weak self] in self?.toolbarAction(.redo) },
            toggleVisibility: { [weak self] in self?.toolbarAction(.toggleVisibility) },
            ocr: { [weak self] in self?.toolbarAction(.ocr) },
            translate: { [weak self] in self?.toolbarAction(.translate) },
            pin: { [weak self] in self?.toolbarAction(.pin) },
            save: { [weak self] in self?.toolbarAction(.save) },
            done: { [weak self] in self?.toolbarAction(.done) },
            cancel: { [weak self] in self?.toolbarAction(.cancel) },
            sendToAI: { [weak self] in self?.toolbarAction(.sendToAI) },
            selectTool: { [weak self] tool in
                guard let self else { return }
                self.session.currentTool = tool
                self.toolbar?.refreshSelectionState()
                self.editorView?.needsDisplay = true
            }
        )
    }
}

// MARK: - 内容视图：合成图绘制 + 标注手势 + 键盘

@MainActor
final class CollageEditorContentView: NSView {
    weak var controller: CollageEditorWindowController?

    /// 拖拽中的标注预览（未确认，不入 store）
    private var pendingAnnotation: AnnotationModel?
    private var pendingStartPoint: CGPoint?
    /// 文字输入框（text 工具）
    private var textField: NSTextField?
    private var textFieldAnchor: CGPoint?
    /// 自动脱敏瞬时闪框与顶部提示胶囊（仅屏幕可见，绝不入导出图）
    private var flashedAutoRedactRects: [CGRect] = []
    private var autoRedactFlashWork: DispatchWorkItem?
    private var editorToastText: String?
    private var editorToastWork: DispatchWorkItem?

    func flashAutoRedactRects(_ rects: [CGRect]) {
        autoRedactFlashWork?.cancel()
        flashedAutoRedactRects = rects
        needsDisplay = true
        let work = DispatchWorkItem { [weak self] in
            self?.flashedAutoRedactRects = []
            self?.autoRedactFlashWork = nil
            self?.needsDisplay = true
        }
        autoRedactFlashWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.55, execute: work)
    }

    func showEditorToast(_ text: String, duration: TimeInterval = 1.8) {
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

    override var isFlipped: Bool { true }  // 统一 Y 向下（与标注几何一致）
    override var acceptsFirstResponder: Bool { true }

    private var session: EditorSession? { controller?.editorSession }
    /// 标注坐标系 = 图像 point 坐标；显示可能整体缩小（displayScale < 1）
    private var displayScale: CGFloat { controller?.displayScale ?? 1 }

    // MARK: - 坐标换算

    private struct PreviewTransform {
        let layout: BackdropLayout?
        let scale: CGFloat
        let backdropRect: CGRect
        let cardRect: CGRect
        let imageRect: CGRect
    }

    private func currentPreviewTransform() -> PreviewTransform {
        let ptSize = controller?.imagePtSize ?? bounds.size
        guard let layout = session?.currentBackdropLayout(for: ptSize),
              layout.canvasSize.width > 0,
              layout.canvasSize.height > 0 else {
            return PreviewTransform(
                layout: nil,
                scale: displayScale,
                backdropRect: bounds,
                cardRect: bounds,
                imageRect: CGRect(x: 0, y: 0, width: ptSize.width * displayScale, height: ptSize.height * displayScale)
            )
        }
        let fitScale = min(bounds.width / layout.canvasSize.width, bounds.height / layout.canvasSize.height)
        let canvasW = layout.canvasSize.width * fitScale
        let canvasH = layout.canvasSize.height * fitScale
        let originX = (bounds.width - canvasW) * 0.5
        let originY = (bounds.height - canvasH) * 0.5
        func scaled(_ r: CGRect) -> CGRect {
            CGRect(
                x: originX + r.minX * fitScale,
                y: originY + r.minY * fitScale,
                width: r.width * fitScale,
                height: r.height * fitScale
            )
        }
        return PreviewTransform(
            layout: layout,
            scale: fitScale,
            backdropRect: CGRect(x: originX, y: originY, width: canvasW, height: canvasH),
            cardRect: scaled(layout.cardRect),
            imageRect: scaled(layout.imageRect)
        )
    }

    /// 视图本地（Y-down，显示 points）→ 标注几何（图像本地 Y-down point）
    private func localToAnnotation(_ p: CGPoint) -> CGPoint {
        let t = currentPreviewTransform()
        return CGPoint(
            x: (p.x - t.imageRect.minX) / t.scale,
            y: (p.y - t.imageRect.minY) / t.scale
        )
    }

    private func annotationToLocal(_ p: CGPoint) -> CGPoint {
        let t = currentPreviewTransform()
        return CGPoint(
            x: t.imageRect.minX + p.x * t.scale,
            y: t.imageRect.minY + p.y * t.scale
        )
    }

    private func annotationRect(_ r: CGRect) -> CGRect {
        let t = currentPreviewTransform()
        return CGRect(
            x: (r.minX - t.imageRect.minX) / t.scale,
            y: (r.minY - t.imageRect.minY) / t.scale,
            width: r.width / t.scale,
            height: r.height / t.scale
        )
    }

    /// 两点 → 矩形（起点锚定，非增量 union；OverlayView 病例同款）
    private func rectFromPoints(_ start: CGPoint, _ point: CGPoint) -> CGRect {
        CGRect(
            x: min(start.x, point.x), y: min(start.y, point.y),
            width: abs(point.x - start.x), height: abs(point.y - start.y)
        )
    }

    // MARK: - 手势（OverlayView 编辑态子集：无选区调整/放大镜/滚动）

    override func mouseDown(with event: NSEvent) {
        window?.makeKeyAndOrderFront(nil)
        window?.makeFirstResponder(self)
        guard let session else { return }
        let point = convert(event.locationInWindow, from: nil)
        let a = localToAnnotation(point)
        switch session.currentTool {
        case .none:
            break   // 拼贴编辑器的画布即整窗（无选区移动语义），none 空操作
        case .text:
            beginTextEditing(at: a)
        case .sequence:
            controller?.addAnnotation(AnnotationModel(
                shape: .sequence(anchor: a),
                colorIndex: session.colorIndex,
                strokeWidth: session.strokeWidth,
                index: session.store.nextSequenceNumber()
            ))
        case .arrow, .highlight:
            pendingStartPoint = a
            pendingAnnotation = AnnotationModel(
                shape: session.currentTool == .arrow
                    ? .arrow(from: a, to: a)
                    : .highlight(from: a, to: a),
                colorIndex: session.colorIndex, strokeWidth: session.strokeWidth,
                text: nil, index: nil
            )
            needsDisplay = true
        case .rect, .mosaic, .spotlight:
            pendingStartPoint = a
            let initialShape: AnnotationModel.Shape
            switch session.currentTool {
            case .mosaic:
                initialShape = .mosaic(annotationRect(CGRect(origin: point, size: .zero)))
            case .spotlight:
                initialShape = .spotlight(annotationRect(CGRect(origin: point, size: .zero)))
            default:
                initialShape = .rect(annotationRect(CGRect(origin: point, size: .zero)))
            }
            pendingAnnotation = AnnotationModel(
                shape: initialShape,
                colorIndex: session.colorIndex, strokeWidth: session.strokeWidth,
                text: nil, index: nil,
                redactStyle: session.redactStyle,
                spotlightCornerStyle: session.spotlightCornerStyle,
                spotlightDimOpacity: session.spotlightDimOpacity
            )
            needsDisplay = true
        case .ellipse:
            // 圆心圈选（与截图编辑器同款语义）
            pendingStartPoint = a
            pendingAnnotation = AnnotationModel(
                shape: .ellipse(center: a, radiusX: 0, radiusY: 0),
                colorIndex: session.colorIndex, strokeWidth: session.strokeWidth, text: nil, index: nil
            )
            needsDisplay = true
        }
    }

    override func mouseDragged(with event: NSEvent) {
        guard var pending = pendingAnnotation, let start = pendingStartPoint else { return }
        let a = localToAnnotation(convert(event.locationInWindow, from: nil))
        switch pending.shape {
        case .arrow(_, _):
            pending.shape = .arrow(from: start, to: a)
        case .highlight(let from, _):
            pending.shape = .highlight(from: from, to: a)
        case .rect:
            pending.shape = .rect(rectFromPoints(start, a))
        case .mosaic:
            pending.shape = .mosaic(rectFromPoints(start, a))
        case .spotlight:
            pending.shape = .spotlight(rectFromPoints(start, a))
        case .ellipse(let center, _, _):
            pending.shape = .ellipse(
                center: center, radiusX: a.x - center.x, radiusY: a.y - center.y)
        default:
            break
        }
        pendingAnnotation = pending
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        _ = finalizePendingAnnotation(at: convert(event.locationInWindow, from: nil))
    }

    /// 定稿 pending（mouseUp 正常路径 + 导出 flush 共用；同 OverlayWindow 收口）
    @discardableResult
    private func finalizePendingAnnotation(at point: CGPoint) -> Bool {
        guard let pending = pendingAnnotation else { return false }
        let a = localToAnnotation(point)
        var final = pending
        switch pending.shape {
        case .arrow(let from, _):
            let start = pendingStartPoint ?? from
            guard hypot(a.x - start.x, a.y - start.y) >= 4 else { cancelPending(); return false }
            final.shape = .arrow(from: start, to: a)
        case .highlight(let from, _):
            let start = pendingStartPoint ?? from
            guard hypot(a.x - start.x, a.y - start.y) >= 4 else { cancelPending(); return false }
            final.shape = .highlight(from: start, to: a)
        case .rect:
            let rect = rectFromPoints(pendingStartPoint ?? a, a)
            guard rect.width >= 3, rect.height >= 3 else { cancelPending(); return false }
            final.shape = .rect(rect)
        case .mosaic:
            let rect = rectFromPoints(pendingStartPoint ?? a, a)
            guard rect.width >= 3, rect.height >= 3 else { cancelPending(); return false }
            final.shape = .mosaic(rect)
        case .spotlight:
            let rect = rectFromPoints(pendingStartPoint ?? a, a)
            guard rect.width >= 3, rect.height >= 3 else { cancelPending(); return false }
            final.shape = .spotlight(rect)
        case .ellipse(let center, let rx, let ry):
            guard abs(rx) >= 2, abs(ry) >= 2 else { cancelPending(); return false }
            final.shape = .ellipse(center: center, radiusX: rx, radiusY: ry)
        default:
            return false
        }
        Log.event(.editor, "editor.shape.commit", [
            "shape": "\(final.shape)", "color": "\(final.color)",
        ])
        controller?.addAnnotation(final)
        cancelPending()
        return true
    }

    /// 导出前统一 flush（mouseUp/keyDown 竞态兜底）。
    /// pending.shape 已随 drag 更新（= 用户所见），直接提交，不用光标位重算
    /// （光标位是 mouseMoved 旧值，会误判「零位移」而 drop——同 Overlay 病例）。
    func flushPendingAnnotationForExport() {
        commitTextFieldIfNeeded()
        guard let pending = pendingAnnotation else { return }
        var final = pending
        switch pending.shape {
        case .arrow(let from, let to):
            guard hypot(to.x - from.x, to.y - from.y) >= 4 else {
                Log.event(.editor, "editor.shape.flush.drop", [:])
                cancelPending(); return
            }
            final.shape = .arrow(from: from, to: to)
        case .highlight(let from, let to):
            guard hypot(to.x - from.x, to.y - from.y) >= 4 else {
                Log.event(.editor, "editor.shape.flush.drop", [:])
                cancelPending(); return
            }
            final.shape = .highlight(from: from, to: to)
        case .rect(let r), .mosaic(let r), .spotlight(let r):
            guard r.width >= 3, r.height >= 3 else {
                Log.event(.editor, "editor.shape.flush.drop", [:])
                cancelPending(); return
            }
        case .ellipse(let center, let rx, let ry):
            guard abs(rx) >= 2, abs(ry) >= 2 else {
                Log.event(.editor, "editor.shape.flush.drop", [:])
                cancelPending(); return
            }
            final.shape = .ellipse(center: center, radiusX: rx, radiusY: ry)
        default:
            return
        }
        Log.event(.editor, "editor.shape.commit", [
            "shape": "\(final.shape)", "color": "\(final.color)", "via": "flush",
        ])
        controller?.addAnnotation(final)
        cancelPending()
    }

    private func cancelPending() {
        pendingAnnotation = nil
        pendingStartPoint = nil
        needsDisplay = true
    }

    // MARK: - 文字输入（简化版：无玻璃字号条，4 档字号跟 session.textFontSize）

    private func beginTextEditing(at annotationPoint: CGPoint) {
        commitTextFieldIfNeeded()
        let pointSize = CGFloat(session?.textFontSize ?? 14)
        let local = annotationToLocal(annotationPoint)
        let field = NSTextField(frame: NSRect(
            x: local.x, y: max(2, local.y - 16),
            width: max(160, bounds.width - local.x - 8),
            height: 30
        ))
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = .systemFont(ofSize: pointSize, weight: .medium)
        if let colorIndex = session?.colorIndex,
           AnnotationModel.palette.indices.contains(colorIndex) {
            field.textColor = NSColor(cgColor: AnnotationModel.palette[colorIndex].cgColor) ?? .white
        } else {
            field.textColor = .white
        }
        field.placeholderString = "输入文字，Enter 确认"
        field.target = self
        field.action = #selector(textFieldCommit(_:))
        field.delegate = self
        addSubview(field)
        window?.makeFirstResponder(field)
        textField = field
        textFieldAnchor = annotationPoint
    }

    @objc private func textFieldCommit(_ sender: NSTextField?) {
        commitTextFieldIfNeeded()
    }

    private func commitTextFieldIfNeeded() {
        guard let field = textField, let anchor = textFieldAnchor, let session else { return }
        let text = (window?.fieldEditor(false, for: field) as? NSTextView)?.string ?? field.stringValue
        textField = nil
        textFieldAnchor = nil
        field.delegate = nil
        field.target = nil
        window?.endEditing(for: field)
        field.removeFromSuperview()
        window?.makeFirstResponder(self)
        guard !text.isEmpty else { return }
        controller?.addAnnotation(AnnotationModel(
            shape: .text(anchor: anchor),
            colorIndex: session.colorIndex,
            strokeWidth: session.strokeWidth,
            text: text,
            index: nil,
            fontSize: CGFloat(session.textFontSize)
        ))
    }

    /// Esc 取消文字输入；返回是否发生了取消（调用方决定是否继续走 cancel 语义）
    func cancelTextEditingIfNeeded() -> Bool {
        guard textField != nil else { return false }
        textField?.removeFromSuperview()
        textField = nil
        textFieldAnchor = nil
        window?.makeFirstResponder(self)
        return true
    }

    // MARK: - 键盘（共享 EditorKeyRouter + 本宿主内置键序）

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let mods = event.modifierFlags.intersection([.command, .option, .control, .shift])
        let isW = Int(event.keyCode) == kVK_ANSI_W
            || event.charactersIgnoringModifiers?.lowercased() == "w"
        if mods == .command, isW {
            controller?.toolbarAction(.cancel)
            return true
        }
        // 正在打字时把 ⌘A/⌘C/⌘V/⌘Z 留给文字输入框自己处理
        if textField != nil { return super.performKeyEquivalent(with: event) }
        guard event.modifierFlags.contains(.command) else {
            return super.performKeyEquivalent(with: event)
        }
        if let actionKey = EditorKeyRouter.matchHotkey(event, ignoringScroll: true) {
            EditorKeyRouter.perform(
                actionKey,
                actions: controller?.keyActions ?? EditorKeyRouter.Actions()
            )
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    override func keyDown(with event: NSEvent) {
        // 编辑器自定义热键（⌘Z/H/O/P…）：共享分发逻辑（OverlayWindow 同源）。
        // 滚动截图是截图编辑器专属语义：这里忽略 scroll 键，S 仍当普通键。
        if textField == nil, let actionKey = EditorKeyRouter.matchHotkey(event, ignoringScroll: true) {
            EditorKeyRouter.perform(actionKey, actions: controller?.keyActions
                ?? EditorKeyRouter.Actions())
            return
        }
        switch Int(event.keyCode) {
        case kVK_Escape:
            controller?.toolbarAction(.cancel)
        case kVK_Return, kVK_ANSI_KeypadEnter:
            if textField != nil { commitTextFieldIfNeeded(); return }
            controller?.toolbarAction(.done)
        default:
            if textField == nil,
               Int(event.keyCode) == kVK_ANSI_M,
               event.modifierFlags.contains(.shift),
               !event.modifierFlags.contains(.command) {
                controller?.toolbarAction(.autoRedact)
                return
            }
            if textField == nil,
               Int(event.keyCode) == kVK_ANSI_B,
               event.modifierFlags.intersection([.command, .option, .control]).isEmpty {
                controller?.toolbarAction(.toggleBackdrop)
                return
            }
            if textField == nil, let tool = EditorKeyRouter.tool(for: Int(event.keyCode)) {
                controller?.keyActions.selectTool(tool)
                return
            }
            super.keyDown(with: event)
        }
    }

    // MARK: - 绘制（编辑器所见 = 导出所得；翻转处理同 OverlayView.drawEditor）

    override func draw(_ dirtyRect: NSRect) {
        guard let session, let ctx = NSGraphicsContext.current?.cgContext else { return }
        let ptSize = controller?.imagePtSize ?? bounds.size
        let preview = currentPreviewTransform()

        let annotations = session.store.annotations + (pendingAnnotation.map { [$0] } ?? [])

        // 1. 脱敏预览：已提交 + 拖拽中的 mosaic 都走与导出 composite 完全
        //    相同的算法（CGRenderer.applyRedactions，像素化 / 高斯模糊 →「编辑器所见 = 导出所得」）
        let hasMosaic = annotations.contains { annotation in
            if case .mosaic = annotation.shape { return true }
            return false
        }
        let baseForDraw = hasMosaic
            ? CGRenderer.renderMosaicPreview(
                base: session.baseImage, annotations: annotations, scale: session.scale
            )
            : session.baseImage

        if let layout = preview.layout {
            ctx.setFillColor(NSColor.black.withAlphaComponent(0.24).cgColor)
            ctx.fill(bounds)

            CGRenderer.drawBackdropBackground(
                style: session.backdropStyle,
                in: preview.backdropRect,
                context: ctx,
                contextIsYDown: true
            )
            let cardRadius = layout.cornerRadius * preview.scale
            let cushion = layout.balanceInset > 0 ? session.backdropEdgeColor() : nil
            CGRenderer.drawBackdropCardChrome(
                cardRect: preview.cardRect,
                cornerRadius: cardRadius,
                isDarkBackdrop: session.backdropStyle.preset.isDark,
                cushionColor: cushion,
                context: ctx,
                contextIsYDown: true
            )

            let cardPath = CGPath(
                roundedRect: preview.cardRect,
                cornerWidth: cardRadius,
                cornerHeight: cardRadius,
                transform: nil
            )
            ctx.saveGState()
            ctx.addPath(cardPath)
            ctx.clip()

            ctx.saveGState()
            ctx.translateBy(x: preview.imageRect.minX, y: preview.imageRect.maxY)
            ctx.scaleBy(x: 1, y: -1)
            ctx.translateBy(x: -preview.imageRect.minX, y: -preview.imageRect.minY)
            ctx.interpolationQuality = .high
            ctx.draw(baseForDraw, in: preview.imageRect)
            ctx.restoreGState()

            ctx.saveGState()
            ctx.clip(to: preview.imageRect)
            ctx.translateBy(x: preview.imageRect.minX, y: preview.imageRect.minY)
            ctx.scaleBy(x: preview.scale, y: preview.scale)
            CGRenderer.render(
                annotations: annotations, in: ptSize, context: ctx, contextIsYDown: true, scale: session.scale
            )
            drawAutoRedactFeedback(in: ctx, origin: .zero, scale: 1)
            ctx.restoreGState()

            ctx.restoreGState()

            CGRenderer.drawBackdropCardHairline(
                cardRect: preview.cardRect,
                cornerRadius: cardRadius,
                isDarkBackdrop: session.backdropStyle.preset.isDark,
                lineWidth: 0.5,
                context: ctx
            )
            drawEditorToastIfNeeded(in: ctx)
            return
        }

        ctx.saveGState()
        ctx.scaleBy(x: displayScale, y: displayScale)

        // 2. 底图：像素精确 1:1（Y-down 上下文需镜像一次再 draw）
        ctx.saveGState()
        ctx.translateBy(x: 0, y: ptSize.height)
        ctx.scaleBy(x: 1, y: -1)
        ctx.interpolationQuality = .none
        ctx.draw(baseForDraw, in: CGRect(origin: .zero, size: ptSize))
        ctx.restoreGState()

        // 3. 标注层（同一渲染器 = 导出所见；原生 Y-down CTM，几何原点即视图原点）
        CGRenderer.render(
            annotations: annotations, in: ptSize, context: ctx, contextIsYDown: true, scale: session.scale
        )
        drawAutoRedactFeedback(in: ctx, origin: .zero, scale: 1)
        ctx.restoreGState()
        drawEditorToastIfNeeded(in: ctx)
    }

    private func drawAutoRedactFeedback(in ctx: CGContext, origin: CGPoint, scale: CGFloat) {
        guard !flashedAutoRedactRects.isEmpty else { return }
        ctx.saveGState()
        ctx.setStrokeColor(DesignTokens.accent.withAlphaComponent(0.85).cgColor)
        ctx.setFillColor(DesignTokens.accent.withAlphaComponent(0.10).cgColor)
        ctx.setLineWidth(1.5 / max(0.01, scale))
        for r in flashedAutoRedactRects {
            let scaled = CGRect(
                x: origin.x + r.minX * scale,
                y: origin.y + r.minY * scale,
                width: r.width * scale,
                height: r.height * scale
            )
            let p = CGPath(roundedRect: scaled, cornerWidth: 3, cornerHeight: 3, transform: nil)
            ctx.addPath(p)
            ctx.fillPath()
            ctx.addPath(p)
            ctx.strokePath()
        }
        ctx.restoreGState()
    }

    private func drawEditorToastIfNeeded(in ctx: CGContext) {
        guard let text = editorToastText else { return }
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 11.5, weight: .medium),
            .foregroundColor: NSColor.white.withAlphaComponent(0.95),
        ]
        let textSize = (text as NSString).size(withAttributes: attrs)
        let padH: CGFloat = 11
        let size = CGSize(width: ceil(textSize.width + padH * 2), height: 24)
        let x = min(max(bounds.midX - size.width / 2, 10), bounds.width - size.width - 10)
        let y: CGFloat = 12
        let pillRect = CGRect(x: x.rounded(), y: y.rounded(), width: size.width, height: size.height)
        let path = CGPath(roundedRect: pillRect, cornerWidth: size.height / 2, cornerHeight: size.height / 2, transform: nil)
        ctx.saveGState()
        ctx.setShadow(offset: CGSize(width: 0, height: 2), blur: 10, color: NSColor.black.withAlphaComponent(0.28).cgColor)
        ctx.setFillColor(NSColor(srgbRed: 24/255.0, green: 24/255.0, blue: 28/255.0, alpha: 0.84).cgColor)
        ctx.addPath(path)
        ctx.fillPath()
        ctx.restoreGState()
        ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.18).cgColor)
        ctx.setLineWidth(0.5)
        ctx.addPath(path)
        ctx.strokePath()
        (text as NSString).draw(
            at: CGPoint(x: pillRect.minX + padH, y: pillRect.minY + (size.height - textSize.height) / 2),
            withAttributes: attrs
        )
    }
}

// MARK: - 文字输入委托（Enter 落库 / Esc 取消）

extension CollageEditorContentView: NSTextFieldDelegate {
    nonisolated func control(_: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        MainActor.assumeIsolated {
            switch commandSelector {
            case #selector(NSResponder.insertNewline(_:)):
                commitTextFieldIfNeeded()
                return true
            case #selector(NSResponder.cancelOperation(_:)):
                _ = cancelTextEditingIfNeeded()
                return true
            default:
                return false
            }
        }
    }
}
