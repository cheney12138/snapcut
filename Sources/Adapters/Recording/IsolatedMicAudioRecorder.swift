import AVFoundation
import CoreMedia
import Foundation
import os

/// 纯净麦克风旁路录音器（零 AppKit 依赖、零额外权限，`append`/`finish`/`cancelAndDelete` 由调用方在 `mediaQueue` 串行访问）。
///
/// 当 MP4 录制开启麦克风（尤其是「系统声 + 麦克风」实时混音）时，同步分叉一份
/// 16kHz / 1ch / Int16 的纯净人声临时 WAV 文件，严格与视频时间轴（已扣除暂停时长）对齐，
/// 仅供录制结束后的本地离线语音转写使用，使用后由上层或 `deinit` 负责清理。
/// 所有磁盘 I/O 均通过 1 秒内存分块批量卸载到独立 `.utility` 串行队列，绝不阻塞 `mediaQueue`。
/// 任何格式不符或 I/O 异常均静默降级，绝不影响主视频录制。
final class IsolatedMicAudioRecorder: @unchecked Sendable {
    private static let inputSampleRate = 48_000.0
    private static let inputChannels: UInt32 = 2
    private static let outputSampleRate = 16_000.0
    private static let decimationFactor = 3
    private static let flushThresholdSamples = 16_000 // 1.0s @ 16kHz = 32 KB
    private static let maxQueuedChunks = 32 // 约 32s / 1 MB 内存背压上限，防止磁盘异常卡死导致 RAM 无限增长
    private static let maxGapSamples: Int64 = 16_000 * 600 // 最多补齐 10 分钟空洞，防止异常 PTS 写爆磁盘
    private static let minPeakThreshold: Float = 0.0015

    private struct SyncState {
        var ioFailed = false
        var isCancelled = false
        var queuedChunks = 0
    }

    private enum WritePayload: Sendable {
        case samples([Int16])
        case silence(Int64)
    }

    /// 仅在 `ioQueue` 上读写的磁盘写入器状态，避免 `ioQueue.async` 持有 `IsolatedMicAudioRecorder` 强引用，
    /// 并确保未显式调用 `finish()`/`cancelAndDelete()` 时能在最后一个在途写操作完成后安全清理临时文件。
    private final class IOWriterState: @unchecked Sendable {
        private let outputURL: URL
        private let outputFormat: AVAudioFormat
        private var audioFile: AVAudioFile?
        private var fileCreated = false
        private var reusableBuffer: AVAudioPCMBuffer?
        private var ownershipTransferred = false

        var hasCreatedFile: Bool { fileCreated }

        init(outputURL: URL, outputFormat: AVAudioFormat) {
            self.outputURL = outputURL
            self.outputFormat = outputFormat
        }

        deinit {
            audioFile = nil
            reusableBuffer = nil
            if fileCreated && !ownershipTransferred {
                try? FileManager.default.removeItem(at: outputURL)
            }
        }

        func write(_ payload: WritePayload) -> Bool {
            guard ensureFileOpen() else { return false }
            switch payload {
            case .samples(let samples):
                return writeSamples(samples)
            case .silence(let frames):
                return writeSilence(frames: frames)
            }
        }

        func closeFile() {
            audioFile = nil
            reusableBuffer = nil
        }

        func markOwnershipTransferred() {
            ownershipTransferred = true
        }

        func closeAndDelete() {
            audioFile = nil
            reusableBuffer = nil
            if !ownershipTransferred && fileCreated {
                try? FileManager.default.removeItem(at: outputURL)
            }
            fileCreated = false
        }

        private func ensureFileOpen() -> Bool {
            if audioFile != nil { return true }
            do {
                if FileManager.default.fileExists(atPath: outputURL.path) {
                    try? FileManager.default.removeItem(at: outputURL)
                }
                let file = try AVAudioFile(
                    forWriting: outputURL,
                    settings: outputFormat.settings,
                    commonFormat: .pcmFormatInt16,
                    interleaved: true
                )
                audioFile = file
                fileCreated = true
                return true
            } catch {
                closeAndDelete()
                return false
            }
        }

