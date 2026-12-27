import CoreGraphics
import CryptoKit
import Darwin
import Foundation
import ImageIO
import UniformTypeIdentifiers
import Vision

/// 经 AI 导出策略瘦身并编码后的 MCP 图像负载
struct EncodedMCPImage: Equatable, Sendable {
    let base64: String
    let mimeType: String
    let width: Int
    let height: Int
    let byteCount: Int
    let estimatedTokens: Int
}

/// 独立只读历史磁盘读取器（零 AppKit 依赖，直接兼容 `HistoryStore` 落盘格式）
struct HistoryDiskReader: Sendable {
    let historyDirectory: URL
    let socketURL: URL

    init(
        historyDirectory: URL = HistoryDiskReader.defaultHistoryDirectory(),
        socketURL: URL = HistoryDiskReader.defaultSocketURL()
    ) {
        self.historyDirectory = historyDirectory
        self.socketURL = socketURL
    }

    static func defaultHistoryDirectory(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> URL {
        if let override = environment["SNAPCUT_HISTORY_DIR"]?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !override.isEmpty {
            let expanded = (override as NSString).expandingTildeInPath
            return URL(fileURLWithPath: expanded, isDirectory: true)
        }
        return defaultApplicationSupportDirectory()
            .appendingPathComponent("Snapcut/history", isDirectory: true)
    }

    static func defaultSocketURL(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> URL {
        if let override = environment["SNAPCUT_MCP_SOCK"]?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !override.isEmpty {
            let expanded = (override as NSString).expandingTildeInPath
            return URL(fileURLWithPath: expanded, isDirectory: false)
        }
        return defaultApplicationSupportDirectory()
            .appendingPathComponent("Snapcut", isDirectory: true)
            .appendingPathComponent("mcp.sock", isDirectory: false)
    }

    private static func defaultApplicationSupportDirectory() -> URL {
        FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask)
            .first
            ?? FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support", isDirectory: true)
    }

    // MARK: - 索引与 Sidecar 读取

    /// 读取 `index.json` 并转换为 `[HistoryRecord]`（缺失、空文件或损坏时安全降级返回 `[]`）
    func loadRecords() -> [HistoryRecord] {
        let indexURL = HistoryDiskCodec.indexURL(in: historyDirectory)
        guard let data = try? Data(contentsOf: indexURL), !data.isEmpty else {
            return []
        }

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let entries = try? decoder.decode([DiskHistoryIndexEntry].self, from: data) else {
            return []
        }

        return entries
            .map(\.historyRecord)
            .sorted { lhs, rhs in
                if lhs.createdAt != rhs.createdAt {
                    return lhs.createdAt > rhs.createdAt
                }
                return lhs.id > rhs.id
            }
    }

    /// 按记录 ID 查找单条历史记录
    func loadRecord(id: String) -> HistoryRecord? {
        guard Self.isSafeRecordID(id) else { return nil }
        return loadRecords().first { $0.id == id }
    }

    /// 按媒体文件路径反查历史记录（同时比对 standardizedFileURL 与 resolvingSymlinksInPath）
    func findRecord(matchingMediaFilePath filePath: String) -> HistoryRecord? {
        let targetURL = URL(fileURLWithPath: filePath)
        let targetStandardized = targetURL.standardizedFileURL.path
        let targetResolved = targetURL.resolvingSymlinksInPath().path

        return loadRecords().first { record in
            guard let rawPath = record.mediaFilePath, !rawPath.isEmpty else {
                return false
            }
            let expanded = (rawPath as NSString).expandingTildeInPath
            let recordURL = URL(fileURLWithPath: expanded)
            let recordStandardized = recordURL.standardizedFileURL.path
            if recordStandardized == targetStandardized || recordStandardized == targetResolved {
                return true
            }
            let recordResolved = recordURL.resolvingSymlinksInPath().path
            return recordResolved == targetStandardized || recordResolved == targetResolved
        }
    }

    /// 读取 `<id>.annotations.json` 可重编矢量标注载荷
    func loadAnnotations(for id: String) -> EditableSessionPayload? {
        HistoryDiskCodec.decodeAnnotations(in: historyDirectory, id: id)
    }

    /// 读取 `<id>.events.json` 录屏遥测事件文件
    func loadTelemetry(for id: String) -> RecordingTelemetryFile? {
        HistoryDiskCodec.decodeTelemetry(in: historyDirectory, id: id)
    }

    /// 读取 `<id>.transcript.json` 录屏离线语音转写 Sidecar 文件
    func loadTranscript(for id: String) -> RecordingTranscriptFile? {
        HistoryDiskCodec.decodeTranscript(in: historyDirectory, id: id)
    }

    /// 读取 `<id>.context.json` 截图 Desktop Grab 语义上下文 Sidecar 文件
    func loadSemanticContext(for id: String) -> CaptureSemanticContextFile? {
        HistoryDiskCodec.decodeSemanticContext(in: historyDirectory, id: id)
    }

    /// 原子写入 `<id>.transcript.json` 录屏离线语音转写 Sidecar 文件（失败静默忽略）
    func saveTranscript(_ transcript: RecordingTranscriptFile, for id: String) {
        guard Self.isSafeRecordID(id) else { return }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(transcript) else { return }
        try? FileManager.default.createDirectory(at: historyDirectory, withIntermediateDirectories: true)
        let url = HistoryDiskCodec.transcriptURL(in: historyDirectory, id: id)
        try? data.write(to: url, options: .atomic)
    }

    /// 读取 `<hash>.transcript.json` 录屏离线语音转写旁路缓存（校验 `mediaMtime` 与 `mediaFileSize`）
    /// - Parameter isExternal: 为 `true` 时读取临时隔离目录 `SnapcutMCPTranscriptCache`
    func loadCachedTranscript(
        for mediaURL: URL,
        isExternal: Bool = false
    ) -> RecordingTranscriptFile? {
        let standardizedURL = mediaURL.standardizedFileURL
        guard let signature = Self.mediaFileSignature(for: standardizedURL) else {
            return nil
        }
        let cacheURL = isExternal
            ? Self.externalTranscriptCacheURL(for: standardizedURL, signature: signature)
            : transcriptCacheURL(for: standardizedURL)
        guard FileManager.default.fileExists(atPath: cacheURL.path),
              let data = try? Data(contentsOf: cacheURL),
              !data.isEmpty,
              let cached = try? JSONDecoder().decode(CachedTranscriptFile.self, from: data) else {
            return nil
        }
        guard cached.schemaVersion == 1,
              cached.mediaPath == standardizedURL.path,
              cached.mediaFileSize == signature.fileSize,
              abs(cached.mediaMtime - signature.mtime) < 0.001 else {
            return nil
        }
        return cached.transcript
    }

    /// 写入 `.transcript.json` 录屏离线语音转写旁路缓存（写盘失败静默忽略）
    /// - Parameter isExternal: 为 `true` 时写入临时隔离目录 `SnapcutMCPTranscriptCache` 并维护最多 24 份缓存上限
    func saveCachedTranscript(
        _ transcript: RecordingTranscriptFile,
        for mediaURL: URL,
        isExternal: Bool = false
    ) {
        let standardizedURL = mediaURL.standardizedFileURL
        guard let signature = Self.mediaFileSignature(for: standardizedURL) else {
            return
        }
        let payload = CachedTranscriptFile(
            mediaPath: standardizedURL.path,
            mediaMtime: signature.mtime,
            mediaFileSize: signature.fileSize,
            transcript: transcript
        )
        guard let data = try? JSONEncoder().encode(payload) else {
            return
        }
        if isExternal {
            let cacheDir = Self.externalTranscriptCacheDirectory()
            try? FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
            let cacheURL = Self.externalTranscriptCacheURL(for: standardizedURL, signature: signature)
            try? data.write(to: cacheURL, options: .atomic)
            Self.pruneCacheDirectory(cacheDir, maxEntries: 24)
        } else {
            try? FileManager.default.createDirectory(at: historyDirectory, withIntermediateDirectories: true)
            let cacheURL = transcriptCacheURL(for: standardizedURL)
            try? data.write(to: cacheURL, options: .atomic)
        }
    }

    /// 读取 `<hash>.motion.json` 录屏运动体检旁路缓存（校验 `mediaMtime` 与 `mediaFileSize`，视频被裁剪替换后自动失效）
    /// - Parameter isExternal: 为 `true` 时读取临时隔离目录 `SnapcutMCPMotionCache`（绝不污染 history 目录或外部用户文件夹）
    func loadCachedMotionDiagnostics(
        for mediaURL: URL,
        isExternal: Bool = false
    ) -> RecordingMotionDiagnostics? {
        let standardizedURL = mediaURL.standardizedFileURL
        guard let signature = Self.mediaFileSignature(for: standardizedURL) else {
            return nil
        }
        let cacheURL = isExternal
            ? Self.externalMotionCacheURL(for: standardizedURL, signature: signature)
            : motionCacheURL(for: standardizedURL)
        guard FileManager.default.fileExists(atPath: cacheURL.path),
              let data = try? Data(contentsOf: cacheURL),
              !data.isEmpty,
              let cached = try? JSONDecoder().decode(CachedMotionFile.self, from: data) else {
            return nil
        }
        guard cached.schemaVersion == 1,
              cached.mediaPath == standardizedURL.path,
              cached.mediaFileSize == signature.fileSize,
              abs(cached.mediaMtime - signature.mtime) < 0.001 else {
            return nil
        }
        return cached.diagnostics
    }

    /// 写入 `.motion.json` 录屏运动体检旁路缓存（写盘失败静默忽略，绝不影响 MCP 正常响应）
    /// - Parameter isExternal: 为 `true` 时写入临时隔离目录 `SnapcutMCPMotionCache` 并维护最多 24 份缓存上限
    func saveCachedMotionDiagnostics(
        _ diagnostics: RecordingMotionDiagnostics,
        for mediaURL: URL,
        isExternal: Bool = false
    ) {
        let standardizedURL = mediaURL.standardizedFileURL
        guard let signature = Self.mediaFileSignature(for: standardizedURL) else {
            return
        }
        let payload = CachedMotionFile(
            mediaPath: standardizedURL.path,
            mediaMtime: signature.mtime,
            mediaFileSize: signature.fileSize,
            diagnostics: diagnostics
        )
        guard let data = try? JSONEncoder().encode(payload) else {
            return
        }
        if isExternal {
            let cacheDir = Self.externalMotionCacheDirectory()
            try? FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
            let cacheURL = Self.externalMotionCacheURL(for: standardizedURL, signature: signature)
            try? data.write(to: cacheURL, options: .atomic)
            Self.pruneExternalMotionCache(maxEntries: 24)
        } else {
            try? FileManager.default.createDirectory(at: historyDirectory, withIntermediateDirectories: true)
            let cacheURL = motionCacheURL(for: standardizedURL)
            try? data.write(to: cacheURL, options: .atomic)
        }
    }

    private func motionCacheURL(for standardizedMediaURL: URL) -> URL {
        let digest = SHA256.hash(data: Data(standardizedMediaURL.path.utf8))
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        return historyDirectory.appendingPathComponent("\(hex).motion.json", isDirectory: false)
    }

    private func transcriptCacheURL(for standardizedMediaURL: URL) -> URL {
        let digest = SHA256.hash(data: Data(standardizedMediaURL.path.utf8))
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        return historyDirectory.appendingPathComponent("\(hex).transcript.json", isDirectory: false)
    }

    private static func externalMotionCacheDirectory() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("SnapcutMCPMotionCache", isDirectory: true)
    }

