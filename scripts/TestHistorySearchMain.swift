import CoreGraphics
import Foundation

/// 视觉记忆库星标置顶 + 来源 App 过滤的纯 Core 验证入口（不依赖 App / AppKit / HistoryStore）。
/// 由 scripts/test-history-search.sh 编译运行：
/// RGBAColor.swift + AnnotationModel.swift + HistoryRecord.swift + 本文件。
///
/// 覆盖：星标严格置顶排序 / 有检索词时 score 优先且同分星标优先 / `@star`·`@星标` 语法 /
/// `@App` 大小写不敏感子串 / 胶囊 `sourceApp` 精确匹配 / 胶囊与 `@` 语法叠加 /
/// 既有 `filter(_:query:)` 零回归等价 / `appFacets` 排序与截断 / Codable 旧数据兼容 /
/// 非星标 LRU 淘汰保护（含星标 200 硬上限）/ 可重编 sidecar 星标优先保留 /
/// 按时间自动清理（7 天临界点 / 星标永免）/ `HistoryAutoCleanDays` 配置兼容。
@main
struct TestHistorySearchMain {

    // MARK: - 入口

    static func main() {
        do {
            try test1BrowseModePinsStarred()
            try test2StarSyntaxFiltersStarred()
            try test3AppTokenSubstringMatch()
            try test4CapsuleSourceAppIsExactMatch()
            try test5CapsuleAndTokenCombine()
            try test6ScoreOrderingWithStarredTieBreak()
            try test7LegacyQueryEntryIsEquivalent()
            try test8AppFacetsOrderingAndLimit()
            try test9CodableBackwardCompatibility()
            try test10RetentionProtectsStarred()
            try test11RetentionStarredHardLimit()
            try test12SidecarEvictionPrefersStarred()
            try test13EdgeCases()
            try test14ExpiredRecordIDsByDays()
            try test15AutoCleanDaysConfigCompat()
            try test16SourceBundleIDCompatAndFilter()
            try test17AnnotationTextAndRegionOCRCodabilityAndSearch()
            print("[TestHistorySearch] ALL PASS ✅")
        } catch {
            print("[TestHistorySearch] FAILED ❌: \(error)")
            exit(1)
        }
    }

    // MARK: - 场景 1：纯浏览态星标严格置顶

    static func test1BrowseModePinsStarred() throws {
        print("[TestHistorySearch] 场景1: 纯浏览态星标严格置顶，组内按时间降序")

        let base = Date(timeIntervalSince1970: 1_700_000_000)
        let records = [
            // 新 → 旧：old-starred 最老，但星标要置顶
            record("new", base.addingTimeInterval(300), app: "Xcode"),
            record("mid", base.addingTimeInterval(200), app: "Xcode"),
            record("star-old", base.addingTimeInterval(100), app: "Chrome", starred: true),
            record("star-mid", base.addingTimeInterval(150), app: "大象", starred: true),
            record("old", base, app: "Xcode"),
        ]

        let ids = self.ids(HistorySearch.filter(records, criteria: HistoryFilterCriteria()))
        try expectEqual(
            ids,
            ["star-mid", "star-old", "new", "mid", "old"],
            "星标组（时间降序）在前，非星标组（时间降序）在后"
        )

        // 星标但无普通词：snippet 仍取 OCR 首段，score 归零
        let matches = HistorySearch.filter(records, criteria: HistoryFilterCriteria())
        try expectEqual(matches.first?.score, 0, "浏览态不打分")
        try expectEqual(matches.first?.record.ocrText, "ocr star-mid", "浏览态摘要来自 OCR 文本")
    }

    // MARK: - 场景 2：`@star` / `@星标` 语法

    static func test2StarSyntaxFiltersStarred() throws {
        print("[TestHistorySearch] 场景2: @star / @星标 开启星标过滤")

        let base = Date(timeIntervalSince1970: 1_700_000_000)
        let records = [
            record("a", base.addingTimeInterval(30), app: "Xcode", starred: true),
            record("b", base.addingTimeInterval(20), app: "Xcode"),
            record("c", base.addingTimeInterval(10), app: "Chrome", starred: true),
        ]

        for query in ["@star", "@STAR", "@星标", "@star  "] {
            let ids = self.ids(HistorySearch.filter(records, query: query))
            try expectEqual(ids, ["a", "c"], "`\(query)` 只返回星标条目（时间降序）")
        }

        // criteria.starredOnly 与 @star 等价
        let criteriaIDs = self.ids(
            HistorySearch.filter(records, criteria: HistoryFilterCriteria(starredOnly: true))
        )
        try expectEqual(criteriaIDs, ["a", "c"], "criteria.starredOnly 等价于 @star")

        // @star 与普通词叠加：星标 + 关键词命中
        let combined = self.ids(HistorySearch.filter(records, query: "@star ocr"))
        try expectEqual(combined, ["a", "c"], "@star + 普通词仍只取星标")
        let narrowed = self.ids(HistorySearch.filter(records, query: "@star chrome"))
        try expectEqual(narrowed, ["c"], "@star + 来源词收窄到单个 App")
    }

