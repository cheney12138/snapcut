import AppKit
import Carbon.HIToolbox
import CoreGraphics
import QuartzCore

/// 录屏演示增强叠加层（M6 · #8）：鼠标点击涟漪 + 按键浮标（Keystroke HUD）
///
/// ## 为什么是「独立的透明叠加窗」而不是逐帧绘制
/// 录制器默认进程级排除 Snapcut 全部窗口（控制条 / 选区框 / Toast）。本类在录制选区
/// `regionGlobal` 上盖一个 `ignoresMouseEvents = true` 的透明窗，把它的 `CGWindowID`
/// 通过 `ScreenRecordingRequest.includedOverlayWindowIDs` 交给 SCK 的
/// `SCContentFilter(exceptingWindows:)` 重新放回画面——于是：
/// - 录制者肉眼**所见即所得**（弹窗就在屏幕上，不是后期合成）；
/// - MP4 与 GIF 天然同源，零逐帧 CPU 回读开销，60fps 不掉帧；
/// - 控制条 / 红框 / Toast 依然 100% 排除不入镜。
///
/// ## 权限与隐私
/// - 点击涟漪：`NSEvent` 全局鼠标监听，**0 额外权限**；
/// - 按键浮标：全局 `keyDown` 需要辅助功能权限（未授权时监听静默失效，不崩不弹窗；
///   引导由控制条回调负责，见 `RecordingControlBar.Callbacks.onKeystrokePermissionNeeded`）；
/// - 安全输入态（密码框 / `IsSecureEventInputEnabled()` 为真）时**整段静默**，
///   并把格式化口径锁在 `shortcutsOnly = true`（只回显 ⌘/⌃/⌥ 组合键与功能键，
///   普通打字永不上屏），杜绝把密码与聊天内容录进视频。
///
/// ## 生命周期纪律
/// - `start()` 必须在 `recorder.start(request:)` **之前**调用（并完成 `orderFrontRegardless()`），
///   否则 `SCShareableContent` 还列举不到这个窗口，白名单命中数为 0；
/// - `stop()` 严格移除全部 `NSEvent` monitor、停掉计时器、`orderOut` + `close`，可安全重复调用；
/// - 两个开关都为 false 时**根本不建窗也不装监听**，普通录屏零额外开销。
@MainActor
final class RecordingDemoOverlayController {
    // MARK: - 视觉常量

    private enum Style {
        /// 涟漪扩散直径：14pt → 46pt
        static let rippleMinDiameter: CGFloat = 14
        static let rippleMaxDiameter: CGFloat = 46
        static let rippleDuration: TimeInterval = 0.36
        /// 涟漪线宽（视觉细环，不抢内容）
        static let rippleLineWidth: CGFloat = 1.5
        /// 同时存在的涟漪上限（超过即回收最旧的，防快速连点堆层）
        static let maxRipples = 6
        static let rippleLifetime: TimeInterval = 0.6
        /// 拖拽跟随光点
        static let dragDotDiameter: CGFloat = 9
        static let dragHaloDiameter: CGFloat = 22
        /// HUD 胶囊
        static let capsuleHeight: CGFloat = 26
        static let capsuleCornerRadius: CGFloat = 13
        static let capsuleSpacing: CGFloat = 8
        /// 距录制选区底边
        static let hudBottomInset: CGFloat = 18
        static let hudFadeOutDuration: TimeInterval = 0.28
        /// 高频刷新周期（涟漪回收 + HUD 过期判断；10Hz 足够且几乎零成本）
        static let tickInterval: TimeInterval = 0.1
        /// HUD 胶囊 TTL（静止 1.4s 后淡出）
        static let hudTTL: TimeInterval = 1.4
    }

    // MARK: - 输入

    /// 录制选区（AppKit 全局坐标）
    private let regionGlobal: CGRect
    private let showClickRipple: Bool
    private let showKeystrokeHUD: Bool

    // MARK: - 窗口与图层

