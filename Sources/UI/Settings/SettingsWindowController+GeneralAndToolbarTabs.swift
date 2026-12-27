import AppKit
import Carbon.HIToolbox
import UniformTypeIdentifiers

@MainActor
extension SettingsWindowController {
    // MARK: - 1. 通用 Tab

    func buildGeneralPane() {
        let header = makePageHeader(
            title: "通用",
            subtitle: "启动方式、视觉记忆历史、提示反馈与配置备份"
        )

        // 启动
        launchAtLoginSwitch = GlassSwitch()
        launchAtLoginSwitch.target = self
        launchAtLoginSwitch.action = #selector(launchAtLoginToggled(_:))

        launchAtLoginHintLabel = NSTextField(labelWithString: "")
        launchAtLoginHintLabel.font = DesignTokens.Font.note
        launchAtLoginHintLabel.lineBreakMode = .byWordWrapping
        launchAtLoginHintLabel.translatesAutoresizingMaskIntoConstraints = false

        launchAtLoginOpenBtn = GlassMiniButton(title: "打开登录项…")
        launchAtLoginOpenBtn.target = self
        launchAtLoginOpenBtn.action = #selector(openLoginItemsSettings)

        let hintSpacer = makeHorizontalSpacer()
        let hintStack = NSStackView(views: [launchAtLoginHintLabel, hintSpacer, launchAtLoginOpenBtn])
        hintStack.orientation = .horizontal
        hintStack.alignment = .centerY
        hintStack.spacing = 8
        hintStack.translatesAutoresizingMaskIntoConstraints = false
        hintStack.widthAnchor.constraint(equalToConstant: Self.rowWidth).isActive = true
        launchAtLoginHintRow = hintStack
        launchAtLoginHintRow.isHidden = true

        let launchRow = settingRow(
            "登录时自动启动",
            subtitle: "开机后在菜单栏静默待命",
            trailing: [launchAtLoginSwitch]
        )
        let startupStack = NSStackView(views: [launchRow, launchAtLoginHintRow])
        startupStack.orientation = .vertical
        startupStack.alignment = .leading
        startupStack.spacing = 6
        let startupSection = makeSection(
            title: "启动",
            symbol: "power",
            rows: [startupStack]
        )

        // 视觉记忆历史
        historyStepper = GlassStepperControl(
            value: settings.historyLimit,
            minValue: AppSettings.historyLimitRange.lowerBound,
            maxValue: AppSettings.historyLimitRange.upperBound,
            unitSuffix: "条",
            step: 10
        )
        historyStepper.onValueChange = { [weak self] newValue in
            guard let self else { return }
            if self.settings.historyLimit != newValue {
                self.settings.historyLimit = newValue
                self.persist()
            }
        }

        autoIndexOCRSwitch = GlassSwitch()
        autoIndexOCRSwitch.target = self
        autoIndexOCRSwitch.action = #selector(autoIndexOCRToggled(_:))

        let historySection = makeSection(
            title: "视觉记忆历史",
            symbol: "clock.arrow.circlepath",
            rows: [
                settingRow(
                    "历史保留数量",
                    subtitle: "点击数字可直接输入，或点击 ±10 调节（上限 \(AppSettings.historyLimitRange.upperBound) 条）",
                    trailing: [historyStepper]
                ),
                autoCleanHistoryRow(),
                manualCleanHistoryRow(),
                recordingsHistoryRow(),
                settingRow("后台自动识别文字", subtitle: "为截图建立本地 OCR 索引以便快速搜索", trailing: [autoIndexOCRSwitch]),
            ]
        )

        // 文本剪贴板历史
        textClipboardEnabledSwitch = GlassSwitch()
        textClipboardEnabledSwitch.target = self
        textClipboardEnabledSwitch.action = #selector(textClipboardEnabledToggled(_:))

        textClipboardStepper = GlassStepperControl(
            value: settings.textClipboardLimit,
            minValue: AppSettings.textClipboardLimitRange.lowerBound,
            maxValue: AppSettings.textClipboardLimitRange.upperBound,
            unitSuffix: "条",
            step: 10
        )
        textClipboardStepper.onValueChange = { [weak self] newValue in
            guard let self else { return }
            if self.settings.textClipboardLimit != newValue {
                self.settings.textClipboardLimit = newValue
                self.persist()
            }
        }

        textClipboardDirectPasteSwitch = GlassSwitch()
        textClipboardDirectPasteSwitch.target = self
        textClipboardDirectPasteSwitch.action = #selector(textClipboardDirectPasteToggled(_:))

        textClipboardIgnoredAppsField = SettingsGlassTextField(
            width: Self.rowWidth,
            placeholder: "例如：Terminal, 1Password（逗号分隔，密码管理器已默认忽略）"
        )
        textClipboardIgnoredAppsField.onCommit = { [weak self] text in
            self?.commitTextClipboardIgnoredApps(text)
        }
        let textClipboardIgnoredAppsRow = makeVerticalFieldRow(
            title: "忽略的应用",
            subtitle: "逗号分隔应用名称或 Bundle ID，命中的应用复制内容不入库",
            field: textClipboardIgnoredAppsField
        )

        let textClipboardSection = makeSection(
            title: "系统文本剪贴板历史（可选副驾 · 默认关闭）",
            symbol: "clipboard",
            rows: [
                settingRow(
                    "启用系统文本剪贴板历史",
                    subtitle: "仅当未安装 Raycast / Maccy 等专用剪贴板工具时建议开启；关闭后零后台监听",
                    subtitleLines: 2,
                    trailing: [textClipboardEnabledSwitch]
                ),
                settingRow(
                    "历史保留数量",
                    subtitle: "点击数字可直接输入，或点击 ±10 调节（上限 \(AppSettings.textClipboardLimitRange.upperBound) 条）",
                    trailing: [textClipboardStepper]
                ),
                textClipboardAutoCleanRow(),
                settingRow(
                    "回车直接粘贴到原应用",
                    subtitle: "需授予辅助功能权限；未授权时自动降级为仅复制",
                    subtitleLines: 2,
                    trailing: [textClipboardDirectPasteSwitch]
                ),
                textClipboardIgnoredAppsRow,
                textClipboardCleanRow(),
            ]
        )

        // 反馈
        notifySwitch = GlassSwitch()
        notifySwitch.target = self
        notifySwitch.action = #selector(notifyToggled(_:))
        smartClipboardSwitch = GlassSwitch()
        smartClipboardSwitch.target = self
        smartClipboardSwitch.action = #selector(smartClipboardToggled(_:))
        soundSwitch = GlassSwitch()
        soundSwitch.target = self
        soundSwitch.action = #selector(soundToggled(_:))

        let notifySection = makeSection(
            title: "反馈",
            symbol: "bell",
            rows: [
                settingRow("复制后显示通知", trailing: [notifySwitch]),
                settingRow(
                    "剪贴板复制图片自动识图提示",
                    subtitle: "在其他 App 复制含文字或二维码的图片时，右下角轻提示贴图划词与取字（默认关闭）",
                    subtitleLines: 2,
                    trailing: [smartClipboardSwitch]
                ),
                settingRow("截图音效", trailing: [soundSwitch]),
            ]
        )

        // 配置备份与还原
        let exportConfigBtn = GlassMiniButton(title: "导出配置…")
        exportConfigBtn.target = self
        exportConfigBtn.action = #selector(exportSettingsClicked)

        let importConfigBtn = GlassMiniButton(title: "导入配置…")
        importConfigBtn.target = self
        importConfigBtn.action = #selector(importSettingsClicked)

        let backupSection = makeSection(
            title: "配置备份",
            symbol: "externaldrive",
            rows: [
                settingRow(
                    "配置备份",
                    subtitle: "导出或还原快捷键、导出偏好与自定义脱敏规则",
                    subtitleLines: 2,
                    trailing: [exportConfigBtn, importConfigBtn]
                ),
            ]
        )

        installFixedHeaderPage(header: header, sections: [
            startupSection,
            historySection,
            textClipboardSection,
            notifySection,
            backupSection,
        ], into: generalPane)
    }