    // MARK: - 场景 3：`@App` 子串匹配（大小写不敏感）

    static func test3AppTokenSubstringMatch() throws {
        print("[TestHistorySearch] 场景3: @App 大小写不敏感子串匹配 + 与普通词叠加")

        let base = Date(timeIntervalSince1970: 1_700_000_000)
        let records = [
            record("chrome-hit", base.addingTimeInterval(30), app: "Google Chrome", ocr: "Error 502 报错"),
            record("chrome-miss", base.addingTimeInterval(20), app: "Google Chrome", ocr: "登录页正常"),
            record("xcode", base.addingTimeInterval(10), app: "Xcode", ocr: "Error 502 报错"),
            record("no-app", base, app: nil, ocr: "Error 502 报错"),
        ]

        let chromeOnly = self.ids(HistorySearch.filter(records, query: "@chrome"))
        try expectEqual(chromeOnly, ["chrome-hit", "chrome-miss"], "@chrome 子串命中 Google Chrome")

        // 关键词与 @App 同时命中：同 App 内的普通词匹配
        let both = self.ids(HistorySearch.filter(records, query: "@chrome 报错"))
        try expectEqual(both, ["chrome-hit"], "@App + 普通词交集")

        // @App 不命中任何来源时结果为空（不能退化为普通词）
        let none = self.ids(HistorySearch.filter(records, query: "@safari 报错"))
        try expectTrue(none.isEmpty, "@safari 无来源匹配 ⇒ 空结果")

        // 多个 @App token 取交集
        let intersection = self.ids(HistorySearch.filter(records, query: "@google @chrome"))
        try expectEqual(intersection, ["chrome-hit", "chrome-miss"], "多个 @App 取交集")
    }

    // MARK: - 场景 4：胶囊选中的 sourceApp 是精确匹配

    static func test4CapsuleSourceAppIsExactMatch() throws {
        print("[TestHistorySearch] 场景4: 胶囊 sourceApp 精确匹配（大小写不敏感，非子串）")

        let base = Date(timeIntervalSince1970: 1_700_000_000)
        let records = [
            record("chrome", base.addingTimeInterval(30), app: "Chrome"),
            record("chrome-beta", base.addingTimeInterval(20), app: "Chrome Beta"),
            record("xcode", base.addingTimeInterval(10), app: "Xcode"),
        ]

        let exact = self.ids(
            HistorySearch.filter(records, criteria: HistoryFilterCriteria(sourceApp: "chrome"))
        )
        try expectEqual(exact, ["chrome"], "精确匹配不吞 Chrome Beta")

        let missing = self.ids(
            HistorySearch.filter(records, criteria: HistoryFilterCriteria(sourceApp: "Safari"))
        )
        try expectTrue(missing.isEmpty, "胶囊选了库里没有的 App ⇒ 空结果")

        // 空白包裹的 sourceApp 视为无效条件（不把整个库清空）
        let blank = self.ids(
            HistorySearch.filter(records, criteria: HistoryFilterCriteria(sourceApp: "   "))
        )
        try expectEqual(blank, ["chrome", "chrome-beta", "xcode"], "空白 sourceApp 视为无条件")
    }

    // MARK: - 场景 5：胶囊（★ 星标）与胶囊（App）叠加

    static func test5CapsuleAndTokenCombine() throws {
        print("[TestHistorySearch] 场景5: ★ 星标 + 某 App 叠加 = 该 App 下的星标截图")

        let base = Date(timeIntervalSince1970: 1_700_000_000)
        let records = [
            record("chrome-star", base.addingTimeInterval(40), app: "Chrome", starred: true),
            record("chrome-plain", base.addingTimeInterval(30), app: "Chrome"),
            record("xcode-star", base.addingTimeInterval(20), app: "Xcode", starred: true),
            record("xcode-plain", base.addingTimeInterval(10), app: "Xcode"),
        ]

        let both = self.ids(
            HistorySearch.filter(
                records,
                criteria: HistoryFilterCriteria(starredOnly: true, sourceApp: "Chrome")
            )
        )
        try expectEqual(both, ["chrome-star"], "星标 + App 胶囊叠加取交集")

        // 胶囊 App + 搜索框 @star 也叠加
        let capsuleWithToken = self.ids(
            HistorySearch.filter(
                records,
                criteria: HistoryFilterCriteria(query: "@star", sourceApp: "Xcode")
            )
        )
        try expectEqual(capsuleWithToken, ["xcode-star"], "胶囊 App + @star 叠加")

        // 全部（无过滤）回到完整列表（星标置顶）
        let all = self.ids(HistorySearch.filter(records, criteria: HistoryFilterCriteria()))
        try expectEqual(
            all,
            ["chrome-star", "xcode-star", "chrome-plain", "xcode-plain"],
            "点「全部」恢复完整列表"
        )
    }

    // MARK: - 场景 6：有普通词时 score 优先，同分星标优先

