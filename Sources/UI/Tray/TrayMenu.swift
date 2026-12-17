import AppKit
import SwiftUI

/// MenuBarExtra 快捷面板内容（`.menuBarExtraStyle(.window)`，遵循 DesignTokens 规范；
/// NSMenu 版本保留在 StatusItemController，服务 ⌥⌘H 光标兜底菜单，两处动作语义保持一致）
@MainActor
struct TrayMenuContent: View {
    @Environment(\.dismiss) private var dismiss

    /// 权限门禁与运行态镜像（UserDefaults 响应式桥）
    @AppStorage("app.perm.granted") private var permissionGranted: Bool = false
    @AppStorage("app.recording.active") private var isRecordingActive: Bool = false
    @AppStorage("app.clipboard.hasImage") private var hasClipboardImage: Bool = false

    /// 每次弹窗打开时从协调器实时刷新，彻底避免旧快照不同步
    @State private var currentSettings: AppSettings = AppCoordinatorShared.coordinator?.settings ?? AppSettings.defaultSettings
    @State private var colorHistory: [ColorHistoryEntry] = ColorHistoryStore.entries()
    @State private var colorCopyFormat: ColorCopyFormat = ColorCopyFormat.persisted
    @State private var hostingWindow: NSWindow?
    @State private var isClosingPopover: Bool = false

