@preconcurrency import AVFoundation
import CoreGraphics
import Darwin
import Foundation

/// Snapcut MCP JSON-RPC 2.0 请求调度器（全离线、零 AppKit、Strict Sendable）
final class MCPToolDispatcher: Sendable {
    let reader: HistoryDiskReader

    init(reader: HistoryDiskReader = HistoryDiskReader()) {
        self.reader = reader
    }

    /// 处理单条 JSON-RPC 2.0 请求；notification（`id == nil` 或 `notifications/initialized`）返回 `nil`
    func handle(_ request: MCPJSONRPCRequest) async -> MCPJSONRPCResponse? {
        if request.id == nil || request.method == "notifications/initialized" {
            return nil
        }

        switch request.method {
        case "initialize":
            let requestedVersion = request.params?["protocolVersion"]?.stringValue
            return MCPJSONRPCResponse(
                id: request.id,
                result: MCPProtocol.makeInitializeResult(requestedProtocolVersion: requestedVersion)
            )

        case "ping":
            return MCPJSONRPCResponse(id: request.id, result: .object([:]))

        case "tools/list":
            return MCPJSONRPCResponse(id: request.id, result: MCPProtocol.makeToolsListResult())

        case "tools/call":
            return await handleToolCall(request)

        default:
            return MCPJSONRPCResponse(
                id: request.id,
                error: MCPJSONRPCError(
                    code: MCPJSONRPCError.methodNotFound,
                    message: "Method not found: \(request.method)"
                )
            )
        }
    }

    // MARK: - tools/call 分发

    private func handleToolCall(_ request: MCPJSONRPCRequest) async -> MCPJSONRPCResponse {
        let params = request.params ?? [:]
        guard let rawName = params["name"]?.stringValue?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              !rawName.isEmpty else {
            return MCPJSONRPCResponse(
                id: request.id,
                error: MCPJSONRPCError(
                    code: MCPJSONRPCError.invalidParams,
                    message: "Missing required parameter: name"
                )
            )
        }

        let arguments: [String: MCPJSONValue]
        if let rawArgs = params["arguments"], rawArgs != .null {
            guard let objectArgs = rawArgs.objectValue else {
                return MCPJSONRPCResponse(
                    id: request.id,
                    error: MCPJSONRPCError(
                        code: MCPJSONRPCError.invalidParams,
                        message: "Invalid parameter 'arguments': must be an object"
                    )
                )
            }
            arguments = objectArgs
        } else {
            arguments = [:]
        }

        guard let toolName = MCPToolName(rawValue: rawName) else {
            return MCPJSONRPCResponse(
                id: request.id,
                error: MCPJSONRPCError(
                    code: MCPJSONRPCError.invalidParams,
                    message: "Unknown tool: \(rawName)"
                )
            )
        }

        do {
            let result: MCPJSONValue
            switch toolName {
            case .listCaptures:
                result = try handleListCaptures(arguments)
            case .searchVisualMemory:
                result = try handleSearchVisualMemory(arguments)
            case .getCaptureImage:
                result = try handleGetCaptureImage(arguments)
            case .cropCapture:
                result = try handleCropCapture(arguments)
            case .getRecordingStoryboard:
                result = try await handleGetRecordingStoryboard(arguments)
            case .requestUserCapture:
                result = try await handleRequestUserCapture(arguments)
            }
            return MCPJSONRPCResponse(id: request.id, result: result)
        } catch let paramError as MCPParamError {
            return MCPJSONRPCResponse(
                id: request.id,
                error: MCPJSONRPCError(
                    code: MCPJSONRPCError.invalidParams,
                    message: paramError.description
                )
            )
        } catch {
            return MCPJSONRPCResponse(
                id: request.id,
                result: MCPProtocol.makeTextToolResult(
                    "Tool execution failed: \(error.localizedDescription)",
                    isError: true
                )
            )
        }
    }

    // MARK: - 1. list_captures

