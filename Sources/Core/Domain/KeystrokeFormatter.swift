import Foundation

/// 按键浮标（Keystroke HUD）的纯领域格式化与队列状态机
///
/// 为什么沉到 Core：`NSEvent` 只在 UI 层可拿，而「键码 + 修饰符 → 显示串」与
/// 「同键合并 / 队列裁剪 / 超时过期」是纯规则，放这里可以零 AppKit 依赖地跑真实验证
/// （scripts/test-keystroke-formatter.sh）。UI 层只负责把 NSEvent 拆成
/// `KeystrokeEventInput` 再喂进来，以及把 token 画成胶囊。
public struct KeystrokeEventInput: Equatable, Sendable {
    /// macOS virtual keyCode（ANSI 键位；Carbon `kVK_*` 同值）
    public let keyCode: UInt16
    /// 事件修饰符（UI 层从 `NSEvent.modifierFlags` 映射，屏蔽 capsLock/fn 等噪声位）
    public let modifiers: HotkeyModifiers
    /// `NSEvent.charactersIgnoringModifiers`（已忽略 ⌘/⌃/⌥，仍保留 Shift 大小写）；
    /// 某些合成事件/非打印键为空，此时回落键码字母表
    public let charactersIgnoringModifiers: String?
    /// 是否为按住不放产生的自动重复事件。
    /// 刻意**不**在这里吞掉：按住 ↓ 连发正需要累加成 `↓ ×3`，
    /// 由 `KeystrokeHUDTimeline.push` 的同 label 合并负责，而不是格式化层丢弃。
    public let isRepeat: Bool

    public init(
        keyCode: UInt16,
        modifiers: HotkeyModifiers = [],
        charactersIgnoringModifiers: String? = nil,
        isRepeat: Bool = false
    ) {
        self.keyCode = keyCode
        self.modifiers = modifiers
        self.charactersIgnoringModifiers = charactersIgnoringModifiers
        self.isRepeat = isRepeat
    }
}

/// 一枚可上屏的按键 token
public struct KeystrokeDisplayToken: Equatable, Sendable {
    /// 完整显示串（修饰符按 Apple 顺序前置，主键大写）：`⇧⌘A` / `↩` / `⌘↩` / `↓`
    public let label: String
    /// 是否含 ⌘/⌃/⌥（真正的快捷键）；纯功能键（↩ / ⇥ / F5）为 false，UI 可据此压暗一档
    public let isShortcut: Bool

    public init(label: String, isShortcut: Bool) {
        self.label = label
        self.isShortcut = isShortcut
    }
}

/// 键码 → 显示串的纯函数格式化器
public enum KeystrokeFormatter {
    // MARK: - 键码表

    /// 特殊功能 / 控制键（带独立 Apple 符号，不依赖布局字符）
    ///
    /// 键码取值 = Carbon HIToolbox `kVK_Return` 等（与 `HotkeySpec.namedKeys` 同源同一套）。
    static let specialKeys: [UInt16: String] = [
        36: "↩",    // Return
        76: "⌤",    // Enter（小键盘）
        53: "⎋",    // Escape
        48: "⇥",    // Tab
        51: "⌫",    // Delete（Backspace）
        117: "⌦",   // Forward Delete
        49: "␣",    // Space
        123: "←",   // Left
        124: "→",   // Right
        125: "↓",   // Down
        126: "↑",   // Up
        115: "↖",   // Home
        119: "↘",   // End
        116: "⇞",   // Page Up
        121: "⇟",   // Page Down
        // F1–F12（kVK_F1..kVK_F12）
        122: "F1", 120: "F2", 99: "F3", 118: "F4", 96: "F5", 97: "F6",
        98: "F7", 100: "F8", 101: "F9", 109: "F10", 103: "F11", 111: "F12",
    ]

    /// Space 的键码：单独敲击属于正常打字，只在带 ⌘/⌃/⌥ 时才视为快捷键
    static let spaceKeyCode: UInt16 = 49

    /// 无 `charactersIgnoringModifiers` 时的 ANSI 键位回落表
    /// （合成事件 / 媒体键 / 某些输入法态下字符为空，否则「⌘C」会退化成空 token）
    static let ansiCharacters: [UInt16: String] = [
        0: "A", 1: "S", 2: "D", 3: "F", 4: "H", 5: "G", 6: "Z", 7: "X", 8: "C", 9: "V",
        11: "B", 12: "Q", 13: "W", 14: "E", 15: "R", 16: "Y", 17: "T",
        18: "1", 19: "2", 20: "3", 21: "4", 22: "6", 23: "5", 24: "=", 25: "9",
        26: "7", 27: "-", 28: "8", 29: "0", 30: "]", 31: "O", 32: "U", 33: "[",
        34: "I", 35: "P", 37: "L", 38: "J", 39: "'", 40: "K", 41: ";", 42: "\\",
        43: ",", 44: "/", 45: "N", 46: "M", 47: ".", 50: "`",
    ]

    // MARK: - 格式化

