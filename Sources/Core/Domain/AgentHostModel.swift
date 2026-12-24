import CoreGraphics
import Foundation

/// AI Agent 宿主投递模式
public enum AgentDeliveryMode: String, Codable, Sendable, CaseIterable {
    case guiImage
    case tuiFilePath

    /// 紧凑短标签
    public var shortLabel: String {
        switch self {
        case .guiImage: return "图片"
        case .tuiFilePath: return "路径"
        }
    }

    /// 完整展示名称
    public var displayName: String {
        switch self {
        case .guiImage: return "GUI 贴图"
        case .tuiFilePath: return "TUI 路径"
        }
    }
}

/// 单个 AI Agent 宿主的识别与投递规则
public struct AgentHostRule: Equatable, Codable, Sendable, Identifiable {
    public var id: String { bundleIdentifier }
    public var bundleIdentifier: String
    public var displayName: String
    public var mode: AgentDeliveryMode
    public var isEnabled: Bool
    public var isBuiltIn: Bool

    public init(
        bundleIdentifier: String,
        displayName: String,
        mode: AgentDeliveryMode,
        isEnabled: Bool = true,
        isBuiltIn: Bool = false
    ) {
        self.bundleIdentifier = bundleIdentifier
        self.displayName = displayName
        self.mode = mode
        self.isEnabled = isEnabled
        self.isBuiltIn = isBuiltIn
    }

    private enum CodingKeys: String, CodingKey {
        case bundleIdentifier
        case displayName
        case mode
        case isEnabled
        case isBuiltIn
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        bundleIdentifier = try container.decode(String.self, forKey: .bundleIdentifier)
        displayName = try container.decode(String.self, forKey: .displayName)
        mode = try container.decode(AgentDeliveryMode.self, forKey: .mode)
        isEnabled = (try? container.decodeIfPresent(Bool.self, forKey: .isEnabled)) ?? true
        isBuiltIn = (try? container.decodeIfPresent(Bool.self, forKey: .isBuiltIn)) ?? false
    }
}

/// 当前在线且可用的 AI Agent 宿主快照
public struct ActiveAgentHost: Equatable, Sendable {
    public let bundleIdentifier: String
    public let displayName: String
    public let mode: AgentDeliveryMode
    public let lastActivatedAt: Date

    public init(bundleIdentifier: String, displayName: String, mode: AgentDeliveryMode, lastActivatedAt: Date) {
        self.bundleIdentifier = bundleIdentifier
        self.displayName = displayName
        self.mode = mode
        self.lastActivatedAt = lastActivatedAt
    }
}

/// AI 工作流偏好设置（纯领域数据，缺省 JSON 安全向后兼容解码）
public struct AIWorkflowSettings: Equatable, Codable, Sendable {
    public static let validStoryboardFrameCounts: [Int] = [4, 6, 8]
    public static let `default` = AIWorkflowSettings()

    public var defaultTier: AIImageQualityTier
    public var showToolbarButton: Bool
    public var autoPasteAfterActivate: Bool
    public var preserveClipboardAfterAutoPaste: Bool
    public var tuiPathTemplate: TUIPathTemplate
    public var hostOverrides: [AgentHostRule]
    public var storyboardDefaultFrameCount: Int
    public var storyboardShowClickMarker: Bool
    public var storyboardIncludeTimelineInTUI: Bool
    /// 保留旧存档兼容字段（不再在推送链路向输入框粘贴标注文本；标注清单由本地 MCP 按需读取）
    public var includeAnnotationManifestInPush: Bool
    public var mcpEnabled: Bool
    public var translationTargetLanguage: String
    /// 常规 ⌘C 复制与通知/贴图/视觉记忆拖图在投递给已启用 Agent 宿主时是否自动按 AI 档位瘦身（其他 App 保持无损原图）
    public var optimizeClipboardAndDrag: Bool

