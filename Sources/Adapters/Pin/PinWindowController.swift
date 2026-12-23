import AppKit
import Carbon.HIToolbox
import CoreGraphics

/// 贴图（Pin）控制器：每张贴图一个实例，静态数组持有防提前释放，关闭时移除。
/// 入口：PinWindowController.pin(_:atGlobalRect:on:)，多张贴图互不影响（各自 scale/alpha/窗口）。
///
/// 拖动与拼贴模型（用户裁定 2026-11-20）：
/// - 直接拖单卡 = 1:1 丝滑自由移动（零中途阻力/死区）；若单卡原属某拼贴组，拖远（>44pt）松手自动自然脱离，拖在附近松手保持同组微调；
/// - 靠近其他贴图进入吸附区 = 仅展示视觉预览（鬼影落位框 + 软对齐参考线），松手后顺滑滑入贴合位成组；
/// - 拖顶部悬浮栏 / 磨砂玻璃托盘 / ⌘+拖 = 整组刚体移动。
@MainActor
final class PinWindowController {
    // MARK: - 常量

    static let minScale: CGFloat = 0.1   // 10%
    static let maxScale: CGFloat = 5.0   // 500%
    static let minAlpha: CGFloat = 0.2   // 20%
    static let maxAlpha: CGFloat = 1.0   // 100%
    static let zoomSensitivity: CGFloat = 0.1
    static let alphaSensitivity: CGFloat = 0.05
    static let hudFadeDelay: Duration = .seconds(1)
    static let hudFadeDuration: TimeInterval = 0.25

    private static let logCategory: LogCategory = .pin

    // MARK: - 存活贴图注册

    private static var live: [PinWindowController] = []
    static var livePins: [PinWindowController] { live }
    private(set) static var areAllPinsHidden = false
    static var hasLivePins: Bool { !live.isEmpty }
    private static weak var lastExternalApp: NSRunningApplication?

    static func recordExternalFrontmostApp(_ app: NSRunningApplication?) {
        guard let app, !app.isTerminated,
              app.processIdentifier != NSRunningApplication.current.processIdentifier else {
            return
        }
        lastExternalApp = app
    }

    // MARK: - 状态

    /// 当前贴图位图。原地标注完成后整体替换为「原底图 + 标注」合成图（对外仍只读）。
    private(set) var image: CGImage
    /// 100% 时的全局 frame（points，AppKit 全局坐标 Y-up，严格保持原图宽高比）
    private var baseRect: CGRect
    /// 原生 1:1 像素清晰度对应的 scale（普通截图 ≈ 1.0；长图初始缩放到屏高时 > 1.0）
    private let nativeScaleFactor: CGFloat
    /// 动态最大缩放倍数：超长滚动图可平滑放大到原生清晰度，同时不越过 WindowServer 安全位图上限
    private let effectiveMaxScale: CGFloat
    private let window: PinWindow
    let contentView: PinContentView
    private(set) var scale: CGFloat = 1
    /// 当前透明度（0.20…1.00）。对外只读，右键菜单据此打勾
    private(set) var alpha: CGFloat = 1
    private var hudHideTask: Task<Void, Never>?

    /// 是否处于某个拼贴组内（视觉归属由底层统一磨砂玻璃托盘承担，本窗尺寸零跳变）
    private(set) var inGroup = false

    // MARK: - 实况文本（Live Text）状态

    /// 后台静默分析任务（关闭时取消）
    private var liveTextTask: Task<Void, Never>?
    /// 后台结构化 OCR 识别任务（关闭 / 进入编辑 / 重触发时取消）
    private var structuredOCRTask: Task<Void, Never>?
    /// 分析结果（nil = 未完成 / 不支持 / 失败）
    private var liveTextAnalysis: PinLiveTextResult?
    /// 是否处于划词态
    private(set) var isLiveTextActive = false
    /// 分析是否已跑完（无论成否）：避免「分析完了但没结果」时按 T 无休止重跑
    private var liveTextAnalysisFinished = false
    /// 用户在分析完成前就点了「实况文本划词」：分析结束自动立即开启
    private var pendingLiveTextActivation = false

    var windowFrame: CGRect { window.frame }

    // MARK: - 原地无损标注（v0.6：直接在贴图上二次编辑）

    /// 首次标注时存下的原始底图：之后的「标注 / 编辑贴图」都从「底图 + 已有标注层」重开，
    /// 所以上一轮画上去的箭头/矩形/文字还能继续移动、删除、改样式（无损且可逆）。
    private(set) var editableBaseImage: CGImage?
    /// 上一轮编辑器导出的标注层（矢量模型，可再次编辑）
    private(set) var editableAnnotations: [AnnotationModel]?
    /// 标注画布尺寸（编辑器恢复标注时的坐标系基准）
    private(set) var editableCanvasSize: CGSize?
    /// 是否因为进了编辑器而临时下屏（拼贴组关系、缩放、透明度全程不动）
    private(set) var isHiddenForEditing = false

    /// 编辑器落位参考：当前所在屏 / 当前全局 frame
    var currentScreen: NSScreen? { DisplayRegistry.screen(forGlobalRect: window.frame, preferring: window.screen) }
    var currentFrameGlobal: CGRect { window.frame }

    /// 进入原地标注（右上角铅笔钮 / E 键 / 右键「标注 / 编辑贴图」共用的唯一入口）
    func requestInPlaceEdit() {
        guard drag == nil else { return }
        guard let coordinator = AppCoordinatorShared.coordinator else {
            showHUD("暂时无法进入标注")
            Log.error(Self.logCategory, "pin.edit.noCoordinator", [:])
            return
        }
        coordinator.editPin(self)
    }

    /// 进入/退出原地标注：只把这一张贴图窗临时下屏——
    /// 不从 `live` 移除、不拆拼贴组、不改缩放与透明度，退出时原样回来。
    func setHiddenForEditing(_ hidden: Bool) {
        guard isHiddenForEditing != hidden else { return }
        isHiddenForEditing = hidden
        if hidden {
            hudHideTask?.cancel()
            hudHideTask = nil
            structuredOCRTask?.cancel()
            structuredOCRTask = nil
            window.orderOut(nil)
        } else {
            window.alphaValue = alpha
            // Boss Key 收起全部贴图时不要抢回前台（用户的隐藏意图优先）
            if !Self.areAllPinsHidden {
                window.orderFrontRegardless()
            }
        }
        Log.event(Self.logCategory, "pin.edit.hidden", ["hidden": "\(hidden)"])
    }

