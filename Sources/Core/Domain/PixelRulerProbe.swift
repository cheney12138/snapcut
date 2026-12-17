import CoreGraphics
import Foundation

/// 像素标尺探测轴向
public enum PixelRulerAxis: String, Equatable, Sendable {
    case horizontal
    case vertical
}

/// 像素标尺单轴测量线段
public struct PixelRulerSpan: Equatable, Sendable {
    public let axis: PixelRulerAxis
    /// 1x 逻辑坐标起点与终点（Y-down，相对灰度图左上角；支持 Retina 0.5pt 物理像素精度）
    public let from: CGPoint
    public let to: CGPoint
    /// 逻辑点长度（>= 1）
    public let lengthPt: Int

    public init(axis: PixelRulerAxis, from: CGPoint, to: CGPoint, lengthPt: Int) {
        self.axis = axis
        self.from = from
        self.to = to
        self.lengthPt = lengthPt
    }
}

/// 原生物理分辨率灰度平面（用于 Retina 子像素边缘精修）
public struct PixelRulerNativeGrayPlane: Sendable, Equatable {
    public let width: Int
    public let height: Int
    public let scale: CGFloat
    /// Y-down 行主序 8-bit 灰度亮度（长度 == width * height）
    public let luma: [UInt8]

    public init(width: Int, height: Int, scale: CGFloat, luma: [UInt8]) {
        self.width = width
        self.height = height
        self.scale = scale
        self.luma = luma
    }
}

/// 像素标尺场景缓存（预解析正交表格单元格 + 可选 Retina 原生灰度面）
public struct PixelRulerScene: Sendable {
    public let gray: OrthogonalGrayImage
    /// Y-down 1x 逻辑坐标下的预检表格单元格/外框矩形（去重且按面积升序，最小单元格优先命中）
    public let cellRects: [CGRect]
    public let nativePlane: PixelRulerNativeGrayPlane?

    public init(gray: OrthogonalGrayImage, nativePlane: PixelRulerNativeGrayPlane? = nil) {
        self.gray = gray
        self.nativePlane = nativePlane

        let screenFrame = CGRect(origin: .zero, size: CGSize(width: gray.width, height: gray.height))
        let tables = OrthogonalTableGridAnalyzer.detectTables(
            in: gray,
            screenFrame: screenFrame,
            textLines: []
        )

        var collected: [CGRect] = []
        let gh = CGFloat(gray.height)
        for table in tables {
            for cell in table.cellRects {
                let yDown = CGRect(
                    x: cell.minX,
                    y: gh - cell.maxY,
                    width: cell.width,
                    height: cell.height
                ).standardized
                if yDown.width >= 10, yDown.height >= 10 {
                    Self.appendUniqueRect(yDown, into: &collected)
                }
            }
            let tableYDown = CGRect(
                x: table.tableRect.minX,
                y: gh - table.tableRect.maxY,
                width: table.tableRect.width,
                height: table.tableRect.height
            ).standardized
            if tableYDown.width >= 10, tableYDown.height >= 10 {
                Self.appendUniqueRect(tableYDown, into: &collected)
            }
        }
        collected.sort { ($0.width * $0.height) < ($1.width * $1.height) }
        self.cellRects = collected
    }

    private static func appendUniqueRect(_ rect: CGRect, into list: inout [CGRect]) {
        let duplicate = list.contains { existing in
            abs(existing.minX - rect.minX) < 0.5
                && abs(existing.minY - rect.minY) < 0.5
                && abs(existing.width - rect.width) < 0.5
                && abs(existing.height - rect.height) < 0.5
        }
        if !duplicate {
            list.append(rect)
        }
    }
}

/// 像素标尺四向探测结果
public struct PixelRulerProbeResult: Equatable, Sendable {
    public let anchor: CGPoint
    public let horizontal: PixelRulerSpan?
    public let vertical: PixelRulerSpan?
    /// 主推荐线段（默认优先更紧凑或贴近光标准心的轴，方便单击一键定格为 `.ruler`）
    public let primary: PixelRulerSpan
    /// 锁定的表格单元格或闭合结构容器（Y-down 1x 逻辑坐标）
    public let lockedRect: CGRect?
    /// 是否命中阶段一表格单元格精确锁定
    public let isTableCell: Bool

    public init(
        anchor: CGPoint,
        horizontal: PixelRulerSpan?,
        vertical: PixelRulerSpan?,
        primary: PixelRulerSpan,
        lockedRect: CGRect? = nil,
        isTableCell: Bool = false
    ) {
        self.anchor = anchor
        self.horizontal = horizontal
        self.vertical = vertical
        self.primary = primary
        self.lockedRect = lockedRect
        self.isTableCell = isTableCell
    }
}

