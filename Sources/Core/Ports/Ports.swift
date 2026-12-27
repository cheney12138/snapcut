import CoreGraphics
import Foundation

/// 六边形架构 · 端口（Ports）
///
/// ## 依赖方向铁律
/// ```
///        ┌──────────────── UI / Adapters（AppKit、SCK、Vision、Carbon、文件系统）──┐
///        │                             ↓ 只依赖端口                              │
///        │                        Core/Ports（本文件）                            │
///        │                             ↓ 只依赖领域                                │
///        └──────────────────────  Core/Domain（纯数据 + 纯算法）───────────────────┘
/// ```
/// - `Sources/Core/**` 只允许 import Foundation / CoreGraphics / os。
///   **禁止** AppKit / ScreenCaptureKit / Vision / Carbon / UniformTypeIdentifiers。
///   由 `scripts/check-architecture.sh` 强制，`make dev` 会跑。
/// - 领域与用例不知道「屏幕是 ScreenCaptureKit 拍的」「文字是 Vision 识的」，
///   只认这些协议。换实现（比如窗口截图改 CGWindowList）不需要动 Core。
/// - 测试替身不进代码库：验证走真实运行（项目纪律），端口的存在是为了**边界清晰**，
///   不是为了 mock。

// MARK: - 屏幕采集

/// 屏幕/窗口采集端口。适配器：`SCKCapture`（ScreenCaptureKit）
public protocol ScreenCapturing: Sendable {
    /// 采集整块显示器（物理像素，不缩放）
    func captureDisplay(_ displayID: CGDirectDisplayID) async throws -> CGImage
}

// MARK: - 剪贴板

/// 剪贴板写入端口。适配器：`ClipboardWriter`（NSPasteboard）
@MainActor
public protocol ClipboardWriting {
    /// 写入图片，返回是否至少写入一种格式
    @discardableResult
    func writeImage(_ image: CGImage) -> Bool
    /// 写入图片并按导出分辨率策略处理缩放与 DPI 元信息，返回是否至少写入一种格式
    @discardableResult
    func writeImage(_ image: CGImage, scale: CGFloat?, exportScale: ImageExportScale) -> Bool
    /// 写入纯文本（OCR 取字 / 复制文件路径用）
    @discardableResult
    func writeText(_ text: String) -> Bool
    /// 写入文件引用（以及 GIF 动图数据），支持直接粘贴到访达或聊天工具
    @discardableResult
    func writeFileURL(_ url: URL) -> Bool
}

public extension ClipboardWriting {
    @discardableResult
    func writeImage(_ image: CGImage, scale: CGFloat?, exportScale: ImageExportScale) -> Bool {
        writeImage(image)
    }
}

// MARK: - 历史

/// 历史记录端口。适配器：`FileHistoryStore`（~/Library/Application Support）
@MainActor
public protocol HistoryRecording {
    /// 记录一次导出（复制/保存/贴图/OCR 原图都算）
    func record(_ image: CGImage)
    /// 记录一次导出并附带元数据（应用名/窗口标题/原始底图/可编辑矢量标注层）
    func record(_ image: CGImage, metadata: HistoryCaptureMetadata?)
    /// 记录一次录屏 / GIF 产物（仅存缩略图与原文件路径索引，不拷贝原视频）
    func recordMedia(_ result: RecordingResult, sourceApp: String?)
    /// 按媒体文件路径移除历史索引（用户在通知/预览窗点击「丢弃」时同步清理，避免留死链）
    func removeMediaRecord(forFileURL url: URL)
    /// 保存录屏遥测 Sidecar 文件（与媒体同目录伴随存储）
    func saveRecordingTelemetry(_ telemetry: RecordingTelemetryFile, forFileURL url: URL)
    /// 读取录屏遥测 Sidecar 文件（不存在或损坏返回 nil）
    func loadRecordingTelemetry(forFileURL url: URL) -> RecordingTelemetryFile?
    /// 保存录屏离线语音转写 Sidecar 文件（`<id>.transcript.json`）
    func saveRecordingTranscript(_ transcript: RecordingTranscriptFile, forFileURL url: URL)
    /// 读取录屏离线语音转写 Sidecar 文件（不存在或损坏返回 nil）
    func loadRecordingTranscript(forFileURL url: URL) -> RecordingTranscriptFile?
    /// 移除某媒体文件关联的旧转写 Sidecar（如原地裁剪覆盖视频后失效旧时间戳）
    func invalidateRecordingTranscript(forFileURL url: URL)
}

