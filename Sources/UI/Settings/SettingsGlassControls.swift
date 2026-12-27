import AppKit

/// 设置窗玻璃控件库（恒定浅色晶透玻璃体系）
///
/// 层级架构（Impeccable + Apple Craft）：
/// 1. 窗底：`AdaptiveGlassView(.menu, .behindWindow, .aqua)` 全窗澄澈磨砂
/// 2. 侧栏：轻退一层（微冷灰透层）承载左对齐导航，选中项用浮起白晶胶囊 + 强调色图标
/// 3. 分组卡：`SettingsGlassCard`（白晶半透 `0.56` + 0.5pt 细边 + 顶缘 1pt 高光，无脏黑投影晕边）
/// 4. 控件：`GlassSwitch`、`GlassSegmentedControl`、`GlassPopUpButton`、`GlassMiniButton`、
///    `GlassIconButton`、`GlassStepperControl`、`GlassHotkeyRecorderView` 统一 26pt 高与 7pt 圆角节奏。
///
/// 纪律：颜色/圆角/字阶/动效从 `DesignTokens` 取值，所有视图严格 `@MainActor`。

// MARK: - 显式 CoreAnimation 辅助（绕过 AppKit NSViewBackingLayer 隐式动作屏蔽，支持中途打断无缝衔接）

@MainActor
private enum GlassMotion {
    static func animateBackgroundColor(
        _ layer: CALayer?,
        to color: CGColor,
        duration: CFTimeInterval = DesignTokens.Motion.hoverDuration,
        animated: Bool
    ) {
        guard let layer else { return }
        let current = layer.presentation()?.backgroundColor ?? layer.backgroundColor
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.backgroundColor = color
        CATransaction.commit()
        guard animated, !DesignTokens.Motion.reduceMotion, let current, current != color else { return }
        let anim = CABasicAnimation(keyPath: "backgroundColor")
        anim.fromValue = current
        anim.toValue = color
        anim.duration = duration
        anim.timingFunction = DesignTokens.Motion.easeOutStrong
        layer.add(anim, forKey: "glass.backgroundColor")
    }

    static func animateBorderColor(
        _ layer: CALayer?,
        to color: CGColor,
        duration: CFTimeInterval = DesignTokens.Motion.hoverDuration,
        animated: Bool
    ) {
        guard let layer else { return }
        let current = layer.presentation()?.borderColor ?? layer.borderColor
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.borderColor = color
        CATransaction.commit()
        guard animated, !DesignTokens.Motion.reduceMotion, let current, current != color else { return }
        let anim = CABasicAnimation(keyPath: "borderColor")
        anim.fromValue = current
        anim.toValue = color
        anim.duration = duration
        anim.timingFunction = DesignTokens.Motion.easeOutStrong
        layer.add(anim, forKey: "glass.borderColor")
    }

    static func animateBorderWidth(
        _ layer: CALayer?,
        to width: CGFloat,
        duration: CFTimeInterval = DesignTokens.Motion.hoverDuration,
        animated: Bool
    ) {
        guard let layer else { return }
        let current = layer.presentation()?.borderWidth ?? layer.borderWidth
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.borderWidth = width
        CATransaction.commit()
        guard animated, !DesignTokens.Motion.reduceMotion, abs(current - width) > 0.01 else { return }
        let anim = CABasicAnimation(keyPath: "borderWidth")
        anim.fromValue = current
        anim.toValue = width
        anim.duration = duration
        anim.timingFunction = DesignTokens.Motion.easeOutStrong
        layer.add(anim, forKey: "glass.borderWidth")
    }

    static func animateOpacity(
        _ layer: CALayer?,
        to opacity: Float,
        duration: CFTimeInterval = DesignTokens.Motion.hoverDuration,
        animated: Bool
    ) {
        guard let layer else { return }
        let current = layer.presentation()?.opacity ?? layer.opacity
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.opacity = opacity
        CATransaction.commit()
        guard animated, !DesignTokens.Motion.reduceMotion, abs(current - opacity) > 0.005 else { return }
        let anim = CABasicAnimation(keyPath: "opacity")
        anim.fromValue = current
        anim.toValue = opacity
        anim.duration = duration
        anim.timingFunction = DesignTokens.Motion.easeOutStrong
        layer.add(anim, forKey: "glass.opacity")
    }
}

// MARK: - 晶透分组卡（干净、轻盈、无脏阴影晕边）

@MainActor
final class SettingsGlassCard: NSView {
    let contentContainer = NSView()
    private let cornerRadius: CGFloat
    private let specularLayer = CAGradientLayer()

    init(cornerRadius: CGFloat = 11) {
        self.cornerRadius = cornerRadius
        super.init(frame: .zero)
        wantsLayer = true
        translatesAutoresizingMaskIntoConstraints = false
        appearance = NSAppearance(named: .aqua)

        layer?.cornerRadius = cornerRadius
        layer?.cornerCurve = .continuous
        layer?.borderWidth = 0.5
        layer?.masksToBounds = true

        // 顶缘 1pt 镜面受光（左右圆角柔缓淡出）
        specularLayer.startPoint = CGPoint(x: 0, y: 0.5)
        specularLayer.endPoint = CGPoint(x: 1, y: 0.5)
        specularLayer.locations = [0, 0.12, 0.88, 1]
        layer?.addSublayer(specularLayer)

        contentContainer.wantsLayer = true
        contentContainer.appearance = NSAppearance(named: .aqua)
        contentContainer.translatesAutoresizingMaskIntoConstraints = false
        addSubview(contentContainer)
        NSLayoutConstraint.activate([
            contentContainer.topAnchor.constraint(equalTo: topAnchor),
            contentContainer.bottomAnchor.constraint(equalTo: bottomAnchor),
            contentContainer.leadingAnchor.constraint(equalTo: leadingAnchor),
            contentContainer.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])

        refreshAppearanceColors()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("SettingsGlassCard 只走代码创建") }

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

    private func refreshAppearanceColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let isDark = effectiveAppearance.isDark
            layer?.backgroundColor = (isDark
                ? NSColor.white.withAlphaComponent(0.06)
                : NSColor.white.withAlphaComponent(0.56)).cgColor
            layer?.borderColor = (isDark
                ? NSColor.white.withAlphaComponent(0.12)
                : NSColor.black.withAlphaComponent(0.075)).cgColor
            let hiAlpha: CGFloat = isDark ? 0.14 : 0.72
            specularLayer.colors = [
                NSColor.white.withAlphaComponent(0).cgColor,
                NSColor.white.withAlphaComponent(hiAlpha).cgColor,
                NSColor.white.withAlphaComponent(hiAlpha).cgColor,
                NSColor.white.withAlphaComponent(0).cgColor,
            ]
        }
    }
}

/// 兼容保留：浮空场景用的晶透玻璃容器（设置页内分组卡统一使用 `SettingsGlassCard`）
@MainActor
final class CrystalGlassContainer: NSView {
    let contentContainer = NSView()
    private let glassSurface: DesignTokens.Mat.LiquidGlassSurface
    private let shadowHost: OuterShadowView
    let margin: CGFloat
    private let cornerRadius: CGFloat

    init(cornerRadius: CGFloat, tintAlpha: CGFloat = 0.08, shadowMargin: CGFloat = 14) {
        self.margin = shadowMargin
        self.cornerRadius = cornerRadius
        self.glassSurface = DesignTokens.Mat.fixedLightCrystalBlur(
            cornerRadius: cornerRadius,
            tintAlpha: tintAlpha
        )
        self.shadowHost = OuterShadowView(spec: .pill, margin: shadowMargin, cornerRadius: cornerRadius)
        super.init(frame: .zero)
        wantsLayer = true
        appearance = NSAppearance(named: .aqua)

        shadowHost.translatesAutoresizingMaskIntoConstraints = false
        addSubview(shadowHost)
        let glassHost = glassSurface.hostView
        glassHost.translatesAutoresizingMaskIntoConstraints = false
        addSubview(glassHost)
        contentContainer.wantsLayer = true
        contentContainer.appearance = NSAppearance(named: .aqua)
        contentContainer.translatesAutoresizingMaskIntoConstraints = false
        addSubview(contentContainer)

        NSLayoutConstraint.activate([
            shadowHost.leadingAnchor.constraint(equalTo: leadingAnchor),
            shadowHost.trailingAnchor.constraint(equalTo: trailingAnchor),
            shadowHost.topAnchor.constraint(equalTo: topAnchor),
            shadowHost.bottomAnchor.constraint(equalTo: bottomAnchor),
            glassHost.leadingAnchor.constraint(equalTo: leadingAnchor, constant: margin),
            glassHost.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -margin),
            glassHost.topAnchor.constraint(equalTo: topAnchor, constant: margin),
            glassHost.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -margin),
            contentContainer.leadingAnchor.constraint(equalTo: glassHost.leadingAnchor),
            contentContainer.trailingAnchor.constraint(equalTo: glassHost.trailingAnchor),
            contentContainer.topAnchor.constraint(equalTo: glassHost.topAnchor),
            contentContainer.bottomAnchor.constraint(equalTo: glassHost.bottomAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("CrystalGlassContainer 只走代码创建") }

    override func layout() {
        super.layout()
        shadowHost.refreshGeometry()
    }
}

// MARK: - 竖向 Tab 栏（左对齐固定图标列 + 浮起白晶选中胶囊 + 弹簧滑移）

@MainActor
final class GlassTabRail: NSView {
    struct Item {
        let title: String
        let symbol: String
        let tint: NSColor
    }

    private let items: [Item]
    private var buttons: [GlassTabRailButton] = []
    private let pill = CALayer()
    private(set) var selectedIndex: Int = 0
    var onSelect: (Int) -> Void = { _ in }

    init(items: [Item]) {
        self.items = items
        super.init(frame: .zero)
        wantsLayer = true
        translatesAutoresizingMaskIntoConstraints = false

        pill.cornerRadius = 9
        pill.cornerCurve = .continuous
        pill.borderWidth = 0.5
        pill.shadowOpacity = 1
        pill.shadowRadius = 3
        pill.shadowOffset = CGSize(width: 0, height: -1)
        layer?.addSublayer(pill)

        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 4
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(lessThanOrEqualTo: bottomAnchor),
        ])
        for (i, item) in items.enumerated() {
            let button = GlassTabRailButton(title: item.title, symbol: item.symbol, tint: item.tint)
            button.tag = i
            button.target = self
            button.action = #selector(itemTapped(_:))
            buttons.append(button)
            stack.addArrangedSubview(button)
            button.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
        refreshAppearanceColors()
        applySelection(animated: false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("GlassTabRail 只走代码创建") }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshAppearanceColors()
    }

    private func refreshAppearanceColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let isDark = effectiveAppearance.isDark
            pill.backgroundColor = (isDark
                ? NSColor.white.withAlphaComponent(0.14)
                : NSColor.white.withAlphaComponent(0.84)).cgColor
            pill.borderColor = (isDark
                ? NSColor.white.withAlphaComponent(0.18)
                : NSColor.black.withAlphaComponent(0.075)).cgColor
            pill.shadowColor = NSColor.black.withAlphaComponent(isDark ? 0.22 : 0.055).cgColor
        }
    }

    func setSelectedIndex(_ index: Int, animated: Bool = false) {
        guard buttons.indices.contains(index), index != selectedIndex || pill.frame == .zero else { return }
        selectedIndex = index
        applySelection(animated: animated)
    }

    @objc private func itemTapped(_ sender: NSButton) {
        guard sender.tag != selectedIndex else { return }
        selectedIndex = sender.tag
        applySelection(animated: true)
        onSelect(selectedIndex)
    }

    override func layout() {
        super.layout()
        guard buttons.indices.contains(selectedIndex) else { return }
        let frame = buttons[selectedIndex].convert(buttons[selectedIndex].bounds, to: self)
        if pill.frame == .zero || abs(pill.bounds.width - frame.width) > 0.5 || abs(pill.bounds.height - frame.height) > 0.5 {
            applySelection(animated: false)
        }
    }

    private func applySelection(animated: Bool) {
        let shouldAnimate = animated && window != nil && !DesignTokens.Motion.reduceMotion
        for (i, button) in buttons.enumerated() {
            button.setSelectedState(i == selectedIndex, animated: shouldAnimate)
        }
        guard buttons.indices.contains(selectedIndex) else { return }
        layoutSubtreeIfNeeded()
        let frame = buttons[selectedIndex].convert(buttons[selectedIndex].bounds, to: self)
        let fromPos = pill.presentation()?.position ?? pill.position
        let fromBounds = pill.presentation()?.bounds ?? pill.bounds
        let targetPos = CGPoint(x: frame.midX, y: frame.midY)
        let targetBounds = CGRect(origin: .zero, size: frame.size)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        pill.bounds = targetBounds
        pill.position = targetPos
        pill.opacity = 1
        CATransaction.commit()
        guard shouldAnimate else { return }
        if abs(targetPos.y - fromPos.y) > 0.5 || abs(targetPos.x - fromPos.x) > 0.5 {
            let spring = CASpringAnimation(keyPath: "position")
            spring.fromValue = NSValue(point: fromPos)
            spring.toValue = NSValue(point: targetPos)
            spring.stiffness = 300
            spring.damping = 29
            spring.mass = 0.90
            spring.duration = spring.settlingDuration
            pill.add(spring, forKey: "rail.glide")
        }
        if abs(targetBounds.width - fromBounds.width) > 0.5 || abs(targetBounds.height - fromBounds.height) > 0.5 {
            let bSpring = CASpringAnimation(keyPath: "bounds")
            bSpring.fromValue = NSValue(rect: fromBounds)
            bSpring.toValue = NSValue(rect: targetBounds)
            bSpring.stiffness = 300
            bSpring.damping = 29
            bSpring.mass = 0.90
            bSpring.duration = bSpring.settlingDuration
            pill.add(bSpring, forKey: "rail.bounds")
        }
    }
}

/// 竖向 tab 单元：严格左对齐（22pt 彩色圆角微徽标 + 9pt 间距 + 标签），选中态徽标实心亮起
@MainActor
private final class GlassTabRailButton: NSButton {
    private let labelText: String
    private let tintColor: NSColor
    private let iconBadge = NSView()
    private let iconView = NSImageView()
    private let textLabel = NSTextField(labelWithString: "")
    private let hoverLayer = CALayer()
    private var isHot = false
    private var isSelectedState = false
    private var trackingArea: NSTrackingArea?

