import CoreGraphics
import Foundation

/// 录屏离线语音口述转写模型、格式化、诊断融合、分镜锚点与 Sidecar 解码纯 Core 单测入口。
/// 由 `scripts/test-recording-transcript.sh` 在 Release (-O) + Debug (-Onone) 双口径下以 Swift 6 编译运行。
@main
struct TestRecordingTranscriptMain {
    static func main() {
        do {
            try test1CodableRoundTripAndLegacyFallback()
            try test2SanitizeFilteringClampingAndMerging()
            try test3SliceWindowIntersection()
            try test4RenderMCPSectionAndSearchableText()
            try test5MotionSummaryIntegration()
            try test6StoryboardSpeechAnchorPriority()
            try test7HistoryDiskCodecTranscriptAndPathGuard()
            print("[TestRecordingTranscript] ALL PASS ✅")
        } catch {
            print("[TestRecordingTranscript] FAILED ❌: \(error)")
            exit(1)
        }
    }

    // MARK: - 1. Codable 往返与旧版缺省字段容错解码

    static func test1CodableRoundTripAndLegacyFallback() throws {
        print("[TestRecordingTranscript] 场景1: Codable 往返与缺省字段容错解码")

        let file = RecordingTranscriptFile(
            schemaVersion: 1,
            locale: "zh_CN",
            engine: "apple_speech_transcriber_v26",
            audioSource: "isolated_mic",
            duration: 12.5,
            hasAudioTrack: true,
            segments: [
                RecordingTranscriptSegment(start: 1.0, end: 3.2, text: "点击登录按钮", confidence: 0.94),
                RecordingTranscriptSegment(start: 4.0, end: 6.5, text: "Open Settings", confidence: nil),
            ]
        )

        let data = try JSONEncoder().encode(file)
        let decoded = try JSONDecoder().decode(RecordingTranscriptFile.self, from: data)
        try expectEqual(decoded, file, "RecordingTranscriptFile 往返一致")
        try expectTrue(decoded.hasSpeech, "包含有效文本时 hasSpeech 为 true")
        try expectEqual(decoded.fullText, "点击登录按钮 Open Settings", "fullText 中英混合拼接整洁")

        // 旧版/精简 JSON 缺省字段
        let legacyJSON = #"{}"#
        let legacy = try JSONDecoder().decode(RecordingTranscriptFile.self, from: Data(legacyJSON.utf8))
        try expectEqual(legacy.schemaVersion, 1, "默认 schemaVersion")
        try expectEqual(legacy.locale, "", "默认 locale")
        try expectEqual(legacy.engine, "", "默认 engine")
        try expectEqual(legacy.audioSource, "none", "默认 audioSource")
        try expectEqual(legacy.duration, 0, "默认 duration")
        try expectEqual(legacy.hasAudioTrack, false, "默认 hasAudioTrack")
        try expectEqual(legacy.segments, [], "默认 segments")
        try expectTrue(!legacy.hasSpeech, "空 segments 时 hasSpeech 为 false")
        try expectEqual(legacy.fullText, "", "空 segments 时 fullText 为空")

        // segment 缺省 confidence
        let segJSON = #"{"start":0.5,"end":2.0,"text":"你好"}"#
        let seg = try JSONDecoder().decode(RecordingTranscriptSegment.self, from: Data(segJSON.utf8))
        try expectEqual(seg.start, 0.5, "seg.start")
        try expectEqual(seg.end, 2.0, "seg.end")
        try expectOptionalEqual(seg.confidence, nil, "缺省 confidence 解码为 nil")

        // 异常 duration（负数）容错压为 0
        let negDurJSON = #"{"duration":-3.5,"segments":[]}"#
        let negDur = try JSONDecoder().decode(RecordingTranscriptFile.self, from: Data(negDurJSON.utf8))
        try expectEqual(negDur.duration, 0, "负 duration 容错为 0")

        // RecordingResult 默认 isolatedMicAudioURL 向后兼容
        let legacyResult = RecordingResult(
            format: .mp4,
            fileURL: URL(fileURLWithPath: "/tmp/demo.mp4"),
            pixelWidth: 1280,
            pixelHeight: 720,
            duration: 5.0,
            fileSizeBytes: 1024,
            thumbnail: nil
        )
        try expectOptionalEqual(legacyResult.isolatedMicAudioURL, nil, "RecordingResult 默认 isolatedMicAudioURL 为 nil")
    }

