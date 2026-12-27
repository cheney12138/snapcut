import CoreGraphics
import Foundation

/// 录制期间捕获的交互遥测事件（仅包含坐标与快捷键标签，绝不含普通打字明文）
public struct RecordingTelemetryEvent: Equatable, Codable, Sendable {
    public enum Kind: String, Codable, Sendable {
        case leftClick
        case rightClick
        case doubleClick
        case drag
        case shortcut
    }

    /// 相对录制开始的纯有效时间（秒，已扣除暂停时长）
    public let timestamp: TimeInterval
    public let kind: Kind
    /// 归一化选区坐标（0...1，原点左上 Y-down；shortcut 为 nil）
    public let normalizedX: Double?
    public let normalizedY: Double?
    /// 仅 shortcut 使用（如 "⌘S"、"↩"），绝不含普通打字明文
    public let keyLabel: String?
    /// 拖拽终点归一化坐标（0...1，仅 drag 使用）
    public let endNormalizedX: Double?
    public let endNormalizedY: Double?
    /// 交互持续时长（秒，仅 drag 使用）
    public let durationSeconds: TimeInterval?

    public init(
        timestamp: TimeInterval,
        kind: Kind,
        normalizedX: Double? = nil,
        normalizedY: Double? = nil,
        keyLabel: String? = nil,
        endNormalizedX: Double? = nil,
        endNormalizedY: Double? = nil,
        durationSeconds: TimeInterval? = nil
    ) {
        self.timestamp = timestamp
        self.kind = kind
        self.normalizedX = normalizedX
        self.normalizedY = normalizedY
        self.keyLabel = keyLabel
        self.endNormalizedX = endNormalizedX
        self.endNormalizedY = endNormalizedY
        self.durationSeconds = durationSeconds
    }

    private enum CodingKeys: String, CodingKey {
        case timestamp
        case kind
        case normalizedX
        case normalizedY
        case keyLabel
        case endNormalizedX
        case endNormalizedY
        case durationSeconds
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.timestamp = try container.decode(TimeInterval.self, forKey: .timestamp)
        self.kind = try container.decode(Kind.self, forKey: .kind)
        self.normalizedX = try container.decodeIfPresent(Double.self, forKey: .normalizedX)
        self.normalizedY = try container.decodeIfPresent(Double.self, forKey: .normalizedY)
        self.keyLabel = try container.decodeIfPresent(String.self, forKey: .keyLabel)
        self.endNormalizedX = try container.decodeIfPresent(Double.self, forKey: .endNormalizedX)
        self.endNormalizedY = try container.decodeIfPresent(Double.self, forKey: .endNormalizedY)
        self.durationSeconds = try container.decodeIfPresent(TimeInterval.self, forKey: .durationSeconds)
    }

    /// 是否为指针交互事件（左键 / 右键 / 双击 / 拖拽）
    public var isPointerInteraction: Bool {
        switch kind {
        case .leftClick, .rightClick, .doubleClick, .drag:
            return true
        case .shortcut:
            return false
        }
    }

    /// 校验有限值后钳位到 `[0, 1]` 的起始归一化坐标
    public var startNormalizedPoint: CGPoint? {
        guard let nx = normalizedX, let ny = normalizedY, nx.isFinite, ny.isFinite else {
            return nil
        }
        return CGPoint(x: min(max(0.0, nx), 1.0), y: min(max(0.0, ny), 1.0))
    }

    /// 校验有限值后钳位到 `[0, 1]` 的结束归一化坐标（仅拖拽）
    public var endNormalizedPoint: CGPoint? {
        guard let nx = endNormalizedX, let ny = endNormalizedY, nx.isFinite, ny.isFinite else {
            return nil
        }
        return CGPoint(x: min(max(0.0, nx), 1.0), y: min(max(0.0, ny), 1.0))
    }
}

/// 录制遥测事件语义归一化纯算法（兼容老 Sidecar 将相邻两次左键自动识别为双击）
public enum RecordingTelemetryNormalizer {
    private static let doubleClickMaxInterval: TimeInterval = 0.38
    private static let doubleClickMaxDistance: Double = 0.025

