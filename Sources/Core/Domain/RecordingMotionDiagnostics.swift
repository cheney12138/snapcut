import CoreGraphics
import Foundation

/// 归一化裁剪兴趣区域（原点左上 Y-down，归一化坐标 `[0, 1]`）
public struct NormalizedCropROI: Equatable, Codable, Sendable {
    public let x: Double
    public let y: Double
    public let width: Double
    public let height: Double

    public init?(x: Double, y: Double, width: Double, height: Double) {
        guard x.isFinite, y.isFinite, width.isFinite, height.isFinite,
              width > 0, height > 0 else {
            return nil
        }

        let minX = min(max(0.0, x), 1.0)
        let maxX = min(max(0.0, x + width), 1.0)
        let minY = min(max(0.0, y), 1.0)
        let maxY = min(max(0.0, y + height), 1.0)

        let clampedW = maxX - minX
        let clampedH = maxY - minY
        guard clampedW > 0.01, clampedH > 0.01 else {
            return nil
        }

        self.x = minX
        self.y = minY
        self.width = clampedW
        self.height = clampedH
    }

    public var area: Double { width * height }

    public var cgRect: CGRect {
        CGRect(x: x, y: y, width: width, height: height)
    }

    /// 基于自身宽高各扩展指定比例 padding（默认 10%，至少扩 `0.02`），并钳制回 `[0, 1]`
    public func expanded(paddingRatio: Double = 0.10) -> NormalizedCropROI {
        let safeRatio = paddingRatio.isFinite ? max(0.0, paddingRatio) : 0.0
        let padX = max(0.02, width * safeRatio)
        let padY = max(0.02, height * safeRatio)

        let minX = max(0.0, x - padX)
        let minY = max(0.0, y - padY)
        let maxX = min(1.0, x + width + padX)
        let maxY = min(1.0, y + height + padY)

        return NormalizedCropROI(
            x: minX,
            y: minY,
            width: maxX - minX,
            height: maxY - minY
        ) ?? self
    }

    /// 将全画幅 `[0, 1]` 归一化点线性映射到裁剪框局部 `[0, 1]`；落出框外返回 `nil`
    public func mapNormalizedPoint(_ point: CGPoint) -> CGPoint? {
        guard point.x.isFinite, point.y.isFinite, width > 0, height > 0 else {
            return nil
        }
        let localX = (Double(point.x) - x) / width
        let localY = (Double(point.y) - y) / height
        guard localX >= 0.0, localX <= 1.0, localY >= 0.0, localY <= 1.0 else {
            return nil
        }
        return CGPoint(x: localX, y: localY)
    }

    /// 换算为合法整数像素裁剪矩形（不越界且宽高在图像允许时 `>= 16`）
    public func pixelRect(imageWidth: Int, imageHeight: Int) -> CGRect {
        AIExportPolicy.resolveCropRect(
            normalized: cgRect,
            pixelWidth: imageWidth,
            pixelHeight: imageHeight
        )
    }

    /// 求两个可选裁剪框的最小外接并集
    public static func union(_ a: NormalizedCropROI?, _ b: NormalizedCropROI?) -> NormalizedCropROI? {
        switch (a, b) {
        case (.none, .none):
            return nil
        case (.some(let roi), .none), (.none, .some(let roi)):
            return roi
        case (.some(let lhs), .some(let rhs)):
            let minX = min(lhs.x, rhs.x)
            let minY = min(lhs.y, rhs.y)
            let maxX = max(lhs.x + lhs.width, rhs.x + rhs.width)
            let maxY = max(lhs.y + lhs.height, rhs.y + rhs.height)
            return NormalizedCropROI(
                x: minX,
                y: minY,
                width: maxX - minX,
                height: maxY - minY
            )
        }
    }
}

