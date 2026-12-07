import AppKit
import Carbon.HIToolbox

/// 延时截图倒计时 HUD（Snow Shot `screenshot_delay` 同款语义）
///
/// 行为约束：
/// - 触发后立刻显示，每秒递减；到 0 自动进入区域截图（冻结屏幕）
/// - **Return / Enter 立即开始**（跳过剩余倒计时）
/// - **Esc 取消**（取消后不做任何截图）
/// - 跟随鼠标所在显示器居中偏上，不抢焦点（nonactivating），不影响用户布局窗口
@MainActor
final class CountdownHUD {
    private static var current: CountdownHUD?
    private var panel: NSPanel?
    private var label: NSTextField?
    private var timer: Timer?
    private var remaining: Int = 0
    private var onFinish: (() -> Void)?
    private var onCancel: (() -> Void)?
    private var escHotkeyID: UInt32?
    private var returnHotkeyID: UInt32?
    private var keypadEnterHotkeyID: UInt32?
    /// 定位矩形（全局坐标，可选）：非空时玻璃卡居中于选区
    private var anchorRect: CGRect?

    /// 启动倒计时。seconds <= 0 时立即回调 onFinish。
    ///
    /// - Parameter anchorRect: 可选的定位矩形（全局坐标）。非空且尺寸有效时，
    ///   倒计时玻璃卡居中落在这个矩形正中（并钳制在对应屏幕可见区），
    ///   多屏录屏时倒计时正好出现在选区中央；`nil` 时沿用「光标所在屏居中」。
    static func start(
        seconds: Int,
        anchorRect: CGRect? = nil,
        onFinish: @escaping () -> Void,
        onCancel: @escaping () -> Void
    ) {
        current?.stop()
        let hud = CountdownHUD()
        current = hud
        hud.run(seconds: seconds, anchorRect: anchorRect, onFinish: onFinish, onCancel: onCancel)
    }

    /// 取消在途倒计时（不触发 onCancel 回调重入风险由调用方用自身的状态位把关）
    static func cancelIfActive() {
        guard current != nil else { return }
        current?.cancel()
    }

    private func run(
        seconds: Int,
        anchorRect: CGRect?,
        onFinish: @escaping () -> Void,
        onCancel: @escaping () -> Void
    ) {
        self.onFinish = onFinish
        self.onCancel = onCancel
        self.anchorRect = anchorRect
        remaining = max(0, seconds)
        buildPanel()
        updateLabel()
        guard remaining > 0 else {
            finish()
            return
        }
        let timer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer

        // Esc 取消：**用 Carbon 热键**而不是 NSEvent 全局监听器——
        // addGlobalMonitorForEvents 需要「输入监控」权限，未授权时静默失效（病例）；
        // Carbon RegisterEventHotKey 不需要额外权限，与滚动截图收尾同款做法
        escHotkeyID = CarbonHotKeyCenter.shared.register(
            keyCode: kVK_Escape, modifiers: []
        ) { [weak self] in
            self?.cancel()
        }
        returnHotkeyID = CarbonHotKeyCenter.shared.register(
            keyCode: kVK_Return, modifiers: []
        ) { [weak self] in
            self?.finish()
        }
        keypadEnterHotkeyID = CarbonHotKeyCenter.shared.register(
            keyCode: kVK_ANSI_KeypadEnter, modifiers: []
        ) { [weak self] in
            self?.finish()
        }
        Log.event(.app, "countdown.start", ["seconds": "\(remaining)"])
    }

    private func tick() {
        remaining -= 1
        updateLabel()
        if remaining <= 0 { finish() }
    }

    private func buildPanel() {
        let cardSize = NSSize(width: 168, height: 132)
        let margin: CGFloat = 20
        let cornerRadius: CGFloat = 18
        let totalSize = NSSize(width: cardSize.width + margin * 2, height: cardSize.height + margin * 2)

        let panel = NSPanel(
            contentRect: NSRect(origin: .zero, size: totalSize),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.level = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue + 2)
        panel.appearance = NSAppearance(named: .aqua)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        // 禁用 borderless NSVisualEffectView 的系统 hasShadow（白色直角伪影根因），统一走 OuterShadowView
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]

        let outer = NSView(frame: NSRect(origin: .zero, size: totalSize))
        outer.wantsLayer = true

        let shadowHost = OuterShadowView(spec: .pill, margin: margin, cornerRadius: cornerRadius)
        shadowHost.frame = outer.bounds
        shadowHost.autoresizingMask = [.width, .height]
        outer.addSubview(shadowHost)

        let cardRect = NSRect(x: margin, y: margin, width: cardSize.width, height: cardSize.height)
        let glassSurface = DesignTokens.Mat.liquidGlass(
            cornerRadius: cornerRadius,
            style: .clear,
            tintColor: DesignTokens.Mat.floatingGlassTint,
            fallbackMaterial: DesignTokens.Mat.hud
        )
        glassSurface.hostView.frame = cardRect
        outer.addSubview(glassSurface.hostView)

