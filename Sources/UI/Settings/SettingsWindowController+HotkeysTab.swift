import AppKit
import Carbon.HIToolbox
import UniformTypeIdentifiers

@MainActor
extension SettingsWindowController {
    // MARK: - 4. 快捷键 Tab

    static let editorHotkeyRows: [(key: String, label: String)] = [
        ("undo", "撤销"),
        ("redo", "重做"),
        ("save", "保存"),
        ("done", "复制完成"),
        ("sendToAI", "发给 AI"),
        ("cancel", "取消截图"),
        ("ocr", "文字识别"),
        ("pin", "贴图"),
        ("toggleVisibility", "隐藏贴图"),
        ("scroll", "滚动截图"),
        ("record", "录制视频"),
        ("recordGIF", "录制 GIF"),
    ]

    static let spotlightHotkeyRows: [(key: String, label: String)] = [
        ("copyImage", "复制原图"),
        ("reopenEdit", "重新编辑"),
        ("pin", "贴图"),
        ("copyOCR", "复制文字"),
    ]

    func buildHotkeyPane() {
        let resetButton = GlassMiniButton(title: "恢复默认")
        resetButton.target = self
        resetButton.action = #selector(resetHotkeyDefaults)

        let header = makePageHeader(
            title: "快捷键",
            subtitle: "点击录制框后按下新组合，按 Esc 取消",
            trailing: resetButton
        )

        // 冲突/非法提示条（胶囊样式）
        let hintBanner = NSView()
        hintBanner.wantsLayer = true
        hintBanner.layer?.backgroundColor = DesignTokens.statusError.withAlphaComponent(0.10).cgColor
        hintBanner.layer?.cornerRadius = 8
        hintBanner.layer?.cornerCurve = .continuous
        hintBanner.layer?.borderWidth = 0.5
        hintBanner.layer?.borderColor = DesignTokens.statusError.withAlphaComponent(0.28).cgColor
        hintBanner.translatesAutoresizingMaskIntoConstraints = false
        hintBanner.widthAnchor.constraint(equalToConstant: Self.cardWidth).isActive = true
        hintBanner.isHidden = true

        let warnIcon = NSImageView()
        warnIcon.image = NSImage(systemSymbolName: "exclamationmark.triangle.fill", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 11.5, weight: .semibold))
        warnIcon.contentTintColor = DesignTokens.statusError
        warnIcon.translatesAutoresizingMaskIntoConstraints = false

        hotkeyHintLabel = NSTextField(labelWithString: "")
        hotkeyHintLabel.font = DesignTokens.Font.note
        hotkeyHintLabel.textColor = DesignTokens.statusError
        hotkeyHintLabel.lineBreakMode = .byWordWrapping
        hotkeyHintLabel.translatesAutoresizingMaskIntoConstraints = false

        hintBanner.addSubview(warnIcon)
        hintBanner.addSubview(hotkeyHintLabel)
        NSLayoutConstraint.activate([
            warnIcon.leadingAnchor.constraint(equalTo: hintBanner.leadingAnchor, constant: 12),
            warnIcon.centerYAnchor.constraint(equalTo: hintBanner.centerYAnchor),
            hotkeyHintLabel.leadingAnchor.constraint(equalTo: warnIcon.trailingAnchor, constant: 6),
            hotkeyHintLabel.trailingAnchor.constraint(equalTo: hintBanner.trailingAnchor, constant: -12),
            hotkeyHintLabel.topAnchor.constraint(equalTo: hintBanner.topAnchor, constant: 7),
            hotkeyHintLabel.bottomAnchor.constraint(equalTo: hintBanner.bottomAnchor, constant: -7),
        ])
        hotkeyHintBanner = hintBanner

