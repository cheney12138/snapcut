import Foundation

/// 文本剪贴板条目语义分类
public enum TextClipboardKind: String, Codable, Sendable, CaseIterable {
    case plain
    case url
    case code
    case color
    case ocr

    public var label: String {
        switch self {
        case .plain: return "文本"
        case .url: return "链接"
        case .code: return "代码"
        case .color: return "色值"
        case .ocr: return "OCR"
        }
    }

    public var symbolName: String {
        switch self {
        case .plain: return "doc.plaintext"
        case .url: return "link"
        case .code: return "chevron.left.forwardslash.chevron.right"
        case .color: return "paintpalette"
        case .ocr: return "text.viewfinder"
        }
    }
}

/// 文本剪贴板条目采集来源
public enum TextClipboardOrigin: String, Codable, Sendable, CaseIterable {
    case systemCopy
    case snapcutOCR
    case snapcutTable
    case snapcutQR
    case snapcutColor

    public var badgeTitle: String? {
        switch self {
        case .systemCopy: return nil
        case .snapcutOCR: return "OCR"
        case .snapcutTable: return "表格"
        case .snapcutQR: return "扫码"
        case .snapcutColor: return "取色"
        }
    }
}

/// 文本剪贴板历史条目（纯领域值类型）
public struct TextClipboardRecord: Identifiable, Equatable, Codable, Sendable {
    public let id: String
    public let text: String
    public let createdAt: Date
    public var lastUsedAt: Date
    public var sourceApp: String?
    public var sourceBundleID: String?
    public var kind: TextClipboardKind
    public var origin: TextClipboardOrigin
    public var isStarred: Bool
    public let charCount: Int
    public let lineCount: Int

    public init(
        id: String = UUID().uuidString,
        text: String,
        createdAt: Date = Date(),
        lastUsedAt: Date? = nil,
        sourceApp: String? = nil,
        sourceBundleID: String? = nil,
        kind: TextClipboardKind? = nil,
        origin: TextClipboardOrigin = .systemCopy,
        isStarred: Bool = false
    ) {
        self.id = id
        self.text = text
        self.createdAt = createdAt
        self.lastUsedAt = lastUsedAt ?? createdAt
        self.sourceApp = sourceApp
        self.sourceBundleID = sourceBundleID
        self.kind = kind ?? TextClipboardClassifier.classify(text: text, origin: origin)
        self.origin = origin
        self.isStarred = isStarred
        self.charCount = text.count
        self.lineCount = TextClipboardClassifier.lineCount(of: text)
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case text
        case createdAt
        case lastUsedAt
        case sourceApp
        case sourceBundleID
        case kind
        case origin
        case isStarred
        case charCount
        case lineCount
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decodeIfPresent(String.self, forKey: .id) ?? UUID().uuidString
        text = try container.decodeIfPresent(String.self, forKey: .text) ?? ""
        createdAt = try container.decodeIfPresent(Date.self, forKey: .createdAt) ?? .distantPast
        lastUsedAt = (try? container.decodeIfPresent(Date.self, forKey: .lastUsedAt)) ?? createdAt
        sourceApp = try? container.decodeIfPresent(String.self, forKey: .sourceApp)
        sourceBundleID = try? container.decodeIfPresent(String.self, forKey: .sourceBundleID)
        origin = (try? container.decodeIfPresent(TextClipboardOrigin.self, forKey: .origin)) ?? .systemCopy
        kind = (try? container.decodeIfPresent(TextClipboardKind.self, forKey: .kind))
            ?? TextClipboardClassifier.classify(text: text, origin: origin)
        isStarred = (try? container.decodeIfPresent(Bool.self, forKey: .isStarred)) ?? false
        charCount = (try? container.decodeIfPresent(Int.self, forKey: .charCount)) ?? text.count
        lineCount = (try? container.decodeIfPresent(Int.self, forKey: .lineCount))
            ?? TextClipboardClassifier.lineCount(of: text)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(text, forKey: .text)
        try container.encode(createdAt, forKey: .createdAt)
        try container.encode(lastUsedAt, forKey: .lastUsedAt)
        try container.encodeIfPresent(sourceApp, forKey: .sourceApp)
        try container.encodeIfPresent(sourceBundleID, forKey: .sourceBundleID)
        try container.encode(kind, forKey: .kind)
        try container.encode(origin, forKey: .origin)
        try container.encode(isStarred, forKey: .isStarred)
        try container.encode(charCount, forKey: .charCount)
        try container.encode(lineCount, forKey: .lineCount)
    }

