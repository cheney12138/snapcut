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
    public let motionDensityGrid: [Double]?
    public let suggestedCropROI: NormalizedCropROI?
    public let suggestedCropReason: String?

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
        samples: [VideoMotionFrameSample],
        motionDensityGrid: [Double]? = nil,
        suggestedCropROI: NormalizedCropROI? = nil,
        suggestedCropReason: String? = nil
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
        self.motionDensityGrid = motionDensityGrid
        self.suggestedCropROI = suggestedCropROI
        self.suggestedCropReason = suggestedCropReason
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
        case motionDensityGrid
        case suggestedCropROI
        case suggestedCropReason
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
        motionDensityGrid = try? container.decodeIfPresent([Double].self, forKey: .motionDensityGrid)
        suggestedCropROI = try? container.decodeIfPresent(NormalizedCropROI.self, forKey: .suggestedCropROI)
        suggestedCropReason = try? container.decodeIfPresent(String.self, forKey: .suggestedCropReason)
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

    private static let densityGridSize = 16
    private static let densityGridCellCount = 256

    public static func analyze(
        samples: [VideoMotionFrameSample],
        durationSeconds: TimeInterval,
        pixelWidth: Int,
        pixelHeight: Int,
        nominalFPS: Double,
        actualFrameCount: Int,
        motionDensityGrid: [Double]? = nil,
        events: [RecordingTelemetryEvent] = []
    ) -> RecordingMotionDiagnostics {
        let safeDuration = durationSeconds.isFinite ? max(0, durationSeconds) : 0
        let safeWidth = max(1, pixelWidth)
        let safeHeight = max(1, pixelHeight)
        let safeNominalFPS = (nominalFPS.isFinite && nominalFPS > 0) ? nominalFPS : 30.0
        let safeFrameCount = max(0, actualFrameCount)
        let sanitizedGrid = sanitizedDensityGrid(motionDensityGrid)

        let sortedSamples = samples
            .filter {
                $0.timestamp.isFinite && $0.dtSeconds.isFinite
                    && $0.madScore.isFinite && $0.changedRatio.isFinite
            }
            .sorted { $0.timestamp < $1.timestamp }

        guard !sortedSamples.isEmpty else {
            let analysisEnd = max(safeDuration, events.map(\.timestamp).filter(\.isFinite).max() ?? 0)
            let suggestion = computeFocusedSuggestion(
                samples: [],
                motionDensityGrid: sanitizedGrid,
                isFullWindow: true,
                events: events,
                pixelWidth: safeWidth,
                pixelHeight: safeHeight,
                range: VideoTrimRange(start: 0, end: analysisEnd, totalDuration: analysisEnd)
            )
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
                samples: [],
                motionDensityGrid: sanitizedGrid,
                suggestedCropROI: suggestion?.roi,
                suggestedCropReason: suggestion?.reason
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

        let suggestedCropROI: NormalizedCropROI?
        let suggestedCropReason: String?
        if let strict = recommendedAutoCropROI {
            suggestedCropROI = strict
            suggestedCropReason = "active_bbox"
        } else {
            let maxSampleTs = sortedSamples.last?.timestamp ?? 0
            let maxEventTs = events.map { ev -> TimeInterval in
                guard ev.timestamp.isFinite else { return 0 }
                let dur = (ev.durationSeconds?.isFinite == true) ? max(0, ev.durationSeconds!) : 0
                return ev.kind == .drag ? ev.timestamp + dur : ev.timestamp
            }.max() ?? 0
            let analysisEnd = max(safeDuration, maxSampleTs, maxEventTs)
            let suggestion = computeFocusedSuggestion(
                samples: sortedSamples,
                motionDensityGrid: sanitizedGrid,
                isFullWindow: true,
                events: events,
                pixelWidth: safeWidth,
                pixelHeight: safeHeight,
                range: VideoTrimRange(start: 0, end: analysisEnd, totalDuration: analysisEnd)
            )
            suggestedCropROI = suggestion?.roi
            suggestedCropReason = suggestion?.reason
        }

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
            samples: sortedSamples,
            motionDensityGrid: sanitizedGrid,
            suggestedCropROI: suggestedCropROI,
            suggestedCropReason: suggestedCropReason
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

    /// 聚焦推荐裁剪：先走严格 `recommendedCropROI`，超过 65% 时基于密度核心聚类与点击/拖拽交互聚类兜底
    public static func suggestFocusedCropROI(
        in diagnostics: RecordingMotionDiagnostics,
        range: VideoTrimRange,
        events: [RecordingTelemetryEvent] = []
    ) -> (roi: NormalizedCropROI, reason: String)? {
        if let strict = recommendedCropROI(in: diagnostics, range: range) {
            return (strict, "active_bbox")
        }

        let safeStart = max(0, range.start)
        let safeEnd = max(safeStart, range.end)
        let isFullWindow = safeStart <= 0.05 && safeEnd >= max(0, diagnostics.durationSeconds - 0.05)

        return computeFocusedSuggestion(
            samples: diagnostics.samples,
            motionDensityGrid: sanitizedDensityGrid(diagnostics.motionDensityGrid),
            isFullWindow: isFullWindow,
            events: events,
            pixelWidth: diagnostics.pixelWidth,
            pixelHeight: diagnostics.pixelHeight,
            range: VideoTrimRange(
                start: safeStart,
                end: safeEnd,
                totalDuration: max(diagnostics.durationSeconds, safeEnd)
            )
        )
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
        maxTableRows: Int = 60,
        transcript: RecordingTranscriptFile? = nil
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
        let windowRange = VideoTrimRange(
            start: safeStart,
            end: safeEnd,
            totalDuration: max(diagnostics.durationSeconds, safeEnd)
        )
        let rawWindowEvents = events.filter { ev in
            guard ev.timestamp.isFinite else { return false }
            let dur = (ev.durationSeconds?.isFinite == true) ? max(0, ev.durationSeconds!) : 0
            let evEnd = ev.kind == .drag ? ev.timestamp + dur : ev.timestamp
            return evEnd >= safeStart && ev.timestamp <= safeEnd
        }
        let windowEvents = RecordingTelemetryNormalizer.normalize(rawWindowEvents)

        let isFullWindow = safeStart <= 0.05 && safeEnd >= max(0, diagnostics.durationSeconds - 0.05)
        let windowFocusedSuggestion: (roi: NormalizedCropROI, reason: String)?
        if let computed = suggestFocusedCropROI(in: diagnostics, range: windowRange, events: windowEvents) {
            windowFocusedSuggestion = computed
        } else if isFullWindow, let saved = diagnostics.suggestedCropROI, let savedReason = diagnostics.suggestedCropReason {
            windowFocusedSuggestion = (saved, savedReason)
        } else {
            windowFocusedSuggestion = nil
        }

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

        if diagnostics.recommendedAutoCropROI == nil,
           let suggestion = windowFocusedSuggestion,
           suggestion.reason != "active_bbox" {
            let areaPct = Int((suggestion.roi.area * 100.0).rounded())
            lines.append(String(
                format: "推荐聚焦裁剪 (suggested_crop_roi): x=%.2f y=%.2f w=%.2f h=%.2f (面积 %d%% · 来源: %@ · 可直接传 auto_crop=true 或 crop_roi)",
                suggestion.roi.x, suggestion.roi.y, suggestion.roi.width, suggestion.roi.height,
                areaPct, suggestion.reason
            ))
        }

        // 活跃区间列表（放宽至 12 段）
        let windowSegments = diagnostics.activeSegments.filter {
            $0.end >= safeStart && $0.start <= safeEnd
        }
        if windowSegments.isEmpty {
            lines.append("活跃区间: 窗口内无显著运动段")
        } else {
            let headSegs = windowSegments.prefix(12).map { seg in
                String(
                    format: "#%d[%.2f-%.2fs Δ%.1f%%]",
                    seg.index, seg.start, seg.end, seg.peakDeltaScore * 100.0
                )
            }.joined(separator: ", ")
            let extra = windowSegments.count > 12 ? " (+\(windowSegments.count - 12)段)" : ""
            lines.append("活跃区间(\(windowSegments.count)): \(headSegs)\(extra)")
        }

        // ⚠️ 中途冻结告警（放宽至 10 处）
        let windowHitches = diagnostics.hitches.filter {
            $0.end >= safeStart && $0.start <= safeEnd
        }
        if windowHitches.isEmpty {
            lines.append("⚠️ 卡顿告警: 0 处（无中途冻结）")
        } else {
            lines.append("⚠️ 卡顿告警: 检出 \(windowHitches.count) 处中途冻结")
            for hitch in windowHitches.prefix(10) {
                lines.append(String(
                    format: "  - ⚠️ 段#%d %.2fs..%.2fs | stall=%dms | %@ (%d帧)",
                    hitch.segmentIndex, hitch.start, hitch.end,
                    hitch.stallMs, hitch.kind.rawValue, hitch.frameCount
                ))
            }
            if windowHitches.count > 10 {
                lines.append("  - 其余 \(windowHitches.count - 10) 处卡顿已省略，可缩小 start_sec/end_sec 排查")
            }
        }

        // 交互点击/双击/拖拽/快捷键事件时间轴（放宽至 36 条，每行 3 条用 | 分隔）
        if windowEvents.isEmpty {
            lines.append("交互事件: 无点击/快捷键记录")
        } else {
            let maxDisplayedEvents = 36
            let displayed = windowEvents.prefix(maxDisplayedEvents).map { ev -> String in
                let t = String(format: "%.2fs", ev.timestamp)
                switch ev.kind {
                case .leftClick:
                    if let pt = ev.startNormalizedPoint {
                        return String(format: "%@ click(%.2f,%.2f)", t, pt.x, pt.y)
                    }
                    return "\(t) click"
                case .rightClick:
                    if let pt = ev.startNormalizedPoint {
                        return String(format: "%@ right_click(%.2f,%.2f)", t, pt.x, pt.y)
                    }
                    return "\(t) right_click"
                case .doubleClick:
                    if let pt = ev.startNormalizedPoint {
                        return String(format: "%@ double_click(%.2f,%.2f)", t, pt.x, pt.y)
                    }
                    return "\(t) double_click"
                case .drag:
                    let durMs: Int?
                    if let dur = ev.durationSeconds, dur.isFinite, dur >= 0 {
                        durMs = Int((dur * 1000.0).rounded())
                    } else {
                        durMs = nil
                    }
                    if let startPt = ev.startNormalizedPoint, let endPt = ev.endNormalizedPoint {
                        if let durMs {
                            return String(
                                format: "%@ drag(%.2f,%.2f->%.2f,%.2f, %dms)",
                                t, startPt.x, startPt.y, endPt.x, endPt.y, durMs
                            )
                        }
                        return String(format: "%@ drag(%.2f,%.2f->%.2f,%.2f)", t, startPt.x, startPt.y, endPt.x, endPt.y)
                    } else if let startPt = ev.startNormalizedPoint {
                        if let durMs {
                            return String(format: "%@ drag(%.2f,%.2f, %dms)", t, startPt.x, startPt.y, durMs)
                        }
                        return String(format: "%@ drag(%.2f,%.2f)", t, startPt.x, startPt.y)
                    }
                    if let durMs {
                        return "\(t) drag(\(durMs)ms)"
                    }
                    return "\(t) drag"
                case .shortcut:
                    let key = ev.keyLabel?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    return key.isEmpty ? "\(t) 快捷键" : "\(t) \(key)"
                }
            }
            let extraEv = windowEvents.count > maxDisplayedEvents ? " (+\(windowEvents.count - maxDisplayedEvents)条)" : ""
            if displayed.count <= 3 {
                lines.append("交互事件(\(windowEvents.count)): \(displayed.joined(separator: " | "))\(extraEv)")
            } else {
                lines.append("交互事件(\(windowEvents.count)):\(extraEv)")
                var cursor = 0
                while cursor < displayed.count {
                    let endIdx = min(displayed.count, cursor + 3)
                    lines.append("  " + displayed[cursor..<endIdx].joined(separator: " | "))
                    cursor = endIdx
                }
            }
        }

        if let speechSection = RecordingTranscriptFormatter.renderMCPSection(
            transcript: transcript,
            range: windowRange
        ) {
            lines.append(speechSection)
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
        let drillRange = VideoTrimRange(
            start: drillStart,
            end: drillEnd,
            totalDuration: max(diagnostics.durationSeconds, drillEnd)
        )
        let drillSuggestion = suggestFocusedCropROI(in: diagnostics, range: drillRange, events: events)
            ?? windowFocusedSuggestion
        let cropArg = drillSuggestion != nil ? ", auto_crop=true" : ""
        let roiHint: String
        if let drillSuggestion, drillSuggestion.reason != "active_bbox" {
            roiHint = String(
                format: "  // 或 crop_roi={\"x\":%.2f,\"y\":%.2f,\"w\":%.2f,\"h\":%.2f}",
                drillSuggestion.roi.x, drillSuggestion.roi.y, drillSuggestion.roi.width, drillSuggestion.roi.height
            )
        } else {
            roiHint = ""
        }
        lines.append(String(
            format: "下一步建议: get_recording_storyboard(id=\"%@\", start_sec=%.2f, end_sec=%.2f, sampling_mode=\"dense\", max_frames=12%@)%@",
            idArg, drillStart, drillEnd, cropArg, roiHint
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

    private static func sanitizedDensityGrid(_ raw: [Double]?) -> [Double]? {
        guard let raw, raw.count == densityGridCellCount else { return nil }
        return raw.map { ($0.isFinite && $0 > 0) ? $0 : 0.0 }
    }

    private static func computeFocusedSuggestion(
        samples: [VideoMotionFrameSample],
        motionDensityGrid: [Double]?,
        isFullWindow: Bool,
        events: [RecordingTelemetryEvent],
        pixelWidth: Int,
        pixelHeight: Int,
        range: VideoTrimRange
    ) -> (roi: NormalizedCropROI, reason: String)? {
        let densityROI = computeDensityClusterROI(
            samples: samples,
            motionDensityGrid: motionDensityGrid,
            isFullWindow: isFullWindow,
            pixelWidth: pixelWidth,
            pixelHeight: pixelHeight,
            range: range
        )
        let interactionROI = computeInteractionClusterROI(
            events: events,
            pixelWidth: pixelWidth,
            pixelHeight: pixelHeight,
            range: range
        )

        switch (densityROI, interactionROI) {
        case (.some(let dROI), .some(let iROI)):
            if let merged = NormalizedCropROI.union(dROI, iROI),
               let validMerged = validatedAutoCropROI(merged, pixelWidth: pixelWidth, pixelHeight: pixelHeight) {
                return (validMerged, "motion_density_cluster")
            }
            return (dROI, "motion_density_cluster")
        case (.some(let dROI), .none):
            return (dROI, "motion_density_cluster")
        case (.none, .some(let iROI)):
            return (iROI, "interaction_cluster")
        case (.none, .none):
            return nil
        }
    }

    private static func computeDensityClusterROI(
        samples: [VideoMotionFrameSample],
        motionDensityGrid: [Double]?,
        isFullWindow: Bool,
        pixelWidth: Int,
        pixelHeight: Int,
        range: VideoTrimRange
    ) -> NormalizedCropROI? {
        let g = densityGridSize
        var grid: [Double]
        if isFullWindow, let precomputed = motionDensityGrid, precomputed.count == densityGridCellCount {
            grid = precomputed
        } else {
            grid = Array(repeating: 0.0, count: densityGridCellCount)
            let start = max(0, range.start)
            let end = max(start, range.end)
            for sample in samples {
                guard sample.timestamp >= start, sample.timestamp <= end,
                      sample.isMotionActive,
                      let box = sample.changedBBox else {
                    continue
                }
                let weight = max(sample.changedRatio, sample.madScore)
                guard weight.isFinite, weight > 0 else { continue }

                let colStart = max(0, min(g - 1, Int(floor(box.x * Double(g)))))
                let colEnd = max(colStart, min(g - 1, Int(floor((box.x + box.width - 1e-9) * Double(g)))))
                let rowStart = max(0, min(g - 1, Int(floor(box.y * Double(g)))))
                let rowEnd = max(rowStart, min(g - 1, Int(floor((box.y + box.height - 1e-9) * Double(g)))))
                let cellCount = Double((colEnd - colStart + 1) * (rowEnd - rowStart + 1))
                let share = weight / max(1.0, cellCount)
                for row in rowStart...rowEnd {
                    let rowOffset = row * g
                    for col in colStart...colEnd {
                        grid[rowOffset + col] += share
                    }
                }
            }
        }

        var maxDensity = 0.0
        var peakIndex = 0
        var totalEnergy = 0.0
        for idx in grid.indices {
            let val = grid[idx]
            if val > 0 {
                totalEnergy += val
                if val > maxDensity {
                    maxDensity = val
                    peakIndex = idx
                }
            }
        }
        guard maxDensity > 0, totalEnergy > 0 else { return nil }

        let rankedCells = grid.indices
            .filter { grid[$0] > 0 }
            .sorted { lhs, rhs in
                if grid[lhs] != grid[rhs] {
                    return grid[lhs] > grid[rhs]
                }
                return lhs < rhs
            }

        func bboxForCells(_ cells: [Int]) -> NormalizedCropROI? {
            guard !cells.isEmpty else { return nil }
            var minCol = g
            var maxCol = -1
            var minRow = g
            var maxRow = -1
            for idx in cells {
                let row = idx / g
                let col = idx % g
                if col < minCol { minCol = col }
                if col > maxCol { maxCol = col }
                if row < minRow { minRow = row }
                if row > maxRow { maxRow = row }
            }
            guard maxCol >= minCol, maxRow >= minRow else { return nil }
            let inv = 1.0 / Double(g)
            return NormalizedCropROI(
                x: Double(minCol) * inv,
                y: Double(minRow) * inv,
                width: Double(maxCol - minCol + 1) * inv,
                height: Double(maxRow - minRow + 1) * inv
            )
        }

        func topEnergyCells(fraction: Double) -> [Int] {
            let target = totalEnergy * fraction
            var acc = 0.0
            var chosen: [Int] = []
            var cutoffDensity: Double?
            for idx in rankedCells {
                let d = grid[idx]
                if let cutoff = cutoffDensity {
                    if d >= cutoff - 1e-12 {
                        chosen.append(idx)
                        continue
                    }
                    break
                }
                chosen.append(idx)
                acc += d
                if acc >= target {
                    cutoffDensity = d
                }
            }
            return chosen
        }

        // 集中度守卫 1：若 >= maxDensity * 0.50 的高密度格本身已覆盖 > 65% 画面，视为全屏均匀变化
        let highDensityCells = rankedCells.filter { grid[$0] >= maxDensity * 0.50 }
        if let highBBox = bboxForCells(highDensityCells), highBBox.area > maxAutoCropArea {
            return nil
        }

        // 集中度守卫 2：若覆盖 60% 能量的无填充外接框面积仍 > 0.65，视为真正全屏均匀变化
        if let core60 = bboxForCells(topEnergyCells(fraction: 0.60)), core60.area > maxAutoCropArea {
            return nil
        }

        // 优先尝试覆盖 70% 总能量的外接框（绝对 pad 0.08）
        if let raw70 = bboxForCells(topEnergyCells(fraction: 0.70)),
           let valid70 = validatedAutoCropROI(
               expandClamped(raw70, by: 0.08),
               pixelWidth: pixelWidth,
               pixelHeight: pixelHeight
           ) {
            return valid70
        }

        // 收紧到围绕峰值格的 4-邻域连通核心（>= maxDensity * 0.35）
        let threshold = maxDensity * 0.35
        var visited = Set<Int>([peakIndex])
        var queue: [Int] = [peakIndex]
        var cursor = 0
        while cursor < queue.count {
            let cur = queue[cursor]
            cursor += 1
            let row = cur / g
            let col = cur % g
            let neighbors = [
                row > 0 ? cur - g : -1,
                row + 1 < g ? cur + g : -1,
                col > 0 ? cur - 1 : -1,
                col + 1 < g ? cur + 1 : -1,
            ]
            for nb in neighbors where nb >= 0 && grid[nb] >= threshold && !visited.contains(nb) {
                visited.insert(nb)
                queue.append(nb)
            }
        }
        if let rawCore = bboxForCells(queue),
           let validCore = validatedAutoCropROI(
               expandClamped(rawCore, by: 0.08),
               pixelWidth: pixelWidth,
               pixelHeight: pixelHeight
           ) {
            return validCore
        }

        // 再尝试覆盖 55% 总能量的外接框（绝对 pad 0.08）
        if let raw55 = bboxForCells(topEnergyCells(fraction: 0.55)),
           let valid55 = validatedAutoCropROI(
               expandClamped(raw55, by: 0.08),
               pixelWidth: pixelWidth,
               pixelHeight: pixelHeight
           ) {
            return valid55
        }

        return nil
    }

    private static func computeInteractionClusterROI(
        events: [RecordingTelemetryEvent],
        pixelWidth: Int,
        pixelHeight: Int,
        range: VideoTrimRange
    ) -> NormalizedCropROI? {
        let start = max(0, range.start)
        let end = max(start, range.end)
        let rawWindow = events.filter { ev in
            guard ev.timestamp.isFinite else { return false }
            let dur = (ev.durationSeconds?.isFinite == true) ? max(0, ev.durationSeconds!) : 0
            let evEnd = ev.kind == .drag ? ev.timestamp + dur : ev.timestamp
            return evEnd >= start && ev.timestamp <= end
        }
        let normalized = RecordingTelemetryNormalizer.normalize(rawWindow)

        var points: [CGPoint] = []
        var hasDragWithPoint = false
        for ev in normalized {
            switch ev.kind {
            case .leftClick, .rightClick, .doubleClick:
                if let pt = ev.startNormalizedPoint {
                    points.append(pt)
                }
            case .drag:
                let startPt = ev.startNormalizedPoint
                let endPt = ev.endNormalizedPoint
                if let startPt {
                    points.append(startPt)
                    hasDragWithPoint = true
                }
                if let endPt {
                    points.append(endPt)
                    hasDragWithPoint = true
                }
            case .shortcut:
                break
            }
        }

        guard points.count >= 2 || hasDragWithPoint else { return nil }

        let sortedXs = points.map { Double($0.x) }.sorted()
        let sortedYs = points.map { Double($0.y) }.sorted()
        let medX = median(ofSorted: sortedXs)
        let medY = median(ofSorted: sortedYs)

        let byDistance = points.sorted { lhs, rhs in
            let dl = hypot(Double(lhs.x) - medX, Double(lhs.y) - medY)
            let dr = hypot(Double(rhs.x) - medX, Double(rhs.y) - medY)
            return dl < dr
        }
        let coreCount = min(points.count, max(2, Int(ceil(Double(points.count) * 0.75))))
        let corePoints = byDistance.prefix(coreCount)

        guard let minX = corePoints.map({ Double($0.x) }).min(),
              let maxX = corePoints.map({ Double($0.x) }).max(),
              let minY = corePoints.map({ Double($0.y) }).min(),
              let maxY = corePoints.map({ Double($0.y) }).max() else {
            return nil
        }

        let pad = 0.10
        let minEdge = 0.24

        var x0 = max(0.0, minX - pad)
        var x1 = min(1.0, maxX + pad)
        var y0 = max(0.0, minY - pad)
        var y1 = min(1.0, maxY + pad)

        if x1 - x0 < minEdge {
            let center = (x0 + x1) * 0.5
            x0 = max(0.0, min(1.0 - minEdge, center - minEdge * 0.5))
            x1 = min(1.0, x0 + minEdge)
        }
        if y1 - y0 < minEdge {
            let center = (y0 + y1) * 0.5
            y0 = max(0.0, min(1.0 - minEdge, center - minEdge * 0.5))
            y1 = min(1.0, y0 + minEdge)
        }

        guard let roi = NormalizedCropROI(x: x0, y: y0, width: x1 - x0, height: y1 - y0) else {
            return nil
        }
        return validatedAutoCropROI(roi, pixelWidth: pixelWidth, pixelHeight: pixelHeight)
    }

    private static func expandClamped(_ roi: NormalizedCropROI, by pad: Double) -> NormalizedCropROI {
        let minX = max(0.0, roi.x - pad)
        let minY = max(0.0, roi.y - pad)
        let maxX = min(1.0, roi.x + roi.width + pad)
        let maxY = min(1.0, roi.y + roi.height + pad)
        return NormalizedCropROI(x: minX, y: minY, width: maxX - minX, height: maxY - minY) ?? roi
    }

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