        // 全局热键
        regionRecorder = GlassHotkeyRecorderView(width: 136)
        fullScreenRecorder = GlassHotkeyRecorderView(width: 136)
        recordVideoRecorder = GlassHotkeyRecorderView(width: 136)
        recordGIFRecorder = GlassHotkeyRecorderView(width: 136)
        historySpotlightRecorder = GlassHotkeyRecorderView(width: 136)
        textClipboardRecorder = GlassHotkeyRecorderView(width: 136)
        wireGlobalRecorder(regionRecorder)
        wireGlobalRecorder(fullScreenRecorder)
        wireGlobalRecorder(recordVideoRecorder)
        wireGlobalRecorder(recordGIFRecorder)
        wireGlobalRecorder(historySpotlightRecorder)
        wireGlobalRecorder(textClipboardRecorder)

        let globalSection = makeSection(
            title: "全局热键",
            symbol: "globe",
            rows: [
                settingRow("区域截图", trailing: [regionRecorder]),
                settingRow("全屏截图", trailing: [fullScreenRecorder]),
                settingRow("录制视频", trailing: [recordVideoRecorder]),
                settingRow("录制 GIF", trailing: [recordGIFRecorder]),
                settingRow("视觉记忆搜索", trailing: [historySpotlightRecorder]),
                settingRow("文本剪贴板历史", trailing: [textClipboardRecorder]),
            ]
        )

        // 视觉记忆面板
        var spotlightRows: [NSView] = []
        for (actionKey, label) in Self.spotlightHotkeyRows {
            let rec = GlassHotkeyRecorderView(width: 136)
            rec.allowReturnKey = true
            rec.setCombo(settings.spotlightHotkey(for: actionKey))
            wireSpotlightRecorder(rec, actionKey: actionKey)
            spotlightRecorders[actionKey] = rec
            spotlightRows.append(settingRow(label, trailing: [rec]))
        }
        let spotlightSection = makeSection(
            title: "视觉记忆面板（搜索浮窗内生效）",
            symbol: "magnifyingglass",
            rows: spotlightRows
        )

        // 编辑器操作（严格对齐双列网格：221 | 18(中间细线) | 221）
        var editorRows: [NSView] = []
        var pendingCells: [NSView] = []
        for (actionKey, label) in Self.editorHotkeyRows {
            let rec = GlassHotkeyRecorderView(width: 96)
            rec.allowBare = true
            if actionKey == "done" || actionKey == "sendToAI" {
                rec.allowReturnKey = true
            }
            rec.setCombo(settings.editorHotkey(for: actionKey))
            wireEditorRecorder(rec, actionKey: actionKey)
            editorRecorders[actionKey] = rec
            pendingCells.append(makeHotkeyGridCell(label: label, recorder: rec))
            if pendingCells.count == 2 {
                editorRows.append(makeHotkeyGridRow(left: pendingCells[0], right: pendingCells[1]))
                pendingCells = []
            }
        }
        if let leftover = pendingCells.first {
            editorRows.append(makeHotkeyGridRow(left: leftover, right: nil))
        }
        let editorSection = makeSection(
            title: "编辑器操作（截图编辑时生效）",
            symbol: "pencil.line",
            rows: editorRows
        )

        // 内置效率快捷键（只读引导）
        let builtInGuideSection = makeSection(
            title: "内置效率快捷键",
            symbol: "command",
            rows: [
                settingRow(
                    "截图翻译 / 贴图离线翻译",
                    subtitle: "编辑态按 ⌘L 一键识别并离线翻译，贴图态支持整图或划词直译",
                    trailing: [SettingsReadOnlyKeycapView(keyText: "⌘L")]
                ),
                settingRow(
                    "编辑态像素测距标尺",
                    subtitle: "按住 ⌃ 探测表格与元素尺寸，单击落标尺，按 ⇧ 切换 pt / px",
                    trailing: [SettingsReadOnlyKeycapView(keyText: "⌃")]
                ),
                settingRow(
                    "编辑态复刻选中标注",
                    subtitle: "序号自动递增；选中标注后也可直接点浮条「复刻」",
                    trailing: [SettingsReadOnlyKeycapView(keyText: "⌘D")]
                ),
                settingRow(
                    "切换 AI 投递目标或压图档位",
                    subtitle: "编辑态右键「发给 AI」按钮或按快捷键临时切宿主与档位",
                    trailing: [SettingsReadOnlyKeycapView(keyText: "⌥⌘↩")]
                ),
                settingRow(
                    "选区态连续取色不退场",
                    subtitle: "单次取色按 C，切换 HEX / RGB / HSL 按 ⇧C",
                    trailing: [SettingsReadOnlyKeycapView(keyText: "⌥C")]
                ),
                settingRow(
                    "视频预览截取当前高清帧",
                    subtitle: "复制当前帧；点底栏相机图标可贴图或送进标注编辑器",
                    trailing: [SettingsReadOnlyKeycapView(keyText: "F")]
                ),
            ]
        )

