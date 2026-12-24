import AppKit
import Carbon.HIToolbox
import CoreGraphics

/// 滚动长图预览浮窗（浅色瓷白磨砂玻璃 + 1:1 丝滑滚动浏览 + 清晰双层操作栏）
///
/// 视觉基线对齐 `OCRResultPanel` / `HistorySpotlightPanel`：
/// - 面板与前景宿主锁定 `.aqua`，底层采用 `DesignTokens.Mat.frostedContentGlass(tintAlpha: 0.72)`
///   搭配 `OuterShadowView(.spotlight)`，彻底消除暗玻璃在浅色背景上的灰蒙感；
/// - 中部画布去除厚重套娃黑槽，长图以 1:1 逻辑宽度贴合圆角轻画布展示，打开即定位最顶部；
/// - 底栏按优先级分层：左侧为无边框幽灵工具按钮（贴图 / 标注 / 保存 / 概览），右侧为主操作对（发给 AI ⌘↩ + 复制）。
@MainActor
final class ScrollPreviewPanel: NSPanel {
    static let shared = ScrollPreviewPanel()

    struct Payload {
        let image: CGImage
        let scale: CGFloat
        let viewportHeightPx: Int
        let sourceApp: String?
        let fallbackMessage: String?
    }

    struct Callbacks {
        var onCopy: (CGImage) -> Void
        var onPin: (CGImage) -> Void
        var onEdit: (CGImage) -> Void
        var onSave: (CGImage) -> Void
        var onSendToAI: (CGImage) -> Void
        var onSendToAIContextMenu: (_ anchorView: NSView, _ image: CGImage) -> Void
        var onDismissWithoutAction: () -> Void
        var aiTargetTooltipProvider: () -> String
        var aiSliceSummaryProvider: (_ image: CGImage) -> String?
    }

    private enum ViewMode {
        case actual
        case overview
    }

    private static let shadowMargin: CGFloat = 24
    private static let cornerRadius: CGFloat = 16
    private static let stageCornerRadius: CGFloat = 10
    private static let headerHeight: CGFloat = 42
    private static let footerHeight: CGFloat = 52
    private static let stagePadX: CGFloat = 12
    private static let stagePadY: CGFloat = 10

    private var currentPayload: Payload?
    private var callbacks: Callbacks?
    private var keyMonitor: Any?
    private var viewMode: ViewMode = .actual
    private var canToggleOverview = false

    private let outerView = ScrollPreviewOuterView()
    private let cardRoot = NSView()
    private let foregroundHost = NSView()
    private let outerShadowView = OuterShadowView(
        spec: .spotlight,
        margin: shadowMargin,
        cornerRadius: cornerRadius
    )
    private let titleLabel = NSTextField(labelWithString: "")
    private let metaLabel = NSTextField(labelWithString: "")
    private let sliceBadge = ScrollPreviewSliceBadge()
    private let stageBg = ScrollPreviewStageView()
    private let scrollView = NSScrollView()
    private let canvasView = ScrollPreviewCanvasView()
    private let viewModeDivider = ScrollPreviewHairlineView()
    private var viewModeBtn: ScrollPreviewButton!
    private var sendToAIBtn: ScrollPreviewButton!

