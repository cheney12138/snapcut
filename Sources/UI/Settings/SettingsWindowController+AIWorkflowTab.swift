import AppKit
import Carbon.HIToolbox
import UniformTypeIdentifiers

@MainActor
extension SettingsWindowController {
    // MARK: - 3. AI 工作流 Tab

    static let defaultMCPCopyHint = "一键写入稳定入口，切换开发/正式版无需再改配置"

    static func aiTierSubtitle(for tier: AIImageQualityTier) -> String {
        switch tier {
        case .standard:
            return "长边 ≤ 1568px · 约 120–250 KB（较 Retina 省 ~79% Token）"
        case .compact:
            return "长边 ≤ 1024px · 约 50–110 KB（适合多图连发与长对话）"
        }
    }

    func buildAIWorkflowPane() {
        let header = makePageHeader(
            title: "AI 工作流",
            subtitle: "按预算压图直推当前 Agent，支持录屏分镜与本地只读 MCP"
        )

        // 卡片 0：瘦身审计（顶部仪器级统计卡）
        let auditView = AISavingsAuditCardView(width: Self.rowWidth)
        auditView.iconProvider = { [weak self] bundleID in
            self?.cachedAppIcon(forBundleID: bundleID)
        }
        auditView.onPeriodChanged = { [weak self] period in
            guard let self else { return }
            self.selectedAISavingsPeriod = period
            self.refreshAISavingsAuditAsync()
        }
        auditView.onScopeChanged = { [weak self] scope in
            guard let self else { return }
            self.selectedAISavingsScope = scope
            self.refreshAISavingsAuditAsync()
        }
        auditView.onRequestClear = { [weak self] in
            self?.confirmClearAISavingsAudit()
        }
        aiSavingsAuditView = auditView

        let savingsSection = makeSection(
            title: "瘦身审计",
            symbol: "chart.bar.xaxis",
            rows: [auditView]
        )

        // 卡片 1：发送与投递偏好（去多色小图标、短分段避免挤压折行）
        aiDefaultTierSegment = GlassSegmentedControl(titles: ["标准", "极省"])
        aiDefaultTierSegment.onSelect = { [weak self] index in
            self?.aiDefaultTierChanged(index)
        }
        let (tierRow, tierSub) = settingRowWithMutableSubtitle(
            "默认发送尺寸",
            initialSubtitle: Self.aiTierSubtitle(for: settings.aiWorkflowConfig.defaultTier),
            subtitleLines: 1,
            trailing: [aiDefaultTierSegment]
        )
        aiDefaultTierSubtitleLabel = tierSub

        aiOptimizeClipboardAndDragSwitch = GlassSwitch()
        aiOptimizeClipboardAndDragSwitch.target = self
        aiOptimizeClipboardAndDragSwitch.action = #selector(aiOptimizeClipboardAndDragToggled(_:))

        aiShowToolbarButtonSwitch = GlassSwitch()
        aiShowToolbarButtonSwitch.target = self
        aiShowToolbarButtonSwitch.action = #selector(aiShowToolbarButtonToggled(_:))

        aiAutoPasteSwitch = GlassSwitch()
        aiAutoPasteSwitch.target = self
        aiAutoPasteSwitch.action = #selector(aiAutoPasteToggled(_:))

        aiPreserveClipboardSwitch = GlassSwitch()
        aiPreserveClipboardSwitch.target = self
        aiPreserveClipboardSwitch.action = #selector(aiPreserveClipboardToggled(_:))

        let deliverySection = makeSection(
            title: "发送与投递",
            symbol: "paperplane",
            rows: [
                tierRow,
                settingRow(
                    "粘贴/拖入 Agent 时自动瘦身",
                    subtitle: "仅当 ⌘V 粘贴或拖图进入下方已启用 Agent 宿主时按档位压图；其他 App 保持无损原图",
                    trailing: [aiOptimizeClipboardAndDragSwitch]
                ),
                settingRow(
                    "工具栏显示快捷按钮",
                    trailing: [aiShowToolbarButtonSwitch]
                ),
                settingRow(
                    "切回窗口后自动粘贴",
                    subtitle: "未授辅助功能时仅复制并切回窗口",
                    trailing: [aiAutoPasteSwitch]
                ),
                settingRow(
                    "不污染剪贴板",
                    subtitle: "自动粘贴完成后还原原剪贴板，不写入第三方剪贴板历史",
                    trailing: [aiPreserveClipboardSwitch]
                ),
            ]
        )

        // 卡片 2：投递目标（真实 App 图标 + 6pt 在线状态点 + 未安装折叠）
        let addRunningAppBtn = GlassMiniButton(title: "+ 添加应用")
        addRunningAppBtn.target = self
        addRunningAppBtn.action = #selector(showAddRunningAgentHostMenu(_:))

        aiHostListStack = NSStackView()
        aiHostListStack.orientation = .vertical
        aiHostListStack.alignment = .leading
        aiHostListStack.spacing = 0
        aiHostListStack.edgeInsets = NSEdgeInsetsZero
        aiHostListStack.translatesAutoresizingMaskIntoConstraints = false
        aiHostListStack.widthAnchor.constraint(equalToConstant: Self.rowWidth).isActive = true

        let hostSection = makeSection(
            title: "投递目标",
            symbol: "arrow.up.forward.app",
            rows: [
                makeAIHostListHeaderRow(trailing: addRunningAppBtn),
                aiHostListStack,
            ]
        )

        // 卡片 3：录屏与 GIF 分镜
        aiStoryboardFrameSegment = GlassSegmentedControl(
            titles: AIWorkflowSettings.validStoryboardFrameCounts.map { "\($0) 帧" }
        )
        aiStoryboardFrameSegment.onSelect = { [weak self] index in
            self?.aiStoryboardFrameCountChanged(index)
        }

        aiStoryboardClickMarkerSwitch = GlassSwitch()
        aiStoryboardClickMarkerSwitch.target = self
        aiStoryboardClickMarkerSwitch.action = #selector(aiStoryboardClickMarkerToggled(_:))

        aiStoryboardTimelineSwitch = GlassSwitch()
        aiStoryboardTimelineSwitch.target = self
        aiStoryboardTimelineSwitch.action = #selector(aiStoryboardTimelineToggled(_:))

        let storyboardSection = makeSection(
            title: "录屏与 GIF 分镜",
            symbol: "rectangle.grid.2x2",
            rows: [
                settingRow(
                    "默认抽取帧数",
                    trailing: [aiStoryboardFrameSegment]
                ),
                settingRow(
                    "分镜标注点击准星",
                    trailing: [aiStoryboardClickMarkerSwitch]
                ),
                settingRow(
                    "终端投递附带时间轴",
                    subtitle: "默认仅粘贴短路径；开启后附带毫秒级事件摘要",
                    trailing: [aiStoryboardTimelineSwitch]
                ),
            ]
        )

        // 卡片 4：本地只读 MCP
        aiMCPEnabledSwitch = GlassSwitch()
        aiMCPEnabledSwitch.target = self
        aiMCPEnabledSwitch.action = #selector(aiMCPEnabledToggled(_:))

        let (mcpPillView, mcpDotView, mcpBadge) = makeStatusPill(initialText: "检查中…")
        aiMCPStatusPill = mcpPillView
        aiMCPStatusDot = mcpDotView
        aiMCPStatusBadgeLabel = mcpBadge

        let (mcpPathRow, mcpPathSub) = settingRowWithMutableSubtitle(
            "稳定入口",
            initialSubtitle: MCPSymlinkManager.stableSymlinkPath,
            trailing: [mcpPillView]
        )
        mcpPathSub.font = NSFont.monospacedSystemFont(ofSize: 10.5, weight: .regular)
        mcpPathSub.lineBreakMode = .byTruncatingMiddle
        aiMCPPathRow = mcpPathRow
        aiMCPPathSubtitleLabel = mcpPathSub

        let copyClaudeBtn = GlassMiniButton(title: "Claude 命令")
        copyClaudeBtn.target = self
        copyClaudeBtn.action = #selector(copyClaudeMCPCommandClicked)

        let copyMCPJsonBtn = GlassMiniButton(title: "复制 JSON")
        copyMCPJsonBtn.target = self
        copyMCPJsonBtn.action = #selector(copyGenericMCPJSONClicked)

        let (copyRow, copySub) = settingRowWithMutableSubtitle(
            "客户端接入",
            initialSubtitle: Self.defaultMCPCopyHint,
            subtitleLines: 1,
            trailing: [copyClaudeBtn, copyMCPJsonBtn]
        )
        aiMCPCopyHintLabel = copySub

        aiMCPClientListStack = NSStackView()
        aiMCPClientListStack.orientation = .vertical
        aiMCPClientListStack.alignment = .leading
        aiMCPClientListStack.spacing = 0
        aiMCPClientListStack.edgeInsets = NSEdgeInsetsZero
        aiMCPClientListStack.translatesAutoresizingMaskIntoConstraints = false
        aiMCPClientListStack.widthAnchor.constraint(equalToConstant: Self.rowWidth).isActive = true

        let mcpSection = makeSection(
            title: "本地只读 MCP",
            symbol: "terminal",
            rows: [
                settingRow(
                    "启用本地只读 MCP",
                    subtitle: "零联网 · 仅经本机 Unix Socket 响应 Agent 请求",
                    trailing: [aiMCPEnabledSwitch]
                ),
                mcpPathRow,
                copyRow,
                aiMCPClientListStack,
            ]
        )

        installFixedHeaderPage(header: header, sections: [
            savingsSection,
            deliverySection,
            hostSection,
            storyboardSection,
            mcpSection,
        ], into: aiWorkflowPane)
    }


