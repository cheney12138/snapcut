import AppKit
import Carbon.HIToolbox
import CoreGraphics
import QuartzCore

/// 纯 GPU 选区遮罩与悬停/拖拽框线视图（4 块纯色 CALayer 蒙层 + 4 块静态缓存圆角楔形 + 1 个纯 CALayer 边框，WindowServer Render-Server 120Hz 硬件插值）
@MainActor
final class OverlaySelectionChromeView: NSView {
    nonisolated static let morphDuration: CFTimeInterval = 0.16
    nonisolated static let fadeDuration: CFTimeInterval = 0.14
    static let morphTimingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)
    static let morphFrameRateRange = CAFrameRateRange(minimum: 80, maximum: 120, preferred: 120)

    private static let morphPosKey = "morph.pos"
    private static let morphBoundsKey = "morph.bounds"
    private static let morphRadiusKey = "morph.radius"
    private static let morphOpacityKey = "morph.opacity"

    private struct CornerWedgeKey: Hashable {
        let radiusPx: Int
        let alphaMilli: Int
    }

    private struct CornerWedgeSet {
        let tl: CGImage
        let tr: CGImage
        let bl: CGImage
        let br: CGImage
    }

    private static var cornerWedgeCache: [CornerWedgeKey: CornerWedgeSet] = [:]
    private static let maxCachedWedgeSets = 32

    private static func makeDisabledActions() -> [String: CAAction] {
        let null = NSNull()
        return [
            "position": null,
            "bounds": null,
            "frame": null,
            "hidden": null,
            "contents": null,
            "backgroundColor": null,
            "borderColor": null,
            "borderWidth": null,
            "cornerRadius": null,
            "opacity": null,
        ]
    }

    private let scrimTop = CALayer()
    private let scrimBottom = CALayer()
    private let scrimLeft = CALayer()
    private let scrimRight = CALayer()

    private let cornerTL = CALayer()
    private let cornerTR = CALayer()
    private let cornerBL = CALayer()
    private let cornerBR = CALayer()

    private let borderLayer = CALayer()

    private var lastDimAlpha: CGFloat = -1
    private var cachedScrimCGColor: CGColor?
    private var isShowingFullScrim = false
    private var hasActiveCutout = false
    private var lastCutoutRectYUp: CGRect = .zero
    private var lastRadiusPx: Int = -1
    private var lastAlphaMilli: Int = -1
    private var lastCornerScale: CGFloat = -1

    /// 当前正在屏幕上呈现的镂空选区矩形（Y 向下；读取 Render-Server presentation layer）
    var currentVisualCutoutRectYDown: CGRect? {
        guard hasActiveCutout, !isHidden, !borderLayer.isHidden else { return nil }
        let frameYUp = borderLayer.presentation()?.frame ?? borderLayer.frame
        guard !frameYUp.isNull, !frameYUp.isEmpty else { return nil }
        return CGRect(
            x: frameYUp.minX,
            y: bounds.height - frameYUp.maxY,
            width: frameYUp.width,
            height: frameYUp.height
        )
    }

    override var isFlipped: Bool { false }
    override var wantsUpdateLayer: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func updateLayer() {}

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.masksToBounds = false

        let actions = Self.makeDisabledActions()
        let scrimLayers = [scrimTop, scrimBottom, scrimLeft, scrimRight]
        for sub in scrimLayers {
            sub.actions = actions
            sub.isHidden = true
            layer?.addSublayer(sub)
        }

        let cornerLayers = [cornerTL, cornerTR, cornerBL, cornerBR]
        for sub in cornerLayers {
            sub.actions = actions
            sub.contentsGravity = .resize
            sub.isHidden = true
            layer?.addSublayer(sub)
        }

        borderLayer.actions = actions
        borderLayer.backgroundColor = nil
        borderLayer.borderColor = nil
        borderLayer.borderWidth = 1.5
        borderLayer.cornerCurve = .circular
        borderLayer.isHidden = true
        layer?.addSublayer(borderLayer)

        isHidden = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) 不支持") }

    private var currentScale: CGFloat {
        window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
    }

    private func snap(_ v: CGFloat, scale: CGFloat) -> CGFloat {
        (v * scale).rounded() / scale
    }

    private func toYUp(_ rectYDown: CGRect) -> CGRect {
        CGRect(
            x: rectYDown.minX,
            y: bounds.height - rectYDown.maxY,
            width: rectYDown.width,
            height: rectYDown.height
        )
    }

    private func scrimCGColor(for dimAlpha: CGFloat) -> CGColor {
        if let cached = cachedScrimCGColor, dimAlpha == lastDimAlpha {
            return cached
        }
        let color = CGColor(srgbRed: 0, green: 0, blue: 0, alpha: dimAlpha)
        lastDimAlpha = dimAlpha
        cachedScrimCGColor = color
        return color
    }

    private func setLayerGeometry(_ layer: CALayer, rect: CGRect) {
        layer.bounds = CGRect(origin: .zero, size: rect.size)
        layer.position = CGPoint(x: rect.midX, y: rect.midY)
    }

    private func makeMorphAnimation(
        keyPath: String,
        from: Any,
        to: Any,
        duration: CFTimeInterval
    ) -> CABasicAnimation {
        let anim = CABasicAnimation(keyPath: keyPath)
        anim.fromValue = from
        anim.toValue = to
        anim.duration = duration
        anim.timingFunction = Self.morphTimingFunction
        anim.preferredFrameRateRange = Self.morphFrameRateRange
        return anim
    }

    private func animateGeometry(
        _ layer: CALayer,
        fromPos: CGPoint,
        fromBounds: CGRect,
        duration: CFTimeInterval
    ) {
        if fromPos != layer.position {
            layer.add(
                makeMorphAnimation(keyPath: "position", from: fromPos, to: layer.position, duration: duration),
                forKey: Self.morphPosKey
            )
        } else {
            layer.removeAnimation(forKey: Self.morphPosKey)
        }
        if fromBounds != layer.bounds {
            layer.add(
                makeMorphAnimation(keyPath: "bounds", from: fromBounds, to: layer.bounds, duration: duration),
                forKey: Self.morphBoundsKey
            )
        } else {
            layer.removeAnimation(forKey: Self.morphBoundsKey)
        }
    }

    private func removeAllSublayerAnimations() {
        scrimTop.removeAllAnimations()
        scrimBottom.removeAllAnimations()
        scrimLeft.removeAllAnimations()
        scrimRight.removeAllAnimations()
        cornerTL.removeAllAnimations()
        cornerTR.removeAllAnimations()
        cornerBL.removeAllAnimations()
        cornerBR.removeAllAnimations()
        borderLayer.removeAllAnimations()
    }

    private func hideCorners() {
        cornerTL.removeAllAnimations()
        cornerTR.removeAllAnimations()
        cornerBL.removeAllAnimations()
        cornerBR.removeAllAnimations()
        cornerTL.isHidden = true
        cornerTR.isHidden = true
        cornerBL.isHidden = true
        cornerBR.isHidden = true
    }

    private func showFullScrimOnly() {
        isShowingFullScrim = true
        hasActiveCutout = false
        lastCutoutRectYUp = .zero
        removeAllSublayerAnimations()
        setLayerGeometry(scrimTop, rect: bounds)
        scrimTop.isHidden = false
        scrimBottom.isHidden = true
        scrimLeft.isHidden = true
        scrimRight.isHidden = true
        hideCorners()
    }

    /// 镂空模式下始终保持 4 块蒙层可见（贴边厚度为 0），保证贴边 ↔ 非贴边动画无缝生长/收缩
    private func layoutScrimAround(x0: CGFloat, x1: CGFloat, y0: CGFloat, y1: CGFloat) {
        isShowingFullScrim = false
        let width = bounds.width
        let height = bounds.height
        let ch = max(0, y1 - y0)
        setLayerGeometry(scrimTop, rect: CGRect(x: 0, y: y1, width: width, height: max(0, height - y1)))
        setLayerGeometry(scrimBottom, rect: CGRect(x: 0, y: 0, width: width, height: max(0, y0)))
        setLayerGeometry(scrimLeft, rect: CGRect(x: 0, y: y0, width: max(0, x0), height: ch))
        setLayerGeometry(scrimRight, rect: CGRect(x: x1, y: y0, width: max(0, width - x1), height: ch))
        scrimTop.isHidden = false
        scrimBottom.isHidden = false
        scrimLeft.isHidden = false
        scrimRight.isHidden = false
    }

    private static func makeCornerWedge(
        radiusPx: Int,
        scrimColor: CGColor,
        circleCenter: CGPoint,
        colorSpace: CGColorSpace
    ) -> CGImage? {
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue
        guard let ctx = CGContext(
            data: nil,
            width: radiusPx,
            height: radiusPx,
            bitsPerComponent: 8,
            bytesPerRow: radiusPx * 4,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else {
            return nil
        }
        let rF = CGFloat(radiusPx)
        ctx.setAllowsAntialiasing(true)
        ctx.setShouldAntialias(true)
        ctx.setFillColor(scrimColor)
        ctx.fill(CGRect(x: 0, y: 0, width: rF, height: rF))
        ctx.setBlendMode(.clear)
        ctx.fillEllipse(in: CGRect(x: circleCenter.x - rF, y: circleCenter.y - rF, width: rF * 2, height: rF * 2))
        return ctx.makeImage()
    }

    private static func cornerWedges(radiusPx: Int, alphaMilli: Int) -> CornerWedgeSet? {
        guard radiusPx > 0 else { return nil }
        let key = CornerWedgeKey(radiusPx: radiusPx, alphaMilli: alphaMilli)
        if let cached = cornerWedgeCache[key] {
            return cached
        }
        if cornerWedgeCache.count >= maxCachedWedgeSets {
            cornerWedgeCache.removeAll(keepingCapacity: true)
        }
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let scrimColor = CGColor(srgbRed: 0, green: 0, blue: 0, alpha: CGFloat(alphaMilli) / 1000.0)
        let rF = CGFloat(radiusPx)
        guard let tl = makeCornerWedge(radiusPx: radiusPx, scrimColor: scrimColor, circleCenter: CGPoint(x: rF, y: 0), colorSpace: colorSpace),
              let tr = makeCornerWedge(radiusPx: radiusPx, scrimColor: scrimColor, circleCenter: CGPoint(x: 0, y: 0), colorSpace: colorSpace),
              let bl = makeCornerWedge(radiusPx: radiusPx, scrimColor: scrimColor, circleCenter: CGPoint(x: rF, y: rF), colorSpace: colorSpace),
              let br = makeCornerWedge(radiusPx: radiusPx, scrimColor: scrimColor, circleCenter: CGPoint(x: 0, y: rF), colorSpace: colorSpace) else {
            return nil
        }
        let set = CornerWedgeSet(tl: tl, tr: tr, bl: bl, br: br)
        cornerWedgeCache[key] = set
        return set
    }

    override func layout() {
        super.layout()
        guard isShowingFullScrim else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        scrimTop.frame = bounds
        CATransaction.commit()
    }

    func showHover(
        dimAlpha: CGFloat,
        cutoutRect: CGRect?,
        cornerRadius: CGFloat,
        fillColor: CGColor?,
        strokeColor: CGColor?,
        strokeWidth: CGFloat,
        animated: Bool = true,
        morphDuration: CFTimeInterval = OverlaySelectionChromeView.morphDuration,
        fadeDuration: CFTimeInterval = OverlaySelectionChromeView.fadeDuration
    ) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }

        let prevDim = lastDimAlpha
        let scrimColor = scrimCGColor(for: dimAlpha)
        if scrimTop.backgroundColor == nil || prevDim != dimAlpha {
            scrimTop.backgroundColor = scrimColor
            scrimBottom.backgroundColor = scrimColor
            scrimLeft.backgroundColor = scrimColor
            scrimRight.backgroundColor = scrimColor
        }
        isHidden = false

        guard let cutout = cutoutRect, cutout.width > 0, cutout.height > 0 else {
            showFullScrimOnly()
            borderLayer.isHidden = true
            return
        }

        let scale = currentScale
        let clamped = toYUp(cutout).intersection(bounds)
        guard !clamped.isNull, !clamped.isEmpty else {
            showFullScrimOnly()
            borderLayer.isHidden = true
            return
        }

        let width = bounds.width
        let height = bounds.height
        let x0 = min(max(0, snap(clamped.minX, scale: scale)), width)
        let x1 = min(max(x0, snap(clamped.maxX, scale: scale)), width)
        let y0 = min(max(0, snap(clamped.minY, scale: scale)), height)
        let y1 = min(max(y0, snap(clamped.maxY, scale: scale)), height)
        let cw = x1 - x0
        let ch = y1 - y0
        guard cw > 0, ch > 0 else {
            showFullScrimOnly()
            borderLayer.isHidden = true
            return
        }

        let targetRectYUp = CGRect(x: x0, y: y0, width: cw, height: ch)
        let r = floor(min(max(0, cornerRadius), min(cw, ch) * 0.5) * scale) / scale
        let radiusPx = Int((r * scale).rounded())
        let alphaMilli = Int((dimAlpha * 1000).rounded())

        if animated && hasActiveCutout && targetRectYUp == lastCutoutRectYUp && radiusPx == lastRadiusPx && alphaMilli == lastAlphaMilli && scale == lastCornerScale {
            borderLayer.backgroundColor = fillColor
            borderLayer.borderColor = strokeColor
            borderLayer.borderWidth = strokeWidth
            borderLayer.isHidden = (strokeWidth <= 0 && fillColor == nil)
            return
        }

        let scrimLayers = [scrimTop, scrimBottom, scrimLeft, scrimRight]
        let cornerLayers = [cornerTL, cornerTR, cornerBL, cornerBR]
        let shouldMorph = animated && hasActiveCutout

        // Case A 采样 live on-screen presentation 状态（必须在修改 model 属性之前）
        let prevScrimPos = shouldMorph ? scrimLayers.map { $0.presentation()?.position ?? $0.position } : []
        let prevScrimBounds = shouldMorph ? scrimLayers.map { $0.presentation()?.bounds ?? $0.bounds } : []
        let prevBorderPos = shouldMorph ? (borderLayer.presentation()?.position ?? borderLayer.position) : .zero
        let prevBorderBounds = shouldMorph ? (borderLayer.presentation()?.bounds ?? borderLayer.bounds) : .zero
        let prevBorderRadius = shouldMorph ? (borderLayer.presentation()?.cornerRadius ?? borderLayer.cornerRadius) : 0
        let prevBorderOpacity = shouldMorph ? (borderLayer.presentation()?.opacity ?? borderLayer.opacity) : 1
        let prevCornerPos = shouldMorph ? cornerLayers.map { $0.presentation()?.position ?? $0.position } : []
        let prevCornerBounds = shouldMorph ? cornerLayers.map { $0.presentation()?.bounds ?? $0.bounds } : []
        let prevCornerVisible = shouldMorph ? cornerLayers.map { !$0.isHidden } : []
        let prevCornerOpacity = shouldMorph ? cornerLayers.map { $0.presentation()?.opacity ?? $0.opacity } : []

        if !shouldMorph {
            removeAllSublayerAnimations()
        }

        layoutScrimAround(x0: x0, x1: x1, y0: y0, y1: y1)

        if radiusPx > 0, let wedges = Self.cornerWedges(radiusPx: radiusPx, alphaMilli: alphaMilli) {
            if radiusPx != lastRadiusPx || alphaMilli != lastAlphaMilli || scale != lastCornerScale {
                cornerTL.contents = wedges.tl
                cornerTR.contents = wedges.tr
                cornerBL.contents = wedges.bl
                cornerBR.contents = wedges.br
                cornerTL.contentsScale = scale
                cornerTR.contentsScale = scale
                cornerBL.contentsScale = scale
                cornerBR.contentsScale = scale
                lastRadiusPx = radiusPx
                lastAlphaMilli = alphaMilli
                lastCornerScale = scale
            }
            let targetCornerFrames = [
                CGRect(x: x0, y: y1 - r, width: r, height: r),
                CGRect(x: x1 - r, y: y1 - r, width: r, height: r),
                CGRect(x: x0, y: y0, width: r, height: r),
                CGRect(x: x1 - r, y: y0, width: r, height: r),
            ]
            for i in 0..<4 {
                setLayerGeometry(cornerLayers[i], rect: targetCornerFrames[i])
                cornerLayers[i].opacity = 1
                cornerLayers[i].isHidden = false
            }
            if shouldMorph {
                let bx0 = prevBorderPos.x - prevBorderBounds.width * 0.5
                let bx1 = prevBorderPos.x + prevBorderBounds.width * 0.5
                let by0 = prevBorderPos.y - prevBorderBounds.height * 0.5
                let by1 = prevBorderPos.y + prevBorderBounds.height * 0.5
                let fallbackStartPos = [
                    CGPoint(x: bx0 + r * 0.5, y: by1 - r * 0.5),
                    CGPoint(x: bx1 - r * 0.5, y: by1 - r * 0.5),
                    CGPoint(x: bx0 + r * 0.5, y: by0 + r * 0.5),
                    CGPoint(x: bx1 - r * 0.5, y: by0 + r * 0.5),
                ]
                for i in 0..<4 {
                    if prevCornerVisible[i] {
                        animateGeometry(cornerLayers[i], fromPos: prevCornerPos[i], fromBounds: prevCornerBounds[i], duration: morphDuration)
                        if prevCornerOpacity[i] < 0.99 {
                            cornerLayers[i].add(
                                makeMorphAnimation(keyPath: "opacity", from: prevCornerOpacity[i], to: Float(1), duration: morphDuration),
                                forKey: Self.morphOpacityKey
                            )
                        } else {
                            cornerLayers[i].removeAnimation(forKey: Self.morphOpacityKey)
                        }
                    } else {
                        animateGeometry(cornerLayers[i], fromPos: fallbackStartPos[i], fromBounds: cornerLayers[i].bounds, duration: morphDuration)
                        cornerLayers[i].add(
                            makeMorphAnimation(keyPath: "opacity", from: Float(0), to: Float(1), duration: morphDuration),
                            forKey: Self.morphOpacityKey
                        )
                    }
                }
            }
        } else {
            hideCorners()
        }

        setLayerGeometry(borderLayer, rect: targetRectYUp)
        borderLayer.cornerRadius = r
        borderLayer.cornerCurve = .circular
        borderLayer.backgroundColor = fillColor
        borderLayer.borderColor = strokeColor
        borderLayer.borderWidth = strokeWidth
        borderLayer.opacity = 1
        borderLayer.isHidden = (strokeWidth <= 0 && fillColor == nil)

        if shouldMorph {
            for i in 0..<4 {
                animateGeometry(scrimLayers[i], fromPos: prevScrimPos[i], fromBounds: prevScrimBounds[i], duration: morphDuration)
            }
            animateGeometry(borderLayer, fromPos: prevBorderPos, fromBounds: prevBorderBounds, duration: morphDuration)
            if prevBorderRadius != r {
                borderLayer.add(
                    makeMorphAnimation(keyPath: "cornerRadius", from: prevBorderRadius, to: r, duration: morphDuration),
                    forKey: Self.morphRadiusKey
                )
            } else {
                borderLayer.removeAnimation(forKey: Self.morphRadiusKey)
            }
            if prevBorderOpacity < 0.99 {
                borderLayer.add(
                    makeMorphAnimation(keyPath: "opacity", from: prevBorderOpacity, to: Float(1), duration: fadeDuration),
                    forKey: Self.morphOpacityKey
                )
            } else {
                borderLayer.removeAnimation(forKey: Self.morphOpacityKey)
            }
        } else if animated {
            borderLayer.add(
                makeMorphAnimation(keyPath: "opacity", from: Float(0), to: Float(1), duration: fadeDuration),
                forKey: Self.morphOpacityKey
            )
        }

        hasActiveCutout = true
        lastCutoutRectYUp = targetRectYUp
    }

    func showDragging(dimAlpha: CGFloat, selectionRect: CGRect, borderWidth: CGFloat) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }

        removeAllSublayerAnimations()
        hasActiveCutout = false
        lastCutoutRectYUp = .zero

        isHidden = false
        let prevDim = lastDimAlpha
        let scrimColor = scrimCGColor(for: dimAlpha)
        if scrimTop.backgroundColor == nil || prevDim != dimAlpha {
            scrimTop.backgroundColor = scrimColor
            scrimBottom.backgroundColor = scrimColor
            scrimLeft.backgroundColor = scrimColor
            scrimRight.backgroundColor = scrimColor
        }
        hideCorners()

        guard selectionRect.width > 0 || selectionRect.height > 0 else {
            showFullScrimOnly()
            borderLayer.isHidden = true
            return
        }

        let scale = currentScale
        let caRect = toYUp(selectionRect)
        let width = bounds.width
        let height = bounds.height
        let x0 = min(max(0, snap(caRect.minX, scale: scale)), width)
        let x1 = min(max(x0, snap(caRect.maxX, scale: scale)), width)
        let y0 = min(max(0, snap(caRect.minY, scale: scale)), height)
        let y1 = min(max(y0, snap(caRect.maxY, scale: scale)), height)
        let cw = x1 - x0
        let ch = y1 - y0

        if cw > 0, ch > 0 {
            layoutScrimAround(x0: x0, x1: x1, y0: y0, y1: y1)
            setLayerGeometry(borderLayer, rect: CGRect(x: x0, y: y0, width: cw, height: ch))
        } else {
            showFullScrimOnly()
            setLayerGeometry(borderLayer, rect: CGRect(x: x0, y: y0, width: max(cw, borderWidth), height: max(ch, borderWidth)))
        }

        borderLayer.cornerRadius = 0
        borderLayer.backgroundColor = nil
        borderLayer.borderColor = NSColor.white.cgColor
        borderLayer.borderWidth = borderWidth
        borderLayer.opacity = 1
        borderLayer.isHidden = false
    }

    func hide() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        removeAllSublayerAnimations()
        hasActiveCutout = false
        lastCutoutRectYUp = .zero
        isShowingFullScrim = false
        scrimTop.isHidden = true
        scrimBottom.isHidden = true
        scrimLeft.isHidden = true
        scrimRight.isHidden = true
        hideCorners()
        borderLayer.isHidden = true
        isHidden = true
        CATransaction.commit()
    }
}