public extension HistoryRecording {
    func record(_ image: CGImage, metadata: HistoryCaptureMetadata?) {
        record(image)
    }

    func recordMedia(_ result: RecordingResult, sourceApp: String?) {}

    func removeMediaRecord(forFileURL url: URL) {}

    func saveRecordingTelemetry(_ telemetry: RecordingTelemetryFile, forFileURL url: URL) {}

    func loadRecordingTelemetry(forFileURL url: URL) -> RecordingTelemetryFile? { nil }

    func saveRecordingTranscript(_ transcript: RecordingTranscriptFile, forFileURL url: URL) {}

    func loadRecordingTranscript(forFileURL url: URL) -> RecordingTranscriptFile? { nil }

    func invalidateRecordingTranscript(forFileURL url: URL) {}
}

// MARK: - 离线语音转写

/// 本地 100% 离线语音转写端口（macOS 26+ 原生 SpeechTranscriber，macOS 15 优雅降级）
public protocol SpeechTranscribing: Sendable {
    /// 对音频或视频文件执行 100% 离线转写；无音轨或不支持时返回带状态标记的结果，绝不弹窗、绝不崩溃
    func transcribe(
        mediaURL: URL,
        preferredLocaleIdentifier: String?,
        audioSourceLabel: String
    ) async -> RecordingTranscriptFile?
}

// MARK: - OCR

/// 文字识别端口。适配器：`VisionTextRecognizer`（Vision 框架，本地离线）
public protocol TextRecognizing: Sendable {
    /// 识别图中文字，按阅读顺序拼接；未识别到返回空串
    func recognize(_ image: CGImage) async throws -> String
    /// 结构化识别图中文字、二维码与 Markdown 表格
    func recognizeStructured(_ image: CGImage) async throws -> StructuredOCRResult
    /// 检测图中全部敏感信息（邮箱/手机/API Key/JWT/密钥参数/IP/身份证）的精确归一化坐标框（Y-down）
    func detectSensitiveRegions(_ image: CGImage) async throws -> [DetectedSensitiveRegion]
    /// 按用户配置的脱敏规则检测图中敏感信息归一化坐标框（Y-down）
    func detectSensitiveRegions(_ image: CGImage, config: RedactionRuleConfig) async throws -> [DetectedSensitiveRegion]
}

public extension TextRecognizing {
    func recognizeStructured(_ image: CGImage) async throws -> StructuredOCRResult {
        let text = try await recognize(image)
        return StructuredOCRResult(
            plainText: text,
            qrCodes: [],
            markdownTable: nil,
            tableRowCount: 0,
            tableColumnCount: 0
        )
    }

    func detectSensitiveRegions(_ image: CGImage, config: RedactionRuleConfig) async throws -> [DetectedSensitiveRegion] {
        try await detectSensitiveRegions(image)
    }
}

// MARK: - 全局热键

/// 热键修饰符（领域自己的取值，不泄漏 Carbon/NSEvent 类型）
public struct HotkeyModifiers: OptionSet, Sendable {
    public let rawValue: Int
    public init(rawValue: Int) { self.rawValue = rawValue }
    public static let command = HotkeyModifiers(rawValue: 1 << 0)
    public static let shift = HotkeyModifiers(rawValue: 1 << 1)
    public static let option = HotkeyModifiers(rawValue: 1 << 2)
    public static let control = HotkeyModifiers(rawValue: 1 << 3)
}

/// 全局热键端口。适配器：`CarbonHotKeyCenter`（RegisterEventHotKey）
@MainActor
public protocol HotkeyRegistering {
    @discardableResult
    func register(keyCode: UInt32, modifiers: HotkeyModifiers, action: @escaping @MainActor () -> Void) -> UInt32?
    func unregister(_ id: UInt32?)
}

// MARK: - 权限

/// 屏幕录制权限端口。适配器：`TCCPermission`（CoreGraphics TCC）
@MainActor
public protocol ScreenPermissionChecking {
    /// 只查不弹
    func isGranted() -> Bool
    /// 弹系统确认窗（由系统引导用户去设置页）
    func request()
    /// 用户主动打开设置页
    func openSettings()
}

// MARK: - 贴图

/// 贴图展示端口。适配器：`PinWindowController`（NSWindow）
@MainActor
public protocol PinningPresenting {
    /// 把图片钉在屏幕上（rect 为 AppKit 全局坐标）
    func pin(_ image: CGImage, atGlobalRect rect: CGRect)
}

