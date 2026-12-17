import AppKit
import CoreGraphics

/// 复制成功反馈（重设计 scene 05：缩略图 + 「已复制到剪贴板」+ 尺寸格式）
///
/// 视觉真源：snapcut-design-redesign scene 05；token 取自 DesignTokens（§9 Toast 规格）：
/// - 图片版 268×76、radius 14、padding 10、缩略图 56 radius 6 + 0.5pt 白 .22 描边
/// - 纯文案版：高 40、radius 10、12/500 + 状态色图标 15（只表达状态）
/// - mat.hud（钉暗窗口内解析暗玻璃）、描边 stroke（白 .14）、数字 tabular-nums
/// - 入场：淡入 + 上滑 12pt、0.22s spring（motion.spring）
///
/// 设计纪律：
/// - 不抢焦点（.nonactivatingPanel，ignoresMouseEvents = true）——截完图用户要马上继续干活
/// - 不写入截图（它在截图会话结束之后才出现，且不属于覆盖层）
/// - 2 秒自动消失，淡出 + 轻微下滑
@MainActor
enum CaptureToast {
    /// 纯文案 toast 的状态语义（状态色只表达状态，不做装饰）
    @MainActor
    enum Status {
        case ok
        case warn

        var color: NSColor {
            switch self {
            case .ok: return DesignTokens.statusOK
            case .warn: return DesignTokens.statusWarn
            }
        }

        var symbol: String {
            switch self {
            case .ok: return "checkmark.circle"
            case .warn: return "exclamationmark.circle"
            }
        }
    }

    private static var current: NSPanel?
    private static var dismissWork: DispatchWorkItem?
    /// 窗口外扩留白专供圆角投影绘制（杜绝 panel.hasShadow=true + borderless NSVisualEffectView 的四个白色直角）
    private static let shadowMargin: CGFloat = 16

    /// 构造带双层 Apple 光学圆角投影 + 自适应玻璃（maskImage 零白角 + 对称顶缘镜面高光）的容器
    private static func makeCardContainer(
        cardWidth: CGFloat, cardHeight: CGFloat, cornerRadius: CGFloat
    ) -> (outer: ToastOuterView, effect: NSVisualEffectView) {
        let m = shadowMargin
        let outer = ToastOuterView(frame: NSRect(x: 0, y: 0, width: cardWidth + m * 2, height: cardHeight + m * 2))
        outer.wantsLayer = true

        let cardRect = NSRect(x: m, y: m, width: cardWidth, height: cardHeight)
        outer.cardFrame = cardRect

        let shadowPath = CGPath(
            roundedRect: CGRect(origin: .zero, size: cardRect.size),
            cornerWidth: cornerRadius, cornerHeight: cornerRadius, transform: nil
        )
        // 双层光学影：柔散环境影 + 贴边接触影（层次贴近 macOS 通知中心卡片）
        let ambientShadow = NSView(frame: cardRect)
        ambientShadow.wantsLayer = true
        ambientShadow.layer?.backgroundColor = NSColor.clear.cgColor
        ambientShadow.layer?.shadowColor = NSColor.black.cgColor
        ambientShadow.layer?.shadowOpacity = 0.20
        ambientShadow.layer?.shadowRadius = 14
        ambientShadow.layer?.shadowOffset = CGSize(width: 0, height: -6)
        ambientShadow.layer?.shadowPath = shadowPath
        outer.addSubview(ambientShadow)

        let contactShadow = NSView(frame: cardRect)
        contactShadow.wantsLayer = true
        contactShadow.layer?.backgroundColor = NSColor.clear.cgColor
        contactShadow.layer?.shadowColor = NSColor.black.cgColor
        contactShadow.layer?.shadowOpacity = 0.12
        contactShadow.layer?.shadowRadius = 3
        contactShadow.layer?.shadowOffset = CGSize(width: 0, height: -1)
        contactShadow.layer?.shadowPath = shadowPath
        outer.addSubview(contactShadow)

        let effect = DesignTokens.Mat.glass(
            material: DesignTokens.Mat.hud,
            cornerRadius: cornerRadius
        )
        effect.frame = cardRect
        outer.addSubview(effect)
        return (outer, effect)
    }

