import AppKit
import CoreGraphics

/// 屏幕上某个点命中的窗口（用于悬停高亮 / 单击整窗截图）
struct HoveredWindow: Equatable, Sendable {
    let windowID: CGWindowID
    let ownerPID: pid_t
    /// AppKit 全局坐标（Y 向上，原点=主屏左下）
    let rectGlobal: CGRect
    let ownerName: String
    let title: String
}

/// 单次冻结会话内的窗口 z-order 内存快照（消除 mouseMoved 高频同步 CGWindowListCopyWindowInfo IPC）
struct WindowSnapshot: Sendable {
    /// 已按过滤规则筛选、保持从顶层到底层 z-order 的可见普通窗口
    let windows: [HoveredWindow]
    let mainHeight: CGFloat

    static func capture(excludingPID pid: pid_t) -> WindowSnapshot {
        guard let mainScreen = NSScreen.screens.first else {
            return WindowSnapshot(windows: [], mainHeight: 0)
        }
        let mainHeight = mainScreen.frame.height
        let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        guard let list = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else {
            return WindowSnapshot(windows: [], mainHeight: mainHeight)
        }

        var captured: [HoveredWindow] = []
        captured.reserveCapacity(min(list.count, 32))
        for info in list {
            guard let layer = info[kCGWindowLayer as String] as? Int, layer == 0 else { continue }
            guard let ownerPID = info[kCGWindowOwnerPID as String] as? pid_t, ownerPID != pid else { continue }
            guard let boundsDict = info[kCGWindowBounds as String] as? [String: Any],
                  let cgRect = CGRect(dictionaryRepresentation: boundsDict as CFDictionary) else { continue }
            guard cgRect.width >= 40, cgRect.height >= 40 else { continue }

            let alpha = info[kCGWindowAlpha as String] as? Double ?? 1
            guard alpha > 0.05 else { continue }

            captured.append(WindowLocator.makeHoveredWindow(
                from: info,
                ownerPID: ownerPID,
                cgBounds: cgRect,
                mainHeight: mainHeight
            ))
        }
        return WindowSnapshot(windows: captured, mainHeight: mainHeight)
    }

    /// 纯内存 O(N) 命中查询（< 0.01ms，零 WindowServer IPC）
    func window(atGlobalPoint point: CGPoint) -> HoveredWindow? {
        windows.first { $0.rectGlobal.contains(point) }
    }
}

/// 窗口枚举与坐标换算（F2 窗口截图）
///
/// 坐标系陷阱（病例：这块最容易错，务必按下面写）：
/// - `CGWindowListCopyWindowInfo` 的 bounds 是 **CG 全局坐标**：原点在主屏**左上**，Y 向下
/// - AppKit 全局坐标：原点在主屏**左下**，Y 向上
/// - 换算：`appKitY = mainScreenHeight - (cgY + cgH)`
/// - 主屏高度取 `NSScreen.screens.first`（菜单栏所在屏），多屏负坐标同样成立
enum WindowLocator {
    /// 排除自身与系统装饰窗口后，取点下最顶层的普通窗口
    static func window(atGlobalPoint point: CGPoint, excludingPID pid: pid_t) -> HoveredWindow? {
        guard let mainScreen = NSScreen.screens.first else { return nil }
        let mainHeight = mainScreen.frame.height
        // 点 → CG 坐标（Y 下）用于命中判断
        let cgPoint = CGPoint(x: point.x, y: mainHeight - point.y)

        let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        guard let list = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else {
            return nil
        }

        for info in list {
            guard let layer = info[kCGWindowLayer as String] as? Int, layer == 0 else { continue }
            guard let ownerPID = info[kCGWindowOwnerPID as String] as? pid_t, ownerPID != pid else { continue }
            guard let boundsDict = info[kCGWindowBounds as String] as? [String: Any],
                  let cgRect = CGRect(dictionaryRepresentation: boundsDict as CFDictionary) else { continue }
            // 太小的条状窗口（分隔线、贴边把手）不算目标
            guard cgRect.width >= 40, cgRect.height >= 40 else { continue }
            guard cgRect.contains(cgPoint) else { continue }

            let alpha = info[kCGWindowAlpha as String] as? Double ?? 1
            guard alpha > 0.05 else { continue }

            return makeHoveredWindow(
                from: info,
                ownerPID: ownerPID,
                cgBounds: cgRect,
                mainHeight: mainHeight
            )
        }
        return nil
    }

