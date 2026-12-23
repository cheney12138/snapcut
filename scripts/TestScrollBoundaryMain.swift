import Foundation

@main
struct TestScrollBoundaryMain {
    enum TestError: Error, CustomStringConvertible {
        case failed(String)
        var description: String {
            switch self {
            case .failed(let msg): return msg
            }
        }
    }

    static func main() {
        do {
            try runAll()
            print("[TestScrollBoundary] ALL 13 SCENARIOS PASS ✅")
        } catch {
            print("[TestScrollBoundary] FAILED ❌: \(error)")
            exit(1)
        }
    }

    static func runAll() throws {
        try test1Session2PrematureCutoffRegression()
        try test2Session1RubberBandHangRegression()
        try test3PipelineBacklogCausalConsistency()
        try test4TrackpadActiveWallPush()
        try test5DiscreteMouseWallPush()
        try test6TrackpadLiftOffMicroJitter()
        try test7BottomToTopScrolling()
        try test8IntentionalScrollUpMidPage()
        try test9RevokeAfterReachingBottom()
        try test10IdleNeverScrolledAndReadingPause()
        try test11DelayedFinalAppendWithPostCaptureWallPush()
        try test12ScrollbarBoundaryBottomAndTop()
        try test13StaticScrollbarNoFalseTriggerAndLazyLoadRevoke()
    }

    // MARK: - Helpers

    private static func assertTrue(_ cond: Bool, _ msg: String, file: String = #file, line: Int = #line) throws {
        if !cond {
            throw TestError.failed("\(msg) (\(file):\(line))")
        }
    }

    private static func assertDecision(
        _ actual: ScrollBoundaryDecision,
        _ expected: ScrollBoundaryDecision,
        _ msg: String,
        file: String = #file,
        line: Int = #line
    ) throws {
        if actual != expected {
            throw TestError.failed("\(msg): expected \(expected), got \(actual) (\(file):\(line))")
        }
    }

    private static func obs(
        capturedAt: TimeInterval,
        processedAt: TimeInterval? = nil,
        kind: ScrollFrameKind,
        posY: Int,
        maxPosY: Int,
        vpH: Int = 1690,
        hasScrolled: Bool = true,
        queueDrained: Bool = true
    ) -> ScrollFrameObservation {
        ScrollFrameObservation(
            capturedAt: capturedAt,
            processedAt: processedAt ?? capturedAt + 0.04,
            kind: kind,
            viewportPosition: posY,
            maxViewportPosition: maxPosY,
            viewportHeight: vpH,
            hasScrolled: hasScrolled,
            queueDrained: queueDrained
        )
    }

    private static func wheel(
        _ t: TimeInterval,
        _ rawDeltaY: Double,
        isMomentum: Bool = false,
        isDiscreteMouse: Bool = false,
        isGestureEnd: Bool = false
    ) -> ScrollWheelSample {
        ScrollWheelSample(
            timestamp: t,
            rawDeltaY: rawDeltaY,
            isMomentum: isMomentum,
            isDiscreteMouse: isDiscreteMouse,
            isGestureEnd: isGestureEnd
        )
    }

    // MARK: - 1. Exact Session 2 replay (11:54 premature cutoff regression)

    static func test1Session2PrematureCutoffRegression() throws {
        var detector = ScrollBoundaryDetector()
        // First frame at t=0.0
        try assertDecision(
            detector.recordFrame(obs(capturedAt: 0.0, kind: .firstFrame, posY: 0, maxPosY: 0, hasScrolled: false)),
            .none,
            "S1 firstFrame"
        )
        // Trackpad downward swipe -> n=14 appends at 5005px (maxPosY = 3315)
        for t in [0.50, 0.55, 0.60, 0.65] {
            _ = detector.recordWheel(wheel(t, -12.0), queueDrained: true)
        }
        try assertDecision(
            detector.recordFrame(obs(capturedAt: 0.70, processedAt: 0.80, kind: .appended(growthRows: 3315), posY: 3315, maxPosY: 3315)),
            .none,
            "S1 n=14 append"
        )

        // Single trailing wheel tick arrives 7ms after growth (at 0.807)
        let d1 = detector.recordWheel(wheel(0.807, -4.5), queueDrained: true)
        try assertDecision(d1, .none, "S1 single trailing tick 7ms after process must be .none")

        // Even if a single trailing tick arrives after the 0.14s capture grace (at 0.86)
        let d2 = detector.recordWheel(wheel(0.86, -3.5, isGestureEnd: true), queueDrained: true)
        try assertDecision(d2, .none, "S1 single trailing tick after grace must be .none")

        // User pauses 0.6s to reposition fingers while static frames arrive
        for t in [0.95, 1.05, 1.25, 1.45] {
            let d = detector.recordFrame(obs(capturedAt: t, processedAt: t + 0.02, kind: .staticFrame, posY: 3315, maxPosY: 3315))
            try assertDecision(d, .none, "S1 pause static frame at \(t) must stay .none")
        }
        print("  [1] Session 2 premature cutoff regression: PASS")
    }