    private static func externalTranscriptCacheDirectory() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("SnapcutMCPTranscriptCache", isDirectory: true)
    }

    private static func externalMotionCacheURL(
        for standardizedMediaURL: URL,
        signature: (mtime: TimeInterval, fileSize: Int64)
    ) -> URL {
        let keyInput = "\(standardizedMediaURL.path)|\(signature.fileSize)|\(String(format: "%.6f", signature.mtime))"
        let digest = SHA256.hash(data: Data(keyInput.utf8))
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        return externalMotionCacheDirectory()
            .appendingPathComponent("\(hex).motion.json", isDirectory: false)
    }

    private static func externalTranscriptCacheURL(
        for standardizedMediaURL: URL,
        signature: (mtime: TimeInterval, fileSize: Int64)
    ) -> URL {
        let keyInput = "\(standardizedMediaURL.path)|\(signature.fileSize)|\(String(format: "%.6f", signature.mtime))"
        let digest = SHA256.hash(data: Data(keyInput.utf8))
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        return externalTranscriptCacheDirectory()
            .appendingPathComponent("\(hex).transcript.json", isDirectory: false)
    }

    private static func pruneExternalMotionCache(maxEntries: Int) {
        pruneCacheDirectory(externalMotionCacheDirectory(), maxEntries: maxEntries)
    }

    private static func pruneCacheDirectory(_ dir: URL, maxEntries: Int) {
        let resourceKeys: Set<URLResourceKey> = [
            .contentModificationDateKey,
            .creationDateKey,
            .isRegularFileKey,
        ]
        guard let contents = try? FileManager.default.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: Array(resourceKeys),
            options: [.skipsHiddenFiles]
        ) else {
            return
        }
        let cacheFiles = contents.filter { $0.pathExtension == "json" }
        guard cacheFiles.count > maxEntries else {
            return
        }
        let sorted = cacheFiles.sorted { lhs, rhs in
            let lhsValues = try? lhs.resourceValues(forKeys: resourceKeys)
            let rhsValues = try? rhs.resourceValues(forKeys: resourceKeys)
            let lhsDate = lhsValues?.contentModificationDate ?? lhsValues?.creationDate ?? .distantPast
            let rhsDate = rhsValues?.contentModificationDate ?? rhsValues?.creationDate ?? .distantPast
            return lhsDate < rhsDate
        }
        let excessCount = sorted.count - maxEntries
        for staleURL in sorted.prefix(excessCount) {
            try? FileManager.default.removeItem(at: staleURL)
        }
    }

    private static func mediaFileSignature(for mediaURL: URL) -> (mtime: TimeInterval, fileSize: Int64)? {
        let resolvedPath = mediaURL.resolvingSymlinksInPath().path
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: resolvedPath),
              let modDate = attrs[.modificationDate] as? Date,
              let sizeNum = attrs[.size] as? NSNumber else {
            return nil
        }
        return (modDate.timeIntervalSince1970, sizeNum.int64Value)
    }

    // MARK: - 图像解码、裁切与 MCP 瘦身编码

    /// 解码记录主图并附带来源标记：统一走 Pure Core `HistoryDiskCodec.resolveImageCandidateURLs`，
    /// 保证凡含 `.mosaic` 脱敏区域的截图绝不返回 `<id>.base.png` 未脱敏底图。
    func loadCGImageWithOrigin(
        for record: HistoryRecord,
        includeAnnotations: Bool = true
    ) -> (image: CGImage, usedCleanBase: Bool)? {
        let annotations = (record.mediaKind == .image && !includeAnnotations)
            ? loadAnnotations(for: record.id)?.annotations
            : nil
        let resolved = HistoryDiskCodec.resolveImageCandidateURLs(
            in: historyDirectory,
            recordID: record.id,
            mediaKind: record.mediaKind,
            includeAnnotations: includeAnnotations,
            annotations: annotations
        )
        let baseURL = HistoryDiskCodec.baseImageURL(in: historyDirectory, id: record.id)
        for url in resolved.urls where FileManager.default.fileExists(atPath: url.path) {
            if let source = CGImageSourceCreateWithURL(url as CFURL, nil),
               let image = CGImageSourceCreateImageAtIndex(source, 0, nil) {
                return (image, resolved.allowCleanBase && url == baseURL)
            }
        }
        return nil
    }

    /// 解码记录主图：截图读 `<id>.png`（`includeAnnotations == false` 时优先 `<id>.base.png`），录屏/GIF 读 `<id>.jpg` 缩略图（缺失时兜底 `<id>.png`）
    func loadCGImage(for record: HistoryRecord, includeAnnotations: Bool = true) -> CGImage? {
        loadCGImageWithOrigin(for: record, includeAnnotations: includeAnnotations)?.image
    }

    /// 使用 macOS Vision 对给定图像执行实时高精度 OCR（失败安全返回 `""`）
    func recognizeTextLive(from image: CGImage) -> String {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = true
        request.recognitionLanguages = ["zh-Hans", "zh-Hant", "en-US"]

        let handler = VNImageRequestHandler(cgImage: image, options: [:])
        do {
            try handler.perform([request])
        } catch {
            return ""
        }

        guard let observations = request.results, !observations.isEmpty else {
            return ""
        }

        let lines = observations.compactMap { observation -> String? in
            guard let text = observation.topCandidates(1).first?.string
                .trimmingCharacters(in: .whitespacesAndNewlines),
                  !text.isEmpty else {
                return nil
            }
            return text
        }
        return lines.joined(separator: "\n")
    }

    /// 获取矢量标注框选区域（矩形/椭圆/聚光灯/高亮）的文本：
    /// - 若 sidecar 已缓存 `regionOCRTexts` 且非 `forceRefresh`，0ms 直接返回；
    /// - 否则按需裁切底图（存在马赛克脱敏时改用最终成品图，严防泄露已打码内容）执行 Vision OCR（上限 8 个区域）。
    func recognizeAnnotationRegions(
        for record: HistoryRecord,
        payload: EditableSessionPayload,
        forceRefresh: Bool = false,
        maxRegions: Int = 8
    ) -> [Int: String] {
        if !forceRefresh {
            let cached = payload.regionOCRByIndex
            if !cached.isEmpty {
                return cached
            }
        }

        let hasOCRableAnnotation = payload.annotations.contains { annotation in
            switch annotation.shape {
            case .rect, .ellipse, .spotlight, .highlight:
                return true
            case .mosaic, .text, .sequence, .arrow, .ruler:
                return false
            }
        }
        guard hasOCRableAnnotation, maxRegions > 0 else {
            return [:]
        }

        let hasMosaic = AnnotationManifestFormatter.hasMosaicRedaction(in: payload.annotations)
        guard let loaded = loadCGImageWithOrigin(for: record, includeAnnotations: hasMosaic) else {
            return [:]
        }

        var results: [Int: String] = [:]
        var processedRegions = 0
        for (idx, annotation) in payload.annotations.enumerated() {
            if processedRegions >= maxRegions {
                break
            }
            guard let cropRect = AnnotationManifestFormatter.ocrCropRectInPixels(
                for: annotation,
                canvasSize: payload.canvasSize,
                imageWidth: loaded.image.width,
                imageHeight: loaded.image.height
            ) else {
                continue
            }
            processedRegions += 1
            guard let cropped = loaded.image.cropping(to: cropRect) else {
                continue
            }
            let text = recognizeTextLive(from: cropped)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty {
                results[idx] = text
            }
        }
        return results
    }

    /// 读取历史记录对应磁盘图像文件的字节数（0 额外编码）
    func fileSizeBytes(for record: HistoryRecord, usedCleanBase: Bool = false) -> Int? {
        guard Self.isSafeRecordID(record.id) else { return nil }
        let baseURL = historyDirectory.appendingPathComponent("\(record.id).base.png", isDirectory: false)
        let pngURL = historyDirectory.appendingPathComponent("\(record.id).png", isDirectory: false)
        let jpgURL = historyDirectory.appendingPathComponent("\(record.id).jpg", isDirectory: false)

        let targetURL: URL?
        if usedCleanBase {
            targetURL = FileManager.default.fileExists(atPath: baseURL.path) ? baseURL : nil
        } else {
            let candidates: [URL] = record.mediaKind == .image ? [pngURL, jpgURL] : [jpgURL, pngURL]
            targetURL = candidates.first { FileManager.default.fileExists(atPath: $0.path) }
        }

        guard let url = targetURL,
              let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let sizeNum = attrs[.size] as? NSNumber else {
            return nil
        }
        return sizeNum.intValue
    }

    /// 将 MCP 省流审计记录以单行 JSONL 追加写入旁路收件箱（静默忽略错误，绝不阻塞或影响 MCP 工具调用）
    func appendMCPAuditRecord(_ record: AISavingsRecord) {
        let dirURL = Self.defaultApplicationSupportDirectory()
            .appendingPathComponent("Snapcut", isDirectory: true)
        let inboxURL = dirURL.appendingPathComponent("ai-savings-mcp.jsonl", isDirectory: false)

        try? FileManager.default.createDirectory(at: dirURL, withIntermediateDirectories: true)

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        guard var data = try? encoder.encode(record) else { return }
        data.append(0x0A)

        let fd = Darwin.open(inboxURL.path, O_WRONLY | O_CREAT | O_APPEND, 0o600)
        guard fd >= 0 else { return }
        defer { Darwin.close(fd) }

        data.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            var offset = 0
            let total = rawBuf.count
            while offset < total {
                let written = Darwin.write(fd, base.advanced(by: offset), total - offset)
                if written > 0 {
                    offset += written
                } else if written < 0 && errno == EINTR {
                    continue
                } else {
                    break
                }
            }
        }
    }

    /// 按 `AIExportPolicy` 缩放到档位上限并编码为白底 JPEG 或窄图无损 PNG 的 base64 载荷
    func optimizeForMCP(_ image: CGImage, tier: AIImageQualityTier) -> EncodedMCPImage? {
        let spec = AIExportPolicy.resolve(
            pixelWidth: image.width,
            pixelHeight: image.height,
            tier: tier
        )

        let outputImage: CGImage
        if spec.needsDownscale || !spec.preferPNG {
            guard let rendered = Self.renderImage(
                image,
                targetWidth: spec.targetWidth,
                targetHeight: spec.targetHeight,
                preserveAlpha: spec.preferPNG
            ) else {
                return nil
            }
            outputImage = rendered
        } else {
            outputImage = image
        }

        guard let encodedData = Self.encodeImage(
            outputImage,
            preferPNG: spec.preferPNG,
            jpegQuality: spec.jpegQuality
        ) else {
            return nil
        }

        return EncodedMCPImage(
            base64: encodedData.base64EncodedString(),
            mimeType: spec.preferPNG ? "image/png" : "image/jpeg",
            width: outputImage.width,
            height: outputImage.height,
            byteCount: encodedData.count,
            estimatedTokens: spec.estimatedTokens
        )
    }

    /// 按归一化矩形裁切原图，再按 `tier` 瘦身编码（裁切块不放大，仅超上限时缩小）
    func cropForMCP(
        _ image: CGImage,
        normalizedRect: CGRect,
        tier: AIImageQualityTier
    ) -> EncodedMCPImage? {
        let cropRect = AIExportPolicy.resolveCropRect(
            normalized: normalizedRect,
            pixelWidth: image.width,
            pixelHeight: image.height
        )
        guard let cropped = image.cropping(to: cropRect) else {
            return nil
        }
        return optimizeForMCP(cropped, tier: tier)
    }

    // MARK: - 内部渲染与安全辅助

    private static func isSafeRecordID(_ id: String) -> Bool {
        HistoryDiskCodec.isSafeRecordID(id)
    }

    private static func renderImage(
        _ image: CGImage,
        targetWidth: Int,
        targetHeight: Int,
        preserveAlpha: Bool
    ) -> CGImage? {
        let srgb = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let bitmapInfo: UInt32 = preserveAlpha
            ? CGImageAlphaInfo.premultipliedLast.rawValue
            : CGImageAlphaInfo.noneSkipLast.rawValue

        guard let context = CGContext(
            data: nil,
            width: targetWidth,
            height: targetHeight,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: srgb,
            bitmapInfo: bitmapInfo
        ) else {
            return nil
        }

        context.interpolationQuality = .high
        let drawRect = CGRect(x: 0, y: 0, width: targetWidth, height: targetHeight)
        if !preserveAlpha {
            let white = CGColor(colorSpace: srgb, components: [1, 1, 1, 1])
                ?? CGColor(red: 1, green: 1, blue: 1, alpha: 1)
            context.setFillColor(white)
            context.fill(drawRect)
        }
        context.draw(image, in: drawRect)
        return context.makeImage()
    }

    private static func encodeImage(
        _ image: CGImage,
        preferPNG: Bool,
        jpegQuality: Double
    ) -> Data? {
        let utType = preferPNG ? UTType.png : UTType.jpeg
        guard let mutableData = CFDataCreateMutable(kCFAllocatorDefault, 0),
              let destination = CGImageDestinationCreateWithData(
                  mutableData,
                  utType.identifier as CFString,
                  1,
                  nil
              ) else {
            return nil
        }

        let properties: CFDictionary? = preferPNG
            ? nil
            : ([kCGImageDestinationLossyCompressionQuality: jpegQuality] as CFDictionary)
        CGImageDestinationAddImage(destination, image, properties)

        guard CGImageDestinationFinalize(destination) else {
            return nil
        }
        return mutableData as Data
    }
}