    public init(
        defaultTier: AIImageQualityTier = .standard,
        showToolbarButton: Bool = true,
        autoPasteAfterActivate: Bool = true,
        preserveClipboardAfterAutoPaste: Bool = true,
        tuiPathTemplate: TUIPathTemplate = .barePath,
        hostOverrides: [AgentHostRule] = [],
        storyboardDefaultFrameCount: Int = 6,
        storyboardShowClickMarker: Bool = true,
        storyboardIncludeTimelineInTUI: Bool = false,
        includeAnnotationManifestInPush: Bool = false,
        mcpEnabled: Bool = false,
        translationTargetLanguage: String = "zh-Hans",
        optimizeClipboardAndDrag: Bool = true
    ) {
        self.defaultTier = defaultTier
        self.showToolbarButton = showToolbarButton
        self.autoPasteAfterActivate = autoPasteAfterActivate
        self.preserveClipboardAfterAutoPaste = preserveClipboardAfterAutoPaste
        self.tuiPathTemplate = tuiPathTemplate
        self.hostOverrides = hostOverrides
        self.storyboardDefaultFrameCount = storyboardDefaultFrameCount
        self.storyboardShowClickMarker = storyboardShowClickMarker
        self.storyboardIncludeTimelineInTUI = storyboardIncludeTimelineInTUI
        self.includeAnnotationManifestInPush = includeAnnotationManifestInPush
        self.mcpEnabled = mcpEnabled
        self.translationTargetLanguage = translationTargetLanguage
        self.optimizeClipboardAndDrag = optimizeClipboardAndDrag
    }

    private enum CodingKeys: String, CodingKey {
        case defaultTier
        case showToolbarButton
        case autoPasteAfterActivate
        case preserveClipboardAfterAutoPaste
        case tuiPathTemplate
        case hostOverrides
        case storyboardDefaultFrameCount
        case storyboardShowClickMarker
        case storyboardIncludeTimelineInTUI
        case includeAnnotationManifestInPush
        case mcpEnabled
        case translationTargetLanguage
        case optimizeClipboardAndDrag
    }

    /// 兼容旧存档与缺省 JSON `{}`：全部字段使用 decodeIfPresent 回落默认值，并对 storyboardDefaultFrameCount 做合法集合收敛
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        defaultTier = (try? container.decodeIfPresent(AIImageQualityTier.self, forKey: .defaultTier)) ?? .standard
        showToolbarButton = (try? container.decodeIfPresent(Bool.self, forKey: .showToolbarButton)) ?? true
        autoPasteAfterActivate = (try? container.decodeIfPresent(Bool.self, forKey: .autoPasteAfterActivate)) ?? true
        preserveClipboardAfterAutoPaste = (try? container.decodeIfPresent(Bool.self, forKey: .preserveClipboardAfterAutoPaste)) ?? true
        tuiPathTemplate = (try? container.decodeIfPresent(TUIPathTemplate.self, forKey: .tuiPathTemplate)) ?? .barePath
        hostOverrides = (try? container.decodeIfPresent([AgentHostRule].self, forKey: .hostOverrides)) ?? []
        let rawFrameCount = (try? container.decodeIfPresent(Int.self, forKey: .storyboardDefaultFrameCount)) ?? 6
        storyboardDefaultFrameCount = Self.validStoryboardFrameCounts.contains(rawFrameCount) ? rawFrameCount : 6
        storyboardShowClickMarker = (try? container.decodeIfPresent(Bool.self, forKey: .storyboardShowClickMarker)) ?? true
        storyboardIncludeTimelineInTUI = (try? container.decodeIfPresent(Bool.self, forKey: .storyboardIncludeTimelineInTUI)) ?? false
        includeAnnotationManifestInPush = (try? container.decodeIfPresent(Bool.self, forKey: .includeAnnotationManifestInPush)) ?? false
        mcpEnabled = (try? container.decodeIfPresent(Bool.self, forKey: .mcpEnabled)) ?? false
        translationTargetLanguage = (try? container.decodeIfPresent(String.self, forKey: .translationTargetLanguage)) ?? "zh-Hans"
        optimizeClipboardAndDrag = (try? container.decodeIfPresent(Bool.self, forKey: .optimizeClipboardAndDrag)) ?? true
    }

    /// 规范化配置：收敛故事板帧数到合法集合，并对 hostOverrides 按小写 bundleIdentifier 去重（后者覆写前者）
    public func sanitized() -> AIWorkflowSettings {
        var copy = self
        if !Self.validStoryboardFrameCounts.contains(copy.storyboardDefaultFrameCount) {
            copy.storyboardDefaultFrameCount = 6
        }

        var cleanedOverrides: [AgentHostRule] = []
        var indexByKey: [String: Int] = [:]
        for override in copy.hostOverrides {
            let trimmedID = override.bundleIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedID.isEmpty else { continue }
            let key = trimmedID.lowercased()
            let trimmedName = override.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
            let normalized = AgentHostRule(
                bundleIdentifier: trimmedID,
                displayName: trimmedName.isEmpty ? trimmedID : trimmedName,
                mode: override.mode,
                isEnabled: override.isEnabled,
                isBuiltIn: override.isBuiltIn
            )
            if let existingIndex = indexByKey[key] {
                cleanedOverrides[existingIndex] = normalized
            } else {
                indexByKey[key] = cleanedOverrides.count
                cleanedOverrides.append(normalized)
            }
        }
        copy.hostOverrides = cleanedOverrides

        let trimmedLang = copy.translationTargetLanguage.trimmingCharacters(in: .whitespacesAndNewlines)
        copy.translationTargetLanguage = trimmedLang.isEmpty ? "zh-Hans" : trimmedLang
        return copy
    }
}