    // MARK: - 2. Exact Session 1 replay (11:53 rubber-band hang regression)

    static func test2Session1RubberBandHangRegression() throws {
        var detector = ScrollBoundaryDetector()
        _ = detector.recordFrame(obs(capturedAt: 0.0, kind: .firstFrame, posY: 0, maxPosY: 0, hasScrolled: false))

        // Downward scroll bringing canvas to 6202px (maxPosY = 4512)
        for t in [0.80, 0.84, 0.88, 0.92] {
            _ = detector.recordWheel(wheel(t, -14.0), queueDrained: true)
        }
        _ = detector.recordFrame(obs(
            capturedAt: 1.00,
            processedAt: 1.10,
            kind: .appended(growthRows: 600),
            posY: 4512,
            maxPosY: 4512,
            vpH: 1690
        ))

        // 5 consecutive .contained rubber-band frames with zero upward wheel input
        let bouncePositions = [4495, 4499, 4243, 4474, 4473]
        var lastDecision: ScrollBoundaryDecision = .none
        for (idx, posY) in bouncePositions.enumerated() {
            let t = 1.16 + Double(idx) * 0.04
            lastDecision = detector.recordFrame(obs(
                capturedAt: t,
                processedAt: t + 0.05,
                kind: .contained(positionY: posY),
                posY: posY,
                maxPosY: 4512,
                vpH: 1690,
                queueDrained: idx == bouncePositions.count - 1
            ))
            try assertTrue(detector.isSuppressingContainedHUD, "S2 HUD must suppress .contained during bounce frame \(idx)")
        }

        // Immediately after frame 5 (processedAt = 1.37), settleDelay (0.28s) hasn't elapsed yet -> .pending
        guard case .pending(let edge, let delay) = lastDecision else {
            throw TestError.failed("S2 expected .pending after bounce frames, got \(lastDecision)")
        }
        try assertTrue(edge == .bottom, "S2 pending edge must be .bottom")
        try assertTrue(delay > 0, "S2 pending delay must be positive")

        // After settleDelay + minElapsedSinceGrowth (1.37 + 0.28 = 1.65) -> .reached(.bottom, .rubberBandBounce)
        let finalDecision = detector.evaluate(at: 1.68, queueDrained: true)
        try assertDecision(finalDecision, .reached(edge: .bottom, reason: .rubberBandBounce), "S2 rubber-band must settle and auto-finish")
        print("  [2] Session 1 rubber-band hang regression: PASS")
    }

    // MARK: - 3. Pipeline backlog causal consistency

    static func test3PipelineBacklogCausalConsistency() throws {
        var detector = ScrollBoundaryDetector()
        _ = detector.recordFrame(obs(capturedAt: 0.0, kind: .firstFrame, posY: 0, maxPosY: 0, vpH: 1200, hasScrolled: false))
        _ = detector.recordWheel(wheel(0.40, -10.0), queueDrained: false)
        _ = detector.recordFrame(obs(capturedAt: 0.50, processedAt: 0.55, kind: .appended(growthRows: 800), posY: 800, maxPosY: 800, vpH: 1200, queueDrained: false))

        // Frame captured at t=0.60 finishes stitching at t=0.90
        _ = detector.recordFrame(obs(capturedAt: 0.60, processedAt: 0.90, kind: .appended(growthRows: 400), posY: 1200, maxPosY: 1200, vpH: 1200, queueDrained: false))

        // Meanwhile wheel events from t=0.70..0.95 arrived while queue is NOT drained
        for t in [0.70, 0.75, 0.80, 0.85, 0.90, 0.95] {
            let d = detector.recordWheel(wheel(t, -6.0), queueDrained: false)
            if case .reached = d {
                throw TestError.failed("S3 must NOT trigger .reached while queueDrained == false at \(t)")
            }
        }

        // Even at t=1.18 with only 1 static frame and queueDrained == false, MUST NOT trigger .reached
        let dStatic = detector.recordFrame(obs(capturedAt: 0.65, processedAt: 1.18, kind: .staticFrame, posY: 1200, maxPosY: 1200, vpH: 1200, queueDrained: false))
        if case .reached = dStatic {
            throw TestError.failed("S3 must NOT trigger .reached before backlog drains")
        }
        let dEval = detector.evaluate(at: 1.18, queueDrained: false)
        if case .reached = dEval {
            throw TestError.failed("S3 evaluate must NOT trigger .reached while queueDrained == false")
        }

        // Then queued frame from t=0.80 finally finishes and appends -> stays .none
        let dGrow = detector.recordFrame(obs(capturedAt: 0.80, processedAt: 1.22, kind: .appended(growthRows: 300), posY: 1500, maxPosY: 1500, vpH: 1200, queueDrained: true))
        try assertDecision(dGrow, .none, "S3 backlog growth frame returns .none")
        print("  [3] Pipeline backlog causal consistency: PASS")
    }

