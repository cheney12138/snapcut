import AppKit

// MARK: - 顶部模式分段控件（视觉 / 文本 + 跨 Tab 命中角标）

/// 紧凑液态玻璃胶囊分段控件（高 28pt）：切换「视觉记忆」与「文本历史」
@MainActor
final class SpotlightModeSegmentedControl: NSView {
    var onSelectMode: ((HistorySpotlightPanel.TabMode) -> Void)?

    private static let controlHeight: CGFloat = 28
    private static let thumbInset: CGFloat = 2.5
    private static let segmentPaddingH: CGFloat = 10
    private static let segmentGap: CGFloat = 2

    private var activeMode: HistorySpotlightPanel.TabMode = .visual
    private var visualHitCount: Int?
    private var textHitCount: Int?
    private var hoveredMode: HistorySpotlightPanel.TabMode?
    private var trackingArea: NSTrackingArea?

    private let thumbView = NSView()
    private let visualSegment = SegmentItemView(
        mode: .visual,
        title: "视觉",
        symbol: "photo.on.rectangle.angled"
    )
    private let textSegment = SegmentItemView(
        mode: .text,
        title: "文本",
        symbol: "doc.on.clipboard"
    )

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = Self.controlHeight / 2
        layer?.cornerCurve = .continuous
        layer?.borderWidth = 0.5
        toolTip = "切换视觉记忆 / 文本历史 (Tab)"

        thumbView.wantsLayer = true
        thumbView.layer?.cornerRadius = (Self.controlHeight - Self.thumbInset * 2) / 2
        thumbView.layer?.cornerCurve = .continuous
        thumbView.layer?.borderWidth = 0.5
        thumbView.layer?.shadowColor = NSColor.black.cgColor
        thumbView.layer?.shadowOpacity = 0.08
        thumbView.layer?.shadowRadius = 2.5
        thumbView.layer?.shadowOffset = CGSize(width: 0, height: -0.5)
        addSubview(thumbView)

        addSubview(visualSegment)
        addSubview(textSegment)

        refreshAppearance()
        layoutSegments(animated: false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("SpotlightModeSegmentedControl 只走代码创建") }

    override var intrinsicContentSize: NSSize {
        let w1 = visualSegment.preferredWidth
        let w2 = textSegment.preferredWidth
        return NSSize(
            width: Self.thumbInset * 2 + w1 + Self.segmentGap + w2,
            height: Self.controlHeight
        )
    }

    func setMode(_ mode: HistorySpotlightPanel.TabMode, animated: Bool) {
        let changed = activeMode != mode
        activeMode = mode
        refreshSegmentStates()
        if changed {
            invalidateIntrinsicContentSize()
            needsLayout = true
            layoutSegments(animated: animated)
        }
    }

    func setCrossTabHitCounts(visual: Int?, text: Int?) {
        let normalizedVisual = (visual ?? 0) > 0 ? visual : nil
        let normalizedText = (text ?? 0) > 0 ? text : nil
        guard visualHitCount != normalizedVisual || textHitCount != normalizedText else { return }
        visualHitCount = normalizedVisual
        textHitCount = normalizedText
        refreshSegmentStates()
        invalidateIntrinsicContentSize()
        needsLayout = true
        layoutSegments(animated: false)
    }

    override func layout() {
        super.layout()
        layoutSegments(animated: false)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways],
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
        return bounds.contains(local) ? self : nil
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshAppearance()
        refreshSegmentStates()
    }

    override func mouseMoved(with event: NSEvent) {
        updateHover(with: event)
    }

    override func mouseEntered(with event: NSEvent) {
        updateHover(with: event)
    }

    override func mouseExited(with event: NSEvent) {
        if hoveredMode != nil {
            hoveredMode = nil
            refreshSegmentStates()
        }
    }

    override func mouseDown(with event: NSEvent) {
        let local = convert(event.locationInWindow, from: nil)
        let targetMode: HistorySpotlightPanel.TabMode = textSegment.frame.contains(local) ? .text : .visual
        TactilePress.animate(view: thumbView, pressed: true, scale: 0.95)
        TactilePress.animate(view: thumbView, pressed: false)
        if targetMode != activeMode {
            setMode(targetMode, animated: true)
            onSelectMode?(targetMode)
        }
    }

    private func updateHover(with event: NSEvent) {
        let local = convert(event.locationInWindow, from: nil)
        let nextHover: HistorySpotlightPanel.TabMode?
        if textSegment.frame.contains(local) {
            nextHover = .text
        } else if visualSegment.frame.contains(local) {
            nextHover = .visual
        } else {
            nextHover = nil
        }
        if hoveredMode != nextHover {
            hoveredMode = nextHover
            refreshSegmentStates()
        }
    }

    private func refreshAppearance() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = NSColor(white: 0.94, alpha: 0.62).cgColor
            layer?.borderColor = NSColor.black.withAlphaComponent(0.08).cgColor
            thumbView.layer?.backgroundColor = NSColor(white: 1.0, alpha: 0.94).cgColor
            thumbView.layer?.borderColor = NSColor.black.withAlphaComponent(0.06).cgColor
        }
    }

    private func refreshSegmentStates() {
        visualSegment.configure(
            isActive: activeMode == .visual,
            isHovered: hoveredMode == .visual,
            crossTabHitCount: activeMode == .text ? visualHitCount : nil
        )
        textSegment.configure(
            isActive: activeMode == .text,
            isHovered: hoveredMode == .text,
            crossTabHitCount: activeMode == .visual ? textHitCount : nil
        )
    }

    private func layoutSegments(animated: Bool) {
        let h = bounds.height > 0 ? bounds.height : Self.controlHeight
        let innerH = max(18, h - Self.thumbInset * 2)
        let w1 = visualSegment.preferredWidth
        let w2 = textSegment.preferredWidth

        let visualRect = NSRect(x: Self.thumbInset, y: Self.thumbInset, width: w1, height: innerH)
        let textRect = NSRect(x: visualRect.maxX + Self.segmentGap, y: Self.thumbInset, width: w2, height: innerH)

        visualSegment.frame = visualRect
        textSegment.frame = textRect

        let targetThumb = activeMode == .visual ? visualRect : textRect
        if animated && !DesignTokens.Motion.reduceMotion && thumbView.frame.width > 0 {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.18
                ctx.timingFunction = DesignTokens.Motion.springTimingFunction
                thumbView.animator().frame = targetThumb
            }
        } else {
            thumbView.frame = targetThumb
        }
    }

    @MainActor
    private final class SegmentItemView: NSView {
        let mode: HistorySpotlightPanel.TabMode
        private let baseTitle: String
        private let symbolName: String

        private let iconView = NSImageView()
        private let label = NSTextField(labelWithString: "")
        private let badgeView = NSView()
        private let badgeLabel = NSTextField(labelWithString: "")

        private var hasBadge = false
        private var isActive = false
        private var isHovered = false

        init(mode: HistorySpotlightPanel.TabMode, title: String, symbol: String) {
            self.mode = mode
            self.baseTitle = title
            self.symbolName = symbol
            super.init(frame: .zero)

            iconView.image = TBIcon.symbolImage(named: symbol, pointSize: 11.5, weight: .medium, hierarchical: false)
            iconView.imageScaling = .scaleProportionallyDown
            addSubview(iconView)

            label.stringValue = title
            label.font = NSFont.systemFont(ofSize: 11.5, weight: .medium)
            label.lineBreakMode = .byClipping
            addSubview(label)

            badgeView.wantsLayer = true
            badgeView.layer?.cornerRadius = 6.5
            badgeView.isHidden = true
            addSubview(badgeView)

            badgeLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 9.5, weight: .semibold)
            badgeLabel.alignment = .center
            badgeLabel.translatesAutoresizingMaskIntoConstraints = false
            badgeView.addSubview(badgeLabel)

            NSLayoutConstraint.activate([
                badgeLabel.leadingAnchor.constraint(equalTo: badgeView.leadingAnchor, constant: 4.5),
                badgeLabel.trailingAnchor.constraint(equalTo: badgeView.trailingAnchor, constant: -4.5),
                badgeLabel.centerYAnchor.constraint(equalTo: badgeView.centerYAnchor),
            ])
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("SegmentItemView 只走代码创建") }

        var preferredWidth: CGFloat {
            let titleWidth = ceil((baseTitle as NSString).size(withAttributes: [
                .font: NSFont.systemFont(ofSize: 11.5, weight: .semibold),
            ]).width)
            let badgeW: CGFloat
            if hasBadge {
                let textW = ceil(badgeLabel.intrinsicContentSize.width)
                badgeW = 4 + max(14, textW + 9)
            } else {
                badgeW = 0
            }
            return SpotlightModeSegmentedControl.segmentPaddingH * 2 + 13 + 4 + titleWidth + badgeW
        }

        func configure(isActive: Bool, isHovered: Bool, crossTabHitCount: Int?) {
            self.isActive = isActive
            self.isHovered = isHovered
            if let count = crossTabHitCount, count > 0, !isActive {
                hasBadge = true
                badgeLabel.stringValue = count > 99 ? "99+" : "\(count)"
                badgeView.isHidden = false
            } else {
                hasBadge = false
                badgeView.isHidden = true
            }
            refreshVisuals()
            needsLayout = true
        }

        override func layout() {
            super.layout()
            let h = bounds.height
            let iconSize: CGFloat = 13
            let titleSize = label.intrinsicContentSize
            let badgeW: CGFloat = hasBadge ? max(14, ceil(badgeLabel.intrinsicContentSize.width) + 9) : 0
            let totalContentW = iconSize + 4 + ceil(titleSize.width) + (hasBadge ? 4 + badgeW : 0)
            var x = max(SpotlightModeSegmentedControl.segmentPaddingH * 0.7, (bounds.width - totalContentW) / 2)

            iconView.frame = NSRect(x: x, y: (h - iconSize) / 2, width: iconSize, height: iconSize)
            x += iconSize + 4

            let labelH = ceil(titleSize.height)
            label.frame = NSRect(x: x, y: (h - labelH) / 2, width: ceil(titleSize.width) + 1, height: labelH)
            x += ceil(titleSize.width) + 4

            if hasBadge {
                let badgeH: CGFloat = 13.5
                badgeView.frame = NSRect(x: x, y: (h - badgeH) / 2, width: badgeW, height: badgeH)
            }
        }

        override func viewDidChangeEffectiveAppearance() {
            super.viewDidChangeEffectiveAppearance()
            refreshVisuals()
        }

        private func refreshVisuals() {
            effectiveAppearance.performAsCurrentDrawingAppearance {
                if isActive {
                    iconView.contentTintColor = DesignTokens.accent
                    label.font = NSFont.systemFont(ofSize: 11.5, weight: .semibold)
                    label.textColor = DesignTokens.label1
                } else if isHovered {
                    iconView.contentTintColor = DesignTokens.label1
                    label.font = NSFont.systemFont(ofSize: 11.5, weight: .medium)
                    label.textColor = DesignTokens.label1
                } else {
                    iconView.contentTintColor = DesignTokens.label2
                    label.font = NSFont.systemFont(ofSize: 11.5, weight: .medium)
                    label.textColor = DesignTokens.label2
                }
                badgeView.layer?.backgroundColor = DesignTokens.accentSoft.cgColor
                badgeLabel.textColor = DesignTokens.accent
            }
        }
    }
}

