import CoreGraphics
import Foundation

/// Desktop Grab 语义上下文纯 Core 单测入口（URL 脱敏、角色映射、控件压缩排序、MCP 渲染、Sidecar 解码）。
/// 由 `scripts/test-capture-semantic-context.sh` 在 Release (-O) + Debug (-Onone) 双口径下以 Swift 6 编译运行。
@main
struct TestCaptureSemanticContextMain {
    static func main() {
        do {
            try test1SanitizeURL()
            try test2SensitiveRoleAndNormalizedRole()
            try test3CompactControls()
            try test4FormatForMCP()
            try test5HistoryDiskCodecRoundTripAndPathGuard()
            print("[TestCaptureSemanticContext] ALL PASS ✅")
        } catch {
            print("[TestCaptureSemanticContext] FAILED ❌: \(error)")
            exit(1)
        }
    }

    // MARK: - 1. sanitizeURL 脱敏、保留安全参数、fragment 脱敏、截断与非法拒绝

    static func test1SanitizeURL() throws {
        print("[TestCaptureSemanticContext] 场景1: sanitizeURL 脱敏、fragment 处理、截断与非法拒绝")

        // 剥离 user:pass@ 并脱敏多个敏感 query 参数，保留安全参数
        let dirty = "https://alice:s3cr3t@example.com/settings?tab=guard&token=tok123&api_key=k999&secret=mysecval88&session_id=sid777&code=oauth42&page=2"
        let cleaned = try unwrap(CaptureSemanticContextFormatter.sanitizeURL(dirty), "dirty URL 应返回清洗结果")
        try expectTrue(!cleaned.contains("alice"), "不应保留用户名: \(cleaned)")
        try expectTrue(!cleaned.contains("s3cr3t"), "不应保留密码: \(cleaned)")
        try expectTrue(cleaned.contains("tab=guard"), "应保留安全参数 tab=guard: \(cleaned)")
        try expectTrue(cleaned.contains("page=2"), "应保留安全参数 page=2: \(cleaned)")
        for secret in ["tok123", "k999", "mysecval88", "sid777", "oauth42"] {
            try expectTrue(!cleaned.contains(secret), "不应泄露敏感值 \(secret): \(cleaned)")
        }
        try expectTrue(cleaned.contains("token=[REDACTED]"), "应输出可读 [REDACTED] 且无 URL 编码: \(cleaned)")
        try expectTrue(cleaned.contains("api_key=[REDACTED]"), "api_key 应脱敏: \(cleaned)")
        try expectTrue(cleaned.contains("secret=[REDACTED]"), "secret 应脱敏: \(cleaned)")
        try expectTrue(cleaned.contains("session_id=[REDACTED]"), "session_id 应脱敏: \(cleaned)")
        try expectTrue(cleaned.contains("code=[REDACTED]"), "code 应脱敏: \(cleaned)")
        try expectTrue(!cleaned.contains("%5BREDACTED%5D"), "不得把 [REDACTED] 编成 %5BREDACTED%5D: \(cleaned)")

        // Fragment 脱敏（普通 hash kv + SPA hash query）
        let withFrag = "https://app.local/dashboard#access_token=abc123&section=ui"
        let cleanFrag = try unwrap(CaptureSemanticContextFormatter.sanitizeURL(withFrag), "fragment URL")
        try expectTrue(!cleanFrag.contains("abc123"), "fragment 敏感值必须脱敏: \(cleanFrag)")
        try expectTrue(cleanFrag.contains("#access_token=[REDACTED]&section=ui"), "fragment 安全键保留且值脱敏: \(cleanFrag)")

        let spaFrag = "https://app.local/#/callback?refresh_token=r999&view=home"
        let cleanSPA = try unwrap(CaptureSemanticContextFormatter.sanitizeURL(spaFrag), "SPA fragment URL")
        try expectTrue(!cleanSPA.contains("r999"), "SPA fragment 敏感值必须脱敏: \(cleanSPA)")
        try expectTrue(cleanSPA.contains("#/callback?refresh_token=[REDACTED]&view=home"), "SPA fragment 路由保留: \(cleanSPA)")

        // localhost 与 file URL
        let localhost = try unwrap(CaptureSemanticContextFormatter.sanitizeURL("localhost:3000/items?pwd=123&sort=asc"), "localhost URL")
        try expectEqual(localhost, "localhost:3000/items?pwd=[REDACTED]&sort=asc", "localhost 清洗准确")

        let fileURL = try unwrap(CaptureSemanticContextFormatter.sanitizeURL("file:///Users/demo/index.html"), "file URL")
        try expectEqual(fileURL, "file:///Users/demo/index.html", "file URL 保留")

        // 长度截断 <= 240 且末尾为 …
        let longPath = String(repeating: "a", count: 300)
        let truncated = try unwrap(CaptureSemanticContextFormatter.sanitizeURL("https://example.com/\(longPath)"), "超长 URL")
        try expectEqual(truncated.count, 240, "超长 URL 应截断到 240 字符")
        try expectTrue(truncated.hasSuffix("…"), "截断末尾应带省略号")

        // 空值 / 非 URL 拒绝
        try expectOptionalEqual(CaptureSemanticContextFormatter.sanitizeURL(nil), nil, "nil -> nil")
        try expectOptionalEqual(CaptureSemanticContextFormatter.sanitizeURL(""), nil, "空串 -> nil")
        try expectOptionalEqual(CaptureSemanticContextFormatter.sanitizeURL("   \n\t "), nil, "纯空白 -> nil")
        try expectOptionalEqual(CaptureSemanticContextFormatter.sanitizeURL("not a url"), nil, "含空格普通文本 -> nil")
        try expectOptionalEqual(CaptureSemanticContextFormatter.sanitizeURL("Error:timeout"), nil, "非 URL 冒号文本 -> nil")
        try expectOptionalEqual(CaptureSemanticContextFormatter.sanitizeURL("/relative/or/local/path"), nil, "裸路径 -> nil")
        try expectOptionalEqual(CaptureSemanticContextFormatter.sanitizeURL("https://"), nil, "无 host https -> nil")
    }

