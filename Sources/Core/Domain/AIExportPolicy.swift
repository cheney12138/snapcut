import CoreGraphics
import Foundation

/// AI 图像导出压缩档位（纯领域模型，控制长边、总像素上限与 JPEG 编码质量）
public enum AIImageQualityTier: String, Codable, Sendable, CaseIterable {
    case standard
    case compact

    /// 设置页与菜单展示名称
    public var displayName: String {
        switch self {
        case .standard: return "标准 1568px"
        case .compact: return "极省 1024px"
        }
    }

    /// 输出图像最长边像素上限
    public var maxLongEdge: Int {
        switch self {
        case .standard: return 1568
        case .compact: return 1024
        }
    }

    /// 输出图像总像素上限（长边未超但超大正方形仍受此约束）
    public var maxTotalPixels: Int {
        switch self {
        case .standard: return 1_150_000
        case .compact: return 550_000
        }
    }

    /// JPEG 有损压缩质量
    public var jpegQuality: Double {
        switch self {
        case .standard: return 0.82
        case .compact: return 0.74
        }
    }
}

/// TUI 终端粘贴路径格式模板
public enum TUIPathTemplate: String, Codable, Sendable, CaseIterable {
    case barePath
    case atReference

    /// 设置页展示名称
    public var displayName: String {
        switch self {
        case .barePath: return "纯路径 {path}"
        case .atReference: return "@引用 @{path}"
        }
    }

    /// 格式化单条路径并在末尾保留 1 个空格，方便用户在终端继续输入指令
    public func format(path: String) -> String {
        "\(token(for: path)) "
    }

    /// 过滤空串后，每条按模板格式化并用单空格拼接且末尾保 1 个空格；全空返回 ""
    public func format(paths: [String]) -> String {
        let valid = paths.filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        guard !valid.isEmpty else { return "" }
        return valid.map { token(for: $0) }.joined(separator: " ") + " "
    }

    private func token(for path: String) -> String {
        switch self {
        case .barePath: return path
        case .atReference: return "@\(path)"
        }
    }
}

/// 经 AI 导出策略解析后的目标图像规格与编码偏好
public struct ResolvedAIImageSpec: Equatable, Sendable {
    public let targetWidth: Int
    public let targetHeight: Int
    public let needsDownscale: Bool
    /// 极窄细条文字图（targetWidth < 400 || targetHeight < 160）保留无损 PNG 防 JPEG 振铃；其余采用 JPEG（铺白底）
    public let preferPNG: Bool
    public let jpegQuality: Double
    /// 估算视觉 Token（ceil(Double(w * h) / 750.0)，至少 1）
    public let estimatedTokens: Int

    public init(
        targetWidth: Int,
        targetHeight: Int,
        needsDownscale: Bool,
        preferPNG: Bool,
        jpegQuality: Double,
        estimatedTokens: Int
    ) {
        self.targetWidth = targetWidth
        self.targetHeight = targetHeight
        self.needsDownscale = needsDownscale
        self.preferPNG = preferPNG
        self.jpegQuality = jpegQuality
        self.estimatedTokens = estimatedTokens
    }
}

/// 超长竖图 AI 分段切片规划（像素坐标，origin.y = 0 为顶部，供 CGImage.cropping 使用）
public struct AITallImageSlicePlan: Equatable, Sendable {
    /// 像素裁切框列表（长度 == 1 表示无需切片，直接整图走普通 resolve）
    public let cropRects: [CGRect]
    /// 是否触发了超长竖图自动分段切片
    public var isSliced: Bool { cropRects.count > 1 }
    /// 预计输出总视觉 Token（按每片经 `AIExportPolicy.resolve` 后的估算累加）
    public let totalEstimatedTokens: Int

    public init(cropRects: [CGRect], totalEstimatedTokens: Int) {
        self.cropRects = cropRects
        self.totalEstimatedTokens = totalEstimatedTokens
    }
}

/// AI 图像导出分辨率、格式决策、裁切框与短文件名纯算法
public enum AIExportPolicy {
    /// 估算视觉 Token（`ceil(Double(w * h) / 750.0)`，非法尺寸安全钳制后至少返回 1）
    public static func estimateTokens(width: Int, height: Int) -> Int {
        let safeW = max(1, width)
        let safeH = max(1, height)
        let pixels = Double(safeW) * Double(safeH)
        return max(1, Int(ceil(pixels / 750.0)))
    }

