import CoreGraphics
import Foundation

/// 录屏运动体检、双模卡顿检测、自动裁剪 ROI、分镜密采与 MCP 协议扩展纯 Core 验证入口。
/// 由 `scripts/test-recording-motion-diagnostics.sh` 在 Release (-O) + Debug (-Onone) 双口径下以 Swift 6 编译运行。
@main
struct TestRecordingMotionDiagnosticsMain {
    static func main() {
        do {
            try test1CFRStaticFreezeAndNoFalsePositivesOutsideSegments()
            try test2VFRPtsGapAndLowFPSGIFFalsePositiveGuard()
            try test3Smooth60FPSZeroHitches()
            try test4ActiveBBoxPaddingAndRecommendedAutoCropROI()
            try test5FullscreenScrollAndSmallPixelDisableAutoCrop()
            try test6NormalizedCropROIMappingPixelRectAndUnion()
            try test7StoryboardPlannerEventHitchesDenseAndGridLayout()
            try test8RenderSummaryTextCompactAndFrameTable()
            try test9MCPProtocolCropROIAndSamplingModeParsers()
            try test10BaselineVisionTokensAndDiagnosticsCodable()
            try test11EighteenMixedEventsNoTruncation()
            try test12SuggestedCropROIFallbackAndUniformGuard()
            print("[TestRecordingMotionDiagnostics] ALL PASS ✅")
        } catch {
            print("[TestRecordingMotionDiagnostics] FAILED ❌: \(error)")
            exit(1)
        }
    }

    // MARK: - 场景 1：CFR 动画中途 6 帧静止（100ms）精准检出 .staticFrames，段外静止零误报

    static func test1CFRStaticFreezeAndNoFalsePositivesOutsideSegments() throws {
        print("[TestRecordingMotionDiagnostics] 场景1: CFR 6 帧静止检出 .staticFrames，段外静止零误报")

        let dt = 1.0 / 60.0
        let box = NormalizedCropROI(x: 0.2, y: 0.2, width: 0.3, height: 0.3)!
        var samples: [VideoMotionFrameSample] = []

        // 0...19 帧：段前静止（20 帧 = 333ms，不得误报）
        for i in 0..<20 {
            let t = Double(i) * dt
            samples.append(VideoMotionFrameSample(
                timestamp: t,
                dtSeconds: i == 0 ? 0 : dt,
                madScore: 0.0,
                changedRatio: 0.0,
                changedBBox: nil
            ))
        }
        // 20...29 帧：段#1 活跃动画
        for i in 20..<30 {
            let t = Double(i) * dt
            samples.append(VideoMotionFrameSample(
                timestamp: t,
                dtSeconds: dt,
                madScore: 0.04,
                changedRatio: 0.05,
                changedBBox: box
            ))
        }
        // 30...35 帧：段#1 中途 6 帧静止（100ms）
        for i in 30..<36 {
            let t = Double(i) * dt
            samples.append(VideoMotionFrameSample(
                timestamp: t,
                dtSeconds: dt,
                madScore: 0.0002,
                changedRatio: 0.0001,
                changedBBox: nil
            ))
        }
        // 36...45 帧：段#1 恢复动画
        for i in 36..<46 {
            let t = Double(i) * dt
            samples.append(VideoMotionFrameSample(
                timestamp: t,
                dtSeconds: dt,
                madScore: 0.05,
                changedRatio: 0.06,
                changedBBox: box
            ))
        }
        // 46...75 帧：两段间长停顿（30 帧 = 500ms > mergeGap 0.22s，不得误报）
        for i in 46..<76 {
            let t = Double(i) * dt
            samples.append(VideoMotionFrameSample(
                timestamp: t,
                dtSeconds: dt,
                madScore: 0.0,
                changedRatio: 0.0,
                changedBBox: nil
            ))
        }
        // 76...85 帧：段#2 活跃动画
        for i in 76..<86 {
            let t = Double(i) * dt
            samples.append(VideoMotionFrameSample(
                timestamp: t,
                dtSeconds: dt,
                madScore: 0.03,
                changedRatio: 0.04,
                changedBBox: box
            ))
        }
        // 86...105 帧：段后静止（20 帧 = 333ms，不得误报）
        for i in 86..<106 {
            let t = Double(i) * dt
            samples.append(VideoMotionFrameSample(
                timestamp: t,
                dtSeconds: dt,
                madScore: 0.0,
                changedRatio: 0.0,
                changedBBox: nil
            ))
        }

        let diag = RecordingMotionAnalyzer.analyze(
            samples: samples,
            durationSeconds: Double(samples.count - 1) * dt,
            pixelWidth: 1920,
            pixelHeight: 1080,
            nominalFPS: 60,
            actualFrameCount: samples.count
        )

        try expectEqual(diag.isVFR, false, "CFR 均匀间隔 isVFR 应为 false")
        try expectEqual(diag.activeSegments.count, 2, "500ms 停顿应切出 2 个活跃段，100ms 冻结留在段#1 内部")
        try expectEqual(diag.hitches.count, 1, "仅检出段#1 内部 1 处卡顿，段外/段间静止零误报")

        let hitch = diag.hitches[0]
        try expectEqual(hitch.kind, .staticFrames, "卡顿类型为 .staticFrames")
        try expectEqual(hitch.segmentIndex, 1, "属于段 #1")
        try expectEqual(hitch.frameCount, 6, "静止帧数为 6")
        try expectTrue(hitch.stallMs >= 95 && hitch.stallMs <= 105, "100ms 停顿 stallMs=\(hitch.stallMs)")
    }