// MARK: - 文本历史左右分栏视图

/// 文本剪贴板左右分栏视图（左栏 320pt 高密度列表 + 中间 0.5pt 发丝线 + 右栏全文预览）
@MainActor
final class TextClipboardSplitView: NSView {
    private enum Spec {
        static let leftPaneWidth: CGFloat = 320
        static let listPaddingH: CGFloat = 10
        static let listPaddingV: CGFloat = 8
        static let rowHeight: CGFloat = 58
        static let rowGap: CGFloat = 4
        static let headerHeight: CGFloat = 38
        static let maxPreviewHighlightLength: Int = 100_000
        static let maxPreviewHighlightCount: Int = 400
        static let jsonValidTint = NSColor(srgbRed: 0.05, green: 0.56, blue: 0.38, alpha: 1)
    }

    private enum JSONDisplayMode {
        case raw
        case formatted
        case minified
    }

    // 外部交互回调
    var onSelectIndex: ((Int) -> Void)?
    var onActivateIndex: ((Int) -> Void)?
    var onCopyWithMode: ((Int, _ directPaste: Bool) -> Void)?
    var onCopyCustomText: ((_ text: String, _ toastMessage: String) -> Void)?
    var onToggleStar: ((Int) -> Void)?
    var onDelete: ((Int) -> Void)?
    var onOpenURL: ((URL) -> Void)?
    var onContextMenuStateChanged: ((Bool) -> Void)?

    /// 是否支持「直接粘贴」（由父面板按辅助功能权限同步注入，供右键菜单显示）
    var canDirectPaste: Bool = false

    private var matches: [TextClipboardSearchMatch] = []
    private var selectedIndex: Int?
    private var currentPreviewRecordID: String?
    private var jsonInspectionCache: [String: TextClipboardJSONInspection] = [:]
    private var jsonDisplayModeByRecordID: [String: JSONDisplayMode] = [:]
    private var lastAutoScrolledErrorRecordID: String?
    private var rowPool: [TextClipboardRowView] = []

    // 左栏
    private let listScrollView = NSScrollView()
    private let listDocumentView = FlippedListDocumentView()

    // 中间竖向发丝线
    private let centerDivider = TextSplitHairlineView()

    // 右栏
    private let detailContainer = NSView()
    private let detailHeader = NSView()
    private let headerDivider = TextSplitHairlineView()
    private let colorSwatchView = ColorSwatchView()
    private let kindBadge = KindOriginBadgeView()
    private let sourceAppLabel = NSTextField(labelWithString: "")
    private let timestampLabel = NSTextField(labelWithString: "")
    private let statsLabel = NSTextField(labelWithString: "")
    private let openURLButton = CompactHeaderPillButton(title: "打开链接", symbol: "arrow.up.right.square", isAccent: true)
    private let jsonTransformButton = CompactHeaderPillButton(title: "格式化", symbol: "curlybraces")
    private let jsonCopyTransformedButton = CompactHeaderPillButton(title: "复制结果", symbol: "doc.on.doc", isAccent: true)
    private let detailStarButton = DetailStarIconButton()
    private let jsonDiagnosticBanner = JSONDiagnosticBannerView()
    private let previewScrollView = NSScrollView()
    private let previewTextView = ReadOnlyPreviewTextView()
    private var previewTopToHeaderConstraint: NSLayoutConstraint!
    private var previewTopToBannerConstraint: NSLayoutConstraint!

    private static let jsonValidTint = NSColor(srgbRed: 0.05, green: 0.56, blue: 0.38, alpha: 1)

