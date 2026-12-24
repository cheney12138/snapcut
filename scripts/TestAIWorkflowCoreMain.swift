import CoreGraphics
import Foundation

/// AI 工作流核心领域模型纯 Core 验证入口。
/// 由 `scripts/test-ai-workflow-core.sh` 在 Release (-O) + Debug (-Onone) 双口径下以 Swift 6 编译运行。
@main
struct TestAIWorkflowCoreMain {
    static func main() {
        do {
            try test1AIExportPolicyResolveAndTokens()
            try test2AIExportPolicyResolveCropRect()
            try test3AIExportPolicyShortFilename()
            try test4TUIPathTemplateFormatting()
            try test5AgentHostRegistryRulesAndResolution()
            try test6AIWorkflowSettingsCodableAndSanitization()
            try test7AIExportPolicyTallImageSlicing()
            try test8AIExportPolicySingleImageDelivery()
            try test9AgentChatInputSelector()
            print("[TestAIWorkflowCore] ALL PASS ✅")
        } catch {
            print("[TestAIWorkflowCore] FAILED ❌: \(error)")
            exit(1)
        }
    }

    // MARK: - 场景 1：AIExportPolicy.resolve 与 Token 估算

    static func test1AIExportPolicyResolveAndTokens() throws {
        print("[TestAIWorkflowCore] 场景1: AIExportPolicy.resolve 与 Token 估算")

        try expectEqual(AIImageQualityTier.standard.displayName, "标准 1568px", "standard 名称")
        try expectEqual(AIImageQualityTier.compact.displayName, "极省 1024px", "compact 名称")
        try expectEqual(AIImageQualityTier.standard.maxLongEdge, 1568, "standard 长边")
        try expectEqual(AIImageQualityTier.compact.maxLongEdge, 1024, "compact 长边")
        try expectEqual(AIImageQualityTier.standard.maxTotalPixels, 1_150_000, "standard 像素上限")
        try expectEqual(AIImageQualityTier.compact.maxTotalPixels, 550_000, "compact 像素上限")
        try expectApprox(AIImageQualityTier.standard.jpegQuality, 0.82, "standard JPEG 质量")
        try expectApprox(AIImageQualityTier.compact.jpegQuality, 0.74, "compact JPEG 质量")

        // Retina 2x 大图 (3400x2000)
        let std3400 = AIExportPolicy.resolve(pixelWidth: 3400, pixelHeight: 2000, tier: .standard)
        try expectTrue(std3400.needsDownscale, "3400x2000 standard 需降采样")
        try expectTrue(max(std3400.targetWidth, std3400.targetHeight) <= 1568, "3400x2000 standard 长边 <= 1568")
        try expectTrue(std3400.targetWidth * std3400.targetHeight <= 1_150_000, "3400x2000 standard 像素 <= 1.15MP")
        try expectEqual(std3400.preferPNG, false, "3400x2000 standard 用 JPEG")
        try expectApprox(std3400.jpegQuality, 0.82, "3400x2000 standard 质量")

        let cmp3400 = AIExportPolicy.resolve(pixelWidth: 3400, pixelHeight: 2000, tier: .compact)
        try expectTrue(cmp3400.needsDownscale, "3400x2000 compact 需降采样")
        try expectTrue(max(cmp3400.targetWidth, cmp3400.targetHeight) <= 1024, "3400x2000 compact 长边 <= 1024")
        try expectTrue(cmp3400.targetWidth * cmp3400.targetHeight <= 550_000, "3400x2000 compact 像素 <= 0.55MP（触发向下取整不超标）")

        // Retina 2x 大图 (2880x1800)
        let std2880 = AIExportPolicy.resolve(pixelWidth: 2880, pixelHeight: 1800, tier: .standard)
        try expectTrue(std2880.needsDownscale, "2880x1800 standard 需降采样")
        try expectTrue(max(std2880.targetWidth, std2880.targetHeight) <= 1568, "2880x1800 standard 长边 <= 1568")
        try expectTrue(std2880.targetWidth * std2880.targetHeight <= 1_150_000, "2880x1800 standard 像素 <= 1.15MP")

        let cmp2880 = AIExportPolicy.resolve(pixelWidth: 2880, pixelHeight: 1800, tier: .compact)
        try expectTrue(cmp2880.needsDownscale, "2880x1800 compact 需降采样")
        try expectTrue(max(cmp2880.targetWidth, cmp2880.targetHeight) <= 1024, "2880x1800 compact 长边 <= 1024")
        try expectTrue(cmp2880.targetWidth * cmp2880.targetHeight <= 550_000, "2880x1800 compact 像素 <= 0.55MP")

        // 小图绝不放大
        let smallStrip = AIExportPolicy.resolve(pixelWidth: 400, pixelHeight: 120, tier: .standard)
        try expectEqual(smallStrip.targetWidth, 400, "400x120 宽不放大")
        try expectEqual(smallStrip.targetHeight, 120, "400x120 高不放大")
        try expectEqual(smallStrip.needsDownscale, false, "400x120 不降采样")
        try expectEqual(smallStrip.preferPNG, true, "400x120 窄高 < 160 走 PNG")

        let smallBox = AIExportPolicy.resolve(pixelWidth: 600, pixelHeight: 500, tier: .compact)
        try expectEqual(smallBox.targetWidth, 600, "600x500 宽不放大")
        try expectEqual(smallBox.targetHeight, 500, "600x500 高不放大")
        try expectEqual(smallBox.needsDownscale, false, "600x500 不降采样")
        try expectEqual(smallBox.preferPNG, false, "600x500 走 JPEG")

        // 极窄细条
        let wideBanner = AIExportPolicy.resolve(pixelWidth: 1200, pixelHeight: 120, tier: .standard)
        try expectEqual(wideBanner.targetWidth, 1200, "1200x120 不降采样")
        try expectEqual(wideBanner.targetHeight, 120, "1200x120 高度保持 120")
        try expectEqual(wideBanner.preferPNG, true, "1200x120 高度 < 160 保留无损 PNG")

        let tallSidebar = AIExportPolicy.resolve(pixelWidth: 320, pixelHeight: 600, tier: .standard)
        try expectEqual(tallSidebar.targetWidth, 320, "320x600 宽度保持 320")
        try expectEqual(tallSidebar.targetHeight, 600, "320x600 高度保持 600")
        try expectEqual(tallSidebar.preferPNG, true, "320x600 宽度 < 400 保留无损 PNG")

        // 超大正正方形 (2000x2000) 受 maxTotalPixels 约束而非仅长边 1568
        let squareStd = AIExportPolicy.resolve(pixelWidth: 2000, pixelHeight: 2000, tier: .standard)
        try expectTrue(squareStd.targetWidth <= 1072 && squareStd.targetHeight <= 1072, "2000x2000 standard 受总像素约束约 1072x1072")
        try expectTrue(squareStd.targetWidth * squareStd.targetHeight <= 1_150_000, "2000x2000 standard 总像素 <= 1.15MP")

        let squareCmp = AIExportPolicy.resolve(pixelWidth: 2000, pixelHeight: 2000, tier: .compact)
        try expectTrue(squareCmp.targetWidth <= 741 && squareCmp.targetHeight <= 741, "2000x2000 compact 受总像素约束约 741x741")
        try expectTrue(squareCmp.targetWidth * squareCmp.targetHeight <= 550_000, "2000x2000 compact 总像素 <= 0.55MP")

        // 非法 0 / 负尺寸兜底
        let invalid = AIExportPolicy.resolve(pixelWidth: 0, pixelHeight: -42, tier: .standard)
        try expectEqual(invalid.targetWidth, 1, "0 宽兜底为 1")
        try expectEqual(invalid.targetHeight, 1, "负高兜底为 1")
        try expectEqual(invalid.needsDownscale, false, "1x1 不降采样")
        try expectEqual(invalid.preferPNG, true, "1x1 保留 PNG")
        try expectEqual(invalid.estimatedTokens, 1, "1x1 Token 至少为 1")

        // Token 估算口径
        try expectEqual(AIExportPolicy.estimateTokens(width: 1, height: 1), 1, "极小图 Token = 1")
        try expectEqual(AIExportPolicy.estimateTokens(width: 750, height: 1), 1, "750 像素整除 Token = 1")
        try expectEqual(AIExportPolicy.estimateTokens(width: 751, height: 1), 2, "751 像素向上取整 Token = 2")
        try expectEqual(AIExportPolicy.estimateTokens(width: 1500, height: 1000), 2000, "1.5MP Token = 2000")
        try expectEqual(AIExportPolicy.estimateTokens(width: -10, height: 0), 1, "非法负尺寸 Token = 1")
    }

