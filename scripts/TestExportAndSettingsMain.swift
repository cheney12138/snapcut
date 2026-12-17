import CoreGraphics
import Foundation

/// `AppSettings.swift` 引用了 `EditorSession.Tool`，这里提供最小等价枚举以直接编译真实 Core 领域文件。
enum EditorSession {
    enum Tool: Int, CaseIterable {
        case none = 0
        case arrow = 1
        case rect = 2
        case text = 3
        case mosaic = 4
        case sequence = 5
        case highlight = 6
        case ellipse = 7
        case spotlight = 8
    }
}

/// 导出策略、取色历史栈与设置导入导出纯 Core 验证入口。
/// 由 `scripts/test-export-and-settings.sh` 在 Release (-O) + Debug (-Onone) 双口径下以 Swift 6 编译运行。
@main
struct TestExportAndSettingsMain {
    static func main() {
        do {
            try test1ImageExportFormatAndScaleProperties()
            try test2ImageExportPolicyDownscaleAndQualityClamping()
            try test3ColorHistoryStackAndFormatting()
            try test4AppSettingsDecodesLegacyV0701JSON()
            try test5AppSettingsTransferRoundTripAndSanitization()
            try test6AppSettingsTransferRejectsInvalidAndUnsupportedVersions()
            try test7F0TextClipboardConvergenceAndAIWorkflowSettingsCompat()
            print("[TestExportAndSettings] ALL PASS ✅")
        } catch {
            print("[TestExportAndSettings] FAILED ❌: \(error)")
            exit(1)
        }
    }

    // MARK: - 场景 1：ImageExportFormat 与 ImageExportScale 契约

    static func test1ImageExportFormatAndScaleProperties() throws {
        print("[TestExportAndSettings] 场景1: ImageExportFormat 与 ImageExportScale 属性")

        try expectEqual(ImageExportFormat.png.fileExtension, "png", "PNG 扩展名")
        try expectEqual(ImageExportFormat.jpeg.fileExtension, "jpg", "JPEG 扩展名")
        try expectEqual(ImageExportFormat.heic.fileExtension, "heic", "HEIC 扩展名")

        try expectEqual(ImageExportFormat.png.displayName, "PNG", "PNG 名称")
        try expectEqual(ImageExportFormat.jpeg.displayName, "JPEG", "JPEG 名称")
        try expectEqual(ImageExportFormat.heic.displayName, "HEIC", "HEIC 名称")

        try expectEqual(ImageExportFormat.png.supportsAlpha, true, "PNG 支持透明")
        try expectEqual(ImageExportFormat.heic.supportsAlpha, true, "HEIC 支持透明")
        try expectEqual(ImageExportFormat.jpeg.supportsAlpha, false, "JPEG 不支持透明")

        try expectEqual(ImageExportFormat.png.supportsLossyQuality, false, "PNG 无损")
        try expectEqual(ImageExportFormat.jpeg.supportsLossyQuality, true, "JPEG 有损")
        try expectEqual(ImageExportFormat.heic.supportsLossyQuality, true, "HEIC 有损")

        try expectOptionalEqual(ImageExportFormat.fromFileExtension("png"), .png, "识别 png")
        try expectOptionalEqual(ImageExportFormat.fromFileExtension(".PNG"), .png, "识别 .PNG")
        try expectOptionalEqual(ImageExportFormat.fromFileExtension("jpg"), .jpeg, "识别 jpg")
        try expectOptionalEqual(ImageExportFormat.fromFileExtension("JPEG"), .jpeg, "识别 JPEG")
        try expectOptionalEqual(ImageExportFormat.fromFileExtension("heic"), .heic, "识别 heic")
        try expectOptionalEqual(ImageExportFormat.fromFileExtension("HEIF"), .heic, "识别 HEIF")
        try expectOptionalEqual(ImageExportFormat.fromFileExtension("webp"), nil, "不识别 webp")

        try expectEqual(ImageExportScale.native.shortLabel, "原图 Retina", "native 标签")
        try expectEqual(ImageExportScale.logical1x.shortLabel, "1× 逻辑", "logical1x 标签")
    }

    // MARK: - 场景 2：2×→1× 降采样、1× 不降采样、奇数尺寸与 NaN 质量钳制

