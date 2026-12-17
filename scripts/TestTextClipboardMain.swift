import Foundation

/// 文本剪贴板历史纯 Core 领域单元测试入口（零 AppKit / UI / 存储依赖）。
/// 由 `scripts/test-text-clipboard.sh` 在 Release (-O) + Debug (-Onone) 双口径下以 Swift 6 编译运行。
@main
struct TestTextClipboardMain {
    static func main() {
        do {
            try test1ClassifierAndLinePreview()
            try test2PrivacyFilterAndSanitization()
            try test3RetentionDedupAndStarredProtection()
            try test4PruneExpiredByDays()
            try test5StructuredSearchAndAppFacets()
            try test6CodableBackwardCompatibility()
            try test7ValidJSONInspectionFormattingAndTokens()
            try test8MalformedJSONDiagnosticsAndZeroFalsePositives()
            print("[TestTextClipboard] ALL PASS ✅")
        } catch {
            print("[TestTextClipboard] FAILED ❌: \(error)")
            exit(1)
        }
    }

    // MARK: - 1. 分类器 & 行数/预览摘要

    static func test1ClassifierAndLinePreview() throws {
        print("[TestTextClipboard] 场景1: 分类器（plain/url/code/color/ocr/table/qr）与预览生成")

        // Snapcut 专属来源优先
        try expectEqual(
            TextClipboardClassifier.classify(text: "https://example.com", origin: .snapcutOCR),
            .ocr,
            "snapcutOCR 归为 .ocr"
        )
        try expectEqual(
            TextClipboardClassifier.classify(text: "col1\tcol2", origin: .snapcutTable),
            .ocr,
            "snapcutTable 归为 .ocr"
        )
        try expectEqual(
            TextClipboardClassifier.classify(text: "https://qr.example.com", origin: .snapcutQR),
            .ocr,
            "snapcutQR 归为 .ocr"
        )
        try expectEqual(
            TextClipboardClassifier.classify(text: "255, 0, 0", origin: .snapcutColor),
            .color,
            "snapcutColor 归为 .color"
        )

        // 来源角标 & 类型标签元数据
        try expectOptionalEqual(TextClipboardOrigin.systemCopy.badgeTitle, nil, "systemCopy 无角标")
        try expectOptionalEqual(TextClipboardOrigin.snapcutOCR.badgeTitle, "OCR", "snapcutOCR 角标")
        try expectOptionalEqual(TextClipboardOrigin.snapcutTable.badgeTitle, "表格", "snapcutTable 角标")
        try expectOptionalEqual(TextClipboardOrigin.snapcutQR.badgeTitle, "扫码", "snapcutQR 角标")
        try expectOptionalEqual(TextClipboardOrigin.snapcutColor.badgeTitle, "取色", "snapcutColor 角标")
        try expectEqual(TextClipboardKind.code.label, "代码", "code label")
        try expectEqual(TextClipboardKind.url.symbolName, "link", "url symbolName")

        // 色值
        for colorSample in ["#F0A", "#3B82F6", "#3B82F680", "rgb(59, 130, 246)", "rgba(59, 130, 246, 0.5)", "hsl(217, 91%, 60%)", "hsla(217, 91%, 60%, .8)"] {
            try expectEqual(
                TextClipboardClassifier.classify(text: "  \(colorSample)  ", origin: .systemCopy),
                .color,
                "色值识别：\(colorSample)"
            )
        }
        try expectEqual(
            TextClipboardClassifier.classify(text: "#1234", origin: .systemCopy),
            .plain,
            "4 位井号编号不误判为色值"
        )

        // URL
        for urlSample in ["https://snapcut.app/docs?v=1", "http://localhost:8080/api", "mailto:support@snapcut.app"] {
            try expectEqual(
                TextClipboardClassifier.classify(text: "  \(urlSample)\n", origin: .systemCopy),
                .url,
                "链接识别：\(urlSample)"
            )
        }
        try expectEqual(
            TextClipboardClassifier.classify(text: "https://", origin: .systemCopy),
            .plain,
            "无 host 的不完整 URL 不归为 .url"
        )
        try expectEqual(
            TextClipboardClassifier.classify(text: "https://example.com 备注", origin: .systemCopy),
            .plain,
            "含空白字符不归为 .url"
        )

        // 代码 / 命令
        let codeSamples = [
            "{\"name\": \"snapcut\", \"version\": 1}",
            "[\"a\", \"b\"]",
            "#!/usr/bin/env bash\necho hi",
            "public func greet(name: String) -> String {\n    return name\n}",
            "SELECT id, name FROM users WHERE active = 1;",
            "curl -s https://api.example.com/v1/health",
            "git status --short",
            "docker compose up -d",
            "items.map {\n  $0.name\n}",
            "apply(\n  x => x + 1\n)",
        ]
        for sample in codeSamples {
            try expectEqual(
                TextClipboardClassifier.classify(text: sample, origin: .systemCopy),
                .code,
                "代码识别：\(sample.prefix(30))"
            )
        }

        // 纯文本
        try expectEqual(
            TextClipboardClassifier.classify(text: "明天下午三点开会，记得带测试机。", origin: .systemCopy),
            .plain,
            "普通中文句子归为 .plain"
        )

        // 行数与预览标题/副标题
        try expectEqual(TextClipboardClassifier.lineCount(of: ""), 0, "空串 0 行")
        try expectEqual(TextClipboardClassifier.lineCount(of: "single"), 1, "单行")
        try expectEqual(TextClipboardClassifier.lineCount(of: "a\r\nb\nc\rd"), 4, "混合换行 4 行")

        let longFirstLine = String(repeating: "你", count: 130)
        let multilineRecord = TextClipboardRecord(
            text: "\n   \t  \(longFirstLine)   \n\n   second   line\twith   spaces  \nthird"
        )
        try expectTrue(multilineRecord.isMultiline, "多行标志为 true")
        try expectEqual(multilineRecord.previewTitle.count, 120, "previewTitle 截断至 120 字符不乱码")
        try expectEqual(multilineRecord.previewTitle, String(repeating: "你", count: 120), "previewTitle 保留中文字符完整性")
        try expectOptionalEqual(multilineRecord.previewSubtitle, "second line with spaces", "previewSubtitle 取第二条非空行并折叠空白")

        let singleLineRecord = TextClipboardRecord(text: "  hello   world  \n   \n")
        try expectEqual(singleLineRecord.previewTitle, "hello world", "单有效行预览标题")
        try expectOptionalEqual(singleLineRecord.previewSubtitle, nil, "单有效行副标题为 nil")
    }

