import AppKit
import Combine
import SwiftUI

/// MenuBarExtra 快捷面板入口（保留 SwiftUI MenuBarExtra 状态栏图标承载能力，
/// 但将实际内容迁移至自主托管的透明 `TrayPopoverPanel`，使液态玻璃底框、双层光学投影
/// 与 SwiftUI 菜单内容作为同一 GPU 刚体单层同步缩放展开，彻底消除 macOS 26 原生
/// `MenuBarExtraWindow` 窗框层与内容层分离入场的穿帮；NSMenu 兜底版保留在 StatusItemController）
@MainActor
struct TrayMenuContent: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        Color.clear
            .frame(width: 1, height: 1)
            .background(TrayMenuTriggerBridge { dismiss() })
    }
}

// MARK: - 舞台与动效度量

private enum TrayMotionMetrics {
    static let cardWidth: CGFloat = 300
    static let topGap: CGFloat = 10
    static let screenMargin: CGFloat = 10
    static let cornerRadius: CGFloat = 14
    static let stageInsets = NSEdgeInsets(top: 10, left: 18, bottom: 26, right: 18)

    static let entranceScale: CGFloat = 0.92
    static let entranceLiftY: CGFloat = 6
    static let exitScale: CGFloat = 0.95
    static let exitLiftY: CGFloat = 5

    static let springMass: CGFloat = 1.0
    static let springStiffness: CGFloat = 440
    static let springDamping: CGFloat = 39
    static let entranceFadeDuration: CFTimeInterval = 0.14
    static let exitTransformDuration: CFTimeInterval = 0.11
    static let exitFadeDuration: CFTimeInterval = 0.11
}

// MARK: - MenuBarExtra 隐形触发桥（首击与自愈兜底）

private struct TrayMenuTriggerBridge: NSViewRepresentable {
    let onDismissHost: @MainActor () -> Void

    @MainActor
    final class Coordinator {
        var onDismissHost: @MainActor () -> Void
        private weak var observedWindow: NSWindow?
        nonisolated(unsafe) private var visibilityObservation: NSKeyValueObservation?
        private var lastVisibleState: Bool = false

        init(onDismissHost: @escaping @MainActor () -> Void) {
            self.onDismissHost = onDismissHost
        }

        deinit {
            visibilityObservation?.invalidate()
        }

        func attach(to window: NSWindow) {
            configureInvisibleHost(window)
            TrayPopoverController.shared.installStatusBarHookIfNeeded()
            guard observedWindow !== window else { return }

            visibilityObservation?.invalidate()
            observedWindow = window
            lastVisibleState = false

            visibilityObservation = window.observe(\.isVisible, options: [.initial, .new]) { [weak self] win, _ in
                MainActor.assumeIsolated {
                    self?.handleHostVisibilityChanged(win)
                }
            }
        }

        private func configureInvisibleHost(_ window: NSWindow) {
            window.alphaValue = 0
            window.hasShadow = false
            window.ignoresMouseEvents = true
            window.animationBehavior = .none
            window.setFrameOrigin(NSPoint(x: -10000, y: -10000))
        }

        private func handleHostVisibilityChanged(_ window: NSWindow) {
            let visible = window.isVisible
            guard visible != lastVisibleState else { return }
            lastVisibleState = visible

            guard visible else { return }

            // 同步置零透明度并移出屏幕；先异步彻底关闭 MenuBarExtra 宿主并挂接直连 Hook，
            // 再呈现自管 TrayPopoverPanel，杜绝 5bfa 延迟 orderFront/orderOut 与 5bfb 互相踩踏。
            configureInvisibleHost(window)

            let dismissHost = onDismissHost
            DispatchQueue.main.async { [weak self, weak window] in
                MainActor.assumeIsolated {
                    if let window {
                        self?.configureInvisibleHost(window)
                    }
                    dismissHost()
                    if let window, window.isVisible {
                        window.orderOut(nil)
                    }
                    TrayPopoverController.shared.handleBridgeTriggerIfNeeded()
                }
            }
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(onDismissHost: onDismissHost)
    }

    func makeNSView(context: Context) -> NSView {
        let view = TriggerBridgeProbeView()
        view.onWindowResolved = { [weak coordinator = context.coordinator] window in
            coordinator?.attach(to: window)
        }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        context.coordinator.onDismissHost = onDismissHost
        if let window = nsView.window {
            context.coordinator.attach(to: window)
        }
    }
}

@MainActor
private final class TriggerBridgeProbeView: NSView {
    var onWindowResolved: ((NSWindow) -> Void)?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let window {
            onWindowResolved?(window)
        }
    }
}

// MARK: - 响应式状态 ViewModel

@MainActor
final class TrayMenuViewModel: ObservableObject {
    @Published var permissionGranted: Bool = false
    @Published var isRecordingActive: Bool = false
    @Published var hasClipboardImage: Bool = false
    @Published var currentSettings: AppSettings = AppSettings.defaultSettings
    @Published var colorHistory: [ColorHistoryEntry] = []
    @Published var colorCopyFormat: ColorCopyFormat = .hex

    init() {
        refreshLiveState()
    }

    /// 同步从协调器与持久化存储刷新运行态；返回 true 表示影响面板高度的区块发生增减
    @discardableResult
    func refreshLiveState() -> Bool {
        var layoutChanged = false

        let latestSettings = AppCoordinatorShared.coordinator?.settings ?? AppSettings.defaultSettings
        if currentSettings != latestSettings {
            if currentSettings.textClipboardEnabled != latestSettings.textClipboardEnabled {
                layoutChanged = true
            }
            currentSettings = latestSettings
        }

        let liveClip: Bool
        if AppCoordinatorShared.coordinator != nil {
            liveClip = ClipboardImageReader.hasImageInPasteboard()
        } else if UserDefaults.standard.object(forKey: "app.clipboard.hasImage") != nil {
            liveClip = UserDefaults.standard.bool(forKey: "app.clipboard.hasImage")
        } else {
            liveClip = ClipboardImageReader.hasImageInPasteboard()
        }
        if hasClipboardImage != liveClip {
            hasClipboardImage = liveClip
            layoutChanged = true
        }

        let granted = AppCoordinatorShared.deps?.permission.isGranted()
            ?? UserDefaults.standard.bool(forKey: "app.perm.granted")
        if permissionGranted != granted {
            permissionGranted = granted
            layoutChanged = true
        }

        let active = AppCoordinatorShared.coordinator?.isRecordingActive
            ?? UserDefaults.standard.bool(forKey: "app.recording.active")
        if isRecordingActive != active {
            isRecordingActive = active
            layoutChanged = true
        }

        let liveColors = ColorHistoryStore.entries()
        if colorHistory != liveColors {
            if colorHistory.isEmpty != liveColors.isEmpty {
                layoutChanged = true
            }
            colorHistory = liveColors
        }

        let persistedFormat = ColorCopyFormat.persisted
        if colorCopyFormat != persistedFormat {
            colorCopyFormat = persistedFormat
        }

        return layoutChanged
    }
}

// MARK: - 自主托管透明面板与统一单层控制器

/// 类名包含 `TrayPopover` 供 SettingsWindowController / OverlayController 识别托盘浮窗身份
@MainActor
private final class TrayPopoverPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    init() {
        super.init(
            contentRect: .zero,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        becomesKeyOnlyIfNeeded = false
        autorecalculatesKeyViewLoop = false
        initialFirstResponder = nil
        hidesOnDeactivate = false
        isMovableByWindowBackground = false
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        animationBehavior = .none
        isReleasedWhenClosed = false
        level = .popUpMenu
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
    }
}

@MainActor
private final class TrayPopoverOuterView: NSView {
    weak var stageContainer: NSView?
    weak var cardClipView: NSView?

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let stageContainer, let cardClipView else { return super.hitTest(point) }
        let localInStage = stageContainer.convert(point, from: superview)
        return cardClipView.frame.contains(localInStage) ? super.hitTest(point) : nil
    }
}

