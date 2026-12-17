@preconcurrency import AVFoundation
import CoreGraphics
import CoreMedia
import Foundation

/// M8 视频导出（压缩 / 变速 / 静音 / 分片防损毁）端到端验证入口：
/// 1. `VideoExportOptions`（倍速钳制、NaN/Inf 兜底、`filenameSuffix` 组合）；
/// 2. `VideoExportPolicy`（偶像素、绝不放大、1080p/720p 缩边、帧率封顶、码率单调递减、变速时长、体积估算）；
/// 3. 合成 3 秒 1920×1080 带 440Hz 正弦波音轨的真 MP4，实测 `VideoPostProcessor().exportMP4(...)`：
///    - `compact1080p` + `1.5×`：可播、时长 ~2.0s（< 0.25s 误差）、1920×1080、保留音轨、进度回调合法；
///    - `mini720p` + `stripAudio = true`：可播、1280×720、音轨数 0、体积显著小于原画；
/// 4. 校验 `SCKScreenRecorder.swift` 包含 `movieFragmentInterval` 5s 分片防损毁配置。
@main
struct TestVideoExportMain {

    static func main() async {
        do {
            try test1ExportOptionsAndSuffix()
            try test2ExportPolicyMath()
            try test3SCKRecorderFragmentConfig()
            try await test4EndToEndVideoExport()
            try await test5ExtractFrameAtStartMidAndTail()
            print("[TestVideoExport] ALL PASS ✅")
        } catch {
            print("[TestVideoExport] FAILED ❌: \(error)")
            exit(1)
        }
    }

    // MARK: - 场景 1：VideoExportOptions

    static func test1ExportOptionsAndSuffix() throws {
        print("[TestVideoExport] 场景1: VideoExportOptions 钳制、NaN 防护与 filenameSuffix")

        let low = VideoExportOptions(preset: .original, playbackRate: 0.1, stripAudio: false)
        try expectApprox(low.playbackRate, 0.5, "过低倍速钳制到 0.5")
        try expectApprox(low.effectivePlaybackRate, 0.5, "effectivePlaybackRate 钳制到 0.5")
        try expectEqual(low.formattedRateTag, "0.5x", "0.5 倍速标签")

        let high = VideoExportOptions(preset: .original, playbackRate: 5.0, stripAudio: false)
        try expectApprox(high.playbackRate, 2.0, "过高倍速钳制到 2.0")
        try expectEqual(high.formattedRateTag, "2x", "2.0 倍速标签")

        let nanOpt = VideoExportOptions(preset: .compact1080p, playbackRate: .nan, stripAudio: false)
        try expectApprox(nanOpt.effectivePlaybackRate, 1.0, "NaN 回落 1.0")
        try expectTrue(!nanOpt.hasSpeedChange, "NaN 回落后不算变速")

        let infOpt = VideoExportOptions(preset: .compact1080p, playbackRate: .infinity, stripAudio: false)
        try expectApprox(infOpt.effectivePlaybackRate, 1.0, "Inf 回落 1.0")

        let quarter = VideoExportOptions(preset: .original, playbackRate: 1.25, stripAudio: false)
        try expectEqual(quarter.formattedRateTag, "1.25x", "1.25 倍速标签")
        try expectTrue(quarter.hasSpeedChange, "1.25x 标记变速")

        let halfPast = VideoExportOptions(preset: .compact1080p, playbackRate: 1.5, stripAudio: false)
        try expectEqual(halfPast.formattedRateTag, "1.5x", "1.5 倍速标签")

        // filenameSuffix 各组合
        try expectEqual(
            VideoExportOptions(preset: .original, playbackRate: 1.0, stripAudio: false).filenameSuffix,
            "-export",
            "原画无改后缀"
        )
        try expectEqual(
            VideoExportOptions(preset: .compact1080p, playbackRate: 1.0, stripAudio: false).filenameSuffix,
            "-1080p",
            "1080p 默认后缀"
        )
        try expectEqual(
            VideoExportOptions(preset: .compact1080p, playbackRate: 1.5, stripAudio: false).filenameSuffix,
            "-1080p-1.5x",
            "1080p + 1.5x 后缀"
        )
        try expectEqual(
            VideoExportOptions(preset: .mini720p, playbackRate: 2.0, stripAudio: true).filenameSuffix,
            "-720p-2x-muted",
            "720p + 2x + 静音后缀"
        )
        try expectEqual(
            VideoExportOptions(preset: .original, playbackRate: 1.25, stripAudio: true).filenameSuffix,
            "-1.25x-muted",
            "原画 + 1.25x + 静音后缀"
        )
        try expectEqual(
            VideoExportOptions(preset: .original, playbackRate: 1.0, stripAudio: true).filenameSuffix,
            "-muted",
            "原画 + 静音后缀"
        )

        // 预设显示属性
        try expectEqual(VideoExportPreset.original.displayName, "原画", "原画显示名")
        try expectEqual(VideoExportPreset.compact1080p.displayName, "1080p 轻量", "1080p 显示名")
        try expectEqual(VideoExportPreset.mini720p.displayName, "720p 极小", "720p 显示名")
    }

