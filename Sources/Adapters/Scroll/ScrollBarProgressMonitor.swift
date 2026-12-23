import AppKit
@preconcurrency import ApplicationServices
import Foundation

/// 滚动截图期间的原生/AX 垂直滚动条进度监测器（零轮询定时器、按滚轮/帧事件节流采样、AX IPC 全走后台串行队列）。
///
/// 双数据源：
/// 1. 进程内直读（`inProcessProgressProvider`）：用于 Snapcut 自身设置窗，0ms 同步读 `NSScrollView` 进度，无需辅助功能权限；
/// 2. 跨进程 AX 探测（`AXScrollArea -> AXVerticalScrollBar -> AXValue`）：用于 Safari / 备忘录 / 访达 / Xcode / 支持 AX 的桌面 App。
///    若目标容器不暴露 `AXVerticalScrollBar`（如部分 Electron/Canvas 内嵌滚区），静默退让（零开销），由像素+滚轮状态机接管。
@MainActor
final class ScrollBarProgressMonitor {
    var onSample: (@MainActor (Double, TimeInterval) -> Void)?

    private let regionGlobal: CGRect
    private let inProcessProgressProvider: (@MainActor () -> Double?)?

    private var isRunning = false
    private var generation: UInt64 = 0
    private var lastSampleRequestAt: TimeInterval = 0
    private let minSampleInterval: TimeInterval = 0.07
    private var pendingTrailingSampleWork: DispatchWorkItem?

    private let worker = AXScrollBarWorker()

    init(
        regionGlobal: CGRect,
        inProcessProgressProvider: (@MainActor () -> Double?)? = nil
    ) {
        self.regionGlobal = regionGlobal
        self.inProcessProgressProvider = inProcessProgressProvider
    }

    deinit {
        worker.invalidate()
    }

    func start() {
        generation &+= 1
        let gen = generation
        lastSampleRequestAt = 0

        if let provider = inProcessProgressProvider {
            isRunning = true
            let now = CFAbsoluteTimeGetCurrent()
            if let value = Self.sanitizedProgress(provider()) {
                lastSampleRequestAt = now
                onSample?(value, now)
            }
            return
        }

        guard AXIsProcessTrusted() else {
            isRunning = false
            worker.reset(generation: gen)
            return
        }

        guard let targetPID = WindowLocator.bestWindow(
            overlappingGlobalRect: regionGlobal,
            excludingPID: ProcessInfo.processInfo.processIdentifier
        )?.ownerPID else {
            isRunning = false
            worker.reset(generation: gen)
            return
        }

        let mainScreenHeight = NSScreen.screens.first?.frame.height ?? 0
        guard mainScreenHeight > 0 else {
            isRunning = false
            worker.reset(generation: gen)
            return
        }

        isRunning = true
        lastSampleRequestAt = CFAbsoluteTimeGetCurrent()

        let region = regionGlobal
        worker.resolveAndSample(
            generation: gen,
            targetPID: targetPID,
            regionGlobal: region,
            mainScreenHeight: mainScreenHeight
        ) { [weak self] sampleGen, value, timestamp in
            Task { @MainActor [weak self] in
                guard let self, self.isRunning, self.generation == sampleGen else { return }
                self.onSample?(value, timestamp)
            }
        }
    }

    func requestSample() {
        guard isRunning else { return }
        let now = CFAbsoluteTimeGetCurrent()
        let elapsed = now - lastSampleRequestAt
        if lastSampleRequestAt > 0, elapsed < minSampleInterval {
            scheduleTrailingSample(after: minSampleInterval - elapsed + 0.01)
            return
        }

        if let provider = inProcessProgressProvider {
            pendingTrailingSampleWork?.cancel()
            pendingTrailingSampleWork = nil
            if let value = Self.sanitizedProgress(provider()) {
                lastSampleRequestAt = now
                onSample?(value, now)
            }
            return
        }

        let gen = generation
        guard worker.canScheduleCachedSample(for: gen) else {
            if worker.isResolvingOrInFlight(for: gen) {
                scheduleTrailingSample(after: minSampleInterval)
            }
            return
        }
        pendingTrailingSampleWork?.cancel()
        pendingTrailingSampleWork = nil
        lastSampleRequestAt = now

        worker.sampleCached(generation: gen) { [weak self] sampleGen, value, timestamp in
            Task { @MainActor [weak self] in
                guard let self, self.isRunning, self.generation == sampleGen else { return }
                self.onSample?(value, timestamp)
            }
        }
    }