    init(title labelText: String, symbol: String, tint: NSColor) {
        self.labelText = labelText
        self.tintColor = tint
        super.init(frame: .zero)
        isBordered = false
        focusRingType = .none
        bezelStyle = .regularSquare
        title = ""
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true

        hoverLayer.cornerRadius = 9
        hoverLayer.cornerCurve = .continuous
        hoverLayer.opacity = 0
        layer?.insertSublayer(hoverLayer, at: 0)

        iconBadge.wantsLayer = true
        iconBadge.layer?.cornerRadius = 6
        iconBadge.layer?.cornerCurve = .continuous
        iconBadge.translatesAutoresizingMaskIntoConstraints = false
        addSubview(iconBadge)

        iconView.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 11.5, weight: .semibold))
        iconView.imageScaling = .scaleProportionallyDown
        iconView.translatesAutoresizingMaskIntoConstraints = false
        iconBadge.addSubview(iconView)

        textLabel.stringValue = labelText
        textLabel.translatesAutoresizingMaskIntoConstraints = false
        addSubview(textLabel)

        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 34),
            iconBadge.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 9),
            iconBadge.centerYAnchor.constraint(equalTo: centerYAnchor),
            iconBadge.widthAnchor.constraint(equalToConstant: 22),
            iconBadge.heightAnchor.constraint(equalToConstant: 22),
            iconView.centerXAnchor.constraint(equalTo: iconBadge.centerXAnchor),
            iconView.centerYAnchor.constraint(equalTo: iconBadge.centerYAnchor),
            textLabel.leadingAnchor.constraint(equalTo: iconBadge.trailingAnchor, constant: 9),
            textLabel.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -10),
            textLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])

        setAccessibilityTitle(labelText)
        applyStyle()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var alignmentRectInsets: NSEdgeInsets { NSEdgeInsetsZero }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let local = convert(point, from: superview)
        return bounds.contains(local) ? self : nil
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        hoverLayer.frame = bounds
        CATransaction.commit()
    }

    func setSelectedState(_ selected: Bool, animated: Bool = false) {
        isSelectedState = selected
        applyStyle(animated: animated)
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
        applyStyle(animated: true)
    }

    override func mouseExited(with event: NSEvent) {
        isHot = false
        applyStyle(animated: true)
    }

    override func mouseDown(with event: NSEvent) {
        TactilePress.animate(view: self, pressed: true)
        super.mouseDown(with: event)
        TactilePress.animate(view: self, pressed: false)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyStyle(animated: false)
    }

    private func applyStyle(animated: Bool = false) {
        let shouldAnimate = animated && window != nil
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let isDark = effectiveAppearance.isDark
            hoverLayer.backgroundColor = (isDark
                ? NSColor.white.withAlphaComponent(0.06)
                : NSColor.black.withAlphaComponent(0.045)).cgColor

            GlassMotion.animateOpacity(
                hoverLayer,
                to: (!isSelectedState && isHot) ? 1 : 0,
                duration: 0.14,
                animated: shouldAnimate
            )

            if isSelectedState {
                GlassMotion.animateBackgroundColor(iconBadge.layer, to: tintColor.cgColor, duration: 0.18, animated: shouldAnimate)
                iconView.contentTintColor = .white
                textLabel.textColor = DesignTokens.label1
                textLabel.font = .systemFont(ofSize: 13, weight: .semibold)
            } else if isHot {
                GlassMotion.animateBackgroundColor(iconBadge.layer, to: tintColor.withAlphaComponent(0.18).cgColor, duration: 0.14, animated: shouldAnimate)
                iconView.contentTintColor = tintColor
                textLabel.textColor = DesignTokens.label1
                textLabel.font = .systemFont(ofSize: 13, weight: .medium)
            } else {
                GlassMotion.animateBackgroundColor(iconBadge.layer, to: tintColor.withAlphaComponent(0.12).cgColor, duration: 0.16, animated: shouldAnimate)
                iconView.contentTintColor = tintColor.withAlphaComponent(0.88)
                textLabel.textColor = DesignTokens.label1.withAlphaComponent(0.78)
                textLabel.font = .systemFont(ofSize: 13, weight: .regular)
            }
        }
    }
}

// MARK: - 玻璃分段选择器（凹槽微透底 + 浮起白晶选中滑块）

@MainActor
final class GlassSegmentedControl: NSView {
    private let segmentTitles: [String]
    private var buttons: [GlassSegmentButton] = []
    private let pill = CALayer()
    private(set) var selectedIndex: Int = 0
    var isEnabled: Bool = true {
        didSet { applyEnabledState() }
    }
    var onSelect: (Int) -> Void = { _ in }

    init(titles: [String]) {
        self.segmentTitles = titles
        super.init(frame: .zero)
        wantsLayer = true
        translatesAutoresizingMaskIntoConstraints = false

        layer?.cornerRadius = 9
        layer?.cornerCurve = .continuous
        layer?.borderWidth = 0.5

        pill.cornerRadius = 7
        pill.cornerCurve = .continuous
        pill.borderWidth = 0.5
        pill.shadowOpacity = 1
        pill.shadowRadius = 2.5
        pill.shadowOffset = CGSize(width: 0, height: -0.5)
        layer?.addSublayer(pill)

        let stack = NSStackView()
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 2
        stack.edgeInsets = NSEdgeInsets(top: 2, left: 2, bottom: 2, right: 2)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
            heightAnchor.constraint(equalToConstant: 28),
        ])
        for (i, title) in titles.enumerated() {
            let button = GlassSegmentButton(title: title)
            button.tag = i
            button.target = self
            button.action = #selector(segmentTapped(_:))
            buttons.append(button)
            stack.addArrangedSubview(button)
        }
        refreshAppearanceColors()
        applySelection(animated: false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("GlassSegmentedControl 只走代码创建") }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshAppearanceColors()
    }

    private func refreshAppearanceColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let isDark = effectiveAppearance.isDark
            layer?.backgroundColor = (isDark
                ? NSColor.white.withAlphaComponent(0.06)
                : NSColor.black.withAlphaComponent(0.055)).cgColor
            layer?.borderColor = (isDark
                ? NSColor.white.withAlphaComponent(0.10)
                : NSColor.black.withAlphaComponent(0.07)).cgColor
            pill.backgroundColor = (isDark
                ? NSColor.white.withAlphaComponent(0.18)
                : NSColor.white.withAlphaComponent(0.94)).cgColor
            pill.borderColor = (isDark
                ? NSColor.white.withAlphaComponent(0.22)
                : NSColor.black.withAlphaComponent(0.08)).cgColor
            pill.shadowColor = NSColor.black.withAlphaComponent(isDark ? 0.25 : 0.08).cgColor
        }
    }

    func setSelectedIndex(_ index: Int, animated: Bool = false) {
        guard buttons.indices.contains(index), index != selectedIndex || pill.frame == .zero else { return }
        selectedIndex = index
        applySelection(animated: animated)
    }

    @objc private func segmentTapped(_ sender: NSButton) {
        guard isEnabled, sender.tag != selectedIndex else { return }
        selectedIndex = sender.tag
        applySelection(animated: true)
        onSelect(selectedIndex)
    }

    private func applyEnabledState() {
        for button in buttons {
            button.isEnabled = isEnabled
        }
        alphaValue = isEnabled ? 1.0 : 0.45
        window?.invalidateCursorRects(for: self)
    }

    override func layout() {
        super.layout()
        guard buttons.indices.contains(selectedIndex) else { return }
        let frame = buttons[selectedIndex].convert(buttons[selectedIndex].bounds, to: self)
        if pill.frame == .zero || abs(pill.bounds.width - frame.width) > 0.5 || abs(pill.bounds.height - frame.height) > 0.5 {
            applySelection(animated: false)
        }
    }

    private func applySelection(animated: Bool) {
        for (i, button) in buttons.enumerated() {
            button.setSelectedState(i == selectedIndex)
        }
        guard buttons.indices.contains(selectedIndex) else { return }
        let target = buttons[selectedIndex]
        layoutSubtreeIfNeeded()
        let frame = target.convert(target.bounds, to: self)
        let fromPos = pill.presentation()?.position ?? pill.position
        let fromBounds = pill.presentation()?.bounds ?? pill.bounds
        let targetPos = CGPoint(x: frame.midX, y: frame.midY)
        let targetBounds = CGRect(origin: .zero, size: frame.size)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        pill.bounds = targetBounds
        pill.position = targetPos
        pill.opacity = 1
        CATransaction.commit()
        guard animated, window != nil, !DesignTokens.Motion.reduceMotion else { return }
        if abs(targetPos.x - fromPos.x) > 0.5 || abs(targetPos.y - fromPos.y) > 0.5 {
            let spring = CASpringAnimation(keyPath: "position")
            spring.fromValue = NSValue(point: fromPos)
            spring.toValue = NSValue(point: targetPos)
            spring.stiffness = 320
            spring.damping = 30
            spring.mass = 0.90
            spring.duration = spring.settlingDuration
            pill.add(spring, forKey: "seg.glide")
        }
        if abs(targetBounds.width - fromBounds.width) > 0.5 || abs(targetBounds.height - fromBounds.height) > 0.5 {
            let bSpring = CASpringAnimation(keyPath: "bounds")
            bSpring.fromValue = NSValue(rect: fromBounds)
            bSpring.toValue = NSValue(rect: targetBounds)
            bSpring.stiffness = 320
            bSpring.damping = 30
            bSpring.mass = 0.90
            bSpring.duration = bSpring.settlingDuration
            pill.add(bSpring, forKey: "seg.bounds")
        }
    }
}

@MainActor
private final class GlassSegmentButton: NSButton {
    private let labelText: String
    private var isHot = false
    private var isSelectedState = false
    private var trackingArea: NSTrackingArea?

    init(title: String) {
        self.labelText = title
        super.init(frame: .zero)
        isBordered = false
        focusRingType = .none
        bezelStyle = .regularSquare
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .horizontal)
        applyStyle()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var alignmentRectInsets: NSEdgeInsets { NSEdgeInsetsZero }

    override var intrinsicContentSize: NSSize {
        let w = ceil(attributedTitle.size().width)
        return NSSize(width: max(56, w + 20), height: 24)
    }

    func setSelectedState(_ selected: Bool) {
        isSelectedState = selected
        applyStyle()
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
        if isEnabled {
            addCursorRect(bounds, cursor: .pointingHand)
        }
    }

    override func mouseEntered(with event: NSEvent) {
        guard isEnabled else { return }
        isHot = true
        applyStyle()
    }

    override func mouseExited(with event: NSEvent) {
        isHot = false
        applyStyle()
    }

    override func mouseDown(with event: NSEvent) {
        guard isEnabled else { return }
        TactilePress.animate(view: self, pressed: true)
        super.mouseDown(with: event)
        TactilePress.animate(view: self, pressed: false)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyStyle()
    }

    private func applyStyle() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let color: NSColor
            if isSelectedState {
                color = NSColor(srgbRed: 0.0, green: 0.41, blue: 0.85, alpha: 1)
            } else if isHot {
                color = DesignTokens.label1.withAlphaComponent(0.82)
            } else {
                color = DesignTokens.label2
            }
            setAccessibilityTitle(labelText)
            attributedTitle = NSAttributedString(string: labelText, attributes: [
                .font: NSFont.systemFont(ofSize: 12, weight: isSelectedState ? .semibold : .regular),
                .foregroundColor: color,
            ])
        }
    }
}

// MARK: - 玻璃弹出按钮（26pt 高 + 7pt 圆角 + 当前项对勾）

@MainActor
final class GlassPopUpButton: NSButton {
    private var isHot = false
    private var trackingArea: NSTrackingArea?
    private let titleLabel = NSTextField(labelWithString: "")
    private let chevronView = NSImageView()
    private let glassLayer = CALayer()

    var onSelect: (String) -> Void = { _ in }
    private(set) var selectedRawValue: String = ""

    init() {
        super.init(frame: .zero)
        isBordered = false
        focusRingType = .none
        bezelStyle = .regularSquare
        title = ""
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true

        glassLayer.cornerRadius = 7
        glassLayer.cornerCurve = .continuous
        glassLayer.borderWidth = 0.5
        glassLayer.shadowOpacity = 1
        glassLayer.shadowRadius = 1.5
        glassLayer.shadowOffset = CGSize(width: 0, height: -0.5)
        layer?.insertSublayer(glassLayer, at: 0)

        titleLabel.font = .systemFont(ofSize: 12.5, weight: .regular)
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        addSubview(titleLabel)

        chevronView.image = NSImage(
            systemSymbolName: "chevron.up.chevron.down",
            accessibilityDescription: nil
        )?.withSymbolConfiguration(.init(pointSize: 9, weight: .semibold))
        chevronView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(chevronView)

        NSLayoutConstraint.activate([
            titleLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            titleLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
            chevronView.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -9),
            chevronView.centerYAnchor.constraint(equalTo: centerYAnchor),
            titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: chevronView.leadingAnchor, constant: -6),
            heightAnchor.constraint(equalToConstant: 26),
        ])
        applyStyle()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("GlassPopUpButton 只走代码创建") }

    override var alignmentRectInsets: NSEdgeInsets { NSEdgeInsetsZero }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let local = convert(point, from: superview)
        return bounds.contains(local) ? self : nil
    }

    func configure(items: [(title: String, rawValue: String)], selectedRawValue: String) {
        let menu = NSMenu()
        for item in items {
            let menuItem = NSMenuItem(title: item.title, action: #selector(menuItemPicked(_:)), keyEquivalent: "")
            menuItem.target = self
            menuItem.representedObject = item.rawValue
            menu.addItem(menuItem)
        }
        self.menu = menu
        self.selectedRawValue = selectedRawValue
        syncTitle()
    }

    func select(rawValue: String) {
        selectedRawValue = rawValue
        syncTitle()
    }

    @objc private func menuItemPicked(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String else { return }
        selectedRawValue = raw
        syncTitle()
        onSelect(raw)
    }

    private func syncTitle() {
        var matchedTitle = ""
        for item in menu?.items ?? [] {
            let isSelected = (item.representedObject as? String) == selectedRawValue
            item.state = isSelected ? .on : .off
            if isSelected { matchedTitle = item.title }
        }
        titleLabel.stringValue = matchedTitle
    }

    override func layout() {
        super.layout()
        glassLayer.frame = bounds
    }

    override func mouseDown(with event: NSEvent) {
        TactilePress.animate(view: self, pressed: true)
        if let menu {
            let selected = menu.items.first(where: { ($0.representedObject as? String) == selectedRawValue })
            let origin = NSPoint(x: 0, y: bounds.height + 4)
            menu.popUp(positioning: selected, at: origin, in: self)
        }
        TactilePress.animate(view: self, pressed: false)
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
        applyStyle(animated: true)
    }

    override func mouseExited(with event: NSEvent) {
        isHot = false
        applyStyle(animated: true)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyStyle(animated: false)
    }

    private func applyStyle(animated: Bool = false) {
        let shouldAnimate = animated && window != nil
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let isDark = effectiveAppearance.isDark
            let bg = (isHot
                ? (isDark ? NSColor.white.withAlphaComponent(0.14) : NSColor.white.withAlphaComponent(0.95))
                : (isDark ? NSColor.white.withAlphaComponent(0.08) : NSColor.white.withAlphaComponent(0.78))).cgColor
            let border = (isDark
                ? NSColor.white.withAlphaComponent(0.14)
                : NSColor.black.withAlphaComponent(0.10)).cgColor
            GlassMotion.animateBackgroundColor(glassLayer, to: bg, animated: shouldAnimate)
            GlassMotion.animateBorderColor(glassLayer, to: border, animated: shouldAnimate)
            glassLayer.shadowColor = NSColor.black.withAlphaComponent(isDark ? 0.2 : 0.05).cgColor
            titleLabel.textColor = DesignTokens.label1
            chevronView.contentTintColor = DesignTokens.label2
        }
    }
}

