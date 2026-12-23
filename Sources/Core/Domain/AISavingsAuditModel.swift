import Foundation

/// AI 投递省流审计渠道
public enum AISavingsChannel: String, Codable, Sendable, CaseIterable {
    case direct
    case paste
    case drag
    case storyboard
    case mcp

    public var displayName: String {
        switch self {
        case .direct: return "直发"
        case .paste: return "粘贴"
        case .drag: return "拖拽"
        case .storyboard: return "分镜"
        case .mcp: return "MCP"
        }
    }
}

/// AI 省流审计统计周期
public enum AISavingsPeriod: Int, CaseIterable, Sendable {
    case today = 0
    case last7Days = 1
    case allTime = 2

    public var title: String {
        switch self {
        case .today: return "今日"
        case .last7Days: return "近 7 天"
        case .allTime: return "累计"
        }
    }
}

/// AI 瘦身审计媒体场景
public enum AISavingsMediaKind: String, Codable, Sendable, CaseIterable {
    case image
    case recording

    public var displayName: String {
        switch self {
        case .image: return "图片"
        case .recording: return "录屏"
        }
    }
}

/// 设置页审计统计筛选维度
public enum AISavingsScope: Int, CaseIterable, Sendable {
    case all = 0
    case image = 1
    case recording = 2

    public var title: String {
        switch self {
        case .all: return "全部"
        case .image: return "图片"
        case .recording: return "录屏"
        }
    }

    public var mediaKindFilter: AISavingsMediaKind? {
        switch self {
        case .all: return nil
        case .image: return .image
        case .recording: return .recording
        }
    }
}

/// 单次 AI 投递省流记录（纯领域数据，向后兼容解码）
public struct AISavingsRecord: Codable, Equatable, Sendable, Identifiable {
    public let id: String
    public let timestamp: Date
    public let channel: AISavingsChannel
    public let targetHostName: String
    public let targetBundleID: String?
    public let tier: AIImageQualityTier
    public let originalWidth: Int
    public let originalHeight: Int
    public let optimizedWidth: Int
    public let optimizedHeight: Int
    public var originalBytes: Int?
    public let optimizedBytes: Int
    public let originalTokens: Int
    public let optimizedTokens: Int
    public let itemCount: Int
    public let mediaKind: AISavingsMediaKind
    public let detailNote: String?

