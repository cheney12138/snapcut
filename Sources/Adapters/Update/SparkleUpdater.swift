import AppKit
import Sparkle

/// 自动更新适配器：把 Sparkle 2 收成 `AppUpdating` 这一个端口。
///
/// ## 为什么是 Sparkle 而不是自写
/// macOS 上「下载新包 → 替换正在运行的 .app → 重启」这件事有既定做法：
/// appcast.xml（更新源）+ EdDSA 签名（更新包可信）+ 独立 Installer 辅助进程
/// （替换时不需要我们自己处理权限提升与退场时机）。自己写必然在这三处翻车。
///
/// 关键点：**Sparkle 的安全性独立于 Apple 开发者账号** —— 它用 Ed25519 自己签，
/// 公钥写死在 `Info.plist` 的 `SUPublicEDKey`，私钥在本机钥匙串（account `snapcut`）。
/// 所以不需要 $99 账号；代价只有一个：**首次安装**的 DMG 会被浏览器打上
/// quarantine 标记（要用户在「系统设置 ▸ 隐私与安全性」放行一次），
/// 而 Sparkle 自己下载的更新**不会**被隔离。
///
/// ## 生命周期
/// `SPUStandardUpdaterController` 必须在**进程生命周期内存活**（它持有 schedule
/// timer 与 delegate），所以这里放一个 `shared` 单例；`Dependencies.live()` 只做
/// 端口注入，不负责持有。
///
/// ## 调试
/// Sparkle 的日志进 Console（subsystem 里带 `(Sparkle)`）；启动阶段的致命错
/// （比如 `SUPublicEDKey` 不是 44 字符 base64）会直接弹窗并拒绝启动更新器，
/// 而「没有更新源」只在手动检查时报错 —— 两者不是一回事。
@MainActor
final class SparkleUpdater: AppUpdating {
    static let shared = SparkleUpdater()

    /// 后台 App（LSUIElement / 菜单栏）必须显式声明「支持温和提醒」，否则 Sparkle
    /// 会在控制台警告一句 *"Background app automatically schedules for update checks
    /// but does not implement gentle reminders"*，并且后台发现的更新**弹不出来也点不到**
    /// （菜单栏 App 没有前台窗口，模态窗会被压在别的 App 后面）。
    /// 声明之后：后台检查发现新版本不抢焦点，等用户下一次主动操作时才展示。
    private let gentleReminders = GentleReminderDelegate()

    private lazy var userDriver: NonModalStandardUserDriver = {
        NonModalStandardUserDriver(hostBundle: .main, delegate: gentleReminders)
    }()

    private lazy var updater: SPUUpdater = {
        let u = SPUUpdater(
            hostBundle: .main,
            applicationBundle: .main,
            userDriver: userDriver,
            delegate: nil
        )
        // 强制关闭后台静默下载安装（即使旧版 UserDefaults 曾被勾过也复位），确保每次都弹窗由用户确认
        u.automaticallyDownloadsUpdates = false
        do {
            try u.start()
        } catch {
            // 不走 SPUStandardUpdaterController 默认的 [alert runModal] 启动报错，避免阻塞全局快捷键
            Log.error(.app, "update.start.failed", ["err": error.localizedDescription])
        }
        return u
    }()

