import CoreGraphics
import Foundation

/// 录屏实时画板工具类型（纯领域模型）
public enum LiveAnnotationTool: String, CaseIterable, Codable, Sendable {
    /// 激光笔（实时演示指示：无留痕、不入撤销栈）
    case laser
    /// 留痕画笔（松手留痕，支持撤销与清屏）
    case pen
    /// 留痕箭头（松手留痕，支持撤销与清屏）
    case arrow
    /// 留痕矩形框（松手留痕，支持撤销与清屏）
    case rect

    public var displayName: String {
        switch self {
        case .laser: return "激光笔"
        case .pen: return "画笔"
        case .arrow: return "箭头"
        case .rect: return "矩形"
        }
    }

    /// 是否为松手留痕工具（支持 `⌘Z` 撤销与清屏）；激光笔为 `false`
    public var isPersistent: Bool {
        switch self {
        case .laser: return false
        case .pen, .arrow, .rect: return true
        }
    }
}

/// 录屏实时画板预设颜色（纯 RGB 三元组，不依赖 AppKit）
public enum LiveAnnotationColor: String, CaseIterable, Codable, Sendable {
    case red
    case blue
    case yellow

    public var rgb: (r: CGFloat, g: CGFloat, b: CGFloat) {
        switch self {
        case .red:
            // #FF3B30
            return (1.0, 59.0 / 255.0, 48.0 / 255.0)
        case .blue:
            // #007AFF
            return (0.0, 122.0 / 255.0, 1.0)
        case .yellow:
            // #FFD60A
            return (1.0, 214.0 / 255.0, 10.0 / 255.0)
        }
    }

    public var displayName: String {
        switch self {
        case .red: return "红色"
        case .blue: return "蓝色"
        case .yellow: return "黄色"
        }
    }
}

/// 激光笔实时彗星拖尾采样点（纯值语义，不持久化、不入撤销栈）
public struct LiveLaserPoint: Equatable, Sendable {
    public let point: CGPoint
    public let timestamp: TimeInterval

    public init(point: CGPoint, timestamp: TimeInterval) {
        self.point = point
        self.timestamp = timestamp
    }
}

/// 单条实时画板持久化标注笔迹（仅 `.pen` / `.arrow` / `.rect`）
public struct LiveAnnotationStroke: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let tool: LiveAnnotationTool
    public let color: LiveAnnotationColor
    public let lineWidth: CGFloat
    public var points: [CGPoint]
    public let createdAt: TimeInterval
    /// 绘制中为 `nil`，抬笔后写入单调时间戳
    public var endedAt: TimeInterval?

    public init(
        id: UUID = UUID(),
        tool: LiveAnnotationTool,
        color: LiveAnnotationColor,
        lineWidth: CGFloat = 4.0,
        points: [CGPoint],
        createdAt: TimeInterval,
        endedAt: TimeInterval? = nil
    ) {
        self.id = id
        self.tool = tool
        self.color = color
        self.lineWidth = lineWidth
        self.points = points
        self.createdAt = createdAt
        self.endedAt = endedAt
    }
}

/// 录屏实时画板状态机（纯值语义）
public struct LiveAnnotationBoardState: Equatable, Sendable {
    /// 激光笔按住拖动时的短彗星尾持续时长（秒）
    public static let laserTrailDuration: TimeInterval = 0.35
    /// 激光笔松手后的极速收尾消散时长（秒），归零后画面完全无留痕
    public static let laserReleaseFadeDuration: TimeInterval = 0.15

    public var isDrawingMode: Bool
    public var selectedTool: LiveAnnotationTool
    public var selectedColor: LiveAnnotationColor
    /// 仅存储可撤销的留痕标注（`.pen` / `.arrow` / `.rect`）
    public var strokes: [LiveAnnotationStroke]
    public var activeStrokeID: UUID?

    /// 画板态下激光笔实时悬停/按压光点坐标（未选激光笔或离开画板区域时为 `nil`）
    public var laserPointer: CGPoint?
    /// 激光笔是否处于按住拖动状态
    public var isLaserPressed: Bool
    /// 激光笔实时短彗星拖尾采样点（按时间顺序）
    public var laserTrail: [LiveLaserPoint]

    /// 仅统计可撤销的留痕笔迹，激光笔不影响撤销/清屏按钮状态
    public var hasStrokes: Bool { !strokes.isEmpty }
    /// 是否存在任意激光笔可视化元素（悬停光点或未消散拖尾）
    public var hasLaserVisual: Bool { laserPointer != nil || !laserTrail.isEmpty }

    public init(
        isDrawingMode: Bool = false,
        selectedTool: LiveAnnotationTool = .laser,
        selectedColor: LiveAnnotationColor = .red,
        strokes: [LiveAnnotationStroke] = [],
        activeStrokeID: UUID? = nil,
        laserPointer: CGPoint? = nil,
        isLaserPressed: Bool = false,
        laserTrail: [LiveLaserPoint] = []
    ) {
        self.isDrawingMode = isDrawingMode
        self.selectedTool = selectedTool
        self.selectedColor = selectedColor
        self.strokes = strokes
        self.activeStrokeID = activeStrokeID
        self.laserPointer = laserPointer
        self.isLaserPressed = isLaserPressed
        self.laserTrail = laserTrail
    }

    // MARK: - 激光笔无留痕实时状态机