    // MARK: - 场景 2：VideoExportPolicy

    static func test2ExportPolicyMath() throws {
        print("[TestVideoExport] 场景2: VideoExportPolicy 几何、帧率、码率、时长与体积估算")

        // 偶像素与最小 16
        let tiny = VideoExportPolicy.targetSize(sourceWidth: 7, sourceHeight: 11, preset: .original)
        try expectEqual(tiny.width, 16, "过小宽度钳到 16")
        try expectEqual(tiny.height, 16, "过小高度钳到 16")

        let odd = VideoExportPolicy.targetSize(sourceWidth: 1921, sourceHeight: 1081, preset: .original)
        try expectEqual(odd.width % 2, 0, "奇宽向下取偶")
        try expectEqual(odd.height % 2, 0, "奇高向下取偶")
        try expectEqual(odd.width, 1920, "1921 取偶 1920")
        try expectEqual(odd.height, 1080, "1081 取偶 1080")

        // 绝不放大
        let small = VideoExportPolicy.targetSize(sourceWidth: 800, sourceHeight: 600, preset: .compact1080p)
        try expectEqual(small.width, 800, "小视频不放大宽")
        try expectEqual(small.height, 600, "小视频不放大高")

        // 4K 缩边（横屏 & 竖屏）
        let uhd1080 = VideoExportPolicy.targetSize(sourceWidth: 3840, sourceHeight: 2160, preset: .compact1080p)
        try expectEqual(uhd1080.width, 1920, "4K → 1080p 宽")
        try expectEqual(uhd1080.height, 1080, "4K → 1080p 高")

        let uhd720 = VideoExportPolicy.targetSize(sourceWidth: 3840, sourceHeight: 2160, preset: .mini720p)
        try expectEqual(uhd720.width, 1280, "4K → 720p 宽")
        try expectEqual(uhd720.height, 720, "4K → 720p 高")

        let portrait720 = VideoExportPolicy.targetSize(sourceWidth: 1080, sourceHeight: 1920, preset: .mini720p)
        try expectEqual(portrait720.width, 720, "竖屏 → 720p 宽")
        try expectEqual(portrait720.height, 1280, "竖屏 → 720p 高")

        // 帧率封顶
        try expectEqual(VideoExportPolicy.targetFPS(sourceFPS: 60, preset: .original), 60, "原画保留 60fps")
        try expectEqual(VideoExportPolicy.targetFPS(sourceFPS: 60, preset: .compact1080p), 30, "1080p 封顶 30fps")
        try expectEqual(VideoExportPolicy.targetFPS(sourceFPS: 60, preset: .mini720p), 30, "720p 封顶 30fps")
        try expectEqual(VideoExportPolicy.targetFPS(sourceFPS: 10, preset: .original), 15, "极低帧率下限 15fps")
        try expectEqual(VideoExportPolicy.targetFPS(sourceFPS: .nan, preset: .original), 30, "NaN 帧率默认 30fps")

        // 码率单调递减：original > compact1080p > mini720p
        let brOrig = VideoExportPolicy.targetVideoBitRate(width: 1920, height: 1080, fps: 30, preset: .original)
        let br1080 = VideoExportPolicy.targetVideoBitRate(width: 1920, height: 1080, fps: 30, preset: .compact1080p)
        let br720 = VideoExportPolicy.targetVideoBitRate(width: 1920, height: 1080, fps: 30, preset: .mini720p)
        try expectTrue(brOrig > br1080 && br1080 > br720, "同尺寸同帧率码率单调递减: \(brOrig) > \(br1080) > \(br720)")

        let brMinOrig = VideoExportPolicy.targetVideoBitRate(width: 320, height: 240, fps: 15, preset: .original)
        let brMin1080 = VideoExportPolicy.targetVideoBitRate(width: 320, height: 240, fps: 15, preset: .compact1080p)
        let brMin720 = VideoExportPolicy.targetVideoBitRate(width: 320, height: 240, fps: 15, preset: .mini720p)
        try expectTrue(brMinOrig > brMin1080 && brMin1080 > brMin720, "下限兜底码率依然单调递减")

        // 变速后时长
        try expectApprox(VideoExportPolicy.outputDuration(sourceDuration: 3.0, playbackRate: 1.5), 2.0, "3s @ 1.5x = 2s")
        try expectApprox(VideoExportPolicy.outputDuration(sourceDuration: 3.0, playbackRate: 0.5), 6.0, "3s @ 0.5x = 6s")
        try expectApprox(VideoExportPolicy.outputDuration(sourceDuration: 0, playbackRate: 1.5), 0.0, "0s 时长返回 0")
        try expectApprox(VideoExportPolicy.outputDuration(sourceDuration: .nan, playbackRate: 1.5), 0.0, "NaN 时长返回 0")

        // 体积估算：含音轨 > 静音，原画 > 1080p > 720p
        let estWithAudio = VideoExportPolicy.estimatedFileSizeBytes(
            sourceWidth: 1920, sourceHeight: 1080, sourceFPS: 30, sourceDuration: 10,
            options: VideoExportOptions(preset: .compact1080p, playbackRate: 1.0, stripAudio: false),
            hasAudio: true
        )
        let estMuted = VideoExportPolicy.estimatedFileSizeBytes(
            sourceWidth: 1920, sourceHeight: 1080, sourceFPS: 30, sourceDuration: 10,
            options: VideoExportOptions(preset: .compact1080p, playbackRate: 1.0, stripAudio: true),
            hasAudio: true
        )
        let estOriginal = VideoExportPolicy.estimatedFileSizeBytes(
            sourceWidth: 1920, sourceHeight: 1080, sourceFPS: 30, sourceDuration: 10,
            options: VideoExportOptions(preset: .original, playbackRate: 1.0, stripAudio: false),
            hasAudio: true
        )
        let est720 = VideoExportPolicy.estimatedFileSizeBytes(
            sourceWidth: 1920, sourceHeight: 1080, sourceFPS: 30, sourceDuration: 10,
            options: VideoExportOptions(preset: .mini720p, playbackRate: 1.0, stripAudio: true),
            hasAudio: true
        )
        try expectTrue(estWithAudio > estMuted, "含音轨估算体积 > 静音")
        try expectTrue(estOriginal > estWithAudio && estWithAudio > est720, "估算体积原画 > 1080p > 720p")
    }

