import Foundation

/// 独立单测入口：本地离线黑匣子（Log + TraceLogRedactor + LocalTraceLogSink + SessionHitchWatchdog）。
/// 覆盖：
///   1) 隐私脱敏全覆盖（敏感 key / title / /Users/<name>/ / JWT / sk- / Bearer / ghp_ / gho_ / xoxb- / 截断 / 非敏感保留）
///   2) 会话 sid 串联与重叠防互踩（beginSession / Log.event / endSession）
///   3) 滚动双文件轮转（trace-prev.jsonl + trace-current.jsonl 均合法 JSONL 且体积受控）
///   4) 导出诊断报告（header + 脱敏 JSONL + 无原始敏感值 + 最多保留 5 份旧导出清理生效）
///   5) 物理内存查询与空闲 watchdog 启停不崩溃

@main
@MainActor
struct TestTraceLogMain {
    private static var passed = 0
    private static var failed = 0

    static func expect(_ condition: @autoclosure () -> Bool, _ message: String, line: Int = #line) {
        if condition() {
            passed += 1
        } else {
            failed += 1
            fputs("  ✗ [L\(line)] \(message)\n", stderr)
        }
    }

    static func main() {
        testRedaction()
        testSessionIDCorrelation()
        testRollingRotationAndJSONL()
        testExportAndRetention()
        testPhysicalMemoryAndWatchdog()

        print("[test-trace-log] passed=\(passed) failed=\(failed)")
        if failed > 0 {
            exit(1)
        }
    }

    // MARK: - 1. 隐私脱敏全覆盖

    static func testRedaction() {
        print("• testRedaction")
        let sensitiveKeys = [
            "text", "ocrText", "clipboard", "snippet", "query",
            "content", "prompt", "token", "secret", "password",
            "cookie", "authorization", "apiKey", "api_key",
            "copiedText", "userPassword", "authToken",
        ]
        for key in sensitiveKeys {
            let out = TraceLogRedactor.redactValue("super-sensitive-value", forKey: key)
            expect(out == "[REDACTED]", "key '\(key)' should be redacted, got '\(out)'")
        }

        // 窗口标题脱敏为 <len:N>，空串保持空串，owner / app / bundle 原样保留
        expect(TraceLogRedactor.redactValue("微信 - 张三", forKey: "title") == "<len:7>", "title redacted to len")
        expect(TraceLogRedactor.redactValue("秘密文档.docx", forKey: "windowTitle") == "<len:9>", "windowTitle redacted to len")
        expect(TraceLogRedactor.redactValue("内部报表", forKey: "docTitle") == "<len:4>", "docTitle redacted to len")
        expect(TraceLogRedactor.redactValue("", forKey: "title") == "", "empty title stays empty")

        // 非敏感字段保留
        expect(TraceLogRedactor.redactValue("Xcode", forKey: "owner") == "Xcode", "owner preserved")
        expect(TraceLogRedactor.redactValue("42", forKey: "freezeMs") == "42", "freezeMs preserved")
        expect(TraceLogRedactor.redactValue("true", forKey: "keyWin") == "true", "keyWin preserved")

        // 路径脱敏
        let pathOut = TraceLogRedactor.redactValue("/Users/alice/Documents/a.png", forKey: "path")
        expect(pathOut == "~/Documents/a.png", "user path redacted, got '\(pathOut)'")

        let multiPath = TraceLogRedactor.redactValue("from /Users/bob/a.png to /Users/charlie/Desktop/b.png", forKey: "info")
        expect(multiPath == "from ~/a.png to ~/Desktop/b.png", "multiple user paths redacted, got '\(multiPath)'")

        // 凭据特征脱敏（运行时拼装合成占位符，避免静态扫描误报）
        let fakeJWT = ["eyJ", "syntheticHeaderPart", ".", "syntheticPayloadPart"].joined()
        let fakeBearer = ["Bearer", "syntheticPlaceholderVal"].joined(separator: " ")
        let fakeSK = ["sk", "-", String(repeating: "0", count: 20)].joined()
        let fakeGHP = ["ghp", "_", String(repeating: "0", count: 16)].joined()
        let fakeGHO = ["gho", "_", String(repeating: "0", count: 16)].joined()
        let fakeXOXB = ["xoxb", "-", "synthetic", "-", "val"].joined()

        expect(TraceLogRedactor.redactValue(fakeJWT, forKey: "header") == "[REDACTED]", "JWT redacted")
        expect(TraceLogRedactor.redactValue(fakeBearer, forKey: "note") == "[REDACTED]", "Bearer redacted")
        expect(TraceLogRedactor.redactValue(fakeSK, forKey: "note") == "[REDACTED]", "sk- redacted")
        expect(TraceLogRedactor.redactValue(fakeGHP, forKey: "note") == "[REDACTED]", "ghp_ redacted")
        expect(TraceLogRedactor.redactValue(fakeGHO, forKey: "note") == "[REDACTED]", "gho_ redacted")
        expect(TraceLogRedactor.redactValue(fakeXOXB, forKey: "note") == "[REDACTED]", "xoxb- redacted")
        // 短 sk- 不误伤
        expect(TraceLogRedactor.redactValue("sk-short", forKey: "note") == "sk-short", "short sk- preserved")

        // 超长截断（> 240 字符加 …）
        let longValue = String(repeating: "a", count: 300)
        let truncated = TraceLogRedactor.redactValue(longValue, forKey: "note")
        expect(truncated.count == 241 && truncated.hasSuffix("…"), "long value truncated to 240 + ellipsis, got count=\(truncated.count)")
    }

