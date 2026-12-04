import CoreGraphics
import Foundation

/// 单个识别字符的图像归一化包围盒（`0...1`，左上原点 Y-down）。
struct LiveTextGlyph: Sendable, Equatable {
    let character: Character
    let normalizedRect: CGRect
}

/// 单段 OCR 识别行（`0...1`，左上原点 Y-down）。
struct LiveTextLine: Sendable, Equatable {
    let text: String
    let normalizedRect: CGRect
    let glyphs: [LiveTextGlyph]
}

/// 贴图实况文本分析结果（纯值类型，替代 VisionKit `ImageAnalysis`）。
struct PinLiveTextResult: Sendable, Equatable {
    /// 按阅读顺序排列的识别文本段
    let lines: [LiveTextLine]
    /// 识别到的二维码载荷
    let qrPayloads: [String]

    init(lines: [LiveTextLine], qrPayloads: [String] = []) {
        self.lines = LiveTextSelectionEngine.sortLines(lines)
        self.qrPayloads = qrPayloads
    }

    var hasText: Bool { !lines.isEmpty }
    var hasQR: Bool { !qrPayloads.isEmpty }
    var hasInteractiveContent: Bool { hasText || hasQR }

    /// 按阅读顺序拼装全文：同视觉行智能衔接空格，跨视觉行 `\n` 换行。
    var transcript: String {
        LiveTextSelectionEngine.joinSegments(lines.map { ($0, $0.text) })
    }
}

/// 文本选区端点位置：`charOffset` 取值 `0...line.glyphs.count`，表示字符缝隙。
struct LiveTextPosition: Sendable, Equatable, Comparable {
    let lineIndex: Int
    let charOffset: Int

    static func < (lhs: LiveTextPosition, rhs: LiveTextPosition) -> Bool {
        if lhs.lineIndex != rhs.lineIndex {
            return lhs.lineIndex < rhs.lineIndex
        }
        return lhs.charOffset < rhs.charOffset
    }
}

/// 文本选区（保留拖选方向：`anchor` 为起点，`extent` 为当前终点）。
struct LiveTextSelection: Sendable, Equatable {
    let anchor: LiveTextPosition
    let extent: LiveTextPosition

    var lower: LiveTextPosition { min(anchor, extent) }
    var upper: LiveTextPosition { max(anchor, extent) }
    var isEmpty: Bool { anchor == extent }
}

/// 精准划词选区纯算法引擎（零 AppKit / Vision 依赖，全场景可单测）。
enum LiveTextSelectionEngine {
    private enum CharClass {
        case identifier
        case cjk
        case whitespace
        case punctuation
    }

    // MARK: - 纯 ASCII 行全角标点 1:1 还原（保留字符数与字框一一对应）

    /// `zh-Hans` 为主语言时，Vision 偶发把纯代码/JSON 行里的 `:` `[` `]` 等识别为全角标点。
    /// 仅当整行**不含任何 CJK 汉字/假名/谚文**时，做 1:1 字符映射还原为 ASCII，绝不误改中文句子标点。
    static func normalizeCodeLinePunctuationIfNoCJK(_ text: String) -> String {
        guard !text.isEmpty, !text.contains(where: isCJKCharacter) else {
            return text
        }
        var changed = false
        let mapped = text.map { ch -> Character in
            switch ch {
            case "：": changed = true; return ":"
            case "［": changed = true; return "["
            case "］": changed = true; return "]"
            case "（": changed = true; return "("
            case "）": changed = true; return ")"
            case "｛": changed = true; return "{"
            case "｝": changed = true; return "}"
            case "，": changed = true; return ","
            case "；": changed = true; return ";"
            default: return ch
            }
        }
        return changed ? String(mapped) : text
    }

    // MARK: - 共享词框细分（Vision 英文识别器会对整词返回相同包围盒）