    static func test2ImageExportPolicyDownscaleAndQualityClamping() throws {
        print("[TestExportAndSettings] 场景2: ImageExportPolicy 分辨率换算与质量钳制")

        let down2x = ImageExportPolicy.resolvedOutput(
            pixelWidth: 1600,
            pixelHeight: 900,
            sourceScale: 2.0,
            mode: .logical1x
        )
        try expectEqual(
            down2x,
            ResolvedImageExportSize(pixelWidth: 800, pixelHeight: 450, outputScale: 1.0, dpi: 72.0, needsDownscale: true),
            "2× 图选 1× 逻辑导出正确减半"
        )

        let odd2x = ImageExportPolicy.resolvedOutput(
            pixelWidth: 101,
            pixelHeight: 201,
            sourceScale: 2.0,
            mode: .logical1x
        )
        try expectEqual(
            odd2x,
            ResolvedImageExportSize(pixelWidth: 51, pixelHeight: 101, outputScale: 1.0, dpi: 72.0, needsDownscale: true),
            "奇数像素按四舍五入且最小为 1"
        )

        let stay1x = ImageExportPolicy.resolvedOutput(
            pixelWidth: 800,
            pixelHeight: 600,
            sourceScale: 1.0,
            mode: .logical1x
        )
        try expectEqual(
            stay1x,
            ResolvedImageExportSize(pixelWidth: 800, pixelHeight: 600, outputScale: 1.0, dpi: 72.0, needsDownscale: false),
            "1× 源图选 1× 模式不降采样"
        )

        let native2x = ImageExportPolicy.resolvedOutput(
            pixelWidth: 1600,
            pixelHeight: 900,
            sourceScale: 2.0,
            mode: .native
        )
        try expectEqual(
            native2x,
            ResolvedImageExportSize(pixelWidth: 1600, pixelHeight: 900, outputScale: 2.0, dpi: 144.0, needsDownscale: false),
            "2× 原图模式保留像素与 144 DPI"
        )

        let tiny1x = ImageExportPolicy.resolvedOutput(
            pixelWidth: 0,
            pixelHeight: -5,
            sourceScale: .nan,
            mode: .logical1x
        )
        try expectEqual(
            tiny1x,
            ResolvedImageExportSize(pixelWidth: 1, pixelHeight: 1, outputScale: 1.0, dpi: 72.0, needsDownscale: false),
            "非法尺寸与 NaN 缩放安全兜底"
        )

        try expectApprox(ImageExportPolicy.clampedQuality(.nan), 0.86, "NaN 回落默认值")
        try expectApprox(ImageExportPolicy.clampedQuality(.infinity), 0.86, "+Inf 回落默认值")
        try expectApprox(ImageExportPolicy.clampedQuality(-.infinity), 0.86, "-Inf 回落默认值")
        try expectApprox(ImageExportPolicy.clampedQuality(0.10), 0.50, "低于下界钳制 0.50")
        try expectApprox(ImageExportPolicy.clampedQuality(1.50), 1.00, "高于上界钳制 1.00")

        let opts = ImageExportOptions(format: .jpeg, scale: .logical1x, quality: .nan)
        try expectApprox(opts.quality, 0.86, "ImageExportOptions.init 自动钳制")
    }

    // MARK: - 场景 3：ColorHistoryStack（容量 8 / 去重置顶 / HEX-RGB-HSL / 清空）

    static func test3ColorHistoryStackAndFormatting() throws {
        print("[TestExportAndSettings] 场景3: ColorHistoryStack 与颜色格式化")

        let pureRed = ColorHistoryEntry(r: 255, g: 0, b: 0)
        try expectEqual(pureRed.hexString, "#FF0000", "纯红 HEX")
        try expectEqual(pureRed.rgbString, "rgb(255, 0, 0)", "纯红 RGB")
        try expectEqual(pureRed.hslString, "hsl(0, 100%, 50%)", "纯红 HSL")

        let sample = ColorHistoryEntry(r: 59, g: 130, b: 246)
        try expectEqual(sample.hexString, "#3B82F6", "Tailwind Blue HEX")
        try expectEqual(sample.rgbString, "rgb(59, 130, 246)", "Tailwind Blue RGB")
        try expectEqual(sample.hslString, "hsl(217, 91%, 60%)", "Tailwind Blue HSL")

        var stack = ColorHistoryStack()
        try expectEqual(stack.capacity, 8, "默认容量 8")
        for idx in 0..<10 {
            stack.push(ColorHistoryEntry(r: UInt8(idx), g: UInt8(idx * 2), b: UInt8(idx * 3)))
        }
        try expectEqual(stack.entries.count, 8, "超出容量 8 截断尾部")
        try expectEqual(stack.entries.first, ColorHistoryEntry(r: 9, g: 18, b: 27), "最新压入在 index 0")
        try expectEqual(stack.entries.last, ColorHistoryEntry(r: 2, g: 4, b: 6), "最旧 0、1 被淘汰")

        // 压入已存在的条目：去重并置顶
        let promoted = ColorHistoryEntry(r: 4, g: 8, b: 12)
        stack.push(promoted)
        try expectEqual(stack.entries.count, 8, "去重置顶后容量仍为 8")
        try expectEqual(stack.entries.first, promoted, "重复色值置顶到 index 0")
        try expectEqual(stack.entries.filter { $0 == promoted }.count, 1, "栈中无重复条目")

        let encoded = try JSONEncoder().encode(stack)
        let decoded = try JSONDecoder().decode(ColorHistoryStack.self, from: encoded)
        try expectEqual(decoded, stack, "ColorHistoryStack Codable 往返一致")

        stack.clear()
        try expectTrue(stack.entries.isEmpty, "clear 后历史为空")
    }