    /// 退场动效：strong ease-out（绝不用 ease-in 拖慢收尾）+ 轻落 6pt；reduceMotion 时仅淡出
    fileprivate static func playExit(
        panel: NSPanel,
        duration: TimeInterval,
        completion: (@MainActor @Sendable () -> Void)? = nil
    ) {
        let reduce = DesignTokens.Motion.reduceMotion
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = duration
            ctx.timingFunction = DesignTokens.Motion.easeOutStrong
            panel.animator().alphaValue = 0
            if !reduce {
                var sinkFrame = panel.frame
                sinkFrame.origin.y -= 6
                panel.animator().setFrameOrigin(sinkFrame.origin)
            }
        }, completionHandler: {
            Task { @MainActor in
                panel.orderOut(nil)
                completion?()
            }
        })
    }

    /// 右滑/点关闭按钮统一退场动效：向右轻滑飞出 + 淡出（reduceMotion 时直接 0.14s 淡出），附 0.45s 强制兜底收窗
    fileprivate static func playSwipeDismissExit(
        panel: NSPanel,
        restOrigin: CGPoint,
        travelWidth: CGFloat,
        completion: (@MainActor @Sendable () -> Void)? = nil
    ) {
        if current === panel {
            dismissWork?.cancel()
            dismissWork = nil
        }
        let reduce = DesignTokens.Motion.reduceMotion
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = reduce ? 0.14 : 0.16
            ctx.timingFunction = DesignTokens.Motion.easeOutStrong
            panel.animator().alphaValue = 0
            if !reduce {
                panel.animator().setFrameOrigin(CGPoint(x: restOrigin.x + travelWidth, y: restOrigin.y))
            }
        }, completionHandler: {
            Task { @MainActor in
                panel.orderOut(nil)
                if current === panel { current = nil }
                completion?()
            }
        })
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) {
            if panel.isVisible {
                panel.orderOut(nil)
            }
            if current === panel {
                current = nil
            }
        }
    }

    /// 连续截图替换旧 toast：0.1s strong ease-out 快 fade 再上新
    private static func retireCurrentToast() {
        guard let old = current else { return }
        current = nil
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.1
            ctx.timingFunction = DesignTokens.Motion.easeOutStrong
            old.animator().alphaValue = 0
        }, completionHandler: {
            Task { @MainActor in
                old.orderOut(nil)
            }
        })
    }

    /// 构造标准无激活浮层面板
    private static func makePanel(width: CGFloat, height: CGFloat, ignoresMouseEvents: Bool) -> ToastPanel {
        let m = shadowMargin
        let panel = ToastPanel(
            contentRect: NSRect(x: 0, y: 0, width: width + m * 2, height: height + m * 2),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        // 高于 OverlayWindow (.screenSaver)、ToolbarPanel / OCRResultPanel (screenSaver + 3)，
        // 确保 ⌥C 连续取色、OCR ⌘T 复制 TSV、编辑态自动脱敏提示等浮层态反馈始终清晰可见。
        // 保持 .nonactivatingPanel 绝不抢焦点，且 SCKCapture 按进程级排除本 App 窗口不会入镜。
        panel.level = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue + 4)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = ignoresMouseEvents
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.isReleasedWhenClosed = false
        return panel
    }

    fileprivate static func scheduleDismissWork(
        for panel: NSPanel,
        after delay: TimeInterval,
        useExitAnimation: Bool = true
    ) {
        guard current === panel else { return }
        dismissWork?.cancel()
        let work = DispatchWorkItem {
            guard current === panel else { return }
            if useExitAnimation {
                playExit(panel: panel, duration: DesignTokens.Motion.exitDuration) {
                    if current === panel { current = nil }
                }
                // 双保险（NSAnimationContext completion 偶发不触发 → 0.6s 后无条件收窗）
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                    if current === panel {
                        panel.orderOut(nil)
                        current = nil
                        Log.event(.app, "toast.exit.forced", [:])
                    }
                }
            } else {
                panel.orderOut(nil)
                if current === panel { current = nil }
            }
        }
        dismissWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    fileprivate static func dismissImmediately(panel: NSPanel) {
        if current === panel {
            dismissWork?.cancel()
            dismissWork = nil
        }
        guard current === panel else { return }
        playExit(panel: panel, duration: DesignTokens.Motion.exitDuration) {
            if current === panel { current = nil }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
            if current === panel {
                panel.orderOut(nil)
                current = nil
                Log.event(.app, "toast.exit.forced", [:])
            }
        }
    }

    fileprivate static func cancelDismissIfCurrent(_ panel: NSPanel) {
        guard current === panel else { return }
        dismissWork?.cancel()
        dismissWork = nil
    }

    /// 纯文案 toast（无缩略图）：系统级提示用（如菜单栏溢出告知 / 滚动回退告知）。
    /// 闲置态支持右滑移除；覆盖层开着时保持透传不挡操作。status 缺省 nil = 不带状态图标。
    static func show(message: String, status: Status? = nil) {
        dismissWork?.cancel()
        retireCurrentToast()

        guard let screen = DisplayRegistry.screenAtMouse() ?? NSScreen.main ?? NSScreen.screens.first else { return }
        let visible = screen.visibleFrame

        // 宽度随文案自适应（上限屏宽 - 40），避免长文案被裁切
        let probe = NSTextField(labelWithString: message)
        probe.font = .systemFont(ofSize: 12, weight: .medium)
        let iconSpace: CGFloat = status == nil ? 0 : 15 + 10
        let textWidth = probe.intrinsicContentSize.width + 32 + iconSpace
        let width = min(max(180, textWidth), visible.width - 40)
        let height: CGFloat = DesignTokens.Toast.textHeight
        let m = shadowMargin
        let interactive = AppCoordinatorShared.coordinator?.state == .idle

        let panel = makePanel(width: width, height: height, ignoresMouseEvents: !interactive)

        let (outer, effect) = makeCardContainer(
            cardWidth: width, cardHeight: height, cornerRadius: DesignTokens.Radius.lg
        )

        var views: [NSView] = []
        if let status {
            let icon = NSImageView()
            icon.image = NSImage(systemSymbolName: status.symbol, accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: 12, weight: .medium))
            icon.contentTintColor = status.color
            icon.translatesAutoresizingMaskIntoConstraints = false
            icon.widthAnchor.constraint(equalToConstant: 15).isActive = true
            icon.heightAnchor.constraint(equalToConstant: 15).isActive = true
            views.append(icon)
        }
        let label = NSTextField(labelWithString: message)
        label.font = .systemFont(ofSize: 12, weight: .medium)
        label.textColor = DesignTokens.label1
        label.lineBreakMode = .byTruncatingTail
        label.translatesAutoresizingMaskIntoConstraints = false
        views.append(label)
        let stack = NSStackView(views: views)
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 10
        stack.translatesAutoresizingMaskIntoConstraints = false
        effect.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: effect.centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: effect.centerYAnchor),
            stack.leadingAnchor.constraint(greaterThanOrEqualTo: effect.leadingAnchor, constant: 14),
        ])

        let restOrigin = CGPoint(
            x: visible.maxX - width - DesignTokens.Toast.screenMargin - m,
            y: visible.minY + DesignTokens.Toast.screenMargin - m
        )
        let dismissController = ToastAutoDismissController(panel: panel, hoverExitDelay: 1.8)
        if interactive {
            let swipeController = ToastSwipeController(panel: panel, restOrigin: restOrigin, cardWidth: width)
            outer.swipeController = swipeController

            let clickView = ToastClickView(frame: effect.bounds)
            clickView.swipeController = swipeController
            clickView.autoresizingMask = [.width, .height]
            effect.addSubview(clickView)

            let hoverTracker = ToastCardHoverTracker(frame: effect.bounds)
            hoverTracker.autoresizingMask = [.width, .height]
            effect.addSubview(hoverTracker)

            dismissController.bind(swipeController: swipeController, hoverTracker: hoverTracker, closeButton: nil)
        }
        panel.contentView = outer

        let reduce = DesignTokens.Motion.reduceMotion
        panel.setFrameOrigin(CGPoint(x: restOrigin.x, y: restOrigin.y - (reduce ? 0 : 10)))
        panel.alphaValue = 0
        panel.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = DesignTokens.Motion.enterDuration
            ctx.timingFunction = DesignTokens.Motion.easeOutStrong
            panel.animator().alphaValue = 1
            if !reduce { panel.animator().setFrameOrigin(restOrigin) }
        }
        current = panel

        dismissController.schedule(after: 2.5)
        Log.event(.app, "toast.show", ["kind": "text", "msg": message])
    }

    /// 后台异步处理轻提示（右下角紧凑暗玻璃胶囊 + 微型旋转指示器，ignoresMouseEvents = true 不抢焦点，
    /// 驻留直至后续 showRecording / show / dismissCurrent 无缝替换，避免占用屏幕台前视野）
    static func showPending(message: String) {
        dismissWork?.cancel()
        dismissWork = nil
        retireCurrentToast()

        guard let screen = DisplayRegistry.screenAtMouse() ?? NSScreen.main ?? NSScreen.screens.first else { return }
        let visible = screen.visibleFrame

        let probe = NSTextField(labelWithString: message)
        probe.font = .systemFont(ofSize: 12, weight: .medium)
        let spinnerSpace: CGFloat = 14 + 10
        let textWidth = probe.intrinsicContentSize.width + 32 + spinnerSpace
        let width = min(max(180, textWidth), visible.width - 40)
        let height: CGFloat = DesignTokens.Toast.textHeight
        let m = shadowMargin

        let panel = makePanel(width: width, height: height, ignoresMouseEvents: true)

        let (outer, effect) = makeCardContainer(
            cardWidth: width, cardHeight: height, cornerRadius: DesignTokens.Radius.lg
        )

        let spinner = NSProgressIndicator()
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isIndeterminate = true
        spinner.translatesAutoresizingMaskIntoConstraints = false
        spinner.widthAnchor.constraint(equalToConstant: 14).isActive = true
        spinner.heightAnchor.constraint(equalToConstant: 14).isActive = true
        spinner.startAnimation(nil)

        let label = NSTextField(labelWithString: message)
        label.font = .systemFont(ofSize: 12, weight: .medium)
        label.textColor = DesignTokens.label1
        label.lineBreakMode = .byTruncatingTail
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        label.translatesAutoresizingMaskIntoConstraints = false

        let stack = NSStackView(views: [spinner, label])
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 10
        stack.translatesAutoresizingMaskIntoConstraints = false
        effect.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: effect.centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: effect.centerYAnchor),
            stack.leadingAnchor.constraint(greaterThanOrEqualTo: effect.leadingAnchor, constant: 14),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: effect.trailingAnchor, constant: -14),
        ])

        let restOrigin = CGPoint(
            x: visible.maxX - width - DesignTokens.Toast.screenMargin - m,
            y: visible.minY + DesignTokens.Toast.screenMargin - m
        )
        panel.contentView = outer

        let reduce = DesignTokens.Motion.reduceMotion
        panel.setFrameOrigin(CGPoint(x: restOrigin.x, y: restOrigin.y - (reduce ? 0 : 10)))
        panel.alphaValue = 0
        panel.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = DesignTokens.Motion.enterDuration
            ctx.timingFunction = DesignTokens.Motion.easeOutStrong
            panel.animator().alphaValue = 1
            if !reduce { panel.animator().setFrameOrigin(restOrigin) }
        }
        current = panel

        Log.event(.app, "toast.show", ["kind": "pending", "msg": message])
    }

    /// 兜底安全关闭当前展示中的 Toast（若导出取消或异常结束无 Toast 替换时收起）
    static func dismissCurrent() {
        dismissWork?.cancel()
        dismissWork = nil
        guard let panel = current else { return }
        dismissImmediately(panel: panel)
    }

    /// 取色完成反馈（功能 #3 一键取色闭环的收尾一拍）：色卡芯片 + 当前格式色值 + 右上角关闭钮 + 右滑移除
    static func showColorCopied(
        formatted: String,
        secondary: String,
        r: Int,
        g: Int,
        b: Int
    ) {
        dismissWork?.cancel()
        retireCurrentToast()

        guard let screen = DisplayRegistry.screenAtMouse() ?? NSScreen.main ?? NSScreen.screens.first else { return }
        let visible = screen.visibleFrame

        let chipSide: CGFloat = 36
        let textX: CGFloat = 10 + chipSide + 12
        let mainFont = NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .semibold)
        let subFont = DesignTokens.Font.monoDigit(11)
        let secondaryLine = "已复制色值 · \(secondary)"
        let mainWidth = (formatted as NSString).size(withAttributes: [.font: mainFont]).width
        let subWidth = (secondaryLine as NSString).size(withAttributes: [.font: subFont]).width
        let closeReserve: CGFloat = 30
        // 248 起；色值更长时按真实字宽扩（上限 284，label 另有尾部截断兜底）
        let width: CGFloat = min(284, max(248, ceil(textX + max(mainWidth + closeReserve, subWidth + 12))))
        let height: CGFloat = 64
        let m = shadowMargin

        let panel = makePanel(width: width, height: height, ignoresMouseEvents: false)

        let (outer, effect) = makeCardContainer(
            cardWidth: width, cardHeight: height, cornerRadius: DesignTokens.Radius.xl
        )

        let chip = makeColorChip(r: r, g: g, b: b, side: chipSide, radius: 9)
        chip.frame.origin = CGPoint(x: 10, y: (height - chipSide) / 2)
        effect.addSubview(chip)

        // 两行文字垂直居中：主行 17 + 间距 4 + 副行 14 = 35，上下各留 14.5
        let valueLabel = NSTextField(labelWithString: formatted)
        valueLabel.font = mainFont
        valueLabel.textColor = DesignTokens.label1
        valueLabel.lineBreakMode = .byTruncatingTail
        valueLabel.frame = NSRect(x: textX, y: height - 14.5 - 17, width: width - textX - closeReserve, height: 17)
        effect.addSubview(valueLabel)

        let noteLabel = NSTextField(labelWithString: secondaryLine)
        noteLabel.font = subFont
        noteLabel.textColor = DesignTokens.label2
        noteLabel.lineBreakMode = .byTruncatingTail
        noteLabel.frame = NSRect(x: textX, y: height - 14.5 - 17 - 4 - 14, width: width - textX - 12, height: 14)
        effect.addSubview(noteLabel)

        let restOrigin = CGPoint(
            x: visible.maxX - width - 20 - m,
            y: visible.minY + 20 - m
        )
        let swipeController = ToastSwipeController(panel: panel, restOrigin: restOrigin, cardWidth: width)
        outer.swipeController = swipeController

        let clickView = ToastClickView(frame: effect.bounds)
        clickView.swipeController = swipeController
        clickView.autoresizingMask = [.width, .height]
        effect.addSubview(clickView)

        let closeBtn = ToastCloseButton {
            swipeController.commitSwipeDismiss()
        }
        closeBtn.frame = NSRect(x: width - 7 - 20, y: height - 7 - 20, width: 20, height: 20)
        effect.addSubview(closeBtn)

        let hoverTracker = ToastCardHoverTracker(frame: effect.bounds)
        hoverTracker.autoresizingMask = [.width, .height]
        effect.addSubview(hoverTracker)

        let dismissController = ToastAutoDismissController(panel: panel, hoverExitDelay: 1.8)
        dismissController.bind(swipeController: swipeController, hoverTracker: hoverTracker, closeButton: closeBtn)

        panel.contentView = outer

        let reduce = DesignTokens.Motion.reduceMotion
        panel.setFrameOrigin(CGPoint(x: restOrigin.x, y: restOrigin.y - (reduce ? 0 : 10)))
        panel.alphaValue = 0
        panel.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = DesignTokens.Motion.enterDuration
            ctx.timingFunction = DesignTokens.Motion.easeOutStrong
            panel.animator().alphaValue = 1
            if !reduce { panel.animator().setFrameOrigin(restOrigin) }
        }
        current = panel

        dismissController.schedule(after: 2.2)
        Log.event(.app, "toast.colorCopied", ["value": formatted])
    }

    /// 色卡芯片：纯色圆角方块 + 自适应发丝边 + 柔和阴影
    ///
    /// 发丝边为什么自适应：纯白采样（#FFFFFF）在暗玻璃上是“无边”的，纯黑采样（#000000）也会糊掉，
    /// 按采样亮度切换黑/白半透明描边，任何颜色都有清晰轮廓且不显脏。
    private static func makeColorChip(r: Int, g: Int, b: Int, side: CGFloat, radius: CGFloat) -> NSView {
        let holder = NSView(frame: NSRect(origin: .zero, size: NSSize(width: side, height: side)))
        holder.wantsLayer = true
        holder.layer?.shadowColor = NSColor.black.cgColor
        holder.layer?.shadowOpacity = 0.18
        holder.layer?.shadowRadius = 4
        holder.layer?.shadowOffset = CGSize(width: 0, height: -1)
        holder.layer?.shadowPath = CGPath(
            roundedRect: NSRect(origin: .zero, size: NSSize(width: side, height: side)),
            cornerWidth: radius, cornerHeight: radius, transform: nil
        )

        let chip = NSView(frame: NSRect(origin: .zero, size: NSSize(width: side, height: side)))
        chip.wantsLayer = true
        chip.layer?.backgroundColor = NSColor(
            srgbRed: CGFloat(min(255, max(0, r))) / 255,
            green: CGFloat(min(255, max(0, g))) / 255,
            blue: CGFloat(min(255, max(0, b))) / 255,
            alpha: 1
        ).cgColor
        chip.layer?.cornerRadius = radius
        chip.layer?.cornerCurve = .continuous
        chip.layer?.masksToBounds = true
        chip.layer?.borderWidth = 0.5
        let luminance = (0.2126 * CGFloat(r) + 0.7152 * CGFloat(g) + 0.0722 * CGFloat(b)) / 255
        chip.layer?.borderColor = luminance > 0.72
            ? NSColor.black.withAlphaComponent(0.20).cgColor
            : NSColor.white.withAlphaComponent(0.28).cgColor

        holder.addSubview(chip)
        return holder
    }

    static func show(image: CGImage, message: String = "已复制到剪贴板",
                     onClick: (() -> Void)? = nil) {
        // 连续截图：旧 toast 0.1s 快 fade 再上新，避免叠影硬切
        dismissWork?.cancel()
        retireCurrentToast()

        guard let screen = DisplayRegistry.screenAtMouse() ?? NSScreen.main ?? NSScreen.screens.first else { return }
        let visible = screen.visibleFrame
        let thumbSide = DesignTokens.Toast.thumbSide
        let textX: CGFloat = thumbSide + 20
        let closeReserve: CGFloat = 32
        let detailText = onClick != nil
            ? "\(image.width) × \(image.height) · 点击编辑 · 拖图导出"
            : "\(image.width) × \(image.height) · 按住可拖出"
        let titleWidth = (message as NSString).size(withAttributes: [.font: DesignTokens.Font.head]).width
        let detailWidth = (detailText as NSString)
            .size(withAttributes: [.font: DesignTokens.Font.monoDigit(11)]).width
        let neededWidth = textX + max(titleWidth + closeReserve, detailWidth + 14)
        let width: CGFloat = min(324, max(284, ceil(neededWidth)))
        let height: CGFloat = 76
        let m = shadowMargin

        // 图片 Toast 一律允许鼠标交互：无论能否点击编辑，都要支持「按住随手拖出 PNG 文件」与右滑/关闭
        let panel = makePanel(width: width, height: height, ignoresMouseEvents: false)

        // 背景：mat.hud 自适应玻璃（radius 14 + maskImage 零白角 + 双层光学影 + 顶缘高光）
        let (outer, effect) = makeCardContainer(
            cardWidth: width, cardHeight: height, cornerRadius: DesignTokens.Radius.xl
        )

        // 缩略图（独立阴影托架 + 56pt 圆角 7 + 精细 0.5pt 边界线）
        let thumbHolder = NSView(frame: NSRect(x: 10, y: 10, width: thumbSide, height: thumbSide))
        thumbHolder.wantsLayer = true
        thumbHolder.layer?.shadowColor = NSColor.black.cgColor
        thumbHolder.layer?.shadowOpacity = 0.16
        thumbHolder.layer?.shadowRadius = 4
        thumbHolder.layer?.shadowOffset = CGSize(width: 0, height: -1)
        thumbHolder.layer?.shadowPath = CGPath(
            roundedRect: NSRect(origin: .zero, size: NSSize(width: thumbSide, height: thumbSide)),
            cornerWidth: 7, cornerHeight: 7, transform: nil
        )
        let thumbView = NSImageView(frame: NSRect(origin: .zero, size: NSSize(width: thumbSide, height: thumbSide)))
        thumbView.image = makeDownsampledThumbnailImage(image)
        thumbView.imageScaling = .scaleProportionallyUpOrDown
        thumbView.wantsLayer = true
        thumbView.layer?.cornerRadius = 7
        thumbView.layer?.masksToBounds = true
        thumbView.layer?.borderWidth = 0.5
        thumbView.layer?.borderColor = NSColor.black.withAlphaComponent(0.14).cgColor
        thumbHolder.addSubview(thumbView)
        effect.addSubview(thumbHolder)

        // 文案两行：t.head 主文案 + t.note 尺寸/操作提示（数字 tabular-nums）
        let title = NSTextField(labelWithString: message)
        title.font = DesignTokens.Font.head
        title.textColor = DesignTokens.label1
        title.lineBreakMode = .byTruncatingTail
        title.frame = NSRect(x: textX, y: height - 34, width: width - textX - closeReserve, height: 18)

        let detail = NSTextField(labelWithString: detailText)
        detail.font = DesignTokens.Font.monoDigit(11)
        detail.textColor = DesignTokens.label2
        detail.lineBreakMode = .byTruncatingTail
        detail.frame = NSRect(x: textX, y: height - 53, width: width - textX - 12, height: 15)

        effect.addSubview(title)
        effect.addSubview(detail)

        let restOrigin = CGPoint(
            x: visible.maxX - width - 20 - m,
            y: visible.minY + 20 - m
        )
        let swipeController = ToastSwipeController(panel: panel, restOrigin: restOrigin, cardWidth: width)
        outer.swipeController = swipeController

        let dismissController = ToastAutoDismissController(panel: panel, hoverExitDelay: 1.8)

        // 整卡交互层：单击编辑 + 拖出 PNG + 右向拖拽移除
        let clickView = ToastClickView(frame: effect.bounds)
        clickView.targetCard = effect
        clickView.directFileDragRect = NSRect(x: 0, y: 0, width: thumbSide + 16, height: height)
        clickView.swipeController = swipeController
        clickView.onBeginDrag = { [weak panel] event, sourceView in
            guard let panel, current === panel else { return false }
            dismissController.setFileDragging(true)
            let started = ImageDragCoordinator.shared.beginImageDrag(
                cgImage: image,
                suggestedName: "Snapcut-\(image.width)x\(image.height).png",
                from: sourceView,
                event: event,
                onEnd: { dropped in
                    if dropped {
                        dismissController.dismissNow()
                    } else {
                        dismissController.setFileDragging(false)
                    }
                }
            )
            // 起拖被拒（已有会话在跑 / 临时文件写失败）时把退场计时接回来，不留僵尸卡片
            if !started { dismissController.setFileDragging(false) }
            return started
        }
        if let onClick {
            clickView.onClick = { [weak panel] in
                guard let panel else { return }
                cancelDismissIfCurrent(panel)
                panel.orderOut(nil)
                if current === panel { current = nil }
                onClick()
            }
        }
        clickView.autoresizingMask = [.width, .height]
        effect.addSubview(clickView)

        // 右上角关闭钮置于 clickView 之上，点击仅执行右滑退场，绝不误触 onClick
        let closeBtn = ToastCloseButton {
            swipeController.commitSwipeDismiss()
        }
        closeBtn.frame = NSRect(x: width - 8 - 20, y: height - 8 - 20, width: 20, height: 20)
        effect.addSubview(closeBtn)

        let hoverTracker = ToastCardHoverTracker(frame: effect.bounds)
        hoverTracker.autoresizingMask = [.width, .height]
        effect.addSubview(hoverTracker)

        dismissController.bind(swipeController: swipeController, hoverTracker: hoverTracker, closeButton: closeBtn)
        panel.contentView = outer

        // 入场：右下角强缓出轻浮入场（无橡胶过冲；reduceMotion 时纯淡入）
        let reduce = DesignTokens.Motion.reduceMotion
        panel.setFrameOrigin(CGPoint(x: restOrigin.x, y: restOrigin.y - (reduce ? 0 : 10)))
        panel.alphaValue = 0
        panel.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = DesignTokens.Motion.enterDuration
            ctx.timingFunction = DesignTokens.Motion.easeOutStrong
            panel.animator().alphaValue = 1
            if !reduce { panel.animator().setFrameOrigin(restOrigin) }
        }
        current = panel

        dismissController.schedule(after: onClick != nil ? 5.0 : 3.0)
        Log.event(.app, "toast.show", [
            "pxW": "\(image.width)", "pxH": "\(image.height)",
            "clickable": "\(onClick != nil)",
        ])
    }

    private static func makeDownsampledThumbnailImage(_ image: CGImage, maxPixelSide: Int = 160) -> NSImage {
        let thumbSide = DesignTokens.Toast.thumbSide
        let targetSize = NSSize(width: thumbSide, height: thumbSide)
        let maxDim = max(image.width, image.height)
        guard maxDim > maxPixelSide, maxDim > 0 else {
            return NSImage(cgImage: image, size: targetSize)
        }
        let scale = CGFloat(maxPixelSide) / CGFloat(maxDim)
        let dstW = max(1, Int((CGFloat(image.width) * scale).rounded()))
        let dstH = max(1, Int((CGFloat(image.height) * scale).rounded()))
        let colorSpace: CGColorSpace = {
            if let src = image.colorSpace, src.model == .rgb {
                return src
            }
            return CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        }()
        guard let ctx = CGContext(
            data: nil,
            width: dstW,
            height: dstH,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return NSImage(cgImage: image, size: targetSize)
        }
        ctx.interpolationQuality = .medium
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: dstW, height: dstH))
        guard let scaled = ctx.makeImage() else {
            return NSImage(cgImage: image, size: targetSize)
        }
        return NSImage(cgImage: scaled, size: targetSize)
    }

    /// 外部剪贴板检测到图片（CLIP-B）：轻提示 + 一步直达「贴图划词 / 提取排版」
    static func showClipboardImageDetected(
        thumbnail: CGImage,
        pixelSize: CGSize,
        hasText: Bool,
        hasQR: Bool,
        charCount: Int,
        onPinLiveText: @escaping @MainActor () -> Void,
        onExtractOCR: @escaping @MainActor () -> Void
    ) {
        dismissWork?.cancel()
        retireCurrentToast()

        guard let screen = DisplayRegistry.screenAtMouse() ?? NSScreen.main ?? NSScreen.screens.first else { return }
        let visible = screen.visibleFrame
        let width: CGFloat = 326
        let height: CGFloat = 82
        let m = shadowMargin

        let panel = makePanel(width: width, height: height, ignoresMouseEvents: false)

        let (outer, effect) = makeCardContainer(
            cardWidth: width, cardHeight: height, cornerRadius: DesignTokens.Radius.xl
        )

        // 动作执行前立即收起，不留残余倒计时
        func closeToastForAction() {
            cancelDismissIfCurrent(panel)
            panel.orderOut(nil)
            if current === panel { current = nil }
        }

        // 左侧缩略图（56×56 圆角 8 + 0.5pt 白 .22 描边，垂直居中）
        let thumbSide: CGFloat = 56
        let thumb = makeClipboardThumbnailView(image: thumbnail, side: thumbSide)
        thumb.frame.origin = CGPoint(x: 10, y: (height - thumbSide) / 2)
        effect.addSubview(thumb)

        let textX: CGFloat = 10 + thumbSide + 10
        let closeReserve: CGFloat = 30

        // 主标题：按检测结果三态
        let titleText: String
        if hasText && hasQR {
            titleText = "检测到图片文字与二维码"
        } else if !hasText && hasQR {
            titleText = "检测到图片二维码"
        } else {
            titleText = "检测到图片文字"
        }
        let title = NSTextField(labelWithString: titleText)
        title.font = DesignTokens.Font.head
        title.textColor = DesignTokens.label1
        title.lineBreakMode = .byTruncatingTail
        title.frame = NSRect(
            x: textX,
            y: height - 10 - 18,
            width: width - textX - closeReserve,
            height: 18
        )
        effect.addSubview(title)

        // 副信息：像素尺寸（数字 tabular-nums），有文字时追加「约 N 字」
        var detailText = "\(Int(pixelSize.width))×\(Int(pixelSize.height))"
        if hasText && charCount > 0 {
            detailText += " · 约 \(charCount) 字"
        }
        let detail = NSTextField(labelWithString: detailText)
        detail.font = DesignTokens.Font.monoDigit(11)
        detail.textColor = DesignTokens.label2
        detail.lineBreakMode = .byTruncatingTail
        detail.frame = NSRect(x: textX, y: height - 10 - 18 - 15, width: width - textX - closeReserve, height: 15)
        effect.addSubview(detail)

        let restOrigin = CGPoint(
            x: visible.maxX - width - 20 - m,
            y: visible.minY + 20 - m
        )
        let swipeController = ToastSwipeController(panel: panel, restOrigin: restOrigin, cardWidth: width)
        outer.swipeController = swipeController

        // 整卡点击层（位于缩略图/文字之上，关闭钮与底部双钮之下）
        let cardClickView = ToastClickView(frame: effect.bounds)
        cardClickView.targetCard = effect
        cardClickView.swipeController = swipeController
        cardClickView.autoresizingMask = [.width, .height]
        cardClickView.onClick = {
            closeToastForAction()
            onPinLiveText()
        }
        effect.addSubview(cardClickView)

        // 右上关闭圆钮（置于点击层之上，点击仅走右滑退场）
        let closeBtn = ToastCloseButton {
            swipeController.commitSwipeDismiss()
        }
        closeBtn.frame = NSRect(x: width - 10 - 22, y: height - 10 - 22, width: 22, height: 22)
        effect.addSubview(closeBtn)

        // 悬停防消失层（hitTest 穿透，整卡含按钮区域悬停均暂停倒计时）
        let hoverTracker = ToastCardHoverTracker(frame: effect.bounds)
        hoverTracker.autoresizingMask = [.width, .height]
        effect.addSubview(hoverTracker)

        let dismissController = ToastAutoDismissController(panel: panel, hoverExitDelay: 1.8)
        dismissController.bind(swipeController: swipeController, hoverTracker: hoverTracker, closeButton: closeBtn)

        // 右下动作区：主「贴图划词」（accent）+ 次「提取排版」（克制灰底），置于点击层之上各自独立响应
        let pinLiveTextBtn = ToastActionPillButton(
            symbol: "text.viewfinder",
            title: "贴图划词",
            style: .primary
        ) {
            closeToastForAction()
            onPinLiveText()
        }
        let extractOCRBtn = ToastActionPillButton(
            symbol: "doc.text.viewfinder",
            title: "提取排版",
            style: .normal
        ) {
            closeToastForAction()
            onExtractOCR()
        }
        let btnStack = NSStackView(views: [pinLiveTextBtn, extractOCRBtn])
        btnStack.orientation = .horizontal
        btnStack.alignment = .centerY
        btnStack.spacing = 6
        btnStack.frame = NSRect(x: textX, y: 9, width: width - textX - 10, height: 26)
        effect.addSubview(btnStack)

        panel.contentView = outer

        // 入场：统一右下角安全区（与截图 / 录屏完成 Toast 保持同一位置心智），淡入 + 上滑 10pt
        let reduce = DesignTokens.Motion.reduceMotion
        panel.setFrameOrigin(CGPoint(x: restOrigin.x, y: restOrigin.y - (reduce ? 0 : 10)))
        panel.alphaValue = 0
        panel.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = DesignTokens.Motion.enterDuration
            ctx.timingFunction = DesignTokens.Motion.easeOutStrong
            panel.animator().alphaValue = 1
            if !reduce { panel.animator().setFrameOrigin(restOrigin) }
        }
        current = panel
        dismissController.schedule(after: 4.5)

        Log.event(.clipboard, "clipboard.toast.show", [
            "hasText": "\(hasText)", "hasQR": "\(hasQR)", "chars": "\(charCount)",
        ])
    }

    /// 剪贴板提示专用缩略图：圆角 8 + 0.5pt 白 .22 描边（比录制 Toast 的角标托架更纯净）
    private static func makeClipboardThumbnailView(image: CGImage, side: CGFloat) -> NSView {
        let holder = NSView(frame: NSRect(origin: .zero, size: NSSize(width: side, height: side)))
        holder.wantsLayer = true
        holder.layer?.shadowColor = NSColor.black.cgColor
        holder.layer?.shadowOpacity = 0.16
        holder.layer?.shadowRadius = 4
        holder.layer?.shadowOffset = CGSize(width: 0, height: -1)
        holder.layer?.shadowPath = CGPath(
            roundedRect: NSRect(origin: .zero, size: NSSize(width: side, height: side)),
            cornerWidth: 8, cornerHeight: 8, transform: nil
        )

        let content = NSImageView(frame: NSRect(origin: .zero, size: NSSize(width: side, height: side)))
        content.image = NSImage(cgImage: image, size: NSSize(width: side, height: side))
        content.imageScaling = .scaleProportionallyUpOrDown
        content.wantsLayer = true
        content.layer?.cornerRadius = 8
        content.layer?.masksToBounds = true
        content.layer?.borderWidth = 0.5
        content.layer?.borderColor = NSColor.white.withAlphaComponent(0.22).cgColor
        content.layer?.backgroundColor = DesignTokens.capsuleDark.cgColor

        holder.addSubview(content)
        return holder
    }

    /// 录屏 / GIF 保存完成 Toast：
    /// - 初始态与截图 Toast 同构（缩略图 + 格式角标 + 时长/体积 + 右上关闭钮 + 右滑移除）；
    /// - 点击后原地平滑展开为 Apple HUD 动作卡（复制文件 / 访达 / 打开 / 丢弃），不抢焦点。
    static func showRecording(
        _ result: RecordingResult,
        onCopyFile: @escaping @MainActor (URL) -> Void,
        onRevealInFinder: @escaping @MainActor (URL) -> Void,
        onOpen: @escaping @MainActor (URL) -> Void,
        onDiscard: @escaping @MainActor (URL) -> Void
    ) {
        dismissWork?.cancel()
        retireCurrentToast()

        guard let screen = DisplayRegistry.screenAtMouse() ?? NSScreen.main ?? NSScreen.screens.first else { return }
        let visible = screen.visibleFrame
        let width: CGFloat = 304
        let height: CGFloat = 76
        let m = shadowMargin

        let panel = makePanel(width: width, height: height, ignoresMouseEvents: false)

        let (outer, effect) = makeCardContainer(
            cardWidth: width, cardHeight: height, cornerRadius: DesignTokens.Radius.xl
        )

        let thumbSide = DesignTokens.Toast.thumbSide
        let thumbHolder = makeThumbnailView(
            image: result.thumbnail,
            side: thumbSide,
            badgeText: result.format.displayName
        )
        thumbHolder.frame.origin = CGPoint(x: 10, y: 10)
        effect.addSubview(thumbHolder)

        let textX = thumbSide + 20
        let closeReserve: CGFloat = 32
        let titleText = result.format == .mp4 ? "录屏已保存" : "GIF 已保存"
        let title = NSTextField(labelWithString: titleText)
        title.font = DesignTokens.Font.head
        title.textColor = DesignTokens.label1
        title.lineBreakMode = .byTruncatingTail
        title.frame = NSRect(x: textX, y: height - 34, width: width - textX - closeReserve, height: 18)

        let detail = NSTextField(labelWithString: "\(result.formattedDuration) · \(result.formattedSize) · 点击更多操作")
        detail.font = DesignTokens.Font.monoDigit(11)
        detail.textColor = DesignTokens.label2
        detail.lineBreakMode = .byTruncatingTail
        detail.frame = NSRect(x: textX, y: height - 53, width: width - textX - 12, height: 15)

        effect.addSubview(title)
        effect.addSubview(detail)

        let restOrigin = CGPoint(
            x: visible.maxX - width - 20 - m,
            y: visible.minY + 20 - m
        )
        let swipeController = ToastSwipeController(panel: panel, restOrigin: restOrigin, cardWidth: width)
        outer.swipeController = swipeController

        let clickView = ToastClickView(frame: effect.bounds)
        clickView.targetCard = effect
        clickView.swipeController = swipeController
        clickView.onClick = { [weak panel] in
            guard let panel, current === panel else { return }
            cancelDismissIfCurrent(panel)
            presentExpandedRecordingActions(
                replacing: panel,
                on: screen,
                result: result,
                onCopyFile: onCopyFile,
                onRevealInFinder: onRevealInFinder,
                onOpen: onOpen,
                onDiscard: onDiscard
            )
        }
        clickView.autoresizingMask = [.width, .height]
        effect.addSubview(clickView)

        let closeBtn = ToastCloseButton {
            swipeController.commitSwipeDismiss()
        }
        closeBtn.frame = NSRect(x: width - 8 - 20, y: height - 8 - 20, width: 20, height: 20)
        effect.addSubview(closeBtn)

        let hoverTracker = ToastCardHoverTracker(frame: effect.bounds)
        hoverTracker.autoresizingMask = [.width, .height]
        effect.addSubview(hoverTracker)

        let dismissController = ToastAutoDismissController(panel: panel, hoverExitDelay: 2.0)
        dismissController.bind(swipeController: swipeController, hoverTracker: hoverTracker, closeButton: closeBtn)

        panel.contentView = outer

        let reduce = DesignTokens.Motion.reduceMotion
        panel.setFrameOrigin(CGPoint(x: restOrigin.x, y: restOrigin.y - (reduce ? 0 : 10)))
        panel.alphaValue = 0
        panel.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = DesignTokens.Motion.enterDuration
            ctx.timingFunction = DesignTokens.Motion.easeOutStrong
            panel.animator().alphaValue = 1
            if !reduce { panel.animator().setFrameOrigin(restOrigin) }
        }
        current = panel

        dismissController.schedule(after: 6.0)

        Log.event(.recording, "recording.toast.show", [
            "format": result.format.rawValue,
            "bytes": "\(result.fileSizeBytes)",
        ])
    }

    private static func presentExpandedRecordingActions(
        replacing oldPanel: NSPanel,
        on screen: NSScreen,
        result: RecordingResult,
        onCopyFile: @escaping @MainActor (URL) -> Void,
        onRevealInFinder: @escaping @MainActor (URL) -> Void,
        onOpen: @escaping @MainActor (URL) -> Void,
        onDiscard: @escaping @MainActor (URL) -> Void
    ) {
        oldPanel.orderOut(nil)
        if current === oldPanel { current = nil }

        let visible = screen.visibleFrame
        let width: CGFloat = 334
        let height: CGFloat = 114
        let m = shadowMargin

        let panel = makePanel(width: width, height: height, ignoresMouseEvents: false)

        let (outer, effect) = makeCardContainer(
            cardWidth: width, cardHeight: height, cornerRadius: DesignTokens.Radius.xl
        )

        let origin = CGPoint(
            x: visible.maxX - width - 20 - m,
            y: visible.minY + 20 - m
        )
        let swipeController = ToastSwipeController(panel: panel, restOrigin: origin, cardWidth: width)
        outer.swipeController = swipeController

        let dismissController = ToastAutoDismissController(panel: panel, hoverExitDelay: 4.0)

        // 顶部信息区
        let thumbSide: CGFloat = 42
        let thumbHolder = makeThumbnailView(
            image: result.thumbnail,
            side: thumbSide,
            badgeText: result.format.displayName
        )
        thumbHolder.frame.origin = CGPoint(x: 12, y: height - 12 - thumbSide)
        effect.addSubview(thumbHolder)

        let textX = 12 + thumbSide + 10

        let fileNameLabel = NSTextField(labelWithString: result.fileURL.lastPathComponent)
        fileNameLabel.font = DesignTokens.Font.head
        fileNameLabel.textColor = DesignTokens.label1
        fileNameLabel.lineBreakMode = .byTruncatingMiddle
        fileNameLabel.frame = NSRect(x: textX, y: height - 32, width: width - textX - 38, height: 18)
        effect.addSubview(fileNameLabel)

        let metaLabel = NSTextField(
            labelWithString: "\(result.formattedDuration) · \(result.formattedSize) · \(result.pixelWidth)×\(result.pixelHeight)"
        )
        metaLabel.font = DesignTokens.Font.monoDigit(11)
        metaLabel.textColor = DesignTokens.label2
        metaLabel.lineBreakMode = .byTruncatingTail
        metaLabel.frame = NSRect(x: textX, y: height - 50, width: width - textX - 16, height: 15)
        effect.addSubview(metaLabel)

        // 0.5pt 发丝分隔线
        let hair = NSView(frame: NSRect(x: 12, y: 48, width: width - 24, height: 0.5))
        hair.wantsLayer = true
        hair.layer?.backgroundColor = DesignTokens.hair.cgColor
        effect.addSubview(hair)

        // 底部与标题区域鼠标右拖支持（置于按钮与关闭钮之下）
        let dragClickView = ToastClickView(frame: effect.bounds)
        dragClickView.swipeController = swipeController
        dragClickView.autoresizingMask = [.width, .height]
        effect.addSubview(dragClickView)

        let closeBtn = ToastCloseButton {
            swipeController.commitSwipeDismiss()
        }
        closeBtn.frame = NSRect(x: width - 32, y: height - 32, width: 22, height: 22)
        effect.addSubview(closeBtn)

        // 底部操作按钮行
        let copyFileBtn = ToastActionPillButton(
            symbol: "doc.on.doc",
            title: "复制文件",
            style: .primary
        ) {
            cancelDismissIfCurrent(panel)
            panel.orderOut(nil)
            if current === panel { current = nil }
            onCopyFile(result.fileURL)
        }
        let finderBtn = ToastActionPillButton(
            symbol: "folder",
            title: "访达",
            style: .normal
        ) {
            onRevealInFinder(result.fileURL)
            dismissController.dismissNow()
        }
        let openBtn = ToastActionPillButton(
            symbol: "play.circle",
            title: "预览",
            style: .normal
        ) {
            onOpen(result.fileURL)
            dismissController.dismissNow()
        }
        let discardBtn = ToastActionPillButton(
            symbol: "trash",
            title: "丢弃",
            style: .destructive
        ) {
            cancelDismissIfCurrent(panel)
            panel.orderOut(nil)
            if current === panel { current = nil }
            onDiscard(result.fileURL)
        }

        let btnStack = NSStackView(views: [copyFileBtn, finderBtn, openBtn, discardBtn])
        btnStack.orientation = .horizontal
        btnStack.alignment = .centerY
        btnStack.spacing = 6
        btnStack.frame = NSRect(x: 12, y: 11, width: width - 24, height: 28)
        effect.addSubview(btnStack)

        let hoverTracker = ToastCardHoverTracker(frame: effect.bounds)
        hoverTracker.autoresizingMask = [.width, .height]
        effect.addSubview(hoverTracker, positioned: .below, relativeTo: closeBtn)

        dismissController.bind(swipeController: swipeController, hoverTracker: hoverTracker, closeButton: closeBtn)

        panel.contentView = outer
        panel.setFrameOrigin(origin)
        panel.alphaValue = 0.92
        panel.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.16
            ctx.timingFunction = DesignTokens.Motion.easeOutStrong
            panel.animator().alphaValue = 1
        }
        current = panel
        dismissController.schedule(after: 6.5)
    }

    private static func makeThumbnailView(
        image: CGImage?,
        side: CGFloat,
        badgeText: String
    ) -> NSView {
        let holder = NSView(frame: NSRect(origin: .zero, size: NSSize(width: side, height: side)))
        holder.wantsLayer = true
        holder.layer?.shadowColor = NSColor.black.cgColor
        holder.layer?.shadowOpacity = 0.16
        holder.layer?.shadowRadius = 4
        holder.layer?.shadowOffset = CGSize(width: 0, height: -1)
        holder.layer?.shadowPath = CGPath(
            roundedRect: NSRect(origin: .zero, size: NSSize(width: side, height: side)),
            cornerWidth: 7, cornerHeight: 7, transform: nil
        )

        let content = NSView(frame: NSRect(origin: .zero, size: NSSize(width: side, height: side)))
        content.wantsLayer = true
        content.layer?.cornerRadius = 7
        content.layer?.masksToBounds = true
        content.layer?.borderWidth = 0.5
        content.layer?.borderColor = NSColor.black.withAlphaComponent(0.14).cgColor
        content.layer?.backgroundColor = DesignTokens.capsuleDark.cgColor

        if let image {
            let imgView = NSImageView(frame: content.bounds)
            imgView.image = NSImage(cgImage: image, size: NSSize(width: side, height: side))
            imgView.imageScaling = .scaleProportionallyUpOrDown
            content.addSubview(imgView)
        } else {
            let fallback = NSImageView(frame: content.bounds.insetBy(dx: 12, dy: 12))
            fallback.image = NSImage(systemSymbolName: "film", accessibilityDescription: nil)
            fallback.contentTintColor = DesignTokens.label1
            content.addSubview(fallback)
        }

        let badge = NSTextField(labelWithString: badgeText)
        badge.font = .systemFont(ofSize: 8.5, weight: .bold)
        badge.textColor = .white
        badge.alignment = .center
        badge.wantsLayer = true
        badge.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.68).cgColor
        badge.layer?.cornerRadius = 3.5
        badge.frame = NSRect(x: side - 27, y: 3, width: 24, height: 12)
        content.addSubview(badge)

        holder.addSubview(content)
        return holder
    }
}

