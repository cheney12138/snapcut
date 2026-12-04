import CoreGraphics
import Foundation

/// 实况文本精准划词纯 Core 单元测试入口（不依赖 AppKit / Vision）。
/// 由 scripts/test-live-text.sh 编译运行：LiveTextSelectionModel.swift + 本文件。
@main
struct TestLiveTextSelectionMain {
    static func main() {
        do {
            try test1QuotedDigitsExactDragSelection()
            try test2DoubleClickWordBoundaries()
            try test3ReverseDragAcrossLines()
            try test4SameVisualRowSortingJoinAndTripleClick()
            try test5SelectAllAndEmptyBoundaries()
            try test6SelectionRectsZeroHorizontalInflation()
            try test7CJKWordRangeProvider()
            try test8SharedWordBoxSubdivision()
            try test9NormalizeCodeLinePunctuation()
            print("[TestLiveTextSelection] ALL PASS ✅")
        } catch {
            print("[TestLiveTextSelection] FAILED ❌: \(error)")
            exit(1)
        }
    }

    // MARK: - 场景 1：引号内纯数字逐字符精准拖选

    static func test1QuotedDigitsExactDragSelection() throws {
        print("[TestLiveTextSelection] 场景1: 引号内纯数字逐字符精准拖选 (\"21373780\")")
        let line = makeMonospaceLine("\"21373780\"", x: 0.10, y: 0.20, charWidth: 0.012, height: 0.03)
        let result = PinLiveTextResult(lines: [line])

        // 索引: 0='"', 1='2', 2='1', ..., 8='0', 9='"'
        let glyph2 = line.glyphs[1].normalizedRect
        let glyph0 = line.glyphs[8].normalizedRect

        // 从 '2' 左缘拖到 '0' 右缘
        let startPoint = CGPoint(x: glyph2.minX, y: glyph2.midY)
        let endPoint = CGPoint(x: glyph0.maxX, y: glyph0.midY)

        let anchor = try unwrap(LiveTextSelectionEngine.caretPosition(at: startPoint, in: result), "起点 caret")
        let extent = try unwrap(LiveTextSelectionEngine.caretPosition(at: endPoint, in: result), "终点 caret")
        try expectEqual(anchor, LiveTextPosition(lineIndex: 0, charOffset: 1), "起点应在 '2' 之前")
        try expectEqual(extent, LiveTextPosition(lineIndex: 0, charOffset: 9), "终点应在 '0' 之后")

        let selection = LiveTextSelection(anchor: anchor, extent: extent)
        let extracted = LiveTextSelectionEngine.selectedText(for: selection, in: result)
        try expectEqual(extracted, "21373780", "严格选中纯数字，绝不带首尾引号")
    }

    // MARK: - 场景 2：双击按词选中（纯数字 / JSON Key / 单引号）

    static func test2DoubleClickWordBoundaries() throws {
        print("[TestLiveTextSelection] 场景2: 双击按词选中（纯数字 / JSON Key / 单引号）")
        let digitsLine = makeMonospaceLine("\"21373780\"", x: 0.10, y: 0.20, charWidth: 0.012, height: 0.03)
        let jsonKeyLine = makeMonospaceLine("\"newUserUtvsIdList\": [", x: 0.10, y: 0.28, charWidth: 0.012, height: 0.03)
        let result = PinLiveTextResult(lines: [digitsLine, jsonKeyLine])

        // 双击 "21373780" 中任意数字 ('7' 在 index 4)
        let digitCenter = CGPoint(
            x: digitsLine.glyphs[4].normalizedRect.midX,
            y: digitsLine.glyphs[4].normalizedRect.midY
        )
        let digitSel = try unwrap(
            LiveTextSelectionEngine.wordSelection(at: digitCenter, in: result),
            "双击数字应命中选词"
        )
        try expectEqual(
            LiveTextSelectionEngine.selectedText(for: digitSel, in: result),
            "21373780",
            "双击纯数字只选 21373780"
        )

        // 双击 "newUserUtvsIdList": [ 中的字母 ('U' 在 index 4)
        let keyCenter = CGPoint(
            x: jsonKeyLine.glyphs[4].normalizedRect.midX,
            y: jsonKeyLine.glyphs[4].normalizedRect.midY
        )
        let keySel = try unwrap(
            LiveTextSelectionEngine.wordSelection(at: keyCenter, in: result),
            "双击 JSON Key 应命中选词"
        )
        try expectEqual(
            LiveTextSelectionEngine.selectedText(for: keySel, in: result),
            "newUserUtvsIdList",
            "双击标识符只选 newUserUtvsIdList"
        )

        // 双击开引号 '"' (index 0)
        let quoteCenter = CGPoint(
            x: digitsLine.glyphs[0].normalizedRect.midX,
            y: digitsLine.glyphs[0].normalizedRect.midY
        )
        let quoteSel = try unwrap(
            LiveTextSelectionEngine.wordSelection(at: quoteCenter, in: result),
            "双击引号应命中单标点"
        )
        try expectEqual(
            LiveTextSelectionEngine.selectedText(for: quoteSel, in: result),
            "\"",
            "双击标点仅返回单个引号"
        )

        // 在行水平范围外双击应返回 nil
        let outOfRange = CGPoint(x: 0.90, y: digitsLine.normalizedRect.midY)
        try expectNil(
            LiveTextSelectionEngine.wordSelection(at: outOfRange, in: result),
            "行水平范围外双击应返回 nil"
        )
    }