    private static let detailDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "MM-dd HH:mm:ss"
        return formatter
    }()

    private static let listDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "MM-dd HH:mm"
        return formatter
    }()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        buildHierarchy()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("TextClipboardSplitView 只走代码创建") }

    /// 右栏全文预览区当前是否有用户划选中的局部文本（以便 ⌘C 让位给局部复制）
    var hasSelectedPreviewText: Bool {
        guard !isHidden,
              let window,
              window.firstResponder === previewTextView else {
            return false
        }
        return previewTextView.selectedRange().length > 0
    }

    func resetTransientJSONViewState() {
        jsonDisplayModeByRecordID.removeAll()
        jsonInspectionCache.removeAll()
        lastAutoScrolledErrorRecordID = nil
    }

    func apply(matches: [TextClipboardSearchMatch], selectedIndex: Int?, preserveScroll: Bool) {
        self.matches = matches
        let validIDs = Set(matches.map(\.record.id))
        jsonInspectionCache = jsonInspectionCache.filter { validIDs.contains($0.key) }
        jsonDisplayModeByRecordID = jsonDisplayModeByRecordID.filter { validIDs.contains($0.key) }

        if let idx = selectedIndex, matches.indices.contains(idx) {
            self.selectedIndex = idx
        } else {
            self.selectedIndex = nil
            lastAutoScrolledErrorRecordID = nil
        }

        layoutListRows(preserveScroll: preserveScroll)
        updateDetailPane(preserveScroll: preserveScroll)
    }

    func selectRow(at index: Int, ensureVisible: Bool) {
        guard matches.indices.contains(index) else { return }
        let oldIndex = selectedIndex
        selectedIndex = index

        if let oldIndex, rowPool.indices.contains(oldIndex), !rowPool[oldIndex].isHidden {
            rowPool[oldIndex].setSelected(false)
        }
        if rowPool.indices.contains(index), !rowPool[index].isHidden {
            rowPool[index].setSelected(true)
            if ensureVisible {
                scrollRowToVisible(at: index)
            }
        }
        updateDetailPane(preserveScroll: false)
    }

    override func layout() {
        super.layout()
        if !matches.isEmpty {
            updateListDocumentFrame(preserveScroll: true)
        }
        let previewContentSize = previewScrollView.contentSize
        if previewContentSize.width > 0 {
            previewTextView.minSize = NSSize(width: 0, height: previewContentSize.height)
            if previewTextView.frame.width != previewContentSize.width {
                previewTextView.frame.size.width = previewContentSize.width
            }
        }
    }

    // MARK: - 视图构建

    private func buildHierarchy() {
        listScrollView.drawsBackground = false
        listScrollView.hasVerticalScroller = true
        listScrollView.hasHorizontalScroller = false
        listScrollView.autohidesScrollers = true
        listScrollView.scrollerStyle = .overlay
        listScrollView.borderType = .noBorder
        listScrollView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(listScrollView)
        listScrollView.documentView = listDocumentView

        centerDivider.translatesAutoresizingMaskIntoConstraints = false
        addSubview(centerDivider)

        detailContainer.translatesAutoresizingMaskIntoConstraints = false
        addSubview(detailContainer)

        detailHeader.translatesAutoresizingMaskIntoConstraints = false
        detailContainer.addSubview(detailHeader)

        headerDivider.translatesAutoresizingMaskIntoConstraints = false
        detailContainer.addSubview(headerDivider)

        colorSwatchView.isHidden = true
        colorSwatchView.translatesAutoresizingMaskIntoConstraints = false

        kindBadge.isHidden = true
        kindBadge.translatesAutoresizingMaskIntoConstraints = false

        sourceAppLabel.font = NSFont.systemFont(ofSize: 11.5, weight: .medium)
        sourceAppLabel.textColor = DesignTokens.label1
        sourceAppLabel.lineBreakMode = .byTruncatingTail
        sourceAppLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        timestampLabel.font = DesignTokens.Font.monoDigit(11)
        timestampLabel.textColor = DesignTokens.label2
        timestampLabel.lineBreakMode = .byClipping
        timestampLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

        statsLabel.font = DesignTokens.Font.monoDigit(11)
        statsLabel.textColor = DesignTokens.label3
        statsLabel.lineBreakMode = .byClipping
        statsLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

        let metaStack = NSStackView(views: [colorSwatchView, kindBadge, sourceAppLabel, timestampLabel, statsLabel])
        metaStack.orientation = .horizontal
        metaStack.alignment = .centerY
        metaStack.spacing = 6
        metaStack.translatesAutoresizingMaskIntoConstraints = false
        metaStack.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        detailHeader.addSubview(metaStack)

        openURLButton.isHidden = true
        openURLButton.translatesAutoresizingMaskIntoConstraints = false
        openURLButton.onTap = { [weak self] in
            self?.openSelectedURL()
        }

        jsonTransformButton.isHidden = true
        jsonTransformButton.translatesAutoresizingMaskIntoConstraints = false
        jsonTransformButton.onTap = { [weak self] in
            self?.toggleJSONDisplayMode()
        }

        jsonCopyTransformedButton.isHidden = true
        jsonCopyTransformedButton.translatesAutoresizingMaskIntoConstraints = false
        jsonCopyTransformedButton.onTap = { [weak self] in
            self?.copyTransformedJSON()
        }

        detailStarButton.translatesAutoresizingMaskIntoConstraints = false
        detailStarButton.onTap = { [weak self] in
            guard let self, let idx = self.selectedIndex else { return }
            self.onToggleStar?(idx)
        }

        let headerRightStack = NSStackView(views: [
            openURLButton,
            jsonTransformButton,
            jsonCopyTransformedButton,
            detailStarButton,
        ])
        headerRightStack.orientation = .horizontal
        headerRightStack.alignment = .centerY
        headerRightStack.spacing = 6
        headerRightStack.translatesAutoresizingMaskIntoConstraints = false
        headerRightStack.setContentHuggingPriority(.required, for: .horizontal)
        headerRightStack.setContentCompressionResistancePriority(.required, for: .horizontal)
        detailHeader.addSubview(headerRightStack)

        jsonDiagnosticBanner.isHidden = true
        jsonDiagnosticBanner.translatesAutoresizingMaskIntoConstraints = false
        jsonDiagnosticBanner.onTap = { [weak self] diagnostic in
            self?.scrollToJSONError(diagnostic, highlightPulse: true)
        }
        detailContainer.addSubview(jsonDiagnosticBanner)

        previewScrollView.drawsBackground = false
        previewScrollView.hasVerticalScroller = true
        previewScrollView.hasHorizontalScroller = false
        previewScrollView.autohidesScrollers = true
        previewScrollView.scrollerStyle = .overlay
        previewScrollView.borderType = .noBorder
        previewScrollView.translatesAutoresizingMaskIntoConstraints = false
        detailContainer.addSubview(previewScrollView)

        previewTextView.isEditable = false
        previewTextView.isSelectable = true
        previewTextView.drawsBackground = false
        previewTextView.backgroundColor = .clear
        previewTextView.isRichText = false
        previewTextView.importsGraphics = false
        previewTextView.allowsUndo = false
        previewTextView.usesFindBar = false
        previewTextView.textContainerInset = NSSize(width: 14, height: 12)
        previewTextView.isVerticallyResizable = true
        previewTextView.isHorizontallyResizable = false
        previewTextView.minSize = NSSize(width: 0, height: 0)
        previewTextView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        previewTextView.autoresizingMask = [.width]
        previewTextView.textContainer?.widthTracksTextView = true
        previewTextView.textContainer?.containerSize = NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude)
        previewTextView.selectedTextAttributes = [
            .backgroundColor: DesignTokens.accent.withAlphaComponent(0.22),
        ]
        previewScrollView.documentView = previewTextView

        let topToHeader = previewScrollView.topAnchor.constraint(equalTo: headerDivider.bottomAnchor)
        let topToBanner = previewScrollView.topAnchor.constraint(equalTo: jsonDiagnosticBanner.bottomAnchor, constant: 4)
        previewTopToHeaderConstraint = topToHeader
        previewTopToBannerConstraint = topToBanner

        NSLayoutConstraint.activate([
            listScrollView.topAnchor.constraint(equalTo: topAnchor),
            listScrollView.bottomAnchor.constraint(equalTo: bottomAnchor),
            listScrollView.leadingAnchor.constraint(equalTo: leadingAnchor),
            listScrollView.widthAnchor.constraint(equalToConstant: Spec.leftPaneWidth),

            centerDivider.topAnchor.constraint(equalTo: topAnchor, constant: 8),
            centerDivider.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -8),
            centerDivider.leadingAnchor.constraint(equalTo: listScrollView.trailingAnchor),
            centerDivider.widthAnchor.constraint(equalToConstant: 0.5),

            detailContainer.topAnchor.constraint(equalTo: topAnchor),
            detailContainer.bottomAnchor.constraint(equalTo: bottomAnchor),
            detailContainer.leadingAnchor.constraint(equalTo: centerDivider.trailingAnchor),
            detailContainer.trailingAnchor.constraint(equalTo: trailingAnchor),

            detailHeader.topAnchor.constraint(equalTo: detailContainer.topAnchor),
            detailHeader.leadingAnchor.constraint(equalTo: detailContainer.leadingAnchor),
            detailHeader.trailingAnchor.constraint(equalTo: detailContainer.trailingAnchor),
            detailHeader.heightAnchor.constraint(equalToConstant: Spec.headerHeight),

            colorSwatchView.widthAnchor.constraint(equalToConstant: 14),
            colorSwatchView.heightAnchor.constraint(equalToConstant: 14),

            detailStarButton.widthAnchor.constraint(equalToConstant: 24),
            detailStarButton.heightAnchor.constraint(equalToConstant: 24),

            metaStack.leadingAnchor.constraint(equalTo: detailHeader.leadingAnchor, constant: 14),
            metaStack.centerYAnchor.constraint(equalTo: detailHeader.centerYAnchor),
            metaStack.trailingAnchor.constraint(lessThanOrEqualTo: headerRightStack.leadingAnchor, constant: -8),

            headerRightStack.trailingAnchor.constraint(equalTo: detailHeader.trailingAnchor, constant: -14),
            headerRightStack.centerYAnchor.constraint(equalTo: detailHeader.centerYAnchor),

            headerDivider.topAnchor.constraint(equalTo: detailHeader.bottomAnchor),
            headerDivider.leadingAnchor.constraint(equalTo: detailContainer.leadingAnchor, constant: 14),
            headerDivider.trailingAnchor.constraint(equalTo: detailContainer.trailingAnchor, constant: -14),
            headerDivider.heightAnchor.constraint(equalToConstant: 0.5),

            jsonDiagnosticBanner.topAnchor.constraint(equalTo: headerDivider.bottomAnchor, constant: 8),
            jsonDiagnosticBanner.leadingAnchor.constraint(equalTo: detailContainer.leadingAnchor, constant: 12),
            jsonDiagnosticBanner.trailingAnchor.constraint(equalTo: detailContainer.trailingAnchor, constant: -12),

            topToHeader,
            previewScrollView.leadingAnchor.constraint(equalTo: detailContainer.leadingAnchor),
            previewScrollView.trailingAnchor.constraint(equalTo: detailContainer.trailingAnchor),
            previewScrollView.bottomAnchor.constraint(equalTo: detailContainer.bottomAnchor),
        ])
    }

    // MARK: - 列表布局与复用

    private func layoutListRows(preserveScroll: Bool) {
        let savedScrollOrigin = listScrollView.contentView.bounds.origin
        let count = matches.count

        while rowPool.count < count {
            let row = TextClipboardRowView()
            row.onSelect = { [weak self] idx in
                self?.onSelectIndex?(idx)
            }
            row.onDoubleClick = { [weak self] idx in
                self?.onActivateIndex?(idx)
            }
            row.onRightClick = { [weak self] idx, event, sourceView in
                self?.onSelectIndex?(idx)
                self?.presentContextMenu(for: idx, event: event, in: sourceView)
            }
            row.onToggleStar = { [weak self] idx in
                self?.onToggleStar?(idx)
            }
            row.onDelete = { [weak self] idx in
                self?.onDelete?(idx)
            }
            listDocumentView.addSubview(row)
            rowPool.append(row)
        }

        let rowWidth = max(180, Spec.leftPaneWidth - Spec.listPaddingH * 2)
        for index in 0..<rowPool.count {
            let row = rowPool[index]
            if index < count {
                let y = Spec.listPaddingV + CGFloat(index) * (Spec.rowHeight + Spec.rowGap)
                row.frame = NSRect(x: Spec.listPaddingH, y: y, width: rowWidth, height: Spec.rowHeight)
                row.isHidden = false
                let jsonBadge: (title: String, tint: NSColor)?
                switch jsonInspection(for: matches[index].record) {
                case .valid:
                    jsonBadge = ("JSON", Self.jsonValidTint)
                case .invalid:
                    jsonBadge = ("JSON !", DesignTokens.statusError)
                case .notJSON:
                    jsonBadge = nil
                }
                row.configure(
                    index: index,
                    match: matches[index],
                    isSelected: index == selectedIndex,
                    badgeOverride: jsonBadge
                )
            } else {
                row.isHidden = true
            }
        }

        updateListDocumentFrame(preserveScroll: preserveScroll, savedOrigin: savedScrollOrigin)
    }

    private func updateListDocumentFrame(preserveScroll: Bool, savedOrigin: NSPoint? = nil) {
        let count = matches.count
        let contentHeight: CGFloat
        if count == 0 {
            contentHeight = max(100, listScrollView.bounds.height)
        } else {
            contentHeight = Spec.listPaddingV * 2
                + CGFloat(count) * Spec.rowHeight
                + CGFloat(max(0, count - 1)) * Spec.rowGap
        }
        let targetFrame = NSRect(
            x: 0,
            y: 0,
            width: Spec.leftPaneWidth,
            height: max(contentHeight, listScrollView.bounds.height)
        )
        if listDocumentView.frame != targetFrame {
            listDocumentView.frame = targetFrame
        }

        if preserveScroll {
            let origin = savedOrigin ?? listScrollView.contentView.bounds.origin
            let maxY = max(0, listDocumentView.frame.height - listScrollView.contentView.bounds.height)
            let clamped = NSPoint(x: 0, y: min(origin.y, maxY))
            listScrollView.contentView.scroll(to: clamped)
            listScrollView.reflectScrolledClipView(listScrollView.contentView)
        } else {
            listScrollView.contentView.scroll(to: .zero)
            listScrollView.reflectScrolledClipView(listScrollView.contentView)
        }
    }

    private func scrollRowToVisible(at index: Int) {
        guard rowPool.indices.contains(index), !rowPool[index].isHidden else { return }
        let rowFrame = rowPool[index].frame.insetBy(dx: 0, dy: -6)
        let clipBounds = listScrollView.contentView.bounds
        var targetOrigin = clipBounds.origin

        if rowFrame.minY < clipBounds.minY {
            targetOrigin.y = max(0, rowFrame.minY)
        } else if rowFrame.maxY > clipBounds.maxY {
            let maxOriginY = max(0, listDocumentView.frame.height - clipBounds.height)
            targetOrigin.y = min(maxOriginY, rowFrame.maxY - clipBounds.height)
        } else {
            return
        }

        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.14
            ctx.timingFunction = DesignTokens.Motion.easeOutStrong
            listScrollView.contentView.animator().setBoundsOrigin(targetOrigin)
        }
        listScrollView.reflectScrolledClipView(listScrollView.contentView)
    }

    // MARK: - 右栏全文检视区更新

    private func jsonInspection(for record: TextClipboardRecord) -> TextClipboardJSONInspection {
        if let cached = jsonInspectionCache[record.id] {
            return cached
        }
        let result = TextClipboardJSONInspector.inspect(record.text)
        jsonInspectionCache[record.id] = result
        return result
    }

    private func toggleJSONDisplayMode() {
        guard let selectedIndex, matches.indices.contains(selectedIndex) else { return }
        let record = matches[selectedIndex].record
        guard case .valid(let info) = jsonInspection(for: record) else { return }
        let currentMode = jsonDisplayModeByRecordID[record.id] ?? .raw
        let nextMode: JSONDisplayMode
        if info.isAlreadyPretty {
            nextMode = (currentMode == .minified) ? .raw : .minified
        } else {
            nextMode = (currentMode == .formatted) ? .raw : .formatted
        }
        jsonDisplayModeByRecordID[record.id] = nextMode
        updateDetailPane(preserveScroll: false)
    }

    private func copyTransformedJSON() {
        guard let selectedIndex, matches.indices.contains(selectedIndex) else { return }
        let record = matches[selectedIndex].record
        guard case .valid(let info) = jsonInspection(for: record) else { return }
        let mode = jsonDisplayModeByRecordID[record.id] ?? .raw
        switch mode {
        case .formatted:
            onCopyCustomText?(info.formatted, "已复制格式化 JSON")
        case .minified:
            onCopyCustomText?(info.minified, "已复制压缩 JSON")
        case .raw:
            break
        }
    }

    private func scrollToJSONError(_ diagnostic: TextClipboardJSONDiagnostic, highlightPulse: Bool) {
        guard let textContainer = previewTextView.textContainer,
              let layoutManager = previewTextView.layoutManager else {
            return
        }
        layoutManager.ensureLayout(for: textContainer)
        let nsLength = (previewTextView.string as NSString).length
        let lineRange = Self.clampedNSRange(diagnostic.lineRange, maxLength: nsLength)
        let errorRange = Self.clampedNSRange(diagnostic.errorRange, maxLength: nsLength)

        let glyphRange = layoutManager.glyphRange(forCharacterRange: lineRange, actualCharacterRange: nil)
        var lineRect = layoutManager.boundingRect(forGlyphRange: glyphRange, in: textContainer)
        let origin = previewTextView.textContainerOrigin
        lineRect.origin.x += origin.x
        lineRect.origin.y += origin.y

        let clipBounds = previewScrollView.contentView.bounds
        let usedHeight = layoutManager.usedRect(for: textContainer).height + previewTextView.textContainerInset.height * 2
        let documentHeight = max(previewTextView.frame.height, usedHeight)
        let maxY = max(0, documentHeight - clipBounds.height)
        let targetY = max(0, min(maxY, lineRect.midY - clipBounds.height / 2))

        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.16
            ctx.timingFunction = DesignTokens.Motion.easeOutStrong
            previewScrollView.contentView.animator().setBoundsOrigin(NSPoint(x: 0, y: targetY))
        }
        previewScrollView.reflectScrolledClipView(previewScrollView.contentView)

        previewTextView.setSelectedRange(errorRange)
        if highlightPulse && errorRange.length > 0 {
            previewTextView.showFindIndicator(for: errorRange)
        }
    }

    private func updateDetailPane(preserveScroll: Bool) {
        guard let selectedIndex, matches.indices.contains(selectedIndex) else {
            currentPreviewRecordID = nil
            lastAutoScrolledErrorRecordID = nil
            detailHeader.isHidden = true
            headerDivider.isHidden = true
            colorSwatchView.isHidden = true
            kindBadge.isHidden = true
            openURLButton.isHidden = true
            jsonTransformButton.isHidden = true
            jsonCopyTransformedButton.isHidden = true
            jsonDiagnosticBanner.isHidden = true
            previewTopToBannerConstraint.isActive = false
            previewTopToHeaderConstraint.isActive = true
            sourceAppLabel.stringValue = ""
            timestampLabel.stringValue = ""
            statsLabel.stringValue = ""
            previewTextView.setSelectedRange(NSRange(location: 0, length: 0))
            previewTextView.textStorage?.setAttributedString(NSAttributedString())
            return
        }

        detailHeader.isHidden = false
        headerDivider.isHidden = false

        let match = matches[selectedIndex]
        let record = match.record
        let isSameRecord = (currentPreviewRecordID == record.id)
        if !isSameRecord {
            lastAutoScrolledErrorRecordID = nil
        }
        let savedPreviewOrigin = previewScrollView.contentView.bounds.origin
        currentPreviewRecordID = record.id

        let inspection = jsonInspection(for: record)

        // 真实色块（仅 .color 且成功解析出 NSColor）
        if record.kind == .color, let parsedColor = Self.parseColor(from: record.text) {
            colorSwatchView.setColor(parsedColor)
            colorSwatchView.isHidden = false
        } else {
            colorSwatchView.isHidden = true
        }

        // 类型 / 来源胶囊（JSON 优先）
        switch inspection {
        case .valid:
            kindBadge.configure(title: "JSON", tint: Self.jsonValidTint)
            kindBadge.isHidden = false
        case .invalid:
            kindBadge.configure(title: "JSON 报错", tint: DesignTokens.statusError)
            kindBadge.isHidden = false
        case .notJSON:
            if let badgeInfo = Self.badgeDescriptor(for: record) {
                kindBadge.configure(title: badgeInfo.title, tint: badgeInfo.tint)
            } else {
                kindBadge.configure(title: record.kind.label, tint: DesignTokens.label2)
            }
            kindBadge.isHidden = false
        }

        // JSON 格式化 / 压缩与复制按钮状态
        let displayText: String
        let displayCharCount: Int
        let displayLineCount: Int
        switch inspection {
        case .valid(let info):
            let mode = jsonDisplayModeByRecordID[record.id] ?? .raw
            jsonTransformButton.isHidden = false
            if info.isAlreadyPretty {
                if mode == .minified {
                    jsonTransformButton.configure(title: "原文", symbol: "arrow.uturn.backward")
                    jsonCopyTransformedButton.configure(title: "复制结果", symbol: "doc.on.doc", isAccent: true)
                    jsonCopyTransformedButton.isHidden = false
                    displayText = info.minified
                } else {
                    jsonTransformButton.configure(title: "压缩", symbol: "arrow.down.right.and.arrow.up.left")
                    jsonCopyTransformedButton.isHidden = true
                    displayText = record.text
                }
            } else {
                if mode == .formatted {
                    jsonTransformButton.configure(title: "原文", symbol: "arrow.uturn.backward")
                    jsonCopyTransformedButton.configure(title: "复制结果", symbol: "doc.on.doc", isAccent: true)
                    jsonCopyTransformedButton.isHidden = false
                    displayText = info.formatted
                } else {
                    jsonTransformButton.configure(title: "格式化", symbol: "curlybraces")
                    jsonCopyTransformedButton.isHidden = true
                    displayText = record.text
                }
            }
            if displayText == record.text {
                displayCharCount = record.charCount
                displayLineCount = record.lineCount
            } else {
                displayCharCount = displayText.count
                displayLineCount = displayText.isEmpty
                    ? 0
                    : (1 + displayText.reduce(0) { $0 + ($1 == "\n" ? 1 : 0) })
            }
        case .invalid, .notJSON:
            jsonTransformButton.isHidden = true
            jsonCopyTransformedButton.isHidden = true
            displayText = record.text
            displayCharCount = record.charCount
            displayLineCount = record.lineCount
        }

        // 报错横幅（仅 .invalid 显露，绝不提供修复按钮）
        if case .invalid(let diagnostic) = inspection {
            jsonDiagnosticBanner.configure(with: diagnostic)
            jsonDiagnosticBanner.isHidden = false
            previewTopToHeaderConstraint.isActive = false
            previewTopToBannerConstraint.isActive = true
        } else {
            jsonDiagnosticBanner.isHidden = true
            previewTopToBannerConstraint.isActive = false
            previewTopToHeaderConstraint.isActive = true
        }

        // 来源 App / 精确时间 / 字数与行数
        let trimmedApp = record.sourceApp?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        sourceAppLabel.isHidden = trimmedApp.isEmpty
        sourceAppLabel.stringValue = trimmedApp
        timestampLabel.stringValue = Self.detailDateFormatter.string(from: record.lastUsedAt)
        statsLabel.stringValue = "\(displayCharCount) 字 · \(displayLineCount) 行"

        // URL 打开按钮 & 星标状态
        let openableURL = Self.openableURL(for: record)
        openURLButton.isHidden = (openableURL == nil)
        detailStarButton.setStarred(record.isStarred)

        // 全文渲染与搜索词高亮
        let width = max(240, detailContainer.bounds.width)
        if previewTextView.frame.width != width {
            previewTextView.frame = NSRect(x: 0, y: 0, width: width, height: previewScrollView.bounds.height)
        }
        let attributed = Self.buildPreviewAttributedText(
            for: record,
            displayText: displayText,
            inspection: inspection,
            terms: match.matchedTerms
        )
        if !isSameRecord {
            previewTextView.setSelectedRange(NSRange(location: 0, length: 0))
        }
        previewTextView.textStorage?.setAttributedString(attributed)

        if preserveScroll && isSameRecord {
            let maxY = max(0, previewTextView.frame.height - previewScrollView.contentView.bounds.height)
            let clamped = NSPoint(x: 0, y: min(savedPreviewOrigin.y, maxY))
            previewScrollView.contentView.scroll(to: clamped)
            previewScrollView.reflectScrolledClipView(previewScrollView.contentView)
        } else if case .invalid(let diagnostic) = inspection,
                  diagnostic.line > 8,
                  !isSameRecord,
                  lastAutoScrolledErrorRecordID != record.id {
            lastAutoScrolledErrorRecordID = record.id
            let targetRecordID = record.id
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, !self.isHidden, self.currentPreviewRecordID == targetRecordID else { return }
                    self.scrollToJSONError(diagnostic, highlightPulse: false)
                }
            }
        } else {
            previewScrollView.contentView.scroll(to: .zero)
            previewScrollView.reflectScrolledClipView(previewScrollView.contentView)
        }
    }

    private func openSelectedURL() {
        guard let selectedIndex, matches.indices.contains(selectedIndex),
              let url = Self.openableURL(for: matches[selectedIndex].record) else {
            return
        }
        onOpenURL?(url)
    }

    // MARK: - 右键菜单

    private func presentContextMenu(for index: Int, event: NSEvent, in view: NSView) {
        guard matches.indices.contains(index) else { return }
        let record = matches[index].record

        let menu = NSMenu(title: "文本历史操作")
        menu.delegate = self

        let copyItem = NSMenuItem(title: "复制文本", action: #selector(menuCopyOnly(_:)), keyEquivalent: "c")
        copyItem.keyEquivalentModifierMask = [.command]
        copyItem.tag = index
        copyItem.target = self
        copyItem.image = TBIcon.symbolImage(named: "doc.on.doc", pointSize: 13, weight: .medium, hierarchical: false)
        menu.addItem(copyItem)

        if canDirectPaste {
            let pasteItem = NSMenuItem(title: "直接粘贴", action: #selector(menuDirectPaste(_:)), keyEquivalent: "\r")
            pasteItem.tag = index
            pasteItem.target = self
            pasteItem.image = TBIcon.symbolImage(named: "doc.on.clipboard", pointSize: 13, weight: .medium, hierarchical: false)
            menu.addItem(pasteItem)
        }

        if case .valid = jsonInspection(for: record) {
            let copyJSONItem = NSMenuItem(
                title: "复制格式化 JSON",
                action: #selector(menuCopyFormattedJSON(_:)),
                keyEquivalent: ""
            )
            copyJSONItem.tag = index
            copyJSONItem.target = self
            copyJSONItem.image = TBIcon.symbolImage(named: "curlybraces", pointSize: 13, weight: .medium, hierarchical: false)
            menu.addItem(copyJSONItem)
        }

        menu.addItem(.separator())

        let starTitle = record.isStarred ? "取消星标" : "星标置顶"
        let starSymbol = record.isStarred ? "star.slash" : "star"
        let starItem = NSMenuItem(title: starTitle, action: #selector(menuToggleStar(_:)), keyEquivalent: "s")
        starItem.keyEquivalentModifierMask = [.command]
        starItem.tag = index
        starItem.target = self
        starItem.image = TBIcon.symbolImage(named: starSymbol, pointSize: 13, weight: .medium, hierarchical: false)
        menu.addItem(starItem)

        if let url = Self.openableURL(for: record) {
            let openItem = NSMenuItem(title: "打开链接", action: #selector(menuOpenURL(_:)), keyEquivalent: "")
            openItem.representedObject = url
            openItem.target = self
            openItem.image = TBIcon.symbolImage(named: "arrow.up.right.square", pointSize: 13, weight: .medium, hierarchical: false)
            menu.addItem(openItem)
        }

        menu.addItem(.separator())

        let deleteItem = NSMenuItem(title: "删除", action: #selector(menuDelete(_:)), keyEquivalent: "\u{8}")
        deleteItem.keyEquivalentModifierMask = [.command]
        deleteItem.tag = index
        deleteItem.target = self
        deleteItem.image = TBIcon.symbolImage(named: "trash", pointSize: 13, weight: .medium, hierarchical: false)
        deleteItem.attributedTitle = NSAttributedString(
            string: "删除",
            attributes: [
                .font: NSFont.systemFont(ofSize: 13, weight: .regular),
                .foregroundColor: DesignTokens.statusWarn,
            ]
        )
        menu.addItem(deleteItem)

        NSMenu.popUpContextMenu(menu, with: event, for: view)
    }

    @objc private func menuCopyOnly(_ sender: NSMenuItem) {
        onCopyWithMode?(sender.tag, false)
    }

    @objc private func menuDirectPaste(_ sender: NSMenuItem) {
        onCopyWithMode?(sender.tag, true)
    }

    @objc private func menuCopyFormattedJSON(_ sender: NSMenuItem) {
        guard matches.indices.contains(sender.tag) else { return }
        let record = matches[sender.tag].record
        if case .valid(let info) = jsonInspection(for: record) {
            onCopyCustomText?(info.formatted, "已复制格式化 JSON")
        }
    }

    @objc private func menuToggleStar(_ sender: NSMenuItem) {
        onToggleStar?(sender.tag)
    }

    @objc private func menuOpenURL(_ sender: NSMenuItem) {
        if let url = sender.representedObject as? URL {
            onOpenURL?(url)
        }
    }

    @objc private func menuDelete(_ sender: NSMenuItem) {
        onDelete?(sender.tag)
    }

    // MARK: - 格式化与语义着色辅助

    static func badgeDescriptor(for record: TextClipboardRecord) -> (title: String, tint: NSColor)? {
        let title: String
        if let originBadge = record.origin.badgeTitle {
            title = originBadge
        } else if record.kind != .plain {
            title = record.kind.label
        } else {
            return nil
        }

        let tint: NSColor
        switch record.origin {
        case .snapcutOCR, .snapcutTable, .snapcutQR:
            tint = NSColor(srgbRed: 0.08, green: 0.56, blue: 0.34, alpha: 1)
        case .snapcutColor:
            tint = NSColor(srgbRed: 0.84, green: 0.38, blue: 0.14, alpha: 1)
        case .systemCopy:
            switch record.kind {
            case .url:
                tint = DesignTokens.accent
            case .code:
                tint = NSColor(srgbRed: 0.42, green: 0.33, blue: 0.84, alpha: 1)
            case .color:
                tint = NSColor(srgbRed: 0.84, green: 0.38, blue: 0.14, alpha: 1)
            case .ocr:
                tint = NSColor(srgbRed: 0.08, green: 0.56, blue: 0.34, alpha: 1)
            case .plain:
                tint = DesignTokens.label2
            }
        }
        return (title, tint)
    }

    static func openableURL(for record: TextClipboardRecord) -> URL? {
        guard record.kind == .url else { return nil }
        let trimmed = record.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let url = URL(string: trimmed), url.scheme != nil else {
            return nil
        }
        return url
    }

    static func relativeTime(from date: Date, now: Date = Date()) -> String {
        let diff = max(0, now.timeIntervalSince(date))
        if diff < 60 {
            return "刚刚"
        }
        if diff < 3600 {
            return "\(Int(diff / 60)) 分钟前"
        }
        if diff < 86400 {
            return "\(Int(diff / 3600)) 小时前"
        }
        return listDateFormatter.string(from: date)
    }

    static func parseColor(from rawText: String) -> NSColor? {
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        if trimmed.hasPrefix("#") {
            let hex = String(trimmed.dropFirst())
            guard hex.allSatisfy({ $0.isHexDigit }) else { return nil }
            switch hex.count {
            case 3:
                let chars = Array(hex)
                guard let r = UInt8(String([chars[0], chars[0]]), radix: 16),
                      let g = UInt8(String([chars[1], chars[1]]), radix: 16),
                      let b = UInt8(String([chars[2], chars[2]]), radix: 16) else { return nil }
                return NSColor(
                    srgbRed: CGFloat(r) / 255.0,
                    green: CGFloat(g) / 255.0,
                    blue: CGFloat(b) / 255.0,
                    alpha: 1
                )
            case 6:
                guard let value = UInt32(hex, radix: 16) else { return nil }
                return NSColor(
                    srgbRed: CGFloat((value >> 16) & 0xFF) / 255.0,
                    green: CGFloat((value >> 8) & 0xFF) / 255.0,
                    blue: CGFloat(value & 0xFF) / 255.0,
                    alpha: 1
                )
            case 8:
                guard let value = UInt32(hex, radix: 16) else { return nil }
                return NSColor(
                    srgbRed: CGFloat((value >> 24) & 0xFF) / 255.0,
                    green: CGFloat((value >> 16) & 0xFF) / 255.0,
                    blue: CGFloat((value >> 8) & 0xFF) / 255.0,
                    alpha: CGFloat(value & 0xFF) / 255.0
                )
            default:
                return nil
            }
        }

        let lower = trimmed.lowercased()
        guard let openParen = lower.firstIndex(of: "("),
              lower.hasSuffix(")") else {
            return nil
        }
        let fn = String(lower[..<openParen]).trimmingCharacters(in: .whitespaces)
        let inner = String(lower[lower.index(after: openParen)..<lower.index(before: lower.endIndex)])
        let components = inner
            .replacingOccurrences(of: "/", with: " ")
            .replacingOccurrences(of: ",", with: " ")
            .split(whereSeparator: \.isWhitespace)
            .map(String.init)
        guard components.count == 3 || components.count == 4 else { return nil }

        func parseAlpha(_ token: String) -> CGFloat? {
            if token.hasSuffix("%"), let pct = Double(token.dropLast()) {
                return CGFloat(min(1, max(0, pct / 100.0)))
            }
            if let num = Double(token) {
                return CGFloat(min(1, max(0, num)))
            }
            return nil
        }

        if fn == "rgb" || fn == "rgba" {
            func parseChannel(_ token: String) -> CGFloat? {
                if token.hasSuffix("%"), let pct = Double(token.dropLast()) {
                    return CGFloat(min(1, max(0, pct / 100.0)))
                }
                if let num = Double(token) {
                    return CGFloat(min(1, max(0, num / 255.0)))
                }
                return nil
            }
            guard let r = parseChannel(components[0]),
                  let g = parseChannel(components[1]),
                  let b = parseChannel(components[2]) else { return nil }
            let a = components.count == 4 ? (parseAlpha(components[3]) ?? 1) : 1
            return NSColor(srgbRed: r, green: g, blue: b, alpha: a)
        }

        if fn == "hsl" || fn == "hsla" {
            func parseHue(_ token: String) -> CGFloat? {
                let degrees: Double
                if token.hasSuffix("deg"), let v = Double(token.dropLast(3)) {
                    degrees = v
                } else if token.hasSuffix("turn"), let v = Double(token.dropLast(4)) {
                    degrees = v * 360.0
                } else if token.hasSuffix("rad"), let v = Double(token.dropLast(3)) {
                    degrees = v * 180.0 / .pi
                } else if let v = Double(token) {
                    degrees = v
                } else {
                    return nil
                }
                let wrapped = ((degrees.truncatingRemainder(dividingBy: 360.0)) + 360.0)
                    .truncatingRemainder(dividingBy: 360.0)
                return CGFloat(wrapped / 360.0)
            }
            func parsePercent(_ token: String) -> CGFloat? {
                let raw = token.hasSuffix("%") ? String(token.dropLast()) : token
                guard let v = Double(raw) else { return nil }
                return CGFloat(min(1, max(0, v / 100.0)))
            }
            guard let h = parseHue(components[0]),
                  let s = parsePercent(components[1]),
                  let l = parsePercent(components[2]) else { return nil }
            let a = components.count == 4 ? (parseAlpha(components[3]) ?? 1) : 1
            // HSL -> HSB
            let b = l + s * min(l, 1 - l)
            let newS = b == 0 ? 0 : 2 * (1 - l / b)
            return NSColor(hue: h, saturation: newS, brightness: b, alpha: a)
        }

        return nil
    }

    private static func clampedNSRange(_ range: TextClipboardUTF16Range, maxLength: Int) -> NSRange {
        let loc = max(0, min(range.location, maxLength))
        let len = max(0, min(range.length, maxLength - loc))
        return NSRange(location: loc, length: len)
    }

    private static func buildPreviewAttributedText(
        for record: TextClipboardRecord,
        displayText: String,
        inspection: TextClipboardJSONInspection,
        terms: [String]
    ) -> NSAttributedString {
        let font: NSFont
        switch inspection {
        case .valid, .invalid:
            font = NSFont.monospacedSystemFont(ofSize: 12.5, weight: .regular)
        case .notJSON:
            switch record.kind {
            case .code, .color, .url:
                font = NSFont.monospacedSystemFont(ofSize: 12.5, weight: .regular)
            case .plain, .ocr:
                font = NSFont.systemFont(ofSize: 13, weight: .regular)
            }
        }

        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = 4
        paragraph.lineBreakMode = .byWordWrapping

        let attributed = NSMutableAttributedString(
            string: displayText,
            attributes: [
                .font: font,
                .foregroundColor: DesignTokens.label1,
                .paragraphStyle: paragraph,
            ]
        )

        let nsText = displayText as NSString
        let fullLength = nsText.length

        if case .valid = inspection {
            let keyColor = NSColor(srgbRed: 0.08, green: 0.35, blue: 0.72, alpha: 1)
            let stringColor = NSColor(srgbRed: 0.10, green: 0.50, blue: 0.28, alpha: 1)
            let numberColor = NSColor(srgbRed: 0.74, green: 0.36, blue: 0.04, alpha: 1)
            let keywordColor = NSColor(srgbRed: 0.56, green: 0.18, blue: 0.66, alpha: 1)
            let mediumMono = NSFont.monospacedSystemFont(ofSize: 12.5, weight: .medium)

            for token in TextClipboardJSONInspector.syntaxTokens(for: displayText) {
                let nsRange = clampedNSRange(token.range, maxLength: fullLength)
                guard nsRange.length > 0 else { continue }
                switch token.kind {
                case .key:
                    attributed.addAttributes([
                        .foregroundColor: keyColor,
                        .font: mediumMono,
                    ], range: nsRange)
                case .string:
                    attributed.addAttribute(.foregroundColor, value: stringColor, range: nsRange)
                case .number:
                    attributed.addAttribute(.foregroundColor, value: numberColor, range: nsRange)
                case .keyword:
                    attributed.addAttributes([
                        .foregroundColor: keywordColor,
                        .font: mediumMono,
                    ], range: nsRange)
                case .punctuation:
                    attributed.addAttribute(.foregroundColor, value: DesignTokens.label2, range: nsRange)
                }
            }
        }

        let cleanTerms = terms.filter { !$0.isEmpty }
        if !cleanTerms.isEmpty {
            let scanLength = min(fullLength, Spec.maxPreviewHighlightLength)
            var appliedCount = 0

            for term in cleanTerms {
                var searchRange = NSRange(location: 0, length: scanLength)
                while searchRange.location < scanLength, appliedCount < Spec.maxPreviewHighlightCount {
                    let found = nsText.range(
                        of: term,
                        options: [.caseInsensitive, .diacriticInsensitive],
                        range: searchRange
                    )
                    guard found.location != NSNotFound, found.length > 0 else { break }
                    switch inspection {
                    case .valid, .invalid:
                        // 在语法着色或报错标红基础上仅叠加柔和底色，避免覆盖前景语义色
                        attributed.addAttribute(
                            .backgroundColor,
                            value: DesignTokens.accent.withAlphaComponent(0.18),
                            range: found
                        )
                    case .notJSON:
                        attributed.addAttributes([
                            .backgroundColor: DesignTokens.accent.withAlphaComponent(0.18),
                            .foregroundColor: DesignTokens.accent,
                        ], range: found)
                    }
                    appliedCount += 1
                    let nextLoc = found.location + found.length
                    searchRange = NSRange(location: nextLoc, length: scanLength - nextLoc)
                }
            }
        }

        if case .invalid(let diagnostic) = inspection {
            let lineRange = clampedNSRange(diagnostic.lineRange, maxLength: fullLength)
            if lineRange.length > 0 {
                attributed.addAttribute(
                    .backgroundColor,
                    value: DesignTokens.statusError.withAlphaComponent(0.11),
                    range: lineRange
                )
            }
            let errorRange = clampedNSRange(diagnostic.errorRange, maxLength: fullLength)
            if errorRange.length > 0 {
                attributed.addAttributes([
                    .backgroundColor: DesignTokens.statusError.withAlphaComponent(0.28),
                    .foregroundColor: DesignTokens.statusError,
                    .font: NSFont.monospacedSystemFont(ofSize: 12.5, weight: .bold),
                    .underlineStyle: NSUnderlineStyle.thick.rawValue,
                    .underlineColor: DesignTokens.statusError,
                ], range: errorRange)
            }
        }

        return attributed
    }
}

extension TextClipboardSplitView: NSMenuDelegate {
    func menuWillOpen(_ menu: NSMenu) {
        onContextMenuStateChanged?(true)
    }

    func menuDidClose(_ menu: NSMenu) {
        onContextMenuStateChanged?(false)
    }
}

// MARK: - 列表单行视图

@MainActor
private final class TextClipboardRowView: NSView {
    private static let starAmber = NSColor(srgbRed: 1.0, green: 0.71, blue: 0.16, alpha: 1)

    var onSelect: ((Int) -> Void)?
    var onDoubleClick: ((Int) -> Void)?
    var onRightClick: ((Int, NSEvent, NSView) -> Void)?
    var onToggleStar: ((Int) -> Void)?
    var onDelete: ((Int) -> Void)?

    private var index: Int = 0
    private var isSelectedRow = false
    private var isHovered = false
    private var trackingArea: NSTrackingArea?

    private let indexBadgeView = NSView()
    private let indexBadgeLabel = NSTextField(labelWithString: "")
    private let indexStarIcon = NSImageView()
    private let indexKindIcon = NSImageView()

    private let titleLabel = NSTextField(labelWithString: "")
    private let kindBadge = KindOriginBadgeView()
    private let metaLabel = NSTextField(labelWithString: "")
    private let metaStack = NSStackView()

    private let starActionButton = RowHoverIconButton(symbol: "star", tooltip: "切换星标 (⌘S)", isDestructive: false)
    private let deleteActionButton = RowHoverIconButton(symbol: "trash", tooltip: "删除 (⌘⌫)", isDestructive: true)
    private let hoverActionsStack = NSStackView()
    private var titleTrailingConstraint: NSLayoutConstraint?
    private var metaTrailingConstraint: NSLayoutConstraint?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = DesignTokens.Radius.lg
        layer?.cornerCurve = .continuous
        buildSubviews()
        applyVisualState()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("TextClipboardRowView 只走代码创建") }

    private func buildSubviews() {
        indexBadgeView.wantsLayer = true
        indexBadgeView.layer?.cornerRadius = 6
        indexBadgeView.layer?.cornerCurve = .continuous
        indexBadgeView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(indexBadgeView)

        indexBadgeLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .semibold)
        indexBadgeLabel.alignment = .center
        indexBadgeLabel.translatesAutoresizingMaskIntoConstraints = false
        indexBadgeView.addSubview(indexBadgeLabel)

        indexStarIcon.image = TBIcon.symbolImage(named: "star.fill", pointSize: 11, weight: .semibold, hierarchical: false)
        indexStarIcon.contentTintColor = Self.starAmber
        indexStarIcon.imageScaling = .scaleProportionallyDown
        indexStarIcon.translatesAutoresizingMaskIntoConstraints = false
        indexBadgeView.addSubview(indexStarIcon)

        indexKindIcon.imageScaling = .scaleProportionallyDown
        indexKindIcon.translatesAutoresizingMaskIntoConstraints = false
        indexBadgeView.addSubview(indexKindIcon)

        titleLabel.font = NSFont.systemFont(ofSize: 13, weight: .medium)
        titleLabel.textColor = DesignTokens.label1
        titleLabel.maximumNumberOfLines = 1
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        addSubview(titleLabel)

        kindBadge.translatesAutoresizingMaskIntoConstraints = false
        kindBadge.setContentHuggingPriority(.required, for: .horizontal)
        kindBadge.setContentCompressionResistancePriority(.required, for: .horizontal)

        metaLabel.font = NSFont.systemFont(ofSize: 11, weight: .regular)
        metaLabel.textColor = DesignTokens.label2
        metaLabel.maximumNumberOfLines = 1
        metaLabel.lineBreakMode = .byTruncatingTail
        metaLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        metaStack.addArrangedSubview(kindBadge)
        metaStack.addArrangedSubview(metaLabel)
        metaStack.orientation = .horizontal
        metaStack.alignment = .centerY
        metaStack.spacing = 5
        metaStack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(metaStack)

        starActionButton.onTap = { [weak self] in
            guard let self else { return }
            self.onToggleStar?(self.index)
        }
        deleteActionButton.onTap = { [weak self] in
            guard let self else { return }
            self.onDelete?(self.index)
        }

        hoverActionsStack.addArrangedSubview(starActionButton)
        hoverActionsStack.addArrangedSubview(deleteActionButton)
        hoverActionsStack.orientation = .horizontal
        hoverActionsStack.alignment = .centerY
        hoverActionsStack.spacing = 2
        hoverActionsStack.isHidden = true
        hoverActionsStack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(hoverActionsStack)

        let titleTrailing = titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -10)
        let metaTrailing = metaStack.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -10)
        titleTrailingConstraint = titleTrailing
        metaTrailingConstraint = metaTrailing

        NSLayoutConstraint.activate([
            indexBadgeView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            indexBadgeView.centerYAnchor.constraint(equalTo: centerYAnchor),
            indexBadgeView.widthAnchor.constraint(equalToConstant: 20),
            indexBadgeView.heightAnchor.constraint(equalToConstant: 20),

            indexBadgeLabel.centerXAnchor.constraint(equalTo: indexBadgeView.centerXAnchor),
            indexBadgeLabel.centerYAnchor.constraint(equalTo: indexBadgeView.centerYAnchor),

            indexStarIcon.centerXAnchor.constraint(equalTo: indexBadgeView.centerXAnchor),
            indexStarIcon.centerYAnchor.constraint(equalTo: indexBadgeView.centerYAnchor),
            indexStarIcon.widthAnchor.constraint(equalToConstant: 12),
            indexStarIcon.heightAnchor.constraint(equalToConstant: 12),

            indexKindIcon.centerXAnchor.constraint(equalTo: indexBadgeView.centerXAnchor),
            indexKindIcon.centerYAnchor.constraint(equalTo: indexBadgeView.centerYAnchor),
            indexKindIcon.widthAnchor.constraint(equalToConstant: 12),
            indexKindIcon.heightAnchor.constraint(equalToConstant: 12),

            starActionButton.widthAnchor.constraint(equalToConstant: 22),
            starActionButton.heightAnchor.constraint(equalToConstant: 22),
            deleteActionButton.widthAnchor.constraint(equalToConstant: 22),
            deleteActionButton.heightAnchor.constraint(equalToConstant: 22),

            hoverActionsStack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            hoverActionsStack.centerYAnchor.constraint(equalTo: centerYAnchor),

            titleLabel.topAnchor.constraint(equalTo: topAnchor, constant: 9),
            titleLabel.leadingAnchor.constraint(equalTo: indexBadgeView.trailingAnchor, constant: 9),
            titleTrailing,

            metaStack.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: 4),
            metaStack.leadingAnchor.constraint(equalTo: titleLabel.leadingAnchor),
            metaTrailing,
        ])
    }

    func configure(
        index: Int,
        match: TextClipboardSearchMatch,
        isSelected: Bool,
        badgeOverride: (title: String, tint: NSColor)? = nil
    ) {
        self.index = index
        self.isSelectedRow = isSelected
        let record = match.record

        // 左侧徽章：星标 -> ★；索引 0..<9 -> 1~9 快捷键胶囊；其余 -> 柔和类型图标
        if record.isStarred {
            indexStarIcon.isHidden = false
            indexBadgeLabel.isHidden = true
            indexKindIcon.isHidden = true
        } else if index < 9 {
            indexStarIcon.isHidden = true
            indexBadgeLabel.isHidden = false
            indexKindIcon.isHidden = true
            indexBadgeLabel.stringValue = "\(index + 1)"
        } else {
            indexStarIcon.isHidden = true
            indexBadgeLabel.isHidden = true
            indexKindIcon.isHidden = false
            indexKindIcon.image = TBIcon.symbolImage(
                named: record.kind.symbolName,
                pointSize: 10.5,
                weight: .medium,
                hierarchical: false
            )
        }

        // 主标题：搜索命中优先展示 matchedSnippet 并主题蓝高亮加粗，否则展示 previewTitle
        if let snippet = match.matchedSnippet, !snippet.isEmpty {
            titleLabel.attributedStringValue = Self.highlightedTitle(snippet, terms: match.matchedTerms)
        } else {
            let fallbackTitle = record.previewTitle.isEmpty
                ? record.text.trimmingCharacters(in: .whitespacesAndNewlines)
                : record.previewTitle
            titleLabel.attributedStringValue = NSAttributedString(
                string: fallbackTitle.isEmpty ? "空白文本" : fallbackTitle,
                attributes: [
                    .font: NSFont.systemFont(ofSize: 13, weight: .medium),
                    .foregroundColor: DesignTokens.label1,
                ]
            )
        }

        // 副元信息：类型/来源微胶囊（JSON 状态优先）+ 来源 App · 相对时间 · 字符/行数
        if let badgeOverride {
            kindBadge.configure(title: badgeOverride.title, tint: badgeOverride.tint)
            kindBadge.isHidden = false
        } else if let badgeInfo = TextClipboardSplitView.badgeDescriptor(for: record) {
            kindBadge.configure(title: badgeInfo.title, tint: badgeInfo.tint)
            kindBadge.isHidden = false
        } else {
            kindBadge.isHidden = true
        }

        var parts: [String] = []
        if let app = record.sourceApp?.trimmingCharacters(in: .whitespacesAndNewlines), !app.isEmpty {
            parts.append(app)
        }
        parts.append(TextClipboardSplitView.relativeTime(from: record.lastUsedAt))
        if record.isMultiline {
            parts.append("\(record.lineCount) 行 · \(record.charCount) 字")
        } else {
            parts.append("\(record.charCount) 字")
        }
        metaLabel.stringValue = parts.joined(separator: " · ")

        starActionButton.setCustomSymbol(
            record.isStarred ? "star.fill" : "star",
            tintOverride: record.isStarred ? Self.starAmber : nil
        )
        starActionButton.toolTip = record.isStarred ? "取消星标 (⌘S)" : "星标置顶 (⌘S)"

        applyVisualState()
    }

    func setSelected(_ selected: Bool) {
        guard isSelectedRow != selected else { return }
        isSelectedRow = selected
        applyVisualState()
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
        if !hoverActionsStack.isHidden {
            let stackLocal = convert(local, to: hoverActionsStack)
            if starActionButton.frame.contains(stackLocal) {
                return starActionButton
            }
            if deleteActionButton.frame.contains(stackLocal) {
                return deleteActionButton
            }
        }
        return self
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyVisualState()
    }

    override func mouseEntered(with event: NSEvent) {
        isHovered = true
        applyVisualState()
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        applyVisualState()
    }

    override func mouseDown(with event: NSEvent) {
        if event.clickCount >= 2 {
            onDoubleClick?(index)
        } else {
            onSelect?(index)
        }
    }

    override func rightMouseDown(with event: NSEvent) {
        onRightClick?(index, event, self)
    }

    private func applyVisualState() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let showHoverActions = isHovered || isSelectedRow
            hoverActionsStack.isHidden = !showHoverActions

            if isSelectedRow {
                layer?.backgroundColor = NSColor(srgbRed: 0.91, green: 0.96, blue: 1.0, alpha: 0.90).cgColor
                layer?.borderWidth = 1.2
                layer?.borderColor = DesignTokens.accent.withAlphaComponent(0.75).cgColor
                indexBadgeView.layer?.backgroundColor = DesignTokens.accentSoft.cgColor
                indexBadgeLabel.textColor = DesignTokens.accent
                indexKindIcon.contentTintColor = DesignTokens.accent
            } else if isHovered {
                layer?.backgroundColor = NSColor(white: 1.0, alpha: 0.86).cgColor
                layer?.borderWidth = 0.5
                layer?.borderColor = NSColor.black.withAlphaComponent(0.10).cgColor
                indexBadgeView.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.06).cgColor
                indexBadgeLabel.textColor = DesignTokens.label2
                indexKindIcon.contentTintColor = DesignTokens.label2
            } else {
                layer?.backgroundColor = NSColor(white: 1.0, alpha: 0.64).cgColor
                layer?.borderWidth = 0.5
                layer?.borderColor = NSColor.black.withAlphaComponent(0.06).cgColor
                indexBadgeView.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.045).cgColor
                indexBadgeLabel.textColor = DesignTokens.label3
                indexKindIcon.contentTintColor = DesignTokens.label3
            }

            // 为悬浮操作钮预留右侧空间，避免文字被按钮遮住
            let trailingReserve: CGFloat = showHoverActions ? -58 : -10
            titleTrailingConstraint?.constant = trailingReserve
            metaTrailingConstraint?.constant = trailingReserve
        }
    }

    private static func highlightedTitle(_ text: String, terms: [String]) -> NSAttributedString {
        let baseFont = NSFont.systemFont(ofSize: 13, weight: .medium)
        let highlightFont = NSFont.systemFont(ofSize: 13, weight: .semibold)
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byTruncatingTail

        let attributed = NSMutableAttributedString(
            string: text,
            attributes: [
                .font: baseFont,
                .foregroundColor: DesignTokens.label1,
                .paragraphStyle: paragraph,
            ]
        )

        let nsText = text as NSString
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

// MARK: - 辅助子视图

@MainActor
private final class FlippedListDocumentView: NSView {
    override var isFlipped: Bool { true }
}

@MainActor
private final class TextSplitHairlineView: NSView {
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        refreshAppearance()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("TextSplitHairlineView 只走代码创建") }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshAppearance()
    }

    private func refreshAppearance() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = DesignTokens.hair.cgColor
        }
    }
}