    private func scheduleTrailingSample(after delay: TimeInterval) {
        guard pendingTrailingSampleWork == nil else { return }
        let gen = generation
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.isRunning, self.generation == gen else { return }
                self.pendingTrailingSampleWork = nil
                self.requestSample()
            }
        }
        pendingTrailingSampleWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0.02, delay), execute: work)
    }

    func stop() {
        isRunning = false
        generation &+= 1
        lastSampleRequestAt = 0
        pendingTrailingSampleWork?.cancel()
        pendingTrailingSampleWork = nil
        onSample = nil
        worker.reset(generation: generation)
    }

    private static func sanitizedProgress(_ raw: Double?) -> Double? {
        guard let raw, raw.isFinite else { return nil }
        return min(1.0, max(0.0, raw))
    }
}

// MARK: - 后台串行 AX 探测 Worker

private final class AXScrollBarWorker: @unchecked Sendable {
    typealias SampleDelivery = @Sendable (UInt64, Double, TimeInterval) -> Void

    private static let maxAncestorDepth = 20
    private static let appMessagingTimeout: Float = 0.12
    private static let scrollBarMessagingTimeout: Float = 0.10

    private let queue = DispatchQueue(label: "app.snapcut.scroll.axbar", qos: .utility)
    private let stateLock = NSLock()

    private var generation: UInt64 = 0
    private var cachedScrollBar: AXUIElement?
    private var unavailable = false
    private var inFlight = false

    func reset(generation newGeneration: UInt64) {
        stateLock.withLock {
            generation = newGeneration
            cachedScrollBar = nil
            unavailable = false
            inFlight = false
        }
    }

    func invalidate() {
        stateLock.withLock {
            generation &+= 1
            cachedScrollBar = nil
            unavailable = true
            inFlight = false
        }
    }

    func canScheduleCachedSample(for expectedGeneration: UInt64) -> Bool {
        stateLock.withLock {
            generation == expectedGeneration
                && !unavailable
                && !inFlight
                && cachedScrollBar != nil
        }
    }

    func isResolvingOrInFlight(for expectedGeneration: UInt64) -> Bool {
        stateLock.withLock {
            generation == expectedGeneration
                && !unavailable
                && inFlight
        }
    }

    func resolveAndSample(
        generation expectedGeneration: UInt64,
        targetPID: pid_t,
        regionGlobal: CGRect,
        mainScreenHeight: CGFloat,
        deliver: @escaping SampleDelivery
    ) {
        stateLock.withLock {
            generation = expectedGeneration
            cachedScrollBar = nil
            unavailable = false
            inFlight = true
        }

        let probePoints = Self.cgProbePoints(regionGlobal: regionGlobal, mainScreenHeight: mainScreenHeight)
        queue.async { [weak self] in
            guard let self else { return }
            guard self.isCurrent(expectedGeneration) else { return }

            let appElement = AXUIElementCreateApplication(targetPID)
            AXUIElementSetMessagingTimeout(appElement, Self.appMessagingTimeout)

            var foundScrollBar: AXUIElement?
            var initialValue: Double?

            for pt in probePoints {
                guard self.isCurrent(expectedGeneration) else { return }
                var hitRaw: AXUIElement?
                let hitStatus = AXUIElementCopyElementAtPosition(appElement, Float(pt.x), Float(pt.y), &hitRaw)
                guard hitStatus == .success, let hitElement = hitRaw else { continue }

                if let resolved = self.findScrollBarInAncestors(
                    startingAt: hitElement,
                    generation: expectedGeneration
                ) {
                    foundScrollBar = resolved.scrollBar
                    initialValue = resolved.value
                    break
                }
            }

            guard self.isCurrent(expectedGeneration) else { return }

            if let scrollBar = foundScrollBar, let value = initialValue {
                let timestamp = CFAbsoluteTimeGetCurrent()
                self.finishResolve(for: expectedGeneration, scrollBar: scrollBar, unavailable: false)
                deliver(expectedGeneration, value, timestamp)
            } else {
                self.finishResolve(for: expectedGeneration, scrollBar: nil, unavailable: true)
            }
        }
    }

