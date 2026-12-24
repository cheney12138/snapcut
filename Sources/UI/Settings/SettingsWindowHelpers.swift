import AppKit
import Carbon.HIToolbox
import UniformTypeIdentifiers

// MARK: - 玻璃分隔线

@MainActor
final class SettingsHairlineView: NSView {
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        applyColor()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("unsupported") }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyColor()
    }

    private func applyColor() {
        layer?.backgroundColor = DesignTokens.hair.cgColor
    }
}

final class SettingsFlippedDocumentView: NSView {
    override var isFlipped: Bool { true }
}

// MARK: - 只读键帽胶囊

@MainActor
final class SettingsReadOnlyKeycapView: NSView {
    private let label: NSTextField

    init(keyText: String) {
        label = NSTextField(labelWithString: keyText)
        super.init(frame: .zero)
        wantsLayer = true
        translatesAutoresizingMaskIntoConstraints = false
        layer?.cornerRadius = DesignTokens.Radius.kbd
        layer?.cornerCurve = .continuous
        layer?.borderWidth = 0.5

        label.font = DesignTokens.Font.monoDigit(11.5)
        label.textColor = DesignTokens.label1
        label.alignment = .center
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)

        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: DesignTokens.Control.kbdHeight),
            widthAnchor.constraint(greaterThanOrEqualToConstant: DesignTokens.Control.kbdMinWidth),
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        applyColors()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("unsupported") }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyColors()
    }

    private func applyColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = DesignTokens.fillKbd.cgColor
            layer?.borderColor = DesignTokens.stroke.cgColor
        }
    }
}

// MARK: - 宿主规则说明图标按钮与浮卡

@MainActor
final class SettingsInfoIconButton: NSButton {
    private var isHot = false
    private var isActivePopover = false
    private var trackingArea: NSTrackingArea?

    init() {
        super.init(frame: .zero)
        isBordered = false
        focusRingType = .none
        bezelStyle = .regularSquare
        title = ""
        imagePosition = .imageOnly
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.cornerRadius = 9
        layer?.cornerCurve = .continuous

        image = NSImage(systemSymbolName: "info.circle", accessibilityDescription: "查看自动投递选目标规则")?
            .withSymbolConfiguration(.init(pointSize: 12.5, weight: .medium))

        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: 18),
            heightAnchor.constraint(equalToConstant: 18),
        ])
        setAccessibilityLabel("查看自动投递选目标规则")
        applyStyle()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("unsupported") }

    override var alignmentRectInsets: NSEdgeInsets { NSEdgeInsetsZero }

    func setActiveState(_ active: Bool) {
        guard isActivePopover != active else { return }
        isActivePopover = active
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

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyStyle()
    }

    private func applyStyle() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            if isActivePopover {
                contentTintColor = DesignTokens.accent
                layer?.backgroundColor = DesignTokens.accentSoft.cgColor
            } else if isHot {
                contentTintColor = DesignTokens.accent
                layer?.backgroundColor = DesignTokens.fill.cgColor
            } else {
                contentTintColor = DesignTokens.label2
                layer?.backgroundColor = NSColor.clear.cgColor
            }
        }
    }
}

@MainActor
final class AIHostRulesPopoverViewController: NSViewController {
    private static let popoverWidth: CGFloat = 320
    private static let padding: CGFloat = 14
    private static let iconColumnWidth: CGFloat = 18
    private static let itemGap: CGFloat = 8