@MainActor
private final class KindOriginBadgeView: NSView {
    private let label = NSTextField(labelWithString: "")
    private var currentTint: NSColor = DesignTokens.label2

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 4
        layer?.cornerCurve = .continuous

        label.font = NSFont.systemFont(ofSize: 9.5, weight: .semibold)
        label.alignment = .center
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)

        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 15),
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 4.5),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4.5),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("KindOriginBadgeView 只走代码创建") }

    func configure(title: String, tint: NSColor) {
        currentTint = tint
        label.stringValue = title
        refreshAppearance()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshAppearance()
    }

    private func refreshAppearance() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = currentTint.withAlphaComponent(0.11).cgColor
            label.textColor = currentTint
        }
    }
}

@MainActor
private final class ColorSwatchView: NSView {
    private let fillLayer = CALayer()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 7
        layer?.masksToBounds = true
        layer?.borderWidth = 0.75
        layer?.borderColor = NSColor.black.withAlphaComponent(0.18).cgColor
        layer?.backgroundColor = NSColor(white: 0.94, alpha: 1).cgColor

        fillLayer.cornerRadius = 7
        layer?.addSublayer(fillLayer)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("ColorSwatchView 只走代码创建") }

    func setColor(_ color: NSColor) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        fillLayer.backgroundColor = color.cgColor
        CATransaction.commit()
    }

    override func layout() {
        super.layout()
        fillLayer.frame = bounds
    }
}