/// 录屏单帧差分与变化区域采样点
public struct VideoMotionFrameSample: Equatable, Codable, Sendable {
    /// 相对录制开始的 PTS（秒）
    public let timestamp: TimeInterval
    /// 与上一帧 PTS 差（首帧为 0）
    public let dtSeconds: TimeInterval
    /// 全局平均绝对亮度差（0...1）
    public let madScore: Double
    /// 变化像素占比（0...1）
    public let changedRatio: Double
    /// 本帧有变化像素的外接框，无变化为 `nil`
    public let changedBBox: NormalizedCropROI?

    public init(
        timestamp: TimeInterval,
        dtSeconds: TimeInterval,
        madScore: Double,
        changedRatio: Double,
        changedBBox: NormalizedCropROI? = nil
    ) {
        self.timestamp = timestamp
        self.dtSeconds = dtSeconds
        self.madScore = madScore
        self.changedRatio = changedRatio
        self.changedBBox = changedBBox
    }

    public var isMotionActive: Bool {
        madScore >= 0.004 || changedRatio >= 0.003
    }
}

/// 聚类后的活跃运动时间段
public struct ActiveMotionSegment: Equatable, Codable, Sendable {
    public let index: Int
    public let start: TimeInterval
    public let end: TimeInterval
    public let peakDeltaScore: Double
    public let peakChangedRatio: Double
    public let activeBBox: NormalizedCropROI?

    public init(
        index: Int,
        start: TimeInterval,
        end: TimeInterval,
        peakDeltaScore: Double,
        peakChangedRatio: Double,
        activeBBox: NormalizedCropROI?
    ) {
        self.index = index
        self.start = start
        self.end = end
        self.peakDeltaScore = peakDeltaScore
        self.peakChangedRatio = peakChangedRatio
        self.activeBBox = activeBBox
    }

    public var duration: TimeInterval { max(0, end - start) }
}

/// 活跃运动段内检出的卡顿 / 冻结事件
public struct MotionHitchEvent: Equatable, Codable, Sendable {
    public enum Kind: String, Codable, Sendable {
        case staticFrames = "static_frames"
        case ptsGap = "pts_gap"
    }

    public let segmentIndex: Int
    public let start: TimeInterval
    public let end: TimeInterval
    public let stallMs: Int
    public let kind: Kind
    public let frameCount: Int

    public init(
        segmentIndex: Int,
        start: TimeInterval,
        end: TimeInterval,
        stallMs: Int,
        kind: Kind,
        frameCount: Int
    ) {
        self.segmentIndex = segmentIndex
        self.start = start
        self.end = end
        self.stallMs = stallMs
        self.kind = kind
        self.frameCount = frameCount
    }
}

/// 录屏运动体检与卡顿诊断结果（0 视觉 Token 直出纯文本 + 指导局部高清钻取）
public struct RecordingMotionDiagnostics: Equatable, Codable, Sendable {
    public var schemaVersion: Int = 1
    public let durationSeconds: TimeInterval
    public let pixelWidth: Int
    public let pixelHeight: Int
    public let nominalFPS: Double
    public let actualFrameCount: Int
    public let isVFR: Bool
    public let activeBBox: NormalizedCropROI?
    public let staticBackgroundPercent: Int
    public let recommendedAutoCropROI: NormalizedCropROI?
    public let activeSegments: [ActiveMotionSegment]
    public let hitches: [MotionHitchEvent]
    public let samples: [VideoMotionFrameSample]

