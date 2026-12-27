import AppKit
import Carbon.HIToolbox

// MARK: - 私有窗口与视图组件

@MainActor
final class SpotlightPanelWindow: NSPanel {
    var keyEquivalentHandler: ((NSEvent) -> Bool)?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if keyEquivalentHandler?(event) == true {
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}

@MainActor
final class SpotlightOuterView: NSView {
    weak var panelRootView: NSView?

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let panelRootView else { return super.hitTest(point) }
        let local = convert(point, from: superview)
        return panelRootView.frame.contains(local) ? super.hitTest(point) : nil
    }
}

@MainActor
final class SpotlightSearchBarView: NSView {
    var onClickEmptyArea: (() -> Void)?

    override func resetCursorRects() {
        super.resetCursorRects()
        addCursorRect(bounds, cursor: .iBeam)
    }

    override func mouseDown(with event: NSEvent) {
        onClickEmptyArea?()
    }
}

@MainActor
final class SpotlightFlippedView: NSView {
    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("SpotlightFlippedView 只走代码创建") }
}

@MainActor
final class SpotlightHairlineView: NSView {
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        refreshAppearance()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("SpotlightHairlineView 只走代码创建") }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshAppearance()
    }

    private func refreshAppearance() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = DesignTokens.hair.cgColor
        }
    }
}

// MARK: - 胶囊过滤条（全部 / ★ 星标 / 高频来源 App）

/// 胶囊栏数据模型（纯 UI 态：选中 / `@` 高亮 / 角标计数）
struct SpotlightFilterChipModel: Equatable {
    enum Kind: Equatable {
        case all
        case starred
        case recordings
        case textKind(TextClipboardKind)
        case app(String)
    }

    var kind: Kind
    var title: String
    var count: Int?
    var isSelected: Bool
    var isHighlighted: Bool
}

/// 搜索栏与网格之间的 32pt 横向可滚动胶囊栏
///
/// 零绘制滚动条：保留 AppKit `NSScrollView` 完整的原生水平触控板惯性与弹性，同时彻底隐藏视觉灰条
@MainActor
private final class SpotlightHiddenScroller: NSScroller {
    override class var isCompatibleWithOverlayScrollers: Bool { true }
    override class func scrollerWidth(
        for controlSize: NSControl.ControlSize,
        scrollerStyle: NSScroller.Style
    ) -> CGFloat { 0 }

    override func draw(_ dirtyRect: NSRect) {}
    override func drawKnob() {}
    override func drawKnobSlot(in slotRect: NSRect, highlight flag: Bool) {}
}

/// 胶囊栏专用横向滚动容器：永不闪现系统滚动条，且支持触控板两指横滑与普通鼠标滚轮横向滚动
@MainActor
private final class SpotlightHorizontalScrollView: NSScrollView {
    override func flashScrollers() {
        // 禁止面板弹出或内容刷新时闪现系统滚动条盖住过滤胶囊
    }

    override func scrollWheel(with event: NSEvent) {
        let dx = event.scrollingDeltaX
        let dy = event.scrollingDeltaY
        // 触控板横向滑动走原生管线（保惯性与弹性）；纯垂直鼠标滚轮映射到横向滚动
        if abs(dx) < 0.01 && abs(dy) > 0.01 {
            guard let docView = documentView else {
                super.scrollWheel(with: event)
                return
            }
            let maxX = max(0, docView.bounds.width - contentView.bounds.width)
            guard maxX > 0.5 else { return }
            let scale: CGFloat = event.hasPreciseScrollingDeltas ? 1.0 : 12.0
            let nextX = min(maxX, max(0, contentView.bounds.origin.x - dy * scale))
            if abs(nextX - contentView.bounds.origin.x) > 0.1 {
                contentView.scroll(to: NSPoint(x: nextX, y: contentView.bounds.origin.y))
                reflectScrolledClipView(contentView)
            }
            return
        }
        super.scrollWheel(with: event)
    }
}

/// 固定前两枚（全部 / ★ 星标 (N)），随后是当前历史库出现频次最高的前 6 个来源 App。
/// 点击不抢搜索框焦点：胶囊过滤与搜索框 `@App` / 普通关键词无缝叠加。
@MainActor
final class SpotlightFilterBarView: NSView {
    var onSelect: ((SpotlightFilterChipModel.Kind) -> Void)?

    private static let chipHeight: CGFloat = 24
    private static let chipGap: CGFloat = 6
    private static let edgeInset: CGFloat = 16

    private let scrollView = SpotlightHorizontalScrollView()
    private let chipHost = SpotlightFlippedView()
    private var chips: [SpotlightFilterChip] = []
    private var models: [SpotlightFilterChipModel] = []

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true

        scrollView.drawsBackground = false
        scrollView.hasVerticalScroller = false
        scrollView.hasHorizontalScroller = true
        let hiddenScroller = SpotlightHiddenScroller()
        hiddenScroller.alphaValue = 0
        hiddenScroller.isHidden = true
        scrollView.horizontalScroller = hiddenScroller
        scrollView.autohidesScrollers = true
        scrollView.scrollerStyle = .overlay
        scrollView.borderType = .noBorder
        scrollView.verticalScrollElasticity = .none
        scrollView.horizontalScrollElasticity = .allowed
        scrollView.contentView.drawsBackground = false
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(scrollView)
        scrollView.documentView = chipHost

