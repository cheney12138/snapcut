import AppKit
import Carbon.HIToolbox
import CoreGraphics

/// 录屏实时画板叠加层控制器（M9）：
///
/// ## ScreenCaptureKit 白名单所见即所得架构
/// - 录制启动前即 `start()` 创建并 `orderFrontRegardless()`（初始完全透明且 `ignoresMouseEvents = true`），
///   并将 `CGWindowID` 加入 `ScreenRecordingRequest.includedOverlayWindowIDs`；
/// - 无论用户何时按下 `⌥D` 或点击控制条上的画板键，画板窗口自第 0 帧起已在 SCK 白名单内，
///   MP4 与 GIF 60fps 均所见即所得收录；
/// - 平时非画板态时鼠标 100% 穿透不抢焦点；激光笔悬停仅在有拖尾时启动 60Hz 刷新，其余时间 0 CPU 占用。
@MainActor
final class RecordingDrawOverlayController {
    private let regionGlobal: CGRect
    private(set) var state = LiveAnnotationBoardState()

    var onStateChanged: ((LiveAnnotationBoardState) -> Void)?
    var onExitDrawingModeRequested: (() -> Void)?

    private var window: RecordingDrawOverlayWindow?
    private var canvasView: RecordingDrawCanvasView?
    private var localKeyMonitor: Any?
    private var laserFadeTimer: Timer?
    private var isPaused = false
    private var isStopped = false

    init(regionGlobal: CGRect) {
        self.regionGlobal = regionGlobal
    }

    private var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

    // MARK: - 生命周期

    /// 录制启动前预创建透明穿透窗并上屏，返回可加入 SCK 白名单的 `CGWindowID`（幂等）
    @discardableResult
    func start() -> CGWindowID? {
        if isStopped { return nil }
        if let existing = window, existing.windowNumber > 0, let wid = CGWindowID(exactly: existing.windowNumber) {
            return wid
        }

        let win = RecordingDrawOverlayWindow(
            contentRect: regionGlobal,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        win.isOpaque = false
        win.backgroundColor = .clear
        win.hasShadow = false
        win.sharingType = .readOnly
        win.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        win.level = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue + 1)
        win.ignoresMouseEvents = true
        win.acceptsMouseMovedEvents = false
        win.drawingActive = false
        win.isReleasedWhenClosed = false
        win.animationBehavior = .none

        let canvas = RecordingDrawCanvasView(frame: CGRect(origin: .zero, size: regionGlobal.size))
        canvas.autoresizingMask = [.width, .height]
        canvas.onHoverMoved = { [weak self] point in
            self?.handleHoverMoved(to: point)
        }
        canvas.onHoverExited = { [weak self] in
            self?.handleHoverExited()
        }
        canvas.onBeginStroke = { [weak self] point in
            self?.handleBeginStroke(at: point)
        }
        canvas.onMoveStroke = { [weak self] point in
            self?.handleMoveStroke(to: point)
        }
        canvas.onEndStroke = { [weak self] point, isInside in
            self?.handleEndStroke(at: point, isInside: isInside)
        }
        win.contentView = canvas
        // 先上屏再读 windowNumber，确保 SCShareableContent 可列举到该窗口
        win.orderFrontRegardless()

        window = win
        canvasView = canvas

        let windowID = win.windowNumber > 0 ? CGWindowID(exactly: win.windowNumber) : nil
        Log.event(.recording, "recording.drawOverlay.start", [
            "windowID": "\(windowID ?? 0)",
            "regionW": String(format: "%.0f", regionGlobal.width),
            "regionH": String(format: "%.0f", regionGlobal.height),
        ])
        return windowID
    }

