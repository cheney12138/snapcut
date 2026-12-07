import CoreGraphics
import Foundation

/// 录屏实时画板（M9）纯 Core 回归测试入口（Swift 6 / -warnings-as-errors）
@main
struct TestLiveAnnotationMain {
    static func main() {
        do {
            try test1ToolAndColorMetadata()
            try test2LaserNeverWritesToStrokesOrUndoStack()
            try test3LaserTrailDurationAndFastReleaseFade()
            try test4LaserHoverAndClearLaser()
            try test5FreehandMinDistanceFiltering()
            try test6ArrowAndRectKeepTwoPointsAndDiscardTinyClicks()
            try test7UndoLIFOAndActiveStrokePriority()
            try test8ClearResetsPersistentStrokesOnly()
            print("[TestLiveAnnotation] ALL PASS ✅")
        } catch {
            print("[TestLiveAnnotation] FAILED ❌: \(error)")
            exit(1)
        }
    }

    // MARK: - 1. 工具与颜色元数据

    static func test1ToolAndColorMetadata() throws {
        print("[TestLiveAnnotation] 场景1: 工具名称 / 留痕属性 / 激光常量与颜色 RGB")
        try expectEqual(LiveAnnotationTool.laser.displayName, "激光笔")
        try expectEqual(LiveAnnotationTool.pen.displayName, "画笔")
        try expectEqual(LiveAnnotationTool.arrow.displayName, "箭头")
        try expectEqual(LiveAnnotationTool.rect.displayName, "矩形")

        try expectFalse(LiveAnnotationTool.laser.isPersistent, "激光笔不留痕")
        try expectTrue(LiveAnnotationTool.pen.isPersistent, "画笔应留痕")
        try expectTrue(LiveAnnotationTool.arrow.isPersistent, "箭头应留痕")
        try expectTrue(LiveAnnotationTool.rect.isPersistent, "矩形应留痕")

        try expectApprox(LiveAnnotationBoardState.laserTrailDuration, 0.35, tol: 0.0001)
        try expectApprox(LiveAnnotationBoardState.laserReleaseFadeDuration, 0.15, tol: 0.0001)

        let red = LiveAnnotationColor.red.rgb
        try expectApprox(red.r, 1.0, tol: 0.001)
        try expectApprox(red.g, 59.0 / 255.0, tol: 0.001)
        try expectApprox(red.b, 48.0 / 255.0, tol: 0.001)

        let blue = LiveAnnotationColor.blue.rgb
        try expectApprox(blue.r, 0.0, tol: 0.001)
        try expectApprox(blue.g, 122.0 / 255.0, tol: 0.001)
        try expectApprox(blue.b, 1.0, tol: 0.001)

        let yellow = LiveAnnotationColor.yellow.rgb
        try expectApprox(yellow.r, 1.0, tol: 0.001)
        try expectApprox(yellow.g, 214.0 / 255.0, tol: 0.001)
        try expectApprox(yellow.b, 10.0 / 255.0, tol: 0.001)
    }

    // MARK: - 2. 激光笔永不写入 strokes、不污染撤销栈

    static func test2LaserNeverWritesToStrokesOrUndoStack() throws {
        print("[TestLiveAnnotation] 场景2: 激光笔永不入 strokes / 不污染 undo 与 hasStrokes")
        var board = LiveAnnotationBoardState()
        try expectEqual(board.selectedTool, .laser)
        try expectEqual(board.selectedColor, .red)

        // 先画一条留痕画笔
        board.selectedTool = .pen
        let penID = board.beginStroke(at: CGPoint(x: 10, y: 10), now: 1.0)
        try expectTrue(penID != nil, "画笔应创建笔迹 ID")
        board.appendPoint(CGPoint(x: 30, y: 30))
        board.endStroke(now: 1.2)
        try expectEqual(board.strokes.count, 1)
        try expectTrue(board.hasStrokes, "画笔落笔后 hasStrokes 应为 true")

        // 切回激光笔，即使误调用 beginStroke 也受防御性保护不写入 strokes
        board.selectedTool = .laser
        let blockedID = board.beginStroke(at: CGPoint(x: 50, y: 50), now: 2.0)
        try expectTrue(blockedID == nil, "激光笔调用 beginStroke 必须返回 nil")
        try expectTrue(board.activeStrokeID == nil, "激光笔不得设置 activeStrokeID")
        try expectEqual(board.strokes.count, 1)

        // 正常激光笔演示操作：不增删 strokes，不影响 hasStrokes / undo
        board.beginLaser(at: CGPoint(x: 100, y: 100), now: 3.0)
        board.moveLaser(to: CGPoint(x: 140, y: 120), now: 3.05)
        board.endLaser(now: 3.10)
        try expectEqual(board.strokes.count, 1)
        try expectTrue(board.hasStrokes, "仅留痕画笔计入 hasStrokes")

        // undo 撤回的是画笔，不是激光笔
        try expectTrue(board.undo(), "undo 应撤回唯一的画笔笔迹")
        try expectFalse(board.hasStrokes, "撤回后 hasStrokes 应为 false")
        try expectFalse(board.undo(), "无留痕笔迹时再次 undo 返回 false")
    }