    public var isMultiline: Bool { lineCount > 1 }

    /// 首条非空行，折叠连续空白/换行为单空格，最多 120 字符
    public var previewTitle: String {
        let lines = Self.nonEmptyCollapsedLines(from: text, limit: 1)
        return lines.first ?? ""
    }

    /// 第二条非空行（若存在），折叠空白后最多 120 字符；单行返回 nil
    public var previewSubtitle: String? {
        let lines = Self.nonEmptyCollapsedLines(from: text, limit: 2)
        guard lines.count >= 2 else { return nil }
        return lines[1]
    }

    private static func nonEmptyCollapsedLines(from text: String, limit: Int) -> [String] {
        guard limit > 0, !text.isEmpty else { return [] }
        var result: [String] = []
        let rawLines = text.split(omittingEmptySubsequences: true) { ch in
            ch == "\n" || ch == "\r" || ch == "\r\n"
        }
        for rawLine in rawLines {
            let collapsed = rawLine.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            if !collapsed.isEmpty {
                result.append(String(collapsed.prefix(120)))
                if result.count >= limit { break }
            }
        }
        return result
    }
}

/// 来源 App 统计面
public struct TextClipboardAppFacet: Equatable, Sendable {
    public let appName: String
    public let count: Int
    public let latestDate: Date

    public init(appName: String, count: Int, latestDate: Date) {
        self.appName = appName
        self.count = count
        self.latestDate = latestDate
    }
}

/// 文本分类与行数统计启发式（零系统框架依赖）
public enum TextClipboardClassifier {
    private static let colorRegex = try? NSRegularExpression(
        pattern: #"^(?:#(?:[0-9a-fA-F]{3}|[0-9a-fA-F]{6}|[0-9a-fA-F]{8})|(?:rgba?|hsla?)\(\s*(?:\d+(?:\.\d+)?|\.\d+)(?:deg|rad|turn)?%?(?:\s*[,\s/]\s*[-+]?(?:\d+(?:\.\d+)?|\.\d+)%?){2,3}\s*\))$"#,
        options: [.caseInsensitive]
    )

    private static let codeKeywordsOrPrefixes: [String] = [
        "func ",
        "class ",
        "struct ",
        "import ",
        "const ",
        "let ",
        "var ",
        "def ",
        "SELECT ",
        "curl ",
        "git ",
        "brew ",
        "npm ",
        "pnpm ",
        "yarn ",
        "swift ",
        "python3 ",
        "docker ",
        "kubectl ",
        "ssh ",
    ]

    public static func lineCount(of text: String) -> Int {
        guard !text.isEmpty else { return 0 }
        let bytes = Array(text.utf8)
        var lines = 1
        var index = 0
        while index < bytes.count {
            let byte = bytes[index]
            if byte == 0x0D { // \r
                lines += 1
                if index + 1 < bytes.count, bytes[index + 1] == 0x0A { // \r\n
                    index += 1
                }
            } else if byte == 0x0A { // \n
                lines += 1
            }
            index += 1
        }
        return lines
    }

    public static func classify(text: String, origin: TextClipboardOrigin) -> TextClipboardKind {
        switch origin {
        case .snapcutOCR, .snapcutTable, .snapcutQR:
            return .ocr
        case .snapcutColor:
            return .color
        case .systemCopy:
            break
        }

        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .plain }

        let isSingleLine = !trimmed.contains { $0 == "\n" || $0 == "\r" || $0 == "\r\n" }
        if isSingleLine {
            if matchesColor(trimmed) {
                return .color
            }
            if matchesURL(trimmed) {
                return .url
            }
        }

        if matchesCode(rawText: text, trimmed: trimmed) {
            return .code
        }