    // MARK: - 4. Trackpad active wall-push at bottom (including overscroll-behavior: none momentum)

    static func test4TrackpadActiveWallPush() throws {
        var detector = ScrollBoundaryDetector()
        _ = detector.recordFrame(obs(capturedAt: 0.0, kind: .firstFrame, posY: 0, maxPosY: 0, vpH: 1200, hasScrolled: false))
        _ = detector.recordWheel(wheel(0.50, -10.0), queueDrained: true)
        _ = detector.recordFrame(obs(capturedAt: 1.00, processedAt: 1.08, kind: .appended(growthRows: 1800), posY: 1800, maxPosY: 1800, vpH: 1200, queueDrained: true))

        // Sustained downward momentum/wheel input after grace (1.15..1.40)
        let pushSamples: [(TimeInterval, Double, Bool)] = [
            (1.15, -5.0, false),
            (1.21, -4.5, true),
            (1.27, -4.0, true),
            (1.33, -3.5, true),
            (1.40, -3.0, true),
        ]
        var lastDecision: ScrollBoundaryDecision = .none
        for (t, dy, mom) in pushSamples {
            lastDecision = detector.recordWheel(wheel(t, dy, isMomentum: mom), queueDrained: true)
        }
        // At 1.40: elapsedCapture = 0.40 < 0.42 -> .pending
        guard case .pending(let edge, _) = lastDecision else {
            throw TestError.failed("S4 expected .pending at t=1.40, got \(lastDecision)")
        }
        try assertTrue(edge == .bottom, "S4 pending edge must be .bottom")

        // Timer fires at 1.45 -> .reached(.bottom, .wallPush)
        let reached = detector.evaluate(at: 1.45, queueDrained: true)
        try assertDecision(reached, .reached(edge: .bottom, reason: .wallPush), "S4 trackpad wallPush must trigger")

        // Also test 60fps non-drained static-frame confirmation path
        var detector60fps = ScrollBoundaryDetector()
        _ = detector60fps.recordFrame(obs(capturedAt: 0.0, kind: .firstFrame, posY: 0, maxPosY: 0, vpH: 1200, hasScrolled: false))
        _ = detector60fps.recordWheel(wheel(0.50, -10.0), queueDrained: false)
        _ = detector60fps.recordFrame(obs(capturedAt: 1.00, processedAt: 1.05, kind: .appended(growthRows: 1800), posY: 1800, maxPosY: 1800, vpH: 1200, queueDrained: false))
        for (t, dy, mom) in pushSamples {
            _ = detector60fps.recordWheel(wheel(t, dy, isMomentum: mom), queueDrained: false)
        }
        _ = detector60fps.recordFrame(obs(capturedAt: 1.28, processedAt: 1.32, kind: .staticFrame, posY: 1800, maxPosY: 1800, vpH: 1200, queueDrained: false))
        let reachedStatic = detector60fps.recordFrame(obs(capturedAt: 1.40, processedAt: 1.45, kind: .staticFrame, posY: 1800, maxPosY: 1800, vpH: 1200, queueDrained: false))
        try assertDecision(reachedStatic, .reached(edge: .bottom, reason: .wallPush), "S4 non-drained 2+ static frames wallPush must trigger")
        print("  [4] Trackpad active wall-push at bottom: PASS")
    }

    // MARK: - 5. Discrete mouse scroll wheel wall-push

    static func test5DiscreteMouseWallPush() throws {
        var detector = ScrollBoundaryDetector()
        _ = detector.recordFrame(obs(capturedAt: 0.0, kind: .firstFrame, posY: 0, maxPosY: 0, vpH: 1000, hasScrolled: false))
        _ = detector.recordWheel(wheel(0.50, -8.0, isDiscreteMouse: true), queueDrained: true)
        _ = detector.recordFrame(obs(capturedAt: 1.00, processedAt: 1.05, kind: .appended(growthRows: 1200), posY: 1200, maxPosY: 1200, vpH: 1000, queueDrained: true))

        // 1 extra downward click after grace -> MUST NOT trigger
        let d1 = detector.recordWheel(wheel(1.18, -5.0, isDiscreteMouse: true), queueDrained: true)
        try assertDecision(d1, .none, "S5 1 discrete click must not trigger")
        try assertDecision(detector.evaluate(at: 1.60, queueDrained: true), .none, "S5 1 discrete click wait must stay .none")

        // 2nd click after grace -> pending, then reached
        let d2 = detector.recordWheel(wheel(1.65, -5.0, isDiscreteMouse: true), queueDrained: true)
        try assertDecision(d2, .reached(edge: .bottom, reason: .wallPush), "S5 2nd discrete click after elapsed must reach")
        print("  [5] Discrete mouse scroll wheel wall-push: PASS")
    }

