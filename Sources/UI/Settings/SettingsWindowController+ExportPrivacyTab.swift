import AppKit
import Carbon.HIToolbox
import UniformTypeIdentifiers

@MainActor
extension SettingsWindowController {
    // MARK: - 2. 导出与脱敏 Tab

    func buildExportPrivacyPane() {
        let header = makePageHeader(
            title: "导出与脱敏",
            subtitle: "图片导出格式、1× 逻辑分辨率与自动隐私脱敏规则"
        )

        // 卡片 1：截图与导出（合并原保存路径、命名与导出格式偏好）
        afterCapturePopup = GlassPopUpButton()
        afterCapturePopup.widthAnchor.constraint(equalToConstant: 156).isActive = true
        afterCapturePopup.configure(
            items: AppSettings.AfterCaptureAction.allCases.map { (Self.afterCaptureLabel($0), $0.rawValue) },
            selectedRawValue: settings.afterCapture.rawValue
        )
        afterCapturePopup.onSelect = { [weak self] raw in self?.afterCaptureChanged(raw) }

        let chooseButton = GlassMiniButton(title: "更改…")
        chooseButton.target = self
        chooseButton.action = #selector(chooseDirectory(_:))

        let (saveDirRow, saveDirSub) = settingRowWithMutableSubtitle(
            "保存目录",
            initialSubtitle: settings.saveDirectoryPath,
            subtitleSymbol: "folder",
            subtitleTint: DesignTokens.label2,
            trailing: [chooseButton]
        )
        pathSubtitleLabel = saveDirSub
        pathSubtitleLabel.lineBreakMode = .byTruncatingMiddle

        filenamePopup = GlassPopUpButton()
        filenamePopup.widthAnchor.constraint(equalToConstant: 156).isActive = true
        filenamePopup.configure(
            items: AppSettings.FilenameStyle.allCases.map { (Self.filenameLabel($0), $0.rawValue) },
            selectedRawValue: settings.filenameStyle.rawValue
        )
        filenamePopup.onSelect = { [weak self] raw in self?.filenameChanged(raw) }

        imageExportFormatSegment = GlassSegmentedControl(
            titles: ImageExportFormat.allCases.map(\.displayName)
        )
        imageExportFormatSegment.onSelect = { [weak self] index in
            self?.imageExportFormatChanged(index)
        }

        imageExportScaleSegment = GlassSegmentedControl(
            titles: ImageExportScale.allCases.map(\.shortLabel)
        )
        imageExportScaleSegment.onSelect = { [weak self] index in
            self?.imageExportScaleChanged(index)
        }

        imageExportQualitySegment = GlassSegmentedControl(
            titles: Self.exportQualityPresets.map(\.label)
        )
        imageExportQualitySegment.onSelect = { [weak self] index in
            self?.imageExportQualityChanged(index)
        }

        let (exportQualityRow, exportQualitySub) = settingRowWithMutableSubtitle(
            "压缩质量",
            initialSubtitle: Self.qualitySubtitle(for: settings.imageExportFormat),
            subtitleLines: 2,
            trailing: [imageExportQualitySegment]
        )
        exportQualitySubtitleLabel = exportQualitySub

        let captureExportSection = makeSection(
            title: "截图与导出",
            symbol: "camera.viewfinder",
            rows: [
                settingRow("截图完成后", trailing: [afterCapturePopup]),
                saveDirRow,
                settingRow("文件命名", trailing: [filenamePopup]),
                settingRow("导出格式", subtitle: "保存文件时默认使用的图片格式", trailing: [imageExportFormatSegment]),
                settingRow(
                    "导出分辨率",
                    subtitle: "1× 逻辑尺寸同步作用于复制与保存，高分屏体积直降约 75%",
                    subtitleLines: 2,
                    trailing: [imageExportScaleSegment]
                ),
                exportQualityRow,
            ]
        )

        // 卡片 2：自动脱敏
        let builtInRow = builtInRedactionRow()

        let guardCases = AppSettings.AISendRedactionGuard.allCases
        aiSendRedactionGuardSegment = GlassSegmentedControl(titles: guardCases.map(\.displayName))
        if let idx = guardCases.firstIndex(of: settings.aiSendRedactionGuard) {
            aiSendRedactionGuardSegment.setSelectedIndex(idx, animated: false)
        }
        aiSendRedactionGuardSegment.onSelect = { [weak self] index in
            guard let self, guardCases.indices.contains(index) else { return }
            let selected = guardCases[index]
            if self.settings.aiSendRedactionGuard != selected {
                self.settings.aiSendRedactionGuard = selected
                self.persist()
                Log.event(.app, "settings.aiSendRedactionGuard", ["mode": selected.rawValue])
            }
        }
        let aiSendGuardRow = settingRow(
            "发给 AI 前脱敏",
            subtitle: "⌘↩ 发给 AI 前本地扫描敏感凭证，按需提醒或自动打码",
            subtitleLines: 2,
            trailing: [aiSendRedactionGuardSegment]
        )

        customKeywordsCountLabel = makeRedactionCountLabel()
        customKeywordsTokenField = GlassTokenChipField(
            width: Self.rowWidth,
            placeholder: "输入公司域名、内部代号后回车…"
        )
        customKeywordsTokenField.setTokens(settings.redactionConfig.customKeywords)
        customKeywordsTokenField.onChange = { [weak self] tokens in
            self?.updateCustomKeywords(tokens)
        }
        let customKeywordsRow = makeTokenFieldRow(
            title: "自定义敏感词",
            subtitle: "命中即打码，大小写不敏感 · 回车、逗号或粘贴批量添加",
            countLabel: customKeywordsCountLabel,
            field: customKeywordsTokenField
        )

        customFieldNamesCountLabel = makeRedactionCountLabel()
        customFieldNamesTokenField = GlassTokenChipField(
            width: Self.rowWidth,
            placeholder: "输入字段名如 order_id、x-token 后回车…",
            chipTone: .accent,
            normalizer: RedactionRuleConfig.normalizeFieldName,
            displayFormatter: { "\($0)=" }
        )
        customFieldNamesTokenField.setTokens(settings.redactionConfig.customFieldNames)
        customFieldNamesTokenField.onChange = { [weak self] tokens in
            self?.updateCustomFieldNames(tokens)
        }
        fieldSuggestionsBar = RedactionSuggestionChipsBar(
            label: "常用一键添加：",
            suggestions: RedactionRuleConfig.suggestedFieldNames,
            width: Self.rowWidth,
            displayFormatter: { "\($0)=" }
        )
        fieldSuggestionsBar.onPick = { [weak self] name in
            self?.customFieldNamesTokenField?.addToken(name)
        }
        fieldSuggestionsBar.update(currentTokens: settings.redactionConfig.customFieldNames)
        let customFieldNamesRow = makeTokenFieldRow(
            title: "按字段名脱敏",
            subtitle: "填字段名即自动打码其值（兼容 key=val、key: val、JSON），无需写正则",
            countLabel: customFieldNamesCountLabel,
            field: customFieldNamesTokenField,
            footerView: fieldSuggestionsBar
        )

        customWhitelistCountLabel = makeRedactionCountLabel()
        customWhitelistTokenField = GlassTokenChipField(
            width: Self.rowWidth,
            placeholder: "输入安全域名或测试账号后回车…"
        )
        customWhitelistTokenField.setTokens(settings.redactionConfig.whitelistKeywords)
        customWhitelistTokenField.onChange = { [weak self] tokens in
            self?.updateWhitelistKeywords(tokens)
        }
        whitelistSuggestionsBar = RedactionSuggestionChipsBar(
            label: "常用一键添加：",
            suggestions: RedactionRuleConfig.suggestedWhitelistTokens,
            width: Self.rowWidth
        )
        whitelistSuggestionsBar.onPick = { [weak self] token in
            self?.customWhitelistTokenField?.addToken(token)
        }
        whitelistSuggestionsBar.update(currentTokens: settings.redactionConfig.whitelistKeywords)
        let whitelistRow = makeTokenFieldRow(
            title: "脱敏白名单",
            subtitle: "命中的关键词豁免打码，填域名可自动豁免同域邮箱",
            countLabel: customWhitelistCountLabel,
            field: customWhitelistTokenField,
            footerView: whitelistSuggestionsBar
        )

        let customRegexRow = buildCustomRegexDisclosureRow()
        let sandboxRow = buildRedactionSandboxDisclosureRow()

        let redactionSection = makeSection(
            title: "自动脱敏",
            symbol: "eye.slash",
            rows: [
                builtInRow,
                aiSendGuardRow,
                customKeywordsRow,
                customFieldNamesRow,
                whitelistRow,
                customRegexRow,
                sandboxRow,
            ]
        )

        updateRedactionCountLabels()

        installFixedHeaderPage(header: header, sections: [
            captureExportSection,
            redactionSection,
        ], into: exportPrivacyPane)
    }