    // MARK: - 场景 3：反向拖选（从右往左 + 从下往上跨行）

    static func test3ReverseDragAcrossLines() throws {
        print("[TestLiveTextSelection] 场景3: 反向拖选（从右往左 / 从下往上跨行）")
        let line0 = makeMonospaceLine("alpha", x: 0.10, y: 0.15, charWidth: 0.02, height: 0.03)
        let line1 = makeMonospaceLine("beta", x: 0.10, y: 0.25, charWidth: 0.02, height: 0.03)
        let result = PinLiveTextResult(lines: [line0, line1])

        // 1) 同行从右往左：从 'a'(index 4) 右缘拖到 'l'(index 1) 左缘 -> "lpha"
        let rStart = CGPoint(x: line0.glyphs[4].normalizedRect.maxX, y: line0.normalizedRect.midY)
        let rEnd = CGPoint(x: line0.glyphs[1].normalizedRect.minX, y: line0.normalizedRect.midY)
        let a1 = try unwrap(LiveTextSelectionEngine.caretPosition(at: rStart, in: result), "同行反向起点")
        let e1 = try unwrap(LiveTextSelectionEngine.caretPosition(at: rEnd, in: result), "同行反向终点")
        let sameLineRev = LiveTextSelection(anchor: a1, extent: e1)
        try expectEqual(sameLineRev.lower, e1, "lower 应规范化为靠前位置")
        try expectEqual(sameLineRev.upper, a1, "upper 应规范化为靠后位置")
        try expectEqual(LiveTextSelectionEngine.selectedText(for: sameLineRev, in: result), "lpha", "同行反向提取")

        // 2) 从下往上跨行：从 line1 't'(index 2) 后拖到 line0 'l'(index 1) 前 -> "lpha\nbet"
        let bStart = CGPoint(x: line1.glyphs[2].normalizedRect.maxX, y: line1.normalizedRect.midY)
        let bEnd = CGPoint(x: line0.glyphs[1].normalizedRect.minX, y: line0.normalizedRect.midY)
        let a2 = try unwrap(LiveTextSelectionEngine.caretPosition(at: bStart, in: result), "跨行反向起点")
        let e2 = try unwrap(LiveTextSelectionEngine.caretPosition(at: bEnd, in: result), "跨行反向终点")
        let crossRev = LiveTextSelection(anchor: a2, extent: e2)
        try expectEqual(LiveTextSelectionEngine.selectedText(for: crossRev, in: result), "lpha\nbet", "跨行反向提取")
    }

    // MARK: - 场景 4：同视觉行多段排序、空格衔接与三击整行选中