    /// 更新激光笔悬停光点（鼠标离开画布传 `nil`），顺带裁剪过期拖尾
    public mutating func updateLaserPointer(_ point: CGPoint?, now: TimeInterval) {
        laserPointer = point
        pruneLaserTrail(now: now)
    }

    /// 按下激光笔开始演示拖尾
    public mutating func beginLaser(at point: CGPoint, now: TimeInterval) {
        isLaserPressed = true
        laserPointer = point
        laserTrail = [LiveLaserPoint(point: point, timestamp: now)]
    }

    /// 激光笔按住拖动：按 `minDistance` 追加拖尾采样点，并实时裁剪超出 `laserTrailDuration` 的旧尾巴
    public mutating func moveLaser(
        to point: CGPoint,
        now: TimeInterval,
        minDistance: CGFloat = 1.5
    ) {
        laserPointer = point
        pruneLaserTrail(now: now)
        guard isLaserPressed else { return }

        if let last = laserTrail.last {
            let dx = point.x - last.point.x
            let dy = point.y - last.point.y
            if (dx * dx + dy * dy) >= (minDistance * minDistance) {
                laserTrail.append(LiveLaserPoint(point: point, timestamp: now))
            }
        } else {
            laserTrail.append(LiveLaserPoint(point: point, timestamp: now))
        }
    }

    /// 松手结束激光笔拖动：立即标记松手并按极短 `laserReleaseFadeDuration` 收尾
    public mutating func endLaser(now: TimeInterval) {
        isLaserPressed = false
        pruneLaserTrail(now: now)
    }

    /// 裁剪过期激光拖尾点：拖动期保留 `0.35s`，松手后缩短为 `0.15s` 极速归零
    @discardableResult
    public mutating func pruneLaserTrail(now: TimeInterval) -> Bool {
        guard !laserTrail.isEmpty else { return false }
        let duration = isLaserPressed ? Self.laserTrailDuration : Self.laserReleaseFadeDuration
        let before = laserTrail.count
        laserTrail.removeAll { (now - $0.timestamp + 1e-9) >= duration }
        return laserTrail.count != before
    }

    /// 退出画板态或切换为留痕工具时立即清空全部激光视觉状态
    public mutating func clearLaser() {
        laserPointer = nil
        isLaserPressed = false
        laserTrail.removeAll()
    }

    // MARK: - 留痕标注状态机

    /// 起笔：仅留痕工具（`.pen` / `.arrow` / `.rect`）可创建笔迹；激光笔受防御保护永不入栈
    @discardableResult
    public mutating func beginStroke(
        at point: CGPoint,
        now: TimeInterval,
        lineWidth: CGFloat = 4.0
    ) -> UUID? {
        guard selectedTool.isPersistent else { return nil }
        if activeStrokeID != nil {
            endStroke(now: now)
        }
        let id = UUID()
        let stroke = LiveAnnotationStroke(
            id: id,
            tool: selectedTool,
            color: selectedColor,
            lineWidth: lineWidth,
            points: [point],
            createdAt: now,
            endedAt: nil
        )
        strokes.append(stroke)
        activeStrokeID = id
        return id
    }

    /// 运笔追加采样点
    ///
    /// - `.arrow` / `.rect` 只保留 `[start, latest]` 两点；
    /// - `.pen` 距上一个点超过 `minDistance` 才追加，过滤冗余密集采样。
    public mutating func appendPoint(_ point: CGPoint, minDistance: CGFloat = 2.0) {
        guard let activeStrokeID,
              let index = strokes.firstIndex(where: { $0.id == activeStrokeID }) else {
            return
        }

        switch strokes[index].tool {
        case .arrow, .rect:
            if let start = strokes[index].points.first {
                strokes[index].points = [start, point]
            } else {
                strokes[index].points = [point]
            }
        case .pen:
            guard let last = strokes[index].points.last else {
                strokes[index].points.append(point)
                return
            }
            let dx = point.x - last.x
            let dy = point.y - last.y
            if (dx * dx + dy * dy) >= (minDistance * minDistance) {
                strokes[index].points.append(point)
            }
        case .laser:
            break
        }
    }

    /// 收笔：记录抬笔时间；若箭头或矩形起止距离 `< 3pt`（误点击）则自动丢弃
    public mutating func endStroke(now: TimeInterval) {
        guard let activeID = activeStrokeID else { return }
        activeStrokeID = nil
        guard let index = strokes.firstIndex(where: { $0.id == activeID }) else { return }

        let stroke = strokes[index]
        if stroke.tool == .arrow || stroke.tool == .rect {
            guard stroke.points.count >= 2,
                  let start = stroke.points.first,
                  let end = stroke.points.last else {
                strokes.remove(at: index)
                return
            }
            let distance = hypot(end.x - start.x, end.y - start.y)
            if distance < 3.0 {
                strokes.remove(at: index)
                return
            }
        }

        strokes[index].endedAt = now
    }

    /// 撤回最近一条留痕笔迹（优先取消正在绘制的笔迹，否则弹出最后一条）
    @discardableResult
    public mutating func undo() -> Bool {
        if let activeID = activeStrokeID {
            activeStrokeID = nil
            if let index = strokes.firstIndex(where: { $0.id == activeID }) {
                strokes.remove(at: index)
                return true
            }
        }
        guard !strokes.isEmpty else { return false }
        strokes.removeLast()
        return true
    }

    /// 清空全部留痕笔迹与绘制中状态
    public mutating func clear() {
        strokes.removeAll()
        activeStrokeID = nil
    }
}