    // MARK: - 截图导出偏好、自动脱敏规则与配置备份/还原

    static let exportQualityPresets: [(label: String, value: Double)] = [
        ("高 92%", 0.92),
        ("均衡 86%", 0.86),
        ("极小 72%", 0.72),
    ]

    static func nearestExportQualityIndex(for quality: Double) -> Int {
        let clamped = ImageExportPolicy.clampedQuality(quality)
        var bestIndex = 1
        var bestDiff = Double.greatestFiniteMagnitude
        for (idx, preset) in exportQualityPresets.enumerated() {
            let diff = abs(preset.value - clamped)
            if diff < bestDiff {
                bestDiff = diff
                bestIndex = idx
            }
        }
        return bestIndex
    }

    static func qualitySubtitle(for format: ImageExportFormat) -> String {
        format.supportsLossyQuality
            ? "有损格式画质与体积平衡预设"
            : "PNG 为无损格式，切换 JPEG / HEIC 后生效"
    }

    func imageExportFormatChanged(_ index: Int) {
        let all = ImageExportFormat.allCases
        guard all.indices.contains(index) else { return }
        let chosen = all[index]
        guard settings.imageExportFormat != chosen else { return }
        settings.imageExportFormat = chosen
        refreshExportQualityUI()
        persist()
        Log.event(.app, "settings.imageExportFormat", ["format": chosen.rawValue])
    }