        private func ensureReusableBuffer(frameCapacity: AVAudioFrameCount) -> AVAudioPCMBuffer? {
            if let existing = reusableBuffer, existing.frameCapacity >= frameCapacity {
                return existing
            }
            let targetCapacity = max(frameCapacity, AVAudioFrameCount(IsolatedMicAudioRecorder.flushThresholdSamples))
            guard let buffer = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: targetCapacity) else {
                return nil
            }
            reusableBuffer = buffer
            return buffer
        }

        private func writeSamples(_ samples: [Int16]) -> Bool {
            let count = samples.count
            guard count > 0, let file = audioFile else { return true }
            guard let buffer = ensureReusableBuffer(frameCapacity: AVAudioFrameCount(count)),
                  let dst = buffer.int16ChannelData?[0] else {
                return false
            }
            samples.withUnsafeBufferPointer { src in
                guard let base = src.baseAddress else { return }
                memcpy(dst, base, count * MemoryLayout<Int16>.size)
            }
            buffer.frameLength = AVAudioFrameCount(count)
            do {
                try file.write(from: buffer)
                return true
            } catch {
                return false
            }
        }

        private func writeSilence(frames: Int64) -> Bool {
            guard frames > 0, let file = audioFile else { return true }
            let chunkCap = AVAudioFrameCount(IsolatedMicAudioRecorder.flushThresholdSamples)
            guard let buffer = ensureReusableBuffer(frameCapacity: chunkCap),
                  let dst = buffer.int16ChannelData?[0] else {
                return false
            }
            let chunkFrames = min(Int64(chunkCap), frames)
            memset(dst, 0, Int(chunkFrames) * MemoryLayout<Int16>.size)

            var remaining = frames
            while remaining > 0 {
                let count = min(Int64(chunkCap), remaining)
                buffer.frameLength = AVAudioFrameCount(count)
                do {
                    try file.write(from: buffer)
                    remaining -= count
                } catch {
                    return false
                }
            }
            return true
        }
    }

    let outputURL: URL
    private let ioQueue = DispatchQueue(label: "com.snapcut.isolated-mic.io", qos: .utility)
    private let syncState = OSAllocatedUnfairLock(initialState: SyncState())
    private let writerState: IOWriterState?

    // 以下状态仅在调用方 `mediaQueue` 上读写
    private var isInvalidated = false
    private var ownershipTransferred = false
    private var writtenSamples: Int64 = 0
    private var maxAbsSample: Float = 0

    // 可复用 AudioBufferList 缓冲区，避免每 10ms 音频包堆分配
    private var audioBufferListStorage: UnsafeMutableRawPointer?
    private var audioBufferListCapacity = 0

    // 1 秒内存暂存缓冲（满 16,000 样本整块异步刷盘）
    private var pendingSamples: [Int16]

    // 48kHz -> 16kHz 整除余数缓存（最多 2 帧），消除跨包截断误差；遇到空洞/重叠立即清零
    private var residualCount = 0
    private var residualMono0: Float = 0
    private var residualMono1: Float = 0

    init() {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("snapcut-mic-\(UUID().uuidString).wav", isDirectory: false)
        self.outputURL = url
        if let format = AVAudioFormat(
            commonFormat: .pcmFormatInt16,
            sampleRate: Self.outputSampleRate,
            channels: 1,
            interleaved: true
        ) {
            self.writerState = IOWriterState(outputURL: url, outputFormat: format)
        } else {
            self.writerState = nil
        }
        var buffer = [Int16]()
        buffer.reserveCapacity(Self.flushThresholdSamples)
        self.pendingSamples = buffer
    }

    deinit {
        audioBufferListStorage?.deallocate()
        audioBufferListStorage = nil
        audioBufferListCapacity = 0
        if !ownershipTransferred {
            syncState.withLock { $0.isCancelled = true }
        }
    }

    /// 追加一包经 `AudioFormatNormalizer` 归一化后的麦克风音频（`48kHz / 2ch / Float32 / 非交错`）。
    func append(normalizedMicBuffer sampleBuffer: CMSampleBuffer, adjustedPTS: CMTime, startPTS: CMTime) {
        guard !isInvalidated,
              !ownershipTransferred,
              writerState != nil,
              CMSampleBufferDataIsReady(sampleBuffer) else {
            return
        }

        if syncState.withLock({ $0.ioFailed || $0.isCancelled }) {
            handleAsyncFailure()
            return
        }

        let inFrames = CMSampleBufferGetNumSamples(sampleBuffer)
        guard inFrames > 0 else { return }

        guard adjustedPTS.isValid, adjustedPTS.isNumeric,
              startPTS.isValid, startPTS.isNumeric else {
            return
        }

        let relSec = CMTimeGetSeconds(CMTimeSubtract(adjustedPTS, startPTS))
        guard relSec.isFinite else { return }

        // 防御式校验：严格要求 48kHz / 2ch / Float32 / 非交错 LPCM
        guard let formatDescription = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbdPtr = CMAudioFormatDescriptionGetStreamBasicDescription(formatDescription) else {
            return
        }
        let asbd = asbdPtr.pointee
        guard asbd.mFormatID == kAudioFormatLinearPCM,
              (asbd.mFormatFlags & kAudioFormatFlagIsFloat) != 0,
              (asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0,
              asbd.mBitsPerChannel == 32,
              asbd.mChannelsPerFrame == Self.inputChannels,
              abs(asbd.mSampleRate - Self.inputSampleRate) < 1.0 else {
            return
        }

        let targetIdx = Int64((relSec * Self.outputSampleRate).rounded())
        var skipInFrames = 0
        var needsSilenceGap: Int64 = 0

        if targetIdx > writtenSamples {
            let gap = targetIdx - writtenSamples
            guard gap <= Self.maxGapSamples else { return }
            needsSilenceGap = gap
            residualCount = 0
        } else if targetIdx < writtenSamples {
            let overlapOut = writtenSamples - targetIdx
            guard overlapOut < (Int64(inFrames) / Int64(Self.decimationFactor)) + 2 else { return }
            let computedSkip = overlapOut * Int64(Self.decimationFactor)
            if computedSkip >= Int64(inFrames) { return }
            skipInFrames = Int(computedSkip)
            residualCount = 0
        }

        var neededSize = 0
        let probeStatus = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer,
            bufferListSizeNeededOut: &neededSize,
            bufferListOut: nil,
            bufferListSize: 0,
            blockBufferAllocator: kCFAllocatorDefault,
            blockBufferMemoryAllocator: kCFAllocatorDefault,
            flags: 0,
            blockBufferOut: nil
        )
        guard probeStatus == noErr, neededSize >= MemoryLayout<AudioBufferList>.size else { return }

        guard let listPtr = ensureAudioBufferListStorage(neededSize: neededSize) else { return }

        var blockBuffer: CMBlockBuffer?
        let status = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer,
            bufferListSizeNeededOut: nil,
            bufferListOut: listPtr,
            bufferListSize: neededSize,
            blockBufferAllocator: kCFAllocatorDefault,
            blockBufferMemoryAllocator: kCFAllocatorDefault,
            flags: 0,
            blockBufferOut: &blockBuffer
        )
        guard status == noErr else { return }
        defer { withExtendedLifetime(blockBuffer) {} }

        let buffers = UnsafeMutableAudioBufferListPointer(listPtr)
        guard buffers.count >= 2,
              let leftRaw = buffers[0].mData,
              let rightRaw = buffers[1].mData else {
            return
        }

        let requiredBytes = inFrames * MemoryLayout<Float>.size
        guard Int(buffers[0].mDataByteSize) >= requiredBytes,
              Int(buffers[1].mDataByteSize) >= requiredBytes else {
            return
        }

        let leftSamples = leftRaw.assumingMemoryBound(to: Float.self)
        let rightSamples = rightRaw.assumingMemoryBound(to: Float.self)

        let remainingIn = inFrames - skipInFrames
        let totalMonoAvailable = residualCount + remainingIn
        let outFrames = totalMonoAvailable / Self.decimationFactor
        let newResidualCount = totalMonoAvailable % Self.decimationFactor

        guard outFrames > 0 else {
            var idx = skipInFrames
            while idx < inFrames {
                let l = Self.sanitizeSample(leftSamples[idx])
                let r = Self.sanitizeSample(rightSamples[idx])
                let mono = (l + r) * 0.5
                if residualCount == 0 {
                    residualMono0 = mono
                    residualCount = 1
                } else if residualCount == 1 {
                    residualMono1 = mono
                    residualCount = 2
                }
                idx += 1
            }
            return
        }

        if needsSilenceGap > 0 {
            let remainingRoom = max(0, Self.flushThresholdSamples - pendingSamples.count)
            if needsSilenceGap <= Int64(remainingRoom) {
                pendingSamples.append(contentsOf: repeatElement(0, count: Int(needsSilenceGap)))
                writtenSamples += needsSilenceGap
            } else {
                if !pendingSamples.isEmpty {
                    guard flushPendingSamples() else { return }
                }
                guard enqueueWork(.silence(needsSilenceGap)) else { return }
                writtenSamples += needsSilenceGap
            }
        }

        // 若本包会导致暂存区超出阈值，先刷出已有样本，避免暂存数组反复扩容
        if !pendingSamples.isEmpty && pendingSamples.count + outFrames > Self.flushThresholdSamples {
            guard flushPendingSamples() else { return }
        }

        var inIdx = skipInFrames
        var outIdx = 0
        var localMaxAbs = maxAbsSample

        // 首帧可能需要消费上包残留的 1~2 帧
        if residualCount > 0 {
            let sum: Float
            if residualCount == 1 {
                sum = residualMono0
                    + Self.monoSample(left: leftSamples[inIdx], right: rightSamples[inIdx])
                    + Self.monoSample(left: leftSamples[inIdx + 1], right: rightSamples[inIdx + 1])
                inIdx += 2
            } else {
                sum = residualMono0
                    + residualMono1
                    + Self.monoSample(left: leftSamples[inIdx], right: rightSamples[inIdx])
                inIdx += 1
            }
            let avg = sum * (1.0 / 3.0)
            let clamped = max(-1.0, min(1.0, avg))
            let absVal = abs(clamped)
            if absVal > localMaxAbs { localMaxAbs = absVal }
            pendingSamples.append(Self.floatToInt16(clamped))
            outIdx += 1
            residualCount = 0
        }

        while outIdx < outFrames {
            let m0 = Self.monoSample(left: leftSamples[inIdx], right: rightSamples[inIdx])
            let m1 = Self.monoSample(left: leftSamples[inIdx + 1], right: rightSamples[inIdx + 1])
            let m2 = Self.monoSample(left: leftSamples[inIdx + 2], right: rightSamples[inIdx + 2])
            inIdx += 3

            let avg = (m0 + m1 + m2) * (1.0 / 3.0)
            let clamped = max(-1.0, min(1.0, avg))
            let absVal = abs(clamped)
            if absVal > localMaxAbs { localMaxAbs = absVal }
            pendingSamples.append(Self.floatToInt16(clamped))
            outIdx += 1
        }

        residualCount = newResidualCount
        if newResidualCount == 1 {
            residualMono0 = Self.monoSample(left: leftSamples[inIdx], right: rightSamples[inIdx])
        } else if newResidualCount == 2 {
            residualMono0 = Self.monoSample(left: leftSamples[inIdx], right: rightSamples[inIdx])
            residualMono1 = Self.monoSample(left: leftSamples[inIdx + 1], right: rightSamples[inIdx + 1])
        }

        writtenSamples += Int64(outFrames)
        maxAbsSample = localMaxAbs

        if pendingSamples.count >= Self.flushThresholdSamples {
            _ = flushPendingSamples()
        }
    }

    /// 刷新并关闭临时 WAV 文件；仅当存在有效非静音人声数据时移交文件 URL 所有权。
    func finish() -> URL? {
        guard let writerState, !ownershipTransferred else {
            cancelAndDelete()
            return nil
        }

        let failedOrCancelled = syncState.withLock { $0.ioFailed || $0.isCancelled }
        if !isInvalidated && !failedOrCancelled && !pendingSamples.isEmpty {
            _ = flushPendingSamples(allowBackpressureBypass: true)
        }

        let hasValidAudio = !isInvalidated && writtenSamples > 0 && maxAbsSample >= Self.minPeakThreshold
        let outputURL = self.outputURL
        let syncState = self.syncState

        let valid = ioQueue.sync { () -> Bool in
            writerState.closeFile()
            let state = syncState.withLock { $0 }
            let ok = hasValidAudio
                && !state.ioFailed
                && !state.isCancelled
                && writerState.hasCreatedFile
                && FileManager.default.fileExists(atPath: outputURL.path)
            if ok {
                writerState.markOwnershipTransferred()
                return true
            }
            writerState.closeAndDelete()
            return false
        }

        if valid {
            ownershipTransferred = true
            pendingSamples.removeAll(keepingCapacity: false)
            return outputURL
        }

        isInvalidated = true
        pendingSamples.removeAll(keepingCapacity: false)
        writtenSamples = 0
        residualCount = 0
        return nil
    }

    /// 关闭文件句柄并立即删除临时文件（未移交所有权时）。
    func cancelAndDelete() {
        guard !ownershipTransferred else { return }
        isInvalidated = true
        pendingSamples.removeAll(keepingCapacity: false)
        writtenSamples = 0
        residualCount = 0
        syncState.withLock { $0.isCancelled = true }
        if let writerState {
            ioQueue.sync {
                writerState.closeAndDelete()
            }
        }
    }

    // MARK: - 内部辅助

    private func ensureAudioBufferListStorage(neededSize: Int) -> UnsafeMutablePointer<AudioBufferList>? {
        if audioBufferListStorage == nil || neededSize > audioBufferListCapacity {
            audioBufferListStorage?.deallocate()
            let allocSize = max(neededSize, MemoryLayout<AudioBufferList>.size)
            audioBufferListStorage = UnsafeMutableRawPointer.allocate(
                byteCount: allocSize,
                alignment: MemoryLayout<AudioBufferList>.alignment
            )
            audioBufferListCapacity = allocSize
        }
        return audioBufferListStorage?.bindMemory(to: AudioBufferList.self, capacity: 1)
    }

    private func flushPendingSamples(allowBackpressureBypass: Bool = false) -> Bool {
        guard !pendingSamples.isEmpty else { return true }
        var nextBuffer = [Int16]()
        nextBuffer.reserveCapacity(Self.flushThresholdSamples)
        swap(&pendingSamples, &nextBuffer)
        return enqueueWork(.samples(nextBuffer), allowBackpressureBypass: allowBackpressureBypass)
    }

    private func enqueueWork(_ payload: WritePayload, allowBackpressureBypass: Bool = false) -> Bool {
        guard let writerState else { return false }

        let accepted = syncState.withLock { state -> Bool in
            if state.ioFailed || state.isCancelled {
                return false
            }
            if !allowBackpressureBypass && state.queuedChunks >= Self.maxQueuedChunks {
                state.ioFailed = true
                state.isCancelled = true
                return false
            }
            state.queuedChunks += 1
            return true
        }

        guard accepted else {
            handleAsyncFailure()
            return false
        }

        let syncState = self.syncState
        ioQueue.async {
            let shouldSkip = syncState.withLock { $0.ioFailed || $0.isCancelled }
            if shouldSkip {
                writerState.closeAndDelete()
                syncState.withLock { $0.queuedChunks = max(0, $0.queuedChunks - 1) }
                return
            }

            let ok = writerState.write(payload)
            if !ok {
                writerState.closeAndDelete()
            }
            syncState.withLock { state in
                if !ok {
                    state.ioFailed = true
                }
                state.queuedChunks = max(0, state.queuedChunks - 1)
            }
        }
        return true
    }

    private func handleAsyncFailure() {
        isInvalidated = true
        pendingSamples.removeAll(keepingCapacity: false)
        writtenSamples = 0
        residualCount = 0
        if let writerState {
            ioQueue.async {
                writerState.closeAndDelete()
            }
        }
    }

    @inline(__always)
    private static func sanitizeSample(_ value: Float) -> Float {
        value.isFinite ? value : 0
    }

    @inline(__always)
    private static func monoSample(left: Float, right: Float) -> Float {
        let l = left.isFinite ? left : 0
        let r = right.isFinite ? right : 0
        return (l + r) * 0.5
    }

    @inline(__always)
    private static func floatToInt16(_ clamped: Float) -> Int16 {
        if clamped <= -1.0 { return Int16.min }
        if clamped >= 1.0 { return Int16.max }
        let scaled = clamped < 0 ? (clamped * 32768.0) : (clamped * 32767.0)
        return Int16(scaled.rounded())
    }
}
