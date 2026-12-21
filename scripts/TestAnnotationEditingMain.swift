import CoreGraphics
import Foundation

/// 已画标注二次编辑的真实验证入口（纯 Core，不依赖 App / AppKit / Vision）。
/// 由 scripts/test-annotation-editing.sh 编译运行：
/// AnnotationModel.swift + AnnotationEditing.swift + RGBAColor.swift + Shared/Log.swift + 本文件。
///
/// 覆盖：7 种 Shape 的包围盒 / 本体命中原语（箭头·高亮线段距离、矩形描边环与内部穿透、
/// 椭圆环与极小椭圆退化、马赛克实体、序号徽章、文字框）/ 顶层优先 /
/// 操控柄布局与命中优先级 / `.body` 平移 / 箭头端点与四角缩放（含跨对角翻转、minSize 保底、
/// 椭圆回算）/ 形状与手柄不匹配 / AnnotationStore 预览+单步撤销、无变化不污染撤销栈、
/// 删除与改样式（含调色板同色等价）/ 聚光灯（`.spotlight`）命中·拉柄·缩放·样式更新 /
/// M7 新增字段的 Codable 向后兼容（旧 annotations.json 零破坏解码）。
@main
struct TestAnnotationEditingMain {

    // MARK: - 入口

    @MainActor
    static func main() {
        do {
            try test1BoundingRectAllShapes()
            try test2ArrowAndHighlightHit()
            try test3RectRingAndInteriorPassThrough()
            try test4EllipseRingAndTinyFallback()
            try test5MosaicSequenceTextHit()
            try test6TopmostPriority()
            try test7HandleLayout()
            try test8HitTestHandlePriority()
            try test9BodyTranslation()
            try test10ArrowEndpointTransform()
            try test11RectCornerResize()
            try test12EllipseCornerResize()
            try test13HandleShapeMismatch()
            try test14PreviewAndSingleStepUndo()
            try test15NoChangeKeepsUndoStackClean()
            try test16RemoveAndUpdateStyle()
            try test17SpotlightGeometryAndStyle()
            try test18CodableBackwardCompatibility()
            try test19AnnotationPreferencesClampingAndCodable()
            try test20DuplicateAnnotation()
            try test21SolidShapesBorderOnlyHitTest()
            try test22RulerGeometryAndLabel()
            try test23RulerCodableBackwardCompatibility()
            try test24AnnotationManifestFormatter()
            try test25RegionOCRCropManifestAndExtractAnnotationText()
            print("[TestAnnotationEditing] ALL PASS ✅")
        } catch {
            print("[TestAnnotationEditing] FAILED ❌: \(error)")
            exit(1)
        }
    }

    // MARK: - 场景 1：7 种 Shape 的包围盒

    static func test1BoundingRectAllShapes() throws {
        print("[TestAnnotationEditing] 场景1: 7 种 Shape 的 boundingRect")

        try expectRect(
            AnnotationEditorGeometry.boundingRect(
                for: make(.arrow(from: CGPoint(x: 10, y: 20), to: CGPoint(x: 110, y: 70))),
                textSize: nil
            ),
            CGRect(x: 10, y: 20, width: 100, height: 50),
            "箭头两点外接矩形"
        )
        // 反向拖拽的高亮笔：宽高为负也要归一
        try expectRect(
            AnnotationEditorGeometry.boundingRect(
                for: make(.highlight(from: CGPoint(x: 110, y: 70), to: CGPoint(x: 10, y: 20))),
                textSize: nil
            ),
            CGRect(x: 10, y: 20, width: 100, height: 50),
            "高亮反向拖拽归一"
        )
        // 负尺寸矩形（拖出负宽高）同样归一
        try expectRect(
            AnnotationEditorGeometry.boundingRect(
                for: make(.rect(CGRect(x: 300, y: 300, width: -200, height: -150))),
                textSize: nil
            ),
            CGRect(x: 100, y: 150, width: 200, height: 150),
            "矩形负尺寸归一"
        )
        try expectRect(
            AnnotationEditorGeometry.boundingRect(
                for: make(.mosaic(CGRect(x: 300, y: 300, width: -200, height: -150))),
                textSize: nil
            ),
            CGRect(x: 100, y: 150, width: 200, height: 150),
            "马赛克负尺寸归一"
        )
        try expectRect(
            AnnotationEditorGeometry.boundingRect(
                for: make(.ellipse(center: CGPoint(x: 200, y: 200), radiusX: 100, radiusY: 60)),
                textSize: nil
            ),
            CGRect(x: 100, y: 140, width: 200, height: 120),
            "椭圆外接矩形"
        )
        // 负半径（构造期不该出现，但几何不能崩）
        try expectRect(
            AnnotationEditorGeometry.boundingRect(
                for: make(.ellipse(center: CGPoint(x: 200, y: 200), radiusX: -100, radiusY: -60)),
                textSize: nil
            ),
            CGRect(x: 100, y: 140, width: 200, height: 120),
            "椭圆负半径取绝对值"
        )

        // 序号：radius = diameter / 2 + 2，diameter = clamp(20 + strokeWidth * 2, 24, 34)
        try expectApprox(AnnotationEditorGeometry.sequenceRadius(strokeWidth: 2), 14, "序号半径 2pt → 14")
        try expectApprox(AnnotationEditorGeometry.sequenceRadius(strokeWidth: 1), 14, "序号半径 1pt 触底 24 直径")
        try expectApprox(AnnotationEditorGeometry.sequenceRadius(strokeWidth: 8), 19, "序号半径 8pt 顶到 34 直径")
        try expectRect(
            AnnotationEditorGeometry.boundingRect(
                for: make(.sequence(anchor: CGPoint(x: 300, y: 300)), strokeWidth: 2),
                textSize: nil
            ),
            CGRect(x: 286, y: 286, width: 28, height: 28),
            "序号徽章包围盒"
        )

        // 文字：anchor 是 **基线（baseline）**，与 CGRenderer.drawText 的 CTLine 绘制口径一致——
        // 视觉矩形 = 基线之上 ascent、基线之下 descent。（病例：旧实现把 anchor 当左上角 ⇒
        // 蓝框/悬停框/命中框整体比文字低一整个字高，字比框高）
        // 无实测尺寸时启发式：width = max(48, count × fontSize × 0.65)、ascent = fontSize × 0.95、descent = fontSize × 0.28
        let shortTextAnchor = CGPoint(x: 50, y: 60)
        let shortTextBox = AnnotationEditorGeometry.boundingRect(
            for: make(.text(anchor: shortTextAnchor), text: "hello", fontSize: 14),
            textSize: nil
        )
        try expectRect(
            shortTextBox,
            CGRect(x: 50, y: 60 - 14 * 0.95, width: 48, height: 14 * 0.95 + 14 * 0.28),
            "文字短文本估宽触底 48（基线口径）"
        )
        try expectTrue(shortTextBox.minY < shortTextAnchor.y, "文字框上沿在基线上方")
        try expectTrue(shortTextBox.maxY > shortTextAnchor.y, "文字框下沿在基线下方")
        try expectRect(
            AnnotationEditorGeometry.boundingRect(
                for: make(.text(anchor: CGPoint(x: 50, y: 60)), text: "0123456789", fontSize: 14),
                textSize: nil
            ),
            CGRect(x: 50, y: 60 - 14 * 0.95, width: 10 * 14 * 0.65, height: 14 * 0.95 + 14 * 0.28),
            "文字长文本按字数估宽（基线口径）"
        )
        // 只有宽高的旧口径：把高度按 0.79 / 0.21 拆成 ascent / descent，同样以基线对齐
        let sizedTextBox = AnnotationEditorGeometry.boundingRect(
            for: make(.text(anchor: shortTextAnchor), text: "hello", fontSize: 14),
            textSize: CGSize(width: 120, height: 20)
        )
        try expectRect(
            sizedTextBox,
            CGRect(x: 50, y: 60 - 20 * 0.79, width: 120, height: 20),
            "文字优先用实测尺寸（基线口径）"
        )
        try expectTrue(sizedTextBox.minY < shortTextAnchor.y && sizedTextBox.maxY > shortTextAnchor.y, "实测尺寸框跨过基线")
        // 精确排版度量（UI 用 CTLine 量出的真实 ascent/descent）：完全 1:1 贴合字形
        try expectRect(
            AnnotationEditorGeometry.boundingRect(
                for: make(.text(anchor: CGPoint(x: 50, y: 60)), text: "hello", fontSize: 14),
                textMetrics: AnnotationTextMetrics(width: 61.5, ascent: 13.2, descent: 3.6)
            ),
            CGRect(x: 50, y: 60 - 13.2, width: 61.5, height: 16.8),
            "文字精确度量按基线出框"
        )
    }

    // MARK: - 场景 2：箭头 / 高亮的线段命中

    static func test2ArrowAndHighlightHit() throws {
        print("[TestAnnotationEditing] 场景2: 箭头与高亮的线段命中")

        let arrow = make(.arrow(from: CGPoint(x: 0, y: 0), to: CGPoint(x: 100, y: 0)), strokeWidth: 2)
        try expectTrue(AnnotationEditorGeometry.hitTestBody(at: CGPoint(x: 50, y: 0), for: arrow), "箭头线上命中")
        try expectTrue(AnnotationEditorGeometry.hitTestBody(at: CGPoint(x: 50, y: 6), for: arrow), "箭头 6pt 容差内命中")
        try expectTrue(!AnnotationEditorGeometry.hitTestBody(at: CGPoint(x: 50, y: 20), for: arrow), "箭头 20pt 外不命中")
        // 线段端点外按端点距离（端帽外 5pt 仍可点，20pt 不可点）
        try expectTrue(AnnotationEditorGeometry.hitTestBody(at: CGPoint(x: -5, y: 0), for: arrow), "箭头端点外 5pt 可点")
        try expectTrue(!AnnotationEditorGeometry.hitTestBody(at: CGPoint(x: -20, y: 0), for: arrow), "箭头端点外 20pt 不可点")
        // 退化线段（起终点重合）按点距
        let dot = make(.arrow(from: CGPoint(x: 10, y: 10), to: CGPoint(x: 10, y: 10)), strokeWidth: 2)
        try expectTrue(AnnotationEditorGeometry.hitTestBody(at: CGPoint(x: 10, y: 14), for: dot), "退化线段按点距命中")
        try expectTrue(!AnnotationEditorGeometry.hitTestBody(at: CGPoint(x: 10, y: 30), for: dot), "退化线段远处不命中")

        // 粗高亮笔比同线宽箭头容差更宽（strokeWidth * 1.5）
        let thickArrow = make(.arrow(from: CGPoint(x: 0, y: 0), to: CGPoint(x: 100, y: 0)), strokeWidth: 12)
        let thickHighlight = make(.highlight(from: CGPoint(x: 0, y: 0), to: CGPoint(x: 100, y: 0)), strokeWidth: 12)
        try expectTrue(!AnnotationEditorGeometry.hitTestBody(at: CGPoint(x: 50, y: 15), for: thickArrow), "粗箭头 15pt 外不命中")
        try expectTrue(AnnotationEditorGeometry.hitTestBody(at: CGPoint(x: 50, y: 15), for: thickHighlight), "粗高亮 15pt 内命中")

        // 倒序遍历：同一条只是形状不同时按线宽判定优先，互不干扰
        let annotations = [thickArrow, thickHighlight]
        try expectEqual(AnnotationEditorGeometry.hitTestBody(at: CGPoint(x: 50, y: 15), in: annotations), 1, "高亮更宽容差命中上层")
        try expectTrue(AnnotationEditorGeometry.hitTestBody(at: CGPoint(x: 50, y: 15), in: []) == nil, "空列表不命中")
    }

    // MARK: - 场景 3：矩形描边环 + 内部空白穿透

