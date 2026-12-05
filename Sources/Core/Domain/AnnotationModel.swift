import CoreGraphics
import Foundation

/// 标注模型（docs/03 §6：AnnotationModel 纯数据，Codable）
///
/// 唯一真相源原则：Annotation 只存几何+样式，绘制只发生在 CGRenderer 一处；
/// 编辑器画布与导出共用同一渲染器（编辑器所见 = 导出所得）。
/// 坐标系：选区本地 point 坐标（原点选区左上，Y 向下，与 CG 一致），导出时按 scale 换算。
public struct AnnotationModel: Equatable, Codable, Sendable {
    public enum Shape: Equatable, Codable, Sendable {
        case arrow(from: CGPoint, to: CGPoint)
        case rect(CGRect)
        case text(anchor: CGPoint)      // 内容存 NSAttributedString 的字符串部分
        case mosaic(CGRect)
        case sequence(anchor: CGPoint)   // 序号：1,2,3... 自动递增
        case highlight(from: CGPoint, to: CGPoint) // 高亮笔（半透明粗线）
        /// 椭圆/圆（center 起拖到边缘：用户裁定「圆心圈选」；rect 为外接矩形）
        case ellipse(center: CGPoint, radiusX: CGFloat, radiusY: CGFloat)
        /// 聚光灯：矩形洞口区域保持原始亮度，其余画面统一压暗（多洞口共享同一层暗罩，绝不叠黑）
        case spotlight(CGRect)
    }

    /// 打码风格（仅 `.mosaic` 使用；旧存档无此字段 ⇒ 默认像素化，行为零变化）
    public enum RedactStyle: String, Equatable, Codable, Sendable {
        /// 传统方块马赛克（块平均）
        case pixelate
        /// Apple 风格高斯模糊打码（CIGaussianBlur 局部裁切，零黑边）
        case blur
    }

    /// 聚光灯洞口形态（仅 `.spotlight` 使用）
    public enum SpotlightCornerStyle: String, Equatable, Codable, Sendable {
        /// 8pt 圆角洞口（默认）
        case rounded
        /// 直角洞口
        case sharp
    }

    public var shape: Shape
    public var colorIndex: Int   // 调色板索引（功能先行：0 红 1 蓝 2 黄 3 黑 4 白）
    public var strokeWidth: CGFloat  // 连续 2-6pt（滑杆无极调节；绘制端 width = max(1.5, strokeWidth)）
    public var text: String?     // text shape 专用
    public var index: Int?       // sequence shape 专用
    public var fontSize: CGFloat = 14  // text shape 专用（4 档 12/14/17/21，默认 14；
                                       // 带默认值 ⇒ 构造器对既有调用点保持兼容）
    /// 是否由「智能一键脱敏」自动生成（支持在马赛克工具下单击单独取消）
    public var isAutoRedacted: Bool = false
    /// 打码风格（仅 `.mosaic` 使用；旧 annotations.json 无此字段 ⇒ `.pixelate`，像素化行为零变化）
    public var redactStyle: RedactStyle = .pixelate
    /// 聚光灯洞口形态（仅 `.spotlight` 使用）
    public var spotlightCornerStyle: SpotlightCornerStyle = .rounded
    /// 聚光灯压暗浓度（仅 `.spotlight` 使用，渲染时钳制 0.25...0.85）
    public var spotlightDimOpacity: CGFloat = 0.55

    public init(
        shape: Shape,
        colorIndex: Int,
        strokeWidth: CGFloat,
        text: String? = nil,
        index: Int? = nil,
        fontSize: CGFloat = 14,
        isAutoRedacted: Bool = false,
        redactStyle: RedactStyle = .pixelate,
        spotlightCornerStyle: SpotlightCornerStyle = .rounded,
        spotlightDimOpacity: CGFloat = 0.55
    ) {
        self.shape = shape
        self.colorIndex = colorIndex
        self.strokeWidth = strokeWidth
        self.text = text
        self.index = index
        self.fontSize = fontSize
        self.isAutoRedacted = isAutoRedacted
        self.redactStyle = redactStyle
        self.spotlightCornerStyle = spotlightCornerStyle
        self.spotlightDimOpacity = spotlightDimOpacity
    }