// MARK: - 玻璃步进器（统一替代 stock 白框 + 金属 NSStepper）

@MainActor
final class GlassStepperControl: NSView, NSTextFieldDelegate {
    private let minValue: Int
    private let maxValue: Int
    private let unitSuffix: String
    private let step: Int
    private(set) var value: Int

    var onValueChange: (Int) -> Void = { _ in }

    private let minusBtn = GlassStepperButton(cornerSide: .leading)
    private let plusBtn = GlassStepperButton(cornerSide: .trailing)
    private let divLeft = NSView()
    private let divRight = NSView()
    private let centerArea = GlassStepperCenterArea()
    private let valueLabel = NSTextField(labelWithString: "")
    private let inputField = FocusTrackingTextField()
    private var isEditing = false
    private var holdTickCount = 0

    override var mouseDownCanMoveWindow: Bool { false }

    init(value: Int, minValue: Int, maxValue: Int, unitSuffix: String = "条", step: Int = 1) {
        self.value = min(max(value, minValue), maxValue)
        self.minValue = minValue
        self.maxValue = maxValue
        self.unitSuffix = unitSuffix
        self.step = max(1, step)
        super.init(frame: .zero)
        wantsLayer = true
        translatesAutoresizingMaskIntoConstraints = false
        layer?.cornerRadius = 7
        layer?.cornerCurve = .continuous
        layer?.borderWidth = 0.5
        layer?.shadowOpacity = 1
        layer?.shadowRadius = 1.5
        layer?.shadowOffset = CGSize(width: 0, height: -0.5)
        toolTip = "点击数字可直接输入（\(minValue)–\(maxValue)）；点击 +/- 每次 ±\(self.step)，按住加速，⌥ 微调 ±1"

        configureStepButton(minusBtn, symbol: "minus", action: #selector(decrementTapped))
        configureStepButton(plusBtn, symbol: "plus", action: #selector(incrementTapped))
        minusBtn.onPressBegin = { [weak self] in self?.holdTickCount = 0 }
        minusBtn.onPressEnd = { [weak self] in self?.holdTickCount = 0 }
        plusBtn.onPressBegin = { [weak self] in self?.holdTickCount = 0 }
        plusBtn.onPressEnd = { [weak self] in self?.holdTickCount = 0 }

        divLeft.wantsLayer = true
        divLeft.translatesAutoresizingMaskIntoConstraints = false
        divRight.wantsLayer = true
        divRight.translatesAutoresizingMaskIntoConstraints = false

        centerArea.isEditingActive = { [weak self] in self?.isEditing ?? false }
        centerArea.onClick = { [weak self] in self?.beginInlineEdit() }
        centerArea.onHoverChange = { [weak self] _ in
            guard let self else { return }
            self.centerArea.updateFill(isEditing: self.isEditing, animated: true)
        }

        valueLabel.font = DesignTokens.Font.monoDigit(12)
        valueLabel.alignment = .center
        valueLabel.translatesAutoresizingMaskIntoConstraints = false

        inputField.font = DesignTokens.Font.monoDigit(12)
        inputField.alignment = .center
        inputField.isEditable = true
        inputField.isSelectable = true
        inputField.isBordered = false
        inputField.drawsBackground = false
        inputField.focusRingType = .none
        inputField.usesSingleLineMode = true
        inputField.maximumNumberOfLines = 1
        inputField.lineBreakMode = .byClipping
        if let cell = inputField.cell as? NSTextFieldCell {
            cell.isScrollable = true
            cell.wraps = false
            cell.usesSingleLineMode = true
        }
        inputField.isHidden = true
        inputField.delegate = self
        inputField.translatesAutoresizingMaskIntoConstraints = false

        centerArea.addSubview(valueLabel)
        centerArea.addSubview(inputField)

        addSubview(minusBtn)
        addSubview(divLeft)
        addSubview(centerArea)
        addSubview(divRight)
        addSubview(plusBtn)

        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: 112),
            heightAnchor.constraint(equalToConstant: 26),

            minusBtn.leadingAnchor.constraint(equalTo: leadingAnchor),
            minusBtn.topAnchor.constraint(equalTo: topAnchor),
            minusBtn.bottomAnchor.constraint(equalTo: bottomAnchor),
            minusBtn.widthAnchor.constraint(equalToConstant: 28),

            divLeft.leadingAnchor.constraint(equalTo: minusBtn.trailingAnchor),
            divLeft.topAnchor.constraint(equalTo: topAnchor, constant: 5),
            divLeft.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -5),
            divLeft.widthAnchor.constraint(equalToConstant: 0.5),

            plusBtn.trailingAnchor.constraint(equalTo: trailingAnchor),
            plusBtn.topAnchor.constraint(equalTo: topAnchor),
            plusBtn.bottomAnchor.constraint(equalTo: bottomAnchor),
            plusBtn.widthAnchor.constraint(equalToConstant: 28),

            divRight.trailingAnchor.constraint(equalTo: plusBtn.leadingAnchor),
            divRight.topAnchor.constraint(equalTo: topAnchor, constant: 5),
            divRight.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -5),
            divRight.widthAnchor.constraint(equalToConstant: 0.5),

            centerArea.leadingAnchor.constraint(equalTo: divLeft.trailingAnchor, constant: 2),
            centerArea.trailingAnchor.constraint(equalTo: divRight.leadingAnchor, constant: -2),
            centerArea.topAnchor.constraint(equalTo: topAnchor, constant: 2.5),
            centerArea.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -2.5),

            valueLabel.leadingAnchor.constraint(equalTo: centerArea.leadingAnchor, constant: 1),
            valueLabel.trailingAnchor.constraint(equalTo: centerArea.trailingAnchor, constant: -1),
            valueLabel.centerYAnchor.constraint(equalTo: centerArea.centerYAnchor),

            inputField.leadingAnchor.constraint(equalTo: centerArea.leadingAnchor, constant: 1),
            inputField.trailingAnchor.constraint(equalTo: centerArea.trailingAnchor, constant: -1),
            inputField.centerYAnchor.constraint(equalTo: centerArea.centerYAnchor),
        ])

        syncUI()
        applyStyle()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("GlassStepperControl 只走代码创建") }

    private func configureStepButton(_ btn: NSButton, symbol: String, action: Selector) {
        btn.isBordered = false
        btn.focusRingType = .none
        btn.bezelStyle = .regularSquare
        btn.title = ""
        btn.imagePosition = .imageOnly
        btn.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 10, weight: .semibold))
        btn.target = self
        btn.action = action
        btn.isContinuous = true
        btn.setPeriodicDelay(0.35, interval: 0.06)
        btn.translatesAutoresizingMaskIntoConstraints = false
    }

    func setValue(_ newValue: Int) {
        value = min(max(newValue, minValue), maxValue)
        syncUI()
    }

    private func syncUI() {
        valueLabel.stringValue = "\(value) \(unitSuffix)"
        minusBtn.isEnabled = value > minValue
        plusBtn.isEnabled = value < maxValue
        minusBtn.contentTintColor = minusBtn.isEnabled ? DesignTokens.label1 : DesignTokens.label3
        plusBtn.contentTintColor = plusBtn.isEnabled ? DesignTokens.label1 : DesignTokens.label3
    }

    private func effectiveStep() -> Int {
        let mods = NSApp.currentEvent?.modifierFlags ?? []
        if mods.contains(.option) {
            return 1
        }
        if mods.contains(.shift) {
            return step * 5
        }
        if holdTickCount <= 4 {
            return step
        } else if holdTickCount <= 10 {
            return step * 2
        } else {
            return step * 5
        }
    }

    private func steppedValue(from current: Int, increasing: Bool, delta: Int) -> Int {
        let candidate: Int
        if delta > 1 {
            if increasing {
                candidate = (current % delta == 0)
                    ? current + delta
                    : ((current / delta) + 1) * delta
            } else {
                candidate = (current % delta == 0)
                    ? current - delta
                    : (current / delta) * delta
            }
        } else {
            candidate = increasing ? current + 1 : current - 1
        }
        return min(max(candidate, minValue), maxValue)
    }

    private func parseClampedValue(from text: String) -> Int? {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        let digits = trimmed.filter { $0.isASCII && $0.isNumber }
        guard !digits.isEmpty else { return nil }
        if trimmed.hasPrefix("-") {
            return minValue
        }
        let parsed = Int(digits) ?? maxValue
        return min(max(parsed, minValue), maxValue)
    }

    @objc private func decrementTapped() {
        commitInlineEditIfNeeded()
        guard value > minValue else { return }
        holdTickCount += 1
        let next = steppedValue(from: value, increasing: false, delta: effectiveStep())
        guard next != value else { return }
        value = next
        syncUI()
        onValueChange(value)
    }

    @objc private func incrementTapped() {
        commitInlineEditIfNeeded()
        guard value < maxValue else { return }
        holdTickCount += 1
        let next = steppedValue(from: value, increasing: true, delta: effectiveStep())
        guard next != value else { return }
        value = next
        syncUI()
        onValueChange(value)
    }

    @objc private func beginInlineEdit() {
        guard !isEditing else { return }
        isEditing = true
        inputField.stringValue = "\(value)"
        valueLabel.isHidden = true
        inputField.isHidden = false
        applyBorderStyle(animated: true)
        centerArea.updateFill(isEditing: true, animated: true)
        window?.makeFirstResponder(inputField)
        if let editor = inputField.currentEditor() {
            editor.selectAll(nil)
        } else {
            inputField.selectText(nil)
        }
    }

    private func commitInlineEditIfNeeded() {
        guard isEditing else { return }
        isEditing = false
        if let clamped = parseClampedValue(from: inputField.stringValue), clamped != value {
            value = clamped
            onValueChange(value)
        }
        inputField.isHidden = true
        valueLabel.isHidden = false
        applyBorderStyle(animated: true)
        centerArea.updateFill(isEditing: false, animated: true)
        syncUI()
    }

    func controlTextDidEndEditing(_ obj: Notification) {
        commitInlineEditIfNeeded()
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        if commandSelector == #selector(NSResponder.insertNewline(_:)) {
            commitInlineEditIfNeeded()
            window?.makeFirstResponder(nil)
            return true
        }
        if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
            isEditing = false
            inputField.stringValue = "\(value)"
            inputField.isHidden = true
            valueLabel.isHidden = false
            applyBorderStyle(animated: true)
            centerArea.updateFill(isEditing: false, animated: true)
            window?.makeFirstResponder(nil)
            return true
        }
        if commandSelector == #selector(NSResponder.moveUp(_:)) ||
           commandSelector == #selector(NSResponder.moveDown(_:)) {
            let increasing = commandSelector == #selector(NSResponder.moveUp(_:))
            let mods = NSApp.currentEvent?.modifierFlags ?? []
            let delta = mods.contains(.option) ? 1 : step
            let base = parseClampedValue(from: inputField.stringValue) ?? value
            let next = steppedValue(from: base, increasing: increasing, delta: delta)
            textView.string = "\(next)"
            inputField.stringValue = "\(next)"
            textView.selectAll(nil)
            return true
        }
        return false
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyStyle()
    }

    private func applyBorderStyle(animated: Bool) {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let isDark = effectiveAppearance.isDark
            let borderColor: CGColor
            let borderWidth: CGFloat
            if isEditing {
                borderColor = DesignTokens.accent.withAlphaComponent(0.85).cgColor
                borderWidth = 1.5
            } else {
                borderColor = (isDark
                    ? NSColor.white.withAlphaComponent(0.14)
                    : NSColor.black.withAlphaComponent(0.10)).cgColor
                borderWidth = 0.5
            }
            let shouldAnimate = animated && window != nil
            GlassMotion.animateBorderColor(layer, to: borderColor, duration: 0.14, animated: shouldAnimate)
            GlassMotion.animateBorderWidth(layer, to: borderWidth, duration: 0.14, animated: shouldAnimate)
        }
    }

    private func applyStyle() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let isDark = effectiveAppearance.isDark
            layer?.backgroundColor = (isDark
                ? NSColor.white.withAlphaComponent(0.08)
                : NSColor.white.withAlphaComponent(0.78)).cgColor
            layer?.shadowColor = NSColor.black.withAlphaComponent(isDark ? 0.2 : 0.05).cgColor
            valueLabel.textColor = DesignTokens.label1
            inputField.textColor = DesignTokens.label1
            divLeft.layer?.backgroundColor = DesignTokens.hair.cgColor
            divRight.layer?.backgroundColor = DesignTokens.hair.cgColor
            applyBorderStyle(animated: false)
            centerArea.updateFill(isEditing: isEditing, animated: false)
            syncUI()
        }
    }
}

// MARK: - 步进器中间整区直接输入交互容器

@MainActor
private final class GlassStepperCenterArea: NSView {
    var isEditingActive: (() -> Bool)?
    var onClick: (() -> Void)?
    var onHoverChange: ((Bool) -> Void)?
    private var isHot = false
    private var trackingArea: NSTrackingArea?