    private var appVersion: String {
        (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? "?"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.s2) {
            headerBar

            if !permissionGranted {
                permissionCard
                hairDivider
                footerBar(showSettings: false)
            } else {
                authorizedContent
            }
        }
        .padding(10)
        .frame(width: 300)
        .background(
            ZStack {
                escapeKeyDismissButton
                MenuWindowAccessor(
                    onResolve: { window in
                        if hostingWindow !== window {
                            hostingWindow = window
                        }
                    },
                    onVisibilityChanged: { visible in
                        handlePanelVisibilityChanged(visible)
                    }
                )
            }
        )
        .onAppear {
            refreshLiveState()
            Log.event(.tray, "tray.menu.built", ["granted": "\(permissionGranted)"])
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { note in
            if let window = note.object as? NSWindow, window === hostingWindow {
                refreshLiveState()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: ColorHistoryStore.didChangeNotification)) { _ in
            let liveColors = ColorHistoryStore.entries()
            if colorHistory != liveColors {
                colorHistory = liveColors
            }
        }
    }

    // MARK: - 顶部品牌栏

    private var headerBar: some View {
        HStack(spacing: DesignTokens.Spacing.s2) {
            HStack(spacing: 6) {
                Image(nsImage: NSApp.applicationIconImage)
                    .resizable()
                    .interpolation(.high)
                    .frame(width: 22, height: 22)
                    .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))

                Text("Snapcut")
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(Color(nsColor: DesignTokens.label1))

                Text("v\(appVersion)")
                    .font(.system(size: 10.5, weight: .medium).monospacedDigit())
                    .foregroundStyle(Color(nsColor: DesignTokens.label3))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(
                        Capsule()
                            .fill(Color(nsColor: DesignTokens.fillKbd))
                    )
            }

            Spacer(minLength: DesignTokens.Spacing.s2)

            TrayHeaderCapsuleButton(
                title: "更新",
                systemImage: "arrow.triangle.2.circlepath"
            ) {
                runImmediateAction {
                    Log.event(.tray, "tray.action", ["item": "checkUpdates"])
                    AppCoordinatorShared.deps?.updating.checkForUpdates()
                }
            }
            .help("检查更新…")
        }
    }

    // MARK: - 已授权主内容

    @ViewBuilder
    private var authorizedContent: some View {
        if isRecordingActive {
            recordingBanner
        } else if hasClipboardImage {
            clipboardBanner
        }

        captureGrid
        hairDivider
        secondaryList
        if !colorHistory.isEmpty {
            recentColorsBar
        }
        hairDivider
        footerBar(showSettings: true)
    }

    // MARK: - 场景动态条

    private var permissionCard: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.s2) {
            HStack(alignment: .top, spacing: DesignTokens.Spacing.s2) {
                Image(systemName: "shield.lefthalf.filled")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(Color(nsColor: DesignTokens.statusWarn))
                    .padding(.top, 1)

                VStack(alignment: .leading, spacing: 2) {
                    Text("需要屏幕录制权限")
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(Color(nsColor: DesignTokens.label1))

                    Text("授予权限后即可截图、贴图与录屏")
                        .font(.system(size: 11))
                        .foregroundStyle(Color(nsColor: DesignTokens.label2))
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            TrayAccentButton(title: "去授权…") {
                runImmediateAction {
                    Log.event(.tray, "tray.action", ["item": "authorize"])
                    AppCoordinatorShared.deps?.permission.request()
                }
            }
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: DesignTokens.Radius.lg, style: .continuous)
                .fill(Color(nsColor: DesignTokens.fillCard))
        )
        .overlay(
            RoundedRectangle(cornerRadius: DesignTokens.Radius.lg, style: .continuous)
                .stroke(Color(nsColor: DesignTokens.stroke), lineWidth: 0.5)
        )
    }

    private var recordingBanner: some View {
        HStack(spacing: DesignTokens.Spacing.s2) {
            HStack(spacing: 6) {
                Circle()
                    .fill(Color(nsColor: DesignTokens.statusError))
                    .frame(width: 7, height: 7)

                Text("正在录制")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Color(nsColor: DesignTokens.label1))
                    .lineLimit(1)
            }

            Spacer(minLength: DesignTokens.Spacing.s1)

            HStack(spacing: DesignTokens.Spacing.s1) {
                TrayBannerPillButton(
                    title: "停止",
                    systemImage: "stop.fill",
                    tone: .solidError
                ) {
                    runImmediateAction {
                        Log.event(.tray, "tray.action", ["item": "stopRecording"])
                        AppCoordinatorShared.coordinator?.stopActiveRecording()
                    }
                }

                TrayBannerPillButton(
                    title: "放弃",
                    systemImage: "xmark",
                    tone: .ghost
                ) {
                    runImmediateAction {
                        Log.event(.tray, "tray.action", ["item": "cancelRecording"])
                        AppCoordinatorShared.coordinator?.cancelActiveRecording()
                    }
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(
            RoundedRectangle(cornerRadius: DesignTokens.Radius.lg, style: .continuous)
                .fill(Color(nsColor: DesignTokens.statusError).opacity(0.12))
        )
        .overlay(
            RoundedRectangle(cornerRadius: DesignTokens.Radius.lg, style: .continuous)
                .stroke(Color(nsColor: DesignTokens.statusError).opacity(0.28), lineWidth: 0.5)
        )
    }

    private var clipboardBanner: some View {
        HStack(spacing: 6) {
            Image(systemName: "doc.on.clipboard")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(Color(nsColor: DesignTokens.accent))

            Text("剪贴板有图片")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(Color(nsColor: DesignTokens.label1))
                .lineLimit(1)

            Spacer(minLength: DesignTokens.Spacing.s1)

            HStack(spacing: DesignTokens.Spacing.s1) {
                TrayBannerPillButton(
                    title: "贴图划词",
                    systemImage: "text.viewfinder",
                    tone: .subtle
                ) {
                    runImmediateAction {
                        Log.event(.tray, "tray.action", ["item": "pinClipboard"])
                        AppCoordinatorShared.coordinator?.pinClipboardImageWithLiveText()
                    }
                }

                TrayBannerPillButton(
                    title: "取字",
                    systemImage: "doc.text.viewfinder",
                    tone: .subtle
                ) {
                    runImmediateAction {
                        Log.event(.tray, "tray.action", ["item": "ocrClipboard"])
                        AppCoordinatorShared.coordinator?.ocrClipboardImage()
                    }
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(
            RoundedRectangle(cornerRadius: DesignTokens.Radius.lg, style: .continuous)
                .fill(Color(nsColor: DesignTokens.accentSoft))
        )
        .overlay(
            RoundedRectangle(cornerRadius: DesignTokens.Radius.lg, style: .continuous)
                .stroke(Color(nsColor: DesignTokens.accent).opacity(0.22), lineWidth: 0.5)
        )
    }

    // MARK: - 核心 2×2 磁贴网格

    private var captureGrid: some View {
        let columns = [
            GridItem(.flexible(), spacing: DesignTokens.Spacing.s2),
            GridItem(.flexible(), spacing: DesignTokens.Spacing.s2),
        ]

        return LazyVGrid(columns: columns, spacing: DesignTokens.Spacing.s2) {
            TrayTileButton(
                title: "截取区域",
                systemImage: "viewfinder",
                hotkeyCombo: currentSettings.hotkeyRegion,
                isPrimary: true
            ) {
                runCaptureAction {
                    Log.event(.tray, "tray.action", ["item": "captureRegion"])
                    AppCoordinatorShared.coordinator?.beginRegionCapture(source: "tray")
                }
            }

            TrayTileButton(
                title: "截取全屏",
                systemImage: "rectangle.inset.filled",
                hotkeyCombo: currentSettings.hotkeyFullScreen,
                isPrimary: false
            ) {
                runCaptureAction {
                    Log.event(.tray, "tray.action", ["item": "captureFullScreen"])
                    AppCoordinatorShared.coordinator?.beginFullScreenCapture()
                }
            }

            TrayTileButton(
                title: "录制视频",
                systemImage: "video",
                hotkeyCombo: currentSettings.hotkeyRecordVideo,
                isPrimary: false
            ) {
                runCaptureAction {
                    Log.event(.tray, "tray.action", ["item": "recordVideo"])
                    AppCoordinatorShared.coordinator?.beginRegionRecording(format: .mp4)
                }
            }

            TrayTileButton(
                title: "录制 GIF",
                systemImage: "play.square.stack",
                hotkeyCombo: currentSettings.hotkeyRecordGIF,
                isPrimary: false
            ) {
                runCaptureAction {
                    Log.event(.tray, "tray.action", ["item": "recordGIF"])
                    AppCoordinatorShared.coordinator?.beginRegionRecording(format: .gif)
                }
            }
        }
    }

    // MARK: - 次级工具与历史列表（单列原生 macOS 菜单风格）

    private var secondaryList: some View {
        VStack(spacing: 2) {
            TrayMenuRowButton(
                title: "视觉记忆",
                systemImage: "clock.arrow.circlepath",
                hotkeyCombo: currentSettings.hotkeyHistorySpotlight,
                showsDisclosure: false
            ) {
                runImmediateAction {
                    Log.event(.tray, "tray.action", ["item": "historySpotlight"])
                    AppCoordinatorShared.coordinator?.toggleHistorySpotlight()
                }
            }
            .help("搜索截图与录屏视觉记忆")

            TrayMenuRowButton(
                title: "文本历史",
                systemImage: "doc.on.clipboard",
                hotkeyCombo: currentSettings.hotkeyTextClipboard,
                showsDisclosure: false
            ) {
                runImmediateAction {
                    Log.event(.tray, "tray.action", ["item": "textClipboard"])
                    AppCoordinatorShared.coordinator?.toggleTextClipboardSpotlight()
                }
            }
            .help("搜索复制的文字与取字历史")

            TrayMenuRowButton(
                title: "延时 3 秒截图",
                systemImage: "timer",
                hotkeyCombo: nil,
                showsDisclosure: false
            ) {
                runCaptureAction {
                    Log.event(.tray, "tray.action", ["item": "captureDelayed"])
                    AppCoordinatorShared.coordinator?.beginDelayedCapture(seconds: 3)
                }
            }
            .help("延时 3 秒截取区域")

            TrayMenuRowButton(
                title: "视频裁剪 / 转 GIF…",
                systemImage: "film.stack",
                hotkeyCombo: nil,
                showsDisclosure: true
            ) {
                runImmediateAction {
                    Log.event(.tray, "tray.action", ["item": "openExternalVideo"])
                    AppCoordinatorShared.coordinator?.openLocalVideoForTrimOrGIF()
                }
            }
            .help("打开本地视频裁剪、压缩或转 GIF")
        }
    }

    // MARK: - 最近取色条（单行 30pt 微型色点条）

    private var recentColorsBar: some View {
        HStack(spacing: DesignTokens.Spacing.s2) {
            HStack(spacing: 4) {
                Image(systemName: "eyedropper")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(Color(nsColor: DesignTokens.label3))

                Text("取色")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(Color(nsColor: DesignTokens.label2))
            }
            .fixedSize(horizontal: true, vertical: false)

            HStack(spacing: 5) {
                ForEach(Array(colorHistory.prefix(ColorHistoryStack.defaultCapacity)), id: \.hexString) { entry in
                    let formatted = ColorHistoryStore.formatted(entry, format: colorCopyFormat)
                    let secondary = colorCopyFormat == .hex
                        ? "RGB(\(entry.r), \(entry.g), \(entry.b))"
                        : entry.hexString
                    TrayColorSwatchButton(entry: entry, formatted: formatted) {
                        runImmediateAction {
                            _ = ClipboardWriter.writeText(formatted)
                            _ = TextClipboardStore.shared.record(
                                text: formatted,
                                sourceApp: "Snapcut",
                                sourceBundleID: Bundle.main.bundleIdentifier,
                                origin: .snapcutColor
                            )
                            CaptureSoundPlayer.play()
                            Log.event(.tray, "tray.action", [
                                "item": "copyRecentColor",
                                "format": colorCopyFormat.rawValue,
                                "value": formatted,
                            ])
                            CaptureToast.showColorCopied(
                                formatted: formatted,
                                secondary: secondary,
                                r: Int(entry.r),
                                g: Int(entry.g),
                                b: Int(entry.b)
                            )
                        }
                    }
                }
            }

            Spacer(minLength: DesignTokens.Spacing.s1)

            TrayClearColorsButton {
                ColorHistoryStore.clear()
                colorHistory = []
                Log.event(.tray, "tray.action", ["item": "clearColorHistory"])
            }
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 5)
        .frame(minHeight: 30, maxHeight: 30)
        .background(
            RoundedRectangle(cornerRadius: DesignTokens.Radius.md, style: .continuous)
                .fill(Color(nsColor: DesignTokens.fillCard))
        )
        .overlay(
            RoundedRectangle(cornerRadius: DesignTokens.Radius.md, style: .continuous)
                .stroke(Color(nsColor: DesignTokens.stroke), lineWidth: 0.5)
        )
    }

    // MARK: - 底栏

    private var hairDivider: some View {
        Rectangle()
            .fill(Color(nsColor: DesignTokens.hair))
            .frame(height: 0.5)
    }

    private func footerBar(showSettings: Bool) -> some View {
        HStack(spacing: DesignTokens.Spacing.s2) {
            if showSettings {
                TrayFooterButton(
                    title: "偏好设置…",
                    systemImage: "gearshape",
                    shortcutHint: "⌘,",
                    isDestructive: false
                ) {
                    runImmediateAction {
                        Log.event(.tray, "tray.action", ["item": "openSettings"])
                        SettingsWindowController.shared.show(store: UserDefaultsSettingsStore())
                    }
                }
                .keyboardShortcut(",", modifiers: [.command])
            }

            Spacer(minLength: DesignTokens.Spacing.s2)

            TrayFooterButton(
                title: "退出",
                systemImage: "power",
                shortcutHint: "⌘Q",
                isDestructive: true
            ) {
                runImmediateAction {
                    Log.event(.tray, "tray.action", ["item": "quit"])
                    SnapcutQuitController.quit()
                }
            }
            .keyboardShortcut("q", modifiers: [.command])
        }
    }

    // MARK: - 防穿帮关闭与实时同步

    private var escapeKeyDismissButton: some View {
        ZStack {
            Button("") {
                closePopover()
            }
            .keyboardShortcut(.escape, modifiers: [])

            Button("") {
                closePopover()
            }
            .keyboardShortcut("w", modifiers: [.command])
        }
        .frame(width: 0, height: 0)
        .opacity(0)
        .accessibilityHidden(true)
    }

    private func handlePanelVisibilityChanged(_ visible: Bool) {
        isClosingPopover = false
        if visible {
            refreshLiveState()
        }
    }

    private func closePopover() {
        guard !isClosingPopover else { return }
        guard let window = hostingWindow, window.isVisible else {
            dismiss()
            return
        }
        isClosingPopover = true
        let exitDuration: TimeInterval = DesignTokens.Motion.reduceMotion ? 0.07 : 0.095
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = exitDuration
            ctx.timingFunction = DesignTokens.Motion.easeOutStrong
            window.animator().alphaValue = 0
        }, completionHandler: { [weak window] in
            MainActor.assumeIsolated {
                dismiss()
                if let window {
                    if window.isVisible {
                        window.close()
                    }
                    window.alphaValue = 0
                }
                isClosingPopover = false
            }
        })
    }

    private func refreshLiveState() {
        let latestSettings = AppCoordinatorShared.coordinator?.settings ?? AppSettings.defaultSettings
        if currentSettings != latestSettings {
            currentSettings = latestSettings
        }
        let liveClip = ClipboardImageReader.hasImageInPasteboard()
        if hasClipboardImage != liveClip {
            hasClipboardImage = liveClip
        }
        if let granted = AppCoordinatorShared.deps?.permission.isGranted(), permissionGranted != granted {
            permissionGranted = granted
        }
        if let active = AppCoordinatorShared.coordinator?.isRecordingActive, isRecordingActive != active {
            isRecordingActive = active
        }
        let liveColors = ColorHistoryStore.entries()
        if colorHistory != liveColors {
            colorHistory = liveColors
        }
        let persistedFormat = ColorCopyFormat.persisted
        if colorCopyFormat != persistedFormat {
            colorCopyFormat = persistedFormat
        }
    }

    private func runCaptureAction(_ action: @escaping @MainActor () -> Void) {
        closePopover()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.16) {
            MainActor.assumeIsolated {
                action()
            }
        }
    }

    private func dismissPopoverImmediately() {
        dismiss()
        if let window = hostingWindow {
            window.orderOut(nil)
            window.alphaValue = 0
        }
        isClosingPopover = false
    }

    private func runImmediateAction(_ action: @escaping @MainActor () -> Void) {
        dismissPopoverImmediately()
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                action()
            }
        }
    }
}

