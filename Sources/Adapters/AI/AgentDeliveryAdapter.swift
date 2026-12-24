import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Agent 双协议投递适配器（GUI 贴图 / TUI 短路径 + 无宿主回落复制到剪贴板）
@MainActor
final class AgentDeliveryAdapter: AgentDelivering {
    private enum DeliveryPayload {
        case text(String)
        case artifacts([AIOptimizedImageArtifact])
    }

    private struct FocusedAXState {
        let role: String?
        let description: String?
        let isConfirmedEditable: Bool
        let isExplicitlyNonEditable: Bool

        static let unavailable = FocusedAXState(
            role: nil,
            description: nil,
            isConfirmedEditable: false,
            isExplicitlyNonEditable: false
        )
    }

    private struct AutoFocusResult {
        let attempted: Bool
        let focused: Bool
        let candidateCount: Int

        static let skipped = AutoFocusResult(attempted: false, focused: false, candidateCount: 0)
    }

    @MainActor
    private final class DeliveryPasteboardProbe: NSObject, NSPasteboardItemDataProvider {
        enum Payload {
            case text(String)
            case singleImage(AIOptimizedImageArtifact)
            case fileURLs([ObjectIdentifier: Data])
        }

        private let payload: Payload
        private var isArmed = false
        private var targetPID: pid_t?
        private var targetBundleKey: String?
        private(set) var wasReadAtAll = false
        private(set) var wasConsumedByTarget = false
        private var waiters: [UUID: CheckedContinuation<Bool, Never>] = [:]
        var onFinished: ((DeliveryPasteboardProbe) -> Void)?

        init(payload: Payload) {
            self.payload = payload
            super.init()
        }

        func arm(targetPID: pid_t?, targetBundleID: String) {
            isArmed = true
            self.targetPID = targetPID
            let key = targetBundleID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            self.targetBundleKey = key.isEmpty ? nil : key
        }

