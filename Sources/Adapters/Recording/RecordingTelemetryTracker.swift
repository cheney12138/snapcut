import AppKit
import ApplicationServices
import Carbon.HIToolbox
import CoreGraphics
import Foundation

/// 录屏交互遥测静默采集器（Phase 2 Wave 2B-1）
///
/// ## 设计目标
/// - **零窗口、零渲染开销**：即便用户未开启蓝色点击涟漪，也在每次 MP4 录屏期间静默采集
///   录制选区内的鼠标点击（左/右键）与快捷键，用于回放分镜抽帧与关键帧对齐。
/// - **隐私与权限纪律**：
///   - 鼠标点击监听无需额外权限；严格过滤录制选区外点击，并换算为左上原点 Y-down 归一化坐标。
///   - 快捷键监听仅在已获辅助功能权限（`AXIsProcessTrusted()`）时启用（绝不主动弹窗索权）；
///     `IsSecureEventInputEnabled()` 激活时整段静默，且仅通过 `KeystrokeFormatter.format(..., shortcutsOnly: true)`
///     记录带修饰符组合键或特殊功能键，严禁记录普通打字明文。
///   - 单次录制上限 500 条事件，并自动去重 30ms 内完全重复的同源事件（防全局/本地监听双触发）。
@MainActor
final class RecordingTelemetryTracker {
    private static let maxEvents = 500
    private static let dedupWindow: TimeInterval = 0.03
    private static let dedupLocationTolerance: CGFloat = 2.0
    private static let dragMinDistancePoints: CGFloat = 8.0
    private static let dragMinDurationSeconds: TimeInterval = 0.04
    private static let doubleClickMaxInterval: TimeInterval = 0.38
    private static let doubleClickReplaceWindow: TimeInterval = 0.45
    private static let doubleClickMaxNormalizedDistance: Double = 0.025

    private struct PendingLeftPress {
        let timestamp: TimeInterval
        let globalLocation: CGPoint
        let nx: Double
        let ny: Double
        let clickCount: Int
    }

    private var isActive = false
    private var isPaused = false
    private var regionGlobal: CGRect = .zero
    private var multiDisplayLayout: MultiDisplayRecordingLayout?
    private var startMonotonic: TimeInterval = 0
    private var accumulatedPausedDuration: TimeInterval = 0
    private var pauseBeganAt: TimeInterval?

    private var pendingLeftPress: PendingLeftPress?
    private var lastLeftDownTime: TimeInterval?
    private var lastLeftDownLocation: CGPoint?
    private var lastLeftUpTime: TimeInterval?
    private var lastLeftUpLocation: CGPoint?

    private var events: [RecordingTelemetryEvent] = []
    nonisolated(unsafe) private var monitors: [Any] = []
    private var didLogSecureInputSuppression = false

    deinit {
        for monitor in monitors {
            NSEvent.removeMonitor(monitor)
        }
    }

    // MARK: - 生命周期

    /// 开始静默采集；重复调用会先清理旧状态并重置计时器
    func start(regionGlobal: CGRect) {
        removeMonitors()
        resetState()

        self.isActive = true
        self.multiDisplayLayout = nil
        self.regionGlobal = regionGlobal
        self.startMonotonic = ProcessInfo.processInfo.systemUptime

        installMonitors()

        Log.event(.recording, "recording.telemetry.start", [
            "axTrusted": AXIsProcessTrusted() ? "1" : "0",
            "regionW": String(format: "%.0f", regionGlobal.width),
            "regionH": String(format: "%.0f", regionGlobal.height),
        ])
    }