private struct MenuWindowAccessor: NSViewRepresentable {
    let onResolve: @MainActor (NSWindow) -> Void
    let onVisibilityChanged: @MainActor (Bool) -> Void

    @MainActor
    final class Coordinator {
        var onResolve: @MainActor (NSWindow) -> Void
        var onVisibilityChanged: @MainActor (Bool) -> Void
        private weak var observedWindow: NSWindow?
        private var visibilityObservation: NSKeyValueObservation?
        private var resizeObserver: NSObjectProtocol?
        private var lastVisibleState: Bool = false
        private var animationGeneration: Int = 0
        private var isAnimatingEntrance: Bool = false
        private var currentSessionAnchorX: CGFloat?

        init(
            onResolve: @escaping @MainActor (NSWindow) -> Void,
            onVisibilityChanged: @escaping @MainActor (Bool) -> Void
        ) {
            self.onResolve = onResolve
            self.onVisibilityChanged = onVisibilityChanged
        }

        isolated deinit {
            visibilityObservation?.invalidate()
            if let resizeObserver {
                NotificationCenter.default.removeObserver(resizeObserver)
            }
        }

        func attach(to window: NSWindow) {
            onResolve(window)
            guard observedWindow !== window else { return }
            visibilityObservation?.invalidate()
            if let resizeObserver {
                NotificationCenter.default.removeObserver(resizeObserver)
                self.resizeObserver = nil
            }
            observedWindow = window
            window.animationBehavior = .none
            if !window.isVisible {
                window.alphaValue = 0
            }
            lastVisibleState = false
            isAnimatingEntrance = false

            visibilityObservation = window.observe(\.isVisible, options: [.initial, .new]) { [weak self] win, _ in
                MainActor.assumeIsolated {
                    self?.handleWindowVisibility(win)
                }
            }

            resizeObserver = NotificationCenter.default.addObserver(
                forName: NSWindow.didResizeNotification,
                object: window,
                queue: .main
            ) { [weak self, weak window] _ in
                MainActor.assumeIsolated {
                    guard let self, let window, window.isVisible else { return }
                    let target = self.desiredOrigin(for: window)
                    let current = window.frame.origin
                    if abs(current.x - target.x) > 0.5 || abs(current.y - target.y) > 0.5 {
                        window.setFrameOrigin(target)
                    }
                }
            }
        }