    // MARK: - 场景 2：AIExportPolicy.resolveCropRect

    static func test2AIExportPolicyResolveCropRect() throws {
        print("[TestAIWorkflowCore] 场景2: AIExportPolicy.resolveCropRect")

        let normal = AIExportPolicy.resolveCropRect(
            normalized: CGRect(x: 0.1, y: 0.2, width: 0.5, height: 0.4),
            pixelWidth: 1000,
            pixelHeight: 800
        )
        try expectEqual(normal, CGRect(x: 100, y: 160, width: 500, height: 320), "正常归一化裁切框")

        // 越界钳制
        let clamped = AIExportPolicy.resolveCropRect(
            normalized: CGRect(x: -0.2, y: 0.8, width: 0.5, height: 0.5),
            pixelWidth: 1000,
            pixelHeight: 800
        )
        try expectEqual(clamped, CGRect(x: 0, y: 640, width: 300, height: 160), "左右上下越界安全钳制在图像内")

        // 极小框保底 >= 16x16 且不越界
        let tinyNearEdge = AIExportPolicy.resolveCropRect(
            normalized: CGRect(x: 0.995, y: 0.995, width: 0.002, height: 0.002),
            pixelWidth: 1000,
            pixelHeight: 800
        )
        try expectEqual(tinyNearEdge, CGRect(x: 984, y: 784, width: 16, height: 16), "靠边缘极小框保底 16x16 且贴合边界")

        // 原图小于 16x16 时保底 min(16, safeW) x min(16, safeH)
        let smallImage = AIExportPolicy.resolveCropRect(
            normalized: CGRect(x: 0.2, y: 0.2, width: 0.1, height: 0.1),
            pixelWidth: 10,
            pixelHeight: 12
        )
        try expectEqual(smallImage, CGRect(x: 0, y: 0, width: 10, height: 12), "小图保底 min(16, safeW) x min(16, safeH)")
    }

    // MARK: - 场景 3：AIExportPolicy.shortFilename

