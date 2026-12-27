import AppKit
import Carbon.HIToolbox

@MainActor
extension HistorySpotlightPanel {
    // MARK: - 搜索与无闪烁网格刷新

    var selectedMatch: HistorySearchMatch? {
        guard let idx = selectedIndex, matches.indices.contains(idx) else { return nil }
        return matches[idx]
    }

    var selectedTextMatch: TextClipboardSearchMatch? {
        guard let idx = selectedTextIndex, textMatches.indices.contains(idx) else { return nil }
        return textMatches[idx]
    }

    /// 胶囊栏或搜索框 `@` 语法带来的额外筛选是否生效
    var hasActiveVisualFilter: Bool {
        starredChipActive || recordingsChipActive || activeSourceApp != nil
    }

    var hasActiveTextFilter: Bool {
        textStarredChipActive || textActiveKind != nil || textActiveSourceApp != nil
    }

    var hasActiveStructuredFilter: Bool {
        activeTab == .visual ? hasActiveVisualFilter : hasActiveTextFilter
    }

    func updateSearchPlaceholder() {
        guard let searchField else { return }
        let placeholderText = activeTab == .visual
            ? "搜索历史截图文字、应用名或时间…"
            : "搜索剪贴文本、链接、代码、OCR 或应用…"
        searchField.placeholderAttributedString = NSAttributedString(
            string: placeholderText,
            attributes: [
                .font: NSFont.systemFont(ofSize: 16, weight: .regular),
                .foregroundColor: DesignTokens.hudForeground(0.50),
            ]
        )
    }

    func computeVisualMatches(query: String) -> [HistorySearchMatch] {
        let criteria = HistoryFilterCriteria(
            query: query,
            starredOnly: starredChipActive,
            sourceApp: activeSourceApp,
            recordingsOnly: recordingsChipActive
        )
        return callbacks?.onSearch?(criteria) ?? HistorySearch.filter(allRecords, criteria: criteria)
    }

    func computeTextMatches(query: String) -> [TextClipboardSearchMatch] {
        let criteria = TextClipboardFilterCriteria(
            query: query,
            starredOnly: textStarredChipActive,
            kind: textActiveKind,
            sourceApp: textActiveSourceApp
        )
        return callbacks?.textCallbacks?.onSearch?(criteria)
            ?? TextClipboardSearch.filter(allTextRecords, criteria: criteria)
    }

    func refreshInactiveTextSelection(query: String, preferredTextID: String?) {
        textMatches = computeTextMatches(query: query)
        if textMatches.isEmpty {
            selectedTextIndex = nil
        } else if let preferredTextID,
                  let found = textMatches.firstIndex(where: { $0.record.id == preferredTextID }) {
            selectedTextIndex = found
        } else {
            selectedTextIndex = 0
        }
    }

    func refreshInactiveVisualSelection(query: String, preferredVisualID: String?) {
        matches = computeVisualMatches(query: query)
        if matches.isEmpty {
            selectedIndex = nil
        } else if let preferredVisualID,
                  let found = matches.firstIndex(where: { $0.record.id == preferredVisualID }) {
            selectedIndex = found
        } else {
            selectedIndex = 0
        }
    }

    /// 星标快捷键（设置里尚未注册 toggleStar 时回落到产品约定的 ⌘S）
    func spotlightHotkeyCombo(for actionKey: String, settings: AppSettings) -> String {
        let combo = settings.spotlightHotkey(for: actionKey)
        if actionKey == "toggleStar", combo.isEmpty { return Spec.toggleStarFallbackCombo }
        if actionKey == "delete", combo.isEmpty { return Spec.deleteFallbackCombo }
        return combo
    }

    func applySearch(query: String, preferredRecordID: String?, preserveScroll: Bool) {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)

