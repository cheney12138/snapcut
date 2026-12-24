import CoreGraphics
import Foundation
import os

/// 1x 逻辑分辨率双通道灰度图（无损保留 0.5pt 细线与明暗台阶）。
///
/// 约定：
/// - `y = 0` 为屏幕顶部（Y 向下），行主序，长度为 `width * height`；
/// - `luma` 为逻辑点平均亮度（0...255），用于明暗台阶与平滑度校验；
/// - `minLuma` 为逻辑点 2x2 采样块最小亮度（亮底 0.5pt 暗细线不丢失）；
/// - `maxLuma` 为逻辑点 2x2 采样块最大亮度（暗底 0.5pt 亮细线不丢失）。
public struct OrthogonalGrayImage: Sendable {
    public let width: Int
    public let height: Int
    /// 逻辑点平均亮度（0...255），行主序，y = 0 为屏幕顶部（Y-down）
    public let luma: [UInt8]
    /// 逻辑点 2x2 采样块最小亮度（无损保留亮底 0.5pt 暗细线）
    public let minLuma: [UInt8]
    /// 逻辑点 2x2 采样块最大亮度（无损保留暗底 0.5pt 亮细线）
    public let maxLuma: [UInt8]

    fileprivate struct VerdictKey: Hashable, Sendable {
        let x0: Int
        let y0: Int
        let x1: Int
        let y1: Int
    }

    private final class VerdictCache: Sendable {
        private static let maxEntries = 2048
        private let lock = OSAllocatedUnfairLock<[VerdictKey: VisualBoundsVerdict]>(initialState: [:])

        func get(_ key: VerdictKey) -> VisualBoundsVerdict? {
            lock.withLock { $0[key] }
        }

        func set(_ value: VisualBoundsVerdict, for key: VerdictKey) {
            lock.withLock { dict in
                if dict.count >= Self.maxEntries && dict[key] == nil {
                    dict.removeAll(keepingCapacity: true)
                }
                dict[key] = value
            }
        }
    }

    /// 绑定当前灰度图实例生命周期的可见边界验真缓存（会话结束随图像自动释放，零全局状态）。
    private let verdictCache = VerdictCache()

    public init(width: Int, height: Int, luma: [UInt8], minLuma: [UInt8], maxLuma: [UInt8]) {
        self.width = width
        self.height = height
        self.luma = luma
        self.minLuma = minLuma
        self.maxLuma = maxLuma
    }

    fileprivate func cachedVisualBoundsVerdict(for key: VerdictKey) -> VisualBoundsVerdict? {
        verdictCache.get(key)
    }

    fileprivate func storeVisualBoundsVerdict(_ verdict: VisualBoundsVerdict, for key: VerdictKey) {
        verdictCache.set(verdict, for: key)
    }
}

/// 矩形在像素图中的可见边界与切字风险验真结果
public struct VisualBoundsVerdict: Sendable, Equatable {
    /// 矩形四周是否存在肉眼可见的边框线、分割线或内外底色差
    public let hasVisibleBounds: Bool
    /// 矩形边框是否明显拦腰穿过高对比度文字笔画（典型 Electron/Chromium Zoom 错位框）
    public let clipsText: Bool
    /// 四边可见边界覆盖度汇总（0...4，便于观测与调试）
    public let borderScore: Double

    public init(hasVisibleBounds: Bool, clipsText: Bool, borderScore: Double) {
        self.hasVisibleBounds = hasVisibleBounds
        self.clipsText = clipsText
        self.borderScore = borderScore
    }
}

/// 纯领域正交表格网格分析器（零 AppKit / Vision 依赖）。
///
/// 在整屏 1x 对比度保留灰度图上直接识别：
/// 1. 标准正交网格表（全外框表 / 含合并单元格 Colspan·Rowspan 表 / 开边表）；
/// 2. 现代 Web 无竖线横线表与经典三线表（结合文本行切分数据行并推导列走廊）。
public enum OrthogonalTableGridAnalyzer {
    // MARK: - 算法常量

    private static let lineDeltaThreshold = 7
    private static let stepDeltaThreshold = 6
    private static let stepFlatTolerance = 5
    private static let smoothTolerance = 18
    private static let thickSameSignTolerance = 4

    private static let maxGap = 3
    private static let minHSpan = 80
    private static let minVSpan = 36
    private static let minHitRatioPercent = 80

    private static let thickMergeMaxDistance = 3
    private static let thickMergeMinOverlapPercent = 72

    private static let connectMargin = 5
    private static let clusterBandTolerance = 5
    private static let endpointConsensusTolerance = 6
    private static let openEdgeThreshold = 12
    private static let boundaryMatchMargin = 8

    private static let minRowHeight = 14
    private static let minColumnWidth = 16
    private static let minTableWidth = 100
    private static let minTableHeight = 40
    private static let maxRowCount = 80
    private static let maxColumnCount = 30
    private static let minHorizontalCoveragePercent = 35
    private static let minVerticalCoveragePercent = 30

    private static let wallCheckMargin = 3
    private static let wallHitPercent = 55

    private static let borderlessMinSpan = 140
    private static let borderlessEndpointTolerance = 14
    private static let borderlessOverlapPercent = 88
    private static let borderlessMinInterval = 14
    private static let borderlessMaxInterval = 160
    private static let threeLineHeaderMin = 16
    private static let threeLineHeaderMax = 80
    private static let threeLineBodyMin = 40
    private static let gutterMinWidth = 10
    private static let gutterMinColWidth = 28

    // MARK: - 内部线段结构

    private struct HSegment {
        var y: Int
        var x0: Int
        var x1: Int
        var strength: Int
        var isLine: Bool
    }

    private struct VSegment {
        var x: Int
        var y0: Int
        var y1: Int
        var strength: Int
        var isLine: Bool
    }

    private struct HCluster {
        var y: Int
        var x0: Int
        var x1: Int
        var score: Int
        var segmentIndices: [Int]
    }

    private struct VCluster {
        var x: Int
        var y0: Int
        var y1: Int
        var score: Int
        var segmentIndices: [Int]
    }

    private struct LocalTableResult {
        let x0: Int
        let y0: Int
        let x1: Int
        let y1: Int
        let table: DetectedVisualTable
    }

    // MARK: - 公开入口

    /// 从整屏 1x 对比度保留灰度图中直接识别所有标准正交表格（全框表 / 含合并单元格表 / 开边表 / 三线表与无竖线表）。
    /// - Parameters:
    ///   - gray: 1x 逻辑分辨率双通道灰度图（y = 0 对应 screenFrame.maxY，Y 向下）
    ///   - screenFrame: 该屏 AppKit 全局 frame（Y 向上）
    ///   - textLines: 可选的文本行（AppKit 全局 Y-up 坐标），用于三线表数据行切分与无竖线表的稳定列走廊推导
    /// - Returns: AppKit 全局 Y-up 坐标的 `DetectedVisualTable` 数组
    public static func detectTables(
        in gray: OrthogonalGrayImage,
        screenFrame: CGRect,
        textLines: [CGRect] = []
    ) -> [DetectedVisualTable] {
        let width = gray.width
        let height = gray.height
        let expectedCount = width * height
        guard width >= minTableWidth, height >= minTableHeight,
              screenFrame.width > 0, screenFrame.height > 0,
              gray.luma.count == expectedCount,
              gray.minLuma.count == expectedCount,
              gray.maxLuma.count == expectedCount
        else { return [] }

        let scaleX = screenFrame.width / CGFloat(width)
        let scaleY = screenFrame.height / CGFloat(height)

        func toGlobalRect(x0: Int, y0: Int, x1: Int, y1: Int) -> CGRect {
            CGRect(
                x: screenFrame.minX + CGFloat(x0) * scaleX,
                y: screenFrame.maxY - CGFloat(y1) * scaleY,
                width: CGFloat(x1 - x0) * scaleX,
                height: CGFloat(y1 - y0) * scaleY
            )
        }

        let localTextLines: [CGRect] = textLines.compactMap { r in
            guard !r.isNull, !r.isInfinite, r.width > 0, r.height > 0 else { return nil }
            let local = CGRect(
                x: (r.minX - screenFrame.minX) / scaleX,
                y: (screenFrame.maxY - r.maxY) / scaleY,
                width: r.width / scaleX,
                height: r.height / scaleY
            )
            guard local.maxX > 0, local.minX < CGFloat(width),
                  local.maxY > 0, local.minY < CGFloat(height)
            else { return nil }
            return local
        }

        return gray.luma.withUnsafeBufferPointer { lumaBuf in
            gray.minLuma.withUnsafeBufferPointer { minBuf in
                gray.maxLuma.withUnsafeBufferPointer { maxBuf in
                    guard let lumaPtr = lumaBuf.baseAddress,
                          let minPtr = minBuf.baseAddress,
                          let maxPtr = maxBuf.baseAddress
                    else { return [] }

                    // 阶段 A：有符号平滑正交线段提取 + 相邻粗线合并
                    let hSegments = mergeThickHSements(
                        extractHorizontalSegments(
                            width: width, height: height,
                            luma: lumaPtr, minLuma: minPtr, maxLuma: maxPtr
                        )
                    )
                    let vSegments = mergeThickVSegments(
                        extractVerticalSegments(
                            width: width, height: height,
                            luma: lumaPtr, minLuma: minPtr, maxLuma: maxPtr
                        )
                    )

                    var results: [LocalTableResult] = []
                    var hConsumed = [Bool](repeating: false, count: hSegments.count)

                    // 阶段 B 路径 1：正交网格表聚类 + 防串连裁边 + 合并单元格拓扑还原
                    if hSegments.count >= 2 && vSegments.count >= 2 {
                        let gridTables = detectOrthogonalGridTables(
                            width: width,
                            height: height,
                            luma: lumaPtr,
                            minLuma: minPtr,
                            maxLuma: maxPtr,
                            hSegments: hSegments,
                            vSegments: vSegments,
                            hConsumed: &hConsumed,
                            toGlobalRect: toGlobalRect
                        )
                        results.append(contentsOf: gridTables)
                    }

                    // 阶段 B 路径 2：三线表 / 无竖线现代 Web 表格
                    let borderlessTables = detectBorderlessTables(
                        width: width,
                        height: height,
                        hSegments: hSegments,
                        hConsumed: hConsumed,
                        localTextLines: localTextLines,
                        existingTables: results,
                        toGlobalRect: toGlobalRect
                    )
                    results.append(contentsOf: borderlessTables)

                    return results.map(\.table)
                }
            }
        }
    }

