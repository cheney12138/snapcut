@preconcurrency import AVFoundation
import CoreGraphics
import CoreMedia
import CoreText
import Foundation
import ImageIO

/// 录屏 AI 分镜生成器：低成本灰度帧间差分扫描 + VFR 兼容精抽高清帧 + CoreGraphics 高对比接触表拼图
enum VideoStoryboardGenerator: Sendable {
    enum StoryboardError: LocalizedError {
        case renderContextFailed
        case videoTrackMissing
        case assetUnreadable(String)

        var errorDescription: String? {
            switch self {
            case .renderContextFailed:
                return "无法创建分镜拼图渲染上下文"
            case .videoTrackMissing:
                return "视频不包含有效的画面轨道"
            case .assetUnreadable(let name):
                return "无法读取视频文件：\(name)"
            }
        }
    }

    private static let motionMaxSamples = 180
    private static let motionMinSampleStep: TimeInterval = 0.08
    private static let motionGridMaxEdge = 160
    private static let motionFullScanDurationThreshold: TimeInterval = 20.0
    private static let motionFullScanMaxFrames = 1800
    private static let motionAdaptiveSampleCount = 1200.0
    private static let pixelDiffThreshold = 12
    private static let diagnosticBannerHeight = 32
    private static let diagnosticBannerFontSize: CGFloat = 12.0

    // MARK: - 高速降采样灰度差分扫描

    static func analyzeMotion(
        sourceURL: URL,
        range: VideoTrimRange
    ) async throws -> [VideoFrameDeltaSample] {
        let asset = AVURLAsset(url: sourceURL)
        try await validateReadable(asset, sourceURL: sourceURL)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else {
            throw StoryboardError.videoTrackMissing
        }

        let loadedDuration = (try? await asset.load(.duration).seconds) ?? 0
        let totalDuration = (loadedDuration.isFinite && loadedDuration > 0) ? loadedDuration : range.totalDuration
        let effectiveRange = VideoTrimRange(
            start: range.start,
            end: range.end,
            totalDuration: totalDuration
        )

        return try analyzeMotion(asset: asset, track: track, range: effectiveRange)
    }

    /// 高频单趟 NV12 Y 平面扫描：20s 内全量逐帧扫描（上限 1800 帧），超过 20s 自适应步长，输出完整运动体检与卡顿诊断
    static func analyzeMotionDiagnostics(
        sourceURL: URL,
        range: VideoTrimRange? = nil
    ) async throws -> RecordingMotionDiagnostics {
        let asset = AVURLAsset(url: sourceURL)
        try await validateReadable(asset, sourceURL: sourceURL)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else {
            throw StoryboardError.videoTrackMissing
        }

        let loadedDuration = (try? await asset.load(.duration).seconds) ?? 0
        let fallbackDuration = range?.totalDuration ?? 0
        let totalDuration = (loadedDuration.isFinite && loadedDuration > 0) ? loadedDuration : fallbackDuration
        let effectiveRange: VideoTrimRange
        if let range {
            effectiveRange = VideoTrimRange(
                start: range.start,
                end: range.end,
                totalDuration: totalDuration
            )
        } else {
            effectiveRange = VideoTrimRange.full(duration: totalDuration)
        }

        let naturalSize = try await track.load(.naturalSize)
        let preferredTransform = try await track.load(.preferredTransform)
        let transformedSize = naturalSize.applying(preferredTransform)
        let pixelWidth = max(1, Int(abs(transformedSize.width).rounded()))
        let pixelHeight = max(1, Int(abs(transformedSize.height).rounded()))
        let rawNominalFPS = Double((try? await track.load(.nominalFrameRate)) ?? 0)

        return try analyzeMotionDiagnostics(
            asset: asset,
            track: track,
            range: effectiveRange,
            totalDuration: totalDuration,
            pixelWidth: pixelWidth,
            pixelHeight: pixelHeight,
            rawNominalFPS: rawNominalFPS
        )
    }

    // MARK: - 分镜拼图生成

