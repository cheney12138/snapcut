import AppKit
import CoreGraphics
import QuartzCore

/// 录屏 / GIF 悬浮控制栏（与 ToolbarPanel 同源高晶玻璃 + 双层光学投影）
///
/// 职责：
/// - 准备态：实时展示目标像素尺寸、切换参数（FPS / 系统声音 / 麦克风 / 光标 / GIF 1x 缩放），点击「开始录制」；
/// - 录制态：原地收敛为紧凑计时胶囊（呼吸红点 + 等宽计时 + 暂停/继续 + 完成 + 取消），支持拖动换位，且被 SCStream 进程级排除永不入镜；
/// - `nonactivatingPanel` + `acceptsFirstMouse`：录制中点击暂停/停止绝不抢走被录制应用的键盘焦点。
@MainActor
final class RecordingControlBar: NSPanel {
    struct DisplayPickerItem: Equatable {
        let displayID: CGDirectDisplayID
        let name: String
        let resolutionText: String
        let isMain: Bool
        let isSelected: Bool
    }

    struct DualDisplayBarState: Equatable {
        let isAvailable: Bool
        let isDualDisplay: Bool
        let dualCanvasWidth: Int?
        let dualCanvasHeight: Int?
        let displays: [DisplayPickerItem]
        let isSwappedOrder: Bool

        static let unavailable = DualDisplayBarState(
            isAvailable: false,
            isDualDisplay: false,
            dualCanvasWidth: nil,
            dualCanvasHeight: nil,
            displays: [],
            isSwappedOrder: false
        )
    }

    struct Callbacks {
        var onOptionsChanged: (RecordingOptions) -> Void = { _ in }
        var onStart: () -> Void = {}
        var onPauseToggle: () -> Void = {}
        var onStop: () -> Void = {}
        var onCancel: () -> Void = {}
        /// 打开「按键浮标」但辅助功能未授权时的引导回呼（**不影响点击涟漪**，两者彼此独立）
        var onKeystrokePermissionNeeded: () -> Void = {}
        var onToggleDrawMode: () -> Void = {}
        var onSelectDrawTool: (LiveAnnotationTool) -> Void = { _ in }
        var onSelectDrawColor: (LiveAnnotationColor) -> Void = { _ in }
        var onDrawUndo: () -> Void = {}
        var onDrawClear: () -> Void = {}
        var onToggleDualDisplay: () -> Void = {}
        var onSelectDisplayPair: ([CGDirectDisplayID]) -> Void = { _ in }
        var onToggleSwapDualOrder: () -> Void = {}
    }

    private static let shadowMargin: CGFloat = 28

    /// 与工具栏同源的尺寸度量：外框高 / 外圆角 / 左右内边距 / 间距全部跟随 settings.toolbarSize
    /// （单一真源 DesignTokens.Toolbar.Metrics，与 ToolbarPanel 的 TBStyle 完全同一套）
    private let metrics: DesignTokens.Toolbar.Metrics
    /// 由 metrics 派生的内部控件几何：所有胶囊/按钮共享同一条视觉高度基准线与同心圆角
    private let geom: BarGeometry

    private var options: RecordingOptions
    private var callbacks: Callbacks
    private var phase: RecordingPhase = .preparing
    private var lastDisplayedTimerText: String = ""
    var onVisualFrameChanged: ((CGRect) -> Void)?

    var panelWindowID: CGWindowID? {
        guard windowNumber > 0 else { return nil }
        return CGWindowID(exactly: windowNumber)
    }

    /// 实际玻璃条 + 12pt 可见环境阴影（排除最外侧 16pt 透明窗口留白）
    var visualFrameGlobal: CGRect {
        let trim = Self.shadowMargin - 12
        return frame.insetBy(dx: trim, dy: trim)
    }

    var targetVisualFrameGlobal: CGRect {
        if hasPresentedOnce && targetVisualBarWidth > 0 && morphTargetWindowY.isFinite {
            return CGRect(
                x: targetVisualCenterX - targetVisualBarWidth / 2,
                y: morphTargetWindowY,
                width: targetVisualBarWidth,
                height: metrics.height
            ).insetBy(dx: -12, dy: -12)
        }
        return visualFrameGlobal
    }
    private var dualDisplayState: DualDisplayBarState = .unavailable
    private var selectionSizePoints: CGSize = .zero
    private var backingScale: CGFloat = 2
    private var userMovedManually = false

    private let outerView = BarOuterView()
    /// 动效宿主：入场浮现 / 阶段 morphPulse 等 transform 动效一律作用在这一层，
    /// 绝不直接改 `NSWindow.contentView.layer`（会被 AppKit 周期性结构变更覆写）。
    /// 层级：outerView → motionHost → (outerShadowView, panelRoot)
    private let motionHost = NSView()
    private let panelRoot = NSView()
    private let glassSurface: DesignTokens.Mat.LiquidGlassSurface
    private let foregroundHost = NSView()
    private let outerShadowView: OuterShadowView
    private let contentStack = NSStackView()

    // 准备态控件
    /// GIF / 视频 格式分段切换器（最左，紧凑轻玻璃胶囊）
    private var formatSegment: BarFormatSegment!
    /// 单屏 / 双屏模式切换与多屏组合选择芯片（仅在线屏 >= 2 时显示）
    private var displayModeButton: BarChipButton!
    private let sizeBadgeLabel = NSTextField(labelWithString: "")
    private var sizeBadgeContainer: NSView!
    private var fpsButton: BarChipButton!
    /// 压缩画质档位（高清 / 标准 / 轻量）：MP4 专属，点击循环切换
    private var qualityButton: BarChipButton!
    private var fpsSlider: BarFPSSlider!
    private let fpsReadoutLabel = NSTextField(labelWithString: "15 fps")
    private var fpsSliderGroup: NSStackView!
    private var systemAudioButton: BarToggleIconButton!
    private var micButton: BarToggleIconButton!
    private var gifScaleButton: BarChipButton!
    private var cursorButton: BarToggleIconButton!
    /// 演示增强：鼠标点击涟漪（0 额外权限）/ 按键浮标（需辅助功能）
    private var clickRippleButton: BarToggleIconButton!
    private var keystrokeHUDButton: BarToggleIconButton!
    /// 录前 3 秒倒计时开关（MP4 / GIF 共用）
    private var countdownButton: BarToggleIconButton!
    private var startButton: BarPrimaryActionButton!
    private var prepCancelButton: BarIconButton!

    // 录制态控件
    private let recDotLayer = CALayer()
    private let recDotView = NSView()
    private let timerLabel = NSTextField(labelWithString: "00:00")
    private let stateTagLabel = NSTextField(labelWithString: "MP4")
    /// 录制中实时音频指示（轻盈声波胶囊，仅 mp4 且对应开关开启时显示）
    private var recSystemAudioBadge: BarAudioActivityBadge!
    private var recMicBadge: BarAudioActivityBadge!
    private var recAudioRow: NSStackView!
    private var pauseButton: BarIconButton!
    private var stopButton: BarStopRecordButton!
    private var recCancelButton: BarIconButton!
    private var drawToggleButton: BarToggleIconButton!
    private var drawToolsGroup: NSStackView!
    private var drawToolButtons: [LiveAnnotationTool: BarToggleIconButton] = [:]
    private var drawColorButtons: [LiveAnnotationColor: BarColorDotButton] = [:]
    private var drawUndoButton: BarIconButton!
    private var drawClearButton: BarIconButton!
    private var liveAnnotationState = LiveAnnotationBoardState()

    private var tooltipWindow: BarTooltipWindow?
    /// tooltip 当前是否在展示（用于点击切换后原地刷新文案）
    private var tooltipVisible = false

    /// 是否已经播过首次上屏入场动效（`dismiss()` 复位，下次唤起重新浮现）
    private var hasPresentedOnce = false
    /// 录制态两行（状态行 / 操作行）引用：阶段切换时给它们播柔美淡入
    private weak var recorderStatusRow: NSStackView?
    private weak var recorderActionsRow: NSStackView?
    /// 当前排入 contentStack 的全部控件（含被 `detachesHiddenViews` 脱离层级的隐藏控件）
    private var stackManagedViews: [NSView] = []

    // MARK: - 玻璃条弹簧形变状态（Dynamic Island 级液态玻璃伸缩）

    /// 玻璃条本体宽度（不含阴影留白）与「屏幕全局」视觉中心 X：两者由 display link 逐帧驱动
    ///
    /// 关键设计：玻璃条宽度由 `panelWidthConstraint` 显式给出，**与透明 `NSWindow` 的水平宽度彻底解耦**。
    /// 窗口可以比玻璃条宽得多（形变期间先一步扩成包容框），Auto Layout 再也不会在
    /// `layoutSubtreeIfNeeded()` 里把整窗硬扯到新宽度、把形变动画吞掉。
    private var currentVisualBarWidth: CGFloat = 360
    private var currentVisualCenterX: CGFloat = 0
    private var targetVisualBarWidth: CGFloat = 360
    private var targetVisualCenterX: CGFloat = 0
    /// 弹簧速度（单位：pt/s）：中途换目标时保留速度，形变方向可丝滑反转
    private var widthVelocity: CGFloat = 0
    private var centerXVelocity: CGFloat = 0
    /// 形变驱动（60/120Hz）：只在动画期间存在，收敛 / 拖拽 / dismiss 后立即 invalidate
    nonisolated(unsafe) private var morphDisplayLink: CADisplayLink?
    private var morphProxy: BarMorphLinkProxy?
    private var lastMorphTimestamp: CFTimeInterval = 0
    /// 目标窗口底边 Y（玻璃条底边 = windowY，窗口 origin.y = windowY - shadowMargin）
    private var morphTargetWindowY: CGFloat = 0

    /// 玻璃条宽度 / 水平中心：形变时逐帧改，无动画时与窗口严格等宽
    private var panelWidthConstraint: NSLayoutConstraint!
    private var panelCenterXConstraint: NSLayoutConstraint!

