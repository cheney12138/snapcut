import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

enum TestError: Error, CustomStringConvertible {
    case fail(String)
    var description: String {
        switch self {
        case .fail(let msg): return msg
        }
    }
}

func expect(_ condition: Bool, _ msg: String) throws {
    if !condition { throw TestError.fail(msg) }
}

func writeSolidPNG(to url: URL, width: Int, height: Int, r: UInt8, g: UInt8, b: UInt8) throws {
    var pixels = [UInt8](repeating: 255, count: width * height * 4)
    for i in 0..<(width * height) {
        pixels[i * 4 + 0] = r
        pixels[i * 4 + 1] = g
        pixels[i * 4 + 2] = b
        pixels[i * 4 + 3] = 255
    }
    let cs = CGColorSpaceCreateDeviceRGB()
    guard let ctx = CGContext(
        data: &pixels,
        width: width,
        height: height,
        bitsPerComponent: 8,
        bytesPerRow: width * 4,
        space: cs,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ), let img = ctx.makeImage(),
       let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
        throw TestError.fail("无法写入测试 PNG: \(url.path)")
    }
    CGImageDestinationAddImage(dest, img, nil)
    guard CGImageDestinationFinalize(dest) else {
        throw TestError.fail("CGImageDestinationFinalize 失败: \(url.path)")
    }
}

func centerPixelRGB(fromBase64 base64: String) throws -> (r: Int, g: Int, b: Int) {
    guard let data = Data(base64Encoded: base64),
          let src = CGImageSourceCreateWithData(data as CFData, nil),
          let img = CGImageSourceCreateImageAtIndex(src, 0, nil) else {
        throw TestError.fail("无法解码 MCP 返回的 base64 图像")
    }
    var pixel = [UInt8](repeating: 0, count: 4)
    let cs = CGColorSpaceCreateDeviceRGB()
    guard let ctx = CGContext(
        data: &pixel,
        width: 1,
        height: 1,
        bitsPerComponent: 8,
        bytesPerRow: 4,
        space: cs,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ) else {
        throw TestError.fail("无法创建 1x1 像素采样上下文")
    }
    // 将中心点绘制到 1x1 上下文
    ctx.draw(img, in: CGRect(x: -img.width / 2, y: -img.height / 2, width: img.width, height: img.height))
    return (Int(pixel[0]), Int(pixel[1]), Int(pixel[2]))
}

func callTool(
    _ dispatcher: MCPToolDispatcher,
    name: String,
    arguments: [String: MCPJSONValue]
) async throws -> MCPJSONRPCResponse {
    let req = MCPJSONRPCRequest(
        id: .int(1),
        method: "tools/call",
        params: [
            "name": .string(name),
            "arguments": .object(arguments),
        ]
    )
    guard let resp = await dispatcher.handle(req) else {
        throw TestError.fail("tools/call(\(name)) 返回了 nil 响应")
    }
    return resp
}

func extractContentBlocks(_ resp: MCPJSONRPCResponse) throws -> ([String], [(mime: String, data: String)]) {
    guard resp.error == nil else {
        throw TestError.fail("预期成功响应，但收到 JSON-RPC 错误: \(resp.error!.message)")
    }
    guard let content = resp.result?.objectValue?["content"]?.arrayValue else {
        throw TestError.fail("响应缺少 result.content 数组")
    }
    var texts: [String] = []
    var images: [(String, String)] = []
    for item in content {
        guard let obj = item.objectValue, let type = obj["type"]?.stringValue else { continue }
        if type == "text", let t = obj["text"]?.stringValue {
            texts.append(t)
        } else if type == "image", let mime = obj["mimeType"]?.stringValue, let d = obj["data"]?.stringValue {
            images.append((mime, d))
        }
    }
    return (texts, images)
}

@main
struct TestMCPDispatcherE2EMain {
    static func main() async {
        do {
            try await runAll()
            print("[TestMCPDispatcherE2E] ALL 5 SCENARIOS PASSED ✅")
        } catch {
            fputs("[TestMCPDispatcherE2E] FAILED: \(error)\n", stderr)
            exit(1)
        }
    }

