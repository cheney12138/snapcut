import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Agent 双协议投递适配器（GUI 贴图 / TUI 短路径 + 无宿主回落复制到剪贴板）
@MainActor
final class AgentDeliveryAdapter: AgentDelivering {
    private let tracker: AgentHostTracker
    private var pendingRestoreTask: Task<Void, Never>?
    private var activeOriginalSnapshot: ClipboardWriter.PasteboardSnapshot?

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
            _ = writeArtifactsToPasteboard(artifacts, transient: false)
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
        let originalSnapshot: ClipboardWriter.PasteboardSnapshot?
        if shouldPreserveClipboard {
            if let existing = activeOriginalSnapshot, pendingRestoreTask != nil {
                pendingRestoreTask?.cancel()
                pendingRestoreTask = nil
                originalSnapshot = existing
            } else {
                let captured = ClipboardWriter.captureSnapshot()
                activeOriginalSnapshot = captured
                originalSnapshot = captured
            }
        } else {
            cancelPendingRestore()
            originalSnapshot = nil
        }

        switch target.mode {
        case .tuiFilePath:
            var payload = settings.tuiPathTemplate.format(paths: artifacts.map(\.fileURL.path))
            if let text = nonEmptySupplementary {
                payload += "\n" + text + "\n"
            }
            _ = ClipboardWriter.writeText(payload, transient: shouldPreserveClipboard)
            let expectedChangeCount = NSPasteboard.general.changeCount

            let activated = await activateAndWaitForFrontmost(bundleIdentifier: target.bundleIdentifier)

            let status: AgentDeliveryOutcome.Status
            if willAutoPaste && activated {
                let pasted = await ClipboardWriter.simulateCommandVPasteIfTrustedAsync()
                status = pasted ? .pastedToHost : .copiedAndActivated
                if pasted, let originalSnapshot {
                    scheduleClipboardRestore(snapshot: originalSnapshot, expectedChangeCount: expectedChangeCount)
                } else {
                    clearPreservedSnapshot()
                }
            } else {
                status = .copiedAndActivated
                clearPreservedSnapshot()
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
            logDelivery(outcome: outcome, bundleID: target.bundleIdentifier, artifactCount: artifacts.count)
            return outcome

        case .guiImage:
            _ = writeArtifactsToPasteboard(artifacts, transient: shouldPreserveClipboard)
            var expectedChangeCount = NSPasteboard.general.changeCount
            let activated = await activateAndWaitForFrontmost(bundleIdentifier: target.bundleIdentifier)

            let status: AgentDeliveryOutcome.Status
            if willAutoPaste && activated {
                let pastedImage = await ClipboardWriter.simulateCommandVPasteIfTrustedAsync()
                if pastedImage, let text = nonEmptySupplementary {
                    try? await Task.sleep(for: .milliseconds(180))
                    _ = ClipboardWriter.writeText(text, transient: shouldPreserveClipboard)
                    expectedChangeCount = NSPasteboard.general.changeCount
                    _ = await ClipboardWriter.simulateCommandVPasteIfTrustedAsync()
                }
                status = pastedImage ? .pastedToHost : .copiedAndActivated
                if pastedImage, let originalSnapshot {
                    scheduleClipboardRestore(snapshot: originalSnapshot, expectedChangeCount: expectedChangeCount)
                } else {
                    clearPreservedSnapshot()
                }
            } else {
                status = .copiedAndActivated
                clearPreservedSnapshot()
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
            logDelivery(outcome: outcome, bundleID: target.bundleIdentifier, artifactCount: artifacts.count)
            return outcome
        }
    }

    // MARK: - 剪贴板快照还原与宿主激活辅助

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
            // 留足 850ms 给 Electron / Chromium / 终端窗口异步读取刚粘贴的剪贴板载荷后再还原原剪贴板
            try? await Task.sleep(for: .milliseconds(850))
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

    @discardableResult
    private func writeArtifactsToPasteboard(_ artifacts: [AIOptimizedImageArtifact], transient: Bool) -> Bool {
        guard let first = artifacts.first else { return false }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()

        var wrote = false
        if artifacts.count == 1 {
            if first.isPNG {
                wrote = pasteboard.setData(first.encodedData, forType: .png)
            } else {
                let jpegType = NSPasteboard.PasteboardType(UTType.jpeg.identifier)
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

    private func activateAndWaitForFrontmost(bundleIdentifier: String) async -> Bool {
        let key = bundleIdentifier.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !key.isEmpty else { return false }

        let running = NSWorkspace.shared.runningApplications
        guard let app = running.first(where: {
            !$0.isTerminated && $0.activationPolicy == .regular && $0.bundleIdentifier?.lowercased() == key
        }) ?? running.first(where: {
            !$0.isTerminated && $0.bundleIdentifier?.lowercased() == key
        }) else {
            return false
        }

        if app.isHidden {
            app.unhide()
        }

        let triggerActivation: @MainActor () -> Void = {
            if NSApp.isActive {
                NSApp.yieldActivation(to: app)
            }
            _ = app.activate(options: [.activateAllWindows])
            _ = app.activate()
        }

        triggerActivation()
        for attempt in 0..<28 {
            if NSWorkspace.shared.frontmostApplication?.processIdentifier == app.processIdentifier {
                // 等待 120ms 给 Electron / Chromium / TUI 恢复输入框焦点
                try? await Task.sleep(for: .milliseconds(120))
                return true
            }
            if attempt == 10 {
                triggerActivation()
            }
            try? await Task.sleep(for: .milliseconds(20))
        }

        if NSWorkspace.shared.frontmostApplication?.processIdentifier == app.processIdentifier {
            try? await Task.sleep(for: .milliseconds(120))
            return true
        }

        Log.error(.export, "ai.deliver.activateTimeout", ["bundle": bundleIdentifier])
        return false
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
        artifactCount: Int
    ) {
        let statusName: String
        switch outcome.status {
        case .pastedToHost: statusName = "pastedToHost"
        case .copiedAndActivated: statusName = "copiedAndActivated"
        case .fallbackCopiedOnly: statusName = "fallbackCopiedOnly"
        }

        Log.event(.export, "ai.deliver.done", [
            "status": statusName,
            "host": bundleID ?? "none",
            "mode": outcome.targetMode?.rawValue ?? "none",
            "count": "\(artifactCount)",
            "bytes": "\(outcome.byteCount)",
            "tokens": "\(outcome.estimatedTokens)",
            "path": outcome.shortPath,
        ])
    }
}