    static func test6ScoreOrderingWithStarredTieBreak() throws {
        print("[TestHistorySearch] 场景6: score 降序，同分星标优先，再按时间降序")

        let base = Date(timeIntervalSince1970: 1_700_000_000)
        let records = [
            // 同分（只命中 OCR 一次）：新的非星标在前，旧的星标靠后 —— 星标要把同分组里的位置前提
            record("plain-new", base.addingTimeInterval(100), app: "Xcode", ocr: "报错 面板"),
            record("star-old", base.addingTimeInterval(50), app: "Xcode", ocr: "报错 面板", starred: true),
            // 高分：来源 App 命中（+30）叠加 OCR（+20）
            record("app-hit", base.addingTimeInterval(10), app: "Chrome 报错", ocr: "报错 面板"),
        ]

        let matches = HistorySearch.filter(records, query: "报错")
        try expectEqual(
            self.ids(matches),
            ["app-hit", "star-old", "plain-new"],
            "高分优先，同分星标置顶"
        )
        try expectTrue(matches[0].score > matches[1].score, "app-hit 分数更高")

        // 星标与非星标同分时星标在前，且非星标之间仍按时间降序
        let sameScore = HistorySearch.filter(records, criteria: HistoryFilterCriteria(query: "面板"))
        try expectEqual(
            self.ids(sameScore),
            ["star-old", "plain-new", "app-hit"],
            "同分星标优先（app-hit 时间最旧排最后）"
        )
    }

    // MARK: - 场景 7：既有 `filter(_:query:)` 零回归

    static func test7LegacyQueryEntryIsEquivalent() throws {
        print("[TestHistorySearch] 场景7: 既有 query 入口等价于 criteria(query:)")

        let base = Date(timeIntervalSince1970: 1_700_000_000)
        let records = [
            record("a", base.addingTimeInterval(300), app: "Xcode", ocr: "编译失败 error", width: 3024, height: 1964),
            record("b", base.addingTimeInterval(200), app: "Google Chrome", ocr: "登录页"),
            record("c", base.addingTimeInterval(100), app: "大象", ocr: "老板说：明天上线"),
            record("d", base, app: nil, ocr: "3024x1964 截图"),
        ]

        for query in ["", "xcode", "error", "3024", "大象 明天", "google ch", "1964"] {
            let legacy = HistorySearch.filter(records, query: query)
            let modern = HistorySearch.filter(records, criteria: HistoryFilterCriteria(query: query))
            try expectEqual(self.ids(legacy), self.ids(modern), "`\(query)` 两入口结果一致")
            try expectEqual(
                legacy.map(\.score),
                modern.map(\.score),
                "`\(query)` 两入口分数一致"
            )
        }

        // 无匹配词时不再“返回全量”，这是既有语义（关键词必须至少命中一维）
        let noHit = HistorySearch.filter(records, query: "不存在的内容")
        try expectTrue(noHit.isEmpty, "无命中 ⇒ 空结果")
    }

    // MARK: - 场景 8：appFacets 排序

    static func test8AppFacetsOrderingAndLimit() throws {
        print("[TestHistorySearch] 场景8: appFacets 按次数降序、同数按最近时间降序、前 N 截断")

        let base = Date(timeIntervalSince1970: 1_700_000_000)
        var records: [HistoryRecord] = []
        // Chrome 3 条（最新时间 base+300）
        records.append(record("c1", base.addingTimeInterval(300), app: "Chrome"))
        records.append(record("c2", base.addingTimeInterval(200), app: "Chrome"))
        records.append(record("c3", base.addingTimeInterval(100), app: "chrome"))
        // Xcode 3 条（最新时间 base+250）—— 同数但更早，排在 Chrome 后
        records.append(record("x1", base.addingTimeInterval(250), app: "Xcode"))
        records.append(record("x2", base.addingTimeInterval(150), app: "Xcode"))
        records.append(record("x3", base.addingTimeInterval(50), app: "Xcode"))
        // 大象 1 条，Terminal 1 条（更早）
        records.append(record("e1", base.addingTimeInterval(10), app: "大象"))
        records.append(record("t1", base, app: "Terminal"))
        // 空白 / nil 不计入
        records.append(record("n1", base.addingTimeInterval(400), app: nil))
        records.append(record("n2", base.addingTimeInterval(410), app: "   "))

        let facets = HistorySearch.appFacets(from: records, limit: 10)
        try expectEqual(facets.map(\.appName), ["Chrome", "Xcode", "大象", "Terminal"], "排序与大小写合并")
        try expectEqual(facets.map(\.count), [3, 3, 1, 1], "计数正确（chrome 与 Chrome 合并）")
        try expectEqual(
            facets.first?.latestDate,
            base.addingTimeInterval(300),
            "latestDate 取该 App 最新一条"
        )

        let top2 = HistorySearch.appFacets(from: records, limit: 2)
        try expectEqual(top2.map(\.appName), ["Chrome", "Xcode"], "limit 截断前 N")
        try expectTrue(HistorySearch.appFacets(from: records, limit: 0).isEmpty, "limit 0 ⇒ 空")
        try expectTrue(HistorySearch.appFacets(from: [], limit: 6).isEmpty, "空库 ⇒ 空")
    }

    // MARK: - 场景 9：Codable 旧数据兼容

