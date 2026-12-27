import CoreGraphics
import Foundation

/// Snapcut MCP 对外暴露的工具名称枚举
public enum MCPToolName: String, CaseIterable, Codable, Sendable {
    case listCaptures = "list_captures"
    case searchVisualMemory = "search_visual_memory"
    case readCaptureText = "read_capture_text"
    case getCaptureImage = "get_capture_image"
    case cropCapture = "crop_capture"
    case getRecordingStoryboard = "get_recording_storyboard"
    case requestUserCapture = "request_user_capture"
}

/// 列表/搜索返回的 OCR 文本详略档位
public enum MCPTextMode: String, CaseIterable, Codable, Sendable {
    case none
    case preview
    case full
}

/// 列表/搜索 `before` 游标解析结果（时间戳或捕获 ID）
public enum MCPBeforeCursor: Equatable, Sendable {
    case timestamp(Date)
    case recordID(id: String, date: Date?)
}

/// 独立 MCPHelper 与主 App 之间的捕获 IPC 请求载荷
public struct MCPCaptureIPCRequest: Equatable, Codable, Sendable {
    public let requestID: String
    public let hint: String?
    public let mode: String           // "region" | "recording" | "ping"
    public let timeoutSeconds: Int

    public init(requestID: String, hint: String? = nil, mode: String = "region", timeoutSeconds: Int = 60) {
        self.requestID = requestID
        self.hint = hint
        self.mode = mode
        self.timeoutSeconds = timeoutSeconds
    }
}

/// 独立 MCPHelper 与主 App 之间的捕获 IPC 响应载荷
public struct MCPCaptureIPCResponse: Equatable, Codable, Sendable {
    public let requestID: String
    public let status: String         // "ok" | "cancelled" | "busy" | "error"
    public let captureID: String?
    public let errorMessage: String?

    public init(requestID: String, status: String, captureID: String? = nil, errorMessage: String? = nil) {
        self.requestID = requestID
        self.status = status
        self.captureID = captureID
        self.errorMessage = errorMessage
    }
}

/// 通用 JSON 动态值模型（Strict Sendable，布尔优先解码）
public enum MCPJSONValue: Equatable, Codable, Sendable {
    case null
    case bool(Bool)
    case int(Int)
    case double(Double)
    case string(String)
    case array([MCPJSONValue])
    case object([String: MCPJSONValue])

    public var stringValue: String? {
        guard case .string(let value) = self else { return nil }
        return value
    }

    /// 兼容 `.int` 与整数值的 `.double`
    public var intValue: Int? {
        switch self {
        case .int(let value):
            return value
        case .double(let value):
            return Int(exactly: value)
        default:
            return nil
        }
    }

    /// 兼容 `.double` 与 `.int`
    public var doubleValue: Double? {
        switch self {
        case .double(let value):
            return value
        case .int(let value):
            return Double(value)
        default:
            return nil
        }
    }

    public var boolValue: Bool? {
        guard case .bool(let value) = self else { return nil }
        return value
    }

    public var arrayValue: [MCPJSONValue]? {
        guard case .array(let value) = self else { return nil }
        return value
    }

    public var objectValue: [String: MCPJSONValue]? {
        guard case .object(let value) = self else { return nil }
        return value
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
            return
        }
        // 必须在 Int / Double 之前尝试 Bool，防止 true/false 被某些平台误解析为 1/0
        if let boolValue = try? container.decode(Bool.self) {
            self = .bool(boolValue)
            return
        }
        if let intValue = try? container.decode(Int.self) {
            self = .int(intValue)
            return
        }
        if let doubleValue = try? container.decode(Double.self) {
            self = .double(doubleValue)
            return
        }
        if let stringValue = try? container.decode(String.self) {
            self = .string(stringValue)
            return
        }
        if let arrayValue = try? container.decode([MCPJSONValue].self) {
            self = .array(arrayValue)
            return
        }
        if let objectValue = try? container.decode([String: MCPJSONValue].self) {
            self = .object(objectValue)
            return
        }
        throw DecodingError.dataCorruptedError(
            in: container,
            debugDescription: "不支持的 JSON 值类型"
        )
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null:
            try container.encodeNil()
        case .bool(let value):
            try container.encode(value)
        case .int(let value):
            try container.encode(value)
        case .double(let value):
            try container.encode(value)
        case .string(let value):
            try container.encode(value)
        case .array(let value):
            try container.encode(value)
        case .object(let value):
            try container.encode(value)
        }
    }
}

/// JSON-RPC 2.0 请求 ID（整数或字符串）
public enum MCPRequestID: Equatable, Hashable, Codable, Sendable {
    case int(Int)
    case string(String)

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if (try? container.decode(Bool.self)) != nil {
            throw DecodingError.typeMismatch(
                MCPRequestID.self,
                DecodingError.Context(
                    codingPath: decoder.codingPath,
                    debugDescription: "JSON-RPC id 不能为 Bool"
                )
            )
        }
        if let intValue = try? container.decode(Int.self) {
            self = .int(intValue)
            return
        }
        if let stringValue = try? container.decode(String.self) {
            self = .string(stringValue)
            return
        }
        throw DecodingError.typeMismatch(
            MCPRequestID.self,
            DecodingError.Context(
                codingPath: decoder.codingPath,
                debugDescription: "JSON-RPC id 必须为整数或字符串"
            )
        )
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .int(let value):
            try container.encode(value)
        case .string(let value):
            try container.encode(value)
        }
    }
}

/// JSON-RPC 2.0 请求包
public struct MCPJSONRPCRequest: Equatable, Codable, Sendable {
    public let jsonrpc: String
    public let id: MCPRequestID?
    public let method: String
    public let params: [String: MCPJSONValue]?