    // MARK: - 2. 隐私过滤与存储校验

    static func test2PrivacyFilterAndSanitization() throws {
        print("[TestTextClipboard] 场景2: 隐私过滤（ConcealedType / 密码管理器 / 忽略列表 / 200KB / 缩进保留）")

        for concealed in TextClipboardPrivacyFilter.concealedPasteboardTypeIdentifiers {
            try expectTrue(
                TextClipboardPrivacyFilter.shouldIgnore(
                    pasteboardTypes: ["public.utf8-plain-text", concealed],
                    sourceBundleID: "com.apple.TextEdit",
                    sourceAppName: "TextEdit",
                    userIgnoredApps: []
                ),
                "命中隐藏剪贴板类型：\(concealed)"
            )
        }

        let passwordManagers = [
            "com.agilebits.onepassword7",
            "COM.1PASSWORD.1PASSWORD",
            "com.apple.keychainaccess",
            "com.apple.Passwords",
            "com.bitwarden.desktop",
            "org.keepassxc.keepassxc",
            "org.keepassx.keepassx",
            "com.lastpass.LastPass",
            "com.dashlane.Dashlane",
            "in.sinew.Enpass-Desktop",
            "com.nordpass.macos.NordPass",
        ]
        for bundleID in passwordManagers {
            try expectTrue(
                TextClipboardPrivacyFilter.shouldIgnore(
                    pasteboardTypes: ["public.utf8-plain-text"],
                    sourceBundleID: bundleID,
                    sourceAppName: nil,
                    userIgnoredApps: []
                ),
                "内置密码管理器忽略：\(bundleID)"
            )
        }

        try expectTrue(
            TextClipboardPrivacyFilter.shouldIgnore(
                pasteboardTypes: ["public.utf8-plain-text"],
                sourceBundleID: "com.tinyspeck.slackmacgap",
                sourceAppName: "Slack",
                userIgnoredApps: ["  slack  "]
            ),
            "用户忽略列表大小写不敏感匹配 App 名"
        )
        try expectTrue(
            TextClipboardPrivacyFilter.shouldIgnore(
                pasteboardTypes: ["public.utf8-plain-text"],
                sourceBundleID: "com.company.InternalVault",
                sourceAppName: "Vault",
                userIgnoredApps: ["internalvault"]
            ),
            "用户忽略列表子串匹配 Bundle ID"
        )
        try expectFalse(
            TextClipboardPrivacyFilter.shouldIgnore(
                pasteboardTypes: ["public.utf8-plain-text"],
                sourceBundleID: "com.apple.dt.Xcode",
                sourceAppName: "Xcode",
                userIgnoredApps: ["", "   ", "Slack"]
            ),
            "普通来源且未命中忽略规则应放行"
        )

        // 存储文本清洗
        try expectOptionalEqual(TextClipboardPrivacyFilter.sanitizedTextForStorage("   \n\t  "), nil, "纯空白拒绝入库")
        let exactLimit = String(repeating: "a", count: TextClipboardPrivacyFilter.maxByteCount)
        try expectOptionalEqual(TextClipboardPrivacyFilter.sanitizedTextForStorage(exactLimit), exactLimit, "恰为 200KB 允许入库")
        let overLimit = String(repeating: "a", count: TextClipboardPrivacyFilter.maxByteCount + 1)
        try expectOptionalEqual(TextClipboardPrivacyFilter.sanitizedTextForStorage(overLimit), nil, "超出 200KB 拒绝入库")

        let indentedCode = "func demo() {\n    print(\"hi\")\n}"
        try expectOptionalEqual(TextClipboardPrivacyFilter.sanitizedTextForStorage(indentedCode), indentedCode, "原样保留代码缩进与换行")

        // 逗号分隔解析与格式化（中英文逗号 + 去重）
        let parsedApps = TextClipboardPrivacyFilter.parseIgnoredAppsInput(" 1Password， slack , , SLACK,  WeChat ，")
        try expectEqual(parsedApps, ["1Password", "slack", "WeChat"], "解析忽略列表并保序去重")
        try expectEqual(TextClipboardPrivacyFilter.formatIgnoredAppsInput(parsedApps), "1Password, slack, WeChat", "格式化忽略列表")
    }

