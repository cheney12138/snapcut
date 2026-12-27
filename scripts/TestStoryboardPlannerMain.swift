import CoreGraphics
import Foundation

/// 分镜抽帧规划、自适应网格、遥测 Sidecar 与纯文本事件日志的纯 Core 验证入口。
/// 由 `scripts/test-storyboard-planner.sh` 在 Release (-O) + Debug (-Onone) 双口径下以 Swift 6 编译运行。
@main
struct TestStoryboardPlannerMain {
    static func main() {
        do {
            try test1AnchorsAndTrimRangeFiltering()
            try test2ClickAndShortcutInjection()
            try test3VisualPeakPriorityOverLowNoise()
            try test4NMSDeduplication()
            try test5StaticVideoUniformFallback()
            try test6AdaptiveGridLayoutsAndConstraints()
            try test7TelemetryCodableAndTimelineSummary()
            try test8DoubleClickAndDragCodableAndLegacyCompat()
            try test9TelemetryNormalizerDoubleClickFolding()
            try test10DoubleClickAndDragStoryboardPlanning()
            print("[TestStoryboardPlanner] ALL PASS ✅")
        } catch {
            print("[TestStoryboardPlanner] FAILED ❌: \(error)")
            exit(1)
        }
    }

    // MARK: - 场景 1：首尾锚点必保与 trimRange 区间过滤

    static func test1AnchorsAndTrimRangeFiltering() throws {
        print("[TestStoryboardPlanner] 场景1: 首尾锚点必保与 trimRange 区间过滤")

        let range = VideoTrimRange(start: 2.0, end: 5.0, totalDuration: 8.0)
        let events: [RecordingTelemetryEvent] = [
            // 区间前事件（必须被过滤）
            RecordingTelemetryEvent(timestamp: 1.2, kind: .leftClick, normalizedX: 0.1, normalizedY: 0.1),
            RecordingTelemetryEvent(timestamp: 1.9, kind: .shortcut, keyLabel: "⌘K"),
            // 区间内事件
            RecordingTelemetryEvent(timestamp: 3.5, kind: .leftClick, normalizedX: 0.5, normalizedY: 0.5),
            // 区间后事件（必须被过滤）
            RecordingTelemetryEvent(timestamp: 5.5, kind: .rightClick, normalizedX: 0.9, normalizedY: 0.9),
            RecordingTelemetryEvent(timestamp: 6.2, kind: .shortcut, keyLabel: "⌘W"),
        ]
        let deltas: [VideoFrameDeltaSample] = [
            VideoFrameDeltaSample(timestamp: 0.8, deltaScore: 0.95),
            VideoFrameDeltaSample(timestamp: 2.8, deltaScore: 0.42),
            VideoFrameDeltaSample(timestamp: 7.1, deltaScore: 0.99),
        ]

        let result = StoryboardPlanner.planFrames(
            range: range,
            maxFrames: 6,
            events: events,
            deltaSamples: deltas
        )

        try expectTrue(result.hadVisualMotion, "区间内有点击与变化，hadVisualMotion 应为 true")
        try expectEqual(result.frames.count, 6, "应产满 6 帧")
        try expectEqual(result.frames.first?.reason, .start, "首帧必为 .start")
        try expectApprox(result.frames.first?.timestamp ?? -1, 2.0, "首帧时间戳为 range.start")
        try expectEqual(result.frames.last?.reason, .end, "末帧必为 .end")
        try expectApprox(result.frames.last?.timestamp ?? -1, 4.98, "末帧时间戳为 end - 0.02")

        for frame in result.frames {
            try expectTrue(frame.timestamp >= range.start && frame.timestamp <= range.end, "所有帧必须落在 trimRange 内")
            try expectTrue(!frame.label.contains("⌘K") && !frame.label.contains("⌘W"), "区间外快捷键绝不能混入")
        }

        // 严格递增 1-based 编号与时间升序
        for idx in result.frames.indices {
            try expectEqual(result.frames[idx].index, idx + 1, "1-based index 连续")
            if idx > 0 {
                try expectTrue(result.frames[idx].timestamp >= result.frames[idx - 1].timestamp, "时间戳升序")
            }
        }

        // 极短视频（< 0.05s）直接返回 1 帧 .start
        let tinyRange = VideoTrimRange(start: 0, end: 0.03, totalDuration: 0.03)
        let tiny = StoryboardPlanner.planFrames(
            range: tinyRange,
            maxFrames: 6,
            events: [RecordingTelemetryEvent(timestamp: 0.01, kind: .leftClick, normalizedX: 0.3, normalizedY: 0.4)],
            deltaSamples: []
        )
        try expectEqual(tiny.frames.count, 1, "极短视频直接返回 1 帧")
        try expectEqual(tiny.frames[0].reason, .start, "极短视频唯一帧为 .start")
        try expectTrue(tiny.hadVisualMotion, "极短视频区间内有事件时 hadVisualMotion 为 true")
    }

