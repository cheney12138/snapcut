import Foundation
import os

/// 日志分类（对齐 docs/03 §7.1）
enum LogCategory: String {
    case app, capture, overlay, clipboard, hotkey, tray, permission, export, platform, editor, scroll
    case history, ocr, pin, recording
}

/// 离线黑匣子结构化日志记录（Pure Core 值类型，热路径零序列化）
public struct TraceLogRecord: Sendable, Equatable {
    public let tsMs: Int64
    public let level: String
    public let category: String
    public let event: String
    public let sessionID: String?
    public let fields: [String: String]

    public init(
        tsMs: Int64,
        level: String,
        category: String,
        event: String,
        sessionID: String? = nil,
        fields: [String: String] = [:]
    ) {
        self.tsMs = tsMs
        self.level = level
        self.category = category
        self.event = event
        self.sessionID = sessionID
        self.fields = fields
    }
}

/// 黑匣子日志隐私脱敏器（纯算法，落盘前强制执行）
public enum TraceLogRedactor {
    private static let maxFieldLength = 240
    private static let redactedPlaceholder = "[REDACTED]"

    private static let sensitiveKeySuffixes: [String] = [
        "ocrtext", "clipboard", "snippet", "query", "content", "prompt",
        "token", "secret", "password", "cookie", "authorization",
        "apikey", "api_key", "text",
    ]

    private static let titleKeySuffixes: [String] = [
        "windowtitle", "doctitle", "title",
    ]

    public static func redact(_ record: TraceLogRecord) -> TraceLogRecord {
        TraceLogRecord(
            tsMs: record.tsMs,
            level: record.level,
            category: record.category,
            event: record.event,
            sessionID: record.sessionID,
            fields: redactFields(record.fields)
        )
    }

    public static func redactFields(_ fields: [String: String]) -> [String: String] {
        var result: [String: String] = [:]
        result.reserveCapacity(fields.count)
        for (key, value) in fields {
            result[key] = redactValue(value, forKey: key)
        }
        return result
    }

    public static func redactValue(_ value: String, forKey key: String) -> String {
        let lowerKey = key.lowercased()
        if sensitiveKeySuffixes.contains(where: { lowerKey == $0 || lowerKey.hasSuffix($0) }) {
            return redactedPlaceholder
        }
        if titleKeySuffixes.contains(where: { lowerKey == $0 || lowerKey.hasSuffix($0) }) {
            return value.isEmpty ? "" : "<len:\(value.count)>"
        }
        if containsSecretPattern(value) {
            return redactedPlaceholder
        }
        let pathSanitized = redactUserHomePaths(value)
        if pathSanitized.count > maxFieldLength {
            return String(pathSanitized.prefix(maxFieldLength)) + "…"
        }
        return pathSanitized
    }

    private static func containsSecretPattern(_ value: String) -> Bool {
        if value.contains("Bearer ") || value.contains("ghp_") || value.contains("gho_") || value.contains("xoxb-") {
            return true
        }
        if let range = value.range(of: "eyJ") {
            let candidate = value[range.lowerBound...]
            let tokenEnd = candidate.firstIndex(where: {
                $0.isWhitespace || $0 == "\"" || $0 == "'" || $0 == "," || $0 == ";"
            }) ?? candidate.endIndex
            let token = candidate[..<tokenEnd]
            if token.count >= 20 && token.contains(".") {
                return true
            }
        }
        if let range = value.range(of: "sk-") {
            let candidate = value[range.lowerBound...]
            let tokenEnd = candidate.firstIndex(where: {
                $0.isWhitespace || $0 == "\"" || $0 == "'" || $0 == "," || $0 == ";"
            }) ?? candidate.endIndex
            let token = candidate[..<tokenEnd]
            if token.count >= 16 {
                return true
            }
        }
        return false
    }

    private static func redactUserHomePaths(_ value: String) -> String {
        guard value.contains("/Users/") else { return value }
        var output = ""
        output.reserveCapacity(value.count)
        var cursor = value.startIndex
        while let match = value.range(of: "/Users/", range: cursor..<value.endIndex) {
            output.append(contentsOf: value[cursor..<match.lowerBound])
            let afterPrefix = match.upperBound
            if let slash = value[afterPrefix...].firstIndex(of: "/"), slash > afterPrefix {
                let segment = value[afterPrefix..<slash]
                if !segment.contains(where: { $0.isWhitespace || $0 == "\"" || $0 == "'" }) {
                    output.append("~/")
                    cursor = value.index(after: slash)
                    continue
                }
            }
            output.append("/Users/")
            cursor = afterPrefix
        }
        output.append(contentsOf: value[cursor..<value.endIndex])
        return output
    }
}