        NSLayoutConstraint.activate([
            scrollView.leadingAnchor.constraint(equalTo: leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: trailingAnchor),
            scrollView.topAnchor.constraint(equalTo: topAnchor),
            scrollView.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("SpotlightFilterBarView 只走代码创建") }

    func apply(_ newModels: [SpotlightFilterChipModel]) {
        // 结构（种类 / 文案 / 计数）不变时只改视觉态，避免每次敲键都重建视图
        let needsRebuild = newModels.count != models.count
            || zip(newModels, models).contains { pair in
                pair.0.kind != pair.1.kind
                    || pair.0.title != pair.1.title
                    || pair.0.count != pair.1.count
            }
        models = newModels
        if needsRebuild { rebuildChips() }
        for (chip, model) in zip(chips, models) { chip.apply(model) }
        layoutChips()
    }

    override func layout() {
        super.layout()
        layoutChips()
    }

    private func rebuildChips() {
        for chip in chips { chip.removeFromSuperview() }
        chips = models.map { model in
            let chip = SpotlightFilterChip()
            chip.apply(model)
            chip.onTap = { [weak self] in
                self?.onSelect?(model.kind)
            }
            chipHost.addSubview(chip)
            return chip
        }
        scrollView.contentView.scroll(to: .zero)
        scrollView.reflectScrolledClipView(scrollView.contentView)
    }

    private func layoutChips() {
        let barHeight = bounds.height
        guard barHeight > 0 else { return }
        let chipHeight = min(Self.chipHeight, max(18, barHeight - 4))
        let y = max(0, (barHeight - chipHeight) / 2)

        var cursor = Self.edgeInset
        for chip in chips {
            let width = chip.preferredWidth
            let frame = NSRect(x: cursor, y: y, width: width, height: chipHeight)
            if chip.frame != frame { chip.frame = frame }
            cursor += width + Self.chipGap
        }

        let contentWidth = chips.isEmpty ? 0 : cursor - Self.chipGap + Self.edgeInset
        let viewport = scrollView.contentView.bounds.size
        let hostFrame = NSRect(
            x: 0,
            y: 0,
            width: max(viewport.width, contentWidth),
            height: max(barHeight, viewport.height)
        )
        if chipHost.frame != hostFrame { chipHost.frame = hostFrame }
    }
}

/// 单枚过滤胶囊（自绘轻通透样式，与面板液态玻璃语言一致）
@MainActor
final class SpotlightFilterChip: NSView {
    /// 琥珀金：星标胶囊的 ★ 与卡片星标按钮同色，形成统一视觉语义
    static let starAmber = NSColor(srgbRed: 1.0, green: 0.71, blue: 0.16, alpha: 1)

    var onTap: (() -> Void)?

    private let label = NSTextField(labelWithString: "")
    private var model: SpotlightFilterChipModel?
    private var isHovered = false
    private var trackingArea: NSTrackingArea?

    var preferredWidth: CGFloat {
        max(44, ceil(label.intrinsicContentSize.width) + 22)
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 12
        layer?.borderWidth = 0.5

        label.alignment = .center
        label.lineBreakMode = .byTruncatingTail
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)
        NSLayoutConstraint.activate([
            label.centerXAnchor.constraint(equalTo: centerXAnchor),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
            label.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: 11),
            label.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -11),
        ])
        refreshAppearance()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("SpotlightFilterChip 只走代码创建") }

    func apply(_ model: SpotlightFilterChipModel) {
        self.model = model
        switch model.kind {
        case .starred:
            toolTip = "只看星标（也可输入 @star）"
        case .recordings:
            toolTip = "只看录屏与 GIF（也可输入 @rec）"
        case .textKind(let textKind):
            switch textKind {
            case .url: toolTip = "只看链接（也可输入 @url）"
            case .code: toolTip = "只看代码（也可输入 @code）"
            case .ocr: toolTip = "只看 OCR 识别文本（也可输入 @ocr）"
            case .color: toolTip = "只看色值（也可输入 @color）"
            case .plain: toolTip = nil
            }
        case .all, .app:
            toolTip = nil
        }
        refreshAppearance()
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

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !isHidden else { return nil }
        let local = convert(point, from: superview)
        return bounds.contains(local) ? self : nil
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshAppearance()
    }

    override func mouseEntered(with event: NSEvent) {
        isHovered = true
        refreshAppearance()
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        refreshAppearance()
    }

    override func mouseDown(with event: NSEvent) {
        // 不调 super：NSResponder 默认实现会把事件继续往响应链上游转发
        TactilePress.animate(view: self, pressed: true, scale: 0.94)
        TactilePress.animate(view: self, pressed: false)
        onTap?()
    }

    private func refreshAppearance() {
        guard let model else { return }
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let tint: NSColor
            let background: NSColor
            let border: NSColor
            if model.isSelected {
                tint = DesignTokens.accent
                background = DesignTokens.accentSoft
                border = DesignTokens.accent.withAlphaComponent(0.42)
            } else if model.isHighlighted {
                tint = DesignTokens.accent
                background = DesignTokens.accent.withAlphaComponent(0.10)
                border = DesignTokens.accent.withAlphaComponent(0.26)
            } else if isHovered {
                tint = DesignTokens.label1
                background = NSColor(white: 1.0, alpha: 0.94)
                border = NSColor.black.withAlphaComponent(0.10)
            } else {
                tint = DesignTokens.label2
                background = NSColor(white: 1.0, alpha: 0.66)
                border = NSColor.black.withAlphaComponent(0.07)
            }
            layer?.backgroundColor = background.cgColor
            layer?.borderColor = border.cgColor
            label.attributedStringValue = attributedTitle(tint: tint)
        }
    }

    private func attributedTitle(tint: NSColor) -> NSAttributedString {
        guard let model else { return NSAttributedString() }
        let mainFont = NSFont.systemFont(ofSize: 11.5, weight: .medium)
        let result = NSMutableAttributedString()

        if model.kind == .starred, model.title.hasPrefix("★") {
            result.append(NSAttributedString(string: "★", attributes: [
                .font: mainFont,
                .foregroundColor: Self.starAmber,
            ]))
            result.append(NSAttributedString(string: String(model.title.dropFirst()), attributes: [
                .font: mainFont,
                .foregroundColor: tint,
            ]))
        } else {
            result.append(NSAttributedString(string: model.title, attributes: [
                .font: mainFont,
                .foregroundColor: tint,
            ]))
        }

        if let count = model.count, count > 0 {
            let suffix = model.kind == .starred ? " (\(count))" : " \(count)"
            result.append(NSAttributedString(string: suffix, attributes: [
                .font: NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .regular),
                .foregroundColor: tint.withAlphaComponent(0.72),
            ]))
        }
        return result
    }
}