    init(options: RecordingOptions, callbacks: Callbacks) {
        let sizeSetting = AppCoordinatorShared.coordinator?.settings.toolbarSize ?? .regular
        let metrics = DesignTokens.Toolbar.Metrics.forSize(sizeSetting)
        self.metrics = metrics
        self.geom = BarGeometry(metrics)
        self.options = options
        self.callbacks = callbacks
        self.glassSurface = DesignTokens.Mat.fixedLightCrystalBlur(
            cornerRadius: metrics.cornerRadius,
            tintAlpha: 0.08
        )
        self.outerShadowView = OuterShadowView(
            spec: .toolbar,
            margin: Self.shadowMargin,
            cornerRadius: metrics.cornerRadius
        )
        let m = Self.shadowMargin
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: 420 + m * 2, height: metrics.height + m * 2),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        level = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue + 2)
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        appearance = NSAppearance(named: .aqua)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        isMovableByWindowBackground = false
        isReleasedWhenClosed = false
        sharingType = .none

        buildUI()
        rebuildStack(for: .preparing)
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    // MARK: - 公开状态更新

    func configure(options: RecordingOptions, callbacks: Callbacks) {
        let previousFormat = self.options.format
        self.options = options
        self.callbacks = callbacks
        syncOptionButtons()
        refreshSizeBadge(animated: false)
        // 外部改了格式时同步准备态专属控件的显隐（不重建栈，不打断格式切换动效）
        if previousFormat != options.format, case .preparing = phase {
            applyPreparingFormat(animated: false)
        }
    }

    func updateDualDisplayState(_ state: DualDisplayBarState, animated: Bool = true) {
        let wasDual = dualDisplayState.isDualDisplay
        let wasAvailable = dualDisplayState.isAvailable
        dualDisplayState = state

        if !state.isAvailable {
            displayModeButton.isHidden = true
        } else {
            let shouldAppearPop = !wasAvailable && displayModeButton.isHidden && animated && !DesignTokens.Motion.reduceMotion
            displayModeButton.isHidden = false
            if state.isDualDisplay {
                let title = state.displays.count >= 3 ? "双屏 ▾" : "双屏"
                displayModeButton.setTitle(title, animated: animated)
                displayModeButton.setActive(true, animated: animated)
            } else {
                displayModeButton.setTitle("单屏", animated: animated)
                displayModeButton.setActive(false, animated: animated)
            }
            if shouldAppearPop {
                BarMotion.appearPop(displayModeButton)
            }
        }

        formatSegment.setGIFDisabled(state.isDualDisplay)
        if state.isDualDisplay && options.format != .mp4 {
            options.format = .mp4
            if case .preparing = phase {
                applyPreparingFormat(animated: animated)
            }
        }

        if wasDual != state.isDualDisplay {
            if case .preparing = phase {
                // 准备态无需重排整栈，由下方 relayoutToFitCurrentContent 自适应尺寸
            } else {
                rebuildStack(for: phase)
            }
        }

        syncOptionButtons(animated: animated)
        refreshSizeBadge(animated: animated)
        if tooltipVisible {
            hideTooltip()
        }
        if case .preparing = phase {
            relayoutToFitCurrentContent(animated: animated)
        } else if wasDual != state.isDualDisplay {
            relayoutToFitCurrentContent(animated: animated)
        }
    }

    func updateSelectionSize(_ sizePoints: CGSize, backingScale: CGFloat) {
        self.selectionSizePoints = sizePoints
        self.backingScale = max(1, backingScale)
        refreshSizeBadge(animated: false)
        if case .preparing = phase {
            relayoutToFitCurrentContent()
        }
    }

    /// 尺寸徽章目标文案（格式名 + 目标像素）
    private func sizeBadgeText() -> String {
        if dualDisplayState.isDualDisplay,
           let w = dualDisplayState.dualCanvasWidth,
           let h = dualDisplayState.dualCanvasHeight {
            return "双屏 · \(w)×\(h)"
        }
        let px = RecordingGeometry.targetPixelSize(
            regionPoints: selectionSizePoints,
            backingScale: backingScale,
            options: options
        )
        return "\(options.format.displayName) · \(px.width)×\(px.height)"
    }

    /// 仅在文案真正变化时柔和交叉淡变：选区实时拖拽 / 阶段切换绝不跳字
    private func refreshSizeBadge(animated: Bool) {
        let text = sizeBadgeText()
        guard text != sizeBadgeLabel.stringValue else { return }
        if animated, !DesignTokens.Motion.reduceMotion, sizeBadgeLabel.window != nil,
           let labelLayer = sizeBadgeLabel.layer {
            let fade = CATransition()
            fade.type = .fade
            fade.duration = 0.16
            fade.timingFunction = DesignTokens.Motion.easeOutStrong
            labelLayer.add(fade, forKey: "badge.text.fade")
        }
        sizeBadgeLabel.stringValue = text
    }

    func updatePhase(_ newPhase: RecordingPhase, anchorGlobalRect: CGRect?, on screen: NSScreen?) {
        // 录制中 4Hz 进度刷新快路径：仅更新计时文案，位数变化时才触发测量与形变
        if case .recording = phase, case .recording(let elapsed) = newPhase {
            phase = newPhase
            let formatted = RecordingGeometry.formatDuration(elapsed)
            if formatted != lastDisplayedTimerText {
                let lengthChanged = formatted.count != lastDisplayedTimerText.count
                lastDisplayedTimerText = formatted
                timerLabel.stringValue = formatted
                if lengthChanged && abs(measuredBarSize().width - targetVisualBarWidth) >= 0.5 {
                    relayoutToFitCurrentContent(animated: true)
                }
            }
            return
        }
        let wasPreparing: Bool = {
            if case .preparing = phase { return true }
            return false
        }()
        let willBePreparing: Bool = {
            if case .preparing = newPhase { return true }
            return false
        }()
        let modeChanged = wasPreparing != willBePreparing
        phase = newPhase
        if modeChanged {
            hideTooltip()
            rebuildStack(for: newPhase)
        }
        syncLiveStateUI()
        if modeChanged, let anchorGlobalRect, let screen, !userMovedManually {
            // 阶段切换也走弹簧变形：绝不硬跳整栏宽度
            place(nearGlobalRect: anchorGlobalRect, on: screen, animated: true)
        } else if modeChanged {
            relayoutToFitCurrentContent(animated: true)
        } else if abs(measuredBarSize().width - targetVisualBarWidth) >= 0.5 {
            relayoutToFitCurrentContent(animated: true)
        }
        if wasPreparing, !willBePreparing {
            // 准备态 → 录制态：玻璃条收缩的同时叠加一次克制动感的 morphPulse，
            // 并把录制态的两行柔和淡入（避免「硬切」感）
            BarMotion.morphPulse(motionHost, scaleX: 0.96, scaleY: 0.94)
            if let row = recorderStatusRow { BarMotion.fadeIn(row, duration: 0.18) }
            if let row = recorderActionsRow { BarMotion.fadeIn(row, duration: 0.18) }
        }
    }

    func place(nearGlobalRect rect: CGRect, on screen: NSScreen, animated: Bool = false) {
        let barSize = measuredBarSize()
        let visible = screen.visibleFrame
        let gap: CGFloat = 14
        let margin: CGFloat = 10

        var x = max(visible.minX + margin, min(rect.midX - barSize.width / 2, visible.maxX - barSize.width - margin))

        let belowY = rect.minY - gap - barSize.height
        let aboveY = rect.maxY + gap
        let y: CGFloat
        if belowY >= visible.minY + margin {
            y = belowY
        } else if aboveY + barSize.height <= visible.maxY - margin {
            y = aboveY
        } else if rect.minX - gap - barSize.width >= visible.minX + margin {
            x = rect.minX - gap - barSize.width
            y = max(visible.minY + margin, min(rect.minY, visible.maxY - margin - barSize.height))
        } else if rect.maxX + gap + barSize.width <= visible.maxX - margin {
            x = rect.maxX + gap
            y = max(visible.minY + margin, min(rect.minY, visible.maxY - margin - barSize.height))
        } else {
            y = visible.minY + 24
        }

        let barCenterX = x + barSize.width / 2
        let isFirstPresent = !hasPresentedOnce
        hasPresentedOnce = true
        if isFirstPresent {
            // 首次上屏：落位后播一次轻盈弹簧浮现（opacity 0→1 / scale 0.93→1 / -5pt 上浮归位）
            alphaValue = 1
            applyVisualGeometry(
                barWidth: barSize.width,
                visualCenterX: barCenterX,
                windowY: y,
                animated: false
            )
            BarMotion.entrance(motionHost)
            return
        }

        // 首次之后的落位 / 阶段切换全部走同一套弹簧形变：绝不硬跳整栏宽度
        applyVisualGeometry(
            barWidth: barSize.width,
            visualCenterX: barCenterX,
            windowY: y,
            animated: animated
        )
    }

    func dismiss() {
        hideTooltip()
        // 形变驱动先停：否则残余的 display link 会在 orderOut 之后继续拉扯窗口几何
        stopBarMorph()
        recDotLayer.removeAllAnimations()
        // 声波胶囊归零放平：避免下次唤起时残留上一次的跳动高度
        recSystemAudioBadge?.reset()
        recMicBadge?.reset()
        // 下次唤起重新播一次入场浮现；残留的 transform / opacity 一律归零
        hasPresentedOnce = false
        lastDisplayedTimerText = ""
        BarMotion.reset(motionHost)
        alphaValue = 1
        orderOut(nil)
    }

    deinit {
        // display link 由视图 / run loop 持有；此处兜底失效，避免退出路径上残留 vsync 回调
        morphDisplayLink?.invalidate()
    }

    /// 接收录制器回传的实时音频电平（0.0...1.0），驱动控制条上的声波胶囊
    ///
    /// 只有 `.recording` 态才跳动；`.paused` / `.finalizing` / `.preparing` 一律放平归零——
    /// 否则暂停后会残留最后一帧的高柱，看起来像还在收音。
    func updateAudioLevels(system: Float, microphone: Float) {
        guard case .recording = phase else {
            recSystemAudioBadge?.updateLevel(0)
            recMicBadge?.updateLevel(0)
            return
        }
        recSystemAudioBadge?.updateLevel(system)
        recMicBadge?.updateLevel(microphone)
    }

    /// 同步录制期实时画板状态并驱动控制条弹簧展开/收起
    func updateLiveAnnotationState(_ state: LiveAnnotationBoardState, animated: Bool) {
        let wasDrawing = liveAnnotationState.isDrawingMode
        liveAnnotationState = state
        let visibilityChanged = syncLiveAnnotationUI(animated: animated)
        if tooltipVisible, wasDrawing != state.isDrawingMode {
            hideTooltip()
        }
        if visibilityChanged, recorderActionsRow != nil {
            relayoutToFitCurrentContent(animated: animated)
        }
    }

    // MARK: - UI 构建

    private func buildUI() {
        let m = Self.shadowMargin
        outerView.wantsLayer = true
        outerView.panelRootView = panelRoot
        outerView.onBackgroundDrag = { [weak self] delta in
            guard let self else { return }
            self.userMovedManually = true
            // 手动拖拽：立即停掉弹簧并把窗口收紧到当前视觉几何，否则 display link 会把刚拖到的位置拽回旧目标
            if self.morphDisplayLink != nil {
                self.applyInstantGeometry(
                    barWidth: self.currentVisualBarWidth,
                    visualCenterX: self.currentVisualCenterX,
                    windowY: self.frame.minY + Self.shadowMargin
                )
            }
            var origin = self.frame.origin
            origin.x += delta.x
            origin.y += delta.y
            self.setFrameOrigin(origin)
            // 窗口与玻璃条一起平移：视觉中心同步跟随（拖拽期间二者等宽、中心重合）
            self.currentVisualCenterX += delta.x
            self.targetVisualCenterX = self.currentVisualCenterX
            self.targetVisualBarWidth = self.currentVisualBarWidth
            self.morphTargetWindowY = self.frame.minY + Self.shadowMargin
            self.onVisualFrameChanged?(self.targetVisualFrameGlobal)
        }

        motionHost.wantsLayer = true
        motionHost.translatesAutoresizingMaskIntoConstraints = false
        outerView.addSubview(motionHost)

        outerShadowView.translatesAutoresizingMaskIntoConstraints = false
        motionHost.addSubview(outerShadowView)

        panelRoot.wantsLayer = true
        panelRoot.translatesAutoresizingMaskIntoConstraints = false
        motionHost.addSubview(panelRoot)

        let glassHost = glassSurface.hostView
        glassHost.translatesAutoresizingMaskIntoConstraints = false
        panelRoot.addSubview(glassHost)

        foregroundHost.wantsLayer = true
        foregroundHost.appearance = NSAppearance(named: .aqua)
        foregroundHost.translatesAutoresizingMaskIntoConstraints = false
        // 形变伸缩期间把内容物裁切在玻璃圆角内：内容绝不溢出玻璃边框（灵动岛同款裁切语汇）
        foregroundHost.layer?.masksToBounds = true
        foregroundHost.layer?.cornerRadius = metrics.cornerRadius
        foregroundHost.layer?.cornerCurve = .continuous
        panelRoot.addSubview(foregroundHost)

        contentStack.orientation = .horizontal
        contentStack.alignment = .centerY
        // 隐藏即脱离视图层级（与 ToolbarPanel 同源）：GIF / 视频 专属控件只切 isHidden，不再重建整栈
        contentStack.detachesHiddenViews = true
        // 组内间距/左右内边距与工具栏同一套度量（多 2pt 让相邻胶囊不粘连）
        contentStack.spacing = max(6, metrics.groupGap + 2)
        contentStack.edgeInsets = NSEdgeInsets(
            top: 0,
            left: metrics.paddingH,
            bottom: 0,
            right: metrics.paddingH
        )
        contentStack.translatesAutoresizingMaskIntoConstraints = false
        foregroundHost.addSubview(contentStack)

        // 玻璃条宽度只由这条 required 常量约束决定（不再死绑 motionHost.leading/trailing）：
        // 否则任何一次 `layoutSubtreeIfNeeded()` 都会被内容宽度反向撑开整窗，形变动画当场被吞
        panelCenterXConstraint = panelRoot.centerXAnchor.constraint(equalTo: motionHost.centerXAnchor)
        panelWidthConstraint = panelRoot.widthAnchor.constraint(equalToConstant: 360)

        NSLayoutConstraint.activate([
            motionHost.leadingAnchor.constraint(equalTo: outerView.leadingAnchor),
            motionHost.trailingAnchor.constraint(equalTo: outerView.trailingAnchor),
            motionHost.topAnchor.constraint(equalTo: outerView.topAnchor),
            motionHost.bottomAnchor.constraint(equalTo: outerView.bottomAnchor),

            // 阴影宿主紧贴玻璃条外扩 shadowMargin：panelRoot 每帧变形，双层阴影与挖空遮罩锁步跟随
            outerShadowView.leadingAnchor.constraint(equalTo: panelRoot.leadingAnchor, constant: -m),
            outerShadowView.trailingAnchor.constraint(equalTo: panelRoot.trailingAnchor, constant: m),
            outerShadowView.topAnchor.constraint(equalTo: panelRoot.topAnchor, constant: -m),
            outerShadowView.bottomAnchor.constraint(equalTo: panelRoot.bottomAnchor, constant: m),

            panelCenterXConstraint,
            panelWidthConstraint,
            panelRoot.topAnchor.constraint(equalTo: motionHost.topAnchor, constant: m),
            panelRoot.bottomAnchor.constraint(equalTo: motionHost.bottomAnchor, constant: -m),
            panelRoot.heightAnchor.constraint(equalToConstant: metrics.height),

            glassHost.leadingAnchor.constraint(equalTo: panelRoot.leadingAnchor),
            glassHost.trailingAnchor.constraint(equalTo: panelRoot.trailingAnchor),
            glassHost.topAnchor.constraint(equalTo: panelRoot.topAnchor),
            glassHost.bottomAnchor.constraint(equalTo: panelRoot.bottomAnchor),

            foregroundHost.leadingAnchor.constraint(equalTo: panelRoot.leadingAnchor),
            foregroundHost.trailingAnchor.constraint(equalTo: panelRoot.trailingAnchor),
            foregroundHost.topAnchor.constraint(equalTo: panelRoot.topAnchor),
            foregroundHost.bottomAnchor.constraint(equalTo: panelRoot.bottomAnchor),

            // 内容栈在玻璃内居中悬挂（不绑 required leading/trailing）：
            // 玻璃条可以比内容窄（形变途中），由 foregroundHost 的圆角裁切优雅兜住
            contentStack.centerXAnchor.constraint(equalTo: foregroundHost.centerXAnchor),
            contentStack.centerYAnchor.constraint(equalTo: foregroundHost.centerYAnchor),
        ])

        buildSubcontrols()
        contentView = outerView
    }

    private func buildSubcontrols() {
        // 格式分段切换器（GIF | 视频）：切换后重建准备态控件栈并同步尺寸徽章
        formatSegment = BarFormatSegment(geom: geom)
        formatSegment.onSelect = { [weak self] format in
            guard let self, self.options.format != format else { return }
            self.options.format = format
            // 关键：绝不在切格式时把 formatSegment 移出重建（那会当场杀掉刚启动的滑块弹簧），
            // 只切 MP4 / GIF 专属控件的 isHidden，再平滑变形玻璃条宽度。
            if case .preparing = self.phase {
                self.applyPreparingFormat(animated: true)
            } else {
                self.rebuildStack(for: self.phase)
            }
            self.refreshSizeBadge(animated: true)
            self.relayoutToFitCurrentContent(animated: true)
            self.callbacks.onOptionsChanged(self.options)
        }
        formatSegment.onDisabledGIFClick = { [weak self] in
            guard let self else { return }
            self.handleHover(true, target: self.formatSegment, text: "双屏录制仅支持 MP4（录完可在预览窗裁剪转 GIF）")
        }
        formatSegment.onHover = { [weak self] inside in
            guard let self else { return }
            let tip = self.dualDisplayState.isDualDisplay
                ? "双屏录制仅支持 MP4（录完可在预览窗裁剪转 GIF）"
                : "切换录制格式"
            self.handleHover(inside, target: self.formatSegment, text: tip)
        }

        displayModeButton = BarChipButton(title: "单屏", geom: geom, fixedWidth: nil) { [weak self] in
            self?.handleDisplayModeLeftTap()
        }
        displayModeButton.onRightTap = { [weak self] in
            self?.handleDisplayModeRightTap()
        }
        displayModeButton.onHover = { [weak self] inside in
            guard let self else { return }
            let tip: String
            if !self.dualDisplayState.isDualDisplay {
                tip = "切换到双屏同时录制"
            } else if self.dualDisplayState.displays.count >= 3 {
                tip = "点击选择录制哪两块屏幕或切回单屏"
            } else {
                tip = "左键切回单屏，右键交换两屏顺序"
            }
            self.handleHover(inside, target: self.displayModeButton, text: tip)
        }
        displayModeButton.isHidden = true

        // 尺寸徽章：干净浮在玻璃上的等宽文字（无灰底块，与工具栏同脉清透）
        let badge = NSView()
        badge.wantsLayer = true
        badge.layer?.backgroundColor = NSColor.clear.cgColor
        badge.translatesAutoresizingMaskIntoConstraints = false
        sizeBadgeLabel.font = DesignTokens.Font.monoDigit(11.5)
        sizeBadgeLabel.textColor = DesignTokens.label2
        sizeBadgeLabel.wantsLayer = true
        sizeBadgeLabel.translatesAutoresizingMaskIntoConstraints = false
        badge.addSubview(sizeBadgeLabel)
        NSLayoutConstraint.activate([
            badge.heightAnchor.constraint(equalToConstant: geom.pillHeight),
            sizeBadgeLabel.leadingAnchor.constraint(equalTo: badge.leadingAnchor, constant: 4),
            sizeBadgeLabel.trailingAnchor.constraint(equalTo: badge.trailingAnchor, constant: -4),
            sizeBadgeLabel.centerYAnchor.constraint(equalTo: badge.centerYAnchor),
        ])
        sizeBadgeContainer = badge

        fpsButton = BarChipButton(title: "60 fps", geom: geom, fixedWidth: 56, tabularDigits: true) { [weak self] in self?.cycleFPS() }
        fpsButton.onHover = { [weak self] inside in
            self?.handleHover(inside, target: self?.fpsButton, text: "切换录制帧率")
        }

        // 画质档位：高清 → 标准 → 轻量循环；轻量档会把大选区缩到最长边 1440px，
        // 尺寸徽章会当场变小（用户能看到「目标像素」实时下降）
        qualityButton = BarChipButton(title: options.quality.displayName, geom: geom, fixedWidth: 48) { [weak self] in
            guard let self else { return }
            self.options.quality = self.options.quality.next
            self.syncOptionButtons(animated: true)
            self.refreshSizeBadge(animated: true)
            self.relayoutToFitCurrentContent(animated: true)
            if self.tooltipVisible {
                self.handleHover(true, target: self.qualityButton, text: self.qualityTooltipText)
            }
            self.callbacks.onOptionsChanged(self.options)
        }
        qualityButton.onHover = { [weak self] inside in
            guard let self else { return }
            self.handleHover(inside, target: self.qualityButton, text: self.qualityTooltipText)
        }

        fpsSlider = BarFPSSlider(minFPS: 10, maxFPS: 24, initialFPS: options.effectiveFPS, height: geom.pillHeight)
        fpsSlider.onChange = { [weak self] fps in
            guard let self else { return }
            self.options.gifFPS = fps
            self.fpsReadoutLabel.stringValue = "\(fps) fps"
            self.handleHover(true, target: self.fpsSlider, text: "帧率 \(fps) fps")
        }
        fpsSlider.onCommit = { [weak self] fps in
            guard let self else { return }
            self.options.gifFPS = fps
            self.fpsReadoutLabel.stringValue = "\(fps) fps"
            self.callbacks.onOptionsChanged(self.options)
        }
        fpsSlider.onHover = { [weak self] inside in
            guard let self else { return }
            self.handleHover(inside, target: self.fpsSlider, text: "帧率 \(self.options.effectiveFPS) fps（10–24）")
        }

        fpsReadoutLabel.font = DesignTokens.Font.monoDigit(11.5)
        fpsReadoutLabel.textColor = DesignTokens.label1
        fpsReadoutLabel.alignment = .left
        fpsReadoutLabel.translatesAutoresizingMaskIntoConstraints = false
        fpsReadoutLabel.widthAnchor.constraint(equalToConstant: 44).isActive = true

        fpsSliderGroup = NSStackView(views: [fpsSlider, fpsReadoutLabel])
        fpsSliderGroup.orientation = .horizontal
        fpsSliderGroup.alignment = .centerY
        fpsSliderGroup.spacing = 6
        // 显式图层：GIF 专属组会被频繁隐藏/显示（detachesHiddenViews 会脱离层级），
        // 保证重新出现时的浮入动效有稳定的 layer 可用
        fpsSliderGroup.wantsLayer = true
        fpsSliderGroup.translatesAutoresizingMaskIntoConstraints = false

        systemAudioButton = BarToggleIconButton(
            onSymbol: "speaker.wave.2.fill",
            offSymbol: "speaker.slash",
            geom: geom,
            onTap: { [weak self] in
                guard let self else { return }
                self.options.captureSystemAudio.toggle()
                self.syncOptionButtons(animated: true)
                // tooltip 还在展示时立刻刷新文案，用户点完即看到状态变化
                if self.tooltipVisible {
                    self.handleHover(true, target: self.systemAudioButton, text: self.systemAudioTooltipText)
                }
                self.callbacks.onOptionsChanged(self.options)
            }
        )
        systemAudioButton.onHover = { [weak self] inside in
            guard let self else { return }
            self.handleHover(inside, target: self.systemAudioButton, text: self.systemAudioTooltipText)
        }

        micButton = BarToggleIconButton(
            onSymbol: "mic.fill",
            offSymbol: "mic.slash",
            geom: geom,
            onTap: { [weak self] in
                guard let self else { return }
                self.options.captureMicrophone.toggle()
                self.syncOptionButtons(animated: true)
                // tooltip 还在展示时立刻刷新文案，用户点完即看到状态变化
                if self.tooltipVisible {
                    self.handleHover(true, target: self.micButton, text: self.micTooltipText)
                }
                self.callbacks.onOptionsChanged(self.options)
            }
        )
        micButton.onHover = { [weak self] inside in
            guard let self else { return }
            self.handleHover(inside, target: self.micButton, text: self.micTooltipText)
        }

        gifScaleButton = BarChipButton(title: "1x 轻量", geom: geom, fixedWidth: 64) { [weak self] in
            guard let self else { return }
            self.options.gifScale1x.toggle()
            self.syncOptionButtons(animated: true)
            self.refreshSizeBadge(animated: true)
            // 文案变化可能撑宽胶囊：走同一套弹簧形变（宽度真没变时内部会无动画兜底）
            self.relayoutToFitCurrentContent(animated: true)
            self.callbacks.onOptionsChanged(self.options)
        }
        gifScaleButton.onHover = { [weak self] inside in
            guard let self else { return }
            self.handleHover(inside, target: self.gifScaleButton, text: self.options.gifScale1x ? "1x 逻辑像素（体积更小）" : "原始 Retina 像素（更清晰）")
        }

        cursorButton = BarToggleIconButton(
            onSymbol: "cursorarrow.motionlines",
            offSymbol: "cursorarrow",
            geom: geom,
            onTap: { [weak self] in
                guard let self else { return }
                self.options.showCursor.toggle()
                self.syncOptionButtons(animated: true)
                self.callbacks.onOptionsChanged(self.options)
            }
        )
        cursorButton.onHover = { [weak self] inside in
            guard let self else { return }
            self.handleHover(inside, target: self.cursorButton, text: self.options.showCursor ? "显示鼠标指针：开" : "显示鼠标指针：关")
        }

        // 演示增强两枚开关：与「显示指针」同款紧凑图标键，MP4 / GIF 均展示
        clickRippleButton = BarToggleIconButton(
            onSymbol: "cursorarrow.click.2",
            offSymbol: "cursorarrow.click",
            geom: geom,
            onTap: { [weak self] in
                guard let self else { return }
                self.options.showClickRipple.toggle()
                self.syncOptionButtons(animated: true)
                if self.tooltipVisible {
                    self.handleHover(true, target: self.clickRippleButton, text: self.clickRippleTooltipText)
                }
                self.callbacks.onOptionsChanged(self.options)
            }
        )
        clickRippleButton.onHover = { [weak self] inside in
            guard let self else { return }
            self.handleHover(inside, target: self.clickRippleButton, text: self.clickRippleTooltipText)
        }

        keystrokeHUDButton = BarToggleIconButton(
            onSymbol: "keyboard.fill",
            offSymbol: "keyboard",
            geom: geom,
            onTap: { [weak self] in
                guard let self else { return }
                self.options.showKeystrokeHUD.toggle()
                self.syncOptionButtons(animated: true)
                if self.tooltipVisible {
                    self.handleHover(true, target: self.keystrokeHUDButton, text: self.keystrokeHUDTooltipText)
                }
                self.callbacks.onOptionsChanged(self.options)
                // 开启时若没辅助功能权限：给一声引导，但绝不回滚开关、也不影响点击涟漪
                if self.options.showKeystrokeHUD, !AccessibilityPermission.isTrusted() {
                    self.callbacks.onKeystrokePermissionNeeded()
                }
            }
        )
        keystrokeHUDButton.onHover = { [weak self] inside in
            guard let self else { return }
            self.handleHover(inside, target: self.keystrokeHUDButton, text: self.keystrokeHUDTooltipText)
        }

        // 录前倒计时开关：0 ⇄ 3 秒（点开始录制后先倒数，期间可点击底层窗口做好准备）
        countdownButton = BarToggleIconButton(
            onSymbol: "timer",
            offSymbol: "timer",
            geom: geom,
            onTap: { [weak self] in
                guard let self else { return }
                self.options.countdownSeconds = self.options.countdownSeconds > 0 ? 0 : 3
                self.syncOptionButtons(animated: true)
                if self.tooltipVisible {
                    self.handleHover(true, target: self.countdownButton, text: self.countdownTooltipText)
                }
                self.callbacks.onOptionsChanged(self.options)
            }
        )
        countdownButton.onHover = { [weak self] inside in
            guard let self else { return }
            self.handleHover(inside, target: self.countdownButton, text: self.countdownTooltipText)
        }

        startButton = BarPrimaryActionButton(
            symbol: "record.circle.fill",
            title: "开始录制",
            tint: DesignTokens.statusError,
            geom: geom,
            onTap: { [weak self] in self?.callbacks.onStart() }
        )
        startButton.onHover = { [weak self] inside in
            self?.handleHover(inside, target: self?.startButton, text: "开始录制 (Return)")
        }

        prepCancelButton = BarIconButton(symbol: "xmark", geom: geom) { [weak self] in
            self?.callbacks.onCancel()
        }
        prepCancelButton.onHover = { [weak self] inside in
            self?.handleHover(inside, target: self?.prepCancelButton, text: "取消 (Esc)")
        }

        // 录制态控件
        recDotView.wantsLayer = true
        recDotView.translatesAutoresizingMaskIntoConstraints = false
        recDotView.widthAnchor.constraint(equalToConstant: 12).isActive = true
        recDotView.heightAnchor.constraint(equalToConstant: 12).isActive = true
        recDotLayer.bounds = CGRect(x: 0, y: 0, width: 8, height: 8)
        recDotLayer.position = CGPoint(x: 6, y: 6)
        recDotLayer.cornerRadius = 4
        recDotLayer.backgroundColor = DesignTokens.statusError.cgColor
        recDotView.layer?.addSublayer(recDotLayer)

        timerLabel.font = DesignTokens.Font.monoDigit(13)
        timerLabel.textColor = DesignTokens.label1

        stateTagLabel.font = .systemFont(ofSize: 11, weight: .medium)
        stateTagLabel.textColor = DesignTokens.label2
        stateTagLabel.wantsLayer = true

        // 录制中音频指示：实时声波胶囊，一眼确认收录了哪几路声音、哪一路正在收音
        recSystemAudioBadge = BarAudioActivityBadge(
            symbol: "speaker.wave.2.fill",
            tint: DesignTokens.accent,
            activeTooltip: "正在收录系统声音",
            pausedTooltip: "系统声音已暂停",
            geom: geom
        )
        recMicBadge = BarAudioActivityBadge(
            symbol: "mic.fill",
            tint: DesignTokens.statusOK,
            activeTooltip: "正在收录麦克风",
            pausedTooltip: "麦克风已暂停",
            geom: geom
        )
        recSystemAudioBadge.onHover = { [weak self] inside in
            guard let self else { return }
            self.handleHover(inside, target: self.recSystemAudioBadge, text: self.recSystemAudioBadge.tooltipText)
        }
        recMicBadge.onHover = { [weak self] inside in
            guard let self else { return }
            self.handleHover(inside, target: self.recMicBadge, text: self.recMicBadge.tooltipText)
        }
        recSystemAudioBadge.isHidden = true
        recMicBadge.isHidden = true
        let badgeViews: [NSView] = [recSystemAudioBadge, recMicBadge]
        recAudioRow = NSStackView(views: badgeViews)
        recAudioRow.orientation = .horizontal
        recAudioRow.alignment = .centerY
        recAudioRow.spacing = 6
        recAudioRow.translatesAutoresizingMaskIntoConstraints = false

        pauseButton = BarIconButton(symbol: "pause.fill", geom: geom) { [weak self] in
            self?.callbacks.onPauseToggle()
        }
        pauseButton.onHover = { [weak self] inside in
            guard let self else { return }
            let isPaused = {
                if case .paused = self.phase { return true }
                return false
            }()
            self.handleHover(inside, target: self.pauseButton, text: isPaused ? "继续录制 (⌥P)" : "暂停录制 (⌥P)")
        }

        stopButton = BarStopRecordButton(geom: geom) { [weak self] in
            self?.callbacks.onStop()
        }
        stopButton.onHover = { [weak self] inside in
            self?.handleHover(inside, target: self?.stopButton, text: "停止并保存 (⌘↵)")
        }

        recCancelButton = BarIconButton(symbol: "xmark", geom: geom) { [weak self] in
            self?.callbacks.onCancel()
        }
        recCancelButton.onHover = { [weak self] inside in
            self?.handleHover(inside, target: self?.recCancelButton, text: "放弃本次录制")
        }

        buildDrawSubcontrols()
    }

    private func buildDrawSubcontrols() {
        drawToggleButton = BarToggleIconButton(
            onSymbol: "pencil.tip.crop.circle.fill",
            offSymbol: "pencil.tip.crop.circle",
            geom: geom,
            onTap: { [weak self] in
                self?.callbacks.onToggleDrawMode()
            }
        )
        drawToggleButton.onHover = { [weak self] inside in
            guard let self else { return }
            let tip = self.liveAnnotationState.isDrawingMode ? "退出实时画板 (⌥D)" : "实时画板 (⌥D)"
            self.handleHover(inside, target: self.drawToggleButton, text: tip)
        }

        let toolSpecs: [(LiveAnnotationTool, String, String)] = [
            (.laser, "wand.and.rays", "激光笔 · 实时指示不留痕 (1)"),
            (.pen, "scribble.variable", "画笔 · 松手留痕 (2)"),
            (.arrow, "arrow.up.right", "箭头 · 松手留痕 (3)"),
            (.rect, "rectangle", "矩形 · 松手留痕 (4)"),
        ]
        var toolViews: [NSView] = []
        for (tool, symbol, tip) in toolSpecs {
            let btn = BarToggleIconButton(
                onSymbol: symbol,
                offSymbol: symbol,
                geom: geom,
                onTap: { [weak self] in
                    self?.callbacks.onSelectDrawTool(tool)
                }
            )
            btn.onHover = { [weak self] inside in
                self?.handleHover(inside, target: btn, text: tip)
            }
            drawToolButtons[tool] = btn
            toolViews.append(btn)
        }

        var colorViews: [NSView] = []
        for color in LiveAnnotationColor.allCases {
            let dot = BarColorDotButton(color: color, geom: geom) { [weak self] in
                self?.callbacks.onSelectDrawColor(color)
            }
            dot.onHover = { [weak self] inside in
                self?.handleHover(inside, target: dot, text: color.displayName)
            }
            drawColorButtons[color] = dot
            colorViews.append(dot)
        }
        let colorsStack = NSStackView(views: colorViews)
        colorsStack.orientation = .horizontal
        colorsStack.alignment = .centerY
        colorsStack.spacing = geom.dotGap
        colorsStack.edgeInsets = NSEdgeInsets(top: 0, left: 3, bottom: 0, right: 3)
        colorsStack.translatesAutoresizingMaskIntoConstraints = false

        drawUndoButton = BarIconButton(symbol: "arrow.uturn.backward", geom: geom) { [weak self] in
            self?.callbacks.onDrawUndo()
        }
        drawUndoButton.onHover = { [weak self] inside in
            self?.handleHover(inside, target: self?.drawUndoButton, text: "撤销笔迹 (⌘Z)")
        }

        drawClearButton = BarIconButton(symbol: "trash", geom: geom) { [weak self] in
            self?.callbacks.onDrawClear()
        }
        drawClearButton.onHover = { [weak self] inside in
            self?.handleHover(inside, target: self?.drawClearButton, text: "清屏 (⌥X)")
        }

        var groupViews: [NSView] = [makeSeparator()]
        groupViews.append(contentsOf: toolViews)
        groupViews.append(makeSeparator())
        groupViews.append(colorsStack)
        groupViews.append(makeSeparator())
        groupViews.append(drawUndoButton)
        groupViews.append(drawClearButton)
        groupViews.append(makeSeparator())

        drawToolsGroup = NSStackView(views: groupViews)
        drawToolsGroup.orientation = .horizontal
        drawToolsGroup.alignment = .centerY
        drawToolsGroup.spacing = 2
        drawToolsGroup.detachesHiddenViews = true
        drawToolsGroup.wantsLayer = true
        drawToolsGroup.translatesAutoresizingMaskIntoConstraints = false
        drawToolsGroup.isHidden = true
    }

    private func rebuildStack(for phase: RecordingPhase) {
        lastDisplayedTimerText = ""
        // `detachesHiddenViews` 下隐藏控件已脱离视图层级，但仍是 arrangedSubview：
        // 两者都要显式摘除，否则下次 addArrangedSubview 会重复排入
        var stale = stackManagedViews
        for view in contentStack.arrangedSubviews where !stale.contains(where: { $0 === view }) {
            stale.append(view)
        }
        for view in stale {
            contentStack.removeArrangedSubview(view)
            view.removeFromSuperview()
        }
        stackManagedViews.removeAll(keepingCapacity: true)

        func add(_ view: NSView) {
            contentStack.addArrangedSubview(view)
            stackManagedViews.append(view)
        }

        switch phase {
        case .preparing:
            add(formatSegment)
            add(displayModeButton)
            add(sizeBadgeContainer)
            add(makeSeparator())
            // MP4 专属：系统声与麦克风完全独立，可自由组合（无声 / 仅系统声 / 仅麦克风 / 两者）
            add(fpsButton)
            add(qualityButton)
            add(systemAudioButton)
            add(micButton)
            // GIF 专属：帧率滑杆 + 缩放画质
            add(fpsSliderGroup)
            add(gifScaleButton)
            add(cursorButton)
            // 演示增强（MP4 / GIF 同源支持）：点击涟漪 + 按键浮标，紧跟在指针开关之后
            add(clickRippleButton)
            add(keystrokeHUDButton)
            add(countdownButton)
            add(makeSeparator())
            add(startButton)
            add(prepCancelButton)
            // 准备态控件一次排全（含 MP4 / GIF 两套专属控件），后续切格式只切 isHidden，
            // 绝不把 formatSegment / 其它控件移出重建
            applyPreparingFormat(animated: false)
            syncOptionButtons()

        case .recording, .paused, .finalizing:
            recorderStatusRow = nil
            recorderActionsRow = nil
            var statusViews: [NSView] = [recDotView, timerLabel, stateTagLabel]
            if options.format == .mp4 {
                statusViews.append(recAudioRow)
            }
            let statusRow = NSStackView(views: statusViews)
            statusRow.orientation = .horizontal
            statusRow.alignment = .centerY
            statusRow.spacing = 6
            statusRow.edgeInsets = NSEdgeInsets(top: 0, left: 6, bottom: 0, right: 0)

            let sep = makeSeparator()

            var actionViews: [NSView] = []
            if options.format == .mp4 && !dualDisplayState.isDualDisplay {
                actionViews.append(drawToggleButton)
                actionViews.append(drawToolsGroup)
            }
            actionViews.append(contentsOf: [pauseButton, stopButton, recCancelButton])
            let actionsRow = NSStackView(views: actionViews)
            actionsRow.orientation = .horizontal
            actionsRow.alignment = .centerY
            actionsRow.spacing = 2
            actionsRow.detachesHiddenViews = true

            add(statusRow)
            add(sep)
            add(actionsRow)
            // 光学平衡：左接实心声波胶囊留 8pt，右接无底色透明暂停键（图标自带 ~11pt 内留白）仅留 2pt
            contentStack.setCustomSpacing(8, after: statusRow)
            contentStack.setCustomSpacing(2, after: sep)
            recorderStatusRow = statusRow
            recorderActionsRow = actionsRow
            syncLiveStateUI()
        }
    }

    /// 切换准备态里 MP4 / GIF 两套专属控件的可见性（不动共用控件、不重建栈）
    ///
    /// - `formatSegment` 的滑块弹簧在 `mouseUp` 里已自行启动，这里只把它的选中态改到位；
    /// - 新出现的那组控件播 0.18s 轻浮入，宽度形变交给 `relayoutToFitCurrentContent(animated:)`。
    private func applyPreparingFormat(animated: Bool) {
        let isVideo = options.format == .mp4
        let videoOnly: [NSView] = [
            fpsButton, qualityButton, systemAudioButton, micButton, clickRippleButton, keystrokeHUDButton,
        ]
        let gifOnly: [NSView] = [fpsSliderGroup, gifScaleButton]
        let appearing = isVideo ? videoOnly : gifOnly
        let disappearing = isVideo ? gifOnly : videoOnly
        let animateAppear = animated && !DesignTokens.Motion.reduceMotion

        formatSegment.setFormat(options.format, animated: animated)

        for view in disappearing where !view.isHidden {
            view.isHidden = true
        }
        for view in appearing where view.isHidden {
            view.isHidden = false
            if animateAppear { BarMotion.appearPop(view) }
        }
    }

    private func syncOptionButtons(animated: Bool = false) {
        let effectiveFPS = options.effectiveFPS(isDualDisplay: dualDisplayState.isDualDisplay)
        fpsButton.setTitle("\(effectiveFPS) fps", animated: animated)
        fpsSlider.setFPS(options.effectiveFPS)
        fpsReadoutLabel.stringValue = "\(options.effectiveFPS) fps"
        systemAudioButton.setOn(options.captureSystemAudio, animated: animated)
        micButton.setOn(options.captureMicrophone, animated: animated)
        gifScaleButton.setTitle(options.gifScale1x ? "1x 轻量" : "原画质", animated: animated)
        qualityButton.setTitle(options.quality.displayName, animated: animated)
        countdownButton.setOn(options.countdownSeconds > 0, animated: animated)
        cursorButton.setOn(options.showCursor, animated: animated)
        clickRippleButton.setOn(options.showClickRipple, animated: animated)
        keystrokeHUDButton.setOn(options.showKeystrokeHUD, animated: animated)
    }

    private var clickRippleTooltipText: String {
        options.showClickRipple ? "鼠标点击涟漪：开" : "鼠标点击涟漪：关"
    }

    private var qualityTooltipText: String {
        if dualDisplayState.isDualDisplay {
            switch options.quality {
            case .high: return "画质：高清（双屏 ≤3840px 高码率）"
            case .standard: return "画质：标准（双屏 ≤2560px）"
            case .compact: return "画质：轻量（双屏 ≤1920px 小体积）"
            }
        }
        switch options.quality {
        case .high: return "画质：高清（原画质高码率）"
        case .standard: return "画质：标准（清晰与体积平衡）"
        case .compact: return "画质：轻量（≤1440px 小体积）"
        }
    }

    private var countdownTooltipText: String {
        options.countdownSeconds > 0 ? "录前倒计时 3 秒：开" : "录前倒计时 3 秒：关"
    }

    private var keystrokeHUDTooltipText: String {
        options.showKeystrokeHUD ? "按键浮标（仅快捷键）：开" : "按键浮标（仅快捷键）：关"
    }

    private var systemAudioTooltipText: String {
        options.captureSystemAudio ? "收录系统声音：已开启" : "收录系统声音：已关闭"
    }

    private var micTooltipText: String {
        options.captureMicrophone ? "收录麦克风：已开启" : "收录麦克风：已关闭"
    }

    /// 录制态音频指示：仅 mp4 且对应开关开启时展示，关闭隐藏；两路都关时整行隐藏不留空隙
    private func syncRecAudioIndicators() {
        let isVideo = options.format == .mp4
        let showSystem = isVideo && options.captureSystemAudio
        let showMic = isVideo && options.captureMicrophone
        recSystemAudioBadge?.isHidden = !showSystem
        recMicBadge?.isHidden = !showMic
        recAudioRow?.isHidden = !showSystem && !showMic
        if !showSystem { recSystemAudioBadge?.updateLevel(0) }
        if !showMic { recMicBadge?.updateLevel(0) }
    }

    /// 声波胶囊跟随录制阶段：仅录制态跳动，暂停/导出/准备态全部放平
    private func syncAudioBadgePhase(paused: Bool) {
        recSystemAudioBadge?.setPaused(paused)
        recMicBadge?.setPaused(paused)
    }

    private func syncLiveStateUI() {
        syncRecAudioIndicators()
        switch phase {
        case .preparing:
            recDotLayer.removeAllAnimations()
            syncAudioBadgePhase(paused: true)
        case .recording(let elapsed):
            let formatted = RecordingGeometry.formatDuration(elapsed)
            lastDisplayedTimerText = formatted
            timerLabel.stringValue = formatted
            setStateTag(dualDisplayState.isDualDisplay ? "双屏" : options.format.displayName)
            drawToggleButton.isEnabled = !dualDisplayState.isDualDisplay
            pauseButton.setSymbol("pause.fill", animated: true)
            pauseButton.isEnabled = true
            stopButton.isEnabled = true
            recCancelButton.isEnabled = true
            syncAudioBadgePhase(paused: false)
            updateDotAnimation(paused: false)
            _ = syncLiveAnnotationUI(animated: false)
        case .paused(let elapsed):
            let formatted = RecordingGeometry.formatDuration(elapsed)
            lastDisplayedTimerText = formatted
            timerLabel.stringValue = formatted
            setStateTag("已暂停")
            drawToggleButton.isEnabled = false
            pauseButton.setSymbol("play.fill", animated: true)
            pauseButton.isEnabled = true
            stopButton.isEnabled = true
            recCancelButton.isEnabled = true
            syncAudioBadgePhase(paused: true)
            recSystemAudioBadge?.updateLevel(0)
            recMicBadge?.updateLevel(0)
            updateDotAnimation(paused: true)
            _ = syncLiveAnnotationUI(animated: false)
        case .finalizing:
            setStateTag("正在导出…")
            drawToggleButton.isEnabled = false
            pauseButton.isEnabled = false
            stopButton.isEnabled = false
            recCancelButton.isEnabled = false
            syncAudioBadgePhase(paused: true)
            recSystemAudioBadge?.updateLevel(0)
            recMicBadge?.updateLevel(0)
            updateDotAnimation(paused: true)
            _ = syncLiveAnnotationUI(animated: false)
        }
    }

    @discardableResult
    private func syncLiveAnnotationUI(animated: Bool) -> Bool {
        let isRecordingActive: Bool = {
            if case .recording = phase { return true }
            return false
        }()
        let showTools = options.format == .mp4 && !dualDisplayState.isDualDisplay && isRecordingActive && liveAnnotationState.isDrawingMode
        drawToggleButton.setOn(showTools, animated: animated)
        for (tool, btn) in drawToolButtons {
            btn.setOn(tool == liveAnnotationState.selectedTool, animated: animated)
        }
        for (color, dot) in drawColorButtons {
            dot.setSelected(color == liveAnnotationState.selectedColor, animated: animated)
        }
        drawUndoButton.isEnabled = liveAnnotationState.hasStrokes
        drawClearButton.isEnabled = liveAnnotationState.hasStrokes

        let shouldHide = !showTools
        guard drawToolsGroup.isHidden != shouldHide else { return false }
        drawToolsGroup.isHidden = shouldHide
        if !shouldHide, animated, !DesignTokens.Motion.reduceMotion {
            BarMotion.appearPop(drawToolsGroup)
        }
        return true
    }

    /// 状态标签文案（MP4 ↔ 已暂停 ↔ 正在导出…）：仅在真正变化时 0.15s 淡变
    private func setStateTag(_ text: String) {
        guard stateTagLabel.stringValue != text else { return }
        if !DesignTokens.Motion.reduceMotion, stateTagLabel.window != nil, let labelLayer = stateTagLabel.layer {
            let fade = CATransition()
            fade.type = .fade
            fade.duration = 0.15
            fade.timingFunction = DesignTokens.Motion.easeOutStrong
            labelLayer.add(fade, forKey: "stateTag.fade")
        }
        stateTagLabel.stringValue = text
    }

    private func updateDotAnimation(paused: Bool) {
        recDotLayer.removeAllAnimations()
        recDotLayer.backgroundColor = (paused ? DesignTokens.statusWarn : DesignTokens.statusError).cgColor
        recDotLayer.opacity = 1.0
    }

    private func cycleFPS() {
        if dualDisplayState.isDualDisplay {
            options.dualDisplayMP4FPS = (options.dualDisplayMP4FPS == 60) ? 30 : 60
        } else {
            switch options.format {
            case .mp4:
                options.mp4FPS = (options.mp4FPS == 60) ? 30 : 60
            case .gif:
                switch options.gifFPS {
                case 10: options.gifFPS = 15
                case 15: options.gifFPS = 24
                default: options.gifFPS = 10
                }
            }
        }
        syncOptionButtons(animated: true)
        callbacks.onOptionsChanged(options)
    }

    private func handleDisplayModeLeftTap() {
        guard dualDisplayState.isAvailable else { return }
        if !dualDisplayState.isDualDisplay {
            callbacks.onToggleDualDisplay()
        } else if dualDisplayState.displays.count >= 3 {
            showDualDisplayMenu()
        } else {
            callbacks.onToggleDualDisplay()
        }
    }

    private func handleDisplayModeRightTap() {
        guard dualDisplayState.isAvailable, dualDisplayState.isDualDisplay else { return }
        showDualDisplayMenu()
    }

    private func showDualDisplayMenu() {
        hideTooltip()
        let menu = NSMenu(title: "双屏录制")
        if dualDisplayState.displays.count >= 3 {
            for display in dualDisplayState.displays {
                let item = NSMenuItem(
                    title: "\(display.name)（\(display.resolutionText)）",
                    action: #selector(handlePickDisplayMenuItem(_:)),
                    keyEquivalent: ""
                )
                item.target = self
                item.state = display.isSelected ? .on : .off
                item.representedObject = NSNumber(value: UInt32(display.displayID))
                menu.addItem(item)
            }
            menu.addItem(NSMenuItem.separator())
        }

        let swapItem = NSMenuItem(
            title: "交换两屏顺序",
            action: #selector(handleSwapDualOrderMenuItem(_:)),
            keyEquivalent: ""
        )
        swapItem.target = self
        swapItem.state = dualDisplayState.isSwappedOrder ? .on : .off
        menu.addItem(swapItem)

        let backToSingleItem = NSMenuItem(
            title: "切回单屏区域录制",
            action: #selector(handleSwitchToSingleMenuItem(_:)),
            keyEquivalent: ""
        )
        backToSingleItem.target = self
        menu.addItem(backToSingleItem)

        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: -4), in: displayModeButton)
    }

    @objc private func handlePickDisplayMenuItem(_ sender: NSMenuItem) {
        guard let num = sender.representedObject as? NSNumber else { return }
        let clickedID = CGDirectDisplayID(num.uint32Value)
        let displays = dualDisplayState.displays
        if displays.first(where: { $0.displayID == clickedID })?.isSelected == true {
            return
        }
        let keptID = displays.first(where: { $0.isSelected && $0.isMain })?.displayID
            ?? displays.first(where: { $0.isSelected })?.displayID
        guard let keptID, keptID != clickedID else { return }
        callbacks.onSelectDisplayPair([keptID, clickedID])
    }

    @objc private func handleSwapDualOrderMenuItem(_ sender: NSMenuItem) {
        callbacks.onToggleSwapDualOrder()
    }

    @objc private func handleSwitchToSingleMenuItem(_ sender: NSMenuItem) {
        callbacks.onToggleDualDisplay()
    }

    private func makeSeparator() -> NSView {
        let sep = BarHairlineView()
        sep.translatesAutoresizingMaskIntoConstraints = false
        sep.widthAnchor.constraint(equalToConstant: 1.0).isActive = true
        sep.heightAnchor.constraint(equalToConstant: metrics.separatorHeight).isActive = true
        return sep
    }

    // MARK: - 测量（无副作用）

    /// 只量 `contentStack` 自身的拟合宽度
    ///
    /// 绝不调用 `contentView?.layoutSubtreeIfNeeded()`：那会让 AppKit 当场按内容宽度
    /// 把整窗硬扯开（旧实现里形变动画因此一次都跑不起来）。
    private func measuredBarSize() -> CGSize {
        contentStack.layoutSubtreeIfNeeded()
        let fit = contentStack.fittingSize
        return CGSize(width: ceil(max(180, fit.width)), height: metrics.height)
    }

    /// 按当前内容重新拟合玻璃条宽度（中心保持不动）；`animated` 决定弹簧形变还是硬跟
    private func relayoutToFitCurrentContent(animated: Bool = false) {
        let barSize = measuredBarSize()
        let m = Self.shadowMargin
        // 形变进行中：以「当前视觉中心」为锚点继续长/缩，绝因调用时机不同而横跳
        var centerX = morphDisplayLink == nil ? frame.midX : currentVisualCenterX
        if let visible = (screen ?? NSScreen.main)?.visibleFrame {
            let half = barSize.width / 2
            let minCenter = visible.minX + 8 + half
            let maxCenter = visible.maxX - 8 - half
            centerX = minCenter > maxCenter ? visible.midX : max(minCenter, min(centerX, maxCenter))
        }
        // 玻璃条底边在屏幕上的位置 = 窗口 origin（窗口上下各留 shadowMargin）
        applyVisualGeometry(
            barWidth: barSize.width,
            visualCenterX: centerX,
            windowY: frame.minY + m,
            animated: animated
        )
    }

    // MARK: - 液态玻璃弹簧形变引擎（60/120Hz · 真实速度延续 · 中途可打断）

    /// 统一视觉几何应用器：窗口几何 / 玻璃条宽度 / 视觉中心在一次调用里对齐
    private func applyVisualGeometry(
        barWidth: CGFloat,
        visualCenterX: CGFloat,
        windowY: CGFloat,
        animated: Bool
    ) {
        guard animated, !DesignTokens.Motion.reduceMotion, hasPresentedOnce else {
            applyInstantGeometry(barWidth: barWidth, visualCenterX: visualCenterX, windowY: windowY)
            return
        }
        let m = Self.shadowMargin
        // 目标与当前几乎重合（< 0.5pt）：无动画兜底，不为半根头发丝起 display link
        if abs(barWidth - currentVisualBarWidth) < 0.5,
           abs(visualCenterX - currentVisualCenterX) < 0.5,
           abs(windowY - (frame.minY + m)) < 0.5 {
            applyInstantGeometry(barWidth: barWidth, visualCenterX: visualCenterX, windowY: windowY)
            return
        }

        morphTargetWindowY = windowY
        // 弹簧会轻微超调（中心也可能小幅冲过目标），两侧各留 16pt 透明余量：
        // 极端快速连点时玻璃条也不会被窗口边缘裁掉一层阴影
        let overshoot: CGFloat = 16
        let unionMinX = (min(
            currentVisualCenterX - currentVisualBarWidth / 2,
            visualCenterX - barWidth / 2
        ) - m - overshoot).rounded(.down)
        let unionMaxX = (max(
            currentVisualCenterX + currentVisualBarWidth / 2,
            visualCenterX + barWidth / 2
        ) + m + overshoot).rounded(.up)
        let unionFrame = CGRect(
            x: unionMinX,
            y: (windowY - m).rounded(),
            width: unionMaxX - unionMinX,
            height: metrics.height + m * 2
        )

        // 1) 透明窗口先一步扩成包容框（display: false 不闪）：窗口宽度变化与玻璃条彻底解耦
        if frame != unionFrame { setFrame(unionFrame, display: false) }
        // 2) 立刻按「当前视觉宽度 / 当前视觉中心」锁住玻璃条：屏幕像素 0 跳动
        panelWidthConstraint.constant = currentVisualBarWidth
        panelCenterXConstraint.constant = currentVisualCenterX - unionFrame.midX
        contentView?.layoutSubtreeIfNeeded()
        outerShadowView.refreshGeometry()

        // 3) 换目标并启动 display link（已在跑则只换目标 ⇒ 速度自然延续，形变可随时反向）
        targetVisualBarWidth = barWidth
        targetVisualCenterX = visualCenterX
        startBarMorph()
        onVisualFrameChanged?(targetVisualFrameGlobal)
    }

    /// 无动画路径：窗口与玻璃条严格等宽（barWidth + shadowMargin × 2）硬跟，零拖影
    private func applyInstantGeometry(barWidth: CGFloat, visualCenterX: CGFloat, windowY: CGFloat) {
        stopBarMorph()
        widthVelocity = 0
        centerXVelocity = 0
        currentVisualBarWidth = barWidth
        currentVisualCenterX = visualCenterX
        targetVisualBarWidth = barWidth
        targetVisualCenterX = visualCenterX
        morphTargetWindowY = windowY
        panelWidthConstraint.constant = barWidth
        panelCenterXConstraint.constant = 0

        let m = Self.shadowMargin
        let target = CGRect(
            x: (visualCenterX - barWidth / 2 - m).rounded(),
            y: (windowY - m).rounded(),
            width: barWidth + m * 2,
            height: metrics.height + m * 2
        )
        if frame != target { setFrame(target, display: true) }
        contentView?.layoutSubtreeIfNeeded()
        outerShadowView.refreshGeometry()
        onVisualFrameChanged?(targetVisualFrameGlobal)
    }

    private func startBarMorph() {
        guard morphDisplayLink == nil else { return }
        lastMorphTimestamp = 0
        let proxy = BarMorphLinkProxy()
        proxy.owner = self
        morphProxy = proxy
        let link = motionHost.displayLink(target: proxy, selector: #selector(BarMorphLinkProxy.step(_:)))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
        link.add(to: .main, forMode: .common)
        morphDisplayLink = link
    }

    private func stopBarMorph() {
        morphDisplayLink?.invalidate()
        morphDisplayLink = nil
        morphProxy = nil
        lastMorphTimestamp = 0
    }

    /// 每帧推进一次弹簧积分（显式半隐式欧拉：先积分速度，再用新速度积分位置）
    fileprivate func stepBarMorph(_ link: CADisplayLink) {
        let dt: CGFloat
        if lastMorphTimestamp <= 0 {
            dt = 1.0 / 120.0
        } else {
            dt = min(1.0 / 30.0, max(1.0 / 240.0, CGFloat(link.timestamp - lastMorphTimestamp)))
        }
        lastMorphTimestamp = link.timestamp

        // stiffness 380 / damping 30：轻微灵动回弹、~0.28s 利落收束（与 BarMotion 同源苹果味）
        let stiffness: CGFloat = 380
        let damping: CGFloat = 30

        widthVelocity += (stiffness * (targetVisualBarWidth - currentVisualBarWidth)
            - damping * widthVelocity) * dt
        currentVisualBarWidth = max(120, currentVisualBarWidth + widthVelocity * dt)

        if abs(targetVisualCenterX - currentVisualCenterX) > 0.01 || abs(centerXVelocity) > 0.01 {
            centerXVelocity += (stiffness * (targetVisualCenterX - currentVisualCenterX)
                - damping * centerXVelocity) * dt
            currentVisualCenterX += centerXVelocity * dt
        } else {
            currentVisualCenterX = targetVisualCenterX
            centerXVelocity = 0
        }

        // 约束与阴影逐帧落地：玻璃本体 / 圆角裁切层 / 双层光学阴影同一帧一起变形
        panelWidthConstraint.constant = currentVisualBarWidth
        panelCenterXConstraint.constant = currentVisualCenterX - frame.midX
        contentView?.layoutSubtreeIfNeeded()
        outerShadowView.refreshGeometry()

        // 位置与速度都进死区才收尾，否则 120Hz 下会永远剩一丝亚像素抖动
        if abs(targetVisualBarWidth - currentVisualBarWidth) < 0.25,
           abs(widthVelocity) < 3,
           abs(targetVisualCenterX - currentVisualCenterX) < 0.25,
           abs(centerXVelocity) < 3 {
            finishBarMorph()
        }
    }

    /// 收尾：停 link → 窗口收紧到精确几何 → 约束归位（顺序不可交换，换了一帧就会 1px 抖）
    private func finishBarMorph() {
        stopBarMorph()
        widthVelocity = 0
        centerXVelocity = 0
        currentVisualBarWidth = targetVisualBarWidth
        currentVisualCenterX = targetVisualCenterX

        let m = Self.shadowMargin
        let tight = CGRect(
            x: (targetVisualCenterX - targetVisualBarWidth / 2 - m).rounded(),
            y: (morphTargetWindowY - m).rounded(),
            width: targetVisualBarWidth + m * 2,
            height: metrics.height + m * 2
        )
        if frame != tight { setFrame(tight, display: false) }
        panelCenterXConstraint.constant = 0
        panelWidthConstraint.constant = targetVisualBarWidth
        contentView?.layoutSubtreeIfNeeded()
        outerShadowView.refreshGeometry()
    }

    private func handleHover(_ inside: Bool, target: NSView?, text: String) {
        if inside, let target {
            if tooltipWindow == nil { tooltipWindow = BarTooltipWindow() }
            let localRect = target.convert(target.bounds, to: nil)
            let globalRect = convertToScreen(localRect)
            tooltipWindow?.show(text: text, aboveGlobalRect: globalRect)
            tooltipVisible = true
        } else {
            hideTooltip()
        }
    }

    /// 收起悬停 tooltip（录前倒计时开始时由 OverlayController 调用，避免浮窗残留）
    func hideTooltip() {
        tooltipVisible = false
        tooltipWindow?.hideNow()
    }
}