    static func test4SameVisualRowSortingJoinAndTripleClick() throws {
        print("[TestLiveTextSelection] 场景4: 同视觉行多段排序与空格拼接 + 三击整行选中")
        // 故意乱序传入：右侧先、左侧后、第二行在中间
        let segLeft = makeMonospaceLine("id:", x: 0.10, y: 0.202, charWidth: 0.015, height: 0.03)
        let segRight = makeMonospaceLine("1000038513", x: 0.25, y: 0.200, charWidth: 0.015, height: 0.03)
        let row2 = makeMonospaceLine("第二行", x: 0.10, y: 0.30, charWidth: 0.02, height: 0.03)

        let result = PinLiveTextResult(lines: [segRight, row2, segLeft])
        try expectEqual(result.lines.map(\.text), ["id:", "1000038513", "第二行"], "阅读顺序排序")
        try expectEqual(result.transcript, "id: 1000038513\n第二行", "同视觉行空格拼接 + 跨行换行")

        // 三击 segLeft 任意点应选中整条视觉行（segLeft + segRight，不含 row2）
        let triplePoint = CGPoint(x: segLeft.glyphs[1].normalizedRect.midX, y: segLeft.normalizedRect.midY)
        let lineSel = try unwrap(
            LiveTextSelectionEngine.lineSelection(at: triplePoint, in: result),
            "三击应命中整条视觉行"
        )
        try expectEqual(
            lineSel,
            LiveTextSelection(
                anchor: LiveTextPosition(lineIndex: 0, charOffset: 0),
                extent: LiveTextPosition(lineIndex: 1, charOffset: segRight.glyphs.count)
            ),
            "三击应覆盖同视觉行所有段"
        )
        try expectEqual(
            LiveTextSelectionEngine.selectedText(for: lineSel, in: result),
            "id: 1000038513",
            "三击提取同视觉行全部片段"
        )
    }

    // MARK: - 场景 5：全选与空结果边界保护

    static func test5SelectAllAndEmptyBoundaries() throws {
        print("[TestLiveTextSelection] 场景5: 全选与空结果边界保护")
        let empty = PinLiveTextResult(lines: [], qrPayloads: [])
        try expectFalse(empty.hasText, "空结果 hasText 应为 false")
        try expectFalse(empty.hasInteractiveContent, "空结果 hasInteractiveContent 应为 false")
        try expectEqual(empty.transcript, "", "空结果 transcript 应为空")
        try expectNil(LiveTextSelectionEngine.selectAll(in: empty), "空结果全选应返回 nil")
        try expectNil(LiveTextSelectionEngine.caretPosition(at: CGPoint(x: 0.5, y: 0.5), in: empty), "空结果 caret 应返回 nil")
        try expectNil(LiveTextSelectionEngine.wordSelection(at: CGPoint(x: 0.5, y: 0.5), in: empty), "空结果 wordSelection 应返回 nil")
        try expectNil(LiveTextSelectionEngine.lineSelection(at: CGPoint(x: 0.5, y: 0.5), in: empty), "空结果 lineSelection 应返回 nil")
        try expectFalse(LiveTextSelectionEngine.hasText(at: CGPoint(x: 0.5, y: 0.5), in: empty), "空结果 hasText(at:) 应为 false")

        let emptySel = LiveTextSelection(
            anchor: LiveTextPosition(lineIndex: 0, charOffset: 0),
            extent: LiveTextPosition(lineIndex: 0, charOffset: 0)
        )
        try expectEqual(LiveTextSelectionEngine.selectionRects(for: emptySel, in: empty), [], "空选区矩形数组应为空")
        try expectEqual(LiveTextSelectionEngine.selectedText(for: emptySel, in: empty), "", "空选区文本应为空")

        let line1 = makeMonospaceLine("hello", x: 0.10, y: 0.10, charWidth: 0.02, height: 0.03)
        let line2 = makeMonospaceLine("world", x: 0.10, y: 0.20, charWidth: 0.02, height: 0.03)
        let nonEmpty = PinLiveTextResult(lines: [line1, line2])
        let allSel = try unwrap(LiveTextSelectionEngine.selectAll(in: nonEmpty), "非空全选")
        try expectEqual(LiveTextSelectionEngine.selectedText(for: allSel, in: nonEmpty), "hello\nworld", "全选文本")
    }

    // MARK: - 场景 6：选区矩形水平 0 外扩、垂直 ±6% 夹紧