    // MARK: - 4. 工具栏 Tab

    func buildToolbarPane() {
        let resetButton = GlassMiniButton(title: "恢复默认")
        resetButton.target = self
        resetButton.action = #selector(resetToolbarDefaults)

        let header = makePageHeader(
            title: "工具栏",
            subtitle: "调整标注工具栏尺寸与排序；颜色、线宽、字号与打码风格会自动跨会话记忆",
            trailing: resetButton
        )

        // 外观 + 实时预览
        toolbarSizeSegment = GlassSegmentedControl(titles: ["紧凑", "标准", "大号"])
        toolbarSizeSegment.onSelect = { [weak self] index in
            self?.toolbarSizeChanged(index)
        }

        toolbarPreview = ToolbarMiniPreviewView()
        toolbarPreview.widthAnchor.constraint(equalToConstant: Self.rowWidth).isActive = true
        toolbarPreview.update(order: settings.toolbarOrderSafe(), size: settings.toolbarSize)

        let previewWrapper = NSStackView(views: [toolbarPreview])
        previewWrapper.orientation = .vertical
        previewWrapper.alignment = .centerX
        previewWrapper.edgeInsets = NSEdgeInsets(top: 10, left: 0, bottom: 10, right: 0)
        previewWrapper.translatesAutoresizingMaskIntoConstraints = false
        previewWrapper.widthAnchor.constraint(equalToConstant: Self.rowWidth).isActive = true

        let appearanceSection = makeSection(
            title: "外观与预览",
            symbol: "slider.horizontal.3",
            rows: [
                settingRow("工具栏大小", trailing: [toolbarSizeSegment]),
                previewWrapper,
            ]
        )

        // 工具排序
        let orderCard = SettingsGlassCard()
        let orderStack = NSStackView()
        orderStack.orientation = .vertical
        orderStack.alignment = .leading
        orderStack.spacing = 0
        orderStack.edgeInsets = NSEdgeInsets(top: 0, left: Self.cardInnerPaddingH, bottom: 0, right: Self.cardInnerPaddingH)
        orderStack.translatesAutoresizingMaskIntoConstraints = false
        orderCard.contentContainer.addSubview(orderStack)
        NSLayoutConstraint.activate([
            orderStack.topAnchor.constraint(equalTo: orderCard.contentContainer.topAnchor),
            orderStack.bottomAnchor.constraint(equalTo: orderCard.contentContainer.bottomAnchor),
            orderStack.leadingAnchor.constraint(equalTo: orderCard.contentContainer.leadingAnchor),
            orderStack.trailingAnchor.constraint(equalTo: orderCard.contentContainer.trailingAnchor),
        ])
        toolbarOrderCardStack = orderStack
        populateToolbarOrderRows(into: orderStack)

        let orderSection = wrapSectionHeader(
            title: "工具排序（数字键 1–8）",
            symbol: "list.number",
            card: orderCard
        )

        installFixedHeaderPage(header: header, sections: [
            appearanceSection,
            orderSection,
        ], into: toolbarPane)
    }

    func populateToolbarOrderRows(into stack: NSStackView) {
        stack.arrangedSubviews.forEach {
            stack.removeArrangedSubview($0)
            $0.removeFromSuperview()
        }
        let order = settings.toolbarOrderSafe()
        for (idx, raw) in order.enumerated() {
            if idx > 0 {
                stack.addArrangedSubview(makeCardHairline())
            }
            let tool = EditorSession.Tool(rawValue: raw)
            let name = tool?.label ?? "未知(\(raw))"

            // 键位徽标 (1–7)：外框 20×20 + 内部 label centerY 垂直严格居中
            let keyBadge = NSView()
            keyBadge.wantsLayer = true
            keyBadge.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.86).cgColor
            keyBadge.layer?.borderWidth = 0.5
            keyBadge.layer?.borderColor = NSColor.black.withAlphaComponent(0.10).cgColor
            keyBadge.layer?.cornerRadius = 5.5
            keyBadge.layer?.cornerCurve = .continuous
            keyBadge.layer?.shadowColor = NSColor.black.withAlphaComponent(0.08).cgColor
            keyBadge.layer?.shadowOpacity = 1
            keyBadge.layer?.shadowRadius = 0.5
            keyBadge.layer?.shadowOffset = CGSize(width: 0, height: -0.8)
            keyBadge.translatesAutoresizingMaskIntoConstraints = false

            let keyLabel = NSTextField(labelWithString: "\(idx + 1)")
            keyLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .semibold)
            keyLabel.textColor = DesignTokens.label2
            keyLabel.alignment = .center
            keyLabel.translatesAutoresizingMaskIntoConstraints = false
            keyBadge.addSubview(keyLabel)
            NSLayoutConstraint.activate([
                keyBadge.widthAnchor.constraint(equalToConstant: 20),
                keyBadge.heightAnchor.constraint(equalToConstant: 20),
                keyLabel.centerXAnchor.constraint(equalTo: keyBadge.centerXAnchor),
                keyLabel.centerYAnchor.constraint(equalTo: keyBadge.centerYAnchor),
            ])

            // 工具图标（24×24 柔和色底微徽标 + TBIcon）
            let toolTint = tool.map { Self.accentColor(for: $0) } ?? DesignTokens.label1
            let toolBadge = NSView()
            toolBadge.wantsLayer = true
            toolBadge.layer?.backgroundColor = toolTint.withAlphaComponent(0.12).cgColor
            toolBadge.layer?.cornerRadius = 6.5
            toolBadge.layer?.cornerCurve = .continuous
            toolBadge.translatesAutoresizingMaskIntoConstraints = false