        return .plain
    }

    private static func matchesColor(_ trimmed: String) -> Bool {
        guard let regex = colorRegex else { return false }
        let range = NSRange(trimmed.startIndex..<trimmed.endIndex, in: trimmed)
        return regex.firstMatch(in: trimmed, options: [], range: range) != nil
    }

    private static func matchesURL(_ trimmed: String) -> Bool {
        guard !trimmed.contains(where: \.isWhitespace) else { return false }
        let lower = trimmed.lowercased()
        if lower.hasPrefix("http://") || lower.hasPrefix("https://") {
            guard let url = URL(string: trimmed),
                  let scheme = url.scheme?.lowercased(),
                  scheme == "http" || scheme == "https",
                  let host = url.host,
                  !host.isEmpty else {
                return false
            }
            return true
        }
        if lower.hasPrefix("mailto:") {
            let body = String(trimmed.dropFirst("mailto:".count))
            let address = body.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? ""
            let parts = address.split(separator: "@", omittingEmptySubsequences: false)
            return parts.count == 2 && !parts[0].isEmpty && !parts[1].isEmpty && parts[1].contains(".")
        }
        return false
    }

    private static func matchesCode(rawText: String, trimmed: String) -> Bool {
        if TextClipboardJSONInspector.looksLikeJSON(rawText) {
            return true
        }

        if ((trimmed.hasPrefix("{") && trimmed.hasSuffix("}"))
            || (trimmed.hasPrefix("[") && trimmed.hasSuffix("]")))
            && (trimmed.contains(":") || trimmed.contains("\"")) {
            return true
        }

        if trimmed.hasPrefix("#!/") {
            return true
        }

        let lines = rawText.split(omittingEmptySubsequences: false) { ch in
            ch == "\n" || ch == "\r" || ch == "\r\n"
        }

        for rawLine in lines {
            let lineTrimmed = rawLine.trimmingCharacters(in: .whitespaces)
            guard !lineTrimmed.isEmpty else { continue }
            for keyword in codeKeywordsOrPrefixes {
                if lineTrimmed.hasPrefix(keyword)
                    || lineTrimmed.contains(" " + keyword)
                    || lineTrimmed.contains("\t" + keyword) {
                    return true
                }
            }
        }

        if lineCount(of: rawText) > 1 {
            let hasIndentation = lines.contains { line in
                line.hasPrefix("  ") || line.hasPrefix("\t")
            }
            let hasCodePunctuation = (rawText.contains("{") && rawText.contains("}"))
                || rawText.contains("=>")
                || rawText.contains("->")
            if hasIndentation && hasCodePunctuation {
                return true
            }
        }

        return false
    }
}

/// 文本剪贴板隐私与存储校验过滤器
public enum TextClipboardPrivacyFilter {
    public static let maxByteCount: Int = 200 * 1024

    public static let defaultIgnoredBundleIDs: [String] = [
        "com.agilebits.onepassword",
        "com.agilebits.onepassword-osx",
        "com.agilebits.onepassword7",
        "com.1password.1password",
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

    public static let concealedPasteboardTypeIdentifiers: Set<String> = [
        "org.nspasteboard.ConcealedType",
        "org.nspasteboard.TransientType",
        "org.nspasteboard.AutoGeneratedType",
        "com.agilebits.onepassword",
        "com.typeit4me.clipping",
        "de.petermaurer.TransientPasteboardType",
    ]

    private static let concealedLowercased: Set<String> = Set(
        concealedPasteboardTypeIdentifiers.map { $0.lowercased() }
    )

    public static func shouldIgnore(
        pasteboardTypes: [String],
        sourceBundleID: String?,
        sourceAppName: String?,
        userIgnoredApps: [String]
    ) -> Bool {
        for type in pasteboardTypes {
            if concealedPasteboardTypeIdentifiers.contains(type)
                || concealedLowercased.contains(type.lowercased()) {
                return true
            }
        }

        let trimmedBundle = sourceBundleID?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let bundle = trimmedBundle, !bundle.isEmpty {
            if defaultIgnoredBundleIDs.contains(where: { $0.caseInsensitiveCompare(bundle) == .orderedSame }) {
                return true
            }
        }

        let trimmedApp = sourceAppName?.trimmingCharacters(in: .whitespacesAndNewlines)
        for rawEntry in userIgnoredApps {
            let entry = rawEntry.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !entry.isEmpty else { continue }
            if let bundle = trimmedBundle, !bundle.isEmpty, bundle.localizedCaseInsensitiveContains(entry) {
                return true
            }
            if let app = trimmedApp, !app.isEmpty, app.localizedCaseInsensitiveContains(entry) {
                return true
            }
        }

        return false
    }

    public static func sanitizedTextForStorage(_ raw: String) -> String? {
        guard !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }
        guard raw.utf8.count <= maxByteCount else {
            return nil
        }
        return raw
    }