@MainActor
private final class JSONDiagnosticBannerView: NSView {
    var onTap: ((TextClipboardJSONDiagnostic) -> Void)?

    private var currentDiagnostic: TextClipboardJSONDiagnostic?
    private var isHovered = false
    private var trackingArea: NSTrackingArea?

    private let iconView = NSImageView()
    private let locationPill = NSView()
    private let locationLabel = NSTextField(labelWithString: "")
    private let messageLabel = NSTextField(wrappingLabelWithString: "")
    private let locateLabel = NSTextField(labelWithString: "定位")

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 9
        layer?.cornerCurve = .continuous
        layer?.borderWidth = 0.75

        iconView.image = TBIcon.symbolImage(
            named: "exclamationmark.triangle.fill",
            pointSize: 12.5,
            weight: .semibold,
            hierarchical: false
        )
        iconView.contentTintColor = DesignTokens.statusError
        iconView.imageScaling = .scaleProportionallyDown
        iconView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(iconView)

        locationPill.wantsLayer = true
        locationPill.layer?.cornerRadius = 4.5
        locationPill.layer?.cornerCurve = .continuous
        locationPill.translatesAutoresizingMaskIntoConstraints = false
        locationPill.setContentHuggingPriority(.required, for: .horizontal)
        locationPill.setContentCompressionResistancePriority(.required, for: .horizontal)

        locationLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .semibold)
        locationLabel.textColor = DesignTokens.statusError
        locationLabel.lineBreakMode = .byClipping
        locationLabel.translatesAutoresizingMaskIntoConstraints = false
        locationPill.addSubview(locationLabel)

        messageLabel.font = NSFont.systemFont(ofSize: 11.5, weight: .regular)
        messageLabel.textColor = DesignTokens.label1
        messageLabel.maximumNumberOfLines = 2
        messageLabel.lineBreakMode = .byTruncatingTail
        messageLabel.cell?.truncatesLastVisibleLine = true
        messageLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        messageLabel.translatesAutoresizingMaskIntoConstraints = false

        let bodyStack = NSStackView(views: [locationPill, messageLabel])
        bodyStack.orientation = .vertical
        bodyStack.alignment = .leading
        bodyStack.spacing = 4
        bodyStack.translatesAutoresizingMaskIntoConstraints = false
        bodyStack.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        addSubview(bodyStack)

        locateLabel.font = NSFont.systemFont(ofSize: 11, weight: .medium)
        locateLabel.textColor = DesignTokens.statusError
        locateLabel.setContentHuggingPriority(.required, for: .horizontal)
        locateLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        locateLabel.translatesAutoresizingMaskIntoConstraints = false
        addSubview(locateLabel)

        NSLayoutConstraint.activate([
            iconView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            iconView.topAnchor.constraint(equalTo: topAnchor, constant: 9),
            iconView.widthAnchor.constraint(equalToConstant: 14),
            iconView.heightAnchor.constraint(equalToConstant: 14),

            locationLabel.leadingAnchor.constraint(equalTo: locationPill.leadingAnchor, constant: 5),
            locationLabel.trailingAnchor.constraint(equalTo: locationPill.trailingAnchor, constant: -5),
            locationLabel.topAnchor.constraint(equalTo: locationPill.topAnchor, constant: 1.5),
            locationLabel.bottomAnchor.constraint(equalTo: locationPill.bottomAnchor, constant: -1.5),

            bodyStack.topAnchor.constraint(equalTo: topAnchor, constant: 8),
            bodyStack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -8),
            bodyStack.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: 8),
            bodyStack.trailingAnchor.constraint(lessThanOrEqualTo: locateLabel.leadingAnchor, constant: -8),

            locateLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            locateLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        refreshAppearance()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("JSONDiagnosticBannerView 只走代码创建") }

    func configure(with diagnostic: TextClipboardJSONDiagnostic) {
        currentDiagnostic = diagnostic
        locationLabel.stringValue = "第 \(diagnostic.line) 行 · 第 \(diagnostic.column) 列"
        messageLabel.stringValue = diagnostic.message
        refreshAppearance()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways], owner: self)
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

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshAppearance()
    }

    override func mouseEntered(with event: NSEvent) {
        isHovered = true
        refreshAppearance()
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        refreshAppearance()
    }

    override func mouseDown(with event: NSEvent) {
        guard let diagnostic = currentDiagnostic else { return }
        TactilePress.animate(view: self, pressed: true, scale: 0.985)
        TactilePress.animate(view: self, pressed: false)
        onTap?(diagnostic)
    }

    private func refreshAppearance() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            iconView.contentTintColor = DesignTokens.statusError
            locationLabel.textColor = DesignTokens.statusError
            locateLabel.textColor = DesignTokens.statusError
            messageLabel.textColor = DesignTokens.label1
            locationPill.layer?.backgroundColor = DesignTokens.statusError.withAlphaComponent(0.14).cgColor
            layer?.backgroundColor = DesignTokens.statusError.withAlphaComponent(isHovered ? 0.15 : 0.10).cgColor
            layer?.borderColor = DesignTokens.statusError.withAlphaComponent(isHovered ? 0.38 : 0.26).cgColor
        }
    }
}