/// `CADisplayLink` 的弱引用蹦床
///
/// `CADisplayLink` 会**强持有** target：直接把 `self`（NSPanel）当 target 会形成
/// 「窗口 ↔ display link」循环引用，窗口永远释放不掉。用一层弱引用代理打断它，
/// 同时让每帧回调仍然落在主线程 / 主 actor 上。
@MainActor
private final class BarMorphLinkProxy: NSObject {
    weak var owner: RecordingControlBar?

    @objc fileprivate func step(_ link: CADisplayLink) {
        owner?.stepBarMorph(link)
    }
}

// MARK: - 动效原语（与 ToolbarPanel 的 IslandMotion / playSelectPop 同源弹簧参数）
///
/// 全部作用在「子视图 layer」上：绝不对 `NSWindow.contentView.layer` 施加 transform
/// （那会被 AppKit 的结构变更 / 布局周期性覆写，也拿不到 presentation 起点）。
@MainActor
private enum BarMotion {
    static func makeTransform(
        scaleX: CGFloat,
        scaleY: CGFloat,
        translateY: CGFloat,
        in bounds: CGRect
    ) -> CATransform3D {
        var t = CATransform3DIdentity
        t = CATransform3DTranslate(t, 0, translateY, 0)
        t = CATransform3DTranslate(t, bounds.midX, bounds.midY, 0)
        t = CATransform3DScale(t, scaleX, scaleY, 1)
        t = CATransform3DTranslate(t, -bounds.midX, -bounds.midY, 0)
        return t
    }