    /// 开始双屏静默采集；重复调用会先清理旧状态并重置计时器
    func start(multiDisplayLayout: MultiDisplayRecordingLayout) {
        removeMonitors()
        resetState()

        self.isActive = true
        self.multiDisplayLayout = multiDisplayLayout
        self.regionGlobal = .zero
        self.startMonotonic = ProcessInfo.processInfo.systemUptime

        installMonitors()

        Log.event(.recording, "recording.telemetry.start", [
            "mode": "multiDisplay",
            "axTrusted": AXIsProcessTrusted() ? "1" : "0",
            "canvasW": "\(multiDisplayLayout.canvasPixelWidth)",
            "canvasH": "\(multiDisplayLayout.canvasPixelHeight)",
            "displays": "\(multiDisplayLayout.slots.count)",
        ])
    }

    /// 暂停 / 恢复：精确累计暂停时长，确保恢复后事件时间戳严格扣除暂停期
    func setPaused(_ paused: Bool) {
        guard isActive, isPaused != paused else { return }
        let now = ProcessInfo.processInfo.systemUptime
        if paused, let down = pendingLeftPress {
            pendingLeftPress = nil
            appendEvent(RecordingTelemetryEvent(
                timestamp: down.timestamp,
                kind: .leftClick,
                normalizedX: down.nx,
                normalizedY: down.ny,
                keyLabel: nil
            ))
        }
        isPaused = paused
        if paused {
            pauseBeganAt = now
        } else if let began = pauseBeganAt {
            accumulatedPausedDuration += max(0, now - began)
            pauseBeganAt = nil
        }
    }

    /// 结束采集：立即卸载全部监听器，返回完整 Sidecar 数据模型并清空内部缓存
    func finish() -> RecordingTelemetryFile {
        removeMonitors()

        guard isActive else {
            resetState()
            return RecordingTelemetryFile(schemaVersion: 1, duration: 0, events: [])
        }

        let now = ProcessInfo.processInfo.systemUptime
        if isPaused, let began = pauseBeganAt {
            accumulatedPausedDuration += max(0, now - began)
            pauseBeganAt = nil
        }

        let duration = max(0, now - startMonotonic - accumulatedPausedDuration)
        if let down = pendingLeftPress {
            pendingLeftPress = nil
            resolvePendingLeftPress(down, upLocation: NSEvent.mouseLocation, upTime: max(down.timestamp, duration))
        }

        let snapshot = RecordingTelemetryFile(
            schemaVersion: 1,
            duration: duration,
            events: events
        )
        let eventCount = events.count
        resetState()

        Log.event(.recording, "recording.telemetry.finish", [
            "duration": String(format: "%.2f", duration),
            "events": "\(eventCount)",
        ])
        return snapshot
    }

    /// 取消采集：立即卸载全部监听器并丢弃已采集事件
    func cancel() {
        let wasActive = isActive
        removeMonitors()
        resetState()
        if wasActive {
            Log.event(.recording, "recording.telemetry.cancel")
        }
    }

    // MARK: - 监听器管理