    func imageExportScaleChanged(_ index: Int) {
        let all = ImageExportScale.allCases
        guard all.indices.contains(index) else { return }
        let chosen = all[index]
        guard settings.imageExportScale != chosen else { return }
        settings.imageExportScale = chosen
        persist()
        Log.event(.app, "settings.imageExportScale", ["scale": chosen.rawValue])
    }

    func imageExportQualityChanged(_ index: Int) {
        guard Self.exportQualityPresets.indices.contains(index) else { return }
        let value = Self.exportQualityPresets[index].value
        guard abs(settings.imageExportQuality - value) > 0.0001 else { return }
        settings.imageExportQuality = ImageExportPolicy.clampedQuality(value)
        persist()
        Log.event(.app, "settings.imageExportQuality", ["quality": String(format: "%.2f", settings.imageExportQuality)])
    }

    func refreshExportUI() {
        guard builtTabs.contains(.exportPrivacy) else { return }
        if let formatIdx = ImageExportFormat.allCases.firstIndex(of: settings.imageExportFormat) {
            imageExportFormatSegment?.setSelectedIndex(formatIdx, animated: false)
        }
        if let scaleIdx = ImageExportScale.allCases.firstIndex(of: settings.imageExportScale) {
            imageExportScaleSegment?.setSelectedIndex(scaleIdx, animated: false)
        }
        refreshExportQualityUI()
    }

    func refreshExportQualityUI() {
        guard builtTabs.contains(.exportPrivacy) else { return }
        let supportsLossy = settings.imageExportFormat.supportsLossyQuality
        imageExportQualitySegment?.isEnabled = supportsLossy
        imageExportQualitySegment?.setSelectedIndex(
            Self.nearestExportQualityIndex(for: settings.imageExportQuality),
            animated: false
        )
        exportQualitySubtitleLabel?.stringValue = Self.qualitySubtitle(for: settings.imageExportFormat)
    }

