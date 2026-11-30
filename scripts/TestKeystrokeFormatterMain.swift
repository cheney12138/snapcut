import CoreGraphics
import Foundation

/// 按键浮标（Keystroke HUD）纯 Core 验证入口（不依赖 App / AppKit / Carbon）。
/// 由 scripts/test-keystroke-formatter.sh 编译运行：
/// KeystrokeFormatter.swift + RecordingModel.swift + 从 Ports.swift 抽出的 HotkeyModifiers + 本文件。
///
/// 覆盖：修饰符 Apple 固定排序（⌃⌥⇧⌘）/ 主键大写 / 16 个特殊键与 F1–F12 映射 /
/// 普通字母数字标点单独敲击静默 / 纯 Space 与 ⇧Space 静默而 ⌘␣ ⌃␣ 显示 /
/// 无布局字符时 ANSI 键位回落 / shortcutsOnly=false 全键模式 / 私用区字符不画豆腐块 /
/// 同键 1.0s 内合并 ×N / 1.0s 边界语义 / 最多 2 条裁剪 / 1.4s TTL 过期 /
/// prunedExpired 无变化返回 false / RecordingOptions 旧 JSON 缺字段兼容 false 与新字段往返。
@main
struct TestKeystrokeFormatterMain {

    // MARK: - 入口

    static func main() {
        do {
            try test1ModifierOrderIsAppleCanonical()
            try test2MainKeyIsUppercased()
            try test3SpecialKeyMapping()
            try test4FunctionKeyMapping()
            try test5PlainTypingIsSilent()
            try test6SpaceNeedsCommandLikeModifier()
            try test7FunctionKeysWithoutModifiersStillShow()
            try test8ANSIFallbackWhenNoLayoutCharacter()
            try test9PrivateUseCharacterNeverLeaks()
            try test10FullKeyboardModeShowsPlainTyping()
            try test11SameLabelMergesWithinOneSecond()
            try test12MergeWindowBoundary()
            try test13KeepsAtMostTwoItems()
            try test14PruneExpiredRespectsTTL()
            try test15PruneExpiredNoChangeReturnsFalse()
            try test16DisplayLabelBadge()
            try test17RecordingOptionsLegacyJSONCompatibility()
            try test18RecordingOptionsRoundTrip()
            print("[TestKeystroke] ALL PASS ✅")
        } catch {
            print("[TestKeystroke] FAILED ❌: \(error)")
            exit(1)
        }
    }

    // MARK: - 场景 1：修饰符固定 Apple 顺序 ⌃ ⌥ ⇧ ⌘

    static func test1ModifierOrderIsAppleCanonical() throws {
        print("[TestKeystroke] 场景1: 修饰符 Apple 固定排序")

        func label(_ modifiers: HotkeyModifiers) -> String? {
            KeystrokeFormatter.format(
                KeystrokeEventInput(keyCode: 0, modifiers: modifiers, charactersIgnoringModifiers: "a")
            )?.label
        }

        try expectOptionalEqual(label([.command]), "⌘A", "⌘A")
        try expectOptionalEqual(label([.shift, .command]), "⇧⌘A", "⇧ 在 ⌘ 之前")
        try expectOptionalEqual(label([.option, .command]), "⌥⌘A", "⌥ 在 ⌘ 之前")
        try expectOptionalEqual(label([.control, .command]), "⌃⌘A", "⌃ 在 ⌘ 之前")
        try expectOptionalEqual(label([.shift, .option]), "⌥⇧A", "⌥ 在 ⇧ 之前")
        try expectOptionalEqual(
            label([.command, .shift, .option, .control]),
            "⌃⌥⇧⌘A",
            "满修饰符 = ⌃⌥⇧⌘ 固定顺序"
        )
        // 传入顺序无关：OptionSet 语义不受插入顺序影响
        try expectOptionalEqual(
            label([.command, .control, .shift, .option]),
            "⌃⌥⇧⌘A",
            "乱序插入仍按 ⌃⌥⇧⌘ 输出"
        )
    }

    // MARK: - 场景 2：主键统一大写

