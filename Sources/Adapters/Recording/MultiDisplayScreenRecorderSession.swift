@preconcurrency import AVFoundation
import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import os
@preconcurrency import ScreenCaptureKit

/// 双屏同时录制引擎（双 `SCStream` → `MultiDisplayFrameCompositor` → 单路 `AVAssetWriter` MP4）。
///
/// 关键设计：
/// - 仅在双屏录制期间实例化，停止/取消后随 `SCKScreenRecorder.multiSession` 置空立即释放（待机零开销）；
/// - 仅 `slotIndex == 0` 采集系统声与麦克风，`slotIndex != 0` 强制静音，避免双倍音轨或回声；
/// - 350ms 首帧屏障防止半黑帧入镜；帧率合并门控 + 脏帧尾刷防止 2× 编码负载与静态屏丢帧；
/// - 支持外接屏断连时优雅封盘并保存已录制的可播放 MP4。
final class MultiDisplayScreenRecorderSession: @unchecked Sendable {
    private enum AudioTrack {
        case system
        case microphone

        var logName: String {
            switch self {
            case .system: return "system"
            case .microphone: return "mic"
            }
        }
    }

    private enum DisconnectAction: Sendable {
        case saveAndInterrupt(reason: String, duration: TimeInterval)
        case failAndCleanup(reason: String)
    }

    private let request: ScreenRecordingRequest
    private let layout: MultiDisplayRecordingLayout
    private let effectiveFPS: Int
    private let minEmitIntervalSeconds: Double
    private let onInterruptedAndSaved: @Sendable (RecordingResult, String) -> Void
    private let onAsyncError: @Sendable (String) -> Void

    private let mediaQueue = DispatchQueue(label: "app.snapcut.recording.multi.media", qos: .userInitiated)
    private let compositor: MultiDisplayFrameCompositor
    private let audioLevelMeter = RecordingAudioLevelMeter()
    private let systemAudioNormalizer = AudioFormatNormalizer()
    private let micAudioNormalizer = AudioFormatNormalizer()
    /// 纯净麦克风旁路录音器（仅开启麦克风时实例化，仅 mediaQueue 串行访问）
    private var isolatedMicRecorder: IsolatedMicAudioRecorder?

    // 流集合跨线程（start/stop/cancel/disconnect）受锁保护，防止并发 stopCapture 竞态
    private let streamsLock = OSAllocatedUnfairLock<[SCStream]>(initialState: [])
    private let proxiesLock = OSAllocatedUnfairLock<[MultiStreamDelegateProxy]>(initialState: [])

    // MARK: 编码与同步状态（仅 mediaQueue 内串行读写）

    private var latestFrames: [CVPixelBuffer?]
    private var barrierTimeoutWorkItem: DispatchWorkItem?
    private var barrierTimedOut = false
    private var tailFlushWorkItem: DispatchWorkItem?
    private var hasPendingDirtyFrame = false

    private var isPaused = false
    private var isStopping = false
    private var isCancelled = false
    private var isHandlingDisconnect = false
    private var pauseBeganHostTime: CMTime?
    private var accumulatedPauseOffset: CMTime = .zero
    private var resumeMinRawPTS: CMTime?

    private var sessionStarted = false
    private var firstAdjustedPTS: CMTime?
    private var lastEmittedVideoPTS: CMTime?
    private var firstThumbnail: CGImage?
    private var writtenFrames = 0

    // AVAssetWriter + PixelBufferAdaptor（仅 mediaQueue）
    private var assetWriter: AVAssetWriter?
    private var videoInput: AVAssetWriterInput?
    private var pixelBufferAdaptor: AVAssetWriterInputPixelBufferAdaptor?

    // 音频状态（仅 mediaQueue）
    private var systemAudioInput: AVAssetWriterInput?
    private var micAudioInput: AVAssetWriterInput?
    private var mixedAudioInput: AVAssetWriterInput?
    private var audioMixer: AudioTrackMixer?
    private var lastSystemAudioPTS: CMTime?
    private var lastMicAudioPTS: CMTime?
    private var lastMixedAudioPTS: CMTime?
    private var lastSingleAudioEndPTS: CMTime?
    private var systemAudioPacketsWritten = 0
    private var micAudioPacketsWritten = 0
    private var mixedAudioPacketsWritten = 0
    private var systemAudioAppendFailures = 0
    private var micAudioAppendFailures = 0
    private var mixedAudioAppendFailures = 0
    private var resumeDroppedVideoFrames = 0
    private var resumeDroppedAudioPackets = 0

    private static let firstFrameBarrierTimeoutMs = 350

    init(
        request: ScreenRecordingRequest,
        layout: MultiDisplayRecordingLayout,
        onInterruptedAndSaved: @escaping @Sendable (RecordingResult, String) -> Void,
        onAsyncError: @escaping @Sendable (String) -> Void
    ) {
        self.request = request
        self.layout = layout
        let fps = max(1, request.options.effectiveFPS(isDualDisplay: true))
        self.effectiveFPS = fps
        self.minEmitIntervalSeconds = 0.85 / Double(fps)
        self.onInterruptedAndSaved = onInterruptedAndSaved
        self.onAsyncError = onAsyncError
        self.compositor = MultiDisplayFrameCompositor(layout: layout)
        self.latestFrames = Array(repeating: nil, count: layout.slots.count)
    }