    public static func normalize(_ events: [RecordingTelemetryEvent]) -> [RecordingTelemetryEvent] {
        guard events.count > 1 else { return events }

        let indexed = events.enumerated().sorted { lhs, rhs in
            if lhs.element.timestamp != rhs.element.timestamp {
                return lhs.element.timestamp < rhs.element.timestamp
            }
            return lhs.offset < rhs.offset
        }
        let sorted = indexed.map(\.element)

        var result: [RecordingTelemetryEvent] = []
        result.reserveCapacity(sorted.count)

        var idx = 0
        while idx < sorted.count {
            let current = sorted[idx]
            if current.kind == .leftClick,
               idx + 1 < sorted.count,
               sorted[idx + 1].kind == .leftClick {
                let next = sorted[idx + 1]
                let dt = next.timestamp - current.timestamp
                if dt.isFinite, dt > 0, dt <= doubleClickMaxInterval,
                   let p1 = current.startNormalizedPoint,
                   let p2 = next.startNormalizedPoint,
                   hypot(Double(p2.x - p1.x), Double(p2.y - p1.y)) <= doubleClickMaxDistance {
                    result.append(RecordingTelemetryEvent(
                        timestamp: next.timestamp,
                        kind: .doubleClick,
                        normalizedX: next.normalizedX ?? current.normalizedX,
                        normalizedY: next.normalizedY ?? current.normalizedY,
                        keyLabel: nil,
                        endNormalizedX: nil,
                        endNormalizedY: nil,
                        durationSeconds: nil
                    ))
                    idx += 2
                    continue
                }
            }

            result.append(current)
            idx += 1
        }

        return result
    }
}

/// 录制遥测 Sidecar 文件模型（与录制媒体同目录伴随存储）
public struct RecordingTelemetryFile: Equatable, Codable, Sendable {
    public var schemaVersion: Int
    public var duration: TimeInterval
    public var events: [RecordingTelemetryEvent]

    public init(schemaVersion: Int = 1, duration: TimeInterval, events: [RecordingTelemetryEvent]) {
        self.schemaVersion = schemaVersion
        self.duration = duration
        self.events = events
    }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion
        case duration
        case events
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.schemaVersion = try container.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? 1
        self.duration = try container.decodeIfPresent(TimeInterval.self, forKey: .duration) ?? 0
        self.events = try container.decodeIfPresent([RecordingTelemetryEvent].self, forKey: .events) ?? []
    }
}

/// 视频差分扫描单帧采样点
public struct VideoFrameDeltaSample: Equatable, Sendable {
    public let timestamp: TimeInterval
    /// 相邻采样帧的平均像素变化率（0.0...1.0）
    public let deltaScore: Double

    public init(timestamp: TimeInterval, deltaScore: Double) {
        self.timestamp = timestamp
        self.deltaScore = deltaScore
    }
}

/// 分镜抽帧采样策略
public enum StoryboardSamplingMode: String, Codable, Sendable, CaseIterable {
    case event
    case dense
}

/// 分镜抽帧规划结果项
public struct StoryboardFramePlan: Equatable, Sendable {
    public enum Reason: String, Codable, Sendable {
        case start, end, beforeClick, afterClick, doubleClick, dragStart, dragEnd, shortcut, speech, visualPeak, uniformFallback, hitchStart, hitchEnd
    }

    public let index: Int              // 1-based
    public let timestamp: TimeInterval // 相对原视频 0s 的绝对时间（位于 trimRange 内）
    public let reason: Reason
    public let label: String           // 如 "#2 · 0.82s · 点击响应" / "#3 · 0.91s · 变化 Δ38%"
    public let clickNormalizedPoint: CGPoint?
    public let deltaPercent: Int?
    public let dragStartNormalizedPoint: CGPoint?
    public let dragEndNormalizedPoint: CGPoint?
    public let isDoubleClickMarker: Bool

    public init(
        index: Int,
        timestamp: TimeInterval,
        reason: Reason,
        label: String,
        clickNormalizedPoint: CGPoint? = nil,
        deltaPercent: Int? = nil,
        dragStartNormalizedPoint: CGPoint? = nil,
        dragEndNormalizedPoint: CGPoint? = nil,
        isDoubleClickMarker: Bool = false
    ) {
        self.index = index
        self.timestamp = timestamp
        self.reason = reason
        self.label = label
        self.clickNormalizedPoint = clickNormalizedPoint
        self.deltaPercent = deltaPercent
        self.dragStartNormalizedPoint = dragStartNormalizedPoint
        self.dragEndNormalizedPoint = dragEndNormalizedPoint
        self.isDoubleClickMarker = isDoubleClickMarker
    }
}

/// 分镜自适应拼图网格几何参数
public struct StoryboardGridLayout: Equatable, Sendable {
    public let columns: Int
    public let rows: Int
    public let cellImageWidth: Int
    public let cellImageHeight: Int
    public let headerHeight: Int
    public let gap: Int
    public let totalWidth: Int
    public let totalHeight: Int

