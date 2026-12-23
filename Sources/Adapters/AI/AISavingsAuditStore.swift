import CoreGraphics
import Foundation
import ImageIO
import os
import UniformTypeIdentifiers

// MARK: - 磁盘路径（非隔离常量，供后台读写链直接使用）

private enum AISavingsPaths {
    static let directory: URL = {
        let appSupport = FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask)
            .first
            ?? FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support", isDirectory: true)
        return appSupport.appendingPathComponent("Snapcut", isDirectory: true)
    }()

    /// 主账本：~/Library/Application Support/Snapcut/ai-savings.json
    static let ledgerURL = directory.appendingPathComponent("ai-savings.json", isDirectory: false)
    /// MCP 旁路收件箱：~/Library/Application Support/Snapcut/ai-savings-mcp.jsonl
    static let mcpInboxURL = directory.appendingPathComponent("ai-savings-mcp.jsonl", isDirectory: false)
}

/// AI 省流审计轻量级存储适配器（零启动 I/O、零常驻 Timer、零 CGImage 滞留、2s 防抖后台原子落盘）
@MainActor
final class AISavingsAuditStore {
    static let shared = AISavingsAuditStore()
    static let didChangeNotification = Notification.Name("app.snapcut.aiSavingsAuditDidChange")

    private struct PendingHistoryPNGSlot {
        let recordID: String
        let width: Int
        let height: Int
        let expiresAt: Date
    }

    private nonisolated static let pngMeasureQueue = DispatchQueue(
        label: "app.snapcut.aiSavingsPNGMeasure",
        qos: .background
    )
    private nonisolated static let queuedMeasureCount = OSAllocatedUnfairLock<Int>(initialState: 0)

    private var ledger = AISavingsAuditLedger()
    private var isLoaded = false
    private var didClearBeforeLoad = false
    private var loadTask: Task<Void, Never>?
    private var debounceTask: Task<Void, Never>?
    private var writeChainTask: Task<Void, Never>?
    private var hasPendingWrite = false
    private var pendingEarlyPatches: [String: Int] = [:]
    private var pendingHistoryPNGSlots: [PendingHistoryPNGSlot] = []

    private init() {}

    // MARK: - 写入与原始体积回填

    func record(_ record: AISavingsRecord) {
        ensureLoadedOffMain()
        let countBefore = ledger.recentRecords.count
        ledger.append(record)
        guard ledger.recentRecords.count != countBefore || ledger.recentRecords.first?.id == record.id else {
            return
        }
        scheduleDebouncedSave()
        NotificationCenter.default.post(name: Self.didChangeNotification, object: self)
    }

    func recordAndBackfillOriginalBytesIfNeeded(
        _ record: AISavingsRecord,
        sourceImageForFallback: CGImage?,
        expectHistoryPNGMatch: Bool
    ) {
        self.record(record)
        guard record.originalBytes == nil else { return }

        if expectHistoryPNGMatch {
            pruneExpiredHistorySlots()
            pendingHistoryPNGSlots.append(
                PendingHistoryPNGSlot(
                    recordID: record.id,
                    width: record.originalWidth,
                    height: record.originalHeight,
                    expiresAt: Date().addingTimeInterval(4.0)
                )
            )
            return
        }

        guard let image = sourceImageForFallback else { return }
        let accepted = Self.queuedMeasureCount.withLock { count -> Bool in
            guard count < 2 else { return false }
            count += 1
            return true
        }
        guard accepted else { return }

        let recordID = record.id
        Self.pngMeasureQueue.async {
            defer {
                Self.queuedMeasureCount.withLock { count in
                    count = max(0, count - 1)
                }
            }
            let byteCount: Int? = autoreleasepool {
                Self.measurePNGByteCount(of: image)
            }
            guard let byteCount, byteCount > 0 else { return }
            Task { @MainActor [weak self] in
                self?.patchOriginalBytes(recordID: recordID, originalBytes: byteCount)
            }
        }
    }

    func noteHistoryPNGEncoded(width: Int, height: Int, bytes: Int) {
        pruneExpiredHistorySlots()
        guard let idx = pendingHistoryPNGSlots.firstIndex(where: { $0.width == width && $0.height == height }) else {
            return
        }
        let slot = pendingHistoryPNGSlots.remove(at: idx)
        patchOriginalBytes(recordID: slot.recordID, originalBytes: bytes)
    }

    func patchOriginalBytes(recordID: String, originalBytes: Int) {
        ensureLoadedOffMain()
        if !isLoaded {
            pendingEarlyPatches[recordID] = originalBytes
        }
        guard ledger.patchOriginalBytes(recordID: recordID, originalBytes: originalBytes) else {
            return
        }
        scheduleDebouncedSave()
        NotificationCenter.default.post(name: Self.didChangeNotification, object: self)
    }

    // MARK: - 异步快照读取与 MCP 收件箱合流

    func loadSnapshotOffMain(
        for period: AISavingsPeriod,
        scope: AISavingsScope = .all
    ) async -> (summary: AISavingsPeriodSummary, records: [AISavingsRecord]) {
        ensureLoadedOffMain()
        if let loadTask {
            await loadTask.value
        }

        let mcpRecords = await Task.detached(priority: .utility) {
            Self.drainMCPInboxOffMain()
        }.value

        if !mcpRecords.isEmpty {
            var didAppendAny = false
            for record in mcpRecords {
                let hadID = ledger.recentRecords.contains(where: { $0.id == record.id })
                ledger.append(record)
                if !hadID {
                    didAppendAny = true
                }
            }
            if didAppendAny {
                scheduleDebouncedSave()
                NotificationCenter.default.post(name: Self.didChangeNotification, object: self)
            }
        }

        return (ledger.summary(for: period, scope: scope), ledger.filteredRecords(for: period, scope: scope))
    }