    private var isDualAudioMixing: Bool {
        request.options.captureSystemAudio && request.options.captureMicrophone
    }

    private var audioModeName: String {
        if mixedAudioInput != nil { return "mixed" }
        if systemAudioInput != nil { return "sys" }
        if micAudioInput != nil { return "mic" }
        return "none"
    }

    /// 无锁快读当前音频电平快照（主线程 15Hz 轮询调用）
    func currentAudioLevels() -> (system: Float, microphone: Float) {
        audioLevelMeter.snapshot()
    }

    // MARK: - 生命周期控制

    func start() async throws {
        guard layout.slots.count >= 2 else {
            throw SCKScreenRecorder.RecorderError.displayNotFound
        }

        let content = try await SCShareableContent.excludingDesktopWindows(
            false, onScreenWindowsOnly: true
        )

        var matchedDisplays: [SCDisplay] = []
        matchedDisplays.reserveCapacity(layout.slots.count)
        for slot in layout.slots {
            guard let display = content.displays.first(where: { $0.displayID == slot.displayID }) else {
                throw SCKScreenRecorder.RecorderError.displayNotFound
            }
            matchedDisplays.append(display)
        }

        // 准备目标输出目录并清理同名旧文件
        let dir = request.outputURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        if FileManager.default.fileExists(atPath: request.outputURL.path) {
            try? FileManager.default.removeItem(at: request.outputURL)
        }

        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            mediaQueue.async { [self] in
                do {
                    try self.setupMP4Writer()
                    cont.resume()
                } catch {
                    cont.resume(throwing: error)
                }
            }
        }

        let ownPID = ProcessInfo.processInfo.processIdentifier
        let options = request.options

        var preparedStreams: [(SCStream, MultiStreamDelegateProxy, Int)] = []
        preparedStreams.reserveCapacity(layout.slots.count)

