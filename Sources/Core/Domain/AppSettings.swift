import Foundation

/// 应用设置（纯领域数据：不含任何系统类型，可 JSON 编解码）
///
/// 热键用字符串编码（如 "cmd+shift+a"），是纯数据——
/// NSEvent/Carbon 的类型翻译属于适配器职责，不进领域。
public struct AppSettings: Equatable, Sendable, Codable {
    /// 截图完成后的默认动作
    public enum AfterCaptureAction: String, Codable, Sendable, CaseIterable {
        case copy      // 复制到剪贴板
        case save      // 保存到文件
        case pin       // 贴到屏幕
    }

    /// 导出文件名风格
    public enum FilenameStyle: String, Codable, Sendable, CaseIterable {
        case timestamp      // 时间戳
        case appAndTime     // 应用名 + 时间
        case askEveryTime   // 每次询问
    }

    /// 标注工具栏尺寸档位（适配快捷键党与鼠标党不同点击手感）
    public enum ToolbarSize: String, Codable, Sendable, CaseIterable {
        case compact    // 紧凑（30pt 按钮 / 44pt 高）
        case regular    // 标准（36pt 按钮 / 50pt 高，默认）
        case large      // 大号（42pt 按钮 / 58pt 高）
    }

    /// 视觉记忆历史「按时间自动清理」档位（rawValue 即天数，`never = 0` 表示不按时间清理）
    ///
    /// 只清理**未星标**条目；星标条目永久免于自动清理。
    public enum HistoryAutoCleanDays: Int, Codable, Sendable, CaseIterable {
        case never = 0
        case sevenDays = 7
        case thirtyDays = 30
        case ninetyDays = 90

        /// 自动清理天数（0 = 不按时间清理）
        public var days: Int { rawValue }

        /// 设置页分段控件用短标题
        public var shortLabel: String {
            switch self {
            case .never: return "不清理"
            case .sevenDays: return "7 天"
            case .thirtyDays: return "30 天"
            case .ninetyDays: return "90 天"
            }
        }
    }

    /// 发送给 AI 前的脱敏守护策略
    public enum AISendRedactionGuard: String, Equatable, Sendable, CaseIterable, Codable {
        case off = "off"
        case warn = "warn"
        case autoRedact = "autoRedact"

        public var displayName: String {
            switch self {
            case .off: return "关闭"
            case .warn: return "发现时提醒"
            case .autoRedact: return "发前自动脱敏"
            }
        }
    }