    /// 根据原始像素尺寸与质量档位解析目标导出规格（绝不放大，且严格不超长边与总像素上限）
    public static func resolve(pixelWidth: Int, pixelHeight: Int, tier: AIImageQualityTier) -> ResolvedAIImageSpec {
        let safeW = max(1, pixelWidth)
        let safeH = max(1, pixelHeight)

        let longEdge = max(safeW, safeH)
        let edgeScale = Double(tier.maxLongEdge) / Double(longEdge)
        let totalPixels = Double(safeW) * Double(safeH)
        let areaScale = sqrt(Double(tier.maxTotalPixels) / totalPixels)
        let scale = min(1.0, edgeScale, areaScale)

        var targetW: Int
        var targetH: Int

        if scale >= 1.0 {
            targetW = safeW
            targetH = safeH
        } else {
            let rawW = Double(safeW) * scale
            let rawH = Double(safeH) * scale
            targetW = max(1, Int(rawW.rounded()))
            targetH = max(1, Int(rawH.rounded()))

            // 四舍五入若导致长边或总像素超出上限，回退到向下取整确保严格不超标
            if max(targetW, targetH) > tier.maxLongEdge || targetW * targetH > tier.maxTotalPixels {
                targetW = max(1, Int(floor(rawW)))
                targetH = max(1, Int(floor(rawH)))
            }

            // 极端浮点误差兜底：若仍超出总像素上限，微调较长边
            while (max(targetW, targetH) > tier.maxLongEdge || targetW * targetH > tier.maxTotalPixels) && max(targetW, targetH) > 1 {
                if targetW >= targetH && targetW > 1 {
                    targetW -= 1
                } else if targetH > 1 {
                    targetH -= 1
                } else {
                    break
                }
            }
        }

        let needsDownscale = targetW < safeW || targetH < safeH
        let preferPNG = targetW < 400 || targetH < 160
        return ResolvedAIImageSpec(
            targetWidth: targetW,
            targetHeight: targetH,
            needsDownscale: needsDownscale,
            preferPNG: preferPNG,
            jpegQuality: tier.jpegQuality,
            estimatedTokens: estimateTokens(width: targetW, height: targetH)
        )
    }

    /// 常规单图复制 / 拖拽的 AI 瘦身规格：
    /// - 普通截图直接走 `resolve`（长边 <= 1568/1024px，省 ~79% Token）；
    /// - 超长竖图（触发 `planTallImageSlices`）避免整图按长边压扁成细面条，改按宽度上限 `tier.maxLongEdge` 缩放保真清晰度。
    public static func resolveForSingleImageDelivery(
        pixelWidth: Int,
        pixelHeight: Int,
        tier: AIImageQualityTier
    ) -> ResolvedAIImageSpec {
        let safeW = max(1, pixelWidth)
        let safeH = max(1, pixelHeight)
        let plan = planTallImageSlices(pixelWidth: safeW, pixelHeight: safeH, tier: tier)
        guard plan.isSliced else {
            return resolve(pixelWidth: safeW, pixelHeight: safeH, tier: tier)
        }

        let scale = min(1.0, Double(tier.maxLongEdge) / Double(safeW))
        let rawW = Double(safeW) * scale
        let rawH = Double(safeH) * scale
        var targetW = max(1, Int(rawW.rounded()))
        var targetH = max(1, Int(rawH.rounded()))
        if targetW > tier.maxLongEdge {
            targetW = max(1, Int(floor(rawW)))
            targetH = max(1, Int(floor(rawH)))
        }
        let needsDownscale = targetW < safeW || targetH < safeH
        let preferPNG = targetW < 400
        return ResolvedAIImageSpec(
            targetWidth: targetW,
            targetHeight: targetH,
            needsDownscale: needsDownscale,
            preferPNG: preferPNG,
            jpegQuality: tier.jpegQuality,
            estimatedTokens: estimateTokens(width: targetW, height: targetH)
        )
    }

    /// 归一化矩形 [0...1] 转原始像素裁切框（钳制在图像边界内，并保证至少 min(16, safeW) × min(16, safeH)）
    public static func resolveCropRect(normalized: CGRect, pixelWidth: Int, pixelHeight: Int) -> CGRect {
        let safeW = max(1, pixelWidth)
        let safeH = max(1, pixelHeight)

        let rawX = normalized.origin.x.isFinite ? normalized.origin.x : 0
        let rawY = normalized.origin.y.isFinite ? normalized.origin.y : 0
        let rawW = normalized.size.width.isFinite ? normalized.size.width : 0
        let rawH = normalized.size.height.isFinite ? normalized.size.height : 0
        let standardized = CGRect(x: rawX, y: rawY, width: rawW, height: rawH).standardized

        let normMinX = min(max(0.0, standardized.minX), 1.0)
        let normMaxX = min(max(0.0, standardized.maxX), 1.0)
        let normMinY = min(max(0.0, standardized.minY), 1.0)
        let normMaxY = min(max(0.0, standardized.maxY), 1.0)

        let imgW = CGFloat(safeW)
        let imgH = CGFloat(safeH)
        let minBoxW = CGFloat(min(16, safeW))
        let minBoxH = CGFloat(min(16, safeH))

        var x = (normMinX * imgW).rounded()
        var y = (normMinY * imgH).rounded()
        let maxX = (normMaxX * imgW).rounded()
        let maxY = (normMaxY * imgH).rounded()

        let w = min(imgW, max(minBoxW, maxX - x))
        let h = min(imgH, max(minBoxH, maxY - y))

        x = min(max(0, x), imgW - w)
        y = min(max(0, y), imgH - h)
        return CGRect(x: x, y: y, width: w, height: h)
    }

