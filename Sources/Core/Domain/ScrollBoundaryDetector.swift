import Foundation

/// 滚动边界方向（触底 / 触顶）
public enum ScrollBoundaryEdge: String, Equatable, Sendable {
    case bottom
    case top
}

/// 触发触底 / 触顶自动收尾的原因
public enum ScrollBoundaryTriggerReason: String, Equatable, Sendable {
    case wallPush
    case rubberBandBounce
    case scrollbarBoundary
}

/// 原生/AX 滚动条归一化进度采样（0.0 = 顶部，1.0 = 底部）
public struct ScrollScrollbarSample: Equatable, Sendable {
    public let timestamp: TimeInterval
    public let normalizedValue: Double
    public init(timestamp: TimeInterval, normalizedValue: Double) {
        self.timestamp = timestamp
        self.normalizedValue = min(1.0, max(0.0, normalizedValue))
    }
}

/// 边界检测器的状态机决策结果
public enum ScrollBoundaryDecision: Equatable, Sendable {
    case none
    case pending(edge: ScrollBoundaryEdge, nextCheckIn: TimeInterval)
    case reached(edge: ScrollBoundaryEdge, reason: ScrollBoundaryTriggerReason)
    case revoke
}

/// 拼接管线单帧产出分类（与图像拼接结果解耦的纯值语义）
public enum ScrollFrameKind: Equatable, Sendable {
    case firstFrame
    case appended(growthRows: Int)
    case prepended(growthRows: Int)
    case staticFrame
    case contained(positionY: Int)
    case skipped
}

/// 送入边界检测器的单帧观测快照
public struct ScrollFrameObservation: Equatable, Sendable {
    public let capturedAt: TimeInterval
    public let processedAt: TimeInterval
    public let kind: ScrollFrameKind
    public let viewportPosition: Int
    public let maxViewportPosition: Int
    public let viewportHeight: Int
    public let hasScrolled: Bool
    public let queueDrained: Bool

    public init(
        capturedAt: TimeInterval,
        processedAt: TimeInterval,
        kind: ScrollFrameKind,
        viewportPosition: Int,
        maxViewportPosition: Int,
        viewportHeight: Int,
        hasScrolled: Bool,
        queueDrained: Bool
    ) {
        self.capturedAt = capturedAt
        self.processedAt = processedAt
        self.kind = kind
        self.viewportPosition = viewportPosition
        self.maxViewportPosition = maxViewportPosition
        self.viewportHeight = viewportHeight
        self.hasScrolled = hasScrolled
        self.queueDrained = queueDrained
    }
}

/// 全局滚轮 / 触控板事件采样
public struct ScrollWheelSample: Equatable, Sendable {
    public let timestamp: TimeInterval
    public let rawDeltaY: Double
    public let isMomentum: Bool
    public let isDiscreteMouse: Bool
    public let isGestureEnd: Bool

    public init(
        timestamp: TimeInterval,
        rawDeltaY: Double,
        isMomentum: Bool,
        isDiscreteMouse: Bool,
        isGestureEnd: Bool
    ) {
        self.timestamp = timestamp
        self.rawDeltaY = rawDeltaY
        self.isMomentum = isMomentum
        self.isDiscreteMouse = isDiscreteMouse
        self.isGestureEnd = isGestureEnd
    }
}