@MainActor
final class SpotlightBadgeView: NSView {
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = DesignTokens.Radius.sm
        layer?.borderWidth = 0.5
        refreshAppearance()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("SpotlightBadgeView 只走代码创建") }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshAppearance()
    }

    private func refreshAppearance() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = NSColor(white: 0.985, alpha: 0.96).cgColor
            layer?.borderColor = NSColor.black.withAlphaComponent(0.10).cgColor
        }
    }
}

@MainActor
final class SpotlightIconButton: NSButton {
    private let onTap: () -> Void
    private var isHot = false
    private var trackingArea: NSTrackingArea?

    init(symbol: String, pointSize: CGFloat, tooltip: String, onTap: @escaping () -> Void) {
        self.onTap = onTap
        super.init(frame: .zero)
        isBordered = false
        bezelStyle = .regularSquare
        title = ""
        imagePosition = .imageOnly
        image = TBIcon.symbolImage(named: symbol, pointSize: pointSize, weight: .medium, hierarchical: false)
        toolTip = tooltip
        wantsLayer = true
        layer?.cornerRadius = 12
        target = self
        action = #selector(tapped)
        applyStyle()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("SpotlightIconButton 只走代码创建") }

    override var alignmentRectInsets: NSEdgeInsets { NSEdgeInsetsZero }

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

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyStyle()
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
        TactilePress.animate(view: self, pressed: true, scale: 0.92)
        super.mouseDown(with: event)
        TactilePress.animate(view: self, pressed: false)
    }

    @objc private func tapped() {
        onTap()
    }

    private func applyStyle() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = isHot ? DesignTokens.fillHover.cgColor : NSColor.clear.cgColor
            contentTintColor = isHot ? DesignTokens.label1 : DesignTokens.label3
        }
    }
}

@MainActor
final class SpotlightActionButton: NSButton {
    private var labelText: String
    private var symbolName: String
    private let isDestructive: Bool
    private let onTap: () -> Void
    private var isHot = false
    private var isPressed = false
    private var trackingArea: NSTrackingArea?

    override var isEnabled: Bool {
        didSet { applyStyle(animated: false) }
    }

    init(title: String, symbol: String, isDestructive: Bool = false, onTap: @escaping () -> Void) {
        self.labelText = title
        self.symbolName = symbol
        self.isDestructive = isDestructive
        self.onTap = onTap
        super.init(frame: .zero)
        isBordered = false
        bezelStyle = .regularSquare
        imagePosition = .imageLeading
        imageHugsTitle = true
        image = TBIcon.symbolImage(named: symbol, pointSize: 11.5, weight: .medium, hierarchical: false)
        wantsLayer = true
        layer?.cornerRadius = DesignTokens.Radius.sm
        layer?.borderWidth = 0
        target = self
        action = #selector(tapped)
        applyStyle(animated: false)
    }

