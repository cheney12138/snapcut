import AppKit
import ApplicationServices
import CoreGraphics

/// 贴身拖拽源浮窗（Pattern: anchor-following drag-source overlay）
///
/// 用途：用户需要去系统设置手动加「屏幕录制」/「辅助功能」权限时，在设置窗口右下角贴一枚
/// 不抢焦点的浮层，浮层上的 App 图标可拖进 TCC 权限列表（负载与 Finder 逐字等价）。
///
/// 病例警告（照搬 pattern 文档，勿重蹈）：
/// - isMovableByWindowBackground 必须关，否则 mouseDown 阶段整窗被拖走
/// - 拖拽源必须 AppKit 原生（writeObjects + NSDraggingItem），SwiftUI onDrag 负载系统设置不认
/// - beginDraggingSession 的 source 必须是持久代理（单例），会话期间不能释放
/// - 拖拽进行中冻结一切重定位与消失
@MainActor
final class PermissionDragOverlay {
    static let shared = PermissionDragOverlay()

    /// 浮窗服务的权限目标（决定文案 + 授权判定口径 + tick 起跑延迟）
    enum TargetPermission: String {
        case screenRecording
        case accessibility
    }

    // MARK: - 常量

    private static let settingsBundleID = "com.apple.systempreferences"
    /// 主设置窗尺寸门槛（兼容系统设置主窗被拉小到约 715×450，同时可靠排除所有 TCC 确认弹窗 / sheet）
    private static let minMainWindowWidth: CGFloat = 640
    private static let minMainWindowHeight: CGFloat = 440
    private static let tickInterval: TimeInterval = 0.05
    private static let permissionPollInterval: TimeInterval = 1.0
    /// 从未见过目标窗时的冷启动/确认框最长等待时长，超时自动收起，杜绝幽灵定时器
    private static let launchWaitTimeout: TimeInterval = 25.0
    /// 进程仍在但 optionAll 已无主窗时，先 0ms 隐藏，连续 0.3s 确认已关即收起
    private static let windowClosedConfirmDelay: TimeInterval = 0.3
    /// 用户切到别的 App / 最小化系统设置时 0ms 隐藏；超过 30s 未切回自动收起
    private static let backgroundGrace: TimeInterval = 30.0
    /// 系统 TCC 弹窗/授权提示所属进程名（Z-order 位于设置主窗前方时屏蔽浮窗）
    private static let tccPromptOwnerNames: Set<String> = [
        "CoreServicesUIAgent",
        "UniversalAccessAuthWarn",
        "UserNotificationCenter",
        "SecurityAgent",
        "tccd",
    ]

    /// 宽度实测（不是手感值）：图标列 16+48+12 = 76pt，中文最长一行
    /// 「已添加 ✓ 重启 Snapcut 后生效」@10pt = 139.7pt，右侧留 12pt 安全边 → 232。
    /// 旧 172 宽会让两条副标题（>110pt）被裁切。
    private static let panelSize = CGSize(width: 232, height: 116)
    private static let anchorRight: CGFloat = 12
    private static let anchorBottom: CGFloat = 16

    // MARK: - 窗口探测态

    private enum TargetWindowProbe {
        case visibleForeground(CGRect)
        case hiddenOrObscured(reason: String)
        case closedOrNotRunning(reason: String)
    }

    // MARK: - 状态

    private var panel: NSPanel?
    private var tickTimer: Timer?
    private var pollTimer: Timer?
    private var workspaceObservers: [NSObjectProtocol] = []
    private var shownAt = Date.distantPast
    private var closedSince: Date?
    private var hiddenSince: Date?

    private var isShown = false
    /// 当前浮窗服务的权限目标（pollPermission / 文案都按它分流）
    private var targetPermission: TargetPermission = .screenRecording
    /// 用户已把 App 拖进权限列表（等待重启生效）——浮窗切换「已添加」文案
    private var droppedInList = false
    private var dismissTimer: Timer?
    /// 是否已至少见过一次系统设置窗口（区分「冷启动中」与「已消失」）
    private var hasSeenTarget = false