    // MARK: - 场景 2：VFR 动画中途 110ms 时间戳断档精准检出 .ptsGap，低帧率 GIF 零误报

    static func test2VFRPtsGapAndLowFPSGIFFalsePositiveGuard() throws {
        print("[TestRecordingMotionDiagnostics] 场景2: VFR 110ms 断档检出 .ptsGap 与低帧率 GIF 防误报")

        let box = NormalizedCropROI(x: 0.3, y: 0.3, width: 0.25, height: 0.25)!
        var vfrSamples: [VideoMotionFrameSample] = []
        var t = 0.0
        for i in 0..<20 {
            let dt: Double
            if i == 0 {
                dt = 0.0
            } else if i == 10 {
                dt = 0.110 // 110ms VFR 断档
            } else {
                dt = 1.0 / 60.0
            }
            t += dt
            vfrSamples.append(VideoMotionFrameSample(
                timestamp: t,
                dtSeconds: dt,
                madScore: 0.03,
                changedRatio: 0.04,
                changedBBox: box
            ))
        }

        let vfrDiag = RecordingMotionAnalyzer.analyze(
            samples: vfrSamples,
            durationSeconds: t,
            pixelWidth: 1920,
            pixelHeight: 1080,
            nominalFPS: 60,
            actualFrameCount: vfrSamples.count
        )

        try expectTrue(vfrDiag.isVFR, "110ms 断档应识别为 VFR")
        try expectEqual(vfrDiag.activeSegments.count, 1, "110ms <= 0.22s 合并入同一活跃段")
        try expectEqual(vfrDiag.hitches.count, 1, "应检出 1 处 .ptsGap")
        try expectEqual(vfrDiag.hitches[0].kind, .ptsGap, "卡顿类型为 .ptsGap")
        try expectEqual(vfrDiag.hitches[0].frameCount, 1, "ptsGap frameCount 为 1")
        try expectEqual(vfrDiag.hitches[0].stallMs, 110, "stallMs 精确为 110ms")

        // 15fps 低帧率 GIF（dt ≈ 66.7ms，微抖动 80ms < 2.5 * 66.7ms = 166.7ms）不应误报卡顿
        let gifDt = 1.0 / 15.0
        var gifSamples: [VideoMotionFrameSample] = []
        var gifT = 0.0
        for i in 0..<15 {
            let dt = (i == 0) ? 0.0 : (i == 7 ? 0.080 : gifDt)
            gifT += dt
            gifSamples.append(VideoMotionFrameSample(
                timestamp: gifT,
                dtSeconds: dt,
                madScore: 0.04,
                changedRatio: 0.05,
                changedBBox: box
            ))
        }
        let gifDiag = RecordingMotionAnalyzer.analyze(
            samples: gifSamples,
            durationSeconds: gifT,
            pixelWidth: 800,
            pixelHeight: 600,
            nominalFPS: 15,
            actualFrameCount: gifSamples.count
        )
        try expectEqual(gifDiag.hitches.count, 0, "15fps GIF 正常帧间隔绝不能误报 .ptsGap")
    }

    // MARK: - 场景 3：正常丝滑 60fps 动画零卡顿误报

    static func test3Smooth60FPSZeroHitches() throws {
        print("[TestRecordingMotionDiagnostics] 场景3: 丝滑 60fps 动画零卡顿误报")

        let dt = 1.0 / 60.0
        let box = NormalizedCropROI(x: 0.1, y: 0.1, width: 0.2, height: 0.2)!
        let samples = (0..<60).map { i in
            VideoMotionFrameSample(
                timestamp: Double(i) * dt,
                dtSeconds: i == 0 ? 0 : dt,
                madScore: 0.025,
                changedRatio: 0.03,
                changedBBox: box
            )
        }

        let diag = RecordingMotionAnalyzer.analyze(
            samples: samples,
            durationSeconds: 59.0 * dt,
            pixelWidth: 1920,
            pixelHeight: 1080,
            nominalFPS: 60,
            actualFrameCount: 60
        )

        try expectEqual(diag.isVFR, false, "丝滑 60fps 非 VFR")
        try expectEqual(diag.activeSegments.count, 1, "1 个连续活跃段")
        try expectEqual(diag.hitches.count, 0, "零卡顿")
    }

    // MARK: - 场景 4：Active BBox 聚合 + 10% padding + 面积 <= 0.65 触发 recommendedAutoCropROI

