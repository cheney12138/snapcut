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