    private init() {
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: 580, height: 400),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        level = .floating
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        appearance = NSAppearance(named: .aqua)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        isMovableByWindowBackground = true
        isReleasedWhenClosed = false
        buildUI()
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    func show(payload: Payload, callbacks: Callbacks) {
        self.currentPayload = payload
        self.callbacks = callbacks
        self.viewMode = .actual

        let screen = DisplayRegistry.screenAtMouse() ?? NSScreen.main ?? NSScreen.screens[0]
        let visible = screen.visibleFrame
        let scale = max(1, payload.scale)
        let rawW = max(1, CGFloat(payload.image.width))
        let rawH = max(1, CGFloat(payload.image.height))
        let logicalW = rawW / scale

        let minCardW: CGFloat = 540
        let minStageH: CGFloat = 220
        let maxStageW = visible.width * 0.64
        let maxStageH = visible.height * 0.72

        let actualDrawW = min(logicalW, maxStageW)
        let actualDrawH = actualDrawW * (rawH / rawW)

        let stageW = max(minCardW - Self.stagePadX * 2, min(maxStageW, actualDrawW.rounded()))
        let stageH = max(minStageH, min(maxStageH, actualDrawH.rounded()))

        let cardW = max(minCardW, stageW + Self.stagePadX * 2)
        let cardH = Self.headerHeight + Self.stagePadY * 2 + stageH + Self.footerHeight
        let m = Self.shadowMargin
        let totalSize = CGSize(width: cardW + m * 2, height: cardH + m * 2)

        if let app = payload.sourceApp?.trimmingCharacters(in: .whitespacesAndNewlines),
           !app.isEmpty,
           app.caseInsensitiveCompare("Snapcut") != .orderedSame {
            titleLabel.stringValue = "滚动长图 · \(app)"
        } else {
            titleLabel.stringValue = "滚动长图"
        }

        let screens = Double(payload.image.height) / Double(max(1, payload.viewportHeightPx))
        let screensStr = String(format: "%.1f", max(1.0, screens))
        if let fallback = payload.fallbackMessage, !fallback.isEmpty {
            metaLabel.stringValue = "\(payload.image.width) × \(payload.image.height) · \(fallback)"
            metaLabel.textColor = DesignTokens.statusWarn
            sliceBadge.isHidden = true
        } else {
            metaLabel.stringValue = "\(payload.image.width) × \(payload.image.height) · \(screensStr) 屏"
            metaLabel.textColor = DesignTokens.label2
            if let sliceSummary = callbacks.aiSliceSummaryProvider(payload.image), !sliceSummary.isEmpty {
                sliceBadge.setText(sliceSummary)
                sliceBadge.isHidden = false
            } else {
                sliceBadge.isHidden = true
            }
        }

        // 只有内容明显超过可见舞台高度（> 80pt）时才显示「概览 / 1:1」切换，避免 1.2 屏也多一颗冗余按钮
        canToggleOverview = actualDrawH > stageH + 80
        viewModeBtn.isHidden = !canToggleOverview
        viewModeDivider.isHidden = !canToggleOverview
        syncViewModeButton()

        sendToAIBtn.updateShortcutHint(Self.resolvedAIShortcutDisplay())
        sendToAIBtn.toolTip = callbacks.aiTargetTooltipProvider()

        let origin = DisplayRegistry.centerOrigin(for: totalSize, on: screen)
        setFrame(CGRect(origin: origin, size: totalSize), display: true)
        outerView.layoutSubtreeIfNeeded()
        updateCanvasLayout(scrollToTop: true)

        installKeyMonitor()
        NSApp.activate(ignoringOtherApps: true)
        alphaValue = 0
        makeKeyAndOrderFront(nil)
        makeFirstResponder(canvasView)
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = DesignTokens.Motion.enterDuration
            ctx.timingFunction = DesignTokens.Motion.easeOutStrong
            animator().alphaValue = 1
        }
        Log.event(.scroll, "scroll.preview.open", ["px": "\(payload.image.width)x\(payload.image.height)"])
    }

    func dismiss(restoreFocus: Bool = false) {
        removeKeyMonitor()
        let dismissHandler = restoreFocus ? callbacks?.onDismissWithoutAction : nil
        currentPayload = nil
        callbacks = nil
        canvasView.clear()
        if isVisible {
            orderOut(nil)
        }
        let idleFrame = NSRect(x: -10000, y: -10000, width: 1, height: 1)
        if frame != idleFrame {
            setFrame(idleFrame, display: false)
        }
        dismissHandler?()
    }

    private func buildUI() {
        let m = Self.shadowMargin
        outerView.wantsLayer = true
        outerView.cardRootView = cardRoot

        outerShadowView.translatesAutoresizingMaskIntoConstraints = false
        outerView.addSubview(outerShadowView)

        cardRoot.wantsLayer = true
        cardRoot.translatesAutoresizingMaskIntoConstraints = false
        outerView.addSubview(cardRoot)

        // 对齐 OCRResultPanel / HistorySpotlightPanel：浅色瓷白磨砂玻璃 + 独立 .aqua 前景宿主
        let glassSurface = DesignTokens.Mat.frostedContentGlass(
            cornerRadius: Self.cornerRadius,
            tintAlpha: 0.72
        )
        let glassHost = glassSurface.hostView
        glassHost.translatesAutoresizingMaskIntoConstraints = false
        cardRoot.addSubview(glassHost)

        foregroundHost.wantsLayer = true
        foregroundHost.appearance = NSAppearance(named: .aqua)
        foregroundHost.translatesAutoresizingMaskIntoConstraints = false
        cardRoot.addSubview(foregroundHost)

        // 顶部栏（42pt）
        titleLabel.font = .systemFont(ofSize: 13, weight: .semibold)
        titleLabel.textColor = DesignTokens.label1
        titleLabel.lineBreakMode = .byTruncatingMiddle
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        metaLabel.font = DesignTokens.Font.monoDigit(11)
        metaLabel.textColor = DesignTokens.label2
        metaLabel.lineBreakMode = .byTruncatingTail
        metaLabel.translatesAutoresizingMaskIntoConstraints = false
        metaLabel.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)

        sliceBadge.translatesAutoresizingMaskIntoConstraints = false
        sliceBadge.isHidden = true

        let closeBtn = ScrollPreviewCloseButton { [weak self] in
            self?.dismiss(restoreFocus: true)
        }
        closeBtn.translatesAutoresizingMaskIntoConstraints = false

        let metaStack = NSStackView(views: [metaLabel, sliceBadge])
        metaStack.orientation = .horizontal
        metaStack.alignment = .centerY
        metaStack.spacing = 6
        metaStack.translatesAutoresizingMaskIntoConstraints = false

        let topDivider = ScrollPreviewHairlineView()
        topDivider.translatesAutoresizingMaskIntoConstraints = false

        // 中部轻量可滚动长图舞台（无黑槽套娃边框，贴合圆角轻画布）
        stageBg.translatesAutoresizingMaskIntoConstraints = false

        scrollView.drawsBackground = false
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.scrollerStyle = .overlay
        scrollView.autohidesScrollers = true
        scrollView.borderType = .noBorder
        scrollView.focusRingType = .none
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.documentView = canvasView
        stageBg.addSubview(scrollView)

        // 底部双层操作栏（52pt）
        let bottomDivider = ScrollPreviewHairlineView()
        bottomDivider.translatesAutoresizingMaskIntoConstraints = false

        let pinBtn = ScrollPreviewButton(
            symbol: "pin",
            title: "贴图",
            style: .ghost
        ) { [weak self] in
            self?.performPin()
        }
        pinBtn.toolTip = "贴到桌面 (P)"

        let editBtn = ScrollPreviewButton(
            symbol: "square.and.pencil",
            title: "标注",
            style: .ghost
        ) { [weak self] in
            self?.performEdit()
        }
        editBtn.toolTip = "打开标注编辑器 (E)"

        let saveBtn = ScrollPreviewButton(
            symbol: "square.and.arrow.down",
            title: "保存",
            style: .ghost
        ) { [weak self] in
            self?.performSave()
        }
        saveBtn.toolTip = "保存长图 (⌘S)"

        viewModeDivider.translatesAutoresizingMaskIntoConstraints = false

        viewModeBtn = ScrollPreviewButton(
            symbol: "arrow.down.right.and.arrow.up.left",
            title: "概览",
            style: .ghost
        ) { [weak self] in
            self?.toggleViewMode()
        }
        viewModeBtn.toolTip = "切换整图概览 / 1:1 滚动 (Space)"

        sendToAIBtn = ScrollPreviewButton(
            image: TBIcon.image(.sendToAI, pointSize: 12),
            title: "发给 AI",
            shortcutHint: Self.resolvedAIShortcutDisplay(),
            style: .accentTinted
        ) { [weak self] in
            self?.performSendToAI()
        }
        sendToAIBtn.onRightClick = { [weak self] view in
            self?.presentSendToAIContextMenu(anchoredTo: view)
        }

        let copyBtn = ScrollPreviewButton(
            symbol: "doc.on.doc",
            title: "复制",
            style: .primary
        ) { [weak self] in
            self?.performCopy()
        }
        copyBtn.toolTip = "复制长图 (Return / ⌘C)"

        let leftStack = NSStackView(views: [pinBtn, editBtn, saveBtn, viewModeDivider, viewModeBtn])
        leftStack.orientation = .horizontal
        leftStack.alignment = .centerY
        leftStack.spacing = 2
        leftStack.setCustomSpacing(6, after: saveBtn)
        leftStack.setCustomSpacing(6, after: viewModeDivider)
        leftStack.translatesAutoresizingMaskIntoConstraints = false

        let rightStack = NSStackView(views: [sendToAIBtn, copyBtn])
        rightStack.orientation = .horizontal
        rightStack.alignment = .centerY
        rightStack.spacing = 8
        rightStack.translatesAutoresizingMaskIntoConstraints = false

        let spacer = NSView()
        spacer.translatesAutoresizingMaskIntoConstraints = false
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        spacer.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let footerStack = NSStackView(views: [leftStack, spacer, rightStack])
        footerStack.orientation = .horizontal
        footerStack.alignment = .centerY
        footerStack.spacing = 12
        footerStack.translatesAutoresizingMaskIntoConstraints = false

        foregroundHost.addSubview(titleLabel)
        foregroundHost.addSubview(metaStack)
        foregroundHost.addSubview(closeBtn)
        foregroundHost.addSubview(topDivider)
        foregroundHost.addSubview(stageBg)
        foregroundHost.addSubview(bottomDivider)
        foregroundHost.addSubview(footerStack)

        NSLayoutConstraint.activate([
            outerShadowView.leadingAnchor.constraint(equalTo: outerView.leadingAnchor),
            outerShadowView.trailingAnchor.constraint(equalTo: outerView.trailingAnchor),
            outerShadowView.topAnchor.constraint(equalTo: outerView.topAnchor),
            outerShadowView.bottomAnchor.constraint(equalTo: outerView.bottomAnchor),

            cardRoot.leadingAnchor.constraint(equalTo: outerView.leadingAnchor, constant: m),
            cardRoot.trailingAnchor.constraint(equalTo: outerView.trailingAnchor, constant: -m),
            cardRoot.topAnchor.constraint(equalTo: outerView.topAnchor, constant: m),
            cardRoot.bottomAnchor.constraint(equalTo: outerView.bottomAnchor, constant: -m),

            glassHost.leadingAnchor.constraint(equalTo: cardRoot.leadingAnchor),
            glassHost.trailingAnchor.constraint(equalTo: cardRoot.trailingAnchor),
            glassHost.topAnchor.constraint(equalTo: cardRoot.topAnchor),
            glassHost.bottomAnchor.constraint(equalTo: cardRoot.bottomAnchor),

            foregroundHost.leadingAnchor.constraint(equalTo: cardRoot.leadingAnchor),
            foregroundHost.trailingAnchor.constraint(equalTo: cardRoot.trailingAnchor),
            foregroundHost.topAnchor.constraint(equalTo: cardRoot.topAnchor),
            foregroundHost.bottomAnchor.constraint(equalTo: cardRoot.bottomAnchor),

            closeBtn.trailingAnchor.constraint(equalTo: foregroundHost.trailingAnchor, constant: -10),
            closeBtn.topAnchor.constraint(equalTo: foregroundHost.topAnchor, constant: 9),
            closeBtn.widthAnchor.constraint(equalToConstant: 24),
            closeBtn.heightAnchor.constraint(equalToConstant: 24),

            titleLabel.leadingAnchor.constraint(equalTo: foregroundHost.leadingAnchor, constant: 16),
            titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: metaStack.leadingAnchor, constant: -10),
            titleLabel.centerYAnchor.constraint(equalTo: closeBtn.centerYAnchor),

            metaStack.trailingAnchor.constraint(equalTo: closeBtn.leadingAnchor, constant: -8),
            metaStack.centerYAnchor.constraint(equalTo: closeBtn.centerYAnchor),

            topDivider.leadingAnchor.constraint(equalTo: foregroundHost.leadingAnchor),
            topDivider.trailingAnchor.constraint(equalTo: foregroundHost.trailingAnchor),
            topDivider.topAnchor.constraint(equalTo: foregroundHost.topAnchor, constant: Self.headerHeight),
            topDivider.heightAnchor.constraint(equalToConstant: 0.5),

            stageBg.leadingAnchor.constraint(equalTo: foregroundHost.leadingAnchor, constant: Self.stagePadX),
            stageBg.trailingAnchor.constraint(equalTo: foregroundHost.trailingAnchor, constant: -Self.stagePadX),
            stageBg.topAnchor.constraint(equalTo: topDivider.bottomAnchor, constant: Self.stagePadY),
            stageBg.bottomAnchor.constraint(equalTo: bottomDivider.topAnchor, constant: -Self.stagePadY),

            scrollView.leadingAnchor.constraint(equalTo: stageBg.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: stageBg.trailingAnchor),
            scrollView.topAnchor.constraint(equalTo: stageBg.topAnchor),
            scrollView.bottomAnchor.constraint(equalTo: stageBg.bottomAnchor),

            bottomDivider.leadingAnchor.constraint(equalTo: foregroundHost.leadingAnchor),
            bottomDivider.trailingAnchor.constraint(equalTo: foregroundHost.trailingAnchor),
            bottomDivider.bottomAnchor.constraint(equalTo: foregroundHost.bottomAnchor, constant: -Self.footerHeight),
            bottomDivider.heightAnchor.constraint(equalToConstant: 0.5),

            viewModeDivider.widthAnchor.constraint(equalToConstant: 0.5),
            viewModeDivider.heightAnchor.constraint(equalToConstant: 14),

            footerStack.leadingAnchor.constraint(equalTo: foregroundHost.leadingAnchor, constant: 12),
            footerStack.trailingAnchor.constraint(equalTo: foregroundHost.trailingAnchor, constant: -14),
            footerStack.bottomAnchor.constraint(equalTo: foregroundHost.bottomAnchor, constant: -11),
            footerStack.heightAnchor.constraint(equalToConstant: 30),
        ])

        contentView = outerView
    }

    private static func resolvedAIShortcutDisplay() -> String? {
        let raw = AppCoordinatorShared.coordinator?.settings.editorHotkey(for: "sendToAI") ?? "cmd+return"
        let compact = HotkeySpec.compactDisplay(raw)
        return compact.isEmpty ? nil : compact
    }

    private func toggleViewMode() {
        guard canToggleOverview else { return }
        viewMode = (viewMode == .actual) ? .overview : .actual
        syncViewModeButton()
        updateCanvasLayout(scrollToTop: true)
    }

    private func syncViewModeButton() {
        switch viewMode {
        case .actual:
            viewModeBtn.update(symbol: "arrow.down.right.and.arrow.up.left", title: "概览")
            viewModeBtn.toolTip = "查看整图概览 (Space)"
        case .overview:
            viewModeBtn.update(symbol: "arrow.up.left.and.arrow.down.right", title: "1:1")
            viewModeBtn.toolTip = "回到 1:1 滚动浏览 (Space)"
        }
    }

    private func updateCanvasLayout(scrollToTop: Bool) {
        guard let payload = currentPayload else { return }
        let stageSize = scrollView.contentView.bounds.size
        guard stageSize.width > 1, stageSize.height > 1 else { return }

        let scale = max(1, payload.scale)
        let rawW = max(1, CGFloat(payload.image.width))
        let rawH = max(1, CGFloat(payload.image.height))
        let logicalW = rawW / scale
        let logicalH = rawH / scale

        let docSize: CGSize
        let drawRect: CGRect
        let drawCardBorder: Bool

        switch viewMode {
        case .actual:
            let drawW = min(logicalW, stageSize.width)
            let drawH = drawW * (rawH / rawW)
            let docH = max(stageSize.height, drawH.rounded())
            docSize = CGSize(width: stageSize.width, height: docH)
            let drawX = ((stageSize.width - drawW) * 0.5).rounded()
            let drawY = (drawH < stageSize.height)
                ? ((docH - drawH) * 0.5).rounded()
                : 0
            drawRect = CGRect(x: drawX, y: drawY, width: drawW, height: drawH)
            // 仅当图片比舞台更窄或更矮而四周有画布留白时，才给图片补一道极细 0.5pt 边界线防白底融边
            drawCardBorder = drawW < stageSize.width - 2 || drawH < stageSize.height - 2

        case .overview:
            let pad: CGFloat = 10
            let availW = max(1, stageSize.width - pad * 2)
            let availH = max(1, stageSize.height - pad * 2)
            let fitScale = min(1.0, min(availW / logicalW, availH / logicalH))
            let drawW = (logicalW * fitScale).rounded()
            let drawH = (logicalH * fitScale).rounded()
            docSize = stageSize
            let drawX = ((stageSize.width - drawW) * 0.5).rounded()
            let drawY = ((stageSize.height - drawH) * 0.5).rounded()
            drawRect = CGRect(x: drawX, y: drawY, width: drawW, height: drawH)
            drawCardBorder = true
        }

        canvasView.configure(
            image: payload.image,
            frameSize: docSize,
            drawRect: drawRect,
            drawBorder: drawCardBorder
        )
        if scrollToTop {
            scrollView.contentView.scroll(to: .zero)
            scrollView.reflectScrolledClipView(scrollView.contentView)
        }
    }

    private func performSendToAI() {
        guard let image = currentPayload?.image,
              let handler = callbacks?.onSendToAI
        else { return }
        dismiss(restoreFocus: false)
        handler(image)
    }

    private func presentSendToAIContextMenu(anchoredTo anchor: NSView) {
        guard let image = currentPayload?.image else { return }
        callbacks?.onSendToAIContextMenu(anchor, image)
    }

    private func performCopy() {
        guard let image = currentPayload?.image,
              let handler = callbacks?.onCopy
        else { return }
        dismiss(restoreFocus: false)
        handler(image)
    }

    private func performPin() {
        guard let image = currentPayload?.image,
              let handler = callbacks?.onPin
        else { return }
        dismiss(restoreFocus: false)
        handler(image)
    }

    private func performEdit() {
        guard let image = currentPayload?.image,
              let handler = callbacks?.onEdit
        else { return }
        dismiss(restoreFocus: false)
        handler(image)
    }

    private func performSave() {
        guard let image = currentPayload?.image,
              let handler = callbacks?.onSave
        else { return }
        dismiss(restoreFocus: false)
        handler(image)
    }

    private func installKeyMonitor() {
        removeKeyMonitor()
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            let handled = MainActor.assumeIsolated { () -> Bool in
                guard let self, self.isVisible, self.isKeyWindow else { return false }
                let mods = event.modifierFlags.intersection([.command, .option, .control, .shift])
                let keyCode = Int(event.keyCode)

                let isW = keyCode == kVK_ANSI_W
                    || event.charactersIgnoringModifiers?.lowercased() == "w"
                if (mods == .command && isW) || event.keyCode == 53 {
                    self.dismiss(restoreFocus: true)
                    return true
                }

                let isReturn = keyCode == kVK_Return || keyCode == kVK_ANSI_KeypadEnter
                if mods == [.command, .option], isReturn {
                    self.presentSendToAIContextMenu(anchoredTo: self.sendToAIBtn)
                    return true
                }

                if self.matchesSendToAIHotkey(event: event, mods: mods, isReturn: isReturn) {
                    self.performSendToAI()
                    return true
                }

                if (mods.isEmpty && isReturn) || (mods == .command && keyCode == kVK_ANSI_C) {
                    self.performCopy()
                    return true
                }

                if mods.isEmpty && keyCode == kVK_ANSI_P {
                    self.performPin()
                    return true
                }

                if mods.isEmpty && keyCode == kVK_ANSI_E {
                    self.performEdit()
                    return true
                }

                if mods == .command && keyCode == kVK_ANSI_S {
                    self.performSave()
                    return true
                }

                if mods.isEmpty && event.keyCode == 49 {
                    guard self.canToggleOverview else { return false }
                    self.toggleViewMode()
                    return true
                }

                // 方向键 / PageUp / PageDown 等交由 NSScrollView 原生处理
                return false
            }
            return handled ? nil : event
        }
    }

    private func matchesSendToAIHotkey(
        event: NSEvent,
        mods: NSEvent.ModifierFlags,
        isReturn: Bool
    ) -> Bool {
        if mods == .command && isReturn {
            return true
        }
        guard let combo = AppCoordinatorShared.coordinator?.settings.editorHotkey(for: "sendToAI"),
              !combo.isEmpty,
              let spec = HotkeySpec.parse(combo, allowBare: true)
        else {
            return false
        }
        let normalizedCode = HotkeySpec.normalizedKeyCode(UInt32(event.keyCode))
        return spec.keyCode == normalizedCode && spec.modifiers == event.modifierFlags.hotkeyModifiers
    }

    private func removeKeyMonitor() {
        if let keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
            self.keyMonitor = nil
        }
    }
}

