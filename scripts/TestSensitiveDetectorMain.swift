import CoreGraphics
import Foundation

/// 本地敏感信息识别引擎与自定义规则纯 Core 验证入口。
/// 由 `scripts/test-sensitive-detector.sh` 在 Release (-O) + Debug (-Onone) 双口径下以 Swift 6 编译运行。
@main
struct TestSensitiveDetectorMain {
    static func main() {
        do {
            try test1BuiltInSevenKindsAndIgnoreList()
            try test2DisablingBuiltInKind()
            try test3CustomKeywordsCaseInsensitiveAndEscaping()
            try test4CustomRegexAndCaptureGroup1()
            try test5RegexValidationRejectsReDoSAndInvalidSyntax()
            try test6WhitelistExemptionExactAndContained()
            try test7OverlappingIntervalsMerged()
            try test8ConfigSanitizationAndTokenParsers()
            print("[TestSensitiveDetector] ALL PASS ✅")
        } catch {
            print("[TestSensitiveDetector] FAILED ❌: \(error)")
            exit(1)
        }
    }

    // MARK: - 场景 1：内置 7 类规则 + 无害占位符跳过

    static func test1BuiltInSevenKindsAndIgnoreList() throws {
        print("[TestSensitiveDetector] 场景1: 内置 7 类规则与无害跳过")

        try expectEqual(SensitiveKind.builtInCases.count, 7, "内置敏感类别数量")
        try expectEqual(SensitiveKind.custom.displayName, "自定义", "custom 展示名")
        try expectEqual(SensitiveKind.ipAddress.displayName, "IP 地址", "ipAddress 展示名")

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

        let idText = "ID: 11010119900307123X"
        let idMatches = SensitiveTextDetector.detectRanges(in: idText)
        try expectEqual(idMatches.map(\.kind), [.idCard], "身份证识别")

        let placeholderText = "api_key=your_api_key"
        try expectTrue(SensitiveTextDetector.detectRanges(in: placeholderText).isEmpty, "占位符示例跳过")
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
            customKeywords: [" foo ", "", "foo", "\nbar\t"],
            customRegexPatterns: ["(a+)+", "EMP-\\d+", " EMP-\\d+ ", "[bad", "   "],
            whitelistKeywords: ["  safe.dev  ", "safe.dev", ""]
        )
        let clean = dirty.sanitized()
        try expectEqual(clean.enabledBuiltInKinds, [.email, .ipAddress], "剔除 .custom 与重复内置项")
        try expectEqual(clean.customKeywords, ["foo", "bar"], "关键词去空白与去重")
        try expectEqual(clean.customRegexPatterns, [#"EMP-\d+"#], "过滤高危与非法正则并去重")
        try expectEqual(clean.whitelistKeywords, ["safe.dev"], "白名单去空白与去重")

        let parsedTokens = RedactionRuleConfig.parseTokenList(" alpha, beta，gamma\nalpha ,  ")
        try expectEqual(parsedTokens, ["alpha", "beta", "gamma"], "中英文逗号与换行解析去重")

        let parsedRegexes = RedactionRuleConfig.parseRegexList("a\\d+; b\\w+；a\\d+\nc\\d+ ; ")
        try expectEqual(parsedRegexes, [#"a\d+"#, #"b\w+"#, #"c\d+"#], "中英文分号与换行正则解析去重")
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