    /// 编辑器返回新图：贴图原位换图（底图 + 标注），并把标注快照存起来供下一轮无损编辑。
    /// - Parameters:
    ///   - snapshot: 编辑器导出快照（底图 / 矢量标注 / 画布尺寸）；nil 时保留旧的可编辑层
    ///   - hudText: 贴图上的完成提示（复制 / 保存语义不同）
    func applyEditedImage(
        _ newImage: CGImage,
        snapshot: EditableExportSnapshot?,
        hudText: String = "已标注并复制"
    ) {
        image = newImage
        if let snapshot {
            editableBaseImage = snapshot.baseImage
            editableAnnotations = snapshot.annotations
            editableCanvasSize = snapshot.canvasSize
        }
        normalizeFrameIfAspectChanged(for: newImage)
        contentView.needsDisplay = true
        // 图上内容已变：先退出划词态，再重跑后台分析（可划词文字随标注一起刷新）
        if isLiveTextActive { setLiveTextActive(false) }
        liveTextAnalysis = nil
        liveTextAnalysisFinished = false
        contentView.setLiveTextAvailable(false)
        startLiveTextAnalysis()
        showHUD(hudText)
        Log.event(Self.logCategory, "pin.edit.apply", [
            "pxW": "\(newImage.width)",
            "pxH": "\(newImage.height)",
            "shapes": "\(snapshot?.annotations.count ?? 0)",
        ])
    }

    /// 编辑器按可视区适配重排过画布时，导出图宽高比可能与贴图窗体不完全一致：
    /// 按当前显示面积重排窗体（中心不动），避免图像被拉伸变形。
    private func normalizeFrameIfAspectChanged(for newImage: CGImage) {
        let frame = window.frame
        guard frame.width > 0, frame.height > 0 else { return }
        let newAspect = CGFloat(newImage.width) / CGFloat(max(1, newImage.height))
        let currentAspect = frame.width / frame.height
        guard abs(newAspect - currentAspect) > 0.01 else { return }
        let area = frame.width * frame.height
        let width = (area * newAspect).squareRoot().rounded()
        let height = (width / newAspect).rounded()
        let newFrame = CGRect(
            x: (frame.midX - width / 2).rounded(),
            y: (frame.midY - height / 2).rounded(),
            width: width,
            height: height
        )
        window.setFrame(newFrame, display: true)
        let s = max(scale, 0.0001)
        baseRect = CGRect(
            x: newFrame.minX,
            y: newFrame.minY,
            width: width / s,
            height: height / s
        )
        PinMagnetRegistry.shared.notifyLayoutChanged(self)
    }

    // MARK: - 手动拖动状态

    private struct DragState {
        /// 光标相对窗口左上角（视觉）的偏移；拖动中保持不变
        var grabOffset: CGPoint
        var originalFrame: CGRect
        var groupDrag: Bool
        /// ⌥ 强拆快捷修饰键（兼容老习惯；不按 ⌥ 拖远也会自动脱离）
        var forceDetach: Bool
        var pendingForceDetach: Bool = false
        /// 当前松手吸附预览（拖动中仅画视觉预览，不劫持卡片位置；mouseUp 滑入提交）
        var snapOutcome: MagnetSnapOutcome?
        var snapPartner: PinWindowController?
        /// ⌘ 组拖的成员起始 frame
        var members: [(pin: PinWindowController, startFrame: CGRect)]
        /// 单卡直拖出组预览标志（避免频繁重复刷新 alpha）
        var detachingPreview: Bool = false
    }

    private var drag: DragState?

    // MARK: - 入口

    /// 把一张图贴到屏幕上。
    ///
    /// - Parameters:
    ///   - initialLiveTextAnalysis: 已经算好的实况文本结果（如外部剪贴板图片感知已经分析过）——
    ///     传入就直接用，不再重复跑一次几分钟内的后台 OCR。
    ///   - activateLiveTextImmediately: 贴出来就进划词态（用户复制的本来就是文字图，意图明确）。
    @discardableResult
    static func pin(
        _ image: CGImage,
        atGlobalRect rect: CGRect,
        on screen: NSScreen,
        initialLiveTextAnalysis: PinLiveTextResult? = nil,
        activateLiveTextImmediately: Bool = false
    ) -> PinWindowController {
        if areAllPinsHidden {
            _ = toggleAllVisibility()
        }
        let controller = PinWindowController(image: image, atGlobalRect: rect, on: screen)
        live.append(controller)
        // 分析结果先装：showWindow 内部据此跳过重复的后台分析
        controller.applyInitialLiveTextAnalysis(initialLiveTextAnalysis)
        controller.showWindow()
        PinMagnetRegistry.shared.register(controller)
        if activateLiveTextImmediately {
            controller.setLiveTextActive(true)
        }
        let actualFrame = controller.window.frame
        let actualScreen = controller.window.screen
            ?? DisplayRegistry.screen(forGlobalRect: actualFrame, preferring: screen)
            ?? screen
        let screenScale = actualScreen.backingScaleFactor
        let displayIdStr = DisplayRegistry.displayID(of: actualScreen).map { "\($0)" } ?? "unknown"
        Log.event(logCategory, "pin.create", [
            "w": "\(Int(rect.width))",
            "h": "\(Int(rect.height))",
            "pxW": "\(Int(rect.width * screenScale))",
            "pxH": "\(Int(rect.height * screenScale))",
            "origin": "\(Int(actualFrame.origin.x)),\(Int(actualFrame.origin.y))",
            "displayId": displayIdStr,
            "count": "\(live.count)",
            "liveTextReady": "\(controller.liveTextAnalysisFinished)",
            "liveTextActive": "\(controller.isLiveTextActive)",
        ])
        return controller
    }

    /// 全局一键隐藏/唤回所有贴图及拼贴组托盘/顶栏（Boss Key），完整保留位置、缩放、透明度与分组状态。
    @discardableResult
    static func toggleAllVisibility() -> Bool {
        guard !live.isEmpty else {
            areAllPinsHidden = false
            return false
        }
        if !areAllPinsHidden {
            areAllPinsHidden = true
            SnapGlideAnimator.shared.cancel()
            SnapPreviewOverlay.shared.hide(immediate: true)
            PinMagnetRegistry.shared.cancelBorderDragIfNeeded()
            for controller in live {
                if let partner = controller.drag?.snapPartner {
                    partner.contentView.setSnapGlow(false)
                }
                controller.drag = nil
                controller.contentView.setSnapGlow(false)
                controller.window.orderOut(nil)
            }
            PinMagnetRegistry.shared.setAllGroupPanelsHidden(true)
            if NSApp.isActive, !NSApp.windows.contains(where: {
                $0.isVisible && $0.canBecomeKey
                    && !($0 is GroupBorderPanel) && !($0 is GroupBackdropPanel)
            }) {
                if let prev = lastExternalApp, !prev.isTerminated {
                    _ = prev.activate()
                } else {
                    NSApp.deactivate()
                }
            }
        } else {
            areAllPinsHidden = false
            PinMagnetRegistry.shared.setAllGroupPanelsHidden(false)
            for controller in live where !controller.isHiddenForEditing {
                // 正在编辑器里标注的贴图不收复（退出编辑器时它自己会回来）
                controller.window.orderFrontRegardless()
            }
            PinMagnetRegistry.shared.bringBorderPanelsToFront()
        }
        Log.event(logCategory, "pin.bossKey", [
            "hidden": "\(areAllPinsHidden)",
            "count": "\(live.count)",
        ])
        return areAllPinsHidden
    }