/// 独立轻量选区角标视图（尺寸不变时纯 GPU 移动图层，零 draw(_:) 与零全屏 OverlayView 脏区污染）
@MainActor
final class OverlaySelectionBadgeView: NSView {
    static let shadowPadding: CGFloat = 16

    private(set) var currentText: String?
    private var currentIsHover: Bool = true
    private var shownText: String = ""
    private var pillSize: CGSize = .zero

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    private static let morphPosKey = "morph.pos"

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.contentsFormat = .RGBA8Uint
        layer?.masksToBounds = false
        layer?.shadowColor = NSColor.black.cgColor
        layer?.shadowOpacity = 0.28
        layer?.shadowRadius = 4
        layer?.shadowOffset = CGSize(width: 0, height: 2)
        isHidden = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) 不支持") }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        layer?.contentsFormat = .RGBA8Uint
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        layer?.contentsFormat = .RGBA8Uint
    }

    func update(
        text: String?,
        anchorRect: CGRect,
        isHoverBadge: Bool,
        overlayBounds: CGRect,
        scale: CGFloat,
        animated: Bool = false,
        morphDuration: CFTimeInterval = OverlaySelectionChromeView.morphDuration
    ) {
        guard let text, !text.isEmpty else {
            hide()
            return
        }

        var sizeChanged = false
        if currentText != text || currentIsHover != isHoverBadge {
            currentText = text
            currentIsHover = isHoverBadge
            let prevSize = pillSize
            if isHoverBadge {
                let maxChars = 42
                shownText = text.count > maxChars ? String(text.prefix(maxChars)) + "…" : text
                let textSize = (shownText as NSString).size(withAttributes: OverlayView.windowBadgeAttrs)
                let padH: CGFloat = 9
                pillSize = CGSize(width: ceil(textSize.width + padH * 2), height: 22)
            } else {
                shownText = text
                let textSize = (shownText as NSString).size(withAttributes: OverlayView.sizeBadgeAttrs)
                let padH: CGFloat = 8
                pillSize = CGSize(width: ceil(textSize.width + padH * 2), height: 22)
            }
            sizeChanged = (pillSize != prevSize)
            needsDisplay = true
        }

        let x: CGFloat
        var y: CGFloat
        if isHoverBadge {
            x = min(max(anchorRect.minX + 10, 8), max(8, overlayBounds.width - pillSize.width - 8))
            y = min(max(anchorRect.minY + 10, 4), max(4, overlayBounds.height - pillSize.height - 4))
        } else {
            var computedX = anchorRect.maxX - pillSize.width
            y = min(anchorRect.maxY + 8, overlayBounds.height - pillSize.height - 4)
            if y + pillSize.height > overlayBounds.height {
                y = anchorRect.minY - pillSize.height - 8
            }
            y = max(4, y)
            computedX = max(4, computedX)
            x = computedX
        }

        let effectiveScale = scale > 0 ? scale : 2.0
        let viewSize = CGSize(
            width: pillSize.width + Self.shadowPadding * 2,
            height: pillSize.height + Self.shadowPadding * 2
        )
        let viewX = ((x - Self.shadowPadding) * effectiveScale).rounded() / effectiveScale
        let viewYDown = ((y - Self.shadowPadding) * effectiveScale).rounded() / effectiveScale
        let frameYUp = CGRect(
            x: viewX,
            y: overlayBounds.height - (viewYDown + viewSize.height),
            width: viewSize.width,
            height: viewSize.height
        )

        let wasVisible = !isHidden
        let oldPos = layer?.presentation()?.position ?? layer?.position

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if sizeChanged {
            let badgeRect = CGRect(
                x: Self.shadowPadding,
                y: Self.shadowPadding,
                width: pillSize.width,
                height: pillSize.height
            )
            layer?.shadowPath = CGPath(roundedRect: badgeRect, cornerWidth: 6, cornerHeight: 6, transform: nil)
        }
        let frameChanged = (frame != frameYUp)
        if frameChanged {
            frame = frameYUp
        }
        isHidden = false
        if animated && wasVisible {
            if frameChanged, let layer, let oldPos, oldPos != layer.position {
                let anim = CABasicAnimation(keyPath: "position")
                anim.fromValue = oldPos
                anim.toValue = layer.position
                anim.duration = morphDuration
                anim.timingFunction = OverlaySelectionChromeView.morphTimingFunction
                anim.preferredFrameRateRange = OverlaySelectionChromeView.morphFrameRateRange
                layer.add(anim, forKey: Self.morphPosKey)
            }
        } else {
            layer?.removeAnimation(forKey: Self.morphPosKey)
        }
        CATransaction.commit()
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let clearRect = dirtyRect.intersection(bounds)
        if !clearRect.isNull, !clearRect.isEmpty {
            ctx.clear(clearRect)
        }
        guard pillSize.width > 0, pillSize.height > 0, !shownText.isEmpty else { return }

        let badgeRect = CGRect(
            x: Self.shadowPadding,
            y: Self.shadowPadding,
            width: pillSize.width,
            height: pillSize.height
        )
        let path = CGPath(roundedRect: badgeRect, cornerWidth: 6, cornerHeight: 6, transform: nil)
        ctx.setFillColor(NSColor(srgbRed: 24 / 255.0, green: 24 / 255.0, blue: 28 / 255.0, alpha: 0.78).cgColor)
        ctx.addPath(path)
        ctx.fillPath()

        ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.16).cgColor)
        ctx.setLineWidth(0.5)
        ctx.addPath(path)
        ctx.strokePath()

        let attrs = currentIsHover ? OverlayView.windowBadgeAttrs : OverlayView.sizeBadgeAttrs
        let padH: CGFloat = currentIsHover ? 9 : 8
        let textSize = (shownText as NSString).size(withAttributes: attrs)
        (shownText as NSString).draw(
            at: CGPoint(x: badgeRect.minX + padH, y: badgeRect.minY + (pillSize.height - textSize.height) / 2),
            withAttributes: attrs
        )
    }

    func hide(shrink: Bool = false) {
        if isHidden && !shrink && currentText == nil {
            return
        }
        currentText = nil
        shownText = ""
        pillSize = .zero
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer?.removeAllAnimations()
        layer?.shadowPath = nil
        isHidden = true
        if shrink {
            frame = CGRect(x: 0, y: 0, width: 1, height: 1)
        }
        CATransaction.commit()
    }
}

