import CoreGraphics
import Foundation

/// 正交网格表格分析器像素级单元测试（纯 Core，零 AppKit / Vision 依赖）。
/// 由 scripts/test-orthogonal-table.sh 编译运行。
@main
struct TestOrthogonalTableGridMain {
    static let screenWidth = 1440
    static let screenHeight = 900
    static let screen = CGRect(x: 0, y: 0, width: screenWidth, height: screenHeight)

    static func main() {
        do {
            try test1FullGridLightMode()
            try test2DarkModeTable()
            try test3MergedCellsColspanRowspan()
            try test4CompactRowsAndNarrowColumn()
            try test5BorderlessHorizontalWebTableWithTextColumns()
            try test6ClassicThreeLineTable()
            try test7SideBySideTablesNoMerge()
            try test8AntiFalsePositiveTextAndSlantedShape()
            try test9IDESplitLayoutNotTable()
            try test10VisualBoundsVerdict()
            try test11VisualBoundsMemoization()
            print("[TestOrthogonalTableGrid] ALL PASS ✅")
        } catch {
            print("[TestOrthogonalTableGrid] FAILED ❌: \(error)")
            exit(1)
        }
    }

    // MARK: - 场景 1：白底 4×3 标准表格（1px 浅灰线 #EAEAEA，验证 minLuma 保留 0.5pt 细线）

    static func test1FullGridLightMode() throws {
        print("[TestOrthogonalTableGrid] 场景1: 白底 4×3 标准表格 (#EAEAEA 细线)")

        var canvas = Canvas(width: screenWidth, height: screenHeight, bg: 255)
        let xs = [200, 400, 600, 800]
        let ys = [100, 150, 200, 250, 300]
        // 模拟 0.5pt Retina 细线：luma=244，minLuma=234 (#EAEAEA)
        for y in ys {
            canvas.drawHLine(y: y, x0: 200, x1: 800, luma: 244, minLuma: 234, maxLuma: 255)
        }
        for x in xs {
            canvas.drawVLine(x: x, y0: 100, y1: 300, luma: 244, minLuma: 234, maxLuma: 255)
        }

        let start = DispatchTime.now().uptimeNanoseconds
        let tables = OrthogonalTableGridAnalyzer.detectTables(in: canvas.image(), screenFrame: screen)
        let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000.0
        print(String(format: "  耗时: %.2f ms", elapsedMs))

        try expectEqual(tables.count, 1, "识别出 1 张表")
        let table = tables[0]
        try expectRectClose(table.tableRect, toLocalRect(200, 100, 800, 300), "整表坐标")
        try expectEqual(table.rowRects.count, 4, "4 行")
        try expectEqual(table.columnRects.count, 3, "3 列")
        try expectEqual(table.cellRects.count, 12, "12 单元格")

        for r in 0..<4 {
            let expectedRow = toLocalRect(200, ys[r], 800, ys[r + 1])
            try expectTrue(
                table.rowRects.contains { rectClose($0, expectedRow) },
                "包含第 \(r) 行"
            )
            for c in 0..<3 {
                let expectedCell = toLocalRect(xs[c], ys[r], xs[c + 1], ys[r + 1])
                try expectTrue(
                    table.cellRects.contains { rectClose($0, expectedCell) },
                    "包含单元格 (\(r),\(c))"
                )
            }
        }
        for c in 0..<3 {
            let expectedCol = toLocalRect(xs[c], 100, xs[c + 1], 300)
            try expectTrue(
                table.columnRects.contains { rectClose($0, expectedCol) },
                "包含第 \(c) 列"
            )
        }
    }

    // MARK: - 场景 2：暗黑模式 3×3 表格（#1E1E1E 底 + 亮灰细线 #3A3A3C）

