import Foundation

// MARK: - 存储路径（非隔离常量，后台串行写盘任务可直接使用）

private enum TextClipboardPaths {
    /// ~/Library/Application Support/Snapcut/text-clipboard/
    static let directory = FileManager.default
        .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Snapcut/text-clipboard", isDirectory: true)

    static let indexURL = directory.appendingPathComponent("index.json")
}

/// 文本剪贴板持久化仓库（对齐 HistoryStore 的 @MainActor + 后台串行写盘模型）
///
/// 线程模型（Swift 6 strict concurrency）：
/// - `@MainActor` 独占内存索引 `itemsCache`（按 `lastUsedAt` 新 → 旧排序）；
/// - 磁盘读写走后台串行 `writeTask`（ISO8601 + `.atomic` 原子写入），避免并发写互相覆盖；
/// - 日志严格遵守隐私红线：绝不打印剪贴板原文，仅记录长度、分类、来源 App 等元数据。
@MainActor
final class TextClipboardStore {
    static let shared = TextClipboardStore()
    static let didChangeNotification = Notification.Name("app.snapcut.textClipboardDidChange")

    var isEnabled: Bool = true
    var maxItems: Int = 100 {
        didSet { trimToLimitIfNeeded() }
    }
    var ignoredApps: [String] = []

    /// 内存索引（新 → 旧），MainActor 独占
    private var itemsCache: [TextClipboardRecord] = []

    /// index.json 后台串行写回链
    private var writeTask: Task<Void, Never>?

    private init() {
        if let loaded = Self.readIndexRecords() {
            itemsCache = loaded.enumerated()
                .sorted { lhs, rhs in
                    if lhs.element.lastUsedAt != rhs.element.lastUsedAt {
                        return lhs.element.lastUsedAt > rhs.element.lastUsedAt
                    }
                    return lhs.offset < rhs.offset
                }
                .map(\.element)
            Log.event(.history, "text_clipboard.load", [
                "count": "\(itemsCache.count)",
                "source": "index",
            ])
        } else {
            itemsCache = []
            Log.event(.history, "text_clipboard.load", [
                "count": "0",
                "source": "empty",
            ])
        }
    }

    // MARK: - 查询

    func records() -> [TextClipboardRecord] {
        itemsCache
    }

    func countSummary() -> (total: Int, starred: Int, unstarred: Int) {
        let total = itemsCache.count
        let starred = itemsCache.reduce(0) { $0 + ($1.isStarred ? 1 : 0) }
        return (total: total, starred: starred, unstarred: total - starred)
    }

    func search(criteria: TextClipboardFilterCriteria) -> [TextClipboardSearchMatch] {
        TextClipboardSearch.filter(itemsCache, criteria: criteria)
    }

    func appFacets(limit: Int = 5) -> [TextClipboardAppFacet] {
        TextClipboardSearch.appFacets(from: itemsCache, limit: limit)
    }

    // MARK: - 写入与变更

    @discardableResult
    func record(
        text rawText: String,
        sourceApp: String? = nil,
        sourceBundleID: String? = nil,
        origin: TextClipboardOrigin = .systemCopy,
        pasteboardTypes: [String] = []
    ) -> TextClipboardRecord? {
        guard isEnabled else { return nil }

        if origin == .systemCopy,
           TextClipboardPrivacyFilter.shouldIgnore(
               pasteboardTypes: pasteboardTypes,
               sourceBundleID: sourceBundleID,
               sourceAppName: sourceApp,
               userIgnoredApps: ignoredApps
           ) {
            Log.event(.history, "text_clipboard.record.skip", [
                "reason": "privacy",
                "app": sourceApp ?? "",
                "bundle": sourceBundleID ?? "",
            ])
            return nil
        }

        guard let sanitized = TextClipboardPrivacyFilter.sanitizedTextForStorage(rawText) else {
            return nil
        }

        let incoming = TextClipboardRecord(
            text: sanitized,
            sourceApp: sourceApp,
            sourceBundleID: sourceBundleID,
            origin: origin
        )
        itemsCache = TextClipboardRetention.upsert(
            incoming,
            into: itemsCache,
            maxUnstarred: max(1, maxItems)
        )
        persistSnapshot()
        postDidChangeNotification()

        let stored = itemsCache.first { $0.text == sanitized }
        if let stored {
            Log.event(.history, "text_clipboard.record", [
                "id": stored.id,
                "origin": stored.origin.rawValue,
                "kind": stored.kind.rawValue,
                "chars": "\(stored.charCount)",
                "lines": "\(stored.lineCount)",
                "app": stored.sourceApp ?? "",
            ])
        }
        return stored
    }

    @discardableResult
    func toggleStar(id: String) -> Bool {
        guard let index = itemsCache.firstIndex(where: { $0.id == id }) else {
            Log.event(.history, "text_clipboard.star.missing", ["id": id])
            return false
        }
        itemsCache[index].isStarred.toggle()
        let newState = itemsCache[index].isStarred
        Log.event(.history, "text_clipboard.star.toggle", [
            "id": id,
            "starred": "\(newState)",
        ])
        persistSnapshot()
        postDidChangeNotification()
        return newState
    }