    /// 极速评估全局矩形在 1x 对比度保留灰度图上的可见边界与切字风险（< 0.05ms）。
    public static func evaluateVisualBounds(
        of rectGlobal: CGRect,
        in gray: OrthogonalGrayImage,
        screenFrame: CGRect
    ) -> VisualBoundsVerdict {
        let width = gray.width
        let height = gray.height
        let expectedCount = width * height
        guard width >= 12, height >= 12,
              screenFrame.width > 0, screenFrame.height > 0,
              !rectGlobal.isNull, !rectGlobal.isInfinite,
              gray.luma.count == expectedCount,
              gray.minLuma.count == expectedCount,
              gray.maxLuma.count == expectedCount
        else {
            return VisualBoundsVerdict(hasVisibleBounds: false, clipsText: false, borderScore: 0)
        }

        let r = rectGlobal.standardized
        let scaleX = screenFrame.width / CGFloat(width)
        let scaleY = screenFrame.height / CGFloat(height)

        let rawX0 = Int(((r.minX - screenFrame.minX) / scaleX).rounded())
        let rawX1 = Int(((r.maxX - screenFrame.minX) / scaleX).rounded())
        let rawY0 = Int(((screenFrame.maxY - r.maxY) / scaleY).rounded())
        let rawY1 = Int(((screenFrame.maxY - r.minY) / scaleY).rounded())

        let x0 = max(0, min(width, rawX0))
        let x1 = max(0, min(width, rawX1))
        let y0 = max(0, min(height, rawY0))
        let y1 = max(0, min(height, rawY1))

        guard x1 - x0 >= 12, y1 - y0 >= 12 else {
            return VisualBoundsVerdict(hasVisibleBounds: false, clipsText: false, borderScore: 0)
        }

        let cacheKey = OrthogonalGrayImage.VerdictKey(x0: x0, y0: y0, x1: x1, y1: y1)
        if let cached = gray.cachedVisualBoundsVerdict(for: cacheKey) {
            return cached
        }

        let verdict: VisualBoundsVerdict = gray.luma.withUnsafeBufferPointer { lumaBuf in
            gray.minLuma.withUnsafeBufferPointer { minBuf in
                gray.maxLuma.withUnsafeBufferPointer { maxBuf in
                    guard let luma = lumaBuf.baseAddress,
                          let minLuma = minBuf.baseAddress,
                          let maxLuma = maxBuf.baseAddress
                    else {
                        return VisualBoundsVerdict(hasVisibleBounds: false, clipsText: false, borderScore: 0)
                    }

                    // 1. 四边可见边界覆盖率（取 ±2px 邻域最优行/列）
                    let topCov = bestHorizontalCoverage(
                        centerY: y0, x0: x0, x1: x1,
                        width: width, height: height,
                        luma: luma, minLuma: minLuma, maxLuma: maxLuma
                    )
                    let bottomCov = bestHorizontalCoverage(
                        centerY: y1, x0: x0, x1: x1,
                        width: width, height: height,
                        luma: luma, minLuma: minLuma, maxLuma: maxLuma
                    )
                    let leftCov = bestVerticalCoverage(
                        centerX: x0, y0: y0, y1: y1,
                        width: width, height: height,
                        luma: luma, minLuma: minLuma, maxLuma: maxLuma
                    )
                    let rightCov = bestVerticalCoverage(
                        centerX: x1, y0: y0, y1: y1,
                        width: width, height: height,
                        luma: luma, minLuma: minLuma, maxLuma: maxLuma
                    )
                    let borderScore = topCov + bottomCov + leftCov + rightCov

                    // 2. 四边内外 4pt 中位数底色差（同时收集局部背景采样估算 bgLuma）
                    var bgSamples: [UInt8] = []
                    bgSamples.reserveCapacity(168)

                    let topDiff = horizontalSideColorDiff(
                        yEdge: y0, innerOffset: 4, outerOffset: -4,
                        x0: x0, x1: x1, width: width, height: height,
                        luma: luma, bgSamples: &bgSamples
                    )
                    let bottomDiff = horizontalSideColorDiff(
                        yEdge: y1, innerOffset: -4, outerOffset: 4,
                        x0: x0, x1: x1, width: width, height: height,
                        luma: luma, bgSamples: &bgSamples
                    )
                    let leftDiff = verticalSideColorDiff(
                        xEdge: x0, innerOffset: 4, outerOffset: -4,
                        y0: y0, y1: y1, width: width, height: height,
                        luma: luma, bgSamples: &bgSamples
                    )
                    let rightDiff = verticalSideColorDiff(
                        xEdge: x1, innerOffset: -4, outerOffset: 4,
                        y0: y0, y1: y1, width: width, height: height,
                        luma: luma, bgSamples: &bgSamples
                    )

                    // 3. hasVisibleBounds 裁定
                    let covs = [topCov, bottomCov, leftCov, rightCov]
                    let diffs = [topDiff, bottomDiff, leftDiff, rightDiff]
                    let hasVisibleBounds: Bool = {
                        if covs.filter({ $0 >= 0.50 }).count >= 3 { return true }
                        if borderScore >= 2.2
                            && (topCov >= 0.45 || bottomCov >= 0.45)
                            && (leftCov >= 0.45 || rightCov >= 0.45)
                        {
                            return true
                        }
                        if diffs.filter({ $0 >= 5 }).count >= 3 { return true }
                        if topCov >= 0.60 && bottomCov >= 0.60 { return true }
                        if topDiff >= 5 && bottomDiff >= 5
                            && (leftDiff >= 4 || rightDiff >= 4
                                || leftCov >= 0.45 || rightCov >= 0.45
                                || (x1 - x0) >= Int(Double(width) * 0.25))
                        {
                            return true
                        }
                        return false
                    }()

                    // 4. clipsText 切字检测（仅针对无连续边框线且无均匀色差的边）
                    var clipsText = false
                    if !bgSamples.isEmpty {
                        bgSamples.sort()
                        let bgLuma = Int(bgSamples[bgSamples.count / 2])
                        if topCov < 0.45 && topDiff < 5,
                           horizontalEdgeClipsText(
                               y: y0, x0: x0, x1: x1, width: width, height: height,
                               bgLuma: bgLuma, luma: luma, minLuma: minLuma, maxLuma: maxLuma
                           )
                        {
                            clipsText = true
                        } else if bottomCov < 0.45 && bottomDiff < 5,
                                  horizontalEdgeClipsText(
                                      y: y1, x0: x0, x1: x1, width: width, height: height,
                                      bgLuma: bgLuma, luma: luma, minLuma: minLuma, maxLuma: maxLuma
                                  )
                        {
                            clipsText = true
                        } else if leftCov < 0.45 && leftDiff < 5,
                                  verticalEdgeClipsText(
                                      x: x0, y0: y0, y1: y1, width: width, height: height,
                                      bgLuma: bgLuma, luma: luma, minLuma: minLuma, maxLuma: maxLuma
                                  )
                        {
                            clipsText = true
                        } else if rightCov < 0.45 && rightDiff < 5,
                                  verticalEdgeClipsText(
                                      x: x1, y0: y0, y1: y1, width: width, height: height,
                                      bgLuma: bgLuma, luma: luma, minLuma: minLuma, maxLuma: maxLuma
                                  )
                        {
                            clipsText = true
                        }
                    }

                    return VisualBoundsVerdict(
                        hasVisibleBounds: hasVisibleBounds,
                        clipsText: clipsText,
                        borderScore: borderScore
                    )
                }
            }
        }

        gray.storeVisualBoundsVerdict(verdict, for: cacheKey)
        return verdict
    }

    // MARK: - 可见边界验真辅助

    @inline(__always)
    private static func isVerdictEdgePixelH(
        x: Int,
        y: Int,
        width: Int,
        luma: UnsafePointer<UInt8>,
        minLuma: UnsafePointer<UInt8>,
        maxLuma: UnsafePointer<UInt8>
    ) -> Bool {
        let rowM2 = (y - 2) * width + x
        let rowM1 = (y - 1) * width + x
        let row = y * width + x
        let rowP1 = (y + 1) * width + x
        let rowP2 = (y + 2) * width + x

        let minC = Int(minLuma[row])
        let minU1 = Int(minLuma[rowM1])
        let minD1 = Int(minLuma[rowP1])
        if min(minU1, minD1) - minC >= 5 { return true }
        let minU2 = Int(minLuma[rowM2])
        let minD2 = Int(minLuma[rowP2])
        if (minU1 - minC >= 5 && minD2 - minC >= 5 && abs(minC - minD1) <= 4)
            || (minD1 - minC >= 5 && minU2 - minC >= 5 && abs(minC - minU1) <= 4)
        {
            return true
        }

        let maxC = Int(maxLuma[row])
        let maxU1 = Int(maxLuma[rowM1])
        let maxD1 = Int(maxLuma[rowP1])
        if maxC - max(maxU1, maxD1) >= 5 { return true }
        let maxU2 = Int(maxLuma[rowM2])
        let maxD2 = Int(maxLuma[rowP2])
        if (maxC - maxU1 >= 5 && maxC - maxD2 >= 5 && abs(maxC - maxD1) <= 4)
            || (maxC - maxD1 >= 5 && maxC - maxU2 >= 5 && abs(maxC - maxU1) <= 4)
        {
            return true
        }

        let lU1 = Int(luma[rowM1])
        let lD1 = Int(luma[rowP1])
        if abs(lU1 - lD1) >= 5 {
            let lU2 = Int(luma[rowM2])
            let lD2 = Int(luma[rowP2])
            if abs(lU1 - lU2) <= 6 && abs(lD1 - lD2) <= 6 {
                return true
            }
        }
        return false
    }

    @inline(__always)
    private static func isVerdictEdgePixelV(
        x: Int,
        y: Int,
        width: Int,
        luma: UnsafePointer<UInt8>,
        minLuma: UnsafePointer<UInt8>,
        maxLuma: UnsafePointer<UInt8>
    ) -> Bool {
        let idx = y * width + x

        let minC = Int(minLuma[idx])
        let minL1 = Int(minLuma[idx - 1])
        let minR1 = Int(minLuma[idx + 1])
        if min(minL1, minR1) - minC >= 5 { return true }
        let minL2 = Int(minLuma[idx - 2])
        let minR2 = Int(minLuma[idx + 2])
        if (minL1 - minC >= 5 && minR2 - minC >= 5 && abs(minC - minR1) <= 4)
            || (minR1 - minC >= 5 && minL2 - minC >= 5 && abs(minC - minL1) <= 4)
        {
            return true
        }

        let maxC = Int(maxLuma[idx])
        let maxL1 = Int(maxLuma[idx - 1])
        let maxR1 = Int(maxLuma[idx + 1])
        if maxC - max(maxL1, maxR1) >= 5 { return true }
        let maxL2 = Int(maxLuma[idx - 2])
        let maxR2 = Int(maxLuma[idx + 2])
        if (maxC - maxL1 >= 5 && maxC - maxR2 >= 5 && abs(maxC - maxR1) <= 4)
            || (maxC - maxR1 >= 5 && maxC - maxL2 >= 5 && abs(maxC - maxL1) <= 4)
        {
            return true
        }

        let lL1 = Int(luma[idx - 1])
        let lR1 = Int(luma[idx + 1])
        if abs(lL1 - lR1) >= 5 {
            let lL2 = Int(luma[idx - 2])
            let lR2 = Int(luma[idx + 2])
            if abs(lL1 - lL2) <= 6 && abs(lR1 - lR2) <= 6 {
                return true
            }
        }
        return false
    }

    private static func bestHorizontalCoverage(
        centerY: Int,
        x0: Int,
        x1: Int,
        width: Int,
        height: Int,
        luma: UnsafePointer<UInt8>,
        minLuma: UnsafePointer<UInt8>,
        maxLuma: UnsafePointer<UInt8>
    ) -> Double {
        let yStart = max(2, centerY - 2)
        let yEnd = min(height - 3, centerY + 2)
        let sx = max(2, x0 + 3)
        let ex = min(width - 3, x1 - 3)
        guard yStart <= yEnd, sx <= ex else { return 0 }

        let step = (ex - sx + 1) > 200 ? 2 : 1
        var bestCov = 0.0
        for y in yStart...yEnd {
            var hits = 0
            var total = 0
            var x = sx
            while x <= ex {
                total += 1
                if isVerdictEdgePixelH(x: x, y: y, width: width, luma: luma, minLuma: minLuma, maxLuma: maxLuma) {
                    hits += 1
                }
                x += step
            }
            if total > 0 {
                let cov = Double(hits) / Double(total)
                if cov > bestCov { bestCov = cov }
            }
        }
        return bestCov
    }