    // MARK: - 2. sanitize 过滤 NaN/负数/纯标点/空串、合并极短碎片、maxDuration 钳位

    static func test2SanitizeFilteringClampingAndMerging() throws {
        print("[TestRecordingTranscript] 场景2: sanitize 清洗、钳位与短碎片合并")

        let raw: [RecordingTranscriptSegment] = [
            RecordingTranscriptSegment(start: .nan, end: 1.0, text: "无效NaN"),
            RecordingTranscriptSegment(start: 1.0, end: .infinity, text: "无效Inf"),
            RecordingTranscriptSegment(start: -5.0, end: -1.0, text: "完全在0秒之前"),
            RecordingTranscriptSegment(start: 0.2, end: 0.8, text: "   "),
            RecordingTranscriptSegment(start: 0.9, end: 1.1, text: "。"),
            RecordingTranscriptSegment(start: 1.2, end: 1.4, text: " , "),
            RecordingTranscriptSegment(start: 1.5, end: 1.7, text: "...？！"),
            // 负 start、合法 end → 钳位 start=0
            RecordingTranscriptSegment(start: -0.4, end: 1.0, text: "先点击", confidence: 0.8),
            // 紧随短词，间隔 0.1s <= 0.15s，前段长度 3 <= 4 且无句末标点 → 应合并
            RecordingTranscriptSegment(start: 1.1, end: 2.5, text: "设置按钮", confidence: 1.0),
            // 前段以句号结尾 → 绝不合并
            RecordingTranscriptSegment(start: 3.0, end: 3.8, text: "完成。"),
            RecordingTranscriptSegment(start: 3.85, end: 5.0, text: "下一步看日志"),
            // 倒序 & 超出 maxDuration=10.0 → 应排序并钳位
            RecordingTranscriptSegment(start: 9.0, end: 14.0, text: "结尾验证"),
            // start > end → 修正 end >= start
            RecordingTranscriptSegment(start: 7.0, end: 6.5, text: "反转时间"),
            // 间隔 0.8s > 0.15s → 不合并
            RecordingTranscriptSegment(start: 6.0, end: 6.2, text: "短"),
        ]

        let sanitized = RecordingTranscriptFormatter.sanitize(raw, maxDuration: 10.0)
        try expectEqual(sanitized.count, 6, "清洗合并后应剩 6 段，实际 \(sanitized)")

        try expectEqual(sanitized[0].start, 0.0, "负 start 钳位到 0")
        try expectEqual(sanitized[0].end, 2.5, "短碎片合并后 end 取后者")
        try expectEqual(sanitized[0].text, "先点击设置按钮", "短中文碎片自然拼接无多余空格")
        try expectOptionalEqual(sanitized[0].confidence, 0.9, "合并 confidence 取平均")

        try expectEqual(sanitized[1].text, "完成。", "句末标点段不与下一段合并")
        try expectEqual(sanitized[2].text, "下一步看日志", "句末后的段独立保留")
        try expectEqual(sanitized[3].text, "短", "间隔大于 0.15s 不合并")
        try expectEqual(sanitized[4].start, 7.0, "反转时间 start 保持 7.0")
        try expectEqual(sanitized[4].end, 7.0, "反转时间 end 钳位 >= start")
        try expectEqual(sanitized[4].text, "反转时间", "反转时间文本保留")
        try expectEqual(sanitized[5].start, 9.0, "结尾段排序到最后")
        try expectEqual(sanitized[5].end, 10.0, "超出 maxDuration 的 end 钳位到 10.0")

        // 超过 12s 合并上限不应合并
        let tooLongMerged = RecordingTranscriptFormatter.sanitize([
            RecordingTranscriptSegment(start: 0.0, end: 0.5, text: "然后"),
            RecordingTranscriptSegment(start: 0.6, end: 13.0, text: "这是一段超过十二秒的长句"),
        ])
        try expectEqual(tooLongMerged.count, 2, "合并后总时长超过 12s 不应合并")
    }