    static func test6SelectionRectsZeroHorizontalInflation() throws {
        print("[TestLiveTextSelection] 场景6: 选区矩形不横向膨胀（左右边界 1:1 对齐首尾被选字符）")
        let line = makeMonospaceLine("\"21373780\"", x: 0.10, y: 0.20, charWidth: 0.012, height: 0.03)
        let result = PinLiveTextResult(lines: [line])

        let sel = LiveTextSelection(
            anchor: LiveTextPosition(lineIndex: 0, charOffset: 1),
            extent: LiveTextPosition(lineIndex: 0, charOffset: 9)
        )
        let rects = LiveTextSelectionEngine.selectionRects(for: sel, in: result)
        try expectEqual(rects.count, 1, "单行选区应返回 1 个矩形")

        let rect = rects[0]
        let expectedMinX = line.glyphs[1].normalizedRect.minX
        let expectedMaxX = line.glyphs[8].normalizedRect.maxX
        try expectApprox(rect.minX, expectedMinX, "选区左缘必须严格贴合 '2' 左缘（不得带到开引号）")
        try expectApprox(rect.maxX, expectedMaxX, "选区右缘必须严格贴合 '0' 右缘（不得带到闭引号）")
        try expectApprox(rect.minY, 0.20 - 0.03 * 0.06, "垂直方向上缘仅呼吸微扩 6%")
        try expectApprox(rect.maxY, 0.23 + 0.03 * 0.06, "垂直方向下缘仅呼吸微扩 6%")
    }

    // MARK: - 场景 7：中文分词回调按词精准选中

    static func test7CJKWordRangeProvider() throws {
        print("[TestLiveTextSelection] 场景7: 中文分词回调按词精准选中")
        // 字符串: "实况文本划词测试" (索引: 0实 1况 2文 3本 4划 5词 6测 7试)
        let line = makeMonospaceLine("实况文本划词测试", x: 0.10, y: 0.40, charWidth: 0.025, height: 0.04)
        let result = PinLiveTextResult(lines: [line])

        let hitPoint = CGPoint(x: line.glyphs[4].normalizedRect.midX, y: line.glyphs[4].normalizedRect.midY)
        let wordSel = try unwrap(
            LiveTextSelectionEngine.wordSelection(at: hitPoint, in: result) { text, offset in
                if text == "实况文本划词测试", (4..<6).contains(offset) {
                    return 4..<6 // 模拟分词器切出 "划词"
                }
                return nil
            },
            "中文分词回调应命中选词"
        )
        try expectEqual(
            LiveTextSelectionEngine.selectedText(for: wordSel, in: result),
            "划词",
            "应严格选中分词器返回的词语范围"
        )

        // 无回调或回调返回非法越界范围时，安全兜底为连续 CJK 字符
        let fallbackSel = try unwrap(
            LiveTextSelectionEngine.wordSelection(at: hitPoint, in: result) { _, _ in
                0..<99 // 越界范围，应被安全忽略
            },
            "越界回调应安全兜底"
        )
        try expectEqual(
            LiveTextSelectionEngine.selectedText(for: fallbackSel, in: result),
            "实况文本划词测试",
            "兜底扩展连续 CJK 字符"
        )
    }

    // MARK: - 场景 8：Vision 英文共享词框细分（回归：\"21373780\" 全词返回同框时仍可精准拖选纯数字）

    static func test8SharedWordBoxSubdivision() throws {
        print("[TestLiveTextSelection] 场景8: Vision 英文共享词框细分 (\"21373780\")")
        let text = "\"21373780\""
        let chars = Array(text)
        let wordBox = CGRect(x: 0.082, y: 0.609, width: 0.336, height: 0.094)
        let rawRects: [CGRect?] = Array(repeating: wordBox, count: chars.count)
        let subdivided = LiveTextSelectionEngine.subdivideSharedWordBoxes(rawRects, characters: chars)

        var glyphs: [LiveTextGlyph] = []
        for i in 0..<chars.count {
            let rect = try unwrap(subdivided[i], "细分后的第 \(i) 个字框不应为 nil")
            glyphs.append(LiveTextGlyph(character: chars[i], normalizedRect: rect))
        }
        let line = LiveTextLine(text: text, normalizedRect: wordBox, glyphs: glyphs)
        let result = PinLiveTextResult(lines: [line])

        // 模拟真实图上从 '2' 左缘 (54/440 ≈ 0.123) 拖到 '0' 右缘 (165/440 ≈ 0.375)
        let anchor = try unwrap(
            LiveTextSelectionEngine.caretPosition(at: CGPoint(x: 54.0 / 440.0, y: 0.656), in: result),
            "起点落位"
        )
        let extent = try unwrap(
            LiveTextSelectionEngine.caretPosition(at: CGPoint(x: 165.0 / 440.0, y: 0.656), in: result),
            "终点落位"
        )
        let dragText = LiveTextSelectionEngine.selectedText(
            for: LiveTextSelection(anchor: anchor, extent: extent),
            in: result
        )
        try expectEqual(dragText, "21373780", "共享词框细分后应精准拖选纯数字 21373780")

        // 已有独立字框（如中文）不应被改动
        let cjkRects: [CGRect?] = [
            CGRect(x: 0.10, y: 0.20, width: 0.03, height: 0.04),
            CGRect(x: 0.13, y: 0.20, width: 0.03, height: 0.04),
        ]
        let preserved = LiveTextSelectionEngine.subdivideSharedWordBoxes(cjkRects, characters: ["检", "查"])
        try expectEqual(preserved[0], cjkRects[0], "独立字框应原样保留")
        try expectEqual(preserved[1], cjkRects[1], "独立字框应原样保留")
    }