    static func test2MainKeyIsUppercased() throws {
        print("[TestKeystroke] 场景2: 主键字符统一大写")

        let lower = KeystrokeFormatter.format(
            KeystrokeEventInput(keyCode: 8, modifiers: [.command], charactersIgnoringModifiers: "c")
        )
        try expectOptionalEqual(lower?.label, "⌘C", "小写 c → 大写 C")

        let upper = KeystrokeFormatter.format(
            KeystrokeEventInput(keyCode: 8, modifiers: [.command], charactersIgnoringModifiers: "C")
        )
        try expectOptionalEqual(upper?.label, "⌘C", "已大写保持 C")

        let digit = KeystrokeFormatter.format(
            KeystrokeEventInput(keyCode: 21, modifiers: [.command], charactersIgnoringModifiers: "4")
        )
        try expectOptionalEqual(digit?.label, "⌘4", "数字主键保留")
    }

    // MARK: - 场景 3：16 个特殊键映射

    static func test3SpecialKeyMapping() throws {
        print("[TestKeystroke] 场景3: 特殊功能/控制键映射")

        let expected: [(UInt16, String, String)] = [
            (36, "↩", "Return"),
            (76, "⌤", "Enter（小键盘）"),
            (53, "⎋", "Escape"),
            (48, "⇥", "Tab"),
            (51, "⌫", "Delete"),
            (117, "⌦", "Forward Delete"),
            (49, "␣", "Space"),
            (123, "←", "Left"),
            (124, "→", "Right"),
            (125, "↓", "Down"),
            (126, "↑", "Up"),
            (115, "↖", "Home"),
            (119, "↘", "End"),
            (116, "⇞", "Page Up"),
            (121, "⇟", "Page Down"),
        ]

        for (keyCode, symbol, name) in expected {
            // Space 需要修饰键才上屏，其余裸键直接显示
            let modifiers: HotkeyModifiers = keyCode == 49 ? [.command] : []
            let token = KeystrokeFormatter.format(
                KeystrokeEventInput(keyCode: keyCode, modifiers: modifiers, charactersIgnoringModifiers: nil)
            )
            let expectedLabel = keyCode == 49 ? "⌘␣" : symbol
            try expectOptionalEqual(token?.label, expectedLabel, "\(name) → \(expectedLabel)")
        }

        // 功能键裸敲不算快捷键（isShortcut=false），带 ⌘ 才算
        let bareReturn = KeystrokeFormatter.format(KeystrokeEventInput(keyCode: 36))
        try expectOptionalEqual(bareReturn?.isShortcut, false, "裸 ↩ isShortcut=false")
        let cmdReturn = KeystrokeFormatter.format(
            KeystrokeEventInput(keyCode: 36, modifiers: [.command])
        )
        try expectOptionalEqual(cmdReturn?.label, "⌘↩", "⌘↩ 组合")
        try expectOptionalEqual(cmdReturn?.isShortcut, true, "⌘↩ isShortcut=true")

        // ⇧⇥（反向 Tab）也属于控制键，必须显示
        let shiftTab = KeystrokeFormatter.format(
            KeystrokeEventInput(keyCode: 48, modifiers: [.shift])
        )
        try expectOptionalEqual(shiftTab?.label, "⇧⇥", "⇧⇥ 显示")
        try expectOptionalEqual(shiftTab?.isShortcut, false, "⇧⇥ 不算快捷键")
    }

    // MARK: - 场景 4：F1–F12

    static func test4FunctionKeyMapping() throws {
        print("[TestKeystroke] 场景4: F1–F12 键码映射")

        let fKeys: [(UInt16, String)] = [
            (122, "F1"), (120, "F2"), (99, "F3"), (118, "F4"),
            (96, "F5"), (97, "F6"), (98, "F7"), (100, "F8"),
            (101, "F9"), (109, "F10"), (103, "F11"), (111, "F12"),
        ]
        for (keyCode, name) in fKeys {
            let bare = KeystrokeFormatter.format(KeystrokeEventInput(keyCode: keyCode))
            try expectOptionalEqual(bare?.label, name, "裸敲 \(name) 上屏")
            let combo = KeystrokeFormatter.format(
                KeystrokeEventInput(keyCode: keyCode, modifiers: [.control])
            )
            try expectOptionalEqual(combo?.label, "⌃\(name)", "⌃\(name) 组合")
        }
    }

    // MARK: - 场景 5：普通打字一律静默