    private var window: RecordingDemoOverlayWindow?
    private var rootView: RecordingDemoOverlayRootView?
    private var hudStack: NSStackView?
    private var hudCapsules: [UUID: KeystrokeHUDCapsuleView] = [:]
    private var rippleRecords: [(layer: CAShapeLayer, bornAt: TimeInterval)] = []
    private var dragDotLayer: CAShapeLayer?
    private var dragHaloLayer: CAShapeLayer?

    // MARK: - 运行状态

    private var monitors: [Any] = []
    private var ticker: Timer?
    private var timeline = KeystrokeHUDTimeline()
    private var isPaused = false
    private var isStopped = false
    private var didLogSecureInputSuppression = false

    init(regionGlobal: CGRect, showClickRipple: Bool, showKeystrokeHUD: Bool) {
        self.regionGlobal = regionGlobal
        self.showClickRipple = showClickRipple
        self.showKeystrokeHUD = showKeystrokeHUD
    }

    /// 单调时钟（秒）：统一给涟漪回收与 HUD 时间线计时，避免墙钟跳变导致胶囊永不过期
    private var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

    // MARK: - 生命周期

    /// 上屏并返回可传给 `ScreenRecordingRequest.includedOverlayWindowIDs` 的窗口 ID
    ///
    /// 返回 `nil` 有两种正常情况：① 两个开关都关（不建窗）；② 窗口未成功拿到 windowNumber。
    /// 重复调用返回同一个窗口 ID（幂等）。
    @discardableResult
    func start() -> CGWindowID? {
        if isStopped { return nil }
        if let existing = window, existing.windowNumber > 0 {
            return CGWindowID(existing.windowNumber)
        }
        guard showClickRipple || showKeystrokeHUD else {
            Log.event(.recording, "recording.demoOverlay.skip", ["reason": "bothDisabled"])
            return nil
        }

        buildWindow()
        // 先上屏再读 windowNumber：SCK 只能列举到已经在屏幕上的窗口
        window?.orderFrontRegardless()
        installMonitors()
        startTicker()

        let windowID = window.map { CGWindowID($0.windowNumber) } ?? 0
        Log.event(.recording, "recording.demoOverlay.start", [
            "windowID": "\(windowID)",
            "ripple": showClickRipple ? "1" : "0",
            "keystrokeHUD": showKeystrokeHUD ? "1" : "0",
            "regionW": String(format: "%.0f", regionGlobal.width),
            "regionH": String(format: "%.0f", regionGlobal.height),
        ])
        return windowID > 0 ? windowID : nil
    }

    /// 暂停期静默：不再处理任何新事件，HUD 与拖拽光点立即收起（已在飞的涟漪自然淡完）
    func setPaused(_ paused: Bool) {
        guard !isStopped, isPaused != paused else { return }
        isPaused = paused
        if paused {
            endDragDot(removeImmediately: true)
            hudStack?.isHidden = true
        } else {
            hudStack?.isHidden = false
        }
    }

    /// 收尾：移除全部 monitor、停计时器、关窗。可安全重复调用。
    func stop() {
        guard !isStopped else { return }
        isStopped = true

        removeMonitors()
        ticker?.invalidate()
        ticker = nil

        dragDotLayer?.removeFromSuperlayer()
        dragHaloLayer?.removeFromSuperlayer()
        dragDotLayer = nil
        dragHaloLayer = nil

        for (_, capsule) in hudCapsules {
            capsule.removeFromSuperview()
        }
        hudCapsules.removeAll()
        rippleRecords.removeAll()
        timeline = KeystrokeHUDTimeline()

        if let window {
            window.orderOut(nil)
            window.close()
        }
        window = nil
        rootView = nil
        hudStack = nil

        Log.event(.recording, "recording.demoOverlay.stop")
    }

    // MARK: - 构建

