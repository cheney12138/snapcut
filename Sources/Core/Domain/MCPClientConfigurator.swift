import Foundation

/// 支持一键接入与防漂移检测的主流 MCP 客户端定义
public enum MCPClientKind: String, CaseIterable, Codable, Sendable, Identifiable {
    case claudeCode
    case piAgent
    case codex
    case cursor
    case antigravity
    case windsurf

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .claudeCode: return "Claude Code"
        case .piAgent: return "Pi Agent"
        case .codex: return "Codex"
        case .cursor: return "Cursor"
        case .antigravity: return "Antigravity"
        case .windsurf: return "Windsurf"
        }
    }

    public enum ConfigFormat: String, Equatable, Sendable {
        case json
        case toml
    }

    public var format: ConfigFormat {
        self == .codex ? .toml : .json
    }

    public var relativeConfigPath: String {
        switch self {
        case .claudeCode: return ".claude.json"
        case .piAgent: return ".pi/agent/mcp.json"
        case .codex: return ".codex/config.toml"
        case .cursor: return ".cursor/mcp.json"
        case .antigravity: return ".gemini/config/mcp_config.json"
        case .windsurf: return ".codeium/windsurf/mcp_config.json"
        }
    }

    public var displayConfigPath: String {
        "~/\(relativeConfigPath)"
    }

    public var relativeSkillPath: String {
        switch self {
        case .claudeCode: return ".claude/skills/snapcut/SKILL.md"
        case .piAgent: return ".pi/agent/skills/snapcut/SKILL.md"
        case .codex: return ".codex/skills/snapcut/SKILL.md"
        case .cursor: return ".cursor/skills/snapcut/SKILL.md"
        case .antigravity: return ".gemini/config/skills/snapcut/SKILL.md"
        case .windsurf: return ".codeium/windsurf/skills/snapcut/SKILL.md"
        }
    }

    public var displaySkillPath: String {
        "~/\(relativeSkillPath)"
    }

    public var detectionRelativePaths: [String] {
        switch self {
        case .claudeCode: return [".claude.json", ".claude"]
        case .piAgent: return [".pi/agent/mcp.json", ".pi"]
        case .codex: return [".codex/config.toml", ".codex"]
        case .cursor: return [".cursor/mcp.json", ".cursor"]
        case .antigravity: return [".gemini/config/mcp_config.json", ".gemini/config", ".gemini/antigravity"]
        case .windsurf: return [".codeium/windsurf/mcp_config.json", ".codeium/windsurf"]
        }
    }

    public var appBundleIdentifiers: [String] {
        switch self {
        case .claudeCode: return []
        case .piAgent: return []
        case .codex: return ["com.openai.codex"]
        case .cursor: return ["com.todesktop.230313mzl4w4u92"]
        case .antigravity: return ["com.google.antigravity"]
        case .windsurf: return ["com.exafunction.windsurf"]
        }
    }

    public var usesPiStdioFields: Bool {
        self == .piAgent
    }
}

public enum MCPClientConfigStatus: Equatable, Sendable {
    case configured(command: String)
    case drifted(currentCommand: String, reason: String)
    case notConfigured
    case malformed(reason: String)
}

public enum MCPConfigEditError: Error, Equatable, LocalizedError, Sendable {
    case malformedJSON(String)
    case rootNotJSONObject
    case mcpServersNotJSONObject
    case emptyCommand

    public var errorDescription: String? {
        switch self {
        case .malformedJSON(let detail): return "配置文件不是合法 JSON：\(detail)"
        case .rootNotJSONObject: return "配置文件顶层不是 JSON 对象"
        case .mcpServersNotJSONObject: return "mcpServers 字段不是 JSON 对象"
        case .emptyCommand: return "Helper 命令路径不能为空"
        }
    }
}

public enum MCPClientConfigurator {
    public static let serverKey = "snapcut"
    public static let stableSymlinkRelativePath = ".local/bin/snapcut-mcp"
    public static let managedSkillMarkerPrefix = "<!-- snapcut-managed-skill:"
    public static let managedSkillMarker = "<!-- snapcut-managed-skill: v1 -->"

