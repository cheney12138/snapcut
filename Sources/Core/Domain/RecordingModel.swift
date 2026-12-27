import CoreGraphics
import Foundation

/// 录屏输出格式
public enum RecordingFormat: String, Codable, Sendable, CaseIterable {
    case mp4
    case gif

    public var fileExtension: String { rawValue }

    public var displayName: String {
        switch self {
        case .mp4: return "MP4"
        case .gif: return "GIF"
        }
    }
}

/// 录屏压缩画质档位（影响 MP4 编码码率与轻量档像素上限，纯领域模型）
public enum RecordingQuality: String, Codable, Sendable, CaseIterable {
    case high      // 高清：高码率原始分辨率，适合精修/设计演示
    case standard  // 标准：清晰度与体积平衡（默认）
    case compact   // 轻量：大幅控体积（最长边 ≤ 1440px + 紧凑码率），适合发聊天工具

    public var displayName: String {
        switch self {
        case .high: return "高清"
        case .standard: return "标准"
        case .compact: return "轻量"
        }
    }

    public var next: RecordingQuality {
        switch self {
        case .high: return .standard
        case .standard: return .compact
        case .compact: return .high
        }
    }

    /// 双屏合画 MP4 的画布长边像素上限（偶数，防止双 4K 超出 H.264 4K 编码上限与体积爆炸）
    public var dualDisplayMaxLongEdge: Int {
        switch self {
        case .high: return 3840
        case .standard: return 2560
        case .compact: return 1920
        }
    }
}

/// 录制会话偏好与运行参数（纯领域模型，支持持久化记忆）
public struct RecordingOptions: Equatable, Codable, Sendable {
    public var format: RecordingFormat
    public var mp4FPS: Int
    public var captureSystemAudio: Bool
    public var captureMicrophone: Bool
    public var showCursor: Bool
    public var gifFPS: Int
    public var gifScale1x: Bool
    /// 演示增强 · 鼠标点击涟漪（左键系统蓝 / 右键琥珀橙，仅录制区内生效）
    ///
    /// 默认 `false`（且旧版 JSON 缺字段时解码同为 `false`）：普通录屏零额外开销、
    /// 也不会凭空在画面上出现装饰元素。
    public var showClickRipple: Bool = false
    /// 演示增强 · 按键浮标（Keystroke HUD，仅回显快捷键与功能键，不回显普通打字）
    public var showKeystrokeHUD: Bool = false
    /// 压缩画质档位（MP4 码率 / 轻量档像素上限）。旧版 JSON 缺字段时回落 `.standard`
    public var quality: RecordingQuality = .standard
    /// 录前倒计时秒数（`0` = 立即开录，`3` = 3 秒倒计时）。旧版 JSON 缺字段时回落 `0`
    public var countdownSeconds: Int = 0
    /// 双屏同时录制 MP4 目标帧率（独立于单屏 `mp4FPS`，仅支持 30 / 60，默认 30）
    public var dualDisplayMP4FPS: Int = 30

    public var effectiveFPS: Int {
        switch format {
        case .mp4: return [30, 60].contains(mp4FPS) ? mp4FPS : 60
        case .gif: return min(24, max(10, gifFPS))
        }
    }

    public func effectiveFPS(isDualDisplay: Bool) -> Int {
        if isDualDisplay {
            return [30, 60].contains(dualDisplayMP4FPS) ? dualDisplayMP4FPS : 30
        }
        return effectiveFPS
    }