    static func runAll() async throws {
        let fm = FileManager.default
        let tempRoot = URL(fileURLWithPath: "/tmp/snapcut_mcp_dispatcher_e2e_\(ProcessInfo.processInfo.processIdentifier)", isDirectory: true)
        try? fm.removeItem(at: tempRoot)
        try fm.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempRoot) }

        let idRedacted = "20261223_100001_redacted"
        let idAnnotated = "20261223_100002_annotated"
        let idPlain = "20261223_100003_plain"

        // Capture A：含马赛克脱敏（成品=蓝，未脱敏底图=红）
        try writeSolidPNG(to: tempRoot.appendingPathComponent("\(idRedacted).png"), width: 120, height: 80, r: 20, g: 80, b: 220)
        try writeSolidPNG(to: tempRoot.appendingPathComponent("\(idRedacted).base.png"), width: 120, height: 80, r: 220, g: 30, b: 30)
        let mosaicPayload = EditableSessionPayload(
            canvasSize: CGSize(width: 120, height: 80),
            annotations: [
                AnnotationModel(
                    shape: .mosaic(CGRect(x: 10, y: 10, width: 50, height: 24)),
                    colorIndex: 0,
                    strokeWidth: 4,
                    isAutoRedacted: true,
                    redactStyle: .solid
                )
            ],
            strokeWidth: 4
        )
        try JSONEncoder().encode(mosaicPayload).write(to: tempRoot.appendingPathComponent("\(idRedacted).annotations.json"))

        // Capture B：仅含矩形标注，无马赛克（成品=绿，干净底图=黄）
        try writeSolidPNG(to: tempRoot.appendingPathComponent("\(idAnnotated).png"), width: 120, height: 80, r: 30, g: 180, b: 60)
        try writeSolidPNG(to: tempRoot.appendingPathComponent("\(idAnnotated).base.png"), width: 120, height: 80, r: 230, g: 210, b: 30)
        let rectPayload = EditableSessionPayload(
            canvasSize: CGSize(width: 120, height: 80),
            annotations: [
                AnnotationModel(
                    shape: .rect(CGRect(x: 10, y: 10, width: 40, height: 20)),
                    colorIndex: 0,
                    strokeWidth: 2
                )
            ],
            strokeWidth: 2
        )
        try JSONEncoder().encode(rectPayload).write(to: tempRoot.appendingPathComponent("\(idAnnotated).annotations.json"))

        // Capture C：最新普通截图，带 annotationText + windowTitle + OCR
        try writeSolidPNG(to: tempRoot.appendingPathComponent("\(idPlain).png"), width: 120, height: 80, r: 100, g: 100, b: 100)

        let indexJSON = """
        [
          {
            "id": "\(idRedacted)",
            "date": "2026-12-23T02:00:01Z",
            "width": 120,
            "height": 80,
            "sourceApp": "Terminal",
            "sourceBundleID": "com.apple.Terminal",
            "windowTitle": "prod-secrets",
            "ocrText": "API_KEY=[redacted]",
            "hasEditableAnnotations": true,
            "isStarred": true,
            "mediaKind": "image"
          },
          {
            "id": "\(idAnnotated)",
            "date": "2026-12-23T02:00:02Z",
            "width": 120,
            "height": 80,
            "sourceApp": "Xcode",
            "sourceBundleID": "com.apple.dt.Xcode",
            "windowTitle": "ToolbarPanel.swift",
            "ocrText": "func sync()",
            "hasEditableAnnotations": true,
            "isStarred": false,
            "mediaKind": "image"
          },
          {
            "id": "\(idPlain)",
            "date": "2026-12-23T02:00:03Z",
            "width": 120,
            "height": 80,
            "sourceApp": "Chrome",
            "sourceBundleID": "com.google.Chrome",
            "windowTitle": "Raptor Monitor",
            "ocrText": "MaxMetaspaceSize=512m",
            "annotationText": "去原窗口确认类加载器卸载",
            "hasEditableAnnotations": false,
            "isStarred": false,
            "mediaKind": "image"
          }
        ]
        """
        try Data(indexJSON.utf8).write(to: tempRoot.appendingPathComponent("index.json"))

        let reader = HistoryDiskReader(
            historyDirectory: tempRoot,
            socketURL: tempRoot.appendingPathComponent("mcp.sock")
        )
        let dispatcher = MCPToolDispatcher(reader: reader)

        // 场景 1（P0 安全红线）：含马赛克脱敏时，include_annotations=false 严禁返回红色未脱敏底图
        print("[TestMCPDispatcherE2E] 场景 1: 马赛克脱敏防绕过底图保护")
        let r1 = try await callTool(dispatcher, name: "get_capture_image", arguments: [
            "id": .string(idRedacted),
            "include_annotations": .bool(false),
        ])
        let (t1, imgs1) = try extractContentBlocks(r1)
        try expect(imgs1.count == 1, "场景1 应返回 1 张图像")
        let rgb1 = try centerPixelRGB(fromBase64: imgs1[0].data)
        try expect(rgb1.b > 170 && rgb1.r < 70, "场景1 必须返回蓝色脱敏成品图而非红色底图，实测 RGB=\(rgb1)")
        let joined1 = t1.joined(separator: "\n")
        try expect(joined1.contains("redaction_protected: true"), "场景1 应注明 redaction_protected: true，实际:\n\(joined1)")

        // 场景 2：无马赛克的普通矢量标注图，include_annotations=false 仍可正常拿到黄色干净底图
        print("[TestMCPDispatcherE2E] 场景 2: 非马赛克标注图保留干净底图能力")
        let r2 = try await callTool(dispatcher, name: "get_capture_image", arguments: [
            "id": .string(idAnnotated),
            "include_annotations": .bool(false),
        ])
        let (t2, imgs2) = try extractContentBlocks(r2)
        try expect(imgs2.count == 1, "场景2 应返回 1 张图像")
        let rgb2 = try centerPixelRGB(fromBase64: imgs2[0].data)
        try expect(rgb2.r > 180 && rgb2.g > 160 && rgb2.b < 80, "场景2 应返回黄色干净底图，实测 RGB=\(rgb2)")
        let joined2 = t2.joined(separator: "\n")
        try expect(joined2.contains("clean base image"), "场景2 应标注 clean base image，实际:\n\(joined2)")

        // 场景 3：crop_capture 对含马赛克截图裁切时必须基于蓝色成品图，严禁泄露底图
        print("[TestMCPDispatcherE2E] 场景 3: crop_capture 脱敏成品图裁切保护")
        let r3 = try await callTool(dispatcher, name: "crop_capture", arguments: [
            "id": .string(idRedacted),
            "x": .double(0.1),
            "y": .double(0.1),
            "width": .double(0.8),
            "height": .double(0.8),
        ])
        let (_, imgs3) = try extractContentBlocks(r3)
        try expect(imgs3.count == 1, "场景3 应返回 1 张裁切图")
        let rgb3 = try centerPixelRGB(fromBase64: imgs3[0].data)
        try expect(rgb3.b > 170 && rgb3.r < 70, "场景3 裁切结果必须为蓝色成品图，实测 RGB=\(rgb3)")

        // 场景 4：list_captures 分页语义（total=3, has_more, next_before）与 search_visual_memory 命中 annotation_text
        print("[TestMCPDispatcherE2E] 场景 4: list_captures 游标分页与 annotation_text 检索")
        let r4a = try await callTool(dispatcher, name: "list_captures", arguments: ["limit": .int(2)])
        let (t4a, _) = try extractContentBlocks(r4a)
        guard let page1Data = t4a.first?.data(using: .utf8),
              let page1 = try JSONSerialization.jsonObject(with: page1Data) as? [String: Any] else {
            throw TestError.fail("场景4 page1 JSON 解析失败")
        }
        try expect((page1["count"] as? Int) == 2, "page1 count 应为 2")
        try expect((page1["total"] as? Int) == 3, "page1 total 应为真实总数 3")
        try expect((page1["has_more"] as? Bool) == true, "page1 has_more 应为 true")
        guard let nextBefore = page1["next_before"] as? String, !nextBefore.isEmpty else {
            throw TestError.fail("page1 缺少 next_before 游标")
        }
        let r4b = try await callTool(dispatcher, name: "list_captures", arguments: [
            "limit": .int(2),
            "before": .string(nextBefore),
        ])
        let (t4b, _) = try extractContentBlocks(r4b)
        guard let page2Data = t4b.first?.data(using: .utf8),
              let page2 = try JSONSerialization.jsonObject(with: page2Data) as? [String: Any] else {
            throw TestError.fail("场景4 page2 JSON 解析失败")
        }
        try expect((page2["count"] as? Int) == 1, "page2 count 应为 1")
        try expect((page2["has_more"] as? Bool) == false, "page2 has_more 应为 false")

        let r4c = try await callTool(dispatcher, name: "search_visual_memory", arguments: [
            "query": .string("类加载器"),
        ])
        let (t4c, _) = try extractContentBlocks(r4c)
        try expect(t4c.joined().contains(idPlain), "search_visual_memory 应通过 annotation_text 命中最新截图")

        // 场景 5：read_capture_text latest 解析 + file_path 非法扩展/不存在护栏
        print("[TestMCPDispatcherE2E] 场景 5: read_capture_text latest 与 file_path 护栏")
        let r5a = try await callTool(dispatcher, name: "read_capture_text", arguments: ["id": .string("latest")])
        let (t5a, _) = try extractContentBlocks(r5a)
        let text5a = t5a.joined(separator: "\n")
        try expect(text5a.contains(idPlain) && text5a.contains("Raptor Monitor") && text5a.contains("MaxMetaspaceSize=512m"),
                   "latest 应返回最新截图的标题与 OCR 文本，实际:\n\(text5a)")

        let r5b = try await callTool(dispatcher, name: "get_recording_storyboard", arguments: [
            "file_path": .string("/tmp/not_supported.txt"),
        ])
        try expect(r5b.error?.code == MCPJSONRPCError.invalidParams, "不支持扩展名的 file_path 应返回 invalidParams")

        let r5c = try await callTool(dispatcher, name: "read_capture_text", arguments: [
            "file_path": .string("/tmp/snapcut_definitely_missing_video_99999.mp4"),
        ])
        try expect(r5c.result?.objectValue?["isError"]?.boolValue == true, "不存在的 file_path 应返回 isError=true")

        // 场景 6：共享 HistoryDiskCodec 契约（路径穿越防护 + 马赛克禁底图唯一真源）
        print("[TestMCPDispatcherE2E] 场景 6: HistoryDiskCodec 路径安全与脱敏守卫契约")
        try expect(!HistoryDiskCodec.isSafeRecordID(""), "空 ID 应被拒")
        try expect(!HistoryDiskCodec.isSafeRecordID("../secret"), "路径穿越 ID 应被拒")
        try expect(!HistoryDiskCodec.isSafeRecordID("a/b"), "含斜杠 ID 应被拒")
        try expect(HistoryDiskCodec.isSafeRecordID(idRedacted), "合法 ID 应放行")

        let mosaicResolved = HistoryDiskCodec.resolveImageCandidateURLs(
            in: tempRoot,
            recordID: idRedacted,
            mediaKind: .image,
            includeAnnotations: false,
            annotations: mosaicPayload.annotations
        )
        try expect(!mosaicResolved.allowCleanBase, "含马赛克时 allowCleanBase 必须为 false")
        try expect(!mosaicResolved.urls.contains { $0.lastPathComponent.hasSuffix(".base.png") },
                   "含马赛克时候选 URL 严禁包含 .base.png")

        let rectResolved = HistoryDiskCodec.resolveImageCandidateURLs(
            in: tempRoot,
            recordID: idAnnotated,
            mediaKind: .image,
            includeAnnotations: false,
            annotations: rectPayload.annotations
        )
        try expect(rectResolved.allowCleanBase, "无马赛克标注图 allowCleanBase 应为 true")
        try expect(rectResolved.urls.first?.lastPathComponent == "\(idAnnotated).base.png",
                   "无马赛克标注图应优先尝试 .base.png")
    }
}