    public init(
        id: String = UUID().uuidString,
        timestamp: Date = Date(),
        channel: AISavingsChannel,
        targetHostName: String,
        targetBundleID: String? = nil,
        tier: AIImageQualityTier,
        originalWidth: Int,
        originalHeight: Int,
        optimizedWidth: Int,
        optimizedHeight: Int,
        originalBytes: Int? = nil,
        optimizedBytes: Int,
        originalTokens: Int,
        optimizedTokens: Int,
        itemCount: Int = 1,
        mediaKind: AISavingsMediaKind? = nil,
        detailNote: String? = nil
    ) {
        self.id = id
        self.timestamp = timestamp
        self.channel = channel
        self.targetHostName = targetHostName
        self.targetBundleID = targetBundleID
        self.tier = tier
        self.originalWidth = max(0, originalWidth)
        self.originalHeight = max(0, originalHeight)
        self.optimizedWidth = max(0, optimizedWidth)
        self.optimizedHeight = max(0, optimizedHeight)
        self.originalBytes = originalBytes.map { max(0, $0) }
        self.optimizedBytes = max(0, optimizedBytes)
        self.originalTokens = max(0, originalTokens)
        self.optimizedTokens = max(0, optimizedTokens)
        self.itemCount = max(1, itemCount)
        self.mediaKind = mediaKind ?? (channel == .storyboard ? .recording : .image)
        self.detailNote = detailNote
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case timestamp
        case channel
        case targetHostName
        case targetBundleID
        case tier
        case originalWidth
        case originalHeight
        case optimizedWidth
        case optimizedHeight
        case originalBytes
        case optimizedBytes
        case originalTokens
        case optimizedTokens
        case itemCount
        case mediaKind
        case detailNote
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let decodedID = (try? container.decodeIfPresent(String.self, forKey: .id))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        id = (decodedID?.isEmpty == false) ? decodedID! : UUID().uuidString
        timestamp = (try? container.decodeIfPresent(Date.self, forKey: .timestamp)) ?? Date(timeIntervalSince1970: 0)
        channel = (try? container.decodeIfPresent(AISavingsChannel.self, forKey: .channel)) ?? .direct
        targetHostName = (try? container.decodeIfPresent(String.self, forKey: .targetHostName)) ?? ""
        targetBundleID = try? container.decodeIfPresent(String.self, forKey: .targetBundleID)
        tier = (try? container.decodeIfPresent(AIImageQualityTier.self, forKey: .tier)) ?? .standard
        originalWidth = max(0, (try? container.decodeIfPresent(Int.self, forKey: .originalWidth)) ?? 0)
        originalHeight = max(0, (try? container.decodeIfPresent(Int.self, forKey: .originalHeight)) ?? 0)
        optimizedWidth = max(0, (try? container.decodeIfPresent(Int.self, forKey: .optimizedWidth)) ?? 0)
        optimizedHeight = max(0, (try? container.decodeIfPresent(Int.self, forKey: .optimizedHeight)) ?? 0)
        originalBytes = (try? container.decodeIfPresent(Int.self, forKey: .originalBytes)).map { max(0, $0) }
        optimizedBytes = max(0, (try? container.decodeIfPresent(Int.self, forKey: .optimizedBytes)) ?? 0)
        originalTokens = max(0, (try? container.decodeIfPresent(Int.self, forKey: .originalTokens)) ?? 0)
        optimizedTokens = max(0, (try? container.decodeIfPresent(Int.self, forKey: .optimizedTokens)) ?? 0)
        itemCount = max(1, (try? container.decodeIfPresent(Int.self, forKey: .itemCount)) ?? 1)
        let decodedMediaKind = try? container.decodeIfPresent(AISavingsMediaKind.self, forKey: .mediaKind)
        mediaKind = decodedMediaKind ?? (channel == .storyboard ? .recording : .image)
        detailNote = try? container.decodeIfPresent(String.self, forKey: .detailNote)
    }

    public var savedTokens: Int {
        max(0, originalTokens - optimizedTokens)
    }

    public var savedBytes: Int {
        guard let orig = originalBytes else { return 0 }
        return max(0, orig - optimizedBytes)
    }

    public var tokenSavedPercent: Int {
        guard originalTokens > 0, savedTokens > 0 else { return 0 }
        if optimizedTokens == 0 { return 100 }
        return min(99, max(0, Int((Double(savedTokens) * 100.0 / Double(originalTokens)).rounded())))
    }

    public var byteSavedPercent: Int? {
        guard let orig = originalBytes else { return nil }
        let denom = max(orig, optimizedBytes)
        let saved = max(0, orig - optimizedBytes)
        guard denom > 0, saved > 0 else { return 0 }
        return min(99, max(0, Int((Double(saved) * 100.0 / Double(denom)).rounded())))
    }
}

/// 分媒体场景（图片 / 录屏）日桶指标明细
public struct AISavingsKindMetrics: Codable, Equatable, Sendable {
    public var deliveryCount: Int
    public var originalTokens: Int
    public var optimizedTokens: Int
    public var measuredOriginalBytes: Int
    public var measuredOptimizedBytes: Int
    public var totalOptimizedBytes: Int
    public var channelCounts: [String: Int]

    public init(
        deliveryCount: Int = 0,
        originalTokens: Int = 0,
        optimizedTokens: Int = 0,
        measuredOriginalBytes: Int = 0,
        measuredOptimizedBytes: Int = 0,
        totalOptimizedBytes: Int = 0,
        channelCounts: [String: Int] = [:]
    ) {
        self.deliveryCount = max(0, deliveryCount)
        self.originalTokens = max(0, originalTokens)
        self.optimizedTokens = max(0, optimizedTokens)
        self.measuredOriginalBytes = max(0, measuredOriginalBytes)
        self.measuredOptimizedBytes = max(0, measuredOptimizedBytes)
        self.totalOptimizedBytes = max(0, totalOptimizedBytes)
        self.channelCounts = channelCounts
    }