    /// Vision 在 `automaticallyDetectsLanguage = true` 下对纯 ASCII 词（如 `"21373780"`）
    /// 常对词内所有字符返回同一个词级矩形。检测到连续 `>= 2` 个字符共享同一包围盒时，
    /// 按字符视觉宽度权重把该词框精确切分为逐字符矩形；已有独立字框（如中文）原样保留。
    static func subdivideSharedWordBoxes(
        _ rawRects: [CGRect?],
        characters: [Character]
    ) -> [CGRect?] {
        guard rawRects.count == characters.count, rawRects.count > 1 else {
            return rawRects
        }
        var result = rawRects
        var i = 0
        while i < result.count {
            guard let base = result[i] else {
                i += 1
                continue
            }
            var j = i + 1
            while j < result.count, let next = result[j], rectsApproximatelyEqual(base, next) {
                j += 1
            }
            let runCount = j - i
            if runCount >= 2 {
                let weights = (i..<j).map { glyphWidthWeight(characters[$0]) }
                let totalWeight = max(0.0001, weights.reduce(0, +))
                var cursorX = base.minX
                for offset in 0..<runCount {
                    let w = base.width * (weights[offset] / totalWeight)
                    let endX = offset == runCount - 1 ? base.maxX : cursorX + w
                    result[i + offset] = CGRect(
                        x: cursorX,
                        y: base.minY,
                        width: max(0, endX - cursorX),
                        height: base.height
                    )
                    cursorX = endX
                }
            }
            i = j
        }
        return result
    }

    private static func rectsApproximatelyEqual(_ a: CGRect, _ b: CGRect) -> Bool {
        let eps: CGFloat = 1e-4
        return abs(a.minX - b.minX) < eps
            && abs(a.maxX - b.maxX) < eps
            && abs(a.minY - b.minY) < eps
            && abs(a.maxY - b.maxY) < eps
    }

    /// 温和字符宽权：兼顾等宽代码（JSON/ID）与比例英文字体，误差控制在 1~2px 内。
    private static func glyphWidthWeight(_ character: Character) -> CGFloat {
        if isCJKCharacter(character) { return 1.55 }
        guard character.unicodeScalars.count == 1, let scalar = character.unicodeScalars.first else {
            return 1.0
        }
        switch scalar.value {
        case 0x20: // space
            return 0.65
        case 0x21, 0x27, 0x2C, 0x2E, 0x3A, 0x3B, 0x7C, 0x69, 0x6C, 0x49: // ! ' , . : ; | i l I
            return 0.72
        case 0x22, 0x28, 0x29, 0x5B, 0x5D, 0x7B, 0x7D, 0x66, 0x6A, 0x72, 0x74: // " ( ) [ ] { } f j r t
            return 0.85
        case 0x4D, 0x57, 0x6D, 0x77: // M W m w
            return 1.22
        default:
            return 1.0
        }
    }

    // MARK: - 排序与视觉行聚类

    /// 垂直重叠超过较矮行高 50% 视为同一视觉行。
    static func sameVisualRow(_ a: LiveTextLine, _ b: LiveTextLine) -> Bool {
        let overlap = min(a.normalizedRect.maxY, b.normalizedRect.maxY)
            - max(a.normalizedRect.minY, b.normalizedRect.minY)
        guard overlap > 0 else { return false }
        let shorter = min(a.normalizedRect.height, b.normalizedRect.height)
        return shorter > 0 && overlap > 0.5 * shorter
    }

    /// 先按视觉行聚类，行间按 `minY` 升序，同行内按 `minX` 升序。
    static func sortLines(_ lines: [LiveTextLine]) -> [LiveTextLine] {
        guard lines.count > 1 else { return lines }

        let preSorted = lines.sorted {
            ($0.normalizedRect.minY, $0.normalizedRect.minX)
                < ($1.normalizedRect.minY, $1.normalizedRect.minX)
        }

        var rows: [[LiveTextLine]] = []
        for line in preSorted {
            if let lastRow = rows.last, let anchor = lastRow.first, sameVisualRow(anchor, line) {
                rows[rows.count - 1].append(line)
            } else {
                rows.append([line])
            }
        }

        return rows
            .sorted { lhs, rhs in
                let lhsMinY = lhs.map(\.normalizedRect.minY).min() ?? 0
                let rhsMinY = rhs.map(\.normalizedRect.minY).min() ?? 0
                return lhsMinY < rhsMinY
            }
            .flatMap { row in
                row.sorted {
                    ($0.normalizedRect.minX, $0.normalizedRect.minY)
                        < ($1.normalizedRect.minX, $1.normalizedRect.minY)
                }
            }
    }