    public init(
        format: RecordingFormat = .mp4,
        mp4FPS: Int = 60,
        captureSystemAudio: Bool = true,
        captureMicrophone: Bool = false,
        showCursor: Bool = true,
        gifFPS: Int = 15,
        gifScale1x: Bool = true,
        showClickRipple: Bool = false,
        showKeystrokeHUD: Bool = false,
        quality: RecordingQuality = .standard,
        countdownSeconds: Int = 0,
        dualDisplayMP4FPS: Int = 30
    ) {
        self.format = format
        self.mp4FPS = mp4FPS
        self.captureSystemAudio = captureSystemAudio
        self.captureMicrophone = captureMicrophone
        self.showCursor = showCursor
        self.gifFPS = gifFPS
        self.gifScale1x = gifScale1x
        self.showClickRipple = showClickRipple
        self.showKeystrokeHUD = showKeystrokeHUD
        self.quality = quality
        self.countdownSeconds = max(0, countdownSeconds)
        self.dualDisplayMP4FPS = dualDisplayMP4FPS
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        format = (try? c.decodeIfPresent(RecordingFormat.self, forKey: .format)) ?? .mp4
        mp4FPS = (try? c.decodeIfPresent(Int.self, forKey: .mp4FPS)) ?? 60
        captureSystemAudio = (try? c.decodeIfPresent(Bool.self, forKey: .captureSystemAudio)) ?? true
        captureMicrophone = (try? c.decodeIfPresent(Bool.self, forKey: .captureMicrophone)) ?? false
        showCursor = (try? c.decodeIfPresent(Bool.self, forKey: .showCursor)) ?? true
        gifFPS = (try? c.decodeIfPresent(Int.self, forKey: .gifFPS)) ?? 15
        gifScale1x = (try? c.decodeIfPresent(Bool.self, forKey: .gifScale1x)) ?? true
        // 旧版存档没有这两个键：解码一律回落 false（保持旧行为的「什么都没开」）
        showClickRipple = (try? c.decodeIfPresent(Bool.self, forKey: .showClickRipple)) ?? false
        showKeystrokeHUD = (try? c.decodeIfPresent(Bool.self, forKey: .showKeystrokeHUD)) ?? false
        // 旧版存档同样没有画质与倒计时键：回落「标准画质 + 立即开录」
        quality = (try? c.decodeIfPresent(RecordingQuality.self, forKey: .quality)) ?? .standard
        countdownSeconds = max(0, (try? c.decodeIfPresent(Int.self, forKey: .countdownSeconds)) ?? 0)
        dualDisplayMP4FPS = (try? c.decodeIfPresent(Int.self, forKey: .dualDisplayMP4FPS)) ?? 30
    }
}

/// 录制阶段状态机
public enum RecordingPhase: Equatable, Sendable {
    case preparing
    case recording(elapsed: TimeInterval)
    case paused(elapsed: TimeInterval)
    case finalizing
}

/// 单次录制完成的输出产物描述
public struct RecordingResult: Sendable {
    public let format: RecordingFormat
    public let fileURL: URL
    public let pixelWidth: Int
    public let pixelHeight: Int
    public let duration: TimeInterval
    public let fileSizeBytes: Int64
    public let frameCount: Int
    public let thumbnail: CGImage?
    public let isTemporaryFile: Bool
    /// 可选的独立麦克风纯净人声音轨（仅供本地离线语音转写使用，用完即清理）
    public let isolatedMicAudioURL: URL?

    public init(
        format: RecordingFormat,
        fileURL: URL,
        pixelWidth: Int,
        pixelHeight: Int,
        duration: TimeInterval,
        fileSizeBytes: Int64,
        frameCount: Int = 0,
        thumbnail: CGImage?,
        isTemporaryFile: Bool = false,
        isolatedMicAudioURL: URL? = nil
    ) {
        self.format = format
        self.fileURL = fileURL
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.duration = duration
        self.fileSizeBytes = fileSizeBytes
        self.frameCount = frameCount
        self.thumbnail = thumbnail
        self.isTemporaryFile = isTemporaryFile
        self.isolatedMicAudioURL = isolatedMicAudioURL
    }

    public var formattedDuration: String {
        RecordingGeometry.formatDuration(duration)
    }

    public var formattedSize: String {
        RecordingGeometry.formatBytes(fileSizeBytes)
    }
}

/// 视频头尾裁剪区间（纯领域值类型：自动合法化边界与最小时长保护）
///
/// 领域只表达「保留哪一段」，不感知 AVFoundation 的 CMTimeRange——
/// 换算成 `CMTimeRange` 由适配器负责（外圈才知道导出会话）。
/// 构造即合法化是刻意的：拖柄、键盘微调、程序化重置都走同一个入口，
/// 让「起点越界 / 两端重合产出 0 帧坏文件」这类状态在类型层面不可表示。
public struct VideoTrimRange: Equatable, Sendable {
    /// 裁剪区间最小保留时长（秒），防止左右柄重合产出 0 帧坏文件
    public static let minSpan: TimeInterval = 0.25