/// AI Agent 宿主注册表与优先级解析纯算法
public enum AgentHostRegistry {
    /// 16 条内置规则（GUI 7 条 + TUI 9 条，使用真实 macOS Bundle ID）
    public static let builtInRules: [AgentHostRule] = [
        // GUI (.guiImage)
        AgentHostRule(bundleIdentifier: "com.google.antigravity", displayName: "Antigravity", mode: .guiImage, isEnabled: true, isBuiltIn: true),
        AgentHostRule(bundleIdentifier: "com.todesktop.230313mzl4w4u92", displayName: "Cursor", mode: .guiImage, isEnabled: true, isBuiltIn: true),
        AgentHostRule(bundleIdentifier: "com.microsoft.VSCode", displayName: "VS Code", mode: .guiImage, isEnabled: true, isBuiltIn: true),
        AgentHostRule(bundleIdentifier: "com.exafunction.windsurf", displayName: "Windsurf", mode: .guiImage, isEnabled: true, isBuiltIn: true),
        AgentHostRule(bundleIdentifier: "com.anthropic.claudefordesktop", displayName: "Claude", mode: .guiImage, isEnabled: true, isBuiltIn: true),
        AgentHostRule(bundleIdentifier: "com.openai.codex", displayName: "Codex", mode: .guiImage, isEnabled: true, isBuiltIn: true),
        AgentHostRule(bundleIdentifier: "com.openai.chat", displayName: "ChatGPT", mode: .guiImage, isEnabled: true, isBuiltIn: true),
        // TUI (.tuiFilePath)
        AgentHostRule(bundleIdentifier: "dev.herdr.app", displayName: "Herdr", mode: .tuiFilePath, isEnabled: true, isBuiltIn: true),
        AgentHostRule(bundleIdentifier: "com.mitchellh.ghostty", displayName: "Ghostty", mode: .tuiFilePath, isEnabled: true, isBuiltIn: true),
        AgentHostRule(bundleIdentifier: "com.googlecode.iterm2", displayName: "iTerm2", mode: .tuiFilePath, isEnabled: true, isBuiltIn: true),
        AgentHostRule(bundleIdentifier: "dev.warp.Warp-Stable", displayName: "Warp", mode: .tuiFilePath, isEnabled: true, isBuiltIn: true),
        AgentHostRule(bundleIdentifier: "com.apple.Terminal", displayName: "Terminal", mode: .tuiFilePath, isEnabled: true, isBuiltIn: true),
        AgentHostRule(bundleIdentifier: "com.github.wez.wezterm", displayName: "WezTerm", mode: .tuiFilePath, isEnabled: true, isBuiltIn: true),
        AgentHostRule(bundleIdentifier: "org.alacritty", displayName: "Alacritty", mode: .tuiFilePath, isEnabled: true, isBuiltIn: true),
        AgentHostRule(bundleIdentifier: "net.kovidgoyal.kitty", displayName: "Kitty", mode: .tuiFilePath, isEnabled: true, isBuiltIn: true),
        AgentHostRule(bundleIdentifier: "com.zacharyzhang.elyterminal", displayName: "ELYTerminal", mode: .tuiFilePath, isEnabled: true, isBuiltIn: true),
    ]