    private func handleListCaptures(_ arguments: [String: MCPJSONValue]) throws -> MCPJSONValue {
        let kindFilter = try parseKindFilter(in: arguments)
        let appFilter = normalizedOptionalString("app", in: arguments)
        let limit = MCPProtocol.parseLimit(in: arguments, defaultValue: 10, maxValue: 30)

        let records = reader.loadRecords().filter { record in
            switch kindFilter {
            case .all:
                break
            case .image:
                guard record.mediaKind == .image else { return false }
            case .video:
                guard record.isMediaRecording else { return false }
            }

            if let appFilter, !matchesAppFilter(record, filter: appFilter) {
                return false
            }
            return true
        }

        let sliced = Array(records.prefix(limit))
        let items = sliced.map { makeCaptureMetadataJSON($0) }
        let payload: MCPJSONValue = .object([
            "captures": .array(items),
            "count": .int(items.count),
            "total": .int(records.count),
        ])
        return MCPProtocol.makeTextToolResult(encodeCompactJSONString(payload))
    }

    // MARK: - 2. search_visual_memory

    private func handleSearchVisualMemory(_ arguments: [String: MCPJSONValue]) throws -> MCPJSONValue {
        let query = try MCPProtocol.requireString("query", in: arguments)
        let appFilter = normalizedOptionalString("app", in: arguments)
        let starredOnly = arguments["starred_only"]?.boolValue ?? false
        let limit = MCPProtocol.parseLimit(in: arguments, defaultValue: 10, maxValue: 30)

        let records = reader.loadRecords()
        var matches = HistorySearch.filter(
            records,
            criteria: HistoryFilterCriteria(
                query: query,
                starredOnly: starredOnly,
                sourceApp: nil
            )
        )
        if let appFilter {
            matches = matches.filter { matchesAppFilter($0.record, filter: appFilter) }
        }

        let sliced = Array(matches.prefix(limit))
        let items = sliced.map { match in
            makeCaptureMetadataJSON(
                match.record,
                matchedSnippet: match.matchedSnippet,
                includeMatchedSnippet: true
            )
        }
        let payload: MCPJSONValue = .object([
            "query": .string(query),
            "captures": .array(items),
            "count": .int(items.count),
            "total": .int(matches.count),
        ])
        return MCPProtocol.makeTextToolResult(encodeCompactJSONString(payload))
    }

    // MARK: - 3. get_capture_image

    private func handleGetCaptureImage(_ arguments: [String: MCPJSONValue]) throws -> MCPJSONValue {
        let id = try MCPProtocol.requireString("id", in: arguments)
        let tier = try parseQualityTier(in: arguments)
        let includeAnnotations = arguments["include_annotations"]?.boolValue ?? true
        return fetchCaptureImageResult(
            id: id,
            tier: tier,
            includeAnnotations: includeAnnotations
        )
    }

    private func fetchCaptureImageResult(
        id: String,
        tier: AIImageQualityTier,
        includeAnnotations: Bool
    ) -> MCPJSONValue {
        guard let record = reader.loadRecord(id: id) else {
            return MCPProtocol.makeTextToolResult("Capture not found: \(id)", isError: true)
        }
        guard let loaded = reader.loadCGImageWithOrigin(for: record, includeAnnotations: includeAnnotations) else {
            return MCPProtocol.makeTextToolResult(
                "Image file missing or unreadable for capture: \(id)",
                isError: true
            )
        }
        let cgImage = loaded.image
        guard let encoded = reader.optimizeForMCP(cgImage, tier: tier) else {
            return MCPProtocol.makeTextToolResult(
                "Failed to encode image for capture: \(id)",
                isError: true
            )
        }

        reader.appendMCPAuditRecord(
            AISavingsRecord(
                channel: .mcp,
                targetHostName: "MCP",
                tier: tier,
                originalWidth: cgImage.width,
                originalHeight: cgImage.height,
                optimizedWidth: encoded.width,
                optimizedHeight: encoded.height,
                originalBytes: reader.fileSizeBytes(for: record, usedCleanBase: loaded.usedCleanBase),
                optimizedBytes: encoded.byteCount,
                originalTokens: AIExportPolicy.estimateTokens(width: cgImage.width, height: cgImage.height),
                optimizedTokens: encoded.estimatedTokens
            )
        )

        var summaryLines: [String] = [
            "capture_id: \(record.id)",
            "kind: \(record.mediaKind.rawValue) | source_app: \(record.sourceApp ?? "unknown") | original: \(record.width)x\(record.height) | exported: \(encoded.width)x\(encoded.height) (\(encoded.mimeType), ~\(encoded.estimatedTokens) tokens)",
        ]
        if let title = record.windowTitle?.trimmingCharacters(in: .whitespacesAndNewlines),
           !title.isEmpty {
            summaryLines.append("window_title: \(title)")
        }
        if includeAnnotations {
            if let payload = reader.loadAnnotations(for: record.id),
               let manifest = AnnotationManifestFormatter.format(
                   annotations: payload.annotations,
                   canvasSize: payload.canvasSize,
                   sourceApp: record.sourceApp,
                   windowTitle: record.windowTitle,
                   scale: payload.canvasSize.width > 0
                       ? max(1, CGFloat(cgImage.width) / payload.canvasSize.width)
                       : 1.0
               ) {
                summaryLines.append(manifest)
            }
        } else if record.hasEditableAnnotations {
            if loaded.usedCleanBase {
                summaryLines.append("annotations: excluded (clean base image)")
            } else {
                summaryLines.append("annotations: excluded from text (clean base image unavailable, returned baked image)")
            }
        }

        return MCPProtocol.makeImageAndTextToolResult(
            base64Data: encoded.base64,
            mimeType: encoded.mimeType,
            summaryText: summaryLines.joined(separator: "\n")
        )
    }

