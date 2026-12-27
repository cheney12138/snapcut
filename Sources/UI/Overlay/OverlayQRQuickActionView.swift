import AppKit
import CoreGraphics

/// 二维码悬停就近快捷操作栏（Apple Light Liquid Glass 紧凑单行胶囊）
///
/// 架构纪律：
/// - 挂载在 `OverlayWindow` 的 `root`（Y 向上）上，与 `overlayView` 同级且位于其上方、放大镜下方；
/// - 使用 `OuterShadowView` + `DesignTokens.Mat.fixedLightCrystalBlur` + 同级 `foregroundHost`，
///   确保 macOS 26 深浅背景切屏时恒定浅色澄澈玻璃、零 `tracksLuma` 闪跳、零前景反转；
/// - 仅在悬停命中含解码载荷的二维码时显示，其余时刻 `isHidden = true`（0Hz 稳态）；
/// - 内部全数学 Frame 布局（零 AutoLayout），并对 `(payload, anchorRect, overlayBounds)` 做 memoize 节流。
@MainActor
final class OverlayQRQuickActionView: NSView {
    static let shadowPadding: CGFloat = 18
    private static let cornerRadius: CGFloat = 11
    private static let cardHeight: CGFloat = 38
    private static let minTextWidth: CGFloat = 44
    private static let maxTextWidth: CGFloat = 240
    private static let leadingPadding: CGFloat = 10
    private static let trailingPadding: CGFloat = 6
    private static let buttonHeight: CGFloat = 26
    private static let buttonGap: CGFloat = 6
    private static let dividerGap: CGFloat = 8
    private static let dividerWidth: CGFloat = 1
    private static let dividerHeight: CGFloat = 16
    private static let iconSide: CGFloat = 16
    private static let iconTextGap: CGFloat = 6
    private static let anchorGap: CGFloat = 10
    private static let aboveBadgeClearance: CGFloat = 34
    private static let screenEdgeMargin: CGFloat = 12
    private static let fadeAnimKey = "qr.fadeIn"
    private static let openableSchemes: Set<String> = ["http", "https", "mailto"]

    private static let darkInk = NSColor(srgbRed: 0.078, green: 0.086, blue: 0.102, alpha: 1.0) // #14161A
    private static let appleBlue = NSColor(srgbRed: 0.0, green: 0.478, blue: 1.0, alpha: 1.0)   // #007AFF
    private static let appleBlueHover = NSColor(srgbRed: 0.08, green: 0.52, blue: 1.0, alpha: 1.0)
    private static let appleBluePress = NSColor(srgbRed: 0.0, green: 0.384, blue: 0.800, alpha: 1.0)
    private static let secondaryFill = NSColor(srgbRed: 0.0, green: 0.0, blue: 0.0, alpha: 0.06)
    private static let secondaryHover = NSColor(srgbRed: 0.0, green: 0.0, blue: 0.0, alpha: 0.11)
    private static let secondaryPress = NSColor(srgbRed: 0.0, green: 0.0, blue: 0.0, alpha: 0.15)
    private static let secondaryHairline = NSColor(srgbRed: 0.0, green: 0.0, blue: 0.0, alpha: 0.07)
    private static let dividerColor = NSColor(srgbRed: 0.0, green: 0.0, blue: 0.0, alpha: 0.11)

    var onCopy: ((DetectedQRCode) -> Void)?
    var onOpenURL: ((URL) -> Void)?

    private(set) var currentQR: DetectedQRCode?
    var currentPayload: String? { currentQR?.payload }
    var isShowingCard: Bool { !isHidden && currentQR != nil }

    private var lastAnchorLocalRect: CGRect = .zero
    private var lastOverlayBounds: CGRect = .zero
    private(set) var visibleCardLocalRect: CGRect = .zero
    private var cardFrameInSelf: CGRect = .zero

    private let shadowHost: OuterShadowView
    private let glassSurface: DesignTokens.Mat.LiquidGlassSurface
    private let innerRimView = NSView()
    private let foregroundHost = NSView()
    private let qrIconView = NSImageView()
    private let payloadLabel = NSTextField(labelWithString: "")
    private let dividerView = NSView()
    private let copyButton: QRActionButton
    private let openButton: QRActionButton

    private let textFont = NSFont.monospacedSystemFont(ofSize: 12, weight: .medium)
    private var cardIsAboveAnchor = false