private struct CachedMotionFile: Codable, Sendable {
    var schemaVersion: Int = 1
    let mediaPath: String
    let mediaMtime: TimeInterval
    let mediaFileSize: Int64
    let diagnostics: RecordingMotionDiagnostics
}

private struct CachedTranscriptFile: Codable, Sendable {
    var schemaVersion: Int = 1
    let mediaPath: String
    let mediaMtime: TimeInterval
    let mediaFileSize: Int64
    let transcript: RecordingTranscriptFile
}

// MARK: - HistoryStore 磁盘 index.json 解码镜像

private struct DiskHistoryIndexEntry: Decodable, Sendable {
    let id: String
    let date: Date
    let width: CGFloat
    let height: CGFloat
    let sourceApp: String?
    let sourceBundleID: String?
    let windowTitle: String?
    let ocrText: String
    let hasEditableAnnotations: Bool
    let isStarred: Bool
    let mediaKind: HistoryMediaKind
    let mediaFilePath: String?
    let mediaDuration: TimeInterval?
    let mediaFileSizeBytes: Int64?
    let annotationText: String?

    private enum CodingKeys: String, CodingKey {
        case id
        case date
        case width
        case height
        case sourceApp
        case sourceBundleID
        case windowTitle
        case ocrText
        case hasEditableAnnotations
        case isStarred
        case mediaKind
        case mediaFilePath
        case mediaDuration
        case mediaFileSizeBytes
        case annotationText
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        date = try container.decodeIfPresent(Date.self, forKey: .date) ?? .distantPast
        width = try container.decodeIfPresent(CGFloat.self, forKey: .width) ?? 0
        height = try container.decodeIfPresent(CGFloat.self, forKey: .height) ?? 0
        sourceApp = try container.decodeIfPresent(String.self, forKey: .sourceApp)
        sourceBundleID = try container.decodeIfPresent(String.self, forKey: .sourceBundleID)
        windowTitle = try container.decodeIfPresent(String.self, forKey: .windowTitle)
        ocrText = try container.decodeIfPresent(String.self, forKey: .ocrText) ?? ""
        hasEditableAnnotations = try container.decodeIfPresent(Bool.self, forKey: .hasEditableAnnotations) ?? false
        isStarred = try container.decodeIfPresent(Bool.self, forKey: .isStarred) ?? false
        mediaKind = try container.decodeIfPresent(HistoryMediaKind.self, forKey: .mediaKind) ?? .image
        mediaFilePath = try container.decodeIfPresent(String.self, forKey: .mediaFilePath)
        mediaDuration = try container.decodeIfPresent(TimeInterval.self, forKey: .mediaDuration)
        mediaFileSizeBytes = try container.decodeIfPresent(Int64.self, forKey: .mediaFileSizeBytes)
        annotationText = try container.decodeIfPresent(String.self, forKey: .annotationText)
    }

    var historyRecord: HistoryRecord {
        HistoryRecord(
            id: id,
            createdAt: date,
            width: Int(width.rounded()),
            height: Int(height.rounded()),
            sourceApp: sourceApp,
            sourceBundleID: sourceBundleID,
            windowTitle: windowTitle,
            ocrText: ocrText,
            hasEditableAnnotations: hasEditableAnnotations,
            isStarred: isStarred,
            mediaKind: mediaKind,
            mediaFilePath: mediaFilePath,
            mediaDuration: mediaDuration,
            mediaFileSizeBytes: mediaFileSizeBytes,
            annotationText: annotationText
        )
    }
}