    // MARK: - 光标与命中检测

    /// 用于 I-beam 光标判定（含克制的垂直 15% 行高 / 水平 0.004 容差）。
    static func hasText(at normalizedPoint: CGPoint, in result: PinLiveTextResult) -> Bool {
        let hTol: CGFloat = 0.004
        for line in result.lines {
            let rect = line.normalizedRect
            let vTol = rect.height * 0.15
            let expanded = CGRect(
                x: rect.minX - hTol,
                y: rect.minY - vTol,
                width: rect.width + hTol * 2,
                height: rect.height + vTol * 2
            )
            if expanded.contains(normalizedPoint) {
                return true
            }
        }
        return false
    }

    /// 鼠标点对应的精确字符缝隙位置。
    static func caretPosition(at normalizedPoint: CGPoint, in result: PinLiveTextResult) -> LiveTextPosition? {
        guard !result.lines.isEmpty else { return nil }
        let rows = visualRows(in: result.lines)
        guard let firstRow = rows.first, let lastRow = rows.last else { return nil }

        let firstRowSpan = verticalSpan(of: firstRow)
        let firstTol = max(0.002, (firstRowSpan.maxY - firstRowSpan.minY) * 0.25)
        if normalizedPoint.y < firstRowSpan.minY - firstTol {
            return LiveTextPosition(lineIndex: 0, charOffset: 0)
        }

        let lastRowSpan = verticalSpan(of: lastRow)
        let lastTol = max(0.002, (lastRowSpan.maxY - lastRowSpan.minY) * 0.25)
        if normalizedPoint.y > lastRowSpan.maxY + lastTol {
            let lastIdx = result.lines.count - 1
            return LiveTextPosition(lineIndex: lastIdx, charOffset: result.lines[lastIdx].glyphs.count)
        }

        let targetRow = selectVisualRow(atY: normalizedPoint.y, rows: rows)
        let targetSegment = selectSegment(atX: normalizedPoint.x, in: targetRow)
        let line = targetSegment.line
        let lineIndex = targetSegment.index

        for (i, glyph) in line.glyphs.enumerated() {
            if normalizedPoint.x < glyph.normalizedRect.midX {
                return LiveTextPosition(lineIndex: lineIndex, charOffset: i)
            }
        }
        return LiveTextPosition(lineIndex: lineIndex, charOffset: line.glyphs.count)
    }

    /// 严格命中具体字符（允许轻微垂直容差，横向要求在行水平范围内），用于双击精准选词。
    static func hitGlyph(at normalizedPoint: CGPoint, in result: PinLiveTextResult) -> (lineIndex: Int, glyphIndex: Int)? {
        var bestLine: (index: Int, line: LiveTextLine, dy: CGFloat)?

        for (lineIndex, line) in result.lines.enumerated() {
            guard !line.glyphs.isEmpty else { continue }
            let rect = line.normalizedRect
            let vTol = rect.height * 0.20
            guard normalizedPoint.y >= rect.minY - vTol,
                  normalizedPoint.y <= rect.maxY + vTol,
                  normalizedPoint.x >= rect.minX,
                  normalizedPoint.x <= rect.maxX else {
                continue
            }
            let dy = abs(normalizedPoint.y - rect.midY)
            if bestLine == nil || dy < bestLine!.dy {
                bestLine = (lineIndex, line, dy)
            }
        }

        guard let hit = bestLine else { return nil }
        let glyphs = hit.line.glyphs

        // 优先直接命中字框水平区间；若有缝隙或微叠，按最近 midX 定位
        var directBest: (index: Int, dx: CGFloat)?
        var nearestBest: (index: Int, dx: CGFloat)?
        for (i, glyph) in glyphs.enumerated() {
            let dx = abs(normalizedPoint.x - glyph.normalizedRect.midX)
            if normalizedPoint.x >= glyph.normalizedRect.minX && normalizedPoint.x <= glyph.normalizedRect.maxX {
                if directBest == nil || dx < directBest!.dx {
                    directBest = (i, dx)
                }
            }
            if nearestBest == nil || dx < nearestBest!.dx {
                nearestBest = (i, dx)
            }
        }

        guard let chosen = directBest ?? nearestBest else { return nil }
        return (hit.index, chosen.index)
    }