    // MARK: - 3. 激光笔拖动短尾裁剪（0.35s）与松手极速归零（0.15s）

    static func test3LaserTrailDurationAndFastReleaseFade() throws {
        print("[TestLiveAnnotation] 场景3: 激光笔拖动 0.35s 短尾裁剪与松手 0.15s 极速归零")
        var board = LiveAnnotationBoardState()
        board.selectedTool = .laser

        board.beginLaser(at: CGPoint(x: 0, y: 0), now: 10.0)
        try expectTrue(board.isLaserPressed, "按下后应标记 isLaserPressed")
        try expectEqual(board.laserPointer, CGPoint(x: 0, y: 0))
        try expectEqual(board.laserTrail.count, 1)

        // minDistance = 1.5 过滤微小抖动
        board.moveLaser(to: CGPoint(x: 0.5, y: 0.5), now: 10.05, minDistance: 1.5)
        try expectEqual(board.laserTrail.count, 1)
        try expectEqual(board.laserPointer, CGPoint(x: 0.5, y: 0.5))

        // 正常移动追加采样点
        board.moveLaser(to: CGPoint(x: 20, y: 10), now: 10.10, minDistance: 1.5)
        board.moveLaser(to: CGPoint(x: 40, y: 20), now: 10.25, minDistance: 1.5)
        try expectEqual(board.laserTrail.count, 3)

        // 10.36s 移动：10.00 点距今 0.36s >= 0.35s 应自动裁剪，10.10/10.25 仍保留
        board.moveLaser(to: CGPoint(x: 60, y: 30), now: 10.36, minDistance: 1.5)
        try expectEqual(board.laserTrail.count, 3)
        try expectApprox(board.laserTrail[0].timestamp, 10.10, tol: 0.0001)

        // 10.38s 松手：立即 isLaserPressed = false，且距今 >= 0.15s 的点（10.10 距今 0.28s）立刻被裁掉，仅留 10.25/10.36
        board.endLaser(now: 10.38)
        try expectFalse(board.isLaserPressed, "松手后应置 isLaserPressed = false")
        try expectEqual(board.laserTrail.count, 2)

        // 10.42s（10.25 距今 0.17s >= 0.15s，10.36 距今 0.06s < 0.15s）-> 仅剩 10.36
        try expectTrue(board.pruneLaserTrail(now: 10.42), "应裁剪超 0.15s 的松手拖尾点")
        try expectEqual(board.laserTrail.count, 1)

        // 10.51s（10.36 距今 0.15s）-> 100% 归零无残留
        try expectTrue(board.pruneLaserTrail(now: 10.51), "松手 0.15s 后拖尾应完全归零")
        try expectTrue(board.laserTrail.isEmpty, "激光拖尾必须完全清空")
        try expectFalse(board.pruneLaserTrail(now: 10.60), "空拖尾再次 prune 返回 false")
    }

    // MARK: - 4. 激光悬停光点与 clearLaser 立即清空

