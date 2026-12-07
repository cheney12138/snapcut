import CoreGraphics
import Foundation

/// 录屏历史并入视觉记忆库（M10）的纯 Core 回归单测入口（不依赖 AppKit / HistoryStore）。
/// 由 scripts/test-history-media.sh 编译运行：
/// RGBAColor.swift + AnnotationModel.swift + HistoryRecord.swift + Log.swift + 本文件。
@main
struct TestHistoryMediaMain {

    static func main() {
        do {
            try test1LegacyIndexJsonDecodesWithoutLoss()
            try test2NewMediaRecordEncodeAndRoundTrip()
            try test3FilterRecordingsOnly()
            try test4SearchRecTokens()
            try test5RecordingsPlusStarredCombined()
            try test6SearchByFilenameAndFormatKeywords()
            try test7WiringAndArchitectureAudit()
            print("[TestHistoryMedia] ALL PASS ✅")
        } catch {
            print("[TestHistoryMedia] FAILED ❌: \(error)")
            exit(1)
        }
    }

    // MARK: - 场景 1：旧版无媒体字段的 JSON 100% 无损解码

    static func test1LegacyIndexJsonDecodesWithoutLoss() throws {
        print("[TestHistoryMedia] 场景1: 旧版 index.json 无媒体字段 100% 向后兼容解码")

        let legacyJSON = """
        [
          {
            "id": "2026-11-20T10:00:00Z-ABCD",
            "createdAt": "2026-11-20T10:00:00Z",
            "width": 1440,
            "height": 900,
            "sourceApp": "Xcode",
            "windowTitle": "ContentView.swift",
            "ocrText": "struct ContentView",
            "hasEditableAnnotations": true,
            "isStarred": true
          },
          {
            "id": "2026-11-19T08:30:00Z-1234",
            "createdAt": "2026-11-19T08:30:00Z",
            "width": 800,
            "height": 600
          }
        ]
        """

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decoded = try decoder.decode([HistoryRecord].self, from: Data(legacyJSON.utf8))

        try expectEqual(decoded.count, 2, "旧版 2 条记录完整解码")
        for record in decoded {
            try expectEqual(record.mediaKind, .image, "\(record.id) mediaKind 缺省为 .image")
            try expectTrue(record.mediaFilePath == nil, "\(record.id) mediaFilePath 缺省为 nil")
            try expectTrue(record.mediaDuration == nil, "\(record.id) mediaDuration 缺省为 nil")
            try expectTrue(record.mediaFileSizeBytes == nil, "\(record.id) mediaFileSizeBytes 缺省为 nil")
            try expectTrue(!record.isMediaRecording, "\(record.id) isMediaRecording == false")
            try expectTrue(record.mediaFileURL == nil, "\(record.id) mediaFileURL == nil")
        }
        try expectTrue(decoded[0].isStarred, "保留原有星标状态")
        try expectEqual(decoded[0].sourceApp, "Xcode", "保留原有 sourceApp")
    }

    // MARK: - 场景 2：新版含 .video / .gif 字段编码与往返解码

    static func test2NewMediaRecordEncodeAndRoundTrip() throws {
        print("[TestHistoryMedia] 场景2: 新版 .video / .gif HistoryRecord 编码与往返解码")

        let base = Date(timeIntervalSince1970: 1_733_500_000)
        let video = HistoryRecord(
            id: "rec-video-1",
            createdAt: base,
            width: 1920,
            height: 1080,
            sourceApp: "Simulator",
            windowTitle: "checkout-flow.mp4",
            ocrText: "",
            hasEditableAnnotations: false,
            isStarred: true,
            mediaKind: .video,
            mediaFilePath: "/Users/demo/Movies/checkout-flow.mp4",
            mediaDuration: 12.4,
            mediaFileSizeBytes: 4_850_120
        )
        let gif = HistoryRecord(
            id: "rec-gif-1",
            createdAt: base.addingTimeInterval(-60),
            width: 960,
            height: 600,
            sourceApp: "Figma",
            windowTitle: "hover-animation.gif",
            ocrText: "",
            hasEditableAnnotations: false,
            isStarred: false,
            mediaKind: .gif,
            mediaFilePath: "/Users/demo/Pictures/hover-animation.gif",
            mediaDuration: 4.5,
            mediaFileSizeBytes: 940_000
        )

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode([video, gif])

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decoded = try decoder.decode([HistoryRecord].self, from: data)

        try expectEqual(decoded, [video, gif], "编码后往返解码 100% 还原")
        try expectTrue(decoded[0].isMediaRecording, "video isMediaRecording == true")
        try expectTrue(decoded[1].isMediaRecording, "gif isMediaRecording == true")
        try expectEqual(
            decoded[0].mediaFileURL?.path,
            "/Users/demo/Movies/checkout-flow.mp4",
            "mediaFileURL 还原磁盘原路径"
        )
    }

    // MARK: - 场景 3：criteria.recordingsOnly = true 仅返回 .video 和 .gif