// MARK: - 屏幕录制（MP4 / GIF）

/// 录制启动请求（领域与 UI 只传坐标、屏幕参数与偏好，不感知 SCStream / AVAssetWriter）
public struct ScreenRecordingRequest: Sendable {
    public let regionGlobal: CGRect
    public let displayID: CGDirectDisplayID
    public let screenFrame: CGRect
    public let backingScale: CGFloat
    public let preferDisplayP3: Bool
    public let options: RecordingOptions
    public let outputURL: URL
    public let isTemporaryFile: Bool
    /// 需要**入镜**的本 App 窗口（演示增强叠加窗：点击涟漪 / 按键浮标）
    ///
    /// 语义是白名单例外：录制器默认进程级排除 Snapcut 全部窗口（控制条、选区框、Toast），
    /// 这里列出的窗口 ID 会作为 `SCContentFilter(exceptingWindows:)` 重新放回画面，
    /// 从而做到「录制者肉眼所见 = 视频所见」，且 MP4 / GIF 天然同源，零逐帧合成开销。
    public let includedOverlayWindowIDs: [CGWindowID]
    /// 双屏同时录制合画布局（为 `nil` 时走单屏/选区录制路径）
    public let multiDisplayLayout: MultiDisplayRecordingLayout?
    /// 双屏录制时按显示器维度分组的白名单入镜叠加窗口 ID
    public let includedOverlayWindowIDsByDisplay: [CGDirectDisplayID: [CGWindowID]]
    /// 控制条窗口 ID（可选）。`RecordingControlBar` 外围包含 28pt 透明阴影 padding，
    /// 无法直接用 `SCWindow.frame` 判定与录屏区域的几何相交；由 UI 按真实视觉玻璃栏边界判定后传入。
    public let controlBarWindowID: CGWindowID?
    /// 控制条的真实视觉玻璃栏边界是否与当前录屏区域相交（仅当 `true` 时将 `controlBarWindowID` 加入排除列表）
    public let controlBarIntersectsRegion: Bool

    public var isMultiDisplay: Bool { multiDisplayLayout != nil }

    public init(
        regionGlobal: CGRect,
        displayID: CGDirectDisplayID,
        screenFrame: CGRect,
        backingScale: CGFloat,
        preferDisplayP3: Bool,
        options: RecordingOptions,
        outputURL: URL,
        isTemporaryFile: Bool = false,
        includedOverlayWindowIDs: [CGWindowID] = [],
        multiDisplayLayout: MultiDisplayRecordingLayout? = nil,
        includedOverlayWindowIDsByDisplay: [CGDirectDisplayID: [CGWindowID]] = [:],
        controlBarWindowID: CGWindowID? = nil,
        controlBarIntersectsRegion: Bool = false
    ) {
        self.regionGlobal = regionGlobal
        self.displayID = displayID
        self.screenFrame = screenFrame
        self.backingScale = backingScale
        self.preferDisplayP3 = preferDisplayP3
        self.options = options
        self.outputURL = outputURL
        self.isTemporaryFile = isTemporaryFile
        self.includedOverlayWindowIDs = includedOverlayWindowIDs
        self.multiDisplayLayout = multiDisplayLayout
        self.includedOverlayWindowIDsByDisplay = includedOverlayWindowIDsByDisplay
        self.controlBarWindowID = controlBarWindowID
        self.controlBarIntersectsRegion = controlBarIntersectsRegion
    }
}

/// 录制运行期事件（回传给控制条更新计时、音频电平动效与状态）
public enum ScreenRecordingEvent: Sendable {
    case started
    case progress(elapsed: TimeInterval)
    /// 实时音频收录归一化电平（0.0...1.0；静音或未启用轨为 0）
    case audioLevels(system: Float, microphone: Float)
    case paused(elapsed: TimeInterval)
    case resumed
    case failed(String)
    /// 录制期间发生设备中断（如外接显示器断开）但已安全封包落盘
    case interruptedAndSaved(RecordingResult, reason: String)
}

