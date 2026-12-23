import AppKit

/// 托盘菜单的 NSMenu 版本（坑 29 后职责收窄）：
/// - 菜单栏图标已切 SwiftUI MenuBarExtra（Tahoe CC 会藏手写 NSStatusItem）
/// - 本类只保留 NSMenu 构建，服务 ⌥⌘H「光标处弹菜单」兜底 + selftest 钩子
@MainActor
final class StatusItemController: NSObject {
    
    private weak var coordinator: AppCoordinator?
    private var rootMenu: NSMenu?
    private var stopRecordingItem: NSMenuItem?
    private var cancelRecordingItem: NSMenuItem?
    private var recordingSepItem: NSMenuItem?
    private var clipboardPinItem: NSMenuItem?
    private var clipboardOCRItem: NSMenuItem?
    private var clipboardSepItem: NSMenuItem?
    private var captureItem: NSMenuItem?
    private var fullScreenItem: NSMenuItem?
    private var recordGIFItem: NSMenuItem?
    private var recordVideoItem: NSMenuItem?
    private var historySpotlightItem: NSMenuItem?
    private var textClipboardItem: NSMenuItem?

    override init() {
        super.init()
    }

    func setup(coordinator: AppCoordinator) {
        self.coordinator = coordinator
        _ = buildMenu()
        TrayPopoverController.shared.scheduleStartupStatusBarHook()
        Log.event(.tray, "tray.setup.menuOnly", [:])
    }