/// 纯 GPU 半透明卡片底板与顶缘 1pt 镜面高光（无 CABackdropLayer，100% 跟随 stageLayer 刚体缩放与淡入淡出）
@MainActor
private final class TrayCardSurfaceView: NSView {
    private let specularLayer = CAGradientLayer()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.masksToBounds = false

        specularLayer.zPosition = 10
        specularLayer.startPoint = CGPoint(x: 0, y: 0.5)
        specularLayer.endPoint = CGPoint(x: 1, y: 0.5)
        specularLayer.locations = [0, 0.12, 0.88, 1]
        layer?.addSublayer(specularLayer)

        refreshAppearanceColors()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("TrayCardSurfaceView 只走代码创建") }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let yPos = isFlipped ? 0.5 : max(0, bounds.height - 1.5)
        specularLayer.frame = CGRect(x: 0, y: yPos, width: bounds.width, height: 1)
        CATransaction.commit()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshAppearanceColors()
    }

    func refreshAppearanceColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let isDark = effectiveAppearance.isDark
            layer?.backgroundColor = DesignTokens.trayPopoverFill.cgColor
            let hiAlpha = isDark ? DesignTokens.Inset.hiAlpha.0 : DesignTokens.Inset.hiAlpha.1
            specularLayer.colors = [
                NSColor.white.withAlphaComponent(0).cgColor,
                NSColor.white.withAlphaComponent(hiAlpha).cgColor,
                NSColor.white.withAlphaComponent(hiAlpha).cgColor,
                NSColor.white.withAlphaComponent(0).cgColor,
            ]
        }
    }
}

/// 顶层非裁切描边层：在 cardClipView 之外绘制 0.5pt `.continuous` 描边，避免四角圆弧处被半裁
@MainActor
private final class TrayBorderOverlayView: NSView {
    private let cornerRadius: CGFloat
    private let strokeLayer = CAShapeLayer()

    init(cornerRadius: CGFloat) {
        self.cornerRadius = cornerRadius
        super.init(frame: .zero)
        wantsLayer = true
        layer?.masksToBounds = false

        strokeLayer.fillColor = nil
        strokeLayer.lineWidth = 0.5
        layer?.addSublayer(strokeLayer)

        refreshAppearanceColors()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("TrayBorderOverlayView 只走代码创建") }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func layout() {
        super.layout()
        refreshGeometry()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshAppearanceColors()
    }

    func refreshGeometry() {
        guard bounds.width > 2, bounds.height > 2 else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        strokeLayer.frame = bounds
        strokeLayer.path = DesignTokens.Mat.continuousRoundedPath(in: bounds, cornerRadius: cornerRadius)
        CATransaction.commit()
    }

    func refreshAppearanceColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            strokeLayer.strokeColor = DesignTokens.stroke.cgColor
        }
    }
}

@MainActor
final class TrayPopoverController: NSObject {
    static let shared = TrayPopoverController()

    private enum AnimKey {
        static let transform = "tray.stage.transform"
        static let opacity = "tray.stage.opacity"
    }

    private let viewModel = TrayMenuViewModel()
    private var panel: TrayPopoverPanel?
    private var outerView: TrayPopoverOuterView?
    private var stageContainer: NSView?
    private var outerShadowView: OuterShadowView?
    private var cardClipView: NSView?
    private var surfaceView: TrayCardSurfaceView?
    private var borderOverlayView: TrayBorderOverlayView?
    private var hostingView: NSHostingView<TrayPopoverBodyView>?

    private var isPresented: Bool = false
    private var isClosing: Bool = false
    var isPresentedOrClosing: Bool { isPresented || isClosing }
    private var isHandlingTrigger: Bool = false
    private var startupHookScheduled: Bool = false
    private var animationGeneration: Int = 0
    private var currentCardHeight: CGFloat = 0
    private var currentCardX: CGFloat = 0
    private var currentCardY: CGFloat = 0
    private var currentLocalAnchorX: CGFloat = TrayMotionMetrics.cardWidth * 0.5
    private var lastAnchorGlobalX: CGFloat?
    private weak var lastAnchorScreen: NSScreen?
    private weak var highlightedStatusBarButton: NSStatusBarButton?

    nonisolated(unsafe) private var globalMouseMonitor: Any?
    nonisolated(unsafe) private var localEventMonitor: Any?
    nonisolated(unsafe) private var spaceObserver: NSObjectProtocol?
    nonisolated(unsafe) private var appActivateObserver: NSObjectProtocol?
    nonisolated(unsafe) private var colorHistoryObserver: NSObjectProtocol?

    private override init() {
        super.init()
    }