    private func buildWindow() {
        let win = RecordingDemoOverlayWindow(
            contentRect: regionGlobal,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        win.isOpaque = false
        win.backgroundColor = .clear
        win.ignoresMouseEvents = true
        win.hasShadow = false
        win.level = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue + 1)
        win.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        // readOnly：允许被 SCK 采集（onlyIfOwnerOfCopyOfAllowed 之类会把它挡在画面外）
        win.sharingType = .readOnly
        win.isReleasedWhenClosed = false
        win.animationBehavior = .none
        win.appearance = NSAppearance(named: .darkAqua)

        let root = RecordingDemoOverlayRootView(frame: CGRect(origin: .zero, size: regionGlobal.size))
        root.wantsLayer = true
        root.layer?.backgroundColor = NSColor.clear.cgColor
        root.autoresizingMask = [.width, .height]
        win.contentView = root
        rootView = root

        if showKeystrokeHUD {
            buildHUD(in: root)
        }
        window = win
    }

    private func buildHUD(in root: NSView) {
        let stack = NSStackView()
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = Style.capsuleSpacing
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.isHidden = isPaused
        root.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: root.centerXAnchor),
            // 非翻转坐标系里 bottomAnchor + 正向 inset = 距底 18pt
            stack.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: Style.hudBottomInset),
        ])
        hudStack = stack
    }

    // MARK: - 事件监听

    private func installMonitors() {
        removeMonitors()

        if showClickRipple {
            let mask: NSEvent.EventTypeMask = [
                .leftMouseDown, .rightMouseDown, .otherMouseDown, .leftMouseDragged, .leftMouseUp,
            ]
            // 全局监听：被录制 App 里的点击（不需要任何额外权限）
            let global = NSEvent.addGlobalMonitorForEvents(matching: mask) { [weak self] event in
                // 先把非 Sendable 的 NSEvent 拆成标量再跨进主 actor（同 OverlayController 口径）
                let type = event.type
                let location = NSEvent.mouseLocation
                MainActor.assumeIsolated {
                    self?.handleMouse(type: type, globalLocation: location)
                }
            }
            // 本地监听：Snapcut 自己窗口上的点击（全局监听不覆盖本进程）
            let local = NSEvent.addLocalMonitorForEvents(matching: mask) { [weak self] event in
                let type = event.type
                let location = NSEvent.mouseLocation
                MainActor.assumeIsolated {
                    self?.handleMouse(type: type, globalLocation: location)
                }
                return event
            }
            if let global { monitors.append(global) }
            if let local { monitors.append(local) }
        }

        if showKeystrokeHUD {
            let global = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
                let keyCode = event.keyCode
                let flags = event.modifierFlags
                let characters = event.charactersIgnoringModifiers
                let isRepeat = event.isARepeat
                MainActor.assumeIsolated {
                    self?.handleKeyDown(
                        keyCode: keyCode,
                        modifierFlags: flags,
                        characters: characters,
                        isRepeat: isRepeat
                    )
                }
            }
            let local = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                let keyCode = event.keyCode
                let flags = event.modifierFlags
                let characters = event.charactersIgnoringModifiers
                let isRepeat = event.isARepeat
                MainActor.assumeIsolated {
                    self?.handleKeyDown(
                        keyCode: keyCode,
                        modifierFlags: flags,
                        characters: characters,
                        isRepeat: isRepeat
                    )
                }
                return event
            }
            if let global { monitors.append(global) }
            if let local { monitors.append(local) }
        }
    }

    private func removeMonitors() {
        for monitor in monitors {
            NSEvent.removeMonitor(monitor)
        }
        monitors.removeAll()
    }

    // MARK: - 鼠标 → 点击涟漪

    private func handleMouse(type: NSEvent.EventType, globalLocation: CGPoint) {
        guard !isPaused, showClickRipple, rootView != nil else { return }
        // 只呈现落在录制选区内的操作：区外点击与视频无关，不得干扰画面
        let isInside = regionGlobal.contains(globalLocation)
        let localPoint = CGPoint(
            x: globalLocation.x - regionGlobal.minX,
            y: globalLocation.y - regionGlobal.minY
        )

        switch type {
        case .leftMouseDown:
            guard isInside else { return }
            emitRipple(at: localPoint, tint: DesignTokens.accent)
            beginDragDot(at: localPoint, tint: DesignTokens.accent)
        case .rightMouseDown, .otherMouseDown:
            guard isInside else { return }
            // 琥珀橙区分右键菜单操作，演示右键交互时一目了然
            emitRipple(at: localPoint, tint: DesignTokens.statusWarn)
        case .leftMouseDragged:
            guard dragDotLayer != nil else { return }
            // 拖到选区外时把光点贴边钳制，避免"光点消失又突然出现"的闪烁
            moveDragDot(to: clampedToRegion(localPoint))
        case .leftMouseUp:
            endDragDot(removeImmediately: false)
        default:
            break
        }
    }

    private func clampedToRegion(_ point: CGPoint) -> CGPoint {
        let inset: CGFloat = Style.dragHaloDiameter / 2
        return CGPoint(
            x: min(max(point.x, inset), max(inset, regionGlobal.width - inset)),
            y: min(max(point.y, inset), max(inset, regionGlobal.height - inset))
        )
    }

    /// 画一次柔光涟漪：路径从 14pt 圆环扩散到 46pt，同时整层淡出（0.36s ease-out）
    private func emitRipple(at point: CGPoint, tint: NSColor) {
        guard let hostLayer = rootView?.layer else { return }

        if rippleRecords.count >= Style.maxRipples {
            let overflow = rippleRecords.count - Style.maxRipples + 1
            for record in rippleRecords.prefix(overflow) {
                record.layer.removeFromSuperlayer()
            }
            rippleRecords.removeFirst(overflow)
        }

        let maxD = Style.rippleMaxDiameter
        let minD = Style.rippleMinDiameter
        let layer = CAShapeLayer()
        layer.frame = CGRect(
            x: point.x - maxD / 2,
            y: point.y - maxD / 2,
            width: maxD,
            height: maxD
        )
        layer.strokeColor = tint.withAlphaComponent(0.92).cgColor
        layer.fillColor = tint.withAlphaComponent(0.12).cgColor
        layer.lineWidth = Style.rippleLineWidth
        layer.lineCap = .round
        // 末态 = 大圆 + 完全透明：动画被系统回收后图层也不会"弹回小圆又亮起"
        layer.path = CGPath(ellipseIn: CGRect(origin: .zero, size: CGSize(width: maxD, height: maxD)), transform: nil)
        layer.opacity = 0

        let pathAnimation = CABasicAnimation(keyPath: "path")
        pathAnimation.fromValue = CGPath(
            ellipseIn: CGRect(
                x: (maxD - minD) / 2,
                y: (maxD - minD) / 2,
                width: minD,
                height: minD
            ),
            transform: nil
        )
        pathAnimation.toValue = layer.path

        let fadeAnimation = CABasicAnimation(keyPath: "opacity")
        fadeAnimation.fromValue = 1.0
        fadeAnimation.toValue = 0.0

        let group = CAAnimationGroup()
        group.animations = [pathAnimation, fadeAnimation]
        group.duration = Style.rippleDuration
        group.timingFunction = CAMediaTimingFunction(name: .easeOut)
        group.fillMode = .forwards
        group.isRemovedOnCompletion = false

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        hostLayer.addSublayer(layer)
        CATransaction.commit()
        layer.add(group, forKey: "ripple")

        rippleRecords.append((layer: layer, bornAt: now))
    }

    private func beginDragDot(at point: CGPoint, tint: NSColor) {
        guard let hostLayer = rootView?.layer else { return }
        removeDragLayers()

        let halo = CAShapeLayer()
        halo.frame = CGRect(
            x: point.x - Style.dragHaloDiameter / 2,
            y: point.y - Style.dragHaloDiameter / 2,
            width: Style.dragHaloDiameter,
            height: Style.dragHaloDiameter
        )
        halo.path = CGPath(
            ellipseIn: CGRect(origin: .zero, size: CGSize(width: Style.dragHaloDiameter, height: Style.dragHaloDiameter)),
            transform: nil
        )
        halo.fillColor = tint.withAlphaComponent(0.16).cgColor
        halo.opacity = 0.9

        let dot = CAShapeLayer()
        dot.frame = CGRect(
            x: point.x - Style.dragDotDiameter / 2,
            y: point.y - Style.dragDotDiameter / 2,
            width: Style.dragDotDiameter,
            height: Style.dragDotDiameter
        )
        dot.path = CGPath(
            ellipseIn: CGRect(origin: .zero, size: CGSize(width: Style.dragDotDiameter, height: Style.dragDotDiameter)),
            transform: nil
        )
        dot.fillColor = tint.withAlphaComponent(0.55).cgColor
        dot.opacity = 0.95

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        hostLayer.addSublayer(halo)
        hostLayer.addSublayer(dot)
        CATransaction.commit()
        dragHaloLayer = halo
        dragDotLayer = dot
    }

    private func moveDragDot(to point: CGPoint) {
        guard let dot = dragDotLayer, let halo = dragHaloLayer else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        dot.frame = CGRect(
            x: point.x - Style.dragDotDiameter / 2,
            y: point.y - Style.dragDotDiameter / 2,
            width: Style.dragDotDiameter,
            height: Style.dragDotDiameter
        )
        halo.frame = CGRect(
            x: point.x - Style.dragHaloDiameter / 2,
            y: point.y - Style.dragHaloDiameter / 2,
            width: Style.dragHaloDiameter,
            height: Style.dragHaloDiameter
        )
        CATransaction.commit()
    }

    private func endDragDot(removeImmediately: Bool) {
        guard let dot = dragDotLayer, let halo = dragHaloLayer else {
            removeDragLayers()
            return
        }
        dragDotLayer = nil
        dragHaloLayer = nil
        if removeImmediately {
            dot.removeFromSuperlayer()
            halo.removeFromSuperlayer()
            return
        }
        // 松手渐隐：复用涟漪的回收队列（0.22s 淡完，tick 在 0.6s 内收掉图层）
        let stamp = now
        for shape in [dot, halo] {
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = shape.opacity
            fade.toValue = 0.0
            fade.duration = 0.22
            fade.timingFunction = CAMediaTimingFunction(name: .easeOut)
            fade.fillMode = .forwards
            fade.isRemovedOnCompletion = false
            shape.opacity = 0
            shape.add(fade, forKey: "dragFade")
            rippleRecords.append((layer: shape, bornAt: stamp))
        }
    }

    private func removeDragLayers() {
        dragDotLayer?.removeFromSuperlayer()
        dragHaloLayer?.removeFromSuperlayer()
        dragDotLayer = nil
        dragHaloLayer = nil
    }

    // MARK: - 键盘 → Keystroke HUD

    private func handleKeyDown(
        keyCode: UInt16,
        modifierFlags: NSEvent.ModifierFlags,
        characters: String?,
        isRepeat: Bool
    ) {
        guard !isPaused, showKeystrokeHUD, hudStack != nil else { return }

        // 安全输入态（密码框 / 系统认证）：一个字符都不许上屏
        if IsSecureEventInputEnabled() {
            if !didLogSecureInputSuppression {
                didLogSecureInputSuppression = true
                Log.event(.recording, "recording.keystrokeHUD.secureInput.suppressed")
            }
            return
        }

        let input = KeystrokeEventInput(
            keyCode: keyCode,
            modifiers: Self.hotkeyModifiers(from: modifierFlags),
            charactersIgnoringModifiers: characters,
            isRepeat: isRepeat
        )
        guard let token = KeystrokeFormatter.format(input, shortcutsOnly: true) else { return }
        timeline.push(label: token.label, at: now)
        syncHUD()
    }

    private static func hotkeyModifiers(from flags: NSEvent.ModifierFlags) -> HotkeyModifiers {
        var modifiers: HotkeyModifiers = []
        if flags.contains(.command) { modifiers.insert(.command) }
        if flags.contains(.shift) { modifiers.insert(.shift) }
        if flags.contains(.option) { modifiers.insert(.option) }
        if flags.contains(.control) { modifiers.insert(.control) }
        return modifiers
    }

    // MARK: - 定时收敛（涟漪回收 / HUD 过期）

    private func startTicker() {
        ticker?.invalidate()
        let timer = Timer.scheduledTimer(withTimeInterval: Style.tickInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        RunLoop.main.add(timer, forMode: .common)
        ticker = timer
    }

    private func tick() {
        guard !isStopped else { return }
        let stamp = now

        // 1. 回收已经淡完的涟漪图层（动画末态已是不可见，这里只是别让图层无限堆积）
        if !rippleRecords.isEmpty {
            var kept: [(layer: CAShapeLayer, bornAt: TimeInterval)] = []
            for record in rippleRecords {
                if stamp - record.bornAt >= Style.rippleLifetime {
                    record.layer.removeFromSuperlayer()
                } else {
                    kept.append(record)
                }
            }
            rippleRecords = kept
        }

        // 2. HUD 过期：静止 1.4s 后柔和淡出并移除
        guard showKeystrokeHUD else { return }
        let changed = timeline.pruneExpired(at: stamp, ttl: Style.hudTTL)
        if changed || !hudCapsules.isEmpty {
            syncHUD(now: stamp)
        }
    }

    // MARK: - HUD 视图同步

    private func syncHUD(now stamp: TimeInterval? = nil) {
        guard let stack = hudStack else { return }
        let time = stamp ?? now
        let liveIDs = Set(timeline.items.map(\.id))

        // 过期项：开始淡出，并在淡出时长后真正移除
        for (id, capsule) in hudCapsules where !liveIDs.contains(id) {
            if capsule.fadeOutStartedAt == nil {
                capsule.startFadeOut(duration: Style.hudFadeOutDuration)
                capsule.fadeOutStartedAt = time
            } else if time - (capsule.fadeOutStartedAt ?? time) >= Style.hudFadeOutDuration {
                stack.removeArrangedSubview(capsule)
                capsule.removeFromSuperview()
                hudCapsules.removeValue(forKey: id)
            }
        }

        // 新增项：入场淡入 + 轻微上浮
        for item in timeline.items where hudCapsules[item.id] == nil {
            let capsule = KeystrokeHUDCapsuleView(item: item)
            hudCapsules[item.id] = capsule
            stack.addArrangedSubview(capsule)
            capsule.playEnterAnimation()
        }

        // 计数更新（同键连击 ×N）
        for item in timeline.items {
            hudCapsules[item.id]?.update(item)
        }
    }
}