/// 屏幕录制端口。适配器：`SCKScreenRecorder`（SCStream + AVAssetWriter / CGImageDestination）
@MainActor
public protocol ScreenRecording: AnyObject {
    var isRecording: Bool { get }
    var isPaused: Bool { get }
    func start(
        request: ScreenRecordingRequest,
        onEvent: @escaping @MainActor (ScreenRecordingEvent) -> Void
    ) async throws
    func pause() async
    func resume() async
    func stop() async throws -> RecordingResult
    func cancel() async
    /// 通知录制器有显示器在录制过程中断开（双屏录制据此执行降级收尾或安全落盘）
    func handleDisplayDisconnected(_ displayID: CGDirectDisplayID, reason: String) async
    /// 运行期动态更新需要入镜的本 App 叠加窗口白名单（如首次启用实时画板时原地刷新 `SCContentFilter`）
    func updateIncludedOverlayWindowIDs(_ windowIDs: [CGWindowID]) async
    /// 运行期通知控制条真实视觉边界是否与当前录屏区域相交（避免因 28pt 透明阴影 padding 误排除而丢失零排除 fast-path）
    func updateControlBarIntersectsRegion(_ intersects: Bool, windowID: CGWindowID?) async
}

public extension ScreenRecording {
    func handleDisplayDisconnected(_ displayID: CGDirectDisplayID, reason: String) async {}
    func updateIncludedOverlayWindowIDs(_ windowIDs: [CGWindowID]) async {}
    func updateControlBarIntersectsRegion(_ intersects: Bool, windowID: CGWindowID?) async {}
}

// MARK: - 录屏后处理（头尾裁剪 / MP4 → GIF）

/// 录制产物后处理端口（裁剪与转 GIF 都是「拿一个文件换另一个文件」）。
/// 适配器：`VideoPostProcessor`（AVFoundation + ImageIO）
///
/// 为什么独立于 `ScreenRecording`：录制会话有生命周期与实时状态，后处理是纯文件变换，
/// 可以在录制结束很久之后（甚至对历史文件）独立调用，两者混在一个端口里会让
/// 内存录制器背上传导出责任。
public protocol VideoPostProcessing: Sendable {
    /// 裁剪 MP4 头尾：输出新文件到 destinationURL
    ///
    /// - 若 `destinationURL` 与 `sourceURL` 相同：实现必须先写同目录临时文件再原子替换
    ///   （直接就地写会读到正在被自己截断的文件，产出损坏视频）
    /// - 优先无损快裁（passthrough），失败时实现可降级重导出
    func trimMP4(
        sourceURL: URL,
        range: VideoTrimRange,
        destinationURL: URL
    ) async throws -> RecordingResult

    /// 读取本地视频文件（MP4 / MOV 等）的元信息与首帧缩略图，供外部视频打开预览 / 裁剪 / 转 GIF
    func describeVideo(url: URL) async throws -> RecordingResult

    /// 将 MP4（或其中指定裁剪区间）转为循环 GIF，回调进度 0...1
    func convertMP4ToGIF(
        sourceURL: URL,
        range: VideoTrimRange,
        options: GIFConversionOptions,
        destinationURL: URL,
        onProgress: (@Sendable (Double) -> Void)?
    ) async throws -> RecordingResult

    /// 压缩 / 变速 / 静音导出 MP4，回调进度 0...1
    func exportMP4(
        sourceURL: URL,
        range: VideoTrimRange,
        options: VideoExportOptions,
        destinationURL: URL,
        onProgress: (@Sendable (Double) -> Void)?
    ) async throws -> RecordingResult

    /// 提取指定时间点的视频帧（用于视频预览截帧复制/保存/标注）
    func extractFrame(from sourceURL: URL, at time: TimeInterval) async throws -> CGImage

    /// 对指定裁剪区间进行低成本帧间差分扫描，产出变化率采样序列
    func analyzeVideoMotion(sourceURL: URL, range: VideoTrimRange) async throws -> [VideoFrameDeltaSample]

    /// 生成录屏 AI 分镜拼图与事件时间轴摘要
    func generateStoryboard(
        sourceURL: URL,
        range: VideoTrimRange,
        maxFrames: Int,
        events: [RecordingTelemetryEvent],
        precomputedDeltas: [VideoFrameDeltaSample]?,
        showClickMarkers: Bool,
        sourceApp: String?,
        tier: AIImageQualityTier,
        autoCrop: Bool,
        includeDiagnosticHeader: Bool
    ) async throws -> StoryboardOutput

    /// 将 GIF 动图关键帧抽取并拼合为标准 AI 分镜图（单帧 GIF 直出原帧）
    func generateGIFStoryboard(
        sourceURL: URL,
        maxFrames: Int,
        sourceApp: String?,
        tier: AIImageQualityTier
    ) async throws -> StoryboardOutput
}