    override init(frame frameRect: NSRect) {
        self.shadowHost = OuterShadowView(
            spec: .toolbar,
            margin: Self.shadowPadding,
            cornerRadius: Self.cornerRadius
        )
        self.glassSurface = DesignTokens.Mat.fixedLightCrystalBlur(
            cornerRadius: Self.cornerRadius,
            tintAlpha: 0.16
        )
        self.copyButton = QRActionButton(
            title: "复制",
            symbolName: "doc.on.doc",
            fontWeight: .medium,
            foregroundColor: Self.darkInk,
            normalFill: Self.secondaryFill,
            hoverFill: Self.secondaryHover,
            pressFill: Self.secondaryPress,
            borderColor: Self.secondaryHairline
        )
        self.openButton = QRActionButton(
            title: "打开链接",
            symbolName: "arrow.up.forward.square",
            fontWeight: .semibold,
            foregroundColor: .white,
            normalFill: Self.appleBlue,
            hoverFill: Self.appleBlueHover,
            pressFill: Self.appleBluePress,
            borderColor: nil
        )
        super.init(frame: frameRect)
        appearance = NSAppearance(named: .aqua)
        wantsLayer = true
        layer?.masksToBounds = false
        isHidden = true

        shadowHost.appearance = NSAppearance(named: .aqua)
        addSubview(shadowHost)

        let glassHost = glassSurface.hostView
        glassHost.wantsLayer = true
        addSubview(glassHost)

        innerRimView.wantsLayer = true
        innerRimView.layer?.cornerRadius = Self.cornerRadius
        innerRimView.layer?.cornerCurve = .continuous
        innerRimView.layer?.borderWidth = 0.5
        innerRimView.layer?.borderColor = NSColor.white.withAlphaComponent(0.55).cgColor
        innerRimView.layer?.backgroundColor = NSColor.clear.cgColor
        addSubview(innerRimView)

        foregroundHost.wantsLayer = true
        foregroundHost.appearance = NSAppearance(named: .aqua)
        addSubview(foregroundHost)

        qrIconView.image = NSImage(systemSymbolName: "qrcode.viewfinder", accessibilityDescription: "二维码")?
            .withSymbolConfiguration(.init(pointSize: 13.5, weight: .medium))
        qrIconView.contentTintColor = Self.appleBlue
        qrIconView.imageScaling = .scaleNone
        qrIconView.imageAlignment = .alignCenter
        foregroundHost.addSubview(qrIconView)

        payloadLabel.font = textFont
        payloadLabel.textColor = Self.darkInk
        payloadLabel.isEditable = false
        payloadLabel.isSelectable = false
        payloadLabel.isBezeled = false
        payloadLabel.drawsBackground = false
        payloadLabel.usesSingleLineMode = true
        payloadLabel.maximumNumberOfLines = 1
        payloadLabel.cell?.truncatesLastVisibleLine = true
        foregroundHost.addSubview(payloadLabel)

        dividerView.wantsLayer = true
        dividerView.layer?.backgroundColor = Self.dividerColor.cgColor
        foregroundHost.addSubview(dividerView)

        copyButton.onTap = { [weak self] in
            guard let self, let qr = self.currentQR else { return }
            self.onCopy?(qr)
        }
        openButton.onTap = { [weak self] in
            guard let self,
                  let url = self.currentQR?.openableURL,
                  Self.isSupportedOpenURL(url) else { return }
            self.onOpenURL?(url)
        }
        foregroundHost.addSubview(copyButton)
        foregroundHost.addSubview(openButton)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) 不支持") }

