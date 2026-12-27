import AppKit
import CoreGraphics
import CryptoKit
import Foundation
import UniformTypeIdentifiers

// MARK: - 存储路径（非隔离常量，后台任务可直接使用）

private enum HistoryPaths {
    /// ~/Library/Application Support/Snapcut/history/
    static let directory = FileManager.default
        .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Snapcut/history", isDirectory: true)
    /// 索引文件：目录里每张 png 的元数据（尺寸/时间/来源/OCR/可重编标记）都记在这里
    static let indexURL = HistoryDiskCodec.indexURL(in: directory)

    static func imageURL(for id: String) -> URL {
        HistoryDiskCodec.imageURL(in: directory, id: id)
    }

    static func mediaThumbnailURL(for id: String) -> URL {
        HistoryDiskCodec.mediaThumbnailURL(in: directory, id: id)
    }

    static func thumbnailStorageURL(for id: String, mediaKind: HistoryMediaKind) -> URL {
        mediaKind == .image ? imageURL(for: id) : mediaThumbnailURL(for: id)
    }

    static func resolvedThumbnailURL(for id: String) -> URL? {
        let jpg = mediaThumbnailURL(for: id)
        if FileManager.default.fileExists(atPath: jpg.path) {
            return jpg
        }
        let png = imageURL(for: id)
        if FileManager.default.fileExists(atPath: png.path) {
            return png
        }
        return nil
    }

    static func baseImageURL(for id: String) -> URL {
        HistoryDiskCodec.baseImageURL(in: directory, id: id)
    }

    static func annotationsURL(for id: String) -> URL {
        HistoryDiskCodec.annotationsURL(in: directory, id: id)
    }

    static func eventsURL(for id: String) -> URL {
        HistoryDiskCodec.eventsURL(in: directory, id: id)
    }

    static func motionURL(for id: String) -> URL {
        HistoryDiskCodec.motionURL(in: directory, id: id)
    }

    static func transcriptURL(for id: String) -> URL {
        HistoryDiskCodec.transcriptURL(in: directory, id: id)
    }

    static func semanticContextURL(for id: String) -> URL {
        HistoryDiskCodec.semanticContextURL(in: directory, id: id)
    }

    static func motionCacheURL(forStandardizedMediaPath standardizedPath: String) -> URL {
        let digest = SHA256.hash(data: Data(standardizedPath.utf8))
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        return directory.appendingPathComponent("\(hex).motion.json")
    }

    static func transcriptCacheURL(forStandardizedMediaPath standardizedPath: String) -> URL {
        let digest = SHA256.hash(data: Data(standardizedPath.utf8))
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        return directory.appendingPathComponent("\(hex).transcript.json")
    }

    static func assetAndSidecarURLs(
        for id: String,
        standardizedMediaPathToClean: String? = nil,
        extraPrimaryURL: URL? = nil
    ) -> [URL] {
        var urls: [URL] = []
        if let extraPrimaryURL {
            urls.append(extraPrimaryURL)
        }
        urls.append(contentsOf: [
            imageURL(for: id),
            mediaThumbnailURL(for: id),
            baseImageURL(for: id),
            annotationsURL(for: id),
            eventsURL(for: id),
            motionURL(for: id),
            transcriptURL(for: id),
            semanticContextURL(for: id),
        ])
        if let standardizedMediaPathToClean, !standardizedMediaPathToClean.isEmpty {
            urls.append(motionCacheURL(forStandardizedMediaPath: standardizedMediaPathToClean))
            urls.append(transcriptCacheURL(forStandardizedMediaPath: standardizedMediaPathToClean))
        }
        return urls
    }
}

// MARK: - 索引条目（index.json 的 Codable 形态，CGSize 拆成宽高）

private struct HistoryIndexEntry: Codable, Sendable {
    let id: String
    let date: Date
    let width: CGFloat
    let height: CGFloat
    var sourceApp: String?
    var sourceBundleID: String?
    var windowTitle: String?
    var ocrText: String
    var ocrCompleted: Bool
    var hasEditableAnnotations: Bool
    var isStarred: Bool
    var mediaKind: HistoryMediaKind
    var mediaFilePath: String?
    var mediaDuration: TimeInterval?
    var mediaFileSizeBytes: Int64?
    var annotationText: String?
    var annotationIndexed: Bool

    init(
        id: String,
        date: Date,
        width: CGFloat,
        height: CGFloat,
        sourceApp: String? = nil,
        sourceBundleID: String? = nil,
        windowTitle: String? = nil,
        ocrText: String = "",
        ocrCompleted: Bool = false,
        hasEditableAnnotations: Bool = false,
        isStarred: Bool = false,
        mediaKind: HistoryMediaKind = .image,
        mediaFilePath: String? = nil,
        mediaDuration: TimeInterval? = nil,
        mediaFileSizeBytes: Int64? = nil,
        annotationText: String? = nil,
        annotationIndexed: Bool = true
    ) {
        self.id = id
        self.date = date
        self.width = width
        self.height = height
        self.sourceApp = sourceApp
        self.sourceBundleID = sourceBundleID
        self.windowTitle = windowTitle
        self.ocrText = ocrText
        self.ocrCompleted = ocrCompleted
        self.hasEditableAnnotations = hasEditableAnnotations
        self.isStarred = isStarred
        self.mediaKind = mediaKind
        self.mediaFilePath = mediaFilePath
        self.mediaDuration = mediaDuration
        self.mediaFileSizeBytes = mediaFileSizeBytes
        self.annotationText = annotationText
        self.annotationIndexed = annotationIndexed
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case date
        case width
        case height
        case sourceApp
        case sourceBundleID
        case windowTitle
        case ocrText
        case ocrCompleted
        case hasEditableAnnotations
        case isStarred
        case mediaKind
        case mediaFilePath
        case mediaDuration
        case mediaFileSizeBytes
        case annotationText
        case annotationIndexed
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        date = try container.decode(Date.self, forKey: .date)
        width = try container.decode(CGFloat.self, forKey: .width)
        height = try container.decode(CGFloat.self, forKey: .height)
        sourceApp = try container.decodeIfPresent(String.self, forKey: .sourceApp)
        sourceBundleID = try container.decodeIfPresent(String.self, forKey: .sourceBundleID)
        windowTitle = try container.decodeIfPresent(String.self, forKey: .windowTitle)
        let decodedOCR = try container.decodeIfPresent(String.self, forKey: .ocrText) ?? ""
        ocrText = decodedOCR
        hasEditableAnnotations = try container.decodeIfPresent(Bool.self, forKey: .hasEditableAnnotations) ?? false
        // 旧版 index.json 无此字段：缺省即未星标
        isStarred = try container.decodeIfPresent(Bool.self, forKey: .isStarred) ?? false
        // 旧版 index.json 无媒体字段：缺省即普通截图
        mediaKind = try container.decodeIfPresent(HistoryMediaKind.self, forKey: .mediaKind) ?? .image
        ocrCompleted = try container.decodeIfPresent(Bool.self, forKey: .ocrCompleted)
            ?? (mediaKind != .image || !decodedOCR.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        mediaFilePath = try container.decodeIfPresent(String.self, forKey: .mediaFilePath)
        mediaDuration = try container.decodeIfPresent(TimeInterval.self, forKey: .mediaDuration)
        mediaFileSizeBytes = try container.decodeIfPresent(Int64.self, forKey: .mediaFileSizeBytes)
        let decodedAnnotationText = try container.decodeIfPresent(String.self, forKey: .annotationText)
        annotationText = decodedAnnotationText
        annotationIndexed = try container.decodeIfPresent(Bool.self, forKey: .annotationIndexed)
            ?? (!hasEditableAnnotations || decodedAnnotationText != nil)
    }

    var pixelSize: CGSize { CGSize(width: width, height: height) }
    var fileURL: URL { HistoryPaths.thumbnailStorageURL(for: id, mediaKind: mediaKind) }
}

/// 历史记录（docs/03 §10 + v0.3 M2 视觉记忆库）：
/// - PNG 落盘 + index.json 索引（向后兼容旧版 4 字段 JSON）
/// - 最近 20 条可重编标注保留 `<id>.base.png` + `<id>.annotations.json` sidecar
/// - 低优先级串行后台 OCR 索引队列，不阻塞前台截图与主线程
///
/// 线程模型（Swift 6 strict concurrency）：
/// - `@MainActor` 只维护内存索引 `itemsCache`（新 → 旧）；
/// - PNG 编码、落盘、sidecar 写入、文件删除、index.json 写回与 OCR 全部走后台 Task；
/// - `record` 失败只写日志，绝不抛错打断截图流程；
/// - index.json 写回经 `indexWriteTask` 串行链，避免后台并发互相覆盖；
/// - 增量 OCR 经 `ocrQueueTask` 串行链，启动补齐经 `backfillTask` 低优先级逐条串行。
@MainActor
final class HistoryStore {

    static let shared = HistoryStore()

    struct Item: Identifiable, Sendable {
        let id: String
        var date: Date
        var pixelSize: CGSize
        var url: URL
        var sourceApp: String? = nil
        var sourceBundleID: String? = nil
        var windowTitle: String? = nil
        var ocrText: String = ""
        var ocrCompleted: Bool = false
        var hasEditableAnnotations: Bool = false
        /// 星标置顶：星标条目免于普通 LRU 淘汰（index.json 兼容旧版缺字段）
        var isStarred: Bool = false
        var mediaKind: HistoryMediaKind = .image
        var mediaFilePath: String? = nil
        var mediaDuration: TimeInterval? = nil
        var mediaFileSizeBytes: Int64? = nil
        var annotationText: String? = nil
        var annotationIndexed: Bool = true