/// 纯领域像素标尺探测引擎（零 AppKit / Vision 依赖）。
///
/// 双阶段探测管线：
/// 1. Stage 1：优先命中正交表格单元格并精修四壁内缘（完全无视单元格内部文字笔画干扰）；
/// 2. Stage 2：非表格区使用「双层正交一致性」四向射线探测（支持 `#E5E7EB` 弱边框与实体 UI 边）+ 原生 2x 物理像素精修。
public enum PixelRulerProbe {
    /// 场景级像素探测入口（表格单元格锁 + 双层正交一致性射线 + Retina 子像素精修）
    public static func probe(
        at point: CGPoint,
        in scene: PixelRulerScene,
        maxRayDistance: Int = 900
    ) -> PixelRulerProbeResult? {
        let gray = scene.gray
        guard isValidGray(gray),
              maxRayDistance > 0,
              point.x.isFinite, point.y.isFinite else {
            return nil
        }

        let w = gray.width
        let h = gray.height
        guard point.x >= 0, point.x < CGFloat(w), point.y >= 0, point.y < CGFloat(h) else {
            return nil
        }

        let validNative = validatedNativePlane(scene.nativePlane)

        // Stage 1: Exact Table Cell Lock
        if let cell = matchTableCell(at: point, in: scene.cellRects) {
            return lockTableCell(cell, at: point, gray: gray, nativePlane: validNative)
        }

        // Stage 2: Coherent Structural Border + Container Probe
        return probeViaRays(
            at: point,
            in: gray,
            nativePlane: validNative,
            contrastThreshold: 18,
            maxRayDistance: maxRayDistance
        )
    }

    /// 兼容旧签名的纯灰度图探测入口（复用升级后的双层正交一致性射线引擎）
    public static func probe(
        at point: CGPoint,
        in gray: OrthogonalGrayImage,
        contrastThreshold: Int = 18,
        maxRayDistance: Int = 900
    ) -> PixelRulerProbeResult? {
        guard isValidGray(gray),
              contrastThreshold > 0,
              maxRayDistance > 0,
              point.x.isFinite, point.y.isFinite else {
            return nil
        }

        let px = Int(point.x.rounded())
        let py = Int(point.y.rounded())
        guard px >= 0, px < gray.width, py >= 0, py < gray.height else {
            return nil
        }

        return probeViaRays(
            at: point,
            in: gray,
            nativePlane: nil,
            contrastThreshold: contrastThreshold,
            maxRayDistance: maxRayDistance
        )
    }

    /// 自由手拉测距兜底：自动对齐主轴（水平或垂直），供弱对比渐变背景拖拽测距使用
    public static func axisSnappedLine(
        from start: CGPoint,
        to end: CGPoint
    ) -> (axis: PixelRulerAxis, from: CGPoint, to: CGPoint) {
        let dx = abs(end.x - start.x)
        let dy = abs(end.y - start.y)
        if dx >= dy {
            return (.horizontal, start, CGPoint(x: end.x, y: start.y))
        } else {
            return (.vertical, start, CGPoint(x: start.x, y: end.y))
        }
    }

    // MARK: - 校验辅助

    private static func isValidGray(_ gray: OrthogonalGrayImage) -> Bool {
        guard gray.width > 0, gray.height > 0 else { return false }
        let (expectedCount, overflow) = gray.width.multipliedReportingOverflow(by: gray.height)
        return !overflow
            && gray.luma.count == expectedCount
            && gray.minLuma.count == expectedCount
            && gray.maxLuma.count == expectedCount
    }

    private static func validatedNativePlane(_ plane: PixelRulerNativeGrayPlane?) -> PixelRulerNativeGrayPlane? {
        guard let plane,
              plane.width > 0,
              plane.height > 0,
              plane.scale.isFinite,
              plane.scale >= 1.0 else {
            return nil
        }
        let (expectedCount, overflow) = plane.width.multipliedReportingOverflow(by: plane.height)
        guard !overflow, plane.luma.count == expectedCount else {
            return nil
        }
        return plane
    }

    private static func spanLengthPt(from: CGPoint, to: CGPoint) -> Int {
        max(1, Int(hypot(to.x - from.x, to.y - from.y).rounded()))
    }

    // MARK: - Stage 1：表格单元格精确锁定与四壁精修

    private static func matchTableCell(at point: CGPoint, in cellRects: [CGRect]) -> CGRect? {
        if let exact = cellRects.first(where: { $0.contains(point) }) {
            return exact
        }
        return cellRects.first { $0.insetBy(dx: -0.5, dy: -0.5).contains(point) }
    }

