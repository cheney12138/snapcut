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

    // MARK: - 分镜拼图生成

    static func generate(
        sourceURL: URL,
        range: VideoTrimRange,
        maxFrames: Int,
        events: [RecordingTelemetryEvent],
        precomputedDeltas: [VideoFrameDeltaSample]?,
        showClickMarkers: Bool,
        sourceApp: String?,
        tier: AIImageQualityTier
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

        let deltas: [VideoFrameDeltaSample]
        if let precomputedDeltas {
            deltas = precomputedDeltas
        } else {
            deltas = try analyzeMotion(asset: asset, track: track, range: effectiveRange)
        }

        let plan = StoryboardPlanner.planFrames(
            range: effectiveRange,
            maxFrames: maxFrames,
            events: events,
            deltaSamples: deltas
        )
        let frames = plan.frames
        let layout = StoryboardPlanner.layoutGrid(
            framePixelWidth: framePixelWidth,
            framePixelHeight: framePixelHeight,
            frameCount: frames.count,
            tier: tier
        )

        let extractedImages = try await extractKeyFrames(
            asset: asset,
            frames: frames,
            cellWidth: layout.cellImageWidth,
            cellHeight: layout.cellImageHeight
        )

        let sheetImage = try renderContactSheet(
            frames: frames,
            images: extractedImages,
            layout: layout,
            showClickMarkers: showClickMarkers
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
            layout: layout,
            timelineSummary: summary,
            deltaSamples: deltas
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

            let targetCount = min(count, max(2, min(8, maxFrames)))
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

            let currentGrid = downsampleLuminance(pixelBuffer: pixelBuffer)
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

    private static func downsampleLuminance(pixelBuffer: CVPixelBuffer) -> [UInt8] {
        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }

        if CVPixelBufferIsPlanar(pixelBuffer), CVPixelBufferGetPlaneCount(pixelBuffer) >= 1 {
            let width = CVPixelBufferGetWidthOfPlane(pixelBuffer, 0)
            let height = CVPixelBufferGetHeightOfPlane(pixelBuffer, 0)
            let bytesPerRow = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 0)
            guard width > 0, height > 0,
                  let basePtr = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 0)?
                      .assumingMemoryBound(to: UInt8.self) else {
                return []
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
            return grid
        }

        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
        let pixelFormat = CVPixelBufferGetPixelFormatType(pixelBuffer)
        guard width > 0, height > 0,
              pixelFormat == kCVPixelFormatType_32BGRA,
              let basePtr = CVPixelBufferGetBaseAddress(pixelBuffer)?
                  .assumingMemoryBound(to: UInt8.self) else {
            return []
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
        return grid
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
        cellHeight: Int
    ) async throws -> [CGImage?] {
        let targetMaxSize = CGSize(width: max(2, cellWidth), height: max(2, cellHeight))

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
                results.append(cgImage)
            } catch {
                if error is CancellationError { throw error }
                try Task.checkCancellation()

                if let fallbackImage = try? await fallbackGenerator.image(at: cmTime).image {
                    results.append(fallbackImage)
                } else {
                    let earlierTime = CMTime(seconds: max(0, frame.timestamp - 0.06), preferredTimescale: 600)
                    let lastResort = try? await fallbackGenerator.image(at: earlierTime).image
                    results.append(lastResort)
                }
            }
        }

        return results
    }

    // MARK: - CoreGraphics 高对比接触表渲染

    private static func renderContactSheet(
        frames: [StoryboardFramePlan],
        images: [CGImage?],
        layout: StoryboardGridLayout,
        showClickMarkers: Bool
    ) throws -> CGImage {
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue

        guard let ctx = CGContext(
            data: nil,
            width: layout.totalWidth,
            height: layout.totalHeight,
            bitsPerComponent: 8,
            bytesPerRow: layout.totalWidth * 4,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else {
            throw StoryboardError.renderContextFailed
        }

        let totalHeight = CGFloat(layout.totalHeight)
        let totalWidth = CGFloat(layout.totalWidth)
        let gap = CGFloat(layout.gap)
        let cellW = CGFloat(layout.cellImageWidth)
        let cellH = CGFloat(layout.cellImageHeight)
        let headerH = CGFloat(layout.headerHeight)
        let cellTotalH = headerH + cellH

        // 深灰炭底 #181A1F
        ctx.setFillColor(CGColor(srgbRed: 24.0 / 255.0, green: 26.0 / 255.0, blue: 31.0 / 255.0, alpha: 1.0))
        ctx.fill(CGRect(x: 0, y: 0, width: totalWidth, height: totalHeight))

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
            let topYDown = gap + CGFloat(row) * (cellTotalH + gap)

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

            // 3. 可选点击双环准星（Y-down 0...1 换算到 Y-up 画布坐标）
            if showClickMarkers, let normalizedPt = frame.clickNormalizedPoint {
                let nx = min(max(0.0, normalizedPt.x), 1.0)
                let ny = min(max(0.0, normalizedPt.y), 1.0)
                let markerCenter = CGPoint(
                    x: drawRect.minX + nx * drawRect.width,
                    y: drawRect.maxY - ny * drawRect.height
                )
                drawClickMarker(at: markerCenter, clippedTo: imageRect, context: ctx)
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

    private static func drawHeaderLabel(
        _ text: String,
        in headerRect: CGRect,
        attributes: [NSAttributedString.Key: Any],
        ellipsisLine: CTLine,
        context: CGContext
    ) {
        let horizontalPadding: CGFloat = 7.0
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

    private static func drawClickMarker(
        at center: CGPoint,
        clippedTo imageRect: CGRect,
        context: CGContext
    ) {
        let whiteRingColor = CGColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 0.96)
        let redColor = CGColor(srgbRed: 1.0, green: 59.0 / 255.0, blue: 48.0 / 255.0, alpha: 1.0)
        let shadowColor = CGColor(srgbRed: 0.0, green: 0.0, blue: 0.0, alpha: 0.45)

        context.saveGState()
        context.clip(to: imageRect)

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