    public init(
        columns: Int,
        rows: Int,
        cellImageWidth: Int,
        cellImageHeight: Int,
        headerHeight: Int,
        gap: Int,
        totalWidth: Int,
        totalHeight: Int
    ) {
        self.columns = columns
        self.rows = rows
        self.cellImageWidth = cellImageWidth
        self.cellImageHeight = cellImageHeight
        self.headerHeight = headerHeight
        self.gap = gap
        self.totalWidth = totalWidth
        self.totalHeight = totalHeight
    }
}

/// 分镜生成产物（由 VideoStoryboardGenerator 产出）
public struct StoryboardOutput: Sendable {
    public let image: CGImage
    public let frames: [StoryboardFramePlan]
    public let hadVisualMotion: Bool
    public let layout: StoryboardGridLayout
    public let timelineSummary: String
    public let deltaSamples: [VideoFrameDeltaSample]
    public let diagnostics: RecordingMotionDiagnostics?
    public let appliedCropROI: NormalizedCropROI?

    public init(
        image: CGImage,
        frames: [StoryboardFramePlan],
        hadVisualMotion: Bool,
        layout: StoryboardGridLayout,
        timelineSummary: String,
        deltaSamples: [VideoFrameDeltaSample],
        diagnostics: RecordingMotionDiagnostics? = nil,
        appliedCropROI: NormalizedCropROI? = nil
    ) {
        self.image = image
        self.frames = frames
        self.hadVisualMotion = hadVisualMotion
        self.layout = layout
        self.timelineSummary = timelineSummary
        self.deltaSamples = deltaSamples
        self.diagnostics = diagnostics
        self.appliedCropROI = appliedCropROI
    }
}

/// 分镜抽帧规划、自适应网格与纯文本事件日志纯算法
public enum StoryboardPlanner {
    private static let motionThreshold: Double = 0.015

    private struct Candidate {
        let timestamp: TimeInterval
        let reason: StoryboardFramePlan.Reason
        let weight: Double
        let clickPoint: CGPoint?
        let keyLabel: String?
        let deltaPercent: Int?
        let hitchPairID: Int?
        let dragPairID: Int?
        let dragStartPoint: CGPoint?
        let dragEndPoint: CGPoint?
        let isDoubleClickMarker: Bool
    }