        switch activeTab {
        case .visual:
            matches = computeVisualMatches(query: query)
            if !trimmed.isEmpty {
                let crossTextHits = computeTextMatches(query: query).count
                lastCrossTabVisualHitCount = 0
                modeSegment.setCrossTabHitCounts(visual: nil, text: crossTextHits)
            } else {
                lastCrossTabVisualHitCount = 0
                modeSegment.setCrossTabHitCounts(visual: nil, text: nil)
            }

            clearButton.isHidden = trimmed.isEmpty && !hasActiveVisualFilter
            batchModeButton.isHidden = false
            textSplitView.isHidden = true
            scrollView.isHidden = false

            if trimmed.isEmpty && !hasActiveVisualFilter {
                countLabel.stringValue = "\(allRecords.count) 条"
            } else {
                countLabel.stringValue = "\(matches.count) / \(allRecords.count)"
            }

            if matches.isEmpty {
                selectedIndex = nil
            } else if let preferredRecordID,
                      let found = matches.firstIndex(where: { $0.record.id == preferredRecordID }) {
                selectedIndex = found
            } else {
                selectedIndex = 0
            }

            layoutGrid(preserveScroll: preserveScroll)
            updateBatchSelectionUI()
            rebuildFilterChips()
            scheduleVisibleThumbnailsLoad()

        case .text:
            cancelAllThumbnailLoads()

            textMatches = computeTextMatches(query: query)
            if !trimmed.isEmpty {
                let crossVisualHits = computeVisualMatches(query: query).count
                lastCrossTabVisualHitCount = crossVisualHits
                modeSegment.setCrossTabHitCounts(visual: crossVisualHits, text: nil)
            } else {
                lastCrossTabVisualHitCount = 0
                modeSegment.setCrossTabHitCounts(visual: nil, text: nil)
            }

            clearButton.isHidden = trimmed.isEmpty && !hasActiveTextFilter
            batchModeButton.isHidden = true
            scrollView.isHidden = true

            if trimmed.isEmpty && !hasActiveTextFilter {
                countLabel.stringValue = "\(allTextRecords.count) 条"
            } else {
                countLabel.stringValue = "\(textMatches.count) / \(allTextRecords.count)"
            }

            if textMatches.isEmpty {
                selectedTextIndex = nil
                textSplitView.isHidden = true
                textSplitView.apply(matches: [], selectedIndex: nil, preserveScroll: false)
                emptyStateView.isHidden = false
                emptyStateView.configureText(
                    isEnabled: callbacks?.textCallbacks?.isTextHistoryEnabled() ?? true,
                    hasAnyRecords: !allTextRecords.isEmpty,
                    query: trimmed,
                    hasActiveFilter: hasActiveTextFilter,
                    crossTabVisualHits: lastCrossTabVisualHitCount
                )
            } else {
                if let preferredRecordID,
                   let found = textMatches.firstIndex(where: { $0.record.id == preferredRecordID }) {
                    selectedTextIndex = found
                } else {
                    selectedTextIndex = 0
                }
                emptyStateView.isHidden = true
                textSplitView.isHidden = false
                textSplitView.canDirectPaste = callbacks?.textCallbacks?.canDirectPaste() ?? false
                textSplitView.apply(
                    matches: textMatches,
                    selectedIndex: selectedTextIndex,
                    preserveScroll: preserveScroll
                )
            }

            updateFooterActionButtons()
            rebuildFilterChips()
        }
    }

    func installGridScrollObservers() {
        let center = NotificationCenter.default
        if let gridBoundsObserver { center.removeObserver(gridBoundsObserver) }
        if let gridWillLiveScrollObserver { center.removeObserver(gridWillLiveScrollObserver) }
        if let gridDidEndLiveScrollObserver { center.removeObserver(gridDidEndLiveScrollObserver) }

        gridBoundsObserver = center.addObserver(
            forName: NSView.boundsDidChangeNotification,
            object: scrollView.contentView,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.handleGridScrollBoundsChanged()
            }
        }
        gridWillLiveScrollObserver = center.addObserver(
            forName: NSScrollView.willStartLiveScrollNotification,
            object: scrollView,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.isGridLiveScrolling = true
                for card in self.activeCardsByIndex.values {
                    card.clearHoverState()
                }
            }
        }
        gridDidEndLiveScrollObserver = center.addObserver(
            forName: NSScrollView.didEndLiveScrollNotification,
            object: scrollView,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.isGridLiveScrolling = false
                if let window = self.panel {
                    let windowPoint = window.mouseLocationOutsideOfEventStream
                    for card in self.activeCardsByIndex.values where !card.isHidden {
                        let local = card.convert(windowPoint, from: nil)
                        if card.bounds.contains(local) {
                            card.refreshHoverForWindowPoint(windowPoint)
                            break
                        }
                    }
                }
                self.scheduleVisibleThumbnailsLoad()
            }
        }
    }

    func handleGridScrollBoundsChanged() {
        guard !isUpdatingGridLayout, isVisible, activeTab == .visual, !matches.isEmpty else { return }
        syncVisibleCards(forceReconfigureExisting: false)
        scheduleVisibleThumbnailsLoad()
    }

    func gridCardWidth(for visibleWidth: CGFloat) -> CGFloat {
        let cols = Spec.columns
        let availableW = visibleWidth - Spec.gridPaddingH * 2 - Spec.gridGapH * CGFloat(cols - 1)
        return floor(availableW / CGFloat(cols))
    }

    func cardFrame(at index: Int, cardWidth: CGFloat) -> NSRect {
        let cols = Spec.columns
        let row = index / cols
        let col = index % cols
        let x = Spec.gridPaddingH + CGFloat(col) * (cardWidth + Spec.gridGapH)
        let y = Spec.gridPaddingV + CGFloat(row) * (Spec.cardHeight + Spec.gridGapV)
        return NSRect(x: x, y: y, width: cardWidth, height: Spec.cardHeight)
    }

    func visibleIndexRange(overscanRows: Int) -> Range<Int> {
        let count = matches.count
        guard count > 0 else { return 0..<0 }
        let cols = Spec.columns
        let totalRows = (count + cols - 1) / cols
        let rowStep = Spec.cardHeight + Spec.gridGapV
        let clipBounds = scrollView.contentView.bounds
        let minY = max(0, clipBounds.minY - Spec.gridPaddingV)
        let maxY = max(minY, clipBounds.maxY - Spec.gridPaddingV)
        let firstRow = max(0, Int(floor(minY / rowStep)) - overscanRows)
        let lastRow = min(totalRows - 1, Int(floor(maxY / rowStep)) + overscanRows)
        guard firstRow <= lastRow else { return 0..<0 }
        return (firstRow * cols)..<min(count, (lastRow + 1) * cols)
    }

    func cachedMediaFileExists(for record: HistoryRecord) -> Bool {
        guard record.isMediaRecording else { return true }
        guard let path = record.mediaFilePath, !path.isEmpty else { return false }
        if let cached = mediaFileExistsCache[path] {
            return cached
        }
        let exists = FileManager.default.fileExists(atPath: path)
        mediaFileExistsCache[path] = exists
        return exists
    }

    private func makeCardView() -> HistoryCardView {
        let card = HistoryCardView()
        card.isScrollHoverSuppressed = { [weak self] in
            self?.isGridLiveScrolling ?? false
        }
        card.onSelect = { [weak self] idx in
            self?.selectCard(at: idx, ensureVisible: false)
            self?.focusSearchFieldKeepingCursor()
        }
        card.onDoubleClick = { [weak self] idx in
            self?.selectCard(at: idx, ensureVisible: false)
            self?.executeCopyImage()
        }
        card.onRightClick = { [weak self] idx, event, sourceView in
            self?.selectCard(at: idx, ensureVisible: false)
            self?.presentContextMenu(for: idx, event: event, in: sourceView)
        }
        card.onBeginDrag = { [weak self] idx, event, sourceView in
            self?.beginCardDragOut(at: idx, event: event, from: sourceView)
        }
        card.onToggleStar = { [weak self] idx in
            self?.toggleStarFromCard(at: idx)
        }
        card.onToggleCheck = { [weak self] idx in
            self?.toggleCheckFromCard(at: idx)
        }
        card.onCheckGesture = { [weak self] idx, flags in
            self?.handleCardCheckGesture(at: idx, modifiers: flags)
        }
        gridDocumentView.addSubview(card)
        return card
    }

    func syncVisibleCards(forceReconfigureExisting: Bool) {
        let range = visibleIndexRange(overscanRows: 1)
        let cardW = currentGridCardWidth

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }

        if !activeCardsByIndex.isEmpty {
            let staleIndices = activeCardsByIndex.keys.filter { !range.contains($0) }
            for idx in staleIndices {
                if let card = activeCardsByIndex.removeValue(forKey: idx) {
                    card.prepareForReuse()
                    reusableCardPool.append(card)
                }
            }
        }

        guard !range.isEmpty else { return }

        var orderMap: [String: Int]?
        func ensureOrderMap() -> [String: Int] {
            if let orderMap { return orderMap }
            var map: [String: Int] = [:]
            map.reserveCapacity(checkedRecordOrder.count)
            for (orderIndex, id) in checkedRecordOrder.enumerated() {
                map[id] = orderIndex + 1
            }
            orderMap = map
            return map
        }
        let showAllCheckboxes = isBatchSelectMode || !checkedRecordOrder.isEmpty

        for index in range {
            let targetFrame = cardFrame(at: index, cardWidth: cardW)
            if let existing = activeCardsByIndex[index] {
                if existing.frame != targetFrame {
                    existing.frame = targetFrame
                }
                if forceReconfigureExisting {
                    let match = matches[index]
                    existing.configure(
                        index: index,
                        match: match,
                        metaText: Self.formatMetaLine(for: match.record),
                        thumbnail: cachedThumbnailImage(for: match.record),
                        isSelected: index == selectedIndex,
                        checkOrder: ensureOrderMap()[match.record.id],
                        isBatchModeActive: isBatchSelectMode,
                        showCheckboxes: showAllCheckboxes,
                        mediaFileExists: cachedMediaFileExists(for: match.record)
                    )
                }
            } else {
                let card = reusableCardPool.popLast() ?? makeCardView()
                if card.frame != targetFrame {
                    card.frame = targetFrame
                }
                card.isHidden = false
                let match = matches[index]
                card.configure(
                    index: index,
                    match: match,
                    metaText: Self.formatMetaLine(for: match.record),
                    thumbnail: cachedThumbnailImage(for: match.record),
                    isSelected: index == selectedIndex,
                    checkOrder: ensureOrderMap()[match.record.id],
                    isBatchModeActive: isBatchSelectMode,
                    showCheckboxes: showAllCheckboxes,
                    mediaFileExists: cachedMediaFileExists(for: match.record)
                )
                activeCardsByIndex[index] = card
            }
        }
    }

    func layoutGrid(preserveScroll: Bool) {
        isUpdatingGridLayout = true
        defer { isUpdatingGridLayout = false }

        let savedScrollOrigin = scrollView.contentView.bounds.origin

        let visibleWidth = max(500, (panel?.frame.width ?? (Spec.panelWidth + Spec.shadowMargin * 2)) - Spec.shadowMargin * 2)
        let cols = Spec.columns
        let cardW = gridCardWidth(for: visibleWidth)
        currentGridCardWidth = cardW
        let cardH = Spec.cardHeight

        let count = matches.count
        let rows = (count + cols - 1) / cols
        let contentHeight = count == 0
            ? max(100, scrollView.contentView.bounds.height)
            : Spec.gridPaddingV * 2 + CGFloat(rows) * cardH + CGFloat(max(0, rows - 1)) * Spec.gridGapV

        let targetDocFrame = NSRect(x: 0, y: 0, width: visibleWidth, height: max(contentHeight, scrollView.bounds.height))
        if gridDocumentView.frame != targetDocFrame {
            gridDocumentView.frame = targetDocFrame
        }

        if preserveScroll {
            let maxY = max(0, gridDocumentView.frame.height - scrollView.contentView.bounds.height)
            let clampedOrigin = NSPoint(x: 0, y: min(savedScrollOrigin.y, maxY))
            scrollView.contentView.scroll(to: clampedOrigin)
            scrollView.reflectScrolledClipView(scrollView.contentView)
        } else {
            scrollView.contentView.scroll(to: .zero)
            scrollView.reflectScrolledClipView(scrollView.contentView)
        }

        syncVisibleCards(forceReconfigureExisting: true)

        if count == 0 {
            emptyStateView.isHidden = false
            emptyStateView.configure(
                hasAnyRecords: !allRecords.isEmpty,
                query: searchField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines),
                hasActiveFilter: hasActiveStructuredFilter
            )
        } else {
            emptyStateView.isHidden = true
        }
    }

    /// 同步阶段取缩略图：本地缓存 → 注入的纯内存查询；绝不在主线程解码磁盘 PNG
    func cachedThumbnailImage(for record: HistoryRecord) -> NSImage? {
        if let cached = thumbnailCache[record.id] {
            return cached
        }
        guard let loaded = callbacks?.cachedThumbnail(record, Spec.thumbMaxSide) else {
            return nil
        }
        thumbnailCache[record.id] = loaded
        return loaded
    }

    /// 按需缩略图管线：仅加载可视区 + 上下 2 行预取窗口（≤18 张），首屏可见优先，并发 ≤4
    func scheduleVisibleThumbnailsLoad() {
        guard isVisible, activeTab == .visual, callbacks != nil, !matches.isEmpty else { return }
        let prefetchRange = visibleIndexRange(overscanRows: 2)
        guard !prefetchRange.isEmpty else { return }
        let visibleRange = visibleIndexRange(overscanRows: 0)

        var desiredIDs = Set<String>()
        var visibleMissing: [HistoryRecord] = []
        var overscanMissing: [HistoryRecord] = []

        for index in prefetchRange {
            let record = matches[index].record
            guard desiredIDs.insert(record.id).inserted else { continue }
            guard thumbnailCache[record.id] == nil else { continue }
            guard !inFlightThumbnailIDs.contains(record.id) else { continue }
            if visibleRange.contains(index) {
                visibleMissing.append(record)
            } else {
                overscanMissing.append(record)
            }
        }

        pendingThumbnailRecords = visibleMissing + overscanMissing

        for (id, task) in thumbnailLoadTasks where !desiredIDs.contains(id) {
            task.cancel()
            thumbnailLoadTasks.removeValue(forKey: id)
            inFlightThumbnailIDs.remove(id)
        }

        pumpThumbnailQueue(epoch: presentationEpoch)
    }

    private func pumpThumbnailQueue(epoch: Int) {
        let maxConcurrent = 4
        while inFlightThumbnailIDs.count < maxConcurrent, !pendingThumbnailRecords.isEmpty {
            let record = pendingThumbnailRecords.removeFirst()
            let recordID = record.id
            guard thumbnailCache[recordID] == nil,
                  !inFlightThumbnailIDs.contains(recordID) else { continue }
            inFlightThumbnailIDs.insert(recordID)
            let task = Task { [weak self] in
                guard let self else { return }
                await self.loadAndApplyThumbnail(record, epoch: epoch)
                if !Task.isCancelled {
                    self.inFlightThumbnailIDs.remove(recordID)
                    self.thumbnailLoadTasks.removeValue(forKey: recordID)
                    if self.isVisible, self.presentationEpoch == epoch, self.activeTab == .visual {
                        self.pumpThumbnailQueue(epoch: epoch)
                    }
                }
            }
            thumbnailLoadTasks[recordID] = task
        }
    }

    func cancelAllThumbnailLoads() {
        for task in thumbnailLoadTasks.values {
            task.cancel()
        }
        thumbnailLoadTasks.removeAll(keepingCapacity: false)
        inFlightThumbnailIDs.removeAll(keepingCapacity: false)
        pendingThumbnailRecords.removeAll(keepingCapacity: false)
    }

    /// 单个缩略图加载单元：取图与落图都在 MainActor，NSImage 不跨 actor
    func loadAndApplyThumbnail(_ record: HistoryRecord, epoch: Int) async {
        guard let callbacks, !Task.isCancelled else { return }
        guard let image = await callbacks.loadThumbnailAsync(record, Spec.thumbMaxSide) else { return }
        guard !Task.isCancelled else { return }
        applyLoadedThumbnail(image, recordID: record.id, epoch: epoch)
    }

    /// 补图落地：epoch / 展示态双重校验（允许面板淡入前 45ms 预热栅栏提前落图）
    func applyLoadedThumbnail(_ image: NSImage, recordID: String, epoch: Int) {
        guard isPresented, presentationEpoch == epoch else { return }
        thumbnailCache[recordID] = image
        guard let index = matches.firstIndex(where: { $0.record.id == recordID }),
              let card = activeCardsByIndex[index],
              !card.isHidden else { return }
        card.updateThumbnail(image, forRecordID: recordID)
    }

    func selectCard(at newIndex: Int, ensureVisible: Bool) {
        guard matches.indices.contains(newIndex) else { return }
        let oldIndex = selectedIndex
        selectedIndex = newIndex

        if let oldIndex {
            activeCardsByIndex[oldIndex]?.setSelected(false)
        }
        if ensureVisible {
            scrollCardToVisible(at: newIndex)
            syncVisibleCards(forceReconfigureExisting: false)
        }
        activeCardsByIndex[newIndex]?.setSelected(true)
        updateFooterActionButtons()
    }

    func scrollCardToVisible(at index: Int) {
        guard matches.indices.contains(index) else { return }
        let targetFrame = cardFrame(at: index, cardWidth: currentGridCardWidth).insetBy(dx: 0, dy: -8)
        let clipBounds = scrollView.contentView.bounds
        var targetOrigin = clipBounds.origin

        if targetFrame.minY < clipBounds.minY {
            targetOrigin.y = max(0, targetFrame.minY)
        } else if targetFrame.maxY > clipBounds.maxY {
            let maxOriginY = max(0, gridDocumentView.frame.height - clipBounds.height)
            targetOrigin.y = min(maxOriginY, targetFrame.maxY - clipBounds.height)
        } else {
            return
        }

        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.14
            ctx.timingFunction = DesignTokens.Motion.easeOutStrong
            scrollView.contentView.animator().setBoundsOrigin(targetOrigin)
        }
        scrollView.reflectScrolledClipView(scrollView.contentView)
    }

    var isBatchFooterVisible: Bool {
        activeTab == .visual && (isBatchSelectMode || !checkedRecordOrder.isEmpty)
    }

    func updateFooterActionButtons() {
        let showBatch = isBatchFooterVisible
        batchFooterView.isHidden = !showBatch
        hintsStack?.isHidden = showBatch
        actionsStack.isHidden = showBatch

        if showBatch {
            let checkedCount = checkedRecordOrder.count
            let checkedSet = Set(checkedRecordOrder)
            let allVisibleChecked = !matches.isEmpty && matches.allSatisfy { checkedSet.contains($0.record.id) }

            batchStatusLabel.stringValue = checkedCount > 0
                ? "已选 \(checkedCount) 项"
                : "点击卡片勾选，按住右侧按钮即可批量拖出"

            batchSelectAllButton.update(
                title: allVisibleChecked ? "取消全选" : "全选",
                symbol: allVisibleChecked ? "checkmark.circle.fill" : "checkmark.circle"
            )
            batchSelectAllButton.isEnabled = !matches.isEmpty
            batchSelectAllButton.toolTip = allVisibleChecked ? "取消全选当前列表 (⌘A)" : "全选当前列表 (⌘A)"

            batchClearButton.isHidden = checkedCount == 0
            batchDeleteButton.isHidden = checkedCount == 0
            batchDragButton.update(count: checkedCount)
            batchDoneButton.toolTip = "退出多选并清空勾选 (Esc)"
            return
        }

        if activeTab == .text {
            footerReopenButton.isHidden = true
            if let selectedText = selectedTextMatch?.record {
                let isStarred = selectedText.isStarred
                footerPinButton.update(
                    title: isStarred ? "取消星标" : "星标",
                    symbol: isStarred ? "star.fill" : "star"
                )
                footerPinButton.isHidden = false
                footerPinButton.isEnabled = true
                footerPinButton.toolTip = isStarred ? "取消星标 (⌘S)" : "星标置顶 (⌘S)"

                let canDirect = callbacks?.textCallbacks?.canDirectPaste() ?? false
                let prefersDirect = callbacks?.textCallbacks?.prefersDirectPaste() ?? false
                let directPaste = canDirect && prefersDirect
                footerCopyTextButton.update(
                    title: directPaste ? "粘贴" : "复制",
                    symbol: "doc.on.doc"
                )
                footerCopyTextButton.isHidden = false
                footerCopyTextButton.isEnabled = true
                footerCopyTextButton.toolTip = directPaste ? "直接粘贴到原窗口 (↵)" : "复制文本 (↵)"

                footerActionDivider.isHidden = false
                rebuildHintsIfNeeded(mode: .text(directPaste: directPaste))
            } else {
                footerPinButton.isHidden = true
                footerCopyTextButton.isHidden = true
                footerActionDivider.isHidden = true
                rebuildHintsIfNeeded(mode: .textEmpty)
            }

            footerCleanButton?.isEnabled = !allTextRecords.isEmpty
            footerCleanButton?.toolTip = "清理文本历史"
            return
        }

        let settings = AppCoordinatorShared.coordinator?.settings ?? AppSettings.defaultSettings
        let selectedRecord = selectedMatch?.record

        if let selectedRecord, selectedRecord.isMediaRecording {
            footerReopenButton.update(title: "打开", symbol: "play.circle")
            footerReopenButton.isHidden = false
            footerReopenButton.isEnabled = true
            footerReopenButton.toolTip = "打开预览 / 裁剪 (\(HotkeySpec.compactDisplay(settings.spotlightHotkey(for: "copyImage"))))"

            footerPinButton.update(title: "复制文件", symbol: "doc.on.doc")
            footerPinButton.isHidden = false
            footerPinButton.isEnabled = true
            footerPinButton.toolTip = "复制文件 (\(HotkeySpec.compactDisplay(settings.spotlightHotkey(for: "copyOCR"))))"

            footerCopyTextButton.update(title: "访达", symbol: "folder")
            footerCopyTextButton.isHidden = false
            footerCopyTextButton.isEnabled = true
            footerCopyTextButton.toolTip = "在访达中显示"

            footerActionDivider.isHidden = false
            rebuildHintsIfNeeded(mode: .recording)
        } else if let selectedRecord {
            footerReopenButton.update(title: "重编", symbol: "pencil.and.outline")
            footerReopenButton.isHidden = false
            footerReopenButton.isEnabled = true
            footerReopenButton.toolTip = "重新编辑 (\(HotkeySpec.compactDisplay(settings.spotlightHotkey(for: "reopenEdit"))))"

            footerPinButton.update(title: "贴图", symbol: "pin")
            footerPinButton.isHidden = false
            footerPinButton.isEnabled = true
            footerPinButton.toolTip = "贴图到桌面 (\(HotkeySpec.compactDisplay(settings.spotlightHotkey(for: "pin"))))"

            let hasOCR = !selectedRecord.ocrText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            footerCopyTextButton.update(title: "复制文字", symbol: "text.viewfinder")
            footerCopyTextButton.isHidden = !hasOCR
            footerCopyTextButton.isEnabled = hasOCR
            footerCopyTextButton.toolTip = hasOCR
                ? "复制识别文字 (\(HotkeySpec.compactDisplay(settings.spotlightHotkey(for: "copyOCR"))))"
                : nil

            footerActionDivider.isHidden = false
            rebuildHintsIfNeeded(mode: .image)
        } else {
            footerReopenButton.isHidden = true
            footerPinButton.isHidden = true
            footerCopyTextButton.isHidden = true
            footerActionDivider.isHidden = true
            rebuildHintsIfNeeded(mode: .empty)
        }

        // 清理：库里有东西才亮（菜单项再按各自计数单独置灰）
        footerCleanButton?.isEnabled = !allRecords.isEmpty
        footerCleanButton?.toolTip = "清理历史记录"
    }

    // MARK: - 动作执行

    func clearSearchTapped() {
        searchField.stringValue = ""
        // 「清空搜索」同时复位当前模式的胶囊过滤态（否则用户会以为清空无效）
        switch activeTab {
        case .visual:
            activeSourceApp = nil
            starredChipActive = false
            recordingsChipActive = false
        case .text:
            textActiveSourceApp = nil
            textStarredChipActive = false
            textActiveKind = nil
        }
        applySearch(query: "", preferredRecordID: nil, preserveScroll: false)
        focusSearchField()
    }

    // MARK: - 胶囊栏：全部 / ★ 星标 / 录屏或类型 / 高频来源 App

    func rebuildFilterChips() {
        guard let filterBar else { return }
        switch activeTab {
        case .visual:
            filterBar.apply(visualFilterChipModels())
        case .text:
            filterBar.apply(textFilterChipModels())
        }
    }

    func visualFilterChipModels() -> [SpotlightFilterChipModel] {
        let starredCount = allRecords.reduce(0) { $0 + ($1.isStarred ? 1 : 0) }
        let recordingsCount = allRecords.reduce(0) { $0 + ($1.isMediaRecording ? 1 : 0) }
        let facets: [HistoryAppFacet] = callbacks?.appFacetsProvider?()
            ?? HistorySearch.appFacets(from: allRecords, limit: Spec.maxAppChips)

        let query = searchField.stringValue
        let typedApps = Self.appTokens(in: query)
        let wantsStar = Self.queryRequestsStar(query)
        let wantsRec = Self.queryRequestsRecordings(query)

        var models: [SpotlightFilterChipModel] = [
            SpotlightFilterChipModel(
                kind: .all,
                title: "全部",
                count: nil,
                isSelected: !hasActiveVisualFilter,
                isHighlighted: false
            ),
            SpotlightFilterChipModel(
                kind: .starred,
                title: "★ 星标",
                count: starredCount,
                isSelected: starredChipActive,
                isHighlighted: wantsStar
            ),
        ]
        if recordingsCount > 0 || recordingsChipActive {
            models.append(
                SpotlightFilterChipModel(
                    kind: .recordings,
                    title: "录屏",
                    count: recordingsCount,
                    isSelected: recordingsChipActive,
                    isHighlighted: wantsRec
                )
            )
        }
        for facet in facets.prefix(Spec.maxAppChips) {
            models.append(
                SpotlightFilterChipModel(
                    kind: .app(facet.appName),
                    title: facet.appName,
                    count: facet.count,
                    isSelected: activeSourceApp?.caseInsensitiveCompare(facet.appName) == .orderedSame,
                    // 输入 `@chr` 时对应胶囊同步高亮，反馈清晰
                    isHighlighted: typedApps.contains {
                        facet.appName.localizedCaseInsensitiveContains($0)
                    }
                )
            )
        }
        return models
    }

    func textFilterChipModels() -> [SpotlightFilterChipModel] {
        let starredCount = allTextRecords.reduce(0) { $0 + ($1.isStarred ? 1 : 0) }
        let facets: [TextClipboardAppFacet] = callbacks?.textCallbacks?.appFacetsProvider?()
            ?? TextClipboardSearch.appFacets(from: allTextRecords, limit: 4)

        let query = searchField.stringValue
        let typedApps = Self.appTokens(in: query)
        let wantsStar = Self.queryRequestsStar(query)
        let typedKinds = Self.textKindTokens(in: query)

        var models: [SpotlightFilterChipModel] = [
            SpotlightFilterChipModel(
                kind: .all,
                title: "全部",
                count: nil,
                isSelected: !hasActiveTextFilter,
                isHighlighted: false
            ),
            SpotlightFilterChipModel(
                kind: .starred,
                title: "★ 星标",
                count: starredCount,
                isSelected: textStarredChipActive,
                isHighlighted: wantsStar
            ),
        ]

        let displayKinds: [TextClipboardKind] = [.url, .code, .ocr, .color]
        for kind in displayKinds {
            let count = allTextRecords.reduce(0) { $0 + ($1.kind == kind ? 1 : 0) }
            if count > 0 || textActiveKind == kind {
                models.append(
                    SpotlightFilterChipModel(
                        kind: .textKind(kind),
                        title: kind.label,
                        count: count,
                        isSelected: textActiveKind == kind,
                        isHighlighted: typedKinds.contains(kind)
                    )
                )
            }
        }

        for facet in facets.prefix(4) {
            models.append(
                SpotlightFilterChipModel(
                    kind: .app(facet.appName),
                    title: facet.appName,
                    count: facet.count,
                    isSelected: textActiveSourceApp?.caseInsensitiveCompare(facet.appName) == .orderedSame,
                    isHighlighted: typedApps.contains {
                        facet.appName.localizedCaseInsensitiveContains($0)
                    }
                )
            )
        }
        return models
    }

    func handleFilterChipTap(_ kind: SpotlightFilterChipModel.Kind) {
        switch activeTab {
        case .visual:
            switch kind {
            case .all:
                activeSourceApp = nil
                starredChipActive = false
                recordingsChipActive = false
            case .starred:
                starredChipActive.toggle()
            case .recordings:
                recordingsChipActive.toggle()
            case .textKind:
                break
            case .app(let name):
                if let current = activeSourceApp, current.caseInsensitiveCompare(name) == .orderedSame {
                    activeSourceApp = nil
                } else {
                    activeSourceApp = name
                }
            }
            let preferred = selectedMatch?.record.id
            applySearch(query: searchField.stringValue, preferredRecordID: preferred, preserveScroll: false)
            focusSearchFieldKeepingCursor()
            Log.event(.history, "spotlight.filter.chip", [
                "starred": "\(starredChipActive)",
                "recordings": "\(recordingsChipActive)",
                "app": activeSourceApp ?? "-",
                "hits": "\(matches.count)",
            ])

        case .text:
            switch kind {
            case .all:
                textActiveSourceApp = nil
                textStarredChipActive = false
                textActiveKind = nil
            case .starred:
                textStarredChipActive.toggle()
            case .textKind(let textKind):
                textActiveKind = (textActiveKind == textKind) ? nil : textKind
            case .recordings:
                break
            case .app(let name):
                if let current = textActiveSourceApp, current.caseInsensitiveCompare(name) == .orderedSame {
                    textActiveSourceApp = nil
                } else {
                    textActiveSourceApp = name
                }
            }
            let preferred = selectedTextMatch?.record.id
            applySearch(query: searchField.stringValue, preferredRecordID: preferred, preserveScroll: false)
            focusSearchFieldKeepingCursor()
            Log.event(.history, "spotlight.text.filter.chip", [
                "starred": "\(textStarredChipActive)",
                "kind": textActiveKind?.rawValue ?? "-",
                "app": textActiveSourceApp ?? "-",
                "hits": "\(textMatches.count)",
            ])
        }
    }

    /// 解析查询串里的 `@App` token（仅用于胶囊高亮，过滤真判定在 Core）
    static func appTokens(in query: String) -> [String] {
        query.split(whereSeparator: \.isWhitespace).compactMap { raw in
            let token = String(raw)
            guard token.hasPrefix("@") else { return nil }
            let name = token.dropFirst().trimmingCharacters(in: .whitespacesAndNewlines)
            let lower = name.lowercased()
            guard !name.isEmpty,
                  lower != "star", name != "星标",
                  lower != "rec", name != "录屏", lower != "video", lower != "gif",
                  lower != "url", name != "链接",
                  lower != "code", name != "代码",
                  lower != "ocr",
                  lower != "color", name != "色值" else { return nil }
            return name
        }
    }

    static func textKindTokens(in query: String) -> Set<TextClipboardKind> {
        var result: Set<TextClipboardKind> = []
        for raw in query.split(whereSeparator: \.isWhitespace) {
            let token = String(raw)
            guard token.hasPrefix("@") else { continue }
            let name = token.dropFirst().trimmingCharacters(in: .whitespacesAndNewlines)
            let lower = name.lowercased()
            if lower == "url" || name == "链接" {
                result.insert(.url)
            } else if lower == "code" || name == "代码" {
                result.insert(.code)
            } else if lower == "ocr" {
                result.insert(.ocr)
            } else if lower == "color" || name == "色值" {
                result.insert(.color)
            }
        }
        return result
    }

    static func queryRequestsStar(_ query: String) -> Bool {
        query.split(whereSeparator: \.isWhitespace).contains { raw in
            let token = String(raw)
            guard token.hasPrefix("@") else { return false }
            let name = token.dropFirst().trimmingCharacters(in: .whitespacesAndNewlines)
            return name.lowercased() == "star" || name == "星标"
        }
    }

    static func queryRequestsRecordings(_ query: String) -> Bool {
        query.split(whereSeparator: \.isWhitespace).contains { raw in
            let token = String(raw)
            guard token.hasPrefix("@") else { return false }
            let name = token.dropFirst().trimmingCharacters(in: .whitespacesAndNewlines)
            let lower = name.lowercased()
            return lower == "rec" || name == "录屏" || lower == "video" || lower == "gif"
        }
    }

}
