import CoreGraphics
import Foundation

/// 本地敏感信息识别引擎与自定义规则纯 Core 验证入口。
/// 由 `scripts/test-sensitive-detector.sh` 在 Release (-O) + Debug (-Onone) 双口径下以 Swift 6 编译运行。
@main
struct TestSensitiveDetectorMain {
    static func main() {
        do {
            try test1BuiltInNineKindsAndIgnoreList()
            try test2DisablingBuiltInKind()
            try test3CustomKeywordsCaseInsensitiveAndEscaping()
            try test4CustomRegexAndCaptureGroup1()
            try test5RegexValidationRejectsReDoSAndInvalidSyntax()
            try test6WhitelistExemptionExactAndContained()
            try test7OverlappingIntervalsMerged()
            try test8ConfigSanitizationAndTokenParsers()
            try test9FalsePositivesAndIDChecksum()
            try test10DBConnectionAndHTTPAuthAndExpandedAPIKeys()
            try test11CustomFieldNamesZeroRegexKV()
            try test12PreviewMatchesSandboxAndSources()
            print("[TestSensitiveDetector] ALL PASS ✅")
        } catch {
            print("[TestSensitiveDetector] FAILED ❌: \(error)")
            exit(1)
        }
    }

    // MARK: - 场景 1：内置 9 类规则 + 无害占位符跳过

    static func test1BuiltInNineKindsAndIgnoreList() throws {
        print("[TestSensitiveDetector] 场景1: 内置 9 类规则与无害跳过")

        try expectEqual(SensitiveKind.builtInCases.count, 9, "内置敏感类别数量")
        try expectEqual(SensitiveKind.custom.displayName, "自定义", "custom 展示名")
        try expectEqual(SensitiveKind.ipAddress.displayName, "IP 地址", "ipAddress 展示名")
        try expectEqual(SensitiveKind.dbConnection.displayName, "数据库连接", "dbConnection 展示名")
        try expectEqual(SensitiveKind.httpAuth.displayName, "Cookie / 鉴权", "httpAuth 展示名")
        for kind in SensitiveKind.builtInCases {
            try expectTrue(!kind.tooltipSummary.isEmpty, "\(kind.rawValue) tooltipSummary 非空")
        }

        // DetectedSensitiveRegion 2 参向后兼容与 3 参 matchedText
        let r2 = DetectedSensitiveRegion(kind: .email, normalizedRect: .zero)
        try expectEqual(r2.matchedText, nil, "2 参构造默认 matchedText 为 nil")
        let r3 = DetectedSensitiveRegion(kind: .email, normalizedRect: .zero, matchedText: "a@b.com")
        try expectEqual(r3.matchedText, "a@b.com", "3 参构造保留 matchedText")

        let emailText = "contact alice.dev@example.com for details"
        let emailMatches = SensitiveTextDetector.detectRanges(in: emailText)
        try expectEqual(emailMatches.map(\.kind), [.email], "邮箱识别")
        try expectEqual(String(emailText[emailMatches[0].range]), "alice.dev@example.com", "邮箱原文")

        let phoneText = "tel 138-1234-5678 ext"
        let phoneMatches = SensitiveTextDetector.detectRanges(in: phoneText)
        try expectEqual(phoneMatches.map(\.kind), [.phone], "手机号识别")
        try expectEqual(String(phoneText[phoneMatches[0].range]), "138-1234-5678", "手机号原文")

        let apiKeyText = "token sk-proj-AbCdEfGhIjKlMnOpQrStUvWxYz"
        let apiMatches = SensitiveTextDetector.detectRanges(in: apiKeyText)
        try expectEqual(apiMatches.map(\.kind), [.apiKey], "API Key 识别")

        let jwtText = "auth eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxMjM0NTY3OCJ9.dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk"
        let jwtMatches = SensitiveTextDetector.detectRanges(in: jwtText)
        try expectEqual(jwtMatches.map(\.kind), [.jwt], "JWT 识别")

        let urlSecretText = "password=superSecret998"
        let urlSecretMatches = SensitiveTextDetector.detectRanges(in: urlSecretText)
        try expectEqual(urlSecretMatches.map(\.kind), [.urlSecret], "urlSecret 识别")
        try expectEqual(String(urlSecretText[urlSecretMatches[0].range]), "superSecret998", "urlSecret 只打码值")

        let ipText = "server 10.24.88.19 and loopback 127.0.0.1 and 0.0.0.0"
        let ipMatches = SensitiveTextDetector.detectRanges(in: ipText)
        try expectEqual(ipMatches.map(\.kind), [.ipAddress], "IP 跳过 127.0.0.1 与 0.0.0.0")
        try expectEqual(String(ipText[ipMatches[0].range]), "10.24.88.19", "真实 IP 原文")

        // GB 11643-1999 合法校验位身份证（11010119900307123 → 校验位 '3'）
        let idText = "ID: 110101199003071233"
        let idMatches = SensitiveTextDetector.detectRanges(in: idText)
        try expectEqual(idMatches.map(\.kind), [.idCard], "合法校验位身份证识别")
        try expectEqual(String(idText[idMatches[0].range]), "110101199003071233", "身份证原文")

        let placeholders = [
            "api_key=your_api_key",
            "password=********",
            "password=••••••",
            "secret=REDACTED",
            "token=change_me",
            "password=<secret>",
            "token=<token>",
            "api_key=placeholder",
            "token=xxxxxxxx",
        ]
        for sample in placeholders {
            try expectTrue(SensitiveTextDetector.detectRanges(in: sample).isEmpty, "占位符示例跳过: \(sample)")
        }
    }