// MARK: - 外框透传与轻量结构件

@MainActor
private final class ScrollPreviewOuterView: NSView {
    weak var cardRootView: NSView?

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let root = cardRootView else { return super.hitTest(point) }
        let local = convert(point, from: superview)
        return root.frame.contains(local) ? super.hitTest(point) : nil
    }
}

@MainActor
private final class ScrollPreviewHairlineView: NSView {
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        refreshColor()
    }

    required init?(coder: NSCoder) { fatalError() }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshColor()
    }

    private func refreshColor() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = DesignTokens.hair.cgColor
        }
    }
}

@MainActor
private final class ScrollPreviewStageView: NSView {
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 10
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = true
        layer?.borderWidth = 0.5
        refreshStyle()
    }

    required init?(coder: NSCoder) { fatalError() }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshStyle()
    }

    private func refreshStyle() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = NSColor.black.withAlphaComponent(0.032).cgColor
            layer?.borderColor = DesignTokens.hair.cgColor
        }
    }
}

@MainActor
private final class ScrollPreviewSliceBadge: NSView {
    private let label = NSTextField(labelWithString: "")

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 5
        layer?.cornerCurve = .continuous
        label.font = .systemFont(ofSize: 10.5, weight: .medium)
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 18),
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 6),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        refreshStyle()
    }

    required init?(coder: NSCoder) { fatalError() }

    func setText(_ text: String) {
        label.stringValue = text
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshStyle()
    }

    private func refreshStyle() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = DesignTokens.accentSoft.cgColor
            label.textColor = DesignTokens.accent
        }
    }
}