            let iconView = NSImageView()
            if let tool, let kind = Self.iconKind(for: tool) {
                iconView.image = TBIcon.image(kind, pointSize: 12.5)
            }
            iconView.contentTintColor = toolTint
            iconView.translatesAutoresizingMaskIntoConstraints = false
            toolBadge.addSubview(iconView)
            NSLayoutConstraint.activate([
                toolBadge.widthAnchor.constraint(equalToConstant: 24),
                toolBadge.heightAnchor.constraint(equalToConstant: 24),
                iconView.centerXAnchor.constraint(equalTo: toolBadge.centerXAnchor),
                iconView.centerYAnchor.constraint(equalTo: toolBadge.centerYAnchor),
            ])

            let nameLabel = NSTextField(labelWithString: name)
            nameLabel.font = DesignTokens.Font.body
            nameLabel.textColor = DesignTokens.label1

            let up = GlassIconButton(symbolName: "chevron.up")
            up.target = self
            up.action = #selector(toolbarOrderTapped(_:))
            up.isEnabled = idx > 0
            up.tag = raw * 10 + 0

            let down = GlassIconButton(symbolName: "chevron.down")
            down.target = self
            down.action = #selector(toolbarOrderTapped(_:))
            down.isEnabled = idx < order.count - 1
            down.tag = raw * 10 + 2

