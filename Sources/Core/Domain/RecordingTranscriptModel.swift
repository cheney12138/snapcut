import Foundation

/// 单段离线语音口述转写文本（时间戳相对视频 0s，与分镜和运动诊断统一坐标系）
public struct RecordingTranscriptSegment: Equatable, Codable, Sendable {
    public let start: TimeInterval
    public let end: TimeInterval
    public let text: String
    public let confidence: Double?

    public init(
        start: TimeInterval,
        end: TimeInterval,
        text: String,
        confidence: Double? = nil
    ) {
        self.start = start
        self.end = end
        self.text = text
        self.confidence = confidence
    }

    private enum CodingKeys: String, CodingKey {
        case start
        case end
        case text
        case confidence
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.start = try container.decode(TimeInterval.self, forKey: .start)
        self.end = try container.decode(TimeInterval.self, forKey: .end)
        self.text = try container.decode(String.self, forKey: .text)
        self.confidence = try container.decodeIfPresent(Double.self, forKey: .confidence)
    }
}

/// 录屏离线语音转写 Sidecar 文件模型（`<id>.transcript.json`）
public struct RecordingTranscriptFile: Equatable, Codable, Sendable {
    public var schemaVersion: Int
    public var locale: String
    public var engine: String
    public var audioSource: String
    public var duration: TimeInterval
    public var hasAudioTrack: Bool
    public var segments: [RecordingTranscriptSegment]

    public init(
        schemaVersion: Int = 1,
        locale: String = "",
        engine: String = "",
        audioSource: String = "none",
        duration: TimeInterval = 0,
        hasAudioTrack: Bool = false,
        segments: [RecordingTranscriptSegment] = []
    ) {
        self.schemaVersion = schemaVersion
        self.locale = locale
        self.engine = engine
        self.audioSource = audioSource
        self.duration = (duration.isFinite && duration > 0) ? duration : 0
        self.hasAudioTrack = hasAudioTrack
        self.segments = segments
    }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion
        case locale
        case engine
        case audioSource
        case duration
        case hasAudioTrack
        case segments
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.schemaVersion = (try? container.decodeIfPresent(Int.self, forKey: .schemaVersion)) ?? 1
        self.locale = (try? container.decodeIfPresent(String.self, forKey: .locale)) ?? ""
        self.engine = (try? container.decodeIfPresent(String.self, forKey: .engine)) ?? ""
        self.audioSource = (try? container.decodeIfPresent(String.self, forKey: .audioSource)) ?? "none"
        let rawDuration = (try? container.decodeIfPresent(TimeInterval.self, forKey: .duration)) ?? 0
        self.duration = (rawDuration.isFinite && rawDuration > 0) ? rawDuration : 0
        self.hasAudioTrack = (try? container.decodeIfPresent(Bool.self, forKey: .hasAudioTrack)) ?? false
        self.segments = (try? container.decodeIfPresent([RecordingTranscriptSegment].self, forKey: .segments)) ?? []
    }

    /// 是否存在非空白口述文本
    public var hasSpeech: Bool {
        segments.contains { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }

    /// 将有效口述段按阅读顺序拼接为整洁全文
    public var fullText: String {
        let validTexts = segments
            .map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard var combined = validTexts.first else { return "" }
        for next in validTexts.dropFirst() {
            combined = RecordingTranscriptFormatter.joinTexts(combined, next)
        }
        return combined
    }
}

/// 离线语音转写清洗、时间窗切片与 MCP 文本渲染纯算法
public enum RecordingTranscriptFormatter {
    private static let mergeMaxGapSeconds: TimeInterval = 0.15
    private static let mergeMaxPrevLength: Int = 4
    private static let mergeMaxCombinedDurationSeconds: TimeInterval = 12.0
    private static let sentenceEndCharacters: Set<Character> = ["。", "？", "！", ".", "?", "!"]