    /// 混合抽帧算法：支持 `.event`（首尾 + 卡顿起止 + 点击/双击/拖拽/快捷键 + 视觉峰值 + NMS）与 `.dense`（最高 16 帧均匀密采）
    public static func planFrames(
        range: VideoTrimRange,
        maxFrames: Int,
        events: [RecordingTelemetryEvent],
        deltaSamples: [VideoFrameDeltaSample],
        samplingMode: StoryboardSamplingMode = .event,
        hitches: [MotionHitchEvent] = [],
        transcriptSegments: [RecordingTranscriptSegment] = []
    ) -> (frames: [StoryboardFramePlan], hadVisualMotion: Bool) {
        let clampedMax = min(16, max(2, maxFrames))
        let start = max(0, range.start)
        let end = max(start, range.end)
        let duration = end - start

        let rawFilteredEvents = events.filter { event in
            guard event.timestamp.isFinite else { return false }
            let dur = (event.durationSeconds?.isFinite == true) ? max(0, event.durationSeconds!) : 0
            let eventEnd = event.kind == .drag ? event.timestamp + dur : event.timestamp
            return eventEnd >= start && event.timestamp <= end
        }
        let filteredEvents = RecordingTelemetryNormalizer.normalize(rawFilteredEvents)
        let filteredSamples = deltaSamples
            .filter { $0.timestamp.isFinite && $0.deltaScore.isFinite && $0.timestamp >= start && $0.timestamp <= end }
            .sorted { $0.timestamp < $1.timestamp }
        let filteredHitches = hitches.filter {
            $0.start.isFinite && $0.end.isFinite && $0.end >= start && $0.start <= end
        }
        let filteredTranscript: [RecordingTranscriptSegment]
        if samplingMode == .event, !transcriptSegments.isEmpty {
            let maxDur = max(range.totalDuration, end)
            filteredTranscript = RecordingTranscriptFormatter.slice(
                RecordingTranscriptFormatter.sanitize(transcriptSegments, maxDuration: maxDur > 0 ? maxDur : nil),
                in: VideoTrimRange(start: start, end: end, totalDuration: maxDur)
            )
        } else {
            filteredTranscript = []
        }

        if duration < 0.05 {
            let label = formatLabel(
                index: 1,
                timestamp: start,
                rangeStart: start,
                reason: .start,
                keyLabel: nil,
                deltaPercent: nil
            )
            let single = StoryboardFramePlan(
                index: 1,
                timestamp: start,
                reason: .start,
                label: label
            )
            return (frames: [single], hadVisualMotion: !filteredEvents.isEmpty || !filteredHitches.isEmpty)
        }

        let hadVisualMotion = !filteredEvents.isEmpty
            || !filteredHitches.isEmpty
            || filteredSamples.contains { $0.deltaScore >= motionThreshold }
        let endTimestamp = max(start, end - min(0.02, duration * 0.05))

        func clampToRange(_ timestamp: TimeInterval) -> TimeInterval {
            min(max(start, timestamp), end)
        }

        if samplingMode == .dense {
            let step = (endTimestamp - start) / Double(max(1, clampedMax - 1))
            let matchWindow = max(0.08, step * 0.5)
            let plans: [StoryboardFramePlan] = (0..<clampedMax).map { idx in
                let timestamp: TimeInterval
                if idx == 0 {
                    timestamp = start
                } else if idx == clampedMax - 1 {
                    timestamp = endTimestamp
                } else {
                    timestamp = start + step * Double(idx)
                }

                let reason: StoryboardFramePlan.Reason
                if idx == 0 {
                    reason = .start
                } else if idx == clampedMax - 1 {
                    reason = .end
                } else {
                    reason = .uniformFallback
                }

                let nearestSample = filteredSamples.min {
                    abs($0.timestamp - timestamp) < abs($1.timestamp - timestamp)
                }
                let deltaPercent: Int?
                if let nearestSample, abs(nearestSample.timestamp - timestamp) <= matchWindow {
                    let clampedScore = max(0.0, min(1.0, nearestSample.deltaScore))
                    deltaPercent = Int((clampedScore * 100.0).rounded())
                } else {
                    deltaPercent = nil
                }

                let matchingDrag = filteredEvents
                    .filter { $0.kind == .drag }
                    .compactMap { event -> (event: RecordingTelemetryEvent, distance: TimeInterval)? in
                        let dur = (event.durationSeconds?.isFinite == true) ? max(0, event.durationSeconds!) : 0
                        let dragStart = event.timestamp
                        let dragEnd = event.timestamp + dur
                        guard timestamp >= dragStart - matchWindow && timestamp <= dragEnd + matchWindow else {
                            return nil
                        }
                        let dist: TimeInterval
                        if timestamp < dragStart {
                            dist = dragStart - timestamp
                        } else if timestamp > dragEnd {
                            dist = timestamp - dragEnd
                        } else {
                            dist = 0
                        }
                        return (event, dist)
                    }
                    .min { $0.distance < $1.distance }?.event

                let clickPoint: CGPoint?
                let dragStartPoint: CGPoint?
                let dragEndPoint: CGPoint?
                let isDoubleClickMarker: Bool

                if let drag = matchingDrag {
                    clickPoint = nil
                    dragStartPoint = drag.startNormalizedPoint
                    dragEndPoint = drag.endNormalizedPoint
                    isDoubleClickMarker = false
                } else {
                    let nearestPointer = filteredEvents
                        .filter { $0.kind == .leftClick || $0.kind == .rightClick || $0.kind == .doubleClick }
                        .min { abs($0.timestamp - timestamp) < abs($1.timestamp - timestamp) }
                        .flatMap { event -> RecordingTelemetryEvent? in
                            abs(event.timestamp - timestamp) <= matchWindow ? event : nil
                        }
                    clickPoint = nearestPointer?.startNormalizedPoint
                    dragStartPoint = nil
                    dragEndPoint = nil
                    isDoubleClickMarker = nearestPointer?.kind == .doubleClick
                }

                let oneBasedIndex = idx + 1
                let label = formatLabel(
                    index: oneBasedIndex,
                    timestamp: timestamp,
                    rangeStart: start,
                    reason: reason,
                    keyLabel: nil,
                    deltaPercent: deltaPercent
                )
                return StoryboardFramePlan(
                    index: oneBasedIndex,
                    timestamp: timestamp,
                    reason: reason,
                    label: label,
                    clickNormalizedPoint: clickPoint,
                    deltaPercent: deltaPercent,
                    dragStartNormalizedPoint: dragStartPoint,
                    dragEndNormalizedPoint: dragEndPoint,
                    isDoubleClickMarker: isDoubleClickMarker
                )
            }
            return (frames: plans, hadVisualMotion: hadVisualMotion)
        }

        var candidates: [Candidate] = []
        candidates.reserveCapacity(filteredHitches.count * 2 + filteredEvents.count * 3 + filteredTranscript.count + filteredSamples.count)

        for (pairID, hitch) in filteredHitches.enumerated() {
            candidates.append(Candidate(
                timestamp: clampToRange(hitch.start),
                reason: .hitchStart,
                weight: 0.96,
                clickPoint: nil,
                keyLabel: nil,
                deltaPercent: nil,
                hitchPairID: pairID,
                dragPairID: nil,
                dragStartPoint: nil,
                dragEndPoint: nil,
                isDoubleClickMarker: false
            ))
            candidates.append(Candidate(
                timestamp: clampToRange(hitch.end),
                reason: .hitchEnd,
                weight: 0.96,
                clickPoint: nil,
                keyLabel: nil,
                deltaPercent: nil,
                hitchPairID: pairID,
                dragPairID: nil,
                dragStartPoint: nil,
                dragEndPoint: nil,
                isDoubleClickMarker: false
            ))
        }

        var nextDragPairID = 0
        for event in filteredEvents {
            switch event.kind {
            case .leftClick, .rightClick:
                let clickPoint = event.startNormalizedPoint
                candidates.append(Candidate(
                    timestamp: clampToRange(event.timestamp - 0.08),
                    reason: .beforeClick,
                    weight: 0.85,
                    clickPoint: clickPoint,
                    keyLabel: nil,
                    deltaPercent: nil,
                    hitchPairID: nil,
                    dragPairID: nil,
                    dragStartPoint: nil,
                    dragEndPoint: nil,
                    isDoubleClickMarker: false
                ))
                candidates.append(Candidate(
                    timestamp: clampToRange(event.timestamp + 0.12),
                    reason: .afterClick,
                    weight: 0.95,
                    clickPoint: clickPoint,
                    keyLabel: nil,
                    deltaPercent: nil,
                    hitchPairID: nil,
                    dragPairID: nil,
                    dragStartPoint: nil,
                    dragEndPoint: nil,
                    isDoubleClickMarker: false
                ))
                candidates.append(Candidate(
                    timestamp: clampToRange(event.timestamp + 0.35),
                    reason: .afterClick,
                    weight: 0.72,
                    clickPoint: nil,
                    keyLabel: nil,
                    deltaPercent: nil,
                    hitchPairID: nil,
                    dragPairID: nil,
                    dragStartPoint: nil,
                    dragEndPoint: nil,
                    isDoubleClickMarker: false
                ))
            case .doubleClick:
                let clickPoint = event.startNormalizedPoint
                candidates.append(Candidate(
                    timestamp: clampToRange(event.timestamp - 0.08),
                    reason: .beforeClick,
                    weight: 0.86,
                    clickPoint: clickPoint,
                    keyLabel: nil,
                    deltaPercent: nil,
                    hitchPairID: nil,
                    dragPairID: nil,
                    dragStartPoint: nil,
                    dragEndPoint: nil,
                    isDoubleClickMarker: true
                ))
                candidates.append(Candidate(
                    timestamp: clampToRange(event.timestamp + 0.12),
                    reason: .doubleClick,
                    weight: 0.97,
                    clickPoint: clickPoint,
                    keyLabel: nil,
                    deltaPercent: nil,
                    hitchPairID: nil,
                    dragPairID: nil,
                    dragStartPoint: nil,
                    dragEndPoint: nil,
                    isDoubleClickMarker: true
                ))
            case .drag:
                let dur = (event.durationSeconds?.isFinite == true) ? max(0, event.durationSeconds!) : 0
                let startPt = event.startNormalizedPoint
                let endPt = event.endNormalizedPoint
                let pairID = nextDragPairID
                nextDragPairID += 1
                candidates.append(Candidate(
                    timestamp: clampToRange(event.timestamp),
                    reason: .dragStart,
                    weight: 0.93,
                    clickPoint: nil,
                    keyLabel: nil,
                    deltaPercent: nil,
                    hitchPairID: nil,
                    dragPairID: pairID,
                    dragStartPoint: startPt,
                    dragEndPoint: endPt,
                    isDoubleClickMarker: false
                ))
                if dur >= 0.25 {
                    candidates.append(Candidate(
                        timestamp: clampToRange(event.timestamp + dur * 0.5),
                        reason: .dragStart,
                        weight: 0.82,
                        clickPoint: nil,
                        keyLabel: nil,
                        deltaPercent: nil,
                        hitchPairID: nil,
                        dragPairID: nil,
                        dragStartPoint: startPt,
                        dragEndPoint: endPt,
                        isDoubleClickMarker: false
                    ))
                }
                candidates.append(Candidate(
                    timestamp: clampToRange(event.timestamp + dur),
                    reason: .dragEnd,
                    weight: 0.97,
                    clickPoint: nil,
                    keyLabel: nil,
                    deltaPercent: nil,
                    hitchPairID: nil,
                    dragPairID: pairID,
                    dragStartPoint: startPt,
                    dragEndPoint: endPt,
                    isDoubleClickMarker: false
                ))
            case .shortcut:
                candidates.append(Candidate(
                    timestamp: clampToRange(event.timestamp),
                    reason: .shortcut,
                    weight: 0.88,
                    clickPoint: nil,
                    keyLabel: event.keyLabel,
                    deltaPercent: nil,
                    hitchPairID: nil,
                    dragPairID: nil,
                    dragStartPoint: nil,
                    dragEndPoint: nil,
                    isDoubleClickMarker: false
                ))
            }
        }

        for segment in filteredTranscript {
            candidates.append(Candidate(
                timestamp: clampToRange(segment.start),
                reason: .speech,
                weight: 0.80,
                clickPoint: nil,
                keyLabel: nil,
                deltaPercent: nil,
                hitchPairID: nil,
                dragPairID: nil,
                dragStartPoint: nil,
                dragEndPoint: nil,
                isDoubleClickMarker: false
            ))
        }

        for index in filteredSamples.indices {
            let sample = filteredSamples[index]
            guard sample.deltaScore >= motionThreshold else { continue }
            let isAtLeastPrev = index == filteredSamples.startIndex || sample.deltaScore >= filteredSamples[index - 1].deltaScore
            let isAtLeastNext = index == filteredSamples.index(before: filteredSamples.endIndex) || sample.deltaScore >= filteredSamples[index + 1].deltaScore
            guard isAtLeastPrev && isAtLeastNext else { continue }

            let clampedScore = max(0.0, min(1.0, sample.deltaScore))
            let deltaPct = Int((clampedScore * 100.0).rounded())
            let weight = 0.78 + min(0.25, sample.deltaScore)
            candidates.append(Candidate(
                timestamp: clampToRange(sample.timestamp),
                reason: .visualPeak,
                weight: weight,
                clickPoint: nil,
                keyLabel: nil,
                deltaPercent: deltaPct,
                hitchPairID: nil,
                dragPairID: nil,
                dragStartPoint: nil,
                dragEndPoint: nil,
                isDoubleClickMarker: false
            ))
        }

        let minGap = max(0.06, duration / Double(clampedMax * 3))
        var selected: [Candidate] = [
            Candidate(timestamp: start, reason: .start, weight: 10.0, clickPoint: nil, keyLabel: nil, deltaPercent: nil, hitchPairID: nil, dragPairID: nil, dragStartPoint: nil, dragEndPoint: nil, isDoubleClickMarker: false),
            Candidate(timestamp: endTimestamp, reason: .end, weight: 10.0, clickPoint: nil, keyLabel: nil, deltaPercent: nil, hitchPairID: nil, dragPairID: nil, dragStartPoint: nil, dragEndPoint: nil, isDoubleClickMarker: false),
        ]

        let prioritized = candidates.sorted { lhs, rhs in
            if lhs.weight != rhs.weight {
                return lhs.weight > rhs.weight
            }
            return lhs.timestamp < rhs.timestamp
        }

        for candidate in prioritized {
            guard selected.count < clampedMax else { break }
            let satisfiesNMS = selected.allSatisfy { existing in
                let gap = abs(existing.timestamp - candidate.timestamp)
                if let pairA = existing.hitchPairID, let pairB = candidate.hitchPairID, pairA == pairB {
                    return gap >= 0.03
                }
                if let dragA = existing.dragPairID, let dragB = candidate.dragPairID, dragA == dragB {
                    return gap >= 0.06
                }
                return gap >= minGap
            }
            if satisfiesNMS {
                selected.append(candidate)
            }
        }

        selected.sort { $0.timestamp < $1.timestamp }

        while selected.count < clampedMax {
            var bestIndex: Int?
            var bestGap: TimeInterval = 0
            for idx in 0..<(selected.count - 1) {
                let gap = selected[idx + 1].timestamp - selected[idx].timestamp
                if gap > bestGap {
                    bestGap = gap
                    bestIndex = idx
                }
            }
            guard let insertAfter = bestIndex, bestGap >= 0.04 else { break }
            let midpoint = (selected[insertAfter].timestamp + selected[insertAfter + 1].timestamp) * 0.5
            let fallback = Candidate(
                timestamp: midpoint,
                reason: .uniformFallback,
                weight: 0.0,
                clickPoint: nil,
                keyLabel: nil,
                deltaPercent: nil,
                hitchPairID: nil,
                dragPairID: nil,
                dragStartPoint: nil,
                dragEndPoint: nil,
                isDoubleClickMarker: false
            )
            selected.insert(fallback, at: insertAfter + 1)
        }

        let plans = selected.enumerated().map { offset, item in
            let oneBasedIndex = offset + 1
            let label = formatLabel(
                index: oneBasedIndex,
                timestamp: item.timestamp,
                rangeStart: start,
                reason: item.reason,
                keyLabel: item.keyLabel,
                deltaPercent: item.deltaPercent
            )
            return StoryboardFramePlan(
                index: oneBasedIndex,
                timestamp: item.timestamp,
                reason: item.reason,
                label: label,
                clickNormalizedPoint: item.clickPoint,
                deltaPercent: item.deltaPercent,
                dragStartNormalizedPoint: item.dragStartPoint,
                dragEndNormalizedPoint: item.dragEndPoint,
                isDoubleClickMarker: item.isDoubleClickMarker
            )
        }

        return (frames: plans, hadVisualMotion: hadVisualMotion)
    }

