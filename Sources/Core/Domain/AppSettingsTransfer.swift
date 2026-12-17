import Foundation

/// 配置导入导出错误
public enum SettingsTransferError: Error, Equatable, Sendable {
    case invalidJSON(String)
    case unsupportedSchemaVersion(Int)
}

/// 配置导出外层信封（带 schema 版本与导出时间戳）
public struct SettingsExportEnvelope: Equatable, Sendable, Codable {
    public let schemaVersion: Int
    public let exportedAt: Date
    public let settings: AppSettings

    public init(
        schemaVersion: Int = AppSettingsTransfer.currentSchemaVersion,
        exportedAt: Date = Date(),
        settings: AppSettings
    ) {
        self.schemaVersion = schemaVersion
        self.exportedAt = exportedAt
        self.settings = settings
    }
}

/// 配置导入结果（含规范化后的配置、源 schema 版本与被拦截丢弃的无效/高危正则数量）
public struct SettingsImportResult: Equatable, Sendable {
    public let settings: AppSettings
    public let schemaVersion: Int
    public let droppedInvalidRegexCount: Int

    public init(settings: AppSettings, schemaVersion: Int, droppedInvalidRegexCount: Int) {
        self.settings = settings
        self.schemaVersion = schemaVersion
        self.droppedInvalidRegexCount = droppedInvalidRegexCount
    }
}

/// 应用设置 JSON 导出/导入与安全规范化入口
public enum AppSettingsTransfer {
    public static let currentSchemaVersion = 1

    /// 导出配置为格式化、键有序、ISO-8601 时间戳的 JSON 数据
    public static func exportJSON(_ settings: AppSettings, exportedAt: Date = Date()) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let envelope = SettingsExportEnvelope(
            schemaVersion: currentSchemaVersion,
            exportedAt: exportedAt,
            settings: settings
        )
        return try encoder.encode(envelope)
    }

    /// 从 JSON 数据导入配置并执行字段范围钳制与正则安全清洗
    public static func importJSON(_ data: Data) throws -> SettingsImportResult {
        let jsonObject: Any
        do {
            jsonObject = try JSONSerialization.jsonObject(with: data, options: [])
        } catch {
            throw SettingsTransferError.invalidJSON("无法解析 JSON：\(error.localizedDescription)")
        }

        guard let topDict = jsonObject as? [String: Any] else {
            throw SettingsTransferError.invalidJSON("配置文件顶层必须为 JSON 对象")
        }

        guard let versionRaw = topDict["schemaVersion"] else {
            throw SettingsTransferError.invalidJSON("缺少必需字段 schemaVersion")
        }
        guard let versionNumber = versionRaw as? NSNumber,
              CFGetTypeID(versionNumber) != CFBooleanGetTypeID() else {
            throw SettingsTransferError.invalidJSON("schemaVersion 必须为整数")
        }
        let version = versionNumber.intValue
        if Double(version) != versionNumber.doubleValue || version < 1 || version > currentSchemaVersion {
            if version < 1 || version > currentSchemaVersion {
                throw SettingsTransferError.unsupportedSchemaVersion(version)
            }
            throw SettingsTransferError.invalidJSON("schemaVersion 必须为整数")
        }

        guard topDict["settings"] is [String: Any] else {
            throw SettingsTransferError.invalidJSON("缺少必需字段 settings 对象")
        }

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let envelope: SettingsExportEnvelope
        do {
            envelope = try decoder.decode(SettingsExportEnvelope.self, from: data)
        } catch {
            throw SettingsTransferError.invalidJSON("配置信封解码失败：\(error.localizedDescription)")
        }

        var normalized = envelope.settings
        normalized.historyLimit = min(
            AppSettings.historyLimitRange.upperBound,
            max(AppSettings.historyLimitRange.lowerBound, normalized.historyLimit)
        )
        normalized.textClipboardLimit = min(
            AppSettings.textClipboardLimitRange.upperBound,
            max(AppSettings.textClipboardLimitRange.lowerBound, normalized.textClipboardLimit)
        )
        var cleanedIgnoredApps: [String] = []
        var seenIgnoredApps: Set<String> = []
        for rawApp in normalized.textClipboardIgnoredApps {
            let trimmed = rawApp.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let lowerKey = trimmed.lowercased()
            if seenIgnoredApps.insert(lowerKey).inserted {
                cleanedIgnoredApps.append(trimmed)
            }
        }
        normalized.textClipboardIgnoredApps = cleanedIgnoredApps
        normalized.imageExportQuality = ImageExportPolicy.clampedQuality(normalized.imageExportQuality)
        normalized.toolbarOrder = normalized.toolbarOrderSafe()

        let nonEmptyPatterns = normalized.redactionConfig.customRegexPatterns
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let droppedInvalidRegexCount = nonEmptyPatterns.filter {
            !SensitiveTextDetector.validateRegex($0).isValid
        }.count
        normalized.redactionConfig = normalized.redactionConfig.sanitized()
        normalized.aiWorkflowConfig = normalized.aiWorkflowConfig.sanitized()

        return SettingsImportResult(
            settings: normalized,
            schemaVersion: envelope.schemaVersion,
            droppedInvalidRegexCount: droppedInvalidRegexCount
        )
    }
}
