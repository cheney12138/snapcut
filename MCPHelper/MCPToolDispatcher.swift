@preconcurrency import AVFoundation
import CoreGraphics
import Darwin
import Foundation
import ImageIO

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
            case .readCaptureText:
                result = try await handleReadCaptureText(arguments)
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
        let sinceMinutes = try MCPProtocol.parseOptionalNonNegativeNumber("since_minutes", in: arguments)
        let hasText = try MCPProtocol.parseOptionalBool("has_text", in: arguments)
        let hasAnnotations = try MCPProtocol.parseOptionalBool("has_annotations", in: arguments)
        let starredOnly = try MCPProtocol.parseOptionalBool("starred_only", in: arguments) ?? false
        let textMode = try MCPProtocol.parseTextMode(in: arguments, defaultValue: .preview)
        let limit = MCPProtocol.parseLimit(in: arguments, defaultValue: 10, maxValue: 30)
        let beforeCursor = try MCPProtocol.parseOptionalBeforeCursor(in: arguments)
        let offset = try MCPProtocol.parseOptionalOffset(in: arguments)
        let now = Date()

        let allRecords = reader.loadRecords()
        let filteredRecords = allRecords.filter { record in
            matchesKind(record, kind: kindFilter)
                && matchesCommonFilters(
                    record,
                    app: appFilter,
                    sinceMinutes: sinceMinutes,
                    hasText: hasText,
                    hasAnnotations: hasAnnotations,
                    starredOnly: starredOnly,
                    now: now
                )
        }
        let records = try applyBeforeCursor(beforeCursor, to: filteredRecords, allRecords: allRecords)

        let total = records.count
        let sliced = Array(records.dropFirst(offset).prefix(limit))
        let hasMore = (offset + sliced.count) < total
        let nextBefore: String? = hasMore ? sliced.last?.id : nil
        let items = sliced.map { makeCaptureMetadataJSON($0, textMode: textMode) }
        let payload: MCPJSONValue = .object([
            "captures": .array(items),
            "count": .int(items.count),
            "total": .int(total),
            "has_more": .bool(hasMore),
            "next_before": nextBefore.map(MCPJSONValue.string) ?? .null,
        ])
        return MCPProtocol.makeTextToolResult(encodeCompactJSONString(payload))
    }

    // MARK: - 2. search_visual_memory

    private func handleSearchVisualMemory(_ arguments: [String: MCPJSONValue]) throws -> MCPJSONValue {
        let query = try MCPProtocol.requireString("query", in: arguments)
        let appFilter = normalizedOptionalString("app", in: arguments)
        let starredOnly = try MCPProtocol.parseOptionalBool("starred_only", in: arguments) ?? false
        let sinceMinutes = try MCPProtocol.parseOptionalNonNegativeNumber("since_minutes", in: arguments)
        let hasAnnotations = try MCPProtocol.parseOptionalBool("has_annotations", in: arguments)
        let textMode = try MCPProtocol.parseTextMode(in: arguments, defaultValue: .preview)
        let limit = MCPProtocol.parseLimit(in: arguments, defaultValue: 10, maxValue: 30)
        let beforeCursor = try MCPProtocol.parseOptionalBeforeCursor(in: arguments)
        let offset = try MCPProtocol.parseOptionalOffset(in: arguments)
        let now = Date()

        let allRecords = reader.loadRecords()
        let beforePredicate = try makeBeforePredicate(beforeCursor, allRecords: allRecords)
        let matches = HistorySearch.filter(
            allRecords,
            criteria: HistoryFilterCriteria(
                query: query,
                starredOnly: starredOnly,
                sourceApp: nil
            )
        ).filter { match in
            matchesCommonFilters(
                match.record,
                app: appFilter,
                sinceMinutes: sinceMinutes,
                hasText: nil,
                hasAnnotations: hasAnnotations,
                starredOnly: starredOnly,
                now: now
            ) && (beforePredicate?(match.record) ?? true)
        }

        let total = matches.count
        let sliced = Array(matches.dropFirst(offset).prefix(limit))
        let hasMore = (offset + sliced.count) < total
        let nextOffset: Int? = hasMore ? (offset + sliced.count) : nil
        let items = sliced.map { match in
            makeCaptureMetadataJSON(
                match.record,
                textMode: textMode,
                matchedSnippet: match.matchedSnippet,
                includeMatchedSnippet: true
            )
        }
        let payload: MCPJSONValue = .object([
            "query": .string(query),
            "captures": .array(items),
            "count": .int(items.count),
            "total": .int(total),
            "offset": .int(offset),
            "has_more": .bool(hasMore),
            "next_offset": nextOffset.map(MCPJSONValue.int) ?? .null,
        ])
        return MCPProtocol.makeTextToolResult(encodeCompactJSONString(payload))
    }

    // MARK: - 3. read_capture_text

    private func handleReadCaptureText(_ arguments: [String: MCPJSONValue]) async throws -> MCPJSONValue {
        let includeAnnotations = try MCPProtocol.parseOptionalBool("include_annotations", in: arguments) ?? true
        let refreshOCR = try MCPProtocol.parseOptionalBool("refresh_ocr", in: arguments) ?? false
        let startSec = try MCPProtocol.parseOptionalNonNegativeNumber("start_sec", in: arguments)
        let endSec = try MCPProtocol.parseOptionalNonNegativeNumber("end_sec", in: arguments)
        if let startSec, let endSec, endSec <= startSec {
            throw MCPParamError.invalidValue("end_sec", "must be greater than start_sec")
        }
        let includeFrameTable = try MCPProtocol.parseOptionalBool("include_frame_table", in: arguments) ?? false

        if let filePath = try MCPProtocol.parseOptionalLocalMediaFilePath(
            in: arguments,
            homeDirectoryPath: FileManager.default.homeDirectoryForCurrentUser.path
        ) {
            switch resolveLocalMediaFile(at: filePath) {
            case .error(let message):
                return MCPProtocol.makeTextToolResult(message, isError: true)
            case .ready(let info):
                if let matchedRecord = info.matchedRecord {
                    return try await readCaptureTextResult(
                        for: matchedRecord,
                        explicitFilePath: info.path,
                        includeAnnotations: includeAnnotations,
                        refreshOCR: refreshOCR,
                        startSec: startSec,
                        endSec: endSec,
                        includeFrameTable: includeFrameTable
                    )
                }
                return try await readExternalMediaTextResult(
                    for: info,
                    startSec: startSec,
                    endSec: endSec,
                    includeFrameTable: includeFrameTable
                )
            }
        }

        let resolved = try resolveTargetRecord(arguments: arguments, defaultKind: .all)
        guard let record = resolved.record else {
            return MCPProtocol.makeTextToolResult(
                resolved.errorMessage ?? "Capture not found",
                isError: true
            )
        }

        return try await readCaptureTextResult(
            for: record,
            explicitFilePath: nil,
            includeAnnotations: includeAnnotations,
            refreshOCR: refreshOCR,
            startSec: startSec,
            endSec: endSec,
            includeFrameTable: includeFrameTable
        )
    }

    private func readCaptureTextResult(
        for record: HistoryRecord,
        explicitFilePath: String?,
        includeAnnotations: Bool,
        refreshOCR: Bool,
        startSec: Double?,
        endSec: Double?,
        includeFrameTable: Bool
    ) async throws -> MCPJSONValue {
        let isoFormatter = ISO8601DateFormatter()
        let createdAtLocal = MCPProtocol.formatLocalISO8601(record.createdAt)

        if record.mediaKind == .gif {
            let durationText = record.mediaDuration.map { String(format: "%.2fs", $0) } ?? "unknown"
            let eventCount = reader.loadTelemetry(for: record.id)?.events.count ?? 0
            var lines = [
                "capture_id: \(record.id)",
                "created_at: \(isoFormatter.string(from: record.createdAt))",
                "created_at_local: \(createdAtLocal)",
                "kind: \(record.mediaKind.rawValue)",
                "dimensions: \(record.width)x\(record.height)",
                "duration: \(durationText)",
                "event_count: \(eventCount)",
            ]
            if let explicitFilePath {
                lines.insert("file_path: \(explicitFilePath)", at: 1)
            }
            lines.append("This capture is a GIF recording and has no static OCR text. Call get_recording_storyboard(id: \"\(record.id)\") to inspect its keyframes.")
            return MCPProtocol.makeTextToolResult(lines.joined(separator: "\n"))
        }

        if record.mediaKind == .video {
            let resolvedMediaPath = explicitFilePath ?? record.mediaFilePath
            guard let mediaPath = resolvedMediaPath,
                  !mediaPath.isEmpty,
                  FileManager.default.fileExists(atPath: mediaPath) else {
                return MCPProtocol.makeTextToolResult(
                    "Recording media file missing on disk for capture: \(record.id)",
                    isError: true
                )
            }
            let mediaURL = URL(fileURLWithPath: mediaPath)
            let videoContext = try await prepareVideoContext(
                mediaURL: mediaURL,
                fallbackDuration: record.mediaDuration,
                startSec: startSec,
                endSec: endSec,
                failureLabel: "recording: \(record.id)",
                useExternalCache: false
            )
            let effectiveRange: VideoTrimRange
            let diagnostics: RecordingMotionDiagnostics
            switch videoContext {
            case .error(let message):
                return MCPProtocol.makeTextToolResult(message, isError: true)
            case .ready(let range, let resolvedDiagnostics):
                effectiveRange = range
                diagnostics = resolvedDiagnostics
            }

            let telemetryEvents = reader.loadTelemetry(for: record.id)?.events ?? []
            let transcript = await resolveVideoTranscript(
                record: record,
                mediaURL: mediaURL,
                useExternalCache: false
            )
            let summaryBody = RecordingMotionAnalyzer.renderSummaryText(
                diagnostics: diagnostics,
                range: effectiveRange,
                events: telemetryEvents,
                sourceApp: record.sourceApp,
                captureID: record.id,
                includeFrameTable: includeFrameTable,
                transcript: transcript
            )
            var headerLine = "capture_id: \(record.id) | created_at: \(isoFormatter.string(from: record.createdAt)) | created_at_local: \(createdAtLocal)"
            if let explicitFilePath {
                headerLine += " | file_path: \(explicitFilePath)"
            }
            let responseText = headerLine + "\n" + summaryBody

            let mediaFileSizeBytes = resolveMediaFileSizeBytes(for: record, mediaPath: mediaPath)
            let baselineTokens = RecordingMotionAnalyzer.baselineVisionTokens(
                durationSeconds: effectiveRange.trimmedDuration,
                pixelWidth: diagnostics.pixelWidth,
                pixelHeight: diagnostics.pixelHeight
            )
            let hasSpeech = transcript?.hasSpeech == true
            let detailNote: String
            if hasSpeech {
                detailNote = includeFrameTable ? "逐帧运动+口述 · 0 视觉 tok" : "运动+口述 · 0 视觉 tok"
            } else {
                detailNote = includeFrameTable ? "逐帧运动表 · 0 视觉 tok" : "运动体检 · 0 视觉 tok"
            }
            reader.appendMCPAuditRecord(
                AISavingsRecord(
                    channel: .mcp,
                    targetHostName: "MCP",
                    tier: .standard,
                    originalWidth: diagnostics.pixelWidth,
                    originalHeight: diagnostics.pixelHeight,
                    optimizedWidth: 0,
                    optimizedHeight: 0,
                    originalBytes: mediaFileSizeBytes,
                    optimizedBytes: responseText.utf8.count,
                    originalTokens: baselineTokens,
                    optimizedTokens: 0,
                    itemCount: max(1, diagnostics.activeSegments.count),
                    mediaKind: .recording,
                    detailNote: detailNote
                )
            )
            return MCPProtocol.makeTextToolResult(responseText)
        }

        let needsAnnotationPayload = includeAnnotations || refreshOCR || !hasNonEmptyOCRText(record)
        let annotationPayload = needsAnnotationPayload ? reader.loadAnnotations(for: record.id) : nil
        let hasMosaic = annotationPayload.map {
            AnnotationManifestFormatter.hasMosaicRedaction(in: $0.annotations)
        } ?? false

        let rawText: String
        let ocrSource: String
        if !refreshOCR && hasNonEmptyOCRText(record) {
            rawText = record.ocrText
            ocrSource = "cached_index"
        } else if let loaded = reader.loadCGImageWithOrigin(for: record, includeAnnotations: hasMosaic) {
            rawText = reader.recognizeTextLive(from: loaded.image)
            ocrSource = "live_vision_ocr"
        } else {
            return MCPProtocol.makeTextToolResult(
                "Image file missing or unreadable for capture: \(record.id)",
                isError: true
            )
        }

        let trimmedText = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        let savedTokens = AIExportPolicy.resolve(
            pixelWidth: max(1, record.width),
            pixelHeight: max(1, record.height),
            tier: .standard
        ).estimatedTokens

        var lines: [String] = [
            "capture_id: \(record.id)",
            "created_at: \(isoFormatter.string(from: record.createdAt))",
            "created_at_local: \(createdAtLocal)",
            "source_app: \(record.sourceApp ?? "unknown")",
        ]
        if let title = record.windowTitle?.trimmingCharacters(in: .whitespacesAndNewlines),
           !title.isEmpty {
            lines.append("window_title: \(title)")
        }
        lines.append("dimensions: \(record.width)x\(record.height)")
        lines.append("ocr_source: \(ocrSource)")
        lines.append("chars: \(trimmedText.count)")
        lines.append("saved_vision_tokens: ~\(savedTokens)")
        lines.append("---")
        lines.append(trimmedText.isEmpty ? "(no text detected in screenshot)" : trimmedText)

        if includeAnnotations, let payload = annotationPayload {
            let regionOCR = reader.recognizeAnnotationRegions(
                for: record,
                payload: payload,
                forceRefresh: refreshOCR
            )
            let scale: CGFloat = payload.canvasSize.width > 0 && record.width > 0
                ? max(1, CGFloat(record.width) / payload.canvasSize.width)
                : 1.0
            if let manifest = AnnotationManifestFormatter.format(
                annotations: payload.annotations,
                canvasSize: payload.canvasSize,
                sourceApp: record.sourceApp,
                windowTitle: record.windowTitle,
                scale: scale,
                regionOCRByIndex: regionOCR,
                maxCharacters: 2000
            ) {
                lines.append("---")
                lines.append(manifest)
            }
        }

        if let semanticContext = reader.loadSemanticContext(for: record.id),
           let formattedContext = CaptureSemanticContextFormatter.formatForMCP(
               semanticContext,
               maxCharacters: 700
           ) {
            lines.append("---")
            lines.append(formattedContext)
        }

        let responseText = lines.joined(separator: "\n")
        reader.appendMCPAuditRecord(
            AISavingsRecord(
                channel: .mcp,
                targetHostName: "MCP",
                tier: .standard,
                originalWidth: record.width,
                originalHeight: record.height,
                optimizedWidth: 0,
                optimizedHeight: 0,
                originalBytes: reader.fileSizeBytes(for: record, usedCleanBase: false),
                optimizedBytes: responseText.utf8.count,
                originalTokens: AIExportPolicy.estimateTokens(width: max(1, record.width), height: max(1, record.height)),
                optimizedTokens: 0,
                mediaKind: .image,
                detailNote: "纯文本直读 · 0 视觉 tok"
            )
        )
        return MCPProtocol.makeTextToolResult(responseText)
    }

    // MARK: - 4. get_capture_image

    private func handleGetCaptureImage(_ arguments: [String: MCPJSONValue]) throws -> MCPJSONValue {
        let resolved = try resolveTargetRecord(arguments: arguments, defaultKind: .image)
        guard let record = resolved.record else {
            return MCPProtocol.makeTextToolResult(
                resolved.errorMessage ?? "Capture not found",
                isError: true
            )
        }
        let tier = try parseQualityTier(in: arguments)
        let includeAnnotations = try MCPProtocol.parseOptionalBool("include_annotations", in: arguments) ?? true
        return fetchCaptureImageResult(
            record: record,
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
        return fetchCaptureImageResult(
            record: record,
            tier: tier,
            includeAnnotations: includeAnnotations
        )
    }

    private func fetchCaptureImageResult(
        record: HistoryRecord,
        tier: AIImageQualityTier,
        includeAnnotations: Bool
    ) -> MCPJSONValue {
        let id = record.id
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
                optimizedTokens: encoded.estimatedTokens,
                mediaKind: .image
            )
        )

        let isoFormatter = ISO8601DateFormatter()
        var summaryLines: [String] = [
            "capture_id: \(record.id)",
            "created_at: \(isoFormatter.string(from: record.createdAt)) | created_at_local: \(MCPProtocol.formatLocalISO8601(record.createdAt))",
            "kind: \(record.mediaKind.rawValue) | source_app: \(record.sourceApp ?? "unknown") | original: \(record.width)x\(record.height) | exported: \(encoded.width)x\(encoded.height) (\(encoded.mimeType), ~\(encoded.estimatedTokens) tokens)",
        ]
        if let title = record.windowTitle?.trimmingCharacters(in: .whitespacesAndNewlines),
           !title.isEmpty {
            summaryLines.append("window_title: \(title)")
        }
        let annotationPayload = reader.loadAnnotations(for: record.id)
        let hasMosaic = annotationPayload.map {
            AnnotationManifestFormatter.hasMosaicRedaction(in: $0.annotations)
        } ?? false
        let redactionProtected = !includeAnnotations && hasMosaic
        if includeAnnotations {
            if let payload = annotationPayload,
               let manifest = AnnotationManifestFormatter.format(
                   annotations: payload.annotations,
                   canvasSize: payload.canvasSize,
                   sourceApp: record.sourceApp,
                   windowTitle: record.windowTitle,
                   scale: payload.canvasSize.width > 0
                       ? max(1, CGFloat(cgImage.width) / payload.canvasSize.width)
                       : 1.0,
                   regionOCRByIndex: payload.regionOCRByIndex,
                   maxCharacters: 1200
               ) {
                summaryLines.append(manifest)
            }
        } else if redactionProtected {
            summaryLines.append("redaction_protected: true")
            summaryLines.append("annotations: redacted final image returned for privacy protection (mosaic redaction present)")
        } else if record.hasEditableAnnotations {
            if loaded.usedCleanBase {
                summaryLines.append("annotations: excluded (clean base image)")
            } else {
                summaryLines.append("annotations: excluded from text (clean base image unavailable, returned baked image)")
            }
        }

        if let semanticContext = reader.loadSemanticContext(for: record.id),
           let formattedContext = CaptureSemanticContextFormatter.formatForMCP(
               semanticContext,
               maxCharacters: 700
           ) {
            summaryLines.append(formattedContext)
        }

        return MCPProtocol.makeImageAndTextToolResult(
            base64Data: encoded.base64,
            mimeType: encoded.mimeType,
            summaryText: summaryLines.joined(separator: "\n")
        )
    }

    // MARK: - 5. crop_capture

    private func handleCropCapture(_ arguments: [String: MCPJSONValue]) throws -> MCPJSONValue {
        let resolved = try resolveTargetRecord(arguments: arguments, defaultKind: .image)
        guard let record = resolved.record else {
            return MCPProtocol.makeTextToolResult(
                resolved.errorMessage ?? "Capture not found",
                isError: true
            )
        }
        let normalizedRect = try MCPProtocol.parseNormalizedCropRect(in: arguments)
        let tier = try parseQualityTier(in: arguments)
        let id = record.id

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
                optimizedTokens: encoded.estimatedTokens,
                mediaKind: .image
            )
        )

        var summaryLines: [String] = [
            String(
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
        ]
        if let semanticContext = reader.loadSemanticContext(for: record.id),
           let formattedContext = CaptureSemanticContextFormatter.formatForMCP(
               semanticContext,
               maxCharacters: 500
           ) {
            summaryLines.append(formattedContext)
        }
        return MCPProtocol.makeImageAndTextToolResult(
            base64Data: encoded.base64,
            mimeType: encoded.mimeType,
            summaryText: summaryLines.joined(separator: "\n")
        )
    }

    // MARK: - 6. get_recording_storyboard

    private func handleGetRecordingStoryboard(_ arguments: [String: MCPJSONValue]) async throws -> MCPJSONValue {
        let startSec = try MCPProtocol.parseOptionalNonNegativeNumber("start_sec", in: arguments)
        let endSec = try MCPProtocol.parseOptionalNonNegativeNumber("end_sec", in: arguments)
        if let startSec, let endSec, endSec <= startSec {
            throw MCPParamError.invalidValue("end_sec", "must be greater than start_sec")
        }

        let rawMaxFrames = arguments["max_frames"]?.intValue ?? 6
        let maxFrames = min(16, max(2, rawMaxFrames))
        let showClicks = try MCPProtocol.parseOptionalBool("show_clicks", in: arguments) ?? true
        let autoCrop = try MCPProtocol.parseOptionalBool("auto_crop", in: arguments) ?? false
        let cropROI = try MCPProtocol.parseOptionalCropROI(in: arguments)
        let samplingMode = try MCPProtocol.parseOptionalSamplingMode(in: arguments)

        if let filePath = try MCPProtocol.parseOptionalLocalMediaFilePath(
            in: arguments,
            homeDirectoryPath: FileManager.default.homeDirectoryForCurrentUser.path
        ) {
            switch resolveLocalMediaFile(at: filePath) {
            case .error(let message):
                return MCPProtocol.makeTextToolResult(message, isError: true)
            case .ready(let info):
                if let matchedRecord = info.matchedRecord {
                    return try await buildStoryboardResult(
                        for: matchedRecord,
                        explicitFilePath: info.path,
                        startSec: startSec,
                        endSec: endSec,
                        maxFrames: maxFrames,
                        showClicks: showClicks,
                        autoCrop: autoCrop,
                        cropROI: cropROI,
                        samplingMode: samplingMode
                    )
                }
                return try await buildExternalStoryboardResult(
                    for: info,
                    startSec: startSec,
                    endSec: endSec,
                    maxFrames: maxFrames,
                    showClicks: showClicks,
                    autoCrop: autoCrop,
                    cropROI: cropROI,
                    samplingMode: samplingMode
                )
            }
        }

        let resolved = try resolveTargetRecord(arguments: arguments, defaultKind: .video)
        guard let record = resolved.record else {
            return MCPProtocol.makeTextToolResult(
                resolved.errorMessage ?? "Capture not found",
                isError: true
            )
        }
        return try await buildStoryboardResult(
            for: record,
            explicitFilePath: nil,
            startSec: startSec,
            endSec: endSec,
            maxFrames: maxFrames,
            showClicks: showClicks,
            autoCrop: autoCrop,
            cropROI: cropROI,
            samplingMode: samplingMode
        )
    }

    private func buildStoryboardResult(
        for record: HistoryRecord,
        explicitFilePath: String?,
        startSec: Double?,
        endSec: Double?,
        maxFrames: Int,
        showClicks: Bool,
        autoCrop: Bool,
        cropROI: NormalizedCropROI?,
        samplingMode: StoryboardSamplingMode
    ) async throws -> MCPJSONValue {
        let id = record.id
        guard record.mediaKind == .video || record.mediaKind == .gif else {
            return MCPProtocol.makeTextToolResult(
                "Capture \(id) is not a video or GIF recording (kind: \(record.mediaKind.rawValue))",
                isError: true
            )
        }
        let resolvedMediaPath = explicitFilePath ?? record.mediaFilePath
        guard let mediaPath = resolvedMediaPath,
              !mediaPath.isEmpty,
              FileManager.default.fileExists(atPath: mediaPath) else {
            return MCPProtocol.makeTextToolResult(
                "Recording media file missing on disk for capture: \(id)",
                isError: true
            )
        }

        let mediaURL = URL(fileURLWithPath: mediaPath)
        let output: StoryboardOutput
        var videoRange: VideoTrimRange?
        var telemetryEvents: [RecordingTelemetryEvent] = []
        var transcript: RecordingTranscriptFile?
        if record.mediaKind == .gif {
            output = try await VideoStoryboardGenerator.generateGIFStoryboard(
                sourceURL: mediaURL,
                maxFrames: maxFrames,
                sourceApp: record.sourceApp,
                tier: .standard
            )
        } else {
            let videoContext = try await prepareVideoContext(
                mediaURL: mediaURL,
                fallbackDuration: record.mediaDuration,
                startSec: startSec,
                endSec: endSec,
                failureLabel: "recording: \(id)",
                useExternalCache: false
            )
            let range: VideoTrimRange
            let diagnostics: RecordingMotionDiagnostics
            switch videoContext {
            case .error(let message):
                return MCPProtocol.makeTextToolResult(message, isError: true)
            case .ready(let resolvedRange, let resolvedDiagnostics):
                range = resolvedRange
                diagnostics = resolvedDiagnostics
            }

            let telemetry = reader.loadTelemetry(for: id)
            telemetryEvents = telemetry?.events ?? []
            transcript = await resolveVideoTranscript(
                record: record,
                mediaURL: mediaURL,
                useExternalCache: false
            )
            videoRange = range
            output = try await VideoStoryboardGenerator.generate(
                sourceURL: mediaURL,
                range: range,
                maxFrames: maxFrames,
                events: telemetryEvents,
                precomputedDeltas: nil,
                showClickMarkers: showClicks,
                sourceApp: record.sourceApp,
                tier: .standard,
                precomputedDiagnostics: diagnostics,
                samplingMode: samplingMode,
                autoCrop: autoCrop,
                cropROI: cropROI,
                transcriptSegments: transcript?.segments ?? []
            )
        }

        guard let encoded = reader.optimizeForMCP(output.image, tier: .standard) else {
            return MCPProtocol.makeTextToolResult(
                "Failed to encode storyboard image for capture: \(id)",
                isError: true
            )
        }

        let mediaFileSizeBytes = resolveMediaFileSizeBytes(for: record, mediaPath: mediaPath)
        recordStoryboardAudit(
            output: output,
            encoded: encoded,
            pixelWidth: record.width,
            pixelHeight: record.height,
            originalBytes: mediaFileSizeBytes
        )

        let localTimestampLine = "created_at_local: \(MCPProtocol.formatLocalISO8601(record.createdAt))"
        var summaryText: String
        if output.timelineSummary.hasPrefix("capture_id:") {
            if output.timelineSummary.contains("created_at_local:") {
                summaryText = output.timelineSummary
            } else if let newlineIdx = output.timelineSummary.firstIndex(of: "\n") {
                var updated = output.timelineSummary
                updated.insert(contentsOf: "\n\(localTimestampLine)", at: newlineIdx)
                summaryText = updated
            } else {
                summaryText = output.timelineSummary + "\n" + localTimestampLine
            }
        } else {
            let body = output.timelineSummary.contains("created_at_local:")
                ? output.timelineSummary
                : localTimestampLine + "\n" + output.timelineSummary
            summaryText = "capture_id: \(record.id)\n" + body
        }

        if let explicitFilePath, !summaryText.contains("file_path:") {
            if let newlineIdx = summaryText.firstIndex(of: "\n") {
                summaryText.insert(contentsOf: "\nfile_path: \(explicitFilePath)", at: newlineIdx)
            } else {
                summaryText += "\nfile_path: \(explicitFilePath)"
            }
        }

        if record.mediaKind == .video {
            let resolvedRange = videoRange ?? VideoTrimRange(
                start: 0,
                end: output.diagnostics?.durationSeconds ?? record.mediaDuration ?? 0,
                totalDuration: output.diagnostics?.durationSeconds ?? record.mediaDuration ?? 0
            )
            summaryText += "\n" + formatMotionDiagnosticsLine(
                output: output,
                samplingMode: samplingMode,
                range: resolvedRange,
                events: telemetryEvents
            )
            if let speechSection = RecordingTranscriptFormatter.renderMCPSection(
                transcript: transcript,
                range: resolvedRange
            ) {
                summaryText += "\n" + speechSection
            }
        }

        return MCPProtocol.makeImageAndTextToolResult(
            base64Data: encoded.base64,
            mimeType: encoded.mimeType,
            summaryText: summaryText
        )
    }

    private func buildExternalStoryboardResult(
        for info: LocalMediaFileInfo,
        startSec: Double?,
        endSec: Double?,
        maxFrames: Int,
        showClicks: Bool,
        autoCrop: Bool,
        cropROI: NormalizedCropROI?,
        samplingMode: StoryboardSamplingMode
    ) async throws -> MCPJSONValue {
        let output: StoryboardOutput
        let originalPixelWidth: Int
        let originalPixelHeight: Int
        var videoRange: VideoTrimRange?
        var transcript: RecordingTranscriptFile?

        if info.mediaKind == .gif {
            let gifMeta = inspectGIFMetadata(at: info.url)
            output = try await VideoStoryboardGenerator.generateGIFStoryboard(
                sourceURL: info.url,
                maxFrames: maxFrames,
                sourceApp: nil,
                tier: .standard
            )
            originalPixelWidth = max(1, gifMeta?.width ?? output.layout.cellImageWidth)
            originalPixelHeight = max(1, gifMeta?.height ?? output.layout.cellImageHeight)
        } else {
            let videoContext = try await prepareVideoContext(
                mediaURL: info.url,
                fallbackDuration: nil,
                startSec: startSec,
                endSec: endSec,
                failureLabel: "media file: \(info.path)",
                useExternalCache: true
            )
            let range: VideoTrimRange
            let diagnostics: RecordingMotionDiagnostics
            switch videoContext {
            case .error(let message):
                return MCPProtocol.makeTextToolResult(message, isError: true)
            case .ready(let resolvedRange, let resolvedDiagnostics):
                range = resolvedRange
                diagnostics = resolvedDiagnostics
            }

            transcript = await resolveVideoTranscript(
                record: nil,
                mediaURL: info.url,
                useExternalCache: true
            )
            videoRange = range
            output = try await VideoStoryboardGenerator.generate(
                sourceURL: info.url,
                range: range,
                maxFrames: maxFrames,
                events: [],
                precomputedDeltas: nil,
                showClickMarkers: showClicks,
                sourceApp: nil,
                tier: .standard,
                precomputedDiagnostics: diagnostics,
                samplingMode: samplingMode,
                autoCrop: autoCrop,
                cropROI: cropROI,
                transcriptSegments: transcript?.segments ?? []
            )
            originalPixelWidth = max(1, diagnostics.pixelWidth)
            originalPixelHeight = max(1, diagnostics.pixelHeight)
        }

        guard let encoded = reader.optimizeForMCP(output.image, tier: .standard) else {
            return MCPProtocol.makeTextToolResult(
                "Failed to encode storyboard image for file: \(info.path)",
                isError: true
            )
        }

        recordStoryboardAudit(
            output: output,
            encoded: encoded,
            pixelWidth: originalPixelWidth,
            pixelHeight: originalPixelHeight,
            originalBytes: Int(clamping: info.fileSizeBytes)
        )

        var headerLines: [String] = ["file_path: \(info.path)"]
        if let modDate = info.modifiedAt {
            headerLines.append("modified_at_local: \(MCPProtocol.formatLocalISO8601(modDate))")
        }
        headerLines.append(output.timelineSummary)
        var summaryText = headerLines.joined(separator: "\n")

        if info.mediaKind == .video {
            let resolvedRange = videoRange ?? VideoTrimRange(
                start: 0,
                end: output.diagnostics?.durationSeconds ?? 0,
                totalDuration: output.diagnostics?.durationSeconds ?? 0
            )
            summaryText += "\n" + formatMotionDiagnosticsLine(
                output: output,
                samplingMode: samplingMode,
                range: resolvedRange,
                events: []
            )
            if let speechSection = RecordingTranscriptFormatter.renderMCPSection(
                transcript: transcript,
                range: resolvedRange
            ) {
                summaryText += "\n" + speechSection
            }
        }

        return MCPProtocol.makeImageAndTextToolResult(
            base64Data: encoded.base64,
            mimeType: encoded.mimeType,
            summaryText: summaryText
        )
    }

    private func readExternalMediaTextResult(
        for info: LocalMediaFileInfo,
        startSec: Double?,
        endSec: Double?,
        includeFrameTable: Bool
    ) async throws -> MCPJSONValue {
        let isoFormatter = ISO8601DateFormatter()

        if info.mediaKind == .gif {
            guard let gifMeta = inspectGIFMetadata(at: info.url) else {
                return MCPProtocol.makeTextToolResult(
                    "Unable to read GIF file: \(info.path)",
                    isError: true
                )
            }
            let escapedPath = info.path.replacingOccurrences(of: "\"", with: "\\\"")
            var lines: [String] = [
                "file_path: \(info.path)",
                "source: external_local_file",
            ]
            if let modDate = info.modifiedAt {
                lines.append("modified_at: \(isoFormatter.string(from: modDate))")
                lines.append("modified_at_local: \(MCPProtocol.formatLocalISO8601(modDate))")
            }
            lines.append("file_size_bytes: \(info.fileSizeBytes)")
            lines.append("kind: gif")
            lines.append("dimensions: \(gifMeta.width)x\(gifMeta.height)")
            lines.append("frame_count: \(gifMeta.frameCount)")
            lines.append(String(format: "duration: %.2fs", gifMeta.duration))
            lines.append("This local GIF file has no static OCR text. Call get_recording_storyboard(file_path: \"\(escapedPath)\") to inspect its keyframes.")
            return MCPProtocol.makeTextToolResult(lines.joined(separator: "\n"))
        }

        let videoContext = try await prepareVideoContext(
            mediaURL: info.url,
            fallbackDuration: nil,
            startSec: startSec,
            endSec: endSec,
            failureLabel: "media file: \(info.path)",
            useExternalCache: true
        )
        let effectiveRange: VideoTrimRange
        let diagnostics: RecordingMotionDiagnostics
        switch videoContext {
        case .error(let message):
            return MCPProtocol.makeTextToolResult(message, isError: true)
        case .ready(let range, let resolvedDiagnostics):
            effectiveRange = range
            diagnostics = resolvedDiagnostics
        }

        let escapedPath = info.path.replacingOccurrences(of: "\"", with: "\\\"")
        let transcript = await resolveVideoTranscript(
            record: nil,
            mediaURL: info.url,
            useExternalCache: true
        )
        let rawSummary = RecordingMotionAnalyzer.renderSummaryText(
            diagnostics: diagnostics,
            range: effectiveRange,
            events: [],
            sourceApp: nil,
            captureID: nil,
            includeFrameTable: includeFrameTable,
            transcript: transcript
        )
        let summaryBody = rawSummary.replacingOccurrences(
            of: "get_recording_storyboard(id=\"latest\", ",
            with: "get_recording_storyboard(file_path=\"\(escapedPath)\", "
        )

        var headerParts: [String] = [
            "file_path: \(info.path)",
            "source: external_local_file",
        ]
        if let modDate = info.modifiedAt {
            headerParts.append("modified_at: \(isoFormatter.string(from: modDate))")
            headerParts.append("modified_at_local: \(MCPProtocol.formatLocalISO8601(modDate))")
        }
        headerParts.append("file_size_bytes: \(info.fileSizeBytes)")
        let responseText = headerParts.joined(separator: " | ") + "\n" + summaryBody

        let baselineTokens = RecordingMotionAnalyzer.baselineVisionTokens(
            durationSeconds: effectiveRange.trimmedDuration,
            pixelWidth: diagnostics.pixelWidth,
            pixelHeight: diagnostics.pixelHeight
        )
        let hasSpeech = transcript?.hasSpeech == true
        let detailNote: String
        if hasSpeech {
            detailNote = includeFrameTable ? "逐帧运动+口述 · 0 视觉 tok" : "运动+口述 · 0 视觉 tok"
        } else {
            detailNote = includeFrameTable ? "逐帧运动表 · 0 视觉 tok" : "运动体检 · 0 视觉 tok"
        }
        reader.appendMCPAuditRecord(
            AISavingsRecord(
                channel: .mcp,
                targetHostName: "MCP",
                tier: .standard,
                originalWidth: diagnostics.pixelWidth,
                originalHeight: diagnostics.pixelHeight,
                optimizedWidth: 0,
                optimizedHeight: 0,
                originalBytes: Int(clamping: info.fileSizeBytes),
                optimizedBytes: responseText.utf8.count,
                originalTokens: baselineTokens,
                optimizedTokens: 0,
                itemCount: max(1, diagnostics.activeSegments.count),
                mediaKind: .recording,
                detailNote: detailNote
            )
        )
        return MCPProtocol.makeTextToolResult(responseText)
    }

    private func recordStoryboardAudit(
        output: StoryboardOutput,
        encoded: EncodedMCPImage,
        pixelWidth: Int,
        pixelHeight: Int,
        originalBytes: Int?
    ) {
        let frameCount = max(1, output.frames.count)
        let frameWidth = max(1, pixelWidth)
        let frameHeight = max(1, pixelHeight)
        let detailNote = output.appliedCropROI != nil ? "\(frameCount) 帧分镜 · 局部放大" : "\(frameCount) 帧分镜"
        reader.appendMCPAuditRecord(
            AISavingsRecord(
                channel: .mcp,
                targetHostName: "MCP",
                tier: .standard,
                originalWidth: pixelWidth,
                originalHeight: pixelHeight,
                optimizedWidth: encoded.width,
                optimizedHeight: encoded.height,
                originalBytes: originalBytes,
                optimizedBytes: encoded.byteCount,
                originalTokens: frameCount * AIExportPolicy.estimateTokens(width: frameWidth, height: frameHeight),
                optimizedTokens: encoded.estimatedTokens,
                itemCount: output.frames.count,
                mediaKind: .recording,
                detailNote: detailNote
            )
        )
    }

    private func formatMotionDiagnosticsLine(
        output: StoryboardOutput,
        samplingMode: StoryboardSamplingMode,
        range: VideoTrimRange,
        events: [RecordingTelemetryEvent]
    ) -> String {
        var diagParts: [String] = ["sampling_mode=\(samplingMode.rawValue)"]
        if let diag = output.diagnostics {
            diagParts.append("active_segments=\(diag.activeSegments.count)")
            diagParts.append("hitches=\(diag.hitches.count)")
            if let bbox = diag.activeBBox {
                diagParts.append(String(format: "active_bbox=(%.2f,%.2f,%.2f,%.2f)", bbox.x, bbox.y, bbox.width, bbox.height))
            } else {
                diagParts.append("active_bbox=none")
            }
            let safeStart = max(0, range.start)
            let safeEnd = max(safeStart, range.end)
            let isFullWindow = safeStart <= 0.05 && safeEnd >= max(0, diag.durationSeconds - 0.05)
            let suggested: (roi: NormalizedCropROI, reason: String)?
            if let computed = RecordingMotionAnalyzer.suggestFocusedCropROI(
                in: diag,
                range: range,
                events: events
            ) {
                suggested = computed
            } else if isFullWindow, let saved = diag.suggestedCropROI, let savedReason = diag.suggestedCropReason {
                suggested = (saved, savedReason)
            } else {
                suggested = nil
            }
            if let suggested {
                diagParts.append(String(
                    format: "suggested_crop_roi=(%.2f,%.2f,%.2f,%.2f)[%@]",
                    suggested.roi.x, suggested.roi.y, suggested.roi.width, suggested.roi.height, suggested.reason
                ))
            } else {
                diagParts.append("suggested_crop_roi=none")
            }
        }
        if let roi = output.appliedCropROI {
            diagParts.append(String(format: "applied_crop_roi=(%.2f,%.2f,%.2f,%.2f)", roi.x, roi.y, roi.width, roi.height))
        } else {
            diagParts.append("applied_crop_roi=none")
        }
        return "motion_diagnostics: " + diagParts.joined(separator: " | ")
    }

    private static let maxLocalMediaFileBytes: Int64 = 524_288_000

    private struct LocalMediaFileInfo: Sendable {
        let path: String
        let url: URL
        let mediaKind: HistoryMediaKind
        let fileSizeBytes: Int64
        let modifiedAt: Date?
        let matchedRecord: HistoryRecord?
    }

    private enum LocalMediaResolution {
        case ready(LocalMediaFileInfo)
        case error(String)
    }

    private enum VideoContextOutcome {
        case ready(VideoTrimRange, RecordingMotionDiagnostics)
        case error(String)
    }

    private func resolveLocalMediaFile(at filePath: String) -> LocalMediaResolution {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: filePath, isDirectory: &isDirectory) else {
            return .error("Media file not found at path: \(filePath)")
        }
        if isDirectory.boolValue {
            return .error("Expected a media file, but path is a directory: \(filePath)")
        }

        let fileURL = URL(fileURLWithPath: filePath)
        let resolvedPath = fileURL.resolvingSymlinksInPath().path
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: resolvedPath) else {
            return .error("Unable to read metadata for media file: \(filePath)")
        }
        if let fileType = attrs[.type] as? FileAttributeType, fileType != .typeRegular {
            return .error("Media path is not a regular file: \(filePath)")
        }
        let fileSize = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        guard fileSize > 0 else {
            return .error("Media file is empty: \(filePath)")
        }
        guard fileSize <= Self.maxLocalMediaFileBytes else {
            return .error("Media file exceeds maximum allowed size of 500 MB (\(fileSize) bytes): \(filePath)")
        }

        let modifiedAt = (attrs[.modificationDate] as? Date) ?? (attrs[.creationDate] as? Date)
        let ext = fileURL.pathExtension.lowercased()
        let mediaKind: HistoryMediaKind = (ext == "gif") ? .gif : .video
        let matchedRecord = reader.findRecord(matchingMediaFilePath: filePath)

        return .ready(LocalMediaFileInfo(
            path: filePath,
            url: fileURL,
            mediaKind: mediaKind,
            fileSizeBytes: fileSize,
            modifiedAt: modifiedAt,
            matchedRecord: matchedRecord
        ))
    }

    private func prepareVideoContext(
        mediaURL: URL,
        fallbackDuration: TimeInterval?,
        startSec: Double?,
        endSec: Double?,
        failureLabel: String,
        useExternalCache: Bool
    ) async throws -> VideoContextOutcome {
        let totalDuration = await resolveVideoDuration(fallbackDuration: fallbackDuration, mediaURL: mediaURL)
        guard totalDuration > 0 else {
            return .error("Unable to determine duration for \(failureLabel)")
        }
        if let startSec, startSec >= totalDuration {
            return .error(
                String(format: "start_sec (%.2fs) exceeds recording duration (%.2fs)", startSec, totalDuration)
            )
        }

        let resolvedStart = startSec ?? 0
        let resolvedEnd = min(totalDuration, endSec ?? totalDuration)
        let effectiveRange = VideoTrimRange(
            start: resolvedStart,
            end: resolvedEnd,
            totalDuration: totalDuration
        )
        let hasCustomWindow = (startSec != nil && startSec! > 0.05)
            || (endSec != nil && endSec! < totalDuration - 0.05)
        let diagnostics = try await resolveMotionDiagnostics(
            for: mediaURL,
            range: effectiveRange,
            totalDuration: totalDuration,
            hasCustomWindow: hasCustomWindow,
            useExternalCache: useExternalCache
        )
        return .ready(effectiveRange, diagnostics)
    }

    private func inspectGIFMetadata(
        at url: URL
    ) -> (width: Int, height: Int, frameCount: Int, duration: TimeInterval)? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else {
            return nil
        }
        let frameCount = CGImageSourceGetCount(source)
        guard frameCount > 0 else {
            return nil
        }

        var width = 0
        var height = 0
        if let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any] {
            width = (props[kCGImagePropertyPixelWidth as String] as? NSNumber)?.intValue ?? 0
            height = (props[kCGImagePropertyPixelHeight as String] as? NSNumber)?.intValue ?? 0
        }
        if (width <= 0 || height <= 0),
           let firstImage = CGImageSourceCreateImageAtIndex(source, 0, nil) {
            width = firstImage.width
            height = firstImage.height
        }
        guard width > 0, height > 0 else {
            return nil
        }

        var totalDuration: TimeInterval = 0
        for index in 0..<frameCount {
            totalDuration += Self.gifFrameDelay(source: source, index: index)
        }
        return (width, height, frameCount, totalDuration)
    }

    private static func gifFrameDelay(source: CGImageSource, index: Int) -> TimeInterval {
        guard let properties = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [String: Any],
              let gifDict = properties[kCGImagePropertyGIFDictionary as String] as? [String: Any] else {
            return 0.1
        }
        if let unclamped = (gifDict[kCGImagePropertyGIFUnclampedDelayTime as String] as? NSNumber)?.doubleValue,
           unclamped.isFinite,
           unclamped >= 0.02 {
            return unclamped
        }
        if let clamped = (gifDict[kCGImagePropertyGIFDelayTime as String] as? NSNumber)?.doubleValue,
           clamped.isFinite,
           clamped >= 0.02 {
            return clamped
        }
        return 0.1
    }

    private func resolveVideoDuration(fallbackDuration: TimeInterval?, mediaURL: URL) async -> TimeInterval {
        let asset = AVURLAsset(url: mediaURL)
        let assetDuration = (try? await asset.load(.duration).seconds) ?? 0
        if assetDuration.isFinite && assetDuration > 0 {
            return assetDuration
        }
        if let recordedDuration = fallbackDuration, recordedDuration.isFinite, recordedDuration > 0 {
            return recordedDuration
        }
        return 0
    }

    private func resolveMediaFileSizeBytes(for record: HistoryRecord, mediaPath: String) -> Int? {
        if let recordedSize = record.mediaFileSizeBytes, recordedSize > 0 {
            return Int(clamping: recordedSize)
        }
        if let attrs = try? FileManager.default.attributesOfItem(atPath: mediaPath),
           let sizeNum = attrs[.size] as? NSNumber,
           sizeNum.intValue > 0 {
            return sizeNum.intValue
        }
        return nil
    }

    private func resolveMotionDiagnostics(
        for mediaURL: URL,
        range: VideoTrimRange,
        totalDuration: TimeInterval,
        hasCustomWindow: Bool,
        useExternalCache: Bool
    ) async throws -> RecordingMotionDiagnostics {
        if totalDuration <= 20.0 || !hasCustomWindow {
            if let cached = reader.loadCachedMotionDiagnostics(for: mediaURL, isExternal: useExternalCache) {
                return cached
            }
            let computed = try await VideoStoryboardGenerator.analyzeMotionDiagnostics(sourceURL: mediaURL)
            reader.saveCachedMotionDiagnostics(computed, for: mediaURL, isExternal: useExternalCache)
            return computed
        }
        return try await VideoStoryboardGenerator.analyzeMotionDiagnostics(
            sourceURL: mediaURL,
            range: range
        )
    }

    private func resolveVideoTranscript(
        record: HistoryRecord?,
        mediaURL: URL,
        useExternalCache: Bool
    ) async -> RecordingTranscriptFile? {
        if !useExternalCache, let record {
            // 优先信任主 App 录屏收尾生成的纯麦离线转写 Sidecar（零系统声干扰）
            if let sidecar = reader.loadTranscript(for: record.id) {
                return sidecar
            }
            if let cached = reader.loadCachedTranscript(for: mediaURL, isExternal: false) {
                return cached
            }
            guard let computed = await OfflineSpeechTranscriber.transcribe(
                mediaURL: mediaURL,
                preferredLocaleIdentifier: nil,
                audioSourceLabel: "video_audio_track"
            ) else {
                return nil
            }
            reader.saveCachedTranscript(computed, for: mediaURL, isExternal: false)
            reader.saveTranscript(computed, for: record.id)
            return computed
        }

        if let cached = reader.loadCachedTranscript(for: mediaURL, isExternal: true) {
            return cached
        }
        guard let computed = await OfflineSpeechTranscriber.transcribe(
            mediaURL: mediaURL,
            preferredLocaleIdentifier: nil,
            audioSourceLabel: "video_audio_track"
        ) else {
            return nil
        }
        reader.saveCachedTranscript(computed, for: mediaURL, isExternal: true)
        return computed
    }

    // MARK: - 7. request_user_capture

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

    private func makeBeforePredicate(
        _ cursor: MCPBeforeCursor?,
        allRecords: [HistoryRecord]
    ) throws -> ((HistoryRecord) -> Bool)? {
        guard let cursor else { return nil }
        switch cursor {
        case .timestamp(let cutoff):
            return { record in
                record.createdAt < cutoff
            }
        case .recordID(let targetID, let parsedDate):
            if let existing = allRecords.first(where: { $0.id == targetID }) {
                return { record in
                    record.createdAt < existing.createdAt
                        || (record.createdAt == existing.createdAt && record.id < existing.id)
                }
            }
            if let parsedDate {
                return { record in
                    record.createdAt < parsedDate
                        || (record.createdAt == parsedDate && record.id < targetID)
                }
            }
            throw MCPParamError.invalidValue(
                "before",
                "unknown capture ID and not a valid ISO-8601 timestamp: \(targetID)"
            )
        }
    }

    private func applyBeforeCursor(
        _ cursor: MCPBeforeCursor?,
        to records: [HistoryRecord],
        allRecords: [HistoryRecord]
    ) throws -> [HistoryRecord] {
        guard let predicate = try makeBeforePredicate(cursor, allRecords: allRecords) else {
            return records
        }
        return records.filter(predicate)
    }

    private func hasNonEmptyOCRText(_ record: HistoryRecord) -> Bool {
        !record.ocrText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func matchesKind(_ record: HistoryRecord, kind: CaptureKindFilter) -> Bool {
        switch kind {
        case .all:
            return true
        case .image:
            return record.mediaKind == .image
        case .video:
            return record.isMediaRecording
        }
    }

    private func matchesCommonFilters(
        _ record: HistoryRecord,
        app: String?,
        sinceMinutes: Double?,
        hasText: Bool?,
        hasAnnotations: Bool?,
        starredOnly: Bool,
        now: Date
    ) -> Bool {
        if let sinceMinutes {
            let cutoff = now.addingTimeInterval(-sinceMinutes * 60.0)
            guard record.createdAt >= cutoff else { return false }
        }
        if let hasText {
            guard hasNonEmptyOCRText(record) == hasText else { return false }
        }
        if let hasAnnotations {
            guard record.hasEditableAnnotations == hasAnnotations else { return false }
        }
        if starredOnly {
            guard record.isStarred else { return false }
        }
        if let app, !matchesAppFilter(record, filter: app) {
            return false
        }
        return true
    }

    private func resolveTargetRecord(
        arguments: [String: MCPJSONValue],
        defaultKind: CaptureKindFilter
    ) throws -> (record: HistoryRecord?, errorMessage: String?) {
        let rawID: String?
        if let rawValue = arguments["id"], rawValue != .null {
            guard let idString = rawValue.stringValue else {
                throw MCPParamError.invalidValue("id", "must be a string")
            }
            rawID = idString
        } else {
            rawID = nil
        }

        if !MCPProtocol.isLatestSelector(rawID) {
            let targetID = rawID!.trimmingCharacters(in: .whitespacesAndNewlines)
            if let record = reader.loadRecord(id: targetID) {
                return (record, nil)
            }
            return (nil, "Capture not found: \(targetID)")
        }

        let appFilter = normalizedOptionalString("app", in: arguments)
        let sinceMinutes = try MCPProtocol.parseOptionalNonNegativeNumber("since_minutes", in: arguments)
        let hasText = try MCPProtocol.parseOptionalBool("has_text", in: arguments)
        let hasAnnotations = try MCPProtocol.parseOptionalBool("has_annotations", in: arguments)
        let starredOnly = try MCPProtocol.parseOptionalBool("starred_only", in: arguments) ?? false
        let now = Date()

        let records = reader.loadRecords()
        if let matched = records.first(where: { record in
            matchesKind(record, kind: defaultKind)
                && matchesCommonFilters(
                    record,
                    app: appFilter,
                    sinceMinutes: sinceMinutes,
                    hasText: hasText,
                    hasAnnotations: hasAnnotations,
                    starredOnly: starredOnly,
                    now: now
                )
        }) {
            return (matched, nil)
        }

        let kindLabel: String
        switch defaultKind {
        case .all:
            kindLabel = "capture"
        case .image:
            kindLabel = "screenshot"
        case .video:
            kindLabel = "recording"
        }

        var activeFilters: [String] = []
        if let appFilter {
            activeFilters.append("app=\"\(appFilter)\"")
        }
        if let sinceMinutes {
            activeFilters.append("since_minutes=\(sinceMinutes)")
        }
        if let hasText {
            activeFilters.append("has_text=\(hasText)")
        }
        if let hasAnnotations {
            activeFilters.append("has_annotations=\(hasAnnotations)")
        }
        if starredOnly {
            activeFilters.append("starred_only=true")
        }

        if activeFilters.isEmpty {
            return (nil, "No \(kindLabel) found in Snapcut history.")
        }
        return (
            nil,
            "No matching \(kindLabel) found (filters: \(activeFilters.joined(separator: ", "))). Try relaxing filters or omit them to inspect the latest \(kindLabel)."
        )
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
        textMode: MCPTextMode = .preview,
        matchedSnippet: String? = nil,
        includeMatchedSnippet: Bool = false
    ) -> MCPJSONValue {
        let isoFormatter = ISO8601DateFormatter()
        let annotationPayload: EditableSessionPayload? = record.hasEditableAnnotations
            ? reader.loadAnnotations(for: record.id)
            : nil
        let annotationCount = annotationPayload?.annotations.count ?? 0

        let resolvedAnnotationText: String?
        if let indexedAnnotationText = record.annotationText?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !indexedAnnotationText.isEmpty {
            resolvedAnnotationText = indexedAnnotationText
        } else if let payload = annotationPayload {
            resolvedAnnotationText = AnnotationManifestFormatter.extractAnnotationText(
                annotations: payload.annotations,
                canvasSize: payload.canvasSize,
                regionOCRByIndex: payload.regionOCRByIndex
            )
        } else {
            resolvedAnnotationText = nil
        }

        let eventCount: Int
        if record.isMediaRecording, let telemetry = reader.loadTelemetry(for: record.id) {
            eventCount = telemetry.events.count
        } else {
            eventCount = 0
        }

        let trimmedText = record.ocrText.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasText = !trimmedText.isEmpty

        var fields: [String: MCPJSONValue] = [
            "id": .string(record.id),
            "created_at": .string(isoFormatter.string(from: record.createdAt)),
            "created_at_local": .string(MCPProtocol.formatLocalISO8601(record.createdAt)),
            "kind": .string(record.mediaKind.rawValue),
            "source_app": record.sourceApp.map(MCPJSONValue.string) ?? .null,
            "source_bundle_id": record.sourceBundleID.map(MCPJSONValue.string) ?? .null,
            "window_title": record.windowTitle.map(MCPJSONValue.string) ?? .null,
            "dimensions": .string("\(record.width)x\(record.height)"),
            "has_text": .bool(hasText),
            "ocr_char_count": .int(trimmedText.count),
            "annotation_count": .int(annotationCount),
            "annotation_text": resolvedAnnotationText.map(MCPJSONValue.string) ?? .null,
            "duration": record.mediaDuration.map(MCPJSONValue.double) ?? .null,
            "event_count": .int(eventCount),
            "is_starred": .bool(record.isStarred),
        ]

        if !record.isMediaRecording,
           let semanticContext = reader.loadSemanticContext(for: record.id),
           semanticContext.hasUsefulSignals {
            if let cleanURL = CaptureSemanticContextFormatter.sanitizeURL(semanticContext.pageURL) {
                fields["page_url"] = .string(cleanURL)
            }
            if !semanticContext.controls.isEmpty {
                fields["ui_control_count"] = .int(semanticContext.controls.count)
            }
        }

        switch textMode {
        case .none:
            break
        case .preview:
            fields["ocr_preview"] = .string(MCPProtocol.makeOCRPreview(record.ocrText, maxLength: 140))
        case .full:
            let maxFullTextChars = 12_000
            if trimmedText.count > maxFullTextChars {
                fields["ocr_text"] = .string(String(trimmedText.prefix(maxFullTextChars)))
                fields["ocr_truncated"] = .bool(true)
            } else {
                fields["ocr_text"] = .string(trimmedText)
            }
        }

        if includeMatchedSnippet {
            fields["matched_snippet"] = matchedSnippet.map(MCPJSONValue.string) ?? .null
        }
        return .object(fields)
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
