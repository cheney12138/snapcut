import CoreGraphics
import Foundation

/// Snapcut MCP 协议核心领域模型纯 Core 验证入口。
/// 由 `scripts/test-mcp-protocol.sh` 在 Release (-O) + Debug (-Onone) 双口径下以 Swift 6 编译运行。
@main
struct TestMCPProtocolMain {
    static func main() {
        do {
            try test1JSONValueRoundTripAndBoolPreservation()
            try test2JSONRPCRequestAndResponseCodable()
            try test3InitializeVersionNegotiation()
            try test4ToolsListSchemaCompleteness()
            try test5ParseNormalizedCropRectAndRequireString()
            try test6ParseLimitClampTimeoutAndIPCRoundTrip()
            try test7LatestSelectorTextModeAndOptionalFilterParsers()
            try test8PaginationCursorsLocalISOAndOCRPreview()
            try test9LocalMediaFilePathSchemaAndParser()
            print("[TestMCPProtocol] ALL PASS ✅")
        } catch {
            print("[TestMCPProtocol] FAILED ❌: \(error)")
            exit(1)
        }
    }

    // MARK: - 场景 1：MCPJSONValue 全类型往返与 Bool 优先保护

    static func test1JSONValueRoundTripAndBoolPreservation() throws {
        print("[TestMCPProtocol] 场景1: MCPJSONValue 全类型往返与 Bool 保真")

        let payload: MCPJSONValue = .object([
            "null_v": .null,
            "bool_t": .bool(true),
            "bool_f": .bool(false),
            "int_0": .int(0),
            "int_1": .int(1),
            "int_neg": .int(-42),
            "double_v": .double(3.25),
            "str_v": .string("snapcut/mcp"),
            "arr_v": .array([.bool(true), .int(1), .double(2.5), .string("ok"), .null]),
            "nested": .object(["k": .bool(false), "n": .int(7)]),
        ])

        let data = try MCPProtocol.encodeLine(payload)
        try expectTrue(data.last == 0x0A, "encodeLine 末尾应带换行符")
        let lineString = String(decoding: data.dropLast(), as: UTF8.self)
        try expectTrue(!lineString.contains("\n"), "encodeLine 正文不能包含内部换行")

        let decoded = try JSONDecoder().decode(MCPJSONValue.self, from: data)
        try expectEqual(decoded, payload, "MCPJSONValue 全类型往返应完全一致")

        let obj = try unwrap(decoded.objectValue, "decoded 应为 object")
        try expectOptionalEqual(obj["bool_t"]?.boolValue, true, "bool_t 保持 .bool(true)")
        try expectOptionalEqual(obj["bool_t"]?.intValue, nil, "bool_t 绝不退化为 int(1)")
        try expectOptionalEqual(obj["bool_f"]?.boolValue, false, "bool_f 保持 .bool(false)")
        try expectOptionalEqual(obj["bool_f"]?.intValue, nil, "bool_f 绝不退化为 int(0)")
        try expectOptionalEqual(obj["int_1"]?.intValue, 1, "int_1 保持 .int(1)")
        try expectOptionalEqual(obj["int_1"]?.boolValue, nil, "int_1 绝不误解为 bool(true)")
        try expectOptionalEqual(obj["int_1"]?.doubleValue, 1.0, ".int 兼容 doubleValue")
        try expectOptionalEqual(MCPJSONValue.double(8.0).intValue, 8, "整数 .double 兼容 intValue")
        try expectOptionalEqual(MCPJSONValue.double(8.5).intValue, nil, "非整数 .double 的 intValue 为 nil")
        try expectOptionalEqual(MCPJSONValue.double(1e30).intValue, nil, "越界 .double 的 intValue 安全返回 nil")
        try expectOptionalEqual(obj["str_v"]?.stringValue, "snapcut/mcp", "stringValue 提取正确")
        try expectEqual(obj["arr_v"]?.arrayValue?.count, 5, "arrayValue 长度正确")
        try expectEqual(obj["null_v"], .null, "null 值往返一致")
    }

    // MARK: - 场景 2：MCPJSONRPCRequest / MCPJSONRPCResponse 编解码