    // MARK: - 4. crop_capture

    private func handleCropCapture(_ arguments: [String: MCPJSONValue]) throws -> MCPJSONValue {
        let id = try MCPProtocol.requireString("id", in: arguments)
        let normalizedRect = try MCPProtocol.parseNormalizedCropRect(in: arguments)
        let tier = try parseQualityTier(in: arguments)

        guard let record = reader.loadRecord(id: id) else {
            return MCPProtocol.makeTextToolResult("Capture not found: \(id)", isError: true)
        }
        guard let cgImage = reader.loadCGImage(for: record) else {
            return MCPProtocol.makeTextToolResult(
                "Image file missing or unreadable for capture: \(id)",
                isError: true
            )
        }
        let cropRect = AIExportPolicy.resolveCropRect(
            normalized: normalizedRect,
            pixelWidth: cgImage.width,
            pixelHeight: cgImage.height
        )
        guard let encoded = reader.cropForMCP(cgImage, normalizedRect: normalizedRect, tier: tier) else {
            return MCPProtocol.makeTextToolResult(
                "Failed to crop or encode image for capture: \(id)",
                isError: true
            )
        }

        let cropWidth = Int(cropRect.width)
        let cropHeight = Int(cropRect.height)
        reader.appendMCPAuditRecord(
            AISavingsRecord(
                channel: .mcp,
                targetHostName: "MCP",
                tier: tier,
                originalWidth: cropWidth,
                originalHeight: cropHeight,
                optimizedWidth: encoded.width,
                optimizedHeight: encoded.height,
                originalBytes: nil,
                optimizedBytes: encoded.byteCount,
                originalTokens: AIExportPolicy.estimateTokens(width: cropWidth, height: cropHeight),
                optimizedTokens: encoded.estimatedTokens
            )
        )

        let summary = String(
            format: "capture_id: %@\ncrop_normalized: (x=%.3f, y=%.3f, w=%.3f, h=%.3f)\nexported: %dx%d (%@, ~%d tokens)",
            record.id,
            normalizedRect.origin.x,
            normalizedRect.origin.y,
            normalizedRect.size.width,
            normalizedRect.size.height,
            encoded.width,
            encoded.height,
            encoded.mimeType,
            encoded.estimatedTokens
        )
        return MCPProtocol.makeImageAndTextToolResult(
            base64Data: encoded.base64,
            mimeType: encoded.mimeType,
            summaryText: summary
        )
    }

    // MARK: - 5. get_recording_storyboard

