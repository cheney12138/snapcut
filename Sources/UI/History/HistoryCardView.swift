import AppKit
import Carbon.HIToolbox

// MARK: - 历史截图网格卡片

@MainActor
final class HistoryCardView: NSView {
    /// 起拖位移阈值：< 6pt 算单击（选卡片/切换勾选），≥ 6pt 算拖出文件
    private static let dragThreshold: CGFloat = 6

    var onSelect: ((Int) -> Void)?
    var onDoubleClick: ((Int) -> Void)?
    var onRightClick: ((Int, NSEvent, NSView) -> Void)?
    /// 拖出：位移 ≥6pt 时交给面板拿记录文件路径并发起原生文件拖拽
    var onBeginDrag: ((Int, NSEvent, NSView) -> Void)?
    /// 星标按钮点击：只切星标，不触发拖出/双击
    var onToggleStar: ((Int) -> Void)?
    /// 左上角勾选圆钮点击：只切换勾选，不触发拖出/双击
    var onToggleCheck: ((Int) -> Void)?
    /// 多选态点击 / ⌘+Click / ⇧+Click 手势
    var onCheckGesture: ((Int, NSEvent.ModifierFlags) -> Void)?

    /// 滚动期间静音 hover 重绘（避免滑过卡片密集触发 corner button 与视觉态重算）
    var isScrollHoverSuppressed: (() -> Bool)?
    /// 按下点（卡片坐标）与按下事件（起拖热点用）
    private var pressOrigin: CGPoint?
    private var pressEvent: NSEvent?
    private var dragStarted = false
    private var pendingCheckClickFlags: NSEvent.ModifierFlags?

    private var index: Int = 0
    private var currentRecordID: String?
    private var isSelectedCard = false
    private var checkOrder: Int?
    private var isBatchModeActive = false
    private var showsAllCheckboxes = false
    private var isHovered = false
    private var trackingArea: NSTrackingArea?

    private let thumbContainer = NSView()
    private let thumbContentView = NSView()
    private var currentThumbnailImage: NSImage?
    private var lastAppTitle: String?
    private var lastMetaText: String?
    private var lastSnippetCacheKey: SnippetCacheKey?

    private struct SnippetCacheKey: Equatable {
        let recordID: String
        let snippet: String?
        let terms: [String]
        let fallbackTitle: String?
        let isMediaRecording: Bool
        let mediaKindRaw: String
        let mediaFilename: String?
    }
    private let editableBadge = NSView()
    private let editableLabel = NSTextField(labelWithString: "✎ 可重编")
    private let mediaBadge = NSView()
    private let mediaBadgeLabel = NSTextField(labelWithString: "")
    private let checkButton = SpotlightCheckButton()
    private let starButton = SpotlightStarButton()
    private let appLabel = NSTextField(labelWithString: "")
    private let metaLabel = NSTextField(labelWithString: "")
    private let snippetLabel = NSTextField(wrappingLabelWithString: "")

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        layer?.cornerRadius = DesignTokens.Radius.lg