    // MARK: - 场景 2：点击前后与快捷键注入及坐标透传

    static func test2ClickAndShortcutInjection() throws {
        print("[TestStoryboardPlanner] 场景2: 点击前后 (t-0.08 / t+0.12 / t+0.35) 与快捷键注入及坐标透传")

        let range = VideoTrimRange.full(duration: 3.0)
        let events: [RecordingTelemetryEvent] = [
            RecordingTelemetryEvent(timestamp: 1.0, kind: .leftClick, normalizedX: 0.41, normalizedY: 0.22),
            RecordingTelemetryEvent(timestamp: 2.2, kind: .shortcut, keyLabel: "⌘S"),
        ]

        let result = StoryboardPlanner.planFrames(
            range: range,
            maxFrames: 8,
            events: events,
            deltaSamples: []
        )

        try expectTrue(result.hadVisualMotion, "存在交互事件时 hadVisualMotion 为 true")

        let before = result.frames.first { $0.reason == .beforeClick }
        try expectTrue(before != nil, "应包含 .beforeClick (t - 0.08)")
        try expectApprox(before?.timestamp ?? -1, 0.92, "beforeClick 时间 = t - 0.08")
        try expectApprox(Double(before?.clickNormalizedPoint?.x ?? -1), 0.41, "beforeClick 透传 nx")
        try expectApprox(Double(before?.clickNormalizedPoint?.y ?? -1), 0.22, "beforeClick 透传 ny")

        let afterFrames = result.frames.filter { $0.reason == .afterClick }
        try expectEqual(afterFrames.count, 2, "预算充足且满足 minGap 时应包含 t+0.12 与 t+0.35 两个 afterClick")
        try expectApprox(afterFrames[0].timestamp, 1.12, "首个 afterClick = t + 0.12")
        try expectApprox(Double(afterFrames[0].clickNormalizedPoint?.x ?? -1), 0.41, "t+0.12 透传 nx")
        try expectApprox(Double(afterFrames[0].clickNormalizedPoint?.y ?? -1), 0.22, "t+0.12 透传 ny")
        try expectApprox(afterFrames[1].timestamp, 1.35, "次个 afterClick = t + 0.35（落定态）")
        try expectTrue(afterFrames[1].clickNormalizedPoint == nil, "落定态不强行带准星坐标")

        let shortcutFrame = result.frames.first { $0.reason == .shortcut }
        try expectTrue(shortcutFrame != nil, "应包含 .shortcut 帧")
        try expectApprox(shortcutFrame?.timestamp ?? -1, 2.2, "shortcut 时间戳一致")
        try expectTrue(shortcutFrame?.label.contains("⌘S") == true, "shortcut label 保留 keyLabel")
        try expectTrue(shortcutFrame?.clickNormalizedPoint == nil, "shortcut 无点击坐标")
    }

    // MARK: - 场景 3：闪屏视觉突变峰值捕获（高 Δ 峰值击败低 Δ 噪声）