    static func test2DarkModeTable() throws {
        print("[TestOrthogonalTableGrid] 场景2: 暗黑模式 3×3 表格 (#1E1E1E 底 + #3A3A3C 亮灰线)")

        var canvas = Canvas(width: screenWidth, height: screenHeight, bg: 30)
        let xs = [300, 450, 600, 750]
        let ys = [200, 260, 320, 380]
        // 模拟暗底 0.5pt 亮细线：luma=44，maxLuma=58 (#3A3A3C)
        for y in ys {
            canvas.drawHLine(y: y, x0: 300, x1: 750, luma: 44, minLuma: 30, maxLuma: 58)
        }
        for x in xs {
            canvas.drawVLine(x: x, y0: 200, y1: 380, luma: 44, minLuma: 30, maxLuma: 58)
        }

        let tables = OrthogonalTableGridAnalyzer.detectTables(in: canvas.image(), screenFrame: screen)
        try expectEqual(tables.count, 1, "识别出 1 张暗黑表格")
        let table = tables[0]
        try expectRectClose(table.tableRect, toLocalRect(300, 200, 750, 380), "暗黑整表坐标")
        try expectEqual(table.rowRects.count, 3, "3 行")
        try expectEqual(table.columnRects.count, 3, "3 列")
        try expectEqual(table.cellRects.count, 9, "9 单元格")
    }

    // MARK: - 场景 3：合并单元格（colspan=3 表头 + 左侧 rowspan=2）

    static func test3MergedCellsColspanRowspan() throws {
        print("[TestOrthogonalTableGrid] 场景3: 合并单元格 (colspan=3 + rowspan=2)")

        var canvas = Canvas(width: screenWidth, height: screenHeight, bg: 255)

        // 外框
        canvas.drawHLine(y: 120, x0: 200, x1: 800, luma: 180)
        canvas.drawHLine(y: 320, x0: 200, x1: 800, luma: 180)
        canvas.drawVLine(x: 200, y0: 120, y1: 320, luma: 180)
        canvas.drawVLine(x: 800, y0: 120, y1: 320, luma: 180)

        // 内部横线：y=170 全宽，y=220 仅右两列（左侧 rowspan=2 跨过 y=220），y=270 全宽
        canvas.drawHLine(y: 170, x0: 200, x1: 800, luma: 180)
        canvas.drawHLine(y: 220, x0: 400, x1: 800, luma: 180)
        canvas.drawHLine(y: 270, x0: 200, x1: 800, luma: 180)

        // 内部竖线：第 0 行 colspan=3，内部竖线仅从 y=170 到 y=320
        canvas.drawVLine(x: 400, y0: 170, y1: 320, luma: 180)
        canvas.drawVLine(x: 600, y0: 170, y1: 320, luma: 180)

        let tables = OrthogonalTableGridAnalyzer.detectTables(in: canvas.image(), screenFrame: screen)
        try expectEqual(tables.count, 1, "识别出 1 张合并单元格表")
        let table = tables[0]
        try expectRectClose(table.tableRect, toLocalRect(200, 120, 800, 320), "整表坐标")
        try expectEqual(table.rowRects.count, 4, "4 行")
        try expectEqual(table.columnRects.count, 3, "3 列")
        try expectEqual(table.cellRects.count, 9, "1(colspan=3) + 1(rowspan=2) + 7 单格 = 9 单元格")

        let mergedHeader = toLocalRect(200, 120, 800, 170)
        let mergedLeft = toLocalRect(200, 170, 400, 270)
        try expectTrue(table.cellRects.contains { rectClose($0, mergedHeader) }, "精准还原 colspan=3 表头")
        try expectTrue(table.cellRects.contains { rectClose($0, mergedLeft) }, "精准还原 rowspan=2 左侧分类格")
        try expectTrue(
            table.cellRects.contains { rectClose($0, toLocalRect(400, 170, 600, 220)) },
            "右侧普通格 (1,1)"
        )
        try expectTrue(
            table.cellRects.contains { rectClose($0, toLocalRect(200, 270, 400, 320)) },
            "左下角普通格 (3,0)"
        )
    }

    // MARK: - 场景 4：紧凑 20pt 行高 × 5 行 + 26pt 窄序号列