    func update(title: String, symbol: String) {
        guard labelText != title || symbolName != symbol else { return }
        labelText = title
        symbolName = symbol
        image = TBIcon.symbolImage(named: symbol, pointSize: 11.5, weight: .medium, hierarchical: false)
        invalidateIntrinsicContentSize()
        applyStyle(animated: false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("SpotlightActionButton 只走代码创建") }

    override var alignmentRectInsets: NSEdgeInsets { NSEdgeInsetsZero }

    override var intrinsicContentSize: NSSize {
        let textW = (labelText as NSString).size(withAttributes: [
            .font: NSFont.systemFont(ofSize: 11.5, weight: .medium),
        ]).width
        return NSSize(width: ceil(textW) + 30, height: 24)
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

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyStyle(animated: false)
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
        applyStyle(animated: false)
        TactilePress.animate(view: self, pressed: true, scale: 0.96)
        super.mouseDown(with: event)
        isPressed = false
        TactilePress.animate(view: self, pressed: false)
        applyStyle(animated: false)
    }

    @objc private func tapped() {
        guard isEnabled else { return }
        onTap()
    }

    private func applyStyle(animated: Bool) {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let bgColor: NSColor
            let fgColor: NSColor

            if !isEnabled {
                bgColor = .clear
                fgColor = DesignTokens.label3
                alphaValue = 0.55
            } else {
                alphaValue = 1
                if isDestructive {
                    if isPressed {
                        bgColor = DesignTokens.statusError.withAlphaComponent(0.14)
                        fgColor = DesignTokens.statusError
                    } else if isHot {
                        bgColor = DesignTokens.statusError.withAlphaComponent(0.09)
                        fgColor = DesignTokens.statusError
                    } else {
                        bgColor = .clear
                        fgColor = DesignTokens.label3
                    }
                } else {
                    if isPressed {
                        bgColor = NSColor.labelColor.withAlphaComponent(0.12)
                        fgColor = DesignTokens.label1
                    } else if isHot {
                        bgColor = NSColor.labelColor.withAlphaComponent(0.07)
                        fgColor = DesignTokens.label1
                    } else {
                        bgColor = .clear
                        fgColor = DesignTokens.label2
                    }
                }
            }

            layer?.borderWidth = 0
            let targetBG = bgColor.cgColor
            if animated && !DesignTokens.Motion.reduceMotion, let layer {
                let anim = CABasicAnimation(keyPath: "backgroundColor")
                anim.fromValue = layer.presentation()?.backgroundColor ?? layer.backgroundColor
                anim.toValue = targetBG
                anim.duration = 0.12
                anim.timingFunction = DesignTokens.Motion.easeOutStrong
                layer.add(anim, forKey: "ghostHoverBg")
            }
            layer?.backgroundColor = targetBG
            contentTintColor = fgColor
            attributedTitle = NSAttributedString(
                string: " \(labelText)",
                attributes: [
                    .font: NSFont.systemFont(ofSize: 11.5, weight: .medium),
                    .foregroundColor: fgColor,
                ]
            )
        }
    }
}

@MainActor
final class SpotlightKbdCapsule: NSView {
    private let label: NSTextField

    init(text: String) {
        label = NSTextField(labelWithString: text)
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false

        wantsLayer = true
        layer?.cornerRadius = DesignTokens.Radius.kbd
        layer?.borderWidth = 0.5

        label.font = DesignTokens.Font.kbd
        label.textColor = NSColor(white: 0.14, alpha: 0.94)
        label.alignment = .center
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)

        let textW = ceil(label.intrinsicContentSize.width)
        let width = max(20, textW + 10)
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: width),
            heightAnchor.constraint(equalToConstant: 19),
            label.centerXAnchor.constraint(equalTo: centerXAnchor),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        refreshAppearance()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("SpotlightKbdCapsule 只走代码创建") }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshAppearance()
    }

    private func refreshAppearance() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = NSColor(white: 0.99, alpha: 0.98).cgColor
            layer?.borderColor = NSColor.black.withAlphaComponent(0.14).cgColor
        }
    }
}

@MainActor
final class SpotlightEmptyStateView: NSView {
    private let iconView = NSImageView()
    private let titleLabel = NSTextField(labelWithString: "")
    private let subtitleLabel = NSTextField(labelWithString: "")

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        iconView.contentTintColor = DesignTokens.label3
        iconView.translatesAutoresizingMaskIntoConstraints = false

        titleLabel.font = NSFont.systemFont(ofSize: 14, weight: .medium)
        titleLabel.textColor = DesignTokens.label2
        titleLabel.alignment = .center
        titleLabel.lineBreakMode = .byTruncatingMiddle
        titleLabel.translatesAutoresizingMaskIntoConstraints = false

        subtitleLabel.font = DesignTokens.Font.body
        subtitleLabel.textColor = DesignTokens.label3
        subtitleLabel.alignment = .center
        subtitleLabel.translatesAutoresizingMaskIntoConstraints = false