    static func test3VisualPeakPriorityOverLowNoise() throws {
        print("[TestStoryboardPlanner] 场景3: 闪屏视觉突变峰值捕获")

        let range = VideoTrimRange.full(duration: 10.0)
        let deltas: [VideoFrameDeltaSample] = [
            VideoFrameDeltaSample(timestamp: 1.0, deltaScore: 0.005), // 低于阈值
            VideoFrameDeltaSample(timestamp: 1.5, deltaScore: 0.03),  // 低噪声局部峰值
            VideoFrameDeltaSample(timestamp: 2.0, deltaScore: 0.01),
            VideoFrameDeltaSample(timestamp: 3.5, deltaScore: 0.04),  // 低噪声局部峰值
            VideoFrameDeltaSample(timestamp: 4.0, deltaScore: 0.01),
            VideoFrameDeltaSample(timestamp: 5.5, deltaScore: 0.05),  // 低噪声局部峰值
            VideoFrameDeltaSample(timestamp: 6.0, deltaScore: 0.01),
            VideoFrameDeltaSample(timestamp: 7.5, deltaScore: 0.62),  // 剧烈闪屏峰值
            VideoFrameDeltaSample(timestamp: 8.0, deltaScore: 0.02),
        ]

        // 预算仅 3 帧：start + end + 1 个名额，高 Δ 峰值必须击败所有低 Δ 噪声
        let result = StoryboardPlanner.planFrames(
            range: range,
            maxFrames: 3,
            events: [],
            deltaSamples: deltas
        )

        try expectEqual(result.frames.count, 3, "预算 3 帧")
        let peak = result.frames[1]
        try expectEqual(peak.reason, .visualPeak, "中间帧应为 .visualPeak")
        try expectApprox(peak.timestamp, 7.5, "剧烈闪屏 7.5s 必须击败低 Δ 噪声")
        try expectEqual(peak.deltaPercent, 62, "deltaPercent 应四舍五入为 62")
        try expectTrue(peak.label.contains("变化 Δ62%"), "label 包含 Δ62%")
    }

    // MARK: - 场景 4：NMS 去重防堆叠

    static func test4NMSDeduplication() throws {
        print("[TestStoryboardPlanner] 场景4: NMS 去重防堆叠")

        let range = VideoTrimRange.full(duration: 9.0)
        // maxFrames = 6 -> minGap = max(0.06, 9.0 / 18.0) = 0.50s
        // 在 3.00s 与 3.10s 连续两次点击，后者的候选大多落在前者 0.50s 半径内，应被 NMS 去重
        let events: [RecordingTelemetryEvent] = [
            RecordingTelemetryEvent(timestamp: 3.00, kind: .leftClick, normalizedX: 0.2, normalizedY: 0.3),
            RecordingTelemetryEvent(timestamp: 3.10, kind: .leftClick, normalizedX: 0.8, normalizedY: 0.7),
        ]
        // 同时在 3.05s 有个中等视觉峰值（权重 0.78+0.10=0.88 < 0.95 afterClick），也应被 3.12s 的 afterClick 抑制
        let deltas: [VideoFrameDeltaSample] = [
            VideoFrameDeltaSample(timestamp: 2.9, deltaScore: 0.01),
            VideoFrameDeltaSample(timestamp: 3.05, deltaScore: 0.10),
            VideoFrameDeltaSample(timestamp: 3.2, deltaScore: 0.01),
        ]

        let result = StoryboardPlanner.planFrames(
            range: range,
            maxFrames: 6,
            events: events,
            deltaSamples: deltas
        )

        let minGap = max(0.06, 9.0 / Double(6 * 3)) // 0.50s
        let nonFallback = result.frames.filter { $0.reason != .uniformFallback && $0.reason != .start && $0.reason != .end }
        for i in 0..<nonFallback.count {
            for j in (i + 1)..<nonFallback.count {
                let diff = abs(nonFallback[j].timestamp - nonFallback[i].timestamp)
                try expectTrue(diff >= minGap - 0.0001, "NMS 后候选间距应 >= minGap (\(minGap)s)，实际 \(diff)s")
            }
        }
        try expectEqual(result.frames.count, 6, "NMS 后余下预算由均匀采样补齐至 6 帧")
        try expectTrue(result.frames.contains { $0.reason == .uniformFallback }, "应有 .uniformFallback 填补空段")
    }

