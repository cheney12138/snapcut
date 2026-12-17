import CoreGraphics
import Foundation

/// 像素标尺探测引擎单元测试（纯 Core，零 AppKit / Vision 依赖）。
/// 由 scripts/test-pixel-ruler.sh 编译运行。
@main
struct TestPixelRulerMain {
    static let screenWidth = 1440
    static let screenHeight = 900

    static func main() {
        do {
            try test1ExactButtonGapHorizontalAndVertical()
            try test2HalfPointHairlineViaMinAndMaxLuma()
            try test3FlatAndGentleGradientAntiFalsePositive()
            try test4BoundsEmptyAndMaxRayDistanceSafety()
            try test5AxisSnappedLine()
            try test6SubtleE5E7EBTableGridLock()
            try test7TextInsideTableCellDoesNotBreakLock()
            try test8NativeRetinaSubPixelRefinement()
            try test9SubtleCardBorderVsSmoothGradient()
            print("[TestPixelRuler] ALL PASS ✅")
        } catch {
            print("[TestPixelRuler] FAILED ❌: \(error)")
            exit(1)
        }
    }

    // MARK: - 场景 1：两个高对比按钮之间精确 16pt 水平间距与 24pt 垂直间距，primary 优先更紧凑轴

    static func test1ExactButtonGapHorizontalAndVertical() throws {
        print("[TestPixelRuler] 场景1: 16pt 水平间距 + 24pt 垂直间距 0pt 精度与 primary 择优")

        var canvas = Canvas(width: screenWidth, height: screenHeight, bg: 250)
        // 水平方向：左按钮 x = 20...99，空白缝隙 x = 100...115 (16pt)，右按钮 x = 116...219
        canvas.fillRect(x0: 20, y0: 176, x1: 100, y1: 200, luma: 40)
        canvas.fillRect(x0: 116, y0: 176, x1: 220, y1: 200, luma: 40)
        // 垂直方向：上按钮 y = 130...175，空白缝隙 y = 176...199 (24pt)，下按钮 y = 200...240
        canvas.fillRect(x0: 100, y0: 130, x1: 116, y1: 176, luma: 50)
        canvas.fillRect(x0: 100, y0: 200, x1: 116, y1: 240, luma: 50)

        let image = canvas.image()
        let result = PixelRulerProbe.probe(at: CGPoint(x: 108.2, y: 187.6), in: image)
        guard let probe = result else {
            throw Failure.message("期望返回探测结果，实际 nil")
        }

        try expectEqual(probe.anchor, CGPoint(x: 108, y: 188), "锚点四舍五入")

        guard let h = probe.horizontal else {
            throw Failure.message("期望 horizontal 非 nil")
        }
        try expectEqual(h.axis, .horizontal, "水平轴类型")
        try expectEqual(h.lengthPt, 16, "水平间距精确 16pt")
        try expectEqual(h.from, CGPoint(x: 100, y: 188), "水平左边界 x=100")
        try expectEqual(h.to, CGPoint(x: 116, y: 188), "水平右边界 x=116")

        guard let v = probe.vertical else {
            throw Failure.message("期望 vertical 非 nil")
        }
        try expectEqual(v.axis, .vertical, "垂直轴类型")
        try expectEqual(v.lengthPt, 24, "垂直间距精确 24pt")
        try expectEqual(v.from, CGPoint(x: 108, y: 176), "垂直上边界 y=176")
        try expectEqual(v.to, CGPoint(x: 108, y: 200), "垂直下边界 y=200")

        // primary 应选择更紧凑的 16pt 水平线段
        try expectEqual(probe.primary, h, "primary 选择较短的 16pt 水平轴")

        // 单轴存在场景（仅垂直两块按钮）
        var vOnlyCanvas = Canvas(width: 400, height: 400, bg: 255)
        vOnlyCanvas.fillRect(x0: 150, y0: 60, x1: 250, y1: 100, luma: 30)
        vOnlyCanvas.fillRect(x0: 150, y0: 124, x1: 250, y1: 164, luma: 30)
        let vOnly = PixelRulerProbe.probe(at: CGPoint(x: 200, y: 112), in: vOnlyCanvas.image())
        guard let vOnlyResult = vOnly else {
            throw Failure.message("单轴垂直探测不应返回 nil")
        }
        try expectTrue(vOnlyResult.horizontal == nil, "仅垂直有边界时 horizontal 应为 nil")
        try expectEqual(vOnlyResult.vertical?.lengthPt, 24, "单轴垂直间距 24pt")
        try expectEqual(vOnlyResult.primary, vOnlyResult.vertical, "单轴时 primary 应为 vertical")
    }