    static func test5PlainTypingIsSilent() throws {
        print("[TestKeystroke] 场景5: 普通打字不回显（隐私护城河）")

        let typing: [(UInt16, String)] = [
            (0, "a"), (1, "s"), (8, "c"), (17, "t"),
            (18, "1"), (29, "0"), (43, ","), (47, "."), (27, "-"),
        ]
        for (keyCode, character) in typing {
            let bare = KeystrokeFormatter.format(
                KeystrokeEventInput(keyCode: keyCode, charactersIgnoringModifiers: character)
            )
            try expectOptionalEqual(bare, nil, "裸敲 \(character) 静默")
        }

        // 只有 Shift 的字母/数字仍是打字（大写字母、符号），不该上屏
        let shiftA = KeystrokeFormatter.format(
            KeystrokeEventInput(keyCode: 0, modifiers: [.shift], charactersIgnoringModifiers: "A")
        )
        try expectOptionalEqual(shiftA, nil, "⇧A 静默")

        // 中文输入法态下的任意字符同样静默
        let cjk = KeystrokeFormatter.format(
            KeystrokeEventInput(keyCode: 0, charactersIgnoringModifiers: "啊")
        )
        try expectOptionalEqual(cjk, nil, "输入法字符静默")

        // 含 ⌥ 的组合（⌥ 属于 command-like）必须显示
        let optA = KeystrokeFormatter.format(
            KeystrokeEventInput(keyCode: 0, modifiers: [.option], charactersIgnoringModifiers: "a")
        )
        try expectOptionalEqual(optA?.label, "⌥A", "⌥A 显示")
        try expectOptionalEqual(optA?.isShortcut, true, "⌥A isShortcut=true")
    }

    // MARK: - 场景 6：Space 的例外规则

    static func test6SpaceNeedsCommandLikeModifier() throws {
        print("[TestKeystroke] 场景6: 纯 Space 静默 / ⌘␣ ⌃␣ 显示")

        let bare = KeystrokeFormatter.format(KeystrokeEventInput(keyCode: 49))
        try expectOptionalEqual(bare, nil, "裸 Space 静默")

        let shift = KeystrokeFormatter.format(KeystrokeEventInput(keyCode: 49, modifiers: [.shift]))
        try expectOptionalEqual(shift, nil, "⇧Space 静默（仍是打字）")

        let cmd = KeystrokeFormatter.format(KeystrokeEventInput(keyCode: 49, modifiers: [.command]))
        try expectOptionalEqual(cmd?.label, "⌘␣", "⌘␣ 显示")

        let ctrl = KeystrokeFormatter.format(KeystrokeEventInput(keyCode: 49, modifiers: [.control]))
        try expectOptionalEqual(ctrl?.label, "⌃␣", "⌃␣ 显示")

        let opt = KeystrokeFormatter.format(KeystrokeEventInput(keyCode: 49, modifiers: [.option]))
        try expectOptionalEqual(opt?.label, "⌥␣", "⌥␣ 显示")
    }

    // MARK: - 场景 7：功能键裸敲照样显示

    static func test7FunctionKeysWithoutModifiersStillShow() throws {
        print("[TestKeystroke] 场景7: 功能键裸敲也上屏")

        for keyCode: UInt16 in [36, 53, 48, 51, 117, 123, 124, 125, 126, 115, 119, 116, 121] {
            let token = KeystrokeFormatter.format(KeystrokeEventInput(keyCode: keyCode))
            try expectTrue(token != nil, "裸功能键 \(keyCode) 必须上屏")
        }
    }

    // MARK: - 场景 8：无布局字符时回落 ANSI 键位表

    static func test8ANSIFallbackWhenNoLayoutCharacter() throws {
        print("[TestKeystroke] 场景8: 字符缺失回落 ANSI 键位")

        let noChars = KeystrokeFormatter.format(
            KeystrokeEventInput(keyCode: 8, modifiers: [.command], charactersIgnoringModifiers: nil)
        )
        try expectOptionalEqual(noChars?.label, "⌘C", "nil 字符仍能出 ⌘C")

        let emptyChars = KeystrokeFormatter.format(
            KeystrokeEventInput(keyCode: 1, modifiers: [.command], charactersIgnoringModifiers: "")
        )
        try expectOptionalEqual(emptyChars?.label, "⌘S", "空串字符仍能出 ⌘S")

        let digits = KeystrokeFormatter.format(
            KeystrokeEventInput(keyCode: 21, modifiers: [.command])
        )
        try expectOptionalEqual(digits?.label, "⌘4", "数字键位回落")
    }

    // MARK: - 场景 9：私用区字符不画豆腐块