@MainActor
private final class ScrollPreviewCanvasView: NSView {
    private var image: CGImage?
    private var drawRect: CGRect = .zero
    private var drawBorder = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.contentsFormat = .RGBA8Uint
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override var focusRingType: NSFocusRingType {
        get { .none }
        set {}
    }

    func configure(image: CGImage, frameSize: CGSize, drawRect: CGRect, drawBorder: Bool) {
        self.image = image
        self.drawRect = drawRect
        self.drawBorder = drawBorder
        layer?.contentsFormat = .RGBA8Uint
        setFrameSize(frameSize)
        needsDisplay = true
    }

    func clear() {
        image = nil
        drawRect = .zero
        drawBorder = false
        layer?.contents = nil
        setFrameSize(.zero)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let image, !drawRect.isEmpty,
              let ctx = NSGraphicsContext.current?.cgContext
        else { return }
        ctx.saveGState()
        ctx.interpolationQuality = .high
        ctx.translateBy(x: 0, y: drawRect.maxY)
        ctx.scaleBy(x: 1, y: -1)
        ctx.draw(image, in: CGRect(x: drawRect.minX, y: 0, width: drawRect.width, height: drawRect.height))
        ctx.restoreGState()

        if drawBorder {
            effectiveAppearance.performAsCurrentDrawingAppearance {
                ctx.saveGState()
                ctx.setStrokeColor(DesignTokens.hair.cgColor)
                ctx.setLineWidth(0.5)
                ctx.stroke(drawRect.insetBy(dx: 0.25, dy: 0.25))
                ctx.restoreGState()
            }
        }
    }
}