        let stack = NSStackView(views: [iconView, titleLabel, subtitleLabel])
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)

        NSLayoutConstraint.activate([
            iconView.widthAnchor.constraint(equalToConstant: 32),
            iconView.heightAnchor.constraint(equalToConstant: 32),
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("SpotlightEmptyStateView 只走代码创建") }

    func configure(hasAnyRecords: Bool, query: String, hasActiveFilter: Bool = false) {
        if !hasAnyRecords {
            iconView.image = TBIcon.symbolImage(named: "photo.on.rectangle.angled", pointSize: 28, weight: .regular, hierarchical: true)
            titleLabel.stringValue = "暂无历史截图"
            subtitleLabel.stringValue = "截图复制、保存或贴图后将自动收录到这里"
        } else if query.isEmpty && hasActiveFilter {
            iconView.image = TBIcon.symbolImage(named: "line.3.horizontal.decrease.circle", pointSize: 26, weight: .regular, hierarchical: false)
            titleLabel.stringValue = "当前筛选下没有截图"
            subtitleLabel.stringValue = "点「全部」复位过滤，或换一个来源 App 试试"
        } else {
            iconView.image = TBIcon.symbolImage(named: "magnifyingglass", pointSize: 26, weight: .regular, hierarchical: false)
            titleLabel.stringValue = "没有匹配「\(query)」的截图"
            subtitleLabel.stringValue = "可尝试搜索识别文字、应用名（如 Xcode）或日期（如 11-21）"
        }
    }

    func configureText(
        isEnabled: Bool,
        hasAnyRecords: Bool,
        query: String,
        hasActiveFilter: Bool,
        crossTabVisualHits: Int
    ) {
        if !isEnabled {
            iconView.image = TBIcon.symbolImage(named: "doc.on.clipboard", pointSize: 28, weight: .regular, hierarchical: true)
            titleLabel.stringValue = "文本剪贴板历史已关闭"
            subtitleLabel.stringValue = "前往「偏好设置 → 通用」开启自动记录复制文本"
        } else if !hasAnyRecords {
            iconView.image = TBIcon.symbolImage(named: "doc.on.clipboard", pointSize: 28, weight: .regular, hierarchical: true)
            titleLabel.stringValue = "暂无文本历史"
            subtitleLabel.stringValue = "在其他应用按 ⌘C 复制文字，或用 Snapcut 取字后会自动记录在这里"
        } else if query.isEmpty && hasActiveFilter {
            iconView.image = TBIcon.symbolImage(named: "line.3.horizontal.decrease.circle", pointSize: 26, weight: .regular, hierarchical: false)
            titleLabel.stringValue = "当前筛选下没有文本"
            subtitleLabel.stringValue = "点「全部」复位过滤，或换一个筛选条件试试"
        } else {
            iconView.image = TBIcon.symbolImage(named: "magnifyingglass", pointSize: 26, weight: .regular, hierarchical: false)
            titleLabel.stringValue = "未找到匹配的文本"
            if !query.isEmpty && crossTabVisualHits > 0 {
                subtitleLabel.stringValue = "视觉记忆中有 \(crossTabVisualHits) 条匹配，按 Tab 切换查看"
            } else {
                subtitleLabel.stringValue = "可尝试搜索文本内容、类型（如 @code）或来源应用"
            }
        }
    }
}

// MARK: - 卡片星标按钮

/// 卡片右上角星标按钮（22×22pt 毛玻璃圆片）
///
/// - 未星标：仅在悬停/选中卡片时柔和淡入 `star` 轮廓，不抢视觉；
/// - 已星标：常驻琥珀金 `star.fill`，一眼可辨；
/// - 自绘 NSView（非 NSButton）以保证点击只切星标、**绝不触发卡片拖出**。
@MainActor
final class SpotlightStarButton: NSView {
    static let amber = SpotlightFilterChip.starAmber

    var onTap: (() -> Void)?

    private let iconView = NSImageView()
    private var isStarred = false
    private var isHovered = false
    private var isCardHovered = false
    private var trackingArea: NSTrackingArea?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 11
        layer?.borderWidth = 0.5
        alphaValue = 0