    public static func parseIgnoredAppsInput(_ input: String) -> [String] {
        let normalizedCommas = input.replacingOccurrences(of: "，", with: ",")
        let parts = normalizedCommas.split(separator: ",", omittingEmptySubsequences: true)
        var result: [String] = []
        var seenLower: Set<String> = []
        for part in parts {
            let trimmed = part.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let key = trimmed.lowercased()
            if seenLower.insert(key).inserted {
                result.append(trimmed)
            }
        }
        return result
    }

    public static func formatIgnoredAppsInput(_ apps: [String]) -> String {
        apps.joined(separator: ", ")
    }
}

/// 文本剪贴板结构化筛选条件
public struct TextClipboardFilterCriteria: Equatable, Sendable {
    public var query: String
    public var starredOnly: Bool
    public var kind: TextClipboardKind?
    public var sourceApp: String?

    public init(
        query: String = "",
        starredOnly: Bool = false,
        kind: TextClipboardKind? = nil,
        sourceApp: String? = nil
    ) {
        self.query = query
        self.starredOnly = starredOnly
        self.kind = kind
        self.sourceApp = sourceApp
    }
}

/// 文本剪贴板搜索命中结果
public struct TextClipboardSearchMatch: Identifiable, Equatable, Sendable {
    public let record: TextClipboardRecord
    public var id: String { record.id }
    public let matchedSnippet: String?
    public let matchedTerms: [String]
    public let score: Int

    public init(
        record: TextClipboardRecord,
        matchedSnippet: String?,
        matchedTerms: [String],
        score: Int
    ) {
        self.record = record
        self.matchedSnippet = matchedSnippet
        self.matchedTerms = matchedTerms
        self.score = score
    }
}