    // MARK: - 2. isSensitiveRole 与 normalizedRole

    static func test2SensitiveRoleAndNormalizedRole() throws {
        print("[TestCaptureSemanticContext] 场景2: isSensitiveRole 与 normalizedRole")

        try expectTrue(CaptureSemanticContextFormatter.isSensitiveRole(axRole: "AXSecureTextField"), "AXSecureTextField 敏感")
        try expectTrue(CaptureSemanticContextFormatter.isSensitiveRole(axRole: "AXTextField", axSubrole: "AXSecureTextField"), "subrole AXSecureTextField 敏感")
        try expectTrue(CaptureSemanticContextFormatter.isSensitiveRole(axRole: "AXPasswordInput"), "含 password 敏感")
        try expectTrue(CaptureSemanticContextFormatter.isSensitiveRole(axRole: "AXTextField", axSubrole: "CustomSecure"), "subrole 含 secure 敏感")
        try expectTrue(!CaptureSemanticContextFormatter.isSensitiveRole(axRole: "AXButton"), "AXButton 非敏感")

        try expectEqual(CaptureSemanticContextFormatter.normalizedRole(axRole: "AXSecureTextField"), "SecureField", "SecureField 映射")
        try expectEqual(CaptureSemanticContextFormatter.normalizedRole(axRole: "AXTextField", axSubrole: "AXSecureTextField"), "SecureField", "subrole 敏感也映射 SecureField")
        try expectEqual(CaptureSemanticContextFormatter.normalizedRole(axRole: "AXCheckBox"), "CheckBox", "CheckBox")
        try expectEqual(CaptureSemanticContextFormatter.normalizedRole(axRole: "AXCheckBox", axSubrole: "AXSwitch"), "Toggle", "Switch -> Toggle")
        try expectEqual(CaptureSemanticContextFormatter.normalizedRole(axRole: "AXTextField"), "TextField", "TextField")
        try expectEqual(CaptureSemanticContextFormatter.normalizedRole(axRole: "AXTextField", axSubrole: "AXSearchField"), "SearchField", "SearchField")
        try expectEqual(CaptureSemanticContextFormatter.normalizedRole(axRole: "AXButton"), "Button", "Button")
        try expectEqual(CaptureSemanticContextFormatter.normalizedRole(axRole: "AXPopUpButton"), "Dropdown", "Dropdown")
        try expectEqual(CaptureSemanticContextFormatter.normalizedRole(axRole: "AXTable"), "Table", "Table")
        try expectEqual(CaptureSemanticContextFormatter.normalizedRole(axRole: "AXGrid"), "Table", "Grid -> Table")
        try expectEqual(CaptureSemanticContextFormatter.normalizedRole(axRole: "AXCustomWidget"), "CustomWidget", "自定义角色剥离 AX 前缀")
        try expectEqual(CaptureSemanticContextFormatter.normalizedRole(axRole: "AX"), "Control", "裸 AX 回落 Control")
        try expectEqual(CaptureSemanticContextFormatter.normalizedRole(axRole: ""), "Control", "空串回落 Control")
    }

