import Foundation
import os

/// 仅在活跃截图/录制会话期间运行的轻量主线程卡顿看门狗。
///
/// 纪律：
/// - 空闲时 `timer == nil`（0 线程活动、0 定时器、0 唤醒、0% CPU）；
/// - 仅在 `start(sessionID:)` → `stop()` 区间内以 80ms 间隔（20ms leeway）向主线程发心跳；
/// - 阻塞或回执延迟 `>= 120ms` 记为卡顿，并按 500ms 节流输出 `perf.hitch` notice 日志。
final class SessionHitchWatchdog: @unchecked Sendable {
    private static let intervalMs = 80
    private static let leewayMs = 20
    private static let hitchThresholdMs = 120
    private static let logThrottleNs: UInt64 = 500_000_000

    private let queue = DispatchQueue(label: "app.snapcut.trace.watchdog", qos: .utility)
    private let lock = NSLock()

    private var timer: (any DispatchSourceTimer)?
    private var sessionID: String?
    private var generation: UInt64 = 0
    private var pingID: UInt64 = 0
    private var pingSentNs: UInt64?
    private var pingCountedAsHitch = false
    private var hitchCount = 0
    private var maxHitchMs = 0
    private var lastReportNs: UInt64 = 0

    deinit {
        lock.lock()
        let activeTimer = timer
        timer = nil
        pingSentNs = nil
        generation &+= 1
        lock.unlock()
        activeTimer?.cancel()
    }

    func start(sessionID: String) {
        let nowNs = DispatchTime.now().uptimeNanoseconds
        let source = DispatchSource.makeTimerSource(queue: queue)

        lock.lock()
        let oldTimer = timer
        timer = nil
        generation &+= 1
        let gen = generation
        self.sessionID = sessionID
        pingID &+= 1
        pingSentNs = nil
        pingCountedAsHitch = false
        hitchCount = 0
        maxHitchMs = 0
        lastReportNs = 0
        timer = source
        lock.unlock()

        oldTimer?.cancel()

        source.schedule(
            deadline: .now() + .milliseconds(Self.intervalMs),
            repeating: .milliseconds(Self.intervalMs),
            leeway: .milliseconds(Self.leewayMs)
        )
        source.setEventHandler { [weak self] in
            self?.handleTick(expectedGeneration: gen)
        }
        source.resume()
        _ = nowNs
    }

    @discardableResult
    func stop() -> SessionHitchMetrics {
        lock.lock()
        let activeTimer = timer
        timer = nil
        generation &+= 1
        pingSentNs = nil
        pingCountedAsHitch = false
        sessionID = nil
        let metrics = SessionHitchMetrics(hitchCount: hitchCount, maxHitchMs: maxHitchMs)
        lock.unlock()

        activeTimer?.cancel()
        return metrics
    }

    private func handleTick(expectedGeneration gen: UInt64) {
        let nowNs = DispatchTime.now().uptimeNanoseconds
        var shouldLog: (ms: Int, sid: String)?
        var pingToDispatch: (id: UInt64, sentNs: UInt64)?

        lock.lock()
        guard generation == gen, let sid = sessionID else {
            lock.unlock()
            return
        }
        if let sent = pingSentNs {
            let blockedMs = Int((nowNs &- sent) / 1_000_000)
            if blockedMs >= Self.hitchThresholdMs {
                if !pingCountedAsHitch {
                    pingCountedAsHitch = true
                    hitchCount += 1
                }
                if blockedMs > maxHitchMs {
                    maxHitchMs = blockedMs
                }
                if lastReportNs == 0 || (nowNs &- lastReportNs) >= Self.logThrottleNs {
                    lastReportNs = nowNs
                    shouldLog = (blockedMs, sid)
                }
            }
        } else {
            pingID &+= 1
            let currentPingID = pingID
            pingSentNs = nowNs
            pingCountedAsHitch = false
            pingToDispatch = (currentPingID, nowNs)
        }
        lock.unlock()

        if let shouldLog {
            Log.notice(.overlay, "perf.hitch", [
                "ms": "\(shouldLog.ms)",
                "sid": shouldLog.sid,
            ])
        }

        if let ping = pingToDispatch {
            DispatchQueue.main.async { [weak self] in
                self?.handleMainPong(
                    expectedGeneration: gen,
                    expectedPingID: ping.id,
                    sentNs: ping.sentNs
                )
            }
        }
    }

    private func handleMainPong(
        expectedGeneration gen: UInt64,
        expectedPingID id: UInt64,
        sentNs: UInt64
    ) {
        let nowNs = DispatchTime.now().uptimeNanoseconds
        var shouldLog: (ms: Int, sid: String)?

        lock.lock()
        guard generation == gen, pingID == id, let sid = sessionID else {
            lock.unlock()
            return
        }
        let lagMs = Int((nowNs &- sentNs) / 1_000_000)
        let alreadyCounted = pingCountedAsHitch
        pingSentNs = nil
        pingCountedAsHitch = false

        if lagMs >= Self.hitchThresholdMs {
            if !alreadyCounted {
                hitchCount += 1
            }
            if lagMs > maxHitchMs {
                maxHitchMs = lagMs
            }
            if lastReportNs == 0 || (nowNs &- lastReportNs) >= Self.logThrottleNs {
                lastReportNs = nowNs
                shouldLog = (lagMs, sid)
            }
        }
        lock.unlock()

        if let shouldLog {
            Log.notice(.overlay, "perf.hitch", [
                "ms": "\(shouldLog.ms)",
                "sid": shouldLog.sid,
            ])
        }
    }
}