        private func handleWindowVisibility(_ window: NSWindow) {
            let visible = window.isVisible
            guard visible != lastVisibleState else { return }
            lastVisibleState = visible
            animationGeneration &+= 1
            let generation = animationGeneration

            if visible {
                currentSessionAnchorX = nil
                onVisibilityChanged(true)
                animateWindowEntrance(window, generation: generation)
            } else {
                isAnimatingEntrance = false
                currentSessionAnchorX = nil
                window.alphaValue = 0
                onVisibilityChanged(false)
            }
        }

        private func desiredOrigin(for window: NSWindow) -> CGPoint {
            guard let screen = window.screen ?? DisplayRegistry.screenAtMouse() ?? NSScreen.main else {
                return window.frame.origin
            }
            let topGap: CGFloat = 10
            let targetY = (screen.visibleFrame.maxY - window.frame.height - topGap).rounded()

            let statusCandidates = NSApp.windows.filter { w in
                guard w !== window, w.isVisible else { return false }
                let isStatusClass = NSStringFromClass(type(of: w)).contains("StatusBarWindow")
                let isStatusGeometry = w.level.rawValue >= NSWindow.Level.statusBar.rawValue
                    && w.frame.height > 0 && w.frame.height <= 44
                    && w.frame.width > 0 && w.frame.width <= 80
                guard isStatusClass || isStatusGeometry else { return false }
                return abs(w.frame.maxY - screen.frame.maxY) <= 8 || screen.frame.intersects(w.frame)
            }
            let statusWin = statusCandidates.first(where: { screen.frame.intersects($0.frame) }) ?? statusCandidates.first

            let anchorX: CGFloat? = {
                if let statusWin {
                    currentSessionAnchorX = statusWin.frame.midX
                    return statusWin.frame.midX
                }
                if let cached = currentSessionAnchorX {
                    return cached
                }
                let mouse = NSEvent.mouseLocation
                if screen.frame.contains(mouse), mouse.y >= screen.visibleFrame.maxY - 6 {
                    currentSessionAnchorX = mouse.x
                    return mouse.x
                }
                return nil
            }()

            let rawX: CGFloat = if let anchorX {
                (anchorX - window.frame.width * 0.5).rounded()
            } else {
                window.frame.origin.x
            }
            let minX = screen.visibleFrame.minX + 10
            let maxX = screen.visibleFrame.maxX - window.frame.width - 10
            let targetX = maxX >= minX ? min(max(rawX, minX), maxX) : minX
            return CGPoint(x: targetX, y: targetY)
        }