    static func test2JSONRPCRequestAndResponseCodable() throws {
        print("[TestMCPProtocol] 场景2: JSON-RPC 2.0 请求与响应编解码")

        // int id 请求
        let intReqJSON = #"{"jsonrpc":"2.0","id":7,"method":"tools/call","params":{"name":"list_captures","arguments":{"limit":5}}}"#
        let intReq = try MCPProtocol.decodeRequest(from: Data((intReqJSON + "\n").utf8))
        try expectEqual(intReq.jsonrpc, "2.0", "jsonrpc 版本")
        try expectOptionalEqual(intReq.id, .int(7), "int id 解码")
        try expectEqual(intReq.method, "tools/call", "method 解码")
        try expectOptionalEqual(intReq.params?["name"]?.stringValue, "list_captures", "params.name 解码")

        // string id 请求
        let strReqJSON = #"{"jsonrpc":"2.0","id":"req-abc-123","method":"initialize","params":{"protocolVersion":"2025-03-26"}}"#
        let strReq = try MCPProtocol.decodeRequest(from: Data(strReqJSON.utf8))
        try expectOptionalEqual(strReq.id, .string("req-abc-123"), "string id 解码")

        // notification 无 id
        let notifJSON = #"{"jsonrpc":"2.0","method":"notifications/initialized"}"#
        let notifReq = try MCPProtocol.decodeRequest(from: Data(notifJSON.utf8))
        try expectOptionalEqual(notifReq.id, nil, "notification 无 id")
        try expectTrue(notifReq.params == nil, "notification 无 params")

        // 编码后再解码（notification）
        let encodedNotif = try MCPProtocol.encodeLine(MCPJSONRPCRequest(method: "notifications/cancelled"))
        let decodedNotif = try MCPProtocol.decodeRequest(from: encodedNotif)
        try expectOptionalEqual(decodedNotif.id, nil, "编码 notification 往返 id 为 nil")

        // 成功响应：仅含 result，绝不含 error
        let okResp = MCPJSONRPCResponse(
            id: .int(7),
            result: MCPProtocol.makeTextToolResult("done")
        )
        let okData = try MCPProtocol.encodeLine(okResp)
        let okRaw = try unwrap(
            JSONSerialization.jsonObject(with: okData) as? [String: Any],
            "成功响应 JSON 对象"
        )
        try expectTrue(okRaw["result"] != nil, "成功响应必须包含 result")
        try expectTrue(okRaw["error"] == nil, "成功响应绝不能包含 error 键")
        let decodedOkResp = try JSONDecoder().decode(MCPJSONRPCResponse.self, from: okData)
        try expectEqual(decodedOkResp, okResp, "成功响应 Codable 往返一致")

        // 错误响应：仅含 error，绝不含 result；id 为 nil 时必须编码为 null
        let errResp = MCPJSONRPCResponse(
            id: nil,
            error: MCPJSONRPCError(code: MCPJSONRPCError.parseError, message: "Parse error")
        )
        let errData = try MCPProtocol.encodeLine(errResp)
        let errRaw = try unwrap(
            JSONSerialization.jsonObject(with: errData) as? [String: Any],
            "错误响应 JSON 对象"
        )
        try expectTrue(errRaw["error"] != nil, "错误响应必须包含 error")
        try expectTrue(errRaw["result"] == nil, "错误响应绝不能包含 result 键")
        try expectTrue(errRaw["id"] is NSNull, "无 id 错误响应 id 必须编码为 JSON null")
        let decodedErrResp = try JSONDecoder().decode(MCPJSONRPCResponse.self, from: errData)
        try expectEqual(decodedErrResp, errResp, "错误响应 Codable 往返一致")

        // 常量错误码核对
        try expectEqual(MCPJSONRPCError.parseError, -32700, "parseError")
        try expectEqual(MCPJSONRPCError.invalidRequest, -32600, "invalidRequest")
        try expectEqual(MCPJSONRPCError.methodNotFound, -32601, "methodNotFound")
        try expectEqual(MCPJSONRPCError.invalidParams, -32602, "invalidParams")
        try expectEqual(MCPJSONRPCError.internalError, -32603, "internalError")
    }

    // MARK: - 场景 3：initialize 版本协商

    static func test3InitializeVersionNegotiation() throws {
        print("[TestMCPProtocol] 场景3: initialize 协议版本协商")

        try expectEqual(
            MCPProtocol.negotiateProtocolVersion("2025-03-26"),
            "2025-03-26",
            "命中 2025-03-26"
        )
        try expectEqual(
            MCPProtocol.negotiateProtocolVersion("2024-11-05"),
            "2024-11-05",
            "命中 2024-11-05"
        )
        try expectEqual(
            MCPProtocol.negotiateProtocolVersion("2099-01-01"),
            "2024-11-05",
            "未知版本回落 defaultProtocolVersion"
        )
        try expectEqual(
            MCPProtocol.negotiateProtocolVersion(nil),
            "2024-11-05",
            "nil 版本回落 defaultProtocolVersion"
        )

        let initResult = MCPProtocol.makeInitializeResult(requestedProtocolVersion: "2025-03-26")
        let obj = try unwrap(initResult.objectValue, "initialize result 应为 object")
        try expectOptionalEqual(obj["protocolVersion"]?.stringValue, "2025-03-26", "negotiated protocolVersion")
        let serverInfo = try unwrap(obj["serverInfo"]?.objectValue, "serverInfo")
        try expectOptionalEqual(serverInfo["name"]?.stringValue, "snapcut-mcp", "serverInfo.name")
        try expectOptionalEqual(serverInfo["version"]?.stringValue, "0.8.4.1", "serverInfo.version")
        try expectTrue(obj["capabilities"]?.objectValue?["tools"] != nil, "capabilities.tools 存在")

        let instructions = try unwrap(obj["instructions"]?.stringValue, "initialize.instructions")
        try expectTrue(instructions.contains("0 vision tokens"), "instructions 包含 0 vision tokens 漏斗原则")
        try expectTrue(instructions.contains("list_captures"), "instructions 引导先用 list_captures 过滤")
        try expectTrue(instructions.contains("read_capture_text"), "instructions 引导优先 read_capture_text")
        try expectTrue(instructions.contains("get_capture_image"), "instructions 说明仅视觉排查用 get_capture_image")
        try expectTrue(instructions.contains("latest"), "instructions 说明 latest 一步直达")
    }

    // MARK: - 场景 4：tools/list 包含全部 7 个工具与必填项 Schema

