import AppKit
import Carbon.HIToolbox
import CoreGraphics
import QuartzCore

/// 贴图内容视图：1:1 像素精确绘制（不重采样）+ 6pt 圆角 + 1px 白描边 + 交互转发。
/// isFlipped 场景：CGContext.draw 假设 Y-up，本视图 Y-down ⇒ 局部镜像一次再 draw
/// （同 Sources/Overlay/OverlayWindow.swift drawEditor 的翻转处理）。
///
/// 成组视觉（重设计：成员白垫保留，描边收进 token）：8pt 白垫 + 1px hair 描边
/// + 10pt 圆角（窗体已由 controller.setInGroup 外扩 9pt）。
/// 吸附反馈（snapcut-collage-ui §03 重设计）：1.5pt accent outline + 3.5pt soft ring
/// α.10↔.22 透明度脉冲（CABasicAnimation autoreverse 1.2s，对齐 Scroll 选区语言）——
/// 删除 blur 12 α.9 蓝色外发光与硬编码 #4C8DFF。
@MainActor
final class PinContentView: NSView {
    static let cornerRadius: CGFloat = 6
    static let groupCornerRadius: CGFloat = 10
    /// 贴图描边宽度：0.5pt（审查：1px 纯白是全产品最硬的边 → 0.5 阶）
    static let borderWidth: CGFloat = 0.5
    /// 未成组贴图描边色：white .55（原 alpha 1.0 纯白；分离度改由 0.5pt 半透线承担）
    static let looseBorderAlpha: CGFloat = 0.55

    weak var controller: PinWindowController?

    /// 右下角百分比读数（缩放 / ⌥透明度共用）
    let hud = PinHUDView(frame: .zero)

    /// 右上角悬停关闭按钮（20×20 深半透圆钮，悬停时柔显，一键关闭单张贴图）
    private let closeButton = PinHoverCloseButton()

    /// 左上角悬停「拖出」胶囊句柄（52×20 胶囊 + 抓手图标 + `拖出` 白字，按住拖即出图）。
    /// 与右上角的点击按钮组（实况文本 T / 关闭 ×）左右分区：左上拖出 · 右上点按。
    private let dragHandle = PinDragHandleView()

    /// 实况文本宿主（垫在最底层：右上角按钮 / HUD 永远压在它上面保持可点击可读）
    private let liveTextHost = PinLiveTextHostView(frame: .zero)
    /// 右上角实况文本圆钮（位于关闭钮左侧 6pt，20×20 同规范）
    private let liveTextButton = PinHoverLiveTextButton()
    /// 右上角「标注 / 编辑贴图」圆钮（实况文本钮左侧；实况文本未就绪时直接紧贴关闭钮）
    private let editButton = PinHoverEditButton()
    /// 后台静默分析是否识别到文字（无文字则整条实况文本入口不出现）
    private var hasLiveText = false
    /// 鼠标是否停在贴图上（悬停按钮组的显隐依据）
    private var isHovering = false
    /// 悬停按钮组在当前尺寸下是否拥挤（宽 < 84 或高 < 44 时只留关闭钮）
    private var controlsTooSmall: Bool { bounds.width < 84 || bounds.height < 44 }

    private var hoverTrackingArea: NSTrackingArea?

    /// ⌃+拖出：按下点（nil = 本次按下不是 ⌃ 拖出路径）
    private var controlDragOrigin: CGPoint?
    /// ⌃+拖出：本会话是否已真正起拖（避免 mouseDragged 反复发起）
    private var controlDragTriggered = false
    /// ⌃单击被系统派发成右键事件时的待命标记（未拖动松手才弹右键菜单）
    private var isControlRightPending = false

    /// 吸附预览（拖动中贴合：移动卡与目标卡都亮）；视觉由 CAShapeLayer 承担
    private var snapGlow = false

    /// 吸附高亮图层：1.5pt accent outline + 3.5pt soft ring（透明度脉冲）
    private var snapOutlineLayer: CAShapeLayer?
    private var snapRingLayer: CAShapeLayer?

    override init(frame: NSRect) {
        super.init(frame: frame)
        liveTextHost.frame = bounds
        addSubview(liveTextHost)
        liveTextHost.onScrollWheel = { [weak self] event in
            // 划词态下的滚轮依然要能缩放（⌥ 调透明度）；锚点按内容视图（翻转）坐标换算
            guard let self else { return }
            self.controller?.handleScroll(event, anchor: self.convert(event.locationInWindow, from: nil))
        }
        liveTextHost.onMagnify = { [weak self] event in
            guard let self else { return }
            let factor = max(0.2, 1 + event.magnification)
            self.controller?.applyZoom(
                factor: factor,
                anchor: self.convert(event.locationInWindow, from: nil)
            )
        }
        liveTextHost.onCopyCompleted = { [weak self] in
            self?.controller?.showHUD("已复制文字")
        }
        liveTextHost.onShowHUD = { [weak self] message in
            self?.controller?.showHUD(message)
        }
        liveTextHost.onRequestExit = { [weak self] in
            self?.controller?.setLiveTextActive(false)
        }

        hud.isHidden = true
        hud.alphaValue = 0
        // 固定贴住右下角：翻转坐标下 min-Y 视觉上是顶部，顶部/左侧边距可伸缩
        hud.autoresizingMask = [.minXMargin, .minYMargin]
        addSubview(hud)

        closeButton.alphaValue = 0
        closeButton.isHidden = true
        closeButton.target = self
        closeButton.action = #selector(menuClose)
        addSubview(closeButton)

        dragHandle.alphaValue = 0
        dragHandle.isHidden = true
        dragHandle.contentView = self
        addSubview(dragHandle)

        liveTextButton.alphaValue = 0
        liveTextButton.isHidden = true
        liveTextButton.target = self
        liveTextButton.action = #selector(menuToggleLiveText)
        addSubview(liveTextButton)

        editButton.alphaValue = 0
        editButton.isHidden = true
        editButton.target = self
        editButton.action = #selector(menuEditPin)
        addSubview(editButton)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("PinContentView 只走代码创建") }