@MainActor
private final class CompactHeaderPillButton: NSView {
    var onTap: (() -> Void)?

    private let iconView = NSImageView()
    private let label = NSTextField(labelWithString: "")
    private var isAccent: Bool
    private var isHovered = false
    private var trackingArea: NSTrackingArea?

    init(title: String, symbol: String, isAccent: Bool = false) {
        self.isAccent = isAccent
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 11
        layer?.cornerCurve = .continuous
        layer?.borderWidth = 0.5

        iconView.image = TBIcon.symbolImage(named: symbol, pointSize: 10.5, weight: .medium, hierarchical: false)
        iconView.imageScaling = .scaleProportionallyDown
        iconView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(iconView)

        label.stringValue = title
        label.font = NSFont.systemFont(ofSize: 11, weight: .medium)
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)

        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 22),
            iconView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            iconView.centerYAnchor.constraint(equalTo: centerYAnchor),
            iconView.widthAnchor.constraint(equalToConstant: 12),
            iconView.heightAnchor.constraint(equalToConstant: 12),

            label.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: 3.5),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        refreshAppearance()
    }

    func configure(title: String, symbol: String, isAccent: Bool = false) {
        self.isAccent = isAccent
        iconView.image = TBIcon.symbolImage(named: symbol, pointSize: 10.5, weight: .medium, hierarchical: false)
        label.stringValue = title
        invalidateIntrinsicContentSize()
        refreshAppearance()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("CompactHeaderPillButton 只走代码创建") }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways], owner: self)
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

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshAppearance()
    }

    override func mouseEntered(with event: NSEvent) {
        isHovered = true
        refreshAppearance()
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        refreshAppearance()
    }

    override func mouseDown(with event: NSEvent) {
        TactilePress.animate(view: self, pressed: true, scale: 0.94)
        TactilePress.animate(view: self, pressed: false)
        onTap?()
    }

    private func refreshAppearance() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            if isAccent {
                iconView.contentTintColor = DesignTokens.accent
                label.textColor = DesignTokens.accent
                layer?.backgroundColor = isHovered
                    ? DesignTokens.accent.withAlphaComponent(0.18).cgColor
                    : DesignTokens.accentSoft.cgColor
                layer?.borderColor = DesignTokens.accent.withAlphaComponent(0.30).cgColor
            } else {
                iconView.contentTintColor = DesignTokens.label1
                label.textColor = DesignTokens.label1
                layer?.backgroundColor = isHovered
                    ? DesignTokens.fillHover.cgColor
                    : DesignTokens.fill.cgColor
                layer?.borderColor = DesignTokens.stroke.cgColor
            }
        }
    }
}

