import AppKit
import Carbon.HIToolbox

@MainActor
extension HistorySpotlightPanel {
    // MARK: - 星标置顶

    /// 切换某条记录的星标：先落库回调，再本地同步并重排（星标严格置顶即时生效）
    func toggleStar(recordID: String) {
        guard let callbacks, let record = allRecords.first(where: { $0.id == recordID }) else { return }
        // 回调返回**新状态**；默认空实现在未接线时返回 false（= 不变），不会误导排序
        let newState = callbacks.onToggleStar(record)
        if let idx = allRecords.firstIndex(where: { $0.id == recordID }) {
            allRecords[idx].isStarred = newState
        }
        Log.event(.history, "spotlight.action.toggleStar", [
            "id": recordID, "starred": "\(newState)",
        ])
        applySearch(
            query: searchField.stringValue,
            preferredRecordID: recordID,
            preserveScroll: true
        )
        focusSearchFieldKeepingCursor()
    }

    func toggleStarFromCard(at index: Int) {
        guard matches.indices.contains(index) else { return }
        let recordID = matches[index].record.id
        selectCard(at: index, ensureVisible: false)
        toggleStar(recordID: recordID)
    }

    func executeToggleStarOnSelection() {
        guard let record = selectedMatch?.record else {
            Log.event(.history, "spotlight.action.toggleStar.skip", ["reason": "no-selection"])
            return
        }
        toggleStar(recordID: record.id)
    }

    func mediaFileExists(for record: HistoryRecord) -> Bool {
        guard let path = record.mediaFilePath else { return false }
        return FileManager.default.fileExists(atPath: path)
    }

    func handleMissingMediaFile(for record: HistoryRecord) {
        guard let callbacks else {
            CaptureToast.show(message: "原视频文件已移动或删除", status: .warn)
            return
        }
        isContextMenuOpen = true
        let alert = NSAlert()
        alert.messageText = "原视频文件已移动或删除"
        alert.informativeText = record.mediaFilePath ?? record.windowTitle ?? "该条录屏的原文件在磁盘上已不存在，是否从视觉记忆库中移除这条失效记录？"
        alert.alertStyle = .informational
        alert.addButton(withTitle: "移除这条失效记录")
        alert.addButton(withTitle: "保留")
        let response = alert.runModal()
        isContextMenuOpen = false

        if response == .alertFirstButtonReturn {
            if callbacks.onDeleteRecord(record) {
                allRecords.removeAll { $0.id == record.id }
                thumbnailCache.removeValue(forKey: record.id)
                pruneCheckedRecords()
                applySearch(
                    query: searchField.stringValue,
                    preferredRecordID: nil,
                    preserveScroll: true
                )
                focusSearchFieldKeepingCursor()
                CaptureToast.show(message: "已移除失效记录", status: .ok)
                Log.event(.history, "spotlight.media.missing_removed", ["id": record.id])
            }
        } else {
            CaptureToast.show(message: "原视频文件已移动或删除", status: .warn)
            focusSearchFieldKeepingCursor()
        }
    }

    func executeOpenMedia() {
        guard let record = selectedMatch?.record, let callbacks else { return }
        guard mediaFileExists(for: record) else {
            handleMissingMediaFile(for: record)
            return
        }
        dismissInternal(restoreFocus: false, notifyDismiss: true)
        callbacks.onOpenMedia?(record)
        Log.event(.history, "spotlight.action.openMedia", [
            "id": record.id, "kind": record.mediaKind.rawValue,
        ])
    }

    func executeCopyMediaFile() {
        guard let record = selectedMatch?.record, let callbacks else { return }
        guard mediaFileExists(for: record) else {
            handleMissingMediaFile(for: record)
            return
        }
        dismissInternal(restoreFocus: true, notifyDismiss: true)
        callbacks.onCopyMediaFile?(record)
        Log.event(.history, "spotlight.action.copyMediaFile", [
            "id": record.id, "kind": record.mediaKind.rawValue,
        ])
    }

    func executeRevealMediaInFinder() {
        guard let record = selectedMatch?.record, let callbacks else { return }
        guard mediaFileExists(for: record) else {
            handleMissingMediaFile(for: record)
            return
        }
        dismissInternal(restoreFocus: false, notifyDismiss: true)
        callbacks.onRevealMediaInFinder?(record)
        Log.event(.history, "spotlight.action.revealMedia", [
            "id": record.id, "kind": record.mediaKind.rawValue,
        ])
    }

    func executeCopyImage() {
        guard let record = selectedMatch?.record, let callbacks else { return }
        if record.isMediaRecording {
            executeOpenMedia()
            return
        }
        dismissInternal(restoreFocus: true, notifyDismiss: true)
        callbacks.onCopyImage(record)
        Log.event(.history, "spotlight.action.copyImage", ["id": record.id])
    }

    func executeSendToAI() {
        guard activeTab == .visual, let callbacks, let onSendToAI = callbacks.onSendToAI else { return }
        let targets: [HistoryRecord]
        if !checkedRecordOrder.isEmpty {
            let byID = Dictionary(uniqueKeysWithValues: allRecords.map { ($0.id, $0) })
            targets = checkedRecordOrder.compactMap { byID[$0] }
        } else if let selected = selectedMatch?.record {
            targets = [selected]
        } else {
            targets = []
        }
        guard !targets.isEmpty else {
            CaptureToast.show(message: "请先选中至少一条截图或录制记录", status: .warn)
            return
        }
        dismissInternal(restoreFocus: false, notifyDismiss: true, animated: false)
        onSendToAI(targets)
        Log.event(.history, "spotlight.action.sendToAI", ["count": "\(targets.count)"])
    }

    func executeReopenEdit() {
        guard let record = selectedMatch?.record, let callbacks else { return }
        if record.isMediaRecording {
            executeOpenMedia()
            return
        }
        // 重开编辑会立即激活编辑器窗口，不把焦点归还给旧 App
        dismissInternal(restoreFocus: false, notifyDismiss: true)
        callbacks.onReopenEdit(record)
        Log.event(.history, "spotlight.action.reopenEdit", ["id": record.id])
    }