    private func handleGetRecordingStoryboard(_ arguments: [String: MCPJSONValue]) async throws -> MCPJSONValue {
        let id = try MCPProtocol.requireString("id", in: arguments)
        let startSec = try parseOptionalNonNegativeNumber("start_sec", in: arguments)
        let endSec = try parseOptionalNonNegativeNumber("end_sec", in: arguments)
        if let startSec, let endSec, endSec <= startSec {
            throw MCPParamError.invalidValue("end_sec", "must be greater than start_sec")
        }

        let rawMaxFrames = arguments["max_frames"]?.intValue ?? 6
        let maxFrames = min(8, max(2, rawMaxFrames))
        let showClicks = arguments["show_clicks"]?.boolValue ?? true

        guard let record = reader.loadRecord(id: id) else {
            return MCPProtocol.makeTextToolResult("Capture not found: \(id)", isError: true)
        }
        guard record.mediaKind == .video || record.mediaKind == .gif else {
            return MCPProtocol.makeTextToolResult(
                "Capture \(id) is not a video or GIF recording (kind: \(record.mediaKind.rawValue))",
                isError: true
            )
        }
        guard let mediaPath = record.mediaFilePath,
              !mediaPath.isEmpty,
              FileManager.default.fileExists(atPath: mediaPath) else {
            return MCPProtocol.makeTextToolResult(
                "Recording media file missing on disk for capture: \(id)",
                isError: true
            )
        }

        let mediaURL = URL(fileURLWithPath: mediaPath)
        let output: StoryboardOutput
        if record.mediaKind == .gif {
            output = try await VideoStoryboardGenerator.generateGIFStoryboard(
                sourceURL: mediaURL,
                maxFrames: maxFrames,
                sourceApp: record.sourceApp,
                tier: .standard
            )
        } else {
            let asset = AVURLAsset(url: mediaURL)
            let assetDuration = (try? await asset.load(.duration).seconds) ?? 0
            let totalDuration: TimeInterval
            if assetDuration.isFinite && assetDuration > 0 {
                totalDuration = assetDuration
            } else if let recordedDuration = record.mediaDuration, recordedDuration.isFinite, recordedDuration > 0 {
                totalDuration = recordedDuration
            } else {
                totalDuration = 0
            }

            guard totalDuration > 0 else {
                return MCPProtocol.makeTextToolResult(
                    "Unable to determine duration for recording: \(id)",
                    isError: true
                )
            }

            if let startSec, startSec >= totalDuration {
                return MCPProtocol.makeTextToolResult(
                    String(format: "start_sec (%.2fs) exceeds recording duration (%.2fs)", startSec, totalDuration),
                    isError: true
                )
            }

            let resolvedStart = startSec ?? 0
            let resolvedEnd = min(totalDuration, endSec ?? totalDuration)
            let range = VideoTrimRange(
                start: resolvedStart,
                end: resolvedEnd,
                totalDuration: totalDuration
            )

            let telemetry = reader.loadTelemetry(for: id)
            output = try await VideoStoryboardGenerator.generate(
                sourceURL: mediaURL,
                range: range,
                maxFrames: maxFrames,
                events: telemetry?.events ?? [],
                precomputedDeltas: nil,
                showClickMarkers: showClicks,
                sourceApp: record.sourceApp,
                tier: .standard
            )
        }

        guard let encoded = reader.optimizeForMCP(output.image, tier: .standard) else {
            return MCPProtocol.makeTextToolResult(
                "Failed to encode storyboard image for capture: \(id)",
                isError: true
            )
        }

        let mediaFileSizeBytes: Int?
        if let recordedSize = record.mediaFileSizeBytes, recordedSize > 0 {
            mediaFileSizeBytes = Int(clamping: recordedSize)
        } else if let attrs = try? FileManager.default.attributesOfItem(atPath: mediaPath),
                  let sizeNum = attrs[.size] as? NSNumber,
                  sizeNum.intValue > 0 {
            mediaFileSizeBytes = sizeNum.intValue
        } else {
            mediaFileSizeBytes = nil
        }

        let frameCount = max(1, output.frames.count)
        let frameWidth = max(1, record.width)
        let frameHeight = max(1, record.height)
        reader.appendMCPAuditRecord(
            AISavingsRecord(
                channel: .mcp,
                targetHostName: "MCP",
                tier: .standard,
                originalWidth: record.width,
                originalHeight: record.height,
                optimizedWidth: encoded.width,
                optimizedHeight: encoded.height,
                originalBytes: mediaFileSizeBytes,
                optimizedBytes: encoded.byteCount,
                originalTokens: frameCount * AIExportPolicy.estimateTokens(width: frameWidth, height: frameHeight),
                optimizedTokens: encoded.estimatedTokens,
                itemCount: output.frames.count
            )
        )

        let summaryText = output.timelineSummary.hasPrefix("capture_id:")
            ? output.timelineSummary
            : "capture_id: \(record.id)\n" + output.timelineSummary

        return MCPProtocol.makeImageAndTextToolResult(
            base64Data: encoded.base64,
            mimeType: encoded.mimeType,
            summaryText: summaryText
        )
    }