    // MARK: - 6. Trackpad lift-off reverse micro-jitter (+0.5pt)

    static func test6TrackpadLiftOffMicroJitter() throws {
        var detector = ScrollBoundaryDetector()
        _ = detector.recordFrame(obs(capturedAt: 0.0, kind: .firstFrame, posY: 0, maxPosY: 0, vpH: 1200, hasScrolled: false))

        // Strong downward scroll followed by +0.5pt lift-off reverse micro-jitter before first .appended
        _ = detector.recordWheel(wheel(0.40, -9.0), queueDrained: true)
        _ = detector.recordWheel(wheel(0.45, -7.0), queueDrained: true)
        _ = detector.recordWheel(wheel(0.52, +0.5), queueDrained: true)
        _ = detector.recordFrame(obs(capturedAt: 1.00, processedAt: 1.05, kind: .appended(growthRows: 1200), posY: 1200, maxPosY: 1200, vpH: 1200, queueDrained: true))

        try assertTrue(detector.downSignCalibrated, "S6 downSign must calibrate")
        try assertTrue(detector.downSign == -1.0, "S6 downSign must remain -1 despite +0.5pt lift-off jitter")
        try assertTrue(detector.lastCalibrationVia == "down", "S6 calibration via must be down")

        // Now wall-push with another +0.5pt reverse micro-jitter interleaved
        _ = detector.recordWheel(wheel(1.16, -4.5), queueDrained: true)
        _ = detector.recordWheel(wheel(1.22, -4.5), queueDrained: true)
        _ = detector.recordWheel(wheel(1.28, +0.5), queueDrained: true)
        _ = detector.recordWheel(wheel(1.30, -4.5), queueDrained: true)
        _ = detector.recordWheel(wheel(1.36, -4.5), queueDrained: true)
        _ = detector.recordWheel(wheel(1.40, +1.0), queueDrained: true)

        let reached = detector.evaluate(at: 1.46, queueDrained: true)
        try assertDecision(reached, .reached(edge: .bottom, reason: .wallPush), "S6 micro-jitter must not cancel bottom wallPush")
        print("  [6] Trackpad lift-off reverse micro-jitter: PASS")
    }

    // MARK: - 7. Bottom-to-top scrolling (wallPush + rubberBandBounce at .top)

    static func test7BottomToTopScrolling() throws {
        // 7a: Top wallPush
        var topWall = ScrollBoundaryDetector()
        _ = topWall.recordFrame(obs(capturedAt: 0.0, kind: .firstFrame, posY: 0, maxPosY: 0, vpH: 1200, hasScrolled: false))
        // Scroll UP (positive rawDeltaY in natural scrolling)
        _ = topWall.recordWheel(wheel(0.40, +10.0), queueDrained: true)
        _ = topWall.recordWheel(wheel(0.45, +12.0), queueDrained: true)
        _ = topWall.recordFrame(obs(capturedAt: 1.00, processedAt: 1.05, kind: .prepended(growthRows: 2400), posY: 0, maxPosY: 2400, vpH: 1200, queueDrained: true))

        try assertTrue(topWall.downSignCalibrated, "S7a downSign must calibrate on prepend")
        try assertTrue(topWall.downSign == -1.0, "S7a downSign must be -1 for natural up scroll")
        try assertTrue(topWall.lastCalibrationVia == "up", "S7a calibration via must be up")

        for (t, dy) in [(1.16, +4.0), (1.22, +5.0), (1.28, +4.5), (1.35, +4.0)] {
            _ = topWall.recordWheel(wheel(t, dy), queueDrained: true)
        }
        let dTopWall = topWall.evaluate(at: 1.46, queueDrained: true)
        try assertDecision(dTopWall, .reached(edge: .top, reason: .wallPush), "S7a top wallPush must trigger")

        // 7b: Top rubberBandBounce
        var topBounce = ScrollBoundaryDetector()
        _ = topBounce.recordFrame(obs(capturedAt: 0.0, kind: .firstFrame, posY: 0, maxPosY: 0, vpH: 1200, hasScrolled: false))
        _ = topBounce.recordWheel(wheel(0.85, +12.0), queueDrained: true)
        _ = topBounce.recordWheel(wheel(0.90, +14.0), queueDrained: true)
        _ = topBounce.recordFrame(obs(capturedAt: 1.00, processedAt: 1.05, kind: .prepended(growthRows: 2400), posY: 0, maxPosY: 2400, vpH: 1200, queueDrained: true))

        for (idx, posY) in [24, 96, 38, 12, 4].enumerated() {
            let t = 1.12 + Double(idx) * 0.04
            _ = topBounce.recordFrame(obs(
                capturedAt: t,
                processedAt: t + 0.04,
                kind: .contained(positionY: posY),
                posY: posY,
                maxPosY: 2400,
                vpH: 1200,
                queueDrained: idx == 4
            ))
        }
        let dTopBounce = topBounce.evaluate(at: 1.65, queueDrained: true)
        try assertDecision(dTopBounce, .reached(edge: .top, reason: .rubberBandBounce), "S7b top rubberBandBounce must trigger")
        print("  [7] Bottom-to-top scrolling (wallPush + rubberBand): PASS")
    }

