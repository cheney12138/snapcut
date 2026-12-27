@preconcurrency import AVFoundation
import CoreMedia
import Foundation
import os
import Speech

/// 本地 100% 离线语音转写器（macOS 26+ 原生 `SpeechTranscriber`，macOS 15 安全降级）
/// 零 AppKit 依赖、零 `Ports.swift` 依赖，同时编入主 App 与 `snapcut-mcp` Helper。
public final class OfflineSpeechTranscriber: Sendable {
    public static let shared = OfflineSpeechTranscriber()
    public init() {}

    private static let directAudioExtensions: Set<String> = ["wav", "caf", "m4a", "aif", "aiff"]
    private static let splitPunctuation: Set<Character> = ["，", "。", "？", "！", ",", ".", "?", "!", "；", ";"]
    private static let pauseSplitThresholdSeconds: TimeInterval = 0.65
    private static let silentPeakThresholdInt16: Int32 = 8

    public func transcribe(
        mediaURL: URL,
        preferredLocaleIdentifier: String? = nil,
        audioSourceLabel: String = "video_audio_track"
    ) async -> RecordingTranscriptFile? {
        await Self.transcribe(
            mediaURL: mediaURL,
            preferredLocaleIdentifier: preferredLocaleIdentifier,
            audioSourceLabel: audioSourceLabel
        )
    }

    public static func transcribe(
        mediaURL: URL,
        preferredLocaleIdentifier: String? = nil,
        audioSourceLabel: String = "video_audio_track"
    ) async -> RecordingTranscriptFile? {
        guard FileManager.default.fileExists(atPath: mediaURL.path) else {
            return nil
        }

        // 1. 准备 16kHz 单声道 WAV 或直读音频文件；无音轨/全静音快速返回
        let prepared: PreparedAudio
        do {
            prepared = try await prepareAudioInput(from: mediaURL, audioSourceLabel: audioSourceLabel)
        } catch {
            return nil
        }

        defer {
            if let tempURL = prepared.temporaryURLToDelete {
                try? FileManager.default.removeItem(at: tempURL)
            }
        }

        if let immediateResult = prepared.immediateResult {
            return immediateResult
        }

        guard let audioURL = prepared.audioURL else {
            return nil
        }

        let safeDuration = (prepared.duration.isFinite && prepared.duration > 0) ? prepared.duration : 0

        // 2. macOS 26+ SpeechTranscriber 主引擎（零弹窗、纯本地离线模型）
        if #available(macOS 26.0, *) {
            return await transcribeWithSpeechTranscriberV26(
                audioURL: audioURL,
                duration: safeDuration,
                preferredLocaleIdentifier: preferredLocaleIdentifier,
                audioSourceLabel: audioSourceLabel
            )
        }

