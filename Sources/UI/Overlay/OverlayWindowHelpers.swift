import AppKit
import Carbon.HIToolbox
import CoreGraphics

// MARK: - 文字输入框委托（Enter 落库 / Esc 取消在 keyDown 里处理不了 field 的，走 doCommandBy）

extension OverlayView: NSTextFieldDelegate {
    nonisolated func controlTextDidChange(_ obj: Notification) {
        MainActor.assumeIsolated {
            resizeActiveTextField()
        }
    }

    nonisolated func control(_: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        MainActor.assumeIsolated {
            switch commandSelector {
            case #selector(NSResponder.insertNewline(_:)):
                commitTextFieldIfNeeded()
                return true
            case #selector(NSResponder.cancelOperation(_:)):
                cancelTextEditing()
                window?.makeFirstResponder(self)
                return true
            default:
                return false
            }
        }
    }
}

// MARK: - 辅助

extension NSRect {
    /// 粗粒度：编辑态选区外光标区域（功能先行，视觉后调）
    func minus(_ other: NSRect) -> NSRect { self }
}

// MARK: - 文字输入框（Apple Preview / CleanShot 风格：紧凑内边距 + 柔和半透可读衬底 + 细腻虚线语义边框）

@MainActor
final class PaddedTextFieldCell: NSTextFieldCell {
    var padX: CGFloat = 8
    var padY: CGFloat = 4

    private func insetRect(for rect: NSRect) -> NSRect {
        let base = rect.insetBy(dx: padX, dy: padY)
        guard let font else { return base }
        let textH = ceil(font.ascender - font.descender)
        let extraY = max(0, floor((base.height - textH) / 2))
        return NSRect(x: base.minX, y: base.minY + extraY, width: base.width, height: base.height - extraY)
    }

    override func drawingRect(forBounds rect: NSRect) -> NSRect {
        insetRect(for: super.drawingRect(forBounds: rect))
    }

    override func edit(withFrame rect: NSRect, in controlView: NSView, editor textObj: NSText, delegate: Any?, event: NSEvent?) {
        super.edit(withFrame: insetRect(for: rect), in: controlView, editor: textObj, delegate: delegate, event: event)
    }

    override func select(withFrame rect: NSRect, in controlView: NSView, editor textObj: NSText, delegate: Any?, start selStart: Int, length selLength: Int) {
        super.select(withFrame: insetRect(for: rect), in: controlView, editor: textObj, delegate: delegate, start: selStart, length: selLength)
    }
}

@MainActor
final class GlassTextField: NSTextField {
    static let padX: CGFloat = 8
    static let padY: CGFloat = 4

    /// 当前画笔色（变动时同步刷新虚线语义边框与轻度对比衬底）
    var annotationColor: NSColor = DesignTokens.accent {
        didSet { applyAnnotationChrome() }
    }

    private let dashedBorder = CAShapeLayer()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        let customCell = PaddedTextFieldCell(textCell: "")
        customCell.padX = Self.padX
        customCell.padY = Self.padY
        customCell.isEditable = true
        customCell.isSelectable = true
        customCell.isScrollable = true
        customCell.wraps = false
        customCell.drawsBackground = false
        customCell.isBezeled = false
        customCell.isBordered = false
        self.cell = customCell

        isBordered = false
        drawsBackground = false
        focusRingType = .none
        wantsLayer = true
        layer?.cornerRadius = 7
        layer?.masksToBounds = false

        dashedBorder.fillColor = NSColor.clear.cgColor
        dashedBorder.lineWidth = 1.0
        dashedBorder.lineDashPattern = [3.5, 2.5]
        layer?.addSublayer(dashedBorder)
        applyAnnotationChrome()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) 不支持") }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        dashedBorder.frame = bounds
        dashedBorder.path = CGPath(
            roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5),
            cornerWidth: 7, cornerHeight: 7, transform: nil
        )
        CATransaction.commit()
    }

    func refreshPlaceholder() {
        let f = font ?? NSFont.systemFont(ofSize: 14, weight: .semibold)
        let srgb = annotationColor.usingColorSpace(.sRGB) ?? annotationColor
        let lum = 0.299 * srgb.redComponent + 0.587 * srgb.greenComponent + 0.114 * srgb.blueComponent
        let placeholderColor = (lum < 0.25 ? NSColor.black : NSColor.white).withAlphaComponent(0.45)
        placeholderAttributedString = NSAttributedString(string: "输入文字…", attributes: [
            .font: f,
            .foregroundColor: placeholderColor,
        ])
    }

    private func applyAnnotationChrome() {
        guard let layer else { return }
        let srgb = annotationColor.usingColorSpace(.sRGB) ?? annotationColor
        let lum = 0.299 * srgb.redComponent + 0.587 * srgb.greenComponent + 0.114 * srgb.blueComponent
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        // 极克制的编辑态对比衬底（仅打字时出现，回车提交后消失），让深/浅文字在杂乱背景上都能一眼看清
        layer.backgroundColor = (lum < 0.25
            ? NSColor.white.withAlphaComponent(0.28)
            : NSColor.black.withAlphaComponent(0.26)).cgColor
        dashedBorder.strokeColor = annotationColor.withAlphaComponent(0.72).cgColor
        CATransaction.commit()
    }
}