    /// 清洗转写片段：过滤 NaN/Infinite/负段/纯标点空噪，钳位边界，稳定排序并合并极短相邻碎片
    public static func sanitize(
        _ segments: [RecordingTranscriptSegment],
        maxDuration: TimeInterval? = nil
    ) -> [RecordingTranscriptSegment] {
        guard !segments.isEmpty else { return [] }

        let upperBound: TimeInterval?
        if let maxDuration, maxDuration.isFinite, maxDuration > 0 {
            upperBound = maxDuration
        } else {
            upperBound = nil
        }

        var cleaned: [RecordingTranscriptSegment] = []
        cleaned.reserveCapacity(segments.count)

        for seg in segments {
            guard seg.start.isFinite, seg.end.isFinite else { continue }
            guard seg.end >= 0 else { continue }

            let trimmed = seg.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard containsMeaningfulCharacter(trimmed) else { continue }

            var safeStart = max(0, seg.start)
            var safeEnd = max(safeStart, seg.end)
            if let upperBound {
                safeStart = min(safeStart, upperBound)
                safeEnd = min(max(safeStart, safeEnd), upperBound)
            }

            let safeConfidence: Double?
            if let conf = seg.confidence, conf.isFinite {
                safeConfidence = conf
            } else {
                safeConfidence = nil
            }

            cleaned.append(RecordingTranscriptSegment(
                start: safeStart,
                end: safeEnd,
                text: trimmed,
                confidence: safeConfidence
            ))
        }

        guard cleaned.count > 1 else { return cleaned }

        let sorted = cleaned.enumerated().sorted { lhs, rhs in
            if lhs.element.start != rhs.element.start {
                return lhs.element.start < rhs.element.start
            }
            if lhs.element.end != rhs.element.end {
                return lhs.element.end < rhs.element.end
            }
            return lhs.offset < rhs.offset
        }.map(\.element)

        var merged: [RecordingTranscriptSegment] = []
        merged.reserveCapacity(sorted.count)

        for seg in sorted {
            if let prev = merged.last,
               canMerge(prev: prev, next: seg) {
                let combinedEnd = max(prev.end, seg.end)
                let combinedText = joinTexts(prev.text, seg.text)
                let combinedConfidence: Double?
                switch (prev.confidence, seg.confidence) {
                case let (.some(a), .some(b)):
                    combinedConfidence = (a + b) * 0.5
                case let (.some(a), .none):
                    combinedConfidence = a
                case let (.none, .some(b)):
                    combinedConfidence = b
                case (.none, .none):
                    combinedConfidence = nil
                }
                merged[merged.count - 1] = RecordingTranscriptSegment(
                    start: prev.start,
                    end: combinedEnd,
                    text: combinedText,
                    confidence: combinedConfidence
                )
            } else {
                merged.append(seg)
            }
        }

        return merged
    }

    /// 截取与 `[range.start, range.end]` 有交集的有效口述段（保留相对原视频 0s 时间戳）
    public static func slice(
        _ segments: [RecordingTranscriptSegment],
        in range: VideoTrimRange
    ) -> [RecordingTranscriptSegment] {
        guard !segments.isEmpty else { return [] }
        let safeStart = range.start.isFinite ? max(0, range.start) : 0
        let safeEnd = range.end.isFinite ? max(safeStart, range.end) : safeStart

        let filtered = segments.enumerated().compactMap { offset, seg -> (Int, RecordingTranscriptSegment)? in
            guard seg.start.isFinite, seg.end.isFinite else { return nil }
            let trimmed = seg.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            let segEnd = max(seg.start, seg.end)
            guard segEnd >= safeStart && seg.start <= safeEnd else { return nil }
            return (offset, seg)
        }

        return filtered.sorted { lhs, rhs in
            if lhs.1.start != rhs.1.start {
                return lhs.1.start < rhs.1.start
            }
            if lhs.1.end != rhs.1.end {
                return lhs.1.end < rhs.1.end
            }
            return lhs.0 < rhs.0
        }.map(\.1)
    }

    /// 渲染高信噪比 MCP 口述转写文本块（0 视觉 Token）；无有效语音或窗口外无命中返回 `nil`
    public static func renderMCPSection(
        transcript: RecordingTranscriptFile?,
        range: VideoTrimRange,
        maxSegments: Int = 32
    ) -> String? {
        guard let transcript, transcript.hasSpeech else { return nil }

        let maxDur = max(
            transcript.duration.isFinite ? max(0, transcript.duration) : 0,
            range.end.isFinite ? max(0, range.end) : 0
        )
        let sanitized = sanitize(
            transcript.segments,
            maxDuration: maxDur > 0 ? maxDur : nil
        )
        let windowed = slice(sanitized, in: range)
        guard !windowed.isEmpty else { return nil }

        let trimmedLocale = transcript.locale.trimmingCharacters(in: .whitespacesAndNewlines)
        let modeLabel = transcript.audioSource == "isolated_mic" ? "纯麦离线" : "离线"
        var headerParts: [String] = ["Speech"]
        if !trimmedLocale.isEmpty {
            headerParts.append(trimmedLocale)
        }
        headerParts.append(modeLabel)
        headerParts.append("仅供参考")

        var lines: [String] = [
            "口述转写 (\(headerParts.joined(separator: " · ")), \(windowed.count)段):"
        ]

        let limit = max(1, maxSegments)
        for seg in windowed.prefix(limit) {
            lines.append(String(format: "  [%05.2fs-%05.2fs] %@", seg.start, seg.end, seg.text))
        }
        if windowed.count > limit {
            lines.append("  (其余 \(windowed.count - limit) 段已省略，可缩小 start_sec/end_sec 查看)")
        }

        return lines.joined(separator: "\n")
    }