    // MARK: - 场景 2：0.5pt 细线（仅在 minLuma / maxLuma 体现）精确触发边缘吸附

    static func test2HalfPointHairlineViaMinAndMaxLuma() throws {
        print("[TestPixelRuler] 场景2: 0.5pt 细线双通道 (minLuma/maxLuma) 吸附")

        // 亮底 0.5pt 暗细线：luma 保持与底色 255 一致，仅 minLuma 体现 225（差值 30 >= 18 + 6）
        var lightCanvas = Canvas(width: 500, height: 300, bg: 255)
        lightCanvas.drawVLine(x: 199, y0: 50, y1: 250, luma: 255, minLuma: 225, maxLuma: 255)
        lightCanvas.drawVLine(x: 220, y0: 50, y1: 250, luma: 255, minLuma: 225, maxLuma: 255)

        let lightProbe = PixelRulerProbe.probe(at: CGPoint(x: 210, y: 150), in: lightCanvas.image())
        guard let lp = lightProbe, let lh = lp.horizontal else {
            throw Failure.message("亮底 0.5pt minLuma 细线应触发水平探测")
        }
        try expectEqual(lh.lengthPt, 20, "亮底 0.5pt 细线间距应为 220 - 200 = 20pt")
        try expectEqual(lh.from, CGPoint(x: 200, y: 150), "亮底 0.5pt 左边界")
        try expectEqual(lh.to, CGPoint(x: 220, y: 150), "亮底 0.5pt 右边界")

        // 暗底 0.5pt 亮细线：luma 保持 30，仅 maxLuma 体现 60（差值 30 >= 18 + 6）
        var darkCanvas = Canvas(width: 500, height: 300, bg: 30)
        darkCanvas.drawHLine(y: 99, x0: 100, x1: 400, luma: 30, minLuma: 30, maxLuma: 60)
        darkCanvas.drawHLine(y: 132, x0: 100, x1: 400, luma: 30, minLuma: 30, maxLuma: 60)

        let darkProbe = PixelRulerProbe.probe(at: CGPoint(x: 250, y: 115), in: darkCanvas.image())
        guard let dp = darkProbe, let dv = dp.vertical else {
            throw Failure.message("暗底 0.5pt maxLuma 细线应触发垂直探测")
        }
        try expectEqual(dv.lengthPt, 32, "暗底 0.5pt 细线垂直间距应为 132 - 100 = 32pt")
    }

    // MARK: - 场景 3：纯平滑单色底或缓慢柔和渐变（步长 Δ = 1）绝不误吸附

    static func test3FlatAndGentleGradientAntiFalsePositive() throws {
        print("[TestPixelRuler] 场景3: 纯色底与 Δ=1 柔和渐变防误吸附")

        // 纯平滑单色底
        let flat = Canvas(width: 600, height: 400, bg: 242)
        try expectTrue(
            PixelRulerProbe.probe(at: CGPoint(x: 300, y: 200), in: flat.image()) == nil,
            "纯平滑单色底应返回 nil"
        )

        // 水平缓慢渐变：每像素步长 Δ = 1（总跨度超过 180，不可误判为边缘）
        var hGradient = Canvas(width: 400, height: 300, bg: 40)
        for y in 0..<300 {
            for x in 0..<400 {
                let v = UInt8(min(255, 40 + x))
                hGradient.setPixel(x: x, y: y, luma: v)
            }
        }
        try expectTrue(
            PixelRulerProbe.probe(at: CGPoint(x: 150, y: 150), in: hGradient.image()) == nil,
            "水平步长 Δ=1 柔和渐变不应误吸附"
        )

        // 双向斜向柔和渐变：每像素 Δ <= 1
        var diagGradient = Canvas(width: 400, height: 400, bg: 30)
        for y in 0..<400 {
            for x in 0..<400 {
                let v = UInt8(min(255, 30 + (x + y) / 2))
                diagGradient.setPixel(x: x, y: y, luma: v)
            }
        }
        try expectTrue(
            PixelRulerProbe.probe(at: CGPoint(x: 180, y: 180), in: diagGradient.image()) == nil,
            "双向步长 Δ<=1 柔和渐变不应误吸附"
        )
    }