    private static func aspectSafeRect(for image: CGImage, requested rect: CGRect, on screen: NSScreen) -> CGRect {
        let imgW = max(1, CGFloat(image.width))
        let imgH = max(1, CGFloat(image.height))
        let imgAspect = imgW / imgH
        let backing = max(1, screen.backingScaleFactor)
        let visible = screen.visibleFrame

        let rectValid = rect.width >= 8 && rect.height >= 8
        let rectAspect = rectValid ? (rect.width / rect.height) : 0
        let relativeAspectError = abs(rectAspect - imgAspect) / max(imgAspect, 0.0001)
        let aspectMatches = rectValid && relativeAspectError <= 0.04
        let fitsComfortably = rectValid
            && rect.width <= visible.width * 0.95
            && rect.height <= visible.height * 0.95

        if aspectMatches && fitsComfortably {
            return rect
        }

        let logicalW = imgW / backing
        let logicalH = imgH / backing
        let maxW = visible.width * 0.82
        let maxH = visible.height * 0.82
        let fit = min(1.0, min(maxW / logicalW, maxH / logicalH))
        let w = max(1, (logicalW * fit).rounded())
        let h = max(1, (logicalH * fit).rounded())

        let center = rectValid ? CGPoint(x: rect.midX, y: rect.midY) : CGPoint(x: visible.midX, y: visible.midY)
        let minX = visible.minX + 12
        let maxX = max(minX, visible.maxX - w - 12)
        let minY = visible.minY + 12
        let maxY = max(minY, visible.maxY - h - 12)
        let x = min(max(center.x - w / 2, minX), maxX)
        let y = min(max(center.y - h / 2, minY), maxY)
        return CGRect(x: x.rounded(), y: y.rounded(), width: w, height: h)
    }

    private init(image: CGImage, atGlobalRect rect: CGRect, on screen: NSScreen) {
        self.image = image
        let targetScreen: NSScreen
        if rect.width >= 8, rect.height >= 8, !screen.frame.intersects(rect) {
            targetScreen = DisplayRegistry.screen(forGlobalRect: rect, preferring: screen) ?? screen
        } else {
            targetScreen = screen
        }
        let safeRect = Self.aspectSafeRect(for: image, requested: rect, on: targetScreen)
        self.baseRect = safeRect
        let backing = max(1, targetScreen.backingScaleFactor)
        let nativeLogicalW = CGFloat(image.width) / backing
        let nativeFactor = max(1.0, nativeLogicalW / max(1, safeRect.width))
        let maxSafeDimPt = min(7200.0, 14400.0 / backing)
        let maxScaleByBacking = maxSafeDimPt / max(1, max(safeRect.width, safeRect.height))
        self.nativeScaleFactor = min(nativeFactor, maxScaleByBacking)
        self.effectiveMaxScale = max(1.0, min(max(Self.maxScale, nativeFactor * 2.5), maxScaleByBacking))

        // AppKit 的 NSWindow.init(contentRect:styleMask:backing:defer:screen:) 在 screen != nil 时
        // 会把 contentRect 当作相对于 screen.frame.origin 的局部坐标并再次加上 screen.frame.origin，
        // 导致副屏（origin != (0, 0)）贴图二次偏移飞出屏幕。这里传全局 safeRect 时必须省略 screen: 参数。
        let win = PinWindow(
            contentRect: safeRect,
            styleMask: .borderless,
            backing: .buffered,
            defer: false
        )
        if win.frame != safeRect {
            win.setFrame(safeRect, display: false)
        }
        win.level = .floating
        win.isOpaque = false
        win.backgroundColor = .clear
        win.hasShadow = true
        win.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        win.isReleasedWhenClosed = false

        let content = PinContentView(frame: NSRect(origin: .zero, size: safeRect.size))
        self.window = win
        self.contentView = content
        content.controller = self
        win.contentView = content
        win.initialFirstResponder = content
    }

    func focusWindow() {
        guard !Self.areAllPinsHidden, !isHiddenForEditing else { return }
        if let front = NSWorkspace.shared.frontmostApplication {
            Self.recordExternalFrontmostApp(front)
        }
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(contentView)
    }

    private func showWindow() {
        window.onKeyEquivalent = { [weak self] event in
            self?.handleKeyEquivalent(event) ?? false
        }
        window.onClose = { [weak self] in
            self?.close()
        }
        focusWindow()
        // 后台静默分析：用户还没想划词时就把结果备好，按 T 秒开（不抢焦点、不弹 HUD）。
        // 已从剪贴板感知里拿到分析结果的贴图不需要再跑一遍。
        if !liveTextAnalysisFinished {
            startLiveTextAnalysis()
        }
    }

    /// 直接装载外部算好的实况文本结果（外部剪贴板感知复用同一次 Vision 分析）
    private func applyInitialLiveTextAnalysis(_ analysis: PinLiveTextResult?) {
        guard let analysis else { return }
        liveTextTask?.cancel()
        liveTextTask = nil
        liveTextAnalysis = analysis
        liveTextAnalysisFinished = true
        let hasText = analysis.hasText
        contentView.setLiveTextAvailable(hasText)
        Log.event(Self.logCategory, "pin.livetext.preloaded", [
            "chars": "\(analysis.transcript.count)",
            "qr": "\(analysis.hasQR)",
        ])
    }

    // MARK: - 实况文本（划词）

    /// 后台静默分析：贴图一出现就开始跑，完成前用户可拖动/缩放/复制，零干扰。
    private func startLiveTextAnalysis() {
        guard PinLiveTextAnalyzer.isSupported else {
            Log.event(Self.logCategory, "pin.livetext.unsupported")
            return
        }
        liveTextTask?.cancel()
        liveTextAnalysisFinished = false
        let image = self.image
        liveTextTask = Task { [weak self] in
            let start = ContinuousClock.now
            let analysis = await PinLiveTextAnalyzer.analyze(image)
            guard !Task.isCancelled else { return }
            let (seconds, attoseconds) = (ContinuousClock.now - start).components
            let ms = String(format: "%.0f", Double(seconds) * 1000 + Double(attoseconds) / 1e15)
            guard let self else { return }
            self.finishLiveTextAnalysis(analysis, elapsedMs: ms)
        }
    }

    private func finishLiveTextAnalysis(_ analysis: PinLiveTextResult?, elapsedMs: String) {
        liveTextTask = nil
        liveTextAnalysisFinished = true
        liveTextAnalysis = analysis
        let hasText = analysis?.hasText ?? false
        contentView.setLiveTextAvailable(hasText)
        if hasText, let analysis {
            Log.event(Self.logCategory, "pin.livetext.ready", [
                "chars": "\(analysis.transcript.count)",
                "ms": elapsedMs,
            ])
        } else {
            Log.event(Self.logCategory, "pin.livetext.empty", ["ms": elapsedMs])
        }
        // 用户抢跑：分析结束自动补上激活
        if pendingLiveTextActivation {
            pendingLiveTextActivation = false
            setLiveTextActive(true)
        }
    }