    private static func lockTableCell(
        _ cell: CGRect,
        at point: CGPoint,
        gray: OrthogonalGrayImage,
        nativePlane: PixelRulerNativeGrayPlane?
    ) -> PixelRulerProbeResult? {
        let w = gray.width
        let h = gray.height

        let rawLeft = max(0, min(w - 2, Int(cell.minX.rounded())))
        let rawRight = max(rawLeft + 2, min(w, Int(cell.maxX.rounded())))
        let rawTop = max(0, min(h - 2, Int(cell.minY.rounded())))
        let rawBottom = max(rawTop + 2, min(h, Int(cell.maxY.rounded())))

        var leftEdge = refineCellVerticalWallInGray(
            nearX: rawLeft, isLeftWall: true,
            minBound: max(0, rawLeft - 2),
            maxBound: min(rawRight - 3, rawLeft + 2),
            topY: rawTop, bottomY: rawBottom,
            gray: gray
        )
        var rightEdge = refineCellVerticalWallInGray(
            nearX: rawRight, isLeftWall: false,
            minBound: max(rawLeft + 3, rawRight - 2),
            maxBound: min(w - 1, rawRight + 2),
            topY: rawTop, bottomY: rawBottom,
            gray: gray
        )
        var topEdge = refineCellHorizontalWallInGray(
            nearY: rawTop, isTopWall: true,
            minBound: max(0, rawTop - 2),
            maxBound: min(rawBottom - 3, rawTop + 2),
            leftX: rawLeft, rightX: rawRight,
            gray: gray
        )
        var bottomEdge = refineCellHorizontalWallInGray(
            nearY: rawBottom, isTopWall: false,
            minBound: max(rawTop + 3, rawBottom - 2),
            maxBound: min(h - 1, rawBottom + 2),
            leftX: rawLeft, rightX: rawRight,
            gray: gray
        )

        if let plane = nativePlane {
            let scale = plane.scale
            let pxTop = max(0, min(plane.height - 1, Int((topEdge * scale).rounded())))
            let pxBottom = max(pxTop + 2, min(plane.height, Int((bottomEdge * scale).rounded())))
            let pxLeft = max(0, min(plane.width - 1, Int((leftEdge * scale).rounded())))
            let pxRight = max(pxLeft + 2, min(plane.width, Int((rightEdge * scale).rounded())))

            let ySamples = evenlySpacedIndices(from: pxTop + 4, to: pxBottom - 4, count: 15, fallbackMid: (pxTop + pxBottom) / 2)
            let xSamples = evenlySpacedIndices(from: pxLeft + 4, to: pxRight - 4, count: 15, fallbackMid: (pxLeft + pxRight) / 2)

            if let refined = refineCellWallInNativePlane(
                approxLogical: leftEdge, isLowWall: true, isHorizontalWall: false,
                perpendicularSamples: ySamples, minValid: 0, maxValid: pxRight - 2,
                plane: plane
            ) {
                leftEdge = refined
            }
            if let refined = refineCellWallInNativePlane(
                approxLogical: rightEdge, isLowWall: false, isHorizontalWall: false,
                perpendicularSamples: ySamples, minValid: Int((leftEdge * scale).rounded()) + 2, maxValid: plane.width,
                plane: plane
            ) {
                rightEdge = refined
            }
            if let refined = refineCellWallInNativePlane(
                approxLogical: topEdge, isLowWall: true, isHorizontalWall: true,
                perpendicularSamples: xSamples, minValid: 0, maxValid: pxBottom - 2,
                plane: plane
            ) {
                topEdge = refined
            }
            if let refined = refineCellWallInNativePlane(
                approxLogical: bottomEdge, isLowWall: false, isHorizontalWall: true,
                perpendicularSamples: xSamples, minValid: Int((topEdge * scale).rounded()) + 2, maxValid: plane.height,
                plane: plane
            ) {
                bottomEdge = refined
            }
        }

        let boxW = rightEdge - leftEdge
        let boxH = bottomEdge - topEdge
        guard boxW >= 4, boxH >= 4 else { return nil }

        let refinedRect = CGRect(x: leftEdge, y: topEdge, width: boxW, height: boxH)
        let clampedX = min(max(point.x, leftEdge), rightEdge)
        let clampedY = min(max(point.y, topEdge), bottomEdge)
        let anchor = CGPoint(x: clampedX, y: clampedY)

        let hFrom = CGPoint(x: leftEdge, y: clampedY)
        let hTo = CGPoint(x: rightEdge, y: clampedY)
        let hSpan = PixelRulerSpan(
            axis: .horizontal,
            from: hFrom,
            to: hTo,
            lengthPt: spanLengthPt(from: hFrom, to: hTo)
        )

        let vFrom = CGPoint(x: clampedX, y: topEdge)
        let vTo = CGPoint(x: clampedX, y: bottomEdge)
        let vSpan = PixelRulerSpan(
            axis: .vertical,
            from: vFrom,
            to: vTo,
            lengthPt: spanLengthPt(from: vFrom, to: vTo)
        )

        let minDistY = min(clampedY - topEdge, bottomEdge - clampedY)
        let minDistX = min(clampedX - leftEdge, rightEdge - clampedX)
        let nearTopBottom = minDistY <= boxH * 0.25
        let nearLeftRight = minDistX <= boxW * 0.25

        let primary: PixelRulerSpan
        if nearTopBottom && !nearLeftRight {
            primary = hSpan
        } else if nearLeftRight && !nearTopBottom {
            primary = vSpan
        } else if nearTopBottom && nearLeftRight {
            primary = (minDistY / boxH) <= (minDistX / boxW) ? hSpan : vSpan
        } else {
            primary = hSpan.lengthPt <= vSpan.lengthPt ? hSpan : vSpan
        }

        return PixelRulerProbeResult(
            anchor: anchor,
            horizontal: hSpan,
            vertical: vSpan,
            primary: primary,
            lockedRect: refinedRect,
            isTableCell: true
        )
    }