        buildSubviews()
        applyVisualState()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("HistoryCardView 只走代码创建") }

    private func buildSubviews() {
        thumbContainer.wantsLayer = true
        thumbContainer.layerContentsRedrawPolicy = .onSetNeedsDisplay
        thumbContainer.layer?.cornerRadius = DesignTokens.Radius.sm
        thumbContainer.layer?.masksToBounds = true
        thumbContainer.layer?.borderWidth = 0.5
        thumbContainer.translatesAutoresizingMaskIntoConstraints = false
        addSubview(thumbContainer)

        thumbContentView.wantsLayer = true
        thumbContentView.layerContentsRedrawPolicy = .onSetNeedsDisplay
        thumbContentView.layer?.contentsGravity = .resizeAspect
        thumbContentView.layer?.magnificationFilter = .trilinear
        thumbContentView.layer?.minificationFilter = .trilinear
        thumbContentView.translatesAutoresizingMaskIntoConstraints = false
        thumbContainer.addSubview(thumbContentView)

        editableBadge.wantsLayer = true
        editableBadge.layer?.cornerRadius = 9
        editableBadge.layer?.borderWidth = 0.5
        editableBadge.layer?.backgroundColor = DesignTokens.capsuleDark.cgColor
        editableBadge.layer?.borderColor = NSColor.white.withAlphaComponent(0.22).cgColor
        editableBadge.translatesAutoresizingMaskIntoConstraints = false
        thumbContainer.addSubview(editableBadge)

        editableLabel.font = NSFont.systemFont(ofSize: 9.5, weight: .semibold)
        editableLabel.textColor = NSColor.white.withAlphaComponent(0.95)
        editableLabel.translatesAutoresizingMaskIntoConstraints = false
        editableBadge.addSubview(editableLabel)

        mediaBadge.wantsLayer = true
        mediaBadge.layer?.cornerRadius = 6
        mediaBadge.layer?.borderWidth = 0.5
        mediaBadge.layer?.backgroundColor = NSColor(srgbRed: 18/255.0, green: 18/255.0, blue: 22/255.0, alpha: 0.78).cgColor
        mediaBadge.layer?.borderColor = NSColor.white.withAlphaComponent(0.24).cgColor
        mediaBadge.isHidden = true
        mediaBadge.translatesAutoresizingMaskIntoConstraints = false
        thumbContainer.addSubview(mediaBadge)

        mediaBadgeLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .semibold)
        mediaBadgeLabel.textColor = NSColor.white.withAlphaComponent(0.96)
        mediaBadgeLabel.translatesAutoresizingMaskIntoConstraints = false
        mediaBadge.addSubview(mediaBadgeLabel)

        appLabel.font = NSFont.systemFont(ofSize: 12, weight: .semibold)
        appLabel.textColor = DesignTokens.label1
        appLabel.lineBreakMode = .byTruncatingTail
        appLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        appLabel.translatesAutoresizingMaskIntoConstraints = false
        addSubview(appLabel)

        metaLabel.font = DesignTokens.Font.monoDigit(10.5)
        metaLabel.textColor = DesignTokens.label3
        metaLabel.alignment = .right
        metaLabel.lineBreakMode = .byTruncatingHead
        metaLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        metaLabel.translatesAutoresizingMaskIntoConstraints = false
        addSubview(metaLabel)

        snippetLabel.maximumNumberOfLines = 2
        snippetLabel.lineBreakMode = .byTruncatingTail
        snippetLabel.cell?.truncatesLastVisibleLine = true
        snippetLabel.isSelectable = false
        snippetLabel.translatesAutoresizingMaskIntoConstraints = false
        addSubview(snippetLabel)

        // 勾选圆钮 & 星标按钮最后加：保证在缩略图之上（hitTest 优先命中）
        checkButton.translatesAutoresizingMaskIntoConstraints = false
        checkButton.onTap = { [weak self] in
            guard let self else { return }
            self.onToggleCheck?(self.index)
        }
        addSubview(checkButton)

        starButton.translatesAutoresizingMaskIntoConstraints = false
        starButton.onTap = { [weak self] in
            guard let self else { return }
            self.onToggleStar?(self.index)
        }
        addSubview(starButton)

        NSLayoutConstraint.activate([
            thumbContainer.topAnchor.constraint(equalTo: topAnchor, constant: 8),
            thumbContainer.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            thumbContainer.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            thumbContainer.heightAnchor.constraint(equalToConstant: 114),

            thumbContentView.topAnchor.constraint(equalTo: thumbContainer.topAnchor, constant: 2),
            thumbContentView.bottomAnchor.constraint(equalTo: thumbContainer.bottomAnchor, constant: -2),
            thumbContentView.leadingAnchor.constraint(equalTo: thumbContainer.leadingAnchor, constant: 2),
            thumbContentView.trailingAnchor.constraint(equalTo: thumbContainer.trailingAnchor, constant: -2),

            // 「✎ 可重编」置于左下角，与右下角 mediaBadge 对称，左上角让给勾选圆钮
            editableBadge.bottomAnchor.constraint(equalTo: thumbContainer.bottomAnchor, constant: -6),
            editableBadge.leadingAnchor.constraint(equalTo: thumbContainer.leadingAnchor, constant: 6),
            editableBadge.heightAnchor.constraint(equalToConstant: 18),

            editableLabel.leadingAnchor.constraint(equalTo: editableBadge.leadingAnchor, constant: 6),
            editableLabel.trailingAnchor.constraint(equalTo: editableBadge.trailingAnchor, constant: -6),
            editableLabel.centerYAnchor.constraint(equalTo: editableBadge.centerYAnchor),

            mediaBadge.trailingAnchor.constraint(equalTo: thumbContainer.trailingAnchor, constant: -6),
            mediaBadge.bottomAnchor.constraint(equalTo: thumbContainer.bottomAnchor, constant: -6),
            mediaBadge.heightAnchor.constraint(equalToConstant: 18),

            mediaBadgeLabel.leadingAnchor.constraint(equalTo: mediaBadge.leadingAnchor, constant: 6),
            mediaBadgeLabel.trailingAnchor.constraint(equalTo: mediaBadge.trailingAnchor, constant: -6),
            mediaBadgeLabel.centerYAnchor.constraint(equalTo: mediaBadge.centerYAnchor),

            appLabel.topAnchor.constraint(equalTo: thumbContainer.bottomAnchor, constant: 7),
            appLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 9),
            appLabel.trailingAnchor.constraint(lessThanOrEqualTo: metaLabel.leadingAnchor, constant: -6),

            metaLabel.centerYAnchor.constraint(equalTo: appLabel.centerYAnchor),
            metaLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -9),

            snippetLabel.topAnchor.constraint(equalTo: appLabel.bottomAnchor, constant: 3),
            snippetLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 9),
            snippetLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -9),
            snippetLabel.bottomAnchor.constraint(lessThanOrEqualTo: bottomAnchor, constant: -6),

            checkButton.topAnchor.constraint(equalTo: topAnchor, constant: 14),
            checkButton.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14),
            checkButton.widthAnchor.constraint(equalToConstant: 22),
            checkButton.heightAnchor.constraint(equalToConstant: 22),

            starButton.topAnchor.constraint(equalTo: topAnchor, constant: 14),
            starButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -14),
            starButton.widthAnchor.constraint(equalToConstant: 22),
            starButton.heightAnchor.constraint(equalToConstant: 22),
        ])
    }

    func configure(
        index: Int,
        match: HistorySearchMatch,
        metaText: String,
        thumbnail: NSImage?,
        isSelected: Bool,
        checkOrder: Int?,
        isBatchModeActive: Bool,
        showCheckboxes: Bool,
        mediaFileExists: Bool = true
    ) {
        self.index = index
        self.isSelectedCard = isSelected
        self.checkOrder = checkOrder
        self.isBatchModeActive = isBatchModeActive
        self.showsAllCheckboxes = showCheckboxes
        let record = match.record

        if currentRecordID != record.id {
            // 卡片复用：换了记录必须先清掉上一张图，否则异步补图会串图
            currentRecordID = record.id
            applyThumbnailImage(thumbnail)
        } else if currentThumbnailImage == nil, let thumbnail {
            // 同一条记录：已有异步补上的图就保留，避免回退成占位
            applyThumbnailImage(thumbnail)
        }

        editableBadge.isHidden = !record.hasEditableAnnotations
        configureMediaBadge(for: record, fileExists: mediaFileExists)
        checkButton.setCheckOrder(checkOrder, animated: false)
        checkButton.setBatchModeActive(showsAllCheckboxes, animated: false)
        checkButton.setCardHovered(isHovered, animated: false)
        starButton.setStarred(record.isStarred, animated: false)
        starButton.setCardHovered(isHovered, animated: false)

        let sourceTitle = record.sourceApp?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedAppTitle: String
        if let sourceTitle, !sourceTitle.isEmpty {
            resolvedAppTitle = sourceTitle
        } else if record.isMediaRecording {
            resolvedAppTitle = record.mediaKind == .gif ? "GIF 录制" : "屏幕录制"
        } else {
            resolvedAppTitle = "截图"
        }
        if lastAppTitle != resolvedAppTitle {
            lastAppTitle = resolvedAppTitle
            appLabel.stringValue = resolvedAppTitle
        }
        if lastMetaText != metaText {
            lastMetaText = metaText
            metaLabel.stringValue = metaText
        }

        let trimmedTitle = record.windowTitle?.trimmingCharacters(in: .whitespacesAndNewlines)
        let mediaFilename = record.mediaFileURL?.lastPathComponent
        let snippetKey = SnippetCacheKey(
            recordID: record.id,
            snippet: match.matchedSnippet,
            terms: match.matchedTerms,
            fallbackTitle: trimmedTitle,
            isMediaRecording: record.isMediaRecording,
            mediaKindRaw: record.mediaKind.rawValue,
            mediaFilename: mediaFilename
        )
        if lastSnippetCacheKey != snippetKey {
            lastSnippetCacheKey = snippetKey
            if let snippet = match.matchedSnippet, !snippet.isEmpty {
                snippetLabel.attributedStringValue = Self.highlightedSnippet(
                    snippet,
                    terms: match.matchedTerms
                )
            } else if let title = trimmedTitle, !title.isEmpty {
                snippetLabel.attributedStringValue = NSAttributedString(
                    string: title,
                    attributes: [
                        .font: NSFont.systemFont(ofSize: 11.5),
                        .foregroundColor: DesignTokens.label3,
                    ]
                )
            } else if record.isMediaRecording {
                let fallbackText = mediaFilename
                    ?? (record.mediaKind == .gif ? "GIF 动图" : "MP4 录屏")
                snippetLabel.attributedStringValue = NSAttributedString(
                    string: fallbackText,
                    attributes: [
                        .font: NSFont.systemFont(ofSize: 11.5),
                        .foregroundColor: DesignTokens.label3,
                    ]
                )
            } else {
                snippetLabel.attributedStringValue = NSAttributedString(
                    string: "无识别文字",
                    attributes: [
                        .font: NSFont.systemFont(ofSize: 11),
                        .foregroundColor: DesignTokens.label3,
                    ]
                )
            }
        }

        applyVisualState()
    }

    private func configureMediaBadge(for record: HistoryRecord, fileExists: Bool) {
        guard record.isMediaRecording else {
            if !mediaBadge.isHidden { mediaBadge.isHidden = true }
            return
        }
        if mediaBadge.isHidden { mediaBadge.isHidden = false }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        if !fileExists {
            mediaBadge.layer?.backgroundColor = NSColor(srgbRed: 0.45, green: 0.16, blue: 0.16, alpha: 0.84).cgColor
            mediaBadge.layer?.borderColor = NSColor.white.withAlphaComponent(0.28).cgColor
            mediaBadgeLabel.stringValue = record.mediaKind == .gif ? "GIF · 已移动" : "文件已移动"
            return
        }
        mediaBadge.layer?.backgroundColor = NSColor(srgbRed: 18/255.0, green: 18/255.0, blue: 22/255.0, alpha: 0.78).cgColor
        mediaBadge.layer?.borderColor = NSColor.white.withAlphaComponent(0.24).cgColor
        switch record.mediaKind {
        case .video:
            let durationText = RecordingGeometry.formatDuration(record.mediaDuration ?? 0)
            mediaBadgeLabel.stringValue = "▶ \(durationText)"
        case .gif:
            if let bytes = record.mediaFileSizeBytes, bytes > 0 {
                mediaBadgeLabel.stringValue = "GIF · \(RecordingGeometry.formatBytes(bytes))"
            } else {
                mediaBadgeLabel.stringValue = "GIF"
            }
        case .image:
            mediaBadge.isHidden = true
        }
    }

    func setSelected(_ selected: Bool) {
        guard isSelectedCard != selected else { return }
        isSelectedCard = selected
        applyVisualState()
    }

    func setCheckState(order: Int?, batchModeActive: Bool, showCheckboxes: Bool) {
        let wasChecked = (checkOrder != nil)
        let wasShowingCheckboxes = showsAllCheckboxes
        checkOrder = order
        isBatchModeActive = batchModeActive
        showsAllCheckboxes = showCheckboxes
        checkButton.setCheckOrder(order)
        checkButton.setBatchModeActive(showCheckboxes)
        if wasChecked != (order != nil) || wasShowingCheckboxes != showCheckboxes {
            applyVisualState()
        }
    }

    /// 回收进复用池前干净复位可见性与瞬态交互态（不销毁对象）
    override func prepareForReuse() {
        super.prepareForReuse()
        isHidden = true
        pressOrigin = nil
        pressEvent = nil
        dragStarted = false
        pendingCheckClickFlags = nil
        clearHoverState()
    }

    /// 面板收起时释放缩略图解码位图，避免常驻内存
    func clearThumbnail() {
        applyThumbnailImage(nil)
        currentRecordID = nil
        lastAppTitle = nil
        lastMetaText = nil
        lastSnippetCacheKey = nil
    }

    /// 异步补图落到卡片：只有仍展示同一条记录时才换图（防止复用卡片串图）
    func updateThumbnail(_ image: NSImage, forRecordID id: String) {
        guard currentRecordID == id else { return }
        guard currentThumbnailImage !== image else { return }
        applyThumbnailImage(image)
    }

    private func applyThumbnailImage(_ image: NSImage?) {
        currentThumbnailImage = image
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        guard let layer = thumbContentView.layer else { return }
        guard let image else {
            layer.contents = nil
            return
        }
        layer.contentsScale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
        if let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil) {
            layer.contents = cgImage
        } else {
            layer.contents = image
        }
    }

    /// 无动画复位卡片及两个角钮的悬停态（用于滚动开始或复用回收）
    func clearHoverState() {
        let hadHover = isHovered
        isHovered = false
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        checkButton.clearHoverState()
        starButton.clearHoverState()
        if hadHover && !isSelectedCard && checkOrder == nil {
            applyVisualState()
        }
    }

    /// 滚动结束时仅对指针正下方的那 1 张可见卡片恢复悬停态
    func refreshHoverForWindowPoint(_ windowPoint: NSPoint) {
        guard !isHidden else { return }
        let local = convert(windowPoint, from: nil)
        let shouldHover = bounds.contains(local)
        guard isHovered != shouldHover else { return }
        isHovered = shouldHover
        checkButton.setCardHovered(shouldHover, animated: true)
        starButton.setCardHovered(shouldHover, animated: true)
        if !isSelectedCard && checkOrder == nil {
            applyVisualState()
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if currentThumbnailImage != nil, let scale = window?.backingScaleFactor {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            thumbContentView.layer?.contentsScale = scale
            CATransaction.commit()
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        addCursorRect(bounds, cursor: .pointingHand)
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !isHidden else { return nil }
        let local = convert(point, from: superview)
        guard bounds.contains(local) else { return nil }
        if let hit = checkButton.hitTest(local) {
            return hit
        }
        if let hit = starButton.hitTest(local) {
            return hit
        }
        return self
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyVisualState()
    }

    override func mouseEntered(with event: NSEvent) {
        if isScrollHoverSuppressed?() == true { return }
        guard !isHovered else { return }
        isHovered = true
        checkButton.setCardHovered(true)
        starButton.setCardHovered(true)
        if !isSelectedCard && checkOrder == nil { applyVisualState() }
    }

    override func mouseExited(with event: NSEvent) {
        if isScrollHoverSuppressed?() == true { return }
        guard isHovered else { return }
        isHovered = false
        checkButton.setCardHovered(false)
        starButton.setCardHovered(false)
        if !isSelectedCard && checkOrder == nil { applyVisualState() }
    }

    override func mouseDown(with event: NSEvent) {
        // 按下只记录起点：拖动判定推到 mouseDragged（拖出文件 / 勾选 / 单击选中 / 双击复制互不打架）
        pressOrigin = convert(event.locationInWindow, from: nil)
        pressEvent = event
        dragStarted = false

        let flags = event.modifierFlags.intersection([.command, .shift, .option, .control])
        let isCheckGesture = isBatchModeActive || flags.contains(.command) || flags.contains(.shift)
        if isCheckGesture {
            pendingCheckClickFlags = flags
            return
        }

        pendingCheckClickFlags = nil
        if event.clickCount >= 2 {
            onDoubleClick?(index)
        } else {
            onSelect?(index)
        }
    }

    override func mouseDragged(with event: NSEvent) {
        guard let origin = pressOrigin, let startEvent = pressEvent, !dragStarted else { return }
        let current = convert(event.locationInWindow, from: nil)
        guard hypot(current.x - origin.x, current.y - origin.y) >= Self.dragThreshold else { return }
        dragStarted = true
        pendingCheckClickFlags = nil
        // 交给面板：它知道当前记录与它的原图文件路径（UI 层不直连 HistoryStore）
        onBeginDrag?(index, startEvent, self)
    }

    override func mouseUp(with event: NSEvent) {
        if !dragStarted, let flags = pendingCheckClickFlags {
            let local = convert(event.locationInWindow, from: nil)
            if bounds.contains(local) {
                onCheckGesture?(index, flags)
            }
        }
        pressOrigin = nil
        pressEvent = nil
        dragStarted = false
        pendingCheckClickFlags = nil
        super.mouseUp(with: event)
    }

    override func rightMouseDown(with event: NSEvent) {
        onRightClick?(index, event, self)
    }

    private func applyVisualState() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        effectiveAppearance.performAsCurrentDrawingAppearance {
            if checkOrder != nil {
                layer?.backgroundColor = NSColor(srgbRed: 0.89, green: 0.95, blue: 1.0, alpha: 0.94).cgColor
                layer?.borderWidth = 1.5
                layer?.borderColor = DesignTokens.accent.cgColor
            } else if isSelectedCard && !showsAllCheckboxes {
                layer?.backgroundColor = NSColor(srgbRed: 0.92, green: 0.965, blue: 1.0, alpha: 0.86).cgColor
                layer?.borderWidth = 1.5
                layer?.borderColor = DesignTokens.accent.cgColor
            } else if isSelectedCard && showsAllCheckboxes {
                layer?.backgroundColor = NSColor(white: 1.0, alpha: 0.86).cgColor
                layer?.borderWidth = 1.0
                layer?.borderColor = NSColor.black.withAlphaComponent(0.18).cgColor
            } else if isHovered {
                layer?.backgroundColor = NSColor(white: 1.0, alpha: 0.84).cgColor
                layer?.borderWidth = 0.5
                layer?.borderColor = NSColor.black.withAlphaComponent(0.10).cgColor
            } else {
                layer?.backgroundColor = NSColor(white: 1.0, alpha: 0.68).cgColor
                layer?.borderWidth = 0.5
                layer?.borderColor = NSColor.black.withAlphaComponent(0.07).cgColor
            }

            thumbContainer.layer?.backgroundColor = NSColor(white: 0.965, alpha: 0.88).cgColor
            thumbContainer.layer?.borderColor = NSColor.black.withAlphaComponent(0.06).cgColor
        }
    }

    private static func highlightedSnippet(_ snippet: String, terms: [String]) -> NSAttributedString {
        let baseFont = NSFont.systemFont(ofSize: 11.5, weight: .regular)
        let highlightFont = NSFont.systemFont(ofSize: 11.5, weight: .semibold)
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = 1.5
        paragraph.lineBreakMode = .byTruncatingTail

        let attributed = NSMutableAttributedString(
            string: snippet,
            attributes: [
                .font: baseFont,
                .foregroundColor: DesignTokens.label2,
                .paragraphStyle: paragraph,
            ]
        )

        let nsText = snippet as NSString
        let fullLength = nsText.length
        for term in terms where !term.isEmpty {
            var searchRange = NSRange(location: 0, length: fullLength)
            while searchRange.location < fullLength {
                let found = nsText.range(
                    of: term,
                    options: [.caseInsensitive, .diacriticInsensitive],
                    range: searchRange
                )
                guard found.location != NSNotFound, found.length > 0 else { break }
                attributed.addAttributes([
                    .font: highlightFont,
                    .foregroundColor: DesignTokens.accent,
                    .backgroundColor: DesignTokens.accentSoft,
                ], range: found)
                let nextLoc = found.location + found.length
                searchRange = NSRange(location: nextLoc, length: fullLength - nextLoc)
            }
        }
        return attributed
    }
}