    static func test4ToolsListSchemaCompleteness() throws {
        print("[TestMCPProtocol] 场景4: tools/list 7 个工具与 Schema 校验")

        let listResult = MCPProtocol.makeToolsListResult()
        let toolsArray = try unwrap(listResult.objectValue?["tools"]?.arrayValue, "tools 数组")
        try expectEqual(toolsArray.count, 7, "tools 数量应为 7")

        var byName: [String: [String: MCPJSONValue]] = [:]
        for item in toolsArray {
            let obj = try unwrap(item.objectValue, "tool entry 应为 object")
            let name = try unwrap(obj["name"]?.stringValue, "tool.name")
            byName[name] = obj
        }

        for toolName in MCPToolName.allCases {
            try expectTrue(byName[toolName.rawValue] != nil, "应包含工具 \(toolName.rawValue)")
        }

        // 核对各工具必填项
        func requiredKeys(for tool: MCPToolName) throws -> [String] {
            let schema = try unwrap(byName[tool.rawValue]?["inputSchema"]?.objectValue, "\(tool.rawValue) inputSchema")
            try expectOptionalEqual(schema["type"]?.stringValue, "object", "\(tool.rawValue) schema.type")
            let req = schema["required"]?.arrayValue ?? []
            return req.compactMap(\.stringValue)
        }

        try expectEqual(try requiredKeys(for: .listCaptures), [], "list_captures 无必填项")
        try expectEqual(try requiredKeys(for: .searchVisualMemory), ["query"], "search_visual_memory 必填 query")
        try expectEqual(try requiredKeys(for: .readCaptureText), [], "read_capture_text 无必填项")
        try expectEqual(try requiredKeys(for: .getCaptureImage), [], "get_capture_image 无必填项（支持 latest）")
        try expectEqual(
            try requiredKeys(for: .cropCapture),
            ["x", "y", "width", "height"],
            "crop_capture 必填 x,y,width,height（id 可选支持 latest）"
        )
        try expectEqual(try requiredKeys(for: .getRecordingStoryboard), [], "get_recording_storyboard 无必填项（支持 latest）")
        try expectEqual(try requiredKeys(for: .requestUserCapture), [], "request_user_capture 无必填项")

        // list_captures 新增多维筛子与 text_mode Schema 校验
        let listProps = try unwrap(
            byName[MCPToolName.listCaptures.rawValue]?["inputSchema"]?.objectValue?["properties"]?.objectValue,
            "list_captures properties"
        )
        try expectOptionalEqual(listProps["since_minutes"]?.objectValue?["type"]?.stringValue, "number", "list_captures.since_minutes type")
        try expectOptionalEqual(listProps["since_minutes"]?.objectValue?["minimum"]?.doubleValue, 0.0, "list_captures.since_minutes minimum")
        try expectOptionalEqual(listProps["has_text"]?.objectValue?["type"]?.stringValue, "boolean", "list_captures.has_text type")
        try expectOptionalEqual(listProps["has_annotations"]?.objectValue?["type"]?.stringValue, "boolean", "list_captures.has_annotations type")
        try expectOptionalEqual(listProps["starred_only"]?.objectValue?["type"]?.stringValue, "boolean", "list_captures.starred_only type")
        let listTextMode = try unwrap(listProps["text_mode"]?.objectValue, "list_captures.text_mode")
        try expectOptionalEqual(listTextMode["type"]?.stringValue, "string", "list_captures.text_mode type")
        try expectEqual(
            listTextMode["enum"]?.arrayValue?.compactMap(\.stringValue) ?? [],
            ["none", "preview", "full"],
            "list_captures.text_mode enum"
        )
        try expectOptionalEqual(listTextMode["default"]?.stringValue, "preview", "list_captures.text_mode default")

        // read_capture_text Schema 完整性校验
        let readTextSchema = try unwrap(
            byName[MCPToolName.readCaptureText.rawValue]?["inputSchema"]?.objectValue,
            "read_capture_text inputSchema"
        )
        try expectOptionalEqual(readTextSchema["additionalProperties"]?.boolValue, false, "read_capture_text additionalProperties")
        let readTextProps = try unwrap(readTextSchema["properties"]?.objectValue, "read_capture_text properties")
        for expectedKey in ["id", "app", "has_text", "has_annotations", "starred_only", "since_minutes", "include_annotations", "refresh_ocr"] {
            try expectTrue(readTextProps[expectedKey] != nil, "read_capture_text 应包含参数 \(expectedKey)")
        }
        try expectOptionalEqual(readTextProps["id"]?.objectValue?["default"]?.stringValue, "latest", "read_capture_text.id default")
        try expectOptionalEqual(readTextProps["include_annotations"]?.objectValue?["default"]?.boolValue, true, "read_capture_text.include_annotations default")
        try expectOptionalEqual(readTextProps["refresh_ocr"]?.objectValue?["default"]?.boolValue, false, "read_capture_text.refresh_ocr default")

        // crop_capture 可选 quality Schema 校验
        let cropProps = try unwrap(
            byName[MCPToolName.cropCapture.rawValue]?["inputSchema"]?.objectValue?["properties"]?.objectValue,
            "crop_capture properties"
        )
        let cropQuality = try unwrap(cropProps["quality"]?.objectValue, "crop_capture.quality")
        try expectOptionalEqual(cropQuality["type"]?.stringValue, "string", "crop_capture.quality type")
        try expectEqual(
            cropQuality["enum"]?.arrayValue?.compactMap(\.stringValue) ?? [],
            ["standard", "compact"],
            "crop_capture.quality enum"
        )
        try expectOptionalEqual(cropQuality["default"]?.stringValue, "standard", "crop_capture.quality default")
        try expectTrue(
            !(try requiredKeys(for: .cropCapture)).contains("quality"),
            "crop_capture.quality 应为可选参数"
        )

        // search_visual_memory.app 说明应包含 bundle identifier
        let searchProps = try unwrap(
            byName[MCPToolName.searchVisualMemory.rawValue]?["inputSchema"]?.objectValue?["properties"]?.objectValue,
            "search_visual_memory properties"
        )
        let searchAppDesc = try unwrap(
            searchProps["app"]?.objectValue?["description"]?.stringValue,
            "search_visual_memory.app description"
        )
        try expectTrue(
            searchAppDesc.localizedCaseInsensitiveContains("bundle identifier"),
            "search_visual_memory.app 应说明支持 bundle identifier"
        )

        // get_capture_image.include_annotations 说明应澄清 clean unannotated base image
        let getImageProps = try unwrap(
            byName[MCPToolName.getCaptureImage.rawValue]?["inputSchema"]?.objectValue?["properties"]?.objectValue,
            "get_capture_image properties"
        )
        let includeAnnotationsDesc = try unwrap(
            getImageProps["include_annotations"]?.objectValue?["description"]?.stringValue,
            "get_capture_image.include_annotations description"
        )
        try expectTrue(
            includeAnnotationsDesc.localizedCaseInsensitiveContains("clean unannotated base image"),
            "get_capture_image.include_annotations 应说明 false 时返回 clean unannotated base image"
        )
        try expectTrue(
            includeAnnotationsDesc.localizedCaseInsensitiveContains("mosaic redaction"),
            "get_capture_image.include_annotations 应说明含马赛克脱敏时强制返回已脱敏成品图"
        )

        // 图文混排结果结构校验
        let imgResult = MCPProtocol.makeImageAndTextToolResult(
            base64Data: "AQID",
            mimeType: "image/jpeg",
            summaryText: "1024x768"
        )
        let contents = try unwrap(imgResult.objectValue?["content"]?.arrayValue, "图文结果 content")
        try expectEqual(contents.count, 2, "图文结果含 2 个块")
        try expectOptionalEqual(contents[0].objectValue?["type"]?.stringValue, "image", "首块为 image")
        try expectOptionalEqual(contents[0].objectValue?["mimeType"]?.stringValue, "image/jpeg", "image mimeType")
        try expectOptionalEqual(contents[0].objectValue?["data"]?.stringValue, "AQID", "image base64Data")
        try expectOptionalEqual(contents[1].objectValue?["type"]?.stringValue, "text", "次块为 text")
        try expectOptionalEqual(contents[1].objectValue?["text"]?.stringValue, "1024x768", "text 内容")
    }