    // MARK: - 3. compactControls 匿名过滤、去重、排序优先级、12 条上限与坐标钳位

    static func test3CompactControls() throws {
        print("[TestCaptureSemanticContext] 场景3: compactControls 去噪、去重、排序与上限")

        // 坐标钳位与非有限值回落
        let weirdCoord = CapturedUIControl(role: "TextField", normalizedCenterX: .nan, normalizedCenterY: 1.8)
        try expectEqual(weirdCoord.normalizedCenterX, 0.5, "NaN X 回落 0.5")
        try expectEqual(weirdCoord.normalizedCenterY, 1.0, "超界 Y 钳位 1.0")

        var raw: [CapturedUIControl] = [
            // 低价值匿名控件（应被丢弃）
            CapturedUIControl(role: "Group", label: "   ", identifier: "", normalizedCenterX: 0.5, normalizedCenterY: 0.5),
            CapturedUIControl(role: "Button", label: nil, identifier: nil, normalizedCenterX: 0.2, normalizedCenterY: 0.2),
            CapturedUIControl(role: "Text", label: nil, identifier: nil, normalizedCenterX: 0.3, normalizedCenterY: 0.3),
            // 保留的匿名高信号控件（TextField / sensitive）
            CapturedUIControl(role: "TextField", label: nil, identifier: nil, normalizedCenterX: 0.4, normalizedCenterY: 0.9),
            CapturedUIControl(role: "SecureField", label: nil, identifier: nil, normalizedCenterX: 0.4, normalizedCenterY: 0.6, isSensitive: true),
            // 普通文本标签
            CapturedUIControl(role: "Text", label: "状态说明", identifier: nil, normalizedCenterX: 0.1, normalizedCenterY: 0.1),
            // 结构控件 + id
            CapturedUIControl(role: "Table", label: "结果列表", identifier: "result-table", normalizedCenterX: 0.5, normalizedCenterY: 0.4),
            // 交互控件 + label
            CapturedUIControl(role: "Button", label: "取消", identifier: nil, normalizedCenterX: 0.6, normalizedCenterY: 0.8),
            // 交互控件 + id（最高优先级），且制造近似重复项
            CapturedUIControl(role: "Button", label: "保存配置", identifier: "save-ai-btn", normalizedCenterX: 0.86, normalizedCenterY: 0.54),
            CapturedUIControl(role: "Button", label: "保存配置", identifier: "save-ai-btn", normalizedCenterX: 0.862, normalizedCenterY: 0.542),
        ]

        // 额外塞入超量交互按钮以验证 cap = 12
        for idx in 0..<15 {
            raw.append(CapturedUIControl(
                role: "Button",
                label: "操作 \(idx)",
                identifier: "action-\(idx)",
                normalizedCenterX: 0.1 + Double(idx % 5) * 0.15,
                normalizedCenterY: 0.2 + Double(idx / 5) * 0.2
            ))
        }

        let compacted = CaptureSemanticContextFormatter.compactControls(raw)
        try expectEqual(compacted.count, 12, "默认上限应为 12")

        // 验证所有项均为最高优先级交互控件+id（本次共 16 个不同交互+id）
        try expectTrue(compacted.allSatisfy { $0.role == "Button" && $0.identifier != nil }, "前 12 名应全部是带 id 的交互控件")

        // 单独验证完整排序与去重（不触发截断）
        let smallSet: [CapturedUIControl] = [
            CapturedUIControl(role: "Group", label: nil, identifier: nil, normalizedCenterX: 0.5, normalizedCenterY: 0.5),
            CapturedUIControl(role: "TextField", label: nil, identifier: nil, normalizedCenterX: 0.2, normalizedCenterY: 0.2),
            CapturedUIControl(role: "Text", label: "提示文字", identifier: nil, normalizedCenterX: 0.1, normalizedCenterY: 0.1),
            CapturedUIControl(role: "Heading", label: "设置", identifier: "settings-heading", normalizedCenterX: 0.1, normalizedCenterY: 0.05),
            CapturedUIControl(role: "Button", label: "取消", identifier: nil, normalizedCenterX: 0.3, normalizedCenterY: 0.8),
            CapturedUIControl(role: "SecureField", label: nil, identifier: nil, normalizedCenterX: 0.5, normalizedCenterY: 0.5, isSensitive: true),
            CapturedUIControl(role: "Button", label: "保存", identifier: "save-btn", normalizedCenterX: 0.8, normalizedCenterY: 0.8),
            CapturedUIControl(role: "Button", label: "保存", identifier: "save-btn", normalizedCenterX: 0.81, normalizedCenterY: 0.79),
        ]
        let ranked = CaptureSemanticContextFormatter.compactControls(smallSet)
        try expectEqual(ranked.count, 6, "应过滤 1 个匿名 Group 并去重 1 个重复保存按钮")
        try expectEqual(ranked[0].identifier, "save-btn", "rank 0: interactive + id")
        try expectTrue(ranked[1].isSensitive, "rank 1 (top): SecureField @ y=0.5")
        try expectEqual(ranked[2].label, "取消", "rank 1 (bottom): Button+label @ y=0.8")
        try expectEqual(ranked[3].identifier, "settings-heading", "rank 2: structural + id")
        try expectEqual(ranked[4].label, "提示文字", "rank 3: remaining + label")
        try expectEqual(ranked[5].role, "TextField", "rank 4: anonymous retained TextField")
    }

