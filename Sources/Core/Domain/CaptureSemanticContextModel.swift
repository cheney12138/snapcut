import CoreGraphics
import Foundation

/// 选区确认瞬间捕获的单条高信号 UI 控件语义线索（Pure Core，零 AppKit / AX 依赖）
public struct CapturedUIControl: Equatable, Codable, Sendable {
    public var role: String
    public var rawRole: String?
    public var label: String?
    public var identifier: String?
    /// 相对选区归一化中心 X（0.0...1.0，左到右）
    public var normalizedCenterX: Double
    /// 相对选区归一化中心 Y（0.0...1.0，顶到底）
    public var normalizedCenterY: Double
    /// 是否为密码/敏感输入控件（严禁读取或存储其值）
    public var isSensitive: Bool

    public init(
        role: String,
        rawRole: String? = nil,
        label: String? = nil,
        identifier: String? = nil,
        normalizedCenterX: Double,
        normalizedCenterY: Double,
        isSensitive: Bool = false
    ) {
        self.role = role
        self.rawRole = rawRole
        self.label = label
        self.identifier = identifier
        self.normalizedCenterX = Self.clampNormalized(normalizedCenterX)
        self.normalizedCenterY = Self.clampNormalized(normalizedCenterY)
        self.isSensitive = isSensitive
    }

    private enum CodingKeys: String, CodingKey {
        case role
        case rawRole
        case label
        case identifier
        case normalizedCenterX
        case normalizedCenterY
        case isSensitive
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.role = (try? container.decodeIfPresent(String.self, forKey: .role)) ?? "Control"
        self.rawRole = try? container.decodeIfPresent(String.self, forKey: .rawRole)
        self.label = try? container.decodeIfPresent(String.self, forKey: .label)
        self.identifier = try? container.decodeIfPresent(String.self, forKey: .identifier)
        let rawX = (try? container.decodeIfPresent(Double.self, forKey: .normalizedCenterX)) ?? 0.5
        let rawY = (try? container.decodeIfPresent(Double.self, forKey: .normalizedCenterY)) ?? 0.5
        self.normalizedCenterX = Self.clampNormalized(rawX)
        self.normalizedCenterY = Self.clampNormalized(rawY)
        self.isSensitive = (try? container.decodeIfPresent(Bool.self, forKey: .isSensitive)) ?? false
    }

    private static func clampNormalized(_ value: Double) -> Double {
        guard value.isFinite else { return 0.5 }
        return min(1.0, max(0.0, value))
    }
}

/// 截图 Desktop Grab 语义上下文 Sidecar 文件模型（`<id>.context.json`）
public struct CaptureSemanticContextFile: Equatable, Codable, Sendable {
    public static let currentSchemaVersion = 1

    public var schemaVersion: Int
    public var capturedAt: Date
    public var sourceApp: String?
    public var sourceBundleID: String?
    public var windowTitle: String?
    public var pageURL: String?
    public var controls: [CapturedUIControl]

    public var hasUsefulSignals: Bool {
        if let pageURL, !pageURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return true
        }
        return !controls.isEmpty
    }

    public init(
        schemaVersion: Int = Self.currentSchemaVersion,
        capturedAt: Date = Date(),
        sourceApp: String? = nil,
        sourceBundleID: String? = nil,
        windowTitle: String? = nil,
        pageURL: String? = nil,
        controls: [CapturedUIControl] = []
    ) {
        self.schemaVersion = schemaVersion
        self.capturedAt = capturedAt
        self.sourceApp = sourceApp
        self.sourceBundleID = sourceBundleID
        self.windowTitle = windowTitle
        self.pageURL = pageURL
        self.controls = controls
    }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion
        case capturedAt
        case sourceApp
        case sourceBundleID
        case windowTitle
        case pageURL
        case controls
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.schemaVersion = (try? container.decodeIfPresent(Int.self, forKey: .schemaVersion)) ?? Self.currentSchemaVersion
        self.capturedAt = (try? container.decodeIfPresent(Date.self, forKey: .capturedAt)) ?? .distantPast
        self.sourceApp = try? container.decodeIfPresent(String.self, forKey: .sourceApp)
        self.sourceBundleID = try? container.decodeIfPresent(String.self, forKey: .sourceBundleID)
        self.windowTitle = try? container.decodeIfPresent(String.self, forKey: .windowTitle)
        self.pageURL = try? container.decodeIfPresent(String.self, forKey: .pageURL)
        self.controls = (try? container.decodeIfPresent([CapturedUIControl].self, forKey: .controls)) ?? []
    }
}

/// Desktop Grab 语义上下文清洗、脱敏、排序与 MCP 渲染纯算法
public enum CaptureSemanticContextFormatter {
    public static let maxControls = 12
    private static let maxURLLength = 240
    private static let maxLabelLength = 60
    private static let maxIdentifierLength = 80