    public static let companionSkillMarkdown: String = """
    ---
    name: snapcut
    description: >-
      Use whenever the user pastes or mentions a local .mp4/.mov/.m4v/.gif path
      (especially ~/Pictures/Snapcut/), or asks about a recent screenshot, screen
      recording, on-screen error, visual memory, or capture inspection/crop
      ("看我刚截的图"、"看刚录的屏"、"看这个视频"、"刚才那个报错"、"历史截图"、"帮我看下屏幕").
      Route through the snapcut MCP 3-step zero-token funnel first instead of raw
      read_file frame-sampling.
    ---

    # Snapcut MCP Visual Funnel

    1. **Filter first (0 vision tokens)**: Call `list_captures` or `search_visual_memory` (`since_minutes`, `app`, `has_text`, `has_annotations`, `text_mode="full"`).
    2. **Text & Motion Diagnostics first (0 vision tokens)**:
       - Local `.mp4`/`.mov`/`.m4v`/`.gif` path: **NEVER** directly `read_file` or raw-sample the video first; call `read_capture_text(file_path="<path>")` for FPS, active segments, hitch/freeze alerts, Active BBox, matched click/hotkey telemetry, and time-aligned offline narration transcripts (0 vision tokens).
       - Screenshots / recent captures: call `read_capture_text(id="latest")` (or a specific `id`) for OCR text, `window_title`, and `annotation_text`.
    3. **Fetch pixels ONLY for visual inspection**:
       - Recordings: `get_recording_storyboard(file_path="..." | id="...", start_sec, end_sec, auto_crop=true, sampling_mode="dense"|"event", max_frames=6..16)` (also returns the aligned offline narration transcript within that window).
       - Screenshots: `get_capture_image` or `crop_capture`.
    4. **Need a fresh capture**: Call `request_user_capture(mode="region"|"recording", hint="...")`.

    \(managedSkillMarker)

    """