@MainActor
private final class ScrollPreviewCloseButton: NSView {
    private let icon = NSImageView()
    private let onTap: () -> Void
    private var isHovered = false
    private var tracking: NSTrackingArea?

    init(onTap: @escaping () -> Void) {
        self.onTap = onTap
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 12
        icon.image = NSImage(systemSymbolName: "xmark", accessibilityDescription: "关闭")?
            .withSymbolConfiguration(.init(pointSize: 10.5, weight: .semibold))
        icon.translatesAutoresizingMaskIntoConstraints = false
        addSubview(icon)
        NSLayoutConstraint.activate([
            icon.centerXAnchor.constraint(equalTo: centerXAnchor),
            icon.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        applyStyle()
    }

    required init?(coder: NSCoder) { fatalError() }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func resetCursorRects() {
        super.resetCursorRects()
        addCursorRect(bounds, cursor: .pointingHand)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyStyle()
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
        isHovered = true
        applyStyle()
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        applyStyle()
    }

    override func mouseUp(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        if bounds.contains(pt) {
            onTap()
        }
    }

    private func applyStyle() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = isHovered ? DesignTokens.fillHover.cgColor : NSColor.clear.cgColor
            icon.contentTintColor = isHovered ? DesignTokens.label1 : DesignTokens.label2
        }
    }
}