    // MARK: - 8. Intentional scroll-up mid-page

    static func test8IntentionalScrollUpMidPage() throws {
        var detector = ScrollBoundaryDetector()
        _ = detector.recordFrame(obs(capturedAt: 0.0, kind: .firstFrame, posY: 0, maxPosY: 0, vpH: 1400, hasScrolled: false))
        _ = detector.recordWheel(wheel(0.40, -14.0), queueDrained: true)
        _ = detector.recordFrame(obs(capturedAt: 1.00, processedAt: 1.05, kind: .appended(growthRows: 4000), posY: 4000, maxPosY: 4000, vpH: 1400, queueDrained: true))

        // User intentionally scrolls UP (>= 12pt)
        try assertDecision(detector.recordWheel(wheel(1.20, +10.0), queueDrained: true), .none, "S8 scroll up 1")
        try assertDecision(detector.recordWheel(wheel(1.25, +12.0), queueDrained: true), .none, "S8 scroll up 2")

        for (idx, posY) in [3950, 3850, 3700].enumerated() {
            let t = 1.28 + Double(idx) * 0.05
            let d = detector.recordFrame(obs(
                capturedAt: t,
                processedAt: t + 0.04,
                kind: .contained(positionY: posY),
                posY: posY,
                maxPosY: 4000,
                vpH: 1400,
                queueDrained: true
            ))
            try assertDecision(d, .none, "S8 contained after intentional scroll-up must stay .none")
            try assertTrue(!detector.isSuppressingContainedHUD, "S8 HUD must show .contained when scrolling up intentionally")
        }
        try assertDecision(detector.evaluate(at: 2.00, queueDrained: true), .none, "S8 settle check must stay .none")
        print("  [8] Intentional scroll-up mid-page: PASS")
    }

    // MARK: - 9. Revoke after reaching bottom

    static func test9RevokeAfterReachingBottom() throws {
        // 9a: Revoke on lazy-loaded .appended
        var dAppend = ScrollBoundaryDetector()
        _ = dAppend.recordFrame(obs(capturedAt: 0.0, kind: .firstFrame, posY: 0, maxPosY: 0, vpH: 1200, hasScrolled: false))
        _ = dAppend.recordWheel(wheel(0.40, -10.0), queueDrained: true)
        _ = dAppend.recordFrame(obs(capturedAt: 1.00, processedAt: 1.05, kind: .appended(growthRows: 2000), posY: 2000, maxPosY: 2000, vpH: 1200, queueDrained: true))
        for (t, dy) in [(1.16, -4.5), (1.22, -4.5), (1.28, -4.5), (1.35, -4.5)] {
            _ = dAppend.recordWheel(wheel(t, dy), queueDrained: true)
        }
        try assertDecision(dAppend.evaluate(at: 1.46, queueDrained: true), .reached(edge: .bottom, reason: .wallPush), "S9a reach bottom")

        let revokeAppend = dAppend.recordFrame(obs(capturedAt: 1.50, processedAt: 1.54, kind: .appended(growthRows: 400), posY: 2400, maxPosY: 2400, vpH: 1200, queueDrained: true))
        try assertDecision(revokeAppend, .revoke, "S9a lazy-load append must return .revoke")
        try assertTrue(!dAppend.isSuppressingContainedHUD, "S9a HUD suppression cleared after revoke")

        // 9b: Revoke on intentional opposite wheel scroll
        var dWheel = ScrollBoundaryDetector()
        _ = dWheel.recordFrame(obs(capturedAt: 0.0, kind: .firstFrame, posY: 0, maxPosY: 0, vpH: 1200, hasScrolled: false))
        _ = dWheel.recordWheel(wheel(0.40, -10.0), queueDrained: true)
        _ = dWheel.recordFrame(obs(capturedAt: 1.00, processedAt: 1.05, kind: .appended(growthRows: 2000), posY: 2000, maxPosY: 2000, vpH: 1200, queueDrained: true))
        for (t, dy) in [(1.16, -4.5), (1.22, -4.5), (1.28, -4.5), (1.35, -4.5)] {
            _ = dWheel.recordWheel(wheel(t, dy), queueDrained: true)
        }
        try assertDecision(dWheel.evaluate(at: 1.46, queueDrained: true), .reached(edge: .bottom, reason: .wallPush), "S9b reach bottom")

        let revokeWheel = dWheel.recordWheel(wheel(1.52, +14.0), queueDrained: true)
        try assertDecision(revokeWheel, .revoke, "S9b intentional upward wheel must return .revoke")
        print("  [9] Revoke after reaching bottom: PASS")
    }