    // MARK: - 响应链 / 事件

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    /// 未激活窗口的首次鼠标交互直接生效（用户病例 2026-11-16：「钉住之后第一
    /// 时间三指无法移动截图」）——macOS 默认未激活窗的首击只激活不交互（三指
    /// 拖移同样走此路径），贴图窗独立于激活态，必须 override。
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func layout() {
        super.layout()
        liveTextHost.frame = bounds
        refreshLiveTextButtonVisibility(animated: false)
        refreshEditButtonVisibility(animated: false)
        layoutHoverButtons()
        refreshDragHandleVisibility(animated: false)
    }

    /// 悬停按钮组排布（左静右动分区）：
    /// - 右上角（点击组，右 → 左）：关闭钮 · 实况文本钮 · 标注/编辑钮，间距 6pt；
    ///   实况文本钮隐藏（无文字 / 还没识别完）时不占位，标注钮直接紧跟关闭钮左侧——
    ///   三颗永远不重叠，也不会在没文字时留一个空洞；
    /// - 左上角（拖拽句柄）：固定 `x: 8, y: 8` 的胶囊标签，与点击组彻底分开——
    ///   用户一眼能看到「左上拖出 · 右上点按」两个区域，而不是一排同形状圆钮。
    private func layoutHoverButtons() {
        let btnSide: CGFloat = 20
        let inset: CGFloat = 8
        let gap: CGFloat = 6
        closeButton.frame = NSRect(
            x: max(4, bounds.width - btnSide - inset),
            y: inset,
            width: btnSide,
            height: btnSide
        )
        // 实况文本钮在关闭钮左侧 6pt（同高同宽，同一套发丝边/TactilePress 语言）
        liveTextButton.frame = NSRect(
            x: closeButton.frame.minX - btnSide - gap,
            y: inset,
            width: btnSide,
            height: btnSide
        )
        let editAnchor = liveTextButton.isHidden ? closeButton.frame.minX : liveTextButton.frame.minX
        editButton.frame = NSRect(
            x: editAnchor - btnSide - gap,
            y: inset,
            width: btnSide,
            height: btnSide
        )
        // 拖出句柄：贴图左上角，不再挤在点击组里
        let handleSide = PinDragHandleView.capsuleSize
        dragHandle.frame = NSRect(x: inset, y: inset, width: handleSide.width, height: handleSide.height)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverTrackingArea { removeTrackingArea(hoverTrackingArea) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        hoverTrackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        isHovering = true
        if bounds.width >= 56, bounds.height >= 44 {
            closeButton.isHidden = false
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.14
                ctx.timingFunction = DesignTokens.Motion.easeOutStrong
                closeButton.animator().alphaValue = 1
            }
        }
        refreshLiveTextButtonVisibility(animated: true)
        refreshEditButtonVisibility(animated: true)
        refreshDragHandleVisibility(animated: true)
    }