    // MARK: - 场景 2：关闭特定内置规则（如 .ipAddress）

    static func test2DisablingBuiltInKind() throws {
        print("[TestSensitiveDetector] 场景2: 关闭 .ipAddress 内置规则")
        let config = RedactionRuleConfig(
            enabledBuiltInKinds: SensitiveKind.builtInCases.filter { $0 != .ipAddress }
        )
        let text = "host 192.168.1.45 user bob@company.org"
        let matches = SensitiveTextDetector.detectRanges(in: text, config: config)
        try expectEqual(matches.map(\.kind), [.email], "关闭 ipAddress 后仅命中邮箱")
        try expectEqual(String(text[matches[0].range]), "bob@company.org", "保留邮箱原文")
    }

    // MARK: - 场景 3：自定义关键词（大小写不敏感 + 正则特殊字符转义）

    static func test3CustomKeywordsCaseInsensitiveAndEscaping() throws {
        print("[TestSensitiveDetector] 场景3: 自定义关键词字面量转义与大小写不敏感")
        let config = RedactionRuleConfig(
            enabledBuiltInKinds: [],
            customKeywords: ["ProjectApollo", "a.b[0]"]
        )
        let text = "see projectapollo build, literal a.b[0], not axb0 or a1b0"
        let matches = SensitiveTextDetector.detectRanges(in: text, config: config)
        let snippets = matches.map { String(text[$0.range]) }
        try expectEqual(matches.map(\.kind), [.custom, .custom], "两处自定义关键词均为 .custom")
        try expectEqual(snippets, ["projectapollo", "a.b[0]"], "大小写不敏感且准确转义 a.b[0]")
    }

    // MARK: - 场景 4：自定义正则与优先捕获组 1

    static func test4CustomRegexAndCaptureGroup1() throws {
        print("[TestSensitiveDetector] 场景4: 自定义正则与捕获组 1 优先级")
        let config = RedactionRuleConfig(
            enabledBuiltInKinds: [],
            customRegexPatterns: [
                #"ORDER-\d{4,8}"#,
                #"secret=([A-Za-z0-9_-]{6,})"#,
            ]
        )
        let text = "ref ORDER-20261211 and secret=myTopVal_42!"
        let matches = SensitiveTextDetector.detectRanges(in: text, config: config)
        let snippets = matches.map { String(text[$0.range]) }
        try expectEqual(matches.map(\.kind), [.custom, .custom], "自定义正则匹配类型为 .custom")
        try expectEqual(snippets, ["ORDER-20261211", "myTopVal_42"], "有 group 1 时仅打码捕获组 1")
    }

    // MARK: - 场景 5：ReDoS 嵌套量词与非法正则拦截