    private enum CodingKeys: String, CodingKey {
        case deliveryCount
        case originalTokens
        case optimizedTokens
        case measuredOriginalBytes
        case measuredOptimizedBytes
        case totalOptimizedBytes
        case channelCounts
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        deliveryCount = max(0, (try? container.decodeIfPresent(Int.self, forKey: .deliveryCount)) ?? 0)
        originalTokens = max(0, (try? container.decodeIfPresent(Int.self, forKey: .originalTokens)) ?? 0)
        optimizedTokens = max(0, (try? container.decodeIfPresent(Int.self, forKey: .optimizedTokens)) ?? 0)
        measuredOriginalBytes = max(0, (try? container.decodeIfPresent(Int.self, forKey: .measuredOriginalBytes)) ?? 0)
        measuredOptimizedBytes = max(0, (try? container.decodeIfPresent(Int.self, forKey: .measuredOptimizedBytes)) ?? 0)
        totalOptimizedBytes = max(0, (try? container.decodeIfPresent(Int.self, forKey: .totalOptimizedBytes)) ?? 0)
        channelCounts = (try? container.decodeIfPresent([String: Int].self, forKey: .channelCounts)) ?? [:]
    }
}

/// 按自然日聚合的省流统计桶（`YYYY-MM-DD`）
public struct AISavingsDailyBucket: Codable, Equatable, Sendable {
    public let dayKey: String
    public var deliveryCount: Int
    public var originalTokens: Int
    public var optimizedTokens: Int
    public var measuredOriginalBytes: Int
    public var measuredOptimizedBytes: Int
    public var totalOptimizedBytes: Int
    public var channelCounts: [String: Int]
    public var byMediaKind: [String: AISavingsKindMetrics] = [:]

    public init(
        dayKey: String,
        deliveryCount: Int = 0,
        originalTokens: Int = 0,
        optimizedTokens: Int = 0,
        measuredOriginalBytes: Int = 0,
        measuredOptimizedBytes: Int = 0,
        totalOptimizedBytes: Int = 0,
        channelCounts: [String: Int] = [:],
        byMediaKind: [String: AISavingsKindMetrics] = [:]
    ) {
        self.dayKey = dayKey
        self.deliveryCount = max(0, deliveryCount)
        self.originalTokens = max(0, originalTokens)
        self.optimizedTokens = max(0, optimizedTokens)
        self.measuredOriginalBytes = max(0, measuredOriginalBytes)
        self.measuredOptimizedBytes = max(0, measuredOptimizedBytes)
        self.totalOptimizedBytes = max(0, totalOptimizedBytes)
        self.channelCounts = channelCounts
        self.byMediaKind = byMediaKind
    }

    private enum CodingKeys: String, CodingKey {
        case dayKey
        case deliveryCount
        case originalTokens
        case optimizedTokens
        case measuredOriginalBytes
        case measuredOptimizedBytes
        case totalOptimizedBytes
        case channelCounts
        case byMediaKind
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        dayKey = (try? container.decodeIfPresent(String.self, forKey: .dayKey)) ?? "1970-01-01"
        deliveryCount = max(0, (try? container.decodeIfPresent(Int.self, forKey: .deliveryCount)) ?? 0)
        originalTokens = max(0, (try? container.decodeIfPresent(Int.self, forKey: .originalTokens)) ?? 0)
        optimizedTokens = max(0, (try? container.decodeIfPresent(Int.self, forKey: .optimizedTokens)) ?? 0)
        measuredOriginalBytes = max(0, (try? container.decodeIfPresent(Int.self, forKey: .measuredOriginalBytes)) ?? 0)
        measuredOptimizedBytes = max(0, (try? container.decodeIfPresent(Int.self, forKey: .measuredOptimizedBytes)) ?? 0)
        totalOptimizedBytes = max(0, (try? container.decodeIfPresent(Int.self, forKey: .totalOptimizedBytes)) ?? 0)
        channelCounts = (try? container.decodeIfPresent([String: Int].self, forKey: .channelCounts)) ?? [:]
        byMediaKind = (try? container.decodeIfPresent([String: AISavingsKindMetrics].self, forKey: .byMediaKind)) ?? [:]
    }
}