    public let start: TimeInterval
    public let end: TimeInterval
    public let totalDuration: TimeInterval

    public init(start: TimeInterval, end: TimeInterval, totalDuration: TimeInterval) {
        let safeTotal = Self.sanitized(totalDuration)
        self.totalDuration = safeTotal
        if safeTotal <= Self.minSpan {
            // 太短的片子不给裁：整段保留（此时没有可用的合法窗口）
            self.start = 0
            self.end = safeTotal
        } else {
            let safeStart = min(max(0, Self.sanitized(start)), safeTotal - Self.minSpan)
            let safeEnd = min(max(safeStart + Self.minSpan, Self.sanitized(end)), safeTotal)
            self.start = safeStart
            self.end = safeEnd
        }
    }

    /// 整段保留
    public static func full(duration: TimeInterval) -> VideoTrimRange {
        VideoTrimRange(start: 0, end: duration, totalDuration: duration)
    }

    public var trimmedDuration: TimeInterval { max(0, end - start) }

    /// 起点在整段中的归一化位置（0...1）
    public var startFraction: Double {
        guard totalDuration > 0 else { return 0 }
        return min(1, max(0, start / totalDuration))
    }

    /// 终点在整段中的归一化位置（0...1）
    public var endFraction: Double {
        guard totalDuration > 0 else { return 1 }
        return min(1, max(0, end / totalDuration))
    }

    /// 只要起点 > 0.05s 或终点距片尾 > 0.05s 且总长 > minSpan 即视为已裁剪
    /// （0.05s 是「拖了一点点」的噪声阈值，避免手指抖动就打出裁剪标记）
    public var isTrimmed: Bool {
        guard totalDuration > Self.minSpan else { return false }
        return start > 0.05 || (totalDuration - end) > 0.05
    }

    /// 拖动左柄：保持右柄不动，新起点不得吃掉 minSpan
    public func updatingStartFraction(_ fraction: Double) -> VideoTrimRange {
        let target = Self.clampFraction(fraction) * totalDuration
        let newStart = max(0, min(target, end - Self.minSpan))
        return VideoTrimRange(start: newStart, end: end, totalDuration: totalDuration)
    }

    /// 拖动右柄：保持左柄不动，新终点不得吃掉 minSpan
    public func updatingEndFraction(_ fraction: Double) -> VideoTrimRange {
        let target = Self.clampFraction(fraction) * totalDuration
        let newEnd = min(totalDuration, max(target, start + Self.minSpan))
        return VideoTrimRange(start: start, end: newEnd, totalDuration: totalDuration)
    }

    /// 把任意时间点收进裁剪区间（播放头 / 时间戳回显用）
    public func clampingTime(_ time: TimeInterval) -> TimeInterval {
        let safe = Self.sanitized(time)
        return min(max(safe, start), end)
    }

    private static func clampFraction(_ fraction: Double) -> Double {
        guard fraction.isFinite else { return 0 }
        return min(1, max(0, fraction))
    }

    /// NaN / 无穷 / 负数统一压成 0（时间值来自 AVFoundation，可能给出 NaN）
    private static func sanitized(_ value: TimeInterval) -> Double {
        guard value.isFinite, value > 0 else { return 0 }
        return value
    }
}

/// MP4 → GIF 的转换参数（纯领域值：不泄漏 AVFoundation / ImageIO 类型）
public struct GIFConversionOptions: Equatable, Sendable {
    /// 目标帧率（适配器会再收到 8...24 区间内）
    public var fps: Int
    /// 最长边像素上限（等比缩放，防 4K 视频产出几十 MB 的 GIF）
    public var maxDimension: Int

    /// 单次转 GIF 的最长允许时长（硬上限 60 秒；超出提示用户先裁剪片段）
    public static let maxDurationSeconds: TimeInterval = 60

