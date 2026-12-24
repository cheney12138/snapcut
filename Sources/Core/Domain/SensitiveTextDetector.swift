import CoreGraphics
import Foundation

/// 敏感信息类别（纯 Core 领域模型，零 AppKit / Vision 依赖）
public enum SensitiveKind: String, Sendable, Equatable, CaseIterable, Codable {
    case email
    case phone
    case apiKey
    case jwt
    case urlSecret
    case dbConnection
    case httpAuth
    case ipAddress
    case idCard
    case custom

    /// 内置 9 类敏感规则（不含 `.custom`）
    public static let builtInCases: [SensitiveKind] = [
        .email, .phone, .apiKey, .jwt, .urlSecret, .dbConnection, .httpAuth, .ipAddress, .idCard,
    ]

    /// 中文展示名称
    public var displayName: String {
        switch self {
        case .email: return "邮箱"
        case .phone: return "手机号"
        case .apiKey: return "API Key"
        case .jwt: return "JWT"
        case .urlSecret: return "配置密钥"
        case .dbConnection: return "数据库连接"
        case .httpAuth: return "Cookie / 鉴权"
        case .ipAddress: return "IP 地址"
        case .idCard: return "身份证"
        case .custom: return "自定义"
        }
    }

    /// 悬停提示摘要：简明说明识别范围与自动跳过规则
    public var tooltipSummary: String {
        switch self {
        case .email: return "识别邮箱地址（自动跳过版本号与 git@github.com）"
        case .phone: return "识别中国大陆 11 位手机号与国际号码"
        case .apiKey: return "识别 OpenAI/GitHub/AWS/Google/Stripe/阿里云/腾讯云等 API Key 与 PEM 私钥"
        case .jwt: return "识别三段式 eyJ... JWT 令牌"
        case .urlSecret: return "识别 URL 或配置里的 password/token/secret/session 值（仅打码值）"
        case .dbConnection: return "识别 postgres/mysql/redis/mongodb 等连接串中的密码"
        case .httpAuth: return "识别 Cookie、Authorization、X-API-Key 与飞书/钉钉/企微 Webhook 令牌"
        case .ipAddress: return "识别公网与内网 IP（自动跳过 127.0.0.1、子网掩码与软件版本号）"
        case .idCard: return "识别 18 位中国居民身份证号（含 GB 11643-1999 校验位核验）"
        case .custom: return "自定义敏感词、字段名与正则表达式"
        }
    }
}

/// 自定义正则表达式校验结果
public struct RegexValidationResult: Equatable, Sendable {
    public let isValid: Bool
    public let reason: String?

    public init(isValid: Bool, reason: String? = nil) {
        self.isValid = isValid
        self.reason = reason
    }
}

/// 自动脱敏规则配置（支持内置开关、自定义关键词、自定义字段名、自定义正则与白名单豁免）
public struct RedactionRuleConfig: Equatable, Sendable, Codable {
    public var enabledBuiltInKinds: [SensitiveKind]
    public var customKeywords: [String]
    public var customFieldNames: [String]
    public var customRegexPatterns: [String]
    public var whitelistKeywords: [String]

    public static let `default` = RedactionRuleConfig()
    public static let suggestedFieldNames: [String] = ["order_id", "token", "session_id", "cookie", "secret"]
    public static let suggestedWhitelistTokens: [String] = ["example.com", "localhost", "test@demo.com"]

    public init(
        enabledBuiltInKinds: [SensitiveKind] = SensitiveKind.builtInCases,
        customKeywords: [String] = [],
        customFieldNames: [String] = [],
        customRegexPatterns: [String] = [],
        whitelistKeywords: [String] = []
    ) {
        self.enabledBuiltInKinds = enabledBuiltInKinds
        self.customKeywords = customKeywords
        self.customFieldNames = customFieldNames
        self.customRegexPatterns = customRegexPatterns
        self.whitelistKeywords = whitelistKeywords
    }

    private enum CodingKeys: String, CodingKey {
        case enabledBuiltInKinds
        case customKeywords
        case customFieldNames
        case customRegexPatterns
        case whitelistKeywords
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        enabledBuiltInKinds = (try? container.decodeIfPresent([SensitiveKind].self, forKey: .enabledBuiltInKinds))
            ?? SensitiveKind.builtInCases
        customKeywords = (try? container.decodeIfPresent([String].self, forKey: .customKeywords)) ?? []
        customFieldNames = (try? container.decodeIfPresent([String].self, forKey: .customFieldNames)) ?? []
        customRegexPatterns = (try? container.decodeIfPresent([String].self, forKey: .customRegexPatterns)) ?? []
        whitelistKeywords = (try? container.decodeIfPresent([String].self, forKey: .whitelistKeywords)) ?? []
    }

    /// 是否存在任一生效中的脱敏规则
    public var hasAnyActiveRule: Bool {
        !enabledBuiltInKinds.isEmpty
            || !customKeywords.isEmpty
            || !customFieldNames.isEmpty
            || !customRegexPatterns.isEmpty
    }