    // MARK: - 3. 去重置顶与星标保护

    static func test3RetentionDedupAndStarredProtection() throws {
        print("[TestTextClipboard] 场景3: 去重置顶、来源继承与星标 200 硬上限")

        let base = Date(timeIntervalSince1970: 1_700_000_000)
        let oldOCR = TextClipboardRecord(
            id: "ocr-1",
            text: "Order #9981",
            createdAt: base,
            lastUsedAt: base,
            sourceApp: "Snapcut",
            sourceBundleID: "com.snapcut.app",
            origin: .snapcutOCR,
            isStarred: true
        )
        let unstarredA = TextClipboardRecord(
            id: "u-a",
            text: "alpha",
            createdAt: base.addingTimeInterval(10),
            lastUsedAt: base.addingTimeInterval(10)
        )
        let unstarredB = TextClipboardRecord(
            id: "u-b",
            text: "beta",
            createdAt: base.addingTimeInterval(20),
            lastUsedAt: base.addingTimeInterval(20)
        )

        var list = [unstarredB, unstarredA, oldOCR]

        // 重复文本再次通过系统复制入库：复用 id / createdAt / isStarred，保留 snapcutOCR 来源与 .ocr 类型
        let reCopied = TextClipboardRecord(
            id: "new-temp-id",
            text: "Order #9981",
            createdAt: base.addingTimeInterval(100),
            lastUsedAt: base.addingTimeInterval(100),
            sourceApp: "Notes",
            sourceBundleID: "com.apple.Notes",
            origin: .systemCopy,
            isStarred: false
        )
        list = TextClipboardRetention.upsert(reCopied, into: list, maxUnstarred: 2)
        try expectEqual(list.count, 3, "去重不新增重复条目")
        try expectEqual(list.first?.id, "ocr-1", "复用旧 id 并置顶")
        try expectEqual(list.first?.createdAt, base, "保留最初 createdAt")
        try expectTrue(list.first?.isStarred == true, "保留星标状态")
        try expectEqual(list.first?.origin, .snapcutOCR, "保留 Snapcut 专属 origin")
        try expectEqual(list.first?.kind, .ocr, "保留 Snapcut 专属 kind")
        try expectEqual(list.first?.lastUsedAt, base.addingTimeInterval(100), "更新 lastUsedAt")
        try expectOptionalEqual(list.first?.sourceApp, "Notes", "更新最新非空 sourceApp")

        // 插入新未星标条目触发 maxUnstarred=2 淘汰：最旧未星标 alpha 被删，星标 ocr-1 免于淘汰
        let unstarredC = TextClipboardRecord(
            id: "u-c",
            text: "gamma",
            createdAt: base.addingTimeInterval(200),
            lastUsedAt: base.addingTimeInterval(200)
        )
        list = TextClipboardRetention.upsert(unstarredC, into: list, maxUnstarred: 2)
        try expectEqual(list.map(\.id), ["u-c", "ocr-1", "u-b"], "淘汰最旧未星标 u-a，保留星标与最新 2 条未星标")

        // 星标 200 硬上限验证
        var starredList: [TextClipboardRecord] = []
        for idx in 0..<TextClipboardRetention.maxStarredHardCap {
            let item = TextClipboardRecord(
                id: "s-\(idx)",
                text: "star-\(idx)",
                createdAt: base.addingTimeInterval(Double(idx)),
                lastUsedAt: base.addingTimeInterval(Double(idx)),
                isStarred: true
            )
            starredList = TextClipboardRetention.upsert(item, into: starredList, maxUnstarred: 20)
        }
        try expectEqual(starredList.count, 200, "200 条星标全部保留")

        let overflowStar = TextClipboardRecord(
            id: "s-200",
            text: "star-200",
            createdAt: base.addingTimeInterval(300),
            lastUsedAt: base.addingTimeInterval(300),
            isStarred: true
        )
        starredList = TextClipboardRetention.upsert(overflowStar, into: starredList, maxUnstarred: 20)
        try expectEqual(starredList.count, 200, "超过 200 硬上限后截断至 200")
        try expectFalse(starredList.contains(where: { $0.id == "s-0" }), "最旧星标 s-0 被淘汰")
        try expectEqual(starredList.first?.id, "s-200", "最新星标 s-200 保留在队首")
    }

    // MARK: - 4. 按天自动清理