/// 因果一致的双向滚动触底 / 触顶检测器（纯 Core 域模型，仅依赖 Foundation）
///
/// 通过两路互补信号判定真实边界，杜绝「单次甩屏尾帧误触底」与「橡皮筋回弹死等」：
/// 1. `wallPush`：最近一次画布真实增长的 `capturedAt` + 宽限期之后，仍有足够强度的同向撞墙输入，
///    且拼接队列已追平或观测到足够多撞墙后的静止帧；
/// 2. `rubberBandBounce`：最近一次增长后紧随向内回弹的 `.contained` 序列且无反向用户滚轮意图，
///    并在边缘附近稳定沉降。
public struct ScrollBoundaryDetector: Sendable {
    public struct Config: Equatable, Sendable {
        public var wheelWindowSeconds: TimeInterval = 3.0
        public var postGrowthInputGrace: TimeInterval = 0.14
        public var wallPushMinEvents: Int = 4
        public var wallPushMinDelta: Double = 12.0
        public var wallPushMinSpan: TimeInterval = 0.16
        public var discreteWallPushMinEvents: Int = 2
        public var wallPushMinElapsedSinceGrowthCapture: TimeInterval = 0.42
        public var wallPushMinElapsedSinceGrowthProcess: TimeInterval = 0.25
        public var wallPushCausalLeadTime: TimeInterval = 0.28
        public var wallPushPostPushStaticLead: TimeInterval = 0.10
        public var wallPushRecencyWindow: TimeInterval = 1.5
        public var jitterThreshold: Double = 1.5
        public var oppositeCancelDelta: Double = 12.0
        public var rubberBandMinReboundPx: Int = 10
        public var rubberBandMinScrolledPx: Int = 24
        public var rubberBandRecentWheelWindow: TimeInterval = 1.6
        public var rubberBandMaxStartWindow: TimeInterval = 1.6
        public var rubberBandMinElapsedSinceGrowth: TimeInterval = 0.50
        public var rubberBandSettleDelay: TimeInterval = 0.28
        public var rubberBandOppositeCancelDelta: Double = 10.0
        public var scrollbarBottomThreshold: Double = 0.995
        public var scrollbarTopThreshold: Double = 0.005
        public var scrollbarMinObservedRange: Double = 0.03
        public var scrollbarMinElapsedSinceGrowthCapture: TimeInterval = 0.28
        public var scrollbarMinElapsedSinceGrowthProcess: TimeInterval = 0.20
        public var scrollbarRecencyWindow: TimeInterval = 1.5
        public var scrollbarOppositeCancelDelta: Double = 10.0

        public init() {}
    }

    public let config: Config
    public private(set) var downSign: Double = -1.0
    public private(set) var downSignCalibrated: Bool = false
    public private(set) var lastCalibrationVia: String?

    private var wheelSamples: [ScrollWheelSample] = []
    private var latestTime: TimeInterval = 0

    private var hasFrame: Bool = false
    private var hasScrolled: Bool = false
    private var viewportPosition: Int = 0
    private var maxViewportPosition: Int = 0
    private var viewportHeight: Int = 1

    private var lastGrowthCapturedAt: TimeInterval = 0
    private var lastGrowthProcessedAt: TimeInterval = 0
    private var lastGrowthDirection: ScrollBoundaryEdge?
    private var postGrowthNonGrowingCaptureTimes: [TimeInterval] = []

    private var bounceEdge: ScrollBoundaryEdge?
    private var bounceMaxReboundPx: Int = 0
    private var lastBounceProcessedAt: TimeInterval = 0
    private var lastBounceCapturedAt: TimeInterval = 0
    private var bounceFrameCount: Int = 0

    private var isBoundaryReached: Bool = false
    private var reachedEdge: ScrollBoundaryEdge?
    private var lastReachedAt: TimeInterval = 0

    private var scrollbarMin: Double?
    private var scrollbarMax: Double?
    private var scrollbarLatestValue: Double?
    private var scrollbarLatestTimestamp: TimeInterval = 0
    private var scrollbarIncreasedCount: Int = 0
    private var scrollbarDecreasedCount: Int = 0

    public init(config: Config = Config()) {
        self.config = config
    }

    /// 处于边界确认、橡皮筋回弹、主动撞墙或滚动条触边待稳期间，抑制 HUD 闪烁到「回滚区间」态
    public var isSuppressingContainedHUD: Bool {
        if isBoundaryReached || bounceEdge != nil {
            return true
        }
        return hasActiveWallPushCandidate(at: latestTime)
            || hasActiveScrollbarBoundaryCandidate(at: latestTime)
    }