    override func loadView() {
        let root = NSView()
        root.translatesAutoresizingMaskIntoConstraints = false

        let titleLabel = NSTextField(labelWithString: "⌘↩ 自动发送如何选择目标？")
        titleLabel.font = .systemFont(ofSize: 13, weight: .semibold)
        titleLabel.textColor = DesignTokens.label1

        let hairline = SettingsHairlineView()
        hairline.translatesAutoresizingMaskIntoConstraints = false
        hairline.heightAnchor.constraint(equalToConstant: 0.5).isActive = true

        let item1 = makeRuleItem(
            symbol: "clock.arrow.circlepath",
            lead: "优先发给最近用过的宿主",
            body: "按窗口切换顺序自动找第一个运行中的白名单 Agent，避免你在网页或聊天窗口截 Bug 时误粘回原窗口。"
        )
        let item2 = makeRuleItem(
            symbol: "paperplane",
            lead: "GUI 贴图 · TUI 粘路径",
            body: "桌面端（Antigravity / Cursor / Codex 等）直接贴瘦身图；终端（Herdr / ELYTerminal / Ghostty 等）粘贴干净短路径 /tmp/snapcut/...。"
        )
        let item3 = makeRuleItem(
            symbol: "plus.circle",
            lead: "没识别到你的工具？",
            body: "点右侧「+ 添加应用」，或在任意截图/录屏预览窗右键 AI 按钮当场一键收录。"
        )

        let itemsStack = NSStackView(views: [item1, item2, item3])
        itemsStack.orientation = .vertical
        itemsStack.alignment = .leading
        itemsStack.spacing = 10

        let contentStack = NSStackView(views: [titleLabel, hairline, itemsStack])
        contentStack.orientation = .vertical
        contentStack.alignment = .leading
        contentStack.spacing = 10
        contentStack.edgeInsets = NSEdgeInsets(
            top: Self.padding,
            left: Self.padding,
            bottom: Self.padding,
            right: Self.padding
        )
        contentStack.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(contentStack)

        NSLayoutConstraint.activate([
            root.widthAnchor.constraint(equalToConstant: Self.popoverWidth),
            contentStack.topAnchor.constraint(equalTo: root.topAnchor),
            contentStack.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            contentStack.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            contentStack.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            hairline.widthAnchor.constraint(equalToConstant: Self.popoverWidth - Self.padding * 2),
        ])

        root.layoutSubtreeIfNeeded()
        preferredContentSize = root.fittingSize
        self.view = root
    }

    private func makeRuleItem(symbol: String, lead: String, body: String) -> NSView {
        let icon = NSImageView()
        let iconConfig = NSImage.SymbolConfiguration(pointSize: 12, weight: .medium, scale: .medium)
            .applying(.preferringMonochrome())
        icon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(iconConfig)
        icon.contentTintColor = DesignTokens.label2
        icon.imageScaling = .scaleProportionallyDown
        icon.translatesAutoresizingMaskIntoConstraints = false

        let iconWrap = NSView()
        iconWrap.translatesAutoresizingMaskIntoConstraints = false
        iconWrap.addSubview(icon)
        NSLayoutConstraint.activate([
            iconWrap.widthAnchor.constraint(equalToConstant: Self.iconColumnWidth),
            iconWrap.heightAnchor.constraint(equalToConstant: 18),
            icon.centerXAnchor.constraint(equalTo: iconWrap.centerXAnchor),
            icon.centerYAnchor.constraint(equalTo: iconWrap.centerYAnchor),
        ])

        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = 2.5

        let attributed = NSMutableAttributedString(
            string: lead,
            attributes: [
                .font: NSFont.systemFont(ofSize: 11.5, weight: .semibold),
                .foregroundColor: DesignTokens.label1,
                .paragraphStyle: paragraph,
            ]
        )
        attributed.append(NSAttributedString(
            string: " — \(body)",
            attributes: [
                .font: NSFont.systemFont(ofSize: 11.5, weight: .regular),
                .foregroundColor: DesignTokens.label2,
                .paragraphStyle: paragraph,
            ]
        ))

        let textMaxWidth = Self.popoverWidth - Self.padding * 2 - Self.iconColumnWidth - Self.itemGap
        let textLabel = NSTextField(wrappingLabelWithString: "")
        textLabel.isEditable = false
        textLabel.isSelectable = false
        textLabel.drawsBackground = false
        textLabel.isBezeled = false
        textLabel.maximumNumberOfLines = 0
        textLabel.lineBreakMode = .byWordWrapping
        textLabel.preferredMaxLayoutWidth = textMaxWidth
        textLabel.attributedStringValue = attributed
        textLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let row = NSStackView(views: [iconWrap, textLabel])
        row.orientation = .horizontal
        row.alignment = .top
        row.spacing = Self.itemGap
        row.translatesAutoresizingMaskIntoConstraints = false
        row.widthAnchor.constraint(equalToConstant: Self.popoverWidth - Self.padding * 2).isActive = true
        return row
    }
}

/// 宿主列表渐进披露行：与上方宿主严格对齐左 24pt 图标槽与右边缘操作列，透明无灰块，悬停仅做清淡文字/强调色反馈
@MainActor
final class SettingsHostDisclosureRow: NSView {
    private let onToggle: () -> Void
    private var tracking: NSTrackingArea?
    private var isHovered = false
    private let chevron = NSImageView()
    private let titleLabel = NSTextField(labelWithString: "")
    private let trailingLabel = NSTextField(labelWithString: "")