    deinit {
        if let globalMouseMonitor {
            NSEvent.removeMonitor(globalMouseMonitor)
        }
        if let localEventMonitor {
            NSEvent.removeMonitor(localEventMonitor)
        }
        if let spaceObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(spaceObserver)
        }
        if let appActivateObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(appActivateObserver)
        }
        if let colorHistoryObserver {
            NotificationCenter.default.removeObserver(colorHistoryObserver)
        }
    }

    /// 启动后有限次延迟探测（无常驻轮询定时器），确保首击前即挂接 NSStatusBarButton
    func scheduleStartupStatusBarHook() {
        guard !startupHookScheduled else { return }
        startupHookScheduled = true

        installStatusBarHookIfNeeded()
        guard !hasHookedStatusBarButton() else { return }

        for delay in [0.3, 0.8, 1.5] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, !self.hasHookedStatusBarButton() else { return }
                    self.installStatusBarHookIfNeeded()
                }
            }
        }
    }

    private func hasHookedStatusBarButton() -> Bool {
        let selector = #selector(handleStatusBarButtonClick(_:))
        return statusBarWindows().contains { window in
            guard let contentView = window.contentView,
                  let button = findStatusBarButton(in: contentView) else { return false }
            return button.target === self && button.action == selector
        }
    }

    /// 将 MenuBarExtra 创建的 StatusBarWindow 内 NSStatusBarButton 直接挂接到自管控制器，
    /// 绕过 SwiftUI MenuBarExtraWindow 二次点击开关状态失步与 orderFront 竞态。
    func installStatusBarHookIfNeeded() {
        var newlyHooked = 0
        for window in statusBarWindows() {
            guard let contentView = window.contentView,
                  let button = findStatusBarButton(in: contentView) else { continue }
            let selector = #selector(handleStatusBarButtonClick(_:))
            if button.target !== self || button.action != selector {
                button.target = self
                button.action = selector
                button.sendAction(on: [.leftMouseDown, .rightMouseDown])
                newlyHooked += 1
            }
        }
        if newlyHooked > 0 {
            Log.notice(.tray, "tray.hook.installed", ["buttons": "\(newlyHooked)"])
        }
    }

    @objc private func handleStatusBarButtonClick(_ sender: Any?) {
        guard !isHandlingTrigger else { return }
        isHandlingTrigger = true
        defer { isHandlingTrigger = false }

        let senderButton = sender as? NSStatusBarButton
        Log.notice(.tray, "tray.trigger", [
            "source": "button",
            "wasPresented": "\(isPresented)",
            "isClosing": "\(isClosing)",
        ])
        if isPresented && !isClosing {
            dismiss(animated: true, reason: "toggle")
        } else {
            present(preferredButton: senderButton)
        }
    }

    func handleBridgeTriggerIfNeeded() {
        guard !isHandlingTrigger else { return }
        isHandlingTrigger = true
        defer { isHandlingTrigger = false }

        installStatusBarHookIfNeeded()
        guard !isPresented, !isClosing else { return }
        Log.notice(.tray, "tray.trigger", [
            "source": "bridge",
            "wasPresented": "\(isPresented)",
            "isClosing": "\(isClosing)",
        ])
        present(preferredButton: nil)
    }

    func present(preferredButton: NSStatusBarButton? = nil) {
        installStatusBarHookIfNeeded()
        ensurePanelBuilt()
        guard let panel,
              let outerView,
              let stageContainer,
              let outerShadowView,
              let cardClipView,
              let surfaceView,
              let borderOverlayView,
              let hostingView else { return }

        animationGeneration &+= 1
        let generation = animationGeneration
        isClosing = false
        isPresented = true

        viewModel.refreshLiveState()
        hostingView.rootView = makeBodyView()
        hostingView.invalidateIntrinsicContentSize()

        let insets = TrayMotionMetrics.stageInsets
        let cardWidth = TrayMotionMetrics.cardWidth
        hostingView.frame = CGRect(x: 0, y: 0, width: cardWidth, height: max(120, hostingView.frame.height))
        hostingView.layoutSubtreeIfNeeded()
        let cardHeight = ceil(max(120, hostingView.fittingSize.height))

        let anchor = resolveAnchorGeometry()
        syncStatusBarHighlight(true, preferredButton: preferredButton ?? anchor.button)
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.animationGeneration == generation, self.isPresented, !self.isClosing else { return }
                self.syncStatusBarHighlight(true, preferredButton: self.highlightedStatusBarButton ?? anchor.button)
            }
        }
        let visible = anchor.screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let minCardX = visible.minX + TrayMotionMetrics.screenMargin
        let maxCardX = visible.maxX - cardWidth - TrayMotionMetrics.screenMargin
        let rawCardX = (anchor.anchorX - cardWidth * 0.5).rounded()
        let cardX = maxCardX >= minCardX ? min(max(rawCardX, minCardX), maxCardX) : minCardX
        let cardY = (visible.maxY - TrayMotionMetrics.topGap - cardHeight).rounded()
        let localAnchorX = min(max(anchor.anchorX - cardX, 44), cardWidth - 44)

        currentCardX = cardX
        currentCardY = cardY
        currentCardHeight = cardHeight
        currentLocalAnchorX = localAnchorX
        lastAnchorGlobalX = anchor.anchorX
        lastAnchorScreen = anchor.screen

        let panelOrigin = CGPoint(x: cardX - insets.left, y: cardY - insets.bottom)
        let panelSize = CGSize(
            width: cardWidth + insets.left + insets.right,
            height: cardHeight + insets.top + insets.bottom
        )

        panel.alphaValue = 1
        panel.setFrame(CGRect(origin: panelOrigin, size: panelSize), display: false)
        outerView.frame = CGRect(origin: .zero, size: panelSize)
        stageContainer.frame = outerView.bounds
        outerShadowView.frame = stageContainer.bounds
        cardClipView.frame = CGRect(x: insets.left, y: insets.bottom, width: cardWidth, height: cardHeight)
        surfaceView.frame = cardClipView.bounds
        hostingView.frame = cardClipView.bounds
        borderOverlayView.frame = cardClipView.frame

        surfaceView.refreshAppearanceColors()
        borderOverlayView.refreshAppearanceColors()
        outerShadowView.refreshGeometry()
        borderOverlayView.refreshGeometry()
        hostingView.layoutSubtreeIfNeeded()
        outerView.layoutSubtreeIfNeeded()

        installMonitorsIfNeeded()

        guard let stageLayer = stageContainer.layer else {
            panel.displayIfNeeded()
            panel.orderFrontRegardless()
            panel.makeKeyAndOrderFront(nil)
            panel.makeFirstResponder(nil)
            Log.notice(.tray, "tray.present", [
                "granted": "\(viewModel.permissionGranted)",
                "height": "\(Int(cardHeight))",
                "anchorX": "\(Int(anchor.anchorX))",
            ])
            return
        }

        let currentTransform = stageLayer.presentation()?.transform ?? stageLayer.transform
        let currentOpacity = stageLayer.presentation()?.opacity ?? stageLayer.opacity
        let wasMidTransition = panel.isVisible && (currentOpacity < 0.99 || !CATransform3DEqualToTransform(currentTransform, CATransform3DIdentity))

        let pivotX = insets.left + localAnchorX
        let pivotY = insets.bottom + cardHeight
        let startTransform = wasMidTransition
            ? currentTransform
            : makePivotTransform(
                in: stageLayer,
                pivotX: pivotX,
                pivotY: pivotY,
                scale: TrayMotionMetrics.entranceScale,
                translateY: TrayMotionMetrics.entranceLiftY
            )
        let startOpacity: Float = wasMidTransition ? currentOpacity : 0

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        stageLayer.allowsGroupOpacity = true
        stageLayer.removeAnimation(forKey: AnimKey.transform)
        stageLayer.removeAnimation(forKey: AnimKey.opacity)
        stageLayer.transform = CATransform3DIdentity
        stageLayer.opacity = 1
        panel.displayIfNeeded()
        CATransaction.commit()

        if !DesignTokens.Motion.reduceMotion {
            CATransaction.begin()
            let spring = CASpringAnimation(keyPath: "transform")
            spring.fromValue = NSValue(caTransform3D: startTransform)
            spring.toValue = NSValue(caTransform3D: CATransform3DIdentity)
            spring.mass = TrayMotionMetrics.springMass
            spring.stiffness = TrayMotionMetrics.springStiffness
            spring.damping = TrayMotionMetrics.springDamping
            spring.initialVelocity = 0
            spring.duration = spring.settlingDuration
            spring.fillMode = .backwards

            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = NSNumber(value: startOpacity)
            fade.toValue = NSNumber(value: 1.0)
            fade.duration = TrayMotionMetrics.entranceFadeDuration
            fade.timingFunction = DesignTokens.Motion.easeOutStrong
            fade.fillMode = .backwards

            stageLayer.add(spring, forKey: AnimKey.transform)
            stageLayer.add(fade, forKey: AnimKey.opacity)
            CATransaction.commit()
        }

        CATransaction.flush()
        panel.orderFrontRegardless()
        panel.makeKeyAndOrderFront(nil)
        panel.makeFirstResponder(nil)

        Log.notice(.tray, "tray.present", [
            "granted": "\(viewModel.permissionGranted)",
            "height": "\(Int(cardHeight))",
            "anchorX": "\(Int(anchor.anchorX))",
        ])
    }

    func dismiss(animated: Bool, reason: String = "unspecified") {
        removeMonitors()
        syncStatusBarHighlight(false, preferredButton: nil)

        guard let panel else {
            isPresented = false
            isClosing = false
            return
        }

        if !animated {
            animationGeneration &+= 1
            isClosing = false
            isPresented = false
            if let stageLayer = stageContainer?.layer {
                stageLayer.removeAnimation(forKey: AnimKey.transform)
                stageLayer.removeAnimation(forKey: AnimKey.opacity)
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                stageLayer.transform = CATransform3DIdentity
                stageLayer.opacity = 1
                CATransaction.commit()
            }
            panel.orderOut(nil)
            panel.alphaValue = 1
            Log.notice(.tray, "tray.dismiss", ["reason": reason, "animated": "false"])
            return
        }

        guard isPresented || panel.isVisible else {
            isPresented = false
            isClosing = false
            return
        }
        guard !isClosing else { return }

        isClosing = true
        isPresented = false
        animationGeneration &+= 1
        let generation = animationGeneration

        Log.notice(.tray, "tray.dismiss", ["reason": reason, "animated": "true"])

        guard let stageLayer = stageContainer?.layer else {
            isClosing = false
            panel.orderOut(nil)
            panel.alphaValue = 1
            return
        }

        let currentTransform = stageLayer.presentation()?.transform ?? stageLayer.transform
        let currentOpacity = stageLayer.presentation()?.opacity ?? stageLayer.opacity
        stageLayer.removeAnimation(forKey: AnimKey.transform)
        stageLayer.removeAnimation(forKey: AnimKey.opacity)

        let reduceMotion = DesignTokens.Motion.reduceMotion
        if reduceMotion {
            CATransaction.begin()
            CATransaction.setCompletionBlock { [weak self] in
                MainActor.assumeIsolated {
                    self?.finishAnimatedDismiss(generation: generation)
                }
            }
            CATransaction.setDisableActions(true)
            stageLayer.opacity = 0
            let fadeOut = CABasicAnimation(keyPath: "opacity")
            fadeOut.fromValue = NSNumber(value: currentOpacity)
            fadeOut.toValue = NSNumber(value: 0.0)
            fadeOut.duration = 0.08
            fadeOut.timingFunction = DesignTokens.Motion.easeOutStrong
            stageLayer.add(fadeOut, forKey: AnimKey.opacity)
            CATransaction.commit()
            return
        }

        let insets = TrayMotionMetrics.stageInsets
        let pivotX = insets.left + currentLocalAnchorX
        let pivotY = insets.bottom + currentCardHeight
        let endTransform = makePivotTransform(
            in: stageLayer,
            pivotX: pivotX,
            pivotY: pivotY,
            scale: TrayMotionMetrics.exitScale,
            translateY: TrayMotionMetrics.exitLiftY
        )

        CATransaction.begin()
        CATransaction.setCompletionBlock { [weak self] in
            MainActor.assumeIsolated {
                self?.finishAnimatedDismiss(generation: generation)
            }
        }
        CATransaction.setDisableActions(true)
        stageLayer.allowsGroupOpacity = true
        stageLayer.transform = endTransform
        stageLayer.opacity = 0

        let scaleOut = CABasicAnimation(keyPath: "transform")
        scaleOut.fromValue = NSValue(caTransform3D: currentTransform)
        scaleOut.toValue = NSValue(caTransform3D: endTransform)
        scaleOut.duration = TrayMotionMetrics.exitTransformDuration
        scaleOut.timingFunction = DesignTokens.Motion.easeOutStrong

        let fadeOut = CABasicAnimation(keyPath: "opacity")
        fadeOut.fromValue = NSNumber(value: currentOpacity)
        fadeOut.toValue = NSNumber(value: 0.0)
        fadeOut.duration = TrayMotionMetrics.exitFadeDuration
        fadeOut.timingFunction = DesignTokens.Motion.easeOutStrong

        stageLayer.add(scaleOut, forKey: AnimKey.transform)
        stageLayer.add(fadeOut, forKey: AnimKey.opacity)
        CATransaction.commit()
    }

    private func finishAnimatedDismiss(generation: Int) {
        guard animationGeneration == generation else { return }
        isClosing = false
        isPresented = false
        panel?.orderOut(nil)
        panel?.alphaValue = 1
        if let stageLayer = stageContainer?.layer {
            stageLayer.removeAnimation(forKey: AnimKey.transform)
            stageLayer.removeAnimation(forKey: AnimKey.opacity)
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            stageLayer.transform = CATransform3DIdentity
            stageLayer.opacity = 1
            CATransaction.commit()
        }
        removeMonitors()
    }

    func relayoutPreservingTopEdge() {
        guard isPresented, !isClosing else { return }
        if stageContainer?.layer?.animation(forKey: AnimKey.transform) != nil {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
                MainActor.assumeIsolated {
                    self?.relayoutPreservingTopEdge()
                }
            }
            return
        }
        applyRelayoutPreservingTopEdge()
        // SwiftUI @Published 更新有时延后到下一个 runloop 周期才反映到 fittingSize，补做一次幂等对齐
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.stageContainer?.layer?.animation(forKey: AnimKey.transform) == nil else { return }
                self.applyRelayoutPreservingTopEdge()
            }
        }
    }

    private func applyRelayoutPreservingTopEdge() {
        guard isPresented,
              !isClosing,
              let panel,
              panel.isVisible,
              let outerView,
              let stageContainer,
              let outerShadowView,
              let cardClipView,
              let surfaceView,
              let borderOverlayView,
              let hostingView else { return }

        let insets = TrayMotionMetrics.stageInsets
        let cardWidth = TrayMotionMetrics.cardWidth
        hostingView.invalidateIntrinsicContentSize()
        hostingView.frame.size.width = cardWidth
        hostingView.layoutSubtreeIfNeeded()
        let newCardHeight = ceil(max(120, hostingView.fittingSize.height))
        guard abs(newCardHeight - currentCardHeight) > 0.5 else { return }

        let currentCardTopY = currentCardY + currentCardHeight
        let newCardY = (currentCardTopY - newCardHeight).rounded()

        currentCardHeight = newCardHeight
        currentCardY = newCardY

        let panelOrigin = CGPoint(x: currentCardX - insets.left, y: newCardY - insets.bottom)
        let panelSize = CGSize(
            width: cardWidth + insets.left + insets.right,
            height: newCardHeight + insets.top + insets.bottom
        )

        panel.setFrame(CGRect(origin: panelOrigin, size: panelSize), display: true)
        outerView.frame = CGRect(origin: .zero, size: panelSize)
        stageContainer.frame = outerView.bounds
        outerShadowView.frame = stageContainer.bounds
        cardClipView.frame = CGRect(x: insets.left, y: insets.bottom, width: cardWidth, height: newCardHeight)
        surfaceView.frame = cardClipView.bounds
        hostingView.frame = cardClipView.bounds
        borderOverlayView.frame = cardClipView.frame
        outerShadowView.refreshGeometry()
        borderOverlayView.refreshGeometry()
        hostingView.layoutSubtreeIfNeeded()
    }

    func runCaptureAction(_ action: @escaping @MainActor () -> Void) {
        dismiss(animated: true, reason: "captureAction")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.135) {
            MainActor.assumeIsolated {
                action()
            }
        }
    }

    func runImmediateAction(_ action: @escaping @MainActor () -> Void) {
        dismiss(animated: false, reason: "immediateAction")
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                action()
            }
        }
    }

    // MARK: - 面板构建与定位

    private func ensurePanelBuilt() {
        guard panel == nil else { return }

        let panel = TrayPopoverPanel()
        let outer = TrayPopoverOuterView(frame: .zero)
        outer.wantsLayer = true

        let stage = NSView(frame: .zero)
        stage.wantsLayer = true
        stage.layer?.masksToBounds = false
        stage.layer?.allowsGroupOpacity = true
        stage.autoresizingMask = [.width, .height]

        let shadow = OuterShadowView(
            spec: .popover,
            insets: TrayMotionMetrics.stageInsets,
            cornerRadius: TrayMotionMetrics.cornerRadius
        )
        shadow.autoresizingMask = [.width, .height]

        let clip = NSView(frame: .zero)
        clip.wantsLayer = true
        clip.layer?.cornerRadius = TrayMotionMetrics.cornerRadius
        clip.layer?.cornerCurve = .continuous
        clip.layer?.masksToBounds = true

        let surface = TrayCardSurfaceView(frame: .zero)
        surface.autoresizingMask = [.width, .height]

        let hosting = NSHostingView(rootView: makeBodyView())
        hosting.wantsLayer = true
        hosting.layer?.backgroundColor = NSColor.clear.cgColor
        hosting.sizingOptions = [.intrinsicContentSize]
        hosting.autoresizingMask = [.width, .height]

        let borderOverlay = TrayBorderOverlayView(cornerRadius: TrayMotionMetrics.cornerRadius)

        clip.addSubview(surface)
        clip.addSubview(hosting)
        stage.addSubview(shadow)
        stage.addSubview(clip)
        stage.addSubview(borderOverlay)
        outer.addSubview(stage)
        outer.stageContainer = stage
        outer.cardClipView = clip

        panel.contentView = outer

        self.panel = panel
        self.outerView = outer
        self.stageContainer = stage
        self.outerShadowView = shadow
        self.cardClipView = clip
        self.surfaceView = surface
        self.borderOverlayView = borderOverlay
        self.hostingView = hosting
    }

    private func makeBodyView() -> TrayPopoverBodyView {
        TrayPopoverBodyView(
            viewModel: viewModel,
            onCloseAnimated: { [weak self] in
                self?.dismiss(animated: true, reason: "bodyClose")
            },
            onDismissImmediate: { [weak self] in
                self?.dismiss(animated: false, reason: "bodyAction")
            },
            onRunCapture: { [weak self] action in
                self?.runCaptureAction(action)
            },
            onClearColors: { [weak self] in
                self?.relayoutPreservingTopEdge()
            }
        )
    }

    private func statusBarWindows() -> [NSWindow] {
        NSApp.windows.filter { w in
            guard w !== panel, w.isVisible else { return false }
            let className = NSStringFromClass(type(of: w))
            guard !className.contains("MenuBarExtra") else { return false }
            let isStatusClass = className.contains("StatusBarWindow")
            let isStatusGeometry = w.level.rawValue >= NSWindow.Level.statusBar.rawValue
                && w.frame.height > 0 && w.frame.height <= 44
                && w.frame.width > 0 && w.frame.width <= 80
            return isStatusClass || isStatusGeometry
        }
    }

    private func isStatusBarWindow(_ window: NSWindow) -> Bool {
        guard window !== panel else { return false }
        let className = NSStringFromClass(type(of: window))
        guard !className.contains("MenuBarExtra") else { return false }
        if className.contains("StatusBarWindow") {
            return true
        }
        return window.level.rawValue >= NSWindow.Level.statusBar.rawValue
            && window.frame.height > 0 && window.frame.height <= 44
            && window.frame.width > 0 && window.frame.width <= 80
    }

    private func findStatusBarButton(in view: NSView) -> NSStatusBarButton? {
        if let button = view as? NSStatusBarButton {
            return button
        }
        for subview in view.subviews {
            if let found = findStatusBarButton(in: subview) {
                return found
            }
        }
        return nil
    }

    private func syncStatusBarHighlight(_ highlighted: Bool, preferredButton: NSStatusBarButton?) {
        if highlighted {
            let targetButton = preferredButton ?? resolveAnchorGeometry().button
            if let existing = highlightedStatusBarButton, existing !== targetButton {
                existing.highlight(false)
            }
            highlightedStatusBarButton = targetButton
            targetButton?.highlight(true)
        } else {
            highlightedStatusBarButton?.highlight(false)
            highlightedStatusBarButton = nil
            for window in statusBarWindows() {
                if let contentView = window.contentView,
                   let button = findStatusBarButton(in: contentView) {
                    button.highlight(false)
                }
            }
        }
    }

    private func resolveAnchorGeometry() -> (screen: NSScreen?, anchorX: CGFloat, button: NSStatusBarButton?) {
        let mouse = NSEvent.mouseLocation
        let mouseScreen = DisplayRegistry.screenAtMouse() ?? NSScreen.main ?? NSScreen.screens.first
        let statusCandidates = statusBarWindows()

        if let mouseScreen,
           let onMouseScreen = statusCandidates.first(where: {
               abs($0.frame.maxY - mouseScreen.frame.maxY) <= 8 || mouseScreen.frame.intersects($0.frame)
           }) {
            let button = onMouseScreen.contentView.flatMap { findStatusBarButton(in: $0) }
            return (mouseScreen, onMouseScreen.frame.midX, button)
        }

        if let mouseScreen,
           mouseScreen.frame.contains(mouse),
           mouse.y >= mouseScreen.visibleFrame.maxY - 6 {
            return (mouseScreen, mouse.x, nil)
        }

        if let fallbackStatus = statusCandidates.first {
            let button = fallbackStatus.contentView.flatMap { findStatusBarButton(in: $0) }
            return (fallbackStatus.screen ?? mouseScreen, fallbackStatus.frame.midX, button)
        }

        let fallbackX = lastAnchorGlobalX
            ?? mouseScreen.map { $0.visibleFrame.maxX - 180 }
            ?? 1200
        return (mouseScreen, fallbackX, nil)
    }

    private func makePivotTransform(
        in layer: CALayer,
        pivotX: CGFloat,
        pivotY: CGFloat,
        scale: CGFloat,
        translateY: CGFloat
    ) -> CATransform3D {
        let b = layer.bounds
        let originX = b.minX + b.width * layer.anchorPoint.x
        let originY = b.minY + b.height * layer.anchorPoint.y
        let relX = pivotX - originX
        let relY = pivotY - originY

        var t = CATransform3DIdentity
        t = CATransform3DTranslate(t, relX, relY + translateY, 0)
        t = CATransform3DScale(t, scale, scale, 1)
        t = CATransform3DTranslate(t, -relX, -relY, 0)
        return t
    }

    // MARK: - 监听与点击竞争抑制（零空闲开销：仅打开期挂载）

    private func installMonitorsIfNeeded() {
        removeMonitors()

        globalMouseMonitor = NSEvent.addGlobalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.isPresented, !self.isClosing else { return }
                let mouse = NSEvent.mouseLocation
                if self.statusBarWindows().contains(where: { $0.frame.contains(mouse) }) {
                    return
                }
                self.dismiss(animated: true, reason: "clickOutsideGlobal")
            }
        }

        localEventMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown, .keyDown]
        ) { [weak self] event in
            let consumed = MainActor.assumeIsolated {
                guard let self else { return false }
                return self.handleLocalEvent(event)
            }
            return consumed ? nil : event
        }

        spaceObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.isPresented else { return }
                self.dismiss(animated: true, reason: "spaceChange")
            }
        }

        appActivateObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            let pid = (note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.processIdentifier
            MainActor.assumeIsolated {
                guard let self, self.isPresented else { return }
                if let pid, pid == ProcessInfo.processInfo.processIdentifier {
                    return
                }
                self.dismiss(animated: true, reason: "appDeactivate")
            }
        }

        colorHistoryObserver = NotificationCenter.default.addObserver(
            forName: ColorHistoryStore.didChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.isPresented else { return }
                let liveColors = ColorHistoryStore.entries()
                if self.viewModel.colorHistory != liveColors {
                    let emptyChanged = self.viewModel.colorHistory.isEmpty != liveColors.isEmpty
                    self.viewModel.colorHistory = liveColors
                    if emptyChanged {
                        self.relayoutPreservingTopEdge()
                    }
                }
            }
        }
    }

    private func removeMonitors() {
        if let globalMouseMonitor {
            NSEvent.removeMonitor(globalMouseMonitor)
            self.globalMouseMonitor = nil
        }
        if let localEventMonitor {
            NSEvent.removeMonitor(localEventMonitor)
            self.localEventMonitor = nil
        }
        if let spaceObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(spaceObserver)
            self.spaceObserver = nil
        }
        if let appActivateObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(appActivateObserver)
            self.appActivateObserver = nil
        }
        if let colorHistoryObserver {
            NotificationCenter.default.removeObserver(colorHistoryObserver)
            self.colorHistoryObserver = nil
        }
    }

    /// 返回 true 表示事件已消费（不继续派发）
    private func handleLocalEvent(_ event: NSEvent) -> Bool {
        guard isPresented, !isClosing, let panel else { return false }

        switch event.type {
        case .leftMouseDown, .rightMouseDown:
            if event.window !== panel {
                if let eventWindow = event.window, isStatusBarWindow(eventWindow) {
                    // 透传给 StatusBarWindow 内已挂接的 NSStatusBarButton，由 handleStatusBarButtonClick 单源切换
                    return false
                }
                dismiss(animated: true, reason: "clickOutsideLocal")
            }
            return false

        case .keyDown:
            guard panel.isVisible, panel.isKeyWindow else { return false }
            let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            let key = event.charactersIgnoringModifiers?.lowercased()

            if event.keyCode == 53 && modifiers.isEmpty {
                dismiss(animated: true, reason: "escape")
                return true
            }
            if modifiers == .command && key == "w" {
                dismiss(animated: true, reason: "cmdW")
                return true
            }
            if modifiers == .command && key == "," {
                if viewModel.permissionGranted {
                    runImmediateAction {
                        Log.event(.tray, "tray.action", ["item": "openSettings"])
                        SettingsWindowController.shared.show(store: UserDefaultsSettingsStore())
                    }
                    return true
                }
                return false
            }
            if modifiers == .command && key == "q" {
                runImmediateAction {
                    Log.event(.tray, "tray.action", ["item": "quit"])
                    SnapcutQuitController.quit()
                }
                return true
            }
            return false

        default:
            return false
        }
    }
}

