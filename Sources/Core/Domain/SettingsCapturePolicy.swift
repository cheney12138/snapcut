import Foundation

/// 截图 / 滚动 / 录屏会话开始瞬间，设置窗口（Snapcut 设置）在当前桌面上的真实层级状态。
///
/// 用于精确区分：
/// - 设置窗原本就在前台聚焦（结束普通截图时无缝回前台、滚动/录屏覆盖设置窗时按原位放行）；
/// - 设置窗只是开着没关（在后台被遮挡或在副屏/侧边可见），此时绝不可在截图结束或进入滚动/录屏时把它顶到台前。
enum SettingsCapturePresentation: String, Equatable, Sendable {
    /// 未打开、已最小化、或不在当前活跃 Space 上（本次会话完全不触碰）
    case notPresent
    /// 在当前 Space 可见且未被完全遮挡，且会话前 Snapcut 设置窗就是前台聚焦窗
    case frontmost
    /// 在当前 Space 打开且至少部分可见（如副屏/并排），但前台焦点在其他 App 或其他 Snapcut 浮窗
    case backgroundVisible
    /// 在当前 Space 打开但被前台 App 完全遮挡
    case backgroundOccluded

    var isOpenOnActiveSpace: Bool {
        self != .notPresent
    }
}

/// 截图会话 `end()` 时设置窗的回场动作
enum SettingsCaptureRestoreAction: Equatable, Sendable {
    /// 无需任何操作
    case none
    /// 在 `dismissAll()` 撤掉 `.screenSaver` 遮罩之前同步恢复设置窗并聚焦（前台原位无缝交接，零底图闪穿）
    case restoreFrontmostBeforeDismiss
    /// 撤掉遮罩期间保持设置窗隐藏，待 Snapcut 退激活（或无其他拦截窗口时）再静默 `orderBack(nil)`（绝不顶前台）
    case deferQuietOrderBack
}

/// 进入滚动截图 / 录屏准备态时，是否需要把暂隐的设置窗放回屏幕供 SCStream 录制
enum SettingsLiveCaptureRevealAction: Equatable, Sendable {
    /// 保持暂隐（设置窗原本被遮挡、或根本不在本次滚动/录屏区域内，绝不误唤到台前）
    case none
    /// 原位前置放回（仅当设置窗原本就在前台且与目标区域相交）
    case orderFront
    /// 静默放回底层（设置窗原本在侧边/副屏可见且与目标区域相交，绝不盖过前台 App）
    case orderBack
}

/// 纯域策略：统一裁决设置窗在截图、滚动长图、录屏及收尾回场时的状态迁移。
enum SettingsCapturePolicy {
    /// 根据窗口与前台状态快照判定设置窗在会话开始时的真实层级
    static func classify(
        isVisible: Bool,
        isMiniaturized: Bool,
        isOnActiveSpace: Bool,
        isSnapcutFrontmost: Bool,
        isSettingsKeyOrMain: Bool,
        hasOtherSnapcutKeyWindow: Bool,
        isOccluded: Bool
    ) -> SettingsCapturePresentation {
        guard isVisible, !isMiniaturized, isOnActiveSpace else {
            return .notPresent
        }
        if isOccluded {
            return .backgroundOccluded
        }
        if isSnapcutFrontmost, isSettingsKeyOrMain, !hasOtherSnapcutKeyWindow {
            return .frontmost
        }
        return .backgroundVisible
    }

    /// 处理同会话重入（如切屏重冻）与快速 `Esc → F1`（上一会话延迟静默回场尚未落地）时的状态继承
    static func resolveBeginPresentation(
        existing: SettingsCapturePresentation,
        pendingQuietPresentation: SettingsCapturePresentation,
        liveSnapshot: SettingsCapturePresentation
    ) -> SettingsCapturePresentation {
        if existing != .notPresent {
            return existing
        }
        if pendingQuietPresentation != .notPresent {
            // 上一会话刚结束、设置窗仍处于待静默回场态：新会话不能把原后台态错升级为前台态；
            // 若原为 frontmost（如刚按完 ⌘↩ 后立刻再按 F1），同样按非前台静默回场处理以免闪现。
            return pendingQuietPresentation == .frontmost
                ? .backgroundVisible
                : pendingQuietPresentation
        }
        return liveSnapshot
    }

    /// 裁决 `OverlayController.end()` 时设置窗的回场方式
    static func restoreActionOnEnd(
        presentation: SettingsCapturePresentation,
        restorePreviousApp: Bool,
        restoreSettingsFocus: Bool
    ) -> SettingsCaptureRestoreAction {
        guard presentation.isOpenOnActiveSpace else {
            return .none
        }
        if presentation == .frontmost, restorePreviousApp, restoreSettingsFocus {
            return .restoreFrontmostBeforeDismiss
        }
        return .deferQuietOrderBack
    }

    /// 裁决 `end()` 结束时是否跳过把焦点交还给外部 App（仅当设置窗原本就是前台且本次需要回到设置窗时才跳过）
    static func shouldSkipExternalFocusRestore(
        presentation: SettingsCapturePresentation,
        restorePreviousApp: Bool,
        restoreSettingsFocus: Bool,
        previousAppIsSelf: Bool
    ) -> Bool {
        guard restorePreviousApp else { return true }
        return presentation == .frontmost && restoreSettingsFocus && previousAppIsSelf
    }

    /// 裁决进入滚动截图或录屏实时预览时，是否需要放回设置窗入镜
    static func liveCaptureRevealAction(
        presentation: SettingsCapturePresentation,
        settingsFrameIntersectsTarget: Bool
    ) -> SettingsLiveCaptureRevealAction {
        guard settingsFrameIntersectsTarget else { return .none }
        switch presentation {
        case .notPresent, .backgroundOccluded:
            return .none
        case .frontmost:
            return .orderFront
        case .backgroundVisible:
            return .orderBack
        }
    }
}