    // MARK: - 3. slice 裁剪区间交集过滤

    static func test3SliceWindowIntersection() throws {
        print("[TestRecordingTranscript] 场景3: slice 时间窗精准交集")

        let segments = [
            RecordingTranscriptSegment(start: 0.0, end: 2.0, text: "窗口前"),
            RecordingTranscriptSegment(start: 2.0, end: 4.5, text: "左边界交集"),
            RecordingTranscriptSegment(start: 5.0, end: 6.0, text: "窗口内"),
            RecordingTranscriptSegment(start: 6.0, end: 6.0, text: "零时长点在窗口内"),
            RecordingTranscriptSegment(start: 8.0, end: 11.0, text: "右边界交集"),
            RecordingTranscriptSegment(start: 11.0, end: 13.0, text: "窗口后"),
        ]
        let range = VideoTrimRange(start: 3.0, end: 8.5, totalDuration: 15.0)
        let sliced = RecordingTranscriptFormatter.slice(segments, in: range)

        try expectEqual(
            sliced.map(\.text),
            ["左边界交集", "窗口内", "零时长点在窗口内", "右边界交集"],
            "应精准保留与 [3.0, 8.5] 有交集的段"
        )
        // 验证时间戳保持相对原视频 0s
        try expectEqual(sliced[0].start, 2.0, "保留原始 start 时间戳")
        try expectEqual(sliced[3].end, 11.0, "保留原始 end 时间戳")

        // 零时长点刚好落在区间外
        let tightRange = VideoTrimRange(start: 6.1, end: 7.0, totalDuration: 15.0)
        try expectTrue(
            RecordingTranscriptFormatter.slice(segments, in: tightRange).isEmpty,
            "无交集窗口返回空数组"
        )
    }

    // MARK: - 4. renderMCPSection 与 searchablePlainText