    // MARK: - 场景 5：parseNormalizedCropRect 与 requireString

    static func test5ParseNormalizedCropRectAndRequireString() throws {
        print("[TestMCPProtocol] 场景5: parseNormalizedCropRect 与 requireString")

        // 正常归一化框
        let normal = try MCPProtocol.parseNormalizedCropRect(in: [
            "x": .double(0.1),
            "y": .double(0.2),
            "width": .double(0.5),
            "height": .double(0.4),
        ])
        try expectApprox(normal.origin.x, 0.1, "normal.x")
        try expectApprox(normal.origin.y, 0.2, "normal.y")
        try expectApprox(normal.size.width, 0.5, "normal.width")
        try expectApprox(normal.size.height, 0.4, "normal.height")

        // 整型 0 / 1 兼容
        let intEdges = try MCPProtocol.parseNormalizedCropRect(in: [
            "x": .int(0),
            "y": .int(0),
            "width": .int(1),
            "height": .int(1),
        ])
        try expectEqual(intEdges, CGRect(x: 0, y: 0, width: 1, height: 1), "整数 0/1 兼容")

        // 越界钳制：负起点 & 右下超出 1.0
        let clamped = try MCPProtocol.parseNormalizedCropRect(in: [
            "x": .double(-0.2),
            "y": .double(0.75),
            "width": .double(0.6),
            "height": .double(0.5),
        ])
        try expectApprox(clamped.origin.x, 0.0, "clamped.x")
        try expectApprox(clamped.origin.y, 0.75, "clamped.y")
        try expectApprox(clamped.size.width, 0.4, "clamped.width")
        try expectApprox(clamped.size.height, 0.25, "clamped.height")

        // width <= 0 拒绝
        try expectThrows(MCPParamError.invalidValue("width", "must be greater than 0"), "width == 0 拒绝") {
            _ = try MCPProtocol.parseNormalizedCropRect(in: [
                "x": .double(0.1), "y": .double(0.1), "width": .double(0.0), "height": .double(0.5),
            ])
        }
        try expectThrows(MCPParamError.invalidValue("height", "must be greater than 0"), "height < 0 拒绝") {
            _ = try MCPProtocol.parseNormalizedCropRect(in: [
                "x": .double(0.1), "y": .double(0.1), "width": .double(0.5), "height": .double(-0.1),
            ])
        }

        // 缺参数拒绝
        try expectThrows(MCPParamError.missingRequired("height"), "缺 height 拒绝") {
            _ = try MCPProtocol.parseNormalizedCropRect(in: [
                "x": .double(0.1), "y": .double(0.1), "width": .double(0.5),
            ])
        }

        // NaN / Inf 拒绝
        try expectThrows(MCPParamError.invalidValue("x", "must be a finite number"), "NaN 拒绝") {
            _ = try MCPProtocol.parseNormalizedCropRect(in: [
                "x": .double(.nan), "y": .double(0.1), "width": .double(0.5), "height": .double(0.5),
            ])
        }
        try expectThrows(MCPParamError.invalidValue("y", "must be a finite number"), "Infinity 拒绝") {
            _ = try MCPProtocol.parseNormalizedCropRect(in: [
                "x": .double(0.1), "y": .double(.infinity), "width": .double(0.5), "height": .double(0.5),
            ])
        }

        // requireString
        try expectEqual(
            try MCPProtocol.requireString("id", in: ["id": .string("  cap-001  ")]),
            "cap-001",
            "requireString 正常提取并裁剪空白"
        )
        try expectThrows(MCPParamError.missingRequired("id"), "requireString 缺键报错") {
            _ = try MCPProtocol.requireString("id", in: [:])
        }
        try expectThrows(MCPParamError.invalidValue("id", "must not be empty"), "requireString 空白报错") {
            _ = try MCPProtocol.requireString("id", in: ["id": .string("   ")])
        }
        try expectThrows(MCPParamError.invalidValue("id", "must be a string"), "requireString 非字符串报错") {
            _ = try MCPProtocol.requireString("id", in: ["id": .int(123)])
        }
    }

    // MARK: - 场景 6：parseLimit、clampTimeoutSeconds 与 CaptureIPC 往返

