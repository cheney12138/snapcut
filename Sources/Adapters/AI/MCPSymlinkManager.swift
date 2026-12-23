import AppKit
import Darwin
import Foundation

/// 稳定入口软链 `~/.local/bin/snapcut-mcp` 的当前状态
enum MCPSymlinkState: Equatable, Sendable {
    case linked(symlinkPath: String, targetPath: String, targetExists: Bool, isDevelopmentBuild: Bool)
    case missing(symlinkPath: String)
    case occupiedByRegularFile(symlinkPath: String)
}

/// 稳定入口软链与客户端配置写入过程中的受控错误
enum MCPSymlinkError: Error, LocalizedError, Sendable {
    case helperMissing(String)
    case occupiedByRegularFile(String)
    case symlinkReplaceFailed(String)

    var errorDescription: String? {
        switch self {
        case .helperMissing(let path):
            return "未找到内置 snapcut-mcp（\(path)），请重新构建或安装 Snapcut"
        case .occupiedByRegularFile(let path):
            return "稳定入口路径已被普通文件占用，已跳过覆盖：\(path)"
        case .symlinkReplaceFailed(let reason):
            return "更新稳定入口软链失败：\(reason)"
        }
    }
}

/// 单个本地 MCP 客户端的检测与配置健康快照
struct MCPClientInspection: Equatable, Sendable {
    let client: MCPClientKind
    let configURL: URL
    let isDetected: Bool
    let appURL: URL?
    let status: MCPClientConfigStatus
}

/// 管理 `~/.local/bin/snapcut-mcp` 稳定入口软链及各客户端一键接入/修复/移除
enum MCPSymlinkManager {
    private static let helperRelativeSuffix = "/Contents/Helpers/snapcut-mcp"

    static var currentBundleHelperPath: String {
        Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/snapcut-mcp").path
    }

    static var stableSymlinkPath: String {
        MCPClientConfigurator.stableSymlinkPath(
            homeDirectoryPath: FileManager.default.homeDirectoryForCurrentUser.path
        )
    }

    static func isDevelopmentHelperPath(_ path: String) -> Bool {
        path.contains("/build/") || path.contains("/DerivedData/")
    }

    static func compactTargetDisplay(for targetPath: String) -> String {
        let stripped = targetPath.hasSuffix(helperRelativeSuffix)
            ? String(targetPath.dropLast(helperRelativeSuffix.count))
            : targetPath

        if isDevelopmentHelperPath(targetPath) {
            if let buildRange = stripped.range(of: "/build/") {
                let afterBuild = String(stripped[buildRange.upperBound...])
                return "build/\(afterBuild)（开发态）"
            }
            if let derivedRange = stripped.range(of: "/DerivedData/") {
                let afterDerived = String(stripped[derivedRange.upperBound...])
                return "DerivedData/\(afterDerived)（开发态）"
            }
            let appName = URL(fileURLWithPath: stripped).lastPathComponent
            return "\(appName.isEmpty ? stripped : appName)（开发态）"
        }

        let homePath = FileManager.default.homeDirectoryForCurrentUser.path
        if stripped == homePath {
            return "~"
        }
        if stripped.hasPrefix(homePath + "/") {
            return "~" + String(stripped.dropFirst(homePath.count))
        }
        return stripped
    }

    /// 使用 `lstat` 精准区分正常软链、悬空软链、普通文件占用与不存在
    static func inspectSymlink() -> MCPSymlinkState {
        let symlinkPath = stableSymlinkPath
        var st = stat()
        guard lstat(symlinkPath, &st) == 0 else {
            return .missing(symlinkPath: symlinkPath)
        }
        guard (st.st_mode & S_IFMT) == S_IFLNK else {
            return .occupiedByRegularFile(symlinkPath: symlinkPath)
        }

        let rawTarget = (try? FileManager.default.destinationOfSymbolicLink(atPath: symlinkPath)) ?? ""
        let resolvedTarget: String
        if rawTarget.isEmpty {
            resolvedTarget = ""
        } else if rawTarget.hasPrefix("/") {
            resolvedTarget = URL(fileURLWithPath: rawTarget).standardizedFileURL.path
        } else {
            let parentURL = URL(fileURLWithPath: symlinkPath).deletingLastPathComponent()
            resolvedTarget = URL(fileURLWithPath: rawTarget, relativeTo: parentURL).standardizedFileURL.path
        }

        let targetExists = !resolvedTarget.isEmpty && FileManager.default.fileExists(atPath: resolvedTarget)
        let isDev = isDevelopmentHelperPath(resolvedTarget)
        return .linked(
            symlinkPath: symlinkPath,
            targetPath: resolvedTarget,
            targetExists: targetExists,
            isDevelopmentBuild: isDev
        )
    }