// MARK: - 菜单面板 SwiftUI 内容（完整保留原视觉与交互语义）

@MainActor
private struct TrayPopoverBodyView: View {
    @ObservedObject var viewModel: TrayMenuViewModel
    let onCloseAnimated: @MainActor () -> Void
    let onDismissImmediate: @MainActor () -> Void
    let onRunCapture: @MainActor (@escaping @MainActor () -> Void) -> Void
    let onClearColors: @MainActor () -> Void

    private var appVersion: String {
        (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? "?"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.s2) {
            headerBar

            if !viewModel.permissionGranted {
                permissionCard
                hairDivider
                footerBar(showSettings: false)
            } else {
                authorizedContent
            }
        }
        .padding(10)
        .frame(width: TrayMotionMetrics.cardWidth)
        .focusEffectDisabled()
    }

    // MARK: - 顶部品牌栏

    private var headerBar: some View {
        HStack(spacing: DesignTokens.Spacing.s2) {
            HStack(spacing: 6) {
                Image(nsImage: NSApp.applicationIconImage)
                    .resizable()
                    .interpolation(.high)
                    .frame(width: 22, height: 22)
                    .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))

                Text("Snapcut")
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(Color(nsColor: DesignTokens.label1))

                Text("v\(appVersion)")
                    .font(.system(size: 10.5, weight: .medium).monospacedDigit())
                    .foregroundStyle(Color(nsColor: DesignTokens.label3))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(
                        Capsule()
                            .fill(Color(nsColor: DesignTokens.fillKbd))
                    )
            }