    private static func refineCellVerticalWallInGray(
        nearX: Int,
        isLeftWall: Bool,
        minBound: Int,
        maxBound: Int,
        topY: Int,
        bottomY: Int,
        gray: OrthogonalGrayImage
    ) -> CGFloat {
        guard minBound <= maxBound, gray.width >= 5 else { return CGFloat(nearX) }
        let ySamples = evenlySpacedIndices(from: topY + 2, to: bottomY - 2, count: 15, fallbackMid: (topY + bottomY) / 2)
        guard !ySamples.isEmpty else { return CGFloat(nearX) }
        let requiredHits = max(2, (ySamples.count * 6) / 10)

        var bestLineX: Int?
        var bestStep: (x: Int, score: Int)?
        let w = gray.width

        for x in max(2, minBound)...min(w - 3, maxBound) {
            var lineHits = 0
            var stepHits = 0
            for y in ySamples {
                let row = y * w
                if isGrayLinePixel(
                    cMin: Int(gray.minLuma[row + x]),
                    u1Min: Int(gray.minLuma[row + x - 1]),
                    d1Min: Int(gray.minLuma[row + x + 1]),
                    u2Min: Int(gray.minLuma[row + x - 2]),
                    d2Min: Int(gray.minLuma[row + x + 2]),
                    cMax: Int(gray.maxLuma[row + x]),
                    u1Max: Int(gray.maxLuma[row + x - 1]),
                    d1Max: Int(gray.maxLuma[row + x + 1]),
                    u2Max: Int(gray.maxLuma[row + x - 2]),
                    d2Max: Int(gray.maxLuma[row + x + 2])
                ) {
                    lineHits += 1
                } else {
                    let outIdx = isLeftWall ? x : x - 1
                    let inIdx = isLeftWall ? x + 1 : x
                    let outPrev = isLeftWall ? x - 1 : x
                    let inNext = isLeftWall ? x + 2 : x - 2
                    let lOut = Int(gray.luma[row + outIdx])
                    let lIn = Int(gray.luma[row + inIdx])
                    if abs(lOut - lIn) >= 6
                        && abs(lOut - Int(gray.luma[row + outPrev])) <= 5
                        && abs(lIn - Int(gray.luma[row + inNext])) <= 5 {
                        stepHits += 1
                    }
                }
            }

            if lineHits >= requiredHits {
                // 左壁取最靠内（最大）的线像素 -> +1；右壁取最靠内（最小）的线像素
                if let current = bestLineX {
                    bestLineX = isLeftWall ? max(current, x) : min(current, x)
                } else {
                    bestLineX = x
                }
            } else if stepHits >= requiredHits {
                if let current = bestStep {
                    if stepHits > current.score || (stepHits == current.score && abs(x - nearX) < abs(current.x - nearX)) {
                        bestStep = (x, stepHits)
                    }
                } else {
                    bestStep = (x, stepHits)
                }
            }
        }

        if let lx = bestLineX {
            return CGFloat(isLeftWall ? lx + 1 : lx)
        }
        if let sx = bestStep?.x {
            return CGFloat(isLeftWall ? sx + 1 : sx)
        }
        return CGFloat(nearX)
    }

    private static func refineCellHorizontalWallInGray(
        nearY: Int,
        isTopWall: Bool,
        minBound: Int,
        maxBound: Int,
        leftX: Int,
        rightX: Int,
        gray: OrthogonalGrayImage
    ) -> CGFloat {
        guard minBound <= maxBound, gray.height >= 5 else { return CGFloat(nearY) }
        let xSamples = evenlySpacedIndices(from: leftX + 2, to: rightX - 2, count: 15, fallbackMid: (leftX + rightX) / 2)
        guard !xSamples.isEmpty else { return CGFloat(nearY) }
        let requiredHits = max(2, (xSamples.count * 6) / 10)

        var bestLineY: Int?
        var bestStep: (y: Int, score: Int)?
        let w = gray.width
        let h = gray.height

        for y in max(2, minBound)...min(h - 3, maxBound) {
            var lineHits = 0
            var stepHits = 0
            let row = y * w
            let rowM1 = (y - 1) * w
            let rowP1 = (y + 1) * w
            let rowM2 = (y - 2) * w
            let rowP2 = (y + 2) * w

            for x in xSamples {
                if isGrayLinePixel(
                    cMin: Int(gray.minLuma[row + x]),
                    u1Min: Int(gray.minLuma[rowM1 + x]),
                    d1Min: Int(gray.minLuma[rowP1 + x]),
                    u2Min: Int(gray.minLuma[rowM2 + x]),
                    d2Min: Int(gray.minLuma[rowP2 + x]),
                    cMax: Int(gray.maxLuma[row + x]),
                    u1Max: Int(gray.maxLuma[rowM1 + x]),
                    d1Max: Int(gray.maxLuma[rowP1 + x]),
                    u2Max: Int(gray.maxLuma[rowM2 + x]),
                    d2Max: Int(gray.maxLuma[rowP2 + x])
                ) {
                    lineHits += 1
                } else {
                    let rOut = isTopWall ? row : rowM1
                    let rIn = isTopWall ? rowP1 : row
                    let rOutPrev = isTopWall ? rowM1 : row
                    let rInNext = isTopWall ? rowP2 : rowM2
                    let lOut = Int(gray.luma[rOut + x])
                    let lIn = Int(gray.luma[rIn + x])
                    if abs(lOut - lIn) >= 6
                        && abs(lOut - Int(gray.luma[rOutPrev + x])) <= 5
                        && abs(lIn - Int(gray.luma[rInNext + x])) <= 5 {
                        stepHits += 1
                    }
                }
            }

            if lineHits >= requiredHits {
                if let current = bestLineY {
                    bestLineY = isTopWall ? max(current, y) : min(current, y)
                } else {
                    bestLineY = y
                }
            } else if stepHits >= requiredHits {
                if let current = bestStep {
                    if stepHits > current.score || (stepHits == current.score && abs(y - nearY) < abs(current.y - nearY)) {
                        bestStep = (y, stepHits)
                    }
                } else {
                    bestStep = (y, stepHits)
                }
            }
        }

        if let ly = bestLineY {
            return CGFloat(isTopWall ? ly + 1 : ly)
        }
        if let sy = bestStep?.y {
            return CGFloat(isTopWall ? sy + 1 : sy)
        }
        return CGFloat(nearY)
    }

