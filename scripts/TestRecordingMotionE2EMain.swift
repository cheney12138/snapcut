@preconcurrency import AVFoundation
import CoreGraphics
import CoreVideo
import Foundation

/// 录屏 MCP 升级 Stage 2 真实 MP4 端到端单测：
/// 使用 AVAssetWriter 合成 60fps 1280x720 2.0s H.264 MP4（含局部运动 + 150ms 卡顿冻结），
/// 端到端验证 NV12 运动扫描、卡顿检测、BBox 自动裁剪、先裁后缩高清拼图及 `.motion.json` 旁路缓存。
@main
enum TestRecordingMotionE2EMain {
    enum Failure: Error, CustomStringConvertible {
        case message(String)
        var description: String {
            switch self {
            case .message(let text): return text
            }
        }
    }

    static func main() async {
        do {
            try await runAll()
            print("[TestRecordingMotionE2E] ALL PASSED ✅")
        } catch {
            fputs("[TestRecordingMotionE2E] FAILED ❌: \(error)\n", stderr)
            exit(1)
        }
    }

    private static func runAll() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("snapcut_motion_e2e_\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let videoURL = tempDir.appendingPathComponent("synthetic_60fps_hitch.mp4", isDirectory: false)
        let historyDir = tempDir.appendingPathComponent("history", isDirectory: true)
        try FileManager.default.createDirectory(at: historyDir, withIntermediateDirectories: true)

        print("[TestRecordingMotionE2E] 1. 合成 60fps 1280x720 2.0s H.264 MP4（右上角卡片移动 + 0.70~0.85s 冻结）...")
        try await synthesizeTestMP4(at: videoURL)

        print("[TestRecordingMotionE2E] 2. 运行 VideoStoryboardGenerator.analyzeMotionDiagnostics...")
        let scanStart = CFAbsoluteTimeGetCurrent()
        let diagnostics = try await VideoStoryboardGenerator.analyzeMotionDiagnostics(sourceURL: videoURL)
        let scanElapsed = CFAbsoluteTimeGetCurrent() - scanStart
        print(String(
            format: "  -> 扫描耗时=%.1fms, 帧数=%d, FPS=%.1f, VFR=%@, 静态背景=%d%%, 活跃段=%d, 卡顿=%d",
            scanElapsed * 1000.0,
            diagnostics.actualFrameCount,
            diagnostics.nominalFPS,
            diagnostics.isVFR ? "true" : "false",
            diagnostics.staticBackgroundPercent,
            diagnostics.activeSegments.count,
            diagnostics.hitches.count
        ))

        try expectTrue(scanElapsed < 2.0, "analyzeMotionDiagnostics 耗时应 < 2s（实际 \(scanElapsed)s）")
        try expectEqual(diagnostics.pixelWidth, 1280, "视频宽度 1280")
        try expectEqual(diagnostics.pixelHeight, 720, "视频高度 720")
        try expectTrue(diagnostics.actualFrameCount >= 115, "60fps 2.0s 应扫描约 120 帧（实际 \(diagnostics.actualFrameCount)）")

        // 验证活跃区间覆含 0.40..1.30s
        try expectTrue(!diagnostics.activeSegments.isEmpty, "应检出至少 1 个活跃运动段")
        let segMinStart = diagnostics.activeSegments.map(\.start).min() ?? 99
        let segMaxEnd = diagnostics.activeSegments.map(\.end).max() ?? 0
        try expectTrue(segMinStart <= 0.46, "活跃段起点应 <= 0.46s（实际 \(segMinStart)）")
        try expectTrue(segMaxEnd >= 1.24, "活跃段终点应 >= 1.24s（实际 \(segMaxEnd)）")

        // 验证卡顿检测（0.70..0.85s，stallMs >= 100）
        try expectTrue(diagnostics.hitches.count >= 1, "应检出至少 1 处卡顿冻结")
        let matchedHitch = diagnostics.hitches.first { hitch in
            hitch.start >= 0.65 && hitch.end <= 0.90 && hitch.stallMs >= 100
        }
        try expectTrue(matchedHitch != nil, "卡顿应落在 0.65..0.90s 内且 stallMs >= 100（实际: \(diagnostics.hitches)）")

        // 验证 Active BBox 锁定右上角区域
        let activeBBox = try unwrap(diagnostics.activeBBox, "activeBBox 非 nil")
        print(String(
            format: "  -> activeBBox=(x=%.3f, y=%.3f, w=%.3f, h=%.3f, area=%.3f)",
            activeBBox.x, activeBBox.y, activeBBox.width, activeBBox.height, activeBBox.area
        ))
        try expectTrue(activeBBox.x >= 0.55, "activeBBox.x >= 0.55（实际 \(activeBBox.x)）")
        try expectTrue(activeBBox.y <= 0.15, "activeBBox.y <= 0.15（实际 \(activeBBox.y)）")
        try expectTrue(activeBBox.area <= 0.55, "activeBBox.area <= 0.55（实际 \(activeBBox.area)）")
        try expectTrue(diagnostics.recommendedAutoCropROI != nil, "recommendedAutoCropROI 应非 nil")

        // 验证先裁后缩 dense 局部放大分镜生成
        print("[TestRecordingMotionE2E] 3. 运行 dense + autoCrop=true + maxFrames=12 分镜生成...")
        let fullRange = VideoTrimRange.full(duration: diagnostics.durationSeconds)
        let clickEvents = [
            RecordingTelemetryEvent(timestamp: 0.50, kind: .leftClick, normalizedX: 0.80, normalizedY: 0.20),
            RecordingTelemetryEvent(timestamp: 1.00, kind: .leftClick, normalizedX: 0.10, normalizedY: 0.85), // 框外点击，应安全忽略
        ]
        let storyboard = try await VideoStoryboardGenerator.generate(
            sourceURL: videoURL,
            range: fullRange,
            maxFrames: 12,
            events: clickEvents,
            precomputedDeltas: nil,
            showClickMarkers: true,
            sourceApp: "E2ETestApp",
            tier: .standard,
            precomputedDiagnostics: nil,
            samplingMode: .dense,
            autoCrop: true,
            cropROI: nil
        )

        let appliedROI = try unwrap(storyboard.appliedCropROI, "appliedCropROI 应非 nil")
        try expectEqual(storyboard.frames.count, 12, "dense 模式 maxFrames=12 应产出 12 帧")
        try expectTrue(storyboard.image.width > 0 && storyboard.image.height > 0, "拼图尺寸应大于 0")

        let cellAspect = Double(storyboard.layout.cellImageWidth) / Double(storyboard.layout.cellImageHeight)
        let roiRect = appliedROI.pixelRect(imageWidth: 1280, imageHeight: 720)
        let roiAspect = Double(roiRect.width) / Double(roiRect.height)
        print(String(
            format: "  -> appliedCropROI=(%.3f,%.3f,%.3f,%.3f), cell=%dx%d (aspect=%.2f, roiAspect=%.2f)",
            appliedROI.x, appliedROI.y, appliedROI.width, appliedROI.height,
            storyboard.layout.cellImageWidth, storyboard.layout.cellImageHeight,
            cellAspect, roiAspect
        ))
        try expectTrue(abs(cellAspect - roiAspect) <= 0.08, "裁剪后单格宽高比应贴近 ROI 宽高比")
        try expectTrue(abs(cellAspect - (16.0 / 9.0)) >= 0.15, "裁剪后单格宽高比应明显区别于整屏 16:9")

        // 验证 .motion.json 旁路缓存写入、命中与原文件修改后自动失效
        print("[TestRecordingMotionE2E] 4. 验证 .motion.json 旁路缓存读写与失效校验...")
        let reader = HistoryDiskReader(historyDirectory: historyDir, socketURL: tempDir.appendingPathComponent("mcp.sock"))
        try expectTrue(reader.loadCachedMotionDiagnostics(for: videoURL) == nil, "未写入前缓存应未命中")
        reader.saveCachedMotionDiagnostics(diagnostics, for: videoURL)
        let cached = try unwrap(reader.loadCachedMotionDiagnostics(for: videoURL), "写入后缓存应命中")
        try expectEqual(cached, diagnostics, "缓存反序列化结果应与原诊断完全一致")

        // 修改文件字节体积触发缓存失效
        let handle = try FileHandle(forUpdating: videoURL)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data([0x00, 0x00]))
        try handle.close()
        try expectTrue(reader.loadCachedMotionDiagnostics(for: videoURL) == nil, "原视频体积变化后缓存应自动失效")