    static func test4LaserHoverAndClearLaser() throws {
        print("[TestLiveAnnotation] 场景4: 激光悬停更新与 clearLaser 立即清空且保留留痕笔迹")
        var board = LiveAnnotationBoardState(isDrawingMode: true, selectedTool: .pen)
        _ = board.beginStroke(at: CGPoint(x: 10, y: 10), now: 1.0)
        board.appendPoint(CGPoint(x: 40, y: 40))
        board.endStroke(now: 1.2)

        board.selectedTool = .laser
        board.updateLaserPointer(CGPoint(x: 120, y: 80), now: 2.0)
        try expectTrue(board.hasLaserVisual, "悬停时 hasLaserVisual 应为 true")
        try expectEqual(board.laserPointer, CGPoint(x: 120, y: 80))

        board.beginLaser(at: CGPoint(x: 120, y: 80), now: 2.1)
        board.moveLaser(to: CGPoint(x: 150, y: 100), now: 2.2)
        try expectEqual(board.laserTrail.count, 2)

        // 切走工具或退出画板态调用 clearLaser：激光光点与尾巴立刻全清，但已画画笔留痕完好保留
        board.clearLaser()
        try expectFalse(board.hasLaserVisual, "clearLaser 后应无任何激光视觉残留")
        try expectFalse(board.isLaserPressed, "clearLaser 后应重置按压态")
        try expectTrue(board.laserTrail.isEmpty, "clearLaser 后拖尾应立即清空")
        try expectEqual(board.strokes.count, 1)

        // 悬停移出画布传 nil
        board.updateLaserPointer(CGPoint(x: 50, y: 50), now: 3.0)
        board.updateLaserPointer(nil, now: 3.1)
        try expectFalse(board.hasLaserVisual, "移出画布传 nil 后 hasLaserVisual 应为 false")
    }

    // MARK: - 5. 留痕画笔最小距离过滤

    static func test5FreehandMinDistanceFiltering() throws {
        print("[TestLiveAnnotation] 场景5: 留痕画笔 minDistance 去重采样")
        var board = LiveAnnotationBoardState()
        board.selectedTool = .pen
        _ = board.beginStroke(at: CGPoint(x: 10, y: 10), now: 1.0)
        board.appendPoint(CGPoint(x: 10.5, y: 10.5), minDistance: 2.0) // 距离 ~0.71 < 2.0，忽略
        board.appendPoint(CGPoint(x: 11.9, y: 10.0), minDistance: 2.0) // 距离 1.9 < 2.0，忽略
        board.appendPoint(CGPoint(x: 12.0, y: 10.0), minDistance: 2.0) // 距离 2.0 >= 2.0，追加
        board.endStroke(now: 1.2)
        try expectEqual(board.strokes.count, 1)
        try expectEqual(board.strokes[0].points.count, 2)
        try expectEqual(board.strokes[0].points[1], CGPoint(x: 12.0, y: 10.0))
    }

    // MARK: - 6. 箭头/矩形两点保留与误点自动丢弃

    static func test6ArrowAndRectKeepTwoPointsAndDiscardTinyClicks() throws {
        print("[TestLiveAnnotation] 场景6: 箭头/矩形仅保留 [start, end] 且 <3pt 自动丢弃")
        var board = LiveAnnotationBoardState()

        // 箭头多次拖拽只保留起止两点
        board.selectedTool = .arrow
        _ = board.beginStroke(at: CGPoint(x: 10, y: 20), now: 1.0)
        board.appendPoint(CGPoint(x: 30, y: 40))
        board.appendPoint(CGPoint(x: 60, y: 80))
        board.appendPoint(CGPoint(x: 110, y: 120))
        try expectEqual(board.strokes[0].points.count, 2)
        try expectEqual(board.strokes[0].points[0], CGPoint(x: 10, y: 20))
        try expectEqual(board.strokes[0].points[1], CGPoint(x: 110, y: 120))
        board.endStroke(now: 1.5)
        try expectEqual(board.strokes.count, 1)

        // 矩形极小误点 (< 3pt) 自动丢弃
        board.selectedTool = .rect
        _ = board.beginStroke(at: CGPoint(x: 50, y: 50), now: 2.0)
        board.appendPoint(CGPoint(x: 51.5, y: 51.5)) // 距离 ~2.12 < 3.0
        board.endStroke(now: 2.1)
        try expectEqual(board.strokes.count, 1)

        // 单点误点（未拖拽）自动丢弃
        board.selectedTool = .arrow
        _ = board.beginStroke(at: CGPoint(x: 50, y: 50), now: 2.2)
        board.endStroke(now: 2.3)
        try expectEqual(board.strokes.count, 1)

        // 矩形正常拖拽 (>= 3pt) 保留两点
        board.selectedTool = .rect
        _ = board.beginStroke(at: CGPoint(x: 0, y: 0), now: 3.0)
        board.appendPoint(CGPoint(x: 10, y: 10))
        board.appendPoint(CGPoint(x: 30, y: 40))
        board.endStroke(now: 3.2)
        try expectEqual(board.strokes.count, 2)
        try expectEqual(board.strokes[1].points, [CGPoint(x: 0, y: 0), CGPoint(x: 30, y: 40)])
    }