        /// 菜单栏面板纯 GPU 合成淡入：直接落定居中终态坐标（避免 NSWindow 整点步进移动掉帧），
        /// 从 alpha 0.01 起步预热液态玻璃缓冲，整窗 0.14s 强缓出丝滑浮现
        private func animateWindowEntrance(_ window: NSWindow, generation: Int) {
            let reduceMotion = DesignTokens.Motion.reduceMotion
            let targetOrigin = desiredOrigin(for: window)

            isAnimatingEntrance = true
            window.setFrameOrigin(targetOrigin)
            window.alphaValue = 0.01

            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = reduceMotion ? 0.09 : 0.14
                ctx.timingFunction = DesignTokens.Motion.easeOutStrong
                window.animator().alphaValue = 1
            }, completionHandler: { [weak self, weak window] in
                MainActor.assumeIsolated {
                    guard let self, let window, self.animationGeneration == generation else { return }
                    self.isAnimatingEntrance = false
                    guard window.isVisible else { return }
                    window.alphaValue = 1
                    let settledOrigin = self.desiredOrigin(for: window)
                    if abs(window.frame.origin.x - settledOrigin.x) > 0.5 || abs(window.frame.origin.y - settledOrigin.y) > 0.5 {
                        window.setFrameOrigin(settledOrigin)
                    }
                }
            })
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(onResolve: onResolve, onVisibilityChanged: onVisibilityChanged)
    }

    func makeNSView(context: Context) -> NSView {
        let view = MenuWindowHostProbeView()
        view.onWindowResolved = { [weak coordinator = context.coordinator] window in
            coordinator?.attach(to: window)
        }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        context.coordinator.onResolve = onResolve
        context.coordinator.onVisibilityChanged = onVisibilityChanged
        if let window = nsView.window {
            context.coordinator.attach(to: window)
        }
    }
}