// MARK: - 叠加窗口 / 根视图

/// 透明点击穿透叠加窗：永不成为 key/main（录制中绝不抢被录制应用焦点）
private final class RecordingDemoOverlayWindow: NSWindow {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// 根视图：整窗点击穿透（双保险：窗口 ignoresMouseEvents + 这里 hitTest 恒 nil）
private final class RecordingDemoOverlayRootView: NSView {
    override var isOpaque: Bool { false }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

// MARK: - HUD 胶囊

/// 单枚按键胶囊：深色半透明毛玻璃 + 主键文案 + 连击 `×N` 徽标
private final class KeystrokeHUDCapsuleView: NSView {
    /// 淡出已开始的时刻（nil = 正在显示）；由控制器按 tick 时钟填写，避免用延时闭包捕获图层
    var fadeOutStartedAt: TimeInterval?

    private let glass: NSVisualEffectView
    private let label = NSTextField(labelWithString: "")
    private let badgeContainer = NSView()
    private let badgeLabel = NSTextField(labelWithString: "")

    init(item: KeystrokeHUDItem) {
        // 圆角直接交给 DesignTokens 生成长效 mask（自带 9-slice，胶囊宽度变化时圆角不糊）
        self.glass = DesignTokens.Mat.glass(material: .hudWindow, cornerRadius: 13)
        super.init(frame: .zero)
        wantsLayer = true
        appearance = NSAppearance(named: .darkAqua)

        glass.translatesAutoresizingMaskIntoConstraints = false
        glass.blendingMode = .behindWindow
        glass.state = .active
        glass.appearance = NSAppearance(named: .darkAqua)
        addSubview(glass)

        // 深色平铺半透明内衬（叠在毛玻璃上，压制背景亮度保证白字可读；同 fixedLightCrystalBlur 的 veil 口径）
        let veil = NSView()
        veil.wantsLayer = true
        veil.layer?.backgroundColor = NSColor(srgbRed: 0.06, green: 0.06, blue: 0.08, alpha: 0.44).cgColor
        veil.translatesAutoresizingMaskIntoConstraints = false
        glass.addSubview(veil)

        label.font = .systemFont(ofSize: 13, weight: .semibold)
        label.textColor = NSColor.white.withAlphaComponent(0.95)
        label.alignment = .center

        badgeLabel.font = DesignTokens.Font.monoDigit(10.5)
        badgeLabel.textColor = NSColor.white.withAlphaComponent(0.92)
        badgeLabel.alignment = .center
        badgeLabel.translatesAutoresizingMaskIntoConstraints = false
        badgeContainer.wantsLayer = true
        badgeContainer.layer?.cornerRadius = 7.5
        badgeContainer.layer?.cornerCurve = .continuous
        badgeContainer.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.18).cgColor
        badgeContainer.translatesAutoresizingMaskIntoConstraints = false
        badgeContainer.addSubview(badgeLabel)