@MainActor
private final class ToastActionPillButton: NSView {
    @MainActor
    enum Style {
        case primary
        case normal
        case destructive

        var idleBg: NSColor {
            switch self {
            case .primary: return DesignTokens.accent
            case .normal: return DesignTokens.fill
            case .destructive: return DesignTokens.statusError.withAlphaComponent(0.14)
            }
        }

        var hoverBg: NSColor {
            switch self {
            case .primary: return DesignTokens.accentHover
            case .normal: return DesignTokens.fillHover
            case .destructive: return DesignTokens.statusError.withAlphaComponent(0.24)
            }
        }

        var foreground: NSColor {
            switch self {
            case .primary: return .white
            case .normal: return DesignTokens.label1
            case .destructive: return DesignTokens.statusError
            }
        }
    }

    private let style: Style
    private let onTap: () -> Void
    private var tracking: NSTrackingArea?

    init(symbol: String, title: String, style: Style, onTap: @escaping () -> Void) {
        self.style = style
        self.onTap = onTap
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 7
        layer?.cornerCurve = .continuous
        layer?.backgroundColor = style.idleBg.cgColor

        let icon = NSImageView()
        icon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 11, weight: .medium))
        icon.contentTintColor = style.foreground
        icon.translatesAutoresizingMaskIntoConstraints = false

        let label = NSTextField(labelWithString: title)
        label.font = .systemFont(ofSize: 11, weight: .medium)
        label.textColor = style.foreground
        label.translatesAutoresizingMaskIntoConstraints = false

        let stack = NSStackView(views: [icon, label])
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 4
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)

        translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 26),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 9),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -9),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError() }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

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
        layer?.backgroundColor = style.hoverBg.cgColor
    }

    override func mouseExited(with event: NSEvent) {
        layer?.backgroundColor = style.idleBg.cgColor
    }

    override func mouseDown(with event: NSEvent) {
        TactilePress.animate(view: self, pressed: true)
    }

    override func mouseUp(with event: NSEvent) {
        TactilePress.animate(view: self, pressed: false)
        let pt = convert(event.locationInWindow, from: nil)
        if bounds.contains(pt) {
            onTap()
        }
    }
}