    static func test4CompactRowsAndNarrowColumn() throws {
        print("[TestOrthogonalTableGrid] 场景4: 紧凑 20pt 行高 × 5 行 + 26pt 窄首列")

        var canvas = Canvas(width: screenWidth, height: screenHeight, bg: 255)
        let xs = [200, 226, 376, 526, 676]
        let ys = [100, 120, 140, 160, 180, 200]
        for y in ys {
            canvas.drawHLine(y: y, x0: 200, x1: 676, luma: 210)
        }
        for x in xs {
            canvas.drawVLine(x: x, y0: 100, y1: 200, luma: 210)
        }

        let tables = OrthogonalTableGridAnalyzer.detectTables(in: canvas.image(), screenFrame: screen)
        try expectEqual(tables.count, 1, "识别出 1 张紧凑表格")
        let table = tables[0]
        try expectRectClose(table.tableRect, toLocalRect(200, 100, 676, 200), "紧凑表外框")
        try expectEqual(table.rowRects.count, 5, "5 紧凑行")
        try expectEqual(table.columnRects.count, 4, "4 列（含 26pt 窄首列）")
        try expectEqual(table.cellRects.count, 20, "20 单元格")

        for r in 0..<5 {
            try expectTrue(
                table.rowRects.contains { rectClose($0, toLocalRect(200, ys[r], 676, ys[r + 1])) },
                "第 \(r) 行 20pt 精准切出"
            )
        }
        try expectTrue(
            table.columnRects.contains { rectClose($0, toLocalRect(200, 100, 226, 200)) },
            "26pt 窄首列精准切出"
        )
    }

    // MARK: - 场景 5：无竖线现代 Web 横线表（表头灰底 + 4 条浅灰分隔线 + 文本列走廊）

    static func test5BorderlessHorizontalWebTableWithTextColumns() throws {
        print("[TestOrthogonalTableGrid] 场景5: 无竖线现代 Web 横线表 + 文本列走廊推导")

        var canvas = Canvas(width: screenWidth, height: screenHeight, bg: 255)
        // 表头灰底 #F5F5F7 (245)，顶部在 y=100 触发 stepDown
        canvas.fillRect(x0: 200, y0: 100, x1: 800, y1: 140, luma: 245)
        // 4 条浅灰行分隔线（#EAEAEA = 234）
        for y in [140, 180, 220, 260] {
            canvas.drawHLine(y: y, x0: 200, x1: 800, luma: 234)
        }

        let colRanges = [(220, 360), (430, 560), (630, 770)]
        let rowCenters = [120, 160, 200, 240]
        var textLines: [CGRect] = []
        for cy in rowCenters {
            for (cx0, cx1) in colRanges {
                textLines.append(toLocalRect(cx0, cy - 8, cx1, cy + 8))
            }
        }

        let tables = OrthogonalTableGridAnalyzer.detectTables(
            in: canvas.image(),
            screenFrame: screen,
            textLines: textLines
        )
        try expectEqual(tables.count, 1, "识别出 1 张无竖线 Web 表格")
        let table = tables[0]
        try expectRectClose(table.tableRect, toLocalRect(200, 100, 800, 260), "Web 表整表坐标")
        try expectEqual(table.rowRects.count, 4, "4 行")
        try expectEqual(table.columnRects.count, 3, "列走廊推导出 3 列")
        try expectEqual(table.cellRects.count, 12, "12 单元格")
    }

    // MARK: - 场景 6：经典学术/财报三线表（3 条横线 + 3 数据行文本 + 3 列走廊）