    // MARK: - 场景 4：越界坐标、空灰度图、maxRayDistance 截断边界安全保护

    static func test4BoundsEmptyAndMaxRayDistanceSafety() throws {
        print("[TestPixelRuler] 场景4: 越界、空图、非法数组与 maxRayDistance 截断保护")

        let validCanvas = Canvas(width: 100, height: 80, bg: 255)
        let validImage = validCanvas.image()

        // 越界坐标 & NaN/Inf
        try expectTrue(PixelRulerProbe.probe(at: CGPoint(x: -1, y: 40), in: validImage) == nil, "x=-1 越界")
        try expectTrue(PixelRulerProbe.probe(at: CGPoint(x: 100, y: 40), in: validImage) == nil, "x=width 越界")
        try expectTrue(PixelRulerProbe.probe(at: CGPoint(x: 50, y: -1), in: validImage) == nil, "y=-1 越界")
        try expectTrue(PixelRulerProbe.probe(at: CGPoint(x: 50, y: 80), in: validImage) == nil, "y=height 越界")
        try expectTrue(PixelRulerProbe.probe(at: CGPoint(x: CGFloat.nan, y: 40), in: validImage) == nil, "NaN 保护")
        try expectTrue(PixelRulerProbe.probe(at: CGPoint(x: CGFloat.infinity, y: 40), in: validImage) == nil, "Infinity 保护")

        // 空灰度图 & 数组长度不匹配
        let emptyImage = OrthogonalGrayImage(width: 0, height: 0, luma: [], minLuma: [], maxLuma: [])
        try expectTrue(PixelRulerProbe.probe(at: .zero, in: emptyImage) == nil, "空灰度图")

        let mismatchImage = OrthogonalGrayImage(
            width: 10, height: 10,
            luma: [UInt8](repeating: 255, count: 99),
            minLuma: [UInt8](repeating: 255, count: 100),
            maxLuma: [UInt8](repeating: 255, count: 100)
        )
        try expectTrue(PixelRulerProbe.probe(at: CGPoint(x: 5, y: 5), in: mismatchImage) == nil, "数组长度不匹配安全退出")

        // maxRayDistance 截断保护：间距 40pt，非对称锚点距离左边界 10pt、右边界 30pt
        var rayCanvas = Canvas(width: 200, height: 100, bg: 255)
        rayCanvas.fillRect(x0: 20, y0: 20, x1: 60, y1: 80, luma: 30)   // 右边到 x=59
        rayCanvas.fillRect(x0: 100, y0: 20, x1: 140, y1: 80, luma: 30) // 左边在 x=100，间隙 60...99 共 40pt
        let rayImage = rayCanvas.image()

        // maxRayDistance = 20：右射线撞不到 x=100
        try expectTrue(
            PixelRulerProbe.probe(at: CGPoint(x: 70, y: 50), in: rayImage, maxRayDistance: 20) == nil,
            "单边超出 maxRayDistance 截断应返回 nil"
        )
        // maxRayDistance = 35：左右都能撞到（11 步与 30 步），但总长度 40 > maxRayDistance(35)
        try expectTrue(
            PixelRulerProbe.probe(at: CGPoint(x: 70, y: 50), in: rayImage, maxRayDistance: 35) == nil,
            "总跨度超出 maxRayDistance 应返回 nil"
        )
        // maxRayDistance = 40：恰好允许 40pt 间距通过
        let exactMax = PixelRulerProbe.probe(at: CGPoint(x: 70, y: 50), in: rayImage, maxRayDistance: 40)
        try expectEqual(exactMax?.horizontal?.lengthPt, 40, "恰好等于 maxRayDistance=40 应成功探测")
    }

    // MARK: - 场景 5：axisSnappedLine 水平与垂直自动轴对齐