    // MARK: - 6. request_user_capture

    private func handleRequestUserCapture(_ arguments: [String: MCPJSONValue]) async throws -> MCPJSONValue {
        let hint = normalizedOptionalString("hint", in: arguments)
        let mode = try parseCaptureMode(in: arguments)
        let timeoutSec = MCPProtocol.clampTimeoutSeconds(arguments["timeout_sec"]?.intValue)

        let ipcRequest = MCPCaptureIPCRequest(
            requestID: UUID().uuidString,
            hint: hint,
            mode: mode,
            timeoutSeconds: timeoutSec
        )

        let outcome = await Self.sendCaptureIPCRequest(
            ipcRequest,
            socketPath: reader.socketURL.path
        )

        switch outcome {
        case .unavailable:
            let payload: MCPJSONValue = .object([
                "status": .string("unavailable"),
                "message": .string("Snapcut 本地 MCP 未开启或主程序未运行。请在 Snapcut 设置 → AI 工作流中开启「本地只读 MCP」。"),
            ])
            return MCPProtocol.makeTextToolResult(encodeCompactJSONString(payload))

        case .transportError(let message):
            let payload: MCPJSONValue = .object([
                "status": .string("error"),
                "message": .string(message),
            ])
            return MCPProtocol.makeTextToolResult(encodeCompactJSONString(payload))

        case .response(let ipcResponse):
            if ipcResponse.status == "ok",
               let captureID = ipcResponse.captureID?.trimmingCharacters(in: .whitespacesAndNewlines),
               !captureID.isEmpty {
                // 主 App 写入 index.json 走后台串行链，短重试窗口避免竞态读空
                var loadedRecord: HistoryRecord?
                for attempt in 0..<10 {
                    if let record = reader.loadRecord(id: captureID) {
                        loadedRecord = record
                        break
                    }
                    if attempt < 9 {
                        try? await Task.sleep(nanoseconds: 50_000_000)
                    }
                }
                if mode == "recording" || loadedRecord?.isMediaRecording == true {
                    return try await handleGetRecordingStoryboard(["id": .string(captureID)])
                }
                return fetchCaptureImageResult(
                    id: captureID,
                    tier: .standard,
                    includeAnnotations: true
                )
            }

            var fields: [String: MCPJSONValue] = [
                "status": .string(ipcResponse.status),
            ]
            if let captureID = ipcResponse.captureID {
                fields["capture_id"] = .string(captureID)
            }
            if let errorMessage = ipcResponse.errorMessage, !errorMessage.isEmpty {
                fields["message"] = .string(errorMessage)
            } else if ipcResponse.status == "cancelled" {
                fields["message"] = .string("用户取消了本次捕获。")
            } else if ipcResponse.status == "busy" {
                fields["message"] = .string("Snapcut 当前已有进行中的捕获会话，请稍后再试。")
            }
            return MCPProtocol.makeTextToolResult(encodeCompactJSONString(.object(fields)))
        }
    }

    // MARK: - 参数解析辅助

    private enum CaptureKindFilter {
        case all
        case image
        case video
    }

    private func parseKindFilter(in arguments: [String: MCPJSONValue]) throws -> CaptureKindFilter {
        guard let rawValue = arguments["kind"], rawValue != .null else {
            return .all
        }
        guard let str = rawValue.stringValue?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased() else {
            throw MCPParamError.invalidValue("kind", "must be a string")
        }
        switch str {
        case "", "all":
            return .all
        case "image":
            return .image
        case "video":
            return .video
        default:
            throw MCPParamError.invalidValue("kind", "must be one of: all, image, video")
        }
    }

    private func parseQualityTier(in arguments: [String: MCPJSONValue]) throws -> AIImageQualityTier {
        guard let rawValue = arguments["quality"], rawValue != .null else {
            return .standard
        }
        guard let str = rawValue.stringValue?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased() else {
            throw MCPParamError.invalidValue("quality", "must be a string")
        }
        switch str {
        case "", "standard":
            return .standard
        case "compact":
            return .compact
        default:
            throw MCPParamError.invalidValue("quality", "must be 'standard' or 'compact'")
        }
    }