    /// 截图完成后默认动作（默认 copy）
    public var afterCapture: AfterCaptureAction
    /// 默认保存目录（默认 ~/Pictures/Snapcut）
    public var saveDirectoryPath: String
    /// 文件名风格（默认 timestamp）
    public var filenameStyle: FilenameStyle
    /// 历史保留条数（默认 30，取值范围 historyLimitRange）
    public var historyLimit: Int
    /// 复制后显示系统通知（默认 true）
    public var showCopyNotification: Bool
    /// 截图音效（默认 false）
    public var playCaptureSound: Bool
    /// 区域截图热键（默认 "cmd+shift+a"，字符串编码纯数据）
    public var hotkeyRegion: String
    /// 全屏截图热键（默认 "cmd+shift+s"）
    public var hotkeyFullScreen: String
    /// 编辑器内操作热键（工具栏后半段：action key → 组合串）
    /// key 取 ToolbarPanel.Action 的语义名：undo / redo / toggleVisibility /
    /// done / save / cancel / ocr / pin / scroll。值格式同 hotkeyRegion（"cmd+z"），
    /// 额外允许裸键（"o"/"s"）与命名键（"return" / "esc"）——编辑器作用域，
    /// 不注册 Carbon。scroll 清空则滚动截图无键（仅工具栏按钮入口）。
    public var editorHotkeys: [String: String]
    /// 工具栏标注工具自定义排序（仅包含可绑 1-8 数字快捷键的 `EditorSession.Tool`，滚动截图固定于取字前）。
    public var toolbarOrder: [Int]
    /// 工具栏尺寸档位（默认 regular 标准档，更好点击）
    public var toolbarSize: ToolbarSize
    /// 视觉记忆库 Spotlight 面板全局热键（默认 "opt+cmd+v"，即 ⌥⌘V）
    public var hotkeyHistorySpotlight: String
    /// 区域屏幕录制（MP4）全局热键（默认 "opt+cmd+r"，即 ⌥⌘R）
    public var hotkeyRecordVideo: String
    /// 区域 GIF 录制全局热键（默认 "opt+cmd+g"，即 ⌥⌘G）
    public var hotkeyRecordGIF: String
    /// 截图导出后是否自动后台执行本地 OCR 文本索引（默认 true）
    public var autoIndexHistoryOCR: Bool
    /// 视觉记忆库浮窗内快捷操作键位（copyImage / reopenEdit / pin / copyOCR）
    public var spotlightHotkeys: [String: String]
    /// 视觉记忆历史按时间自动清理档位（默认 .never：不按时间清理）
    public var historyAutoCleanDays: HistoryAutoCleanDays
    /// 录屏与 GIF 录制偏好参数（记住上次选择）
    public var recordingOptions: RecordingOptions
    /// 外部剪贴板图片智能感知（默认 false）
    ///
    /// 开着时：任何 App 里复制一张「带文字/带二维码」的图片 → Snapcut 主动提示
    /// 「要不要贴图 / 取字」；纯表情包与照片静默跳过（0 打扰）。
    /// 纯数据开关，采样与解码都在适配器层（ClipboardImageWatcher）。
    public var smartClipboardImagePrompt: Bool
    /// 截图导出图片格式（默认 `.png`）
    public var imageExportFormat: ImageExportFormat
    /// 截图导出分辨率模式（默认 `.native` 原图 Retina）
    public var imageExportScale: ImageExportScale
    /// 截图导出有损压缩质量（JPEG / HEIC，默认 0.86，范围 0.50...1.00）
    public var imageExportQuality: Double
    /// 自动脱敏规则配置（内置类别开关 / 自定义关键词 / 自定义正则 / 白名单）
    public var redactionConfig: RedactionRuleConfig
    /// 是否启用系统文本剪贴板历史（可选副驾，默认 false）
    public var textClipboardEnabled: Bool
    /// 文本剪贴板历史保留条数（默认 100，取值范围 textClipboardLimitRange）
    public var textClipboardLimit: Int
    /// 文本剪贴板历史按时间自动清理档位（默认 .thirtyDays）
    public var textClipboardAutoCleanDays: HistoryAutoCleanDays
    /// 回车选中文本条目后是否直接粘贴到前台应用（默认 false，仅复制）
    public var textClipboardDirectPaste: Bool
    /// 用户自定义忽略监听的来源应用列表（App 名或 Bundle ID 子串）
    public var textClipboardIgnoredApps: [String]
    /// 文本剪贴板历史浮窗全局热键（默认 "ctrl+cmd+v"）
    public var hotkeyTextClipboard: String
    /// AI 工作流与宿主投递配置（图片瘦身档位、TUI 路径模板、分镜默认帧数等）
    public var aiWorkflowConfig: AIWorkflowSettings
    /// 发送给 AI 前的脱敏守护策略（默认 `.off`）
    public var aiSendRedactionGuard: AISendRedactionGuard

    /// 便捷导出参数快照
    public var imageExportOptions: ImageExportOptions {
        ImageExportOptions(format: imageExportFormat, scale: imageExportScale, quality: imageExportQuality)
    }

    /// 工具组出厂默认序（纯标注工具 1-8；滚动截图已独立置于后段「取字」前）
    public static let defaultToolbarOrder: [Int] = EditorToolKind.allCases
        .filter { $0 != .none }
        .map { $0.rawValue }

    /// 排序查找（兼容旧存档：自动剔除早期混在工具组里的 206 滚动截图并补全缺漏工具）
    public func toolbarOrderSafe() -> [Int] {
        let valid = Set(EditorToolKind.allCases.filter { $0 != .none }.map { $0.rawValue })
        var filtered = toolbarOrder.filter { valid.contains($0) }
        for raw in Self.defaultToolbarOrder where !filtered.contains(raw) {
            filtered.append(raw)
        }
        return filtered
    }

    public static let defaultEditorHotkeys: [String: String] = [
        "undo": "cmd+z",
        "redo": "cmd+shift+z",
        "toggleVisibility": "h",
        "done": "return",
        "save": "cmd+s",
        "cancel": "esc",
        "ocr": "o",
        "pin": "p",
        "scroll": "s",
        "record": "r",
        "recordGIF": "g",
        "sendToAI": "cmd+return",
    ]

    /// 编辑器热键查找（缺失/非法回落默认；解析失败也回落——永不误吞按键）
    public func editorHotkey(for action: String) -> String {
        editorHotkeys[action] ?? Self.defaultEditorHotkeys[action] ?? ""
    }

    public static let defaultSpotlightHotkeys: [String: String] = [
        "copyImage": "return",
        "reopenEdit": "cmd+e",
        "pin": "cmd+p",
        "copyOCR": "cmd+c",
        "toggleStar": "cmd+s",
        // 删除当前选中卡片（⌘⌫）：搜索框有文字且有选区时让位给文本编辑，不误删
        "delete": "cmd+delete",
    ]