    // MARK: - 场景 4：AppSettings 解码 v0.7.0.1 历史 JSON（100% 保留旧值且新字段回落默认）

    static func test4AppSettingsDecodesLegacyV0701JSON() throws {
        print("[TestExportAndSettings] 场景4: AppSettings 解码 v0.7.0.1 历史 JSON")

        let legacyJSON = #"""
        {
          "afterCapture": "save",
          "saveDirectoryPath": "~/Desktop/MyShots",
          "filenameStyle": "appAndTime",
          "historyLimit": 88,
          "showCopyNotification": false,
          "playCaptureSound": true,
          "hotkeyRegion": "ctrl+shift+1",
          "hotkeyFullScreen": "ctrl+shift+2",
          "editorHotkeys": {
            "undo": "cmd+z",
            "done": "return"
          },
          "toolbarOrder": [2, 1, 3, 206],
          "toolbarSize": "large",
          "hotkeyHistorySpotlight": "opt+cmd+v",
          "hotkeyRecordVideo": "opt+cmd+r",
          "hotkeyRecordGIF": "opt+cmd+g",
          "autoIndexHistoryOCR": false,
          "spotlightHotkeys": {
            "copyImage": "return"
          },
          "recordingOptions": {
            "format": "gif",
            "mp4FPS": 30,
            "captureSystemAudio": false,
            "captureMicrophone": true,
            "showCursor": false,
            "gifFPS": 20,
            "gifScale1x": true
          }
        }
        """#

        let data = try XCTUnwrapData(legacyJSON.data(using: .utf8), "legacy JSON UTF-8")
        let decoded = try JSONDecoder().decode(AppSettings.self, from: data)

        try expectEqual(decoded.afterCapture, .save, "保留 afterCapture")
        try expectEqual(decoded.saveDirectoryPath, "~/Desktop/MyShots", "保留 saveDirectoryPath")
        try expectEqual(decoded.filenameStyle, .appAndTime, "保留 filenameStyle")
        try expectEqual(decoded.historyLimit, 88, "保留 historyLimit")
        try expectEqual(decoded.showCopyNotification, false, "保留 showCopyNotification")
        try expectEqual(decoded.playCaptureSound, true, "保留 playCaptureSound")
        try expectEqual(decoded.hotkeyRegion, "ctrl+shift+1", "保留 hotkeyRegion")
        try expectEqual(decoded.toolbarSize, .large, "保留 toolbarSize")
        try expectEqual(decoded.autoIndexHistoryOCR, false, "保留 autoIndexHistoryOCR")
        try expectEqual(decoded.recordingOptions.format, .gif, "保留 recordingOptions.format")
        try expectEqual(decoded.recordingOptions.gifFPS, 20, "保留 recordingOptions.gifFPS")
        try expectEqual(decoded.smartClipboardImagePrompt, false, "缺失 smartClipboardImagePrompt 回落 false")
        try expectEqual(decoded.historyAutoCleanDays, .never, "缺失 historyAutoCleanDays 回落 .never")
        try expectEqual(decoded.imageExportFormat, .png, "缺失 imageExportFormat 回落 .png")
        try expectEqual(decoded.imageExportScale, .native, "缺失 imageExportScale 回落 .native")
        try expectApprox(decoded.imageExportQuality, 0.86, "缺失 imageExportQuality 回落 0.86")
        try expectEqual(decoded.redactionConfig, .default, "缺失 redactionConfig 回落 .default")
        try expectEqual(decoded.imageExportOptions, ImageExportOptions(format: .png, scale: .native, quality: 0.86), "便捷属性一致")
        try expectEqual(decoded.textClipboardEnabled, false, "缺失 textClipboardEnabled 回落 false")
        try expectEqual(decoded.aiWorkflowConfig, .default, "缺失 aiWorkflowConfig 回落 .default")
        try expectEqual(decoded.editorHotkey(for: "sendToAI"), "cmd+return", "缺失 sendToAI 热键自动补齐 cmd+return")
    }

    // MARK: - 场景 5：AppSettingsTransfer 导出/导入往返 + 越界钳制 + 过滤非法正则计数

    static func test5AppSettingsTransferRoundTripAndSanitization() throws {
        print("[TestExportAndSettings] 场景5: AppSettingsTransfer 导出/导入与规范化清洗")

        var custom = AppSettings.defaultSettings
        custom.afterCapture = .pin
        custom.historyLimit = 120
        custom.imageExportFormat = .heic
        custom.imageExportScale = .logical1x
        custom.imageExportQuality = 0.72
        custom.redactionConfig = RedactionRuleConfig(
            enabledBuiltInKinds: [.email, .apiKey],
            customKeywords: ["InternalSecret"],
            customRegexPatterns: [#"EMP-\d{4,6}"#],
            whitelistKeywords: ["dev@example.com"]
        )

        let exportedData = try AppSettingsTransfer.exportJSON(custom, exportedAt: Date(timeIntervalSince1970: 1_797_000_000))
        let imported = try AppSettingsTransfer.importJSON(exportedData)
        try expectEqual(imported.schemaVersion, AppSettingsTransfer.currentSchemaVersion, "schemaVersion 为 1")
        try expectEqual(imported.droppedInvalidRegexCount, 0, "干净配置无正则被过滤")
        try expectEqual(imported.settings, custom, "导出/导入往返完全一致")

        // 构造含越界字段 + 非法/高危正则的导入 JSON
        let dirtyJSON = #"""
        {
          "schemaVersion": 1,
          "exportedAt": "2026-12-11T07:00:00Z",
          "settings": {
            "afterCapture": "copy",
            "historyLimit": 9999,
            "toolbarOrder": [206, 3, 1],
            "imageExportFormat": "jpeg",
            "imageExportScale": "logical1x",
            "imageExportQuality": 0.15,
            "redactionConfig": {
              "enabledBuiltInKinds": ["email", "custom", "email"],
              "customKeywords": ["  TokenX  ", "", "TokenX"],
              "customRegexPatterns": ["(a+)+", "ORDER-\\d+", "[broken", "   "],
              "whitelistKeywords": [" ok@local "]
            }
          }
        }
        """#

        let dirtyResult = try AppSettingsTransfer.importJSON(XCTUnwrapData(dirtyJSON.data(using: .utf8), "dirty JSON"))
        try expectEqual(dirtyResult.settings.historyLimit, 200, "historyLimit 钳制到 200")
        try expectApprox(dirtyResult.settings.imageExportQuality, 0.50, "imageExportQuality 钳制到 0.50")
        try expectEqual(dirtyResult.settings.toolbarOrder.prefix(2), [3, 1], "toolbarOrderSafe 剔除 206 并补齐缺漏")
        try expectEqual(dirtyResult.settings.toolbarOrder.count, 8, "toolbarOrderSafe 补齐全部 8 个工具")
        try expectEqual(dirtyResult.droppedInvalidRegexCount, 2, "统计被丢弃的 ReDoS + 语法错误正则数量为 2")
        try expectEqual(
            dirtyResult.settings.redactionConfig,
            RedactionRuleConfig(
                enabledBuiltInKinds: [.email],
                customKeywords: ["TokenX"],
                customRegexPatterns: [#"ORDER-\d+"#],
                whitelistKeywords: ["ok@local"]
            ),
            "redactionConfig 清洗完成"
        )
    }

    // MARK: - 场景 6：损坏 JSON / 空对象 / 更高 schemaVersion 拒绝

    static func test6AppSettingsTransferRejectsInvalidAndUnsupportedVersions() throws {
        print("[TestExportAndSettings] 场景6: 拒绝损坏 JSON、空对象与更高 schemaVersion")

        let corrupted = Data("{bad json".utf8)
        do {
            _ = try AppSettingsTransfer.importJSON(corrupted)
            throw Failure.message("损坏 JSON 应该抛错")
        } catch let err as SettingsTransferError {
            guard case .invalidJSON = err else {
                throw Failure.message("损坏 JSON 期望 .invalidJSON，实际 \(err)")
            }
        }

        let emptyObj = Data("{}".utf8)
        do {
            _ = try AppSettingsTransfer.importJSON(emptyObj)
            throw Failure.message("空 JSON {} 不应通过校验")
        } catch let err as SettingsTransferError {
            guard case .invalidJSON = err else {
                throw Failure.message("空 JSON 期望 .invalidJSON，实际 \(err)")
            }
        }

        let futureVersion = Data(#"{"schemaVersion":99,"exportedAt":"2026-12-11T07:00:00Z","settings":{}}"#.utf8)
        do {
            _ = try AppSettingsTransfer.importJSON(futureVersion)
            throw Failure.message("schemaVersion 99 应该抛错")
        } catch let err as SettingsTransferError {
            try expectEqual(err, .unsupportedSchemaVersion(99), "更高 schemaVersion 报错")
        }
    }

    // MARK: - 场景 7：F0 文本剪贴板收敛与 AIWorkflowSettings 兼容清洗

    static func test7F0TextClipboardConvergenceAndAIWorkflowSettingsCompat() throws {
        print("[TestExportAndSettings] 场景7: F0 文本剪贴板收敛与 AIWorkflowSettings 兼容清洗")

        // 1. 验证默认关闭文本剪贴板历史
        try expectEqual(
            AppSettings.defaultSettings.textClipboardEnabled,
            false,
            "defaultSettings.textClipboardEnabled 默认 false"
        )

        // 2. 老配置显式写 textClipboardEnabled: true 时完整保留（绝不强行重置老用户）
        let legacyEnabledJSON = #"""
        {
          "afterCapture": "copy",
          "textClipboardEnabled": true
        }
        """#
        let legacyEnabledData = try XCTUnwrapData(legacyEnabledJSON.data(using: .utf8), "legacy enabled JSON")
        let decodedLegacyEnabled = try JSONDecoder().decode(AppSettings.self, from: legacyEnabledData)
        try expectEqual(decodedLegacyEnabled.textClipboardEnabled, true, "老配置显式 textClipboardEnabled: true 完整保留")

        // 3. 喂入含 aiWorkflowConfig 与非法 storyboardDefaultFrameCount: 99 的 JSON，校验导入清洗与往返一致
        let baseExported = try AppSettingsTransfer.exportJSON(
            AppSettings.defaultSettings,
            exportedAt: Date(timeIntervalSince1970: 1_797_000_000)
        )
        var topObj = (try JSONSerialization.jsonObject(with: baseExported) as? [String: Any]) ?? [:]
        var settingsObj = (topObj["settings"] as? [String: Any]) ?? [:]
        var aiObj = (settingsObj["aiWorkflowConfig"] as? [String: Any]) ?? [:]
        aiObj["storyboardDefaultFrameCount"] = 99
        settingsObj["aiWorkflowConfig"] = aiObj
        settingsObj["textClipboardEnabled"] = true
        topObj["settings"] = settingsObj

        let dirtyAIData = try JSONSerialization.data(withJSONObject: topObj, options: [])
        let importedAI = try AppSettingsTransfer.importJSON(dirtyAIData)
        try expectEqual(importedAI.settings.textClipboardEnabled, true, "导入保留 textClipboardEnabled: true")
        try expectTrue(
            [4, 6, 8].contains(importedAI.settings.aiWorkflowConfig.storyboardDefaultFrameCount),
            "非法 storyboardDefaultFrameCount: 99 自动收敛到合法值 {4, 6, 8}"
        )

        let roundTripData = try AppSettingsTransfer.exportJSON(
            importedAI.settings,
            exportedAt: Date(timeIntervalSince1970: 1_797_000_000)
        )
        let roundTripResult = try AppSettingsTransfer.importJSON(roundTripData)
        try expectEqual(roundTripResult.settings, importedAI.settings, "aiWorkflowConfig 清洗后往返一致")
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

    static func XCTUnwrapData(_ data: Data?, _ label: String) throws -> Data {
        guard let data else { throw Failure.message("\(label)：Data 为 nil") }
        return data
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
}