    private func parseCaptureMode(in arguments: [String: MCPJSONValue]) throws -> String {
        guard let rawValue = arguments["mode"], rawValue != .null else {
            return "region"
        }
        guard let str = rawValue.stringValue?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased() else {
            throw MCPParamError.invalidValue("mode", "must be a string")
        }
        switch str {
        case "", "region":
            return "region"
        case "recording":
            return "recording"
        default:
            throw MCPParamError.invalidValue("mode", "must be 'region' or 'recording'")
        }
    }

    private func parseOptionalNonNegativeNumber(
        _ key: String,
        in arguments: [String: MCPJSONValue]
    ) throws -> Double? {
        guard let rawValue = arguments[key], rawValue != .null else {
            return nil
        }
        guard let number = rawValue.doubleValue, number.isFinite else {
            throw MCPParamError.invalidValue(key, "must be a finite number")
        }
        guard number >= 0 else {
            throw MCPParamError.invalidValue(key, "must be >= 0")
        }
        return number
    }

    private func matchesAppFilter(_ record: HistoryRecord, filter: String) -> Bool {
        (record.sourceApp?.localizedCaseInsensitiveContains(filter) == true)
            || (record.sourceBundleID?.localizedCaseInsensitiveContains(filter) == true)
    }

    private func normalizedOptionalString(
        _ key: String,
        in arguments: [String: MCPJSONValue]
    ) -> String? {
        guard let raw = arguments[key]?.stringValue?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else {
            return nil
        }
        return raw
    }

    // MARK: - 元数据与标注摘要格式化

    private func makeCaptureMetadataJSON(
        _ record: HistoryRecord,
        matchedSnippet: String? = nil,
        includeMatchedSnippet: Bool = false
    ) -> MCPJSONValue {
        let isoFormatter = ISO8601DateFormatter()
        let annotationCount: Int
        if record.hasEditableAnnotations, let payload = reader.loadAnnotations(for: record.id) {
            annotationCount = payload.annotations.count
        } else {
            annotationCount = 0
        }

        let eventCount: Int
        if record.isMediaRecording, let telemetry = reader.loadTelemetry(for: record.id) {
            eventCount = telemetry.events.count
        } else {
            eventCount = 0
        }

        var fields: [String: MCPJSONValue] = [
            "id": .string(record.id),
            "created_at": .string(isoFormatter.string(from: record.createdAt)),
            "kind": .string(record.mediaKind.rawValue),
            "source_app": record.sourceApp.map(MCPJSONValue.string) ?? .null,
            "source_bundle_id": record.sourceBundleID.map(MCPJSONValue.string) ?? .null,
            "window_title": record.windowTitle.map(MCPJSONValue.string) ?? .null,
            "dimensions": .string("\(record.width)x\(record.height)"),
            "ocr_preview": .string(Self.makeOCRPreview(record.ocrText, maxLength: 140)),
            "annotation_count": .int(annotationCount),
            "duration": record.mediaDuration.map(MCPJSONValue.double) ?? .null,
            "event_count": .int(eventCount),
            "is_starred": .bool(record.isStarred),
        ]

        if includeMatchedSnippet {
            fields["matched_snippet"] = matchedSnippet.map(MCPJSONValue.string) ?? .null
        }
        return .object(fields)
    }

    private static func makeOCRPreview(_ text: String, maxLength: Int) -> String {
        let collapsed = text
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
        guard collapsed.count > maxLength else {
            return collapsed
        }
        guard maxLength > 1 else {
            return String(collapsed.prefix(max(0, maxLength)))
        }
        return String(collapsed.prefix(maxLength - 1)) + "…"
    }