    func checkForUpdates() {
        let current = (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? "?"
        Log.event(.app, "update.check", ["trigger": "manual", "version": current])

        if Self.isRunningFromReadOnlyOrTranslocatedLocation() {
            Log.notice(.app, "update.check.blockedReadOnly", ["path": Bundle.main.bundleURL.path])
            userDriver.showReadOnlyLocationNotice()
            return
        }

        NSApp.activate(ignoringOtherApps: true)
        updater.checkForUpdates()
    }

    /// 检测当前 .app 是否运行在只读磁盘（如未安装直接从 DMG 打开）或 macOS App Translocation 临时路径
    static func isRunningFromReadOnlyOrTranslocatedLocation(bundleURL: URL = Bundle.main.bundleURL) -> Bool {
        let path = bundleURL.path
        if path.contains("/AppTranslocation/") {
            return true
        }
        if let values = try? bundleURL.resourceValues(forKeys: [.volumeIsReadOnlyKey]),
           values.volumeIsReadOnly == true {
            return true
        }
        return false
    }

    /// 将 Sparkle 已弹出的更新确认窗提到最前（解决 LSUIElement 后台查到新版时弹窗被压在其他 App 背后的问题）
    fileprivate func bringUpdateWindowToFrontWhenIdle() {
        let coord = AppCoordinatorShared.coordinator
        let busy = (coord?.state != nil && coord?.state != .idle) || (coord?.isRecordingActive == true)
        guard !busy else { return }
        NSApp.activate(ignoringOtherApps: true)
        for window in NSApp.windows where window.isVisible && !(window is PinWindow) && window.canBecomeKey {
            window.makeKeyAndOrderFront(nil)
        }
    }

    var automaticallyChecksForUpdates: Bool {
        get { updater.automaticallyChecksForUpdates }
        set {
            updater.automaticallyChecksForUpdates = newValue
            Log.event(.app, "update.autoChecks", ["on": "\(newValue)"])
        }
    }

    var lastCheckDescription: String? {
        guard let date = updater.lastUpdateCheckDate else { return nil }
        let seconds = Date().timeIntervalSince(date)
        if seconds < 60 { return "刚刚检查过" }
        if seconds < 3600 { return "\(Int(seconds / 60)) 分钟前检查过" }
        if seconds < 86_400 { return "\(Int(seconds / 3600)) 小时前检查过" }
        return "\(Int(seconds / 86_400)) 天前检查过"
    }
}

/// 继承 Sparkle 标准驱动，仅将 3 处 `NSAlert.runModal()` 替换为非模态浮窗：
/// 保留 Sparkle 原生更新说明页、下载/解压进度条与安装重启链路，同时彻底避免模态 RunLoop 阻塞全局截图快捷键。
@MainActor
private final class NonModalStandardUserDriver: SPUStandardUserDriver {
    private var noticePanel: UpdateNoticePanel?
    private var pendingAck: (() -> Void)?

    override func showUpdaterError(_ error: any Error, acknowledgement: @escaping () -> Void) {
        // 先关闭标准检查/下载进度窗，不干扰下方非模态错误提示
        super.dismissUpdateInstallation()
        let nsError = error as NSError
        Log.notice(.app, "update.error", [
            "domain": nsError.domain,
            "code": "\(nsError.code)",
            "desc": nsError.localizedDescription,
        ])

        if Self.looksLikeReadOnlyOrTemporaryLocationError(nsError)
            || SparkleUpdater.isRunningFromReadOnlyOrTranslocatedLocation() {
            presentNotice(
                title: "当前在只读或临时目录运行，无法直接更新",
                body: "请先将 Snapcut.app 拖入「应用程序」文件夹，退出当前实例后从「应用程序」重新打开，再检查更新。",
                primaryTitle: "我知道了",
                secondaryTitle: "打开「应用程序」",
                secondaryAction: {
                    NSWorkspace.shared.open(URL(fileURLWithPath: "/Applications"))
                },
                acknowledgement: acknowledgement
            )
            return
        }

        let suggestion = nsError.localizedRecoverySuggestion?.trimmingCharacters(in: .whitespacesAndNewlines)
        let title: String
        let body: String
        if let suggestion, !suggestion.isEmpty {
            title = nsError.localizedDescription
            body = suggestion
        } else {
            title = "更新失败"
            body = nsError.localizedDescription
        }
        presentNotice(
            title: title,
            body: body,
            primaryTitle: "关闭",
            secondaryTitle: nil,
            secondaryAction: nil,
            acknowledgement: acknowledgement
        )
    }