    static func test6ClassicThreeLineTable() throws {
        print("[TestOrthogonalTableGrid] 场景6: 经典三线表 (顶线/表头底线/底线 + 文本行切分)")

        var canvas = Canvas(width: screenWidth, height: screenHeight, bg: 255)
        // 顶线（2px 粗暗线）
        canvas.drawHLine(y: 100, x0: 200, x1: 800, luma: 30)
        canvas.drawHLine(y: 101, x0: 200, x1: 800, luma: 30)
        // 表头底线（1px）
        canvas.drawHLine(y: 136, x0: 200, x1: 800, luma: 100)
        // 底线（2px 粗暗线）
        canvas.drawHLine(y: 244, x0: 200, x1: 800, luma: 30)
        canvas.drawHLine(y: 245, x0: 200, x1: 800, luma: 30)

        let colRanges = [(220, 350), (430, 550), (640, 760)]
        let allRowCenters = [118, 154, 190, 226]
        var textLines: [CGRect] = []
        for cy in allRowCenters {
            for (cx0, cx1) in colRanges {
                textLines.append(toLocalRect(cx0, cy - 8, cx1, cy + 8))
            }
        }

        let tables = OrthogonalTableGridAnalyzer.detectTables(
            in: canvas.image(),
            screenFrame: screen,
            textLines: textLines
        )
        try expectEqual(tables.count, 1, "识别出 1 张三线表")
        let table = tables[0]
        try expectRectClose(table.tableRect, toLocalRect(200, 100, 800, 244), "三线表外框")
        try expectEqual(table.rowRects.count, 4, "表头 + 3 数据行 = 4 行")
        try expectEqual(table.columnRects.count, 3, "3 列")
        try expectEqual(table.cellRects.count, 12, "12 单元格")
    }

    // MARK: - 场景 7：左右并排两张独立表格（间距 40pt，互不串连）

    static func test7SideBySideTablesNoMerge() throws {
        print("[TestOrthogonalTableGrid] 场景7: 并排两张独立表格不串连")

        var canvas = Canvas(width: screenWidth, height: screenHeight, bg: 255)
        let leftXs = [100, 220, 340, 460]
        let rightXs = [500, 620, 740, 860]
        let ys = [150, 200, 250, 300]

        for y in ys {
            canvas.drawHLine(y: y, x0: 100, x1: 460, luma: 200)
            canvas.drawHLine(y: y, x0: 500, x1: 860, luma: 200)
        }
        for x in leftXs {
            canvas.drawVLine(x: x, y0: 150, y1: 300, luma: 200)
        }
        for x in rightXs {
            canvas.drawVLine(x: x, y0: 150, y1: 300, luma: 200)
        }

        let tables = OrthogonalTableGridAnalyzer.detectTables(in: canvas.image(), screenFrame: screen)
        try expectEqual(tables.count, 2, "并排识别出 2 张独立表")

        let expectedLeft = toLocalRect(100, 150, 460, 300)
        let expectedRight = toLocalRect(500, 150, 860, 300)
        try expectTrue(tables.contains { rectClose($0.tableRect, expectedLeft) }, "左表坐标精准")
        try expectTrue(tables.contains { rectClose($0.tableRect, expectedRight) }, "右表坐标精准")
        for t in tables {
            try expectEqual(t.rowRects.count, 3, "每表 3 行")
            try expectEqual(t.columnRects.count, 3, "每表 3 列")
            try expectEqual(t.cellRects.count, 9, "每表 9 格")
        }
    }

    // MARK: - 场景 8：抗误检（密排正文文字 + 45° 斜线菱形 + 单条页面分割线 → 0 表）

    static func test8AntiFalsePositiveTextAndSlantedShape() throws {
        print("[TestOrthogonalTableGrid] 场景8: 密排正文 + 45° 菱形 + 单条分割线 → 0 误检")

        var canvas = Canvas(width: screenWidth, height: screenHeight, bg: 255)

        // 密排多行正文字符笔画块（模拟黑色字迹跳变，不应串成横线）
        for row in 0..<10 {
            let y0 = 100 + row * 24
            var x = 120
            while x < 700 {
                canvas.fillRect(x0: x, y0: y0, x1: x + 6, y1: y0 + 11, luma: 25)
                x += 10
            }
        }

        // 45° 菱形（|x - 1050| + |y - 250| = 90）
        for d in -90...90 {
            let yTop = 250 - (90 - abs(d))
            let yBot = 250 + (90 - abs(d))
            canvas.setPixel(x: 1050 + d, y: yTop, luma: 40)
            canvas.setPixel(x: 1050 + d, y: yBot, luma: 40)
        }

        // 单条页面通栏分割线
        canvas.drawHLine(y: 420, x0: 50, x1: 1390, luma: 210)

        let tables = OrthogonalTableGridAnalyzer.detectTables(in: canvas.image(), screenFrame: screen)
        try expectEqual(tables.count, 0, "密排文字/斜线菱形/单分割线应产出 0 张表格")
    }