    func sampleCached(
        generation expectedGeneration: UInt64,
        deliver: @escaping SampleDelivery
    ) {
        let scrollBar: AXUIElement? = stateLock.withLock {
            guard generation == expectedGeneration, !unavailable, !inFlight, let bar = cachedScrollBar else {
                return nil
            }
            inFlight = true
            return bar
        }
        guard let scrollBar else { return }

        queue.async { [weak self] in
            guard let self else { return }
            guard self.isCurrent(expectedGeneration) else { return }

            if let value = Self.readScrollBarValue(scrollBar) {
                let timestamp = CFAbsoluteTimeGetCurrent()
                self.finishSample(for: expectedGeneration, markUnavailable: false)
                deliver(expectedGeneration, value, timestamp)
            } else {
                self.finishSample(for: expectedGeneration, markUnavailable: true)
            }
        }
    }

    // MARK: - 内部状态与 AX 读取

    private func isCurrent(_ expectedGeneration: UInt64) -> Bool {
        stateLock.withLock { generation == expectedGeneration }
    }

    private func finishResolve(for expectedGeneration: UInt64, scrollBar: AXUIElement?, unavailable: Bool) {
        stateLock.withLock {
            guard generation == expectedGeneration else { return }
            inFlight = false
            self.unavailable = unavailable
            cachedScrollBar = unavailable ? nil : scrollBar
        }
    }

    private func finishSample(for expectedGeneration: UInt64, markUnavailable: Bool) {
        stateLock.withLock {
            guard generation == expectedGeneration else { return }
            inFlight = false
            if markUnavailable {
                unavailable = true
                cachedScrollBar = nil
            }
        }
    }

    private func findScrollBarInAncestors(
        startingAt hitElement: AXUIElement,
        generation expectedGeneration: UInt64
    ) -> (scrollBar: AXUIElement, value: Double)? {
        var cursor: AXUIElement? = hitElement
        var depth = 0

        while let element = cursor, depth < Self.maxAncestorDepth {
            guard isCurrent(expectedGeneration) else { return nil }
            depth += 1

            let role = Self.stringAttribute(element, kAXRoleAttribute)
            if role == "AXApplication" { break }

            if let scrollBar = Self.elementAttribute(element, kAXVerticalScrollBarAttribute) {
                AXUIElementSetMessagingTimeout(scrollBar, Self.scrollBarMessagingTimeout)
                if let value = Self.readScrollBarValue(scrollBar) {
                    return (scrollBar, value)
                }
            }

            cursor = Self.elementAttribute(element, kAXParentAttribute)
        }
        return nil
    }

    private static func cgProbePoints(regionGlobal: CGRect, mainScreenHeight: CGFloat) -> [CGPoint] {
        [
            CGPoint(x: regionGlobal.midX, y: mainScreenHeight - regionGlobal.midY),
            CGPoint(x: regionGlobal.minX + regionGlobal.width * 0.72, y: mainScreenHeight - regionGlobal.midY),
            CGPoint(x: regionGlobal.midX, y: mainScreenHeight - (regionGlobal.minY + regionGlobal.height * 0.65)),
            CGPoint(x: regionGlobal.midX, y: mainScreenHeight - (regionGlobal.minY + regionGlobal.height * 0.35)),
        ]
    }

    private static func stringAttribute(_ element: AXUIElement, _ attribute: String) -> String? {
        var raw: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &raw) == .success,
              let raw, CFGetTypeID(raw) == CFStringGetTypeID() else {
            return nil
        }
        return raw as? String
    }

    private static func elementAttribute(_ element: AXUIElement, _ attribute: String) -> AXUIElement? {
        var raw: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &raw) == .success,
              let raw, CFGetTypeID(raw) == AXUIElementGetTypeID() else {
            return nil
        }
        return unsafeDowncast(raw, to: AXUIElement.self)
    }

    private static func readScrollBarValue(_ scrollBar: AXUIElement) -> Double? {
        var raw: CFTypeRef?
        guard AXUIElementCopyAttributeValue(scrollBar, kAXValueAttribute as CFString, &raw) == .success,
              let raw,
              CFGetTypeID(raw) == CFNumberGetTypeID(),
              let number = raw as? NSNumber else {
            return nil
        }
        let value = number.doubleValue
        guard value.isFinite, value >= -0.05, value <= 1.05 else {
            return nil
        }
        return min(1.0, max(0.0, value))
    }
}