    // MARK: - AI 工作流偏好、Agent 宿主与 MCP 配置

    static let terminalHostKeywords: [String] = [
        "terminal", "iterm", "ghostty", "warp", "herdr", "wezterm", "alacritty", "kitty",
    ]

    static func mcpHelperPath() -> String {
        Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/snapcut-mcp").path
    }

    func aiDefaultTierChanged(_ index: Int) {
        let all = AIImageQualityTier.allCases
        guard all.indices.contains(index) else { return }
        let chosen = all[index]
        guard settings.aiWorkflowConfig.defaultTier != chosen else { return }
        settings.aiWorkflowConfig.defaultTier = chosen
        aiDefaultTierSubtitleLabel?.stringValue = Self.aiTierSubtitle(for: chosen)
        persist()
        Log.event(.app, "settings.ai.defaultTier", ["tier": chosen.rawValue])
    }

    @objc func aiOptimizeClipboardAndDragToggled(_ sender: GlassSwitch) {
        guard settings.aiWorkflowConfig.optimizeClipboardAndDrag != sender.isOn else { return }
        settings.aiWorkflowConfig.optimizeClipboardAndDrag = sender.isOn
        persist()
        Log.event(.app, "settings.ai.optimizeClipboardAndDrag", ["on": "\(sender.isOn)"])
    }

    @objc func aiShowToolbarButtonToggled(_ sender: GlassSwitch) {
        guard settings.aiWorkflowConfig.showToolbarButton != sender.isOn else { return }
        settings.aiWorkflowConfig.showToolbarButton = sender.isOn
        persist()
        AppCoordinatorShared.coordinator?.invalidateToolbar()
        Log.event(.app, "settings.ai.showToolbarButton", ["enabled": "\(sender.isOn)"])
    }

    @objc func aiAutoPasteToggled(_ sender: GlassSwitch) {
        guard settings.aiWorkflowConfig.autoPasteAfterActivate != sender.isOn else { return }
        settings.aiWorkflowConfig.autoPasteAfterActivate = sender.isOn
        persist()
        Log.event(.app, "settings.ai.autoPaste", ["enabled": "\(sender.isOn)"])
    }

    @objc func aiPreserveClipboardToggled(_ sender: GlassSwitch) {
        guard settings.aiWorkflowConfig.preserveClipboardAfterAutoPaste != sender.isOn else { return }
        settings.aiWorkflowConfig.preserveClipboardAfterAutoPaste = sender.isOn
        persist()
        Log.event(.app, "settings.ai.preserveClipboard", ["enabled": "\(sender.isOn)"])
    }

    func aiStoryboardFrameCountChanged(_ index: Int) {
        let counts = AIWorkflowSettings.validStoryboardFrameCounts
        guard counts.indices.contains(index) else { return }
        let chosen = counts[index]
        guard settings.aiWorkflowConfig.storyboardDefaultFrameCount != chosen else { return }
        settings.aiWorkflowConfig.storyboardDefaultFrameCount = chosen
        persist()
        Log.event(.app, "settings.ai.storyboardFrames", ["count": "\(chosen)"])
    }

    @objc func aiStoryboardClickMarkerToggled(_ sender: GlassSwitch) {
        guard settings.aiWorkflowConfig.storyboardShowClickMarker != sender.isOn else { return }
        settings.aiWorkflowConfig.storyboardShowClickMarker = sender.isOn
        persist()
        Log.event(.app, "settings.ai.storyboardClickMarker", ["enabled": "\(sender.isOn)"])
    }

    @objc func aiStoryboardTimelineToggled(_ sender: GlassSwitch) {
        guard settings.aiWorkflowConfig.storyboardIncludeTimelineInTUI != sender.isOn else { return }
        settings.aiWorkflowConfig.storyboardIncludeTimelineInTUI = sender.isOn
        persist()
        Log.event(.app, "settings.ai.storyboardTimeline", ["enabled": "\(sender.isOn)"])
    }

    @objc func aiMCPEnabledToggled(_ sender: GlassSwitch) {
        guard settings.aiWorkflowConfig.mcpEnabled != sender.isOn else { return }
        settings.aiWorkflowConfig.mcpEnabled = sender.isOn
        persist()
        if let lastSymlinkState, let lastMCPHelperExists {
            renderMCPHelperStatus(symlinkState: lastSymlinkState, helperExists: lastMCPHelperExists)
        } else {
            startAIWorkflowAsyncScan()
        }
        Log.event(.app, "settings.ai.mcpEnabled", ["enabled": "\(sender.isOn)"])
    }

    @objc func showAddRunningAgentHostMenu(_ sender: NSButton) {
        let selfPID = ProcessInfo.processInfo.processIdentifier
        let selfBundleKey = Bundle.main.bundleIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let existingKeys = Set(
            AgentHostRegistry.mergedRules(userOverrides: settings.aiWorkflowConfig.hostOverrides)
                .map { $0.bundleIdentifier.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
        )

        var seenKeys = Set<String>()
        var candidates: [(bundleID: String, name: String)] = []
        for app in NSWorkspace.shared.runningApplications {
            guard app.activationPolicy == .regular,
                  app.processIdentifier != selfPID,
                  let rawID = app.bundleIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !rawID.isEmpty else { continue }
            let key = rawID.lowercased()
            guard key != selfBundleKey,
                  !existingKeys.contains(key),
                  !seenKeys.contains(key) else { continue }
            seenKeys.insert(key)
            let name = app.localizedName?.trimmingCharacters(in: .whitespacesAndNewlines)
            candidates.append((rawID, (name?.isEmpty == false ? name! : rawID)))
        }
        candidates.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }

        let menu = NSMenu()
        if candidates.isEmpty {
            let emptyItem = NSMenuItem(title: "暂无可添加的运行中应用", action: nil, keyEquivalent: "")
            emptyItem.isEnabled = false
            menu.addItem(emptyItem)
        } else {
            for candidate in candidates {
                let item = NSMenuItem(
                    title: "\(candidate.name)（\(candidate.bundleID)）",
                    action: #selector(addRunningAgentHostPicked(_:)),
                    keyEquivalent: ""
                )
                item.target = self
                item.representedObject = [candidate.bundleID, candidate.name]
                menu.addItem(item)
            }
        }
        let origin = NSPoint(x: 0, y: sender.bounds.height + 6)
        menu.popUp(positioning: nil, at: origin, in: sender)
    }

    @objc func addRunningAgentHostPicked(_ sender: NSMenuItem) {
        guard let pair = sender.representedObject as? [String],
              pair.count == 2 else { return }
        let bundleID = pair[0]
        let displayName = pair[1]
        let lowered = "\(bundleID) \(displayName)".lowercased()
        let isTerminal = Self.terminalHostKeywords.contains { lowered.contains($0) }
        let newRule = AgentHostRule(
            bundleIdentifier: bundleID,
            displayName: displayName,
            mode: isTerminal ? .tuiFilePath : .guiImage,
            isEnabled: true,
            isBuiltIn: false
        )
        upsertHostOverride(rule: newRule, mode: newRule.mode, isEnabled: true)
        Log.event(.app, "settings.ai.addHost", ["bundleID": bundleID, "mode": newRule.mode.rawValue])
    }

    func upsertHostOverride(
        rule: AgentHostRule,
        mode: AgentDeliveryMode,
        isEnabled: Bool,
        reloadList: Bool = true
    ) {
        let key = rule.bundleIdentifier.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !key.isEmpty else { return }
        let updated = AgentHostRule(
            bundleIdentifier: rule.bundleIdentifier,
            displayName: rule.displayName,
            mode: mode,
            isEnabled: isEnabled,
            isBuiltIn: rule.isBuiltIn
        )
        var overrides = settings.aiWorkflowConfig.hostOverrides
        if let idx = overrides.firstIndex(where: {
            $0.bundleIdentifier.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == key
        }) {
            overrides[idx] = updated
        } else {
            overrides.append(updated)
        }
        settings.aiWorkflowConfig.hostOverrides = overrides
        settings.aiWorkflowConfig = settings.aiWorkflowConfig.sanitized()
        persist()
        if reloadList {
            refreshAIHostListImmediatelyOrScan()
        } else {
            updateAIHostStatusesInPlace()
        }
    }