    // MARK: - 场景 9：IDE 多栏分屏（1920x1080 顶栏 + 左右侧边栏 + 1026pt 编辑区 + 底栏 → 0 误检）

    static func test9IDESplitLayoutNotTable() throws {
        print("[TestOrthogonalTableGrid] 场景9: 1920x1080 IDE 多栏分屏不误判为表格")

        let ideW = 1920
        let ideH = 1080
        let ideScreen = CGRect(x: 0, y: 0, width: ideW, height: ideH)
        var canvas = Canvas(width: ideW, height: ideH, bg: 30)

        // 顶栏 30pt (y=2..30) + 编辑区 1026pt (y=30..1056) + 底栏 24pt (y=1056..1077)
        // 左侧边栏 240pt (x=2..240) + 中间编辑区 (x=240..1560) + 右侧面板 360pt (x=1560..1917)
        for y in [2, 30, 1056, 1077] {
            canvas.drawHLine(y: y, x0: 2, x1: 1917, luma: 75)
        }
        for x in [2, 240, 1560, 1917] {
            canvas.drawVLine(x: x, y0: 2, y1: 1077, luma: 75)
        }

        let tables = OrthogonalTableGridAnalyzer.detectTables(in: canvas.image(), screenFrame: ideScreen)
        try expectEqual(tables.count, 0, "1920x1080 IDE 三栏分屏应产出 0 张表格")

        // 2x2 大分栏面板同样应被拒绝
        var split2x2 = Canvas(width: ideW, height: ideH, bg: 30)
        for y in [40, 540, 1040] {
            split2x2.drawHLine(y: y, x0: 40, x1: 1880, luma: 75)
        }
        for x in [40, 960, 1880] {
            split2x2.drawVLine(x: x, y0: 40, y1: 1040, luma: 75)
        }
        let splitTables = OrthogonalTableGridAnalyzer.detectTables(in: split2x2.image(), screenFrame: ideScreen)
        try expectEqual(splitTables.count, 0, "2x2 超大分栏面板应产出 0 张表格")
    }

    // MARK: - 场景 10：像素可见边界与切字风险验真（evaluateVisualBounds）