    static func test9CodableBackwardCompatibility() throws {
        print("[TestHistorySearch] 场景9: 旧 index.json 缺 isStarred 自动降级为 false")

        let base = Date(timeIntervalSince1970: 1_700_000_000)
        let starred = record("star", base, app: "Chrome", starred: true)
        let encoder = JSONEncoder()
        // 去掉 isStarred 字段，模拟旧版 index.json
        let encoded = try encoder.encode(starred)
        guard var object = try JSONSerialization.jsonObject(with: encoded) as? [String: Any] else {
            throw Failure.message("编码结果不是对象")
        }
        try expectTrue(object["isStarred"] as? Bool == true, "新版本会写入 isStarred")
        object.removeValue(forKey: "isStarred")
        let legacyData = try JSONSerialization.data(withJSONObject: object)

        let decodedLegacy = try JSONDecoder().decode(HistoryRecord.self, from: legacyData)
        try expectTrue(!decodedLegacy.isStarred, "缺字段 ⇒ isStarred = false")
        try expectEqual(decodedLegacy.id, "star", "其余字段不受影响")

        // 往返保留星标
        let decodedNew = try JSONDecoder().decode(HistoryRecord.self, from: encoded)
        try expectTrue(decodedNew.isStarred, "往返保留星标状态")
    }

    // MARK: - 场景 10：非星标 LRU 淘汰，星标零误删

    static func test10RetentionProtectsStarred() throws {
        print("[TestHistorySearch] 场景10: maxItems 只淘汰非星标，星标永久保留")

        let base = Date(timeIntervalSince1970: 1_700_000_000)
        var records: [HistoryRecord] = []
        // 10 条非星标（u0 最新 → u9 最旧）
        for index in 0..<10 {
            records.append(record("u\(index)", base.addingTimeInterval(Double(1000 - index)), app: "Chrome"))
        }
        // 3 条星标，横插在中间（含最旧的 s2）
        records.append(record("s0", base.addingTimeInterval(995), app: "Chrome", starred: true))
        records.append(record("s1", base.addingTimeInterval(500), app: "Chrome", starred: true))
        records.append(record("s2", base, app: "Chrome", starred: true))

        let plan = HistoryRetention.evictionPlan(records, maxItems: 5)
        try expectEqual(plan.count, 5, "非星标 10 条超出 maxItems 5 ⇒ 淘汰 5 条")
        try expectEqual(
            Set(plan.map(\.id)),
            Set(["u5", "u6", "u7", "u8", "u9"]),
            "淘汰的是最旧的 5 条非星标"
        )
        try expectTrue(plan.allSatisfy { !$0.isStarred }, "星标条目一条都不淘汰")

        // 非星标清空后也绝不误删星标
        let onlyStarred = records.filter(\.isStarred)
        let emptyPlan = HistoryRetention.evictionPlan(onlyStarred, maxItems: 1)
        try expectTrue(emptyPlan.isEmpty, "只有星标 + maxItems 1 ⇒ 零淘汰")

        // maxItems 边界
        let exact = HistoryRetention.evictionPlan(Array(records.prefix(5)), maxItems: 5)
        try expectTrue(exact.isEmpty, "恰好等于上限 ⇒ 不淘汰")
        let zeroLimit = HistoryRetention.evictionPlan(records, maxItems: 0)
        try expectEqual(zeroLimit.count, 9, "maxItems 0 保守为至少 1 条非星标")
    }

    // MARK: - 场景 11：星标独立硬上限

    static func test11RetentionStarredHardLimit() throws {
        print("[TestHistorySearch] 场景11: 星标 200 条安全硬上限（防异常膨胀）")

        let base = Date(timeIntervalSince1970: 1_700_000_000)
        var records: [HistoryRecord] = []
        for index in 0..<250 {
            records.append(
                record("s\(index)", base.addingTimeInterval(Double(1000 - index)), app: "Chrome", starred: true)
            )
        }
        try expectEqual(HistoryRetention.maxStarredItems, 200, "硬上限常量为 200")

        let plan = HistoryRetention.evictionPlan(records, maxItems: 30)
        try expectEqual(plan.count, 50, "250 星标超出 200 ⇒ 淘汰 50 条最旧星标")
        try expectEqual(plan.first?.id, "s200", "优先淘汰最旧星标")
        try expectEqual(plan.last?.id, "s249", "最旧的最后一条")
        try expectTrue(plan.allSatisfy { $0.isStarred }, "只淘汰到星标池里")
    }

    // MARK: - 场景 12：sidecar 淘汰优先保护星标