    static func reset(_ host: NSView) {
        guard let layer = host.layer else { return }
        layer.removeAllAnimations()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.transform = CATransform3DIdentity
        layer.opacity = 1
        CATransaction.commit()
    }

    /// 首次上屏：轻盈弹簧浮现（opacity 0→1 / scale 0.93→1.0 / translateY -5pt→0）
    static func entrance(_ host: NSView) {
        guard !DesignTokens.Motion.reduceMotion, let layer = host.layer else { return }
        let b = host.bounds
        guard b.width > 0, b.height > 0 else { return }
        layer.removeAnimation(forKey: "entranceScale")
        layer.removeAnimation(forKey: "entranceFade")
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.opacity = 1
        layer.transform = CATransform3DIdentity
        CATransaction.commit()

        let start = makeTransform(scaleX: 0.93, scaleY: 0.93, translateY: -5, in: b)
        let spring = CASpringAnimation(keyPath: "transform")
        spring.fromValue = NSValue(caTransform3D: start)
        spring.toValue = NSValue(caTransform3D: CATransform3DIdentity)
        spring.stiffness = 380
        spring.damping = 26
        spring.mass = 0.85
        spring.duration = 0.22
        layer.add(spring, forKey: "entranceScale")

        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 0.0
        fade.toValue = 1.0
        fade.duration = 0.2
        fade.timingFunction = DesignTokens.Motion.springTimingFunction
        layer.add(fade, forKey: "entranceFade")
    }