        do {
            for (slotIndex, slot) in layout.slots.enumerated() {
                let display = matchedDisplays[slotIndex]
                let includedIDSet = Set(request.includedOverlayWindowIDsByDisplay[slot.displayID] ?? [])
                var ownExcludedWindows: [SCWindow] = []
                var includedMatched = 0
                for window in content.windows {
                    guard window.owningApplication?.processID == ownPID else { continue }
                    if includedIDSet.contains(window.windowID) {
                        includedMatched += 1
                    } else if window.frame.intersects(display.frame) {
                        ownExcludedWindows.append(window)
                    }
                }
                let isFastPath = ownExcludedWindows.isEmpty
                Log.event(.recording, "recording.multi.overlay.filter", [
                    "slot": "\(slotIndex)",
                    "displayID": "\(slot.displayID)",
                    "mode": isFastPath ? "fastPathEmpty" : "excludingWindows",
                    "fastPath": isFastPath ? "1" : "0",
                    "excluded": "\(ownExcludedWindows.count)",
                    "includedRequested": "\(includedIDSet.count)",
                    "includedMatched": "\(includedMatched)",
                ])
                let filter = SCContentFilter(display: display, excludingWindows: ownExcludedWindows)

                let config = SCStreamConfiguration()
                config.captureResolution = .best
                config.width = slot.capturePixelWidth
                config.height = slot.capturePixelHeight
                config.scalesToFit = true
                config.showsCursor = options.showCursor
                config.pixelFormat = kCVPixelFormatType_32BGRA
                config.colorSpaceName = CGColorSpace.sRGB
                config.queueDepth = 8
                // 同单屏：留出 2% VSync 抖动余量，避免 120Hz ProMotion 屏按严格 1/fps 掉拍
                config.minimumFrameInterval = CMTime(value: 98, timescale: CMTimeScale(max(1, effectiveFPS) * 100))

                if slotIndex == 0 {
                    config.capturesAudio = options.captureSystemAudio
                    if options.captureSystemAudio {
                        config.sampleRate = 48_000
                        config.channelCount = 2
                        config.excludesCurrentProcessAudio = true
                    }
                    config.captureMicrophone = options.captureMicrophone
                } else {
                    config.capturesAudio = false
                    config.captureMicrophone = false
                }

                let proxy = MultiStreamDelegateProxy(
                    owner: self,
                    slotIndex: slotIndex,
                    displayID: slot.displayID
                )
                let scStream = SCStream(filter: filter, configuration: config, delegate: proxy)
                try scStream.addStreamOutput(proxy, type: .screen, sampleHandlerQueue: mediaQueue)
                if slotIndex == 0 {
                    if options.captureSystemAudio {
                        try scStream.addStreamOutput(proxy, type: .audio, sampleHandlerQueue: mediaQueue)
                    }
                    if options.captureMicrophone {
                        try scStream.addStreamOutput(proxy, type: .microphone, sampleHandlerQueue: mediaQueue)
                    }
                }
                preparedStreams.append((scStream, proxy, slotIndex))
            }

            var startedStreams: [SCStream] = []
            var activeProxies: [MultiStreamDelegateProxy] = []
            startedStreams.reserveCapacity(preparedStreams.count)
            activeProxies.reserveCapacity(preparedStreams.count)

            for (scStream, proxy, _) in preparedStreams {
                do {
                    try await scStream.startCapture()
                    startedStreams.append(scStream)
                    activeProxies.append(proxy)
                } catch {
                    for started in startedStreams {
                        try? await started.stopCapture()
                    }
                    throw error
                }
            }

            let finalStreams = startedStreams
            let finalProxies = activeProxies
            streamsLock.withLock { $0 = finalStreams }
            proxiesLock.withLock { $0 = finalProxies }

            mediaQueue.async { [self] in
                guard !isStopping, !isCancelled, !isHandlingDisconnect, !sessionStarted else { return }
                scheduleBarrierTimeoutIfNeeded()
            }
        } catch {
            await cleanupOnFailure()
            throw error
        }
    }

    func pause() async {
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            mediaQueue.async { [self] in
                guard !isPaused, !isStopping, !isCancelled, !isHandlingDisconnect else {
                    cont.resume()
                    return
                }
                isPaused = true
                audioLevelMeter.reset()
                cancelTailFlushWorkItem()

                let nowHost = CMClockGetTime(CMClockGetHostTimeClock())
                pauseBeganHostTime = nowHost
                if sessionStarted, let mixer = audioMixer {
                    let cutoffPTS = CMTimeSubtract(nowHost, accumulatedPauseOffset)
                    writeMixedAudioChunks(mixer.flushForPause(upTo: cutoffPTS))
                }
                cont.resume()
            }
        }
    }

    func resume() async {
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            mediaQueue.async { [self] in
                guard isPaused, !isStopping, !isCancelled, !isHandlingDisconnect else {
                    cont.resume()
                    return
                }
                let nowHost = CMClockGetTime(CMClockGetHostTimeClock())
                if let began = pauseBeganHostTime {
                    let delta = CMTimeSubtract(nowHost, began)
                    if delta > .zero {
                        accumulatedPauseOffset = CMTimeAdd(accumulatedPauseOffset, delta)
                    }
                }
                pauseBeganHostTime = nil
                isPaused = false
                resumeMinRawPTS = CMTimeSubtract(nowHost, CMTime(value: 5, timescale: 1000))
                systemAudioNormalizer.flushState()
                micAudioNormalizer.flushState()
                cont.resume()
            }
        }
    }

    func stop(fallbackDuration: TimeInterval) async throws -> RecordingResult {
        await stopAllStreams()

        return try await withCheckedThrowingContinuation { (cont: CheckedContinuation<RecordingResult, Error>) in
            mediaQueue.async { [self] in
                guard !isStopping, !isCancelled, !isHandlingDisconnect else {
                    cont.resume(throwing: SCKScreenRecorder.RecorderError.notRunning)
                    return
                }
                isStopping = true
                cancelBarrierTimeoutWorkItem()
                cancelTailFlushWorkItem()
                resolvePausedOffsetIfNeeded()

                let nowAdjusted = CMTimeSubtract(
                    CMClockGetTime(CMClockGetHostTimeClock()),
                    accumulatedPauseOffset
                )
                let computedDuration: TimeInterval = {
                    if let first = firstAdjustedPTS {
                        let d = CMTimeSubtract(nowAdjusted, first).seconds
                        if d > 0.05 { return d }
                    }
                    return max(0.1, fallbackDuration)
                }()

                finalizeMP4(endPTS: nowAdjusted, duration: computedDuration, continuation: cont)
            }
        }
    }

    func cancel() async {
        await stopAllStreams()
        await cleanupOnFailure()
    }

    func handleDisplayDisconnected(_ displayID: CGDirectDisplayID, reason: String) async {
        guard layout.slot(forDisplayID: displayID) != nil else { return }

        let action: DisconnectAction? = await withCheckedContinuation { cont in
            mediaQueue.async { [self] in
                guard !isStopping, !isCancelled, !isHandlingDisconnect else {
                    cont.resume(returning: nil)
                    return
                }
                resolvePausedOffsetIfNeeded()
                let nowAdjusted = CMTimeSubtract(
                    CMClockGetTime(CMClockGetHostTimeClock()),
                    accumulatedPauseOffset
                )
                let elapsed = firstAdjustedPTS.map { CMTimeSubtract(nowAdjusted, $0).seconds } ?? 0
                if sessionStarted, writtenFrames > 0, elapsed >= 0.3 {
                    isHandlingDisconnect = true
                    cancelBarrierTimeoutWorkItem()
                    cancelTailFlushWorkItem()
                    cont.resume(returning: .saveAndInterrupt(reason: reason, duration: elapsed))
                } else {
                    isCancelled = true
                    cancelBarrierTimeoutWorkItem()
                    cancelTailFlushWorkItem()
                    cont.resume(returning: .failAndCleanup(reason: reason))
                }
            }
        }

        guard let action else { return }
        switch action {
        case .saveAndInterrupt(let disconnectReason, let elapsed):
            await finishInterruptedDisconnect(fallbackDuration: elapsed, reason: disconnectReason)
        case .failAndCleanup(let disconnectReason):
            await stopAllStreams()
            await cleanupOnFailure()
            onAsyncError(disconnectReason)
        }
    }

    // MARK: - 内部清理与流停止

    private func stopAllStreams() async {
        let toStop = streamsLock.withLock { current -> [SCStream] in
            let copy = current
            current.removeAll()
            return copy
        }
        proxiesLock.withLock { $0.removeAll() }
        for stream in toStop {
            try? await stream.stopCapture()
        }
    }

    private func cleanupOnFailure() async {
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            mediaQueue.async { [self] in
                isCancelled = true
                cancelBarrierTimeoutWorkItem()
                cancelTailFlushWorkItem()
                resetWriterAndAudioState()
                try? FileManager.default.removeItem(at: request.outputURL)
                cont.resume()
            }
        }
    }

    private func resetWriterAndAudioState() {
        audioLevelMeter.reset()
        assetWriter?.cancelWriting()
        assetWriter = nil
        videoInput = nil
        pixelBufferAdaptor = nil
        systemAudioInput = nil
        micAudioInput = nil
        mixedAudioInput = nil
        audioMixer?.reset()
        audioMixer = nil
        lastSystemAudioPTS = nil
        lastMicAudioPTS = nil
        lastMixedAudioPTS = nil
        lastSingleAudioEndPTS = nil
        resumeMinRawPTS = nil
        latestFrames = Array(repeating: nil, count: layout.slots.count)
        systemAudioNormalizer.reset()
        micAudioNormalizer.reset()
        isolatedMicRecorder?.cancelAndDelete()
        isolatedMicRecorder = nil
    }

    private func resolvePausedOffsetIfNeeded() {
        guard isPaused, let began = pauseBeganHostTime else { return }
        let nowHost = CMClockGetTime(CMClockGetHostTimeClock())
        let delta = CMTimeSubtract(nowHost, began)
        if delta > .zero {
            accumulatedPauseOffset = CMTimeAdd(accumulatedPauseOffset, delta)
        }
        pauseBeganHostTime = nil
        isPaused = false
    }

    // MARK: - AVAssetWriter 初始化（mediaQueue）

    private func setupMP4Writer() throws {
        let canvasW = layout.canvasPixelWidth
        let canvasH = layout.canvasPixelHeight
        guard canvasW > 0, canvasH > 0 else {
            throw SCKScreenRecorder.RecorderError.invalidWriter("无效的双屏画布尺寸 \(canvasW)×\(canvasH)")
        }

        let writer = try AVAssetWriter(outputURL: request.outputURL, fileType: .mp4)
        writer.movieFragmentInterval = CMTime(seconds: 5, preferredTimescale: 600)
        writer.shouldOptimizeForNetworkUse = false

        let bitRate = RecordingGeometry.targetMP4BitRate(
            width: canvasW,
            height: canvasH,
            fps: effectiveFPS,
            quality: request.options.quality
        )
        let videoSettings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: canvasW,
            AVVideoHeightKey: canvasH,
            AVVideoColorPropertiesKey: [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2,
            ],
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: bitRate,
                AVVideoExpectedSourceFrameRateKey: effectiveFPS,
                AVVideoMaxKeyFrameIntervalKey: max(effectiveFPS, effectiveFPS * 2),
                AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
                AVVideoAllowFrameReorderingKey: false,
            ],
        ]

        let vInput = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
        vInput.expectsMediaDataInRealTime = true
        guard writer.canAdd(vInput) else {
            throw SCKScreenRecorder.RecorderError.invalidWriter("无法添加双屏合成视频轨道")
        }
        writer.add(vInput)
        videoInput = vInput

        let sourceAttributes: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA),
            kCVPixelBufferWidthKey as String: canvasW,
            kCVPixelBufferHeightKey as String: canvasH,
            kCVPixelBufferMetalCompatibilityKey as String: true,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:],
        ]
        pixelBufferAdaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: vInput,
            sourcePixelBufferAttributes: sourceAttributes
        )

        if isDualAudioMixing {
            let mixInput = AVAssetWriterInput(
                mediaType: .audio,
                outputSettings: RecordingAudioHelpers.makeStereoAACSettings(bitRate: 160_000)
            )
            mixInput.expectsMediaDataInRealTime = true
            if writer.canAdd(mixInput) {
                writer.add(mixInput)
                mixedAudioInput = mixInput
                audioMixer = AudioTrackMixer()
            } else {
                Log.error(.recording, "recording.multi.audioTrackRejected", ["track": "mixed"])
            }
        } else {
            if request.options.captureSystemAudio {
                let aInput = AVAssetWriterInput(
                    mediaType: .audio,
                    outputSettings: RecordingAudioHelpers.makeStereoAACSettings(bitRate: 128_000)
                )
                aInput.expectsMediaDataInRealTime = true
                if writer.canAdd(aInput) {
                    writer.add(aInput)
                    systemAudioInput = aInput
                }
            }

            if request.options.captureMicrophone {
                let mInput = AVAssetWriterInput(
                    mediaType: .audio,
                    outputSettings: RecordingAudioHelpers.makeStereoAACSettings(bitRate: 96_000)
                )
                mInput.expectsMediaDataInRealTime = true
                if writer.canAdd(mInput) {
                    writer.add(mInput)
                    micAudioInput = mInput
                }
            }
        }

        guard writer.startWriting() else {
            let msg = writer.error?.localizedDescription ?? "startWriting 返回 false"
            throw SCKScreenRecorder.RecorderError.invalidWriter(msg)
        }
        assetWriter = writer
        if request.options.captureMicrophone {
            isolatedMicRecorder = IsolatedMicAudioRecorder()
        }

        Log.event(.recording, "recording.multi.setup", [
            "px": "\(canvasW)x\(canvasH)",
            "fps": "\(effectiveFPS)",
            "kbps": "\(bitRate / 1000)",
            "quality": request.options.quality.rawValue,
            "arrangement": layout.arrangement.rawValue,
            "audioMode": audioModeName,
        ])
    }

    // MARK: - 样本回调（mediaQueue）

    fileprivate func handleSampleBuffer(
        _ sampleBuffer: CMSampleBuffer,
        of type: SCStreamOutputType,
        slotIndex: Int
    ) {
        guard !isStopping, !isCancelled, !isHandlingDisconnect, !isPaused, sampleBuffer.isValid else { return }

        switch type {
        case .screen:
            guard slotIndex >= 0, slotIndex < latestFrames.count else { return }
            guard RecordingSampleHelpers.isCompleteVideoFrame(sampleBuffer),
                  let imageBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }

            let rawPTS = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
            guard rawPTS.isValid, rawPTS.isNumeric else { return }
            if let minRaw = resumeMinRawPTS, CMTimeCompare(rawPTS, minRaw) < 0 {
                resumeDroppedVideoFrames += 1
                return
            }

            let adjustedPTS = CMTimeSubtract(rawPTS, accumulatedPauseOffset)
            guard adjustedPTS.isValid, adjustedPTS.isNumeric else { return }

            latestFrames[slotIndex] = imageBuffer

            if !sessionStarted {
                let allSlotsReady = latestFrames.allSatisfy { $0 != nil }
                if allSlotsReady || barrierTimedOut {
                    cancelBarrierTimeoutWorkItem()
                    startSessionAndEmitFirstFrame(at: adjustedPTS)
                } else {
                    scheduleBarrierTimeoutIfNeeded()
                }
                return
            }

            let elapsedSinceLast = lastEmittedVideoPTS.map { CMTimeSubtract(adjustedPTS, $0).seconds } ?? .infinity
            if elapsedSinceLast >= minEmitIntervalSeconds {
                cancelTailFlushWorkItem()
                emitCompositeFrame(at: adjustedPTS)
                if let mixer = audioMixer {
                    writeMixedAudioChunks(mixer.advanceClock(to: adjustedPTS))
                }
            } else {
                hasPendingDirtyFrame = true
                scheduleTailFlushIfNeeded(remainingDelay: minEmitIntervalSeconds - max(0, elapsedSinceLast))
            }

        case .audio:
            guard slotIndex == 0, sessionStarted,
                  systemAudioInput != nil || mixedAudioInput != nil else { return }
            appendAudioBuffer(sampleBuffer, track: .system)

        case .microphone:
            guard slotIndex == 0, sessionStarted,
                  micAudioInput != nil || mixedAudioInput != nil else { return }
            appendAudioBuffer(sampleBuffer, track: .microphone)

        @unknown default:
            break
        }
    }

    // MARK: - 首帧屏障 & 脏帧尾刷（mediaQueue）

    private func scheduleBarrierTimeoutIfNeeded() {
        guard barrierTimeoutWorkItem == nil, !barrierTimedOut, !sessionStarted else { return }
        let workItem = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.handleBarrierTimeout()
        }
        barrierTimeoutWorkItem = workItem
        mediaQueue.asyncAfter(
            deadline: .now() + .milliseconds(Self.firstFrameBarrierTimeoutMs),
            execute: workItem
        )
    }

    private func cancelBarrierTimeoutWorkItem() {
        barrierTimeoutWorkItem?.cancel()
        barrierTimeoutWorkItem = nil
    }

    private func handleBarrierTimeout() {
        barrierTimeoutWorkItem = nil
        barrierTimedOut = true
        guard !isStopping, !isCancelled, !isHandlingDisconnect, !isPaused, !sessionStarted else { return }
        guard latestFrames.contains(where: { $0 != nil }) else { return }

        let nowAdjusted = CMTimeSubtract(
            CMClockGetTime(CMClockGetHostTimeClock()),
            accumulatedPauseOffset
        )
        startSessionAndEmitFirstFrame(at: nowAdjusted)
    }

    private func scheduleTailFlushIfNeeded(remainingDelay: TimeInterval) {
        guard tailFlushWorkItem == nil else { return }
        let delayMs = max(2, Int((remainingDelay * 1000.0).rounded(.up)))
        let workItem = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.handleTailFlush()
        }
        tailFlushWorkItem = workItem
        mediaQueue.asyncAfter(deadline: .now() + .milliseconds(delayMs), execute: workItem)
    }

    private func cancelTailFlushWorkItem() {
        tailFlushWorkItem?.cancel()
        tailFlushWorkItem = nil
        hasPendingDirtyFrame = false
    }

    private func handleTailFlush() {
        tailFlushWorkItem = nil
        guard !isStopping, !isCancelled, !isHandlingDisconnect, !isPaused,
              sessionStarted, hasPendingDirtyFrame else {
            return
        }
        hasPendingDirtyFrame = false

        var pts = CMTimeSubtract(
            CMClockGetTime(CMClockGetHostTimeClock()),
            accumulatedPauseOffset
        )
        if let last = lastEmittedVideoPTS, CMTimeCompare(pts, last) <= 0 {
            pts = CMTimeAdd(last, CMTime(value: 1, timescale: 1000))
        }
        emitCompositeFrame(at: pts)
        if let mixer = audioMixer {
            writeMixedAudioChunks(mixer.advanceClock(to: pts))
        }
    }

    // MARK: - 合成写帧（mediaQueue）

    private func startSessionAndEmitFirstFrame(at pts: CMTime) {
        guard let writer = assetWriter, !sessionStarted else { return }
        writer.startSession(atSourceTime: pts)
        sessionStarted = true
        firstAdjustedPTS = pts
        if let mixer = audioMixer {
            mixer.anchor(at: pts)
        }
        emitCompositeFrame(at: pts, captureThumbnail: true)
    }

    @discardableResult
    private func emitCompositeFrame(at pts: CMTime, captureThumbnail: Bool = false) -> Bool {
        guard let writer = assetWriter,
              writer.status == .writing,
              let vInput = videoInput,
              let adaptor = pixelBufferAdaptor else {
            return false
        }
        if let last = lastEmittedVideoPTS, CMTimeCompare(pts, last) <= 0 {
            return false
        }
        guard vInput.isReadyForMoreMediaData, let pool = adaptor.pixelBufferPool else {
            return false
        }

        var outBuffer: CVPixelBuffer?
        let allocStatus = CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &outBuffer)
        guard allocStatus == kCVReturnSuccess, let outputBuffer = outBuffer else {
            return false
        }

        guard compositor.compose(frames: latestFrames, into: outputBuffer) else {
            return false
        }

        if captureThumbnail || firstThumbnail == nil {
            firstThumbnail = compositor.makeThumbnail(from: outputBuffer)
        }

        if adaptor.append(outputBuffer, withPresentationTime: pts) {
            lastEmittedVideoPTS = pts
            writtenFrames += 1
            hasPendingDirtyFrame = false
            return true
        } else {
            Log.error(.recording, "recording.multi.appendFail", [
                "err": writer.error?.localizedDescription ?? "unknown",
            ])
            return false
        }
    }

    // MARK: - 音频处理（mediaQueue）

    private func appendAudioBuffer(_ sampleBuffer: CMSampleBuffer, track: AudioTrack) {
        guard let writer = assetWriter,
              writer.status == .writing,
              let startPTS = firstAdjustedPTS else { return }

        guard CMSampleBufferDataIsReady(sampleBuffer),
              CMSampleBufferGetNumSamples(sampleBuffer) > 0 else {
            logAudioAppendFailure(track: track, reason: "notReadyOrEmpty")
            return
        }

        let rawPTS = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        if let minRaw = resumeMinRawPTS, CMTimeCompare(rawPTS, minRaw) < 0 {
            resumeDroppedAudioPackets += 1
            return
        }

        let adjustedPTS = CMTimeSubtract(rawPTS, accumulatedPauseOffset)
        guard CMTimeCompare(adjustedPTS, startPTS) >= 0 else { return }

        let normalizer = track == .system ? systemAudioNormalizer : micAudioNormalizer
        guard let normalized = normalizer.normalize(sampleBuffer, presentationTimeStamp: adjustedPTS) else {
            logAudioAppendFailure(track: track, reason: "normalize")
            return
        }

        let level = RecordingAudioLevelMeter.computeNormalizedAudioLevel(from: normalized)
        audioLevelMeter.record(level: level, isSystem: track == .system)

        // 纯净人声旁路分叉：必须在混音之前写入，保证 100% 独立麦克风信号且与视频时间轴同轴
        if track == .microphone {
            isolatedMicRecorder?.append(
                normalizedMicBuffer: normalized,
                adjustedPTS: adjustedPTS,
                startPTS: startPTS
            )
        }

        if let mixer = audioMixer, mixedAudioInput != nil {
            let chunks = mixer.push(
                normalized,
                source: track == .system ? .system : .microphone,
                adjustedPTS: adjustedPTS
            )
            writeMixedAudioChunks(chunks)
            return
        }

        let input: AVAssetWriterInput?
        switch track {
        case .system: input = systemAudioInput
        case .microphone: input = micAudioInput
        }
        guard let input else { return }

        let lastPTS = track == .system ? lastSystemAudioPTS : lastMicAudioPTS
        if let lastPTS, CMTimeCompare(adjustedPTS, lastPTS) <= 0 { return }
        guard input.isReadyForMoreMediaData else { return }

        if input.append(normalized) {
            switch track {
            case .system:
                lastSystemAudioPTS = adjustedPTS
                systemAudioPacketsWritten += 1
            case .microphone:
                lastMicAudioPTS = adjustedPTS
                micAudioPacketsWritten += 1
            }
            let frames = CMSampleBufferGetNumSamples(normalized)
            let packetDuration = CMTimeMultiply(
                CMTime(value: 1, timescale: 48_000),
                multiplier: Int32(clamping: max(1, frames))
            )
            lastSingleAudioEndPTS = CMTimeAdd(adjustedPTS, packetDuration)
        } else {
            logAudioAppendFailure(
                track: track,
                reason: writer.error?.localizedDescription ?? "appendFalse"
            )
        }
    }

    private func writeMixedAudioChunks(_ chunks: [CMSampleBuffer]) {
        guard !chunks.isEmpty else { return }
        guard let writer = assetWriter,
              writer.status == .writing,
              let mixedInput = mixedAudioInput else { return }
        for chunk in chunks {
            let pts = CMSampleBufferGetPresentationTimeStamp(chunk)
            if let last = lastMixedAudioPTS, CMTimeCompare(pts, last) <= 0 { continue }
            guard mixedInput.isReadyForMoreMediaData else {
                logMixedAudioThrottled(reason: "notReady")
                break
            }
            if mixedInput.append(chunk) {
                lastMixedAudioPTS = pts
                mixedAudioPacketsWritten += 1
            } else {
                logMixedAudioThrottled(reason: writer.error?.localizedDescription ?? "appendFalse")
            }
        }
    }

    private func logMixedAudioThrottled(reason: String) {
        mixedAudioAppendFailures += 1
        let count = mixedAudioAppendFailures
        guard count <= 3 || count % 50 == 0 else { return }
        Log.error(.recording, "recording.multi.audioAppendFail", [
            "track": "mixed",
            "err": reason,
            "n": "\(count)",
        ])
    }

    private func logAudioAppendFailure(track: AudioTrack, reason: String) {
        switch track {
        case .system: systemAudioAppendFailures += 1
        case .microphone: micAudioAppendFailures += 1
        }
        let count = track == .system ? systemAudioAppendFailures : micAudioAppendFailures
        guard count <= 3 || count % 50 == 0 else { return }
        Log.error(.recording, "recording.multi.audioAppendFail", [
            "track": track.logName,
            "err": reason,
            "n": "\(count)",
        ])
    }

    // MARK: - 断连优雅降级与收尾

    fileprivate func handleStreamError(_ error: Error, displayID: CGDirectDisplayID) {
        let errorMessage = error.localizedDescription
        mediaQueue.async { [self] in
            guard !isStopping, !isCancelled, !isHandlingDisconnect else { return }
            let displayMissing = !Self.isDisplayActive(displayID)
            resolvePausedOffsetIfNeeded()
            let nowAdjusted = CMTimeSubtract(
                CMClockGetTime(CMClockGetHostTimeClock()),
                accumulatedPauseOffset
            )
            let elapsed = firstAdjustedPTS.map { CMTimeSubtract(nowAdjusted, $0).seconds } ?? 0

            if displayMissing, sessionStarted, writtenFrames > 0, elapsed >= 0.3 {
                isHandlingDisconnect = true
                cancelBarrierTimeoutWorkItem()
                cancelTailFlushWorkItem()
                let reason = "外接显示器已断开，已自动保存已录制内容"
                Task { [self] in
                    await self.finishInterruptedDisconnect(fallbackDuration: elapsed, reason: reason)
                }
            } else {
                isCancelled = true
                cancelBarrierTimeoutWorkItem()
                cancelTailFlushWorkItem()
                Task { [self] in
                    await self.stopAllStreams()
                    await self.cleanupOnFailure()
                    self.onAsyncError(errorMessage)
                }
            }
        }
    }

    private func finishInterruptedDisconnect(fallbackDuration: TimeInterval, reason: String) async {
        await stopAllStreams()
        do {
            let result = try await withCheckedThrowingContinuation { (cont: CheckedContinuation<RecordingResult, Error>) in
                mediaQueue.async { [self] in
                    let nowAdjusted = CMTimeSubtract(
                        CMClockGetTime(CMClockGetHostTimeClock()),
                        accumulatedPauseOffset
                    )
                    let duration: TimeInterval = {
                        if let first = firstAdjustedPTS {
                            let d = CMTimeSubtract(nowAdjusted, first).seconds
                            if d > 0.05 { return d }
                        }
                        return max(0.1, fallbackDuration)
                    }()
                    finalizeMP4(endPTS: nowAdjusted, duration: duration, continuation: cont)
                }
            }
            Log.event(.recording, "recording.multi.interruptedSaved", [
                "frames": "\(result.frameCount)",
                "duration": String(format: "%.2f", result.duration),
                "bytes": "\(result.fileSizeBytes)",
            ])
            onInterruptedAndSaved(result, reason)
        } catch {
            await cleanupOnFailure()
            onAsyncError(error.localizedDescription)
        }
    }

    private static func isDisplayActive(_ displayID: CGDirectDisplayID) -> Bool {
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(0, nil, &count) == .success, count > 0 else {
            return false
        }
        var activeIDs = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetActiveDisplayList(count, &activeIDs, &count) == .success else {
            return false
        }
        return activeIDs.prefix(Int(count)).contains(displayID)
    }

    // MARK: - MP4 封盘（mediaQueue）

    private func finalizeMP4(
        endPTS: CMTime,
        duration: TimeInterval,
        continuation: CheckedContinuation<RecordingResult, Error>
    ) {
        guard let writer = assetWriter else {
            continuation.resume(throwing: SCKScreenRecorder.RecorderError.emptyRecording)
            return
        }
        audioLevelMeter.reset()

        guard sessionStarted, writtenFrames > 0 else {
            resetWriterAndAudioState()
            try? FileManager.default.removeItem(at: request.outputURL)
            continuation.resume(throwing: SCKScreenRecorder.RecorderError.emptyRecording)
            return
        }

        let candidateEndPTS: CMTime
        if let last = lastEmittedVideoPTS, CMTimeCompare(endPTS, last) > 0 {
            candidateEndPTS = endPTS
        } else if let last = lastEmittedVideoPTS {
            candidateEndPTS = CMTimeAdd(last, CMTime(value: 1, timescale: CMTimeScale(effectiveFPS)))
        } else {
            candidateEndPTS = endPTS
        }

        if isDualAudioMixing, writer.status == .writing, let mixer = audioMixer {
            writeMixedAudioChunks(mixer.flushFinal(upTo: candidateEndPTS))
        }

        var safeEndPTS = candidateEndPTS
        if let mixedEnd = audioMixer?.lastEmittedEndPTS, CMTimeCompare(mixedEnd, safeEndPTS) > 0 {
            safeEndPTS = mixedEnd
        }
        if let singleEnd = lastSingleAudioEndPTS, CMTimeCompare(singleEnd, safeEndPTS) > 0 {
            safeEndPTS = singleEnd
        }

        if writer.status == .writing,
           let last = lastEmittedVideoPTS,
           CMTimeSubtract(safeEndPTS, last).seconds > 0.12,
           latestFrames.contains(where: { $0 != nil }) {
            emitCompositeFrame(at: safeEndPTS)
        }
        latestFrames = Array(repeating: nil, count: layout.slots.count)

        let mixerStats = audioMixer?.stats
        let audioMode = audioModeName
        let mixedChunks = mixedAudioPacketsWritten
        let resumeDrops = resumeDroppedAudioPackets + resumeDroppedVideoFrames

        guard writer.status == .writing else {
            let err = writer.error
                ?? SCKScreenRecorder.RecorderError.invalidWriter("写入器已终止（状态 \(writer.status.rawValue)）")
            resetWriterAndAudioState()
            try? FileManager.default.removeItem(at: request.outputURL)
            continuation.resume(throwing: err)
            return
        }

        videoInput?.markAsFinished()
        systemAudioInput?.markAsFinished()
        micAudioInput?.markAsFinished()
        mixedAudioInput?.markAsFinished()
        writer.endSession(atSourceTime: safeEndPTS)

        audioMixer?.reset()
        audioMixer = nil
        mixedAudioInput = nil
        lastMixedAudioPTS = nil
        resumeMinRawPTS = nil

        let url = request.outputURL
        let width = layout.canvasPixelWidth
        let height = layout.canvasPixelHeight
        let frames = writtenFrames
        let sysPkts = isDualAudioMixing ? (mixerStats?.sysPacketsPushed ?? systemAudioPacketsWritten) : systemAudioPacketsWritten
        let micPkts = isDualAudioMixing ? (mixerStats?.micPacketsPushed ?? micAudioPacketsWritten) : micAudioPacketsWritten
        let silenceChunks = mixerStats?.silenceFallbackChunks ?? 0
        let lateDrops = mixerStats?.latePacketsDropped ?? 0
        let clipped = mixerStats?.clippedSamples ?? 0
        let thumb = firstThumbnail
        let isTemp = request.isTemporaryFile

        systemAudioNormalizer.reset()
        micAudioNormalizer.reset()
        let isolatedMicURL = isolatedMicRecorder?.finish()
        isolatedMicRecorder = nil

        nonisolated(unsafe) let finishedWriter = writer
        writer.finishWriting {
            if finishedWriter.status == .completed {
                let bytes = RecordingSampleHelpers.fileSize(at: url)
                Log.event(.recording, "recording.multi.finalize", [
                    "frames": "\(frames)",
                    "duration": String(format: "%.2f", duration),
                    "bytes": "\(bytes)",
                    "sysAudioPkts": "\(sysPkts)",
                    "micAudioPkts": "\(micPkts)",
                    "audioMode": audioMode,
                    "mixedChunks": "\(mixedChunks)",
                    "silenceChunks": "\(silenceChunks)",
                    "lateDrops": "\(lateDrops)",
                    "resumeDrops": "\(resumeDrops)",
                    "clipped": "\(clipped)",
                ])
                continuation.resume(returning: RecordingResult(
                    format: .mp4,
                    fileURL: url,
                    pixelWidth: width,
                    pixelHeight: height,
                    duration: duration,
                    fileSizeBytes: bytes,
                    frameCount: frames,
                    thumbnail: thumb,
                    isTemporaryFile: isTemp,
                    isolatedMicAudioURL: isolatedMicURL
                ))
            } else {
                if let isolatedMicURL {
                    try? FileManager.default.removeItem(at: isolatedMicURL)
                }
                let err = finishedWriter.error
                    ?? SCKScreenRecorder.RecorderError.invalidWriter("finishWriting 失败")
                continuation.resume(throwing: err)
            }
        }
    }
}

private final class MultiStreamDelegateProxy: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    private weak var owner: MultiDisplayScreenRecorderSession?
    private let slotIndex: Int
    private let displayID: CGDirectDisplayID

    init(
        owner: MultiDisplayScreenRecorderSession,
        slotIndex: Int,
        displayID: CGDirectDisplayID
    ) {
        self.owner = owner
        self.slotIndex = slotIndex
        self.displayID = displayID
    }

    func stream(
        _ stream: SCStream,
        didOutputSampleBuffer sampleBuffer: CMSampleBuffer,
        of type: SCStreamOutputType
    ) {
        owner?.handleSampleBuffer(sampleBuffer, of: type, slotIndex: slotIndex)
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        owner?.handleStreamError(error, displayID: displayID)
    }
}