    private func buildMenu() -> NSMenu {
        let menu = NSMenu()

        let version = (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? "?"
        let versionItem = NSMenuItem(
            title: "Snapcut \(version)",
            action: nil,
            keyEquivalent: ""
        )
        versionItem.isEnabled = false
        menu.addItem(versionItem)
        menu.addItem(.separator())

        // 快捷键显示跟随实际设置（Carbon 注册的真值；菜单里只是展示）
        let settings = coordinator?.settings ?? AppSettings.defaultSettings

        let stopRecItem = NSMenuItem(
            title: "停止录制",
            action: #selector(stopRecording(_:)),
            keyEquivalent: ""
        )
        stopRecItem.image = Self.symbolIcon("stop.fill", accessibilityDescription: "停止录制")
        stopRecItem.target = self
        stopRecItem.isHidden = true
        self.stopRecordingItem = stopRecItem
        menu.addItem(stopRecItem)

        let cancelRecItem = NSMenuItem(
            title: "放弃录制",
            action: #selector(cancelRecording(_:)),
            keyEquivalent: ""
        )
        cancelRecItem.image = Self.symbolIcon("xmark.circle", accessibilityDescription: "放弃录制")
        cancelRecItem.target = self
        cancelRecItem.isHidden = true
        self.cancelRecordingItem = cancelRecItem
        menu.addItem(cancelRecItem)

        let recSep = NSMenuItem.separator()
        recSep.isHidden = true
        self.recordingSepItem = recSep
        menu.addItem(recSep)

        // 剪贴板里有图片时才显示（打开菜单前根据 ClipboardImageReader 实时置 isHidden）
        let clipPinItem = NSMenuItem(
            title: "贴图剪贴板图片（实况划词）",
            action: #selector(pinClipboardImage(_:)),
            keyEquivalent: ""
        )
        clipPinItem.image = Self.symbolIcon("doc.on.clipboard", accessibilityDescription: "贴图剪贴板图片")
        clipPinItem.target = self
        clipPinItem.isHidden = true
        self.clipboardPinItem = clipPinItem
        menu.addItem(clipPinItem)

        let clipOCRItem = NSMenuItem(
            title: "识别剪贴板图片文字…",
            action: #selector(ocrClipboardImage(_:)),
            keyEquivalent: ""
        )
        clipOCRItem.image = Self.symbolIcon("text.viewfinder", accessibilityDescription: "识别剪贴板图片文字")
        clipOCRItem.target = self
        clipOCRItem.isHidden = true
        self.clipboardOCRItem = clipOCRItem
        menu.addItem(clipOCRItem)

        let clipSep = NSMenuItem.separator()
        clipSep.isHidden = true
        self.clipboardSepItem = clipSep
        menu.addItem(clipSep)

        let captureItem = NSMenuItem(
            title: "截取区域  \(HotkeySpec.display(settings.hotkeyRegion))",
            action: #selector(captureRegion(_:)),
            keyEquivalent: ""
        )
        captureItem.image = Self.symbolIcon("viewfinder", accessibilityDescription: "截取区域")
        captureItem.target = self
        self.captureItem = captureItem
        menu.addItem(captureItem)

        let fullScreenItem = NSMenuItem(
            title: "截取全屏  \(HotkeySpec.display(settings.hotkeyFullScreen))",
            action: #selector(captureFullScreen(_:)),
            keyEquivalent: ""
        )
        fullScreenItem.image = Self.symbolIcon("rectangle.inset.filled", accessibilityDescription: "截取全屏")
        fullScreenItem.target = self
        self.fullScreenItem = fullScreenItem
        menu.addItem(fullScreenItem)

        let recordVideoItem = NSMenuItem(
            title: "录制视频  \(HotkeySpec.display(settings.hotkeyRecordVideo))",
            action: #selector(recordVideo(_:)),
            keyEquivalent: ""
        )
        recordVideoItem.image = Self.symbolIcon("video", accessibilityDescription: "录制视频")
        recordVideoItem.target = self
        self.recordVideoItem = recordVideoItem
        menu.addItem(recordVideoItem)

        let recordGIFItem = NSMenuItem(
            title: "录制 GIF  \(HotkeySpec.display(settings.hotkeyRecordGIF))",
            action: #selector(recordGIF(_:)),
            keyEquivalent: ""
        )
        recordGIFItem.image = Self.symbolIcon("play.square.stack", accessibilityDescription: "录制 GIF")
        recordGIFItem.target = self
        self.recordGIFItem = recordGIFItem
        menu.addItem(recordGIFItem)

        menu.addItem(.separator())

        let delayItem = NSMenuItem(
            title: "延时 3 秒截图",
            action: #selector(captureDelayed(_:)),
            keyEquivalent: ""
        )
        delayItem.image = Self.symbolIcon("timer", accessibilityDescription: "延时 3 秒截图")
        delayItem.target = self
        menu.addItem(delayItem)

        let historySpotlightItem = NSMenuItem(
            title: "搜索视觉记忆  \(HotkeySpec.display(settings.hotkeyHistorySpotlight))",
            action: #selector(openHistorySpotlight(_:)),
            keyEquivalent: ""
        )
        historySpotlightItem.image = Self.symbolIcon("clock.arrow.circlepath", accessibilityDescription: "搜索视觉记忆")
        historySpotlightItem.target = self
        self.historySpotlightItem = historySpotlightItem
        menu.addItem(historySpotlightItem)

        let textClipboardItem = NSMenuItem(
            title: Self.textClipboardMenuTitle(hotkey: settings.hotkeyTextClipboard),
            action: #selector(openTextClipboard(_:)),
            keyEquivalent: ""
        )
        textClipboardItem.image = Self.symbolIcon("doc.on.clipboard", accessibilityDescription: "文本历史")
        textClipboardItem.target = self
        textClipboardItem.isHidden = !settings.textClipboardEnabled
        self.textClipboardItem = textClipboardItem
        menu.addItem(textClipboardItem)

        let recordingsHistoryItem = NSMenuItem(
            title: "录屏 / GIF 历史",
            action: #selector(openRecordingsHistory(_:)),
            keyEquivalent: ""
        )
        recordingsHistoryItem.image = Self.symbolIcon("play.rectangle.on.rectangle", accessibilityDescription: "录屏 / GIF 历史")
        recordingsHistoryItem.target = self
        menu.addItem(recordingsHistoryItem)

        let openExternalVideoItem = NSMenuItem(
            title: "打开视频裁剪 / 转 GIF…",
            action: #selector(openExternalVideo(_:)),
            keyEquivalent: ""
        )
        openExternalVideoItem.image = Self.symbolIcon("film.stack", accessibilityDescription: "打开视频裁剪或转 GIF")
        openExternalVideoItem.target = self
        menu.addItem(openExternalVideoItem)

        menu.addItem(.separator())

        let settingsItem = NSMenuItem(
            title: "设置…",
            action: #selector(openSettings(_:)),
            keyEquivalent: ","
        )
        settingsItem.image = Self.symbolIcon("gearshape", accessibilityDescription: "设置")
        settingsItem.keyEquivalentModifierMask = [.command]
        settingsItem.target = self
        menu.addItem(settingsItem)

        // 与 SwiftUI 菜单栏版本保持同一语义（两处动作必须一致，否则 ⌥⌘H 兜底菜单
        // 会少一项功能）
        let updateItem = NSMenuItem(
            title: "检查更新…",
            action: #selector(checkForUpdates(_:)),
            keyEquivalent: ""
        )
        updateItem.image = Self.symbolIcon("arrow.triangle.2.circlepath", accessibilityDescription: "检查更新")
        updateItem.target = self
        menu.addItem(updateItem)

        menu.addItem(.separator())
        let quitItem = NSMenuItem(
            title: "退出 Snapcut",
            action: #selector(quit(_:)),
            keyEquivalent: "q"
        )
        quitItem.image = Self.symbolIcon("power", accessibilityDescription: "退出 Snapcut")
        quitItem.target = self
        menu.addItem(quitItem)
        self.rootMenu = menu
        return menu
    }

    private static func symbolIcon(_ name: String, accessibilityDescription: String?) -> NSImage? {
        let image = NSImage(systemSymbolName: name, accessibilityDescription: accessibilityDescription)
        image?.isTemplate = true
        return image
    }

    private static func textClipboardMenuTitle(hotkey: String) -> String {
        let trimmed = hotkey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "文本历史" }
        return "文本历史  \(HotkeySpec.display(trimmed))"
    }

