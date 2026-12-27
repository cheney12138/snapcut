import AppKit
import CoreGraphics
import QuartzCore

/// 录屏进行中区域外框视图（纯静态双描边 CALayer，零离屏阴影、零每帧重绘与连续动画）：
/// - 边框画在采集矩形外扩 1.5pt 处，既清晰标识录制边界，又不遮挡内部操作内容；
/// - 底层 3pt 半透明深色描边 + 上层 2pt 彩色描边，在浅色/深色壁纸下均保持锐利可见；
/// - 配合 `SCStream` 进程级排除，本视图永远不会进入录制画面；
/// - 录制态显示红色，暂停态切换为琥珀色，画板标注态切换为强调蓝。
@MainActor
final class RecordingRegionBorderView: NSView {
    /// 与宿主 OverlayView 同向（Y 向下），确保录屏红框严格落在选区位置而不上下翻转
    override var isFlipped: Bool { true }

    private let backingLayer = CAShapeLayer()
    private let borderLayer = CAShapeLayer()
    private var regionRectLocal: CGRect = .zero

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.masksToBounds = false

        backingLayer.fillColor = nil
        backingLayer.lineWidth = 3.0
        backingLayer.strokeColor = NSColor.black.withAlphaComponent(0.24).cgColor
        backingLayer.shadowOpacity = 0
        backingLayer.shadowRadius = 0
        layer?.addSublayer(backingLayer)

        borderLayer.fillColor = nil
        borderLayer.lineWidth = 2.0
        borderLayer.strokeColor = DesignTokens.statusError.withAlphaComponent(0.92).cgColor
        borderLayer.shadowOpacity = 0
        borderLayer.shadowRadius = 0
        layer?.addSublayer(borderLayer)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func update(rect: CGRect) {
        regionRectLocal = rect
        let outer = rect.insetBy(dx: -1.5, dy: -1.5)
        let path = CGPath(roundedRect: outer, cornerWidth: 4, cornerHeight: 4, transform: nil)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        backingLayer.path = path
        borderLayer.path = path
        CATransaction.commit()
    }

    enum BorderMode {
        case recording   // 静态红框
        case paused      // 静态琥珀框
        case annotating  // 画板标注蓝框（DesignTokens.accent，清楚告知用户此刻处于画板态）
    }

    func setBorderMode(_ mode: BorderMode) {
        borderLayer.removeAnimation(forKey: "rec.pulse")
        let color: NSColor

        switch mode {
        case .recording:
            color = DesignTokens.statusError
        case .paused:
            color = DesignTokens.statusWarn
        case .annotating:
            color = DesignTokens.accent
        }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        borderLayer.strokeColor = color.withAlphaComponent(0.92).cgColor
        borderLayer.opacity = 1.0
        CATransaction.commit()
    }

    func setRecordingActive(_ paused: Bool) {
        setBorderMode(paused ? .paused : .recording)
    }
}

private final class RecordingBorderStripPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
}

/// 录制边框四边外置纯色细条控制器：
/// 以 4 块不透明、无阴影、零 trackingArea、穿透的 `NSPanel` 贴在选区**外侧**，
/// 实现录制区域内部 **0 像素窗口覆盖**，避免 `.screenSaver` 全屏透明层拖慢 WindowServer 合成。
@MainActor
final class RecordingBorderStripController {
    private static let thickness: CGFloat = 2.5
    private static let gap: CGFloat = 1.0

    private var panels: [RecordingBorderStripPanel] = []
    private var stripViews: [NSView] = []
    private var currentMode: RecordingRegionBorderView.BorderMode = .recording

    func show(
        regions: [(rect: CGRect, screenFrame: CGRect)],
        mode: RecordingRegionBorderView.BorderMode = .recording
    ) {
        stop()
        currentMode = mode
        let color = Self.color(for: mode)

        for (rect, screenFrame) in regions {
            let frames = Self.stripFrames(for: rect, in: screenFrame)
            for stripFrame in frames {
                let panel = RecordingBorderStripPanel(
                    contentRect: stripFrame,
                    styleMask: [.borderless, .nonactivatingPanel],
                    backing: .buffered,
                    defer: false
                )
                panel.isOpaque = true
                panel.backgroundColor = color
                panel.hasShadow = false
                panel.ignoresMouseEvents = true
                panel.acceptsMouseMovedEvents = false
                panel.sharingType = .none
                panel.isReleasedWhenClosed = false
                panel.animationBehavior = .none
                panel.level = NSWindow.Level(rawValue: NSWindow.Level.popUpMenu.rawValue + 1)
                panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]

                let view = NSView(frame: CGRect(origin: .zero, size: stripFrame.size))
                view.wantsLayer = true
                view.layer?.isOpaque = true
                view.layer?.backgroundColor = color.cgColor
                panel.contentView = view
                panel.orderFrontRegardless()

                panels.append(panel)
                stripViews.append(view)
            }
        }
    }

    func setMode(_ mode: RecordingRegionBorderView.BorderMode) {
        guard currentMode != mode || panels.isEmpty else { return }
        currentMode = mode
        let color = Self.color(for: mode)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for view in stripViews {
            view.layer?.backgroundColor = color.cgColor
        }
        CATransaction.commit()
        for panel in panels {
            panel.backgroundColor = color
        }
    }

    func stop() {
        for panel in panels {
            panel.orderOut(nil)
            panel.close()
        }
        panels.removeAll()
        stripViews.removeAll()
    }

    private static func color(for mode: RecordingRegionBorderView.BorderMode) -> NSColor {
        switch mode {
        case .recording: return DesignTokens.statusError
        case .paused: return DesignTokens.statusWarn
        case .annotating: return DesignTokens.accent
        }
    }

    private static func stripFrames(for rect: CGRect, in screenFrame: CGRect) -> [CGRect] {
        let t = thickness
        let g = gap

        // Strictly exterior strips bounded by screenFrame — never push a strip inside `rect`.
        let leftMaxX = rect.minX - g
        let leftW = min(t, leftMaxX - screenFrame.minX)
        let emitLeft = leftW >= 1.0

        let rightMinX = rect.maxX + g
        let rightW = min(t, screenFrame.maxX - rightMinX)
        let emitRight = rightW >= 1.0

        let topMinY = rect.maxY + g
        let topH = min(t, screenFrame.maxY - topMinY)
        let emitTop = topH >= 1.0

        let bottomMaxY = rect.minY - g
        let bottomH = min(t, bottomMaxY - screenFrame.minY)
        let emitBottom = bottomH >= 1.0

        let hMinX = max(screenFrame.minX, rect.minX - g - (emitLeft ? leftW : 0))
        let hMaxX = min(screenFrame.maxX, rect.maxX + g + (emitRight ? rightW : 0))
        let hW = hMaxX - hMinX

        let vMinY = max(screenFrame.minY, rect.minY - g)
        let vMaxY = min(screenFrame.maxY, rect.maxY + g)
        let vH = vMaxY - vMinY

        var result: [CGRect] = []
        if emitTop, hW > 0 {
            result.append(CGRect(x: hMinX, y: topMinY, width: hW, height: topH))
        }
        if emitBottom, hW > 0 {
            result.append(CGRect(x: hMinX, y: bottomMaxY - bottomH, width: hW, height: bottomH))
        }
        if emitLeft, vH > 0 {
            result.append(CGRect(x: leftMaxX - leftW, y: vMinY, width: leftW, height: vH))
        }
        if emitRight, vH > 0 {
            result.append(CGRect(x: rightMinX, y: vMinY, width: rightW, height: vH))
        }
        return result
    }
}