@MainActor
private final class MenuWindowHostProbeView: NSView {
    var onWindowResolved: ((NSWindow) -> Void)?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let window {
            onWindowResolved?(window)
        }
    }
}

// MARK: - 子组件与 Tactile 手感

private struct KeycapBadge: View {
    let combo: String

    private var formatted: String {
        let trimmed = combo.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        return HotkeySpec.compactDisplay(trimmed)
    }

    var body: some View {
        if !formatted.isEmpty {
            Text(formatted)
                .font(.system(size: 10, weight: .medium, design: .monospaced))
                .foregroundStyle(Color(nsColor: DesignTokens.label2))
                .lineLimit(1)
                .padding(.horizontal, 5)
                .padding(.vertical, 2)
                .background(
                    RoundedRectangle(cornerRadius: DesignTokens.Radius.kbd, style: .continuous)
                        .fill(Color(nsColor: DesignTokens.fillKbd))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: DesignTokens.Radius.kbd, style: .continuous)
                        .stroke(Color(nsColor: DesignTokens.stroke), lineWidth: 0.5)
                )
        }
    }
}

private struct TrayTileButton: View {
    let title: String
    let systemImage: String
    let hotkeyCombo: String
    let isPrimary: Bool
    let action: () -> Void

    @State private var isHovered = false

    private var fillColor: Color {
        if isHovered {
            return Color(nsColor: DesignTokens.fillHover)
        }
        return isPrimary
            ? Color(nsColor: DesignTokens.accentSoft)
            : Color(nsColor: DesignTokens.fillCard)
    }