    /// 切换画板标注交互态
    func setDrawingActive(_ active: Bool) {
        guard !isStopped else { return }
        if active, isPaused { return }

        let wasActive = state.isDrawingMode
        if !active {
            if state.activeStrokeID != nil {
                state.endStroke(now: now)
            }
            state.clearLaser()
        }

        state.isDrawingMode = active
        window?.drawingActive = active
        window?.ignoresMouseEvents = !active
        window?.acceptsMouseMovedEvents = active
        canvasView?.isDrawingMode = active

        if active {
            installLocalKeyMonitor()
            NSApp.activate(ignoringOtherApps: true)
            window?.makeKey()
            if let canvasView {
                window?.makeFirstResponder(canvasView)
                window?.invalidateCursorRects(for: canvasView)
                if state.selectedTool == .laser, let win = window {
                    let pt = canvasView.convert(win.mouseLocationOutsideOfEventStream, from: nil)
                    if canvasView.bounds.contains(pt) {
                        state.updateLaserPointer(pt, now: now)
                    }
                }
            }
            NSCursor.crosshair.set()
        } else {
            removeLocalKeyMonitor()
            if let window, window.isKeyWindow {
                window.resignKey()
            }
            if let canvasView {
                window?.invalidateCursorRects(for: canvasView)
            }
            NSCursor.arrow.set()
        }

        syncCanvas()
        updateLaserTimerIfNeeded()

        if wasActive != active {
            Log.event(.recording, "recording.drawOverlay.mode", ["active": active ? "1" : "0"])
            onStateChanged?(state)
        }
    }

    func setTool(_ tool: LiveAnnotationTool) {
        guard !isStopped, state.selectedTool != tool else { return }
        if state.activeStrokeID != nil {
            state.endStroke(now: now)
        }
        state.selectedTool = tool
        if tool != .laser {
            state.clearLaser()
        } else if state.isDrawingMode, let win = window, let canvasView {
            let pt = canvasView.convert(win.mouseLocationOutsideOfEventStream, from: nil)
            if canvasView.bounds.contains(pt) {
                state.updateLaserPointer(pt, now: now)
            }
        }
        syncCanvas()
        updateLaserTimerIfNeeded()
        onStateChanged?(state)
    }

    func setColor(_ color: LiveAnnotationColor) {
        guard !isStopped, state.selectedColor != color else { return }
        state.selectedColor = color
        syncCanvas()
        onStateChanged?(state)
    }

    func undo() {
        guard !isStopped else { return }
        guard state.undo() else { return }
        syncCanvas()
        updateLaserTimerIfNeeded()
        onStateChanged?(state)
    }

    func clear() {
        guard !isStopped else { return }
        guard state.hasStrokes || state.activeStrokeID != nil else { return }
        state.clear()
        syncCanvas()
        updateLaserTimerIfNeeded()
        onStateChanged?(state)
    }

    /// 暂停时自动退出画板态防止误画，已有常驻笔迹继续保留可见
    func setPaused(_ paused: Bool) {
        guard !isStopped, isPaused != paused else { return }
        isPaused = paused
        if paused, state.isDrawingMode {
            setDrawingActive(false)
        }
    }

    func stop() {
        guard !isStopped else { return }
        isStopped = true

        stopLaserTimer()
        removeLocalKeyMonitor()
        state.isDrawingMode = false
        state.clear()
        state.clearLaser()

        if let canvasView {
            window?.invalidateCursorRects(for: canvasView)
        }
        NSCursor.arrow.set()

        if let window {
            window.drawingActive = false
            window.ignoresMouseEvents = true
            window.acceptsMouseMovedEvents = false
            window.orderOut(nil)
            window.close()
        }
        window = nil
        canvasView = nil
        onStateChanged = nil
        onExitDrawingModeRequested = nil
        Log.event(.recording, "recording.drawOverlay.stop")
    }

    // MARK: - 激光笔演示与留痕笔迹输入处理

    private func handleHoverMoved(to point: CGPoint) {
        guard !isStopped, !isPaused, state.isDrawingMode, state.selectedTool == .laser else { return }
        state.updateLaserPointer(point, now: now)
        syncCanvas()
        updateLaserTimerIfNeeded()
    }

    private func handleHoverExited() {
        guard !isStopped, state.selectedTool == .laser, !state.isLaserPressed else { return }
        state.updateLaserPointer(nil, now: now)
        syncCanvas()
        updateLaserTimerIfNeeded()
    }

    private func handleBeginStroke(at point: CGPoint) {
        guard !isStopped, !isPaused, state.isDrawingMode else { return }
        let stamp = now
        if state.selectedTool == .laser {
            state.beginLaser(at: point, now: stamp)
            syncCanvas()
            updateLaserTimerIfNeeded()
            return
        }
        state.beginStroke(at: point, now: stamp, lineWidth: 3.6)
        syncCanvas()
        onStateChanged?(state)
    }

    private func handleMoveStroke(to point: CGPoint) {
        guard !isStopped, !isPaused, state.isDrawingMode else { return }
        let stamp = now
        if state.selectedTool == .laser {
            state.moveLaser(to: point, now: stamp)
            syncCanvas()
            updateLaserTimerIfNeeded()
            return
        }
        state.appendPoint(point)
        syncCanvas()
    }