    static func test4ActiveBBoxPaddingAndRecommendedAutoCropROI() throws {
        print("[TestRecordingMotionDiagnostics] 场景4: Active BBox 聚合 + 10% padding + 局部推荐裁剪")

        let boxA = NormalizedCropROI(x: 0.20, y: 0.20, width: 0.20, height: 0.20)!
        let boxB = NormalizedCropROI(x: 0.30, y: 0.25, width: 0.20, height: 0.25)!
        // 并集为 x:0.20..0.50 (w=0.30), y:0.20..0.50 (h=0.30)
        // +10% padding: padX=0.03, padY=0.03 -> x:0.17..0.53 (w=0.36), y:0.17..0.53 (h=0.36), area=0.1296 <= 0.65

        let samples: [VideoMotionFrameSample] = [
            VideoMotionFrameSample(timestamp: 0.0, dtSeconds: 0.0, madScore: 0.03, changedRatio: 0.02, changedBBox: boxA),
            VideoMotionFrameSample(timestamp: 0.1, dtSeconds: 0.1, madScore: 0.04, changedRatio: 0.03, changedBBox: boxB),
            VideoMotionFrameSample(timestamp: 2.0, dtSeconds: 0.1, madScore: 0.04, changedRatio: 0.03, changedBBox: NormalizedCropROI(x: 0.70, y: 0.70, width: 0.15, height: 0.15)!),
        ]

        let diag = RecordingMotionAnalyzer.analyze(
            samples: samples,
            durationSeconds: 2.5,
            pixelWidth: 1920,
            pixelHeight: 1080,
            nominalFPS: 30,
            actualFrameCount: 75
        )

        let globalBBox = try unwrap(diag.activeBBox, "global activeBBox")
        try expectTrue(globalBBox.area <= 0.65, "合并后面积 \(globalBBox.area) <= 0.65")
        try expectEqual(diag.recommendedAutoCropROI, globalBBox, "满足面积与像素门限时触发 recommendedAutoCropROI")
        try expectTrue(diag.staticBackgroundPercent > 0 && diag.staticBackgroundPercent < 100, "静态背景占比合理")

        // 局部时间窗 [0.0, 0.5] 仅包含 boxA ∪ boxB，推荐框应紧贴该局部窗口
        let localROI = try unwrap(
            RecordingMotionAnalyzer.recommendedCropROI(
                in: diag,
                range: VideoTrimRange(start: 0.0, end: 0.5, totalDuration: 2.5)
            ),
            "局部窗口推荐裁剪"
        )
        try expectApprox(localROI.x, 0.17, "localROI.x = 0.20 - 0.03")
        try expectApprox(localROI.y, 0.17, "localROI.y = 0.20 - 0.03")
        try expectApprox(localROI.width, 0.36, "localROI.width = 0.30 + 0.06")
        try expectApprox(localROI.height, 0.36, "localROI.height = 0.30 + 0.06")

        // 空白时间窗 [1.0, 1.5] 无活跃样本，回落全局 recommendedAutoCropROI
        let fallbackROI = RecordingMotionAnalyzer.recommendedCropROI(
            in: diag,
            range: VideoTrimRange(start: 1.0, end: 1.5, totalDuration: 2.5)
        )
        try expectEqual(fallbackROI, diag.recommendedAutoCropROI, "空白窗口回落全局 recommendedAutoCropROI")
    }

    // MARK: - 场景 5：全屏滚动（面积 > 0.65）与过小像素自动关闭 recommendedAutoCropROI

    static func test5FullscreenScrollAndSmallPixelDisableAutoCrop() throws {
        print("[TestRecordingMotionDiagnostics] 场景5: 全屏滚动 (>0.65) 与过小像素 (<120px) 返回 nil")

        let fullScreenBox = NormalizedCropROI(x: 0.05, y: 0.05, width: 0.85, height: 0.85)!
        let scrollSamples = [
            VideoMotionFrameSample(timestamp: 0.0, dtSeconds: 0.0, madScore: 0.20, changedRatio: 0.70, changedBBox: fullScreenBox),
            VideoMotionFrameSample(timestamp: 0.1, dtSeconds: 0.1, madScore: 0.22, changedRatio: 0.72, changedBBox: fullScreenBox),
        ]
        let scrollDiag = RecordingMotionAnalyzer.analyze(
            samples: scrollSamples,
            durationSeconds: 1.0,
            pixelWidth: 1920,
            pixelHeight: 1080,
            nominalFPS: 30,
            actualFrameCount: 30
        )
        try expectTrue(scrollDiag.activeBBox != nil, "全屏滚动仍有 activeBBox")
        try expectOptionalEqual(scrollDiag.recommendedAutoCropROI, nil, "面积 > 0.65 必须返回 nil 防止无效裁剪")

        // 过小像素尺寸：200x200 视频上局部框 0.20x0.20（+0.02 padding -> 0.24 = 48px < 120px）
        let tinyBox = NormalizedCropROI(x: 0.4, y: 0.4, width: 0.2, height: 0.2)!
        let tinySamples = [
            VideoMotionFrameSample(timestamp: 0.0, dtSeconds: 0.0, madScore: 0.05, changedRatio: 0.04, changedBBox: tinyBox),
        ]
        let tinyDiag = RecordingMotionAnalyzer.analyze(
            samples: tinySamples,
            durationSeconds: 1.0,
            pixelWidth: 200,
            pixelHeight: 200,
            nominalFPS: 30,
            actualFrameCount: 30
        )
        try expectOptionalEqual(tinyDiag.recommendedAutoCropROI, nil, "像素宽高 < 120px 返回 nil")
    }

    // MARK: - 场景 6：NormalizedCropROI 坐标重映射、像素矩形与并集

