import AppKit
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

/// 导出协调器（docs/03 §4 Export 模块，v0.1 子集：复制 + 保存）
@MainActor
final class ExportCoordinator {
    /// 复制到剪贴板
    func copyToClipboard(
        _ image: CGImage,
        scale: CGFloat? = nil,
        exportScale: ImageExportScale = .native
    ) {
        ClipboardWriter.writeImage(image, scale: scale, exportScale: exportScale)
        CaptureSoundPlayer.play()
    }

    /// 原生保存面板（R4：⌘S = NSSavePanel）
    func savePanel(
        _ image: CGImage,
        scale: CGFloat? = nil,
        options: ImageExportOptions = ImageExportOptions(),
        onSaved: ((Bool) -> Void)? = nil
    ) {
        NSApp.activate(ignoringOtherApps: true)
        let panel = NSSavePanel()
        panel.allowedContentTypes = Self.orderedAllowedContentTypes(preferred: options.format)
        panel.allowsOtherFileTypes = false
        panel.nameFieldStringValue = defaultFileName(format: options.format)
        panel.message = "保存截图"
        panel.begin { [weak self] response in
            guard let self else {
                onSaved?(false)
                return
            }
            guard response == .OK, let url = panel.url else {
                Log.event(.export, "export.save.cancelled")
                self.releaseFocus()
                onSaved?(false)
                return
            }
            let resolvedFormat = ImageExportFormat.fromFileExtension(url.pathExtension) ?? options.format
            let finalOptions = ImageExportOptions(
                format: resolvedFormat,
                scale: options.scale,
                quality: options.quality
            )
            let ok = self.writeImage(image, to: url, scale: scale, options: finalOptions)
            if !ok {
                CaptureToast.show(message: "保存截图失败，请检查目标目录权限", status: .warn)
            }
            self.releaseFocus()
            onSaved?(ok)
        }
    }

    /// 快速保存：不弹面板，按设置的目录 + 文件名规则直接落盘（⌘⌥S / 托盘）
    /// 目录不存在时自动创建；失败弹警告 Toast 并记日志（绝不假提示成功）
    @discardableResult
    func quickSave(
        _ image: CGImage,
        settings: AppSettings,
        scale: CGFloat? = nil,
        sourceApp: String? = nil,
        onSaved: ((Bool) -> Void)? = nil
    ) -> Bool {
        let opts = settings.imageExportOptions
        let dir = URL(fileURLWithPath: (settings.saveDirectoryPath as NSString).expandingTildeInPath)
        let name: String
        switch settings.filenameStyle {
        case .timestamp:
            name = Self.timestampName()
        case .appAndTime:
            let rawApp = (sourceApp?.isEmpty == false ? sourceApp : nil)
                ?? NSWorkspace.shared.frontmostApplication?.localizedName
                ?? "Snapcut"
            name = "\(Self.sanitizedFilenameComponent(rawApp))_\(Self.timestampName())"
        case .askEveryTime:
            savePanel(image, scale: scale, options: opts, onSaved: onSaved)
            return false
        }
        let url = dir.appendingPathComponent("\(name).\(opts.format.fileExtension)")
        let ok = writeImage(image, to: url, scale: scale, options: opts)
        if ok {
            Log.event(.export, "export.quickSave", ["path": url.path])
        } else {
            CaptureToast.show(message: "快速保存失败，请检查保存目录权限", status: .warn)
        }
        onSaved?(ok)
        return ok
    }

    /// 统一导出写出：支持 1× 降采样、PNG/JPEG/HEIC 编码、有损质量、DPI 元信息，并在 JPEG 导出前自动铺纯白底防黑边
    @discardableResult
    func writeImage(
        _ image: CGImage,
        to url: URL,
        scale: CGFloat? = nil,
        options: ImageExportOptions
    ) -> Bool {
        let dir = url.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        } catch {
            Log.error(.export, "export.save.fail", ["err": error.localizedDescription])
            return false
        }

        let rawScale = max(1, scale ?? defaultRetinaScale())
        let prepared = ClipboardWriter.prepareImageForExport(image, sourceScale: rawScale, mode: options.scale)
        var outputImage = prepared.image
        if !options.format.supportsAlpha, Self.imageHasAlpha(outputImage) {
            outputImage = Self.flattenOnWhiteBackground(outputImage) ?? outputImage
        }

        let utType = Self.utType(for: options.format)
        guard let destination = CGImageDestinationCreateWithURL(
            url as CFURL,
            utType.identifier as CFString,
            1,
            nil
        ) else {
            Log.error(.export, "export.save.fail", ["err": "\(options.format.displayName) 目标创建失败"])
            return false
        }

        var properties: [CFString: Any] = [
            kCGImagePropertyDPIWidth: prepared.dpi,
            kCGImagePropertyDPIHeight: prepared.dpi,
        ]
        if options.format.supportsLossyQuality {
            properties[kCGImageDestinationLossyCompressionQuality] = ImageExportPolicy.clampedQuality(options.quality)
        }
        CGImageDestinationAddImage(destination, outputImage, properties as CFDictionary)
        guard CGImageDestinationFinalize(destination) else {
            Log.error(.export, "export.save.fail", ["err": "\(options.format.displayName) 写入失败"])
            return false
        }