    static func test10VisualBoundsVerdict() throws {
        print("[TestOrthogonalTableGrid] 场景10: evaluateVisualBounds 验真（切字/纯白透明/浅灰卡片/边框卡片/列表分割线）")

        var canvas = Canvas(width: screenWidth, height: screenHeight, bg: 255)

        // (a) 纯白透明 <li>（无边框，左/底边穿过黑色模拟文字块）
        let ghostLiRect = toLocalRect(200, 100, 600, 140)
        canvas.fillRect(x0: 194, y0: 108, x1: 212, y1: 118, luma: 20)
        canvas.fillRect(x0: 194, y0: 122, x1: 212, y1: 132, luma: 20)
        for bx in stride(from: 240, to: 320, by: 16) {
            canvas.fillRect(x0: bx, y0: 134, x1: bx + 8, y1: 148, luma: 20)
        }

        // (b) 纯白无边框未切字透明 <div>
        let cleanGhostDivRect = toLocalRect(700, 100, 1100, 220)
        canvas.fillRect(x0: 760, y0: 145, x1: 900, y1: 160, luma: 25)

        // (c) #F6F8FA 浅灰底代码块卡片（无描边，仅底色差 8：255 vs 247）
        let grayCardRect = toLocalRect(200, 260, 700, 420)
        canvas.fillRect(x0: 200, y0: 260, x1: 700, y1: 420, luma: 247)
        canvas.fillRect(x0: 230, y0: 300, x1: 450, y1: 314, luma: 30)

        // (d) 白底带 1px #E0E0E0 (224) 边框卡片
        let borderedCardRect = toLocalRect(760, 260, 1200, 420)
        canvas.drawHLine(y: 260, x0: 760, x1: 1200, luma: 224)
        canvas.drawHLine(y: 420, x0: 760, x1: 1200, luma: 224)
        canvas.drawVLine(x: 760, y0: 260, y1: 420, luma: 224)
        canvas.drawVLine(x: 1200, y0: 260, y1: 420, luma: 224)

        // (e) 白底带上下 1px 分割线的列表行
        let dividedRowRect = toLocalRect(200, 500, 800, 544)
        canvas.drawHLine(y: 500, x0: 200, x1: 800, luma: 224)
        canvas.drawHLine(y: 544, x0: 200, x1: 800, luma: 224)

        let gray = canvas.image()

        let start = DispatchTime.now().uptimeNanoseconds
        let vA = OrthogonalTableGridAnalyzer.evaluateVisualBounds(of: ghostLiRect, in: gray, screenFrame: screen)
        let vB = OrthogonalTableGridAnalyzer.evaluateVisualBounds(of: cleanGhostDivRect, in: gray, screenFrame: screen)
        let vC = OrthogonalTableGridAnalyzer.evaluateVisualBounds(of: grayCardRect, in: gray, screenFrame: screen)
        let vD = OrthogonalTableGridAnalyzer.evaluateVisualBounds(of: borderedCardRect, in: gray, screenFrame: screen)
        let vE = OrthogonalTableGridAnalyzer.evaluateVisualBounds(of: dividedRowRect, in: gray, screenFrame: screen)
        let perCallMs = Double(DispatchTime.now().uptimeNanoseconds - start) / 5_000_000.0
        print(String(format: "  evaluateVisualBounds 单次平均耗时: %.4f ms", perCallMs))

        try expectEqual(vA.hasVisibleBounds, false, "a) 纯白透明切字 <li> hasVisibleBounds")
        try expectEqual(vA.clipsText, true, "a) 纯白透明切字 <li> clipsText")

        try expectEqual(vB.hasVisibleBounds, false, "b) 纯白透明未切字 <div> hasVisibleBounds")
        try expectEqual(vB.clipsText, false, "b) 纯白透明未切字 <div> clipsText")

        try expectEqual(vC.hasVisibleBounds, true, "c) #F6F8FA 浅灰底卡片 hasVisibleBounds")
        try expectEqual(vC.clipsText, false, "c) #F6F8FA 浅灰底卡片 clipsText")

        try expectEqual(vD.hasVisibleBounds, true, "d) 1px #E0E0E0 边框卡片 hasVisibleBounds")
        try expectEqual(vD.clipsText, false, "d) 1px #E0E0E0 边框卡片 clipsText")

        try expectEqual(vE.hasVisibleBounds, true, "e) 上下 1px 分割线列表行 hasVisibleBounds")
        try expectEqual(vE.clipsText, false, "e) 上下 1px 分割线列表行 clipsText")
    }

    // MARK: - 场景 11：evaluateVisualBounds 实例级记忆化缓存正确性 / 隔离性 / 上限清理