    public init(
        jsonrpc: String = "2.0",
        id: MCPRequestID? = nil,
        method: String,
        params: [String: MCPJSONValue]? = nil
    ) {
        self.jsonrpc = jsonrpc
        self.id = id
        self.method = method
        self.params = params
    }
}

/// JSON-RPC 2.0 错误体
public struct MCPJSONRPCError: Equatable, Codable, Sendable {
    public static let parseError = -32700
    public static let invalidRequest = -32600
    public static let methodNotFound = -32601
    public static let invalidParams = -32602
    public static let internalError = -32603

    public let code: Int
    public let message: String

    public init(code: Int, message: String) {
        self.code = code
        self.message = message
    }
}

/// JSON-RPC 2.0 响应包（严格保证 `result` 与 `error` 互斥编码）
public struct MCPJSONRPCResponse: Equatable, Codable, Sendable {
    public let jsonrpc: String
    public let id: MCPRequestID?
    public let result: MCPJSONValue?
    public let error: MCPJSONRPCError?

    public init(id: MCPRequestID?, result: MCPJSONValue) {
        self.jsonrpc = "2.0"
        self.id = id
        self.result = result
        self.error = nil
    }

    public init(id: MCPRequestID?, error: MCPJSONRPCError) {
        self.jsonrpc = "2.0"
        self.id = id
        self.result = nil
        self.error = error
    }

    private enum CodingKeys: String, CodingKey {
        case jsonrpc
        case id
        case result
        case error
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.jsonrpc = try container.decode(String.self, forKey: .jsonrpc)
        self.id = try container.decodeIfPresent(MCPRequestID.self, forKey: .id)
        self.result = try container.decodeIfPresent(MCPJSONValue.self, forKey: .result)
        self.error = try container.decodeIfPresent(MCPJSONRPCError.self, forKey: .error)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(jsonrpc, forKey: .jsonrpc)
        if let id {
            try container.encode(id, forKey: .id)
        } else {
            try container.encodeNil(forKey: .id)
        }
        // JSON-RPC 2.0 规范：result 与 error 严格互斥，仅编码非 nil 字段
        if let error {
            try container.encode(error, forKey: .error)
        } else if let result {
            try container.encode(result, forKey: .result)
        }
    }
}

/// MCP 工具参数校验错误
public enum MCPParamError: Error, Equatable, Sendable, CustomStringConvertible {
    case missingRequired(String)
    case invalidType(String, expected: String)
    case invalidValue(String, String)

    public var description: String {
        switch self {
        case .missingRequired(let key):
            return "Missing required parameter: \(key)"
        case .invalidType(let key, let expected):
            return "Invalid parameter '\(key)': must be a \(expected)"
        case .invalidValue(let key, let reason):
            return "Invalid parameter '\(key)': \(reason)"
        }
    }
}

/// 单个 MCP 工具的元数据与 JSON Schema 定义
public struct MCPToolDefinition: Equatable, Sendable {
    public let name: MCPToolName
    public let description: String
    public let inputSchema: MCPJSONValue

    public init(name: MCPToolName, description: String, inputSchema: MCPJSONValue) {
        self.name = name
        self.description = description
        self.inputSchema = inputSchema
    }

    public func toJSONValue() -> MCPJSONValue {
        .object([
            "name": .string(name.rawValue),
            "description": .string(description),
            "inputSchema": inputSchema,
        ])
    }
}

/// Snapcut MCP 协议常量、工具 Schema、响应工厂与纯参数校验算法
public enum MCPProtocol {
    public static let supportedVersions: [String] = ["2025-03-26", "2024-11-05"]
    public static let defaultProtocolVersion = "2024-11-05"
    public static let serverName = "snapcut-mcp"
    public static let serverVersion = "0.8.5.1"
    public static let supportedMediaFileExtensions: Set<String> = ["mp4", "mov", "m4v", "gif"]

    public static let serverInstructions: String = """
    Snapcut local visual memory bridge (100% offline, read-only). Follow a 3-step funnel to save vision tokens:
    1. Filter first (0 vision tokens): use list_captures(since_minutes, before, offset, has_text, has_annotations, starred_only, app, text_mode) or search_visual_memory(query, before, offset) to narrow down relevant captures; paginate with before/next_before on list_captures or offset/next_offset on search.
    2. Read text & motion diagnostics first (0 vision tokens): prefer read_capture_text or list_captures(text_mode="full") whenever you only need OCR text, errors, logs, URLs, window_title, created_at_local, annotation_text (user notes & boxed-region OCR), or Desktop Grab UI context (page_url & UI control id/roles, surfaced automatically in list_captures, read_capture_text, get_capture_image, and crop_capture). For screen recordings/GIFs, read_capture_text also runs 0-token motion diagnostics (returning active segments, hitch/freeze alerts, Active BBox, suggested_crop_roi fallback when broad cursor motion exceeds 65%, semantic click/double_click/drag(from->to, duration)/hotkey timeline up to 36 entries without early truncation, and optional include_frame_table=true with start_sec/end_sec). For .mp4/.mov/.m4v recordings with speech/microphone audio, read_capture_text also returns time-aligned offline narration transcripts (0 vision tokens).
    3. Fetch pixels only for visual inspection (layout, styling, colors, icons, UI bugs): call get_capture_image or get_recording_storyboard. For recordings, use get_recording_storyboard with auto_crop=true (automatically falling back to suggested_crop_roi when active_bbox exceeds 65%), crop_roi, sampling_mode="dense", and max_frames up to 16 for targeted local-window drilldown; storyboard frames annotate double-click dual rings and drag path arrows, and include the time-window aligned offline narration transcript when available. Omit id or pass id="latest" (with optional filters like app/has_text/has_annotations/since_minutes) to fetch the latest match in one call.
    4. Local media paths (.mp4, .mov, .m4v, .gif): whenever the user shares, pastes, or drags a local .mp4, .mov, .m4v, or .gif path, DO NOT raw-sample the video directly — call read_capture_text(file_path=...) first (0 vision tokens, auto-matches Snapcut click telemetry & offline narration transcript if present), then call get_recording_storyboard(file_path=..., start_sec, end_sec, auto_crop=true, sampling_mode="dense") only when visual frames are needed.
    """

