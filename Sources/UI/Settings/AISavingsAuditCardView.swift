import AppKit

/// AI 工作流页顶部「瘦身审计」仪器级统计卡（宽度锁定 460pt，自适应垂直高度）。
///
/// 视觉纪律：
/// - 仅使用 Snapcut `.aqua` 中性玻璃语义色阶（`DesignTokens.label1/2/3`、`0.5pt` 发丝线）
/// - 唯一强调色 `DesignTokens.accent` 仅用于对比条左侧「实发占比」实心段（周期切换由 `GlassSegmentedControl` 承担）
/// - 所有数字采用 `.monospacedDigitSystemFont` 等宽数字对齐，无斜体、无 emoji、无装饰光晕或渐变
@MainActor
final class AISavingsAuditCardView: NSView {
    private let cardWidth: CGFloat

    var onPeriodChanged: ((AISavingsPeriod) -> Void)?
    var onScopeChanged: ((AISavingsScope) -> Void)?
    var onRequestClear: (() -> Void)?
    var iconProvider: ((String?) -> NSImage?)?

    private let rootStack = NSStackView()

    // 1. 顶栏（左场景筛选，右统计周期）
    private let scopeSegment: GlassSegmentedControl
    private let periodSegment: GlassSegmentedControl
    private let deliveryCountLabel = NSTextField(labelWithString: "")

    // 2. 空态块
    private let emptyStateContainer = NSView()
    private let emptyTitleLabel = NSTextField(labelWithString: "当前周期暂无瘦身记录")
    private let emptySubtitleLabel = NSTextField(labelWithString: "通过 ⌘↩ 发给 AI，或粘贴/拖图进入下方已启用 Agent 宿主后将自动记录。")

    // 3. 活跃统计块（左右双栏仪器读数 + 双段对比轨）
    private let activeSummaryContainer = NSStackView()
    private let tokenEyebrowLabel = NSTextField(labelWithString: "已省视觉 Token")
    private let tokenHeroLabel = NSTextField(labelWithString: "")
    private let tokenBaselineLabel = NSTextField(labelWithString: "")
    private let bytesEyebrowLabel = NSTextField(labelWithString: "已省传输体积")
    private let bytesHeroLabel = NSTextField(labelWithString: "")
    private let bytesBaselineLabel = NSTextField(labelWithString: "")

    private let trackContainer = NSView()
    private let deliveredBar = NSView()
    private let savedBar = NSView()
    private var deliveredBarWidthConstraint: NSLayoutConstraint!
    private var savedBarLeadingConstraint: NSLayoutConstraint!
    private let deliveredDot = NSView()
    private let savedDot = NSView()
    private let deliveredCaptionLabel = NSTextField(labelWithString: "")
    private let savedCaptionLabel = NSTextField(labelWithString: "")
    private let channelsSummaryLabel = NSTextField(labelWithString: "")

    // 4. 展开开关行 + 静默清空按钮
    private let disclosureSeparator = AuditHairlineView()
    private let disclosureRow = NSView()
    private let disclosureButton = AuditDisclosureButton()
    private let clearButton = AuditQuietActionButton(title: "清空记录")

    // 5. 最近投递明细
    private let recordsWrapper = NSView()
    private let recordsTopHairline = AuditHairlineView()
    private let recordsContentHost = NSView()
    private var currentRecords: [AISavingsRecord] = []
    private var currentScope: AISavingsScope = .all
    private var isRecordsExpanded = false

    // 6. 诚实脚注
    private let footnoteLabel = NSTextField(labelWithString: "图片按像素 ÷ 750、录屏按 1fps 抽帧基线估算（Claude Vision 口径），记录仅存本机。")

    private static let channelOrder: [AISavingsChannel] = [.direct, .paste, .drag, .storyboard, .mcp]