    // MARK: - 4. formatForMCP

    static func test4FormatForMCP() throws {
        print("[TestCaptureSemanticContext] 场景4: formatForMCP 渲染与长度控制")

        // 空上下文 -> nil
        let empty = CaptureSemanticContextFile()
        try expectTrue(!empty.hasUsefulSignals, "空上下文 hasUsefulSignals 为 false")
        try expectOptionalEqual(CaptureSemanticContextFormatter.formatForMCP(empty), nil, "空上下文返回 nil")

        // 仅含非法 URL -> nil
        let badURLOnly = CaptureSemanticContextFile(pageURL: "not a url")
        try expectOptionalEqual(CaptureSemanticContextFormatter.formatForMCP(badURLOnly), nil, "无效 URL 且无控件返回 nil")

        // 仅 URL
        let urlOnly = CaptureSemanticContextFile(pageURL: "https://example.com/app?token=secret123&tab=main")
        let urlRendered = try unwrap(CaptureSemanticContextFormatter.formatForMCP(urlOnly), "URL-only 应有输出")
        try expectTrue(urlRendered.hasPrefix("desktop_grab_context:\n  page_url: https://example.com/app?token=[REDACTED]&tab=main"), "URL-only 输出正确: \(urlRendered)")
        try expectTrue(!urlRendered.contains("controls:"), "无控件不渲染 controls 段")

        // URL + 控件（含敏感字段标记）
        let rich = CaptureSemanticContextFile(
            sourceApp: "Chrome",
            sourceBundleID: "com.google.Chrome",
            windowTitle: "Settings",
            pageURL: "https://example.com/settings?tab=ai",
            controls: [
                CapturedUIControl(role: "Button", label: "保存配置", identifier: "save-ai-btn", normalizedCenterX: 0.86, normalizedCenterY: 0.54),
                CapturedUIControl(role: "SecureField", label: nil, identifier: "api-key-input", normalizedCenterX: 0.50, normalizedCenterY: 0.30, isSensitive: true),
                CapturedUIControl(role: "TextField", label: "搜索", identifier: nil, normalizedCenterX: 0.20, normalizedCenterY: 0.10),
            ]
        )
        let richText = try unwrap(CaptureSemanticContextFormatter.formatForMCP(rich), "rich context 应有输出")
        try expectTrue(richText.contains("  - Button \"保存配置\" id=save-ai-btn @ (0.86,0.54)"), "标准控件行格式正确: \(richText)")
        try expectTrue(richText.contains("  - SecureField id=api-key-input @ (0.50,0.30) [sensitive]"), "敏感控件省略引号且带 [sensitive]: \(richText)")
        try expectTrue(richText.contains("  - TextField \"搜索\" @ (0.20,0.10)"), "无 id 控件省略 id=: \(richText)")

        // maxCharacters 截断并附 (+N more)
        let manyControls = (0..<12).map { i in
            CapturedUIControl(role: "Button", label: "Action Button Number \(i)", identifier: "action-button-id-\(i)", normalizedCenterX: 0.5, normalizedCenterY: Double(i) / 12.0)
        }
        let largeCtx = CaptureSemanticContextFile(pageURL: "https://example.com/settings", controls: manyControls)
        let capped = try unwrap(CaptureSemanticContextFormatter.formatForMCP(largeCtx, maxCharacters: 220), "截断后仍有输出")
        try expectTrue(capped.count <= 220, "输出长度必须 <= 220，实际 \(capped.count): \(capped)")
        try expectTrue(capped.contains("... (+") && capped.contains("more)"), "截断后应附省略提示: \(capped)")
    }