    /// 查找与全局矩形（AppKit Y 向上）重叠度最高的可见普通窗口（排除自身 PID）
    ///
    /// 策略（应对多窗口叠放）：
    /// 1. 若命中中心点且重叠面积 >= 选区面积 15% 的最顶层窗口存在，直接返回（z-order 优先）
    /// 2. 否则返回交集面积最大（且 >= 选区面积 15%）的窗口
    static func bestWindow(overlappingGlobalRect rect: CGRect, excludingPID pid: pid_t) -> HoveredWindow? {
        guard rect.width >= 1, rect.height >= 1,
              let mainScreen = NSScreen.screens.first else {
            return nil
        }
        let mainHeight = mainScreen.frame.height
        let cgRect = CGRect(
            x: rect.minX,
            y: mainHeight - rect.maxY,
            width: rect.width,
            height: rect.height
        )
        let center = CGPoint(x: cgRect.midX, y: cgRect.midY)
        let minOverlapArea = cgRect.width * cgRect.height * 0.15

        let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        guard let list = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else {
            return nil
        }

        var bestMatch: HoveredWindow?
        var bestArea: CGFloat = 0

        for info in list {
            guard let layer = info[kCGWindowLayer as String] as? Int, layer == 0 else { continue }
            guard let ownerPID = info[kCGWindowOwnerPID as String] as? pid_t, ownerPID != pid else { continue }
            guard let boundsDict = info[kCGWindowBounds as String] as? [String: Any],
                  let cgBounds = CGRect(dictionaryRepresentation: boundsDict as CFDictionary),
                  cgBounds.width >= 40, cgBounds.height >= 40 else { continue }
            let alpha = info[kCGWindowAlpha as String] as? Double ?? 1
            guard alpha > 0.05 else { continue }

            let intersection = cgBounds.intersection(cgRect)
            guard !intersection.isNull, !intersection.isEmpty else { continue }
            let overlapArea = intersection.width * intersection.height
            guard overlapArea >= minOverlapArea else { continue }

            let candidate = makeHoveredWindow(
                from: info,
                ownerPID: ownerPID,
                cgBounds: cgBounds,
                mainHeight: mainHeight
            )
            if cgBounds.contains(center) {
                return candidate
            }
            if overlapArea > bestArea {
                bestArea = overlapArea
                bestMatch = candidate
            }
        }
        return bestMatch
    }

    /// 读取指定进程最顶层可见普通窗口的标题（首个非空 kCGWindowName）
    static func frontmostWindowTitle(forPID pid: pid_t) -> String? {
        let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        guard let list = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else {
            return nil
        }
        for info in list {
            guard let layer = info[kCGWindowLayer as String] as? Int, layer == 0 else { continue }
            guard let ownerPID = info[kCGWindowOwnerPID as String] as? pid_t, ownerPID == pid else { continue }
            let alpha = info[kCGWindowAlpha as String] as? Double ?? 1
            guard alpha > 0.05 else { continue }
            guard let boundsDict = info[kCGWindowBounds as String] as? [String: Any],
                  let cgBounds = CGRect(dictionaryRepresentation: boundsDict as CFDictionary),
                  cgBounds.width >= 40, cgBounds.height >= 40 else { continue }
            if let title = normalized(info[kCGWindowName as String] as? String) {
                return title
            }
        }
        return nil
    }

    /// 综合选区重叠窗口与回退前台 App，解析截图上下文（应用名、Bundle ID、窗口标题）
    @MainActor
    static func captureContext(
        forGlobalRect rect: CGRect,
        fallbackApp: NSRunningApplication?,
        excludingPID ownPID: pid_t = ProcessInfo.processInfo.processIdentifier
    ) -> (sourceApp: String?, sourceBundleID: String?, windowTitle: String?) {
        let hit = bestWindow(overlappingGlobalRect: rect, excludingPID: ownPID)
        let ownBundleID = Bundle.main.bundleIdentifier
        let validFallback: NSRunningApplication? = {
            guard let fallbackApp,
                  fallbackApp.processIdentifier != ownPID,
                  ownBundleID == nil || fallbackApp.bundleIdentifier != ownBundleID else {
                return nil
            }
            return fallbackApp
        }()

        if let hit {
            let hitApp = NSRunningApplication(processIdentifier: hit.ownerPID)
            let appName = normalized(hitApp?.localizedName)
                ?? normalized(hit.ownerName)
                ?? normalized(validFallback?.localizedName)
            let bundleID = normalized(hitApp?.bundleIdentifier)
                ?? normalized(validFallback?.bundleIdentifier)
            let title = normalized(hit.title) ?? frontmostWindowTitle(forPID: hit.ownerPID)
            return (appName, bundleID, title)
        }

        if let fb = validFallback {
            return (
                normalized(fb.localizedName),
                normalized(fb.bundleIdentifier),
                frontmostWindowTitle(forPID: fb.processIdentifier)
            )
        }

        return (nil, nil, nil)
    }

    fileprivate static func makeHoveredWindow(
        from info: [String: Any],
        ownerPID: pid_t,
        cgBounds: CGRect,
        mainHeight: CGFloat
    ) -> HoveredWindow {
        let appKitRect = CGRect(
            x: cgBounds.minX,
            y: mainHeight - cgBounds.maxY,
            width: cgBounds.width,
            height: cgBounds.height
        )
        return HoveredWindow(
            windowID: info[kCGWindowNumber as String] as? CGWindowID ?? 0,
            ownerPID: ownerPID,
            rectGlobal: appKitRect,
            ownerName: info[kCGWindowOwnerName as String] as? String ?? "",
            title: info[kCGWindowName as String] as? String ?? ""
        )
    }

    private static func normalized(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    /// 反查全局点（AppKit Y 向上）下最顶层普通窗口所属应用的 Bundle ID（排除自身 PID）
    @MainActor
    static func bundleIdentifier(atGlobalPoint point: CGPoint, excludingPID pid: pid_t) -> String? {
        guard let hit = window(atGlobalPoint: point, excludingPID: pid) else { return nil }
        return NSRunningApplication(processIdentifier: hit.ownerPID)?.bundleIdentifier
    }
}