    func executePin() {
        guard let record = selectedMatch?.record, let callbacks else { return }
        if record.isMediaRecording {
            CaptureToast.show(message: "录屏暂不支持贴到桌面", status: .warn)
            return
        }
        dismissInternal(restoreFocus: true, notifyDismiss: true)
        callbacks.onPin(record)
        Log.event(.history, "spotlight.action.pin", ["id": record.id])
    }

    func executeSecondaryFooterAction() {
        if activeTab == .text {
            executeToggleStarOnTextSelection()
            return
        }
        if selectedMatch?.record.isMediaRecording == true {
            executeCopyMediaFile()
        } else {
            executePin()
        }
    }

    func executeTertiaryFooterAction() {
        if activeTab == .text {
            executeCopyTextSelection()
            return
        }
        if selectedMatch?.record.isMediaRecording == true {
            executeRevealMediaInFinder()
        } else {
            executeCopyOCRText()
        }
    }

    func executeCopyOCRText() {
        guard let record = selectedMatch?.record, let callbacks else { return }
        if record.isMediaRecording {
            executeCopyMediaFile()
            return
        }
        dismissInternal(restoreFocus: true, notifyDismiss: true)
        callbacks.onCopyOCRText(record)
        Log.event(.history, "spotlight.action.copyOCR", ["id": record.id])
    }

    // MARK: - 单条删除 / 批量清理（手动，不等自动淘汰）

    /// 搜索框里真有选中文本时才把 ⌘⌫ 让给文本编辑，否则一律删当前选中卡片
    ///
    /// 判据两条同时成立才让位：① 焦点在 field editor 上；② 确实有选区（length > 0）。
    /// 只有光标没有选区时，⌘⌫ 仍然删卡片 —— 不会误伤用户已经打好的搜索词。
    var searchFieldHasSelectedText: Bool {
        guard let editor = searchField.currentEditor() as? NSTextView,
              panel?.firstResponder === editor else { return false }
        let range = editor.selectedRange()
        guard range.length > 0, !editor.string.isEmpty else { return false }
        return NSMaxRange(range) <= (editor.string as NSString).length
    }

    func executeDeleteSelection() {
        guard let callbacks else { return }
        guard let index = selectedIndex, matches.indices.contains(index) else {
            Log.event(.history, "spotlight.action.delete.skip", ["reason": "no-selection"])
            return
        }
        let record = matches[index].record

        guard callbacks.onDeleteRecord(record) else {
            Log.event(.history, "spotlight.action.delete.skip", ["reason": "callback", "id": record.id])
            CaptureToast.show(message: "删除失败，这条记录可能已被清理", status: .warn)
            return
        }

        // 删完保留合理选中位置：优先接管原位置的后一项，删到末尾则前移一项
        let nextPreferredID: String? = {
            if matches.indices.contains(index + 1) { return matches[index + 1].record.id }
            if index > 0, matches.indices.contains(index - 1) { return matches[index - 1].record.id }
            return nil
        }()

        allRecords.removeAll { $0.id == record.id }
        thumbnailCache.removeValue(forKey: record.id)
        pruneCheckedRecords()
        // 面板不关：立即刷新网格与胶囊计数，焦点留在搜索框继续操作
        applySearch(
            query: searchField.stringValue,
            preferredRecordID: nextPreferredID,
            preserveScroll: true
        )
        focusSearchFieldKeepingCursor()
        Log.event(.history, "spotlight.action.delete", [
            "id": record.id,
            "starred": "\(record.isStarred)",
            "remaining": "\(allRecords.count)",
        ])
    }

    /// 批量清理：清完立即刷新全量列表 + 胶囊计数 + 轻提示（面板不关）
    func executeClearHistory(includeStarred: Bool) {
        guard let callbacks else { return }
        let removed = callbacks.onClearHistory(includeStarred)
        allRecords = callbacks.loadRecords()
        let validIDs = Set(allRecords.map(\.id))
        thumbnailCache = thumbnailCache.filter { validIDs.contains($0.key) }
        pruneCheckedRecords()
        applySearch(query: searchField.stringValue, preferredRecordID: nil, preserveScroll: false)
        focusSearchFieldKeepingCursor()

        if removed > 0 {
            CaptureToast.show(
                message: includeStarred
                    ? "已清空全部 \(removed) 条历史"
                    : "已清理 \(removed) 条未星标历史",
                status: .ok
            )
        } else {
            CaptureToast.show(
                message: includeStarred ? "没有可清理的历史" : "没有未星标历史可清理",
                status: .warn
            )
        }
        Log.event(.history, "spotlight.action.clear", [
            "includeStarred": "\(includeStarred)",
            "removed": "\(removed)",
            "remaining": "\(allRecords.count)",
        ])
    }

    // MARK: - 批量勾选与批量拖出

    func pruneCheckedRecords() {
        let validIDs = Set(allRecords.map(\.id))
        checkedRecordOrder.removeAll { !validIDs.contains($0) }
        if let anchor = lastCheckedAnchorID, !validIDs.contains(anchor) {
            lastCheckedAnchorID = nil
        }
    }

    func updateBatchSelectionUI() {
        var orderMap: [String: Int] = [:]
        orderMap.reserveCapacity(checkedRecordOrder.count)
        for (orderIndex, id) in checkedRecordOrder.enumerated() {
            orderMap[id] = orderIndex + 1
        }

        let showAllCheckboxes = isBatchSelectMode || !checkedRecordOrder.isEmpty
        for (index, card) in activeCardsByIndex where matches.indices.contains(index) && !card.isHidden {
            let recordID = matches[index].record.id
            card.setCheckState(
                order: orderMap[recordID],
                batchModeActive: isBatchSelectMode,
                showCheckboxes: showAllCheckboxes
            )
        }

        batchModeButton?.setState(isActive: showAllCheckboxes)
        updateFooterActionButtons()
    }

    func toggleBatchSelectMode() {
        if isBatchSelectMode || !checkedRecordOrder.isEmpty {
            exitBatchSelectMode()
        } else {
            isBatchSelectMode = true
            updateBatchSelectionUI()
            Log.event(.history, "spotlight.batch.mode", ["active": "true"])
        }
        focusSearchFieldKeepingCursor()
    }

