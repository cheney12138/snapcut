import CoreGraphics
import Foundation

/// 可重编历史会话载荷（落盘为独立 sidecar JSON，支持 ⌘Z 逐条撤回与画布等比还原）
public struct EditableSessionPayload: Equatable, Codable, Sendable {
    /// 导出时选区的逻辑 pt 尺寸，重开时可按新画布比例精确缩放还原标注
    public var canvasSize: CGSize
    public var annotations: [AnnotationModel]
    public var strokeWidth: CGFloat
    /// 局部框选区域（矩形/椭圆/聚光灯/高亮）对应的 OCR 文本（键为标注下标字符串）
    public var regionOCRTexts: [String: String]?

    public init(
        canvasSize: CGSize,
        annotations: [AnnotationModel],
        strokeWidth: CGFloat = 2,
        regionOCRTexts: [String: String]? = nil
    ) {
        self.canvasSize = canvasSize
        self.annotations = annotations
        self.strokeWidth = strokeWidth
        self.regionOCRTexts = regionOCRTexts
    }

    private enum CodingKeys: String, CodingKey {
        case canvasSize
        case annotations
        case strokeWidth
        case regionOCRTexts
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        canvasSize = try container.decode(CGSize.self, forKey: .canvasSize)
        annotations = try container.decodeIfPresent([AnnotationModel].self, forKey: .annotations) ?? []
        strokeWidth = try container.decodeIfPresent(CGFloat.self, forKey: .strokeWidth) ?? 2
        regionOCRTexts = try container.decodeIfPresent([String: String].self, forKey: .regionOCRTexts)
    }

    public var regionOCRByIndex: [Int: String] {
        guard let regionOCRTexts else { return [:] }
        var result: [Int: String] = [:]
        result.reserveCapacity(regionOCRTexts.count)
        for (key, value) in regionOCRTexts {
            if let idx = Int(key) {
                let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    result[idx] = trimmed
                }
            }
        }
        return result
    }
}

/// 导出写入历史时携带的可选上下文（内存瞬态，不直接序列化进 index JSON）
public struct HistoryCaptureMetadata: Sendable {
    public var sourceApp: String?
    public var sourceBundleID: String?
    public var windowTitle: String?
    public var baseImage: CGImage?
    public var canvasSize: CGSize?
    public var annotations: [AnnotationModel]
    public var strokeWidth: CGFloat
    public var semanticContext: CaptureSemanticContextFile?
    public var semanticContextProvider: (@Sendable () async -> CaptureSemanticContextFile?)?

    public init(
        sourceApp: String? = nil,
        sourceBundleID: String? = nil,
        windowTitle: String? = nil,
        baseImage: CGImage? = nil,
        canvasSize: CGSize? = nil,
        annotations: [AnnotationModel] = [],
        strokeWidth: CGFloat = 2,
        semanticContext: CaptureSemanticContextFile? = nil,
        semanticContextProvider: (@Sendable () async -> CaptureSemanticContextFile?)? = nil
    ) {
        self.sourceApp = sourceApp
        self.sourceBundleID = sourceBundleID
        self.windowTitle = windowTitle
        self.baseImage = baseImage
        self.canvasSize = canvasSize
        self.annotations = annotations
        self.strokeWidth = strokeWidth
        self.semanticContext = semanticContext
        self.semanticContextProvider = semanticContextProvider
    }
}

/// 历史条目媒体类型（向后兼容：旧版 index.json 缺此字段默认 `.image`）
public enum HistoryMediaKind: String, Codable, Sendable {
    case image
    case video
    case gif
}