@MainActor
private final class ToastCloseButton: NSView {
    private let icon = NSImageView()
    private let onTap: () -> Void
    private var tracking: NSTrackingArea?
    private var isCardHovered = false
    private var isButtonHovered = false

    init(onTap: @escaping () -> Void) {
        self.onTap = onTap
        super.init(frame: .zero)
        wantsLayer = true
        icon.image = NSImage(systemSymbolName: "xmark", accessibilityDescription: "关闭")?
            .withSymbolConfiguration(.init(pointSize: 9.5, weight: .semibold))
        icon.translatesAutoresizingMaskIntoConstraints = false
        addSubview(icon)
        NSLayoutConstraint.activate([
            icon.centerXAnchor.constraint(equalTo: centerXAnchor),
            icon.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        refreshVisualState()
    }

    required init?(coder: NSCoder) { fatalError() }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func layout() {
        super.layout()
        layer?.cornerRadius = bounds.height / 2
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshVisualState()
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

    func setCardHovered(_ hovered: Bool) {
        guard isCardHovered != hovered else { return }
        isCardHovered = hovered
        refreshVisualState()
    }

    private func refreshVisualState() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            if isButtonHovered {
                layer?.backgroundColor = DesignTokens.fillHover.cgColor
                icon.contentTintColor = DesignTokens.label1
            } else {
                layer?.backgroundColor = NSColor.clear.cgColor
                icon.contentTintColor = isCardHovered ? DesignTokens.label2 : DesignTokens.label3
            }
        }
    }

    override func mouseEntered(with event: NSEvent) {
        isButtonHovered = true
        refreshVisualState()
    }

    override func mouseExited(with event: NSEvent) {
        isButtonHovered = false
        refreshVisualState()
    }

    override func mouseDown(with event: NSEvent) {
        TactilePress.animate(view: self, pressed: true)
    }

    override func mouseUp(with event: NSEvent) {
        TactilePress.animate(view: self, pressed: false)
        let pt = convert(event.locationInWindow, from: nil)
        if bounds.contains(pt) {
            onTap()
        }
    }
}

@MainActor
private final class ToastCardHoverTracker: NSView {
    var onHoverChange: ((Bool) -> Void)?
    private var tracking: NSTrackingArea?

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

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