    static func test12SidecarEvictionPrefersStarred() throws {
        print("[TestHistorySearch] 场景12: 可重编 sidecar 星标优先保留")

        let base = Date(timeIntervalSince1970: 1_700_000_000)
        // 新 → 旧：e0（新，非星标）/ e1（非星标）/ e2（非星标）/ old-star（最旧，星标）
        let records = [
            record("e0", base.addingTimeInterval(400), app: "Xcode", editable: true),
            record("e1", base.addingTimeInterval(300), app: "Xcode", editable: true),
            record("e2", base.addingTimeInterval(200), app: "Xcode", editable: true),
            record("old-star", base.addingTimeInterval(100), app: "Xcode", editable: true, starred: true),
            record("plain", base, app: "Xcode"),
        ]

        let evicted = HistoryRetention.sidecarEvictionIDs(records, maxEditableItems: 2)
        try expectEqual(evicted, Set(["e1", "e2"]), "星标先占名额，剩下按新 → 旧保留")

        let noneEvicted = HistoryRetention.sidecarEvictionIDs(records, maxEditableItems: 4)
        try expectTrue(noneEvicted.isEmpty, "名额充足 ⇒ 不摘 sidecar")

        let allEvicted = HistoryRetention.sidecarEvictionIDs(records, maxEditableItems: 0)
        try expectEqual(
            allEvicted,
            Set(["e0", "e1", "e2", "old-star"]),
            "名额 0 ⇒ 摘掉全部可重编 sidecar（成品 PNG 与 OCR 仍在）"
        )
        try expectTrue(!allEvicted.contains("plain"), "无 sidecar 的条目不参与")
    }

    // MARK: - 场景 13：边界与退化

    static func test13EdgeCases() throws {
        print("[TestHistorySearch] 场景13: 边界与退化")

        let base = Date(timeIntervalSince1970: 1_700_000_000)
        let records = [
            record("a", base.addingTimeInterval(10), app: "Chrome", ocr: "登录"),
            record("b", base, app: "Xcode", ocr: "编译"),
        ]

        // 裸 `@`（用户刚敲下还没输 App 名）不能把结果清零
        let bareAt = self.ids(HistorySearch.filter(records, query: "@"))
        try expectEqual(bareAt, ["a", "b"], "裸 @ 视为无过滤")

        // 仅 @ 加空白
        try expectEqual(
            self.ids(HistorySearch.filter(records, query: "  @   ")),
            ["a", "b"],
            "裸 @ + 空白视为无过滤"
        )

        // 空库
        try expectTrue(HistorySearch.filter([], criteria: HistoryFilterCriteria()).isEmpty, "空库 ⇒ 空")

        // criteria 默认值
        let defaults = HistoryFilterCriteria()
        try expectEqual(defaults.query, "", "query 默认空")
        try expectTrue(!defaults.starredOnly, "starredOnly 默认 false")
        try expectTrue(defaults.sourceApp == nil, "sourceApp 默认 nil")

        // 大小写：@XCODE 命中 Xcode
        try expectEqual(
            self.ids(HistorySearch.filter(records, query: "@XCODE")),
            ["b"],
            "@XCODE 大小写不敏感"
        )

        // 星标条目为 nil sourceApp 时，@App 过滤不受影响（星标也不能漏网）
        let nilAppStarred = [record("s", base, app: nil, starred: true)]
        try expectEqual(
            self.ids(HistorySearch.filter(nilAppStarred, criteria: HistoryFilterCriteria(starredOnly: true))),
            ["s"],
            "无来源的星标条目在 ★ 星标过滤下可见"
        )
        try expectTrue(
            HistorySearch.filter(nilAppStarred, query: "@chrome").isEmpty,
            "无来源条目不会被 @chrome 命中"
        )

        // appFacets 对单一 App 的退化
        let single = HistorySearch.appFacets(from: records, limit: 6)
        try expectEqual(single.map(\.appName), ["Chrome", "Xcode"], "都会拿到两个来源")
        try expectEqual(single.map(\.count), [1, 1], "各 1 条")
    }

    // MARK: - 场景 14：按时间自动清理（仅清非星标）