    static func test3RectRingAndInteriorPassThrough() throws {
        print("[TestAnnotationEditing] 场景3: 矩形描边环与内部穿透")

        let rect = make(.rect(CGRect(x: 100, y: 100, width: 200, height: 150)), strokeWidth: 2)
        try expectTrue(AnnotationEditorGeometry.hitTestBody(at: CGPoint(x: 100, y: 175), for: rect), "左边描边命中")
        try expectTrue(AnnotationEditorGeometry.hitTestBody(at: CGPoint(x: 300, y: 175), for: rect), "右边描边命中")
        try expectTrue(AnnotationEditorGeometry.hitTestBody(at: CGPoint(x: 200, y: 100), for: rect), "上边描边命中")
        try expectTrue(AnnotationEditorGeometry.hitTestBody(at: CGPoint(x: 200, y: 250), for: rect), "下边描边命中")
        try expectTrue(AnnotationEditorGeometry.hitTestBody(at: CGPoint(x: 95, y: 175), for: rect), "描边外 5pt 容差内命中")
        try expectTrue(!AnnotationEditorGeometry.hitTestBody(at: CGPoint(x: 80, y: 175), for: rect), "描边外 20pt 不命中")
        // 内部空白不拦截
        try expectTrue(!AnnotationEditorGeometry.hitTestBody(at: CGPoint(x: 200, y: 175), for: rect), "矩形内部空白穿透")

        // 框内嵌套的文字：点中文字应命中文字（上层），而不是被矩形内部挡住
        // （文字 anchor 是基线 ⇒ 视觉框 y ∈ [160 - 15.8, 160 + 4.2]）
        let text = make(.text(anchor: CGPoint(x: 150, y: 160)), text: "内嵌", fontSize: 14)
        let stack: [AnnotationModel] = [rect, text]
        try expectEqual(
            AnnotationEditorGeometry.hitTestBody(
                at: CGPoint(x: 170, y: 160),
                in: stack,
                textSizeProvider: { $0.shape == text.shape ? CGSize(width: 40, height: 20) : nil }
            ),
            1,
            "框内文字可点（矩形内部穿透）"
        )
        try expectEqual(AnnotationEditorGeometry.hitTestBody(at: CGPoint(x: 100, y: 175), in: stack), 0, "框边仍命中矩形")

        // 小框内缩塌陷 ⇒ 整块可点（否则 10pt 的框等于不可选）
        let tinyRect = make(.rect(CGRect(x: 0, y: 0, width: 10, height: 10)), strokeWidth: 2)
        try expectTrue(AnnotationEditorGeometry.hitTestBody(at: CGPoint(x: 5, y: 5), for: tinyRect), "小矩形塌陷后整块可点")
        try expectTrue(!AnnotationEditorGeometry.hitTestBody(at: CGPoint(x: 40, y: 5), for: tinyRect), "小矩形远处不命中")

        // 负尺寸矩形（拖出负宽高）命中口径与归一后一致
        let reversed = make(.rect(CGRect(x: 300, y: 250, width: -200, height: -150)), strokeWidth: 2)
        try expectTrue(AnnotationEditorGeometry.hitTestBody(at: CGPoint(x: 100, y: 175), for: reversed), "负尺寸矩形归一后命中描边")
        try expectTrue(!AnnotationEditorGeometry.hitTestBody(at: CGPoint(x: 200, y: 175), for: reversed), "负尺寸矩形内部穿透")
    }

    // MARK: - 场景 4：椭圆描边环 + 极小椭圆退化

    static func test4EllipseRingAndTinyFallback() throws {
        print("[TestAnnotationEditing] 场景4: 椭圆环命中与极小椭圆退化")

        let ellipse = make(.ellipse(center: CGPoint(x: 200, y: 200), radiusX: 100, radiusY: 60), strokeWidth: 2)
        try expectTrue(AnnotationEditorGeometry.hitTestBody(at: CGPoint(x: 300, y: 200), for: ellipse), "右边缘命中")
        try expectTrue(AnnotationEditorGeometry.hitTestBody(at: CGPoint(x: 100, y: 200), for: ellipse), "左边缘命中")
        try expectTrue(AnnotationEditorGeometry.hitTestBody(at: CGPoint(x: 200, y: 140), for: ellipse), "上边缘命中")
        try expectTrue(AnnotationEditorGeometry.hitTestBody(at: CGPoint(x: 200, y: 260), for: ellipse), "下边缘命中")
        try expectTrue(!AnnotationEditorGeometry.hitTestBody(at: CGPoint(x: 200, y: 200), for: ellipse), "圆心空白穿透")
        try expectTrue(!AnnotationEditorGeometry.hitTestBody(at: CGPoint(x: 400, y: 200), for: ellipse), "半径外 100pt 不命中")
        // 外接矩形四角不命中（椭圆不是矩形）
        try expectTrue(!AnnotationEditorGeometry.hitTestBody(at: CGPoint(x: 300, y: 260), for: ellipse), "外接矩形角不命中")

        // 极小椭圆：无法按「环」点中，退化为整块命中
        let tiny = make(.ellipse(center: CGPoint(x: 50, y: 50), radiusX: 8, radiusY: 8), strokeWidth: 2)
        try expectTrue(AnnotationEditorGeometry.hitTestBody(at: CGPoint(x: 50, y: 50), for: tiny), "极小椭圆圆心整块可点")
        try expectTrue(AnnotationEditorGeometry.hitTestBody(at: CGPoint(x: 58, y: 50), for: tiny), "极小椭圆边缘可点")
        try expectTrue(!AnnotationEditorGeometry.hitTestBody(at: CGPoint(x: 95, y: 50), for: tiny), "极小椭圆远处不命中")

        // 半径为 0 的退化椭圆不能崩、按点距处理
        let zero = make(.ellipse(center: CGPoint(x: 10, y: 10), radiusX: 0, radiusY: 0), strokeWidth: 2)
        try expectTrue(AnnotationEditorGeometry.hitTestBody(at: CGPoint(x: 10, y: 10), for: zero), "零半径椭圆按点距命中")
        try expectTrue(!AnnotationEditorGeometry.hitTestBody(at: CGPoint(x: 60, y: 10), for: zero), "零半径椭圆远处不命中")
    }

    // MARK: - 场景 5：马赛克实体 / 序号徽章 / 文字框

    static func test5MosaicSequenceTextHit() throws {
        print("[TestAnnotationEditing] 场景5: 马赛克实体、序号徽章、文字框")

        let mosaic = make(.mosaic(CGRect(x: 100, y: 100, width: 100, height: 100)), strokeWidth: 2)
        try expectTrue(AnnotationEditorGeometry.hitTestBody(at: CGPoint(x: 150, y: 150), for: mosaic), "马赛克内部命中（实体面积）")
        try expectTrue(AnnotationEditorGeometry.hitTestBody(at: CGPoint(x: 98, y: 150), for: mosaic), "马赛克外扩 4pt 内命中")
        try expectTrue(!AnnotationEditorGeometry.hitTestBody(at: CGPoint(x: 90, y: 150), for: mosaic), "马赛克外扩 4pt 外不命中")

        let sequence = make(.sequence(anchor: CGPoint(x: 300, y: 300)), strokeWidth: 2)
        try expectTrue(AnnotationEditorGeometry.hitTestBody(at: CGPoint(x: 315, y: 300), for: sequence), "序号徽章半径+4 内命中")
        try expectTrue(!AnnotationEditorGeometry.hitTestBody(at: CGPoint(x: 320, y: 300), for: sequence), "序号徽章半径+4 外不命中")

        // 文字：anchor 是基线 ⇒ 命中区 = 字形框（基线之上/之下）外扩 dx 6 / dy 4
        let textAnchor = CGPoint(x: 50, y: 60)
        let text = make(.text(anchor: textAnchor), text: "abc", fontSize: 14)
        let metrics = AnnotationTextMetrics(width: 60, ascent: 16, descent: 4)   // 视觉 y ∈ [44, 64]
        try expectTrue(
            AnnotationEditorGeometry.hitTestBody(at: CGPoint(x: 80, y: 60), for: text, textMetrics: metrics),
            "文字框内（基线处）命中"
        )
        try expectTrue(
            AnnotationEditorGeometry.hitTestBody(at: CGPoint(x: 80, y: 46), for: text, textMetrics: metrics),
            "基线上方字形范围内命中"
        )
        try expectTrue(
            AnnotationEditorGeometry.hitTestBody(at: CGPoint(x: 114, y: 60), for: text, textMetrics: metrics),
            "文字框右外扩 6pt 内命中"
        )
        try expectTrue(
            !AnnotationEditorGeometry.hitTestBody(at: CGPoint(x: 120, y: 60), for: text, textMetrics: metrics),
            "文字框右外扩 6pt 外不命中"
        )
        try expectTrue(
            !AnnotationEditorGeometry.hitTestBody(at: CGPoint(x: 80, y: 36), for: text, textMetrics: metrics),
            "文字框上外扩 4pt 外不命中"
        )
        // 基线下方一整字高的旧实现落点不再算命中（只留 4pt 手指容差）
        try expectTrue(
            !AnnotationEditorGeometry.hitTestBody(at: CGPoint(x: 80, y: 76), for: text, textMetrics: metrics),
            "基线下方旧实现偏低区不再命中"
        )
        // 只有宽高的旧口径同样按基线对齐：ascent = 20 × 0.79 = 15.8 ⇒ y ∈ [44.2, 64.2]
        let legacyBox = CGSize(width: 60, height: 20)
        try expectTrue(
            AnnotationEditorGeometry.hitTestBody(at: CGPoint(x: 80, y: 60), for: text, textSize: legacyBox),
            "旧 textSize 口径命中"
        )
        try expectTrue(
            !AnnotationEditorGeometry.hitTestBody(at: CGPoint(x: 80, y: 38), for: text, textSize: legacyBox),
            "旧 textSize 口径基线上方外不命中"
        )
        // 没给任何排版信息时用启发式度量命中（UI 尚未排版完成的瞬间）
        try expectTrue(
            AnnotationEditorGeometry.hitTestBody(at: CGPoint(x: 70, y: 60), for: text),
            "无实测尺寸时按估宽命中"
        )
    }

    // MARK: - 场景 6：顶层优先

    static func test6TopmostPriority() throws {
        print("[TestAnnotationEditing] 场景6: 重叠标注顶层优先")

        let bottom = make(.mosaic(CGRect(x: 0, y: 0, width: 200, height: 200)), strokeWidth: 2)
        let top = make(.mosaic(CGRect(x: 50, y: 50, width: 100, height: 100)), strokeWidth: 2)
        let stack = [bottom, top]
        try expectEqual(AnnotationEditorGeometry.hitTestBody(at: CGPoint(x: 100, y: 100), in: stack), 1, "重叠区命中上层")
        try expectEqual(AnnotationEditorGeometry.hitTestBody(at: CGPoint(x: 10, y: 10), in: stack), 0, "只有下层覆盖处命中下层")
        try expectTrue(AnnotationEditorGeometry.hitTestBody(at: CGPoint(x: 500, y: 500), in: stack) == nil, "都不覆盖时无命中")

        // 三层叠加：最上层（下标最大）优先，即便下层是更"实"的马赛克
        let rect = make(.rect(CGRect(x: 90, y: 90, width: 120, height: 120)), strokeWidth: 2)
        let threeLayers = [bottom, top, rect]
        try expectEqual(
            AnnotationEditorGeometry.hitTestBody(at: CGPoint(x: 90, y: 90), in: threeLayers),
            2,
            "矩形描边压在马赛克之上时命中矩形"
        )
    }

    // MARK: - 场景 7：操控柄布局

    static func test7HandleLayout() throws {
        print("[TestAnnotationEditing] 场景7: 各形状操控柄布局")

        let arrowHandles = AnnotationEditorGeometry.handles(
            for: make(.arrow(from: CGPoint(x: 10, y: 20), to: CGPoint(x: 110, y: 70)))
        )
        try expectEqual(arrowHandles.count, 2, "箭头两个手柄")
        try expectEqual(arrowHandles[0].handle, .start, "箭头手柄0 是起点")
        try expectEqual(arrowHandles[0].point, CGPoint(x: 10, y: 20), "箭头起点坐标")
        try expectEqual(arrowHandles[1].handle, .end, "箭头手柄1 是终点")
        try expectEqual(arrowHandles[1].point, CGPoint(x: 110, y: 70), "箭头终点坐标")

        let highlightHandles = AnnotationEditorGeometry.handles(
            for: make(.highlight(from: CGPoint(x: 1, y: 2), to: CGPoint(x: 3, y: 4)))
        )
        try expectEqual(highlightHandles.map(\.handle), [.start, .end], "高亮两端手柄")
        try expectEqual(highlightHandles.map(\.point), [CGPoint(x: 1, y: 2), CGPoint(x: 3, y: 4)], "高亮端点坐标")

        // 负尺寸矩形：手柄落在归一后的四角
        let rectHandles = AnnotationEditorGeometry.handles(
            for: make(.rect(CGRect(x: 100, y: 100, width: -100, height: -100)))
        )
        try expectEqual(rectHandles.map(\.handle), [.topLeft, .topRight, .bottomLeft, .bottomRight], "矩形四角手柄顺序")
        try expectEqual(
            rectHandles.map(\.point),
            [
                CGPoint(x: 0, y: 0),
                CGPoint(x: 100, y: 0),
                CGPoint(x: 0, y: 100),
                CGPoint(x: 100, y: 100)
            ],
            "负尺寸矩形归一后四角坐标"
        )

        let mosaicHandles = AnnotationEditorGeometry.handles(
            for: make(.mosaic(CGRect(x: 10, y: 20, width: 30, height: 40)))
        )
        try expectEqual(mosaicHandles.map(\.handle), [.topLeft, .topRight, .bottomLeft, .bottomRight], "马赛克四角手柄")
        try expectEqual(
            mosaicHandles.map(\.point),
            [
                CGPoint(x: 10, y: 20),
                CGPoint(x: 40, y: 20),
                CGPoint(x: 10, y: 60),
                CGPoint(x: 40, y: 60)
            ],
            "马赛克四角坐标"
        )

        let ellipseHandles = AnnotationEditorGeometry.handles(
            for: make(.ellipse(center: CGPoint(x: 50, y: 50), radiusX: 20, radiusY: 10))
        )
        try expectEqual(ellipseHandles.map(\.handle), [.topLeft, .topRight, .bottomLeft, .bottomRight], "椭圆四角手柄")
        try expectEqual(
            ellipseHandles.map(\.point),
            [
                CGPoint(x: 30, y: 40),
                CGPoint(x: 70, y: 40),
                CGPoint(x: 30, y: 60),
                CGPoint(x: 70, y: 60)
            ],
            "椭圆手柄在外接矩形四角"
        )

        try expectTrue(AnnotationEditorGeometry.handles(for: make(.sequence(anchor: CGPoint(x: 5, y: 5)))).isEmpty, "序号无手柄")
        try expectTrue(
            AnnotationEditorGeometry.handles(for: make(.text(anchor: CGPoint(x: 5, y: 5)), text: "x")).isEmpty,
            "文字无手柄"
        )
    }