/// 分镜接口默认未实现占位错误（便于渐进式接入适配器）
public struct StoryboardNotImplementedError: LocalizedError, Sendable {
    public init() {}
    public var errorDescription: String? { "分镜能力尚未实现" }
}

public extension VideoPostProcessing {
    /// 不关心进度的调用点用这个重载（协议要求不能带默认参数，
    /// 所以用协议扩展把 `onProgress` 变成真正可选）
    func convertMP4ToGIF(
        sourceURL: URL,
        range: VideoTrimRange,
        options: GIFConversionOptions,
        destinationURL: URL
    ) async throws -> RecordingResult {
        try await convertMP4ToGIF(
            sourceURL: sourceURL,
            range: range,
            options: options,
            destinationURL: destinationURL,
            onProgress: nil
        )
    }

    func exportMP4(
        sourceURL: URL,
        range: VideoTrimRange,
        options: VideoExportOptions,
        destinationURL: URL
    ) async throws -> RecordingResult {
        try await exportMP4(
            sourceURL: sourceURL,
            range: range,
            options: options,
            destinationURL: destinationURL,
            onProgress: nil
        )
    }

    func analyzeVideoMotion(sourceURL: URL, range: VideoTrimRange) async throws -> [VideoFrameDeltaSample] {
        throw StoryboardNotImplementedError()
    }

    func generateStoryboard(
        sourceURL: URL,
        range: VideoTrimRange,
        maxFrames: Int,
        events: [RecordingTelemetryEvent],
        precomputedDeltas: [VideoFrameDeltaSample]?,
        showClickMarkers: Bool,
        sourceApp: String?,
        tier: AIImageQualityTier,
        autoCrop: Bool,
        includeDiagnosticHeader: Bool
    ) async throws -> StoryboardOutput {
        throw StoryboardNotImplementedError()
    }

    func generateStoryboard(
        sourceURL: URL,
        range: VideoTrimRange,
        maxFrames: Int,
        events: [RecordingTelemetryEvent],
        precomputedDeltas: [VideoFrameDeltaSample]?,
        showClickMarkers: Bool,
        sourceApp: String?,
        tier: AIImageQualityTier
    ) async throws -> StoryboardOutput {
        try await generateStoryboard(
            sourceURL: sourceURL,
            range: range,
            maxFrames: maxFrames,
            events: events,
            precomputedDeltas: precomputedDeltas,
            showClickMarkers: showClickMarkers,
            sourceApp: sourceApp,
            tier: tier,
            autoCrop: false,
            includeDiagnosticHeader: false
        )
    }

    func generateStoryboard(
        sourceURL: URL,
        range: VideoTrimRange,
        maxFrames: Int,
        events: [RecordingTelemetryEvent],
        precomputedDeltas: [VideoFrameDeltaSample]?,
        showClickMarkers: Bool,
        sourceApp: String?,
        tier: AIImageQualityTier,
        autoCrop: Bool
    ) async throws -> StoryboardOutput {
        try await generateStoryboard(
            sourceURL: sourceURL,
            range: range,
            maxFrames: maxFrames,
            events: events,
            precomputedDeltas: precomputedDeltas,
            showClickMarkers: showClickMarkers,
            sourceApp: sourceApp,
            tier: tier,
            autoCrop: autoCrop,
            includeDiagnosticHeader: false
        )
    }

    func generateGIFStoryboard(
        sourceURL: URL,
        maxFrames: Int,
        sourceApp: String?,
        tier: AIImageQualityTier
    ) async throws -> StoryboardOutput {
        throw StoryboardNotImplementedError()
    }
}

// MARK: - 自动更新

/// 应用更新端口。适配器：`SparkleUpdater`（Sparkle 2 + EdDSA 签名的 appcast）
///
/// 为什么不自写：macOS 上「替换正在运行的 .app」这件事有既定做法（appcast +
/// EdDSA 签名 + 独立的 Installer 辅助进程），自写必然在「签名校验 / 半途失败 /
/// 权限提升 / 退场时机」上翻车。
@MainActor
public protocol AppUpdating: AnyObject {
    /// 手动检查一次更新（会自己弹 Sparkle 的进度/结果窗）
    func checkForUpdates()
    /// 每日后台自动检查（默认开，落盘在 Sparkle 自己的 UserDefaults 键里）
    var automaticallyChecksForUpdates: Bool { get set }
    /// 最近一次检查的时间（nil = 从未）
    var lastCheckDescription: String? { get }
}

// MARK: - 智能框选