            Spacer(minLength: DesignTokens.Spacing.s2)

            TrayHeaderCapsuleButton(
                title: "更新",
                systemImage: "arrow.triangle.2.circlepath"
            ) {
                runImmediateAction {
                    Log.event(.tray, "tray.action", ["item": "checkUpdates"])
                    AppCoordinatorShared.deps?.updating.checkForUpdates()
                }
            }
            .help("检查更新…")
        }
    }

    // MARK: - 已授权主内容

    @ViewBuilder
    private var authorizedContent: some View {
        if viewModel.isRecordingActive {
            recordingBanner
        } else if viewModel.hasClipboardImage {
            clipboardBanner
        }

        captureGrid
        hairDivider
        secondaryList
        if !viewModel.colorHistory.isEmpty {
            recentColorsBar
        }
        hairDivider
        footerBar(showSettings: true)
    }

    // MARK: - 场景动态条

    private var permissionCard: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.s2) {
            HStack(alignment: .top, spacing: DesignTokens.Spacing.s2) {
                Image(systemName: "shield.lefthalf.filled")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(Color(nsColor: DesignTokens.statusWarn))
                    .padding(.top, 1)

                VStack(alignment: .leading, spacing: 2) {
                    Text("需要屏幕录制权限")
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(Color(nsColor: DesignTokens.label1))

                    Text("授予权限后即可截图、贴图与录屏")
                        .font(.system(size: 11))
                        .foregroundStyle(Color(nsColor: DesignTokens.label2))
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            TrayAccentButton(title: "去授权…") {
                runImmediateAction {
                    Log.event(.tray, "tray.action", ["item": "authorize"])
                    AppCoordinatorShared.deps?.permission.request()
                }
            }
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: DesignTokens.Radius.lg, style: .continuous)
                .fill(Color(nsColor: DesignTokens.fillCard))
        )
        .overlay(
            RoundedRectangle(cornerRadius: DesignTokens.Radius.lg, style: .continuous)
                .stroke(Color(nsColor: DesignTokens.stroke), lineWidth: 0.5)
        )
    }

    private var recordingBanner: some View {
        HStack(spacing: DesignTokens.Spacing.s2) {
            HStack(spacing: 6) {
                Circle()
                    .fill(Color(nsColor: DesignTokens.statusError))
                    .frame(width: 7, height: 7)

                Text("正在录制")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Color(nsColor: DesignTokens.label1))
                    .lineLimit(1)
            }

            Spacer(minLength: DesignTokens.Spacing.s1)

            HStack(spacing: DesignTokens.Spacing.s1) {
                TrayBannerPillButton(
                    title: "停止",
                    systemImage: "stop.fill",
                    tone: .solidError
                ) {
                    runImmediateAction {
                        Log.event(.tray, "tray.action", ["item": "stopRecording"])
                        AppCoordinatorShared.coordinator?.stopActiveRecording()
                    }
                }

                TrayBannerPillButton(
                    title: "放弃",
                    systemImage: "xmark",
                    tone: .ghost
                ) {
                    runImmediateAction {
                        Log.event(.tray, "tray.action", ["item": "cancelRecording"])
                        AppCoordinatorShared.coordinator?.cancelActiveRecording()
                    }
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(
            RoundedRectangle(cornerRadius: DesignTokens.Radius.lg, style: .continuous)
                .fill(Color(nsColor: DesignTokens.statusError).opacity(0.12))
        )
        .overlay(
            RoundedRectangle(cornerRadius: DesignTokens.Radius.lg, style: .continuous)
                .stroke(Color(nsColor: DesignTokens.statusError).opacity(0.28), lineWidth: 0.5)
        )
    }

    private var clipboardBanner: some View {
        HStack(spacing: 6) {
            Image(systemName: "doc.on.clipboard")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(Color(nsColor: DesignTokens.accent))

            Text("剪贴板有图片")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(Color(nsColor: DesignTokens.label1))
                .lineLimit(1)

            Spacer(minLength: DesignTokens.Spacing.s1)

            HStack(spacing: DesignTokens.Spacing.s1) {
                TrayBannerPillButton(
                    title: "贴图划词",
                    systemImage: "text.viewfinder",
                    tone: .subtle
                ) {
                    runImmediateAction {
                        Log.event(.tray, "tray.action", ["item": "pinClipboard"])
                        AppCoordinatorShared.coordinator?.pinClipboardImageWithLiveText()
                    }
                }

                TrayBannerPillButton(
                    title: "取字",
                    systemImage: "doc.text.viewfinder",
                    tone: .subtle
                ) {
                    runImmediateAction {
                        Log.event(.tray, "tray.action", ["item": "ocrClipboard"])
                        AppCoordinatorShared.coordinator?.ocrClipboardImage()
                    }
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(
            RoundedRectangle(cornerRadius: DesignTokens.Radius.lg, style: .continuous)
                .fill(Color(nsColor: DesignTokens.accentSoft))
        )
        .overlay(
            RoundedRectangle(cornerRadius: DesignTokens.Radius.lg, style: .continuous)
                .stroke(Color(nsColor: DesignTokens.accent).opacity(0.22), lineWidth: 0.5)
        )
    }

    // MARK: - 核心 2×2 磁贴网格

    private var captureGrid: some View {
        let columns = [
            GridItem(.flexible(), spacing: DesignTokens.Spacing.s2),
            GridItem(.flexible(), spacing: DesignTokens.Spacing.s2),
        ]

        return LazyVGrid(columns: columns, spacing: DesignTokens.Spacing.s2) {
            TrayTileButton(
                title: "截取区域",
                systemImage: "viewfinder",
                hotkeyCombo: viewModel.currentSettings.hotkeyRegion,
                isPrimary: false
            ) {
                onRunCapture {
                    Log.event(.tray, "tray.action", ["item": "captureRegion"])
                    AppCoordinatorShared.coordinator?.beginRegionCapture(source: "tray")
                }
            }

            TrayTileButton(
                title: "截取全屏",
                systemImage: "rectangle.inset.filled",
                hotkeyCombo: viewModel.currentSettings.hotkeyFullScreen,
                isPrimary: false
            ) {
                onRunCapture {
                    Log.event(.tray, "tray.action", ["item": "captureFullScreen"])
                    AppCoordinatorShared.coordinator?.beginFullScreenCapture()
                }
            }

            TrayTileButton(
                title: "录制视频",
                systemImage: "video",
                hotkeyCombo: viewModel.currentSettings.hotkeyRecordVideo,
                isPrimary: false
            ) {
                onRunCapture {
                    Log.event(.tray, "tray.action", ["item": "recordVideo"])
                    AppCoordinatorShared.coordinator?.beginRegionRecording(format: .mp4)
                }
            }

            TrayTileButton(
                title: "录制 GIF",
                systemImage: "play.square.stack",
                hotkeyCombo: viewModel.currentSettings.hotkeyRecordGIF,
                isPrimary: false
            ) {
                onRunCapture {
                    Log.event(.tray, "tray.action", ["item": "recordGIF"])
                    AppCoordinatorShared.coordinator?.beginRegionRecording(format: .gif)
                }
            }
        }
    }

    // MARK: - 次级工具与历史列表（单列原生 macOS 菜单风格）

    private var secondaryList: some View {
        VStack(spacing: 2) {
            TrayMenuRowButton(
                title: "视觉记忆",
                systemImage: "clock.arrow.circlepath",
                hotkeyCombo: viewModel.currentSettings.hotkeyHistorySpotlight,
                showsDisclosure: false
            ) {
                runImmediateAction {
                    Log.event(.tray, "tray.action", ["item": "historySpotlight"])
                    AppCoordinatorShared.coordinator?.toggleHistorySpotlight()
                }
            }
            .help("搜索截图与录屏视觉记忆")

            if viewModel.currentSettings.textClipboardEnabled {
                TrayMenuRowButton(
                    title: "文本历史",
                    systemImage: "doc.on.clipboard",
                    hotkeyCombo: viewModel.currentSettings.hotkeyTextClipboard,
                    showsDisclosure: false
                ) {
                    runImmediateAction {
                        Log.event(.tray, "tray.action", ["item": "textClipboard"])
                        AppCoordinatorShared.coordinator?.toggleTextClipboardSpotlight()
                    }
                }
                .help("搜索复制的文字与取字历史")
            }

            TrayMenuRowButton(
                title: "延时 3 秒截图",
                systemImage: "timer",
                hotkeyCombo: nil,
                showsDisclosure: false
            ) {
                onRunCapture {
                    Log.event(.tray, "tray.action", ["item": "captureDelayed"])
                    AppCoordinatorShared.coordinator?.beginDelayedCapture(seconds: 3)
                }
            }
            .help("延时 3 秒截取区域")

            TrayMenuRowButton(
                title: "视频裁剪 / 转 GIF…",
                systemImage: "film.stack",
                hotkeyCombo: nil,
                showsDisclosure: true
            ) {
                runImmediateAction {
                    Log.event(.tray, "tray.action", ["item": "openExternalVideo"])
                    AppCoordinatorShared.coordinator?.openLocalVideoForTrimOrGIF()
                }
            }
            .help("打开本地视频裁剪、压缩或转 GIF")
        }
    }

    // MARK: - 最近取色条（单行 30pt 微型色点条）

    private var recentColorsBar: some View {
        HStack(spacing: DesignTokens.Spacing.s2) {
            HStack(spacing: 4) {
                Image(systemName: "eyedropper")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(Color(nsColor: DesignTokens.label3))

                Text("取色")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(Color(nsColor: DesignTokens.label2))
            }
            .fixedSize(horizontal: true, vertical: false)

            HStack(spacing: 5) {
                ForEach(Array(viewModel.colorHistory.prefix(ColorHistoryStack.defaultCapacity)), id: \.hexString) { entry in
                    let formatted = ColorHistoryStore.formatted(entry, format: viewModel.colorCopyFormat)
                    let secondary = viewModel.colorCopyFormat == .hex
                        ? "RGB(\(entry.r), \(entry.g), \(entry.b))"
                        : entry.hexString
                    TrayColorSwatchButton(entry: entry, formatted: formatted) {
                        runImmediateAction {
                            _ = ClipboardWriter.writeText(formatted)
                            _ = TextClipboardStore.shared.record(
                                text: formatted,
                                sourceApp: "Snapcut",
                                sourceBundleID: Bundle.main.bundleIdentifier,
                                origin: .snapcutColor
                            )
                            CaptureSoundPlayer.play()
                            Log.event(.tray, "tray.action", [
                                "item": "copyRecentColor",
                                "format": viewModel.colorCopyFormat.rawValue,
                                "value": formatted,
                            ])
                            CaptureToast.showColorCopied(
                                formatted: formatted,
                                secondary: secondary,
                                r: Int(entry.r),
                                g: Int(entry.g),
                                b: Int(entry.b)
                            )
                        }
                    }
                }
            }

            Spacer(minLength: DesignTokens.Spacing.s1)

            TrayClearColorsButton {
                ColorHistoryStore.clear()
                viewModel.colorHistory = []
                Log.event(.tray, "tray.action", ["item": "clearColorHistory"])
                onClearColors()
            }
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 5)
        .frame(minHeight: 30, maxHeight: 30)
        .background(
            RoundedRectangle(cornerRadius: DesignTokens.Radius.md, style: .continuous)
                .fill(Color(nsColor: DesignTokens.fillCard))
        )
        .overlay(
            RoundedRectangle(cornerRadius: DesignTokens.Radius.md, style: .continuous)
                .stroke(Color(nsColor: DesignTokens.stroke), lineWidth: 0.5)
        )
    }

    // MARK: - 底栏

    private var hairDivider: some View {
        Rectangle()
            .fill(Color(nsColor: DesignTokens.hair))
            .frame(height: 0.5)
    }

    private func footerBar(showSettings: Bool) -> some View {
        HStack(spacing: DesignTokens.Spacing.s2) {
            if showSettings {
                TrayFooterButton(
                    title: "偏好设置…",
                    systemImage: "gearshape",
                    shortcutHint: "⌘,",
                    isDestructive: false
                ) {
                    runImmediateAction {
                        Log.event(.tray, "tray.action", ["item": "openSettings"])
                        SettingsWindowController.shared.show(store: UserDefaultsSettingsStore())
                    }
                }
            }

            Spacer(minLength: DesignTokens.Spacing.s2)

            TrayFooterButton(
                title: "退出",
                systemImage: "power",
                shortcutHint: "⌘Q",
                isDestructive: true
            ) {
                runImmediateAction {
                    Log.event(.tray, "tray.action", ["item": "quit"])
                    SnapcutQuitController.quit()
                }
            }
        }
    }

    private func runImmediateAction(_ action: @escaping @MainActor () -> Void) {
        onDismissImmediate()
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                action()
            }
        }
    }
}

// MARK: - 子组件与 Tactile 手感

private struct KeycapBadge: View {
    let combo: String

    private var formatted: String {
        let trimmed = combo.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        return HotkeySpec.compactDisplay(trimmed)
    }

    var body: some View {
        if !formatted.isEmpty {
            Text(formatted)
                .font(.system(size: 10, weight: .medium, design: .monospaced))
                .foregroundStyle(Color(nsColor: DesignTokens.label2))
                .lineLimit(1)
                .padding(.horizontal, 5)
                .padding(.vertical, 2)
                .background(
                    RoundedRectangle(cornerRadius: DesignTokens.Radius.kbd, style: .continuous)
                        .fill(Color(nsColor: DesignTokens.fillKbd))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: DesignTokens.Radius.kbd, style: .continuous)
                        .stroke(Color(nsColor: DesignTokens.stroke), lineWidth: 0.5)
                )
        }
    }
}

private struct TrayTileButton: View {
    let title: String
    let systemImage: String
    let hotkeyCombo: String
    let isPrimary: Bool
    let action: () -> Void

    @State private var isHovered = false

    private var fillColor: Color {
        if isHovered {
            return Color(nsColor: DesignTokens.fillHover)
        }
        return isPrimary
            ? Color(nsColor: DesignTokens.accentSoft)
            : Color(nsColor: DesignTokens.fillCard)
    }

    private var strokeColor: Color {
        if isHovered {
            return Color(nsColor: DesignTokens.stroke)
        }
        return isPrimary
            ? Color(nsColor: DesignTokens.accent).opacity(0.20)
            : Color.clear
    }

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 0) {
                HStack(alignment: .center, spacing: 4) {
                    Image(systemName: systemImage)
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(
                            Color(nsColor: isPrimary ? DesignTokens.accent : DesignTokens.label1)
                        )

                    Spacer(minLength: 4)

                    KeycapBadge(combo: hotkeyCombo)
                }

                Spacer(minLength: 2)

                Text(title)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(Color(nsColor: DesignTokens.label1))
                    .lineLimit(1)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .frame(maxWidth: .infinity, minHeight: 54, maxHeight: 54, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: DesignTokens.Radius.lg, style: .continuous)
                    .fill(fillColor)
            )
            .overlay(
                RoundedRectangle(cornerRadius: DesignTokens.Radius.lg, style: .continuous)
                    .stroke(strokeColor, lineWidth: 0.5)
            )
            .contentShape(RoundedRectangle(cornerRadius: DesignTokens.Radius.lg, style: .continuous))
        }
        .buttonStyle(TactileTileButtonStyle())
        .onHover { hovering in
            withAnimation(.easeOut(duration: 0.12)) {
                isHovered = hovering
            }
        }
    }
}