    /// 合并内置规则与用户覆写（大小写不敏感匹配；命中内置项保持 isBuiltIn = true；未命中自定义项去重后追加）
    public static func mergedRules(userOverrides: [AgentHostRule]) -> [AgentHostRule] {
        var result = builtInRules
        var builtInIndexByKey: [String: Int] = [:]
        for (index, rule) in result.enumerated() {
            builtInIndexByKey[rule.bundleIdentifier.lowercased()] = index
        }

        var customRules: [AgentHostRule] = []
        var customIndexByKey: [String: Int] = [:]

        for override in userOverrides {
            let trimmedID = override.bundleIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedID.isEmpty else { continue }
            let key = trimmedID.lowercased()
            let trimmedName = override.displayName.trimmingCharacters(in: .whitespacesAndNewlines)

            if let builtInIndex = builtInIndexByKey[key] {
                var updated = result[builtInIndex]
                if !trimmedName.isEmpty {
                    updated.displayName = trimmedName
                }
                updated.mode = override.mode
                updated.isEnabled = override.isEnabled
                updated.isBuiltIn = true
                result[builtInIndex] = updated
            } else {
                let custom = AgentHostRule(
                    bundleIdentifier: trimmedID,
                    displayName: trimmedName.isEmpty ? trimmedID : trimmedName,
                    mode: override.mode,
                    isEnabled: override.isEnabled,
                    isBuiltIn: false
                )
                if let existingIndex = customIndexByKey[key] {
                    customRules[existingIndex] = custom
                } else {
                    customIndexByKey[key] = customRules.count
                    customRules.append(custom)
                }
            }
        }

        return result + customRules
    }

    /// 大小写不敏感查找规则
    public static func rule(for bundleIdentifier: String, rules: [AgentHostRule]) -> AgentHostRule? {
        let key = bundleIdentifier.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !key.isEmpty else { return nil }
        return rules.first {
            $0.bundleIdentifier.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == key
        }
    }

    /// 判断给定 Bundle ID 是否属于当前已启用的 AI Agent 宿主白名单（大小写不敏感）
    public static func isEnabledAgentHost(
        bundleIdentifier: String?,
        rules: [AgentHostRule]
    ) -> Bool {
        guard let bundleIdentifier else { return false }
        guard let matched = rule(for: bundleIdentifier, rules: rules) else { return false }
        return matched.isEnabled
    }