    // MARK: - 对外接口

    /// 显示浮窗（幂等）。调用前提：目标（系统设置）即将被拉起。
    /// - Parameter target: 默认 `.screenRecording`（既有调用点零改动）
    func show(for target: TargetPermission = .screenRecording) {
        if isShown {
            // 同目标重复调用 → 幂等；换目标 → 先收再按新目标重开
            guard targetPermission != target else { return }
            dismiss()
        }
        targetPermission = target
        isShown = true
        droppedInList = false
        hasSeenTarget = false
        shownAt = Date()
        closedSince = nil
        hiddenSince = nil
        matchLogSignature = nil
        // 拖放进列表后：屏幕录制 TCC 需重启本进程才生效，轮询 preflight
        // 永远看不到 granted=true（Glance 辅助功能是即时生效，这里是特例）
        // → 监听 drag.end 切换「已添加，重启生效」态 + 定时退场
        DragSourceCoordinator.shared.onDragEnd = { [weak self] in
            MainActor.assumeIsolated {
                self?.markDropped()
            }
        }

        let panel = makePanel()
        self.panel = panel
        Log.event(.permission, "dragOverlay.show", [
            "target": targetPermission.rawValue,
        ])

        installWorkspaceObservers()

        let tick = Timer(timeInterval: Self.tickInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        RunLoop.main.add(tick, forMode: .common)
        tickTimer = tick

        let poll = Timer(timeInterval: Self.permissionPollInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.pollPermission() }
        }
        RunLoop.main.add(poll, forMode: .common)
        pollTimer = poll

        // 若系统设置此刻已位于前台则 0ms 同步贴上；否则保持隐藏等待通知/tick
        self.tick()
    }

    func dismiss() {
        guard isShown else { return }
        isShown = false
        tickTimer?.invalidate()
        pollTimer?.invalidate()
        dismissTimer?.invalidate()
        tickTimer = nil
        pollTimer = nil
        dismissTimer = nil
        removeWorkspaceObservers()
        DragSourceCoordinator.shared.onDragEnd = nil
        panel?.orderOut(nil)
        panel = nil
        hasSeenTarget = false
        closedSince = nil
        hiddenSince = nil
        matchLogSignature = nil
        Log.event(.permission, "dragOverlay.dismiss", ["target": targetPermission.rawValue])
    }