    private static func bestVerticalCoverage(
        centerX: Int,
        y0: Int,
        y1: Int,
        width: Int,
        height: Int,
        luma: UnsafePointer<UInt8>,
        minLuma: UnsafePointer<UInt8>,
        maxLuma: UnsafePointer<UInt8>
    ) -> Double {
        let xStart = max(2, centerX - 2)
        let xEnd = min(width - 3, centerX + 2)
        let sy = max(2, y0 + 3)
        let ey = min(height - 3, y1 - 3)
        guard xStart <= xEnd, sy <= ey else { return 0 }

        let step = (ey - sy + 1) > 200 ? 2 : 1
        var bestCov = 0.0
        for x in xStart...xEnd {
            var hits = 0
            var total = 0
            var y = sy
            while y <= ey {
                total += 1
                if isVerdictEdgePixelV(x: x, y: y, width: width, luma: luma, minLuma: minLuma, maxLuma: maxLuma) {
                    hits += 1
                }
                y += step
            }
            if total > 0 {
                let cov = Double(hits) / Double(total)
                if cov > bestCov { bestCov = cov }
            }
        }
        return bestCov
    }

    private static func horizontalSideColorDiff(
        yEdge: Int,
        innerOffset: Int,
        outerOffset: Int,
        x0: Int,
        x1: Int,
        width: Int,
        height: Int,
        luma: UnsafePointer<UInt8>,
        bgSamples: inout [UInt8]
    ) -> Int {
        let yIn = yEdge + innerOffset
        let yOut = yEdge + outerOffset
        guard yIn >= 0, yIn < height, yOut >= 0, yOut < height else { return 0 }

        let sx = max(0, x0 + 3)
        let ex = min(width - 1, x1 - 3)
        guard sx <= ex else { return 0 }

        let count = min(21, ex - sx + 1)
        var innerVals = [UInt8]()
        var outerVals = [UInt8]()
        innerVals.reserveCapacity(count)
        outerVals.reserveCapacity(count)

        let inRow = yIn * width
        let outRow = yOut * width
        for i in 0..<count {
            let x = count == 1 ? sx : sx + (i * (ex - sx)) / (count - 1)
            let iv = luma[inRow + x]
            let ov = luma[outRow + x]
            innerVals.append(iv)
            outerVals.append(ov)
            bgSamples.append(iv)
            bgSamples.append(ov)
        }
        innerVals.sort()
        outerVals.sort()
        return abs(Int(innerVals[innerVals.count / 2]) - Int(outerVals[outerVals.count / 2]))
    }

    private static func verticalSideColorDiff(
        xEdge: Int,
        innerOffset: Int,
        outerOffset: Int,
        y0: Int,
        y1: Int,
        width: Int,
        height: Int,
        luma: UnsafePointer<UInt8>,
        bgSamples: inout [UInt8]
    ) -> Int {
        let xIn = xEdge + innerOffset
        let xOut = xEdge + outerOffset
        guard xIn >= 0, xIn < width, xOut >= 0, xOut < width else { return 0 }

        let sy = max(0, y0 + 3)
        let ey = min(height - 1, y1 - 3)
        guard sy <= ey else { return 0 }

        let count = min(21, ey - sy + 1)
        var innerVals = [UInt8]()
        var outerVals = [UInt8]()
        innerVals.reserveCapacity(count)
        outerVals.reserveCapacity(count)

        for i in 0..<count {
            let y = count == 1 ? sy : sy + (i * (ey - sy)) / (count - 1)
            let row = y * width
            let iv = luma[row + xIn]
            let ov = luma[row + xOut]
            innerVals.append(iv)
            outerVals.append(ov)
            bgSamples.append(iv)
            bgSamples.append(ov)
        }
        innerVals.sort()
        outerVals.sort()
        return abs(Int(innerVals[innerVals.count / 2]) - Int(outerVals[outerVals.count / 2]))
    }

    @inline(__always)
    private static func isStrokeDeviatingFromBg(
        idx: Int,
        bgLuma: Int,
        luma: UnsafePointer<UInt8>,
        minLuma: UnsafePointer<UInt8>,
        maxLuma: UnsafePointer<UInt8>
    ) -> Bool {
        if abs(Int(luma[idx]) - bgLuma) >= 35 { return true }
        if bgLuma - Int(minLuma[idx]) >= 40 { return true }
        if Int(maxLuma[idx]) - bgLuma >= 40 { return true }
        return false
    }

    private static func horizontalEdgeClipsText(
        y: Int,
        x0: Int,
        x1: Int,
        width: Int,
        height: Int,
        bgLuma: Int,
        luma: UnsafePointer<UInt8>,
        minLuma: UnsafePointer<UInt8>,
        maxLuma: UnsafePointer<UInt8>
    ) -> Bool {
        guard y >= 1, y < height - 1 else { return false }
        let sx = max(0, x0 + 2)
        let ex = min(width, x1 - 2)
        guard sx < ex else { return false }

        let rowM1 = (y - 1) * width
        let row = y * width
        let rowP1 = (y + 1) * width

        var islands = 0
        var totalCrossing = 0
        var inIsland = false

        for x in sx..<ex {
            let crossing = isStrokeDeviatingFromBg(idx: row + x, bgLuma: bgLuma, luma: luma, minLuma: minLuma, maxLuma: maxLuma)
                && isStrokeDeviatingFromBg(idx: rowM1 + x, bgLuma: bgLuma, luma: luma, minLuma: minLuma, maxLuma: maxLuma)
                && isStrokeDeviatingFromBg(idx: rowP1 + x, bgLuma: bgLuma, luma: luma, minLuma: minLuma, maxLuma: maxLuma)
            if crossing {
                totalCrossing += 1
                if !inIsland {
                    islands += 1
                    inIsland = true
                }
                if islands >= 3 || totalCrossing >= 10 { return true }
            } else {
                inIsland = false
            }
        }
        return false
    }

    private static func verticalEdgeClipsText(
        x: Int,
        y0: Int,
        y1: Int,
        width: Int,
        height: Int,
        bgLuma: Int,
        luma: UnsafePointer<UInt8>,
        minLuma: UnsafePointer<UInt8>,
        maxLuma: UnsafePointer<UInt8>
    ) -> Bool {
        guard x >= 1, x < width - 1 else { return false }
        let sy = max(0, y0 + 2)
        let ey = min(height, y1 - 2)
        guard sy < ey else { return false }

        var islands = 0
        var totalCrossing = 0
        var inIsland = false

        for y in sy..<ey {
            let idx = y * width + x
            let crossing = isStrokeDeviatingFromBg(idx: idx, bgLuma: bgLuma, luma: luma, minLuma: minLuma, maxLuma: maxLuma)
                && isStrokeDeviatingFromBg(idx: idx - 1, bgLuma: bgLuma, luma: luma, minLuma: minLuma, maxLuma: maxLuma)
                && isStrokeDeviatingFromBg(idx: idx + 1, bgLuma: bgLuma, luma: luma, minLuma: minLuma, maxLuma: maxLuma)
            if crossing {
                totalCrossing += 1
                if !inIsland {
                    islands += 1
                    inIsland = true
                }
                if islands >= 2 || totalCrossing >= 8 { return true }
            } else {
                inIsland = false
            }
        }
        return false
    }

    /// 表格行高与占屏布局合理性闸门：踢掉 IDE 多栏分屏（SplitView）等超大区块误检。
    private static func isPlausibleTableLayout(
        rowYs: [Int],
        colCount: Int,
        tableWidth: Int,
        tableHeight: Int,
        screenWidth: Int,
        screenHeight: Int
    ) -> Bool {
        let rowCount = rowYs.count - 1
        guard rowCount >= 2 else { return false }

        var rowHeights = [Int]()
        rowHeights.reserveCapacity(rowCount)
        for r in 0..<rowCount {
            rowHeights.append(rowYs[r + 1] - rowYs[r])
        }
        rowHeights.sort()
        let medianRowH = rowHeights[rowHeights.count / 2]
        let maxRowH = rowHeights[rowHeights.count - 1]

        if medianRowH > 140 { return false }
        let maxRowCap = min(240, max(120, Int(Double(screenHeight) * 0.30)))
        if maxRowH > maxRowCap { return false }

        if rowCount == 2 || colCount == 2 {
            if tableHeight > Int(Double(screenHeight) * 0.45) || maxRowH > 130 {
                return false
            }
        }

        let tableArea = Double(tableWidth) * Double(tableHeight)
        let screenArea = Double(screenWidth) * Double(screenHeight)
        if tableArea > screenArea * 0.55 && (rowCount < 4 || colCount < 3) {
            return false
        }

        return true
    }

    // MARK: - 阶段 A：游程线段提取

    private struct RunTracker {
        var active = false
        var startPos = 0
        var lastHitPos = 0
        var hitCount = 0
        var sumStrength = 0
        var prevA = 0
        var prevB = 0
    }