    static func test3FilterRecordingsOnly() throws {
        print("[TestHistoryMedia] 场景3: criteria.recordingsOnly = true 仅返回 .video 与 .gif")

        let base = Date(timeIntervalSince1970: 1_733_500_000)
        let records = [
            shot("img-new", base.addingTimeInterval(300), app: "Xcode", starred: true),
            media("vid-1", base.addingTimeInterval(200), kind: .video, file: "/tmp/demo-a.mp4", app: "Chrome"),
            shot("img-old", base.addingTimeInterval(150), app: "Chrome"),
            media("gif-star", base.addingTimeInterval(100), kind: .gif, file: "/tmp/demo-b.gif", app: "Figma", starred: true),
        ]

        let ids = self.ids(
            HistorySearch.filter(
                records,
                criteria: HistoryFilterCriteria(recordingsOnly: true)
            )
        )
        try expectEqual(ids, ["gif-star", "vid-1"], "recordingsOnly 仅返回录屏且星标置顶")
    }

    // MARK: - 场景 4：搜索 @rec / @录屏 / @video / @gif

    static func test4SearchRecTokens() throws {
        print("[TestHistoryMedia] 场景4: 搜索 @rec / @录屏 / @video / @gif 过滤")

        let base = Date(timeIntervalSince1970: 1_733_500_000)
        let records = [
            shot("img-1", base.addingTimeInterval(300), app: "Xcode"),
            media("vid-1", base.addingTimeInterval(200), kind: .video, file: "/tmp/login-flow.mp4", app: "Chrome"),
            media("gif-1", base.addingTimeInterval(100), kind: .gif, file: "/tmp/button-hover.gif", app: "Figma"),
        ]

        for query in ["@rec", "@REC", "@录屏", "@video"] {
            let ids = self.ids(HistorySearch.filter(records, query: query))
            try expectEqual(ids, ["vid-1", "gif-1"], "`\(query)` 仅返回录屏记录")
        }

        let gifOnly = self.ids(HistorySearch.filter(records, query: "@gif"))
        try expectEqual(gifOnly, ["gif-1"], "`@gif` 仅返回 GIF 录屏记录")

        let recAndApp = self.ids(HistorySearch.filter(records, query: "@rec @chrome"))
        try expectEqual(recAndApp, ["vid-1"], "`@rec @chrome` 叠加来源过滤")
    }

    // MARK: - 场景 5：录屏 + 星标组合过滤

    static func test5RecordingsPlusStarredCombined() throws {
        print("[TestHistoryMedia] 场景5: 录屏 + 星标组合过滤")

        let base = Date(timeIntervalSince1970: 1_733_500_000)
        let records = [
            shot("img-star", base.addingTimeInterval(400), app: "Xcode", starred: true),
            media("vid-star", base.addingTimeInterval(300), kind: .video, file: "/tmp/a.mp4", app: "Chrome", starred: true),
            media("vid-plain", base.addingTimeInterval(200), kind: .video, file: "/tmp/b.mp4", app: "Chrome", starred: false),
            media("gif-star", base.addingTimeInterval(100), kind: .gif, file: "/tmp/c.gif", app: "Figma", starred: true),
        ]

        let viaCriteria = self.ids(
            HistorySearch.filter(
                records,
                criteria: HistoryFilterCriteria(starredOnly: true, recordingsOnly: true)
            )
        )
        try expectEqual(viaCriteria, ["vid-star", "gif-star"], "criteria 双开关仅保留星标录屏")

        let viaTokens = self.ids(HistorySearch.filter(records, query: "@rec @star"))
        try expectEqual(viaTokens, ["vid-star", "gif-star"], "@rec @star 仅保留星标录屏")
    }

    // MARK: - 场景 6：按文件名 / 格式词（mp4 / gif / 录屏 / 文件名片段）搜索命中录屏

    static func test6SearchByFilenameAndFormatKeywords() throws {
        print("[TestHistoryMedia] 场景6: 按文件名与格式词（mp4 / gif / 文件名片段）搜索")

        let base = Date(timeIntervalSince1970: 1_733_500_000)
        // 故意不设 windowTitle，验证纯 Domain 搜索也能直接匹配 mediaFileURL.lastPathComponent 与格式词
        let records = [
            shot("img-1", base.addingTimeInterval(300), app: "Safari", ocr: "登录界面密码"),
            media("vid-1", base.addingTimeInterval(200), kind: .video, file: "/tmp/checkout-payment-2026.mp4", app: "Chrome", title: nil),
            media("gif-1", base.addingTimeInterval(100), kind: .gif, file: "/tmp/toast-bounce.gif", app: "Figma", title: nil),
        ]

        try expectEqual(
            self.ids(HistorySearch.filter(records, query: "mp4")),
            ["vid-1"],
            "搜索 mp4 命中视频记录"
        )
        try expectEqual(
            self.ids(HistorySearch.filter(records, query: "gif")),
            ["gif-1"],
            "搜索 gif 命中 GIF 记录"
        )
        try expectEqual(
            self.ids(HistorySearch.filter(records, query: "payment-2026")),
            ["vid-1"],
            "搜索文件名片段命中对应录屏"
        )
        try expectEqual(
            self.ids(HistorySearch.filter(records, query: "bounce")),
            ["gif-1"],
            "搜索文件名片段命中对应 GIF"
        )
        try expectEqual(
            self.ids(HistorySearch.filter(records, query: "录屏")),
            ["vid-1", "gif-1"],
            "搜索「录屏」命中所有媒体录制记录"
        )
    }