        // 验证首段 16×16 空间密度网格
        let firstGrid = try unwrap(diagnostics.motionDensityGrid, "diagnostics.motionDensityGrid 应非 nil")
        try expectEqual(firstGrid.count, 256, "motionDensityGrid 长度应为 256")
        try expectTrue(firstGrid.contains(where: { $0 > 0 }), "motionDensityGrid 应存在非零桶")

        // 5. 新增场景：大范围鼠标扫过导致 active_bbox > 65% + 密度聚焦裁剪 + 拖拽箭头 & 双击双环落像素验证
        try await runDensityClusterAndGesturesE2E(in: tempDir)
    }

    private static func runDensityClusterAndGesturesE2E(in tempDir: URL) async throws {
        print("[TestRecordingMotionE2E] 5. 合成大范围扫动 + 局部高频卡片 MP4（验证密度聚类兜底裁剪与拖拽/双击绘制）...")
        let videoURL = tempDir.appendingPathComponent("synthetic_sweep_and_gestures.mp4", isDirectory: false)
        try await synthesizeSweepAndCardMP4(at: videoURL)

        let diagnostics = try await VideoStoryboardGenerator.analyzeMotionDiagnostics(sourceURL: videoURL)
        let grid = try unwrap(diagnostics.motionDensityGrid, "扫动场景 motionDensityGrid 应非 nil")
        try expectEqual(grid.count, 256, "扫动场景 motionDensityGrid 应包含 256 格")
        try expectTrue(grid.contains(where: { $0 > 0 }), "扫动场景 motionDensityGrid 应有非零能量")

        let activeBBox = try unwrap(diagnostics.activeBBox, "扫动场景 activeBBox 应非 nil")
        print(String(
            format: "  -> activeBBox=(%.3f,%.3f,%.3f,%.3f area=%.3f), recommendedAutoCropROI=%@, suggested=%@ (%@)",
            activeBBox.x, activeBBox.y, activeBBox.width, activeBBox.height, activeBBox.area,
            diagnostics.recommendedAutoCropROI == nil ? "nil" : "set",
            diagnostics.suggestedCropROI == nil ? "nil" : "set",
            diagnostics.suggestedCropReason ?? "none"
        ))
        try expectTrue(activeBBox.area > 0.65, "扫动场景 activeBBox.area 应 > 0.65（实际 \(activeBBox.area)）")
        try expectTrue(diagnostics.recommendedAutoCropROI == nil, "activeBBox > 65% 时严格 recommendedAutoCropROI 应为 nil")

        let suggestedROI = try unwrap(diagnostics.suggestedCropROI, "扫动场景 suggestedCropROI 应非 nil")
        try expectEqual(diagnostics.suggestedCropReason, "motion_density_cluster", "应回落至 motion_density_cluster")
        try expectTrue(suggestedROI.area <= 0.65, "suggestedCropROI.area 应 <= 0.65（实际 \(suggestedROI.area)）")

        let fullRange = VideoTrimRange.full(duration: diagnostics.durationSeconds)
        let gestureEvents: [RecordingTelemetryEvent] = [
            RecordingTelemetryEvent(timestamp: 0.55, kind: .doubleClick, normalizedX: 0.72, normalizedY: 0.44),
            RecordingTelemetryEvent(
                timestamp: 1.00,
                kind: .drag,
                normalizedX: 0.66,
                normalizedY: 0.36,
                endNormalizedX: 0.80,
                endNormalizedY: 0.52,
                durationSeconds: 0.50
            ),
        ]

        let storyboard = try await VideoStoryboardGenerator.generate(
            sourceURL: videoURL,
            range: fullRange,
            maxFrames: 12,
            events: gestureEvents,
            precomputedDeltas: nil,
            showClickMarkers: true,
            sourceApp: "GestureE2EApp",
            tier: .standard,
            precomputedDiagnostics: diagnostics,
            samplingMode: .dense,
            autoCrop: true,
            cropROI: nil
        )
        let baseline = try await VideoStoryboardGenerator.generate(
            sourceURL: videoURL,
            range: fullRange,
            maxFrames: 12,
            events: gestureEvents,
            precomputedDeltas: nil,
            showClickMarkers: false,
            sourceApp: "GestureE2EApp",
            tier: .standard,
            precomputedDiagnostics: diagnostics,
            samplingMode: .dense,
            autoCrop: true,
            cropROI: nil
        )

        let appliedROI = try unwrap(storyboard.appliedCropROI, "autoCrop=true 应成功应用聚焦裁剪")
        try expectTrue(appliedROI.area <= 0.65, "appliedCropROI.area 应 <= 0.65（实际 \(appliedROI.area)）")

        let doubleClickIdx = try unwrap(
            storyboard.frames.firstIndex(where: { $0.isDoubleClickMarker && $0.clickNormalizedPoint != nil }),
            "应存在双击双环帧"
        )
        let dragIdx = try unwrap(
            storyboard.frames.firstIndex(where: {
                $0.dragStartNormalizedPoint != nil && $0.dragEndNormalizedPoint != nil
            }),
            "应存在拖拽路径箭头帧"
        )

        // 像素级校验：拖拽帧应新增琥珀橙箭头像素，双击帧应新增双同心红环像素
        let markedPixels = try unwrap(extractRGBA(from: storyboard.image), "提取带标记分镜 RGBA 像素")
        let basePixels = try unwrap(extractRGBA(from: baseline.image), "提取无标记分镜 RGBA 像素")
        let imgW = storyboard.image.width
        let imgH = storyboard.image.height
        try expectEqual(baseline.image.width, imgW, "对比基线分镜宽度一致")
        try expectEqual(baseline.image.height, imgH, "对比基线分镜高度一致")

        let dragAmberDelta = countNewMarkerPixels(
            marked: markedPixels,
            baseline: basePixels,
            imageWidth: imgW,
            imageHeight: imgH,
            cellRect: cellImageRect(forFrameIndex: dragIdx, layout: storyboard.layout)
        ) { r, g, b in
            r >= 220 && g >= 110 && g <= 185 && b <= 45
        }
        let dragRedDelta = countNewMarkerPixels(
            marked: markedPixels,
            baseline: basePixels,
            imageWidth: imgW,
            imageHeight: imgH,
            cellRect: cellImageRect(forFrameIndex: dragIdx, layout: storyboard.layout)
        ) { r, g, b in
            r >= 220 && g <= 95 && b <= 85
        }
        let doubleClickRedDelta = countNewMarkerPixels(
            marked: markedPixels,
            baseline: basePixels,
            imageWidth: imgW,
            imageHeight: imgH,
            cellRect: cellImageRect(forFrameIndex: doubleClickIdx, layout: storyboard.layout)
        ) { r, g, b in
            r >= 220 && g <= 95 && b <= 85
        }
        print("  -> marker pixel deltas: dragAmber=\(dragAmberDelta), dragRed=\(dragRedDelta), doubleClickRed=\(doubleClickRedDelta)")
        try expectTrue(dragAmberDelta >= 40, "拖拽帧应画出明显琥珀橙箭头路径（实际新增 \(dragAmberDelta) px）")
        try expectTrue(dragRedDelta >= 6, "拖拽帧终点应画出红色核心圆点（实际新增 \(dragRedDelta) px）")
        try expectTrue(doubleClickRedDelta >= 40, "双击帧应画出明显双同心红环（实际新增 \(doubleClickRedDelta) px）")

        // 验证双击外环半径（约 14.5pt）远大于中心点，且像素分布在中心外侧环形区间
        let dcFrame = storyboard.frames[doubleClickIdx]
        let dcLocal = try unwrap(
            appliedROI.mapNormalizedPoint(try unwrap(dcFrame.clickNormalizedPoint, "dc point")),
            "双击点应落在聚焦裁剪框内"
        )
        let dcCell = cellImageRect(forFrameIndex: doubleClickIdx, layout: storyboard.layout)
        let dcCenterX = Double(dcCell.minX) + Double(dcLocal.x) * Double(dcCell.width)
        let dcCenterY = Double(dcCell.minY) + Double(dcLocal.y) * Double(dcCell.height)
        let outerRingRedCount = countNewMarkerPixels(
            marked: markedPixels,
            baseline: basePixels,
            imageWidth: imgW,
            imageHeight: imgH,
            cellRect: dcCell
        ) { r, g, b in
            r >= 220 && g <= 95 && b <= 85
        }
        let farRingRedCount = countNewMarkerPixelsWithCoord(
            marked: markedPixels,
            baseline: basePixels,
            imageWidth: imgW,
            imageHeight: imgH,
            cellRect: dcCell
        ) { x, y, r, g, b in
            let dist = hypot(Double(x) - dcCenterX, Double(y) - dcCenterY)
            return dist >= 12.0 && dist <= 17.5 && r >= 220 && g <= 95 && b <= 85
        }
        print("  -> doubleClick ring check: totalRed=\(outerRingRedCount), outerRing(12..17.5px)=\(farRingRedCount)")
        try expectTrue(farRingRedCount >= 20, "双击外环半径 12..17.5px 处应有明显红色环像素（实际 \(farRingRedCount) px）")
    }

    // MARK: - AVAssetWriter 合成 60fps 测试 MP4

    private static func synthesizeTestMP4(at outputURL: URL) async throws {
        let width = 1280
        let height = 720
        let fps: Int32 = 60
        let totalFrames = 120 // 2.0s @ 60fps

        let writer = try AVAssetWriter(outputURL: outputURL, fileType: .mp4)
        let videoSettings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: 4_000_000,
                AVVideoMaxKeyFrameIntervalKey: 30,
            ],
        ]
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
        input.expectsMediaDataInRealTime = false

        let pixelAttrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
        ]
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: input,
            sourcePixelBufferAttributes: pixelAttrs
        )
        guard writer.canAdd(input) else {
            throw Failure.message("AVAssetWriter 无法添加视频输入")
        }
        writer.add(input)
        guard writer.startWriting() else {
            throw Failure.message("AVAssetWriter startWriting 失败: \(writer.error?.localizedDescription ?? "unknown")")
        }
        writer.startSession(atSourceTime: .zero)

        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue

        for frameIdx in 0..<totalFrames {
            while !input.isReadyForMoreMediaData {
                try await Task.sleep(nanoseconds: 2_000_000)
            }

            let t = Double(frameIdx) / Double(fps)
            let cardOrigin = cardPosition(at: t)

            guard let pool = adaptor.pixelBufferPool else {
                throw Failure.message("pixelBufferPool 为 nil")
            }
            var pixelBufferOut: CVPixelBuffer?
            let status = CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &pixelBufferOut)
            guard status == kCVReturnSuccess, let pixelBuffer = pixelBufferOut else {
                throw Failure.message("创建 CVPixelBuffer 失败: \(status)")
            }

            CVPixelBufferLockBaseAddress(pixelBuffer, [])
            if let base = CVPixelBufferGetBaseAddress(pixelBuffer) {
                let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
                if let ctx = CGContext(
                    data: base,
                    width: width,
                    height: height,
                    bitsPerComponent: 8,
                    bytesPerRow: bytesPerRow,
                    space: colorSpace,
                    bitmapInfo: bitmapInfo
                ) {
                    // 75%+ 静止浅灰背景
                    ctx.setFillColor(CGColor(srgbRed: 0.92, green: 0.92, blue: 0.93, alpha: 1.0))
                    ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))

                    // 右上角移动蓝色高亮卡片（CGContext Y-up 换算：top y=40..280 => bottom y=(720 - yTop - cardH)）
                    let cardW = 160.0
                    let cardH = 120.0
                    let cgY = Double(height) - (cardOrigin.y + cardH)
                    ctx.setFillColor(CGColor(srgbRed: 0.10, green: 0.38, blue: 0.88, alpha: 1.0))
                    ctx.fill(CGRect(x: cardOrigin.x, y: cgY, width: cardW, height: cardH))
                }
            }
            CVPixelBufferUnlockBaseAddress(pixelBuffer, [])

            let pts = CMTime(value: CMTimeValue(frameIdx), timescale: fps)
            guard adaptor.append(pixelBuffer, withPresentationTime: pts) else {
                throw Failure.message("append pixelBuffer 失败 at frame \(frameIdx): \(writer.error?.localizedDescription ?? "unknown")")
            }
        }

        input.markAsFinished()
        await writer.finishWriting()
        if writer.status != .completed {
            throw Failure.message("AVAssetWriter 完成失败: \(writer.error?.localizedDescription ?? "unknown")")
        }
    }

    /// 计算右上角蓝色卡片（160x120）在 `x: 900..1220, y: 40..280` 范围内的平滑运动轨迹（含 0.70..0.85s 冻结）
    private static func cardPosition(at t: Double) -> CGPoint {
        // 有效运动总时长：0.40..0.70 (0.30s) + 0.85..1.30 (0.45s) = 0.75s
        let u: Double
        if t < 0.40 {
            u = 0.0
        } else if t < 0.70 {
            u = (t - 0.40) / 0.75
        } else if t <= 0.85 {
            // 0.70..0.85s（9 帧 = 150ms）故意完全冻结
            u = 0.30 / 0.75
        } else if t < 1.30 {
            u = (0.30 + (t - 0.85)) / 0.75
        } else {
            u = 1.0
        }

        // 在 [900..1060] x [40..160] 之间往返 2 轮（每帧位移 ~16px，确保触发网格差分）
        let pingPongX = 0.5 - 0.5 * cos(u * Double.pi * 4.0)
        let pingPongY = 0.5 - 0.5 * cos(u * Double.pi * 2.0)
        return CGPoint(
            x: 900.0 + 160.0 * pingPongX,
            y: 40.0 + 120.0 * pingPongY
        )
    }

    // MARK: - 像素校验辅助

    private static func cellImageRect(forFrameIndex index: Int, layout: StoryboardGridLayout) -> CGRect {
        let cols = max(1, layout.columns)
        let row = index / cols
        let col = index % cols
        let cellTotalH = layout.headerHeight + layout.cellImageHeight
        let x = layout.gap + col * (layout.cellImageWidth + layout.gap)
        let y = layout.gap + row * (cellTotalH + layout.gap) + layout.headerHeight
        return CGRect(x: x, y: y, width: layout.cellImageWidth, height: layout.cellImageHeight)
    }

    private static func extractRGBA(from image: CGImage) -> [UInt8]? {
        let width = image.width
        let height = image.height
        guard width > 0, height > 0 else { return nil }
        let bytesPerRow = width * 4
        var buffer = [UInt8](repeating: 0, count: bytesPerRow * height)
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue
        let ok = buffer.withUnsafeMutableBytes { ptr -> Bool in
            guard let base = ptr.baseAddress,
                  let ctx = CGContext(
                      data: base,
                      width: width,
                      height: height,
                      bitsPerComponent: 8,
                      bytesPerRow: bytesPerRow,
                      space: colorSpace,
                      bitmapInfo: bitmapInfo
                  ) else {
                return false
            }
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        return ok ? buffer : nil
    }

    private static func countNewMarkerPixels(
        marked: [UInt8],
        baseline: [UInt8],
        imageWidth: Int,
        imageHeight: Int,
        cellRect: CGRect,
        predicate: (UInt8, UInt8, UInt8) -> Bool
    ) -> Int {
        countNewMarkerPixelsWithCoord(
            marked: marked,
            baseline: baseline,
            imageWidth: imageWidth,
            imageHeight: imageHeight,
            cellRect: cellRect
        ) { _, _, r, g, b in
            predicate(r, g, b)
        }
    }

    private static func countNewMarkerPixelsWithCoord(
        marked: [UInt8],
        baseline: [UInt8],
        imageWidth: Int,
        imageHeight: Int,
        cellRect: CGRect,
        predicate: (Int, Int, UInt8, UInt8, UInt8) -> Bool
    ) -> Int {
        let minX = max(0, Int(cellRect.minX.rounded(.down)))
        let maxX = min(imageWidth - 1, Int(cellRect.maxX.rounded(.up)))
        let minY = max(0, Int(cellRect.minY.rounded(.down)))
        let maxY = min(imageHeight - 1, Int(cellRect.maxY.rounded(.up)))
        guard maxX >= minX, maxY >= minY else { return 0 }

        var count = 0
        for y in minY...maxY {
            let rowOffset = y * imageWidth * 4
            for x in minX...maxX {
                let offset = rowOffset + x * 4
                let r = marked[offset]
                let g = marked[offset + 1]
                let b = marked[offset + 2]
                let br = baseline[offset]
                let bg = baseline[offset + 1]
                let bb = baseline[offset + 2]
                let delta = abs(Int(r) - Int(br)) + abs(Int(g) - Int(bg)) + abs(Int(b) - Int(bb))
                if delta >= 45 && predicate(x, y, r, g, b) {
                    count += 1
                }
            }
        }
        return count
    }

    /// 合成含大范围对角扫动小方块（撑大 activeBBox > 65%）+ 局部高频闪烁青灰卡片的 60fps 1280x720 2.0s MP4
    private static func synthesizeSweepAndCardMP4(at outputURL: URL) async throws {
        let width = 1280
        let height = 720
        let fps: Int32 = 60
        let totalFrames = 120

        let writer = try AVAssetWriter(outputURL: outputURL, fileType: .mp4)
        let videoSettings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: 4_000_000,
                AVVideoMaxKeyFrameIntervalKey: 30,
            ],
        ]
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
        input.expectsMediaDataInRealTime = false

        let pixelAttrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
        ]
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: input,
            sourcePixelBufferAttributes: pixelAttrs
        )
        guard writer.canAdd(input) else {
            throw Failure.message("AVAssetWriter 无法添加扫动视频输入")
        }
        writer.add(input)
        guard writer.startWriting() else {
            throw Failure.message("AVAssetWriter startWriting 失败: \(writer.error?.localizedDescription ?? "unknown")")
        }
        writer.startSession(atSourceTime: .zero)

        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue

        for frameIdx in 0..<totalFrames {
            while !input.isReadyForMoreMediaData {
                try await Task.sleep(nanoseconds: 2_000_000)
            }

            guard let pool = adaptor.pixelBufferPool else {
                throw Failure.message("pixelBufferPool 为 nil")
            }
            var pixelBufferOut: CVPixelBuffer?
            let status = CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &pixelBufferOut)
            guard status == kCVReturnSuccess, let pixelBuffer = pixelBufferOut else {
                throw Failure.message("创建 CVPixelBuffer 失败: \(status)")
            }

            CVPixelBufferLockBaseAddress(pixelBuffer, [])
            if let base = CVPixelBufferGetBaseAddress(pixelBuffer) {
                let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
                if let ctx = CGContext(
                    data: base,
                    width: width,
                    height: height,
                    bitsPerComponent: 8,
                    bytesPerRow: bytesPerRow,
                    space: colorSpace,
                    bitmapInfo: bitmapInfo
                ) {
                    // 静止浅灰背景（避免红/橙色污染标记检测）
                    ctx.setFillColor(CGColor(srgbRed: 0.90, green: 0.91, blue: 0.93, alpha: 1.0))
                    ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))

                    // 局部高频变化卡片（x: 780..1060, yTop: 210..430），使用深蓝/浅蓝交替确保密度绝对主导
                    let cardW = 280.0
                    let cardH = 220.0
                    let cardYTop = 210.0
                    let cgCardY = Double(height) - (cardYTop + cardH)
                    let isBrightPhase = (frameIdx % 2 == 0)
                    if isBrightPhase {
                        ctx.setFillColor(CGColor(srgbRed: 0.12, green: 0.36, blue: 0.72, alpha: 1.0))
                    } else {
                        ctx.setFillColor(CGColor(srgbRed: 0.65, green: 0.78, blue: 0.92, alpha: 1.0))
                    }
                    ctx.fill(CGRect(x: 780.0, y: cgCardY, width: cardW, height: cardH))

                    // 对角线扫过的小深灰光标方块（32x32），将 global activeBBox 撑大至 > 65%
                    let u = Double(frameIdx) / Double(max(1, totalFrames - 1))
                    let cursorSize = 32.0
                    let cursorX = 24.0 + (Double(width) - 80.0) * u
                    let cursorYTop = 24.0 + (Double(height) - 80.0) * u
                    let cgCursorY = Double(height) - (cursorYTop + cursorSize)
                    ctx.setFillColor(CGColor(srgbRed: 0.15, green: 0.17, blue: 0.22, alpha: 1.0))
                    ctx.fill(CGRect(x: cursorX, y: cgCursorY, width: cursorSize, height: cursorSize))
                }
            }
            CVPixelBufferUnlockBaseAddress(pixelBuffer, [])

            let pts = CMTime(value: CMTimeValue(frameIdx), timescale: fps)
            guard adaptor.append(pixelBuffer, withPresentationTime: pts) else {
                throw Failure.message("append pixelBuffer 失败 at frame \(frameIdx): \(writer.error?.localizedDescription ?? "unknown")")
            }
        }

        input.markAsFinished()
        await writer.finishWriting()
        if writer.status != .completed {
            throw Failure.message("AVAssetWriter 完成失败: \(writer.error?.localizedDescription ?? "unknown")")
        }
    }

    // MARK: - 断言工具

    private static func unwrap<T>(_ value: T?, _ label: String) throws -> T {
        guard let value else { throw Failure.message("\(label)：期望非 nil，实际 nil") }
        return value
    }

    private static func expectTrue(_ condition: Bool, _ label: String) throws {
        guard condition else { throw Failure.message("\(label)：期望 true，实际 false") }
    }

    private static func expectEqual<T: Equatable>(_ actual: T, _ expected: T, _ label: String) throws {
        guard actual == expected else {
            throw Failure.message("\(label)：期望 \(expected)，实际 \(actual)")
        }
    }
}