    private static func extractHorizontalSegments(
        width: Int,
        height: Int,
        luma: UnsafePointer<UInt8>,
        minLuma: UnsafePointer<UInt8>,
        maxLuma: UnsafePointer<UInt8>
    ) -> [HSegment] {
        var segments: [HSegment] = []
        segments.reserveCapacity(128)

        for y in 2..<(height - 2) {
            let rowM2 = (y - 2) * width
            let rowM1 = (y - 1) * width
            let row = y * width
            let rowP1 = (y + 1) * width
            let rowP2 = (y + 2) * width

            var darkRun = RunTracker()
            var lightRun = RunTracker()
            var stepDownRun = RunTracker()
            var stepUpRun = RunTracker()

            var anyActive = false

            @inline(__always)
            func flush(_ run: inout RunTracker, isLine: Bool) {
                if run.active {
                    let span = run.lastHitPos - run.startPos + 1
                    if span >= minHSpan && run.hitCount * 100 >= span * minHitRatioPercent {
                        segments.append(
                            HSegment(
                                y: y,
                                x0: run.startPos,
                                x1: run.lastHitPos + 1,
                                strength: max(1, run.sumStrength / run.hitCount),
                                isLine: isLine
                            )
                        )
                    }
                    run.active = false
                }
            }

            @inline(__always)
            func feed(_ run: inout RunTracker, x: Int, valA: Int, valB: Int, strength: Int, isLine: Bool) {
                anyActive = true
                if !run.active {
                    run.active = true
                    run.startPos = x
                    run.lastHitPos = x
                    run.hitCount = 1
                    run.sumStrength = strength
                    run.prevA = valA
                    run.prevB = valB
                    return
                }
                if x - run.lastHitPos - 1 > maxGap {
                    flush(&run, isLine: isLine)
                    run.active = true
                    run.startPos = x
                    run.lastHitPos = x
                    run.hitCount = 1
                    run.sumStrength = strength
                    run.prevA = valA
                    run.prevB = valB
                    return
                }
                if abs(valA - run.prevA) <= smoothTolerance && abs(valB - run.prevB) <= smoothTolerance {
                    run.lastHitPos = x
                    run.hitCount += 1
                    run.sumStrength += strength
                    run.prevA = valA
                    run.prevB = valB
                }
            }

            for x in 0..<width {
                let minCU8 = minLuma[row + x]
                let minU1U8 = minLuma[rowM1 + x]
                let minD1U8 = minLuma[rowP1 + x]
                let maxCU8 = maxLuma[row + x]
                let maxU1U8 = maxLuma[rowM1 + x]
                let maxD1U8 = maxLuma[rowP1 + x]
                let lU1U8 = luma[rowM1 + x]
                let lD1U8 = luma[rowP1 + x]

                // 数学等价快速跳过：平坦背景区三通道上下均无跳变，必不触发任何细线或台阶
                if minCU8 == minU1U8 && minCU8 == minD1U8
                    && maxCU8 == maxU1U8 && maxCU8 == maxD1U8
                    && lU1U8 == lD1U8
                {
                    if anyActive {
                        if darkRun.active && x - darkRun.lastHitPos - 1 > maxGap {
                            flush(&darkRun, isLine: true)
                        }
                        if lightRun.active && x - lightRun.lastHitPos - 1 > maxGap {
                            flush(&lightRun, isLine: true)
                        }
                        if stepDownRun.active && x - stepDownRun.lastHitPos - 1 > maxGap {
                            flush(&stepDownRun, isLine: false)
                        }
                        if stepUpRun.active && x - stepUpRun.lastHitPos - 1 > maxGap {
                            flush(&stepUpRun, isLine: false)
                        }
                        anyActive = darkRun.active || lightRun.active || stepDownRun.active || stepUpRun.active
                    }
                    continue
                }

                let minC = Int(minCU8)
                let minU1 = Int(minU1U8)
                let minD1 = Int(minD1U8)
                let minU2 = Int(minLuma[rowM2 + x])
                let minD2 = Int(minLuma[rowP2 + x])

                if let dStrength = darkLineStrength(c: minC, u1: minU1, d1: minD1, u2: minU2, d2: minD2) {
                    feed(&darkRun, x: x, valA: minC, valB: minC, strength: dStrength, isLine: true)
                } else if darkRun.active && x - darkRun.lastHitPos - 1 > maxGap {
                    flush(&darkRun, isLine: true)
                }

                let maxC = Int(maxCU8)
                let maxU1 = Int(maxU1U8)
                let maxD1 = Int(maxD1U8)
                let maxU2 = Int(maxLuma[rowM2 + x])
                let maxD2 = Int(maxLuma[rowP2 + x])

                if let lStrength = lightLineStrength(c: maxC, u1: maxU1, d1: maxD1, u2: maxU2, d2: maxD2) {
                    feed(&lightRun, x: x, valA: maxC, valB: maxC, strength: lStrength, isLine: true)
                } else if lightRun.active && x - lightRun.lastHitPos - 1 > maxGap {
                    flush(&lightRun, isLine: true)
                }

                let lU1 = Int(lU1U8)
                let lD1 = Int(lD1U8)
                let lU2 = Int(luma[rowM2 + x])
                let lD2 = Int(luma[rowP2 + x])

                if abs(lU1 - lU2) <= stepFlatTolerance && abs(lD1 - lD2) <= stepFlatTolerance {
                    let diff = lU1 - lD1
                    if diff >= stepDeltaThreshold {
                        feed(&stepDownRun, x: x, valA: lU1, valB: lD1, strength: diff, isLine: false)
                    } else if stepDownRun.active && x - stepDownRun.lastHitPos - 1 > maxGap {
                        flush(&stepDownRun, isLine: false)
                    }

                    if -diff >= stepDeltaThreshold {
                        feed(&stepUpRun, x: x, valA: lU1, valB: lD1, strength: -diff, isLine: false)
                    } else if stepUpRun.active && x - stepUpRun.lastHitPos - 1 > maxGap {
                        flush(&stepUpRun, isLine: false)
                    }
                } else {
                    if stepDownRun.active && x - stepDownRun.lastHitPos - 1 > maxGap {
                        flush(&stepDownRun, isLine: false)
                    }
                    if stepUpRun.active && x - stepUpRun.lastHitPos - 1 > maxGap {
                        flush(&stepUpRun, isLine: false)
                    }
                }
                if anyActive {
                    anyActive = darkRun.active || lightRun.active || stepDownRun.active || stepUpRun.active
                }
            }

            flush(&darkRun, isLine: true)
            flush(&lightRun, isLine: true)
            flush(&stepDownRun, isLine: false)
            flush(&stepUpRun, isLine: false)
        }

        return segments
    }

    private static func extractVerticalSegments(
        width: Int,
        height: Int,
        luma: UnsafePointer<UInt8>,
        minLuma: UnsafePointer<UInt8>,
        maxLuma: UnsafePointer<UInt8>
    ) -> [VSegment] {
        var segments: [VSegment] = []
        segments.reserveCapacity(128)

        for x in 2..<(width - 2) {
            var darkRun = RunTracker()
            var lightRun = RunTracker()
            var stepRightDownRun = RunTracker()
            var stepRightUpRun = RunTracker()

            var anyActive = false

            @inline(__always)
            func flush(_ run: inout RunTracker, isLine: Bool) {
                if run.active {
                    let span = run.lastHitPos - run.startPos + 1
                    if span >= minVSpan && run.hitCount * 100 >= span * minHitRatioPercent {
                        segments.append(
                            VSegment(
                                x: x,
                                y0: run.startPos,
                                y1: run.lastHitPos + 1,
                                strength: max(1, run.sumStrength / run.hitCount),
                                isLine: isLine
                            )
                        )
                    }
                    run.active = false
                }
            }

            @inline(__always)
            func feed(_ run: inout RunTracker, y: Int, valA: Int, valB: Int, strength: Int, isLine: Bool) {
                anyActive = true
                if !run.active {
                    run.active = true
                    run.startPos = y
                    run.lastHitPos = y
                    run.hitCount = 1
                    run.sumStrength = strength
                    run.prevA = valA
                    run.prevB = valB
                    return
                }
                if y - run.lastHitPos - 1 > maxGap {
                    flush(&run, isLine: isLine)
                    run.active = true
                    run.startPos = y
                    run.lastHitPos = y
                    run.hitCount = 1
                    run.sumStrength = strength
                    run.prevA = valA
                    run.prevB = valB
                    return
                }
                if abs(valA - run.prevA) <= smoothTolerance && abs(valB - run.prevB) <= smoothTolerance {
                    run.lastHitPos = y
                    run.hitCount += 1
                    run.sumStrength += strength
                    run.prevA = valA
                    run.prevB = valB
                }
            }

            var idx = x
            for y in 0..<height {
                let minCU8 = minLuma[idx]
                let minL1U8 = minLuma[idx - 1]
                let minR1U8 = minLuma[idx + 1]
                let maxCU8 = maxLuma[idx]
                let maxL1U8 = maxLuma[idx - 1]
                let maxR1U8 = maxLuma[idx + 1]
                let lL1U8 = luma[idx - 1]
                let lR1U8 = luma[idx + 1]

                // 数学等价快速跳过：平坦背景区三通道左右均无跳变，必不触发任何竖线或台阶
                if minCU8 == minL1U8 && minCU8 == minR1U8
                    && maxCU8 == maxL1U8 && maxCU8 == maxR1U8
                    && lL1U8 == lR1U8
                {
                    if anyActive {
                        if darkRun.active && y - darkRun.lastHitPos - 1 > maxGap {
                            flush(&darkRun, isLine: true)
                        }
                        if lightRun.active && y - lightRun.lastHitPos - 1 > maxGap {
                            flush(&lightRun, isLine: true)
                        }
                        if stepRightDownRun.active && y - stepRightDownRun.lastHitPos - 1 > maxGap {
                            flush(&stepRightDownRun, isLine: false)
                        }
                        if stepRightUpRun.active && y - stepRightUpRun.lastHitPos - 1 > maxGap {
                            flush(&stepRightUpRun, isLine: false)
                        }
                        anyActive = darkRun.active || lightRun.active || stepRightDownRun.active || stepRightUpRun.active
                    }
                    idx += width
                    continue
                }

                let minC = Int(minCU8)
                let minL1 = Int(minL1U8)
                let minR1 = Int(minR1U8)
                let minL2 = Int(minLuma[idx - 2])
                let minR2 = Int(minLuma[idx + 2])

                if let dStrength = darkLineStrength(c: minC, u1: minL1, d1: minR1, u2: minL2, d2: minR2) {
                    feed(&darkRun, y: y, valA: minC, valB: minC, strength: dStrength, isLine: true)
                } else if darkRun.active && y - darkRun.lastHitPos - 1 > maxGap {
                    flush(&darkRun, isLine: true)
                }

                let maxC = Int(maxCU8)
                let maxL1 = Int(maxL1U8)
                let maxR1 = Int(maxR1U8)
                let maxL2 = Int(maxLuma[idx - 2])
                let maxR2 = Int(maxLuma[idx + 2])

                if let lStrength = lightLineStrength(c: maxC, u1: maxL1, d1: maxR1, u2: maxL2, d2: maxR2) {
                    feed(&lightRun, y: y, valA: maxC, valB: maxC, strength: lStrength, isLine: true)
                } else if lightRun.active && y - lightRun.lastHitPos - 1 > maxGap {
                    flush(&lightRun, isLine: true)
                }

                let lL1 = Int(lL1U8)
                let lR1 = Int(lR1U8)
                let lL2 = Int(luma[idx - 2])
                let lR2 = Int(luma[idx + 2])

                if abs(lL1 - lL2) <= stepFlatTolerance && abs(lR1 - lR2) <= stepFlatTolerance {
                    let diff = lL1 - lR1
                    if diff >= stepDeltaThreshold {
                        feed(&stepRightDownRun, y: y, valA: lL1, valB: lR1, strength: diff, isLine: false)
                    } else if stepRightDownRun.active && y - stepRightDownRun.lastHitPos - 1 > maxGap {
                        flush(&stepRightDownRun, isLine: false)
                    }

                    if -diff >= stepDeltaThreshold {
                        feed(&stepRightUpRun, y: y, valA: lL1, valB: lR1, strength: -diff, isLine: false)
                    } else if stepRightUpRun.active && y - stepRightUpRun.lastHitPos - 1 > maxGap {
                        flush(&stepRightUpRun, isLine: false)
                    }
                } else {
                    if stepRightDownRun.active && y - stepRightDownRun.lastHitPos - 1 > maxGap {
                        flush(&stepRightDownRun, isLine: false)
                    }
                    if stepRightUpRun.active && y - stepRightUpRun.lastHitPos - 1 > maxGap {
                        flush(&stepRightUpRun, isLine: false)
                    }
                }
                if anyActive {
                    anyActive = darkRun.active || lightRun.active || stepRightDownRun.active || stepRightUpRun.active
                }

                idx += width
            }

            flush(&darkRun, isLine: true)
            flush(&lightRun, isLine: true)
            flush(&stepRightDownRun, isLine: false)
            flush(&stepRightUpRun, isLine: false)
        }

        return segments
    }