    static func test5AxisSnappedLine() throws {
        print("[TestPixelRuler] 场景5: axisSnappedLine 水平与垂直自动轴对齐")

        let hSnap = PixelRulerProbe.axisSnappedLine(
            from: CGPoint(x: 100, y: 200),
            to: CGPoint(x: 260, y: 214)
        )
        try expectEqual(hSnap.axis, .horizontal, "dx > dy 对齐水平轴")
        try expectEqual(hSnap.from, CGPoint(x: 100, y: 200), "水平起点保持不变")
        try expectEqual(hSnap.to, CGPoint(x: 260, y: 200), "水平终点 Y 对齐到起点 Y")

        let vSnap = PixelRulerProbe.axisSnappedLine(
            from: CGPoint(x: 100, y: 200),
            to: CGPoint(x: 112, y: 80)
        )
        try expectEqual(vSnap.axis, .vertical, "dy > dx 对齐垂直轴")
        try expectEqual(vSnap.from, CGPoint(x: 100, y: 200), "垂直起点保持不变")
        try expectEqual(vSnap.to, CGPoint(x: 100, y: 80), "垂直终点 X 对齐到起点 X（支持向上拖拽）")
    }

    // MARK: - 场景 6：#E5E7EB 浅灰表格细线（Δ = 12）精确锁定单元格与四壁内缘

    static func test6SubtleE5E7EBTableGridLock() throws {
        print("[TestPixelRuler] 场景6: #E5E7EB 浅灰表格细线 (Δ=12) 精确锁定单元格")

        var canvas = Canvas(width: 600, height: 400, bg: 255)
        let xs = [100, 220, 340]
        let ys = [80, 120, 160]
        // #E5E7EB 等效灰度约 243（Δ = 12 on 255）
        for y in ys { canvas.drawHLine(y: y, x0: 100, x1: 341, luma: 243) }
        for x in xs { canvas.drawVLine(x: x, y0: 80, y1: 161, luma: 243) }

        let scene = PixelRulerScene(gray: canvas.image())
        try expectTrue(!scene.cellRects.isEmpty, "应预检出表格单元格")

        // 单元格 (0, 0) 内缘：x = 101...220 (W=119), y = 81...120 (H=39)
        guard let probe = PixelRulerProbe.probe(at: CGPoint(x: 160, y: 100), in: scene) else {
            throw Failure.message("场景6: 单元格中心应命中结果")
        }
        try expectTrue(probe.isTableCell, "isTableCell 必须为 true")
        try expectEqual(probe.lockedRect, CGRect(x: 101, y: 81, width: 119, height: 39), "精确内缘单元格尺寸 W=119, H=39")
        try expectEqual(probe.horizontal?.lengthPt, 119, "水平宽度 119pt")
        try expectEqual(probe.vertical?.lengthPt, 39, "垂直高度 39pt")

        // 靠近上边（25% 高度内）优先 horizontal（宽）；靠近左边（25% 宽度内）优先 vertical（高）
        let nearTop = PixelRulerProbe.probe(at: CGPoint(x: 160, y: 86), in: scene)
        try expectEqual(nearTop?.primary.axis, .horizontal, "靠近单元格上下边时 primary 优先宽度")

        let nearLeft = PixelRulerProbe.probe(at: CGPoint(x: 110, y: 100), in: scene)
        try expectEqual(nearLeft?.primary.axis, .vertical, "靠近单元格左右边时 primary 优先高度")
    }

    // MARK: - 场景 7：单元格内部高对比黑字笔画绝不打断单元格完整锁定