    // MARK: - 场景 5：静止无变化视频均匀兜底

    static func test5StaticVideoUniformFallback() throws {
        print("[TestStoryboardPlanner] 场景5: 静止无变化视频均匀兜底")

        let range = VideoTrimRange.full(duration: 6.0)
        // 仅含低于 0.015 阈值的微弱噪声
        let deltas: [VideoFrameDeltaSample] = [
            VideoFrameDeltaSample(timestamp: 1.0, deltaScore: 0.002),
            VideoFrameDeltaSample(timestamp: 3.0, deltaScore: 0.014),
            VideoFrameDeltaSample(timestamp: 5.0, deltaScore: 0.001),
        ]

        let result = StoryboardPlanner.planFrames(
            range: range,
            maxFrames: 6,
            events: [],
            deltaSamples: deltas
        )

        try expectEqual(result.hadVisualMotion, false, "无事件且峰值 < 0.015 时 hadVisualMotion 为 false")
        try expectEqual(result.frames.count, 6, "静止视频仍应均匀产出 6 帧")
        try expectEqual(result.frames.first?.reason, .start, "首帧为 .start")
        try expectEqual(result.frames.last?.reason, .end, "末帧为 .end")
        let fallbacks = result.frames.filter { $0.reason == .uniformFallback }
        try expectEqual(fallbacks.count, 4, "中间 4 帧均为 .uniformFallback")
    }

    // MARK: - 场景 6：横屏 / 竖屏 / 超宽屏自适应网格布局

    static func test6AdaptiveGridLayoutsAndConstraints() throws {
        print("[TestStoryboardPlanner] 场景6: 横屏 / 竖屏 / 超宽屏自适应网格与严格尺寸上限")

        let cases: [(name: String, w: Int, h: Int, expectedCols: [Int: Int])] = [
            ("横屏 1920x1080", 1920, 1080, [1: 1, 2: 2, 4: 2, 6: 3, 8: 4]),
            ("竖屏 750x1624", 750, 1624, [1: 1, 4: 4, 6: 3, 8: 4]),
            ("超宽屏 2400x400", 2400, 400, [1: 1, 4: 1, 6: 2, 8: 2]),
        ]

        for item in cases {
            for tier in AIImageQualityTier.allCases {
                for count in [1, 2, 4, 6, 8, 12] {
                    let layout = StoryboardPlanner.layoutGrid(
                        framePixelWidth: item.w,
                        framePixelHeight: item.h,
                        frameCount: count,
                        tier: tier
                    )
                    try expectEqual(layout.gap, 8, "\(item.name) gap = 8")
                    try expectEqual(layout.headerHeight, 28, "\(item.name) headerHeight = 28")
                    try expectTrue(layout.columns * layout.rows >= count, "\(item.name) 格数 >= \(count)")
                    try expectTrue(layout.cellImageWidth <= item.w && layout.cellImageHeight <= item.h, "\(item.name) 单格绝不放大")
                    try expectTrue(layout.cellImageWidth >= 1 && layout.cellImageHeight >= 1, "\(item.name) 单格至少 1px")
                    try expectTrue(layout.totalWidth <= tier.maxLongEdge, "\(item.name) \(tier) totalWidth <= maxLongEdge")
                    try expectTrue(layout.totalHeight <= tier.maxLongEdge, "\(item.name) \(tier) totalHeight <= maxLongEdge")
                    try expectTrue(
                        layout.totalWidth * layout.totalHeight <= tier.maxTotalPixels,
                        "\(item.name) \(tier) totalPixels (\(layout.totalWidth * layout.totalHeight)) <= \(tier.maxTotalPixels)"
                    )

                    if let expectedCol = item.expectedCols[count] {
                        try expectEqual(layout.columns, expectedCol, "\(item.name) \(count) 帧列数")
                    }
                }
            }
        }

        // 小图输入不放大（300x200, 1 帧）
        let smallLayout = StoryboardPlanner.layoutGrid(
            framePixelWidth: 300,
            framePixelHeight: 200,
            frameCount: 1,
            tier: .standard
        )
        try expectEqual(smallLayout.cellImageWidth, 300, "小图单格宽度不放大")
        try expectEqual(smallLayout.cellImageHeight, 200, "小图单格高度不放大")
    }