    // MARK: - 2. 会话 sid 串联与重叠防互踩

    static func testSessionIDCorrelation() {
        print("• testSessionIDCorrelation")
        final class Collector: @unchecked Sendable {
            private let lock = NSLock()
            private var items: [TraceLogRecord] = []
            func add(_ record: TraceLogRecord) {
                lock.lock()
                items.append(record)
                lock.unlock()
            }
            func snapshot() -> [TraceLogRecord] {
                lock.lock()
                defer { lock.unlock() }
                return items
            }
        }
        let collector = Collector()
        Log.installSink { collector.add($0) }
        defer { Log.installSink(nil) }

        Log.event(.app, "before.session", ["k": "v"])
        let sid1 = Log.beginSession(prefix: "cap")
        expect(sid1.hasPrefix("cap-"), "sid1 prefix is cap-, got \(sid1)")
        expect(Log.activeSessionID == sid1, "activeSessionID equals sid1")

        Log.event(.overlay, "during.sid1", ["freezeMs": "15"])

        let sid2 = Log.beginSession(prefix: "rec")
        expect(sid2.hasPrefix("rec-") && sid2 != sid1, "sid2 differs from sid1")
        // 结束旧 sid1 不应清掉当前 sid2
        Log.endSession(sid1)
        expect(Log.activeSessionID == sid2, "ending stale sid1 must not clear sid2")

        Log.notice(.overlay, "during.sid2", ["durMs": "100"])
        Log.endSession(sid2)
        expect(Log.activeSessionID == nil, "ending current sid2 clears activeSessionID")

        Log.event(.app, "after.session")

        let records = collector.snapshot()
        expect(records.count == 4, "collected 4 records, got \(records.count)")
        if records.count == 4 {
            expect(records[0].sessionID == nil, "record before session has nil sid")
            expect(records[1].sessionID == sid1, "record during sid1 carries sid1")
            expect(records[2].sessionID == sid2 && records[2].level == "notice", "record during sid2 carries sid2")
            expect(records[3].sessionID == nil, "record after session has nil sid")
        }
    }

    // MARK: - 3. 滚动双文件轮转

    static func testRollingRotationAndJSONL() {
        print("• testRollingRotationAndJSONL")
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent("snapcut-trace-rot-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: tempDir) }

        let maxBytes = 1024
        let sink = LocalTraceLogSink(directory: tempDir, maxFileBytes: maxBytes)

        for i in 0..<60 {
            sink.append(TraceLogRecord(
                tsMs: 1_700_000_000_000 + Int64(i * 10),
                level: "info",
                category: "overlay",
                event: "overlay.tick",
                sessionID: "cap-0001",
                fields: [
                    "idx": "\(i)",
                    "owner": "Finder",
                    "payload": String(repeating: "x", count: 24),
                ]
            ))
        }
        sink.flushSync()

        let currentURL = tempDir.appendingPathComponent("trace-current.jsonl")
        let prevURL = tempDir.appendingPathComponent("trace-prev.jsonl")
        expect(fm.fileExists(atPath: currentURL.path), "trace-current.jsonl exists")
        expect(fm.fileExists(atPath: prevURL.path), "trace-prev.jsonl exists after rotation")

        for url in [prevURL, currentURL] {
            guard let data = try? Data(contentsOf: url),
                  let content = String(data: data, encoding: .utf8) else {
                expect(false, "failed to read \(url.lastPathComponent)")
                continue
            }
            expect(data.count <= maxBytes, "\(url.lastPathComponent) size \(data.count) <= \(maxBytes)")
            let lines = content.split(whereSeparator: \.isNewline)
            expect(!lines.isEmpty, "\(url.lastPathComponent) is non-empty")
            for line in lines {
                let parsed = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any]
                expect(parsed != nil, "valid JSONL line in \(url.lastPathComponent): \(line)")
                if let obj = parsed {
                    expect(obj["sid"] as? String == "cap-0001", "JSONL preserves sid")
                }
            }
        }
    }

