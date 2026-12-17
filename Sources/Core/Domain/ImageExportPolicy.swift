import CoreGraphics
import Foundation

/// 截图导出图片格式（纯 Core 领域模型，零 AppKit / ImageIO / UTType 依赖）
public enum ImageExportFormat: String, Codable, Sendable, CaseIterable {
    case png
    case jpeg
    case heic

    /// 导出文件扩展名
    public var fileExtension: String {
        switch self {
        case .png: return "png"
        case .jpeg: return "jpg"
        case .heic: return "heic"
        }
    }

    /// 设置与菜单展示名称
    public var displayName: String {
        switch self {
        case .png: return "PNG"
        case .jpeg: return "JPEG"
        case .heic: return "HEIC"
        }
    }

    /// 是否支持透明通道（JPEG 不支持透明通道，导出前需铺白底）
    public var supportsAlpha: Bool {
        switch self {
        case .png, .heic: return true
        case .jpeg: return false
        }
    }

    /// 是否支持有损压缩质量调节
    public var supportsLossyQuality: Bool {
        switch self {
        case .jpeg, .heic: return true
        case .png: return false
        }
    }

    /// 从文件扩展名解析格式（大小写不敏感，识别 png/jpg/jpeg/heic/heif）
    public static func fromFileExtension(_ ext: String) -> ImageExportFormat? {
        var normalized = ext.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if normalized.hasPrefix(".") {
            normalized.removeFirst()
        }
        switch normalized {
        case "png":
            return .png
        case "jpg", "jpeg":
            return .jpeg
        case "heic", "heif":
            return .heic
        default:
            return nil
        }
    }
}

/// 截图导出分辨率模式
public enum ImageExportScale: String, Codable, Sendable, CaseIterable {
    /// 保留显示器物理像素（如 Retina 2× 原图）
    case native
    /// 降采样为 1× 逻辑分辨率（方便文档/聊天发送控制体积与视觉尺寸）
    case logical1x

    /// 设置页与导出面板短标签
    public var shortLabel: String {
        switch self {
        case .native: return "原图 Retina"
        case .logical1x: return "1× 逻辑"
        }
    }
}

/// 截图导出配置快照（自动钳制质量参数）
public struct ImageExportOptions: Equatable, Sendable {
    public var format: ImageExportFormat
    public var scale: ImageExportScale
    public var quality: Double

    public init(
        format: ImageExportFormat = .png,
        scale: ImageExportScale = .native,
        quality: Double = ImageExportPolicy.defaultQuality
    ) {
        self.format = format
        self.scale = scale
        self.quality = ImageExportPolicy.clampedQuality(quality)
    }
}

/// 经导出策略计算后的目标像素尺寸、缩放倍数与 DPI 元信息
public struct ResolvedImageExportSize: Equatable, Sendable {
    public let pixelWidth: Int
    public let pixelHeight: Int
    public let outputScale: CGFloat
    public let dpi: Double
    public let needsDownscale: Bool

    public init(
        pixelWidth: Int,
        pixelHeight: Int,
        outputScale: CGFloat,
        dpi: Double,
        needsDownscale: Bool
    ) {
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.outputScale = outputScale
        self.dpi = dpi
        self.needsDownscale = needsDownscale
    }
}

/// 图片导出策略与尺寸/质量纯算法
public enum ImageExportPolicy {
    /// 默认有损编码质量
    public static let defaultQuality: Double = 0.86
    /// 合法有损编码质量范围
    public static let qualityRange: ClosedRange<Double> = 0.50...1.00

    /// 将任意质量值安全钳制到 `0.50...1.00`（NaN / ±Inf 回落默认值）
    public static func clampedQuality(_ raw: Double) -> Double {
        guard raw.isFinite else { return defaultQuality }
        return min(qualityRange.upperBound, max(qualityRange.lowerBound, raw))
    }

    /// 根据源图像素尺寸、源缩放因子与目标导出模式计算输出分辨率与 DPI
    public static func resolvedOutput(
        pixelWidth: Int,
        pixelHeight: Int,
        sourceScale: CGFloat,
        mode: ImageExportScale
    ) -> ResolvedImageExportSize {
        let safeScale = max(1, sourceScale.isFinite ? sourceScale : 1)
        let safeW = max(1, pixelWidth)
        let safeH = max(1, pixelHeight)

        if mode == .logical1x && safeScale > 1.05 {
            let targetW = max(1, Int((CGFloat(safeW) / safeScale).rounded()))
            let targetH = max(1, Int((CGFloat(safeH) / safeScale).rounded()))
            return ResolvedImageExportSize(
                pixelWidth: targetW,
                pixelHeight: targetH,
                outputScale: 1.0,
                dpi: 72.0,
                needsDownscale: targetW < safeW || targetH < safeH
            )
        }

        return ResolvedImageExportSize(
            pixelWidth: safeW,
            pixelHeight: safeH,
            outputScale: safeScale,
            dpi: 72.0 * Double(safeScale),
            needsDownscale: false
        )
    }
}
