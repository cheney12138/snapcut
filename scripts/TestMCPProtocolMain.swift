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
        try expectOptionalEqual(serverInfo["version"]?.stringValue, "0.8.0", "serverInfo.version")
        try expectTrue(obj["capabilities"]?.objectValue?["tools"] != nil, "capabilities.tools 存在")
    }

    // MARK: - 场景 4：tools/list 包含全部 6 个工具与必填项 Schema

    static func test4ToolsListSchemaCompleteness() throws {
        print("[TestMCPProtocol] 场景4: tools/list 6 个工具与 Schema 校验")

        let listResult = MCPProtocol.makeToolsListResult()
        let toolsArray = try unwrap(listResult.objectValue?["tools"]?.arrayValue, "tools 数组")
        try expectEqual(toolsArray.count, 6, "tools 数量应为 6")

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
        try expectEqual(try requiredKeys(for: .getCaptureImage), ["id"], "get_capture_image 必填 id")
        try expectEqual(
            try requiredKeys(for: .cropCapture),
            ["id", "x", "y", "width", "height"],
            "crop_capture 必填 id,x,y,width,height"
        )
        try expectEqual(try requiredKeys(for: .getRecordingStoryboard), ["id"], "get_recording_storyboard 必填 id")
        try expectEqual(try requiredKeys(for: .requestUserCapture), [], "request_user_capture 无必填项")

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