    static func test3AIExportPolicyShortFilename() throws {
        print("[TestAIWorkflowCore] 场景3: AIExportPolicy.shortFilename")

        try expectEqual(AIExportPolicy.shortFilename(prefix: "s", sequence: 42, isPNG: false), "s042.jpg", "s042.jpg")
        try expectEqual(AIExportPolicy.shortFilename(prefix: "sb", sequence: 12, isPNG: false), "sb012.jpg", "sb012.jpg")
        try expectEqual(AIExportPolicy.shortFilename(prefix: "c", sequence: 3, isPNG: true), "c003.png", "c003.png")

        // 前缀清洗与截断
        try expectEqual(AIExportPolicy.shortFilename(prefix: "s-b!9", sequence: 7, isPNG: false), "sb007.jpg", "过滤非 ASCII 字母数字并最多保留 2 字符")
        try expectEqual(AIExportPolicy.shortFilename(prefix: "截图@#", sequence: 1, isPNG: true), "s001.png", "无有效 ASCII 字符回落 s")
        try expectEqual(AIExportPolicy.shortFilename(prefix: "", sequence: 999, isPNG: false), "s999.jpg", "空前缀回落 s，999 不截断")

        // 超 999 回绕
        try expectEqual(AIExportPolicy.shortFilename(prefix: "s", sequence: 1000, isPNG: false), "s001.jpg", "1000 回绕为 001")
        try expectEqual(AIExportPolicy.shortFilename(prefix: "s", sequence: 1005, isPNG: true), "s006.png", "1005 回绕为 006")
        try expectEqual(AIExportPolicy.shortFilename(prefix: "s", sequence: 0, isPNG: false), "s001.jpg", "0 兜底为 001")
    }

    // MARK: - 场景 4：TUIPathTemplate 格式化

    static func test4TUIPathTemplateFormatting() throws {
        print("[TestAIWorkflowCore] 场景4: TUIPathTemplate 格式化")

        try expectEqual(TUIPathTemplate.barePath.displayName, "纯路径 {path}", "barePath 名称")
        try expectEqual(TUIPathTemplate.atReference.displayName, "@引用 @{path}", "atReference 名称")

        try expectEqual(TUIPathTemplate.barePath.format(path: "/tmp/s001.jpg"), "/tmp/s001.jpg ", "barePath 单路径")
        try expectEqual(TUIPathTemplate.atReference.format(path: "/tmp/s001.jpg"), "@/tmp/s001.jpg ", "atReference 单路径")

        try expectEqual(
            TUIPathTemplate.barePath.format(paths: ["/tmp/a.jpg", "", "  ", "/tmp/b.png"]),
            "/tmp/a.jpg /tmp/b.png ",
            "barePath 多路径过滤空串并单空格拼接+尾空格"
        )
        try expectEqual(
            TUIPathTemplate.atReference.format(paths: ["/tmp/a.jpg", "", "/tmp/b.png"]),
            "@/tmp/a.jpg @/tmp/b.png ",
            "atReference 多路径过滤空串并单空格拼接+尾空格"
        )
        try expectEqual(TUIPathTemplate.barePath.format(paths: []), "", "空数组返回空串")
        try expectEqual(TUIPathTemplate.atReference.format(paths: ["", "   "]), "", "全空串返回空串")
    }

    // MARK: - 场景 5：AgentHostRegistry 规则与宿主解析