// MARK: - 浮动字号条（Apple Liquid Glass 胶囊 + 克制呼吸感弹性滑动选中态，与工具栏统一语言）

@MainActor
final class FontSizeBarView: NSView {
    static let buttonSize = CGSize(width: 28, height: 22)
    static let barHeight: CGFloat = 30
    static let iconAreaWidth: CGFloat = 24
    static let itemGap: CGFloat = 2

    static func preferredSize(buttonCount: Int) -> CGSize {
        let buttonsW = CGFloat(buttonCount) * buttonSize.width + CGFloat(max(0, buttonCount - 1)) * itemGap
        return CGSize(width: 8 + iconAreaWidth + 7 + buttonsW + 6, height: barHeight)
    }

    var onSelect: ((Int) -> Void)?
    private var buttons: [FontSizeOptionButton] = []
    private var selectedIndex = 0
    private let glassSurface: DesignTokens.Mat.LiquidGlassSurface
    private let foregroundHost = NSView()
    private let iconView = NSImageView()
    private let divider = NSView()
    private let pillIndicator = NSView()
    private var indicatorPositioned = false

    init(sizes: [Int], selectedIndex: Int) {
        self.selectedIndex = selectedIndex
        self.glassSurface = DesignTokens.Mat.fixedLightCrystalBlur(
            cornerRadius: 10,
            tintAlpha: 0.08
        )
        super.init(frame: .zero)
        appearance = NSAppearance(named: .aqua)
        wantsLayer = true
        if !glassSurface.isNativeLiquidGlass {
            layer?.shadowColor = NSColor.black.cgColor
            layer?.shadowOpacity = 0.22
            layer?.shadowRadius = 10
            layer?.shadowOffset = CGSize(width: 0, height: -3)
        }

        addSubview(glassSurface.hostView)
        foregroundHost.wantsLayer = true
        foregroundHost.appearance = NSAppearance(named: .aqua)
        addSubview(foregroundHost)
        let contentHost = foregroundHost

        iconView.image = TBIcon.symbolImage(named: "textformat.size", pointSize: 11.5, weight: .medium, hierarchical: true)
        iconView.contentTintColor = DesignTokens.label3
        contentHost.addSubview(iconView)

        divider.wantsLayer = true
        contentHost.addSubview(divider)

        // 克制半透强调蓝滑动胶囊（同心圆角 11pt，与工具栏一致，不抢戏、有呼吸边距）
        pillIndicator.wantsLayer = true
        pillIndicator.layer?.cornerRadius = glassSurface.isNativeLiquidGlass ? 11 : 7
        pillIndicator.layer?.borderWidth = 0.5
        contentHost.addSubview(pillIndicator)

        for (i, size) in sizes.enumerated() {
            let button = FontSizeOptionButton(label: "\(size)")
            button.onActivated = { [weak self] in
                guard let self else { return }
                self.select(index: i, animated: true)
                self.onSelect?(i)
            }
            buttons.append(button)
            contentHost.addSubview(button)
        }
        refreshAppearanceColors()
        select(index: selectedIndex, animated: false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) 不支持") }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshAppearanceColors()
    }