    private enum CodingKeys: String, CodingKey {
        case shape
        case colorIndex
        case strokeWidth
        case text
        case index
        case fontSize
        case isAutoRedacted
        case redactStyle
        case spotlightCornerStyle
        case spotlightDimOpacity
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        shape = try container.decode(Shape.self, forKey: .shape)
        colorIndex = try container.decodeIfPresent(Int.self, forKey: .colorIndex) ?? 0
        strokeWidth = try container.decodeIfPresent(CGFloat.self, forKey: .strokeWidth) ?? 2
        text = try container.decodeIfPresent(String.self, forKey: .text)
        index = try container.decodeIfPresent(Int.self, forKey: .index)
        fontSize = try container.decodeIfPresent(CGFloat.self, forKey: .fontSize) ?? 14
        isAutoRedacted = try container.decodeIfPresent(Bool.self, forKey: .isAutoRedacted) ?? false
        // 以下三项为 M7 新增：decodeIfPresent + 默认值 ⇒ 历史 annotations.json 100% 零破坏解码
        redactStyle = (try? container.decodeIfPresent(RedactStyle.self, forKey: .redactStyle)) ?? .pixelate
        spotlightCornerStyle = (try? container.decodeIfPresent(
            SpotlightCornerStyle.self,
            forKey: .spotlightCornerStyle
        )) ?? .rounded
        spotlightDimOpacity = try container.decodeIfPresent(CGFloat.self, forKey: .spotlightDimOpacity) ?? 0.55
    }

    /// 调色板（领域值类型，UI 负责转 NSColor/CGColor）
    public static let palette: [RGBAColor] = [.red, .blue, .yellow, .black, .white]

    public var color: RGBAColor { Self.palette[colorIndex % Self.palette.count] }

    /// 几何平移（选区调整时用，样式与序号不变）
    public func offsetBy(dx: CGFloat, dy: CGFloat) -> AnnotationModel {
        var copy = self
        switch shape {
        case .arrow(let from, let to):
            copy.shape = .arrow(
                from: CGPoint(x: from.x + dx, y: from.y + dy),
                to: CGPoint(x: to.x + dx, y: to.y + dy)
            )
        case .rect(let rect):
            copy.shape = .rect(rect.offsetBy(dx: dx, dy: dy))
        case .text(let anchor):
            copy.shape = .text(anchor: CGPoint(x: anchor.x + dx, y: anchor.y + dy))
        case .mosaic(let rect):
            copy.shape = .mosaic(rect.offsetBy(dx: dx, dy: dy))
        case .sequence(let anchor):
            copy.shape = .sequence(anchor: CGPoint(x: anchor.x + dx, y: anchor.y + dy))
        case .highlight(let from, let to):
            copy.shape = .highlight(
                from: CGPoint(x: from.x + dx, y: from.y + dy),
                to: CGPoint(x: to.x + dx, y: to.y + dy)
            )
        case .ellipse(let center, let radiusX, let radiusY):
            copy.shape = .ellipse(
                center: CGPoint(x: center.x + dx, y: center.y + dy),
                radiusX: radiusX, radiusY: radiusY
            )
        case .spotlight(let rect):
            copy.shape = .spotlight(rect.offsetBy(dx: dx, dy: dy))
        }
        return copy
    }

    /// 几何等比缩放（外源图/长图在编辑器内缩放预览时，保持标注严格钉在原图像素上）
    public func scaled(by factor: CGFloat) -> AnnotationModel {
        guard factor > 0, abs(factor - 1) > 0.0001 else { return self }
        var copy = self
        copy.strokeWidth = max(0.5, strokeWidth * factor)
        copy.fontSize = max(6, fontSize * factor)
        switch shape {
        case .arrow(let from, let to):
            copy.shape = .arrow(
                from: CGPoint(x: from.x * factor, y: from.y * factor),
                to: CGPoint(x: to.x * factor, y: to.y * factor)
            )
        case .rect(let rect):
            copy.shape = .rect(CGRect(
                x: rect.minX * factor, y: rect.minY * factor,
                width: rect.width * factor, height: rect.height * factor
            ))
        case .text(let anchor):
            copy.shape = .text(anchor: CGPoint(x: anchor.x * factor, y: anchor.y * factor))
        case .mosaic(let rect):
            copy.shape = .mosaic(CGRect(
                x: rect.minX * factor, y: rect.minY * factor,
                width: rect.width * factor, height: rect.height * factor
            ))
        case .sequence(let anchor):
            copy.shape = .sequence(anchor: CGPoint(x: anchor.x * factor, y: anchor.y * factor))
        case .highlight(let from, let to):
            copy.shape = .highlight(
                from: CGPoint(x: from.x * factor, y: from.y * factor),
                to: CGPoint(x: to.x * factor, y: to.y * factor)
            )
        case .ellipse(let center, let radiusX, let radiusY):
            copy.shape = .ellipse(
                center: CGPoint(x: center.x * factor, y: center.y * factor),
                radiusX: radiusX * factor,
                radiusY: radiusY * factor
            )
        case .spotlight(let rect):
            copy.shape = .spotlight(CGRect(
                x: rect.minX * factor, y: rect.minY * factor,
                width: rect.width * factor, height: rect.height * factor
            ))
        }
        return copy
    }
}