    @inline(__always)
    private static func isGrayLinePixel(
        cMin: Int, u1Min: Int, d1Min: Int, u2Min: Int, d2Min: Int,
        cMax: Int, u1Max: Int, d1Max: Int, u2Max: Int, d2Max: Int
    ) -> Bool {
        if min(u1Min, d1Min) - cMin >= 7 { return true }
        if u1Min - cMin >= 7 && d2Min - cMin >= 7 && abs(cMin - d1Min) <= 4 { return true }
        if d1Min - cMin >= 7 && u2Min - cMin >= 7 && abs(cMin - u1Min) <= 4 { return true }

        if cMax - max(u1Max, d1Max) >= 7 { return true }
        if cMax - u1Max >= 7 && cMax - d2Max >= 7 && abs(cMax - d1Max) <= 4 { return true }
        if cMax - d1Max >= 7 && cMax - u2Max >= 7 && abs(cMax - u1Max) <= 4 { return true }
        return false
    }

    /// Stage 1 原生物理像素平面精修：沿垂直采样条从内向外扫描，以多数一致度定位精确内缘
    private static func refineCellWallInNativePlane(
        approxLogical: CGFloat,
        isLowWall: Bool,
        isHorizontalWall: Bool,
        perpendicularSamples: [Int],
        minValid: Int,
        maxValid: Int,
        plane: PixelRulerNativeGrayPlane
    ) -> CGFloat? {
        guard !perpendicularSamples.isEmpty else { return nil }
        let scale = plane.scale
        let approxPx = Int((approxLogical * scale).rounded())
        let radius = max(3, Int(ceil(1.5 * scale)) + 1)
        let w = plane.width
        let h = plane.height
        let required = max(2, (perpendicularSamples.count + 1) / 2)

        if isLowWall {
            // 左/上壁：从内向外（递减）扫描，定位壁像素 c 与内侧像素 c+1 间的真实跳变
            let hi = min(maxValid, approxPx + radius)
            let lo = max(minValid, approxPx - radius)
            guard lo <= hi else { return nil }
            for c in stride(from: hi, through: lo, by: -1) {
                guard c >= 0, c + 1 < (isHorizontalWall ? h : w) else { continue }
                var hits = 0
                for s in perpendicularSamples {
                    let idxC = isHorizontalWall ? c * w + s : s * w + c
                    let idxIn1 = isHorizontalWall ? (c + 1) * w + s : s * w + (c + 1)
                    let idxIn2 = isHorizontalWall ? min(h - 1, c + 2) * w + s : s * w + min(w - 1, c + 2)
                    let pC = Int(plane.luma[idxC])
                    let pIn1 = Int(plane.luma[idxIn1])
                    let pIn2 = Int(plane.luma[idxIn2])
                    if abs(pC - pIn1) >= 7 || (abs(pC - pIn1) >= 4 && abs(pC - pIn2) >= 8) {
                        hits += 1
                    }
                }
                if hits >= required {
                    return CGFloat(c + 1) / scale
                }
            }
        } else {
            // 右/下壁：从内向外（递增）扫描，定位内侧像素 c-1 与壁像素 c 间的真实跳变
            let lo = max(minValid, approxPx - radius)
            let hi = min(maxValid, approxPx + radius)
            guard lo <= hi else { return nil }
            for c in lo...hi {
                guard c >= 1, c < (isHorizontalWall ? h : w) else { continue }
                var hits = 0
                for s in perpendicularSamples {
                    let idxC = isHorizontalWall ? c * w + s : s * w + c
                    let idxIn1 = isHorizontalWall ? (c - 1) * w + s : s * w + (c - 1)
                    let idxIn2 = isHorizontalWall ? max(0, c - 2) * w + s : s * w + max(0, c - 2)
                    let pC = Int(plane.luma[idxC])
                    let pIn1 = Int(plane.luma[idxIn1])
                    let pIn2 = Int(plane.luma[idxIn2])
                    if abs(pC - pIn1) >= 7 || (abs(pC - pIn1) >= 4 && abs(pC - pIn2) >= 8) {
                        hits += 1
                    }
                }
                if hits >= required {
                    return CGFloat(c) / scale
                }
            }
        }
        return nil
    }

