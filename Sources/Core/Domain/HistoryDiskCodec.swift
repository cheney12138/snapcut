import Foundation

/// 历史磁盘落盘路径、Sidecar 解码与脱敏隐私守卫的单一真源（Pure Core，零 AppKit / Vision / SCK）。
///
/// 同时编入 `Snapcut` 主 App（供 `HistoryStore` 使用）与 `snapcut-mcp` Helper（供 `HistoryDiskReader` 使用），
/// 从架构上杜绝双端路径漂移或「主 App 有脱敏守卫、MCP Helper 漏守卫」的分叉问题。
public enum HistoryDiskCodec {
    /// 校验记录 ID 安全性，防止路径穿越（拒绝空串、`.`、`..`、`/`、`\`）
    public static func isSafeRecordID(_ id: String) -> Bool {
        guard !id.isEmpty, id != ".", id != ".." else { return false }
        return !id.contains("/") && !id.contains("\\")
    }

    public static func indexURL(in directory: URL) -> URL {
        directory.appendingPathComponent("index.json", isDirectory: false)
    }

    public static func imageURL(in directory: URL, id: String) -> URL {
        directory.appendingPathComponent("\(id).png", isDirectory: false)
    }

    public static func mediaThumbnailURL(in directory: URL, id: String) -> URL {
        directory.appendingPathComponent("\(id).jpg", isDirectory: false)
    }

    public static func baseImageURL(in directory: URL, id: String) -> URL {
        directory.appendingPathComponent("\(id).base.png", isDirectory: false)
    }

    public static func annotationsURL(in directory: URL, id: String) -> URL {
        directory.appendingPathComponent("\(id).annotations.json", isDirectory: false)
    }

    public static func eventsURL(in directory: URL, id: String) -> URL {
        directory.appendingPathComponent("\(id).events.json", isDirectory: false)
    }

    public static func motionURL(in directory: URL, id: String) -> URL {
        directory.appendingPathComponent("\(id).motion.json", isDirectory: false)
    }

    public static func transcriptURL(in directory: URL, id: String) -> URL {
        directory.appendingPathComponent("\(id).transcript.json", isDirectory: false)
    }

    public static func semanticContextURL(in directory: URL, id: String) -> URL {
        directory.appendingPathComponent("\(id).context.json", isDirectory: false)
    }

    /// 唯一脱敏隐私守卫：只要标注集合里存在任意 `.mosaic` 脱敏块，严禁向外暴露未打码的 `<id>.base.png` 底图。
    public static func shouldForbidCleanBaseImage(annotations: [AnnotationModel]?) -> Bool {
        guard let annotations, !annotations.isEmpty else { return false }
        return AnnotationManifestFormatter.hasMosaicRedaction(in: annotations)
    }

    /// 统一解析图像读取候选路径列表与是否允许读取干净底图：
    /// - 仅当 `mediaKind == .image && !includeAnnotations && !shouldForbidCleanBaseImage(annotations:)` 时，
    ///   才允许优先尝试 `<id>.base.png`；
    /// - 一旦存在马赛克脱敏，无论调用方是否传 `includeAnnotations: false`，候选列表绝不包含 `.base.png`。
    public static func resolveImageCandidateURLs(
        in directory: URL,
        recordID: String,
        mediaKind: HistoryMediaKind,
        includeAnnotations: Bool,
        annotations: [AnnotationModel]?
    ) -> (urls: [URL], allowCleanBase: Bool) {
        guard isSafeRecordID(recordID) else { return ([], false) }
        let png = imageURL(in: directory, id: recordID)
        let jpg = mediaThumbnailURL(in: directory, id: recordID)
        let allowCleanBase = mediaKind == .image
            && !includeAnnotations
            && !shouldForbidCleanBaseImage(annotations: annotations)
        if allowCleanBase {
            return ([baseImageURL(in: directory, id: recordID), png, jpg], true)
        }
        let ordered = mediaKind == .image ? [png, jpg] : [jpg, png]
        return (ordered, false)
    }

    /// 解码 `<id>.annotations.json` 可重编矢量标注载荷
    public static func decodeAnnotations(in directory: URL, id: String) -> EditableSessionPayload? {
        guard isSafeRecordID(id) else { return nil }
        let url = annotationsURL(in: directory, id: id)
        guard FileManager.default.fileExists(atPath: url.path),
              let data = try? Data(contentsOf: url),
              !data.isEmpty else {
            return nil
        }
        return try? JSONDecoder().decode(EditableSessionPayload.self, from: data)
    }

    /// 解码 `<id>.events.json` 录屏遥测事件文件
    public static func decodeTelemetry(in directory: URL, id: String) -> RecordingTelemetryFile? {
        guard isSafeRecordID(id) else { return nil }
        let url = eventsURL(in: directory, id: id)
        guard FileManager.default.fileExists(atPath: url.path),
              let data = try? Data(contentsOf: url),
              !data.isEmpty else {
            return nil
        }
        return try? JSONDecoder().decode(RecordingTelemetryFile.self, from: data)
    }

    /// 解码 `<id>.transcript.json` 录屏离线语音转写 Sidecar 文件
    public static func decodeTranscript(in directory: URL, id: String) -> RecordingTranscriptFile? {
        guard isSafeRecordID(id) else { return nil }
        let url = transcriptURL(in: directory, id: id)
        guard FileManager.default.fileExists(atPath: url.path),
              let data = try? Data(contentsOf: url),
              !data.isEmpty else {
            return nil
        }
        return try? JSONDecoder().decode(RecordingTranscriptFile.self, from: data)
    }

    /// 解码 `<id>.context.json` 截图 Desktop Grab 语义上下文 Sidecar 文件
    public static func decodeSemanticContext(in directory: URL, id: String) -> CaptureSemanticContextFile? {
        guard isSafeRecordID(id) else { return nil }
        let url = semanticContextURL(in: directory, id: id)
        guard FileManager.default.fileExists(atPath: url.path),
              let data = try? Data(contentsOf: url),
              !data.isEmpty else {
            return nil
        }
        return try? JSONDecoder().decode(CaptureSemanticContextFile.self, from: data)
    }
}