    // MARK: - 10. Idle / never scrolled / reading pause

    static func test10IdleNeverScrolledAndReadingPause() throws {
        // 10a: Never scrolled (hasScrolled == false)
        var idle = ScrollBoundaryDetector()
        _ = idle.recordFrame(obs(capturedAt: 0.0, kind: .firstFrame, posY: 0, maxPosY: 0, vpH: 1200, hasScrolled: false))
        for (t, dy) in [(0.30, -5.0), (0.36, -5.0), (0.42, -5.0), (0.50, -5.0)] {
            try assertDecision(idle.recordWheel(wheel(t, dy), queueDrained: true), .none, "S10a never scrolled wheel \(t)")
        }
        try assertDecision(idle.recordFrame(obs(capturedAt: 0.60, kind: .staticFrame, posY: 0, maxPosY: 0, vpH: 1200, hasScrolled: false)), .none, "S10a static frame")
        try assertDecision(idle.evaluate(at: 2.0, queueDrained: true), .none, "S10a never scrolled evaluate")

        // 10b: Scrolled mid-page, paused for 10 seconds
        var midPause = ScrollBoundaryDetector()
        _ = midPause.recordFrame(obs(capturedAt: 0.0, kind: .firstFrame, posY: 0, maxPosY: 0, vpH: 1200, hasScrolled: false))
        _ = midPause.recordWheel(wheel(0.50, -10.0), queueDrained: true)
        _ = midPause.recordFrame(obs(capturedAt: 1.00, processedAt: 1.05, kind: .appended(growthRows: 3000), posY: 3000, maxPosY: 3000, vpH: 1200, queueDrained: true))
        _ = midPause.recordWheel(wheel(1.20, +16.0), queueDrained: true)
        _ = midPause.recordFrame(obs(capturedAt: 1.30, kind: .contained(positionY: 1800), posY: 1800, maxPosY: 3000, vpH: 1200, queueDrained: true))
        for t in stride(from: 2.0, through: 11.0, by: 1.0) {
            try assertDecision(midPause.recordFrame(obs(capturedAt: t, kind: .staticFrame, posY: 1800, maxPosY: 3000, vpH: 1200)), .none, "S10b mid-page pause \(t)")
        }

        // 10c: Scrolled to bottom and stopped with zero post-growth wheel events for 10s
        var bottomPause = ScrollBoundaryDetector()
        _ = bottomPause.recordFrame(obs(capturedAt: 0.0, kind: .firstFrame, posY: 0, maxPosY: 0, vpH: 1200, hasScrolled: false))
        _ = bottomPause.recordWheel(wheel(0.50, -10.0), queueDrained: true)
        _ = bottomPause.recordFrame(obs(capturedAt: 1.00, processedAt: 1.05, kind: .appended(growthRows: 3000), posY: 3000, maxPosY: 3000, vpH: 1200, queueDrained: true))
        for t in stride(from: 2.0, through: 11.0, by: 1.0) {
            try assertDecision(bottomPause.recordFrame(obs(capturedAt: t, kind: .staticFrame, posY: 3000, maxPosY: 3000, vpH: 1200)), .none, "S10c bottom idle pause \(t)")
        }
        print("  [10] Idle / never scrolled / reading pause: PASS")
    }

    // MARK: - 11. Delayed final .appended arriving after post-capture wallPush ended

    static func test11DelayedFinalAppendWithPostCaptureWallPush() throws {
        var detector = ScrollBoundaryDetector()
        _ = detector.recordFrame(obs(capturedAt: 0.0, kind: .firstFrame, posY: 0, maxPosY: 0, vpH: 1600, hasScrolled: false))
        _ = detector.recordWheel(wheel(0.50, -15.0), queueDrained: true)
        _ = detector.recordFrame(obs(capturedAt: 0.60, processedAt: 0.66, kind: .appended(growthRows: 1200), posY: 1200, maxPosY: 1200, vpH: 1600, queueDrained: true))

        // Final growth frame is captured at t=1.00 but delayed in queue until t=1.40;
        // meanwhile user hits bottom and keeps pushing at t=1.16..1.35, then screen goes completely static (0 more frames).
        for (t, dy) in [(1.16, -5.0), (1.22, -6.0), (1.28, -5.0), (1.35, -4.5)] {
            _ = detector.recordWheel(wheel(t, dy), queueDrained: false)
        }

        let afterFinalAppend = detector.recordFrame(obs(
            capturedAt: 1.00,
            processedAt: 1.40,
            kind: .appended(growthRows: 1100),
            posY: 2300,
            maxPosY: 2300,
            vpH: 1600,
            queueDrained: true
        ))
        guard case .pending(edge: .bottom, nextCheckIn: let delay) = afterFinalAppend else {
            throw TestError.failed("S11 delayed final append must return .pending to arm timer, got \(afterFinalAppend)")
        }

        let finalDecision = detector.evaluate(at: 1.40 + delay + 0.01, queueDrained: true)
        try assertDecision(finalDecision, .reached(edge: .bottom, reason: .wallPush), "S11 delayed final append must trigger wallPush after timer")
        print("  [11] Delayed final append + post-capture wallPush: PASS")
    }