    private static func evenlySpacedIndices(from lo: Int, to hi: Int, count: Int, fallbackMid: Int) -> [Int] {
        guard lo <= hi else { return [fallbackMid] }
        let span = hi - lo + 1
        if span <= count {
            return Array(lo...hi)
        }
        var result: [Int] = []
        result.reserveCapacity(count)
        for i in 0..<count {
            result.append(lo + (i * (span - 1)) / (count - 1))
        }
        return result
    }

    // MARK: - Stage 2：双层正交一致性射线探测 + Retina 子像素精修

    private struct RayHit {
        let coordinate: Int
        let isCoherentWall: Bool
    }

    private static func probeViaRays(
        at point: CGPoint,
        in gray: OrthogonalGrayImage,
        nativePlane: PixelRulerNativeGrayPlane?,
        contrastThreshold: Int,
        maxRayDistance: Int
    ) -> PixelRulerProbeResult? {
        let px = Int(point.x.rounded())
        let py = Int(point.y.rounded())
        guard px >= 0, px < gray.width, py >= 0, py < gray.height else {
            return nil
        }

        let anchor: CGPoint
        if let plane = nativePlane {
            let ax = min(max((point.x * plane.scale).rounded() / plane.scale, 0), CGFloat(gray.width) - 1 / plane.scale)
            let ay = min(max((point.y * plane.scale).rounded() / plane.scale, 0), CGFloat(gray.height) - 1 / plane.scale)
            anchor = CGPoint(x: ax, y: ay)
        } else {
            anchor = CGPoint(x: px, y: py)
        }

        let leftHit = castRay(
            fromX: px, fromY: py, dx: -1, dy: 0,
            in: gray, contrastThreshold: contrastThreshold, maxRayDistance: maxRayDistance
        )
        let rightHit = castRay(
            fromX: px, fromY: py, dx: 1, dy: 0,
            in: gray, contrastThreshold: contrastThreshold, maxRayDistance: maxRayDistance
        )
        let topHit = castRay(
            fromX: px, fromY: py, dx: 0, dy: -1,
            in: gray, contrastThreshold: contrastThreshold, maxRayDistance: maxRayDistance
        )
        let bottomHit = castRay(
            fromX: px, fromY: py, dx: 0, dy: 1,
            in: gray, contrastThreshold: contrastThreshold, maxRayDistance: maxRayDistance
        )

        var horizontal: PixelRulerSpan?
        var hCoherent = false
        if let lh = leftHit, let rh = rightHit {
            var leftBoundary = CGFloat(lh.coordinate + 1)
            var rightBoundary = CGFloat(rh.coordinate)
            if rightBoundary - leftBoundary >= 2 && (rightBoundary - leftBoundary) <= CGFloat(maxRayDistance) {
                if let plane = nativePlane {
                    let anchorPx = Int((anchor.x * plane.scale).rounded())
                    let anchorPy = Int((anchor.y * plane.scale).rounded())
                    let hThresh = (lh.isCoherentWall && rh.isCoherentWall) ? 7 : max(10, contrastThreshold / 2)
                    if let refinedL = refineRayWallInNativePlane(
                        approxLogical: leftBoundary, isLowWall: true, isHorizontalWall: false,
                        anchorMainPx: anchorPx, anchorCrossPx: anchorPy,
                        edgeThreshold: hThresh, plane: plane
                    ) {
                        leftBoundary = refinedL
                    }
                    if let refinedR = refineRayWallInNativePlane(
                        approxLogical: rightBoundary, isLowWall: false, isHorizontalWall: false,
                        anchorMainPx: anchorPx, anchorCrossPx: anchorPy,
                        edgeThreshold: hThresh, plane: plane
                    ) {
                        rightBoundary = refinedR
                    }
                }
                let spanDist = rightBoundary - leftBoundary
                if spanDist >= 1.5 && spanDist <= CGFloat(maxRayDistance) {
                    let hFrom = CGPoint(x: leftBoundary, y: anchor.y)
                    let hTo = CGPoint(x: rightBoundary, y: anchor.y)
                    horizontal = PixelRulerSpan(
                        axis: .horizontal,
                        from: hFrom,
                        to: hTo,
                        lengthPt: spanLengthPt(from: hFrom, to: hTo)
                    )
                    hCoherent = lh.isCoherentWall && rh.isCoherentWall
                }
            }
        }

        var vertical: PixelRulerSpan?
        var vCoherent = false
        if let th = topHit, let bh = bottomHit {
            var topBoundary = CGFloat(th.coordinate + 1)
            var bottomBoundary = CGFloat(bh.coordinate)
            if bottomBoundary - topBoundary >= 2 && (bottomBoundary - topBoundary) <= CGFloat(maxRayDistance) {
                if let plane = nativePlane {
                    let anchorPx = Int((anchor.x * plane.scale).rounded())
                    let anchorPy = Int((anchor.y * plane.scale).rounded())
                    let vThresh = (th.isCoherentWall && bh.isCoherentWall) ? 7 : max(10, contrastThreshold / 2)
                    if let refinedT = refineRayWallInNativePlane(
                        approxLogical: topBoundary, isLowWall: true, isHorizontalWall: true,
                        anchorMainPx: anchorPy, anchorCrossPx: anchorPx,
                        edgeThreshold: vThresh, plane: plane
                    ) {
                        topBoundary = refinedT
                    }
                    if let refinedB = refineRayWallInNativePlane(
                        approxLogical: bottomBoundary, isLowWall: false, isHorizontalWall: true,
                        anchorMainPx: anchorPy, anchorCrossPx: anchorPx,
                        edgeThreshold: vThresh, plane: plane
                    ) {
                        bottomBoundary = refinedB
                    }
                }
                let spanDist = bottomBoundary - topBoundary
                if spanDist >= 1.5 && spanDist <= CGFloat(maxRayDistance) {
                    let vFrom = CGPoint(x: anchor.x, y: topBoundary)
                    let vTo = CGPoint(x: anchor.x, y: bottomBoundary)
                    vertical = PixelRulerSpan(
                        axis: .vertical,
                        from: vFrom,
                        to: vTo,
                        lengthPt: spanLengthPt(from: vFrom, to: vTo)
                    )
                    vCoherent = th.isCoherentWall && bh.isCoherentWall
                }
            }
        }

        let primary: PixelRulerSpan
        switch (horizontal, vertical) {
        case let (hSpan?, vSpan?):
            primary = hSpan.lengthPt <= vSpan.lengthPt ? hSpan : vSpan
        case let (hSpan?, nil):
            primary = hSpan
        case let (nil, vSpan?):
            primary = vSpan
        case (nil, nil):
            return nil
        }

        var lockedRect: CGRect?
        if let hSpan = horizontal, let vSpan = vertical, hCoherent && vCoherent {
            let boxW = hSpan.to.x - hSpan.from.x
            let boxH = vSpan.to.y - vSpan.from.y
            if boxW >= 14 && boxH >= 12 && boxW <= 800 && boxH <= 600 {
                lockedRect = CGRect(x: hSpan.from.x, y: vSpan.from.y, width: boxW, height: boxH)
            }
        }

        return PixelRulerProbeResult(
            anchor: anchor,
            horizontal: horizontal,
            vertical: vertical,
            primary: primary,
            lockedRect: lockedRect,
            isTableCell: false
        )
    }