    // MARK: - 场景 8：操控柄命中与优先级

    static func test8HitTestHandlePriority() throws {
        print("[TestAnnotationEditing] 场景8: 操控柄命中与优先级")

        let rect = make(.rect(CGRect(x: 0, y: 0, width: 100, height: 100)))
        try expectEqual(AnnotationEditorGeometry.hitTestHandle(at: CGPoint(x: 3, y: 3), for: rect), .topLeft, "左上角手柄命中")
        try expectEqual(AnnotationEditorGeometry.hitTestHandle(at: CGPoint(x: 98, y: 2), for: rect), .topRight, "右上角手柄命中")
        try expectEqual(AnnotationEditorGeometry.hitTestHandle(at: CGPoint(x: 2, y: 98), for: rect), .bottomLeft, "左下角手柄命中")
        try expectEqual(AnnotationEditorGeometry.hitTestHandle(at: CGPoint(x: 99, y: 99), for: rect), .bottomRight, "右下角手柄命中")
        try expectTrue(AnnotationEditorGeometry.hitTestHandle(at: CGPoint(x: 50, y: 50), for: rect) == nil, "矩形内部无手柄")
        // 容差可配：默认 9pt，收紧到 1pt 就点不中 3pt 外的角
        try expectTrue(AnnotationEditorGeometry.hitTestHandle(at: CGPoint(x: 3, y: 3), for: rect, tolerance: 1) == nil, "容差 1pt 不命中")

        let arrow = make(.arrow(from: CGPoint(x: 0, y: 0), to: CGPoint(x: 100, y: 0)))
        try expectEqual(AnnotationEditorGeometry.hitTestHandle(at: CGPoint(x: 0, y: 4), for: arrow), .start, "箭头顶端手柄命中")
        try expectEqual(AnnotationEditorGeometry.hitTestHandle(at: CGPoint(x: 104, y: 0), for: arrow), .end, "箭头尾端手柄命中")
        try expectTrue(AnnotationEditorGeometry.hitTestHandle(at: CGPoint(x: 50, y: 0), for: arrow) == nil, "箭头中段无手柄")

        // 端点与角重叠时按 handles 顺序取第一个（箭头 start 优先于 end）
        let shortArrow = make(.arrow(from: CGPoint(x: 0, y: 0), to: CGPoint(x: 2, y: 0)))
        try expectEqual(AnnotationEditorGeometry.hitTestHandle(at: CGPoint(x: 1, y: 0), for: shortArrow), .start, "短箭头重叠区取起点")

        // 手柄优先于本体：矩形角点同时满足描边命中，UI 应先判手柄
        let atCorner = CGPoint(x: 0, y: 0)
        try expectTrue(AnnotationEditorGeometry.hitTestBody(at: atCorner, for: rect), "角点本身也是描边命中")
        try expectEqual(AnnotationEditorGeometry.hitTestHandle(at: atCorner, for: rect), .topLeft, "角点优先判为手柄")

        try expectTrue(
            AnnotationEditorGeometry.hitTestHandle(at: CGPoint(x: 5, y: 5), for: make(.sequence(anchor: CGPoint(x: 5, y: 5)))) == nil,
            "序号永不出手柄"
        )
    }

    // MARK: - 场景 9：`.body` 平移

    static func test9BodyTranslation() throws {
        print("[TestAnnotationEditing] 场景9: .body 平移（7 种形状）")

        let delta = CGSize(width: 7, height: -13)
        let shapes: [AnnotationModel.Shape] = [
            .arrow(from: CGPoint(x: 10, y: 20), to: CGPoint(x: 110, y: 70)),
            .highlight(from: CGPoint(x: 110, y: 70), to: CGPoint(x: 10, y: 20)),
            .rect(CGRect(x: 100, y: 100, width: 200, height: 150)),
            .mosaic(CGRect(x: 100, y: 100, width: 200, height: 150)),
            .ellipse(center: CGPoint(x: 200, y: 200), radiusX: 100, radiusY: 60),
            .sequence(anchor: CGPoint(x: 300, y: 300)),
            .text(anchor: CGPoint(x: 50, y: 60))
        ]
        for shape in shapes {
            let annotation = make(shape, strokeWidth: 3)
            let moved = AnnotationEditorGeometry.transformed(annotation, handle: .body, delta: delta)
            try expectEqual(moved, annotation.offsetBy(dx: 7, dy: -13), "\(shape) .body 平移等于 offsetBy")
            try expectEqual(moved.strokeWidth, annotation.strokeWidth, "\(shape) 平移不改线宽")
            try expectEqual(moved.colorIndex, annotation.colorIndex, "\(shape) 平移不改颜色")
        }
        // 零位移幂等
        let rect = make(.rect(CGRect(x: 1, y: 2, width: 3, height: 4)))
        try expectEqual(
            AnnotationEditorGeometry.transformed(rect, handle: .body, delta: CGSize(width: 0, height: 0)),
            rect,
            "零位移幂等"
        )
    }

    // MARK: - 场景 10：箭头 / 高亮端点变换

    static func test10ArrowEndpointTransform() throws {
        print("[TestAnnotationEditing] 场景10: 箭头与高亮端点拖拽")

        let arrow = make(.arrow(from: CGPoint(x: 0, y: 0), to: CGPoint(x: 100, y: 0)), strokeWidth: 2)
        try expectEqual(
            AnnotationEditorGeometry.transformed(arrow, handle: .start, delta: CGSize(width: 5, height: 5)).shape,
            .arrow(from: CGPoint(x: 5, y: 5), to: CGPoint(x: 100, y: 0)),
            "拖起点只动 from"
        )
        try expectEqual(
            AnnotationEditorGeometry.transformed(arrow, handle: .end, delta: CGSize(width: -30, height: 40)).shape,
            .arrow(from: CGPoint(x: 0, y: 0), to: CGPoint(x: 70, y: 40)),
            "拖终点只动 to"
        )

        let highlight = make(.highlight(from: CGPoint(x: 10, y: 10), to: CGPoint(x: 90, y: 90)), strokeWidth: 8)
        let movedHighlight = AnnotationEditorGeometry.transformed(
            highlight,
            handle: .end,
            delta: CGSize(width: 10, height: -20)
        )
        try expectEqual(movedHighlight.shape, .highlight(from: CGPoint(x: 10, y: 10), to: CGPoint(x: 100, y: 70)), "高亮拖终点")
        try expectEqual(movedHighlight.strokeWidth, 8, "高亮拖端点不改线宽")

        // 单步幂等：同一 delta 应用在「原始标注」上，而不是累积在已变形结果上
        let twice = AnnotationEditorGeometry.transformed(
            AnnotationEditorGeometry.transformed(arrow, handle: .end, delta: CGSize(width: 10, height: 0)),
            handle: .end,
            delta: CGSize(width: 10, height: 0)
        )
        try expectEqual(twice.shape, .arrow(from: CGPoint(x: 0, y: 0), to: CGPoint(x: 120, y: 0)), "两次 10pt = 一次 20pt")
    }

    // MARK: - 场景 11：矩形 / 马赛克四角缩放

    static func test11RectCornerResize() throws {
        print("[TestAnnotationEditing] 场景11: 矩形与马赛克四角缩放")

        let rect = make(.rect(CGRect(x: 100, y: 100, width: 100, height: 100)), strokeWidth: 3, colorIndex: 2)
        try expectEqual(
            AnnotationEditorGeometry.transformed(rect, handle: .topLeft, delta: CGSize(width: -20, height: -30)).shape,
            .rect(CGRect(x: 80, y: 70, width: 120, height: 130)),
            "拖左上角：右下角锚定"
        )
        try expectEqual(
            AnnotationEditorGeometry.transformed(rect, handle: .topRight, delta: CGSize(width: 40, height: -10)).shape,
            .rect(CGRect(x: 100, y: 90, width: 140, height: 110)),
            "拖右上角：左下角锚定"
        )
        try expectEqual(
            AnnotationEditorGeometry.transformed(rect, handle: .bottomLeft, delta: CGSize(width: -40, height: 20)).shape,
            .rect(CGRect(x: 60, y: 100, width: 140, height: 120)),
            "拖左下角：右上角锚定"
        )
        try expectEqual(
            AnnotationEditorGeometry.transformed(rect, handle: .bottomRight, delta: CGSize(width: 20, height: 30)).shape,
            .rect(CGRect(x: 100, y: 100, width: 120, height: 130)),
            "拖右下角：左上角锚定"
        )
        // 样式与颜色随拖拽保留
        let resized = AnnotationEditorGeometry.transformed(rect, handle: .bottomRight, delta: CGSize(width: 5, height: 5))
        try expectEqual(resized.strokeWidth, 3, "缩放不改线宽")
        try expectEqual(resized.colorIndex, 2, "缩放不改颜色")

        // 跨对角翻转：仍产出合法（归一化）矩形，而不是负宽高
        try expectEqual(
            AnnotationEditorGeometry.transformed(rect, handle: .topLeft, delta: CGSize(width: 150, height: 150)).shape,
            .rect(CGRect(x: 200, y: 200, width: 50, height: 50)),
            "拖过对角自动翻转"
        )

        // minSize 保底：拖到几乎重合时按拖动方向钳到 8pt
        try expectEqual(
            AnnotationEditorGeometry.transformed(rect, handle: .topLeft, delta: CGSize(width: 95, height: 95)).shape,
            .rect(CGRect(x: 192, y: 192, width: 8, height: 8)),
            "minSize 保底 8pt"
        )
        // 自定义 minSize
        try expectEqual(
            AnnotationEditorGeometry.transformed(
                rect, handle: .bottomRight, delta: CGSize(width: -98, height: -98), minSize: 20
            ).shape,
            .rect(CGRect(x: 100, y: 100, width: 20, height: 20)),
            "自定义 minSize 20pt"
        )

        // 负尺寸矩形：先归一，再按同一口径缩放
        let reversed = make(.rect(CGRect(x: 300, y: 300, width: -100, height: -100)), strokeWidth: 2)
        try expectEqual(
            AnnotationEditorGeometry.transformed(reversed, handle: .topLeft, delta: CGSize(width: -10, height: -10)).shape,
            .rect(CGRect(x: 190, y: 190, width: 110, height: 110)),
            "负尺寸矩形归一后缩放"
        )

        // 马赛克同口径
        let mosaic = make(.mosaic(CGRect(x: 100, y: 100, width: 100, height: 100)), strokeWidth: 2)
        try expectEqual(
            AnnotationEditorGeometry.transformed(mosaic, handle: .bottomRight, delta: CGSize(width: 50, height: -60)).shape,
            .mosaic(CGRect(x: 100, y: 100, width: 150, height: 40)),
            "马赛克右下角缩放"
        )
        try expectEqual(
            AnnotationEditorGeometry.transformed(mosaic, handle: .topRight, delta: CGSize(width: -95, height: 0)).shape,
            .mosaic(CGRect(x: 100, y: 100, width: 8, height: 100)),
            "马赛克 minSize 保底（右边缘内拖到塌陷，按左侧锚定钳到 8pt）"
        )
    }