    func exitBatchSelectMode() {
        isBatchSelectMode = false
        checkedRecordOrder.removeAll()
        lastCheckedAnchorID = nil
        updateBatchSelectionUI()
        Log.event(.history, "spotlight.batch.mode", ["active": "false"])
    }

    func clearCheckedRecords() {
        checkedRecordOrder.removeAll()
        lastCheckedAnchorID = nil
        updateBatchSelectionUI()
        focusSearchFieldKeepingCursor()
    }

    func toggleCheck(recordID: String) {
        if let existing = checkedRecordOrder.firstIndex(of: recordID) {
            checkedRecordOrder.remove(at: existing)
            if lastCheckedAnchorID == recordID {
                lastCheckedAnchorID = checkedRecordOrder.last
            }
        } else {
            checkedRecordOrder.append(recordID)
            lastCheckedAnchorID = recordID
        }
        updateBatchSelectionUI()
        focusSearchFieldKeepingCursor()
    }

    func toggleCheckFromCard(at index: Int) {
        guard matches.indices.contains(index) else { return }
        let recordID = matches[index].record.id
        selectCard(at: index, ensureVisible: false)
        toggleCheck(recordID: recordID)
    }

    func executeToggleCheckOnSelection() {
        guard let record = selectedMatch?.record else { return }
        toggleCheck(recordID: record.id)
    }

    func handleCardCheckGesture(at index: Int, modifiers: NSEvent.ModifierFlags) {
        guard matches.indices.contains(index) else { return }
        let recordID = matches[index].record.id

        if modifiers.contains(.shift) {
            let anchorIndex: Int? = {
                if let anchorID = lastCheckedAnchorID,
                   let found = matches.firstIndex(where: { $0.record.id == anchorID }) {
                    return found
                }
                if let selectedIndex, matches.indices.contains(selectedIndex) {
                    return selectedIndex
                }
                return nil
            }()

            if let anchorIndex {
                let lower = min(anchorIndex, index)
                let upper = max(anchorIndex, index)
                let existing = Set(checkedRecordOrder)
                var toAdd: [String] = []
                let indices = anchorIndex <= index ? Array(lower...upper) : Array((lower...upper).reversed())
                for i in indices {
                    let id = matches[i].record.id
                    if !existing.contains(id) {
                        toAdd.append(id)
                    }
                }
                checkedRecordOrder.append(contentsOf: toAdd)
                if lastCheckedAnchorID == nil {
                    lastCheckedAnchorID = matches[anchorIndex].record.id
                }
            } else if !checkedRecordOrder.contains(recordID) {
                checkedRecordOrder.append(recordID)
                lastCheckedAnchorID = recordID
            }

            selectCard(at: index, ensureVisible: false)
            updateBatchSelectionUI()
            focusSearchFieldKeepingCursor()
            return
        }

        selectCard(at: index, ensureVisible: false)
        toggleCheck(recordID: recordID)
    }

    func toggleSelectAllVisible() {
        guard !matches.isEmpty else { return }
        let checkedSet = Set(checkedRecordOrder)
        let allVisibleChecked = matches.allSatisfy { checkedSet.contains($0.record.id) }
        if allVisibleChecked {
            let visibleIDs = Set(matches.map(\.record.id))
            checkedRecordOrder.removeAll { visibleIDs.contains($0) }
            if let anchor = lastCheckedAnchorID, visibleIDs.contains(anchor) {
                lastCheckedAnchorID = checkedRecordOrder.last
            }
        } else {
            for match in matches where !checkedSet.contains(match.record.id) {
                checkedRecordOrder.append(match.record.id)
            }
            lastCheckedAnchorID = matches.last?.record.id
        }
        updateBatchSelectionUI()
        focusSearchFieldKeepingCursor()
    }