    override var mouseDownCanMoveWindow: Bool { false }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 4.5
        layer?.cornerCurve = .continuous
        translatesAutoresizingMaskIntoConstraints = false
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let local = convert(point, from: superview)
        guard bounds.contains(local) else { return nil }
        if isEditingActive?() == true {
            return super.hitTest(point)
        }
        return self
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .cursorUpdate],
            owner: self
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        addCursorRect(bounds, cursor: .iBeam)
    }

    override func cursorUpdate(with event: NSEvent) {
        NSCursor.iBeam.set()
    }

    override func mouseEntered(with event: NSEvent) {
        isHot = true
        onHoverChange?(true)
    }

    override func mouseExited(with event: NSEvent) {
        isHot = false
        onHoverChange?(false)
    }

    override func mouseDown(with event: NSEvent) {
        onClick?()
    }

    func updateFill(isEditing: Bool, animated: Bool) {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let isDark = effectiveAppearance.isDark
            let bg: NSColor
            if isEditing {
                bg = isDark ? NSColor.white.withAlphaComponent(0.10) : NSColor.white.withAlphaComponent(0.92)
            } else if isHot {
                bg = isDark ? NSColor.white.withAlphaComponent(0.08) : NSColor.black.withAlphaComponent(0.05)
            } else {
                bg = .clear
            }
            GlassMotion.animateBackgroundColor(
                layer,
                to: bg.cgColor,
                duration: 0.12,
                animated: animated && window != nil
            )
        }
    }
}

// MARK: - 步进器微交互端点按钮（轻量悬停淡灰 + 居中按压缩放）

@MainActor
private final class GlassStepperButton: NSButton {
    enum CornerSide { case leading, trailing }

    var onPressBegin: (() -> Void)?
    var onPressEnd: (() -> Void)?

    private let cornerSide: CornerSide
    private var isHot = false
    private var isPressed = false
    private var trackingArea: NSTrackingArea?

    override var mouseDownCanMoveWindow: Bool { false }

    init(cornerSide: CornerSide) {
        self.cornerSide = cornerSide
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 6.5
        layer?.cornerCurve = .continuous
        layer?.maskedCorners = cornerSide == .leading
            ? [.layerMinXMinYCorner, .layerMinXMaxYCorner]
            : [.layerMaxXMinYCorner, .layerMaxXMaxYCorner]
        applyFill(animated: false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isEnabled: Bool {
        get { super.isEnabled }
        set {
            super.isEnabled = newValue
            if !newValue { isHot = false; isPressed = false }
            window?.invalidateCursorRects(for: self)
            applyFill(animated: false)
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
        if isEnabled {
            addCursorRect(bounds, cursor: .pointingHand)
        }
    }

    override func mouseEntered(with event: NSEvent) {
        guard isEnabled else { return }
        isHot = true
        applyFill(animated: true)
    }

    override func mouseExited(with event: NSEvent) {
        isHot = false
        applyFill(animated: true)
    }

    override func mouseDown(with event: NSEvent) {
        guard isEnabled else { return }
        onPressBegin?()
        isPressed = true
        applyFill(animated: true)
        TactilePress.animate(view: self, pressed: true, scale: 0.92)
        super.mouseDown(with: event)
        onPressEnd?()
        isPressed = false
        TactilePress.animate(view: self, pressed: false)
        applyFill(animated: true)
    }

    private func applyFill(animated: Bool) {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let isDark = effectiveAppearance.isDark
            let bg: NSColor
            if !isEnabled {
                bg = .clear
            } else if isPressed {
                bg = isDark ? NSColor.white.withAlphaComponent(0.14) : NSColor.black.withAlphaComponent(0.08)
            } else if isHot {
                bg = isDark ? NSColor.white.withAlphaComponent(0.08) : NSColor.black.withAlphaComponent(0.045)
            } else {
                bg = .clear
            }
            GlassMotion.animateBackgroundColor(layer, to: bg.cgColor, duration: 0.12, animated: animated && window != nil)
        }
    }
}

// MARK: - 玻璃开关（38×22 比例优化 + 按压微拉伸 + 临界阻尼弹簧滑移 + 轨道色平滑过渡）

@MainActor
final class GlassSwitch: NSControl {
    private(set) var isOn = false
    private let trackLayer = CALayer()
    private let knobLayer = CALayer()
    private var tracking = false
    private var isPressed = false
    private var dragStartX: CGFloat = 0
    private var knobStartOn = false
    private var lastLaidOutSize: CGSize = .zero

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        translatesAutoresizingMaskIntoConstraints = false
        trackLayer.cornerCurve = .continuous
        trackLayer.borderWidth = 0.5
        knobLayer.cornerCurve = .continuous
        knobLayer.shadowColor = NSColor.black.withAlphaComponent(0.20).cgColor
        knobLayer.shadowOpacity = 1
        knobLayer.shadowRadius = 2
        knobLayer.shadowOffset = CGSize(width: 0, height: -0.8)
        layer?.addSublayer(trackLayer)
        layer?.addSublayer(knobLayer)
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: 38),
            heightAnchor.constraint(equalToConstant: 22),
        ])
        applyStyle(animated: false, spring: false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("GlassSwitch 只走代码创建") }

    func setOn(_ on: Bool, animated: Bool) {
        guard on != isOn else { return }
        isOn = on
        applyStyle(animated: animated, spring: animated)
    }

    override func layout() {
        super.layout()
        guard bounds.width > 0, bounds.height > 0 else { return }
        if bounds.size != lastLaidOutSize {
            lastLaidOutSize = bounds.size
            applyGeometry(animated: false, spring: false)
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyTrackColors(animated: false)
    }

    private func applyGeometry(animated: Bool, spring: Bool) {
        let w = bounds.width > 0 ? bounds.width : 38
        let h = bounds.height > 0 ? bounds.height : 22
        let trackRect = CGRect(x: 0, y: 0, width: w, height: h)
        let knobSide: CGFloat = 18
        let knobWidth: CGFloat = isPressed ? 22 : knobSide
        let knobX: CGFloat = isOn ? (w - knobWidth - 2) : 2
        let targetBounds = CGRect(x: 0, y: 0, width: knobWidth, height: knobSide)
        let targetPos = CGPoint(x: knobX + knobWidth / 2, y: 2 + knobSide / 2)

        let fromPos = knobLayer.presentation()?.position ?? knobLayer.position
        let fromBounds = knobLayer.presentation()?.bounds ?? knobLayer.bounds

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        trackLayer.frame = trackRect
        trackLayer.cornerRadius = trackRect.height / 2
        knobLayer.bounds = targetBounds
        knobLayer.position = targetPos
        knobLayer.cornerRadius = knobSide / 2
        CATransaction.commit()

        guard animated, window != nil, !DesignTokens.Motion.reduceMotion else { return }

        let posChanged = abs(targetPos.x - fromPos.x) > 0.25 || abs(targetPos.y - fromPos.y) > 0.25
        let sizeChanged = abs(targetBounds.width - fromBounds.width) > 0.25 || abs(targetBounds.height - fromBounds.height) > 0.25

        if spring {
            if posChanged {
                let pAnim = CASpringAnimation(keyPath: "position")
                pAnim.fromValue = NSValue(point: fromPos)
                pAnim.toValue = NSValue(point: targetPos)
                pAnim.stiffness = 380
                pAnim.damping = 32
                pAnim.mass = 0.85
                pAnim.duration = pAnim.settlingDuration
                knobLayer.add(pAnim, forKey: "switch.pos")
            }
            if sizeChanged {
                let bAnim = CASpringAnimation(keyPath: "bounds")
                bAnim.fromValue = NSValue(rect: fromBounds)
                bAnim.toValue = NSValue(rect: targetBounds)
                bAnim.stiffness = 380
                bAnim.damping = 32
                bAnim.mass = 0.85
                bAnim.duration = bAnim.settlingDuration
                knobLayer.add(bAnim, forKey: "switch.bounds")
            }
        } else {
            if posChanged {
                let pAnim = CABasicAnimation(keyPath: "position")
                pAnim.fromValue = NSValue(point: fromPos)
                pAnim.toValue = NSValue(point: targetPos)
                pAnim.duration = 0.14
                pAnim.timingFunction = DesignTokens.Motion.easeOutStrong
                knobLayer.add(pAnim, forKey: "switch.pos")
            }
            if sizeChanged {
                let bAnim = CABasicAnimation(keyPath: "bounds")
                bAnim.fromValue = NSValue(rect: fromBounds)
                bAnim.toValue = NSValue(rect: targetBounds)
                bAnim.duration = 0.14
                bAnim.timingFunction = DesignTokens.Motion.easeOutStrong
                knobLayer.add(bAnim, forKey: "switch.bounds")
            }
        }
    }

    private func applyTrackColors(animated: Bool) {
        let shouldAnimate = animated && window != nil
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let isDark = effectiveAppearance.isDark
            let trackBg = (isOn
                ? DesignTokens.accent
                : (isDark ? NSColor.white.withAlphaComponent(0.16) : NSColor.black.withAlphaComponent(0.13))).cgColor
            let trackBorder = (isOn
                ? DesignTokens.accent.withAlphaComponent(0.15)
                : NSColor.black.withAlphaComponent(0.06)).cgColor
            GlassMotion.animateBackgroundColor(trackLayer, to: trackBg, duration: 0.20, animated: shouldAnimate)
            GlassMotion.animateBorderColor(trackLayer, to: trackBorder, duration: 0.20, animated: shouldAnimate)
            knobLayer.backgroundColor = NSColor.white.cgColor
        }
    }

    private func applyStyle(animated: Bool, spring: Bool) {
        applyGeometry(animated: animated, spring: spring)
        applyTrackColors(animated: animated)
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        addCursorRect(bounds, cursor: .pointingHand)
    }

    override func mouseDown(with event: NSEvent) {
        tracking = true
        isPressed = true
        knobStartOn = isOn
        dragStartX = event.locationInWindow.x
        applyGeometry(animated: true, spring: false)
    }

    override func mouseDragged(with event: NSEvent) {
        guard tracking else { return }
        let dx = event.locationInWindow.x - dragStartX
        let threshold: CGFloat = 8
        if !knobStartOn, dx > threshold {
            setOn(true, animated: true)
        } else if knobStartOn, dx < -threshold {
            setOn(false, animated: true)
        }
    }

    override func mouseUp(with event: NSEvent) {
        defer { tracking = false }
        let dx = event.locationInWindow.x - dragStartX
        isPressed = false
        if abs(dx) < 4 {
            isOn.toggle()
            applyStyle(animated: true, spring: true)
        } else {
            applyGeometry(animated: true, spring: false)
        }
        if isOn != knobStartOn {
            sendAction(action, to: target)
        }
    }
}

// MARK: - 玻璃小按钮（26pt 高 + 7pt 圆角 + 晶透悬停反馈）

@MainActor
final class GlassMiniButton: NSButton {
    private let labelText: String
    private var isHot = false
    private var isPressed = false
    private var trackingArea: NSTrackingArea?

    init(title: String) {
        self.labelText = title
        super.init(frame: .zero)
        isBordered = false
        focusRingType = .none
        bezelStyle = .regularSquare
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.cornerRadius = 7
        layer?.cornerCurve = .continuous
        layer?.borderWidth = 0.5
        layer?.shadowOpacity = 1
        layer?.shadowRadius = 1.5
        layer?.shadowOffset = CGSize(width: 0, height: -0.5)
        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .horizontal)
        applyStyle()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("GlassMiniButton 只走代码创建") }

    override var alignmentRectInsets: NSEdgeInsets { NSEdgeInsetsZero }

    override var intrinsicContentSize: NSSize {
        let w = ceil(attributedTitle.size().width)
        return NSSize(width: max(62, w + 22), height: 26)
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
        applyStyle(animated: true)
    }

    override func mouseExited(with event: NSEvent) {
        isHot = false
        applyStyle(animated: true)
    }

    override func mouseDown(with event: NSEvent) {
        isPressed = true
        applyStyle(animated: true)
        TactilePress.animate(view: self, pressed: true)
        super.mouseDown(with: event)
        isPressed = false
        TactilePress.animate(view: self, pressed: false)
        applyStyle(animated: true)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyStyle(animated: false)
    }

    private func applyStyle(animated: Bool = false) {
        let shouldAnimate = animated && window != nil
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let isDark = effectiveAppearance.isDark
            let bg: NSColor
            if isPressed {
                bg = isDark ? NSColor.white.withAlphaComponent(0.18) : NSColor.black.withAlphaComponent(0.08)
            } else if isHot {
                bg = isDark ? NSColor.white.withAlphaComponent(0.14) : NSColor.white.withAlphaComponent(0.95)
            } else {
                bg = isDark ? NSColor.white.withAlphaComponent(0.08) : NSColor.white.withAlphaComponent(0.78)
            }
            let border = (isDark
                ? NSColor.white.withAlphaComponent(0.14)
                : NSColor.black.withAlphaComponent(0.10)).cgColor
            GlassMotion.animateBackgroundColor(layer, to: bg.cgColor, animated: shouldAnimate)
            GlassMotion.animateBorderColor(layer, to: border, animated: shouldAnimate)
            layer?.shadowColor = NSColor.black.withAlphaComponent(isDark ? 0.2 : 0.05).cgColor
            attributedTitle = NSAttributedString(string: labelText, attributes: [
                .font: NSFont.systemFont(ofSize: 12, weight: .medium),
                .foregroundColor: DesignTokens.label1,
            ])
        }
    }
}

// MARK: - 玻璃图标按钮（禁用态保留轻轮廓，避免首末行偏斜感）

@MainActor
final class GlassIconButton: NSButton {
    private var isHot = false
    private var isPressed = false
    private var trackingArea: NSTrackingArea?
    private let glassLayer = CALayer()
    private let symbolName: String