    /// 自适应网格布局（横屏 / 竖屏 / 超宽屏；总宽、总高 ≤ tier.maxLongEdge 且总像素 ≤ tier.maxTotalPixels；单格不放大）
    public static func layoutGrid(
        framePixelWidth: Int,
        framePixelHeight: Int,
        frameCount: Int,
        tier: AIImageQualityTier
    ) -> StoryboardGridLayout {
        let safeW = max(1, framePixelWidth)
        let safeH = max(1, framePixelHeight)
        let safeCount = max(1, frameCount)
        let gap = 8
        let headerHeight = 28

        let aspect = Double(safeW) / Double(safeH)
        let columns: Int
        let rows: Int
        if aspect < 0.75 {
            if safeCount <= 4 {
                columns = safeCount
                rows = 1
            } else if safeCount <= 6 {
                columns = 3
                rows = 2
            } else {
                columns = 4
                rows = (safeCount + 3) / 4
            }
        } else if aspect > 2.2 {
            if safeCount <= 4 {
                columns = 1
                rows = safeCount
            } else {
                columns = 2
                rows = (safeCount + 1) / 2
            }
        } else {
            switch safeCount {
            case 1:
                columns = 1
                rows = 1
            case 2:
                columns = 2
                rows = 1
            case 3, 4:
                columns = 2
                rows = 2
            case 5, 6:
                columns = 3
                rows = 2
            default:
                columns = 4
                rows = (safeCount + 3) / 4
            }
        }

        let chromeW = (columns + 1) * gap
        let chromeH = rows * headerHeight + (rows + 1) * gap

        let maxLongEdge = Double(tier.maxLongEdge)
        let maxPixels = Double(tier.maxTotalPixels)

        let sWidth = max(0.0, (maxLongEdge - Double(chromeW)) / Double(columns * safeW))
        let sHeight = max(0.0, (maxLongEdge - Double(chromeH)) / Double(rows * safeH))

        let aCoef = Double(columns * safeW) * Double(rows * safeH)
        let bCoef = Double(columns * safeW) * Double(chromeH) + Double(chromeW) * Double(rows * safeH)
        let cCoef = Double(chromeW) * Double(chromeH) - maxPixels

        let sArea: Double
        if cCoef >= 0 || aCoef <= 0 {
            sArea = 0.0
        } else {
            let discriminant = max(0.0, bCoef * bCoef - 4.0 * aCoef * cCoef)
            sArea = max(0.0, (-bCoef + sqrt(discriminant)) / (2.0 * aCoef))
        }

        let scale = max(0.0, min(1.0, sWidth, sHeight, sArea))

        func computeTotals(cellW: Int, cellH: Int) -> (width: Int, height: Int) {
            (columns * cellW + chromeW, rows * (headerHeight + cellH) + (rows + 1) * gap)
        }

        var cellW = max(1, min(safeW, Int((Double(safeW) * scale).rounded())))
        var cellH = max(1, min(safeH, Int((Double(safeH) * scale).rounded())))
        var totals = computeTotals(cellW: cellW, cellH: cellH)

        if totals.width > tier.maxLongEdge || totals.height > tier.maxLongEdge || totals.width * totals.height > tier.maxTotalPixels {
            cellW = max(1, min(safeW, Int(floor(Double(safeW) * scale))))
            cellH = max(1, min(safeH, Int(floor(Double(safeH) * scale))))
            totals = computeTotals(cellW: cellW, cellH: cellH)
        }

        while (totals.width > tier.maxLongEdge || totals.height > tier.maxLongEdge || totals.width * totals.height > tier.maxTotalPixels)
            && (cellW > 1 || cellH > 1) {
            let widthRatio = Double(cellW) / Double(safeW)
            let heightRatio = Double(cellH) / Double(safeH)
            if cellW > 1 && (totals.width > tier.maxLongEdge || widthRatio >= heightRatio) {
                cellW -= 1
            } else if cellH > 1 {
                cellH -= 1
            } else if cellW > 1 {
                cellW -= 1
            } else {
                break
            }
            totals = computeTotals(cellW: cellW, cellH: cellH)
        }

        return StoryboardGridLayout(
            columns: columns,
            rows: rows,
            cellImageWidth: cellW,
            cellImageHeight: cellH,
            headerHeight: headerHeight,
            gap: gap,
            totalWidth: totals.width,
            totalHeight: totals.height
        )
    }