    static func test9PrivateUseCharacterNeverLeaks() throws {
        print("[TestKeystroke] 场景9: 私用区/不可打印字符不泄漏")

        // U+F709 是方向键在 charactersIgnoringModifiers 里的私用区编码
        let privateUse = KeystrokeFormatter.format(
            KeystrokeEventInput(keyCode: 999, modifiers: [.command], charactersIgnoringModifiers: "\u{F709}")
        )
        try expectOptionalEqual(privateUse, nil, "未知键 + 私用区字符 → 静默（宁可不上屏也不画豆腐块）")

        // 已知的功能键即使字符是私用区，也走键码表正常显示
        let arrow = KeystrokeFormatter.format(
            KeystrokeEventInput(keyCode: 126, charactersIgnoringModifiers: "\u{F700}")
        )
        try expectOptionalEqual(arrow?.label, "↑", "↑ 走键码表而不是私用区字符")
    }

    // MARK: - 场景 10：shortcutsOnly=false 的全键模式

    static func test10FullKeyboardModeShowsPlainTyping() throws {
        print("[TestKeystroke] 场景10: 关闭过滤 = 全键模式")

        let plain = KeystrokeFormatter.format(
            KeystrokeEventInput(keyCode: 0, charactersIgnoringModifiers: "a"),
            shortcutsOnly: false
        )
        try expectOptionalEqual(plain?.label, "A", "全键模式裸字母上屏")
        try expectOptionalEqual(plain?.isShortcut, false, "全键模式裸字母 isShortcut=false")

        let space = KeystrokeFormatter.format(
            KeystrokeEventInput(keyCode: 49),
            shortcutsOnly: false
        )
        try expectOptionalEqual(space?.label, "␣", "全键模式裸 Space 上屏")
    }

    // MARK: - 场景 11：同键 1.0s 内合并 ×N

    static func test11SameLabelMergesWithinOneSecond() throws {
        print("[TestKeystroke] 场景11: 同键合并 ×N")

        var timeline = KeystrokeHUDTimeline()
        timeline.push(label: "↓", at: 100.0)
        timeline.push(label: "↓", at: 100.3)
        timeline.push(label: "↓", at: 100.9)

        try expectEqual(timeline.items.count, 1, "同键三次只留一枚胶囊")
        try expectOptionalEqual(timeline.items.first?.repeatCount, 3, "连按计数 ×3")
        try expectOptionalEqual(timeline.items.first?.displayLabel, "↓ ×3", "徽标文案 ↓ ×3")
        try expectApprox(timeline.items.first?.updatedAt ?? 0, 100.9, "updatedAt 刷新到最后一次")

        // 不同键各自独立成条
        var mixed = KeystrokeHUDTimeline()
        mixed.push(label: "⌘C", at: 1.0)
        mixed.push(label: "⌘V", at: 1.1)
        try expectEqual(mixed.items.count, 2, "不同键各一枚")
        try expectEqual(mixed.items[0].repeatCount, 1, "第一枚计数 1")
        try expectEqual(mixed.items[1].label, "⌘V", "顺序按敲击先后")
    }

    // MARK: - 场景 12：1.0s 合并窗口边界

    static func test12MergeWindowBoundary() throws {
        print("[TestKeystroke] 场景12: 1.0s 合并窗口边界")

        // 恰好 1.0s：仍合并（<= 语义）
        var atEdge = KeystrokeHUDTimeline()
        atEdge.push(label: "⌘S", at: 10.0)
        atEdge.push(label: "⌘S", at: 11.0)
        try expectEqual(atEdge.items.count, 1, "恰好 1.0s 合并")
        try expectOptionalEqual(atEdge.items.first?.repeatCount, 2, "边界计数 2")

        // 超过 1.0s：重新开一枚
        var beyond = KeystrokeHUDTimeline()
        beyond.push(label: "⌘S", at: 10.0)
        beyond.push(label: "⌘S", at: 11.01)
        try expectEqual(beyond.items.count, 2, "超过 1.0s 另起一枚")
        try expectEqual(beyond.items.map(\.repeatCount), [1, 1], "两枚各自计数 1")

        // 计数不会跨过期窗口继续累加：中间超出窗口后同键回到 1
        var resumed = KeystrokeHUDTimeline()
        resumed.push(label: "→", at: 0.0)
        resumed.push(label: "→", at: 0.5)
        resumed.push(label: "→", at: 2.0)
        try expectEqual(resumed.items.count, 2, "隔着长间隔重新开一枚")
        try expectEqual(resumed.items.map(\.repeatCount), [2, 1], "旧条保留 ×2，新条从 ×1 起")
    }

    // MARK: - 场景 13：最多保留最近 2 条