    private var strokeColor: Color {
        if isHovered {
            return Color(nsColor: DesignTokens.stroke)
        }
        return isPrimary
            ? Color(nsColor: DesignTokens.accent).opacity(0.20)
            : Color.clear
    }

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 0) {
                HStack(alignment: .center, spacing: 4) {
                    Image(systemName: systemImage)
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(
                            Color(nsColor: isPrimary ? DesignTokens.accent : DesignTokens.label1)
                        )

                    Spacer(minLength: 4)

                    KeycapBadge(combo: hotkeyCombo)
                }

                Spacer(minLength: 2)

                Text(title)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(Color(nsColor: DesignTokens.label1))
                    .lineLimit(1)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .frame(maxWidth: .infinity, minHeight: 54, maxHeight: 54, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: DesignTokens.Radius.lg, style: .continuous)
                    .fill(fillColor)
            )
            .overlay(
                RoundedRectangle(cornerRadius: DesignTokens.Radius.lg, style: .continuous)
                    .stroke(strokeColor, lineWidth: 0.5)
            )
            .contentShape(RoundedRectangle(cornerRadius: DesignTokens.Radius.lg, style: .continuous))
        }
        .buttonStyle(TactileTileButtonStyle())
        .onHover { hovering in
            withAnimation(.easeOut(duration: 0.12)) {
                isHovered = hovering
            }
        }
    }
}

private struct TrayMenuRowButton: View {
    let title: String
    let systemImage: String
    let hotkeyCombo: String?
    let showsDisclosure: Bool
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: DesignTokens.Spacing.s2) {
                Image(systemName: systemImage)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(Color(nsColor: isHovered ? DesignTokens.label1 : DesignTokens.label2))
                    .frame(width: 18, alignment: .center)

                Text(title)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(Color(nsColor: DesignTokens.label1))
                    .lineLimit(1)

                Spacer(minLength: DesignTokens.Spacing.s2)

                if let hotkeyCombo {
                    KeycapBadge(combo: hotkeyCombo)
                        .fixedSize(horizontal: true, vertical: false)
                } else if showsDisclosure {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(Color(nsColor: DesignTokens.label3))
                }
            }
            .padding(.horizontal, 8)
            .frame(maxWidth: .infinity, minHeight: 30, maxHeight: 30, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: DesignTokens.Radius.md, style: .continuous)
                    .fill(isHovered ? Color(nsColor: DesignTokens.fillHover) : Color.clear)
            )
            .contentShape(RoundedRectangle(cornerRadius: DesignTokens.Radius.md, style: .continuous))
        }
        .buttonStyle(TactileTileButtonStyle())
        .onHover { hovering in
            withAnimation(.easeOut(duration: 0.12)) {
                isHovered = hovering
            }
        }
    }
}

private struct TrayHeaderCapsuleButton: View {
    let title: String
    let systemImage: String
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: systemImage)
                    .font(.system(size: 10.5, weight: .medium))
                Text(title)
                    .font(.system(size: 11, weight: .medium))
            }
            .foregroundStyle(Color(nsColor: DesignTokens.label2))
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(
                Capsule()
                    .fill(isHovered ? Color(nsColor: DesignTokens.fillHover) : Color(nsColor: DesignTokens.fillKbd))
            )
            .contentShape(Capsule())
        }
        .buttonStyle(TactileTileButtonStyle())
        .onHover { hovering in
            withAnimation(.easeOut(duration: 0.12)) {
                isHovered = hovering
            }
        }
    }
}

private struct TrayBannerPillButton: View {
    enum Tone {
        case solidError
        case ghost
        case subtle
    }

    let title: String
    let systemImage: String
    let tone: Tone
    let action: () -> Void

    @State private var isHovered = false

    private var foregroundColor: Color {
        switch tone {
        case .solidError:
            return Color(nsColor: DesignTokens.labelOnAccent)
        case .ghost:
            return Color(nsColor: DesignTokens.label2)
        case .subtle:
            return Color(nsColor: DesignTokens.label1)
        }
    }

    private var backgroundColor: Color {
        switch tone {
        case .solidError:
            return isHovered
                ? Color(nsColor: DesignTokens.statusError).opacity(0.85)
                : Color(nsColor: DesignTokens.statusError)
        case .ghost:
            return isHovered ? Color(nsColor: DesignTokens.fillHover) : Color.clear
        case .subtle:
            return isHovered ? Color(nsColor: DesignTokens.fillHover) : Color(nsColor: DesignTokens.fill)
        }
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 3) {
                Image(systemName: systemImage)
                    .font(.system(size: 10, weight: .semibold))
                Text(title)
                    .font(.system(size: 11, weight: .medium))
                    .lineLimit(1)
            }
            .foregroundStyle(foregroundColor)
            .fixedSize(horizontal: true, vertical: false)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(
                Capsule()
                    .fill(backgroundColor)
            )
            .overlay(
                Capsule()
                    .stroke(
                        tone == .ghost && !isHovered ? Color(nsColor: DesignTokens.stroke) : Color.clear,
                        lineWidth: 0.5
                    )
            )
            .contentShape(Capsule())
        }
        .buttonStyle(TactileTileButtonStyle())
        .onHover { hovering in
            withAnimation(.easeOut(duration: 0.12)) {
                isHovered = hovering
            }
        }
    }
}