    // MARK: - 场景 7：M10 六边形架构与接线审计

    static func test7WiringAndArchitectureAudit() throws {
        print("[TestHistoryMedia] 场景7: M10 六边形红线与接线契约审计")

        let ports = normalizeSource(try repoFile("Sources/Core/Ports/Ports.swift"))
        let store = normalizeSource(try repoFile("Sources/Adapters/History/HistoryStore.swift"))
        let panel = normalizeSource(try repoFile("Sources/UI/History/HistorySpotlightPanel.swift"))
        let coordinator = normalizeSource(try repoFile("Sources/App/AppCoordinator.swift"))

        try expectTrue(ports.contains("func recordMedia(_ result: RecordingResult, sourceApp: String?)"), "Ports 定义 recordMedia")
        try expectTrue(ports.contains("func removeMediaRecord(forFileURL url: URL)"), "Ports 定义 removeMediaRecord")

        try expectTrue(store.contains("encodeMediaThumbnailJPEG"), "HistoryStore 仅落盘轻量 JPEG 缩略图")
        try expectTrue(store.contains("item.mediaKind == .image"), "HistoryStore 跳过录屏缩略图的 Vision OCR")
        try expectTrue(store.contains("func removeMediaRecord(forFileURL url: URL)"), "HistoryStore 实现 removeMediaRecord")

        try expectTrue(!panel.contains("HistoryStore."), "HistorySpotlightPanel 不直连 HistoryStore")
        try expectTrue(panel.contains("var onOpenMedia:"), "HistorySpotlightPanel 注入 onOpenMedia")
        try expectTrue(panel.contains("var onCopyMediaFile:"), "HistorySpotlightPanel 注入 onCopyMediaFile")
        try expectTrue(panel.contains("var onRevealMediaInFinder:"), "HistorySpotlightPanel 注入 onRevealMediaInFinder")

        try expectTrue(coordinator.contains("HistoryStore.shared.recordMedia(finalResult"), "录制完成自动写入视觉记忆库")
        try expectTrue(coordinator.contains("HistoryStore.shared.recordMedia(trimmed"), "裁剪完成后刷新视觉记忆库")
        try expectTrue(coordinator.contains("HistoryStore.shared.recordMedia(gifResult"), "转 GIF 完成后收录进视觉记忆库")
        try expectTrue(coordinator.contains("HistoryStore.shared.recordMedia(exported"), "导出 MP4 完成后收录进视觉记忆库")
        try expectTrue(coordinator.contains("HistoryStore.shared.removeMediaRecord(forFileURL: url)"), "丢弃视频同步移除视觉记忆库死链")
    }

    // MARK: - 工具方法

    static func shot(
        _ id: String,
        _ createdAt: Date,
        app: String?,
        ocr: String = "screenshot",
        starred: Bool = false
    ) -> HistoryRecord {
        HistoryRecord(
            id: id,
            createdAt: createdAt,
            width: 800,
            height: 600,
            sourceApp: app,
            windowTitle: nil,
            ocrText: ocr,
            hasEditableAnnotations: false,
            isStarred: starred
        )
    }

    static func media(
        _ id: String,
        _ createdAt: Date,
        kind: HistoryMediaKind,
        file: String,
        app: String?,
        title: String? = nil,
        starred: Bool = false
    ) -> HistoryRecord {
        HistoryRecord(
            id: id,
            createdAt: createdAt,
            width: 1280,
            height: 720,
            sourceApp: app,
            windowTitle: title,
            ocrText: "",
            hasEditableAnnotations: false,
            isStarred: starred,
            mediaKind: kind,
            mediaFilePath: file,
            mediaDuration: kind == .video ? 12.0 : 4.0,
            mediaFileSizeBytes: 1_024_000
        )
    }

    static func ids(_ matches: [HistorySearchMatch]) -> [String] {
        matches.map(\.record.id)
    }

    static func repoFile(_ relativePath: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let url = root.appendingPathComponent(relativePath)
        guard let text = try? String(contentsOf: url, encoding: .utf8) else {
            throw Failure.message("读不到源文件 \(relativePath)")
        }
        return text
    }

    static func normalizeSource(_ text: String) -> String {
        text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    enum Failure: Error, CustomStringConvertible {
        case message(String)
        var description: String {
            switch self {
            case .message(let text): return text
            }
        }
    }

    static func expectTrue(_ condition: Bool, _ label: String) throws {
        guard condition else { throw Failure.message("\(label)：期望 true，实际 false") }
    }

    static func expectEqual<T: Equatable>(_ actual: T, _ expected: T, _ label: String) throws {
        guard actual == expected else {
            throw Failure.message("\(label)：期望 \(expected)，实际 \(actual)")
        }
    }
}
