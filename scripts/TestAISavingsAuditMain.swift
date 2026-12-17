import Foundation

/// AI 省流审计纯 Core 领域模型验证入口。
/// 由 `scripts/test-ai-savings-audit.sh` 在 Release (-O) + Debug (-Onone) 双口径下以 Swift 6 编译运行。
@main
struct TestAISavingsAuditMain {
    static func main() {
        do {
            try test1AppendDedupBucketsAndCaps()
            try test2PatchOriginalBytesIdempotency()
            try test3PeriodFilteringAndBoundaries()
            try test4FormatterTokensBytesAndToast()
            try test5CodableRoundTripAndLegacyFallback()
            try test6ClearAllAndRecordProperties()
            print("[TestAISavingsAudit] ALL PASS ✅")
        } catch {
            print("[TestAISavingsAudit] FAILED ❌: \(error)")
            exit(1)
        }
    }

    // MARK: - 场景 1：append、按 id 去重、日桶聚合、100 条上限与 365 天上限

    static func test1AppendDedupBucketsAndCaps() throws {
        print("[TestAISavingsAudit] 场景1: append + 去重 + 日聚合 + 100/365 上限")

        let calendar = makeUTCCalendar()
        let baseDate = makeUTCDate(year: 2026, month: 12, day: 16, hour: 10, minute: 0, calendar: calendar)

        var ledger = AISavingsAuditLedger()

        let r1 = AISavingsRecord(
            id: "rec-1",
            timestamp: baseDate,
            channel: .direct,
            targetHostName: "Cursor",
            targetBundleID: "com.todesktop.230313mzl4w4u92",
            tier: .standard,
            originalWidth: 2880,
            originalHeight: 1800,
            optimizedWidth: 1440,
            optimizedHeight: 900,
            originalBytes: 1_200_000,
            optimizedBytes: 180_000,
            originalTokens: 6912,
            optimizedTokens: 1728,
            itemCount: 1
        )
        let r2 = AISavingsRecord(
            id: "rec-2",
            timestamp: baseDate.addingTimeInterval(60),
            channel: .mcp,
            targetHostName: "MCP",
            tier: .compact,
            originalWidth: 2000,
            originalHeight: 1000,
            optimizedWidth: 1000,
            optimizedHeight: 500,
            originalBytes: nil,
            optimizedBytes: 80_000,
            originalTokens: 2667,
            optimizedTokens: 667,
            itemCount: 1
        )

        ledger.append(r1, calendar: calendar)
        // 相同 ID 重复写入应被幂等忽略
        ledger.append(r1, calendar: calendar)
        ledger.append(r2, calendar: calendar)

        try expectEqual(ledger.recentRecords.count, 2, "去重后 recentRecords 为 2 条")
        try expectEqual(ledger.recentRecords[0].id, "rec-2", "recentRecords 按时间降序排列")
        try expectEqual(ledger.recentRecords[1].id, "rec-1", "较早记录在后")

        try expectEqual(ledger.dailyBuckets.count, 1, "同一天聚合为 1 个日桶")
        let bucket = ledger.dailyBuckets[0]
        try expectEqual(bucket.dayKey, "2026-12-16", "dayKey 格式为 YYYY-MM-DD")
        try expectEqual(bucket.deliveryCount, 2, "deliveryCount 为 2")
        try expectEqual(bucket.originalTokens, 6912 + 2667, "originalTokens 累加")
        try expectEqual(bucket.optimizedTokens, 1728 + 667, "optimizedTokens 累加")
        try expectEqual(bucket.totalOptimizedBytes, 180_000 + 80_000, "totalOptimizedBytes 包含全部记录")
        try expectEqual(bucket.measuredOriginalBytes, 1_200_000, "measuredOriginalBytes 仅计入 originalBytes 非空记录")
        try expectEqual(bucket.measuredOptimizedBytes, 180_000, "measuredOptimizedBytes 仅计入 originalBytes 非空记录")
        try expectEqual(bucket.channelCounts["direct"], 1, "direct 计数 1")
        try expectEqual(bucket.channelCounts["mcp"], 1, "mcp 计数 1")

        // 验证 100 条 recentRecords 环形上限与 365 天 dailyBuckets 上限
        var capLedger = AISavingsAuditLedger()
        let startDay = makeUTCDate(year: 2025, month: 1, day: 1, hour: 12, minute: 0, calendar: calendar)
        for dayOffset in 0..<380 {
            let d = calendar.date(byAdding: .day, value: dayOffset, to: startDay)!
            let rec = AISavingsRecord(
                id: "cap-\(dayOffset)",
                timestamp: d,
                channel: .paste,
                targetHostName: "Claude",
                tier: .standard,
                originalWidth: 1000,
                originalHeight: 1000,
                optimizedWidth: 1000,
                optimizedHeight: 1000,
                originalBytes: 10_000,
                optimizedBytes: 5_000,
                originalTokens: 1334,
                optimizedTokens: 1334
            )
            capLedger.append(rec, calendar: calendar)
        }

        try expectEqual(capLedger.recentRecords.count, AISavingsAuditLedger.maxRecentRecords, "recentRecords 上限为 100")
        try expectEqual(capLedger.recentRecords.first?.id, "cap-379", "最新一条保留在首位")
        try expectEqual(capLedger.recentRecords.last?.id, "cap-280", "仅保留最近 100 条")
        try expectEqual(capLedger.dailyBuckets.count, AISavingsAuditLedger.maxDailyBuckets, "dailyBuckets 上限为 365")
        try expectEqual(
            capLedger.dailyBuckets.first?.dayKey,
            AISavingsAuditLedger.dayKey(
                for: calendar.date(byAdding: .day, value: 15, to: startDay)!,
                calendar: calendar
            ),
            "最早超出 365 天的桶被裁剪"
        )
        try expectEqual(
            capLedger.dailyBuckets.last?.dayKey,
            AISavingsAuditLedger.dayKey(
                for: calendar.date(byAdding: .day, value: 379, to: startDay)!,
                calendar: calendar
            ),
            "最新一天桶保留在末尾"
        )
    }