    private func handleEndStroke(at point: CGPoint, isInside: Bool) {
        guard !isStopped else { return }
        let stamp = now
        if state.selectedTool == .laser {
            guard state.isLaserPressed else { return }
            state.moveLaser(to: point, now: stamp, minDistance: 0)
            state.endLaser(now: stamp)
            if !isInside || !state.isDrawingMode {
                state.updateLaserPointer(nil, now: stamp)
            }
            syncCanvas()
            updateLaserTimerIfNeeded()
            return
        }
        guard state.activeStrokeID != nil else { return }
        state.appendPoint(point, minDistance: 0)
        state.endStroke(now: stamp)
        syncCanvas()
        onStateChanged?(state)
    }

    private func syncCanvas() {
        canvasView?.strokes = state.strokes
        canvasView?.laserPointer = (state.isDrawingMode && state.selectedTool == .laser) ? state.laserPointer : nil
        canvasView?.laserTrail = (state.selectedTool == .laser) ? state.laserTrail : []
        canvasView?.isLaserPressed = state.isLaserPressed
        canvasView?.laserColor = state.selectedColor
        canvasView?.needsDisplay = true
    }

    // MARK: - 60Hz 激光笔彗星尾刷新定时器（仅拖尾非空时运行，静止悬停或非激光笔 0 CPU）

    private func updateLaserTimerIfNeeded() {
        if !state.laserTrail.isEmpty {
            startLaserTimerIfNeeded()
        } else {
            stopLaserTimer()
        }
    }

    private func startLaserTimerIfNeeded() {
        guard laserFadeTimer == nil, !isStopped else { return }
        let timer = Timer.scheduledTimer(withTimeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.tickLaserFade()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        laserFadeTimer = timer
    }

    private func stopLaserTimer() {
        laserFadeTimer?.invalidate()
        laserFadeTimer = nil
    }

    private func tickLaserFade() {
        guard !isStopped else {
            stopLaserTimer()
            return
        }
        _ = state.pruneLaserTrail(now: now)
        syncCanvas()
        updateLaserTimerIfNeeded()
    }

    // MARK: - 画板态局部键盘快捷键

    private func installLocalKeyMonitor() {
        guard localKeyMonitor == nil else { return }
        localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            let keyCode = event.keyCode
            let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])
            let chars = event.charactersIgnoringModifiers?.lowercased()
            let consumed = MainActor.assumeIsolated {
                guard let self, self.state.isDrawingMode else { return false }
                return self.handleDrawingKeyDown(keyCode: keyCode, modifiers: flags, characters: chars)
            }
            return consumed ? nil : event
        }
    }

    private func removeLocalKeyMonitor() {
        if let localKeyMonitor {
            NSEvent.removeMonitor(localKeyMonitor)
            self.localKeyMonitor = nil
        }
    }

    /// 处理画板态快捷键：`1/2/3/4` 切工具、`⌘Z` 撤销、`⌥X` 清屏、`Esc` 退出画板态
    private func handleDrawingKeyDown(
        keyCode: UInt16,
        modifiers: NSEvent.ModifierFlags,
        characters: String?
    ) -> Bool {
        let primaryMods = modifiers.intersection([.command, .option, .control])

        if primaryMods.isEmpty {
            if keyCode == UInt16(kVK_Escape) {
                onExitDrawingModeRequested?()
                return true
            }
            if keyCode == UInt16(kVK_ANSI_1) || characters == "1" {
                setTool(.laser)
                return true
            }
            if keyCode == UInt16(kVK_ANSI_2) || characters == "2" {
                setTool(.pen)
                return true
            }
            if keyCode == UInt16(kVK_ANSI_3) || characters == "3" {
                setTool(.arrow)
                return true
            }
            if keyCode == UInt16(kVK_ANSI_4) || characters == "4" {
                setTool(.rect)
                return true
            }
        }

        if primaryMods == .command && !modifiers.contains(.shift),
           (keyCode == UInt16(kVK_ANSI_Z) || characters == "z") {
            undo()
            return true
        }

        if primaryMods == .option,
           (keyCode == UInt16(kVK_ANSI_X) || characters == "x") {
            clear()
            return true
        }

        return false
    }
}