    static func test14ExpiredRecordIDsByDays() throws {
        print("[TestHistorySearch] 场景14: expiredRecordIDs 仅清超期非星标（0 天不清 / 7 天临界点 / 星标永免）")

        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let day: TimeInterval = 86_400
        let records = [
            record("fresh", now.addingTimeInterval(-1 * day), app: "Xcode"),
            // 恰好整 7 天（== 截止时间）：不算过期，不能被清
            record("boundary-7d", now.addingTimeInterval(-7 * day), app: "Xcode"),
            record("over-7d", now.addingTimeInterval(-7 * day - 1), app: "Xcode"),
            record("over-7d-starred", now.addingTimeInterval(-7 * day - 60), app: "Chrome", starred: true),
            record("over-30d", now.addingTimeInterval(-31 * day), app: "Xcode"),
            record("over-30d-starred", now.addingTimeInterval(-31 * day), app: "Chrome", starred: true),
            record("over-90d", now.addingTimeInterval(-120 * day), app: "Xcode"),
        ]

        // 1) days == 0（.never，默认）⇒ 一条都不清；负值同样视为不清理
        try expectTrue(
            HistoryRetention.expiredRecordIDs(in: records, olderThanDays: 0, now: now).isEmpty,
            "days 0（不清理）⇒ 空集"
        )
        try expectTrue(
            HistoryRetention.expiredRecordIDs(in: records, olderThanDays: -7, now: now).isEmpty,
            "负天数同样视为不清理"
        )
        try expectTrue(
            HistoryRetention.autoCleanCutoff(olderThanDays: 0, now: now) == nil,
            "0 天没有截止时间"
        )

        // 2) 7 天档：恰好 7 天不算过期，晚 1 秒才算；星标永不入选
        try expectEqual(
            HistoryRetention.expiredRecordIDs(in: records, olderThanDays: 7, now: now),
            Set(["over-7d", "over-30d", "over-90d"]),
            "7 天档：严格早于截止时间且非星标才清理"
        )
        try expectTrue(
            !HistoryRetention.expiredRecordIDs(in: records, olderThanDays: 7, now: now)
                .contains("boundary-7d"),
            "恰好 7 天的条目不算过期"
        )

        // 3) 30 / 90 天档
        try expectEqual(
            HistoryRetention.expiredRecordIDs(in: records, olderThanDays: 30, now: now),
            Set(["over-30d", "over-90d"]),
            "30 天档只清超过 30 天的非星标"
        )
        try expectEqual(
            HistoryRetention.expiredRecordIDs(in: records, olderThanDays: 90, now: now),
            Set(["over-90d"]),
            "90 天档只清超过 90 天的非星标"
        )

        // 4) 星标条目永久免于自动清理（三个档位全验）
        for days in [7, 30, 90] {
            let expired = HistoryRetention.expiredRecordIDs(in: records, olderThanDays: days, now: now)
            try expectTrue(
                !expired.contains("over-7d-starred") && !expired.contains("over-30d-starred"),
                "\(days) 天档：星标条目永不被自动清理"
            )
        }
        let allStarred = records.filter(\.isStarred)
        try expectTrue(
            HistoryRetention.expiredRecordIDs(in: allStarred, olderThanDays: 90, now: now).isEmpty,
            "全星标库 ⇒ 任何档位零清理"
        )

        // 5) 空库退化
        try expectTrue(
            HistoryRetention.expiredRecordIDs(in: [], olderThanDays: 90, now: now).isEmpty,
            "空库 ⇒ 空集"
        )
    }

    // MARK: - 场景 15：HistoryAutoCleanDays 旧配置兼容（接线审计）