/// 指定统计周期的省流汇总指标
public struct AISavingsPeriodSummary: Equatable, Sendable {
    public let deliveryCount: Int
    public let originalTokens: Int
    public let optimizedTokens: Int
    public let measuredOriginalBytes: Int
    public let measuredOptimizedBytes: Int
    public let totalOptimizedBytes: Int
    public let channelCounts: [AISavingsChannel: Int]
    public let imageDeliveryCount: Int
    public let recordingDeliveryCount: Int

    public init(
        deliveryCount: Int,
        originalTokens: Int,
        optimizedTokens: Int,
        measuredOriginalBytes: Int,
        measuredOptimizedBytes: Int,
        totalOptimizedBytes: Int,
        channelCounts: [AISavingsChannel: Int],
        imageDeliveryCount: Int = 0,
        recordingDeliveryCount: Int = 0
    ) {
        self.deliveryCount = max(0, deliveryCount)
        self.originalTokens = max(0, originalTokens)
        self.optimizedTokens = max(0, optimizedTokens)
        self.measuredOriginalBytes = max(0, measuredOriginalBytes)
        self.measuredOptimizedBytes = max(0, measuredOptimizedBytes)
        self.totalOptimizedBytes = max(0, totalOptimizedBytes)
        self.channelCounts = channelCounts
        self.imageDeliveryCount = max(0, imageDeliveryCount)
        self.recordingDeliveryCount = max(0, recordingDeliveryCount)
    }

    public var savedTokens: Int {
        max(0, originalTokens - optimizedTokens)
    }

    public var tokenSavedPercent: Int {
        guard originalTokens > 0, savedTokens > 0 else { return 0 }
        if optimizedTokens == 0 { return 100 }
        return min(99, max(0, Int((Double(savedTokens) * 100.0 / Double(originalTokens)).rounded())))
    }

    public var deliveredRatio: Double {
        guard deliveryCount > 0, originalTokens > 0 else { return 0 }
        return min(1.0, max(0.0, Double(optimizedTokens) / Double(originalTokens)))
    }

    public var savedBytes: Int {
        max(0, measuredOriginalBytes - measuredOptimizedBytes)
    }

    public var byteSavedPercent: Int {
        guard measuredOriginalBytes > 0, savedBytes > 0 else { return 0 }
        return min(99, max(0, Int((Double(savedBytes) * 100.0 / Double(measuredOriginalBytes)).rounded())))
    }

    public static let empty = AISavingsPeriodSummary(
        deliveryCount: 0,
        originalTokens: 0,
        optimizedTokens: 0,
        measuredOriginalBytes: 0,
        measuredOptimizedBytes: 0,
        totalOptimizedBytes: 0,
        channelCounts: [:]
    )
}

/// AI 省流审计账本（有界存储：最多 100 条近期明细 + 最多 365 天日聚合桶）
public struct AISavingsAuditLedger: Codable, Equatable, Sendable {
    public static let maxRecentRecords = 100
    public static let maxDailyBuckets = 365

    public var version: Int = 1
    public var dailyBuckets: [AISavingsDailyBucket] = []
    public var recentRecords: [AISavingsRecord] = []

    public init(
        version: Int = 1,
        dailyBuckets: [AISavingsDailyBucket] = [],
        recentRecords: [AISavingsRecord] = []
    ) {
        self.version = version
        self.dailyBuckets = dailyBuckets
        self.recentRecords = recentRecords
    }

    private enum CodingKeys: String, CodingKey {
        case version
        case dailyBuckets
        case recentRecords
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        version = (try? container.decodeIfPresent(Int.self, forKey: .version)) ?? 1
        dailyBuckets = (try? container.decodeIfPresent([AISavingsDailyBucket].self, forKey: .dailyBuckets)) ?? []
        recentRecords = (try? container.decodeIfPresent([AISavingsRecord].self, forKey: .recentRecords)) ?? []
    }