    static func test4RenderMCPSectionAndSearchableText() throws {
        print("[TestRecordingTranscript] 场景4: renderMCPSection 与 searchablePlainText")

        let range = VideoTrimRange(start: 0.0, end: 20.0, totalDuration: 20.0)

        // nil / 无语音 / 仅标点 / 窗口外 → 均返回 nil
        try expectOptionalEqual(
            RecordingTranscriptFormatter.renderMCPSection(transcript: nil, range: range),
            nil,
            "nil transcript 返回 nil"
        )

        let noSpeech = RecordingTranscriptFile(
            locale: "zh_CN",
            engine: "no_audio",
            audioSource: "none",
            duration: 10.0,
            hasAudioTrack: false,
            segments: []
        )
        try expectOptionalEqual(
            RecordingTranscriptFormatter.renderMCPSection(transcript: noSpeech, range: range),
            nil,
            "无语音返回 nil"
        )

        let punctuationOnly = RecordingTranscriptFile(
            locale: "zh_CN",
            engine: "apple_speech_transcriber_v26",
            audioSource: "isolated_mic",
            duration: 10.0,
            hasAudioTrack: true,
            segments: [RecordingTranscriptSegment(start: 1.0, end: 2.0, text: "。？！")]
        )
        try expectOptionalEqual(
            RecordingTranscriptFormatter.renderMCPSection(transcript: punctuationOnly, range: range),
            nil,
            "仅标点噪音段清洗后无有效语音应返回 nil"
        )

        let micFile = RecordingTranscriptFile(
            locale: "zh_CN",
            engine: "apple_speech_transcriber_v26",
            audioSource: "isolated_mic",
            duration: 20.0,
            hasAudioTrack: true,
            segments: [
                RecordingTranscriptSegment(start: 1.02, end: 5.52, text: "这里点击导出按钮"),
                RecordingTranscriptSegment(start: 6.20, end: 11.52, text: "然后出现卡顿"),
                RecordingTranscriptSegment(start: 15.0, end: 18.0, text: "窗口外尾部说明"),
            ]
        )

        let subRange = VideoTrimRange(start: 0.0, end: 12.0, totalDuration: 20.0)
        let rendered = try unwrap(
            RecordingTranscriptFormatter.renderMCPSection(transcript: micFile, range: subRange),
            "有效纯麦语音应输出口述区块"
        )
        try expectTrue(
            rendered.hasPrefix("口述转写 (Speech · zh_CN · 纯麦离线 · 仅供参考, 2段):"),
            "头部标注纯麦离线与段数，实际: \(rendered)"
        )
        try expectTrue(rendered.contains("  [01.02s-05.52s] 这里点击导出按钮"), "包含对齐时间戳第1段")
        try expectTrue(rendered.contains("  [06.20s-11.52s] 然后出现卡顿"), "包含对齐时间戳第2段")
        try expectTrue(!rendered.contains("窗口外尾部说明"), "不混入窗口外废话")

        // 非 isolated_mic 且 locale 为空 → 省去 locale 且标注离线
        let videoAudioNoLocale = RecordingTranscriptFile(
            locale: "",
            engine: "apple_sf_speech_ondevice",
            audioSource: "video_audio_track",
            duration: 10.0,
            hasAudioTrack: true,
            segments: [
                RecordingTranscriptSegment(start: 1.0, end: 2.0, text: "第一段"),
                RecordingTranscriptSegment(start: 3.0, end: 4.0, text: "第二段"),
                RecordingTranscriptSegment(start: 5.0, end: 6.0, text: "第三段"),
            ]
        )
        let truncated = try unwrap(
            RecordingTranscriptFormatter.renderMCPSection(
                transcript: videoAudioNoLocale,
                range: VideoTrimRange.full(duration: 10.0),
                maxSegments: 2
            ),
            "截断场景应输出口述区块"
        )
        try expectTrue(
            truncated.hasPrefix("口述转写 (Speech · 离线 · 仅供参考, 3段):"),
            "空 locale 省略且标注离线，实际: \(truncated)"
        )
        try expectTrue(
            truncated.contains("  (其余 1 段已省略，可缩小 start_sec/end_sec 查看)"),
            "超过 maxSegments 附省略提示"
        )

        // searchablePlainText 截断与过滤
        let plain = RecordingTranscriptFormatter.searchablePlainText(from: micFile, maxChars: 12)
        try expectEqual(plain.count, 12, "searchablePlainText 按 maxChars 截断")
        try expectTrue(plain.hasPrefix("这里点击导出按钮"), "searchablePlainText 保留正文")
        try expectEqual(RecordingTranscriptFormatter.searchablePlainText(from: nil), "", "nil 返回空串")
    }

    // MARK: - 5. RecordingMotionAnalyzer.renderSummaryText 集成与零破坏