    func executeDeleteCheckedRecords() {
        guard let callbacks, !checkedRecordOrder.isEmpty else { return }
        let recordByID = Dictionary(allRecords.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var deletedIDs = Set<String>()
        for id in checkedRecordOrder {
            guard let record = recordByID[id] else { continue }
            if callbacks.onDeleteRecord(record) {
                deletedIDs.insert(id)
            }
        }

        if !deletedIDs.isEmpty {
            let currentSelectedID = selectedMatch?.record.id
            let preferredID = currentSelectedID.flatMap { deletedIDs.contains($0) ? nil : $0 }
            allRecords.removeAll { deletedIDs.contains($0.id) }
            for id in deletedIDs {
                thumbnailCache.removeValue(forKey: id)
            }
            pruneCheckedRecords()
            applySearch(
                query: searchField.stringValue,
                preferredRecordID: preferredID,
                preserveScroll: true
            )
            focusSearchFieldKeepingCursor()
            CaptureToast.show(message: "已删除 \(deletedIDs.count) 条记录", status: .ok)
            Log.event(.history, "spotlight.batch.delete", [
                "deleted": "\(deletedIDs.count)",
                "remaining": "\(allRecords.count)",
            ])
        } else {
            allRecords = callbacks.loadRecords()
            let validIDs = Set(allRecords.map(\.id))
            thumbnailCache = thumbnailCache.filter { validIDs.contains($0.key) }
            pruneCheckedRecords()
            applySearch(query: searchField.stringValue, preferredRecordID: nil, preserveScroll: true)
            focusSearchFieldKeepingCursor()
            CaptureToast.show(message: "删除失败，选中记录可能已被清理", status: .warn)
        }
    }

    func handleEscapeAction() {
        if activeTab == .text {
            let hasQuery = !searchField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            if hasQuery || hasActiveTextFilter {
                clearSearchTapped()
            } else {
                dismiss()
            }
            return
        }
        if !checkedRecordOrder.isEmpty || isBatchSelectMode {
            exitBatchSelectMode()
            focusSearchFieldKeepingCursor()
        } else {
            dismiss()
        }
    }

    // MARK: - 文本历史交互与动作

    func selectTextRow(at newIndex: Int, ensureVisible: Bool) {
        guard textMatches.indices.contains(newIndex) else { return }
        selectedTextIndex = newIndex
        textSplitView.selectRow(at: newIndex, ensureVisible: ensureVisible)
        updateFooterActionButtons()
    }

    func moveTextSelection(delta: Int) {
        guard !textMatches.isEmpty else { return }
        guard let current = selectedTextIndex else {
            selectTextRow(at: 0, ensureVisible: true)
            return
        }
        let target = min(textMatches.count - 1, max(0, current + delta))
        if target != current {
            selectTextRow(at: target, ensureVisible: true)
        }
    }

    func executeCopyTextSelection(forceDirectPaste: Bool? = nil, invertedMode: Bool = false) {
        guard let idx = selectedTextIndex else { return }
        executeCopyText(at: idx, forceDirectPaste: forceDirectPaste, invertedMode: invertedMode)
    }

    func executeCopyText(at index: Int, forceDirectPaste: Bool? = nil, invertedMode: Bool = false) {
        guard textMatches.indices.contains(index),
              let textCallbacks = callbacks?.textCallbacks else { return }
        let record = textMatches[index].record
        let canDirect = textCallbacks.canDirectPaste()
        let shouldDirectPaste: Bool
        if let forceDirectPaste {
            shouldDirectPaste = forceDirectPaste && canDirect
        } else {
            let defaultDirect = textCallbacks.prefersDirectPaste() && canDirect
            shouldDirectPaste = invertedMode ? (!defaultDirect && canDirect) : defaultDirect
        }

        // 必须先立即退场（避免 .nonactivatingPanel 淡出期间仍持有 WindowServer 键盘焦点截获 ⌘V），再触发复制/直接粘贴
        dismissInternal(restoreFocus: true, notifyDismiss: true, animated: !shouldDirectPaste)
        textCallbacks.onCopyText(record, shouldDirectPaste)
        Log.event(.history, "spotlight.text.copy", [
            "id": record.id,
            "directPaste": "\(shouldDirectPaste)",
        ])
    }

    func toggleStarText(at index: Int) {
        guard textMatches.indices.contains(index),
              let textCallbacks = callbacks?.textCallbacks else { return }
        let record = textMatches[index].record
        let newState = textCallbacks.onToggleStar(record)
        if let idx = allTextRecords.firstIndex(where: { $0.id == record.id }) {
            allTextRecords[idx].isStarred = newState
        }
        Log.event(.history, "spotlight.text.toggleStar", [
            "id": record.id,
            "starred": "\(newState)",
        ])
        applySearch(
            query: searchField.stringValue,
            preferredRecordID: record.id,
            preserveScroll: true
        )
        focusSearchFieldKeepingCursor()
    }

    func executeToggleStarOnTextSelection() {
        guard let idx = selectedTextIndex else { return }
        toggleStarText(at: idx)
    }

    func deleteText(at index: Int) {
        guard textMatches.indices.contains(index),
              let textCallbacks = callbacks?.textCallbacks else { return }
        let record = textMatches[index].record
        guard textCallbacks.onDeleteRecord(record) else {
            CaptureToast.show(message: "删除失败，这条文本可能已被清理", status: .warn)
            return
        }

        let nextPreferredID: String? = {
            if textMatches.indices.contains(index + 1) { return textMatches[index + 1].record.id }
            if index > 0, textMatches.indices.contains(index - 1) { return textMatches[index - 1].record.id }
            return nil
        }()

        allTextRecords.removeAll { $0.id == record.id }
        applySearch(
            query: searchField.stringValue,
            preferredRecordID: nextPreferredID,
            preserveScroll: true
        )
        focusSearchFieldKeepingCursor()
        Log.event(.history, "spotlight.text.delete", [
            "id": record.id,
            "remaining": "\(allTextRecords.count)",
        ])
    }

    func executeDeleteTextSelection() {
        guard let idx = selectedTextIndex else { return }
        deleteText(at: idx)
    }

    func executeClearTextHistory(includeStarred: Bool) {
        guard let textCallbacks = callbacks?.textCallbacks else { return }
        let removed = textCallbacks.onClearHistory(includeStarred)
        allTextRecords = textCallbacks.loadRecords()
        applySearch(query: searchField.stringValue, preferredRecordID: nil, preserveScroll: false)
        focusSearchFieldKeepingCursor()
        if removed > 0 {
            CaptureToast.show(
                message: includeStarred
                    ? "已清空全部 \(removed) 条文本"
                    : "已清理 \(removed) 条未星标文本",
                status: .ok
            )
        } else {
            CaptureToast.show(
                message: includeStarred ? "没有可清理的文本" : "没有未星标文本可清理",
                status: .warn
            )
        }
        Log.event(.history, "spotlight.text.clear", [
            "includeStarred": "\(includeStarred)",
            "removed": "\(removed)",
            "remaining": "\(allTextRecords.count)",
        ])
    }

    func executeOpenTextURL(_ url: URL) {
        let onOpenURL = callbacks?.textCallbacks?.onOpenURL
        dismissInternal(restoreFocus: false, notifyDismiss: true)
        if let onOpenURL {
            onOpenURL(url)
        } else {
            NSWorkspace.shared.open(url)
        }
        Log.event(.history, "spotlight.text.openURL", ["scheme": url.scheme ?? "-"])
    }

    static func commandDigitIndex(for keyCode: UInt16) -> Int? {
        switch Int(keyCode) {
        case kVK_ANSI_1: return 0
        case kVK_ANSI_2: return 1
        case kVK_ANSI_3: return 2
        case kVK_ANSI_4: return 3
        case kVK_ANSI_5: return 4
        case kVK_ANSI_6: return 5
        case kVK_ANSI_7: return 6
        case kVK_ANSI_8: return 7
        case kVK_ANSI_9: return 8
        default: return nil
        }
    }

    // MARK: - 卡片拖出（功能 #2「随手拖拽出图」）

    /// 卡片拖出：若当前卡片在批量勾选列表内且勾选数量 > 1，自动打包全部已勾选项按勾选顺序拖出；
    /// 否则仅拖出当前单张卡片。落放结束后自动收起面板，避免遮挡目标输入框并把焦点还给外部应用。
    func beginCardDragOut(at index: Int, event: NSEvent, from view: NSView) {
        guard matches.indices.contains(index) else { return }
        let record = matches[index].record
        if checkedRecordOrder.contains(record.id) && checkedRecordOrder.count > 1 {
            beginBatchDragOut(from: view, event: event)
            return
        }

        guard let fileURL = callbacks?.fileURLForRecord?(record),
              FileManager.default.fileExists(atPath: fileURL.path) else {
            // 没注入 / 文件已被清理：静默不动（拖出一事不能把面板或记录弄脏）
            Log.event(.history, "spotlight.drag.skip", ["id": record.id])
            return
        }

        let entry = ImageDragCoordinator.DragFileEntry(
            fileURL: fileURL,
            previewImage: thumbnailCache[record.id] ?? cachedThumbnailImage(for: record)
        )
        startFilesDrag(
            entries: [entry],
            skippedMissing: 0,
            from: view,
            event: event,
            singleRecordID: record.id
        )
    }

    /// 批量拖出全部已勾选记录（严格按 checkedRecordOrder 顺序发送）
    func beginBatchDragOut(from view: NSView, event: NSEvent) {
        guard !checkedRecordOrder.isEmpty else { return }
        let recordByID = Dictionary(allRecords.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var entries: [ImageDragCoordinator.DragFileEntry] = []
        entries.reserveCapacity(checkedRecordOrder.count)
        var skippedMissing = 0

        for id in checkedRecordOrder {
            guard let record = recordByID[id] else {
                skippedMissing += 1
                continue
            }
            guard let fileURL = callbacks?.fileURLForRecord?(record),
                  FileManager.default.fileExists(atPath: fileURL.path) else {
                skippedMissing += 1
                continue
            }
            let preview = thumbnailCache[record.id] ?? cachedThumbnailImage(for: record)
            entries.append(ImageDragCoordinator.DragFileEntry(fileURL: fileURL, previewImage: preview))
        }

        guard !entries.isEmpty else {
            CaptureToast.show(message: "选中的记录暂无可拖出的原文件", status: .warn)
            Log.event(.history, "spotlight.drag.skip_batch", [
                "checked": "\(checkedRecordOrder.count)",
                "missing": "\(skippedMissing)",
            ])
            return
        }

        startFilesDrag(
            entries: entries,
            skippedMissing: skippedMissing,
            from: view,
            event: event,
            singleRecordID: nil
        )
    }

    func startFilesDrag(
        entries: [ImageDragCoordinator.DragFileEntry],
        skippedMissing: Int,
        from view: NSView,
        event: NSEvent,
        singleRecordID: String?
    ) {
        let dragCount = entries.count
        isDragSuspended = true
        let started = ImageDragCoordinator.shared.beginFilesDrag(
            entries: entries,
            from: view,
            event: event,
            onEnd: { [weak self] dropped in
                guard let self else { return }
                self.isDragSuspended = false
                self.dragResignGraceUntil = .distantPast
                guard dropped else {
                    Log.event(.history, "spotlight.drag.cancel", [
                        "count": "\(dragCount)",
                        "id": singleRecordID ?? "batch",
                    ])
                    guard self.isVisible else { return }
                    if NSApp.isActive {
                        self.panel?.makeKey()
                    } else {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak self] in
                            guard let self,
                                  self.isVisible,
                                  !self.isDragSessionActive,
                                  !self.isContextMenuOpen,
                                  !NSApp.isActive else { return }
                            self.dismissInternal(restoreFocus: false, notifyDismiss: true)
                        }
                    }
                    return
                }
                CaptureToast.show(
                    message: dragCount == 1 ? "已拖出 1 项" : "已拖出 \(dragCount) 项",
                    status: .ok
                )
                Log.event(.history, "spotlight.drag.done", [
                    "count": "\(dragCount)",
                    "id": singleRecordID ?? "batch",
                ])
                self.dismissInternal(restoreFocus: false, notifyDismiss: true)
            }
        )
        if started {
            if skippedMissing > 0 {
                CaptureToast.show(message: "已跳过 \(skippedMissing) 条原文件缺失的记录", status: .warn)
            }
        } else {
            isDragSuspended = false
            Log.error(.history, "spotlight.drag.fail", [
                "count": "\(dragCount)",
                "id": singleRecordID ?? "batch",
            ])
        }
    }