    // MARK: - 双击按词 / 三击整行 / 全选

    /// 双击按词选中：ASCII 标识符/纯数字边界严格隔离引号与标点，CJK 支持外部词边界回调。
    static func wordSelection(
        at normalizedPoint: CGPoint,
        in result: PinLiveTextResult,
        cjkWordRangeProvider: ((String, Int) -> Range<Int>?)? = nil
    ) -> LiveTextSelection? {
        guard let hit = hitGlyph(at: normalizedPoint, in: result) else { return nil }
        let line = result.lines[hit.lineIndex]
        let glyphs = line.glyphs
        let glyphIndex = hit.glyphIndex
        let charClass = classify(glyphs[glyphIndex].character)

        let range: Range<Int>
        switch charClass {
        case .identifier, .whitespace:
            var start = glyphIndex
            while start > 0, classify(glyphs[start - 1].character) == charClass {
                start -= 1
            }
            var end = glyphIndex + 1
            while end < glyphs.count, classify(glyphs[end].character) == charClass {
                end += 1
            }
            range = start..<end

        case .cjk:
            if let provided = cjkWordRangeProvider?(line.text, glyphIndex),
               provided.lowerBound >= 0,
               provided.upperBound <= glyphs.count,
               provided.contains(glyphIndex) {
                range = provided
            } else {
                var start = glyphIndex
                while start > 0, classify(glyphs[start - 1].character) == .cjk {
                    start -= 1
                }
                var end = glyphIndex + 1
                while end < glyphs.count, classify(glyphs[end].character) == .cjk {
                    end += 1
                }
                range = start..<end
            }

        case .punctuation:
            range = glyphIndex..<(glyphIndex + 1)
        }

        return LiveTextSelection(
            anchor: LiveTextPosition(lineIndex: hit.lineIndex, charOffset: range.lowerBound),
            extent: LiveTextPosition(lineIndex: hit.lineIndex, charOffset: range.upperBound)
        )
    }

    /// 三击选中整条视觉行（包含同一视觉行拆出的所有水平片段）。
    static func lineSelection(at normalizedPoint: CGPoint, in result: PinLiveTextResult) -> LiveTextSelection? {
        guard !result.lines.isEmpty else { return nil }
        let targetIndex: Int
        if let hit = hitGlyph(at: normalizedPoint, in: result) {
            targetIndex = hit.lineIndex
        } else if let caret = caretPosition(at: normalizedPoint, in: result) {
            targetIndex = caret.lineIndex
        } else {
            return nil
        }

        let rows = visualRows(in: result.lines)
        guard let row = rows.first(where: { $0.contains { $0.index == targetIndex } }),
              let first = row.first,
              let last = row.last else {
            return nil
        }

        return LiveTextSelection(
            anchor: LiveTextPosition(lineIndex: first.index, charOffset: 0),
            extent: LiveTextPosition(lineIndex: last.index, charOffset: last.line.glyphs.count)
        )
    }

    /// 全选所有可读文字。
    static func selectAll(in result: PinLiveTextResult) -> LiveTextSelection? {
        guard !result.lines.isEmpty else { return nil }
        let lastIdx = result.lines.count - 1
        let anchor = LiveTextPosition(lineIndex: 0, charOffset: 0)
        let extent = LiveTextPosition(lineIndex: lastIdx, charOffset: result.lines[lastIdx].glyphs.count)
        let selection = LiveTextSelection(anchor: anchor, extent: extent)
        return selection.isEmpty ? nil : selection
    }