    /// 时长宽容度（避免恰好录到 60.02s 被边界抖动拒之门外）
    public static let durationToleranceSeconds: TimeInterval = 0.05

    /// 超过该时长（秒）后自动启动温和瘦身，保证 1 分钟 GIF 也能控在聊天工具可发送体积内
    public static let adaptiveSlimThresholdSeconds: TimeInterval = 20

    public init(fps: Int = 15, maxDimension: Int = 960) {
        self.fps = fps
        self.maxDimension = maxDimension
    }

    /// 按待转换片段时长解析生效参数：
    /// - 超过 60s 硬上限 → 返回 `nil`（调用方拦截并引导先裁剪）；
    /// - `≤ 20s` → 保持用户设定（fps 钳制在 8...24）；
    /// - `20s < d ≤ 40s` → 温和收紧至 `fps ≤ 10`、`maxDimension ≤ 720`；
    /// - `40s < d ≤ 60s` → 进一步收紧至 `fps ≤ 8`、`maxDimension ≤ 720`。
    public func resolved(forDuration duration: TimeInterval) -> GIFConversionOptions? {
        guard duration.isFinite, duration > 0 else { return nil }
        guard duration <= Self.maxDurationSeconds + Self.durationToleranceSeconds else { return nil }
        let baseFPS = min(24, max(8, fps))
        let baseMaxDim = max(64, maxDimension)
        if duration <= Self.adaptiveSlimThresholdSeconds {
            return GIFConversionOptions(fps: baseFPS, maxDimension: baseMaxDim)
        }
        let slimFPS = duration > 40 ? min(baseFPS, 8) : min(baseFPS, 10)
        let slimMaxDim = min(baseMaxDim, 720)
        return GIFConversionOptions(fps: slimFPS, maxDimension: slimMaxDim)
    }
}

/// 录制几何与格式化纯函数
public enum RecordingGeometry {
    /// 视频编码（H.264/HEVC）要求像素宽高为偶数且不低于最小值，避免出现绿边或初始化失败
    public static func targetPixelSize(
        regionPoints: CGSize,
        backingScale: CGFloat,
        options: RecordingOptions
    ) -> (width: Int, height: Int) {
        let scale = max(1, backingScale)
        let rawW = max(16, Int((regionPoints.width * scale).rounded()))
        let rawH = max(16, Int((regionPoints.height * scale).rounded()))
        switch options.format {
        case .mp4:
            // 轻量档：最长边压到 1440px 等比缩放（大选区体积直降）；
            // 高清 / 标准档保持原始物理分辨率，既有像素口径完全不变
            if options.quality == .compact {
                let longest = max(rawW, rawH)
                if longest > Self.compactMaxLongEdge {
                    let ratio = Double(Self.compactMaxLongEdge) / Double(longest)
                    let scaledW = max(16, Int((Double(rawW) * ratio).rounded()))
                    let scaledH = max(16, Int((Double(rawH) * ratio).rounded()))
                    return (evenDown(scaledW, min: 16), evenDown(scaledH, min: 16))
                }
            }
            return (evenDown(rawW, min: 16), evenDown(rawH, min: 16))
        case .gif:
            if options.gifScale1x {
                let w = max(16, Int(regionPoints.width.rounded()))
                let h = max(16, Int(regionPoints.height.rounded()))
                return (evenDown(w, min: 16), evenDown(h, min: 16))
            }
            return (evenDown(rawW, min: 16), evenDown(rawH, min: 16))
        }
    }

    /// 轻量档最长边像素上限（SCK 的 `scalesToFit` 负责硬件高质量等比缩放，无黑边）
    public static let compactMaxLongEdge = 1440