    init(title: String, count: Int, expanded: Bool, width: CGFloat, onToggle: @escaping () -> Void) {
        self.onToggle = onToggle
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false

        // 严格复用 makeHostRow 的 24×24 图标槽宽与 10pt 间距，确保文字左边缘与上方宿主名一线对齐
        let iconSlot = NSView()
        iconSlot.translatesAutoresizingMaskIntoConstraints = false
        let chevronConfig = NSImage.SymbolConfiguration(pointSize: 10, weight: .semibold, scale: .medium)
            .applying(.preferringMonochrome())
        chevron.image = NSImage(
            systemSymbolName: expanded ? "chevron.down" : "chevron.right",
            accessibilityDescription: nil
        )?.withSymbolConfiguration(chevronConfig)
        chevron.translatesAutoresizingMaskIntoConstraints = false
        iconSlot.addSubview(chevron)

        titleLabel.stringValue = title
        titleLabel.font = .systemFont(ofSize: 12, weight: .regular)
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.translatesAutoresizingMaskIntoConstraints = false

        trailingLabel.stringValue = expanded ? "收起" : "显示 \(count) 项"
        trailingLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        trailingLabel.alignment = .right
        trailingLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        trailingLabel.translatesAutoresizingMaskIntoConstraints = false

        let spacer = NSView()
        spacer.translatesAutoresizingMaskIntoConstraints = false
        spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        spacer.setContentCompressionResistancePriority(.init(1), for: .horizontal)

        let row = NSStackView(views: [iconSlot, titleLabel, spacer, trailingLabel])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 10
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)

        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: width),
            heightAnchor.constraint(equalToConstant: 36),
            iconSlot.widthAnchor.constraint(equalToConstant: 24),
            iconSlot.heightAnchor.constraint(equalToConstant: 24),
            chevron.centerXAnchor.constraint(equalTo: iconSlot.centerXAnchor),
            chevron.centerYAnchor.constraint(equalTo: iconSlot.centerYAnchor),
            row.leadingAnchor.constraint(equalTo: leadingAnchor),
            row.trailingAnchor.constraint(equalTo: trailingAnchor),
            row.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])

        applyStyle()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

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

    override func resetCursorRects() {
        super.resetCursorRects()
        addCursorRect(bounds, cursor: .pointingHand)
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if newWindow == nil && isHovered {
            isHovered = false
            applyStyle()
        }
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
        isHovered = false
        applyStyle()
        if bounds.contains(pt) {
            onToggle()
        }
    }

    private func applyStyle() {
        if isHovered {
            chevron.contentTintColor = DesignTokens.accent
            titleLabel.textColor = DesignTokens.label1
            trailingLabel.textColor = DesignTokens.accent
        } else {
            chevron.contentTintColor = DesignTokens.label3
            titleLabel.textColor = DesignTokens.label2
            trailingLabel.textColor = DesignTokens.label3
        }
    }
}

/// 脱敏设置渐进披露头（高级正则 / 规则即时测试共用，跟随深浅外观）
@MainActor
final class RedactionDisclosureHeaderView: NSView {
    private let onToggle: () -> Void
    private var isExpanded: Bool
    private var isHovered = false
    private var tracking: NSTrackingArea?

    private let chevron = NSImageView()
    private let titleLabel = NSTextField(labelWithString: "")
    private let summaryLabel = NSTextField(labelWithString: "")

    init(title: String, summary: String, expanded: Bool, width: CGFloat, onToggle: @escaping () -> Void) {
        self.isExpanded = expanded
        self.onToggle = onToggle
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false

        chevron.translatesAutoresizingMaskIntoConstraints = false
        titleLabel.stringValue = title
        titleLabel.font = DesignTokens.Font.body
        titleLabel.translatesAutoresizingMaskIntoConstraints = false

        summaryLabel.stringValue = summary
        summaryLabel.font = DesignTokens.Font.monoDigit(11)
        summaryLabel.alignment = .right
        summaryLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        summaryLabel.translatesAutoresizingMaskIntoConstraints = false

        let spacer = NSView()
        spacer.translatesAutoresizingMaskIntoConstraints = false
        spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        spacer.setContentCompressionResistancePriority(.init(1), for: .horizontal)

        let row = NSStackView(views: [chevron, titleLabel, spacer, summaryLabel])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 6
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)

        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: width),
            heightAnchor.constraint(equalToConstant: 38),
            chevron.widthAnchor.constraint(equalToConstant: 12),
            chevron.heightAnchor.constraint(equalToConstant: 12),
            row.leadingAnchor.constraint(equalTo: leadingAnchor),
            row.trailingAnchor.constraint(equalTo: trailingAnchor),
            row.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])

        updateChevronImage()
        applyStyle()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func update(expanded: Bool, summary: String) {
        isExpanded = expanded
        summaryLabel.stringValue = summary
        updateChevronImage()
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

    override func resetCursorRects() {
        super.resetCursorRects()
        addCursorRect(bounds, cursor: .pointingHand)
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if newWindow == nil && isHovered {
            isHovered = false
            applyStyle()
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyStyle()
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
            onToggle()
        }
    }

    private func updateChevronImage() {
        let config = NSImage.SymbolConfiguration(pointSize: 10, weight: .semibold, scale: .medium)
            .applying(.preferringMonochrome())
        chevron.image = NSImage(
            systemSymbolName: isExpanded ? "chevron.down" : "chevron.right",
            accessibilityDescription: nil
        )?.withSymbolConfiguration(config)
    }

    private func applyStyle() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            if isHovered {
                chevron.contentTintColor = DesignTokens.accent
                titleLabel.textColor = DesignTokens.label1
                summaryLabel.textColor = DesignTokens.accent
            } else {
                chevron.contentTintColor = DesignTokens.label3
                titleLabel.textColor = DesignTokens.label1
                summaryLabel.textColor = DesignTokens.label3
            }
        }
    }
}