    static func test6NormalizedCropROIMappingPixelRectAndUnion() throws {
        print("[TestRecordingMotionDiagnostics] 场景6: NormalizedCropROI 坐标重映射、像素矩形与并集")

        try expectOptionalEqual(NormalizedCropROI(x: 0, y: 0, width: 0.005, height: 0.5), nil, "过窄 ROI 返回 nil")
        try expectOptionalEqual(NormalizedCropROI(x: .nan, y: 0, width: 0.5, height: 0.5), nil, "NaN ROI 返回 nil")

        let roi = try unwrap(NormalizedCropROI(x: 0.2, y: 0.25, width: 0.4, height: 0.5), "合法 ROI")
        let inside = try unwrap(roi.mapNormalizedPoint(CGPoint(x: 0.4, y: 0.5)), "框内点重映射")
        try expectApprox(Double(inside.x), 0.5, "框中心 x -> 0.5")
        try expectApprox(Double(inside.y), 0.5, "框中心 y -> 0.5")

        try expectOptionalEqual(roi.mapNormalizedPoint(CGPoint(x: 0.19, y: 0.5)), nil, "左越界点返回 nil")
        try expectOptionalEqual(roi.mapNormalizedPoint(CGPoint(x: 0.4, y: 0.76)), nil, "下越界点返回 nil")

        let px = roi.pixelRect(imageWidth: 1000, imageHeight: 800)
        try expectApprox(Double(px.origin.x), 200, "px.x = 200")
        try expectApprox(Double(px.origin.y), 200, "px.y = 200")
        try expectApprox(Double(px.size.width), 400, "px.width = 400")
        try expectApprox(Double(px.size.height), 400, "px.height = 400")

        // 极小 ROI 像素宽高至少 16
        let minROI = try unwrap(NormalizedCropROI(x: 0.99, y: 0.99, width: 0.02, height: 0.02, ), "边界钳制")
        _ = minROI
        let smallROI = try unwrap(NormalizedCropROI(x: 0.0, y: 0.0, width: 0.015, height: 0.015), "最小合法 ROI")
        let smallPx = smallROI.pixelRect(imageWidth: 500, imageHeight: 500)
        try expectTrue(smallPx.width >= 16 && smallPx.height >= 16, "pixelRect 保证宽高 >= 16")

        let u = NormalizedCropROI.union(
            NormalizedCropROI(x: 0.1, y: 0.2, width: 0.2, height: 0.2),
            NormalizedCropROI(x: 0.5, y: 0.4, width: 0.2, height: 0.3)
        )
        let unwrappedU = try unwrap(u, "union 结果")
        try expectApprox(unwrappedU.x, 0.1, "union.x")
        try expectApprox(unwrappedU.y, 0.2, "union.y")
        try expectApprox(unwrappedU.width, 0.6, "union.width")
        try expectApprox(unwrappedU.height, 0.5, "union.height")
    }

    // MARK: - 场景 7：StoryboardPlanner.planFrames (.event 卡顿优先 & .dense 12/16 密采)

    static func test7StoryboardPlannerEventHitchesDenseAndGridLayout() throws {
        print("[TestRecordingMotionDiagnostics] 场景7: StoryboardPlanner .event 卡顿帧优先 + .dense 12/16 帧密采 + 网格校验")

        let range = VideoTrimRange.full(duration: 4.0)
        let hitches = [
            MotionHitchEvent(segmentIndex: 1, start: 1.50, end: 1.61, stallMs: 110, kind: .staticFrames, frameCount: 6),
        ]
        let events = [
            RecordingTelemetryEvent(timestamp: 0.8, kind: .leftClick, normalizedX: 0.3, normalizedY: 0.4),
        ]

        let eventPlan = StoryboardPlanner.planFrames(
            range: range,
            maxFrames: 6,
            events: events,
            deltaSamples: [],
            samplingMode: .event,
            hitches: hitches
        )
        try expectTrue(eventPlan.hadVisualMotion, "存在卡顿/事件时 hadVisualMotion 为 true")
        try expectTrue(eventPlan.frames.contains { $0.reason == .hitchStart }, "优先保留 .hitchStart")
        try expectTrue(eventPlan.frames.contains { $0.reason == .hitchEnd }, "优先保留 .hitchEnd")
        let summary = StoryboardPlanner.renderTimelineSummary(duration: 4.0, sourceApp: "Xcode", frames: eventPlan.frames)
        try expectTrue(summary.contains("卡顿开始") && summary.contains("卡顿恢复"), "timelineSummary 包含卡顿起止中文描述")

        // .dense 模式支持 12 帧与 16 帧均匀密采，且附带最近点击点与 deltaPercent
        let denseSamples = [
            VideoFrameDeltaSample(timestamp: 2.0, deltaScore: 0.25),
        ]
        let dense12 = StoryboardPlanner.planFrames(
            range: range,
            maxFrames: 12,
            events: events,
            deltaSamples: denseSamples,
            samplingMode: .dense
        )
        try expectEqual(dense12.frames.count, 12, ".dense 支持 12 帧")

        let dense16 = StoryboardPlanner.planFrames(
            range: range,
            maxFrames: 20, // 上限应钳制到 16
            events: events,
            deltaSamples: denseSamples,
            samplingMode: .dense
        )
        try expectEqual(dense16.frames.count, 16, ".dense 支持最高 16 帧")
        try expectEqual(dense16.frames.first?.reason, .start, "首帧为 .start")
        try expectEqual(dense16.frames.last?.reason, .end, "末帧为 .end")
        try expectTrue(dense16.frames.contains { $0.clickNormalizedPoint != nil }, ".dense 附带最近点击坐标")
        try expectTrue(dense16.frames.contains { $0.deltaPercent != nil }, ".dense 附带最近 deltaPercent")

        // 网格布局校验 12 / 16 帧在横屏/竖屏/超宽屏都不越限
        for (w, h, expectedCols) in [(1920, 1080, 4), (750, 1624, 4), (2400, 400, 2)] {
            for count in [12, 16] {
                for tier in AIImageQualityTier.allCases {
                    let layout = StoryboardPlanner.layoutGrid(
                        framePixelWidth: w,
                        framePixelHeight: h,
                        frameCount: count,
                        tier: tier
                    )
                    try expectEqual(layout.columns, expectedCols, "\(w)x\(h) \(count)帧列数")
                    try expectTrue(layout.totalWidth <= tier.maxLongEdge, "totalWidth <= maxLongEdge")
                    try expectTrue(layout.totalHeight <= tier.maxLongEdge, "totalHeight <= maxLongEdge")
                    try expectTrue(layout.totalWidth * layout.totalHeight <= tier.maxTotalPixels, "totalPixels <= maxTotalPixels")
                }
            }
        }
    }