    static func test7TextInsideTableCellDoesNotBreakLock() throws {
        print("[TestPixelRuler] 场景7: 单元格内部高对比文字笔画不干扰整格锁定")

        var canvas = Canvas(width: 600, height: 400, bg: 255)
        let xs = [100, 260, 420]
        let ys = [80, 128, 176]
        for y in ys { canvas.drawHLine(y: y, x0: 100, x1: 421, luma: 243) }
        for x in xs { canvas.drawVLine(x: x, y0: 80, y1: 177, luma: 243) }

        // 在第一个单元格内铺高对比黑字（横跨光标所在的 y=104 与 x=170 轴线）
        for bx in stride(from: 118, to: 220, by: 12) {
            canvas.fillRect(x0: bx, y0: 96, x1: bx + 6, y1: 112, luma: 20)
        }

        let scene = PixelRulerScene(gray: canvas.image())

        // 光标水平射线直穿文字笔画、垂直射线也贴近文字笔画，仍应完整锁定 (101, 81, 159, 47)
        guard let p1 = PixelRulerProbe.probe(at: CGPoint(x: 240, y: 104), in: scene) else {
            throw Failure.message("场景7: 含文字单元格横向探测不应返回 nil")
        }
        try expectTrue(p1.isTableCell, "含文字单元格仍应走 Stage 1 锁定")
        try expectEqual(p1.lockedRect, CGRect(x: 101, y: 81, width: 159, height: 47), "横向穿字仍锁整格 159×47")
        try expectEqual(p1.horizontal?.lengthPt, 159, "整格宽度不被文字截断")
        try expectEqual(p1.vertical?.lengthPt, 47, "整格高度不被文字截断")

        guard let p2 = PixelRulerProbe.probe(at: CGPoint(x: 145, y: 88), in: scene) else {
            throw Failure.message("场景7: 含文字单元格纵向探测不应返回 nil")
        }
        try expectTrue(p2.isTableCell, "纵向穿字仍走 Stage 1 锁定")
        try expectEqual(p2.lockedRect, CGRect(x: 101, y: 81, width: 159, height: 47), "纵向穿字仍锁整格 159×47")
    }

    // MARK: - 场景 8：原生 2x Retina 灰度平面子像素精修达到 ≤ 1 物理像素（0.5pt）精度

    static func test8NativeRetinaSubPixelRefinement() throws {
        print("[TestPixelRuler] 场景8: 2x Retina 原生平面子像素精修 (0.5pt 精度)")

        // 逻辑 300×200，物理 600×400 (scale = 2.0)
        let logW = 300
        let logH = 200
        let scale: CGFloat = 2.0
        var native = NativeCanvas(width: logW * 2, height: logH * 2, bg: 255)

        // 1) 非表格奇数物理像素边界盒子：
        // 左壁 1px 细线放在物理 x = 200 ([100.0, 100.5pt)) -> 内缘应在 100.5pt (201px)
        // 右壁 1px 细线放在物理 x = 300 ([150.0, 150.5pt)) -> 内缘应在 150.0pt (300px) -> 宽 49.5pt (99px)
        // 上壁 1px 细线放在物理 y = 101 ([50.5, 51.0pt))  -> 内缘应在 51.0pt (102px)
        // 下壁 1px 细线放在物理 y = 181 ([90.5, 91.0pt))  -> 内缘应在 90.5pt (181px) -> 高 39.5pt (79px)
        native.drawVLine(x: 200, y0: 101, y1: 182, luma: 243)
        native.drawVLine(x: 300, y0: 101, y1: 182, luma: 243)
        native.drawHLine(y: 101, x0: 200, x1: 301, luma: 243)
        native.drawHLine(y: 181, x0: 200, x1: 301, luma: 243)

        let gray = native.downsample2x()
        let plane = native.plane(scale: scale)
        let scene = PixelRulerScene(gray: gray, nativePlane: plane)

        guard let boxProbe = PixelRulerProbe.probe(at: CGPoint(x: 125.0, y: 70.0), in: scene),
              let hSpan = boxProbe.horizontal,
              let vSpan = boxProbe.vertical else {
            throw Failure.message("场景8: 2x Retina 结构框应命中")
        }
        try expectTrue(abs(hSpan.from.x - 100.5) <= 0.5, "左内缘 0.5pt 精度 (实际 \(hSpan.from.x))")
        try expectEqual(hSpan.from.x, 100.5, "左内缘精确落于 100.5pt")
        try expectEqual(hSpan.to.x, 150.0, "右内缘精确落于 150.0pt")
        try expectEqual(vSpan.from.y, 51.0, "上内缘精确落于 51.0pt")
        try expectEqual(vSpan.to.y, 90.5, "下内缘精确落于 90.5pt")

        // 2) 2x Retina 表格单元格奇数物理像素边界精修
        var tableNative = NativeCanvas(width: 800, height: 400, bg: 255)
        // 物理 x = [200, 441, 680] -> 内缘 [100.5pt, 220.5pt], y = [100, 181, 260] -> 内缘 [50.5pt, 90.5pt]
        for py in [100, 181, 260] { tableNative.drawHLine(y: py, x0: 200, x1: 681, luma: 243) }
        for px in [200, 441, 680] { tableNative.drawVLine(x: px, y0: 100, y1: 261, luma: 243) }
        let tableScene = PixelRulerScene(
            gray: tableNative.downsample2x(),
            nativePlane: tableNative.plane(scale: 2.0)
        )
        guard let cellProbe = PixelRulerProbe.probe(at: CGPoint(x: 160, y: 70), in: tableScene),
              let cellBox = cellProbe.lockedRect else {
            throw Failure.message("场景8: 2x Retina 表格单元格应锁定")
        }
        try expectTrue(cellProbe.isTableCell, "2x 表格走 Stage 1 锁定")
        try expectEqual(cellBox.minX, 100.5, "表格左内缘 100.5pt")
        try expectEqual(cellBox.maxX, 220.5, "表格右内缘 220.5pt")
        try expectEqual(cellBox.minY, 50.5, "表格上内缘 50.5pt")
        try expectEqual(cellBox.maxY, 90.5, "表格下内缘 90.5pt")
    }