    override func showUpdateNotFoundWithError(_ error: any Error, acknowledgement: @escaping () -> Void) {
        super.dismissUpdateInstallation()
        let nsError = error as NSError
        let latestItem = nsError.userInfo[SPULatestAppcastItemFoundKey] as? SUAppcastItem
        let reasonRaw = (nsError.userInfo[SPUNoUpdateFoundReasonKey] as? NSNumber)?.int32Value
        let reason = reasonRaw.flatMap { SPUNoUpdateFoundReason(rawValue: OSStatus($0)) }
        let current = (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? "?"

        let title: String
        let body: String
        var secondaryTitle: String?
        var secondaryAction: (() -> Void)?

        switch reason {
        case .onLatestVersion, .onNewerThanLatestVersion:
            title = "已是最新版本"
            body = "当前 Snapcut \(current) 已是最新可用版本。"
            if let notesURL = latestItem?.fullReleaseNotesURL ?? latestItem?.releaseNotesURL {
                secondaryTitle = "查看更新日志"
                secondaryAction = { NSWorkspace.shared.open(notesURL) }
            }
        default:
            title = nsError.localizedDescription.isEmpty ? "暂无可用更新" : nsError.localizedDescription
            body = nsError.localizedRecoverySuggestion ?? "当前 Snapcut \(current) 暂无可安装的新版本。"
            if let infoURL = latestItem?.infoURL {
                secondaryTitle = "了解更多"
                secondaryAction = { NSWorkspace.shared.open(infoURL) }
            }
        }

        presentNotice(
            title: title,
            body: body,
            primaryTitle: "好",
            secondaryTitle: secondaryTitle,
            secondaryAction: secondaryAction,
            acknowledgement: acknowledgement
        )
    }

    override func showUpdateInstalledAndRelaunched(_ relaunched: Bool, acknowledgement: @escaping () -> Void) {
        super.dismissUpdateInstallation()
        if relaunched {
            acknowledgement()
            return
        }
        presentNotice(
            title: "更新已安装",
            body: "Snapcut 已完成更新。",
            primaryTitle: "好",
            secondaryTitle: nil,
            secondaryAction: nil,
            acknowledgement: acknowledgement
        )
    }

    override func showUpdateInFocus() {
        if let noticePanel, noticePanel.isVisible {
            NSApp.activate(ignoringOtherApps: true)
            noticePanel.makeKeyAndOrderFront(nil)
            return
        }
        super.showUpdateInFocus()
    }

    override func dismissUpdateInstallation() {
        closeNoticePanel(invokeAck: true)
        super.dismissUpdateInstallation()
    }

    func showReadOnlyLocationNotice() {
        presentNotice(
            title: "当前在只读或临时目录运行，无法直接更新",
            body: "请先将 Snapcut.app 拖入「应用程序」文件夹，退出当前实例后从「应用程序」重新打开，再检查更新。",
            primaryTitle: "我知道了",
            secondaryTitle: "打开「应用程序」",
            secondaryAction: {
                NSWorkspace.shared.open(URL(fileURLWithPath: "/Applications"))
            },
            acknowledgement: nil
        )
    }

    private func presentNotice(
        title: String,
        body: String,
        primaryTitle: String,
        secondaryTitle: String?,
        secondaryAction: (() -> Void)?,
        acknowledgement: (() -> Void)?
    ) {
        closeNoticePanel(invokeAck: true)
        pendingAck = acknowledgement

        let panel = UpdateNoticePanel(
            titleText: title,
            bodyText: body,
            primaryTitle: primaryTitle,
            secondaryTitle: secondaryTitle,
            onSecondary: secondaryAction,
            onClose: { [weak self] in
                self?.handleNoticeClosed()
            }
        )
        noticePanel = panel
        NSApp.activate(ignoringOtherApps: true)
        panel.center()
        panel.makeKeyAndOrderFront(nil)
    }

    private func handleNoticeClosed() {
        noticePanel = nil
        let ack = pendingAck
        pendingAck = nil
        ack?()
    }

    private func closeNoticePanel(invokeAck: Bool) {
        let existing = noticePanel
        noticePanel = nil
        let ack = pendingAck
        pendingAck = nil
        existing?.dismissSilently()
        if invokeAck {
            ack?()
        }
    }

    private static func looksLikeReadOnlyOrTemporaryLocationError(_ error: NSError) -> Bool {
        let joined = "\(error.localizedDescription) \(error.localizedRecoverySuggestion ?? "")".lowercased()
        return joined.contains("read-only")
            || joined.contains("temporary location")
            || joined.contains("translocation")
            || joined.contains("只读")
    }
}

/// 轻量原生非模态提示窗：不进入 `NSModalPanelRunLoopMode`，弹出期间全局截图热键完全照常工作
@MainActor
private final class UpdateNoticePanel: NSPanel, NSWindowDelegate {
    private var onSecondary: (() -> Void)?
    private var onClose: (() -> Void)?
    private var closed = false