        var record: HistoryRecord {
            HistoryRecord(
                id: id,
                createdAt: date,
                width: Int(pixelSize.width.rounded()),
                height: Int(pixelSize.height.rounded()),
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

    /// 保留上限，超出删最旧（成品 PNG、sidecar 与索引条目一起删）
    /// 保留条数（由设置面板配置，默认 30）
    var maxItems = 30 {
        didSet {
            thumbnailCache.countLimit = max(1, maxItems * 2)
        }
    }

    /// 可重编矢量标注 sidecar（.base.png + .annotations.json）保留上限
    var maxEditableItems = 20

    /// 外部注入的文字识别端口（严禁在 HistoryStore 直接 import Vision）
    var textRecognizer: (any TextRecognizing)?

    /// 导出后是否自动后台执行本地 OCR 文本索引
    var autoIndexOCREnabled: Bool = true

    /// 按天数自动清理历史（0 = 不按时间清理；由 AppSettings.historyAutoCleanDays 同步进来）
    ///
    /// 只清理**未星标**条目，星标条目永久免于自动清理。
    var autoCleanDays: Int = 0

    /// 条目新增、清空或后台 OCR 回填完成时在 MainActor 通知 UI（如刷新 Spotlight 面板）
    var onItemsChanged: (() -> Void)?

    /// 内存索引（新 → 旧），MainActor 独占
    private var itemsCache: [Item] = []

    /// 视觉记忆面板卡片缩略图逻辑边长单一真源（与 `HistorySpotlightPanel.Spec.thumbMaxSide` 对齐）
    static let spotlightThumbnailMaxSide: CGFloat = 260
    /// 首屏强保留热缓存张数（覆盖 2 行首屏 + 1 行预缓冲，总计 ~3 MB，防 `NSCache` 后台静默驱逐导致唤起闪白）
    private static let pinnedHeadThumbnailLimit = 9

    /// 缩略图缓存（key = id#maxSize）
    private let thumbnailCache = NSCache<NSString, NSImage>()
    private var cachedThumbnailKeysByID: [String: Set<NSString>] = [:]
    /// 首屏最新前 N 条的 `260pt` 强保留缩略图，仅在增删/淘汰时维护，绝不无限增长
    private var pinnedHeadThumbnails: [String: NSImage] = [:]

    /// index.json 后台写回的串行链（后一次写等前一次完成，快照永不乱序）
    private var indexWriteTask: Task<Void, Never>?

    /// 增量 OCR 后台串行队列（低优先级 .utility）
    private var ocrQueueTask: Task<Void, Never>?

    /// 启动后低优先级补齐存量缺失 OCR 的后台任务
    private var backfillTask: Task<Void, Never>?

    /// 首屏缩略图后台静默预热任务（冷启动延迟触发，可被新一轮预热取消）
    private var prewarmTask: Task<Void, Never>?

    /// 录屏遥测暂存字典（解决 `recordMedia` 异步缩略图编码与 `saveRecordingTelemetry` 调用之间的竞态）
    /// 键为 `url.standardizedFileURL.path`
    private var pendingTelemetryByPath: [String: RecordingTelemetryFile] = [:]

    /// 遥测 Sidecar 写盘在途内存缓存（保证异步落盘完成前调用 `loadRecordingTelemetry` 0ms 命中）
    private var inflightTelemetryByID: [String: (generation: UInt64, file: RecordingTelemetryFile)] = [:]
    private var nextTelemetryWriteGeneration: UInt64 = 0

    /// 遥测 Sidecar 写盘串行链（避免同一 id 并发写盘乱序覆盖）
    private var telemetryWriteTask: Task<Void, Never>?

    /// 离线口述转写暂存字典（解决 `recordMedia` 异步入库与 `saveRecordingTranscript` 之间的竞态）
    private var pendingTranscriptByPath: [String: RecordingTranscriptFile] = [:]

    /// 离线口述转写 Sidecar 写盘在途内存缓存（保证异步落盘完成前读取 0ms 命中）
    private var inflightTranscriptByID: [String: (generation: UInt64, file: RecordingTranscriptFile)] = [:]
    private var nextTranscriptWriteGeneration: UInt64 = 0

    /// 离线口述转写 Sidecar 写盘串行链
    private var transcriptWriteTask: Task<Void, Never>?

    private init() {
        thumbnailCache.countLimit = max(1, maxItems * 2)
        thumbnailCache.totalCostLimit = 24 * 1024 * 1024
        if let entries = Self.readIndexEntries() {
            // 索引可用：同步读保证 items() 首次调用即有数据；
            // 普通截图 png 已被用户手动删掉的条目直接丢弃并回写索引；
            // 录屏/GIF 条目原文件在外部路径，保留索引由 UI 优雅处理失效状态；
            // sidecar 被删的条目自动修正 hasEditableAnnotations
            var needsPersist = false
            let valid = entries.filter { entry in
                entry.mediaKind != .image || FileManager.default.fileExists(atPath: HistoryPaths.imageURL(for: entry.id).path)
            }
            if valid.count != entries.count { needsPersist = true }

            itemsCache = valid.map { entry in
                var item = Self.item(from: entry)
                if item.hasEditableAnnotations && !Self.hasEditableSidecar(id: item.id) {
                    item.hasEditableAnnotations = false
                    item.annotationIndexed = true
                    needsPersist = true
                }
                return item
            }
            itemsCache.sort { $0.date > $1.date }

            let prunedSidecars = pruneEditableSidecarsIfNeeded()
            if !prunedSidecars.isEmpty {
                needsPersist = true
                deleteFiles(prunedSidecars)
            }
            if needsPersist { persistIndex() }
            Log.event(.history, "history.load", ["count": "\(itemsCache.count)", "source": "index"])
            // 载入索引后按时间自动清理一次（异步安全时机：init 里不抢启动，
            // 且 autoCleanDays 此时通常还是 0，由 AppCoordinator 注入后再触发真实清理）
            Task { @MainActor [weak self] in
                self?.pruneExpiredIfNeeded()
                try? await Task.sleep(nanoseconds: 500_000_000)
                self?.prewarmThumbnails(limit: Self.pinnedHeadThumbnailLimit)
            }
        } else {
            // 索引缺失/损坏：后台扫描目录里的 png 按文件时间重建，不阻塞启动
            Log.event(.history, "history.load", ["count": "0", "source": "rebuild"])
            Task.detached(priority: .utility) { [weak self] in
                let rebuilt = Self.rebuildEntriesFromDirectory()
                await self?.adoptRebuilt(rebuilt)
            }
        }
    }

    // MARK: - 公开 API

    /// 记录一张截图：转发到带可选元数据的版本
    func record(_ image: CGImage) {
        record(image, metadata: nil)
    }

    /// 记录一张截图（含可选来源/底图/可重编标注）：后台编码落盘 → 更新索引 → 排队静默 OCR
    func record(_ image: CGImage, metadata: HistoryCaptureMetadata?) {
        let date = Date()
        let id = Self.makeID(date: date)
        let url = HistoryPaths.imageURL(for: id)
        let width = image.width
        let height = image.height
        let sourceApp = Self.normalizedOptionalText(metadata?.sourceApp)
        let sourceBundleID = Self.normalizedOptionalText(metadata?.sourceBundleID)
        let windowTitle = Self.normalizedOptionalText(metadata?.windowTitle)
        let baseImage = metadata?.baseImage
        let canvasSize = metadata?.canvasSize
        let annotations = metadata?.annotations ?? []
        let strokeWidth = metadata?.strokeWidth ?? 2
        let directSemanticContext = metadata?.semanticContext
        let semanticContextProvider = metadata?.semanticContextProvider
        let dpi = Self.preferredRetinaDPI(forCanvasWidth: canvasSize?.width, pixelWidth: width)

        Task.detached(priority: .userInitiated) { [weak self] in
            async let resolvedSemanticContext: CaptureSemanticContextFile? = {
                if let directSemanticContext { return directSemanticContext }
                guard let semanticContextProvider else { return nil }
                return await semanticContextProvider()
            }()

            guard let data = Self.encodePNG(image, dpi: dpi) else {
                Log.error(.history, "history.record.encode_fail", ["id": id])
                return
            }
            do {
                // 目录不存在自动创建
                try FileManager.default.createDirectory(
                    at: HistoryPaths.directory, withIntermediateDirectories: true)
                try data.write(to: url, options: .atomic)
            } catch {
                Log.error(.history, "history.record.write_fail", [
                    "id": id, "err": error.localizedDescription,
                ])
                return
            }

            var hasEditableAnnotations = false
            if let baseImage,
               let canvasSize,
               canvasSize.width > 0,
               canvasSize.height > 0,
               !annotations.isEmpty {
                hasEditableAnnotations = Self.writeEditableSidecar(
                    id: id,
                    baseImage: baseImage,
                    canvasSize: canvasSize,
                    annotations: annotations,
                    strokeWidth: strokeWidth
                )
            }

            let initialAnnotationText: String?
            let needsRegionOCR: Bool
            if !annotations.isEmpty, let canvasSize, canvasSize.width > 0, canvasSize.height > 0 {
                initialAnnotationText = AnnotationManifestFormatter.extractAnnotationText(
                    annotations: annotations,
                    canvasSize: canvasSize
                )
                needsRegionOCR = annotations.contains {
                    AnnotationManifestFormatter.ocrCropRectInPixels(
                        for: $0,
                        canvasSize: canvasSize,
                        imageWidth: width,
                        imageHeight: height
                    ) != nil
                }
            } else {
                initialAnnotationText = nil
                needsRegionOCR = false
            }

            if let semanticContext = await resolvedSemanticContext,
               semanticContext.hasUsefulSignals {
                Self.writeSemanticContextSync(semanticContext, id: id)
            }

            await self?.commit(
                id: id,
                date: date,
                width: width,
                height: height,
                bytes: data.count,
                sourceApp: sourceApp,
                sourceBundleID: sourceBundleID,
                windowTitle: windowTitle,
                hasEditableAnnotations: hasEditableAnnotations,
                annotationText: initialAnnotationText,
                annotationIndexed: !hasEditableAnnotations || !needsRegionOCR,
                imageForOCR: image,
                baseImageForOCR: baseImage,
                canvasSize: canvasSize,
                annotations: annotations,
                strokeWidth: strokeWidth
            )
        }
    }

    /// 记录一张录屏 / GIF 产物（仅写轻量首帧 JPEG 缩略图与磁盘原文件路径，绝不拷贝原视频）
    func recordMedia(_ result: RecordingResult, sourceApp: String?) {
        recordMedia(result, sourceApp: sourceApp, sourceBundleID: nil)
    }

    /// 记录一张录屏 / GIF 产物（含可选来源 Bundle ID，仅写轻量首帧 JPEG 缩略图与磁盘原文件路径，绝不拷贝原视频）
    func recordMedia(_ result: RecordingResult, sourceApp: String?, sourceBundleID: String?) {
        let standardizedPath = result.fileURL.standardizedFileURL.path
        let existingID = itemsCache.first(where: { item in
            guard let path = item.mediaFilePath else { return false }
            return URL(fileURLWithPath: path).standardizedFileURL.path == standardizedPath
        })?.id
        let date = Date()
        let id = existingID ?? Self.makeID(date: date)
        let mediaKind: HistoryMediaKind = result.format == .gif ? .gif : .video
        let cleanSourceApp = Self.normalizedOptionalText(sourceApp)
        let cleanSourceBundleID = Self.normalizedOptionalText(sourceBundleID)
        let windowTitle = Self.normalizedOptionalText(result.fileURL.lastPathComponent)
        let width = max(0, result.pixelWidth)
        let height = max(0, result.pixelHeight)
        let duration = result.duration
        let fileSizeBytes = result.fileSizeBytes
        let thumbnail = result.thumbnail
        let thumbURL = HistoryPaths.mediaThumbnailURL(for: id)

        Task.detached(priority: .userInitiated) { [weak self] in
            var thumbBytes = 0
            if let thumbnail,
               let jpegData = Self.encodeMediaThumbnailJPEG(thumbnail, maxLongEdge: 640, quality: 0.78) {
                do {
                    try FileManager.default.createDirectory(
                        at: HistoryPaths.directory, withIntermediateDirectories: true)
                    try jpegData.write(to: thumbURL, options: .atomic)
                    thumbBytes = jpegData.count
                } catch {
                    Log.error(.history, "history.media.thumb_write_fail", [
                        "id": id, "err": error.localizedDescription,
                    ])
                }
            }

            await self?.commitMedia(
                id: id,
                date: date,
                width: width,
                height: height,
                mediaKind: mediaKind,
                mediaFilePath: standardizedPath,
                mediaDuration: duration,
                mediaFileSizeBytes: fileSizeBytes,
                thumbBytes: thumbBytes,
                sourceApp: cleanSourceApp,
                sourceBundleID: cleanSourceBundleID,
                windowTitle: windowTitle
            )
        }
    }

    /// 按媒体文件路径移除历史索引（用户在通知/预览窗点击「丢弃」时同步清理，绝不删外部原文件）
    func removeMediaRecord(forFileURL url: URL) {
        let targetPath = url.standardizedFileURL.path
        pendingTelemetryByPath.removeValue(forKey: targetPath)
        pendingTranscriptByPath.removeValue(forKey: targetPath)
        let matchingIDs = itemsCache
            .filter { item in
                guard let path = item.mediaFilePath else { return false }
                return URL(fileURLWithPath: path).standardizedFileURL.path == targetPath
            }
            .map(\.id)
        guard !matchingIDs.isEmpty else { return }
        for id in matchingIDs {
            _ = delete(id: id)
        }
        Log.event(.history, "history.media.removed_by_url", ["count": "\(matchingIDs.count)"])
    }

    /// 录屏遥测 Sidecar 文件路径（`<id>.events.json`）
    func eventsFileURL(for id: String) -> URL {
        HistoryPaths.eventsURL(for: id)
    }

    /// 保存录屏遥测 Sidecar 文件（与媒体同目录伴随存储；零竞态衔接 `recordMedia` 异步入库）
    func saveRecordingTelemetry(_ telemetry: RecordingTelemetryFile, forFileURL url: URL) {
        let standardizedPath = url.standardizedFileURL.path
        if let id = mediaRecordID(forStandardizedPath: standardizedPath) {
            enqueueTelemetryWrite(telemetry, forID: id)
        } else {
            pendingTelemetryByPath[standardizedPath] = telemetry
        }
    }

    /// 读取录屏遥测 Sidecar 文件（按原媒体文件 URL 查找，不存在或损坏返回 nil）
    func loadRecordingTelemetry(forFileURL url: URL) -> RecordingTelemetryFile? {
        let standardizedPath = url.standardizedFileURL.path
        if let pending = pendingTelemetryByPath[standardizedPath] {
            return pending
        }
        guard let id = mediaRecordID(forStandardizedPath: standardizedPath) else {
            return nil
        }
        return loadRecordingTelemetry(forRecordID: id)
    }

    /// 读取录屏遥测 Sidecar 文件（按历史记录 ID 查找，不存在或损坏返回 nil）
    func loadRecordingTelemetry(forRecordID id: String) -> RecordingTelemetryFile? {
        if let inflight = inflightTelemetryByID[id] {
            return inflight.file
        }
        let url = HistoryPaths.eventsURL(for: id)
        guard FileManager.default.fileExists(atPath: url.path),
              let data = try? Data(contentsOf: url),
              !data.isEmpty else {
            return nil
        }
        let decoder = JSONDecoder()
        guard let telemetry = try? decoder.decode(RecordingTelemetryFile.self, from: data) else {
            Log.error(.history, "history.telemetry.decode_fail", ["id": id])
            return nil
        }
        return telemetry
    }

    /// 录屏离线语音转写 Sidecar 文件路径（`<id>.transcript.json`）
    func transcriptFileURL(for id: String) -> URL {
        HistoryPaths.transcriptURL(for: id)
    }

    /// 保存录屏离线语音转写 Sidecar 文件（`<id>.transcript.json`）；有效口述同步写入搜索索引 `ocrText`
    func saveRecordingTranscript(_ transcript: RecordingTranscriptFile, forFileURL url: URL) {
        let standardizedPath = url.standardizedFileURL.path
        if let id = mediaRecordID(forStandardizedPath: standardizedPath) {
            enqueueTranscriptWrite(transcript, forID: id)
            if transcript.hasSpeech,
               let idx = itemsCache.firstIndex(where: { $0.id == id }) {
                let searchable = RecordingTranscriptFormatter.searchablePlainText(from: transcript)
                if itemsCache[idx].ocrText != searchable || !itemsCache[idx].ocrCompleted {
                    itemsCache[idx].ocrText = searchable
                    itemsCache[idx].ocrCompleted = true
                    persistIndex()
                    onItemsChanged?()
                }
            }
        } else {
            pendingTranscriptByPath[standardizedPath] = transcript
        }
    }

    /// 读取录屏离线语音转写 Sidecar 文件（按原媒体文件 URL 查找，不存在或损坏返回 nil）
    func loadRecordingTranscript(forFileURL url: URL) -> RecordingTranscriptFile? {
        let standardizedPath = url.standardizedFileURL.path
        if let pending = pendingTranscriptByPath[standardizedPath] {
            return pending
        }
        guard let id = mediaRecordID(forStandardizedPath: standardizedPath) else {
            return nil
        }
        return loadRecordingTranscript(forRecordID: id)
    }

    /// 读取录屏离线语音转写 Sidecar 文件（按历史记录 ID 查找，不存在或损坏返回 nil）
    func loadRecordingTranscript(forRecordID id: String) -> RecordingTranscriptFile? {
        if let inflight = inflightTranscriptByID[id] {
            return inflight.file
        }
        return HistoryDiskCodec.decodeTranscript(in: HistoryPaths.directory, id: id)
    }

    /// 移除某媒体文件关联的旧转写 Sidecar 及口述搜索索引（原地裁剪覆盖 MP4 后防止旧时间戳错位）
    func invalidateRecordingTranscript(forFileURL url: URL) {
        let standardizedPath = url.standardizedFileURL.path
        pendingTranscriptByPath.removeValue(forKey: standardizedPath)
        var urlsToDelete: [URL] = [
            HistoryPaths.transcriptCacheURL(forStandardizedMediaPath: standardizedPath),
        ]
        if let id = mediaRecordID(forStandardizedPath: standardizedPath) {
            inflightTranscriptByID.removeValue(forKey: id)
            urlsToDelete.append(HistoryPaths.transcriptURL(for: id))
            if let idx = itemsCache.firstIndex(where: { $0.id == id }),
               !itemsCache[idx].ocrText.isEmpty {
                itemsCache[idx].ocrText = ""
                persistIndex()
                onItemsChanged?()
            }
        }
        deleteFiles(urlsToDelete)
        Log.event(.history, "history.transcript.invalidated", [
            "file": url.lastPathComponent,
        ])
    }

    /// 当前历史（新 → 旧）
    func items() -> [Item] {
        itemsCache
    }

    /// 当前历史纯领域记录（新 → 旧）
    func records() -> [HistoryRecord] {
        itemsCache.map(\.record)
    }

    /// 按 id 查找历史条目
    func item(for id: String) -> Item? {
        itemsCache.first { $0.id == id }
    }

    /// 内存级多字段历史检索（OCR 文本 / 应用名 / 窗口标题 / 尺寸 / 日期）
    func search(query: String) -> [HistorySearchMatch] {
        HistorySearch.filter(records(), query: query)
    }

    /// 结构化检索（星标 / 精确来源 App / `@App` 与普通关键词叠加）
    func search(criteria: HistoryFilterCriteria) -> [HistorySearchMatch] {
        HistorySearch.filter(records(), criteria: criteria)
    }

    /// 来源 App 统计面（胶囊栏前 N 个高频来源）
    func appFacets(limit: Int = 6) -> [HistoryAppFacet] {
        HistorySearch.appFacets(from: records(), limit: limit)
    }

    /// 切换星标状态，返回切换后的新状态（找不到该条目时返回 `false`）
    @discardableResult
    func toggleStar(id: String) -> Bool {
        guard let idx = itemsCache.firstIndex(where: { $0.id == id }) else {
            Log.event(.history, "history.star.missing", ["id": id])
            return false
        }
        let newState = !itemsCache[idx].isStarred
        itemsCache[idx].isStarred = newState
        Log.event(.history, "history.star.toggle", ["id": id, "starred": "\(newState)"])
        persistIndex()
        onItemsChanged?()
        return newState
    }

    /// 显式设置星标状态（幂等：状态未变时不落盘、不通知 UI）
    func setStarred(_ starred: Bool, id: String) {
        guard let idx = itemsCache.firstIndex(where: { $0.id == id }) else {
            Log.event(.history, "history.star.missing", ["id": id])
            return
        }
        guard itemsCache[idx].isStarred != starred else { return }
        itemsCache[idx].isStarred = starred
        Log.event(.history, "history.star.set", ["id": id, "starred": "\(starred)"])
        persistIndex()
        onItemsChanged?()
    }

    /// 从 `<id>.png`（或录屏缩略图 `<id>.jpg`）解码完整图
    func loadFullImage(for id: String) -> CGImage? {
        let pngURL = HistoryPaths.imageURL(for: id)
        if FileManager.default.fileExists(atPath: pngURL.path) {
            guard let image = Self.decodeCGImage(at: pngURL) else {
                Log.error(.history, "history.load_image.fail", ["id": id])
                return nil
            }
            return image
        }
        let jpgURL = HistoryPaths.mediaThumbnailURL(for: id)
        guard FileManager.default.fileExists(atPath: jpgURL.path) else { return nil }
        guard let image = Self.decodeCGImage(at: jpgURL) else {
            Log.error(.history, "history.load_image.fail", ["id": id])
            return nil
        }
        return image
    }

    /// 记录主图片文件路径（`<id>.png`，用于拖出到 Finder/飞书等）；文件不存则返回 nil
    func imageFileURL(for id: String) -> URL? {
        let url = HistoryPaths.imageURL(for: id)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        return url
    }

    /// 读取可重编会话（`<id>.base.png` + `<id>.annotations.json`）；任一缺失或损坏返回 `nil`
    func loadEditableSession(for id: String) -> (baseImage: CGImage, payload: EditableSessionPayload)? {
        let baseURL = HistoryPaths.baseImageURL(for: id)
        let annotationsURL = HistoryPaths.annotationsURL(for: id)
        guard FileManager.default.fileExists(atPath: baseURL.path),
              FileManager.default.fileExists(atPath: annotationsURL.path),
              let baseImage = Self.decodeCGImage(at: baseURL),
              let data = try? Data(contentsOf: annotationsURL) else {
            return nil
        }
        let decoder = JSONDecoder()
        guard let payload = try? decoder.decode(EditableSessionPayload.self, from: data) else {
            Log.error(.history, "history.editable.decode_fail", ["id": id])
            return nil
        }
        return (baseImage, payload)
    }

    /// 把指定历史条目复制到系统剪贴板（截图为 PNG+TIFF，录屏/GIF 为文件引用）
    func copyToPasteboard(_ item: Item) -> Bool {
        if item.mediaKind != .image {
            guard let path = item.mediaFilePath,
                  FileManager.default.fileExists(atPath: path) else {
                Log.error(.history, "history.copy.media_missing", ["id": item.id])
                return false
            }
            return ClipboardWriter.writeFileURL(URL(fileURLWithPath: path))
        }
        guard let pngData = try? Data(contentsOf: item.url),
              let rep = NSBitmapImageRep(data: pngData) else {
            Log.error(.history, "history.copy.read_fail", ["id": item.id])
            return false
        }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        var written: [String] = []
        if pasteboard.setData(pngData, forType: .png) { written.append("png") }
        if let tiffData = rep.tiffRepresentation,
           pasteboard.setData(tiffData, forType: .tiff) {
            written.append("tiff")
        }
        let ok = !written.isEmpty
        // 自写标记：剪贴板图片感知据此跳过 Snapcut 自己写的内容（否则自己触发自己）
        if ok { ClipboardWriter.markOwnWrite() }
        Log.event(.history, "history.copy", [
            "id": item.id, "fmts": written.joined(separator: "+"), "ok": "\(ok)",
        ])
        return ok
    }

    /// 按 id 把历史图片复制到系统剪贴板（便捷封装）
    @discardableResult
    func copyToPasteboard(id: String) -> Bool {
        if let existing = item(for: id) {
            return copyToPasteboard(existing)
        }
        let url = HistoryPaths.imageURL(for: id)
        guard FileManager.default.fileExists(atPath: url.path) else {
            Log.error(.history, "history.copy.missing", ["id": id])
            return false
        }
        let fallback = Item(id: id, date: Date(), pixelSize: .zero, url: url)
        return copyToPasteboard(fallback)
    }

    /// 一键清空：默认**仅清空非星标条目**（护城河：星标不会被误删）
    ///
    /// - `includeStarred = false`（默认）：内存索引保留星标条目，仅删非星标的 PNG / sidecar，
    ///   旧调用点 `clearAll()` 零编译破坏；
    /// - `includeStarred = true`：整库清空（用户显式确认后的行为，与旧版等价）；
    /// - 返回实际移除条数（UI 用它弹精确提示「已清理 N 条历史」，忽略返回值也零回归）。
    @discardableResult
    func clearAll(includeStarred: Bool = false) -> Int {
        if includeStarred {
            let removed = itemsCache.count
            guard removed > 0 else {
                Log.event(.history, "history.clear", ["removed": "0", "scope": "all"])
                return 0
            }
            itemsCache = []
            pendingTelemetryByPath.removeAll()
            inflightTelemetryByID.removeAll()
            pendingTranscriptByPath.removeAll()
            inflightTranscriptByID.removeAll()
            thumbnailCache.removeAllObjects()
            cachedThumbnailKeysByID.removeAll()
            pinnedHeadThumbnails.removeAll(keepingCapacity: false)
            prewarmTask?.cancel()
            prewarmTask = nil
            backfillTask?.cancel()
            backfillTask = nil
            ocrQueueTask?.cancel()
            ocrQueueTask = nil
            Log.event(.history, "history.clear", ["removed": "\(removed)", "scope": "all"])
            onItemsChanged?()
            let previous = indexWriteTask
            let previousTelemetry = telemetryWriteTask
            let previousTranscript = transcriptWriteTask
            indexWriteTask = Task.detached(priority: .utility) {
                await previous?.value
                await previousTelemetry?.value
                await previousTranscript?.value
                let fm = FileManager.default
                if let children = try? fm.contentsOfDirectory(
                    at: HistoryPaths.directory,
                    includingPropertiesForKeys: nil,
                    options: .skipsHiddenFiles) {
                    for child in children { try? fm.removeItem(at: child) }
                }
            }
            return removed
        }

        let removedItems = itemsCache.filter { !$0.isStarred }
        guard !removedItems.isEmpty else {
            Log.event(.history, "history.clear", ["removed": "0", "scope": "unstarred"])
            return 0
        }
        let removedIDs = Set(removedItems.map(\.id))
        itemsCache.removeAll { removedIDs.contains($0.id) }
        prewarmTask?.cancel()
        prewarmTask = nil
        let remainingMediaPaths = standardizedMediaPathSet(in: itemsCache)
        var urls: [URL] = []
        urls.reserveCapacity(removedItems.count * 8)
        for item in removedItems {
            invalidateCachedThumbnails(forID: item.id)
            inflightTelemetryByID.removeValue(forKey: item.id)
            inflightTranscriptByID.removeValue(forKey: item.id)
            let mediaPath = item.mediaFilePath.map { URL(fileURLWithPath: $0).standardizedFileURL.path }
            if let mediaPath {
                pendingTelemetryByPath.removeValue(forKey: mediaPath)
                pendingTranscriptByPath.removeValue(forKey: mediaPath)
            }
            let cleanMotionPath = mediaPath.flatMap { remainingMediaPaths.contains($0) ? nil : $0 }
            urls.append(contentsOf: HistoryPaths.assetAndSidecarURLs(
                for: item.id,
                standardizedMediaPathToClean: cleanMotionPath,
                extraPrimaryURL: item.url
            ))
        }
        Log.event(.history, "history.clear", [
            "removed": "\(removedItems.count)",
            "kept": "\(itemsCache.count)",
            "scope": "unstarred",
        ])
        onItemsChanged?()
        persistIndex()
        deleteFiles(urls)
        return removedItems.count
    }

    /// 手动同步单条历史的删除（右键「删除」/ 快捷键 ⌘⌫）
    ///
    /// 允许用户显式删掉**任意**单条（含星标）：这是用户主动意图，不受 LRU 与自动清理规则约束。
    /// 返回 `false` 表示该条目已不存在（并发/已被清理），UI 侧不必再刷。
    @discardableResult
    func delete(id: String) -> Bool {
        guard let index = itemsCache.firstIndex(where: { $0.id == id }) else {
            Log.event(.history, "history.delete", ["id": id, "ok": "missing"])
            return false
        }
        let item = itemsCache.remove(at: index)
        invalidateCachedThumbnails(forID: id)
        inflightTelemetryByID.removeValue(forKey: id)
        inflightTranscriptByID.removeValue(forKey: id)
        let mediaPath = item.mediaFilePath.map { URL(fileURLWithPath: $0).standardizedFileURL.path }
        if let mediaPath {
            pendingTelemetryByPath.removeValue(forKey: mediaPath)
            pendingTranscriptByPath.removeValue(forKey: mediaPath)
        }
        let cleanMotionPath = mediaPath.flatMap { standardizedMediaPathSet(in: itemsCache).contains($0) ? nil : $0 }
        Log.event(.history, "history.delete", [
            "id": id,
            "starred": "\(item.isStarred)",
            "count": "\(itemsCache.count)",
        ])
        persistIndex()
        onItemsChanged?()
        deleteFiles(HistoryPaths.assetAndSidecarURLs(
            for: id,
            standardizedMediaPathToClean: cleanMotionPath,
            extraPrimaryURL: item.url
        ))
        return true
    }

    /// 按时间自动清理过期条目（仅非星标），返回移除条数
    ///
    /// 触发时机：启动载入索引后、设置变更时、以及每次新截图落盘（`commit`）时。
    /// `autoCleanDays <= 0`（默认 / `.never`）时什么都不做——绝不偷删老用户的历史。
    @discardableResult
    func pruneExpiredIfNeeded(now: Date = Date()) -> Int {
        let days = autoCleanDays
        guard days > 0, !itemsCache.isEmpty else { return 0 }

        let expiredIDs = HistoryRetention.expiredRecordIDs(
            in: records(),
            olderThanDays: days,
            now: now
        )
        guard !expiredIDs.isEmpty else { return 0 }

        let removedItems = itemsCache.filter { expiredIDs.contains($0.id) }
        itemsCache.removeAll { expiredIDs.contains($0.id) }

        let remainingMediaPaths = standardizedMediaPathSet(in: itemsCache)
        var urls: [URL] = []
        urls.reserveCapacity(removedItems.count * 8)
        for item in removedItems {
            invalidateCachedThumbnails(forID: item.id)
            inflightTelemetryByID.removeValue(forKey: item.id)
            inflightTranscriptByID.removeValue(forKey: item.id)
            let mediaPath = item.mediaFilePath.map { URL(fileURLWithPath: $0).standardizedFileURL.path }
            if let mediaPath {
                pendingTelemetryByPath.removeValue(forKey: mediaPath)
                pendingTranscriptByPath.removeValue(forKey: mediaPath)
            }
            let cleanMotionPath = mediaPath.flatMap { remainingMediaPaths.contains($0) ? nil : $0 }
            urls.append(contentsOf: HistoryPaths.assetAndSidecarURLs(
                for: item.id,
                standardizedMediaPathToClean: cleanMotionPath,
                extraPrimaryURL: item.url
            ))
        }
        Log.event(.history, "history.auto_clean", [
            "removed": "\(removedItems.count)",
            "days": "\(days)",
            "kept": "\(itemsCache.count)",
        ])
        persistIndex()
        onItemsChanged?()
        deleteFiles(urls)
        return removedItems.count
    }

    /// 缩略图（CGImageSource 按需解码 + NSCache 缓存）
    func thumbnail(for item: Item, maxSize: CGFloat) -> NSImage? {
        thumbnail(forRecordID: item.id, pixelSize: item.pixelSize, maxSize: maxSize)
    }

    /// 纯内存查询缩略图（0 磁盘 I/O）：先查首屏强保留热缓存，再查 thumbnailCache，未命中返回 `nil`
    ///
    /// Spotlight 面板同步布局阶段只能调它 —— 绝不在主线程解码磁盘 PNG（冷启动首开卡顿 1.46s 的根因）。
    func cachedThumbnail(forRecordID id: String, maxSize: CGFloat) -> NSImage? {
        if Int(maxSize) == Int(Self.spotlightThumbnailMaxSide),
           let pinned = pinnedHeadThumbnails[id] {
            return pinned
        }
        return thumbnailCache.object(forKey: Self.thumbnailCacheKey(id: id, maxSize: maxSize))
    }

    /// 按记录 ID 取缩略图（同步版本：命中缓存直接返回，否则当前线程解码）
    ///
    /// 仍保留给托盘菜单等既有调用点（零回归）；有 UI 交互的调用点应改用 `loadThumbnailAsync`。
    func thumbnail(forRecordID id: String, pixelSize: CGSize, maxSize: CGFloat) -> NSImage? {
        let key = Self.thumbnailCacheKey(id: id, maxSize: maxSize)
        if let cached = thumbnailCache.object(forKey: key) { return cached }

        guard let url = HistoryPaths.resolvedThumbnailURL(for: id),
              let decoded = Self.decodeThumbnailCGImage(
                url: url,
                pixelSize: pixelSize,
                maxSize: maxSize
              ) else {
            if item(for: id)?.mediaKind == .image {
                Log.error(.history, "history.thumb.fail", ["id": id])
            }
            return nil
        }
        let image = NSImage(cgImage: decoded.cgImage, size: decoded.targetSize)
        storeCachedThumbnail(
            image,
            forID: id,
            key: key,
            cost: Self.thumbnailByteCost(decoded.cgImage)
        )
        return image
    }

    /// 异步缩略图：先查纯内存缓存，未命中在后台 `.userInitiated` 解码，回主线程建 NSImage 并写缓存
    ///
    /// 跨 actor 只传 Sendable 的 CGImage + NSSize，NSImage 始终在 MainActor 上创建。
    func loadThumbnailAsync(
        forRecordID id: String,
        pixelSize: CGSize,
        maxSize: CGFloat
    ) async -> NSImage? {
        if let cached = cachedThumbnail(forRecordID: id, maxSize: maxSize) { return cached }

        guard let decoded = await Self.decodeThumbnailOffMain(
            id: id,
            pixelSize: pixelSize,
            maxSize: maxSize
        ) else {
            if item(for: id)?.mediaKind == .image {
                Log.error(.history, "history.thumb.fail", ["id": id, "async": "1"])
            }
            return nil
        }
        guard !Task.isCancelled else { return nil }
        // 解码期间可能有别的调用先写入了缓存，以先到者为准，避免重复替换造成重绘
        if let existing = cachedThumbnail(forRecordID: id, maxSize: maxSize) { return existing }

        let image = NSImage(cgImage: decoded.cgImage, size: decoded.targetSize)
        storeCachedThumbnail(
            image,
            forID: id,
            key: Self.thumbnailCacheKey(id: id, maxSize: maxSize),
            cost: Self.thumbnailByteCost(decoded.cgImage)
        )
        return image
    }

    /// 后台静默预热首屏缩略图（冷启动与新条目落盘后低优先级触发）
    ///
    /// 逐张低优先级解码，张与张之间 20ms 间隔，绝不与前台交互抢 CPU；新一轮预热会取消上一轮。
    func prewarmThumbnails(limit: Int = 9, maxSize: CGFloat = HistoryStore.spotlightThumbnailMaxSide) {
        prewarmTask?.cancel()
        prewarmTask = nil
        prunePinnedHeadThumbnails()

        var candidates: [(id: String, pixelSize: CGSize)] = []
        for item in itemsCache.prefix(max(0, limit)) {
            guard cachedThumbnail(forRecordID: item.id, maxSize: maxSize) == nil else { continue }
            candidates.append((item.id, item.pixelSize))
        }
        guard !candidates.isEmpty else { return }

        prewarmTask = Task(priority: .utility) { [weak self] in
            guard let self else { return }
            await self.runPrewarm(candidates, maxSize: maxSize)
        }
    }

    /// 预热实际执行体（MainActor 隔离，解码在后台，写缓存在主线程）
    private func runPrewarm(_ candidates: [(id: String, pixelSize: CGSize)], maxSize: CGFloat) async {
        for (offset, candidate) in candidates.enumerated() {
            if Task.isCancelled { break }
            if offset > 0 {
                try? await Task.sleep(nanoseconds: 30_000_000)
                if Task.isCancelled { break }
            }
            guard let decoded = await Self.decodeThumbnailOffMain(
                id: candidate.id,
                pixelSize: candidate.pixelSize,
                maxSize: maxSize
            ) else { continue }
            guard !Task.isCancelled else { break }

            let image = NSImage(cgImage: decoded.cgImage, size: decoded.targetSize)
            storeCachedThumbnail(
                image,
                forID: candidate.id,
                key: Self.thumbnailCacheKey(id: candidate.id, maxSize: maxSize),
                cost: Self.thumbnailByteCost(decoded.cgImage)
            )
            await Task.yield()
        }
        // 被新一轮预热/clearAll 取消说明引用已被替换，不要清空别人刚注册的任务
        if !Task.isCancelled { prewarmTask = nil }
    }

    /// 启动后低优先级懒补齐尚未有 OCR 文本或标注区 OCR 的存量记录（逐条串行、间隔 150ms、可中途取消；跳过录屏/GIF）
    func backfillMissingOCRIfNeeded() {
        guard autoIndexOCREnabled, let recognizer = textRecognizer else { return }
        guard backfillTask == nil else { return }

        let candidateIDs = itemsCache
            .filter {
                guard $0.mediaKind == .image else { return false }
                let needsFullOCR = !$0.ocrCompleted
                    && $0.ocrText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                let needsAnnotationIndex = $0.hasEditableAnnotations && !$0.annotationIndexed
                return needsFullOCR || needsAnnotationIndex
            }
            .map(\.id)
        guard !candidateIDs.isEmpty else { return }

        backfillTask = Task.detached(priority: .background) { [weak self] in
            guard let self else { return }

            for (offset, id) in candidateIDs.enumerated() {
                if Task.isCancelled { break }
                let canContinue = await MainActor.run {
                    self.autoIndexOCREnabled && self.textRecognizer != nil
                }
                guard canContinue else { break }

                if offset > 0 {
                    try? await Task.sleep(nanoseconds: 150_000_000)
                    if Task.isCancelled { break }
                    let stillEnabled = await MainActor.run {
                        self.autoIndexOCREnabled && self.textRecognizer != nil
                    }
                    guard stillEnabled else { break }
                }

                // 若前台新截图正在做增量 OCR，等它完成后再执行，避免后台抢占 Vision CPU
                if let pendingOCR = await MainActor.run(body: { self.ocrQueueTask }) {
                    await pendingOCR.value
                    if Task.isCancelled { break }
                }

                let work = await MainActor.run { () -> (needsFullOCR: Bool, needsAnnotationIndex: Bool)? in
                    guard self.autoIndexOCREnabled,
                          let item = self.itemsCache.first(where: { $0.id == id }),
                          item.mediaKind == .image else {
                        return nil
                    }
                    let needsFullOCR = !item.ocrCompleted
                        && item.ocrText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    let needsAnnotationIndex = item.hasEditableAnnotations && !item.annotationIndexed
                    guard needsFullOCR || needsAnnotationIndex else { return nil }
                    return (needsFullOCR, needsAnnotationIndex)
                }
                guard let work else { continue }

                var decodedMainImage: CGImage?
                var fullOCRResult: String?
                if work.needsFullOCR {
                    if let image = Self.decodeCGImage(at: HistoryPaths.imageURL(for: id)) {
                        decodedMainImage = image
                        do {
                            let raw = try await recognizer.recognize(image)
                            fullOCRResult = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                        } catch {
                            Log.error(.history, "history.ocr.fail", ["id": id, "err": error.localizedDescription])
                        }
                    }
                }

                if Task.isCancelled { break }

                var resolvedAnnotationText: String?
                var updateAnnotationText = false
                var markAnnotationIndexed = false
                if work.needsAnnotationIndex {
                    if let payload = Self.readEditablePayload(id: id) {
                        let existingRegionOCR = payload.regionOCRByIndex
                        let regionOCR: [Int: String]
                        if !existingRegionOCR.isEmpty {
                            regionOCR = existingRegionOCR
                        } else {
                            let hasMosaic = HistoryDiskCodec.shouldForbidCleanBaseImage(annotations: payload.annotations)
                            let cropSource: CGImage?
                            if hasMosaic {
                                cropSource = decodedMainImage ?? Self.decodeCGImage(at: HistoryPaths.imageURL(for: id))
                            } else {
                                cropSource = Self.decodeCGImage(at: HistoryPaths.baseImageURL(for: id))
                                    ?? decodedMainImage
                                    ?? Self.decodeCGImage(at: HistoryPaths.imageURL(for: id))
                            }
                            if let cropSource {
                                regionOCR = await Self.recognizeAnnotationRegions(
                                    annotations: payload.annotations,
                                    canvasSize: payload.canvasSize,
                                    sourceImage: cropSource,
                                    using: recognizer
                                )
                            } else {
                                regionOCR = [:]
                            }
                        }

                        resolvedAnnotationText = AnnotationManifestFormatter.extractAnnotationText(
                            annotations: payload.annotations,
                            canvasSize: payload.canvasSize,
                            regionOCRByIndex: regionOCR
                        )
                        if !regionOCR.isEmpty && (payload.regionOCRTexts == nil || existingRegionOCR.isEmpty) {
                            let stillExists = await MainActor.run {
                                self.itemsCache.contains { $0.id == id }
                            }
                            if stillExists {
                                Self.updateEditableAnnotationsSidecarIfExists(
                                    id: id,
                                    canvasSize: payload.canvasSize,
                                    annotations: payload.annotations,
                                    strokeWidth: payload.strokeWidth,
                                    regionOCRByIndex: regionOCR
                                )
                            }
                        }
                        updateAnnotationText = true
                        markAnnotationIndexed = true
                    } else {
                        markAnnotationIndexed = true
                    }
                }

                if Task.isCancelled { break }
                if fullOCRResult != nil || markAnnotationIndexed {
                    await self.applyBackfillResult(
                        id: id,
                        ocrText: fullOCRResult,
                        annotationText: resolvedAnnotationText,
                        updateAnnotationText: updateAnnotationText,
                        markAnnotationIndexed: markAnnotationIndexed
                    )
                }
            }

            await MainActor.run {
                self.backfillTask = nil
            }
        }
    }

    // MARK: - 私有：索引状态维护（MainActor）

    /// 录屏 / GIF 缩略图写入成功后并入内存索引（同路径原地覆盖，不重复入库，不跑 OCR）
    private func commitMedia(
        id: String,
        date: Date,
        width: Int,
        height: Int,
        mediaKind: HistoryMediaKind,
        mediaFilePath: String,
        mediaDuration: TimeInterval,
        mediaFileSizeBytes: Int64,
        thumbBytes: Int,
        sourceApp: String?,
        sourceBundleID: String?,
        windowTitle: String?
    ) {
        let thumbURL = HistoryPaths.mediaThumbnailURL(for: id)
        let pixelSize = CGSize(width: CGFloat(width), height: CGFloat(height))
        let resolvedID: String

        if let idx = itemsCache.firstIndex(where: { item in
            if item.id == id { return true }
            guard let existingPath = item.mediaFilePath else { return false }
            return URL(fileURLWithPath: existingPath).standardizedFileURL.path == mediaFilePath
        }) {
            let existingID = itemsCache[idx].id
            resolvedID = existingID
            invalidateCachedThumbnails(forID: existingID)
            itemsCache[idx].date = date
            itemsCache[idx].pixelSize = pixelSize
            itemsCache[idx].url = thumbURL
            itemsCache[idx].mediaKind = mediaKind
            itemsCache[idx].mediaFilePath = mediaFilePath
            itemsCache[idx].mediaDuration = mediaDuration
            itemsCache[idx].mediaFileSizeBytes = mediaFileSizeBytes
            itemsCache[idx].ocrCompleted = true
            itemsCache[idx].annotationIndexed = true
            if let sourceApp {
                itemsCache[idx].sourceApp = sourceApp
            }
            if let sourceBundleID {
                itemsCache[idx].sourceBundleID = sourceBundleID
            }
            if let windowTitle {
                itemsCache[idx].windowTitle = windowTitle
            }
            itemsCache.sort { $0.date > $1.date }
        } else {
            resolvedID = id
            let item = Item(
                id: id,
                date: date,
                pixelSize: pixelSize,
                url: thumbURL,
                sourceApp: sourceApp,
                sourceBundleID: sourceBundleID,
                windowTitle: windowTitle,
                ocrText: "",
                ocrCompleted: true,
                hasEditableAnnotations: false,
                isStarred: false,
                mediaKind: mediaKind,
                mediaFilePath: mediaFilePath,
                mediaDuration: mediaDuration,
                mediaFileSizeBytes: mediaFileSizeBytes,
                annotationText: nil,
                annotationIndexed: true
            )
            itemsCache.insert(item, at: 0)
            itemsCache.sort { $0.date > $1.date }
        }

        if let pendingTelemetry = pendingTelemetryByPath.removeValue(forKey: mediaFilePath) {
            enqueueTelemetryWrite(pendingTelemetry, forID: resolvedID)
        }
        if let pendingTranscript = pendingTranscriptByPath.removeValue(forKey: mediaFilePath) {
            enqueueTranscriptWrite(pendingTranscript, forID: resolvedID)
            if pendingTranscript.hasSpeech,
               let idx = itemsCache.firstIndex(where: { $0.id == resolvedID }) {
                itemsCache[idx].ocrText = RecordingTranscriptFormatter.searchablePlainText(from: pendingTranscript)
                itemsCache[idx].ocrCompleted = true
            }
        }

        let evicted = pruneIfNeeded()
        let evictedSidecars = pruneEditableSidecarsIfNeeded()
        Log.event(.history, "history.media.record", [
            "id": id,
            "kind": mediaKind.rawValue,
            "count": "\(itemsCache.count)",
            "thumbBytes": "\(thumbBytes)",
            "mediaBytes": "\(mediaFileSizeBytes)",
        ])
        if !evicted.isEmpty {
            Log.event(.history, "history.pruned", ["removed": "\(evicted.count)"])
        }
        if !evictedSidecars.isEmpty {
            Log.event(.history, "history.sidecar.pruned", ["removed": "\(evictedSidecars.count)"])
        }
        deleteFiles(evicted + evictedSidecars)
        persistIndex()
        onItemsChanged?()
        pruneExpiredIfNeeded()
        prewarmThumbnails(limit: Self.pinnedHeadThumbnailLimit)
    }

    private func prunePinnedHeadThumbnails() {
        let headIDs = Set(itemsCache.prefix(Self.pinnedHeadThumbnailLimit).map(\.id))
        pinnedHeadThumbnails = pinnedHeadThumbnails.filter { headIDs.contains($0.key) }
    }

    private func storeCachedThumbnail(_ image: NSImage, forID id: String, key: NSString, cost: Int = 0) {
        let resolvedCost: Int
        if cost > 0 {
            resolvedCost = cost
        } else if let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil) {
            resolvedCost = Self.thumbnailByteCost(cgImage)
        } else {
            resolvedCost = max(1, Int(image.size.width * image.size.height * 4))
        }
        thumbnailCache.setObject(image, forKey: key, cost: resolvedCost)
        var keys = cachedThumbnailKeysByID[id] ?? []
        keys.insert(key)
        cachedThumbnailKeysByID[id] = keys

        let spotlightKey = Self.thumbnailCacheKey(id: id, maxSize: Self.spotlightThumbnailMaxSide)
        if key == spotlightKey,
           itemsCache.prefix(Self.pinnedHeadThumbnailLimit).contains(where: { $0.id == id }) {
            pinnedHeadThumbnails[id] = image
            prunePinnedHeadThumbnails()
        }
    }

    private func invalidateCachedThumbnails(forID id: String) {
        pinnedHeadThumbnails.removeValue(forKey: id)
        guard let keys = cachedThumbnailKeysByID.removeValue(forKey: id) else { return }
        for key in keys {
            thumbnailCache.removeObject(forKey: key)
        }
    }

    /// 落盘成功后并入内存索引（后台任务完成顺序不定，按时间排序兜底）
    private func commit(
        id: String,
        date: Date,
        width: Int,
        height: Int,
        bytes: Int,
        sourceApp: String?,
        sourceBundleID: String?,
        windowTitle: String?,
        hasEditableAnnotations: Bool,
        annotationText: String?,
        annotationIndexed: Bool,
        imageForOCR: CGImage,
        baseImageForOCR: CGImage?,
        canvasSize: CGSize?,
        annotations: [AnnotationModel],
        strokeWidth: CGFloat
    ) {
        let item = Item(
            id: id,
            date: date,
            pixelSize: CGSize(width: CGFloat(width), height: CGFloat(height)),
            url: HistoryPaths.imageURL(for: id),
            sourceApp: sourceApp,
            sourceBundleID: sourceBundleID,
            windowTitle: windowTitle,
            ocrText: "",
            ocrCompleted: false,
            hasEditableAnnotations: hasEditableAnnotations,
            annotationText: annotationText,
            annotationIndexed: annotationIndexed
        )
        itemsCache.insert(item, at: 0)
        itemsCache.sort { $0.date > $1.date }
        AISavingsAuditStore.shared.noteHistoryPNGEncoded(width: width, height: height, bytes: bytes)
        let evicted = pruneIfNeeded()
        let evictedSidecars = pruneEditableSidecarsIfNeeded()
        Log.event(.history, "history.record", [
            "id": id,
            "count": "\(itemsCache.count)",
            "bytes": "\(bytes)",
            "editable": "\(hasEditableAnnotations)",
        ])
        if !evicted.isEmpty {
            Log.event(.history, "history.pruned", ["removed": "\(evicted.count)"])
        }
        if !evictedSidecars.isEmpty {
            Log.event(.history, "history.sidecar.pruned", ["removed": "\(evictedSidecars.count)"])
        }
        deleteFiles(evicted + evictedSidecars)
        persistIndex()
        onItemsChanged?()
        enqueueOCRIfNeeded(
            id: id,
            image: imageForOCR,
            baseImage: baseImageForOCR,
            canvasSize: canvasSize,
            annotations: annotations,
            strokeWidth: strokeWidth,
            hasEditableAnnotations: hasEditableAnnotations
        )
        // 新截图落盘后顺带按时间清理一次（高频入口 ⇒ 老条目不会被无限期留着）
        pruneExpiredIfNeeded()
        prewarmThumbnails(limit: Self.pinnedHeadThumbnailLimit)
    }

    /// 为新落盘的条目排队执行低优先级串行 OCR 索引（全图 + 框选区标注 OCR）
    private func enqueueOCRIfNeeded(
        id: String,
        image: CGImage,
        baseImage: CGImage?,
        canvasSize: CGSize?,
        annotations: [AnnotationModel],
        strokeWidth: CGFloat,
        hasEditableAnnotations: Bool
    ) {
        guard autoIndexOCREnabled, let recognizer = textRecognizer else { return }
        let previous = ocrQueueTask
        ocrQueueTask = Task.detached(priority: .utility) { [weak self] in
            await previous?.value
            guard let self else { return }
            let shouldRun = await MainActor.run {
                self.autoIndexOCREnabled && self.itemsCache.contains { $0.id == id }
            }
            guard shouldRun else { return }

            var normalizedFullText: String?
            do {
                let raw = try await recognizer.recognize(image)
                normalizedFullText = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            } catch {
                Log.error(.history, "history.ocr.fail", ["id": id, "err": error.localizedDescription])
            }

            if Task.isCancelled { return }

            var resolvedAnnotationText: String?
            var didIndexAnnotations = false
            if !annotations.isEmpty, let canvasSize, canvasSize.width > 0, canvasSize.height > 0 {
                let cropSource = HistoryDiskCodec.shouldForbidCleanBaseImage(annotations: annotations)
                    ? image
                    : (baseImage ?? image)
                let regionOCR = await Self.recognizeAnnotationRegions(
                    annotations: annotations,
                    canvasSize: canvasSize,
                    sourceImage: cropSource,
                    using: recognizer
                )
                resolvedAnnotationText = AnnotationManifestFormatter.extractAnnotationText(
                    annotations: annotations,
                    canvasSize: canvasSize,
                    regionOCRByIndex: regionOCR
                )
                if hasEditableAnnotations && !regionOCR.isEmpty {
                    let stillExists = await MainActor.run {
                        self.itemsCache.contains { $0.id == id }
                    }
                    if stillExists {
                        Self.updateEditableAnnotationsSidecarIfExists(
                            id: id,
                            canvasSize: canvasSize,
                            annotations: annotations,
                            strokeWidth: strokeWidth,
                            regionOCRByIndex: regionOCR
                        )
                    }
                }
                didIndexAnnotations = true
            }

            if Task.isCancelled { return }
            if normalizedFullText != nil || didIndexAnnotations {
                await self.applyOCRResult(
                    id: id,
                    ocrText: normalizedFullText,
                    annotationText: resolvedAnnotationText,
                    markAnnotationIndexed: didIndexAnnotations
                )
            }
        }
    }

    /// 增量 OCR 完成后回填内存索引并通知 UI
    private func applyOCRResult(
        id: String,
        ocrText: String?,
        annotationText: String?,
        markAnnotationIndexed: Bool
    ) {
        guard let idx = itemsCache.firstIndex(where: { $0.id == id }) else { return }
        if let ocrText {
            itemsCache[idx].ocrText = ocrText
            itemsCache[idx].ocrCompleted = true
            Log.event(.history, "history.ocr.indexed", ["id": id, "chars": "\(ocrText.count)"])
        }
        if markAnnotationIndexed {
            itemsCache[idx].annotationText = annotationText
            itemsCache[idx].annotationIndexed = true
            Log.event(.history, "history.annotation_ocr.indexed", [
                "id": id,
                "chars": "\(annotationText?.count ?? 0)",
            ])
        }
        persistIndex()
        onItemsChanged?()
    }

    /// 存量补齐 OCR 结果回填（无论是否有文字都标记已完成并落盘，仅在文本变更或非空时通知 UI 避免无效重绘）
    private func applyBackfillResult(
        id: String,
        ocrText: String?,
        annotationText: String?,
        updateAnnotationText: Bool,
        markAnnotationIndexed: Bool
    ) {
        guard autoIndexOCREnabled else { return }
        guard let idx = itemsCache.firstIndex(where: { $0.id == id }) else { return }
        var hasVisibleTextChange = false
        if let ocrText {
            itemsCache[idx].ocrText = ocrText
            itemsCache[idx].ocrCompleted = true
            Log.event(.history, "history.ocr.indexed", ["id": id, "chars": "\(ocrText.count)"])
            if !ocrText.isEmpty {
                hasVisibleTextChange = true
            }
        }
        if updateAnnotationText {
            if itemsCache[idx].annotationText != annotationText {
                hasVisibleTextChange = true
            }
            itemsCache[idx].annotationText = annotationText
        }
        if markAnnotationIndexed {
            itemsCache[idx].annotationIndexed = true
            Log.event(.history, "history.annotation_ocr.indexed", [
                "id": id,
                "chars": "\(itemsCache[idx].annotationText?.count ?? 0)",
            ])
        }
        persistIndex()
        if hasVisibleTextChange {
            onItemsChanged?()
        }
    }

    /// 超出保留上限删最旧（只摘内存条目，成品 PNG + sidecar 文件删除交给 deleteFiles）
    ///
    /// 淘汰规则由纯领域 `HistoryRetention.evictionPlan` 决定：
    /// - `maxItems` 只约束**非星标**条目（星标永不因普通 LRU 被淘汰）；
    /// - 星标另有 `maxStarredItems`（200）安全硬上限，只在异常膨胀时才淘汰最旧星标。
    private func pruneIfNeeded() -> [URL] {
        let evictedRecords = HistoryRetention.evictionPlan(records(), maxItems: maxItems)
        guard !evictedRecords.isEmpty else { return [] }
        let evictedIDs = Set(evictedRecords.map(\.id))
        itemsCache.removeAll { evictedIDs.contains($0.id) }
        let remainingMediaPaths = standardizedMediaPathSet(in: itemsCache)
        var evicted: [URL] = []
        evicted.reserveCapacity(evictedRecords.count * 7)
        for record in evictedRecords {
            invalidateCachedThumbnails(forID: record.id)
            inflightTelemetryByID.removeValue(forKey: record.id)
            inflightTranscriptByID.removeValue(forKey: record.id)
            let mediaPath = record.mediaFilePath.map { URL(fileURLWithPath: $0).standardizedFileURL.path }
            if let mediaPath {
                pendingTelemetryByPath.removeValue(forKey: mediaPath)
                pendingTranscriptByPath.removeValue(forKey: mediaPath)
            }
            let cleanMotionPath = mediaPath.flatMap { remainingMediaPaths.contains($0) ? nil : $0 }
            evicted.append(contentsOf: HistoryPaths.assetAndSidecarURLs(
                for: record.id,
                standardizedMediaPathToClean: cleanMotionPath
            ))
        }
        return evicted
    }

    private func standardizedMediaPathSet(in items: [Item]) -> Set<String> {
        var result: Set<String> = []
        for item in items {
            if let path = item.mediaFilePath {
                result.insert(URL(fileURLWithPath: path).standardizedFileURL.path)
            }
        }
        return result
    }

    private func mediaRecordID(forStandardizedPath standardizedPath: String) -> String? {
        itemsCache.first(where: { item in
            guard let path = item.mediaFilePath else { return false }
            return URL(fileURLWithPath: path).standardizedFileURL.path == standardizedPath
        })?.id
    }

    private func enqueueTelemetryWrite(_ telemetry: RecordingTelemetryFile, forID id: String) {
        nextTelemetryWriteGeneration &+= 1
        let generation = nextTelemetryWriteGeneration
        inflightTelemetryByID[id] = (generation: generation, file: telemetry)

        let previous = telemetryWriteTask
        telemetryWriteTask = Task.detached(priority: .utility) { [weak self] in
            await previous?.value
            guard let self else { return }
            let shouldWrite = await MainActor.run {
                self.itemsCache.contains(where: { $0.id == id })
                    && self.inflightTelemetryByID[id]?.generation == generation
            }
            guard shouldWrite else { return }
            Self.writeTelemetrySync(telemetry, id: id)
            await MainActor.run {
                if self.inflightTelemetryByID[id]?.generation == generation {
                    self.inflightTelemetryByID.removeValue(forKey: id)
                }
            }
        }
    }

    private func enqueueTranscriptWrite(_ transcript: RecordingTranscriptFile, forID id: String) {
        nextTranscriptWriteGeneration &+= 1
        let generation = nextTranscriptWriteGeneration
        inflightTranscriptByID[id] = (generation: generation, file: transcript)

        let previous = transcriptWriteTask
        transcriptWriteTask = Task.detached(priority: .utility) { [weak self] in
            await previous?.value
            guard let self else { return }
            let shouldWrite = await MainActor.run {
                self.itemsCache.contains(where: { $0.id == id })
                    && self.inflightTranscriptByID[id]?.generation == generation
            }
            guard shouldWrite else { return }
            Self.writeTranscriptSync(transcript, id: id)
            await MainActor.run {
                if self.inflightTranscriptByID[id]?.generation == generation {
                    self.inflightTranscriptByID.removeValue(forKey: id)
                }
            }
        }
    }

    /// 可重编 sidecar 最多保留最近 `maxEditableItems` 条；超出条目清理 sidecar 并保留成品 PNG 与 OCR
    ///
    /// 淘汰优先级由 `HistoryRetention.sidecarEvictionIDs` 决定：星标条目优先保留，非星标先让位。
    private func pruneEditableSidecarsIfNeeded() -> [URL] {
        let evictIDs = HistoryRetention.sidecarEvictionIDs(
            records(),
            maxEditableItems: maxEditableItems
        )
        guard !evictIDs.isEmpty else { return [] }
        var urlsToDelete: [URL] = []
        urlsToDelete.reserveCapacity(evictIDs.count * 2)
        for index in itemsCache.indices where evictIDs.contains(itemsCache[index].id) {
            let id = itemsCache[index].id
            itemsCache[index].hasEditableAnnotations = false
            urlsToDelete.append(HistoryPaths.baseImageURL(for: id))
            urlsToDelete.append(HistoryPaths.annotationsURL(for: id))
        }
        return urlsToDelete
    }

    /// 后台删除被逐出条目的文件
    private func deleteFiles(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        let previousTelemetry = telemetryWriteTask
        let previousTranscript = transcriptWriteTask
        Task.detached(priority: .utility) {
            await previousTelemetry?.value
            await previousTranscript?.value
            for url in urls { try? FileManager.default.removeItem(at: url) }
        }
    }

    /// 把内存索引快照交给后台串行链写回 index.json
    private func persistIndex() {
        let entries = itemsCache.map {
            HistoryIndexEntry(
                id: $0.id,
                date: $0.date,
                width: $0.pixelSize.width,
                height: $0.pixelSize.height,
                sourceApp: $0.sourceApp,
                sourceBundleID: $0.sourceBundleID,
                windowTitle: $0.windowTitle,
                ocrText: $0.ocrText,
                ocrCompleted: $0.ocrCompleted,
                hasEditableAnnotations: $0.hasEditableAnnotations,
                isStarred: $0.isStarred,
                mediaKind: $0.mediaKind,
                mediaFilePath: $0.mediaFilePath,
                mediaDuration: $0.mediaDuration,
                mediaFileSizeBytes: $0.mediaFileSizeBytes,
                annotationText: $0.annotationText,
                annotationIndexed: $0.annotationIndexed
            )
        }
        let previous = indexWriteTask
        indexWriteTask = Task.detached(priority: .utility) {
            await previous?.value
            Self.writeIndexSync(entries)
        }
    }

    /// 启动期索引缺失/损坏时的后台重建结果并入内存索引
    private func adoptRebuilt(_ rebuilt: [HistoryIndexEntry]) {
        var byID = [String: Item](uniqueKeysWithValues: itemsCache.map { ($0.id, $0) })
        for entry in rebuilt where byID[entry.id] == nil {
            byID[entry.id] = Self.item(from: entry)
        }
        itemsCache = byID.values.sorted { $0.date > $1.date }
        let evicted = pruneIfNeeded()
        let evictedSidecars = pruneEditableSidecarsIfNeeded()
        deleteFiles(evicted + evictedSidecars)
        Log.event(.history, "history.index.rebuilt", ["count": "\(itemsCache.count)"])
        persistIndex()
        onItemsChanged?()
    }

    // MARK: - 私有：条目换算（MainActor）

    private static func item(from entry: HistoryIndexEntry) -> Item {
        Item(
            id: entry.id,
            date: entry.date,
            pixelSize: entry.pixelSize,
            url: entry.fileURL,
            sourceApp: entry.sourceApp,
            sourceBundleID: entry.sourceBundleID,
            windowTitle: entry.windowTitle,
            ocrText: entry.ocrText,
            ocrCompleted: entry.mediaKind != .image || entry.ocrCompleted,
            hasEditableAnnotations: entry.hasEditableAnnotations,
            isStarred: entry.isStarred,
            mediaKind: entry.mediaKind,
            mediaFilePath: entry.mediaFilePath,
            mediaDuration: entry.mediaDuration,
            mediaFileSizeBytes: entry.mediaFileSizeBytes,
            annotationText: entry.annotationText,
            annotationIndexed: entry.mediaKind != .image || entry.annotationIndexed
        )
    }

    // MARK: - 私有：磁盘 / 编码（非隔离静态，供后台任务直接使用）

    private nonisolated static func normalizedOptionalText(_ text: String?) -> String? {
        guard let trimmed = text?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    private nonisolated static func hasEditableSidecar(id: String) -> Bool {
        let fm = FileManager.default
        return fm.fileExists(atPath: HistoryPaths.baseImageURL(for: id).path)
            && fm.fileExists(atPath: HistoryPaths.annotationsURL(for: id).path)
    }

    private nonisolated static func readEditablePayload(id: String) -> EditableSessionPayload? {
        let url = HistoryPaths.annotationsURL(for: id)
        guard FileManager.default.fileExists(atPath: url.path),
              let data = try? Data(contentsOf: url),
              !data.isEmpty else {
            return nil
        }
        return try? JSONDecoder().decode(EditableSessionPayload.self, from: data)
    }

    private nonisolated static func recognizeAnnotationRegions(
        annotations: [AnnotationModel],
        canvasSize: CGSize,
        sourceImage: CGImage,
        using recognizer: any TextRecognizing,
        maxRegions: Int = 8
    ) async -> [Int: String] {
        guard maxRegions > 0,
              !annotations.isEmpty,
              canvasSize.width > 0,
              canvasSize.height > 0,
              sourceImage.width > 0,
              sourceImage.height > 0 else {
            return [:]
        }

        var result: [Int: String] = [:]
        var processedCount = 0
        for (idx, item) in annotations.enumerated() {
            if Task.isCancelled || processedCount >= maxRegions { break }
            guard let cropRect = AnnotationManifestFormatter.ocrCropRectInPixels(
                for: item,
                canvasSize: canvasSize,
                imageWidth: sourceImage.width,
                imageHeight: sourceImage.height
            ) else {
                continue
            }
            processedCount += 1
            guard let cropped = sourceImage.cropping(to: cropRect) else { continue }
            if let raw = try? await recognizer.recognize(cropped) {
                let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    result[idx] = trimmed
                }
            }
        }
        return result
    }

    private nonisolated static func updateEditableAnnotationsSidecarIfExists(
        id: String,
        canvasSize: CGSize,
        annotations: [AnnotationModel],
        strokeWidth: CGFloat,
        regionOCRByIndex: [Int: String]
    ) {
        let annotationsURL = HistoryPaths.annotationsURL(for: id)
        guard FileManager.default.fileExists(atPath: annotationsURL.path) else { return }
        let stringKeyedMap = Dictionary(
            uniqueKeysWithValues: regionOCRByIndex.map { (String($0.key), $0.value) }
        )
        let payload = EditableSessionPayload(
            canvasSize: canvasSize,
            annotations: annotations,
            strokeWidth: strokeWidth,
            regionOCRTexts: stringKeyedMap
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let payloadData = try? encoder.encode(payload) else { return }
        do {
            guard FileManager.default.fileExists(atPath: annotationsURL.path) else { return }
            try payloadData.write(to: annotationsURL, options: .atomic)
        } catch {
            Log.error(.history, "history.sidecar.update_fail", [
                "id": id, "err": error.localizedDescription,
            ])
        }
    }

    private nonisolated static func writeEditableSidecar(
        id: String,
        baseImage: CGImage,
        canvasSize: CGSize,
        annotations: [AnnotationModel],
        strokeWidth: CGFloat
    ) -> Bool {
        let baseURL = HistoryPaths.baseImageURL(for: id)
        let annotationsURL = HistoryPaths.annotationsURL(for: id)

        guard let baseData = encodePNG(baseImage) else {
            Log.error(.history, "history.sidecar.encode_fail", ["id": id])
            return false
        }

        do {
            let payload = EditableSessionPayload(
                canvasSize: canvasSize,
                annotations: annotations,
                strokeWidth: strokeWidth
            )
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            let payloadData = try encoder.encode(payload)

            try baseData.write(to: baseURL, options: .atomic)
            try payloadData.write(to: annotationsURL, options: .atomic)
            return true
        } catch {
            try? FileManager.default.removeItem(at: baseURL)
            try? FileManager.default.removeItem(at: annotationsURL)
            Log.error(.history, "history.sidecar.write_fail", [
                "id": id, "err": error.localizedDescription,
            ])
            return false
        }
    }

    private nonisolated static func writeTelemetrySync(_ telemetry: RecordingTelemetryFile, id: String) {
        let url = HistoryPaths.eventsURL(for: id)
        do {
            try FileManager.default.createDirectory(
                at: HistoryPaths.directory, withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            let data = try encoder.encode(telemetry)
            try data.write(to: url, options: .atomic)
            Log.event(.history, "history.telemetry.saved", [
                "id": id,
                "events": "\(telemetry.events.count)",
            ])
        } catch {
            Log.error(.history, "history.telemetry.write_fail", [
                "id": id, "err": error.localizedDescription,
            ])
        }
    }

    private nonisolated static func writeTranscriptSync(_ transcript: RecordingTranscriptFile, id: String) {
        let url = HistoryPaths.transcriptURL(for: id)
        do {
            try FileManager.default.createDirectory(
                at: HistoryPaths.directory, withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            let data = try encoder.encode(transcript)
            try data.write(to: url, options: .atomic)
            Log.event(.history, "history.transcript.saved", [
                "id": id,
                "segments": "\(transcript.segments.count)",
                "hasSpeech": "\(transcript.hasSpeech)",
            ])
        } catch {
            Log.error(.history, "history.transcript.write_fail", [
                "id": id, "err": error.localizedDescription,
            ])
        }
    }

    private nonisolated static func writeSemanticContextSync(_ context: CaptureSemanticContextFile, id: String) {
        let url = HistoryPaths.semanticContextURL(for: id)
        do {
            try FileManager.default.createDirectory(
                at: HistoryPaths.directory, withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            let data = try encoder.encode(context)
            try data.write(to: url, options: .atomic)
            Log.event(.history, "history.context.saved", [
                "id": id,
                "url": context.pageURL != nil ? "1" : "0",
                "controls": "\(context.controls.count)",
            ])
        } catch {
            Log.error(.history, "history.context.write_fail", [
                "id": id, "err": error.localizedDescription,
            ])
        }
    }

    private nonisolated static func decodeCGImage(at url: URL) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, nil)
    }

    private nonisolated static func thumbnailCacheKey(id: String, maxSize: CGFloat) -> NSString {
        "\(id)#\(Int(maxSize))" as NSString
    }

    private nonisolated static func thumbnailByteCost(_ cgImage: CGImage) -> Int {
        max(1, cgImage.bytesPerRow * cgImage.height)
    }

    /// 在后台线程解码缩略图（线程安全：不碰 NSImage，只返回 Sendable 的 CGImage + 目标尺寸）
    private nonisolated static func decodeThumbnailCGImage(
        url: URL,
        pixelSize: CGSize,
        maxSize: CGFloat
    ) -> (cgImage: CGImage, targetSize: NSSize)? {
        let options = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: max(1, maxSize * 2), // Retina 2x 像素密度
            kCGImageSourceShouldCacheImmediately: true,
        ] as [CFString: Any] as CFDictionary
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options) else {
            return nil
        }

        let referenceSize: CGSize
        if pixelSize.width > 0 && pixelSize.height > 0 {
            referenceSize = pixelSize
        } else {
            referenceSize = CGSize(width: CGFloat(cgImage.width), height: CGFloat(cgImage.height))
        }
        let aspect = min(
            maxSize / max(1, referenceSize.width),
            maxSize / max(1, referenceSize.height)
        )
        let targetSize = NSSize(
            width: max(1, referenceSize.width * aspect),
            height: max(1, referenceSize.height * aspect)
        )
        return (cgImage, targetSize)
    }

    /// 把上面的同步解码丢到 detached 任务里执行（调用方保持在 MainActor）
    private nonisolated static func decodeThumbnailOffMain(
        id: String,
        pixelSize: CGSize,
        maxSize: CGFloat
    ) async -> (cgImage: CGImage, targetSize: NSSize)? {
        await Task.detached(priority: .userInitiated) {
            guard let url = HistoryPaths.resolvedThumbnailURL(for: id) else { return nil }
            return decodeThumbnailCGImage(url: url, pixelSize: pixelSize, maxSize: maxSize)
        }.value
    }

    /// 读 index.json；缺失或损坏返回 nil（触发重建）
    private nonisolated static func readIndexEntries() -> [HistoryIndexEntry]? {
        guard let data = try? Data(contentsOf: HistoryPaths.indexURL), !data.isEmpty else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode([HistoryIndexEntry].self, from: data)
    }

    /// 同步写 index.json（原子写；调用方已保证串行）
    private nonisolated static func writeIndexSync(_ entries: [HistoryIndexEntry]) {
        do {
            try FileManager.default.createDirectory(
                at: HistoryPaths.directory, withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            encoder.dateEncodingStrategy = .iso8601
            try encoder.encode(entries).write(to: HistoryPaths.indexURL, options: .atomic)
        } catch {
            Log.error(.history, "history.index.write_fail", ["err": error.localizedDescription])
        }
    }

    /// 索引缺失/损坏时扫描目录重建：按主图 `<id>.png` 修改时间排序（严格排除 `*.base.png`），
    /// 并探测配对 sidecar 还原 `hasEditableAnnotations`
    private nonisolated static func rebuildEntriesFromDirectory() -> [HistoryIndexEntry] {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(
            at: HistoryPaths.directory,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: .skipsHiddenFiles)
        else { return [] }
        let pngs = files.filter { url in
            let filename = url.lastPathComponent.lowercased()
            return url.pathExtension.lowercased() == "png" && !filename.hasSuffix(".base.png")
        }
        return pngs
            .sorted { modifiedAt($0) > modifiedAt($1) }
            .compactMap { url in
                let id = url.deletingPathExtension().lastPathComponent
                guard !id.isEmpty, let size = pixelSize(at: url) else { return nil }
                let hasEditable = hasEditableSidecar(id: id)
                return HistoryIndexEntry(
                    id: id,
                    date: modifiedAt(url),
                    width: size.width,
                    height: size.height,
                    sourceApp: nil,
                    windowTitle: nil,
                    ocrText: "",
                    hasEditableAnnotations: hasEditable,
                    annotationText: nil,
                    annotationIndexed: !hasEditable
                )
            }
    }

    private nonisolated static func modifiedAt(_ url: URL) -> Date {
        (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?
            .contentModificationDate ?? .distantPast
    }

    private nonisolated static func pixelSize(at url: URL) -> CGSize? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = (props[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
              let height = (props[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue
        else { return nil }
        return CGSize(width: CGFloat(width), height: CGFloat(height))
    }

    /// CGImage → PNG Data（ImageIO，不依赖 AppKit，线程安全；写入 Retina DPI 元数据对齐原生截图）
    private nonisolated static func encodePNG(_ image: CGImage, dpi: CGFloat = 144) -> Data? {
        let out = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            out, UTType.png.identifier as CFString, 1, nil)
        else { return nil }
        let safeDPI = max(72, dpi)
        let props: [CFString: Any] = [
            kCGImagePropertyDPIWidth: safeDPI,
            kCGImagePropertyDPIHeight: safeDPI,
        ]
        CGImageDestinationAddImage(destination, image, props as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return out as Data
    }

    /// 录屏首帧缩略图：等比压到长边 `<= 640px` 并编码为轻量 JPEG（绝不把大视频拷进 history 目录）
    private nonisolated static func encodeMediaThumbnailJPEG(
        _ image: CGImage,
        maxLongEdge: CGFloat = 640,
        quality: CGFloat = 0.78
    ) -> Data? {
        let targetImage = downscaledCGImage(image, maxLongEdge: maxLongEdge) ?? image
        let out = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            out, UTType.jpeg.identifier as CFString, 1, nil
        ) else { return nil }
        let props: [CFString: Any] = [
            kCGImageDestinationLossyCompressionQuality: quality,
        ]
        CGImageDestinationAddImage(destination, targetImage, props as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return out as Data
    }

    private nonisolated static func downscaledCGImage(_ image: CGImage, maxLongEdge: CGFloat) -> CGImage? {
        let width = image.width
        let height = image.height
        guard width > 0, height > 0 else { return nil }
        let limit = max(64, Int(maxLongEdge.rounded()))
        let longest = max(width, height)
        guard longest > limit else { return image }

        let ratio = CGFloat(limit) / CGFloat(longest)
        let targetW = max(1, Int((CGFloat(width) * ratio).rounded()))
        let targetH = max(1, Int((CGFloat(height) * ratio).rounded()))

        let colorSpace = image.colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: targetW,
            height: targetH,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        ) ?? CGContext(
            data: nil,
            width: targetW,
            height: targetH,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }
        ctx.interpolationQuality = .high
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: targetW, height: targetH))
        return ctx.makeImage()
    }

    private static func preferredRetinaDPI(forCanvasWidth canvasWidth: CGFloat?, pixelWidth: Int) -> CGFloat {
        if let canvasWidth, canvasWidth > 1 {
            let inferredScale = min(4, max(1, (CGFloat(pixelWidth) / canvasWidth).rounded()))
            return inferredScale * 72
        }
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) }
            ?? NSScreen.main
            ?? NSScreen.screens.first
        return max(1, screen?.backingScaleFactor ?? 2) * 72
    }

    /// id = ISO8601 时间戳 + 4 位随机大写十六进制后缀（同秒多次截图不冲突）
    private nonisolated static func makeID(date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        let suffix = String(format: "%04X", Int.random(in: 0..<0x10000))
        return formatter.string(from: date) + "-" + suffix
    }
}