/// 视觉识别快照：一次截屏后 Vision 给出的文本行与视觉矩形（均为 AppKit 全局坐标，Y 向上）。
///
/// 为什么打成快照而不是让端口按需回调：智能框选要靠鼠标移动高频取候选，
/// 每次移动都重新跑一遍 Vision 会卡主线程；正确做法是「截一次屏 → 出一份快照 →
/// 之后纯几何查询」。快照只承载坐标，不承载图像，跨并发安全。
public struct SmartVisionSnapshot: Sendable, Equatable {
    /// 文本行矩形（全局 Y-up）
    public let textLines: [CGRect]
    /// 版面视觉矩形（全局 Y-up）
    public let visualRects: [CGRect]
    /// 视觉表格结构（整表 / 行 / 列 / 单元格，全局 Y-up）
    public let visualTables: [DetectedVisualTable]

    public init(
        textLines: [CGRect],
        visualRects: [CGRect],
        visualTables: [DetectedVisualTable] = []
    ) {
        self.textLines = textLines
        self.visualRects = visualRects
        self.visualTables = visualTables
    }

    public static let empty = SmartVisionSnapshot(textLines: [], visualRects: [])
}

/// 辅助功能元素探测端口。适配器：`AXElementProber`（ApplicationServices / AXUIElement）
///
/// 会话纪律：`beginSession()` / `endSession()` 成对包住一次框选交互（拖动期间
/// 高频 hit-test 不该每次都重新建立 AX 连接；退出交互必须及时释放，否则会影响
/// 目标 App 的响应）。
public protocol SmartElementProbing: Sendable {
    /// 是否已获得辅助功能授权（只查不弹，弹窗由引导流程负责）
    func isAccessibilityTrusted() -> Bool
    /// 开始一次交互会话（可重复调用，实现需幂等）
    func beginSession()
    /// 结束会话并释放资源
    func endSession()
    /// 探测光标处的 AX 元素链（由内到外），返回全局 Y-up 坐标候选。
    /// - Parameters:
    ///   - point: 全局坐标（Y 向上）
    ///   - mainScreenHeight: 主屏高度，用于把 AX 的 Y-down 转成 Y-up（多屏/异形屏由适配器统一处理）
    ///   - pid: 需要排除的进程（通常是 Snapcut 自己，避免框到自己）
    func probe(
        atGlobalPoint point: CGPoint,
        mainScreenHeight: CGFloat,
        excludingPID pid: Int32
    ) async -> [SmartSelectionCandidate]
    /// 选区确认瞬间抓取 Desktop Grab 语义上下文（来源 URL + 选区高信号控件线索，绝不读敏感字段值）
    func captureSemanticContext(
        inGlobalRect rect: CGRect,
        mainScreenHeight: CGFloat,
        excludingPID pid: Int32
    ) async -> CaptureSemanticContextFile?
}

public extension SmartElementProbing {
    func captureSemanticContext(
        inGlobalRect rect: CGRect,
        mainScreenHeight: CGFloat,
        excludingPID pid: Int32
    ) async -> CaptureSemanticContextFile? {
        nil
    }
}

/// 视觉版面识别端口。适配器：`VisionLayoutDetector`（Vision，本地离线）
///
/// 返回的矩形一律是 AppKit 全局坐标（Y 向上），像素 → 全局的换算在适配器内完成。
public protocol SmartVisionDetecting: Sendable {
    /// 一次生成单屏 1x 对比度保留灰度图（供表格直扫、文本列精修与 AX 可见边界验真共用）
    func makeOrthogonalGrayImage(in image: CGImage, screenFrame: CGRect) async -> OrthogonalGrayImage?
    /// 识别文本行（用于「先选一行字」的默认层级）
    func detectTextLines(in image: CGImage, screenFrame: CGRect) async -> [CGRect]
    /// 识别版面视觉矩形（严格轴对齐直角卡片/图片/分区块，用于 AX 不可用时的兜底）
    func detectVisualRects(in image: CGImage, screenFrame: CGRect) async -> [CGRect]
    /// 识别表格结构（整表 / 行 / 列 / 单元格），优先复用已生成的 `precomputedGray` 避免重复降采样。
    func detectVisualTables(
        in image: CGImage,
        screenFrame: CGRect,
        textLines: [CGRect],
        candidateRects: [CGRect],
        precomputedGray: OrthogonalGrayImage?
    ) async -> [DetectedVisualTable]
    /// 识别二维码 / 二维条码（光学验真，无边框白底二维码亦能精准命中）
    func detectBarcodes(in image: CGImage, screenFrame: CGRect) async -> [CGRect]
    /// 识别二维码 / 二维条码（光学验真 + 解码载荷，零额外 Vision 开销）
    func detectBarcodesWithPayload(in image: CGImage, screenFrame: CGRect) async -> [DetectedSmartBarcode]
}