private struct TrayMenuRowButton: View {
    let title: String
    let systemImage: String
    let hotkeyCombo: String?
    let showsDisclosure: Bool
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: DesignTokens.Spacing.s2) {
                Image(systemName: systemImage)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(Color(nsColor: isHovered ? DesignTokens.label1 : DesignTokens.label2))
                    .frame(width: 18, alignment: .center)

                Text(title)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(Color(nsColor: DesignTokens.label1))
                    .lineLimit(1)

                Spacer(minLength: DesignTokens.Spacing.s2)

                if let hotkeyCombo {
                    KeycapBadge(combo: hotkeyCombo)
                        .fixedSize(horizontal: true, vertical: false)
                } else if showsDisclosure {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(Color(nsColor: DesignTokens.label3))
                }
            }
            .padding(.horizontal, 8)
            .frame(maxWidth: .infinity, minHeight: 30, maxHeight: 30, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: DesignTokens.Radius.md, style: .continuous)
                    .fill(isHovered ? Color(nsColor: DesignTokens.fillHover) : Color.clear)
            )
            .contentShape(RoundedRectangle(cornerRadius: DesignTokens.Radius.md, style: .continuous))
        }
        .buttonStyle(TactileTileButtonStyle())
        .onHover { hovering in
            withAnimation(.easeOut(duration: 0.12)) {
                isHovered = hovering
            }
        }
    }
}