    // MARK: - 场景 12：椭圆四角缩放与回算

    static func test12EllipseCornerResize() throws {
        print("[TestAnnotationEditing] 场景12: 椭圆四角缩放回算 center/radius")

        let ellipse = make(.ellipse(center: CGPoint(x: 100, y: 100), radiusX: 50, radiusY: 30), strokeWidth: 4)
        // 外接矩形 (50,70,100,60)
        let expanded = AnnotationEditorGeometry.transformed(ellipse, handle: .bottomRight, delta: CGSize(width: 10, height: 20))
        guard case .ellipse(let center, let rx, let ry) = expanded.shape else {
            throw Failure.message("椭圆拖角后应仍是 ellipse，实际 \(expanded.shape)")
        }
        try expectPoint(center, CGPoint(x: 105, y: 110), "椭圆右下角外扩后中心")
        try expectApprox(rx, 55, "椭圆右下角外扩后 radiusX")
        try expectApprox(ry, 40, "椭圆右下角外扩后 radiusY")
        try expectEqual(expanded.strokeWidth, 4, "椭圆缩放不改线宽")

        let shrunk = AnnotationEditorGeometry.transformed(ellipse, handle: .topLeft, delta: CGSize(width: -10, height: -10))
        guard case .ellipse(let center2, let rx2, let ry2) = shrunk.shape else {
            throw Failure.message("椭圆拖左上角后应仍是 ellipse")
        }
        try expectPoint(center2, CGPoint(x: 95, y: 95), "椭圆左上角外扩后中心")
        try expectApprox(rx2, 55, "椭圆左上角外扩后 radiusX")
        try expectApprox(ry2, 35, "椭圆左上角外扩后 radiusY")

        // 半径保底：拖到塌陷时 rx/ry 不小于 minSize / 2
        let collapsed = AnnotationEditorGeometry.transformed(ellipse, handle: .bottomRight, delta: CGSize(width: -99, height: -59))
        guard case .ellipse(let center3, let rx3, let ry3) = collapsed.shape else {
            throw Failure.message("椭圆拖塌后应仍是 ellipse")
        }
        try expectApprox(rx3, 4, "椭圆 radiusX 保底 minSize/2")
        try expectApprox(ry3, 4, "椭圆 radiusY 保底 minSize/2")
        try expectPoint(center3, CGPoint(x: 54, y: 74), "椭圆塌陷后中心")

        // 跨对角翻转后仍是合法椭圆（半径为正，外接矩形 20x20）
        let flipped = AnnotationEditorGeometry.transformed(ellipse, handle: .topLeft, delta: CGSize(width: 120, height: 80))
        guard case .ellipse(let center4, let rx4, let ry4) = flipped.shape else {
            throw Failure.message("椭圆翻转后应仍是 ellipse")
        }
        try expectPoint(center4, CGPoint(x: 160, y: 140), "椭圆翻转后中心")
        try expectApprox(rx4, 10, "椭圆翻转后 radiusX")
        try expectApprox(ry4, 10, "椭圆翻转后 radiusY")
        try expectTrue(rx4 > 0 && ry4 > 0, "椭圆翻转后半径为正（\(rx4), \(ry4)）")
    }

    // MARK: - 场景 13：形状与手柄不匹配

    static func test13HandleShapeMismatch() throws {
        print("[TestAnnotationEditing] 场景13: 手柄与形状不匹配时原样返回")

        let arrow = make(.arrow(from: CGPoint(x: 0, y: 0), to: CGPoint(x: 100, y: 0)))
        try expectEqual(
            AnnotationEditorGeometry.transformed(arrow, handle: .topLeft, delta: CGSize(width: 10, height: 10)),
            arrow,
            "箭头不吃角手柄"
        )
        let rect = make(.rect(CGRect(x: 0, y: 0, width: 50, height: 50)))
        try expectEqual(
            AnnotationEditorGeometry.transformed(rect, handle: .start, delta: CGSize(width: 10, height: 10)),
            rect,
            "矩形不吃端点手柄"
        )
        try expectEqual(
            AnnotationEditorGeometry.transformed(rect, handle: .end, delta: CGSize(width: 10, height: 10)),
            rect,
            "矩形不吃终点手柄"
        )
        let ellipse = make(.ellipse(center: CGPoint(x: 10, y: 10), radiusX: 10, radiusY: 10))
        try expectEqual(
            AnnotationEditorGeometry.transformed(ellipse, handle: .start, delta: CGSize(width: 10, height: 10)),
            ellipse,
            "椭圆不吃端点手柄"
        )
        let sequence = make(.sequence(anchor: CGPoint(x: 20, y: 20)))
        try expectEqual(
            AnnotationEditorGeometry.transformed(sequence, handle: .topLeft, delta: CGSize(width: 10, height: 10)),
            sequence,
            "序号不吃角手柄"
        )
        let text = make(.text(anchor: CGPoint(x: 20, y: 20)), text: "abc")
        try expectEqual(
            AnnotationEditorGeometry.transformed(text, handle: .bottomRight, delta: CGSize(width: 10, height: 10)),
            text,
            "文字不吃角手柄"
        )
    }

    // MARK: - 场景 14：拖拽预览 + 单步撤销

    @MainActor
    static func test14PreviewAndSingleStepUndo() throws {
        print("[TestAnnotationEditing] 场景14: previewReplace + commitMutation 单步撤销")

        let store = AnnotationStore()
        let original = make(.rect(CGRect(x: 10, y: 10, width: 100, height: 100)), strokeWidth: 2)
        store.add(original)
        try expectEqual(store.annotations, [original], "add 后一条标注")
        try expectTrue(store.canUndo, "add 后可撤销")

        let snapshot = store.annotations
        // 30 帧拖拽预览：只改值不压栈
        for step in 1...30 {
            store.previewReplace(
                at: 0,
                with: AnnotationEditorGeometry.transformed(
                    original, handle: .body, delta: CGSize(width: CGFloat(step), height: CGFloat(step))
                )
            )
        }
        try expectEqual(
            store.annotations[0].shape,
            .rect(CGRect(x: 40, y: 40, width: 100, height: 100)),
            "预览逐帧生效"
        )

        store.commitMutation(previousAnnotations: snapshot)
        // 一次 ⌘Z 就回到拖拽前（整段拖拽只算一步）
        store.undo()
        try expectEqual(store.annotations, snapshot, "一次撤销回到拖拽前快照")
        try expectTrue(store.canRedo, "撤销后可重做")
        store.redo()
        try expectEqual(
            store.annotations[0].shape,
            .rect(CGRect(x: 40, y: 40, width: 100, height: 100)),
            "重做回到拖拽结果"
        )

        // 再撤销一次才是 add 之前的空状态（证明预览帧没有额外压栈）
        store.undo()
        try expectEqual(store.annotations, snapshot, "第二次撤销仍是拖拽前")
        store.undo()
        try expectTrue(store.annotations.isEmpty, "第三次撤销清空（只有 add 与拖拽两步）")

        // commitMutation 清 redo 栈
        let store2 = AnnotationStore()
        store2.add(original)
        let snap2 = store2.annotations
        store2.previewReplace(at: 0, with: original.offsetBy(dx: 5, dy: 5))
        store2.commitMutation(previousAnnotations: snap2)
        store2.undo()
        try expectTrue(store2.canRedo, "撤销后有 redo")
        let snap3 = store2.annotations
        store2.previewReplace(at: 0, with: original.offsetBy(dx: -5, dy: -5))
        store2.commitMutation(previousAnnotations: snap3)
        try expectTrue(!store2.canRedo, "新的提交清空 redo 栈")

        // 越界预览不崩、不新增
        store2.previewReplace(at: 99, with: original)
        try expectEqual(store2.annotations.count, 1, "越界预览不改变数量")
    }

    // MARK: - 场景 15：无变化不污染撤销栈

    @MainActor
    static func test15NoChangeKeepsUndoStackClean() throws {
        print("[TestAnnotationEditing] 场景15: 无变化不压撤销栈")

        let store = AnnotationStore()
        let rect = make(.rect(CGRect(x: 0, y: 0, width: 10, height: 10)), strokeWidth: 2)
        store.add(rect)
        let snapshot = store.annotations

        // 空拖拽（点一下没动）
        store.commitMutation(previousAnnotations: snapshot)
        // 单步替换成完全相同的值
        store.replace(at: 0, with: rect)
        // 样式改成同值
        try expectTrue(!store.updateStyle(at: 0, colorIndex: 0), "同色返回 false")
        try expectTrue(!store.updateStyle(at: 0, strokeWidth: 2), "同线宽返回 false")
        try expectTrue(!store.updateStyle(at: 0, fontSize: 14), "同字号返回 false")
        try expectTrue(!store.updateStyle(at: 0, colorIndex: 995), "调色板取模同色（995 % 5 == 0 红）返回 false")

        // 只有 add 压过一次栈：一次撤销就清空
        store.undo()
        try expectTrue(store.annotations.isEmpty, "无变化操作没有额外压栈（一次撤销即清空）")

        // 越界替换 / 越界改样式：不崩、返回 false、不压栈
        let store2 = AnnotationStore()
        store2.add(rect)
        store2.replace(at: 9, with: rect.offsetBy(dx: 100, dy: 100))
        try expectTrue(!store2.updateStyle(at: 9, colorIndex: 1), "越界改样式返回 false")
        try expectEqual(store2.annotations, [rect], "越界操作不改内容")
        store2.undo()
        try expectTrue(store2.annotations.isEmpty, "越界操作没压栈")
    }

    // MARK: - 场景 16：删除与改样式

    @MainActor
    static func test16RemoveAndUpdateStyle() throws {
        print("[TestAnnotationEditing] 场景16: remove(at:) 与 updateStyle(at:)")

        let store = AnnotationStore()
        let rect = make(.rect(CGRect(x: 0, y: 0, width: 10, height: 10)), strokeWidth: 2, colorIndex: 0)
        let arrow = make(.arrow(from: CGPoint(x: 0, y: 0), to: CGPoint(x: 10, y: 10)), strokeWidth: 2, colorIndex: 0)
        store.add(rect)
        store.add(arrow)
        try expectEqual(store.annotations.count, 2, "两条标注")

        try expectTrue(!store.remove(at: 5), "越界删除返回 false")
        try expectTrue(!store.remove(at: -1), "负下标返回 false")
        try expectEqual(store.annotations.count, 2, "越界删除不改内容")
        try expectTrue(store.remove(at: 0), "删除第 0 条成功")
        try expectEqual(store.annotations, [arrow], "剩下箭头")
        store.undo()
        try expectEqual(store.annotations, [rect, arrow], "⌘Z 恢复删除")
        store.redo()
        try expectEqual(store.annotations, [arrow], "⌘⇧Z 重做删除")

        // 改颜色：有变化 → true，且可撤销回原色
        try expectTrue(store.updateStyle(at: 0, colorIndex: 2), "改颜色返回 true")
        try expectEqual(store.annotations[0].colorIndex, 2, "颜色已改为 2")
        try expectTrue(!store.updateStyle(at: 0, colorIndex: 2), "同色再改返回 false")
        store.undo()
        try expectEqual(store.annotations[0].colorIndex, 0, "撤销回到原色")

        // 改线宽 + 字号（一次调用压一次栈）
        try expectTrue(store.updateStyle(at: 0, strokeWidth: 5, fontSize: 17), "改线宽字号返回 true")
        try expectEqual(store.annotations[0].strokeWidth, 5, "线宽已改")
        try expectEqual(store.annotations[0].fontSize, 17, "字号已改")
        try expectTrue(!store.updateStyle(at: 0, strokeWidth: 5.004), "0.01pt 内浮点噪声不算变化")
        store.undo()
        try expectEqual(store.annotations[0].strokeWidth, 2, "撤销回到原线宽")
        try expectEqual(store.annotations[0].fontSize, 14, "撤销回到原字号")

        // 只改字号也要生效（文字标注改字号走同一条通道）
        try expectTrue(store.updateStyle(at: 0, fontSize: 21), "只改字号返回 true")
        try expectEqual(store.annotations[0].fontSize, 21, "字号已改 21")
        try expectEqual(store.annotations[0].strokeWidth, 2, "未传的参数保持原值")

        // 预览 + 提交 + 改样式混用：撤销顺序严格后进先出
        let snapshot = store.annotations
        store.previewReplace(at: 0, with: store.annotations[0].offsetBy(dx: 20, dy: 20))
        store.commitMutation(previousAnnotations: snapshot)
        try expectEqual(store.annotations[0].shape, .arrow(from: CGPoint(x: 20, y: 20), to: CGPoint(x: 30, y: 30)), "拖拽结果")
        store.undo()
        try expectEqual(store.annotations[0].shape, .arrow(from: CGPoint(x: 0, y: 0), to: CGPoint(x: 10, y: 10)), "撤销拖拽后几何回退")
        try expectEqual(store.annotations[0].fontSize, 21, "撤销拖拽不影响此前的字号修改")
    }