    /// 阶段切换：克制的整体 morphPulse（仅视觉层，不动布局）
    static func morphPulse(_ host: NSView, scaleX: CGFloat, scaleY: CGFloat) {
        guard !DesignTokens.Motion.reduceMotion, let layer = host.layer else { return }
        let b = host.bounds
        guard b.width > 0, b.height > 0 else { return }
        let start = makeTransform(scaleX: scaleX, scaleY: scaleY, translateY: 0, in: b)
        let spring = CASpringAnimation(keyPath: "transform")
        spring.fromValue = NSValue(caTransform3D: start)
        spring.toValue = NSValue(caTransform3D: CATransform3DIdentity)
        spring.stiffness = 420
        spring.damping = 28
        spring.mass = 0.82
        spring.duration = spring.settlingDuration
        layer.add(spring, forKey: "morphPulse")
    }

    /// 新控件浮入：0.18s 柔和淡入 + 轻微弹簧回弹（居中锚点）
    static func appearPop(_ view: NSView) {
        guard !DesignTokens.Motion.reduceMotion, let layer = view.layer else { return }
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 0.0
        fade.toValue = 1.0
        fade.duration = 0.18
        fade.timingFunction = DesignTokens.Motion.easeOutStrong
        layer.add(fade, forKey: "appearFade")

        let b = view.bounds
        guard b.width > 0, b.height > 0 else { return }
        let start = makeTransform(scaleX: 0.88, scaleY: 0.88, translateY: 0, in: b)
        let spring = CASpringAnimation(keyPath: "transform")
        spring.fromValue = NSValue(caTransform3D: start)
        spring.toValue = NSValue(caTransform3D: CATransform3DIdentity)
        spring.stiffness = 420
        spring.damping = 30
        spring.mass = 0.8
        spring.duration = min(spring.settlingDuration, 0.26)
        layer.add(spring, forKey: "appearPop")
    }

    /// 容器柔美淡入（录制态 statusRow / actionsRow）
    static func fadeIn(_ view: NSView, duration: TimeInterval = 0.18) {
        guard !DesignTokens.Motion.reduceMotion, let layer = view.layer else { return }
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 0.0
        fade.toValue = 1.0
        fade.duration = duration
        fade.timingFunction = DesignTokens.Motion.easeOutStrong
        layer.add(fade, forKey: "fadeIn")
    }

    /// 弹簧微弹（图标点按 / 状态图标切换）：从 peak 弹回 1.0，自然越过再收敛
    static func springPop(_ view: NSView, peak: CGFloat, stiffness: CGFloat = 460, damping: CGFloat = 22) {
        guard !DesignTokens.Motion.reduceMotion, let layer = view.layer else { return }
        let b = view.bounds
        guard b.width > 0, b.height > 0 else { return }
        let start = makeTransform(scaleX: peak, scaleY: peak, translateY: 0, in: b)
        let spring = CASpringAnimation(keyPath: "transform")
        spring.fromValue = NSValue(caTransform3D: start)
        spring.toValue = NSValue(caTransform3D: CATransform3DIdentity)
        spring.stiffness = stiffness
        spring.damping = damping
        spring.mass = 0.8
        spring.duration = min(spring.settlingDuration, 0.34)
        layer.add(spring, forKey: "springPop")
    }

    /// 文案 / 图标换字：柔和交叉淡变
    static func fade(_ view: NSView, duration: TimeInterval = 0.14, key: String = "contentFade") {
        guard !DesignTokens.Motion.reduceMotion, view.window != nil, let layer = view.layer else { return }
        let t = CATransition()
        t.type = .fade
        t.duration = duration
        t.timingFunction = DesignTokens.Motion.easeOutStrong
        layer.add(t, forKey: key)
    }
}

// MARK: - 宿主外框（留白穿透 + 背景拖拽移动控制栏）

@MainActor
private final class BarOuterView: NSView {
    weak var panelRootView: NSView?
    var onBackgroundDrag: ((CGPoint) -> Void)?
    private var draggingBar = false
    private var lastScreenPoint: CGPoint = .zero

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let panel = panelRootView else { return super.hitTest(point) }
        let local = convert(point, from: superview)
        // 只命中玻璃条本体：形变期间 / 拖拽后透明扩容窗口的外部留白 100% 透传鼠标
        let barRect = panel.convert(panel.bounds, to: self)
        return barRect.contains(local) ? super.hitTest(point) : nil
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        draggingBar = true
        lastScreenPoint = NSEvent.mouseLocation
    }

    override func mouseDragged(with event: NSEvent) {
        guard draggingBar else { return }
        let now = NSEvent.mouseLocation
        let delta = CGPoint(x: now.x - lastScreenPoint.x, y: now.y - lastScreenPoint.y)
        lastScreenPoint = now
        onBackgroundDrag?(delta)
    }

    override func mouseUp(with event: NSEvent) {
        draggingBar = false
    }
}

// MARK: - 子控件（对齐 ToolbarPanel 视觉质感）

/// 录制控制栏内部控件的统一几何基准（全部由 `DesignTokens.Toolbar.Metrics` 派生）
///
/// 与 ToolbarPanel 的 TBStyle 同源：所有胶囊/按钮共享同一条视觉高度基准线
/// （`pillHeight`）与同心圆角（`innerRadius`）——玻璃面上不再出现高低参差的色块。
private struct BarGeometry {
    /// 命中区边长（= 工具栏按钮边长 `metrics.buttonSide`）
    let buttonSide: CGFloat
    /// 视觉本体高：命中区四周内缩 2pt，刚好等于 ToolbarPanel backdropLayer 的高
    let pillHeight: CGFloat
    /// 同心内圆角
    let innerRadius: CGFloat
    /// 基准图标字号
    let iconPointSize: CGFloat
    /// 色点直径与间距
    let dotSide: CGFloat
    let dotGap: CGFloat

    init(_ metrics: DesignTokens.Toolbar.Metrics) {
        buttonSide = metrics.buttonSide
        pillHeight = metrics.buttonSide - 4
        innerRadius = metrics.innerPillRadius
        iconPointSize = metrics.iconPointSize
        dotSide = metrics.dotSide
        dotGap = metrics.dotGap
    }
}

/// 明暗自适应组间分隔线：避免在未加入 `.aqua` 父视图前求值 `DesignTokens.hair.cgColor`，
/// 导致深色系统下在浅色玻璃上画出隐身白线。
@MainActor
private final class BarHairlineView: NSView {
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 0.5
        refreshColor()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func viewDidMoveToSuperview() {
        super.viewDidMoveToSuperview()
        refreshColor()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshColor()
    }

    private func refreshColor() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let color: NSColor = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
                ? NSColor.white.withAlphaComponent(0.16)
                : NSColor.black.withAlphaComponent(0.14)
            layer?.backgroundColor = color.cgColor
        }
    }
}

@MainActor
private final class BarIconButton: NSView {
    private let iconView = NSImageView()
    private let onTap: () -> Void
    private let geom: BarGeometry
    /// 2pt 内缩的悬停底胶囊（对齐 TBIconButton：色块不贴边、不拉高按钮）
    private let backdropLayer = CALayer()
    private var tracking: NSTrackingArea?
    /// 当前图标符号：同值重复赋值直接忽略，避免状态刷新时反复闪
    private var currentSymbol: String?
    private var isHovered = false
    var isEnabled = true {
        didSet {
            alphaValue = isEnabled ? 1.0 : 0.4
            if !isEnabled {
                setBackdrop(nil)
                if isHovered {
                    isHovered = false
                    onHover?(false)
                }
            }
        }
    }
    var onHover: ((Bool) -> Void)?

    init(symbol: String, geom: BarGeometry, onTap: @escaping () -> Void) {
        self.onTap = onTap
        self.geom = geom
        super.init(frame: .zero)
        wantsLayer = true

        backdropLayer.cornerRadius = geom.innerRadius
        backdropLayer.cornerCurve = .continuous
        backdropLayer.backgroundColor = NSColor.clear.cgColor
        layer?.addSublayer(backdropLayer)

        iconView.translatesAutoresizingMaskIntoConstraints = false
        iconView.contentTintColor = DesignTokens.hudForeground(DesignTokens.Toolbar.iconIdleAlpha)
        addSubview(iconView)
        setSymbol(symbol)

        translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: geom.buttonSide),
            heightAnchor.constraint(equalToConstant: geom.buttonSide),
            iconView.centerXAnchor.constraint(equalTo: centerXAnchor),
            iconView.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError() }

    /// macOS 26 上 NSButton 的 alignmentRectInsets 习性在这里不存在，但 NSView 子类统一归零
    /// 可避免宿主栈按 baseline 额外撑高
    override var alignmentRectInsets: NSEdgeInsets { NSEdgeInsetsZero }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        backdropLayer.frame = bounds.insetBy(dx: 2, dy: 2)
        CATransaction.commit()
    }

    func setSymbol(_ symbol: String, animated: Bool = false) {
        guard currentSymbol != symbol else { return }
        // 图标真正切换时：先挂交叉淡变（同一轮事务内换图），再补一次弹簧轻弹
        if animated, currentSymbol != nil {
            BarMotion.fade(iconView, duration: 0.14, key: "symbol.fade")
        }
        currentSymbol = symbol
        iconView.image = TBIcon.symbolImage(
            named: symbol,
            pointSize: geom.iconPointSize - 1.5,
            weight: .medium,
            hierarchical: false
        )
        if animated {
            BarMotion.springPop(iconView, peak: 0.78, stiffness: 420, damping: 26)
        }
    }

    /// 隐藏（含被 `detachesHiddenViews` 脱离层级）时绝不参与命中与悬停
    private var isEffectivelyHidden: Bool { isHiddenOrHasHiddenAncestor }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !isEffectivelyHidden else { return nil }
        return super.hitTest(point)
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with event: NSEvent) {
        guard isEnabled, !isEffectivelyHidden else { return }
        isHovered = true
        setBackdrop(DesignTokens.fillHover)
        onHover?(true)
    }

    override func mouseExited(with event: NSEvent) {
        guard !isEffectivelyHidden else { return }
        setBackdrop(nil)
        if isHovered {
            isHovered = false
            onHover?(false)
        }
    }

    private func setBackdrop(_ color: NSColor?) {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            backdropLayer.backgroundColor = color?.cgColor ?? NSColor.clear.cgColor
            CATransaction.commit()
        }
    }

    override func mouseDown(with event: NSEvent) {
        guard isEnabled, !isEffectivelyHidden else { return }
        TactilePress.animate(view: self, pressed: true)
    }

    override func mouseUp(with event: NSEvent) {
        guard !isEffectivelyHidden else { return }
        TactilePress.animate(view: self, pressed: false)
        guard isEnabled else { return }
        let pt = convert(event.locationInWindow, from: nil)
        if bounds.contains(pt) {
            onTap()
        }
    }
}

/// 开关型图标按钮：1:1 移植 ToolbarPanel `TBIconButton(usesSelfSelectedBackdrop: true)` 的质感
/// 开启态 = accentSoft 底 + 0.5pt accent 描边 + accent 图标；关闭态 = 透明浮于玻璃 + 悬停轻底
@MainActor
private final class BarToggleIconButton: NSView {
    private let onSymbol: String
    private let offSymbol: String
    private let iconView = NSImageView()
    private let onTap: () -> Void
    private let geom: BarGeometry
    /// 2pt 内缩的独立底胶囊（= pillHeight × pillHeight，与字号/图标同步同心）
    private let backdropLayer = CALayer()
    private var isOn = false
    private var isHovered = false
    private var tracking: NSTrackingArea?
    var isEnabled = true {
        didSet {
            alphaValue = isEnabled ? 1.0 : 0.4
            if !isEnabled, isHovered {
                isHovered = false
                refreshAppearance(animated: false)
                onHover?(false)
            }
        }
    }
    var onHover: ((Bool) -> Void)?