        let inner = NSStackView(views: [label, badgeContainer])
        inner.orientation = .horizontal
        inner.alignment = .centerY
        inner.spacing = 6
        inner.edgeInsets = NSEdgeInsets(top: 0, left: 11, bottom: 0, right: 11)
        inner.translatesAutoresizingMaskIntoConstraints = false
        addSubview(inner)

        NSLayoutConstraint.activate([
            glass.leadingAnchor.constraint(equalTo: leadingAnchor),
            glass.trailingAnchor.constraint(equalTo: trailingAnchor),
            glass.topAnchor.constraint(equalTo: topAnchor),
            glass.bottomAnchor.constraint(equalTo: bottomAnchor),

            veil.leadingAnchor.constraint(equalTo: glass.leadingAnchor),
            veil.trailingAnchor.constraint(equalTo: glass.trailingAnchor),
            veil.topAnchor.constraint(equalTo: glass.topAnchor),
            veil.bottomAnchor.constraint(equalTo: glass.bottomAnchor),

            inner.leadingAnchor.constraint(equalTo: leadingAnchor),
            inner.trailingAnchor.constraint(equalTo: trailingAnchor),
            inner.centerYAnchor.constraint(equalTo: centerYAnchor),

            heightAnchor.constraint(equalToConstant: 26),

            badgeLabel.leadingAnchor.constraint(equalTo: badgeContainer.leadingAnchor, constant: 5),
            badgeLabel.trailingAnchor.constraint(equalTo: badgeContainer.trailingAnchor, constant: -5),
            badgeLabel.centerYAnchor.constraint(equalTo: badgeContainer.centerYAnchor),
            badgeContainer.heightAnchor.constraint(equalToConstant: 15),
            badgeContainer.widthAnchor.constraint(greaterThanOrEqualToConstant: 22),
        ])