    static func test6ParseLimitClampTimeoutAndIPCRoundTrip() throws {
        print("[TestMCPProtocol] 场景6: parseLimit、clampTimeoutSeconds 与 CaptureIPC 往返")

        // parseLimit
        try expectEqual(MCPProtocol.parseLimit(in: [:], defaultValue: 10, maxValue: 30), 10, "缺 limit 用默认")
        try expectEqual(MCPProtocol.parseLimit(in: ["limit": .int(0)], defaultValue: 10, maxValue: 30), 1, "limit 下限钳制 1")
        try expectEqual(MCPProtocol.parseLimit(in: ["limit": .int(99)], defaultValue: 10, maxValue: 30), 30, "limit 上限钳制 30")
        try expectEqual(MCPProtocol.parseLimit(in: ["limit": .double(12.0)], defaultValue: 10, maxValue: 30), 12, "整数 double 兼容")
        try expectEqual(MCPProtocol.parseLimit(in: ["limit": .string("bad")], defaultValue: 10, maxValue: 30), 10, "非整数回落默认")

        // clampTimeoutSeconds
        try expectEqual(MCPProtocol.clampTimeoutSeconds(nil), 60, "nil 超时回落 60")
        try expectEqual(MCPProtocol.clampTimeoutSeconds(1), 5, "超时下限钳制 5")
        try expectEqual(MCPProtocol.clampTimeoutSeconds(120), 120, "正常超时保留 120")
        try expectEqual(MCPProtocol.clampTimeoutSeconds(500), 180, "超时上限钳制 180")

        // CaptureIPCRequest 往返
        let ipcReq = MCPCaptureIPCRequest(requestID: "req-42", hint: "请框选报错弹窗", mode: "region", timeoutSeconds: 45)
        let reqData = try MCPProtocol.encodeLine(ipcReq)
        let decodedReq = try JSONDecoder().decode(MCPCaptureIPCRequest.self, from: reqData)
        try expectEqual(decodedReq, ipcReq, "MCPCaptureIPCRequest 往返一致")

        // CaptureIPCResponse 四种状态往返
        let responses: [MCPCaptureIPCResponse] = [
            MCPCaptureIPCResponse(requestID: "req-42", status: "ok", captureID: "cap-999"),
            MCPCaptureIPCResponse(requestID: "req-43", status: "cancelled"),
            MCPCaptureIPCResponse(requestID: "req-44", status: "busy", errorMessage: "Another capture is active"),
            MCPCaptureIPCResponse(requestID: "req-45", status: "error", errorMessage: "Timeout waiting for user"),
        ]
        for resp in responses {
            let data = try MCPProtocol.encodeLine(resp)
            let decoded = try JSONDecoder().decode(MCPCaptureIPCResponse.self, from: data)
            try expectEqual(decoded, resp, "MCPCaptureIPCResponse (\(resp.status)) 往返一致")
        }
    }

    // MARK: - 场景 7：isLatestSelector、parseTextMode 与可选筛子解析

    static func test7LatestSelectorTextModeAndOptionalFilterParsers() throws {
        print("[TestMCPProtocol] 场景7: isLatestSelector、parseTextMode 与可选筛子解析")

        // isLatestSelector
        try expectTrue(MCPProtocol.isLatestSelector(nil), "nil 视为 latest")
        try expectTrue(MCPProtocol.isLatestSelector(""), "空串视为 latest")
        try expectTrue(MCPProtocol.isLatestSelector("   \n "), "纯空白视为 latest")
        try expectTrue(MCPProtocol.isLatestSelector("latest"), "latest 命中")
        try expectTrue(MCPProtocol.isLatestSelector("  LaTeSt "), "忽略大小写与空白的 latest 命中")
        try expectTrue(!MCPProtocol.isLatestSelector("cap-001"), "具体 ID 不视为 latest")

        // parseTextMode
        try expectEqual(try MCPProtocol.parseTextMode(in: [:]), .preview, "缺省返回 preview")
        try expectEqual(try MCPProtocol.parseTextMode(in: ["text_mode": .null], defaultValue: .none), .none, "null 返回自定义默认值")
        try expectEqual(try MCPProtocol.parseTextMode(in: ["text_mode": .string("NONE")]), .none, "忽略大小写 none")
        try expectEqual(try MCPProtocol.parseTextMode(in: ["text_mode": .string("  Preview ")]), .preview, "忽略空白与大小写 preview")
        try expectEqual(try MCPProtocol.parseTextMode(in: ["text_mode": .string("full")]), .full, "full 命中")
        try expectThrows(MCPParamError.invalidValue("text_mode", "must be one of: none, preview, full"), "非法字符串拒绝") {
            _ = try MCPProtocol.parseTextMode(in: ["text_mode": .string("summary")])
        }
        try expectThrows(MCPParamError.invalidValue("text_mode", "must be one of: none, preview, full"), "空字符串拒绝") {
            _ = try MCPProtocol.parseTextMode(in: ["text_mode": .string("  ")])
        }
        try expectThrows(MCPParamError.invalidValue("text_mode", "must be one of: none, preview, full"), "非字符串拒绝") {
            _ = try MCPProtocol.parseTextMode(in: ["text_mode": .int(1)])
        }

        // parseOptionalNonNegativeNumber
        try expectOptionalEqual(try MCPProtocol.parseOptionalNonNegativeNumber("since_minutes", in: [:]), nil, "缺键返回 nil")
        try expectOptionalEqual(try MCPProtocol.parseOptionalNonNegativeNumber("since_minutes", in: ["since_minutes": .null]), nil, "null 返回 nil")
        try expectOptionalEqual(try MCPProtocol.parseOptionalNonNegativeNumber("since_minutes", in: ["since_minutes": .int(0)]), 0.0, "0 允许")
        try expectOptionalEqual(try MCPProtocol.parseOptionalNonNegativeNumber("since_minutes", in: ["since_minutes": .double(12.5)]), 12.5, "正小数允许")
        try expectThrows(MCPParamError.invalidValue("since_minutes", "must be >= 0"), "负数拒绝") {
            _ = try MCPProtocol.parseOptionalNonNegativeNumber("since_minutes", in: ["since_minutes": .double(-0.1)])
        }
        try expectThrows(MCPParamError.invalidValue("since_minutes", "must be a finite number"), "NaN 拒绝") {
            _ = try MCPProtocol.parseOptionalNonNegativeNumber("since_minutes", in: ["since_minutes": .double(.nan)])
        }
        try expectThrows(MCPParamError.invalidValue("since_minutes", "must be a finite number"), "Infinity 拒绝") {
            _ = try MCPProtocol.parseOptionalNonNegativeNumber("since_minutes", in: ["since_minutes": .double(.infinity)])
        }
        try expectThrows(MCPParamError.invalidValue("since_minutes", "must be a number"), "非数字拒绝") {
            _ = try MCPProtocol.parseOptionalNonNegativeNumber("since_minutes", in: ["since_minutes": .string("10")])
        }

        // parseOptionalBool
        try expectOptionalEqual(try MCPProtocol.parseOptionalBool("has_text", in: [:]), nil, "缺键返回 nil")
        try expectOptionalEqual(try MCPProtocol.parseOptionalBool("has_text", in: ["has_text": .null]), nil, "null 返回 nil")
        try expectOptionalEqual(try MCPProtocol.parseOptionalBool("has_text", in: ["has_text": .bool(true)]), true, "bool true")
        try expectOptionalEqual(try MCPProtocol.parseOptionalBool("has_text", in: ["has_text": .bool(false)]), false, "bool false")
        try expectThrows(MCPParamError.invalidValue("has_text", "must be a boolean"), "int 1 拒绝") {
            _ = try MCPProtocol.parseOptionalBool("has_text", in: ["has_text": .int(1)])
        }
        try expectThrows(MCPParamError.invalidValue("has_text", "must be a boolean"), "string 拒绝") {
            _ = try MCPProtocol.parseOptionalBool("has_text", in: ["has_text": .string("true")])
        }
    }