@MainActor
private final class DetailStarIconButton: NSView {
    private static let amber = NSColor(srgbRed: 1.0, green: 0.71, blue: 0.16, alpha: 1)

    var onTap: (() -> Void)?

    private let iconView = NSImageView()
    private var isStarred = false
    private var isHovered = false
    private var trackingArea: NSTrackingArea?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 12
        layer?.borderWidth = 0.5
        toolTip = "切换星标 (⌘S)"

        iconView.imageScaling = .scaleProportionallyDown
        iconView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(iconView)

        NSLayoutConstraint.activate([
            iconView.centerXAnchor.constraint(equalTo: centerXAnchor),
            iconView.centerYAnchor.constraint(equalTo: centerYAnchor),
            iconView.widthAnchor.constraint(equalToConstant: 13),
            iconView.heightAnchor.constraint(equalToConstant: 13),
        ])
        refreshAppearance()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("DetailStarIconButton 只走代码创建") }

    func setStarred(_ starred: Bool) {
        isStarred = starred
        refreshAppearance()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways], owner: self)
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

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshAppearance()
    }

    override func mouseEntered(with event: NSEvent) {
        isHovered = true
        refreshAppearance()
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        refreshAppearance()
    }

    override func mouseDown(with event: NSEvent) {
        TactilePress.animate(view: self, pressed: true, scale: 0.92)
        TactilePress.animate(view: self, pressed: false)
        onTap?()
    }

    private func refreshAppearance() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            iconView.image = TBIcon.symbolImage(
                named: isStarred ? "star.fill" : "star",
                pointSize: 12,
                weight: .semibold,
                hierarchical: false
            )
            if isStarred {
                iconView.contentTintColor = Self.amber
                layer?.backgroundColor = NSColor(white: 1.0, alpha: isHovered ? 0.95 : 0.85).cgColor
                layer?.borderColor = Self.amber.withAlphaComponent(0.45).cgColor
            } else {
                iconView.contentTintColor = isHovered ? DesignTokens.label1 : DesignTokens.label2
                layer?.backgroundColor = isHovered ? DesignTokens.fillHover.cgColor : NSColor.clear.cgColor
                layer?.borderColor = isHovered ? NSColor.black.withAlphaComponent(0.10).cgColor : NSColor.clear.cgColor
            }
        }
    }
}

@MainActor
private final class RowHoverIconButton: NSView {
    var onTap: (() -> Void)?

    private let iconView = NSImageView()
    private let isDestructive: Bool
    private var symbolName: String
    private var tintOverride: NSColor?
    private var isHovered = false
    private var trackingArea: NSTrackingArea?

    init(symbol: String, tooltip: String, isDestructive: Bool) {
        self.symbolName = symbol
        self.isDestructive = isDestructive
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 6
        toolTip = tooltip

        iconView.imageScaling = .scaleProportionallyDown
        iconView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(iconView)

        NSLayoutConstraint.activate([
            iconView.centerXAnchor.constraint(equalTo: centerXAnchor),
            iconView.centerYAnchor.constraint(equalTo: centerYAnchor),
            iconView.widthAnchor.constraint(equalToConstant: 12),
            iconView.heightAnchor.constraint(equalToConstant: 12),
        ])
        refreshAppearance()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("RowHoverIconButton 只走代码创建") }

    func setCustomSymbol(_ symbol: String, tintOverride: NSColor?) {
        symbolName = symbol
        self.tintOverride = tintOverride
        refreshAppearance()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways], owner: self)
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

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshAppearance()
    }

    override func mouseEntered(with event: NSEvent) {
        isHovered = true
        refreshAppearance()
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        refreshAppearance()
    }

    override func mouseDown(with event: NSEvent) {
        TactilePress.animate(view: self, pressed: true, scale: 0.90)
        TactilePress.animate(view: self, pressed: false)
        onTap?()
    }

    private func refreshAppearance() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            iconView.image = TBIcon.symbolImage(
                named: symbolName,
                pointSize: 11,
                weight: .medium,
                hierarchical: false
            )
            if isDestructive {
                iconView.contentTintColor = isHovered ? DesignTokens.statusError : DesignTokens.label3
                layer?.backgroundColor = isHovered
                    ? DesignTokens.statusError.withAlphaComponent(0.12).cgColor
                    : NSColor.clear.cgColor
            } else {
                iconView.contentTintColor = tintOverride ?? (isHovered ? DesignTokens.label1 : DesignTokens.label2)
                layer?.backgroundColor = isHovered ? DesignTokens.fillHover.cgColor : NSColor.clear.cgColor
            }
        }
    }
}

@MainActor
private final class ReadOnlyPreviewTextView: NSTextView {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }
}