    @inline(__always)
    private static func darkLineStrength(c: Int, u1: Int, d1: Int, u2: Int, d2: Int) -> Int? {
        let singleDiff = min(u1, d1) - c
        if singleDiff >= lineDeltaThreshold {
            return singleDiff
        }
        // 兼容 2px 粗线（u1 或 d1 与 c 等亮）
        if u1 - c >= lineDeltaThreshold && d2 - c >= lineDeltaThreshold && abs(c - d1) <= thickSameSignTolerance {
            return min(u1 - c, d2 - c)
        }
        if d1 - c >= lineDeltaThreshold && u2 - c >= lineDeltaThreshold && abs(c - u1) <= thickSameSignTolerance {
            return min(d1 - c, u2 - c)
        }
        return nil
    }

    @inline(__always)
    private static func lightLineStrength(c: Int, u1: Int, d1: Int, u2: Int, d2: Int) -> Int? {
        let singleDiff = c - max(u1, d1)
        if singleDiff >= lineDeltaThreshold {
            return singleDiff
        }
        if c - u1 >= lineDeltaThreshold && c - d2 >= lineDeltaThreshold && abs(c - d1) <= thickSameSignTolerance {
            return min(c - u1, c - d2)
        }
        if c - d1 >= lineDeltaThreshold && c - u2 >= lineDeltaThreshold && abs(c - u1) <= thickSameSignTolerance {
            return min(c - d1, c - u2)
        }
        return nil
    }

    // MARK: - 相邻粗线合并

    private static func mergeThickHSements(_ raw: [HSegment]) -> [HSegment] {
        guard raw.count > 1 else { return raw }
        let sorted = raw.sorted {
            if $0.y != $1.y { return $0.y < $1.y }
            return $0.x0 < $1.x0
        }
        var merged: [HSegment] = []
        merged.reserveCapacity(sorted.count)

        for seg in sorted {
            var didMerge = false
            var j = merged.count - 1
            while j >= 0 {
                let m = merged[j]
                if seg.y - m.y > thickMergeMaxDistance * 2 { break }
                if abs(seg.y - m.y) <= thickMergeMaxDistance {
                    let overlap = min(seg.x1, m.x1) - max(seg.x0, m.x0)
                    let minLen = min(seg.x1 - seg.x0, m.x1 - m.x0)
                    if overlap > 0 && overlap * 100 >= minLen * thickMergeMinOverlapPercent {
                        let pickNew = (seg.strength > m.strength)
                            || (seg.strength == m.strength && seg.isLine && !m.isLine)
                        merged[j] = HSegment(
                            y: pickNew ? seg.y : m.y,
                            x0: min(seg.x0, m.x0),
                            x1: max(seg.x1, m.x1),
                            strength: max(seg.strength, m.strength),
                            isLine: seg.isLine || m.isLine
                        )
                        didMerge = true
                        break
                    }
                }
                j -= 1
            }
            if !didMerge {
                merged.append(seg)
            }
        }
        return merged.sorted { $0.y < $1.y }
    }

    private static func mergeThickVSegments(_ raw: [VSegment]) -> [VSegment] {
        guard raw.count > 1 else { return raw }
        let sorted = raw.sorted {
            if $0.x != $1.x { return $0.x < $1.x }
            return $0.y0 < $1.y0
        }
        var merged: [VSegment] = []
        merged.reserveCapacity(sorted.count)

        for seg in sorted {
            var didMerge = false
            var j = merged.count - 1
            while j >= 0 {
                let m = merged[j]
                if seg.x - m.x > thickMergeMaxDistance * 2 { break }
                if abs(seg.x - m.x) <= thickMergeMaxDistance {
                    let overlap = min(seg.y1, m.y1) - max(seg.y0, m.y0)
                    let minLen = min(seg.y1 - seg.y0, m.y1 - m.y0)
                    if overlap > 0 && overlap * 100 >= minLen * thickMergeMinOverlapPercent {
                        let pickNew = (seg.strength > m.strength)
                            || (seg.strength == m.strength && seg.isLine && !m.isLine)
                        merged[j] = VSegment(
                            x: pickNew ? seg.x : m.x,
                            y0: min(seg.y0, m.y0),
                            y1: max(seg.y1, m.y1),
                            strength: max(seg.strength, m.strength),
                            isLine: seg.isLine || m.isLine
                        )
                        didMerge = true
                        break
                    }
                }
                j -= 1
            }
            if !didMerge {
                merged.append(seg)
            }
        }
        return merged.sorted { $0.x < $1.x }
    }

    // MARK: - 阶段 B 路径 1：正交网格表

    private static func detectOrthogonalGridTables(
        width: Int,
        height: Int,
        luma: UnsafePointer<UInt8>,
        minLuma: UnsafePointer<UInt8>,
        maxLuma: UnsafePointer<UInt8>,
        hSegments: [HSegment],
        vSegments: [VSegment],
        hConsumed: inout [Bool],
        toGlobalRect: (Int, Int, Int, Int) -> CGRect
    ) -> [LocalTableResult] {
        let hCount = hSegments.count
        let vCount = vSegments.count

        // vSegments 已按 x 升序排列，二分定位大幅加快大图邻接建图
        var hAdj = [[Int]](repeating: [], count: hCount)
        var vAdj = [[Int]](repeating: [], count: vCount)

        for (hi, h) in hSegments.enumerated() {
            let minX = h.x0 - connectMargin
            let maxX = h.x1 + connectMargin
            var lo = 0
            var hiIdx = vCount
            while lo < hiIdx {
                let mid = (lo + hiIdx) >> 1
                if vSegments[mid].x < minX {
                    lo = mid + 1
                } else {
                    hiIdx = mid
                }
            }
            var vi = lo
            while vi < vCount && vSegments[vi].x <= maxX {
                let v = vSegments[vi]
                if h.y >= v.y0 - connectMargin && h.y <= v.y1 + connectMargin {
                    hAdj[hi].append(vi)
                    vAdj[vi].append(hi)
                }
                vi += 1
            }
        }

        var hVisited = [Bool](repeating: false, count: hCount)
        var vVisited = [Bool](repeating: false, count: vCount)
        var tables: [LocalTableResult] = []

        for startH in 0..<hCount {
            if hVisited[startH] || hAdj[startH].isEmpty { continue }

            var compH: [Int] = []
            var compV: [Int] = []
            var queue: [(isH: Bool, idx: Int)] = [(true, startH)]
            hVisited[startH] = true
            var head = 0

            while head < queue.count {
                let cur = queue[head]
                head += 1
                if cur.isH {
                    compH.append(cur.idx)
                    for vi in hAdj[cur.idx] where !vVisited[vi] {
                        vVisited[vi] = true
                        queue.append((false, vi))
                    }
                } else {
                    compV.append(cur.idx)
                    for hi in vAdj[cur.idx] where !hVisited[hi] {
                        hVisited[hi] = true
                        queue.append((true, hi))
                    }
                }
            }

            guard compH.count >= 2 && compV.count >= 2 else { continue }

            if let result = buildGridTable(
                compH: compH,
                compV: compV,
                width: width,
                height: height,
                luma: luma,
                minLuma: minLuma,
                maxLuma: maxLuma,
                hSegments: hSegments,
                vSegments: vSegments,
                toGlobalRect: toGlobalRect
            ) {
                tables.append(result)
                for hi in compH {
                    let h = hSegments[hi]
                    if h.y >= result.y0 - connectMargin && h.y <= result.y1 + connectMargin
                        && h.x1 >= result.x0 - connectMargin && h.x0 <= result.x1 + connectMargin
                    {
                        hConsumed[hi] = true
                    }
                }
            }
        }

        return tables
    }