        iconView.imageScaling = .scaleProportionallyDown
        iconView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(iconView)
        NSLayoutConstraint.activate([
            iconView.centerXAnchor.constraint(equalTo: centerXAnchor),
            iconView.centerYAnchor.constraint(equalTo: centerYAnchor),
            iconView.widthAnchor.constraint(equalToConstant: 13),
            iconView.heightAnchor.constraint(equalToConstant: 13),
        ])
        refreshAppearance()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("SpotlightStarButton 只走代码创建") }

    func setStarred(_ starred: Bool, animated: Bool = true) {
        guard isStarred != starred else { return }
        isStarred = starred
        refreshAppearance(animated: animated)
    }

    /// 卡片悬停态：未星标时只在悬停时露面
    func setCardHovered(_ hovered: Bool, animated: Bool = true) {
        guard isCardHovered != hovered else { return }
        isCardHovered = hovered
        refreshAppearance(animated: animated)
    }

    /// 无动画复位悬停态（用于滚动开始或卡片复用）
    func clearHoverState() {
        let shouldReset = isCardHovered || isHovered || (!isStarred && alphaValue > 0.001)
        guard shouldReset else { return }
        isCardHovered = false
        isHovered = false
        refreshAppearance(animated: false)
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

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !isHidden, alphaValue > 0.01 || isStarred || isCardHovered || isHovered else {
            return nil
        }
        let local = convert(point, from: superview)
        return bounds.contains(local) ? self : nil
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshAppearance()
    }

    override func mouseEntered(with event: NSEvent) {
        isHovered = true
        refreshAppearance()
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        refreshAppearance()
    }

    override func mouseDown(with event: NSEvent) {
        TactilePress.animate(view: self, pressed: true, scale: 0.9)
        TactilePress.animate(view: self, pressed: false)
        onTap?()
    }

    override func mouseDragged(with event: NSEvent) {}
    override func mouseUp(with event: NSEvent) {}

    private func refreshAppearance(animated: Bool = true) {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let visible = isStarred || isCardHovered || isHovered
            let targetAlpha: CGFloat = visible ? 1 : 0
            if abs(alphaValue - targetAlpha) > 0.001 {
                if animated {
                    NSAnimationContext.runAnimationGroup { ctx in
                        ctx.duration = 0.16
                        ctx.timingFunction = DesignTokens.Motion.easeOutStrong
                        animator().alphaValue = targetAlpha
                    }
                } else {
                    CATransaction.begin()
                    CATransaction.setDisableActions(true)
                    layer?.removeAnimation(forKey: "opacity")
                    alphaValue = targetAlpha
                    CATransaction.commit()
                }
            }

            CATransaction.begin()
            CATransaction.setDisableActions(true)
            iconView.image = TBIcon.symbolImage(
                named: isStarred ? "star.fill" : "star",
                pointSize: 12,
                weight: .semibold,
                hierarchical: false
            )

            if isStarred {
                iconView.contentTintColor = Self.amber
                layer?.backgroundColor = NSColor(white: 1.0, alpha: 0.88).cgColor
                layer?.borderColor = Self.amber.withAlphaComponent(0.52).cgColor
            } else {
                iconView.contentTintColor = isHovered ? DesignTokens.label1 : DesignTokens.label2
                layer?.backgroundColor = NSColor(white: 1.0, alpha: isHovered ? 0.94 : 0.78).cgColor
                layer?.borderColor = NSColor.black.withAlphaComponent(0.12).cgColor
            }
            CATransaction.commit()
        }
    }
}

// MARK: - 卡片勾选序号圆钮 / 顶部多选切换 / 底部批量拖出主按钮

/// 卡片左上角序号勾选圆钮（22×22pt 毛玻璃圆片，与右上角星标按钮对称）
///
/// - 已勾选：实心 `DesignTokens.accent` 蓝底 + 白色粗体等宽数字序号（1, 2, 3…）；
/// - 未勾选：半透白底 + 细灰环；鼠标悬停在勾选钮上时圆内浮出浅蓝色 `checkmark`；
/// - 平时未多选且未悬停时柔和隐藏；点击仅切换勾选，绝不触发卡片拖出或双击。
@MainActor
final class SpotlightCheckButton: NSView {
    var onTap: (() -> Void)?

    private let numberLabel = NSTextField(labelWithString: "")
    private let hoverCheckIcon = NSImageView()
    private var checkOrder: Int?
    private var isBatchModeActive = false
    private var isCardHovered = false
    private var isHovered = false
    private var trackingArea: NSTrackingArea?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 11
        layer?.borderWidth = 1.0
        alphaValue = 0

        numberLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .bold)
        numberLabel.textColor = DesignTokens.labelOnAccent
        numberLabel.alignment = .center
        numberLabel.isHidden = true
        numberLabel.translatesAutoresizingMaskIntoConstraints = false
        addSubview(numberLabel)

        hoverCheckIcon.image = TBIcon.symbolImage(named: "checkmark", pointSize: 10.5, weight: .bold, hierarchical: false)
        hoverCheckIcon.imageScaling = .scaleProportionallyDown
        hoverCheckIcon.isHidden = true
        hoverCheckIcon.translatesAutoresizingMaskIntoConstraints = false
        addSubview(hoverCheckIcon)

        NSLayoutConstraint.activate([
            numberLabel.centerXAnchor.constraint(equalTo: centerXAnchor),
            numberLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
            hoverCheckIcon.centerXAnchor.constraint(equalTo: centerXAnchor),
            hoverCheckIcon.centerYAnchor.constraint(equalTo: centerYAnchor),
            hoverCheckIcon.widthAnchor.constraint(equalToConstant: 12),
            hoverCheckIcon.heightAnchor.constraint(equalToConstant: 12),
        ])
        refreshAppearance()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("SpotlightCheckButton 只走代码创建") }

    func setCheckOrder(_ order: Int?, animated: Bool = true) {
        guard checkOrder != order else { return }
        checkOrder = order
        refreshAppearance(animated: animated)
    }

    func setBatchModeActive(_ active: Bool, animated: Bool = true) {
        guard isBatchModeActive != active else { return }
        isBatchModeActive = active
        refreshAppearance(animated: animated)
    }

    func setCardHovered(_ hovered: Bool, animated: Bool = true) {
        guard isCardHovered != hovered else { return }
        isCardHovered = hovered
        refreshAppearance(animated: animated)
    }

    /// 无动画复位悬停态（用于滚动开始或卡片复用）
    func clearHoverState() {
        let shouldReset = isCardHovered || isHovered || (checkOrder == nil && !isBatchModeActive && alphaValue > 0.001)
        guard shouldReset else { return }
        isCardHovered = false
        isHovered = false
        refreshAppearance(animated: false)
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

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !isHidden, alphaValue > 0.01 || checkOrder != nil || isBatchModeActive || isCardHovered || isHovered else {
            return nil
        }
        let local = convert(point, from: superview)
        return bounds.contains(local) ? self : nil
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshAppearance()
    }

    override func mouseEntered(with event: NSEvent) {
        isHovered = true
        refreshAppearance()
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        refreshAppearance()
    }

    override func mouseDown(with event: NSEvent) {
        TactilePress.animate(view: self, pressed: true, scale: 0.9)
        TactilePress.animate(view: self, pressed: false)
        onTap?()
    }

    override func mouseDragged(with event: NSEvent) {}
    override func mouseUp(with event: NSEvent) {}

    private func refreshAppearance(animated: Bool = true) {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let visible = checkOrder != nil || isBatchModeActive || isCardHovered || isHovered
            let targetAlpha: CGFloat = visible ? 1 : 0
            if abs(alphaValue - targetAlpha) > 0.001 {
                if animated {
                    NSAnimationContext.runAnimationGroup { ctx in
                        ctx.duration = 0.16
                        ctx.timingFunction = DesignTokens.Motion.easeOutStrong
                        animator().alphaValue = targetAlpha
                    }
                } else {
                    CATransaction.begin()
                    CATransaction.setDisableActions(true)
                    layer?.removeAnimation(forKey: "opacity")
                    alphaValue = targetAlpha
                    CATransaction.commit()
                }
            }

            CATransaction.begin()
            CATransaction.setDisableActions(true)
            if let order = checkOrder {
                numberLabel.stringValue = "\(order)"
                numberLabel.isHidden = false
                hoverCheckIcon.isHidden = true
                layer?.backgroundColor = DesignTokens.accent.cgColor
                layer?.borderWidth = 1.0
                layer?.borderColor = NSColor.white.withAlphaComponent(0.45).cgColor
            } else {
                numberLabel.isHidden = true
                hoverCheckIcon.isHidden = !isHovered
                hoverCheckIcon.contentTintColor = DesignTokens.accent.withAlphaComponent(0.82)
                layer?.backgroundColor = NSColor(white: 1.0, alpha: isHovered ? 0.94 : 0.78).cgColor
                layer?.borderWidth = 1.0
                layer?.borderColor = (isHovered
                    ? DesignTokens.accent.withAlphaComponent(0.55)
                    : NSColor.black.withAlphaComponent(0.20)).cgColor
            }
            CATransaction.commit()
        }
    }
}

/// 顶部搜索栏右侧「多选」轻量胶囊开关（24pt 高，与 Liquid Glass 过滤胶囊同族）
@MainActor
final class SpotlightBatchModeButton: NSView {
    private let onTap: () -> Void
    private let iconView = NSImageView()
    private let titleLabel = NSTextField(labelWithString: "多选")
    private var isActive = false
    private var isHovered = false
    private var trackingArea: NSTrackingArea?

    init(onTap: @escaping () -> Void) {
        self.onTap = onTap
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 12
        layer?.borderWidth = 0.5
        toolTip = "批量勾选并一键拖出"

        iconView.imageScaling = .scaleProportionallyDown
        iconView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(iconView)

        titleLabel.font = NSFont.systemFont(ofSize: 11.5, weight: .medium)
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        addSubview(titleLabel)

        NSLayoutConstraint.activate([
            iconView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 9),
            iconView.centerYAnchor.constraint(equalTo: centerYAnchor),
            iconView.widthAnchor.constraint(equalToConstant: 13),
            iconView.heightAnchor.constraint(equalToConstant: 13),

            titleLabel.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: 4),
            titleLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -9),
            titleLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        refreshAppearance()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("SpotlightBatchModeButton 只走代码创建") }

    func setState(isActive: Bool) {
        guard self.isActive != isActive else { return }
        self.isActive = isActive
        refreshAppearance()
    }

    override var intrinsicContentSize: NSSize {
        let textW = ceil(titleLabel.intrinsicContentSize.width)
        return NSSize(width: 9 + 13 + 4 + textW + 9, height: 24)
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

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !isHidden else { return nil }
        let local = convert(point, from: superview)
        return bounds.contains(local) ? self : nil
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshAppearance()
    }

    override func mouseEntered(with event: NSEvent) {
        isHovered = true
        refreshAppearance()
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        refreshAppearance()
    }

    override func mouseDown(with event: NSEvent) {
        TactilePress.animate(view: self, pressed: true, scale: 0.94)
        TactilePress.animate(view: self, pressed: false)
        onTap()
    }

    private func refreshAppearance() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let tint: NSColor
            let background: NSColor
            let border: NSColor
            if isActive {
                tint = DesignTokens.accent
                background = DesignTokens.accentSoft
                border = DesignTokens.accent.withAlphaComponent(0.42)
            } else if isHovered {
                tint = DesignTokens.label1
                background = NSColor(white: 1.0, alpha: 0.94)
                border = NSColor.black.withAlphaComponent(0.10)
            } else {
                tint = DesignTokens.label2
                background = NSColor(white: 1.0, alpha: 0.66)
                border = NSColor.black.withAlphaComponent(0.07)
            }

            iconView.image = TBIcon.symbolImage(
                named: isActive ? "checkmark.circle.fill" : "checkmark.circle",
                pointSize: 11.5,
                weight: isActive ? .semibold : .medium,
                hierarchical: false
            )
            iconView.contentTintColor = tint
            titleLabel.textColor = tint
            layer?.backgroundColor = background.cgColor
            layer?.borderColor = border.cgColor
        }
    }
}