    func toggleLiveText() {
        setLiveTextActive(!isLiveTextActive)
    }

    func setLiveTextActive(_ active: Bool) {
        guard active != isLiveTextActive else { return }
        guard active else {
            isLiveTextActive = false
            pendingLiveTextActivation = false
            contentView.setLiveTextActive(false, analysis: nil)
            window.makeFirstResponder(contentView)
            showHUD("已退出实况文本")
            Log.event(Self.logCategory, "pin.livetext.toggle", ["active": "false"])
            return
        }

        guard PinLiveTextAnalyzer.isSupported else {
            showHUD("当前系统不支持实况文本")
            return
        }
        guard let analysis = liveTextAnalysis else {
            if liveTextAnalysisFinished {
                // 分析跑完了却拿不到结果（系统拒绝 / VisionKit 报错）：一次性说清楚，绝不重试
                pendingLiveTextActivation = false
                showHUD("实况文本不可用")
                Log.event(Self.logCategory, "pin.livetext.unavailable")
                return
            }
            // 分析还在跑：HUD 提示 + 排队等结果（不丢用户的意图）
            pendingLiveTextActivation = true
            showHUD("识别中…")
            if liveTextTask == nil { startLiveTextAnalysis() }
            Log.event(Self.logCategory, "pin.livetext.pending")
            return
        }
        guard analysis.hasText else {
            showHUD("未检测到文字")
            Log.event(Self.logCategory, "pin.livetext.noText")
            return
        }

        isLiveTextActive = true
        pendingLiveTextActivation = false
        contentView.setLiveTextActive(true, analysis: analysis)
        // 划词需要键盘焦点（⌘A / ⌘C / Esc 都走窗口 performKeyEquivalent 兑底）
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(contentView)
        showHUD("实况文本 · ⌘拖移动 · Esc退出")
        Log.event(Self.logCategory, "pin.livetext.toggle", ["active": "true"])
    }

    /// 窗口级快捷键兜底（LSUIElement 无主菜单栏，overlay 拿焦点后 ⌘C/⌘A 找不到菜单项）
    private func handleKeyEquivalent(_ event: NSEvent) -> Bool {
        let keyCode = Int(event.keyCode)
        let mods = event.modifierFlags.intersection([.command, .option, .control, .shift])

        if keyCode == kVK_Escape {
            guard isLiveTextActive else { return false }
            setLiveTextActive(false)
            return true
        }
        if mods.isEmpty, keyCode == kVK_ANSI_T {
            // 贴图窗内没有文本框，T 不会被文字输入占用
            toggleLiveText()
            return true
        }
        if mods.isEmpty, keyCode == kVK_ANSI_E {
            // 划词态下让位（用户此刻在选字），其余情况直接进原地标注
            guard !isLiveTextActive else { return false }
            requestInPlaceEdit()
            return true
        }
        if mods.isEmpty, keyCode == kVK_ANSI_LeftBracket {
            nudgeOpacity(by: -Self.opacityNudgeStep)
            return true
        }
        if mods.isEmpty, keyCode == kVK_ANSI_RightBracket {
            nudgeOpacity(by: Self.opacityNudgeStep)
            return true
        }
        let isW = keyCode == kVK_ANSI_W || event.charactersIgnoringModifiers?.lowercased() == "w"
        if mods == [.command, .shift], isW {
            closeCurrentGroup()
            return true
        }
        if Self.matchesSendToAIHotkey(event) {
            sendToAI(preferGroup: true)
            return true
        }
        if Self.matchesSendToAIMenuHotkey(event) {
            if let gid = PinMagnetRegistry.shared.groupID(for: self) {
                PinMagnetRegistry.shared.notifyUnmergedGroupCannotSendToAI(groupID: gid)
            } else {
                let singleImage = image
                AppCoordinatorShared.coordinator?.presentSendToAIMenu(
                    anchoredTo: contentView,
                    imagesProvider: { [singleImage] },
                    onBeforeDeliver: {
                        Log.event(Self.logCategory, "pin.sendToAI", [
                            "pxW": "\(singleImage.width)",
                            "pxH": "\(singleImage.height)",
                        ])
                    }
                )
            }
            return true
        }
        guard mods == .command else { return false }
        if isW {
            close()
            return true
        }
        let isL = keyCode == kVK_ANSI_L || event.charactersIgnoringModifiers?.lowercased() == "l"
        if isL {
            if contentView.hasSelectedLiveText {
                contentView.translateSelectedLiveText()
            } else {
                openStructuredOCRPanel(autoTranslate: true)
            }
            return true
        }
        switch keyCode {
        case kVK_ANSI_C:
            if isLiveTextActive, contentView.copySelectedLiveText() {
                showHUD("已复制文字")
                Log.event(Self.logCategory, "pin.livetext.copy", [:])
                return true
            }
            // 未划词态、或划词态但没选中：都复制图像（不让 ⌘C 没反应）
            copyImageToPasteboard()
            showHUD("已复制图像")
            return true
        case kVK_ANSI_A:
            guard isLiveTextActive else { return false }
            contentView.selectAllLiveText()
            return true
        default:
            return false
        }
    }

    /// 右键「结构化取字…」/「离线翻译…」：复用合成根注入的识别端口（没有则回退适配器），
    /// 识别后弹 OCRResultPanel（Markdown / 表格可复制可编辑；`autoTranslate` 为真时直译原文）
    func openStructuredOCRPanel(autoTranslate: Bool = false) {
        structuredOCRTask?.cancel()
        structuredOCRTask = nil
        if isLiveTextActive { setLiveTextActive(false) }
        let image = self.image
        let recognizer = AppCoordinatorShared.deps?.textRecognizer
        Log.event(.ocr, "ocr.start", [
            "pxW": "\(image.width)", "pxH": "\(image.height)", "src": "pin",
        ])
        structuredOCRTask = Task { @MainActor [weak self] in
            let result: StructuredOCRResult
            if let recognizer {
                result = (try? await recognizer.recognizeStructured(image)) ?? Self.emptyOCRResult()
            } else {
                result = (try? await TextRecognizer.recognizeStructured(image)) ?? Self.emptyOCRResult()
            }
            guard let self,
                  !Task.isCancelled,
                  Self.live.contains(where: { $0 === self }),
                  !self.isHiddenForEditing,
                  !Self.areAllPinsHidden else { return }
            self.structuredOCRTask = nil
            let currentRect = self.window.frame
            guard let targetScreen = DisplayRegistry.screen(forGlobalRect: currentRect, preferring: self.window.screen) else { return }
            NSApp.activate()
            OCRResultPanel.present(
                result: result,
                nearGlobalRect: currentRect,
                on: targetScreen,
                avoidRect: nil,
                autoTranslate: autoTranslate
            )
            Log.event(.ocr, "ocr.present", [
                "chars": "\(result.plainText.count)",
                "qrs": "\(result.qrCodes.count)",
                "table": result.markdownTable != nil ? "\(result.tableRowCount)x\(result.tableColumnCount)" : "none",
            ])
        }
    }