/// 历史条目元数据（可持久化索引与跨会话搜索的纯领域模型）
public struct HistoryRecord: Identifiable, Equatable, Codable, Sendable {
    public let id: String
    public let createdAt: Date
    public let width: Int
    public let height: Int
    public var sourceApp: String?
    /// 来源应用 Bundle ID（可选，旧版 index.json 缺省为 nil，供 MCP 按 bundle id 过滤）
    public var sourceBundleID: String? = nil
    public var windowTitle: String?
    public var ocrText: String
    public var hasEditableAnnotations: Bool
    /// 星标置顶（v0.5 #9）：星标条目永久免于普通 LRU 淘汰，并在浏览态严格置顶
    public var isStarred: Bool = false
    /// 媒体类型（截图 / MP4 录屏 / GIF 动图）
    public var mediaKind: HistoryMediaKind = .image
    /// 录屏 / GIF 在用户磁盘上的原文件路径（绝不拷贝原视频进 history 目录）
    public var mediaFilePath: String? = nil
    /// 媒体时长（秒）
    public var mediaDuration: TimeInterval? = nil
    /// 媒体文件体积（字节）
    public var mediaFileSizeBytes: Int64? = nil
    /// 用户标注文本与框选区 OCR 摘要（供 MCP 与搜索高权匹配，旧版 index.json 缺省为 nil）
    public var annotationText: String? = nil

    public var isMediaRecording: Bool { mediaKind != .image }
    public var mediaFileURL: URL? { mediaFilePath.map { URL(fileURLWithPath: $0) } }

    public init(
        id: String,
        createdAt: Date,
        width: Int,
        height: Int,
        sourceApp: String? = nil,
        sourceBundleID: String? = nil,
        windowTitle: String? = nil,
        ocrText: String = "",
        hasEditableAnnotations: Bool = false,
        isStarred: Bool = false,
        mediaKind: HistoryMediaKind = .image,
        mediaFilePath: String? = nil,
        mediaDuration: TimeInterval? = nil,
        mediaFileSizeBytes: Int64? = nil,
        annotationText: String? = nil
    ) {
        self.id = id
        self.createdAt = createdAt
        self.width = width
        self.height = height
        self.sourceApp = sourceApp
        self.sourceBundleID = sourceBundleID
        self.windowTitle = windowTitle
        self.ocrText = ocrText
        self.hasEditableAnnotations = hasEditableAnnotations
        self.isStarred = isStarred
        self.mediaKind = mediaKind
        self.mediaFilePath = mediaFilePath
        self.mediaDuration = mediaDuration
        self.mediaFileSizeBytes = mediaFileSizeBytes
        self.annotationText = annotationText
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case createdAt
        case width
        case height
        case sourceApp
        case sourceBundleID
        case windowTitle
        case ocrText
        case hasEditableAnnotations
        case isStarred
        case mediaKind
        case mediaFilePath
        case mediaDuration
        case mediaFileSizeBytes
        case annotationText
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        createdAt = try container.decodeIfPresent(Date.self, forKey: .createdAt) ?? .distantPast
        width = try container.decodeIfPresent(Int.self, forKey: .width) ?? 0
        height = try container.decodeIfPresent(Int.self, forKey: .height) ?? 0
        sourceApp = try container.decodeIfPresent(String.self, forKey: .sourceApp)
        sourceBundleID = try container.decodeIfPresent(String.self, forKey: .sourceBundleID)
        windowTitle = try container.decodeIfPresent(String.self, forKey: .windowTitle)
        ocrText = try container.decodeIfPresent(String.self, forKey: .ocrText) ?? ""
        hasEditableAnnotations = try container.decodeIfPresent(Bool.self, forKey: .hasEditableAnnotations) ?? false
        // 旧版 index.json 无此字段：缺省即未星标（100% 向后兼容）
        isStarred = try container.decodeIfPresent(Bool.self, forKey: .isStarred) ?? false
        // 旧版 index.json 无媒体字段：缺省即普通截图（100% 向后兼容）
        mediaKind = try container.decodeIfPresent(HistoryMediaKind.self, forKey: .mediaKind) ?? .image
        mediaFilePath = try container.decodeIfPresent(String.self, forKey: .mediaFilePath)
        mediaDuration = try container.decodeIfPresent(TimeInterval.self, forKey: .mediaDuration)
        mediaFileSizeBytes = try container.decodeIfPresent(Int64.self, forKey: .mediaFileSizeBytes)
        annotationText = try container.decodeIfPresent(String.self, forKey: .annotationText)
    }
}

/// 历史搜索命中结果
public struct HistorySearchMatch: Identifiable, Equatable, Sendable {
    public let record: HistoryRecord
    public var id: String { record.id }
    public let matchedSnippet: String?
    public let matchedTerms: [String]
    public let score: Int