    public mutating func reset() {
        downSign = -1.0
        downSignCalibrated = false
        lastCalibrationVia = nil
        wheelSamples.removeAll()
        latestTime = 0
        hasFrame = false
        hasScrolled = false
        viewportPosition = 0
        maxViewportPosition = 0
        viewportHeight = 1
        lastGrowthCapturedAt = 0
        lastGrowthProcessedAt = 0
        lastGrowthDirection = nil
        postGrowthNonGrowingCaptureTimes.removeAll()
        clearBounce()
        isBoundaryReached = false
        reachedEdge = nil
        lastReachedAt = 0
        scrollbarMin = nil
        scrollbarMax = nil
        scrollbarLatestValue = nil
        scrollbarLatestTimestamp = 0
        scrollbarIncreasedCount = 0
        scrollbarDecreasedCount = 0
    }

    public mutating func recordScrollbar(_ sample: ScrollScrollbarSample, queueDrained: Bool) -> ScrollBoundaryDecision {
        latestTime = max(latestTime, sample.timestamp)
        if let prev = scrollbarLatestValue {
            if sample.normalizedValue > prev + 0.002 {
                scrollbarIncreasedCount += 1
            } else if sample.normalizedValue < prev - 0.002 {
                scrollbarDecreasedCount += 1
            }
        }
        scrollbarMin = scrollbarMin.map { min($0, sample.normalizedValue) } ?? sample.normalizedValue
        scrollbarMax = scrollbarMax.map { max($0, sample.normalizedValue) } ?? sample.normalizedValue
        scrollbarLatestValue = sample.normalizedValue
        scrollbarLatestTimestamp = sample.timestamp

        if isBoundaryReached {
            if reachedEdge == .bottom && sample.normalizedValue < config.scrollbarBottomThreshold - 0.02 {
                isBoundaryReached = false
                reachedEdge = nil
                clearBounce()
                return .revoke
            }
            if reachedEdge == .top && sample.normalizedValue > config.scrollbarTopThreshold + 0.02 {
                isBoundaryReached = false
                reachedEdge = nil
                clearBounce()
                return .revoke
            }
            return .none
        }

        return evaluate(at: sample.timestamp, queueDrained: queueDrained)
    }

    public mutating func recordWheel(_ sample: ScrollWheelSample, queueDrained: Bool) -> ScrollBoundaryDecision {
        latestTime = max(latestTime, sample.timestamp)
        wheelSamples.append(sample)
        pruneWheelSamples()

        if isBoundaryReached, let edge = reachedEdge {
            if oppositeDelta(for: edge, since: lastReachedAt) >= config.oppositeCancelDelta {
                isBoundaryReached = false
                reachedEdge = nil
                clearBounce()
                return .revoke
            }
            return .none
        }

        if let bEdge = bounceEdge,
           oppositeDelta(for: bEdge, since: lastGrowthCapturedAt - 0.20) >= config.rubberBandOppositeCancelDelta {
            clearBounce()
        }

        return evaluate(at: sample.timestamp, queueDrained: queueDrained)
    }