/// 统一视觉按钮（三档语义清晰区分：左侧幽灵次级动作 / 右侧浅蓝 AI 动作 / 实心蓝主按钮）
@MainActor
private final class ScrollPreviewButton: NSView {
    enum Style {
        case primary
        case accentTinted
        case ghost
    }

    var onRightClick: ((NSView) -> Void)?

    private let style: Style
    private let icon = NSImageView()
    private let label = NSTextField(labelWithString: "")
    private let shortcutLabel = NSTextField(labelWithString: "")
    private let onTap: () -> Void
    private var isHovered = false
    private var isPressed = false
    private var tracking: NSTrackingArea?

    convenience init(
        symbol: String,
        title: String,
        shortcutHint: String? = nil,
        style: Style,
        onTap: @escaping () -> Void
    ) {
        self.init(
            image: Self.symbolImage(named: symbol),
            title: title,
            shortcutHint: shortcutHint,
            style: style,
            onTap: onTap
        )
    }

    init(
        image: NSImage?,
        title: String,
        shortcutHint: String? = nil,
        style: Style,
        onTap: @escaping () -> Void
    ) {
        self.style = style
        self.onTap = onTap
        super.init(frame: .zero)
        wantsLayer = true
        let isHero = (style != .ghost)
        layer?.cornerRadius = isHero ? 8 : 7
        layer?.cornerCurve = .continuous
        layer?.borderWidth = (style == .accentTinted) ? 0.5 : 0

        icon.imageScaling = .scaleProportionallyDown
        icon.translatesAutoresizingMaskIntoConstraints = false

        label.font = .systemFont(ofSize: 12, weight: style == .primary ? .semibold : .medium)
        label.translatesAutoresizingMaskIntoConstraints = false

        shortcutLabel.font = .systemFont(ofSize: 10.5, weight: .medium)
        shortcutLabel.translatesAutoresizingMaskIntoConstraints = false

        update(image: image, title: title)
        updateShortcutHint(shortcutHint)

        let stack = NSStackView(views: [icon, label, shortcutLabel])
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 5
        stack.setCustomSpacing(4, after: label)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)