    init(symbolName: String) {
        self.symbolName = symbolName
        super.init(frame: .zero)
        isBordered = false
        focusRingType = .none
        bezelStyle = .regularSquare
        title = ""
        imagePosition = .imageOnly
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        image = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 10, weight: .semibold))
        glassLayer.cornerRadius = 6.5
        glassLayer.cornerCurve = .continuous
        glassLayer.borderWidth = 0.5
        layer?.insertSublayer(glassLayer, at: 0)
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: 24),
            heightAnchor.constraint(equalToConstant: 24),
        ])
        applyStyle()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("GlassIconButton 只走代码创建") }

    override var alignmentRectInsets: NSEdgeInsets { NSEdgeInsetsZero }

    override var isEnabled: Bool {
        get { super.isEnabled }
        set { super.isEnabled = newValue; applyStyle() }
    }

    override func layout() {
        super.layout()
        glassLayer.frame = bounds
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
        if isEnabled {
            addCursorRect(bounds, cursor: .pointingHand)
        }
    }

    override func mouseEntered(with event: NSEvent) {
        isHot = true
        applyStyle(animated: true)
    }

    override func mouseExited(with event: NSEvent) {
        isHot = false
        applyStyle(animated: true)
    }

    override func mouseDown(with event: NSEvent) {
        guard isEnabled else { return }
        isPressed = true
        applyStyle(animated: true)
        TactilePress.animate(view: self, pressed: true)
        super.mouseDown(with: event)
        isPressed = false
        TactilePress.animate(view: self, pressed: false)
        applyStyle(animated: true)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyStyle(animated: false)
    }

    private func applyStyle(animated: Bool = false) {
        let shouldAnimate = animated && window != nil
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let isDark = effectiveAppearance.isDark
            guard isEnabled else {
                let bg = (isDark
                    ? NSColor.white.withAlphaComponent(0.03)
                    : NSColor.white.withAlphaComponent(0.32)).cgColor
                let border = (isDark
                    ? NSColor.white.withAlphaComponent(0.06)
                    : NSColor.black.withAlphaComponent(0.045)).cgColor
                GlassMotion.animateBackgroundColor(glassLayer, to: bg, animated: shouldAnimate)
                GlassMotion.animateBorderColor(glassLayer, to: border, animated: shouldAnimate)
                contentTintColor = DesignTokens.label3.withAlphaComponent(0.55)
                return
            }
            let bg: NSColor
            if isPressed {
                bg = isDark ? NSColor.white.withAlphaComponent(0.18) : NSColor.black.withAlphaComponent(0.08)
            } else if isHot {
                bg = isDark ? NSColor.white.withAlphaComponent(0.14) : NSColor.white.withAlphaComponent(0.95)
            } else {
                bg = isDark ? NSColor.white.withAlphaComponent(0.08) : NSColor.white.withAlphaComponent(0.76)
            }
            let border = (isDark
                ? NSColor.white.withAlphaComponent(0.14)
                : NSColor.black.withAlphaComponent(0.095)).cgColor
            GlassMotion.animateBackgroundColor(glassLayer, to: bg.cgColor, animated: shouldAnimate)
            GlassMotion.animateBorderColor(glassLayer, to: border, animated: shouldAnimate)
            contentTintColor = DesignTokens.label1
        }
    }
}

// MARK: - 玻璃热键录制器（26pt 高 + 7pt 圆角 + 规范化键帽文案）

@MainActor
final class GlassHotkeyRecorderView: NSButton {
    var allowBare = false
    var allowReturnKey = false
    var onCombo: (String?) -> Void = { _ in }
    var onStart: () -> Void = {}

    private let fixedWidth: CGFloat
    private(set) var isRecording = false
    private var combo: String = ""
    private var trackingArea: NSTrackingArea?
    private var isHot = false
    private var recordingDot: NSView?

    init(width: CGFloat = 136) {
        self.fixedWidth = width
        super.init(frame: .zero)
        isBordered = false
        focusRingType = .none
        wantsLayer = true
        layer?.cornerRadius = 7
        layer?.cornerCurve = .continuous
        layer?.shadowOpacity = 1
        layer?.shadowRadius = 1.5
        layer?.shadowOffset = CGSize(width: 0, height: -0.5)
        translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: width),
            heightAnchor.constraint(equalToConstant: 26),
        ])
        toolTip = "点击录制快捷键"
        installRecordingDot()
        updateDisplay()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("GlassHotkeyRecorderView 只走代码创建") }

    private func installRecordingDot() {
        let dot = NSView()
        dot.wantsLayer = true
        dot.layer?.backgroundColor = DesignTokens.accent.cgColor
        dot.layer?.cornerRadius = 3
        dot.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            dot.widthAnchor.constraint(equalToConstant: 6),
            dot.heightAnchor.constraint(equalToConstant: 6),
        ])
        dot.isHidden = true
        addSubview(dot)
        recordingDot = dot
        NSLayoutConstraint.activate([
            dot.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 9),
            dot.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    private func startRecordingBlinkAnimation() {
        guard !DesignTokens.Motion.reduceMotion,
              let dotLayer = recordingDot?.layer else { return }
        if dotLayer.animation(forKey: "rec.blink") != nil { return }
        let anim = CABasicAnimation(keyPath: "opacity")
        anim.fromValue = 1.0
        anim.toValue = 0.25
        anim.duration = 0.9
        anim.autoreverses = true
        anim.repeatCount = .infinity
        anim.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        dotLayer.add(anim, forKey: "rec.blink")
    }

    private func stopRecordingBlinkAnimation() {
        recordingDot?.layer?.removeAnimation(forKey: "rec.blink")
    }

    func setCombo(_ combo: String) {
        self.combo = combo
        updateDisplay()
    }

    override var acceptsFirstResponder: Bool { true }

    private func beginRecording() {
        guard !isRecording else { return }
        isRecording = true
        onStart()
        updateDisplay()
        startRecordingBlinkAnimation()
        window?.makeFirstResponder(self)
    }

    func endRecordingIfNeeded() {
        guard isRecording else { return }
        isRecording = false
        stopRecordingBlinkAnimation()
        updateDisplay()
        window?.makeFirstResponder(nil)
    }

    private static func formattedCombo(_ combo: String) -> String {
        let raw = HotkeySpec.display(combo)
        return raw == "esc" ? "Esc" : raw
    }

    private func flashConfirmed() {
        guard !isRecording else { return }
        attributedTitle = NSAttributedString(
            string: "✓ " + Self.formattedCombo(combo),
            attributes: [
                .font: NSFont.systemFont(ofSize: 11.5, weight: .medium),
                .foregroundColor: DesignTokens.accent,
            ]
        )
        let pulse = CABasicAnimation(keyPath: "opacity")
        pulse.fromValue = 0.35
        pulse.toValue = 1.0
        pulse.duration = 0.26
        pulse.timingFunction = CAMediaTimingFunction(name: .easeOut)
        layer?.add(pulse, forKey: "confirmPulse")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
            guard let self, !self.isRecording else { return }
            self.updateDisplay()
        }
    }

    private func updateDisplay() {
        let text = isRecording ? "  按下快捷键…" : Self.formattedCombo(combo)
        let idleInk = NSColor(srgbRed: 0.09, green: 0.24, blue: 0.48, alpha: 0.92)
        attributedTitle = NSAttributedString(string: text, attributes: [
            .font: NSFont.systemFont(ofSize: 11.5, weight: .semibold),
            .foregroundColor: isRecording ? DesignTokens.accent : idleInk,
        ])
        if let layer {
            let shouldAnimate = window != nil
            effectiveAppearance.performAsCurrentDrawingAppearance {
                let isDark = effectiveAppearance.isDark
                let bg = (isRecording
                    ? DesignTokens.accentSoft
                    : (isHot
                        ? (isDark ? NSColor.white.withAlphaComponent(0.14) : NSColor.white.withAlphaComponent(0.95))
                        : (isDark ? NSColor.white.withAlphaComponent(0.08) : NSColor.white.withAlphaComponent(0.78)))).cgColor
                let border = (isRecording
                    ? DesignTokens.accentRing
                    : (isHot
                        ? NSColor.black.withAlphaComponent(0.16)
                        : NSColor.black.withAlphaComponent(0.10))).cgColor
                GlassMotion.animateBackgroundColor(layer, to: bg, duration: 0.16, animated: shouldAnimate)
                GlassMotion.animateBorderColor(layer, to: border, duration: 0.16, animated: shouldAnimate)
                GlassMotion.animateBorderWidth(layer, to: isRecording ? 1.5 : 0.5, duration: 0.16, animated: shouldAnimate)
                layer.shadowColor = NSColor.black.withAlphaComponent(isDark ? 0.2 : 0.045).cgColor
            }
        }
        recordingDot?.isHidden = !isRecording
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
        if !isRecording { updateDisplay() }
    }

    override func mouseExited(with event: NSEvent) {
        isHot = false
        if !isRecording { updateDisplay() }
    }

    override func mouseDown(with event: NSEvent) {
        beginRecording()
    }

    override func mouseUp(with event: NSEvent) {
    }

    override func keyDown(with event: NSEvent) {
        Log.event(.app, "recorder.keyDown", [
            "code": "\(event.keyCode)",
            "chars": "\(event.charactersIgnoringModifiers ?? "?")",
            "recording": "\(isRecording)",
        ])
        guard isRecording else { return }
        if event.keyCode == 53 {
            endRecordingIfNeeded()
            return
        }
        var mods: [String] = []
        if event.modifierFlags.contains(.command) { mods.append("cmd") }
        if event.modifierFlags.contains(.shift) { mods.append("shift") }
        if event.modifierFlags.contains(.option) { mods.append("opt") }
        if event.modifierFlags.contains(.control) { mods.append("ctrl") }
        let key = Self.keyName(for: event)
        if mods.isEmpty {
            let isBareFKey = key.hasPrefix("f") && key.count >= 2 && key.dropFirst().allSatisfy(\.isNumber)
            if isBareFKey || (allowReturnKey && key == "return") {
                onCombo(key)
                isRecording = false
                stopRecordingBlinkAnimation()
                updateDisplay()
                window?.makeFirstResponder(nil)
                flashConfirmed()
                return
            }
            if allowBare, key.count == 1, (key.first?.isLetter == true || key.first?.isNumber == true) {
                onCombo(key)
                isRecording = false
                stopRecordingBlinkAnimation()
                updateDisplay()
                window?.makeFirstResponder(nil)
                flashConfirmed()
                return
            }
            onCombo(nil)
            return
        }
        onCombo((mods + [key]).joined(separator: "+"))
        isRecording = false
        stopRecordingBlinkAnimation()
        updateDisplay()
        window?.makeFirstResponder(nil)
        flashConfirmed()
    }

    private static func keyName(for event: NSEvent) -> String {
        if let named = specialKeys[event.keyCode] { return named }
        if let chars = event.charactersIgnoringModifiers?.lowercased(), chars.count == 1 {
            return chars
        }
        return "key\(event.keyCode)"
    }

    private static let specialKeys: [UInt16: String] = [
        36: "return", 76: "return", 48: "tab", 49: "space", 51: "delete", 53: "esc",
        115: "home", 116: "pageup", 117: "forwarddelete", 119: "end", 121: "pagedown",
        122: "f1", 120: "f2", 99: "f3", 118: "f4", 96: "f5", 97: "f6",
        98: "f7", 100: "f8", 101: "f9", 109: "f10", 103: "f11", 111: "f12",
        123: "left", 124: "right", 125: "down", 126: "up",
    ]
}

// MARK: - 实时工具栏迷你预览（随尺寸档位与工具排序同步变化）

@MainActor
final class ToolbarMiniPreviewView: NSView {
    private let pillContainer = NSView()
    private let pillStack = NSStackView()
    private var currentOrder: [Int] = []
    private var currentSize: AppSettings.ToolbarSize = .regular

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        translatesAutoresizingMaskIntoConstraints = false
        layer?.cornerRadius = 8
        layer?.cornerCurve = .continuous
        layer?.backgroundColor = NSColor.black.withAlphaComponent(0.035).cgColor
        layer?.borderWidth = 0.5
        layer?.borderColor = NSColor.black.withAlphaComponent(0.06).cgColor

        pillContainer.wantsLayer = true
        pillContainer.appearance = NSAppearance(named: .darkAqua)
        pillContainer.layer?.backgroundColor = NSColor(srgbRed: 0.14, green: 0.15, blue: 0.17, alpha: 0.88).cgColor
        pillContainer.layer?.cornerCurve = .continuous
        pillContainer.layer?.borderWidth = 0.5
        pillContainer.layer?.borderColor = NSColor.white.withAlphaComponent(0.16).cgColor
        pillContainer.layer?.shadowColor = NSColor.black.withAlphaComponent(0.24).cgColor
        pillContainer.layer?.shadowOpacity = 1
        pillContainer.layer?.shadowRadius = 8
        pillContainer.layer?.shadowOffset = CGSize(width: 0, height: -3)
        pillContainer.translatesAutoresizingMaskIntoConstraints = false
        addSubview(pillContainer)