    /// 把一次按键事件格式化为可上屏 token
    ///
    /// 过滤策略（`shortcutsOnly == true`，产品默认）：
    /// - 含 `⌘ / ⌃ / ⌥` 任意一个 → 显示（`⇧⌘A`、`⌥⌫`、`⌘␣`）；
    /// - 无上述修饰键但属于特殊功能 / 控制键 → 显示（`↩`、`⎋`、`⇥`、`↓`、`F5`、`⇧⇥`）；
    /// - **纯 Space 单独敲击不显示**（正常打字，避免把输入内容回显到录像里）；
    /// - 普通字母 / 数字 / 标点单独敲击返回 `nil`（杜绝误录密码与聊天内容）。
    public static func format(
        _ input: KeystrokeEventInput,
        shortcutsOnly: Bool = true
    ) -> KeystrokeDisplayToken? {
        let hasCommandLike = input.modifiers.contains(.command)
            || input.modifiers.contains(.control)
            || input.modifiers.contains(.option)

        let special = specialKeys[input.keyCode]
        if shortcutsOnly {
            if hasCommandLike {
                // 快捷键：任何主键都值得展示
            } else if input.keyCode == spaceKeyCode {
                // 纯 Space / ⇧Space 属于打字，静默
                return nil
            } else if special == nil {
                // 普通字符单独敲击：静默
                return nil
            }
        }

        guard let main = mainKeyLabel(for: input) else { return nil }
        return KeystrokeDisplayToken(
            label: modifierPrefix(input.modifiers) + main,
            isShortcut: hasCommandLike
        )
    }

    /// 修饰符前缀：Apple 固定顺序 `⌃ ⌥ ⇧ ⌘`（HIG Key-Combination Symbols 顺序），紧凑无空格
    /// （HUD 胶囊内空间宝贵，与本仓库 `HotkeySpec.compactDisplay` 的紧凑口径一致）
    static func modifierPrefix(_ modifiers: HotkeyModifiers) -> String {
        var out = ""
        if modifiers.contains(.control) { out += "⌃" }
        if modifiers.contains(.option) { out += "⌥" }
        if modifiers.contains(.shift) { out += "⇧" }
        if modifiers.contains(.command) { out += "⌘" }
        return out
    }

    /// 主键显示串：特殊键优先（布局无关），否则取布局字符并大写，最后回落 ANSI 表
    static func mainKeyLabel(for input: KeystrokeEventInput) -> String? {
        if let special = specialKeys[input.keyCode] { return special }

        if let raw = input.charactersIgnoringModifiers, let first = raw.first {
            let text = String(first)
            // 私用区字符（U+E000...U+F8FF）是无法上屏的功能键字形；空白/控制字符同理。
            // 命中这类字符就回落 ANSI 表，宁可显示键位字符也不要在胶囊里画豆腐块。
            if let scalar = text.unicodeScalars.first,
               scalar.value >= 0x20,
               !(0xE000...0xF8FF).contains(scalar.value),
               !scalar.properties.isWhitespace {
                return text.uppercased()
            }
        }
        return ansiCharacters[input.keyCode]
    }
}

/// HUD 里的一枚胶囊
public struct KeystrokeHUDItem: Equatable, Sendable {
    public let id: UUID
    public let label: String
    /// 同键合并计数（1 = 单次敲击）
    public var repeatCount: Int
    /// 最近一次命中的时间戳（秒，调用方时钟）
    public var updatedAt: TimeInterval

    public init(id: UUID = UUID(), label: String, repeatCount: Int = 1, updatedAt: TimeInterval) {
        self.id = id
        self.label = label
        self.repeatCount = repeatCount
        self.updatedAt = updatedAt
    }

    /// 胶囊文案：连击时带 `×N` 角标
    public var displayLabel: String {
        repeatCount > 1 ? "\(label) ×\(repeatCount)" : label
    }
}

/// 按键浮标队列状态机（纯值类型：同键合并 / 最多 2 条 / 超时过期）
public struct KeystrokeHUDTimeline: Sendable {
    /// 最多同时上屏的胶囊数（超出顶掉最旧的一枚，避免刷屏）
    public static let maxItems = 2
    /// 同 label 合并窗口（秒）：1.0s 内的连按视为一次连击
    public static let mergeWindow: TimeInterval = 1.0

    public private(set) var items: [KeystrokeHUDItem] = []

    public init() {}

    /// 压入一次按键
    ///
    /// - 1.0s 内已有同 label → 原地累加 `repeatCount` 并刷新 `updatedAt`（不新增胶囊）；
    /// - 否则追加为新胶囊，并裁剪到最近 `maxItems` 条。
    public mutating func push(label: String, at timestamp: TimeInterval) {
        let safeTime = timestamp.isFinite ? timestamp : 0
        if let idx = items.firstIndex(where: { $0.label == label }),
           safeTime - items[idx].updatedAt <= Self.mergeWindow {
            items[idx].repeatCount += 1
            items[idx].updatedAt = safeTime
            return
        }
        items.append(
            KeystrokeHUDItem(label: label, repeatCount: 1, updatedAt: safeTime)
        )
        if items.count > Self.maxItems {
            items.removeFirst(items.count - Self.maxItems)
        }
    }

    /// 剔除超过 ttl 未再命中的胶囊；返回是否有变动（调用方可据此决定是否重绘）
    @discardableResult
    public mutating func pruneExpired(
        at timestamp: TimeInterval,
        ttl: TimeInterval = 1.4
    ) -> Bool {
        let safeTime = timestamp.isFinite ? timestamp : 0
        let before = items.count
        items.removeAll { safeTime - $0.updatedAt >= ttl }
        return items.count != before
    }
}