/// 文本剪贴板搜索与来源统计纯领域算法
public enum TextClipboardSearch {
    public static func filter(
        _ records: [TextClipboardRecord],
        criteria: TextClipboardFilterCriteria
    ) -> [TextClipboardSearchMatch] {
        let trimmed = criteria.query.trimmingCharacters(in: .whitespacesAndNewlines)
        let parsed = parse(query: trimmed)
        let starredOnly = criteria.starredOnly || parsed.starredOnly
        let sourceApp = normalized(criteria.sourceApp)
        let kindFilters = parsed.kindFilters
        let appFilters = parsed.appFilters
        let plainWords = parsed.plainWords
        let fullStringProbe = parsed.hasFilterTokens
            ? plainWords.joined(separator: " ")
            : trimmed

        if plainWords.isEmpty {
            var browsed: [TextClipboardRecord] = []
            browsed.reserveCapacity(records.count)
            for record in records where matchesFilters(
                record,
                starredOnly: starredOnly,
                criteriaKind: criteria.kind,
                tokenKinds: kindFilters,
                sourceApp: sourceApp,
                appFilters: appFilters
            ) {
                browsed.append(record)
            }
            return browsed
                .sorted { lhs, rhs in
                    if lhs.isStarred != rhs.isStarred {
                        return lhs.isStarred
                    }
                    if lhs.lastUsedAt != rhs.lastUsedAt {
                        return lhs.lastUsedAt > rhs.lastUsedAt
                    }
                    if lhs.createdAt != rhs.createdAt {
                        return lhs.createdAt > rhs.createdAt
                    }
                    return lhs.id > rhs.id
                }
                .map { record in
                    TextClipboardSearchMatch(
                        record: record,
                        matchedSnippet: nil,
                        matchedTerms: [],
                        score: 0
                    )
                }
        }

        let tokens = plainWords
        let fullProbeLower = fullStringProbe.lowercased()
        var matches: [TextClipboardSearchMatch] = []
        matches.reserveCapacity(records.count)

        for record in records {
            guard matchesFilters(
                record,
                starredOnly: starredOnly,
                criteriaKind: criteria.kind,
                tokenKinds: kindFilters,
                sourceApp: sourceApp,
                appFilters: appFilters
            ) else { continue }

            var allMatched = true
            var score = 0
            var anyTextHit = false
            var anyAppHit = false

            for token in tokens {
                let hitText = record.text.localizedCaseInsensitiveContains(token)
                let hitApp = record.sourceApp?.localizedCaseInsensitiveContains(token) ?? false
                let hitKind = record.kind.label.localizedCaseInsensitiveContains(token)
                let hitOrigin = record.origin.badgeTitle?.localizedCaseInsensitiveContains(token) ?? false

                guard hitText || hitApp || hitKind || hitOrigin else {
                    allMatched = false
                    break
                }

                if hitText { anyTextHit = true; score += 20 }
                if hitApp { anyAppHit = true; score += 30 }
                if hitKind { score += 15 }
                if hitOrigin { score += 15 }
            }

            guard allMatched else { continue }

            if !fullStringProbe.isEmpty {
                let trimmedRecordText = record.text.trimmingCharacters(in: .whitespacesAndNewlines)
                if record.text.caseInsensitiveCompare(fullStringProbe) == .orderedSame
                    || trimmedRecordText.caseInsensitiveCompare(fullStringProbe) == .orderedSame {
                    score += 150
                } else if trimmedRecordText.lowercased().hasPrefix(fullProbeLower) {
                    score += 100
                } else if record.text.localizedCaseInsensitiveContains(fullStringProbe) {
                    score += 60
                }

                if let app = record.sourceApp {
                    if app.caseInsensitiveCompare(fullStringProbe) == .orderedSame {
                        score += 120
                    } else if app.lowercased().hasPrefix(fullProbeLower) {
                        score += 90
                    } else if app.localizedCaseInsensitiveContains(fullStringProbe) {
                        score += 70
                    }
                }
            }

            let snippet: String?
            if anyTextHit {
                snippet = extractSnippet(from: record.text, terms: tokens)
            } else if anyAppHit, let app = record.sourceApp {
                snippet = extractSnippet(from: app, terms: tokens)
            } else {
                snippet = nil
            }

            matches.append(
                TextClipboardSearchMatch(
                    record: record,
                    matchedSnippet: snippet,
                    matchedTerms: tokens,
                    score: score
                )
            )
        }

        return matches.sorted { lhs, rhs in
            if lhs.score != rhs.score {
                return lhs.score > rhs.score
            }
            if lhs.record.isStarred != rhs.record.isStarred {
                return lhs.record.isStarred
            }
            if lhs.record.lastUsedAt != rhs.record.lastUsedAt {
                return lhs.record.lastUsedAt > rhs.record.lastUsedAt
            }
            if lhs.record.createdAt != rhs.record.createdAt {
                return lhs.record.createdAt > rhs.record.createdAt
            }
            return lhs.record.id > rhs.record.id
        }
    }

    public static func appFacets(
        from records: [TextClipboardRecord],
        limit: Int = 5
    ) -> [TextClipboardAppFacet] {
        guard limit > 0 else { return [] }
        var stats: [String: (name: String, count: Int, latest: Date)] = [:]
        for record in records {
            guard let name = normalized(record.sourceApp) else { continue }
            let key = name.lowercased()
            if var existing = stats[key] {
                existing.count += 1
                if record.lastUsedAt > existing.latest {
                    existing.latest = record.lastUsedAt
                    existing.name = name
                }
                stats[key] = existing
            } else {
                stats[key] = (name, 1, record.lastUsedAt)
            }
        }
        let ordered = stats.values.sorted { lhs, rhs in
            if lhs.count != rhs.count { return lhs.count > rhs.count }
            if lhs.latest != rhs.latest { return lhs.latest > rhs.latest }
            return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }
        return ordered.prefix(limit).map {
            TextClipboardAppFacet(appName: $0.name, count: $0.count, latestDate: $0.latest)
        }
    }