    @discardableResult
    static func ensureStableSymlink() throws -> String {
        let targetHelper = currentBundleHelperPath
        let fm = FileManager.default
        guard fm.fileExists(atPath: targetHelper) else {
            throw MCPSymlinkError.helperMissing(targetHelper)
        }

        let standardizedHelper = URL(fileURLWithPath: targetHelper).standardizedFileURL.path
        switch inspectSymlink() {
        case .occupiedByRegularFile(let symlinkPath):
            throw MCPSymlinkError.occupiedByRegularFile(symlinkPath)
        case .linked(let symlinkPath, let targetPath, let targetExists, _)
            where targetPath == standardizedHelper && targetExists:
            return symlinkPath
        case .linked, .missing:
            break
        }

        let symlinkPath = stableSymlinkPath
        let symlinkURL = URL(fileURLWithPath: symlinkPath)
        let parentURL = symlinkURL.deletingLastPathComponent()
        let tmpURL = parentURL.appendingPathComponent(".snapcut-mcp.tmp.\(UUID().uuidString)")

        do {
            try fm.createDirectory(at: parentURL, withIntermediateDirectories: true)
            try fm.createSymbolicLink(atPath: tmpURL.path, withDestinationPath: targetHelper)
        } catch {
            try? fm.removeItem(at: tmpURL)
            throw MCPSymlinkError.symlinkReplaceFailed(error.localizedDescription)
        }

        if Darwin.rename(tmpURL.path, symlinkPath) != 0 {
            let reason = String(cString: strerror(errno))
            try? fm.removeItem(at: tmpURL)
            throw MCPSymlinkError.symlinkReplaceFailed(reason)
        }

        Log.event(.app, "mcp.symlink.updated", [
            "target": targetHelper,
            "dev": "\(isDevelopmentHelperPath(targetHelper))",
        ])
        return symlinkPath
    }

    @MainActor
    static func healSymlinkIfPresentOnLaunch() {
        let helperPath = currentBundleHelperPath
        let fm = FileManager.default
        guard fm.fileExists(atPath: helperPath) else { return }

        let standardizedHelper = URL(fileURLWithPath: helperPath).standardizedFileURL.path
        let stablePath = stableSymlinkPath
        let homeURL = fm.homeDirectoryForCurrentUser

        switch inspectSymlink() {
        case .occupiedByRegularFile:
            return
        case .linked(_, let targetPath, let targetExists, _):
            if targetPath != standardizedHelper || !targetExists {
                _ = try? ensureStableSymlink()
            }
        case .missing:
            let standardizedStable = URL(fileURLWithPath: stablePath).standardizedFileURL.path
            let referencedByClient = MCPClientKind.allCases.contains { client in
                let configURL = homeURL.appendingPathComponent(client.relativeConfigPath)
                guard let contents = try? String(contentsOf: configURL, encoding: .utf8) else {
                    return false
                }
                let status = MCPClientConfigurator.inspectStatus(
                    client: client,
                    fileContents: contents,
                    expectedStablePath: stablePath,
                    commandFileExists: { fm.fileExists(atPath: $0) }
                )
                switch status {
                case .configured(let cmd), .drifted(let cmd, _):
                    return URL(fileURLWithPath: cmd).standardizedFileURL.path == standardizedStable
                case .notConfigured, .malformed:
                    return false
                }
            }
            if referencedByClient {
                _ = try? ensureStableSymlink()
            }
        }

        for client in MCPClientKind.allCases {
            let configURL = homeURL.appendingPathComponent(client.relativeConfigPath)
            guard let contents = try? String(contentsOf: configURL, encoding: .utf8) else {
                continue
            }
            let status = MCPClientConfigurator.inspectStatus(
                client: client,
                fileContents: contents,
                expectedStablePath: stablePath,
                commandFileExists: { fm.fileExists(atPath: $0) }
            )
            if case .configured = status {
                syncCompanionSkill(for: client)
            }
        }
    }

