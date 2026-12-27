@preconcurrency import AVFoundation
import CoreGraphics
import CoreVideo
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

func writeSyntheticMotionMP4(to outputURL: URL) async throws {
    let width = 1280
    let height = 720
    let fps: Int32 = 15
    let totalFrames = 30 // 2.0s @ 15fps

    let writer = try AVAssetWriter(outputURL: outputURL, fileType: .mp4)
    let videoSettings: [String: Any] = [
        AVVideoCodecKey: AVVideoCodecType.h264,
        AVVideoWidthKey: width,
        AVVideoHeightKey: height,
        AVVideoCompressionPropertiesKey: [
            AVVideoAverageBitRateKey: 3_000_000,
            AVVideoMaxKeyFrameIntervalKey: 15,
        ],
    ]
    let input = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
    input.expectsMediaDataInRealTime = false

    let pixelAttrs: [String: Any] = [
        kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
        kCVPixelBufferWidthKey as String: width,
        kCVPixelBufferHeightKey as String: height,
    ]
    let adaptor = AVAssetWriterInputPixelBufferAdaptor(
        assetWriterInput: input,
        sourcePixelBufferAttributes: pixelAttrs
    )
    guard writer.canAdd(input) else {
        throw TestError.fail("AVAssetWriter 无法添加视频输入")
    }
    writer.add(input)
    guard writer.startWriting() else {
        throw TestError.fail("AVAssetWriter startWriting 失败: \(writer.error?.localizedDescription ?? "unknown")")
    }
    writer.startSession(atSourceTime: .zero)

    let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    let bitmapInfo = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue

    for frameIdx in 0..<totalFrames {
        while !input.isReadyForMoreMediaData {
            try await Task.sleep(nanoseconds: 2_000_000)
        }
        guard let pool = adaptor.pixelBufferPool else {
            throw TestError.fail("pixelBufferPool 为 nil")
        }
        var pixelBufferOut: CVPixelBuffer?
        let status = CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &pixelBufferOut)
        guard status == kCVReturnSuccess, let pixelBuffer = pixelBufferOut else {
            throw TestError.fail("创建 CVPixelBuffer 失败: \(status)")
        }

        CVPixelBufferLockBaseAddress(pixelBuffer, [])
        if let base = CVPixelBufferGetBaseAddress(pixelBuffer) {
            let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
            if let ctx = CGContext(
                data: base,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: bytesPerRow,
                space: colorSpace,
                bitmapInfo: bitmapInfo
            ) {
                // 静止浅灰背景
                ctx.setFillColor(CGColor(srgbRed: 0.92, green: 0.92, blue: 0.93, alpha: 1.0))
                ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))

                // 左上核心区持续运动的高对比蓝色卡片（Y-down: x=140..540, y=70..300）
                let cardW = 280.0
                let cardH = 180.0
                let phase = Double(frameIdx) / Double(max(1, totalFrames - 1))
                let cardX = 140.0 + phase * 120.0
                let cardYTop = 70.0 + phase * 50.0
                ctx.setFillColor(CGColor(srgbRed: 0.08, green: 0.35, blue: 0.88, alpha: 1.0))
                ctx.fill(CGRect(x: cardX, y: Double(height) - (cardYTop + cardH), width: cardW, height: cardH))

                // 右下角偶发单次小闪烁块（72x72 ≈ 0.56% 像素），令全局 active_bbox > 65%
                if frameIdx == 15 {
                    ctx.setFillColor(CGColor(srgbRed: 0.95, green: 0.25, blue: 0.15, alpha: 1.0))
                    ctx.fill(CGRect(x: 1180, y: 24, width: 72, height: 72))
                }
            }
        }
        CVPixelBufferUnlockBaseAddress(pixelBuffer, [])

        let pts = CMTime(value: CMTimeValue(frameIdx), timescale: fps)
        guard adaptor.append(pixelBuffer, withPresentationTime: pts) else {
            throw TestError.fail("append pixelBuffer 失败 at frame \(frameIdx): \(writer.error?.localizedDescription ?? "unknown")")
        }
    }

    input.markAsFinished()
    await writer.finishWriting()
    if writer.status != .completed {
        throw TestError.fail("AVAssetWriter 完成失败: \(writer.error?.localizedDescription ?? "unknown")")
    }
}