    /// 用户完成了一次拖放（drag.end）：切换提示并定时退场
    private func markDropped() {
        guard isShown, !droppedInList else { return }
        droppedInList = true
        (panel?.contentView as? PanelContentView)?.updateForDropped()
        Log.event(.permission, "dragOverlay.droppedInList", ["target": targetPermission.rawValue])
        dismissTimer?.invalidate()
        dismissTimer = Timer.scheduledTimer(withTimeInterval: 20, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.dismiss()
            }
        }
    }

    // MARK: - 窗体

    private func makePanel() -> NSPanel {
        let frame = NSRect(x: 0, y: 0, width: Self.panelSize.width, height: Self.panelSize.height)
        let panel = NSPanel(
            contentRect: frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.hidesOnDeactivate = false
        // ⚠️ 必须关：开着的话 mouseDown 阶段整窗被拖走，拖拽手势接不到
        panel.isMovableByWindowBackground = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.isReleasedWhenClosed = false
        panel.contentView = PanelContentView(frame: frame, overlay: self, target: targetPermission)
        return panel
    }

    // MARK: - 工作区焦点与进程监听

    private func installWorkspaceObservers() {
        removeWorkspaceObservers()
        let nc = NSWorkspace.shared.notificationCenter
        let activateObs = nc.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        let deactivateObs = nc.addObserver(
            forName: NSWorkspace.didDeactivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        let terminateObs = nc.addObserver(
            forName: NSWorkspace.didTerminateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            let bundleID = (note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?
                .bundleIdentifier
            MainActor.assumeIsolated {
                guard let self, self.isShown else { return }
                if bundleID == Self.settingsBundleID && self.hasSeenTarget {
                    self.dismiss()
                } else {
                    self.tick()
                }
            }
        }
        workspaceObservers = [activateObs, deactivateObs, terminateObs]
    }

    private func removeWorkspaceObservers() {
        guard !workspaceObservers.isEmpty else { return }
        let nc = NSWorkspace.shared.notificationCenter
        for observer in workspaceObservers {
            nc.removeObserver(observer)
        }
        workspaceObservers.removeAll()
    }

    // MARK: - 锚定跟随（50ms tick + 通知驱动）

    private func tick() {
        // ⚠️ 拖拽进行中冻结一切重定位与消失（拖一半浮层跑了 = 灾难）
        if DragSourceCoordinator.shared.isDragging || (NSEvent.pressedMouseButtons & 1) != 0 {
            return
        }

        guard let panel, isShown else { return }

        switch probeTargetWindow() {
        case .visibleForeground(let target):
            hasSeenTarget = true
            closedSince = nil
            hiddenSince = nil
            // 先定位再显示，确保首次出现直接落位在右下角，绝不在 (0,0) 闪现
            place(panel: panel, at: target)
            if !panel.isVisible {
                panel.orderFrontRegardless()
            }

        case .hiddenOrObscured:
            if panel.isVisible {
                panel.orderOut(nil)
            }
            closedSince = nil
            if hasSeenTarget {
                if hiddenSince == nil {
                    hiddenSince = Date()
                } else if Date().timeIntervalSince(hiddenSince!) > Self.backgroundGrace {
                    dismiss()
                }
            } else if Date().timeIntervalSince(shownAt) > Self.launchWaitTimeout {
                dismiss()
            }

        case .closedOrNotRunning(let reason):
            if panel.isVisible {
                panel.orderOut(nil)
            }
            hiddenSince = nil
            if hasSeenTarget {
                if reason == "settingsNotRunning" {
                    dismiss()
                } else if closedSince == nil {
                    closedSince = Date()
                } else if Date().timeIntervalSince(closedSince!) >= Self.windowClosedConfirmDelay {
                    dismiss()
                }
            } else if Date().timeIntervalSince(shownAt) > Self.launchWaitTimeout {
                dismiss()
            }
        }
    }

    /// 贴角：目标窗右下角内侧（右距 12 / 下距 16），夹进屏幕 visibleFrame
    private func place(panel: NSPanel, at target: CGRect) {
        let size = Self.panelSize
        var origin = CGPoint(
            x: target.maxX - size.width - Self.anchorRight,
            y: target.minY + Self.anchorBottom
        )
        // 夹进目标窗所在屏幕的 visibleFrame（不遮菜单栏/Dock）
        let screen = NSScreen.screens.first { NSMouseInRect(target.midPoint, $0.frame, false) }
            ?? NSScreen.main
        if let visible = screen?.visibleFrame {
            origin.x = min(max(origin.x, visible.minX), visible.maxX - size.width)
            origin.y = min(max(origin.y, visible.minY), visible.maxY - size.height)
        }
        panel.setFrameOrigin(origin)
    }

    /// tick 10Hz 轮询 → match 打点只在状态变化时落一条（避免日志刷屏）
    private var matchLogSignature: String?

    /// 匹配结果变化时落一条 dragOverlay.match（记 owner/title/size，供实机根因核对）
    private func noteMatchResult(hit: Bool, owner: String, title: String,
                                 missReason: String, size: String = "") {
        let signature = hit ? "hit|\(owner)|\(title)" : "miss|\(missReason)"
        guard signature != matchLogSignature else { return }
        matchLogSignature = signature
        Log.event(.permission, "dragOverlay.match", [
            "hit": hit ? "settings" : missReason,
            "owner": owner,
            "title": title,
            "size": size,
        ])
    }

    /// 三态探测系统设置主窗口状态（按 Z-order、前台归属、TCC 遮挡与跨 Space 存在性严格裁定）：
    /// - 取消依赖 `kCGWindowName` 的标题关键词过滤（授完录屏后标题会变为「辅助功能 / Accessibility」等子页名，
    ///   不能作为主窗识别条件）；
    /// - 同时检查 `frontmostApplication` 与主窗前方 Z-order 是否存在 TCC 确认弹窗，避免浮窗抢跑或悬停在其它 App 上；
    /// - 屏幕无可见主窗时通过 `.optionAll` 区分「最小化/切 Space」与「窗口已关」。
    private func probeTargetWindow() -> TargetWindowProbe {
        guard let settingsApp = NSRunningApplication
            .runningApplications(withBundleIdentifier: Self.settingsBundleID)
            .first(where: { !$0.isTerminated }) else {
            noteMatchResult(hit: false, owner: "", title: "", missReason: "settingsNotRunning")
            return .closedOrNotRunning(reason: "settingsNotRunning")
        }

        let policy = settingsApp.activationPolicy
        let appOwnerName = settingsApp.localizedName ?? "系统设置"
        guard policy == .regular else {
            noteMatchResult(
                hit: false,
                owner: appOwnerName,
                title: "",
                missReason: "policySuspect(policy=\(policy.rawValue))"
            )
            return .hiddenOrObscured(reason: "policySuspect")
        }

        let onScreenList = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements],
            kCGNullWindowID
        ) as? [[String: Any]] ?? []

        var best: CGRect?
        var bestIndex = 0
        var bestOwner = ""
        var bestTitle = ""

        for (index, info) in onScreenList.enumerated() {
            guard let pid = info[kCGWindowOwnerPID as String] as? Int32,
                  pid == settingsApp.processIdentifier,
                  let layer = info[kCGWindowLayer as String] as? Int,
                  layer == 0,
                  let boundsDict = info[kCGWindowBounds as String] as? [String: Any],
                  let bounds = CGRect.rect(fromDict: boundsDict) else { continue }
            let alpha = (info[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1.0
            guard alpha > 0 else { continue }
            guard bounds.width >= Self.minMainWindowWidth,
                  bounds.height >= Self.minMainWindowHeight else { continue }

            let owner = info[kCGWindowOwnerName as String] as? String ?? "?"
            let title = info[kCGWindowName as String] as? String ?? ""
            let titleDisplay = title.isEmpty ? "(redacted)" : title

            if best == nil || bounds.area > best!.area {
                best = bounds
                bestIndex = index
                bestOwner = owner
                bestTitle = titleDisplay
            }
        }

        if let rect = best {
            let sizeStr = "\(Int(rect.width))x\(Int(rect.height))"
            let front = NSWorkspace.shared.frontmostApplication
            if front?.processIdentifier != settingsApp.processIdentifier {
                noteMatchResult(
                    hit: false,
                    owner: bestOwner,
                    title: bestTitle,
                    missReason: "notFrontmost(\(front?.bundleIdentifier ?? "none"))",
                    size: sizeStr
                )
                return .hiddenOrObscured(reason: "notFrontmost")
            }

            for blocker in onScreenList[0..<bestIndex] {
                let blockerOwner = blocker[kCGWindowOwnerName as String] as? String ?? ""
                guard Self.isTCCPromptOwner(blockerOwner) else { continue }
                let blockerLayer = blocker[kCGWindowLayer as String] as? Int ?? -1
                guard blockerLayer >= 0 && blockerLayer <= 25 else { continue }
                let blockerAlpha = (blocker[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1.0
                guard blockerAlpha > 0 else { continue }
                guard let blockerBoundsDict = blocker[kCGWindowBounds as String] as? [String: Any],
                      let blockerBounds = CGRect.rect(fromDict: blockerBoundsDict),
                      blockerBounds.width >= 180,
                      blockerBounds.height >= 80 else { continue }
                let blockerTitle = blocker[kCGWindowName as String] as? String ?? ""
                let blockerTitleDisplay = blockerTitle.isEmpty ? "(redacted)" : blockerTitle
                noteMatchResult(
                    hit: false,
                    owner: blockerOwner,
                    title: blockerTitleDisplay,
                    missReason: "obscuredByTCC",
                    size: "\(Int(blockerBounds.width))x\(Int(blockerBounds.height))"
                )
                return .hiddenOrObscured(reason: "obscuredByTCC")
            }

            noteMatchResult(
                hit: true,
                owner: bestOwner,
                title: bestTitle,
                missReason: "",
                size: sizeStr
            )
            return .visibleForeground(Self.cgToAppKit(rect))
        }

        if hasAnyMainWindowInAllSpaces(pid: settingsApp.processIdentifier) {
            noteMatchResult(hit: false, owner: appOwnerName, title: "", missReason: "minimizedOrOtherSpace")
            return .hiddenOrObscured(reason: "minimizedOrOtherSpace")
        }

        noteMatchResult(hit: false, owner: appOwnerName, title: "", missReason: "windowClosed")
        return .closedOrNotRunning(reason: "windowClosed")
    }

    private func hasAnyMainWindowInAllSpaces(pid: pid_t) -> Bool {
        let allList = CGWindowListCopyWindowInfo(
            [.optionAll, .excludeDesktopElements],
            kCGNullWindowID
        ) as? [[String: Any]] ?? []
        for info in allList {
            guard let ownerPID = info[kCGWindowOwnerPID as String] as? Int32,
                  ownerPID == pid,
                  let layer = info[kCGWindowLayer as String] as? Int,
                  layer == 0,
                  let boundsDict = info[kCGWindowBounds as String] as? [String: Any],
                  let bounds = CGRect.rect(fromDict: boundsDict),
                  bounds.width >= Self.minMainWindowWidth,
                  bounds.height >= Self.minMainWindowHeight else { continue }
            return true
        }
        return false
    }

    private static func isTCCPromptOwner(_ ownerName: String) -> Bool {
        guard !ownerName.isEmpty else { return false }
        if tccPromptOwnerNames.contains(ownerName) { return true }
        return tccPromptOwnerNames.contains { ownerName.localizedCaseInsensitiveContains($0) }
    }

    /// CG 全局坐标（原点在主屏左上，Y 向下）→ AppKit 全局坐标（原点主屏左下，Y 向上）
    private static func cgToAppKit(_ rect: CGRect) -> CGRect {
        // 主屏（含菜单栏）的完整高度：primary frame origin 是 (0,0)
        let primaryMaxY = NSScreen.screens.first?.frame.maxY ?? 0
        return CGRect(
            x: rect.minX,
            y: primaryMaxY - rect.maxY,
            width: rect.width,
            height: rect.height
        )
    }

    // MARK: - 授权轮询

    /// 授权轮询：按目标权限各自判定（两者语义完全不同，不可混用）
    /// - `.screenRecording`：`CGPreflightScreenCaptureAccess()` 只查不弹；
    ///   但录屏授权需重启进程才生效，这里是免重启场景的兜底。
    /// - `.accessibility`：`AXIsProcessTrusted()` 只查不弹；用户把 Snapcut 拖进
    ///   辅助功能列表并打开开关的瞬间即变 true → 立刻收浮窗（无需重启）。
    private func pollPermission() {
        guard isShown else { return }
        let granted: Bool
        switch targetPermission {
        case .screenRecording:
            granted = CGPreflightScreenCaptureAccess()
        case .accessibility:
            granted = AXIsProcessTrusted()
        }
        if granted {
            Log.event(.permission, "dragOverlay.granted", ["target": targetPermission.rawValue])
            dismiss()
        }
    }
}

// MARK: - 小工具

private extension CGRect {
    var midPoint: CGPoint { CGPoint(x: midX, y: midY) }
    var area: CGFloat { width * height }

    static func rect(fromDict d: [String: Any]) -> CGRect? {
        guard let x = d["X"] as? CGFloat,
              let y = d["Y"] as? CGFloat,
              let w = d["Width"] as? CGFloat,
              let h = d["Height"] as? CGFloat else { return nil }
        return CGRect(x: x, y: y, width: w, height: h)
    }
}