            let rowStack = NSStackView(views: [keyBadge, toolBadge, nameLabel, makeHorizontalSpacer(), up, down])
            rowStack.orientation = .horizontal
            rowStack.alignment = .centerY
            rowStack.spacing = 8
            rowStack.setCustomSpacing(10, after: keyBadge)
            rowStack.setCustomSpacing(9, after: toolBadge)
            rowStack.setCustomSpacing(6, after: up)
            rowStack.translatesAutoresizingMaskIntoConstraints = false
            rowStack.widthAnchor.constraint(equalToConstant: Self.rowWidth).isActive = true
            rowStack.heightAnchor.constraint(equalToConstant: 38).isActive = true
            stack.addArrangedSubview(rowStack)
        }
    }

    static func accentColor(for tool: EditorSession.Tool) -> NSColor {
        switch tool {
        case .none: return DesignTokens.label1
        case .rect: return NSColor(srgbRed: 0.0, green: 0.48, blue: 1.0, alpha: 1)
        case .ellipse: return NSColor(srgbRed: 0.35, green: 0.34, blue: 0.84, alpha: 1)
        case .arrow: return NSColor(srgbRed: 0.94, green: 0.25, blue: 0.22, alpha: 1)
        case .text: return NSColor(srgbRed: 0.90, green: 0.52, blue: 0.04, alpha: 1)
        case .mosaic: return NSColor(srgbRed: 0.05, green: 0.58, blue: 0.72, alpha: 1)
        case .sequence: return NSColor(srgbRed: 0.65, green: 0.28, blue: 0.82, alpha: 1)
        case .highlight: return NSColor(srgbRed: 0.78, green: 0.50, blue: 0.02, alpha: 1)
        case .spotlight: return NSColor(srgbRed: 0.24, green: 0.26, blue: 0.32, alpha: 1)
        }
    }

    static func iconKind(for tool: EditorSession.Tool) -> TBIcon.Kind? {
        switch tool {
        case .none: return nil
        case .arrow: return .arrow
        case .rect: return .rect
        case .ellipse: return .ellipse
        case .text: return .text
        case .mosaic: return .mosaic
        case .sequence: return .sequence
        case .highlight: return .highlight
        case .spotlight: return .spotlight
        }
    }

    @objc func toolbarOrderTapped(_ sender: NSButton) {
        let raw = sender.tag / 10
        let delta = (sender.tag % 10) - 1
        moveToolbarOrder(raw, delta: delta)
    }

    func moveToolbarOrder(_ raw: Int, delta: Int) {
        var normalized = settings.toolbarOrderSafe()
        guard let idx = normalized.firstIndex(of: raw) else { return }
        let target = idx + delta
        guard target >= 0, target < normalized.count else { return }
        normalized.swapAt(idx, target)
        settings.toolbarOrder = normalized
        Log.event(.app, "settings.toolbarOrder", ["moved": "\(raw)", "to": "\(target)"])
        persist()
        if let stack = toolbarOrderCardStack {
            populateToolbarOrderRows(into: stack)
        }
        toolbarPreview?.update(order: normalized, size: settings.toolbarSize)
    }

    @objc func resetToolbarDefaults() {
        settings.toolbarSize = AppSettings.defaultSettings.toolbarSize
        settings.toolbarOrder = AppSettings.defaultToolbarOrder
        persist()
        refreshControls()
        if let stack = toolbarOrderCardStack {
            populateToolbarOrderRows(into: stack)
        }
        toolbarPreview?.update(order: settings.toolbarOrderSafe(), size: settings.toolbarSize)
    }


    // MARK: - 5. 关于 Tab

    func buildAboutPane() {
        let header = makePageHeader(
            title: "关于",
            subtitle: "应用信息、系统权限与版本更新"
        )

        // Hero 品牌信息卡（与全部卡片等宽 488，横向精炼排版）
        let heroCard = SettingsGlassCard()
        let iconWrap = NSView()
        iconWrap.wantsLayer = true
        iconWrap.layer?.shadowColor = NSColor.black.withAlphaComponent(0.16).cgColor
        iconWrap.layer?.shadowOpacity = 1
        iconWrap.layer?.shadowRadius = 8
        iconWrap.layer?.shadowOffset = CGSize(width: 0, height: -3)
        iconWrap.translatesAutoresizingMaskIntoConstraints = false
        iconWrap.widthAnchor.constraint(equalToConstant: 56).isActive = true
        iconWrap.heightAnchor.constraint(equalToConstant: 56).isActive = true

        let iconView = NSImageView()
        iconView.image = NSApp.applicationIconImage
        iconView.imageScaling = .scaleProportionallyUpOrDown
        iconView.wantsLayer = true
        iconView.layer?.cornerRadius = 13
        iconView.layer?.cornerCurve = .continuous
        iconView.translatesAutoresizingMaskIntoConstraints = false
        iconWrap.addSubview(iconView)
        NSLayoutConstraint.activate([
            iconView.topAnchor.constraint(equalTo: iconWrap.topAnchor),
            iconView.bottomAnchor.constraint(equalTo: iconWrap.bottomAnchor),
            iconView.leadingAnchor.constraint(equalTo: iconWrap.leadingAnchor),
            iconView.trailingAnchor.constraint(equalTo: iconWrap.trailingAnchor),
        ])

        let nameLabel = NSTextField(labelWithString: "Snapcut")
        nameLabel.font = .systemFont(ofSize: 18, weight: .bold)
        nameLabel.textColor = DesignTokens.label1

        let version = (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? "0.2.0"
        let verPill = NSTextField(labelWithString: "v\(version)")
        verPill.font = DesignTokens.Font.monoDigit(11)
        verPill.textColor = DesignTokens.accent
        verPill.alignment = .center
        verPill.wantsLayer = true
        verPill.layer?.backgroundColor = DesignTokens.accentSoft.cgColor
        verPill.layer?.cornerRadius = 5
        verPill.layer?.cornerCurve = .continuous
        verPill.translatesAutoresizingMaskIntoConstraints = false

        let verContainer = NSView()
        verContainer.wantsLayer = true
        verContainer.layer?.backgroundColor = DesignTokens.accentSoft.cgColor
        verContainer.layer?.cornerRadius = 5
        verContainer.layer?.cornerCurve = .continuous
        verContainer.translatesAutoresizingMaskIntoConstraints = false
        verPill.layer?.backgroundColor = NSColor.clear.cgColor
        verContainer.addSubview(verPill)
        NSLayoutConstraint.activate([
            verPill.leadingAnchor.constraint(equalTo: verContainer.leadingAnchor, constant: 7),
            verPill.trailingAnchor.constraint(equalTo: verContainer.trailingAnchor, constant: -7),
            verPill.topAnchor.constraint(equalTo: verContainer.topAnchor, constant: 2),
            verPill.bottomAnchor.constraint(equalTo: verContainer.bottomAnchor, constant: -2),
        ])

        let titleRow = NSStackView(views: [nameLabel, verContainer])
        titleRow.orientation = .horizontal
        titleRow.alignment = .centerY
        titleRow.spacing = 8

        let tagline = NSTextField(labelWithString: "本地运行 · 无账户 · 不联网")
        tagline.font = DesignTokens.Font.note
        tagline.textColor = DesignTokens.label2

        let infoCol = NSStackView(views: [titleRow, tagline])
        infoCol.orientation = .vertical
        infoCol.alignment = .leading
        infoCol.spacing = 4

        let heroRow = NSStackView(views: [iconWrap, infoCol, makeHorizontalSpacer()])
        heroRow.orientation = .horizontal
        heroRow.alignment = .centerY
        heroRow.spacing = 14
        heroRow.edgeInsets = NSEdgeInsets(top: 16, left: 16, bottom: 16, right: 16)
        heroRow.translatesAutoresizingMaskIntoConstraints = false
        heroRow.widthAnchor.constraint(equalToConstant: Self.cardWidth).isActive = true
        heroCard.contentContainer.addSubview(heroRow)
        NSLayoutConstraint.activate([
            heroRow.topAnchor.constraint(equalTo: heroCard.contentContainer.topAnchor),
            heroRow.bottomAnchor.constraint(equalTo: heroCard.contentContainer.bottomAnchor),
            heroRow.leadingAnchor.constraint(equalTo: heroCard.contentContainer.leadingAnchor),
            heroRow.trailingAnchor.constraint(equalTo: heroCard.contentContainer.trailingAnchor),
        ])

        // 权限状态卡（整行左文案右状态胶囊，彻底消除居中偏斜）
        let (permPillView, permDotView, permBadge) = makeStatusPill(initialText: "检查中…")
        permDot = permDotView
        permBadgeLabel = permBadge
        permPill = permPillView

        let permButton = GlassMiniButton(title: "去授权…")
        permButton.target = self
        permButton.action = #selector(openPermissionSettings)
        permButtonRef = permButton

        let (permRow, permSub) = settingRowWithMutableSubtitle(
            "屏幕录制权限",
            initialSubtitle: "权限正常，全局热键随时可用",
            trailing: [permPillView, permButton]
        )
        permSubtitleLabel = permSub

        // 辅助功能权限行（智能框选表格/控件/网页元素的 AX 探测用；
        // 未授权不影响截图，只降级为纯视觉识别，所以文案要说明后果而不是「必须」）
        let (axPillView, axDotView, axBadge) = makeStatusPill(initialText: "检查中…")
        axPermDot = axDotView
        axPermBadgeLabel = axBadge
        axPermPill = axPillView

        let axButton = GlassMiniButton(title: "去授权…")
        axButton.target = self
        axButton.action = #selector(openAccessibilityPermissionSettings)
        axPermButtonRef = axButton

        let (axRow, axSub) = settingRowWithMutableSubtitle(
            "辅助功能权限",
            initialSubtitle: "开启后可识别表格与网页元素；未开启仅用视觉识别",
            trailing: [axPillView, axButton]
        )
        axPermSubtitleLabel = axSub

        let permSection = makeSection(
            title: "系统权限",
            symbol: "checkmark.shield",
            rows: [permRow, axRow]
        )

        // 问题反馈卡
        let issueButton = GlassMiniButton(title: "一键 Issue")
        issueButton.target = self
        issueButton.action = #selector(openIssueClicked)

        let exportLogButton = GlassMiniButton(title: "导出日志…")
        exportLogButton.target = self
        exportLogButton.action = #selector(exportDiagnosticLogClicked)

        let (traceLogRow, traceLogSub) = settingRowWithMutableSubtitle(
            "导出诊断日志",
            initialSubtitle: "仅含本地脱敏轨迹（不含截图与隐私内容），空闲零后台开销",
            subtitleLines: 2,
            trailing: [exportLogButton]
        )
        traceLogSubtitleLabel = traceLogSub

        let feedbackSection = makeSection(
            title: "问题反馈",
            symbol: "exclamationmark.bubble",
            rows: [
                settingRow(
                    "一键提交 Issue",
                    subtitle: "遇到问题或有建议？自动附带版本与系统信息前往 GitHub 反馈",
                    subtitleLines: 2,
                    trailing: [issueButton]
                ),
                traceLogRow,
            ]
        )

        // 更新卡
        let checkButton = GlassMiniButton(title: "检查更新…")
        checkButton.target = self
        checkButton.action = #selector(checkForUpdatesClicked)

        let (checkRow, updateSub) = settingRowWithMutableSubtitle(
            "检查更新",
            initialSubtitle: "",
            trailing: [checkButton]
        )
        updateSubtitleLabel = updateSub

        updateSwitch = GlassSwitch()
        updateSwitch.target = self
        updateSwitch.action = #selector(updateAutoToggled(_:))

        let autoCheckRow = settingRow(
            "每日自动检查",
            subtitle: "自动检测 GitHub Releases 新版本",
            trailing: [updateSwitch]
        )
        let updateSection = makeSection(
            title: "软件更新",
            symbol: "arrow.down.circle",
            rows: [checkRow, autoCheckRow]
        )

        installFixedHeaderPage(header: header, sections: [
            heroCard,
            permSection,
            feedbackSection,
            updateSection,
        ], into: aboutPane)
    }

    // MARK: - 通用 & 工具栏 & 关于动作

    @objc func launchAtLoginToggled(_ sender: GlassSwitch) {
        let wantEnable = sender.isOn
        switch LaunchAtLoginManager.setEnabled(wantEnable) {
        case .success(let status):
            applyLaunchAtLoginStatus(status, errorMessage: nil)
        case .failure(let error):
            applyLaunchAtLoginStatus(LaunchAtLoginManager.status, errorMessage: "设置失败：\(error.localizedDescription)")
        }
    }

    @objc func openLoginItemsSettings() {
        LaunchAtLoginManager.openSystemSettingsLoginItems()
    }

    func refreshLaunchAtLoginStatus() {
        guard builtTabs.contains(.general), launchAtLoginSwitch != nil else { return }
        applyLaunchAtLoginStatus(LaunchAtLoginManager.status, errorMessage: nil)
    }

    func applyLaunchAtLoginStatus(_ status: LaunchAtLoginStatus, errorMessage: String?) {
        launchAtLoginSwitch.setOn(status == .enabled || status == .requiresApproval, animated: false)
        if let errorMessage {
            launchAtLoginHintLabel.stringValue = errorMessage
            launchAtLoginHintLabel.textColor = DesignTokens.statusError
            launchAtLoginOpenBtn.isHidden = false
            launchAtLoginHintRow.isHidden = false
        } else if status == .requiresApproval {
            launchAtLoginHintLabel.stringValue = "需在「系统设置 → 通用 → 登录项」中允许 Snapcut"
            launchAtLoginHintLabel.textColor = DesignTokens.statusWarn
            launchAtLoginOpenBtn.isHidden = false
            launchAtLoginHintRow.isHidden = false
        } else {
            launchAtLoginHintRow.isHidden = true
        }
    }

    func toolbarSizeChanged(_ index: Int) {
        let all = AppSettings.ToolbarSize.allCases
        guard all.indices.contains(index) else { return }
        let chosen = all[index]
        guard settings.toolbarSize != chosen else { return }
        settings.toolbarSize = chosen
        Log.event(.app, "settings.toolbarSize", ["size": chosen.rawValue])
        persist()
        toolbarPreview?.update(order: settings.toolbarOrderSafe(), size: chosen)
    }

    func afterCaptureChanged(_ raw: String) {
        guard let action = AppSettings.AfterCaptureAction(rawValue: raw) else { return }
        settings.afterCapture = action
        persist()
    }

    func filenameChanged(_ raw: String) {
        guard let style = AppSettings.FilenameStyle(rawValue: raw) else { return }
        settings.filenameStyle = style
        persist()
    }

    @objc func chooseDirectory(_ sender: Any?) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = URL(
            fileURLWithPath: (settings.saveDirectoryPath as NSString).expandingTildeInPath
        )
        panel.message = "选择截图默认保存目录"
        panel.prompt = "选择"
        if panel.runModal() == .OK, let url = panel.url {
            settings.saveDirectoryPath = url.path
            pathSubtitleLabel?.stringValue = url.path
            persist()
        }
    }

    @objc func autoIndexOCRToggled(_ sender: GlassSwitch) {
        settings.autoIndexHistoryOCR = sender.isOn
        Log.event(.app, "settings.autoIndexOCR", ["enabled": "\(settings.autoIndexHistoryOCR)"])
        persist()
    }

    @objc func textClipboardEnabledToggled(_ sender: GlassSwitch) {
        settings.textClipboardEnabled = sender.isOn
        Log.event(.app, "settings.textClipboardEnabled", ["enabled": "\(settings.textClipboardEnabled)"])
        persist()
    }

    @objc func textClipboardDirectPasteToggled(_ sender: GlassSwitch) {
        settings.textClipboardDirectPaste = sender.isOn
        Log.event(.app, "settings.textClipboardDirectPaste", ["enabled": "\(settings.textClipboardDirectPaste)"])
        persist()
    }

    @objc func smartClipboardToggled(_ sender: GlassSwitch) {
        settings.smartClipboardImagePrompt = sender.isOn
        Log.event(.app, "settings.smartClipboardPrompt", ["enabled": "\(settings.smartClipboardImagePrompt)"])
        persist()
    }

    @objc func notifyToggled(_ sender: GlassSwitch) {
        settings.showCopyNotification = sender.isOn
        persist()
    }

    @objc func soundToggled(_ sender: GlassSwitch) {
        settings.playCaptureSound = sender.isOn
        persist()
        if settings.playCaptureSound {
            CaptureSoundPlayer.play(force: true)
        }
    }

    @objc func checkForUpdatesClicked() {
        AppCoordinatorShared.deps?.updating.checkForUpdates()
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            self?.refreshUpdateStatus()
        }
    }

    @objc func updateAutoToggled(_ sender: GlassSwitch) {
        AppCoordinatorShared.deps?.updating.automaticallyChecksForUpdates = sender.isOn
        refreshUpdateStatus()
    }

    @objc func openPermissionSettings() {
        TCCPermission.openSystemSettings()
    }

    /// 用户主动点击「去授权…」才请求（全局纪律：绝不在启动/悬停路径弹系统模态框）
    @objc func openAccessibilityPermissionSettings() {
        AccessibilityPermission.requestAndOpenSettings()
    }

    /// 打开 GitHub New Issue 页面并预填环境信息
    @objc func openIssueClicked() {
        let info = Bundle.main.infoDictionary
        let version = (info?["CFBundleShortVersionString"] as? String) ?? "0.2.0"
        let build = (info?["CFBundleVersion"] as? String) ?? "?"
        let macOSVersion = ProcessInfo.processInfo.operatingSystemVersionString
        #if arch(arm64)
        let arch = "arm64"
        #else
        let arch = "x86_64"
        #endif

        let body = """
        ### 问题描述

        ### 复现步骤
        1. 
        2. 
        3. 

        ### 环境信息
        - Snapcut 版本：v\(version) (\(build))
        - macOS 版本：\(macOSVersion)
        - 芯片架构：\(arch)
        - 诊断日志：可在「设置 → 关于 → 导出诊断日志」导出脱敏日志后拖入此处
        """

        var components = URLComponents(string: "https://github.com/cheney12138/snapcut/issues/new")
        components?.queryItems = [URLQueryItem(name: "body", value: body)]
        if let url = components?.url {
            NSWorkspace.shared.open(url)
            Log.event(.app, "settings.openIssue", ["ver": version])
        }
    }

    @objc func exportDiagnosticLogClicked() {
        guard let diagnostics = AppCoordinatorShared.deps?.diagnostics else {
            traceLogSubtitleLabel?.stringValue = "诊断服务未就绪"
            return
        }
        let info = Bundle.main.infoDictionary
        let version = (info?["CFBundleShortVersionString"] as? String) ?? "?"
        let build = (info?["CFBundleVersion"] as? String) ?? "?"
        let macOSVersion = ProcessInfo.processInfo.operatingSystemVersionString
        #if arch(arm64)
        let arch = "arm64"
        #else
        let arch = "x86_64"
        #endif
        let screenGranted = AppCoordinatorShared.deps?.permission.isGranted() ?? false
        let axGranted = AccessibilityPermission.isTrusted()
        let physMB = diagnostics.currentPhysicalMemoryMB()
        let displays = NSScreen.screens.enumerated().map { idx, screen in
            let w = Int(screen.frame.width)
            let h = Int(screen.frame.height)
            let scale = screen.backingScaleFactor
            let fps = screen.maximumFramesPerSecond
            return "Display \(idx + 1): \(w)x\(h) @\(String(format: "%.1f", scale))x \(fps)Hz"
        }.joined(separator: "; ")

        let headerLines: [String] = [
            "Snapcut: v\(version) (\(build))",
            "macOS: \(macOSVersion)",
            "Arch: \(arch)",
            "Displays (\(NSScreen.screens.count)): \(displays)",
            "Permissions: screenRecording=\(screenGranted), accessibility=\(axGranted)",
            "PhysicalMemoryMB: \(physMB)",
            "Settings: afterCapture=\(settings.afterCapture.rawValue), historyLimit=\(settings.historyLimit), autoIndexOCR=\(settings.autoIndexHistoryOCR), textClipboard=\(settings.textClipboardEnabled), smartClipboard=\(settings.smartClipboardImagePrompt), exportFormat=\(settings.imageExportFormat.rawValue), exportScale=\(settings.imageExportScale.rawValue), aiTier=\(settings.aiWorkflowConfig.defaultTier.rawValue), aiMCP=\(settings.aiWorkflowConfig.mcpEnabled), aiRedactionGuard=\(settings.aiSendRedactionGuard.rawValue)",
        ]

        do {
            let url = try diagnostics.exportDiagnosticReport(headerLines: headerLines)
            NSWorkspace.shared.activateFileViewerSelecting([url])
            traceLogSubtitleLabel?.stringValue = "已导出并在访达中选中：\(url.lastPathComponent)"
            Log.event(.app, "settings.exportTraceLog", ["file": url.lastPathComponent])
        } catch {
            traceLogSubtitleLabel?.stringValue = "导出失败：\(error.localizedDescription)"
            Log.error(.app, "settings.exportTraceLog.fail", ["err": error.localizedDescription])
        }
    }

    /// 状态胶囊（7pt 圆点 + 11.5pt 文案，22pt 高）。圆点/文案由调用方持引用动态刷新。
    func makeStatusPill(initialText: String) -> (pill: NSView, dot: NSView, label: NSTextField) {
        let dot = NSView()
        dot.wantsLayer = true
        dot.layer?.cornerRadius = 3.5
        dot.translatesAutoresizingMaskIntoConstraints = false
        dot.widthAnchor.constraint(equalToConstant: 7).isActive = true
        dot.heightAnchor.constraint(equalToConstant: 7).isActive = true

        let badgeLabel = NSTextField(labelWithString: initialText)
        badgeLabel.font = .systemFont(ofSize: 11.5, weight: .semibold)
        badgeLabel.translatesAutoresizingMaskIntoConstraints = false

        let pill = NSView()
        pill.wantsLayer = true
        pill.layer?.cornerRadius = 11
        pill.layer?.cornerCurve = .continuous
        pill.translatesAutoresizingMaskIntoConstraints = false
        pill.addSubview(dot)
        pill.addSubview(badgeLabel)
        NSLayoutConstraint.activate([
            pill.heightAnchor.constraint(equalToConstant: 22),
            dot.leadingAnchor.constraint(equalTo: pill.leadingAnchor, constant: 9),
            dot.centerYAnchor.constraint(equalTo: pill.centerYAnchor),
            badgeLabel.leadingAnchor.constraint(equalTo: dot.trailingAnchor, constant: 5),
            badgeLabel.trailingAnchor.constraint(equalTo: pill.trailingAnchor, constant: -10),
            badgeLabel.centerYAnchor.constraint(equalTo: pill.centerYAnchor),
        ])
        return (pill, dot, badgeLabel)
    }

    @MainActor
    func refreshPermissionStatus() {
        guard builtTabs.contains(.about) else { return }
        let granted = AppCoordinatorShared.deps?.permission.isGranted() ?? false
        if granted {
            permDot?.layer?.backgroundColor = DesignTokens.statusOK.cgColor
            permBadgeLabel?.stringValue = "已授权"
            permBadgeLabel?.textColor = NSColor(srgbRed: 0.08, green: 0.56, blue: 0.22, alpha: 1)
            permPill?.layer?.backgroundColor = DesignTokens.statusOK.withAlphaComponent(0.14).cgColor
            permButtonRef?.isHidden = true
            permSubtitleLabel?.stringValue = "权限正常，全局热键随时可用"
            Log.event(.app, "settings.permission", ["state": "granted"])
        } else {
            permDot?.layer?.backgroundColor = DesignTokens.statusWarn.cgColor
            permBadgeLabel?.stringValue = "未授权"
            permBadgeLabel?.textColor = NSColor(srgbRed: 0.72, green: 0.40, blue: 0.0, alpha: 1)
            permPill?.layer?.backgroundColor = DesignTokens.statusWarn.withAlphaComponent(0.15).cgColor
            permButtonRef?.isHidden = false
            permSubtitleLabel?.stringValue = "未授权时无法截屏；授权后需重启 Snapcut"
            Log.event(.app, "settings.permission", ["state": "denied"])
        }

        // 辅助功能权限：只查不弹（AXIsProcessTrusted 不触发任何系统弹窗）
        let axGranted = AccessibilityPermission.isTrusted()
        if axGranted {
            axPermDot?.layer?.backgroundColor = DesignTokens.statusOK.cgColor
            axPermBadgeLabel?.stringValue = "已授权"
            axPermBadgeLabel?.textColor = NSColor(srgbRed: 0.08, green: 0.56, blue: 0.22, alpha: 1)
            axPermPill?.layer?.backgroundColor = DesignTokens.statusOK.withAlphaComponent(0.14).cgColor
            axPermButtonRef?.isHidden = true
            axPermSubtitleLabel?.stringValue = "权限正常，智能框选可精准识别表格、控件与网页区块"
        } else {
            axPermDot?.layer?.backgroundColor = DesignTokens.statusWarn.cgColor
            axPermBadgeLabel?.stringValue = "未授权"
            axPermBadgeLabel?.textColor = NSColor(srgbRed: 0.72, green: 0.40, blue: 0.0, alpha: 1)
            axPermPill?.layer?.backgroundColor = DesignTokens.statusWarn.withAlphaComponent(0.15).cgColor
            axPermButtonRef?.isHidden = false
            axPermSubtitleLabel?.stringValue = "开启后可识别表格与网页元素；未开启仅用视觉识别"
        }
        Log.event(.app, "settings.permission.accessibility", ["state": axGranted ? "granted" : "denied"])
    }

    @MainActor
    func refreshUpdateStatus() {
        guard builtTabs.contains(.about) else { return }
        guard let updating = AppCoordinatorShared.deps?.updating else {
            updateSwitch?.setOn(false, animated: false)
            updateSubtitleLabel?.stringValue = "更新服务未就绪"
            return
        }
        updateSwitch?.setOn(updating.automaticallyChecksForUpdates, animated: false)
        let version = (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? "?"
        updateSubtitleLabel?.stringValue = updating.lastCheckDescription
            .map { "当前 \(version) · \($0)" } ?? "当前 \(version) · 每日自动检查一次"
    }


    // MARK: - 视觉记忆历史：自动清理 / 手动清理

    /// 当前自动清理档位在分段控件里的下标（旧配置/非法值回落「不清理」）
    var autoCleanSegmentIndex: Int {
        AppSettings.HistoryAutoCleanDays.allCases.firstIndex(of: settings.historyAutoCleanDays) ?? 0
    }

    func autoCleanHistoryRow() -> NSView {
        let segment = GlassSegmentedControl(
            titles: AppSettings.HistoryAutoCleanDays.allCases.map(\.shortLabel)
        )
        segment.setSelectedIndex(autoCleanSegmentIndex, animated: false)
        segment.onSelect = { [weak self] index in
            self?.historyAutoCleanChanged(index)
        }
        historyAutoCleanSegment = segment
        return settingRow(
            "自动清理过期记录",
            subtitle: "按时间自动清理未星标截图，星标记录永久保留",
            subtitleLines: 2,
            trailing: [segment]
        )
    }

    func recordingsHistoryRow() -> NSView {
        let button = GlassMiniButton(title: "查看历史")
        button.target = self
        button.action = #selector(openRecordingsHistoryFromSettings)
        return settingRow(
            "录屏 / GIF 历史",
            subtitle: "在视觉记忆库中查看已保存的录屏与 GIF，支持预览、裁剪与导出",
            subtitleLines: 2,
            trailing: [button]
        )
    }

    @objc func openRecordingsHistoryFromSettings() {
        window?.close()
        AppCoordinatorShared.coordinator?.openRecordingsHistory()
    }

    func manualCleanHistoryRow() -> NSView {
        let unstarred = GlassMiniButton(title: "清理未星标")
        unstarred.target = self
        unstarred.action = #selector(cleanUnstarredHistory)
        historyCleanUnstarredBtn = unstarred

        let clearAll = GlassMiniButton(title: "清空全部")
        clearAll.target = self
        clearAll.action = #selector(clearAllHistoryRecords)
        historyCleanAllBtn = clearAll

        let (row, subtitle) = settingRowWithMutableSubtitle(
            "手动清理历史",
            initialSubtitle: historyCleanSubtitleText(),
            trailing: [unstarred, clearAll]
        )
        historyCleanCountLabel = subtitle
        return row
    }

    func historyCleanSubtitleText() -> String {
        let stats = AppCoordinatorShared.coordinator?.historyStats()
        return "当前共 \(stats?.total ?? 0) 条（含 \(stats?.starred ?? 0) 条星标）"
    }

    /// 同步副标题里的实时条数与按钮可用态（设置窗成为 key / 清理后 / 档位变更后）
    func refreshHistoryCleanRow() {
        guard builtTabs.contains(.general), let historyCleanCountLabel else { return }
        let stats = AppCoordinatorShared.coordinator?.historyStats()
        let total = stats?.total ?? 0
        let starred = stats?.starred ?? 0
        historyCleanCountLabel.stringValue = historyCleanSubtitleText()
        // GlassMiniButton 没有内建禁用视觉态（它是全页面共用的控件，不动它），
        // 这里用 alpha 轻度压暗 + isEnabled 双保险，避免“看着能点却没反应”
        let canCleanUnstarred = total - starred > 0
        let canCleanAll = total > 0
        historyCleanUnstarredBtn?.isEnabled = canCleanUnstarred
        historyCleanUnstarredBtn?.alphaValue = canCleanUnstarred ? 1 : 0.45
        historyCleanAllBtn?.isEnabled = canCleanAll
        historyCleanAllBtn?.alphaValue = canCleanAll ? 1 : 0.45
    }

    /// 切换自动清理档位：立即持久化 + 协调器同步档位并清一次（不等下次启动）
    func historyAutoCleanChanged(_ index: Int) {
        let all = AppSettings.HistoryAutoCleanDays.allCases
        guard all.indices.contains(index) else { return }
        let value = all[index]
        guard settings.historyAutoCleanDays != value else { return }

        let before = AppCoordinatorShared.coordinator?.historyStats().total ?? 0
        settings.historyAutoCleanDays = value
        persist()
        let after = AppCoordinatorShared.coordinator?.historyStats().total ?? 0
        let removed = max(0, before - after)
        refreshHistoryCleanRow()
        if removed > 0 {
            CaptureToast.show(message: "已按\(value.shortLabel)清理 \(removed) 条过期历史", status: .ok)
        }
        Log.event(.app, "settings.historyAutoClean", [
            "days": "\(value.rawValue)",
            "removed": "\(removed)",
        ])
    }

    @objc func cleanUnstarredHistory() {
        guard let coordinator = AppCoordinatorShared.coordinator else { return }
        let stats = coordinator.historyStats()
        guard stats.total - stats.starred > 0 else {
            CaptureToast.show(message: "没有未星标历史可清理", status: .warn)
            refreshHistoryCleanRow()
            return
        }
        let removed = coordinator.clearHistory(includeStarred: false)
        refreshHistoryCleanRow()
        CaptureToast.show(message: "已清理 \(removed) 条未星标历史", status: .ok)
    }

    @objc func clearAllHistoryRecords() {
        guard let coordinator = AppCoordinatorShared.coordinator else { return }
        let stats = coordinator.historyStats()
        guard stats.total > 0 else {
            CaptureToast.show(message: "历史库已经是空的", status: .warn)
            refreshHistoryCleanRow()
            return
        }

        // 星标也会被清掉 ⇒ 必须一次轻确认（不弹二次弹窗，不改默认按钮优先级）
        let alert = NSAlert()
        alert.messageText = "清空全部历史记录？"
        alert.informativeText = "将删除全部 \(stats.total) 条截图（含 \(stats.starred) 条星标），此操作不可撤销。"
        alert.addButton(withTitle: "清空全部")
        alert.addButton(withTitle: "取消")
        alert.alertStyle = .warning
        alert.buttons.last?.keyEquivalent = "\u{1b}"
        guard alert.runModal() == .alertFirstButtonReturn else { return }

        let removed = coordinator.clearHistory(includeStarred: true)
        refreshHistoryCleanRow()
        CaptureToast.show(message: "已清空全部 \(removed) 条历史", status: .ok)
    }

    // MARK: - 文本剪贴板历史：自动清理 / 忽略应用 / 手动清理

    var textClipboardAutoCleanSegmentIndex: Int {
        AppSettings.HistoryAutoCleanDays.allCases.firstIndex(of: settings.textClipboardAutoCleanDays) ?? 0
    }

    func textClipboardAutoCleanRow() -> NSView {
        let segment = GlassSegmentedControl(
            titles: AppSettings.HistoryAutoCleanDays.allCases.map(\.shortLabel)
        )
        segment.setSelectedIndex(textClipboardAutoCleanSegmentIndex, animated: false)
        segment.onSelect = { [weak self] index in
            self?.textClipboardAutoCleanChanged(index)
        }
        textClipboardAutoCleanSegment = segment
        return settingRow(
            "自动清理未星标",
            subtitle: "按时间自动清理未星标文本，星标文本永久保留",
            subtitleLines: 2,
            trailing: [segment]
        )
    }

    func textClipboardCleanRow() -> NSView {
        let cleanButton = GlassMiniButton(title: "清理…")
        cleanButton.target = self
        cleanButton.action = #selector(showTextClipboardCleanMenu(_:))
        textClipboardCleanButton = cleanButton

        let (row, subtitle) = settingRowWithMutableSubtitle(
            "清理文本历史",
            initialSubtitle: textClipboardCleanSubtitleText(),
            trailing: [cleanButton]
        )
        textClipboardCleanCountLabel = subtitle
        return row
    }

    func textClipboardCleanSubtitleText() -> String {
        let summary = TextClipboardStore.shared.countSummary()
        return "共 \(summary.total) 条（星标 \(summary.starred) 条）"
    }

    func refreshTextClipboardCleanRow() {
        guard builtTabs.contains(.general), let textClipboardCleanCountLabel else { return }
        let summary = TextClipboardStore.shared.countSummary()
        textClipboardCleanCountLabel.stringValue = "共 \(summary.total) 条（星标 \(summary.starred) 条）"
        let canClean = summary.total > 0
        textClipboardCleanButton?.isEnabled = canClean
        textClipboardCleanButton?.alphaValue = canClean ? 1 : 0.45
    }

    func textClipboardAutoCleanChanged(_ index: Int) {
        let all = AppSettings.HistoryAutoCleanDays.allCases
        guard all.indices.contains(index) else { return }
        let value = all[index]
        guard settings.textClipboardAutoCleanDays != value else { return }

        let before = TextClipboardStore.shared.countSummary().total
        settings.textClipboardAutoCleanDays = value
        persist()
        let after = TextClipboardStore.shared.countSummary().total
        let removed = max(0, before - after)
        refreshTextClipboardCleanRow()
        if removed > 0 {
            CaptureToast.show(message: "已按\(value.shortLabel)清理 \(removed) 条过期文本", status: .ok)
        }
        Log.event(.app, "settings.textClipboardAutoClean", [
            "days": "\(value.rawValue)",
            "removed": "\(removed)",
        ])
    }

    func commitTextClipboardIgnoredApps(_ rawText: String) {
        let parsed = TextClipboardPrivacyFilter.parseIgnoredAppsInput(rawText)
        if settings.textClipboardIgnoredApps != parsed {
            settings.textClipboardIgnoredApps = parsed
            persist()
        }
        textClipboardIgnoredAppsField?.text = TextClipboardPrivacyFilter.formatIgnoredAppsInput(parsed)
    }

    @objc func showTextClipboardCleanMenu(_ sender: NSButton) {
        let summary = TextClipboardStore.shared.countSummary()
        let menu = NSMenu()

        let cleanUnstarred = NSMenuItem(
            title: "清理未星标文本（\(summary.unstarred) 条）",
            action: #selector(cleanUnstarredTextClipboard),
            keyEquivalent: ""
        )
        cleanUnstarred.target = self
        cleanUnstarred.isEnabled = summary.unstarred > 0
        menu.addItem(cleanUnstarred)

        let clearAll = NSMenuItem(
            title: "清空全部文本（含星标，\(summary.total) 条）",
            action: #selector(clearAllTextClipboard),
            keyEquivalent: ""
        )
        clearAll.target = self
        clearAll.isEnabled = summary.total > 0
        menu.addItem(clearAll)

        let origin = NSPoint(x: 0, y: sender.bounds.height + 6)
        menu.popUp(positioning: nil, at: origin, in: sender)
    }

    @objc func cleanUnstarredTextClipboard() {
        let summary = TextClipboardStore.shared.countSummary()
        guard summary.unstarred > 0 else {
            CaptureToast.show(message: "没有未星标文本可清理", status: .warn)
            refreshTextClipboardCleanRow()
            return
        }
        let removed = AppCoordinatorShared.coordinator?.clearTextClipboardHistory(includeStarred: false)
            ?? TextClipboardStore.shared.clearAll(includeStarred: false)
        refreshTextClipboardCleanRow()
        CaptureToast.show(message: "已清理 \(removed) 条未星标文本", status: .ok)
    }

    @objc func clearAllTextClipboard() {
        let summary = TextClipboardStore.shared.countSummary()
        guard summary.total > 0 else {
            CaptureToast.show(message: "文本剪贴板历史已经是空的", status: .warn)
            refreshTextClipboardCleanRow()
            return
        }

        if summary.starred > 0 {
            let alert = NSAlert()
            alert.messageText = "清空全部文本历史？"
            alert.informativeText = "将删除全部 \(summary.total) 条文本记录（含 \(summary.starred) 条星标），此操作不可撤销。"
            alert.addButton(withTitle: "清空全部")
            alert.addButton(withTitle: "取消")
            alert.alertStyle = .warning
            alert.buttons.last?.keyEquivalent = "\u{1b}"
            guard alert.runModal() == .alertFirstButtonReturn else { return }
        }

        let removed = AppCoordinatorShared.coordinator?.clearTextClipboardHistory(includeStarred: true)
            ?? TextClipboardStore.shared.clearAll(includeStarred: true)
        refreshTextClipboardCleanRow()
        CaptureToast.show(message: "已清空全部 \(removed) 条文本历史", status: .ok)
    }

    func installTextClipboardObserver() {
        guard textClipboardObserver == nil else { return }
        textClipboardObserver = NotificationCenter.default.addObserver(
            forName: TextClipboardStore.didChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshTextClipboardCleanRow()
            }
        }
    }

    func removeTextClipboardObserver() {
        if let textClipboardObserver {
            NotificationCenter.default.removeObserver(textClipboardObserver)
            self.textClipboardObserver = nil
        }
    }

    func persist() {
        guard let store else { return }
        store.save(settings)
        AppCoordinatorShared.coordinator?.settings = settings
        AppCoordinatorShared.coordinator?.rebindCaptureHotkeys()
        AppCoordinatorShared.coordinator?.invalidateToolbar()
    }

}