    public init(
        schemaVersion: Int = 1,
        durationSeconds: TimeInterval,
        pixelWidth: Int,
        pixelHeight: Int,
        nominalFPS: Double,
        actualFrameCount: Int,
        isVFR: Bool,
        activeBBox: NormalizedCropROI?,
        staticBackgroundPercent: Int,
        recommendedAutoCropROI: NormalizedCropROI?,
        activeSegments: [ActiveMotionSegment],
        hitches: [MotionHitchEvent],
        samples: [VideoMotionFrameSample]
    ) {
        self.schemaVersion = schemaVersion
        self.durationSeconds = durationSeconds
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.nominalFPS = nominalFPS
        self.actualFrameCount = actualFrameCount
        self.isVFR = isVFR
        self.activeBBox = activeBBox
        self.staticBackgroundPercent = staticBackgroundPercent
        self.recommendedAutoCropROI = recommendedAutoCropROI
        self.activeSegments = activeSegments
        self.hitches = hitches
        self.samples = samples
    }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion
        case durationSeconds
        case pixelWidth
        case pixelHeight
        case nominalFPS
        case actualFrameCount
        case isVFR
        case activeBBox
        case staticBackgroundPercent
        case recommendedAutoCropROI
        case activeSegments
        case hitches
        case samples
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = (try? container.decodeIfPresent(Int.self, forKey: .schemaVersion)) ?? 1
        durationSeconds = max(0, (try? container.decodeIfPresent(TimeInterval.self, forKey: .durationSeconds)) ?? 0)
        pixelWidth = max(1, (try? container.decodeIfPresent(Int.self, forKey: .pixelWidth)) ?? 1)
        pixelHeight = max(1, (try? container.decodeIfPresent(Int.self, forKey: .pixelHeight)) ?? 1)
        nominalFPS = (try? container.decodeIfPresent(Double.self, forKey: .nominalFPS)) ?? 30.0
        actualFrameCount = max(0, (try? container.decodeIfPresent(Int.self, forKey: .actualFrameCount)) ?? 0)
        isVFR = (try? container.decodeIfPresent(Bool.self, forKey: .isVFR)) ?? false
        activeBBox = try? container.decodeIfPresent(NormalizedCropROI.self, forKey: .activeBBox)
        staticBackgroundPercent = min(100, max(0, (try? container.decodeIfPresent(Int.self, forKey: .staticBackgroundPercent)) ?? 100))
        recommendedAutoCropROI = try? container.decodeIfPresent(NormalizedCropROI.self, forKey: .recommendedAutoCropROI)
        activeSegments = (try? container.decodeIfPresent([ActiveMotionSegment].self, forKey: .activeSegments)) ?? []
        hitches = (try? container.decodeIfPresent([MotionHitchEvent].self, forKey: .hitches)) ?? []
        samples = (try? container.decodeIfPresent([VideoMotionFrameSample].self, forKey: .samples)) ?? []
    }

    /// 转换为 `StoryboardPlanner` 可直接消费的差分样本（兼顾小范围高对比动效）
    public var deltaSamples: [VideoFrameDeltaSample] {
        samples.map { sample in
            VideoFrameDeltaSample(
                timestamp: sample.timestamp,
                deltaScore: max(sample.madScore, sample.changedRatio * 0.8)
            )
        }
    }
}

/// 录屏运动诊断、双模卡顿检测与智能裁剪 ROI 纯算法
public enum RecordingMotionAnalyzer {
    private static let mergeGapSeconds: TimeInterval = 0.22
    private static let staticMADThreshold: Double = 0.001
    private static let staticChangedThreshold: Double = 0.0005
    private static let minHitchDurationSeconds: TimeInterval = 0.050
    private static let maxAutoCropArea: Double = 0.65
    private static let minAutoCropPixelEdge: CGFloat = 120