/// 底部批量操作条专属起拖胶囊按钮（按下拖动 ≥3pt 立即发起批量文件拖拽）
@MainActor
final class SpotlightBatchDragButton: NSView {
    private static let dragThreshold: CGFloat = 3

    var onBeginDrag: ((NSEvent, NSView) -> Void)?
    var onClickWithoutDrag: ((Int) -> Void)?

    private let iconView = NSImageView()
    private let titleLabel = NSTextField(labelWithString: "拖出已选")
    private var count: Int = 0
    private var isHovered = false
    private var isPressed = false
    private var pressOrigin: CGPoint?
    private var pressEvent: NSEvent?
    private var dragStarted = false
    private var trackingArea: NSTrackingArea?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 13

        iconView.image = TBIcon.symbolImage(named: "arrow.up.forward.square", pointSize: 12, weight: .semibold, hierarchical: false)
        iconView.imageScaling = .scaleProportionallyDown
        iconView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(iconView)

        titleLabel.font = NSFont.systemFont(ofSize: 11.5, weight: .semibold)
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        addSubview(titleLabel)

        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 26),
            iconView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 11),
            iconView.centerYAnchor.constraint(equalTo: centerYAnchor),
            iconView.widthAnchor.constraint(equalToConstant: 14),
            iconView.heightAnchor.constraint(equalToConstant: 14),

            titleLabel.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: 5),
            titleLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -11),
            titleLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        refreshAppearance()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("SpotlightBatchDragButton 只走代码创建") }

    func update(count: Int) {
        self.count = count
        titleLabel.stringValue = count > 0 ? "按住拖出 \(count) 项" : "拖出已选"
        toolTip = count > 0 ? "按住并拖向微信、飞书、Chrome 或 Finder 一次发送 \(count) 项" : "请先勾选至少 1 项"
        invalidateIntrinsicContentSize()
        window?.invalidateCursorRects(for: self)
        refreshAppearance()
    }

    override var intrinsicContentSize: NSSize {
        let textW = ceil(titleLabel.intrinsicContentSize.width)
        return NSSize(width: 11 + 14 + 5 + textW + 11, height: 26)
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
        if count > 0 {
            addCursorRect(bounds, cursor: .openHand)
        }
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !isHidden else { return nil }
        let local = convert(point, from: superview)
        return bounds.contains(local) ? self : nil
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshAppearance()
    }

    override func mouseEntered(with event: NSEvent) {
        isHovered = true
        refreshAppearance()
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        refreshAppearance()
    }

    override func mouseDown(with event: NSEvent) {
        guard count > 0 else { return }
        pressOrigin = convert(event.locationInWindow, from: nil)
        pressEvent = event
        dragStarted = false
        isPressed = true
        TactilePress.animate(view: self, pressed: true, scale: 0.96)
        refreshAppearance()
    }

    override func mouseDragged(with event: NSEvent) {
        guard count > 0, let origin = pressOrigin, let startEvent = pressEvent, !dragStarted else { return }
        let current = convert(event.locationInWindow, from: nil)
        guard hypot(current.x - origin.x, current.y - origin.y) >= Self.dragThreshold else { return }
        dragStarted = true
        isPressed = false
        TactilePress.animate(view: self, pressed: false)
        refreshAppearance()
        onBeginDrag?(startEvent, self)
    }

    override func mouseUp(with event: NSEvent) {
        let wasDragging = dragStarted
        let activeCount = count
        isPressed = false
        pressOrigin = nil
        pressEvent = nil
        dragStarted = false
        TactilePress.animate(view: self, pressed: false)
        refreshAppearance()
        if !wasDragging, activeCount > 0 {
            onClickWithoutDrag?(activeCount)
        }
    }

    private func refreshAppearance() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            if count <= 0 {
                alphaValue = 0.72
                layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(0.09).cgColor
                iconView.contentTintColor = DesignTokens.label3
                titleLabel.textColor = DesignTokens.label3
                return
            }

            alphaValue = 1
            let bg: NSColor
            if isPressed {
                bg = DesignTokens.accentPress
            } else if isHovered {
                bg = DesignTokens.accentHover
            } else {
                bg = DesignTokens.accent
            }
            layer?.backgroundColor = bg.cgColor
            iconView.contentTintColor = DesignTokens.labelOnAccent
            titleLabel.textColor = DesignTokens.labelOnAccent
        }
    }
}