    /// 按画质档位计算 MP4 H.264 目标平均码率（bps）
    ///
    /// 三档共用同一个「像素 × 帧率」基数，只是系数不同：
    /// - `.high` 沿用历史高码率口径（`/10`，上限 24Mbps）
    /// - `.standard` 约降 45% 体积，界面文字依然锐利
    /// - `.compact` 极限控体积，适合聊天工具直发
    public static func targetMP4BitRate(
        width: Int,
        height: Int,
        fps: Int,
        quality: RecordingQuality
    ) -> Int {
        let pixelsPerSecond = Double(max(1, width) * max(1, height) * max(1, fps))
        switch quality {
        case .high:
            return min(24_000_000, max(4_000_000, Int(pixelsPerSecond / 10)))
        case .standard:
            return min(12_000_000, max(2_000_000, Int(pixelsPerSecond * 0.055)))
        case .compact:
            return min(5_000_000, max(1_000_000, Int(pixelsPerSecond * 0.028)))
        }
    }

    private static func evenDown(_ value: Int, min minValue: Int) -> Int {
        let clamped = max(minValue, value)
        return clamped - (clamped % 2)
    }

    public static func formatDuration(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds.rounded(.down)))
        let mins = total / 60
        let secs = total % 60
        return String(format: "%02d:%02d", mins, secs)
    }

    /// 精确到 0.1 秒的时间读数（裁剪区用，`"mm:ss.d"`，如 `"00:04.3"`）
    ///
    /// 为什么不复用 `formatDuration`：裁剪要看见「拖动了 0.3 秒」，
    /// 整秒读数会让左右柄看起来没反应。
    /// 取整到最近的 0.1 秒（而非向下截断）：时间值多是二进制浮点近似，
    /// 向下截断会把 12.3 显示成 12.2 这种「少一格」的错觉。
    public static func formatPreciseTime(_ seconds: TimeInterval) -> String {
        let safe = (seconds.isFinite && seconds > 0) ? seconds : 0
        let totalTenths = Int((safe * 10).rounded())
        let mins = totalTenths / 600
        let secs = (totalTenths % 600) / 10
        let tenths = totalTenths % 10
        return String(format: "%02d:%02d.%d", mins, secs, tenths)
    }

    public static func formatBytes(_ bytes: Int64) -> String {
        let b = max(0, bytes)
        if b < 1024 {
            return "\(b) B"
        } else if b < 1024 * 1024 {
            return String(format: "%.0f KB", Double(b) / 1024.0)
        } else {
            return String(format: "%.1f MB", Double(b) / (1024.0 * 1024.0))
        }
    }
}

// MARK: - 视频导出预设 / 参数 / 纯估算策略

/// 预览导出画质预设（纯领域模型，决定最大边长、帧率上限与目标码率）
public enum VideoExportPreset: String, CaseIterable, Codable, Sendable {
    case original
    case compact1080p
    case mini720p

    public var displayName: String {
        switch self {
        case .original: return "原画"
        case .compact1080p: return "1080p 轻量"
        case .mini720p: return "720p 极小"
        }
    }

    public var shortTag: String {
        switch self {
        case .original: return "export"
        case .compact1080p: return "1080p"
        case .mini720p: return "720p"
        }
    }

    public var maxLongEdge: Int? {
        switch self {
        case .original: return nil
        case .compact1080p: return 1920
        case .mini720p: return 1280
        }
    }

    public var maxFPS: Int? {
        switch self {
        case .original: return nil
        case .compact1080p: return 30
        case .mini720p: return 30
        }
    }
}

/// 视频导出参数（压缩预设 + 倍速 + 是否移除音轨）
public struct VideoExportOptions: Equatable, Codable, Sendable {
    public var preset: VideoExportPreset
    public var playbackRate: Double
    public var stripAudio: Bool

    public init(
        preset: VideoExportPreset = .compact1080p,
        playbackRate: Double = 1.0,
        stripAudio: Bool = false
    ) {
        self.preset = preset
        self.playbackRate = Self.clampRate(playbackRate)
        self.stripAudio = stripAudio
    }

    public var effectivePlaybackRate: Double {
        Self.clampRate(playbackRate)
    }

    public var hasSpeedChange: Bool {
        abs(effectivePlaybackRate - 1.0) > 0.01
    }

    public var formattedRateTag: String {
        let hundredths = Int((effectivePlaybackRate * 100).rounded())
        if hundredths % 100 == 0 {
            return "\(hundredths / 100)x"
        }
        if hundredths % 10 == 0 {
            return "\(hundredths / 100).\((hundredths % 100) / 10)x"
        }
        return String(format: "%d.%02dx", hundredths / 100, hundredths % 100)
    }