    // MARK: - 场景 3：SCKScreenRecorder 5s 分片防损毁配置校验

    static func test3SCKRecorderFragmentConfig() throws {
        print("[TestVideoExport] 场景3: SCKScreenRecorder 5s MP4 分片配置校验")

        let path = "Sources/Adapters/Recording/SCKScreenRecorder.swift"
        let content = try String(contentsOfFile: path, encoding: .utf8)
        try expectTrue(
            content.contains("writer.movieFragmentInterval = CMTime(seconds: 5, preferredTimescale: 600)"),
            "SCKScreenRecorder 应配置 5 秒 movieFragmentInterval"
        )
        try expectTrue(
            content.contains("writer.shouldOptimizeForNetworkUse = false"),
            "SCKScreenRecorder 应关闭 shouldOptimizeForNetworkUse 以保证分片落盘"
        )
    }

    // MARK: - 场景 4：端到端真视频合成 + exportMP4

    static func test4EndToEndVideoExport() async throws {
        print("[TestVideoExport] 场景4: 端到端合成 3s 1920×1080 带音轨 MP4 并实测 exportMP4")

        let workDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("snapcut-export-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: workDir) }

        let sourceURL = workDir.appendingPathComponent("source.mp4")
        try await synthesizeTestMP4(
            to: sourceURL,
            width: 1920,
            height: 1080,
            fps: 30,
            durationSeconds: 3.0
        )

        let processor = VideoPostProcessor()
        let sourceInfo = try await processor.describeVideo(url: sourceURL)
        try expectEqual(sourceInfo.pixelWidth, 1920, "源视频宽 1920")
        try expectEqual(sourceInfo.pixelHeight, 1080, "源视频高 1080")
        try expectApprox(sourceInfo.duration, 3.0, "源视频时长 3.0s", accuracy: 0.25)

        let fullRange = VideoTrimRange.full(duration: sourceInfo.duration)

        // 0) 原画导出基准（用来对比 mini720p 体积明显更小）
        let originalURL = workDir.appendingPathComponent("out-original.mp4")
        let originalResult = try await processor.exportMP4(
            sourceURL: sourceURL,
            range: fullRange,
            options: VideoExportOptions(preset: .original, playbackRate: 1.0, stripAudio: false),
            destinationURL: originalURL
        )
        try expectEqual(originalResult.pixelWidth, 1920, "原画导出宽 1920")
        try expectEqual(originalResult.pixelHeight, 1080, "原画导出高 1080")

        // 1) compact1080p + 1.5x 导出
        let out1080URL = workDir.appendingPathComponent("out-1080p-1.5x.mp4")
        let progressBox = ProgressRecorder()
        let result1080 = try await processor.exportMP4(
            sourceURL: sourceURL,
            range: fullRange,
            options: VideoExportOptions(preset: .compact1080p, playbackRate: 1.5, stripAudio: false),
            destinationURL: out1080URL,
            onProgress: { p in progressBox.record(p) }
        )

        let asset1080 = AVURLAsset(url: out1080URL)
        try expectTrue(try await asset1080.load(.isPlayable), "1080p 1.5x 产物应可播")
        try expectApprox(result1080.duration, 2.0, "1.5x 导出时长约 2.0s", accuracy: 0.25)
        try expectEqual(result1080.pixelWidth, 1920, "1080p 导出宽度 1920")
        try expectEqual(result1080.pixelHeight, 1080, "1080p 导出高度 1080")
        let audioTracks1080 = try await asset1080.loadTracks(withMediaType: .audio)
        try expectTrue(audioTracks1080.count >= 1, "未静音导出应保留音轨（实际 \(audioTracks1080.count)）")
        let recordedProgress = progressBox.snapshot()
        try expectTrue(recordedProgress.last == 1.0, "导出完成进度应回调 1.0")
        try expectTrue(recordedProgress.count >= 2, "应收到多次进度回调")

        // 2) mini720p + stripAudio = true 导出
        let out720URL = workDir.appendingPathComponent("out-720p-muted.mp4")
        let result720 = try await processor.exportMP4(
            sourceURL: sourceURL,
            range: fullRange,
            options: VideoExportOptions(preset: .mini720p, playbackRate: 1.0, stripAudio: true),
            destinationURL: out720URL
        )

        let asset720 = AVURLAsset(url: out720URL)
        try expectTrue(try await asset720.load(.isPlayable), "720p 静音产物应可播")
        try expectEqual(result720.pixelWidth, 1280, "720p 导出宽度 1280")
        try expectEqual(result720.pixelHeight, 720, "720p 导出高度 720")
        let audioTracks720 = try await asset720.loadTracks(withMediaType: .audio)
        try expectEqual(audioTracks720.count, 0, "stripAudio = true 时音轨数应为 0")
        try expectTrue(
            result720.fileSizeBytes < originalResult.fileSizeBytes,
            "mini720p 体积(\(result720.fileSizeBytes)) 应小于原画(\(originalResult.fileSizeBytes))"
        )

        print("  ✓ 1080p@1.5x: \(result1080.pixelWidth)×\(result1080.pixelHeight), \(String(format: "%.2f", result1080.duration))s, \(result1080.fileSizeBytes) B, audio=\(audioTracks1080.count)")
        print("  ✓ 720p@muted: \(result720.pixelWidth)×\(result720.pixelHeight), \(String(format: "%.2f", result720.duration))s, \(result720.fileSizeBytes) B (orig \(originalResult.fileSizeBytes) B), audio=\(audioTracks720.count)")
    }

    // MARK: - 场景 5：真视频抽帧（首帧 / 中段 / 精确尾帧）

    static func test5ExtractFrameAtStartMidAndTail() async throws {
        print("[TestVideoExport] 场景5: 合成 1920×1080 MP4 并验证首帧/中段/尾帧全分辨率抽帧")

        let workDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("snapcut-frame-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: workDir) }

        let sourceURL = workDir.appendingPathComponent("frame-source.mp4")
        try await synthesizeTestMP4(
            to: sourceURL,
            width: 1920,
            height: 1080,
            fps: 30,
            durationSeconds: 1.5
        )

        let processor = VideoPostProcessor()
        let info = try await processor.describeVideo(url: sourceURL)
        try expectEqual(info.pixelWidth, 1920, "抽帧源视频宽 1920")
        try expectEqual(info.pixelHeight, 1080, "抽帧源视频高 1080")

        let startFrame = try await processor.extractFrame(from: sourceURL, at: 0.0)
        try expectEqual(startFrame.width, 1920, "首帧 (0.0s) 宽度 1920")
        try expectEqual(startFrame.height, 1080, "首帧 (0.0s) 高度 1080")

        let midFrame = try await processor.extractFrame(from: sourceURL, at: 0.5)
        try expectEqual(midFrame.width, 1920, "中段 (0.5s) 宽度 1920")
        try expectEqual(midFrame.height, 1080, "中段 (0.5s) 高度 1080")

        let tailFrame = try await processor.extractFrame(from: sourceURL, at: info.duration)
        try expectEqual(tailFrame.width, 1920, "尾帧 (duration=\(String(format: "%.3f", info.duration))s) 宽度 1920")
        try expectEqual(tailFrame.height, 1080, "尾帧 (duration=\(String(format: "%.3f", info.duration))s) 高度 1080")

        print("  ✓ extractFrame: start=\(startFrame.width)×\(startFrame.height), mid=\(midFrame.width)×\(midFrame.height), tail=\(tailFrame.width)×\(tailFrame.height) @ \(String(format: "%.3f", info.duration))s")
    }

    // MARK: - 合成测试 MP4（画面变化帧 + 48kHz 立体声正弦波）

    private static func synthesizeTestMP4(
        to url: URL,
        width: Int,
        height: Int,
        fps: Int,
        durationSeconds: Double
    ) async throws {
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)

        let videoSettings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: 8_000_000,
                AVVideoExpectedSourceFrameRateKey: fps,
                AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
            ],
        ]
        let videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
        videoInput.expectsMediaDataInRealTime = false
        let pixelAdaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: videoInput,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height,
            ]
        )
        guard writer.canAdd(videoInput) else {
            throw Failure.message("无法添加测试视频输入")
        }
        writer.add(videoInput)

        var layout = AudioChannelLayout()
        layout.mChannelLayoutTag = kAudioChannelLayoutTag_Stereo
        layout.mNumberChannelDescriptions = 0
        let layoutData = withUnsafeBytes(of: &layout) { Data($0.prefix(MemoryLayout<UInt32>.size * 3)) }

        let audioSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: 48_000,
            AVNumberOfChannelsKey: 2,
            AVEncoderBitRateKey: 128_000,
            AVChannelLayoutKey: layoutData,
        ]
        let audioInput = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)
        audioInput.expectsMediaDataInRealTime = false
        guard writer.canAdd(audioInput) else {
            throw Failure.message("无法添加测试音频输入")
        }
        writer.add(audioInput)

        guard writer.startWriting() else {
            throw writer.error ?? Failure.message("测试视频 startWriting 失败")
        }
        writer.startSession(atSourceTime: .zero)

        let totalFrames = Int((durationSeconds * Double(fps)).rounded())
        let sampleRate = 48_000
        let totalAudioSamples = Int((durationSeconds * Double(sampleRate)).rounded())
        let chunkFrames = 1024

        var frameIndex = 0
        var sampleCursor = 0
        var videoMarkedFinished = false
        var audioMarkedFinished = false

        while !videoMarkedFinished || !audioMarkedFinished {
            var progressed = false

            let videoPTS = Double(frameIndex) / Double(fps)
            let audioPTS = Double(sampleCursor) / Double(sampleRate)

            if !videoMarkedFinished && videoInput.isReadyForMoreMediaData && (audioMarkedFinished || videoPTS <= audioPTS) {
                if frameIndex < totalFrames {
                    let pts = CMTime(value: CMTimeValue(frameIndex), timescale: CMTimeScale(fps))
                    let pb = try makePatternPixelBuffer(width: width, height: height, frameIndex: frameIndex, totalFrames: totalFrames)
                    guard pixelAdaptor.append(pb, withPresentationTime: pts) else {
                        throw writer.error ?? Failure.message("追加视频帧失败")
                    }
                    frameIndex += 1
                } else {
                    videoInput.markAsFinished()
                    videoMarkedFinished = true
                }
                progressed = true
            }

            if !audioMarkedFinished && audioInput.isReadyForMoreMediaData && (videoMarkedFinished || audioPTS <= videoPTS) {
                if sampleCursor < totalAudioSamples {
                    let count = min(chunkFrames, totalAudioSamples - sampleCursor)
                    let sb = try makeSineAudioSampleBuffer(
                        sampleRate: sampleRate,
                        startSample: sampleCursor,
                        frameCount: count
                    )
                    guard audioInput.append(sb) else {
                        throw writer.error ?? Failure.message("追加音频帧失败")
                    }
                    sampleCursor += count
                } else {
                    audioInput.markAsFinished()
                    audioMarkedFinished = true
                }
                progressed = true
            }

            if !progressed {
                try await Task.sleep(for: .milliseconds(2))
            }
        }

        await writer.finishWriting()
        guard writer.status == .completed else {
            throw writer.error ?? Failure.message("合成测试视频 finishWriting 失败")
        }
    }

    private static func makePatternPixelBuffer(
        width: Int,
        height: Int,
        frameIndex: Int,
        totalFrames: Int
    ) throws -> CVPixelBuffer {
        var pixelBuffer: CVPixelBuffer?
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault,
            width,
            height,
            kCVPixelFormatType_32BGRA,
            [kCVPixelBufferCGImageCompatibilityKey: true, kCVPixelBufferCGBitmapContextCompatibilityKey: true] as CFDictionary,
            &pixelBuffer
        )
        guard status == kCVReturnSuccess, let pb = pixelBuffer else {
            throw Failure.message("创建 CVPixelBuffer 失败: \(status)")
        }
        CVPixelBufferLockBaseAddress(pb, [])
        defer { CVPixelBufferUnlockBaseAddress(pb, []) }

        guard let base = CVPixelBufferGetBaseAddress(pb) else {
            throw Failure.message("PixelBuffer baseAddress 为空")
        }
        let bytesPerRow = CVPixelBufferGetBytesPerRow(pb)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        guard let ctx = CGContext(
            data: base,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: bytesPerRow,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else {
            throw Failure.message("创建 CGContext 失败")
        }

        // 随帧变化背景 + 移动色块（保证 H.264 产生真实码流与帧间差异）
        let t = Double(frameIndex) / Double(max(1, totalFrames))
        ctx.setFillColor(CGColor(red: 0.1 + 0.3 * t, green: 0.25, blue: 0.6 - 0.3 * t, alpha: 1.0))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))

        let boxX = CGFloat(t) * CGFloat(width - 240)
        let boxY = CGFloat(height / 2 - 120)
        ctx.setFillColor(CGColor(red: 0.95, green: 0.55, blue: 0.15, alpha: 1.0))
        ctx.fill(CGRect(x: boxX, y: boxY, width: 240, height: 240))
        return pb
    }

    private static func makeSineAudioSampleBuffer(
        sampleRate: Int,
        startSample: Int,
        frameCount: Int
    ) throws -> CMSampleBuffer {
        var asbd = AudioStreamBasicDescription(
            mSampleRate: Float64(sampleRate),
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 4,
            mFramesPerPacket: 1,
            mBytesPerFrame: 4,
            mChannelsPerFrame: 2,
            mBitsPerChannel: 16,
            mReserved: 0
        )

        var formatDesc: CMAudioFormatDescription?
        let fmtStatus = CMAudioFormatDescriptionCreate(
            allocator: kCFAllocatorDefault,
            asbd: &asbd,
            layoutSize: 0,
            layout: nil,
            magicCookieSize: 0,
            magicCookie: nil,
            extensions: nil,
            formatDescriptionOut: &formatDesc
        )
        guard fmtStatus == noErr, let format = formatDesc else {
            throw Failure.message("CMAudioFormatDescriptionCreate 失败: \(fmtStatus)")
        }

        let byteCount = frameCount * 4
        var blockBuffer: CMBlockBuffer?
        let blockStatus = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: byteCount,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: byteCount,
            flags: kCMBlockBufferAssureMemoryNowFlag,
            blockBufferOut: &blockBuffer
        )
        guard blockStatus == noErr, let block = blockBuffer else {
            throw Failure.message("CMBlockBufferCreate 失败: \(blockStatus)")
        }

        var dataPtr: UnsafeMutablePointer<Int8>?
        CMBlockBufferGetDataPointer(block, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: nil, dataPointerOut: &dataPtr)
        if let rawPtr = dataPtr {
            let pcm = UnsafeMutableRawPointer(rawPtr).bindMemory(to: Int16.self, capacity: frameCount * 2)
            let freq = 440.0
            for i in 0..<frameCount {
                let sampleTime = Double(startSample + i) / Double(sampleRate)
                let val = Int16(sin(2.0 * .pi * freq * sampleTime) * 8000.0)
                pcm[i * 2] = val
                pcm[i * 2 + 1] = val
            }
        }

        var sampleBuffer: CMSampleBuffer?
        let pts = CMTime(value: CMTimeValue(startSample), timescale: CMTimeScale(sampleRate))
        let sbStatus = CMAudioSampleBufferCreateReadyWithPacketDescriptions(
            allocator: kCFAllocatorDefault,
            dataBuffer: block,
            formatDescription: format,
            sampleCount: frameCount,
            presentationTimeStamp: pts,
            packetDescriptions: nil,
            sampleBufferOut: &sampleBuffer
        )
        guard sbStatus == noErr, let sb = sampleBuffer else {
            throw Failure.message("CMAudioSampleBufferCreate 失败: \(sbStatus)")
        }
        return sb
    }

    // MARK: - 进度记录与断言工具

    private final class ProgressRecorder: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [Double] = []

        func record(_ value: Double) {
            lock.lock()
            values.append(value)
            lock.unlock()
        }

        func snapshot() -> [Double] {
            lock.lock()
            let copy = values
            lock.unlock()
            return copy
        }
    }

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
        guard actual == expected else { throw Failure.message("\(label)：期望 \(expected)，实际 \(actual)") }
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