    override func mouseEntered(with event: NSEvent) { onHoverChange?(true) }
    override func mouseExited(with event: NSEvent) { onHoverChange?(false) }
}

/// 统一管理 Toast 悬停、右滑手势与拖拽出图时的自动退场调度，避免各卡片重复样板或状态竞争
@MainActor
private final class ToastAutoDismissController {
    private weak var panel: NSPanel?
    private let hoverExitDelay: TimeInterval
    private var isHovering = false
    private var isSwiping = false
    private var isFileDragging = false

    init(panel: NSPanel, hoverExitDelay: TimeInterval) {
        self.panel = panel
        self.hoverExitDelay = hoverExitDelay
    }

    func bind(
        swipeController: ToastSwipeController,
        hoverTracker: ToastCardHoverTracker?,
        closeButton: ToastCloseButton?
    ) {
        swipeController.onInteractionChanged = { [self] interacting in
            isSwiping = interacting
            refreshTimer()
        }
        hoverTracker?.onHoverChange = { [self, weak closeButton] inside in
            isHovering = inside
            closeButton?.setCardHovered(inside)
            refreshTimer()
        }
    }

    func schedule(after delay: TimeInterval) {
        guard let panel, !isHovering, !isSwiping, !isFileDragging else { return }
        CaptureToast.scheduleDismissWork(for: panel, after: delay)
    }