    private static func castRay(
        fromX px: Int,
        fromY py: Int,
        dx: Int,
        dy: Int,
        in gray: OrthogonalGrayImage,
        contrastThreshold: Int,
        maxRayDistance: Int
    ) -> RayHit? {
        let w = gray.width
        let h = gray.height
        let isHorizontalRay = (dx != 0)

        // Tier 1：弱边框/结构壁（11 点法向条 >= 70% 一致，支持 Δ >= 8 的 #E5E7EB 细线）
        let coherentStepThresh = min(contrastThreshold, max(8, contrastThreshold / 2 - 1))
        let coherentHairlineThresh = coherentStepThresh + 1
        let coherentWindowThresh = max(7, coherentStepThresh - 1)

        // Tier 2：强对比实体 UI 边（3 点法向条 >= 2/3 一致，且局部 4pt 陡度 >= 10 防渐变误判）
        let strongHairlineThresh = contrastThreshold + 6
        let strongWindowThresh = min(contrastThreshold, max(10, contrastThreshold / 2))

        for step in 1...maxRayDistance {
            let nx = px + dx * step
            let ny = py + dy * step
            guard nx >= 0, nx < w, ny >= 0, ny < h else {
                break
            }

            let backStep = max(0, step - 4)
            let bx = px + dx * backStep
            let by = py + dy * backStep

            // Tier 1: 11 点正交一致性条（-5...5）
            var valid11 = 0
            var hits11 = 0
            // Tier 2: 3 点法向条（-1...1）
            var valid3 = 0
            var hits3 = 0

            for offset in -5...5 {
                let sx = isHorizontalRay ? nx : px + offset
                let sy = isHorizontalRay ? py + offset : ny
                guard sx >= 0, sx < w, sy >= 0, sy < h else { continue }

                let sPrevX = sx - dx
                let sPrevY = sy - dy
                let sBaseX = isHorizontalRay ? px : sx
                let sBaseY = isHorizontalRay ? sy : py
                let sWinX = isHorizontalRay ? bx : sx
                let sWinY = isHorizontalRay ? sy : by

                let idx = sy * w + sx
                let prevIdx = sPrevY * w + sPrevX
                let baseIdx = sBaseY * w + sBaseX
                let winIdx = sWinY * w + sWinX

                let curLuma = Int(gray.luma[idx])
                let curMin = Int(gray.minLuma[idx])
                let curMax = Int(gray.maxLuma[idx])
                let prevLuma = Int(gray.luma[prevIdx])
                let baseLuma = Int(gray.luma[baseIdx])
                let winLuma = Int(gray.luma[winIdx])

                let stepDelta = abs(curLuma - prevLuma)
                let minStepDelta = abs(curMin - prevLuma)
                let maxStepDelta = abs(curMax - prevLuma)

                let isCoherentSample = stepDelta >= coherentStepThresh
                    || minStepDelta >= coherentHairlineThresh
                    || maxStepDelta >= coherentHairlineThresh
                    || (abs(curLuma - baseLuma) >= coherentHairlineThresh
                        && abs(curLuma - winLuma) >= coherentWindowThresh
                        && stepDelta >= 4)
                    || (abs(curMin - baseLuma) >= coherentHairlineThresh
                        && abs(curMin - winLuma) >= coherentWindowThresh
                        && minStepDelta >= 4)
                    || (abs(curMax - baseLuma) >= coherentHairlineThresh
                        && abs(curMax - winLuma) >= coherentWindowThresh
                        && maxStepDelta >= 4)

                valid11 += 1
                if isCoherentSample {
                    hits11 += 1
                }

                if abs(offset) <= 1 {
                    let isStrongSample = stepDelta >= contrastThreshold
                        || minStepDelta >= strongHairlineThresh
                        || maxStepDelta >= strongHairlineThresh
                        || (abs(curLuma - baseLuma) >= contrastThreshold
                            && abs(curLuma - winLuma) >= strongWindowThresh
                            && stepDelta >= 4)
                        || (abs(curMin - baseLuma) >= strongHairlineThresh
                            && abs(curMin - winLuma) >= strongWindowThresh
                            && minStepDelta >= 4)
                        || (abs(curMax - baseLuma) >= strongHairlineThresh
                            && abs(curMax - winLuma) >= strongWindowThresh
                            && maxStepDelta >= 4)
                    valid3 += 1
                    if isStrongSample {
                        hits3 += 1
                    }
                }
            }

            let coord = isHorizontalRay ? nx : ny
            // >= 70%（内部 11 采样至少 7/11）判定为连续结构壁
            let coherentRequired = valid11 == 11 ? 7 : max(2, (valid11 * 7 + 9) / 10)
            if valid11 >= 3 && hits11 >= coherentRequired {
                return RayHit(coordinate: coord, isCoherentWall: true)
            }

            // >= 2/3（边缘仅 1-2 采样时需全中）判定为高对比实体 UI 边
            let strongRequired = valid3 >= 3 ? 2 : valid3
            if valid3 >= 1 && hits3 >= strongRequired {
                return RayHit(coordinate: coord, isCoherentWall: false)
            }
        }

        return nil
    }