    // MARK: - 场景 8：分页游标、本地 ISO8601、OCR 多行预览与 Schema 更新

    static func test8PaginationCursorsLocalISOAndOCRPreview() throws {
        print("[TestMCPProtocol] 场景8: before/offset 分页、formatLocalISO8601、makeOCRPreview 与 Schema 更新")

        // 1. parseISO8601Date & formatLocalISO8601
        let utcDate = try unwrap(MCPProtocol.parseISO8601Date("2026-12-18T07:36:10Z"), "UTC ISO8601 解析")
        let fracDate = try unwrap(MCPProtocol.parseISO8601Date("2026-12-18T07:36:10.500Z"), "小数秒 ISO8601 解析")
        let offsetDate = try unwrap(MCPProtocol.parseISO8601Date("2026-12-18T15:36:10+08:00"), "+08:00 ISO8601 解析")
        try expectEqual(utcDate, offsetDate, "UTC 与 +08:00 等价时间点一致")
        try expectApprox(fracDate.timeIntervalSince(utcDate), 0.5, "小数秒精度保留")
        try expectTrue(MCPProtocol.parseISO8601Date("not-a-date") == nil, "非法日期返回 nil")

        let shanghaiTZ = try unwrap(TimeZone(secondsFromGMT: 8 * 3600), "Asia/Shanghai 时区")
        try expectEqual(
            MCPProtocol.formatLocalISO8601(utcDate, timeZone: shanghaiTZ),
            "2026-12-18T15:36:10+08:00",
            "formatLocalISO8601 输出本地偏移"
        )

        // 2. parseOptionalBeforeCursor
        try expectOptionalEqual(try MCPProtocol.parseOptionalBeforeCursor(in: [:]), nil, "before 缺省返回 nil")
        try expectOptionalEqual(try MCPProtocol.parseOptionalBeforeCursor(in: ["before": .null]), nil, "before null 返回 nil")

        let snapcutID = "2026-12-18T07:36:10Z-a1b2c3d4"
        try expectOptionalEqual(
            try MCPProtocol.parseOptionalBeforeCursor(in: ["before": .string(snapcutID)]),
            .recordID(id: snapcutID, date: utcDate),
            "Snapcut ID 解析为 recordID + date"
        )
        let localSnapcutID = "2026-12-18T15:36:10+08:00-1f2e"
        try expectOptionalEqual(
            try MCPProtocol.parseOptionalBeforeCursor(in: ["before": .string("  \(localSnapcutID) ")]),
            .recordID(id: localSnapcutID, date: offsetDate),
            "带 +08:00 的 Snapcut ID 解析为 recordID + date"
        )
        try expectOptionalEqual(
            try MCPProtocol.parseOptionalBeforeCursor(in: ["before": .string("2026-12-18T07:36:10Z")]),
            .timestamp(utcDate),
            "UTC 时间戳解析为 .timestamp"
        )
        try expectOptionalEqual(
            try MCPProtocol.parseOptionalBeforeCursor(in: ["before": .string("2026-12-18T15:36:10+08:00")]),
            .timestamp(offsetDate),
            "+08:00 时间戳解析为 .timestamp"
        )
        try expectOptionalEqual(
            try MCPProtocol.parseOptionalBeforeCursor(in: ["before": .string("custom-cap-001")]),
            .recordID(id: "custom-cap-001", date: nil),
            "任意 ID 解析为 recordID(date: nil)"
        )
        try expectThrows(
            MCPParamError.invalidValue("before", "must be a non-empty capture ID or ISO-8601 timestamp"),
            "before 空白拒绝"
        ) {
            _ = try MCPProtocol.parseOptionalBeforeCursor(in: ["before": .string("   ")])
        }
        try expectThrows(
            MCPParamError.invalidValue("before", "must be a non-empty capture ID or ISO-8601 timestamp"),
            "before 非字符串拒绝"
        ) {
            _ = try MCPProtocol.parseOptionalBeforeCursor(in: ["before": .int(123)])
        }

        // 3. parseOptionalOffset
        try expectEqual(try MCPProtocol.parseOptionalOffset(in: [:]), 0, "offset 缺省为 0")
        try expectEqual(try MCPProtocol.parseOptionalOffset(in: ["offset": .null]), 0, "offset null 为 0")
        try expectEqual(try MCPProtocol.parseOptionalOffset(in: ["offset": .int(0)]), 0, "offset 0 合法")
        try expectEqual(try MCPProtocol.parseOptionalOffset(in: ["offset": .int(25)]), 25, "offset 25 合法")
        try expectEqual(try MCPProtocol.parseOptionalOffset(in: ["offset": .double(10.0)]), 10, "整数 double 兼容")
        try expectThrows(MCPParamError.invalidValue("offset", "must be an integer >= 0"), "offset 负数拒绝") {
            _ = try MCPProtocol.parseOptionalOffset(in: ["offset": .int(-1)])
        }
        try expectThrows(MCPParamError.invalidValue("offset", "must be an integer >= 0"), "offset 非整数拒绝") {
            _ = try MCPProtocol.parseOptionalOffset(in: ["offset": .double(1.5)])
        }
        try expectThrows(MCPParamError.invalidValue("offset", "must be an integer >= 0"), "offset 字符串拒绝") {
            _ = try MCPProtocol.parseOptionalOffset(in: ["offset": .string("5")])
        }

        // 4. makeOCRPreview 保留换行 + 行内折叠空白 + 去空行 + 截断
        let rawOCR = "  line   one\t\there  \r\n\r\n   \t  \r  line\t\ttwo  \n\nline three "
        let preview = MCPProtocol.makeOCRPreview(rawOCR)
        try expectEqual(preview, "line one here\nline two\nline three", "makeOCRPreview 保留换行并折叠行内空白")

        let truncatedPreview = MCPProtocol.makeOCRPreview("first   line\nsecond   line\nthird line", maxLength: 18)
        try expectTrue(truncatedPreview.hasSuffix("…"), "超长 preview 带省略号")
        try expectTrue(truncatedPreview.count <= 18, "超长 preview 不超过 maxLength")
        try expectTrue(truncatedPreview.contains("\n"), "截断后仍保留首行换行")

        // 5. list_captures / search_visual_memory 新增 Schema 属性与 serverInstructions 检查
        let tools = try unwrap(MCPProtocol.makeToolsListResult().objectValue?["tools"]?.arrayValue, "tools")
        let byName = Dictionary(uniqueKeysWithValues: tools.compactMap { item -> (String, [String: MCPJSONValue])? in
            guard let obj = item.objectValue, let name = obj["name"]?.stringValue else { return nil }
            return (name, obj)
        })

        for toolName in [MCPToolName.listCaptures.rawValue, MCPToolName.searchVisualMemory.rawValue] {
            let props = try unwrap(
                byName[toolName]?["inputSchema"]?.objectValue?["properties"]?.objectValue,
                "\(toolName) properties"
            )
            try expectOptionalEqual(props["before"]?.objectValue?["type"]?.stringValue, "string", "\(toolName).before type")
            try expectOptionalEqual(props["offset"]?.objectValue?["type"]?.stringValue, "integer", "\(toolName).offset type")
            try expectOptionalEqual(props["offset"]?.objectValue?["minimum"]?.intValue, 0, "\(toolName).offset minimum")
            try expectOptionalEqual(props["offset"]?.objectValue?["default"]?.intValue, 0, "\(toolName).offset default")
        }

        let instructions = MCPProtocol.serverInstructions
        for keyword in ["before", "next_before", "offset", "next_offset", "annotation_text", "window_title", "created_at_local"] {
            try expectTrue(instructions.contains(keyword), "serverInstructions 包含 \(keyword)")
        }
    }