    public mutating func recordFrame(_ observation: ScrollFrameObservation) -> ScrollBoundaryDecision {
        latestTime = max(latestTime, observation.processedAt)

        switch observation.kind {
        case .firstFrame:
            updateGeometry(from: observation, positionOverride: nil)
            lastGrowthCapturedAt = observation.capturedAt
            lastGrowthProcessedAt = observation.processedAt
            lastGrowthDirection = nil
            clearBounce()
            postGrowthNonGrowingCaptureTimes.removeAll()
            if isBoundaryReached {
                isBoundaryReached = false
                reachedEdge = nil
                return .revoke
            }
            return .none

        case .appended:
            updateGeometry(from: observation, positionOverride: nil)
            calibrateDownSignIfNeeded(for: observation, isAppended: true)
            lastGrowthCapturedAt = max(lastGrowthCapturedAt, observation.capturedAt)
            lastGrowthProcessedAt = max(lastGrowthProcessedAt, observation.processedAt)
            lastGrowthDirection = .bottom
            clearBounce()
            postGrowthNonGrowingCaptureTimes.removeAll()
            if isBoundaryReached {
                isBoundaryReached = false
                reachedEdge = nil
                return .revoke
            }
            // 若该增长帧因队列积压延迟拼完，且其 capturedAt+grace 之后已积攒足够撞墙输入，
            // 必须继续 evaluate 以挂起复核定时器，避免之后 0 推帧/0 滚轮时漏触发
            return evaluate(at: observation.processedAt, queueDrained: observation.queueDrained)

        case .prepended:
            updateGeometry(from: observation, positionOverride: nil)
            calibrateDownSignIfNeeded(for: observation, isAppended: false)
            lastGrowthCapturedAt = max(lastGrowthCapturedAt, observation.capturedAt)
            lastGrowthProcessedAt = max(lastGrowthProcessedAt, observation.processedAt)
            lastGrowthDirection = .top
            clearBounce()
            postGrowthNonGrowingCaptureTimes.removeAll()
            if isBoundaryReached {
                isBoundaryReached = false
                reachedEdge = nil
                return .revoke
            }
            return evaluate(at: observation.processedAt, queueDrained: observation.queueDrained)

        case .staticFrame:
            updateGeometry(from: observation, positionOverride: nil)
            if isBoundaryReached {
                return .none
            }
            if observation.capturedAt > lastGrowthCapturedAt {
                appendPostGrowthCaptureTime(observation.capturedAt)
            }
            return evaluate(at: observation.processedAt, queueDrained: observation.queueDrained)

        case .contained(let positionY):
            updateGeometry(from: observation, positionOverride: positionY)
            if isBoundaryReached, let edge = reachedEdge {
                let tol = wallEdgeTolerance()
                let movedAway = (edge == .bottom)
                    ? (positionY < maxViewportPosition - tol)
                    : (positionY > tol)
                if movedAway && oppositeDelta(for: edge, since: lastReachedAt) >= config.oppositeCancelDelta {
                    isBoundaryReached = false
                    reachedEdge = nil
                    clearBounce()
                    return .revoke
                }
                return .none
            }

            if observation.capturedAt > lastGrowthCapturedAt, isNearActiveCandidateEdge(positionY: positionY) {
                appendPostGrowthCaptureTime(observation.capturedAt)
            }

            updateRubberBandState(for: observation, positionY: positionY)
            return evaluate(at: observation.processedAt, queueDrained: observation.queueDrained)

        case .skipped:
            if isBoundaryReached {
                return .none
            }
            return evaluate(at: observation.processedAt, queueDrained: observation.queueDrained)
        }
    }

    public mutating func evaluate(at now: TimeInterval, queueDrained: Bool) -> ScrollBoundaryDecision {
        latestTime = max(latestTime, now)
        guard hasFrame, hasScrolled else { return .none }
        if isBoundaryReached { return .none }

        let edges: [ScrollBoundaryEdge] = (lastGrowthDirection == .top) ? [.top, .bottom] : [.bottom, .top]
        var pendingCandidates: [(edge: ScrollBoundaryEdge, delay: TimeInterval)] = []

        for edge in edges {
            switch evaluateWallPush(edge: edge, now: now, queueDrained: queueDrained) {
            case .reached(let reason):
                isBoundaryReached = true
                reachedEdge = edge
                lastReachedAt = now
                return .reached(edge: edge, reason: reason)
            case .pending(let delay):
                pendingCandidates.append((edge, delay))
            case .none:
                break
            }
        }

        switch evaluateRubberBandBounce(now: now, queueDrained: queueDrained) {
        case .reached(let edge):
            isBoundaryReached = true
            reachedEdge = edge
            lastReachedAt = now
            return .reached(edge: edge, reason: .rubberBandBounce)
        case .pending(let edge, let delay):
            pendingCandidates.append((edge, delay))
        case .none:
            break
        }

        switch evaluateScrollbarBoundary(now: now, queueDrained: queueDrained) {
        case .reached(let edge):
            isBoundaryReached = true
            reachedEdge = edge
            lastReachedAt = now
            return .reached(edge: edge, reason: .scrollbarBoundary)
        case .pending(let edge, let delay):
            pendingCandidates.append((edge, delay))
        case .none:
            break
        }

        if let earliest = pendingCandidates.min(by: { $0.delay < $1.delay }) {
            return .pending(edge: earliest.edge, nextCheckIn: earliest.delay)
        }
        return .none
    }