        func waitForConsumption(timeoutMs: Int) async -> Bool {
            if wasConsumedByTarget {
                return true
            }
            let waiterID = UUID()
            let timeoutTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(timeoutMs))
                guard !Task.isCancelled else { return }
                self?.resolveWaiter(id: waiterID, result: false)
            }
            let result = await withCheckedContinuation { continuation in
                if wasConsumedByTarget {
                    continuation.resume(returning: true)
                } else {
                    waiters[waiterID] = continuation
                }
            }
            timeoutTask.cancel()
            return result
        }

        private func resolveWaiter(id: UUID, result: Bool) {
            guard let continuation = waiters.removeValue(forKey: id) else { return }
            continuation.resume(returning: result)
        }

        private func resolveAllWaiters(with result: Bool) {
            guard !waiters.isEmpty else { return }
            let pending = Array(waiters.values)
            waiters.removeAll()
            for continuation in pending {
                continuation.resume(returning: result)
            }
        }

        nonisolated func pasteboard(
            _ pasteboard: NSPasteboard?,
            item: NSPasteboardItem,
            provideDataForType type: NSPasteboard.PasteboardType
        ) {
            let itemID = ObjectIdentifier(item)
            let data: Data? = MainActor.assumeIsolated {
                let resolved: Data?
                switch payload {
                case .text(let text):
                    resolved = (type == .string) ? text.data(using: .utf8) : nil
                case .singleImage(let artifact):
                    switch type {
                    case ClipboardWriter.jpegPasteboardType:
                        resolved = artifact.isPNG ? nil : artifact.encodedData
                    case .png:
                        resolved = artifact.isPNG
                            ? artifact.encodedData
                            : AgentDeliveryAdapter.encodePNGFallback(from: artifact.image)
                    case .tiff:
                        resolved = ClipboardWriter.synthesizeTIFFData(
                            fromImageData: artifact.encodedData,
                            outputScale: 1
                        )
                    default:
                        resolved = nil
                    }
                case .fileURLs(let mapping):
                    resolved = (type == .fileURL) ? mapping[itemID] : nil
                }

                let frontApp = NSWorkspace.shared.frontmostApplication
                let frontPID = frontApp?.processIdentifier
                let ownPID = ProcessInfo.processInfo.processIdentifier
                if frontPID != ownPID {
                    wasReadAtAll = true
                    if isArmed {
                        let pidMatches = (targetPID == nil || frontPID == targetPID)
                        let bundleMatches = targetBundleKey != nil
                            && frontApp?.bundleIdentifier?.lowercased() == targetBundleKey
                        if pidMatches || bundleMatches {
                            wasConsumedByTarget = true
                            resolveAllWaiters(with: true)
                        }
                    }
                }
                return resolved
            }

            if let data {
                item.setData(data, forType: type)
            }
        }

        nonisolated func pasteboardFinishedWithDataProvider(_ pasteboard: NSPasteboard) {
            MainActor.assumeIsolated {
                resolveAllWaiters(with: wasConsumedByTarget)
                onFinished?(self)
                onFinished = nil
            }
        }
    }

    private let tracker: AgentHostTracker
    private var pendingRestoreTask: Task<Void, Never>?
    private var activeOriginalSnapshot: ClipboardWriter.PasteboardSnapshot?
    private var activeDeliveryProbe: DeliveryPasteboardProbe?

    init(tracker: AgentHostTracker = .shared) {
        self.tracker = tracker
    }

    func activeHosts(settings: AIWorkflowSettings) -> [ActiveAgentHost] {
        tracker.activeHosts(settings: settings)
    }

    func preferredHost(pinnedBundleID: String?, settings: AIWorkflowSettings) -> ActiveAgentHost? {
        tracker.preferredHost(pinnedBundleID: pinnedBundleID, settings: settings)
    }

    func deliver(
        artifacts: [AIOptimizedImageArtifact],
        supplementaryText: String?,
        pinnedBundleID: String?,
        settings: AIWorkflowSettings
    ) async -> AgentDeliveryOutcome {
        guard let primary = artifacts.first else {
            return AgentDeliveryOutcome(
                status: .fallbackCopiedOnly,
                targetHostName: nil,
                targetMode: nil,
                byteCount: 0,
                estimatedTokens: 0,
                shortPath: ""
            )
        }

        let totalBytes = artifacts.reduce(0) { $0 + $1.byteCount }
        let totalTokens = artifacts.reduce(0) { $0 + $1.estimatedTokens }
        let primaryPath = primary.fileURL.path
        let trimmedSupplementary = supplementaryText?.trimmingCharacters(in: .whitespacesAndNewlines)
        let nonEmptySupplementary = (trimmedSupplementary?.isEmpty == false) ? trimmedSupplementary : nil

        guard let target = tracker.preferredHost(pinnedBundleID: pinnedBundleID, settings: settings) else {
            cancelPendingRestore()
            _ = writeEagerArtifactsToPasteboard(artifacts, transient: false)
            let outcome = AgentDeliveryOutcome(
                status: .fallbackCopiedOnly,
                targetHostName: nil,
                targetMode: nil,
                byteCount: totalBytes,
                estimatedTokens: totalTokens,
                shortPath: primaryPath
            )
            logDelivery(outcome: outcome, bundleID: nil, artifactCount: artifacts.count)
            return outcome
        }

        let willAutoPaste = settings.autoPasteAfterActivate && AXIsProcessTrusted()
        let shouldPreserveClipboard = willAutoPaste && settings.preserveClipboardAfterAutoPaste
        if shouldPreserveClipboard {
            if pendingRestoreTask != nil {
                // 连续投递时先暂停旧的还原定时器，保留 activeOriginalSnapshot 避免激活期间误覆盖剪贴板
                pendingRestoreTask?.cancel()
                pendingRestoreTask = nil
            }
        } else {
            cancelPendingRestore()
        }

        let deliveryPayload: DeliveryPayload
        let postPasteText: String?
        switch target.mode {
        case .tuiFilePath:
            var text = settings.tuiPathTemplate.format(paths: artifacts.map(\.fileURL.path))
            if let extra = nonEmptySupplementary {
                text += "\n" + extra + "\n"
            }
            deliveryPayload = .text(text)
            postPasteText = nil
        case .guiImage:
            deliveryPayload = .artifacts(artifacts)
            postPasteText = nonEmptySupplementary
        }

        var status: AgentDeliveryOutcome.Status
        var consumed: Bool?
        var retries = 0
        var pasteMethod = "none"
        var readBeforePaste = false
        var focusedState = FocusedAXState.unavailable
        var autoFocusResult = AutoFocusResult.skipped

        if willAutoPaste {
            let (activated, targetPID) = await activateAndWaitForFrontmost(bundleIdentifier: target.bundleIdentifier)
            if !activated {
                _ = writeEagerToPasteboard(deliveryPayload, transient: false)
                clearPreservedSnapshot()
                status = .copiedAndActivated
            } else {
                // 对 GUI 宿主（Antigravity/Cursor/Claude 等）：
                // 用户截屏前通常刚滚动聊天记录、点过按钮或从其他 App 切回，光标自然不在输入框。
                // 当焦点未落在输入区时，优先通过 AX 在当前窗口自动定位并聚焦聊天输入框（零鼠标劫持）；
                // 仅当当前页确实找不到可用输入框且焦点明确位于非编辑区时，才诚实回退剪贴板。
                if target.mode == .guiImage {
                    focusedState = Self.focusedAXState(pid: targetPID)
                    if !focusedState.isConfirmedEditable {
                        autoFocusResult = await Self.tryAutoFocusChatInput(pid: targetPID)
                        focusedState = Self.focusedAXState(pid: targetPID)
                        if !focusedState.isConfirmedEditable && focusedState.isExplicitlyNonEditable {
                            try? await Task.sleep(for: .milliseconds(100))
                            focusedState = Self.focusedAXState(pid: targetPID)
                            if !focusedState.isConfirmedEditable {
                                let retryFocus = await Self.tryAutoFocusChatInput(pid: targetPID)
                                autoFocusResult = AutoFocusResult(
                                    attempted: true,
                                    focused: autoFocusResult.focused || retryFocus.focused,
                                    candidateCount: max(autoFocusResult.candidateCount, retryFocus.candidateCount)
                                )
                                focusedState = Self.focusedAXState(pid: targetPID)
                            }
                        }
                    }
                } else {
                    focusedState = Self.focusedAXState(pid: targetPID)
                }

                if target.mode == .guiImage && focusedState.isExplicitlyNonEditable {
                    clearPreservedSnapshot()
                    _ = writeEagerToPasteboard(deliveryPayload, transient: false)
                    status = .activatedPasteUnconfirmed
                } else {
                    let originalSnapshot = acquireOriginalSnapshotIfNeeded(shouldPreserveClipboard: shouldPreserveClipboard)
                    if let probe = writeProbeToPasteboard(deliveryPayload, transient: shouldPreserveClipboard) {
                        var expectedChangeCount = NSPasteboard.general.changeCount
                        // 留 40ms 观察窗口检出是否被本地后台剪贴板监听（如 DLP/第三方管理器）提前抽干
                        try? await Task.sleep(for: .milliseconds(40))
                        readBeforePaste = probe.wasReadAtAll
                        probe.arm(targetPID: targetPID, targetBundleID: target.bundleIdentifier)

                        let primaryResult = await dispatchPasteToTarget(pid: targetPID, preferAXMenu: true)
                        pasteMethod = primaryResult.method
                        if !primaryResult.dispatched {
                            _ = writeEagerToPasteboard(deliveryPayload, transient: false)
                            clearPreservedSnapshot()
                            status = .copiedAndActivated
                        } else if readBeforePaste {
                            // 后台进程已提前读走惰性载荷（pboard 已缓存），不误清用户剪贴板，按确认送出处理
                            if let extraText = postPasteText {
                                try? await Task.sleep(for: .milliseconds(180))
                                _ = writeEagerTextToPasteboard(extraText, transient: false)
                                _ = await dispatchPasteToTarget(pid: targetPID, preferAXMenu: true)
                            }
                            clearPreservedSnapshot()
                            consumed = true
                            status = .pastedToHost
                        } else {
                            var pasteConsumed = await probe.waitForConsumption(timeoutMs: 280)
                            if !pasteConsumed && !probe.wasReadAtAll
                                && NSWorkspace.shared.frontmostApplication?.processIdentifier == targetPID {
                                retries = 1
                                try? await Task.sleep(for: .milliseconds(45))
                                // 首次用 AX 菜单未触发消费时，重试改走 CGEvent ⌘V（两者互补，且因未读过绝不双贴）
                                let retryPreferAX = (pasteMethod != "axMenu")
                                let retryResult = await dispatchPasteToTarget(pid: targetPID, preferAXMenu: retryPreferAX)
                                if retryResult.dispatched {
                                    pasteMethod += "->" + retryResult.method
                                    pasteConsumed = await probe.waitForConsumption(timeoutMs: 280)
                                }
                            }
                            consumed = pasteConsumed

                            if pasteConsumed {
                                if let extraText = postPasteText {
                                    try? await Task.sleep(for: .milliseconds(180))
                                    _ = writeEagerTextToPasteboard(extraText, transient: shouldPreserveClipboard)
                                    expectedChangeCount = NSPasteboard.general.changeCount
                                    _ = await dispatchPasteToTarget(pid: targetPID, preferAXMenu: true)
                                }
                                status = .pastedToHost
                                // 仅当确认聚焦可编辑区（或 TUI）且未被后台抢读时，1200ms 后还原原剪贴板；
                                // 无法确认输入区焦点时保留载荷在剪贴板兜底，杜绝丢图。
                                let safeToRestoreClipboard = (target.mode == .tuiFilePath) || focusedState.isConfirmedEditable
                                if safeToRestoreClipboard, let originalSnapshot {
                                    scheduleClipboardRestore(
                                        snapshot: originalSnapshot,
                                        expectedChangeCount: expectedChangeCount
                                    )
                                } else {
                                    clearPreservedSnapshot()
                                }
                            } else {
                                clearPreservedSnapshot()
                                _ = writeEagerToPasteboard(deliveryPayload, transient: false)
                                focusedState = Self.focusedAXState(pid: targetPID)
                                status = .activatedPasteUnconfirmed
                            }
                        }
                    } else {
                        _ = writeEagerToPasteboard(deliveryPayload, transient: false)
                        clearPreservedSnapshot()
                        status = .copiedAndActivated
                    }
                }
            }
        } else {
            _ = writeEagerToPasteboard(deliveryPayload, transient: false)
            _ = await activateAndWaitForFrontmost(bundleIdentifier: target.bundleIdentifier)
            clearPreservedSnapshot()
            status = .copiedAndActivated
        }

        let outcome = AgentDeliveryOutcome(
            status: status,
            targetHostName: target.displayName,
            targetBundleID: target.bundleIdentifier,
            targetMode: target.mode,
            byteCount: totalBytes,
            estimatedTokens: totalTokens,
            shortPath: primaryPath
        )
        logDelivery(
            outcome: outcome,
            bundleID: target.bundleIdentifier,
            artifactCount: artifacts.count,
            consumed: consumed,
            readBeforePaste: readBeforePaste,
            pasteMethod: pasteMethod,
            retries: retries,
            focusedState: focusedState,
            autoFocusResult: autoFocusResult
        )
        return outcome
    }

    // MARK: - 剪贴板快照还原与惰性探针写入

    private func acquireOriginalSnapshotIfNeeded(
        shouldPreserveClipboard: Bool
    ) -> ClipboardWriter.PasteboardSnapshot? {
        guard shouldPreserveClipboard else {
            cancelPendingRestore()
            return nil
        }
        if let existing = activeOriginalSnapshot {
            return existing
        }
        let captured = ClipboardWriter.captureSnapshot()
        activeOriginalSnapshot = captured
        return captured
    }

    private func cancelPendingRestore() {
        pendingRestoreTask?.cancel()
        pendingRestoreTask = nil
        activeOriginalSnapshot = nil
    }

    private func clearPreservedSnapshot() {
        pendingRestoreTask?.cancel()
        pendingRestoreTask = nil
        activeOriginalSnapshot = nil
    }

    private func scheduleClipboardRestore(
        snapshot: ClipboardWriter.PasteboardSnapshot,
        expectedChangeCount: Int
    ) {
        pendingRestoreTask?.cancel()
        pendingRestoreTask = Task { @MainActor [weak self] in
            // 留足 1200ms 给 Electron / Chromium / 终端窗口异步解码刚读取的剪贴板载荷后再还原原剪贴板
            try? await Task.sleep(for: .milliseconds(1200))
            guard !Task.isCancelled, let self else { return }
            defer {
                self.pendingRestoreTask = nil
                self.activeOriginalSnapshot = nil
            }
            guard NSPasteboard.general.changeCount == expectedChangeCount else {
                Log.event(.export, "ai.deliver.clipboardRestoreSkipped", ["reason": "changed"])
                return
            }
            ClipboardWriter.restoreSnapshot(snapshot)
            Log.event(.export, "ai.deliver.clipboardRestored", ["items": "\(snapshot.items.count)"])
        }
    }

    private func writeProbeToPasteboard(
        _ payload: DeliveryPayload,
        transient: Bool
    ) -> DeliveryPasteboardProbe? {
        ClipboardWriter.invalidateTargetAwareSession()

        let probe: DeliveryPasteboardProbe
        let items: [NSPasteboardItem]

        switch payload {
        case .text(let text):
            probe = DeliveryPasteboardProbe(payload: .text(text))
            let item = NSPasteboardItem()
            item.setDataProvider(probe, forTypes: [.string])
            items = [item]

        case .artifacts(let artifacts):
            guard let first = artifacts.first else { return nil }
            if artifacts.count == 1 {
                probe = DeliveryPasteboardProbe(payload: .singleImage(first))
                let item = NSPasteboardItem()
                let offeredTypes: [NSPasteboard.PasteboardType] = first.isPNG
                    ? [.png, .tiff]
                    : [ClipboardWriter.jpegPasteboardType, .png, .tiff]
                item.setDataProvider(probe, forTypes: offeredTypes)
                items = [item]
            } else {
                var mapping: [ObjectIdentifier: Data] = [:]
                var urlItems: [NSPasteboardItem] = []
                urlItems.reserveCapacity(artifacts.count)
                for artifact in artifacts {
                    let item = NSPasteboardItem()
                    mapping[ObjectIdentifier(item)] = artifact.fileURL.dataRepresentation
                    urlItems.append(item)
                }
                probe = DeliveryPasteboardProbe(payload: .fileURLs(mapping))
                for item in urlItems {
                    item.setDataProvider(probe, forTypes: [.fileURL])
                }
                items = urlItems
            }
        }

        guard let firstItem = items.first else { return nil }
        firstItem.setData(Data([1]), forType: ClipboardWriter.ownWriteMarkerType)
        if transient {
            firstItem.setData(Data(), forType: ClipboardWriter.transientMarkerType)
            firstItem.setData(Data(), forType: ClipboardWriter.autoGeneratedMarkerType)
        }

        activeDeliveryProbe = probe
        probe.onFinished = { [weak self] finishedProbe in
            if self?.activeDeliveryProbe === finishedProbe {
                self?.activeDeliveryProbe = nil
            }
        }

        let pasteboard = NSPasteboard.general
        // 使用 .currentHostOnly 阻断通用剪贴板（sharingd）立即抢读惰性提供者，避免误判目标已粘贴
        pasteboard.prepareForNewContents(with: .currentHostOnly)
        let wrote = pasteboard.writeObjects(items)
        if wrote {
            ClipboardWriter.markOwnWrite()
            return probe
        } else {
            if activeDeliveryProbe === probe {
                activeDeliveryProbe = nil
            }
            return nil
        }
    }

    @discardableResult
    private func writeEagerToPasteboard(_ payload: DeliveryPayload, transient: Bool) -> Bool {
        switch payload {
        case .text(let text):
            return writeEagerTextToPasteboard(text, transient: transient)
        case .artifacts(let artifacts):
            return writeEagerArtifactsToPasteboard(artifacts, transient: transient)
        }
    }

    @discardableResult
    private func writeEagerTextToPasteboard(_ text: String, transient: Bool) -> Bool {
        ClipboardWriter.writeText(text, transient: transient)
    }

    @discardableResult
    private func writeEagerArtifactsToPasteboard(
        _ artifacts: [AIOptimizedImageArtifact],
        transient: Bool
    ) -> Bool {
        guard let first = artifacts.first else { return false }
        ClipboardWriter.invalidateTargetAwareSession()
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()

        var wrote = false
        if artifacts.count == 1 {
            if first.isPNG {
                wrote = pasteboard.setData(first.encodedData, forType: .png)
            } else {
                let jpegType = ClipboardWriter.jpegPasteboardType
                let wroteJPEG = pasteboard.setData(first.encodedData, forType: jpegType)
                let wrotePNG: Bool
                if let pngData = Self.encodePNGFallback(from: first.image) {
                    wrotePNG = pasteboard.setData(pngData, forType: .png)
                } else {
                    wrotePNG = false
                }
                wrote = wrotePNG || wroteJPEG
            }
        } else {
            let fileURLs = artifacts.map { $0.fileURL as NSURL }
            wrote = pasteboard.writeObjects(fileURLs)
        }

        if wrote {
            _ = pasteboard.setData(Data([1]), forType: ClipboardWriter.ownWriteMarkerType)
            if transient {
                _ = pasteboard.setData(Data(), forType: ClipboardWriter.transientMarkerType)
                _ = pasteboard.setData(Data(), forType: ClipboardWriter.autoGeneratedMarkerType)
            }
            ClipboardWriter.markOwnWrite()
        }
        return wrote
    }

    // MARK: - 宿主激活、粘贴派发与聚焦元素诊断

    private func dispatchPasteToTarget(
        pid: pid_t?,
        preferAXMenu: Bool
    ) async -> (dispatched: Bool, method: String) {
        if preferAXMenu, Self.triggerAXMenuPaste(pid: pid) {
            return (true, "axMenu")
        }
        let posted = await ClipboardWriter.simulateCommandVPasteIfTrustedAsync()
        return (posted, posted ? "cgEvent" : "none")
    }

    /// 优先直接触发目标应用菜单栏中的 `Edit -> Paste`（`AXPress`）：
    /// 100% 绕开微信输入法/搜狗输入法拦截、物理 ⌘/↩ 松键竞态与 CGEvent 修饰键丢失问题。
    private static func triggerAXMenuPaste(pid: pid_t?) -> Bool {
        guard let pid, AXIsProcessTrusted() else { return false }
        let axApp = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(axApp, 0.12)
        var menuBarRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(axApp, kAXMenuBarAttribute as CFString, &menuBarRef) == .success,
              let menuBarRef,
              CFGetTypeID(menuBarRef) == AXUIElementGetTypeID() else {
            return false
        }
        let menuBar = menuBarRef as! AXUIElement
        AXUIElementSetMessagingTimeout(menuBar, 0.12)
        var topItemsRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(menuBar, kAXChildrenAttribute as CFString, &topItemsRef) == .success,
              let topItems = topItemsRef as? [AXUIElement] else {
            return false
        }

        // 先扫 Edit / 编辑 菜单，未命中再扫其他一级菜单（最多前 8 项，耗时 <5ms）
        let prioritized = topItems.prefix(8).sorted { lhs, rhs in
            let lt = Self.axStringAttribute(lhs, kAXTitleAttribute as CFString)?.lowercased() ?? ""
            let rt = Self.axStringAttribute(rhs, kAXTitleAttribute as CFString)?.lowercased() ?? ""
            let lIsEdit = (lt == "edit" || lt == "编辑")
            let rIsEdit = (rt == "edit" || rt == "编辑")
            if lIsEdit != rIsEdit { return lIsEdit }
            return false
        }

        for topItem in prioritized {
            var subMenusRef: CFTypeRef?
            guard AXUIElementCopyAttributeValue(topItem, kAXChildrenAttribute as CFString, &subMenusRef) == .success,
                  let subMenu = (subMenusRef as? [AXUIElement])?.first else {
                continue
            }
            var itemsRef: CFTypeRef?
            guard AXUIElementCopyAttributeValue(subMenu, kAXChildrenAttribute as CFString, &itemsRef) == .success,
                  let menuItems = itemsRef as? [AXUIElement] else {
                continue
            }
            for menuItem in menuItems {
                guard let cmdChar = Self.axStringAttribute(menuItem, kAXMenuItemCmdCharAttribute as CFString),
                      cmdChar.uppercased() == "V" else {
                    continue
                }
                var modsRef: CFTypeRef?
                AXUIElementCopyAttributeValue(menuItem, kAXMenuItemCmdModifiersAttribute as CFString, &modsRef)
                let cmdMods = (modsRef as? Int) ?? 0
                guard cmdMods == 0 else { continue }

                var enabledRef: CFTypeRef?
                AXUIElementCopyAttributeValue(menuItem, kAXEnabledAttribute as CFString, &enabledRef)
                if let enabled = enabledRef as? Bool, !enabled {
                    continue
                }
                let err = AXUIElementPerformAction(menuItem, kAXPressAction as CFString)
                if err == .success {
                    return true
                }
            }
        }
        return false
    }

    private static func axStringAttribute(_ element: AXUIElement, _ attr: CFString) -> String? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attr, &ref) == .success,
              let str = ref as? String,
              !str.isEmpty else {
            return nil
        }
        return str
    }

    private static let editableAXRoles: Set<String> = [
        "AXTextArea",
        "AXTextField",
        "AXComboBox",
        "AXSearchField",
    ]

    private static let nonEditableAXRoles: Set<String> = [
        "AXWindow",
        "AXWebArea",
        "AXGroup",
        "AXScrollArea",
        "AXButton",
        "AXStaticText",
        "AXToolbar",
        "AXList",
        "AXOutline",
        "AXTable",
        "AXSplitGroup",
        "AXTabGroup",
        "AXMenu",
        "AXMenuBar",
        "AXImage",
        "AXLink",
        "AXCheckBox",
        "AXRadioButton",
    ]

    private static func focusedAXState(pid: pid_t?) -> FocusedAXState {
        guard let pid, AXIsProcessTrusted() else { return .unavailable }
        let axApp = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(axApp, 0.08)
        var focusedRef: CFTypeRef?
        let focusErr = AXUIElementCopyAttributeValue(
            axApp,
            kAXFocusedUIElementAttribute as CFString,
            &focusedRef
        )
        guard focusErr == .success,
              let focusedRef,
              CFGetTypeID(focusedRef) == AXUIElementGetTypeID() else {
            return .unavailable
        }
        let focusedElement = focusedRef as! AXUIElement
        AXUIElementSetMessagingTimeout(focusedElement, 0.08)
        let role = Self.axStringAttribute(focusedElement, kAXRoleAttribute as CFString)
        let desc = Self.axStringAttribute(focusedElement, kAXDescriptionAttribute as CFString)
            ?? Self.axStringAttribute(focusedElement, kAXTitleAttribute as CFString)

        var editableAttr: CFTypeRef?
        let hasEditableTrue: Bool = {
            guard AXUIElementCopyAttributeValue(focusedElement, "AXEditable" as CFString, &editableAttr) == .success,
                  let flag = editableAttr as? Bool else {
                return false
            }
            return flag
        }()

        let isConfirmedEditable = hasEditableTrue || (role.map { Self.editableAXRoles.contains($0) } ?? false)
        let isExplicitlyNonEditable = !isConfirmedEditable && (role.map { Self.nonEditableAXRoles.contains($0) } ?? false)
        return FocusedAXState(
            role: role,
            description: desc,
            isConfirmedEditable: isConfirmedEditable,
            isExplicitlyNonEditable: isExplicitlyNonEditable
        )
    }

    private static func axFrame(of element: AXUIElement) -> CGRect {
        var posRef: CFTypeRef?
        var sizeRef: CFTypeRef?
        var pos = CGPoint.zero
        var size = CGSize.zero
        if AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &posRef) == .success,
           let posRef,
           CFGetTypeID(posRef) == AXValueGetTypeID() {
            AXValueGetValue(posRef as! AXValue, .cgPoint, &pos)
        }
        if AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &sizeRef) == .success,
           let sizeRef,
           CFGetTypeID(sizeRef) == AXValueGetTypeID() {
            AXValueGetValue(sizeRef as! AXValue, .cgSize, &size)
        }
        return CGRect(origin: pos, size: size)
    }

    private static func axBoolAttribute(_ element: AXUIElement, _ attr: CFString) -> Bool? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attr, &ref) == .success else { return nil }
        return ref as? Bool
    }

    private static func axIsSettable(_ element: AXUIElement, _ attr: CFString) -> Bool {
        var flag: DarwinBoolean = false
        guard AXUIElementIsAttributeSettable(element, attr, &flag) == .success else { return false }
        return flag.boolValue
    }

    private static func axSupportsAction(_ element: AXUIElement, _ action: CFString) -> Bool {
        var actionsRef: CFArray?
        guard AXUIElementCopyActionNames(element, &actionsRef) == .success,
              let actions = actionsRef as? [String] else {
            return false
        }
        return actions.contains(action as String)
    }

    /// 自动在当前聚焦/主窗口内定位对话输入框并通过 AX 直接置焦（不移动鼠标、不模拟点击）：
    /// - 浅层 BFS 仅遍历到 `AXWebArea` 壳层即停（~15 节点），绝不手工深搜整个 DOM；
    /// - 对每个 `AXWebArea` 调 Chromium/WebKit 原生 `AXUIElementsForSearchPredicate(AXTextFieldSearchKey)`（~1–2ms）；
    /// - 候选经纯 Core `AgentChatInputSelector` 过滤搜索框/代码编辑区后，对首选输入框写入 `kAXFocusedAttribute = true`（必要时回退 `AXPress`）。
    private static func tryAutoFocusChatInput(pid: pid_t?) async -> AutoFocusResult {
        guard let pid, AXIsProcessTrusted() else { return .skipped }

        let axApp = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(axApp, 0.12)

        var windowRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(axApp, kAXFocusedWindowAttribute as CFString, &windowRef) != .success
            || windowRef == nil {
            _ = AXUIElementCopyAttributeValue(axApp, kAXMainWindowAttribute as CFString, &windowRef)
        }
        guard let windowRef, CFGetTypeID(windowRef) == AXUIElementGetTypeID() else {
            return AutoFocusResult(attempted: true, focused: false, candidateCount: 0)
        }
        let window = windowRef as! AXUIElement
        AXUIElementSetMessagingTimeout(window, 0.12)
        let windowFrame = Self.axFrame(of: window)

        var queue: [(AXUIElement, Int)] = [(window, 0)]
        var visited = 0
        let maxNodes = 140
        let maxDepth = 16
        var webAreas: [AXUIElement] = []
        var candidateElements: [AXUIElement] = []

        while !queue.isEmpty && visited < maxNodes {
            let (el, depth) = queue.removeFirst()
            visited += 1
            let role = Self.axStringAttribute(el, kAXRoleAttribute as CFString) ?? ""
            if role == "AXWebArea" {
                webAreas.append(el)
                continue
            }
            if role == "AXTextArea" || role == "AXTextField" || role == "AXComboBox" {
                candidateElements.append(el)
            }
            if depth < maxDepth {
                var childrenRef: CFTypeRef?
                if AXUIElementCopyAttributeValue(el, kAXChildrenAttribute as CFString, &childrenRef) == .success,
                   let children = childrenRef as? [AXUIElement] {
                    for child in children {
                        if queue.count + visited >= maxNodes * 2 { break }
                        queue.append((child, depth + 1))
                    }
                }
            }
        }

        let searchPredicate: [String: Any] = [
            "AXDirection": "AXDirectionNext",
            "AXImmediateDescendantsOnly": false,
            "AXResultsLimit": 24,
            "AXSearchKey": "AXTextFieldSearchKey",
        ]
        for webArea in webAreas {
            AXUIElementSetMessagingTimeout(webArea, 0.12)
            var resultRef: CFTypeRef?
            let err = AXUIElementCopyParameterizedAttributeValue(
                webArea,
                "AXUIElementsForSearchPredicate" as CFString,
                searchPredicate as CFDictionary,
                &resultRef
            )
            if err == .success, let found = resultRef as? [AXUIElement] {
                candidateElements.append(contentsOf: found)
            }
        }

        guard !candidateElements.isEmpty else {
            return AutoFocusResult(attempted: true, focused: false, candidateCount: 0)
        }

        let candidates: [AgentChatInputCandidate] = candidateElements.map { el in
            AXUIElementSetMessagingTimeout(el, 0.08)
            let role = Self.axStringAttribute(el, kAXRoleAttribute as CFString) ?? ""
            let subrole = Self.axStringAttribute(el, kAXSubroleAttribute as CFString) ?? ""
            let parts = [
                Self.axStringAttribute(el, kAXDescriptionAttribute as CFString),
                Self.axStringAttribute(el, "AXPlaceholderValue" as CFString),
                Self.axStringAttribute(el, kAXTitleAttribute as CFString),
            ].compactMap { $0 }
            let label = parts.joined(separator: " ")
            let frame = Self.axFrame(of: el)
            let enabled = Self.axBoolAttribute(el, kAXEnabledAttribute as CFString) ?? true
            let focusSettable = Self.axIsSettable(el, kAXFocusedAttribute as CFString)
            let supportsPress = Self.axSupportsAction(el, kAXPressAction as CFString)
            return AgentChatInputCandidate(
                role: role,
                subrole: subrole,
                label: label,
                frame: frame,
                isEnabled: enabled,
                isFocusSettable: focusSettable,
                supportsPress: supportsPress
            )
        }

        let effectiveWindowFrame = (windowFrame.width > 0 && windowFrame.height > 0) ? windowFrame : nil
        guard let bestIndex = AgentChatInputSelector.selectBestIndex(
            in: candidates,
            windowFrame: effectiveWindowFrame
        ) else {
            return AutoFocusResult(attempted: true, focused: false, candidateCount: candidates.count)
        }

        let bestElement = candidateElements[bestIndex]
        let bestCandidate = candidates[bestIndex]

        if bestCandidate.isFocusSettable {
            _ = AXUIElementSetAttributeValue(bestElement, kAXFocusedAttribute as CFString, kCFBooleanTrue)
            try? await Task.sleep(for: .milliseconds(45))
            if Self.focusedAXState(pid: pid).isConfirmedEditable {
                return AutoFocusResult(attempted: true, focused: true, candidateCount: candidates.count)
            }
        }

        if bestCandidate.supportsPress {
            _ = AXUIElementPerformAction(bestElement, kAXPressAction as CFString)
            try? await Task.sleep(for: .milliseconds(55))
            if Self.focusedAXState(pid: pid).isConfirmedEditable {
                return AutoFocusResult(attempted: true, focused: true, candidateCount: candidates.count)
            }
        }

        return AutoFocusResult(attempted: true, focused: false, candidateCount: candidates.count)
    }

    private func activateAndWaitForFrontmost(bundleIdentifier: String) async -> (activated: Bool, pid: pid_t?) {
        let key = bundleIdentifier.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !key.isEmpty else { return (false, nil) }

        let running = NSWorkspace.shared.runningApplications
        guard let app = running.first(where: {
            !$0.isTerminated && $0.activationPolicy == .regular && $0.bundleIdentifier?.lowercased() == key
        }) ?? running.first(where: {
            !$0.isTerminated && $0.bundleIdentifier?.lowercased() == key
        }) else {
            return (false, nil)
        }

        let targetPID = app.processIdentifier
        let wasAlreadyFrontmost = (NSWorkspace.shared.frontmostApplication?.processIdentifier == targetPID)

        if app.isHidden {
            app.unhide()
        }

        let triggerActivation: @MainActor () -> Void = {
            if NSApp.isActive {
                NSApp.yieldActivation(to: app)
            }
            _ = app.activate()
        }

        let settleFrontmost: @MainActor () async -> (activated: Bool, pid: pid_t?) = {
            let settleMs = wasAlreadyFrontmost ? 80 : 180
            try? await Task.sleep(for: .milliseconds(settleMs))
            await ClipboardWriter.waitForReturnKeyReleaseIfNeeded(maxWaitMs: 160)
            return (true, targetPID)
        }

        triggerActivation()
        for attempt in 0..<28 {
            if NSWorkspace.shared.frontmostApplication?.processIdentifier == targetPID {
                return await settleFrontmost()
            }
            if attempt == 10 {
                triggerActivation()
            }
            try? await Task.sleep(for: .milliseconds(20))
        }

        if NSWorkspace.shared.frontmostApplication?.processIdentifier == targetPID {
            return await settleFrontmost()
        }

        Log.error(.export, "ai.deliver.activateTimeout", ["bundle": bundleIdentifier])
        return (false, targetPID)
    }

    private static func encodePNGFallback(from image: CGImage) -> Data? {
        guard let mutableData = CFDataCreateMutable(kCFAllocatorDefault, 0),
              let destination = CGImageDestinationCreateWithData(
                  mutableData,
                  UTType.png.identifier as CFString,
                  1,
                  nil
              ) else {
            return nil
        }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else {
            return nil
        }
        return mutableData as Data
    }

    private func logDelivery(
        outcome: AgentDeliveryOutcome,
        bundleID: String?,
        artifactCount: Int,
        consumed: Bool? = nil,
        readBeforePaste: Bool = false,
        pasteMethod: String = "none",
        retries: Int = 0,
        focusedState: FocusedAXState = .unavailable,
        autoFocusResult: AutoFocusResult = .skipped
    ) {
        let statusName: String
        switch outcome.status {
        case .pastedToHost: statusName = "pastedToHost"
        case .activatedPasteUnconfirmed: statusName = "activatedPasteUnconfirmed"
        case .copiedAndActivated: statusName = "copiedAndActivated"
        case .fallbackCopiedOnly: statusName = "fallbackCopiedOnly"
        }

        let autoFocusLabel: String
        if !autoFocusResult.attempted {
            autoFocusLabel = "skip"
        } else {
            autoFocusLabel = autoFocusResult.focused ? "ok" : "miss"
        }

        var fields: [String: String] = [
            "status": statusName,
            "host": bundleID ?? "none",
            "mode": outcome.targetMode?.rawValue ?? "none",
            "method": pasteMethod,
            "count": "\(artifactCount)",
            "bytes": "\(outcome.byteCount)",
            "tokens": "\(outcome.estimatedTokens)",
            "retries": "\(retries)",
            "readBeforePaste": "\(readBeforePaste)",
            "editable": "\(focusedState.isConfirmedEditable)",
            "nonEditable": "\(focusedState.isExplicitlyNonEditable)",
            "autoFocus": autoFocusLabel,
            "autoFocusN": "\(autoFocusResult.candidateCount)",
            "path": outcome.shortPath,
        ]
        if let consumed {
            fields["consumed"] = "\(consumed)"
        }
        if let role = focusedState.role {
            fields["focusedRole"] = role
        }
        if let desc = focusedState.description {
            fields["focusedDesc"] = String(desc.prefix(32))
        }
        Log.notice(.export, "ai.deliver.done", fields)
    }
}