    func clearAll() {
        debounceTask?.cancel()
        debounceTask = nil
        hasPendingWrite = false
        didClearBeforeLoad = true
        pendingEarlyPatches.removeAll()
        pendingHistoryPNGSlots.removeAll()
        ledger.clearAll()

        enqueueBackgroundWrite {
            let fm = FileManager.default
            try? fm.removeItem(at: AISavingsPaths.ledgerURL)
            try? fm.removeItem(at: AISavingsPaths.mcpInboxURL)
        }
        NotificationCenter.default.post(name: Self.didChangeNotification, object: self)
    }

    func flushNowIfNeeded() {
        debounceTask?.cancel()
        debounceTask = nil
        guard hasPendingWrite else { return }
        hasPendingWrite = false
        let snapshot = ledger
        enqueueBackgroundWrite {
            Self.writeLedgerAtomically(snapshot)
        }
    }

    // MARK: - 内部懒加载、防抖落盘与编码辅助

    private func ensureLoadedOffMain() {
        guard !isLoaded, loadTask == nil else { return }
        loadTask = Task { @MainActor [weak self] in
            let loaded = await Task.detached(priority: .utility) {
                let diskLedger = Self.readLedgerFromDiskOffMain()
                let mcpRecords = Self.drainMCPInboxOffMain()
                return (diskLedger, mcpRecords)
            }.value

            guard let self else { return }
            defer { self.loadTask = nil }

            let earlyRecords = self.ledger.recentRecords
            let earlyPatches = self.pendingEarlyPatches
            self.pendingEarlyPatches.removeAll()

            var merged: AISavingsAuditLedger
            if self.didClearBeforeLoad {
                merged = AISavingsAuditLedger()
            } else {
                merged = loaded.0 ?? AISavingsAuditLedger()
            }

            for record in earlyRecords.reversed() {
                merged.append(record)
            }
            for (recordID, originalBytes) in earlyPatches {
                _ = merged.patchOriginalBytes(recordID: recordID, originalBytes: originalBytes)
            }

            var didMergeMCP = false
            for mcpRecord in loaded.1 {
                let hadID = merged.recentRecords.contains(where: { $0.id == mcpRecord.id })
                merged.append(mcpRecord)
                if !hadID {
                    didMergeMCP = true
                }
            }

            self.ledger = merged
            self.isLoaded = true

            if didMergeMCP {
                self.scheduleDebouncedSave()
            }
            if loaded.0 != nil || didMergeMCP {
                NotificationCenter.default.post(name: Self.didChangeNotification, object: self)
            }
        }
    }

    private func scheduleDebouncedSave() {
        hasPendingWrite = true
        debounceTask?.cancel()
        debounceTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled, let self else { return }
            self.flushNowIfNeeded()
        }
    }

    private func enqueueBackgroundWrite(_ work: @escaping @Sendable () -> Void) {
        let previous = writeChainTask
        writeChainTask = Task.detached(priority: .utility) {
            await previous?.value
            work()
        }
    }

    private func pruneExpiredHistorySlots(now: Date = Date()) {
        pendingHistoryPNGSlots.removeAll { $0.expiresAt <= now }
    }

    private nonisolated static func makeJSONDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }

    private nonisolated static func makeJSONEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }

    private nonisolated static func readLedgerFromDiskOffMain() -> AISavingsAuditLedger? {
        let url = AISavingsPaths.ledgerURL
        guard FileManager.default.fileExists(atPath: url.path),
              let data = try? Data(contentsOf: url),
              !data.isEmpty else {
            return nil
        }
        return try? makeJSONDecoder().decode(AISavingsAuditLedger.self, from: data)
    }

    private nonisolated static func drainMCPInboxOffMain() -> [AISavingsRecord] {
        let inboxURL = AISavingsPaths.mcpInboxURL
        let fm = FileManager.default
        guard fm.fileExists(atPath: inboxURL.path) else {
            return []
        }

        let tempURL = AISavingsPaths.directory.appendingPathComponent(
            "ai-savings-mcp.drain-\(UUID().uuidString).jsonl",
            isDirectory: false
        )
        do {
            try fm.moveItem(at: inboxURL, to: tempURL)
        } catch {
            return []
        }
        defer {
            try? fm.removeItem(at: tempURL)
        }

        guard let data = try? Data(contentsOf: tempURL),
              !data.isEmpty,
              let content = String(data: data, encoding: .utf8) else {
            return []
        }

        let decoder = makeJSONDecoder()
        var records: [AISavingsRecord] = []
        for rawLine in content.split(whereSeparator: \.isNewline) {
            let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, let lineData = trimmed.data(using: .utf8) else { continue }
            if let record = try? decoder.decode(AISavingsRecord.self, from: lineData) {
                records.append(record)
            }
        }
        return records
    }

    private nonisolated static func writeLedgerAtomically(_ ledger: AISavingsAuditLedger) {
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: AISavingsPaths.directory, withIntermediateDirectories: true)
            let data = try makeJSONEncoder().encode(ledger)
            try data.write(to: AISavingsPaths.ledgerURL, options: [.atomic])
        } catch {
            Log.error(.export, "aiSavings.writeFailed", ["error": error.localizedDescription])
        }
    }

    private nonisolated static func measurePNGByteCount(of image: CGImage) -> Int? {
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
        return CFDataGetLength(mutableData)
    }
}