    public static func analyze(
        samples: [VideoMotionFrameSample],
        durationSeconds: TimeInterval,
        pixelWidth: Int,
        pixelHeight: Int,
        nominalFPS: Double,
        actualFrameCount: Int
    ) -> RecordingMotionDiagnostics {
        let safeDuration = durationSeconds.isFinite ? max(0, durationSeconds) : 0
        let safeWidth = max(1, pixelWidth)
        let safeHeight = max(1, pixelHeight)
        let safeNominalFPS = (nominalFPS.isFinite && nominalFPS > 0) ? nominalFPS : 30.0
        let safeFrameCount = max(0, actualFrameCount)

        let sortedSamples = samples
            .filter {
                $0.timestamp.isFinite && $0.dtSeconds.isFinite
                    && $0.madScore.isFinite && $0.changedRatio.isFinite
            }
            .sorted { $0.timestamp < $1.timestamp }

        guard !sortedSamples.isEmpty else {
            return RecordingMotionDiagnostics(
                durationSeconds: safeDuration,
                pixelWidth: safeWidth,
                pixelHeight: safeHeight,
                nominalFPS: safeNominalFPS,
                actualFrameCount: safeFrameCount,
                isVFR: false,
                activeBBox: nil,
                staticBackgroundPercent: 100,
                recommendedAutoCropROI: nil,
                activeSegments: [],
                hitches: [],
                samples: []
            )
        }

        let isVFR = detectVFR(in: sortedSamples)
        let activeIndices = sortedSamples.indices.filter { sortedSamples[$0].isMotionActive }

        var segments: [ActiveMotionSegment] = []
        var hitches: [MotionHitchEvent] = []
        var globalRawBBox: NormalizedCropROI?

        if !activeIndices.isEmpty {
            var clusterStartPos = 0
            while clusterStartPos < activeIndices.count {
                var clusterEndPos = clusterStartPos
                while clusterEndPos + 1 < activeIndices.count {
                    let curIdx = activeIndices[clusterEndPos]
                    let nextIdx = activeIndices[clusterEndPos + 1]
                    if sortedSamples[nextIdx].timestamp - sortedSamples[curIdx].timestamp <= mergeGapSeconds {
                        clusterEndPos += 1
                    } else {
                        break
                    }
                }

                let segNumber = segments.count + 1
                let firstIdx = activeIndices[clusterStartPos]
                let lastIdx = activeIndices[clusterEndPos]

                var peakDelta = 0.0
                var peakChanged = 0.0
                var segRawBBox: NormalizedCropROI?

                for pos in clusterStartPos...clusterEndPos {
                    let sample = sortedSamples[activeIndices[pos]]
                    let combined = max(sample.madScore, sample.changedRatio * 0.8)
                    peakDelta = max(peakDelta, combined)
                    peakChanged = max(peakChanged, sample.changedRatio)
                    segRawBBox = NormalizedCropROI.union(segRawBBox, sample.changedBBox)
                    globalRawBBox = NormalizedCropROI.union(globalRawBBox, sample.changedBBox)
                }

                let segment = ActiveMotionSegment(
                    index: segNumber,
                    start: sortedSamples[firstIdx].timestamp,
                    end: sortedSamples[lastIdx].timestamp,
                    peakDeltaScore: peakDelta,
                    peakChangedRatio: peakChanged,
                    activeBBox: segRawBBox?.expanded(paddingRatio: 0.10)
                )
                segments.append(segment)

                let segmentHitches = detectHitches(
                    in: sortedSamples,
                    firstActiveIndex: firstIdx,
                    lastActiveIndex: lastIdx,
                    segmentIndex: segNumber,
                    nominalFPS: safeNominalFPS
                )
                hitches.append(contentsOf: segmentHitches)

                clusterStartPos = clusterEndPos + 1
            }
        }

        let globalActiveBBox = globalRawBBox?.expanded(paddingRatio: 0.10)
        let staticBackgroundPercent: Int
        if let globalActiveBBox {
            let activeArea = min(1.0, max(0.0, globalActiveBBox.area))
            staticBackgroundPercent = min(100, max(0, Int(((1.0 - activeArea) * 100.0).rounded())))
        } else {
            staticBackgroundPercent = 100
        }

        let recommendedAutoCropROI = validatedAutoCropROI(
            globalActiveBBox,
            pixelWidth: safeWidth,
            pixelHeight: safeHeight
        )

        return RecordingMotionDiagnostics(
            durationSeconds: safeDuration,
            pixelWidth: safeWidth,
            pixelHeight: safeHeight,
            nominalFPS: safeNominalFPS,
            actualFrameCount: safeFrameCount,
            isVFR: isVFR,
            activeBBox: globalActiveBBox,
            staticBackgroundPercent: staticBackgroundPercent,
            recommendedAutoCropROI: recommendedAutoCropROI,
            activeSegments: segments,
            hitches: hitches,
            samples: sortedSamples
        )
    }