    // MARK: - 场景 17：聚光灯（`.spotlight`）几何与样式

    @MainActor
    static func test17SpotlightGeometryAndStyle() throws {
        print("[TestAnnotationEditing] 场景17: 聚光灯包围盒 / 拉柄 / 命中 / 缩放 / 样式更新")

        // 包围盒：负尺寸同样归一
        try expectRect(
            AnnotationEditorGeometry.boundingRect(
                for: make(.spotlight(CGRect(x: 300, y: 300, width: -200, height: -150))),
                textSize: nil
            ),
            CGRect(x: 100, y: 150, width: 200, height: 150),
            "聚光灯负尺寸归一"
        )

        // 四角操控柄
        let spotlight = make(.spotlight(CGRect(x: 10, y: 20, width: 30, height: 40)))
        let handles = AnnotationEditorGeometry.handles(for: spotlight)
        try expectEqual(handles.map(\.handle), [.topLeft, .topRight, .bottomLeft, .bottomRight], "聚光灯四角手柄")
        try expectEqual(
            handles.map(\.point),
            [
                CGPoint(x: 10, y: 20),
                CGPoint(x: 40, y: 20),
                CGPoint(x: 10, y: 60),
                CGPoint(x: 40, y: 60)
            ],
            "聚光灯四角坐标"
        )
        try expectEqual(
            AnnotationEditorGeometry.hitTestHandle(at: CGPoint(x: 39, y: 21), for: spotlight),
            .topRight,
            "聚光灯右上角手柄命中"
        )

        // 实体命中：洞口整块可点，外扩 4pt 内仍命中，再远不命中
        try expectTrue(AnnotationEditorGeometry.hitTestBody(at: CGPoint(x: 25, y: 40), for: spotlight), "聚光灯内部命中")
        try expectTrue(AnnotationEditorGeometry.hitTestBody(at: CGPoint(x: 7, y: 40), for: spotlight), "聚光灯外扩 4pt 内命中")
        try expectTrue(!AnnotationEditorGeometry.hitTestBody(at: CGPoint(x: 0, y: 40), for: spotlight), "聚光灯外扩 4pt 外不命中")

        // 与矩形描边重叠：倒序遍历仍按「最上层」优先
        let rect = make(.rect(CGRect(x: 10, y: 20, width: 30, height: 40)))
        let stack: [AnnotationModel] = [rect, spotlight]
        try expectEqual(
            AnnotationEditorGeometry.hitTestBody(at: CGPoint(x: 25, y: 40), in: stack),
            1,
            "聚光灯压在矩形之上时命中聚光灯"
        )
        try expectEqual(
            AnnotationEditorGeometry.hitTestBody(at: CGPoint(x: 25, y: 40), in: [spotlight, rect]),
            0,
            "矩形内部穿透 ⇒ 洞口（实体）仍可点"
        )
        try expectEqual(
            AnnotationEditorGeometry.hitTestBody(at: CGPoint(x: 10, y: 40), in: [spotlight, rect]),
            1,
            "矩形描边叠在聚光灯上时命中矩形（上层优先，不被洞口遮挡）"
        )

        // 变换：`.body` 平移 / 四角缩放 / minSize 保底
        try expectEqual(
            AnnotationEditorGeometry.transformed(spotlight, handle: .body, delta: CGSize(width: 5, height: -5)),
            spotlight.offsetBy(dx: 5, dy: -5),
            "聚光灯 .body 平移等于 offsetBy"
        )
        try expectEqual(
            AnnotationEditorGeometry.transformed(spotlight, handle: .bottomRight, delta: CGSize(width: 10, height: 10)).shape,
            .spotlight(CGRect(x: 10, y: 20, width: 40, height: 50)),
            "聚光灯右下角缩放：左上角锚定"
        )
        try expectEqual(
            AnnotationEditorGeometry.transformed(spotlight, handle: .topLeft, delta: CGSize(width: 5, height: 5)).shape,
            .spotlight(CGRect(x: 15, y: 25, width: 25, height: 35)),
            "聚光灯左上角缩放：右下角锚定"
        )
        try expectEqual(
            AnnotationEditorGeometry.transformed(spotlight, handle: .topLeft, delta: CGSize(width: 26, height: 36)).shape,
            .spotlight(CGRect(x: 32, y: 52, width: 8, height: 8)),
            "聚光灯 minSize 保底 8pt"
        )
        try expectEqual(
            AnnotationEditorGeometry.transformed(
                spotlight, handle: .bottomRight, delta: CGSize(width: 5, height: 5)
            ).redactStyle,
            AnnotationModel.RedactStyle.pixelate,
            "聚光灯缩放不改打码风格字段"
        )

        // offsetBy / scaled 保持样式字段
        let styled = make(
            .spotlight(CGRect(x: 10, y: 20, width: 30, height: 40)),
            spotlightCornerStyle: .sharp,
            spotlightDimOpacity: 0.72
        )
        let scaled = styled.scaled(by: 2)
        try expectEqual(scaled.shape, .spotlight(CGRect(x: 20, y: 40, width: 60, height: 80)), "聚光灯 scaled 几何 ×2")
        try expectEqual(scaled.spotlightCornerStyle, .sharp, "聚光灯 scaled 保留洞口形态")
        try expectApprox(scaled.spotlightDimOpacity, 0.72, "聚光灯 scaled 保留压暗浓度")
        let moved = styled.offsetBy(dx: -10, dy: 5)
        try expectEqual(moved.shape, .spotlight(CGRect(x: 0, y: 25, width: 30, height: 40)), "聚光灯 offsetBy 平移")
        try expectEqual(moved.spotlightCornerStyle, .sharp, "聚光灯 offsetBy 保留洞口形态")

        // 样式更新（二次编辑原地改形态 / 浓度），无变化不污染撤销栈
        let store = AnnotationStore()
        store.add(styled)
        try expectTrue(!store.updateStyle(at: 0, spotlightDimOpacity: 0.7204), "0.001 内浮点噪声不算变化")
        try expectTrue(store.updateStyle(at: 0, spotlightCornerStyle: .rounded), "改洞口形态返回 true")
        try expectEqual(store.annotations[0].spotlightCornerStyle, .rounded, "洞口形态已改圆角")
        try expectTrue(store.updateStyle(at: 0, spotlightDimOpacity: 0.80), "改压暗浓度返回 true")
        try expectApprox(store.annotations[0].spotlightDimOpacity, 0.80, "压暗浓度已改 0.80")
        store.undo()
        try expectApprox(store.annotations[0].spotlightDimOpacity, 0.72, "撤销回到原压暗浓度")
        store.undo()
        try expectEqual(store.annotations[0].spotlightCornerStyle, .sharp, "再次撤销回到直角形态")

        // 马赛克风格互切（像素 ⇄ 模糊）走同一条 updateStyle 通道，且不改几何
        let mosaic = make(.mosaic(CGRect(x: 0, y: 0, width: 20, height: 20)), redactStyle: .pixelate)
        let mosaicStore = AnnotationStore()
        mosaicStore.add(mosaic)
        try expectTrue(mosaicStore.updateStyle(at: 0, redactStyle: .blur), "切换为模糊返回 true")
        try expectEqual(mosaicStore.annotations[0].redactStyle, AnnotationModel.RedactStyle.blur, "风格已切为模糊")
        try expectEqual(mosaicStore.annotations[0].shape, mosaic.shape, "切风格不改几何")
        try expectTrue(!mosaicStore.updateStyle(at: 0, redactStyle: .blur), "同风格再切返回 false")
        try expectTrue(!mosaicStore.updateStyle(at: 0, strokeWidth: 2), "同粗细再改返回 false（切风格后仍不污染撤销栈）")
    }

    // MARK: - 场景 18：M7 新增字段的 Codable 向后兼容

    static func test18CodableBackwardCompatibility() throws {
        print("[TestAnnotationEditing] 场景18: 聚光灯/打码风格的 Codable 向后兼容")

        let spotlight = AnnotationModel(
            shape: .spotlight(CGRect(x: 10, y: 20, width: 30, height: 40)),
            colorIndex: 1,
            strokeWidth: 3,
            spotlightCornerStyle: .sharp,
            spotlightDimOpacity: 0.72
        )
        let data = try JSONEncoder().encode(spotlight)
        let decoded = try JSONDecoder().decode(AnnotationModel.self, from: data)
        try expectEqual(decoded, spotlight, "聚光灯全字段 Codable 往返一致")

        // 模拟 M7 之前写出的旧 annotations.json：剔除三个新增 key
        guard var object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw Failure.message("编码结果不是 JSON 对象")
        }
        object.removeValue(forKey: "redactStyle")
        object.removeValue(forKey: "spotlightCornerStyle")
        object.removeValue(forKey: "spotlightDimOpacity")
        let legacyData = try JSONSerialization.data(withJSONObject: object)
        let legacy = try JSONDecoder().decode(AnnotationModel.self, from: legacyData)
        try expectEqual(legacy.redactStyle, AnnotationModel.RedactStyle.pixelate, "旧存档 redactStyle 默认像素化")
        try expectEqual(legacy.spotlightCornerStyle, .rounded, "旧存档 spotlightCornerStyle 默认圆角")
        try expectApprox(legacy.spotlightDimOpacity, 0.55, "旧存档 spotlightDimOpacity 默认 0.55")
        try expectEqual(legacy.shape, spotlight.shape, "旧存档几何不变")
        try expectEqual(legacy.colorIndex, 1, "旧存档颜色索引不变")
        try expectEqual(legacy.strokeWidth, 3, "旧存档线宽不变")

        // 马赛克 redactStyle 往返 + 未知取值回落像素化（不整体解码失败）
        let blurMosaic = make(.mosaic(CGRect(x: 0, y: 0, width: 20, height: 20)), redactStyle: .blur)
        let blurData = try JSONEncoder().encode(blurMosaic)
        let blurDecoded = try JSONDecoder().decode(AnnotationModel.self, from: blurData)
        try expectEqual(blurDecoded.redactStyle, AnnotationModel.RedactStyle.blur, "马赛克 blur 风格 Codable 往返一致")

        guard var badObject = try JSONSerialization.jsonObject(with: blurData) as? [String: Any] else {
            throw Failure.message("编码结果不是 JSON 对象")
        }
        badObject["redactStyle"] = "not-a-style"
        let badData = try JSONSerialization.data(withJSONObject: badObject)
        let badDecoded = try JSONDecoder().decode(AnnotationModel.self, from: badData)
        try expectEqual(badDecoded.redactStyle, AnnotationModel.RedactStyle.pixelate, "未知风格串回落像素化（不破坏整条解码）")