    // MARK: - 12. Scrollbar boundary (bottom & top) with zero wall-push scrubbing

    static func test12ScrollbarBoundaryBottomAndTop() throws {
        // 12a: Bottom (0.0 -> 0.4 -> 1.0) with ZERO wall-push wheel events after lifting fingers
        var bottomDetector = ScrollBoundaryDetector()
        _ = bottomDetector.recordFrame(obs(capturedAt: 0.0, kind: .firstFrame, posY: 0, maxPosY: 0, vpH: 1400, hasScrolled: false))
        try assertDecision(
            bottomDetector.recordScrollbar(ScrollScrollbarSample(timestamp: 0.0, normalizedValue: 0.0), queueDrained: true),
            .none,
            "S12a initial scrollbar at 0.0"
        )

        _ = bottomDetector.recordWheel(wheel(0.40, -14.0), queueDrained: true)
        _ = bottomDetector.recordFrame(obs(capturedAt: 0.60, processedAt: 0.65, kind: .appended(growthRows: 1200), posY: 1200, maxPosY: 1200, vpH: 1400, queueDrained: true))
        try assertDecision(
            bottomDetector.recordScrollbar(ScrollScrollbarSample(timestamp: 0.62, normalizedValue: 0.4), queueDrained: true),
            .none,
            "S12a mid-page scrollbar at 0.4"
        )

        // Momentum carries to bottom; zero wheel events after 0.40
        _ = bottomDetector.recordFrame(obs(capturedAt: 1.00, processedAt: 1.06, kind: .appended(growthRows: 1400), posY: 2600, maxPosY: 2600, vpH: 1400, queueDrained: true))
        let pendingBottom = bottomDetector.recordScrollbar(
            ScrollScrollbarSample(timestamp: 1.08, normalizedValue: 1.0),
            queueDrained: true
        )
        guard case .pending(edge: .bottom, nextCheckIn: let bottomDelay) = pendingBottom else {
            throw TestError.failed("S12a expected .pending(.bottom), got \(pendingBottom)")
        }
        try assertTrue(bottomDelay > 0, "S12a pending delay must be positive")
        try assertTrue(bottomDetector.isSuppressingContainedHUD, "S12a HUD must suppress during pending scrollbar boundary")

        let reachedBottom = bottomDetector.evaluate(at: 1.30, queueDrained: true)
        try assertDecision(
            reachedBottom,
            .reached(edge: .bottom, reason: .scrollbarBoundary),
            "S12a bottom scrollbarBoundary must trigger without wall-push"
        )

        // 12b: Top (1.0 -> 0.5 -> 0.0) with ZERO wall-push wheel events after lifting fingers
        var topDetector = ScrollBoundaryDetector()
        _ = topDetector.recordFrame(obs(capturedAt: 0.0, kind: .firstFrame, posY: 0, maxPosY: 0, vpH: 1400, hasScrolled: false))
        _ = topDetector.recordScrollbar(ScrollScrollbarSample(timestamp: 0.0, normalizedValue: 1.0), queueDrained: true)

        _ = topDetector.recordWheel(wheel(0.40, +14.0), queueDrained: true)
        _ = topDetector.recordFrame(obs(capturedAt: 0.60, processedAt: 0.65, kind: .prepended(growthRows: 1400), posY: 0, maxPosY: 1400, vpH: 1400, queueDrained: true))
        try assertDecision(
            topDetector.recordScrollbar(ScrollScrollbarSample(timestamp: 0.62, normalizedValue: 0.5), queueDrained: true),
            .none,
            "S12b mid-page scrollbar at 0.5"
        )

        _ = topDetector.recordFrame(obs(capturedAt: 1.00, processedAt: 1.05, kind: .prepended(growthRows: 1200), posY: 0, maxPosY: 2600, vpH: 1400, queueDrained: true))
        let pendingTop = topDetector.recordScrollbar(
            ScrollScrollbarSample(timestamp: 1.07, normalizedValue: 0.0),
            queueDrained: true
        )
        guard case .pending(edge: .top, nextCheckIn: let topDelay) = pendingTop else {
            throw TestError.failed("S12b expected .pending(.top), got \(pendingTop)")
        }
        try assertTrue(topDelay > 0, "S12b pending delay must be positive")
        try assertTrue(topDetector.isSuppressingContainedHUD, "S12b HUD must suppress during pending top scrollbar boundary")

        let reachedTop = topDetector.evaluate(at: 1.30, queueDrained: true)
        try assertDecision(
            reachedTop,
            .reached(edge: .top, reason: .scrollbarBoundary),
            "S12b top scrollbarBoundary must trigger without wall-push"
        )
        print("  [12] Scrollbar boundary (bottom & top, zero wall-push): PASS")
    }