/// 统一日志门面：subsystem = app.snapcut，事件结构 evt=xxx key=value
///
/// 用法：Log.event(.capture, "capture.display.ok", ["ms": "142", "pxW": "2560"])
enum Log {
    private struct RuntimeState: Sendable {
        var sink: (@Sendable (TraceLogRecord) -> Void)?
        var sessionCounter: UInt64 = 0
        var currentSessionID: String?
    }

    private static let subsystem = "app.snapcut"
    private static let runtime = OSAllocatedUnfairLock(initialState: RuntimeState())

    static func installSink(_ sink: (@Sendable (TraceLogRecord) -> Void)?) {
        runtime.withLock { state in
            state.sink = sink
        }
    }

    @discardableResult
    static func beginSession(prefix: String = "cap") -> String {
        runtime.withLock { state in
            state.sessionCounter &+= 1
            let counterText = formatSessionCounter(state.sessionCounter)
            let sid = "\(prefix)-\(counterText)"
            state.currentSessionID = sid
            return sid
        }
    }

    static func endSession(_ sessionID: String) {
        runtime.withLock { state in
            if state.currentSessionID == sessionID {
                state.currentSessionID = nil
            }
        }
    }

    static var activeSessionID: String? {
        runtime.withLock { $0.currentSessionID }
    }

    static func logger(_ category: LogCategory) -> Logger {
        Logger(subsystem: subsystem, category: category.rawValue)
    }

    /// 事件打点（info 级，落 unified logging）
    static func event(_ category: LogCategory, _ evt: String, _ fields: [String: String] = [:]) {
        let suffix = fields
            .map { "\($0.key)=\($0.value)" }
            .sorted()
            .joined(separator: " ")
        logger(category).info("evt=\(evt, privacy: .public) \(suffix, privacy: .public)")
        emitToSink(level: "info", category: category, event: evt, fields: fields)
    }

    /// 关键事件打点（notice/default 级，macOS Unified Log 会持久化落盘，不会 3 分钟被内存环冲掉）
    static func notice(_ category: LogCategory, _ evt: String, _ fields: [String: String] = [:]) {
        let suffix = fields
            .map { "\($0.key)=\($0.value)" }
            .sorted()
            .joined(separator: " ")
        logger(category).notice("evt=\(evt, privacy: .public) \(suffix, privacy: .public)")
        emitToSink(level: "notice", category: category, event: evt, fields: fields)
    }

    /// 错误事件（error 级）
    static func error(_ category: LogCategory, _ evt: String, _ fields: [String: String] = [:]) {
        let suffix = fields
            .map { "\($0.key)=\($0.value)" }
            .sorted()
            .joined(separator: " ")
        logger(category).error("evt=\(evt, privacy: .public) \(suffix, privacy: .public)")
        emitToSink(level: "error", category: category, event: evt, fields: fields)
    }

    private static func emitToSink(
        level: String,
        category: LogCategory,
        event: String,
        fields: [String: String]
    ) {
        let snapshot: ((@Sendable (TraceLogRecord) -> Void)?, String?) = runtime.withLock {
            ($0.sink, $0.currentSessionID)
        }
        guard let sink = snapshot.0 else { return }
        let record = TraceLogRecord(
            tsMs: currentEpochMs(),
            level: level,
            category: category.rawValue,
            event: event,
            sessionID: fields["sid"] ?? snapshot.1,
            fields: fields
        )
        sink(record)
    }

    private static func currentEpochMs() -> Int64 {
        var tv = timeval()
        gettimeofday(&tv, nil)
        return Int64(tv.tv_sec) * 1000 + Int64(tv.tv_usec) / 1000
    }

    private static func formatSessionCounter(_ value: UInt64) -> String {
        let text = String(value)
        if text.count >= 4 { return text }
        return String(repeating: "0", count: 4 - text.count) + text
    }
}