    static func test4PruneExpiredByDays() throws {
        print("[TestTextClipboard] 场景4: 按天自动清理（0天不删 / 星标永免 / 精确临界）")

        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let sevenDays: TimeInterval = 7 * 86_400

        let oldStarred = TextClipboardRecord(
            id: "old-star",
            text: "keep-star",
            createdAt: now.addingTimeInterval(-sevenDays - 3600),
            lastUsedAt: now.addingTimeInterval(-sevenDays - 3600),
            isStarred: true
        )
        let boundaryUnstarred = TextClipboardRecord(
            id: "boundary",
            text: "keep-boundary",
            createdAt: now.addingTimeInterval(-sevenDays),
            lastUsedAt: now.addingTimeInterval(-sevenDays)
        )
        let expiredUnstarred = TextClipboardRecord(
            id: "expired",
            text: "drop-me",
            createdAt: now.addingTimeInterval(-sevenDays - 1),
            lastUsedAt: now.addingTimeInterval(-sevenDays - 1)
        )
        let freshUnstarred = TextClipboardRecord(
            id: "fresh",
            text: "keep-fresh",
            createdAt: now.addingTimeInterval(-60),
            lastUsedAt: now.addingTimeInterval(-60)
        )

        let records = [freshUnstarred, boundaryUnstarred, expiredUnstarred, oldStarred]

        // 0 天不清理
        let neverPruned = TextClipboardRetention.pruneExpired(records, maxAgeDays: 0, now: now)
        try expectEqual(neverPruned.count, 4, "maxAgeDays=0 不删除任何条目")

        // 7 天清理：只删除严格超期的未星标条目
        let pruned7 = TextClipboardRetention.pruneExpired(records, maxAgeDays: 7, now: now)
        try expectEqual(pruned7.map(\.id), ["fresh", "boundary", "old-star"], "星标与临界点保留，超期未星标被清理")
    }

    // MARK: - 5. 结构化搜索与来源统计

    static func test5StructuredSearchAndAppFacets() throws {
        print("[TestTextClipboard] 场景5: 结构化搜索（星标置顶 / 多词 AND / @语法 / 胶囊叠加 / 摘要 / appFacets）")

        let base = Date(timeIntervalSince1970: 1_700_000_000)
        let r1 = TextClipboardRecord(
            id: "r1",
            text: "https://developer.apple.com/documentation/swift",
            createdAt: base.addingTimeInterval(10),
            lastUsedAt: base.addingTimeInterval(50),
            sourceApp: "Safari",
            isStarred: false
        )
        let r2 = TextClipboardRecord(
            id: "r2",
            text: "func fetchClipboard() async -> [String] { return [] }",
            createdAt: base.addingTimeInterval(20),
            lastUsedAt: base.addingTimeInterval(20),
            sourceApp: "Xcode",
            isStarred: true
        )
        let r3 = TextClipboardRecord(
            id: "r3",
            text: "这是第 1 行前缀描述\n中间有很多其他背景信息，接着出现目标关键字 Swift6Concurrency 以及更多后缀说明用于验证上下文片段截取能力",
            createdAt: base.addingTimeInterval(30),
            lastUsedAt: base.addingTimeInterval(80),
            sourceApp: "Snapcut",
            origin: .snapcutOCR,
            isStarred: false
        )
        let r4 = TextClipboardRecord(
            id: "r4",
            text: "#FF5733",
            createdAt: base.addingTimeInterval(40),
            lastUsedAt: base.addingTimeInterval(40),
            sourceApp: "Figma",
            origin: .snapcutColor,
            isStarred: false
        )
        let r5 = TextClipboardRecord(
            id: "r5",
            text: "swift",
            createdAt: base.addingTimeInterval(5),
            lastUsedAt: base.addingTimeInterval(5),
            sourceApp: "Terminal",
            isStarred: false
        )
        let all = [r1, r2, r3, r4, r5]

        // 纯浏览：星标严格置顶，组内按 lastUsedAt 降序
        let browsed = TextClipboardSearch.filter(all, criteria: TextClipboardFilterCriteria())
        try expectEqual(browsed.map(\.id), ["r2", "r3", "r1", "r4", "r5"], "纯浏览星标 r2 置顶，其余按 lastUsedAt 降序")
        try expectEqual(browsed.first?.score, 0, "纯浏览不打分")

        // @star / @url / @code / @ocr / @color / @App 语法
        try expectEqual(
            TextClipboardSearch.filter(all, criteria: TextClipboardFilterCriteria(query: "@star")).map(\.id),
            ["r2"],
            "@star 只返回星标"
        )
        try expectEqual(
            TextClipboardSearch.filter(all, criteria: TextClipboardFilterCriteria(query: "@链接")).map(\.id),
            ["r1"],
            "@链接 过滤 .url"
        )
        try expectEqual(
            TextClipboardSearch.filter(all, criteria: TextClipboardFilterCriteria(query: "@code")).map(\.id),
            ["r2"],
            "@code 过滤 .code"
        )
        try expectEqual(
            TextClipboardSearch.filter(all, criteria: TextClipboardFilterCriteria(query: "@ocr")).map(\.id),
            ["r3"],
            "@ocr 过滤 .ocr"
        )
        try expectEqual(
            TextClipboardSearch.filter(all, criteria: TextClipboardFilterCriteria(query: "@色值")).map(\.id),
            ["r4"],
            "@色值 过滤 .color"
        )
        try expectEqual(
            TextClipboardSearch.filter(all, criteria: TextClipboardFilterCriteria(query: "@saf")).map(\.id),
            ["r1"],
            "@saf 子串命中 Safari"
        )

        // 胶囊条件与 @token 叠加
        let combined = TextClipboardSearch.filter(
            all,
            criteria: TextClipboardFilterCriteria(query: "@ocr Swift6Concurrency", kind: .ocr, sourceApp: "snapcut")
        )
        try expectEqual(combined.map(\.id), ["r3"], "胶囊 kind + exact sourceApp + @ocr + 关键词交集")
        let snippet = combined.first?.matchedSnippet ?? ""
        try expectTrue(snippet.contains("Swift6Concurrency"), "matchedSnippet 包含命中词上下文")
        try expectTrue(snippet.count <= 96, "matchedSnippet 长度受控")

        // 相关性排序：精确匹配 "swift" 的 r5 应排在仅包含 "swift" 的 r1 / r2 之前
        let swiftMatches = TextClipboardSearch.filter(all, criteria: TextClipboardFilterCriteria(query: "swift"))
        try expectEqual(swiftMatches.first?.id, "r5", "全文精确匹配得分最高")

        // 多词 AND：匹配来源 / 类型标签 / 原文
        let andMatches = TextClipboardSearch.filter(all, criteria: TextClipboardFilterCriteria(query: "取色 #FF5733"))
        try expectEqual(andMatches.map(\.id), ["r4"], "支持跨 origin.badgeTitle 与 text 的多词 AND")

        // appFacets 统计排序（次数降序，同次按最新 lastUsedAt 降序，忽略空 sourceApp）
        let facetInput = [
            TextClipboardRecord(id: "f1", text: "1", lastUsedAt: base.addingTimeInterval(10), sourceApp: "Xcode"),
            TextClipboardRecord(id: "f2", text: "2", lastUsedAt: base.addingTimeInterval(20), sourceApp: "xcode"),
            TextClipboardRecord(id: "f3", text: "3", lastUsedAt: base.addingTimeInterval(50), sourceApp: "Safari"),
            TextClipboardRecord(id: "f4", text: "4", lastUsedAt: base.addingTimeInterval(30), sourceApp: "Chrome"),
            TextClipboardRecord(id: "f5", text: "5", lastUsedAt: base.addingTimeInterval(60), sourceApp: nil),
            TextClipboardRecord(id: "f6", text: "6", lastUsedAt: base.addingTimeInterval(70), sourceApp: "   "),
        ]
        let facets = TextClipboardSearch.appFacets(from: facetInput, limit: 2)
        try expectEqual(facets.count, 2, "appFacets 遵循 limit=2")
        try expectEqual(facets[0].appName, "xcode", "Xcode 出现 2 次排第一（取最新大小写形式）")
        try expectEqual(facets[0].count, 2, "Xcode 计数为 2")
        try expectEqual(facets[1].appName, "Safari", "Safari 与 Chrome 同为 1 次，Safari lastUsedAt 更新排前")
    }