    private static func emptyOCRResult() -> StructuredOCRResult {
        StructuredOCRResult(
            plainText: "",
            qrCodes: [],
            markdownTable: nil,
            tableRowCount: 0,
            tableColumnCount: 0
        )
    }

    // MARK: - 成组标志（窗体尺寸零跳变；统一磨砂玻璃托盘由 PinMagnetRegistry 维护）

    func setInGroup(_ value: Bool) {
        guard inGroup != value else { return }
        inGroup = value
        contentView.needsDisplay = true
    }

    /// 组拖/滑入动画用：显式落位
    func setFrameOrigin(_ origin: CGPoint) {
        window.setFrameOrigin(origin)
    }

    // MARK: - 手动拖动（1:1 自由跟随 + 纯视觉预览 + 松手滑入）

    func beginDrag(groupDrag: Bool, detach: Bool = false) {
        SnapGlideAnimator.shared.cancel()
        let frame = window.frame
        let mouse = NSEvent.mouseLocation
        var state = DragState(
            grabOffset: CGPoint(x: mouse.x - frame.minX, y: frame.maxY - mouse.y),
            originalFrame: frame,
            groupDrag: groupDrag && PinMagnetRegistry.shared.groupID(for: self) != nil,
            forceDetach: detach,
            snapOutcome: nil,
            snapPartner: nil,
            members: []
        )
        if detach {
            state.pendingForceDetach = true
        }
        if state.groupDrag {
            let members = PinMagnetRegistry.shared.groupMembers(of: self)
            state.members = members.map { ($0, $0.windowFrame) }
        }
        drag = state
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(contentView)
    }

    /// mouseDragged：1:1 自由落位 + 视觉吸附预览（绝不在拖动中锁死或劫持窗口位置）
    func dragMoved(candidateOrigin explicit: CGPoint? = nil) {
        guard var state = drag else { return }
        let frame = window.frame
        let origin: CGPoint
        if let explicit {
            origin = explicit
        } else {
            let mouse = NSEvent.mouseLocation
            origin = CGPoint(
                x: mouse.x - state.grabOffset.x,
                y: mouse.y + state.grabOffset.y - frame.height
            )
        }

        if state.pendingForceDetach {
            let moved = hypot(origin.x - state.originalFrame.minX, origin.y - state.originalFrame.minY)
            if moved > 3 {
                state.pendingForceDetach = false
                state.forceDetach = true
                PinMagnetRegistry.shared.detach(self)
                showHUD("已移出拼贴组")
            }
        }

        if state.groupDrag {
            dragGroupMoved(state: &state, selfOrigin: origin)
        } else {
            dragSoloMoved(state: &state, origin: origin)
        }
        drag = state
    }

    /// 单卡自由拖动：严格 1:1 跟随光标；进入吸附区时仅显示鬼影落位框与软对齐参考线
    private func dragSoloMoved(state: inout DragState, origin: CGPoint) {
        let candidate = CGRect(origin: origin, size: window.frame.size)
        window.setFrameOrigin(origin)

        let others = PinMagnetRegistry.shared.snapCandidates(
            excluding: [self],
            ignoreGroupOf: state.forceDetach ? self : nil
        )
        let outcome = MagnetGroup.previewSnap(candidate: candidate, others: others)
        updateSnapPreview(state: &state, outcome: outcome)

        // 若单卡原本在拼贴组内：拖近同伴时托盘随动，拉远超过脱离阈值时托盘柔和变淡提示「松手即移出」
        if let gid = PinMagnetRegistry.shared.groupID(for: self) {
            let siblingFrames = PinMagnetRegistry.shared.groupMembers(of: self)
                .filter { $0 !== self }
                .map(\.windowFrame)
            let isPullingAway = outcome == nil
                && MagnetGroup.shouldDetach(cardFrame: candidate, otherFrames: siblingFrames)
            if isPullingAway != state.detachingPreview {
                state.detachingPreview = isPullingAway
                PinMagnetRegistry.shared.setDetachingPreview(groupID: gid, isDetaching: isPullingAway)
            }
            if !isPullingAway {
                PinMagnetRegistry.shared.refreshLayout(groupID: gid)
            } else if siblingFrames.count >= 2 {
                PinMagnetRegistry.shared.refreshLayout(groupID: gid, excluding: self)
            }
        }
    }

    /// ⌘ 组刚体拖动：整组 1:1 平移 + 外围吸附预览
    private func dragGroupMoved(state: inout DragState, selfOrigin: CGPoint) {
        guard !state.members.isEmpty else {
            dragSoloMoved(state: &state, origin: selfOrigin)
            return
        }
        let selfDelta = CGSize(
            width: selfOrigin.x - state.originalFrame.minX,
            height: selfOrigin.y - state.originalFrame.minY
        )
        moveMembers(state, delta: selfDelta)

        let startUnion = MagnetGroup.unionRect(state.members.map(\.startFrame))
        let candidate = startUnion.offsetBy(dx: selfDelta.width, dy: selfDelta.height)
        let others = PinMagnetRegistry.shared.snapCandidates(excluding: state.members.map(\.pin))
        let outcome = MagnetGroup.previewSnap(candidate: candidate, others: others)
        updateSnapPreview(state: &state, outcome: outcome)

        PinMagnetRegistry.shared.notifyLayoutChanged(self)
    }

    private func moveMembers(_ state: DragState, delta: CGSize) {
        for (pin, startFrame) in state.members {
            pin.setFrameOrigin(startFrame.origin.offsetBy(delta))
        }
    }

    /// 纯视觉预览更新：鬼影框 + 软对齐参考线 + 对方轻柔边框提示（零卡片位移）
    private func updateSnapPreview(state: inout DragState, outcome: MagnetSnapOutcome?) {
        guard let outcome,
              let partner = PinMagnetRegistry.shared.pin(byID: outcome.partnerID)
        else {
            if let oldPartner = state.snapPartner {
                oldPartner.contentView.setSnapGlow(false)
            }
            if state.snapOutcome != nil {
                SnapPreviewOverlay.shared.hide()
            }
            state.snapOutcome = nil
            state.snapPartner = nil
            return
        }

        if state.snapPartner !== partner {
            state.snapPartner?.contentView.setSnapGlow(false)
            partner.contentView.setSnapGlow(true)
        }
        state.snapOutcome = outcome
        state.snapPartner = partner
        SnapPreviewOverlay.shared.show(outcome: outcome)
    }