    public static func dayKey(for date: Date, calendar: Calendar = .current) -> String {
        let comps = calendar.dateComponents([.year, .month, .day], from: date)
        let year = comps.year ?? 1970
        let month = comps.month ?? 1
        let day = comps.day ?? 1
        return String(format: "%04d-%02d-%02d", year, month, day)
    }

    public mutating func append(_ record: AISavingsRecord, calendar: Calendar = .current) {
        if recentRecords.contains(where: { $0.id == record.id }) {
            return
        }

        let key = Self.dayKey(for: record.timestamp, calendar: calendar)
        let kindKey = record.mediaKind.rawValue
        let measuredOrig = record.originalBytes.map { max($0, record.optimizedBytes) } ?? 0
        let measuredOpt = record.originalBytes != nil ? max(0, record.optimizedBytes) : 0

        if let idx = dailyBuckets.firstIndex(where: { $0.dayKey == key }) {
            dailyBuckets[idx].deliveryCount += 1
            dailyBuckets[idx].originalTokens += max(0, record.originalTokens)
            dailyBuckets[idx].optimizedTokens += max(0, record.optimizedTokens)
            dailyBuckets[idx].totalOptimizedBytes += max(0, record.optimizedBytes)
            dailyBuckets[idx].measuredOriginalBytes += measuredOrig
            dailyBuckets[idx].measuredOptimizedBytes += measuredOpt
            dailyBuckets[idx].channelCounts[record.channel.rawValue, default: 0] += 1

            var kindMetrics = dailyBuckets[idx].byMediaKind[kindKey] ?? AISavingsKindMetrics()
            kindMetrics.deliveryCount += 1
            kindMetrics.originalTokens += max(0, record.originalTokens)
            kindMetrics.optimizedTokens += max(0, record.optimizedTokens)
            kindMetrics.measuredOriginalBytes += measuredOrig
            kindMetrics.measuredOptimizedBytes += measuredOpt
            kindMetrics.totalOptimizedBytes += max(0, record.optimizedBytes)
            kindMetrics.channelCounts[record.channel.rawValue, default: 0] += 1
            dailyBuckets[idx].byMediaKind[kindKey] = kindMetrics
        } else {
            let kindMetrics = AISavingsKindMetrics(
                deliveryCount: 1,
                originalTokens: max(0, record.originalTokens),
                optimizedTokens: max(0, record.optimizedTokens),
                measuredOriginalBytes: measuredOrig,
                measuredOptimizedBytes: measuredOpt,
                totalOptimizedBytes: max(0, record.optimizedBytes),
                channelCounts: [record.channel.rawValue: 1]
            )
            let bucket = AISavingsDailyBucket(
                dayKey: key,
                deliveryCount: 1,
                originalTokens: max(0, record.originalTokens),
                optimizedTokens: max(0, record.optimizedTokens),
                measuredOriginalBytes: measuredOrig,
                measuredOptimizedBytes: measuredOpt,
                totalOptimizedBytes: max(0, record.optimizedBytes),
                channelCounts: [record.channel.rawValue: 1],
                byMediaKind: [kindKey: kindMetrics]
            )
            dailyBuckets.append(bucket)
        }

        dailyBuckets.sort { $0.dayKey < $1.dayKey }
        if dailyBuckets.count > Self.maxDailyBuckets {
            dailyBuckets.removeFirst(dailyBuckets.count - Self.maxDailyBuckets)
        }

        recentRecords.append(record)
        recentRecords.sort { lhs, rhs in
            if lhs.timestamp != rhs.timestamp {
                return lhs.timestamp > rhs.timestamp
            }
            return lhs.id > rhs.id
        }
        if recentRecords.count > Self.maxRecentRecords {
            recentRecords = Array(recentRecords.prefix(Self.maxRecentRecords))
        }
    }