    private static let todayTimeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm"
        return formatter
    }()

    private static let pastDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "MM/dd"
        return formatter
    }()

    init(width: CGFloat) {
        self.cardWidth = width
        self.scopeSegment = GlassSegmentedControl(titles: AISavingsScope.allCases.map(\.title))
        self.periodSegment = GlassSegmentedControl(titles: AISavingsPeriod.allCases.map(\.title))
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true

        buildLayout()
        applyAppearanceColors()
        update(summary: .empty, records: [], period: .today, scope: .all)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("AISavingsAuditCardView 只走代码创建") }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyAppearanceColors()
    }

    // MARK: - 公开刷新接口

    func update(
        summary: AISavingsPeriodSummary,
        records: [AISavingsRecord],
        period: AISavingsPeriod,
        scope: AISavingsScope = .all
    ) {
        currentScope = scope
        if let scopeIndex = AISavingsScope.allCases.firstIndex(of: scope) {
            scopeSegment.setSelectedIndex(scopeIndex, animated: false)
        }
        if let periodIndex = AISavingsPeriod.allCases.firstIndex(of: period) {
            periodSegment.setSelectedIndex(periodIndex, animated: false)
        }

        let wasAlreadyVisible = !activeSummaryContainer.isHidden
        let isEmpty = summary.deliveryCount == 0
        emptyStateContainer.isHidden = !isEmpty
        activeSummaryContainer.isHidden = isEmpty

        if isEmpty {
            let emptyCopy = Self.emptyStateCopy(for: scope)
            emptyTitleLabel.stringValue = emptyCopy.title
            emptySubtitleLabel.stringValue = emptyCopy.subtitle
        } else {
            deliveryCountLabel.stringValue = Self.deliveryCountText(for: summary, scope: scope)
            let positiveInk = Self.positiveDeltaColor

            if summary.savedTokens > 0 {
                tokenEyebrowLabel.stringValue = "已省视觉 Token"
                tokenHeroLabel.attributedStringValue = Self.makeMetricValue(
                    figure: AISavingsFormatter.formatTokens(summary.savedTokens),
                    figureSize: 24,
                    unit: "tok",
                    deltaText: summary.tokenSavedPercent > 0 ? "-\(summary.tokenSavedPercent)%" : nil,
                    deltaColor: positiveInk
                )
            } else {
                tokenEyebrowLabel.stringValue = "实发视觉 Token"
                tokenHeroLabel.attributedStringValue = Self.makeMetricValue(
                    figure: AISavingsFormatter.formatTokens(summary.optimizedTokens),
                    figureSize: 24,
                    unit: "tok",
                    deltaText: nil,
                    deltaColor: positiveInk
                )
            }
            let tokenPrefix = Self.tokenBaselinePrefix(for: scope)
            tokenBaselineLabel.stringValue = "\(tokenPrefix) \(AISavingsFormatter.formatTokens(summary.originalTokens)) → 实发 \(AISavingsFormatter.formatTokens(summary.optimizedTokens))"

            if summary.measuredOriginalBytes > 0 {
                let savedBytes = summary.savedBytes
                if savedBytes > 0 {
                    bytesEyebrowLabel.stringValue = "已省传输体积"
                    bytesHeroLabel.attributedStringValue = Self.makeMetricValue(
                        figure: AISavingsFormatter.formatBytes(savedBytes),
                        figureSize: 20,
                        unit: nil,
                        deltaText: summary.byteSavedPercent > 0 ? "-\(summary.byteSavedPercent)%" : nil,
                        deltaColor: positiveInk
                    )
                } else {
                    bytesEyebrowLabel.stringValue = "实发传输体积"
                    bytesHeroLabel.attributedStringValue = Self.makeMetricValue(
                        figure: AISavingsFormatter.formatBytes(summary.measuredOptimizedBytes),
                        figureSize: 20,
                        unit: nil,
                        deltaText: nil,
                        deltaColor: positiveInk
                    )
                }
                let bytesPrefix = Self.bytesBaselinePrefix(for: scope)
                bytesBaselineLabel.stringValue = "\(bytesPrefix) \(AISavingsFormatter.formatBytes(summary.measuredOriginalBytes)) → 实发 \(AISavingsFormatter.formatBytes(summary.measuredOptimizedBytes))"
            } else {
                bytesEyebrowLabel.stringValue = "实发传输体积"
                bytesHeroLabel.attributedStringValue = Self.makeMetricValue(
                    figure: AISavingsFormatter.formatBytes(summary.totalOptimizedBytes),
                    figureSize: 20,
                    unit: nil,
                    deltaText: nil,
                    deltaColor: positiveInk
                )
                bytesBaselineLabel.stringValue = "等待原始体积对照"
            }

            let channelParts = Self.channelOrder.compactMap { channel -> String? in
                guard let count = summary.channelCounts[channel], count > 0 else { return nil }
                return "\(Self.channelTitle(channel)) \(count)"
            }
            channelsSummaryLabel.stringValue = channelParts.joined(separator: " · ")

            let clampedRatio = min(1.0, max(0.0, summary.deliveredRatio))
            let isZeroVisualTokens = summary.originalTokens > 0 && summary.optimizedTokens == 0
            updateComparisonBar(
                deliveredRatio: clampedRatio,
                hasSavedPortion: summary.savedTokens > 0 && summary.tokenSavedPercent > 0,
                isZeroVisualTokens: isZeroVisualTokens,
                animated: window != nil && wasAlreadyVisible && trackContainer.bounds.width > 0
            )

            deliveredCaptionLabel.stringValue = "实发 \(100 - summary.tokenSavedPercent)%"
            savedCaptionLabel.stringValue = "截省 \(summary.tokenSavedPercent)%"
        }

        currentRecords = Array(records.prefix(50))
        let showDisclosure = summary.deliveryCount > 0 || !records.isEmpty
        disclosureSeparator.isHidden = !showDisclosure
        disclosureRow.isHidden = !showDisclosure
        disclosureButton.configure(
            title: "最近投递记录（\(records.count) 条）",
            expanded: isRecordsExpanded
        )

        if showDisclosure && isRecordsExpanded {
            recordsWrapper.isHidden = false
            rebuildRecordRows()
        } else {
            recordsWrapper.isHidden = true
            clearRecordContentHost()
        }
    }

    // MARK: - 布局构建

    private func buildLayout() {
        rootStack.orientation = .vertical
        rootStack.alignment = .leading
        rootStack.spacing = 10
        rootStack.edgeInsets = NSEdgeInsets(top: 12, left: 0, bottom: 12, right: 0)
        rootStack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(rootStack)

        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: cardWidth),
            rootStack.topAnchor.constraint(equalTo: topAnchor),
            rootStack.bottomAnchor.constraint(equalTo: bottomAnchor),
            rootStack.leadingAnchor.constraint(equalTo: leadingAnchor),
            rootStack.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])

        // 1. Top Bar (28pt)
        let topBar = buildTopBar()
        rootStack.addArrangedSubview(topBar)

        // 2. Hairline (0.5pt)
        rootStack.addArrangedSubview(makeFullWidthHairline())

        // 3a. Empty State
        buildEmptyState()
        rootStack.addArrangedSubview(emptyStateContainer)

        // 3b. Active Summary Block
        buildActiveSummary()
        rootStack.addArrangedSubview(activeSummaryContainer)

        // 4. Disclosure Separator + Header Row (28pt)
        disclosureSeparator.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            disclosureSeparator.widthAnchor.constraint(equalToConstant: cardWidth),
            disclosureSeparator.heightAnchor.constraint(equalToConstant: 0.5),
        ])
        rootStack.addArrangedSubview(disclosureSeparator)

        buildDisclosureRow()
        rootStack.addArrangedSubview(disclosureRow)

        // 5. Expandable Recent Delivery List
        buildRecordsWrapper()
        rootStack.addArrangedSubview(recordsWrapper)

        // 6. Honest Footnote
        footnoteLabel.font = NSFont.systemFont(ofSize: 10, weight: .regular)
        footnoteLabel.textColor = DesignTokens.label3
        footnoteLabel.lineBreakMode = .byTruncatingTail
        footnoteLabel.maximumNumberOfLines = 1
        footnoteLabel.translatesAutoresizingMaskIntoConstraints = false
        footnoteLabel.widthAnchor.constraint(lessThanOrEqualToConstant: cardWidth).isActive = true
        rootStack.addArrangedSubview(footnoteLabel)
    }

    private func buildTopBar() -> NSView {
        scopeSegment.setContentHuggingPriority(.required, for: .horizontal)
        scopeSegment.setContentCompressionResistancePriority(.required, for: .horizontal)
        scopeSegment.onSelect = { [weak self] index in
            guard let self, let scope = AISavingsScope(rawValue: index) else { return }
            self.onScopeChanged?(scope)
        }

        periodSegment.setContentHuggingPriority(.required, for: .horizontal)
        periodSegment.setContentCompressionResistancePriority(.required, for: .horizontal)
        periodSegment.onSelect = { [weak self] index in
            guard let self, let period = AISavingsPeriod(rawValue: index) else { return }
            self.onPeriodChanged?(period)
        }

        let bar = NSStackView(views: [scopeSegment, makeHorizontalSpacer(), periodSegment])
        bar.orientation = .horizontal
        bar.alignment = .centerY
        bar.spacing = 8
        bar.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            bar.widthAnchor.constraint(equalToConstant: cardWidth),
            bar.heightAnchor.constraint(equalToConstant: 28),
        ])
        return bar
    }

    private func buildEmptyState() {
        emptyStateContainer.translatesAutoresizingMaskIntoConstraints = false

        emptyTitleLabel.font = NSFont.systemFont(ofSize: 12.5, weight: .medium)
        emptyTitleLabel.textColor = DesignTokens.label2

        emptySubtitleLabel.font = NSFont.systemFont(ofSize: 11, weight: .regular)
        emptySubtitleLabel.textColor = DesignTokens.label3
        emptySubtitleLabel.maximumNumberOfLines = 2
        emptySubtitleLabel.lineBreakMode = .byWordWrapping
        emptySubtitleLabel.preferredMaxLayoutWidth = cardWidth
        emptySubtitleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let stack = NSStackView(views: [emptyTitleLabel, emptySubtitleLabel])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 4
        stack.edgeInsets = NSEdgeInsets(top: 12, left: 0, bottom: 12, right: 0)
        stack.translatesAutoresizingMaskIntoConstraints = false
        emptyStateContainer.addSubview(stack)

        NSLayoutConstraint.activate([
            emptyStateContainer.widthAnchor.constraint(equalToConstant: cardWidth),
            stack.topAnchor.constraint(equalTo: emptyStateContainer.topAnchor),
            stack.bottomAnchor.constraint(equalTo: emptyStateContainer.bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: emptyStateContainer.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: emptyStateContainer.trailingAnchor),
        ])
    }

    private func buildActiveSummary() {
        activeSummaryContainer.orientation = .vertical
        activeSummaryContainer.alignment = .leading
        activeSummaryContainer.spacing = 12
        activeSummaryContainer.edgeInsets = NSEdgeInsets(top: 4, left: 0, bottom: 2, right: 0)
        activeSummaryContainer.translatesAutoresizingMaskIntoConstraints = false
        activeSummaryContainer.widthAnchor.constraint(equalToConstant: cardWidth).isActive = true

        // 左右两栏仪器读数（左主 222pt + 14pt + 0.5pt 竖发丝线 + 14pt + 右副 209.5pt = 460pt）
        let leftWidth: CGFloat = 222
        let dividerGap: CGFloat = 14
        let rightWidth: CGFloat = cardWidth - leftWidth - dividerGap * 2 - 0.5

        tokenEyebrowLabel.font = NSFont.systemFont(ofSize: 11, weight: .regular)
        tokenEyebrowLabel.textColor = DesignTokens.label3

        tokenHeroLabel.lineBreakMode = .byTruncatingTail
        tokenHeroLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        tokenBaselineLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        tokenBaselineLabel.textColor = DesignTokens.label2
        tokenBaselineLabel.lineBreakMode = .byTruncatingTail
        tokenBaselineLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let leftCol = NSStackView(views: [tokenEyebrowLabel, tokenHeroLabel, tokenBaselineLabel])
        leftCol.orientation = .vertical
        leftCol.alignment = .leading
        leftCol.spacing = 3
        leftCol.setCustomSpacing(2, after: tokenEyebrowLabel)
        leftCol.translatesAutoresizingMaskIntoConstraints = false
        leftCol.widthAnchor.constraint(equalToConstant: leftWidth).isActive = true

        let verticalDivider = AuditHairlineView()
        verticalDivider.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            verticalDivider.widthAnchor.constraint(equalToConstant: 0.5),
            verticalDivider.heightAnchor.constraint(equalToConstant: 46),
        ])

        bytesEyebrowLabel.font = NSFont.systemFont(ofSize: 11, weight: .regular)
        bytesEyebrowLabel.textColor = DesignTokens.label3

        bytesHeroLabel.lineBreakMode = .byTruncatingTail
        bytesHeroLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        bytesBaselineLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        bytesBaselineLabel.textColor = DesignTokens.label2
        bytesBaselineLabel.lineBreakMode = .byTruncatingTail
        bytesBaselineLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let rightCol = NSStackView(views: [bytesEyebrowLabel, bytesHeroLabel, bytesBaselineLabel])
        rightCol.orientation = .vertical
        rightCol.alignment = .leading
        rightCol.spacing = 3
        rightCol.setCustomSpacing(4, after: bytesEyebrowLabel)
        rightCol.translatesAutoresizingMaskIntoConstraints = false
        rightCol.widthAnchor.constraint(equalToConstant: rightWidth).isActive = true

        let metricsRow = NSStackView(views: [leftCol, verticalDivider, rightCol])
        metricsRow.orientation = .horizontal
        metricsRow.alignment = .centerY
        metricsRow.spacing = dividerGap
        metricsRow.translatesAutoresizingMaskIntoConstraints = false
        metricsRow.widthAnchor.constraint(equalToConstant: cardWidth).isActive = true

        // Storage 风格双段对比轨（7pt 高，左蓝实发 + 2pt 间隙 + 右浅绿截省）
        trackContainer.wantsLayer = true
        trackContainer.translatesAutoresizingMaskIntoConstraints = false

        deliveredBar.wantsLayer = true
        deliveredBar.translatesAutoresizingMaskIntoConstraints = false
        deliveredBar.layer?.cornerRadius = 3.5
        deliveredBar.layer?.cornerCurve = .continuous

        savedBar.wantsLayer = true
        savedBar.translatesAutoresizingMaskIntoConstraints = false
        savedBar.layer?.cornerRadius = 3.5
        savedBar.layer?.cornerCurve = .continuous
        savedBar.layer?.borderWidth = 0.5

        trackContainer.addSubview(deliveredBar)
        trackContainer.addSubview(savedBar)

        deliveredBarWidthConstraint = deliveredBar.widthAnchor.constraint(equalToConstant: 6)
        savedBarLeadingConstraint = savedBar.leadingAnchor.constraint(equalTo: deliveredBar.trailingAnchor, constant: 2.5)
        NSLayoutConstraint.activate([
            trackContainer.widthAnchor.constraint(equalToConstant: cardWidth),
            trackContainer.heightAnchor.constraint(equalToConstant: 7),
            deliveredBar.leadingAnchor.constraint(equalTo: trackContainer.leadingAnchor),
            deliveredBar.topAnchor.constraint(equalTo: trackContainer.topAnchor),
            deliveredBar.bottomAnchor.constraint(equalTo: trackContainer.bottomAnchor),
            deliveredBarWidthConstraint,
            savedBarLeadingConstraint,
            savedBar.trailingAnchor.constraint(equalTo: trackContainer.trailingAnchor),
            savedBar.topAnchor.constraint(equalTo: trackContainer.topAnchor),
            savedBar.bottomAnchor.constraint(equalTo: trackContainer.bottomAnchor),
        ])

        deliveredDot.wantsLayer = true
        deliveredDot.translatesAutoresizingMaskIntoConstraints = false
        deliveredDot.layer?.cornerRadius = 2
        deliveredDot.layer?.cornerCurve = .continuous
        NSLayoutConstraint.activate([
            deliveredDot.widthAnchor.constraint(equalToConstant: 6),
            deliveredDot.heightAnchor.constraint(equalToConstant: 6),
        ])

        savedDot.wantsLayer = true
        savedDot.translatesAutoresizingMaskIntoConstraints = false
        savedDot.layer?.cornerRadius = 2
        savedDot.layer?.cornerCurve = .continuous
        savedDot.layer?.borderWidth = 0.5
        NSLayoutConstraint.activate([
            savedDot.widthAnchor.constraint(equalToConstant: 6),
            savedDot.heightAnchor.constraint(equalToConstant: 6),
        ])

        deliveredCaptionLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .regular)
        deliveredCaptionLabel.textColor = DesignTokens.label2
        deliveredCaptionLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

        savedCaptionLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .regular)
        savedCaptionLabel.textColor = DesignTokens.label2
        savedCaptionLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

        deliveryCountLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        deliveryCountLabel.textColor = DesignTokens.label2
        deliveryCountLabel.lineBreakMode = .byTruncatingTail
        deliveryCountLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        channelsSummaryLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .regular)
        channelsSummaryLabel.textColor = DesignTokens.label3
        channelsSummaryLabel.alignment = .right
        channelsSummaryLabel.lineBreakMode = .byTruncatingTail
        channelsSummaryLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let summaryHeaderRow = NSStackView(views: [deliveryCountLabel, makeHorizontalSpacer(), channelsSummaryLabel])
        summaryHeaderRow.orientation = .horizontal
        summaryHeaderRow.alignment = .centerY
        summaryHeaderRow.spacing = 8
        summaryHeaderRow.translatesAutoresizingMaskIntoConstraints = false
        summaryHeaderRow.widthAnchor.constraint(equalToConstant: cardWidth).isActive = true

        let deliveredLegend = NSStackView(views: [deliveredDot, deliveredCaptionLabel])
        deliveredLegend.orientation = .horizontal
        deliveredLegend.alignment = .centerY
        deliveredLegend.spacing = 5

        let savedLegend = NSStackView(views: [savedDot, savedCaptionLabel])
        savedLegend.orientation = .horizontal
        savedLegend.alignment = .centerY
        savedLegend.spacing = 5

        let legendRow = NSStackView(views: [deliveredLegend, savedLegend, makeHorizontalSpacer()])
        legendRow.orientation = .horizontal
        legendRow.alignment = .centerY
        legendRow.spacing = 12
        legendRow.translatesAutoresizingMaskIntoConstraints = false
        legendRow.widthAnchor.constraint(equalToConstant: cardWidth).isActive = true

        let trackGroup = NSStackView(views: [trackContainer, legendRow])
        trackGroup.orientation = .vertical
        trackGroup.alignment = .leading
        trackGroup.spacing = 6
        trackGroup.translatesAutoresizingMaskIntoConstraints = false
        trackGroup.widthAnchor.constraint(equalToConstant: cardWidth).isActive = true

        activeSummaryContainer.addArrangedSubview(summaryHeaderRow)
        activeSummaryContainer.addArrangedSubview(metricsRow)
        activeSummaryContainer.addArrangedSubview(trackGroup)
        activeSummaryContainer.setCustomSpacing(8, after: summaryHeaderRow)
    }

    private func buildDisclosureRow() {
        disclosureRow.translatesAutoresizingMaskIntoConstraints = false

        disclosureButton.onToggle = { [weak self] in
            self?.toggleRecordsExpanded()
        }

        clearButton.onAction = { [weak self] in
            self?.clearButtonClicked()
        }

        let rowStack = NSStackView(views: [disclosureButton, makeHorizontalSpacer(), clearButton])
        rowStack.orientation = .horizontal
        rowStack.alignment = .centerY
        rowStack.spacing = 8
        rowStack.translatesAutoresizingMaskIntoConstraints = false
        disclosureRow.addSubview(rowStack)

        NSLayoutConstraint.activate([
            disclosureRow.widthAnchor.constraint(equalToConstant: cardWidth),
            disclosureRow.heightAnchor.constraint(equalToConstant: 28),
            rowStack.leadingAnchor.constraint(equalTo: disclosureRow.leadingAnchor),
            rowStack.trailingAnchor.constraint(equalTo: disclosureRow.trailingAnchor),
            rowStack.centerYAnchor.constraint(equalTo: disclosureRow.centerYAnchor),
        ])
    }

    private func buildRecordsWrapper() {
        recordsWrapper.translatesAutoresizingMaskIntoConstraints = false
        recordsTopHairline.translatesAutoresizingMaskIntoConstraints = false
        recordsContentHost.translatesAutoresizingMaskIntoConstraints = false

        recordsWrapper.addSubview(recordsTopHairline)
        recordsWrapper.addSubview(recordsContentHost)

        NSLayoutConstraint.activate([
            recordsWrapper.widthAnchor.constraint(equalToConstant: cardWidth),
            recordsTopHairline.topAnchor.constraint(equalTo: recordsWrapper.topAnchor),
            recordsTopHairline.leadingAnchor.constraint(equalTo: recordsWrapper.leadingAnchor),
            recordsTopHairline.trailingAnchor.constraint(equalTo: recordsWrapper.trailingAnchor),
            recordsTopHairline.heightAnchor.constraint(equalToConstant: 0.5),
            recordsContentHost.topAnchor.constraint(equalTo: recordsTopHairline.bottomAnchor),
            recordsContentHost.leadingAnchor.constraint(equalTo: recordsWrapper.leadingAnchor),
            recordsContentHost.trailingAnchor.constraint(equalTo: recordsWrapper.trailingAnchor),
            recordsContentHost.bottomAnchor.constraint(equalTo: recordsWrapper.bottomAnchor),
        ])
    }

    // MARK: - 交互与列表渲染

    @objc private func clearButtonClicked() {
        onRequestClear?()
    }

    private func toggleRecordsExpanded() {
        isRecordsExpanded.toggle()
        disclosureButton.configure(
            title: "最近投递记录（\(currentRecords.count) 条）",
            expanded: isRecordsExpanded
        )
        if isRecordsExpanded && !currentRecords.isEmpty {
            recordsWrapper.isHidden = false
            rebuildRecordRows()
        } else {
            recordsWrapper.isHidden = true
            clearRecordContentHost()
        }
    }

    private func clearRecordContentHost() {
        recordsContentHost.subviews.forEach { $0.removeFromSuperview() }
    }

    private func rebuildRecordRows() {
        clearRecordContentHost()
        guard !currentRecords.isEmpty else { return }

        let listStack = NSStackView()
        listStack.orientation = .vertical
        listStack.alignment = .leading
        listStack.spacing = 0
        listStack.edgeInsets = NSEdgeInsetsZero
        listStack.translatesAutoresizingMaskIntoConstraints = false

        for (index, record) in currentRecords.enumerated() {
            if index > 0 {
                listStack.addArrangedSubview(makeFullWidthHairline())
            }
            let icon = iconProvider?(record.targetBundleID)
            let row = AuditRecordRowView(
                record: record,
                width: cardWidth,
                appIcon: icon,
                channelBadgeText: Self.recordChannelBadgeText(for: record, scope: currentScope),
                detailSubtitle: Self.recordDetailSubtitle(for: record),
                fallbackSymbol: Self.fallbackSymbolName(for: record.channel),
                formattedTime: Self.formatTimestamp(record.timestamp)
            )
            listStack.addArrangedSubview(row)
        }

        if currentRecords.count <= 6 {
            recordsContentHost.addSubview(listStack)
            NSLayoutConstraint.activate([
                listStack.topAnchor.constraint(equalTo: recordsContentHost.topAnchor),
                listStack.leadingAnchor.constraint(equalTo: recordsContentHost.leadingAnchor),
                listStack.trailingAnchor.constraint(equalTo: recordsContentHost.trailingAnchor),
                listStack.bottomAnchor.constraint(equalTo: recordsContentHost.bottomAnchor),
            ])
        } else {
            let scrollView = NSScrollView()
            scrollView.drawsBackground = false
            scrollView.borderType = .noBorder
            scrollView.hasVerticalScroller = true
            scrollView.hasHorizontalScroller = false
            scrollView.autohidesScrollers = true
            scrollView.scrollerStyle = .overlay
            scrollView.automaticallyAdjustsContentInsets = false
            scrollView.contentInsets = NSEdgeInsetsZero
            scrollView.translatesAutoresizingMaskIntoConstraints = false

            let docView = AuditFlippedView()
            docView.translatesAutoresizingMaskIntoConstraints = false
            docView.addSubview(listStack)
            scrollView.documentView = docView

            recordsContentHost.addSubview(scrollView)
            NSLayoutConstraint.activate([
                scrollView.topAnchor.constraint(equalTo: recordsContentHost.topAnchor),
                scrollView.leadingAnchor.constraint(equalTo: recordsContentHost.leadingAnchor),
                scrollView.trailingAnchor.constraint(equalTo: recordsContentHost.trailingAnchor),
                scrollView.bottomAnchor.constraint(equalTo: recordsContentHost.bottomAnchor),
                scrollView.heightAnchor.constraint(equalToConstant: 256),

                docView.topAnchor.constraint(equalTo: scrollView.contentView.topAnchor),
                docView.leadingAnchor.constraint(equalTo: scrollView.contentView.leadingAnchor),
                docView.trailingAnchor.constraint(equalTo: scrollView.contentView.trailingAnchor),

                listStack.topAnchor.constraint(equalTo: docView.topAnchor),
                listStack.leadingAnchor.constraint(equalTo: docView.leadingAnchor),
                listStack.trailingAnchor.constraint(equalTo: docView.trailingAnchor),
                listStack.bottomAnchor.constraint(equalTo: docView.bottomAnchor),
            ])
        }
    }

    private func updateComparisonBar(
        deliveredRatio: Double,
        hasSavedPortion: Bool,
        isZeroVisualTokens: Bool,
        animated: Bool
    ) {
        let gap: CGFloat = 2.5
        let targetWidth: CGFloat
        if hasSavedPortion && isZeroVisualTokens {
            deliveredBar.isHidden = true
            savedBar.isHidden = false
            targetWidth = 0
            savedBarLeadingConstraint.constant = 0
        } else if hasSavedPortion {
            let maxDelivered = max(8, cardWidth - gap - 8)
            deliveredBar.isHidden = false
            savedBar.isHidden = false
            targetWidth = min(maxDelivered, max(8, round(cardWidth * deliveredRatio)))
            savedBarLeadingConstraint.constant = gap
        } else {
            deliveredBar.isHidden = false
            savedBar.isHidden = true
            targetWidth = cardWidth
            savedBarLeadingConstraint.constant = 0
        }
        deliveredBarWidthConstraint.constant = targetWidth
        if animated, !DesignTokens.Motion.reduceMotion {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.20
                context.timingFunction = DesignTokens.Motion.easeOutStrong
                context.allowsImplicitAnimation = true
                trackContainer.layoutSubtreeIfNeeded()
            }
        } else {
            trackContainer.layoutSubtreeIfNeeded()
        }
    }

    private func applyAppearanceColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let deliveredFill = DesignTokens.accent.withAlphaComponent(0.90)
            let savedFill = NSColor(srgbRed: 0.08, green: 0.56, blue: 0.22, alpha: 0.16)
            let savedStroke = NSColor(srgbRed: 0.08, green: 0.56, blue: 0.22, alpha: 0.28)
            deliveredBar.layer?.backgroundColor = deliveredFill.cgColor
            savedBar.layer?.backgroundColor = savedFill.cgColor
            savedBar.layer?.borderColor = savedStroke.cgColor
            deliveredDot.layer?.backgroundColor = deliveredFill.cgColor
            savedDot.layer?.backgroundColor = NSColor(srgbRed: 0.08, green: 0.56, blue: 0.22, alpha: 0.32).cgColor
            savedDot.layer?.borderColor = NSColor(srgbRed: 0.08, green: 0.56, blue: 0.22, alpha: 0.45).cgColor
        }
    }

    private static let positiveDeltaColor = NSColor(srgbRed: 0.08, green: 0.56, blue: 0.22, alpha: 1)

    private static func makeMetricValue(
        figure: String,
        figureSize: CGFloat,
        unit: String?,
        deltaText: String?,
        deltaColor: NSColor
    ) -> NSAttributedString {
        let result = NSMutableAttributedString(
            string: figure,
            attributes: [
                .font: NSFont.monospacedDigitSystemFont(ofSize: figureSize, weight: .semibold),
                .foregroundColor: DesignTokens.label1,
            ]
        )
        if let unit, !unit.isEmpty {
            result.append(NSAttributedString(
                string: " \(unit)",
                attributes: [
                    .font: NSFont.systemFont(ofSize: 12, weight: .regular),
                    .foregroundColor: DesignTokens.label2,
                ]
            ))
        }
        if let deltaText, !deltaText.isEmpty {
            result.append(NSAttributedString(
                string: "  \(deltaText)",
                attributes: [
                    .font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium),
                    .foregroundColor: deltaColor,
                ]
            ))
        }
        return result
    }

    // MARK: - 辅助方法

    private func makeFullWidthHairline() -> NSView {
        let hair = AuditHairlineView()
        hair.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            hair.widthAnchor.constraint(equalToConstant: cardWidth),
            hair.heightAnchor.constraint(equalToConstant: 0.5),
        ])
        return hair
    }

    private func makeHorizontalSpacer() -> NSView {
        let spacer = NSView()
        spacer.translatesAutoresizingMaskIntoConstraints = false
        spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        spacer.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        return spacer
    }

    private static func deliveryCountText(
        for summary: AISavingsPeriodSummary,
        scope: AISavingsScope
    ) -> String {
        switch scope {
        case .all:
            if summary.imageDeliveryCount > 0 && summary.recordingDeliveryCount > 0 {
                return "共 \(summary.deliveryCount) 次瘦身 · 图片 \(summary.imageDeliveryCount) · 录屏 \(summary.recordingDeliveryCount)"
            }
            return "共 \(summary.deliveryCount) 次瘦身投递"
        case .image:
            return "共 \(summary.deliveryCount) 次图片瘦身"
        case .recording:
            return "共 \(summary.deliveryCount) 次录屏瘦身"
        }
    }

    private static func emptyStateCopy(for scope: AISavingsScope) -> (title: String, subtitle: String) {
        switch scope {
        case .all:
            return (
                "当前周期暂无瘦身记录",
                "通过 ⌘↩ 发给 AI，或粘贴/拖图进入下方已启用 Agent 宿主后将自动记录。"
            )
        case .image:
            return (
                "当前周期暂无图片瘦身记录",
                "通过 ⌘↩ 发给 AI，或粘贴/拖图进入下方已启用 Agent 宿主后将自动记录。"
            )
        case .recording:
            return (
                "当前周期暂无录屏瘦身记录",
                "通过录屏 ⌘↩ AI 分镜，或由 Agent 经 MCP 体检/抽帧录屏后将自动记录。"
            )
        }
    }

    private static func tokenBaselinePrefix(for scope: AISavingsScope) -> String {
        switch scope {
        case .all: return "原始"
        case .image: return "原图"
        case .recording: return "原视频帧"
        }
    }

    private static func bytesBaselinePrefix(for scope: AISavingsScope) -> String {
        switch scope {
        case .all: return "原始"
        case .image: return "原图"
        case .recording: return "原视频"
        }
    }

    private static func channelTitle(_ channel: AISavingsChannel) -> String {
        switch channel {
        case .direct: return "直发"
        case .paste: return "粘贴"
        case .drag: return "拖拽"
        case .storyboard: return "分镜"
        case .mcp: return "MCP"
        }
    }

    private static func recordChannelBadgeText(for record: AISavingsRecord, scope: AISavingsScope) -> String {
        let note = record.detailNote?.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasNote = (note?.isEmpty == false)
        let showRecordingTag = (scope == .all && record.mediaKind == .recording)

        var parts: [String] = []
        if showRecordingTag {
            parts.append("录屏")
        }

        switch record.channel {
        case .direct:
            parts.append(record.itemCount > 1 ? "直发 · 切 \(record.itemCount) 段" : "直发")
        case .paste:
            parts.append("粘贴")
        case .drag:
            parts.append("拖拽")
        case .storyboard:
            if !hasNote {
                parts.append("分镜 · \(record.itemCount) 帧")
            }
        case .mcp:
            let duplicatesHost = record.targetHostName.caseInsensitiveCompare("MCP") == .orderedSame
            if !duplicatesHost || (!showRecordingTag && !hasNote) {
                parts.append("MCP")
            }
        }

        if let note, !note.isEmpty {
            parts.append(note)
        }
        return parts.joined(separator: " · ")
    }

    private static func recordDetailSubtitle(for record: AISavingsRecord) -> String {
        let bytesPart: String
        if let orig = record.originalBytes {
            bytesPart = "\(AISavingsFormatter.formatBytes(orig)) → \(AISavingsFormatter.formatBytes(record.optimizedBytes))"
        } else {
            bytesPart = "实发 \(AISavingsFormatter.formatBytes(record.optimizedBytes))"
        }

        if record.optimizedTokens == 0 {
            if record.originalWidth > 0 && record.originalHeight > 0 {
                return "\(record.originalWidth)×\(record.originalHeight) · 仅传文本 · \(bytesPart)"
            }
            return "0 视觉 tok · \(bytesPart)"
        }

        if record.optimizedWidth > 0 && record.optimizedHeight > 0 {
            return "\(record.originalWidth)×\(record.originalHeight) → \(record.optimizedWidth)×\(record.optimizedHeight) · \(bytesPart)"
        }
        if record.originalWidth > 0 && record.originalHeight > 0 {
            return "\(record.originalWidth)×\(record.originalHeight) · \(bytesPart)"
        }
        return bytesPart
    }

    private static func fallbackSymbolName(for channel: AISavingsChannel) -> String {
        switch channel {
        case .mcp: return "terminal"
        case .direct: return "paperplane"
        case .paste: return "doc.on.clipboard"
        case .drag: return "arrow.up.right.square"
        case .storyboard: return "film"
        }
    }

    private static func formatTimestamp(_ date: Date) -> String {
        if Calendar.current.isDateInToday(date) {
            return todayTimeFormatter.string(from: date)
        }
        return pastDateFormatter.string(from: date)
    }
}