        let container = NSView(frame: cardRect)
        container.wantsLayer = true
        container.appearance = NSAppearance(named: .aqua)
        outer.addSubview(container)
        let number = NSTextField(labelWithString: "\(max(0, remaining))")
        number.font = .monospacedDigitSystemFont(ofSize: 64, weight: .semibold)
        number.alignment = .center
        number.textColor = DesignTokens.label1
        number.frame = NSRect(x: 0, y: 36, width: cardSize.width, height: 76)
        container.addSubview(number)

        let hint = NSTextField(labelWithString: "Enter 立即开始 · Esc 取消")
        hint.font = .systemFont(ofSize: 11, weight: .medium)
        hint.alignment = .center
        hint.textColor = DesignTokens.label2
        hint.frame = NSRect(x: 6, y: 16, width: cardSize.width - 12, height: 16)
        container.addSubview(hint)

        panel.contentView = outer
        outer.layoutSubtreeIfNeeded()
        shadowHost.refreshGeometry()
        self.panel = panel
        self.label = number

        // 位置：优先居中于选区锚点矩形（多屏时落在选区所在屏），否则光标所在屏正居中
        let anchorScreen = anchorRect.flatMap { Self.screen(containing: $0) }
        var origin: CGPoint
        if let anchorRect, anchorRect.width >= 1, anchorRect.height >= 1, let visible = anchorScreen?.visibleFrame {
            // 玻璃卡（不含阴影留白）中心对齐锚点矩形中心，再安全钳制进可见区
            var x = (anchorRect.midX - cardSize.width / 2).rounded()
            var y = (anchorRect.midY - cardSize.height / 2).rounded()
            x = min(max(x, visible.minX + 8), max(visible.minX + 8, visible.maxX - 8 - cardSize.width))
            y = min(max(y, visible.minY + 8), max(visible.minY + 8, visible.maxY - 8 - cardSize.height))
            origin = CGPoint(x: x, y: y)
        } else {
            origin = DisplayRegistry.centerOrigin(for: cardSize, on: anchorScreen)
        }
        panel.setFrameOrigin(CGPoint(x: origin.x - margin, y: origin.y - margin))
        panel.alphaValue = 0
        panel.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.18
            ctx.timingFunction = DesignTokens.Motion.easeOutStrong
            self.panel?.animator().alphaValue = 1
        }
    }

    /// 锚点矩形落在哪一块屏（取重叠面积最大者；都不重叠时回落到光标屏）
    private static func screen(containing rect: CGRect) -> NSScreen? {
        var best: (screen: NSScreen, area: CGFloat)?
        for screen in NSScreen.screens {
            let overlap = screen.frame.intersection(rect)
            guard !overlap.isNull else { continue }
            let area = overlap.width * overlap.height
            if area > (best?.area ?? 0) { best = (screen, area) }
        }
        return best?.screen
    }

    private func updateLabel() {
        let text = "\(max(0, remaining))"
        let changed = label?.stringValue != text
        label?.stringValue = text
        if changed { animateNumberChange() }
        Log.event(.app, "countdown.tick", ["left": "\(max(0, remaining))"])
    }

    /// 数字跳变：0.18s 缩放 + 淡变（轻盈「呼吸一颗」而非硬换字；尊重减弱动效）
    private func animateNumberChange() {
        guard let label, label.window != nil, !DesignTokens.Motion.reduceMotion else { return }
        label.wantsLayer = true
        guard let layer = label.layer else { return }
        let bounds = label.bounds
        guard bounds.width > 0, bounds.height > 0 else { return }
        // 以卡片中心为缩放锚点（layer-backed NSView 的 anchorPoint 在左下角，
        // 直接 transform.scale 会视觉偏移，这里在变换矩阵里自己居中）
        var start = CATransform3DIdentity
        start = CATransform3DTranslate(start, bounds.midX, bounds.midY, 0)
        start = CATransform3DScale(start, 1.12, 1.12, 1)
        start = CATransform3DTranslate(start, -bounds.midX, -bounds.midY, 0)

        let scale = CABasicAnimation(keyPath: "transform")
        scale.fromValue = NSValue(caTransform3D: start)
        scale.toValue = NSValue(caTransform3D: CATransform3DIdentity)
        scale.duration = 0.18
        scale.timingFunction = DesignTokens.Motion.easeOutStrong
        layer.add(scale, forKey: "countdown.scale")

        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 0.55
        fade.toValue = 1.0
        fade.duration = 0.18
        fade.timingFunction = DesignTokens.Motion.easeOutStrong
        layer.add(fade, forKey: "countdown.fade")
    }

    private func finish() {
        guard let action = onFinish else { return }
        stop()
        action()
    }

    private func cancel() {
        guard let action = onCancel else { return }
        stop()
        Log.event(.app, "countdown.cancel")
        action()
    }

    private func stop() {
        timer?.invalidate()
        timer = nil
        CarbonHotKeyCenter.shared.unregister(escHotkeyID)
        escHotkeyID = nil
        CarbonHotKeyCenter.shared.unregister(returnHotkeyID)
        returnHotkeyID = nil
        CarbonHotKeyCenter.shared.unregister(keypadEnterHotkeyID)
        keypadEnterHotkeyID = nil
        panel?.orderOut(nil)
        panel = nil
        label = nil
        onFinish = nil
        onCancel = nil
        if CountdownHUD.current === self { CountdownHUD.current = nil }
    }
}