    /// mouseUp：
    /// - 若有吸附预览 → 顺滑滑入落位（~160ms）并提交成组 / 组内重排；
    /// - 若无预览且单卡被拉离原组 >44pt → 自然移出拼贴组；
    /// - 若仍在组附近自由微调 → 保持同组，磨砂玻璃托盘贴合新布局。
    func endDrag() {
        guard let state = drag else { return }
        drag = nil

        SnapPreviewOverlay.shared.hide()
        state.snapPartner?.contentView.setSnapGlow(false)
        contentView.setSnapGlow(false)

        if let gid = PinMagnetRegistry.shared.groupID(for: self), state.detachingPreview {
            PinMagnetRegistry.shared.setDetachingPreview(groupID: gid, isDetaching: false)
        }

        if let outcome = state.snapOutcome, let partner = state.snapPartner,
           Self.live.contains(where: { $0 === partner }) {
            Log.event(Self.logCategory, "collage.magnet.snap", [
                "edge": outcome.edge.rawValue,
                "align": outcome.alignKind?.rawValue ?? "free",
                "partner": PinMagnetRegistry.id(of: partner),
                "groupDrag": "\(state.groupDrag)",
            ])

            let glideItems: [(pin: PinWindowController, from: CGPoint, to: CGPoint)]
            if state.groupDrag && !state.members.isEmpty {
                let currentUnion = MagnetGroup.unionRect(state.members.map { $0.pin.windowFrame })
                let delta = CGSize(
                    width: outcome.frame.minX - currentUnion.minX,
                    height: outcome.frame.minY - currentUnion.minY
                )
                glideItems = state.members.map { member in
                    let cur = member.pin.windowFrame.origin
                    return (member.pin, cur, cur.offsetBy(delta))
                }
            } else {
                glideItems = [(self, window.frame.origin, outcome.frame.origin)]
            }

            let isGroupDrag = state.groupDrag
            SnapGlideAnimator.shared.glide(
                items: glideItems,
                onStep: { [weak self] in
                    guard let self else { return }
                    if let gid = PinMagnetRegistry.shared.groupID(for: self) {
                        PinMagnetRegistry.shared.refreshLayout(groupID: gid)
                    }
                },
                onComplete: { [weak self, weak partner] in
                    guard let self, let partner,
                          Self.live.contains(where: { $0 === self }),
                          Self.live.contains(where: { $0 === partner })
                    else { return }
                    // 单卡直拖跨越到另一张孤立卡/另一组时，先从原组自然剥离，再与新伙伴成组（避免误合并整组）
                    if !isGroupDrag,
                       let myGID = PinMagnetRegistry.shared.groupID(for: self),
                       PinMagnetRegistry.shared.groupID(for: partner) != myGID {
                        PinMagnetRegistry.shared.detach(self)
                    }
                    PinMagnetRegistry.shared.union(self, partner)
                }
            )
            return
        }

        // 无吸附预览：单卡若已拖离原组足够远，松手即自然脱离；否则留在原组刷新托盘
        if !state.groupDrag, let gid = PinMagnetRegistry.shared.groupID(for: self) {
            let siblingFrames = PinMagnetRegistry.shared.groupMembers(of: self)
                .filter { $0 !== self }
                .map(\.windowFrame)
            if MagnetGroup.shouldDetach(cardFrame: window.frame, otherFrames: siblingFrames) {
                PinMagnetRegistry.shared.detach(self)
                showHUD("已移出拼贴组")
            } else {
                PinMagnetRegistry.shared.refreshLayout(groupID: gid)
            }
        } else if state.groupDrag, let gid = PinMagnetRegistry.shared.groupID(for: self) {
            PinMagnetRegistry.shared.refreshLayout(groupID: gid)
        }
    }

    // MARK: - 缩放（滚轮 / 双击复位，光标锚点）

    func handleScroll(_ event: NSEvent, anchor: CGPoint) {
        guard event.momentumPhase.isEmpty else { return }
        let deltaY = event.scrollingDeltaY
        guard deltaY != 0 else { return }
        // ⌥ 或 ⇧ + 滚轮：平滑调透明度（两种修饰键都给，兼容不同习惯；触控板更细）
        if event.modifierFlags.contains(.option) || event.modifierFlags.contains(.shift) {
            let step = event.hasPreciseScrollingDeltas ? deltaY * 0.004 : deltaY * Self.alphaSensitivity
            let newAlpha = min(max(alpha + step, Self.minAlpha), Self.maxAlpha)
            guard newAlpha != alpha else { return }
            alpha = newAlpha
            window.alphaValue = alpha
            showHUD(Self.opacityHUDText(newAlpha))
            Log.event(Self.logCategory, "pin.alpha", ["alpha": "\(Int(round(alpha * 100)))"])
        } else {
            let factor: CGFloat
            if event.hasPreciseScrollingDeltas {
                let clamped = min(max(deltaY, -40), 40)
                factor = pow(1.008, clamped)
            } else {
                let clamped = min(max(deltaY, -5), 5)
                factor = pow(1.12, clamped)
            }
            applyZoom(factor: factor, anchor: anchor)
        }
    }

    func applyZoom(factor: CGFloat, anchor viewPoint: CGPoint) {
        guard factor > 0 else { return }
        let newScale = min(max(scale * factor, Self.minScale), effectiveMaxScale)
        guard abs(newScale - scale) > 0.0001 else { return }
        reframe(scale: newScale, anchor: viewPoint)
        scale = newScale
        contentView.needsDisplay = true
        showHUD("\(Int(round(scale * 100)))%")
        Log.event(Self.logCategory, "pin.zoom", ["scale": "\(Int(round(scale * 100)))"])
        PinMagnetRegistry.shared.notifyLayoutChanged(self)
    }

    func toggleDoubleClickZoom(anchor: CGPoint) {
        if nativeScaleFactor > 1.25 && abs(scale - 1.0) < 0.08 {
            let target = min(nativeScaleFactor, effectiveMaxScale)
            reframe(scale: target, anchor: anchor)
            scale = target
            contentView.needsDisplay = true
            showHUD("1:1")
            Log.event(Self.logCategory, "pin.zoom", ["scale": "\(Int(round(scale * 100)))", "mode": "native"])
            PinMagnetRegistry.shared.notifyLayoutChanged(self)
        } else {
            resetZoom(anchor: anchor)
        }
    }

    func resetZoom(anchor: CGPoint) {
        guard abs(scale - 1) > 0.0001 else { return }
        reframe(scale: 1, anchor: anchor)
        scale = 1
        contentView.needsDisplay = true
        showHUD("100%")
        Log.event(Self.logCategory, "pin.zoom", ["scale": "100"])
        PinMagnetRegistry.shared.notifyLayoutChanged(self)
    }

    private func reframe(scale newScale: CGFloat, anchor viewPoint: CGPoint) {
        guard let win = contentView.window,
              scale > 0, baseRect.width > 0, baseRect.height > 0 else { return }
        let v = viewPoint

        let anchorInBaseX = v.x / scale
        let anchorInBaseY = v.y / scale

        let frame = win.frame
        let cursorGlobalX = frame.minX + v.x
        let cursorGlobalY = frame.maxY - v.y

        let imgWidth = baseRect.width * newScale
        let imgHeight = baseRect.height * newScale
        let imgLeft = cursorGlobalX - anchorInBaseX * newScale
        let imgTop = cursorGlobalY + anchorInBaseY * newScale
        win.setFrame(
            CGRect(
                x: imgLeft,
                y: imgTop - imgHeight,
                width: imgWidth,
                height: imgHeight
            ),
            display: true
        )
    }