    init(onSymbol: String, offSymbol: String, geom: BarGeometry, onTap: @escaping () -> Void) {
        self.onSymbol = onSymbol
        self.offSymbol = offSymbol
        self.onTap = onTap
        self.geom = geom
        super.init(frame: .zero)
        wantsLayer = true

        backdropLayer.cornerRadius = geom.innerRadius
        backdropLayer.cornerCurve = .continuous
        backdropLayer.backgroundColor = NSColor.clear.cgColor
        backdropLayer.borderWidth = 0
        layer?.addSublayer(backdropLayer)

        iconView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(iconView)

        translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: geom.buttonSide),
            heightAnchor.constraint(equalToConstant: geom.buttonSide),
            iconView.centerXAnchor.constraint(equalTo: centerXAnchor),
            iconView.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        refreshAppearance()
    }

    required init?(coder: NSCoder) { fatalError() }

    override var alignmentRectInsets: NSEdgeInsets { NSEdgeInsetsZero }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        backdropLayer.frame = bounds.insetBy(dx: 2, dy: 2)
        CATransaction.commit()
    }

    func setOn(_ on: Bool, animated: Bool = false) {
        let changed = isOn != on
        isOn = on
        let shouldAnimate = animated && changed && window != nil && !DesignTokens.Motion.reduceMotion
        refreshAppearance(animated: shouldAnimate)
        if shouldAnimate, on {
            // 开启瞬间：图标弹簧微弹（1.0 → 1.15 → 1.0），这是「按下去真的生效了」的触觉感
            BarMotion.springPop(iconView, peak: 1.15, stiffness: 460, damping: 22)
        }
    }

    private func refreshAppearance(animated: Bool = false) {
        let sym = isOn ? onSymbol : offSymbol
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let targetBG: CGColor
            let targetBorderWidth: CGFloat
            let targetBorderColor: CGColor?
            if isOn {
                targetBG = DesignTokens.accentSoft.cgColor
                targetBorderWidth = 0.5
                targetBorderColor = DesignTokens.accent.withAlphaComponent(0.22).cgColor
                iconView.contentTintColor = DesignTokens.accent
            } else {
                targetBG = (isHovered ? DesignTokens.fillHover : NSColor.clear).cgColor
                targetBorderWidth = 0
                targetBorderColor = nil
                iconView.contentTintColor = DesignTokens.hudForeground(0.52)
            }

            let animate = animated && !DesignTokens.Motion.reduceMotion
            if animate {
                // 图标随开/关换符号也是一次内容替换：交叉淡变比硬切柔和
                BarMotion.fade(iconView, duration: 0.16, key: "onoff.fade")
            }
            iconView.image = TBIcon.symbolImage(
                named: sym,
                pointSize: max(13.5, geom.iconPointSize - 1.0),
                weight: .medium,
                hierarchical: true
            )

            // fromValue 一律取 presentation()：连点 / 状态刷新时从当前屏幕上的颜色起滑，不跳色
            let fromBG = backdropLayer.presentation()?.backgroundColor ?? backdropLayer.backgroundColor
            let fromBW = backdropLayer.presentation()?.borderWidth ?? backdropLayer.borderWidth
            let fromBC = backdropLayer.presentation()?.borderColor ?? backdropLayer.borderColor

            CATransaction.begin()
            CATransaction.setDisableActions(true)
            backdropLayer.backgroundColor = targetBG
            backdropLayer.borderWidth = targetBorderWidth
            backdropLayer.borderColor = targetBorderColor
            CATransaction.commit()

            guard animate else { return }
            let bgAnim = CABasicAnimation(keyPath: "backgroundColor")
            bgAnim.fromValue = fromBG
            bgAnim.toValue = targetBG
            bgAnim.duration = 0.16
            bgAnim.timingFunction = DesignTokens.Motion.easeOutStrong
            backdropLayer.add(bgAnim, forKey: "onoff.bg")

            let bwAnim = CABasicAnimation(keyPath: "borderWidth")
            bwAnim.fromValue = fromBW
            bwAnim.toValue = targetBorderWidth
            bwAnim.duration = 0.16
            bwAnim.timingFunction = DesignTokens.Motion.easeOutStrong
            backdropLayer.add(bwAnim, forKey: "onoff.bw")

            if let targetBorderColor, let fromBC {
                let bcAnim = CABasicAnimation(keyPath: "borderColor")
                bcAnim.fromValue = fromBC
                bcAnim.toValue = targetBorderColor
                bcAnim.duration = 0.16
                bcAnim.timingFunction = DesignTokens.Motion.easeOutStrong
                backdropLayer.add(bcAnim, forKey: "onoff.bc")
            }
        }
    }

    /// 隐藏（含被 `detachesHiddenViews` 脱离层级）时绝不偷吃事件
    private var isEffectivelyHidden: Bool { isHiddenOrHasHiddenAncestor }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !isEffectivelyHidden else { return nil }
        return super.hitTest(point)
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with event: NSEvent) {
        guard isEnabled, !isEffectivelyHidden else { return }
        isHovered = true
        refreshAppearance(animated: true)
        onHover?(true)
    }

    override func mouseExited(with event: NSEvent) {
        guard !isEffectivelyHidden else { return }
        isHovered = false
        refreshAppearance(animated: true)
        onHover?(false)
    }

    override func mouseDown(with event: NSEvent) {
        guard isEnabled, !isEffectivelyHidden else { return }
        TactilePress.animate(view: self, pressed: true)
    }

    override func mouseUp(with event: NSEvent) {
        guard !isEffectivelyHidden else { return }
        TactilePress.animate(view: self, pressed: false)
        guard isEnabled else { return }
        let pt = convert(event.locationInWindow, from: nil)
        if bounds.contains(pt) {
            onTap()
        }
    }
}

/// 实时画板色点按钮（红 / 蓝 / 黄，选中态带白环突出反馈）
@MainActor
private final class BarColorDotButton: NSView {
    private let dotLayer = CALayer()
    private let ringLayer = CALayer()
    private let onTap: () -> Void
    private let dotSide: CGFloat
    private var isSelected = false
    private var isHovered = false
    private var tracking: NSTrackingArea?
    var onHover: ((Bool) -> Void)?

    init(color: LiveAnnotationColor, geom: BarGeometry, onTap: @escaping () -> Void) {
        self.onTap = onTap
        self.dotSide = geom.dotSide
        super.init(frame: .zero)
        wantsLayer = true

        let rgb = color.rgb
        let fill = CGColor(srgbRed: rgb.r, green: rgb.g, blue: rgb.b, alpha: 1.0)

        ringLayer.borderWidth = 1.75
        ringLayer.borderColor = NSColor.white.withAlphaComponent(0.95).cgColor
        ringLayer.shadowColor = NSColor.black.cgColor
        ringLayer.shadowOpacity = 0.28
        ringLayer.shadowRadius = 1.5
        ringLayer.shadowOffset = .zero
        ringLayer.opacity = 0
        layer?.addSublayer(ringLayer)

        dotLayer.backgroundColor = fill
        dotLayer.borderWidth = 0.75
        dotLayer.borderColor = NSColor.black.withAlphaComponent(0.18).cgColor
        layer?.addSublayer(dotLayer)

        translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: dotSide + 6),
            heightAnchor.constraint(equalToConstant: geom.pillHeight),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var alignmentRectInsets: NSEdgeInsets { NSEdgeInsetsZero }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let ringSize = dotSide + 4
        ringLayer.frame = CGRect(
            x: (bounds.width - ringSize) / 2,
            y: (bounds.height - ringSize) / 2,
            width: ringSize,
            height: ringSize
        )
        ringLayer.cornerRadius = ringSize / 2
        dotLayer.frame = CGRect(
            x: (bounds.width - dotSide) / 2,
            y: (bounds.height - dotSide) / 2,
            width: dotSide,
            height: dotSide
        )
        dotLayer.cornerRadius = dotSide / 2
        CATransaction.commit()
    }

    func setSelected(_ selected: Bool, animated: Bool = false) {
        let changed = isSelected != selected
        isSelected = selected
        let targetOpacity: Float = selected ? 1.0 : 0.0
        let scale: CGFloat = selected ? 1.0 : (isHovered ? 1.08 : 0.92)

        CATransaction.begin()
        CATransaction.setDisableActions(!animated || DesignTokens.Motion.reduceMotion)
        if animated, !DesignTokens.Motion.reduceMotion {
            CATransaction.setAnimationDuration(0.14)
            CATransaction.setAnimationTimingFunction(DesignTokens.Motion.easeOutStrong)
        }
        ringLayer.opacity = targetOpacity
        dotLayer.transform = CATransform3DMakeScale(scale, scale, 1)
        CATransaction.commit()

        if changed, selected, animated, !DesignTokens.Motion.reduceMotion {
            BarMotion.springPop(self, peak: 1.12, stiffness: 460, damping: 22)
        }
    }

    private var isEffectivelyHidden: Bool { isHiddenOrHasHiddenAncestor }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !isEffectivelyHidden else { return nil }
        return super.hitTest(point)
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with event: NSEvent) {
        guard !isEffectivelyHidden else { return }
        isHovered = true
        if !isSelected {
            setSelected(false, animated: true)
        }
        onHover?(true)
    }

    override func mouseExited(with event: NSEvent) {
        guard !isEffectivelyHidden else { return }
        isHovered = false
        if !isSelected {
            setSelected(false, animated: true)
        }
        onHover?(false)
    }

    override func mouseDown(with event: NSEvent) {
        guard !isEffectivelyHidden else { return }
        TactilePress.animate(view: self, pressed: true)
    }

    override func mouseUp(with event: NSEvent) {
        guard !isEffectivelyHidden else { return }
        TactilePress.animate(view: self, pressed: false)
        let pt = convert(event.locationInWindow, from: nil)
        if bounds.contains(pt) {
            onTap()
        }
    }
}

@MainActor
private final class BarFormatSegment: NSView {
    var onSelect: ((RecordingFormat) -> Void)?
    var onDisabledGIFClick: (() -> Void)?
    var onHover: ((Bool) -> Void)?

    private let gifIconView = NSImageView()
    private let gifLabel = NSTextField(labelWithString: "GIF")
    private let videoIconView = NSImageView()
    private let videoLabel = NSTextField(labelWithString: "视频")
    private let pillLayer = CALayer()
    private var tracking: NSTrackingArea?
    private var selectedFormat: RecordingFormat = .mp4
    private var isGIFDisabled = false
    private var hasLaidOutOnce = false
    /// 胶囊尺寸上一次落位值：用于判定 layout() 是否只是宽度动画引起的重复布局
    private var lastPillSize: CGSize = .zero

    private let itemWidth: CGFloat = 56
    private let inset: CGFloat = 2

    init(geom: BarGeometry) {
        super.init(frame: .zero)
        wantsLayer = true
        translatesAutoresizingMaskIntoConstraints = false
        layer?.cornerRadius = geom.innerRadius
        layer?.cornerCurve = .continuous
        // 外槽轻透：极浅黑底 + 0.5pt 内边，比之前的实心灰块轻得多
        layer?.backgroundColor = NSColor.black.withAlphaComponent(0.055).cgColor
        layer?.borderWidth = 0.5
        layer?.borderColor = NSColor.black.withAlphaComponent(0.05).cgColor

        pillLayer.cornerRadius = max(4, geom.innerRadius - 2)
        pillLayer.cornerCurve = .continuous
        pillLayer.backgroundColor = NSColor.white.cgColor
        pillLayer.shadowColor = NSColor.black.cgColor
        pillLayer.shadowOpacity = 0.14
        pillLayer.shadowRadius = 2.0
        pillLayer.shadowOffset = CGSize(width: 0, height: -0.5)
        layer?.addSublayer(pillLayer)

        gifIconView.image = TBIcon.image(.recordGIF, pointSize: 12)
        videoIconView.image = TBIcon.image(.record, pointSize: 12)
        for iconView in [gifIconView, videoIconView] {
            iconView.imageScaling = .scaleProportionallyDown
            iconView.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([
                iconView.widthAnchor.constraint(equalToConstant: 13),
                iconView.heightAnchor.constraint(equalToConstant: 13),
            ])
        }

        for label in [gifLabel, videoLabel] {
            label.font = .systemFont(ofSize: 11.5, weight: .medium)
            label.alignment = .center
            label.translatesAutoresizingMaskIntoConstraints = false
        }

        let gifSlot = NSView()
        gifSlot.translatesAutoresizingMaskIntoConstraints = false
        let gifStack = NSStackView(views: [gifIconView, gifLabel])
        gifStack.orientation = .horizontal
        gifStack.alignment = .centerY
        gifStack.spacing = 4
        gifStack.translatesAutoresizingMaskIntoConstraints = false
        gifSlot.addSubview(gifStack)
        addSubview(gifSlot)

        let videoSlot = NSView()
        videoSlot.translatesAutoresizingMaskIntoConstraints = false
        let videoStack = NSStackView(views: [videoIconView, videoLabel])
        videoStack.orientation = .horizontal
        videoStack.alignment = .centerY
        videoStack.spacing = 4
        videoStack.translatesAutoresizingMaskIntoConstraints = false
        videoSlot.addSubview(videoStack)
        addSubview(videoSlot)

        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: itemWidth * 2 + inset * 2),
            heightAnchor.constraint(equalToConstant: geom.pillHeight),

            gifSlot.leadingAnchor.constraint(equalTo: leadingAnchor, constant: inset),
            gifSlot.widthAnchor.constraint(equalToConstant: itemWidth),
            gifSlot.topAnchor.constraint(equalTo: topAnchor, constant: inset),
            gifSlot.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -inset),
            gifStack.centerXAnchor.constraint(equalTo: gifSlot.centerXAnchor),
            gifStack.centerYAnchor.constraint(equalTo: gifSlot.centerYAnchor),

            videoSlot.leadingAnchor.constraint(equalTo: gifSlot.trailingAnchor),
            videoSlot.widthAnchor.constraint(equalToConstant: itemWidth),
            videoSlot.topAnchor.constraint(equalTo: topAnchor, constant: inset),
            videoSlot.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -inset),
            videoStack.centerXAnchor.constraint(equalTo: videoSlot.centerXAnchor),
            videoStack.centerYAnchor.constraint(equalTo: videoSlot.centerYAnchor),
        ])
        refreshAppearance()
    }

    required init?(coder: NSCoder) { fatalError() }

    func setGIFDisabled(_ disabled: Bool) {
        guard isGIFDisabled != disabled else { return }
        isGIFDisabled = disabled
        refreshAppearance()
    }

    func setFormat(_ format: RecordingFormat, animated: Bool = false) {
        let changed = selectedFormat != format
        selectedFormat = format
        if changed, animated {
            // 文字 / 图标换边：柔和交叉淡变，不再硬切
            BarMotion.fade(gifLabel, duration: 0.16, key: "format.gif")
            BarMotion.fade(videoLabel, duration: 0.16, key: "format.video")
            BarMotion.fade(gifIconView, duration: 0.16, key: "format.gifIcon")
            BarMotion.fade(videoIconView, duration: 0.16, key: "format.videoIcon")
        }
        refreshAppearance()
        updatePillFrame(animated: animated && hasLaidOutOnce && changed && !DesignTokens.Motion.reduceMotion)
    }

    private func refreshAppearance() {
        let selectsGIF = selectedFormat == .gif
        gifIconView.contentTintColor = selectsGIF ? DesignTokens.accent : DesignTokens.label2
        gifLabel.textColor = selectsGIF ? DesignTokens.label1 : DesignTokens.label2
        gifLabel.font = .systemFont(ofSize: 11.5, weight: selectsGIF ? .semibold : .medium)
        let gifAlpha: CGFloat = isGIFDisabled ? 0.36 : 1.0
        gifIconView.alphaValue = gifAlpha
        gifLabel.alphaValue = gifAlpha

        videoIconView.contentTintColor = selectsGIF ? DesignTokens.label2 : DesignTokens.accent
        videoLabel.textColor = selectsGIF ? DesignTokens.label2 : DesignTokens.label1
        videoLabel.font = .systemFont(ofSize: 11.5, weight: selectsGIF ? .medium : .semibold)
    }

    private func updatePillFrame(animated: Bool) {
        guard bounds.height > inset * 2 else { return }
        let selectsGIF = selectedFormat == .gif
        let x: CGFloat = selectsGIF ? inset : itemWidth + inset
        let targetFrame = CGRect(x: x, y: inset, width: itemWidth, height: max(0, bounds.height - inset * 2))
        let targetPos = CGPoint(x: targetFrame.midX, y: targetFrame.midY)

        // ⚠️ 弹簧滑行中且目标未变（窗口宽度动画里 layout()/setFormat() 重入的典型情形）：
        // 重设 position / bounds 会把正在滑行的滑块弹簧当场拾断，此处直接让位
        if !animated,
           pillLayer.animation(forKey: "pillGlide") != nil,
           abs(pillLayer.bounds.height - targetFrame.height) < 0.01,
           abs(pillLayer.position.x - targetPos.x) < 0.5 {
            return
        }

        // 从屏幕上的当前位置起滑：连点 / 中途反向绝不跳帧
        let fromPos = pillLayer.presentation()?.position ?? pillLayer.position

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        pillLayer.bounds = CGRect(origin: .zero, size: targetFrame.size)
        pillLayer.position = targetPos
        CATransaction.commit()

        guard animated, !DesignTokens.Motion.reduceMotion, abs(fromPos.x - targetPos.x) > 0.5 else { return }
        let spring = CASpringAnimation(keyPath: "position")
        spring.fromValue = NSValue(point: fromPos)
        spring.toValue = NSValue(point: targetPos)
        spring.stiffness = 420
        spring.damping = 28
        spring.mass = 0.85
        spring.duration = spring.settlingDuration
        pillLayer.add(spring, forKey: "pillGlide")
    }

    override func layout() {
        super.layout()
        guard bounds.height > inset * 2 else { return }
        let pillSize = CGSize(width: itemWidth, height: max(0, bounds.height - inset * 2))
        let sizeChanged = abs(pillSize.height - lastPillSize.height) > 0.01
        // ⚠️ 防坑：窗口宽度弹簧动画期间 layout() 每帧都会跑，
        // 此处绝不能用无动画 set 把正在滑行的 position 弹簧拾断
        if !sizeChanged, pillLayer.animation(forKey: "pillGlide") != nil {
            hasLaidOutOnce = true
            return
        }
        lastPillSize = pillSize
        updatePillFrame(animated: false)
        hasLaidOutOnce = true
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !isHiddenOrHasHiddenAncestor else { return nil }
        return bounds.contains(convert(point, from: superview)) ? self : nil
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with event: NSEvent) {
        guard !isHiddenOrHasHiddenAncestor else { return }
        onHover?(true)
    }

    override func mouseExited(with event: NSEvent) {
        guard !isHiddenOrHasHiddenAncestor else { return }
        onHover?(false)
    }

    override func mouseDown(with event: NSEvent) {
        guard !isHiddenOrHasHiddenAncestor else { return }
        let pt = convert(event.locationInWindow, from: nil)
        if isGIFDisabled, pt.x < bounds.midX {
            return
        }
        TactilePress.animate(view: self, pressed: true, scale: 0.97)
    }

    override func mouseUp(with event: NSEvent) {
        guard !isHiddenOrHasHiddenAncestor else { return }
        TactilePress.animate(view: self, pressed: false)
        let pt = convert(event.locationInWindow, from: nil)
        guard bounds.contains(pt) else { return }
        let next: RecordingFormat = pt.x < bounds.midX ? .gif : .mp4
        if next == .gif && isGIFDisabled {
            onDisabledGIFClick?()
            return
        }
        guard next != selectedFormat else { return }
        setFormat(next, animated: true)
        onSelect?(next)
    }
}