    // MARK: - 场景 2：patchOriginalBytes 幂等回填

    static func test2PatchOriginalBytesIdempotency() throws {
        print("[TestAISavingsAudit] 场景2: patchOriginalBytes 幂等性")

        let calendar = makeUTCCalendar()
        let day = makeUTCDate(year: 2026, month: 12, day: 16, hour: 9, minute: 30, calendar: calendar)
        var ledger = AISavingsAuditLedger()

        let pendingRecord = AISavingsRecord(
            id: "patch-1",
            timestamp: day,
            channel: .drag,
            targetHostName: "Antigravity",
            tier: .standard,
            originalWidth: 2000,
            originalHeight: 1200,
            optimizedWidth: 1568,
            optimizedHeight: 941,
            originalBytes: nil,
            optimizedBytes: 150_000,
            originalTokens: 3200,
            optimizedTokens: 1968
        )
        ledger.append(pendingRecord, calendar: calendar)

        try expectEqual(ledger.dailyBuckets[0].measuredOriginalBytes, 0, "回填前 measuredOriginalBytes 为 0")
        try expectEqual(ledger.dailyBuckets[0].measuredOptimizedBytes, 0, "回填前 measuredOptimizedBytes 为 0")
        try expectEqual(ledger.dailyBuckets[0].totalOptimizedBytes, 150_000, "totalOptimizedBytes 已计入 150_000")

        // 首次回填（测试 originalBytes 小于 optimizedBytes 时按 max(orig, opt) 兜底对齐）
        let firstPatched = ledger.patchOriginalBytes(recordID: "patch-1", originalBytes: 900_000, calendar: calendar)
        try expectTrue(firstPatched, "首次回填应返回 true")
        try expectOptionalEqual(ledger.recentRecords[0].originalBytes, 900_000, "recentRecords 更新 originalBytes")
        try expectEqual(ledger.dailyBuckets[0].measuredOriginalBytes, 900_000, "日桶 measuredOriginalBytes 更新")
        try expectEqual(ledger.dailyBuckets[0].measuredOptimizedBytes, 150_000, "日桶 measuredOptimizedBytes 更新")

        // 第二次回填应幂等忽略
        let secondPatched = ledger.patchOriginalBytes(recordID: "patch-1", originalBytes: 1_500_000, calendar: calendar)
        try expectEqual(secondPatched, false, "重复回填同一记录应返回 false")
        try expectOptionalEqual(ledger.recentRecords[0].originalBytes, 900_000, "originalBytes 不被覆盖")
        try expectEqual(ledger.dailyBuckets[0].measuredOriginalBytes, 900_000, "日桶 measuredOriginalBytes 不重复累加")

        // 不存在的 recordID 返回 false
        let missingPatched = ledger.patchOriginalBytes(recordID: "non-existent", originalBytes: 500_000, calendar: calendar)
        try expectEqual(missingPatched, false, "不存在的记录回填返回 false")
    }