    // MARK: - 重叠对比透明度（50% ↔ 100%）

    var isCompareOpacityActive: Bool { abs(alpha - 0.5) < 0.04 }

    func toggleCompareOpacity() {
        if isCompareOpacityActive {
            setOpacity(1.0, hudText: "100%", animated: true)
        } else {
            setOpacity(0.5, hudText: "对比 50%", animated: true)
        }
        Log.event(Self.logCategory, "pin.compareOpacity", ["alpha": String(format: "%.2f", alpha)])
    }

    func resetOpacity() {
        let needsChange = abs(alpha - 1.0) > 0.001
        setOpacity(1.0, hudText: "100%", animated: needsChange)
        if needsChange {
            Log.event(Self.logCategory, "pin.compareOpacity", ["alpha": String(format: "%.2f", alpha)])
        }
    }

    /// 键盘 `[` / `]` 微调档：每档 10%（0.14s 柔和过渡，贴图上实时显示百分比）
    static let opacityNudgeStep: CGFloat = 0.1

    /// 透明度 HUD 文案：一眼看懂的「透明度 XX%」（弃用 α 记号）
    static func opacityHUDText(_ value: CGFloat) -> String {
        "透明度 \(Int(round(value * 100)))%"
    }

    /// 按步长增减透明度（到边界时仍然给一次 HUD 反馈，避免「按了没反应」）
    func nudgeOpacity(by step: CGFloat) {
        let target = min(max(alpha + step, Self.minAlpha), Self.maxAlpha)
        if abs(target - alpha) < 0.0001 {
            showHUD(Self.opacityHUDText(alpha))
            return
        }
        setOpacity(target, hudText: Self.opacityHUDText(target), animated: true)
        Log.event(Self.logCategory, "pin.alpha", ["alpha": "\(Int(round(target * 100)))"])
    }

    /// 透明度跨档平滑：把当前 alpha 柔和送到指定档（右键菜单 5 档用）
    func setOpacityLevel(_ level: CGFloat, label: String) {
        setOpacity(level, hudText: label, animated: true)
        Log.event(Self.logCategory, "pin.alpha", ["alpha": "\(Int(round(alpha * 100)))"])
    }