    @discardableResult
    public mutating func patchOriginalBytes(
        recordID: String,
        originalBytes: Int,
        calendar: Calendar = .current
    ) -> Bool {
        guard let recordIndex = recentRecords.firstIndex(where: { $0.id == recordID }),
              recentRecords[recordIndex].originalBytes == nil else {
            return false
        }

        let safeOriginal = max(0, originalBytes)
        recentRecords[recordIndex].originalBytes = safeOriginal
        let optimizedBytes = max(0, recentRecords[recordIndex].optimizedBytes)
        let kindKey = recentRecords[recordIndex].mediaKind.rawValue
        let key = Self.dayKey(for: recentRecords[recordIndex].timestamp, calendar: calendar)

        if let bucketIndex = dailyBuckets.firstIndex(where: { $0.dayKey == key }) {
            let measuredOrig = max(safeOriginal, optimizedBytes)
            dailyBuckets[bucketIndex].measuredOriginalBytes += measuredOrig
            dailyBuckets[bucketIndex].measuredOptimizedBytes += optimizedBytes
            if var kindMetrics = dailyBuckets[bucketIndex].byMediaKind[kindKey] {
                kindMetrics.measuredOriginalBytes += measuredOrig
                kindMetrics.measuredOptimizedBytes += optimizedBytes
                dailyBuckets[bucketIndex].byMediaKind[kindKey] = kindMetrics
            }
        }
        return true
    }

