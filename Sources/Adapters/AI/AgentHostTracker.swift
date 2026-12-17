import AppKit
import Foundation

/// 事件驱动的活跃 Agent 宿主追踪器（0 轮询，监听系统激活与退出通知维护最近活跃栈）
@MainActor
final class AgentHostTracker {
    static let shared = AgentHostTracker()

    private static let maxStackEntries = 24

    private var activationStack: [ActiveAgentHost] = []
    nonisolated(unsafe) private var workspaceObservers: [NSObjectProtocol] = []

    init() {
        installWorkspaceObservers()
        if let frontmost = NSWorkspace.shared.frontmostApplication {
            recordActivation(for: frontmost, at: Date())
        }
    }

    deinit {
        let nc = NSWorkspace.shared.notificationCenter
        for observer in workspaceObservers {
            nc.removeObserver(observer)
        }
    }

    func activeHosts(settings: AIWorkflowSettings) -> [ActiveAgentHost] {
        let runningBundleIDs = Set(
            NSWorkspace.shared.runningApplications
                .filter { !isSelfApplication($0) }
                .compactMap(\.bundleIdentifier)
        )
        let rules = AgentHostRegistry.mergedRules(userOverrides: settings.hostOverrides)
        return AgentHostRegistry.activeHosts(
            activationStack: activationStack,
            runningBundleIDs: runningBundleIDs,
            rules: rules
        )
    }

    func preferredHost(pinnedBundleID: String?, settings: AIWorkflowSettings) -> ActiveAgentHost? {
        let runningBundleIDs = Set(
            NSWorkspace.shared.runningApplications
                .filter { !isSelfApplication($0) }
                .compactMap(\.bundleIdentifier)
        )
        let rules = AgentHostRegistry.mergedRules(userOverrides: settings.hostOverrides)
        return AgentHostRegistry.resolvePreferredHost(
            activationStack: activationStack,
            runningBundleIDs: runningBundleIDs,
            pinnedBundleID: pinnedBundleID,
            rules: rules
        )
    }

    /// 返回当前 `.regular` 激活策略且非自身的运行中应用列表（去重按名称升序）
    func runningCandidateApps() -> [(bundleIdentifier: String, displayName: String)] {
        var seenKeys = Set<String>()
        var candidates: [(bundleIdentifier: String, displayName: String)] = []

        for app in NSWorkspace.shared.runningApplications {
            guard app.activationPolicy == .regular,
                  !app.isTerminated,
                  !isSelfApplication(app),
                  let rawBundleID = app.bundleIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !rawBundleID.isEmpty else {
                continue
            }

            let key = rawBundleID.lowercased()
            guard seenKeys.insert(key).inserted else { continue }

            let rawName = app.localizedName?.trimmingCharacters(in: .whitespacesAndNewlines)
            let displayName = (rawName?.isEmpty == false) ? rawName! : rawBundleID
            candidates.append((bundleIdentifier: rawBundleID, displayName: displayName))
        }

        candidates.sort { lhs, rhs in
            let order = lhs.displayName.localizedStandardCompare(rhs.displayName)
            if order != .orderedSame {
                return order == .orderedAscending
            }
            return lhs.bundleIdentifier.lowercased() < rhs.bundleIdentifier.lowercased()
        }
        return candidates
    }