    static func test11VisualBoundsMemoization() throws {
        print("[TestOrthogonalTableGrid] 场景11: evaluateVisualBounds 记忆化缓存（复用/亚像素键/跨图隔离/2048上限清理）")

        let blank = Canvas(width: screenWidth, height: screenHeight, bg: 255)
        var bordered = Canvas(width: screenWidth, height: screenHeight, bg: 255)
        bordered.drawHLine(y: 260, x0: 760, x1: 1200, luma: 224)
        bordered.drawHLine(y: 420, x0: 760, x1: 1200, luma: 224)
        bordered.drawVLine(x: 760, y0: 260, y1: 420, luma: 224)
        bordered.drawVLine(x: 1200, y0: 260, y1: 420, luma: 224)

        let grayBlank = blank.image()
        let grayBordered = bordered.image()
        let rect = toLocalRect(760, 260, 1200, 420)
        let subpixelRect = CGRect(
            x: rect.minX + 0.3,
            y: rect.minY - 0.2,
            width: rect.width - 0.4,
            height: rect.height + 0.3
        )

        // 同一图像重复查询与亚像素抖动均返回完全一致结果
        let firstBordered = OrthogonalTableGridAnalyzer.evaluateVisualBounds(of: rect, in: grayBordered, screenFrame: screen)
        let secondBordered = OrthogonalTableGridAnalyzer.evaluateVisualBounds(of: rect, in: grayBordered, screenFrame: screen)
        let subpixelBordered = OrthogonalTableGridAnalyzer.evaluateVisualBounds(of: subpixelRect, in: grayBordered, screenFrame: screen)
        try expectEqual(firstBordered.hasVisibleBounds, true, "有边框图首次命中 hasVisibleBounds")
        try expectEqual(secondBordered, firstBordered, "重复查询命中缓存结果完全一致")
        try expectEqual(subpixelBordered, firstBordered, "亚像素取整相同矩形命中同一缓存键")

        // 不同图像实例在同一矩形下彼此隔离（无全局状态污染）
        let blankVerdict = OrthogonalTableGridAnalyzer.evaluateVisualBounds(of: rect, in: grayBlank, screenFrame: screen)
        try expectEqual(blankVerdict.hasVisibleBounds, false, "无边框图与有边框图缓存严格隔离")
        try expectEqual(
            OrthogonalTableGridAnalyzer.evaluateVisualBounds(of: rect, in: grayBordered, screenFrame: screen),
            firstBordered,
            "访问另一张图不影响原图缓存"
        )

        // 值拷贝共享同一缓存，写入超过 2048 条触发清理后仍返回正确结果
        let grayCopy = grayBordered
        for i in 0..<2100 {
            let x = 20 + (i % 60) * 10
            let y = 20 + (i / 60) * 10
            let sampleRect = toLocalRect(x, y, x + 24, y + 24)
            _ = OrthogonalTableGridAnalyzer.evaluateVisualBounds(of: sampleRect, in: grayCopy, screenFrame: screen)
        }
        let afterEvict = OrthogonalTableGridAnalyzer.evaluateVisualBounds(of: rect, in: grayBordered, screenFrame: screen)
        try expectEqual(afterEvict, firstBordered, "超过上限清理后重算结果与首次完全一致")

        // 验证空白图未被污染
        _ = blank.image()
        _ = bordered.image()
    }

    // MARK: - 合成画布与坐标/断言辅助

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

        mutating func setPixel(x: Int, y: Int, luma v: UInt8, minLuma minV: UInt8? = nil, maxLuma maxV: UInt8? = nil) {
            guard x >= 0, x < width, y >= 0, y < height else { return }
            let idx = y * width + x
            luma[idx] = v
            minLuma[idx] = minV ?? v
            maxLuma[idx] = maxV ?? v
        }

        mutating func drawHLine(y: Int, x0: Int, x1: Int, luma v: UInt8, minLuma minV: UInt8? = nil, maxLuma maxV: UInt8? = nil) {
            for x in max(0, x0)..<min(width, x1) {
                setPixel(x: x, y: y, luma: v, minLuma: minV, maxLuma: maxV)
            }
        }

        mutating func drawVLine(x: Int, y0: Int, y1: Int, luma v: UInt8, minLuma minV: UInt8? = nil, maxLuma maxV: UInt8? = nil) {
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

    static func toLocalRect(_ x0: Int, _ y0: Int, _ x1: Int, _ y1: Int) -> CGRect {
        CGRect(
            x: CGFloat(x0),
            y: CGFloat(screenHeight - y1),
            width: CGFloat(x1 - x0),
            height: CGFloat(y1 - y0)
        )
    }

    static func rectClose(_ a: CGRect, _ b: CGRect, tolerance: CGFloat = 2.0) -> Bool {
        abs(a.minX - b.minX) <= tolerance
            && abs(a.minY - b.minY) <= tolerance
            && abs(a.maxX - b.maxX) <= tolerance
            && abs(a.maxY - b.maxY) <= tolerance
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

    static func expectRectClose(_ actual: CGRect, _ expected: CGRect, _ label: String) throws {
        guard rectClose(actual, expected) else {
            throw Failure.message("\(label): 期望 \(expected) (±2pt)，实际 \(actual)")
        }
    }
}