    /// 投影外扩留白区直接穿透给下方 `OverlayView`，仅在可见玻璃卡片区域内响应按钮交互。
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard isShowingCard else { return nil }
        let local = convert(point, from: superview)
        guard cardFrameInSelf.contains(local) else { return nil }
        return super.hitTest(point)
    }

    override func resetCursorRects() {
        guard isShowingCard else { return }
        addCursorRect(cardFrameInSelf, cursor: .arrow)
    }

    /// 展示或更新二维码快捷操作栏（`anchorLocalRect` 与 `overlayBounds` 为 `OverlayView` 本地 Y 向下坐标）。
    func show(
        payload: String,
        anchorLocalRect: CGRect,
        overlayBounds: CGRect,
        animated: Bool
    ) {
        let trimmed = payload.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, overlayBounds.width > 0, overlayBounds.height > 0 else {
            hide()
            return
        }

        let qr = StructuredOCRFormatter.makeQRCode(payload: trimmed)
        guard !qr.payload.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            hide()
            return
        }

        if !isHidden,
           currentQR == qr,
           Self.maxEdgeDelta(anchorLocalRect, lastAnchorLocalRect) < 1.5,
           lastOverlayBounds == overlayBounds {
            return
        }

        let wasHidden = isHidden
        let showOpenButton = Self.isSupportedOpenURL(qr.openableURL)
        let displayText = Self.formatDisplayText(for: qr, stripHTTPPrefix: showOpenButton)

        payloadLabel.stringValue = displayText
        payloadLabel.lineBreakMode = showOpenButton ? .byTruncatingMiddle : .byTruncatingTail
        payloadLabel.toolTip = qr.payload

        let measuredTextW = ceil((displayText as NSString).size(withAttributes: [.font: textFont]).width) + 4
        let copyW = copyButton.intrinsicWidth
        let openW = openButton.intrinsicWidth
        let buttonsBlockW = copyW + (showOpenButton ? (Self.buttonGap + openW) : 0)
        let fixedChromeW = Self.leadingPadding
            + Self.iconSide
            + Self.iconTextGap
            + Self.dividerGap * 2
            + Self.dividerWidth
            + buttonsBlockW
            + Self.trailingPadding
        let availableTextCap = max(Self.minTextWidth, min(Self.maxTextWidth, overlayBounds.width - Self.screenEdgeMargin * 2 - fixedChromeW))
        let textW = min(availableTextCap, max(Self.minTextWidth, measuredTextW))
        let cardW = fixedChromeW + textW
        let cardH = Self.cardHeight

        let maxLeft = max(Self.screenEdgeMargin, overlayBounds.width - cardW - Self.screenEdgeMargin)
        let left = min(max(anchorLocalRect.midX - cardW / 2, Self.screenEdgeMargin), maxLeft)
        var top = anchorLocalRect.maxY + Self.anchorGap
        var placedAbove = false
        if top + cardH > overlayBounds.height - Self.screenEdgeMargin {
            top = max(Self.screenEdgeMargin, anchorLocalRect.minY - Self.aboveBadgeClearance - cardH)
            placedAbove = true
        }

        let nextLocalCardRect = CGRect(
            x: left.rounded(),
            y: top.rounded(),
            width: cardW.rounded(),
            height: cardH
        )
        let pad = Self.shadowPadding
        let rootY = overlayBounds.height - nextLocalCardRect.maxY
        let nextFrame = CGRect(
            x: nextLocalCardRect.minX - pad,
            y: rootY - pad,
            width: nextLocalCardRect.width + pad * 2,
            height: nextLocalCardRect.height + pad * 2
        )

        CATransaction.begin()
        CATransaction.setDisableActions(true)

        currentQR = qr
        lastAnchorLocalRect = anchorLocalRect
        lastOverlayBounds = overlayBounds
        visibleCardLocalRect = nextLocalCardRect
        cardIsAboveAnchor = placedAbove
        cardFrameInSelf = CGRect(
            x: pad,
            y: pad,
            width: nextLocalCardRect.width,
            height: nextLocalCardRect.height
        )

        frame = nextFrame
        shadowHost.frame = bounds
        shadowHost.refreshGeometry()
        glassSurface.hostView.frame = cardFrameInSelf
        innerRimView.frame = cardFrameInSelf
        foregroundHost.frame = cardFrameInSelf

        layoutSubviewsInsideCard(
            width: nextLocalCardRect.width,
            height: nextLocalCardRect.height,
            copyWidth: copyW,
            openWidth: openW,
            showOpenButton: showOpenButton
        )

        if wasHidden {
            copyButton.resetInteractionState()
            openButton.resetInteractionState()
            isHidden = false
            window?.invalidateCursorRects(for: self)
            if animated, !DesignTokens.Motion.reduceMotion, let layer {
                layer.removeAnimation(forKey: Self.fadeAnimKey)
                layer.opacity = 1
                let fade = CABasicAnimation(keyPath: "opacity")
                fade.fromValue = 0
                fade.toValue = 1
                fade.duration = 0.14
                fade.timingFunction = DesignTokens.Motion.easeOutStrong
                layer.add(fade, forKey: Self.fadeAnimKey)
            } else {
                layer?.opacity = 1
            }
        } else {
            window?.invalidateCursorRects(for: self)
        }

        CATransaction.commit()
    }

    func hide() {
        guard !isHidden || currentQR != nil else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer?.removeAnimation(forKey: Self.fadeAnimKey)
        layer?.opacity = 1
        isHidden = true
        currentQR = nil
        lastAnchorLocalRect = .zero
        lastOverlayBounds = .zero
        visibleCardLocalRect = .zero
        cardFrameInSelf = .zero
        cardIsAboveAnchor = false
        copyButton.resetInteractionState()
        openButton.resetInteractionState()
        CATransaction.commit()
    }

    /// 光标是否在可见玻璃卡片范围内（`localPoint` 为 `OverlayView` 本地 Y 向下坐标）
    func isPointOverCard(_ localPoint: CGPoint) -> Bool {
        isShowingCard && visibleCardLocalRect.insetBy(dx: -4, dy: -4).contains(localPoint)
    }

    /// 悬停桥接 / 土狼区判定：覆盖二维码框、快捷操作栏以及两者之间的垂直走廊
    func isPointInInteractionZone(_ localPoint: CGPoint, qrLocalRect: CGRect) -> Bool {
        guard isShowingCard else { return false }
        if isPointOverCard(localPoint) || qrLocalRect.contains(localPoint) {
            return true
        }
        let bridgeMinX = min(qrLocalRect.minX, visibleCardLocalRect.minX) - 6
        let bridgeMaxX = max(qrLocalRect.maxX, visibleCardLocalRect.maxX) + 6
        let bridgeRect: CGRect
        if cardIsAboveAnchor {
            bridgeRect = CGRect(
                x: bridgeMinX,
                y: visibleCardLocalRect.maxY - 2,
                width: max(0, bridgeMaxX - bridgeMinX),
                height: max(0, qrLocalRect.minY - visibleCardLocalRect.maxY + 4)
            )
        } else {
            bridgeRect = CGRect(
                x: bridgeMinX,
                y: qrLocalRect.maxY - 2,
                width: max(0, bridgeMaxX - bridgeMinX),
                height: max(0, visibleCardLocalRect.minY - qrLocalRect.maxY + 4)
            )
        }
        return bridgeRect.contains(localPoint)
    }

    private func layoutSubviewsInsideCard(
        width: CGFloat,
        height: CGFloat,
        copyWidth: CGFloat,
        openWidth: CGFloat,
        showOpenButton: Bool
    ) {
        qrIconView.frame = CGRect(
            x: Self.leadingPadding,
            y: ((height - Self.iconSide) / 2).rounded(),
            width: Self.iconSide,
            height: Self.iconSide
        )

        let btnY = ((height - Self.buttonHeight) / 2).rounded()
        var trailingX = width - Self.trailingPadding
        openButton.isHidden = !showOpenButton
        if showOpenButton {
            let openX = trailingX - openWidth
            openButton.frame = CGRect(x: openX, y: btnY, width: openWidth, height: Self.buttonHeight)
            trailingX = openX - Self.buttonGap
        }
        let copyX = trailingX - copyWidth
        copyButton.frame = CGRect(
            x: copyX,
            y: btnY,
            width: copyWidth,
            height: Self.buttonHeight
        )

        let dividerX = (copyX - Self.dividerGap - Self.dividerWidth).rounded()
        dividerView.frame = CGRect(
            x: dividerX,
            y: ((height - Self.dividerHeight) / 2).rounded(),
            width: Self.dividerWidth,
            height: Self.dividerHeight
        )

        let labelX = Self.leadingPadding + Self.iconSide + Self.iconTextGap
        payloadLabel.sizeToFit()
        let labelH = ceil(payloadLabel.frame.height)
        payloadLabel.frame = CGRect(
            x: labelX,
            y: ((height - labelH) / 2).rounded(),
            width: max(24, dividerX - Self.dividerGap - labelX),
            height: labelH
        )
    }

    private static func isSupportedOpenURL(_ url: URL?) -> Bool {
        guard let scheme = url?.scheme?.lowercased() else { return false }
        return openableSchemes.contains(scheme)
    }

    private static func formatDisplayText(for qr: DetectedQRCode, stripHTTPPrefix: Bool) -> String {
        let trimmed = qr.payload.trimmingCharacters(in: .whitespacesAndNewlines)
        guard stripHTTPPrefix else { return trimmed }
        let lower = trimmed.lowercased()
        if lower.hasPrefix("https://") {
            return String(trimmed.dropFirst(8))
        }
        if lower.hasPrefix("http://") {
            return String(trimmed.dropFirst(7))
        }
        return trimmed
    }

    private static func maxEdgeDelta(_ a: CGRect, _ b: CGRect) -> CGFloat {
        max(
            abs(a.minX - b.minX),
            max(abs(a.minY - b.minY), max(abs(a.maxX - b.maxX), abs(a.maxY - b.maxY)))
        )
    }
}

