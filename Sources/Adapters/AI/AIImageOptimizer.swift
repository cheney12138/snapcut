import CoreGraphics
import Foundation
import ImageIO
import os
import UniformTypeIdentifiers

/// AI 图像瘦身与局部裁切错误
enum AIImageOptimizerError: Error, LocalizedError, Sendable {
    case cropFailed
    case renderFailed
    case encodeFailed

    var errorDescription: String? {
        switch self {
        case .cropFailed: return "无法按指定选区裁切图像"
        case .renderFailed: return "AI 图像重采样渲染失败"
        case .encodeFailed: return "AI 图像编码失败"
        }
    }
}

/// AI 图片瘦身与 `/tmp/snapcut` 短路径缓存适配器
final class AIImageOptimizer: AIImageOptimizing, Sendable {
    static let cacheDirectoryURL = URL(fileURLWithPath: "/tmp/snapcut", isDirectory: true)
    static let defaultMaxCachedFiles = 60

    private let sequenceLock: OSAllocatedUnfairLock<Int>

    init() {
        let maxExisting = Self.discoverMaxSequence(in: Self.cacheDirectoryURL)
        self.sequenceLock = OSAllocatedUnfairLock(initialState: maxExisting)
    }

    func optimize(
        _ image: CGImage,
        tier: AIImageQualityTier,
        prefix: String = "s"
    ) throws -> AIOptimizedImageArtifact {
        let spec = AIExportPolicy.resolve(
            pixelWidth: image.width,
            pixelHeight: image.height,
            tier: tier
        )

        let outputImage: CGImage
        if spec.needsDownscale || !spec.preferPNG {
            outputImage = try Self.renderImage(
                image,
                targetWidth: spec.targetWidth,
                targetHeight: spec.targetHeight,
                preserveAlpha: spec.preferPNG
            )
        } else {
            outputImage = image
        }

        let encodedData = try Self.encodeImage(
            outputImage,
            preferPNG: spec.preferPNG,
            jpegQuality: spec.jpegQuality
        )

        try Self.ensureCacheDirectory()

        let sequence = sequenceLock.withLock { current in
            current += 1
            return current
        }
        let filename = AIExportPolicy.shortFilename(
            prefix: prefix,
            sequence: sequence,
            isPNG: spec.preferPNG
        )
        let fileURL = Self.cacheDirectoryURL.appendingPathComponent(filename, isDirectory: false)
        try encodedData.write(to: fileURL, options: .atomic)

        Self.pruneCacheIfNeeded(maxFiles: Self.defaultMaxCachedFiles)

        let artifact = AIOptimizedImageArtifact(
            image: outputImage,
            encodedData: encodedData,
            fileURL: fileURL,
            pixelWidth: outputImage.width,
            pixelHeight: outputImage.height,
            byteCount: encodedData.count,
            estimatedTokens: spec.estimatedTokens,
            isPNG: spec.preferPNG
        )

        Log.event(.export, "ai.optimize.done", [
            "tier": tier.rawValue,
            "fmt": spec.preferPNG ? "png" : "jpg",
            "pxW": "\(outputImage.width)",
            "pxH": "\(outputImage.height)",
            "bytes": "\(encodedData.count)",
            "tokens": "\(spec.estimatedTokens)",
            "file": filename,
        ])
        return artifact
    }

    func cropAndOptimize(
        _ image: CGImage,
        normalizedRect: CGRect,
        tier: AIImageQualityTier,
        prefix: String = "s"
    ) throws -> AIOptimizedImageArtifact {
        let cropRect = AIExportPolicy.resolveCropRect(
            normalized: normalizedRect,
            pixelWidth: image.width,
            pixelHeight: image.height
        )
        guard let cropped = image.cropping(to: cropRect) else {
            throw AIImageOptimizerError.cropFailed
        }
        return try optimize(cropped, tier: tier, prefix: prefix)
    }