@MainActor
private final class BarChipButton: NSView {
    private let label = NSTextField(labelWithString: "")
    private let onTap: () -> Void
    private let idleFill = NSColor.black.withAlphaComponent(0.045)
    private let hoverFill = NSColor.black.withAlphaComponent(0.085)
    private let idleBorderColor = NSColor.black.withAlphaComponent(0.07)
    private var isActive = false
    private var isHovered = false
    private var tracking: NSTrackingArea?
    var onRightTap: (() -> Void)?
    var onHover: ((Bool) -> Void)?

    init(title: String, geom: BarGeometry, fixedWidth: CGFloat? = nil, tabularDigits: Bool = false, onTap: @escaping () -> Void) {
        self.onTap = onTap
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = geom.innerRadius
        layer?.cornerCurve = .continuous
        // 极轻底色 + 0.5pt 细描边：与工具栏图标键同样只是「浮在玻璃上的一层薄膜」
        layer?.backgroundColor = idleFill.cgColor
        layer?.borderWidth = 0.5
        layer?.borderColor = NSColor.black.withAlphaComponent(0.07).cgColor

        label.stringValue = title
        label.font = tabularDigits ? DesignTokens.Font.monoDigit(11.5) : .systemFont(ofSize: 11.5, weight: .medium)
        label.alignment = .center
        label.textColor = DesignTokens.label1
        label.wantsLayer = true
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)

        translatesAutoresizingMaskIntoConstraints = false
        var constraints: [NSLayoutConstraint] = [
            heightAnchor.constraint(equalToConstant: geom.pillHeight),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
        ]
        if let fixedWidth {
            constraints.append(widthAnchor.constraint(equalToConstant: fixedWidth))
            constraints.append(label.centerXAnchor.constraint(equalTo: centerXAnchor))
        } else {
            constraints.append(label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 9))
            constraints.append(label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -9))
        }
        NSLayoutConstraint.activate(constraints)
    }

    required init?(coder: NSCoder) { fatalError() }

    func setTitle(_ title: String, animated: Bool = false) {
        guard label.stringValue != title else { return }
        if animated {
            // 换字先挂交叉淡变（同一轮事务内换文案），不再硬跳字
            BarMotion.fade(label, duration: 0.14, key: "chip.title")
        }
        label.stringValue = title
        if animated {
            BarMotion.springPop(label, peak: 0.92, stiffness: 460, damping: 24)
        }
    }

    func setActive(_ active: Bool, animated: Bool = false) {
        guard isActive != active else { return }
        isActive = active
        refreshActiveAppearance(animated: animated)
    }

    private func currentFillColor() -> NSColor {
        if isActive {
            return isHovered ? DesignTokens.accentHover : DesignTokens.accent
        }
        return isHovered ? hoverFill : idleFill
    }

    private func refreshActiveAppearance(animated: Bool) {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let fill = currentFillColor()
            let border = isActive ? DesignTokens.accent.withAlphaComponent(0.35) : idleBorderColor
            let textColor = isActive ? DesignTokens.labelOnAccent : DesignTokens.label1
            if animated && !DesignTokens.Motion.reduceMotion {
                BarMotion.fade(label, duration: 0.14, key: "chip.activeText")
            }
            label.textColor = textColor
            layer?.borderColor = border.cgColor
            setFill(fill, animated: animated)
        }
    }

    /// 隐藏（含被 `detachesHiddenViews` 脱离层级）时绝不偷吃事件
    private var isEffectivelyHidden: Bool { isHiddenOrHasHiddenAncestor }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !isEffectivelyHidden else { return nil }
        return super.hitTest(point)
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with event: NSEvent) {
        guard !isEffectivelyHidden else { return }
        isHovered = true
        effectiveAppearance.performAsCurrentDrawingAppearance {
            setFill(currentFillColor(), animated: true)
        }
        onHover?(true)
    }

    override func mouseExited(with event: NSEvent) {
        guard !isEffectivelyHidden else { return }
        isHovered = false
        effectiveAppearance.performAsCurrentDrawingAppearance {
            setFill(currentFillColor(), animated: true)
        }
        onHover?(false)
    }

    /// 悬停底色 0.12s 平滑过渡（fromValue 取 presentation，来回快扫不跳色）
    private func setFill(_ color: NSColor, animated: Bool) {
        let target = color.cgColor
        guard animated, !DesignTokens.Motion.reduceMotion, let layer else {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            self.layer?.backgroundColor = target
            CATransaction.commit()
            return
        }
        let from = layer.presentation()?.backgroundColor ?? layer.backgroundColor
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.backgroundColor = target
        CATransaction.commit()
        let anim = CABasicAnimation(keyPath: "backgroundColor")
        anim.fromValue = from
        anim.toValue = target
        anim.duration = 0.12
        anim.timingFunction = DesignTokens.Motion.easeOutStrong
        layer.add(anim, forKey: "chip.fill")
    }

    override func mouseDown(with event: NSEvent) {
        guard !isEffectivelyHidden else { return }
        TactilePress.animate(view: self, pressed: true)
    }

    override func mouseUp(with event: NSEvent) {
        guard !isEffectivelyHidden else { return }
        TactilePress.animate(view: self, pressed: false)
        let pt = convert(event.locationInWindow, from: nil)
        if bounds.contains(pt) {
            onTap()
        }
    }

    override func rightMouseDown(with event: NSEvent) {
        guard !isEffectivelyHidden else { return }
        if let onRightTap {
            onRightTap()
        } else {
            super.rightMouseDown(with: event)
        }
    }
}

@MainActor
private final class BarPrimaryActionButton: NSView {
    private let tint: NSColor
    private let onTap: () -> Void
    /// 顶缘 0.5pt 内高光：红色大键不至于「贴纸感」，与玻璃面有厚度关系
    private let sheenLayer = CALayer()
    private var tracking: NSTrackingArea?
    var isEnabled = true {
        didSet {
            alphaValue = isEnabled ? 1.0 : 0.55
        }
    }
    var onHover: ((Bool) -> Void)?

    init(symbol: String, title: String, tint: NSColor, geom: BarGeometry, onTap: @escaping () -> Void) {
        self.tint = tint
        self.onTap = onTap
        super.init(frame: .zero)
        wantsLayer = true
        // 圆角/高度与相邻胶囊完全齐平：整条栏共享同一条基准线
        layer?.cornerRadius = geom.innerRadius
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = true
        layer?.backgroundColor = tint.cgColor

        sheenLayer.backgroundColor = NSColor.white.withAlphaComponent(0.22).cgColor
        layer?.addSublayer(sheenLayer)

        let icon = NSImageView()
        icon.image = TBIcon.symbolImage(named: symbol, pointSize: 12.5, weight: .semibold, hierarchical: false)
        icon.contentTintColor = .white
        icon.translatesAutoresizingMaskIntoConstraints = false

        let label = NSTextField(labelWithString: title)
        label.font = .systemFont(ofSize: 12, weight: .semibold)
        label.textColor = .white
        label.translatesAutoresizingMaskIntoConstraints = false

        let stack = NSStackView(views: [icon, label])
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 5
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)

        translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: geom.pillHeight),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -11),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        // 只铺顶缘（圆角由 masksToBounds 裁切）
        sheenLayer.frame = CGRect(x: 0, y: bounds.height - 0.5, width: bounds.width, height: 0.5)
        CATransaction.commit()
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with event: NSEvent) {
        layer?.backgroundColor = tint.blended(withFraction: 0.14, of: .white)?.cgColor ?? tint.cgColor
        onHover?(true)
    }

    override func mouseExited(with event: NSEvent) {
        layer?.backgroundColor = tint.cgColor
        onHover?(false)
    }

    override func mouseDown(with event: NSEvent) {
        guard isEnabled else { return }
        TactilePress.animate(view: self, pressed: true)
    }

    override func mouseUp(with event: NSEvent) {
        TactilePress.animate(view: self, pressed: false)
        guard isEnabled else { return }
        let pt = convert(event.locationInWindow, from: nil)
        if bounds.contains(pt) {
            onTap()
        }
    }
}

// MARK: - 录制态实时声波胶囊（Apple 灵动岛风格）

/// 录制中单路音频（系统声 / 麦克风）的实时声波胶囊
/// 手机录屏风格的红色停止录制键（命中区 = metrics.buttonSide，与暂停/关闭键等大；
/// 红环套红圆角方块，无冗余文字；悬停底与其它按钮一样是 2pt 内缩胶囊）
@MainActor
private final class BarStopRecordButton: NSView {
    private let backdropLayer = CALayer()
    private let ringLayer = CALayer()
    private let squareLayer = CALayer()
    private let onTap: () -> Void
    private let geom: BarGeometry
    private var tracking: NSTrackingArea?
    private var isHovered = false
    var isEnabled = true {
        didSet {
            alphaValue = isEnabled ? 1.0 : 0.4
            if !isEnabled {
                setBackdrop(nil)
                ringLayer.backgroundColor = DesignTokens.statusError.withAlphaComponent(0.08).cgColor
                if isHovered {
                    isHovered = false
                    onHover?(false)
                }
            }
        }
    }
    var onHover: ((Bool) -> Void)?

    init(geom: BarGeometry, onTap: @escaping () -> Void) {
        self.onTap = onTap
        self.geom = geom
        super.init(frame: .zero)
        wantsLayer = true

        backdropLayer.cornerRadius = geom.innerRadius
        backdropLayer.cornerCurve = .continuous
        backdropLayer.backgroundColor = NSColor.clear.cgColor
        layer?.addSublayer(backdropLayer)

        let red = DesignTokens.statusError.cgColor
        ringLayer.borderWidth = 1.75
        ringLayer.borderColor = red
        ringLayer.backgroundColor = DesignTokens.statusError.withAlphaComponent(0.08).cgColor
        layer?.addSublayer(ringLayer)

        squareLayer.cornerCurve = .continuous
        squareLayer.backgroundColor = red
        layer?.addSublayer(squareLayer)

        translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: geom.buttonSide),
            heightAnchor.constraint(equalToConstant: geom.buttonSide),
        ])
    }

    required init?(coder: NSCoder) { fatalError() }

    override var alignmentRectInsets: NSEdgeInsets { NSEdgeInsetsZero }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        backdropLayer.frame = bounds.insetBy(dx: 2, dy: 2)
        // 红环/方块的直径派生自内部胶囊高，任何尺寸档位下都与相邻胶囊同心同高
        let ringSide = max(16, geom.pillHeight - 4)
        ringLayer.frame = CGRect(
            x: (bounds.width - ringSide) / 2,
            y: (bounds.height - ringSide) / 2,
            width: ringSide,
            height: ringSide
        )
        ringLayer.cornerRadius = ringSide / 2
        let squareSide = (ringSide * 0.42).rounded()
        squareLayer.frame = CGRect(
            x: (bounds.width - squareSide) / 2,
            y: (bounds.height - squareSide) / 2,
            width: squareSide,
            height: squareSide
        )
        squareLayer.cornerRadius = squareSide * 0.25
        CATransaction.commit()
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with event: NSEvent) {
        guard isEnabled else { return }
        isHovered = true
        setBackdrop(DesignTokens.statusError.withAlphaComponent(0.10))
        ringLayer.backgroundColor = DesignTokens.statusError.withAlphaComponent(0.14).cgColor
        onHover?(true)
    }

    override func mouseExited(with event: NSEvent) {
        setBackdrop(nil)
        ringLayer.backgroundColor = DesignTokens.statusError.withAlphaComponent(0.08).cgColor
        if isHovered {
            isHovered = false
            onHover?(false)
        }
    }

    private func setBackdrop(_ color: NSColor?) {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            backdropLayer.backgroundColor = color?.cgColor ?? NSColor.clear.cgColor
            CATransaction.commit()
        }
    }

    override func mouseDown(with event: NSEvent) {
        guard isEnabled else { return }
        TactilePress.animate(view: self, pressed: true, scale: 0.94)
    }

    override func mouseUp(with event: NSEvent) {
        TactilePress.animate(view: self, pressed: false)
        guard isEnabled else { return }
        let pt = convert(event.locationInWindow, from: nil)
        if bounds.contains(pt) {
            onTap()
        }
    }
}

/// 录制态实时音频收录动效徽章（图标 + 5 根对称动态声波柱；放宽排布、清晰易读）
@MainActor
private final class BarAudioActivityBadge: NSView {
    private enum Metrics {
        static let heightCap: CGFloat = 28
        static let horizontalPadding: CGFloat = 8
        static let iconSize: CGFloat = 12
        static let iconSpacing: CGFloat = 6
        static let barWidth: CGFloat = 2.2
        static let barSpacing: CGFloat = 2.0
        static let waveWidth: CGFloat = 19.0   // 5 × 2.2pt + 4 × 2.0pt
        static let waveHeight: CGFloat = 13
        static let barCornerRadius: CGFloat = 1.1
        static let dotHeight: CGFloat = 2.6
        static let badgeWidth: CGFloat = horizontalPadding * 2 + iconSize + iconSpacing + waveWidth
        /// 有效声音阈值：低于它视为静音，收敛成圆点
        static let activeThreshold: Float = 0.06
        /// 快起慢落（上升 0.06s / 回落 0.11s，在下一帧 0.16s 电平到达前收敛）
        static let riseDuration: CFTimeInterval = 0.06
        static let fallDuration: CFTimeInterval = 0.11
        static let tintDuration: CFTimeInterval = 0.16
    }

    /// 五根微柱的对称包络权重：中间最高、两侧渐收，更舒展自然
    private static let barWeights: [CGFloat] = [0.48, 0.84, 1.0, 0.86, 0.52]

    var onHover: ((Bool) -> Void)?

    /// 有声收录时的主题色（系统声=accent 蓝 / 麦克风=statusOK 绿）
    private let activeTint: NSColor
    private let activeTooltip: String
    private let pausedTooltip: String

    private let iconView = NSImageView()
    private let waveHost = NSView()
    private var bars: [CALayer] = []
    private var tracking: NSTrackingArea?

    private var level: Float = 0
    private var isPaused = false
    /// 逐帧递进的相位，让 3 根柱子永不同步
    private var phase: Double = 0

    /// 当前着色 / 底色状态（用它做变更判定，避免每帧重设动态色）
    private enum Tone { case idle, active, paused }
    private var tone: Tone?
    private var isHighlighted: Bool?