    func builtInRedactionRow() -> NSView {
        let titleLabel = NSTextField(labelWithString: "内置识别项")
        titleLabel.font = DesignTokens.Font.body
        titleLabel.textColor = DesignTokens.label1

        let countLabel = NSTextField(labelWithString: "")
        countLabel.font = DesignTokens.Font.monoDigit(11)
        countLabel.textColor = DesignTokens.label3
        countLabel.alignment = .right
        countLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        builtInRedactionCountLabel = countLabel

        let headerRow = NSStackView(views: [titleLabel, makeHorizontalSpacer(), countLabel])
        headerRow.orientation = .horizontal
        headerRow.alignment = .centerY
        headerRow.spacing = 8
        headerRow.translatesAutoresizingMaskIntoConstraints = false
        headerRow.widthAnchor.constraint(equalToConstant: Self.rowWidth).isActive = true

        redactionKindChips.removeAll()
        let enabledSet = Set(settings.redactionConfig.enabledBuiltInKinds)
        var chips: [GlassFilterChip] = []
        for kind in SensitiveKind.builtInCases {
            let chip = GlassFilterChip(title: kind.displayName, isSelected: enabledSet.contains(kind))
            chip.toolTip = kind.tooltipSummary
            chip.onToggle = { [weak self] _ in
                self?.redactionChipToggled()
            }
            redactionKindChips[kind] = chip
            chips.append(chip)
        }

        let chipGrid = packChipsIntoRows(chips, maxWidth: Self.rowWidth, spacing: 8)

        let stack = NSStackView(views: [headerRow, chipGrid])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.edgeInsets = NSEdgeInsets(top: 10, left: 0, bottom: 10, right: 0)
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.widthAnchor.constraint(equalToConstant: Self.rowWidth).isActive = true
        return stack
    }

    func makeRedactionCountLabel() -> NSTextField {
        let label = NSTextField(labelWithString: "")
        label.font = DesignTokens.Font.monoDigit(11)
        label.textColor = DesignTokens.label3
        label.alignment = .right
        label.setContentCompressionResistancePriority(.required, for: .horizontal)
        return label
    }

    func makeTokenFieldRow(
        title: String,
        subtitle: String,
        countLabel: NSTextField,
        field: GlassTokenChipField,
        footerView: NSView? = nil
    ) -> NSView {
        let titleLabel = NSTextField(labelWithString: title)
        titleLabel.font = DesignTokens.Font.body
        titleLabel.textColor = DesignTokens.label1

        let headerRow = NSStackView(views: [titleLabel, makeHorizontalSpacer(), countLabel])
        headerRow.orientation = .horizontal
        headerRow.alignment = .centerY
        headerRow.spacing = 8
        headerRow.translatesAutoresizingMaskIntoConstraints = false
        headerRow.widthAnchor.constraint(equalToConstant: Self.rowWidth).isActive = true

        let subLabel = NSTextField(labelWithString: subtitle)
        subLabel.font = DesignTokens.Font.note
        subLabel.textColor = DesignTokens.label2
        subLabel.maximumNumberOfLines = 2
        subLabel.lineBreakMode = .byWordWrapping
        subLabel.translatesAutoresizingMaskIntoConstraints = false
        subLabel.widthAnchor.constraint(equalToConstant: Self.rowWidth).isActive = true

        var views: [NSView] = [headerRow, subLabel, field]
        if let footerView {
            views.append(footerView)
        }
        let stack = NSStackView(views: views)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 4
        stack.setCustomSpacing(6, after: subLabel)
        if footerView != nil {
            stack.setCustomSpacing(6, after: field)
        }
        stack.edgeInsets = NSEdgeInsets(top: 10, left: 0, bottom: 10, right: 0)
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.widthAnchor.constraint(equalToConstant: Self.rowWidth).isActive = true
        return stack
    }