    public init(
        record: HistoryRecord,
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

/// 视觉记忆库结构化过滤条件（v0.5 #9：胶囊栏 + `@App` / `@star` 语法双轨合一；M10 增加录屏过滤）
public struct HistoryFilterCriteria: Equatable, Sendable {
    /// 搜索框原始文本（可含 `@App` / `@star` / `@星标` / `@rec` / `@录屏` 前缀 token）
    public var query: String
    /// 胶囊栏「★ 星标」开关
    public var starredOnly: Bool
    /// 胶囊栏选中的精确来源 App（大小写不敏感全等匹配）
    public var sourceApp: String?
    /// 胶囊栏「录屏」开关（仅看 MP4 录屏与 GIF 动图）
    public var recordingsOnly: Bool

    public init(
        query: String = "",
        starredOnly: Bool = false,
        sourceApp: String? = nil,
        recordingsOnly: Bool = false
    ) {
        self.query = query
        self.starredOnly = starredOnly
        self.sourceApp = sourceApp
        self.recordingsOnly = recordingsOnly
    }
}

/// 来源 App 统计面（胶囊栏前 N 个高频来源）
public struct HistoryAppFacet: Equatable, Sendable {
    public let appName: String
    public let count: Int
    public let latestDate: Date

    public init(appName: String, count: Int, latestDate: Date) {
        self.appName = appName
        self.count = count
        self.latestDate = latestDate
    }
}

/// 历史检索纯领域算法（零 UI/存储依赖）
public enum HistorySearch {
    /// 按查询词过滤并排序历史记录（向后兼容入口，等价于无结构化筛选条件）
    public static func filter(_ records: [HistoryRecord], query: String) -> [HistorySearchMatch] {
        filter(records, criteria: HistoryFilterCriteria(query: query))
    }

    /// 结构化过滤 + 打分排序（v0.5 #9）
    ///
    /// - 解析 `query` 中的 `@token`：`@star` / `@星标` 开启星标过滤，其余 `@xxx` 作为来源 App 子串过滤；
    /// - `criteria.starredOnly` / `criteria.sourceApp` 来自胶囊栏，与 `@` 语法无缝叠加；
    /// - 无普通搜索词（纯浏览 / 仅点胶囊或 `@App`）：星标严格置顶，组内按时间降序；
    /// - 有普通搜索词：按相关性 `score` 降序，同分星标优先，再按时间降序。
    public static func filter(
        _ records: [HistoryRecord],
        criteria: HistoryFilterCriteria
    ) -> [HistorySearchMatch] {
        let trimmed = criteria.query.trimmingCharacters(in: .whitespacesAndNewlines)
        let parsed = parse(query: trimmed)
        let starredOnly = criteria.starredOnly || parsed.starredOnly
        let recordingsOnly = criteria.recordingsOnly || parsed.recordingsOnly
        let gifOnly = parsed.gifOnly
        let sourceApp = normalized(criteria.sourceApp)
        let appFilters = parsed.appFilters
        let plainWords = parsed.plainWords
        // 全串命中加分只用「普通词」部分：带 @ token 时不能用整串（否则永远命中不了）
        let fullStringProbe = parsed.hasFilterTokens
            ? plainWords.joined(separator: " ")
            : trimmed

        // 纯浏览态（无普通词）：过滤后星标严格置顶，组内按时间降序
        if plainWords.isEmpty {
            var browsed: [HistoryRecord] = []
            browsed.reserveCapacity(records.count)
            for record in records where matchesFilters(
                record,
                starredOnly: starredOnly,
                recordingsOnly: recordingsOnly,
                gifOnly: gifOnly,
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
                    if lhs.createdAt != rhs.createdAt {
                        return lhs.createdAt > rhs.createdAt
                    }
                    return lhs.id > rhs.id
                }
                .map { record in
                    HistorySearchMatch(
                        record: record,
                        matchedSnippet: extractSnippet(from: record.ocrText, terms: []),
                        matchedTerms: [],
                        score: 0
                    )
                }
        }

        let tokens = plainWords
        let calendar = Calendar.current

        var matches: [HistorySearchMatch] = []
        matches.reserveCapacity(records.count)

        for record in records {
            guard matchesFilters(
                record,
                starredOnly: starredOnly,
                recordingsOnly: recordingsOnly,
                gifOnly: gifOnly,
                sourceApp: sourceApp,
                appFilters: appFilters
            ) else { continue }

            let sizeText = "\(record.width)x\(record.height)"
            let sizeCrossText = "\(record.width)×\(record.height)"
            let comps = calendar.dateComponents([.year, .month, .day], from: record.createdAt)
            let dateFull = String(
                format: "%04d-%02d-%02d",
                comps.year ?? 0,
                comps.month ?? 0,
                comps.day ?? 0
            )
            let dateShort = String(
                format: "%02d-%02d",
                comps.month ?? 0,
                comps.day ?? 0
            )
            let mediaFileName = record.mediaFileURL?.lastPathComponent
            let mediaKeywords: [String] = {
                guard record.isMediaRecording else { return [] }
                var tags: [String] = record.mediaKind == .gif
                    ? ["gif", "动图", "录屏"]
                    : ["mp4", "video", "录屏", "视频"]
                if let ext = record.mediaFileURL?.pathExtension.lowercased(),
                   !ext.isEmpty,
                   !tags.contains(ext) {
                    tags.append(ext)
                }
                return tags
            }()

            var allMatched = true
            var score = 0
            var anyOCRHit = false
            var anyAnnotationHit = false

            for token in tokens {
                let hitAnnotation = record.annotationText?.localizedCaseInsensitiveContains(token) ?? false
                let hitOCR = record.ocrText.localizedCaseInsensitiveContains(token)
                let hitApp = record.sourceApp?.localizedCaseInsensitiveContains(token) ?? false
                let hitTitle = record.windowTitle?.localizedCaseInsensitiveContains(token) ?? false
                let hitFileName = mediaFileName?.localizedCaseInsensitiveContains(token) ?? false
                let hitMediaKeyword = mediaKeywords.contains { tag in
                    tag.caseInsensitiveCompare(token) == .orderedSame
                        || (token.count >= 2 && tag.localizedCaseInsensitiveContains(token))
                }
                let hitMeta = sizeText.localizedCaseInsensitiveContains(token)
                    || sizeCrossText.localizedCaseInsensitiveContains(token)
                    || dateFull.localizedCaseInsensitiveContains(token)
                    || dateShort.localizedCaseInsensitiveContains(token)
                    || hitMediaKeyword

                guard hitAnnotation || hitOCR || hitApp || hitTitle || hitFileName || hitMeta else {
                    allMatched = false
                    break
                }

                if hitAnnotation { anyAnnotationHit = true; score += 45 }
                if hitOCR { anyOCRHit = true; score += 20 }
                if hitApp { score += 30 }
                if hitTitle || hitFileName { score += 25 }
                if hitMeta { score += 10 }
            }

            guard allMatched else { continue }

            // 全串精确命中加分（annotationText / sourceApp / windowTitle / mediaFileName / ocrText）
            if let ann = record.annotationText, ann.localizedCaseInsensitiveContains(fullStringProbe) {
                score += 90
            }
            if let app = record.sourceApp {
                if app.caseInsensitiveCompare(fullStringProbe) == .orderedSame {
                    score += 120
                } else if app.localizedCaseInsensitiveContains(fullStringProbe) {
                    score += 80
                }
            }
            if let titleOrFile = record.windowTitle ?? mediaFileName,
               titleOrFile.localizedCaseInsensitiveContains(fullStringProbe) {
                score += 60
            } else if let mediaFileName, mediaFileName.localizedCaseInsensitiveContains(fullStringProbe) {
                score += 60
            }
            if record.ocrText.localizedCaseInsensitiveContains(fullStringProbe) {
                score += 50
            }

            let snippet: String?
            if anyAnnotationHit,
               let annotationSnippet = extractSnippet(from: record.annotationText ?? "", terms: tokens) {
                snippet = annotationSnippet
            } else if anyOCRHit {
                snippet = extractSnippet(from: record.ocrText, terms: tokens)
            } else if let title = record.windowTitle,
                      let titleSnippet = extractSnippet(from: title, terms: tokens) {
                snippet = titleSnippet
            } else if let mediaFileName,
                      let fileSnippet = extractSnippet(from: mediaFileName, terms: tokens) {
                snippet = fileSnippet
            } else if let app = record.sourceApp,
                      let appSnippet = extractSnippet(from: app, terms: tokens) {
                snippet = appSnippet
            } else {
                snippet = nil
            }

            matches.append(
                HistorySearchMatch(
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
            // 同分时星标优先置顶，再按时间降序
            if lhs.record.isStarred != rhs.record.isStarred {
                return lhs.record.isStarred
            }
            if lhs.record.createdAt != rhs.record.createdAt {
                return lhs.record.createdAt > rhs.record.createdAt
            }
            return lhs.record.id > rhs.record.id
        }
    }

    /// 统计有效来源 App 面：按出现次数降序，同数按最近出现时间降序，取前 `limit` 个
    public static func appFacets(from records: [HistoryRecord], limit: Int = 6) -> [HistoryAppFacet] {
        guard limit > 0 else { return [] }
        var stats: [String: (name: String, count: Int, latest: Date)] = [:]
        for record in records {
            guard let name = normalized(record.sourceApp) else { continue }
            let key = name.lowercased()
            if var existing = stats[key] {
                existing.count += 1
                if record.createdAt > existing.latest {
                    existing.latest = record.createdAt
                    existing.name = name
                }
                stats[key] = existing
            } else {
                stats[key] = (name, 1, record.createdAt)
            }
        }
        let ordered = stats.values.sorted { lhs, rhs in
            if lhs.count != rhs.count { return lhs.count > rhs.count }
            if lhs.latest != rhs.latest { return lhs.latest > rhs.latest }
            return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }
        return ordered.prefix(limit).map { HistoryAppFacet(appName: $0.name, count: $0.count, latestDate: $0.latest) }
    }

    // MARK: - 私有：`@token` 解析与结构化过滤

    /// `@App` / `@star` / `@rec` 解析结果（纯内部形态，不外泄）
    private struct ParsedQuery {
        var starredOnly = false
        var recordingsOnly = false
        var gifOnly = false
        var appFilters: [String] = []
        var plainWords: [String] = []
        var hasFilterTokens: Bool { starredOnly || recordingsOnly || !appFilters.isEmpty }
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
            // 裸 `@`（用户刚敲下还没输 App 名）忽略，不当作过滤词把结果清零
            guard !name.isEmpty else { continue }
            let lower = name.lowercased()
            if lower == "star" || name == "星标" {
                parsed.starredOnly = true
            } else if lower == "rec" || name == "录屏" || lower == "video" {
                parsed.recordingsOnly = true
            } else if lower == "gif" {
                parsed.recordingsOnly = true
                parsed.gifOnly = true
            } else if !parsed.appFilters.contains(where: { $0.caseInsensitiveCompare(name) == .orderedSame }) {
                parsed.appFilters.append(name)
            }
        }
        return parsed
    }

    private static func matchesFilters(
        _ record: HistoryRecord,
        starredOnly: Bool,
        recordingsOnly: Bool,
        gifOnly: Bool,
        sourceApp: String?,
        appFilters: [String]
    ) -> Bool {
        if starredOnly, !record.isStarred { return false }
        if recordingsOnly, !record.isMediaRecording { return false }
        if gifOnly, record.mediaKind != .gif { return false }
        let recordApp = normalized(record.sourceApp)
        let recordBundleID = normalized(record.sourceBundleID)
        if let sourceApp {
            let appMatched = recordApp?.caseInsensitiveCompare(sourceApp) == .orderedSame
            let bundleMatched = recordBundleID?.caseInsensitiveCompare(sourceApp) == .orderedSame
            guard appMatched || bundleMatched else {
                return false
            }
        }
        if !appFilters.isEmpty {
            guard recordApp != nil || recordBundleID != nil else { return false }
            let allMatched = appFilters.allSatisfy { term in
                (recordApp?.localizedCaseInsensitiveContains(term) == true)
                    || (recordBundleID?.localizedCaseInsensitiveContains(term) == true)
            }
            guard allMatched else {
                return false
            }
        }
        return true
    }

    private static func normalized(_ text: String?) -> String? {
        guard let trimmed = text?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else { return nil }
        return trimmed
    }

    /// 压缩换行与多余空白，定位首个命中词并居中截取干净单行摘要（必要时首尾加 `…`）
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

        // 查找最早出现的非空检索词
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

/// 历史库保留（防淘汰）纯策略：星标免于普通 LRU，只受独立硬上限约束。
///
/// 单独放进 Core/Domain 的原因：淘汰规则是产品护城河（「常用参考图截多了不能丢」），
/// 必须能被纯 Core 单测直接验证，而不是埋在 `HistoryStore` 的 @MainActor 私有方法里。
public enum HistoryRetention {
    /// 星标条目的安全硬上限（防磁盘异常膨胀；正常使用永远达不到）
    public static let maxStarredItems = 200

    /// 计算需要淘汰的记录（`records` 约定为**新 → 旧**，返回顺序即淘汰顺序：最旧的先走）
    ///
    /// - 星标：仅当超过 `maxStarredItems` 时淘汰最旧的星标；
    /// - 非星标：超过 `maxItems` 时淘汰最旧的非星标；
    /// - 非星标为空时绝不误删星标（规则天然满足）。
    public static func evictionPlan(
        _ records: [HistoryRecord],
        maxItems: Int,
        maxStarredItems: Int = HistoryRetention.maxStarredItems
    ) -> [HistoryRecord] {
        var plan: [HistoryRecord] = []

        let starred = records.filter(\.isStarred)
        let starredLimit = max(0, maxStarredItems)
        if starred.count > starredLimit {
            plan.append(contentsOf: starred.suffix(starred.count - starredLimit))
        }

        let nonStarred = records.filter { !$0.isStarred }
        let unstarredLimit = max(1, maxItems)
        if nonStarred.count > unstarredLimit {
            plan.append(contentsOf: nonStarred.suffix(nonStarred.count - unstarredLimit))
        }
        return plan
    }

    /// 按天数自动清理的截止时间（`days <= 0` 返回 nil，语义 = 不按时间清理）
    ///
    /// 固定 86 400 秒/天：跨夏令时的 ±1 小时偏差对本场景（7/30/90 天粒度）无意义，
    /// 换来的是纯函数可被单测用绝对时间直接验证。
    public static func autoCleanCutoff(olderThanDays days: Int, now: Date = Date()) -> Date? {
        guard days > 0 else { return nil }
        return now.addingTimeInterval(-Double(days) * 86_400)
    }

    /// 计算应按时间自动清理的条目 ID（仅清理 `createdAt` 早于截止时间且**非星标**的条目）。
    ///
    /// - `days <= 0`（含 `.never` / 旧配置缺省）：返回空集，绝不按时间删任何东西；
    /// - 星标条目永久免于自动清理（护城河，与 LRU 淘汰、sidecar 摘除三条规则一致）；
    /// - 边界：`createdAt` 恰好等于截止时间的条目**不算过期**（严格早于才清）。
    public static func expiredRecordIDs(
        in records: [HistoryRecord],
        olderThanDays days: Int,
        now: Date = Date()
    ) -> Set<String> {
        guard let cutoff = autoCleanCutoff(olderThanDays: days, now: now) else { return [] }
        var expired: Set<String> = []
        for record in records where !record.isStarred && record.createdAt < cutoff {
            expired.insert(record.id)
        }
        return expired
    }

    /// 计算需要摘除可重编 sidecar 的记录 ID：星标条目优先保留，剩余名额才轮到非星标。
    ///
    /// 只在带 sidecar 的条目里选：星标（新 → 旧）排在非星标（新 → 旧）之前，
    /// 超出 `maxEditableItems` 的部分（末尾）被摘除，成品 PNG 与 OCR 依然保留。
    public static func sidecarEvictionIDs(
        _ records: [HistoryRecord],
        maxEditableItems: Int
    ) -> Set<String> {
        let editable = records.filter(\.hasEditableAnnotations)
        let limit = max(0, maxEditableItems)
        let ordered = editable.filter(\.isStarred) + editable.filter { !$0.isStarred }
        guard ordered.count > limit else { return [] }
        return Set(ordered.dropFirst(limit).map(\.id))
    }
}