    /// 诊断日志字段（供 OverlayController 记录 wallArm 等事件）
    public func diagnosticFields(at now: TimeInterval = 0) -> [String: String] {
        let evalNow = now > 0 ? now : latestTime
        let cutoff = lastGrowthCapturedAt + config.postGrowthInputGrace
        let bottomStats = pushStats(for: .bottom, since: cutoff)
        let topStats = pushStats(for: .top, since: cutoff)
        let sinceGrowthMs = lastGrowthCapturedAt > 0 ? Int((evalNow - lastGrowthCapturedAt) * 1000) : 0
        let sbVal = scrollbarLatestValue.map { String(format: "%.3f", $0) } ?? "-"
        let sbRange: String
        if let minV = scrollbarMin, let maxV = scrollbarMax {
            sbRange = String(format: "%.3f", maxV - minV)
        } else {
            sbRange = "-"
        }
        return [
            "posY": "\(viewportPosition)",
            "maxPosY": "\(maxViewportPosition)",
            "vpH": "\(viewportHeight)",
            "downEvts": "\(bottomStats.events)",
            "upEvts": "\(topStats.events)",
            "bouncePx": "\(bounceMaxReboundPx)",
            "bounceFrames": "\(bounceFrameCount)",
            "sinceGrowthMs": "\(sinceGrowthMs)",
            "sbVal": sbVal,
            "sbRange": sbRange,
        ]
    }

    // MARK: - 内部状态更新与校准

    private mutating func updateGeometry(from obs: ScrollFrameObservation, positionOverride: Int?) {
        hasFrame = true
        viewportPosition = positionOverride ?? obs.viewportPosition
        maxViewportPosition = obs.maxViewportPosition
        if obs.viewportHeight > 0 {
            viewportHeight = obs.viewportHeight
        }
        hasScrolled = obs.hasScrolled
    }

    private mutating func clearBounce() {
        bounceEdge = nil
        bounceMaxReboundPx = 0
        lastBounceProcessedAt = 0
        lastBounceCapturedAt = 0
        bounceFrameCount = 0
    }

    private mutating func pruneWheelSamples() {
        let minTimestamp = latestTime - config.wheelWindowSeconds
        if let first = wheelSamples.first, first.timestamp < minTimestamp {
            wheelSamples.removeAll { $0.timestamp < minTimestamp }
        }
    }

    private mutating func appendPostGrowthCaptureTime(_ timestamp: TimeInterval) {
        postGrowthNonGrowingCaptureTimes.append(timestamp)
        if postGrowthNonGrowingCaptureTimes.count > 128 {
            postGrowthNonGrowingCaptureTimes.removeFirst(postGrowthNonGrowingCaptureTimes.count - 128)
        }
    }

    private mutating func calibrateDownSignIfNeeded(for obs: ScrollFrameObservation, isAppended: Bool) {
        guard !downSignCalibrated else { return }
        let start = obs.capturedAt - 1.5
        let end = obs.processedAt
        var sum = 0.0
        for sample in wheelSamples where sample.timestamp >= start && sample.timestamp <= end {
            if abs(sample.rawDeltaY) >= 0.25 {
                sum += sample.rawDeltaY
            }
        }
        guard abs(sum) >= 0.5 else { return }
        let sign = sum > 0 ? 1.0 : -1.0
        downSign = isAppended ? sign : -sign
        downSignCalibrated = true
        lastCalibrationVia = isAppended ? "down" : "up"
    }