// MARK: - 私有子视图

@MainActor
private final class AuditHairlineView: NSView {
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        applyColor()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("unsupported") }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyColor()
    }

    private func applyColor() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = DesignTokens.hair.cgColor
        }
    }
}

private final class AuditFlippedView: NSView {
    override var isFlipped: Bool { true }
}

@MainActor
private final class AuditQuietActionButton: NSView {
    var onAction: (() -> Void)?

    private let label = NSTextField(labelWithString: "")
    private var trackingArea: NSTrackingArea?
    private var isHovered = false

    init(title: String) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        label.stringValue = title
        label.font = NSFont.systemFont(ofSize: 11.5, weight: .regular)
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 4),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
            label.topAnchor.constraint(equalTo: topAnchor, constant: 3),
            label.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -3),
        ])
        updateColor()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("unsupported") }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingArea { removeTrackingArea(existing) }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        isHovered = true
        updateColor()
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        updateColor()
    }

    override func mouseUp(with event: NSEvent) {
        let local = convert(event.locationInWindow, from: nil)
        if bounds.contains(local) {
            onAction?()
        }
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .pointingHand)
    }

    private func updateColor() {
        label.textColor = isHovered ? DesignTokens.statusError : DesignTokens.label3
    }
}

@MainActor
private final class AuditDisclosureButton: NSView {
    var onToggle: (() -> Void)?