        pillStack.orientation = .horizontal
        pillStack.alignment = .centerY
        pillStack.translatesAutoresizingMaskIntoConstraints = false
        pillContainer.addSubview(pillStack)

        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 64),
            pillContainer.centerXAnchor.constraint(equalTo: centerXAnchor),
            pillContainer.centerYAnchor.constraint(equalTo: centerYAnchor),
            pillStack.leadingAnchor.constraint(equalTo: pillContainer.leadingAnchor, constant: 10),
            pillStack.trailingAnchor.constraint(equalTo: pillContainer.trailingAnchor, constant: -10),
            pillStack.topAnchor.constraint(equalTo: pillContainer.topAnchor, constant: 6),
            pillStack.bottomAnchor.constraint(equalTo: pillContainer.bottomAnchor, constant: -6),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("ToolbarMiniPreviewView 只走代码创建") }

    func update(order: [Int], size: AppSettings.ToolbarSize) {
        let shouldTransition = window != nil && !currentOrder.isEmpty && (currentOrder != order || currentSize != size) && !DesignTokens.Motion.reduceMotion
        currentOrder = order
        currentSize = size

        if shouldTransition, let layer = pillContainer.layer {
            let fade = CATransition()
            fade.type = .fade
            fade.duration = 0.16
            fade.timingFunction = DesignTokens.Motion.easeOutStrong
            layer.add(fade, forKey: "preview.fade")
        }

        let iconPt: CGFloat
        let gap: CGFloat
        let cornerRadius: CGFloat
        switch size {
        case .compact:
            iconPt = 11; gap = 5; cornerRadius = 9
        case .regular:
            iconPt = 13; gap = 7; cornerRadius = 11
        case .large:
            iconPt = 15; gap = 9; cornerRadius = 13
        }

        pillContainer.layer?.cornerRadius = cornerRadius
        pillStack.spacing = gap
        pillStack.arrangedSubviews.forEach {
            pillStack.removeArrangedSubview($0)
            $0.removeFromSuperview()
        }

        for (idx, raw) in order.enumerated() {
            guard let tool = EditorSession.Tool(rawValue: raw),
                  let kind = Self.iconKind(for: tool) else { continue }
            let iv = NSImageView()
            iv.image = TBIcon.image(kind, pointSize: iconPt)
            iv.contentTintColor = idx == 0 ? .white : NSColor.white.withAlphaComponent(0.76)
            if idx == 0 {
                let wrap = NSView()
                wrap.wantsLayer = true
                wrap.layer?.backgroundColor = DesignTokens.accent.cgColor
                wrap.layer?.cornerRadius = cornerRadius - 4
                wrap.layer?.cornerCurve = .continuous
                wrap.translatesAutoresizingMaskIntoConstraints = false
                iv.translatesAutoresizingMaskIntoConstraints = false
                wrap.addSubview(iv)
                let boxSide = iconPt + 9
                NSLayoutConstraint.activate([
                    wrap.widthAnchor.constraint(equalToConstant: boxSide),
                    wrap.heightAnchor.constraint(equalToConstant: boxSide),
                    iv.centerXAnchor.constraint(equalTo: wrap.centerXAnchor),
                    iv.centerYAnchor.constraint(equalTo: wrap.centerYAnchor),
                ])
                pillStack.addArrangedSubview(wrap)
            } else {
                pillStack.addArrangedSubview(iv)
            }
        }

        func addMiniSeparator() {
            let sep = NSView()
            sep.wantsLayer = true
            sep.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.18).cgColor
            sep.translatesAutoresizingMaskIntoConstraints = false
            sep.widthAnchor.constraint(equalToConstant: 0.5).isActive = true
            sep.heightAnchor.constraint(equalToConstant: iconPt + 2).isActive = true
            pillStack.addArrangedSubview(sep)
        }

        addMiniSeparator()

        for kind in [TBIcon.Kind.scroll, .ocr, .pin, .more] {
            let iv = NSImageView()
            iv.image = TBIcon.image(kind, pointSize: iconPt - 0.5)
            iv.contentTintColor = NSColor.white.withAlphaComponent(0.76)
            pillStack.addArrangedSubview(iv)
        }

        addMiniSeparator()

        let copyPill = NSView()
        copyPill.wantsLayer = true
        copyPill.layer?.backgroundColor = DesignTokens.accent.cgColor
        copyPill.layer?.cornerRadius = cornerRadius - 4
        copyPill.layer?.cornerCurve = .continuous
        copyPill.translatesAutoresizingMaskIntoConstraints = false
        let copyIcon = NSImageView()
        copyIcon.image = TBIcon.image(.copy, pointSize: iconPt - 1)
        copyIcon.contentTintColor = .white
        copyIcon.translatesAutoresizingMaskIntoConstraints = false
        copyPill.addSubview(copyIcon)
        let boxSide = iconPt + 9
        NSLayoutConstraint.activate([
            copyPill.widthAnchor.constraint(equalToConstant: boxSide),
            copyPill.heightAnchor.constraint(equalToConstant: boxSide),
            copyIcon.centerXAnchor.constraint(equalTo: copyPill.centerXAnchor),
            copyIcon.centerYAnchor.constraint(equalTo: copyPill.centerYAnchor),
        ])
        pillStack.addArrangedSubview(copyPill)
    }

    private static func iconKind(for tool: EditorSession.Tool) -> TBIcon.Kind? {
        switch tool {
        case .none: return nil
        case .arrow: return .arrow
        case .rect: return .rect
        case .ellipse: return .ellipse
        case .text: return .text
        case .mosaic: return .mosaic
        case .sequence: return .sequence
        case .highlight: return .highlight
        case .spotlight: return .spotlight
        }
    }
}

// MARK: - 玻璃单行文本输入框（28pt 高 + 7pt 圆角 + 横向单行滚动，避免外层滚动容器滚轮冲突）

@MainActor
final class SettingsGlassTextField: NSView, NSTextFieldDelegate {
    private let textField = FocusTrackingTextField()
    private var isFocused = false
    private var committedViaReturn = false

    var text: String {
        get { textField.stringValue }
        set {
            if textField.stringValue != newValue {
                textField.stringValue = newValue
            }
        }
    }

    var placeholder: String {
        didSet { updatePlaceholder() }
    }

    var onTextChange: ((String) -> Void)?
    var onCommit: ((String) -> Void)?
    /// 为 false 时失焦不触发 `onCommit`（仅回车提交），避免“回车/点击添加按钮”双触发
    var commitOnEndEditing: Bool = true

    init(width: CGFloat? = nil, placeholder: String = "") {
        self.placeholder = placeholder
        super.init(frame: .zero)
        wantsLayer = true
        translatesAutoresizingMaskIntoConstraints = false
        layer?.cornerRadius = DesignTokens.Radius.md
        layer?.cornerCurve = .continuous
        layer?.borderWidth = 0.5

        textField.isBordered = false
        textField.drawsBackground = false
        textField.focusRingType = .none
        textField.font = .systemFont(ofSize: 12, weight: .regular)
        textField.usesSingleLineMode = true
        textField.maximumNumberOfLines = 1
        textField.lineBreakMode = .byClipping
        if let cell = textField.cell as? NSTextFieldCell {
            cell.isScrollable = true
            cell.wraps = false
            cell.usesSingleLineMode = true
        }
        textField.setContentHuggingPriority(.defaultLow, for: .horizontal)
        textField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        textField.delegate = self
        textField.translatesAutoresizingMaskIntoConstraints = false
        textField.onFocusGain = { [weak self] in
            self?.setFocused(true)
        }
        addSubview(textField)

        var constraints: [NSLayoutConstraint] = [
            heightAnchor.constraint(equalToConstant: DesignTokens.Control.h),
            textField.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            textField.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            textField.centerYAnchor.constraint(equalTo: centerYAnchor),
        ]
        if let width {
            constraints.append(widthAnchor.constraint(equalToConstant: width))
        }
        NSLayoutConstraint.activate(constraints)

        applyStyle()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("SettingsGlassTextField 只走代码创建") }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(textField)
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        addCursorRect(bounds, cursor: .iBeam)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyStyle()
    }

    func controlTextDidChange(_ obj: Notification) {
        onTextChange?(textField.stringValue)
    }

    func controlTextDidEndEditing(_ obj: Notification) {
        setFocused(false)
        if committedViaReturn {
            committedViaReturn = false
            return
        }
        guard commitOnEndEditing else { return }
        onCommit?(textField.stringValue)
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        if commandSelector == #selector(NSResponder.insertNewline(_:)) {
            committedViaReturn = true
            setFocused(false)
            onCommit?(textField.stringValue)
            window?.makeFirstResponder(nil)
            committedViaReturn = false
            return true
        }
        if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
            setFocused(false)
            window?.makeFirstResponder(nil)
            return true
        }
        return false
    }

    private func setFocused(_ focused: Bool) {
        guard isFocused != focused else { return }
        isFocused = focused
        applyStyle(animated: true)
    }

    private func updatePlaceholder() {
        textField.placeholderAttributedString = NSAttributedString(
            string: placeholder,
            attributes: [
                .font: NSFont.systemFont(ofSize: 12, weight: .regular),
                .foregroundColor: DesignTokens.label3,
            ]
        )
    }

    private func applyStyle(animated: Bool = false) {
        let shouldAnimate = animated && window != nil
        effectiveAppearance.performAsCurrentDrawingAppearance {
            GlassMotion.animateBackgroundColor(layer, to: DesignTokens.fillCard.cgColor, animated: shouldAnimate)
            GlassMotion.animateBorderColor(layer, to: (isFocused ? DesignTokens.accent : DesignTokens.stroke).cgColor, duration: 0.16, animated: shouldAnimate)
            GlassMotion.animateBorderWidth(layer, to: isFocused ? 1.0 : 0.5, duration: 0.16, animated: shouldAnimate)
            textField.textColor = DesignTokens.label1
            updatePlaceholder()
        }
    }
}

@MainActor
private final class FocusTrackingTextField: NSTextField {
    var onFocusGain: (() -> Void)?

    override func becomeFirstResponder() -> Bool {
        let accepted = super.becomeFirstResponder()
        if accepted {
            onFocusGain?()
        }
        return accepted
    }
}

// MARK: - 玻璃开关标签胶囊（26pt 高 + 胶囊圆角 + 选中态高亮 + 左右严格对称留白）

@MainActor
final class GlassFilterChip: NSButton {
    private static let chipHeight: CGFloat = 26
    private static let horizontalPadding: CGFloat = 11
    private static let checkIconSize: CGFloat = 10
    /// `NSTextField` 自带左右各 ~2pt 文本内边距：布局间距 3pt 对应视觉间距 5pt，右侧留白 9pt 对应视觉留白 11pt
    private static let iconToTextFieldGap: CGFloat = 3
    private static let rightEdgeInset: CGFloat = 9

    private let labelText: String
    private let fixedWidth: CGFloat
    private let checkIcon = NSImageView()
    private let titleLabel = NSTextField(labelWithString: "")
    private var isHot = false
    private var isPressed = false
    private var trackingArea: NSTrackingArea?

    var isSelected: Bool {
        didSet {
            if oldValue != isSelected {
                applyStyle(animated: true)
                needsLayout = true
            }
        }
    }

    var onToggle: ((Bool) -> Void)?

    init(title: String, isSelected: Bool = false) {
        self.labelText = title
        self.isSelected = isSelected
        titleLabel.stringValue = title
        titleLabel.font = .systemFont(ofSize: 11.5, weight: .semibold)
        titleLabel.lineBreakMode = .byClipping
        titleLabel.maximumNumberOfLines = 1
        titleLabel.alignment = .center
        let measuredFieldW = ceil(titleLabel.fittingSize.width)
        self.fixedWidth = ceil(
            Self.horizontalPadding
                + Self.checkIconSize
                + Self.iconToTextFieldGap
                + measuredFieldW
                + Self.rightEdgeInset
        )
        super.init(frame: .zero)
        isBordered = false
        focusRingType = .none
        bezelStyle = .regularSquare
        self.title = ""
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.cornerRadius = Self.chipHeight / 2
        layer?.cornerCurve = .continuous
        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .horizontal)

        checkIcon.image = NSImage(systemSymbolName: "checkmark", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 9.5, weight: .bold))
        checkIcon.imageScaling = .scaleProportionallyDown
        checkIcon.imageAlignment = .alignCenter
        addSubview(checkIcon)
        addSubview(titleLabel)

        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: fixedWidth),
            heightAnchor.constraint(equalToConstant: Self.chipHeight),
        ])

        target = self
        action = #selector(chipTapped)
        setAccessibilityTitle(title)
        applyStyle()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("GlassFilterChip 只走代码创建") }

    override var alignmentRectInsets: NSEdgeInsets { NSEdgeInsetsZero }

    override var intrinsicContentSize: NSSize {
        NSSize(width: fixedWidth, height: Self.chipHeight)
    }

    override func layout() {
        super.layout()
        let titleSize = titleLabel.fittingSize
        let titleW = ceil(titleSize.width)
        let titleH = ceil(titleSize.height)
        let titleY = floor((bounds.height - titleH) / 2)

        if isSelected {
            // 视觉总宽：图标 10pt + 间距 5pt + 文字真实宽 (titleW - 4pt)
            let visualContentW = Self.checkIconSize + (Self.iconToTextFieldGap + 2) + max(0, titleW - 4)
            let startX = round((bounds.width - visualContentW) / 2)
            let iconY = floor((bounds.height - Self.checkIconSize) / 2)
            checkIcon.frame = NSRect(
                x: startX,
                y: iconY,
                width: Self.checkIconSize,
                height: Self.checkIconSize
            )
            titleLabel.frame = NSRect(
                x: startX + Self.checkIconSize + Self.iconToTextFieldGap,
                y: titleY,
                width: titleW,
                height: titleH
            )
        } else {
            checkIcon.frame = .zero
            titleLabel.frame = NSRect(
                x: round((bounds.width - titleW) / 2),
                y: titleY,
                width: titleW,
                height: titleH
            )
        }
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let local = convert(point, from: superview)
        return bounds.contains(local) ? self : nil
    }

    @objc private func chipTapped() {
        isSelected.toggle()
        onToggle?(isSelected)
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
        applyStyle(animated: true)
    }

    override func mouseExited(with event: NSEvent) {
        isHot = false
        applyStyle(animated: true)
    }

    override func mouseDown(with event: NSEvent) {
        isPressed = true
        applyStyle(animated: true)
        TactilePress.animate(view: self, pressed: true)
        super.mouseDown(with: event)
        isPressed = false
        TactilePress.animate(view: self, pressed: false)
        applyStyle(animated: true)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyStyle(animated: false)
    }

    private func applyStyle(animated: Bool = false) {
        let shouldAnimate = animated && window != nil
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let isDark = effectiveAppearance.isDark
            checkIcon.isHidden = !isSelected
            checkIcon.contentTintColor = DesignTokens.accent

            if isSelected {
                let bg = isPressed
                    ? DesignTokens.accent.withAlphaComponent(isDark ? 0.24 : 0.20).cgColor
                    : DesignTokens.accentSoft.cgColor
                GlassMotion.animateBackgroundColor(layer, to: bg, duration: 0.16, animated: shouldAnimate)
                GlassMotion.animateBorderColor(layer, to: DesignTokens.accent.cgColor, duration: 0.16, animated: shouldAnimate)
                GlassMotion.animateBorderWidth(layer, to: 0.75, duration: 0.16, animated: shouldAnimate)
                titleLabel.textColor = DesignTokens.accent
                titleLabel.font = .systemFont(ofSize: 11.5, weight: .semibold)
            } else {
                let bg: NSColor = isPressed ? DesignTokens.fillPress : (isHot ? DesignTokens.fillHover : DesignTokens.fillCard)
                GlassMotion.animateBackgroundColor(layer, to: bg.cgColor, duration: 0.14, animated: shouldAnimate)
                GlassMotion.animateBorderColor(layer, to: DesignTokens.stroke.cgColor, duration: 0.14, animated: shouldAnimate)
                GlassMotion.animateBorderWidth(layer, to: 0.5, duration: 0.14, animated: shouldAnimate)
                titleLabel.textColor = DesignTokens.label2
                titleLabel.font = .systemFont(ofSize: 11.5, weight: .regular)
            }
        }
    }
}

// MARK: - 玻璃词条标签输入框（多行流式换行 + 批量粘贴拆分 + 去重脉冲提示 + 退格删末项）

@MainActor
final class GlassTokenChipField: NSView, NSTextFieldDelegate {
    enum ChipTone {
        case neutral
        case accent
    }

    private static let horizontalPadding: CGFloat = 8
    private static let verticalPadding: CGFloat = 6
    private static let itemSpacing: CGFloat = 6
    private static let rowSpacing: CGFloat = 6
    private static let chipHeight: CGFloat = 22
    private static let minInputWidth: CGFloat = 110