    private static let sensitiveParamKeywords: [String] = [
        "token", "key", "secret", "auth", "password", "passwd", "pwd",
        "sig", "signature", "session", "cookie", "code", "jwt", "bearer",
        "credential", "access", "refresh", "ticket", "nonce", "csrf", "xsrf",
        "otp", "email", "phone", "mobile",
    ]

    private static let interactiveRoles: Set<String> = [
        "Button", "Toggle", "CheckBox", "Radio", "RadioGroup", "Link",
        "SearchField", "TextField", "TextArea", "SecureField", "Dropdown",
        "MenuButton", "ComboBox", "Slider", "SegmentedControl", "Tab", "MenuItem",
    ]

    private static let structuralRoles: Set<String> = [
        "Heading", "Table", "Dialog", "Group", "Toolbar", "TabGroup",
    ]

    private static let anonymousRetainedRoles: Set<String> = [
        "TextField", "SearchField", "Table", "Dialog",
    ]

    /// 清洗并脱敏来源 URL：剥离账号密码、对敏感 query/fragment 参数值打码为 `[REDACTED]`、截断至 240 字符。
    public static func sanitizeURL(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        guard !trimmed.contains(where: { $0.isWhitespace || $0.isNewline }) else { return nil }

        let lower = trimmed.lowercased()
        let isBareLocalhost = lower == "localhost"
            || lower.hasPrefix("localhost:")
            || lower.hasPrefix("localhost/")
            || lower.hasPrefix("localhost?")
            || lower.hasPrefix("localhost#")

        let parseCandidate = isBareLocalhost ? "http://\(trimmed)" : trimmed
        guard let components = URLComponents(string: parseCandidate),
              let scheme = components.scheme?.lowercased(),
              isValidScheme(scheme) else {
            return nil
        }

        if scheme == "http" || scheme == "https" {
            guard let host = components.host, !host.isEmpty else { return nil }
        } else if scheme == "file" {
            let hasPath = !components.path.isEmpty
            let hasHost = !(components.host ?? "").isEmpty
            guard hasPath || hasHost else { return nil }
        } else {
            let hasHost = !(components.host ?? "").isEmpty
            let hasDoubleSlash = parseCandidate.lowercased().hasPrefix("\(scheme)://")
            guard hasDoubleSlash && (hasHost || !components.path.isEmpty) else { return nil }
        }

        var sanitized = components
        sanitized.user = nil
        sanitized.password = nil

        let rawQuery = sanitized.percentEncodedQuery
        let rawFragment = sanitized.percentEncodedFragment
        sanitized.percentEncodedQuery = nil
        sanitized.percentEncodedFragment = nil

        guard var result = sanitized.string, !result.isEmpty else { return nil }

        if isBareLocalhost, result.lowercased().hasPrefix("http://") {
            result = String(result.dropFirst("http://".count))
        }

        if let rawQuery, !rawQuery.isEmpty {
            let redactedQuery = redactKeyValuePairs(rawQuery)
            result += "?\(redactedQuery)"
        }

        if let rawFragment, !rawFragment.isEmpty {
            let redactedFragment = redactFragment(rawFragment)
            result += "#\(redactedFragment)"
        }

        return truncate(result, maxLength: maxURLLength)
    }

    /// 判断 AX role / subrole 是否属于密码或敏感输入控件
    public static func isSensitiveRole(axRole: String, axSubrole: String? = nil) -> Bool {
        if axRole == "AXSecureTextField" || axSubrole == "AXSecureTextField" {
            return true
        }
        let lowerRole = axRole.lowercased()
        if lowerRole.contains("secure") || lowerRole.contains("password") {
            return true
        }
        if let lowerSub = axSubrole?.lowercased(),
           lowerSub.contains("secure") || lowerSub.contains("password") {
            return true
        }
        return false
    }