// MARK: - 叠加面板与画布视图

private final class RecordingDrawOverlayWindow: NSPanel {
    var drawingActive = false
    override var canBecomeKey: Bool { drawingActive }
    override var canBecomeMain: Bool { false }
}

@MainActor
private final class RecordingDrawCanvasView: NSView {
    override var isFlipped: Bool { true }
    override var isOpaque: Bool { false }
    override var acceptsFirstResponder: Bool { true }

    var isDrawingMode = false {
        didSet {
            if oldValue != isDrawingMode {
                updateTrackingAreas()
            }
        }
    }
    var strokes: [LiveAnnotationStroke] = []
    var laserPointer: CGPoint?
    var laserTrail: [LiveLaserPoint] = []
    var isLaserPressed = false
    var laserColor: LiveAnnotationColor = .red

    private var trackingArea: NSTrackingArea?

    var onHoverMoved: ((CGPoint) -> Void)?
    var onHoverExited: (() -> Void)?
    var onBeginStroke: ((CGPoint) -> Void)?
    var onMoveStroke: ((CGPoint) -> Void)?
    var onEndStroke: ((CGPoint, Bool) -> Void)?

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard isDrawingMode else { return nil }
        return super.hitTest(point)
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        addCursorRect(bounds, cursor: isDrawingMode ? .crosshair : .arrow)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea {
            removeTrackingArea(trackingArea)
            self.trackingArea = nil
        }
        guard isDrawingMode else { return }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseMoved(with event: NSEvent) {
        guard isDrawingMode else { return }
        let pt = convert(event.locationInWindow, from: nil)
        if bounds.contains(pt) {
            onHoverMoved?(pt)
        } else {
            onHoverExited?()
        }
    }

    override func mouseEntered(with event: NSEvent) {
        guard isDrawingMode else { return }
        onHoverMoved?(clampedLocalPoint(from: event))
    }

    override func mouseExited(with event: NSEvent) {
        guard isDrawingMode else { return }
        onHoverExited?()
    }

    override func mouseDown(with event: NSEvent) {
        guard isDrawingMode else { return }
        onBeginStroke?(clampedLocalPoint(from: event))
    }

    override func mouseDragged(with event: NSEvent) {
        guard isDrawingMode else { return }
        onMoveStroke?(clampedLocalPoint(from: event))
    }

    override func mouseUp(with event: NSEvent) {
        guard isDrawingMode else { return }
        let raw = convert(event.locationInWindow, from: nil)
        let isInside = bounds.contains(raw)
        onEndStroke?(clampedLocalPoint(from: event), isInside)
    }

    private func clampedLocalPoint(from event: NSEvent) -> CGPoint {
        let pt = convert(event.locationInWindow, from: nil)
        return CGPoint(
            x: min(max(pt.x, 0), bounds.width),
            y: min(max(pt.y, 0), bounds.height)
        )
    }

    // MARK: - CoreGraphics 绘制

    override func draw(_ dirtyRect: NSRect) {
        let hasLaser = laserPointer != nil || !laserTrail.isEmpty
        guard (!strokes.isEmpty || hasLaser), let ctx = NSGraphicsContext.current?.cgContext else { return }

        for stroke in strokes {
            drawStroke(stroke, in: ctx)
        }

        if hasLaser {
            let now = ProcessInfo.processInfo.systemUptime
            drawLaserTrail(now: now, in: ctx)
            if let pointer = laserPointer {
                drawLaserPointer(at: pointer, in: ctx)
            }
        }
    }

    private func drawStroke(_ stroke: LiveAnnotationStroke, in ctx: CGContext) {
        let rgb = stroke.color.rgb
        let baseColor = CGColor(srgbRed: rgb.r, green: rgb.g, blue: rgb.b, alpha: 1.0)

        switch stroke.tool {
        case .laser:
            break
        case .pen:
            drawPenStroke(stroke, color: baseColor, alpha: 1.0, in: ctx)
        case .arrow:
            drawArrowStroke(stroke, color: baseColor, alpha: 1.0, in: ctx)
        case .rect:
            drawRectStroke(stroke, color: baseColor, alpha: 1.0, in: ctx)
        }
    }