func parseSuggestedCropROI(from text: String) throws -> (x: Double, y: Double, w: Double, h: Double, reason: String) {
    let pattern = #"suggested_crop_roi=\(([0-9.]+),([0-9.]+),([0-9.]+),([0-9.]+)\)\[([^\]]+)\]"#
    guard let regex = try? NSRegularExpression(pattern: pattern),
          let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
          match.numberOfRanges == 6 else {
        throw TestError.fail("未在 motion_diagnostics 中找到合法的 suggested_crop_roi=(x,y,w,h)[reason]，实际:\n\(text)")
    }
    func group(_ index: Int) -> String {
        let range = Range(match.range(at: index), in: text)!
        return String(text[range])
    }
    guard let x = Double(group(1)),
          let y = Double(group(2)),
          let w = Double(group(3)),
          let h = Double(group(4)) else {
        throw TestError.fail("suggested_crop_roi 数值解析失败")
    }
    return (x, y, w, h, group(5))
}

@main
struct TestMCPDispatcherE2EMain {
    static func main() async {
        do {
            try await runAll()
            print("[TestMCPDispatcherE2E] ALL 12 SCENARIOS PASSED ✅")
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

        // 场景 7：录屏 18 条归一化交互事件（含相邻 leftClick 自动折叠为 double_click、显式 doubleClick、drag、快捷键）+ active_bbox > 65% 时的 suggested_crop_roi
        print("[TestMCPDispatcherE2E] 场景 7: 录屏 read_capture_text 全量语义事件与 suggested_crop_roi")
        let idVideo = "20261223_100004_video"
        let videoURL = tempRoot.appendingPathComponent("\(idVideo).mp4")
        try await writeSyntheticMotionMP4(to: videoURL)

        // 19 条原始事件 -> 第 2、3 条相邻 leftClick 自动折叠为 1 条 double_click => 18 条归一化展示事件
        let telemetryEvents: [RecordingTelemetryEvent] = [
            RecordingTelemetryEvent(timestamp: 0.08, kind: .leftClick, normalizedX: 0.20, normalizedY: 0.22),
            RecordingTelemetryEvent(timestamp: 0.18, kind: .leftClick, normalizedX: 0.28, normalizedY: 0.26),
            RecordingTelemetryEvent(timestamp: 0.30, kind: .leftClick, normalizedX: 0.285, normalizedY: 0.265),
            RecordingTelemetryEvent(timestamp: 0.42, kind: .doubleClick, normalizedX: 0.31, normalizedY: 0.28),
            RecordingTelemetryEvent(
                timestamp: 0.50,
                kind: .drag,
                normalizedX: 0.22,
                normalizedY: 0.18,
                endNormalizedX: 0.40,
                endNormalizedY: 0.36,
                durationSeconds: 0.28
            ),
            RecordingTelemetryEvent(timestamp: 0.84, kind: .shortcut, keyLabel: "⌘S"),
            RecordingTelemetryEvent(timestamp: 0.92, kind: .leftClick, normalizedX: 0.24, normalizedY: 0.24),
            RecordingTelemetryEvent(timestamp: 1.00, kind: .rightClick, normalizedX: 0.30, normalizedY: 0.30),
            RecordingTelemetryEvent(timestamp: 1.08, kind: .leftClick, normalizedX: 0.35, normalizedY: 0.22),
            RecordingTelemetryEvent(timestamp: 1.16, kind: .shortcut, keyLabel: "↩"),
            RecordingTelemetryEvent(timestamp: 1.24, kind: .leftClick, normalizedX: 0.26, normalizedY: 0.32),
            RecordingTelemetryEvent(timestamp: 1.32, kind: .rightClick, normalizedX: 0.32, normalizedY: 0.20),
            RecordingTelemetryEvent(timestamp: 1.40, kind: .leftClick, normalizedX: 0.29, normalizedY: 0.27),
            RecordingTelemetryEvent(timestamp: 1.48, kind: .shortcut, keyLabel: "⌘K"),
            RecordingTelemetryEvent(timestamp: 1.56, kind: .leftClick, normalizedX: 0.38, normalizedY: 0.34),
            RecordingTelemetryEvent(timestamp: 1.64, kind: .rightClick, normalizedX: 0.23, normalizedY: 0.29),
            RecordingTelemetryEvent(timestamp: 1.72, kind: .leftClick, normalizedX: 0.33, normalizedY: 0.25),
            RecordingTelemetryEvent(timestamp: 1.80, kind: .shortcut, keyLabel: "Esc"),
            RecordingTelemetryEvent(timestamp: 1.90, kind: .leftClick, normalizedX: 0.27, normalizedY: 0.23),
        ]
        try expect(RecordingTelemetryNormalizer.normalize(telemetryEvents).count == 18, "测试夹具应归一化为 18 条交互事件")
        let telemetryFile = RecordingTelemetryFile(duration: 2.0, events: telemetryEvents)
        try JSONEncoder().encode(telemetryFile).write(to: tempRoot.appendingPathComponent("\(idVideo).events.json"))

        let indexWithVideoJSON = """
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
          },
          {
            "id": "\(idVideo)",
            "date": "2026-12-23T02:00:04Z",
            "width": 1280,
            "height": 720,
            "sourceApp": "SnapcutTest",
            "sourceBundleID": "com.snapcut.test",
            "windowTitle": "Motion Recording",
            "ocrText": "",
            "hasEditableAnnotations": false,
            "isStarred": false,
            "mediaKind": "video",
            "mediaFilePath": "\(videoURL.path)",
            "mediaDuration": 2.0
          }
        ]
        """
        try Data(indexWithVideoJSON.utf8).write(to: tempRoot.appendingPathComponent("index.json"))

        let r7 = try await callTool(dispatcher, name: "read_capture_text", arguments: [
            "id": .string(idVideo),
        ])
        let (t7, _) = try extractContentBlocks(r7)
        let text7 = t7.joined(separator: "\n")
        try expect(text7.contains("交互事件(18):"), "场景7 应完整展示 18 条归一化交互事件，实际:\n\(text7)")
        try expect(!text7.contains("(+14条)"), "场景7 严禁再出现 (+14条) 截断")
        let doubleClickMatches = text7.components(separatedBy: "double_click(").count - 1
        try expect(doubleClickMatches == 2, "场景7 应包含 2 条 double_click（折叠 1 + 显式 1），实测=\(doubleClickMatches)")
        try expect(text7.contains("drag(") && text7.contains("->") && text7.contains("ms"),
                   "场景7 应完整展示 drag(起点->终点, 时长ms)，实际:\n\(text7)")
        try expect(text7.contains("suggested_crop_roi"),
                   "场景7 在 active_bbox > 65% 但存在聚焦簇时应输出 suggested_crop_roi，实际:\n\(text7)")

        // 场景 7b：本地 file_path 匹配历史录屏时同样透出事件与 suggested_crop_roi；未入库外部视频 file_path 改写不破坏 crop_roi 提示
        let r7b = try await callTool(dispatcher, name: "read_capture_text", arguments: [
            "file_path": .string(videoURL.path),
        ])
        let (t7b, _) = try extractContentBlocks(r7b)
        let text7b = t7b.joined(separator: "\n")
        try expect(text7b.contains("交互事件(18):") && text7b.contains("suggested_crop_roi"),
                   "场景7b file_path 匹配历史录屏时应透出 18 条交互事件与 suggested_crop_roi")

        // 场景 8：get_recording_storyboard(..., auto_crop: true) 的 motion_diagnostics 行透出合法 suggested_crop_roi=
        print("[TestMCPDispatcherE2E] 场景 8: get_recording_storyboard auto_crop 透出 suggested_crop_roi")
        let r8 = try await callTool(dispatcher, name: "get_recording_storyboard", arguments: [
            "id": .string(idVideo),
            "auto_crop": .bool(true),
            "max_frames": .int(4),
        ])
        let (t8, imgs8) = try extractContentBlocks(r8)
        try expect(imgs8.count == 1, "场景8 应返回 1 张分镜拼图")
        let text8 = t8.joined(separator: "\n")
        guard let diagLine = text8.split(separator: "\n").first(where: { $0.hasPrefix("motion_diagnostics:") }) else {
            throw TestError.fail("场景8 缺少 motion_diagnostics: 行，实际:\n\(text8)")
        }
        let parsedROI = try parseSuggestedCropROI(from: String(diagLine))
        try expect(parsedROI.x >= 0 && parsedROI.y >= 0 && parsedROI.w > 0 && parsedROI.h > 0,
                   "场景8 suggested_crop_roi 数值必须为正且 >= 0，实测=\(parsedROI)")
        try expect(parsedROI.x + parsedROI.w <= 1.01 && parsedROI.y + parsedROI.h <= 1.01,
                   "场景8 suggested_crop_roi 不得越界，实测=\(parsedROI)")
        try expect(parsedROI.w * parsedROI.h <= 0.66,
                   "场景8 suggested_crop_roi 面积应 <= 65%，实测=\(parsedROI.w * parsedROI.h)")
        try expect(["active_bbox", "motion_density_cluster", "interaction_cluster"].contains(parsedROI.reason),
                   "场景8 suggested_crop_roi reason 非法: \(parsedROI.reason)")

        // 场景 8b：file_path 分支同样透出合法 suggested_crop_roi=
        let r8b = try await callTool(dispatcher, name: "get_recording_storyboard", arguments: [
            "file_path": .string(videoURL.path),
            "auto_crop": .bool(true),
            "max_frames": .int(4),
        ])
        let (t8b, imgs8b) = try extractContentBlocks(r8b)
        try expect(imgs8b.count == 1, "场景8b file_path 分支应返回 1 张分镜拼图")
        let text8b = t8b.joined(separator: "\n")
        guard let diagLine8b = text8b.split(separator: "\n").first(where: { $0.hasPrefix("motion_diagnostics:") }) else {
            throw TestError.fail("场景8b 缺少 motion_diagnostics: 行，实际:\n\(text8b)")
        }
        _ = try parseSuggestedCropROI(from: String(diagLine8b))

        // 场景 9：历史录屏预置 <id>.transcript.json 时，read_capture_text 输出口述转写并随时间窗精准裁切
        print("[TestMCPDispatcherE2E] 场景 9: read_capture_text 离线口述转写与时间窗切片")
        let idTranscript = "20261223_100005_transcript"
        let transcriptVideoURL = tempRoot.appendingPathComponent("transcript_motion.mp4")
        try fm.copyItem(at: videoURL, to: transcriptVideoURL)
        let idSilent = "20261223_100006_silent"
        let silentVideoURL = tempRoot.appendingPathComponent("silent_motion.mp4")
        try fm.copyItem(at: videoURL, to: silentVideoURL)

        let seededTranscript = RecordingTranscriptFile(
            schemaVersion: 1,
            locale: "zh-CN",
            engine: "test_seeded",
            audioSource: "isolated_mic",
            duration: 2.0,
            hasAudioTrack: true,
            segments: [
                RecordingTranscriptSegment(start: 0.10, end: 0.80, text: "这里点击了提交按钮", confidence: 0.95),
                RecordingTranscriptSegment(start: 1.20, end: 1.90, text: "接口返回超时错误", confidence: 0.92),
            ]
        )
        try JSONEncoder().encode(seededTranscript).write(to: tempRoot.appendingPathComponent("\(idTranscript).transcript.json"))

        let indexWithTranscriptJSON = """
        [
          {
            "id": "\(idVideo)",
            "date": "2026-12-23T02:00:04Z",
            "width": 1280,
            "height": 720,
            "sourceApp": "SnapcutTest",
            "sourceBundleID": "com.snapcut.test",
            "windowTitle": "Motion Recording",
            "ocrText": "",
            "hasEditableAnnotations": false,
            "isStarred": false,
            "mediaKind": "video",
            "mediaFilePath": "\(videoURL.path)",
            "mediaDuration": 2.0
          },
          {
            "id": "\(idTranscript)",
            "date": "2026-12-23T02:00:05Z",
            "width": 1280,
            "height": 720,
            "sourceApp": "SnapcutTest",
            "sourceBundleID": "com.snapcut.test",
            "windowTitle": "Transcript Recording",
            "ocrText": "这里点击了提交按钮 接口返回超时错误",
            "hasEditableAnnotations": false,
            "isStarred": false,
            "mediaKind": "video",
            "mediaFilePath": "\(transcriptVideoURL.path)",
            "mediaDuration": 2.0
          },
          {
            "id": "\(idSilent)",
            "date": "2026-12-23T02:00:06Z",
            "width": 1280,
            "height": 720,
            "sourceApp": "SnapcutTest",
            "sourceBundleID": "com.snapcut.test",
            "windowTitle": "Silent Recording",
            "ocrText": "",
            "hasEditableAnnotations": false,
            "isStarred": false,
            "mediaKind": "video",
            "mediaFilePath": "\(silentVideoURL.path)",
            "mediaDuration": 2.0
          }
        ]
        """
        try Data(indexWithTranscriptJSON.utf8).write(to: tempRoot.appendingPathComponent("index.json"))

        let r9Full = try await callTool(dispatcher, name: "read_capture_text", arguments: [
            "id": .string(idTranscript),
        ])
        let (t9Full, _) = try extractContentBlocks(r9Full)
        let text9Full = t9Full.joined(separator: "\n")
        try expect(text9Full.contains("口述转写 ("), "场景9 全量应包含口述转写区块，实际:\n\(text9Full)")
        try expect(text9Full.contains("纯麦离线"), "场景9 应标注纯麦离线来源，实际:\n\(text9Full)")
        try expect(text9Full.contains("这里点击了提交按钮") && text9Full.contains("接口返回超时错误"),
                   "场景9 全量应包含两段口述内容，实际:\n\(text9Full)")

        let r9Slice = try await callTool(dispatcher, name: "read_capture_text", arguments: [
            "id": .string(idTranscript),
            "start_sec": .double(0.0),
            "end_sec": .double(0.9),
        ])
        let (t9Slice, _) = try extractContentBlocks(r9Slice)
        let text9Slice = t9Slice.joined(separator: "\n")
        try expect(text9Slice.contains("这里点击了提交按钮"), "场景9 切片应保留区间内口述，实际:\n\(text9Slice)")
        try expect(!text9Slice.contains("接口返回超时错误"), "场景9 切片严禁透出区间外口述，实际:\n\(text9Slice)")

        // 场景 10：get_recording_storyboard 同步携带时间窗内口述转写区块
        print("[TestMCPDispatcherE2E] 场景 10: get_recording_storyboard 携带窗口内口述转写")
        let r10 = try await callTool(dispatcher, name: "get_recording_storyboard", arguments: [
            "id": .string(idTranscript),
            "start_sec": .double(0.0),
            "end_sec": .double(0.9),
            "max_frames": .int(4),
        ])
        let (t10, imgs10) = try extractContentBlocks(r10)
        try expect(imgs10.count == 1, "场景10 应返回 1 张分镜拼图")
        let text10 = t10.joined(separator: "\n")
        try expect(text10.contains("口述转写 ("), "场景10 分镜摘要应包含口述转写区块，实际:\n\(text10)")
        try expect(text10.contains("这里点击了提交按钮"), "场景10 分镜摘要应包含区间内口述，实际:\n\(text10)")
        try expect(!text10.contains("接口返回超时错误"), "场景10 分镜摘要严禁包含区间外口述，实际:\n\(text10)")

        // 场景 11：无音轨视频调用 read_capture_text 不输出口述区块、不报错，且写入转写缓存
        print("[TestMCPDispatcherE2E] 场景 11: 无音轨视频静默降级与缓存生效")
        let r11First = try await callTool(dispatcher, name: "read_capture_text", arguments: [
            "id": .string(idSilent),
        ])
        let (t11First, _) = try extractContentBlocks(r11First)
        let text11First = t11First.joined(separator: "\n")
        try expect(!text11First.contains("口述转写 ("), "场景11 无音轨视频不应输出口述转写区块，实际:\n\(text11First)")
        let silentTranscriptSidecar = tempRoot.appendingPathComponent("\(idSilent).transcript.json")
        try expect(fm.fileExists(atPath: silentTranscriptSidecar.path),
                   "场景11 无音轨视频首次调用后应写入转写 Sidecar 缓存")
        let r11Second = try await callTool(dispatcher, name: "read_capture_text", arguments: [
            "id": .string(idSilent),
        ])
        let (t11Second, _) = try extractContentBlocks(r11Second)
        let text11Second = t11Second.joined(separator: "\n")
        try expect(!text11Second.contains("口述转写 ("), "场景11 二次读取命中缓存同样不应输出口述转写区块")

        // 场景 12：Desktop Grab <id>.context.json 跨工具透出与敏感 URL 参数脱敏
        print("[TestMCPDispatcherE2E] 场景 12: Desktop Grab 语义上下文透出、脱敏与无 sidecar 向后兼容")
        let idContext = "20261223_100007_context"
        let idNoContext = "20261223_100008_nocontext"
        try writeSolidPNG(to: tempRoot.appendingPathComponent("\(idContext).png"), width: 160, height: 100, r: 40, g: 120, b: 200)
        try writeSolidPNG(to: tempRoot.appendingPathComponent("\(idNoContext).png"), width: 160, height: 100, r: 90, g: 90, b: 95)

        let seededContext = CaptureSemanticContextFile(
            schemaVersion: CaptureSemanticContextFile.currentSchemaVersion,
            capturedAt: Date(timeIntervalSince1970: 1_798_000_000),
            sourceApp: "Chrome",
            sourceBundleID: "com.google.Chrome",
            windowTitle: "AI Settings",
            pageURL: "https://localhost:3000/settings/ai?token=sk-live-secret123&tab=guard",
            controls: [
                CapturedUIControl(
                    role: "Button",
                    rawRole: "AXButton",
                    label: "保存配置",
                    identifier: "save-ai-btn",
                    normalizedCenterX: 0.72,
                    normalizedCenterY: 0.85,
                    isSensitive: false
                ),
                CapturedUIControl(
                    role: "Toggle",
                    rawRole: "AXCheckBox",
                    label: "自动脱敏",
                    identifier: "aiRedactSwitch",
                    normalizedCenterX: 0.65,
                    normalizedCenterY: 0.42,
                    isSensitive: false
                ),
                CapturedUIControl(
                    role: "SecureField",
                    rawRole: "AXSecureTextField",
                    label: "API Key",
                    identifier: "api-key-field",
                    normalizedCenterX: 0.50,
                    normalizedCenterY: 0.28,
                    isSensitive: true
                ),
            ]
        )
        let contextEncoder = JSONEncoder()
        contextEncoder.outputFormatting = [.sortedKeys]
        try contextEncoder.encode(seededContext).write(to: tempRoot.appendingPathComponent("\(idContext).context.json"))

        let indexWithContextJSON = """
        [
          {
            "id": "\(idContext)",
            "date": "2026-12-23T02:00:07Z",
            "width": 160,
            "height": 100,
            "sourceApp": "Chrome",
            "sourceBundleID": "com.google.Chrome",
            "windowTitle": "AI Settings",
            "ocrText": "DesktopGrabMarker",
            "hasEditableAnnotations": false,
            "isStarred": false,
            "mediaKind": "image"
          },
          {
            "id": "\(idNoContext)",
            "date": "2026-12-23T02:00:08Z",
            "width": 160,
            "height": 100,
            "sourceApp": "Notes",
            "sourceBundleID": "com.apple.Notes",
            "windowTitle": "Plain Note",
            "ocrText": "PlainNoContextMarker",
            "hasEditableAnnotations": false,
            "isStarred": false,
            "mediaKind": "image"
          }
        ]
        """
        try Data(indexWithContextJSON.utf8).write(to: tempRoot.appendingPathComponent("index.json"))

        func decodeCapturesArray(from resp: MCPJSONRPCResponse, label: String) throws -> [[String: Any]] {
            let (texts, _) = try extractContentBlocks(resp)
            let raw = texts.joined(separator: "\n")
            guard let data = raw.data(using: .utf8),
                  let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let captures = obj["captures"] as? [[String: Any]] else {
                throw TestError.fail("\(label) 返回的 JSON 无法解析 captures 数组:\n\(raw)")
            }
            return captures
        }

        // 12a. list_captures
        let r12List = try await callTool(dispatcher, name: "list_captures", arguments: ["limit": .int(10)])
        let listCaptures = try decodeCapturesArray(from: r12List, label: "场景12a list_captures")
        guard let ctxListEntry = listCaptures.first(where: { ($0["id"] as? String) == idContext }),
              let plainListEntry = listCaptures.first(where: { ($0["id"] as? String) == idNoContext }) else {
            throw TestError.fail("场景12a list_captures 缺少测试记录")
        }
        let ctxListURL = ctxListEntry["page_url"] as? String ?? ""
        try expect(ctxListURL.contains("[REDACTED]") && ctxListURL.contains("tab=guard"),
                   "场景12a list_captures page_url 未正确脱敏: \(ctxListURL)")
        try expect(!ctxListURL.contains("sk-live-secret123"),
                   "场景12a list_captures 严禁泄露原始 token: \(ctxListURL)")
        try expect((ctxListEntry["ui_control_count"] as? Int) == 3,
                   "场景12a list_captures ui_control_count 应为 3，实际: \(String(describing: ctxListEntry["ui_control_count"]))")
        try expect(plainListEntry["page_url"] == nil && plainListEntry["ui_control_count"] == nil,
                   "场景12a 无 .context.json 记录不得输出 page_url 或 ui_control_count")

        // 12b. search_visual_memory
        let r12Search = try await callTool(dispatcher, name: "search_visual_memory", arguments: [
            "query": .string("DesktopGrabMarker"),
        ])
        let searchCaptures = try decodeCapturesArray(from: r12Search, label: "场景12b search_visual_memory")
        guard let ctxSearchEntry = searchCaptures.first(where: { ($0["id"] as? String) == idContext }) else {
            throw TestError.fail("场景12b search_visual_memory 未命中 idContext")
        }
        let ctxSearchURL = ctxSearchEntry["page_url"] as? String ?? ""
        try expect(ctxSearchURL.contains("[REDACTED]") && !ctxSearchURL.contains("sk-live-secret123"),
                   "场景12b search_visual_memory page_url 脱敏失败: \(ctxSearchURL)")
        try expect((ctxSearchEntry["ui_control_count"] as? Int) == 3,
                   "场景12b search_visual_memory ui_control_count 应为 3")

        // 12c. read_capture_text
        let r12Text = try await callTool(dispatcher, name: "read_capture_text", arguments: [
            "id": .string(idContext),
        ])
        let (t12Text, _) = try extractContentBlocks(r12Text)
        let text12 = t12Text.joined(separator: "\n")
        try expect(text12.contains("desktop_grab_context:"), "场景12c read_capture_text 缺少 desktop_grab_context:")
        try expect(text12.contains("[REDACTED]") && text12.contains("tab=guard"), "场景12c read_capture_text 缺少脱敏后 URL")
        try expect(text12.contains("id=save-ai-btn") && text12.contains("id=aiRedactSwitch"), "场景12c read_capture_text 缺少控件 id")
        try expect(text12.contains("[sensitive]"), "场景12c read_capture_text 缺少 [sensitive] 标记")
        try expect(!text12.contains("sk-live-secret123"), "场景12c read_capture_text 严禁泄露原始 token")

        let r12PlainText = try await callTool(dispatcher, name: "read_capture_text", arguments: [
            "id": .string(idNoContext),
        ])
        let (t12PlainText, _) = try extractContentBlocks(r12PlainText)
        try expect(!t12PlainText.joined(separator: "\n").contains("desktop_grab_context:"),
                   "场景12c 无 .context.json 记录不得输出 desktop_grab_context:")

        // 12d. get_capture_image
        let r12Img = try await callTool(dispatcher, name: "get_capture_image", arguments: [
            "id": .string(idContext),
        ])
        let (t12Img, imgs12) = try extractContentBlocks(r12Img)
        let imgSummary12 = t12Img.joined(separator: "\n")
        try expect(imgs12.count == 1, "场景12d get_capture_image 应返回 1 张图像")
        try expect(imgSummary12.contains("desktop_grab_context:") && imgSummary12.contains("[REDACTED]") && imgSummary12.contains("id=save-ai-btn") && imgSummary12.contains("id=aiRedactSwitch") && imgSummary12.contains("[sensitive]"),
                   "场景12d get_capture_image 摘要缺少语义上下文信息:\n\(imgSummary12)")
        try expect(!imgSummary12.contains("sk-live-secret123"),
                   "场景12d get_capture_image 严禁泄露原始 token")

        let r12PlainImg = try await callTool(dispatcher, name: "get_capture_image", arguments: [
            "id": .string(idNoContext),
        ])
        let (t12PlainImg, _) = try extractContentBlocks(r12PlainImg)
        try expect(!t12PlainImg.joined(separator: "\n").contains("desktop_grab_context:"),
                   "场景12d 无 .context.json 记录 get_capture_image 不得输出 desktop_grab_context:")

        // 12e. crop_capture
        let r12Crop = try await callTool(dispatcher, name: "crop_capture", arguments: [
            "id": .string(idContext),
            "x": .double(0.1),
            "y": .double(0.1),
            "width": .double(0.6),
            "height": .double(0.6),
        ])
        let (t12Crop, cropImgs12) = try extractContentBlocks(r12Crop)
        let cropSummary12 = t12Crop.joined(separator: "\n")
        try expect(cropImgs12.count == 1, "场景12e crop_capture 应返回 1 张图像")
        try expect(cropSummary12.contains("desktop_grab_context:") && cropSummary12.contains("[REDACTED]") && cropSummary12.contains("id=save-ai-btn") && cropSummary12.contains("id=aiRedactSwitch"),
                   "场景12e crop_capture 摘要缺少语义上下文信息:\n\(cropSummary12)")
        try expect(!cropSummary12.contains("sk-live-secret123"),
                   "场景12e crop_capture 严禁泄露原始 token")

        let r12PlainCrop = try await callTool(dispatcher, name: "crop_capture", arguments: [
            "id": .string(idNoContext),
            "x": .double(0.1),
            "y": .double(0.1),
            "width": .double(0.6),
            "height": .double(0.6),
        ])
        let (t12PlainCrop, _) = try extractContentBlocks(r12PlainCrop)
        try expect(!t12PlainCrop.joined(separator: "\n").contains("desktop_grab_context:"),
                   "场景12e 无 .context.json 记录 crop_capture 不得输出 desktop_grab_context:")
    }
}