/// 标注存储：有序列表 + undo/redo 栈（R8：只走 Cmd+Z / Cmd+Shift+Z，无双轨）
@MainActor
final class AnnotationStore {
    private(set) var annotations: [AnnotationModel] = []
    private var undoStack: [[AnnotationModel]] = []
    private var redoStack: [[AnnotationModel]] = []

    var canUndo: Bool { !undoStack.isEmpty }
    var canRedo: Bool { !redoStack.isEmpty }

    /// 序号工具的下一个值（Snow Shot 同款「派生」语义）
    ///
    /// ⚠️ 不是自增计数器：旧实现 mouseDown 时 nextSequence += 1，撤销不回退 ⇒
    /// 撤销后下一个序号跳号（用户实报「序号也有问题」）。改为从当前画面上
    /// 可见的序号标注派生：最大已有序号 + 1（等价「可见序号数 + 1」，且
    /// 中间撤销时不会与既有序号撞号）。
    func nextSequenceNumber() -> Int {
        let maxExisting = annotations.compactMap { $0.index }.max() ?? 0
        return maxExisting + 1
    }

    /// 兼容旧调用点（AppCoordinator selftest 等）；语义已改为派生值（见上）
    func consumeSequenceNumber() -> Int { nextSequenceNumber() }

    func add(_ annotation: AnnotationModel) {
        pushUndo()
        annotations.append(annotation)
    }

    /// 批处理追加（供智能一键脱敏使用：整批只压一次撤销栈，一次 ⌘Z 整体撤回）
    func addBatch(_ newAnnotations: [AnnotationModel]) {
        guard !newAnnotations.isEmpty else { return }
        pushUndo()
        annotations.append(contentsOf: newAnnotations)
    }

    /// 查找命中点最上层的自动脱敏马赛克矩形（供悬停提示与单击取消使用）
    func autoRedactedRect(at point: CGPoint) -> CGRect? {
        for item in annotations.reversed() where item.isAutoRedacted {
            if case .mosaic(let rect) = item.shape, rect.contains(point) {
                return rect
            }
        }
        return nil
    }

    /// 单击取消某处自动脱敏（压入撤销栈，误删也可 ⌘Z 恢复）
    @discardableResult
    func removeAutoRedacted(at point: CGPoint) -> Bool {
        for idx in annotations.indices.reversed() {
            let item = annotations[idx]
            guard item.isAutoRedacted else { continue }
            if case .mosaic(let rect) = item.shape, rect.contains(point) {
                pushUndo()
                annotations.remove(at: idx)
                return true
            }
        }
        return false
    }

    // MARK: - 已画标注二次编辑（拖拽预览 / 单步提交 / 删除 / 改样式）

    /// 拖拽实时预览：只原地替换，不压撤销栈（一帧一个快照会把 200 步栈瞬间冲干净）
    ///
    /// 生命周期：mouseDown 记 `snapshot = annotations` → 每帧 previewReplace → mouseUp 调
    /// commitMutation(previousAnnotations: snapshot)，整段拖拽只占一个撤销步。
    func previewReplace(at index: Int, with annotation: AnnotationModel) {
        guard annotations.indices.contains(index) else { return }
        annotations[index] = annotation
    }

    /// 拖拽结束提交：只有真发生了变化才把「拖拽前快照」压栈（单步 ⌘Z 撤回整段拖拽）
    func commitMutation(previousAnnotations: [AnnotationModel]) {
        guard annotations != previousAnnotations else { return }
        undoStack.append(previousAnnotations)
        redoStack.removeAll()
        if undoStack.count > 200 { undoStack.removeFirst() }
    }

    /// 单步替换（改字 / 改色 / 改粗 / 微调几何）：与当前值无差异时不污染撤销栈
    func replace(at index: Int, with annotation: AnnotationModel) {
        guard annotations.indices.contains(index), annotations[index] != annotation else { return }
        pushUndo()
        annotations[index] = annotation
    }

    /// 删除某条标注（压入撤销栈，误删可 ⌘Z 恢复）；越界返回 false
    @discardableResult
    func remove(at index: Int) -> Bool {
        guard annotations.indices.contains(index) else { return false }
        pushUndo()
        annotations.remove(at: index)
        return true
    }