    /// 合并锚点选区与当前扩展选区（用于双击/三击后拖选扩展）。
    static func union(_ anchorSelection: LiveTextSelection, _ currentSelection: LiveTextSelection) -> LiveTextSelection {
        let lower = min(anchorSelection.lower, currentSelection.lower)
        let upper = max(anchorSelection.upper, currentSelection.upper)
        if currentSelection.lower < anchorSelection.lower {
            return LiveTextSelection(anchor: anchorSelection.upper, extent: lower)
        }
        return LiveTextSelection(anchor: lower, extent: upper)
    }

    // MARK: - 选区矩形与文本提取

    /// 计算选区在图像归一化坐标系中的绘制矩形：水平 0 外扩（1:1 对齐真实字框），垂直 ±6% 呼吸微扩并夹紧 `[0, 1]`。
    static func selectionRects(for selection: LiveTextSelection, in result: PinLiveTextResult) -> [CGRect] {
        guard !selection.isEmpty, !result.lines.isEmpty else { return [] }
        let lower = selection.lower
        let upper = selection.upper
        let startLine = max(0, lower.lineIndex)
        let endLine = min(result.lines.count - 1, upper.lineIndex)
        guard startLine <= endLine else { return [] }

        var rects: [CGRect] = []
        rects.reserveCapacity(endLine - startLine + 1)

        for lineIdx in startLine...endLine {
            let glyphs = result.lines[lineIdx].glyphs
            let startChar = lineIdx == lower.lineIndex ? max(0, min(lower.charOffset, glyphs.count)) : 0
            let endChar = lineIdx == upper.lineIndex ? max(0, min(upper.charOffset, glyphs.count)) : glyphs.count
            guard startChar < endChar else { continue }

            var unionRect = glyphs[startChar].normalizedRect
            for i in (startChar + 1)..<endChar {
                unionRect = unionRect.union(glyphs[i].normalizedRect)
            }

            let vPad = unionRect.height * 0.06
            let minX = min(max(0, unionRect.minX), 1)
            let maxX = min(max(minX, unionRect.maxX), 1)
            let minY = min(max(0, unionRect.minY - vPad), 1)
            let maxY = min(max(minY, unionRect.maxY + vPad), 1)

            rects.append(CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY))
        }