    public var filenameSuffix: String {
        var parts: [String] = []
        if preset != .original {
            parts.append(preset.shortTag)
        }
        if hasSpeedChange {
            parts.append(formattedRateTag)
        }
        if stripAudio {
            parts.append("muted")
        }
        if parts.isEmpty {
            parts.append("export")
        }
        return "-" + parts.joined(separator: "-")
    }

    private static func clampRate(_ rate: Double) -> Double {
        guard rate.isFinite else { return 1.0 }
        return min(2.0, max(0.5, rate))
    }
}

/// 视频导出几何、码率、时长与体积估算纯算法
public enum VideoExportPolicy {
    public static func targetSize(
        sourceWidth: Int,
        sourceHeight: Int,
        preset: VideoExportPreset
    ) -> (width: Int, height: Int) {
        let srcW = max(16, sourceWidth)
        let srcH = max(16, sourceHeight)
        var w = srcW
        var h = srcH
        if let limit = preset.maxLongEdge {
            let longest = max(srcW, srcH)
            if longest > limit {
                let ratio = Double(limit) / Double(longest)
                w = max(16, Int((Double(srcW) * ratio).rounded()))
                h = max(16, Int((Double(srcH) * ratio).rounded()))
            }
        }
        return (evenDown(w, min: 16), evenDown(h, min: 16))
    }

    public static func targetFPS(sourceFPS: Double, preset: VideoExportPreset) -> Int {
        let base: Int
        if sourceFPS.isFinite, sourceFPS > 0 {
            base = min(60, max(15, Int(sourceFPS.rounded())))
        } else {
            base = 30
        }
        if let cap = preset.maxFPS {
            return min(base, cap)
        }
        return base
    }

    public static func targetVideoBitRate(
        width: Int,
        height: Int,
        fps: Int,
        preset: VideoExportPreset
    ) -> Int {
        let pps = Double(max(1, width) * max(1, height) * max(1, fps))
        switch preset {
        case .original:
            return min(24_000_000, max(4_000_000, Int(pps * 0.08)))
        case .compact1080p:
            return min(5_500_000, max(1_500_000, Int(pps * 0.045)))
        case .mini720p:
            return min(2_400_000, max(800_000, Int(pps * 0.032)))
        }
    }

    public static func outputDuration(
        sourceDuration: TimeInterval,
        playbackRate: Double
    ) -> TimeInterval {
        guard sourceDuration.isFinite, sourceDuration > 0 else { return 0 }
        let clampedRate = playbackRate.isFinite ? min(2.0, max(0.5, playbackRate)) : 1.0
        return sourceDuration / clampedRate
    }

    public static func estimatedFileSizeBytes(
        sourceWidth: Int,
        sourceHeight: Int,
        sourceFPS: Double,
        sourceDuration: TimeInterval,
        options: VideoExportOptions,
        hasAudio: Bool
    ) -> Int64 {
        let outDuration = outputDuration(
            sourceDuration: sourceDuration,
            playbackRate: options.effectivePlaybackRate
        )
        guard outDuration > 0 else { return 0 }
        let size = targetSize(
            sourceWidth: sourceWidth,
            sourceHeight: sourceHeight,
            preset: options.preset
        )
        let fps = targetFPS(sourceFPS: sourceFPS, preset: options.preset)
        let videoBitRate = targetVideoBitRate(
            width: size.width,
            height: size.height,
            fps: fps,
            preset: options.preset
        )
        let audioBitRate = (!options.stripAudio && hasAudio) ? 128_000 : 0
        let totalBitRate = Double(videoBitRate + audioBitRate)
        let estimated = (totalBitRate * outDuration / 8.0) * 1.04
        guard estimated.isFinite, estimated > 0 else { return 0 }
        return max(0, Int64(estimated.rounded()))
    }

    private static func evenDown(_ value: Int, min minValue: Int) -> Int {
        let clamped = max(minValue, value)
        return clamped - (clamped % 2)
    }
}