    static func test5MotionSummaryIntegration() throws {
        print("[TestRecordingTranscript] 场景5: renderSummaryText 融合口述转写与零破坏")

        let diagnostics = RecordingMotionAnalyzer.analyze(
            samples: [
                VideoMotionFrameSample(timestamp: 0.0, dtSeconds: 0.0, madScore: 0.0, changedRatio: 0.0, changedBBox: nil),
                VideoMotionFrameSample(timestamp: 1.0, dtSeconds: 1.0, madScore: 0.08, changedRatio: 0.12, changedBBox: NormalizedCropROI(x: 0.2, y: 0.2, width: 0.3, height: 0.3)),
            ],
            durationSeconds: 10.0,
            pixelWidth: 1280,
            pixelHeight: 720,
            nominalFPS: 30,
            actualFrameCount: 300
        )
        let events = [
            RecordingTelemetryEvent(timestamp: 1.2, kind: .leftClick, normalizedX: 0.3, normalizedY: 0.4),
        ]
        let transcript = RecordingTranscriptFile(
            locale: "zh_CN",
            engine: "apple_speech_transcriber_v26",
            audioSource: "isolated_mic",
            duration: 10.0,
            hasAudioTrack: true,
            segments: [
                RecordingTranscriptSegment(start: 1.0, end: 3.0, text: "窗口内口述"),
                RecordingTranscriptSegment(start: 7.0, end: 9.0, text: "窗口外口述"),
            ]
        )

        let baseline = RecordingMotionAnalyzer.renderSummaryText(
            diagnostics: diagnostics,
            range: VideoTrimRange.full(duration: 10.0),
            events: events,
            sourceApp: "Safari",
            captureID: "cap-01"
        )
        let explicitNil = RecordingMotionAnalyzer.renderSummaryText(
            diagnostics: diagnostics,
            range: VideoTrimRange.full(duration: 10.0),
            events: events,
            sourceApp: "Safari",
            captureID: "cap-01",
            transcript: nil
        )
        try expectEqual(explicitNil, baseline, "transcript: nil 输出必须与默认参数逐字节一致")
        try expectTrue(!baseline.contains("口述转写"), "无 transcript 时不出现口述区块")

        let withSpeech = RecordingMotionAnalyzer.renderSummaryText(
            diagnostics: diagnostics,
            range: VideoTrimRange(start: 0.0, end: 5.0, totalDuration: 10.0),
            events: events,
            sourceApp: "Safari",
            captureID: "cap-01",
            transcript: transcript
        )
        let eventPos = try unwrap(withSpeech.range(of: "交互事件")?.lowerBound, "含交互事件")
        let speechPos = try unwrap(withSpeech.range(of: "口述转写")?.lowerBound, "含口述转写")
        let nextPos = try unwrap(withSpeech.range(of: "下一步建议")?.lowerBound, "含下一步建议")
        try expectTrue(eventPos < speechPos && speechPos < nextPos, "口述转写位于交互事件与下一步建议之间")
        try expectTrue(withSpeech.contains("窗口内口述"), "包含窗口内口述")
        try expectTrue(!withSpeech.contains("窗口外口述"), "按 range 同步裁切掉窗口外口述")
    }

    // MARK: - 6. StoryboardPlanner .speech 锚点与优先级

    static func test6StoryboardSpeechAnchorPriority() throws {
        print("[TestRecordingTranscript] 场景6: StoryboardPlanner .speech 锚点与权重优先级")

        let range = VideoTrimRange.full(duration: 10.0)
        let speech = [
            RecordingTranscriptSegment(start: 4.5, end: 6.0, text: "说明这个表单校验问题"),
        ]

        // 无视觉变化/事件，但有口述 → 抽取 .speech 锚点，且不误判 hadVisualMotion
        let speechOnly = StoryboardPlanner.planFrames(
            range: range,
            maxFrames: 4,
            events: [],
            deltaSamples: [],
            samplingMode: .event,
            hitches: [],
            transcriptSegments: speech
        )
        try expectTrue(!speechOnly.hadVisualMotion, "纯口述不误判 hadVisualMotion")
        let speechFrame = try unwrap(
            speechOnly.frames.first { $0.reason == .speech },
            "应抽取至少一个 .speech 锚点"
        )
        try expectEqual(speechFrame.timestamp, 4.5, ".speech 锚点时间戳对齐段起点")
        try expectTrue(speechFrame.label.contains("口述"), "label 含中文描述口述，实际: \(speechFrame.label)")

        // 与高权重事件（点击/双击/卡顿）竞争名额时，.speech(0.80) 优先级低于它们
        let clickAndHitchEvents = [
            RecordingTelemetryEvent(timestamp: 2.0, kind: .doubleClick, normalizedX: 0.5, normalizedY: 0.5),
        ]
        let hitches = [
            MotionHitchEvent(segmentIndex: 1, start: 6.0, end: 7.0, stallMs: 1000, kind: .staticFrames, frameCount: 30),
        ]
        let crowded = StoryboardPlanner.planFrames(
            range: range,
            maxFrames: 4, // start + end + 仅剩 2 个名额
            events: clickAndHitchEvents,
            deltaSamples: [],
            samplingMode: .event,
            hitches: hitches,
            transcriptSegments: [RecordingTranscriptSegment(start: 4.5, end: 5.5, text: "被高优事件挤掉")]
        )
        try expectTrue(
            !crowded.frames.contains { $0.reason == .speech },
            "名额紧张时 .speech 优先级应低于 doubleClick/hitch"
        )

        // 空 transcriptSegments 保持零变化
        let emptyTranscript = StoryboardPlanner.planFrames(
            range: range,
            maxFrames: 4,
            events: [],
            deltaSamples: [],
            samplingMode: .event
        )
        try expectTrue(!emptyTranscript.frames.contains { $0.reason == .speech }, "空转写无 .speech 帧")
    }