/// 独立轻量放大镜视图（仅 ~284×236pt 独立帧缓冲，彻底避免与全屏 OverlayView 合并成 30.8MB CPU 重绘）
@MainActor
final class OverlayMagnifierView: NSView {
    static let shadowPadding: CGFloat = 16

    private struct RenderState {
        let sampler: FrozenSampler
        let cursorLocal: CGPoint
        let overlayBounds: CGRect
        let imageSize: CGSize
        let screenPoints: CGSize
        let globalOrigin: CGPoint
        let format: ColorCopyFormat
        let recentColors: [ColorHistoryEntry]
        let viewOriginInOverlay: CGPoint
    }

    private var renderState: RenderState?
    private var lastDrawnPX: Int = -1
    private var lastDrawnPY: Int = -1
    private var lastDrawnFormat: ColorCopyFormat?
    private var lastDrawnRecentColors: [ColorHistoryEntry] = []
    private var lastDrawnSamplerID: UUID?
    private var lastCardSize: CGSize = .zero
    private var lastCardOriginInView: CGPoint = .zero
    private var lastImageSize: CGSize = .zero

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.contentsFormat = .RGBA8Uint
        layer?.masksToBounds = false
        layer?.shadowColor = NSColor.black.cgColor
        layer?.shadowOpacity = 0.32
        layer?.shadowRadius = 4
        layer?.shadowOffset = CGSize(width: 0, height: 2)
        isHidden = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) 不支持") }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        layer?.contentsFormat = .RGBA8Uint
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        layer?.contentsFormat = .RGBA8Uint
    }

    func update(
        sampler: FrozenSampler,
        cursorLocal: CGPoint,
        overlayBounds: CGRect,
        imageSize: CGSize,
        screenPoints: CGSize,
        globalOrigin: CGPoint,
        format: ColorCopyFormat,
        recentColors: [ColorHistoryEntry]
    ) {
        guard imageSize.width > 0, imageSize.height > 0,
              overlayBounds.width > 0, overlayBounds.height > 0 else {
            hide()
            return
        }
        let px = Int(cursorLocal.x / overlayBounds.width * imageSize.width)
        let py = Int(cursorLocal.y / overlayBounds.height * imageSize.height)
        guard px >= 0, px < sampler.width, py >= 0, py < sampler.height else {
            hide()
            return
        }

        let cardRect = MagnifierPainter.cardFrame(
            cursorLocal: cursorLocal,
            bounds: overlayBounds,
            format: format,
            screenPoints: screenPoints,
            recentColorCount: min(recentColors.count, 5)
        )
        let viewRectYDown = cardRect
            .insetBy(dx: -Self.shadowPadding, dy: -Self.shadowPadding)
            .intersection(overlayBounds)
        guard !viewRectYDown.isNull, viewRectYDown.width >= 1, viewRectYDown.height >= 1 else {
            hide()
            return
        }

        let effectiveScale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
        let snappedX = (viewRectYDown.minX * effectiveScale).rounded() / effectiveScale
        let snappedYDownMin = (viewRectYDown.minY * effectiveScale).rounded() / effectiveScale
        let frameYUp = CGRect(
            x: snappedX,
            y: overlayBounds.height - (snappedYDownMin + viewRectYDown.height),
            width: viewRectYDown.width,
            height: viewRectYDown.height
        )
        let cardInView = CGRect(
            x: cardRect.minX - viewRectYDown.minX,
            y: cardRect.minY - viewRectYDown.minY,
            width: cardRect.width,
            height: cardRect.height
        )

        let cardRectChanged = (cardRect.size != lastCardSize || cardInView.origin != lastCardOriginInView)
        let contentChanged = px != lastDrawnPX
            || py != lastDrawnPY
            || format != lastDrawnFormat
            || recentColors != lastDrawnRecentColors
            || sampler.id != lastDrawnSamplerID
            || cardRect.size != lastCardSize
            || imageSize != lastImageSize

        if contentChanged || cardRectChanged {
            renderState = RenderState(
                sampler: sampler,
                cursorLocal: cursorLocal,
                overlayBounds: overlayBounds,
                imageSize: imageSize,
                screenPoints: screenPoints,
                globalOrigin: globalOrigin,
                format: format,
                recentColors: recentColors,
                viewOriginInOverlay: viewRectYDown.origin
            )
        }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if cardRectChanged {
            layer?.shadowPath = CGPath(roundedRect: cardInView, cornerWidth: 10, cornerHeight: 10, transform: nil)
            lastCardSize = cardRect.size
            lastCardOriginInView = cardInView.origin
        }
        if frame != frameYUp {
            frame = frameYUp
        }
        isHidden = false
        CATransaction.commit()

        if contentChanged || cardRectChanged {
            lastDrawnPX = px
            lastDrawnPY = py
            lastDrawnFormat = format
            lastDrawnRecentColors = recentColors
            lastDrawnSamplerID = sampler.id
            lastImageSize = imageSize
            needsDisplay = true
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let clearRect = dirtyRect.intersection(bounds)
        if !clearRect.isNull, !clearRect.isEmpty {
            ctx.clear(clearRect)
        }
        guard let s = renderState else { return }
        ctx.saveGState()
        ctx.translateBy(x: -s.viewOriginInOverlay.x, y: -s.viewOriginInOverlay.y)
        _ = MagnifierPainter.draw(
            sampler: s.sampler,
            cursorLocal: s.cursorLocal,
            bounds: s.overlayBounds,
            imageSize: s.imageSize,
            screenPoints: s.screenPoints,
            globalOrigin: s.globalOrigin,
            ctx: ctx,
            format: s.format,
            recentColors: s.recentColors
        )
        ctx.restoreGState()
    }

    func hide(shrink: Bool = false) {
        renderState = nil
        lastDrawnPX = -1
        lastDrawnPY = -1
        lastDrawnFormat = nil
        lastDrawnRecentColors = []
        lastDrawnSamplerID = nil
        lastCardSize = .zero
        lastCardOriginInView = .zero
        lastImageSize = .zero
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer?.shadowPath = nil
        isHidden = true
        if shrink {
            frame = CGRect(x: 0, y: 0, width: 1, height: 1)
        }
        CATransaction.commit()
    }
}