    /// 返回最近一次活跃的外部常规前台 App（排除 Snapcut 自身，且仍在运行）
    func mostRecentExternalApp() -> (bundleIdentifier: String, displayName: String)? {
        var runningRegularByKey: [String: NSRunningApplication] = [:]
        for app in NSWorkspace.shared.runningApplications {
            guard app.activationPolicy == .regular,
                  !app.isTerminated,
                  !isSelfApplication(app),
                  let rawBundleID = app.bundleIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !rawBundleID.isEmpty else {
                continue
            }
            let key = rawBundleID.lowercased()
            if runningRegularByKey[key] == nil {
                runningRegularByKey[key] = app
            }
        }

        func makeResult(for app: NSRunningApplication, fallbackName: String? = nil) -> (bundleIdentifier: String, displayName: String)? {
            guard let rawBundleID = app.bundleIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !rawBundleID.isEmpty else {
                return nil
            }
            let appName = app.localizedName?.trimmingCharacters(in: .whitespacesAndNewlines)
            let fallback = fallbackName?.trimmingCharacters(in: .whitespacesAndNewlines)
            let displayName = (appName?.isEmpty == false)
                ? appName!
                : ((fallback?.isEmpty == false) ? fallback! : rawBundleID)
            return (bundleIdentifier: rawBundleID, displayName: displayName)
        }

        for entry in activationStack {
            let key = entry.bundleIdentifier.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !key.isEmpty,
                  let runningApp = runningRegularByKey[key],
                  let result = makeResult(for: runningApp, fallbackName: entry.displayName) else {
                continue
            }
            return result
        }

        if let frontmost = NSWorkspace.shared.frontmostApplication,
           frontmost.activationPolicy == .regular,
           !frontmost.isTerminated,
           !isSelfApplication(frontmost),
           let result = makeResult(for: frontmost) {
            return result
        }

        return nil
    }

    // MARK: - 内部通知与栈维护

    private func installWorkspaceObservers() {
        let nc = NSWorkspace.shared.notificationCenter

        let activateObserver = nc.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            let pid = app?.processIdentifier
            let bundleID = app?.bundleIdentifier
            let localizedName = app?.localizedName
            MainActor.assumeIsolated {
                guard let self, let bundleID, let pid else { return }
                self.recordActivation(
                    bundleIdentifier: bundleID,
                    displayName: localizedName,
                    pid: pid,
                    at: Date()
                )
            }
        }

        let terminateObserver = nc.addObserver(
            forName: NSWorkspace.didTerminateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            let bundleID = app?.bundleIdentifier
            MainActor.assumeIsolated {
                guard let self, let bundleID else { return }
                self.removeTerminated(bundleIdentifier: bundleID)
            }
        }

        workspaceObservers = [activateObserver, terminateObserver]
    }

    private func recordActivation(for app: NSRunningApplication, at date: Date) {
        guard let bundleID = app.bundleIdentifier else { return }
        recordActivation(
            bundleIdentifier: bundleID,
            displayName: app.localizedName,
            pid: app.processIdentifier,
            at: date
        )
    }

    private func recordActivation(
        bundleIdentifier: String,
        displayName: String?,
        pid: pid_t,
        at date: Date
    ) {
        let trimmedID = bundleIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedID.isEmpty, !isSelfProcess(pid: pid, bundleIdentifier: trimmedID) else {
            return
        }

        let key = trimmedID.lowercased()
        activationStack.removeAll { $0.bundleIdentifier.lowercased() == key }

        let trimmedName = displayName?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedName = (trimmedName?.isEmpty == false) ? trimmedName! : trimmedID

        let entry = ActiveAgentHost(
            bundleIdentifier: trimmedID,
            displayName: resolvedName,
            mode: .guiImage,
            lastActivatedAt: date
        )
        activationStack.insert(entry, at: 0)

        if activationStack.count > Self.maxStackEntries {
            activationStack.removeLast(activationStack.count - Self.maxStackEntries)
        }
    }

    private func removeTerminated(bundleIdentifier: String) {
        let key = bundleIdentifier.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !key.isEmpty else { return }
        activationStack.removeAll { $0.bundleIdentifier.lowercased() == key }
    }

    private func isSelfApplication(_ app: NSRunningApplication) -> Bool {
        isSelfProcess(pid: app.processIdentifier, bundleIdentifier: app.bundleIdentifier)
    }

    private func isSelfProcess(pid: pid_t, bundleIdentifier: String?) -> Bool {
        if pid == ProcessInfo.processInfo.processIdentifier {
            return true
        }
        if let selfBundleID = Bundle.main.bundleIdentifier?.lowercased(),
           let candidate = bundleIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           candidate == selfBundleID {
            return true
        }
        return false
    }
}