    private let chevronView = NSImageView()
    private let titleLabel = NSTextField(labelWithString: "")
    private var trackingArea: NSTrackingArea?
    private var isHovered = false
    private var isExpanded = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        translatesAutoresizingMaskIntoConstraints = false

        chevronView.translatesAutoresizingMaskIntoConstraints = false
        chevronView.setContentHuggingPriority(.required, for: .horizontal)
        chevronView.setContentCompressionResistancePriority(.required, for: .horizontal)

        titleLabel.font = NSFont.systemFont(ofSize: 11.5, weight: .medium)
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.translatesAutoresizingMaskIntoConstraints = false

        let stack = NSStackView(views: [chevronView, titleLabel])
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 5
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)

        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 24),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        applyStyle()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("unsupported") }

    func configure(title: String, expanded: Bool) {
        isExpanded = expanded
        titleLabel.stringValue = title
        let symbolName = expanded ? "chevron.down" : "chevron.right"
        let config = NSImage.SymbolConfiguration(pointSize: 9.5, weight: .semibold, scale: .medium)
            .applying(.preferringMonochrome())
        chevronView.image = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil)?
            .withSymbolConfiguration(config)
        applyStyle()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        addCursorRect(bounds, cursor: .pointingHand)
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if newWindow == nil && isHovered {
            isHovered = false
            applyStyle()
        }
    }

    override func mouseEntered(with event: NSEvent) {
        isHovered = true
        applyStyle()
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        applyStyle()
    }

    override func mouseUp(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        isHovered = false
        applyStyle()
        if bounds.contains(point) {
            onToggle?()
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyStyle()
    }

    private func applyStyle() {
        let color = isHovered ? DesignTokens.label1 : DesignTokens.label2
        titleLabel.textColor = color
        chevronView.contentTintColor = color
    }
}