    /// 图标被系统隐藏时的替代入口：在光标处弹出同一个菜单（⌥⌘H 触发）
    func showMenuAtCursor() {
        let recActive = coordinator?.isRecordingActive ?? false
        stopRecordingItem?.isHidden = !recActive
        cancelRecordingItem?.isHidden = !recActive
        recordingSepItem?.isHidden = !recActive
        // 剪贴板图片入口：弹菜单前实时问粘贴板，没图就不显（点了也只会弹「无可用图片」）
        let hasClipboardImage = ClipboardImageReader.hasImageInPasteboard()
        clipboardPinItem?.isHidden = !hasClipboardImage
        clipboardOCRItem?.isHidden = !hasClipboardImage
        clipboardSepItem?.isHidden = !hasClipboardImage
        if let settings = coordinator?.settings {
            captureItem?.title = "截取区域  \(HotkeySpec.display(settings.hotkeyRegion))"
            fullScreenItem?.title = "截取全屏  \(HotkeySpec.display(settings.hotkeyFullScreen))"
            recordGIFItem?.title = "录制 GIF  \(HotkeySpec.display(settings.hotkeyRecordGIF))"
            recordVideoItem?.title = "录制视频  \(HotkeySpec.display(settings.hotkeyRecordVideo))"
            historySpotlightItem?.title = "搜索视觉记忆  \(HotkeySpec.display(settings.hotkeyHistorySpotlight))"
            textClipboardItem?.isHidden = !settings.textClipboardEnabled
            textClipboardItem?.title = Self.textClipboardMenuTitle(hotkey: settings.hotkeyTextClipboard)
        }
        guard let rootMenu else { return }
        let mouse = NSEvent.mouseLocation
        // accessory App 在后台时 popUp 不会显示，必须先激活自己
        NSApp.activate(ignoringOtherApps: true)
        Log.event(.tray, "tray.menu.atCursor", ["x": "\(Int(mouse.x))", "y": "\(Int(mouse.y))"])
        DispatchQueue.main.async {
            rootMenu.popUp(positioning: nil, at: NSPoint(x: mouse.x, y: mouse.y), in: nil)
        }
    }