    // MARK: - 13. Static outer scrollbar no false trigger + lazy-load revoke

    static func test13StaticScrollbarNoFalseTriggerAndLazyLoadRevoke() throws {
        // 13a: Static/unrelated outer scrollbar stuck at 1.0 (range == 0) must NOT false-trigger mid-page
        var staticDetector = ScrollBoundaryDetector()
        _ = staticDetector.recordFrame(obs(capturedAt: 0.0, kind: .firstFrame, posY: 0, maxPosY: 0, vpH: 1400, hasScrolled: false))
        _ = staticDetector.recordScrollbar(ScrollScrollbarSample(timestamp: 0.0, normalizedValue: 1.0), queueDrained: true)
        _ = staticDetector.recordWheel(wheel(0.40, -12.0), queueDrained: true)
        _ = staticDetector.recordFrame(obs(capturedAt: 0.80, processedAt: 0.85, kind: .appended(growthRows: 1000), posY: 1000, maxPosY: 1000, vpH: 1400, queueDrained: true))

        for t in [0.90, 1.15, 1.30] {
            let d = staticDetector.recordScrollbar(ScrollScrollbarSample(timestamp: t, normalizedValue: 1.0), queueDrained: true)
            try assertDecision(d, .none, "S13a static outer scrollbar at \(t) must stay .none")
        }
        try assertDecision(staticDetector.evaluate(at: 2.00, queueDrained: true), .none, "S13a evaluate with range==0 must stay .none")
        try assertTrue(!staticDetector.isSuppressingContainedHUD, "S13a static outer scrollbar must not suppress HUD")

        // 13b: Lazy-load dropping scrollbar from 1.0 back to 0.78 triggers .revoke
        var lazyDetector = ScrollBoundaryDetector()
        _ = lazyDetector.recordFrame(obs(capturedAt: 0.0, kind: .firstFrame, posY: 0, maxPosY: 0, vpH: 1400, hasScrolled: false))
        _ = lazyDetector.recordScrollbar(ScrollScrollbarSample(timestamp: 0.0, normalizedValue: 0.0), queueDrained: true)
        _ = lazyDetector.recordWheel(wheel(0.40, -12.0), queueDrained: true)
        _ = lazyDetector.recordFrame(obs(capturedAt: 0.60, processedAt: 0.65, kind: .appended(growthRows: 1200), posY: 1200, maxPosY: 1200, vpH: 1400, queueDrained: true))
        _ = lazyDetector.recordScrollbar(ScrollScrollbarSample(timestamp: 0.62, normalizedValue: 0.5), queueDrained: true)
        _ = lazyDetector.recordFrame(obs(capturedAt: 1.00, processedAt: 1.05, kind: .appended(growthRows: 1200), posY: 2400, maxPosY: 2400, vpH: 1400, queueDrained: true))
        _ = lazyDetector.recordScrollbar(ScrollScrollbarSample(timestamp: 1.07, normalizedValue: 1.0), queueDrained: true)

        try assertDecision(
            lazyDetector.evaluate(at: 1.32, queueDrained: true),
            .reached(edge: .bottom, reason: .scrollbarBoundary),
            "S13b reach bottom via scrollbar"
        )
        try assertTrue(lazyDetector.isSuppressingContainedHUD, "S13b HUD suppressed at bottom")

        let revokeDecision = lazyDetector.recordScrollbar(
            ScrollScrollbarSample(timestamp: 1.45, normalizedValue: 0.78),
            queueDrained: true
        )
        try assertDecision(revokeDecision, .revoke, "S13b lazy-load dropping scrollbar to 0.78 must return .revoke")
        try assertTrue(!lazyDetector.isSuppressingContainedHUD, "S13b HUD suppression cleared after revoke")

        let diag = lazyDetector.diagnosticFields(at: 1.45)
        try assertTrue(diag["sbVal"] == "0.780", "S13b diagnosticFields sbVal expected 0.780, got \(diag["sbVal"] ?? "nil")")
        try assertTrue(diag["sbRange"] == "1.000", "S13b diagnosticFields sbRange expected 1.000, got \(diag["sbRange"] ?? "nil")")
        print("  [13] Static outer scrollbar guard & lazy-load revoke: PASS")
    }
}