    // MARK: - 7. undo 后进先出与正在绘制优先取消

    static func test7UndoLIFOAndActiveStrokePriority() throws {
        print("[TestLiveAnnotation] 场景7: undo 后进先出与绘制中取消")
        var board = LiveAnnotationBoardState()
        try expectFalse(board.undo(), "空画板 undo 返回 false")

        board.selectedTool = .pen
        let id1 = board.beginStroke(at: CGPoint(x: 0, y: 0), now: 1.0)!
        board.appendPoint(CGPoint(x: 10, y: 0))
        board.endStroke(now: 1.1)

        let id2 = board.beginStroke(at: CGPoint(x: 0, y: 20), now: 2.0)!
        board.appendPoint(CGPoint(x: 10, y: 20))
        board.endStroke(now: 2.1)

        // 第三笔正在画
        _ = board.beginStroke(at: CGPoint(x: 0, y: 40), now: 3.0)
        try expectTrue(board.activeStrokeID != nil, "应处于绘制中")

        try expectTrue(board.undo(), "应先取消正在绘制的笔迹")
        try expectTrue(board.activeStrokeID == nil, "取消绘制中笔迹后 activeStrokeID 置空")
        try expectEqual(board.strokes.map(\.id), [id1, id2])

        try expectTrue(board.undo(), "应弹出 id2")
        try expectEqual(board.strokes.map(\.id), [id1])

        try expectTrue(board.undo(), "应弹出 id1")
        try expectFalse(board.hasStrokes, "画板应已为空")
        try expectFalse(board.undo(), "再次 undo 返回 false")
    }

    // MARK: - 8. clear 清空全部留痕笔迹

    static func test8ClearResetsPersistentStrokesOnly() throws {
        print("[TestLiveAnnotation] 场景8: clear 清空全部留痕笔迹与 activeStrokeID")
        var board = LiveAnnotationBoardState()
        board.selectedTool = .pen
        _ = board.beginStroke(at: CGPoint(x: 0, y: 0), now: 1.0)
        board.endStroke(now: 1.1)
        board.selectedTool = .rect
        _ = board.beginStroke(at: CGPoint(x: 10, y: 10), now: 2.0)

        board.clear()
        try expectFalse(board.hasStrokes, "clear 后应无留痕笔迹")
        try expectTrue(board.activeStrokeID == nil, "clear 后应清空 activeStrokeID")
    }

    // MARK: - 断言工具

    private struct TestFailure: Error, CustomStringConvertible {
        let description: String
    }

    private static func toolName(_ tool: LiveAnnotationTool) -> String { tool.rawValue }

    private static func expectTrue(_ cond: Bool, _ msg: String) throws {
        if !cond { throw TestFailure(description: msg) }
    }

    private static func expectFalse(_ cond: Bool, _ msg: String) throws {
        if cond { throw TestFailure(description: msg) }
    }

    private static func expectEqual<T: Equatable>(_ actual: T, _ expected: T, _ msg: String = "") throws {
        if actual != expected {
            throw TestFailure(description: "\(msg) expected=\(expected), actual=\(actual)")
        }
    }

    private static func expectApprox(_ actual: Double, _ expected: Double, tol: Double) throws {
        if abs(actual - expected) > tol {
            throw TestFailure(description: "expected=\(expected)±\(tol), actual=\(actual)")
        }
    }

    private static func expectApprox(_ actual: CGFloat, _ expected: CGFloat, tol: CGFloat) throws {
        if abs(actual - expected) > tol {
            throw TestFailure(description: "expected=\(expected)±\(tol), actual=\(actual)")
        }
    }
}