    func setFileDragging(_ dragging: Bool) {
        isFileDragging = dragging
        refreshTimer()
    }

    func dismissNow() {
        guard let panel else { return }
        CaptureToast.dismissImmediately(panel: panel)
    }

    private func refreshTimer() {
        guard let panel else { return }
        if isHovering || isSwiping || isFileDragging {
            CaptureToast.cancelDismissIfCurrent(panel)
        } else {
            CaptureToast.scheduleDismissWork(for: panel, after: hoverExitDelay)
        }
    }
}

/// 原生级「右滑移除」手势引擎：支持触控板双指横向右滑（兼容自然滚动开关）+ 鼠标左键向右拖拽
@MainActor
private final class ToastSwipeController {
    private weak var panel: NSPanel?
    private let restOrigin: CGPoint
    private let cardWidth: CGFloat
    private let travelWidth: CGFloat
    var onInteractionChanged: ((Bool) -> Void)?

    private(set) var isDismissing = false
    private var isTrackpadSwiping = false
    private var isMouseSwiping = false
    private var offsetX: CGFloat = 0
    private var lastVelocityX: CGFloat = 0

    init(panel: NSPanel, restOrigin: CGPoint, cardWidth: CGFloat) {
        self.panel = panel
        self.restOrigin = restOrigin
        self.cardWidth = cardWidth
        self.travelWidth = cardWidth + 36
    }