    /// 视觉记忆面板内操作热键查找
    public func spotlightHotkey(for action: String) -> String {
        let stored = spotlightHotkeys[action] ?? ""
        return stored.isEmpty ? (Self.defaultSpotlightHotkeys[action] ?? "") : stored
    }

    /// 历史保留条数的合法范围
    public static let historyLimitRange: ClosedRange<Int> = 1...200
    /// 文本剪贴板历史保留条数的合法范围
    public static let textClipboardLimitRange: ClosedRange<Int> = 20...500

    public init(
        afterCapture: AfterCaptureAction = .copy,
        saveDirectoryPath: String = "~/Pictures/Snapcut",
        filenameStyle: FilenameStyle = .timestamp,
        historyLimit: Int = 30,
        showCopyNotification: Bool = true,
        playCaptureSound: Bool = false,
        hotkeyRegion: String = "cmd+shift+a",
        hotkeyFullScreen: String = "cmd+shift+s",
        editorHotkeys: [String: String] = AppSettings.defaultEditorHotkeys,
        toolbarOrder: [Int] = AppSettings.defaultToolbarOrder,
        toolbarSize: ToolbarSize = .regular,
        hotkeyHistorySpotlight: String = "opt+cmd+v",
        hotkeyRecordVideo: String = "opt+cmd+r",
        hotkeyRecordGIF: String = "opt+cmd+g",
        autoIndexHistoryOCR: Bool = true,
        spotlightHotkeys: [String: String] = AppSettings.defaultSpotlightHotkeys,
        recordingOptions: RecordingOptions = RecordingOptions(),
        smartClipboardImagePrompt: Bool = false,
        historyAutoCleanDays: HistoryAutoCleanDays = .never,
        imageExportFormat: ImageExportFormat = .png,
        imageExportScale: ImageExportScale = .native,
        imageExportQuality: Double = ImageExportPolicy.defaultQuality,
        redactionConfig: RedactionRuleConfig = .default,
        textClipboardEnabled: Bool = false,
        textClipboardLimit: Int = 100,
        textClipboardAutoCleanDays: HistoryAutoCleanDays = .thirtyDays,
        textClipboardDirectPaste: Bool = false,
        textClipboardIgnoredApps: [String] = [],
        hotkeyTextClipboard: String = "ctrl+cmd+v",
        aiWorkflowConfig: AIWorkflowSettings = .default,
        aiSendRedactionGuard: AISendRedactionGuard = .off
    ) {
        self.afterCapture = afterCapture
        self.saveDirectoryPath = saveDirectoryPath
        self.filenameStyle = filenameStyle
        self.historyLimit = historyLimit
        self.showCopyNotification = showCopyNotification
        self.playCaptureSound = playCaptureSound
        self.hotkeyRegion = hotkeyRegion
        self.hotkeyFullScreen = hotkeyFullScreen
        self.editorHotkeys = editorHotkeys
        self.toolbarOrder = toolbarOrder
        self.toolbarSize = toolbarSize
        self.hotkeyHistorySpotlight = hotkeyHistorySpotlight
        self.hotkeyRecordVideo = hotkeyRecordVideo
        self.hotkeyRecordGIF = hotkeyRecordGIF
        self.autoIndexHistoryOCR = autoIndexHistoryOCR
        self.spotlightHotkeys = spotlightHotkeys
        self.recordingOptions = recordingOptions
        self.smartClipboardImagePrompt = smartClipboardImagePrompt
        self.historyAutoCleanDays = historyAutoCleanDays
        self.imageExportFormat = imageExportFormat
        self.imageExportScale = imageExportScale
        self.imageExportQuality = ImageExportPolicy.clampedQuality(imageExportQuality)
        self.redactionConfig = redactionConfig
        self.textClipboardEnabled = textClipboardEnabled
        self.textClipboardLimit = textClipboardLimit
        self.textClipboardAutoCleanDays = textClipboardAutoCleanDays
        self.textClipboardDirectPaste = textClipboardDirectPaste
        self.textClipboardIgnoredApps = textClipboardIgnoredApps
        self.hotkeyTextClipboard = hotkeyTextClipboard
        self.aiWorkflowConfig = aiWorkflowConfig
        self.aiSendRedactionGuard = aiSendRedactionGuard
    }

    /// 出厂默认值
    public static let defaultSettings = AppSettings()