    /// 规范化字段名：去除首尾空白及末尾的 `=`、`:`、`：`
    public static func normalizeFieldName(_ raw: String) -> String {
        var result = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let trailingChars = CharacterSet(charactersIn: "=:：")
        while let last = result.unicodeScalars.last, trailingChars.contains(last) {
            result.unicodeScalars.removeLast()
            result = result.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return result
    }

    /// 规范化清洗：去除首尾空白、过滤空项与大小写不敏感重复项、过滤非内置类与未通过校验的正则
    public func sanitized() -> RedactionRuleConfig {
        let validBuiltInSet = Set(SensitiveKind.builtInCases)
        var uniqueBuiltIns: [SensitiveKind] = []
        for kind in enabledBuiltInKinds where validBuiltInSet.contains(kind) && !uniqueBuiltIns.contains(kind) {
            uniqueBuiltIns.append(kind)
        }

        let cleanKeywords = Self.deduplicatedTrimmed(customKeywords)
        let cleanFieldNames = Self.deduplicatedTrimmed(customFieldNames.map(Self.normalizeFieldName))
        let cleanRegexes = Self.deduplicatedTrimmed(customRegexPatterns).filter {
            SensitiveTextDetector.validateRegex($0).isValid
        }
        let cleanWhitelist = Self.deduplicatedTrimmed(whitelistKeywords)

        return RedactionRuleConfig(
            enabledBuiltInKinds: uniqueBuiltIns,
            customKeywords: cleanKeywords,
            customFieldNames: cleanFieldNames,
            customRegexPatterns: cleanRegexes,
            whitelistKeywords: cleanWhitelist
        )
    }

    /// 将逗号 / 中文逗号 / 换行分隔的词条字符串解析为去重规范列表
    public static func parseTokenList(
        _ raw: String,
        separators: CharacterSet = CharacterSet(charactersIn: ",，\n")
    ) -> [String] {
        deduplicatedTrimmed(raw.components(separatedBy: separators))
    }

    /// 将分号 / 中文分号 / 换行分隔的正则列表字符串解析为去重规范列表
    public static func parseRegexList(_ raw: String) -> [String] {
        deduplicatedTrimmed(raw.components(separatedBy: CharacterSet(charactersIn: ";；\n")))
    }

    /// 去除首尾空白并按大小写不敏感去重（保留首次出现的大小写）
    private static func deduplicatedTrimmed(_ items: [String]) -> [String] {
        var result: [String] = []
        var seen = Set<String>()
        for item in items {
            let trimmed = item.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, seen.insert(trimmed.lowercased()).inserted else { continue }
            result.append(trimmed)
        }
        return result
    }
}

/// 预览命中的规则来源（供设置页「试一试」沙盒展示精确命中原因）
public enum RedactionMatchSource: Equatable, Sendable {
    case builtIn(SensitiveKind)
    case customKeyword(String)
    case customField(String)
    case customRegex(String)

    public var displayLabel: String {
        switch self {
        case .builtIn(let k): return k.displayName
        case .customKeyword(let w): return "敏感词 · \(w)"
        case .customField(let f): return "字段 · \(f)"
        case .customRegex: return "自定义正则"
        }
    }
}

/// 预览沙盒匹配片段（同时包含生效命中与白名单豁免项）
public struct RedactionPreviewSpan: Equatable, Sendable {
    public let range: Range<String.Index>
    public let source: RedactionMatchSource
    public let isWhitelisted: Bool
    public let matchedText: String

    public init(range: Range<String.Index>, source: RedactionMatchSource, isWhitelisted: Bool, matchedText: String) {
        self.range = range
        self.source = source
        self.isWhitelisted = isWhitelisted
        self.matchedText = matchedText
    }
}

/// 单行文本中的敏感片段匹配结果（字符区间 + 类别）
public struct SensitiveRangeMatch: Sendable, Equatable {
    public let kind: SensitiveKind
    public let range: Range<String.Index>

    public init(kind: SensitiveKind, range: Range<String.Index>) {
        self.kind = kind
        self.range = range
    }
}

/// 图像中检测到的敏感区域（归一化坐标 [0, 1]，原点左上 Y-down）
/// `matchedText` 仅驻留内存用于当次预览与确认，绝不落盘持久化。
public struct DetectedSensitiveRegion: Sendable, Equatable {
    public let kind: SensitiveKind
    public let normalizedRect: CGRect
    public let matchedText: String?

    public init(kind: SensitiveKind, normalizedRect: CGRect, matchedText: String? = nil) {
        self.kind = kind
        self.normalizedRect = normalizedRect
        self.matchedText = matchedText
    }
}

/// 本地敏感信息正则识别与坐标换算引擎（纯 Core，100% 离线，可独立单测）。
///
/// 设计原则：
/// - 宁缺毋滥：对高风险敏感凭证（邮箱、手机号、API Key/Token、JWT、URL/配置密钥值、
///   数据库连接密码、HTTP Cookie/鉴权/Webhook、内网/公网 IP、经校验位核验的身份证号）
///   精准定位到「值本身」（例如 `api_key=abc12345` 只打码 `abc12345`，保留左侧字段名语义）；
/// - 重叠区间自动合并去重，避免同一处文本叠加多层马赛克；
/// - 跳过常见无害示例（如 `127.0.0.1`、`0.x.x.x`、子网掩码、软件版本号、`react@18.2.0`、`git@github.com`、占位符）。
public enum SensitiveTextDetector {
    private struct Rule {
        let kind: SensitiveKind
        let regex: NSRegularExpression
        /// 捕获组索引（0 = 全匹配；>0 = 仅脱敏值部分，保留键名上下文）
        let targetGroup: Int
    }