        return rects
    }

    /// 提取选区对应的文本，按视觉行规则衔接空格与换行。
    static func selectedText(for selection: LiveTextSelection, in result: PinLiveTextResult) -> String {
        guard !selection.isEmpty, !result.lines.isEmpty else { return "" }
        let lower = selection.lower
        let upper = selection.upper
        let startLine = max(0, lower.lineIndex)
        let endLine = min(result.lines.count - 1, upper.lineIndex)
        guard startLine <= endLine else { return "" }

        var pieces: [(line: LiveTextLine, text: String)] = []
        pieces.reserveCapacity(endLine - startLine + 1)

        for lineIdx in startLine...endLine {
            let line = result.lines[lineIdx]
            let glyphs = line.glyphs
            let startChar = lineIdx == lower.lineIndex ? max(0, min(lower.charOffset, glyphs.count)) : 0
            let endChar = lineIdx == upper.lineIndex ? max(0, min(upper.charOffset, glyphs.count)) : glyphs.count
            guard startChar < endChar else { continue }

            let substring = String(glyphs[startChar..<endChar].map(\.character))
            pieces.append((line, substring))
        }

        return joinSegments(pieces)
    }

    // MARK: - 内部辅助

    fileprivate static func joinSegments(_ pieces: [(line: LiveTextLine, text: String)]) -> String {
        guard let first = pieces.first else { return "" }
        var output = first.text
        var prevLine = first.line

        for item in pieces.dropFirst() {
            if sameVisualRow(prevLine, item.line) {
                appendOnSameRow(&output, segment: item.text)
            } else {
                output += "\n" + item.text
            }
            prevLine = item.line
        }
        return output
    }

    private static func appendOnSameRow(_ output: inout String, segment: String) {
        guard !output.isEmpty else {
            output = segment
            return
        }
        guard let last = output.last, let first = segment.first else {
            output += segment
            return
        }
        if last.isWhitespace || first.isWhitespace || isCJKForSpacing(last) || isCJKForSpacing(first) {
            output += segment
        } else {
            output += " " + segment
        }
    }

    private static func visualRows(in lines: [LiveTextLine]) -> [[(index: Int, line: LiveTextLine)]] {
        var rows: [[(index: Int, line: LiveTextLine)]] = []
        for (idx, line) in lines.enumerated() {
            if let lastRow = rows.last, let anchor = lastRow.first?.line, sameVisualRow(anchor, line) {
                rows[rows.count - 1].append((idx, line))
            } else {
                rows.append([(idx, line)])
            }
        }
        return rows
    }

    private static func verticalSpan(of row: [(index: Int, line: LiveTextLine)]) -> (minY: CGFloat, maxY: CGFloat, midY: CGFloat) {
        let minY = row.map(\.line.normalizedRect.minY).min() ?? 0
        let maxY = row.map(\.line.normalizedRect.maxY).max() ?? 0
        return (minY, maxY, (minY + maxY) * 0.5)
    }

    private static func selectVisualRow(
        atY y: CGFloat,
        rows: [[(index: Int, line: LiveTextLine)]]
    ) -> [(index: Int, line: LiveTextLine)] {
        var containingCandidate: (row: [(index: Int, line: LiveTextLine)], dy: CGFloat)?
        var fallbackCandidate: (row: [(index: Int, line: LiveTextLine)], dy: CGFloat)?

        for row in rows {
            let span = verticalSpan(of: row)
            let height = max(0.001, span.maxY - span.minY)
            let tol = height * 0.25
            let dy = abs(y - span.midY)

            if y >= span.minY - tol && y <= span.maxY + tol {
                if containingCandidate == nil || dy < containingCandidate!.dy {
                    containingCandidate = (row, dy)
                }
            }
            if fallbackCandidate == nil || dy < fallbackCandidate!.dy {
                fallbackCandidate = (row, dy)
            }
        }

        return (containingCandidate ?? fallbackCandidate)!.row
    }

    private static func selectSegment(
        atX x: CGFloat,
        in row: [(index: Int, line: LiveTextLine)]
    ) -> (index: Int, line: LiveTextLine) {
        var best = row[0]
        var bestDist = horizontalDistance(x, to: best.line.normalizedRect)
        for item in row.dropFirst() {
            let dist = horizontalDistance(x, to: item.line.normalizedRect)
            if dist < bestDist {
                best = item
                bestDist = dist
            }
        }
        return best
    }

    private static func horizontalDistance(_ x: CGFloat, to rect: CGRect) -> CGFloat {
        if x < rect.minX { return rect.minX - x }
        if x > rect.maxX { return x - rect.maxX }
        return 0
    }

    private static func classify(_ character: Character) -> CharClass {
        if character.isWhitespace {
            return .whitespace
        }
        if character.unicodeScalars.count == 1, let scalar = character.unicodeScalars.first {
            let v = scalar.value
            if (0x30...0x39).contains(v) || (0x41...0x5A).contains(v) || (0x61...0x7A).contains(v) || v == 0x5F {
                return .identifier
            }
        }
        if isCJKCharacter(character) {
            return .cjk
        }
        return .punctuation
    }

    private static func isCJKCharacter(_ character: Character) -> Bool {
        character.unicodeScalars.allSatisfy { scalar in
            let v = scalar.value
            return (0x4E00...0x9FFF).contains(v)
                || (0x3400...0x4DBF).contains(v)
                || (0x20000...0x2EBEF).contains(v)
                || (0xF900...0xFAFF).contains(v)
                || (0x3040...0x30FF).contains(v)
                || (0xAC00...0xD7AF).contains(v)
        }
    }

    private static func isCJKForSpacing(_ character: Character) -> Bool {
        character.unicodeScalars.allSatisfy { scalar in
            let v = scalar.value
            return (0x4E00...0x9FFF).contains(v)
                || (0x3400...0x4DBF).contains(v)
                || (0x20000...0x2EBEF).contains(v)
                || (0xF900...0xFAFF).contains(v)
                || (0x3000...0x30FF).contains(v)
                || (0xAC00...0xD7AF).contains(v)
                || (0xFF00...0xFFEF).contains(v)
        }
    }
}