    private static func buildGridTable(
        compH: [Int],
        compV: [Int],
        width: Int,
        height: Int,
        luma: UnsafePointer<UInt8>,
        minLuma: UnsafePointer<UInt8>,
        maxLuma: UnsafePointer<UInt8>,
        hSegments: [HSegment],
        vSegments: [VSegment],
        toGlobalRect: (Int, Int, Int, Int) -> CGRect
    ) -> LocalTableResult? {
        var hClusters = clusterHSegments(compH, hSegments: hSegments)
        var vClusters = clusterVSegments(compV, vSegments: vSegments)
        guard hClusters.count >= 2 && vClusters.count >= 2 else { return nil }

        // 防串连：迭代剔除仅与 0/1 条异向线相交的孤立拖尾长线
        var hKeep = [Bool](repeating: true, count: hClusters.count)
        var vKeep = [Bool](repeating: true, count: vClusters.count)
        var changed = true
        while changed {
            changed = false
            for i in 0..<hClusters.count where hKeep[i] {
                let h = hClusters[i]
                var hits = 0
                for j in 0..<vClusters.count where vKeep[j] {
                    let v = vClusters[j]
                    if v.x >= h.x0 - connectMargin && v.x <= h.x1 + connectMargin
                        && h.y >= v.y0 - connectMargin && h.y <= v.y1 + connectMargin
                    {
                        hits += 1
                    }
                }
                if hits < 2 {
                    hKeep[i] = false
                    changed = true
                }
            }
            for j in 0..<vClusters.count where vKeep[j] {
                let v = vClusters[j]
                var hits = 0
                for i in 0..<hClusters.count where hKeep[i] {
                    let h = hClusters[i]
                    if v.x >= h.x0 - connectMargin && v.x <= h.x1 + connectMargin
                        && h.y >= v.y0 - connectMargin && h.y <= v.y1 + connectMargin
                    {
                        hits += 1
                    }
                }
                if hits < 2 {
                    vKeep[j] = false
                    changed = true
                }
            }
        }

        hClusters = zip(hClusters, hKeep).compactMap { $1 ? $0 : nil }
        vClusters = zip(vClusters, vKeep).compactMap { $1 ? $0 : nil }
        guard hClusters.count >= 2 && vClusters.count >= 2 else { return nil }

        // 核心行线与列线的众数/中位端点
        let coreX0 = consensusEndpoint(hClusters.map(\.x0), tolerance: endpointConsensusTolerance)
        let coreX1 = consensusEndpoint(hClusters.map(\.x1), tolerance: endpointConsensusTolerance)
        let coreY0 = consensusEndpoint(vClusters.map(\.y0), tolerance: endpointConsensusTolerance)
        let coreY1 = consensusEndpoint(vClusters.map(\.y1), tolerance: endpointConsensusTolerance)

        let tableH = hClusters.filter { h in
            let inCoreY = h.y >= coreY0 - boundaryMatchMargin && h.y <= coreY1 + boundaryMatchMargin
            if inCoreY { return true }
            // 兼容跨全部列的合并表头/表尾行（其左右端与核心表对齐，且至少与 2 条竖线相交）
            let matchesCoreX = abs(h.x0 - coreX0) <= boundaryMatchMargin
                && abs(h.x1 - coreX1) <= boundaryMatchMargin
            guard matchesCoreX else { return false }
            let crossV = vClusters.reduce(0) { acc, v in
                let hit = (v.x >= coreX0 - boundaryMatchMargin && v.x <= coreX1 + boundaryMatchMargin
                    && h.y >= v.y0 - connectMargin && h.y <= v.y1 + connectMargin) ? 1 : 0
                return acc + hit
            }
            return crossV >= 2
        }
        let tableV = vClusters.filter { v in
            let inCoreX = v.x >= coreX0 - boundaryMatchMargin && v.x <= coreX1 + boundaryMatchMargin
            if inCoreX { return true }
            // 兼容跨全部行的合并左/右栏外框线（其上下端与核心表对齐，且至少与 2 条横线相交）
            let matchesCoreY = abs(v.y0 - coreY0) <= boundaryMatchMargin
                && abs(v.y1 - coreY1) <= boundaryMatchMargin
            guard matchesCoreY else { return false }
            let crossH = hClusters.reduce(0) { acc, h in
                let hit = (h.y >= coreY0 - boundaryMatchMargin && h.y <= coreY1 + boundaryMatchMargin
                    && v.x >= h.x0 - connectMargin && v.x <= h.x1 + connectMargin) ? 1 : 0
                return acc + hit
            }
            return crossH >= 2
        }
        guard tableH.count >= 2 && tableV.count >= 2 else { return nil }

        let vMinX = tableV.map(\.x).min()!
        let vMaxX = tableV.map(\.x).max()!
        let hMinY = tableH.map(\.y).min()!
        let hMaxY = tableH.map(\.y).max()!

        let tableX0 = (coreX0 < vMinX - openEdgeThreshold) ? coreX0 : vMinX
        let tableX1 = (coreX1 > vMaxX + openEdgeThreshold) ? coreX1 : vMaxX
        let tableY0 = (coreY0 < hMinY - openEdgeThreshold) ? coreY0 : hMinY
        let tableY1 = (coreY1 > hMaxY + openEdgeThreshold) ? coreY1 : hMaxY

        let tableWidth = tableX1 - tableX0
        let tableHeight = tableY1 - tableY0
        guard tableWidth >= minTableWidth && tableHeight >= minTableHeight else { return nil }

        // 筛选实质跨度或交叉多竖/横线的内部刻度
        var validHs: [(y: Int, score: Int)] = []
        for h in tableH where h.y > tableY0 && h.y < tableY1 {
            let clipped = max(0, min(h.x1, tableX1) - max(h.x0, tableX0))
            let crossV = tableV.reduce(0) { acc, v in
                let hits = (v.x >= h.x0 - connectMargin && v.x <= h.x1 + connectMargin
                    && h.y >= v.y0 - connectMargin && h.y <= v.y1 + connectMargin) ? 1 : 0
                return acc + hits
            }
            if clipped * 100 >= tableWidth * minHorizontalCoveragePercent || crossV >= 2 {
                validHs.append((h.y, h.score))
            }
        }

        var validVs: [(x: Int, score: Int)] = []
        for v in tableV where v.x > tableX0 && v.x < tableX1 {
            let clipped = max(0, min(v.y1, tableY1) - max(v.y0, tableY0))
            let crossH = tableH.reduce(0) { acc, h in
                let hits = (v.x >= h.x0 - connectMargin && v.x <= h.x1 + connectMargin
                    && h.y >= v.y0 - connectMargin && h.y <= v.y1 + connectMargin) ? 1 : 0
                return acc + hits
            }
            if clipped * 100 >= tableHeight * minVerticalCoveragePercent || crossH >= 2 {
                validVs.append((v.x, v.score))
            }
        }

        let ys = buildTicks(start: tableY0, end: tableY1, candidates: validHs, minStep: minRowHeight)
        let xs = buildTicks(start: tableX0, end: tableX1, candidates: validVs, minStep: minColumnWidth)

        let rowCount = ys.count - 1
        let colCount = xs.count - 1
        guard rowCount >= 2 && rowCount <= maxRowCount,
              colCount >= 2 && colCount <= maxColumnCount,
              Double(tableHeight) / Double(rowCount) >= Double(minRowHeight),
              isPlausibleTableLayout(
                  rowYs: ys,
                  colCount: colCount,
                  tableWidth: tableWidth,
                  tableHeight: tableHeight,
                  screenWidth: width,
                  screenHeight: height
              )
        else { return nil }

        // 合并单元格拓扑还原
        @inline(__always)
        func hasHWall(y: Int, x0: Int, x1: Int) -> Bool {
            hasHorizontalWall(
                atY: y, x0: x0, x1: x1,
                width: width, height: height,
                luma: luma, minLuma: minLuma, maxLuma: maxLuma
            )
        }

        @inline(__always)
        func hasVWall(x: Int, y0: Int, y1: Int) -> Bool {
            hasVerticalWall(
                atX: x, y0: y0, y1: y1,
                width: width, height: height,
                luma: luma, minLuma: minLuma, maxLuma: maxLuma
            )
        }

        var hWallMatrix = [Bool](repeating: false, count: max(0, (rowCount - 1) * colCount))
        for r in 0..<(rowCount - 1) {
            for c in 0..<colCount {
                hWallMatrix[r * colCount + c] = hasHWall(y: ys[r + 1], x0: xs[c], x1: xs[c + 1])
            }
        }

        var vWallMatrix = [Bool](repeating: false, count: max(0, rowCount * (colCount - 1)))
        for r in 0..<rowCount {
            for c in 0..<(colCount - 1) {
                vWallMatrix[r * (colCount - 1) + c] = hasVWall(x: xs[c + 1], y0: ys[r], y1: ys[r + 1])
            }
        }

        // 确保存在真实内部网格证据（防止空框或无关两线十字）
        let hasInternalEvidence = hWallMatrix.contains(true) || vWallMatrix.contains(true)
        guard hasInternalEvidence else { return nil }

        var visited = [Bool](repeating: false, count: rowCount * colCount)
        var cellRects: [CGRect] = []
        cellRects.reserveCapacity(rowCount * colCount)

        for r in 0..<rowCount {
            for c in 0..<colCount {
                let startIdx = r * colCount + c
                if visited[startIdx] { continue }
                visited[startIdx] = true

                var group: [(Int, Int)] = [(r, c)]
                var head = 0
                var minR = r, maxR = r, minC = c, maxC = c

                while head < group.count {
                    let (cr, cc) = group[head]
                    head += 1
                    minR = min(minR, cr)
                    maxR = max(maxR, cr)
                    minC = min(minC, cc)
                    maxC = max(maxC, cc)

                    // 向右
                    if cc + 1 < colCount {
                        let nextIdx = cr * colCount + (cc + 1)
                        if !visited[nextIdx] && !vWallMatrix[cr * (colCount - 1) + cc] {
                            visited[nextIdx] = true
                            group.append((cr, cc + 1))
                        }
                    }
                    // 向左
                    if cc - 1 >= 0 {
                        let nextIdx = cr * colCount + (cc - 1)
                        if !visited[nextIdx] && !vWallMatrix[cr * (colCount - 1) + (cc - 1)] {
                            visited[nextIdx] = true
                            group.append((cr, cc - 1))
                        }
                    }
                    // 向下
                    if cr + 1 < rowCount {
                        let nextIdx = (cr + 1) * colCount + cc
                        if !visited[nextIdx] && !hWallMatrix[cr * colCount + cc] {
                            visited[nextIdx] = true
                            group.append((cr + 1, cc))
                        }
                    }
                    // 向上
                    if cr - 1 >= 0 {
                        let nextIdx = (cr - 1) * colCount + cc
                        if !visited[nextIdx] && !hWallMatrix[(cr - 1) * colCount + cc] {
                            visited[nextIdx] = true
                            group.append((cr - 1, cc))
                        }
                    }
                }

                if group.count == (maxR - minR + 1) * (maxC - minC + 1) {
                    cellRects.append(
                        toGlobalRect(xs[minC], ys[minR], xs[maxC + 1], ys[maxR + 1])
                    )
                } else {
                    for (gr, gc) in group {
                        cellRects.append(
                            toGlobalRect(xs[gc], ys[gr], xs[gc + 1], ys[gr + 1])
                        )
                    }
                }
            }
        }

        let tableRect = toGlobalRect(tableX0, tableY0, tableX1, tableY1)
        let rowRects = (0..<rowCount).map { r in
            toGlobalRect(tableX0, ys[r], tableX1, ys[r + 1])
        }
        let colRects = (0..<colCount).map { c in
            toGlobalRect(xs[c], tableY0, xs[c + 1], tableY1)
        }

        return LocalTableResult(
            x0: tableX0,
            y0: tableY0,
            x1: tableX1,
            y1: tableY1,
            table: DetectedVisualTable(
                tableRect: tableRect,
                rowRects: rowRects,
                columnRects: colRects,
                cellRects: cellRects
            )
        )
    }

    private static func clusterHSegments(_ indices: [Int], hSegments: [HSegment]) -> [HCluster] {
        let sorted = indices.sorted { hSegments[$0].y < hSegments[$1].y }
        var clusters: [HCluster] = []
        for idx in sorted {
            let h = hSegments[idx]
            let segScore = h.strength * max(1, h.x1 - h.x0)
            if var last = clusters.last, abs(h.y - last.y) <= clusterBandTolerance {
                last.x0 = min(last.x0, h.x0)
                last.x1 = max(last.x1, h.x1)
                if segScore > last.score {
                    last.y = h.y
                    last.score = segScore
                }
                last.segmentIndices.append(idx)
                clusters[clusters.count - 1] = last
            } else {
                clusters.append(
                    HCluster(y: h.y, x0: h.x0, x1: h.x1, score: segScore, segmentIndices: [idx])
                )
            }
        }
        return clusters
    }

    private static func clusterVSegments(_ indices: [Int], vSegments: [VSegment]) -> [VCluster] {
        let sorted = indices.sorted { vSegments[$0].x < vSegments[$1].x }
        var clusters: [VCluster] = []
        for idx in sorted {
            let v = vSegments[idx]
            let segScore = v.strength * max(1, v.y1 - v.y0)
            if var last = clusters.last, abs(v.x - last.x) <= clusterBandTolerance {
                last.y0 = min(last.y0, v.y0)
                last.y1 = max(last.y1, v.y1)
                if segScore > last.score {
                    last.x = v.x
                    last.score = segScore
                }
                last.segmentIndices.append(idx)
                clusters[clusters.count - 1] = last
            } else {
                clusters.append(
                    VCluster(x: v.x, y0: v.y0, y1: v.y1, score: segScore, segmentIndices: [idx])
                )
            }
        }
        return clusters
    }

    private static func consensusEndpoint(_ values: [Int], tolerance: Int) -> Int {
        guard !values.isEmpty else { return 0 }
        let sorted = values.sorted()
        let median = sorted[sorted.count / 2]
        var bestVal = median
        var bestCount = -1
        var bestDistToMedian = Int.max

        for candidate in sorted {
            var count = 0
            for v in sorted where abs(v - candidate) <= tolerance {
                count += 1
            }
            let dist = abs(candidate - median)
            if count > bestCount || (count == bestCount && dist < bestDistToMedian) {
                bestCount = count
                bestVal = candidate
                bestDistToMedian = dist
            }
        }
        return bestVal
    }

    private static func buildTicks(
        start: Int,
        end: Int,
        candidates: [(Int, Int)],
        minStep: Int
    ) -> [Int] {
        let sorted = candidates.sorted {
            if $0.0 != $1.0 { return $0.0 < $1.0 }
            return $0.1 > $1.1
        }
        var ticks = [start]
        var lastScore = Int.max
        for (pos, score) in sorted {
            guard pos - start >= minStep && end - pos >= minStep else { continue }
            if pos - ticks.last! >= minStep {
                ticks.append(pos)
                lastScore = score
            } else if ticks.count > 1 && score > lastScore {
                let prevBeforeLast = ticks[ticks.count - 2]
                if pos - prevBeforeLast >= minStep {
                    ticks[ticks.count - 1] = pos
                    lastScore = score
                }
            }
        }
        ticks.append(end)
        return ticks
    }