    private func encodeCompactJSONString(_ value: MCPJSONValue) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(value),
              let str = String(data: data, encoding: .utf8) else {
            return "{}"
        }
        return str
    }

    // MARK: - POSIX AF_UNIX IPC 客户端

    private enum IPCOutcome: Sendable {
        case unavailable
        case transportError(String)
        case response(MCPCaptureIPCResponse)
    }

    private static func sendCaptureIPCRequest(
        _ request: MCPCaptureIPCRequest,
        socketPath: String
    ) async -> IPCOutcome {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let outcome = sendCaptureIPCRequestSync(request, socketPath: socketPath)
                continuation.resume(returning: outcome)
            }
        }
    }

    private static func sendCaptureIPCRequestSync(
        _ request: MCPCaptureIPCRequest,
        socketPath: String
    ) -> IPCOutcome {
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            return .transportError("Failed to create Unix domain socket (errno=\(errno))")
        }
        defer { Darwin.close(fd) }

        var noSigPipe: Int32 = 1
        _ = Darwin.setsockopt(
            fd,
            SOL_SOCKET,
            SO_NOSIGPIPE,
            &noSigPipe,
            socklen_t(MemoryLayout<Int32>.size)
        )

        var sendTimeout = timeval(tv_sec: 5, tv_usec: 0)
        _ = Darwin.setsockopt(
            fd,
            SOL_SOCKET,
            SO_SNDTIMEO,
            &sendTimeout,
            socklen_t(MemoryLayout<timeval>.size)
        )

        var recvTimeout = timeval(tv_sec: max(10, request.timeoutSeconds + 5), tv_usec: 0)
        _ = Darwin.setsockopt(
            fd,
            SOL_SOCKET,
            SO_RCVTIMEO,
            &recvTimeout,
            socklen_t(MemoryLayout<timeval>.size)
        )

        var addr = sockaddr_un()
        addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        addr.sun_family = sa_family_t(AF_UNIX)

        let pathBytes = Array(socketPath.utf8)
        let maxSunPath = MemoryLayout.size(ofValue: addr.sun_path)
        guard pathBytes.count < maxSunPath else {
            return .transportError("Socket path exceeds sun_path limit")
        }

        withUnsafeMutablePointer(to: &addr.sun_path) { sunPathPtr in
            sunPathPtr.withMemoryRebound(to: CChar.self, capacity: maxSunPath) { cStr in
                pathBytes.withUnsafeBytes { rawBuf in
                    if let base = rawBuf.baseAddress {
                        memcpy(cStr, base, pathBytes.count)
                    }
                }
                cStr[pathBytes.count] = 0
            }
        }

        let connectResult = withUnsafePointer(to: &addr) { addrPtr in
            addrPtr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.connect(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }

        guard connectResult == 0 else {
            let err = errno
            if err == ENOENT || err == ECONNREFUSED || err == ENOTSOCK {
                return .unavailable
            }
            return .transportError("Failed to connect to Snapcut MCP socket (errno=\(err))")
        }

        let requestLineData: Data
        do {
            requestLineData = try MCPProtocol.encodeLine(request)
        } catch {
            return .transportError("Failed to encode IPC request: \(error.localizedDescription)")
        }

        let writeOK = requestLineData.withUnsafeBytes { rawBuf -> Bool in
            guard let base = rawBuf.baseAddress else { return false }
            var offset = 0
            let total = rawBuf.count
            while offset < total {
                let sent = Darwin.send(fd, base.advanced(by: offset), total - offset, 0)
                if sent > 0 {
                    offset += sent
                } else if sent < 0 && errno == EINTR {
                    continue
                } else {
                    return false
                }
            }
            return true
        }

        guard writeOK else {
            return .transportError("Failed to write IPC request (errno=\(errno))")
        }

        var responseBuffer = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)
        while true {
            let bytesRead = chunk.withUnsafeMutableBytes { rawBuf -> Int in
                guard let base = rawBuf.baseAddress else { return -1 }
                return Darwin.recv(fd, base, rawBuf.count, 0)
            }

            if bytesRead > 0 {
                if let newlineIndex = chunk[0..<bytesRead].firstIndex(of: 0x0A) {
                    responseBuffer.append(contentsOf: chunk[0..<newlineIndex])
                    if responseBuffer.last == 0x0D {
                        responseBuffer.removeLast()
                    }
                    break
                }
                responseBuffer.append(contentsOf: chunk[0..<bytesRead])
                if responseBuffer.count > 64 * 1024 {
                    return .transportError("IPC response exceeded maximum size")
                }
                continue
            }

            if bytesRead == 0 {
                break
            }

            let err = errno
            if err == EINTR {
                continue
            }
            if err == EAGAIN || err == EWOULDBLOCK {
                return .transportError("Timed out waiting for Snapcut capture response")
            }
            return .transportError("Failed reading IPC response (errno=\(err))")
        }

        guard !responseBuffer.isEmpty,
              let ipcResponse = try? JSONDecoder().decode(MCPCaptureIPCResponse.self, from: responseBuffer) else {
            return .transportError("Invalid IPC response from Snapcut")
        }
        return .response(ipcResponse)
    }
}