    private func installMonitors() {
        let mouseMask: NSEvent.EventTypeMask = [.leftMouseDown, .leftMouseUp, .rightMouseDown]
        let globalMouse = NSEvent.addGlobalMonitorForEvents(matching: mouseMask) { [weak self] event in
            let type = event.type
            let clickCount = event.clickCount
            let location = NSEvent.mouseLocation
            MainActor.assumeIsolated {
                self?.handleMouseEvent(type: type, globalLocation: location, clickCount: clickCount)
            }
        }
        let localMouse = NSEvent.addLocalMonitorForEvents(matching: mouseMask) { [weak self] event in
            let type = event.type
            let clickCount = event.clickCount
            let location = NSEvent.mouseLocation
            MainActor.assumeIsolated {
                self?.handleMouseEvent(type: type, globalLocation: location, clickCount: clickCount)
            }
            return event
        }
        if let globalMouse { monitors.append(globalMouse) }
        if let localMouse { monitors.append(localMouse) }

        // 仅在已获辅助功能权限时顺带采集快捷键（绝不弹窗索权）
        if AXIsProcessTrusted() {
            let globalKey = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
                let keyCode = event.keyCode
                let flags = event.modifierFlags
                let characters = event.charactersIgnoringModifiers
                let isRepeat = event.isARepeat
                MainActor.assumeIsolated {
                    self?.handleKeyDown(
                        keyCode: keyCode,
                        modifierFlags: flags,
                        characters: characters,
                        isRepeat: isRepeat
                    )
                }
            }
            let localKey = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                let keyCode = event.keyCode
                let flags = event.modifierFlags
                let characters = event.charactersIgnoringModifiers
                let isRepeat = event.isARepeat
                MainActor.assumeIsolated {
                    self?.handleKeyDown(
                        keyCode: keyCode,
                        modifierFlags: flags,
                        characters: characters,
                        isRepeat: isRepeat
                    )
                }
                return event
            }
            if let globalKey { monitors.append(globalKey) }
            if let localKey { monitors.append(localKey) }
        }
    }

    private func removeMonitors() {
        for monitor in monitors {
            NSEvent.removeMonitor(monitor)
        }
        monitors.removeAll()
    }

    private func resetState() {
        isActive = false
        isPaused = false
        regionGlobal = .zero
        multiDisplayLayout = nil
        startMonotonic = 0
        accumulatedPausedDuration = 0
        pauseBeganAt = nil
        pendingLeftPress = nil
        lastLeftDownTime = nil
        lastLeftDownLocation = nil
        lastLeftUpTime = nil
        lastLeftUpLocation = nil
        events.removeAll()
        didLogSecureInputSuppression = false
    }

    // MARK: - 事件处理

    private func handleMouseEvent(type: NSEvent.EventType, globalLocation: CGPoint, clickCount: Int) {
        guard isActive, !isPaused else { return }

        let timestamp = effectiveTimestamp()
        switch type {
        case .rightMouseDown:
            guard let (nx, ny) = mapPointIfInside(globalLocation) else { return }
            appendEvent(RecordingTelemetryEvent(
                timestamp: timestamp,
                kind: .rightClick,
                normalizedX: nx,
                normalizedY: ny,
                keyLabel: nil
            ))
        case .leftMouseDown:
            if isDuplicateMouseEvent(
                lastTime: lastLeftDownTime,
                lastLocation: lastLeftDownLocation,
                currentTime: timestamp,
                currentLocation: globalLocation
            ) {
                return
            }
            lastLeftDownTime = timestamp
            lastLeftDownLocation = globalLocation

            guard let (nx, ny) = mapPointIfInside(globalLocation) else { return }
            if let unclosed = pendingLeftPress {
                appendEvent(RecordingTelemetryEvent(
                    timestamp: unclosed.timestamp,
                    kind: .leftClick,
                    normalizedX: unclosed.nx,
                    normalizedY: unclosed.ny,
                    keyLabel: nil
                ))
            }
            pendingLeftPress = PendingLeftPress(
                timestamp: timestamp,
                globalLocation: globalLocation,
                nx: nx,
                ny: ny,
                clickCount: clickCount
            )
        case .leftMouseUp:
            if isDuplicateMouseEvent(
                lastTime: lastLeftUpTime,
                lastLocation: lastLeftUpLocation,
                currentTime: timestamp,
                currentLocation: globalLocation
            ) {
                return
            }
            lastLeftUpTime = timestamp
            lastLeftUpLocation = globalLocation

            guard let down = pendingLeftPress else { return }
            pendingLeftPress = nil
            resolvePendingLeftPress(down, upLocation: globalLocation, upTime: timestamp)
        default:
            break
        }
    }

    private func resolvePendingLeftPress(_ down: PendingLeftPress, upLocation: CGPoint, upTime: TimeInterval) {
        let pointDist = hypot(upLocation.x - down.globalLocation.x, upLocation.y - down.globalLocation.y)
        let elapsed = max(0, upTime - down.timestamp)

        if pointDist >= Self.dragMinDistancePoints && elapsed >= Self.dragMinDurationSeconds {
            let (endNX, endNY) = mapPointClamped(upLocation, fallbackX: down.nx, fallbackY: down.ny)
            appendEvent(RecordingTelemetryEvent(
                timestamp: down.timestamp,
                kind: .drag,
                normalizedX: down.nx,
                normalizedY: down.ny,
                keyLabel: nil,
                endNormalizedX: endNX,
                endNormalizedY: endNY,
                durationSeconds: elapsed
            ))
            return
        }

        let lastLeftClickDistance: (dt: TimeInterval, dist: Double)?
        if let last = events.last,
           last.kind == .leftClick,
           let lx = last.normalizedX,
           let ly = last.normalizedY {
            lastLeftClickDistance = (
                dt: down.timestamp - last.timestamp,
                dist: hypot(down.nx - lx, down.ny - ly)
            )
        } else {
            lastLeftClickDistance = nil
        }

        let isDoubleByTiming = lastLeftClickDistance.map {
            $0.dt >= 0 && $0.dt <= Self.doubleClickMaxInterval && $0.dist <= Self.doubleClickMaxNormalizedDistance
        } ?? false

        if down.clickCount >= 2 || isDoubleByTiming {
            let doubleEvent = RecordingTelemetryEvent(
                timestamp: down.timestamp,
                kind: .doubleClick,
                normalizedX: down.nx,
                normalizedY: down.ny,
                keyLabel: nil
            )
            if let match = lastLeftClickDistance,
               match.dt >= 0,
               match.dt <= Self.doubleClickReplaceWindow,
               match.dist <= Self.doubleClickMaxNormalizedDistance {
                events[events.count - 1] = doubleEvent
            } else {
                appendEvent(doubleEvent)
            }
            return
        }

        appendEvent(RecordingTelemetryEvent(
            timestamp: down.timestamp,
            kind: .leftClick,
            normalizedX: down.nx,
            normalizedY: down.ny,
            keyLabel: nil
        ))
    }

    private func mapPointIfInside(_ globalLocation: CGPoint) -> (Double, Double)? {
        if let layout = multiDisplayLayout {
            guard let mapped = layout.mapGlobalPointToNormalizedCanvas(globalLocation) else { return nil }
            return (Double(mapped.x), Double(mapped.y))
        }
        guard regionGlobal.contains(globalLocation) else { return nil }
        let rawNX = (globalLocation.x - regionGlobal.minX) / max(1, regionGlobal.width)
        let rawNY = (regionGlobal.maxY - globalLocation.y) / max(1, regionGlobal.height)
        return (
            min(max(0.0, Double(rawNX)), 1.0),
            min(max(0.0, Double(rawNY)), 1.0)
        )
    }

    private func mapPointClamped(_ globalLocation: CGPoint, fallbackX: Double, fallbackY: Double) -> (Double, Double) {
        if let layout = multiDisplayLayout {
            if let mapped = layout.mapGlobalPointToNormalizedCanvas(globalLocation) {
                return (Double(mapped.x), Double(mapped.y))
            }
            guard let nearestSlot = layout.slots.min(by: { lhs, rhs in
                Self.squaredDistance(from: globalLocation, to: lhs.sourceFrameGlobal)
                    < Self.squaredDistance(from: globalLocation, to: rhs.sourceFrameGlobal)
            }) else {
                return (fallbackX, fallbackY)
            }
            let f = nearestSlot.sourceFrameGlobal
            let clamped = CGPoint(
                x: min(max(f.minX, globalLocation.x), f.maxX),
                y: min(max(f.minY, globalLocation.y), f.maxY)
            )
            if let mapped = layout.mapGlobalPointToNormalizedCanvas(clamped) {
                return (Double(mapped.x), Double(mapped.y))
            }
            return (fallbackX, fallbackY)
        }

        let rawNX = (globalLocation.x - regionGlobal.minX) / max(1, regionGlobal.width)
        let rawNY = (regionGlobal.maxY - globalLocation.y) / max(1, regionGlobal.height)
        return (
            min(max(0.0, Double(rawNX)), 1.0),
            min(max(0.0, Double(rawNY)), 1.0)
        )
    }

    private func isDuplicateMouseEvent(
        lastTime: TimeInterval?,
        lastLocation: CGPoint?,
        currentTime: TimeInterval,
        currentLocation: CGPoint
    ) -> Bool {
        guard let lastTime, let lastLocation else { return false }
        return abs(currentTime - lastTime) < Self.dedupWindow
            && hypot(currentLocation.x - lastLocation.x, currentLocation.y - lastLocation.y) < Self.dedupLocationTolerance
    }

    private static func squaredDistance(from point: CGPoint, to rect: CGRect) -> CGFloat {
        let clampedX = min(max(rect.minX, point.x), rect.maxX)
        let clampedY = min(max(rect.minY, point.y), rect.maxY)
        let dx = point.x - clampedX
        let dy = point.y - clampedY
        return dx * dx + dy * dy
    }

    private func handleKeyDown(
        keyCode: UInt16,
        modifierFlags: NSEvent.ModifierFlags,
        characters: String?,
        isRepeat: Bool
    ) {
        guard isActive, !isPaused else { return }

        if IsSecureEventInputEnabled() {
            if !didLogSecureInputSuppression {
                didLogSecureInputSuppression = true
                Log.event(.recording, "recording.telemetry.secureInput.suppressed")
            }
            return
        }

        let input = KeystrokeEventInput(
            keyCode: keyCode,
            modifiers: Self.hotkeyModifiers(from: modifierFlags),
            charactersIgnoringModifiers: characters,
            isRepeat: isRepeat
        )
        guard let token = KeystrokeFormatter.format(input, shortcutsOnly: true) else { return }

        let timestamp = effectiveTimestamp()
        appendEvent(RecordingTelemetryEvent(
            timestamp: timestamp,
            kind: .shortcut,
            normalizedX: nil,
            normalizedY: nil,
            keyLabel: token.label
        ))
    }

    private func effectiveTimestamp() -> TimeInterval {
        max(0, ProcessInfo.processInfo.systemUptime - startMonotonic - accumulatedPausedDuration)
    }

    private func appendEvent(_ event: RecordingTelemetryEvent) {
        guard events.count < Self.maxEvents else { return }
        guard !isDuplicateRecentEvent(event) else { return }
        events.append(event)
    }

    private func isDuplicateRecentEvent(_ candidate: RecordingTelemetryEvent) -> Bool {
        for existing in events.reversed() {
            if candidate.timestamp - existing.timestamp >= Self.dedupWindow {
                break
            }
            guard existing.kind == candidate.kind else { continue }
            switch candidate.kind {
            case .leftClick, .rightClick, .doubleClick:
                if let cx = candidate.normalizedX, let cy = candidate.normalizedY,
                   let ex = existing.normalizedX, let ey = existing.normalizedY,
                   abs(cx - ex) < 0.001, abs(cy - ey) < 0.001 {
                    return true
                }
            case .drag:
                if let cx = candidate.normalizedX, let cy = candidate.normalizedY,
                   let ex = existing.normalizedX, let ey = existing.normalizedY,
                   let cex = candidate.endNormalizedX, let cey = candidate.endNormalizedY,
                   let eex = existing.endNormalizedX, let eey = existing.endNormalizedY,
                   abs(cx - ex) < 0.001, abs(cy - ey) < 0.001,
                   abs(cex - eex) < 0.001, abs(cey - eey) < 0.001 {
                    return true
                }
            case .shortcut:
                if existing.keyLabel == candidate.keyLabel {
                    return true
                }
            }
        }
        return false
    }

    private static func hotkeyModifiers(from flags: NSEvent.ModifierFlags) -> HotkeyModifiers {
        var modifiers: HotkeyModifiers = []
        if flags.contains(.command) { modifiers.insert(.command) }
        if flags.contains(.shift) { modifiers.insert(.shift) }
        if flags.contains(.option) { modifiers.insert(.option) }
        if flags.contains(.control) { modifiers.insert(.control) }
        return modifiers
    }
}