    private mutating func updateRubberBandState(for obs: ScrollFrameObservation, positionY: Int) {
        if let bEdge = bounceEdge,
           oppositeDelta(for: bEdge, since: lastGrowthCapturedAt - 0.20) >= config.rubberBandOppositeCancelDelta {
            clearBounce()
        }

        guard let dir = lastGrowthDirection,
              hasScrolled,
              maxViewportPosition >= config.rubberBandMinScrolledPx,
              obs.capturedAt > lastGrowthCapturedAt else {
            return
        }

        if oppositeDelta(for: dir, since: lastGrowthCapturedAt - 0.20) >= config.rubberBandOppositeCancelDelta {
            clearBounce()
            return
        }

        let deviation = (dir == .bottom) ? (maxViewportPosition - positionY) : positionY
        let maxBounceDeviation = max(420, viewportHeight / 2)
        let recentWindow = (lastGrowthCapturedAt - config.rubberBandRecentWheelWindow)...obs.capturedAt

        guard deviation >= 4,
              deviation <= maxBounceDeviation,
              hasSameDirectionWheel(in: recentWindow, edge: dir) else {
            return
        }

        if bounceEdge != dir {
            guard obs.capturedAt - lastGrowthCapturedAt <= config.rubberBandMaxStartWindow else { return }
            bounceEdge = dir
            bounceMaxReboundPx = deviation
            lastBounceProcessedAt = obs.processedAt
            lastBounceCapturedAt = obs.capturedAt
            bounceFrameCount = 1
        } else {
            bounceMaxReboundPx = max(bounceMaxReboundPx, deviation)
            lastBounceProcessedAt = obs.processedAt
            lastBounceCapturedAt = obs.capturedAt
            bounceFrameCount += 1
        }
    }

    // MARK: - 滚轮统计与几何辅助

    private func wallEdgeTolerance() -> Int {
        min(320, max(96, viewportHeight / 4))
    }

    private func isNearWallEdge(_ edge: ScrollBoundaryEdge, positionY: Int) -> Bool {
        let tol = wallEdgeTolerance()
        switch edge {
        case .bottom: return positionY >= maxViewportPosition - tol
        case .top: return positionY <= tol
        }
    }

    private func isNearActiveCandidateEdge(positionY: Int) -> Bool {
        if let edge = bounceEdge ?? lastGrowthDirection {
            let bounceSettleTol = min(360, max(120, viewportHeight / 3))
            switch edge {
            case .bottom: return positionY >= maxViewportPosition - max(wallEdgeTolerance(), bounceSettleTol)
            case .top: return positionY <= max(wallEdgeTolerance(), bounceSettleTol)
            }
        }
        return isNearWallEdge(.bottom, positionY: positionY) || isNearWallEdge(.top, positionY: positionY)
    }

    private func orientedDelta(_ sample: ScrollWheelSample) -> Double {
        sample.rawDeltaY * downSign
    }

    private func oppositeDelta(for edge: ScrollBoundaryEdge, since: TimeInterval) -> Double {
        var total = 0.0
        for sample in wheelSamples where sample.timestamp >= since {
            let oriented = orientedDelta(sample)
            let isOpposite = (edge == .bottom) ? (oriented < 0) : (oriented > 0)
            guard isOpposite else { continue }
            let mag = abs(oriented)
            if !sample.isDiscreteMouse && mag < config.jitterThreshold {
                continue
            }
            total += mag
        }
        return total
    }

    private func hasSameDirectionWheel(in range: ClosedRange<TimeInterval>, edge: ScrollBoundaryEdge) -> Bool {
        for sample in wheelSamples where range.contains(sample.timestamp) && abs(sample.rawDeltaY) >= 0.15 {
            let oriented = orientedDelta(sample)
            if edge == .bottom && oriented > 0 { return true }
            if edge == .top && oriented < 0 { return true }
        }
        return false
    }

    private struct PushStats {
        var events: Int = 0
        var delta: Double = 0
        var discreteEvents: Int = 0
        var firstTime: TimeInterval?
        var lastTime: TimeInterval?
    }