    @objc func aiHostSwitchToggled(_ sender: GlassSwitch) {
        guard let bundleID = sender.identifier?.rawValue else { return }
        let rules = AgentHostRegistry.mergedRules(userOverrides: settings.aiWorkflowConfig.hostOverrides)
        guard let matched = AgentHostRegistry.rule(for: bundleID, rules: rules) else { return }
        // 原地更新行状态与顶部默认摘要，不销毁重建当前行，确保 GlassSwitch 弹簧动效完整播完且行不跳走
        upsertHostOverride(rule: matched, mode: matched.mode, isEnabled: sender.isOn, reloadList: false)
        Log.event(.app, "settings.ai.hostEnabled", ["bundleID": matched.bundleIdentifier, "enabled": "\(sender.isOn)"])
    }

    @objc func aiHostRemoveClicked(_ sender: GlassMiniButton) {
        guard let bundleID = sender.identifier?.rawValue else { return }
        let key = bundleID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        settings.aiWorkflowConfig.hostOverrides.removeAll {
            $0.bundleIdentifier.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == key
        }
        settings.aiWorkflowConfig = settings.aiWorkflowConfig.sanitized()
        persist()
        refreshAIHostListImmediatelyOrScan()
        Log.event(.app, "settings.ai.removeHost", ["bundleID": bundleID])
    }

    func makeAIHostListHeaderRow(trailing: NSView) -> NSStackView {
        let titleLabel = NSTextField(labelWithString: "Agent 宿主")
        titleLabel.font = DesignTokens.Font.body
        titleLabel.textColor = DesignTokens.label1
        titleLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

        let infoButton = SettingsInfoIconButton()
        infoButton.toolTip = "查看自动投递规则"
        infoButton.target = self
        infoButton.action = #selector(toggleAIHostRulesPopover(_:))
        aiHostInfoButton = infoButton

        let titleRow = NSStackView(views: [titleLabel, infoButton])
        titleRow.orientation = .horizontal
        titleRow.alignment = .centerY
        titleRow.spacing = 4

        let statusDot = Self.makeLiveStatusDot(color: DesignTokens.label3)
        aiHostStatusDot = statusDot

        let sub = NSTextField(labelWithString: "正在检测运行中的宿主…")
        sub.font = DesignTokens.Font.note
        sub.textColor = DesignTokens.label2
        sub.lineBreakMode = .byTruncatingTail
        sub.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        aiHostStatusSubtitleLabel = sub

        let subRow = NSStackView(views: [statusDot, sub])
        subRow.orientation = .horizontal
        subRow.alignment = .centerY
        subRow.spacing = 6
        subRow.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let col = NSStackView(views: [titleRow, subRow])
        col.orientation = .vertical
        col.alignment = .leading
        col.spacing = 2
        col.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        trailing.setContentCompressionResistancePriority(.required, for: .horizontal)

        let stack = NSStackView(views: [col, makeHorizontalSpacer(), trailing])
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = DesignTokens.Spacing.s2
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.widthAnchor.constraint(equalToConstant: Self.rowWidth).isActive = true
        stack.heightAnchor.constraint(equalToConstant: 50).isActive = true
        return stack
    }