        // 3. macOS 15 安全降级（仅当用户已授权且支持端侧识别，绝不主动弹窗）
        return await transcribeWithLegacyOnDeviceRecognizer(
            audioURL: audioURL,
            duration: safeDuration,
            preferredLocaleIdentifier: preferredLocaleIdentifier,
            audioSourceLabel: audioSourceLabel
        )
    }

    // MARK: - 音频提取与快速探测

    private struct PreparedAudio: Sendable {
        let audioURL: URL?
        let duration: TimeInterval
        let temporaryURLToDelete: URL?
        let immediateResult: RecordingTranscriptFile?
    }

    private enum ExtractError: Error {
        case unreadable
        case writerFailed
    }

    private static func prepareAudioInput(
        from mediaURL: URL,
        audioSourceLabel: String
    ) async throws -> PreparedAudio {
        let ext = mediaURL.pathExtension.lowercased()
        if directAudioExtensions.contains(ext) {
            let probe = try await Task.detached(priority: .utility) { () -> (duration: TimeInterval, hasData: Bool) in
                let file = try AVAudioFile(forReading: mediaURL)
                let sr = file.processingFormat.sampleRate
                let frames = file.length
                guard sr.isFinite, sr > 0, frames > 0 else {
                    return (0, false)
                }
                return (Double(frames) / sr, true)
            }.value

            guard probe.hasData else {
                return PreparedAudio(
                    audioURL: nil,
                    duration: 0,
                    temporaryURLToDelete: nil,
                    immediateResult: RecordingTranscriptFile(
                        schemaVersion: 1,
                        locale: "",
                        engine: "no_audio",
                        audioSource: "none",
                        duration: 0,
                        hasAudioTrack: false,
                        segments: []
                    )
                )
            }
            return PreparedAudio(
                audioURL: mediaURL,
                duration: probe.duration,
                temporaryURLToDelete: nil,
                immediateResult: nil
            )
        }

        let asset = AVURLAsset(url: mediaURL)
        let loadedDuration = (try? await asset.load(.duration).seconds) ?? 0
        let safeDuration = (loadedDuration.isFinite && loadedDuration > 0) ? loadedDuration : 0

        let audioTracks = (try? await asset.loadTracks(withMediaType: .audio)) ?? []
        guard !audioTracks.isEmpty else {
            return PreparedAudio(
                audioURL: nil,
                duration: safeDuration,
                temporaryURLToDelete: nil,
                immediateResult: RecordingTranscriptFile(
                    schemaVersion: 1,
                    locale: "",
                    engine: "no_audio",
                    audioSource: "none",
                    duration: safeDuration,
                    hasAudioTrack: false,
                    segments: []
                )
            )
        }

        let tempWav = FileManager.default.temporaryDirectory
            .appendingPathComponent("snapcut-transcribe-\(UUID().uuidString).wav", isDirectory: false)

        let extracted = try await Task.detached(priority: .utility) {
            try await extractAudioTrackToWAV(
                sourceURL: mediaURL,
                destinationURL: tempWav,
                fallbackDuration: safeDuration
            )
        }.value

        if extracted.writtenSamples <= 0 {
            try? FileManager.default.removeItem(at: tempWav)
            return PreparedAudio(
                audioURL: nil,
                duration: max(safeDuration, extracted.duration),
                temporaryURLToDelete: nil,
                immediateResult: RecordingTranscriptFile(
                    schemaVersion: 1,
                    locale: "",
                    engine: "no_audio",
                    audioSource: "none",
                    duration: max(safeDuration, extracted.duration),
                    hasAudioTrack: false,
                    segments: []
                )
            )
        }

        let resolvedDuration = max(safeDuration, extracted.duration)
        if extracted.maxAbsSample < silentPeakThresholdInt16 {
            try? FileManager.default.removeItem(at: tempWav)
            return PreparedAudio(
                audioURL: nil,
                duration: resolvedDuration,
                temporaryURLToDelete: nil,
                immediateResult: RecordingTranscriptFile(
                    schemaVersion: 1,
                    locale: "",
                    engine: "silent_audio",
                    audioSource: audioSourceLabel,
                    duration: resolvedDuration,
                    hasAudioTrack: true,
                    segments: []
                )
            )
        }

        return PreparedAudio(
            audioURL: tempWav,
            duration: resolvedDuration,
            temporaryURLToDelete: tempWav,
            immediateResult: nil
        )
    }

    private struct ExtractionStats: Sendable {
        let writtenSamples: Int64
        let maxAbsSample: Int32
        let duration: TimeInterval
    }

    private static func extractAudioTrackToWAV(
        sourceURL: URL,
        destinationURL: URL,
        fallbackDuration: TimeInterval
    ) async throws -> ExtractionStats {
        let asset = AVURLAsset(url: sourceURL)
        guard let track = try await asset.loadTracks(withMediaType: .audio).first else {
            return ExtractionStats(writtenSamples: 0, maxAbsSample: 0, duration: fallbackDuration)
        }

        return try extractAudioTrackToWAVSync(
            asset: asset,
            track: track,
            destinationURL: destinationURL,
            fallbackDuration: fallbackDuration
        )
    }

    private static func extractAudioTrackToWAVSync(
        asset: AVURLAsset,
        track: AVAssetTrack,
        destinationURL: URL,
        fallbackDuration: TimeInterval
    ) throws -> ExtractionStats {
        let reader = try AVAssetReader(asset: asset)
        let outputSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: 16_000,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ]
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: outputSettings)
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else {
            throw ExtractError.unreadable
        }
        reader.add(output)

        guard let format = AVAudioFormat(
            commonFormat: .pcmFormatInt16,
            sampleRate: 16_000,
            channels: 1,
            interleaved: true
        ) else {
            throw ExtractError.writerFailed
        }

        if FileManager.default.fileExists(atPath: destinationURL.path) {
            try? FileManager.default.removeItem(at: destinationURL)
        }

        let wavFile = try AVAudioFile(
            forWriting: destinationURL,
            settings: format.settings,
            commonFormat: .pcmFormatInt16,
            interleaved: true
        )

        guard reader.startReading() else {
            try? FileManager.default.removeItem(at: destinationURL)
            throw ExtractError.unreadable
        }

        var writtenSamples: Int64 = 0
        var maxAbsSample: Int32 = 0

        while reader.status == .reading {
            if Task.isCancelled {
                reader.cancelReading()
                try? FileManager.default.removeItem(at: destinationURL)
                throw CancellationError()
            }
            guard let sampleBuffer = output.copyNextSampleBuffer() else {
                break
            }
            let numSamples = CMSampleBufferGetNumSamples(sampleBuffer)
            guard numSamples > 0, CMSampleBufferDataIsReady(sampleBuffer) else { continue }

            guard let pcmBuffer = AVAudioPCMBuffer(
                pcmFormat: format,
                frameCapacity: AVAudioFrameCount(numSamples)
            ), let dst = pcmBuffer.int16ChannelData?[0] else {
                continue
            }
            pcmBuffer.frameLength = AVAudioFrameCount(numSamples)

            let copyStatus = CMSampleBufferCopyPCMDataIntoAudioBufferList(
                sampleBuffer,
                at: 0,
                frameCount: Int32(numSamples),
                into: pcmBuffer.mutableAudioBufferList
            )
            guard copyStatus == noErr else { continue }

            for i in 0..<numSamples {
                let raw = Int32(dst[i])
                let absVal = raw == Int32(Int16.min) ? Int32(Int16.max) + 1 : abs(raw)
                if absVal > maxAbsSample {
                    maxAbsSample = absVal
                }
            }

            try wavFile.write(from: pcmBuffer)
            writtenSamples += Int64(numSamples)
        }

        if reader.status == .failed && writtenSamples == 0 {
            try? FileManager.default.removeItem(at: destinationURL)
            throw ExtractError.unreadable
        }

        let extractedDuration = Double(writtenSamples) / 16_000.0
        return ExtractionStats(
            writtenSamples: writtenSamples,
            maxAbsSample: maxAbsSample,
            duration: max(fallbackDuration, extractedDuration)
        )
    }

    // MARK: - macOS 26+ SpeechTranscriber

    @available(macOS 26.0, *)
    private static func transcribeWithSpeechTranscriberV26(
        audioURL: URL,
        duration: TimeInterval,
        preferredLocaleIdentifier: String?,
        audioSourceLabel: String
    ) async -> RecordingTranscriptFile? {
        let installed = await SpeechTranscriber.installedLocales
        guard !installed.isEmpty,
              let selectedLocale = await selectInstalledLocale(
                  preferredIdentifier: preferredLocaleIdentifier,
                  installed: installed
              ) else {
            return RecordingTranscriptFile(
                schemaVersion: 1,
                locale: "",
                engine: "model_not_installed",
                audioSource: audioSourceLabel,
                duration: duration,
                hasAudioTrack: true,
                segments: []
            )
        }

        let transcriber = SpeechTranscriber(
            locale: selectedLocale,
            transcriptionOptions: [],
            reportingOptions: [],
            attributeOptions: [.audioTimeRange, .transcriptionConfidence]
        )

        let rawSegments: [RecordingTranscriptSegment]
        var succeeded = false
        let collector = Task<[RecordingTranscriptSegment], Error> {
            var segments: [RecordingTranscriptSegment] = []
            for try await result in transcriber.results {
                let extracted = extractSegments(from: result)
                segments.append(contentsOf: extracted)
            }
            return segments
        }

        do {
            let audioFile = try AVAudioFile(forReading: audioURL)
            let analyzer = try await SpeechAnalyzer(
                inputAudioFile: audioFile,
                modules: [transcriber],
                options: nil,
                finishAfterFile: true
            )

            let timeoutSeconds = max(30.0, min(600.0, duration * 3.0))
            let watchdog = Task {
                try? await Task.sleep(nanoseconds: UInt64(timeoutSeconds * 1_000_000_000))
                guard !Task.isCancelled else { return }
                await analyzer.cancelAndFinishNow()
            }

            rawSegments = try await collector.value
            withExtendedLifetime(analyzer) {}
            watchdog.cancel()
            succeeded = true
        } catch {
            collector.cancel()
            rawSegments = []
        }

        // 释放端侧语音模型驻留内存，保证待机零常驻
        await SpeechModels.endRetention()

        guard succeeded else {
            return nil
        }

        let cleaned = RecordingTranscriptFormatter.sanitize(
            rawSegments,
            maxDuration: duration > 0 ? duration : nil
        )
        return RecordingTranscriptFile(
            schemaVersion: 1,
            locale: selectedLocale.identifier,
            engine: "apple_speech_transcriber_v26",
            audioSource: audioSourceLabel,
            duration: duration,
            hasAudioTrack: true,
            segments: cleaned
        )
    }

    @available(macOS 26.0, *)
    private static func selectInstalledLocale(
        preferredIdentifier: String?,
        installed: [Locale]
    ) async -> Locale? {
        if let preferredIdentifier {
            let trimmed = preferredIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                let target = Locale(identifier: trimmed)
                if let match = await findMatchingInstalledLocale(for: target, in: installed) {
                    return match
                }
            }
        }

        // 默认优先简体中文（中文 + 英文技术词混说表现最佳）
        let priorityCandidates = [
            Locale(identifier: "zh-CN"),
            Locale.current,
            Locale(identifier: "en-US"),
        ]
        for candidate in priorityCandidates {
            if let match = await findMatchingInstalledLocale(for: candidate, in: installed) {
                return match
            }
        }

        return installed.first
    }

    @available(macOS 26.0, *)
    private static func findMatchingInstalledLocale(
        for target: Locale,
        in installed: [Locale]
    ) async -> Locale? {
        let targetNorm = normalizedLocaleID(target.identifier)

        // 1. 精确归一化匹配
        if let exact = installed.first(where: { normalizedLocaleID($0.identifier) == targetNorm }) {
            return exact
        }

        // 2. 通过 SpeechTranscriber 等价语种匹配
        if let equivalent = await SpeechTranscriber.supportedLocale(equivalentTo: target) {
            let eqNorm = normalizedLocaleID(equivalent.identifier)
            if let matched = installed.first(where: { normalizedLocaleID($0.identifier) == eqNorm }) {
                return matched
            }
        }

        // 3. 兼容语言码 + 脚本/区域回落（避免将 zh-CN 错配成 zh-Hant-TW）
        let targetLang = target.language.languageCode?.identifier.lowercased()
        let targetScript = target.language.script?.identifier.lowercased()
        let targetRegion = target.region?.identifier.lowercased()

        guard let targetLang else { return nil }

        if targetLang == "zh" {
            let wantsTraditional = targetScript == "hant"
                || targetRegion == "tw"
                || targetRegion == "hk"
                || targetRegion == "mo"
            if let matched = installed.first(where: { loc in
                guard loc.language.languageCode?.identifier.lowercased() == "zh" else { return false }
                let script = loc.language.script?.identifier.lowercased()
                let region = loc.region?.identifier.lowercased()
                let isTraditional = script == "hant" || region == "tw" || region == "hk" || region == "mo"
                return isTraditional == wantsTraditional
            }) {
                return matched
            }
        }

        if let sameLangAndRegion = installed.first(where: {
            $0.language.languageCode?.identifier.lowercased() == targetLang
                && $0.region?.identifier.lowercased() == targetRegion
        }) {
            return sameLangAndRegion
        }

        return nil
    }

    @available(macOS 26.0, *)
    private static func extractSegments(from result: SpeechTranscriber.Result) -> [RecordingTranscriptSegment] {
        let attributed = result.text
        var hasAnyTimeRange = false
        var segments: [RecordingTranscriptSegment] = []

        var currentText = ""
        var currentStart: TimeInterval?
        var currentEnd: TimeInterval?
        var currentConfidences: [Double] = []

        func flushCurrent() {
            let trimmed = currentText.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty, let start = currentStart, let end = currentEnd,
               start.isFinite, end.isFinite {
                let avgConf: Double? = currentConfidences.isEmpty
                    ? nil
                    : currentConfidences.reduce(0, +) / Double(currentConfidences.count)
                segments.append(RecordingTranscriptSegment(
                    start: max(0, start),
                    end: max(max(0, start), end),
                    text: trimmed,
                    confidence: avgConf
                ))
            }
            currentText = ""
            currentStart = nil
            currentEnd = nil
            currentConfidences.removeAll(keepingCapacity: true)
        }

        for run in attributed.runs {
            let piece = String(attributed[run.range].characters)
            guard !piece.isEmpty else { continue }

            let runTimeRange = run.audioTimeRange
            let runConfidence = run.transcriptionConfidence

            guard let timeRange = runTimeRange,
                  timeRange.start.isValid, timeRange.start.isNumeric,
                  timeRange.end.isValid, timeRange.end.isNumeric else {
                // 没有时间戳的 run 若当前已有累计段，先附加进去
                if hasAnyTimeRange && !currentText.isEmpty {
                    currentText = appendRunText(currentText, piece)
                }
                continue
            }

            hasAnyTimeRange = true
            let runStart = max(0, timeRange.start.seconds)
            let runEnd = max(runStart, timeRange.end.seconds)

            if let prevEnd = currentEnd, (runStart - prevEnd) >= pauseSplitThresholdSeconds {
                flushCurrent()
            }

            if currentStart == nil {
                currentStart = runStart
            }
            currentEnd = max(currentEnd ?? runEnd, runEnd)
            currentText = appendRunText(currentText, piece)

            if let conf = runConfidence, conf.isFinite {
                currentConfidences.append(conf)
            }

            if let lastChar = currentText.trimmingCharacters(in: .whitespacesAndNewlines).last,
               splitPunctuation.contains(lastChar) {
                flushCurrent()
            }
        }

        flushCurrent()

        if !hasAnyTimeRange {
            let plain = String(attributed.characters).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !plain.isEmpty else { return [] }
            let startSec = (result.range.start.isValid && result.range.start.isNumeric)
                ? max(0, result.range.start.seconds)
                : 0
            let endSec = (result.range.end.isValid && result.range.end.isNumeric)
                ? max(startSec, result.range.end.seconds)
                : startSec
            return [RecordingTranscriptSegment(start: startSec, end: endSec, text: plain, confidence: nil)]
        }

        return segments
    }

    private static let leadingTightPunctuation: Set<Character> = [
        "，", "。", "？", "！", "；", "、", ",", ".", "?", "!", ";",
    ]

    private static func appendRunText(_ lhs: String, _ rhs: String) -> String {
        guard !lhs.isEmpty else { return rhs }
        guard !rhs.isEmpty else { return lhs }
        let trimmedRight = rhs.trimmingCharacters(in: .whitespaces)
        if let first = trimmedRight.first,
           Self.leadingTightPunctuation.contains(first),
           lhs.last?.isWhitespace == true || rhs.first?.isWhitespace == true {
            let cleanLeft = lhs.replacingOccurrences(of: #"[ \t]+$"#, with: "", options: .regularExpression)
            return cleanLeft + trimmedRight
        }
        return lhs + rhs
    }

    private static func normalizedLocaleID(_ identifier: String) -> String {
        identifier.replacingOccurrences(of: "_", with: "-").lowercased()
    }

    // MARK: - macOS 15 端侧兜底（仅已授权时启用，绝不弹窗）

    private static func transcribeWithLegacyOnDeviceRecognizer(
        audioURL: URL,
        duration: TimeInterval,
        preferredLocaleIdentifier: String?,
        audioSourceLabel: String
    ) async -> RecordingTranscriptFile? {
        guard SFSpeechRecognizer.authorizationStatus() == .authorized else {
            return RecordingTranscriptFile(
                schemaVersion: 1,
                locale: "",
                engine: "unsupported",
                audioSource: audioSourceLabel,
                duration: duration,
                hasAudioTrack: true,
                segments: []
            )
        }

        let candidates: [Locale] = {
            var list: [Locale] = []
            if let preferredLocaleIdentifier {
                let trimmed = preferredLocaleIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    list.append(Locale(identifier: trimmed))
                }
            }
            list.append(Locale(identifier: "zh-CN"))
            list.append(Locale.current)
            list.append(Locale(identifier: "en-US"))
            return list
        }()

        guard let recognizer = candidates.compactMap({ locale -> SFSpeechRecognizer? in
            guard let rec = SFSpeechRecognizer(locale: locale),
                  rec.supportsOnDeviceRecognition,
                  rec.isAvailable else {
                return nil
            }
            return rec
        }).first else {
            return RecordingTranscriptFile(
                schemaVersion: 1,
                locale: "",
                engine: "unsupported",
                audioSource: audioSourceLabel,
                duration: duration,
                hasAudioTrack: true,
                segments: []
            )
        }

        let request = SFSpeechURLRecognitionRequest(url: audioURL)
        request.requiresOnDeviceRecognition = true
        request.shouldReportPartialResults = false

        let localeID = recognizer.locale.identifier
        let rawSegments: [RecordingTranscriptSegment]? = await withCheckedContinuation { continuation in
            let resumed = OSAllocatedUnfairLock(initialState: false)
            final class TaskBox: @unchecked Sendable {
                var recognitionTask: SFSpeechRecognitionTask?
            }
            let taskBox = TaskBox()

            let timeoutSeconds = max(30.0, min(600.0, duration * 3.0))
            let timeoutTask = Task {
                try? await Task.sleep(nanoseconds: UInt64(timeoutSeconds * 1_000_000_000))
                guard !Task.isCancelled else { return }
                let shouldResume = resumed.withLock { flag -> Bool in
                    if flag { return false }
                    flag = true
                    return true
                }
                if shouldResume {
                    taskBox.recognitionTask?.cancel()
                    continuation.resume(returning: nil)
                }
            }

            taskBox.recognitionTask = recognizer.recognitionTask(with: request) { result, error in
                if let error {
                    _ = error
                    timeoutTask.cancel()
                    let shouldResume = resumed.withLock { flag -> Bool in
                        if flag { return false }
                        flag = true
                        return true
                    }
                    if shouldResume {
                        continuation.resume(returning: nil)
                    }
                    return
                }
                guard let result, result.isFinal else { return }
                timeoutTask.cancel()
                let mapped = mapLegacySegments(result.bestTranscription.segments)
                let shouldResume = resumed.withLock { flag -> Bool in
                    if flag { return false }
                    flag = true
                    return true
                }
                if shouldResume {
                    continuation.resume(returning: mapped)
                }
            }
        }

        guard let rawSegments else {
            return nil
        }

        let cleaned = RecordingTranscriptFormatter.sanitize(
            rawSegments,
            maxDuration: duration > 0 ? duration : nil
        )
        return RecordingTranscriptFile(
            schemaVersion: 1,
            locale: localeID,
            engine: "apple_sf_speech_ondevice",
            audioSource: audioSourceLabel,
            duration: duration,
            hasAudioTrack: true,
            segments: cleaned
        )
    }

    private static func mapLegacySegments(_ sfSegments: [SFTranscriptionSegment]) -> [RecordingTranscriptSegment] {
        guard !sfSegments.isEmpty else { return [] }
        var output: [RecordingTranscriptSegment] = []

        var currentText = ""
        var currentStart: TimeInterval?
        var currentEnd: TimeInterval?
        var confidences: [Double] = []

        func flush() {
            let trimmed = currentText.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty, let s = currentStart, let e = currentEnd {
                let avg = confidences.isEmpty ? nil : confidences.reduce(0, +) / Double(confidences.count)
                output.append(RecordingTranscriptSegment(start: s, end: max(s, e), text: trimmed, confidence: avg))
            }
            currentText = ""
            currentStart = nil
            currentEnd = nil
            confidences.removeAll(keepingCapacity: true)
        }

        for seg in sfSegments {
            let segStart = max(0, seg.timestamp)
            let segEnd = max(segStart, segStart + max(0, seg.duration))
            if let prevEnd = currentEnd, (segStart - prevEnd) >= pauseSplitThresholdSeconds {
                flush()
            }
            if currentStart == nil {
                currentStart = segStart
            }
            currentEnd = max(currentEnd ?? segEnd, segEnd)
            currentText = currentText.isEmpty
                ? seg.substring
                : RecordingTranscriptFormatter.joinTexts(currentText, seg.substring)
            if seg.confidence > 0 {
                confidences.append(Double(seg.confidence))
            }
            if let last = currentText.trimmingCharacters(in: .whitespacesAndNewlines).last,
               splitPunctuation.contains(last) {
                flush()
            }
        }
        flush()
        return output
    }
}