    /// 优先按局部时间窗求活跃样本的外接框推荐裁剪；若窗口内无活跃样本则回落全局推荐
    public static func recommendedCropROI(
        in diagnostics: RecordingMotionDiagnostics,
        range: VideoTrimRange
    ) -> NormalizedCropROI? {
        let start = max(0, range.start)
        let end = max(start, range.end)
        let windowActive = diagnostics.samples.filter {
            $0.timestamp >= start && $0.timestamp <= end && $0.isMotionActive
        }

        var windowRawBBox: NormalizedCropROI?
        for sample in windowActive {
            windowRawBBox = NormalizedCropROI.union(windowRawBBox, sample.changedBBox)
        }

        if let windowRawBBox {
            let expanded = windowRawBBox.expanded(paddingRatio: 0.10)
            return validatedAutoCropROI(
                expanded,
                pixelWidth: diagnostics.pixelWidth,
                pixelHeight: diagnostics.pixelHeight
            )
        }

        guard windowActive.isEmpty else {
            return nil
        }
        return diagnostics.recommendedAutoCropROI
    }

    /// 诚实保守基线：直接按 1fps 抽原始帧喂给 LLM（保守上限 12 帧、至少 2 帧）的总视觉 Token
    public static func baselineVisionTokens(
        durationSeconds: TimeInterval,
        pixelWidth: Int,
        pixelHeight: Int,
        tier: AIImageQualityTier = .standard
    ) -> Int {
        _ = tier
        let safeDuration = durationSeconds.isFinite ? max(0, durationSeconds) : 0
        let frameCount = min(12, max(2, Int(safeDuration.rounded(.up))))
        let perFrameTokens = AIExportPolicy.estimateTokens(width: pixelWidth, height: pixelHeight)
        return frameCount * perFrameTokens
    }