    /// 按激活栈时间降序排布当前正在运行且已启用的宿主，并补充尚未进入激活栈的在线启用宿主（.distantPast）
    public static func activeHosts(
        activationStack: [ActiveAgentHost],
        runningBundleIDs: Set<String>,
        rules: [AgentHostRule]
    ) -> [ActiveAgentHost] {
        let runningKeys = Set(
            runningBundleIDs
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
                .filter { !$0.isEmpty }
        )

        var enabledRules: [AgentHostRule] = []
        var enabledRuleByKey: [String: AgentHostRule] = [:]
        for rule in rules where rule.isEnabled {
            let key = rule.bundleIdentifier.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !key.isEmpty else { continue }
            if enabledRuleByKey[key] == nil {
                enabledRuleByKey[key] = rule
                enabledRules.append(rule)
            }
        }

        // 对激活栈按 bundleID 去重（保留最新 lastActivatedAt），仅保留正在运行且启用的宿主
        var latestActivationByKey: [String: Date] = [:]
        for host in activationStack {
            let key = host.bundleIdentifier.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard runningKeys.contains(key), enabledRuleByKey[key] != nil else { continue }
            if let existing = latestActivationByKey[key] {
                if host.lastActivatedAt > existing {
                    latestActivationByKey[key] = host.lastActivatedAt
                }
            } else {
                latestActivationByKey[key] = host.lastActivatedAt
            }
        }

        let sortedStackHosts: [ActiveAgentHost] = latestActivationByKey
            .sorted { lhs, rhs in
                if lhs.value != rhs.value {
                    return lhs.value > rhs.value
                }
                return lhs.key < rhs.key
            }
            .compactMap { key, activatedAt in
                guard let rule = enabledRuleByKey[key] else { return nil }
                return ActiveAgentHost(
                    bundleIdentifier: rule.bundleIdentifier,
                    displayName: rule.displayName,
                    mode: rule.mode,
                    lastActivatedAt: activatedAt
                )
            }

        var remainingHosts: [ActiveAgentHost] = []
        for rule in enabledRules {
            let key = rule.bundleIdentifier.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard runningKeys.contains(key), latestActivationByKey[key] == nil else { continue }
            remainingHosts.append(
                ActiveAgentHost(
                    bundleIdentifier: rule.bundleIdentifier,
                    displayName: rule.displayName,
                    mode: rule.mode,
                    lastActivatedAt: .distantPast
                )
            )
        }

        return sortedStackHosts + remainingHosts
    }

    /// 解析当前首选宿主：若 pinnedBundleID 非空、正在运行且在 rules 中启用则优先返回；否则返回 activeHosts(...).first
    public static func resolvePreferredHost(
        activationStack: [ActiveAgentHost],
        runningBundleIDs: Set<String>,
        pinnedBundleID: String?,
        rules: [AgentHostRule]
    ) -> ActiveAgentHost? {
        let hosts = activeHosts(
            activationStack: activationStack,
            runningBundleIDs: runningBundleIDs,
            rules: rules
        )
        if let pinned = pinnedBundleID?.trimmingCharacters(in: .whitespacesAndNewlines),
           !pinned.isEmpty {
            let pinnedKey = pinned.lowercased()
            if let matched = hosts.first(where: { $0.bundleIdentifier.lowercased() == pinnedKey }) {
                return matched
            }
        }
        return hosts.first
    }
}

/// GUI Agent 窗口内可聚焦输入框候选（供纯 Core 评分筛选，脱离 AppKit/AX 依赖）
public struct AgentChatInputCandidate: Equatable, Sendable {
    public let role: String
    public let subrole: String
    public let label: String
    public let frame: CGRect
    public let isEnabled: Bool
    public let isFocusSettable: Bool
    public let supportsPress: Bool

    public init(
        role: String,
        subrole: String = "",
        label: String = "",
        frame: CGRect,
        isEnabled: Bool = true,
        isFocusSettable: Bool = true,
        supportsPress: Bool = false
    ) {
        self.role = role
        self.subrole = subrole
        self.label = label
        self.frame = frame
        self.isEnabled = isEnabled
        self.isFocusSettable = isFocusSettable
        self.supportsPress = supportsPress
    }
}

/// GUI Agent 聊天输入框候选评分器：
/// 从窗口 AX 扫描到的输入框中精准挑出底部对话输入区，并排除搜索框、筛选框、大块代码编辑区与终端区。
public enum AgentChatInputSelector {
    private static let supportedRoles: Set<String> = [
        "AXTextArea",
        "AXTextField",
        "AXComboBox",
    ]