    static func test5RegexValidationRejectsReDoSAndInvalidSyntax() throws {
        print("[TestSensitiveDetector] 场景5: ReDoS 嵌套量词与非法正则拦截")

        let dangerous = [
            "(a+)+",
            "(.*)*",
            #"(\w+)+"#,
            "([a-z]+){2,}",
            "(a|aa)+",
            "((a)+)+",
            "(.*|a)+",
            "([a-z]|a)+",
            "(a|)+",
            #"(a)\1+"#,
            #"(\w)\1{2,}"#,
        ]
        for pattern in dangerous {
            let res = SensitiveTextDetector.validateRegex(pattern)
            try expectTrue(!res.isValid, "高危正则必须拦截: \(pattern)")
            try expectTrue(!(res.reason ?? "").isEmpty, "拦截需附带原因: \(pattern)")
        }

        let invalid = [
            "",
            "   \n ",
            String(repeating: "a", count: 257),
            "[unclosed",
            "(abc",
        ]
        for pattern in invalid {
            let res = SensitiveTextDetector.validateRegex(pattern)
            try expectTrue(!res.isValid, "非法正则必须拦截")
        }

        let valid = [
            #"ORDER-\d{4,8}"#,
            #"secret=([A-Za-z0-9_-]{6,})"#,
            #"(?:sk|pk)_[a-zA-Z0-9]{16,}"#,
            #"([A-Za-z0-9]+)?-tag"#,
            #"(?:ab|cd)+"#,
            #"(?:foo|bar)+"#,
        ]
        for pattern in valid {
            let res = SensitiveTextDetector.validateRegex(pattern)
            try expectTrue(res.isValid, "合法正则不应误杀: \(pattern) -> \(res.reason ?? "")")
        }

        // 确保传入高危正则进 detectRanges 也会自动跳过而不崩溃/卡死
        let config = RedactionRuleConfig(
            enabledBuiltInKinds: [],
            customRegexPatterns: ["(a+)+", #"EMP-\d{4}"#]
        )
        let text = "aaaaaaaaaaaaaaaaaaaaab EMP-9527"
        let matches = SensitiveTextDetector.detectRanges(in: text, config: config)
        try expectEqual(matches.map { String(text[$0.range]) }, ["EMP-9527"], "运行时同步跳过高危正则")
    }

    // MARK: - 场景 6：白名单豁免（精确匹配 + 文本包含区间）

    static func test6WhitelistExemptionExactAndContained() throws {
        print("[TestSensitiveDetector] 场景6: 白名单精确与包含豁免")
        let config = RedactionRuleConfig(
            enabledBuiltInKinds: SensitiveKind.builtInCases,
            customKeywords: ["InternalCode"],
            whitelistKeywords: ["EXAMPLE.COM", "api_key=demo_token_123"]
        )
        let text = "mail admin@example.com or user@sub.example.com or real@prod.io; api_key=demo_token_123 and api_key=prod_secret_999; InternalCode"
        let matches = SensitiveTextDetector.detectRanges(in: text, config: config)
        let snippets = matches.map { String(text[$0.range]) }
        try expectEqual(
            snippets,
            ["user@sub.example.com", "real@prod.io", "prod_secret_999", "InternalCode"],
            "白名单精准豁免邮箱域名 @example.com 与整段包含的测试密钥，不误放行子域或其他邮箱"
        )
    }

    // MARK: - 场景 7：重叠区间自动合并

    static func test7OverlappingIntervalsMerged() throws {
        print("[TestSensitiveDetector] 场景7: 重叠敏感区间自动合并")
        let config = RedactionRuleConfig(
            enabledBuiltInKinds: [.urlSecret, .jwt],
            customKeywords: ["eyJhbGciOiJIUzI1NiJ9"]
        )
        let text = "token=eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxMjM0NTY3OCJ9.dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk"
        let matches = SensitiveTextDetector.detectRanges(in: text, config: config)
        try expectEqual(matches.count, 1, "urlSecret + jwt + custom 重叠合并为 1 个区间")
        try expectEqual(
            String(text[matches[0].range]),
            "eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxMjM0NTY3OCJ9.dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk",
            "合并后覆盖完整值"
        )
    }

    // MARK: - 场景 8：配置清洗与分隔字符串解析

    static func test8ConfigSanitizationAndTokenParsers() throws {
        print("[TestSensitiveDetector] 场景8: RedactionRuleConfig 清洗与文本列表解析")
        let dirty = RedactionRuleConfig(
            enabledBuiltInKinds: [.email, .custom, .email, .ipAddress],
            customKeywords: [" Foo ", "", "foo", "FOO", "\nbar\t"],
            customFieldNames: [" order_id = ", "ORDER_ID:", "session_id：", "  ", "token:"],
            customRegexPatterns: ["(a+)+", "EMP-\\d+", " emp-\\d+ ", "[bad", "   "],
            whitelistKeywords: ["  Safe.Dev  ", "safe.dev", ""]
        )
        let clean = dirty.sanitized()
        try expectEqual(clean.enabledBuiltInKinds, [.email, .ipAddress], "剔除 .custom 与重复内置项")
        try expectEqual(clean.customKeywords, ["Foo", "bar"], "关键词去空白并大小写不敏感去重（保留首现）")
        try expectEqual(clean.customFieldNames, ["order_id", "session_id", "token"], "字段名去除尾部 =/:/： 并大小写不敏感去重")
        try expectEqual(clean.customRegexPatterns, [#"EMP-\d+"#], "过滤高危与非法正则并大小写不敏感去重")
        try expectEqual(clean.whitelistKeywords, ["Safe.Dev"], "白名单去空白并大小写不敏感去重")

        try expectEqual(RedactionRuleConfig.normalizeFieldName("  order_id = "), "order_id", "normalizeFieldName 去尾部 =")
        try expectEqual(RedactionRuleConfig.normalizeFieldName("trace_id："), "trace_id", "normalizeFieldName 去尾部中文冒号")
        try expectEqual(RedactionRuleConfig.normalizeFieldName("x_token:"), "x_token", "normalizeFieldName 去尾部英文冒号")

        try expectTrue(!RedactionRuleConfig.suggestedFieldNames.isEmpty, "推荐字段名非空")
        try expectTrue(!RedactionRuleConfig.suggestedWhitelistTokens.isEmpty, "推荐白名单非空")

        let emptyConfig = RedactionRuleConfig(enabledBuiltInKinds: [])
        try expectTrue(!emptyConfig.hasAnyActiveRule, "空配置 hasAnyActiveRule == false")
        let fieldOnlyConfig = RedactionRuleConfig(enabledBuiltInKinds: [], customFieldNames: ["order_id"])
        try expectTrue(fieldOnlyConfig.hasAnyActiveRule, "仅配 customFieldNames 时 hasAnyActiveRule == true")

        let parsedTokens = RedactionRuleConfig.parseTokenList(" Alpha, beta，gamma\nalpha ,  ")
        try expectEqual(parsedTokens, ["Alpha", "beta", "gamma"], "中英文逗号与换行解析去重（大小写不敏感）")

        let parsedRegexes = RedactionRuleConfig.parseRegexList("a\\d+; b\\w+；A\\d+\nc\\d+ ; ")
        try expectEqual(parsedRegexes, [#"a\d+"#, #"b\w+"#, #"c\d+"#], "中英文分号与换行正则解析去重")

        // 旧 JSON（无 customFieldNames 字段）向后兼容解码
        let legacyJSON = Data(#"{"enabledBuiltInKinds":["email"],"customKeywords":["abc"],"customRegexPatterns":[],"whitelistKeywords":[]}"#.utf8)
        let decodedLegacy = try JSONDecoder().decode(RedactionRuleConfig.self, from: legacyJSON)
        try expectEqual(decodedLegacy.customFieldNames, [], "旧 JSON 无 customFieldNames 默认 []")
    }

    // MARK: - 场景 9：误报治理（身份证校验位 / 版本号邮箱 / 版本号与掩码 IP）

    static func test9FalsePositivesAndIDChecksum() throws {
        print("[TestSensitiveDetector] 场景9: 身份证校验位与邮箱/IP 误报过滤")

        let invalidIDs = [
            "11010119900307123X", // 错误校验位（正确为 3）
            "110101199002301234", // 2 月 30 日不存在
            "202612231234567890", // 18 位纯订单号
            "110101202104311234", // 4 月 31 日不存在
        ]
        for bad in invalidIDs {
            let matches = SensitiveTextDetector.detectRanges(in: "ref \(bad)")
            try expectTrue(matches.isEmpty, "无效身份证必须跳过: \(bad)")
        }
        let validID = "110101199003071233"
        let validIDMatches = SensitiveTextDetector.detectRanges(in: "id=\(validID)")
        try expectEqual(validIDMatches.map(\.kind), [.idCard], "合法 GB 11643-1999 身份证命中")

        let emailFPs = [
            "installed react@18.2.0 and node@20.11.0",
            "git clone git@github.com:org/repo.git",
            "remote git@gitlab.com:team/app.git",
        ]
        for fp in emailFPs {
            let hits = SensitiveTextDetector.detectRanges(in: fp).filter { $0.kind == .email }
            try expectTrue(hits.isEmpty, "邮箱误报必须跳过: \(fp)")
        }

        let ipFPs = [
            "Chrome/124.0.6367.207",
            "version 12.3.4.5",
            "release v2.1.0.3 ready",
            "macOS 14.5.0.1",
            "mask 255.255.255.0 and 255.255.0.0 and 255.255.255.255",
            "loopback 127.0.0.1 and zero 0.1.2.3",
            "extra 1.2.3.4.5",
        ]
        for fp in ipFPs {
            let hits = SensitiveTextDetector.detectRanges(in: fp).filter { $0.kind == .ipAddress }
            try expectTrue(hits.isEmpty, "IP 误报必须跳过: \(fp)")
        }
    }

    // MARK: - 场景 10：新增 .dbConnection、.httpAuth 与扩展 .apiKey / .urlSecret

    static func test10DBConnectionAndHTTPAuthAndExpandedAPIKeys() throws {
        print("[TestSensitiveDetector] 场景10: 数据库连接、Cookie/鉴权与扩展 API Key")

        let dbCases: [(String, String)] = [
            ("postgres://admin:" + "PgMockVal99@db.internal:5432/app", "PgMockVal99"),
            ("redis://:" + "RedisMock88@10.0.0.2:6379/0", "RedisMock88"),
            ("mongodb+srv://root:" + "MongoMock77@cluster.example/db", "MongoMock77"),
            ("jdbc:mysql://localhost:3306/app?password=" + "JdbcMock66&useSSL=false", "JdbcMock66"),
        ]
        for (input, expectedSecret) in dbCases {
            let matches = SensitiveTextDetector.detectRanges(in: input, config: RedactionRuleConfig(enabledBuiltInKinds: [.dbConnection]))
            try expectEqual(matches.count, 1, "数据库连接命中 1 处")
            try expectEqual(matches[0].kind, .dbConnection, "类别为 .dbConnection")
            try expectEqual(String(input[matches[0].range]), expectedSecret, "仅打码密码值")
        }

        let httpCases: [(String, String)] = [
            ("Cookie: sid=abc123456789; Path=/", "sid=abc123456789"),
            ("Set-Cookie: session=xyz987654; HttpOnly", "session=xyz987654"),
            ("X-API-Key: " + "mockHeaderVal99", "mockHeaderVal99"),
            ("Authorization: Basic " + "dXNlcjpwYXNz", "dXNlcjpwYXNz"),
            ("JSESSIONID=" + "ABCDEF1234567890", "ABCDEF1234567890"),
            ("https://open.feishu.cn/open-apis/bot/v2/hook/" + "abc12345-def6-7890", "abc12345-def6-7890"),
            ("https://oapi.dingtalk.com/robot/send?access_token=" + "dingtalkmock123", "dingtalkmock123"),
            ("https://qyapi.weixin.qq.com/cgi-bin/webhook/send?key=" + "wecom-mock-12345", "wecom-mock-12345"),
        ]
        for (input, expectedSecret) in httpCases {
            let matches = SensitiveTextDetector.detectRanges(in: input, config: RedactionRuleConfig(enabledBuiltInKinds: [.httpAuth]))
            try expectEqual(matches.count, 1, "HTTP 鉴权命中 1 处")
            try expectEqual(matches[0].kind, .httpAuth, "类别为 .httpAuth")
            try expectEqual(String(input[matches[0].range]), expectedSecret, "仅打码令牌值")
        }

        let dummyAlpha = "AbCdEfGhIjKlMnOpQrStUvWx"
        let p12 = String(dummyAlpha.prefix(12))
        let p18 = String(dummyAlpha.prefix(18))
        let apiKeyCases: [String] = [
            "sk_" + "live_" + "51Nx" + p12,
            "sk_" + "test_" + "51Nx" + p12,
            "pk_" + "live_" + "51Nx" + p12,
            "hf_" + dummyAlpha,
            "npm_" + dummyAlpha,
            "glpat-" + p18,
            "ASIA" + "IOSFODNN7EXAMPLE",
            "SG." + p18 + "." + "StUvWxYz1234567890",
            "ya29." + dummyAlpha,
            "-----BEGIN " + "RSA PRIVATE KEY-----",
        ]
        for key in apiKeyCases {
            let matches = SensitiveTextDetector.detectRanges(in: key, config: RedactionRuleConfig(enabledBuiltInKinds: [.apiKey]))
            try expectEqual(matches.map(\.kind), [.apiKey], "扩展 API Key 命中")
        }

        let bearerText = "Authorization: Bearer " + "abcd1234"
        let bearerMatches = SensitiveTextDetector.detectRanges(in: bearerText, config: RedactionRuleConfig(enabledBuiltInKinds: [.apiKey]))
        try expectEqual(bearerMatches.map { String(bearerText[$0.range]) }, ["abcd1234"], "Bearer 8 位令牌仅打码值")

        let kvText = "{\"session_id\": \"sess98765\", \"db_pass\": \"dbpw4321\", \"signing_secret\": \"sig112233\"}"
        let kvMatches = SensitiveTextDetector.detectRanges(in: kvText, config: RedactionRuleConfig(enabledBuiltInKinds: [.urlSecret]))
        try expectEqual(kvMatches.map { String(kvText[$0.range]) }, ["sess98765", "dbpw4321", "sig112233"], "扩展 urlSecret 与 JSON 键值")
    }

    // MARK: - 场景 11：customFieldNames 免正则 KV 匹配

    static func test11CustomFieldNamesZeroRegexKV() throws {
        print("[TestSensitiveDetector] 场景11: customFieldNames 免正则 KV 匹配")
        let config = RedactionRuleConfig(
            enabledBuiltInKinds: [],
            customFieldNames: ["order_id", "cookie", "trace_id="]
        )

        let jsonLine = #"{"order_id": "AB123456", "other": "visible"}"#
        let jsonMatches = SensitiveTextDetector.detectRanges(in: jsonLine, config: config)
        try expectEqual(jsonMatches.map(\.kind), [.custom], "JSON 字段匹配为 .custom")
        try expectEqual(jsonMatches.map { String(jsonLine[$0.range]) }, ["AB123456"], "JSON 仅打码字段值")

        let eqLine = "order_id=XY987654 cookie: sess12345 trace_id: tr9999"
        let eqMatches = SensitiveTextDetector.detectRanges(in: eqLine, config: config)
        try expectEqual(
            eqMatches.map { String(eqLine[$0.range]) },
            ["XY987654", "sess12345", "tr9999"],
            "支持 = 与 : 且仅打码字段值"
        )
    }

    // MARK: - 场景 12：previewMatches 沙盒返回生效命中与白名单豁免及来源标签

    static func test12PreviewMatchesSandboxAndSources() throws {
        print("[TestSensitiveDetector] 场景12: previewMatches 沙盒 API")
        let config = RedactionRuleConfig(
            enabledBuiltInKinds: [.email],
            customKeywords: ["ProjectX"],
            customFieldNames: ["order_id"],
            customRegexPatterns: [#"TICKET-\d{4}"#],
            whitelistKeywords: ["example.com"]
        )
        let text = "user admin@example.com, real bob@corp.io, ProjectX, order_id=ORD88, TICKET-1024"
        let spans = SensitiveTextDetector.previewMatches(in: text, config: config)
        try expectEqual(spans.count, 5, "沙盒返回全部 5 处片段（含白名单豁免）")

        try expectEqual(spans[0].matchedText, "admin@example.com", "第 1 处白名单邮箱")
        try expectEqual(spans[0].source, .builtIn(.email), "来源为内置邮箱")
        try expectEqual(spans[0].isWhitelisted, true, "标记为已豁免")
        try expectEqual(spans[0].source.displayLabel, "邮箱", "displayLabel")

        try expectEqual(spans[1].matchedText, "bob@corp.io", "第 2 处真实邮箱")
        try expectEqual(spans[1].source, .builtIn(.email), "来源为内置邮箱")
        try expectEqual(spans[1].isWhitelisted, false, "未豁免")

        try expectEqual(spans[2].matchedText, "ProjectX", "第 3 处敏感词")
        try expectEqual(spans[2].source, .customKeyword("ProjectX"), "来源为自定义敏感词")
        try expectEqual(spans[2].source.displayLabel, "敏感词 · ProjectX", "displayLabel")

        try expectEqual(spans[3].matchedText, "ORD88", "第 4 处自定义字段值")
        try expectEqual(spans[3].source, .customField("order_id"), "来源为自定义字段")
        try expectEqual(spans[3].source.displayLabel, "字段 · order_id", "displayLabel")

        try expectEqual(spans[4].matchedText, "TICKET-1024", "第 5 处自定义正则")
        try expectEqual(spans[4].source, .customRegex(#"TICKET-\d{4}"#), "来源为自定义正则")
        try expectEqual(spans[4].source.displayLabel, "自定义正则", "displayLabel")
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

    static func expectTrue(_ condition: Bool, _ label: String) throws {
        guard condition else { throw Failure.message("\(label)：期望 true，实际 false") }
    }

    static func expectEqual<T: Equatable>(_ actual: T, _ expected: T, _ label: String) throws {
        guard actual == expected else {
            throw Failure.message("\(label)：期望 \(expected)，实际 \(actual)")
        }
    }
}