    /// 生成极简纯文本毫秒事件日志（供浮卡勾选开关或 MCP 附带）
    public static func renderTimelineSummary(
        duration: TimeInterval,
        sourceApp: String?,
        frames: [StoryboardFramePlan]
    ) -> String {
        let safeDuration = duration.isFinite ? max(0, duration) : 0
        let trimmedSource = sourceApp?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let sourceSuffix = trimmedSource.isEmpty ? "" : " · \(trimmedSource)"
        let header = "[Snapcut AI 分镜 · \(String(format: "%.1fs", safeDuration)) · \(frames.count) 帧\(sourceSuffix)]"

        guard !frames.isEmpty else {
            return header
        }

        let baseStart = frames.first(where: { $0.reason == .start })?.timestamp ?? 0
        var lines: [String] = [header]
        lines.reserveCapacity(frames.count + 1)

        for frame in frames {
            let parts = frame.label.components(separatedBy: " · ")
            let relTime: String
            let desc: String
            if parts.count >= 3 {
                relTime = parts[1]
                desc = parts.dropFirst(2).joined(separator: " · ")
            } else if parts.count == 2, frame.reason == .uniformFallback {
                relTime = parts[1]
                desc = defaultDescription(for: frame.reason, keyLabel: nil, deltaPercent: frame.deltaPercent)
            } else {
                relTime = String(format: "%.2fs", max(0, frame.timestamp - baseStart))
                desc = defaultDescription(for: frame.reason, keyLabel: nil, deltaPercent: frame.deltaPercent)
            }

            var line = "#\(frame.index) \(relTime) \(desc)"
            if let dragStart = frame.dragStartNormalizedPoint,
               let dragEnd = frame.dragEndNormalizedPoint {
                line += String(
                    format: " (from=(%.2f,%.2f)->(%.2f,%.2f))",
                    dragStart.x, dragStart.y, dragEnd.x, dragEnd.y
                )
            } else if let point = frame.clickNormalizedPoint {
                if frame.isDoubleClickMarker {
                    line += String(format: " (double_click nx=%.2f, ny=%.2f)", point.x, point.y)
                } else {
                    line += String(format: " (nx=%.2f, ny=%.2f)", point.x, point.y)
                }
            }
            lines.append(line)
        }

        return lines.joined(separator: "\n")
    }

