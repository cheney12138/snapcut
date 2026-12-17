import CoreGraphics
import Foundation

/// Snapcut MCP 对外暴露的工具名称枚举
public enum MCPToolName: String, CaseIterable, Codable, Sendable {
    case listCaptures = "list_captures"
    case searchVisualMemory = "search_visual_memory"
    case getCaptureImage = "get_capture_image"
    case cropCapture = "crop_capture"
    case getRecordingStoryboard = "get_recording_storyboard"
    case requestUserCapture = "request_user_capture"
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
    case invalidValue(String, String)

    public var description: String {
        switch self {
        case .missingRequired(let key):
            return "Missing required parameter: \(key)"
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
    public static let serverVersion = "0.8.0"

    public static let toolDefinitions: [MCPToolDefinition] = [
        MCPToolDefinition(
            name: .listCaptures,
            description: "List recent screenshots and screen recordings stored in Snapcut visual memory.",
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
                ]),
                "required": .array([]),
                "additionalProperties": .bool(false),
            ])
        ),
        MCPToolDefinition(
            name: .searchVisualMemory,
            description: "Search Snapcut capture history by OCR text, title, or source app.",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "query": .object([
                        "type": .string("string"),
                        "description": .string("Search query string matched against OCR text, title, and metadata."),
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
                ]),
                "required": .array([.string("query")]),
                "additionalProperties": .bool(false),
            ])
        ),
        MCPToolDefinition(
            name: .getCaptureImage,
            description: "Retrieve a screenshot image from Snapcut by capture ID.",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "id": .object([
                        "type": .string("string"),
                        "description": .string("Capture ID returned by list_captures or search_visual_memory."),
                    ]),
                    "quality": .object([
                        "type": .string("string"),
                        "description": .string("Export resolution tier."),
                        "enum": .array([.string("standard"), .string("compact")]),
                        "default": .string("standard"),
                    ]),
                    "include_annotations": .object([
                        "type": .string("boolean"),
                        "description": .string("Whether to include user annotations (rendered pixels and text manifest). When false, returns the clean unannotated base image if available."),
                        "default": .bool(true),
                    ]),
                ]),
                "required": .array([.string("id")]),
                "additionalProperties": .bool(false),
            ])
        ),
        MCPToolDefinition(
            name: .cropCapture,
            description: "Crop a normalized rectangular region (0.0 to 1.0) from an existing screenshot capture.",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "id": .object([
                        "type": .string("string"),
                        "description": .string("Capture ID of the screenshot to crop."),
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
                    .string("id"),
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
            description: "Generate a storyboard contact sheet and timeline summary for a screen recording.",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "id": .object([
                        "type": .string("string"),
                        "description": .string("Capture ID of the screen recording."),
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
                        "description": .string("Maximum storyboard keyframes to sample (2-8)."),
                        "minimum": .int(2),
                        "maximum": .int(8),
                        "default": .int(6),
                    ]),
                    "show_clicks": .object([
                        "type": .string("boolean"),
                        "description": .string("Whether to overlay click markers onto storyboard frames."),
                        "default": .bool(true),
                    ]),
                ]),
                "required": .array([.string("id")]),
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
