import AppKit
import Carbon.HIToolbox
import CoreGraphics

@MainActor
extension OverlayView {
    // MARK: - 绘制

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        // 非不透明 wantsLayer 视图在局部 setNeedsDisplay(_:) 时不会自动清零脏区，
        // 必须先清零脏区再重绘，否则半透明蒙层反复叠加发灰且旧角标残留。
        let clearRect = dirtyRect.intersection(bounds)
        if !clearRect.isNull, !clearRect.isEmpty {
            ctx.clear(clearRect)
        }

        if scrollMode {
            if selectionChromeView?.isHidden == false { selectionChromeView?.hide() }
            if selectionBadgeView?.isHidden == false { selectionBadgeView?.hide() }
            if qrQuickActionView?.isHidden == false { qrQuickActionView?.hide() }
            if magnifierView?.isHidden == false { magnifierView?.hide() }
            drawScrollHUD(ctx: ctx)
            return
        }
        switch recordingMode {
        case .active:
            if selectionChromeView?.isHidden == false { selectionChromeView?.hide() }
            if selectionBadgeView?.isHidden == false { selectionBadgeView?.hide() }
            if qrQuickActionView?.isHidden == false { qrQuickActionView?.hide() }
            if magnifierView?.isHidden == false { magnifierView?.hide() }
            return
        case .preparing:
            if selectionChromeView?.isHidden == false { selectionChromeView?.hide() }
            if selectionBadgeView?.isHidden == false { selectionBadgeView?.hide() }
            if qrQuickActionView?.isHidden == false { qrQuickActionView?.hide() }
            if magnifierView?.isHidden == false { magnifierView?.hide() }
            drawRecordingPreparing(ctx: ctx)
            return
        case .none:
            break
        }
        switch phase {
        case .editing:
            if selectionChromeView?.isHidden == false { selectionChromeView?.hide() }
            if selectionBadgeView?.isHidden == false { selectionBadgeView?.hide() }
            if qrQuickActionView?.isHidden == false { qrQuickActionView?.hide() }
            if magnifierView?.isHidden == false { magnifierView?.hide() }
            drawEditor(ctx: ctx)
            _ = drawMCPHintBannerIfNeeded(ctx: ctx)
        default:
            drawAccessibilityHintIfNeeded(ctx: ctx)
            let mcpRect = drawMCPHintBannerIfNeeded(ctx: ctx)
            drawDualDisplayQuickHintIfNeeded(ctx: ctx, mcpBannerRect: mcpRect)
        }
    }

    /// MCP `request_user_capture` 人类在环顶部轻提示条（绝不静默偷截，明确告知用户 Agent 请求）
    @discardableResult
    func drawMCPHintBannerIfNeeded(ctx: CGContext) -> CGRect? {
        guard let raw = mcpHintBannerText?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else { return nil }
        let title = "AI 请求截图：\(raw)  ·  框选确认 / Esc 取消"
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 13, weight: .medium),
            .foregroundColor: NSColor.white.withAlphaComponent(0.96),
        ]
        let attributed = NSAttributedString(string: title, attributes: attrs)
        let textSize = attributed.size()
        let padH: CGFloat = 16
        let padV: CGFloat = 8
        let pillW = min(bounds.width - 40, ceil(textSize.width) + padH * 2)
        let pillH = ceil(textSize.height) + padV * 2
        let pillRect = CGRect(
            x: (bounds.width - pillW) / 2,
            y: 36,
            width: pillW,
            height: pillH
        )

        ctx.saveGState()
        let path = CGPath(roundedRect: pillRect, cornerWidth: pillH / 2, cornerHeight: pillH / 2, transform: nil)
        ctx.addPath(path)
        ctx.setFillColor(NSColor(srgbRed: 0.08, green: 0.10, blue: 0.14, alpha: 0.86).cgColor)
        ctx.fillPath()

        ctx.addPath(path)
        ctx.setStrokeColor(DesignTokens.accent.withAlphaComponent(0.75).cgColor)
        ctx.setLineWidth(1.0)
        ctx.strokePath()
        ctx.restoreGState()

        let drawRect = CGRect(
            x: pillRect.minX + padH,
            y: pillRect.minY + (pillH - textSize.height) / 2,
            width: pillRect.width - padH * 2,
            height: textSize.height
        )
        attributed.draw(in: drawRect)
        return pillRect
    }

    func drawDualDisplayQuickHintIfNeeded(ctx: CGContext, mcpBannerRect: CGRect?) {
        guard dualDisplayQuickHintVisible,
              phase == .waitingForDrag,
              !scrollMode,
              recordingMode == .none else {
            dualDisplayQuickBannerRect = nil
            return
        }

        let title = "按 D 或点击进入「双屏同时录制」"
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 12.5, weight: .medium),
            .foregroundColor: NSColor.white.withAlphaComponent(0.96),
        ]
        let attributed = NSAttributedString(string: title, attributes: attrs)
        let textSize = attributed.size()
        let padH: CGFloat = 16
        let padV: CGFloat = 8
        let pillW = min(bounds.width - 40, ceil(textSize.width) + padH * 2)
        let pillH = ceil(textSize.height) + padV * 2

        let menuBarInset = max(0, (hostScreen?.frame.maxY ?? 0) - (hostScreen?.visibleFrame.maxY ?? 0))
        var pillY = menuBarInset + 16
        if let mcpBannerRect {
            pillY = max(pillY, mcpBannerRect.maxY + 10)
        }
        if let axRect = axHintBannerRect {
            pillY = max(pillY, axRect.maxY + 10)
        }

        let pillRect = CGRect(
            x: ((bounds.width - pillW) / 2).rounded(),
            y: pillY.rounded(),
            width: pillW,
            height: pillH
        )
        dualDisplayQuickBannerRect = pillRect

        ctx.saveGState()
        let path = CGPath(roundedRect: pillRect, cornerWidth: pillH / 2, cornerHeight: pillH / 2, transform: nil)
        ctx.setShadow(offset: CGSize(width: 0, height: 2), blur: 10, color: NSColor.black.withAlphaComponent(0.28).cgColor)
        ctx.addPath(path)
        ctx.setFillColor(NSColor(srgbRed: 0.08, green: 0.10, blue: 0.14, alpha: dualDisplayQuickHovered ? 0.94 : 0.86).cgColor)
        ctx.fillPath()
        ctx.restoreGState()

        ctx.saveGState()
        ctx.addPath(path)
        ctx.setStrokeColor(DesignTokens.accent.withAlphaComponent(dualDisplayQuickHovered ? 0.96 : 0.72).cgColor)
        ctx.setLineWidth(dualDisplayQuickHovered ? 1.5 : 1.0)
        ctx.strokePath()
        ctx.restoreGState()

        let drawRect = CGRect(
            x: pillRect.minX + padH,
            y: pillRect.minY + (pillH - textSize.height) / 2,
            width: pillRect.width - padH * 2,
            height: textSize.height
        )
        attributed.draw(in: drawRect)
    }

    func drawRecordingPreparing(ctx: CGContext) {
        if isDualDisplayFullScreenPreparing {
            let frameRect = bounds.insetBy(dx: 2.0, dy: 2.0)
            ctx.saveGState()
            ctx.setStrokeColor(DesignTokens.statusError.withAlphaComponent(0.92).cgColor)
            ctx.setLineWidth(3.0)
            ctx.stroke(frameRect)
            ctx.restoreGState()

            if let badge = dualDisplayBadgeText, !badge.isEmpty {
                let menuBarInset = max(0, (hostScreen?.frame.maxY ?? 0) - (hostScreen?.visibleFrame.maxY ?? 0))
                let attrs: [NSAttributedString.Key: Any] = [
                    .font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium),
                    .foregroundColor: NSColor.white.withAlphaComponent(0.96),
                ]
                let textSize = (badge as NSString).size(withAttributes: attrs)
                let padH: CGFloat = 12
                let badgeHeight: CGFloat = 28
                let badgeW = min(bounds.width - 32, ceil(textSize.width) + padH * 2)
                let badgeRect = CGRect(
                    x: 16,
                    y: (menuBarInset + 14).rounded(),
                    width: badgeW,
                    height: badgeHeight
                )
                let path = CGPath(roundedRect: badgeRect, cornerWidth: 10, cornerHeight: 10, transform: nil)
                ctx.saveGState()
                ctx.setShadow(offset: CGSize(width: 0, height: 2), blur: 10, color: NSColor.black.withAlphaComponent(0.30).cgColor)
                ctx.setFillColor(NSColor(srgbRed: 24 / 255.0, green: 24 / 255.0, blue: 28 / 255.0, alpha: 0.84).cgColor)
                ctx.addPath(path)
                ctx.fillPath()
                ctx.restoreGState()

                ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.18).cgColor)
                ctx.setLineWidth(0.5)
                ctx.addPath(path)
                ctx.strokePath()

                (badge as NSString).draw(
                    in: CGRect(
                        x: badgeRect.minX + padH,
                        y: badgeRect.minY + (badgeHeight - textSize.height) / 2,
                        width: badgeRect.width - padH * 2,
                        height: textSize.height
                    ),
                    withAttributes: attrs
                )
            }
            return
        }

        ctx.setFillColor(NSColor.black.withAlphaComponent(0.28).cgColor)
        ctx.fill(bounds)
        let rect = recordingRectLocal
        guard rect.width > 0, rect.height > 0 else { return }

        ctx.saveGState()
        ctx.setBlendMode(.clear)
        ctx.fill(rect)
        ctx.restoreGState()

        let outer = rect.insetBy(dx: -1.0, dy: -1.0)
        ctx.setStrokeColor(DesignTokens.statusError.withAlphaComponent(0.92).cgColor)
        ctx.setLineWidth(2.0)
        ctx.stroke(outer)

        drawSelectionHandles(ctx: ctx, rect: rect)

        let scale = hostScreen?.backingScaleFactor ?? 1
        let w = Int((rect.width * scale).rounded())
        let h = Int((rect.height * scale).rounded())
        drawBadge(text: "\(w) × \(h)", below: rect)
    }

    /// 滚动采集态：蒙层 + 挖空采集区（outline/光晕/底缘绿条由 ScrollRegionGlowView 承担，
    /// 帧数/进度由 ScrollCaptureHUDPanel 承担——图层动画不能走 draw 重绘路径）
    func drawScrollHUD(ctx: CGContext) {
        ctx.setFillColor(NSColor.black.withAlphaComponent(0.2).cgColor)
        ctx.fill(bounds)
        guard let rect = scrollRectLocal else { return }
        ctx.saveGState()
        ctx.setBlendMode(.clear)
        ctx.fill(rect)
        ctx.restoreGState()
    }

    static let windowBadgeAttrs: [NSAttributedString.Key: Any] = [
        .font: NSFont.systemFont(ofSize: 11, weight: .medium),
        .foregroundColor: NSColor.white.withAlphaComponent(0.94),
    ]
    static let sizeBadgeAttrs: [NSAttributedString.Key: Any] = [
        .font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .medium),
        .foregroundColor: NSColor.white.withAlphaComponent(0.94),
    ]

    /// GPU 同步：蒙层挖空、悬停高亮/平滑变形与拖拽选框交由 OverlaySelectionChromeView (Render-Server CABasicAnimation)，角标交由 OverlaySelectionBadgeView，单次 CATransaction 原子提交
    func syncSelectionChromeAndScheduleMorphIfNeeded(animated: Bool = true) {
        guard usesGPUSelectionChrome else {
            selectionChromeView?.hide()
            selectionBadgeView?.hide()
            qrQuickActionView?.hide()
            magnifierView?.hide()
            return
        }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }

        if selectionLocal.width > 0 || selectionLocal.height > 0 {
            qrQuickActionView?.hide()
            selectionChromeView?.showDragging(
                dimAlpha: dimAlpha,
                selectionRect: selectionLocal,
                borderWidth: borderWidth
            )
            if phase != .waitingForDrag {
                let scale = hostScreen?.backingScaleFactor ?? window?.backingScaleFactor ?? 2.0
                let w = Int(selectionLocal.width * scale)
                let h = Int(selectionLocal.height * scale)
                let sizeText = "\(w) × \(h) @\(Int(scale))x"
                selectionBadgeView?.update(
                    text: sizeText,
                    anchorRect: selectionLocal,
                    isHoverBadge: false,
                    overlayBounds: bounds,
                    scale: scale,
                    animated: false
                )
            } else {
                selectionBadgeView?.hide()
            }
            return
        }

        let smartCandidate = smartActiveCandidate
        if let targetRect = hoveredLocalRect, (edgeFullScreenHover || smartCandidate != nil) {
            let cornerR: CGFloat = edgeFullScreenHover
                ? 0
                : Self.smartCornerRadius(for: smartCandidate?.kind)
            let fillAlpha: CGFloat = edgeFullScreenHover || Self.isWindowKind(smartCandidate?.kind) ? 0.04 : 0.05
            let fillColor = DesignTokens.accent.withAlphaComponent(fillAlpha).cgColor
            let strokeColor = DesignTokens.accent.withAlphaComponent(0.88).cgColor

            selectionChromeView?.showHover(
                dimAlpha: dimAlpha,
                cutoutRect: targetRect,
                cornerRadius: cornerR,
                fillColor: fillColor,
                strokeColor: strokeColor,
                strokeWidth: 1.5,
                animated: animated
            )

            let scale = hostScreen?.backingScaleFactor ?? window?.backingScaleFactor ?? 2.0
            let label = hoverBadgeLabel(candidate: smartCandidate, rect: targetRect)
            selectionBadgeView?.update(
                text: label.isEmpty ? nil : label,
                anchorRect: targetRect,
                isHoverBadge: true,
                overlayBounds: bounds,
                scale: scale,
                animated: animated
            )
            if !edgeFullScreenHover,
               let candidate = smartCandidate,
               candidate.isBarcode,
               let payload = candidate.barcodePayload,
               !payload.isEmpty {
                qrQuickActionView?.show(
                    payload: payload,
                    anchorLocalRect: targetRect,
                    overlayBounds: bounds,
                    animated: animated
                )
            } else {
                qrQuickActionView?.hide()
            }
            return
        }

        selectionChromeView?.showHover(
            dimAlpha: dimAlpha,
            cutoutRect: nil,
            cornerRadius: 0,
            fillColor: nil,
            strokeColor: nil,
            strokeWidth: 0,
            animated: false
        )
        selectionBadgeView?.hide()
        qrQuickActionView?.hide()
    }

    /// 同步独立放大镜子视图（仅重绘 ~284×236pt 区域，不再污染全屏 OverlayView）
    func syncMagnifier() {
        guard usesGPUSelectionChrome,
              let sampler = frozenSampler,
              let frozen = frozenImage,
              let frame = window?.frame,
              let screen = hostScreen else {
            magnifierView?.hide()
            return
        }
        magnifierView?.update(
            sampler: sampler,
            cursorLocal: cursorLocal,
            overlayBounds: bounds,
            imageSize: CGSize(width: frozen.width, height: frozen.height),
            screenPoints: screen.frame.size,
            globalOrigin: CGPoint(x: frame.minX, y: screen.frame.maxY),
            format: colorCopyFormat,
            recentColors: recentColorHistory
        )
    }

    /// 智能候选圆角：文本行·表格单元格 4 / 列表项·表格行列 5 / 控件·区域·识别块 6 / 表格 8 / 窗口 10 / 整屏 0
    static func smartCornerRadius(for kind: SmartCandidateKind?) -> CGFloat {
        guard let kind else { return 10 }
        switch kind {
        case .textLine, .tableCell: return 4
        case .listItem, .tableRow, .tableColumn: return 5
        case .element, .container, .visualRect: return 6
        case .table: return 8
        case .window: return 10
        case .display: return 0
        }
    }

    /// 是否为窗口层（不依赖 SmartCandidateKind: Equatable 的隐式约定，用模式匹配更稳）
    static func isWindowKind(_ kind: SmartCandidateKind?) -> Bool {
        guard let kind else { return false }
        if case .window = kind { return true }
        return false
    }

    /// 悬停角标文案：保持极简，只显示尺寸（整屏 / 窗口带精简标识，表格带取字快捷键提示，不铺「区域 / 滚轮切层」等冗长提示污染视线）
    func hoverBadgeLabel(candidate: SmartSelectionCandidate?, rect: CGRect) -> String {
        let scale = hostScreen?.backingScaleFactor ?? 1
        let pxW = Int((rect.width * scale).rounded())
        let pxH = Int((rect.height * scale).rounded())
        if edgeFullScreenHover { return "全屏 · \(pxW) × \(pxH)" }
        guard let candidate else { return "" }
        if candidate.isBarcode {
            return "二维码 · \(pxW) × \(pxH)"
        }
        switch candidate.kind {
        case .table, .tableRow, .tableColumn, .tableCell:
            let ocrCombo = AppCoordinatorShared.coordinator?.settings.editorHotkey(for: "ocr") ?? "o"
            let trimmedCombo = ocrCombo.trimmingCharacters(in: .whitespacesAndNewlines)
            let ocrKey = trimmedCombo.isEmpty ? "" : HotkeySpec.compactDisplay(trimmedCombo)
            let kindLabel = candidate.kind.displayName
            if ocrKey.isEmpty {
                return "\(kindLabel) · \(pxW) × \(pxH)"
            }
            return "\(kindLabel) · \(pxW) × \(pxH) · \(ocrKey) 取字"
        case .window where !candidate.ownerName.isEmpty:
            return "\(candidate.ownerName) · \(pxW) × \(pxH)"
        default:
            return "\(pxW) × \(pxH)"
        }
    }

    /// 选区阶段收尾（放大镜已迁至独立 OverlayMagnifierView 子视图，保留空方法兼容）
    func drawSelectionOverlays(ctx: CGContext, dirtyRect: NSRect) {
    }

    // MARK: - 辅助功能权限轻提示条

    /// 未授权时的温和提示（不阻断截图）：点击主区 = 退出遮罩 + 直达系统设置辅助功能页；
    /// 点 × = 以后不再提示。绘制时顺手缓存两个命中矩形供 mouseDown/mouseMoved 用。
    func drawAccessibilityHintIfNeeded(ctx: CGContext) {
        guard shouldShowAXHint else {
            axHintBannerRect = nil
            axHintCloseRect = nil
            return
        }

        let text = "未开启辅助功能 · 点击去开启，可精准识别表格与网页元素"
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byTruncatingTail
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 12, weight: .medium),
            .foregroundColor: NSColor.white.withAlphaComponent(0.94),
            .paragraphStyle: paragraph,
        ]
        let textSize = (text as NSString).size(withAttributes: attrs)

        let height: CGFloat = 32
        let padLeft: CGFloat = 14
        let gap: CGFloat = 10
        let closeWidth: CGFloat = 26
        let padRight: CGFloat = 6
        let available = max(80, bounds.width - 24)
        let textWidth = min(ceil(textSize.width), available - padLeft - gap - 1 - gap - closeWidth - padRight)
        let width = padLeft + textWidth + gap + 1 + gap + closeWidth + padRight
        let bannerRect = CGRect(
            x: ((bounds.width - width) / 2).rounded(),
            y: 22,
            width: width,
            height: height
        )
        let dividerX = bannerRect.minX + padLeft + textWidth + gap
        let closeRect = CGRect(x: dividerX + 1 + gap, y: bannerRect.minY, width: closeWidth, height: height)
        axHintBannerRect = bannerRect
        axHintCloseRect = closeRect

        // 1. 深色半透胶囊 + 细白边（与工具栏胶囊同一族，不压住视觉焦点）
        let path = CGPath(roundedRect: bannerRect, cornerWidth: 16, cornerHeight: 16, transform: nil)
        ctx.saveGState()
        ctx.setShadow(offset: CGSize(width: 0, height: 2), blur: 10, color: NSColor.black.withAlphaComponent(0.26).cgColor)
        ctx.setFillColor(NSColor(white: 0.10, alpha: 0.84).cgColor)
        ctx.addPath(path)
        ctx.fillPath()
        ctx.restoreGState()
        ctx.setStrokeColor(NSColor(white: 1, alpha: 0.16).cgColor)
        ctx.setLineWidth(0.5)
        ctx.addPath(path)
        ctx.strokePath()

        // 2. 主文案
        (text as NSString).draw(
            in: CGRect(
                x: bannerRect.minX + padLeft,
                y: bannerRect.minY + (height - textSize.height) / 2,
                width: textWidth,
                height: textSize.height
            ),
            withAttributes: attrs
        )

        // 3. 分隔线 + 关闭按钮 ×
        ctx.setStrokeColor(NSColor(white: 1, alpha: 0.16).cgColor)
        ctx.setLineWidth(1)
        ctx.move(to: CGPoint(x: dividerX.rounded() + 0.5, y: bannerRect.minY + 9))
        ctx.addLine(to: CGPoint(x: dividerX.rounded() + 0.5, y: bannerRect.maxY - 9))
        ctx.strokePath()

        let closeAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 13, weight: .semibold),
            .foregroundColor: NSColor.white.withAlphaComponent(0.72),
        ]
        let closeText = "×" as NSString
        let closeSize = closeText.size(withAttributes: closeAttrs)
        closeText.draw(
            at: CGPoint(
                x: (closeRect.midX - closeSize.width / 2).rounded(),
                y: (closeRect.midY - closeSize.height / 2).rounded()
            ),
            withAttributes: closeAttrs
        )
    }

    /// 点击主文案：先退出截图遮罩，再打开「系统设置 → 隐私与安全性 → 辅助功能」
    /// （用户主动点击才允许弹系统确认框，符合全局权限纪律）
    func activateAccessibilityHint() {
        Log.event(.overlay, "overlay.axhint.openSettings", ["trusted": "\(axTrusted)"])
        controller.cancelWithoutRestoringFocus()
        AccessibilityPermission.requestAndOpenSettings()
    }

    /// 点击 ×：本次及以后不再提示（不影响继续截图）
    func dismissAccessibilityHint() {
        UserDefaults.standard.set(true, forKey: Self.axHintDismissedKey)
        axHintDismissed = true
        axHintBannerRect = nil
        axHintCloseRect = nil
        axHintHovered = false
        NSCursor.crosshair.set()
        needsDisplay = true
        Log.event(.overlay, "overlay.axhint.dismissed")
    }

    /// 编辑阶段：选区外蒙层 + 选区内冻结底图 + 标注层
    /// move 手势期间的实时取景：当前选区在冻结帧上的对应区域
    /// （整像素对齐裁剪 + 1:1 绘制矩形，采样每帧稳定不抖）
    func liveFrozenCrop() -> (crop: CGImage, drawRect: CGRect)? {
        guard let window = window, let frozen = frozenImage, bounds.width > 0 else { return nil }
        // editorRectLocal（视图 Y-down）→ 屏全局（Y-up）
        let global = CGRect(
            x: window.frame.minX + editorRectLocal.minX,
            y: window.frame.maxY - editorRectLocal.maxY,
            width: editorRectLocal.width, height: editorRectLocal.height)
        // 屏 → 冻结帧像素（frozen 与 window.frame 同区域 1:1 像素比例）
        let sx = CGFloat(frozen.width) / max(1, window.frame.width)
        let sy = CGFloat(frozen.height) / max(1, window.frame.height)
        // ⚠️ 坐标两坑（用户镜像病例「左下→右上」两个 y 方向都复现过）：
        // ① CGImage.cropping 原点在**左上**（Y-down；crop_test3 实测铁证）
        //   —— y 从顶部量，与 controller.pixelRect 同公式
        // ② 真根因在绘制 CTM（drawEditor liveCrop 路径已补内层平移）：
        //   翻转围绕已平移原点致 draw rect.y 语义反转 = 垂直镜像
        var px = CGRect(
            x: (global.minX - window.frame.minX) * sx,
            y: (window.frame.maxY - global.maxY) * sy,
            width: global.width * sx, height: global.height * sy)
        // 防御：clamp 进位图边界（越界裁剪返 nil → 回退旧路径贴图）
        px = px.intersection(CGRect(x: 0, y: 0, width: CGFloat(frozen.width), height: CGFloat(frozen.height)))
        guard !px.isNull, px.width >= 1, px.height >= 1 else { return nil }
        // 整像素对齐（用户病例「取景框画面热空气扭曲」）：浮点裁剪 rect +
        // nearest 采样 = 每帧采样网格亚像素跳变 → 内容热浪般扭动。取整后
        // 每帧采样点集稳定；绘制矩形从像素反算回点（1:1 无拉伸）——clip 仍
        // 用 editorRectLocal（视觉框精确跟手，内容 0.5pt 内的对齐差不可见）
        px = px.integral
        // 绘制 rect（视图点，从顶部量——与 px 同向）：像素 ÷ 比例
        let drawRect = CGRect(
            x: px.minX / sx, y: px.minY / sy,
            width: px.width / sx, height: px.height / sy)
        guard let crop = frozen.cropping(to: px) else { return nil }
        return (crop, drawRect)
    }

    func drawEditor(ctx: CGContext) {
        guard let session = editorSession else { return }

        let backdropLayout = session.currentBackdropLayout(for: editorRectLocal.size)
        let backdropRectLocal: CGRect?
        let cardRectLocal: CGRect?
        if let layout = backdropLayout {
            let backdropOrigin = CGPoint(
                x: editorRectLocal.minX - layout.imageRect.minX,
                y: editorRectLocal.minY - layout.imageRect.minY
            )
            backdropRectLocal = CGRect(origin: backdropOrigin, size: layout.canvasSize)
            cardRectLocal = layout.cardRect.offsetBy(dx: backdropOrigin.x, dy: backdropOrigin.y)
        } else {
            backdropRectLocal = nil
            cardRectLocal = nil
        }

        // 1. 选区外蒙层（比选区阶段浅，弱化干扰；开启画框时按画框总画布挖空）
        ctx.setFillColor(NSColor.black.withAlphaComponent(dimAlpha * 0.7).cgColor)
        ctx.fill(bounds)
        ctx.saveGState()
        ctx.setBlendMode(.clear)
        ctx.fill(backdropRectLocal ?? editorRectLocal)
        ctx.restoreGState()

        if let layout = backdropLayout, let backdropRect = backdropRectLocal, let cardRect = cardRectLocal {
            // 1.1 画框渐变背景
            CGRenderer.drawBackdropBackground(
                style: session.backdropStyle,
                in: backdropRect,
                context: ctx,
                contextIsYDown: true
            )
            // 1.2 圆角卡片双层柔影与可选边缘主色均衡内衬底
            let cushionColor = layout.balanceInset > 0 ? session.backdropEdgeColor() : nil
            CGRenderer.drawBackdropCardChrome(
                cardRect: cardRect,
                cornerRadius: layout.cornerRadius,
                isDarkBackdrop: session.backdropStyle.preset.isDark,
                cushionColor: cushionColor,
                context: ctx,
                contextIsYDown: true
            )
        }

        // 2. 选区内画面：
        // - 冻结桌面态且无马赛克（或正处于移动/缩放框选期间，未开画框）：
        //   底层 GPU `frozenBackdropView` 已经按 1:1 屏幕坐标静止托管完整冻结帧，
        //   上方 `.clear` 挖空直接透出绝对静止的原生画面——彻底根除 `liveFrozenCrop`
        //   每帧裁剪 + nearest 亚像素重采样导致的「移动选框时背后文字轻微变形/热浪抖动」；
        // - 开启画框时底下已铺渐变与卡片背景，必须绘制位图底图；
        // - 独立外源图（frozenImage == nil）或静止态含马赛克：正常绘制 `baseForDraw`。
        let annotations: [AnnotationModel] = {
            var items = session.store.annotations
            // 原地改字：先撤下那条已落盘文字，避免输入框底下重影（Esc 取消则原样恢复显示）
            if let reedit = editingTextAnnotationIndex, items.indices.contains(reedit) {
                items.remove(at: reedit)
            }
            if let pending = pendingAnnotation { items.append(pending) }
            return items
        }()
        let hasMosaic = annotations.contains { annotation in
            if case .mosaic = annotation.shape { return true }
            return false
        }
        let isDraggingBox: Bool
        let annotationOrigin: CGPoint
        switch editGesture {
        case .move(let startRect, _), .resize(_, let startRect):
            isDraggingBox = true
            annotationOrigin = (frozenImage != nil) ? startRect.origin : editorRectLocal.origin
        case .none, .editAnnotation:
            isDraggingBox = false
            annotationOrigin = editorRectLocal.origin
        }

        if let layout = backdropLayout, let cardRect = cardRectLocal {
            let cardPath = CGPath(
                roundedRect: cardRect,
                cornerWidth: layout.cornerRadius,
                cornerHeight: layout.cornerRadius,
                transform: nil
            )
            ctx.saveGState()
            ctx.addPath(cardPath)
            ctx.clip()
        }

        let needsBitmapDraw = (backdropLayout != nil) || (frozenImage == nil) || (hasMosaic && !isDraggingBox)
        if needsBitmapDraw {
            if backdropLayout != nil, frozenImage != nil, isDraggingBox, let liveCrop = liveFrozenCrop() {
                ctx.saveGState()
                ctx.clip(to: editorRectLocal)
                let drawRect = liveCrop.drawRect
                ctx.translateBy(x: drawRect.minX, y: drawRect.maxY)
                ctx.scaleBy(x: 1, y: -1)
                ctx.translateBy(x: -drawRect.minX, y: -drawRect.minY)
                ctx.interpolationQuality = .none
                ctx.draw(liveCrop.crop, in: drawRect)
                ctx.restoreGState()
            } else {
                let baseForDraw: CGImage
                if hasMosaic {
                    var mosaicEntries: [MosaicPreviewEntry] = []
                    mosaicEntries.reserveCapacity(annotations.count)
                    for annotation in annotations {
                        if case .mosaic(let rect) = annotation.shape {
                            mosaicEntries.append(MosaicPreviewEntry(
                                rect: rect,
                                strokeWidth: annotation.strokeWidth,
                                style: annotation.redactStyle
                            ))
                        }
                    }
                    let cacheKey = MosaicPreviewCacheKey(scale: session.scale, entries: mosaicEntries)
                    if cachedMosaicBaseImage === session.baseImage,
                       cachedMosaicKey == cacheKey,
                       let cached = cachedMosaicImage {
                        baseForDraw = cached
                    } else {
                        let rendered = CGRenderer.renderMosaicPreview(
                            base: session.baseImage, annotations: annotations, scale: session.scale
                        )
                        cachedMosaicBaseImage = session.baseImage
                        cachedMosaicKey = cacheKey
                        cachedMosaicImage = rendered
                        baseForDraw = rendered
                    }
                } else {
                    clearMosaicPreviewCache()
                    baseForDraw = session.baseImage
                }
                if isStandaloneImage && backdropLayout == nil {
                    ctx.saveGState()
                    ctx.setShadow(
                        offset: CGSize(width: 0, height: 10),
                        blur: 28,
                        color: NSColor.black.withAlphaComponent(0.28).cgColor
                    )
                    ctx.setFillColor(NSColor.black.withAlphaComponent(0.01).cgColor)
                    ctx.fill(editorRectLocal)
                    ctx.restoreGState()
                }
                ctx.saveGState()
                ctx.clip(to: editorRectLocal)
                ctx.translateBy(x: editorRectLocal.minX, y: editorRectLocal.maxY)
                ctx.scaleBy(x: 1, y: -1)
                ctx.translateBy(x: -editorRectLocal.minX, y: -editorRectLocal.minY)
                let backing = window?.backingScaleFactor ?? 2
                let exact1to1 = abs(editorRectLocal.width * backing - CGFloat(baseForDraw.width)) < 1.5
                    && abs(editorRectLocal.height * backing - CGFloat(baseForDraw.height)) < 1.5
                ctx.interpolationQuality = exact1to1 ? .none : .high
                ctx.draw(baseForDraw, in: editorRectLocal)
                ctx.restoreGState()
            }
        }

        // 3. 标注层（移动/缩放取景框时锚定 startRect.origin，使既有标注钉死在屏幕内容上不漂移）
        ctx.saveGState()
        ctx.clip(to: editorRectLocal)
        ctx.translateBy(x: annotationOrigin.x, y: annotationOrigin.y)
        CGRenderer.render(
            annotations: annotations,
            in: editorRectLocal.size,
            context: ctx,
            contextIsYDown: true,
            scale: session.scale
        )

        // 3.4 像素测距实时辅助线（F6，仅屏幕预览，绝不入导出图）
        if isRulerActive, !isDraggingBox, pendingAnnotation == nil {
            drawLiveRulerPreview(in: ctx, session: session)
        }

        // 3.5 自动脱敏视觉反馈（仅屏幕展示，绝不入导出图）：刚命中时的轻蓝闪框 + 悬停可点消虚线框
        if !flashedAutoRedactRects.isEmpty {
            ctx.saveGState()
            ctx.setStrokeColor(DesignTokens.accent.withAlphaComponent(0.85).cgColor)
            ctx.setFillColor(DesignTokens.accent.withAlphaComponent(0.10).cgColor)
            ctx.setLineWidth(1.5)
            for r in flashedAutoRedactRects {
                let p = CGPath(roundedRect: r, cornerWidth: 3, cornerHeight: 3, transform: nil)
                ctx.addPath(p)
                ctx.fillPath()
                ctx.addPath(p)
                ctx.strokePath()
            }
            ctx.restoreGState()
        }
        if let hoveredRect = hoveredAutoRedactRect, !isDraggingBox {
            ctx.saveGState()
            let p = CGPath(roundedRect: hoveredRect.insetBy(dx: 0.5, dy: 0.5), cornerWidth: 3, cornerHeight: 3, transform: nil)
            ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.92).cgColor)
            ctx.setLineWidth(1.25)
            ctx.setLineDash(phase: 0, lengths: [3.5, 2.5])
            ctx.addPath(p)
            ctx.strokePath()
            ctx.restoreGState()
        }

        // 3.6 已画标注二次编辑视觉反馈（悬停浅蓝细虚框 / 选中蓝虚框 + 操控柄；同样不入导出图）
        drawAnnotationEditingDecorations(ctx: ctx)
        ctx.restoreGState()

        if let layout = backdropLayout, let cardRect = cardRectLocal {
            ctx.restoreGState()
            CGRenderer.drawBackdropCardHairline(
                cardRect: cardRect,
                cornerRadius: layout.cornerRadius,
                isDarkBackdrop: session.backdropStyle.preset.isDark,
                lineWidth: 0.5,
                context: ctx
            )
        }

        // 4. 选区边界与画框外沿 0.5pt 边界线
        if let backdropRect = backdropRectLocal {
            ctx.saveGState()
            ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.32).cgColor)
            ctx.setLineWidth(0.5)
            ctx.stroke(backdropRect.insetBy(dx: 0.25, dy: 0.25))
            ctx.restoreGState()

            if hoverEdge != nil || isDraggingBox {
                ctx.setStrokeColor(NSColor.black.withAlphaComponent(0.18).cgColor)
                ctx.setLineWidth(borderWidth + 0.5)
                ctx.stroke(editorRectLocal)
                ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.85).cgColor)
                ctx.setLineWidth(0.75)
                ctx.stroke(editorRectLocal)
            } else {
                ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.24).cgColor)
                ctx.setLineWidth(0.5)
                ctx.stroke(editorRectLocal)
            }
        } else {
            ctx.setStrokeColor(NSColor.black.withAlphaComponent(0.24).cgColor)
            ctx.setLineWidth(borderWidth + 1.0)
            ctx.stroke(editorRectLocal)
            ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.90).cgColor)
            ctx.setLineWidth(1.0)
            ctx.stroke(editorRectLocal)
        }

        // 4.7 编辑器顶部轻提示胶囊（如「已自动脱敏 3 处 · 单击可取消」）
        if let toast = editorToastText {
            drawEditorToastPill(text: toast, in: backdropRectLocal ?? editorRectLocal, ctx: ctx)
        }

        // 4.5 手柄（Apple Preview / Keynote 圆形精致手柄）
        drawSelectionHandles(ctx: ctx)

        // 4.6 独立外源图缩放比例浮标（缩放时浮在可视画布右上角，1s 后自动淡隐）
        if let zoomText = standaloneZoomHudText {
            let visibleCanvas = (backdropRectLocal ?? editorRectLocal).intersection(bounds.insetBy(dx: 12, dy: 12))
            if !visibleCanvas.isNull, visibleCanvas.width >= 60, visibleCanvas.height >= 40 {
                drawZoomPill(text: zoomText, in: visibleCanvas, ctx: ctx)
            }
        }

        // 5. 提示条已移除（病例：长条提示与工具栏重叠、压住按钮，原型 scene 03 也没有它；
        //    快捷键教学放设置面板与首次引导，不占编辑画布）
    }

    // MARK: - 像素测距实时探测与预览（F6）

    func toggleRulerMode() -> Bool {
        guard phase == .editing, !scrollMode, recordingMode == .none else { return false }
        isRulerModeToggled.toggle()
        if isRulerModeToggled {
            commitTextFieldIfNeeded()
            selectedAnnotationIndex = nil
            hoveredAnnotationIndex = nil
            hoveredAnnotationHandle = nil
            updateRulerProbe(at: cursorLocal)
        } else if !controlKeyHeldInEditor {
            currentRulerProbe = nil
            rulerMouseDownStart = nil
            rulerMouseDownProbe = nil
        }
        needsDisplay = true
        return isRulerModeToggled
    }

    @discardableResult
    func exitRulerModeIfNeeded() -> Bool {
        guard isRulerModeToggled else { return false }
        isRulerModeToggled = false
        if !controlKeyHeldInEditor {
            currentRulerProbe = nil
        }
        rulerMouseDownStart = nil
        rulerMouseDownProbe = nil
        controller.setRulerModeFromOverlay(false)
        needsDisplay = true
        return true
    }

    func rulerGrayImageDidBecomeReady() {
        guard isRulerActive else { return }
        updateRulerProbe(at: cursorLocal)
        needsDisplay = true
    }

    func resetRulerState() {
        isRulerModeToggled = false
        controlKeyHeldInEditor = false
        shiftKeyHeldInEditor = false
        currentRulerProbe = nil
        rulerMouseDownStart = nil
        rulerMouseDownProbe = nil
    }

    func updateRulerProbe(at local: CGPoint) {
        guard isRulerActive, editorRectLocal.contains(local) else {
            if currentRulerProbe != nil {
                currentRulerProbe = nil
                needsDisplay = true
            }
            return
        }
        guard let scene = controller.currentEditorRulerScene() else {
            return
        }
        let annotPt = localToAnnotation(local)
        let next = PixelRulerProbe.probe(at: annotPt, in: scene)
        if next != currentRulerProbe {
            currentRulerProbe = next
            needsDisplay = true
        }
    }

    func drawLiveRulerPreview(in ctx: CGContext, session: EditorSession) {
        let showPx = shiftKeyHeldInEditor || NSEvent.modifierFlags.contains(.shift)
        let accentLine = NSColor(srgbRed: 1.0, green: 59 / 255.0, blue: 48 / 255.0, alpha: 0.94)
        let accentPill = NSColor(srgbRed: 1.0, green: 59 / 255.0, blue: 48 / 255.0, alpha: 0.96)
        let darkGlassPrimary = NSColor(srgbRed: 28 / 255.0, green: 28 / 255.0, blue: 30 / 255.0, alpha: 0.84)
        let darkGlassSecondary = NSColor(srgbRed: 28 / 255.0, green: 28 / 255.0, blue: 30 / 255.0, alpha: 0.80)
        let canvasBounds = CGRect(origin: .zero, size: session.selectionGlobal.size)

        guard let probe = currentRulerProbe else {
            // 弱对比渐变底色未命中边缘：在光标处画克制十字准星提示可自由拖拽测距
            guard editorRectLocal.contains(cursorLocal) else { return }
            let pt = localToAnnotation(cursorLocal)
            ctx.saveGState()
            ctx.setStrokeColor(accentLine.withAlphaComponent(0.75).cgColor)
            ctx.setLineWidth(1.0)
            ctx.move(to: CGPoint(x: pt.x - 8, y: pt.y))
            ctx.addLine(to: CGPoint(x: pt.x + 8, y: pt.y))
            ctx.move(to: CGPoint(x: pt.x, y: pt.y - 8))
            ctx.addLine(to: CGPoint(x: pt.x, y: pt.y + 8))
            ctx.strokePath()
            ctx.restoreGState()
            return
        }

        // Mode A：锁定表格单元格或闭合 UI 容器外框（外置尺寸线 + 零遮挡双胶囊）
        if let box = probe.lockedRect {
            drawLockedBoxRulerPreview(
                box: box,
                primaryAxis: probe.primary.axis,
                canvasBounds: canvasBounds,
                scale: session.scale,
                showPixels: showPx,
                accentLine: accentLine,
                accentPill: accentPill,
                darkGlassPill: darkGlassPrimary,
                in: ctx
            )
            return
        }

        // Mode B：自由间距探测（统一红线主轴 + 克制虚线辅轴 + 零碰撞胶囊）
        let secondarySpan: PixelRulerSpan? = {
            if let h = probe.horizontal, h != probe.primary { return h }
            if let v = probe.vertical, v != probe.primary { return v }
            return nil
        }()

        if let sec = secondarySpan {
            drawAxisHairlineSpan(
                sec,
                color: accentLine.withAlphaComponent(0.32),
                lineWidth: 0.75,
                capHalf: 3.0,
                dashed: true,
                in: ctx
            )
        }

        drawAxisHairlineSpan(
            probe.primary,
            color: accentLine,
            lineWidth: 1.25,
            capHalf: 5.0,
            dashed: false,
            in: ctx
        )

        let primaryLabel = AnnotationModel.formattedRulerLabel(
            from: probe.primary.from,
            to: probe.primary.to,
            scale: session.scale,
            showPixels: showPx
        )
        let primaryLayout = measureRulerPill(label: primaryLabel, fontSize: 11, padH: 6, padV: 2)
        let primaryPillRect = offsetRulerPillRect(
            for: probe.primary,
            pillSize: primaryLayout.size,
            horizontalOffset: 14,
            verticalPad: 8,
            in: canvasBounds
        )
        drawRulerPill(
            label: primaryLabel,
            layout: primaryLayout,
            rect: primaryPillRect,
            fillColor: accentPill,
            strokeColor: NSColor.white.withAlphaComponent(0.90),
            strokeWidth: 0.75,
            in: ctx
        )

        if let sec = secondarySpan {
            let secLabel = AnnotationModel.formattedRulerLabel(
                from: sec.from,
                to: sec.to,
                scale: session.scale,
                showPixels: showPx
            )
            let secLayout = measureRulerPill(label: secLabel, fontSize: 10, padH: 5, padV: 2)
            let secPillRect = offsetRulerPillRect(
                for: sec,
                pillSize: secLayout.size,
                horizontalOffset: 13,
                verticalPad: 7,
                in: canvasBounds
            )
            if !secPillRect.insetBy(dx: -6, dy: -6).intersects(primaryPillRect),
               !secPillRect.insetBy(dx: -4, dy: -4).contains(probe.anchor) {
                drawRulerPill(
                    label: secLabel,
                    layout: secLayout,
                    rect: secPillRect,
                    fillColor: darkGlassSecondary,
                    strokeColor: NSColor.white.withAlphaComponent(0.22),
                    strokeWidth: 0.5,
                    in: ctx
                )
            }
        }

        // 锚点微圆点（4pt 直径，白底红边）
        ctx.saveGState()
        let dotRect = CGRect(x: probe.anchor.x - 2.0, y: probe.anchor.y - 2.0, width: 4.0, height: 4.0)
        ctx.setFillColor(NSColor.white.cgColor)
        ctx.fillEllipse(in: dotRect)
        ctx.setStrokeColor(accentLine.cgColor)
        ctx.setLineWidth(1.0)
        ctx.strokeEllipse(in: dotRect)
        ctx.restoreGState()
    }

    func drawLockedBoxRulerPreview(
        box: CGRect,
        primaryAxis: PixelRulerAxis,
        canvasBounds: CGRect,
        scale: CGFloat,
        showPixels: Bool,
        accentLine: NSColor,
        accentPill: NSColor,
        darkGlassPill: NSColor,
        in ctx: CGContext
    ) {
        // 1. 轻透红底 + 1pt 精准内贴合框线
        ctx.saveGState()
        ctx.setFillColor(NSColor(srgbRed: 1.0, green: 59 / 255.0, blue: 48 / 255.0, alpha: 0.045).cgColor)
        ctx.fill(box)
        ctx.setStrokeColor(accentLine.cgColor)
        ctx.setLineWidth(1.0)
        let strokeBox = (box.width >= 2 && box.height >= 2) ? box.insetBy(dx: 0.5, dy: 0.5) : box
        ctx.stroke(strokeBox)
        ctx.restoreGState()

        let guideGap: CGFloat = 7
        let tickHalf: CGFloat = 4
        let isHorizontalPrimary = (primaryAxis == .horizontal)

        // 2. 外置宽度标线与胶囊
        let widthLabel = AnnotationModel.formattedRulerLabel(
            from: CGPoint(x: box.minX, y: box.minY),
            to: CGPoint(x: box.maxX, y: box.minY),
            scale: scale,
            showPixels: showPixels
        )
        let wLayout = measureRulerPill(label: widthLabel, fontSize: isHorizontalPrimary ? 11 : 10, padH: isHorizontalPrimary ? 6 : 5, padV: 2)
        let topGuideY = box.minY - guideGap
        let flipWidthBelow = (topGuideY - 22 < canvasBounds.minY + 4)
            && (box.maxY + guideGap + wLayout.size.height + 12 <= canvasBounds.maxY - 4)
        let rawWGuideY = flipWidthBelow ? (box.maxY + guideGap) : topGuideY
        let wGuideY = min(max(rawWGuideY, canvasBounds.minY + 2), max(canvasBounds.minY + 2, canvasBounds.maxY - 2))

        ctx.saveGState()
        ctx.setStrokeColor(accentLine.cgColor)
        ctx.setLineWidth(1.0)
        ctx.move(to: CGPoint(x: box.minX, y: wGuideY))
        ctx.addLine(to: CGPoint(x: box.maxX, y: wGuideY))
        ctx.move(to: CGPoint(x: box.minX, y: wGuideY - tickHalf))
        ctx.addLine(to: CGPoint(x: box.minX, y: wGuideY + tickHalf))
        ctx.move(to: CGPoint(x: box.maxX, y: wGuideY - tickHalf))
        ctx.addLine(to: CGPoint(x: box.maxX, y: wGuideY + tickHalf))
        ctx.strokePath()
        ctx.restoreGState()

        let wPillOutward = max(11, wLayout.size.height * 0.5 + 5)
        let wPillCenter = CGPoint(
            x: box.midX,
            y: flipWidthBelow ? (wGuideY + wPillOutward) : (wGuideY - wPillOutward)
        )
        let wPillRect = clampedPillRect(center: wPillCenter, size: wLayout.size, in: canvasBounds, margin: 4)

        // 3. 外置高度标线与胶囊
        let heightLabel = AnnotationModel.formattedRulerLabel(
            from: CGPoint(x: box.minX, y: box.minY),
            to: CGPoint(x: box.minX, y: box.maxY),
            scale: scale,
            showPixels: showPixels
        )
        let hLayout = measureRulerPill(label: heightLabel, fontSize: isHorizontalPrimary ? 10 : 11, padH: isHorizontalPrimary ? 5 : 6, padV: 2)
        let rightGuideX = box.maxX + guideGap
        let flipHeightLeft = (rightGuideX + hLayout.size.width + 14 > canvasBounds.maxX - 4)
            && (box.minX - guideGap - hLayout.size.width - 14 >= canvasBounds.minX + 4)
        let rawHGuideX = flipHeightLeft ? (box.minX - guideGap) : rightGuideX
        let hGuideX = min(max(rawHGuideX, canvasBounds.minX + 2), max(canvasBounds.minX + 2, canvasBounds.maxX - 2))

        ctx.saveGState()
        ctx.setStrokeColor(accentLine.cgColor)
        ctx.setLineWidth(1.0)
        ctx.move(to: CGPoint(x: hGuideX, y: box.minY))
        ctx.addLine(to: CGPoint(x: hGuideX, y: box.maxY))
        ctx.move(to: CGPoint(x: hGuideX - tickHalf, y: box.minY))
        ctx.addLine(to: CGPoint(x: hGuideX + tickHalf, y: box.minY))
        ctx.move(to: CGPoint(x: hGuideX - tickHalf, y: box.maxY))
        ctx.addLine(to: CGPoint(x: hGuideX + tickHalf, y: box.maxY))
        ctx.strokePath()
        ctx.restoreGState()

        let hPillOutward = hLayout.size.width * 0.5 + 6
        let hPillCenter = CGPoint(
            x: flipHeightLeft ? (hGuideX - hPillOutward) : (hGuideX + hPillOutward),
            y: box.midY
        )
        var hPillRect = clampedPillRect(center: hPillCenter, size: hLayout.size, in: canvasBounds, margin: 4)
        if wPillRect.insetBy(dx: -4, dy: -4).intersects(hPillRect) {
            let nudgedY = flipWidthBelow
                ? (wPillRect.minY - 4 - hLayout.size.height * 0.5)
                : (wPillRect.maxY + 4 + hLayout.size.height * 0.5)
            hPillRect = clampedPillRect(
                center: CGPoint(x: hPillRect.midX, y: nudgedY),
                size: hLayout.size,
                in: canvasBounds,
                margin: 4
            )
        }

        drawRulerPill(
            label: widthLabel,
            layout: wLayout,
            rect: wPillRect,
            fillColor: isHorizontalPrimary ? accentPill : darkGlassPill,
            strokeColor: isHorizontalPrimary ? NSColor.white.withAlphaComponent(0.90) : NSColor.white.withAlphaComponent(0.24),
            strokeWidth: isHorizontalPrimary ? 0.75 : 0.5,
            in: ctx
        )
        drawRulerPill(
            label: heightLabel,
            layout: hLayout,
            rect: hPillRect,
            fillColor: isHorizontalPrimary ? darkGlassPill : accentPill,
            strokeColor: isHorizontalPrimary ? NSColor.white.withAlphaComponent(0.24) : NSColor.white.withAlphaComponent(0.90),
            strokeWidth: isHorizontalPrimary ? 0.5 : 0.75,
            in: ctx
        )
    }

    func drawAxisHairlineSpan(
        _ span: PixelRulerSpan,
        color: NSColor,
        lineWidth: CGFloat,
        capHalf: CGFloat,
        dashed: Bool,
        in ctx: CGContext
    ) {
        let isHorizontal = (span.axis == .horizontal)
        let nx: CGFloat = isHorizontal ? 0 : 1
        let ny: CGFloat = isHorizontal ? -1 : 0

        ctx.saveGState()
        ctx.setStrokeColor(color.cgColor)
        ctx.setLineWidth(lineWidth)
        if dashed {
            ctx.setLineDash(phase: 0, lengths: [3, 2])
        }
        ctx.move(to: span.from)
        ctx.addLine(to: span.to)
        ctx.strokePath()
        ctx.setLineDash(phase: 0, lengths: [])
        ctx.move(to: CGPoint(x: span.from.x - nx * capHalf, y: span.from.y - ny * capHalf))
        ctx.addLine(to: CGPoint(x: span.from.x + nx * capHalf, y: span.from.y + ny * capHalf))
        ctx.move(to: CGPoint(x: span.to.x - nx * capHalf, y: span.to.y - ny * capHalf))
        ctx.addLine(to: CGPoint(x: span.to.x + nx * capHalf, y: span.to.y + ny * capHalf))
        ctx.strokePath()
        ctx.restoreGState()
    }

    struct RulerPillLayout {
        let size: CGSize
        let textSize: CGSize
        let padH: CGFloat
        let attrs: [NSAttributedString.Key: Any]
    }

    func measureRulerPill(label: String, fontSize: CGFloat, padH: CGFloat, padV: CGFloat) -> RulerPillLayout {
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedSystemFont(ofSize: fontSize, weight: .semibold),
            .foregroundColor: NSColor.white,
        ]
        let textSize = (label as NSString).size(withAttributes: attrs)
        let pillW = ceil(textSize.width + padH * 2)
        let pillH = ceil(textSize.height + padV * 2)
        return RulerPillLayout(
            size: CGSize(width: pillW, height: pillH),
            textSize: textSize,
            padH: padH,
            attrs: attrs
        )
    }

    func offsetRulerPillRect(
        for span: PixelRulerSpan,
        pillSize: CGSize,
        horizontalOffset: CGFloat,
        verticalPad: CGFloat,
        in canvasBounds: CGRect
    ) -> CGRect {
        let mid = CGPoint(x: (span.from.x + span.to.x) * 0.5, y: (span.from.y + span.to.y) * 0.5)
        var center: CGPoint
        if span.axis == .horizontal {
            let upY = mid.y - horizontalOffset
            let flipDown = (upY - pillSize.height * 0.5 < canvasBounds.minY + 4)
                && (mid.y + horizontalOffset + pillSize.height * 0.5 <= canvasBounds.maxY - 4)
            center = CGPoint(x: mid.x, y: flipDown ? (mid.y + horizontalOffset) : upY)
        } else {
            let rightOffset = pillSize.width * 0.5 + verticalPad
            let flipLeft = (mid.x + rightOffset + pillSize.width * 0.5 > canvasBounds.maxX - 4)
                && (mid.x - rightOffset - pillSize.width * 0.5 >= canvasBounds.minX + 4)
            center = CGPoint(x: flipLeft ? (mid.x - rightOffset) : (mid.x + rightOffset), y: mid.y)
        }
        return clampedPillRect(center: center, size: pillSize, in: canvasBounds, margin: 4)
    }

    func clampedPillRect(center: CGPoint, size: CGSize, in bounds: CGRect, margin: CGFloat) -> CGRect {
        let minX = bounds.minX + size.width * 0.5 + margin
        let maxX = max(minX, bounds.maxX - size.width * 0.5 - margin)
        let minY = bounds.minY + size.height * 0.5 + margin
        let maxY = max(minY, bounds.maxY - size.height * 0.5 - margin)
        let cx = min(max(center.x, minX), maxX)
        let cy = min(max(center.y, minY), maxY)
        return CGRect(x: cx - size.width * 0.5, y: cy - size.height * 0.5, width: size.width, height: size.height)
    }

    func drawRulerPill(
        label: String,
        layout: RulerPillLayout,
        rect: CGRect,
        fillColor: NSColor,
        strokeColor: NSColor,
        strokeWidth: CGFloat,
        in ctx: CGContext
    ) {
        let radius = rect.height * 0.5
        let path = CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)

        ctx.saveGState()
        ctx.setShadow(offset: CGSize(width: 0, height: 1), blur: 3, color: NSColor.black.withAlphaComponent(0.24).cgColor)
        ctx.setFillColor(fillColor.cgColor)
        ctx.addPath(path)
        ctx.fillPath()
        ctx.restoreGState()

        ctx.saveGState()
        ctx.setStrokeColor(strokeColor.cgColor)
        ctx.setLineWidth(strokeWidth)
        ctx.addPath(path)
        ctx.strokePath()
        ctx.restoreGState()

        (label as NSString).draw(
            at: CGPoint(x: rect.minX + layout.padH, y: rect.minY + (rect.height - layout.textSize.height) * 0.5),
            withAttributes: layout.attrs
        )
    }

    // MARK: - 已画标注二次编辑（绘制）

    /// 标注轴对齐包框（文字用与 CGRenderer 同字体的实测尺寸，命中框 = 视觉像素）
    func annotationFrameRect(for annotation: AnnotationModel) -> CGRect {
        AnnotationEditorGeometry.boundingRect(for: annotation, textMetrics: measuredTextMetrics(for: annotation))
    }

    /// 选中/悬停视觉：克制到「看得出能改、不抢内容」——细虚线 + Apple 风格白底蓝环小圆柄，全部不入导出图
    func drawAnnotationEditingDecorations(ctx: CGContext) {
        guard let session = editorSession else { return }
        let items = session.store.annotations
        let isReediting = editingTextAnnotationIndex != nil

        // 悬停（非选中）：全工具态极克制浅蓝细虚线轮廓，提示「这里可点」
        if !isReediting, textField == nil,
           let hovered = hoveredAnnotationIndex, hovered != selectedAnnotationIndex,
           items.indices.contains(hovered) {
            drawAnnotationHoverOutline(for: items[hovered], ctx: ctx)
        }

        // 选中（且不在原地改字）：蓝虚框 + 操控柄
        guard !isReediting,
              let sel = selectedAnnotationIndex,
              items.indices.contains(sel) else { return }
        let annot = items[sel]
        drawAnnotationSelectionFrame(for: annot, ctx: ctx)
        for handlePoint in AnnotationEditorGeometry.handles(for: annot, textSize: measuredTextSize(for: annot)) {
            let isHot = hoveredAnnotationIndex == sel && hoveredAnnotationHandle == handlePoint.handle
            drawAnnotationHandle(at: handlePoint.point, isHot: isHot, ctx: ctx)
        }
    }

    func drawAnnotationHoverOutline(for annotation: AnnotationModel, ctx: CGContext) {
        ctx.saveGState()
        ctx.beginPath()
        ctx.setStrokeColor(DesignTokens.accent.withAlphaComponent(0.45).cgColor)
        ctx.setLineWidth(1)
        ctx.setLineDash(phase: 0, lengths: [3, 3])
        switch annotation.shape {
        case .arrow(let from, let to), .highlight(let from, let to), .ruler(let from, let to):
            // 线形标注沿走向描一条虚线，比斜向包围盒更读懂是「哪一条」
            ctx.move(to: from)
            ctx.addLine(to: to)
            ctx.strokePath()
        default:
            let box = annotationFrameRect(for: annotation).insetBy(dx: -3, dy: -3)
            if box.width > 0.5, box.height > 0.5 {
                ctx.addPath(CGPath(roundedRect: box, cornerWidth: 3, cornerHeight: 3, transform: nil))
                ctx.strokePath()
            }
        }
        ctx.restoreGState()
    }

    func drawAnnotationSelectionFrame(for annotation: AnnotationModel, ctx: CGContext) {
        switch annotation.shape {
        case .arrow, .highlight, .ruler:
            // 箭头/高亮/标尺不画多余方框，直接高亮两个端点操控柄
            return
        default:
            break
        }
        let box = annotationFrameRect(for: annotation).insetBy(dx: -3, dy: -3)
        guard box.width > 0.5, box.height > 0.5 else { return }
        ctx.saveGState()
        ctx.beginPath()
        ctx.setStrokeColor(DesignTokens.accent.withAlphaComponent(0.85).cgColor)
        ctx.setLineWidth(1)
        ctx.setLineDash(phase: 0, lengths: [4, 3])
        ctx.addPath(CGPath(roundedRect: box, cornerWidth: 2, cornerHeight: 2, transform: nil))
        ctx.strokePath()
        ctx.restoreGState()
    }

    /// 操控柄：与选区手柄同源的 Apple 风格（白填充 + 蓝描边 7.5pt 圆柄；悬停 9.5pt + 轻投影）
    func drawAnnotationHandle(at point: CGPoint, isHot: Bool, ctx: CGContext) {
        let diameter: CGFloat = isHot ? 9.5 : 7.5
        let circle = CGRect(
            x: point.x - diameter / 2,
            y: point.y - diameter / 2,
            width: diameter,
            height: diameter
        )
        ctx.saveGState()
        if isHot {
            ctx.setShadow(offset: CGSize(width: 0, height: 1), blur: 4,
                          color: NSColor.black.withAlphaComponent(0.30).cgColor)
        }
        ctx.setFillColor(NSColor.white.cgColor)
        ctx.fillEllipse(in: circle)
        ctx.restoreGState()
        ctx.setStrokeColor(DesignTokens.accent.withAlphaComponent(isHot ? 1.0 : 0.92).cgColor)
        ctx.setLineWidth(isHot ? 1.5 : 1.0)
        ctx.strokeEllipse(in: circle)
    }

    /// 窗口名角标（统一深色半透玻璃胶囊族 + 0.5pt 发丝边 + 轻影，告别突兀纯白条）
    @discardableResult
    func drawWindowBadge(text: String, below rect: CGRect) -> CGRect {
        let maxChars = 42
        let shown = text.count > maxChars ? String(text.prefix(maxChars)) + "…" : text
        let textSize = (shown as NSString).size(withAttributes: Self.windowBadgeAttrs)
        let padH: CGFloat = 9
        let size = CGSize(width: ceil(textSize.width + padH * 2), height: 22)
        // 贴在窗口内侧左上（外侧会压到菜单栏）
        var origin = CGPoint(x: rect.minX + 10, y: rect.minY + 10)
        origin.x = min(max(origin.x, 8), bounds.width - size.width - 8)
        let badgeRect = CGRect(origin: origin, size: size)
        let path = CGPath(roundedRect: badgeRect, cornerWidth: 6, cornerHeight: 6, transform: nil)
        guard let ctx = NSGraphicsContext.current?.cgContext else { return badgeRect }
        ctx.saveGState()
        ctx.setShadow(offset: CGSize(width: 0, height: 2), blur: 8, color: NSColor.black.withAlphaComponent(0.28).cgColor)
        ctx.setFillColor(NSColor(srgbRed: 24/255.0, green: 24/255.0, blue: 28/255.0, alpha: 0.78).cgColor)
        ctx.addPath(path)
        ctx.fillPath()
        ctx.restoreGState()
        ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.16).cgColor)
        ctx.setLineWidth(0.5)
        ctx.addPath(path)
        ctx.strokePath()
        (shown as NSString).draw(
            at: CGPoint(x: origin.x + padH, y: origin.y + (size.height - textSize.height) / 2),
            withAttributes: Self.windowBadgeAttrs
        )
        return badgeRect
    }

    /// 编辑器顶部轻提示胶囊（如自动脱敏命中数、单点取消反馈；贴在选区上方 10pt，贴屏顶时回落选区内侧顶部）
    func drawEditorToastPill(text: String, in selection: CGRect, ctx: CGContext) {
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 11.5, weight: .medium),
            .foregroundColor: NSColor.white.withAlphaComponent(0.95),
        ]
        let textSize = (text as NSString).size(withAttributes: attrs)
        let padH: CGFloat = 11
        let size = CGSize(width: ceil(textSize.width + padH * 2), height: 24)
        let x = min(max(selection.midX - size.width / 2, 10), bounds.width - size.width - 10)
        let aboveY = selection.minY - size.height - 10
        let y = aboveY >= 10 ? aboveY : min(bounds.height - size.height - 10, selection.minY + 10)
        let pillRect = CGRect(x: x.rounded(), y: y.rounded(), width: size.width, height: size.height)
        let path = CGPath(roundedRect: pillRect, cornerWidth: size.height / 2, cornerHeight: size.height / 2, transform: nil)
        ctx.saveGState()
        ctx.setShadow(offset: CGSize(width: 0, height: -2), blur: 10, color: NSColor.black.withAlphaComponent(0.28).cgColor)
        ctx.setFillColor(NSColor(srgbRed: 24/255.0, green: 24/255.0, blue: 28/255.0, alpha: 0.84).cgColor)
        ctx.addPath(path)
        ctx.fillPath()
        ctx.restoreGState()
        ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.18).cgColor)
        ctx.setLineWidth(0.5)
        ctx.addPath(path)
        ctx.strokePath()
        (text as NSString).draw(
            at: CGPoint(x: pillRect.minX + padH, y: pillRect.minY + (size.height - textSize.height) / 2),
            withAttributes: attrs
        )
    }

    /// 独立图缩放比例浮标（可视画布右上角）
    func drawZoomPill(text: String, in canvas: CGRect, ctx: CGContext) {
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .semibold),
            .foregroundColor: NSColor.white.withAlphaComponent(0.94),
        ]
        let textSize = (text as NSString).size(withAttributes: attrs)
        let padH: CGFloat = 9
        let size = CGSize(width: ceil(textSize.width + padH * 2), height: 22)
        let rect = CGRect(x: canvas.maxX - size.width - 10, y: canvas.minY + 10, width: size.width, height: size.height)
        let path = CGPath(roundedRect: rect, cornerWidth: 6, cornerHeight: 6, transform: nil)
        ctx.saveGState()
        ctx.setShadow(offset: CGSize(width: 0, height: 2), blur: 8, color: NSColor.black.withAlphaComponent(0.26).cgColor)
        ctx.setFillColor(NSColor(srgbRed: 24/255.0, green: 24/255.0, blue: 28/255.0, alpha: 0.76).cgColor)
        ctx.addPath(path)
        ctx.fillPath()
        ctx.restoreGState()
        ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.16).cgColor)
        ctx.setLineWidth(0.5)
        ctx.addPath(path)
        ctx.strokePath()
        (text as NSString).draw(
            at: CGPoint(x: rect.minX + padH, y: rect.minY + (size.height - textSize.height) / 2),
            withAttributes: attrs
        )
    }

    /// 8 向圆形手柄（Apple Preview / Keynote 风格：圆形白点 + 悬停放大带蓝环 + 柔和投影）
    func drawSelectionHandles(ctx: CGContext, rect customRect: CGRect? = nil) {
        let rect = customRect ?? editorRectLocal
        guard rect.width >= SelectionGeometry.handleVisibilityThreshold
                || rect.height >= SelectionGeometry.handleVisibilityThreshold else { return }
        let baseSize: CGFloat = 7.5
        let points: [(CGPoint, SelectionEdge)] = [
            (CGPoint(x: rect.minX, y: rect.minY), .topLeft),
            (CGPoint(x: rect.midX, y: rect.minY), .top),
            (CGPoint(x: rect.maxX, y: rect.minY), .topRight),
            (CGPoint(x: rect.minX, y: rect.midY), .left),
            (CGPoint(x: rect.maxX, y: rect.midY), .right),
            (CGPoint(x: rect.minX, y: rect.maxY), .bottomLeft),
            (CGPoint(x: rect.midX, y: rect.maxY), .bottom),
            (CGPoint(x: rect.maxX, y: rect.maxY), .bottomRight),
        ]
        for (center, edge) in points {
            let isHot = hoverEdge == edge
            let d = isHot ? baseSize + 2.5 : baseSize
            let circleRect = CGRect(x: center.x - d / 2, y: center.y - d / 2, width: d, height: d)
            ctx.saveGState()
            ctx.setShadow(offset: CGSize(width: 0, height: 1), blur: 3,
                          color: NSColor.black.withAlphaComponent(0.32).cgColor)
            ctx.setFillColor(NSColor.white.cgColor)
            ctx.fillEllipse(in: circleRect)
            ctx.restoreGState()
            ctx.setStrokeColor((isHot ? DesignTokens.accent : NSColor.black.withAlphaComponent(0.24)).cgColor)
            ctx.setLineWidth(isHot ? 1.5 : 0.6)
            ctx.strokeEllipse(in: circleRect)
        }
    }

    /// 悬停期刷新：GPU 层更新蒙层、边框与角标（Render-Server 120Hz 插值），独立子视图更新放大镜
    func requestHoverRedraw(includeHover: Bool, animated: Bool = true) {
        guard usesGPUSelectionChrome else {
            needsDisplay = true
            return
        }
        if includeHover {
            syncSelectionChromeAndScheduleMorphIfNeeded(animated: animated)
        }
        syncMagnifier()
    }

    /// 尺寸角标：深色磨砂胶囊 + 等宽数字 tabular-nums（拖拽不横向抖动）+ 0.5pt 发丝边 + 轻影
    @discardableResult
    func drawBadge(text: String, below rect: CGRect) -> CGRect {
        let textSize = (text as NSString).size(withAttributes: Self.sizeBadgeAttrs)
        let padH: CGFloat = 8
        let size = CGSize(width: ceil(textSize.width + padH * 2), height: 22)
        var origin = CGPoint(x: rect.maxX - size.width, y: min(rect.maxY + 8, bounds.height - size.height - 4))
        if origin.y + size.height > bounds.height { origin.y = rect.minY - size.height - 8 }
        if origin.y < 4 { origin.y = 4 }
        if origin.x < 4 { origin.x = 4 }
        let badgeRect = CGRect(origin: origin, size: size)
        let path = CGPath(roundedRect: badgeRect, cornerWidth: 6, cornerHeight: 6, transform: nil)
        guard let ctx = NSGraphicsContext.current?.cgContext else { return badgeRect }
        ctx.saveGState()
        ctx.setShadow(offset: CGSize(width: 0, height: 2), blur: 8, color: NSColor.black.withAlphaComponent(0.28).cgColor)
        ctx.setFillColor(NSColor(srgbRed: 24/255.0, green: 24/255.0, blue: 28/255.0, alpha: 0.78).cgColor)
        ctx.addPath(path)
        ctx.fillPath()
        ctx.restoreGState()
        ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.16).cgColor)
        ctx.setLineWidth(0.5)
        ctx.addPath(path)
        ctx.strokePath()
        (text as NSString).draw(
            at: CGPoint(x: origin.x + padH, y: origin.y + (size.height - textSize.height) / 2),
            withAttributes: Self.sizeBadgeAttrs
        )
        return badgeRect
    }

    func drawHintText(_ text: String) {
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 12),
            .foregroundColor: NSColor.white,
        ]
        let textSize = (text as NSString).size(withAttributes: attributes)
        let padding: CGFloat = 8
        let size = CGSize(width: ceil(textSize.width + padding * 2), height: ceil(textSize.height + 4))
        var origin = CGPoint(
            x: editorRectLocal.midX - size.width / 2,
            y: editorRectLocal.maxY + 8
        )
        if origin.y + size.height > bounds.height {
            origin.y = editorRectLocal.minY - size.height - 8
        }
        origin.x = min(max(origin.x, 8), bounds.width - 8 - size.width)
        let rect = CGRect(origin: origin, size: size)
        let ctx = NSGraphicsContext.current?.cgContext
        ctx?.setFillColor(NSColor.black.withAlphaComponent(0.75).cgColor)
        ctx?.fill(CGPath(roundedRect: rect, cornerWidth: 6, cornerHeight: 6, transform: nil).boundingBox)
        (text as NSString).draw(at: CGPoint(x: origin.x + padding, y: origin.y + 2), withAttributes: attributes)
    }
}