    private let fixedWidth: CGFloat
    private let chipTone: ChipTone
    private let normalizer: ((String) -> String)?
    private let displayFormatter: ((String) -> String)?
    private let placeholderText: String

    private let inputField = TokenInputTextField()
    private let pasteEditor = TokenPasteFieldEditor()
    private var chipViews: [TokenChipView] = []
    private var heightConstraint: NSLayoutConstraint!
    private var isFocused = false

    private(set) var tokens: [String] = []
    var onChange: (([String]) -> Void)?

    override var isFlipped: Bool { true }

    init(
        width: CGFloat,
        placeholder: String = "",
        chipTone: ChipTone = .neutral,
        normalizer: ((String) -> String)? = nil,
        displayFormatter: ((String) -> String)? = nil
    ) {
        self.fixedWidth = width
        self.placeholderText = placeholder
        self.chipTone = chipTone
        self.normalizer = normalizer
        self.displayFormatter = displayFormatter
        super.init(frame: .zero)

        wantsLayer = true
        translatesAutoresizingMaskIntoConstraints = false
        layer?.cornerRadius = DesignTokens.Radius.md
        layer?.cornerCurve = .continuous
        layer?.borderWidth = 0.5

        pasteEditor.isFieldEditor = true
        pasteEditor.isEditable = true
        pasteEditor.isSelectable = true
        pasteEditor.isRichText = false
        pasteEditor.drawsBackground = false
        pasteEditor.allowsUndo = true
        pasteEditor.isHorizontallyResizable = true
        pasteEditor.isVerticallyResizable = false
        pasteEditor.textContainer?.widthTracksTextView = false
        pasteEditor.textContainer?.containerSize = NSSize(
            width: CGFloat.greatestFiniteMagnitude,
            height: CGFloat.greatestFiniteMagnitude
        )
        pasteEditor.onPasteMultiToken = { [weak self] pasted in
            self?.ingestRawText(pasted, notify: true)
            self?.clearInputText()
        }

        let cell = TokenFieldCell(customEditor: pasteEditor)
        cell.isBordered = false
        cell.drawsBackground = false
        cell.isEditable = true
        cell.isSelectable = true
        cell.isScrollable = true
        cell.wraps = false
        cell.usesSingleLineMode = true
        cell.focusRingType = .none
        inputField.cell = cell

        inputField.font = .systemFont(ofSize: 12, weight: .regular)
        inputField.isBordered = false
        inputField.drawsBackground = false
        inputField.focusRingType = .none
        inputField.usesSingleLineMode = true
        inputField.maximumNumberOfLines = 1
        inputField.lineBreakMode = .byClipping
        inputField.delegate = self
        inputField.onFocusGain = { [weak self] in
            self?.setFocused(true)
        }
        addSubview(inputField)

        heightConstraint = heightAnchor.constraint(equalToConstant: Self.chipHeight + Self.verticalPadding * 2)
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: width),
            heightConstraint,
        ])

        applyStyle()
        needsLayout = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("GlassTokenChipField 只走代码创建") }

    override var intrinsicContentSize: NSSize {
        NSSize(width: fixedWidth, height: heightConstraint?.constant ?? (Self.chipHeight + Self.verticalPadding * 2))
    }

    /// 外部同步词条（不触发 `onChange`）
    func setTokens(_ newTokens: [String]) {
        let normalized = deduplicate(newTokens)
        guard normalized != tokens else {
            updatePlaceholder()
            return
        }
        tokens = normalized
        rebuildChipViews()
        updatePlaceholder()
        relayoutItems()
    }

    /// 添加单个词条（经规范化与大小写不敏感去重，重复时脉冲高亮已有胶囊）
    @discardableResult
    func addToken(_ raw: String) -> Bool {
        ingestRawText(raw, notify: true)
    }

    /// 提交当前输入框中尚未回车的残余文本
    func commitPendingInput() {
        let editorText = (window?.fieldEditor(false, for: inputField) as? NSTextView)?.string
        if let tv = window?.fieldEditor(false, for: inputField) as? NSTextView, tv.hasMarkedText() {
            return
        }
        let raw = editorText ?? inputField.stringValue
        guard !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        ingestRawText(raw, notify: true)
        clearInputText()
    }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        for chip in chipViews where chip.frame.contains(point) {
            return
        }
        window?.makeFirstResponder(inputField)
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        addCursorRect(bounds, cursor: .iBeam)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyStyle()
        for chip in chipViews {
            chip.refreshAppearance()
        }
    }

    override func layout() {
        super.layout()
        relayoutItems()
    }

    // MARK: - NSTextFieldDelegate

    func controlTextDidChange(_ obj: Notification) {
        let textView = obj.userInfo?["NSFieldEditor"] as? NSTextView
        if textView?.hasMarkedText() == true { return }
        let value = textView?.string ?? inputField.stringValue
        let delimiters = CharacterSet(charactersIn: ",，\n\r")
        guard value.rangeOfCharacter(from: delimiters) != nil else { return }

        // 若末尾包含分隔符则全量提交；若中间含分隔符（如拖动/粘贴），保留最后一段未结束文本
        let endsWithDelimiter = value.unicodeScalars.last.map { delimiters.contains($0) } ?? false
        if endsWithDelimiter {
            ingestRawText(value, notify: true)
            clearInputText()
        } else {
            let parts = value.components(separatedBy: delimiters)
            guard parts.count >= 2 else { return }
            let completed = parts.dropLast().joined(separator: ",")
            let remainder = parts.last ?? ""
            ingestRawText(completed, notify: true)
            setInputText(remainder)
        }
    }

    func controlTextDidEndEditing(_ obj: Notification) {
        setFocused(false)
        let textView = obj.userInfo?["NSFieldEditor"] as? NSTextView
        if textView?.hasMarkedText() == true { return }
        let value = textView?.string ?? inputField.stringValue
        if !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            ingestRawText(value, notify: true)
            clearInputText()
        }
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        if commandSelector == #selector(NSResponder.insertNewline(_:)) {
            if textView.hasMarkedText() { return false }
            let value = textView.string
            if !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                ingestRawText(value, notify: true)
                clearInputText()
            } else {
                window?.makeFirstResponder(nil)
            }
            return true
        }
        if commandSelector == #selector(NSResponder.deleteBackward(_:)) {
            if textView.string.isEmpty, !textView.hasMarkedText(), !tokens.isEmpty {
                removeToken(at: tokens.count - 1)
                return true
            }
            return false
        }
        if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
            setFocused(false)
            window?.makeFirstResponder(nil)
            return true
        }
        return false
    }

    // MARK: - 内部词条操作与流式布局

    @discardableResult
    private func ingestRawText(_ raw: String, notify: Bool) -> Bool {
        let separators = CharacterSet(charactersIn: ",，\n\r")
        let pieces = raw.components(separatedBy: separators)
        var addedAny = false
        var duplicateIndex: Int?

        for piece in pieces {
            let trimmed = piece.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let candidate = (normalizer?(trimmed) ?? trimmed).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !candidate.isEmpty else { continue }

            let lower = candidate.lowercased()
            if let existingIdx = tokens.firstIndex(where: { $0.lowercased() == lower }) {
                duplicateIndex = existingIdx
                continue
            }
            tokens.append(candidate)
            addedAny = true
        }

        if addedAny {
            rebuildChipViews()
            updatePlaceholder()
            relayoutItems()
            if notify {
                onChange?(tokens)
            }
        }
        if let duplicateIndex, chipViews.indices.contains(duplicateIndex) {
            chipViews[duplicateIndex].pulseDuplicateHighlight()
        }
        return addedAny
    }

    private func removeToken(at index: Int) {
        guard tokens.indices.contains(index) else { return }
        tokens.remove(at: index)
        rebuildChipViews()
        updatePlaceholder()
        relayoutItems()
        onChange?(tokens)
    }

    private func deduplicate(_ rawItems: [String]) -> [String] {
        var result: [String] = []
        var seen = Set<String>()
        for item in rawItems {
            let trimmed = item.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let normalized = (normalizer?(trimmed) ?? trimmed).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !normalized.isEmpty, seen.insert(normalized.lowercased()).inserted else { continue }
            result.append(normalized)
        }
        return result
    }

    private func rebuildChipViews() {
        for view in chipViews {
            view.removeFromSuperview()
        }
        chipViews.removeAll(keepingCapacity: true)

        for (index, token) in tokens.enumerated() {
            let label = displayFormatter?(token) ?? token
            let chip = TokenChipView(
                text: label,
                tone: chipTone,
                maxWidth: max(80, fixedWidth - Self.horizontalPadding * 2),
                height: Self.chipHeight
            )
            chip.toolTip = token
            chip.onRemove = { [weak self] in
                self?.removeToken(at: index)
            }
            addSubview(chip)
            chipViews.append(chip)
        }
    }

    private func relayoutItems() {
        let usableWidth = max(120, fixedWidth - Self.horizontalPadding * 2)
        var x = Self.horizontalPadding
        var y = Self.verticalPadding

        for chip in chipViews {
            let size = chip.fittingSize
            let w = min(usableWidth, ceil(size.width))
            if x > Self.horizontalPadding && x + w > Self.horizontalPadding + usableWidth {
                x = Self.horizontalPadding
                y += Self.chipHeight + Self.rowSpacing
            }
            chip.frame = NSRect(x: x, y: y, width: w, height: Self.chipHeight)
            x += w + Self.itemSpacing
        }

        let remainingWidth = (Self.horizontalPadding + usableWidth) - x
        if x > Self.horizontalPadding && remainingWidth < Self.minInputWidth {
            x = Self.horizontalPadding
            y += Self.chipHeight + Self.rowSpacing
        }
        let inputWidth = max(Self.minInputWidth, (Self.horizontalPadding + usableWidth) - x)
        let inputHeight: CGFloat = 18
        let inputY = y + floor((Self.chipHeight - inputHeight) / 2)
        inputField.frame = NSRect(x: x, y: inputY, width: inputWidth, height: inputHeight)

        let totalHeight = ceil(y + Self.chipHeight + Self.verticalPadding)
        if abs(heightConstraint.constant - totalHeight) > 0.5 {
            heightConstraint.constant = totalHeight
            invalidateIntrinsicContentSize()
        }
    }

    private func clearInputText() {
        setInputText("")
    }

    private func setInputText(_ text: String) {
        inputField.stringValue = text
        if let tv = window?.fieldEditor(false, for: inputField) as? NSTextView, tv.string != text {
            tv.string = text
            let end = (text as NSString).length
            tv.setSelectedRange(NSRange(location: end, length: 0))
        }
    }

    private func setFocused(_ focused: Bool) {
        guard isFocused != focused else { return }
        isFocused = focused
        applyStyle(animated: true)
    }

    private func updatePlaceholder() {
        let shown = tokens.isEmpty ? placeholderText : "继续添加…"
        inputField.placeholderAttributedString = NSAttributedString(
            string: shown,
            attributes: [
                .font: NSFont.systemFont(ofSize: 12, weight: .regular),
                .foregroundColor: DesignTokens.label3,
            ]
        )
    }

    private func applyStyle(animated: Bool = false) {
        let shouldAnimate = animated && window != nil
        effectiveAppearance.performAsCurrentDrawingAppearance {
            GlassMotion.animateBackgroundColor(layer, to: DesignTokens.fillCard.cgColor, animated: shouldAnimate)
            GlassMotion.animateBorderColor(
                layer,
                to: (isFocused ? DesignTokens.accent : DesignTokens.stroke).cgColor,
                duration: 0.16,
                animated: shouldAnimate
            )
            GlassMotion.animateBorderWidth(layer, to: isFocused ? 1.0 : 0.5, duration: 0.16, animated: shouldAnimate)
            inputField.textColor = DesignTokens.label1
            pasteEditor.insertionPointColor = DesignTokens.label1
            pasteEditor.textColor = DesignTokens.label1
            updatePlaceholder()
        }
    }
}

@MainActor
private final class TokenInputTextField: NSTextField {
    var onFocusGain: (() -> Void)?

    override func becomeFirstResponder() -> Bool {
        let accepted = super.becomeFirstResponder()
        if accepted {
            onFocusGain?()
        }
        return accepted
    }
}

@MainActor
private final class TokenFieldCell: NSTextFieldCell {
    private let customEditor: NSTextView

    init(customEditor: NSTextView) {
        self.customEditor = customEditor
        super.init(textCell: "")
    }

    @available(*, unavailable)
    required init(coder: NSCoder) { fatalError("TokenFieldCell 只走代码创建") }

    override func fieldEditor(for controlView: NSView) -> NSTextView? {
        customEditor
    }
}

@MainActor
private final class TokenPasteFieldEditor: NSTextView {
    var onPasteMultiToken: ((String) -> Void)?

    override func paste(_ sender: Any?) {
        if let pasted = NSPasteboard.general.string(forType: .string) {
            let delimiters = CharacterSet(charactersIn: ",，\n\r")
            if pasted.rangeOfCharacter(from: delimiters) != nil {
                let merged = (string as NSString).replacingCharacters(in: selectedRange(), with: pasted)
                onPasteMultiToken?(merged)
                return
            }
        }
        super.paste(sender)
    }
}

@MainActor
private final class TokenChipView: NSView {
    private let tone: GlassTokenChipField.ChipTone
    private let label = NSTextField(labelWithString: "")
    private let removeButton = NSButton()
    private let chipHeight: CGFloat
    private let measuredWidth: CGFloat

    var onRemove: (() -> Void)?