    private static func formatLabel(
        index: Int,
        timestamp: TimeInterval,
        rangeStart: TimeInterval,
        reason: StoryboardFramePlan.Reason,
        keyLabel: String?,
        deltaPercent: Int?
    ) -> String {
        let rel = String(format: "%.2fs", max(0, timestamp - rangeStart))
        let desc = defaultDescription(for: reason, keyLabel: keyLabel, deltaPercent: deltaPercent)
        return "#\(index) · \(rel) · \(desc)"
    }

    private static func defaultDescription(
        for reason: StoryboardFramePlan.Reason,
        keyLabel: String?,
        deltaPercent: Int?
    ) -> String {
        switch reason {
        case .start:
            return "起始"
        case .end:
            return "终态"
        case .beforeClick:
            return "点击前"
        case .afterClick:
            return "点击响应"
        case .doubleClick:
            return "双击"
        case .dragStart:
            return "拖拽开始"
        case .dragEnd:
            return "拖拽结束"
        case .shortcut:
            let trimmed = keyLabel?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return trimmed.isEmpty ? "快捷键" : trimmed
        case .speech:
            return "口述"
        case .visualPeak:
            return "变化 Δ\(deltaPercent ?? 0)%"
        case .uniformFallback:
            return "采样"
        case .hitchStart:
            return "卡顿开始"
        case .hitchEnd:
            return "卡顿恢复"
        }
    }
}