    override func mouseExited(with event: NSEvent) {
        isHovering = false
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.12
            ctx.timingFunction = DesignTokens.Motion.easeOutStrong
            closeButton.animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.closeButton.alphaValue < 0.05 else { return }
                self.closeButton.isHidden = true
            }
        })
        // 划词态下实况文本钮常驻（mouseExited 只淡出关闭钮/标注钮）
        refreshLiveTextButtonVisibility(animated: true)
        refreshEditButtonVisibility(animated: true)
        refreshDragHandleVisibility(animated: true)
    }

    // MARK: - 实况文本（划词）

    /// 是否处于实况文本划词态（外框蓝边 + 按钮常驻高亮的依据）
    var isLiveTextActive: Bool { liveTextHost.isActive }

    /// 后台静默分析完成后回调：识别到文字才开放入口
    func setLiveTextAvailable(_ available: Bool) {
        guard hasLiveText != available else { return }
        hasLiveText = available
        refreshLiveTextButtonVisibility(animated: true)
    }

    /// 进入/退出划词态（analysis 仅在进入时传入）
    func setLiveTextActive(_ active: Bool, analysis: PinLiveTextResult?) {
        if active, let analysis {
            liveTextHost.activate(with: analysis)
        } else {
            liveTextHost.deactivate()
        }
        liveTextButton.isLiveTextOn = active
        refreshLiveTextButtonVisibility(animated: true)
        // 划词态下拖出句柄让位（划词时整张图是可拖选文本区，句柄会挡字）
        refreshDragHandleVisibility(animated: true)
        needsDisplay = true
    }

    /// 复制当前划选文字；返回 false = 当前没有选区（控制器据此降级为复制图像）
    @discardableResult
    func copySelectedLiveText() -> Bool {
        liveTextHost.copySelectedText()
    }

    /// 实况文本划词态下是否有非空选区
    var hasSelectedLiveText: Bool {
        isLiveTextActive
            && liveTextHost.hasSelection
            && !liveTextHost.selectedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// 离线翻译当前实况文本选区
    func translateSelectedLiveText() {
        liveTextHost.translateSelectedText()
    }

    func selectAllLiveText() {
        liveTextHost.selectAllText()
    }

    /// 悬停按钮组显隐：
    /// - 划词态：实况文本钮常驻 + accent 蓝底（一眼看出当前状态、随时可点退出）；
    /// - 平时：有文字 + 鼠标悬停 → 与关闭钮一起柔和淡入；
    /// - 贴图过小（宽 < 84 / 高 < 44）→ 只留关闭钮，防拥挤。
    private func refreshLiveTextButtonVisibility(animated: Bool) {
        let shouldShow = !controlsTooSmall && (isLiveTextActive || (hasLiveText && isHovering))
        // 实况文本钮显隐一变就重排（右上点击组布局稳定，重排零成本）
        defer { layoutHoverButtons() }
        if shouldShow {
            liveTextButton.isHidden = false
            guard animated, !DesignTokens.Motion.reduceMotion else {
                liveTextButton.alphaValue = 1
                return
            }
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.14
                ctx.timingFunction = DesignTokens.Motion.easeOutStrong
                liveTextButton.animator().alphaValue = 1
            }
        } else {
            guard !liveTextButton.isHidden else { return }
            guard animated, !DesignTokens.Motion.reduceMotion else {
                liveTextButton.alphaValue = 0
                liveTextButton.isHidden = true
                return
            }
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.12
                ctx.timingFunction = DesignTokens.Motion.easeOutStrong
                liveTextButton.animator().alphaValue = 0
            }, completionHandler: { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, self.liveTextButton.alphaValue < 0.05 else { return }
                    guard !self.isLiveTextActive, !self.isHovering else { return }
                    self.liveTextButton.isHidden = true
                    // 隐藏后要让标注钮回贴关闭钮（第 2 格不再占位）
                    self.layoutHoverButtons()
                }
            })
        }
    }

    /// 标注钮显隐：与关闭钮完全同步（贴图过小则不出现，避免压住画面）。
    /// 由 hover 与 layout 驱动，划词态下同样可见——用户随时可以一键去标注。
    private func refreshEditButtonVisibility(animated: Bool) {
        let shouldShow = bounds.width >= 56 && bounds.height >= 44 && isHovering
        defer { layoutHoverButtons() }
        if shouldShow {
            editButton.isHidden = false
            guard animated, !DesignTokens.Motion.reduceMotion else {
                editButton.alphaValue = 1
                return
            }
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.14
                ctx.timingFunction = DesignTokens.Motion.easeOutStrong
                editButton.animator().alphaValue = 1
            }
        } else {
            guard !editButton.isHidden else { return }
            guard animated, !DesignTokens.Motion.reduceMotion else {
                editButton.alphaValue = 0
                editButton.isHidden = true
                return
            }
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.12
                ctx.timingFunction = DesignTokens.Motion.easeOutStrong
                editButton.animator().alphaValue = 0
            }, completionHandler: { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, self.editButton.alphaValue < 0.05, !self.isHovering else { return }
                    self.editButton.isHidden = true
                }
            })
        }
    }

    /// 拖出句柄显隐：贴图太小（宽 < 148 / 高 < 44）时胶囊会遮掉画面 ⇒ 整个不出现。
    /// 148 是硬门槛而非手感值：胶囊占 8…60，右上角三颗钮（关闭 · 实况文本 · 标注）
    /// 最左伸到 `width - 80`，`width ≥ 148` 才保证两区（含 8pt 呼吸）永不重叠。
    /// 划词态让位（划词时图上是文本选择区）；其余情况随鼠标悬停与关闭钮同步柔显。
    private var dragHandleAvailable: Bool { bounds.width >= 148 && bounds.height >= 44 }

    private func refreshDragHandleVisibility(animated: Bool) {
        let shouldShow = dragHandleAvailable && isHovering && !isLiveTextActive
        if shouldShow {
            dragHandle.isHidden = false
            guard animated, !DesignTokens.Motion.reduceMotion else {
                dragHandle.alphaValue = 1
                return
            }
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.14
                ctx.timingFunction = DesignTokens.Motion.easeOutStrong
                dragHandle.animator().alphaValue = 1
            }
        } else {
            guard !dragHandle.isHidden else { return }
            guard animated, !DesignTokens.Motion.reduceMotion else {
                dragHandle.alphaValue = 0
                dragHandle.isHidden = true
                return
            }
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.12
                ctx.timingFunction = DesignTokens.Motion.easeOutStrong
                dragHandle.animator().alphaValue = 0
            }, completionHandler: { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, self.dragHandle.alphaValue < 0.05 else { return }
                    guard !self.isHovering || self.isLiveTextActive else { return }
                    self.dragHandle.isHidden = true
                }
            })
        }
    }

    func setSnapGlow(_ on: Bool) {
        guard snapGlow != on else { return }
        snapGlow = on
        if on {
            installSnapHighlight()
        } else {
            removeSnapHighlight()
        }
    }

    /// 重设计吸附反馈（对齐 Scroll 选区语言）：1.5pt accent outline + 3.5pt soft ring，
    /// ring α.10↔.22 做 1.2s autoreverse 透明度脉冲（GroupFrame.snap* token）。
    /// ring 画在窗体内侧：NSWindow 不渲染 frame 外内容，外扩 ring 会被窗体裁切
    /// （散件窗体 = 图像矩形，无外扩余量）。
    private func installSnapHighlight() {
        wantsLayer = true
        removeSnapHighlight()
        let base = Self.cornerRadius

        let outline = CAShapeLayer()
        outline.frame = bounds
        outline.path = CGPath(
            roundedRect: bounds.insetBy(dx: 0.75, dy: 0.75),
            cornerWidth: max(base - 0.75, 1), cornerHeight: max(base - 0.75, 1), transform: nil
        )
        outline.strokeColor = DesignTokens.accent.cgColor
        outline.fillColor = NSColor.clear.cgColor
        outline.lineWidth = DesignTokens.GroupFrame.snapOutlineWidth
        layer?.addSublayer(outline)
        snapOutlineLayer = outline

        let ringInset = DesignTokens.GroupFrame.snapOutlineWidth + DesignTokens.GroupFrame.snapRingWidth / 2
        let ring = CAShapeLayer()
        ring.frame = bounds
        ring.path = CGPath(
            roundedRect: bounds.insetBy(dx: ringInset, dy: ringInset),
            cornerWidth: max(base - ringInset, 1), cornerHeight: max(base - ringInset, 1), transform: nil
        )
        ring.strokeColor = DesignTokens.accent.cgColor
        ring.fillColor = NSColor.clear.cgColor
        ring.lineWidth = DesignTokens.GroupFrame.snapRingWidth
        ring.opacity = Float(DesignTokens.GroupFrame.snapRingAlphaMin)
        // 透明度脉冲：α .10↔.22，1.2s ease-in-out autoreverse 往复
        let pulse = CABasicAnimation(keyPath: "opacity")
        pulse.fromValue = DesignTokens.GroupFrame.snapRingAlphaMin
        pulse.toValue = DesignTokens.GroupFrame.snapRingAlphaMax
        pulse.duration = DesignTokens.GroupFrame.snapPulseDuration
        pulse.autoreverses = true
        pulse.repeatCount = .infinity
        pulse.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        ring.add(pulse, forKey: "snapRingPulse")
        layer?.addSublayer(ring)
        snapRingLayer = ring
    }

    /// 吸附解除：outline/ring 0.12s fade-out（审查：磁性松开不应闪断瞬消）
    private func removeSnapHighlight() {
        guard let outline = snapOutlineLayer, let ring = snapRingLayer else {
            snapOutlineLayer = nil
            snapRingLayer = nil
            return
        }
        snapOutlineLayer = nil
        snapRingLayer = nil
        ring.removeAnimation(forKey: "snapRingPulse")
        CATransaction.begin()
        CATransaction.setAnimationDuration(0.12)
        CATransaction.setAnimationTimingFunction(CAMediaTimingFunction(name: .easeOut))
        outline.opacity = 0
        ring.opacity = 0
        CATransaction.setCompletionBlock {
            outline.removeFromSuperlayer()
            ring.removeFromSuperlayer()
        }
        CATransaction.commit()
    }

    override func mouseDown(with event: NSEvent) {
        // 手动拖动（设计定稿 §1.1）：普通拖 = 单卡移动 + 磁吸预览；
        // ⌘拖 = 所在组全体刚体移动（吸整组包围盒）；⌥拖 = 拆组拖（脱离所在组）。
        // 拖动/松手事件由 mouseDragged/mouseUp 转发（不 performDrag）。
        let groupDrag = event.modifierFlags.contains(.command)
        let detach = event.modifierFlags.contains(.option)
        // 双击：长图在适配 ↔ 1:1 原生像素间切换，普通图复位 100%（锚在光标处）
        if event.clickCount >= 2 {
            NSApp.activate()
            window?.makeKeyAndOrderFront(nil)
            window?.makeFirstResponder(self)
            controller?.toggleDoubleClickZoom(anchor: convert(event.locationInWindow, from: nil))
            return
        }
        // ⌃+拖动贴图本体：快捷拖出图片文件（位移 ≥5pt 才真起拖，绝不触发移窗）
        if event.modifierFlags.contains(.control) {
            armControlDragOut(with: event)
            return
        }
        controller?.beginDrag(groupDrag: groupDrag, detach: detach)
    }

    override func mouseDragged(with event: NSEvent) {
        if controlDragOrigin != nil {
            handleControlDragOut(with: event)
            return
        }
        controller?.dragMoved()
    }

    override func mouseUp(with event: NSEvent) {
        if controlDragOrigin != nil {
            resetControlDragOut()
            return
        }
        controller?.endDrag()
    }

    override func scrollWheel(with event: NSEvent) {
        // 滚轮/触摸板缩放以光标为锚点；⌥+滚轮调透明度
        controller?.handleScroll(event, anchor: convert(event.locationInWindow, from: nil))
    }

    override func magnify(with event: NSEvent) {
        // 触控板双指捏合缩放（以光标为锚点，兼容长图查看细节）
        let factor = max(0.2, 1 + event.magnification)
        controller?.applyZoom(factor: factor, anchor: convert(event.locationInWindow, from: nil))
    }

    override func rightMouseDown(with event: NSEvent) {
        // ⌃单击会被系统派发成右键事件（与 mouseDown 的 ⌃ 路径可能二选一）：
        // 带 ⌃ 的右键先待命——没拖动、松手时才弹菜单（右键菜单行为零回归）
        if event.modifierFlags.contains(.control) {
            armControlDragOut(with: event)
            isControlRightPending = true
            return
        }
        isControlRightPending = false
        presentContextMenu(at: convert(event.locationInWindow, from: nil))
    }

    override func rightMouseDragged(with event: NSEvent) {
        handleControlDragOut(with: event)
    }

    override func rightMouseUp(with event: NSEvent) {
        let wasPending = isControlRightPending
        let triggered = controlDragTriggered
        isControlRightPending = false
        resetControlDragOut()
        guard wasPending else {
            super.rightMouseUp(with: event)
            return
        }
        // 真的拖出过就不再弹菜单；只按一下松手 = 用户要的就是右键菜单
        guard !triggered else { return }
        presentContextMenu(at: convert(event.locationInWindow, from: nil))
    }

    private func presentContextMenu(at point: CGPoint) {
        buildContextMenu().popUp(positioning: nil, at: point, in: self)
    }

    // MARK: - ⌃+拖动出图（快捷手势）

    /// 按下点待命：位移 ≥5pt 才真正发起文件拖出，否则什么也不做（绝不误触移窗）
    private func armControlDragOut(with event: NSEvent) {
        controlDragOrigin = convert(event.locationInWindow, from: nil)
        controlDragTriggered = false
    }

    private func handleControlDragOut(with event: NSEvent) {
        guard let origin = controlDragOrigin, !controlDragTriggered else { return }
        let current = convert(event.locationInWindow, from: nil)
        guard hypot(current.x - origin.x, current.y - origin.y) >= 5 else { return }
        controlDragTriggered = true
        controller?.beginImageFileDrag(from: self, event: event)
    }

    private func resetControlDragOut() {
        controlDragOrigin = nil
        controlDragTriggered = false
    }

    override func keyDown(with event: NSEvent) {
        let keyCode = Int(event.keyCode)
        if keyCode == kVK_Escape { // Esc（仅窗口为 key 时事件才会到达这里）
            if liveTextHost.dismissTranslateBubbleIfVisible() {
                return
            }
            // 划词态先退划词（不关窗），再按一次才关贴图
            if isLiveTextActive {
                controller?.setLiveTextActive(false)
                return
            }
            controller?.close()
            return
        }
        let mods = event.modifierFlags.intersection([.command, .option, .control, .shift])
        if matchesSendToAIHotkey(keyCode: keyCode, mods: mods) {
            controller?.sendToAI()
            return
        }
        let isL = keyCode == kVK_ANSI_L || event.charactersIgnoringModifiers?.lowercased() == "l"
        if mods == .command, isL {
            if hasSelectedLiveText {
                liveTextHost.translateSelectedText()
            } else {
                controller?.openStructuredOCRPanel(autoTranslate: true)
            }
            return
        }
        let isW = keyCode == kVK_ANSI_W || event.charactersIgnoringModifiers?.lowercased() == "w"
        if mods == .command, isW {
            controller?.close()
            return
        }
        if mods == [.command, .shift], isW {
            controller?.closeCurrentGroup()
            return
        }
        if mods.isEmpty {
            switch keyCode {
            case kVK_ANSI_T:
                controller?.toggleLiveText()
                return
            case kVK_ANSI_D, kVK_ANSI_5:
                controller?.toggleCompareOpacity()
                return
            case kVK_ANSI_0:
                controller?.resetOpacity()
                return
            case kVK_ANSI_E:
                // 划词态下让位给划词（用户此刻在选字）
                guard !isLiveTextActive else { break }
                controller?.requestInPlaceEdit()
                return
            case kVK_ANSI_LeftBracket:
                controller?.nudgeOpacity(by: -PinWindowController.opacityNudgeStep)
                return
            case kVK_ANSI_RightBracket:
                controller?.nudgeOpacity(by: PinWindowController.opacityNudgeStep)
                return
            default:
                break
            }
        }
        super.keyDown(with: event)
    }

    private func resolvedSendToAIHotkey() -> (raw: String, spec: HotkeySpec?) {
        let raw = (AppCoordinatorShared.coordinator?.settings.editorHotkey(for: "sendToAI") ?? "cmd+return")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let spec = raw.isEmpty ? nil : HotkeySpec.parse(raw, allowBare: false)
        return (raw, spec)
    }

    private func matchesSendToAIHotkey(keyCode: Int, mods: NSEvent.ModifierFlags) -> Bool {
        let (raw, spec) = resolvedSendToAIHotkey()
        guard !raw.isEmpty else { return false }
        if let spec {
            let targetMods = EditorKeyRouter.nsEventFlags(spec.modifiers)
            guard mods == targetMods else { return false }
            return UInt32(keyCode) == spec.keyCode
                || (Int(spec.keyCode) == kVK_Return && keyCode == kVK_ANSI_KeypadEnter)
        }
        return mods == .command && (keyCode == kVK_Return || keyCode == kVK_ANSI_KeypadEnter)
    }

    private func buildContextMenu() -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        let isComparing = controller?.isCompareOpacityActive == true
        let compareItem = NSMenuItem(
            title: isComparing ? "退出对比模式 (100%)" : "对比模式 50% (D)",
            action: #selector(menuToggleCompareOpacity),
            keyEquivalent: ""
        )
        compareItem.state = isComparing ? .on : .off
        let liveTextItem = NSMenuItem(
            title: isLiveTextActive ? "退出实况文本 (T)" : "实况文本划词 (T)",
            action: #selector(menuToggleLiveText),
            keyEquivalent: ""
        )
        liveTextItem.state = isLiveTextActive ? .on : .off
        liveTextItem.isEnabled = hasLiveText || isLiveTextActive
        let aiHostSuffix = AppCoordinatorShared.coordinator?.preferredAIHostLabel().map { "（\($0)）" } ?? ""
        let (rawSendHotkey, sendSpec) = resolvedSendToAIHotkey()
        let isDefaultSendHotkey = sendSpec?.modifiers == .command && sendSpec.map { Int($0.keyCode) == kVK_Return } == true
        let sendHotkeyTitleSuffix: String = {
            guard !rawSendHotkey.isEmpty, !isDefaultSendHotkey else { return "" }
            let compact = HotkeySpec.compactDisplay(rawSendHotkey)
            return compact.isEmpty ? "" : " (\(compact))"
        }()
        let sendItem = NSMenuItem(
            title: "发给 AI\(aiHostSuffix)\(sendHotkeyTitleSuffix)",
            action: #selector(menuSendToAI),
            keyEquivalent: isDefaultSendHotkey ? "\r" : ""
        )
        if isDefaultSendHotkey {
            sendItem.keyEquivalentModifierMask = [.command]
        }
        var items: [NSMenuItem] = [
            sendItem,
            NSMenuItem(title: "复制图像", action: #selector(menuCopyImage), keyEquivalent: ""),
            NSMenuItem(title: "标注 / 编辑贴图 (E)", action: #selector(menuEditPin), keyEquivalent: ""),
            liveTextItem,
            NSMenuItem(title: "结构化取字…", action: #selector(menuStructuredOCR), keyEquivalent: ""),
            NSMenuItem(title: "离线翻译…", action: #selector(menuOfflineTranslate), keyEquivalent: ""),
            NSMenuItem(title: "缩放 100%", action: #selector(menuResetZoom), keyEquivalent: ""),
            compareItem,
            buildOpacityMenuItem(),
        ]
        if controller?.inGroup == true {
            items.append(NSMenuItem.separator())
            items.append(NSMenuItem(title: "拆分拼贴组", action: #selector(menuUngroup), keyEquivalent: ""))
            let closeGroupItem = NSMenuItem(title: "关闭整组", action: #selector(menuCloseGroup), keyEquivalent: "w")
            closeGroupItem.keyEquivalentModifierMask = [.command, .shift]
            items.append(closeGroupItem)
        }
        items.append(NSMenuItem.separator())
        let closeItem = NSMenuItem(title: "关闭此贴图", action: #selector(menuClose), keyEquivalent: "w")
        closeItem.keyEquivalentModifierMask = [.command]
        items.append(closeItem)
        for item in items {
            if !item.isSeparatorItem { item.target = self }
            menu.addItem(item)
        }
        return menu
    }

    /// 「透明度」子菜单：5 个勾选档位（最接近当前值打勾，零学习成本地看到可调范围）
    /// + 底部一条禁用提示（把手势 / 快捷键一次性教给用户）。
    private func buildOpacityMenuItem() -> NSMenuItem {
        let levels: [(value: CGFloat, title: String)] = [
            (1.00, "100%（不透明）"),
            (0.80, "80%"),
            (0.60, "60%"),
            (0.40, "40%"),
            (0.25, "25%"),
        ]
        let current = controller?.alpha ?? 1
        let nearest = levels.min { abs($0.value - current) < abs($1.value - current) }?.value ?? 1

        let submenu = NSMenu()
        submenu.autoenablesItems = false
        for level in levels {
            let item = NSMenuItem(title: level.title, action: #selector(menuSetOpacity(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = NSNumber(value: Double(level.value))
            item.state = abs(level.value - nearest) < 0.001 ? .on : .off
            submenu.addItem(item)
        }
        submenu.addItem(.separator())
        let hint = NSMenuItem(title: "提示：⌥/⇧ + 滚轮 或 [ ] 微调", action: nil, keyEquivalent: "")
        hint.isEnabled = false
        submenu.addItem(hint)

        let root = NSMenuItem(title: "透明度", action: nil, keyEquivalent: "")
        root.submenu = submenu
        return root
    }

    @objc private func menuEditPin() { controller?.requestInPlaceEdit() }
    @objc private func menuSetOpacity(_ sender: NSMenuItem) {
        let level = (sender.representedObject as? NSNumber)?.doubleValue ?? 1
        controller?.setOpacityLevel(CGFloat(level), label: PinWindowController.opacityHUDText(CGFloat(level)))
    }
    @objc private func menuCopyImage() { controller?.copyImageToPasteboard() }
    @objc private func menuSendToAI() { controller?.sendToAI() }
    @objc private func menuToggleLiveText() { controller?.toggleLiveText() }
    @objc private func menuStructuredOCR() { controller?.openStructuredOCRPanel() }
    @objc private func menuOfflineTranslate() { controller?.openStructuredOCRPanel(autoTranslate: true) }
    @objc private func menuResetZoom() { controller?.resetZoom(anchor: CGPoint(x: bounds.midX, y: bounds.midY)) }
    @objc private func menuToggleCompareOpacity() { controller?.toggleCompareOpacity() }
    @objc private func menuUngroup() { controller?.ungroupCurrentGroup() }
    @objc private func menuCloseGroup() { controller?.closeCurrentGroup() }
    @objc private func menuClose() { controller?.close() }

    // MARK: - 绘制

    override func draw(_ dirtyRect: NSRect) {
        guard let controller, let ctx = NSGraphicsContext.current?.cgContext else { return }
        let rect = bounds
        let radius = Self.cornerRadius

        // 1. 图像 1:1 像素精确绘制（无论是否成组，贴图本体尺寸永不跳变；成组凝聚感由底层统一磨砂玻璃托盘承担）
        ctx.saveGState()
        ctx.addPath(CGPath(
            roundedRect: rect, cornerWidth: radius,
            cornerHeight: radius, transform: nil
        ))
        ctx.clip()
        ctx.translateBy(x: rect.midX, y: rect.midY)
        ctx.scaleBy(x: 1, y: -1)
        ctx.translateBy(x: -rect.midX, y: -rect.midY)
        // 精确 1:1 像素时用 .none 保持像素锐利；缩放/长图适配时切 .high 杜绝锯齿模糊
        let backing = window?.backingScaleFactor ?? 2
        let exact1to1 = abs(rect.width * backing - CGFloat(controller.image.width)) < 1.5
            && abs(rect.height * backing - CGFloat(controller.image.height)) < 1.5
        ctx.interpolationQuality = exact1to1 ? .none : .high
        ctx.draw(controller.image, in: rect)
        ctx.restoreGState()

        // 2. Apple 双重发丝边界（外圈 0.5pt 暗影线 + 内圈 0.5pt 柔和亮边，亮/暗桌面及磨砂托盘上都通透利落）
        let outerRect = rect.insetBy(dx: 0.25, dy: 0.25)
        let outerPath = CGPath(roundedRect: outerRect, cornerWidth: radius, cornerHeight: radius, transform: nil)
        ctx.setStrokeColor(NSColor.black.withAlphaComponent(controller.inGroup ? 0.14 : 0.16).cgColor)
        ctx.setLineWidth(0.5)
        ctx.addPath(outerPath)
        ctx.strokePath()

        let innerRect = rect.insetBy(dx: 0.75, dy: 0.75)
        let innerPath = CGPath(roundedRect: innerRect, cornerWidth: max(1, radius - 0.5), cornerHeight: max(1, radius - 0.5), transform: nil)
        if isLiveTextActive {
            // 划词态：一圈 1pt accent 柔和蓝边替代普通白边（表达「此刻可直接在图上划词复制」）
            let liveRect = rect.insetBy(dx: 0.5, dy: 0.5)
            let livePath = CGPath(roundedRect: liveRect, cornerWidth: max(1, radius - 1), cornerHeight: max(1, radius - 1), transform: nil)
            ctx.setStrokeColor(DesignTokens.accent.withAlphaComponent(0.70).cgColor)
            ctx.setLineWidth(1)
            ctx.addPath(livePath)
            ctx.strokePath()
        } else {
            ctx.setStrokeColor(NSColor.white.withAlphaComponent(controller.inGroup ? 0.34 : 0.42).cgColor)
            ctx.setLineWidth(0.5)
            ctx.addPath(innerPath)
            ctx.strokePath()
        }
    }

    // MARK: - HUD

    /// 右下角显示读数并重置 1s 淡出计时（计时由控制器驱动）
    func showHUD(text: String) {
        hud.text = text
        let textSize = (text as NSString).size(withAttributes: PinHUDView.textAttributes)
        let padding: CGFloat = 8
        let margin: CGFloat = 10
        let width = ceil(textSize.width) + padding * 2
        let height = ceil(textSize.height) + 6
        // 翻转坐标：maxY 一侧是视觉底部
        hud.frame = NSRect(
            x: bounds.width - width - margin,
            y: bounds.height - height - margin,
            width: width,
            height: height
        )
        hud.isHidden = false
        hud.alphaValue = 1
    }
}

/// 百分比读数：深色圆角底 + 白字
@MainActor
final class PinHUDView: NSView {
    var text: String = "" { didSet { needsDisplay = true } }

    static let textAttributes: [NSAttributedString.Key: Any] = [
        .font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .medium),
        .foregroundColor: NSColor.white,
    ]

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        // 深胶囊家族（与尺寸角标/tooltip 同族减实）：rgba(24,24,27,.62) + r5 + 0.5pt 白.14
        // （原 black α.75 / r4 实心黑块）
        let path = CGPath(roundedRect: bounds, cornerWidth: 5, cornerHeight: 5, transform: nil)
        ctx.setFillColor(DesignTokens.capsuleDark.cgColor)
        ctx.addPath(path)
        ctx.fillPath()
        ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.14).cgColor)
        ctx.setLineWidth(0.5)
        ctx.addPath(path)
        ctx.strokePath()

        let textSize = (text as NSString).size(withAttributes: Self.textAttributes)
        let origin = CGPoint(
            x: (bounds.width - textSize.width) / 2,
            y: (bounds.height - textSize.height) / 2
        )
        (text as NSString).draw(at: origin, withAttributes: Self.textAttributes)
    }
}

/// 贴图右上角悬停关闭圆钮（20×20 深半透圆底 + 0.5pt 白发丝边 + 轻按缩放反馈）
@MainActor
private final class PinHoverCloseButton: NSButton {
    private var isHot = false
    private var trackingArea: NSTrackingArea?

    init() {
        super.init(frame: NSRect(x: 0, y: 0, width: 20, height: 20))
        isBordered = false
        bezelStyle = .regularSquare
        title = ""
        imagePosition = .imageOnly
        image = TBIcon.symbolImage(named: "xmark", pointSize: 9.5, weight: .bold, hierarchical: false)
        contentTintColor = NSColor.white.withAlphaComponent(0.92)
        toolTip = "关闭 (Esc)"
        wantsLayer = true
        layer?.cornerRadius = 10
        layer?.borderWidth = 0.5
        layer?.borderColor = NSColor.white.withAlphaComponent(0.20).cgColor
        applyStyle()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var alignmentRectInsets: NSEdgeInsets { NSEdgeInsetsZero }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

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
        TactilePress.animate(view: self, pressed: true, scale: 0.90)
        super.mouseDown(with: event)
        TactilePress.animate(view: self, pressed: false)
    }

    private func applyStyle() {
        layer?.backgroundColor = (isHot
            ? DesignTokens.statusError.withAlphaComponent(0.88)
            : NSColor(srgbRed: 24/255.0, green: 24/255.0, blue: 28/255.0, alpha: 0.72)).cgColor
    }
}

/// 贴图右上角悬停「实况文本划词」圆钮（与关闭钮同规范：20×20 圆底 + 0.5pt 白发丝边 + 轻按缩放）。
///
/// 两态：
/// - 平时：深半透底 + 白图标，随鼠标悬停淡入；
/// - 划词态（isLiveTextOn）：accent 强调蓝实心 + 白图标，常驻可见，随时可点退出。
@MainActor
private final class PinHoverLiveTextButton: NSButton {
    private var isHot = false
    private var trackingArea: NSTrackingArea?

    /// 划词态（由 PinContentView 同步）：蓝底常驻 + tooltip 改为退出语义
    var isLiveTextOn = false { didSet { applyStyle() } }

    init() {
        super.init(frame: NSRect(x: 0, y: 0, width: 20, height: 20))
        isBordered = false
        bezelStyle = .regularSquare
        title = ""
        imagePosition = .imageOnly
        image = TBIcon.symbolImage(named: "text.viewfinder", pointSize: 10, weight: .semibold, hierarchical: false)
        contentTintColor = NSColor.white.withAlphaComponent(0.92)
        toolTip = "实况文本划词 (T)"
        wantsLayer = true
        layer?.cornerRadius = 10
        layer?.borderWidth = 0.5
        layer?.borderColor = NSColor.white.withAlphaComponent(0.20).cgColor
        applyStyle()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var alignmentRectInsets: NSEdgeInsets { NSEdgeInsetsZero }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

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
        TactilePress.animate(view: self, pressed: true, scale: 0.90)
        super.mouseDown(with: event)
        TactilePress.animate(view: self, pressed: false)
    }

    private func applyStyle() {
        if isLiveTextOn {
            layer?.backgroundColor = DesignTokens.accent.cgColor
            layer?.borderColor = NSColor.white.withAlphaComponent(0.30).cgColor
            contentTintColor = DesignTokens.labelOnAccent
            toolTip = "退出实况文本 (T / Esc)"
        } else {
            layer?.backgroundColor = (isHot
                ? DesignTokens.accent.withAlphaComponent(0.88)
                : NSColor(srgbRed: 24/255.0, green: 24/255.0, blue: 28/255.0, alpha: 0.72)).cgColor
            layer?.borderColor = NSColor.white.withAlphaComponent(0.20).cgColor
            contentTintColor = NSColor.white.withAlphaComponent(0.92)
            toolTip = "实况文本划词 (T)"
        }
    }
}

/// 贴图右上角悬停「标注 / 编辑贴图」圆钮（与关闭钮 / 实况文本钮同规范：20×20 圆底
/// + 0.5pt 白发丝边 + 轻按缩放 + 悬停 accent 底 + pointingHand）。
///
/// 语义：把这张贴图丢回完整编辑器（气泡标注/马赛克/文字全都有），完成后原地换图，
/// 之前的标注还能接着改——所以图标用 `pencil`（写上去）而不是 `square.and.pencil`（新建）。
@MainActor
private final class PinHoverEditButton: NSButton {
    private var isHot = false
    private var trackingArea: NSTrackingArea?

    init() {
        super.init(frame: NSRect(x: 0, y: 0, width: 20, height: 20))
        isBordered = false
        bezelStyle = .regularSquare
        title = ""
        imagePosition = .imageOnly
        image = TBIcon.symbolImage(named: "pencil", pointSize: 10, weight: .semibold, hierarchical: false)
        contentTintColor = NSColor.white.withAlphaComponent(0.92)
        toolTip = "标注 / 编辑贴图 (E)"
        wantsLayer = true
        layer?.cornerRadius = 10
        layer?.borderWidth = 0.5
        layer?.borderColor = NSColor.white.withAlphaComponent(0.20).cgColor
        applyStyle()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var alignmentRectInsets: NSEdgeInsets { NSEdgeInsetsZero }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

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
        TactilePress.animate(view: self, pressed: true, scale: 0.90)
        super.mouseDown(with: event)
        TactilePress.animate(view: self, pressed: false)
    }

    private func applyStyle() {
        layer?.backgroundColor = (isHot
            ? DesignTokens.accent.withAlphaComponent(0.88)
            : NSColor(srgbRed: 24/255.0, green: 24/255.0, blue: 28/255.0, alpha: 0.72)).cgColor
        layer?.borderColor = NSColor.white.withAlphaComponent(isHot ? 0.30 : 0.20).cgColor
    }
}

/// 贴图**左上角**悬停「拖出图片文件」胶囊句柄（左手柄 · 右上按钮的动静分区）。
///
/// 用户病例 2026-11-28：「贴图 pin 的拖拽有点怪……看起来像是点击的」——
/// 原来那颗 20×20 圆钮与关闭/实况文本钮同形状同尺寸排成一排，没人读得出「要拖」。
/// 现在升级成一眼就是句柄的胶囊标签：
/// - 位置：贴图左上角（`x: 8, y: 8`），与右上角的点按按钮组彻底分开（左上拖出 · 右上点按）；
/// - 形态：52×20 深半透磨砂胶囊 + 0.5pt 白发丝边 + 抓手图标 + `拖出` 10pt 白字；
/// - 光标：悬停 `.openHand`、按下 `.closedHand`（拖拽语义的双态爪，与点击类 pointingHand 区分）；
/// - 教学：只点不拖 ⇒ 弹 HUD「按住往外拖即可发图」（绝不做点完毫无反应的假按钮）。
///
/// 交互：按住并拖出 ≥4pt 发起系统原生文件拖拽（`public.file-url`，落到 Finder/飞书/Slack/
/// 微信/Chrome/Figma 都是「一个 png 文件」）；本视图自己接管全部鼠标事件，
/// 从不转发给 window 拖动（所以点它永远不会误移贴图）。
@MainActor
private final class PinDragHandleView: NSView {
    /// 起拖最小位移：4pt（比贴图本体移动的 5pt 更灵敏 —— 句柄本身就是明确意图）
    private static let dragThreshold: CGFloat = 4
    /// 胶囊静态尺寸：高度 20 = cornerRadius 10 的全圆端；宽度容得下图标 + 「拖出」
    static let capsuleSize = NSSize(width: 52, height: 20)

    /// 贴图内容视图（拖出时要拿到它的 controller 与它自己的坐标系起拖）
    weak var contentView: PinContentView?

    private let iconView = NSImageView()
    private let titleLabel = NSTextField(labelWithString: "拖出")

    /// 按下点（nil = 没有进行中的按压 / 已起拖）
    private var pressOrigin: CGPoint?
    private var isHot = false
    /// 按下态（决定 closedHand 光标与底色加深）
    private var isPressed = false
    private var trackingArea: NSTrackingArea?

    init() {
        super.init(frame: NSRect(origin: .zero, size: Self.capsuleSize))
        wantsLayer = true
        layer?.cornerRadius = Self.capsuleSize.height / 2
        layer?.borderWidth = 0.5
        toolTip = "按住拖出图片文件（也可 ⌃+拖动贴图本体）"

        iconView.image = TBIcon.symbolImage(
            named: "line.3.horizontal",
            pointSize: 9.5,
            weight: .semibold,
            hierarchical: false
        )
        iconView.contentTintColor = NSColor.white.withAlphaComponent(0.92)
        iconView.imageScaling = .scaleProportionallyDown
        addSubview(iconView)

        titleLabel.font = NSFont.systemFont(ofSize: 10, weight: .medium)
        titleLabel.textColor = NSColor.white.withAlphaComponent(0.92)
        titleLabel.alignment = .center
        addSubview(titleLabel)

        applyStyle()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// 与父视图同向（Y-down）：子视图排布按「从顶部往下」的直觉写
    override var isFlipped: Bool { true }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    /// 胶囊整体当一颗句柄用：图标 / `拖出` 文字子视图绝不能抢走按压事件
    /// （文字控件会吃掉 mouseDown ⇒ 拖拽与点击教学就都变成「点不动」）
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !isHidden, alphaValue > 0.01 else { return nil }
        let local = superview.map { convert(point, from: $0) } ?? point
        return bounds.contains(local) ? self : nil
    }

    override func layout() {
        super.layout()
        let iconSide: CGFloat = 11
        let textSize = titleLabel.intrinsicContentSize
        let contentWidth = iconSide + 4 + textSize.width
        let originX = max(6, ((bounds.width - contentWidth) / 2).rounded())
        iconView.frame = NSRect(
            x: originX,
            y: ((bounds.height - iconSide) / 2).rounded(),
            width: iconSide,
            height: iconSide
        )
        titleLabel.frame = NSRect(
            x: originX + iconSide + 4,
            y: ((bounds.height - textSize.height) / 2).rounded(),
            width: textSize.width,
            height: textSize.height
        )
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
        // 拖拽语义用开手爪/握拳爪，与「点击类」按钮（pointingHand）明确区分
        addCursorRect(bounds, cursor: isPressed ? .closedHand : .openHand)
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
        pressOrigin = convert(event.locationInWindow, from: nil)
        isPressed = true
        window?.invalidateCursorRects(for: self)
        NSCursor.closedHand.set()
        applyStyle()
        TactilePress.animate(view: self, pressed: true, scale: 0.94)
    }

    override func mouseDragged(with event: NSEvent) {
        guard let origin = pressOrigin else { return }
        let current = convert(event.locationInWindow, from: nil)
        guard hypot(current.x - origin.x, current.y - origin.y) >= Self.dragThreshold else { return }
        // 只起拖一次：会话接管后系统不会再给我们 mouseDragged / mouseUp
        pressOrigin = nil
        endPressFeedback()
        contentView?.controller?.beginImageFileDrag(from: self, event: event)
    }

    override func mouseUp(with event: NSEvent) {
        let wasClickOnly = pressOrigin != nil
        pressOrigin = nil
        endPressFeedback()
        super.mouseUp(with: event)
        // 防呆教学：只点不拖不算失败——0.1 秒就把「按住往外拖」教会，
        // 免得用户以为按钮点不动（旧版最常见的困惑）
        guard wasClickOnly else { return }
        contentView?.controller?.showHUD("按住往外拖即可发图")
    }

    private func endPressFeedback() {
        isPressed = false
        window?.invalidateCursorRects(for: self)
        TactilePress.animate(view: self, pressed: false)
        applyStyle()
    }

    /// 深半透磨砂底 + 白发丝边；悬停柔和蓝、按下再深一阶（与右上角按钮同色系，
    /// 但形态是胶囊标签而不是圆图标 —— 一眼读作「句柄」）
    private func applyStyle() {
        let background: NSColor
        if isPressed {
            background = DesignTokens.accentPress.withAlphaComponent(0.92)
        } else if isHot {
            background = DesignTokens.accent.withAlphaComponent(0.82)
        } else {
            background = DesignTokens.capsuleDark
        }
        layer?.backgroundColor = background.cgColor
        layer?.borderColor = NSColor.white.withAlphaComponent(isHot || isPressed ? 0.30 : 0.20).cgColor
    }
}