    nonisolated static func inspectAllClientsOffMain() -> [MCPClientInspection] {
        let fm = FileManager.default
        let homeURL = fm.homeDirectoryForCurrentUser
        let stablePath = stableSymlinkPath

        return MCPClientKind.allCases.map { client in
            let configURL = homeURL.appendingPathComponent(client.relativeConfigPath)
            let appURL = client.appBundleIdentifiers
                .compactMap { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) }
                .first
            let fileContents = try? String(contentsOf: configURL, encoding: .utf8)
            let status = MCPClientConfigurator.inspectStatus(
                client: client,
                fileContents: fileContents,
                expectedStablePath: stablePath,
                commandFileExists: { fm.fileExists(atPath: $0) }
            )
            let hasDetectedPath = client.detectionRelativePaths.contains {
                fm.fileExists(atPath: homeURL.appendingPathComponent($0).path)
            }
            let hasExistingEntry: Bool
            if case .notConfigured = status {
                hasExistingEntry = false
            } else {
                hasExistingEntry = true
            }
            let isDetected = appURL != nil || hasDetectedPath || hasExistingEntry
            return MCPClientInspection(
                client: client,
                configURL: configURL,
                isDetected: isDetected,
                appURL: appURL,
                status: status
            )
        }
    }

    @MainActor
    static func inspectAllClients() -> [MCPClientInspection] {
        inspectAllClientsOffMain()
    }

    @MainActor
    static func installOrRepair(client: MCPClientKind) throws -> String {
        let stablePath = try ensureStableSymlink()
        let fm = FileManager.default
        let configURL = fm.homeDirectoryForCurrentUser.appendingPathComponent(client.relativeConfigPath)
        let hasExistingFile = fm.fileExists(atPath: configURL.path)
        let existing: String? = hasExistingFile
            ? try String(contentsOf: configURL, encoding: .utf8)
            : nil

        let updated = try MCPClientConfigurator.upsertSnapcutConfig(
            client: client,
            existingContents: existing,
            commandPath: stablePath
        )

        try fm.createDirectory(at: configURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        if hasExistingFile, let rawData = try? Data(contentsOf: configURL) {
            let backupURL = URL(fileURLWithPath: configURL.path + ".snapcut.bak")
            try? rawData.write(to: backupURL, options: .atomic)
        }
        try Data(updated.utf8).write(to: configURL, options: .atomic)

        Log.event(.app, "mcp.client.configured", ["client": client.id])
        syncCompanionSkill(for: client)
        return stablePath
    }

    @MainActor
    static func remove(client: MCPClientKind) throws {
        let fm = FileManager.default
        let configURL = fm.homeDirectoryForCurrentUser.appendingPathComponent(client.relativeConfigPath)
        guard fm.fileExists(atPath: configURL.path) else {
            removeCompanionSkillIfManaged(for: client)
            return
        }

        let existing = try String(contentsOf: configURL, encoding: .utf8)
        let updated = try MCPClientConfigurator.removeSnapcutConfig(
            client: client,
            existingContents: existing
        )

        if let rawData = try? Data(contentsOf: configURL) {
            let backupURL = URL(fileURLWithPath: configURL.path + ".snapcut.bak")
            try? rawData.write(to: backupURL, options: .atomic)
        }
        try Data(updated.utf8).write(to: configURL, options: .atomic)

        Log.event(.app, "mcp.client.removed", ["client": client.id])
        removeCompanionSkillIfManaged(for: client)
    }

    @discardableResult
    static func syncCompanionSkill(for client: MCPClientKind) -> Bool {
        let fm = FileManager.default
        let skillURL = fm.homeDirectoryForCurrentUser.appendingPathComponent(client.relativeSkillPath)
        let hasExistingFile = fm.fileExists(atPath: skillURL.path)

        let existing: String?
        if hasExistingFile {
            guard let decoded = try? String(contentsOf: skillURL, encoding: .utf8) else {
                Log.event(.app, "mcp.skill.skipped_unreadable", ["client": client.id])
                return false
            }
            existing = decoded
        } else {
            existing = nil
        }

        guard MCPClientConfigurator.shouldWriteManagedSkill(existingContents: existing) else {
            Log.event(.app, "mcp.skill.skipped_custom", ["client": client.id])
            return false
        }

        let targetMarkdown = MCPClientConfigurator.companionSkillMarkdown
        if existing == targetMarkdown {
            return true
        }

        do {
            try fm.createDirectory(at: skillURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(targetMarkdown.utf8).write(to: skillURL, options: .atomic)
            Log.event(.app, "mcp.skill.synced", ["client": client.id])
            return true
        } catch {
            Log.event(.app, "mcp.skill.sync_failed", [
                "client": client.id,
                "error": error.localizedDescription,
            ])
            return false
        }
    }

    static func removeCompanionSkillIfManaged(for client: MCPClientKind) {
        let fm = FileManager.default
        let skillURL = fm.homeDirectoryForCurrentUser.appendingPathComponent(client.relativeSkillPath)
        guard fm.fileExists(atPath: skillURL.path),
              let existing = try? String(contentsOf: skillURL, encoding: .utf8),
              MCPClientConfigurator.shouldRemoveManagedSkill(existingContents: existing) else {
            return
        }

        do {
            try fm.removeItem(at: skillURL)
            let skillDirURL = skillURL.deletingLastPathComponent()
            if let contents = try? fm.contentsOfDirectory(atPath: skillDirURL.path), contents.isEmpty {
                try? fm.removeItem(at: skillDirURL)
            }
            Log.event(.app, "mcp.skill.removed", ["client": client.id])
        } catch {
            Log.event(.app, "mcp.skill.remove_failed", [
                "client": client.id,
                "error": error.localizedDescription,
            ])
        }
    }
}