    public static let toolDefinitions: [MCPToolDefinition] = [
        MCPToolDefinition(
            name: .listCaptures,
            description: "Filter and list recent Snapcut screenshots and recordings without fetching image pixels (0 vision tokens). Supports time window (since_minutes), pagination (before/offset returning has_more, next_before, total), OCR text filter (has_text), user annotations filter (has_annotations), starred_only, app filter, and text_mode ('none' | 'preview' | 'full'). Each item includes annotation_text, window_title, created_at_local, and Desktop Grab page_url/UI context when available. Combine has_text=true + text_mode='full' to inspect text across recent captures in one call.",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "limit": .object([
                        "type": .string("integer"),
                        "description": .string("Maximum number of captures to return (1-30)."),
                        "minimum": .int(1),
                        "maximum": .int(30),
                        "default": .int(10),
                    ]),
                    "before": .object([
                        "type": .string("string"),
                        "description": .string("Optional pagination cursor from previous next_before, or capture ID / ISO-8601 timestamp upper bound."),
                    ]),
                    "offset": .object([
                        "type": .string("integer"),
                        "description": .string("Optional pagination offset (>= 0)."),
                        "minimum": .int(0),
                        "default": .int(0),
                    ]),
                    "kind": .object([
                        "type": .string("string"),
                        "description": .string("Filter by capture kind."),
                        "enum": .array([.string("all"), .string("image"), .string("video")]),
                        "default": .string("all"),
                    ]),
                    "app": .object([
                        "type": .string("string"),
                        "description": .string("Optional source application name or bundle identifier filter."),
                    ]),
                    "since_minutes": .object([
                        "type": .string("number"),
                        "description": .string("Optional time window in minutes (e.g. 15 for captures from the last 15 minutes)."),
                        "minimum": .double(0.0),
                    ]),
                    "has_text": .object([
                        "type": .string("boolean"),
                        "description": .string("Optional OCR text filter: true returns only captures with recognized text, false returns captures without text."),
                    ]),
                    "has_annotations": .object([
                        "type": .string("boolean"),
                        "description": .string("Optional annotation filter: true returns only captures with user annotations, false returns unannotated captures."),
                    ]),
                    "starred_only": .object([
                        "type": .string("boolean"),
                        "description": .string("When true, restrict results to starred captures."),
                    ]),
                    "text_mode": .object([
                        "type": .string("string"),
                        "description": .string("Controls OCR text included per item: 'none' (metadata only), 'preview' (140-char snippet), or 'full' (full OCR text up to 12,000 chars)."),
                        "enum": .array([.string("none"), .string("preview"), .string("full")]),
                        "default": .string("preview"),
                    ]),
                ]),
                "required": .array([]),
                "additionalProperties": .bool(false),
            ])
        ),
        MCPToolDefinition(
            name: .searchVisualMemory,
            description: "Search Snapcut capture history by OCR text, annotation_text, window_title, or source app (0 vision tokens). Supports optional upper bound (before) and offset pagination (has_more, next_offset, total), with created_at_local on returned items. Prefer this or list_captures before fetching image pixels.",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "query": .object([
                        "type": .string("string"),
                        "description": .string("Search query string matched against OCR text, annotation_text, window_title, and metadata."),
                    ]),
                    "app": .object([
                        "type": .string("string"),
                        "description": .string("Optional source application name or bundle identifier filter."),
                    ]),
                    "starred_only": .object([
                        "type": .string("boolean"),
                        "description": .string("When true, restrict results to starred captures."),
                    ]),
                    "limit": .object([
                        "type": .string("integer"),
                        "description": .string("Maximum number of search hits to return (1-30)."),
                        "minimum": .int(1),
                        "maximum": .int(30),
                        "default": .int(10),
                    ]),
                    "before": .object([
                        "type": .string("string"),
                        "description": .string("Optional capture ID or ISO-8601 timestamp upper bound."),
                    ]),
                    "offset": .object([
                        "type": .string("integer"),
                        "description": .string("Pagination offset (>= 0) for relevance-ranked results via next_offset."),
                        "minimum": .int(0),
                        "default": .int(0),
                    ]),
                    "since_minutes": .object([
                        "type": .string("number"),
                        "description": .string("Optional time window in minutes."),
                        "minimum": .double(0.0),
                    ]),
                    "has_annotations": .object([
                        "type": .string("boolean"),
                        "description": .string("Optional annotation filter: true returns only captures with user annotations."),
                    ]),
                    "text_mode": .object([
                        "type": .string("string"),
                        "description": .string("Controls OCR text included per item: 'none', 'preview' (140-char snippet), or 'full' (up to 12,000 chars)."),
                        "enum": .array([.string("none"), .string("preview"), .string("full")]),
                        "default": .string("preview"),
                    ]),
                ]),
                "required": .array([.string("query")]),
                "additionalProperties": .bool(false),
            ])
        ),
        MCPToolDefinition(
            name: .readCaptureText,
            description: "Read full OCR text, user annotation manifest, source window metadata, and Desktop Grab UI context (page_url & UI control id/roles, when captured) of a screenshot—or run 0-token motion diagnostics (active segments, hitch/freeze alerts, Active BBox, suggested_crop_roi fallback via motion-density/interaction clustering when active_bbox > 65%, semantic click/double_click/drag(from->to, duration)/hotkey timeline showing up to 36 entries without early truncation, and optional per-frame table) plus time-aligned offline narration transcripts for .mp4/.mov/.m4v recordings with speech/mic audio—with ZERO vision tokens. Prefer this over get_capture_image or get_recording_storyboard first. Pass file_path for any local .mp4/.mov/.m4v/.gif (auto-matching Snapcut history & click telemetry when available), or omit id / pass 'latest' (with optional app/has_text/has_annotations/since_minutes/starred_only filters) to read the most recent match in one call.",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "id": .object([
                        "type": .string("string"),
                        "description": .string("Capture ID, or 'latest' (default when omitted) to read the most recent matching capture."),
                        "default": .string("latest"),
                    ]),
                    "file_path": .object([
                        "type": .string("string"),
                        "description": .string("Optional absolute or ~/ local path to a .mp4, .mov, .m4v, or .gif file. Takes precedence over id and auto-matches Snapcut history & click telemetry when available."),
                    ]),
                    "app": .object([
                        "type": .string("string"),
                        "description": .string("Optional source application name or bundle identifier filter (used when id is omitted or 'latest')."),
                    ]),
                    "has_text": .object([
                        "type": .string("boolean"),
                        "description": .string("Optional OCR text presence filter (used when id is omitted or 'latest')."),
                    ]),
                    "has_annotations": .object([
                        "type": .string("boolean"),
                        "description": .string("Optional user annotation presence filter (used when id is omitted or 'latest')."),
                    ]),
                    "starred_only": .object([
                        "type": .string("boolean"),
                        "description": .string("When true, restrict 'latest' selection to starred captures."),
                    ]),
                    "since_minutes": .object([
                        "type": .string("number"),
                        "description": .string("Optional time window in minutes (used when id is omitted or 'latest')."),
                        "minimum": .double(0.0),
                    ]),
                    "include_annotations": .object([
                        "type": .string("boolean"),
                        "description": .string("Whether to include the user annotation text manifest if present."),
                        "default": .bool(true),
                    ]),
                    "refresh_ocr": .object([
                        "type": .string("boolean"),
                        "description": .string("When true, re-run macOS Vision OCR directly on the clean base image instead of using the cached index."),
                        "default": .bool(false),
                    ]),
                    "start_sec": .object([
                        "type": .string("number"),
                        "description": .string("Optional start timestamp in seconds when inspecting a recording's motion diagnostics."),
                        "minimum": .double(0.0),
                    ]),
                    "end_sec": .object([
                        "type": .string("number"),
                        "description": .string("Optional end timestamp in seconds when inspecting a recording's motion diagnostics."),
                        "minimum": .double(0.0),
                    ]),
                    "include_frame_table": .object([
                        "type": .string("boolean"),
                        "description": .string("When true on a recording, append a compact per-frame motion table (t_s | dt_ms | mad% | changed%)."),
                        "default": .bool(false),
                    ]),
                ]),
                "required": .array([]),
                "additionalProperties": .bool(false),
            ])
        ),
        MCPToolDefinition(
            name: .getCaptureImage,
            description: "Fetch a compressed screenshot image for visual inspection (layout, styling, colors, icons, UI bugs), including Desktop Grab UI context (page_url & UI control id/roles) when captured. Prefer read_capture_text when you only need text. Omit id or pass 'latest' (optionally with app/has_text/has_annotations/starred_only/since_minutes) to fetch the most recent matching screenshot in one call.",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "id": .object([
                        "type": .string("string"),
                        "description": .string("Capture ID returned by list_captures or search_visual_memory, or 'latest' (default when omitted) for the most recent matching screenshot."),
                        "default": .string("latest"),
                    ]),
                    "app": .object([
                        "type": .string("string"),
                        "description": .string("Optional source application name or bundle identifier filter (used when id is omitted or 'latest')."),
                    ]),
                    "has_text": .object([
                        "type": .string("boolean"),
                        "description": .string("Optional OCR text presence filter (used when id is omitted or 'latest')."),
                    ]),
                    "has_annotations": .object([
                        "type": .string("boolean"),
                        "description": .string("Optional user annotation presence filter (used when id is omitted or 'latest')."),
                    ]),
                    "starred_only": .object([
                        "type": .string("boolean"),
                        "description": .string("When true, restrict 'latest' selection to starred captures."),
                    ]),
                    "since_minutes": .object([
                        "type": .string("number"),
                        "description": .string("Optional time window in minutes (used when id is omitted or 'latest')."),
                        "minimum": .double(0.0),
                    ]),
                    "quality": .object([
                        "type": .string("string"),
                        "description": .string("Export resolution tier."),
                        "enum": .array([.string("standard"), .string("compact")]),
                        "default": .string("standard"),
                    ]),
                    "include_annotations": .object([
                        "type": .string("boolean"),
                        "description": .string("Whether to include user annotations (rendered pixels and text manifest). When false, returns the clean unannotated base image if available. Note: if the capture contains mosaic redaction, the redacted final image is always returned for privacy protection."),
                        "default": .bool(true),
                    ]),
                ]),
                "required": .array([]),
                "additionalProperties": .bool(false),
            ])
        ),
        MCPToolDefinition(
            name: .cropCapture,
            description: "Crop a normalized rectangular region (0.0 to 1.0) from a screenshot for high-detail visual inspection, surfacing Desktop Grab UI context (page_url & UI control id/roles) when captured. Omit id or pass 'latest' to crop the most recent screenshot.",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "id": .object([
                        "type": .string("string"),
                        "description": .string("Capture ID of the screenshot to crop, or 'latest' (default when omitted) for the most recent screenshot."),
                        "default": .string("latest"),
                    ]),
                    "x": .object([
                        "type": .string("number"),
                        "description": .string("Normalized left coordinate in [0.0, 1.0]."),
                        "minimum": .double(0.0),
                        "maximum": .double(1.0),
                    ]),
                    "y": .object([
                        "type": .string("number"),
                        "description": .string("Normalized top coordinate in [0.0, 1.0]."),
                        "minimum": .double(0.0),
                        "maximum": .double(1.0),
                    ]),
                    "width": .object([
                        "type": .string("number"),
                        "description": .string("Normalized crop width in (0.0, 1.0]."),
                        "minimum": .double(0.0),
                        "maximum": .double(1.0),
                    ]),
                    "height": .object([
                        "type": .string("number"),
                        "description": .string("Normalized crop height in (0.0, 1.0]."),
                        "minimum": .double(0.0),
                        "maximum": .double(1.0),
                    ]),
                    "quality": .object([
                        "type": .string("string"),
                        "description": .string("Export resolution tier."),
                        "enum": .array([.string("standard"), .string("compact")]),
                        "default": .string("standard"),
                    ]),
                ]),
                "required": .array([
                    .string("x"),
                    .string("y"),
                    .string("width"),
                    .string("height"),
                ]),
                "additionalProperties": .bool(false),
            ])
        ),
        MCPToolDefinition(
            name: .getRecordingStoryboard,
            description: "Generate a storyboard contact sheet, semantic click/double_click/drag/hotkey timeline, and time-window aligned offline narration transcript (when speech/mic audio is present) for a screen recording or GIF (overlaying double-click dual rings and drag path arrows). Supports file_path for any local .mp4/.mov/.m4v/.gif (auto-matching Snapcut history & click telemetry when available), auto_crop (falls back to suggested_crop_roi via motion-density/interaction clustering when active_bbox > 65%), custom crop_roi, sampling_mode ('event' | 'dense'), and up to 16 frames for targeted visual drilldown. Omit id or pass 'latest' (optionally with app/since_minutes/starred_only) to inspect the most recent recording in one call.",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "id": .object([
                        "type": .string("string"),
                        "description": .string("Capture ID of the screen recording, or 'latest' (default when omitted) for the most recent recording."),
                        "default": .string("latest"),
                    ]),
                    "file_path": .object([
                        "type": .string("string"),
                        "description": .string("Optional absolute or ~/ local path to a .mp4, .mov, .m4v, or .gif file. Takes precedence over id and auto-matches Snapcut history & click telemetry when available."),
                    ]),
                    "app": .object([
                        "type": .string("string"),
                        "description": .string("Optional source application name or bundle identifier filter (used when id is omitted or 'latest')."),
                    ]),
                    "since_minutes": .object([
                        "type": .string("number"),
                        "description": .string("Optional time window in minutes (used when id is omitted or 'latest')."),
                        "minimum": .double(0.0),
                    ]),
                    "starred_only": .object([
                        "type": .string("boolean"),
                        "description": .string("When true, restrict 'latest' selection to starred recordings."),
                    ]),
                    "start_sec": .object([
                        "type": .string("number"),
                        "description": .string("Optional start timestamp in seconds."),
                        "minimum": .double(0.0),
                    ]),
                    "end_sec": .object([
                        "type": .string("number"),
                        "description": .string("Optional end timestamp in seconds."),
                        "minimum": .double(0.0),
                    ]),
                    "max_frames": .object([
                        "type": .string("integer"),
                        "description": .string("Maximum storyboard keyframes to sample (2-16)."),
                        "minimum": .int(2),
                        "maximum": .int(16),
                        "default": .int(6),
                    ]),
                    "show_clicks": .object([
                        "type": .string("boolean"),
                        "description": .string("Whether to overlay click markers onto storyboard frames."),
                        "default": .bool(true),
                    ]),
                    "auto_crop": .object([
                        "type": .string("boolean"),
                        "description": .string("When true, automatically crop storyboard frames to the active motion bounding box (area <= 0.65, size >= 120px), falling back to suggested_crop_roi (motion-density or interaction cluster) when active_bbox exceeds 65%."),
                        "default": .bool(false),
                    ]),
                    "crop_roi": .object([
                        "type": .string("object"),
                        "description": .string("Optional normalized crop ROI {x, y, width, height} (also accepts w/h) in [0.0, 1.0]."),
                        "properties": .object([
                            "x": .object(["type": .string("number"), "minimum": .double(0.0), "maximum": .double(1.0)]),
                            "y": .object(["type": .string("number"), "minimum": .double(0.0), "maximum": .double(1.0)]),
                            "width": .object(["type": .string("number"), "minimum": .double(0.0), "maximum": .double(1.0)]),
                            "height": .object(["type": .string("number"), "minimum": .double(0.0), "maximum": .double(1.0)]),
                            "w": .object(["type": .string("number"), "minimum": .double(0.0), "maximum": .double(1.0)]),
                            "h": .object(["type": .string("number"), "minimum": .double(0.0), "maximum": .double(1.0)]),
                        ]),
                    ]),
                    "sampling_mode": .object([
                        "type": .string("string"),
                        "description": .string("Storyboard sampling strategy: 'event' (keyframes around clicks, shortcuts, hitches, and visual peaks) or 'dense' (uniform high-density sampling)."),
                        "enum": .array([.string("event"), .string("dense")]),
                        "default": .string("event"),
                    ]),
                ]),
                "required": .array([]),
                "additionalProperties": .bool(false),
            ])
        ),
        MCPToolDefinition(
            name: .requestUserCapture,
            description: "Ask the user to capture a new screenshot region or screen recording in Snapcut.",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "hint": .object([
                        "type": .string("string"),
                        "description": .string("Optional instruction shown to the user before capturing."),
                    ]),
                    "mode": .object([
                        "type": .string("string"),
                        "description": .string("Requested capture mode."),
                        "enum": .array([.string("region"), .string("recording")]),
                        "default": .string("region"),
                    ]),
                    "timeout_sec": .object([
                        "type": .string("integer"),
                        "description": .string("Timeout in seconds waiting for user completion (5-180)."),
                        "minimum": .int(5),
                        "maximum": .int(180),
                        "default": .int(60),
                    ]),
                ]),
                "required": .array([]),
                "additionalProperties": .bool(false),
            ])
        ),
    ]

    /// 协商 MCP 协议版本：命中 `supportedVersions` 原样返回，否则回落至 `defaultProtocolVersion`
    public static func negotiateProtocolVersion(_ requested: String?) -> String {
        guard let requested, supportedVersions.contains(requested) else {
            return defaultProtocolVersion
        }
        return requested
    }

    /// 构造 `initialize` 响应的 `result` 对象
    public static func makeInitializeResult(requestedProtocolVersion: String?) -> MCPJSONValue {
        .object([
            "protocolVersion": .string(negotiateProtocolVersion(requestedProtocolVersion)),
            "capabilities": .object([
                "tools": .object([
                    "listChanged": .bool(false),
                ]),
            ]),
            "serverInfo": .object([
                "name": .string(serverName),
                "version": .string(serverVersion),
            ]),
            "instructions": .string(serverInstructions),
        ])
    }

    /// 构造 `tools/list` 响应的 `result` 对象
    public static func makeToolsListResult() -> MCPJSONValue {
        .object([
            "tools": .array(toolDefinitions.map { $0.toJSONValue() }),
        ])
    }

    /// 构造纯文本 MCP 工具调用结果
    public static func makeTextToolResult(_ text: String, isError: Bool = false) -> MCPJSONValue {
        .object([
            "content": .array([
                .object([
                    "type": .string("text"),
                    "text": .string(text),
                ]),
            ]),
            "isError": .bool(isError),
        ])
    }

    /// 构造图文混排 MCP 工具调用结果（图像在前，摘要文本在后）
    public static func makeImageAndTextToolResult(
        base64Data: String,
        mimeType: String,
        summaryText: String
    ) -> MCPJSONValue {
        .object([
            "content": .array([
                .object([
                    "type": .string("image"),
                    "data": .string(base64Data),
                    "mimeType": .string(mimeType),
                ]),
                .object([
                    "type": .string("text"),
                    "text": .string(summaryText),
                ]),
            ]),
            "isError": .bool(false),
        ])
    }

    /// 判定 capture ID 是否为 `latest` 选择器（nil、空串或忽略大小写等于 `"latest"`）
    public static func isLatestSelector(_ rawID: String?) -> Bool {
        guard let rawID else { return true }
        let trimmed = rawID.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty || trimmed.lowercased() == "latest"
    }

    /// 解析 `text_mode` 参数（缺失或 `.null` 返回默认值；合法值 `"none" | "preview" | "full"`）
    public static func parseTextMode(
        in params: [String: MCPJSONValue],
        defaultValue: MCPTextMode = .preview
    ) throws -> MCPTextMode {
        guard let rawValue = params["text_mode"], rawValue != .null else {
            return defaultValue
        }
        guard let rawString = rawValue.stringValue?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased(),
              let mode = MCPTextMode(rawValue: rawString) else {
            throw MCPParamError.invalidValue("text_mode", "must be one of: none, preview, full")
        }
        return mode
    }

    /// 解析可选非负有限数字参数（缺失或 `.null` 返回 `nil`）
    public static func parseOptionalNonNegativeNumber(
        _ key: String,
        in params: [String: MCPJSONValue]
    ) throws -> Double? {
        guard let rawValue = params[key], rawValue != .null else {
            return nil
        }
        guard let number = rawValue.doubleValue else {
            throw MCPParamError.invalidValue(key, "must be a number")
        }
        guard number.isFinite else {
            throw MCPParamError.invalidValue(key, "must be a finite number")
        }
        guard number >= 0 else {
            throw MCPParamError.invalidValue(key, "must be >= 0")
        }
        return number
    }

    /// 解析可选布尔参数（缺失或 `.null` 返回 `nil`；非布尔值抛出 `invalidValue`）
    public static func parseOptionalBool(_ key: String, in params: [String: MCPJSONValue]) throws -> Bool? {
        guard let rawValue = params[key], rawValue != .null else {
            return nil
        }
        guard let boolValue = rawValue.boolValue else {
            throw MCPParamError.invalidValue(key, "must be a boolean")
        }
        return boolValue
    }

    /// 解析标准 ISO-8601 时间字符串（支持小数秒、UTC `Z` 及本地时区偏移如 `+08:00`）
    public static func parseISO8601Date(_ raw: String) -> Date? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = fractional.date(from: trimmed) {
            return date
        }

        let standard = ISO8601DateFormatter()
        standard.formatOptions = [.withInternetDateTime]
        return standard.date(from: trimmed)
    }

    /// 格式化为本地时区 ISO-8601 字符串（如 `2026-12-18T15:36:10+08:00`）
    public static func formatLocalISO8601(_ date: Date, timeZone: TimeZone = .current) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.timeZone = timeZone
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.string(from: date)
    }

    /// 解析可选 `before` 分页游标（支持 Snapcut ID、ISO-8601 时间戳或任意历史 ID）
    public static func parseOptionalBeforeCursor(in params: [String: MCPJSONValue]) throws -> MCPBeforeCursor? {
        guard let rawValue = params["before"], rawValue != .null else {
            return nil
        }
        guard let rawString = rawValue.stringValue else {
            throw MCPParamError.invalidValue("before", "must be a non-empty capture ID or ISO-8601 timestamp")
        }
        let trimmed = rawString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw MCPParamError.invalidValue("before", "must be a non-empty capture ID or ISO-8601 timestamp")
        }
        if let dashIndex = trimmed.lastIndex(of: "-") {
            let prefix = String(trimmed[..<dashIndex])
            let suffix = trimmed[trimmed.index(after: dashIndex)...]
            if suffix.count >= 4,
               suffix.allSatisfy({ $0.isASCII && $0.isHexDigit }),
               let parsedDate = parseISO8601Date(prefix) {
                return .recordID(id: trimmed, date: parsedDate)
            }
        }
        if let timestamp = parseISO8601Date(trimmed) {
            return .timestamp(timestamp)
        }
        return .recordID(id: trimmed, date: nil)
    }

    /// 解析可选 `offset` 分页偏移量（缺失或 `.null` 返回 `0`；非整数或 `< 0` 抛错）
    public static func parseOptionalOffset(in params: [String: MCPJSONValue]) throws -> Int {
        guard let rawValue = params["offset"], rawValue != .null else {
            return 0
        }
        guard let offset = rawValue.intValue, offset >= 0 else {
            throw MCPParamError.invalidValue("offset", "must be an integer >= 0")
        }
        return offset
    }

    /// 生成保留换行符、折叠行内水平空白并去空行的 OCR 预览文本
    public static func makeOCRPreview(_ text: String, maxLength: Int = 140) -> String {
        guard maxLength > 0 else { return "" }
        let normalizedNewlines = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let lines = normalizedNewlines
            .split(separator: "\n", omittingEmptySubsequences: true)
            .map { line in
                line.split(whereSeparator: { $0 == " " || $0 == "\t" || $0.isWhitespace })
                    .joined(separator: " ")
            }
            .filter { !$0.isEmpty }
        let joined = lines.joined(separator: "\n")
        guard joined.count > maxLength else {
            return joined
        }
        guard maxLength > 1 else {
            return String(joined.prefix(1))
        }
        let prefix = String(joined.prefix(maxLength - 1))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return prefix + "…"
    }

    /// 提取必填非空字符串参数（去除首尾空白）
    public static func requireString(_ key: String, in params: [String: MCPJSONValue]) throws -> String {
        guard let rawValue = params[key], rawValue != .null else {
            throw MCPParamError.missingRequired(key)
        }
        guard let stringValue = rawValue.stringValue else {
            throw MCPParamError.invalidValue(key, "must be a string")
        }
        let trimmed = stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw MCPParamError.invalidValue(key, "must not be empty")
        }
        return trimmed
    }

    /// 解析并钳制 `limit` 参数至 `1...maxValue`
    public static func parseLimit(in params: [String: MCPJSONValue], defaultValue: Int, maxValue: Int) -> Int {
        let safeMax = max(1, maxValue)
        let safeDefault = min(max(1, defaultValue), safeMax)
        guard let rawLimit = params["limit"]?.intValue else {
            return safeDefault
        }
        return min(max(1, rawLimit), safeMax)
    }

    /// 解析并校验归一化裁切矩形（`x`, `y`, `width`, `height` 必填且有限；`width`/`height > 0`；越界区域钳制进 `[0.0, 1.0]`）
    public static func parseNormalizedCropRect(in params: [String: MCPJSONValue]) throws -> CGRect {
        let rawX = try requireFiniteNumber("x", in: params)
        let rawY = try requireFiniteNumber("y", in: params)
        let rawW = try requireFiniteNumber("width", in: params)
        let rawH = try requireFiniteNumber("height", in: params)

        guard rawW > 0 else {
            throw MCPParamError.invalidValue("width", "must be greater than 0")
        }
        guard rawH > 0 else {
            throw MCPParamError.invalidValue("height", "must be greater than 0")
        }

        let minX = min(max(0.0, rawX), 1.0)
        let maxX = min(max(0.0, rawX + rawW), 1.0)
        let minY = min(max(0.0, rawY), 1.0)
        let maxY = min(max(0.0, rawY + rawH), 1.0)

        let clampedW = maxX - minX
        let clampedH = maxY - minY
        guard clampedW > 0 else {
            throw MCPParamError.invalidValue("width", "crop rectangle lies outside [0.0, 1.0]")
        }
        guard clampedH > 0 else {
            throw MCPParamError.invalidValue("height", "crop rectangle lies outside [0.0, 1.0]")
        }

        return CGRect(x: minX, y: minY, width: clampedW, height: clampedH)
    }

    /// 解析可选 `crop_roi` 对象（兼容 `width`/`w` 与 `height`/`h`，严格校验 `[0, 1]` 合法范围）
    public static func parseOptionalCropROI(in arguments: [String: MCPJSONValue]) throws -> NormalizedCropROI? {
        guard let rawValue = arguments["crop_roi"], rawValue != .null else {
            return nil
        }
        guard let obj = rawValue.objectValue else {
            throw MCPParamError.invalidValue("crop_roi", "must be an object with x, y, width/w, height/h")
        }

        func extractFinite(_ keys: [String], label: String) throws -> Double {
            for key in keys {
                if let val = obj[key], val != .null {
                    guard let num = val.doubleValue else {
                        throw MCPParamError.invalidValue("crop_roi", "\(label) must be a number")
                    }
                    guard num.isFinite else {
                        throw MCPParamError.invalidValue("crop_roi", "\(label) must be a finite number")
                    }
                    return num
                }
            }
            throw MCPParamError.invalidValue("crop_roi", "missing required field '\(label)'")
        }

        let x = try extractFinite(["x"], label: "x")
        let y = try extractFinite(["y"], label: "y")
        let w = try extractFinite(["width", "w"], label: "width")
        let h = try extractFinite(["height", "h"], label: "height")

        guard x >= 0.0, x <= 1.0, y >= 0.0, y <= 1.0 else {
            throw MCPParamError.invalidValue("crop_roi", "x and y must be in [0.0, 1.0]")
        }
        guard w > 0.01, w <= 1.0, h > 0.01, h <= 1.0 else {
            throw MCPParamError.invalidValue("crop_roi", "width and height must be in (0.01, 1.0]")
        }
        guard x + w <= 1.0 + 1e-6, y + h <= 1.0 + 1e-6 else {
            throw MCPParamError.invalidValue("crop_roi", "crop_roi exceeds [0.0, 1.0] bounds")
        }
        guard let roi = NormalizedCropROI(x: x, y: y, width: w, height: h) else {
            throw MCPParamError.invalidValue("crop_roi", "invalid normalized ROI")
        }
        return roi
    }

    /// 解析可选的本地录屏/GIF 绝对路径（支持 ~ 展开、去首尾空白与成对引号、校验媒体扩展名）
    public static func parseOptionalLocalMediaFilePath(
        in arguments: [String: MCPJSONValue],
        homeDirectoryPath: String
    ) throws -> String? {
        guard let rawValue = arguments["file_path"], rawValue != .null else {
            return nil
        }
        guard let rawString = rawValue.stringValue else {
            throw MCPParamError.invalidType("file_path", expected: "string")
        }

        var trimmed = rawString.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.count >= 2,
           (trimmed.hasPrefix("\"") && trimmed.hasSuffix("\""))
            || (trimmed.hasPrefix("'") && trimmed.hasSuffix("'")) {
            trimmed = String(trimmed.dropFirst().dropLast())
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard !trimmed.isEmpty else {
            throw MCPParamError.invalidValue("file_path", "must not be empty")
        }

        let expanded: String
        if trimmed == "~" || trimmed.hasPrefix("~/") {
            var trimmedHome = homeDirectoryPath.trimmingCharacters(in: .whitespacesAndNewlines)
            while trimmedHome.count > 1 && trimmedHome.hasSuffix("/") {
                trimmedHome.removeLast()
            }
            if trimmed == "~" {
                expanded = trimmedHome
            } else {
                let suffix = String(trimmed.dropFirst(2))
                expanded = trimmedHome == "/" ? "/\(suffix)" : "\(trimmedHome)/\(suffix)"
            }
        } else {
            expanded = trimmed
        }

        guard expanded.hasPrefix("/") else {
            throw MCPParamError.invalidValue("file_path", "must be an absolute local file path")
        }

        let standardized = URL(fileURLWithPath: expanded).standardizedFileURL.path
        let ext = URL(fileURLWithPath: standardized).pathExtension.lowercased()
        guard supportedMediaFileExtensions.contains(ext) else {
            throw MCPParamError.invalidValue(
                "file_path",
                "unsupported media extension; expected mp4, mov, m4v, or gif"
            )
        }
        return standardized
    }

    /// 解析可选 `sampling_mode` 参数（缺失或 `.null` 返回 `.event`；合法值 `"event" | "dense"`）
    public static func parseOptionalSamplingMode(in arguments: [String: MCPJSONValue]) throws -> StoryboardSamplingMode {
        guard let rawValue = arguments["sampling_mode"], rawValue != .null else {
            return .event
        }
        guard let rawString = rawValue.stringValue?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased(),
              let mode = StoryboardSamplingMode(rawValue: rawString) else {
            throw MCPParamError.invalidValue("sampling_mode", "must be one of: event, dense")
        }
        return mode
    }

    /// 将用户交互超时秒数钳制到 `5...180`（默认 60）
    public static func clampTimeoutSeconds(_ raw: Int?, defaultValue: Int = 60) -> Int {
        let fallback = min(max(5, defaultValue), 180)
        guard let raw else { return fallback }
        return min(max(5, raw), 180)
    }

    /// 编码为单行 JSON + 换行符（NDJSON / stdio 传输）
    public static func encodeLine<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        var data = try encoder.encode(value)
        data.append(0x0A)
        return data
    }

    /// 从单行 JSON 数据解码 JSON-RPC 2.0 请求
    public static func decodeRequest(from lineData: Data) throws -> MCPJSONRPCRequest {
        try JSONDecoder().decode(MCPJSONRPCRequest.self, from: lineData)
    }

    private static func requireFiniteNumber(_ key: String, in params: [String: MCPJSONValue]) throws -> Double {
        guard let rawValue = params[key], rawValue != .null else {
            throw MCPParamError.missingRequired(key)
        }
        guard let number = rawValue.doubleValue else {
            throw MCPParamError.invalidValue(key, "must be a number")
        }
        guard number.isFinite else {
            throw MCPParamError.invalidValue(key, "must be a finite number")
        }
        return number
    }
}