    // MARK: - 菜单动作

    @objc private func captureRegion(_ sender: Any?) {
        Log.event(.tray, "tray.action", ["item": "captureRegion"])
        coordinator?.beginRegionCapture(source: "menu")
    }

    @objc private func pinClipboardImage(_ sender: Any?) {
        Log.event(.tray, "tray.action", ["item": "pinClipboard"])
        coordinator?.pinClipboardImageWithLiveText()
    }

    @objc private func ocrClipboardImage(_ sender: Any?) {
        Log.event(.tray, "tray.action", ["item": "ocrClipboard"])
        coordinator?.ocrClipboardImage()
    }

    /// 自测：回报托盘菜单项（不弹菜单）——验证接线用
    func selfTestDumpHistoryMenu() {
        guard let rootMenu else { return }
        Log.event(.tray, "tray.menu.dump", [
            "count": "\(rootMenu.items.count)",
            "first": rootMenu.items.first?.title ?? "-",
        ])
    }

    @objc private func captureFullScreen(_ sender: Any?) {
        Log.event(.tray, "tray.action", ["item": "captureFullScreen"])
        coordinator?.beginFullScreenCapture()
    }

    @objc private func recordVideo(_ sender: Any?) {
        Log.event(.tray, "tray.action", ["item": "recordVideo"])
        coordinator?.beginRegionRecording(format: .mp4)
    }

    @objc private func recordGIF(_ sender: Any?) {
        Log.event(.tray, "tray.action", ["item": "recordGIF"])
        coordinator?.beginRegionRecording(format: .gif)
    }

    @objc private func stopRecording(_ sender: Any?) {
        Log.event(.tray, "tray.action", ["item": "stopRecording"])
        coordinator?.stopActiveRecording()
    }

    @objc private func cancelRecording(_ sender: Any?) {
        Log.event(.tray, "tray.action", ["item": "cancelRecording"])
        coordinator?.cancelActiveRecording()
    }

    @objc private func openHistorySpotlight(_ sender: Any?) {
        Log.event(.tray, "tray.action", ["item": "historySpotlight"])
        coordinator?.toggleHistorySpotlight()
    }

    @objc private func openTextClipboard(_ sender: Any?) {
        Log.event(.tray, "tray.action", ["item": "textClipboard"])
        coordinator?.toggleTextClipboardSpotlight()
    }

    @objc private func openRecordingsHistory(_ sender: Any?) {
        Log.event(.tray, "tray.action", ["item": "recordingsHistory"])
        coordinator?.openRecordingsHistory()
    }

    @objc private func openExternalVideo(_ sender: Any?) {
        Log.event(.tray, "tray.action", ["item": "openExternalVideo"])
        coordinator?.openLocalVideoForTrimOrGIF()
    }

    @objc private func captureDelayed(_ sender: Any?) {
        Log.event(.tray, "tray.action", ["item": "captureDelayed"])
        coordinator?.beginDelayedCapture(seconds: 3)
    }

    @objc private func openSettings(_ sender: Any?) {
        Log.event(.tray, "tray.action", ["item": "openSettings"])
        SettingsWindowController.shared.show(store: UserDefaultsSettingsStore())
    }

    @objc private func checkForUpdates(_ sender: Any?) {
        Log.event(.tray, "tray.action", ["item": "checkUpdates"])
        coordinator?.deps.updating.checkForUpdates()
    }

    @objc private func quit(_ sender: Any?) {
        Log.event(.tray, "tray.action", ["item": "quit"])
        SnapcutQuitController.quit()
    }
}