        CaptureSoundPlayer.play()
        let bytes = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value ?? 0
        Log.event(.export, "export.save.ok", [
            "fmt": options.format.rawValue,
            "scaleMode": options.scale.rawValue,
            "bytes": "\(bytes)",
            "path": "<private>", // privacy: .private（docs/03 §7.2）
        ])
        return true
    }

    /// 文件名时间戳：yyyy-MM-dd_HH-mm-ss（与设置面板「时间戳」一致）
    static func timestampName() -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        return formatter.string(from: Date())
    }

    /// 准备录制输出路径（遵循设置的保存目录与命名风格；`askEveryTime` 先落临时目录，停止后再弹保存面板）
    func prepareRecordingOutputURL(format: RecordingFormat, settings: AppSettings) -> (url: URL, isTemporary: Bool) {
        let name: String
        switch settings.filenameStyle {
        case .timestamp:
            name = Self.timestampName()
        case .appAndTime:
            let app = NSWorkspace.shared.frontmostApplication?.localizedName ?? "Snapcut"
            name = "\(Self.sanitizedFilenameComponent(app))_\(Self.timestampName())"
        case .askEveryTime:
            let tempDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("SnapcutRecordings", isDirectory: true)
            try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
            let url = tempDir.appendingPathComponent("\(Self.timestampName()).\(format.fileExtension)")
            return (url, true)
        }

        let dir = URL(fileURLWithPath: (settings.saveDirectoryPath as NSString).expandingTildeInPath)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("\(name).\(format.fileExtension)")
        return (url, false)
    }

    /// 当命名风格为「每次询问」时，录制完成后弹出保存面板并将临时文件移动到目标路径
    func finalizeAskEveryTimeRecording(
        _ result: RecordingResult,
        completion: @escaping (RecordingResult?) -> Void
    ) {
        guard result.isTemporaryFile else {
            completion(result)
            return
        }
        NSApp.activate(ignoringOtherApps: true)
        let panel = NSSavePanel()
        panel.allowedContentTypes = result.format == .mp4 ? [.mpeg4Movie] : [.gif]
        panel.nameFieldStringValue = "Snapcut \(Self.timestampName()).\(result.format.fileExtension)"
        panel.message = result.format == .mp4 ? "保存屏幕录制" : "保存 GIF 录制"
        panel.begin { [weak self] response in
            guard response == .OK, let destURL = panel.url else {
                try? FileManager.default.removeItem(at: result.fileURL)
                Log.event(.recording, "recording.save.cancelled")
                self?.releaseFocus()
                completion(nil)
                return
            }
            do {
                if FileManager.default.fileExists(atPath: destURL.path) {
                    try FileManager.default.removeItem(at: destURL)
                }
                try FileManager.default.moveItem(at: result.fileURL, to: destURL)
                let moved = RecordingResult(
                    format: result.format,
                    fileURL: destURL,
                    pixelWidth: result.pixelWidth,
                    pixelHeight: result.pixelHeight,
                    duration: result.duration,
                    fileSizeBytes: result.fileSizeBytes,
                    frameCount: result.frameCount,
                    thumbnail: result.thumbnail,
                    isTemporaryFile: false,
                    isolatedMicAudioURL: result.isolatedMicAudioURL
                )
                Log.event(.recording, "recording.save.ok", ["format": result.format.rawValue])
                self?.releaseFocus()
                completion(moved)
            } catch {
                Log.error(.recording, "recording.save.moveFail", ["err": error.localizedDescription])
                CaptureToast.show(message: "保存录制文件失败：\(error.localizedDescription)", status: .warn)
                self?.releaseFocus()
                completion(result)
            }
        }
    }

    // MARK: - 私有

    /// 保存面板关闭后把激活权还给原 App（同 overlay.end 的焦点归还逻辑）
    private func releaseFocus() {
        guard NSApp.isActive else { return }
        NSApp.deactivate()
        Log.event(.app, "focus.deactivated")
    }

    private func defaultFileName(format: ImageExportFormat = .png) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH.mm.ss"
        return "Snapcut \(formatter.string(from: Date())).\(format.fileExtension)"
    }

    private static func orderedAllowedContentTypes(preferred: ImageExportFormat) -> [UTType] {
        let all: [ImageExportFormat] = [.png, .jpeg, .heic]
        let ordered = [preferred] + all.filter { $0 != preferred }
        return ordered.map { utType(for: $0) }
    }

    private static func utType(for format: ImageExportFormat) -> UTType {
        switch format {
        case .png: return .png
        case .jpeg: return .jpeg
        case .heic: return .heic
        }
    }

    private static func imageHasAlpha(_ image: CGImage) -> Bool {
        switch image.alphaInfo {
        case .none, .noneSkipFirst, .noneSkipLast:
            return false
        default:
            return true
        }
    }

    /// 将含透明通道的图像绘制到不透明纯白底色上（防止 Smart Backdrop 圆角阴影或贴图转 JPEG 变黑）
    private static func flattenOnWhiteBackground(_ image: CGImage) -> CGImage? {
        let width = image.width
        let height = image.height
        guard width > 0, height > 0 else { return nil }
        let srgb = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let preferredSpace = (image.colorSpace?.model == .rgb ? image.colorSpace : nil) ?? srgb
        let bitmapInfo = CGImageAlphaInfo.noneSkipLast.rawValue

        let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: preferredSpace,
            bitmapInfo: bitmapInfo
        ) ?? CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: srgb,
            bitmapInfo: bitmapInfo
        )
        guard let context else { return nil }
        let rect = CGRect(x: 0, y: 0, width: width, height: height)
        context.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
        context.fill(rect)
        context.draw(image, in: rect)
        return context.makeImage()
    }

    private static func sanitizedFilenameComponent(_ raw: String) -> String {
        let cleaned = raw
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? "Snapcut" : cleaned
    }

    private func defaultRetinaScale() -> CGFloat {
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) }
            ?? NSScreen.main
            ?? NSScreen.screens.first
        return max(1, screen?.backingScaleFactor ?? 2)
    }
}