    static func generate(
        sourceURL: URL,
        range: VideoTrimRange,
        maxFrames: Int,
        events: [RecordingTelemetryEvent],
        precomputedDeltas: [VideoFrameDeltaSample]?,
        showClickMarkers: Bool,
        sourceApp: String?,
        tier: AIImageQualityTier,
        precomputedDiagnostics: RecordingMotionDiagnostics? = nil,
        samplingMode: StoryboardSamplingMode = .event,
        autoCrop: Bool = false,
        cropROI: NormalizedCropROI? = nil,
        includeDiagnosticHeader: Bool = false,
        transcriptSegments: [RecordingTranscriptSegment] = []
    ) async throws -> StoryboardOutput {
        let asset = AVURLAsset(url: sourceURL)
        try await validateReadable(asset, sourceURL: sourceURL)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else {
            throw StoryboardError.videoTrackMissing
        }

        let loadedDuration = (try? await asset.load(.duration).seconds) ?? 0
        let totalDuration = (loadedDuration.isFinite && loadedDuration > 0) ? loadedDuration : range.totalDuration
        let effectiveRange = VideoTrimRange(
            start: range.start,
            end: range.end,
            totalDuration: totalDuration
        )

        let naturalSize = try await track.load(.naturalSize)
        let preferredTransform = try await track.load(.preferredTransform)
        let transformedSize = naturalSize.applying(preferredTransform)
        let framePixelWidth = max(1, Int(abs(transformedSize.width).rounded()))
        let framePixelHeight = max(1, Int(abs(transformedSize.height).rounded()))

        let diagnostics: RecordingMotionDiagnostics?
        let deltas: [VideoFrameDeltaSample]
        if let precomputedDiagnostics {
            diagnostics = precomputedDiagnostics
            deltas = precomputedDeltas ?? precomputedDiagnostics.deltaSamples
        } else if let precomputedDeltas {
            diagnostics = nil
            deltas = precomputedDeltas
        } else {
            let rawNominalFPS = Double((try? await track.load(.nominalFrameRate)) ?? 0)
            let computed = try analyzeMotionDiagnostics(
                asset: asset,
                track: track,
                range: effectiveRange,
                totalDuration: totalDuration,
                pixelWidth: framePixelWidth,
                pixelHeight: framePixelHeight,
                rawNominalFPS: rawNominalFPS
            )
            diagnostics = computed
            deltas = computed.deltaSamples
        }

        let effectiveCropROI: NormalizedCropROI?
        if let cropROI {
            effectiveCropROI = cropROI
        } else if autoCrop {
            effectiveCropROI = diagnostics.flatMap {
                RecordingMotionAnalyzer.suggestFocusedCropROI(
                    in: $0,
                    range: effectiveRange,
                    events: events
                )?.roi
            }
        } else {
            effectiveCropROI = nil
        }

        let plan = StoryboardPlanner.planFrames(
            range: effectiveRange,
            maxFrames: maxFrames,
            events: events,
            deltaSamples: deltas,
            samplingMode: samplingMode,
            hitches: diagnostics?.hitches ?? [],
            transcriptSegments: transcriptSegments
        )
        let frames = plan.frames

        let layoutPixelWidth: Int
        let layoutPixelHeight: Int
        if let effectiveCropROI {
            let roiPixelRect = effectiveCropROI.pixelRect(
                imageWidth: framePixelWidth,
                imageHeight: framePixelHeight
            )
            layoutPixelWidth = max(1, Int(roiPixelRect.width.rounded()))
            layoutPixelHeight = max(1, Int(roiPixelRect.height.rounded()))
        } else {
            layoutPixelWidth = framePixelWidth
            layoutPixelHeight = framePixelHeight
        }

        let layout = StoryboardPlanner.layoutGrid(
            framePixelWidth: layoutPixelWidth,
            framePixelHeight: layoutPixelHeight,
            frameCount: frames.count,
            tier: tier
        )

        let extractedImages = try await extractKeyFrames(
            asset: asset,
            frames: frames,
            cellWidth: layout.cellImageWidth,
            cellHeight: layout.cellImageHeight,
            sourcePixelWidth: framePixelWidth,
            sourcePixelHeight: framePixelHeight,
            cropROI: effectiveCropROI
        )

        let bannerInfo: (text: String, hasHitches: Bool)?
        if includeDiagnosticHeader, let diagnostics {
            bannerInfo = formatDiagnosticBanner(
                diagnostics: diagnostics,
                range: effectiveRange,
                events: events,
                appliedCropROI: effectiveCropROI
            )
        } else {
            bannerInfo = nil
        }

        let bannerHeight = bannerInfo != nil ? diagnosticBannerHeight : 0
        let finalLayout = StoryboardGridLayout(
            columns: layout.columns,
            rows: layout.rows,
            cellImageWidth: layout.cellImageWidth,
            cellImageHeight: layout.cellImageHeight,
            headerHeight: layout.headerHeight,
            gap: layout.gap,
            totalWidth: layout.totalWidth,
            totalHeight: layout.totalHeight + bannerHeight
        )

        let sheetImage = try renderContactSheet(
            frames: frames,
            images: extractedImages,
            layout: layout,
            showClickMarkers: showClickMarkers,
            cropROI: effectiveCropROI,
            diagnosticHeader: bannerInfo?.text,
            diagnosticHasHitches: bannerInfo?.hasHitches ?? false
        )

        let summary = StoryboardPlanner.renderTimelineSummary(
            duration: effectiveRange.trimmedDuration,
            sourceApp: sourceApp,
            frames: frames
        )

        return StoryboardOutput(
            image: sheetImage,
            frames: frames,
            hadVisualMotion: plan.hadVisualMotion,
            layout: finalLayout,
            timelineSummary: summary,
            deltaSamples: deltas,
            diagnostics: diagnostics,
            appliedCropROI: effectiveCropROI
        )
    }

    // MARK: - GIF 分镜拼图生成

