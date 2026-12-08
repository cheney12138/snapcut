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
    @State private var hostingWindow: NSWindow?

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
        .padding(DesignTokens.Spacing.s3)
        .frame(width: 300)
        .background(
            ZStack {
                escapeKeyDismissButton
                MenuWindowAccessor { window in
                    if hostingWindow !== window {
                        hostingWindow = window
                    }
                }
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
        secondaryList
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

    // MARK: - 次级快捷行

    private var secondaryList: some View {
        VStack(spacing: DesignTokens.Spacing.s1) {
            TraySecondaryRowButton(
                title: "延时 3 秒截图",
                systemImage: "timer",
                hotkeyCombo: nil
            ) {
                runCaptureAction {
                    Log.event(.tray, "tray.action", ["item": "captureDelayed"])
                    AppCoordinatorShared.coordinator?.beginDelayedCapture(seconds: 3)
                }
            }

            TraySecondaryRowButton(
                title: "搜索视觉记忆",
                systemImage: "clock.arrow.circlepath",
                hotkeyCombo: currentSettings.hotkeyHistorySpotlight
            ) {
                runImmediateAction {
                    Log.event(.tray, "tray.action", ["item": "historySpotlight"])
                    AppCoordinatorShared.coordinator?.toggleHistorySpotlight()
                }
            }

            TraySecondaryRowButton(
                title: "录屏 / GIF 历史",
                systemImage: "play.rectangle.on.rectangle",
                hotkeyCombo: nil
            ) {
                runImmediateAction {
                    Log.event(.tray, "tray.action", ["item": "recordingsHistory"])
                    AppCoordinatorShared.coordinator?.openRecordingsHistory()
                }
            }

            TraySecondaryRowButton(
                title: "打开视频裁剪 / 转 GIF…",
                systemImage: "film.stack",
                hotkeyCombo: nil
            ) {
                runImmediateAction {
                    Log.event(.tray, "tray.action", ["item": "openExternalVideo"])
                    AppCoordinatorShared.coordinator?.openLocalVideoForTrimOrGIF()
                }
            }
        }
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

    private func closePopover() {
        dismiss()
        if let window = hostingWindow, window.isVisible {
            window.close()
        }
    }

    private func refreshLiveState() {
        currentSettings = AppCoordinatorShared.coordinator?.settings ?? AppSettings.defaultSettings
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
    }

    private func runCaptureAction(_ action: @escaping @MainActor () -> Void) {
        closePopover()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.16) {
            MainActor.assumeIsolated {
                action()
            }
        }
    }

    private func runImmediateAction(_ action: @escaping @MainActor () -> Void) {
        closePopover()
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                action()
            }
        }
    }
}

private struct MenuWindowAccessor: NSViewRepresentable {
    let onResolve: (NSWindow) -> Void

    func makeNSView(context: Context) -> NSView {
        let view = NSView(frame: .zero)
        DispatchQueue.main.async { [weak view] in
            if let window = view?.window {
                onResolve(window)
            }
        }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        DispatchQueue.main.async { [weak nsView] in
            if let window = nsView?.window {
                onResolve(window)
            }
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

                Spacer(minLength: 4)

                Text(title)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(Color(nsColor: DesignTokens.label1))
                    .lineLimit(1)
            }
            .padding(.horizontal, 11)
            .padding(.vertical, 9)
            .frame(maxWidth: .infinity, minHeight: 62, maxHeight: 62, alignment: .leading)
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

private struct TraySecondaryRowButton: View {
    let title: String
    let systemImage: String
    let hotkeyCombo: String?
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: DesignTokens.Spacing.s2) {
                Image(systemName: systemImage)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(Color(nsColor: DesignTokens.label2))
                    .frame(width: 16, alignment: .center)

                Text(title)
                    .font(.system(size: 12.5, weight: .regular))
                    .foregroundStyle(Color(nsColor: DesignTokens.label1))
                    .lineLimit(1)

                Spacer(minLength: DesignTokens.Spacing.s2)

                if let hotkeyCombo {
                    KeycapBadge(combo: hotkeyCombo)
                }
            }
            .padding(.horizontal, DesignTokens.Spacing.s2)
            .frame(maxWidth: .infinity, minHeight: 32, maxHeight: 32, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(isHovered ? Color(nsColor: DesignTokens.fillHover) : Color.clear)
            )
            .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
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