private struct TrayHeaderCapsuleButton: View {
    let title: String
    let systemImage: String
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: systemImage)
                    .font(.system(size: 10.5, weight: .medium))
                Text(title)
                    .font(.system(size: 11, weight: .medium))
            }
            .foregroundStyle(Color(nsColor: DesignTokens.label2))
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(
                Capsule()
                    .fill(isHovered ? Color(nsColor: DesignTokens.fillHover) : Color(nsColor: DesignTokens.fillKbd))
            )
            .contentShape(Capsule())
        }
        .buttonStyle(TactileTileButtonStyle())
        .onHover { hovering in
            withAnimation(.easeOut(duration: 0.12)) {
                isHovered = hovering
            }
        }
    }
}

private struct TrayBannerPillButton: View {
    enum Tone {
        case solidError
        case ghost
        case subtle
    }

    let title: String
    let systemImage: String
    let tone: Tone
    let action: () -> Void

    @State private var isHovered = false

    private var foregroundColor: Color {
        switch tone {
        case .solidError:
            return Color(nsColor: DesignTokens.labelOnAccent)
        case .ghost:
            return Color(nsColor: DesignTokens.label2)
        case .subtle:
            return Color(nsColor: DesignTokens.label1)
        }
    }

    private var backgroundColor: Color {
        switch tone {
        case .solidError:
            return isHovered
                ? Color(nsColor: DesignTokens.statusError).opacity(0.85)
                : Color(nsColor: DesignTokens.statusError)
        case .ghost:
            return isHovered ? Color(nsColor: DesignTokens.fillHover) : Color.clear
        case .subtle:
            return isHovered ? Color(nsColor: DesignTokens.fillHover) : Color(nsColor: DesignTokens.fill)
        }
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 3) {
                Image(systemName: systemImage)
                    .font(.system(size: 10, weight: .semibold))
                Text(title)
                    .font(.system(size: 11, weight: .medium))
                    .lineLimit(1)
            }
            .foregroundStyle(foregroundColor)
            .fixedSize(horizontal: true, vertical: false)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(
                Capsule()
                    .fill(backgroundColor)
            )
            .overlay(
                Capsule()
                    .stroke(
                        tone == .ghost && !isHovered ? Color(nsColor: DesignTokens.stroke) : Color.clear,
                        lineWidth: 0.5
                    )
            )
            .contentShape(Capsule())
        }
        .buttonStyle(TactileTileButtonStyle())
        .onHover { hovering in
            withAnimation(.easeOut(duration: 0.12)) {
                isHovered = hovering
            }
        }
    }
}