/// 轻量自绘圆角操作按钮（零 AutoLayout，恒定 `.aqua` 高对比前景 + 瞬时 hover/press 反馈）
@MainActor
private final class QRActionButton: NSView {
    private static let cornerRadius: CGFloat = 7
    private static let horizontalInset: CGFloat = 9
    private static let symbolSize: CGFloat = 12.5
    private static let iconTitleGap: CGFloat = 4
    private static let titleFontSize: CGFloat = 12

    var onTap: (() -> Void)?
    let intrinsicWidth: CGFloat

    private let normalFill: NSColor
    private let hoverFill: NSColor
    private let pressFill: NSColor
    private let iconView = NSImageView()
    private let titleLabel = NSTextField(labelWithString: "")
    private var trackingAreaRef: NSTrackingArea?
    private var isHovered = false
    private var isPressed = false

    init(
        title: String,
        symbolName: String,
        fontWeight: NSFont.Weight,
        foregroundColor: NSColor,
        normalFill: NSColor,
        hoverFill: NSColor,
        pressFill: NSColor,
        borderColor: NSColor?
    ) {
        self.normalFill = normalFill
        self.hoverFill = hoverFill
        self.pressFill = pressFill

        let font = NSFont.systemFont(ofSize: Self.titleFontSize, weight: fontWeight)
        titleLabel.stringValue = title
        titleLabel.font = font
        titleLabel.textColor = foregroundColor
        titleLabel.isEditable = false
        titleLabel.isSelectable = false
        titleLabel.isBezeled = false
        titleLabel.drawsBackground = false
        titleLabel.usesSingleLineMode = true
        titleLabel.maximumNumberOfLines = 1
        titleLabel.lineBreakMode = .byClipping
        titleLabel.sizeToFit()
        let titleW = ceil(titleLabel.frame.width) + 2
        self.intrinsicWidth = ceil(Self.horizontalInset * 2 + Self.symbolSize + Self.iconTitleGap + titleW)

        super.init(frame: .zero)
        appearance = NSAppearance(named: .aqua)
        wantsLayer = true
        layer?.cornerRadius = Self.cornerRadius
        layer?.cornerCurve = .continuous
        layer?.backgroundColor = normalFill.cgColor
        if let borderColor {
            layer?.borderWidth = 0.5
            layer?.borderColor = borderColor.cgColor
        }

        iconView.image = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 11, weight: fontWeight))
        iconView.contentTintColor = foregroundColor
        iconView.imageScaling = .scaleNone
        iconView.imageAlignment = .alignCenter
        addSubview(iconView)
        addSubview(titleLabel)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) 不支持") }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func layout() {
        super.layout()
        let contentH = Self.symbolSize
        iconView.frame = CGRect(
            x: Self.horizontalInset,
            y: ((bounds.height - contentH) / 2).rounded(),
            width: Self.symbolSize,
            height: contentH
        )
        let labelX = Self.horizontalInset + Self.symbolSize + Self.iconTitleGap
        let labelH = ceil(titleLabel.frame.height)
        titleLabel.frame = CGRect(
            x: labelX,
            y: ((bounds.height - labelH) / 2).rounded(),
            width: max(0, ceil(bounds.width - labelX - Self.horizontalInset + 2)),
            height: labelH
        )
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingAreaRef {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingAreaRef = area
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .pointingHand)
    }

    override func mouseEntered(with event: NSEvent) {
        isHovered = true
        updateFillColor()
        NSCursor.pointingHand.set()
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        isPressed = false
        updateFillColor()
        NSCursor.arrow.set()
    }

    override func mouseDown(with event: NSEvent) {
        isPressed = true
        updateFillColor()
    }

    override func mouseUp(with event: NSEvent) {
        let inside = bounds.contains(convert(event.locationInWindow, from: nil))
        isPressed = false
        updateFillColor()
        if inside {
            onTap?()
        }
    }

    func resetInteractionState() {
        isHovered = false
        isPressed = false
        updateFillColor()
    }

    private func updateFillColor() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if isPressed {
            layer?.backgroundColor = pressFill.cgColor
        } else if isHovered {
            layer?.backgroundColor = hoverFill.cgColor
        } else {
            layer?.backgroundColor = normalFill.cgColor
        }
        CATransaction.commit()
    }
}