    // MARK: - 场景 9：纯 ASCII 代码行全角标点 1:1 还原，含中文行保持原样

    static func test9NormalizeCodeLinePunctuation() throws {
        print("[TestLiveTextSelection] 场景9: 纯代码行全角标点 1:1 还原与中文行保护")
        try expectEqual(
            LiveTextSelectionEngine.normalizeCodeLinePunctuationIfNoCJK("\"newUserUtvsIdList\"：［"),
            "\"newUserUtvsIdList\":[",
            "纯代码行应把全角冒号和方括号 1:1 还原为 ASCII"
        )
        try expectEqual(
            LiveTextSelectionEngine.normalizeCodeLinePunctuationIfNoCJK("］"),
            "]",
            "单独全角右方括号应还原为 ASCII ]"
        )
        let mixed = "transfer=false、xProductUpgrade=true、有 buildNewXProductList 日志（共 2 条）："
        try expectEqual(
            LiveTextSelectionEngine.normalizeCodeLinePunctuationIfNoCJK(mixed),
            mixed,
            "含汉字的混排行必须完整保留所有中文标点"
        )
    }

    // MARK: - 构造与断言辅助

    private static func makeMonospaceLine(
        _ text: String,
        x: CGFloat,
        y: CGFloat,
        charWidth: CGFloat,
        height: CGFloat
    ) -> LiveTextLine {
        var glyphs: [LiveTextGlyph] = []
        glyphs.reserveCapacity(text.count)
        for (i, ch) in text.enumerated() {
            let rect = CGRect(x: x + CGFloat(i) * charWidth, y: y, width: charWidth, height: height)
            glyphs.append(LiveTextGlyph(character: ch, normalizedRect: rect))
        }
        let lineRect = CGRect(x: x, y: y, width: charWidth * CGFloat(text.count), height: height)
        return LiveTextLine(text: text, normalizedRect: lineRect, glyphs: glyphs)
    }

    private enum AssertionError: Error, CustomStringConvertible {
        case failed(String)
        var description: String {
            switch self {
            case .failed(let msg): return msg
            }
        }
    }

    private static func expectEqual<T: Equatable>(_ actual: T, _ expected: T, _ message: String) throws {
        guard actual == expected else {
            throw AssertionError.failed("\(message): 期望 \(expected)，实际 \(actual)")
        }
    }

    private static func expectFalse(_ condition: Bool, _ message: String) throws {
        guard !condition else {
            throw AssertionError.failed("\(message): 期望 false，实际 true")
        }
    }

    private static func expectNil<T>(_ actual: T?, _ message: String) throws {
        guard actual == nil else {
            throw AssertionError.failed("\(message): 期望 nil，实际 \(String(describing: actual))")
        }
    }

    private static func unwrap<T>(_ value: T?, _ message: String) throws -> T {
        guard let value else {
            throw AssertionError.failed("\(message): 期望非 nil")
        }
        return value
    }

    private static func expectApprox(_ actual: CGFloat, _ expected: CGFloat, _ message: String) throws {
        guard abs(actual - expected) < 1e-9 else {
            throw AssertionError.failed("\(message): 期望 \(expected)，实际 \(actual)")
        }
    }
}