    static func test5AgentHostRegistryRulesAndResolution() throws {
        print("[TestAIWorkflowCore] 场景5: AgentHostRegistry 规则合并与首选宿主解析")

        // 内置 16 条规则检查
        let builtIn = AgentHostRegistry.builtInRules
        try expectEqual(builtIn.count, 16, "内置规则总数 16 条")
        try expectOptionalEqual(
            AgentHostRegistry.rule(for: "com.google.antigravity", rules: builtIn)?.mode,
            .guiImage,
            "Antigravity 为 GUI"
        )
        try expectOptionalEqual(
            AgentHostRegistry.rule(for: "dev.herdr.app", rules: builtIn)?.mode,
            .tuiFilePath,
            "Herdr 为 TUI"
        )
        try expectOptionalEqual(
            AgentHostRegistry.rule(for: "com.openai.codex", rules: builtIn)?.mode,
            .guiImage,
            "Codex 为 GUI"
        )
        try expectOptionalEqual(
            AgentHostRegistry.rule(for: "com.zacharyzhang.elyterminal", rules: builtIn)?.mode,
            .tuiFilePath,
            "ELYTerminal 为 TUI"
        )

        // 大小写不敏感查找
        try expectOptionalEqual(
            AgentHostRegistry.rule(for: "COM.GOOGLE.ANTIGRAVITY", rules: builtIn)?.displayName,
            "Antigravity",
            "大小写不敏感匹配内置规则"
        )

        // 用户覆写模式与禁用生效 + 自定义规则去重
        let overrides: [AgentHostRule] = [
            AgentHostRule(bundleIdentifier: "COM.OPENAI.CODEX", displayName: "Codex TUI", mode: .tuiFilePath, isEnabled: true, isBuiltIn: false),
            AgentHostRule(bundleIdentifier: "dev.herdr.app", displayName: "Herdr", mode: .tuiFilePath, isEnabled: false),
            AgentHostRule(bundleIdentifier: "   ", displayName: "Blank", mode: .guiImage),
            AgentHostRule(bundleIdentifier: "com.custom.agent", displayName: "Custom V1", mode: .guiImage),
            AgentHostRule(bundleIdentifier: "COM.CUSTOM.AGENT", displayName: "Custom V2", mode: .tuiFilePath),
        ]
        let merged = AgentHostRegistry.mergedRules(userOverrides: overrides)
        try expectEqual(merged.count, 17, "16 条内置 + 1 条去重后自定义规则")

        let codexRule = AgentHostRegistry.rule(for: "com.openai.codex", rules: merged)
        try expectOptionalEqual(codexRule?.mode, .tuiFilePath, "用户覆写模式生效")
        try expectOptionalEqual(codexRule?.displayName, "Codex TUI", "用户覆写名称生效")
        try expectOptionalEqual(codexRule?.isBuiltIn, true, "命中内置项保持 isBuiltIn = true")

        let herdrRule = AgentHostRegistry.rule(for: "dev.herdr.app", rules: merged)
        try expectOptionalEqual(herdrRule?.isEnabled, false, "用户禁用内置项生效")

        let customRule = AgentHostRegistry.rule(for: "com.custom.agent", rules: merged)
        try expectOptionalEqual(customRule?.displayName, "Custom V2", "自定义去重后者覆写前者")
        try expectOptionalEqual(customRule?.mode, .tuiFilePath, "自定义去重模式更新")
        try expectOptionalEqual(customRule?.isBuiltIn, false, "自定义规则 isBuiltIn = false")

        // 活跃栈按时间降序选栈顶 + 已退出进程自动剔除
        let t1 = Date(timeIntervalSince1970: 1000)
        let t2 = Date(timeIntervalSince1970: 2000)
        let t3 = Date(timeIntervalSince1970: 3000)

        let stack: [ActiveAgentHost] = [
            ActiveAgentHost(bundleIdentifier: "com.google.antigravity", displayName: "Old Name", mode: .tuiFilePath, lastActivatedAt: t1),
            ActiveAgentHost(bundleIdentifier: "com.todesktop.230313mzl4w4u92", displayName: "Cursor", mode: .guiImage, lastActivatedAt: t3),
            ActiveAgentHost(bundleIdentifier: "COM.OPENAI.CODEX", displayName: "Codex", mode: .guiImage, lastActivatedAt: t2),
        ]
        // Cursor (t3) 已退出，仅 Antigravity、Codex、Terminal、Herdr(已禁用) 在运行
        let running: Set<String> = [
            "com.google.antigravity",
            "com.openai.codex",
            "com.apple.Terminal",
            "dev.herdr.app",
        ]

        let active = AgentHostRegistry.activeHosts(
            activationStack: stack,
            runningBundleIDs: running,
            rules: merged
        )
        try expectEqual(active.count, 3, "剔除已退出 Cursor 和已禁用 Herdr，保留 3 个在线启用宿主")
        try expectEqual(active[0].bundleIdentifier, "com.openai.codex", "栈顶应为 t2 的 Codex")
        try expectEqual(active[0].displayName, "Codex TUI", "activeHosts 应使用 rules 最新 displayName 刷新")
        try expectEqual(active[0].mode, .tuiFilePath, "activeHosts 应使用 rules 最新 mode 刷新")
        try expectEqual(active[1].bundleIdentifier, "com.google.antigravity", "次席为 t1 的 Antigravity")
        try expectEqual(active[1].displayName, "Antigravity", "Antigravity 使用规则名称刷新")
        try expectEqual(active[1].mode, .guiImage, "Antigravity 使用规则模式刷新")
        try expectEqual(active[2].bundleIdentifier, "com.apple.Terminal", "未入栈的在线宿主补充在末尾")
        try expectEqual(active[2].lastActivatedAt, .distantPast, "未入栈宿主时间戳为 .distantPast")

        // pinnedBundleID 优先（大小写不敏感）
        let preferredPinned = AgentHostRegistry.resolvePreferredHost(
            activationStack: stack,
            runningBundleIDs: running,
            pinnedBundleID: "COM.APPLE.TERMINAL",
            rules: merged
        )
        try expectOptionalEqual(preferredPinned?.bundleIdentifier, "com.apple.Terminal", "pinnedBundleID 在线且启用时优先返回")
        try expectOptionalEqual(preferredPinned?.lastActivatedAt, .distantPast, "未入栈的 pinned 宿主时间戳为 .distantPast")

        let preferredPinnedInStack = AgentHostRegistry.resolvePreferredHost(
            activationStack: stack,
            runningBundleIDs: running,
            pinnedBundleID: "com.google.antigravity",
            rules: merged
        )
        try expectOptionalEqual(preferredPinnedInStack?.lastActivatedAt, t1, "已入栈的 pinned 宿主复用栈中时间戳")

        // pinned 已退出时回落栈顶
        let preferredFallback = AgentHostRegistry.resolvePreferredHost(
            activationStack: stack,
            runningBundleIDs: running,
            pinnedBundleID: "com.todesktop.230313mzl4w4u92",
            rules: merged
        )
        try expectOptionalEqual(preferredFallback?.bundleIdentifier, "com.openai.codex", "pinned 宿主已退出时回落活跃栈顶")

        // 栈空时降级在线规则
        let emptyStackPreferred = AgentHostRegistry.resolvePreferredHost(
            activationStack: [],
            runningBundleIDs: ["com.apple.terminal"],
            pinnedBundleID: nil,
            rules: merged
        )
        try expectOptionalEqual(emptyStackPreferred?.bundleIdentifier, "com.apple.Terminal", "激活栈空时降级到在线启用规则（大小写不敏感）")
    }