    /// Keynote 级实时激光彗星尾迹：从尾到头渐粗渐亮，边画边消散、松手极速归零
    private func drawLaserTrail(now: TimeInterval, in ctx: CGContext) {
        guard laserTrail.count >= 2 else { return }
        let rgb = laserColor.rgb
        let duration = isLaserPressed
            ? LiveAnnotationBoardState.laserTrailDuration
            : LiveAnnotationBoardState.laserReleaseFadeDuration
        guard duration > 0 else { return }

        ctx.saveGState()
        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)

        for i in 0..<(laserTrail.count - 1) {
            let p0 = laserTrail[i]
            let p1 = laserTrail[i + 1]
            let midTimestamp = (p0.timestamp + p1.timestamp) * 0.5
            let age = max(0.0, now - midTimestamp)
            let life = max(0.0, min(1.0, 1.0 - age / duration))
            guard life > 0.01 else { continue }

            let ease = CGFloat(pow(life, 1.35))

            // 1. 外圈柔和光晕
            ctx.setLineWidth(2.0 + 8.0 * ease)
            ctx.setStrokeColor(CGColor(srgbRed: rgb.r, green: rgb.g, blue: rgb.b, alpha: 0.24 * ease))
            ctx.move(to: p0.point)
            ctx.addLine(to: p1.point)
            ctx.strokePath()

            // 2. 中层饱和光束
            ctx.setLineWidth(1.0 + 4.2 * ease)
            ctx.setStrokeColor(CGColor(srgbRed: rgb.r, green: rgb.g, blue: rgb.b, alpha: 0.62 * ease))
            ctx.move(to: p0.point)
            ctx.addLine(to: p1.point)
            ctx.strokePath()

            // 3. 高光亮白芯线
            ctx.setLineWidth(0.5 + 1.9 * ease)
            ctx.setStrokeColor(CGColor(
                srgbRed: min(1.0, rgb.r * 0.35 + 0.65),
                green: min(1.0, rgb.g * 0.35 + 0.65),
                blue: min(1.0, rgb.b * 0.35 + 0.65),
                alpha: 0.94 * ease
            ))
            ctx.move(to: p0.point)
            ctx.addLine(to: p1.point)
            ctx.strokePath()
        }