    // MARK: - 场景 8：renderSummaryText（不含表 <= 20 行；含表含表头与行数上限）

    static func test8RenderSummaryTextCompactAndFrameTable() throws {
        print("[TestRecordingMotionDiagnostics] 场景8: renderSummaryText 紧凑输出与逐帧表")

        let dt = 1.0 / 60.0
        let box = NormalizedCropROI(x: 0.2, y: 0.2, width: 0.3, height: 0.3)!
        var samples: [VideoMotionFrameSample] = []
        for i in 0..<40 {
            let isFreeze = (i >= 15 && i <= 20)
            samples.append(VideoMotionFrameSample(
                timestamp: Double(i) * dt,
                dtSeconds: i == 0 ? 0 : dt,
                madScore: isFreeze ? 0.0 : 0.04,
                changedRatio: isFreeze ? 0.0 : 0.05,
                changedBBox: isFreeze ? nil : box
            ))
        }
        let diag = RecordingMotionAnalyzer.analyze(
            samples: samples,
            durationSeconds: 39.0 * dt,
            pixelWidth: 1920,
            pixelHeight: 1080,
            nominalFPS: 60,
            actualFrameCount: 40
        )
        let events = [
            RecordingTelemetryEvent(timestamp: 0.15, kind: .leftClick, normalizedX: 0.35, normalizedY: 0.35),
            RecordingTelemetryEvent(timestamp: 0.50, kind: .shortcut, keyLabel: "⌘R"),
        ]
        let range = VideoTrimRange.full(duration: 39.0 * dt)

        let compact = RecordingMotionAnalyzer.renderSummaryText(
            diagnostics: diag,
            range: range,
            events: events,
            sourceApp: "Simulator",
            captureID: "cap-rec-1",
            includeFrameTable: false
        )
        let compactLines = compact.split(separator: "\n", omittingEmptySubsequences: false)
        try expectTrue(compactLines.count <= 20, "无逐帧表输出必须 <= 20 行，实际 \(compactLines.count)")
        try expectTrue(compact.contains("⚠️"), "包含卡顿告警图标")
        try expectTrue(compact.contains("static_frames"), "包含卡顿类型")
        try expectTrue(compact.contains("⌘R"), "包含快捷键事件")
        try expectTrue(compact.contains("auto_crop=true"), "包含下一步裁剪钻取建议")
        try expectTrue(!compact.contains("t_s | dt_ms"), "默认不含逐帧表")

        let withTable = RecordingMotionAnalyzer.renderSummaryText(
            diagnostics: diag,
            range: range,
            events: events,
            sourceApp: "Simulator",
            captureID: "cap-rec-1",
            includeFrameTable: true,
            maxTableRows: 10
        )
        try expectTrue(withTable.contains("t_s | dt_ms | mad% | changed%"), "includeFrameTable=true 包含表头")
        let tableLines = withTable.split(separator: "\n")
        if let headerIdx = tableLines.firstIndex(where: { $0 == "t_s | dt_ms | mad% | changed%" }) {
            let rowCount = tableLines.count - headerIdx - 1
            try expectTrue(rowCount <= 10 && rowCount > 0, "逐帧表行数应受 maxTableRows=10 限制，实际 \(rowCount)")
        } else {
            throw Failure.message("未找到逐帧表表头")
        }
    }

    // MARK: - 场景 9：MCPProtocol.parseOptionalCropROI & parseOptionalSamplingMode & Schema