    /// 修改选中标注的样式（颜色 / 线宽 / 字号）；只有实际变化才压栈并返回 true
    ///
    /// 颜色按**调色板生效值**比较（colorIndex 取模后同色视为无变化），线宽按 0.01pt 容差（float 噪声不计）。
    @discardableResult
    func updateStyle(
        at index: Int,
        colorIndex: Int? = nil,
        strokeWidth: CGFloat? = nil,
        fontSize: CGFloat? = nil,
        redactStyle: AnnotationModel.RedactStyle? = nil,
        spotlightCornerStyle: AnnotationModel.SpotlightCornerStyle? = nil,
        spotlightDimOpacity: CGFloat? = nil
    ) -> Bool {
        guard annotations.indices.contains(index) else { return false }
        let current = annotations[index]
        var updated = current
        if let colorIndex {
            // 取模归一（防负索引越界），与 AnnotationModel.color 同一映射
            let slot = ((colorIndex % AnnotationModel.palette.count) + AnnotationModel.palette.count)
                % AnnotationModel.palette.count
            if AnnotationModel.palette[slot] != current.color { updated.colorIndex = colorIndex }
        }
        if let strokeWidth, abs(strokeWidth - current.strokeWidth) > 0.01 {
            updated.strokeWidth = strokeWidth
        }
        if let fontSize, abs(fontSize - current.fontSize) > 0.01 {
            updated.fontSize = fontSize
        }
        if let redactStyle, redactStyle != current.redactStyle {
            updated.redactStyle = redactStyle
        }
        if let spotlightCornerStyle, spotlightCornerStyle != current.spotlightCornerStyle {
            updated.spotlightCornerStyle = spotlightCornerStyle
        }
        if let spotlightDimOpacity, abs(spotlightDimOpacity - current.spotlightDimOpacity) > 0.001 {
            updated.spotlightDimOpacity = spotlightDimOpacity
        }
        guard updated != current else { return false }
        pushUndo()
        annotations[index] = updated
        return true
    }

    func undo() {
        guard canUndo else { return }
        redoStack.append(annotations)
        annotations = undoStack.removeLast()
        Log.event(.editor, "editor.undo", ["count": "\(annotations.count)"])
    }

    func redo() {
        guard canRedo else { return }
        undoStack.append(annotations)
        annotations = redoStack.removeLast()
        Log.event(.editor, "editor.redo", ["count": "\(annotations.count)"])
    }

    /// 选区调整后整体平移所有标注与历史快照（纯视口变换，保持标注"钉在图像上"且不污染撤销栈）
    func offsetAll(dx: CGFloat, dy: CGFloat) {
        guard dx != 0 || dy != 0 else { return }
        annotations = annotations.map { $0.offsetBy(dx: dx, dy: dy) }
        undoStack = undoStack.map { snapshot in snapshot.map { $0.offsetBy(dx: dx, dy: dy) } }
        redoStack = redoStack.map { snapshot in snapshot.map { $0.offsetBy(dx: dx, dy: dy) } }
    }

    /// 视口缩放时同步缩放所有标注与历史快照（纯视口变换，不污染撤销栈）
    func scaleAll(by factor: CGFloat) {
        guard factor > 0, abs(factor - 1) > 0.0001 else { return }
        annotations = annotations.map { $0.scaled(by: factor) }
        undoStack = undoStack.map { snapshot in snapshot.map { $0.scaled(by: factor) } }
        redoStack = redoStack.map { snapshot in snapshot.map { $0.scaled(by: factor) } }
    }

    /// 恢复历史/Toast 矢量标注层，并按条重建撤销栈（支持 ⌘Z 逐条撤回已恢复的箭头/文字/序号/马赛克，及 ⌘⇧Z 重做）
    func restore(annotations restored: [AnnotationModel]) {
        redoStack.removeAll()
        guard !restored.isEmpty else {
            undoStack = []
            annotations = []
            Log.event(.editor, "editor.restore", ["count": "0"])
            return
        }
        var rebuiltUndo: [[AnnotationModel]] = []
        rebuiltUndo.reserveCapacity(restored.count)
        var prefix: [AnnotationModel] = []
        prefix.reserveCapacity(restored.count)
        for item in restored {
            rebuiltUndo.append(prefix)
            prefix.append(item)
        }
        if rebuiltUndo.count > 200 {
            rebuiltUndo.removeFirst(rebuiltUndo.count - 200)
        }
        undoStack = rebuiltUndo
        annotations = restored
        Log.event(.editor, "editor.restore", ["count": "\(restored.count)"])
    }

    private func pushUndo() {
        undoStack.append(annotations)
        redoStack.removeAll()
        if undoStack.count > 200 { undoStack.removeFirst() }
    }
}