    /// 将 AX role / subrole 归一化为简洁可读的跨平台控件角色名
    public static func normalizedRole(axRole: String, axSubrole: String? = nil) -> String {
        if isSensitiveRole(axRole: axRole, axSubrole: axSubrole) {
            return "SecureField"
        }

        switch axRole {
        case "AXButton":
            return "Button"
        case "AXCheckBox":
            return axSubrole == "AXSwitch" ? "Toggle" : "CheckBox"
        case "AXRadioButton":
            return "Radio"
        case "AXRadioGroup":
            return "RadioGroup"
        case "AXLink":
            return "Link"
        case "AXTextField":
            return axSubrole == "AXSearchField" ? "SearchField" : "TextField"
        case "AXTextArea":
            return "TextArea"
        case "AXPopUpButton":
            return "Dropdown"
        case "AXMenuButton":
            return "MenuButton"
        case "AXComboBox":
            return "ComboBox"
        case "AXSlider":
            return "Slider"
        case "AXSegmentedControl":
            return "SegmentedControl"
        case "AXTab":
            return "Tab"
        case "AXTabGroup":
            return "TabGroup"
        case "AXMenuItem":
            return "MenuItem"
        case "AXHeading":
            return "Heading"
        case "AXTable", "AXGrid":
            return "Table"
        case "AXRow", "AXOutlineRow":
            return "Row"
        case "AXCell":
            return "Cell"
        case "AXDialog", "AXSheet", "AXPopover":
            return "Dialog"
        case "AXGroup", "AXSection", "AXArticle", "AXMain", "AXNavigation":
            return "Group"
        case "AXToolbar":
            return "Toolbar"
        case "AXStaticText":
            return "Text"
        case "AXImage":
            return "Image"
        default:
            let trimmed = axRole.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.hasPrefix("AX") {
                let stripped = String(trimmed.dropFirst(2))
                return stripped.isEmpty ? "Control" : stripped
            }
            return trimmed.isEmpty ? "Control" : trimmed
        }
    }

    /// 清洗、去噪、去重、按信号价值排序并截断 UI 控件线索列表
    public static func compactControls(
        _ rawControls: [CapturedUIControl],
        maxCount: Int = maxControls
    ) -> [CapturedUIControl] {
        guard maxCount > 0, !rawControls.isEmpty else { return [] }

        struct DedupKey: Hashable {
            let role: String
            let identifier: String
            let label: String
            let gridX: Int
            let gridY: Int
        }

        var deduplicated: [DedupKey: CapturedUIControl] = [:]

        for raw in rawControls {
            let trimmedRole = raw.role.trimmingCharacters(in: .whitespacesAndNewlines)
            let role = trimmedRole.isEmpty ? "Control" : trimmedRole
            let label = cleanField(raw.label, maxLength: maxLabelLength)
            let identifier = cleanField(raw.identifier, maxLength: maxIdentifierLength)

            // 丢弃低价值匿名控件（保留敏感字段和关键容器/输入角色）
            if identifier == nil && label == nil
                && !raw.isSensitive
                && !anonymousRetainedRoles.contains(role) {
                continue
            }

            let control = CapturedUIControl(
                role: role,
                rawRole: cleanField(raw.rawRole, maxLength: maxIdentifierLength),
                label: label,
                identifier: identifier,
                normalizedCenterX: raw.normalizedCenterX,
                normalizedCenterY: raw.normalizedCenterY,
                isSensitive: raw.isSensitive
            )

            let key = DedupKey(
                role: control.role,
                identifier: control.identifier ?? "",
                label: control.label ?? "",
                gridX: Int((control.normalizedCenterX * 20).rounded()),
                gridY: Int((control.normalizedCenterY * 20).rounded())
            )

            if let existing = deduplicated[key] {
                if shouldPrefer(control, over: existing) {
                    deduplicated[key] = control
                }
            } else {
                deduplicated[key] = control
            }
        }

        let sorted = deduplicated.values.sorted { lhs, rhs in
            let lRank = controlRank(lhs)
            let rRank = controlRank(rhs)
            if lRank != rRank { return lRank < rRank }
            if lhs.normalizedCenterY != rhs.normalizedCenterY {
                return lhs.normalizedCenterY < rhs.normalizedCenterY
            }
            if lhs.normalizedCenterX != rhs.normalizedCenterX {
                return lhs.normalizedCenterX < rhs.normalizedCenterX
            }
            if lhs.role != rhs.role { return lhs.role < rhs.role }
            let lID = lhs.identifier ?? ""
            let rID = rhs.identifier ?? ""
            if lID != rID { return lID < rID }
            return (lhs.label ?? "") < (rhs.label ?? "")
        }

        return Array(sorted.prefix(maxCount))
    }