    /// 拖拽会话进行中（自己发起、任意模块发起，或落放后失焦保护宽限期内）：一切自动关闭都要让路
    var isDragSessionActive: Bool {
        isDragSuspended || ImageDragCoordinator.shared.isDragging || Date() < dragResignGraceUntil
    }

    // MARK: - 右键菜单

    func presentContextMenu(for index: Int, event: NSEvent, in view: NSView) {
        guard matches.indices.contains(index) else { return }
        let menu = NSMenu(title: "历史截图操作")
        menu.delegate = self
        let settings = AppCoordinatorShared.coordinator?.settings ?? AppSettings.defaultSettings
        // 右键菜单首段：星标置顶 / 取消星标（随当前条目状态切换文案）
        let record = matches[index].record
        let isStarred = record.isStarred
        let currentStarTitle = isStarred ? "取消星标" : "星标置顶"
        let starSymbol = isStarred ? "star.slash" : "star"

        func makeMenuItem(
            title: String,
            action: Selector,
            symbol: String,
            actionKey: String
        ) -> NSMenuItem {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
            if !actionKey.isEmpty {
                let combo = spotlightHotkeyCombo(for: actionKey, settings: settings)
                if let spec = HotkeySpec.parse(combo, allowBare: false, allowNamedBare: true) {
                    item.keyEquivalentModifierMask = EditorKeyRouter.nsEventFlags(spec.modifiers)
                    if spec.keyCode == 36 {
                        item.keyEquivalent = "\r"
                    } else {
                        let parts = combo.lowercased().split(separator: "+").map(String.init)
                        if let last = parts.last, last.count == 1 {
                            item.keyEquivalent = last
                        }
                    }
                }
            }
            item.image = TBIcon.symbolImage(named: symbol, pointSize: 13, weight: .medium, hierarchical: false)
            item.target = self
            return item
        }

        let isChecked = checkedRecordOrder.contains(record.id)
        let checkTitle = isChecked ? "取消勾选" : "勾选"
        let checkSymbol = isChecked ? "checkmark.circle.fill" : "checkmark.circle"
        menu.addItem(makeMenuItem(title: checkTitle, action: #selector(menuToggleCheck(_:)), symbol: checkSymbol, actionKey: ""))
        menu.addItem(makeMenuItem(title: currentStarTitle, action: #selector(menuToggleStar(_:)), symbol: starSymbol, actionKey: "toggleStar"))
        let aiItem = NSMenuItem(
            title: checkedRecordOrder.count > 1 ? "发给 AI（已选 \(checkedRecordOrder.count) 项）" : "发给 AI",
            action: #selector(menuSendToAI(_:)),
            keyEquivalent: "\r"
        )
        aiItem.keyEquivalentModifierMask = [.command]
        aiItem.image = TBIcon.image(.sendToAI, pointSize: 13)
        aiItem.target = self
        menu.addItem(aiItem)
        if record.isMediaRecording {
            menu.addItem(makeMenuItem(title: "打开预览 / 裁剪", action: #selector(menuOpenMedia(_:)), symbol: "play.rectangle", actionKey: "copyImage"))
            menu.addItem(makeMenuItem(title: "复制文件", action: #selector(menuCopyMediaFile(_:)), symbol: "doc.on.doc", actionKey: "copyOCR"))
            menu.addItem(makeMenuItem(title: "在访达中显示", action: #selector(menuRevealMediaInFinder(_:)), symbol: "folder", actionKey: ""))
        } else {
            menu.addItem(makeMenuItem(title: "复制原图", action: #selector(menuCopyImage(_:)), symbol: "doc.on.doc", actionKey: "copyImage"))
            menu.addItem(makeMenuItem(title: "重新打开编辑", action: #selector(menuReopenEdit(_:)), symbol: "pencil.and.outline", actionKey: "reopenEdit"))
            menu.addItem(makeMenuItem(title: "贴到桌面", action: #selector(menuPin(_:)), symbol: "pin", actionKey: "pin"))
            menu.addItem(makeMenuItem(title: "复制识别文字", action: #selector(menuCopyOCR(_:)), symbol: "text.viewfinder", actionKey: "copyOCR"))
        }

        // 危险操作分区：删除当前选中单条（快捷键 ⌘⌫，标题轻度红提示）
        menu.addItem(.separator())
        let deleteTitle = record.isMediaRecording ? "移除历史记录" : "删除"
        let deleteItem = NSMenuItem(title: deleteTitle, action: #selector(menuDelete(_:)), keyEquivalent: "\u{8}")
        deleteItem.keyEquivalentModifierMask = [.command]
        deleteItem.image = TBIcon.symbolImage(named: "trash", pointSize: 13, weight: .medium, hierarchical: false)
        deleteItem.attributedTitle = NSAttributedString(
            string: deleteTitle,
            attributes: [
                .font: NSFont.systemFont(ofSize: 13, weight: .regular),
                .foregroundColor: DesignTokens.statusWarn,
            ]
        )
        deleteItem.target = self
        menu.addItem(deleteItem)

        NSMenu.popUpContextMenu(menu, with: event, for: view)
    }

    /// 底部「清理」入口：原生 NSMenu（不关面板，`isContextMenuOpen` 防失焦关闭）
    func presentCleanupMenu() {
        guard let footerCleanButton else { return }
        if activeTab == .text {
            let unstarredCount = allTextRecords.reduce(0) { $0 + ($1.isStarred ? 0 : 1) }
            let totalCount = allTextRecords.count

            let menu = NSMenu(title: "清理文本历史")
            menu.delegate = self

            let cleanUnstarred = NSMenuItem(
                title: "清理未星标文本（\(unstarredCount) 条）",
                action: #selector(menuCleanTextUnstarred(_:)),
                keyEquivalent: ""
            )
            cleanUnstarred.target = self
            cleanUnstarred.image = TBIcon.symbolImage(named: "trash", pointSize: 12, weight: .regular, hierarchical: false)
            cleanUnstarred.isEnabled = unstarredCount > 0
            menu.addItem(cleanUnstarred)

            let cleanAll = NSMenuItem(
                title: "清空全部文本（含星标，\(totalCount) 条）",
                action: #selector(menuCleanTextAll(_:)),
                keyEquivalent: ""
            )
            cleanAll.target = self
            cleanAll.image = TBIcon.symbolImage(named: "trash.slash", pointSize: 12, weight: .regular, hierarchical: false)
            cleanAll.isEnabled = totalCount > 0
            menu.addItem(cleanAll)

            let origin = NSPoint(x: 0, y: footerCleanButton.bounds.height + 6)
            menu.popUp(positioning: nil, at: origin, in: footerCleanButton)
            return
        }

        let unstarredCount = allRecords.reduce(0) { $0 + ($1.isStarred ? 0 : 1) }
        let totalCount = allRecords.count

        let menu = NSMenu(title: "清理历史")
        menu.delegate = self

        let cleanUnstarred = NSMenuItem(
            title: "清理未星标记录（\(unstarredCount) 条）",
            action: #selector(menuCleanUnstarred(_:)),
            keyEquivalent: ""
        )
        cleanUnstarred.target = self
        cleanUnstarred.image = TBIcon.symbolImage(named: "trash", pointSize: 12, weight: .regular, hierarchical: false)
        cleanUnstarred.isEnabled = unstarredCount > 0
        menu.addItem(cleanUnstarred)

        let cleanAll = NSMenuItem(
            title: "清空全部记录（含星标，\(totalCount) 条）",
            action: #selector(menuCleanAll(_:)),
            keyEquivalent: ""
        )
        cleanAll.target = self
        cleanAll.image = TBIcon.symbolImage(named: "trash.slash", pointSize: 12, weight: .regular, hierarchical: false)
        cleanAll.isEnabled = totalCount > 0
        menu.addItem(cleanAll)

        // 从按钮上方向上弹（底部操作栏，向下会出屏）
        let origin = NSPoint(x: 0, y: footerCleanButton.bounds.height + 6)
        menu.popUp(positioning: nil, at: origin, in: footerCleanButton)
    }

    @objc func menuOpenMedia(_ sender: Any?) { executeOpenMedia() }
    @objc func menuCopyMediaFile(_ sender: Any?) { executeCopyMediaFile() }
    @objc func menuRevealMediaInFinder(_ sender: Any?) { executeRevealMediaInFinder() }
    @objc func menuCopyImage(_ sender: Any?) { executeCopyImage() }
    @objc func menuSendToAI(_ sender: Any?) { executeSendToAI() }
    @objc func menuToggleCheck(_ sender: Any?) { executeToggleCheckOnSelection() }
    @objc func menuToggleStar(_ sender: Any?) { executeToggleStarOnSelection() }
    @objc func menuReopenEdit(_ sender: Any?) { executeReopenEdit() }
    @objc func menuPin(_ sender: Any?) { executePin() }
    @objc func menuCopyOCR(_ sender: Any?) { executeCopyOCRText() }
    @objc func menuDelete(_ sender: Any?) { executeDeleteSelection() }
    @objc func menuCleanUnstarred(_ sender: Any?) { executeClearHistory(includeStarred: false) }
    @objc func menuCleanAll(_ sender: Any?) { executeClearHistory(includeStarred: true) }
    @objc func menuCleanTextUnstarred(_ sender: Any?) { executeClearTextHistory(includeStarred: false) }
    @objc func menuCleanTextAll(_ sender: Any?) { executeClearTextHistory(includeStarred: true) }

    // MARK: - 键盘事件与网格导航

    enum NavigationDirection {
        case up, down, left, right
    }

    func moveSelection(_ direction: NavigationDirection) {
        guard !matches.isEmpty else { return }
        let count = matches.count
        guard let current = selectedIndex else {
            selectCard(at: 0, ensureVisible: true)
            return
        }

        let cols = Spec.columns
        let target: Int
        switch direction {
        case .left:
            target = max(0, current - 1)
        case .right:
            target = min(count - 1, current + 1)
        case .up:
            target = current >= cols ? current - cols : current
        case .down:
            if current + cols < count {
                target = current + cols
            } else if current / cols < (count - 1) / cols {
                target = count - 1
            } else {
                target = current
            }
        }
        if target != current {
            selectCard(at: target, ensureVisible: true)
        }
    }

    var hasMarkedTextInFieldEditor: Bool {
        (panel?.firstResponder as? NSTextView)?.hasMarkedText() ?? false
    }

    func matchSpotlightAction(for event: NSEvent) -> String? {
        let settings = AppCoordinatorShared.coordinator?.settings ?? AppSettings.defaultSettings
        let keyCode = UInt32(event.keyCode)
        let normalizedKeyCode: UInt32 = (keyCode == 76) ? 36 : keyCode   // 小键盘回车视为 return
        let mods = event.modifierFlags.hotkeyModifiers
        let keys = ["copyImage", "reopenEdit", "pin", "copyOCR", "toggleStar"]
        for actionKey in keys {
            let combo = spotlightHotkeyCombo(for: actionKey, settings: settings)
            guard let spec = HotkeySpec.parse(combo, allowBare: false, allowNamedBare: true) else { continue }
            if spec.keyCode == normalizedKeyCode && spec.modifiers == mods {
                return actionKey
            }
        }
        return nil
    }

    func performSpotlightAction(_ actionKey: String) {
        switch actionKey {
        case "copyImage": executeCopyImage()
        case "reopenEdit": executeReopenEdit()
        case "pin": executePin()
        case "copyOCR": executeCopyOCRText()
        case "toggleStar": executeToggleStarOnSelection()
        default: break
        }
    }

    /// ⌘⌫（keyCode 51）/ ⌘⌦（keyCode 117）删除当前选中卡片
    ///
    /// 返回 true 表示已消费该事件。搜索框里**真有选中文本**时返回 false，
    /// 让 ⌘⌫ 回到文本编辑（避免误删卡片，也不夺走用户删字的常用手势）。
    func handleDeleteKeyEquivalent(_ event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])
        guard flags == .command else { return false }
        guard event.keyCode == 51 || event.keyCode == 117 else { return false }
        if searchFieldHasSelectedText { return false }
        if activeTab == .text {
            executeDeleteTextSelection()
        } else {
            executeDeleteSelection()
        }
        return true
    }

    func handleKeyEquivalent(_ event: NSEvent) -> Bool {
        guard isVisible, event.window === panel else { return false }
        let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])

        let isW = Int(event.keyCode) == kVK_ANSI_W
            || event.charactersIgnoringModifiers?.lowercased() == "w"
        if flags == .command, isW {
            dismiss()
            return true
        }

        if activeTab == .visual {
            if !hasMarkedTextInFieldEditor,
               flags == .command,
               event.keyCode == 36 || event.keyCode == 76 {
                executeSendToAI()
                return true
            }
            let isA = Int(event.keyCode) == kVK_ANSI_A
                || event.charactersIgnoringModifiers?.lowercased() == "a"
            if flags == .command, isA,
               !hasMarkedTextInFieldEditor,
               searchField.stringValue.isEmpty,
               !matches.isEmpty {
                toggleSelectAllVisible()
                return true
            }
        }

        if !hasMarkedTextInFieldEditor, handleDeleteKeyEquivalent(event) {
            return true
        }

        if activeTab == .text {
            if !hasMarkedTextInFieldEditor, flags == .command {
                // ⌘1~⌘9 快速选中并复制/粘贴第 1~9 条
                if let digitIndex = Self.commandDigitIndex(for: event.keyCode) {
                    if textMatches.indices.contains(digitIndex) {
                        selectTextRow(at: digitIndex, ensureVisible: false)
                        executeCopyText(at: digitIndex)
                    }
                    return true
                }

                // ⌘C：搜索框或右侧预览区有局部选区时让位给系统原生复制；否则复制整条文本（不直接粘贴）
                let isC = Int(event.keyCode) == kVK_ANSI_C
                    || event.charactersIgnoringModifiers?.lowercased() == "c"
                if isC {
                    if searchFieldHasSelectedText || textSplitView.hasSelectedPreviewText {
                        return false
                    }
                    if selectedTextMatch != nil {
                        executeCopyTextSelection(forceDirectPaste: false)
                        return true
                    }
                    return false
                }
            }

            if !hasMarkedTextInFieldEditor, matchSpotlightAction(for: event) == "toggleStar" {
                executeToggleStarOnTextSelection()
                return true
            }

            // ⌃/⌥ + ↑/↓：在文本模式同样支持列表上下导航
            if !hasMarkedTextInFieldEditor,
               (flags.contains(.control) || flags.contains(.option)) {
                switch event.keyCode {
                case 125: moveTextSelection(delta: 1); return true
                case 126: moveTextSelection(delta: -1); return true
                default: break
                }
            }
            return false
        }

        if !hasMarkedTextInFieldEditor, let actionKey = matchSpotlightAction(for: event) {
            if actionKey == "copyOCR",
               flags == .command,
               (event.charactersIgnoringModifiers?.lowercased() ?? "") == "c",
               let editor = panel?.firstResponder as? NSTextView,
               editor.selectedRange().length > 0 {
                return false
            }
            performSpotlightAction(actionKey)
            return true
        }
        // ⌃/⌥ + 方向键：在搜索框有内容时也能完整进行网格导航
        if !hasMarkedTextInFieldEditor,
           (flags.contains(.control) || flags.contains(.option)) {
            switch event.keyCode {
            case 123: moveSelection(.left); return true
            case 124: moveSelection(.right); return true
            case 125: moveSelection(.down); return true
            case 126: moveSelection(.up); return true
            default: break
            }
        }
        return false
    }

    func installEventMonitors() {
        removeEventMonitors()

        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, self.isVisible, event.window === self.panel else { return event }
            let flags = event.modifierFlags.intersection([.command, .option, .control])
            let hasMarked = self.hasMarkedTextInFieldEditor
            let isSearchEditorFocused = (self.panel?.firstResponder === self.searchField.currentEditor())

            // ⌘⌫ / ⌘⌦：删除当前选中项（搜索框有选区时让位给文本编辑）
            if !hasMarked, self.handleDeleteKeyEquivalent(event) { return nil }

            // 焦点不在搜索框 field editor 上时拦截 Tab 键切换双视图（文本剪贴板关闭时保持视觉单视图）
            if !hasMarked, !isSearchEditorFocused, !self.modeSegment.isHidden, event.keyCode == 48, flags.isEmpty {
                self.switchTab(to: self.activeTab == .visual ? .text : .visual)
                return nil
            }

            // 文本模式下 ⌥↵ 触发反向主动作（仅复制 ↔ 直接粘贴）
            if !hasMarked, self.activeTab == .text,
               flags == .option,
               event.keyCode == 36 || event.keyCode == 76 {
                self.executeCopyTextSelection(invertedMode: true)
                return nil
            }

            // ⌃/⌥ + 方向键导航
            if !hasMarked, (flags.contains(.control) || flags.contains(.option)) {
                if self.activeTab == .text {
                    switch event.keyCode {
                    case 125: self.moveTextSelection(delta: 1); return nil
                    case 126: self.moveTextSelection(delta: -1); return nil
                    default: break
                    }
                } else {
                    switch event.keyCode {
                    case 123: self.moveSelection(.left); return nil
                    case 124: self.moveSelection(.right); return nil
                    case 125: self.moveSelection(.down); return nil
                    case 126: self.moveSelection(.up); return nil
                    default: break
                    }
                }
            }

            // 支持无修饰键的自定义动作键（仅视觉模式，文本模式 Return 走专用文本动作）
            if !hasMarked, self.activeTab == .visual, flags.isEmpty,
               let actionKey = self.matchSpotlightAction(for: event) {
                self.performSpotlightAction(actionKey)
                return nil
            }

            // 当焦点不在搜索框 field editor 上时兜底处理 Esc / Return / 方向键
            if !isSearchEditorFocused {
                switch event.keyCode {
                case 53:
                    self.handleEscapeAction()
                    return nil
                case 36, 76:
                    if self.activeTab == .text {
                        self.executeCopyTextSelection(invertedMode: false)
                    } else {
                        self.executeCopyImage()
                    }
                    return nil
                case 123:
                    if self.activeTab == .visual {
                        self.moveSelection(.left)
                        return nil
                    }
                case 124:
                    if self.activeTab == .visual {
                        self.moveSelection(.right)
                        return nil
                    }
                case 125:
                    if self.activeTab == .text {
                        self.moveTextSelection(delta: 1)
                    } else {
                        self.moveSelection(.down)
                    }
                    return nil
                case 126:
                    if self.activeTab == .text {
                        self.moveTextSelection(delta: -1)
                    } else {
                        self.moveSelection(.up)
                    }
                    return nil
                default:
                    break
                }
            }
            return event
        }

        globalMouseMonitor = NSEvent.addGlobalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.isVisible, !self.isContextMenuOpen else { return }
                // 拖出会话进行中不关：否则拖到一半面板就消失了
                guard !self.isDragSessionActive else { return }
                self.dismissInternal(restoreFocus: false, notifyDismiss: true)
            }
        }

        localMouseMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        ) { [weak self] event in
            MainActor.assumeIsolated {
                guard let self, self.isVisible, !self.isContextMenuOpen else { return }
                guard !self.isDragSessionActive else { return }
                if let eventWindow = event.window,
                   eventWindow === self.panel || eventWindow.parent === self.panel {
                    return
                }
                self.dismissInternal(restoreFocus: false, notifyDismiss: true)
            }
            return event
        }

        resignActiveObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didResignActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.isVisible, !self.isContextMenuOpen else { return }
                // 拖出会话进行中不关：否则拖到一半面板就消失了
                guard !self.isDragSessionActive else { return }
                self.dismissInternal(restoreFocus: false, notifyDismiss: true)
            }
        }
    }

    func removeEventMonitors() {
        if let keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
            self.keyMonitor = nil
        }
        if let globalMouseMonitor {
            NSEvent.removeMonitor(globalMouseMonitor)
            self.globalMouseMonitor = nil
        }
        if let localMouseMonitor {
            NSEvent.removeMonitor(localMouseMonitor)
            self.localMouseMonitor = nil
        }
        if let resignActiveObserver {
            NotificationCenter.default.removeObserver(resignActiveObserver)
            self.resignActiveObserver = nil
        }
    }

}