    // MARK: - 场景 3：周期过滤（today / last7Days / allTime 与边界 -6 vs -7）

    static func test3PeriodFilteringAndBoundaries() throws {
        print("[TestAISavingsAudit] 场景3: 周期过滤与边界 (-6 天包含, -7 天排除)")

        let calendar = makeUTCCalendar()
        let now = makeUTCDate(year: 2026, month: 12, day: 16, hour: 18, minute: 0, calendar: calendar)
        let dayMinus6 = calendar.date(byAdding: .day, value: -6, to: now)! // 2026-12-10
        let dayMinus7 = calendar.date(byAdding: .day, value: -7, to: now)! // 2026-12-09

        var ledger = AISavingsAuditLedger()
        ledger.append(
            AISavingsRecord(
                id: "today-rec",
                timestamp: now,
                channel: .direct,
                targetHostName: "Cursor",
                tier: .standard,
                originalWidth: 2000,
                originalHeight: 1000,
                optimizedWidth: 1000,
                optimizedHeight: 500,
                originalBytes: 400_000,
                optimizedBytes: 100_000,
                originalTokens: 1000,
                optimizedTokens: 250
            ),
            calendar: calendar
        )
        ledger.append(
            AISavingsRecord(
                id: "minus-6-rec",
                timestamp: dayMinus6,
                channel: .storyboard,
                targetHostName: "Codex",
                tier: .compact,
                originalWidth: 2000,
                originalHeight: 1000,
                optimizedWidth: 1000,
                optimizedHeight: 500,
                originalBytes: 200_000,
                optimizedBytes: 50_000,
                originalTokens: 1000,
                optimizedTokens: 500
            ),
            calendar: calendar
        )
        ledger.append(
            AISavingsRecord(
                id: "minus-7-rec",
                timestamp: dayMinus7,
                channel: .mcp,
                targetHostName: "MCP",
                tier: .standard,
                originalWidth: 2000,
                originalHeight: 1000,
                optimizedWidth: 1000,
                optimizedHeight: 500,
                originalBytes: 800_000,
                optimizedBytes: 100_000,
                originalTokens: 2000,
                optimizedTokens: 250
            ),
            calendar: calendar
        )

        // .today
        let todaySummary = ledger.summary(for: .today, now: now, calendar: calendar)
        let todayRecords = ledger.filteredRecords(for: .today, now: now, calendar: calendar)
        try expectEqual(todaySummary.deliveryCount, 1, ".today 仅统计今日 1 条")
        try expectEqual(todaySummary.savedTokens, 750, ".today 节省 750 tok")
        try expectEqual(todaySummary.tokenSavedPercent, 75, ".today 省 75%")
        try expectApprox(todaySummary.deliveredRatio, 0.25, ".today 投递比 0.25")
        try expectEqual(todaySummary.savedBytes, 300_000, ".today 省 300_000 B")
        try expectEqual(todaySummary.byteSavedPercent, 75, ".today 体积省 75%")
        try expectEqual(todayRecords.map(\.id), ["today-rec"], ".today 明细仅包含今日")

        // .last7Days (含 today 与 day -6，排除 day -7)
        let last7Summary = ledger.summary(for: .last7Days, now: now, calendar: calendar)
        let last7Records = ledger.filteredRecords(for: .last7Days, now: now, calendar: calendar)
        try expectEqual(last7Summary.deliveryCount, 2, ".last7Days 包含今日和 -6 天共 2 条")
        try expectEqual(last7Summary.originalTokens, 2000, ".last7Days originalTokens = 2000")
        try expectEqual(last7Summary.optimizedTokens, 750, ".last7Days optimizedTokens = 750")
        try expectEqual(last7Summary.savedTokens, 1250, ".last7Days savedTokens = 1250")
        try expectEqual(last7Summary.channelCounts[.direct], 1, ".last7Days direct = 1")
        try expectEqual(last7Summary.channelCounts[.storyboard], 1, ".last7Days storyboard = 1")
        try expectOptionalEqual(last7Summary.channelCounts[.mcp], nil, ".last7Days 排除 -7 天 mcp")
        try expectEqual(last7Records.map(\.id), ["today-rec", "minus-6-rec"], ".last7Days 边界精确")

        // .allTime
        let allSummary = ledger.summary(for: .allTime, now: now, calendar: calendar)
        let allRecords = ledger.filteredRecords(for: .allTime, now: now, calendar: calendar)
        try expectEqual(allSummary.deliveryCount, 3, ".allTime 包含全部 3 条")
        try expectEqual(allSummary.originalTokens, 4000, ".allTime originalTokens = 4000")
        try expectEqual(allSummary.optimizedTokens, 1000, ".allTime optimizedTokens = 1000")
        try expectEqual(allSummary.savedTokens, 3000, ".allTime savedTokens = 3000")
        try expectEqual(allRecords.map(\.id), ["today-rec", "minus-6-rec", "minus-7-rec"], ".allTime 返回全部记录")
    }