    func buildCustomRegexDisclosureRow() -> NSView {
        let hasRegex = !settings.redactionConfig.customRegexPatterns.isEmpty
        isRegexSectionExpanded = hasRegex

        regexDisclosureHeader = RedactionDisclosureHeaderView(
            title: "高级正则（可选）",
            summary: Self.regexDisclosureSummary(count: settings.redactionConfig.customRegexPatterns.count),
            expanded: isRegexSectionExpanded,
            width: Self.rowWidth
        ) { [weak self] in
            self?.toggleRegexSectionExpanded()
        }

        regexRulesListStack = NSStackView()
        regexRulesListStack.orientation = .vertical
        regexRulesListStack.alignment = .leading
        regexRulesListStack.spacing = 6
        regexRulesListStack.translatesAutoresizingMaskIntoConstraints = false
        regexRulesListStack.widthAnchor.constraint(equalToConstant: Self.rowWidth).isActive = true

        let addButtonWidth: CGFloat = 72
        let addGap: CGFloat = 8
        regexAddField = SettingsGlassTextField(
            width: Self.rowWidth - addButtonWidth - addGap,
            placeholder: "输入单条正则，如 order_id=([A-Z0-9]{8,})"
        )
        regexAddField.commitOnEndEditing = false
        regexAddField.onTextChange = { [weak self] _ in
            self?.setRegexAddFeedback(nil, color: DesignTokens.label3)
        }
        regexAddField.onCommit = { [weak self] text in
            self?.addCustomRegexPattern(text)
        }

        let addButton = GlassMiniButton(title: "+ 添加")
        addButton.target = self
        addButton.action = #selector(addCustomRegexButtonClicked)
        addButton.widthAnchor.constraint(equalToConstant: addButtonWidth).isActive = true

        let addBar = NSStackView(views: [regexAddField, addButton])
        addBar.orientation = .horizontal
        addBar.alignment = .centerY
        addBar.spacing = addGap
        addBar.translatesAutoresizingMaskIntoConstraints = false
        addBar.widthAnchor.constraint(equalToConstant: Self.rowWidth).isActive = true

        regexAddErrorLabel = NSTextField(wrappingLabelWithString: "")
        regexAddErrorLabel.font = DesignTokens.Font.note
        regexAddErrorLabel.textColor = DesignTokens.statusError
        regexAddErrorLabel.isHidden = true
        regexAddErrorLabel.translatesAutoresizingMaskIntoConstraints = false
        regexAddErrorLabel.widthAnchor.constraint(equalToConstant: Self.rowWidth).isActive = true

        let hintLabel = NSTextField(wrappingLabelWithString: "每条正则独立保存（可安全包含 ; ），若有捕获组 1 则仅打码组 1 内容")
        hintLabel.font = DesignTokens.Font.note
        hintLabel.textColor = DesignTokens.label3
        hintLabel.translatesAutoresizingMaskIntoConstraints = false
        hintLabel.widthAnchor.constraint(equalToConstant: Self.rowWidth).isActive = true

        regexExpandedContainer = NSStackView(views: [regexRulesListStack, addBar, regexAddErrorLabel, hintLabel])
        regexExpandedContainer.orientation = .vertical
        regexExpandedContainer.alignment = .leading
        regexExpandedContainer.spacing = 6
        regexExpandedContainer.isHidden = !isRegexSectionExpanded
        regexExpandedContainer.edgeInsets = NSEdgeInsets(top: 2, left: 0, bottom: 10, right: 0)
        regexExpandedContainer.translatesAutoresizingMaskIntoConstraints = false
        regexExpandedContainer.widthAnchor.constraint(equalToConstant: Self.rowWidth).isActive = true

        rebuildRegexRulesList()

        let wrapper = NSStackView(views: [regexDisclosureHeader, regexExpandedContainer])
        wrapper.orientation = .vertical
        wrapper.alignment = .leading
        wrapper.spacing = 0
        wrapper.translatesAutoresizingMaskIntoConstraints = false
        wrapper.widthAnchor.constraint(equalToConstant: Self.rowWidth).isActive = true
        return wrapper
    }

    func buildRedactionSandboxDisclosureRow() -> NSView {
        isSandboxSectionExpanded = false
        sandboxDisclosureHeader = RedactionDisclosureHeaderView(
            title: "试一试 · 规则即时测试",
            summary: "展开测试",
            expanded: false,
            width: Self.rowWidth
        ) { [weak self] in
            self?.toggleSandboxSectionExpanded()
        }

        sandboxExpandedContainer = NSStackView()
        sandboxExpandedContainer.orientation = .vertical
        sandboxExpandedContainer.alignment = .leading
        sandboxExpandedContainer.spacing = 6
        sandboxExpandedContainer.isHidden = true
        sandboxExpandedContainer.edgeInsets = NSEdgeInsets(top: 2, left: 0, bottom: 12, right: 0)
        sandboxExpandedContainer.translatesAutoresizingMaskIntoConstraints = false
        sandboxExpandedContainer.widthAnchor.constraint(equalToConstant: Self.rowWidth).isActive = true

        let wrapper = NSStackView(views: [sandboxDisclosureHeader, sandboxExpandedContainer])
        wrapper.orientation = .vertical
        wrapper.alignment = .leading
        wrapper.spacing = 0
        wrapper.translatesAutoresizingMaskIntoConstraints = false
        wrapper.widthAnchor.constraint(equalToConstant: Self.rowWidth).isActive = true
        return wrapper
    }

    func toggleRegexSectionExpanded() {
        isRegexSectionExpanded.toggle()
        regexDisclosureHeader?.update(
            expanded: isRegexSectionExpanded,
            summary: Self.regexDisclosureSummary(count: settings.redactionConfig.customRegexPatterns.count)
        )
        regexExpandedContainer?.isHidden = !isRegexSectionExpanded
    }