    init(text: String, tone: GlassTokenChipField.ChipTone, maxWidth: CGFloat, height: CGFloat) {
        self.tone = tone
        self.chipHeight = height

        label.stringValue = text
        label.font = .systemFont(ofSize: 11.5, weight: .medium)
        label.lineBreakMode = .byTruncatingMiddle
        label.maximumNumberOfLines = 1
        label.translatesAutoresizingMaskIntoConstraints = false

        let rawLabelW = ceil(label.fittingSize.width)
        let chromeW: CGFloat = 8 + 4 + 14 + 5 // 左内距 + 间距 + 关闭钮 + 右内距
        self.measuredWidth = min(maxWidth, max(40, rawLabelW + chromeW))

        super.init(frame: NSRect(x: 0, y: 0, width: measuredWidth, height: height))
        wantsLayer = true
        layer?.cornerRadius = height / 2
        layer?.cornerCurve = .continuous
        layer?.borderWidth = 0.5

        removeButton.isBordered = false
        removeButton.focusRingType = .none
        removeButton.bezelStyle = .regularSquare
        removeButton.image = NSImage(systemSymbolName: "xmark", accessibilityDescription: "移除")?
            .withSymbolConfiguration(.init(pointSize: 8.5, weight: .bold))
        removeButton.imageScaling = .scaleProportionallyDown
        removeButton.imagePosition = .imageOnly
        removeButton.target = self
        removeButton.action = #selector(removeTapped)
        removeButton.translatesAutoresizingMaskIntoConstraints = false

        addSubview(label)
        addSubview(removeButton)

        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
            label.trailingAnchor.constraint(lessThanOrEqualTo: removeButton.leadingAnchor, constant: -3),

            removeButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -5),
            removeButton.centerYAnchor.constraint(equalTo: centerYAnchor),
            removeButton.widthAnchor.constraint(equalToConstant: 14),
            removeButton.heightAnchor.constraint(equalToConstant: 14),
        ])

        refreshAppearance()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("TokenChipView 只走代码创建") }

    override var fittingSize: NSSize {
        NSSize(width: measuredWidth, height: chipHeight)
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        addCursorRect(removeButton.frame.insetBy(dx: -2, dy: -2), cursor: .pointingHand)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshAppearance()
    }

    @objc private func removeTapped() {
        onRemove?()
    }

    func refreshAppearance() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            switch tone {
            case .neutral:
                layer?.backgroundColor = DesignTokens.fillKbd.cgColor
                layer?.borderColor = DesignTokens.stroke.cgColor
                label.textColor = DesignTokens.label1
                removeButton.contentTintColor = DesignTokens.label3
            case .accent:
                layer?.backgroundColor = DesignTokens.accentSoft.cgColor
                layer?.borderColor = DesignTokens.accent.withAlphaComponent(0.35).cgColor
                label.textColor = DesignTokens.accent
                removeButton.contentTintColor = DesignTokens.accent.withAlphaComponent(0.8)
            }
        }
    }

    /// 重复添加时的轻快脉冲反馈（0.25s，无定时器）
    func pulseDuplicateHighlight() {
        guard let layer, !DesignTokens.Motion.reduceMotion else { return }
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let baseBorder = (tone == .accent ? DesignTokens.accent.withAlphaComponent(0.35) : DesignTokens.stroke).cgColor
            let baseBg = (tone == .accent ? DesignTokens.accentSoft : DesignTokens.fillKbd).cgColor
            let peakBg = DesignTokens.accentSoft.cgColor
            let peakBorder = DesignTokens.accent.cgColor

            let borderAnim = CAKeyframeAnimation(keyPath: "borderColor")
            borderAnim.values = [baseBorder, peakBorder, baseBorder]
            borderAnim.keyTimes = [0, 0.35, 1]
            borderAnim.duration = 0.25
            layer.add(borderAnim, forKey: "token.dup.border")

            let bgAnim = CAKeyframeAnimation(keyPath: "backgroundColor")
            bgAnim.values = [baseBg, peakBg, baseBg]
            bgAnim.keyTimes = [0, 0.35, 1]
            bgAnim.duration = 0.25
            layer.add(bgAnim, forKey: "token.dup.bg")

            let widthAnim = CAKeyframeAnimation(keyPath: "borderWidth")
            widthAnim.values = [0.5, 1.25, 0.5]
            widthAnim.keyTimes = [0, 0.35, 1]
            widthAnim.duration = 0.25
            layer.add(widthAnim, forKey: "token.dup.width")
        }
    }
}

// MARK: - 脱敏常用词条一键添加栏（自动隐藏已添加项，全部添加后整栏隐藏）

@MainActor
final class RedactionSuggestionChipsBar: NSView {
    private let prefixTitle: String
    private let suggestions: [String]
    private let maxWidth: CGFloat
    private let displayFormatter: ((String) -> String)?

    private let prefixLabel = NSTextField(labelWithString: "")
    private var pillButtons: [SuggestionPillButton] = []
    private var heightConstraint: NSLayoutConstraint!

    var onPick: ((String) -> Void)?

    override var isFlipped: Bool { true }

    init(
        label: String = "常用一键添加：",
        suggestions: [String],
        width: CGFloat,
        displayFormatter: ((String) -> String)? = nil
    ) {
        self.prefixTitle = label
        self.suggestions = suggestions
        self.maxWidth = width
        self.displayFormatter = displayFormatter
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false

        prefixLabel.stringValue = label
        prefixLabel.font = DesignTokens.Font.note
        prefixLabel.textColor = DesignTokens.label3
        prefixLabel.setContentHuggingPriority(.required, for: .horizontal)
        prefixLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        addSubview(prefixLabel)

        heightConstraint = heightAnchor.constraint(equalToConstant: 22)
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: width),
            heightConstraint,
        ])

        update(currentTokens: [])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("RedactionSuggestionChipsBar 只走代码创建") }

    override var intrinsicContentSize: NSSize {
        NSSize(width: maxWidth, height: isHidden ? 0 : heightConstraint.constant)
    }

    override func layout() {
        super.layout()
        relayoutPills()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        prefixLabel.textColor = DesignTokens.label3
        for btn in pillButtons {
            btn.refreshAppearance()
        }
    }

    func update(currentTokens: [String]) {
        let existing = Set(currentTokens.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() })
        let remaining = suggestions.filter { !existing.contains($0.lowercased()) }

        for btn in pillButtons {
            btn.removeFromSuperview()
        }
        pillButtons.removeAll(keepingCapacity: true)

        guard !remaining.isEmpty else {
            isHidden = true
            invalidateIntrinsicContentSize()
            return
        }

        isHidden = false
        for raw in remaining {
            let formatted = displayFormatter?(raw) ?? raw
            let btn = SuggestionPillButton(title: "+ \(formatted)")
            btn.onTap = { [weak self] in
                self?.onPick?(raw)
            }
            addSubview(btn)
            pillButtons.append(btn)
        }
        relayoutPills()
    }

    private func relayoutPills() {
        guard !isHidden, !pillButtons.isEmpty else { return }
        let pillHeight: CGFloat = 20
        let hSpacing: CGFloat = 6
        let vSpacing: CGFloat = 5

        let labelSize = prefixLabel.fittingSize
        let labelW = ceil(labelSize.width)
        let labelH = ceil(labelSize.height)
        prefixLabel.frame = NSRect(
            x: 0,
            y: floor((pillHeight - labelH) / 2),
            width: labelW,
            height: labelH
        )

        var x = labelW + 2
        var y: CGFloat = 0
        for btn in pillButtons {
            let w = ceil(btn.intrinsicContentSize.width)
            if x > 0 && x + w > maxWidth {
                x = 0
                y += pillHeight + vSpacing
            }
            btn.frame = NSRect(x: x, y: y, width: w, height: pillHeight)
            x += w + hSpacing
        }

        let totalHeight = ceil(y + pillHeight)
        if abs(heightConstraint.constant - totalHeight) > 0.5 {
            heightConstraint.constant = totalHeight
            invalidateIntrinsicContentSize()
        }
    }
}

@MainActor
private final class SuggestionPillButton: NSButton {
    private let labelText: String
    private var isHot = false
    private var trackingArea: NSTrackingArea?

    var onTap: (() -> Void)?

    init(title: String) {
        self.labelText = title
        super.init(frame: .zero)
        isBordered = false
        focusRingType = .none
        bezelStyle = .regularSquare
        self.title = ""
        wantsLayer = true
        layer?.cornerRadius = 10
        layer?.cornerCurve = .continuous
        layer?.borderWidth = 0.5
        target = self
        action = #selector(handleTap)
        refreshAppearance()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("SuggestionPillButton 只走代码创建") }

    override var intrinsicContentSize: NSSize {
        let w = ceil(attributedTitle.size().width)
        return NSSize(width: max(36, w + 14), height: 20)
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
        refreshAppearance(animated: true)
    }

    override func mouseExited(with event: NSEvent) {
        isHot = false
        refreshAppearance(animated: true)
    }

    override func mouseDown(with event: NSEvent) {
        TactilePress.animate(view: self, pressed: true)
        super.mouseDown(with: event)
        TactilePress.animate(view: self, pressed: false)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshAppearance(animated: false)
    }

    @objc private func handleTap() {
        onTap?()
    }

    func refreshAppearance(animated: Bool = false) {
        let shouldAnimate = animated && window != nil
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let bg = isHot ? DesignTokens.accentSoft : DesignTokens.fillCard
            let border = isHot ? DesignTokens.accent.withAlphaComponent(0.45) : DesignTokens.stroke
            let fg = isHot ? DesignTokens.accent : DesignTokens.label2
            GlassMotion.animateBackgroundColor(layer, to: bg.cgColor, duration: 0.14, animated: shouldAnimate)
            GlassMotion.animateBorderColor(layer, to: border.cgColor, duration: 0.14, animated: shouldAnimate)
            attributedTitle = NSAttributedString(string: labelText, attributes: [
                .font: NSFont.systemFont(ofSize: 10.5, weight: .medium),
                .foregroundColor: fg,
            ])
        }
    }
}

// MARK: - 脱敏规则即时测试沙盒（仅展开时构建挂载，零闲置开销）

@MainActor
final class RedactionTestSandboxView: NSView {
    private let sampleField: SettingsGlassTextField
    private let previewCard = NSView()
    private let previewLabel = NSTextField(wrappingLabelWithString: "")
    private let summaryLabel = NSTextField(wrappingLabelWithString: "")
    private var currentConfig: RedactionRuleConfig = .default

    init(width: CGFloat) {
        sampleField = SettingsGlassTextField(
            width: width,
            placeholder: "粘贴一行日志或 URL 试试，如 order_id=AB123456 email=a@example.com"
        )
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false

        previewCard.wantsLayer = true
        previewCard.translatesAutoresizingMaskIntoConstraints = false
        previewCard.layer?.cornerRadius = DesignTokens.Radius.md
        previewCard.layer?.cornerCurve = .continuous
        previewCard.layer?.borderWidth = 0.5

        previewLabel.isSelectable = true
        previewLabel.isEditable = false
        previewLabel.drawsBackground = false
        previewLabel.isBordered = false
        previewLabel.lineBreakMode = .byCharWrapping
        previewLabel.translatesAutoresizingMaskIntoConstraints = false
        previewCard.addSubview(previewLabel)

        summaryLabel.font = DesignTokens.Font.note
        summaryLabel.isSelectable = false
        summaryLabel.translatesAutoresizingMaskIntoConstraints = false

        let stack = NSStackView(views: [sampleField, previewCard, summaryLabel])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)

        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: width),
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),

            previewCard.widthAnchor.constraint(equalToConstant: width),
            previewLabel.topAnchor.constraint(equalTo: previewCard.topAnchor, constant: 8),
            previewLabel.bottomAnchor.constraint(equalTo: previewCard.bottomAnchor, constant: -8),
            previewLabel.leadingAnchor.constraint(equalTo: previewCard.leadingAnchor, constant: 10),
            previewLabel.trailingAnchor.constraint(equalTo: previewCard.trailingAnchor, constant: -10),
            summaryLabel.widthAnchor.constraint(equalToConstant: width),
        ])

        sampleField.onTextChange = { [weak self] _ in
            self?.render()
        }
        sampleField.onCommit = { [weak self] _ in
            self?.render()
        }

        render()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("RedactionTestSandboxView 只走代码创建") }

    func refresh(with config: RedactionRuleConfig) {
        currentConfig = config
        render()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        render()
    }

    private func render() {
        let sample = sampleField.text
        effectiveAppearance.performAsCurrentDrawingAppearance {
            previewCard.layer?.backgroundColor = DesignTokens.fillCard.cgColor
            previewCard.layer?.borderColor = DesignTokens.stroke.cgColor

            let monoFont = NSFont.monospacedSystemFont(ofSize: 11.5, weight: .regular)
            guard !sample.isEmpty else {
                previewLabel.attributedStringValue = NSAttributedString(
                    string: "输入或粘贴任意日志、URL、JSON 片段，实时预览命中与豁免…",
                    attributes: [
                        .font: DesignTokens.Font.note,
                        .foregroundColor: DesignTokens.label3,
                    ]
                )
                summaryLabel.textColor = DesignTokens.label3
                summaryLabel.stringValue = "当前规则不会上传任何文本，全部在本地即时匹配"
                return
            }

            let spans = SensitiveTextDetector.previewMatches(in: sample, config: currentConfig)
            let attr = NSMutableAttributedString(
                string: sample,
                attributes: [
                    .font: monoFont,
                    .foregroundColor: DesignTokens.label1,
                ]
            )

            var activeCounts: [String: Int] = [:]
            var activeOrder: [String] = []
            var activeTotal = 0
            var whitelistedTotal = 0

            for span in spans {
                let nsRange = NSRange(span.range, in: sample)
                if span.isWhitelisted {
                    whitelistedTotal += 1
                    attr.addAttributes([
                        .backgroundColor: DesignTokens.statusOK.withAlphaComponent(0.18),
                        .foregroundColor: DesignTokens.label2,
                        .strikethroughStyle: NSUnderlineStyle.single.rawValue,
                        .strikethroughColor: DesignTokens.statusOK.withAlphaComponent(0.85),
                    ], range: nsRange)
                } else {
                    activeTotal += 1
                    let label = span.source.displayLabel
                    if activeCounts[label] == nil {
                        activeOrder.append(label)
                    }
                    activeCounts[label, default: 0] += 1
                    attr.addAttributes([
                        .backgroundColor: DesignTokens.statusError.withAlphaComponent(0.20),
                        .foregroundColor: DesignTokens.label1,
                        .underlineStyle: NSUnderlineStyle.single.rawValue,
                        .underlineColor: DesignTokens.statusError.withAlphaComponent(0.55),
                    ], range: nsRange)
                }
            }

            previewLabel.attributedStringValue = attr

            if activeTotal == 0 && whitelistedTotal == 0 {
                summaryLabel.textColor = DesignTokens.label2
                summaryLabel.stringValue = "未命中敏感内容"
                return
            }

            var parts: [String] = []
            if activeTotal > 0 {
                let details = activeOrder.compactMap { key -> String? in
                    guard let count = activeCounts[key] else { return nil }
                    return "\(key) ×\(count)"
                }.joined(separator: " · ")
                parts.append("命中 \(activeTotal) 处：\(details)")
            } else {
                parts.append("生效命中 0 处")
            }
            if whitelistedTotal > 0 {
                parts.append("白名单豁免 \(whitelistedTotal) 处")
            }

            summaryLabel.textColor = activeTotal > 0 ? DesignTokens.statusError : DesignTokens.statusOK
            summaryLabel.stringValue = parts.joined(separator: " · ")
        }
    }
}