    init(
        titleText: String,
        bodyText: String,
        primaryTitle: String,
        secondaryTitle: String?,
        onSecondary: (() -> Void)?,
        onClose: @escaping () -> Void
    ) {
        self.onSecondary = onSecondary
        self.onClose = onClose
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: 420, height: 186),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        title = "Snapcut 更新"
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
        level = .floating
        collectionBehavior = [.moveToActiveSpace]
        delegate = self

        let root = NSView(frame: NSRect(x: 0, y: 0, width: 420, height: 186))

        let iconView = NSImageView()
        iconView.image = NSApp.applicationIconImage
        iconView.imageScaling = .scaleProportionallyUpOrDown
        iconView.translatesAutoresizingMaskIntoConstraints = false

        let titleLabel = NSTextField(wrappingLabelWithString: titleText)
        titleLabel.font = .systemFont(ofSize: 14, weight: .semibold)
        titleLabel.textColor = .labelColor
        titleLabel.translatesAutoresizingMaskIntoConstraints = false

        let bodyLabel = NSTextField(wrappingLabelWithString: bodyText)
        bodyLabel.font = .systemFont(ofSize: 12.5, weight: .regular)
        bodyLabel.textColor = .secondaryLabelColor
        bodyLabel.translatesAutoresizingMaskIntoConstraints = false

        let primaryButton = NSButton(title: primaryTitle, target: self, action: #selector(handlePrimary))
        primaryButton.bezelStyle = .rounded
        primaryButton.keyEquivalent = "\r"
        primaryButton.translatesAutoresizingMaskIntoConstraints = false

        root.addSubview(iconView)
        root.addSubview(titleLabel)
        root.addSubview(bodyLabel)
        root.addSubview(primaryButton)

        var constraints: [NSLayoutConstraint] = [
            iconView.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),
            iconView.topAnchor.constraint(equalTo: root.topAnchor, constant: 20),
            iconView.widthAnchor.constraint(equalToConstant: 48),
            iconView.heightAnchor.constraint(equalToConstant: 48),

            titleLabel.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: 16),
            titleLabel.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20),
            titleLabel.topAnchor.constraint(equalTo: root.topAnchor, constant: 20),

            bodyLabel.leadingAnchor.constraint(equalTo: titleLabel.leadingAnchor),
            bodyLabel.trailingAnchor.constraint(equalTo: titleLabel.trailingAnchor),
            bodyLabel.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: 8),

