import AppKit
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

/// 导出协调器（docs/03 §4 Export 模块，v0.1 子集：复制 + 保存）
@MainActor
final class ExportCoordinator {
    /// 复制到剪贴板
    func copyToClipboard(_ image: CGImage) {
        ClipboardWriter.writeImage(image)
        CaptureSoundPlayer.play()
    }

    /// 原生保存面板（R4：⌘S = NSSavePanel）
    func savePanel(_ image: CGImage, onSaved: ((Bool) -> Void)? = nil) {
        NSApp.activate(ignoringOtherApps: true)
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.png]
        panel.nameFieldStringValue = defaultFileName()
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
            let ok = self.writePNG(image, to: url)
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
        sourceApp: String? = nil,
        onSaved: ((Bool) -> Void)? = nil
    ) -> Bool {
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
            savePanel(image, onSaved: onSaved)
            return false
        }
        let url = dir.appendingPathComponent("\(name).png")
        let ok = writePNG(image, to: url)
        if ok {
            Log.event(.export, "export.quickSave", ["path": url.path])
        } else {
            CaptureToast.show(message: "快速保存失败，请检查保存目录权限", status: .warn)
        }
        onSaved?(ok)
        return ok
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
                    isTemporaryFile: false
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

    private func defaultFileName() -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH.mm.ss"
        return "Snapcut \(formatter.string(from: Date())).png"
    }

    private static func sanitizedFilenameComponent(_ raw: String) -> String {
        let cleaned = raw
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? "Snapcut" : cleaned
    }

    @discardableResult
    private func writePNG(_ image: CGImage, to url: URL, scale: CGFloat? = nil) -> Bool {
        let dir = url.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        } catch {
            Log.error(.export, "export.save.fail", ["err": error.localizedDescription])
            return false
        }
        guard let destination = CGImageDestinationCreateWithURL(
            url as CFURL,
            UTType.png.identifier as CFString,
            1,
            nil
        ) else {
            Log.error(.export, "export.save.fail", ["err": "PNG 目标创建失败"])
            return false
        }
        let safeScale = max(1, scale ?? defaultRetinaScale())
        let dpi = 72.0 * Double(safeScale)
        let properties: [CFString: Any] = [
            kCGImagePropertyDPIWidth: dpi,
            kCGImagePropertyDPIHeight: dpi,
        ]
        CGImageDestinationAddImage(destination, image, properties as CFDictionary)
        guard CGImageDestinationFinalize(destination) else {
            Log.error(.export, "export.save.fail", ["err": "PNG 写入失败"])
            return false
        }
        CaptureSoundPlayer.play()
        let bytes = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value ?? 0
        Log.event(.export, "export.save.ok", [
            "bytes": "\(bytes)",
            "path": "<private>", // privacy: .private（docs/03 §7.2）
        ])
        return true
    }

    private func defaultRetinaScale() -> CGFloat {
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) }
            ?? NSScreen.main
            ?? NSScreen.screens.first
        return max(1, screen?.backingScaleFactor ?? 2)
    }
}