    func commitSwipeDismiss() {
        guard !isDismissing else { return }
        isDismissing = true
        isTrackpadSwiping = false
        isMouseSwiping = false
        guard let panel else { return }
        CaptureToast.playSwipeDismissExit(
            panel: panel,
            restOrigin: restOrigin,
            travelWidth: travelWidth
        )
    }

    func updateInteractiveOffset(_ dx: CGFloat) {
        guard !isDismissing else { return }
        if !isMouseSwiping {
            isMouseSwiping = true
            isTrackpadSwiping = false
            onInteractionChanged?(true)
        }
        lastVelocityX = dx - offsetX
        offsetX = dx
        applyInteractivePosition(offsetX: offsetX)
        if offsetX >= cardWidth * 0.58 {
            commitSwipeDismiss()
        }
    }

    func finishInteractiveSwipe(velocity: CGFloat? = nil) {
        guard !isDismissing, isMouseSwiping else { return }
        isMouseSwiping = false
        let v = velocity ?? lastVelocityX
        if offsetX >= 44 || (offsetX >= 18 && v >= 8) {
            commitSwipeDismiss()
        } else {
            snapBackToRest()
        }
    }

    func handleScrollWheel(_ event: NSEvent) {
        guard !isDismissing, !isMouseSwiping else { return }

        let rawDX = event.hasPreciseScrollingDeltas ? event.scrollingDeltaX : event.scrollingDeltaX * 14
        let rawDY = event.hasPreciseScrollingDeltas ? event.scrollingDeltaY : event.scrollingDeltaY * 14
        // 自然滚动开启(默认 true)时双指向右滑 scrollingDeltaX > 0；关闭时双指向右滑 scrollingDeltaX < 0
        let rightDX = event.isDirectionInvertedFromDevice ? rawDX : -rawDX

        if event.phase == .ended || event.phase == .cancelled {
            if isTrackpadSwiping {
                isTrackpadSwiping = false
                if offsetX >= 44 || (offsetX >= 18 && lastVelocityX >= 8) {
                    commitSwipeDismiss()
                } else {
                    snapBackToRest()
                }
            }
            return
        }

        if event.phase == .began || event.phase == .changed {
            if !isTrackpadSwiping {
                guard rightDX > 1.5, abs(rightDX) > abs(rawDY) else { return }
                isTrackpadSwiping = true
                offsetX = 0
                lastVelocityX = 0
                onInteractionChanged?(true)
            }
            offsetX += rightDX
            lastVelocityX = rightDX
            applyInteractivePosition(offsetX: offsetX)
            if offsetX >= cardWidth * 0.58 {
                isTrackpadSwiping = false
                commitSwipeDismiss()
            }
            return
        }

        // 离散鼠标横向滚轮兜底（排除触控板惯性尾帧）
        if event.phase.isEmpty && event.momentumPhase.isEmpty {
            if rightDX >= 24 && abs(rightDX) > abs(rawDY) {
                commitSwipeDismiss()
            }
        }
    }