    @discardableResult
    func delete(id: String) -> Bool {
        guard let index = itemsCache.firstIndex(where: { $0.id == id }) else {
            Log.event(.history, "text_clipboard.delete", ["id": id, "ok": "missing"])
            return false
        }
        itemsCache.remove(at: index)
        Log.event(.history, "text_clipboard.delete", ["id": id, "ok": "true"])
        persistSnapshot()
        postDidChangeNotification()
        return true
    }

    @discardableResult
    func clearAll(includeStarred: Bool) -> Int {
        let before = itemsCache.count
        if includeStarred {
            itemsCache.removeAll()
        } else {
            itemsCache.removeAll { !$0.isStarred }
        }
        let removed = before - itemsCache.count
        guard removed > 0 else { return 0 }
        Log.event(.history, "text_clipboard.clear", [
            "removed": "\(removed)",
            "includeStarred": "\(includeStarred)",
            "remaining": "\(itemsCache.count)",
        ])
        persistSnapshot()
        postDidChangeNotification()
        return removed
    }

    @discardableResult
    func pruneExpired(maxAgeDays: Int) -> Int {
        let retained = TextClipboardRetention.pruneExpired(itemsCache, maxAgeDays: maxAgeDays)
        let removed = itemsCache.count - retained.count
        guard removed > 0 else { return 0 }
        itemsCache = retained
        Log.event(.history, "text_clipboard.prune", [
            "removed": "\(removed)",
            "maxAgeDays": "\(maxAgeDays)",
        ])
        persistSnapshot()
        postDidChangeNotification()
        return removed
    }

    @discardableResult
    func copyToPasteboard(id: String) -> TextClipboardRecord? {
        guard let existing = itemsCache.first(where: { $0.id == id }) else {
            Log.event(.history, "text_clipboard.copy.missing", ["id": id])
            return nil
        }
        guard ClipboardWriter.writeText(existing.text) else {
            Log.error(.history, "text_clipboard.copy.write_fail", ["id": id])
            return nil
        }
        let updatedIncoming = TextClipboardRecord(
            id: existing.id,
            text: existing.text,
            createdAt: existing.createdAt,
            lastUsedAt: Date(),
            sourceApp: existing.sourceApp,
            sourceBundleID: existing.sourceBundleID,
            kind: existing.kind,
            origin: existing.origin,
            isStarred: existing.isStarred
        )
        itemsCache = TextClipboardRetention.upsert(
            updatedIncoming,
            into: itemsCache,
            maxUnstarred: max(1, maxItems)
        )
        persistSnapshot()
        postDidChangeNotification()

        let updated = itemsCache.first { $0.id == existing.id } ?? updatedIncoming
        Log.event(.history, "text_clipboard.copy", [
            "id": updated.id,
            "chars": "\(updated.charCount)",
        ])
        return updated
    }

    // MARK: - 内部维护与持久化

    private func trimToLimitIfNeeded() {
        let cap = max(1, maxItems)
        var keptUnstarred = 0
        var trimmed: [TextClipboardRecord] = []
        trimmed.reserveCapacity(itemsCache.count)
        for record in itemsCache {
            if record.isStarred {
                trimmed.append(record)
            } else if keptUnstarred < cap {
                trimmed.append(record)
                keptUnstarred += 1
            }
        }
        guard trimmed.count != itemsCache.count else { return }
        let removed = itemsCache.count - trimmed.count
        itemsCache = trimmed
        Log.event(.history, "text_clipboard.trim", [
            "removed": "\(removed)",
            "limit": "\(cap)",
        ])
        persistSnapshot()
        postDidChangeNotification()
    }

    private func postDidChangeNotification() {
        NotificationCenter.default.post(name: Self.didChangeNotification, object: nil)
    }

    private func persistSnapshot() {
        let snapshot = itemsCache
        let previous = writeTask
        writeTask = Task.detached(priority: .utility) {
            await previous?.value
            Self.writeIndexSync(snapshot)
        }
    }

    private nonisolated static func readIndexRecords() -> [TextClipboardRecord]? {
        let url = TextClipboardPaths.indexURL
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        do {
            let data = try Data(contentsOf: url)
            guard !data.isEmpty else { return [] }
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            return try decoder.decode([TextClipboardRecord].self, from: data)
        } catch {
            Log.error(.history, "text_clipboard.index.read_fail", ["err": error.localizedDescription])
            return nil
        }
    }

    private nonisolated static func writeIndexSync(_ records: [TextClipboardRecord]) {
        do {
            try FileManager.default.createDirectory(
                at: TextClipboardPaths.directory,
                withIntermediateDirectories: true
            )
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            encoder.dateEncodingStrategy = .iso8601
            let data = try encoder.encode(records)
            try data.write(to: TextClipboardPaths.indexURL, options: .atomic)
        } catch {
            Log.error(.history, "text_clipboard.index.write_fail", ["err": error.localizedDescription])
        }
    }
}