    static func test9MCPProtocolCropROIAndSamplingModeParsers() throws {
        print("[TestRecordingMotionDiagnostics] 场景9: MCPProtocol 裁剪框/采样模式解析与 Schema")

        // nil / null
        try expectOptionalEqual(try MCPProtocol.parseOptionalCropROI(in: [:]), nil, "缺省返回 nil")
        try expectOptionalEqual(try MCPProtocol.parseOptionalCropROI(in: ["crop_roi": .null]), nil, "null 返回 nil")

        // width / height
        let roiWH = try unwrap(
            try MCPProtocol.parseOptionalCropROI(in: [
                "crop_roi": .object([
                    "x": .double(0.1), "y": .double(0.2), "width": .double(0.5), "height": .double(0.4),
                ])
            ]),
            "width/height 格式"
        )
        try expectApprox(roiWH.width, 0.5, "width 解析")
        try expectApprox(roiWH.height, 0.4, "height 解析")

        // w / h 别名兼容
        let roiShort = try unwrap(
            try MCPProtocol.parseOptionalCropROI(in: [
                "crop_roi": .object([
                    "x": .double(0.2), "y": .double(0.3), "w": .double(0.4), "h": .double(0.3),
                ])
            ]),
            "w/h 简写兼容"
        )
        try expectApprox(roiShort.width, 0.4, "w 别名解析")
        try expectApprox(roiShort.height, 0.3, "h 别名解析")

        // 越界 / 过小报错
        try expectThrowsInvalidValue("crop_roi", "负数 x 报错") {
            _ = try MCPProtocol.parseOptionalCropROI(in: [
                "crop_roi": .object(["x": .double(-0.1), "y": .double(0.1), "width": .double(0.5), "height": .double(0.5)])
            ])
        }
        try expectThrowsInvalidValue("crop_roi", "超出右边界 x+w > 1 报错") {
            _ = try MCPProtocol.parseOptionalCropROI(in: [
                "crop_roi": .object(["x": .double(0.7), "y": .double(0.1), "w": .double(0.5), "h": .double(0.5)])
            ])
        }
        try expectThrowsInvalidValue("crop_roi", "过小 width <= 0.01 报错") {
            _ = try MCPProtocol.parseOptionalCropROI(in: [
                "crop_roi": .object(["x": .double(0.1), "y": .double(0.1), "width": .double(0.01), "height": .double(0.5)])
            ])
        }

        // sampling_mode
        try expectEqual(try MCPProtocol.parseOptionalSamplingMode(in: [:]), .event, "默认 .event")
        try expectEqual(try MCPProtocol.parseOptionalSamplingMode(in: ["sampling_mode": .string(" DENSE ")]), .dense, "dense 解析")
        try expectThrowsInvalidValue("sampling_mode", "非法 sampling_mode 报错") {
            _ = try MCPProtocol.parseOptionalSamplingMode(in: ["sampling_mode": .string("fast")])
        }

        // Schema 检查
        let tools = MCPProtocol.makeToolsListResult().objectValue?["tools"]?.arrayValue ?? []
        let byName = Dictionary(uniqueKeysWithValues: tools.compactMap { item -> (String, [String: MCPJSONValue])? in
            guard let obj = item.objectValue, let name = obj["name"]?.stringValue else { return nil }
            return (name, obj)
        })
        let readProps = try unwrap(byName["read_capture_text"]?["inputSchema"]?.objectValue?["properties"]?.objectValue, "read_capture_text props")
        try expectTrue(readProps["start_sec"] != nil && readProps["end_sec"] != nil && readProps["include_frame_table"] != nil, "read_capture_text 新增录屏诊断参数")

        let sbProps = try unwrap(byName["get_recording_storyboard"]?["inputSchema"]?.objectValue?["properties"]?.objectValue, "storyboard props")
        try expectOptionalEqual(sbProps["max_frames"]?.objectValue?["maximum"]?.intValue, 16, "max_frames 上限提升至 16")
        try expectTrue(sbProps["auto_crop"] != nil && sbProps["crop_roi"] != nil && sbProps["sampling_mode"] != nil, "storyboard 新增钻取参数")
    }

    // MARK: - 场景 10：baselineVisionTokens 保守估算 & Codable 往返/缺键兼容

    static func test10BaselineVisionTokensAndDiagnosticsCodable() throws {
        print("[TestRecordingMotionDiagnostics] 场景10: baselineVisionTokens 保守估算与 Codable 兼容")

        let perFrame = AIExportPolicy.estimateTokens(width: 1920, height: 1080)
        // 0.5s -> ceil=1 -> clamped min 2
        try expectEqual(RecordingMotionAnalyzer.baselineVisionTokens(durationSeconds: 0.5, pixelWidth: 1920, pixelHeight: 1080), 2 * perFrame, "0.5s 保守 2 帧")
        // 5.2s -> ceil=6
        try expectEqual(RecordingMotionAnalyzer.baselineVisionTokens(durationSeconds: 5.2, pixelWidth: 1920, pixelHeight: 1080), 6 * perFrame, "5.2s 保守 6 帧")
        // 25s -> clamped max 12
        try expectEqual(RecordingMotionAnalyzer.baselineVisionTokens(durationSeconds: 25.0, pixelWidth: 1920, pixelHeight: 1080), 12 * perFrame, "25s 保守上限 12 帧")

        let box = NormalizedCropROI(x: 0.1, y: 0.2, width: 0.3, height: 0.3)!
        let diag = RecordingMotionAnalyzer.analyze(
            samples: [
                VideoMotionFrameSample(timestamp: 0.0, dtSeconds: 0.0, madScore: 0.05, changedRatio: 0.04, changedBBox: box),
                VideoMotionFrameSample(timestamp: 0.1, dtSeconds: 0.1, madScore: 0.06, changedRatio: 0.05, changedBBox: box),
            ],
            durationSeconds: 0.5,
            pixelWidth: 1920,
            pixelHeight: 1080,
            nominalFPS: 30,
            actualFrameCount: 15
        )
        let data = try JSONEncoder().encode(diag)
        let decoded = try JSONDecoder().decode(RecordingMotionDiagnostics.self, from: data)
        try expectEqual(decoded, diag, "RecordingMotionDiagnostics Codable 往返一致")
        try expectEqual(decoded.deltaSamples.count, 2, "deltaSamples 便捷转换保留样本数")
        try expectApprox(decoded.deltaSamples[0].deltaScore, 0.05, "deltaScore 取 max(madScore, changedRatio*0.8)")

        let legacyDiag = try JSONDecoder().decode(RecordingMotionDiagnostics.self, from: Data("{}".utf8))
        try expectEqual(legacyDiag.schemaVersion, 1, "缺键 JSON schemaVersion 默认 1")
        try expectEqual(legacyDiag.staticBackgroundPercent, 100, "缺键 JSON staticBackgroundPercent 默认 100")
        try expectEqual(legacyDiag.activeSegments, [], "缺键 JSON activeSegments 默认空")
        try expectOptionalEqual(legacyDiag.motionDensityGrid, nil, "缺键 JSON motionDensityGrid 默认 nil")
        try expectOptionalEqual(legacyDiag.suggestedCropROI, nil, "缺键 JSON suggestedCropROI 默认 nil")
        try expectOptionalEqual(legacyDiag.suggestedCropReason, nil, "缺键 JSON suggestedCropReason 默认 nil")
    }