private struct TrayAccentButton: View {
    let title: String
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(Color(nsColor: DesignTokens.labelOnAccent))
                .frame(maxWidth: .infinity)
                .frame(height: 30)
                .background(
                    RoundedRectangle(cornerRadius: DesignTokens.Radius.primaryButton, style: .continuous)
                        .fill(Color(nsColor: isHovered ? DesignTokens.accentHover : DesignTokens.accent))
                )
                .contentShape(RoundedRectangle(cornerRadius: DesignTokens.Radius.primaryButton, style: .continuous))
        }
        .buttonStyle(TactileTileButtonStyle())
        .onHover { hovering in
            withAnimation(.easeOut(duration: 0.12)) {
                isHovered = hovering
            }
        }
    }
}

private struct TrayFooterButton: View {
    let title: String
    let systemImage: String
    let shortcutHint: String
    let isDestructive: Bool
    let action: () -> Void

    @State private var isHovered = false

    private var tintColor: Color {
        if isDestructive && isHovered {
            return Color(nsColor: DesignTokens.statusError)
        }
        return Color(nsColor: isHovered ? DesignTokens.label1 : DesignTokens.label2)
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: systemImage)
                    .font(.system(size: 11.5, weight: .medium))

                Text(title)
                    .font(.system(size: 12, weight: .medium))

                Text(shortcutHint)
                    .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                    .foregroundStyle(
                        isDestructive && isHovered
                            ? Color(nsColor: DesignTokens.statusError).opacity(0.8)
                            : Color(nsColor: DesignTokens.label3)
                    )
            }
            .foregroundStyle(tintColor)
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(
                        isHovered
                            ? (isDestructive
                                ? Color(nsColor: DesignTokens.statusError).opacity(0.10)
                                : Color(nsColor: DesignTokens.fillHover))
                            : Color.clear
                    )
            )
            .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
        }
        .buttonStyle(TactileTileButtonStyle())
        .onHover { hovering in
            withAnimation(.easeOut(duration: 0.12)) {
                isHovered = hovering
            }
        }
    }
}

private struct TactileTileButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.975 : 1.0)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

private struct TrayColorSwatchButton: View {
    let entry: ColorHistoryEntry
    let formatted: String
    let action: () -> Void

    @State private var isHovered = false

    private var fillColor: Color {
        Color(
            red: Double(entry.r) / 255.0,
            green: Double(entry.g) / 255.0,
            blue: Double(entry.b) / 255.0
        )
    }

    var body: some View {
        Button(action: action) {
            Circle()
                .fill(fillColor)
                .frame(width: 14, height: 14)
                .overlay(
                    Circle()
                        .stroke(
                            Color(nsColor: DesignTokens.stroke),
                            lineWidth: 0.5
                        )
                )
                .scaleEffect(isHovered ? 1.14 : 1.0)
                .animation(.easeOut(duration: 0.12), value: isHovered)
                .contentShape(Circle())
        }
        .buttonStyle(TactileTileButtonStyle())
        .onHover { hovering in
            isHovered = hovering
        }
        .help(formatted)
        .accessibilityLabel("复制颜色 \(formatted)")
    }
}

private struct TrayClearColorsButton: View {
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            Image(systemName: "xmark")
                .font(.system(size: 9.5, weight: .semibold))
                .foregroundStyle(Color(nsColor: isHovered ? DesignTokens.label1 : DesignTokens.label3))
                .frame(width: 18, height: 18)
                .background(
                    Circle()
                        .fill(isHovered ? Color(nsColor: DesignTokens.fillHover) : Color.clear)
                )
                .contentShape(Circle())
        }
        .buttonStyle(TactileTileButtonStyle())
        .onHover { hovering in
            withAnimation(.easeOut(duration: 0.12)) {
                isHovered = hovering
            }
        }
        .help("清空最近取色")
        .accessibilityLabel("清空最近取色")
    }
}