/// 覆盖层窗口：无边框、透明、screenSaver 层级、全屏盖住单台显示器
@MainActor
final class OverlayWindow: NSWindow {
    // 无边框窗口默认 canBecomeKey=false，必须显式允许才能接收键盘事件
    override var canBecomeKey: Bool { true }

    override func performClose(_ sender: Any?) {
        if !overlayView.handleCloseShortcut() {
            super.performClose(sender)
        }
    }

    override func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
        if item.action == #selector(NSWindow.performClose(_:)) {
            return true
        }
        return super.validateUserInterfaceItem(item)
    }

    private(set) var owningScreen: NSScreen
    /// GPU 冻结帧底层视图（CALayer.contents 直接托管 4K CGImage，消除每帧 mouseMoved 33MB CPU 重绘）
    private let frozenBackdropView: NSView
    /// 纯 GPU 选区遮罩与悬停/拖拽框线层（CAShapeLayer，零 CPU 重绘）
    private let selectionChromeView: OverlaySelectionChromeView
    /// 交互与标注前景视图
    let overlayView: OverlayView
    /// 独立轻量选区角标视图（避免与全屏 OverlayView 脏矩形合并）
    private let selectionBadgeView: OverlaySelectionBadgeView
    /// 二维码悬停就近快捷操作栏（恒定浅色玻璃，平时隐藏零开销）
    private let qrQuickActionView: OverlayQRQuickActionView
    /// 独立轻量放大镜视图（避免与全屏 OverlayView 脏矩形合并）
    private let magnifierView: OverlayMagnifierView

    init(screen: NSScreen, controller: OverlayController) {
        self.owningScreen = screen
        let bounds = NSRect(origin: .zero, size: screen.frame.size)
        let root = NSView(frame: bounds)
        root.wantsLayer = true

        let backdrop = NSView(frame: bounds)
        backdrop.wantsLayer = true
        backdrop.autoresizingMask = [.width, .height]
        backdrop.layer?.contentsGravity = .resize
        backdrop.layer?.magnificationFilter = .linear
        backdrop.layer?.minificationFilter = .linear
        backdrop.isHidden = true

        let selectionChrome = OverlaySelectionChromeView(frame: bounds)
        selectionChrome.autoresizingMask = [.width, .height]

        let view = OverlayView(frame: bounds, controller: controller)
        view.autoresizingMask = [.width, .height]

        let selectionBadge = OverlaySelectionBadgeView(frame: CGRect(x: 0, y: 0, width: 1, height: 1))
        let qrQuickAction = OverlayQRQuickActionView(frame: CGRect(x: 0, y: 0, width: 1, height: 1))
        qrQuickAction.onCopy = { [weak controller] qr in controller?.copyDetectedQRCode(qr) }
        qrQuickAction.onOpenURL = { [weak controller] url in controller?.openDetectedQRCodeURL(url) }
        let magnifier = OverlayMagnifierView(frame: CGRect(x: 0, y: 0, width: 1, height: 1))

        view.selectionChromeView = selectionChrome
        view.selectionBadgeView = selectionBadge
        view.qrQuickActionView = qrQuickAction
        view.magnifierView = magnifier

        root.addSubview(backdrop)
        root.addSubview(selectionChrome)
        root.addSubview(view)
        root.addSubview(selectionBadge)
        root.addSubview(qrQuickAction)
        root.addSubview(magnifier)
        self.frozenBackdropView = backdrop
        self.selectionChromeView = selectionChrome
        self.overlayView = view
        self.selectionBadgeView = selectionBadge
        self.qrQuickActionView = qrQuickAction
        self.magnifierView = magnifier

        super.init(
            contentRect: screen.frame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        level = .screenSaver
        backgroundColor = .clear
        isOpaque = false
        hasShadow = false
        ignoresMouseEvents = false
        acceptsMouseMovedEvents = true
        sharingType = .none
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        contentView = root
        initialFirstResponder = view
    }

    /// 窗口池复用重置（零 33MB backing-store 重建开销）
    func prepareForReuse(screen: NSScreen) {
        owningScreen = screen
        if frame != screen.frame {
            setFrame(screen.frame, display: false)
        }
        ignoresMouseEvents = false
        acceptsMouseMovedEvents = true
        frozenBackdropView.layer?.contents = nil
        frozenBackdropView.isHidden = true
        selectionChromeView.hide()
        selectionBadgeView.hide(shrink: false); qrQuickActionView.hide()
        magnifierView.hide(shrink: false)
        overlayView.resetForReuse()
        makeFirstResponder(overlayView)
    }

    /// 空闲轻量化：仅在隐藏态收缩为 1×1 释放 33MB WindowServer 帧缓冲，同时保留轻量窗口实例供下次 0ms 复用
    func shrinkBackingStoreForIdle() {
        guard !isVisible else { return }
        frozenBackdropView.layer?.contents = nil
        frozenBackdropView.isHidden = true
        selectionChromeView.hide()
        selectionBadgeView.hide(shrink: true); qrQuickActionView.hide()
        magnifierView.hide(shrink: true)
        overlayView.resetForReuse()
        if frame.width > 2 || frame.height > 2 {
            setFrame(NSRect(x: -10000, y: -10000, width: 1, height: 1), display: false)
        }
    }

    /// 同一会话内切屏激活时同步窗口几何（保留已预热的冻结底图与智能框选缓存）
    func syncScreenGeometry(_ screen: NSScreen) {
        owningScreen = screen
        if frame != screen.frame {
            setFrame(screen.frame, display: false)
        }
        ignoresMouseEvents = false
        acceptsMouseMovedEvents = true
    }

    /// 同一截图会话内光标移去其他屏时挂起本屏窗口：保留冻结底图、采样器与视觉框选缓存，仅清理瞬态悬停与起拖状态
    func parkForScreenSwitch() {
        overlayView.parkForScreenSwitch()
    }

    /// 窗口层事件总闸 + 起拖兜底（用户病例 2026-11-16 三报「唤起后没立马框选」）
    /// 根因（日志钉死）：mouseDown 落在 keyWin=false 的窗上（key 尚未稳定/
    /// 光标屏判定竞速）——AppKit 丢弃非 key 窗的 down 到 responder，但拖拽
    /// 会话继续把 drag 喂给窗（sendEvent 收到、view 收不到）。因此兜底必须
    /// 在窗层：drag 到达且 view 仍在 waitingForDrag 时，窗直接驱动 view 起拖。
    override func sendEvent(_ event: NSEvent) {
        switch event.type {
        case .leftMouseDown, .leftMouseUp:
            Log.event(.overlay, "win.event", [
                "type": "\(event.type == .leftMouseDown ? "down" : "up")",
                "winId": "\(Unmanaged.passUnretained(self).toOpaque())",
                "keyWin": "\(isKeyWindow)",
                "appKey": "\(NSApp.keyWindow.map { String(describing: type(of: $0)) } ?? "nil")",
                "active": "\(NSApp.isActive)",
            ])
        default: break
        }
        // 首次点击落在非激活窗口时同步发起激活；配合 OverlayView.acceptsFirstMouse == true，
        // AppKit 会把首笔完整的 mouseDown → mouseDragged → mouseUp 原封不动送达视图，
        // 不再提前篡改 phase 导致首次框选卡死需要多次重拖。
        if event.type == .leftMouseDown,
           !NSApp.isActive || NSWorkspace.shared.frontmostApplication?.processIdentifier != ProcessInfo.processInfo.processIdentifier {
            NSApp.activate(ignoringOtherApps: true)
            _ = NSRunningApplication.current.activate()
        }
        super.sendEvent(event)
    }

    /// 选区所在屏进入编辑模式（显示冻结底图 + 标注交互）
    func enterEditorMode(session: EditorSession) {
        selectionChromeView.hide()
        selectionBadgeView.hide(shrink: false); qrQuickActionView.hide()
        magnifierView.hide(shrink: false)
        overlayView.enterEditorMode(session: session)
    }

    /// 滚动截图模式（隐藏冻结底图露出底层实时滚动画面 + 区域 outline 光晕脉动）
    func enterScrollMode() {
        frozenBackdropView.isHidden = true
        selectionChromeView.hide()
        selectionBadgeView.hide(shrink: false); qrQuickActionView.hide()
        magnifierView.hide(shrink: false)
        overlayView.enterScrollMode()
    }

    /// 退出编辑模式（enterEditor 幂等重入用：回蒙层态）
    func exitEditorIfNeeded() {
        overlayView.exitEditorIfNeeded()
    }

    func exitScrollMode(restoreFrozenBackdrop: Bool = true) {
        frozenBackdropView.isHidden = !restoreFrozenBackdrop || (frozenBackdropView.layer?.contents == nil)
        overlayView.exitScrollMode()
    }

    /// 录屏准备态：隐藏并释放冻结底图纹理，露出实时桌面并保留可调选区框
    func enterRecordingPreparingMode(globalRect: CGRect) {
        frozenBackdropView.layer?.contents = nil
        frozenBackdropView.isHidden = true
        selectionChromeView.hide()
        selectionBadgeView.hide(shrink: false); qrQuickActionView.hide()
        magnifierView.hide(shrink: false)
        ignoresMouseEvents = false
        acceptsMouseMovedEvents = true
        overlayView.enterRecordingPreparingMode(globalRect: globalRect)
    }

    /// 双屏录制整屏准备态：释放冻结底图纹理，整屏红框 + 左上角屏号徽章（不可拖选或缩放）
    func enterDualDisplayPreparingMode(badgeText: String) {
        frozenBackdropView.layer?.contents = nil
        frozenBackdropView.isHidden = true
        ignoresMouseEvents = false
        acceptsMouseMovedEvents = true
        overlayView.enterDualDisplayPreparingMode(badgeText: badgeText)
        // `overlayView.enterDualDisplayPreparingMode` 内调用了 `clearHover()`，放在其后确保 chrome 不会被重新显示
        selectionChromeView.hide()
        selectionBadgeView.hide(shrink: false); qrQuickActionView.hide()
        magnifierView.hide(shrink: false)
    }

    /// 录屏进行中：释放冻结底图纹理，事件完全穿透下层 App，仅保留外围录制边框
    func enterRecordingActiveMode(globalRect: CGRect, paused: Bool) {
        frozenBackdropView.layer?.contents = nil
        frozenBackdropView.isHidden = true
        selectionChromeView.hide()
        selectionBadgeView.hide(shrink: false); qrQuickActionView.hide()
        magnifierView.hide(shrink: false)
        ignoresMouseEvents = true
        acceptsMouseMovedEvents = false
        overlayView.enterRecordingActiveMode(globalRect: globalRect, paused: paused)
    }

    func setRecordingPaused(_ paused: Bool) {
        overlayView.setRecordingPaused(paused)
    }

    func setRecordingDrawingMode(_ active: Bool) {
        overlayView.setRecordingDrawingMode(active)
    }

    func exitRecordingMode() {
        ignoresMouseEvents = false
        acceptsMouseMovedEvents = true
        overlayView.exitRecordingMode()
    }

    /// 滚动采集：区域随内容生长（全局矩形）
    func updateScrollRegion(_ global: CGRect) {
        overlayView.updateScrollRegion(global: global)
    }

    /// 到底：底缘 2pt 绿条 + 光晕定格
    func setScrollBottomReached() {
        overlayView.setScrollBottomReached()
    }

    /// 到底撤销（用户到底后又继续滚）：清绿条恢复采集光晕
    func clearScrollBottomReached() {
        overlayView.clearScrollBottomReached()
    }

    /// 安装冻结帧（GPU CALayer 托管，零每帧 CPU 重绘；同一张图且底层已挂载时幂等跳过，避免冲掉已解码的放大镜采样器）
    func installFrozenImage(_ image: CGImage) {
        if overlayView.hasInstalledFrozenImage(image),
           frozenBackdropView.layer?.contents != nil,
           !frozenBackdropView.isHidden {
            return
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        frozenBackdropView.layer?.contents = image
        frozenBackdropView.layer?.isOpaque = true
        frozenBackdropView.isHidden = false
        CATransaction.commit()
        overlayView.installFrozenImage(image)
    }

    /// 窗口刚上屏或重聚焦时，立即同步真实鼠标位置、十字准星与放大镜，不等首次 mouseMoved
    func syncInitialCursor() {
        overlayView.syncInitialCursor()
    }

    /// 外部入口：整屏截图（⌘⇧S / 托盘菜单）
    func pickFullDisplay() {
        overlayView.pickFullDisplayExternally()
    }

    // MARK: - 智能框选（异步视觉探测回填，Controller 唯一入口）

    /// 文本行探测回填（最先就绪的一层：20-40ms 即可高亮文字行）
    func updateSmartVisionTextLines(_ lines: [CGRect]) {
        overlayView.updateSmartVisionTextLines(lines)
    }

    /// 控件/区域识别回填
    func updateSmartVisionRects(_ rects: [CGRect]) {
        overlayView.updateSmartVisionRects(rects)
    }

    /// 二维码 / 二维条码识别回填
    func updateSmartVisionBarcodes(_ barcodes: [DetectedSmartBarcode]) {
        overlayView.updateSmartVisionBarcodes(barcodes)
    }

    /// 表格结构识别回填（单元格 / 行 / 列）
    func updateSmartVisionTables(_ tables: [DetectedVisualTable]) {
        overlayView.updateSmartVisionTables(tables)
    }

    /// 正交灰度图回填（供 AX 可见边界验真与表格网格分析复用）
    func updateSmartOrthogonalGray(_ gray: OrthogonalGrayImage?) {
        overlayView.updateSmartOrthogonalGray(gray)
    }

    /// 注入会话开始时抓拍的单次窗口 z-order 内存快照（悬停零 IPC）
    func setWindowSnapshot(_ snapshot: WindowSnapshot?) {
        overlayView.cachedWindowSnapshot = snapshot
    }

    func setMCPHintBanner(_ text: String?) {
        overlayView.mcpHintBannerText = text
        overlayView.needsDisplay = true
    }

    func setDualDisplayQuickHintVisible(_ visible: Bool) {
        overlayView.setDualDisplayQuickHintVisible(visible)
    }
}

/// 覆盖层视图：蒙层 / 橡皮筋选框 / 尺寸角标 + 编辑态（冻结底图 + 标注 + 手势）
@MainActor
final class OverlayView: NSView {
    unowned let controller: OverlayController
    weak var selectionChromeView: OverlaySelectionChromeView?
    weak var selectionBadgeView: OverlaySelectionBadgeView?
    weak var qrQuickActionView: OverlayQRQuickActionView?
    weak var magnifierView: OverlayMagnifierView?

    var usesGPUSelectionChrome: Bool {
        !scrollMode && recordingMode == .none && phase != .editing
    }

    enum Phase: Equatable {
        case waitingForDrag
        case dragging(start: CGPoint)
        case confirmed    // 松手，等底图冻结
        case editing      // 编辑态（有 editorSession）
    }
    var phase: Phase = .waitingForDrag

    /// 选区（视图本地坐标，Y 向上）
    var selectionLocal: CGRect = .zero

    /// 编辑会话（编辑态非空）
    var editorSession: EditorSession?

    /// 编辑态：选区在视图本地坐标（Y 向上）
    var editorRectLocal: CGRect = .zero
    /// 独立外源图（Toast 重开 / 长图编辑）初始适配矩形，供双击「适配 ↔ 1:1 原生」切换
    var standaloneFitRectLocal: CGRect = .zero
    var standaloneZoomHudText: String?
    var standaloneZoomHudWork: DispatchWorkItem?
    /// 智能一键脱敏（M1）：悬停可点消的自动脱敏框 + 刚命中时的短暂轻蓝轮廓提示 + 顶部瞬时胶囊反馈
    var hoveredAutoRedactRect: CGRect?
    var flashedAutoRedactRects: [CGRect] = []
    var autoRedactFlashWork: DispatchWorkItem?
    var editorToastText: String?
    var editorToastWork: DispatchWorkItem?
    var activeMosaicMenuTarget: MosaicContextMenuTarget?
    var isStandaloneImage: Bool { frozenImage == nil }

    /// 拖拽中的标注预览（未确认，不入 store）
    var pendingAnnotation: AnnotationModel?

    /// 滚动截图模式（controller 的 scrollController 非空）
    private(set) var scrollMode = false
    /// 滚动 HUD 显示的选区（本窗口负责的那块，可能是 nil=本屏无选区）
    var scrollRectLocal: CGRect?
    /// 采集区域边缘光晕 + 底缘绿条（motion.pulse；替代旧 draw 内画框）
    var scrollGlowView: ScrollRegionGlowView?

    enum RecordingOverlayMode: Equatable {
        case none
        case preparing
        case active(paused: Bool)
    }
    var recordingMode: RecordingOverlayMode = .none
    var isRecordingDrawingMode = false
    var recordingRectLocal: CGRect = .zero
    var recordingBorderView: RecordingRegionBorderView?
    var isDualDisplayFullScreenPreparing = false
    var dualDisplayBadgeText: String?
    var dualDisplayQuickHintVisible = false
    var dualDisplayQuickBannerRect: CGRect?
    var dualDisplayQuickHovered = false

    /// 文字输入框（text 工具）
    var textField: NSTextField?

    /// 冻结帧（会话开始时的整屏静态画面；有它就不再实时看桌面）
    var frozenImage: CGImage?

    /// 编辑态手势（改选区尺寸 / 整体移动 / 已画标注二次编辑）
    enum EditGesture {
        case none
        case resize(edge: SelectionEdge, startRect: CGRect)
        case move(startRect: CGRect, startPoint: CGPoint)
        /// 已画标注二次编辑：`initialAnnotation` 是按下瞬间的快照（每帧由「快照 + 累计 delta」重算，
        /// 幂等无漂移）；`preMutationSnapshot` 是整条列表快照，mouseUp 时整体压一步撤销（单步 ⌘Z）
        case editAnnotation(
            index: Int,
            handle: AnnotationHandle,
            startPoint: CGPoint,
            initialAnnotation: AnnotationModel,
            preMutationSnapshot: [AnnotationModel]
        )
    }
    var editGesture: EditGesture = .none
    var draggedEventCount = 0
    /// 空格按下（临时切「整体移动」）
    var spacePressed = false
    /// 像素测距模式（F6）：工具栏「像素测距」锁定态 或 编辑态按住 ⌃ 临时预览态
    var isRulerModeToggled = false
    var controlKeyHeldInEditor = false
    var shiftKeyHeldInEditor = false
    var currentRulerProbe: PixelRulerProbeResult?
    var rulerMouseDownStart: CGPoint?
    var rulerMouseDownProbe: PixelRulerProbeResult?
    var isRulerActive: Bool {
        phase == .editing
            && textField == nil
            && !scrollMode
            && recordingMode == .none
            && (isRulerModeToggled || controlKeyHeldInEditor)
    }
    /// 悬停中的手柄（绘制手柄高亮 + 光标反馈）
    var hoverEdge: SelectionEdge?

    // MARK: 已画标注二次编辑（选中 / 悬停 / 原地改字）
    /// 编辑态当前选中的标注下标（nil = 未选中）
    var selectedAnnotationIndex: Int?
    /// 刚放完序号徽章时抑制就近大浮条弹出（防止遮挡继续连点放下一枚序号），主动点击序号后再恢复
    var suppressSelectionPillForSequence = false
    /// 悬停反馈：命中的标注下标与操控柄（决定光标与悬停虚线）
    var hoveredAnnotationIndex: Int?
    var hoveredAnnotationHandle: AnnotationHandle?
    /// 双击原地改字时正在编辑的原文字标注下标（绘制已落盘标注时跳过，防输入框底下重影）
    var editingTextAnnotationIndex: Int?
    /// 选中标注改样式的「拖动前快照」（绑下标：滑杆连续拖动只占一步撤销，且绝不错用到别的标注）
    var stylePreviewSnapshot: (index: Int, annotations: [AnnotationModel])?
    /// 最近一次已知工具（供工具栏回调判断「工具真的换了」而非仅改颜色/线宽）
    var lastKnownTool: EditorSession.Tool = .none
    /// 取色复制格式（HEX → RGB → HSL，⇧C 轮换后落盘，下次沿用）
    var colorCopyFormat: ColorCopyFormat = ColorCopyFormat.persisted
    /// 取色历史本地缓存（进入遮罩时加载、取色时同步更新，避免每帧 mouseMoved 读磁盘）
    var recentColorHistory: [ColorHistoryEntry] = ColorHistoryStore.entries()
    /// 放大镜采样器（安装冻结帧时构建一次）
    var frozenSampler: FrozenSampler?
    var frozenSamplerTask: Task<Void, Never>?
    /// 光标本地坐标（放大镜跟随；Y 向下）
    var cursorLocal: CGPoint = .zero

    /// 智能框选：视觉探测缓存（文本行 / 识别区域 / 二维码，均为 AppKit 全局坐标 Y 向上）
    var smartTextLines: [CGRect] = []
    var smartVisualRects: [CGRect] = []
    var smartBarcodes: [DetectedSmartBarcode] = []
    /// 智能框选：视觉表格结构缓存（单元格 / 行 / 列，AppKit 全局坐标 Y 向上）
    var smartVisualTables: [DetectedVisualTable] = []
    /// 智能框选：1x 对比度保留灰度图缓存（AX 可见边界验真）
    var smartGrayImage: OrthogonalGrayImage?
    /// 智能框选：最近一次 AX 探测结果 + 防乱序代际
    var smartProbeTask: Task<Void, Never>?
    var smartProbeEpoch: UInt64 = 0
    var latestAXCandidates: [SmartSelectionCandidate] = []
    var latestWindowCandidate: SmartSelectionCandidate?
    /// 当前候选栈（滚轮切层）与层级下标 / 滚轮累加器 / 用户是否手动滚轮锁定过层级
    var smartStack: SmartCandidateStack = .empty
    var smartCandidateIndex: Int = 0
    var smartLayerUserPinned = false
    var smartScrollAccumulator: CGFloat = 0
    /// 当前层级对应的智能候选（nil = 无候选，落到纯手拖）
    var smartActiveCandidate: SmartSelectionCandidate? {
        smartStack.candidate(at: smartCandidateIndex)
    }
    /// 悬停高亮的本地矩形（智能候选 / 边缘全屏共用，Y 向下）
    var hoveredLocalRect: CGRect?
    /// 鼠标移到屏幕边缘（≤14pt）时进入整屏预览，框体平滑变形为整个屏幕
    var edgeFullScreenHover = false
    var hoverProbePoint: CGPoint = .zero
    var hoverProbeTime: CFTimeInterval = 0
    /// 缓存主屏高度（避免每次 mouseMoved > 2.5pt 调 NSScreen.screens.first IPC）
    var cachedMainScreenHeight: CGFloat = 0
    var trackingAreaRef: NSTrackingArea?

    // MARK: 辅助功能权限轻提示条
    /// 用户关掉后不再提示（跨会话持久）
    static let axHintDismissedKey = "smart.axHint.dismissed"
    /// 本次会话缓存的授权状态（AXIsProcessTrusted 是同步 TCC 查询，不能每帧 draw 里调）
    var axTrusted = true
    var axHintDismissed = false
    /// 命中矩形缓存（视图本地 Y 向下；nil = 当前未绘制）
    var axHintBannerRect: CGRect?
    var axHintCloseRect: CGRect?
    /// 光标是否悬在提示条上（用于进出时切换 hand/crosshair）
    var axHintHovered = false
    /// 只有「唤起截图那一屏」显示轻提示（多屏时不在每块屏都糊一条）
    var axHintHostFrame: CGRect?

    /// 编辑态手势、文字输入与快捷键分发状态（供各 OverlayView 扩展共享）
    var pendingStartPoint: CGPoint?
    var fontSizePicker: FontSizeBarView?
    var textFieldAnchor: CGPoint?
    lazy var editorKeyActions = EditorKeyRouter.Actions(
        undo: { [weak self] in self?.controller.undoAnnotation() },
        redo: { [weak self] in self?.controller.redoAnnotation() },
        toggleVisibility: { [weak self] in self?.controller.toggleToolbarVisibility() },
        ocr: { [weak self] in self?.controller.toolbarAction(.ocr) },
        translate: { [weak self] in self?.controller.toolbarAction(.translate) },
        pin: { [weak self] in self?.controller.toolbarAction(.pin) },
        save: { [weak self] in self?.controller.perform(action: .save) },
        done: { [weak self] in self?.controller.perform(action: .copy) },
        cancel: { [weak self] in
            guard let self else { return }
            if self.cancelActiveTextEditingIfNeeded() { return }
            if self.dismissAnnotationSelectionIfNeeded() { return }
            if self.controller.exitActiveDrawingToolIfNeeded() { return }
            self.controller.perform(action: .cancel)
        },
        scroll: { [weak self] in
            guard let self else { return }
            Log.event(.scroll, "scroll.keyReceived")
            self.controller.beginScrollCapture()
        },
        record: { [weak self] in
            self?.controller.toolbarAction(.record)
        },
        recordGIF: { [weak self] in
            self?.controller.toolbarAction(.recordGIF)
        },
        sendToAI: { [weak self] in
            self?.controller.toolbarAction(.sendToAI)
        },
        selectTool: { [weak self] tool in
            guard let self else { return }
            self.editorSession?.currentTool = tool
            self.handleToolbarToolChange()
            self.controller.refreshToolbar()
            self.needsDisplay = true
        }
    )

    /// 是否处于纯选区等待态（未开始拖选、非滚动/录制态）
    var isWaitingForDrag: Bool {
        phase == .waitingForDrag && !scrollMode && recordingMode == .none
    }

    func hasInstalledFrozenImage(_ image: CGImage) -> Bool {
        frozenImage === image
    }

    var hostScreen: NSScreen? {
        (window as? OverlayWindow)?.owningScreen ?? window?.screen
    }

    /// 未授权 + 用户没关过 + 选区悬停态（不打扰滚动/录制）才显示
    var shouldShowAXHint: Bool {
        guard phase == .waitingForDrag, !scrollMode, recordingMode == .none else { return false }
        guard !axHintDismissed else { return false }
        guard let host = axHintHostFrame, hostScreen?.frame == host else { return false }
        return !axTrusted
    }

    // 视觉常量
    /// 蒙层：0.22（审查：0.25 → 轻 12%，选区提亮不变）
    let dimAlpha: CGFloat = 0.22
    let borderWidth: CGFloat = 1.5
    let minSelectionSize: CGFloat = 4
    /// 会话开始时抓拍的窗口 z-order 内存快照（悬停查询零 WindowServer IPC）
    var cachedWindowSnapshot: WindowSnapshot?

    /// 马赛克实时预览缓存（避免每次无关重绘都重建 CIContext / blur CGImage）
    struct MosaicPreviewEntry: Equatable {
        let rect: CGRect
        let strokeWidth: CGFloat
        let style: AnnotationModel.RedactStyle
    }
    struct MosaicPreviewCacheKey: Equatable {
        let scale: CGFloat
        let entries: [MosaicPreviewEntry]
    }
    var cachedMosaicKey: MosaicPreviewCacheKey?
    var cachedMosaicBaseImage: CGImage?
    var cachedMosaicImage: CGImage?

    /// 拖拽期直接按 Enter/快捷键提前提交后，吞掉系统随后补发的那一笔延迟 leftMouseUp（三指拖移场景）
    var ignoreNextMouseUpAfterEarlyCommit = false

    init(frame frameRect: NSRect, controller: OverlayController) {
        self.controller = controller
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.contentsFormat = .RGBA8Uint
        axTrusted = AccessibilityPermission.isTrusted()
        axHintDismissed = UserDefaults.standard.bool(forKey: Self.axHintDismissedKey)
        // 新建窗（非池化路径）也要能显示提示条：按当前光标所在屏定屏
        axHintHostFrame = DisplayRegistry.screenAtMouse()?.frame
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        layer?.contentsFormat = .RGBA8Uint
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        layer?.contentsFormat = .RGBA8Uint
    }

    func refreshCachedMainScreenHeight() {
        cachedMainScreenHeight = NSScreen.screens.first?.frame.height ?? bounds.height
    }

    func clearMosaicPreviewCache() {
        cachedMosaicKey = nil
        cachedMosaicBaseImage = nil
        cachedMosaicImage = nil
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) 不支持") }

    override var acceptsFirstResponder: Bool { true }
    override var canBecomeKeyView: Bool { true }
    override var isFlipped: Bool { true }  // 统一 Y 向下（与标注几何一致）
    /// 关键：允许非激活窗口的首笔鼠标按下/拖拽直接进入框选流程（杜绝重启后首次 F1 必须拖 2–3 次才选中的根因）
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    /// 选区等待态由 MCP `request_user_capture` 注入的顶部人工框选提示文案
    var mcpHintBannerText: String?

    func setDualDisplayQuickHintVisible(_ visible: Bool) {
        guard dualDisplayQuickHintVisible != visible else { return }
        dualDisplayQuickHintVisible = visible
        if !visible {
            dualDisplayQuickBannerRect = nil
            dualDisplayQuickHovered = false
        }
        needsDisplay = true
    }

    /// 复用重置：彻底清空上一轮选区/编辑/滚动/悬停状态，避免销毁重建 4K OverlayWindow
    func resetForReuse() {
        frozenSamplerTask?.cancel()
        frozenSamplerTask = nil
        mcpHintBannerText = nil
        dualDisplayQuickHintVisible = false
        dualDisplayQuickBannerRect = nil
        dualDisplayQuickHovered = false
        isDualDisplayFullScreenPreparing = false
        dualDisplayBadgeText = nil
        resetSmartSelectionState()
        standaloneZoomHudWork?.cancel()
        standaloneZoomHudWork = nil
        standaloneZoomHudText = nil
        hoveredAutoRedactRect = nil
        flashedAutoRedactRects = []
        autoRedactFlashWork?.cancel()
        autoRedactFlashWork = nil
        editorToastText = nil
        editorToastWork?.cancel()
        editorToastWork = nil
        activeMosaicMenuTarget = nil
        textField?.removeFromSuperview()
        textField = nil
        scrollGlowView?.removeFromSuperview()
        scrollGlowView = nil
        scrollMode = false
        scrollRectLocal = nil
        recordingBorderView?.removeFromSuperview()
        recordingBorderView = nil
        recordingMode = .none
        isRecordingDrawingMode = false
        recordingRectLocal = .zero
        phase = .waitingForDrag
        selectionLocal = .zero
        editorSession = nil
        editorRectLocal = .zero
        standaloneFitRectLocal = .zero
        pendingAnnotation = nil
        editGesture = .none
        draggedEventCount = 0
        spacePressed = false
        resetRulerState()
        hoverEdge = nil
        selectedAnnotationIndex = nil
        suppressSelectionPillForSequence = false
        hoveredAnnotationIndex = nil
        hoveredAnnotationHandle = nil
        editingTextAnnotationIndex = nil
        stylePreviewSnapshot = nil
        lastKnownTool = .none
        recentColorHistory = ColorHistoryStore.entries()
        frozenImage = nil
        frozenSampler = nil
        refreshCachedMainScreenHeight()
        selectionChromeView?.hide()
        selectionBadgeView?.hide(shrink: false); qrQuickActionView?.hide()
        magnifierView?.hide(shrink: false)
        cachedWindowSnapshot = nil
        clearMosaicPreviewCache()
        ignoreNextMouseUpAfterEarlyCommit = false
        controller.setEditorCanvasInteractionActive(false)
        // 轻提示条显示资格：每轮截图重新问一次（用户刚去授权回来则自动消失）
        axTrusted = AccessibilityPermission.isTrusted()
        axHintDismissed = UserDefaults.standard.bool(forKey: Self.axHintDismissedKey)
        // 只在这一屏显示：按唤起时的光标位置定屏（与 OverlayController 选屏口径一致）
        axHintHostFrame = DisplayRegistry.screenAtMouse()?.frame
        axHintBannerRect = nil
        axHintCloseRect = nil
        axHintHovered = false
        updateTrackingAreas()
        needsDisplay = true
    }

    // MARK: - 编辑态切入

    func enterEditorMode(session: EditorSession) {
        // 进编辑态：悬停高亮/候选栈不再适用（AX 会话已由 controller 释放）
        clearHover()
        editorSession = session
        phase = .editing
        // 全局选区 → 本地坐标（Y 向下）
        let global = session.selectionGlobal
        let frame = window?.frame ?? .zero
        editorRectLocal = CGRect(
            x: global.minX - frame.minX,
            y: frame.maxY - global.maxY,  // AppKit 全局 Y 向上 → 本地 Y 向下
            width: global.width,
            height: global.height
        )
        if isStandaloneImage {
            standaloneFitRectLocal = editorRectLocal
        }
        // 新会话：清掉上一轮标注选中/悬停/改字状态
        selectedAnnotationIndex = nil
        suppressSelectionPillForSequence = false
        hoveredAnnotationIndex = nil
        hoveredAnnotationHandle = nil
        editingTextAnnotationIndex = nil
        stylePreviewSnapshot = nil
        lastKnownTool = session.currentTool
        selectionChromeView?.hide()
        selectionBadgeView?.hide(shrink: false); qrQuickActionView?.hide()
        magnifierView?.hide(shrink: false)
        clearMosaicPreviewCache()
        resetRulerState()
        needsDisplay = true
    }

    func enterScrollMode() {
        scrollMode = true
        // ⚠️ 滚动事件必须穿透到下层 App（否则用户滚动的是我们的覆盖层，
        // 底下内容不动，拼接永远失败——e2e 实测 12 帧全静止的病例）
        window?.ignoresMouseEvents = true
        if let global = controller.scrollSelectionGlobal {
            let frame = window?.frame ?? .zero
            scrollRectLocal = CGRect(
                x: global.minX - frame.minX,
                y: frame.maxY - global.maxY,
                width: global.width,
                height: global.height
            )
        } else {
            scrollRectLocal = nil
        }
        installScrollGlow()
        needsDisplay = true
    }

    func exitScrollMode() {
        scrollMode = false
        window?.ignoresMouseEvents = false
        scrollRectLocal = nil
        scrollGlowView?.removeFromSuperview()
        scrollGlowView = nil
        if usesGPUSelectionChrome {
            syncSelectionChromeAndScheduleMorphIfNeeded()
            syncMagnifier()
        }
        needsDisplay = true
    }

    func enterRecordingPreparingMode(globalRect: CGRect) {
        frozenSamplerTask?.cancel()
        frozenSamplerTask = nil
        frozenImage = nil
        frozenSampler = nil
        smartProbeTask?.cancel()
        smartProbeTask = nil
        smartProbeEpoch &+= 1
        textField?.removeFromSuperview()
        textField = nil
        pendingAnnotation = nil
        editorSession = nil
        editGesture = .none
        hoverEdge = nil
        recordingBorderView?.removeFromSuperview()
        recordingBorderView = nil

        isDualDisplayFullScreenPreparing = false
        dualDisplayBadgeText = nil
        dualDisplayQuickHintVisible = false
        dualDisplayQuickBannerRect = nil
        dualDisplayQuickHovered = false

        let frame = window?.frame ?? .zero
        recordingRectLocal = CGRect(
            x: globalRect.minX - frame.minX,
            y: frame.maxY - globalRect.maxY,
            width: globalRect.width,
            height: globalRect.height
        )
        recordingMode = .preparing
        isRecordingDrawingMode = false
        phase = .confirmed
        updateTrackingAreas()
        needsDisplay = true
    }

    func enterDualDisplayPreparingMode(badgeText: String) {
        frozenSamplerTask?.cancel()
        frozenSamplerTask = nil
        frozenImage = nil
        frozenSampler = nil
        textField?.removeFromSuperview()
        textField = nil
        pendingAnnotation = nil
        editorSession = nil
        editGesture = .none
        hoverEdge = nil
        clearHover()
        recordingBorderView?.removeFromSuperview()
        recordingBorderView = nil

        isDualDisplayFullScreenPreparing = true
        dualDisplayBadgeText = badgeText
        dualDisplayQuickHintVisible = false
        dualDisplayQuickBannerRect = nil
        dualDisplayQuickHovered = false
        recordingRectLocal = bounds
        recordingMode = .preparing
        isRecordingDrawingMode = false
        phase = .confirmed
        updateTrackingAreas()
        needsDisplay = true
    }

    func enterRecordingActiveMode(globalRect: CGRect, paused: Bool) {
        frozenSamplerTask?.cancel()
        frozenSamplerTask = nil
        frozenImage = nil
        frozenSampler = nil
        smartProbeTask?.cancel()
        smartProbeTask = nil
        smartProbeEpoch &+= 1
        editGesture = .none
        hoverEdge = nil
        isDualDisplayFullScreenPreparing = false
        dualDisplayBadgeText = nil
        dualDisplayQuickHintVisible = false
        dualDisplayQuickBannerRect = nil
        dualDisplayQuickHovered = false
        let frame = window?.frame ?? .zero
        let local = CGRect(
            x: globalRect.minX - frame.minX,
            y: frame.maxY - globalRect.maxY,
            width: globalRect.width,
            height: globalRect.height
        )
        recordingRectLocal = local
        isRecordingDrawingMode = false
        recordingMode = .active(paused: paused)
        recordingBorderView?.removeFromSuperview()
        recordingBorderView = nil
        updateTrackingAreas()
        needsDisplay = true
    }

    func setRecordingPaused(_ paused: Bool) {
        guard case .active = recordingMode else { return }
        if paused {
            isRecordingDrawingMode = false
        }
        recordingMode = .active(paused: paused)
        updateRecordingBorderMode()
    }

    func setRecordingDrawingMode(_ active: Bool) {
        guard case .active(let paused) = recordingMode else { return }
        isRecordingDrawingMode = active && !paused
        updateRecordingBorderMode()
    }

    func updateRecordingBorderMode() {
        guard case .active(let paused) = recordingMode else { return }
        if paused {
            recordingBorderView?.setBorderMode(.paused)
        } else if isRecordingDrawingMode {
            recordingBorderView?.setBorderMode(.annotating)
        } else {
            recordingBorderView?.setBorderMode(.recording)
        }
    }

    func exitRecordingMode() {
        recordingMode = .none
        isRecordingDrawingMode = false
        recordingRectLocal = .zero
        isDualDisplayFullScreenPreparing = false
        dualDisplayBadgeText = nil
        dualDisplayQuickHintVisible = false
        dualDisplayQuickBannerRect = nil
        dualDisplayQuickHovered = false
        editGesture = .none
        hoverEdge = nil
        recordingBorderView?.removeFromSuperview()
        recordingBorderView = nil
        updateTrackingAreas()
        if usesGPUSelectionChrome {
            syncSelectionChromeAndScheduleMorphIfNeeded()
            syncMagnifier()
        }
        needsDisplay = true
    }

    func handleCloseShortcut() -> Bool {
        controller.handleSessionCloseShortcut()
    }

    /// 退出编辑模式（enterEditor 幂等重入用）：phase 回蒙层态
    func exitEditorIfNeeded() {
        controller.setEditorCanvasInteractionActive(false)
        selectedAnnotationIndex = nil
        suppressSelectionPillForSequence = false
        hoveredAnnotationIndex = nil
        hoveredAnnotationHandle = nil
        editingTextAnnotationIndex = nil
        stylePreviewSnapshot = nil
        lastKnownTool = .none
        resetRulerState()
        if case .editing = phase {
            phase = .waitingForDrag
            syncSelectionChromeAndScheduleMorphIfNeeded()
            syncMagnifier()
            needsDisplay = true
        }
    }

    /// 采集区域生长（全局矩形 → 本地）
    func updateScrollRegion(global: CGRect) {
        guard let frame = window?.frame else { return }
        let local = CGRect(
            x: global.minX - frame.minX,
            y: frame.maxY - global.maxY,
            width: global.width,
            height: global.height
        )
        scrollRectLocal = local
        scrollGlowView?.update(rect: local)
    }

    /// 到底确认态（底缘绿条亮起，光晕定格）
    func setScrollBottomReached() {
        scrollGlowView?.setBottomReached()
    }

    func clearScrollBottomReached() {
        scrollGlowView?.clearBottomReached()
    }

    /// 边缘光晕层（scene 06：outline 1.5pt accent + 3.5pt soft 外圈 + motion.pulse）
    func installScrollGlow() {
        guard let rect = scrollRectLocal, scrollGlowView == nil else { return }
        let glow = ScrollRegionGlowView()
        glow.frame = rect
        addSubview(glow)
        scrollGlowView = glow
    }

    /// 安装冻结帧并立即首帧上屏；放大镜像素缓冲放到后台线程异步解码，消除主线程 ~68ms 阻塞
    func installFrozenImage(_ image: CGImage) {
        frozenSamplerTask?.cancel()
        frozenSamplerTask = nil
        frozenImage = image
        frozenSampler = nil
        refreshCachedMainScreenHeight()
        recentColorHistory = ColorHistoryStore.entries()
        syncSelectionChromeAndScheduleMorphIfNeeded(animated: false)
        syncMagnifier()
        needsDisplay = true
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.frozenImage === image else { return }
                self.frozenSamplerTask = Task.detached(priority: .utility) { [weak self] in
                    let sampler = FrozenSampler(image: image)
                    guard !Task.isCancelled else { return }
                    await MainActor.run {
                        guard let self, !Task.isCancelled, self.frozenImage === image else { return }
                        self.frozenSampler = sampler
                        self.frozenSamplerTask = nil
                        if self.usesGPUSelectionChrome {
                            self.syncMagnifier()
                        } else if self.phase == .waitingForDrag {
                            self.needsDisplay = true
                        }
                    }
                }
            }
        }
    }

    /// 供会话级 Carbon Esc 路由调用：若当前正在输入文字，先取消文字输入并返回 true
    func cancelActiveTextEditingIfNeeded() -> Bool {
        guard textField != nil else { return false }
        cancelTextEditing()
        window?.makeFirstResponder(self)
        return true
    }

    /// 上屏首帧即按当前全局鼠标位置对齐 cursorLocal、悬停高亮与十字准星，避免首帧放大镜停在 (0,0) 且光标仍是箭头
    func syncInitialCursor() {
        guard let win = window, phase == .waitingForDrag else { return }
        refreshCachedMainScreenHeight()
        let screenFrame = hostScreen?.frame ?? win.frame
        axHintHostFrame = screenFrame
        let mouse = NSEvent.mouseLocation
        let local = CGPoint(
            x: min(max(mouse.x - screenFrame.minX, 0), bounds.width),
            y: min(max(screenFrame.maxY - mouse.y, 0), bounds.height)
        )
        cursorLocal = local
        updateHover(at: local, force: true)
        win.invalidateCursorRects(for: self)
        NSCursor.crosshair.set()
        syncSelectionChromeAndScheduleMorphIfNeeded()
        syncMagnifier()
        needsDisplay = true
    }

    /// 跨屏切换挂起本屏视图：保留冻结帧、采样器与视觉检测缓存，只清理瞬态悬停与起拖状态
    func parkForScreenSwitch() {
        phase = .waitingForDrag
        selectionLocal = .zero
        axHintHovered = false
        dualDisplayQuickHovered = false
        dualDisplayQuickBannerRect = nil
        clearHover()
        selectionChromeView?.hide()
        selectionBadgeView?.hide(shrink: false); qrQuickActionView?.hide()
        magnifierView?.hide(shrink: false)
    }

    // MARK: - 悬停跟踪（窗口高亮）

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingAreaRef {
            removeTrackingArea(existing)
            trackingAreaRef = nil
        }
        if case .active = recordingMode { return }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingAreaRef = area
    }

    override func mouseMoved(with event: NSEvent) {
        super.mouseMoved(with: event)
        let local = convert(event.locationInWindow, from: nil)
        cursorLocal = local
        if scrollMode { return }
        if case .preparing = recordingMode {
            if isDualDisplayFullScreenPreparing {
                NSCursor.arrow.set()
                return
            }
            updateHoverEdge(at: local)
            return
        }
        if case .active = recordingMode { return }
        switch phase {
        case .waitingForDrag:
            if let qrView = qrQuickActionView, qrView.isShowingCard, let qrRect = hoveredLocalRect {
                if qrView.isPointOverCard(local) {
                    magnifierView?.hide(shrink: false)
                    return
                }
                if !qrRect.contains(local) && qrView.isPointInInteractionZone(local, qrLocalRect: qrRect) {
                    magnifierView?.hide(shrink: false)
                    return
                }
            }
            // 轻提示条 / 双屏快捷入口胶囊：手型光标（可点），且不抢占下方框选逻辑
            let overAXHint = shouldShowAXHint && axHintBannerRect?.contains(local) == true
            let overDualHint = dualDisplayQuickHintVisible && dualDisplayQuickBannerRect?.contains(local) == true
            let overHint = overAXHint || overDualHint
            if overAXHint != axHintHovered || overDualHint != dualDisplayQuickHovered {
                axHintHovered = overAXHint
                dualDisplayQuickHovered = overDualHint
                (overHint ? NSCursor.pointingHand : NSCursor.crosshair).set()
                var invalidatedBanner = false
                if let r = axHintBannerRect {
                    setNeedsDisplay(r.insetBy(dx: -16, dy: -16))
                    invalidatedBanner = true
                }
                if let r = dualDisplayQuickBannerRect {
                    setNeedsDisplay(r.insetBy(dx: -16, dy: -16))
                    invalidatedBanner = true
                }
                if !invalidatedBanner {
                    needsDisplay = true
                }
            } else if overHint {
                NSCursor.pointingHand.set()
            }
            updateHover(at: local)
            requestHoverRedraw(includeHover: false)
        case .editing:
            updateHoverEdge(at: local)
            updateHoverAutoRedact(at: local)
            if isRulerActive {
                updateRulerProbe(at: local)
            } else {
                updateAnnotationHover(at: local)
            }
        default:
            break
        }
    }


    // MARK: - 坐标换算

    /// 视图本地（Y 向下，屏幕点）→ 标注几何（选区本地 Y 向下 point）
    func localToAnnotation(_ p: CGPoint) -> CGPoint {
        CGPoint(x: p.x - editorRectLocal.minX, y: p.y - editorRectLocal.minY)
    }

    /// 标注几何 → 视图本地
    func annotationToLocal(_ p: CGPoint) -> CGPoint {
        CGPoint(x: p.x + editorRectLocal.minX, y: p.y + editorRectLocal.minY)
    }

    func annotationRect(_ r: CGRect) -> CGRect {
        CGRect(
            x: r.minX - editorRectLocal.minX, y: r.minY - editorRectLocal.minY,
            width: r.width, height: r.height
        )
    }

    /// 两点 → 矩形（起点锚定，非增量 union）
    ///
    /// ⚠️ 病例：旧实现 `abs(point - (minX + width))` 在增量迭代下语义漂移——
    /// 每次 drag 都拿「上一帧 rect」再算，w 变了之后算出的宽越来越偏（拖 150pt
    /// 只得 75pt）。矩形/马赛克这类「两点定形」必须始终用固定起点做锚。
    ///
    /// - Parameter lockSquare: 按 `⇧` 锁正方形（取长边为边长，保留拖动方向）
    func rectFromPoints(_ start: CGPoint, _ point: CGPoint, lockSquare: Bool = false) -> CGRect {
        guard lockSquare else {
            return CGRect(
                x: min(start.x, point.x), y: min(start.y, point.y),
                width: abs(point.x - start.x), height: abs(point.y - start.y)
            )
        }
        let side = max(abs(point.x - start.x), abs(point.y - start.y))
        let far = CGPoint(
            x: start.x + (point.x < start.x ? -side : side),
            y: start.y + (point.y < start.y ? -side : side)
        )
        return CGRect(
            x: min(start.x, far.x), y: min(start.y, far.y),
            width: side, height: side
        )
    }

    /// 本地选区矩形（Y 向下）→ AppKit 全局（Y 向上）
    func convertToGlobalRect(_ local: CGRect) -> CGRect {
        guard let windowFrame = window?.frame else { return local }
        return CGRect(
            x: windowFrame.minX + local.minX,
            y: windowFrame.maxY - local.maxY,
            width: local.width,
            height: local.height
        )
    }

}