    static func test15AutoCleanDaysConfigCompat() throws {
        print("[TestHistorySearch] 场景15: HistoryAutoCleanDays 旧存档兼容 + 接线审计")

        // 本脚本的编译清单只含 Core 纯领域（AppSettings.swift 还依赖 UI/Editor/EditorSession
        // 与 RecordingModel，不在这个最小集里），因此不能直接 decode 真实类型。
        // 改为对**真实源文件**做接线审计，锁住四条契约：
        //   ① CodingKeys / decode / encode 三处同步（漏一处就会静默丢配置）；
        //   ② 旧存档缺 key ⇒ 回落 .never（绝不偷删老用户历史）；
        //   ③ 四档 rawValue 就是 0 / 7 / 30 / 90（UI ↔ Core ↔ 存储同一套语义）；
        //   ④ Spotlight 默认热键表里真有 ⌘⌫，且 UI 层依旧不直连 HistoryStore（六边形红线）。
        let settings = normalizeSource(try repoFile("Sources/Core/Domain/AppSettings.swift"))
        let store = normalizeSource(try repoFile("Sources/Adapters/History/HistoryStore.swift"))
        let panel = normalizeSource(try repoFile("Sources/UI/History/HistorySpotlightPanel.swift"))
        let coordinator = normalizeSource(try repoFile("Sources/App/AppCoordinator.swift"))

        try expectTrue(
            settings.contains("case historyAutoCleanDays"),
            "AppSettings.CodingKeys 含 historyAutoCleanDays"
        )
        try expectTrue(
            settings.contains(
                "historyAutoCleanDays = (try? container.decodeIfPresent(HistoryAutoCleanDays.self, forKey: .historyAutoCleanDays)) ?? .never"
            ),
            "旧存档缺 key ⇒ decodeIfPresent 回落 .never"
        )
        try expectTrue(
            settings.contains("try container.encode(historyAutoCleanDays, forKey: .historyAutoCleanDays)"),
            "encode 同步写入 historyAutoCleanDays"
        )

        for raw in ["case never = 0", "case sevenDays = 7", "case thirtyDays = 30", "case ninetyDays = 90"] {
            try expectTrue(settings.contains(raw), "HistoryAutoCleanDays 档位 `\(raw)`")
        }
        try expectTrue(
            settings.contains("\"delete\": \"cmd+delete\""),
            "defaultSpotlightHotkeys 含 delete = cmd+delete"
        )

        // 存储层：自动清理真的走纯领域策略，且日志键固定（可观测）
        try expectTrue(
            store.contains("HistoryRetention.expiredRecordIDs("),
            "HistoryStore.pruneExpiredIfNeeded 复用纯领域 expiredRecordIDs"
        )
        try expectTrue(store.contains("\"history.auto_clean\""), "自动清理写 history.auto_clean 日志")
        try expectTrue(store.contains("\"history.delete\""), "单条删除写 history.delete 日志")

        // UI 红线：面板仍只经 Callbacks 注入，绝不直连 HistoryStore
        try expectTrue(panel.contains("var onDeleteRecord: @MainActor (HistoryRecord) -> Bool"), "Callbacks 注入单条删除")
        try expectTrue(
            panel.contains("var onClearHistory: @MainActor (_ includeStarred: Bool) -> Int"),
            "Callbacks 注入批量清理"
        )
        try expectTrue(!panel.contains("HistoryStore."), "HistorySpotlightPanel 不直连 HistoryStore（六边形红线）")
        let panelImports = try repoFile("Sources/UI/History/HistorySpotlightPanel.swift")
            .split(separator: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { $0.hasPrefix("import ") }
        try expectTrue(
            !panelImports.contains("import Vision") && !panelImports.contains("import ScreenCaptureKit"),
            "HistorySpotlightPanel 不导包 Vision / ScreenCaptureKit（实际：\(panelImports.joined(separator: ", "))）"
        )

        // 合成根：启动 / 设置变更都同步档位并触发清理
        try expectTrue(
            coordinator.contains("func applyHistoryAutoCleanSettings() -> Int"),
            "AppCoordinator 提供档位同步 + 即时清理入口"
        )
    }

    // MARK: - 场景 16：sourceBundleID Codable 兼容与过滤

    static func test16SourceBundleIDCompatAndFilter() throws {
        print("[TestHistorySearch] 场景16: sourceBundleID Codable 向后兼容与精准/子串过滤")

        let base = Date(timeIntervalSince1970: 1_700_000_000)
        let withBundle = HistoryRecord(
            id: "xcode-rec",
            createdAt: base.addingTimeInterval(30),
            width: 1200,
            height: 800,
            sourceApp: "Xcode",
            sourceBundleID: "com.apple.dt.Xcode",
            ocrText: "build succeeded"
        )

        // 1) Codable 往返保留 sourceBundleID；旧数据缺省时解码为 nil
        let encoded = try JSONEncoder().encode(withBundle)
        let decodedWithBundle = try JSONDecoder().decode(HistoryRecord.self, from: encoded)
        try expectEqual(decodedWithBundle.sourceBundleID, "com.apple.dt.Xcode", "sourceBundleID 往返保留")

        guard var jsonObj = try JSONSerialization.jsonObject(with: encoded) as? [String: Any] else {
            throw Failure.message("编码结果不是 JSON 对象")
        }
        jsonObj.removeValue(forKey: "sourceBundleID")
        let legacyData = try JSONSerialization.data(withJSONObject: jsonObj)
        let decodedWithoutBundle = try JSONDecoder().decode(HistoryRecord.self, from: legacyData)
        try expectTrue(decodedWithoutBundle.sourceBundleID == nil, "缺 sourceBundleID 字段时解码为 nil")
        try expectEqual(decodedWithoutBundle.sourceApp, "Xcode", "缺失 sourceBundleID 不影响其它字段")

        // 2) 过滤：exact criteria.sourceApp 匹配与 @bundle 子串匹配
        let records = [
            withBundle,
            HistoryRecord(
                id: "xcode-beta",
                createdAt: base.addingTimeInterval(20),
                width: 1200,
                height: 800,
                sourceApp: "Xcode Beta",
                sourceBundleID: "com.apple.dt.Xcode.beta",
                ocrText: "beta build"
            ),
            HistoryRecord(
                id: "chrome-rec",
                createdAt: base.addingTimeInterval(10),
                width: 1200,
                height: 800,
                sourceApp: "Google Chrome",
                sourceBundleID: "com.google.Chrome",
                ocrText: "tab loaded"
            ),
        ]

        let exactBundle = self.ids(
            HistorySearch.filter(records, criteria: HistoryFilterCriteria(sourceApp: "COM.APPLE.DT.XCODE"))
        )
        try expectEqual(exactBundle, ["xcode-rec"], "criteria.sourceApp 应精确匹配 sourceBundleID（大小写不敏感，不吞 beta）")

        let atBundleSubstr = self.ids(HistorySearch.filter(records, query: "@google.chrome"))
        try expectEqual(atBundleSubstr, ["chrome-rec"], "@bundle 子串应命中 sourceBundleID")

        let atAppleDt = self.ids(HistorySearch.filter(records, query: "@apple.dt"))
        try expectEqual(atAppleDt, ["xcode-rec", "xcode-beta"], "@apple.dt 命中所有匹配 bundle ID 的条目")
    }

    // MARK: - 场景 17：EditableSessionPayload.regionOCRTexts 与 HistoryRecord.annotationText

    static func test17AnnotationTextAndRegionOCRCodabilityAndSearch() throws {
        print("[TestHistorySearch] 场景17: regionOCRTexts / annotationText 向后兼容与高权检索")

        // 1) EditableSessionPayload.regionOCRTexts 向后兼容与 regionOCRByIndex 清洗
        let payload = EditableSessionPayload(
            canvasSize: CGSize(width: 800, height: 600),
            annotations: [AnnotationModel(shape: .rect(CGRect(x: 10, y: 10, width: 100, height: 40)), colorIndex: 0, strokeWidth: 2)],
            strokeWidth: 2,
            regionOCRTexts: ["0": "  确认类加载器  ", "1": "   ", "bad": "ignored"]
        )
        let payloadData = try JSONEncoder().encode(payload)
        let decodedPayload = try JSONDecoder().decode(EditableSessionPayload.self, from: payloadData)
        try expectEqual(decodedPayload.regionOCRByIndex, [0: "确认类加载器"], "regionOCRByIndex 过滤非数字键与空白并保留有效下标")

        guard var payloadObj = try JSONSerialization.jsonObject(with: payloadData) as? [String: Any] else {
            throw Failure.message("EditableSessionPayload 编码不是对象")
        }
        payloadObj.removeValue(forKey: "regionOCRTexts")
        let legacyPayloadData = try JSONSerialization.data(withJSONObject: payloadObj)
        let decodedLegacyPayload = try JSONDecoder().decode(EditableSessionPayload.self, from: legacyPayloadData)
        try expectTrue(decodedLegacyPayload.regionOCRTexts == nil, "旧版 sidecar 缺 regionOCRTexts 解码为 nil")
        try expectEqual(decodedLegacyPayload.regionOCRByIndex, [:], "旧版 sidecar regionOCRByIndex 为空字典")

        // 2) HistoryRecord.annotationText Codable 向后兼容
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        let annotated = HistoryRecord(
            id: "ann-1",
            createdAt: base.addingTimeInterval(10),
            width: 1200,
            height: 800,
            sourceApp: "Xcode",
            windowTitle: "Build Log",
            ocrText: "regular ocr output",
            hasEditableAnnotations: true,
            annotationText: "确认是否由类加载器卸载引起"
        )
        let recData = try JSONEncoder().encode(annotated)
        let decodedRec = try JSONDecoder().decode(HistoryRecord.self, from: recData)
        try expectEqual(decodedRec.annotationText, "确认是否由类加载器卸载引起", "annotationText 往返保留")

        guard var recObj = try JSONSerialization.jsonObject(with: recData) as? [String: Any] else {
            throw Failure.message("HistoryRecord 编码不是对象")
        }
        recObj.removeValue(forKey: "annotationText")
        let legacyRecData = try JSONSerialization.data(withJSONObject: recObj)
        let decodedLegacyRec = try JSONDecoder().decode(HistoryRecord.self, from: legacyRecData)
        try expectTrue(decodedLegacyRec.annotationText == nil, "旧版 index.json 缺 annotationText 解码为 nil")

        // 3) HistorySearch.filter 命中 annotationText 并获得高权重加分与优先摘要
        let ocrOnly = HistoryRecord(
            id: "ocr-only",
            createdAt: base.addingTimeInterval(100),
            width: 1200,
            height: 800,
            sourceApp: "Xcode",
            windowTitle: "Console",
            ocrText: "错误日志：类加载器 卸载异常"
        )
        let annMatch = HistoryRecord(
            id: "ann-match",
            createdAt: base,
            width: 1200,
            height: 800,
            sourceApp: "Xcode",
            windowTitle: "Console",
            ocrText: "无关正文",
            hasEditableAnnotations: true,
            annotationText: "排查类加载器问题"
        )

        let matches = HistorySearch.filter([ocrOnly, annMatch], query: "类加载器")
        try expectEqual(self.ids(matches), ["ann-match", "ocr-only"], "annotationText 命中得分高于仅 OCR 命中（+45/+90 vs +20/+50）")
        try expectTrue(matches[0].score > matches[1].score, "annotationText 命中分数更高")
        try expectEqual(matches[0].matchedSnippet, "排查类加载器问题", "命中 annotationText 时优先提取 annotationText 摘要")
    }

    // MARK: - 构造与断言工具

    static func record(
        _ id: String,
        _ createdAt: Date,
        app: String?,
        ocr: String? = nil,
        width: Int = 320,
        height: Int = 200,
        editable: Bool = false,
        starred: Bool = false
    ) -> HistoryRecord {
        HistoryRecord(
            id: id,
            createdAt: createdAt,
            width: width,
            height: height,
            sourceApp: app,
            windowTitle: ocr == nil ? nil : "标题 \(id)",
            ocrText: ocr ?? "ocr \(id)",
            hasEditableAnnotations: editable,
            isStarred: starred
        )
    }

    static func ids(_ matches: [HistorySearchMatch]) -> [String] {
        matches.map(\.record.id)
    }

    /// 读仓库里的真实源文件（按 `#filePath` 定位，不依赖进程 cwd）
    static func repoFile(_ relativePath: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()   // scripts/
            .deletingLastPathComponent()   // 仓库根
        let url = root.appendingPathComponent(relativePath)
        guard let text = try? String(contentsOf: url, encoding: .utf8) else {
            throw Failure.message("读不到源文件 \(relativePath)（场景 15 需要仓库源码在场）")
        }
        return text
    }

    /// 把连续空白折叠成单空格（让“跨行续写”的代码断言不受排版影响）
    static func normalizeSource(_ text: String) -> String {
        text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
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
}