/// 单条自定义正则玻璃行（34pt 高 + 校验状态点 + 等宽表达式 + 删除按钮）
@MainActor
final class RedactionRegexRuleRowView: NSView {
    private let isValid: Bool
    private let onDelete: () -> Void
    private let dotView = NSView()
    private let patternLabel = NSTextField(labelWithString: "")
    private let deleteButton = NSButton()

    init(pattern: String, isValid: Bool, width: CGFloat, onDelete: @escaping () -> Void) {
        self.isValid = isValid
        self.onDelete = onDelete
        super.init(frame: .zero)
        wantsLayer = true
        translatesAutoresizingMaskIntoConstraints = false
        layer?.cornerRadius = DesignTokens.Radius.md
        layer?.cornerCurve = .continuous
        layer?.borderWidth = 0.5

        dotView.wantsLayer = true
        dotView.layer?.cornerRadius = 3
        dotView.translatesAutoresizingMaskIntoConstraints = false

        patternLabel.stringValue = pattern
        patternLabel.font = NSFont.monospacedSystemFont(ofSize: 11.5, weight: .regular)
        patternLabel.lineBreakMode = .byTruncatingMiddle
        patternLabel.maximumNumberOfLines = 1
        patternLabel.toolTip = pattern
        patternLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        patternLabel.translatesAutoresizingMaskIntoConstraints = false

        deleteButton.isBordered = false
        deleteButton.focusRingType = .none
        deleteButton.bezelStyle = .regularSquare
        deleteButton.image = NSImage(systemSymbolName: "xmark", accessibilityDescription: "删除正则")?
            .withSymbolConfiguration(.init(pointSize: 9.5, weight: .semibold))
        deleteButton.imageScaling = .scaleProportionallyDown
        deleteButton.imagePosition = .imageOnly
        deleteButton.toolTip = "删除此条正则"
        deleteButton.target = self
        deleteButton.action = #selector(deleteTapped)
        deleteButton.translatesAutoresizingMaskIntoConstraints = false

        addSubview(dotView)
        addSubview(patternLabel)
        addSubview(deleteButton)

        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: width),
            heightAnchor.constraint(equalToConstant: 34),

            dotView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            dotView.centerYAnchor.constraint(equalTo: centerYAnchor),
            dotView.widthAnchor.constraint(equalToConstant: 6),
            dotView.heightAnchor.constraint(equalToConstant: 6),

            patternLabel.leadingAnchor.constraint(equalTo: dotView.trailingAnchor, constant: 8),
            patternLabel.trailingAnchor.constraint(lessThanOrEqualTo: deleteButton.leadingAnchor, constant: -8),
            patternLabel.centerYAnchor.constraint(equalTo: centerYAnchor),

            deleteButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            deleteButton.centerYAnchor.constraint(equalTo: centerYAnchor),
            deleteButton.widthAnchor.constraint(equalToConstant: 20),
            deleteButton.heightAnchor.constraint(equalToConstant: 20),
        ])

        applyStyle()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func resetCursorRects() {
        super.resetCursorRects()
        addCursorRect(deleteButton.frame, cursor: .pointingHand)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyStyle()
    }

    @objc private func deleteTapped() {
        onDelete()
    }

    private func applyStyle() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = DesignTokens.fillCard.cgColor
            layer?.borderColor = DesignTokens.stroke.cgColor
            dotView.layer?.backgroundColor = (isValid ? DesignTokens.statusOK : DesignTokens.statusError).cgColor
            patternLabel.textColor = isValid ? DesignTokens.label1 : DesignTokens.statusError
            deleteButton.contentTintColor = DesignTokens.label3
        }
    }
}