public extension SmartVisionDetecting {
    func detectBarcodes(in image: CGImage, screenFrame: CGRect) async -> [CGRect] {
        []
    }

    func detectBarcodesWithPayload(in image: CGImage, screenFrame: CGRect) async -> [DetectedSmartBarcode] {
        await detectBarcodes(in: image, screenFrame: screenFrame).map {
            DetectedSmartBarcode(rectGlobal: $0, payload: nil)
        }
    }
}

// MARK: - AI 工作流（瘦身与宿主投递）

/// AI 图片瘦身与短路径缓存输出产物
public struct AIOptimizedImageArtifact: Sendable {
    public let image: CGImage
    public let encodedData: Data
    public let fileURL: URL
    public let pixelWidth: Int
    public let pixelHeight: Int
    public let byteCount: Int
    public let estimatedTokens: Int
    public let isPNG: Bool

    public init(
        image: CGImage,
        encodedData: Data,
        fileURL: URL,
        pixelWidth: Int,
        pixelHeight: Int,
        byteCount: Int,
        estimatedTokens: Int,
        isPNG: Bool
    ) {
        self.image = image
        self.encodedData = encodedData
        self.fileURL = fileURL
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.byteCount = byteCount
        self.estimatedTokens = estimatedTokens
        self.isPNG = isPNG
    }
}

/// AI 图片瘦身与局部裁切端口。适配器：`AIImageOptimizer`
public protocol AIImageOptimizing: Sendable {
    func optimize(_ image: CGImage, tier: AIImageQualityTier, prefix: String) throws -> AIOptimizedImageArtifact
    func cropAndOptimize(_ image: CGImage, normalizedRect: CGRect, tier: AIImageQualityTier, prefix: String) throws -> AIOptimizedImageArtifact
    func optimizeForDelivery(
        _ image: CGImage,
        tier: AIImageQualityTier,
        prefix: String,
        allowTallSlicing: Bool
    ) throws -> [AIOptimizedImageArtifact]
}

public extension AIImageOptimizing {
    func optimizeForDelivery(
        _ image: CGImage,
        tier: AIImageQualityTier,
        prefix: String,
        allowTallSlicing: Bool
    ) throws -> [AIOptimizedImageArtifact] {
        [try optimize(image, tier: tier, prefix: prefix)]
    }
}

/// Agent 投递执行结果
public struct AgentDeliveryOutcome: Equatable, Sendable {
    public enum Status: Equatable, Sendable {
        /// 已写剪贴板、切回目标宿主并自动投递 ⌘V
        case pastedToHost
        /// 已切到目标宿主并发送 ⌘V，但目标应用未读取剪贴板（例如焦点不在输入框）；载荷已保留在剪贴板待手动 ⌘V
        case activatedPasteUnconfirmed
        /// 无辅助功能权限或关闭了自动粘贴：已写剪贴板并切窗，待用户按 ⌘V
        case copiedAndActivated
        /// 未检测到在线 Agent 宿主：已按 AI 标准压图写剪贴板并落盘短路径
        case fallbackCopiedOnly
    }
    public let status: Status
    public let targetHostName: String?
    public let targetBundleID: String?
    public let targetMode: AgentDeliveryMode?
    public let byteCount: Int
    public let estimatedTokens: Int
    public let shortPath: String

    public init(
        status: Status,
        targetHostName: String?,
        targetBundleID: String? = nil,
        targetMode: AgentDeliveryMode?,
        byteCount: Int,
        estimatedTokens: Int,
        shortPath: String
    ) {
        self.status = status
        self.targetHostName = targetHostName
        self.targetBundleID = targetBundleID
        self.targetMode = targetMode
        self.byteCount = byteCount
        self.estimatedTokens = estimatedTokens
        self.shortPath = shortPath
    }
}

/// Agent 宿主追踪与 GUI/TUI 双协议投递端口。适配器：`AgentDeliveryAdapter`
@MainActor
public protocol AgentDelivering: AnyObject {
    func activeHosts(settings: AIWorkflowSettings) -> [ActiveAgentHost]
    func preferredHost(pinnedBundleID: String?, settings: AIWorkflowSettings) -> ActiveAgentHost?
    func deliver(
        artifacts: [AIOptimizedImageArtifact],
        supplementaryText: String?,
        pinnedBundleID: String?,
        settings: AIWorkflowSettings
    ) async -> AgentDeliveryOutcome
}