    private func pushStats(for edge: ScrollBoundaryEdge, since cutoff: TimeInterval) -> PushStats {
        var stats = PushStats()
        for sample in wheelSamples where sample.timestamp >= cutoff && abs(sample.rawDeltaY) >= 0.15 {
            let oriented = orientedDelta(sample)
            let sameDir = (edge == .bottom) ? (oriented > 0) : (oriented < 0)
            guard sameDir else { continue }
            stats.events += 1
            stats.delta += abs(oriented)
            if sample.isDiscreteMouse {
                stats.discreteEvents += 1
            }
            stats.firstTime = stats.firstTime.map { min($0, sample.timestamp) } ?? sample.timestamp
            stats.lastTime = stats.lastTime.map { max($0, sample.timestamp) } ?? sample.timestamp
        }
        return stats
    }

    private func hasActiveWallPushCandidate(at now: TimeInterval) -> Bool {
        guard hasFrame, hasScrolled else { return false }
        let cutoff = lastGrowthCapturedAt + config.postGrowthInputGrace
        for edge in [ScrollBoundaryEdge.bottom, .top] {
            guard isNearWallEdge(edge, positionY: viewportPosition) else { continue }
            let stats = pushStats(for: edge, since: cutoff)
            guard stats.events > 0, let lastPush = stats.lastTime else { continue }
            guard now - lastPush <= config.wallPushRecencyWindow else { continue }
            let opp = oppositeDelta(for: edge, since: lastGrowthCapturedAt)
            if opp < max(config.oppositeCancelDelta, stats.delta * 0.35) {
                return true
            }
        }
        return false
    }

    private func activeScrollbarCandidateEdge(at now: TimeInterval) -> ScrollBoundaryEdge? {
        guard hasFrame, hasScrolled,
              let dir = lastGrowthDirection,
              let latestVal = scrollbarLatestValue,
              let minV = scrollbarMin,
              let maxV = scrollbarMax else {
            return nil
        }
        guard now - scrollbarLatestTimestamp <= config.scrollbarRecencyWindow,
              (maxV - minV) >= config.scrollbarMinObservedRange else {
            return nil
        }
        switch dir {
        case .bottom:
            guard scrollbarIncreasedCount >= 1,
                  latestVal >= config.scrollbarBottomThreshold else { return nil }
        case .top:
            guard scrollbarDecreasedCount >= 1,
                  latestVal <= config.scrollbarTopThreshold else { return nil }
        }
        guard oppositeDelta(for: dir, since: lastGrowthCapturedAt - 0.10) < config.scrollbarOppositeCancelDelta else {
            return nil
        }
        return dir
    }

    private func hasActiveScrollbarBoundaryCandidate(at now: TimeInterval) -> Bool {
        activeScrollbarCandidateEdge(at: now) != nil
    }

    // MARK: - 路径 1 & 路径 2 & 路径 3 判定

    private enum EdgeEvaluation {
        case none
        case pending(TimeInterval)
        case reached(ScrollBoundaryTriggerReason)
    }

    private enum BounceEvaluation {
        case none
        case pending(ScrollBoundaryEdge, TimeInterval)
        case reached(ScrollBoundaryEdge)
    }