    static func generateGIFStoryboard(
        sourceURL: URL,
        maxFrames: Int,
        sourceApp: String?,
        tier: AIImageQualityTier
    ) async throws -> StoryboardOutput {
        try await Task.detached(priority: .userInitiated) {
            try Task.checkCancellation()
            guard let source = CGImageSourceCreateWithURL(sourceURL as CFURL, nil) else {
                throw StoryboardError.assetUnreadable(sourceURL.lastPathComponent)
            }
            let count = CGImageSourceGetCount(source)
            guard count > 0 else {
                throw StoryboardError.assetUnreadable(sourceURL.lastPathComponent)
            }

            var frameStartTimes: [TimeInterval] = []
            frameStartTimes.reserveCapacity(count)
            var totalDuration: TimeInterval = 0
            for index in 0..<count {
                try Task.checkCancellation()
                frameStartTimes.append(totalDuration)
                totalDuration += gifFrameDelay(source: source, index: index)
            }

            if count == 1 {
                guard let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
                    throw StoryboardError.assetUnreadable(sourceURL.lastPathComponent)
                }
                let frame = StoryboardFramePlan(
                    index: 1,
                    timestamp: 0,
                    reason: .start,
                    label: "#1 · 0.0s"
                )
                let layout = StoryboardGridLayout(
                    columns: 1,
                    rows: 1,
                    cellImageWidth: image.width,
                    cellImageHeight: image.height,
                    headerHeight: 0,
                    gap: 0,
                    totalWidth: image.width,
                    totalHeight: image.height
                )
                let summary = StoryboardPlanner.renderTimelineSummary(
                    duration: totalDuration,
                    sourceApp: sourceApp,
                    frames: [frame]
                )
                return StoryboardOutput(
                    image: image,
                    frames: [frame],
                    hadVisualMotion: false,
                    layout: layout,
                    timelineSummary: summary,
                    deltaSamples: []
                )
            }

            let targetCount = min(count, max(2, min(16, maxFrames)))
            var selectedIndices: [Int] = []
            selectedIndices.reserveCapacity(targetCount)
            for step in 0..<targetCount {
                let minAllowed = step
                let maxAllowed = (count - 1) - (targetCount - 1 - step)
                let ideal: Int
                if step == 0 {
                    ideal = 0
                } else if step == targetCount - 1 {
                    ideal = count - 1
                } else {
                    ideal = Int((Double(step) * Double(count - 1) / Double(targetCount - 1)).rounded())
                }
                let clamped = min(maxAllowed, max(minAllowed, ideal))
                if let last = selectedIndices.last, clamped <= last {
                    selectedIndices.append(last + 1)
                } else {
                    selectedIndices.append(clamped)
                }
            }

            var decodedImages: [CGImage?] = []
            decodedImages.reserveCapacity(selectedIndices.count)
            var firstValidImage: CGImage?
            for frameIndex in selectedIndices {
                try Task.checkCancellation()
                let img = CGImageSourceCreateImageAtIndex(source, frameIndex, nil)
                if firstValidImage == nil, let img {
                    firstValidImage = img
                }
                decodedImages.append(img)
            }
            guard let referenceImage = firstValidImage else {
                throw StoryboardError.assetUnreadable(sourceURL.lastPathComponent)
            }

            let frames: [StoryboardFramePlan] = selectedIndices.enumerated().map { offset, frameIndex in
                let timestamp = frameStartTimes[frameIndex]
                let reason: StoryboardFramePlan.Reason
                if offset == 0 {
                    reason = .start
                } else if offset == selectedIndices.count - 1 {
                    reason = .end
                } else {
                    reason = .uniformFallback
                }
                let label = String(format: "#%d · %.2fs", offset + 1, timestamp)
                return StoryboardFramePlan(
                    index: offset + 1,
                    timestamp: timestamp,
                    reason: reason,
                    label: label
                )
            }

            let layout = StoryboardPlanner.layoutGrid(
                framePixelWidth: referenceImage.width,
                framePixelHeight: referenceImage.height,
                frameCount: frames.count,
                tier: tier
            )

            let sheetImage = try renderContactSheet(
                frames: frames,
                images: decodedImages,
                layout: layout,
                showClickMarkers: false
            )

            let summary = StoryboardPlanner.renderTimelineSummary(
                duration: totalDuration,
                sourceApp: sourceApp,
                frames: frames
            )

            return StoryboardOutput(
                image: sheetImage,
                frames: frames,
                hadVisualMotion: true,
                layout: layout,
                timelineSummary: summary,
                deltaSamples: []
            )
        }.value
    }

    private static func gifFrameDelay(source: CGImageSource, index: Int) -> TimeInterval {
        guard let properties = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [String: Any],
              let gifDict = properties[kCGImagePropertyGIFDictionary as String] as? [String: Any] else {
            return 0.1
        }
        if let unclamped = (gifDict[kCGImagePropertyGIFUnclampedDelayTime as String] as? NSNumber)?.doubleValue,
           unclamped.isFinite,
           unclamped >= 0.02 {
            return unclamped
        }
        if let clamped = (gifDict[kCGImagePropertyGIFDelayTime as String] as? NSNumber)?.doubleValue,
           clamped.isFinite,
           clamped >= 0.02 {
            return clamped
        }
        return 0.1
    }

    // MARK: - 内部差分扫描实现

    private static func analyzeMotion(
        asset: AVURLAsset,
        track: AVAssetTrack,
        range: VideoTrimRange
    ) throws -> [VideoFrameDeltaSample] {
        let trimmedDuration = range.trimmedDuration
        guard trimmedDuration > 0 else { return [] }

        let sampleStep = max(motionMinSampleStep, trimmedDuration / Double(motionMaxSamples))

        let reader: AVAssetReader
        do {
            reader = try AVAssetReader(asset: asset)
        } catch {
            return []
        }

        reader.timeRange = CMTimeRange(
            start: CMTime(seconds: range.start, preferredTimescale: 600),
            duration: CMTime(seconds: trimmedDuration, preferredTimescale: 600)
        )

        let outputSettings: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
        ]
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: outputSettings)
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { return [] }
        reader.add(output)

        guard reader.startReading() else {
            return []
        }

        var samples: [VideoFrameDeltaSample] = []
        samples.reserveCapacity(motionMaxSamples)

        var previousGrid: [UInt8]?
        var nextSamplePTS = range.start

        while reader.status == .reading {
            if Task.isCancelled {
                reader.cancelReading()
                throw CancellationError()
            }

            guard let sampleBuffer = output.copyNextSampleBuffer() else {
                break
            }

            let rawPTS = CMSampleBufferGetPresentationTimeStamp(sampleBuffer).seconds
            guard rawPTS.isFinite else { continue }
            guard rawPTS + 0.001 >= nextSamplePTS else { continue }
            guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { continue }

            let (currentGrid, _, _) = downsampleLuminance(pixelBuffer: pixelBuffer)
            guard !currentGrid.isEmpty else { continue }

            let clampedPTS = min(max(range.start, rawPTS), range.end)
            if let prev = previousGrid, prev.count == currentGrid.count {
                let score = meanAbsoluteDelta(prev, currentGrid)
                samples.append(VideoFrameDeltaSample(timestamp: clampedPTS, deltaScore: score))
                if samples.count >= motionMaxSamples {
                    reader.cancelReading()
                    break
                }
            }

            previousGrid = currentGrid
            nextSamplePTS = rawPTS + sampleStep
        }

        if reader.status == .failed && samples.isEmpty {
            return []
        }

        return samples
    }

    private static func analyzeMotionDiagnostics(
        asset: AVURLAsset,
        track: AVAssetTrack,
        range: VideoTrimRange,
        totalDuration: TimeInterval,
        pixelWidth: Int,
        pixelHeight: Int,
        rawNominalFPS: Double
    ) throws -> RecordingMotionDiagnostics {
        let trimmedDuration = range.trimmedDuration
        let effectiveDuration = totalDuration > 0 ? totalDuration : trimmedDuration
        guard trimmedDuration > 0 else {
            let fallbackFPS = (rawNominalFPS.isFinite && rawNominalFPS > 0) ? rawNominalFPS : 30.0
            return RecordingMotionAnalyzer.analyze(
                samples: [],
                durationSeconds: effectiveDuration,
                pixelWidth: pixelWidth,
                pixelHeight: pixelHeight,
                nominalFPS: fallbackFPS,
                actualFrameCount: 0
            )
        }

        let sampleStep: TimeInterval = trimmedDuration <= motionFullScanDurationThreshold
            ? 0.0
            : (trimmedDuration / motionAdaptiveSampleCount)

        let reader: AVAssetReader
        do {
            reader = try AVAssetReader(asset: asset)
        } catch {
            let fallbackFPS = (rawNominalFPS.isFinite && rawNominalFPS > 0) ? rawNominalFPS : 30.0
            return RecordingMotionAnalyzer.analyze(
                samples: [],
                durationSeconds: effectiveDuration,
                pixelWidth: pixelWidth,
                pixelHeight: pixelHeight,
                nominalFPS: fallbackFPS,
                actualFrameCount: 0
            )
        }

        reader.timeRange = CMTimeRange(
            start: CMTime(seconds: range.start, preferredTimescale: 600),
            duration: CMTime(seconds: trimmedDuration, preferredTimescale: 600)
        )

        let outputSettings: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
        ]
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: outputSettings)
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else {
            let fallbackFPS = (rawNominalFPS.isFinite && rawNominalFPS > 0) ? rawNominalFPS : 30.0
            return RecordingMotionAnalyzer.analyze(
                samples: [],
                durationSeconds: effectiveDuration,
                pixelWidth: pixelWidth,
                pixelHeight: pixelHeight,
                nominalFPS: fallbackFPS,
                actualFrameCount: 0
            )
        }
        reader.add(output)
        guard reader.startReading() else {
            let fallbackFPS = (rawNominalFPS.isFinite && rawNominalFPS > 0) ? rawNominalFPS : 30.0
            return RecordingMotionAnalyzer.analyze(
                samples: [],
                durationSeconds: effectiveDuration,
                pixelWidth: pixelWidth,
                pixelHeight: pixelHeight,
                nominalFPS: fallbackFPS,
                actualFrameCount: 0
            )
        }

        let capacityHint = trimmedDuration <= motionFullScanDurationThreshold
            ? min(motionFullScanMaxFrames, 1200)
            : Int(motionAdaptiveSampleCount)
        var samples: [VideoMotionFrameSample] = []
        samples.reserveCapacity(capacityHint)
        var densityGrid = [Double](repeating: 0.0, count: 256)

        var previousGrid: [UInt8]?
        var previousGridWidth = 0
        var previousGridHeight = 0
        var previousTimestamp: TimeInterval?
        var nextSamplePTS = range.start
        var actualFrameCount = 0

        while reader.status == .reading {
            if Task.isCancelled {
                reader.cancelReading()
                throw CancellationError()
            }

            guard let sampleBuffer = output.copyNextSampleBuffer() else {
                break
            }

            let rawPTS = CMSampleBufferGetPresentationTimeStamp(sampleBuffer).seconds
            guard rawPTS.isFinite else { continue }
            actualFrameCount += 1

            if sampleStep > 0 && rawPTS + 0.001 < nextSamplePTS {
                continue
            }

            guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { continue }
            let (currentGrid, gridW, gridH) = downsampleLuminance(pixelBuffer: pixelBuffer)
            guard !currentGrid.isEmpty, gridW > 0, gridH > 0 else { continue }

            let clampedPTS = min(max(range.start, rawPTS), range.end)
            if let prev = previousGrid,
               prev.count == currentGrid.count,
               previousGridWidth == gridW,
               previousGridHeight == gridH,
               let prevTS = previousTimestamp {
                let dt = max(0, clampedPTS - prevTS)
                let diff = computeFrameDiff(
                    prev: prev,
                    curr: currentGrid,
                    width: gridW,
                    height: gridH,
                    densityGrid: &densityGrid
                )
                samples.append(VideoMotionFrameSample(
                    timestamp: clampedPTS,
                    dtSeconds: dt,
                    madScore: diff.madScore,
                    changedRatio: diff.changedRatio,
                    changedBBox: diff.changedBBox
                ))
            } else {
                samples.append(VideoMotionFrameSample(
                    timestamp: clampedPTS,
                    dtSeconds: 0,
                    madScore: 0,
                    changedRatio: 0,
                    changedBBox: nil
                ))
            }

            previousGrid = currentGrid
            previousGridWidth = gridW
            previousGridHeight = gridH
            previousTimestamp = clampedPTS
            if sampleStep > 0 {
                nextSamplePTS = rawPTS + sampleStep
            }

            if samples.count >= motionFullScanMaxFrames {
                reader.cancelReading()
                break
            }
        }

        let resolvedFPS: Double
        if rawNominalFPS.isFinite && rawNominalFPS > 0 {
            resolvedFPS = rawNominalFPS
        } else if trimmedDuration > 0 && actualFrameCount > 0 {
            resolvedFPS = Double(actualFrameCount) / trimmedDuration
        } else {
            resolvedFPS = 30.0
        }

        let motionDensityGrid: [Double]? = densityGrid.contains(where: { $0 > 0 }) ? densityGrid : nil
        return RecordingMotionAnalyzer.analyze(
            samples: samples,
            durationSeconds: effectiveDuration,
            pixelWidth: pixelWidth,
            pixelHeight: pixelHeight,
            nominalFPS: resolvedFPS,
            actualFrameCount: actualFrameCount,
            motionDensityGrid: motionDensityGrid
        )
    }

    private static func downsampleLuminance(pixelBuffer: CVPixelBuffer) -> (grid: [UInt8], width: Int, height: Int) {
        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }

        if CVPixelBufferIsPlanar(pixelBuffer), CVPixelBufferGetPlaneCount(pixelBuffer) >= 1 {
            let width = CVPixelBufferGetWidthOfPlane(pixelBuffer, 0)
            let height = CVPixelBufferGetHeightOfPlane(pixelBuffer, 0)
            let bytesPerRow = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 0)
            guard width > 0, height > 0,
                  let basePtr = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 0)?
                      .assumingMemoryBound(to: UInt8.self) else {
                return ([], 0, 0)
            }

            let (gridW, gridH) = targetMotionGridSize(width: width, height: height)
            var grid = [UInt8](repeating: 0, count: gridW * gridH)
            for row in 0..<gridH {
                let srcY = min(height - 1, (row * height) / gridH)
                let rowPtr = basePtr.advanced(by: srcY * bytesPerRow)
                let rowOffset = row * gridW
                for col in 0..<gridW {
                    let srcX = min(width - 1, (col * width) / gridW)
                    grid[rowOffset + col] = rowPtr[srcX]
                }
            }
            return (grid, gridW, gridH)
        }

        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
        let pixelFormat = CVPixelBufferGetPixelFormatType(pixelBuffer)
        guard width > 0, height > 0,
              pixelFormat == kCVPixelFormatType_32BGRA,
              let basePtr = CVPixelBufferGetBaseAddress(pixelBuffer)?
                  .assumingMemoryBound(to: UInt8.self) else {
            return ([], 0, 0)
        }

        let (gridW, gridH) = targetMotionGridSize(width: width, height: height)
        var grid = [UInt8](repeating: 0, count: gridW * gridH)
        for row in 0..<gridH {
            let srcY = min(height - 1, (row * height) / gridH)
            let rowPtr = basePtr.advanced(by: srcY * bytesPerRow)
            let rowOffset = row * gridW
            for col in 0..<gridW {
                let srcX = min(width - 1, (col * width) / gridW)
                let px = srcX * 4
                let b = Int(rowPtr[px])
                let g = Int(rowPtr[px + 1])
                let r = Int(rowPtr[px + 2])
                grid[rowOffset + col] = UInt8((77 * r + 150 * g + 29 * b) >> 8)
            }
        }
        return (grid, gridW, gridH)
    }

    private static func computeFrameDiff(
        prev: [UInt8],
        curr: [UInt8],
        width: Int,
        height: Int,
        densityGrid: inout [Double]
    ) -> (madScore: Double, changedRatio: Double, changedBBox: NormalizedCropROI?) {
        let count = width * height
        guard count > 0, prev.count == count, curr.count == count else {
            return (0, 0, nil)
        }

        var sumAbsDiff = 0
        var rawChanged = [Bool](repeating: false, count: count)
        for i in 0..<count {
            let diff = abs(Int(prev[i]) - Int(curr[i]))
            sumAbsDiff += diff
            if diff >= pixelDiffThreshold {
                rawChanged[i] = true
            }
        }

        var keptCount = 0
        var minCol = width
        var maxCol = -1
        var minRow = height
        var maxRow = -1

        for row in 0..<height {
            let rowBase = row * width
            for col in 0..<width {
                let idx = rowBase + col
                guard rawChanged[idx] else { continue }

                let hasNeighbor = (row > 0 && rawChanged[idx - width])
                    || (row + 1 < height && rawChanged[idx + width])
                    || (col > 0 && rawChanged[idx - 1])
                    || (col + 1 < width && rawChanged[idx + 1])
                guard hasNeighbor else { continue }

                keptCount += 1
                if col < minCol { minCol = col }
                if col > maxCol { maxCol = col }
                if row < minRow { minRow = row }
                if row > maxRow { maxRow = row }
                if densityGrid.count == 256 {
                    let bx = min(15, (col * 16) / width)
                    let by = min(15, (row * 16) / height)
                    densityGrid[by * 16 + bx] += 1.0
                }
            }
        }

        let madScore = min(1.0, max(0.0, Double(sumAbsDiff) / (Double(count) * 255.0)))
        let changedRatio = min(1.0, max(0.0, Double(keptCount) / Double(count)))
        let changedBBox: NormalizedCropROI?
        if keptCount > 0 && maxCol >= minCol && maxRow >= minRow {
            changedBBox = NormalizedCropROI(
                x: Double(minCol) / Double(width),
                y: Double(minRow) / Double(height),
                width: Double(maxCol - minCol + 1) / Double(width),
                height: Double(maxRow - minRow + 1) / Double(height)
            )
        } else {
            changedBBox = nil
        }

        return (madScore, changedRatio, changedBBox)
    }

    private static func targetMotionGridSize(width: Int, height: Int) -> (Int, Int) {
        let longest = max(width, height)
        guard longest > motionGridMaxEdge else {
            return (max(1, width), max(1, height))
        }
        let scale = Double(motionGridMaxEdge) / Double(longest)
        let gridW = max(1, Int((Double(width) * scale).rounded()))
        let gridH = max(1, Int((Double(height) * scale).rounded()))
        return (gridW, gridH)
    }

    private static func meanAbsoluteDelta(_ a: [UInt8], _ b: [UInt8]) -> Double {
        let count = a.count
        guard count > 0, count == b.count else { return 0 }
        var sum = 0
        for i in 0..<count {
            sum += abs(Int(a[i]) - Int(b[i]))
        }
        return min(1.0, max(0.0, Double(sum) / (Double(count) * 255.0)))
    }

    // MARK: - 选定关键帧精抽

    private static func extractKeyFrames(
        asset: AVURLAsset,
        frames: [StoryboardFramePlan],
        cellWidth: Int,
        cellHeight: Int,
        sourcePixelWidth: Int,
        sourcePixelHeight: Int,
        cropROI: NormalizedCropROI?
    ) async throws -> [CGImage?] {
        let targetMaxSize: CGSize
        if let cropROI {
            let reqW = min(
                Double(max(2, sourcePixelWidth)),
                ceil(Double(max(2, cellWidth)) / max(0.1, cropROI.width))
            )
            let reqH = min(
                Double(max(2, sourcePixelHeight)),
                ceil(Double(max(2, cellHeight)) / max(0.1, cropROI.height))
            )
            targetMaxSize = CGSize(width: max(2.0, reqW), height: max(2.0, reqH))
        } else {
            targetMaxSize = CGSize(width: max(2, cellWidth), height: max(2, cellHeight))
        }

        let preciseGenerator = AVAssetImageGenerator(asset: asset)
        preciseGenerator.appliesPreferredTrackTransform = true
        preciseGenerator.maximumSize = targetMaxSize
        preciseGenerator.requestedTimeToleranceBefore = CMTime(seconds: 0.04, preferredTimescale: 600)
        preciseGenerator.requestedTimeToleranceAfter = CMTime(seconds: 0.04, preferredTimescale: 600)

        let fallbackGenerator = AVAssetImageGenerator(asset: asset)
        fallbackGenerator.appliesPreferredTrackTransform = true
        fallbackGenerator.maximumSize = targetMaxSize
        fallbackGenerator.requestedTimeToleranceBefore = .positiveInfinity
        fallbackGenerator.requestedTimeToleranceAfter = .positiveInfinity

        var results: [CGImage?] = []
        results.reserveCapacity(frames.count)

        for frame in frames {
            try Task.checkCancellation()
            let cmTime = CMTime(seconds: max(0, frame.timestamp), preferredTimescale: 600)
            do {
                let cgImage = try await preciseGenerator.image(at: cmTime).image
                results.append(cropImageIfNeeded(cgImage, roi: cropROI))
            } catch {
                if error is CancellationError { throw error }
                try Task.checkCancellation()

                if let fallbackImage = try? await fallbackGenerator.image(at: cmTime).image {
                    results.append(cropImageIfNeeded(fallbackImage, roi: cropROI))
                } else {
                    let earlierTime = CMTime(seconds: max(0, frame.timestamp - 0.06), preferredTimescale: 600)
                    let lastResort = try? await fallbackGenerator.image(at: earlierTime).image
                    results.append(lastResort.map { cropImageIfNeeded($0, roi: cropROI) })
                }
            }
        }

        return results
    }

    private static func cropImageIfNeeded(_ cgImage: CGImage, roi: NormalizedCropROI?) -> CGImage {
        guard let roi else { return cgImage }
        let cropRect = roi.pixelRect(imageWidth: cgImage.width, imageHeight: cgImage.height)
        return cgImage.cropping(to: cropRect) ?? cgImage
    }

    // MARK: - CoreGraphics 高对比接触表渲染

    private static func formatDiagnosticBanner(
        diagnostics: RecordingMotionDiagnostics,
        range: VideoTrimRange,
        events: [RecordingTelemetryEvent],
        appliedCropROI: NormalizedCropROI?
    ) -> (text: String, hasHitches: Bool) {
        let safeStart = max(0, range.start)
        let safeEnd = max(safeStart, range.end)
        let fps = max(1, Int(diagnostics.nominalFPS.rounded()))
        let durationText = String(format: "%.1fs", max(0, range.trimmedDuration))
        let windowSegments = diagnostics.activeSegments.filter {
            $0.end >= safeStart && $0.start <= safeEnd
        }
        let windowHitches = diagnostics.hitches.filter {
            $0.end >= safeStart && $0.start <= safeEnd
        }
        let windowEvents = events.filter {
            $0.timestamp.isFinite && $0.timestamp >= safeStart && $0.timestamp <= safeEnd
        }

        var parts: [String] = [
            "\(fps)fps",
            durationText,
            "\(windowSegments.count) 活跃段",
        ]
        if windowHitches.isEmpty {
            parts.append("无卡顿")
        } else {
            let maxStallMs = windowHitches.map(\.stallMs).max() ?? 0
            parts.append("⚠️ \(windowHitches.count) 处冻结 \(maxStallMs)ms")
        }
        if appliedCropROI != nil {
            parts.append("局部放大")
        }
        if !windowEvents.isEmpty {
            parts.append("\(windowEvents.count) 次交互")
        }
        return (parts.joined(separator: " · "), !windowHitches.isEmpty)
    }

    private static func renderContactSheet(
        frames: [StoryboardFramePlan],
        images: [CGImage?],
        layout: StoryboardGridLayout,
        showClickMarkers: Bool,
        cropROI: NormalizedCropROI? = nil,
        diagnosticHeader: String? = nil,
        diagnosticHasHitches: Bool = false
    ) throws -> CGImage {
        let trimmedDiagnosticHeader = diagnosticHeader?.trimmingCharacters(in: .whitespacesAndNewlines)
        let activeDiagnosticHeader = (trimmedDiagnosticHeader?.isEmpty == false) ? trimmedDiagnosticHeader : nil
        let bannerOffset = activeDiagnosticHeader != nil ? diagnosticBannerHeight : 0
        let canvasHeightInt = layout.totalHeight + bannerOffset

        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue

        guard let ctx = CGContext(
            data: nil,
            width: layout.totalWidth,
            height: canvasHeightInt,
            bitsPerComponent: 8,
            bytesPerRow: layout.totalWidth * 4,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else {
            throw StoryboardError.renderContextFailed
        }

        let totalHeight = CGFloat(canvasHeightInt)
        let totalWidth = CGFloat(layout.totalWidth)
        let gap = CGFloat(layout.gap)
        let cellW = CGFloat(layout.cellImageWidth)
        let cellH = CGFloat(layout.cellImageHeight)
        let headerH = CGFloat(layout.headerHeight)
        let cellTotalH = headerH + cellH

        // 深灰炭底 #181A1F
        ctx.setFillColor(CGColor(srgbRed: 24.0 / 255.0, green: 26.0 / 255.0, blue: 31.0 / 255.0, alpha: 1.0))
        ctx.fill(CGRect(x: 0, y: 0, width: totalWidth, height: totalHeight))

        if let headerText = activeDiagnosticHeader {
            let hasHitches = diagnosticHasHitches || headerText.contains("⚠️")
            drawDiagnosticBanner(
                headerText,
                hasHitches: hasHitches,
                totalWidth: totalWidth,
                totalHeight: totalHeight,
                gap: gap,
                context: ctx
            )
        }

        let headerBgColor = CGColor(srgbRed: 16.0 / 255.0, green: 18.0 / 255.0, blue: 22.0 / 255.0, alpha: 1.0)
        let headerDividerColor = CGColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 0.10)
        let cellBorderColor = CGColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 0.14)
        let labelFontSize = max(9.0, min(12.0, floor(headerH * 0.44)))
        let labelFont = CTFontCreateUIFontForLanguage(.userFixedPitch, labelFontSize, nil)
            ?? CTFontCreateWithName("Menlo" as CFString, labelFontSize, nil)
        let labelColor = CGColor(srgbRed: 244.0 / 255.0, green: 246.0 / 255.0, blue: 250.0 / 255.0, alpha: 1.0)
        let labelAttrs: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): labelFont,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): labelColor,
        ]
        let ellipsisLine = CTLineCreateWithAttributedString(NSAttributedString(string: "…", attributes: labelAttrs))

        for (index, frame) in frames.enumerated() {
            let row = index / max(1, layout.columns)
            let col = index % max(1, layout.columns)

            let cellX = gap + CGFloat(col) * (cellW + gap)
            let topYDown = CGFloat(bannerOffset) + gap + CGFloat(row) * (cellTotalH + gap)

            // CGContext 默认 Y-up，将自顶向下的行位置换算到底部起点
            let cellBottomY = totalHeight - (topYDown + cellTotalH)
            let headerBottomY = totalHeight - (topYDown + headerH)
            let cellRect = CGRect(x: cellX, y: cellBottomY, width: cellW, height: cellTotalH)
            let headerRect = CGRect(x: cellX, y: headerBottomY, width: cellW, height: headerH)
            let imageRect = CGRect(x: cellX, y: cellBottomY, width: cellW, height: cellH)

            // 1. 顶部深色高对比等宽标头条 (#101216 + 细底线 + 正向白字)
            ctx.setFillColor(headerBgColor)
            ctx.fill(headerRect)

            ctx.setFillColor(headerDividerColor)
            ctx.fill(CGRect(x: headerRect.minX, y: headerRect.minY, width: headerRect.width, height: 1.0))

            drawHeaderLabel(
                frame.label,
                in: headerRect,
                attributes: labelAttrs,
                ellipsisLine: ellipsisLine,
                context: ctx
            )

            // 2. 下方视频画面区（保比例填充居中）
            ctx.setFillColor(headerBgColor)
            ctx.fill(imageRect)

            var drawRect = imageRect
            if index < images.count, let cgImage = images[index] {
                let srcW = CGFloat(max(1, cgImage.width))
                let srcH = CGFloat(max(1, cgImage.height))
                let fillScale = max(imageRect.width / srcW, imageRect.height / srcH)
                let drawW = srcW * fillScale
                let drawH = srcH * fillScale
                drawRect = CGRect(
                    x: imageRect.midX - drawW * 0.5,
                    y: imageRect.midY - drawH * 0.5,
                    width: drawW,
                    height: drawH
                )

                ctx.saveGState()
                ctx.clip(to: imageRect)
                ctx.interpolationQuality = .high
                ctx.draw(cgImage, in: drawRect)
                ctx.restoreGState()
            }

            // 3. 可选拖拽路径箭头 / 点击或双击准星（Y-down 0...1 换算到 Y-up 画布坐标）
            if showClickMarkers,
               let rawStart = frame.dragStartNormalizedPoint,
               let rawEnd = frame.dragEndNormalizedPoint,
               rawStart.x.isFinite, rawStart.y.isFinite,
               rawEnd.x.isFinite, rawEnd.y.isFinite {
                let localStart: CGPoint
                let localEnd: CGPoint
                if let cropROI, cropROI.width > 0, cropROI.height > 0 {
                    localStart = CGPoint(
                        x: (Double(rawStart.x) - cropROI.x) / cropROI.width,
                        y: (Double(rawStart.y) - cropROI.y) / cropROI.height
                    )
                    localEnd = CGPoint(
                        x: (Double(rawEnd.x) - cropROI.x) / cropROI.width,
                        y: (Double(rawEnd.y) - cropROI.y) / cropROI.height
                    )
                } else {
                    localStart = rawStart
                    localEnd = rawEnd
                }
                let minX = min(localStart.x, localEnd.x)
                let maxX = max(localStart.x, localEnd.x)
                let minY = min(localStart.y, localEnd.y)
                let maxY = max(localStart.y, localEnd.y)
                if maxX >= 0.0 && minX <= 1.0 && maxY >= 0.0 && minY <= 1.0 {
                    let startPt = CGPoint(
                        x: drawRect.minX + localStart.x * drawRect.width,
                        y: drawRect.maxY - localStart.y * drawRect.height
                    )
                    let endPt = CGPoint(
                        x: drawRect.minX + localEnd.x * drawRect.width,
                        y: drawRect.maxY - localEnd.y * drawRect.height
                    )
                    drawDragMarker(from: startPt, to: endPt, clippedTo: imageRect, context: ctx)
                }
            } else if showClickMarkers, let rawPoint = frame.clickNormalizedPoint {
                let mappedPoint: CGPoint?
                if let cropROI {
                    mappedPoint = cropROI.mapNormalizedPoint(rawPoint)
                } else {
                    mappedPoint = rawPoint
                }
                if let normalizedPt = mappedPoint {
                    let nx = min(max(0.0, normalizedPt.x), 1.0)
                    let ny = min(max(0.0, normalizedPt.y), 1.0)
                    let markerCenter = CGPoint(
                        x: drawRect.minX + nx * drawRect.width,
                        y: drawRect.maxY - ny * drawRect.height
                    )
                    drawClickMarker(
                        at: markerCenter,
                        clippedTo: imageRect,
                        isDoubleClick: frame.isDoubleClickMarker,
                        context: ctx
                    )
                }
            }

            // 4. 格子 1px 微亮描边
            ctx.saveGState()
            ctx.setStrokeColor(cellBorderColor)
            ctx.setLineWidth(1.0)
            ctx.stroke(cellRect.insetBy(dx: 0.5, dy: 0.5))
            ctx.restoreGState()
        }

        guard let outputImage = ctx.makeImage() else {
            throw StoryboardError.renderContextFailed
        }
        return outputImage
    }

    private static func drawDiagnosticBanner(
        _ text: String,
        hasHitches: Bool,
        totalWidth: CGFloat,
        totalHeight: CGFloat,
        gap: CGFloat,
        context: CGContext
    ) {
        let bannerH = CGFloat(diagnosticBannerHeight)
        let pillHeight: CGFloat = 26.0
        let pillBottomY = totalHeight - bannerH
        let pillWidth = max(16.0, totalWidth - 2.0 * gap)
        let pillRect = CGRect(x: gap, y: pillBottomY, width: pillWidth, height: pillHeight)
        let pillPath = CGPath(roundedRect: pillRect, cornerWidth: 6.0, cornerHeight: 6.0, transform: nil)

        let fillColor = hasHitches
            ? CGColor(srgbRed: 52.0 / 255.0, green: 34.0 / 255.0, blue: 12.0 / 255.0, alpha: 0.96)
            : CGColor(srgbRed: 16.0 / 255.0, green: 18.0 / 255.0, blue: 22.0 / 255.0, alpha: 0.94)
        let borderColor = hasHitches
            ? CGColor(srgbRed: 1.0, green: 179.0 / 255.0, blue: 64.0 / 255.0, alpha: 0.55)
            : CGColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 0.14)

        context.saveGState()
        context.addPath(pillPath)
        context.setFillColor(fillColor)
        context.fillPath()

        let strokePath = CGPath(
            roundedRect: pillRect.insetBy(dx: 0.5, dy: 0.5),
            cornerWidth: 5.5,
            cornerHeight: 5.5,
            transform: nil
        )
        context.addPath(strokePath)
        context.setStrokeColor(borderColor)
        context.setLineWidth(1.0)
        context.strokePath()
        context.restoreGState()

        let baseFont = CTFontCreateUIFontForLanguage(.system, diagnosticBannerFontSize, nil)
            ?? CTFontCreateWithName("HelveticaNeue" as CFString, diagnosticBannerFontSize, nil)
        let featureSettings: [[CFString: Any]] = [[
            kCTFontFeatureTypeIdentifierKey: kNumberSpacingType,
            kCTFontFeatureSelectorIdentifierKey: kMonospacedNumbersSelector,
        ]]
        let descriptor = CTFontDescriptorCreateWithAttributes([
            kCTFontFeatureSettingsAttribute: featureSettings,
        ] as CFDictionary)
        let bannerFont = CTFontCreateCopyWithAttributes(baseFont, diagnosticBannerFontSize, nil, descriptor)
        let textColor = CGColor(srgbRed: 248.0 / 255.0, green: 250.0 / 255.0, blue: 252.0 / 255.0, alpha: 1.0)
        let attrs: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): bannerFont,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): textColor,
        ]
        let ellipsisLine = CTLineCreateWithAttributedString(NSAttributedString(string: "…", attributes: attrs))

        drawHeaderLabel(
            text,
            in: pillRect,
            attributes: attrs,
            ellipsisLine: ellipsisLine,
            context: context,
            horizontalPadding: 10.0
        )
    }

    private static func drawHeaderLabel(
        _ text: String,
        in headerRect: CGRect,
        attributes: [NSAttributedString.Key: Any],
        ellipsisLine: CTLine,
        context: CGContext,
        horizontalPadding: CGFloat = 7.0
    ) {
        let availableWidth = max(4.0, headerRect.width - horizontalPadding * 2.0)

        let fullLine = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attributes))
        let fullWidth = CTLineGetTypographicBounds(fullLine, nil, nil, nil)
        let lineToDraw: CTLine
        if fullWidth > availableWidth {
            lineToDraw = CTLineCreateTruncatedLine(fullLine, Double(availableWidth), .end, ellipsisLine) ?? fullLine
        } else {
            lineToDraw = fullLine
        }

        var ascent: CGFloat = 0
        var descent: CGFloat = 0
        var leading: CGFloat = 0
        CTLineGetTypographicBounds(lineToDraw, &ascent, &descent, &leading)

        let baselineY = headerRect.midY - (ascent - descent) * 0.5
        let textX = headerRect.minX + horizontalPadding

        context.saveGState()
        context.clip(to: headerRect.insetBy(dx: 2.0, dy: 1.0))
        context.textMatrix = .identity
        context.textPosition = CGPoint(x: textX, y: baselineY)
        CTLineDraw(lineToDraw, context)
        context.restoreGState()
    }

    private static func drawDragMarker(
        from startPt: CGPoint,
        to endPt: CGPoint,
        clippedTo imageRect: CGRect,
        context: CGContext
    ) {
        let amberColor = CGColor(srgbRed: 1.0, green: 149.0 / 255.0, blue: 0.0, alpha: 1.0)
        let redColor = CGColor(srgbRed: 1.0, green: 59.0 / 255.0, blue: 48.0 / 255.0, alpha: 1.0)
        let whiteColor = CGColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 0.96)
        let haloColor = CGColor(srgbRed: 0.0, green: 0.0, blue: 0.0, alpha: 0.65)

        let dx = endPt.x - startPt.x
        let dy = endPt.y - startPt.y
        let dist = hypot(dx, dy)

        context.saveGState()
        context.clip(to: imageRect)

        // 路径线：深色对比外晕 + 琥珀橙实线
        if dist >= 1.0 {
            context.setLineCap(.round)
            context.setLineJoin(.round)

            context.setStrokeColor(haloColor)
            context.setLineWidth(5.0)
            context.beginPath()
            context.move(to: startPt)
            context.addLine(to: endPt)
            context.strokePath()

            context.setStrokeColor(amberColor)
            context.setLineWidth(2.6)
            context.beginPath()
            context.move(to: startPt)
            context.addLine(to: endPt)
            context.strokePath()
        }

        // 起点锚点空心环（半径 6pt：暗外晕 + 白边 + 琥珀橙环）
        let startRingRect = CGRect(x: startPt.x - 6.0, y: startPt.y - 6.0, width: 12.0, height: 12.0)
        context.setStrokeColor(haloColor)
        context.setLineWidth(4.8)
        context.strokeEllipse(in: startRingRect)
        context.setStrokeColor(whiteColor)
        context.setLineWidth(3.0)
        context.strokeEllipse(in: startRingRect)
        context.setStrokeColor(amberColor)
        context.setLineWidth(1.8)
        context.strokeEllipse(in: startRingRect)

        // 终点实心三角箭头（沿方向角 ±28°、长 11pt，带深色外描边）+ 红色核心圆点
        if dist >= 2.0 {
            let angle = atan2(dy, dx)
            let arrowLen: CGFloat = 11.0
            let spread: CGFloat = 28.0 * .pi / 180.0
            let wing1 = CGPoint(
                x: endPt.x - arrowLen * cos(angle - spread),
                y: endPt.y - arrowLen * sin(angle - spread)
            )
            let wing2 = CGPoint(
                x: endPt.x - arrowLen * cos(angle + spread),
                y: endPt.y - arrowLen * sin(angle + spread)
            )

            context.beginPath()
            context.move(to: endPt)
            context.addLine(to: wing1)
            context.addLine(to: wing2)
            context.closePath()
            context.setLineJoin(.round)
            context.setStrokeColor(haloColor)
            context.setLineWidth(2.4)
            context.strokePath()

            context.beginPath()
            context.move(to: endPt)
            context.addLine(to: wing1)
            context.addLine(to: wing2)
            context.closePath()
            context.setFillColor(amberColor)
            context.fillPath()
        }

        let endDotHaloRect = CGRect(x: endPt.x - 3.6, y: endPt.y - 3.6, width: 7.2, height: 7.2)
        context.setFillColor(haloColor)
        context.fillEllipse(in: endDotHaloRect)
        let endDotRect = CGRect(x: endPt.x - 2.6, y: endPt.y - 2.6, width: 5.2, height: 5.2)
        context.setFillColor(redColor)
        context.fillEllipse(in: endDotRect)

        context.restoreGState()
    }

    private static func drawClickMarker(
        at center: CGPoint,
        clippedTo imageRect: CGRect,
        isDoubleClick: Bool = false,
        context: CGContext
    ) {
        let whiteRingColor = CGColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 0.96)
        let redColor = CGColor(srgbRed: 1.0, green: 59.0 / 255.0, blue: 48.0 / 255.0, alpha: 1.0)
        let shadowColor = CGColor(srgbRed: 0.0, green: 0.0, blue: 0.0, alpha: 0.45)

        context.saveGState()
        context.clip(to: imageRect)

        if isDoubleClick {
            // 双击双同心红环（半径 14.5pt + 9.0pt，各带白边/暗晕）
            let outerRect = CGRect(x: center.x - 14.5, y: center.y - 14.5, width: 29.0, height: 29.0)
            let innerRect = CGRect(x: center.x - 9.0, y: center.y - 9.0, width: 18.0, height: 18.0)

            context.saveGState()
            context.setShadow(offset: .zero, blur: 3.0, color: shadowColor)
            context.setStrokeColor(whiteRingColor)
            context.setLineWidth(4.0)
            context.strokeEllipse(in: outerRect)
            context.restoreGState()

            context.setStrokeColor(redColor)
            context.setLineWidth(2.2)
            context.strokeEllipse(in: outerRect)

            context.setStrokeColor(whiteRingColor)
            context.setLineWidth(3.6)
            context.strokeEllipse(in: innerRect)

            context.setStrokeColor(redColor)
            context.setLineWidth(2.2)
            context.strokeEllipse(in: innerRect)

            context.setFillColor(redColor)
            context.fillEllipse(in: CGRect(x: center.x - 2.8, y: center.y - 2.8, width: 5.6, height: 5.6))
        } else {
            // 外白环（半径 12px，线宽 2.5px）
            context.saveGState()
            context.setShadow(offset: .zero, blur: 3.0, color: shadowColor)
            context.setStrokeColor(whiteRingColor)
            context.setLineWidth(2.5)
            context.strokeEllipse(in: CGRect(x: center.x - 12.0, y: center.y - 12.0, width: 24.0, height: 24.0))
            context.restoreGState()

            // 内红环（半径 8px，线宽 2.5px）
            context.setStrokeColor(redColor)
            context.setLineWidth(2.5)
            context.strokeEllipse(in: CGRect(x: center.x - 8.0, y: center.y - 8.0, width: 16.0, height: 16.0))

            // 中心小红点（半径 2.5px）
            context.setFillColor(redColor)
            context.fillEllipse(in: CGRect(x: center.x - 2.5, y: center.y - 2.5, width: 5.0, height: 5.0))
        }

        context.restoreGState()
    }

    // MARK: - 资产校验

    private static func validateReadable(_ asset: AVURLAsset, sourceURL: URL) async throws {
        let playable = try? await asset.load(.isPlayable)
        guard playable == true else {
            throw StoryboardError.assetUnreadable(sourceURL.lastPathComponent)
        }
    }
}