    public static func shouldWriteManagedSkill(existingContents: String?) -> Bool {
        guard let existingContents else { return true }
        if existingContents.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return true
        }
        return existingContents.contains(managedSkillMarkerPrefix)
    }

    public static func shouldRemoveManagedSkill(existingContents: String?) -> Bool {
        guard let existingContents else { return false }
        return existingContents.contains(managedSkillMarkerPrefix)
    }

    public static func stableSymlinkPath(homeDirectoryPath: String) -> String {
        var base = homeDirectoryPath
        while base.hasSuffix("/") {
            base.removeLast()
        }
        return "\(base)/\(stableSymlinkRelativePath)"
    }

    public static func claudeCLIAddCommand(commandPath: String) -> String {
        "claude mcp add snapcut -- \"\(commandPath)\""
    }

    public static func genericJSONSnippet(commandPath: String) -> String {
        let payload: [String: Any] = [
            "mcpServers": [
                serverKey: [
                    "command": commandPath
                ]
            ]
        ]
        guard let data = try? JSONSerialization.data(
            withJSONObject: payload,
            options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        ) else {
            return ""
        }
        return String(decoding: data, as: UTF8.self)
    }

    public static func inspectStatus(
        client: MCPClientKind,
        fileContents: String?,
        expectedStablePath: String,
        commandFileExists: (String) -> Bool
    ) -> MCPClientConfigStatus {
        guard let fileContents,
              !fileContents.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return .notConfigured
        }

        let extracted: String?
        do {
            extracted = try extractSnapcutCommand(client: client, fileContents: fileContents)
        } catch {
            return .malformed(reason: error.localizedDescription)
        }

        guard let cmd = extracted else {
            return .notConfigured
        }

        let normalizedCmd = URL(fileURLWithPath: cmd).standardizedFileURL.path
        let normalizedExpected = URL(fileURLWithPath: expectedStablePath).standardizedFileURL.path

        if normalizedCmd == normalizedExpected {
            if commandFileExists(cmd) {
                return .configured(command: cmd)
            }
            return .drifted(currentCommand: cmd, reason: "稳定软链尚未就绪或目标已失效")
        }

        if cmd.contains("/build/") || cmd.contains("/DerivedData/") {
            return .drifted(currentCommand: cmd, reason: "指向临时构建目录")
        }
        if !commandFileExists(cmd) {
            return .drifted(currentCommand: cmd, reason: "指向路径已失效")
        }
        return .drifted(currentCommand: cmd, reason: "未绑定稳定入口")
    }

    public static func extractSnapcutCommand(
        client: MCPClientKind,
        fileContents: String
    ) throws -> String? {
        guard !fileContents.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }
        switch client.format {
        case .json:
            return try extractJSONCommand(from: fileContents)
        case .toml:
            return try extractTOMLCommand(from: fileContents)
        }
    }

    public static func upsertSnapcutConfig(
        client: MCPClientKind,
        existingContents: String?,
        commandPath: String
    ) throws -> String {
        let trimmedCommand = commandPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedCommand.isEmpty else {
            throw MCPConfigEditError.emptyCommand
        }

        switch client.format {
        case .json:
            return try upsertJSONConfig(
                client: client,
                existingContents: existingContents,
                commandPath: trimmedCommand
            )
        case .toml:
            return try upsertTOMLConfig(
                existingContents: existingContents,
                commandPath: trimmedCommand
            )
        }
    }

    public static func removeSnapcutConfig(
        client: MCPClientKind,
        existingContents: String
    ) throws -> String {
        guard !existingContents.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return existingContents
        }

        switch client.format {
        case .json:
            return try removeJSONConfig(existingContents: existingContents)
        case .toml:
            return removeTOMLConfig(existingContents: existingContents)
        }
    }

    // MARK: - JSON 读写

    private static func parseJSONRoot(from contents: String) throws -> [String: Any] {
        let data = Data(contents.utf8)
        let parsed: Any
        do {
            parsed = try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
        } catch {
            throw MCPConfigEditError.malformedJSON(error.localizedDescription)
        }
        guard let root = parsed as? [String: Any] else {
            throw MCPConfigEditError.rootNotJSONObject
        }
        return root
    }

    private static func serializeJSONObject(_ object: [String: Any]) throws -> String {
        do {
            let data = try JSONSerialization.data(
                withJSONObject: object,
                options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            )
            return String(decoding: data, as: UTF8.self) + "\n"
        } catch {
            throw MCPConfigEditError.malformedJSON(error.localizedDescription)
        }
    }

    private static func extractJSONCommand(from contents: String) throws -> String? {
        let root = try parseJSONRoot(from: contents)
        guard let serversObj = root["mcpServers"] else {
            return nil
        }
        guard let servers = serversObj as? [String: Any] else {
            throw MCPConfigEditError.mcpServersNotJSONObject
        }
        guard let snapcutEntry = servers[serverKey] as? [String: Any],
              let rawCommand = snapcutEntry["command"] as? String else {
            return nil
        }
        let trimmed = rawCommand.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func upsertJSONConfig(
        client: MCPClientKind,
        existingContents: String?,
        commandPath: String
    ) throws -> String {
        var root: [String: Any]
        if let existingContents,
           !existingContents.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            root = try parseJSONRoot(from: existingContents)
        } else {
            root = [:]
        }

        var servers: [String: Any]
        if let existingServersObj = root["mcpServers"] {
            guard let existingServers = existingServersObj as? [String: Any] else {
                throw MCPConfigEditError.mcpServersNotJSONObject
            }
            servers = existingServers
        } else {
            servers = [:]
        }

        var snapcutEntry = (servers[serverKey] as? [String: Any]) ?? [:]
        snapcutEntry["command"] = commandPath
        if client.usesPiStdioFields {
            snapcutEntry["type"] = "stdio"
            snapcutEntry["enabled"] = true
        }
        servers[serverKey] = snapcutEntry
        root["mcpServers"] = servers

        return try serializeJSONObject(root)
    }

    private static func removeJSONConfig(existingContents: String) throws -> String {
        var root = try parseJSONRoot(from: existingContents)
        guard let existingServersObj = root["mcpServers"] else {
            return existingContents
        }
        guard var servers = existingServersObj as? [String: Any] else {
            throw MCPConfigEditError.mcpServersNotJSONObject
        }
        guard servers[serverKey] != nil else {
            return existingContents
        }
        servers.removeValue(forKey: serverKey)
        root["mcpServers"] = servers
        return try serializeJSONObject(root)
    }

    // MARK: - TOML 无损读写

    private enum TOMLError: Error, LocalizedError {
        case invalidCommandValue

        var errorDescription: String? {
            switch self {
            case .invalidCommandValue:
                return "TOML 中 [mcp_servers.snapcut].command 格式无效"
            }
        }
    }

    private struct TOMLLine {
        var content: String
        var ending: String
    }

    private enum TOMLMultilineState {
        case none
        case basic
        case literal
    }

    private struct TOMLTableHeader {
        let segments: [String]
        let isArrayTable: Bool
    }

    private struct TOMLSection {
        let headerLineIndex: Int
        let endLineIndex: Int // exclusive
        let segments: [String]
        let isArrayTable: Bool

        var isSnapcutExact: Bool {
            !isArrayTable && segments == ["mcp_servers", "snapcut"]
        }

        var isSnapcutOrSubtable: Bool {
            segments.count >= 2 && segments[0] == "mcp_servers" && segments[1] == "snapcut"
        }
    }

    private static func splitTOMLLines(_ text: String) -> [TOMLLine] {
        guard !text.isEmpty else { return [] }
        var lines: [TOMLLine] = []
        var lineStart = text.startIndex
        var idx = text.startIndex

        while idx < text.endIndex {
            let ch = text[idx]
            if ch == "\r" {
                let nextIdx = text.index(after: idx)
                if nextIdx < text.endIndex && text[nextIdx] == "\n" {
                    lines.append(TOMLLine(content: String(text[lineStart..<idx]), ending: "\r\n"))
                    idx = text.index(after: nextIdx)
                    lineStart = idx
                    continue
                }
            } else if ch == "\n" {
                lines.append(TOMLLine(content: String(text[lineStart..<idx]), ending: "\n"))
                idx = text.index(after: idx)
                lineStart = idx
                continue
            }
            idx = text.index(after: idx)
        }

        if lineStart < text.endIndex {
            lines.append(TOMLLine(content: String(text[lineStart..<text.endIndex]), ending: ""))
        }
        return lines
    }

    private static func joinTOMLLines(_ lines: [TOMLLine]) -> String {
        lines.map { $0.content + $0.ending }.joined()
    }

    private static func isBlankTOMLLine(_ line: TOMLLine) -> Bool {
        line.content.trimmingCharacters(in: CharacterSet(charactersIn: " \t")).isEmpty
    }

    private static func scanTOMLSections(_ lines: [TOMLLine]) -> ([TOMLSection], [TOMLMultilineState]) {
        var lineStartStates: [TOMLMultilineState] = []
        lineStartStates.reserveCapacity(lines.count)
        var headers: [(index: Int, header: TOMLTableHeader)] = []
        var state: TOMLMultilineState = .none

        for (i, line) in lines.enumerated() {
            lineStartStates.append(state)
            if state == .none, let header = parseTOMLTableHeader(line.content) {
                headers.append((i, header))
            }
            state = advanceTOMLMultilineState(line.content, starting: state)
        }

        var sections: [TOMLSection] = []
        sections.reserveCapacity(headers.count)
        for (pos, entry) in headers.enumerated() {
            let nextIndex = (pos + 1 < headers.count) ? headers[pos + 1].index : lines.count
            sections.append(
                TOMLSection(
                    headerLineIndex: entry.index,
                    endLineIndex: nextIndex,
                    segments: entry.header.segments,
                    isArrayTable: entry.header.isArrayTable
                )
            )
        }
        return (sections, lineStartStates)
    }

    private static func advanceTOMLMultilineState(_ line: String, starting: TOMLMultilineState) -> TOMLMultilineState {
        var state = starting
        var idx = line.startIndex

        while idx < line.endIndex {
            switch state {
            case .none:
                let ch = line[idx]
                if ch == "#" {
                    return .none
                } else if line[idx...].hasPrefix("\"\"\"") {
                    state = .basic
                    idx = line.index(idx, offsetBy: 3)
                } else if line[idx...].hasPrefix("'''") {
                    state = .literal
                    idx = line.index(idx, offsetBy: 3)
                } else if ch == "\"" {
                    idx = line.index(after: idx)
                    while idx < line.endIndex {
                        let inner = line[idx]
                        if inner == "\\" {
                            let after = line.index(after: idx)
                            idx = after < line.endIndex ? line.index(after: after) : after
                        } else if inner == "\"" {
                            idx = line.index(after: idx)
                            break
                        } else {
                            idx = line.index(after: idx)
                        }
                    }
                } else if ch == "'" {
                    idx = line.index(after: idx)
                    while idx < line.endIndex {
                        let inner = line[idx]
                        idx = line.index(after: idx)
                        if inner == "'" {
                            break
                        }
                    }
                } else {
                    idx = line.index(after: idx)
                }

            case .basic:
                let ch = line[idx]
                if ch == "\\" {
                    let after = line.index(after: idx)
                    idx = after < line.endIndex ? line.index(after: after) : after
                } else if line[idx...].hasPrefix("\"\"\"") {
                    idx = line.index(idx, offsetBy: 3)
                    while idx < line.endIndex && line[idx] == "\"" {
                        idx = line.index(after: idx)
                    }
                    state = .none
                } else {
                    idx = line.index(after: idx)
                }

            case .literal:
                if line[idx...].hasPrefix("'''") {
                    idx = line.index(idx, offsetBy: 3)
                    while idx < line.endIndex && line[idx] == "'" {
                        idx = line.index(after: idx)
                    }
                    state = .none
                } else {
                    idx = line.index(after: idx)
                }
            }
        }

        return state
    }

    private static func parseTOMLTableHeader(_ rawLine: String) -> TOMLTableHeader? {
        let trimmed = rawLine.drop(while: { $0 == " " || $0 == "\t" })
        guard trimmed.first == "[" else { return nil }

        let isArrayTable = trimmed.dropFirst().first == "["
        var idx = trimmed.index(trimmed.startIndex, offsetBy: isArrayTable ? 2 : 1)
        let innerStart = idx

        var inDouble = false
        var inSingle = false
        var escaped = false
        var closeStart: String.Index?

        while idx < trimmed.endIndex {
            let ch = trimmed[idx]
            if inDouble {
                if escaped {
                    escaped = false
                } else if ch == "\\" {
                    escaped = true
                } else if ch == "\"" {
                    inDouble = false
                }
                idx = trimmed.index(after: idx)
            } else if inSingle {
                if ch == "'" {
                    inSingle = false
                }
                idx = trimmed.index(after: idx)
            } else {
                if ch == "\"" {
                    inDouble = true
                    idx = trimmed.index(after: idx)
                } else if ch == "'" {
                    inSingle = true
                    idx = trimmed.index(after: idx)
                } else if ch == "#" {
                    return nil
                } else if ch == "]" {
                    if isArrayTable {
                        let nextIdx = trimmed.index(after: idx)
                        guard nextIdx < trimmed.endIndex && trimmed[nextIdx] == "]" else {
                            return nil
                        }
                        closeStart = idx
                        idx = trimmed.index(after: nextIdx)
                        break
                    } else {
                        closeStart = idx
                        idx = trimmed.index(after: idx)
                        break
                    }
                } else {
                    idx = trimmed.index(after: idx)
                }
            }
        }

        guard let closeIdx = closeStart else { return nil }

        // 表头闭合符之后只允许空白或 # 注释
        let trailing = trimmed[idx...].drop(while: { $0 == " " || $0 == "\t" })
        if !trailing.isEmpty && trailing.first != "#" {
            return nil
        }

        let inner = String(trimmed[innerStart..<closeIdx])
        guard let segments = parseTOMLDottedKey(inner), !segments.isEmpty else {
            return nil
        }
        return TOMLTableHeader(segments: segments, isArrayTable: isArrayTable)
    }

    private static func parseTOMLDottedKey(_ raw: String) -> [String]? {
        var segments: [String] = []
        var idx = raw.startIndex

        func skipWS() {
            while idx < raw.endIndex && (raw[idx] == " " || raw[idx] == "\t") {
                idx = raw.index(after: idx)
            }
        }

        skipWS()
        guard idx < raw.endIndex else { return nil }

        while idx < raw.endIndex {
            skipWS()
            guard idx < raw.endIndex else { return nil }

            let ch = raw[idx]
            if ch == "\"" {
                guard let (decoded, afterQuote) = parseTOMLBasicString(raw, from: idx) else {
                    return nil
                }
                segments.append(decoded)
                idx = afterQuote
            } else if ch == "'" {
                guard let (decoded, afterQuote) = parseTOMLLiteralString(raw, from: idx) else {
                    return nil
                }
                segments.append(decoded)
                idx = afterQuote
            } else {
                let start = idx
                while idx < raw.endIndex && isTOMLBareKeyChar(raw[idx]) {
                    idx = raw.index(after: idx)
                }
                guard idx > start else { return nil }
                segments.append(String(raw[start..<idx]))
            }

            skipWS()
            if idx == raw.endIndex {
                break
            }
            guard raw[idx] == "." else { return nil }
            idx = raw.index(after: idx)
            skipWS()
            guard idx < raw.endIndex else { return nil }
        }

        return segments
    }

    private static func isTOMLBareKeyChar(_ ch: Character) -> Bool {
        ch.isASCII && (ch.isLetter || ch.isNumber || ch == "_" || ch == "-")
    }

    private static func parseTOMLAssignmentKey(_ line: String) -> (keySegments: [String], valueStart: String.Index, leadingIndent: String)? {
        var idx = line.startIndex
        while idx < line.endIndex && (line[idx] == " " || line[idx] == "\t") {
            idx = line.index(after: idx)
        }
        let leadingIndent = String(line[line.startIndex..<idx])
        guard idx < line.endIndex else { return nil }
        if line[idx] == "#" || line[idx] == "[" {
            return nil
        }

        // 查找不在引号内的 '='
        var scan = idx
        var inDouble = false
        var inSingle = false
        var escaped = false
        var equalsIndex: String.Index?

        while scan < line.endIndex {
            let ch = line[scan]
            if inDouble {
                if escaped {
                    escaped = false
                } else if ch == "\\" {
                    escaped = true
                } else if ch == "\"" {
                    inDouble = false
                }
            } else if inSingle {
                if ch == "'" {
                    inSingle = false
                }
            } else {
                if ch == "\"" {
                    inDouble = true
                } else if ch == "'" {
                    inSingle = true
                } else if ch == "#" {
                    return nil
                } else if ch == "=" {
                    equalsIndex = scan
                    break
                }
            }
            scan = line.index(after: scan)
        }

        guard let eqIdx = equalsIndex else { return nil }
        let keyPart = String(line[idx..<eqIdx])
        guard let segments = parseTOMLDottedKey(keyPart), !segments.isEmpty else {
            return nil
        }

        var valIdx = line.index(after: eqIdx)
        while valIdx < line.endIndex && (line[valIdx] == " " || line[valIdx] == "\t") {
            valIdx = line.index(after: valIdx)
        }
        return (segments, valIdx, leadingIndent)
    }

    private static func parseTOMLBasicString(_ text: String, from openQuote: String.Index) -> (String, String.Index)? {
        guard openQuote < text.endIndex && text[openQuote] == "\"" else { return nil }
        var idx = text.index(after: openQuote)
        var result = ""

        while idx < text.endIndex {
            let ch = text[idx]
            if ch == "\"" {
                return (result, text.index(after: idx))
            } else if ch == "\\" {
                idx = text.index(after: idx)
                guard idx < text.endIndex else { return nil }
                let esc = text[idx]
                switch esc {
                case "\"": result.append("\""); idx = text.index(after: idx)
                case "\\": result.append("\\"); idx = text.index(after: idx)
                case "b": result.append("\u{08}"); idx = text.index(after: idx)
                case "f": result.append("\u{0C}"); idx = text.index(after: idx)
                case "n": result.append("\n"); idx = text.index(after: idx)
                case "r": result.append("\r"); idx = text.index(after: idx)
                case "t": result.append("\t"); idx = text.index(after: idx)
                case "u":
                    let hexStart = text.index(after: idx)
                    guard let hexEnd = text.index(hexStart, offsetBy: 4, limitedBy: text.endIndex),
                          let code = UInt32(text[hexStart..<hexEnd], radix: 16),
                          let scalar = UnicodeScalar(code) else {
                        return nil
                    }
                    result.append(Character(scalar))
                    idx = hexEnd
                case "U":
                    let hexStart = text.index(after: idx)
                    guard let hexEnd = text.index(hexStart, offsetBy: 8, limitedBy: text.endIndex),
                          let code = UInt32(text[hexStart..<hexEnd], radix: 16),
                          let scalar = UnicodeScalar(code) else {
                        return nil
                    }
                    result.append(Character(scalar))
                    idx = hexEnd
                default:
                    return nil
                }
            } else {
                result.append(ch)
                idx = text.index(after: idx)
            }
        }
        return nil
    }

    private static func parseTOMLLiteralString(_ text: String, from openQuote: String.Index) -> (String, String.Index)? {
        guard openQuote < text.endIndex && text[openQuote] == "'" else { return nil }
        var idx = text.index(after: openQuote)
        let start = idx
        while idx < text.endIndex {
            if text[idx] == "'" {
                return (String(text[start..<idx]), text.index(after: idx))
            }
            idx = text.index(after: idx)
        }
        return nil
    }

    private static func extractTOMLCommand(from contents: String) throws -> String? {
        let lines = splitTOMLLines(contents)
        let (sections, lineStartStates) = scanTOMLSections(lines)

        guard let snapcutSection = sections.first(where: { $0.isSnapcutExact }) else {
            return nil
        }

        let bodyStart = snapcutSection.headerLineIndex + 1
        guard bodyStart < snapcutSection.endLineIndex else {
            return nil
        }

        for i in bodyStart..<snapcutSection.endLineIndex {
            guard lineStartStates[i] == .none else { continue }
            let line = lines[i].content
            guard let parsed = parseTOMLAssignmentKey(line),
                  parsed.keySegments == ["command"] else {
                continue
            }

            let valStart = parsed.valueStart
            guard valStart < line.endIndex else {
                throw TOMLError.invalidCommandValue
            }

            let decoded: String
            let afterValue: String.Index
            let first = line[valStart]
            if first == "\"" {
                guard !line[valStart...].hasPrefix("\"\"\""),
                      let (value, nextIdx) = parseTOMLBasicString(line, from: valStart) else {
                    throw TOMLError.invalidCommandValue
                }
                decoded = value
                afterValue = nextIdx
            } else if first == "'" {
                guard !line[valStart...].hasPrefix("'''"),
                      let (value, nextIdx) = parseTOMLLiteralString(line, from: valStart) else {
                    throw TOMLError.invalidCommandValue
                }
                decoded = value
                afterValue = nextIdx
            } else {
                throw TOMLError.invalidCommandValue
            }

            let trailing = line[afterValue...].drop(while: { $0 == " " || $0 == "\t" })
            if !trailing.isEmpty && trailing.first != "#" {
                throw TOMLError.invalidCommandValue
            }

            let trimmed = decoded.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }

        return nil
    }

    private static func escapeTOMLBasicString(_ value: String) -> String {
        var escaped = ""
        escaped.reserveCapacity(value.count)
        for scalar in value.unicodeScalars {
            switch scalar.value {
            case 0x22: escaped += "\\\""
            case 0x5C: escaped += "\\\\"
            case 0x08: escaped += "\\b"
            case 0x09: escaped += "\\t"
            case 0x0A: escaped += "\\n"
            case 0x0C: escaped += "\\f"
            case 0x0D: escaped += "\\r"
            case 0x00..<0x20, 0x7F:
                escaped += String(format: "\\u%04X", scalar.value)
            default:
                escaped.unicodeScalars.append(scalar)
            }
        }
        return escaped
    }

    private static func upsertTOMLConfig(
        existingContents: String?,
        commandPath: String
    ) throws -> String {
        let escapedCommand = escapeTOMLBasicString(commandPath)
        let commandAssignment = "command = \"\(escapedCommand)\""

        guard let existingContents,
              !existingContents.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return "[mcp_servers.snapcut]\n\(commandAssignment)\n"
        }

        var lines = splitTOMLLines(existingContents)
        let (sections, lineStartStates) = scanTOMLSections(lines)

        if let snapcutSection = sections.first(where: { $0.isSnapcutExact }) {
            let bodyStart = snapcutSection.headerLineIndex + 1
            for i in bodyStart..<snapcutSection.endLineIndex {
                guard lineStartStates[i] == .none else { continue }
                if let parsed = parseTOMLAssignmentKey(lines[i].content),
                   parsed.keySegments == ["command"] {
                    lines[i].content = "\(parsed.leadingIndent)\(commandAssignment)"
                    return joinTOMLLines(lines)
                }
            }

            // 表已存在但没有 command 行：紧跟表头行后插入
            if lines[snapcutSection.headerLineIndex].ending.isEmpty {
                lines[snapcutSection.headerLineIndex].ending = "\n"
            }
            lines.insert(
                TOMLLine(content: commandAssignment, ending: "\n"),
                at: snapcutSection.headerLineIndex + 1
            )
            return joinTOMLLines(lines)
        }

        // 不存在 [mcp_servers.snapcut]：末尾补空行（如需要）后追加
        if !lines.isEmpty {
            if lines[lines.count - 1].ending.isEmpty {
                lines[lines.count - 1].ending = "\n"
            }
            if !isBlankTOMLLine(lines[lines.count - 1]) {
                lines.append(TOMLLine(content: "", ending: "\n"))
            }
        }
        lines.append(TOMLLine(content: "[mcp_servers.snapcut]", ending: "\n"))
        lines.append(TOMLLine(content: commandAssignment, ending: "\n"))
        return joinTOMLLines(lines)
    }

    private static func removeTOMLConfig(existingContents: String) -> String {
        var lines = splitTOMLLines(existingContents)
        let (sections, _) = scanTOMLSections(lines)

        let targetRanges = sections
            .filter { $0.isSnapcutOrSubtable }
            .map { $0.headerLineIndex..<$0.endLineIndex }

        guard !targetRanges.isEmpty else {
            return existingContents
        }

        // 合并相邻的待删段
        var mergedRanges: [Range<Int>] = []
        for range in targetRanges {
            if let last = mergedRanges.last, last.upperBound == range.lowerBound {
                mergedRanges[mergedRanges.count - 1] = last.lowerBound..<range.upperBound
            } else {
                mergedRanges.append(range)
            }
        }

        // 从后向前移除并仅在删除边界清理多余连续空行
        for range in mergedRanges.reversed() {
            lines.removeSubrange(range)
            let boundary = range.lowerBound

            if lines.isEmpty {
                continue
            }
            if boundary == 0 {
                while !lines.isEmpty && isBlankTOMLLine(lines[0]) {
                    lines.removeFirst()
                }
            } else if boundary >= lines.count {
                while !lines.isEmpty && isBlankTOMLLine(lines[lines.count - 1]) {
                    lines.removeLast()
                }
            } else {
                var runStart = boundary
                while runStart > 0 && isBlankTOMLLine(lines[runStart - 1]) {
                    runStart -= 1
                }
                var runEnd = boundary
                while runEnd < lines.count && isBlankTOMLLine(lines[runEnd]) {
                    runEnd += 1
                }
                if runEnd - runStart > 1 {
                    lines.removeSubrange((runStart + 1)..<runEnd)
                }
            }
        }

        return joinTOMLLines(lines)
    }
}