    /// Stage 2 原生物理像素精修：在 1x 命中位置 ±2*scale 物理像素窗内，取 -3...3 法向样本的中位数边缘位置
    private static func refineRayWallInNativePlane(
        approxLogical: CGFloat,
        isLowWall: Bool,
        isHorizontalWall: Bool,
        anchorMainPx: Int,
        anchorCrossPx: Int,
        edgeThreshold: Int,
        plane: PixelRulerNativeGrayPlane
    ) -> CGFloat? {
        let scale = plane.scale
        let w = plane.width
        let h = plane.height
        let mainLimit = isHorizontalWall ? h : w
        let crossLimit = isHorizontalWall ? w : h
        let approxPx = Int((approxLogical * scale).rounded())
        let radius = max(3, Int((2.0 * scale).rounded()))

        var hits: [Int] = []
        hits.reserveCapacity(7)
        var validSamples = 0

        for offset in -3...3 {
            let s = anchorCrossPx + offset
            guard s >= 0, s < crossLimit else { continue }
            validSamples += 1

            if isLowWall {
                let startPx = min(anchorMainPx, min(mainLimit - 2, approxPx + radius))
                let endPx = max(0, approxPx - radius)
                guard endPx <= startPx else { continue }
                for c in stride(from: startPx, through: endPx, by: -1) {
                    let idxC = isHorizontalWall ? c * w + s : s * w + c
                    let idxIn = isHorizontalWall ? (c + 1) * w + s : s * w + (c + 1)
                    let idxIn2 = isHorizontalWall ? min(h - 1, c + 2) * w + s : s * w + min(w - 1, c + 2)
                    let pC = Int(plane.luma[idxC])
                    let pIn = Int(plane.luma[idxIn])
                    let pIn2 = Int(plane.luma[idxIn2])
                    if abs(pC - pIn) >= edgeThreshold || (abs(pC - pIn) >= 4 && abs(pC - pIn2) >= edgeThreshold + 1) {
                        hits.append(c + 1)
                        break
                    }
                }
            } else {
                let startPx = max(anchorMainPx, max(1, approxPx - radius))
                let endPx = min(mainLimit - 1, approxPx + radius)
                guard startPx <= endPx else { continue }
                for c in startPx...endPx {
                    let idxC = isHorizontalWall ? c * w + s : s * w + c
                    let idxIn = isHorizontalWall ? (c - 1) * w + s : s * w + (c - 1)
                    let idxIn2 = isHorizontalWall ? max(0, c - 2) * w + s : s * w + max(0, c - 2)
                    let pC = Int(plane.luma[idxC])
                    let pIn = Int(plane.luma[idxIn])
                    let pIn2 = Int(plane.luma[idxIn2])
                    if abs(pC - pIn) >= edgeThreshold || (abs(pC - pIn) >= 4 && abs(pC - pIn2) >= edgeThreshold + 1) {
                        hits.append(c)
                        break
                    }
                }
            }
        }

        guard validSamples > 0, hits.count >= max(2, (validSamples + 1) / 2) else {
            return nil
        }
        hits.sort()
        let medianPx = hits[hits.count / 2]
        return CGFloat(medianPx) / scale
    }
}