    private func applyInteractivePosition(offsetX: CGFloat) {
        guard let panel else { return }
        if offsetX >= 0 {
            panel.setFrameOrigin(CGPoint(x: restOrigin.x + offsetX, y: restOrigin.y))
            panel.alphaValue = max(0.15, 1.0 - offsetX / max(120, cardWidth * 0.85))
        } else {
            let damped = max(-12, offsetX * 0.18)
            panel.setFrameOrigin(CGPoint(x: restOrigin.x + damped, y: restOrigin.y))
            panel.alphaValue = 1
        }
    }

    private func snapBackToRest() {
        offsetX = 0
        lastVelocityX = 0
        guard let panel else {
            onInteractionChanged?(false)
            return
        }
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = DesignTokens.Motion.reduceMotion ? 0.1 : 0.18
            ctx.timingFunction = DesignTokens.Motion.easeOutStrong
            panel.animator().setFrameOrigin(restOrigin)
            panel.animator().alphaValue = 1.0
        }, completionHandler: { [weak self] in
            Task { @MainActor in
                self?.onInteractionChanged?(false)
            }
        })
    }
}

/// toast 点击/拖出与右滑移除交互层（全幅 hit-test，首击激活 + 轻按触觉反馈）
///
/// 拖拽意图分流：
/// - 缩略图区域起拖，或拖拽方向非水平向右 → 走文件拖出（`onBeginDrag`）
/// - 水平向右拖拽（基于全局 `NSEvent.mouseLocation` 差值防窗口移位自激震荡）→ 实时驱动 `swipeController`
private final class ToastClickView: NSView {
    private enum DragMode {
        case none
        case fileDrag
        case swipeDismiss
    }

    weak var targetCard: NSView?
    var directFileDragRect: NSRect?
    weak var swipeController: ToastSwipeController?
    var onClick: (() -> Void)?
    /// 起拖回调：返回 true 表示拖拽会话已被接管（此后本次 `mouseUp` 不再触发 onClick）
    var onBeginDrag: ((NSEvent, NSView) -> Bool)?
    var onHoverChange: ((Bool) -> Void)?
    private var tracking: NSTrackingArea?
    /// 起拖位移阈值：5pt 以内仍当点击（手指/触控板微抖不算拖）
    private static let dragThreshold: CGFloat = 5
    private var pressPoint: NSPoint?
    private var pressScreenPoint: NSPoint?
    private var dragMode: DragMode = .none
    private var didAttemptFileDrag = false
    private var lastScreenDX: CGFloat = 0
    private var lastMouseVelocityX: CGFloat = 0

    private var hasPointerAction: Bool {
        onClick != nil || onBeginDrag != nil
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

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
        if hasPointerAction {
            addCursorRect(bounds, cursor: .pointingHand)
        }
    }

    override func mouseEntered(with event: NSEvent) {
        onHoverChange?(true)
    }

    override func mouseExited(with event: NSEvent) {
        onHoverChange?(false)
    }

    override func mouseDown(with event: NSEvent) {
        pressPoint = convert(event.locationInWindow, from: nil)
        pressScreenPoint = NSEvent.mouseLocation
        dragMode = .none
        didAttemptFileDrag = false
        lastScreenDX = 0
        lastMouseVelocityX = 0
        if hasPointerAction, let card = targetCard {
            TactilePress.animate(view: card, pressed: true, scale: 0.985)
        }
    }

    override func mouseDragged(with event: NSEvent) {
        guard let startLocal = pressPoint, let startScreen = pressScreenPoint else { return }
        let currentScreen = NSEvent.mouseLocation
        let screenDX = currentScreen.x - startScreen.x
        let screenDY = currentScreen.y - startScreen.y

        if dragMode == .swipeDismiss {
            lastMouseVelocityX = screenDX - lastScreenDX
            lastScreenDX = screenDX
            swipeController?.updateInteractiveOffset(screenDX)
            return
        }

        guard dragMode == .none, !didAttemptFileDrag else { return }
        let distance = (screenDX * screenDX + screenDY * screenDY).squareRoot()
        guard distance >= Self.dragThreshold else { return }

        let inDirectFileZone = directFileDragRect?.contains(startLocal) ?? false
        let isHorizontalRight = screenDX >= Self.dragThreshold && screenDX > abs(screenDY) * 1.15

        if onBeginDrag != nil && (inDirectFileZone || !isHorizontalRight) {
            // 只尝试一次：起拖失败（端口不接）就退回点击语义，不反复骚扰拖拽协调器
            didAttemptFileDrag = true
            if let card = targetCard {
                TactilePress.animate(view: card, pressed: false)
            }
            if onBeginDrag?(event, self) == true {
                dragMode = .fileDrag
            }
        } else if screenDX >= Self.dragThreshold && screenDX > abs(screenDY), let swipeController {
            dragMode = .swipeDismiss
            if let card = targetCard {
                TactilePress.animate(view: card, pressed: false)
            }
            lastScreenDX = screenDX
            lastMouseVelocityX = screenDX
            swipeController.updateInteractiveOffset(screenDX)
        }
    }

    override func mouseUp(with event: NSEvent) {
        let mode = dragMode
        let velocity = lastMouseVelocityX
        pressPoint = nil
        pressScreenPoint = nil
        dragMode = .none
        didAttemptFileDrag = false
        lastScreenDX = 0
        lastMouseVelocityX = 0

        if hasPointerAction, let card = targetCard {
            TactilePress.animate(view: card, pressed: false)
        }
        if mode == .swipeDismiss {
            swipeController?.finishInteractiveSwipe(velocity: velocity)
            return
        }
        guard mode != .fileDrag else { return }
        let local = convert(event.locationInWindow, from: nil)
        guard bounds.contains(local) else { return }
        onClick?()
    }
}

/// 透明外框：卡片外的投影留白区 hitTest 返回 nil，点击穿透给桌面；响应整卡触控板双指右滑
private final class ToastOuterView: NSView {
    var cardFrame: NSRect = .zero
    var swipeController: ToastSwipeController?

    override func hitTest(_ point: NSPoint) -> NSView? {
        let local = convert(point, from: superview)
        return cardFrame.contains(local) ? super.hitTest(point) : nil
    }

    override func scrollWheel(with event: NSEvent) {
        if let swipeController {
            swipeController.handleScrollWheel(event)
            return
        }
        super.scrollWheel(with: event)
    }
}

/// 不抢焦点的浮层（LSUIElement 下也可靠显示，HUD 档统一钉暗以保证白字与玻璃对比度）
private final class ToastPanel: NSPanel {
    override init(
        contentRect: NSRect,
        styleMask style: NSWindow.StyleMask,
        backing backingStoreType: NSWindow.BackingStoreType,
        defer flag: Bool
    ) {
        super.init(contentRect: contentRect, styleMask: style, backing: backingStoreType, defer: flag)
        appearance = NSAppearance(named: .darkAqua)
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}