    // MARK: - Private

    private struct ParsedQuery {
        var starredOnly = false
        var kindFilters: [TextClipboardKind] = []
        var appFilters: [String] = []
        var plainWords: [String] = []
        var hasFilterTokens: Bool {
            starredOnly || !kindFilters.isEmpty || !appFilters.isEmpty
        }
    }

    private static func parse(query: String) -> ParsedQuery {
        var parsed = ParsedQuery()
        guard !query.isEmpty else { return parsed }
        for raw in query.split(whereSeparator: \.isWhitespace).map(String.init) {
            guard raw.hasPrefix("@") else {
                parsed.plainWords.append(raw)
                continue
            }
            let name = raw.dropFirst().trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else { continue }
            let lower = name.lowercased()
            if lower == "star" || name == "星标" {
                parsed.starredOnly = true
            } else if lower == "url" || name == "链接" {
                if !parsed.kindFilters.contains(.url) { parsed.kindFilters.append(.url) }
            } else if lower == "code" || name == "代码" {
                if !parsed.kindFilters.contains(.code) { parsed.kindFilters.append(.code) }
            } else if lower == "ocr" {
                if !parsed.kindFilters.contains(.ocr) { parsed.kindFilters.append(.ocr) }
            } else if lower == "color" || name == "色值" {
                if !parsed.kindFilters.contains(.color) { parsed.kindFilters.append(.color) }
            } else if !parsed.appFilters.contains(where: { $0.caseInsensitiveCompare(name) == .orderedSame }) {
                parsed.appFilters.append(name)
            }
        }
        return parsed
    }

    private static func matchesFilters(
        _ record: TextClipboardRecord,
        starredOnly: Bool,
        criteriaKind: TextClipboardKind?,
        tokenKinds: [TextClipboardKind],
        sourceApp: String?,
        appFilters: [String]
    ) -> Bool {
        if starredOnly, !record.isStarred { return false }
        if let criteriaKind, record.kind != criteriaKind { return false }
        if !tokenKinds.isEmpty {
            guard tokenKinds.allSatisfy({ record.kind == $0 }) else { return false }
        }
        let recordApp = normalized(record.sourceApp)
        if let sourceApp {
            guard let recordApp, recordApp.caseInsensitiveCompare(sourceApp) == .orderedSame else {
                return false
            }
        }
        if !appFilters.isEmpty {
            guard let recordApp else { return false }
            guard appFilters.allSatisfy({ recordApp.localizedCaseInsensitiveContains($0) }) else {
                return false
            }
        }
        return true
    }

    private static func normalized(_ text: String?) -> String? {
        guard let trimmed = text?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    public static func extractSnippet(
        from text: String,
        terms: [String],
        maxLength: Int = 96
    ) -> String? {
        let normalized = text
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
        guard !normalized.isEmpty, maxLength > 0 else { return nil }

        let totalCount = normalized.count
        if totalCount <= maxLength {
            return normalized
        }

        var earliestRange: Range<String.Index>?
        for term in terms where !term.isEmpty {
            if let range = normalized.range(of: term, options: .caseInsensitive) {
                if let current = earliestRange {
                    if range.lowerBound < current.lowerBound {
                        earliestRange = range
                    }
                } else {
                    earliestRange = range
                }
            }
        }

        guard let matchRange = earliestRange else {
            if maxLength == 1 {
                return String(normalized.prefix(1))
            }
            return String(normalized.prefix(maxLength - 1)) + "…"
        }

        let matchStart = normalized.distance(from: normalized.startIndex, to: matchRange.lowerBound)
        let matchLength = normalized.distance(from: matchRange.lowerBound, to: matchRange.upperBound)

        let rawContextBudget = max(0, maxLength - matchLength)
        let rawStart = max(0, matchStart - rawContextBudget / 2)
        let rawEnd = min(totalCount, rawStart + maxLength)
        let adjustedRawStart = (rawEnd == totalCount) ? max(0, rawEnd - maxLength) : rawStart

        let needsLeading = adjustedRawStart > 0
        let needsTrailing = rawEnd < totalCount
        let ellipsisCost = (needsLeading ? 1 : 0) + (needsTrailing ? 1 : 0)
        let contentBudget = max(1, maxLength - ellipsisCost)

        let sliceStart: Int
        let sliceEnd: Int
        if matchLength >= contentBudget {
            sliceStart = matchStart
            sliceEnd = min(totalCount, matchStart + contentBudget)
        } else {
            let before = (contentBudget - matchLength) / 2
            var start = max(0, matchStart - before)
            let end = min(totalCount, start + contentBudget)
            if end == totalCount {
                start = max(0, end - contentBudget)
            }
            sliceStart = start
            sliceEnd = end
        }

        let startIndex = normalized.index(normalized.startIndex, offsetBy: sliceStart)
        let endIndex = normalized.index(normalized.startIndex, offsetBy: sliceEnd)
        var snippet = String(normalized[startIndex..<endIndex])

        if sliceStart > 0 {
            snippet = "…" + snippet
        }
        if sliceEnd < totalCount {
            snippet += "…"
        }
        return snippet
    }
}

/// 文本剪贴板去重置顶、星标护城河与按天清理纯策略
public enum TextClipboardRetention {
    public static let maxStarredHardCap: Int = 200