    /// 生成 ≤20 行高信噪比中文结构化运动诊断摘要（0 视觉 Token）；可选附加紧凑逐帧表
    public static func renderSummaryText(
        diagnostics: RecordingMotionDiagnostics,
        range: VideoTrimRange,
        events: [RecordingTelemetryEvent],
        sourceApp: String?,
        captureID: String?,
        includeFrameTable: Bool = false,
        maxTableRows: Int = 60
    ) -> String {
        let safeStart = max(0, range.start)
        let safeEnd = max(safeStart, range.end)
        let trimmedID = captureID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let trimmedApp = sourceApp?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        var metaParts: [String] = []
        if !trimmedID.isEmpty { metaParts.append("id=\(trimmedID)") }
        if !trimmedApp.isEmpty { metaParts.append("app=\(trimmedApp)") }
        metaParts.append("\(diagnostics.pixelWidth)x\(diagnostics.pixelHeight)")
        metaParts.append(String(format: "%.2fs", diagnostics.durationSeconds))
        metaParts.append(String(format: "%.0ffps(%@)", diagnostics.nominalFPS, diagnostics.isVFR ? "VFR" : "CFR"))
        metaParts.append("帧数=\(diagnostics.actualFrameCount)")
        metaParts.append(String(format: "窗口=%.2f-%.2fs", safeStart, safeEnd))

        var lines: [String] = [
            "[录屏运动诊断 · 0 视觉 Token] " + metaParts.joined(separator: " | ")
        ]

        // Active BBox 与静态背景占比
        if let bbox = diagnostics.activeBBox {
            let areaPct = Int((bbox.area * 100.0).rounded())
            let cropHint = diagnostics.recommendedAutoCropROI != nil
                ? "可触发 auto_crop=true"
                : "覆盖面较广(建议整帧)"
            lines.append(String(
                format: "有效变化区: x=%.2f y=%.2f w=%.2f h=%.2f (面积 %d%% · 静态背景 %d%% · %@)",
                bbox.x, bbox.y, bbox.width, bbox.height,
                areaPct, diagnostics.staticBackgroundPercent, cropHint
            ))
        } else {
            lines.append("有效变化区: 无显著画面变化 (静态背景 \(diagnostics.staticBackgroundPercent)%)")
        }

        // 活跃区间列表（限 3 行以控总行数 <= 20）
        let windowSegments = diagnostics.activeSegments.filter {
            $0.end >= safeStart && $0.start <= safeEnd
        }
        if windowSegments.isEmpty {
            lines.append("活跃区间: 窗口内无显著运动段")
        } else {
            let headSegs = windowSegments.prefix(3).map { seg in
                String(
                    format: "#%d[%.2f-%.2fs Δ%.1f%%]",
                    seg.index, seg.start, seg.end, seg.peakDeltaScore * 100.0
                )
            }.joined(separator: ", ")
            let extra = windowSegments.count > 3 ? " (+\(windowSegments.count - 3)段)" : ""
            lines.append("活跃区间(\(windowSegments.count)): \(headSegs)\(extra)")
        }

        // ⚠️ 中途冻结告警（限 4 行）
        let windowHitches = diagnostics.hitches.filter {
            $0.end >= safeStart && $0.start <= safeEnd
        }
        if windowHitches.isEmpty {
            lines.append("⚠️ 卡顿告警: 0 处（无中途冻结）")
        } else {
            lines.append("⚠️ 卡顿告警: 检出 \(windowHitches.count) 处中途冻结")
            for hitch in windowHitches.prefix(3) {
                lines.append(String(
                    format: "  - ⚠️ 段#%d %.2fs..%.2fs | stall=%dms | %@ (%d帧)",
                    hitch.segmentIndex, hitch.start, hitch.end,
                    hitch.stallMs, hitch.kind.rawValue, hitch.frameCount
                ))
            }
            if windowHitches.count > 3 {
                lines.append("  - 其余 \(windowHitches.count - 3) 处卡顿已省略，可缩小 start_sec/end_sec 排查")
            }
        }

        // 交互点击/快捷键事件时间轴（限 4 行）
        let windowEvents = events
            .filter { $0.timestamp.isFinite && $0.timestamp >= safeStart && $0.timestamp <= safeEnd }
            .sorted { $0.timestamp < $1.timestamp }
        if windowEvents.isEmpty {
            lines.append("交互事件: 无点击/快捷键记录")
        } else {
            let formattedEvents = windowEvents.prefix(4).map { ev -> String in
                let t = String(format: "%.2fs", ev.timestamp)
                switch ev.kind {
                case .leftClick:
                    if let nx = ev.normalizedX, let ny = ev.normalizedY {
                        return String(format: "%@ 左键(%.2f,%.2f)", t, nx, ny)
                    }
                    return "\(t) 左键"
                case .rightClick:
                    if let nx = ev.normalizedX, let ny = ev.normalizedY {
                        return String(format: "%@ 右键(%.2f,%.2f)", t, nx, ny)
                    }
                    return "\(t) 右键"
                case .shortcut:
                    let key = ev.keyLabel?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    return key.isEmpty ? "\(t) 快捷键" : "\(t) \(key)"
                }
            }.joined(separator: " · ")
            let extraEv = windowEvents.count > 4 ? " (+\(windowEvents.count - 4)条)" : ""
            lines.append("交互事件(\(windowEvents.count)): \(formattedEvents)\(extraEv)")
        }

        // 下一步钻取建议
        let idArg = trimmedID.isEmpty ? "latest" : trimmedID
        let drillStart: TimeInterval
        let drillEnd: TimeInterval
        if let firstHitch = windowHitches.first {
            drillStart = max(safeStart, firstHitch.start - 0.35)
            drillEnd = min(safeEnd, firstHitch.end + 0.35)
        } else if let firstSeg = windowSegments.first {
            drillStart = max(safeStart, firstSeg.start)
            drillEnd = min(safeEnd, firstSeg.end)
        } else {
            drillStart = safeStart
            drillEnd = safeEnd
        }
        let windowCrop = recommendedCropROI(
            in: diagnostics,
            range: VideoTrimRange(start: drillStart, end: drillEnd, totalDuration: max(diagnostics.durationSeconds, drillEnd))
        )
        let cropArg = windowCrop != nil ? ", auto_crop=true" : ""
        lines.append(String(
            format: "下一步建议: get_recording_storyboard(id=\"%@\", start_sec=%.2f, end_sec=%.2f, sampling_mode=\"dense\", max_frames=12%@)",
            idArg, drillStart, drillEnd, cropArg
        ))

        if includeFrameTable {
            let safeMaxRows = max(1, maxTableRows)
            let windowSamples = diagnostics.samples.filter {
                $0.timestamp >= safeStart && $0.timestamp <= safeEnd
            }
            let tableSource = windowSamples.isEmpty ? diagnostics.samples : windowSamples
            if !tableSource.isEmpty {
                lines.append("t_s | dt_ms | mad% | changed%")
                let selectedRows = downsampleUniform(tableSource, maxCount: safeMaxRows)
                for row in selectedRows {
                    lines.append(String(
                        format: "%.3f | %.1f | %.2f%% | %.2f%%",
                        row.timestamp,
                        row.dtSeconds * 1000.0,
                        row.madScore * 100.0,
                        row.changedRatio * 100.0
                    ))
                }
            }
        }

        return lines.joined(separator: "\n")
    }