    private enum CodingKeys: String, CodingKey {
        case afterCapture
        case saveDirectoryPath
        case filenameStyle
        case historyLimit
        case showCopyNotification
        case playCaptureSound
        case hotkeyRegion
        case hotkeyFullScreen
        case editorHotkeys
        case toolbarOrder
        case toolbarSize
        case hotkeyHistorySpotlight
        case hotkeyRecordVideo
        case hotkeyRecordGIF
        case autoIndexHistoryOCR
        case spotlightHotkeys
        case recordingOptions
        case smartClipboardImagePrompt
        case historyAutoCleanDays
        case imageExportFormat
        case imageExportScale
        case imageExportQuality
        case redactionConfig
        case textClipboardEnabled
        case textClipboardLimit
        case textClipboardAutoCleanDays
        case textClipboardDirectPaste
        case textClipboardIgnoredApps
        case hotkeyTextClipboard
        case aiWorkflowConfig
        case aiSendRedactionGuard
    }

    /// 兼容旧存档：editorHotkeys 是 2026-11-15 加的字段，旧 JSON 没有 →
    /// 合成 Codable 在缺 key 时抛错整体回落默认，会把用户改过的其他设置
    /// 一起洗掉。自定义 decode：缺字段 = 默认编辑器热键，其余照旧。
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        afterCapture = try container.decodeIfPresent(AfterCaptureAction.self, forKey: .afterCapture) ?? .copy
        saveDirectoryPath = (try? container.decodeIfPresent(String.self, forKey: .saveDirectoryPath)) ?? "~/Pictures/Snapcut"
        filenameStyle = (try? container.decodeIfPresent(FilenameStyle.self, forKey: .filenameStyle)) ?? .timestamp
        historyLimit = (try? container.decodeIfPresent(Int.self, forKey: .historyLimit)) ?? 30
        showCopyNotification = (try? container.decodeIfPresent(Bool.self, forKey: .showCopyNotification)) ?? true
        playCaptureSound = (try? container.decodeIfPresent(Bool.self, forKey: .playCaptureSound)) ?? false
        hotkeyRegion = (try? container.decodeIfPresent(String.self, forKey: .hotkeyRegion)) ?? "cmd+shift+a"
        hotkeyFullScreen = (try? container.decodeIfPresent(String.self, forKey: .hotkeyFullScreen)) ?? "cmd+shift+s"
        var mergedEditor = (try? container.decodeIfPresent([String: String].self, forKey: .editorHotkeys)) ?? Self.defaultEditorHotkeys
        for (k, v) in Self.defaultEditorHotkeys where mergedEditor[k] == nil {
            mergedEditor[k] = v
        }
        editorHotkeys = mergedEditor
        toolbarOrder = (try? container.decodeIfPresent([Int].self, forKey: .toolbarOrder)) ?? Self.defaultToolbarOrder
        toolbarSize = (try? container.decodeIfPresent(ToolbarSize.self, forKey: .toolbarSize)) ?? .regular
        hotkeyHistorySpotlight = (try? container.decodeIfPresent(String.self, forKey: .hotkeyHistorySpotlight)) ?? "opt+cmd+v"
        hotkeyRecordVideo = (try? container.decodeIfPresent(String.self, forKey: .hotkeyRecordVideo)) ?? "opt+cmd+r"
        hotkeyRecordGIF = (try? container.decodeIfPresent(String.self, forKey: .hotkeyRecordGIF)) ?? "opt+cmd+g"
        autoIndexHistoryOCR = (try? container.decodeIfPresent(Bool.self, forKey: .autoIndexHistoryOCR)) ?? true
        var mergedSpotlight = (try? container.decodeIfPresent([String: String].self, forKey: .spotlightHotkeys)) ?? Self.defaultSpotlightHotkeys
        for (k, v) in Self.defaultSpotlightHotkeys where mergedSpotlight[k] == nil {
            mergedSpotlight[k] = v
        }
        spotlightHotkeys = mergedSpotlight
        recordingOptions = (try? container.decodeIfPresent(RecordingOptions.self, forKey: .recordingOptions)) ?? RecordingOptions()
        // 剪贴板图片智能感知默认关闭（缺失 key 时回落 false）
        smartClipboardImagePrompt = (try? container.decodeIfPresent(Bool.self, forKey: .smartClipboardImagePrompt)) ?? false
        // 2026-11-28 新增：历史按时间自动清理。老存档没有这个 key → 回落 .never（绝不偷删老用户的历史）
        historyAutoCleanDays = (try? container.decodeIfPresent(HistoryAutoCleanDays.self, forKey: .historyAutoCleanDays)) ?? .never
        // 2026-12-11 新增：导出图片格式/分辨率/质量 与 自动脱敏规则配置
        imageExportFormat = (try? container.decodeIfPresent(ImageExportFormat.self, forKey: .imageExportFormat)) ?? .png
        imageExportScale = (try? container.decodeIfPresent(ImageExportScale.self, forKey: .imageExportScale)) ?? .native
        let rawQuality = (try? container.decodeIfPresent(Double.self, forKey: .imageExportQuality)) ?? ImageExportPolicy.defaultQuality
        imageExportQuality = ImageExportPolicy.clampedQuality(rawQuality)
        redactionConfig = (try? container.decodeIfPresent(RedactionRuleConfig.self, forKey: .redactionConfig)) ?? .default
        textClipboardEnabled = (try? container.decodeIfPresent(Bool.self, forKey: .textClipboardEnabled)) ?? false
        textClipboardLimit = (try? container.decodeIfPresent(Int.self, forKey: .textClipboardLimit)) ?? 100
        textClipboardAutoCleanDays = (try? container.decodeIfPresent(HistoryAutoCleanDays.self, forKey: .textClipboardAutoCleanDays)) ?? .thirtyDays
        textClipboardDirectPaste = (try? container.decodeIfPresent(Bool.self, forKey: .textClipboardDirectPaste)) ?? false
        textClipboardIgnoredApps = (try? container.decodeIfPresent([String].self, forKey: .textClipboardIgnoredApps)) ?? []
        hotkeyTextClipboard = (try? container.decodeIfPresent(String.self, forKey: .hotkeyTextClipboard)) ?? "ctrl+cmd+v"
        aiWorkflowConfig = ((try? container.decodeIfPresent(AIWorkflowSettings.self, forKey: .aiWorkflowConfig)) ?? .default).sanitized()
        aiSendRedactionGuard = (try? container.decodeIfPresent(AISendRedactionGuard.self, forKey: .aiSendRedactionGuard)) ?? .off
    }

    /// 显式 encode：与上面的 CodingKeys 一一对应（新增字段必须同步两处，避免静默丢配置）
    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(afterCapture, forKey: .afterCapture)
        try container.encode(saveDirectoryPath, forKey: .saveDirectoryPath)
        try container.encode(filenameStyle, forKey: .filenameStyle)
        try container.encode(historyLimit, forKey: .historyLimit)
        try container.encode(showCopyNotification, forKey: .showCopyNotification)
        try container.encode(playCaptureSound, forKey: .playCaptureSound)
        try container.encode(hotkeyRegion, forKey: .hotkeyRegion)
        try container.encode(hotkeyFullScreen, forKey: .hotkeyFullScreen)
        try container.encode(editorHotkeys, forKey: .editorHotkeys)
        try container.encode(toolbarOrder, forKey: .toolbarOrder)
        try container.encode(toolbarSize, forKey: .toolbarSize)
        try container.encode(hotkeyHistorySpotlight, forKey: .hotkeyHistorySpotlight)
        try container.encode(hotkeyRecordVideo, forKey: .hotkeyRecordVideo)
        try container.encode(hotkeyRecordGIF, forKey: .hotkeyRecordGIF)
        try container.encode(autoIndexHistoryOCR, forKey: .autoIndexHistoryOCR)
        try container.encode(spotlightHotkeys, forKey: .spotlightHotkeys)
        try container.encode(recordingOptions, forKey: .recordingOptions)
        try container.encode(smartClipboardImagePrompt, forKey: .smartClipboardImagePrompt)
        try container.encode(historyAutoCleanDays, forKey: .historyAutoCleanDays)
        try container.encode(imageExportFormat, forKey: .imageExportFormat)
        try container.encode(imageExportScale, forKey: .imageExportScale)
        try container.encode(imageExportQuality, forKey: .imageExportQuality)
        try container.encode(redactionConfig, forKey: .redactionConfig)
        try container.encode(textClipboardEnabled, forKey: .textClipboardEnabled)
        try container.encode(textClipboardLimit, forKey: .textClipboardLimit)
        try container.encode(textClipboardAutoCleanDays, forKey: .textClipboardAutoCleanDays)
        try container.encode(textClipboardDirectPaste, forKey: .textClipboardDirectPaste)
        try container.encode(textClipboardIgnoredApps, forKey: .textClipboardIgnoredApps)
        try container.encode(hotkeyTextClipboard, forKey: .hotkeyTextClipboard)
        try container.encode(aiWorkflowConfig, forKey: .aiWorkflowConfig)
        try container.encode(aiSendRedactionGuard, forKey: .aiSendRedactionGuard)
    }
}