    private static let chatKeywords: [String] = [
        "message",
        "chat",
        "ask",
        "prompt",
        "reply",
        "composer",
        "follow-up",
        "follow up",
        "send a",
        "type a",
        "write a",
        "输入",
        "消息",
        "对话",
        "提问",
        "回复",
        "发送",
    ]

    private static let excludedKeywords: [String] = [
        "search",
        "find",
        "filter",
        "replace",
        "command palette",
        "quick open",
        "go to",
        "address",
        "rename",
        "搜索",
        "查找",
        "筛选",
        "替换",
        "地址",
    ]

    private static let codeEditorKeywords: [String] = [
        "editor content",
        "code editor",
        "terminal",
        "xterm",
        "debug console",
    ]

    /// 计算单个候选分值；不符合对话输入框特征时返回 `nil`
    public static func score(_ candidate: AgentChatInputCandidate, windowFrame: CGRect?) -> Int? {
        guard candidate.isEnabled,
              candidate.isFocusSettable || candidate.supportsPress else {
            return nil
        }
        guard supportedRoles.contains(candidate.role) else { return nil }
        guard candidate.subrole != "AXSearchField" else { return nil }
        guard candidate.frame.width >= 80, candidate.frame.height >= 18 else { return nil }

        let lowered = candidate.label.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let hasChatKeyword = !lowered.isEmpty && chatKeywords.contains(where: { lowered.contains($0) })
        let hasExcludedKeyword = !lowered.isEmpty && excludedKeywords.contains(where: { lowered.contains($0) })
        let hasCodeEditorKeyword = !lowered.isEmpty && codeEditorKeywords.contains(where: { lowered.contains($0) })

        if !hasChatKeyword && (hasExcludedKeyword || hasCodeEditorKeyword) {
            return nil
        }

        if let win = windowFrame, win.width > 0, win.height > 0 {
            guard candidate.frame.intersects(win) else { return nil }
            // 超过窗口高度 55% 且没有对话语义标签的多行框通常是代码编辑器/文档画布，而非聊天输入栏
            if !hasChatKeyword && candidate.frame.height > win.height * 0.55 {
                return nil
            }
        }

        var total = 0
        if hasChatKeyword {
            total += 1000
        }
        if candidate.role == "AXTextArea" {
            total += 200
        } else if candidate.role == "AXTextField" {
            total += 40
        }
        if candidate.isFocusSettable {
            total += 100
        }
        if candidate.frame.width >= 200 {
            total += 40
        }
        if candidate.frame.height >= 24 && candidate.frame.height <= 280 {
            total += 60
        }
        if let win = windowFrame, win.height > 0 {
            // CG 全局坐标 Y 向下，ratio 越接近 1 表示越靠近窗口底部（聊天输入框常驻区）
            let ratio = min(1.0, max(0.0, (candidate.frame.midY - win.minY) / win.height))
            if ratio >= 0.45 {
                total += 150
            }
            total += Int((ratio * 100.0).rounded())
        }
        return total > 0 ? total : nil
    }

    /// 选出得分最高的聊天输入框下标；无合格候选时返回 `nil`
    public static func selectBestIndex(
        in candidates: [AgentChatInputCandidate],
        windowFrame: CGRect?
    ) -> Int? {
        var bestIndex: Int?
        var bestScore = Int.min
        var bestMidY = -CGFloat.greatestFiniteMagnitude
        var bestWidth: CGFloat = 0

        for (index, candidate) in candidates.enumerated() {
            guard let candidateScore = score(candidate, windowFrame: windowFrame) else { continue }
            let isBetter: Bool
            if candidateScore != bestScore {
                isBetter = candidateScore > bestScore
            } else if abs(candidate.frame.midY - bestMidY) > 1 {
                isBetter = candidate.frame.midY > bestMidY
            } else {
                isBetter = candidate.frame.width > bestWidth
            }
            if isBetter {
                bestIndex = index
                bestScore = candidateScore
                bestMidY = candidate.frame.midY
                bestWidth = candidate.frame.width
            }
        }
        return bestIndex
    }
}