    // MARK: - 场景 11：18 条混合事件在 renderSummaryText 中 100% 展示无折叠

    static func test11EighteenMixedEventsNoTruncation() throws {
        print("[TestRecordingMotionDiagnostics] 场景11: 18 条混合事件完整展示无早折")

        let box = NormalizedCropROI(x: 0.2, y: 0.2, width: 0.3, height: 0.3)!
        let diag = RecordingMotionAnalyzer.analyze(
            samples: [
                VideoMotionFrameSample(timestamp: 0.0, dtSeconds: 0.0, madScore: 0.04, changedRatio: 0.05, changedBBox: box),
                VideoMotionFrameSample(timestamp: 10.0, dtSeconds: 0.1, madScore: 0.04, changedRatio: 0.05, changedBBox: box),
            ],
            durationSeconds: 15.0,
            pixelWidth: 1920,
            pixelHeight: 1080,
            nominalFPS: 30,
            actualFrameCount: 450
        )

        var events: [RecordingTelemetryEvent] = []
        for i in 0..<14 {
            let t = 0.5 + Double(i) * 0.7
            if i == 3 {
                events.append(RecordingTelemetryEvent(timestamp: t, kind: .rightClick, normalizedX: 0.60, normalizedY: 0.40))
            } else {
                events.append(RecordingTelemetryEvent(timestamp: t, kind: .leftClick, normalizedX: 0.30, normalizedY: 0.25))
            }
        }
        events.append(RecordingTelemetryEvent(timestamp: 11.20, kind: .doubleClick, normalizedX: 0.48, normalizedY: 0.12))
        events.append(RecordingTelemetryEvent(
            timestamp: 12.10,
            kind: .drag,
            normalizedX: 0.50,
            normalizedY: 0.08,
            endNormalizedX: 0.52,
            endNormalizedY: 0.55,
            durationSeconds: 0.62
        ))
        events.append(RecordingTelemetryEvent(timestamp: 13.50, kind: .shortcut, keyLabel: "⌘S"))
        events.append(RecordingTelemetryEvent(timestamp: 14.20, kind: .shortcut, keyLabel: "↩"))
        try expectEqual(events.count, 18, "构造 18 条混合事件")

        let summary = RecordingMotionAnalyzer.renderSummaryText(
            diagnostics: diag,
            range: VideoTrimRange.full(duration: 15.0),
            events: events,
            sourceApp: "Safari",
            captureID: "cap-18ev"
        )
        try expectTrue(summary.contains("交互事件(18):"), "标明 18 条事件")
        try expectTrue(!summary.contains("(+"), "18 条事件不得被折叠")
        try expectTrue(summary.contains("click(0.30,0.25)"), "包含 click 格式")
        try expectTrue(summary.contains("right_click(0.60,0.40)"), "包含 right_click 格式")
        try expectTrue(summary.contains("double_click(0.48,0.12)"), "包含 double_click 格式")
        try expectTrue(summary.contains("drag(0.50,0.08->0.52,0.55, 620ms)"), "包含 drag 起终点与毫秒时长")
        try expectTrue(summary.contains("⌘S") && summary.contains("↩"), "包含全部快捷键")
    }

    // MARK: - 场景 12：suggestedCropROI 密度聚类、交互聚类回落与全屏均匀滚动防误裁