        update(item)
    }

    required init?(coder: NSCoder) { fatalError("KeystrokeHUDCapsuleView 只走代码创建") }

    func update(_ item: KeystrokeHUDItem) {
        label.stringValue = item.label
        badgeLabel.stringValue = "×\(item.repeatCount)"
        badgeContainer.isHidden = item.repeatCount <= 1
    }

    /// 入场：0.2s ease-out 淡入 + 6pt 上浮（不用缩放，避免 AppKit layer anchorPoint 位移坑）
    func playEnterAnimation() {
        guard let layer = self.layer else { return }
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 0.0
        fade.toValue = 1.0
        let rise = CABasicAnimation(keyPath: "transform.translation.y")
        rise.fromValue = -6.0
        rise.toValue = 0.0
        let group = CAAnimationGroup()
        group.animations = [fade, rise]
        group.duration = 0.2
        group.timingFunction = DesignTokens.Motion.easeOutStrong
        layer.add(group, forKey: "enter")
    }

    func startFadeOut(duration: TimeInterval) {
        guard let layer = self.layer else { return }
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 1.0
        fade.toValue = 0.0
        fade.duration = duration
        fade.timingFunction = CAMediaTimingFunction(name: .easeOut)
        fade.fillMode = .forwards
        fade.isRemovedOnCompletion = false
        layer.add(fade, forKey: "exit")
    }
}