    // MARK: - 场景 7：RecordingTelemetryFile Codable 兼容与 renderTimelineSummary

    static func test7TelemetryCodableAndTimelineSummary() throws {
        print("[TestStoryboardPlanner] 场景7: RecordingTelemetryFile Codable 往返/缺键兼容与时间轴摘要")

        let file = RecordingTelemetryFile(
            schemaVersion: 1,
            duration: 4.5,
            events: [
                RecordingTelemetryEvent(timestamp: 0.82, kind: .leftClick, normalizedX: 0.41, normalizedY: 0.22),
                RecordingTelemetryEvent(timestamp: 1.50, kind: .rightClick, normalizedX: 0.75, normalizedY: 0.64),
                RecordingTelemetryEvent(timestamp: 2.30, kind: .shortcut, keyLabel: "⌘S"),
            ]
        )

        let encoded = try JSONEncoder().encode(file)
        let decoded = try JSONDecoder().decode(RecordingTelemetryFile.self, from: encoded)
        try expectEqual(decoded, file, "RecordingTelemetryFile Codable 往返一致")

        // 缺键 JSON 兼容（空对象与部分字段缺失）
        let emptyJSON = Data("{}".utf8)
        let decodedEmpty = try JSONDecoder().decode(RecordingTelemetryFile.self, from: emptyJSON)
        try expectEqual(decodedEmpty.schemaVersion, 1, "缺 schemaVersion 回落 1")
        try expectApprox(decodedEmpty.duration, 0, "缺 duration 回落 0")
        try expectEqual(decodedEmpty.events, [], "缺 events 回落空数组")

        let partialJSON = Data(#"{"duration": 12.5}"#.utf8)
        let decodedPartial = try JSONDecoder().decode(RecordingTelemetryFile.self, from: partialJSON)
        try expectEqual(decodedPartial.schemaVersion, 1, "部分缺键 schemaVersion 回落 1")
        try expectApprox(decodedPartial.duration, 12.5, "保留 duration")
        try expectEqual(decodedPartial.events, [], "缺 events 回落空数组")

        // renderTimelineSummary 文本格式检查
        let frames: [StoryboardFramePlan] = [
            StoryboardFramePlan(index: 1, timestamp: 1.0, reason: .start, label: "#1 · 0.00s · 起始"),
            StoryboardFramePlan(
                index: 2,
                timestamp: 1.82,
                reason: .afterClick,
                label: "#2 · 0.82s · 点击响应",
                clickNormalizedPoint: CGPoint(x: 0.41, y: 0.22)
            ),
            StoryboardFramePlan(index: 3, timestamp: 2.10, reason: .shortcut, label: "#3 · 1.10s · ⌘S"),
            StoryboardFramePlan(index: 4, timestamp: 2.50, reason: .visualPeak, label: "#4 · 1.50s · 变化 Δ38%", deltaPercent: 38),
            StoryboardFramePlan(index: 5, timestamp: 4.98, reason: .end, label: "#5 · 3.98s · 终态"),
        ]

        let summaryWithApp = StoryboardPlanner.renderTimelineSummary(
            duration: 4.0,
            sourceApp: "Xcode",
            frames: frames
        )
        let expectedWithApp = [
            "[Snapcut AI 分镜 · 4.0s · 5 帧 · Xcode]",
            "#1 0.00s 起始",
            "#2 0.82s 点击响应 (nx=0.41, ny=0.22)",
            "#3 1.10s ⌘S",
            "#4 1.50s 变化 Δ38%",
            "#5 3.98s 终态",
        ].joined(separator: "\n")
        try expectEqual(summaryWithApp, expectedWithApp, "带 sourceApp 的时间轴摘要格式精确匹配")

        let summaryNoApp = StoryboardPlanner.renderTimelineSummary(
            duration: 4.0,
            sourceApp: nil,
            frames: frames
        )
        try expectTrue(summaryNoApp.hasPrefix("[Snapcut AI 分镜 · 4.0s · 5 帧]\n"), "无 sourceApp 时不附加多余分隔符")
    }

    // MARK: - 场景 8：doubleClick & drag 编解码与旧版 JSON 向后兼容

    static func test8DoubleClickAndDragCodableAndLegacyCompat() throws {
        print("[TestStoryboardPlanner] 场景8: doubleClick / drag 编解码与旧版 Sidecar JSON 兼容")

        let file = RecordingTelemetryFile(
            schemaVersion: 2,
            duration: 15.0,
            events: [
                RecordingTelemetryEvent(timestamp: 1.24, kind: .leftClick, normalizedX: 0.45, normalizedY: 0.32),
                RecordingTelemetryEvent(timestamp: 3.10, kind: .doubleClick, normalizedX: 0.48, normalizedY: 0.12),
                RecordingTelemetryEvent(
                    timestamp: 4.10,
                    kind: .drag,
                    normalizedX: 0.50,
                    normalizedY: 0.08,
                    keyLabel: nil,
                    endNormalizedX: 0.52,
                    endNormalizedY: 0.55,
                    durationSeconds: 0.62
                ),
                RecordingTelemetryEvent(timestamp: 6.10, kind: .shortcut, keyLabel: "⌘S"),
            ]
        )

        let data = try JSONEncoder().encode(file)
        let decoded = try JSONDecoder().decode(RecordingTelemetryFile.self, from: data)
        try expectEqual(decoded, file, "含 doubleClick/drag 的 Sidecar Codable 往返一致")
        try expectTrue(decoded.events[0].isPointerInteraction, "leftClick isPointerInteraction")
        try expectTrue(decoded.events[1].isPointerInteraction, "doubleClick isPointerInteraction")
        try expectTrue(decoded.events[2].isPointerInteraction, "drag isPointerInteraction")
        try expectTrue(!decoded.events[3].isPointerInteraction, "shortcut 非指针交互")

        // 越界 / NaN 坐标钳位校验
        let clampedEvent = RecordingTelemetryEvent(
            timestamp: 1.0,
            kind: .drag,
            normalizedX: -0.2,
            normalizedY: 1.3,
            endNormalizedX: 1.5,
            endNormalizedY: .nan,
            durationSeconds: 0.4
        )
        try expectEqual(clampedEvent.startNormalizedPoint, CGPoint(x: 0.0, y: 1.0), "startNormalizedPoint 钳位")
        try expectTrue(clampedEvent.endNormalizedPoint == nil, "含 NaN 的 endNormalizedPoint 返回 nil")

        // 旧版 JSON（不含 endNormalizedX/Y/durationSeconds）解码 100% 兼容
        let legacyJSON = Data("""
        {
          "schemaVersion": 1,
          "duration": 5.0,
          "events": [
            {"timestamp": 0.5, "kind": "leftClick", "normalizedX": 0.25, "normalizedY": 0.75},
            {"timestamp": 1.2, "kind": "shortcut", "keyLabel": "⌘K"}
          ]
        }
        """.utf8)
        let legacy = try JSONDecoder().decode(RecordingTelemetryFile.self, from: legacyJSON)
        try expectEqual(legacy.events.count, 2, "旧版 JSON 解码事件数")
        try expectTrue(legacy.events[0].endNormalizedX == nil && legacy.events[0].endNormalizedY == nil && legacy.events[0].durationSeconds == nil, "旧版 JSON 新增字段默认 nil")
    }

    // MARK: - 场景 9：RecordingTelemetryNormalizer 自动折叠旧双击且不误合并

    static func test9TelemetryNormalizerDoubleClickFolding() throws {
        print("[TestStoryboardPlanner] 场景9: RecordingTelemetryNormalizer 自动识别双击且防误合")

        let events: [RecordingTelemetryEvent] = [
            // 间隔 0.20s，距离 0.01 -> 应合并为 1 条 doubleClick（时间戳取第二次点击 1.20）
            RecordingTelemetryEvent(timestamp: 1.20, kind: .leftClick, normalizedX: 0.51, normalizedY: 0.50),
            RecordingTelemetryEvent(timestamp: 1.00, kind: .leftClick, normalizedX: 0.50, normalizedY: 0.50),
            // 间隔 0.50s > 0.38 -> 不应合并
            RecordingTelemetryEvent(timestamp: 3.00, kind: .leftClick, normalizedX: 0.20, normalizedY: 0.20),
            RecordingTelemetryEvent(timestamp: 3.50, kind: .leftClick, normalizedX: 0.20, normalizedY: 0.20),
            // 间隔 0.15s，但距离 0.10 > 0.025 -> 不应合并
            RecordingTelemetryEvent(timestamp: 5.00, kind: .leftClick, normalizedX: 0.10, normalizedY: 0.10),
            RecordingTelemetryEvent(timestamp: 5.15, kind: .leftClick, normalizedX: 0.20, normalizedY: 0.10),
            // 显式事件保持原样
            RecordingTelemetryEvent(timestamp: 6.00, kind: .doubleClick, normalizedX: 0.30, normalizedY: 0.30),
            RecordingTelemetryEvent(timestamp: 7.00, kind: .drag, normalizedX: 0.40, normalizedY: 0.10, endNormalizedX: 0.40, endNormalizedY: 0.60, durationSeconds: 0.5),
            RecordingTelemetryEvent(timestamp: 8.00, kind: .rightClick, normalizedX: 0.80, normalizedY: 0.80),
            RecordingTelemetryEvent(timestamp: 9.00, kind: .shortcut, keyLabel: "⌘C"),
        ]

        let normalized = RecordingTelemetryNormalizer.normalize(events)
        try expectEqual(normalized.count, 9, "仅第一组相邻同位左键合并为 doubleClick")
        try expectEqual(normalized[0].kind, .doubleClick, "合并类型为 .doubleClick")
        try expectApprox(normalized[0].timestamp, 1.20, "时间戳取第二次点击")
        try expectApprox(normalized[0].normalizedX ?? -1, 0.51, "x 取第二次点击坐标")
        try expectEqual(normalized[1].kind, .leftClick, "超时左键不合并")
        try expectEqual(normalized[2].kind, .leftClick, "超时左键不合并")
        try expectEqual(normalized[3].kind, .leftClick, "远距左键不合并")
        try expectEqual(normalized[4].kind, .leftClick, "远距左键不合并")
        try expectEqual(normalized[5].kind, .doubleClick, "显式 doubleClick 保留")
        try expectEqual(normalized[6].kind, .drag, "显式 drag 保留")
        try expectEqual(normalized[7].kind, .rightClick, "显式 rightClick 保留")
        try expectEqual(normalized[8].kind, .shortcut, "显式 shortcut 保留")
    }

    // MARK: - 场景 10：doubleClick & drag 分镜规划（.event 与 .dense）及摘要格式

    static func test10DoubleClickAndDragStoryboardPlanning() throws {
        print("[TestStoryboardPlanner] 场景10: doubleClick / drag .event 与 .dense 规划及摘要格式")

        let range = VideoTrimRange.full(duration: 8.0)
        // 前两条为旧 Sidecar 连续左键（应在 planFrames 内被自动归一化为 doubleClick）
        let events: [RecordingTelemetryEvent] = [
            RecordingTelemetryEvent(timestamp: 1.50, kind: .leftClick, normalizedX: 0.48, normalizedY: 0.12),
            RecordingTelemetryEvent(timestamp: 1.68, kind: .leftClick, normalizedX: 0.48, normalizedY: 0.12),
            RecordingTelemetryEvent(
                timestamp: 4.10,
                kind: .drag,
                normalizedX: 0.50,
                normalizedY: 0.08,
                endNormalizedX: 0.52,
                endNormalizedY: 0.55,
                durationSeconds: 0.62
            ),
        ]

        let eventPlan = StoryboardPlanner.planFrames(
            range: range,
            maxFrames: 14,
            events: events,
            deltaSamples: [],
            samplingMode: .event
        )
        try expectTrue(eventPlan.hadVisualMotion, "存在 doubleClick/drag 时 hadVisualMotion 为 true")
        let dcFrame = eventPlan.frames.first { $0.reason == .doubleClick }
        try expectTrue(dcFrame != nil, ".event 应包含 .doubleClick 帧")
        try expectEqual(dcFrame?.isDoubleClickMarker, true, "doubleClick 帧标记 isDoubleClickMarker=true")
        let dcBefore = eventPlan.frames.first { $0.reason == .beforeClick && $0.isDoubleClickMarker }
        try expectTrue(dcBefore != nil, "doubleClick 前导帧也应标记 isDoubleClickMarker=true")

        let dragStart = eventPlan.frames.first { $0.reason == .dragStart }
        let dragEnd = eventPlan.frames.first { $0.reason == .dragEnd }
        try expectTrue(dragStart != nil && dragEnd != nil, ".event 应包含 dragStart 与 dragEnd")
        try expectEqual(dragStart?.dragStartNormalizedPoint, CGPoint(x: 0.50, y: 0.08), "dragStart 携带起点")
        try expectEqual(dragStart?.dragEndNormalizedPoint, CGPoint(x: 0.52, y: 0.55), "dragStart 携带终点")
        try expectEqual(dragEnd?.dragStartNormalizedPoint, CGPoint(x: 0.50, y: 0.08), "dragEnd 携带起点")
        try expectEqual(dragEnd?.dragEndNormalizedPoint, CGPoint(x: 0.52, y: 0.55), "dragEnd 携带终点")

        let eventSummary = StoryboardPlanner.renderTimelineSummary(duration: 8.0, sourceApp: "Finder", frames: eventPlan.frames)
        try expectTrue(eventSummary.contains("双击"), "摘要包含双击中文描述")
        try expectTrue(eventSummary.contains("double_click nx=0.48, ny=0.12"), "摘要包含 double_click 标记")
        try expectTrue(eventSummary.contains("拖拽开始") && eventSummary.contains("拖拽结束"), "摘要包含拖拽开始/结束描述")
        try expectTrue(eventSummary.contains("(from=(0.50,0.08)->(0.52,0.55))"), "摘要包含拖拽起终点坐标")

        // .dense 模式区间命中 drag 与双击标记
        let densePlan = StoryboardPlanner.planFrames(
            range: range,
            maxFrames: 16,
            events: events,
            deltaSamples: [],
            samplingMode: .dense
        )
        try expectTrue(
            densePlan.frames.contains { $0.dragStartNormalizedPoint != nil && $0.dragEndNormalizedPoint != nil },
            ".dense 命中拖拽区间应附带起终点"
        )
        try expectTrue(
            densePlan.frames.contains { $0.isDoubleClickMarker && $0.clickNormalizedPoint != nil },
            ".dense 命中双击应标记 isDoubleClickMarker=true"
        )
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

    static func expectTrue(_ condition: Bool, _ label: String) throws {
        guard condition else { throw Failure.message("\(label)：期望 true，实际 false") }
    }

    static func expectEqual<T: Equatable>(_ actual: T, _ expected: T, _ label: String) throws {
        guard actual == expected else {
            throw Failure.message("\(label)：期望 \(expected)，实际 \(actual)")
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
}