    /// 提取供视觉记忆检索 / `HistoryRecord.ocrText` 索引使用的紧凑纯文本
    public static func searchablePlainText(
        from transcript: RecordingTranscriptFile?,
        maxChars: Int = 4000
    ) -> String {
        guard let transcript, transcript.hasSpeech, maxChars > 0 else { return "" }
        let sanitized = sanitize(
            transcript.segments,
            maxDuration: transcript.duration > 0 ? transcript.duration : nil
        )
        guard var combined = sanitized.first?.text else { return "" }
        for seg in sanitized.dropFirst() {
            combined = joinTexts(combined, seg.text)
        }
        if combined.count > maxChars {
            return String(combined.prefix(maxChars))
        }
        return combined
    }

    // MARK: - 内部辅助

    static func joinTexts(_ lhs: String, _ rhs: String) -> String {
        guard !lhs.isEmpty else { return rhs }
        guard !rhs.isEmpty else { return lhs }
        guard let lastScalar = lhs.unicodeScalars.last,
              let firstScalar = rhs.unicodeScalars.first else {
            return lhs + rhs
        }
        // 紧邻全角标点、或两侧均为 CJK 字符时不插入多余空格；中英边界保留单空格更易读
        if isFullWidthPunctuation(lastScalar) || isFullWidthPunctuation(firstScalar) {
            return lhs + rhs
        }
        if isCJKCharacter(lastScalar) && isCJKCharacter(firstScalar) {
            return lhs + rhs
        }
        if isASCIIClosingPunctuation(firstScalar) || isASCIIOpeningPunctuation(lastScalar) {
            return lhs + rhs
        }
        return lhs + " " + rhs
    }

    private static func canMerge(prev: RecordingTranscriptSegment, next: RecordingTranscriptSegment) -> Bool {
        guard prev.text.count <= mergeMaxPrevLength else { return false }
        if let lastChar = prev.text.last, sentenceEndCharacters.contains(lastChar) {
            return false
        }
        let gap = next.start - prev.end
        guard gap <= mergeMaxGapSeconds else { return false }
        let combinedDuration = max(prev.end, next.end) - prev.start
        return combinedDuration <= mergeMaxCombinedDurationSeconds
    }

    private static func containsMeaningfulCharacter(_ text: String) -> Bool {
        guard !text.isEmpty else { return false }
        return text.unicodeScalars.contains { scalar in
            !CharacterSet.punctuationCharacters.contains(scalar)
                && !CharacterSet.symbols.contains(scalar)
                && !CharacterSet.whitespacesAndNewlines.contains(scalar)
                && !CharacterSet.controlCharacters.contains(scalar)
        }
    }

    private static func isCJKCharacter(_ scalar: UnicodeScalar) -> Bool {
        let v = scalar.value
        return (0x2E80...0x2EFF).contains(v)
            || (0x3400...0x9FFF).contains(v)
            || (0xF900...0xFAFF).contains(v)
            || (0x20000...0x2EBEF).contains(v)
    }

    private static func isFullWidthPunctuation(_ scalar: UnicodeScalar) -> Bool {
        let v = scalar.value
        return (0x3000...0x303F).contains(v)
            || (0xFF00...0xFFEF).contains(v)
    }

    private static func isASCIIOpeningPunctuation(_ scalar: UnicodeScalar) -> Bool {
        scalar == "(" || scalar == "[" || scalar == "{"
    }

    private static func isASCIIClosingPunctuation(_ scalar: UnicodeScalar) -> Bool {
        scalar == "." || scalar == "," || scalar == "!" || scalar == "?" || scalar == ";" || scalar == ":" || scalar == ")" || scalar == "]" || scalar == "}"
    }
}