    func toggleSandboxSectionExpanded() {
        isSandboxSectionExpanded.toggle()
        if isSandboxSectionExpanded && redactionSandboxView == nil {
            let sandbox = RedactionTestSandboxView(width: Self.rowWidth)
            sandbox.refresh(with: settings.redactionConfig)
            sandboxExpandedContainer?.addArrangedSubview(sandbox)
            redactionSandboxView = sandbox
        }
        sandboxDisclosureHeader?.update(
            expanded: isSandboxSectionExpanded,
            summary: isSandboxSectionExpanded ? "收起" : "展开测试"
        )
        sandboxExpandedContainer?.isHidden = !isSandboxSectionExpanded
    }

    static func regexDisclosureSummary(count: Int) -> String {
        count > 0 ? "已配置 \(count) 条" : "支持捕获组 1 仅打码值"
    }

    @objc func addCustomRegexButtonClicked() {
        addCustomRegexPattern(regexAddField?.text ?? "")
    }

    func addCustomRegexPattern(_ rawPattern: String) {
        let trimmed = rawPattern.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            setRegexAddFeedback("请输入正则表达式", color: DesignTokens.statusWarn)
            return
        }
        let validation = SensitiveTextDetector.validateRegex(trimmed)
        guard validation.isValid else {
            let reason = validation.reason ?? "正则语法无效"
            setRegexAddFeedback("⚠ \(reason)", color: DesignTokens.statusError)
            return
        }
        if settings.redactionConfig.customRegexPatterns.contains(where: { $0.lowercased() == trimmed.lowercased() }) {
            setRegexAddFeedback("该正则已存在", color: DesignTokens.statusWarn)
            return
        }