    // MARK: - 7. HistoryDiskCodec.transcriptURL 与 decodeTranscript（含路径穿越防护）

    static func test7HistoryDiskCodecTranscriptAndPathGuard() throws {
        print("[TestRecordingTranscript] 场景7: HistoryDiskCodec transcriptURL 与路径穿越防护")

        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent("snapcut-transcript-test-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempDir) }

        let id = "2026-12-26T03:00:00Z-abc123"
        let expectedURL = tempDir.appendingPathComponent("\(id).transcript.json", isDirectory: false)
        try expectEqual(HistoryDiskCodec.transcriptURL(in: tempDir, id: id), expectedURL, "transcriptURL 命名规范")

        // 不存在返回 nil
        try expectOptionalEqual(HistoryDiskCodec.decodeTranscript(in: tempDir, id: id), nil, "文件不存在返回 nil")

        // 正常写入并解码
        let sample = RecordingTranscriptFile(
            locale: "zh_CN",
            engine: "apple_speech_transcriber_v26",
            audioSource: "isolated_mic",
            duration: 8.2,
            hasAudioTrack: true,
            segments: [RecordingTranscriptSegment(start: 0.5, end: 3.1, text: "测试Sidecar解码", confidence: 0.91)]
        )
        let encoded = try JSONEncoder().encode(sample)
        try encoded.write(to: expectedURL)

        let decoded = HistoryDiskCodec.decodeTranscript(in: tempDir, id: id)
        try expectOptionalEqual(decoded, sample, "decodeTranscript 成功解码真实文件")

        // 损坏 JSON 返回 nil
        let corruptID = "corrupt-01"
        try Data("{broken".utf8).write(to: HistoryDiskCodec.transcriptURL(in: tempDir, id: corruptID))
        try expectOptionalEqual(HistoryDiskCodec.decodeTranscript(in: tempDir, id: corruptID), nil, "损坏 JSON 返回 nil")

        // 路径穿越防护
        for badID in ["", ".", "..", "../escape", "a/b", "a\\b"] {
            try expectOptionalEqual(
                HistoryDiskCodec.decodeTranscript(in: tempDir, id: badID),
                nil,
                "非法 ID (\(badID)) 必须拒绝读取"
            )
        }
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

    static func unwrap<T>(_ value: T?, _ label: String) throws -> T {
        guard let value else { throw Failure.message("\(label)：期望非 nil，实际 nil") }
        return value
    }

    static func expectTrue(_ condition: Bool, _ label: String) throws {
        guard condition else { throw Failure.message("\(label)：期望 true，实际 false") }
    }

    static func expectEqual<T: Equatable>(_ actual: T, _ expected: T, _ label: String) throws {
        guard actual == expected else {
            throw Failure.message("\(label)：期望 \(expected)，实际 \(actual)")
        }
    }

    static func expectOptionalEqual<T: Equatable>(_ actual: T?, _ expected: T?, _ label: String) throws {
        guard actual == expected else {
            throw Failure.message(
                "\(label)：期望 \(expected.map { "\($0)" } ?? "nil")，实际 \(actual.map { "\($0)" } ?? "nil")"
            )
        }
    }
}