    static func test12SuggestedCropROIFallbackAndUniformGuard() throws {
        print("[TestRecordingMotionDiagnostics] 场景12: suggestedCropROI 密度/点击聚类回落与全屏滚动保护")

        // 1. 大范围鼠标扫屏撑到 ~72% activeBBox（recommendedAutoCropROI == nil），但核心变化集中在 ~25% 区域
        let sweepBox = NormalizedCropROI(x: 0.05, y: 0.05, width: 0.80, height: 0.80)!
        let coreBox = NormalizedCropROI(x: 0.30, y: 0.25, width: 0.25, height: 0.25)!
        var mixedSamples: [VideoMotionFrameSample] = []
        for i in 0..<5 {
            mixedSamples.append(VideoMotionFrameSample(
                timestamp: Double(i) * 0.1,
                dtSeconds: i == 0 ? 0 : 0.1,
                madScore: 0.008,
                changedRatio: 0.012,
                changedBBox: sweepBox
            ))
        }
        for i in 5..<15 {
            mixedSamples.append(VideoMotionFrameSample(
                timestamp: Double(i) * 0.1,
                dtSeconds: 0.1,
                madScore: 0.08,
                changedRatio: 0.14,
                changedBBox: coreBox
            ))
        }
        let mixedDiag = RecordingMotionAnalyzer.analyze(
            samples: mixedSamples,
            durationSeconds: 1.5,
            pixelWidth: 1920,
            pixelHeight: 1080,
            nominalFPS: 30,
            actualFrameCount: 45
        )
        try expectOptionalEqual(mixedDiag.recommendedAutoCropROI, nil, "大范围扫屏 strict recommendedAutoCropROI 仍应为 nil")
        let densityROI = try unwrap(mixedDiag.suggestedCropROI, "密度核心聚类应产出 suggestedCropROI")
        try expectOptionalEqual(mixedDiag.suggestedCropReason, "motion_density_cluster", "来源应为 motion_density_cluster")
        try expectTrue(densityROI.area <= 0.65, "suggestedCropROI 面积 <= 0.65")
        try expectTrue(densityROI.x <= 0.32 && densityROI.x + densityROI.width >= 0.53, "覆盖核心区域水平范围")

        let mixedSummary = RecordingMotionAnalyzer.renderSummaryText(
            diagnostics: mixedDiag,
            range: VideoTrimRange.full(duration: 1.5),
            events: [],
            sourceApp: "Arc",
            captureID: "cap-sweep"
        )
        try expectTrue(mixedSummary.contains("suggested_crop_roi"), "摘要应输出 suggested_crop_roi")
        try expectTrue(mixedSummary.contains("motion_density_cluster"), "摘要应标明聚类来源")
        try expectTrue(mixedSummary.contains("auto_crop=true"), "下一步建议应附带 auto_crop=true")

        // 2. 仅有全屏均匀滚动 + 密集点击群 -> 回落 interaction_cluster
        let fullBox = NormalizedCropROI(x: 0.05, y: 0.05, width: 0.85, height: 0.85)!
        let uniformSamples = [
            VideoMotionFrameSample(timestamp: 0.0, dtSeconds: 0.0, madScore: 0.20, changedRatio: 0.70, changedBBox: fullBox),
            VideoMotionFrameSample(timestamp: 0.2, dtSeconds: 0.2, madScore: 0.20, changedRatio: 0.70, changedBBox: fullBox),
        ]
        let clusterEvents = [
            RecordingTelemetryEvent(timestamp: 0.1, kind: .leftClick, normalizedX: 0.60, normalizedY: 0.20),
            RecordingTelemetryEvent(timestamp: 0.3, kind: .leftClick, normalizedX: 0.65, normalizedY: 0.25),
            RecordingTelemetryEvent(timestamp: 0.5, kind: .leftClick, normalizedX: 0.62, normalizedY: 0.22),
            RecordingTelemetryEvent(timestamp: 0.7, kind: .leftClick, normalizedX: 0.10, normalizedY: 0.90), // 离群点
        ]
        let uniformWithClicks = RecordingMotionAnalyzer.analyze(
            samples: uniformSamples,
            durationSeconds: 1.0,
            pixelWidth: 1920,
            pixelHeight: 1080,
            nominalFPS: 30,
            actualFrameCount: 30,
            events: clusterEvents
        )
        try expectOptionalEqual(uniformWithClicks.recommendedAutoCropROI, nil, "全屏变化 strict 仍为 nil")
        let interactionROI = try unwrap(uniformWithClicks.suggestedCropROI, "有点击群时回落 interaction_cluster")
        try expectOptionalEqual(uniformWithClicks.suggestedCropReason, "interaction_cluster", "来源应为 interaction_cluster")
        try expectTrue(interactionROI.area <= 0.65, "interaction_cluster 面积 <= 0.65")
        try expectTrue(interactionROI.x > 0.35 && interactionROI.y < 0.30, "剔除离群点后应聚焦右上点击群")

        // 3. 真正全屏均匀滚动且无点击 -> 安全返回 nil
        let pureUniform = RecordingMotionAnalyzer.analyze(
            samples: uniformSamples,
            durationSeconds: 1.0,
            pixelWidth: 1920,
            pixelHeight: 1080,
            nominalFPS: 30,
            actualFrameCount: 30,
            motionDensityGrid: Array(repeating: 1.0, count: 256),
            events: []
        )
        try expectOptionalEqual(pureUniform.recommendedAutoCropROI, nil, "纯全屏均匀滚动 strict 为 nil")
        try expectOptionalEqual(pureUniform.suggestedCropROI, nil, "纯全屏均匀滚动无点击 suggested 也必须为 nil")
        try expectOptionalEqual(pureUniform.suggestedCropReason, nil, "纯全屏均匀滚动 reason 为 nil")
    }

    // MARK: - 断言工具

    enum Failure: Error, CustomStringConvertible {
        case message(String)
        var description: String {
            switch self {
            case .message(let text): return text
            }
        }
    }

    static func unwrap<T>(_ value: T?, _ label: String) throws -> T {
        guard let value else { throw Failure.message("\(label)：期望非 nil，实际 nil") }
        return value
    }

    static func expectTrue(_ condition: Bool, _ label: String) throws {
        guard condition else { throw Failure.message("\(label)：期望 true，实际 false") }
    }

    static func expectEqual<T: Equatable>(_ actual: T, _ expected: T, _ label: String) throws {
        guard actual == expected else {
            throw Failure.message("\(label)：期望 \(expected)，实际 \(actual)")
        }
    }

    static func expectOptionalEqual<T: Equatable>(_ actual: T?, _ expected: T?, _ label: String) throws {
        guard actual == expected else {
            throw Failure.message(
                "\(label)：期望 \(expected.map { "\($0)" } ?? "nil")，实际 \(actual.map { "\($0)" } ?? "nil")"
            )
        }
    }

    static func expectApprox(
        _ actual: Double,
        _ expected: Double,
        _ label: String,
        accuracy: Double = 0.0001
    ) throws {
        guard abs(actual - expected) <= accuracy else {
            throw Failure.message("\(label)：期望 \(expected)（±\(accuracy)），实际 \(actual)")
        }
    }

    static func expectThrowsInvalidValue(_ key: String, _ label: String, _ op: () throws -> Void) throws {
        do {
            try op()
            throw Failure.message("\(label)：期望抛出 invalidValue(\(key))，但未抛错")
        } catch let err as MCPParamError {
            guard case .invalidValue(let actualKey, _) = err, actualKey == key else {
                throw Failure.message("\(label)：期望 invalidValue(\(key))，实际 \(err)")
            }
        }
    }
}
