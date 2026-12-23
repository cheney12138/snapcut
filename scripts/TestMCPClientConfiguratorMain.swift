import Foundation

/// Snapcut MCP 客户端配置器纯 Core 单元测试入口。
/// 由 `scripts/test-mcp-configurator.sh` 在 Release (-O) + Debug (-Onone) 双口径下以 Swift 6 编译运行。
@main
struct TestMCPClientConfiguratorMain {
    static func main() {
        do {
            try test1ClientMetadataAndHelpers()
            try test2EmptyAndNewJSONCreation()
            try test3LosslessJSONMergeAndPiRepair()
            try test4MalformedJSONProtection()
            try test5JSONRemovalAndIdempotency()
            try test6CodexTOMLLosslessReadWrite()
            try test7DriftInspectionMatrix()
            try test8SpecialCharacterPathRoundTrip()
            try test9CompanionSkillMetadataAndSafetyGuards()
            print("[TestMCPClientConfigurator] ALL PASS ✅")
        } catch {
            print("[TestMCPClientConfigurator] FAILED ❌: \(error)")
            exit(1)
        }
    }

    // MARK: - 场景 1：客户端元数据、stableSymlinkPath、claudeCLIAddCommand 与 genericJSONSnippet

    static func test1ClientMetadataAndHelpers() throws {
        print("[TestMCPClientConfigurator] 场景1: 客户端元数据与辅助生成方法")

        try expectEqual(MCPClientConfigurator.serverKey, "snapcut", "serverKey")
        try expectEqual(MCPClientConfigurator.stableSymlinkRelativePath, ".local/bin/snapcut-mcp", "stableSymlinkRelativePath")

        try expectEqual(
            MCPClientConfigurator.stableSymlinkPath(homeDirectoryPath: "/Users/alice"),
            "/Users/alice/.local/bin/snapcut-mcp",
            "无末尾斜杠拼接稳定路径"
        )
        try expectEqual(
            MCPClientConfigurator.stableSymlinkPath(homeDirectoryPath: "/Users/alice///"),
            "/Users/alice/.local/bin/snapcut-mcp",
            "去掉末尾斜杠后拼接稳定路径"
        )

        try expectEqual(
            MCPClientConfigurator.claudeCLIAddCommand(commandPath: "/Users/alice/.local/bin/snapcut-mcp"),
            #"claude mcp add snapcut -- "/Users/alice/.local/bin/snapcut-mcp""#,
            "claude CLI 命令格式"
        )

        let snippet = MCPClientConfigurator.genericJSONSnippet(commandPath: "/Users/alice/.local/bin/snapcut-mcp")
        let parsed = try parseJSONObject(snippet)
        let servers = try unwrap(parsed["mcpServers"] as? [String: Any], "snippet mcpServers")
        let snapcut = try unwrap(servers["snapcut"] as? [String: Any], "snippet snapcut")
        try expectEqual(snapcut["command"] as? String, "/Users/alice/.local/bin/snapcut-mcp", "snippet command")
        try expectTrue(!snippet.contains(#"\/"#), "snippet 不应转义斜杠")

        try expectEqual(MCPClientKind.claudeCode.displayName, "Claude Code", "claudeCode displayName")
        try expectEqual(MCPClientKind.piAgent.displayName, "Pi Agent", "piAgent displayName")
        try expectEqual(MCPClientKind.codex.displayName, "Codex", "codex displayName")
        try expectEqual(MCPClientKind.cursor.displayName, "Cursor", "cursor displayName")
        try expectEqual(MCPClientKind.antigravity.displayName, "Antigravity", "antigravity displayName")
        try expectEqual(MCPClientKind.windsurf.displayName, "Windsurf", "windsurf displayName")

        try expectEqual(MCPClientKind.codex.format, .toml, "codex 格式为 toml")
        for jsonClient in [MCPClientKind.claudeCode, .piAgent, .cursor, .antigravity, .windsurf] {
            try expectEqual(jsonClient.format, .json, "\(jsonClient.rawValue) 格式为 json")
        }

        try expectEqual(MCPClientKind.claudeCode.displayConfigPath, "~/.claude.json", "claudeCode displayConfigPath")
        try expectEqual(MCPClientKind.piAgent.displayConfigPath, "~/.pi/agent/mcp.json", "piAgent displayConfigPath")
        try expectEqual(MCPClientKind.codex.displayConfigPath, "~/.codex/config.toml", "codex displayConfigPath")
        try expectEqual(MCPClientKind.cursor.displayConfigPath, "~/.cursor/mcp.json", "cursor displayConfigPath")
        try expectEqual(MCPClientKind.antigravity.displayConfigPath, "~/.gemini/config/mcp_config.json", "antigravity displayConfigPath")
        try expectEqual(MCPClientKind.windsurf.displayConfigPath, "~/.codeium/windsurf/mcp_config.json", "windsurf displayConfigPath")

        try expectEqual(MCPClientKind.piAgent.usesPiStdioFields, true, "piAgent usesPiStdioFields")
        try expectEqual(MCPClientKind.cursor.usesPiStdioFields, false, "cursor usesPiStdioFields")
        try expectEqual(MCPClientKind.codex.appBundleIdentifiers, ["com.openai.codex"], "codex bundle id")
        try expectEqual(MCPClientKind.cursor.appBundleIdentifiers, ["com.todesktop.230313mzl4w4u92"], "cursor bundle id")
        try expectEqual(MCPClientKind.antigravity.appBundleIdentifiers, ["com.google.antigravity"], "antigravity bundle id")
        try expectEqual(MCPClientKind.windsurf.appBundleIdentifiers, ["com.exafunction.windsurf"], "windsurf bundle id")
    }

    // MARK: - 场景 2：空文件 / 新建 JSON（Claude Code vs Pi Agent）

    static func test2EmptyAndNewJSONCreation() throws {
        print("[TestMCPClientConfigurator] 场景2: 空文件与新建 JSON 差异")

        let stablePath = "/Users/alice/.local/bin/snapcut-mcp"

        // Claude Code 从 nil 新建
        let claudeOut = try MCPClientConfigurator.upsertSnapcutConfig(
            client: .claudeCode,
            existingContents: nil,
            commandPath: "  \(stablePath)\n"
        )
        try expectTrue(claudeOut.hasSuffix("\n"), "JSON 输出末尾带换行")
        let claudeObj = try parseJSONObject(claudeOut)
        let claudeServers = try unwrap(claudeObj["mcpServers"] as? [String: Any], "claude mcpServers")
        let claudeSnapcut = try unwrap(claudeServers["snapcut"] as? [String: Any], "claude snapcut")
        try expectEqual(claudeSnapcut["command"] as? String, stablePath, "claude command 应去首尾空白")
        try expectTrue(claudeSnapcut["type"] == nil, "claude 不应写 type")
        try expectTrue(claudeSnapcut["enabled"] == nil, "claude 不应写 enabled")

        // Pi Agent 从纯空白字符串新建
        let piOut = try MCPClientConfigurator.upsertSnapcutConfig(
            client: .piAgent,
            existingContents: "  \n\t ",
            commandPath: stablePath
        )
        let piObj = try parseJSONObject(piOut)
        let piServers = try unwrap(piObj["mcpServers"] as? [String: Any], "pi mcpServers")
        let piSnapcut = try unwrap(piServers["snapcut"] as? [String: Any], "pi snapcut")
        try expectEqual(piSnapcut["command"] as? String, stablePath, "pi command")
        try expectEqual(piSnapcut["type"] as? String, "stdio", "pi 应写入 type=stdio")
        try expectTrue(isJSONBooleanTrue(piSnapcut["enabled"]), "pi 应写入 bool true 的 enabled")

        // 空命令抛错
        try expectThrows(MCPConfigEditError.emptyCommand, "空 command 应抛 emptyCommand") {
            _ = try MCPClientConfigurator.upsertSnapcutConfig(
                client: .cursor,
                existingContents: nil,
                commandPath: "   \n "
            )
        }
    }

    // MARK: - 场景 3：无损合并已有 JSON（保留原有顶层字段、其他 server 与额外键）

    static func test3LosslessJSONMergeAndPiRepair() throws {
        print("[TestMCPClientConfigurator] 场景3: 无损合并已有 JSON")

        let claudeExisting = """
        {
          "numStartups": 42,
          "projects": {
            "/Users/alice/work": {
              "allowedTools": ["Bash", "Read"]
            }
          },
          "mcpServers": {
            "other-tool": {
              "command": "/opt/bin/other",
              "args": ["--stdio"]
            },
            "snapcut": {
              "command": "/old/path/snapcut-mcp",
              "env": {
                "SNAPCUT_DEBUG": "1"
              }
            }
          }
        }
        """

        let updatedClaude = try MCPClientConfigurator.upsertSnapcutConfig(
            client: .claudeCode,
            existingContents: claudeExisting,
            commandPath: "/Users/alice/.local/bin/snapcut-mcp"
        )
        let claudeRoot = try parseJSONObject(updatedClaude)
        try expectEqual(claudeRoot["numStartups"] as? Int, 42, "numStartups 保留")
        let projects = try unwrap(claudeRoot["projects"] as? [String: Any], "projects 保留")
        try expectTrue(projects["/Users/alice/work"] != nil, "projects 子项保留")

        let claudeServers = try unwrap(claudeRoot["mcpServers"] as? [String: Any], "mcpServers")
        let other = try unwrap(claudeServers["other-tool"] as? [String: Any], "other-tool 保留")
        try expectEqual(other["command"] as? String, "/opt/bin/other", "other-tool command 不变")
        let snapcut = try unwrap(claudeServers["snapcut"] as? [String: Any], "snapcut")
        try expectEqual(snapcut["command"] as? String, "/Users/alice/.local/bin/snapcut-mcp", "snapcut command 已更新")
        let env = try unwrap(snapcut["env"] as? [String: Any], "snapcut 原有额外键 env 应保留")
        try expectEqual(env["SNAPCUT_DEBUG"] as? String, "1", "snapcut env 值保留")

        // Pi Agent：保留 xproduct-gateway，并将 enabled: false 修复为 true
        let piExisting = """
        {
          "mcpServers": {
            "xproduct-gateway": {
              "type": "stdio",
              "command": "npx",
              "args": ["-y", "xproduct"],
              "enabled": true
            },
            "snapcut": {
              "type": "stdio",
              "command": "/tmp/build/snapcut-mcp",
              "enabled": false,
              "timeout": 30
            }
          }
        }
        """

        let updatedPi = try MCPClientConfigurator.upsertSnapcutConfig(
            client: .piAgent,
            existingContents: piExisting,
            commandPath: "/Users/alice/.local/bin/snapcut-mcp"
        )
        let piRoot = try parseJSONObject(updatedPi)
        let piServers = try unwrap(piRoot["mcpServers"] as? [String: Any], "pi mcpServers")
        let gateway = try unwrap(piServers["xproduct-gateway"] as? [String: Any], "xproduct-gateway 保留")
        try expectEqual(gateway["command"] as? String, "npx", "xproduct-gateway command 保留")

        let piSnapcut = try unwrap(piServers["snapcut"] as? [String: Any], "pi snapcut")
        try expectEqual(piSnapcut["command"] as? String, "/Users/alice/.local/bin/snapcut-mcp", "pi snapcut command 更新")
        try expectEqual(piSnapcut["type"] as? String, "stdio", "pi type=stdio")
        try expectTrue(isJSONBooleanTrue(piSnapcut["enabled"]), "pi enabled=false 应被修复为 true")
        try expectEqual(piSnapcut["timeout"] as? Int, 30, "pi snapcut 额外字段保留")
    }

    // MARK: - 场景 4：损坏 JSON 与非法结构防覆盖

    static func test4MalformedJSONProtection() throws {
        print("[TestMCPClientConfigurator] 场景4: 损坏 JSON / 非法结构防覆盖")

        // 1. 语法损坏 JSON
        let broken = "{ \"mcpServers\": { broken "
        do {
            _ = try MCPClientConfigurator.upsertSnapcutConfig(
                client: .cursor,
                existingContents: broken,
                commandPath: "/Users/alice/.local/bin/snapcut-mcp"
            )
            throw Failure.message("损坏 JSON 应抛出 malformedJSON")
        } catch let error as MCPConfigEditError {
            if case .malformedJSON = error {
                // ok
            } else {
                throw Failure.message("期望 malformedJSON，实际 \(error)")
            }
        }

        let statusMalformed = MCPClientConfigurator.inspectStatus(
            client: .cursor,
            fileContents: broken,
            expectedStablePath: "/Users/alice/.local/bin/snapcut-mcp",
            commandFileExists: { _ in true }
        )
        if case .malformed = statusMalformed {
            // ok
        } else {
            throw Failure.message("损坏 JSON 的 inspectStatus 应返回 .malformed，实际 \(statusMalformed)")
        }

        // 2. 顶层不是 JSON 对象（数组 / 数字）
        try expectThrows(MCPConfigEditError.rootNotJSONObject, "数组顶层应抛 rootNotJSONObject") {
            _ = try MCPClientConfigurator.upsertSnapcutConfig(
                client: .antigravity,
                existingContents: "[1, 2, 3]",
                commandPath: "/Users/alice/.local/bin/snapcut-mcp"
            )
        }
        try expectThrows(MCPConfigEditError.rootNotJSONObject, "标量顶层应抛 rootNotJSONObject") {
            _ = try MCPClientConfigurator.extractSnapcutCommand(client: .windsurf, fileContents: "42")
        }

        // 3. mcpServers 不是 JSON 对象
        let badServers = #"{"mcpServers": ["snapcut"]}"#
        try expectThrows(MCPConfigEditError.mcpServersNotJSONObject, "mcpServers 非对象应抛 mcpServersNotJSONObject") {
            _ = try MCPClientConfigurator.upsertSnapcutConfig(
                client: .claudeCode,
                existingContents: badServers,
                commandPath: "/Users/alice/.local/bin/snapcut-mcp"
            )
        }
        try expectThrows(MCPConfigEditError.mcpServersNotJSONObject, "remove 时 mcpServers 非对象应抛错") {
            _ = try MCPClientConfigurator.removeSnapcutConfig(client: .claudeCode, existingContents: badServers)
        }
        let badServersStatus = MCPClientConfigurator.inspectStatus(
            client: .claudeCode,
            fileContents: badServers,
            expectedStablePath: "/Users/alice/.local/bin/snapcut-mcp",
            commandFileExists: { _ in true }
        )
        if case .malformed = badServersStatus {
            // ok
        } else {
            throw Failure.message("mcpServers 非对象应返回 .malformed，实际 \(badServersStatus)")
        }
    }

    // MARK: - 场景 5：JSON 无损移除与幂等性

    static func test5JSONRemovalAndIdempotency() throws {
        print("[TestMCPClientConfigurator] 场景5: JSON 无损移除与幂等性")

        let initial = """
        {
          "theme": "dark",
          "mcpServers": {
            "other": {
              "command": "/usr/local/bin/other"
            },
            "snapcut": {
              "command": "/Users/alice/.local/bin/snapcut-mcp"
            }
          }
        }
        """

        let afterFirstRemove = try MCPClientConfigurator.removeSnapcutConfig(
            client: .cursor,
            existingContents: initial
        )
        let obj1 = try parseJSONObject(afterFirstRemove)
        try expectEqual(obj1["theme"] as? String, "dark", "移除后保留顶层字段")
        let servers1 = try unwrap(obj1["mcpServers"] as? [String: Any], "mcpServers")
        try expectTrue(servers1["snapcut"] == nil, "snapcut 应已被移除")
        try expectTrue(servers1["other"] != nil, "other 应保留")
        try expectOptionalEqual(
            try MCPClientConfigurator.extractSnapcutCommand(client: .cursor, fileContents: afterFirstRemove),
            nil,
            "移除后 extract 应返回 nil"
        )

        // 二次移除幂等
        let afterSecondRemove = try MCPClientConfigurator.removeSnapcutConfig(
            client: .cursor,
            existingContents: afterFirstRemove
        )
        try expectEqual(afterSecondRemove, afterFirstRemove, "二次移除应幂等返回")
    }

    // MARK: - 场景 6：Codex TOML 完整无损读写

    static func test6CodexTOMLLosslessReadWrite() throws {
        print("[TestMCPClientConfigurator] 场景6: Codex TOML 无损读写")

        let baseTOML = """
        # Codex 全局配置文件（顶部注释）
        model = "gpt-5-codex" # 行尾注释


        # 故意保留的双空行上方注释
        developer_instructions = \"\"\"
        [mcp_servers.snapcut]
        command = "/fake/inside/multiline/string"
        \"\"\"

        [mcp_servers.other]
        command = "/usr/local/bin/other-mcp"
        args = ["--flag"]
        """ + "\n"

        // 1. 原文件不含 snapcut，extract 必须忽略多行字符串里的假表头并返回 nil
        try expectOptionalEqual(
            try MCPClientConfigurator.extractSnapcutCommand(client: .codex, fileContents: baseTOML),
            nil,
            "多行字符串内的假 [mcp_servers.snapcut] 不得误识别"
        )

        // 2. 新增 [mcp_servers.snapcut]
        let added = try MCPClientConfigurator.upsertSnapcutConfig(
            client: .codex,
            existingContents: baseTOML,
            commandPath: "/Users/alice/.local/bin/snapcut-mcp"
        )
        try expectTrue(added.hasPrefix(baseTOML), "新增段时原文件前缀应 100% 逐字保留")
        try expectOptionalEqual(
            try MCPClientConfigurator.extractSnapcutCommand(client: .codex, fileContents: added),
            "/Users/alice/.local/bin/snapcut-mcp",
            "新增后提取 command"
        )

        // 3. 移除后原文件逐字一致
        let removedAdded = try MCPClientConfigurator.removeSnapcutConfig(
            client: .codex,
            existingContents: added
        )
        try expectEqual(removedAdded, baseTOML, "新增再移除应逐字恢复原文件（含双空行与多行字符串）")

        // 3b. 原文件末尾无换行时，追加段前应正确补换行与空行
        let noTrailingNewline = "model = \"gpt-5\""
        let addedNoNL = try MCPClientConfigurator.upsertSnapcutConfig(
            client: .codex,
            existingContents: noTrailingNewline,
            commandPath: "/Users/alice/.local/bin/snapcut-mcp"
        )
        try expectEqual(
            addedNoNL,
            "model = \"gpt-5\"\n\n[mcp_servers.snapcut]\ncommand = \"/Users/alice/.local/bin/snapcut-mcp\"\n",
            "无末尾换行时应补空行后追加"
        )

        // 4. 含空格引号表头、行尾注释、其他子键与 [mcp_servers.snapcut.env] 子表的原地更新与完整移除
        let complexTOML = """
        # 顶层配置
        model = "o3"

        [ mcp_servers."snapcut" ] # 行尾注释
        startup_timeout_sec = 15 # 保留超时
        command = '/old/build/snapcut-mcp' # 旧路径

        [mcp_servers.snapcut.env]
        RUST_LOG = "info"

        [mcp_servers.tail]
        command = "tail-cmd"
        """

        try expectOptionalEqual(
            try MCPClientConfigurator.extractSnapcutCommand(client: .codex, fileContents: complexTOML),
            "/old/build/snapcut-mcp",
            "单引号字面串 + 空格引号表头 + 行尾注释解析"
        )

        let updatedComplex = try MCPClientConfigurator.upsertSnapcutConfig(
            client: .codex,
            existingContents: complexTOML,
            commandPath: "/Users/alice/.local/bin/snapcut-mcp"
        )
        let expectedUpdatedComplex = """
        # 顶层配置
        model = "o3"

        [ mcp_servers."snapcut" ] # 行尾注释
        startup_timeout_sec = 15 # 保留超时
        command = "/Users/alice/.local/bin/snapcut-mcp"

        [mcp_servers.snapcut.env]
        RUST_LOG = "info"

        [mcp_servers.tail]
        command = "tail-cmd"
        """
        try expectEqual(updatedComplex, expectedUpdatedComplex, "原地更新 command 应保留表头注释、子键与子表")

        let removedComplex = try MCPClientConfigurator.removeSnapcutConfig(
            client: .codex,
            existingContents: updatedComplex
        )
        let expectedAfterRemove = """
        # 顶层配置
        model = "o3"

        [mcp_servers.tail]
        command = "tail-cmd"
        """
        try expectEqual(removedComplex, expectedAfterRemove, "移除 snapcut 及其 .env 子表并清理多余连续空行")

        // 5. 表已存在但无 command 行：紧跟表头行后插入
        let tableWithoutCommand = """
        [mcp_servers.snapcut] # empty table
        startup_timeout_sec = 10
        """
        let inserted = try MCPClientConfigurator.upsertSnapcutConfig(
            client: .codex,
            existingContents: tableWithoutCommand,
            commandPath: "/Users/alice/.local/bin/snapcut-mcp"
        )
        let expectedInserted = """
        [mcp_servers.snapcut] # empty table
        command = "/Users/alice/.local/bin/snapcut-mcp"
        startup_timeout_sec = 10
        """
        try expectEqual(inserted, expectedInserted, "无 command 行时应紧跟表头行后插入")
    }

    // MARK: - 场景 7：漂移状态判定全矩阵

    static func test7DriftInspectionMatrix() throws {
        print("[TestMCPClientConfigurator] 场景7: 漂移状态判定全矩阵")

        let stable = "/Users/alice/.local/bin/snapcut-mcp"

        // 1. nil / 空 / 缺少 snapcut -> .notConfigured
        try expectEqual(
            MCPClientConfigurator.inspectStatus(
                client: .claudeCode,
                fileContents: nil,
                expectedStablePath: stable,
                commandFileExists: { _ in true }
            ),
            .notConfigured,
            "nil 文件 -> notConfigured"
        )
        try expectEqual(
            MCPClientConfigurator.inspectStatus(
                client: .codex,
                fileContents: "model = \"gpt-5\"\n",
                expectedStablePath: stable,
                commandFileExists: { _ in true }
            ),
            .notConfigured,
            "无 snapcut 段 -> notConfigured"
        )

        // 2. 匹配稳定路径且文件存在 -> .configured
        let validJSON = try MCPClientConfigurator.upsertSnapcutConfig(
            client: .cursor,
            existingContents: nil,
            commandPath: stable
        )
        try expectEqual(
            MCPClientConfigurator.inspectStatus(
                client: .cursor,
                fileContents: validJSON,
                expectedStablePath: stable,
                commandFileExists: { $0 == stable }
            ),
            .configured(command: stable),
            "指向稳定软链且存在 -> configured"
        )

        // 2b. 路径标准化等价（含 /./ 或 ../）
        let unnormalizedStableJSON = try MCPClientConfigurator.upsertSnapcutConfig(
            client: .cursor,
            existingContents: nil,
            commandPath: "/Users/alice/.local/bin/../bin/snapcut-mcp"
        )
        try expectEqual(
            MCPClientConfigurator.inspectStatus(
                client: .cursor,
                fileContents: unnormalizedStableJSON,
                expectedStablePath: stable,
                commandFileExists: { _ in true }
            ),
            .configured(command: "/Users/alice/.local/bin/../bin/snapcut-mcp"),
            "standardizedFileURL 规范化等价 -> configured"
        )

        // 3. 指向稳定路径但软链/目标不存在 -> .drifted
        try expectEqual(
            MCPClientConfigurator.inspectStatus(
                client: .cursor,
                fileContents: validJSON,
                expectedStablePath: stable,
                commandFileExists: { _ in false }
            ),
            .drifted(currentCommand: stable, reason: "稳定软链尚未就绪或目标已失效"),
            "稳定路径不存在 -> drifted"
        )

        // 4. 指向 /build/ 或 /DerivedData/ -> .drifted("指向临时构建目录")
        let buildPath = "/Users/alice/work/snapcut/build/Debug/snapcut-mcp"
        let buildJSON = try MCPClientConfigurator.upsertSnapcutConfig(
            client: .windsurf,
            existingContents: nil,
            commandPath: buildPath
        )
        try expectEqual(
            MCPClientConfigurator.inspectStatus(
                client: .windsurf,
                fileContents: buildJSON,
                expectedStablePath: stable,
                commandFileExists: { _ in true }
            ),
            .drifted(currentCommand: buildPath, reason: "指向临时构建目录"),
            "build 目录 -> drifted"
        )

        let derivedPath = "/Users/alice/Library/Developer/Xcode/DerivedData/Snapcut-abc/Build/Products/Debug/snapcut-mcp"
        let derivedTOML = try MCPClientConfigurator.upsertSnapcutConfig(
            client: .codex,
            existingContents: nil,
            commandPath: derivedPath
        )
        try expectEqual(
            MCPClientConfigurator.inspectStatus(
                client: .codex,
                fileContents: derivedTOML,
                expectedStablePath: stable,
                commandFileExists: { _ in false }
            ),
            .drifted(currentCommand: derivedPath, reason: "指向临时构建目录"),
            "DerivedData 目录 -> drifted"
        )

        // 5. 指向失效的非稳定路径 -> .drifted("指向路径已失效")
        let missingPath = "/opt/old/snapcut-mcp"
        let missingJSON = try MCPClientConfigurator.upsertSnapcutConfig(
            client: .antigravity,
            existingContents: nil,
            commandPath: missingPath
        )
        try expectEqual(
            MCPClientConfigurator.inspectStatus(
                client: .antigravity,
                fileContents: missingJSON,
                expectedStablePath: stable,
                commandFileExists: { _ in false }
            ),
            .drifted(currentCommand: missingPath, reason: "指向路径已失效"),
            "非稳定失效路径 -> drifted"
        )

        // 6. 直接写死 /Applications/... 且存在 -> .drifted("未绑定稳定入口")
        let appHelper = "/Applications/Snapcut.app/Contents/Helpers/snapcut-mcp"
        let appJSON = try MCPClientConfigurator.upsertSnapcutConfig(
            client: .piAgent,
            existingContents: nil,
            commandPath: appHelper
        )
        try expectEqual(
            MCPClientConfigurator.inspectStatus(
                client: .piAgent,
                fileContents: appJSON,
                expectedStablePath: stable,
                commandFileExists: { $0 == appHelper }
            ),
            .drifted(currentCommand: appHelper, reason: "未绑定稳定入口"),
            "写死 App 包路径 -> drifted"
        )

        // 7. 损坏配置 -> .malformed
        let malformedStatus = MCPClientConfigurator.inspectStatus(
            client: .piAgent,
            fileContents: "{not-json",
            expectedStablePath: stable,
            commandFileExists: { _ in true }
        )
        if case .malformed = malformedStatus {
            // ok
        } else {
            throw Failure.message("损坏 JSON 应返回 .malformed，实际 \(malformedStatus)")
        }
    }

    // MARK: - 场景 8：特殊字符路径转义（空格、反斜杠、双引号、中文）

    static func test8SpecialCharacterPathRoundTrip() throws {
        print("[TestMCPClientConfigurator] 场景8: 特殊字符路径 JSON & TOML 往返一致")

        let specialPaths = [
            #"/Users/alice/My Apps/Snapcut Helper/snapcut-mcp"#,
            #"/Users/alice/dir\with\backslash/snapcut-mcp"#,
            #"/Users/alice/quote "path"/截图工具/snapcut-mcp"#,
        ]

        for path in specialPaths {
            for client in [MCPClientKind.claudeCode, .piAgent, .codex] {
                let written = try MCPClientConfigurator.upsertSnapcutConfig(
                    client: client,
                    existingContents: nil,
                    commandPath: path
                )
                let extracted = try MCPClientConfigurator.extractSnapcutCommand(
                    client: client,
                    fileContents: written
                )
                try expectOptionalEqual(
                    extracted,
                    path,
                    "\(client.rawValue) 特殊路径往返不一致: \(path)"
                )
            }
        }
    }

    // MARK: - 场景 9：Companion Skill 路径、内容与安全护栏

    static func test9CompanionSkillMetadataAndSafetyGuards() throws {
        print("[TestMCPClientConfigurator] 场景9: Companion Skill 路径、内容与安全护栏")

        let expectedSkillPaths: [(MCPClientKind, String)] = [
            (.claudeCode, ".claude/skills/snapcut/SKILL.md"),
            (.piAgent, ".pi/agent/skills/snapcut/SKILL.md"),
            (.codex, ".codex/skills/snapcut/SKILL.md"),
            (.cursor, ".cursor/skills/snapcut/SKILL.md"),
            (.antigravity, ".gemini/config/skills/snapcut/SKILL.md"),
            (.windsurf, ".codeium/windsurf/skills/snapcut/SKILL.md"),
        ]
        try expectEqual(expectedSkillPaths.count, MCPClientKind.allCases.count, "应覆盖全部 6 个客户端")

        for (client, relPath) in expectedSkillPaths {
            try expectEqual(client.relativeSkillPath, relPath, "\(client.rawValue) relativeSkillPath")
            try expectEqual(client.displaySkillPath, "~/\(relPath)", "\(client.rawValue) displaySkillPath")
        }

        let skillMD = MCPClientConfigurator.companionSkillMarkdown
        try expectTrue(skillMD.hasPrefix("---\n"), "SKILL.md 应以 YAML frontmatter 开头")
        try expectTrue(skillMD.contains("name: snapcut"), "SKILL.md 应包含 name: snapcut")
        try expectTrue(skillMD.contains("file_path"), "SKILL.md 应包含 file_path")
        try expectTrue(skillMD.contains("read_capture_text"), "SKILL.md 应包含 read_capture_text")
        try expectTrue(skillMD.contains("get_recording_storyboard"), "SKILL.md 应包含 get_recording_storyboard")
        try expectTrue(skillMD.contains(MCPClientConfigurator.managedSkillMarker), "SKILL.md 应包含 managedSkillMarker")

        // shouldWriteManagedSkill
        try expectTrue(MCPClientConfigurator.shouldWriteManagedSkill(existingContents: nil), "nil 应允许写入")
        try expectTrue(MCPClientConfigurator.shouldWriteManagedSkill(existingContents: ""), "空串应允许写入")
        try expectTrue(MCPClientConfigurator.shouldWriteManagedSkill(existingContents: "  \n\t "), "纯空白应允许写入")
        try expectTrue(
            MCPClientConfigurator.shouldWriteManagedSkill(existingContents: skillMD),
            "含 v1 标记应允许覆盖更新"
        )
        try expectTrue(
            MCPClientConfigurator.shouldWriteManagedSkill(
                existingContents: "# Old\n<!-- snapcut-managed-skill: v2 -->\n"
            ),
            "含 v2 标记应允许覆盖更新"
        )

        let customUserSkill = """
        ---
        name: snapcut
        description: My custom local skill
        ---
        # Custom instructions
        """
        try expectTrue(
            !MCPClientConfigurator.shouldWriteManagedSkill(existingContents: customUserSkill),
            "无标记的用户自定义 SKILL.md 严禁覆盖"
        )

        // shouldRemoveManagedSkill
        try expectTrue(!MCPClientConfigurator.shouldRemoveManagedSkill(existingContents: nil), "nil 不应移除")
        try expectTrue(!MCPClientConfigurator.shouldRemoveManagedSkill(existingContents: ""), "空串不应移除")
        try expectTrue(
            !MCPClientConfigurator.shouldRemoveManagedSkill(existingContents: customUserSkill),
            "无标记的用户自定义 SKILL.md 严禁移除"
        )
        try expectTrue(
            MCPClientConfigurator.shouldRemoveManagedSkill(existingContents: skillMD),
            "含 v1 标记应允许移除"
        )
        try expectTrue(
            MCPClientConfigurator.shouldRemoveManagedSkill(
                existingContents: "# Managed\n<!-- snapcut-managed-skill: v2 -->\n"
            ),
            "含 v2 标记应允许移除"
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

    static func parseJSONObject(_ text: String) throws -> [String: Any] {
        let obj = try JSONSerialization.jsonObject(with: Data(text.utf8), options: [])
        return try unwrap(obj as? [String: Any], "解析顶层 JSON 对象")
    }

    static func isJSONBooleanTrue(_ value: Any?) -> Bool {
        guard let number = value as? NSNumber else { return false }
        return CFGetTypeID(number) == CFBooleanGetTypeID() && number.boolValue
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

    static func expectThrows<E: Error & Equatable>(
        _ expected: E,
        _ label: String,
        _ operation: () throws -> Void
    ) throws {
        do {
            try operation()
            throw Failure.message("\(label)：期望抛出 \(expected)，但未抛出异常")
        } catch let error as E {
            guard error == expected else {
                throw Failure.message("\(label)：期望抛出 \(expected)，实际抛出 \(error)")
            }
        }
    }
}