        ctx.restoreGState()
    }

    /// 激光实时悬停/按压光点（外圈彩色光晕 + 高亮白芯）
    private func drawLaserPointer(at point: CGPoint, in ctx: CGContext) {
        let rgb = laserColor.rgb
        let baseR: CGFloat = isLaserPressed ? 6.2 : 5.0

        ctx.saveGState()
        ctx.setShadow(
            offset: .zero,
            blur: baseR * 1.6,
            color: CGColor(srgbRed: rgb.r, green: rgb.g, blue: rgb.b, alpha: isLaserPressed ? 0.62 : 0.48)
        )

        let outerR = baseR * 2.1
        ctx.setFillColor(CGColor(srgbRed: rgb.r, green: rgb.g, blue: rgb.b, alpha: isLaserPressed ? 0.28 : 0.22))
        ctx.fillEllipse(in: CGRect(x: point.x - outerR, y: point.y - outerR, width: outerR * 2, height: outerR * 2))

        ctx.setShadow(offset: .zero, blur: 0, color: nil)
        let midR = baseR * 1.32
        ctx.setFillColor(CGColor(srgbRed: rgb.r, green: rgb.g, blue: rgb.b, alpha: isLaserPressed ? 0.60 : 0.50))
        ctx.fillEllipse(in: CGRect(x: point.x - midR, y: point.y - midR, width: midR * 2, height: midR * 2))

        let bodyR = baseR * 0.88
        ctx.setFillColor(CGColor(srgbRed: rgb.r, green: rgb.g, blue: rgb.b, alpha: 0.94))
        ctx.fillEllipse(in: CGRect(x: point.x - bodyR, y: point.y - bodyR, width: bodyR * 2, height: bodyR * 2))

        let coreR = baseR * 0.46
        ctx.setFillColor(CGColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 0.98))
        ctx.fillEllipse(in: CGRect(x: point.x - coreR, y: point.y - coreR, width: coreR * 2, height: coreR * 2))
        ctx.restoreGState()
    }

    private func drawPenStroke(
        _ stroke: LiveAnnotationStroke,
        color: CGColor,
        alpha: CGFloat,
        in ctx: CGContext
    ) {
        guard let first = stroke.points.first else { return }
        ctx.saveGState()
        ctx.setShadow(
            offset: CGSize(width: 0, height: 1),
            blur: 2.5,
            color: CGColor(srgbRed: 0, green: 0, blue: 0, alpha: alpha * 0.28)
        )
        if stroke.points.count == 1 {
            let r = stroke.lineWidth * 0.5
            ctx.setFillColor(color)
            ctx.fillEllipse(in: CGRect(x: first.x - r, y: first.y - r, width: r * 2, height: r * 2))
            ctx.restoreGState()
            return
        }

        let path = Self.smoothedPath(points: stroke.points)
        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)
        ctx.setLineWidth(stroke.lineWidth)
        ctx.setStrokeColor(color)
        ctx.addPath(path)
        ctx.strokePath()
        ctx.restoreGState()
    }

    private func drawArrowStroke(
        _ stroke: LiveAnnotationStroke,
        color: CGColor,
        alpha: CGFloat,
        in ctx: CGContext
    ) {
        guard stroke.points.count >= 2,
              let start = stroke.points.first,
              let end = stroke.points.last else {
            return
        }
        let dx = end.x - start.x
        let dy = end.y - start.y
        let length = hypot(dx, dy)
        guard length >= 1.0 else { return }

        let headLength = min(24.0, max(11.0, length * 0.26))
        let angle = atan2(dy, dx)
        let wingAngle: CGFloat = .pi / 6.2
        let shaftEnd = CGPoint(
            x: end.x - headLength * 0.72 * cos(angle),
            y: end.y - headLength * 0.72 * sin(angle)
        )
        let wing1 = CGPoint(
            x: end.x - headLength * cos(angle - wingAngle),
            y: end.y - headLength * sin(angle - wingAngle)
        )
        let wing2 = CGPoint(
            x: end.x - headLength * cos(angle + wingAngle),
            y: end.y - headLength * sin(angle + wingAngle)
        )

        ctx.saveGState()
        ctx.setShadow(
            offset: CGSize(width: 0, height: 1),
            blur: 2.5,
            color: CGColor(srgbRed: 0, green: 0, blue: 0, alpha: alpha * 0.28)
        )
        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)
        ctx.setLineWidth(stroke.lineWidth)
        ctx.setStrokeColor(color)
        ctx.move(to: start)
        ctx.addLine(to: shaftEnd)
        ctx.strokePath()

        ctx.setFillColor(color)
        ctx.move(to: end)
        ctx.addLine(to: wing1)
        ctx.addLine(to: wing2)
        ctx.closePath()
        ctx.fillPath()
        ctx.restoreGState()
    }

    private func drawRectStroke(
        _ stroke: LiveAnnotationStroke,
        color: CGColor,
        alpha: CGFloat,
        in ctx: CGContext
    ) {
        guard stroke.points.count >= 2,
              let start = stroke.points.first,
              let end = stroke.points.last else {
            return
        }
        let rect = CGRect(
            x: min(start.x, end.x),
            y: min(start.y, end.y),
            width: abs(end.x - start.x),
            height: abs(end.y - start.y)
        )
        guard rect.width >= 1.0 || rect.height >= 1.0 else { return }

        let radius = min(4.0, min(rect.width, rect.height) * 0.5)
        let path = CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)

        ctx.saveGState()
        ctx.setShadow(
            offset: CGSize(width: 0, height: 1),
            blur: 2.5,
            color: CGColor(srgbRed: 0, green: 0, blue: 0, alpha: alpha * 0.28)
        )
        ctx.setLineWidth(stroke.lineWidth)
        ctx.setLineJoin(.round)
        ctx.setStrokeColor(color)
        ctx.addPath(path)
        ctx.strokePath()
        ctx.restoreGState()
    }

    /// 二次贝塞尔中点平滑路径，消除高频采样折线锯齿
    private static func smoothedPath(points: [CGPoint]) -> CGMutablePath {
        let path = CGMutablePath()
        guard let first = points.first else { return path }
        if points.count == 1 {
            path.move(to: first)
            path.addLine(to: first)
            return path
        }
        if points.count == 2 {
            path.move(to: first)
            path.addLine(to: points[1])
            return path
        }
        path.move(to: first)
        for index in 1..<(points.count - 1) {
            let current = points[index]
            let next = points[index + 1]
            let mid = CGPoint(
                x: (current.x + next.x) * 0.5,
                y: (current.y + next.y) * 0.5
            )
            path.addQuadCurve(to: mid, control: current)
        }
        path.addLine(to: points[points.count - 1])
        return path
    }
}