    // MARK: - 场景 9：Δ = 10 弱对比卡片边框精准锁定，平滑渐变仍返回 nil

    static func test9SubtleCardBorderVsSmoothGradient() throws {
        print("[TestPixelRuler] 场景9: Δ=10 弱对比卡片边框锁定与平滑渐变零误吸附")

        var cardCanvas = Canvas(width: 400, height: 300, bg: 255)
        // 单框卡片（非多行多列表格），边框 luma = 245（Δ = 10）
        cardCanvas.drawHLine(y: 60, x0: 80, x1: 281, luma: 245)
        cardCanvas.drawHLine(y: 180, x0: 80, x1: 281, luma: 245)
        cardCanvas.drawVLine(x: 80, y0: 60, y1: 181, luma: 245)
        cardCanvas.drawVLine(x: 280, y0: 60, y1: 181, luma: 245)

        let cardScene = PixelRulerScene(gray: cardCanvas.image())
        guard let cardProbe = PixelRulerProbe.probe(at: CGPoint(x: 180, y: 120), in: cardScene) else {
            throw Failure.message("场景9: Δ=10 卡片边框应成功探测")
        }
        try expectTrue(!cardProbe.isTableCell, "单框卡片非多格表格")
        try expectEqual(cardProbe.lockedRect, CGRect(x: 81, y: 61, width: 199, height: 119), "闭合弱边框卡片自动锁定外框")
        try expectEqual(cardProbe.horizontal?.lengthPt, 199, "卡片内宽 199pt")
        try expectEqual(cardProbe.vertical?.lengthPt, 119, "卡片内高 119pt")

        // Δ = 2/px 平滑渐变在 PixelRulerScene 下也绝不误吸附
        var gradCanvas = Canvas(width: 300, height: 200, bg: 40)
        for y in 0..<200 {
            for x in 0..<300 {
                gradCanvas.setPixel(x: x, y: y, luma: UInt8(min(255, 40 + x * 2)))
            }
        }
        let gradScene = PixelRulerScene(gray: gradCanvas.image())
        try expectTrue(
            PixelRulerProbe.probe(at: CGPoint(x: 60, y: 100), in: gradScene) == nil,
            "Δ=2 平滑渐变在 Scene 模式下不应误吸附"
        )
    }

    // MARK: - 合成画布与断言辅助

    private struct Canvas {
        let width: Int
        let height: Int
        var luma: [UInt8]
        var minLuma: [UInt8]
        var maxLuma: [UInt8]

        init(width: Int, height: Int, bg: UInt8) {
            self.width = width
            self.height = height
            let count = width * height
            self.luma = [UInt8](repeating: bg, count: count)
            self.minLuma = [UInt8](repeating: bg, count: count)
            self.maxLuma = [UInt8](repeating: bg, count: count)
        }