    public static func upsert(
        _ incoming: TextClipboardRecord,
        into existing: [TextClipboardRecord],
        maxUnstarred: Int
    ) -> [TextClipboardRecord] {
        var mergedRecord = incoming
        var remaining: [TextClipboardRecord] = []
        remaining.reserveCapacity(existing.count)

        var foundOld: TextClipboardRecord?
        for item in existing {
            if item.text == incoming.text {
                if foundOld == nil {
                    foundOld = item
                }
            } else {
                remaining.append(item)
            }
        }

        if let old = foundOld {
            let keepOldOrigin = old.origin != .systemCopy && incoming.origin == .systemCopy
            let incomingApp = nonEmpty(incoming.sourceApp)
            let incomingBundle = nonEmpty(incoming.sourceBundleID)

            mergedRecord = TextClipboardRecord(
                id: old.id,
                text: old.text,
                createdAt: old.createdAt,
                lastUsedAt: max(old.lastUsedAt, incoming.lastUsedAt),
                sourceApp: incomingApp ?? old.sourceApp,
                sourceBundleID: incomingBundle ?? old.sourceBundleID,
                kind: keepOldOrigin ? old.kind : incoming.kind,
                origin: keepOldOrigin ? old.origin : incoming.origin,
                isStarred: old.isStarred
            )
        }

        // 将合并/新条目置前，按 lastUsedAt 降序整理（同时间戳保持 head 在前及原有顺序）
        let combined = [mergedRecord] + remaining
        let sorted = combined.enumerated()
            .sorted { lhs, rhs in
                if lhs.element.lastUsedAt != rhs.element.lastUsedAt {
                    return lhs.element.lastUsedAt > rhs.element.lastUsedAt
                }
                return lhs.offset < rhs.offset
            }
            .map(\.element)

        let unstarredCap = max(1, maxUnstarred)
        var keptUnstarred = 0
        var keptStarred = 0
        var retained: [TextClipboardRecord] = []
        retained.reserveCapacity(sorted.count)

        for record in sorted {
            if record.isStarred {
                if keptStarred < maxStarredHardCap {
                    retained.append(record)
                    keptStarred += 1
                }
            } else {
                if keptUnstarred < unstarredCap {
                    retained.append(record)
                    keptUnstarred += 1
                }
            }
        }

        return retained
    }

    public static func pruneExpired(
        _ records: [TextClipboardRecord],
        maxAgeDays: Int,
        now: Date = Date()
    ) -> [TextClipboardRecord] {
        guard maxAgeDays > 0 else { return records }
        let maxAgeSeconds = Double(maxAgeDays) * 86_400
        return records.filter { record in
            if record.isStarred { return true }
            return now.timeIntervalSince(record.lastUsedAt) <= maxAgeSeconds
        }
    }

    private static func nonEmpty(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return nil
        }
        return value
    }
}