    public func summary(
        for period: AISavingsPeriod,
        scope: AISavingsScope = .all,
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> AISavingsPeriodSummary {
        let range = dayKeyBounds(for: period, now: now, calendar: calendar)
        var deliveryCount = 0
        var originalTokens = 0
        var optimizedTokens = 0
        var measuredOriginalBytes = 0
        var measuredOptimizedBytes = 0
        var totalOptimizedBytes = 0
        var channelCounts: [AISavingsChannel: Int] = [:]
        var imageDeliveryCount = 0
        var recordingDeliveryCount = 0

        for bucket in dailyBuckets where Self.matches(dayKey: bucket.dayKey, bounds: range) {
            let resolvedKinds = resolvedKindMetrics(for: bucket, calendar: calendar)
            imageDeliveryCount += resolvedKinds[AISavingsMediaKind.image.rawValue]?.deliveryCount ?? 0
            recordingDeliveryCount += resolvedKinds[AISavingsMediaKind.recording.rawValue]?.deliveryCount ?? 0

            if let kindFilter = scope.mediaKindFilter {
                guard let metrics = resolvedKinds[kindFilter.rawValue], metrics.deliveryCount > 0 else {
                    continue
                }
                deliveryCount += metrics.deliveryCount
                originalTokens += metrics.originalTokens
                optimizedTokens += metrics.optimizedTokens
                measuredOriginalBytes += metrics.measuredOriginalBytes
                measuredOptimizedBytes += metrics.measuredOptimizedBytes
                totalOptimizedBytes += metrics.totalOptimizedBytes
                for (rawChannel, count) in metrics.channelCounts {
                    if let channel = AISavingsChannel(rawValue: rawChannel) {
                        channelCounts[channel, default: 0] += count
                    }
                }
            } else {
                deliveryCount += bucket.deliveryCount
                originalTokens += bucket.originalTokens
                optimizedTokens += bucket.optimizedTokens
                measuredOriginalBytes += bucket.measuredOriginalBytes
                measuredOptimizedBytes += bucket.measuredOptimizedBytes
                totalOptimizedBytes += bucket.totalOptimizedBytes
                for (rawChannel, count) in bucket.channelCounts {
                    if let channel = AISavingsChannel(rawValue: rawChannel) {
                        channelCounts[channel, default: 0] += count
                    }
                }
            }
        }

        if deliveryCount == 0 {
            return AISavingsPeriodSummary(
                deliveryCount: 0,
                originalTokens: 0,
                optimizedTokens: 0,
                measuredOriginalBytes: 0,
                measuredOptimizedBytes: 0,
                totalOptimizedBytes: 0,
                channelCounts: [:],
                imageDeliveryCount: imageDeliveryCount,
                recordingDeliveryCount: recordingDeliveryCount
            )
        }
        return AISavingsPeriodSummary(
            deliveryCount: deliveryCount,
            originalTokens: originalTokens,
            optimizedTokens: optimizedTokens,
            measuredOriginalBytes: measuredOriginalBytes,
            measuredOptimizedBytes: measuredOptimizedBytes,
            totalOptimizedBytes: totalOptimizedBytes,
            channelCounts: channelCounts,
            imageDeliveryCount: imageDeliveryCount,
            recordingDeliveryCount: recordingDeliveryCount
        )
    }

    public func filteredRecords(
        for period: AISavingsPeriod,
        scope: AISavingsScope = .all,
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> [AISavingsRecord] {
        let range = dayKeyBounds(for: period, now: now, calendar: calendar)
        let kindFilter = scope.mediaKindFilter
        return recentRecords.filter { record in
            if let kindFilter, record.mediaKind != kindFilter {
                return false
            }
            let key = Self.dayKey(for: record.timestamp, calendar: calendar)
            return Self.matches(dayKey: key, bounds: range)
        }
    }

    private func resolvedKindMetrics(
        for bucket: AISavingsDailyBucket,
        calendar: Calendar
    ) -> [String: AISavingsKindMetrics] {
        if !bucket.byMediaKind.isEmpty {
            return bucket.byMediaKind
        }
        guard bucket.deliveryCount > 0 else { return [:] }

        let storyboardCount = max(0, bucket.channelCounts[AISavingsChannel.storyboard.rawValue] ?? 0)
        if storyboardCount == 0 {
            return [
                AISavingsMediaKind.image.rawValue: AISavingsKindMetrics(
                    deliveryCount: bucket.deliveryCount,
                    originalTokens: bucket.originalTokens,
                    optimizedTokens: bucket.optimizedTokens,
                    measuredOriginalBytes: bucket.measuredOriginalBytes,
                    measuredOptimizedBytes: bucket.measuredOptimizedBytes,
                    totalOptimizedBytes: bucket.totalOptimizedBytes,
                    channelCounts: bucket.channelCounts
                )
            ]
        }
        if storyboardCount >= bucket.deliveryCount {
            return [
                AISavingsMediaKind.recording.rawValue: AISavingsKindMetrics(
                    deliveryCount: bucket.deliveryCount,
                    originalTokens: bucket.originalTokens,
                    optimizedTokens: bucket.optimizedTokens,
                    measuredOriginalBytes: bucket.measuredOriginalBytes,
                    measuredOptimizedBytes: bucket.measuredOptimizedBytes,
                    totalOptimizedBytes: bucket.totalOptimizedBytes,
                    channelCounts: bucket.channelCounts
                )
            ]
        }

        // 旧日桶同时含图片与分镜：先尝试从 recentRecords 精确还原；否则按条数比例拆出
        let dayRecords = recentRecords.filter {
            Self.dayKey(for: $0.timestamp, calendar: calendar) == bucket.dayKey
        }
        if dayRecords.count == bucket.deliveryCount {
            var map: [String: AISavingsKindMetrics] = [:]
            for record in dayRecords {
                let kindKey = record.mediaKind.rawValue
                var m = map[kindKey] ?? AISavingsKindMetrics()
                m.deliveryCount += 1
                m.originalTokens += record.originalTokens
                m.optimizedTokens += record.optimizedTokens
                if let origBytes = record.originalBytes {
                    m.measuredOriginalBytes += max(origBytes, record.optimizedBytes)
                    m.measuredOptimizedBytes += record.optimizedBytes
                }
                m.totalOptimizedBytes += record.optimizedBytes
                m.channelCounts[record.channel.rawValue, default: 0] += 1
                map[kindKey] = m
            }
            return map
        }

        let recCount = storyboardCount
        let imgCount = bucket.deliveryCount - recCount
        let recRatio = Double(recCount) / Double(bucket.deliveryCount)
        func splitValue(_ total: Int) -> (img: Int, rec: Int) {
            let recPart = Int((Double(total) * recRatio).rounded())
            return (max(0, total - recPart), max(0, recPart))
        }
        let origTok = splitValue(bucket.originalTokens)
        let optTok = splitValue(bucket.optimizedTokens)
        let measOrig = splitValue(bucket.measuredOriginalBytes)
        let measOpt = splitValue(bucket.measuredOptimizedBytes)
        let totOpt = splitValue(bucket.totalOptimizedBytes)

        var imageChannels = bucket.channelCounts
        imageChannels.removeValue(forKey: AISavingsChannel.storyboard.rawValue)

        return [
            AISavingsMediaKind.image.rawValue: AISavingsKindMetrics(
                deliveryCount: imgCount,
                originalTokens: origTok.img,
                optimizedTokens: optTok.img,
                measuredOriginalBytes: measOrig.img,
                measuredOptimizedBytes: measOpt.img,
                totalOptimizedBytes: totOpt.img,
                channelCounts: imageChannels
            ),
            AISavingsMediaKind.recording.rawValue: AISavingsKindMetrics(
                deliveryCount: recCount,
                originalTokens: origTok.rec,
                optimizedTokens: optTok.rec,
                measuredOriginalBytes: measOrig.rec,
                measuredOptimizedBytes: measOpt.rec,
                totalOptimizedBytes: totOpt.rec,
                channelCounts: [AISavingsChannel.storyboard.rawValue: recCount]
            ),
        ]
    }

    public mutating func clearAll() {
        dailyBuckets.removeAll()
        recentRecords.removeAll()
    }

    private func dayKeyBounds(
        for period: AISavingsPeriod,
        now: Date,
        calendar: Calendar
    ) -> (minKey: String, maxKey: String)? {
        switch period {
        case .today:
            let todayKey = Self.dayKey(for: now, calendar: calendar)
            return (todayKey, todayKey)
        case .last7Days:
            let todayStart = calendar.startOfDay(for: now)
            let startDay = calendar.date(byAdding: .day, value: -6, to: todayStart) ?? todayStart
            return (
                Self.dayKey(for: startDay, calendar: calendar),
                Self.dayKey(for: todayStart, calendar: calendar)
            )
        case .allTime:
            return nil
        }
    }

    private static func matches(dayKey: String, bounds: (minKey: String, maxKey: String)?) -> Bool {
        guard let bounds else { return true }
        return dayKey >= bounds.minKey && dayKey <= bounds.maxKey
    }
}

/// AI 省流展示文案与数字格式化
public enum AISavingsFormatter {
    public static func formatTokens(_ count: Int) -> String {
        let safe = max(0, count)
        if safe < 1_000 {
            return "\(safe)"
        }
        if safe < 1_000_000 {
            return String(format: "%.1fK", Double(safe) / 1_000.0)
        }
        return String(format: "%.2fM", Double(safe) / 1_000_000.0)
    }

    public static func formatBytes(_ bytes: Int) -> String {
        let safe = max(0, bytes)
        if safe < 1024 {
            return "\(safe) B"
        }
        if safe < 1024 * 1024 {
            return "\(max(1, Int((Double(safe) / 1024.0).rounded()))) KB"
        }
        if safe < 1024 * 1024 * 1024 {
            return String(format: "%.1f MB", Double(safe) / (1024.0 * 1024.0))
        }
        return String(format: "%.2f GB", Double(safe) / (1024.0 * 1024.0 * 1024.0))
    }

    public static func formatDeliveryToast(
        hostName: String,
        countPrefix: String,
        optimizedBytes: Int,
        originalTokens: Int,
        optimizedTokens: Int
    ) -> String {
        let saved = max(0, originalTokens - optimizedTokens)
        let pct = originalTokens > 0
            ? min(99, max(0, Int((Double(saved) * 100.0 / Double(originalTokens)).rounded())))
            : 0
        if saved > 0 && pct >= 5 {
            return "已发给 \(hostName) · \(countPrefix)\(formatBytes(optimizedBytes))（省 \(pct)% · -\(formatTokens(saved)) tok）"
        }
        return "已发给 \(hostName)（\(countPrefix)\(formatBytes(optimizedBytes)) · ~\(formatTokens(optimizedTokens)) tok）"
    }
}