        installFixedHeaderPage(header: header, sections: [
            hintBanner,
            globalSection,
            spotlightSection,
            editorSection,
            builtInGuideSection,
        ], into: hotkeyPane)
    }

    /// 双列热键单元：固定 221pt 宽，左侧标签 + 弹性空隙 + 右对齐 96pt 录制器（列内严格对齐）
    static let hotkeyCellWidth: CGFloat = 221

    func makeHotkeyGridCell(label text: String, recorder: GlassHotkeyRecorderView) -> NSView {
        let label = NSTextField(labelWithString: text)
        label.font = DesignTokens.Font.body
        label.textColor = DesignTokens.label1
        label.setContentCompressionResistancePriority(.required, for: .horizontal)

        let stack = NSStackView(views: [label, makeHorizontalSpacer(), recorder])
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.widthAnchor.constraint(equalToConstant: Self.hotkeyCellWidth).isActive = true
        return stack
    }

    func makeHotkeyGridRow(left: NSView, right: NSView?) -> NSView {
        let rowContainer = NSView()
        rowContainer.translatesAutoresizingMaskIntoConstraints = false
        rowContainer.widthAnchor.constraint(equalToConstant: Self.rowWidth).isActive = true
        rowContainer.heightAnchor.constraint(equalToConstant: 38).isActive = true

        rowContainer.addSubview(left)
        NSLayoutConstraint.activate([
            left.leadingAnchor.constraint(equalTo: rowContainer.leadingAnchor),
            left.centerYAnchor.constraint(equalTo: rowContainer.centerYAnchor),
        ])

        if let right {
            let vDivider = SettingsHairlineView()
            vDivider.translatesAutoresizingMaskIntoConstraints = false
            rowContainer.addSubview(vDivider)
            rowContainer.addSubview(right)
            NSLayoutConstraint.activate([
                vDivider.leadingAnchor.constraint(equalTo: left.trailingAnchor, constant: 9),
                vDivider.topAnchor.constraint(equalTo: rowContainer.topAnchor, constant: 9),
                vDivider.bottomAnchor.constraint(equalTo: rowContainer.bottomAnchor, constant: -9),
                vDivider.widthAnchor.constraint(equalToConstant: 0.5),
                right.trailingAnchor.constraint(equalTo: rowContainer.trailingAnchor),
                right.centerYAnchor.constraint(equalTo: rowContainer.centerYAnchor),
            ])
        }
        return rowContainer
    }

    @objc func resetHotkeyDefaults() {
        stopOtherRecorders(except: nil)
        let def = AppSettings.defaultSettings
        settings.hotkeyRegion = def.hotkeyRegion
        settings.hotkeyFullScreen = def.hotkeyFullScreen
        settings.hotkeyRecordVideo = def.hotkeyRecordVideo
        settings.hotkeyRecordGIF = def.hotkeyRecordGIF
        settings.hotkeyHistorySpotlight = def.hotkeyHistorySpotlight
        settings.hotkeyTextClipboard = def.hotkeyTextClipboard
        settings.editorHotkeys = AppSettings.defaultEditorHotkeys
        settings.spotlightHotkeys = AppSettings.defaultSpotlightHotkeys
        hideHotkeyHint()
        persist()
        refreshControls()
    }


    // MARK: - 快捷键录制与冲突校验

    func stopOtherRecorders(except current: GlassHotkeyRecorderView?) {
        for other in [regionRecorder, fullScreenRecorder, recordVideoRecorder, recordGIFRecorder, historySpotlightRecorder, textClipboardRecorder] {
            if let other, other !== current {
                other.endRecordingIfNeeded()
            }
        }
        for r in editorRecorders.values where r !== current {
            r.endRecordingIfNeeded()
        }
        for r in spotlightRecorders.values where r !== current {
            r.endRecordingIfNeeded()
        }
        hideHotkeyHint()
    }

    func showHotkeyHint(_ message: String) {
        hotkeyHintLabel?.stringValue = message
        hotkeyHintBanner?.isHidden = false
    }

    func hideHotkeyHint() {
        hotkeyHintBanner?.isHidden = true
    }

    func wireSpotlightRecorder(_ recorder: GlassHotkeyRecorderView, actionKey: String) {
        recorder.onStart = { [weak self, weak recorder] in
            guard let self, let recorder else { return }
            self.stopOtherRecorders(except: recorder)
        }
        recorder.onCombo = { [weak self, weak recorder] combo in
            guard let self, let recorder else { return }
            self.handleSpotlightCombo(from: recorder, actionKey: actionKey, combo: combo)
        }
    }

    func handleSpotlightCombo(from recorder: GlassHotkeyRecorderView, actionKey: String, combo: String?) {
        let currentCombo = settings.spotlightHotkey(for: actionKey)
        guard let combo else {
            showHotkeyHint("组合无效：需含修饰键（如 ⌘E）、F 功能键或 Return")
            recorder.setCombo(currentCombo)
            return
        }
        guard HotkeySpec.parse(combo, allowBare: false, allowNamedBare: true) != nil else {
            showHotkeyHint("暂不支持该按键，请换字母、数字、方向键或 F 功能键")
            recorder.setCombo(currentCombo)
            return
        }
        for rowDef in Self.spotlightHotkeyRows where rowDef.key != actionKey {
            if combosConflict(combo, settings.spotlightHotkey(for: rowDef.key)) {
                showHotkeyHint("「\(HotkeySpec.display(combo))」已被视觉记忆「\(rowDef.label)」占用")
                recorder.setCombo(currentCombo)
                return
            }
        }
        let globalSlots: [(combo: String, label: String)] = [
            (settings.hotkeyRegion, "区域截图（全局）"),
            (settings.hotkeyFullScreen, "全屏截图（全局）"),
            (settings.hotkeyRecordVideo, "录制视频（全局）"),
            (settings.hotkeyRecordGIF, "录制 GIF（全局）"),
            (settings.hotkeyHistorySpotlight, "视觉记忆搜索（全局）"),
            (settings.hotkeyTextClipboard, "文本剪贴板历史（全局）"),
        ]
        for slot in globalSlots where combosConflict(combo, slot.combo) {
            showHotkeyHint("「\(HotkeySpec.display(combo))」已被「\(slot.label)」占用")
            recorder.setCombo(currentCombo)
            return
        }
        hideHotkeyHint()
        var hotkeys = settings.spotlightHotkeys
        if hotkeys.isEmpty { hotkeys = AppSettings.defaultSpotlightHotkeys }
        hotkeys[actionKey] = combo
        settings.spotlightHotkeys = hotkeys
        recorder.setCombo(combo)
        Log.event(.app, "settings.spotlightHotkey", ["action": actionKey, "combo": combo])
        persist()
    }

    func wireEditorRecorder(_ recorder: GlassHotkeyRecorderView, actionKey: String) {
        recorder.onStart = { [weak self, weak recorder] in
            guard let self, let recorder else { return }
            self.stopOtherRecorders(except: recorder)
        }
        recorder.onCombo = { [weak self, weak recorder] combo in
            guard let self, let recorder else { return }
            self.handleEditorCombo(from: recorder, actionKey: actionKey, combo: combo)
        }
    }

    func handleEditorCombo(from recorder: GlassHotkeyRecorderView, actionKey: String, combo: String?) {
        let currentCombo = settings.editorHotkey(for: actionKey)
        guard let combo else {
            showHotkeyHint("组合无效：需含修饰键，或单个字母/数字键")
            recorder.setCombo(currentCombo)
            return
        }
        let allowReturn = (actionKey == "done" || actionKey == "sendToAI") && combo == "return"
        guard HotkeySpec.parse(combo, allowBare: true, allowNamedBare: allowReturn) != nil else {
            showHotkeyHint("暂不支持该按键，请换字母、数字或 F 功能键")
            recorder.setCombo(currentCombo)
            return
        }
        for rowDef in Self.editorHotkeyRows where rowDef.key != actionKey {
            if combosConflict(combo, settings.editorHotkey(for: rowDef.key)) {
                showHotkeyHint("「\(HotkeySpec.display(combo))」已被「\(rowDef.label)」占用")
                recorder.setCombo(currentCombo)
                return
            }
        }
        let globalSlots: [(combo: String, label: String)] = [
            (settings.hotkeyRegion, "区域截图（全局）"),
            (settings.hotkeyFullScreen, "全屏截图（全局）"),
            (settings.hotkeyRecordVideo, "录制视频（全局）"),
            (settings.hotkeyRecordGIF, "录制 GIF（全局）"),
            (settings.hotkeyHistorySpotlight, "视觉记忆搜索（全局）"),
            (settings.hotkeyTextClipboard, "文本剪贴板历史（全局）"),
        ]
        for slot in globalSlots where combosConflict(combo, slot.combo) {
            showHotkeyHint("「\(HotkeySpec.display(combo))」已被「\(slot.label)」占用")
            recorder.setCombo(currentCombo)
            return
        }
        let reserved: [String: String] = ["c": "取色", "space": "移动贴图", "cmd+opt+s": "快速保存", "cmd+d": "复刻标注", "cmd+l": "截图翻译"]
        if let name = reserved.first(where: { combosConflict(combo, $0.key) })?.value {
            showHotkeyHint("「\(HotkeySpec.display(combo))」是内置功能「\(name)」的按键，请换一个")
            recorder.setCombo(currentCombo)
            return
        }
        hideHotkeyHint()
        var hotkeys = settings.editorHotkeys
        if hotkeys.isEmpty { hotkeys = AppSettings.defaultEditorHotkeys }
        hotkeys[actionKey] = combo
        settings.editorHotkeys = hotkeys
        recorder.setCombo(combo)
        Log.event(.app, "settings.editorHotkey", ["action": actionKey, "combo": combo])
        persist()
    }

    func wireGlobalRecorder(_ recorder: GlassHotkeyRecorderView) {
        recorder.onStart = { [weak self, weak recorder] in
            guard let self, let recorder else { return }
            self.stopOtherRecorders(except: recorder)
        }
        recorder.onCombo = { [weak self, weak recorder] combo in
            guard let self, let recorder else { return }
            self.handleCombo(from: recorder, combo)
        }
    }

    func handleCombo(from recorder: GlassHotkeyRecorderView, _ combo: String?) {
        let allSlots: [(recorder: GlassHotkeyRecorderView?, slot: String, combo: String, label: String)] = [
            (regionRecorder, "region", settings.hotkeyRegion, "区域截图"),
            (fullScreenRecorder, "fullScreen", settings.hotkeyFullScreen, "全屏截图"),
            (recordVideoRecorder, "recordVideo", settings.hotkeyRecordVideo, "录制视频"),
            (recordGIFRecorder, "recordGIF", settings.hotkeyRecordGIF, "录制 GIF"),
            (historySpotlightRecorder, "historySpotlight", settings.hotkeyHistorySpotlight, "视觉记忆搜索"),
            (textClipboardRecorder, "textClipboard", settings.hotkeyTextClipboard, "文本剪贴板历史"),
        ]
        let currentSlot = allSlots.first(where: { $0.recorder === recorder })
        let currentCombo = currentSlot?.combo ?? settings.hotkeyHistorySpotlight
        let slot = currentSlot?.slot ?? "historySpotlight"

        guard let combo else {
            showHotkeyHint("组合无效：必须包含至少一个修饰键（⌘ / ⇧ / ⌥ / ⌃）")
            recorder.setCombo(currentCombo)
            return
        }
        guard HotkeySpec.parse(combo) != nil else {
            showHotkeyHint("暂不支持该按键，请换字母、数字或 F 功能键")
            recorder.setCombo(currentCombo)
            return
        }
        for other in allSlots where other.recorder !== recorder && combosConflict(combo, other.combo) {
            showHotkeyHint("「\(HotkeySpec.display(combo))」已被「\(other.label)」占用")
            recorder.setCombo(currentCombo)
            return
        }
        for rowDef in Self.editorHotkeyRows where combosConflict(combo, settings.editorHotkey(for: rowDef.key)) {
            showHotkeyHint("「\(HotkeySpec.display(combo))」已被编辑器「\(rowDef.label)」占用")
            recorder.setCombo(currentCombo)
            return
        }
        for rowDef in Self.spotlightHotkeyRows where combosConflict(combo, settings.spotlightHotkey(for: rowDef.key)) {
            showHotkeyHint("「\(HotkeySpec.display(combo))」已被视觉记忆「\(rowDef.label)」占用")
            recorder.setCombo(currentCombo)
            return
        }
        let reservedGlobal: [(combo: String, label: String)] = [
            ("opt+cmd+h", "弹出菜单"),
            ("ctrl+opt+d", "延时截图"),
            ("opt+cmd+p", "隐藏/恢复贴图"),
            ("opt+cmd+,", "打开设置"),
        ]
        for reserved in reservedGlobal where combosConflict(combo, reserved.combo) {
            showHotkeyHint("「\(HotkeySpec.display(combo))」已被内置全局热键「\(reserved.label)」占用")
            recorder.setCombo(currentCombo)
            return
        }
        hideHotkeyHint()
        if recorder === regionRecorder {
            settings.hotkeyRegion = combo
            regionRecorder.setCombo(combo)
        } else if recorder === fullScreenRecorder {
            settings.hotkeyFullScreen = combo
            fullScreenRecorder.setCombo(combo)
        } else if recorder === recordVideoRecorder {
            settings.hotkeyRecordVideo = combo
            recordVideoRecorder.setCombo(combo)
        } else if recorder === recordGIFRecorder {
            settings.hotkeyRecordGIF = combo
            recordGIFRecorder.setCombo(combo)
        } else if recorder === historySpotlightRecorder {
            settings.hotkeyHistorySpotlight = combo
            historySpotlightRecorder.setCombo(combo)
        } else {
            settings.hotkeyTextClipboard = combo
            textClipboardRecorder.setCombo(combo)
        }
        Log.event(.app, "settings.hotkey", [
            "slot": slot,
            "combo": combo,
        ])
        persist()
    }

    func combosConflict(_ lhs: String, _ rhs: String) -> Bool {
        guard !lhs.isEmpty, !rhs.isEmpty else { return false }
        if lhs == rhs { return true }
        if let l = HotkeySpec.parse(lhs, allowBare: true, allowNamedBare: true),
           let r = HotkeySpec.parse(rhs, allowBare: true, allowNamedBare: true) {
            return l == r
        }
        return Self.canonicalComboTokens(lhs) == Self.canonicalComboTokens(rhs)
    }

    static func canonicalComboTokens(_ combo: String) -> (mods: [String], key: String) {
        let parts = combo.lowercased().split(separator: "+").map(String.init)
        guard let key = parts.last else { return ([], "") }
        let mods = parts.dropLast().map { mod -> String in
            switch mod {
            case "command": return "cmd"
            case "option", "alt": return "opt"
            case "control": return "ctrl"
            default: return mod
            }
        }.sorted()
        return (mods, key)
    }

}