    static func test13KeepsAtMostTwoItems() throws {
        print("[TestKeystroke] 场景13: 队列裁剪到最近 2 条")

        var timeline = KeystrokeHUDTimeline()
        timeline.push(label: "⌘A", at: 1.0)
        timeline.push(label: "⌘B", at: 1.1)
        timeline.push(label: "⌘C", at: 1.2)

        try expectEqual(timeline.items.count, KeystrokeHUDTimeline.maxItems, "最多 2 条")
        try expectEqual(timeline.items.map(\.label), ["⌘B", "⌘C"], "最旧的 ⌘A 被裁掉")

        timeline.push(label: "⌘D", at: 1.3)
        try expectEqual(timeline.items.map(\.label), ["⌘C", "⌘D"], "继续滚动保留最近 2 条")
    }

    // MARK: - 场景 14：1.4s TTL 过期

    static func test14PruneExpiredRespectsTTL() throws {
        print("[TestKeystroke] 场景14: TTL 1.4s 过期")

        var timeline = KeystrokeHUDTimeline()
        timeline.push(label: "↩", at: 5.0)

        // 还没到 1.4s：保留
        try expectEqual(timeline.pruneExpired(at: 6.3), false, "1.3s 未过期")
        try expectEqual(timeline.items.count, 1, "未过期仍在队列")

        // 恰好 1.4s：过期（>= 语义，边界归过期侧，避免胶囊卡在屏幕上）
        try expectEqual(timeline.pruneExpired(at: 6.4), true, "恰好 1.4s 过期")
        try expectEqual(timeline.items.count, 0, "过期后清空")

        // 自定义 TTL
        var custom = KeystrokeHUDTimeline()
        custom.push(label: "⎋", at: 0)
        try expectEqual(custom.pruneExpired(at: 0.5, ttl: 0.4), true, "自定义 ttl=0.4 生效")

        // 多枚中只过期该过期的那枚
        var partial = KeystrokeHUDTimeline()
        partial.push(label: "⌘C", at: 0.0)
        partial.push(label: "⌘V", at: 1.0)
        try expectEqual(partial.pruneExpired(at: 1.5), true, "旧枚过期")
        try expectEqual(partial.items.map(\.label), ["⌘V"], "新枚保留")
    }

    // MARK: - 场景 15：无变化时不报变更

    static func test15PruneExpiredNoChangeReturnsFalse() throws {
        print("[TestKeystroke] 场景15: 无过期项返回 false")

        var timeline = KeystrokeHUDTimeline()
        try expectEqual(timeline.pruneExpired(at: 99), false, "空队列无变化")

        timeline.push(label: "⇥", at: 10.0)
        try expectEqual(timeline.pruneExpired(at: 10.2), false, "未过期无变化")
        try expectEqual(timeline.items.count, 1, "条目仍在")
    }

    // MARK: - 场景 16：displayLabel 徽标

    static func test16DisplayLabelBadge() throws {
        print("[TestKeystroke] 场景16: 胶囊文案与 ×N 徽标")

        let single = KeystrokeHUDItem(label: "⌘S", repeatCount: 1, updatedAt: 0)
        try expectEqual(single.displayLabel, "⌘S", "单次不带徽标")

        let multi = KeystrokeHUDItem(label: "↓", repeatCount: 3, updatedAt: 0)
        try expectEqual(multi.displayLabel, "↓ ×3", "连击带 ×3")

        // id 默认随机、可显式注入（UI 侧按 id 复用胶囊视图）
        let a = KeystrokeHUDItem(label: "A", updatedAt: 0)
        let b = KeystrokeHUDItem(label: "A", updatedAt: 0)
        try expectTrue(a.id != b.id, "默认 id 各不相同")
    }

    // MARK: - 场景 17：RecordingOptions 旧 JSON 缺字段兼容