    // MARK: - 4. 导出诊断报告与旧文件清理

    static func testExportAndRetention() {
        print("• testExportAndRetention")
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent("snapcut-trace-exp-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: tempDir) }

        let sink = LocalTraceLogSink(directory: tempDir, maxFileBytes: 64 * 1024)
        sink.append(TraceLogRecord(
            tsMs: 1_700_000_000_123,
            level: "notice",
            category: "overlay",
            event: "overlay.session.summary",
            sessionID: "cap-0042",
            fields: [
                "owner": "Safari",
                "title": "TopSecretWindowName",
                "ocrText": "CONFIDENTIAL_OCR_12345",
                "token": "MY_SECRET_VALUE_99999",
                "path": "/Users/secretuser/Desktop/shot.png",
                "freezeMs": "27",
            ]
        ))

        let headers = [
            "Snapcut: v0.9.9 (123)",
            "macOS: TestOS",
        ]

        var exportedURLs: [URL] = []
        for idx in 0..<7 {
            do {
                let url = try sink.writeDiagnosticReport(headerLines: headers + ["Run: \(idx)"])
                exportedURLs.append(url)
            } catch {
                expect(false, "export \(idx) threw: \(error)")
            }
        }

        guard let latest = exportedURLs.last,
              let report = try? String(contentsOf: latest, encoding: .utf8) else {
            expect(false, "failed to read latest exported report")
            return
        }

        expect(report.contains("=== Snapcut Local Diagnostic Report ==="), "report has banner")
        expect(report.contains("Snapcut: v0.9.9 (123)"), "report has header")
        expect(report.contains("--- Recent Trace Log (Redacted JSONL) ---"), "report has log section")
        expect(report.contains("overlay.session.summary"), "report contains summary event")
        expect(report.contains("\"owner\":\"Safari\""), "report preserves owner")
        expect(report.contains("\"freezeMs\":\"27\""), "report preserves freezeMs")
        expect(report.contains("~/Desktop/shot.png"), "report sanitizes home path")
        expect(report.contains("<len:19>"), "report redacts title to length")
        expect(!report.contains("TopSecretWindowName"), "raw title absent")
        expect(!report.contains("CONFIDENTIAL_OCR_12345"), "raw ocrText absent")
        expect(!report.contains("MY_SECRET_VALUE_99999"), "raw token absent")
        expect(!report.contains("/Users/secretuser/"), "raw username path absent")

        let exportsDir = tempDir.appendingPathComponent("Exports", isDirectory: true)
        let kept = (try? fm.contentsOfDirectory(at: exportsDir, includingPropertiesForKeys: nil))?
            .filter { $0.lastPathComponent.hasPrefix("Snapcut-Diagnostic-") && $0.pathExtension == "txt" } ?? []
        expect(kept.count == 5, "retention keeps at most 5 exports, got \(kept.count)")
    }

    // MARK: - 5. 物理内存查询与 watchdog 启停

    static func testPhysicalMemoryAndWatchdog() {
        print("• testPhysicalMemoryAndWatchdog")
        let physMB = LocalTraceLogSink.readPhysicalMemoryMB()
        expect(physMB >= 0, "physical memory MB should be non-negative, got \(physMB)")

        let watchdog = SessionHitchWatchdog()
        watchdog.start(sessionID: "cap-test")
        let metrics = watchdog.stop()
        expect(metrics.hitchCount >= 0 && metrics.maxHitchMs >= 0, "watchdog stop returns valid metrics")
    }
}