        let padH: CGFloat = isHero ? 11 : 8
        let btnH: CGFloat = isHero ? 30 : 28
        translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: btnH),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: padH),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -padH),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        applyStyle()
    }

    required init?(coder: NSCoder) { fatalError() }

    private static func symbolImage(named symbol: String) -> NSImage? {
        NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 11.5, weight: .medium))
    }

    func update(image: NSImage?, title: String) {
        icon.image = image
        label.stringValue = title
    }

    func update(symbol: String, title: String) {
        update(image: Self.symbolImage(named: symbol), title: title)
    }

    func updateShortcutHint(_ text: String?) {
        if let text, !text.isEmpty {
            shortcutLabel.stringValue = text
            shortcutLabel.isHidden = false
        } else {
            shortcutLabel.stringValue = ""
            shortcutLabel.isHidden = true
        }
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func resetCursorRects() {
        super.resetCursorRects()
        addCursorRect(bounds, cursor: .pointingHand)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyStyle()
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
        isHovered = true
        applyStyle()
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        isPressed = false
        applyStyle()
    }

    override func mouseDown(with event: NSEvent) {
        isPressed = true
        applyStyle()
        TactilePress.animate(view: self, pressed: true)
    }

    override func mouseUp(with event: NSEvent) {
        isPressed = false
        applyStyle()
        TactilePress.animate(view: self, pressed: false)
        let pt = convert(event.locationInWindow, from: nil)
        if bounds.contains(pt) {
            onTap()
        }
    }

    override func rightMouseDown(with event: NSEvent) {
        guard let onRightClick else {
            super.rightMouseDown(with: event)
            return
        }
        onRightClick(self)
    }

    private func applyStyle() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            switch style {
            case .primary:
                let bg = isPressed
                    ? DesignTokens.accentPress
                    : (isHovered ? DesignTokens.accentHover : DesignTokens.accent)
                layer?.backgroundColor = bg.cgColor
                layer?.borderColor = NSColor.clear.cgColor
                icon.contentTintColor = DesignTokens.labelOnAccent
                label.textColor = DesignTokens.labelOnAccent
                shortcutLabel.textColor = DesignTokens.labelOnAccent.withAlphaComponent(0.75)

            case .accentTinted:
                let bgAlpha: CGFloat = isPressed ? 0.24 : (isHovered ? 0.18 : 0.11)
                let borderAlpha: CGFloat = isPressed ? 0.42 : (isHovered ? 0.36 : 0.24)
                layer?.backgroundColor = DesignTokens.accent.withAlphaComponent(bgAlpha).cgColor
                layer?.borderColor = DesignTokens.accent.withAlphaComponent(borderAlpha).cgColor
                icon.contentTintColor = DesignTokens.accent
                label.textColor = DesignTokens.accent
                shortcutLabel.textColor = DesignTokens.accent.withAlphaComponent(0.68)

            case .ghost:
                let bg: NSColor = isPressed
                    ? DesignTokens.fillPress
                    : (isHovered ? DesignTokens.fillHover : .clear)
                layer?.backgroundColor = bg.cgColor
                layer?.borderColor = NSColor.clear.cgColor
                let fg = isHovered ? DesignTokens.label1 : DesignTokens.label2
                icon.contentTintColor = fg
                label.textColor = isHovered ? DesignTokens.label1 : DesignTokens.label1.withAlphaComponent(0.82)
                shortcutLabel.textColor = DesignTokens.label3
            }
        }
    }
}