    private func refreshAppearanceColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let isDark = effectiveAppearance.isDark
            divider.layer?.backgroundColor = DesignTokens.hair.cgColor
            pillIndicator.layer?.backgroundColor = DesignTokens.accent
                .withAlphaComponent(isDark ? 0.24 : 0.14).cgColor
            pillIndicator.layer?.borderColor = DesignTokens.accent
                .withAlphaComponent(isDark ? 0.36 : 0.26).cgColor
            iconView.contentTintColor = DesignTokens.label3
        }
    }

    override func layout() {
        super.layout()
        glassSurface.hostView.frame = bounds
        foregroundHost.frame = bounds
        if !glassSurface.isNativeLiquidGlass {
            layer?.shadowPath = CGPath(
                roundedRect: bounds,
                cornerWidth: Self.barHeight / 2,
                cornerHeight: Self.barHeight / 2,
                transform: nil
            )
        }
        let midY = bounds.height / 2
        iconView.frame = NSRect(x: 9, y: (midY - 7).rounded(), width: 15, height: 14)
        divider.frame = NSRect(x: 28, y: (midY - 6.5).rounded(), width: 0.5, height: 13)

        var x: CGFloat = 34
        let btnY = ((bounds.height - Self.buttonSize.height) / 2).rounded()
        for button in buttons {
            button.frame = NSRect(x: x, y: btnY, width: Self.buttonSize.width, height: Self.buttonSize.height)
            x += Self.buttonSize.width + Self.itemGap
        }
        moveIndicator(to: selectedIndex, animated: false)
        indicatorPositioned = true
    }

    func select(index: Int, animated: Bool) {
        selectedIndex = index
        for (i, button) in buttons.enumerated() {
            button.setSelected(i == index)
        }
        moveIndicator(to: index, animated: animated && indicatorPositioned)
    }

    private func moveIndicator(to index: Int, animated: Bool) {
        guard buttons.indices.contains(index) else { return }
        let target = buttons[index].frame
        guard target.width > 0 else { return }
        if !animated {
            pillIndicator.frame = target
            return
        }
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.22
            ctx.timingFunction = DesignTokens.Motion.easeOutStrong
            pillIndicator.animator().frame = target
        }
    }
}

/// 字号档按钮（纯数字等宽 12 / 14 / 17 / 21，alignmentRectInsets=zero 严防 macOS 26 拉伸）
@MainActor
final class FontSizeOptionButton: NSButton {
    var onActivated: (() -> Void)?
    private var isHot = false
    private var isSelectedState = false
    private var trackingArea: NSTrackingArea?
    private let digitText: String

    init(label: String) {
        self.digitText = label
        super.init(frame: .zero)
        isBordered = false
        bezelStyle = .regularSquare
        title = label
        wantsLayer = true
        layer?.cornerRadius = 7
        applyStyle()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) 不支持") }

    override var alignmentRectInsets: NSEdgeInsets { NSEdgeInsetsZero }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyStyle()
    }

    func setSelected(_ selected: Bool) {
        isSelectedState = selected
        applyStyle()
    }

    private func applyStyle() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = (!isSelectedState && isHot)
                ? DesignTokens.fillHover.cgColor
                : NSColor.clear.cgColor
            let color: NSColor = isSelectedState
                ? DesignTokens.accent
                : (isHot ? DesignTokens.label1 : DesignTokens.label2)
            let weight: NSFont.Weight = isSelectedState ? .semibold : .medium
            attributedTitle = NSAttributedString(string: digitText, attributes: [
                .font: NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: weight),
                .foregroundColor: color,
            ])
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways], owner: self)
        addTrackingArea(area)
        trackingArea = area
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        addCursorRect(bounds, cursor: .pointingHand)
    }

    override func mouseEntered(with event: NSEvent) {
        isHot = true
        applyStyle()
    }

    override func mouseExited(with event: NSEvent) {
        isHot = false
        applyStyle()
    }

    override func mouseDown(with event: NSEvent) {
        TactilePress.animate(view: self, pressed: true, scale: 0.94)
        onActivated?()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.10) { [weak self] in
            guard let self else { return }
            TactilePress.animate(view: self, pressed: false)
        }
    }
}

// MARK: - NSEvent → HotkeyModifiers 桥（UI 层；Core 无 AppKit）

extension NSEvent.ModifierFlags {
    var hotkeyModifiers: HotkeyModifiers {
        var mods: HotkeyModifiers = []
        if contains(.command) { mods.insert(.command) }
        if contains(.shift) { mods.insert(.shift) }
        if contains(.option) { mods.insert(.option) }
        if contains(.control) { mods.insert(.control) }
        return mods
    }
}

@MainActor
final class MosaicContextMenuTarget: NSObject {
    private var nextID = 1
    private var handlers: [Int: @MainActor () -> Void] = [:]

    func register(_ handler: @escaping @MainActor () -> Void) -> Int {
        let id = nextID
        nextID += 1
        handlers[id] = handler
        return id
    }

    @objc func invoke(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? Int else { return }
        handlers[id]?()
    }
}