    // MARK: - 场景 4：AISavingsFormatter

    static func test4FormatterTokensBytesAndToast() throws {
        print("[TestAISavingsAudit] 场景4: AISavingsFormatter 格式化与 Toast 文案")

        try expectEqual(AISavingsFormatter.formatTokens(0), "0", "0 tok")
        try expectEqual(AISavingsFormatter.formatTokens(820), "820", "820 tok")
        try expectEqual(AISavingsFormatter.formatTokens(2_100), "2.1K", "2100 -> 2.1K")
        try expectEqual(AISavingsFormatter.formatTokens(31_400), "31.4K", "31400 -> 31.4K")
        try expectEqual(AISavingsFormatter.formatTokens(1_250_000), "1.25M", "1250000 -> 1.25M")

        try expectEqual(AISavingsFormatter.formatBytes(512), "512 B", "512 B")
        try expectEqual(AISavingsFormatter.formatBytes(184 * 1024), "184 KB", "184 KB")
        try expectEqual(
            AISavingsFormatter.formatBytes(Int((2.4 * 1024.0 * 1024.0).rounded())),
            "2.4 MB",
            "2.4 MB"
        )
        try expectEqual(
            AISavingsFormatter.formatBytes(Int((1.12 * 1024.0 * 1024.0 * 1024.0).rounded())),
            "1.12 GB",
            "1.12 GB"
        )

        // 省流 >= 5%
        let savedToast = AISavingsFormatter.formatDeliveryToast(
            hostName: "Cursor",
            countPrefix: "",
            optimizedBytes: 184 * 1024,
            originalTokens: 4_000,
            optimizedTokens: 1_000
        )
        try expectEqual(
            savedToast,
            "已发给 Cursor · 184 KB（省 75% · -3.0K tok）",
            "省流 >= 5% Toast 格式"
        )

        // 多图 countPrefix + 无缩放回退（< 5%）
        let smallToast = AISavingsFormatter.formatDeliveryToast(
            hostName: "Claude",
            countPrefix: "3 张 · ",
            optimizedBytes: 512,
            originalTokens: 820,
            optimizedTokens: 820
        )
        try expectEqual(
            smallToast,
            "已发给 Claude（3 张 · 512 B · ~820 tok）",
            "无省流时回退显示估算 tok"
        )
    }