    // MARK: - 6. Codable 向后兼容

    static func test6CodableBackwardCompatibility() throws {
        print("[TestTextClipboard] 场景6: Codable 编解码往返与缺失字段向后兼容")

        let legacyJSON = #"""
        {
          "id": "legacy-1",
          "text": "func legacy() -> Int { return 42 }"
        }
        """#
        let data = try unwrapData(legacyJSON.data(using: .utf8), "legacyJSON")
        let decoded = try JSONDecoder().decode(TextClipboardRecord.self, from: data)

        try expectEqual(decoded.id, "legacy-1", "保留 id")
        try expectEqual(decoded.createdAt, .distantPast, "缺失 createdAt 回落 .distantPast")
        try expectEqual(decoded.lastUsedAt, .distantPast, "缺失 lastUsedAt 回落 createdAt")
        try expectEqual(decoded.origin, .systemCopy, "缺失 origin 回落 .systemCopy")
        try expectEqual(decoded.kind, .code, "缺失 kind 自动推断分类")
        try expectFalse(decoded.isStarred, "缺失 isStarred 回落 false")
        try expectEqual(decoded.charCount, decoded.text.count, "缺失 charCount 自动计算")
        try expectEqual(decoded.lineCount, 1, "缺失 lineCount 自动计算")

        // 完整往返
        let original = TextClipboardRecord(
            id: "full-1",
            text: "SELECT * FROM clipboard;",
            createdAt: Date(timeIntervalSince1970: 1_700_000_000),
            lastUsedAt: Date(timeIntervalSince1970: 1_700_001_000),
            sourceApp: "DataGrip",
            sourceBundleID: "com.jetbrains.datagrip",
            origin: .systemCopy,
            isStarred: true
        )
        let encoded = try JSONEncoder().encode(original)
        let roundTripped = try JSONDecoder().decode(TextClipboardRecord.self, from: encoded)
        try expectEqual(roundTripped, original, "TextClipboardRecord Codable 往返一致")
    }

    // MARK: - 7. 合法 JSON 识别、保序格式化、大整数保真与着色 Token

    static func test7ValidJSONInspectionFormattingAndTokens() throws {
        print("[TestTextClipboard] 场景7: 合法 JSON 识别、保序格式化、大整数保真与着色 Token")

        // 紧凑对象 + 键序保留 + 64 位大整数 + 1.00 精度 + URL 不转义 '/' + 中文 Emoji + 空对象/数组
        let compact = #"{"zKey":9007199254740993,"aFloat":1.00,"url":"https://snapcut.app/a/b","meta":{"msg":"你好😀","tags":["x",true,false,null],"emptyObj":{},"emptyArr":[]}}"#
        let inspection = TextClipboardJSONInspector.inspect(compact)
        guard case .valid(let info) = inspection else {
            throw Failure.message("合法 JSON 应返回 .valid，实际 \(inspection)")
        }

        try expectEqual(info.rootKind, .object(fieldCount: 4), "根对象字段数保真")
        try expectFalse(info.isAlreadyPretty, "紧凑 JSON isAlreadyPretty 应为 false")
        try expectEqual(info.minified, compact, "minified 保持保序紧凑且无损")

        let expectedFormatted = """
        {
          "zKey": 9007199254740993,
          "aFloat": 1.00,
          "url": "https://snapcut.app/a/b",
          "meta": {
            "msg": "你好😀",
            "tags": [
              "x",
              true,
              false,
              null
            ],
            "emptyObj": {},
            "emptyArr": []
          }
        }
        """
        try expectEqual(info.formatted, expectedFormatted, "2 空格缩进、保键序、保留大整数与浮点数、不转义 '/'")

        // isAlreadyPretty 对带首尾空白的已格式化文本应返回 true
        let prettyWithPadding = "\n  \(expectedFormatted)  \n"
        guard case .valid(let prettyInfo) = TextClipboardJSONInspector.inspect(prettyWithPadding) else {
            throw Failure.message("带首尾空白的已格式化 JSON 应返回 .valid")
        }
        try expectTrue(prettyInfo.isAlreadyPretty, "trim 后与 formatted 完全一致时 isAlreadyPretty 为 true")

        // 空对象与空数组
        guard case .valid(let emptyObj) = TextClipboardJSONInspector.inspect("{ }") else {
            throw Failure.message("空对象应返回 .valid")
        }
        try expectEqual(emptyObj.rootKind, .object(fieldCount: 0), "空对象字段数为 0")
        try expectEqual(emptyObj.formatted, "{}", "空对象格式化为 {}")
        try expectEqual(emptyObj.minified, "{}", "空对象压缩为 {}")
        try expectFalse(emptyObj.isAlreadyPretty, "{ } 含空格不等于 {}")

        guard case .valid(let emptyArr) = TextClipboardJSONInspector.inspect("[]") else {
            throw Failure.message("空数组应返回 .valid")
        }
        try expectEqual(emptyArr.rootKind, .array(itemCount: 0), "空数组元素数为 0")
        try expectEqual(emptyArr.formatted, "[]", "空数组格式化为 []")
        try expectTrue(emptyArr.isAlreadyPretty, "[] 已是格式化态")

        // syntaxTokens UTF-16 精准切分校验（含中文与 Emoji）
        let tokenSource = "\n  {\"标题\": \"😀\", \"num\": 9007199254740993, \"ok\": [true, null]}"
        let tokens = TextClipboardJSONInspector.syntaxTokens(for: tokenSource)
        let nsSource = tokenSource as NSString
        let extracted: [(TextClipboardJSONTokenKind, String)] = tokens.map { tok in
            let slice = nsSource.substring(with: NSRange(location: tok.range.location, length: tok.range.length))
            return (tok.kind, slice)
        }
        let expectedTokens: [(TextClipboardJSONTokenKind, String)] = [
            (.punctuation, "{"),
            (.key, "\"标题\""),
            (.punctuation, ":"),
            (.string, "\"😀\""),
            (.punctuation, ","),
            (.key, "\"num\""),
            (.punctuation, ":"),
            (.number, "9007199254740993"),
            (.punctuation, ","),
            (.key, "\"ok\""),
            (.punctuation, ":"),
            (.punctuation, "["),
            (.keyword, "true"),
            (.punctuation, ","),
            (.keyword, "null"),
            (.punctuation, "]"),
            (.punctuation, "}"),
        ]
        try expectEqual(extracted.count, expectedTokens.count, "syntaxTokens 数量准确")
        for (idx, pair) in extracted.enumerated() {
            try expectEqual(pair.0, expectedTokens[idx].0, "token[\(idx)] 类型")
            try expectEqual(pair.1, expectedTokens[idx].1, "token[\(idx)] UTF-16 切片文本")
        }
    }

    // MARK: - 8. 异常类 JSON 精准报错与非 JSON 零误报

    static func test8MalformedJSONDiagnosticsAndZeroFalsePositives() throws {
        print("[TestTextClipboard] 场景8: 异常类 JSON 精准行列报错、UTF-16 偏移与非 JSON 零误报")

        // 辅助断言：校验诊断码 + UTF-16 切片
        func assertDiagnostic(
            _ text: String,
            expectedCode: TextClipboardJSONErrorCode,
            expectedErrorSlice: String? = nil,
            expectedLineSlice: String? = nil,
            expectedLine: Int? = nil,
            expectedColumn: Int? = nil,
            label: String
        ) throws -> TextClipboardJSONDiagnostic {
            let result = TextClipboardJSONInspector.inspect(text)
            guard case .invalid(let diag) = result else {
                throw Failure.message("\(label)：期望 .invalid(\(expectedCode))，实际 \(result)")
            }
            try expectEqual(diag.code, expectedCode, "\(label) errorCode")
            let ns = text as NSString
            let actualErrorSlice = ns.substring(with: NSRange(location: diag.errorRange.location, length: diag.errorRange.length))
            let actualLineSlice = ns.substring(with: NSRange(location: diag.lineRange.location, length: diag.lineRange.length))
            if let expectedErrorSlice {
                try expectEqual(actualErrorSlice, expectedErrorSlice, "\(label) errorRange 切片")
            }
            if let expectedLineSlice {
                try expectEqual(actualLineSlice, expectedLineSlice, "\(label) lineRange 切片")
            }
            if let expectedLine {
                try expectEqual(diag.line, expectedLine, "\(label) line")
            }
            if let expectedColumn {
                try expectEqual(diag.column, expectedColumn, "\(label) column")
            }
            try expectFalse(diag.message.isEmpty, "\(label) message 非空")
            return diag
        }

        // 1. 末尾多余逗号（对象 / 数组）
        _ = try assertDiagnostic(
            #"{"a": 1,}"#,
            expectedCode: .trailingComma,
            expectedErrorSlice: ",",
            expectedLine: 1,
            expectedColumn: 8,
            label: "对象末尾多余逗号"
        )
        _ = try assertDiagnostic(
            "[1, 2,]",
            expectedCode: .trailingComma,
            expectedErrorSlice: ",",
            expectedLine: 1,
            expectedColumn: 6,
            label: "数组末尾多余逗号"
        )

        // 2. 缺闭合括号（对应行号提示 + 指向最后非空字符）
        let missingBrace = try assertDiagnostic(
            "{\n  \"a\": 1\n",
            expectedCode: .missingClosingBracket,
            expectedErrorSlice: "1",
            expectedLineSlice: "  \"a\": 1",
            expectedLine: 2,
            expectedColumn: 8,
            label: "缺少闭合 }"
        )
        try expectTrue(missingBrace.message.contains("第 1 行"), "缺闭合 } 提示对应第 1 行")

        let missingBracket = try assertDiagnostic(
            "[1, 2",
            expectedCode: .missingClosingBracket,
            expectedErrorSlice: "2",
            expectedLine: 1,
            expectedColumn: 5,
            label: "缺少闭合 ]"
        )
        try expectTrue(missingBracket.message.contains("第 1 行"), "缺闭合 ] 提示对应第 1 行")

        // 3. 括号不匹配
        _ = try assertDiagnostic(
            #"{"a": 1]"#,
            expectedCode: .mismatchedBracket,
            expectedErrorSlice: "]",
            label: "对象用 ] 闭合"
        )
        _ = try assertDiagnostic(
            "[1, 2}",
            expectedCode: .mismatchedBracket,
            expectedErrorSlice: "}",
            label: "数组用 } 闭合"
        )

        // 4. 缺逗号 / 缺冒号
        _ = try assertDiagnostic(
            #"{"a": 1 "b": 2}"#,
            expectedCode: .missingComma,
            expectedErrorSlice: "\"b\"",
            label: "对象缺逗号"
        )
        _ = try assertDiagnostic(
            "[1 2]",
            expectedCode: .missingComma,
            expectedErrorSlice: "2",
            label: "数组缺逗号"
        )
        _ = try assertDiagnostic(
            #"{"a" 1}"#,
            expectedCode: .missingColon,
            expectedErrorSlice: "1",
            label: "对象缺冒号"
        )

        // 5. 单引号 / 未加引号键名
        _ = try assertDiagnostic(
            "{'a': 'b'}",
            expectedCode: .singleQuotedString,
            expectedErrorSlice: "'",
            expectedColumn: 2,
            label: "单引号键"
        )
        _ = try assertDiagnostic(
            #"{"a": 'b'}"#,
            expectedCode: .singleQuotedString,
            expectedErrorSlice: "'",
            expectedColumn: 7,
            label: "单引号值"
        )
        _ = try assertDiagnostic(
            "{a: 1}",
            expectedCode: .unquotedKey,
            expectedErrorSlice: "a",
            label: "未加引号键名"
        )
        _ = try assertDiagnostic(
            #"{name: "Snapcut", version: 1}"#,
            expectedCode: .unquotedKey,
            expectedErrorSlice: "name",
            label: "类 JS 对象字面量未加引号键名"
        )

        // 6. 字符串未闭合 / 未转义换行 / 非法转义
        _ = try assertDiagnostic(
            #"{"a": "hello"#,
            expectedCode: .unterminatedString,
            expectedErrorSlice: "\"hello",
            label: "字符串未闭合"
        )
        _ = try assertDiagnostic(
            "{\"a\": \"hello\nworld\"}",
            expectedCode: .unescapedControlChar,
            expectedErrorSlice: "\n",
            expectedLine: 1,
            label: "字符串内未转义换行"
        )
        _ = try assertDiagnostic(
            #"{"a": "\x"}"#,
            expectedCode: .invalidEscape,
            expectedErrorSlice: #"\x"#,
            label: "非法转义 \\x"
        )
        _ = try assertDiagnostic(
            #"{"a": "\u12"}"#,
            expectedCode: .invalidEscape,
            expectedErrorSlice: #"\u12"#,
            label: "残缺 \\u12 转义"
        )

        // 7. 非法字面量 / 非法数字 / 尾部多余内容
        let undefinedDiag = try assertDiagnostic(
            #"{"a": undefined}"#,
            expectedCode: .invalidLiteral,
            expectedErrorSlice: "undefined",
            label: "非法字面量 undefined"
        )
        try expectTrue(undefinedDiag.message.contains("true / false / null"), "提示支持字面量")
        _ = try assertDiagnostic(
            #"{"a": True}"#,
            expectedCode: .invalidLiteral,
            expectedErrorSlice: "True",
            label: "非法字面量 True"
        )
        _ = try assertDiagnostic(
            #"{"a": 01}"#,
            expectedCode: .invalidNumber,
            expectedErrorSlice: "01",
            label: "前导零数字 01"
        )
        _ = try assertDiagnostic(
            #"{"a": 1}}"#,
            expectedCode: .extraTrailingContent,
            expectedErrorSlice: "}",
            label: "尾部多余 }"
        )
        _ = try assertDiagnostic(
            #"{"a": 1},"#,
            expectedCode: .extraTrailingContent,
            expectedErrorSlice: ",",
            label: "尾部多余 ,"
        )

        // 8. 前置空行 + 中文 + Emoji UTF-16 偏移精准校验
        let multilineEmojiBad = "\n\n  {\"中文\": \"😀\",}"
        _ = try assertDiagnostic(
            multilineEmojiBad,
            expectedCode: .trailingComma,
            expectedErrorSlice: ",",
            expectedLineSlice: "  {\"中文\": \"😀\",}",
            expectedLine: 3,
            expectedColumn: 14,
            label: "前置空行与中文 Emoji UTF-16 精准定位"
        )

        // 9. 深度嵌套保护（>128 层不崩溃）
        let deepArrays = String(repeating: "[", count: 140) + "1" + String(repeating: "]", count: 140)
        _ = try assertDiagnostic(
            deepArrays,
            expectedCode: .maxDepthExceeded,
            label: "超过 128 层深度限制保护"
        )

        // 10. 非 JSON 零误报
        let nonJSONSamples = [
            "普通中文文本，包含一些标点：你好，世界。",
            "Hello world",
            "[INFO] server started",
            "[2026-12-13 10:00] ok",
            "[2026-12-13] xxx",
            "[Test] pass",
            "[Snapcut](https://github.com/cheney12138/snapcut)",
            "[text][ref]",
            "[ ] todo",
            "[x] done",
            "[X]",
            "{ color: red; padding: 8px; }",
            "{ let x = 1; return x }",
            "{{ user.name }}",
            "{% if user %}",
            "\"hello\"",
            "12345",
            "   \n\t  ",
        ]
        for sample in nonJSONSamples {
            try expectEqual(
                TextClipboardJSONInspector.inspect(sample),
                .notJSON,
                "零误报返回 .notJSON：\(sample)"
            )
            try expectFalse(
                TextClipboardJSONInspector.looksLikeJSON(sample),
                "looksLikeJSON 为 false：\(sample)"
            )
        }

        // 11. 超过 200KB 返回 .notJSON
        let oversizedJSON = "{\"k\":\"" + String(repeating: "a", count: TextClipboardJSONInspector.maxInspectBytes) + "\"}"
        try expectEqual(
            TextClipboardJSONInspector.inspect(oversizedJSON),
            .notJSON,
            "超过 200KB 限制返回 .notJSON"
        )

        // 12. 残缺 JSON 自动归类为 .code
        try expectEqual(
            TextClipboardClassifier.classify(text: #"{"name": "Snapcut", "ver": 1"#, origin: .systemCopy),
            .code,
            "残缺类 JSON 归类为 .code"
        )
        try expectEqual(
            TextClipboardClassifier.classify(text: "[INFO] server started", origin: .systemCopy),
            .plain,
            "日志前缀不被误判为 .code"
        )
    }

    // MARK: - 断言工具

    enum Failure: Error, CustomStringConvertible {
        case message(String)
        var description: String {
            switch self {
            case .message(let text): return text
            }
        }
    }

    static func unwrapData(_ data: Data?, _ label: String) throws -> Data {
        guard let data else { throw Failure.message("\(label)：Data 为 nil") }
        return data
    }

    static func expectTrue(_ condition: Bool, _ label: String) throws {
        guard condition else { throw Failure.message("\(label)：期望 true，实际 false") }
    }

    static func expectFalse(_ condition: Bool, _ label: String) throws {
        guard !condition else { throw Failure.message("\(label)：期望 false，实际 true") }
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
}