private struct TrayAccentButton: View {
    let title: String
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(Color(nsColor: DesignTokens.labelOnAccent))
                .frame(maxWidth: .infinity)
                .frame(height: 30)
                .background(
                    RoundedRectangle(cornerRadius: DesignTokens.Radius.primaryButton, style: .continuous)
                        .fill(Color(nsColor: isHovered ? DesignTokens.accentHover : DesignTokens.accent))
                )
                .contentShape(RoundedRectangle(cornerRadius: DesignTokens.Radius.primaryButton, style: .continuous))
        }
        .buttonStyle(TactileTileButtonStyle())
        .onHover { hovering in
            withAnimation(.easeOut(duration: 0.12)) {
                isHovered = hovering
            }
        }
    }
}

private struct TrayFooterButton: View {
    let title: String
    let systemImage: String
    let shortcutHint: String
    let isDestructive: Bool
    let action: () -> Void

    @State private var isHovered = false

    private var tintColor: Color {
        if isDestructive && isHovered {
            return Color(nsColor: DesignTokens.statusError)
        }
        return Color(nsColor: isHovered ? DesignTokens.label1 : DesignTokens.label2)
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: systemImage)
                    .font(.system(size: 11.5, weight: .medium))

                Text(title)
                    .font(.system(size: 12, weight: .medium))

                Text(shortcutHint)
                    .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                    .foregroundStyle(
                        isDestructive && isHovered
                            ? Color(nsColor: DesignTokens.statusError).opacity(0.8)
                            : Color(nsColor: DesignTokens.label3)
                    )
            }
            .foregroundStyle(tintColor)
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(
                        isHovered
                            ? (isDestructive
                                ? Color(nsColor: DesignTokens.statusError).opacity(0.10)
                                : Color(nsColor: DesignTokens.fillHover))
                            : Color.clear
                    )
            )
            .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
        }
        .buttonStyle(TactileTileButtonStyle())
        .onHover { hovering in
            withAnimation(.easeOut(duration: 0.12)) {
                isHovered = hovering
            }
        }
    }
}

private struct TactileTileButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.975 : 1.0)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

private struct TrayColorSwatchButton: View {
    let entry: ColorHistoryEntry
    let formatted: String
    let action: () -> Void

    @State private var isHovered = false

    private var fillColor: Color {
        Color(
            red: Double(entry.r) / 255.0,
            green: Double(entry.g) / 255.0,
            blue: Double(entry.b) / 255.0
        )
    }

    var body: some View {
        Button(action: action) {
            Circle()
                .fill(fillColor)
                .frame(width: 14, height: 14)
                .overlay(
                    Circle()
                        .stroke(
                            Color(nsColor: DesignTokens.stroke),
                            lineWidth: 0.5
                        )
                )
                .scaleEffect(isHovered ? 1.14 : 1.0)
                .animation(.easeOut(duration: 0.12), value: isHovered)
                .contentShape(Circle())
        }
        .buttonStyle(TactileTileButtonStyle())
        .onHover { hovering in
            isHovered = hovering
        }
        .help(formatted)
        .accessibilityLabel("复制颜色 \(formatted)")
    }
}

private struct TrayClearColorsButton: View {
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            Image(systemName: "xmark")
                .font(.system(size: 9.5, weight: .semibold))
                .foregroundStyle(Color(nsColor: isHovered ? DesignTokens.label1 : DesignTokens.label3))
                .frame(width: 18, height: 18)
                .background(
                    Circle()
                        .fill(isHovered ? Color(nsColor: DesignTokens.fillHover) : Color.clear)
                )
                .contentShape(Circle())
        }
        .buttonStyle(TactileTileButtonStyle())
        .onHover { hovering in
            withAnimation(.easeOut(duration: 0.12)) {
                isHovered = hovering
            }
        }
        .help("清空最近取色")
        .accessibilityLabel("清空最近取色")
    }
}