        mutating func setPixel(
            x: Int,
            y: Int,
            luma v: UInt8,
            minLuma minV: UInt8? = nil,
            maxLuma maxV: UInt8? = nil
        ) {
            guard x >= 0, x < width, y >= 0, y < height else { return }
            let idx = y * width + x
            luma[idx] = v
            minLuma[idx] = minV ?? v
            maxLuma[idx] = maxV ?? v
        }

        mutating func drawHLine(
            y: Int,
            x0: Int,
            x1: Int,
            luma v: UInt8,
            minLuma minV: UInt8? = nil,
            maxLuma maxV: UInt8? = nil
        ) {
            for x in max(0, x0)..<min(width, x1) {
                setPixel(x: x, y: y, luma: v, minLuma: minV, maxLuma: maxV)
            }
        }

        mutating func drawVLine(
            x: Int,
            y0: Int,
            y1: Int,
            luma v: UInt8,
            minLuma minV: UInt8? = nil,
            maxLuma maxV: UInt8? = nil
        ) {
            for y in max(0, y0)..<min(height, y1) {
                setPixel(x: x, y: y, luma: v, minLuma: minV, maxLuma: maxV)
            }
        }

        mutating func fillRect(x0: Int, y0: Int, x1: Int, y1: Int, luma v: UInt8) {
            for y in max(0, y0)..<min(height, y1) {
                for x in max(0, x0)..<min(width, x1) {
                    setPixel(x: x, y: y, luma: v)
                }
            }
        }

        func image() -> OrthogonalGrayImage {
            OrthogonalGrayImage(width: width, height: height, luma: luma, minLuma: minLuma, maxLuma: maxLuma)
        }
    }

    private struct NativeCanvas {
        let width: Int
        let height: Int
        var luma: [UInt8]

        init(width: Int, height: Int, bg: UInt8) {
            self.width = width
            self.height = height
            self.luma = [UInt8](repeating: bg, count: width * height)
        }

        mutating func setPixel(x: Int, y: Int, luma v: UInt8) {
            guard x >= 0, x < width, y >= 0, y < height else { return }
            luma[y * width + x] = v
        }

        mutating func drawHLine(y: Int, x0: Int, x1: Int, luma v: UInt8) {
            for x in max(0, x0)..<min(width, x1) {
                setPixel(x: x, y: y, luma: v)
            }
        }

        mutating func drawVLine(x: Int, y0: Int, y1: Int, luma v: UInt8) {
            for y in max(0, y0)..<min(height, y1) {
                setPixel(x: x, y: y, luma: v)
            }
        }

        func plane(scale: CGFloat) -> PixelRulerNativeGrayPlane {
            PixelRulerNativeGrayPlane(width: width, height: height, scale: scale, luma: luma)
        }

        func downsample2x() -> OrthogonalGrayImage {
            let w = width / 2
            let h = height / 2
            var avg = [UInt8](repeating: 0, count: w * h)
            var minArr = [UInt8](repeating: 0, count: w * h)
            var maxArr = [UInt8](repeating: 0, count: w * h)
            for y in 0..<h {
                for x in 0..<w {
                    let p00 = Int(luma[(y * 2) * width + (x * 2)])
                    let p10 = Int(luma[(y * 2) * width + (x * 2 + 1)])
                    let p01 = Int(luma[(y * 2 + 1) * width + (x * 2)])
                    let p11 = Int(luma[(y * 2 + 1) * width + (x * 2 + 1)])
                    let idx = y * w + x
                    avg[idx] = UInt8((p00 + p10 + p01 + p11) / 4)
                    minArr[idx] = UInt8(min(min(p00, p10), min(p01, p11)))
                    maxArr[idx] = UInt8(max(max(p00, p10), max(p01, p11)))
                }
            }
            return OrthogonalGrayImage(width: w, height: h, luma: avg, minLuma: minArr, maxLuma: maxArr)
        }
    }

    enum Failure: Error {
        case message(String)
    }

    static func expectTrue(_ condition: Bool, _ label: String) throws {
        guard condition else { throw Failure.message("\(label): 期望 true，实际 false") }
    }

    static func expectEqual<T: Equatable>(_ actual: T, _ expected: T, _ label: String) throws {
        guard actual == expected else {
            throw Failure.message("\(label): 期望 \(expected)，实际 \(actual)")
        }
    }
}