    // MARK: - 内部墙检测（用于 merged cells 判定）

    @inline(__always)
    private static func isEdgePixelH(
        x: Int, y: Int, width: Int,
        luma: UnsafePointer<UInt8>,
        minLuma: UnsafePointer<UInt8>,
        maxLuma: UnsafePointer<UInt8>
    ) -> Bool {
        let rowM2 = (y - 2) * width + x
        let rowM1 = (y - 1) * width + x
        let row = y * width + x
        let rowP1 = (y + 1) * width + x
        let rowP2 = (y + 2) * width + x

        if darkLineStrength(
            c: Int(minLuma[row]), u1: Int(minLuma[rowM1]), d1: Int(minLuma[rowP1]),
            u2: Int(minLuma[rowM2]), d2: Int(minLuma[rowP2])
        ) != nil {
            return true
        }
        if lightLineStrength(
            c: Int(maxLuma[row]), u1: Int(maxLuma[rowM1]), d1: Int(maxLuma[rowP1]),
            u2: Int(maxLuma[rowM2]), d2: Int(maxLuma[rowP2])
        ) != nil {
            return true
        }
        let u1 = Int(luma[rowM1])
        let d1 = Int(luma[rowP1])
        let u2 = Int(luma[rowM2])
        let d2 = Int(luma[rowP2])
        return abs(u1 - d1) >= stepDeltaThreshold
            && abs(u1 - u2) <= stepFlatTolerance
            && abs(d1 - d2) <= stepFlatTolerance
    }

    @inline(__always)
    private static func isEdgePixelV(
        x: Int, y: Int, width: Int,
        luma: UnsafePointer<UInt8>,
        minLuma: UnsafePointer<UInt8>,
        maxLuma: UnsafePointer<UInt8>
    ) -> Bool {
        let idx = y * width + x
        if darkLineStrength(
            c: Int(minLuma[idx]), u1: Int(minLuma[idx - 1]), d1: Int(minLuma[idx + 1]),
            u2: Int(minLuma[idx - 2]), d2: Int(minLuma[idx + 2])
        ) != nil {
            return true
        }
        if lightLineStrength(
            c: Int(maxLuma[idx]), u1: Int(maxLuma[idx - 1]), d1: Int(maxLuma[idx + 1]),
            u2: Int(maxLuma[idx - 2]), d2: Int(maxLuma[idx + 2])
        ) != nil {
            return true
        }
        let l1 = Int(luma[idx - 1])
        let r1 = Int(luma[idx + 1])
        let l2 = Int(luma[idx - 2])
        let r2 = Int(luma[idx + 2])
        return abs(l1 - r1) >= stepDeltaThreshold
            && abs(l1 - l2) <= stepFlatTolerance
            && abs(r1 - r2) <= stepFlatTolerance
    }

    private static func hasHorizontalWall(
        atY y: Int,
        x0: Int,
        x1: Int,
        width: Int,
        height: Int,
        luma: UnsafePointer<UInt8>,
        minLuma: UnsafePointer<UInt8>,
        maxLuma: UnsafePointer<UInt8>
    ) -> Bool {
        let yMin = max(2, y - 1)
        let yMax = min(height - 3, y + 1)
        guard yMin <= yMax else { return false }

        let sX = max(0, x0 + wallCheckMargin)
        let eX = min(width, x1 - wallCheckMargin)
        if eX - sX < 6 {
            let midX = max(0, min(width - 1, (x0 + x1) / 2))
            for cy in yMin...yMax {
                if isEdgePixelH(x: midX, y: cy, width: width, luma: luma, minLuma: minLuma, maxLuma: maxLuma) {
                    return true
                }
            }
            return false
        }

        var hits = 0
        let total = eX - sX
        for x in sX..<eX {
            var hit = false
            for cy in yMin...yMax {
                if isEdgePixelH(x: x, y: cy, width: width, luma: luma, minLuma: minLuma, maxLuma: maxLuma) {
                    hit = true
                    break
                }
            }
            if hit { hits += 1 }
        }
        return hits * 100 >= total * wallHitPercent
    }

    private static func hasVerticalWall(
        atX x: Int,
        y0: Int,
        y1: Int,
        width: Int,
        height: Int,
        luma: UnsafePointer<UInt8>,
        minLuma: UnsafePointer<UInt8>,
        maxLuma: UnsafePointer<UInt8>
    ) -> Bool {
        let xMin = max(2, x - 1)
        let xMax = min(width - 3, x + 1)
        guard xMin <= xMax else { return false }

        let sY = max(0, y0 + wallCheckMargin)
        let eY = min(height, y1 - wallCheckMargin)
        if eY - sY < 6 {
            let midY = max(0, min(height - 1, (y0 + y1) / 2))
            for cx in xMin...xMax {
                if isEdgePixelV(x: cx, y: midY, width: width, luma: luma, minLuma: minLuma, maxLuma: maxLuma) {
                    return true
                }
            }
            return false
        }

        var hits = 0
        let total = eY - sY
        for y in sY..<eY {
            var hit = false
            for cx in xMin...xMax {
                if isEdgePixelV(x: cx, y: y, width: width, luma: luma, minLuma: minLuma, maxLuma: maxLuma) {
                    hit = true
                    break
                }
            }
            if hit { hits += 1 }
        }
        return hits * 100 >= total * wallHitPercent
    }

    // MARK: - 阶段 B 路径 2：三线表 / 无竖线现代 Web 表格

    private static func detectBorderlessTables(
        width: Int,
        height: Int,
        hSegments: [HSegment],
        hConsumed: [Bool],
        localTextLines: [CGRect],
        existingTables: [LocalTableResult],
        toGlobalRect: (Int, Int, Int, Int) -> CGRect
    ) -> [LocalTableResult] {
        var candidates: [HSegment] = []
        for (idx, h) in hSegments.enumerated() where !hConsumed[idx] {
            guard h.x1 - h.x0 >= borderlessMinSpan else { continue }
            let midX = (h.x0 + h.x1) / 2
            let insideExisting = existingTables.contains { t in
                midX >= t.x0 - 4 && midX <= t.x1 + 4 && h.y >= t.y0 - 4 && h.y <= t.y1 + 4
            }
            if !insideExisting {
                candidates.append(h)
            }
        }
        guard candidates.count >= 3 else { return [] }

        // 按左右端对齐聚类
        var clusters: [[HSegment]] = []
        for seg in candidates {
            var placed = false
            for ci in 0..<clusters.count {
                let ref = clusters[ci][0]
                let overlap = min(seg.x1, ref.x1) - max(seg.x0, ref.x0)
                let minLen = min(seg.x1 - seg.x0, ref.x1 - ref.x0)
                if abs(seg.x0 - ref.x0) <= borderlessEndpointTolerance
                    && abs(seg.x1 - ref.x1) <= borderlessEndpointTolerance
                    && overlap > 0
                    && overlap * 100 >= minLen * borderlessOverlapPercent
                {
                    clusters[ci].append(seg)
                    placed = true
                    break
                }
            }
            if !placed {
                clusters.append([seg])
            }
        }

        var results: [LocalTableResult] = []
        var allAccepted = existingTables

        for cluster in clusters {
            guard cluster.count >= 3 else { continue }
            let sortedByY = cluster.sorted { $0.y < $1.y }
            // 聚合去重相邻 y (<= 5)
            var deduped: [HSegment] = []
            for seg in sortedByY {
                if let last = deduped.last, abs(seg.y - last.y) <= clusterBandTolerance {
                    if seg.strength > last.strength {
                        deduped[deduped.count - 1] = seg
                    }
                } else {
                    deduped.append(seg)
                }
            }
            guard deduped.count >= 3 else { continue }

            // 切分垂直间距异常大的同对齐不同表格（> 240pt 且前后各成表）
            let groups = splitClusterByLargeVerticalGap(deduped)
            for group in groups {
                guard group.count >= 3 else { continue }
                let x0Values = group.map(\.x0).sorted()
                let x1Values = group.map(\.x1).sorted()
                let tableX0 = x0Values[x0Values.count / 2]
                let tableX1 = x1Values[x1Values.count / 2]
                guard tableX1 - tableX0 >= borderlessMinSpan else { continue }

                let lineYs = group.map(\.y)
                if let built = buildBorderlessTable(
                    tableX0: tableX0,
                    tableX1: tableX1,
                    lineYs: lineYs,
                    width: width,
                    height: height,
                    allHSegments: hSegments,
                    clusterSegments: group,
                    localTextLines: localTextLines,
                    toGlobalRect: toGlobalRect
                ) {
                    let overlapWithExisting = allAccepted.contains { existing in
                        let ix0 = max(built.x0, existing.x0)
                        let iy0 = max(built.y0, existing.y0)
                        let ix1 = min(built.x1, existing.x1)
                        let iy1 = min(built.y1, existing.y1)
                        guard ix1 > ix0 && iy1 > iy0 else { return false }
                        let interArea = (ix1 - ix0) * (iy1 - iy0)
                        let builtArea = (built.x1 - built.x0) * (built.y1 - built.y0)
                        let existArea = (existing.x1 - existing.x0) * (existing.y1 - existing.y0)
                        let minArea = min(builtArea, existArea)
                        return minArea > 0 && Double(interArea) >= Double(minArea) * 0.6
                    }
                    if !overlapWithExisting {
                        results.append(built)
                        allAccepted.append(built)
                    }
                }
            }
        }

        return results
    }

    private static func splitClusterByLargeVerticalGap(_ segs: [HSegment]) -> [[HSegment]] {
        guard segs.count >= 6 else { return [segs] }
        var groups: [[HSegment]] = []
        var current: [HSegment] = [segs[0]]
        for i in 1..<segs.count {
            let dy = segs[i].y - segs[i - 1].y
            if dy > 240 && current.count >= 3 && (segs.count - i) >= 3 {
                groups.append(current)
                current = [segs[i]]
            } else {
                current.append(segs[i])
            }
        }
        groups.append(current)
        return groups
    }