            primaryButton.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20),
            primaryButton.topAnchor.constraint(greaterThanOrEqualTo: bodyLabel.bottomAnchor, constant: 18),
            primaryButton.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -16),
        ]

        if let secondaryTitle {
            let secondaryButton = NSButton(title: secondaryTitle, target: self, action: #selector(handleSecondary))
            secondaryButton.bezelStyle = .rounded
            secondaryButton.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview(secondaryButton)
            constraints.append(contentsOf: [
                secondaryButton.trailingAnchor.constraint(equalTo: primaryButton.leadingAnchor, constant: -10),
                secondaryButton.centerYAnchor.constraint(equalTo: primaryButton.centerYAnchor),
            ])
        }

        NSLayoutConstraint.activate(constraints)
        contentView = root
        root.layoutSubtreeIfNeeded()
        let fitted = root.fittingSize
        let width = max(420, ceil(fitted.width))
        let height = max(150, ceil(fitted.height))
        setContentSize(NSSize(width: width, height: height))
    }

    override func cancelOperation(_ sender: Any?) {
        close()
    }

    @objc private func handlePrimary() {
        close()
    }

    @objc private func handleSecondary() {
        let action = onSecondary
        close()
        action?()
    }

    func dismissSilently() {
        guard !closed else { return }
        closed = true
        onClose = nil
        onSecondary = nil
        delegate = nil
        orderOut(nil)
    }

    func windowWillClose(_ notification: Notification) {
        guard !closed else { return }
        closed = true
        let cb = onClose
        onClose = nil
        onSecondary = nil
        cb?()
    }
}

/// 温和提醒代理：只做「声明 + 记账」，不改 Sparkle 的任何决策。
///
/// `supportsGentleScheduledUpdateReminders = true` 是后台 App 的**必填项**：
/// Sparkle 靠它判断「这个 App 自己知道怎么在不抢焦点的情况下提示用户」。
/// 返回 true 让 Sparkle 照常弹它自己的更新窗（在用户主动点菜单时才算"立即焦点"），
/// 我们只把事件写进日志，方便事后从 Console 复盘「为什么不弹/弹了没」。
/// 注意：**不能**整体标 @MainActor —— Sparkle 的 `SPUStandardUserDriverDelegate`
/// 是 Objective-C 协议（非隔离），Swift 6 会报「conformance crosses into main
/// actor-isolated code」。Sparkle 保证这些回调都在主线程调，所以内部用
/// `MainActor.assumeIsolated` 进隔离域打日志（写错隔离就是崩溃，这条是硬约束）。
private final class GentleReminderDelegate: NSObject, SPUStandardUserDriverDelegate {
    nonisolated var supportsGentleScheduledUpdateReminders: Bool { true }

    nonisolated func standardUserDriverShouldHandleShowingScheduledUpdate(
        _ update: SUAppcastItem,
        andInImmediateFocus immediateFocus: Bool
    ) -> Bool {
        MainActor.assumeIsolated {
            Log.event(.app, "update.scheduled", [
                "version": update.displayVersionString,
                "immediateFocus": "\(immediateFocus)",
            ])
        }
        return true
    }

    nonisolated func standardUserDriverWillHandleShowingUpdate(
        _ handleShowingUpdate: Bool,
        forUpdate update: SUAppcastItem,
        state: SPUUserUpdateState
    ) {
        MainActor.assumeIsolated {
            Log.event(.app, "update.willShow", [
                "version": update.displayVersionString,
                "handledByUs": "\(handleShowingUpdate)",
                "userInitiated": "\(state.userInitiated)",
            ])
            // Sparkle 标准驱动对后台运行已久的 LSUIElement App 默认会把更新窗开在底层应用背后（immediateFocus=NO）；
            // 这里在非截图/非录屏空闲态主动提至前台，让用户第一时间看到更新说明并自行确认是否升级。
            if handleShowingUpdate {
                DispatchQueue.main.async {
                    SparkleUpdater.shared.bringUpdateWindowToFrontWhenIdle()
                }
            }
        }
    }

    nonisolated func standardUserDriverWillFinishUpdateSession() {
        MainActor.assumeIsolated {
            Log.event(.app, "update.sessionFinished", [:])
        }
    }
}