    // MARK: - 场景 9：file_path Schema、serverInstructions 与 parseOptionalLocalMediaFilePath

    static func test9LocalMediaFilePathSchemaAndParser() throws {
        print("[TestMCPProtocol] 场景9: file_path Schema、serverInstructions 与 parseOptionalLocalMediaFilePath")

        try expectEqual(
            MCPProtocol.supportedMediaFileExtensions,
            ["mp4", "mov", "m4v", "gif"],
            "supportedMediaFileExtensions 精确匹配"
        )

        // 1. Schema 与 serverInstructions 校验
        let instructions = MCPProtocol.serverInstructions
        for keyword in ["file_path", "read_capture_text(file_path=", "get_recording_storyboard(file_path=", ".mp4", ".mov", ".m4v", ".gif"] {
            try expectTrue(instructions.contains(keyword), "serverInstructions 包含 \(keyword)")
        }

        let tools = try unwrap(MCPProtocol.makeToolsListResult().objectValue?["tools"]?.arrayValue, "tools")
        let byName = Dictionary(uniqueKeysWithValues: tools.compactMap { item -> (String, [String: MCPJSONValue])? in
            guard let obj = item.objectValue, let name = obj["name"]?.stringValue else { return nil }
            return (name, obj)
        })

        for toolName in [MCPToolName.readCaptureText.rawValue, MCPToolName.getRecordingStoryboard.rawValue] {
            let tool = try unwrap(byName[toolName], "\(toolName) tool")
            let toolDesc = try unwrap(tool["description"]?.stringValue, "\(toolName) description")
            try expectTrue(toolDesc.contains("file_path"), "\(toolName) description 突出 file_path 支持")

            let schema = try unwrap(tool["inputSchema"]?.objectValue, "\(toolName) inputSchema")
            try expectOptionalEqual(schema["additionalProperties"]?.boolValue, false, "\(toolName) additionalProperties")
            let required = schema["required"]?.arrayValue?.compactMap(\.stringValue) ?? []
            try expectTrue(!required.contains("file_path"), "\(toolName).file_path 应为可选参数")

            let props = try unwrap(schema["properties"]?.objectValue, "\(toolName) properties")
            let filePathSchema = try unwrap(props["file_path"]?.objectValue, "\(toolName).file_path schema")
            try expectOptionalEqual(filePathSchema["type"]?.stringValue, "string", "\(toolName).file_path type")
            let fpDesc = try unwrap(filePathSchema["description"]?.stringValue, "\(toolName).file_path description")
            try expectTrue(!fpDesc.isEmpty, "\(toolName).file_path description 非空")
        }

        // 2. 缺省 / null 返回 nil
        let home = "/Users/tester"
        try expectOptionalEqual(
            try MCPProtocol.parseOptionalLocalMediaFilePath(in: [:], homeDirectoryPath: home),
            nil,
            "file_path 缺省返回 nil"
        )
        try expectOptionalEqual(
            try MCPProtocol.parseOptionalLocalMediaFilePath(in: ["file_path": .null], homeDirectoryPath: home),
            nil,
            "file_path null 返回 nil"
        )

        // 3. 合法扩展名与大小写兼容
        for ext in ["mp4", "mov", "m4v", "gif", "MP4", "MoV", "M4V", "GiF"] {
            let path = "/tmp/capture.\(ext)"
            try expectOptionalEqual(
                try MCPProtocol.parseOptionalLocalMediaFilePath(
                    in: ["file_path": .string(path)],
                    homeDirectoryPath: home
                ),
                path,
                "合法扩展名 \(ext)"
            )
        }

        // 4. ~ 展开（含 home 末尾斜杠）与路径标准化
        try expectOptionalEqual(
            try MCPProtocol.parseOptionalLocalMediaFilePath(
                in: ["file_path": .string("~/Desktop/demo.mp4")],
                homeDirectoryPath: "/Users/tester/"
            ),
            "/Users/tester/Desktop/demo.mp4",
            "~/ 展开且去除 home 末尾斜杠"
        )
        try expectOptionalEqual(
            try MCPProtocol.parseOptionalLocalMediaFilePath(
                in: ["file_path": .string("/tmp//nested/../clip with space.mov")],
                homeDirectoryPath: home
            ),
            "/tmp/clip with space.mov",
            "standardizedFileURL 规范化 .. 与重复斜杠"
        )

        // 5. 成对引号与空白裁剪
        try expectOptionalEqual(
            try MCPProtocol.parseOptionalLocalMediaFilePath(
                in: ["file_path": .string("  \"/tmp/quoted.mp4\" \n")],
                homeDirectoryPath: home
            ),
            "/tmp/quoted.mp4",
            "双引号包裹路径"
        )
        try expectOptionalEqual(
            try MCPProtocol.parseOptionalLocalMediaFilePath(
                in: ["file_path": .string(" ' ~/Downloads/single.gif ' ")],
                homeDirectoryPath: home
            ),
            "/Users/tester/Downloads/single.gif",
            "单引号 + 内外空白 + ~/ 路径"
        )

        // 6. 非法类型拒绝
        for badValue in [MCPJSONValue.int(123), .bool(true), .array([.string("/tmp/a.mp4")]), .object([:])] {
            try expectThrows(
                MCPParamError.invalidType("file_path", expected: "string"),
                "file_path 非字符串拒绝"
            ) {
                _ = try MCPProtocol.parseOptionalLocalMediaFilePath(
                    in: ["file_path": badValue],
                    homeDirectoryPath: home
                )
            }
        }

        // 7. 空值拒绝
        for emptyStr in ["", "   \n\t ", "\"\"", "''", " \"   \" "] {
            try expectThrows(
                MCPParamError.invalidValue("file_path", "must not be empty"),
                "file_path 空值拒绝 (\(emptyStr))"
            ) {
                _ = try MCPProtocol.parseOptionalLocalMediaFilePath(
                    in: ["file_path": .string(emptyStr)],
                    homeDirectoryPath: home
                )
            }
        }

        // 8. 相对路径 / 非绝对路径拒绝
        for relPath in ["demo.mp4", "./demo.mp4", "../demo.mov", "folder/demo.gif", "~other/demo.mp4", "\"/tmp/mismatched.mp4'"] {
            try expectThrows(
                MCPParamError.invalidValue("file_path", "must be an absolute local file path"),
                "file_path 非绝对路径拒绝 (\(relPath))"
            ) {
                _ = try MCPProtocol.parseOptionalLocalMediaFilePath(
                    in: ["file_path": .string(relPath)],
                    homeDirectoryPath: home
                )
            }
        }

        // 9. 不支持扩展名拒绝
        for badExtPath in ["/tmp/notes.txt", "/tmp/shot.png", "/tmp/noext", "~", "/tmp/.mp4"] {
            try expectThrows(
                MCPParamError.invalidValue("file_path", "unsupported media extension; expected mp4, mov, m4v, or gif"),
                "file_path 不支持扩展名拒绝 (\(badExtPath))"
            ) {
                _ = try MCPProtocol.parseOptionalLocalMediaFilePath(
                    in: ["file_path": .string(badExtPath)],
                    homeDirectoryPath: home
                )
            }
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

    static func expectApprox(
        _ actual: Double,
        _ expected: Double,
        _ label: String,
        accuracy: Double = 0.0001
    ) throws {
        guard abs(actual - expected) <= accuracy else {
            throw Failure.message("\(label)：期望 \(expected)（±\(accuracy)），实际 \(actual)")
        }
    }

    static func expectThrows<E: Error & Equatable>(
        _ expected: E,
        _ label: String,
        _ operation: () throws -> Void
    ) throws {
        do {
            try operation()
            throw Failure.message("\(label)：期望抛出 \(expected)，但未抛出异常")
        } catch let error as E {
            guard error == expected else {
                throw Failure.message("\(label)：期望抛出 \(expected)，实际抛出 \(error)")
            }
        }
    }
}