@MainActor
private final class AuditRecordRowView: NSView {
    private let iconSlot = NSView()
    private let isFallbackIcon: Bool

    init(
        record: AISavingsRecord,
        width: CGFloat,
        appIcon: NSImage?,
        channelBadgeText: String,
        detailSubtitle: String,
        fallbackSymbol: String,
        formattedTime: String
    ) {
        self.isFallbackIcon = (appIcon == nil)
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false

        iconSlot.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            iconSlot.widthAnchor.constraint(equalToConstant: 20),
            iconSlot.heightAnchor.constraint(equalToConstant: 20),
        ])

        if let appIcon {
            let imageView = NSImageView(image: appIcon)
            imageView.imageScaling = .scaleProportionallyUpOrDown
            imageView.translatesAutoresizingMaskIntoConstraints = false
            iconSlot.addSubview(imageView)
            NSLayoutConstraint.activate([
                imageView.centerXAnchor.constraint(equalTo: iconSlot.centerXAnchor),
                imageView.centerYAnchor.constraint(equalTo: iconSlot.centerYAnchor),
                imageView.widthAnchor.constraint(equalToConstant: 20),
                imageView.heightAnchor.constraint(equalToConstant: 20),
            ])
        } else {
            iconSlot.wantsLayer = true
            iconSlot.layer?.cornerRadius = 5
            iconSlot.layer?.cornerCurve = .continuous
            let symbolView = NSImageView()
            let config = NSImage.SymbolConfiguration(pointSize: 12, weight: .medium)
                .applying(.preferringMonochrome())
            symbolView.image = NSImage(systemSymbolName: fallbackSymbol, accessibilityDescription: nil)?
                .withSymbolConfiguration(config)
            symbolView.contentTintColor = DesignTokens.label3
            symbolView.imageScaling = .scaleProportionallyDown
            symbolView.translatesAutoresizingMaskIntoConstraints = false
            iconSlot.addSubview(symbolView)
            NSLayoutConstraint.activate([
                symbolView.centerXAnchor.constraint(equalTo: iconSlot.centerXAnchor),
                symbolView.centerYAnchor.constraint(equalTo: iconSlot.centerYAnchor),
                symbolView.widthAnchor.constraint(lessThanOrEqualToConstant: 16),
                symbolView.heightAnchor.constraint(lessThanOrEqualToConstant: 16),
            ])
        }

        // Middle vertical stack
        let line1Label = NSTextField(labelWithString: "")
        line1Label.lineBreakMode = .byTruncatingTail
        line1Label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let line1Attr = NSMutableAttributedString(
            string: record.targetHostName,
            attributes: [
                .font: NSFont.systemFont(ofSize: 12, weight: .medium),
                .foregroundColor: DesignTokens.label1,
            ]
        )
        line1Attr.append(NSAttributedString(
            string: " · \(channelBadgeText)",
            attributes: [
                .font: NSFont.systemFont(ofSize: 11.5, weight: .regular),
                .foregroundColor: DesignTokens.label2,
            ]
        ))
        line1Label.attributedStringValue = line1Attr

        let line2Label = NSTextField(labelWithString: detailSubtitle)
        line2Label.font = NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .regular)
        line2Label.textColor = DesignTokens.label2
        line2Label.lineBreakMode = .byTruncatingTail
        line2Label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let middleStack = NSStackView(views: [line1Label, line2Label])
        middleStack.orientation = .vertical
        middleStack.alignment = .leading
        middleStack.spacing = 1
        middleStack.setContentHuggingPriority(.init(200), for: .horizontal)
        middleStack.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        // Right vertical stack
        let savedText: String
        let rightLine1Color: NSColor
        let percentPrefix: String
        if record.savedTokens > 0 {
            savedText = "-\(AISavingsFormatter.formatTokens(record.savedTokens)) tok"
            rightLine1Color = DesignTokens.label1
            percentPrefix = record.tokenSavedPercent > 0 ? "省 \(record.tokenSavedPercent)% · " : "已瘦身 · "
        } else if record.savedBytes > 0 {
            savedText = "-\(AISavingsFormatter.formatBytes(record.savedBytes))"
            rightLine1Color = DesignTokens.label1
            if let bytePct = record.byteSavedPercent, bytePct > 0 {
                percentPrefix = "省 \(bytePct)% 体积 · "
            } else {
                percentPrefix = "已压体积 · "
            }
        } else {
            savedText = "0 tok"
            rightLine1Color = DesignTokens.label3
            percentPrefix = "已最优 · "
        }
        let rightLine1 = NSTextField(labelWithString: savedText)
        rightLine1.font = NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .semibold)
        rightLine1.textColor = rightLine1Color
        rightLine1.alignment = .right
        rightLine1.setContentHuggingPriority(.required, for: .horizontal)
        rightLine1.setContentCompressionResistancePriority(.required, for: .horizontal)

        let rightLine2 = NSTextField(labelWithString: percentPrefix + formattedTime)
        rightLine2.font = NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .regular)
        rightLine2.textColor = DesignTokens.label3
        rightLine2.alignment = .right
        rightLine2.setContentHuggingPriority(.required, for: .horizontal)
        rightLine2.setContentCompressionResistancePriority(.required, for: .horizontal)

        let rightStack = NSStackView(views: [rightLine1, rightLine2])
        rightStack.orientation = .vertical
        rightStack.alignment = .trailing
        rightStack.spacing = 1
        rightStack.setContentHuggingPriority(.required, for: .horizontal)
        rightStack.setContentCompressionResistancePriority(.required, for: .horizontal)

        let spacer = NSView()
        spacer.translatesAutoresizingMaskIntoConstraints = false
        spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        spacer.setContentCompressionResistancePriority(.init(1), for: .horizontal)

        let row = NSStackView(views: [iconSlot, middleStack, spacer, rightStack])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 10
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)

        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: width),
            heightAnchor.constraint(equalToConstant: 42),
            row.leadingAnchor.constraint(equalTo: leadingAnchor),
            row.trailingAnchor.constraint(equalTo: trailingAnchor),
            row.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])

        applyAppearanceColors()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("unsupported") }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyAppearanceColors()
    }

    private func applyAppearanceColors() {
        guard isFallbackIcon else { return }
        effectiveAppearance.performAsCurrentDrawingAppearance {
            iconSlot.layer?.backgroundColor = DesignTokens.fill.cgColor
        }
    }
}