    private struct RawMatch {
        let kind: SensitiveKind
        let source: RedactionMatchSource
        var nsRange: NSRange
        var isWhitelisted: Bool
    }

    private static let rules: [Rule] = {
        let defs: [(SensitiveKind, String, Int)] = [
            // 1. JWT 三段式 Token
            (.jwt, #"eyJ[A-Za-z0-9_-]{8,}\.eyJ[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}"#, 0),
            // 2. 常见平台 API Key / Access Key / Bot Token / PEM 私钥头
            // （OpenAI / Anthropic / Google / Stripe / HuggingFace / npm / GitLab / GitHub / AWS / SendGrid / Slack / 阿里云 / 腾讯云）
            (.apiKey, #"(?:sk-ant-[A-Za-z0-9_-]{14,}|sk-proj-[A-Za-z0-9_-]{14,}|sk-[A-Za-z0-9_-]{18,}|sk_(?:live|test)_[A-Za-z0-9]{12,}|pk_live_[A-Za-z0-9]{12,}|hf_[A-Za-z0-9]{20,}|npm_[A-Za-z0-9]{20,}|glpat-[A-Za-z0-9_-]{16,}|AIza[0-9A-Za-z_-]{28,}|gh[pousr]_[A-Za-z0-9]{20,}|github_pat_[A-Za-z0-9_]{20,}|(?:AKIA|ASIA)[0-9A-Z]{16}|SG\.[A-Za-z0-9_-]{16,}\.[A-Za-z0-9_-]{16,}|ya29\.[A-Za-z0-9_-]{20,}|xox[baprs]-[0-9A-Za-z-]{16,}|LTAI[0-9A-Za-z]{12,}|AKID[0-9A-Za-z]{20,}|-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----)"#, 0),
            // 3. Authorization Bearer Token（仅打码 Token 本体，保留 "Bearer "）
            (.apiKey, #"(?i)\bBearer\s+([A-Za-z0-9._~+/=-]{8,})"#, 1),
            // 4. 数据库连接串密码（仅打码密码部分，保留协议/用户名/主机语义）
            (.dbConnection, #"(?i)\b(?:postgres(?:ql)?|mysql|mariadb|redis(?:s)?|mongodb(?:\+srv)?|amqp(?:s)?)://[^\s:/@]*:([^\s/@]+)@"#, 1),
            (.dbConnection, #"(?i)\bjdbc:[^;\s]*password=([^\s;&"']+)"#, 1),
            // 5. HTTP Cookie / 鉴权请求头 / JSESSIONID / 飞书钉钉企微 Webhook 令牌
            (.httpAuth, #"(?i)\b(?:Cookie|Set-Cookie|X-API-Key|X-Auth-Token|X-Access-Token)\s*:\s*([^\r\n;]{4,})"#, 1),
            (.httpAuth, #"(?i)\bAuthorization\s*:\s*Basic\s+([A-Za-z0-9+/=]{8,})"#, 1),
            (.httpAuth, #"(?i)\bJSESSIONID\s*=\s*([A-Za-z0-9._-]{8,})"#, 1),
            (.httpAuth, #"(?i)open\.feishu\.cn/open-apis/bot/v2/hook/([A-Za-z0-9-]{8,})"#, 1),
            (.httpAuth, #"(?i)oapi\.dingtalk\.com/robot/send\?access_token=([A-Za-z0-9]{8,})"#, 1),
            (.httpAuth, #"(?i)qyapi\.weixin\.qq\.com/cgi-bin/webhook/send\?key=([A-Za-z0-9-]{8,})"#, 1),
            // 6. URL 参数或配置文件中的密钥值（仅打码等号/冒号后的值，保留字段名）
            (.urlSecret, #"(?i)(?<![A-Za-z0-9_])(?:api[_-]?key|apikey|access[_-]?token|refresh[_-]?token|client[_-]?secret|app[_-]?secret|auth[_-]?token|secret[_-]?key|private[_-]?key|signing[_-]?secret|webhook[_-]?secret|db[_-]?pass|session[_-]?id|session|password|passwd|pwd|secret|token)["']?\s*[:=]\s*["']?([^\s"'&,;<>]{4,})"#, 1),
            // 7. 电子邮箱（TLD 必须为 ≥2 位纯字母，拦截 react@18.2.0 等包版本号）
            (.email, #"(?<![A-Za-z0-9._%+-])[A-Za-z0-9._%+-]{1,64}@[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)*\.[A-Za-z]{2,}(?![A-Za-z0-9.-])"#, 0),
            // 8. 中国大陆 18 位身份证号（后置执行 GB 11643-1999 日期与校验位验证）
            (.idCard, #"(?<!\d)[1-9]\d{5}(?:19|20)\d{2}(?:0[1-9]|1[0-2])(?:0[1-9]|[12]\d|3[01])\d{3}[\dXx](?!\d)"#, 0),
            // 9. 手机号（中国大陆 11 位，允许 3-4-4 空格/连字符分隔；以及 +国际区号手机号）
            (.phone, #"(?<!\d)1[3-9]\d[\s-]?\d{4}[\s-]?\d{4}(?!\d)"#, 0),
            (.phone, #"(?<!\d)\+\d{1,3}[\s-]?\d{2,4}[\s-]?\d{3,4}[\s-]?\d{3,4}(?!\d)"#, 0),
            // 10. IPv4 地址（后置过滤排除 127.0.0.1 / 0.x.x.x / 子网掩码 / 软件版本号上下文）
            (.ipAddress, #"(?<![\d.])(?:(?:25[0-5]|2[0-4]\d|1?\d?\d)\.){3}(?:25[0-5]|2[0-4]\d|1?\d?\d)(?![\d.])"#, 0),
        ]
        return defs.compactMap { kind, pattern, group in
            guard let regex = try? NSRegularExpression(pattern: pattern, options: []) else { return nil }
            return Rule(kind: kind, regex: regex, targetGroup: group)
        }
    }()

    private static let ignoredExactIPs: Set<String> = [
        "127.0.0.1",
        "0.0.0.0",
        "255.255.255.0",
        "255.255.0.0",
        "255.0.0.0",
        "255.255.255.255",
        "255.255.255.128",
        "255.255.255.192",
        "255.255.255.224",
        "255.255.255.240",
        "255.255.255.248",
        "255.255.255.252",
        "255.255.254.0",
        "255.255.252.0",
        "255.255.248.0",
        "255.255.240.0",
        "255.255.224.0",
        "255.255.192.0",
        "255.255.128.0",
    ]

    private static let ignoredVersionPrefixes: [String] = [
        "version ", "version=", "version:", "version",
        "ver ", "ver=", "ver:",
        "chrome/", "safari/", "macos ", "macos/", "firefox/", "edge/",
    ]

    private static let ignoredEmails: Set<String> = [
        "git@github.com",
        "git@gitlab.com",
    ]

    private static let placeholderTokens: Set<String> = [
        "your_api_key",
        "your-api-key",
        "placeholder",
        "<token>",
        "<secret>",
        "redacted",
        "change_me",
        "changeme",
        "xxxxxxxx",
    ]

    /// 校验自定义正则表达式（拦截空串、超长、嵌套量词/重叠分支重复/反向引用量词 ReDoS 与语法错误）
    public static func validateRegex(_ pattern: String) -> RegexValidationResult {
        let trimmed = pattern.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return RegexValidationResult(isValid: false, reason: "正则表达式不能为空")
        }
        guard trimmed.count <= 256 else {
            return RegexValidationResult(isValid: false, reason: "正则表达式过长（最多 256 个字符）")
        }
        if containsDangerousNestedQuantifier(trimmed) {
            return RegexValidationResult(isValid: false, reason: "检测到高危嵌套量词（可能导致回溯卡顿）")
        }
        do {
            _ = try NSRegularExpression(pattern: trimmed, options: [])
            return RegexValidationResult(isValid: true, reason: nil)
        } catch {
            return RegexValidationResult(isValid: false, reason: error.localizedDescription)
        }
    }

    /// 在单行识别文本中找出所有不重叠的敏感字符区间（默认全开内置规则）
    public static func detectRanges(in text: String) -> [SensitiveRangeMatch] {
        detectRanges(in: text, config: .default)
    }

    /// 按指定脱敏规则配置找出所有不重叠的敏感字符区间（按出现顺序排列，已过滤白名单豁免项）
    public static func detectRanges(in text: String, config: RedactionRuleConfig) -> [SensitiveRangeMatch] {
        let activeMatches = collectRawMatches(in: text, config: config).filter { !$0.isWhitelisted }
        guard !activeMatches.isEmpty else { return [] }

        let merged = mergeOverlapping(activeMatches)
        return merged.compactMap { item in
            guard let swiftRange = Range(item.nsRange, in: text) else { return nil }
            return SensitiveRangeMatch(kind: item.kind, range: swiftRange)
        }
    }

    /// 预览沙盒匹配：返回全部检测片段（包含被白名单豁免的条目，标记 `isWhitelisted = true`），
    /// 去重合并重叠区间后按起点升序排列，附带精确命中的规则来源。
    public static func previewMatches(in text: String, config: RedactionRuleConfig) -> [RedactionPreviewSpan] {
        let rawMatches = collectRawMatches(in: text, config: config)
        guard !rawMatches.isEmpty else { return [] }

        let merged = mergeOverlapping(rawMatches)
        return merged.compactMap { item in
            guard let swiftRange = Range(item.nsRange, in: text) else { return nil }
            return RedactionPreviewSpan(
                range: swiftRange,
                source: item.source,
                isWhitelisted: item.isWhitelisted,
                matchedText: String(text[swiftRange])
            )
        }
    }

    /// 归一化坐标（[0,1]，Y-down）→ 选区本地点坐标，带轻微安全留白并夹取在画布内
    public static func localRect(
        fromNormalizedTopLeft normalized: CGRect,
        canvasSize: CGSize,
        padX: CGFloat = 3,
        padY: CGFloat = 2
    ) -> CGRect {
        let raw = CGRect(
            x: normalized.minX * canvasSize.width - padX,
            y: normalized.minY * canvasSize.height - padY,
            width: normalized.width * canvasSize.width + padX * 2,
            height: normalized.height * canvasSize.height + padY * 2
        )
        let canvas = CGRect(origin: .zero, size: canvasSize)
        return raw.intersection(canvas)
    }

    /// 计算两个矩形相对较小一方的重叠比例（用于防重复叠打同一处马赛克）
    public static func overlapRatio(_ a: CGRect, _ b: CGRect) -> CGFloat {
        let inter = a.intersection(b)
        guard !inter.isNull, inter.width > 0, inter.height > 0 else { return 0 }
        let minArea = min(a.width * a.height, b.width * b.height)
        guard minArea > 0 else { return 0 }
        return (inter.width * inter.height) / minArea
    }

    // MARK: - 内部匹配管线

    private static func collectRawMatches(in text: String, config: RedactionRuleConfig) -> [RawMatch] {
        guard !text.isEmpty else { return [] }
        let nsText = text as NSString
        let fullRange = NSRange(location: 0, length: nsText.length)
        let enabledBuiltIn = Set(config.enabledBuiltInKinds)
        let whitelist = config.whitelistKeywords
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let whitelistRanges = computeWhitelistRanges(in: nsText, fullRange: fullRange, keywords: whitelist)

        var rawMatches: [RawMatch] = []

        // 1. 内置规则
        for rule in rules where enabledBuiltIn.contains(rule.kind) {
            let hits = rule.regex.matches(in: text, options: [], range: fullRange)
            for hit in hits {
                let target = rule.targetGroup < hit.numberOfRanges ? hit.range(at: rule.targetGroup) : hit.range
                guard target.location != NSNotFound, target.length > 0 else { continue }
                let snippet = nsText.substring(with: target)
                if shouldIgnore(kind: rule.kind, snippet: snippet, in: nsText, targetRange: target) { continue }
                let whitelisted = isWhitelisted(
                    kind: rule.kind,
                    snippet: snippet,
                    targetRange: target,
                    whitelist: whitelist,
                    whitelistRanges: whitelistRanges
                )
                rawMatches.append(
                    RawMatch(
                        kind: rule.kind,
                        source: .builtIn(rule.kind),
                        nsRange: target,
                        isWhitelisted: whitelisted
                    )
                )
            }
        }

        // 2. 自定义敏感词（字面量转义 + 大小写不敏感）
        for rawKeyword in config.customKeywords {
            let keyword = rawKeyword.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !keyword.isEmpty else { continue }
            let escaped = NSRegularExpression.escapedPattern(for: keyword)
            guard let regex = try? NSRegularExpression(pattern: escaped, options: [.caseInsensitive]) else { continue }
            let hits = regex.matches(in: text, options: [], range: fullRange)
            for hit in hits {
                let target = hit.range
                guard target.location != NSNotFound, target.length > 0 else { continue }
                let snippet = nsText.substring(with: target)
                let whitelisted = isWhitelisted(
                    kind: .custom,
                    snippet: snippet,
                    targetRange: target,
                    whitelist: whitelist,
                    whitelistRanges: whitelistRanges
                )
                rawMatches.append(
                    RawMatch(
                        kind: .custom,
                        source: .customKeyword(keyword),
                        nsRange: target,
                        isWhitelisted: whitelisted
                    )
                )
            }
        }

        // 3. 自定义字段名（免正则 KV 匹配：仅打码字段值部分，支持 JSON `"order_id": "AB123456"` / `order_id=AB123456` / `cookie: val`）
        for rawField in config.customFieldNames {
            let field = RedactionRuleConfig.normalizeFieldName(rawField)
            guard !field.isEmpty else { continue }
            let escaped = NSRegularExpression.escapedPattern(for: field)
            let pattern = #"(?i)(?<![A-Za-z0-9_])"?"# + escaped + #""?\s*[:=：]\s*["']?([^\s"'&,;<>]{2,})"#
            guard let regex = try? NSRegularExpression(pattern: pattern, options: []) else { continue }
            let hits = regex.matches(in: text, options: [], range: fullRange)
            for hit in hits {
                guard hit.numberOfRanges > 1 else { continue }
                let target = hit.range(at: 1)
                guard target.location != NSNotFound, target.length > 0 else { continue }
                let snippet = nsText.substring(with: target)
                if isPlaceholderValue(snippet) { continue }
                let whitelisted = isWhitelisted(
                    kind: .custom,
                    snippet: snippet,
                    targetRange: target,
                    whitelist: whitelist,
                    whitelistRanges: whitelistRanges
                )
                rawMatches.append(
                    RawMatch(
                        kind: .custom,
                        source: .customField(field),
                        nsRange: target,
                        isWhitelisted: whitelisted
                    )
                )
            }
        }

        // 4. 自定义正则（通过安全校验；若有非空捕获组 1 则优先仅打码 group 1）
        for rawPattern in config.customRegexPatterns {
            let pattern = rawPattern.trimmingCharacters(in: .whitespacesAndNewlines)
            guard validateRegex(pattern).isValid,
                  let regex = try? NSRegularExpression(pattern: pattern, options: []) else { continue }
            let hits = regex.matches(in: text, options: [], range: fullRange)
            for hit in hits {
                let target: NSRange
                if hit.numberOfRanges > 1 {
                    let group1 = hit.range(at: 1)
                    target = (group1.location != NSNotFound && group1.length > 0) ? group1 : hit.range
                } else {
                    target = hit.range
                }
                guard target.location != NSNotFound, target.length > 0 else { continue }
                let snippet = nsText.substring(with: target)
                let whitelisted = isWhitelisted(
                    kind: .custom,
                    snippet: snippet,
                    targetRange: target,
                    whitelist: whitelist,
                    whitelistRanges: whitelistRanges
                )
                rawMatches.append(
                    RawMatch(
                        kind: .custom,
                        source: .customRegex(pattern),
                        nsRange: target,
                        isWhitelisted: whitelisted
                    )
                )
            }
        }

        return rawMatches
    }

    /// 按起点升序、长度降序排序并合并重叠区间（例如 token=eyJ... 同时命中 urlSecret 和 jwt）
    private static func mergeOverlapping(_ matches: [RawMatch]) -> [RawMatch] {
        var sorted = matches
        sorted.sort { a, b in
            if a.nsRange.location != b.nsRange.location {
                return a.nsRange.location < b.nsRange.location
            }
            if a.nsRange.length != b.nsRange.length {
                return a.nsRange.length > b.nsRange.length
            }
            if a.isWhitelisted != b.isWhitelisted {
                return !a.isWhitelisted
            }
            return false
        }

        var merged: [RawMatch] = []
        for item in sorted {
            if var last = merged.last {
                let lastEnd = last.nsRange.location + last.nsRange.length
                let itemEnd = item.nsRange.location + item.nsRange.length
                if item.nsRange.location < lastEnd {
                    let unionEnd = max(lastEnd, itemEnd)
                    last.nsRange = NSRange(location: last.nsRange.location, length: unionEnd - last.nsRange.location)
                    last.isWhitelisted = last.isWhitelisted && item.isWhitelisted
                    merged[merged.count - 1] = last
                    continue
                }
            }
            merged.append(item)
        }
        return merged
    }

    private static func computeWhitelistRanges(
        in nsText: NSString,
        fullRange: NSRange,
        keywords: [String]
    ) -> [NSRange] {
        guard !keywords.isEmpty else { return [] }
        var ranges: [NSRange] = []
        for kw in keywords {
            var searchStart = fullRange.location
            let fullEnd = fullRange.location + fullRange.length
            while searchStart < fullEnd {
                let searchRange = NSRange(location: searchStart, length: fullEnd - searchStart)
                let found = nsText.range(of: kw, options: [.caseInsensitive], range: searchRange)
                guard found.location != NSNotFound, found.length > 0 else { break }
                ranges.append(found)
                searchStart = found.location + found.length
            }
        }
        return ranges
    }

    private static func isWhitelisted(
        kind: SensitiveKind,
        snippet: String,
        targetRange: NSRange,
        whitelist: [String],
        whitelistRanges: [NSRange]
    ) -> Bool {
        guard !whitelist.isEmpty else { return false }
        let lowerSnippet = snippet.lowercased()
        for entry in whitelist {
            let lowerEntry = entry.lowercased()
            if lowerSnippet == lowerEntry {
                return true
            }
            // 邮箱场景支持填域名白名单（如 example.com 豁免 admin@example.com），同时不对其他类别放开短词子串匹配
            if kind == .email, !lowerEntry.contains("@"), lowerEntry.contains(".") {
                if lowerSnippet.hasSuffix("@" + lowerEntry) {
                    return true
                }
            }
        }
        let targetEnd = targetRange.location + targetRange.length
        for wlRange in whitelistRanges {
            let wlEnd = wlRange.location + wlRange.length
            if wlRange.location <= targetRange.location && targetEnd <= wlEnd {
                return true
            }
        }
        return false
    }

    // MARK: - 精确误报过滤与校验

    private static func shouldIgnore(
        kind: SensitiveKind,
        snippet: String,
        in nsText: NSString,
        targetRange: NSRange
    ) -> Bool {
        switch kind {
        case .email:
            let lower = snippet.lowercased()
            if ignoredEmails.contains(lower) {
                return true
            }
            guard let tld = lower.split(separator: ".").last,
                  tld.count >= 2,
                  tld.allSatisfy({ $0.isASCII && $0.isLetter }) else {
                return true
            }
            return false

        case .ipAddress:
            if ignoredExactIPs.contains(snippet) || snippet.hasPrefix("0.") {
                return true
            }
            // 紧随 `.digits` 视为多段版本号
            let afterLoc = targetRange.location + targetRange.length
            if afterLoc + 1 < nsText.length,
               nsText.character(at: afterLoc) == 0x2E, // '.'
               let nextScalar = UnicodeScalar(nsText.character(at: afterLoc + 1)),
               CharacterSet.decimalDigits.contains(nextScalar) {
                return true
            }
            // 前缀上下文检查：v1.2.3.4 / version 1.2.3.4 / ver 1.2.3.4 / Chrome/124.0.0.1 等版本号（严格词边界，避免误伤 server / driver）
            if targetRange.location > 0 {
                let prefixLen = min(targetRange.location, 16)
                let prefixRange = NSRange(location: targetRange.location - prefixLen, length: prefixLen)
                let prefixLower = nsText.substring(with: prefixRange).lowercased()
                for marker in ignoredVersionPrefixes where hasWordBoundedSuffix(prefixLower, marker: marker) {
                    return true
                }
                if hasWordBoundedSuffix(prefixLower, marker: "v") {
                    return true
                }
            }
            return false

        case .idCard:
            return !isValidChineseIDCard(snippet)

        case .urlSecret, .dbConnection, .httpAuth, .apiKey:
            return isPlaceholderValue(snippet)

        default:
            return false
        }
    }

    private static func hasWordBoundedSuffix(_ text: String, marker: String) -> Bool {
        guard text.hasSuffix(marker) else { return false }
        let prefix = text.dropLast(marker.count)
        guard let prev = prefix.last else { return true }
        let isWordChar = (prev.isASCII && (prev.isLetter || prev.isNumber)) || prev == "_"
        return !isWordChar
    }

    private static func isPlaceholderValue(_ snippet: String) -> Bool {
        let lower = snippet.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if lower.isEmpty { return true }
        if placeholderTokens.contains(lower) {
            return true
        }
        // 全部由 `*` 或 `•` 组成的脱敏占位符
        if lower.count >= 2 && lower.allSatisfy({ $0 == "*" || $0 == "•" }) {
            return true
        }
        return false
    }

    /// 校验 18 位中国居民身份证号（真实日期 + GB 11643-1999 ISO 7064 Mod 11-2 校验位）
    private static func isValidChineseIDCard(_ id: String) -> Bool {
        let chars = Array(id.uppercased())
        guard chars.count == 18 else { return false }

        var digits: [Int] = []
        digits.reserveCapacity(17)
        for idx in 0..<17 {
            guard let ascii = chars[idx].asciiValue, ascii >= 48 && ascii <= 57 else {
                return false
            }
            digits.append(Int(ascii - 48))
        }

        let year = digits[6] * 1000 + digits[7] * 100 + digits[8] * 10 + digits[9]
        let month = digits[10] * 10 + digits[11]
        let day = digits[12] * 10 + digits[13]
        guard (1900...2099).contains(year), (1...12).contains(month), (1...31).contains(day) else {
            return false
        }
        let maxDay: Int
        switch month {
        case 1, 3, 5, 7, 8, 10, 12:
            maxDay = 31
        case 4, 6, 9, 11:
            maxDay = 30
        case 2:
            let isLeap = (year % 4 == 0 && year % 100 != 0) || (year % 400 == 0)
            maxDay = isLeap ? 29 : 28
        default:
            return false
        }
        guard day <= maxDay else { return false }

        let weights = [7, 9, 10, 5, 8, 4, 2, 1, 6, 3, 7, 9, 10, 5, 8, 4, 2]
        let checkTable: [Character] = ["1", "0", "X", "9", "8", "7", "6", "5", "4", "3", "2"]
        var sum = 0
        for idx in 0..<17 {
            sum += digits[idx] * weights[idx]
        }
        return chars[17] == checkTable[sum % 11]
    }

    // MARK: - ReDoS 安全检测

    /// 扫描分组嵌套量词、重叠分支重复分组与反向引用量词（防 ReDoS 回溯爆炸）
    /// 允许无前缀重叠的纯字面量分支重复（如 `(?:ab|cd)+`、`(?:foo|bar)+`）。
    private static func containsDangerousNestedQuantifier(_ pattern: String) -> Bool {
        struct GroupState {
            var hasQuantifier = false
            var hasAlternation = false
            var bodyStartIndex: Int
        }

        let chars = Array(pattern)
        var stack: [GroupState] = []
        var inCharClass = false
        var i = 0

        while i < chars.count {
            let ch = chars[i]
            if ch == "\\" {
                // 拦截反向引用量词（如 `\1+`、`\2*`、`\1{2,}`）
                if !inCharClass,
                   i + 1 < chars.count,
                   chars[i + 1].isASCII,
                   let digit = chars[i + 1].wholeNumberValue,
                   (1...9).contains(digit),
                   isRepeatingQuantifier(chars, at: i + 2) {
                    return true
                }
                i += 2
                continue
            }

            if inCharClass {
                if ch == "]" {
                    inCharClass = false
                }
                i += 1
                continue
            }

            switch ch {
            case "[":
                inCharClass = true
                // 字符类开头的 `]` 或 `^]` 为字面量
                if i + 1 < chars.count && chars[i + 1] == "]" {
                    i += 1
                } else if i + 2 < chars.count && chars[i + 1] == "^" && chars[i + 2] == "]" {
                    i += 2
                }
            case "(":
                var bodyStart = i + 1
                // 跳过 `(?...)` 非捕获/修饰前缀中的标志字符
                if i + 1 < chars.count && chars[i + 1] == "?" {
                    if i + 2 < chars.count && chars[i + 2] == ":" {
                        bodyStart = i + 3
                        i += 2
                    } else if i + 2 < chars.count && (chars[i + 2] == "=" || chars[i + 2] == "!") {
                        bodyStart = i + 3
                        i += 2
                    } else {
                        bodyStart = i + 2
                        i += 1
                    }
                }
                stack.append(GroupState(bodyStartIndex: bodyStart))
            case "|":
                if !stack.isEmpty {
                    stack[stack.count - 1].hasAlternation = true
                }
            case "+", "*", "?":
                if !stack.isEmpty {
                    stack[stack.count - 1].hasQuantifier = true
                }
            case "{":
                if isBraceQuantifier(chars, at: i), !stack.isEmpty {
                    stack[stack.count - 1].hasQuantifier = true
                }
            case ")":
                if let closed = stack.popLast() {
                    let nextIdx = i + 1
                    let outerRepeating = isRepeatingQuantifier(chars, at: nextIdx)
                    let outerAny = isAnyQuantifier(chars, at: nextIdx)
                    if outerRepeating {
                        if closed.hasQuantifier {
                            return true
                        }
                        if closed.hasAlternation,
                           closed.bodyStartIndex <= i,
                           isDangerousAlternation(chars[closed.bodyStartIndex..<i]) {
                            return true
                        }
                    }
                    if !stack.isEmpty && (closed.hasQuantifier || outerAny) {
                        stack[stack.count - 1].hasQuantifier = true
                    }
                }
            default:
                break
            }

            i += 1
        }

        return false
    }

    /// 仅当重复分组内的交替分支包含通配符/字符类/量词/空分支，或存在首字符重叠时判为高危
    private static func isDangerousAlternation(_ body: ArraySlice<Character>) -> Bool {
        var branches: [String] = []
        var current = ""
        var depth = 0
        var inCharClass = false
        var idx = body.startIndex

        while idx < body.endIndex {
            let ch = body[idx]
            if ch == "\\" {
                let next = body.index(after: idx)
                guard next < body.endIndex else { return true }
                let escaped = body[next]
                // 通配类转义在重复交替分组中视为高危
                if !inCharClass && ["w", "W", "d", "D", "s", "S", "b", "B"].contains(escaped) {
                    return true
                }
                current.append(escaped)
                idx = body.index(after: next)
                continue
            }
            if inCharClass {
                return true
            }
            switch ch {
            case "[":
                inCharClass = true
                return true
            case "(":
                depth += 1
                current.append(ch)
            case ")":
                depth -= 1
                current.append(ch)
            case ".", "+", "*", "?", "{":
                return true
            case "|":
                if depth == 0 {
                    branches.append(current)
                    current = ""
                } else {
                    current.append(ch)
                }
            default:
                current.append(ch)
            }
            idx = body.index(after: idx)
        }
        branches.append(current)

        guard branches.count >= 2 else { return false }
        var seenFirstChars = Set<Character>()
        for branch in branches {
            guard let first = branch.first else {
                // 空分支在重复量词下极易引发灾难性回溯
                return true
            }
            if !seenFirstChars.insert(first).inserted {
                return true
            }
        }
        return false
    }

    private static func isAnyQuantifier(_ chars: [Character], at index: Int) -> Bool {
        guard index < chars.count else { return false }
        let ch = chars[index]
        if ch == "+" || ch == "*" || ch == "?" {
            return true
        }
        if ch == "{" {
            return isBraceQuantifier(chars, at: index)
        }
        return false
    }

    private static func isBraceQuantifier(_ chars: [Character], at index: Int) -> Bool {
        guard index + 2 < chars.count, chars[index] == "{" else { return false }
        var j = index + 1
        var sawDigit = false
        while j < chars.count && chars[j].isASCII && chars[j].isNumber {
            sawDigit = true
            j += 1
        }
        guard sawDigit, j < chars.count else { return false }
        if chars[j] == "}" { return true }
        guard chars[j] == "," else { return false }
        j += 1
        while j < chars.count && chars[j].isASCII && chars[j].isNumber {
            j += 1
        }
        return j < chars.count && chars[j] == "}"
    }

    private static func isRepeatingQuantifier(_ chars: [Character], at index: Int) -> Bool {
        guard index < chars.count else { return false }
        let ch = chars[index]
        if ch == "+" || ch == "*" {
            return true
        }
        guard ch == "{", index + 2 < chars.count else { return false }
        var j = index + 1
        var minDigits = ""
        while j < chars.count && chars[j].isASCII && chars[j].isNumber {
            minDigits.append(chars[j])
            j += 1
        }
        guard let minVal = Int(minDigits), j < chars.count else { return false }
        if chars[j] == "}" {
            return minVal > 1
        }
        guard chars[j] == "," else { return false }
        j += 1
        var maxDigits = ""
        while j < chars.count && chars[j].isASCII && chars[j].isNumber {
            maxDigits.append(chars[j])
            j += 1
        }
        guard j < chars.count, chars[j] == "}" else { return false }
        if maxDigits.isEmpty {
            return true
        }
        return (Int(maxDigits) ?? 0) > 1
    }
}