    private static func buildBorderlessTable(
        tableX0: Int,
        tableX1: Int,
        lineYs: [Int],
        width: Int,
        height: Int,
        allHSegments: [HSegment],
        clusterSegments: [HSegment],
        localTextLines: [CGRect],
        toGlobalRect: (Int, Int, Int, Int) -> CGRect
    ) -> LocalTableResult? {
        let tableWidth = tableX1 - tableX0

        let tableTextLines = localTextLines.filter { r in
            let overlap = min(r.maxX, CGFloat(tableX1)) - max(r.minX, CGFloat(tableX0))
            return overlap >= min(r.width * 0.5, 10)
                && r.minX >= CGFloat(tableX0 - 20)
                && r.maxX <= CGFloat(tableX1 + 20)
        }

        func hasExternalHBlocking(yMin: Int, yMax: Int) -> Bool {
            for h in allHSegments where h.y >= yMin && h.y <= yMax {
                let inCluster = clusterSegments.contains { $0.y == h.y && $0.x0 == h.x0 && $0.x1 == h.x1 }
                if inCluster { continue }
                let overlap = min(h.x1, tableX1) - max(h.x0, tableX0)
                if overlap >= tableWidth / 3 {
                    return true
                }
            }
            return false
        }

        var rowYs: [Int]?

        // 优先尝试经典三线表（恰 3 条线且表体内可聚出 >= 2 个文本数据行）
        if lineYs.count == 3 {
            let y0 = lineYs[0], y1 = lineYs[1], y2 = lineYs[2]
            if y1 - y0 >= threeLineHeaderMin && y1 - y0 <= threeLineHeaderMax && y2 - y1 >= threeLineBodyMin {
                let bodyLines = tableTextLines.filter { r in
                    r.midY >= CGFloat(y1 + 2) && r.midY <= CGFloat(y2 - 2)
                }
                let dataRowClusters = clusterTextRows(bodyLines)
                if dataRowClusters.count >= 2 {
                    var ys = [y0, y1]
                    for i in 0..<(dataRowClusters.count - 1) {
                        let splitY = Int(((dataRowClusters[i].midY + dataRowClusters[i + 1].midY) * 0.5).rounded())
                        if splitY - ys.last! >= 12 && y2 - splitY >= 12 {
                            ys.append(splitY)
                        }
                    }
                    ys.append(y2)
                    if ys.count - 1 >= 3 {
                        rowYs = ys
                    }
                }
            }
        }

        // 多行横线表（相邻有效行距 14...160 的区间数 >= 2）
        if rowYs == nil {
            var validIntervals: [Int] = []
            for i in 0..<(lineYs.count - 1) {
                let dy = lineYs[i + 1] - lineYs[i]
                if dy >= borderlessMinInterval && dy <= borderlessMaxInterval {
                    validIntervals.append(dy)
                }
            }
            guard validIntervals.count >= 2 else { return nil }

            let sortedIntervals = validIntervals.sorted()
            let medH = sortedIntervals[sortedIntervals.count / 2]

            var extended = lineYs
            if medH >= 18 && medH <= 80 && !tableTextLines.isEmpty {
                // 顶边延伸检查（包住无顶线的表头）
                let firstY = extended[0]
                let topSearchMin = CGFloat(max(0, firstY)) - CGFloat(medH) * 1.15
                let topSearchMax = CGFloat(firstY - 2)
                let topText = tableTextLines.filter { $0.midY >= topSearchMin && $0.midY <= topSearchMax }
                let extTopY = max(0, firstY - medH)
                if !topText.isEmpty && firstY - extTopY >= borderlessMinInterval
                    && !hasExternalHBlocking(yMin: extTopY, yMax: firstY - 2)
                {
                    extended.insert(extTopY, at: 0)
                }

                // 底边延伸检查（包住末行数据文字）
                let lastY = extended[extended.count - 1]
                let botSearchMin = CGFloat(lastY + 2)
                let botSearchMax = CGFloat(lastY) + CGFloat(medH) * 1.15
                let botText = tableTextLines.filter { $0.midY >= botSearchMin && $0.midY <= botSearchMax }
                let botRows = clusterTextRows(botText)
                let extBotY = min(height, lastY + medH)
                if botRows.count == 1 && extBotY - lastY >= borderlessMinInterval
                    && !hasExternalHBlocking(yMin: lastY + 2, yMax: extBotY)
                {
                    extended.append(extBotY)
                }
            }

            // 验证并确保严格升序
            var cleanYs = [extended[0]]
            for y in extended.dropFirst() {
                if y - cleanYs.last! >= borderlessMinInterval {
                    cleanYs.append(y)
                }
            }
            if cleanYs.count - 1 >= 2 {
                rowYs = cleanYs
            }
        }

        guard let finalRowYs = rowYs, finalRowYs.count - 1 >= 2 else { return nil }
        let tableY0 = finalRowYs[0]
        let tableY1 = finalRowYs[finalRowYs.count - 1]
        guard tableY1 - tableY0 >= minTableHeight else { return nil }

        let rowCount = finalRowYs.count - 1
        let tableRect = toGlobalRect(tableX0, tableY0, tableX1, tableY1)
        let rowRects = (0..<rowCount).map { r in
            toGlobalRect(tableX0, finalRowYs[r], tableX1, finalRowYs[r + 1])
        }

        // 文本列走廊（Column Gutters）推导列与单元格
        let (colRects, cellRects) = deriveColumnGutters(
            tableX0: tableX0,
            tableX1: tableX1,
            tableY0: tableY0,
            tableY1: tableY1,
            rowYs: finalRowYs,
            tableTextLines: tableTextLines,
            toGlobalRect: toGlobalRect
        )

        guard isPlausibleTableLayout(
            rowYs: finalRowYs,
            colCount: colRects.count,
            tableWidth: tableWidth,
            tableHeight: tableY1 - tableY0,
            screenWidth: width,
            screenHeight: height
        ) else { return nil }

        return LocalTableResult(
            x0: tableX0,
            y0: tableY0,
            x1: tableX1,
            y1: tableY1,
            table: DetectedVisualTable(
                tableRect: tableRect,
                rowRects: rowRects,
                columnRects: colRects,
                cellRects: cellRects
            )
        )
    }

    private struct TextRowCluster {
        let midY: CGFloat
    }

    private static func clusterTextRows(_ rects: [CGRect]) -> [TextRowCluster] {
        guard !rects.isEmpty else { return [] }
        let sorted = rects.sorted { $0.midY < $1.midY }
        var groups: [[CGRect]] = []
        for r in sorted {
            if var last = groups.last {
                let meanY = last.reduce(CGFloat(0)) { $0 + $1.midY } / CGFloat(last.count)
                if abs(r.midY - meanY) <= 10 {
                    last.append(r)
                    groups[groups.count - 1] = last
                    continue
                }
            }
            groups.append([r])
        }
        return groups.map { group in
            let meanY = group.reduce(CGFloat(0)) { $0 + $1.midY } / CGFloat(group.count)
            return TextRowCluster(midY: meanY)
        }
    }

    private static func deriveColumnGutters(
        tableX0: Int,
        tableX1: Int,
        tableY0: Int,
        tableY1: Int,
        rowYs: [Int],
        tableTextLines: [CGRect],
        toGlobalRect: (Int, Int, Int, Int) -> CGRect
    ) -> ([CGRect], [CGRect]) {
        let rowCount = rowYs.count - 1
        let tableWidth = tableX1 - tableX0
        guard rowCount >= 2, tableWidth > 0, !tableTextLines.isEmpty else {
            return ([], [])
        }

        // 过滤跨列长标题行（宽度 > 65% 表宽）
        let maxBoxWidth = CGFloat(tableWidth) * 0.65
        var rowsBoxes = [[CGRect]](repeating: [], count: rowCount)
        for r in tableTextLines {
            guard r.width <= maxBoxWidth,
                  r.midY >= CGFloat(tableY0),
                  r.midY <= CGFloat(tableY1)
            else { continue }
            for rowIdx in 0..<rowCount {
                let top = CGFloat(rowYs[rowIdx])
                let bot = CGFloat(rowYs[rowIdx + 1])
                if r.midY >= top && (r.midY < bot || (rowIdx == rowCount - 1 && r.midY <= bot)) {
                    rowsBoxes[rowIdx].append(r)
                    break
                }
            }
        }

        let activeRowIndices = (0..<rowCount).filter { !rowsBoxes[$0].isEmpty }
        let activeRows = activeRowIndices.count
        guard activeRows >= 2 else { return ([], []) }

        var coverage = [Int](repeating: 0, count: tableWidth)
        var lastRowMark = [Int](repeating: -1, count: tableWidth)

        for rowIdx in activeRowIndices {
            for box in rowsBoxes[rowIdx] {
                let dx0 = max(0, Int(floor(box.minX)) - tableX0)
                let dx1 = min(tableWidth, Int(ceil(box.maxX)) - tableX0)
                guard dx0 < dx1 else { continue }
                for dx in dx0..<dx1 {
                    if lastRowMark[dx] != rowIdx {
                        lastRowMark[dx] = rowIdx
                        coverage[dx] += 1
                    }
                }
            }
        }

        let maxGutterCov = max(0, activeRows / 10)
        let minStableContentCov = max(2, activeRows / 2)

        // 找出存在稳定文字内容的全局起止范围
        guard let firstStable = coverage.firstIndex(where: { $0 >= minStableContentCov }),
              let lastStable = coverage.lastIndex(where: { $0 >= minStableContentCov }),
              firstStable < lastStable
        else { return ([], []) }

        // 收集所有内部空白走廊 [gStart, gEnd)
        var rawGutters: [(Int, Int)] = []
        var dx = firstStable
        while dx <= lastStable {
            if coverage[dx] <= maxGutterCov {
                let start = dx
                while dx <= lastStable && coverage[dx] <= maxGutterCov {
                    dx += 1
                }
                let end = dx
                if end - start >= gutterMinWidth {
                    rawGutters.append((start, end))
                }
            } else {
                dx += 1
            }
        }
        guard !rawGutters.isEmpty else { return ([], []) }

        // 过滤：确保每个分隔处左右相邻列内均有稳定文字内容，且列宽 >= 28pt
        var colLines: [Int] = []
        var prevEnd = 0
        for i in 0..<rawGutters.count {
            let (gStart, gEnd) = rawGutters[i]
            let leftHasStable = coverage[prevEnd..<gStart].contains { $0 >= minStableContentCov }
            let nextStart = (i + 1 < rawGutters.count) ? rawGutters[i + 1].0 : tableWidth
            let rightHasStable = coverage[gEnd..<nextStart].contains { $0 >= minStableContentCov }
            guard leftHasStable && rightHasStable else { continue }

            let midX = tableX0 + (gStart + gEnd) / 2
            let lastColX = colLines.last ?? tableX0
            if midX - lastColX >= gutterMinColWidth && tableX1 - midX >= gutterMinColWidth {
                colLines.append(midX)
                prevEnd = gEnd
            }
        }

        let colXs = [tableX0] + colLines + [tableX1]
        let colCount = colXs.count - 1
        guard colCount >= 2 && colCount <= 16 else { return ([], []) }
        for c in 0..<colCount {
            guard colXs[c + 1] - colXs[c] >= gutterMinColWidth else { return ([], []) }
        }

        // 验证至少 60% 有文字行中存在 >= 2 个不同列的文本落位
        var multiColRows = 0
        for rowIdx in activeRowIndices {
            var hitCols = Set<Int>()
            for box in rowsBoxes[rowIdx] {
                let mx = box.midX
                for c in 0..<colCount {
                    if mx >= CGFloat(colXs[c]) && mx <= CGFloat(colXs[c + 1]) {
                        hitCols.insert(c)
                        break
                    }
                }
            }
            if hitCols.count >= 2 {
                multiColRows += 1
            }
        }
        guard multiColRows * 100 >= activeRows * 60 else { return ([], []) }

        let colRects = (0..<colCount).map { c in
            toGlobalRect(colXs[c], tableY0, colXs[c + 1], tableY1)
        }
        var cellRects: [CGRect] = []
        cellRects.reserveCapacity(rowCount * colCount)
        for r in 0..<rowCount {
            for c in 0..<colCount {
                cellRects.append(toGlobalRect(colXs[c], rowYs[r], colXs[c + 1], rowYs[r + 1]))
            }
        }

        return (colRects, cellRects)
    }
}