        // 数组级（真实 annotations.json 形态）编解码
        let list = [blurMosaic, spotlight]
        let listData = try JSONEncoder().encode(list)
        let listDecoded = try JSONDecoder().decode([AnnotationModel].self, from: listData)
        try expectEqual(listDecoded, list, "annotations 数组整体往返一致")
    }

    // MARK: - 场景 19：AnnotationPreferences 越界钳制与 Codable 向后兼容

    static func test19AnnotationPreferencesClampingAndCodable() throws {
        print("[TestAnnotationEditing] 场景19: AnnotationPreferences 钳制与 JSON 往返")

        let def = AnnotationPreferences.default
        try expectEqual(def.colorIndex, 0, "默认颜色索引")
        try expectApprox(def.strokeWidth, 2, "默认线宽")
        try expectApprox(def.textFontSize, 14, "默认字号")
        try expectEqual(def.redactStyle, .pixelate, "默认打码风格")
        try expectEqual(def.spotlightCornerStyle, .rounded, "默认聚光灯形态")
        try expectApprox(def.spotlightDimOpacity, 0.55, "默认聚光灯浓度")
        try expectEqual(AnnotationPreferences.validTextFontSizes, [12, 14, 17, 21], "有效字阶")

        // 越界钳制
        let raw = AnnotationPreferences(
            colorIndex: 99,
            strokeWidth: 25,
            textFontSize: 16,
            redactStyle: .blur,
            spotlightCornerStyle: .sharp,
            spotlightDimOpacity: 0.99
        ).clamped(paletteCount: 5)
        try expectEqual(raw.colorIndex, 4, "colorIndex 上界钳制到 paletteCount - 1")
        try expectApprox(raw.strokeWidth, 12, "strokeWidth 上界钳制 12")
        try expectApprox(raw.textFontSize, 17, "textFontSize 16 贴近 17")
        try expectEqual(raw.redactStyle, .blur, "保留 redactStyle")
        try expectEqual(raw.spotlightCornerStyle, .sharp, "保留 spotlightCornerStyle")
        try expectApprox(raw.spotlightDimOpacity, 0.85, "spotlightDimOpacity 上界钳制 0.85")

        let low = AnnotationPreferences(
            colorIndex: -5,
            strokeWidth: 0.2,
            textFontSize: 13,
            spotlightDimOpacity: 0.1
        ).clamped(paletteCount: 0)
        try expectEqual(low.colorIndex, 0, "负 colorIndex 且 paletteCount=0 钳制 0")
        try expectApprox(low.strokeWidth, 1, "strokeWidth 下界钳制 1")
        try expectApprox(low.textFontSize, 12, "textFontSize 13 贴近 12")
        try expectApprox(low.spotlightDimOpacity, 0.25, "spotlightDimOpacity 下界钳制 0.25")

        let nonFinite = AnnotationPreferences(
            colorIndex: 2,
            strokeWidth: .nan,
            textFontSize: .infinity,
            spotlightDimOpacity: -.infinity
        ).clamped(paletteCount: 5)
        try expectApprox(nonFinite.strokeWidth, 2, "NaN strokeWidth 回落 2")
        try expectApprox(nonFinite.textFontSize, 14, "Inf textFontSize 回落 14")
        try expectApprox(nonFinite.spotlightDimOpacity, 0.55, "-Inf spotlightDimOpacity 回落 0.55")

        // Codable 完整往返 + 缺失字段/未知枚举向后兼容
        let encoded = try JSONEncoder().encode(raw)
        let decoded = try JSONDecoder().decode(AnnotationPreferences.self, from: encoded)
        try expectEqual(decoded, raw, "AnnotationPreferences JSON 往返一致")

        let emptyJSON = Data("{}".utf8)
        let fromEmpty = try JSONDecoder().decode(AnnotationPreferences.self, from: emptyJSON)
        try expectEqual(fromEmpty, .default, "空 JSON 解码回落默认值")

        let partialJSON = Data(#"{"colorIndex":3,"redactStyle":"future-style","spotlightCornerStyle":"unknown"}"#.utf8)
        let fromPartial = try JSONDecoder().decode(AnnotationPreferences.self, from: partialJSON)
        try expectEqual(fromPartial.colorIndex, 3, "部分字段保留已知键")
        try expectEqual(fromPartial.redactStyle, .pixelate, "未知 redactStyle 回落默认")
        try expectEqual(fromPartial.spotlightCornerStyle, .rounded, "未知 spotlightCornerStyle 回落默认")
        try expectApprox(fromPartial.strokeWidth, 2, "缺失 strokeWidth 回落默认")
    }

    // MARK: - 场景 20：AnnotationStore.duplicate 快速复刻（⌘D）

    @MainActor
    static func test20DuplicateAnnotation() throws {
        print("[TestAnnotationEditing] 场景20: AnnotationStore.duplicate 偏移复刻、边界回夹、序号+1、单步撤销")

        let store = AnnotationStore()
        // 1. 普通矩形向右下偏移 (+16, +16)
        let rect = make(.rect(CGRect(x: 40, y: 50, width: 100, height: 60)), strokeWidth: 3, colorIndex: 2)
        store.add(rect)
        store.add(make(.rect(CGRect(x: 10, y: 10, width: 20, height: 20))))
        store.undo() // 制造一条 redo 记录，验证 duplicate 会清空 redo 栈
        try expectTrue(store.canRedo, "复刻前存在 redo")

        let newRectIndex = store.duplicate(at: 0, canvasSize: CGSize(width: 500, height: 500))
        try expectEqual(newRectIndex, 1, "复刻后返回新下标 1")
        try expectTrue(!store.canRedo, "复刻后清空 redo 栈")
        try expectEqual(store.annotations.count, 2, "复刻后共 2 条标注")
        try expectEqual(
            store.annotations[1].shape,
            .rect(CGRect(x: 56, y: 66, width: 100, height: 60)),
            "矩形向右下偏移 (+16, +16)"
        )
        try expectEqual(store.annotations[1].colorIndex, 2, "保留颜色")
        try expectEqual(store.annotations[1].strokeWidth, 3, "保留线宽")

        // 单步 undo() 撤回克隆项
        store.undo()
        try expectEqual(store.annotations, [rect], "undo 单步撤回克隆项")
        store.redo()
        try expectEqual(store.annotations.count, 2, "redo 恢复克隆项")

        // 2. 靠近右下边界时自动回夹不越界且不与原标注重合
        let edgeStore = AnnotationStore()
        let edgeRect = make(.rect(CGRect(x: 175, y: 175, width: 20, height: 20)))
        edgeStore.add(edgeRect)
        let edgeDupIdx = edgeStore.duplicate(at: 0, canvasSize: CGSize(width: 200, height: 200))
        try expectEqual(edgeDupIdx, 1, "贴边矩形复刻成功")
        guard case .rect(let edgeDupBox) = edgeStore.annotations[1].shape else {
            throw Failure.message("期望复刻出矩形")
        }
        try expectTrue(
            edgeDupBox.minX >= 0 && edgeDupBox.maxX <= 200 && edgeDupBox.minY >= 0 && edgeDupBox.maxY <= 200,
            "回夹后完整留在 [0, 200]×[0, 200] 画布内（实际 \(edgeDupBox)）"
        )
        try expectTrue(edgeDupBox != CGRect(x: 175, y: 175, width: 20, height: 20), "回夹后不与原标注重合")
        try expectRect(edgeDupBox, CGRect(x: 159, y: 159, width: 20, height: 20), "右下贴边自动回退向左上 (-16, -16)")

        // 宽度接近画布时，一侧贴边也能通过另一侧偏移避免重合
        let wideStore = AnnotationStore()
        wideStore.add(make(.rect(CGRect(x: 10, y: 10, width: 190, height: 20))))
        let wideDupIdx = wideStore.duplicate(at: 0, canvasSize: CGSize(width: 200, height: 200))
        try expectEqual(wideDupIdx, 1, "宽矩形复刻成功")
        guard case .rect(let wideBox) = wideStore.annotations[1].shape else {
            throw Failure.message("期望宽矩形")
        }
        try expectTrue(wideBox.minX >= 0 && wideBox.maxX <= 200, "宽矩形 X 不越界")
        try expectTrue(wideBox != CGRect(x: 10, y: 10, width: 190, height: 20), "宽矩形不与原标注重合")

        // canvasSize <= 0 时不做边界回夹，原样应用 offset
        let unClampedStore = AnnotationStore()
        unClampedStore.add(edgeRect)
        _ = unClampedStore.duplicate(at: 0, canvasSize: .zero)
        try expectEqual(
            unClampedStore.annotations[1].shape,
            .rect(CGRect(x: 191, y: 191, width: 20, height: 20)),
            "canvasSize 为 0 时原样偏移不回夹"
        )

        // 3. .sequence 序号自动取 max + 1
        let seqStore = AnnotationStore()
        seqStore.add(make(.sequence(anchor: CGPoint(x: 40, y: 40)), index: 1))
        seqStore.add(make(.sequence(anchor: CGPoint(x: 90, y: 40)), index: 2))
        let seqDupIdx = seqStore.duplicate(at: 0, canvasSize: CGSize(width: 300, height: 300))
        try expectEqual(seqDupIdx, 2, "序号复刻返回下标 2")
        try expectEqual(seqStore.annotations[2].index, 3, "序号复刻自动取当前最大序号 + 1 (=3)")
        try expectEqual(seqStore.annotations[2].shape, .sequence(anchor: CGPoint(x: 56, y: 56)), "序号同步偏移")
        seqStore.undo()
        try expectEqual(seqStore.annotations.count, 2, "undo 单步撤回序号复刻")

        // 4. 不存在/越界下标返回 nil 且不污染撤销栈
        try expectTrue(seqStore.duplicate(at: -1, canvasSize: CGSize(width: 300, height: 300)) == nil, "负下标返回 nil")
        try expectTrue(seqStore.duplicate(at: 99, canvasSize: CGSize(width: 300, height: 300)) == nil, "越界下标返回 nil")
        try expectEqual(seqStore.annotations.count, 2, "越界复刻不新增标注")
    }

    // MARK: - 场景 21：画图工具激活时聚光灯/马赛克仅命中边框（solidShapesBorderOnly）

    static func test21SolidShapesBorderOnlyHitTest() throws {
        print("[TestAnnotationEditing] 场景21: solidShapesBorderOnly 双口径命中（聚光灯/马赛克边框命中与内部穿透）")

        // 1. 大尺寸聚光灯 (200×120)：中心点默认命中、borderOnly 穿透，四边均命中
        let spotlight = make(.spotlight(CGRect(x: 100, y: 100, width: 200, height: 120)), strokeWidth: 2)
        let spotlightCenter = CGPoint(x: 200, y: 160)
        try expectTrue(
            AnnotationEditorGeometry.hitTestBody(at: spotlightCenter, for: spotlight),
            "大聚光灯默认口径中心点命中"
        )
        try expectTrue(
            !AnnotationEditorGeometry.hitTestBody(at: spotlightCenter, for: spotlight, solidShapesBorderOnly: true),
            "大聚光灯 borderOnly 中心点穿透"
        )
        try expectTrue(
            AnnotationEditorGeometry.hitTestBody(at: CGPoint(x: 100, y: 160), for: spotlight, solidShapesBorderOnly: true),
            "大聚光灯 borderOnly 左边框命中"
        )
        try expectTrue(
            AnnotationEditorGeometry.hitTestBody(at: CGPoint(x: 300, y: 160), for: spotlight, solidShapesBorderOnly: true),
            "大聚光灯 borderOnly 右边框命中"
        )
        try expectTrue(
            AnnotationEditorGeometry.hitTestBody(at: CGPoint(x: 200, y: 100), for: spotlight, solidShapesBorderOnly: true),
            "大聚光灯 borderOnly 上边框命中"
        )
        try expectTrue(
            AnnotationEditorGeometry.hitTestBody(at: CGPoint(x: 200, y: 220), for: spotlight, solidShapesBorderOnly: true),
            "大聚光灯 borderOnly 下边框命中"
        )

        // 2. 大尺寸马赛克 (160×100)：中心点默认命中、borderOnly 穿透，四边均命中
        let mosaic = make(.mosaic(CGRect(x: 50, y: 50, width: 160, height: 100)), strokeWidth: 2)
        let mosaicCenter = CGPoint(x: 130, y: 100)
        try expectTrue(
            AnnotationEditorGeometry.hitTestBody(at: mosaicCenter, for: mosaic, solidShapesBorderOnly: false),
            "大马赛克默认口径中心点命中"
        )
        try expectTrue(
            !AnnotationEditorGeometry.hitTestBody(at: mosaicCenter, for: mosaic, solidShapesBorderOnly: true),
            "大马赛克 borderOnly 中心点穿透"
        )
        try expectTrue(
            AnnotationEditorGeometry.hitTestBody(at: CGPoint(x: 50, y: 100), for: mosaic, solidShapesBorderOnly: true),
            "大马赛克 borderOnly 左边框命中"
        )
        try expectTrue(
            AnnotationEditorGeometry.hitTestBody(at: CGPoint(x: 210, y: 100), for: mosaic, solidShapesBorderOnly: true),
            "大马赛克 borderOnly 右边框命中"
        )
        try expectTrue(
            AnnotationEditorGeometry.hitTestBody(at: CGPoint(x: 130, y: 50), for: mosaic, solidShapesBorderOnly: true),
            "大马赛克 borderOnly 上边框命中"
        )
        try expectTrue(
            AnnotationEditorGeometry.hitTestBody(at: CGPoint(x: 130, y: 150), for: mosaic, solidShapesBorderOnly: true),
            "大马赛克 borderOnly 下边框命中"
        )

        // 3. 小尺寸马赛克 (48×14，典型单行自动脱敏块)：borderOnly 下内缩塌陷保护，中心点仍可命中
        let tinyMosaic = make(.mosaic(CGRect(x: 400, y: 400, width: 48, height: 14)), strokeWidth: 2)
        try expectTrue(
            AnnotationEditorGeometry.hitTestBody(at: CGPoint(x: 424, y: 407), for: tinyMosaic, solidShapesBorderOnly: true),
            "小马赛克 borderOnly 内缩塌陷后中心点仍命中"
        )
        try expectTrue(
            !AnnotationEditorGeometry.hitTestBody(at: CGPoint(x: 424, y: 430), for: tinyMosaic, solidShapesBorderOnly: true),
            "小马赛克 borderOnly 远处不命中"
        )

        // 4. 叠放场景：大聚光灯上方叠放一条箭头
        let arrow = make(.arrow(from: CGPoint(x: 140, y: 180), to: CGPoint(x: 260, y: 180)), strokeWidth: 3)
        let stack = [spotlight, arrow]
        try expectTrue(
            AnnotationEditorGeometry.hitTestBody(at: CGPoint(x: 200, y: 130), in: stack, solidShapesBorderOnly: true) == nil,
            "borderOnly 下点在聚光灯亮区空白处返回 nil（可自由叠画新图）"
        )
        try expectEqual(
            AnnotationEditorGeometry.hitTestBody(at: CGPoint(x: 200, y: 180), in: stack, solidShapesBorderOnly: true),
            1,
            "borderOnly 下点在箭头线上命中箭头下标"
        )
        try expectEqual(
            AnnotationEditorGeometry.hitTestBody(at: CGPoint(x: 100, y: 160), in: stack, solidShapesBorderOnly: true),
            0,
            "borderOnly 下点在聚光灯边框上命中聚光灯下标"
        )
    }

    // MARK: - 场景 22：标尺（.ruler）几何、手柄、拖拽、缩放、撤销与读数格式化

    @MainActor
    static func test22RulerGeometryAndLabel() throws {
        print("[TestAnnotationEditing] 场景22: .ruler 几何编辑、Store 撤销与 formattedRulerLabel")

        let ruler = make(
            .ruler(from: CGPoint(x: 100, y: 200), to: CGPoint(x: 124, y: 200)),
            strokeWidth: 2,
            rulerShowPixels: false
        )

        // 1. 包围盒（含反向拖拽归一）
        try expectRect(
            AnnotationEditorGeometry.boundingRect(for: ruler, textSize: nil),
            CGRect(x: 100, y: 200, width: 24, height: 0),
            "水平标尺包围盒"
        )
        let reversedRuler = make(.ruler(from: CGPoint(x: 300, y: 240), to: CGPoint(x: 200, y: 140)))
        try expectRect(
            AnnotationEditorGeometry.boundingRect(for: reversedRuler, textSize: nil),
            CGRect(x: 200, y: 140, width: 100, height: 100),
            "反向标尺包围盒归一"
        )

        // 2. 双端点手柄布局与命中
        let handles = AnnotationEditorGeometry.handles(for: ruler)
        try expectEqual(handles.map(\.handle), [.start, .end], "标尺双端点手柄")
        try expectEqual(handles.map(\.point), [CGPoint(x: 100, y: 200), CGPoint(x: 124, y: 200)], "标尺手柄坐标")
        try expectEqual(
            AnnotationEditorGeometry.hitTestHandle(at: CGPoint(x: 102, y: 202), for: ruler),
            .start,
            "命中标尺起点手柄"
        )
        try expectEqual(
            AnnotationEditorGeometry.hitTestHandle(at: CGPoint(x: 125, y: 199), for: ruler),
            .end,
            "命中标尺终点手柄"
        )

        // 3. 本体线段命中（含 >= 10pt 容差）
        try expectTrue(
            AnnotationEditorGeometry.hitTestBody(at: CGPoint(x: 112, y: 209), for: ruler),
            "标尺 9pt 偏移仍在 10pt 容差内命中"
        )
        try expectTrue(
            !AnnotationEditorGeometry.hitTestBody(at: CGPoint(x: 112, y: 220), for: ruler),
            "标尺 20pt 偏移不命中"
        )

        // 4. .start / .end / .body 拖拽变换
        let movedStart = AnnotationEditorGeometry.transformed(
            ruler, handle: .start, delta: CGSize(width: -10, height: 5)
        )
        try expectEqual(
            movedStart.shape,
            .ruler(from: CGPoint(x: 90, y: 205), to: CGPoint(x: 124, y: 200)),
            "标尺拖动起点"
        )
        let movedEnd = AnnotationEditorGeometry.transformed(
            ruler, handle: .end, delta: CGSize(width: 16, height: 0)
        )
        try expectEqual(
            movedEnd.shape,
            .ruler(from: CGPoint(x: 100, y: 200), to: CGPoint(x: 140, y: 200)),
            "标尺拖动终点"
        )
        let movedBody = AnnotationEditorGeometry.transformed(
            ruler, handle: .body, delta: CGSize(width: 10, height: -20)
        )
        try expectEqual(
            movedBody.shape,
            .ruler(from: CGPoint(x: 110, y: 180), to: CGPoint(x: 134, y: 180)),
            "标尺整体平移"
        )

        // 5. offsetBy / scaled / approximateBoundingRect
        let pxRuler = make(
            .ruler(from: CGPoint(x: 10, y: 20), to: CGPoint(x: 40, y: 60)),
            rulerShowPixels: true
        )
        let shifted = pxRuler.offsetBy(dx: 5, dy: -5)
        try expectEqual(shifted.shape, .ruler(from: CGPoint(x: 15, y: 15), to: CGPoint(x: 45, y: 55)), "标尺 offsetBy")
        try expectTrue(shifted.rulerShowPixels, "标尺 offsetBy 保留 rulerShowPixels")
        let scaled = pxRuler.scaled(by: 2)
        try expectEqual(scaled.shape, .ruler(from: CGPoint(x: 20, y: 40), to: CGPoint(x: 80, y: 120)), "标尺 scaled")
        try expectTrue(scaled.rulerShowPixels, "标尺 scaled 保留 rulerShowPixels")
        try expectRect(
            pxRuler.approximateBoundingRect(),
            CGRect(x: 10, y: 20, width: 30, height: 40),
            "标尺 approximateBoundingRect"
        )

        // 6. AnnotationStore 预览 + 单步撤销/重做
        let store = AnnotationStore()
        store.add(ruler)
        let snapshot = store.annotations
        store.previewReplace(at: 0, with: movedEnd)
        store.commitMutation(previousAnnotations: snapshot)
        try expectEqual(
            store.annotations[0].shape,
            .ruler(from: CGPoint(x: 100, y: 200), to: CGPoint(x: 140, y: 200)),
            "Store 提交标尺终点拖拽"
        )
        store.undo()
        try expectEqual(store.annotations[0].shape, ruler.shape, "Store undo 恢复标尺")
        store.redo()
        try expectEqual(store.annotations[0].shape, movedEnd.shape, "Store redo 重做标尺")

        // 7. formattedRulerLabel（pt 与 px）
        try expectEqual(
            AnnotationModel.formattedRulerLabel(
                from: CGPoint(x: 360, y: 200),
                to: CGPoint(x: 384, y: 200),
                scale: 2.0,
                showPixels: false
            ),
            "24pt",
            "标尺 pt 读数"
        )
        try expectEqual(
            AnnotationModel.formattedRulerLabel(
                from: CGPoint(x: 360, y: 200),
                to: CGPoint(x: 384, y: 200),
                scale: 2.0,
                showPixels: true
            ),
            "48px",
            "标尺 Retina 2x px 读数"
        )
        try expectEqual(
            AnnotationModel.formattedRulerLabel(
                from: CGPoint(x: 10, y: 10),
                to: CGPoint(x: 10, y: 10),
                scale: 0.5,
                showPixels: true
            ),
            "1px",
            "标尺零长度保底 1px"
        )
    }

    // MARK: - 场景 23：标尺 Codable 往返与旧版 annotations.json 向后兼容

    static func test23RulerCodableBackwardCompatibility() throws {
        print("[TestAnnotationEditing] 场景23: 旧版 annotations.json 兼容与 .ruler Codable 往返")

        // 1. 构造完整新版 .ruler + 其它标注，验证编码解码 1:1 往返
        let rulerPt = make(.ruler(from: CGPoint(x: 10, y: 20), to: CGPoint(x: 110, y: 20)), rulerShowPixels: false)
        let rulerPx = make(.ruler(from: CGPoint(x: 50, y: 80), to: CGPoint(x: 50, y: 160)), rulerShowPixels: true)
        let list = [rulerPt, rulerPx]
        let listData = try JSONEncoder().encode(list)
        let decodedList = try JSONDecoder().decode([AnnotationModel].self, from: listData)
        try expectEqual(decodedList, list, "新版 .ruler 数组 Codable 往返一致")

        // 2. 模拟旧版 annotations.json（无 rulerShowPixels、无 .ruler）
        let legacyRect = AnnotationModel(
            shape: .rect(CGRect(x: 12, y: 24, width: 120, height: 60)),
            colorIndex: 1,
            strokeWidth: 3
        )
        let legacyEncoded = try JSONEncoder().encode([legacyRect])
        guard var rawArray = try JSONSerialization.jsonObject(with: legacyEncoded) as? [[String: Any]],
              var firstObj = rawArray.first else {
            throw Failure.message("旧版 JSON 构造失败")
        }
        firstObj.removeValue(forKey: "rulerShowPixels")
        firstObj.removeValue(forKey: "redactStyle")
        firstObj.removeValue(forKey: "spotlightCornerStyle")
        firstObj.removeValue(forKey: "spotlightDimOpacity")
        rawArray[0] = firstObj
        let legacyData = try JSONSerialization.data(withJSONObject: rawArray)

        let decodedLegacy = try JSONDecoder().decode([AnnotationModel].self, from: legacyData)
        try expectEqual(decodedLegacy.count, 1, "旧版 annotations.json 成功解码 1 条")
        try expectTrue(!decodedLegacy[0].rulerShowPixels, "旧版存档缺失 rulerShowPixels 默认回落 false")
        try expectEqual(decodedLegacy[0].shape, legacyRect.shape, "旧版几何无损还原")
    }

    // MARK: - 场景 24：AnnotationManifestFormatter 结构化语义清单与 480 字符硬控

    static func test24AnnotationManifestFormatter() throws {
        print("[TestAnnotationEditing] 场景24: AnnotationManifestFormatter 聚类与长度硬控")

        let canvas = CGSize(width: 1440, height: 900)

        // 1. 空标注返回 nil
        try expectTrue(
            AnnotationManifestFormatter.format(
                annotations: [],
                canvasSize: canvas,
                sourceApp: "Chrome",
                windowTitle: "localhost:3000"
            ) == nil,
            "空标注返回 nil"
        )

        // 2. 序号 + 矩形 + 文字 + 箭头 + 标尺 + 马赛克空间聚类合并
        let seq1 = make(.sequence(anchor: CGPoint(x: 108, y: 52)), index: 1)
        let rect1 = make(.rect(CGRect(x: 120, y: 48, width: 240, height: 44)))
        let text1 = make(.text(anchor: CGPoint(x: 128, y: 110)), text: "右侧 padding 偏大")

        let seq2 = make(.sequence(anchor: CGPoint(x: 690, y: 126)), index: 2)
        let arrow2 = make(.arrow(from: CGPoint(x: 620, y: 170), to: CGPoint(x: 680, y: 120)))
        let text2 = make(.text(anchor: CGPoint(x: 625, y: 185)), text: "移除按钮")

        let standaloneRuler = make(
            .ruler(from: CGPoint(x: 360, y: 500), to: CGPoint(x: 384, y: 500)),
            rulerShowPixels: false
        )
        let mosaic1 = make(.mosaic(CGRect(x: 900, y: 700, width: 120, height: 40)))
        let mosaic2 = make(.mosaic(CGRect(x: 900, y: 760, width: 100, height: 32)))

        let manifest = AnnotationManifestFormatter.format(
            annotations: [seq2, arrow2, text2, seq1, rect1, text1, standaloneRuler, mosaic1, mosaic2],
            canvasSize: canvas,
            sourceApp: "Chrome",
            windowTitle: "localhost:3000",
            scale: 2.0
        )
        guard let manifest else {
            throw Failure.message("有效标注不应返回 nil")
        }
        try expectTrue(manifest.contains("[来源: Chrome · localhost:3000 · 1440×900]"), "包含来源上下文头")
        try expectTrue(manifest.contains("#1 [矩形 (120,48 240×44)]：\"右侧 padding 偏大\""), "序号 #1 聚合并升序排前")
        try expectTrue(manifest.contains("#2 [箭头 -> (680,120)]：\"移除按钮\""), "序号 #2 聚类箭头与文字")
        try expectTrue(manifest.contains("[标尺 24pt]：(360,500 → 384,500)"), "独立标尺格式正确")
        try expectTrue(manifest.contains("[已打码脱敏 2 处]"), "马赛克合并为 1 条脱敏汇总")
        try expectTrue(manifest.count <= AnnotationManifestFormatter.maxCharacters, "常规清单不超过 480 字符")

        // 3. 大量标注（25 条）严格 <= 480 字符，并带收尾提示
        var dense: [AnnotationModel] = []
        for i in 0..<25 {
            let y = CGFloat(40 + i * 32)
            dense.append(make(.rect(CGRect(x: 80, y: y, width: 320, height: 28))))
        }
        let denseManifest = AnnotationManifestFormatter.format(
            annotations: dense,
            canvasSize: canvas,
            sourceApp: "Safari",
            windowTitle: "Dashboard"
        )
        guard let denseManifest else {
            throw Failure.message("25 条标注清单不应返回 nil")
        }
        try expectTrue(
            denseManifest.count <= AnnotationManifestFormatter.maxCharacters,
            "25 条标注输出严格 <= 480 字符（实际 \(denseManifest.count)）"
        )
        try expectTrue(denseManifest.contains("… 另有 "), "超限清单包含优雅截断尾注")
        try expectTrue(denseManifest.contains("处标注"), "超限清单尾注格式完整")
    }

    // MARK: - 场景 25：局部 OCR 裁剪框、regionOCR 清单融合与 extractAnnotationText

    static func test25RegionOCRCropManifestAndExtractAnnotationText() throws {
        print("[TestAnnotationEditing] 场景25: ocrCropRectInPixels / hasMosaicRedaction / regionOCR 清单 / extractAnnotationText")

        let canvas = CGSize(width: 1000, height: 500)
        let imgW = 2000
        let imgH = 1000

        // 1. ocrCropRectInPixels 支持的形状与边界
        let rectAnn = make(.rect(CGRect(x: 100, y: 50, width: 200, height: 100)))
        let rectCrop = AnnotationManifestFormatter.ocrCropRectInPixels(
            for: rectAnn,
            canvasSize: canvas,
            imageWidth: imgW,
            imageHeight: imgH,
            paddingPx: 4
        )
        try expectEqual(rectCrop, CGRect(x: 196, y: 96, width: 408, height: 208), "rect 2x 缩放+4px padding")

        let ellipseAnn = make(.ellipse(center: CGPoint(x: 300, y: 200), radiusX: 50, radiusY: 25))
        let ellipseCrop = AnnotationManifestFormatter.ocrCropRectInPixels(
            for: ellipseAnn,
            canvasSize: canvas,
            imageWidth: imgW,
            imageHeight: imgH,
            paddingPx: 0
        )
        try expectEqual(ellipseCrop, CGRect(x: 500, y: 350, width: 200, height: 100), "ellipse 外接矩形像素裁剪框")

        let spotlightAnn = make(.spotlight(CGRect(x: -10, y: -10, width: 60, height: 40)))
        let spotlightCrop = AnnotationManifestFormatter.ocrCropRectInPixels(
            for: spotlightAnn,
            canvasSize: canvas,
            imageWidth: imgW,
            imageHeight: imgH,
            paddingPx: 4
        )
        try expectEqual(spotlightCrop, CGRect(x: 0, y: 0, width: 104, height: 64), "spotlight 越界钳制到图像边界")

        let highlightAnn = make(.highlight(from: CGPoint(x: 400, y: 250), to: CGPoint(x: 500, y: 250)), strokeWidth: 6)
        let highlightCrop = AnnotationManifestFormatter.ocrCropRectInPixels(
            for: highlightAnn,
            canvasSize: canvas,
            imageWidth: imgW,
            imageHeight: imgH,
            paddingPx: 4
        )
        // expand = max(6*3, 14) = 18pt => x:[382,518], y:[232,268] => px x:[764,1036], y:[464,536] +/- 4 => x:760,y:460,w:280,h:80
        try expectEqual(highlightCrop, CGRect(x: 760, y: 460, width: 280, height: 80), "highlight 线段按线宽外扩裁剪")

        // 禁止 OCR 的形状与极小/非法输入返回 nil
        let forbiddenShapes: [AnnotationModel] = [
            make(.mosaic(CGRect(x: 10, y: 10, width: 100, height: 100))),
            make(.text(anchor: CGPoint(x: 10, y: 10)), text: "hello"),
            make(.sequence(anchor: CGPoint(x: 10, y: 10)), index: 1),
            make(.arrow(from: CGPoint(x: 10, y: 10), to: CGPoint(x: 80, y: 80))),
            make(.ruler(from: CGPoint(x: 10, y: 10), to: CGPoint(x: 80, y: 10))),
        ]
        for ann in forbiddenShapes {
            try expectTrue(
                AnnotationManifestFormatter.ocrCropRectInPixels(
                    for: ann,
                    canvasSize: canvas,
                    imageWidth: imgW,
                    imageHeight: imgH
                ) == nil,
                "\(ann.shape) 绝不返回 OCR 裁剪框"
            )
        }
        let tinyRect = make(.rect(CGRect(x: 10, y: 10, width: 1, height: 1)))
        try expectTrue(
            AnnotationManifestFormatter.ocrCropRectInPixels(
                for: tinyRect,
                canvasSize: canvas,
                imageWidth: 1000,
                imageHeight: 500,
                paddingPx: 0
            ) == nil,
            "小于 8x8 px 的裁剪框返回 nil"
        )
        try expectTrue(
            AnnotationManifestFormatter.ocrCropRectInPixels(
                for: rectAnn,
                canvasSize: .zero,
                imageWidth: imgW,
                imageHeight: imgH
            ) == nil,
            "零画布返回 nil"
        )

        // 2. hasMosaicRedaction
        try expectTrue(AnnotationManifestFormatter.hasMosaicRedaction(in: [rectAnn, forbiddenShapes[0]]), "含马赛克返回 true")
        try expectTrue(!AnnotationManifestFormatter.hasMosaicRedaction(in: [rectAnn, ellipseAnn]), "无马赛克返回 false")

        // 3. format(..., regionOCRByIndex:, maxCharacters:)
        let seq1 = make(.sequence(anchor: CGPoint(x: 100, y: 50)), index: 1)
        let clusteredRect = make(.rect(CGRect(x: 110, y: 45, width: 120, height: 40)))
        let standaloneEllipse = make(.ellipse(center: CGPoint(x: 800, y: 400), radiusX: 60, radiusY: 30))
        let standaloneText = make(.text(anchor: CGPoint(x: 500, y: 400)), text: "检查状态码")
        let annotations = [seq1, clusteredRect, standaloneEllipse, standaloneText]
        let regionOCR: [Int: String] = [
            1: "保存按钮",
            2: "HTTP 502 Bad Gateway",
        ]

        let manifestWithOCR = AnnotationManifestFormatter.format(
            annotations: annotations,
            canvasSize: canvas,
            regionOCRByIndex: regionOCR
        )
        guard let manifestWithOCR else {
            throw Failure.message("带 regionOCR 的清单不应返回 nil")
        }
        try expectTrue(manifestWithOCR.contains("- #1 [矩形 (110,45 120×40)]：\"保存按钮\""), "聚类矩形附带框内 OCR")
        try expectTrue(manifestWithOCR.contains("- [椭圆 (740,370 120×60)]：\"HTTP 502 Bad Gateway\""), "独立椭圆附带框内 OCR")

        // 重复字符串不重复拼入同一聚类
        let seq2 = make(.sequence(anchor: CGPoint(x: 100, y: 50)), index: 1)
        let rectA = make(.rect(CGRect(x: 110, y: 45, width: 120, height: 40)))
        let rectB = make(.rect(CGRect(x: 115, y: 50, width: 120, height: 40)))
        let dedupManifest = AnnotationManifestFormatter.format(
            annotations: [seq2, rectA, rectB],
            canvasSize: canvas,
            regionOCRByIndex: [1: "相同文案", 2: "相同文案"]
        )
        try expectTrue(
            dedupManifest?.contains("\"相同文案\"") == true && dedupManifest?.contains("相同文案；相同文案") == false,
            "同一聚类中不重复拼接相同 OCR 文本"
        )

        // 增大 maxCharacters 允许更长单条文案（textMaxLength = 200）
        let longText = String(repeating: "A", count: 120)
        let longManifest = AnnotationManifestFormatter.format(
            annotations: [make(.text(anchor: CGPoint(x: 10, y: 10)), text: longText)],
            canvasSize: canvas,
            maxCharacters: 800
        )
        try expectTrue(longManifest?.contains(longText) == true, "maxCharacters > 480 时单条文本不按 72 截断")

        // 4. extractAnnotationText
        let extracted = AnnotationManifestFormatter.extractAnnotationText(
            annotations: [
                seq1,
                clusteredRect,
                standaloneEllipse,
                make(.spotlight(CGRect(x: 600, y: 100, width: 100, height: 50))),
                make(.highlight(from: CGPoint(x: 600, y: 300), to: CGPoint(x: 700, y: 300))),
                standaloneText,
                make(.text(anchor: CGPoint(x: 500, y: 440)), text: "检查状态码"),
                forbiddenShapes[0], // mosaic ignored
            ],
            canvasSize: canvas,
            regionOCRByIndex: [
                1: "保存按钮",
                2: "HTTP 502",
                3: "核心指标",
                4: "关键报错",
            ]
        )
        try expectEqual(
            extracted,
            "#1 [矩形] 保存按钮\n[椭圆] HTTP 502\n[聚光灯] 核心指标\n[高亮] 关键报错\n检查状态码",
            "extractAnnotationText 按序号前缀、形状标签提取并按顺序去重"
        )

        let truncatedExtracted = AnnotationManifestFormatter.extractAnnotationText(
            annotations: [make(.text(anchor: CGPoint(x: 10, y: 10)), text: "1234567890")],
            canvasSize: canvas,
            maxCharacters: 6
        )
        try expectEqual(truncatedExtracted, "12345…", "extractAnnotationText 超长截断带省略号")

        try expectTrue(
            AnnotationManifestFormatter.extractAnnotationText(
                annotations: [forbiddenShapes[0], forbiddenShapes[3]],
                canvasSize: canvas
            ) == nil,
            "无文字且无 regionOCR 时返回 nil"
        )
    }

    // MARK: - 工具

    enum Failure: Error {
        case message(String)
    }

    static func make(
        _ shape: AnnotationModel.Shape,
        strokeWidth: CGFloat = 2,
        text: String? = nil,
        index: Int? = nil,
        fontSize: CGFloat = 14,
        colorIndex: Int = 0,
        redactStyle: AnnotationModel.RedactStyle = .pixelate,
        spotlightCornerStyle: AnnotationModel.SpotlightCornerStyle = .rounded,
        spotlightDimOpacity: CGFloat = 0.55,
        rulerShowPixels: Bool = false
    ) -> AnnotationModel {
        AnnotationModel(
            shape: shape,
            colorIndex: colorIndex,
            strokeWidth: strokeWidth,
            text: text,
            index: index,
            fontSize: fontSize,
            redactStyle: redactStyle,
            spotlightCornerStyle: spotlightCornerStyle,
            spotlightDimOpacity: spotlightDimOpacity,
            rulerShowPixels: rulerShowPixels
        )
    }

    static func expectTrue(_ condition: Bool, _ label: String) throws {
        guard condition else { throw Failure.message("\(label)：期望 true，实际 false") }
    }

    static func expectEqual<T: Equatable>(_ actual: T, _ expected: T, _ label: String) throws {
        guard actual == expected else { throw Failure.message("\(label)：期望 \(expected)，实际 \(actual)") }
    }

    static func expectApprox(_ actual: CGFloat, _ expected: CGFloat, _ label: String, accuracy: CGFloat = 0.001) throws {
        guard abs(actual - expected) <= accuracy else {
            throw Failure.message("\(label)：期望 \(expected)（±\(accuracy)），实际 \(actual)")
        }
    }

    static func expectPoint(_ actual: CGPoint, _ expected: CGPoint, _ label: String, accuracy: CGFloat = 0.001) throws {
        guard abs(actual.x - expected.x) <= accuracy, abs(actual.y - expected.y) <= accuracy else {
            throw Failure.message("\(label)：期望 \(expected)，实际 \(actual)")
        }
    }

    static func expectRect(_ actual: CGRect, _ expected: CGRect, _ label: String, accuracy: CGFloat = 0.001) throws {
        guard abs(actual.minX - expected.minX) <= accuracy,
              abs(actual.minY - expected.minY) <= accuracy,
              abs(actual.width - expected.width) <= accuracy,
              abs(actual.height - expected.height) <= accuracy else {
            throw Failure.message("\(label)：期望 \(expected)，实际 \(actual)")
        }
    }
}