    static func makeLiveStatusDot(color: NSColor) -> NSView {
        let dot = NSView()
        dot.wantsLayer = true
        dot.layer?.cornerRadius = 3
        dot.layer?.backgroundColor = color.cgColor
        dot.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            dot.widthAnchor.constraint(equalToConstant: 6),
            dot.heightAnchor.constraint(equalToConstant: 6),
        ])
        return dot
    }

    @objc func toggleAIHostRulesPopover(_ sender: NSButton) {
        if let existing = aiHostRulesPopover, existing.isShown {
            existing.close()
            return
        }
        let popover = NSPopover()
        popover.behavior = .transient
        popover.animates = true
        popover.appearance = window?.effectiveAppearance ?? sender.effectiveAppearance
        popover.delegate = self
        popover.contentViewController = AIHostRulesPopoverViewController()
        aiHostRulesPopover = popover
        aiHostInfoButton?.setActiveState(true)
        popover.show(relativeTo: sender.bounds, of: sender, preferredEdge: .maxY)
    }

    func closeAIHostRulesPopover() {
        aiHostRulesPopover?.close()
        aiHostRulesPopover = nil
        aiHostInfoButton?.setActiveState(false)
    }

    func popoverDidClose(_ notification: Notification) {
        guard let closed = notification.object as? NSPopover,
              closed === aiHostRulesPopover else { return }
        aiHostRulesPopover = nil
        aiHostInfoButton?.setActiveState(false)
    }

    static func hostStatusPresentation(
        rule: AgentHostRule,
        appURL: URL?,
        isPreferred: Bool,
        isRunning: Bool
    ) -> (text: String, color: NSColor, showLiveDot: Bool) {
        if isPreferred && rule.isEnabled {
            return ("当前默认 · 运行中", NSColor(srgbRed: 0.08, green: 0.56, blue: 0.22, alpha: 1), true)
        } else if isRunning && rule.isEnabled {
            return ("运行中", DesignTokens.label2, true)
        } else if isRunning {
            return ("运行中 · 已停用", DesignTokens.label3, false)
        } else if appURL != nil {
            return (rule.isBuiltIn ? "已安装" : "已安装 · 自定义", DesignTokens.label2, false)
        } else {
            return ("未安装", DesignTokens.label3, false)
        }
    }

    func updateAIHostHeaderSummary(preferredHost: ActiveAgentHost?) {
        if let preferred = preferredHost {
            aiHostStatusDot?.layer?.backgroundColor = DesignTokens.statusOK.cgColor
            aiHostStatusSubtitleLabel?.stringValue = "当前默认：\(preferred.displayName)（\(preferred.mode.shortLabel)）· ⌘↩ 直推"
        } else {
            aiHostStatusDot?.layer?.backgroundColor = DesignTokens.label3.cgColor
            aiHostStatusSubtitleLabel?.stringValue = "暂无运行中的宿主 · ⌘↩ 将仅压图复制"
        }
    }

    func updateAIHostStatusesInPlace() {
        guard builtTabs.contains(.aiWorkflow) else { return }
        let aiConfig = settings.aiWorkflowConfig
        let rules = AgentHostRegistry.mergedRules(userOverrides: aiConfig.hostOverrides)
        let ruleByKey = Dictionary(
            uniqueKeysWithValues: rules.map { ($0.bundleIdentifier.lowercased(), $0) }
        )
        let preferredHost = AgentHostTracker.shared.preferredHost(pinnedBundleID: nil, settings: aiConfig)
        let preferredKey = preferredHost?.bundleIdentifier.lowercased()
        updateAIHostHeaderSummary(preferredHost: preferredHost)

        for (key, handle) in aiHostRowHandles {
            guard let latestRule = ruleByKey[key] else { continue }
            let presentation = Self.hostStatusPresentation(
                rule: latestRule,
                appURL: handle.appURL,
                isPreferred: key == preferredKey,
                isRunning: handle.isRunning
            )
            handle.statusLabel.stringValue = presentation.text
            handle.statusLabel.textColor = presentation.color
            handle.dotView.isHidden = !presentation.showLiveDot
        }
    }

    func appIcon(for appURL: URL) -> NSImage {
        let key = appURL.path
        if let cached = appIconCache[key] {
            return cached
        }
        let icon = NSWorkspace.shared.icon(forFile: key)
        icon.size = NSSize(width: 22, height: 22)
        appIconCache[key] = icon
        return icon
    }

    func cachedAppIcon(forBundleID bundleID: String?) -> NSImage? {
        guard let raw = bundleID?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else { return nil }
        let key = raw.lowercased()
        let appURL: URL?
        if let entry = appURLCache[key] {
            appURL = entry
        } else {
            let runningURL = NSWorkspace.shared.runningApplications
                .first { !$0.isTerminated && $0.bundleIdentifier?.lowercased() == key }?
                .bundleURL
            let resolved = runningURL ?? NSWorkspace.shared.urlForApplication(withBundleIdentifier: raw)
            appURLCache[key] = resolved
            appURL = resolved
        }
        guard let appURL else { return nil }
        return appIcon(for: appURL)
    }

    func refreshAISavingsAuditAsync() {
        guard builtTabs.contains(.aiWorkflow), let auditView = aiSavingsAuditView else { return }
        aiSavingsRefreshTask?.cancel()
        let period = selectedAISavingsPeriod
        let scope = selectedAISavingsScope
        aiSavingsRefreshTask = Task { @MainActor [weak self, weak auditView] in
            let snapshot = await AISavingsAuditStore.shared.loadSnapshotOffMain(for: period, scope: scope)
            guard let self,
                  let auditView,
                  !Task.isCancelled,
                  self.builtTabs.contains(.aiWorkflow),
                  self.selectedAISavingsPeriod == period,
                  self.selectedAISavingsScope == scope else { return }
            auditView.update(
                summary: snapshot.summary,
                records: snapshot.records,
                period: period,
                scope: scope
            )
        }
    }

    func confirmClearAISavingsAudit() {
        let alert = NSAlert()
        alert.messageText = "清空全部 AI 省流审计记录？"
        alert.informativeText = "将移除本机保存的历史统计与投递明细，不影响截图历史与配置。"
        alert.alertStyle = .warning
        let clearButton = alert.addButton(withTitle: "清空")
        clearButton.hasDestructiveAction = true
        alert.addButton(withTitle: "取消")
        alert.buttons.last?.keyEquivalent = "\u{1b}"
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        AISavingsAuditStore.shared.clearAll()
        refreshAISavingsAuditAsync()
    }

    func installAISavingsObserver() {
        guard aiSavingsObserver == nil else { return }
        aiSavingsObserver = NotificationCenter.default.addObserver(
            forName: AISavingsAuditStore.didChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self,
                      self.window?.isVisible == true,
                      self.activeTabIndex == Tab.aiWorkflow.rawValue,
                      self.builtTabs.contains(.aiWorkflow) else { return }
                self.refreshAISavingsAuditAsync()
            }
        }
    }

    func removeAISavingsObserver() {
        if let aiSavingsObserver {
            NotificationCenter.default.removeObserver(aiSavingsObserver)
            self.aiSavingsObserver = nil
        }
    }

    func makeScanningPlaceholderRow() -> NSView {
        let label = NSTextField(labelWithString: "正在检测本机应用…")
        label.font = DesignTokens.Font.note
        label.textColor = DesignTokens.label3
        label.translatesAutoresizingMaskIntoConstraints = false
        let wrap = NSView()
        wrap.translatesAutoresizingMaskIntoConstraints = false
        wrap.addSubview(label)
        NSLayoutConstraint.activate([
            wrap.widthAnchor.constraint(equalToConstant: Self.rowWidth),
            wrap.heightAnchor.constraint(equalToConstant: 40),
            label.leadingAnchor.constraint(equalTo: wrap.leadingAnchor),
            label.centerYAnchor.constraint(equalTo: wrap.centerYAnchor),
        ])
        return wrap
    }

    func ensureAIWorkflowPlaceholdersIfNeeded() {
        guard builtTabs.contains(.aiWorkflow) else { return }
        if let hostStack = aiHostListStack, hostStack.arrangedSubviews.isEmpty {
            hostStack.addArrangedSubview(makeScanningPlaceholderRow())
        }
        if let mcpStack = aiMCPClientListStack, mcpStack.arrangedSubviews.isEmpty {
            mcpStack.addArrangedSubview(makeScanningPlaceholderRow())
        }
    }

    func refreshAIHostListImmediatelyOrScan() {
        guard builtTabs.contains(.aiWorkflow) else { return }
        if let snapshots = lastHostSnapshots {
            renderAIHostList(using: snapshots)
        } else {
            ensureAIWorkflowPlaceholdersIfNeeded()
            startAIWorkflowAsyncScan()
        }
    }

    func startAIWorkflowAsyncScan() {
        guard builtTabs.contains(.aiWorkflow) else { return }
        refreshAISavingsAuditAsync()
        aiWorkflowScanTask?.cancel()
        aiWorkflowScanGeneration &+= 1
        let generation = aiWorkflowScanGeneration

        let rules = AgentHostRegistry.mergedRules(userOverrides: settings.aiWorkflowConfig.hostOverrides)
        var runningAppURLByKey: [String: URL] = [:]
        var runningKeys = Set<String>()
        for app in NSWorkspace.shared.runningApplications where !app.isTerminated {
            guard let rawID = app.bundleIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !rawID.isEmpty else { continue }
            let key = rawID.lowercased()
            runningKeys.insert(key)
            if let url = app.bundleURL, runningAppURLByKey[key] == nil {
                runningAppURLByKey[key] = url
            }
        }
        let cachedURLs = appURLCache
        let helperPath = Self.mcpHelperPath()

        aiWorkflowScanTask = Task.detached(priority: .userInitiated) { [weak self] in
            var newlyResolvedURLs: [String: URL?] = [:]
            var snapshots: [AIHostSnapshot] = []
            snapshots.reserveCapacity(rules.count)

            for rule in rules {
                if Task.isCancelled { return }
                let key = rule.bundleIdentifier.lowercased()
                let isRunning = runningKeys.contains(key)
                let appURL: URL?
                if let runningURL = runningAppURLByKey[key] {
                    appURL = runningURL
                } else if let cached = cachedURLs[key] {
                    appURL = cached
                } else {
                    let resolved = NSWorkspace.shared.urlForApplication(withBundleIdentifier: rule.bundleIdentifier)
                    newlyResolvedURLs[key] = resolved
                    appURL = resolved
                }
                snapshots.append(AIHostSnapshot(bundleKey: key, isRunning: isRunning, appURL: appURL))
            }

            if Task.isCancelled { return }
            let symlinkState = MCPSymlinkManager.inspectSymlink()
            let helperExists = FileManager.default.fileExists(atPath: helperPath)
            let mcpInspections = MCPSymlinkManager.inspectAllClientsOffMain()
            if Task.isCancelled { return }

            await MainActor.run { [weak self] in
                guard let self,
                      !Task.isCancelled,
                      self.aiWorkflowScanGeneration == generation,
                      self.builtTabs.contains(.aiWorkflow) else { return }
                for (key, url) in newlyResolvedURLs {
                    self.appURLCache[key] = url
                }
                self.lastHostSnapshots = snapshots
                self.lastSymlinkState = symlinkState
                self.lastMCPHelperExists = helperExists
                self.lastMCPInspections = mcpInspections
                self.renderAIHostList(using: snapshots)
                self.renderMCPHelperStatus(symlinkState: symlinkState, helperExists: helperExists)
                self.renderMCPClientList(using: mcpInspections)
            }
        }
    }

    func renderAIHostList(using snapshots: [AIHostSnapshot], animateExpandedRows: Bool = false) {
        guard builtTabs.contains(.aiWorkflow), let stack = aiHostListStack else { return }
        aiHostRowHandles.removeAll()
        stack.arrangedSubviews.forEach {
            stack.removeArrangedSubview($0)
            $0.removeFromSuperview()
        }

        let aiConfig = settings.aiWorkflowConfig
        let rules = AgentHostRegistry.mergedRules(userOverrides: aiConfig.hostOverrides)
        let preferredHost = AgentHostTracker.shared.preferredHost(pinnedBundleID: nil, settings: aiConfig)
        let preferredKey = preferredHost?.bundleIdentifier.lowercased()

        // 更新顶部实时路由摘要（唯一绿点信号：谁在线、⌘↩ 会命中谁）
        updateAIHostHeaderSummary(preferredHost: preferredHost)

        var runningAppURLByKey: [String: URL] = [:]
        var runningKeys = Set<String>()
        for app in NSWorkspace.shared.runningApplications where !app.isTerminated {
            guard let rawID = app.bundleIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !rawID.isEmpty else { continue }
            let key = rawID.lowercased()
            runningKeys.insert(key)
            if let url = app.bundleURL, runningAppURLByKey[key] == nil {
                runningAppURLByKey[key] = url
            }
        }
        let snapshotByKey = Dictionary(uniqueKeysWithValues: snapshots.map { ($0.bundleKey, $0) })

        struct ResolvedHostItem {
            let rule: AgentHostRule
            let isPreferred: Bool
            let isRunning: Bool
            let appURL: URL?
            var isInstalled: Bool { appURL != nil }
        }

        let resolved: [ResolvedHostItem] = rules.map { rule in
            let key = rule.bundleIdentifier.lowercased()
            let snap = snapshotByKey[key]
            let isRunning = runningKeys.contains(key) || (snap?.isRunning ?? false)
            let cachedURL = appURLCache[key] ?? nil
            let appURL = runningAppURLByKey[key] ?? snap?.appURL ?? cachedURL
            return ResolvedHostItem(
                rule: rule,
                isPreferred: key == preferredKey,
                isRunning: isRunning,
                appURL: appURL
            )
        }

        // 渐进披露：默认仅展示「运行中 / 已安装 / 用户自定义」，未安装内置宿主安静折叠到底部
        let primaryItems = resolved
            .filter { $0.isRunning || $0.isInstalled || !$0.rule.isBuiltIn }
            .sorted { lhs, rhs in
                if lhs.isPreferred != rhs.isPreferred { return lhs.isPreferred }
                if lhs.isRunning != rhs.isRunning { return lhs.isRunning }
                if lhs.rule.isEnabled != rhs.rule.isEnabled { return lhs.rule.isEnabled }
                return lhs.rule.displayName.localizedStandardCompare(rhs.rule.displayName) == .orderedAscending
            }
        let uninstalledItems = resolved
            .filter { !($0.isRunning || $0.isInstalled || !$0.rule.isBuiltIn) }

        let modeItems: [(String, String)] = [
            ("贴图片", AgentDeliveryMode.guiImage.rawValue),
            ("粘路径", AgentDeliveryMode.tuiFilePath.rawValue),
        ]

        if primaryItems.isEmpty && !aiShowUninstalledHosts {
            let emptyLabel = NSTextField(labelWithString: "本机尚未检测到已安装的内置宿主，可点右上角添加或展开下方列表")
            emptyLabel.font = DesignTokens.Font.note
            emptyLabel.textColor = DesignTokens.label2
            emptyLabel.translatesAutoresizingMaskIntoConstraints = false
            let emptyWrap = NSView()
            emptyWrap.translatesAutoresizingMaskIntoConstraints = false
            emptyWrap.addSubview(emptyLabel)
            NSLayoutConstraint.activate([
                emptyWrap.widthAnchor.constraint(equalToConstant: Self.rowWidth),
                emptyWrap.heightAnchor.constraint(equalToConstant: 40),
                emptyLabel.leadingAnchor.constraint(equalTo: emptyWrap.leadingAnchor),
                emptyLabel.centerYAnchor.constraint(equalTo: emptyWrap.centerYAnchor),
            ])
            stack.addArrangedSubview(emptyWrap)
        } else {
            for (idx, item) in primaryItems.enumerated() {
                if idx > 0 {
                    stack.addArrangedSubview(makeCardHairline())
                }
                stack.addArrangedSubview(makeHostRow(
                    rule: item.rule,
                    appURL: item.appURL,
                    isPreferred: item.isPreferred,
                    isRunning: item.isRunning,
                    modeItems: modeItems
                ))
            }
        }

        if !uninstalledItems.isEmpty {
            if !stack.arrangedSubviews.isEmpty {
                stack.addArrangedSubview(makeCardHairline())
            }
            let disclosure = SettingsHostDisclosureRow(
                title: "未安装的内置宿主",
                count: uninstalledItems.count,
                expanded: aiShowUninstalledHosts,
                width: Self.rowWidth
            ) { [weak self] in
                guard let self else { return }
                self.aiShowUninstalledHosts.toggle()
                if let latestSnapshots = self.lastHostSnapshots {
                    self.renderAIHostList(using: latestSnapshots, animateExpandedRows: self.aiShowUninstalledHosts)
                } else {
                    self.startAIWorkflowAsyncScan()
                }
            }
            stack.addArrangedSubview(disclosure)

            if aiShowUninstalledHosts {
                var revealedViews: [NSView] = []
                for item in uninstalledItems {
                    let hair = makeCardHairline()
                    let row = makeHostRow(
                        rule: item.rule,
                        appURL: item.appURL,
                        isPreferred: item.isPreferred,
                        isRunning: item.isRunning,
                        modeItems: modeItems
                    )
                    stack.addArrangedSubview(hair)
                    stack.addArrangedSubview(row)
                    revealedViews.append(hair)
                    revealedViews.append(row)
                }
                if animateExpandedRows, !DesignTokens.Motion.reduceMotion {
                    for view in revealedViews {
                        view.wantsLayer = true
                        guard let layer = view.layer else { continue }
                        let fade = CABasicAnimation(keyPath: "opacity")
                        fade.fromValue = Float(0)
                        fade.toValue = Float(1)
                        fade.duration = 0.18
                        fade.timingFunction = DesignTokens.Motion.easeOutStrong
                        let slide = CABasicAnimation(keyPath: "transform.translation.y")
                        slide.fromValue = CGFloat(4)
                        slide.toValue = CGFloat(0)
                        slide.duration = 0.18
                        slide.timingFunction = DesignTokens.Motion.easeOutStrong
                        layer.add(fade, forKey: "disclosure.fade")
                        layer.add(slide, forKey: "disclosure.slide")
                    }
                }
            }
        }
    }

    func makeHostRow(
        rule: AgentHostRule,
        appURL: URL?,
        isPreferred: Bool,
        isRunning: Bool,
        modeItems: [(String, String)]
    ) -> NSView {
        // 左侧统一 24×24 图标槽：已安装取真实 macOS 应用图标，未安装用安静灰底线图标
        let iconSlot = NSView()
        iconSlot.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            iconSlot.widthAnchor.constraint(equalToConstant: 24),
            iconSlot.heightAnchor.constraint(equalToConstant: 24),
        ])
        if let appURL {
            let icon = appIcon(for: appURL)
            let iv = NSImageView(image: icon)
            iv.imageScaling = .scaleProportionallyUpOrDown
            iv.translatesAutoresizingMaskIntoConstraints = false
            iconSlot.addSubview(iv)
            NSLayoutConstraint.activate([
                iv.centerXAnchor.constraint(equalTo: iconSlot.centerXAnchor),
                iv.centerYAnchor.constraint(equalTo: iconSlot.centerYAnchor),
                iv.widthAnchor.constraint(equalToConstant: 22),
                iv.heightAnchor.constraint(equalToConstant: 22),
            ])
        } else {
            iconSlot.wantsLayer = true
            iconSlot.layer?.cornerRadius = 6
            iconSlot.layer?.cornerCurve = .continuous
            iconSlot.layer?.backgroundColor = DesignTokens.fill.cgColor
            let symbolName = rule.mode == .tuiFilePath ? "terminal" : "macwindow"
            let iv = NSImageView()
            iv.image = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: 11, weight: .medium))
            iv.contentTintColor = DesignTokens.label3
            iv.translatesAutoresizingMaskIntoConstraints = false
            iconSlot.addSubview(iv)
            NSLayoutConstraint.activate([
                iv.centerXAnchor.constraint(equalTo: iconSlot.centerXAnchor),
                iv.centerYAnchor.constraint(equalTo: iconSlot.centerYAnchor),
            ])
        }

        let nameLabel = NSTextField(labelWithString: rule.displayName)
        nameLabel.font = DesignTokens.Font.body
        nameLabel.textColor = (appURL != nil || isRunning || !rule.isBuiltIn) ? DesignTokens.label1 : DesignTokens.label2
        nameLabel.lineBreakMode = .byTruncatingTail
        nameLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let presentation = Self.hostStatusPresentation(
            rule: rule,
            appURL: appURL,
            isPreferred: isPreferred,
            isRunning: isRunning
        )

        let dot = Self.makeLiveStatusDot(color: DesignTokens.statusOK)
        dot.isHidden = !presentation.showLiveDot

        let statusLabel = NSTextField(labelWithString: presentation.text)
        statusLabel.font = DesignTokens.Font.note
        statusLabel.textColor = presentation.color
        statusLabel.lineBreakMode = .byTruncatingTail
        statusLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let statusView = NSStackView(views: [dot, statusLabel])
        statusView.orientation = .horizontal
        statusView.alignment = .centerY
        statusView.spacing = 5
        statusView.detachesHiddenViews = true

        aiHostRowHandles[rule.bundleIdentifier.lowercased()] = AIHostRowHandles(
            bundleKey: rule.bundleIdentifier.lowercased(),
            rule: rule,
            appURL: appURL,
            isRunning: isRunning,
            dotView: dot,
            statusLabel: statusLabel
        )

        let infoCol = NSStackView(views: [nameLabel, statusView])
        infoCol.orientation = .vertical
        infoCol.alignment = .leading
        infoCol.spacing = 1
        infoCol.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let modePopup = GlassPopUpButton()
        modePopup.widthAnchor.constraint(equalToConstant: 80).isActive = true
        modePopup.configure(items: modeItems, selectedRawValue: rule.mode.rawValue)
        modePopup.onSelect = { [weak self] raw in
            guard let self, let mode = AgentDeliveryMode(rawValue: raw) else { return }
            let latest = AgentHostRegistry.rule(
                for: rule.bundleIdentifier,
                rules: AgentHostRegistry.mergedRules(userOverrides: self.settings.aiWorkflowConfig.hostOverrides)
            ) ?? rule
            self.upsertHostOverride(rule: latest, mode: mode, isEnabled: latest.isEnabled, reloadList: false)
            Log.event(.app, "settings.ai.hostMode", ["bundleID": rule.bundleIdentifier, "mode": mode.rawValue])
        }

        let enableSwitch = GlassSwitch()
        enableSwitch.setOn(rule.isEnabled, animated: false)
        enableSwitch.identifier = NSUserInterfaceItemIdentifier(rule.bundleIdentifier)
        enableSwitch.target = self
        enableSwitch.action = #selector(aiHostSwitchToggled(_:))

        var trailing: [NSView] = [modePopup, enableSwitch]
        if !rule.isBuiltIn {
            let removeBtn = GlassMiniButton(title: "移除")
            removeBtn.identifier = NSUserInterfaceItemIdentifier(rule.bundleIdentifier)
            removeBtn.target = self
            removeBtn.action = #selector(aiHostRemoveClicked(_:))
            trailing.append(removeBtn)
        }
        for v in trailing {
            v.setContentCompressionResistancePriority(.required, for: .horizontal)
        }

        let row = NSStackView(views: [iconSlot, infoCol, makeHorizontalSpacer()] + trailing)
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 10
        row.toolTip = "\(rule.displayName) · \(rule.bundleIdentifier)"
        row.translatesAutoresizingMaskIntoConstraints = false
        row.widthAnchor.constraint(equalToConstant: Self.rowWidth).isActive = true
        row.heightAnchor.constraint(equalToConstant: 44).isActive = true
        return row
    }

    @objc func copyClaudeMCPCommandClicked() {
        let path = (try? MCPSymlinkManager.ensureStableSymlink()) ?? Self.mcpHelperPath()
        let cmd = MCPClientConfigurator.claudeCLIAddCommand(commandPath: path)
        if ClipboardWriter.writeText(cmd) {
            showMCPFeedback("已复制稳定入口命令到剪贴板")
            startAIWorkflowAsyncScan()
            Log.event(.app, "settings.ai.copyMCPClaude")
        }
    }

    @objc func copyGenericMCPJSONClicked() {
        let path = (try? MCPSymlinkManager.ensureStableSymlink()) ?? Self.mcpHelperPath()
        let jsonString = MCPClientConfigurator.genericJSONSnippet(commandPath: path)
        if ClipboardWriter.writeText(jsonString) {
            showMCPFeedback("已复制稳定入口 JSON 到剪贴板")
            startAIWorkflowAsyncScan()
            Log.event(.app, "settings.ai.copyMCPJSON")
        }
    }

    func showMCPFeedback(_ message: String) {
        aiMCPCopyFeedbackGeneration += 1
        let generation = aiMCPCopyFeedbackGeneration
        aiMCPCopyHintLabel?.stringValue = message
        aiMCPCopyHintLabel?.textColor = NSColor(srgbRed: 0.08, green: 0.56, blue: 0.22, alpha: 1)
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { [weak self] in
            guard let self, self.aiMCPCopyFeedbackGeneration == generation else { return }
            self.aiMCPCopyHintLabel?.stringValue = Self.defaultMCPCopyHint
            self.aiMCPCopyHintLabel?.textColor = DesignTokens.label2
        }
    }

    func renderMCPHelperStatus(symlinkState: MCPSymlinkState, helperExists: Bool) {
        guard builtTabs.contains(.aiWorkflow) else { return }
        let bundleHelperPath = Self.mcpHelperPath()
        let mcpEnabled = settings.aiWorkflowConfig.mcpEnabled
        let serverRunning = MCPBridgeServer.shared.isRunning

        switch symlinkState {
        case .linked(let symlinkPath, let targetPath, let targetExists, let isDev):
            if targetExists {
                let targetDisplay = isDev
                    ? "开发构建"
                    : MCPSymlinkManager.compactTargetDisplay(for: targetPath)
                aiMCPPathSubtitleLabel?.stringValue = "~/.local/bin/snapcut-mcp → \(targetDisplay)"
                aiMCPPathSubtitleLabel?.textColor = DesignTokens.label2
            } else {
                aiMCPPathSubtitleLabel?.stringValue = "~/.local/bin/snapcut-mcp（指向已失效，点一键修复自动恢复）"
                aiMCPPathSubtitleLabel?.textColor = NSColor(srgbRed: 0.72, green: 0.40, blue: 0.0, alpha: 1)
            }
            aiMCPPathRow?.toolTip = """
                稳定入口：\(symlinkPath)
                当前指向：\(targetPath)
                当前 Bundle Helper：\(bundleHelperPath)
                所有客户端统一配置稳定入口，切换开发/正式版无需修改客户端配置。
                """
        case .missing(let symlinkPath):
            aiMCPPathSubtitleLabel?.stringValue = "~/.local/bin/snapcut-mcp（首次一键接入时自动创建）"
            aiMCPPathSubtitleLabel?.textColor = DesignTokens.label2
            aiMCPPathRow?.toolTip = """
                稳定入口：\(symlinkPath)
                当前 Bundle Helper：\(bundleHelperPath)
                点击下方任意客户端「一键接入」或复制命令/JSON 时，将自动创建软链指向当前 Snapcut Helper。
                """
        case .occupiedByRegularFile(let symlinkPath):
            aiMCPPathSubtitleLabel?.stringValue = "~/.local/bin/snapcut-mcp 已被普通文件占用"
            aiMCPPathSubtitleLabel?.textColor = NSColor(srgbRed: 0.72, green: 0.40, blue: 0.0, alpha: 1)
            aiMCPPathRow?.toolTip = """
                稳定入口路径 \(symlinkPath) 当前是普通文件，Snapcut 已跳过防覆盖；请手动移走后再点「一键接入」。
                当前 Bundle Helper：\(bundleHelperPath)
                """
        }

        if !helperExists {
            aiMCPStatusDot?.layer?.backgroundColor = DesignTokens.statusWarn.cgColor
            aiMCPStatusBadgeLabel?.stringValue = "待构建 Helper"
            aiMCPStatusBadgeLabel?.textColor = NSColor(srgbRed: 0.72, green: 0.40, blue: 0.0, alpha: 1)
            aiMCPStatusPill?.layer?.backgroundColor = DesignTokens.statusWarn.withAlphaComponent(0.15).cgColor
        } else if mcpEnabled && serverRunning {
            aiMCPStatusDot?.layer?.backgroundColor = DesignTokens.statusOK.cgColor
            aiMCPStatusBadgeLabel?.stringValue = "运行中（本机只读）"
            aiMCPStatusBadgeLabel?.textColor = NSColor(srgbRed: 0.08, green: 0.56, blue: 0.22, alpha: 1)
            aiMCPStatusPill?.layer?.backgroundColor = DesignTokens.statusOK.withAlphaComponent(0.14).cgColor
        } else if mcpEnabled {
            aiMCPStatusDot?.layer?.backgroundColor = DesignTokens.accent.cgColor
            aiMCPStatusBadgeLabel?.stringValue = "已就绪（Socket 待启）"
            aiMCPStatusBadgeLabel?.textColor = DesignTokens.accent
            aiMCPStatusPill?.layer?.backgroundColor = DesignTokens.accent.withAlphaComponent(0.14).cgColor
        } else {
            aiMCPStatusDot?.layer?.backgroundColor = DesignTokens.label3.cgColor
            aiMCPStatusBadgeLabel?.stringValue = "已就绪（未开启）"
            aiMCPStatusBadgeLabel?.textColor = DesignTokens.label2
            aiMCPStatusPill?.layer?.backgroundColor = DesignTokens.fill.cgColor
        }
    }

    static func mcpClientSortRank(_ status: MCPClientConfigStatus) -> Int {
        switch status {
        case .drifted, .malformed:
            return 0
        case .configured:
            return 1
        case .notConfigured:
            return 2
        }
    }

    func renderMCPClientList(using inspections: [MCPClientInspection], animateExpandedRows: Bool = false) {
        guard builtTabs.contains(.aiWorkflow), let stack = aiMCPClientListStack else { return }
        stack.arrangedSubviews.forEach {
            stack.removeArrangedSubview($0)
            $0.removeFromSuperview()
        }

        let sortRule: (MCPClientInspection, MCPClientInspection) -> Bool = { lhs, rhs in
            let lRank = Self.mcpClientSortRank(lhs.status)
            let rRank = Self.mcpClientSortRank(rhs.status)
            if lRank != rRank { return lRank < rRank }
            return lhs.client.displayName.localizedStandardCompare(rhs.client.displayName) == .orderedAscending
        }

        let detectedItems = inspections.filter(\.isDetected).sorted(by: sortRule)
        let undetectedItems = inspections.filter { !$0.isDetected }.sorted(by: sortRule)

        if detectedItems.isEmpty && !aiShowUndetectedMCPClients {
            let emptyLabel = NSTextField(labelWithString: "本机尚未检测到常见客户端，可展开下方列表或复制上方 JSON 手动接入")
            emptyLabel.font = DesignTokens.Font.note
            emptyLabel.textColor = DesignTokens.label2
            emptyLabel.translatesAutoresizingMaskIntoConstraints = false
            let emptyWrap = NSView()
            emptyWrap.translatesAutoresizingMaskIntoConstraints = false
            emptyWrap.addSubview(emptyLabel)
            NSLayoutConstraint.activate([
                emptyWrap.widthAnchor.constraint(equalToConstant: Self.rowWidth),
                emptyWrap.heightAnchor.constraint(equalToConstant: 40),
                emptyLabel.leadingAnchor.constraint(equalTo: emptyWrap.leadingAnchor),
                emptyLabel.centerYAnchor.constraint(equalTo: emptyWrap.centerYAnchor),
            ])
            stack.addArrangedSubview(emptyWrap)
        } else {
            for (idx, item) in detectedItems.enumerated() {
                if idx > 0 {
                    stack.addArrangedSubview(makeCardHairline())
                }
                stack.addArrangedSubview(makeMCPClientRow(item))
            }
        }

        if !undetectedItems.isEmpty {
            if !stack.arrangedSubviews.isEmpty {
                stack.addArrangedSubview(makeCardHairline())
            }
            let disclosure = SettingsHostDisclosureRow(
                title: "未检测到的客户端",
                count: undetectedItems.count,
                expanded: aiShowUndetectedMCPClients,
                width: Self.rowWidth
            ) { [weak self] in
                guard let self else { return }
                self.aiShowUndetectedMCPClients.toggle()
                if let latestInspections = self.lastMCPInspections {
                    self.renderMCPClientList(using: latestInspections, animateExpandedRows: self.aiShowUndetectedMCPClients)
                } else {
                    self.startAIWorkflowAsyncScan()
                }
            }
            stack.addArrangedSubview(disclosure)

            if aiShowUndetectedMCPClients {
                var revealedViews: [NSView] = []
                for item in undetectedItems {
                    let hair = makeCardHairline()
                    let row = makeMCPClientRow(item)
                    stack.addArrangedSubview(hair)
                    stack.addArrangedSubview(row)
                    revealedViews.append(hair)
                    revealedViews.append(row)
                }
                if animateExpandedRows, !DesignTokens.Motion.reduceMotion {
                    for view in revealedViews {
                        view.wantsLayer = true
                        guard let layer = view.layer else { continue }
                        let fade = CABasicAnimation(keyPath: "opacity")
                        fade.fromValue = Float(0)
                        fade.toValue = Float(1)
                        fade.duration = 0.18
                        fade.timingFunction = DesignTokens.Motion.easeOutStrong
                        let slide = CABasicAnimation(keyPath: "transform.translation.y")
                        slide.fromValue = CGFloat(4)
                        slide.toValue = CGFloat(0)
                        slide.duration = 0.18
                        slide.timingFunction = DesignTokens.Motion.easeOutStrong
                        layer.add(fade, forKey: "disclosure.fade")
                        layer.add(slide, forKey: "disclosure.slide")
                    }
                }
            }
        }
    }

    func makeMCPClientRow(_ item: MCPClientInspection) -> NSView {
        let iconSlot = NSView()
        iconSlot.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            iconSlot.widthAnchor.constraint(equalToConstant: 24),
            iconSlot.heightAnchor.constraint(equalToConstant: 24),
        ])
        if let appURL = item.appURL {
            let icon = appIcon(for: appURL)
            let iv = NSImageView(image: icon)
            iv.imageScaling = .scaleProportionallyUpOrDown
            iv.translatesAutoresizingMaskIntoConstraints = false
            iconSlot.addSubview(iv)
            NSLayoutConstraint.activate([
                iv.centerXAnchor.constraint(equalTo: iconSlot.centerXAnchor),
                iv.centerYAnchor.constraint(equalTo: iconSlot.centerYAnchor),
                iv.widthAnchor.constraint(equalToConstant: 22),
                iv.heightAnchor.constraint(equalToConstant: 22),
            ])
        } else if let brandBadge = Self.makeMCPClientBrandBadge(for: item.client) {
            brandBadge.translatesAutoresizingMaskIntoConstraints = false
            iconSlot.addSubview(brandBadge)
            NSLayoutConstraint.activate([
                brandBadge.centerXAnchor.constraint(equalTo: iconSlot.centerXAnchor),
                brandBadge.centerYAnchor.constraint(equalTo: iconSlot.centerYAnchor),
                brandBadge.widthAnchor.constraint(equalToConstant: 22),
                brandBadge.heightAnchor.constraint(equalToConstant: 22),
            ])
        } else {
            iconSlot.wantsLayer = true
            iconSlot.layer?.cornerRadius = 6
            iconSlot.layer?.cornerCurve = .continuous
            iconSlot.layer?.backgroundColor = DesignTokens.fill.cgColor
            let iv = NSImageView()
            iv.image = NSImage(systemSymbolName: "terminal", accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: 11, weight: .medium))
            iv.contentTintColor = DesignTokens.label3
            iv.translatesAutoresizingMaskIntoConstraints = false
            iconSlot.addSubview(iv)
            NSLayoutConstraint.activate([
                iv.centerXAnchor.constraint(equalTo: iconSlot.centerXAnchor),
                iv.centerYAnchor.constraint(equalTo: iconSlot.centerYAnchor),
            ])
        }

        let nameLabel = NSTextField(labelWithString: item.client.displayName)
        nameLabel.font = DesignTokens.Font.body
        nameLabel.textColor = item.isDetected ? DesignTokens.label1 : DesignTokens.label2
        nameLabel.lineBreakMode = .byTruncatingTail
        nameLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let dot: NSView
        let statusText: String
        let statusColor: NSColor
        let showDot: Bool
        let actionBtn: GlassMiniButton

        let rowTooltip: String
        switch item.status {
        case .drifted(let currentCommand, let reason):
            dot = Self.makeLiveStatusDot(color: DesignTokens.statusWarn)
            showDot = true
            statusText = "路径已漂移 · \(reason)"
            statusColor = NSColor(srgbRed: 0.72, green: 0.40, blue: 0.0, alpha: 1)
            rowTooltip = "\(item.client.displayName)\n配置文件：\(item.configURL.path)\n当前路径：\(currentCommand)"
            actionBtn = GlassMiniButton(title: "一键修复")
            actionBtn.identifier = NSUserInterfaceItemIdentifier(item.client.id)
            actionBtn.target = self
            actionBtn.action = #selector(repairMCPClientClicked(_:))
        case .configured(let command):
            dot = Self.makeLiveStatusDot(color: DesignTokens.statusOK)
            showDot = true
            statusText = "已接入 · \(item.client.displayConfigPath)"
            statusColor = NSColor(srgbRed: 0.08, green: 0.56, blue: 0.22, alpha: 1)
            rowTooltip = "\(item.client.displayName)\n配置文件：\(item.configURL.path)\n当前入口：\(command)"
            actionBtn = GlassMiniButton(title: "移除")
            actionBtn.identifier = NSUserInterfaceItemIdentifier(item.client.id)
            actionBtn.target = self
            actionBtn.action = #selector(removeMCPClientClicked(_:))
        case .notConfigured:
            dot = Self.makeLiveStatusDot(color: DesignTokens.label3)
            showDot = false
            statusText = item.client.displayConfigPath
            statusColor = DesignTokens.label2
            rowTooltip = "\(item.client.displayName)\n配置文件：\(item.configURL.path)"
            actionBtn = GlassMiniButton(title: "一键接入")
            actionBtn.identifier = NSUserInterfaceItemIdentifier(item.client.id)
            actionBtn.target = self
            actionBtn.action = #selector(installMCPClientClicked(_:))
        case .malformed(let reason):
            dot = Self.makeLiveStatusDot(color: DesignTokens.statusError)
            showDot = true
            statusText = "配置文件 JSON 异常，已跳过防覆盖"
            statusColor = DesignTokens.statusError
            rowTooltip = "\(item.client.displayName)\n配置文件：\(item.configURL.path)\n异常详情：\(reason)"
            actionBtn = GlassMiniButton(title: "需手动修正")
            actionBtn.isEnabled = false
            actionBtn.alphaValue = 0.55
            actionBtn.toolTip = reason
        }
        dot.isHidden = !showDot

        let statusLabel = NSTextField(labelWithString: statusText)
        statusLabel.font = DesignTokens.Font.note
        statusLabel.textColor = statusColor
        statusLabel.lineBreakMode = .byTruncatingTail
        statusLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let statusView = NSStackView(views: [dot, statusLabel])
        statusView.orientation = .horizontal
        statusView.alignment = .centerY
        statusView.spacing = 5
        statusView.detachesHiddenViews = true

        let infoCol = NSStackView(views: [nameLabel, statusView])
        infoCol.orientation = .vertical
        infoCol.alignment = .leading
        infoCol.spacing = 1
        infoCol.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        actionBtn.setContentCompressionResistancePriority(.required, for: .horizontal)

        let row = NSStackView(views: [iconSlot, infoCol, makeHorizontalSpacer(), actionBtn])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 10
        row.toolTip = rowTooltip
        row.translatesAutoresizingMaskIntoConstraints = false
        row.widthAnchor.constraint(equalToConstant: Self.rowWidth).isActive = true
        row.heightAnchor.constraint(equalToConstant: 44).isActive = true
        return row
    }

    /// 为无 `.app` 包的 CLI/TUI 客户端绘制与原生 macOS 图标同框的 22×22 浅白超椭圆矢量徽标
    static func makeMCPClientBrandBadge(for client: MCPClientKind) -> NSView? {
        switch client {
        case .claudeCode:
            return makeWhiteSquircleBadge(image: drawClaudeSparkImage(side: 22))
        case .piAgent:
            return makeWhiteSquircleBadge(image: drawPiGlyphImage(side: 22))
        case .codex, .cursor, .antigravity, .windsurf:
            return nil
        }
    }

    static func makeWhiteSquircleBadge(image: NSImage) -> NSView {
        let badge = NSView()
        badge.wantsLayer = true
        badge.layer?.cornerRadius = 5.5
        badge.layer?.cornerCurve = .continuous
        badge.layer?.backgroundColor = NSColor.white.cgColor
        badge.layer?.borderWidth = 0.5
        badge.layer?.borderColor = NSColor.black.withAlphaComponent(0.10).cgColor
        badge.layer?.shadowColor = NSColor.black.cgColor
        badge.layer?.shadowOpacity = 0.06
        badge.layer?.shadowRadius = 1.5
        badge.layer?.shadowOffset = CGSize(width: 0, height: -0.5)

        let iv = NSImageView(image: image)
        iv.imageScaling = .scaleProportionallyUpOrDown
        iv.translatesAutoresizingMaskIntoConstraints = false
        badge.addSubview(iv)
        NSLayoutConstraint.activate([
            iv.leadingAnchor.constraint(equalTo: badge.leadingAnchor),
            iv.trailingAnchor.constraint(equalTo: badge.trailingAnchor),
            iv.topAnchor.constraint(equalTo: badge.topAnchor),
            iv.bottomAnchor.constraint(equalTo: badge.bottomAnchor),
        ])
        return badge
    }

    /// Claude Code 标志性暖橘 10 瓣错落星芒（CoreGraphics 矢量渲染，Retina 2x 锐利清晰）
    static func drawClaudeSparkImage(side: CGFloat) -> NSImage {
        let img = NSImage(size: NSSize(width: side, height: side), flipped: false) { rect in
            guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
            let center = CGPoint(x: rect.midX, y: rect.midY)
            let terracotta = NSColor(srgbRed: 0.851, green: 0.467, blue: 0.341, alpha: 1.0) // #D97757
            ctx.setStrokeColor(terracotta.cgColor)
            ctx.setFillColor(terracotta.cgColor)
            ctx.setLineCap(.round)

            // 10 条略带有机错落长度的放射星芒（模拟 Anthropic Spark 几何韵律）
            let rays: [(deg: CGFloat, outer: CGFloat, width: CGFloat)] = [
                (12, 6.2, 1.55),
                (48, 5.2, 1.35),
                (82, 6.3, 1.55),
                (118, 5.1, 1.35),
                (154, 6.1, 1.50),
                (192, 6.2, 1.55),
                (228, 5.2, 1.35),
                (262, 6.3, 1.55),
                (298, 5.1, 1.35),
                (334, 6.1, 1.50),
            ]
            for ray in rays {
                let rad = ray.deg * .pi / 180
                let end = CGPoint(
                    x: center.x + cos(rad) * ray.outer,
                    y: center.y + sin(rad) * ray.outer
                )
                ctx.setLineWidth(ray.width)
                ctx.beginPath()
                ctx.move(to: center)
                ctx.addLine(to: end)
                ctx.strokePath()
            }
            ctx.fillEllipse(in: CGRect(x: center.x - 1.7, y: center.y - 1.7, width: 3.4, height: 3.4))
            return true
        }
        img.isTemplate = false
        return img
    }

    /// Pi Agent 几何 `π` 标志（深墨几何笔划，视觉重量与 Codex/Antigravity 齐平）
    static func drawPiGlyphImage(side: CGFloat) -> NSImage {
        let img = NSImage(size: NSSize(width: side, height: side), flipped: true) { rect in
            guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
            let ink = NSColor(srgbRed: 0.11, green: 0.11, blue: 0.125, alpha: 1.0)
            ctx.setStrokeColor(ink.cgColor)
            ctx.setLineWidth(1.9)
            ctx.setLineCap(.round)
            ctx.setLineJoin(.round)

            let s = rect.width
            // 顶部横梁（略带左端轻弧收口，耐看不呆板）
            ctx.beginPath()
            ctx.move(to: CGPoint(x: s * 0.23, y: s * 0.34))
            ctx.addQuadCurve(
                to: CGPoint(x: s * 0.31, y: s * 0.29),
                control: CGPoint(x: s * 0.25, y: s * 0.29)
            )
            ctx.addLine(to: CGPoint(x: s * 0.77, y: s * 0.29))
            ctx.strokePath()

            // 左腿（微外展落地）
            ctx.beginPath()
            ctx.move(to: CGPoint(x: s * 0.40, y: s * 0.30))
            ctx.addQuadCurve(
                to: CGPoint(x: s * 0.34, y: s * 0.72),
                control: CGPoint(x: s * 0.39, y: s * 0.56)
            )
            ctx.strokePath()

            // 右腿（垂直落底后轻勾收尾）
            ctx.beginPath()
            ctx.move(to: CGPoint(x: s * 0.61, y: s * 0.30))
            ctx.addLine(to: CGPoint(x: s * 0.61, y: s * 0.65))
            ctx.addQuadCurve(
                to: CGPoint(x: s * 0.72, y: s * 0.71),
                control: CGPoint(x: s * 0.61, y: s * 0.73)
            )
            ctx.strokePath()
            return true
        }
        img.isTemplate = false
        return img
    }

    func mcpClient(for sender: NSButton) -> MCPClientKind? {
        guard let id = sender.identifier?.rawValue else { return nil }
        return MCPClientKind.allCases.first { $0.id == id }
    }

    @objc func installMCPClientClicked(_ sender: NSButton) {
        performInstallOrRepairMCPClient(sender, isRepair: false)
    }

    @objc func repairMCPClientClicked(_ sender: NSButton) {
        performInstallOrRepairMCPClient(sender, isRepair: true)
    }

    func performInstallOrRepairMCPClient(_ sender: NSButton, isRepair: Bool) {
        guard let client = mcpClient(for: sender) else { return }
        do {
            _ = try MCPSymlinkManager.installOrRepair(client: client)
            startAIWorkflowAsyncScan()
            let msg = isRepair
                ? "已修复 \(client.displayName) 稳定入口"
                : "已接入 \(client.displayName)（含 MCP 触发引导 Skill，重启后生效）"
            showMCPFeedback(msg)
            CaptureToast.show(message: msg, status: .ok)
        } catch {
            startAIWorkflowAsyncScan()
            CaptureToast.show(message: error.localizedDescription, status: .warn)
        }
    }

    @objc func removeMCPClientClicked(_ sender: NSButton) {
        guard let client = mcpClient(for: sender) else { return }
        do {
            try MCPSymlinkManager.remove(client: client)
            startAIWorkflowAsyncScan()
            let msg = "已从 \(client.displayName) 移除 Snapcut MCP"
            showMCPFeedback(msg)
            CaptureToast.show(message: msg, status: .ok)
        } catch {
            startAIWorkflowAsyncScan()
            CaptureToast.show(message: error.localizedDescription, status: .warn)
        }
    }

    func refreshAIWorkflowUI(forceAsyncScan: Bool = true) {
        guard builtTabs.contains(.aiWorkflow) else { return }
        let cfg = settings.aiWorkflowConfig
        if let tierIndex = AIImageQualityTier.allCases.firstIndex(of: cfg.defaultTier) {
            aiDefaultTierSegment?.setSelectedIndex(tierIndex, animated: false)
        }
        aiDefaultTierSubtitleLabel?.stringValue = Self.aiTierSubtitle(for: cfg.defaultTier)
        aiOptimizeClipboardAndDragSwitch?.setOn(cfg.optimizeClipboardAndDrag, animated: false)
        aiShowToolbarButtonSwitch?.setOn(cfg.showToolbarButton, animated: false)
        aiAutoPasteSwitch?.setOn(cfg.autoPasteAfterActivate, animated: false)
        aiPreserveClipboardSwitch?.setOn(cfg.preserveClipboardAfterAutoPaste, animated: false)

        if let frameIndex = AIWorkflowSettings.validStoryboardFrameCounts.firstIndex(of: cfg.storyboardDefaultFrameCount) {
            aiStoryboardFrameSegment?.setSelectedIndex(frameIndex, animated: false)
        } else if let defaultIndex = AIWorkflowSettings.validStoryboardFrameCounts.firstIndex(of: 6) {
            aiStoryboardFrameSegment?.setSelectedIndex(defaultIndex, animated: false)
        }
        aiStoryboardClickMarkerSwitch?.setOn(cfg.storyboardShowClickMarker, animated: false)
        aiStoryboardTimelineSwitch?.setOn(cfg.storyboardIncludeTimelineInTUI, animated: false)
        aiMCPEnabledSwitch?.setOn(cfg.mcpEnabled, animated: false)

        let preferredHost = AgentHostTracker.shared.preferredHost(pinnedBundleID: nil, settings: cfg)
        updateAIHostHeaderSummary(preferredHost: preferredHost)

        if let lastSymlinkState, let lastMCPHelperExists {
            renderMCPHelperStatus(symlinkState: lastSymlinkState, helperExists: lastMCPHelperExists)
        }
        if forceAsyncScan || lastHostSnapshots == nil || lastMCPInspections == nil {
            ensureAIWorkflowPlaceholdersIfNeeded()
            startAIWorkflowAsyncScan()
        } else {
            refreshAISavingsAuditAsync()
            if let snapshots = lastHostSnapshots {
                renderAIHostList(using: snapshots)
            }
            if let inspections = lastMCPInspections {
                renderMCPClientList(using: inspections)
            }
        }
    }

}