    /// 渲染高信噪比 MCP Desktop Grab 上下文文本块；无有效信号时返回 `nil`
    public static func formatForMCP(
        _ context: CaptureSemanticContextFile,
        maxCharacters: Int = 700
    ) -> String? {
        guard maxCharacters > 0, context.hasUsefulSignals else { return nil }

        let safeURL = sanitizeURL(context.pageURL)
        let hasControls = !context.controls.isEmpty
        guard safeURL != nil || hasControls else { return nil }

        var lines: [String] = ["desktop_grab_context:"]
        if let safeURL {
            lines.append("  page_url: \(safeURL)")
        }

        var current = lines.joined(separator: "\n")
        if current.count > maxCharacters {
            return truncate(current, maxLength: maxCharacters)
        }

        guard hasControls else {
            return current
        }

        let controlsHeader = "\n  controls:"
        if current.count + controlsHeader.count > maxCharacters {
            let moreLine = "\n  ... (+\(context.controls.count) more)"
            if current.count + moreLine.count <= maxCharacters {
                return current + moreLine
            }
            return current
        }

        current += controlsHeader
        let total = context.controls.count

        for (index, control) in context.controls.enumerated() {
            let line = "\n  - \(formatControlLine(control))"
            let remainingAfterThis = total - index - 1
            let reservedFooter = remainingAfterThis > 0 ? "\n  ... (+\(remainingAfterThis) more)" : ""

            if current.count + line.count + reservedFooter.count <= maxCharacters {
                current += line
            } else {
                let remainingIncludingThis = total - index
                let moreLine = "\n  ... (+\(remainingIncludingThis) more)"
                if current.count + moreLine.count <= maxCharacters {
                    current += moreLine
                }
                break
            }
        }

        return current
    }

    // MARK: - 私有辅助

    private static func isValidScheme(_ scheme: String) -> Bool {
        guard let first = scheme.first, first.isASCII && first.isLetter else { return false }
        return scheme.allSatisfy { ch in
            ch.isASCII && (ch.isLetter || ch.isNumber || ch == "+" || ch == "-" || ch == ".")
        }
    }

    private static func isSensitiveParamKey(_ rawKey: String) -> Bool {
        let decoded = rawKey.removingPercentEncoding ?? rawKey
        let normalized = decoded.lowercased()
        return sensitiveParamKeywords.contains { normalized.contains($0) }
    }

    private static func redactKeyValuePairs(_ rawQuery: String) -> String {
        let parts = rawQuery.split(separator: "&", omittingEmptySubsequences: false)
        let redacted = parts.map { part -> String in
            let str = String(part)
            guard let eqIndex = str.firstIndex(of: "=") else { return str }
            let key = String(str[..<eqIndex])
            if isSensitiveParamKey(key) {
                return "\(key)=[REDACTED]"
            }
            return str
        }
        return redacted.joined(separator: "&")
    }

    private static func redactFragment(_ rawFragment: String) -> String {
        guard rawFragment.contains("=") else { return rawFragment }
        if let qIndex = rawFragment.firstIndex(of: "?") {
            let prefix = String(rawFragment[..<qIndex])
            let queryPart = String(rawFragment[rawFragment.index(after: qIndex)...])
            return "\(prefix)?\(redactKeyValuePairs(queryPart))"
        }
        return redactKeyValuePairs(rawFragment)
    }

    private static func cleanField(_ value: String?, maxLength: Int) -> String? {
        guard let value else { return nil }
        let collapsed = value
            .split(whereSeparator: { $0.isWhitespace || $0.isNewline })
            .joined(separator: " ")
        guard !collapsed.isEmpty else { return nil }
        return truncate(collapsed, maxLength: maxLength)
    }

    private static func truncate(_ text: String, maxLength: Int) -> String {
        guard maxLength > 0 else { return "" }
        guard text.count > maxLength else { return text }
        if maxLength == 1 { return "…" }
        return String(text.prefix(maxLength - 1)) + "…"
    }

    private static func controlRank(_ control: CapturedUIControl) -> Int {
        let isInteractive = interactiveRoles.contains(control.role)
        let isStructural = structuralRoles.contains(control.role)

        if isInteractive && control.identifier != nil {
            return 0
        }
        if isInteractive && (control.label != nil || control.isSensitive) {
            return 1
        }
        if isStructural && control.identifier != nil {
            return 2
        }
        if control.label != nil {
            return 3
        }
        return 4
    }

    private static func shouldPrefer(_ candidate: CapturedUIControl, over existing: CapturedUIControl) -> Bool {
        let cRank = controlRank(candidate)
        let eRank = controlRank(existing)
        if cRank != eRank { return cRank < eRank }
        if candidate.isSensitive != existing.isSensitive { return candidate.isSensitive }
        let cHasRaw = candidate.rawRole != nil
        let eHasRaw = existing.rawRole != nil
        if cHasRaw != eHasRaw { return cHasRaw }
        return false
    }

    private static func formatControlLine(_ control: CapturedUIControl) -> String {
        var parts: [String] = [control.role]
        if let label = cleanField(control.label, maxLength: maxLabelLength) {
            parts.append("\"\(label)\"")
        }
        if let identifier = cleanField(control.identifier, maxLength: maxIdentifierLength) {
            parts.append("id=\(identifier)")
        }
        let xText = String(format: "%.2f", control.normalizedCenterX)
        let yText = String(format: "%.2f", control.normalizedCenterY)
        parts.append("@ (\(xText),\(yText))")
        if control.isSensitive {
            parts.append("[sensitive]")
        }
        return parts.joined(separator: " ")
    }
}