    private func evaluateWallPush(edge: ScrollBoundaryEdge, now: TimeInterval, queueDrained: Bool) -> EdgeEvaluation {
        guard hasScrolled else { return .none }
        guard isNearWallEdge(edge, positionY: viewportPosition) else { return .none }

        let cutoff = lastGrowthCapturedAt + config.postGrowthInputGrace
        let stats = pushStats(for: edge, since: cutoff)
        guard stats.events > 0,
              let firstPushTime = stats.firstTime,
              let lastPushTime = stats.lastTime else {
            return .none
        }
        guard now - lastPushTime <= config.wallPushRecencyWindow else { return .none }

        let opp = oppositeDelta(for: edge, since: lastGrowthCapturedAt)
        guard opp < max(config.oppositeCancelDelta, stats.delta * 0.35) else { return .none }

        let pushSpan = lastPushTime - firstPushTime
        let meetsInputStrength = (stats.discreteEvents >= config.discreteWallPushMinEvents)
            || (stats.events >= config.wallPushMinEvents
                && stats.delta >= config.wallPushMinDelta
                && pushSpan >= config.wallPushMinSpan)
        guard meetsInputStrength else {
            return .none
        }

        let elapsedCapture = now - lastGrowthCapturedAt
        let elapsedProcess = now - lastGrowthProcessedAt
        let elapsedSinceFirstPush = now - firstPushTime
        let postPushStaticCount = postGrowthNonGrowingCaptureTimes.filter {
            $0 >= firstPushTime + config.wallPushPostPushStaticLead
        }.count

        let causalConfirmed = (queueDrained && elapsedSinceFirstPush >= config.wallPushCausalLeadTime)
            || (postPushStaticCount >= 2 && elapsedSinceFirstPush >= config.wallPushMinSpan)

        if elapsedCapture >= config.wallPushMinElapsedSinceGrowthCapture,
           elapsedProcess >= config.wallPushMinElapsedSinceGrowthProcess,
           causalConfirmed {
            return .reached(.wallPush)
        }

        var neededDelay = max(
            0.05,
            max(
                config.wallPushMinElapsedSinceGrowthCapture - elapsedCapture,
                max(
                    config.wallPushMinElapsedSinceGrowthProcess - elapsedProcess,
                    config.wallPushCausalLeadTime - elapsedSinceFirstPush
                )
            )
        )
        if !queueDrained {
            neededDelay = min(neededDelay, 0.15)
        }
        return .pending(neededDelay)
    }

    private mutating func evaluateRubberBandBounce(now: TimeInterval, queueDrained: Bool) -> BounceEvaluation {
        guard let edge = bounceEdge,
              hasScrolled,
              bounceMaxReboundPx >= config.rubberBandMinReboundPx else {
            return .none
        }

        if oppositeDelta(for: edge, since: lastGrowthCapturedAt - 0.20) >= config.rubberBandOppositeCancelDelta {
            clearBounce()
            return .none
        }

        let settleTolerance = min(360, max(120, viewportHeight / 3))
        let settledNearEdge = (edge == .bottom)
            ? (viewportPosition >= maxViewportPosition - settleTolerance)
            : (viewportPosition <= settleTolerance)
        guard settledNearEdge else {
            return .none
        }

        let elapsedGrowth = now - lastGrowthCapturedAt
        let elapsedSettle = now - lastBounceProcessedAt
        let postBounceStatic = postGrowthNonGrowingCaptureTimes.filter { $0 > lastBounceCapturedAt }.count
        let settled = queueDrained || postBounceStatic >= 2

        if elapsedGrowth >= config.rubberBandMinElapsedSinceGrowth,
           elapsedSettle >= config.rubberBandSettleDelay,
           settled {
            return .reached(edge)
        }

        let baseDelay = max(
            config.rubberBandMinElapsedSinceGrowth - elapsedGrowth,
            config.rubberBandSettleDelay - elapsedSettle
        )
        let delay = settled ? max(0.05, baseDelay) : max(0.08, baseDelay)
        return .pending(edge, delay)
    }

    private func evaluateScrollbarBoundary(now: TimeInterval, queueDrained: Bool) -> BounceEvaluation {
        guard let dir = activeScrollbarCandidateEdge(at: now) else {
            return .none
        }
        let elapsedCap = now - lastGrowthCapturedAt
        let elapsedProc = now - lastGrowthProcessedAt
        if queueDrained,
           elapsedCap >= config.scrollbarMinElapsedSinceGrowthCapture,
           elapsedProc >= config.scrollbarMinElapsedSinceGrowthProcess {
            return .reached(dir)
        }
        var delay = max(
            0.05,
            max(
                config.scrollbarMinElapsedSinceGrowthCapture - elapsedCap,
                config.scrollbarMinElapsedSinceGrowthProcess - elapsedProc
            )
        )
        if !queueDrained {
            delay = min(delay, 0.12)
        }
        return .pending(dir, delay)
    }
}
