import Darwin
import Foundation

/// 离线本地黑匣子日志落盘适配器：事件驱动异步刷盘，空闲期 0 定时器、0 唤醒、0% CPU。
///
/// - 仅保留双滚动 JSONL 文件：`trace-current.jsonl` + `trace-prev.jsonl`（默认上限 `2 MB × 2 = 4 MB`）；
/// - 落盘前强制经由 `TraceLogRedactor.redact(_:)` 脱敏；
/// - 导出报告存放于 `<directory>/Exports/Snapcut-Diagnostic-YYYYMMDD-HHmmss.txt`，仅保留最近 5 份。
final class LocalTraceLogSink: @unchecked Sendable {
    static let shared = LocalTraceLogSink()

    static var defaultDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/Snapcut", isDirectory: true)
    }

    private static let maxPendingRecords = 512
    private static let immediateFlushBatchSize = 32
    private static let delayedFlushSeconds: TimeInterval = 2.0
    private static let maxExportLines = 4000
    private static let maxKeptExports = 5
    private static let currentFileName = "trace-current.jsonl"
    private static let prevFileName = "trace-prev.jsonl"

    let directory: URL
    let maxFileBytes: Int

    private let currentFileURL: URL
    private let prevFileURL: URL
    private let exportsDirectory: URL
    private let ioQueue = DispatchQueue(label: "app.snapcut.trace.io", qos: .utility)
    private let lock = NSLock()
    private let watchdog = SessionHitchWatchdog()

    private var pending: [TraceLogRecord] = []
    private var droppedCount: Int = 0
    private var flushWorkItem: DispatchWorkItem?
    private var flushScheduled = false

    init(directory: URL = LocalTraceLogSink.defaultDirectory, maxFileBytes: Int = 2 * 1024 * 1024) {
        self.directory = directory
        self.maxFileBytes = max(256, maxFileBytes)
        self.currentFileURL = directory.appendingPathComponent(Self.currentFileName, isDirectory: false)
        self.prevFileURL = directory.appendingPathComponent(Self.prevFileName, isDirectory: false)
        self.exportsDirectory = directory.appendingPathComponent("Exports", isDirectory: true)
        self.pending.reserveCapacity(64)
    }

    deinit {
        lock.lock()
        let item = flushWorkItem
        flushWorkItem = nil
        flushScheduled = false
        lock.unlock()
        item?.cancel()
    }

    func append(_ record: TraceLogRecord) {
        var triggerImmediate = false
        var itemToCancel: DispatchWorkItem?
        var itemToSchedule: DispatchWorkItem?

        lock.lock()
        if pending.count >= Self.maxPendingRecords {
            pending.removeFirst()
            droppedCount += 1
        }
        pending.append(record)

        let urgent = record.level == "error" || record.level == "notice"
        if urgent || pending.count >= Self.immediateFlushBatchSize {
            itemToCancel = flushWorkItem
            flushWorkItem = nil
            flushScheduled = false
            triggerImmediate = true
        } else if !flushScheduled {
            flushScheduled = true
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.lock.lock()
                self.flushWorkItem = nil
                self.flushScheduled = false
                self.lock.unlock()
                self.drainToDisk()
            }
            flushWorkItem = work
            itemToSchedule = work
        }
        lock.unlock()

        itemToCancel?.cancel()

        if triggerImmediate {
            ioQueue.async { [weak self] in
                self?.drainToDisk()
            }
        } else if let itemToSchedule {
            ioQueue.asyncAfter(deadline: .now() + Self.delayedFlushSeconds, execute: itemToSchedule)
        }
    }

    func flushAsync() {
        lock.lock()
        let itemToCancel = flushWorkItem
        flushWorkItem = nil
        flushScheduled = false
        let hasWork = !pending.isEmpty || droppedCount > 0
        lock.unlock()

        itemToCancel?.cancel()
        if hasWork {
            ioQueue.async { [weak self] in
                self?.drainToDisk()
            }
        }
    }

    func flushSync() {
        lock.lock()
        let itemToCancel = flushWorkItem
        flushWorkItem = nil
        flushScheduled = false
        lock.unlock()

        itemToCancel?.cancel()
        ioQueue.sync {
            drainToDisk()
        }
    }

    /// 生成离线脱敏诊断报告并清理旧导出（仅保留最近 5 份）。
    func writeDiagnosticReport(headerLines: [String]) throws -> URL {
        flushSync()

        return try ioQueue.sync {
            let fm = FileManager.default
            try fm.createDirectory(at: exportsDirectory, withIntermediateDirectories: true)

            let fileURL = nextExportURL(fileManager: fm)
            let (logLines, totalLineCount) = readRecentTraceLines(maxLines: Self.maxExportLines)

            var sections: [String] = []
            sections.append("=== Snapcut Local Diagnostic Report ===")
            sections.append(contentsOf: headerLines)
            sections.append("--- Recent Trace Log (Redacted JSONL) ---")
            if totalLineCount > logLines.count {
                sections.append("(truncated: showing last \(logLines.count) of \(totalLineCount) lines)")
            }
            sections.append(contentsOf: logLines)

            let content = sections.joined(separator: "\n") + "\n"
            guard let data = content.data(using: .utf8) else {
                throw CocoaError(.fileWriteInapplicableStringEncoding)
            }
            try data.write(to: fileURL, options: .atomic)
            pruneOldExports(fileManager: fm, keeping: Self.maxKeptExports)
            return fileURL
        }
    }

    static func readPhysicalMemoryMB() -> Int {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let kerr: kern_return_t = withUnsafeMutablePointer(to: &info) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), intPtr, &count)
            }
        }
        guard kerr == KERN_SUCCESS else { return -1 }
        return Int(info.phys_footprint / (1024 * 1024))
    }

    // MARK: - 磁盘落盘与轮转（仅在 ioQueue 调用）

    private func drainToDisk() {
        lock.lock()
        guard !pending.isEmpty || droppedCount > 0 else {
            lock.unlock()
            return
        }
        let batch = pending
        let dropped = droppedCount
        pending.removeAll(keepingCapacity: true)
        droppedCount = 0
        lock.unlock()

        let fm = FileManager.default
        do {
            try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        } catch {
            return
        }

        var lines: [Data] = []
        lines.reserveCapacity(batch.count + (dropped > 0 ? 1 : 0))

        if dropped > 0 {
            let notice = TraceLogRecord(
                tsMs: batch.first?.tsMs ?? Self.currentEpochMs(),
                level: "notice",
                category: LogCategory.app.rawValue,
                event: "trace.dropped",
                sessionID: nil,
                fields: ["count": "\(dropped)"]
            )
            lines.append(Data(Self.encodeJSONLine(TraceLogRedactor.redact(notice)).utf8))
        }

        for record in batch {
            let redacted = TraceLogRedactor.redact(record)
            lines.append(Data(Self.encodeJSONLine(redacted).utf8))
        }

        guard !lines.isEmpty else { return }
        writeLinesWithRotation(lines, fileManager: fm)
    }

    private func writeLinesWithRotation(_ lines: [Data], fileManager fm: FileManager) {
        var currentSize = fileSize(of: currentFileURL, fileManager: fm)
        var chunk = Data()

        for line in lines {
            if !chunk.isEmpty && currentSize + chunk.count + line.count > maxFileBytes {
                appendChunk(chunk, to: currentFileURL, fileManager: fm)
                chunk.removeAll(keepingCapacity: true)
                rotateFiles(fileManager: fm)
                currentSize = 0
            } else if chunk.isEmpty && currentSize > 0 && currentSize + line.count > maxFileBytes {
                rotateFiles(fileManager: fm)
                currentSize = 0
            }
            chunk.append(line)
        }

        if !chunk.isEmpty {
            appendChunk(chunk, to: currentFileURL, fileManager: fm)
        }
    }

    private func rotateFiles(fileManager fm: FileManager) {
        guard fm.fileExists(atPath: currentFileURL.path) else { return }
        try? fm.removeItem(at: prevFileURL)
        do {
            try fm.moveItem(at: currentFileURL, to: prevFileURL)
        } catch {
            try? fm.removeItem(at: currentFileURL)
        }
    }

    private func appendChunk(_ data: Data, to url: URL, fileManager fm: FileManager) {
        if !fm.fileExists(atPath: url.path) {
            fm.createFile(atPath: url.path, contents: data)
            return
        }
        guard let handle = try? FileHandle(forWritingTo: url) else {
            return
        }
        defer { try? handle.close() }
        do {
            try handle.seekToEnd()
            try handle.write(contentsOf: data)
        } catch {
            return
        }
    }

    private func fileSize(of url: URL, fileManager fm: FileManager) -> Int {
        guard let attrs = try? fm.attributesOfItem(atPath: url.path),
              let number = attrs[.size] as? NSNumber else {
            return 0
        }
        return number.intValue
    }

    // MARK: - 导出读取与清理（仅在 ioQueue 调用）

    private func readRecentTraceLines(maxLines: Int) -> (lines: [String], totalCount: Int) {
        var all: [String] = []
        for url in [prevFileURL, currentFileURL] {
            guard let data = try? Data(contentsOf: url),
                  let text = String(data: data, encoding: .utf8) else {
                continue
            }
            for line in text.split(whereSeparator: \.isNewline) {
                all.append(String(line))
            }
        }
        let total = all.count
        if total <= maxLines {
            return (all, total)
        }
        return (Array(all.suffix(maxLines)), total)
    }

    private func nextExportURL(fileManager fm: FileManager) -> URL {
        let stamp = Self.formatExportTimestamp(epochMs: Self.currentEpochMs())
        let baseName = "Snapcut-Diagnostic-\(stamp)"
        var candidate = exportsDirectory.appendingPathComponent("\(baseName).txt", isDirectory: false)
        var suffix = 2
        while fm.fileExists(atPath: candidate.path) {
            candidate = exportsDirectory.appendingPathComponent("\(baseName)-\(suffix).txt", isDirectory: false)
            suffix += 1
        }
        return candidate
    }

    private func pruneOldExports(fileManager fm: FileManager, keeping maxKeep: Int) {
        guard let items = try? fm.contentsOfDirectory(
            at: exportsDirectory,
            includingPropertiesForKeys: [.contentModificationDateKey, .creationDateKey],
            options: [.skipsHiddenFiles]
        ) else {
            return
        }
        let reports = items.filter {
            $0.lastPathComponent.hasPrefix("Snapcut-Diagnostic-") && $0.pathExtension == "txt"
        }
        guard reports.count > maxKeep else { return }

        let sorted = reports.sorted { lhs, rhs in
            let lDate = (try? lhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let rDate = (try? rhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            if lDate != rDate {
                return lDate > rDate
            }
            return lhs.lastPathComponent > rhs.lastPathComponent
        }
        for old in sorted.dropFirst(maxKeep) {
            try? fm.removeItem(at: old)
        }
    }

    // MARK: - 快速 JSONL 与时间戳格式化（零 DateFormatter）

    static func encodeJSONLine(_ record: TraceLogRecord) -> String {
        var out = String()
        out.reserveCapacity(160)
        out.append("{\"ts\":\"")
        out.append(formatLocalISO8601(epochMs: record.tsMs))
        out.append("\",\"lvl\":\"")
        appendEscapedJSON(record.level, to: &out)
        out.append("\",\"cat\":\"")
        appendEscapedJSON(record.category, to: &out)
        out.append("\",\"evt\":\"")
        appendEscapedJSON(record.event, to: &out)
        out.append("\"")
        if let sid = record.sessionID, !sid.isEmpty {
            out.append(",\"sid\":\"")
            appendEscapedJSON(sid, to: &out)
            out.append("\"")
        }
        out.append(",\"fields\":{")
        let sortedKeys = record.fields.keys.sorted()
        for (idx, key) in sortedKeys.enumerated() {
            if idx > 0 { out.append(",") }
            out.append("\"")
            appendEscapedJSON(key, to: &out)
            out.append("\":\"")
            appendEscapedJSON(record.fields[key] ?? "", to: &out)
            out.append("\"")
        }
        out.append("}}\n")
        return out
    }

    private static func appendEscapedJSON(_ value: String, to out: inout String) {
        for scalar in value.unicodeScalars {
            switch scalar.value {
            case 0x22: out.append("\\\"")
            case 0x5C: out.append("\\\\")
            case 0x08: out.append("\\b")
            case 0x0C: out.append("\\f")
            case 0x0A: out.append("\\n")
            case 0x0D: out.append("\\r")
            case 0x09: out.append("\\t")
            case 0x00..<0x20:
                let hex = String(scalar.value, radix: 16)
                out.append("\\u00")
                if hex.count < 2 { out.append("0") }
                out.append(hex)
            default:
                out.unicodeScalars.append(scalar)
            }
        }
    }

    private static func currentEpochMs() -> Int64 {
        var tv = timeval()
        gettimeofday(&tv, nil)
        return Int64(tv.tv_sec) * 1000 + Int64(tv.tv_usec) / 1000
    }

    private static func formatLocalISO8601(epochMs: Int64) -> String {
        var secs = time_t(epochMs / 1000)
        var ms = Int(epochMs % 1000)
        if ms < 0 {
            secs -= 1
            ms += 1000
        }
        var tmBuf = tm()
        localtime_r(&secs, &tmBuf)
        let offset = Int(tmBuf.tm_gmtoff)
        let sign = offset >= 0 ? "+" : "-"
        let absOffset = abs(offset)
        let offH = absOffset / 3600
        let offM = (absOffset % 3600) / 60

        var out = String()
        out.reserveCapacity(29)
        appendPadded(Int(tmBuf.tm_year) + 1900, width: 4, to: &out)
        out.append("-")
        appendPadded(Int(tmBuf.tm_mon) + 1, width: 2, to: &out)
        out.append("-")
        appendPadded(Int(tmBuf.tm_mday), width: 2, to: &out)
        out.append("T")
        appendPadded(Int(tmBuf.tm_hour), width: 2, to: &out)
        out.append(":")
        appendPadded(Int(tmBuf.tm_min), width: 2, to: &out)
        out.append(":")
        appendPadded(Int(tmBuf.tm_sec), width: 2, to: &out)
        out.append(".")
        appendPadded(ms, width: 3, to: &out)
        out.append(sign)
        appendPadded(offH, width: 2, to: &out)
        out.append(":")
        appendPadded(offM, width: 2, to: &out)
        return out
    }

    private static func formatExportTimestamp(epochMs: Int64) -> String {
        var secs = time_t(epochMs / 1000)
        var tmBuf = tm()
        localtime_r(&secs, &tmBuf)

        var out = String()
        out.reserveCapacity(15)
        appendPadded(Int(tmBuf.tm_year) + 1900, width: 4, to: &out)
        appendPadded(Int(tmBuf.tm_mon) + 1, width: 2, to: &out)
        appendPadded(Int(tmBuf.tm_mday), width: 2, to: &out)
        out.append("-")
        appendPadded(Int(tmBuf.tm_hour), width: 2, to: &out)
        appendPadded(Int(tmBuf.tm_min), width: 2, to: &out)
        appendPadded(Int(tmBuf.tm_sec), width: 2, to: &out)
        return out
    }

    private static func appendPadded(_ value: Int, width: Int, to out: inout String) {
        let str = String(max(0, value))
        if str.count < width {
            out.append(String(repeating: "0", count: width - str.count))
        }
        out.append(str)
    }
}

@MainActor
extension LocalTraceLogSink: DiagnosticTracing {
    func startSessionWatchdog(sessionID: String) {
        watchdog.start(sessionID: sessionID)
    }

    func stopSessionWatchdog() -> SessionHitchMetrics {
        watchdog.stop()
    }

    func currentPhysicalMemoryMB() -> Int {
        Self.readPhysicalMemoryMB()
    }

    func exportDiagnosticReport(headerLines: [String]) throws -> URL {
        try writeDiagnosticReport(headerLines: headerLines)
    }
}