    // MARK: - 5. HistoryDiskCodec 往返与路径穿越防护

    static func test5HistoryDiskCodecRoundTripAndPathGuard() throws {
        print("[TestCaptureSemanticContext] 场景5: HistoryDiskCodec Sidecar 往返与路径穿越防护")

        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent("snapcut-context-test-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempDir) }

        let id = "2026-12-27T10:00:00Z-grab01"
        let expectedURL = tempDir.appendingPathComponent("\(id).context.json", isDirectory: false)
        try expectEqual(HistoryDiskCodec.semanticContextURL(in: tempDir, id: id), expectedURL, "semanticContextURL 命名规范")

        // 不存在返回 nil
        try expectOptionalEqual(HistoryDiskCodec.decodeSemanticContext(in: tempDir, id: id), nil, "不存在时返回 nil")

        // 写入并解码往返
        let sample = CaptureSemanticContextFile(
            capturedAt: Date(timeIntervalSince1970: 1_798_365_600),
            sourceApp: "Safari",
            sourceBundleID: "com.apple.Safari",
            windowTitle: "Config",
            pageURL: "https://example.com/config",
            controls: [
                CapturedUIControl(role: "Button", rawRole: "AXButton", label: "Save", identifier: "save-btn", normalizedCenterX: 0.75, normalizedCenterY: 0.25),
            ]
        )
        let data = try JSONEncoder().encode(sample)
        try data.write(to: expectedURL)

        let decoded = HistoryDiskCodec.decodeSemanticContext(in: tempDir, id: id)
        try expectOptionalEqual(decoded, sample, "decodeSemanticContext 往返一致")

        // 损坏 JSON 返回 nil
        let corruptID = "corrupt-ctx"
        try Data("{not-json".utf8).write(to: HistoryDiskCodec.semanticContextURL(in: tempDir, id: corruptID))
        try expectOptionalEqual(HistoryDiskCodec.decodeSemanticContext(in: tempDir, id: corruptID), nil, "损坏 JSON 返回 nil")

        // 路径穿越防护
        for badID in ["", ".", "..", "../evil", "a/b", "a\\b"] {
            try expectOptionalEqual(
                HistoryDiskCodec.decodeSemanticContext(in: tempDir, id: badID),
                nil,
                "非法 ID (\(badID)) 必须拒绝读取"
            )
        }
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

    static func unwrap<T>(_ value: T?, _ label: String) throws -> T {
        guard let value else { throw Failure.message("\(label)：期望非 nil，实际 nil") }
        return value
    }

    static func expectTrue(_ condition: Bool, _ label: String) throws {
        guard condition else { throw Failure.message("\(label)：期望 true，实际 false") }
    }

    static func expectEqual<T: Equatable>(_ actual: T, _ expected: T, _ label: String) throws {
        guard actual == expected else {
            throw Failure.message("\(label)：期望 \(expected)，实际 \(actual)")
        }
    }

    static func expectOptionalEqual<T: Equatable>(_ actual: T?, _ expected: T?, _ label: String) throws {
        guard actual == expected else {
            throw Failure.message(
                "\(label)：期望 \(expected.map { "\($0)" } ?? "nil")，实际 \(actual.map { "\($0)" } ?? "nil")"
            )
        }
    }
}