    init(symbol: String, tint: NSColor, activeTooltip: String, pausedTooltip: String, geom: BarGeometry) {
        self.activeTint = tint
        self.activeTooltip = activeTooltip
        self.pausedTooltip = pausedTooltip
        let height = min(geom.pillHeight, Metrics.heightCap)
        super.init(frame: NSRect(x: 0, y: 0, width: Metrics.badgeWidth, height: height))

        wantsLayer = true
        layer?.cornerRadius = geom.innerRadius
        layer?.cornerCurve = .continuous
        // 与工具栏同脉的极轻薄膜底色（比直接跟随玻璃面稍显形，但不成为灰块）
        layer?.backgroundColor = NSColor.black.withAlphaComponent(0.045).cgColor
        layer?.borderWidth = 0

        iconView.image = TBIcon.symbolImage(
            named: symbol,
            pointSize: Metrics.iconSize,
            weight: .medium,
            hierarchical: false
        )
        iconView.contentTintColor = DesignTokens.label2
        iconView.imageScaling = .scaleProportionallyDown
        iconView.wantsLayer = true
        iconView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(iconView)

        waveHost.wantsLayer = true
        waveHost.translatesAutoresizingMaskIntoConstraints = false
        addSubview(waveHost)

        bars = (0..<Self.barWeights.count).map { index in
            let bar = CALayer()
            bar.anchorPoint = CGPoint(x: 0.5, y: 0.5)
            bar.cornerRadius = Metrics.barCornerRadius
            bar.backgroundColor = DesignTokens.label3.cgColor
            bar.bounds = CGRect(x: 0, y: 0, width: Metrics.barWidth, height: Metrics.dotHeight)
            // position 锁在中轴：只改 bounds.height ⇒ 上下对称伸缩（不会向上单侧长高）
            bar.position = CGPoint(
                x: CGFloat(index) * (Metrics.barWidth + Metrics.barSpacing) + Metrics.barWidth / 2,
                y: Metrics.waveHeight / 2
            )
            waveHost.layer?.addSublayer(bar)
            return bar
        }

        translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: Metrics.badgeWidth),
            heightAnchor.constraint(equalToConstant: height),
            iconView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: Metrics.horizontalPadding),
            iconView.centerYAnchor.constraint(equalTo: centerYAnchor),
            iconView.widthAnchor.constraint(equalToConstant: Metrics.iconSize),
            iconView.heightAnchor.constraint(equalToConstant: Metrics.iconSize),
            waveHost.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: Metrics.iconSpacing),
            waveHost.centerYAnchor.constraint(equalTo: centerYAnchor),
            waveHost.widthAnchor.constraint(equalToConstant: Metrics.waveWidth),
            waveHost.heightAnchor.constraint(equalToConstant: Metrics.waveHeight),
        ])

        render(animated: false)
    }

    required init?(coder: NSCoder) { fatalError() }

    /// 悬停提示语（随暂停态切换）
    var tooltipText: String { isPaused ? pausedTooltip : activeTooltip }

    /// 暂停 / 恢复：暂停时立即放平归零
    func setPaused(_ paused: Bool) {
        guard isPaused != paused else { return }
        isPaused = paused
        if paused { level = 0 }
        render(animated: true)
    }

    /// 推入一帧电平（0.0...1.0）
    func updateLevel(_ newLevel: Float) {
        guard !isPaused else { return }
        let clamped = min(max(newLevel, 0), 1)
        let wasActive = level > Metrics.activeThreshold
        let isActive = clamped > Metrics.activeThreshold
        // 静音稳态短路：避免定时器每帧提交无意义的 CALayer 变更与动画
        if !isActive && !wasActive && tone == .idle {
            level = clamped
            return
        }
        if isActive && wasActive && abs(clamped - level) < 0.025 {
            return
        }
        level = clamped
        phase += 0.55
        render(animated: true)
    }

    /// 归零放平（dismiss / 隐藏时调用）
    func reset() {
        level = 0
        phase = 0
        render(animated: false)
    }

    // MARK: - 渲染

    private func render(animated: Bool) {
        let isActive = !isPaused && level > Metrics.activeThreshold
        let newTone: Tone = isPaused ? .paused : (isActive ? .active : .idle)
        let toneChanged = tone != newTone
        tone = newTone

        setHighlighted(isActive, animated: animated && toneChanged)

        // 着色只在 Tone 跳变时重设：避免每帧给 CALayer 塞新动态色
        if toneChanged {
            switch newTone {
            case .active:
                setIconTint(activeTint, animated: animated)
                setBarColor(activeTint, animated: animated)
            case .paused:
                setIconTint(DesignTokens.label3, animated: animated)
                setBarColor(DesignTokens.label3, animated: animated)
            case .idle:
                setIconTint(DesignTokens.label2, animated: animated)
                setBarColor(DesignTokens.label3, animated: animated)
            }
        }

        for (index, bar) in bars.enumerated() {
            updateBarHeight(bar, index: index, active: isActive, animated: animated)
        }
    }

    /// 目标柱高：静音=2.5pt 圆点；有声=按电平在 2.5pt...12pt 间伸缩
    private func targetBarHeight(at index: Int, active: Bool) -> CGFloat {
        guard active else { return Metrics.dotHeight }
        // 开方压缩动态范围：轻声也看得出跳动，重音不至于长期顶格
        let eased = CGFloat(sqrt(Double(min(max(level, 0), 1))))
        var amplitude = eased * Self.barWeights[index]
        // 减弱动态效果时只保留静态高度，不加相位波动
        if !DesignTokens.Motion.reduceMotion {
            let wobble = 1 + 0.1 * CGFloat(sin(phase + Double(index) * 1.15))
            amplitude *= wobble
        }
        let span = Metrics.waveHeight - Metrics.dotHeight
        return min(Metrics.waveHeight, max(Metrics.dotHeight, Metrics.dotHeight + amplitude * span))
    }

    private func updateBarHeight(_ bar: CALayer, index: Int, active: Bool, animated: Bool) {
        let previous = bar.bounds.height
        let height = targetBarHeight(at: index, active: active)
        let rising = height > previous

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        bar.bounds = CGRect(x: 0, y: 0, width: Metrics.barWidth, height: height)
        CATransaction.commit()

        guard animated, !DesignTokens.Motion.reduceMotion, abs(height - previous) > 0.01 else { return }
        let grow = CABasicAnimation(keyPath: "bounds.size.height")
        grow.fromValue = previous
        grow.toValue = height
        grow.duration = rising ? Metrics.riseDuration : Metrics.fallDuration
        grow.timingFunction = CAMediaTimingFunction(name: .easeOut)
        bar.add(grow, forKey: "level")
    }

    private func setBarColor(_ color: NSColor, animated: Bool) {
        let target = color.cgColor
        for bar in bars {
            if animated, !DesignTokens.Motion.reduceMotion {
                let fade = CABasicAnimation(keyPath: "backgroundColor")
                fade.fromValue = bar.presentation()?.backgroundColor ?? bar.backgroundColor
                fade.toValue = target
                fade.duration = Metrics.tintDuration
                fade.timingFunction = CAMediaTimingFunction(name: .easeOut)
                bar.add(fade, forKey: "tint")
            }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            bar.backgroundColor = target
            CATransaction.commit()
        }
    }

    private func setIconTint(_ color: NSColor, animated: Bool) {
        if animated, !DesignTokens.Motion.reduceMotion, let iconLayer = iconView.layer {
            let fade = CATransition()
            fade.type = .fade
            fade.duration = Metrics.tintDuration
            fade.timingFunction = CAMediaTimingFunction(name: .easeOut)
            iconLayer.add(fade, forKey: "tint")
        }
        iconView.contentTintColor = color
    }

    private func setHighlighted(_ highlighted: Bool, animated: Bool) {
        guard isHighlighted != highlighted else { return }
        isHighlighted = highlighted
        let target = highlighted ? activeTint.withAlphaComponent(0.12) : NSColor.black.withAlphaComponent(0.045)
        let border = highlighted ? activeTint.withAlphaComponent(0.20).cgColor : nil
        let borderWidth: CGFloat = highlighted ? 0.5 : 0
        if animated, !DesignTokens.Motion.reduceMotion, let layer {
            let fade = CABasicAnimation(keyPath: "backgroundColor")
            fade.fromValue = layer.presentation()?.backgroundColor ?? layer.backgroundColor
            fade.toValue = target.cgColor
            fade.duration = Metrics.tintDuration
            fade.timingFunction = CAMediaTimingFunction(name: .easeOut)
            layer.add(fade, forKey: "highlight")
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer?.backgroundColor = target.cgColor
        layer?.borderWidth = borderWidth
        layer?.borderColor = border
        CATransaction.commit()
    }

    // MARK: - 悬停

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with event: NSEvent) { onHover?(true) }

    override func mouseExited(with event: NSEvent) { onHover?(false) }
}

@MainActor
private final class BarTooltipWindow: NSPanel {
    private let label = NSTextField(labelWithString: "")

    init() {
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: 120, height: 24),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        level = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue + 4)
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        appearance = NSAppearance(named: .darkAqua)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        ignoresMouseEvents = true
        sharingType = .none
        isReleasedWhenClosed = false

        let pill = DesignTokens.Mat.glass(material: DesignTokens.Mat.hud, cornerRadius: 7)
        pill.translatesAutoresizingMaskIntoConstraints = false
        label.font = .systemFont(ofSize: 11, weight: .medium)
        label.textColor = DesignTokens.label1
        label.translatesAutoresizingMaskIntoConstraints = false
        pill.addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: pill.leadingAnchor, constant: 8),
            label.trailingAnchor.constraint(equalTo: pill.trailingAnchor, constant: -8),
            label.topAnchor.constraint(equalTo: pill.topAnchor, constant: 4),
            label.bottomAnchor.constraint(equalTo: pill.bottomAnchor, constant: -4),
        ])
        contentView = pill
    }

    func show(text: String, aboveGlobalRect rect: CGRect) {
        let wasVisible = isVisible && alphaValue > 0.01
        label.stringValue = text
        contentView?.layoutSubtreeIfNeeded()
        let size = contentView?.fittingSize ?? NSSize(width: 100, height: 24)
        var x = (rect.midX - size.width / 2).rounded()
        var y = (rect.maxY + 8).rounded()
        if let visible = DisplayRegistry.screen(forGlobalRect: rect)?.visibleFrame ?? NSScreen.main?.visibleFrame {
            let minX = visible.minX + 8
            let maxX = max(minX, visible.maxX - size.width - 8)
            x = min(max(x, minX), maxX)
            if rect.maxY + 8 + size.height > visible.maxY - 6 {
                y = (rect.minY - 8 - size.height).rounded()
            }
            let minY = visible.minY + 6
            let maxY = max(minY, visible.maxY - size.height - 6)
            y = min(max(y, minY), maxY)
        }
        setFrame(CGRect(origin: CGPoint(x: x, y: y), size: size), display: true)
        if wasVisible {
            // 相邻按钮间滑移：已在屏上就只平滑换位换文案，绝不闪屏
            orderFrontRegardless()
            alphaValue = 1
            return
        }
        guard !DesignTokens.Motion.reduceMotion else {
            alphaValue = 1
            orderFrontRegardless()
            return
        }
        // 从隐藏到弹出：0.12s 淡入
        alphaValue = 0
        orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.12
            ctx.timingFunction = DesignTokens.Motion.easeOutStrong
            self.animator().alphaValue = 1
        }
    }

    /// 收回时同步复位透明度，下次弹出重新淡入
    func hideNow() {
        orderOut(nil)
        alphaValue = 1
    }
}

/// 帧率无极滑杆（10–24 fps，视觉与交互手感 1:1 对齐 TBStrokeSlider）
@MainActor
private final class BarFPSSlider: NSView {
    var onChange: ((Int) -> Void)?
    var onCommit: ((Int) -> Void)?
    var onHover: ((Bool) -> Void)?

    private let minFPS: Int
    private let maxFPS: Int
    private var currentValue: CGFloat

    private let trackLayer = CALayer()
    private let fillLayer = CALayer()
    private let knobLayer = CALayer()
    private let knobRimLayer = CALayer()

    private var trackingArea: NSTrackingArea?
    private var isHot = false
    private var isDragging = false

    private let sliderWidth: CGFloat = 86
    private let trackHeight: CGFloat = 5.0
    private let knobWidth: CGFloat = 19.0
    private let knobHeight: CGFloat = 12.0
    private let sidePad: CGFloat = 4

    init(minFPS: Int = 10, maxFPS: Int = 24, initialFPS: Int = 15, height: CGFloat = 28) {
        self.minFPS = minFPS
        self.maxFPS = maxFPS
        self.currentValue = CGFloat(min(maxFPS, max(minFPS, initialFPS)))
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.masksToBounds = false

        widthAnchor.constraint(equalToConstant: sliderWidth).isActive = true
        heightAnchor.constraint(equalToConstant: height).isActive = true

        let noAnim: [String: CAAction] = [
            "bounds": NSNull(),
            "position": NSNull(),
            "frame": NSNull(),
            "cornerRadius": NSNull(),
            "backgroundColor": NSNull(),
            "borderColor": NSNull(),
        ]
        trackLayer.actions = noAnim
        trackLayer.cornerRadius = trackHeight / 2
        trackLayer.cornerCurve = .continuous
        trackLayer.masksToBounds = true
        trackLayer.borderWidth = 0.5
        trackLayer.backgroundColor = NSColor.black.withAlphaComponent(0.10).cgColor
        trackLayer.borderColor = NSColor.black.withAlphaComponent(0.06).cgColor

        fillLayer.cornerRadius = trackHeight / 2
        fillLayer.cornerCurve = .continuous
        fillLayer.backgroundColor = DesignTokens.accent.cgColor

        knobLayer.bounds = CGRect(x: 0, y: 0, width: knobWidth, height: knobHeight)
        knobLayer.anchorPoint = CGPoint(x: 0.5, y: 0.5)
        knobLayer.cornerRadius = knobHeight / 2
        knobLayer.cornerCurve = .continuous
        knobLayer.masksToBounds = false
        knobLayer.shadowColor = NSColor.black.cgColor
        knobLayer.shadowOffset = CGSize(width: 0, height: -1.2)

        knobRimLayer.frame = knobLayer.bounds.insetBy(dx: 0.5, dy: 0.5)
        knobRimLayer.cornerRadius = (knobHeight - 1) / 2
        knobRimLayer.cornerCurve = .continuous
        knobRimLayer.borderWidth = 0.75
        knobLayer.addSublayer(knobRimLayer)

        layer?.addSublayer(trackLayer)
        trackLayer.addSublayer(fillLayer)
        layer?.addSublayer(knobLayer)
        updateKnobState(animated: false)
    }

    required init?(coder: NSCoder) { fatalError() }

    func setFPS(_ fps: Int) {
        let clamped = CGFloat(min(maxFPS, max(minFPS, fps)))
        guard abs(clamped - currentValue) > 0.01 else { return }
        currentValue = clamped
        layoutSliderLayers(animated: false)
    }

    override var alignmentRectInsets: NSEdgeInsets { NSEdgeInsetsZero }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    /// 隐藏（含被 `detachesHiddenViews` 脱离层级）时绝不偷吃滑杆事件
    private var isEffectivelyHidden: Bool { isHiddenOrHasHiddenAncestor }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !isEffectivelyHidden else { return nil }
        return bounds.contains(convert(point, from: superview)) ? self : nil
    }

    override func layout() {
        super.layout()
        layoutSliderLayers(animated: false)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways], owner: self)
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        guard !isEffectivelyHidden else { return }
        isHot = true
        updateKnobState(animated: true)
        onHover?(true)
    }

    override func mouseExited(with event: NSEvent) {
        guard !isEffectivelyHidden else { return }
        isHot = false
        if !isDragging {
            updateKnobState(animated: true)
            onHover?(false)
        }
    }

    override func mouseDown(with event: NSEvent) {
        guard !isEffectivelyHidden else { return }
        isDragging = true
        updateKnobState(animated: true)
        let local = convert(event.locationInWindow, from: nil)
        updateValue(from: local.x, animated: true)
    }

    override func mouseDragged(with event: NSEvent) {
        guard isDragging else { return }
        let local = convert(event.locationInWindow, from: nil)
        updateValue(from: local.x, animated: false)
    }

    override func mouseUp(with event: NSEvent) {
        guard isDragging else { return }
        isDragging = false
        let local = convert(event.locationInWindow, from: nil)
        updateValue(from: local.x, animated: false)
        let snapped = Int(currentValue.rounded())
        currentValue = CGFloat(snapped)
        layoutSliderLayers(animated: true)
        updateKnobState(animated: true)
        onCommit?(snapped)
        if !isHot {
            onHover?(false)
        }
    }

    override func scrollWheel(with event: NSEvent) {
        let delta = abs(event.scrollingDeltaX) > abs(event.scrollingDeltaY)
            ? event.scrollingDeltaX
            : event.scrollingDeltaY
        guard abs(delta) > 0.2 else { return }
        let step: CGFloat = delta > 0 ? 1 : -1
        let next = CGFloat(min(maxFPS, max(minFPS, Int((currentValue + step).rounded()))))
        if abs(next - currentValue) >= 0.5 {
            currentValue = next
            layoutSliderLayers(animated: true)
            let fps = Int(currentValue.rounded())
            onChange?(fps)
            onCommit?(fps)
        }
    }

    private func updateValue(from localX: CGFloat, animated: Bool) {
        let trackLeft = sidePad
        let trackRight = max(trackLeft + knobWidth, bounds.width - sidePad)
        let travel = max(1, (trackRight - trackLeft) - knobWidth)
        let centerStart = trackLeft + knobWidth / 2
        let t = min(1, max(0, (localX - centerStart) / travel))
        let raw = CGFloat(minFPS) + t * CGFloat(maxFPS - minFPS)
        let prevInt = Int(currentValue.rounded())
        currentValue = min(CGFloat(maxFPS), max(CGFloat(minFPS), raw))
        layoutSliderLayers(animated: animated)
        let nextInt = Int(currentValue.rounded())
        if nextInt != prevInt || animated {
            onChange?(nextInt)
        }
    }

    private func layoutSliderLayers(animated: Bool) {
        guard bounds.width > 10, bounds.height > 4 else { return }
        let trackLeft = sidePad
        let trackRight = max(trackLeft + knobWidth, bounds.width - sidePad)
        let midY = bounds.midY
        let span = max(1, trackRight - trackLeft)
        let ratio = min(1, max(0, (currentValue - CGFloat(minFPS)) / CGFloat(max(1, maxFPS - minFPS))))
        let travel = max(1, span - knobWidth)
        let knobCenterX = trackLeft + knobWidth / 2 + travel * ratio

        trackLayer.frame = CGRect(x: trackLeft, y: midY - trackHeight / 2, width: span, height: trackHeight)

        CATransaction.begin()
        CATransaction.setDisableActions(!animated)
        if animated {
            CATransaction.setAnimationDuration(0.14)
            CATransaction.setAnimationTimingFunction(DesignTokens.Motion.easeOutStrong)
        }
        fillLayer.frame = CGRect(x: 0, y: 0, width: max(trackHeight, knobCenterX - trackLeft), height: trackHeight)
        knobLayer.position = CGPoint(x: knobCenterX, y: midY)
        CATransaction.commit()
    }

    private func updateKnobState(animated: Bool) {
        let scale: CGFloat = isDragging ? 1.12 : (isHot ? 1.05 : 1.0)
        let bg = isDragging ? NSColor.white.withAlphaComponent(0.80).cgColor : NSColor.white.cgColor
        let border = isDragging ? NSColor.white.withAlphaComponent(0.95).cgColor : NSColor.black.withAlphaComponent(0.10).cgColor
        let borderW: CGFloat = isDragging ? 0.9 : 0.5
        let rim = isDragging ? NSColor.white.withAlphaComponent(0.65).cgColor : NSColor.white.withAlphaComponent(0.85).cgColor
        let shadowOpacity: Float = isDragging ? 0.22 : (isHot ? 0.20 : 0.16)
        let shadowRadius: CGFloat = isDragging ? 5.0 : (isHot ? 3.8 : 3.0)

        CATransaction.begin()
        if animated {
            CATransaction.setAnimationDuration(0.14)
            CATransaction.setAnimationTimingFunction(DesignTokens.Motion.easeOutStrong)
        } else {
            CATransaction.setDisableActions(true)
        }
        knobLayer.backgroundColor = bg
        knobLayer.borderColor = border
        knobLayer.borderWidth = borderW
        knobLayer.shadowOpacity = shadowOpacity
        knobLayer.shadowRadius = shadowRadius
        knobLayer.transform = CATransform3DMakeScale(scale, scale, 1)
        knobRimLayer.borderColor = rim
        CATransaction.commit()
    }
}