    // MARK: - 场景 5：Codable 往返与旧版部分字段兼容解码

    static func test5CodableRoundTripAndLegacyFallback() throws {
        print("[TestAISavingsAudit] 场景5: Codable 往返与向后兼容解码")

        let calendar = makeUTCCalendar()
        let t = makeUTCDate(year: 2026, month: 12, day: 16, hour: 12, minute: 0, calendar: calendar)

        var ledger = AISavingsAuditLedger()
        ledger.append(
            AISavingsRecord(
                id: "codable-1",
                timestamp: t,
                channel: .storyboard,
                targetHostName: "Antigravity",
                targetBundleID: "com.google.antigravity",
                tier: .compact,
                originalWidth: 1920,
                originalHeight: 1080,
                optimizedWidth: 1024,
                optimizedHeight: 576,
                originalBytes: 600_000,
                optimizedBytes: 120_000,
                originalTokens: 2765,
                optimizedTokens: 787,
                itemCount: 6
            ),
            calendar: calendar
        )

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601

        let encodedData = try encoder.encode(ledger)
        let decodedLedger = try decoder.decode(AISavingsAuditLedger.self, from: encodedData)
        try expectEqual(decodedLedger, ledger, "ISO8601 完整账本 Codable 往返一致")

        // 空 JSON 与部分缺失字段解码兼容
        let emptyLedger = try JSONDecoder().decode(AISavingsAuditLedger.self, from: Data("{}".utf8))
        try expectEqual(emptyLedger.version, 1, "空 JSON version 默认为 1")
        try expectEqual(emptyLedger.dailyBuckets, [], "空 JSON dailyBuckets 为空")
        try expectEqual(emptyLedger.recentRecords, [], "空 JSON recentRecords 为空")

        let partialRecordJSON = Data(#"{"id":"legacy-1","optimizedBytes":4096,"originalTokens":1000,"optimizedTokens":200}"#.utf8)
        let partialRecord = try JSONDecoder().decode(AISavingsRecord.self, from: partialRecordJSON)
        try expectEqual(partialRecord.id, "legacy-1", "保留已知 id")
        try expectEqual(partialRecord.channel, .direct, "缺失 channel 回落 .direct")
        try expectEqual(partialRecord.tier, .standard, "缺失 tier 回落 .standard")
        try expectEqual(partialRecord.itemCount, 1, "缺失 itemCount 回落 1")
        try expectOptionalEqual(partialRecord.originalBytes, nil, "缺失 originalBytes 为 nil")
        try expectEqual(partialRecord.savedTokens, 800, "savedTokens 正确计算")
        try expectEqual(partialRecord.tokenSavedPercent, 80, "tokenSavedPercent 正确计算")

        let partialBucketJSON = Data(#"{"dayKey":"2026-12-01"}"#.utf8)
        let partialBucket = try JSONDecoder().decode(AISavingsDailyBucket.self, from: partialBucketJSON)
        try expectEqual(partialBucket.dayKey, "2026-12-01", "保留 dayKey")
        try expectEqual(partialBucket.deliveryCount, 0, "缺失计数字段回落 0")
        try expectEqual(partialBucket.channelCounts, [:], "缺失 channelCounts 回落空字典")
    }

    // MARK: - 场景 6：clearAll 与枚举/记录属性

    static func test6ClearAllAndRecordProperties() throws {
        print("[TestAISavingsAudit] 场景6: clearAll 与枚举/记录计算属性")

        try expectEqual(AISavingsChannel.direct.displayName, "直发", "direct displayName")
        try expectEqual(AISavingsChannel.paste.displayName, "粘贴", "paste displayName")
        try expectEqual(AISavingsChannel.drag.displayName, "拖拽", "drag displayName")
        try expectEqual(AISavingsChannel.storyboard.displayName, "分镜", "storyboard displayName")
        try expectEqual(AISavingsChannel.mcp.displayName, "MCP", "mcp displayName")

        try expectEqual(AISavingsPeriod.today.title, "今日", "today title")
        try expectEqual(AISavingsPeriod.last7Days.title, "近 7 天", "last7Days title")
        try expectEqual(AISavingsPeriod.allTime.title, "累计", "allTime title")

        let recordNoBytes = AISavingsRecord(
            channel: .direct,
            targetHostName: "Cursor",
            tier: .standard,
            originalWidth: 1000,
            originalHeight: 1000,
            optimizedWidth: 1000,
            optimizedHeight: 1000,
            originalBytes: nil,
            optimizedBytes: 100_000,
            originalTokens: 1000,
            optimizedTokens: 1000
        )
        try expectEqual(recordNoBytes.savedBytes, 0, "originalBytes=nil 时 savedBytes=0")
        try expectOptionalEqual(recordNoBytes.byteSavedPercent, nil, "originalBytes=nil 时 byteSavedPercent=nil")
        try expectEqual(recordNoBytes.tokenSavedPercent, 0, "无省流时 tokenSavedPercent=0")

        var ledger = AISavingsAuditLedger()
        ledger.append(recordNoBytes)
        try expectEqual(ledger.dailyBuckets.count, 1, "clearAll 前有 1 个桶")
        try expectEqual(ledger.recentRecords.count, 1, "clearAll 前有 1 条记录")

        ledger.clearAll()
        try expectEqual(ledger.dailyBuckets, [], "clearAll 清空 dailyBuckets")
        try expectEqual(ledger.recentRecords, [], "clearAll 清空 recentRecords")
        try expectEqual(ledger.summary(for: .allTime), .empty, "clearAll 后 summary 为 empty")
    }

    // MARK: - 日期与断言工具

    static func makeUTCCalendar() -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        return calendar
    }

    static func makeUTCDate(
        year: Int,
        month: Int,
        day: Int,
        hour: Int,
        minute: Int,
        calendar: Calendar
    ) -> Date {
        var comps = DateComponents()
        comps.year = year
        comps.month = month
        comps.day = day
        comps.hour = hour
        comps.minute = minute
        comps.second = 0
        comps.timeZone = calendar.timeZone
        return calendar.date(from: comps)!
    }

    enum Failure: Error, CustomStringConvertible {
        case message(String)
        var description: String {
            switch self {
            case .message(let text): return text
            }
        }
    }

    static func expectTrue(_ condition: Bool, _ label: String) throws {
        guard condition else { throw Failure.message("\(label)：期望 true，实际 false") }
    }

    static func expectEqual<T: Equatable>(_ actual: T, _ expected: T, _ label: String) throws {
        guard actual == expected else {
            throw Failure.message("\(label)：期望 \(expected)，实际 \(actual)")
        }
    }

    static func expectOptionalEqual<T: Equatable>(_ actual: T?, _ expected: T?, _ label: String) throws {
        guard actual == expected else {
            throw Failure.message(
                "\(label)：期望 \(expected.map { "\($0)" } ?? "nil")，实际 \(actual.map { "\($0)" } ?? "nil")"
            )
        }
    }

    static func expectApprox(
        _ actual: Double,
        _ expected: Double,
        _ label: String,
        accuracy: Double = 0.0001
    ) throws {
        guard abs(actual - expected) <= accuracy else {
            throw Failure.message("\(label)：期望 \(expected)（±\(accuracy)），实际 \(actual)")
        }
    }
}