    // MARK: - Private Helpers

    private static func validatedAutoCropROI(
        _ roi: NormalizedCropROI?,
        pixelWidth: Int,
        pixelHeight: Int
    ) -> NormalizedCropROI? {
        guard let roi, roi.area <= maxAutoCropArea else {
            return nil
        }
        let pxRect = roi.pixelRect(imageWidth: pixelWidth, imageHeight: pixelHeight)
        guard pxRect.width >= minAutoCropPixelEdge,
              pxRect.height >= minAutoCropPixelEdge else {
            return nil
        }
        return roi
    }

    private static func detectVFR(in sortedSamples: [VideoMotionFrameSample]) -> Bool {
        let positiveDts = sortedSamples.map(\.dtSeconds).filter { $0 > 0 }.sorted()
        guard positiveDts.count >= 3 else { return false }

        let medianDt = median(ofSorted: positiveDts)
        guard medianDt > 0 else { return false }

        let p90Idx = min(positiveDts.count - 1, Int((Double(positiveDts.count - 1) * 0.90).rounded(.up)))
        let p90Dt = positiveDts[p90Idx]
        let maxDt = positiveDts[positiveDts.count - 1]
        return (p90Dt / medianDt) > 1.8 || maxDt > 2.2 * medianDt
    }

    private static func detectHitches(
        in sortedSamples: [VideoMotionFrameSample],
        firstActiveIndex: Int,
        lastActiveIndex: Int,
        segmentIndex: Int,
        nominalFPS: Double
    ) -> [MotionHitchEvent] {
        guard lastActiveIndex > firstActiveIndex + 1 else {
            // 仅两帧相邻活跃帧时仍检查后一帧是否存在 VFR PTS 断档
            if lastActiveIndex == firstActiveIndex + 1 {
                let sample = sortedSamples[lastActiveIndex]
                let fallbackDt = min(1.0 / 15.0, max(1.0 / 120.0, 1.0 / nominalFPS))
                let ptsThreshold = max(minHitchDurationSeconds, 2.5 * fallbackDt)
                if sample.dtSeconds >= ptsThreshold - 1e-6 {
                    let endTs = sample.timestamp
                    let startTs = max(sortedSamples[firstActiveIndex].timestamp, endTs - sample.dtSeconds)
                    return [
                        MotionHitchEvent(
                            segmentIndex: segmentIndex,
                            start: startTs,
                            end: endTs,
                            stallMs: Int((sample.dtSeconds * 1000.0).rounded()),
                            kind: .ptsGap,
                            frameCount: 1
                        )
                    ]
                }
            }
            return []
        }

        var results: [MotionHitchEvent] = []

        // 1. CFR 静态冻结检测：严格位于首活跃帧之后、尾活跃帧之前
        var cursor = firstActiveIndex + 1
        while cursor < lastActiveIndex {
            let sample = sortedSamples[cursor]
            if isNearStatic(sample) {
                let runStart = cursor
                var runEnd = cursor
                while runEnd + 1 < lastActiveIndex && isNearStatic(sortedSamples[runEnd + 1]) {
                    runEnd += 1
                }
                let frameCount = runEnd - runStart + 1
                let freezeStart = sortedSamples[runStart].timestamp
                let freezeEnd = sortedSamples[runEnd + 1].timestamp
                let freezeDuration = max(0, freezeEnd - freezeStart)

                if frameCount >= 3 && freezeDuration >= minHitchDurationSeconds - 1e-6 {
                    results.append(MotionHitchEvent(
                        segmentIndex: segmentIndex,
                        start: freezeStart,
                        end: freezeEnd,
                        stallMs: Int((freezeDuration * 1000.0).rounded()),
                        kind: .staticFrames,
                        frameCount: frameCount
                    ))
                }
                cursor = runEnd + 1
            } else {
                cursor += 1
            }
        }

        // 2. VFR PTS 断档检测：基于段内活跃帧的典型 dt（钳制在 1/120 ... 1/15 防误判低帧率 GIF）
        let activeDts = (firstActiveIndex...lastActiveIndex)
            .map { sortedSamples[$0] }
            .filter { $0.isMotionActive && $0.dtSeconds > 0 }
            .map(\.dtSeconds)
            .sorted()
        let rawMedianDt = activeDts.isEmpty ? (1.0 / nominalFPS) : median(ofSorted: activeDts)
        let clampedMedianDt = min(1.0 / 15.0, max(1.0 / 120.0, rawMedianDt))
        let ptsThreshold = max(minHitchDurationSeconds, 2.5 * clampedMedianDt)

        for idx in (firstActiveIndex + 1)...lastActiveIndex {
            let cur = sortedSamples[idx]
            guard cur.dtSeconds >= ptsThreshold - 1e-6 else { continue }

            let gapEnd = cur.timestamp
            let gapStart = max(sortedSamples[firstActiveIndex].timestamp, gapEnd - cur.dtSeconds)

            let coveredByStatic = results.contains { staticEvent in
                staticEvent.kind == .staticFrames
                    && max(gapStart, staticEvent.start) < min(gapEnd, staticEvent.end) + 0.001
            }
            guard !coveredByStatic else { continue }

            results.append(MotionHitchEvent(
                segmentIndex: segmentIndex,
                start: gapStart,
                end: gapEnd,
                stallMs: Int((cur.dtSeconds * 1000.0).rounded()),
                kind: .ptsGap,
                frameCount: 1
            ))
        }

        return results.sorted { $0.start < $1.start }
    }

    private static func isNearStatic(_ sample: VideoMotionFrameSample) -> Bool {
        sample.madScore < staticMADThreshold && sample.changedRatio < staticChangedThreshold
    }

    private static func median(ofSorted values: [Double]) -> Double {
        let count = values.count
        guard count > 0 else { return 0 }
        if count % 2 == 1 {
            return values[count / 2]
        }
        return (values[count / 2 - 1] + values[count / 2]) * 0.5
    }

    private static func downsampleUniform<T>(_ items: [T], maxCount: Int) -> [T] {
        guard items.count > maxCount, maxCount > 1 else {
            return Array(items.prefix(maxCount))
        }
        var selected: [T] = []
        selected.reserveCapacity(maxCount)
        let lastIndex = items.count - 1
        for i in 0..<maxCount {
            let idx = Int((Double(i) * Double(lastIndex) / Double(maxCount - 1)).rounded())
            selected.append(items[min(lastIndex, max(0, idx))])
        }
        return selected
    }
}