    /// 生成极短易读缓存文件名（如 "s042.jpg" / "sb012.jpg" / "c003.png"），前缀保留 ASCII 字母数字最多 2 字符（空回落 "s"），序号 1...999 三位补零
    public static func shortFilename(prefix: String, sequence: Int, isPNG: Bool) -> String {
        let filtered = String(prefix.filter { $0.isASCII && ($0.isLetter || $0.isNumber) }.prefix(2))
        let safePrefix = filtered.isEmpty ? "s" : filtered

        let normalizedSeq = ((max(1, sequence) - 1) % 999) + 1
        let seqString: String
        if normalizedSeq < 10 {
            seqString = "00\(normalizedSeq)"
        } else if normalizedSeq < 100 {
            seqString = "0\(normalizedSeq)"
        } else {
            seqString = "\(normalizedSeq)"
        }

        let ext = isPNG ? "png" : "jpg"
        return "\(safePrefix)\(seqString).\(ext)"
    }

    /// 规划超长竖图分段切片（像素坐标，origin.y = 0 为顶部）；未触发切片时返回单整图框
    public static func planTallImageSlices(
        pixelWidth: Int,
        pixelHeight: Int,
        tier: AIImageQualityTier,
        maxSlices: Int = 8
    ) -> AITallImageSlicePlan {
        let safeW = max(1, pixelWidth)
        let safeH = max(1, pixelHeight)
        let single = resolve(pixelWidth: safeW, pixelHeight: safeH, tier: tier)
        let fullRect = CGRect(x: 0, y: 0, width: safeW, height: safeH)

        let minReadableWidth = (tier == .standard) ? 720 : 540
        let minTargetWidth = max(1, min(minReadableWidth, Int((Double(safeW) * 0.72).rounded())))

        guard maxSlices >= 2,
              safeH > safeW,
              Double(safeH) / Double(safeW) >= 2.0,
              single.needsDownscale,
              single.targetWidth < minTargetWidth else {
            return AITallImageSlicePlan(
                cropRects: [fullRect],
                totalEstimatedTokens: single.estimatedTokens
            )
        }

        let idealSliceHeight = max(1, Int((Double(safeW) * 1.45).rounded()))
        let rawOverlap = max(24, min(120, Int((Double(idealSliceHeight) * 0.06).rounded())))
        let strideEst = max(1, idealSliceHeight - rawOverlap)
        let rawCount = Int(ceil(Double(max(1, safeH - rawOverlap)) / Double(strideEst)))
        let sliceCount = min(maxSlices, max(2, rawCount))
        let effectiveOverlap = min(rawOverlap, max(0, safeH / max(2, sliceCount * 3)))
        let sliceHeight = max(
            1,
            min(
                safeH,
                Int(ceil(Double(safeH + (sliceCount - 1) * effectiveOverlap) / Double(sliceCount)))
            )
        )
        let step = max(1, sliceHeight - effectiveOverlap)

        var cropRects: [CGRect] = []
        cropRects.reserveCapacity(sliceCount)
        var totalEstimatedTokens = 0

        for i in 0..<sliceCount {
            let y0 = (i == sliceCount - 1)
                ? max(0, safeH - sliceHeight)
                : min(max(0, safeH - 1), i * step)
            let h = (i == sliceCount - 1)
                ? max(1, safeH - y0)
                : max(1, min(sliceHeight, safeH - y0))
            let rect = CGRect(x: 0, y: y0, width: safeW, height: h)
            cropRects.append(rect)
            totalEstimatedTokens += resolve(
                pixelWidth: Int(rect.width),
                pixelHeight: Int(rect.height),
                tier: tier
            ).estimatedTokens
        }

        return AITallImageSlicePlan(
            cropRects: cropRects,
            totalEstimatedTokens: totalEstimatedTokens
        )
    }
}