        settings.redactionConfig.customRegexPatterns.append(trimmed)
        regexAddField?.text = ""
        setRegexAddFeedback(nil, color: DesignTokens.label3)
        rebuildRegexRulesList()
        applyRedactionConfigChanged()
        Log.event(.app, "settings.redactionRegexAdded", ["count": "\(settings.redactionConfig.customRegexPatterns.count)"])
    }

    func removeCustomRegexPattern(at index: Int) {
        guard settings.redactionConfig.customRegexPatterns.indices.contains(index) else { return }
        settings.redactionConfig.customRegexPatterns.remove(at: index)
        rebuildRegexRulesList()
        applyRedactionConfigChanged()
        Log.event(.app, "settings.redactionRegexRemoved", ["count": "\(settings.redactionConfig.customRegexPatterns.count)"])
    }

    func commitPendingRegexIfValid() {
        guard let raw = regexAddField?.text else { return }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        guard SensitiveTextDetector.validateRegex(trimmed).isValid else { return }
        guard !settings.redactionConfig.customRegexPatterns.contains(where: { $0.lowercased() == trimmed.lowercased() }) else {
            return
        }
        addCustomRegexPattern(trimmed)
    }

    func setRegexAddFeedback(_ message: String?, color: NSColor) {
        guard let regexAddErrorLabel else { return }
        if let message, !message.isEmpty {
            regexAddErrorLabel.textColor = color
            regexAddErrorLabel.stringValue = message
            regexAddErrorLabel.isHidden = false
        } else {
            regexAddErrorLabel.stringValue = ""
            regexAddErrorLabel.isHidden = true
        }
    }

    func rebuildRegexRulesList() {
        guard let regexRulesListStack else { return }
        for view in regexRulesListStack.arrangedSubviews {
            regexRulesListStack.removeArrangedSubview(view)
            view.removeFromSuperview()
        }
        let patterns = settings.redactionConfig.customRegexPatterns
        regexRulesListStack.isHidden = patterns.isEmpty
        for (idx, pattern) in patterns.enumerated() {
            let valid = SensitiveTextDetector.validateRegex(pattern).isValid
            let row = RedactionRegexRuleRowView(
                pattern: pattern,
                isValid: valid,
                width: Self.rowWidth
            ) { [weak self] in
                self?.removeCustomRegexPattern(at: idx)
            }
            regexRulesListStack.addArrangedSubview(row)
        }
        regexDisclosureHeader?.update(
            expanded: isRegexSectionExpanded,
            summary: Self.regexDisclosureSummary(count: patterns.count)
        )
    }

    func packChipsIntoRows(_ chips: [GlassFilterChip], maxWidth: CGFloat, spacing: CGFloat) -> NSStackView {
        var rows: [[GlassFilterChip]] = []
        var currentRow: [GlassFilterChip] = []
        var currentWidth: CGFloat = 0

        for chip in chips {
            let chipWidth = ceil(chip.intrinsicContentSize.width)
            let needed = currentRow.isEmpty ? chipWidth : spacing + chipWidth
            if !currentRow.isEmpty && currentWidth + needed > maxWidth {
                rows.append(currentRow)
                currentRow = [chip]
                currentWidth = chipWidth
            } else {
                currentRow.append(chip)
                currentWidth += needed
            }
        }
        if !currentRow.isEmpty {
            rows.append(currentRow)
        }

        let rowViews = rows.map { rowChips -> NSStackView in
            let row = NSStackView(views: rowChips)
            row.orientation = .horizontal
            row.alignment = .centerY
            row.spacing = spacing
            return row
        }
        let container = NSStackView(views: rowViews)
        container.orientation = .vertical
        container.alignment = .leading
        container.spacing = 8
        return container
    }

    func redactionChipToggled() {
        let enabled = SensitiveKind.builtInCases.filter { redactionKindChips[$0]?.isSelected ?? false }
        if settings.redactionConfig.enabledBuiltInKinds != enabled {
            settings.redactionConfig.enabledBuiltInKinds = enabled
            applyRedactionConfigChanged()
            Log.event(.app, "settings.redactionBuiltIns", ["count": "\(enabled.count)"])
        }
    }

    func updateCustomKeywords(_ tokens: [String]) {
        if settings.redactionConfig.customKeywords != tokens {
            settings.redactionConfig.customKeywords = tokens
            applyRedactionConfigChanged()
        }
    }

    func updateCustomFieldNames(_ tokens: [String]) {
        if settings.redactionConfig.customFieldNames != tokens {
            settings.redactionConfig.customFieldNames = tokens
            fieldSuggestionsBar?.update(currentTokens: tokens)
            applyRedactionConfigChanged()
        }
    }

    func updateWhitelistKeywords(_ tokens: [String]) {
        if settings.redactionConfig.whitelistKeywords != tokens {
            settings.redactionConfig.whitelistKeywords = tokens
            whitelistSuggestionsBar?.update(currentTokens: tokens)
            applyRedactionConfigChanged()
        }
    }

    func applyRedactionConfigChanged() {
        persist()
        updateRedactionCountLabels()
        redactionSandboxView?.refresh(with: settings.redactionConfig)
    }

    func updateRedactionCountLabels() {
        let cfg = settings.redactionConfig
        builtInRedactionCountLabel?.stringValue = "已开启 \(cfg.enabledBuiltInKinds.count)/\(SensitiveKind.builtInCases.count) · ⇧M"
        customKeywordsCountLabel?.stringValue = cfg.customKeywords.isEmpty ? "" : "\(cfg.customKeywords.count) 项"
        customFieldNamesCountLabel?.stringValue = cfg.customFieldNames.isEmpty ? "" : "\(cfg.customFieldNames.count) 项"
        customWhitelistCountLabel?.stringValue = cfg.whitelistKeywords.isEmpty ? "" : "\(cfg.whitelistKeywords.count) 项"
    }

    func refreshRedactionUI() {
        guard builtTabs.contains(.exportPrivacy) else { return }
        let cfg = settings.redactionConfig
        let enabled = Set(cfg.enabledBuiltInKinds)
        for (kind, chip) in redactionKindChips {
            chip.isSelected = enabled.contains(kind)
        }
        if let idx = AppSettings.AISendRedactionGuard.allCases.firstIndex(of: settings.aiSendRedactionGuard) {
            aiSendRedactionGuardSegment?.setSelectedIndex(idx, animated: false)
        }
        customKeywordsTokenField?.setTokens(cfg.customKeywords)
        customFieldNamesTokenField?.setTokens(cfg.customFieldNames)
        fieldSuggestionsBar?.update(currentTokens: cfg.customFieldNames)
        customWhitelistTokenField?.setTokens(cfg.whitelistKeywords)
        whitelistSuggestionsBar?.update(currentTokens: cfg.whitelistKeywords)
        rebuildRegexRulesList()
        updateRedactionCountLabels()
        redactionSandboxView?.refresh(with: cfg)
    }

    func installRedactionConfigObserver() {
        guard redactionConfigObserver == nil else { return }
        redactionConfigObserver = NotificationCenter.default.addObserver(
            forName: AppNotificationName.redactionConfigDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let loaded = (self.store ?? UserDefaultsSettingsStore()).load()
                self.settings.redactionConfig = loaded.redactionConfig
                self.settings.aiSendRedactionGuard = loaded.aiSendRedactionGuard
                self.refreshRedactionUI()
            }
        }
    }

    func removeRedactionConfigObserver() {
        if let redactionConfigObserver {
            NotificationCenter.default.removeObserver(redactionConfigObserver)
            self.redactionConfigObserver = nil
        }
    }

    @objc func exportSettingsClicked() {
        commitActiveTextInput()
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        panel.canCreateDirectories = true
        panel.nameFieldStringValue = "Snapcut-Settings-\(Self.exportDateString()).json"
        panel.message = "导出 Snapcut 设置备份（JSON）"
        panel.prompt = "导出"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let data = try AppSettingsTransfer.exportJSON(settings)
            try data.write(to: url, options: .atomic)
            CaptureToast.show(message: "已导出配置备份", status: .ok)
            Log.event(.app, "settings.exportJSON", ["file": url.lastPathComponent])
        } catch {
            CaptureToast.show(message: "导出配置失败：\(error.localizedDescription)", status: .warn)
        }
    }

    @objc func importSettingsClicked() {
        stopOtherRecorders(except: nil)
        commitActiveTextInput()
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.message = "选择 Snapcut 设置备份文件（JSON）"
        panel.prompt = "导入"
        guard panel.runModal() == .OK, let url = panel.url else { return }

        do {
            let data = try Data(contentsOf: url)
            let result = try AppSettingsTransfer.importJSON(data)
            settings = result.settings
            persist()
            refreshControls()
            if builtTabs.contains(.toolbar), let stack = toolbarOrderCardStack {
                populateToolbarOrderRows(into: stack)
            }
            if result.droppedInvalidRegexCount > 0 {
                CaptureToast.show(
                    message: "已导入配置（自动跳过 \(result.droppedInvalidRegexCount) 条无效正则）",
                    status: .ok
                )
            } else {
                CaptureToast.show(message: "已导入配置并立即生效", status: .ok)
            }
            Log.event(.app, "settings.importJSON", [
                "schemaVersion": "\(result.schemaVersion)",
                "droppedRegex": "\(result.droppedInvalidRegexCount)",
            ])
        } catch let error as SettingsTransferError {
            switch error {
            case .unsupportedSchemaVersion(let version):
                CaptureToast.show(
                    message: "不支持的配置版本（v\(version)），请升级 Snapcut 后再试",
                    status: .warn
                )
            case .invalidJSON(let detail):
                CaptureToast.show(message: "配置文件格式无效：\(detail)", status: .warn)
            }
        } catch {
            CaptureToast.show(message: "读取配置文件失败：\(error.localizedDescription)", status: .warn)
        }
    }

    static func exportDateString() -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: Date())
    }

    func makeVerticalFieldRow(
        title: String,
        subtitle: String,
        field: SettingsGlassTextField,
        footerView: NSView? = nil
    ) -> NSView {
        let titleLabel = NSTextField(labelWithString: title)
        titleLabel.font = DesignTokens.Font.body
        titleLabel.textColor = DesignTokens.label1

        let subLabel = NSTextField(labelWithString: subtitle)
        subLabel.font = DesignTokens.Font.note
        subLabel.textColor = DesignTokens.label2
        subLabel.maximumNumberOfLines = 2
        subLabel.lineBreakMode = .byWordWrapping
        subLabel.translatesAutoresizingMaskIntoConstraints = false
        subLabel.widthAnchor.constraint(equalToConstant: Self.rowWidth).isActive = true

        var views: [NSView] = [titleLabel, subLabel, field]
        if let footerView {
            views.append(footerView)
        }
        let stack = NSStackView(views: views)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 4
        stack.setCustomSpacing(6, after: subLabel)
        if footerView != nil {
            stack.setCustomSpacing(5, after: field)
        }
        stack.edgeInsets = NSEdgeInsets(top: 10, left: 0, bottom: 10, right: 0)
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.widthAnchor.constraint(equalToConstant: Self.rowWidth).isActive = true
        return stack
    }

}