    private func setOpacity(_ targetAlpha: CGFloat, hudText: String, animated: Bool) {
        let clamped = min(max(targetAlpha, Self.minAlpha), Self.maxAlpha)
        alpha = clamped
        if animated && !DesignTokens.Motion.reduceMotion {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.14
                ctx.timingFunction = DesignTokens.Motion.easeOutStrong
                window.animator().alphaValue = clamped
            }
        } else {
            window.alphaValue = clamped
        }
        showHUD(hudText)
    }

    // MARK: - 拖出图片文件（功能 #2「随手拖拽出图」）

    /// 把当前贴图作为一个 PNG 文件拖给其他 App（Finder / 飞书 / Slack / 微信 / Chrome / Figma）。
    /// 入口：左上角悬停「拖出」胶囊（按住拖 ≥4pt）、⌃+拖动贴图本体（≥5pt）。
    /// 只负责出图，不打断贴图自身状态（窗口不动、不进拖动状态机）。
    func beginImageFileDrag(from view: NSView, event: NSEvent) {
        let started = ImageDragCoordinator.shared.beginImageDrag(
            cgImage: image,
            suggestedName: "Snapcut_\(ExportCoordinator.timestampName())",
            from: view,
            event: event,
            onEnd: { [weak self] dropped in
                guard let self else { return }
                // 松手后回到贴图闪一下反馈（被接收方拒收/取消则无声：不打扰）
                if dropped { self.showHUD("已拖出图片") }
                Log.event(Self.logCategory, "pin.dragout.end", ["dropped": "\(dropped)"])
            }
        )
        if !started {
            showHUD("拖出失败，请重试")
            Log.error(Self.logCategory, "pin.dragout.fail", [
                "pxW": "\(image.width)", "pxH": "\(image.height)",
            ])
        }
    }

    // MARK: - 右键菜单动作

    func copyImageToPasteboard() {
        let ok = ClipboardWriter.writeImage(image)
        Log.event(Self.logCategory, "pin.copy", ["ok": "\(ok)"])
    }

    // MARK: - AI 热键辅助（贴图 / 拼贴组顶栏 / 磨砂托盘 / 本地监控共用）

    @MainActor
    static func resolvedSendToAIHotkey() -> (raw: String, spec: HotkeySpec?) {
        let raw = (AppCoordinatorShared.coordinator?.settings.editorHotkey(for: "sendToAI") ?? "cmd+return")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let spec = raw.isEmpty ? nil : HotkeySpec.parse(raw, allowBare: false)
        return (raw, spec)
    }

    @MainActor
    static func matchesSendToAIHotkey(_ event: NSEvent) -> Bool {
        let (raw, spec) = resolvedSendToAIHotkey()
        guard !raw.isEmpty else { return false }
        let keyCode = Int(event.keyCode)
        let mods = event.modifierFlags.intersection([.command, .option, .control, .shift])
        if let spec {
            let targetMods = EditorKeyRouter.nsEventFlags(spec.modifiers)
            guard mods == targetMods else { return false }
            let specKey = Int(spec.keyCode)
            return keyCode == specKey
                || ((specKey == kVK_Return || specKey == kVK_ANSI_KeypadEnter)
                    && (keyCode == kVK_Return || keyCode == kVK_ANSI_KeypadEnter))
        }
        return mods == .command && (keyCode == kVK_Return || keyCode == kVK_ANSI_KeypadEnter)
    }

    @MainActor
    static func matchesSendToAIMenuHotkey(_ event: NSEvent) -> Bool {
        let keyCode = Int(event.keyCode)
        let mods = event.modifierFlags.intersection([.command, .option, .control, .shift])
        return mods == [.command, .option] && (keyCode == kVK_Return || keyCode == kVK_ANSI_KeypadEnter)
    }

    func assembleCurrentGroup() {
        guard let gid = PinMagnetRegistry.shared.groupID(for: self) else { return }
        PinMagnetRegistry.shared.assemble(groupID: gid)
    }

    func sendToAI(preferGroup: Bool = true) {
        if preferGroup, let gid = PinMagnetRegistry.shared.groupID(for: self) {
            PinMagnetRegistry.shared.notifyUnmergedGroupCannotSendToAI(groupID: gid)
            return
        }
        AppCoordinatorShared.coordinator?.deliverImagesToAI([image])
        Log.event(Self.logCategory, "pin.sendToAI", ["pxW": "\(image.width)", "pxH": "\(image.height)"])
    }

    func ungroupCurrentGroup() {
        guard let gid = PinMagnetRegistry.shared.groupID(for: self) else { return }
        PinMagnetRegistry.shared.dissolveGroup(groupID: gid)
    }

    func closeCurrentGroup() {
        if let gid = PinMagnetRegistry.shared.groupID(for: self) {
            PinMagnetRegistry.shared.closeGroup(groupID: gid)
        } else {
            close()
        }
    }

    // MARK: - 自测钩子

    var selfTestSnapped: Bool { drag?.snapOutcome != nil }

    // MARK: - 关闭 & 快捷发送 AI

    @discardableResult
    static func handleActiveSendToAIShortcut() -> Bool {
        guard NSApp.isActive, !areAllPinsHidden else { return false }
        if let border = NSApp.keyWindow as? GroupBorderPanel {
            border.onBlockedSendToAI?()
            return true
        }
        if let backdrop = NSApp.keyWindow as? GroupBackdropPanel {
            backdrop.onBlockedSendToAI?()
            return true
        }
        if let keyPin = live.first(where: { $0.window === NSApp.keyWindow && !$0.isHiddenForEditing }) {
            keyPin.sendToAI(preferGroup: true)
            return true
        }
        let hasOtherVisibleKeyWindow = NSApp.windows.contains {
            $0.isVisible && $0.canBecomeKey && $0 === NSApp.keyWindow
                && !($0 is PinWindow) && !($0 is GroupBorderPanel) && !($0 is GroupBackdropPanel)
        }
        guard !hasOtherVisibleKeyWindow else { return false }
        let mouse = NSEvent.mouseLocation
        if let hoveredBorder = NSApp.windows.compactMap({ $0 as? GroupBorderPanel }).last(where: {
            $0.isVisible && PinMagnetRegistry.shared.memberCount($0.groupID) >= 2 && NSMouseInRect(mouse, $0.frame, false)
        }) {
            hoveredBorder.onBlockedSendToAI?()
            return true
        }
        if let hoveredPin = live.last(where: {
            !$0.isHiddenForEditing && $0.window.isVisible && NSMouseInRect(mouse, $0.window.frame, false)
        }) {
            hoveredPin.sendToAI(preferGroup: true)
            return true
        }
        if let hoveredBackdrop = NSApp.windows.compactMap({ $0 as? GroupBackdropPanel }).last(where: {
            $0.isVisible && PinMagnetRegistry.shared.memberCount($0.groupID) >= 2 && NSMouseInRect(mouse, $0.frame, false)
        }) {
            hoveredBackdrop.onBlockedSendToAI?()
            return true
        }
        guard let fallback = live.last(where: { !$0.isHiddenForEditing && $0.window.isVisible }) else {
            return false
        }
        fallback.sendToAI(preferGroup: true)
        return true
    }

    @discardableResult
    static func handleActiveCloseShortcut(closeGroup: Bool) -> Bool {
        guard NSApp.isActive, !areAllPinsHidden else { return false }
        if let keyPin = live.first(where: { $0.window === NSApp.keyWindow && !$0.isHiddenForEditing }) {
            if closeGroup { keyPin.closeCurrentGroup() } else { keyPin.close() }
            return true
        }
        // 当 Snapcut 处于激活态但 keyWindow 为空（或为不可见保活窗/拼贴组壳层）时，优先关闭光标所在贴图，否则关闭最上层可见贴图
        let hasOtherVisibleKeyWindow = NSApp.windows.contains {
            $0.isVisible && $0.canBecomeKey && $0 === NSApp.keyWindow
                && !($0 is PinWindow) && !($0 is GroupBorderPanel) && !($0 is GroupBackdropPanel)
        }
        guard !hasOtherVisibleKeyWindow else { return false }
        let mouse = NSEvent.mouseLocation
        let target = live.last(where: { !$0.isHiddenForEditing && $0.window.isVisible && NSMouseInRect(mouse, $0.window.frame, false) })
            ?? live.last(where: { !$0.isHiddenForEditing && $0.window.isVisible })
        guard let target else { return false }
        if closeGroup { target.closeCurrentGroup() } else { target.close() }
        return true
    }

    func close() {
        let currentKey = NSApp.keyWindow
        let shouldManageFocusAfterClose = NSApp.isActive && (
            window.isKeyWindow
                || currentKey == nil
                || !(currentKey?.isVisible ?? false)
                || currentKey is GroupBorderPanel
                || currentKey is GroupBackdropPanel
        )
        if drag != nil {
            SnapPreviewOverlay.shared.hide(immediate: true)
            drag?.snapPartner?.contentView.setSnapGlow(false)
            drag = nil
        }
        hudHideTask?.cancel()
        hudHideTask = nil
        structuredOCRTask?.cancel()
        structuredOCRTask = nil
        // 实况文本收尾：取消后台分析 + 卸下 overlay（避免 overlay 持着已释放图像的引用）
        liveTextTask?.cancel()
        liveTextTask = nil
        liveTextAnalysis = nil
        liveTextAnalysisFinished = false
        pendingLiveTextActivation = false
        isLiveTextActive = false
        contentView.setLiveTextActive(false, analysis: nil)
        window.orderOut(nil)
        PinMagnetRegistry.shared.remove(self)
        Self.remove(self)
        if shouldManageFocusAfterClose {
            if !Self.areAllPinsHidden,
               let next = Self.live.last(where: { !$0.isHiddenForEditing && $0.window.isVisible }) {
                next.window.makeKeyAndOrderFront(nil)
                next.window.makeFirstResponder(next.contentView)
            } else if !NSApp.windows.contains(where: {
                $0.isVisible && $0.canBecomeKey
                    && !($0 is GroupBorderPanel) && !($0 is GroupBackdropPanel)
            }) {
                if let prev = Self.lastExternalApp, !prev.isTerminated {
                    _ = prev.activate()
                } else {
                    NSApp.deactivate()
                }
            }
        }
        Log.event(Self.logCategory, "pin.close", ["count": "\(Self.live.count)"])
    }

    private static func remove(_ controller: PinWindowController) {
        live.removeAll { $0 === controller }
        if live.isEmpty {
            areAllPinsHidden = false
        }
    }

    // MARK: - HUD 淡出

    func showHUD(_ text: String) {
        contentView.showHUD(text: text)
        hudHideTask?.cancel()
        hudHideTask = Task { [weak self] in
            try? await Task.sleep(for: Self.hudFadeDelay)
            guard !Task.isCancelled else { return }
            self?.fadeHUDOut()
        }
    }

    private func fadeHUDOut() {
        let hud = contentView.hud
        let sinkFrame = hud.frame
        let reduce = DesignTokens.Motion.reduceMotion
        NSAnimationContext.runAnimationGroup { context in
            context.duration = DesignTokens.Motion.fadeDuration
            context.timingFunction = DesignTokens.Motion.easeOutStrong
            hud.animator().alphaValue = 0
            if !reduce {
                hud.animator().setFrameOrigin(CGPoint(x: sinkFrame.minX, y: sinkFrame.minY + 2))
            }
        }
    }
}

private extension CGPoint {
    func offsetBy(_ size: CGSize) -> CGPoint {
        CGPoint(x: x + size.width, y: y + size.height)
    }
}