    func optimizeForDelivery(
        _ image: CGImage,
        tier: AIImageQualityTier,
        prefix: String,
        allowTallSlicing: Bool
    ) throws -> [AIOptimizedImageArtifact] {
        guard allowTallSlicing else {
            return [try optimize(image, tier: tier, prefix: prefix)]
        }

        let plan = AIExportPolicy.planTallImageSlices(
            pixelWidth: image.width,
            pixelHeight: image.height,
            tier: tier
        )
        guard plan.isSliced else {
            return [try optimize(image, tier: tier, prefix: prefix)]
        }

        var artifacts: [AIOptimizedImageArtifact] = []
        artifacts.reserveCapacity(plan.cropRects.count)
        for rect in plan.cropRects {
            guard let cropped = image.cropping(to: rect) else {
                throw AIImageOptimizerError.cropFailed
            }
            artifacts.append(try optimize(cropped, tier: tier, prefix: prefix))
        }

        Log.event(.export, "ai.optimize.tallSlice", [
            "pxW": "\(image.width)",
            "pxH": "\(image.height)",
            "slices": "\(artifacts.count)",
            "tier": tier.rawValue,
            "tokens": "\(artifacts.reduce(0) { $0 + $1.estimatedTokens })",
        ])
        return artifacts
    }

    /// 清理 `/tmp/snapcut` 下超出上限的最旧常规文件（按修改时间升序删除，静默忽略错误）
    static func pruneCacheIfNeeded(maxFiles: Int = 60) {
        let limit = max(0, maxFiles)
        let fm = FileManager.default
        guard let urls = try? fm.contentsOfDirectory(
            at: cacheDirectoryURL,
            includingPropertiesForKeys: [.isRegularFileKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else {
            return
        }

        var entries: [(url: URL, modifiedAt: Date)] = []
        entries.reserveCapacity(urls.count)
        for url in urls {
            guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .contentModificationDateKey]),
                  values.isRegularFile == true else {
                continue
            }
            entries.append((url: url, modifiedAt: values.contentModificationDate ?? .distantPast))
        }

        let excessCount = entries.count - limit
        guard excessCount > 0 else { return }

        entries.sort { lhs, rhs in
            if lhs.modifiedAt != rhs.modifiedAt {
                return lhs.modifiedAt < rhs.modifiedAt
            }
            return lhs.url.lastPathComponent < rhs.url.lastPathComponent
        }

        for entry in entries.prefix(excessCount) {
            try? fm.removeItem(at: entry.url)
        }
    }

    // MARK: - 内部渲染与编码

    private static func renderImage(
        _ image: CGImage,
        targetWidth: Int,
        targetHeight: Int,
        preserveAlpha: Bool
    ) throws -> CGImage {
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
            throw AIImageOptimizerError.renderFailed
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

        guard let rendered = context.makeImage() else {
            throw AIImageOptimizerError.renderFailed
        }
        return rendered
    }

    private static func encodeImage(
        _ image: CGImage,
        preferPNG: Bool,
        jpegQuality: Double
    ) throws -> Data {
        let utType = preferPNG ? UTType.png : UTType.jpeg
        guard let mutableData = CFDataCreateMutable(kCFAllocatorDefault, 0),
              let destination = CGImageDestinationCreateWithData(
                  mutableData,
                  utType.identifier as CFString,
                  1,
                  nil
              ) else {
            throw AIImageOptimizerError.encodeFailed
        }

        let properties: CFDictionary? = preferPNG
            ? nil
            : ([kCGImageDestinationLossyCompressionQuality: jpegQuality] as CFDictionary)
        CGImageDestinationAddImage(destination, image, properties)

        guard CGImageDestinationFinalize(destination) else {
            throw AIImageOptimizerError.encodeFailed
        }
        return mutableData as Data
    }

    private static func ensureCacheDirectory() throws {
        let fm = FileManager.default
        if !fm.fileExists(atPath: cacheDirectoryURL.path) {
            try fm.createDirectory(
                at: cacheDirectoryURL,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
        }
    }

    private static func discoverMaxSequence(in directoryURL: URL) -> Int {
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: directoryURL,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else {
            return 0
        }

        var maxSeq = 0
        for url in urls {
            let stem = url.deletingPathExtension().lastPathComponent
            guard stem.hasPrefix("s"), stem.count > 1 else { continue }
            let digits = stem.dropFirst()
            guard digits.allSatisfy({ $0.isASCII && $0.isNumber }),
                  let seq = Int(digits),
                  seq > 0 else {
                continue
            }
            if seq > maxSeq {
                maxSeq = seq
            }
        }
        return maxSeq
    }
}