    static func test17RecordingOptionsLegacyJSONCompatibility() throws {
        print("[TestKeystroke] 场景17: 旧版 RecordingOptions JSON 兼容")

        // 旧版完整存档（无 showClickRipple / showKeystrokeHUD）
        let legacy = """
        {
          "format": "mp4",
          "mp4FPS": 30,
          "captureSystemAudio": false,
          "captureMicrophone": true,
          "showCursor": false,
          "gifFPS": 24,
          "gifScale1x": false
        }
        """
        let decoded = try JSONDecoder().decode(RecordingOptions.self, from: Data(legacy.utf8))
        try expectEqual(decoded.format, .mp4, "旧存档 format 保留")
        try expectEqual(decoded.mp4FPS, 30, "旧存档 fps 保留")
        try expectEqual(decoded.captureSystemAudio, false, "旧存档系统声保留")
        try expectEqual(decoded.captureMicrophone, true, "旧存档麦克风保留")
        try expectEqual(decoded.showCursor, false, "旧存档指针开关保留")
        try expectEqual(decoded.gifFPS, 24, "旧存档 gifFPS 保留")
        try expectEqual(decoded.gifScale1x, false, "旧存档 gifScale1x 保留")
        // 新字段缺失 ⇒ 默认 false（旧行为 = 什么都没开）
        try expectEqual(decoded.showClickRipple, false, "旧存档缺字段 → showClickRipple=false")
        try expectEqual(decoded.showKeystrokeHUD, false, "旧存档缺字段 → showKeystrokeHUD=false")

        // 极端旧存档（空对象）也必须有完整默认值
        let empty = try JSONDecoder().decode(RecordingOptions.self, from: Data("{}".utf8))
        try expectEqual(empty, RecordingOptions(), "空对象等于全默认值")
        try expectEqual(empty.showClickRipple, false, "空对象 showClickRipple=false")
        try expectEqual(empty.showKeystrokeHUD, false, "空对象 showKeystrokeHUD=false")
        try expectEqual(empty.showCursor, true, "空对象 showCursor 默认 true")

        // 默认初始化器同样为 false（未显式开启就零开销）
        let fresh = RecordingOptions()
        try expectEqual(fresh.showClickRipple, false, "默认 showClickRipple=false")
        try expectEqual(fresh.showKeystrokeHUD, false, "默认 showKeystrokeHUD=false")
    }

    // MARK: - 场景 18：新字段编解码往返

    static func test18RecordingOptionsRoundTrip() throws {
        print("[TestKeystroke] 场景18: 新字段编码 + 解码往返")

        let options = RecordingOptions(
            format: .gif,
            mp4FPS: 60,
            captureSystemAudio: false,
            captureMicrophone: false,
            showCursor: true,
            gifFPS: 10,
            gifScale1x: true,
            showClickRipple: true,
            showKeystrokeHUD: true
        )
        let data = try JSONEncoder().encode(options)
        let decoded = try JSONDecoder().decode(RecordingOptions.self, from: data)
        try expectEqual(decoded, options, "编码→解码完全一致")
        try expectEqual(decoded.showClickRipple, true, "showClickRipple 往返保持 true")
        try expectEqual(decoded.showKeystrokeHUD, true, "showKeystrokeHUD 往返保持 true")

        // 编码结果里必须真的带两个新键（否则持久化记忆会静默丢失）
        let text = String(decoding: data, as: UTF8.self)
        try expectTrue(text.contains("showClickRipple"), "编码包含 showClickRipple")
        try expectTrue(text.contains("showKeystrokeHUD"), "编码包含 showKeystrokeHUD")

        // 只开一个开关的半开状态也要能往返
        var half = RecordingOptions()
        half.showClickRipple = true
        let halfDecoded = try JSONDecoder().decode(
            RecordingOptions.self,
            from: try JSONEncoder().encode(half)
        )
        try expectEqual(halfDecoded.showClickRipple, true, "只开涟漪保持 true")
        try expectEqual(halfDecoded.showKeystrokeHUD, false, "浮标保持 false")
    }

    // MARK: - 断言工具

    enum Failure: Error, CustomStringConvertible {
        case message(String)
        var description: String {
            switch self {
            case .message(let text): return text
            }
        }
    }

    static func expectTrue(_ condition: Bool, _ label: String) throws {
        guard condition else { throw Failure.message("\(label)：期望 true，实际 false") }
    }

    static func expectEqual<T: Equatable>(_ actual: T, _ expected: T, _ label: String) throws {
        guard actual == expected else {
            throw Failure.message("\(label)：期望 \(expected)，实际 \(actual)")
        }
    }

    /// Optional 友好的相等断言：nil 与 nil 视为相等（与 `expectEqual` 分名，避免重载歧义）
    static func expectOptionalEqual<T: Equatable>(_ actual: T?, _ expected: T?, _ label: String) throws {
        guard actual == expected else {
            throw Failure.message(
                "\(label)：期望 \(expected.map { "\($0)" } ?? "nil")，实际 \(actual.map { "\($0)" } ?? "nil")"
            )
        }
    }

    static func expectApprox(
        _ actual: Double,
        _ expected: Double,
        _ label: String,
        accuracy: Double = 0.0001
    ) throws {
        guard abs(actual - expected) <= accuracy else {
            throw Failure.message("\(label)：期望 \(expected)（±\(accuracy)），实际 \(actual)")
        }
    }
}