// MARK: - 原生离线翻译（F5）

/// 原生离线翻译结果（零联网，使用 macOS 系统 Translation 框架）
public struct OfflineTranslationResult: Equatable, Sendable {
    public let sourceText: String
    public let translatedText: String
    public let sourceLanguageCode: String
    public let targetLanguageCode: String

    public init(
        sourceText: String,
        translatedText: String,
        sourceLanguageCode: String,
        targetLanguageCode: String
    ) {
        self.sourceText = sourceText
        self.translatedText = translatedText
        self.sourceLanguageCode = sourceLanguageCode
        self.targetLanguageCode = targetLanguageCode
    }
}

/// 离线翻译状态/错误语义（区分语言包未下载、不支持语向与运行时错误）
public enum OfflineTranslationError: Error, Equatable, Sendable {
    case emptyInput
    case unsupportedLanguagePair(source: String, target: String)
    case languagePackDownloadRequired(source: String, target: String)
    case translationFailed(String)
}

/// 本地离线翻译端口。适配器：`AppleOfflineTranslator`
public protocol OfflineTranslating: Sendable {
    func translate(_ text: String, preferredTargetLanguage: String) async throws -> OfflineTranslationResult
}

// MARK: - 本地离线诊断与黑匣子

/// 单个交互会话期内的主线程卡顿摘要（空闲期不采样）
public struct SessionHitchMetrics: Sendable, Equatable {
    public let hitchCount: Int
    public let maxHitchMs: Int

    public init(hitchCount: Int = 0, maxHitchMs: Int = 0) {
        self.hitchCount = hitchCount
        self.maxHitchMs = maxHitchMs
    }
}

/// 离线诊断黑匣子端口。适配器：`LocalTraceLogSink`
@MainActor
public protocol DiagnosticTracing {
    func startSessionWatchdog(sessionID: String)
    func stopSessionWatchdog() -> SessionHitchMetrics
    func currentPhysicalMemoryMB() -> Int
    func flushAsync()
    func flushSync()
    func exportDiagnosticReport(headerLines: [String]) throws -> URL
}

// MARK: - 依赖容器（合成根用）

/// 依赖集合：只在合成根（`AppCoordinator`）构造一次，向下注入。
/// 领域/用例不允许直接 new 适配器，也不允许读单例。
@MainActor
public struct Dependencies {
    public let screen: ScreenCapturing
    public let clipboard: ClipboardWriting
    public let history: HistoryRecording
    public let textRecognizer: TextRecognizing
    public let hotkeys: HotkeyRegistering
    public let permission: ScreenPermissionChecking
    public let pinning: PinningPresenting
    public let updating: AppUpdating
    public let recording: ScreenRecording
    public let smartElementProber: SmartElementProbing
    public let smartVisionDetector: SmartVisionDetecting
    public let videoPostProcessor: any VideoPostProcessing
    public let aiOptimizer: any AIImageOptimizing
    public let agentDeliverer: any AgentDelivering
    public let diagnostics: DiagnosticTracing

    public init(
        screen: ScreenCapturing,
        clipboard: ClipboardWriting,
        history: HistoryRecording,
        textRecognizer: TextRecognizing,
        hotkeys: HotkeyRegistering,
        permission: ScreenPermissionChecking,
        pinning: PinningPresenting,
        updating: AppUpdating,
        recording: ScreenRecording,
        smartElementProber: SmartElementProbing,
        smartVisionDetector: SmartVisionDetecting,
        videoPostProcessor: any VideoPostProcessing,
        aiOptimizer: any AIImageOptimizing,
        agentDeliverer: any AgentDelivering,
        diagnostics: DiagnosticTracing
    ) {
        self.screen = screen
        self.clipboard = clipboard
        self.history = history
        self.textRecognizer = textRecognizer
        self.hotkeys = hotkeys
        self.permission = permission
        self.pinning = pinning
        self.updating = updating
        self.recording = recording
        self.smartElementProber = smartElementProber
        self.smartVisionDetector = smartVisionDetector
        self.videoPostProcessor = videoPostProcessor
        self.aiOptimizer = aiOptimizer
        self.agentDeliverer = agentDeliverer
        self.diagnostics = diagnostics
    }
}