    // MARK: - 场景 6：AIWorkflowSettings 解码与清洗

    static func test6AIWorkflowSettingsCodableAndSanitization() throws {
        print("[TestAIWorkflowCore] 场景6: AIWorkflowSettings 缺省解码、全字段往返与清洗")

        // 空 JSON {} 缺省解码
        let emptyData = Data("{}".utf8)
        let fromEmpty = try JSONDecoder().decode(AIWorkflowSettings.self, from: emptyData)
        try expectEqual(fromEmpty, AIWorkflowSettings.default, "空 JSON {} 解码为默认值")

        // 解码时非法 storyboardDefaultFrameCount 收敛
        let badFrameJSON = Data(#"{"storyboardDefaultFrameCount": 12}"#.utf8)
        let fromBadFrame = try JSONDecoder().decode(AIWorkflowSettings.self, from: badFrameJSON)
        try expectEqual(fromBadFrame.storyboardDefaultFrameCount, 6, "解码非法帧数 12 收敛为 6")

        // 全字段往返
        let custom = AIWorkflowSettings(
            defaultTier: .compact,
            showToolbarButton: false,
            autoPasteAfterActivate: false,
            preserveClipboardAfterAutoPaste: false,
            tuiPathTemplate: .atReference,
            hostOverrides: [
                AgentHostRule(bundleIdentifier: "com.custom.ai", displayName: "CustomAI", mode: .tuiFilePath, isEnabled: true, isBuiltIn: false)
            ],
            storyboardDefaultFrameCount: 8,
            storyboardShowClickMarker: false,
            storyboardIncludeTimelineInTUI: true,
            includeAnnotationManifestInPush: true,
            mcpEnabled: true,
            translationTargetLanguage: "en"
        )
        let encoded = try JSONEncoder().encode(custom)
        let decoded = try JSONDecoder().decode(AIWorkflowSettings.self, from: encoded)
        try expectEqual(decoded, custom, "全字段 Codable 往返一致")
        try expectEqual(AIWorkflowSettings.default.preserveClipboardAfterAutoPaste, true, "默认开启不污染剪贴板（自动还原）")
        try expectEqual(AIWorkflowSettings.default.optimizeClipboardAndDrag, true, "默认开启常规复制/拖拽 AI 瘦身优化")

        // 旧 JSON 缺失 optimizeClipboardAndDrag 字段时安全回落为 true
        let legacyJSON = Data(#"{"defaultTier":"compact","mcpEnabled":true}"#.utf8)
        let fromLegacy = try JSONDecoder().decode(AIWorkflowSettings.self, from: legacyJSON)
        try expectEqual(fromLegacy.defaultTier, .compact, "旧 JSON 保留 defaultTier")
        try expectEqual(fromLegacy.mcpEnabled, true, "旧 JSON 保留 mcpEnabled")
        try expectEqual(fromLegacy.optimizeClipboardAndDrag, true, "旧 JSON 缺失 optimizeClipboardAndDrag 时兼容回落 true")

        // optimizeClipboardAndDrag = false 往返
        let disabledOpt = AIWorkflowSettings(optimizeClipboardAndDrag: false)
        let disabledOptDecoded = try JSONDecoder().decode(
            AIWorkflowSettings.self,
            from: try JSONEncoder().encode(disabledOpt)
        )
        try expectEqual(disabledOptDecoded.optimizeClipboardAndDrag, false, "optimizeClipboardAndDrag=false Codable 往返一致")

        // sanitized() 帧数合法化与重复 hostOverride 去重
        let dirty = AIWorkflowSettings(
            defaultTier: .standard,
            hostOverrides: [
                AgentHostRule(bundleIdentifier: "  ", displayName: "Empty", mode: .guiImage),
                AgentHostRule(bundleIdentifier: "com.foo.bar", displayName: "Foo1", mode: .guiImage, isEnabled: true),
                AgentHostRule(bundleIdentifier: "COM.FOO.BAR", displayName: "Foo2", mode: .tuiFilePath, isEnabled: false),
                AgentHostRule(bundleIdentifier: "dev.baz.app", displayName: "Baz", mode: .tuiFilePath, isEnabled: true),
            ],
            storyboardDefaultFrameCount: 5,
            translationTargetLanguage: "   "
        )
        let clean = dirty.sanitized()
        try expectEqual(clean.storyboardDefaultFrameCount, 6, "sanitized() 将非法帧数 5 收敛为 6")
        try expectEqual(clean.hostOverrides.count, 2, "sanitized() 过滤空 ID 并按小写去重")
        try expectEqual(clean.hostOverrides[0].bundleIdentifier, "COM.FOO.BAR", "后者覆写前者")
        try expectEqual(clean.hostOverrides[0].displayName, "Foo2", "后者名称覆写前者")
        try expectEqual(clean.hostOverrides[0].mode, .tuiFilePath, "后者模式覆写前者")
        try expectEqual(clean.hostOverrides[0].isEnabled, false, "后者启用状态覆写前者")
        try expectEqual(clean.hostOverrides[1].bundleIdentifier, "dev.baz.app", "保留其余规则")
        try expectEqual(clean.translationTargetLanguage, "zh-Hans", "空白语言回落默认 zh-Hans")
    }

    // MARK: - 场景 7：超长竖图自动分段切片规划

    static func test7AIExportPolicyTallImageSlicing() throws {
        print("[TestAIWorkflowCore] 场景7: AIExportPolicy.planTallImageSlices")

        func assertFullCoverageWithPositiveOverlap(
            _ plan: AITallImageSlicePlan,
            width: Int,
            height: Int,
            tier: AIImageQualityTier,
            label: String
        ) throws {
            try expectTrue(plan.isSliced, "\(label) 应触发切片")
            try expectTrue(!plan.cropRects.isEmpty, "\(label) 切片列表非空")
            try expectEqual(plan.cropRects.first?.minY, 0, "\(label) 首片贴顶 minY == 0")
            try expectEqual(plan.cropRects.last?.maxY, CGFloat(height), "\(label) 末片贴底 maxY == \(height)")

            var expectedTokens = 0
            for (idx, rect) in plan.cropRects.enumerated() {
                try expectEqual(rect.origin.x, 0, "\(label) 第 \(idx) 片 x == 0")
                try expectEqual(rect.width, CGFloat(width), "\(label) 第 \(idx) 片宽度保持 \(width)")
                try expectTrue(rect.height >= 1, "\(label) 第 \(idx) 片高度 >= 1")
                if idx > 0 {
                    let prev = plan.cropRects[idx - 1]
                    try expectTrue(rect.minY < prev.maxY, "\(label) 相邻切片 \(idx - 1) 与 \(idx) 存在正重叠")
                }
                expectedTokens += AIExportPolicy.resolve(
                    pixelWidth: Int(rect.width),
                    pixelHeight: Int(rect.height),
                    tier: tier
                ).estimatedTokens
            }
            try expectEqual(plan.totalEstimatedTokens, expectedTokens, "\(label) 预计总 Token 等于各片累加")
        }

        // 1. 横图、方图与温和竖图不切片
        let nonSlicedCases: [(Int, Int, AIImageQualityTier, String)] = [
            (2400, 1200, .standard, "2400x1200 横图"),
            (2000, 2000, .standard, "2000x2000 方图"),
            (1400, 2100, .standard, "1400x2100 温和竖图"),
            (1600, 2800, .standard, "1600x2800 温和竖图"),
        ]
        for (w, h, tier, name) in nonSlicedCases {
            let plan = AIExportPolicy.planTallImageSlices(pixelWidth: w, pixelHeight: h, tier: tier)
            try expectEqual(plan.isSliced, false, "\(name) 不切片")
            try expectEqual(plan.cropRects.count, 1, "\(name) 仅返回 1 张整图")
            try expectEqual(plan.cropRects[0], CGRect(x: 0, y: 0, width: w, height: h), "\(name) 整图尺寸一致")
            try expectEqual(
                plan.totalEstimatedTokens,
                AIExportPolicy.resolve(pixelWidth: w, pixelHeight: h, tier: tier).estimatedTokens,
                "\(name) Token 与整图 resolve 一致"
            )
        }

        // 2. 4 屏超长竖图 (1400x5600 standard) -> 切为 3 段，每段 resolve 后宽度 >= 720
        let fourScreen = AIExportPolicy.planTallImageSlices(pixelWidth: 1400, pixelHeight: 5600, tier: .standard)
        try expectEqual(fourScreen.cropRects.count, 3, "1400x5600 standard 切为 3 段")
        try assertFullCoverageWithPositiveOverlap(fourScreen, width: 1400, height: 5600, tier: .standard, label: "1400x5600 standard")
        for (idx, rect) in fourScreen.cropRects.enumerated() {
            let sliceSpec = AIExportPolicy.resolve(pixelWidth: Int(rect.width), pixelHeight: Int(rect.height), tier: .standard)
            try expectTrue(sliceSpec.targetWidth >= 720, "1400x5600 standard 第 \(idx) 段输出宽度 \(sliceSpec.targetWidth) >= 720")
        }

        // 3. compact 档位超长图 (1400x4200 compact)
        let compactTall = AIExportPolicy.planTallImageSlices(pixelWidth: 1400, pixelHeight: 4200, tier: .compact)
        try assertFullCoverageWithPositiveOverlap(compactTall, width: 1400, height: 4200, tier: .compact, label: "1400x4200 compact")

        // 4. 窄侧栏图边界：500x1800 不切，500x4000 切
        let narrowNoSlice = AIExportPolicy.planTallImageSlices(pixelWidth: 500, pixelHeight: 1800, tier: .standard)
        try expectEqual(narrowNoSlice.isSliced, false, "500x1800 standard 缩后 >= 72% 不切片")
        try expectEqual(narrowNoSlice.cropRects.count, 1, "500x1800 standard 仅 1 段")

        let narrowSliced = AIExportPolicy.planTallImageSlices(pixelWidth: 500, pixelHeight: 4000, tier: .standard)
        try assertFullCoverageWithPositiveOverlap(narrowSliced, width: 500, height: 4000, tier: .standard, label: "500x4000 standard")

        // 5. 极端超长图 (1000x20000) 受 maxSlices == 8 上限约束且完整覆盖 [0, 20000]
        let extremeTall = AIExportPolicy.planTallImageSlices(pixelWidth: 1000, pixelHeight: 20000, tier: .standard)
        try expectEqual(extremeTall.cropRects.count, 8, "1000x20000 受 maxSlices == 8 上限约束")
        try assertFullCoverageWithPositiveOverlap(extremeTall, width: 1000, height: 20000, tier: .standard, label: "1000x20000 standard")

        // 6. 非法尺寸安全降级为 1 段不崩溃
        let zeroSize = AIExportPolicy.planTallImageSlices(pixelWidth: 0, pixelHeight: 0, tier: .standard)
        try expectEqual(zeroSize.isSliced, false, "0x0 不切片")
        try expectEqual(zeroSize.cropRects, [CGRect(x: 0, y: 0, width: 1, height: 1)], "0x0 安全钳制为 1x1")

        let negativeWidth = AIExportPolicy.planTallImageSlices(pixelWidth: -10, pixelHeight: 5000, tier: .standard)
        try expectEqual(negativeWidth.isSliced, false, "-10x5000 安全降级为不切片")
        try expectEqual(negativeWidth.cropRects, [CGRect(x: 0, y: 0, width: 1, height: 5000)], "-10x5000 安全钳制为 1x5000")
    }

    // MARK: - 场景 8：AIExportPolicy.resolveForSingleImageDelivery

    static func test8AIExportPolicySingleImageDelivery() throws {
        print("[TestAIWorkflowCore] 场景8: AIExportPolicy.resolveForSingleImageDelivery")

        // 1. 普通 Retina 大图走标准 resolve：长边 <= 1568 / 1024
        let normalRetina = AIExportPolicy.resolveForSingleImageDelivery(
            pixelWidth: 3400,
            pixelHeight: 2000,
            tier: .standard
        )
        let expectedNormal = AIExportPolicy.resolve(pixelWidth: 3400, pixelHeight: 2000, tier: .standard)
        try expectEqual(normalRetina, expectedNormal, "普通 Retina 大图与 resolve 一致")
        try expectTrue(max(normalRetina.targetWidth, normalRetina.targetHeight) <= 1568, "普通大图 standard 长边 <= 1568")

        let normalCompact = AIExportPolicy.resolveForSingleImageDelivery(
            pixelWidth: 2880,
            pixelHeight: 1800,
            tier: .compact
        )
        try expectTrue(max(normalCompact.targetWidth, normalCompact.targetHeight) <= 1024, "普通大图 compact 长边 <= 1024")

        // 2. 超长竖图 (1400x5600) 保持可读宽度，不被压成 392px 细面条
        let tall1400 = AIExportPolicy.resolveForSingleImageDelivery(
            pixelWidth: 1400,
            pixelHeight: 5600,
            tier: .standard
        )
        try expectEqual(tall1400.targetWidth, 1400, "1400x5600 standard 保持宽度 1400（不压扁成 392px）")
        try expectEqual(tall1400.targetHeight, 5600, "1400x5600 standard 保持高度 5600")
        try expectEqual(tall1400.needsDownscale, false, "1400 <= 1568 不需要缩放")
        try expectEqual(tall1400.preferPNG, false, "宽度 >= 400 走 JPEG")

        // 3. 更宽的超长竖图 (2400x9600) 按 maxLongEdge 等比缩宽至 1568 / 1024
        let wideTallStd = AIExportPolicy.resolveForSingleImageDelivery(
            pixelWidth: 2400,
            pixelHeight: 9600,
            tier: .standard
        )
        try expectEqual(wideTallStd.targetWidth, 1568, "2400x9600 standard 宽度按 1568 缩放")
        try expectEqual(wideTallStd.targetHeight, 6272, "2400x9600 standard 高度等比缩放为 6272")
        try expectEqual(wideTallStd.needsDownscale, true, "2400x9600 standard 触发降采样")
        try expectEqual(wideTallStd.preferPNG, false, "2400x9600 standard 走 JPEG")

        let wideTallCmp = AIExportPolicy.resolveForSingleImageDelivery(
            pixelWidth: 2400,
            pixelHeight: 9600,
            tier: .compact
        )
        try expectEqual(wideTallCmp.targetWidth, 1024, "2400x9600 compact 宽度按 1024 缩放")
        try expectEqual(wideTallCmp.targetHeight, 4096, "2400x9600 compact 高度等比缩放为 4096")
        try expectEqual(wideTallCmp.needsDownscale, true, "2400x9600 compact 触发降采样")

        // 4. 极窄超长图 (320x3200) 保留无损 PNG
        let narrowTall = AIExportPolicy.resolveForSingleImageDelivery(
            pixelWidth: 320,
            pixelHeight: 3200,
            tier: .standard
        )
        try expectEqual(narrowTall.targetWidth, 320, "320x3200 保持宽度 320")
        try expectEqual(narrowTall.preferPNG, true, "320 < 400 保留无损 PNG")

        // 5. AgentHostRegistry.isEnabledAgentHost 白名单判定（仅已启用 Agent 宿主返回 true）
        let hostRules = AgentHostRegistry.mergedRules(userOverrides: [
            AgentHostRule(bundleIdentifier: "com.openai.chat", displayName: "ChatGPT", mode: .guiImage, isEnabled: false),
            AgentHostRule(bundleIdentifier: "com.custom.enabled.agent", displayName: "CustomAgent", mode: .guiImage, isEnabled: true),
        ])
        try expectEqual(
            AgentHostRegistry.isEnabledAgentHost(bundleIdentifier: "com.google.antigravity", rules: hostRules),
            true,
            "内置启用 GUI 宿主 Antigravity 返回 true"
        )
        try expectEqual(
            AgentHostRegistry.isEnabledAgentHost(bundleIdentifier: "COM.GOOGLE.ANTIGRAVITY", rules: hostRules),
            true,
            "大小写不敏感匹配内置启用 GUI 宿主"
        )
        try expectEqual(
            AgentHostRegistry.isEnabledAgentHost(bundleIdentifier: "dev.herdr.app", rules: hostRules),
            true,
            "内置启用 TUI 宿主 Herdr 返回 true"
        )
        try expectEqual(
            AgentHostRegistry.isEnabledAgentHost(bundleIdentifier: "com.openai.chat", rules: hostRules),
            false,
            "通过 hostOverrides 禁用的内置宿主返回 false"
        )
        try expectEqual(
            AgentHostRegistry.isEnabledAgentHost(bundleIdentifier: "com.custom.enabled.agent", rules: hostRules),
            true,
            "通过 hostOverrides 新增并启用的自定义宿主返回 true"
        )
        for nonAgentID in ["com.tencent.xinWeChat", "com.electron.lark", "com.figma.Desktop", ""] {
            try expectEqual(
                AgentHostRegistry.isEnabledAgentHost(bundleIdentifier: nonAgentID, rules: hostRules),
                false,
                "非 Agent 宿主或空串 (\(nonAgentID)) 返回 false"
            )
        }
        try expectEqual(
            AgentHostRegistry.isEnabledAgentHost(bundleIdentifier: nil, rules: hostRules),
            false,
            "nil bundleIdentifier 返回 false"
        )
    }

    // MARK: - 场景 9：AgentChatInputSelector 聊天输入框候选评分与防误选

    static func test9AgentChatInputSelector() throws {
        print("[TestAIWorkflowCore] 场景9: AgentChatInputSelector 聊天输入框评分与排除")

        let win = CGRect(x: 0, y: 0, width: 1920, height: 1050)

        // 1. Antigravity 真实形态：顶部搜索框 + 底部 Message input
        let agyCandidates = [
            AgentChatInputCandidate(
                role: "AXTextField",
                subrole: "AXSearchField",
                label: "Search conversations",
                frame: CGRect(x: 24, y: 60, width: 240, height: 32)
            ),
            AgentChatInputCandidate(
                role: "AXTextArea",
                subrole: "",
                label: "Message input",
                frame: CGRect(x: 711, y: 979, width: 758, height: 40)
            ),
        ]
        try expectOptionalEqual(
            AgentChatInputSelector.selectBestIndex(in: agyCandidates, windowFrame: win),
            1,
            "Antigravity：排除顶部搜索框并选中底部 Message input"
        )

        // 2. Cursor / VS Code 形态：大块代码编辑区 + 右下角对话输入区
        let ideCandidates = [
            AgentChatInputCandidate(
                role: "AXTextArea",
                subrole: "",
                label: "Editor content",
                frame: CGRect(x: 260, y: 80, width: 1000, height: 780)
            ),
            AgentChatInputCandidate(
                role: "AXTextField",
                subrole: "",
                label: "Find in files",
                frame: CGRect(x: 300, y: 90, width: 320, height: 28)
            ),
            AgentChatInputCandidate(
                role: "AXTextArea",
                subrole: "",
                label: "Ask anything",
                frame: CGRect(x: 1320, y: 920, width: 540, height: 72)
            ),
        ]
        try expectOptionalEqual(
            AgentChatInputSelector.selectBestIndex(in: ideCandidates, windowFrame: win),
            2,
            "IDE：排除代码编辑器与查找框，精准选中右下角聊天输入框"
        )

        // 3. 设置页/无对话输入框页面：仅含搜索框或禁用/超小控件 → 返回 nil，不误聚焦
        let settingsOnly = [
            AgentChatInputCandidate(
                role: "AXTextField",
                subrole: "",
                label: "Search settings",
                frame: CGRect(x: 20, y: 40, width: 220, height: 28)
            ),
            AgentChatInputCandidate(
                role: "AXTextArea",
                subrole: "",
                label: "Message input",
                frame: CGRect(x: 700, y: 960, width: 600, height: 44),
                isEnabled: false
            ),
            AgentChatInputCandidate(
                role: "AXTextArea",
                subrole: "",
                label: "Message input",
                frame: CGRect(x: 700, y: 960, width: 600, height: 44),
                isFocusSettable: false,
                supportsPress: false
            ),
        ]
        try expectOptionalEqual(
            AgentChatInputSelector.selectBestIndex(in: settingsOnly, windowFrame: win),
            nil,
            "设置页无可用对话输入框时返回 nil"
        )

        // 4. 无语义标签的原生 App 底部多行输入框 + 顶部大块未标注文档区
        let nativeCandidates = [
            AgentChatInputCandidate(
                role: "AXTextArea",
                subrole: "",
                label: "",
                frame: CGRect(x: 200, y: 80, width: 1200, height: 700)
            ),
            AgentChatInputCandidate(
                role: "AXTextArea",
                subrole: "",
                label: "",
                frame: CGRect(x: 320, y: 940, width: 900, height: 56)
            ),
        ]
        try expectOptionalEqual(
            AgentChatInputSelector.selectBestIndex(in: nativeCandidates, windowFrame: win),
            1,
            "无标签原生窗口：排除超 55% 窗高大框并选中底部对话输入栏"
        )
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
