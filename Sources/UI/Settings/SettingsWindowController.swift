import AppKit
import Carbon.HIToolbox
import UniformTypeIdentifiers

/// 设置窗口（左栏导航 + 右侧晶透玻璃分组卡片体系）
///
/// 布局纪律（740 × 600 恒定窗口，零高度跳变）：
/// - 左侧栏（196pt）：微冷灰半透衬底 + 标题「设置」+ 严格左对齐导航栏（固定 18pt 图标列）+
///   浮起白晶选中胶囊（CASpring 420/28/0.85 弹簧滑移）+ 底端静默版本号
/// - 右侧内容区（544pt）：页眉标题/副标题（与侧栏标题同基准线）+ 分组标题外置于卡片上方 +
///   `SettingsGlassCard` 晶透玻璃卡（56% 白晶透 + 0.5pt 细边 + 1pt 顶缘高光，零脏阴影）
/// - 控件统一 26pt 高 / 7pt 连续圆角节奏；编辑器热键双列严格右对齐；工具栏页自带实时迷你预览
/// - 六边形纪律：只依赖端口 `SettingsStoring`，适配器由合成根注入
@MainActor
final class SettingsWindowController: NSWindowController, NSWindowDelegate, NSPopoverDelegate {

    static let shared = SettingsWindowController()

    // MARK: - 状态

    private var store: (any SettingsStoring)?
    private var settings = AppSettings.defaultSettings

    private var windowBuilt = false
    private var builtTabs: Set<Tab> = []
    private var panesBuilt: Bool { !builtTabs.isEmpty }
    private weak var paneContainer: NSView?
    private var lastShowRefreshAt: CFTimeInterval = 0
    private var keyMonitor: Any?
    private var activeTabIndex: Int = -1
    private(set) var captureHideGeneration: UInt64 = 0

    private struct AIHostSnapshot: Sendable {
        let bundleKey: String
        let isRunning: Bool
        let appURL: URL?
    }

    private struct AIHostRowHandles {
        let bundleKey: String
        let rule: AgentHostRule
        let appURL: URL?
        let isRunning: Bool
        let dotView: NSView
        let statusLabel: NSTextField
    }
    private var aiHostRowHandles: [String: AIHostRowHandles] = [:]
    private var appIconCache: [String: NSImage] = [:]
    private var appURLCache: [String: URL?] = [:]
    private var aiWorkflowScanTask: Task<Void, Never>?
    private var aiWorkflowScanGeneration: UInt64 = 0
    private var lastHostSnapshots: [AIHostSnapshot]?
    private var lastMCPInspections: [MCPClientInspection]?
    private var lastSymlinkState: MCPSymlinkState?
    private var lastMCPHelperExists: Bool?

    private enum Tab: Int, CaseIterable {
        case general
        case exportPrivacy
        case aiWorkflow
        case toolbar
        case hotkey
        case about

        var title: String {
            switch self {
            case .general: return "通用"
            case .exportPrivacy: return "导出与脱敏"
            case .aiWorkflow: return "AI 工作流"
            case .toolbar: return "工具栏"
            case .hotkey: return "快捷键"
            case .about: return "关于"
            }
        }

        var symbol: String {
            switch self {
            case .general: return "gearshape.fill"
            case .exportPrivacy: return "shield.lefthalf.filled"
            case .aiWorkflow: return "paperplane.fill"
            case .toolbar: return "hammer.fill"
            case .hotkey: return "keyboard.fill"
            case .about: return "info.circle.fill"
            }
        }

        @MainActor
        var tint: NSColor {
            switch self {
            case .general: return NSColor(srgbRed: 0.0, green: 0.48, blue: 1.0, alpha: 1)
            case .exportPrivacy: return NSColor(srgbRed: 0.85, green: 0.28, blue: 0.36, alpha: 1)
            case .aiWorkflow: return NSColor(srgbRed: 0.16, green: 0.44, blue: 0.88, alpha: 1)
            case .toolbar: return NSColor(srgbRed: 0.35, green: 0.34, blue: 0.84, alpha: 1)
            case .hotkey: return NSColor(srgbRed: 0.92, green: 0.55, blue: 0.04, alpha: 1)
            case .about: return NSColor(srgbRed: 0.05, green: 0.58, blue: 0.53, alpha: 1)
            }
        }
    }

    private var tabRail: GlassTabRail!
    private let generalPane = NSView()
    private let exportPrivacyPane = NSView()
    private let aiWorkflowPane = NSView()
    private let toolbarPane = NSView()
    private let hotkeyPane = NSView()
    private let aboutPane = NSView()

    private var tabPanes: [NSView] {
        [generalPane, exportPrivacyPane, aiWorkflowPane, toolbarPane, hotkeyPane, aboutPane]
    }

    // 关于 tab 控件
    private var permDot: NSView?
    private var permPill: NSView?
    private var permBadgeLabel: NSTextField?
    private var permButtonRef: GlassMiniButton?
    private var permSubtitleLabel: NSTextField?
    // 辅助功能权限（智能框选表格/控件/网页元素用）
    private var axPermDot: NSView?
    private var axPermPill: NSView?
    private var axPermBadgeLabel: NSTextField?
    private var axPermButtonRef: GlassMiniButton?
    private var axPermSubtitleLabel: NSTextField?
    private var updateSwitch: GlassSwitch!
    private var updateSubtitleLabel: NSTextField!

    // 通用 & 导出与脱敏 tab 控件
    private var launchAtLoginSwitch: GlassSwitch!
    private var launchAtLoginHintRow: NSView!
    private var launchAtLoginHintLabel: NSTextField!
    private var launchAtLoginOpenBtn: GlassMiniButton!
    private var afterCapturePopup: GlassPopUpButton!
    private var pathSubtitleLabel: NSTextField!
    private var filenamePopup: GlassPopUpButton!
    private var historyStepper: GlassStepperControl!
    private var historyAutoCleanSegment: GlassSegmentedControl!
    private var historyCleanCountLabel: NSTextField!
    private var historyCleanUnstarredBtn: GlassMiniButton!
    private var historyCleanAllBtn: GlassMiniButton!
    private var autoIndexOCRSwitch: GlassSwitch!
    private var textClipboardEnabledSwitch: GlassSwitch!
    private var textClipboardStepper: GlassStepperControl!
    private var textClipboardAutoCleanSegment: GlassSegmentedControl!
    private var textClipboardDirectPasteSwitch: GlassSwitch!
    private var textClipboardIgnoredAppsField: SettingsGlassTextField!
    private var textClipboardCleanCountLabel: NSTextField!
    private var textClipboardCleanButton: GlassMiniButton!
    private var textClipboardObserver: NSObjectProtocol?
    private var smartClipboardSwitch: GlassSwitch!
    private var notifySwitch: GlassSwitch!
    private var soundSwitch: GlassSwitch!
    private var imageExportFormatSegment: GlassSegmentedControl!
    private var imageExportScaleSegment: GlassSegmentedControl!
    private var imageExportQualitySegment: GlassSegmentedControl!
    private var exportQualitySubtitleLabel: NSTextField!
    private var redactionKindChips: [SensitiveKind: GlassFilterChip] = [:]
    private var customKeywordsField: SettingsGlassTextField!
    private var customRegexField: SettingsGlassTextField!
    private var regexStatusLabel: NSTextField!
    private var customWhitelistField: SettingsGlassTextField!

    // AI 工作流 tab 控件
    private var aiDefaultTierSegment: GlassSegmentedControl!
    private var aiDefaultTierSubtitleLabel: NSTextField!
    private var aiOptimizeClipboardAndDragSwitch: GlassSwitch!
    private var aiShowToolbarButtonSwitch: GlassSwitch!
    private var aiAutoPasteSwitch: GlassSwitch!
    private var aiPreserveClipboardSwitch: GlassSwitch!
    private var aiHostListStack: NSStackView!
    private weak var aiHostInfoButton: SettingsInfoIconButton?
    private weak var aiHostStatusDot: NSView?
    private weak var aiHostStatusSubtitleLabel: NSTextField?
    private var aiShowUninstalledHosts = false
    private var aiHostRulesPopover: NSPopover?
    private var aiStoryboardFrameSegment: GlassSegmentedControl!
    private var aiStoryboardClickMarkerSwitch: GlassSwitch!
    private var aiStoryboardTimelineSwitch: GlassSwitch!
    private var aiMCPEnabledSwitch: GlassSwitch!
    private var aiMCPStatusDot: NSView?
    private var aiMCPStatusPill: NSView?
    private var aiMCPStatusBadgeLabel: NSTextField?
    private var aiMCPPathRow: NSView?
    private var aiMCPPathSubtitleLabel: NSTextField?
    private var aiMCPCopyHintLabel: NSTextField?
    private var aiMCPCopyFeedbackGeneration: Int = 0
    private var aiMCPClientListStack: NSStackView!
    private var aiShowUndetectedMCPClients = false
    private var aiSavingsAuditView: AISavingsAuditCardView?
    private var selectedAISavingsPeriod: AISavingsPeriod = .today
    private var selectedAISavingsScope: AISavingsScope = .all
    private var aiSavingsObserver: NSObjectProtocol?
    private var aiSavingsRefreshTask: Task<Void, Never>?

    // 工具栏 tab 控件
    private var toolbarSizeSegment: GlassSegmentedControl!
    private var toolbarPreview: ToolbarMiniPreviewView!
    private var toolbarOrderCardStack: NSStackView?

    // 快捷键 tab 控件
    private var regionRecorder: GlassHotkeyRecorderView!
    private var fullScreenRecorder: GlassHotkeyRecorderView!
    private var recordVideoRecorder: GlassHotkeyRecorderView!
    private var recordGIFRecorder: GlassHotkeyRecorderView!
    private var historySpotlightRecorder: GlassHotkeyRecorderView!
    private var textClipboardRecorder: GlassHotkeyRecorderView!
    private var editorRecorders: [String: GlassHotkeyRecorderView] = [:]
    private var spotlightRecorders: [String: GlassHotkeyRecorderView] = [:]
    private var hotkeyHintBanner: NSView!
    private var hotkeyHintLabel: NSTextField!

    private init() {
        super.init(window: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("unsupported") }

    // MARK: - 尺寸规格

    private static let sidebarWidth: CGFloat = 196
    private static let contentWidth: CGFloat = 544
    private static let windowHeight: CGFloat = 600
    private static let contentPaddingH: CGFloat = 28
    private static let cardWidth: CGFloat = contentWidth - contentPaddingH * 2   // 488
    private static let cardInnerPaddingH: CGFloat = 14
    private static let rowWidth: CGFloat = cardWidth - cardInnerPaddingH * 2    // 460

    // MARK: - 公开生命周期

    var isVisible: Bool { window?.isVisible ?? false }

    var isVisibleOnActiveSpace: Bool {
        guard let window else { return false }
        return window.isVisible && !window.isMiniaturized && window.isOnActiveSpace
    }

    var windowFrameGlobal: CGRect? {
        window?.frame
    }

    var windowID: CGWindowID? {
        guard let window, window.isVisible, window.windowNumber > 0 else { return nil }
        return CGWindowID(window.windowNumber)
    }

    /// 采集截图/滚动/录屏会话开始瞬间设置窗的真实层级状态
    func capturePresentation(frontmostPID: Int?) -> SettingsCapturePresentation {
        guard let window else { return .notPresent }
        let ownPID = Int(NSRunningApplication.current.processIdentifier)
        let isSnapcutFrontmost = (frontmostPID == ownPID)
        let isSettingsKeyOrMain = window.isKeyWindow || window.isMainWindow
        let otherKeyWindow: Bool = {
            guard let key = NSApp.keyWindow, key !== window else { return false }
            // MenuBarExtra / TrayPopover 弹出面板关闭瞬间 keyWindow 可能是托盘宿主，不视为其他持久浮窗
            let className = NSStringFromClass(type(of: key))
            if className.contains("MenuBarExtra") || className.contains("StatusBar") || className.contains("TrayPopover") {
                return false
            }
            return true
        }()
        let isOccluded = !window.occlusionState.contains(.visible)
        return SettingsCapturePolicy.classify(
            isVisible: window.isVisible,
            isMiniaturized: window.isMiniaturized,
            isOnActiveSpace: window.isOnActiveSpace,
            isSnapcutFrontmost: isSnapcutFrontmost,
            isSettingsKeyOrMain: isSettingsKeyOrMain,
            hasOtherSnapcutKeyWindow: otherKeyWindow,
            isOccluded: isOccluded
        )
    }

    @discardableResult
    func orderOutForCapture() -> UInt64 {
        captureHideGeneration &+= 1
        window?.orderOut(nil)
        Log.event(.app, "settings.window.orderOutForCapture", ["gen": "\(captureHideGeneration)"])
        return captureHideGeneration
    }

    /// 进入滚动截图或屏幕录制时把设置窗按原层级放回屏幕（不改变激活策略、不抢占覆盖层键盘焦点），并返回其 CGWindowID 供 SCK 放行入镜
    func restoreForScrollCapture(orderFront: Bool = true) -> CGWindowID? {
        guard let window else { return nil }
        captureHideGeneration &+= 1
        if orderFront {
            window.orderFront(nil)
        } else {
            window.orderBack(nil)
        }
        window.displayIfNeeded()
        let winID = CGWindowID(window.windowNumber)
        Log.event(.app, "settings.window.restoreForScroll", [
            "winID": "\(winID)",
            "order": orderFront ? "front" : "back",
        ])
        return winID > 0 ? winID : nil
    }

    func restoreAfterCapture() {
        guard let window else { return }
        captureHideGeneration &+= 1
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        Log.event(.app, "settings.window.restoreAfterCapture")
    }

    /// 将原本打开但非前台的设置窗安静放回底层，绝不激活 Snapcut 抢夺目标 App / 浮窗焦点。
    /// 若传入 `expectedHideGeneration`，仅当自该次暂隐以来用户未主动重新打开/关闭设置窗且窗口仍处于隐藏态时才执行。
    func restoreQuietlyWithoutActivating(expectedHideGeneration: UInt64? = nil) {
        guard let window else { return }
        if let expected = expectedHideGeneration {
            guard captureHideGeneration == expected, !window.isVisible else { return }
        }
        window.orderBack(nil)
        Log.event(.app, "settings.window.restoreQuietly", ["gen": "\(captureHideGeneration)"])
    }

    /// 返回当前活跃设置页 `NSScrollView` 的垂直滚动归一化进度 `[0, 1]`（0 = 顶部，1 = 底部）。
    /// 仅当设置窗可见、当前页滚动区屏幕矩形与 `rect` 相交且内容高度超出可视区（可滚动）时返回非 nil。
    func activeScrollNormalizedProgress(forGlobalRect rect: CGRect) -> Double? {
        guard let window, window.isVisible,
              let activeTab = Tab(rawValue: activeTabIndex),
              builtTabs.contains(activeTab) else {
            return nil
        }
        let activePane = pane(for: activeTab)
        guard let scrollView = Self.findFirstScrollView(in: activePane),
              let docView = scrollView.documentView else {
            return nil
        }
        let scrollRectInWindow = scrollView.convert(scrollView.bounds, to: nil)
        let scrollRectGlobal = window.convertToScreen(scrollRectInWindow)
        guard scrollRectGlobal.intersects(rect) else { return nil }
        let clipBounds = scrollView.contentView.bounds
        let docHeight = docView.bounds.height
        let visibleHeight = clipBounds.height
        let maxScroll = docHeight - visibleHeight
        guard maxScroll > 4 else { return nil }
        let offsetY = docView.isFlipped ? clipBounds.origin.y : (maxScroll - clipBounds.origin.y)
        return min(1.0, max(0.0, Double(offsetY / maxScroll)))
    }

    private static func findFirstScrollView(in root: NSView) -> NSScrollView? {
        if let sv = root as? NSScrollView { return sv }
        for sub in root.subviews {
            if let found = findFirstScrollView(in: sub) { return found }
        }
        return nil
    }

    func show(store: SettingsStoring) {
        self.store = store
        settings = store.load()
        ensureWindow()
        captureHideGeneration &+= 1
        installTextClipboardObserver()
        installAISavingsObserver()
        refreshActiveTab(forceAsyncScan: true)
        lastShowRefreshAt = CACurrentMediaTime()
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        if let window {
            let origin = DisplayRegistry.centerOrigin(for: window.frame.size)
            window.setFrameOrigin(origin)
        }
        window?.makeKeyAndOrderFront(nil)
        Log.event(.app, "settings.window.open")
    }

    @MainActor
    func reloadAIWorkflowIfLoaded() {
        guard builtTabs.contains(.aiWorkflow) else { return }
        let activeStore = store ?? UserDefaultsSettingsStore()
        settings = activeStore.load()
        refreshAIWorkflowUI(forceAsyncScan: true)
    }

    // MARK: - 窗口构建

    private func ensureWindow() {
        guard !windowBuilt else { return }
        windowBuilt = true

        let initialSize = CGSize(
            width: Self.sidebarWidth + Self.contentWidth,
            height: Self.windowHeight
        )
        let win = NSWindow(
            contentRect: NSRect(origin: .zero, size: initialSize),
            styleMask: [.titled, .closable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        win.title = "Snapcut 设置"
        win.isReleasedWhenClosed = false
        win.animationBehavior = .none
        win.appearance = NSAppearance(named: .aqua)
        win.titlebarAppearsTransparent = true
        win.isOpaque = false
        win.backgroundColor = .clear
        win.titleVisibility = .hidden
        win.isMovableByWindowBackground = true
        win.delegate = self

        let container = NSView(frame: NSRect(origin: .zero, size: initialSize))
        container.wantsLayer = true

        // 全窗澄澈磨砂铺底（.aqua + .menu behindWindow）
        let windowGlass = AdaptiveGlassView(
            cornerRadius: 0,
            strokeWidth: 0,
            dynamicStrokeColor: .clear
        )
        windowGlass.appearance = NSAppearance(named: .aqua)
        windowGlass.material = .menu
        windowGlass.blendingMode = .behindWindow
        windowGlass.state = .active
        windowGlass.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(windowGlass)
        NSLayoutConstraint.activate([
            windowGlass.topAnchor.constraint(equalTo: container.topAnchor),
            windowGlass.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            windowGlass.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            windowGlass.trailingAnchor.constraint(equalTo: container.trailingAnchor),
        ])

        // 左侧栏：略沉一层（黑 2.5%）区分导航区与内容区
        let sidebar = NSView()
        sidebar.wantsLayer = true
        sidebar.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.025).cgColor
        sidebar.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(sidebar)
        NSLayoutConstraint.activate([
            sidebar.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            sidebar.topAnchor.constraint(equalTo: container.topAnchor),
            sidebar.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            sidebar.widthAnchor.constraint(equalToConstant: Self.sidebarWidth),
        ])

        let titleLabel = NSTextField(labelWithString: "设置")
        titleLabel.font = .systemFont(ofSize: 19, weight: .bold)
        titleLabel.textColor = DesignTokens.label1
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        sidebar.addSubview(titleLabel)
        NSLayoutConstraint.activate([
            titleLabel.leadingAnchor.constraint(equalTo: sidebar.leadingAnchor, constant: 22),
            titleLabel.topAnchor.constraint(equalTo: sidebar.topAnchor, constant: 46),
        ])

        tabRail = GlassTabRail(items: Tab.allCases.map {
            .init(title: $0.title, symbol: $0.symbol, tint: $0.tint)
        })
        tabRail.onSelect = { [weak self] index in self?.selectTab(index) }
        tabRail.translatesAutoresizingMaskIntoConstraints = false
        sidebar.addSubview(tabRail)
        NSLayoutConstraint.activate([
            tabRail.leadingAnchor.constraint(equalTo: sidebar.leadingAnchor),
            tabRail.trailingAnchor.constraint(equalTo: sidebar.trailingAnchor),
            tabRail.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: 18),
        ])

        let version = (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? "0.2.0"
        let sidebarFooter = NSTextField(labelWithString: "Snapcut \(version)")
        sidebarFooter.font = DesignTokens.Font.note
        sidebarFooter.textColor = DesignTokens.label3
        sidebarFooter.translatesAutoresizingMaskIntoConstraints = false
        sidebar.addSubview(sidebarFooter)
        NSLayoutConstraint.activate([
            sidebarFooter.leadingAnchor.constraint(equalTo: sidebar.leadingAnchor, constant: 22),
            sidebarFooter.bottomAnchor.constraint(equalTo: sidebar.bottomAnchor, constant: -18),
        ])

        // 侧栏与内容区间的 0.5pt 分隔线
        let divider = SettingsHairlineView()
        divider.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(divider)
        NSLayoutConstraint.activate([
            divider.leadingAnchor.constraint(equalTo: sidebar.trailingAnchor),
            divider.topAnchor.constraint(equalTo: container.topAnchor),
            divider.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            divider.widthAnchor.constraint(equalToConstant: 0.5),
        ])

        // 右侧内容底薄白纱提亮，与左侧栏拉出层次
        let contentBackdrop = NSView()
        contentBackdrop.wantsLayer = true
        contentBackdrop.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.14).cgColor
        contentBackdrop.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(contentBackdrop)
        NSLayoutConstraint.activate([
            contentBackdrop.leadingAnchor.constraint(equalTo: divider.trailingAnchor),
            contentBackdrop.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            contentBackdrop.topAnchor.constraint(equalTo: container.topAnchor),
            contentBackdrop.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ])

        let contentHost = NSView()
        contentHost.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(contentHost)
        NSLayoutConstraint.activate([
            contentHost.leadingAnchor.constraint(equalTo: divider.trailingAnchor),
            contentHost.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            contentHost.topAnchor.constraint(equalTo: container.topAnchor),
            contentHost.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ])
        paneContainer = contentHost

        win.contentView = container
        window = win
        if activeTabIndex < 0 {
            selectTab(Tab.general.rawValue, animated: false, refresh: false)
        } else if let currentTab = Tab(rawValue: activeTabIndex) {
            ensurePaneBuilt(for: currentTab)
        }
        installKeyMonitor()
    }

    // MARK: - Tab 切换（0.15s ease-out 淡入 + 轻上浮）

    private func commitActiveTextInput() {
        if window?.firstResponder is NSTextView {
            window?.makeFirstResponder(nil)
        }
    }

    private func selectTab(_ index: Int, animated: Bool = true, refresh: Bool = true) {
        let panes = tabPanes
        guard panes.indices.contains(index), let targetTab = Tab(rawValue: index) else { return }
        let previousIndex = activeTabIndex
        guard previousIndex != index || !builtTabs.contains(targetTab) || panes[index].isHidden else { return }
        activeTabIndex = index

        commitActiveTextInput()
        stopOtherRecorders(except: nil)
        closeAIHostRulesPopover()
        tabRail?.setSelectedIndex(index, animated: animated)

        ensurePaneBuilt(for: targetTab)
        if refresh {
            refreshTab(targetTab, forceAsyncScan: true)
        }

        let incoming = pane(for: targetTab)
        incoming.wantsLayer = true
        let outgoing: NSView? = if previousIndex >= 0,
                                  previousIndex != index,
                                  let previousTab = Tab(rawValue: previousIndex),
                                  builtTabs.contains(previousTab) {
            pane(for: previousTab)
        } else {
            nil
        }

        for tab in builtTabs where tab.rawValue != index && tab.rawValue != previousIndex {
            let p = pane(for: tab)
            p.layer?.removeAllAnimations()
            p.isHidden = true
            p.alphaValue = 1
        }

        guard animated, let outgoing, !DesignTokens.Motion.reduceMotion else {
            outgoing?.layer?.removeAllAnimations()
            outgoing?.isHidden = true
            outgoing?.alphaValue = 1
            incoming.layer?.removeAllAnimations()
            incoming.isHidden = false
            incoming.alphaValue = 1
            if let layer = incoming.layer {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                layer.opacity = 1
                layer.transform = CATransform3DIdentity
                CATransaction.commit()
            }
            return
        }

        // 旧页轻快淡出，防止新旧硬切；完成回调校验 activeTabIndex，快速连切绝不误藏当前页
        outgoing.wantsLayer = true
        if let outLayer = outgoing.layer {
            let outStartOpacity = outLayer.presentation()?.opacity ?? outLayer.opacity
            outLayer.removeAllAnimations()
            CATransaction.begin()
            CATransaction.setCompletionBlock { [weak self, weak outgoing] in
                guard let self, let outgoing else { return }
                if self.activeTabIndex != previousIndex {
                    outgoing.isHidden = true
                    if let l = outgoing.layer {
                        CATransaction.begin()
                        CATransaction.setDisableActions(true)
                        l.opacity = 1
                        CATransaction.commit()
                    }
                }
            }
            CATransaction.setDisableActions(true)
            outLayer.opacity = 0
            let outFade = CABasicAnimation(keyPath: "opacity")
            outFade.fromValue = outStartOpacity
            outFade.toValue = Float(0)
            outFade.duration = 0.11
            outFade.timingFunction = DesignTokens.Motion.easeOutStrong
            outLayer.add(outFade, forKey: "tab.out")
            CATransaction.commit()
        } else {
            outgoing.isHidden = true
        }

        // 新页按 Tab 方向做显式 8pt 轻滑入 + 淡入（显式 CABasicAnimation 绕开 AppKit 隐式屏蔽）
        incoming.isHidden = false
        incoming.alphaValue = 1
        let startOffsetY: CGFloat = index > previousIndex ? -8 : 8
        if let inLayer = incoming.layer {
            inLayer.removeAllAnimations()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            inLayer.opacity = 1
            inLayer.transform = CATransform3DIdentity
            CATransaction.commit()

            let fadeIn = CABasicAnimation(keyPath: "opacity")
            fadeIn.fromValue = Float(0)
            fadeIn.toValue = Float(1)
            fadeIn.duration = 0.22
            fadeIn.timingFunction = DesignTokens.Motion.easeOutStrong

            let glideIn = CABasicAnimation(keyPath: "transform.translation.y")
            glideIn.fromValue = startOffsetY
            glideIn.toValue = CGFloat(0)
            glideIn.duration = 0.22
            glideIn.timingFunction = DesignTokens.Motion.easeOutStrong

            inLayer.add(fadeIn, forKey: "tab.in.opacity")
            inLayer.add(glideIn, forKey: "tab.in.glide")
        }
    }

    // MARK: - 窗口代理

    func windowDidBecomeKey(_ notification: Notification) {
        installKeyMonitor()
        installTextClipboardObserver()
        installAISavingsObserver()
        guard CACurrentMediaTime() - lastShowRefreshAt >= 0.6 else { return }
        guard let activeTab = Tab(rawValue: activeTabIndex), builtTabs.contains(activeTab) else { return }
        switch activeTab {
        case .general:
            refreshLaunchAtLoginStatus()
            refreshHistoryCleanRow()
            refreshTextClipboardCleanRow()
        case .aiWorkflow:
            let preferredHost = AgentHostTracker.shared.preferredHost(pinnedBundleID: nil, settings: settings.aiWorkflowConfig)
            updateAIHostHeaderSummary(preferredHost: preferredHost)
            startAIWorkflowAsyncScan()
        case .about:
            refreshPermissionStatus()
            refreshUpdateStatus()
        case .exportPrivacy, .toolbar, .hotkey:
            break
        }
    }

    func windowWillClose(_ notification: Notification) {
        commitActiveTextInput()
        closeAIHostRulesPopover()
        removeKeyMonitor()
        removeTextClipboardObserver()
        removeAISavingsObserver()
        aiSavingsRefreshTask?.cancel()
        aiSavingsRefreshTask = nil
        aiWorkflowScanTask?.cancel()
        aiWorkflowScanTask = nil
        aiWorkflowScanGeneration &+= 1
        appIconCache.removeAll()
        appURLCache.removeAll()
        lastHostSnapshots = nil
        lastMCPInspections = nil
        lastSymlinkState = nil
        lastMCPHelperExists = nil
        regionRecorder?.endRecordingIfNeeded()
        fullScreenRecorder?.endRecordingIfNeeded()
        recordVideoRecorder?.endRecordingIfNeeded()
        recordGIFRecorder?.endRecordingIfNeeded()
        historySpotlightRecorder?.endRecordingIfNeeded()
        textClipboardRecorder?.endRecordingIfNeeded()
        for r in editorRecorders.values { r.endRecordingIfNeeded() }
        for r in spotlightRecorders.values { r.endRecordingIfNeeded() }
        captureHideGeneration &+= 1
        NSApp.setActivationPolicy(.accessory)
        Log.event(.app, "settings.window.close")
    }

    private func installKeyMonitor() {
        guard keyMonitor == nil else { return }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self,
                  let win = self.window,
                  win.isVisible,
                  win.isKeyWindow,
                  event.window === win else { return event }
            let mods = event.modifierFlags.intersection([.command, .option, .control, .shift])
            let isW = Int(event.keyCode) == kVK_ANSI_W
                || event.charactersIgnoringModifiers?.lowercased() == "w"
            if mods == .command, isW {
                win.close()
                return nil
            }
            if Int(event.keyCode) == kVK_Escape, mods.isEmpty {
                if let recorder = win.firstResponder as? GlassHotkeyRecorderView, recorder.isRecording {
                    return event
                }
                if win.firstResponder is NSTextView {
                    return event
                }
                win.close()
                return nil
            }
            return event
        }
    }

    private func removeKeyMonitor() {
        if let keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
            self.keyMonitor = nil
        }
    }

    // MARK: - Panes 按需构建

    private func pane(for tab: Tab) -> NSView {
        switch tab {
        case .general: return generalPane
        case .exportPrivacy: return exportPrivacyPane
        case .aiWorkflow: return aiWorkflowPane
        case .toolbar: return toolbarPane
        case .hotkey: return hotkeyPane
        case .about: return aboutPane
        }
    }

    private func ensurePaneBuilt(for tab: Tab) {
        guard !builtTabs.contains(tab) else { return }
        builtTabs.insert(tab)
        let targetPane = pane(for: tab)
        if let paneContainer, targetPane.superview !== paneContainer {
            targetPane.wantsLayer = true
            targetPane.translatesAutoresizingMaskIntoConstraints = false
            paneContainer.addSubview(targetPane)
            NSLayoutConstraint.activate([
                targetPane.leadingAnchor.constraint(equalTo: paneContainer.leadingAnchor),
                targetPane.trailingAnchor.constraint(equalTo: paneContainer.trailingAnchor),
                targetPane.topAnchor.constraint(equalTo: paneContainer.topAnchor),
                targetPane.bottomAnchor.constraint(equalTo: paneContainer.bottomAnchor),
            ])
        }
        switch tab {
        case .general:
            buildGeneralPane()
        case .exportPrivacy:
            buildExportPrivacyPane()
        case .aiWorkflow:
            buildAIWorkflowPane()
        case .toolbar:
            buildToolbarPane()
        case .hotkey:
            buildHotkeyPane()
        case .about:
            buildAboutPane()
        }
    }

    // MARK: - 1. 通用 Tab

    private func buildGeneralPane() {
        let header = makePageHeader(
            title: "通用",
            subtitle: "启动方式、视觉记忆历史、提示反馈与配置备份"
        )

        // 启动
        launchAtLoginSwitch = GlassSwitch()
        launchAtLoginSwitch.target = self
        launchAtLoginSwitch.action = #selector(launchAtLoginToggled(_:))

        launchAtLoginHintLabel = NSTextField(labelWithString: "")
        launchAtLoginHintLabel.font = DesignTokens.Font.note
        launchAtLoginHintLabel.lineBreakMode = .byWordWrapping
        launchAtLoginHintLabel.translatesAutoresizingMaskIntoConstraints = false

        launchAtLoginOpenBtn = GlassMiniButton(title: "打开登录项…")
        launchAtLoginOpenBtn.target = self
        launchAtLoginOpenBtn.action = #selector(openLoginItemsSettings)

        let hintSpacer = makeHorizontalSpacer()
        let hintStack = NSStackView(views: [launchAtLoginHintLabel, hintSpacer, launchAtLoginOpenBtn])
        hintStack.orientation = .horizontal
        hintStack.alignment = .centerY
        hintStack.spacing = 8
        hintStack.translatesAutoresizingMaskIntoConstraints = false
        hintStack.widthAnchor.constraint(equalToConstant: Self.rowWidth).isActive = true
        launchAtLoginHintRow = hintStack
        launchAtLoginHintRow.isHidden = true

        let launchRow = settingRow(
            "登录时自动启动",
            subtitle: "开机后在菜单栏静默待命",
            trailing: [launchAtLoginSwitch]
        )
        let startupStack = NSStackView(views: [launchRow, launchAtLoginHintRow])
        startupStack.orientation = .vertical
        startupStack.alignment = .leading
        startupStack.spacing = 6
        let startupSection = makeSection(
            title: "启动",
            symbol: "power",
            rows: [startupStack]
        )

        // 视觉记忆历史
        historyStepper = GlassStepperControl(
            value: settings.historyLimit,
            minValue: AppSettings.historyLimitRange.lowerBound,
            maxValue: AppSettings.historyLimitRange.upperBound,
            unitSuffix: "条"
        )
        historyStepper.onValueChange = { [weak self] newValue in
            guard let self else { return }
            if self.settings.historyLimit != newValue {
                self.settings.historyLimit = newValue
                self.persist()
            }
        }

        autoIndexOCRSwitch = GlassSwitch()
        autoIndexOCRSwitch.target = self
        autoIndexOCRSwitch.action = #selector(autoIndexOCRToggled(_:))

        let historySection = makeSection(
            title: "视觉记忆历史",
            symbol: "clock.arrow.circlepath",
            rows: [
                settingRow("历史保留数量", trailing: [historyStepper]),
                autoCleanHistoryRow(),
                manualCleanHistoryRow(),
                recordingsHistoryRow(),
                settingRow("后台自动识别文字", subtitle: "为截图建立本地 OCR 索引以便快速搜索", trailing: [autoIndexOCRSwitch]),
            ]
        )

        // 文本剪贴板历史
        textClipboardEnabledSwitch = GlassSwitch()
        textClipboardEnabledSwitch.target = self
        textClipboardEnabledSwitch.action = #selector(textClipboardEnabledToggled(_:))

        textClipboardStepper = GlassStepperControl(
            value: settings.textClipboardLimit,
            minValue: AppSettings.textClipboardLimitRange.lowerBound,
            maxValue: AppSettings.textClipboardLimitRange.upperBound,
            unitSuffix: "条"
        )
        textClipboardStepper.onValueChange = { [weak self] newValue in
            guard let self else { return }
            if self.settings.textClipboardLimit != newValue {
                self.settings.textClipboardLimit = newValue
                self.persist()
            }
        }

        textClipboardDirectPasteSwitch = GlassSwitch()
        textClipboardDirectPasteSwitch.target = self
        textClipboardDirectPasteSwitch.action = #selector(textClipboardDirectPasteToggled(_:))

        textClipboardIgnoredAppsField = SettingsGlassTextField(
            width: Self.rowWidth,
            placeholder: "例如：Terminal, 1Password（逗号分隔，密码管理器已默认忽略）"
        )
        textClipboardIgnoredAppsField.onCommit = { [weak self] text in
            self?.commitTextClipboardIgnoredApps(text)
        }
        let textClipboardIgnoredAppsRow = makeVerticalFieldRow(
            title: "忽略的应用",
            subtitle: "逗号分隔应用名称或 Bundle ID，命中的应用复制内容不入库",
            field: textClipboardIgnoredAppsField
        )

        let textClipboardSection = makeSection(
            title: "系统文本剪贴板历史（可选副驾 · 默认关闭）",
            symbol: "clipboard",
            rows: [
                settingRow(
                    "启用系统文本剪贴板历史",
                    subtitle: "仅当未安装 Raycast / Maccy 等专用剪贴板工具时建议开启；关闭后零后台监听",
                    subtitleLines: 2,
                    trailing: [textClipboardEnabledSwitch]
                ),
                settingRow("历史保留数量", trailing: [textClipboardStepper]),
                textClipboardAutoCleanRow(),
                settingRow(
                    "回车直接粘贴到原应用",
                    subtitle: "需授予辅助功能权限；未授权时自动降级为仅复制",
                    subtitleLines: 2,
                    trailing: [textClipboardDirectPasteSwitch]
                ),
                textClipboardIgnoredAppsRow,
                textClipboardCleanRow(),
            ]
        )

        // 反馈
        notifySwitch = GlassSwitch()
        notifySwitch.target = self
        notifySwitch.action = #selector(notifyToggled(_:))
        smartClipboardSwitch = GlassSwitch()
        smartClipboardSwitch.target = self
        smartClipboardSwitch.action = #selector(smartClipboardToggled(_:))
        soundSwitch = GlassSwitch()
        soundSwitch.target = self
        soundSwitch.action = #selector(soundToggled(_:))

        let notifySection = makeSection(
            title: "反馈",
            symbol: "bell",
            rows: [
                settingRow("复制后显示通知", trailing: [notifySwitch]),
                settingRow(
                    "剪贴板复制图片自动识图提示",
                    subtitle: "在其他 App 复制含文字或二维码的图片时，右下角轻提示贴图划词与取字（默认关闭）",
                    subtitleLines: 2,
                    trailing: [smartClipboardSwitch]
                ),
                settingRow("截图音效", trailing: [soundSwitch]),
            ]
        )

        // 配置备份与还原
        let exportConfigBtn = GlassMiniButton(title: "导出配置…")
        exportConfigBtn.target = self
        exportConfigBtn.action = #selector(exportSettingsClicked)

        let importConfigBtn = GlassMiniButton(title: "导入配置…")
        importConfigBtn.target = self
        importConfigBtn.action = #selector(importSettingsClicked)

        let backupSection = makeSection(
            title: "配置备份",
            symbol: "externaldrive",
            rows: [
                settingRow(
                    "配置备份",
                    subtitle: "导出或还原快捷键、导出偏好与自定义脱敏规则",
                    subtitleLines: 2,
                    trailing: [exportConfigBtn, importConfigBtn]
                ),
            ]
        )

        installFixedHeaderPage(header: header, sections: [
            startupSection,
            historySection,
            textClipboardSection,
            notifySection,
            backupSection,
        ], into: generalPane)
    }

    // MARK: - 2. 导出与脱敏 Tab

    private func buildExportPrivacyPane() {
        let header = makePageHeader(
            title: "导出与脱敏",
            subtitle: "图片导出格式、1× 逻辑分辨率与自动隐私脱敏规则"
        )

        // 卡片 1：截图与导出（合并原保存路径、命名与导出格式偏好）
        afterCapturePopup = GlassPopUpButton()
        afterCapturePopup.widthAnchor.constraint(equalToConstant: 156).isActive = true
        afterCapturePopup.configure(
            items: AppSettings.AfterCaptureAction.allCases.map { (Self.afterCaptureLabel($0), $0.rawValue) },
            selectedRawValue: settings.afterCapture.rawValue
        )
        afterCapturePopup.onSelect = { [weak self] raw in self?.afterCaptureChanged(raw) }

        let chooseButton = GlassMiniButton(title: "更改…")
        chooseButton.target = self
        chooseButton.action = #selector(chooseDirectory(_:))

        let (saveDirRow, saveDirSub) = settingRowWithMutableSubtitle(
            "保存目录",
            initialSubtitle: settings.saveDirectoryPath,
            subtitleSymbol: "folder",
            subtitleTint: DesignTokens.label2,
            trailing: [chooseButton]
        )
        pathSubtitleLabel = saveDirSub
        pathSubtitleLabel.lineBreakMode = .byTruncatingMiddle

        filenamePopup = GlassPopUpButton()
        filenamePopup.widthAnchor.constraint(equalToConstant: 156).isActive = true
        filenamePopup.configure(
            items: AppSettings.FilenameStyle.allCases.map { (Self.filenameLabel($0), $0.rawValue) },
            selectedRawValue: settings.filenameStyle.rawValue
        )
        filenamePopup.onSelect = { [weak self] raw in self?.filenameChanged(raw) }

        imageExportFormatSegment = GlassSegmentedControl(
            titles: ImageExportFormat.allCases.map(\.displayName)
        )
        imageExportFormatSegment.onSelect = { [weak self] index in
            self?.imageExportFormatChanged(index)
        }

        imageExportScaleSegment = GlassSegmentedControl(
            titles: ImageExportScale.allCases.map(\.shortLabel)
        )
        imageExportScaleSegment.onSelect = { [weak self] index in
            self?.imageExportScaleChanged(index)
        }

        imageExportQualitySegment = GlassSegmentedControl(
            titles: Self.exportQualityPresets.map(\.label)
        )
        imageExportQualitySegment.onSelect = { [weak self] index in
            self?.imageExportQualityChanged(index)
        }

        let (exportQualityRow, exportQualitySub) = settingRowWithMutableSubtitle(
            "压缩质量",
            initialSubtitle: Self.qualitySubtitle(for: settings.imageExportFormat),
            subtitleLines: 2,
            trailing: [imageExportQualitySegment]
        )
        exportQualitySubtitleLabel = exportQualitySub

        let captureExportSection = makeSection(
            title: "截图与导出",
            symbol: "camera.viewfinder",
            rows: [
                settingRow("截图完成后", trailing: [afterCapturePopup]),
                saveDirRow,
                settingRow("文件命名", trailing: [filenamePopup]),
                settingRow("导出格式", subtitle: "保存文件时默认使用的图片格式", trailing: [imageExportFormatSegment]),
                settingRow(
                    "导出分辨率",
                    subtitle: "1× 逻辑尺寸同步作用于复制与保存，高分屏体积直降约 75%",
                    subtitleLines: 2,
                    trailing: [imageExportScaleSegment]
                ),
                exportQualityRow,
            ]
        )

        // 卡片 2：自动脱敏
        let builtInRow = builtInRedactionRow()

        customKeywordsField = SettingsGlassTextField(
            width: Self.rowWidth,
            placeholder: "例如：internal.example.com, 内部代号"
        )
        customKeywordsField.onCommit = { [weak self] text in
            self?.commitCustomKeywords(text)
        }
        let customKeywordsRow = makeVerticalFieldRow(
            title: "自定义敏感词",
            subtitle: "逗号分隔，大小写不敏感，如公司域名、工号前缀",
            field: customKeywordsField
        )

        customRegexField = SettingsGlassTextField(
            width: Self.rowWidth,
            placeholder: "例如：order_id=([A-Z0-9]{8,}); token_[a-z0-9]+"
        )
        regexStatusLabel = NSTextField(labelWithString: "")
        regexStatusLabel.font = DesignTokens.Font.note
        regexStatusLabel.maximumNumberOfLines = 2
        regexStatusLabel.lineBreakMode = .byWordWrapping
        regexStatusLabel.translatesAutoresizingMaskIntoConstraints = false
        regexStatusLabel.widthAnchor.constraint(equalToConstant: Self.rowWidth).isActive = true

        customRegexField.onTextChange = { [weak self] text in
            self?.updateRegexStatusLabel(for: text)
        }
        customRegexField.onCommit = { [weak self] text in
            self?.commitCustomRegex(text)
        }
        let customRegexRow = makeVerticalFieldRow(
            title: "自定义正则",
            subtitle: "分号分隔，支持捕获组 1 仅打码值（如 order_id=([A-Z0-9]{8,})）",
            field: customRegexField,
            footerView: regexStatusLabel
        )

        customWhitelistField = SettingsGlassTextField(
            width: Self.rowWidth,
            placeholder: "例如：example.com, test@demo.com"
        )
        customWhitelistField.onCommit = { [weak self] text in
            self?.commitWhitelistKeywords(text)
        }
        let whitelistRow = makeVerticalFieldRow(
            title: "脱敏白名单",
            subtitle: "逗号分隔，命中的关键词豁免打码",
            field: customWhitelistField
        )

        let redactionSection = makeSection(
            title: "自动脱敏",
            symbol: "eye.slash",
            rows: [
                builtInRow,
                customKeywordsRow,
                customRegexRow,
                whitelistRow,
            ]
        )

        installFixedHeaderPage(header: header, sections: [
            captureExportSection,
            redactionSection,
        ], into: exportPrivacyPane)
    }

    // MARK: - 3. AI 工作流 Tab

    private static let defaultMCPCopyHint = "一键写入稳定入口，切换开发/正式版无需再改配置"

    private static func aiTierSubtitle(for tier: AIImageQualityTier) -> String {
        switch tier {
        case .standard:
            return "长边 ≤ 1568px · 约 120–250 KB（较 Retina 省 ~79% Token）"
        case .compact:
            return "长边 ≤ 1024px · 约 50–110 KB（适合多图连发与长对话）"
        }
    }

    private func buildAIWorkflowPane() {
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

    // MARK: - 4. 工具栏 Tab

    private func buildToolbarPane() {
        let resetButton = GlassMiniButton(title: "恢复默认")
        resetButton.target = self
        resetButton.action = #selector(resetToolbarDefaults)

        let header = makePageHeader(
            title: "工具栏",
            subtitle: "调整标注工具栏尺寸与排序；颜色、线宽、字号与打码风格会自动跨会话记忆",
            trailing: resetButton
        )

        // 外观 + 实时预览
        toolbarSizeSegment = GlassSegmentedControl(titles: ["紧凑", "标准", "大号"])
        toolbarSizeSegment.onSelect = { [weak self] index in
            self?.toolbarSizeChanged(index)
        }

        toolbarPreview = ToolbarMiniPreviewView()
        toolbarPreview.widthAnchor.constraint(equalToConstant: Self.rowWidth).isActive = true
        toolbarPreview.update(order: settings.toolbarOrderSafe(), size: settings.toolbarSize)

        let previewWrapper = NSStackView(views: [toolbarPreview])
        previewWrapper.orientation = .vertical
        previewWrapper.alignment = .centerX
        previewWrapper.edgeInsets = NSEdgeInsets(top: 10, left: 0, bottom: 10, right: 0)
        previewWrapper.translatesAutoresizingMaskIntoConstraints = false
        previewWrapper.widthAnchor.constraint(equalToConstant: Self.rowWidth).isActive = true

        let appearanceSection = makeSection(
            title: "外观与预览",
            symbol: "slider.horizontal.3",
            rows: [
                settingRow("工具栏大小", trailing: [toolbarSizeSegment]),
                previewWrapper,
            ]
        )

        // 工具排序
        let orderCard = SettingsGlassCard()
        let orderStack = NSStackView()
        orderStack.orientation = .vertical
        orderStack.alignment = .leading
        orderStack.spacing = 0
        orderStack.edgeInsets = NSEdgeInsets(top: 0, left: Self.cardInnerPaddingH, bottom: 0, right: Self.cardInnerPaddingH)
        orderStack.translatesAutoresizingMaskIntoConstraints = false
        orderCard.contentContainer.addSubview(orderStack)
        NSLayoutConstraint.activate([
            orderStack.topAnchor.constraint(equalTo: orderCard.contentContainer.topAnchor),
            orderStack.bottomAnchor.constraint(equalTo: orderCard.contentContainer.bottomAnchor),
            orderStack.leadingAnchor.constraint(equalTo: orderCard.contentContainer.leadingAnchor),
            orderStack.trailingAnchor.constraint(equalTo: orderCard.contentContainer.trailingAnchor),
        ])
        toolbarOrderCardStack = orderStack
        populateToolbarOrderRows(into: orderStack)

        let orderSection = wrapSectionHeader(
            title: "工具排序（数字键 1–8）",
            symbol: "list.number",
            card: orderCard
        )

        installFixedHeaderPage(header: header, sections: [
            appearanceSection,
            orderSection,
        ], into: toolbarPane)
    }

    private func populateToolbarOrderRows(into stack: NSStackView) {
        stack.arrangedSubviews.forEach {
            stack.removeArrangedSubview($0)
            $0.removeFromSuperview()
        }
        let order = settings.toolbarOrderSafe()
        for (idx, raw) in order.enumerated() {
            if idx > 0 {
                stack.addArrangedSubview(makeCardHairline())
            }
            let tool = EditorSession.Tool(rawValue: raw)
            let name = tool?.label ?? "未知(\(raw))"

            // 键位徽标 (1–7)：外框 20×20 + 内部 label centerY 垂直严格居中
            let keyBadge = NSView()
            keyBadge.wantsLayer = true
            keyBadge.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.86).cgColor
            keyBadge.layer?.borderWidth = 0.5
            keyBadge.layer?.borderColor = NSColor.black.withAlphaComponent(0.10).cgColor
            keyBadge.layer?.cornerRadius = 5.5
            keyBadge.layer?.cornerCurve = .continuous
            keyBadge.layer?.shadowColor = NSColor.black.withAlphaComponent(0.08).cgColor
            keyBadge.layer?.shadowOpacity = 1
            keyBadge.layer?.shadowRadius = 0.5
            keyBadge.layer?.shadowOffset = CGSize(width: 0, height: -0.8)
            keyBadge.translatesAutoresizingMaskIntoConstraints = false

            let keyLabel = NSTextField(labelWithString: "\(idx + 1)")
            keyLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .semibold)
            keyLabel.textColor = DesignTokens.label2
            keyLabel.alignment = .center
            keyLabel.translatesAutoresizingMaskIntoConstraints = false
            keyBadge.addSubview(keyLabel)
            NSLayoutConstraint.activate([
                keyBadge.widthAnchor.constraint(equalToConstant: 20),
                keyBadge.heightAnchor.constraint(equalToConstant: 20),
                keyLabel.centerXAnchor.constraint(equalTo: keyBadge.centerXAnchor),
                keyLabel.centerYAnchor.constraint(equalTo: keyBadge.centerYAnchor),
            ])

            // 工具图标（24×24 柔和色底微徽标 + TBIcon）
            let toolTint = tool.map { Self.accentColor(for: $0) } ?? DesignTokens.label1
            let toolBadge = NSView()
            toolBadge.wantsLayer = true
            toolBadge.layer?.backgroundColor = toolTint.withAlphaComponent(0.12).cgColor
            toolBadge.layer?.cornerRadius = 6.5
            toolBadge.layer?.cornerCurve = .continuous
            toolBadge.translatesAutoresizingMaskIntoConstraints = false

            let iconView = NSImageView()
            if let tool, let kind = Self.iconKind(for: tool) {
                iconView.image = TBIcon.image(kind, pointSize: 12.5)
            }
            iconView.contentTintColor = toolTint
            iconView.translatesAutoresizingMaskIntoConstraints = false
            toolBadge.addSubview(iconView)
            NSLayoutConstraint.activate([
                toolBadge.widthAnchor.constraint(equalToConstant: 24),
                toolBadge.heightAnchor.constraint(equalToConstant: 24),
                iconView.centerXAnchor.constraint(equalTo: toolBadge.centerXAnchor),
                iconView.centerYAnchor.constraint(equalTo: toolBadge.centerYAnchor),
            ])

            let nameLabel = NSTextField(labelWithString: name)
            nameLabel.font = DesignTokens.Font.body
            nameLabel.textColor = DesignTokens.label1

            let up = GlassIconButton(symbolName: "chevron.up")
            up.target = self
            up.action = #selector(toolbarOrderTapped(_:))
            up.isEnabled = idx > 0
            up.tag = raw * 10 + 0

            let down = GlassIconButton(symbolName: "chevron.down")
            down.target = self
            down.action = #selector(toolbarOrderTapped(_:))
            down.isEnabled = idx < order.count - 1
            down.tag = raw * 10 + 2

            let rowStack = NSStackView(views: [keyBadge, toolBadge, nameLabel, makeHorizontalSpacer(), up, down])
            rowStack.orientation = .horizontal
            rowStack.alignment = .centerY
            rowStack.spacing = 8
            rowStack.setCustomSpacing(10, after: keyBadge)
            rowStack.setCustomSpacing(9, after: toolBadge)
            rowStack.setCustomSpacing(6, after: up)
            rowStack.translatesAutoresizingMaskIntoConstraints = false
            rowStack.widthAnchor.constraint(equalToConstant: Self.rowWidth).isActive = true
            rowStack.heightAnchor.constraint(equalToConstant: 38).isActive = true
            stack.addArrangedSubview(rowStack)
        }
    }

    private static func accentColor(for tool: EditorSession.Tool) -> NSColor {
        switch tool {
        case .none: return DesignTokens.label1
        case .rect: return NSColor(srgbRed: 0.0, green: 0.48, blue: 1.0, alpha: 1)
        case .ellipse: return NSColor(srgbRed: 0.35, green: 0.34, blue: 0.84, alpha: 1)
        case .arrow: return NSColor(srgbRed: 0.94, green: 0.25, blue: 0.22, alpha: 1)
        case .text: return NSColor(srgbRed: 0.90, green: 0.52, blue: 0.04, alpha: 1)
        case .mosaic: return NSColor(srgbRed: 0.05, green: 0.58, blue: 0.72, alpha: 1)
        case .sequence: return NSColor(srgbRed: 0.65, green: 0.28, blue: 0.82, alpha: 1)
        case .highlight: return NSColor(srgbRed: 0.78, green: 0.50, blue: 0.02, alpha: 1)
        case .spotlight: return NSColor(srgbRed: 0.24, green: 0.26, blue: 0.32, alpha: 1)
        }
    }

    private static func iconKind(for tool: EditorSession.Tool) -> TBIcon.Kind? {
        switch tool {
        case .none: return nil
        case .arrow: return .arrow
        case .rect: return .rect
        case .ellipse: return .ellipse
        case .text: return .text
        case .mosaic: return .mosaic
        case .sequence: return .sequence
        case .highlight: return .highlight
        case .spotlight: return .spotlight
        }
    }

    @objc private func toolbarOrderTapped(_ sender: NSButton) {
        let raw = sender.tag / 10
        let delta = (sender.tag % 10) - 1
        moveToolbarOrder(raw, delta: delta)
    }

    private func moveToolbarOrder(_ raw: Int, delta: Int) {
        var normalized = settings.toolbarOrderSafe()
        guard let idx = normalized.firstIndex(of: raw) else { return }
        let target = idx + delta
        guard target >= 0, target < normalized.count else { return }
        normalized.swapAt(idx, target)
        settings.toolbarOrder = normalized
        Log.event(.app, "settings.toolbarOrder", ["moved": "\(raw)", "to": "\(target)"])
        persist()
        if let stack = toolbarOrderCardStack {
            populateToolbarOrderRows(into: stack)
        }
        toolbarPreview?.update(order: normalized, size: settings.toolbarSize)
    }

    @objc private func resetToolbarDefaults() {
        settings.toolbarSize = AppSettings.defaultSettings.toolbarSize
        settings.toolbarOrder = AppSettings.defaultToolbarOrder
        persist()
        refreshControls()
        if let stack = toolbarOrderCardStack {
            populateToolbarOrderRows(into: stack)
        }
        toolbarPreview?.update(order: settings.toolbarOrderSafe(), size: settings.toolbarSize)
    }

    // MARK: - 4. 快捷键 Tab

    private static let editorHotkeyRows: [(key: String, label: String)] = [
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

    private static let spotlightHotkeyRows: [(key: String, label: String)] = [
        ("copyImage", "复制原图"),
        ("reopenEdit", "重新编辑"),
        ("pin", "贴图"),
        ("copyOCR", "复制文字"),
    ]

    private func buildHotkeyPane() {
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
    private static let hotkeyCellWidth: CGFloat = 221

    private func makeHotkeyGridCell(label text: String, recorder: GlassHotkeyRecorderView) -> NSView {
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

    private func makeHotkeyGridRow(left: NSView, right: NSView?) -> NSView {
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

    @objc private func resetHotkeyDefaults() {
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

    // MARK: - 5. 关于 Tab

    private func buildAboutPane() {
        let header = makePageHeader(
            title: "关于",
            subtitle: "应用信息、系统权限与版本更新"
        )

        // Hero 品牌信息卡（与全部卡片等宽 488，横向精炼排版）
        let heroCard = SettingsGlassCard()
        let iconWrap = NSView()
        iconWrap.wantsLayer = true
        iconWrap.layer?.shadowColor = NSColor.black.withAlphaComponent(0.16).cgColor
        iconWrap.layer?.shadowOpacity = 1
        iconWrap.layer?.shadowRadius = 8
        iconWrap.layer?.shadowOffset = CGSize(width: 0, height: -3)
        iconWrap.translatesAutoresizingMaskIntoConstraints = false
        iconWrap.widthAnchor.constraint(equalToConstant: 56).isActive = true
        iconWrap.heightAnchor.constraint(equalToConstant: 56).isActive = true

        let iconView = NSImageView()
        iconView.image = NSApp.applicationIconImage
        iconView.imageScaling = .scaleProportionallyUpOrDown
        iconView.wantsLayer = true
        iconView.layer?.cornerRadius = 13
        iconView.layer?.cornerCurve = .continuous
        iconView.translatesAutoresizingMaskIntoConstraints = false
        iconWrap.addSubview(iconView)
        NSLayoutConstraint.activate([
            iconView.topAnchor.constraint(equalTo: iconWrap.topAnchor),
            iconView.bottomAnchor.constraint(equalTo: iconWrap.bottomAnchor),
            iconView.leadingAnchor.constraint(equalTo: iconWrap.leadingAnchor),
            iconView.trailingAnchor.constraint(equalTo: iconWrap.trailingAnchor),
        ])

        let nameLabel = NSTextField(labelWithString: "Snapcut")
        nameLabel.font = .systemFont(ofSize: 18, weight: .bold)
        nameLabel.textColor = DesignTokens.label1

        let version = (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? "0.2.0"
        let verPill = NSTextField(labelWithString: "v\(version)")
        verPill.font = DesignTokens.Font.monoDigit(11)
        verPill.textColor = DesignTokens.accent
        verPill.alignment = .center
        verPill.wantsLayer = true
        verPill.layer?.backgroundColor = DesignTokens.accentSoft.cgColor
        verPill.layer?.cornerRadius = 5
        verPill.layer?.cornerCurve = .continuous
        verPill.translatesAutoresizingMaskIntoConstraints = false

        let verContainer = NSView()
        verContainer.wantsLayer = true
        verContainer.layer?.backgroundColor = DesignTokens.accentSoft.cgColor
        verContainer.layer?.cornerRadius = 5
        verContainer.layer?.cornerCurve = .continuous
        verContainer.translatesAutoresizingMaskIntoConstraints = false
        verPill.layer?.backgroundColor = NSColor.clear.cgColor
        verContainer.addSubview(verPill)
        NSLayoutConstraint.activate([
            verPill.leadingAnchor.constraint(equalTo: verContainer.leadingAnchor, constant: 7),
            verPill.trailingAnchor.constraint(equalTo: verContainer.trailingAnchor, constant: -7),
            verPill.topAnchor.constraint(equalTo: verContainer.topAnchor, constant: 2),
            verPill.bottomAnchor.constraint(equalTo: verContainer.bottomAnchor, constant: -2),
        ])

        let titleRow = NSStackView(views: [nameLabel, verContainer])
        titleRow.orientation = .horizontal
        titleRow.alignment = .centerY
        titleRow.spacing = 8

        let tagline = NSTextField(labelWithString: "本地运行 · 无账户 · 不联网")
        tagline.font = DesignTokens.Font.note
        tagline.textColor = DesignTokens.label2

        let infoCol = NSStackView(views: [titleRow, tagline])
        infoCol.orientation = .vertical
        infoCol.alignment = .leading
        infoCol.spacing = 4

        let heroRow = NSStackView(views: [iconWrap, infoCol, makeHorizontalSpacer()])
        heroRow.orientation = .horizontal
        heroRow.alignment = .centerY
        heroRow.spacing = 14
        heroRow.edgeInsets = NSEdgeInsets(top: 16, left: 16, bottom: 16, right: 16)
        heroRow.translatesAutoresizingMaskIntoConstraints = false
        heroRow.widthAnchor.constraint(equalToConstant: Self.cardWidth).isActive = true
        heroCard.contentContainer.addSubview(heroRow)
        NSLayoutConstraint.activate([
            heroRow.topAnchor.constraint(equalTo: heroCard.contentContainer.topAnchor),
            heroRow.bottomAnchor.constraint(equalTo: heroCard.contentContainer.bottomAnchor),
            heroRow.leadingAnchor.constraint(equalTo: heroCard.contentContainer.leadingAnchor),
            heroRow.trailingAnchor.constraint(equalTo: heroCard.contentContainer.trailingAnchor),
        ])

        // 权限状态卡（整行左文案右状态胶囊，彻底消除居中偏斜）
        let (permPillView, permDotView, permBadge) = makeStatusPill(initialText: "检查中…")
        permDot = permDotView
        permBadgeLabel = permBadge
        permPill = permPillView

        let permButton = GlassMiniButton(title: "去授权…")
        permButton.target = self
        permButton.action = #selector(openPermissionSettings)
        permButtonRef = permButton

        let (permRow, permSub) = settingRowWithMutableSubtitle(
            "屏幕录制权限",
            initialSubtitle: "权限正常，全局热键随时可用",
            trailing: [permPillView, permButton]
        )
        permSubtitleLabel = permSub

        // 辅助功能权限行（智能框选表格/控件/网页元素的 AX 探测用；
        // 未授权不影响截图，只降级为纯视觉识别，所以文案要说明后果而不是「必须」）
        let (axPillView, axDotView, axBadge) = makeStatusPill(initialText: "检查中…")
        axPermDot = axDotView
        axPermBadgeLabel = axBadge
        axPermPill = axPillView

        let axButton = GlassMiniButton(title: "去授权…")
        axButton.target = self
        axButton.action = #selector(openAccessibilityPermissionSettings)
        axPermButtonRef = axButton

        let (axRow, axSub) = settingRowWithMutableSubtitle(
            "辅助功能权限",
            initialSubtitle: "开启后可识别表格与网页元素；未开启仅用视觉识别",
            trailing: [axPillView, axButton]
        )
        axPermSubtitleLabel = axSub

        let permSection = makeSection(
            title: "系统权限",
            symbol: "checkmark.shield",
            rows: [permRow, axRow]
        )

        // 问题反馈卡
        let issueButton = GlassMiniButton(title: "一键 Issue")
        issueButton.target = self
        issueButton.action = #selector(openIssueClicked)

        let feedbackSection = makeSection(
            title: "问题反馈",
            symbol: "exclamationmark.bubble",
            rows: [
                settingRow(
                    "一键提交 Issue",
                    subtitle: "遇到问题或有建议？自动附带版本与系统信息前往 GitHub 反馈",
                    subtitleLines: 2,
                    trailing: [issueButton]
                ),
            ]
        )

        // 更新卡
        let checkButton = GlassMiniButton(title: "检查更新…")
        checkButton.target = self
        checkButton.action = #selector(checkForUpdatesClicked)

        let (checkRow, updateSub) = settingRowWithMutableSubtitle(
            "检查更新",
            initialSubtitle: "",
            trailing: [checkButton]
        )
        updateSubtitleLabel = updateSub

        updateSwitch = GlassSwitch()
        updateSwitch.target = self
        updateSwitch.action = #selector(updateAutoToggled(_:))

        let autoCheckRow = settingRow(
            "每日自动检查",
            subtitle: "自动检测 GitHub Releases 新版本",
            trailing: [updateSwitch]
        )
        let updateSection = makeSection(
            title: "软件更新",
            symbol: "arrow.down.circle",
            rows: [checkRow, autoCheckRow]
        )

        installFixedHeaderPage(header: header, sections: [
            heroCard,
            permSection,
            feedbackSection,
            updateSection,
        ], into: aboutPane)
    }

    // MARK: - 通用 & 工具栏 & 关于动作

    @objc private func launchAtLoginToggled(_ sender: GlassSwitch) {
        let wantEnable = sender.isOn
        switch LaunchAtLoginManager.setEnabled(wantEnable) {
        case .success(let status):
            applyLaunchAtLoginStatus(status, errorMessage: nil)
        case .failure(let error):
            applyLaunchAtLoginStatus(LaunchAtLoginManager.status, errorMessage: "设置失败：\(error.localizedDescription)")
        }
    }

    @objc private func openLoginItemsSettings() {
        LaunchAtLoginManager.openSystemSettingsLoginItems()
    }

    private func refreshLaunchAtLoginStatus() {
        guard builtTabs.contains(.general), launchAtLoginSwitch != nil else { return }
        applyLaunchAtLoginStatus(LaunchAtLoginManager.status, errorMessage: nil)
    }

    private func applyLaunchAtLoginStatus(_ status: LaunchAtLoginStatus, errorMessage: String?) {
        launchAtLoginSwitch.setOn(status == .enabled || status == .requiresApproval, animated: false)
        if let errorMessage {
            launchAtLoginHintLabel.stringValue = errorMessage
            launchAtLoginHintLabel.textColor = DesignTokens.statusError
            launchAtLoginOpenBtn.isHidden = false
            launchAtLoginHintRow.isHidden = false
        } else if status == .requiresApproval {
            launchAtLoginHintLabel.stringValue = "需在「系统设置 → 通用 → 登录项」中允许 Snapcut"
            launchAtLoginHintLabel.textColor = DesignTokens.statusWarn
            launchAtLoginOpenBtn.isHidden = false
            launchAtLoginHintRow.isHidden = false
        } else {
            launchAtLoginHintRow.isHidden = true
        }
    }

    private func toolbarSizeChanged(_ index: Int) {
        let all = AppSettings.ToolbarSize.allCases
        guard all.indices.contains(index) else { return }
        let chosen = all[index]
        guard settings.toolbarSize != chosen else { return }
        settings.toolbarSize = chosen
        Log.event(.app, "settings.toolbarSize", ["size": chosen.rawValue])
        persist()
        toolbarPreview?.update(order: settings.toolbarOrderSafe(), size: chosen)
    }

    private func afterCaptureChanged(_ raw: String) {
        guard let action = AppSettings.AfterCaptureAction(rawValue: raw) else { return }
        settings.afterCapture = action
        persist()
    }

    private func filenameChanged(_ raw: String) {
        guard let style = AppSettings.FilenameStyle(rawValue: raw) else { return }
        settings.filenameStyle = style
        persist()
    }

    @objc private func chooseDirectory(_ sender: Any?) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = URL(
            fileURLWithPath: (settings.saveDirectoryPath as NSString).expandingTildeInPath
        )
        panel.message = "选择截图默认保存目录"
        panel.prompt = "选择"
        if panel.runModal() == .OK, let url = panel.url {
            settings.saveDirectoryPath = url.path
            pathSubtitleLabel?.stringValue = url.path
            persist()
        }
    }

    @objc private func autoIndexOCRToggled(_ sender: GlassSwitch) {
        settings.autoIndexHistoryOCR = sender.isOn
        Log.event(.app, "settings.autoIndexOCR", ["enabled": "\(settings.autoIndexHistoryOCR)"])
        persist()
    }

    @objc private func textClipboardEnabledToggled(_ sender: GlassSwitch) {
        settings.textClipboardEnabled = sender.isOn
        Log.event(.app, "settings.textClipboardEnabled", ["enabled": "\(settings.textClipboardEnabled)"])
        persist()
    }

    @objc private func textClipboardDirectPasteToggled(_ sender: GlassSwitch) {
        settings.textClipboardDirectPaste = sender.isOn
        Log.event(.app, "settings.textClipboardDirectPaste", ["enabled": "\(settings.textClipboardDirectPaste)"])
        persist()
    }

    @objc private func smartClipboardToggled(_ sender: GlassSwitch) {
        settings.smartClipboardImagePrompt = sender.isOn
        Log.event(.app, "settings.smartClipboardPrompt", ["enabled": "\(settings.smartClipboardImagePrompt)"])
        persist()
    }

    @objc private func notifyToggled(_ sender: GlassSwitch) {
        settings.showCopyNotification = sender.isOn
        persist()
    }

    @objc private func soundToggled(_ sender: GlassSwitch) {
        settings.playCaptureSound = sender.isOn
        persist()
        if settings.playCaptureSound {
            CaptureSoundPlayer.play(force: true)
        }
    }

    @objc private func checkForUpdatesClicked() {
        AppCoordinatorShared.deps?.updating.checkForUpdates()
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            self?.refreshUpdateStatus()
        }
    }

    @objc private func updateAutoToggled(_ sender: GlassSwitch) {
        AppCoordinatorShared.deps?.updating.automaticallyChecksForUpdates = sender.isOn
        refreshUpdateStatus()
    }

    @objc private func openPermissionSettings() {
        TCCPermission.openSystemSettings()
    }

    /// 用户主动点击「去授权…」才请求（全局纪律：绝不在启动/悬停路径弹系统模态框）
    @objc private func openAccessibilityPermissionSettings() {
        AccessibilityPermission.requestAndOpenSettings()
    }

    /// 打开 GitHub New Issue 页面并预填环境信息
    @objc private func openIssueClicked() {
        let info = Bundle.main.infoDictionary
        let version = (info?["CFBundleShortVersionString"] as? String) ?? "0.2.0"
        let build = (info?["CFBundleVersion"] as? String) ?? "?"
        let macOSVersion = ProcessInfo.processInfo.operatingSystemVersionString
        #if arch(arm64)
        let arch = "arm64"
        #else
        let arch = "x86_64"
        #endif

        let body = """
        ### 问题描述

        ### 复现步骤
        1. 
        2. 
        3. 

        ### 环境信息
        - Snapcut 版本：v\(version) (\(build))
        - macOS 版本：\(macOSVersion)
        - 芯片架构：\(arch)
        """

        var components = URLComponents(string: "https://github.com/cheney12138/snapcut/issues/new")
        components?.queryItems = [URLQueryItem(name: "body", value: body)]
        if let url = components?.url {
            NSWorkspace.shared.open(url)
            Log.event(.app, "settings.openIssue", ["ver": version])
        }
    }

    /// 状态胶囊（7pt 圆点 + 11.5pt 文案，22pt 高）。圆点/文案由调用方持引用动态刷新。
    private func makeStatusPill(initialText: String) -> (pill: NSView, dot: NSView, label: NSTextField) {
        let dot = NSView()
        dot.wantsLayer = true
        dot.layer?.cornerRadius = 3.5
        dot.translatesAutoresizingMaskIntoConstraints = false
        dot.widthAnchor.constraint(equalToConstant: 7).isActive = true
        dot.heightAnchor.constraint(equalToConstant: 7).isActive = true

        let badgeLabel = NSTextField(labelWithString: initialText)
        badgeLabel.font = .systemFont(ofSize: 11.5, weight: .semibold)
        badgeLabel.translatesAutoresizingMaskIntoConstraints = false

        let pill = NSView()
        pill.wantsLayer = true
        pill.layer?.cornerRadius = 11
        pill.layer?.cornerCurve = .continuous
        pill.translatesAutoresizingMaskIntoConstraints = false
        pill.addSubview(dot)
        pill.addSubview(badgeLabel)
        NSLayoutConstraint.activate([
            pill.heightAnchor.constraint(equalToConstant: 22),
            dot.leadingAnchor.constraint(equalTo: pill.leadingAnchor, constant: 9),
            dot.centerYAnchor.constraint(equalTo: pill.centerYAnchor),
            badgeLabel.leadingAnchor.constraint(equalTo: dot.trailingAnchor, constant: 5),
            badgeLabel.trailingAnchor.constraint(equalTo: pill.trailingAnchor, constant: -10),
            badgeLabel.centerYAnchor.constraint(equalTo: pill.centerYAnchor),
        ])
        return (pill, dot, badgeLabel)
    }

    @MainActor
    private func refreshPermissionStatus() {
        guard builtTabs.contains(.about) else { return }
        let granted = AppCoordinatorShared.deps?.permission.isGranted() ?? false
        if granted {
            permDot?.layer?.backgroundColor = DesignTokens.statusOK.cgColor
            permBadgeLabel?.stringValue = "已授权"
            permBadgeLabel?.textColor = NSColor(srgbRed: 0.08, green: 0.56, blue: 0.22, alpha: 1)
            permPill?.layer?.backgroundColor = DesignTokens.statusOK.withAlphaComponent(0.14).cgColor
            permButtonRef?.isHidden = true
            permSubtitleLabel?.stringValue = "权限正常，全局热键随时可用"
            Log.event(.app, "settings.permission", ["state": "granted"])
        } else {
            permDot?.layer?.backgroundColor = DesignTokens.statusWarn.cgColor
            permBadgeLabel?.stringValue = "未授权"
            permBadgeLabel?.textColor = NSColor(srgbRed: 0.72, green: 0.40, blue: 0.0, alpha: 1)
            permPill?.layer?.backgroundColor = DesignTokens.statusWarn.withAlphaComponent(0.15).cgColor
            permButtonRef?.isHidden = false
            permSubtitleLabel?.stringValue = "未授权时无法截屏；授权后需重启 Snapcut"
            Log.event(.app, "settings.permission", ["state": "denied"])
        }

        // 辅助功能权限：只查不弹（AXIsProcessTrusted 不触发任何系统弹窗）
        let axGranted = AccessibilityPermission.isTrusted()
        if axGranted {
            axPermDot?.layer?.backgroundColor = DesignTokens.statusOK.cgColor
            axPermBadgeLabel?.stringValue = "已授权"
            axPermBadgeLabel?.textColor = NSColor(srgbRed: 0.08, green: 0.56, blue: 0.22, alpha: 1)
            axPermPill?.layer?.backgroundColor = DesignTokens.statusOK.withAlphaComponent(0.14).cgColor
            axPermButtonRef?.isHidden = true
            axPermSubtitleLabel?.stringValue = "权限正常，智能框选可精准识别表格、控件与网页区块"
        } else {
            axPermDot?.layer?.backgroundColor = DesignTokens.statusWarn.cgColor
            axPermBadgeLabel?.stringValue = "未授权"
            axPermBadgeLabel?.textColor = NSColor(srgbRed: 0.72, green: 0.40, blue: 0.0, alpha: 1)
            axPermPill?.layer?.backgroundColor = DesignTokens.statusWarn.withAlphaComponent(0.15).cgColor
            axPermButtonRef?.isHidden = false
            axPermSubtitleLabel?.stringValue = "开启后可识别表格与网页元素；未开启仅用视觉识别"
        }
        Log.event(.app, "settings.permission.accessibility", ["state": axGranted ? "granted" : "denied"])
    }

    @MainActor
    private func refreshUpdateStatus() {
        guard builtTabs.contains(.about) else { return }
        guard let updating = AppCoordinatorShared.deps?.updating else {
            updateSwitch?.setOn(false, animated: false)
            updateSubtitleLabel?.stringValue = "更新服务未就绪"
            return
        }
        updateSwitch?.setOn(updating.automaticallyChecksForUpdates, animated: false)
        let version = (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? "?"
        updateSubtitleLabel?.stringValue = updating.lastCheckDescription
            .map { "当前 \(version) · \($0)" } ?? "当前 \(version) · 每日自动检查一次"
    }

    // MARK: - 快捷键录制与冲突校验

    private func stopOtherRecorders(except current: GlassHotkeyRecorderView?) {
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

    private func showHotkeyHint(_ message: String) {
        hotkeyHintLabel?.stringValue = message
        hotkeyHintBanner?.isHidden = false
    }

    private func hideHotkeyHint() {
        hotkeyHintBanner?.isHidden = true
    }

    private func wireSpotlightRecorder(_ recorder: GlassHotkeyRecorderView, actionKey: String) {
        recorder.onStart = { [weak self, weak recorder] in
            guard let self, let recorder else { return }
            self.stopOtherRecorders(except: recorder)
        }
        recorder.onCombo = { [weak self, weak recorder] combo in
            guard let self, let recorder else { return }
            self.handleSpotlightCombo(from: recorder, actionKey: actionKey, combo: combo)
        }
    }

    private func handleSpotlightCombo(from recorder: GlassHotkeyRecorderView, actionKey: String, combo: String?) {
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

    private func wireEditorRecorder(_ recorder: GlassHotkeyRecorderView, actionKey: String) {
        recorder.onStart = { [weak self, weak recorder] in
            guard let self, let recorder else { return }
            self.stopOtherRecorders(except: recorder)
        }
        recorder.onCombo = { [weak self, weak recorder] combo in
            guard let self, let recorder else { return }
            self.handleEditorCombo(from: recorder, actionKey: actionKey, combo: combo)
        }
    }

    private func handleEditorCombo(from recorder: GlassHotkeyRecorderView, actionKey: String, combo: String?) {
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

    private func wireGlobalRecorder(_ recorder: GlassHotkeyRecorderView) {
        recorder.onStart = { [weak self, weak recorder] in
            guard let self, let recorder else { return }
            self.stopOtherRecorders(except: recorder)
        }
        recorder.onCombo = { [weak self, weak recorder] combo in
            guard let self, let recorder else { return }
            self.handleCombo(from: recorder, combo)
        }
    }

    private func handleCombo(from recorder: GlassHotkeyRecorderView, _ combo: String?) {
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

    private func combosConflict(_ lhs: String, _ rhs: String) -> Bool {
        guard !lhs.isEmpty, !rhs.isEmpty else { return false }
        if lhs == rhs { return true }
        if let l = HotkeySpec.parse(lhs, allowBare: true, allowNamedBare: true),
           let r = HotkeySpec.parse(rhs, allowBare: true, allowNamedBare: true) {
            return l == r
        }
        return Self.canonicalComboTokens(lhs) == Self.canonicalComboTokens(rhs)
    }

    private static func canonicalComboTokens(_ combo: String) -> (mods: [String], key: String) {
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

    // MARK: - 刷新与持久化

    private func refreshActiveTab(forceAsyncScan: Bool) {
        guard let tab = Tab(rawValue: activeTabIndex) else { return }
        refreshTab(tab, forceAsyncScan: forceAsyncScan)
    }

    private func refreshTab(_ tab: Tab, forceAsyncScan: Bool) {
        guard builtTabs.contains(tab) else { return }
        switch tab {
        case .general:
            refreshLaunchAtLoginStatus()
            historyStepper?.setValue(settings.historyLimit)
            historyAutoCleanSegment?.setSelectedIndex(autoCleanSegmentIndex, animated: false)
            autoIndexOCRSwitch?.setOn(settings.autoIndexHistoryOCR, animated: false)
            textClipboardEnabledSwitch?.setOn(settings.textClipboardEnabled, animated: false)
            textClipboardStepper?.setValue(settings.textClipboardLimit)
            textClipboardAutoCleanSegment?.setSelectedIndex(textClipboardAutoCleanSegmentIndex, animated: false)
            textClipboardDirectPasteSwitch?.setOn(settings.textClipboardDirectPaste, animated: false)
            textClipboardIgnoredAppsField?.text = TextClipboardPrivacyFilter.formatIgnoredAppsInput(settings.textClipboardIgnoredApps)
            smartClipboardSwitch?.setOn(settings.smartClipboardImagePrompt, animated: false)
            notifySwitch?.setOn(settings.showCopyNotification, animated: false)
            soundSwitch?.setOn(settings.playCaptureSound, animated: false)
            refreshHistoryCleanRow()
            refreshTextClipboardCleanRow()
        case .exportPrivacy:
            afterCapturePopup?.select(rawValue: settings.afterCapture.rawValue)
            filenamePopup?.select(rawValue: settings.filenameStyle.rawValue)
            pathSubtitleLabel?.stringValue = settings.saveDirectoryPath
            refreshExportUI()
            refreshRedactionUI()
        case .aiWorkflow:
            refreshAIWorkflowUI(forceAsyncScan: forceAsyncScan)
        case .toolbar:
            if let idx = AppSettings.ToolbarSize.allCases.firstIndex(of: settings.toolbarSize) {
                toolbarSizeSegment?.setSelectedIndex(idx, animated: false)
            }
            toolbarPreview?.update(order: settings.toolbarOrderSafe(), size: settings.toolbarSize)
        case .hotkey:
            regionRecorder?.setCombo(settings.hotkeyRegion)
            fullScreenRecorder?.setCombo(settings.hotkeyFullScreen)
            recordVideoRecorder?.setCombo(settings.hotkeyRecordVideo)
            recordGIFRecorder?.setCombo(settings.hotkeyRecordGIF)
            historySpotlightRecorder?.setCombo(settings.hotkeyHistorySpotlight)
            textClipboardRecorder?.setCombo(settings.hotkeyTextClipboard)
            for (actionKey, recorder) in editorRecorders {
                recorder.setCombo(settings.editorHotkey(for: actionKey))
            }
            for (actionKey, recorder) in spotlightRecorders {
                recorder.setCombo(settings.spotlightHotkey(for: actionKey))
            }
            hideHotkeyHint()
        case .about:
            refreshPermissionStatus()
            refreshUpdateStatus()
        }
    }

    private func refreshControls() {
        for tab in builtTabs {
            refreshTab(tab, forceAsyncScan: tab == .aiWorkflow)
        }
    }

    // MARK: - AI 工作流偏好、Agent 宿主与 MCP 配置

    private static let terminalHostKeywords: [String] = [
        "terminal", "iterm", "ghostty", "warp", "herdr", "wezterm", "alacritty", "kitty",
    ]

    private static func mcpHelperPath() -> String {
        Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/snapcut-mcp").path
    }

    private func aiDefaultTierChanged(_ index: Int) {
        let all = AIImageQualityTier.allCases
        guard all.indices.contains(index) else { return }
        let chosen = all[index]
        guard settings.aiWorkflowConfig.defaultTier != chosen else { return }
        settings.aiWorkflowConfig.defaultTier = chosen
        aiDefaultTierSubtitleLabel?.stringValue = Self.aiTierSubtitle(for: chosen)
        persist()
        Log.event(.app, "settings.ai.defaultTier", ["tier": chosen.rawValue])
    }

    @objc private func aiOptimizeClipboardAndDragToggled(_ sender: GlassSwitch) {
        guard settings.aiWorkflowConfig.optimizeClipboardAndDrag != sender.isOn else { return }
        settings.aiWorkflowConfig.optimizeClipboardAndDrag = sender.isOn
        persist()
        Log.event(.app, "settings.ai.optimizeClipboardAndDrag", ["on": "\(sender.isOn)"])
    }

    @objc private func aiShowToolbarButtonToggled(_ sender: GlassSwitch) {
        guard settings.aiWorkflowConfig.showToolbarButton != sender.isOn else { return }
        settings.aiWorkflowConfig.showToolbarButton = sender.isOn
        persist()
        AppCoordinatorShared.coordinator?.invalidateToolbar()
        Log.event(.app, "settings.ai.showToolbarButton", ["enabled": "\(sender.isOn)"])
    }

    @objc private func aiAutoPasteToggled(_ sender: GlassSwitch) {
        guard settings.aiWorkflowConfig.autoPasteAfterActivate != sender.isOn else { return }
        settings.aiWorkflowConfig.autoPasteAfterActivate = sender.isOn
        persist()
        Log.event(.app, "settings.ai.autoPaste", ["enabled": "\(sender.isOn)"])
    }

    @objc private func aiPreserveClipboardToggled(_ sender: GlassSwitch) {
        guard settings.aiWorkflowConfig.preserveClipboardAfterAutoPaste != sender.isOn else { return }
        settings.aiWorkflowConfig.preserveClipboardAfterAutoPaste = sender.isOn
        persist()
        Log.event(.app, "settings.ai.preserveClipboard", ["enabled": "\(sender.isOn)"])
    }

    private func aiStoryboardFrameCountChanged(_ index: Int) {
        let counts = AIWorkflowSettings.validStoryboardFrameCounts
        guard counts.indices.contains(index) else { return }
        let chosen = counts[index]
        guard settings.aiWorkflowConfig.storyboardDefaultFrameCount != chosen else { return }
        settings.aiWorkflowConfig.storyboardDefaultFrameCount = chosen
        persist()
        Log.event(.app, "settings.ai.storyboardFrames", ["count": "\(chosen)"])
    }

    @objc private func aiStoryboardClickMarkerToggled(_ sender: GlassSwitch) {
        guard settings.aiWorkflowConfig.storyboardShowClickMarker != sender.isOn else { return }
        settings.aiWorkflowConfig.storyboardShowClickMarker = sender.isOn
        persist()
        Log.event(.app, "settings.ai.storyboardClickMarker", ["enabled": "\(sender.isOn)"])
    }

    @objc private func aiStoryboardTimelineToggled(_ sender: GlassSwitch) {
        guard settings.aiWorkflowConfig.storyboardIncludeTimelineInTUI != sender.isOn else { return }
        settings.aiWorkflowConfig.storyboardIncludeTimelineInTUI = sender.isOn
        persist()
        Log.event(.app, "settings.ai.storyboardTimeline", ["enabled": "\(sender.isOn)"])
    }

    @objc private func aiMCPEnabledToggled(_ sender: GlassSwitch) {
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

    @objc private func showAddRunningAgentHostMenu(_ sender: NSButton) {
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

    @objc private func addRunningAgentHostPicked(_ sender: NSMenuItem) {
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

    private func upsertHostOverride(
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

    @objc private func aiHostSwitchToggled(_ sender: GlassSwitch) {
        guard let bundleID = sender.identifier?.rawValue else { return }
        let rules = AgentHostRegistry.mergedRules(userOverrides: settings.aiWorkflowConfig.hostOverrides)
        guard let matched = AgentHostRegistry.rule(for: bundleID, rules: rules) else { return }
        // 原地更新行状态与顶部默认摘要，不销毁重建当前行，确保 GlassSwitch 弹簧动效完整播完且行不跳走
        upsertHostOverride(rule: matched, mode: matched.mode, isEnabled: sender.isOn, reloadList: false)
        Log.event(.app, "settings.ai.hostEnabled", ["bundleID": matched.bundleIdentifier, "enabled": "\(sender.isOn)"])
    }

    @objc private func aiHostRemoveClicked(_ sender: GlassMiniButton) {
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

    private func makeAIHostListHeaderRow(trailing: NSView) -> NSStackView {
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

    private static func makeLiveStatusDot(color: NSColor) -> NSView {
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

    @objc private func toggleAIHostRulesPopover(_ sender: NSButton) {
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

    private func closeAIHostRulesPopover() {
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

    private static func hostStatusPresentation(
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

    private func updateAIHostHeaderSummary(preferredHost: ActiveAgentHost?) {
        if let preferred = preferredHost {
            aiHostStatusDot?.layer?.backgroundColor = DesignTokens.statusOK.cgColor
            aiHostStatusSubtitleLabel?.stringValue = "当前默认：\(preferred.displayName)（\(preferred.mode.shortLabel)）· ⌘↩ 直推"
        } else {
            aiHostStatusDot?.layer?.backgroundColor = DesignTokens.label3.cgColor
            aiHostStatusSubtitleLabel?.stringValue = "暂无运行中的宿主 · ⌘↩ 将仅压图复制"
        }
    }

    private func updateAIHostStatusesInPlace() {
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

    private func appIcon(for appURL: URL) -> NSImage {
        let key = appURL.path
        if let cached = appIconCache[key] {
            return cached
        }
        let icon = NSWorkspace.shared.icon(forFile: key)
        icon.size = NSSize(width: 22, height: 22)
        appIconCache[key] = icon
        return icon
    }

    private func cachedAppIcon(forBundleID bundleID: String?) -> NSImage? {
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

    private func refreshAISavingsAuditAsync() {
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

    private func confirmClearAISavingsAudit() {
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

    private func installAISavingsObserver() {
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

    private func removeAISavingsObserver() {
        if let aiSavingsObserver {
            NotificationCenter.default.removeObserver(aiSavingsObserver)
            self.aiSavingsObserver = nil
        }
    }

    private func makeScanningPlaceholderRow() -> NSView {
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

    private func ensureAIWorkflowPlaceholdersIfNeeded() {
        guard builtTabs.contains(.aiWorkflow) else { return }
        if let hostStack = aiHostListStack, hostStack.arrangedSubviews.isEmpty {
            hostStack.addArrangedSubview(makeScanningPlaceholderRow())
        }
        if let mcpStack = aiMCPClientListStack, mcpStack.arrangedSubviews.isEmpty {
            mcpStack.addArrangedSubview(makeScanningPlaceholderRow())
        }
    }

    private func refreshAIHostListImmediatelyOrScan() {
        guard builtTabs.contains(.aiWorkflow) else { return }
        if let snapshots = lastHostSnapshots {
            renderAIHostList(using: snapshots)
        } else {
            ensureAIWorkflowPlaceholdersIfNeeded()
            startAIWorkflowAsyncScan()
        }
    }

    private func startAIWorkflowAsyncScan() {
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

    private func renderAIHostList(using snapshots: [AIHostSnapshot], animateExpandedRows: Bool = false) {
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

    private func makeHostRow(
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

    @objc private func copyClaudeMCPCommandClicked() {
        let path = (try? MCPSymlinkManager.ensureStableSymlink()) ?? Self.mcpHelperPath()
        let cmd = MCPClientConfigurator.claudeCLIAddCommand(commandPath: path)
        if ClipboardWriter.writeText(cmd) {
            showMCPFeedback("已复制稳定入口命令到剪贴板")
            startAIWorkflowAsyncScan()
            Log.event(.app, "settings.ai.copyMCPClaude")
        }
    }

    @objc private func copyGenericMCPJSONClicked() {
        let path = (try? MCPSymlinkManager.ensureStableSymlink()) ?? Self.mcpHelperPath()
        let jsonString = MCPClientConfigurator.genericJSONSnippet(commandPath: path)
        if ClipboardWriter.writeText(jsonString) {
            showMCPFeedback("已复制稳定入口 JSON 到剪贴板")
            startAIWorkflowAsyncScan()
            Log.event(.app, "settings.ai.copyMCPJSON")
        }
    }

    private func showMCPFeedback(_ message: String) {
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

    private func renderMCPHelperStatus(symlinkState: MCPSymlinkState, helperExists: Bool) {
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

    private static func mcpClientSortRank(_ status: MCPClientConfigStatus) -> Int {
        switch status {
        case .drifted, .malformed:
            return 0
        case .configured:
            return 1
        case .notConfigured:
            return 2
        }
    }

    private func renderMCPClientList(using inspections: [MCPClientInspection], animateExpandedRows: Bool = false) {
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

    private func makeMCPClientRow(_ item: MCPClientInspection) -> NSView {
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
    private static func makeMCPClientBrandBadge(for client: MCPClientKind) -> NSView? {
        switch client {
        case .claudeCode:
            return makeWhiteSquircleBadge(image: drawClaudeSparkImage(side: 22))
        case .piAgent:
            return makeWhiteSquircleBadge(image: drawPiGlyphImage(side: 22))
        case .codex, .cursor, .antigravity, .windsurf:
            return nil
        }
    }

    private static func makeWhiteSquircleBadge(image: NSImage) -> NSView {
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
    private static func drawClaudeSparkImage(side: CGFloat) -> NSImage {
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
    private static func drawPiGlyphImage(side: CGFloat) -> NSImage {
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

    private func mcpClient(for sender: NSButton) -> MCPClientKind? {
        guard let id = sender.identifier?.rawValue else { return nil }
        return MCPClientKind.allCases.first { $0.id == id }
    }

    @objc private func installMCPClientClicked(_ sender: NSButton) {
        performInstallOrRepairMCPClient(sender, isRepair: false)
    }

    @objc private func repairMCPClientClicked(_ sender: NSButton) {
        performInstallOrRepairMCPClient(sender, isRepair: true)
    }

    private func performInstallOrRepairMCPClient(_ sender: NSButton, isRepair: Bool) {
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

    @objc private func removeMCPClientClicked(_ sender: NSButton) {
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

    private func refreshAIWorkflowUI(forceAsyncScan: Bool = true) {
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

    // MARK: - 截图导出偏好、自动脱敏规则与配置备份/还原

    private static let exportQualityPresets: [(label: String, value: Double)] = [
        ("高 92%", 0.92),
        ("均衡 86%", 0.86),
        ("极小 72%", 0.72),
    ]

    private static func nearestExportQualityIndex(for quality: Double) -> Int {
        let clamped = ImageExportPolicy.clampedQuality(quality)
        var bestIndex = 1
        var bestDiff = Double.greatestFiniteMagnitude
        for (idx, preset) in exportQualityPresets.enumerated() {
            let diff = abs(preset.value - clamped)
            if diff < bestDiff {
                bestDiff = diff
                bestIndex = idx
            }
        }
        return bestIndex
    }

    private static func qualitySubtitle(for format: ImageExportFormat) -> String {
        format.supportsLossyQuality
            ? "有损格式画质与体积平衡预设"
            : "PNG 为无损格式，切换 JPEG / HEIC 后生效"
    }

    private func imageExportFormatChanged(_ index: Int) {
        let all = ImageExportFormat.allCases
        guard all.indices.contains(index) else { return }
        let chosen = all[index]
        guard settings.imageExportFormat != chosen else { return }
        settings.imageExportFormat = chosen
        refreshExportQualityUI()
        persist()
        Log.event(.app, "settings.imageExportFormat", ["format": chosen.rawValue])
    }

    private func imageExportScaleChanged(_ index: Int) {
        let all = ImageExportScale.allCases
        guard all.indices.contains(index) else { return }
        let chosen = all[index]
        guard settings.imageExportScale != chosen else { return }
        settings.imageExportScale = chosen
        persist()
        Log.event(.app, "settings.imageExportScale", ["scale": chosen.rawValue])
    }

    private func imageExportQualityChanged(_ index: Int) {
        guard Self.exportQualityPresets.indices.contains(index) else { return }
        let value = Self.exportQualityPresets[index].value
        guard abs(settings.imageExportQuality - value) > 0.0001 else { return }
        settings.imageExportQuality = ImageExportPolicy.clampedQuality(value)
        persist()
        Log.event(.app, "settings.imageExportQuality", ["quality": String(format: "%.2f", settings.imageExportQuality)])
    }

    private func refreshExportUI() {
        guard builtTabs.contains(.exportPrivacy) else { return }
        if let formatIdx = ImageExportFormat.allCases.firstIndex(of: settings.imageExportFormat) {
            imageExportFormatSegment?.setSelectedIndex(formatIdx, animated: false)
        }
        if let scaleIdx = ImageExportScale.allCases.firstIndex(of: settings.imageExportScale) {
            imageExportScaleSegment?.setSelectedIndex(scaleIdx, animated: false)
        }
        refreshExportQualityUI()
    }

    private func refreshExportQualityUI() {
        guard builtTabs.contains(.exportPrivacy) else { return }
        let supportsLossy = settings.imageExportFormat.supportsLossyQuality
        imageExportQualitySegment?.isEnabled = supportsLossy
        imageExportQualitySegment?.setSelectedIndex(
            Self.nearestExportQualityIndex(for: settings.imageExportQuality),
            animated: false
        )
        exportQualitySubtitleLabel?.stringValue = Self.qualitySubtitle(for: settings.imageExportFormat)
    }

    private func builtInRedactionRow() -> NSView {
        let titleLabel = NSTextField(labelWithString: "内置识别项")
        titleLabel.font = DesignTokens.Font.body
        titleLabel.textColor = DesignTokens.label1

        let hintLabel = NSTextField(labelWithString: "编辑态 ⇧M 一键脱敏")
        hintLabel.font = DesignTokens.Font.note
        hintLabel.textColor = DesignTokens.label3

        let headerRow = NSStackView(views: [titleLabel, makeHorizontalSpacer(), hintLabel])
        headerRow.orientation = .horizontal
        headerRow.alignment = .centerY
        headerRow.spacing = 8
        headerRow.translatesAutoresizingMaskIntoConstraints = false
        headerRow.widthAnchor.constraint(equalToConstant: Self.rowWidth).isActive = true

        redactionKindChips.removeAll()
        let enabledSet = Set(settings.redactionConfig.enabledBuiltInKinds)
        var chips: [GlassFilterChip] = []
        for kind in SensitiveKind.builtInCases {
            let chip = GlassFilterChip(title: kind.displayName, isSelected: enabledSet.contains(kind))
            chip.onToggle = { [weak self] _ in
                self?.redactionChipToggled()
            }
            redactionKindChips[kind] = chip
            chips.append(chip)
        }

        let chipGrid = packChipsIntoRows(chips, maxWidth: Self.rowWidth, spacing: 8)

        let stack = NSStackView(views: [headerRow, chipGrid])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.edgeInsets = NSEdgeInsets(top: 10, left: 0, bottom: 10, right: 0)
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.widthAnchor.constraint(equalToConstant: Self.rowWidth).isActive = true
        return stack
    }

    private func packChipsIntoRows(_ chips: [GlassFilterChip], maxWidth: CGFloat, spacing: CGFloat) -> NSStackView {
        var rows: [[GlassFilterChip]] = []
        var currentRow: [GlassFilterChip] = []
        var currentWidth: CGFloat = 0

        for chip in chips {
            let chipWidth = ceil(chip.intrinsicContentSize.width)
            let needed = currentRow.isEmpty ? chipWidth : spacing + chipWidth
            if !currentRow.isEmpty && currentWidth + needed > maxWidth {
                rows.append(currentRow)
                currentRow = [chip]
                currentWidth = chipWidth
            } else {
                currentRow.append(chip)
                currentWidth += needed
            }
        }
        if !currentRow.isEmpty {
            rows.append(currentRow)
        }

        let rowViews = rows.map { rowChips -> NSStackView in
            let row = NSStackView(views: rowChips)
            row.orientation = .horizontal
            row.alignment = .centerY
            row.spacing = spacing
            return row
        }
        let container = NSStackView(views: rowViews)
        container.orientation = .vertical
        container.alignment = .leading
        container.spacing = 8
        return container
    }

    private func redactionChipToggled() {
        let enabled = SensitiveKind.builtInCases.filter { redactionKindChips[$0]?.isSelected ?? false }
        if settings.redactionConfig.enabledBuiltInKinds != enabled {
            settings.redactionConfig.enabledBuiltInKinds = enabled
            persist()
            Log.event(.app, "settings.redactionBuiltIns", ["count": "\(enabled.count)"])
        }
    }

    private func commitCustomKeywords(_ rawText: String) {
        let parsed = RedactionRuleConfig.parseTokenList(rawText)
        if settings.redactionConfig.customKeywords != parsed {
            settings.redactionConfig.customKeywords = parsed
            persist()
        }
        customKeywordsField?.text = parsed.joined(separator: ", ")
    }

    private func commitCustomRegex(_ rawText: String) {
        let parsed = RedactionRuleConfig.parseRegexList(rawText)
        let validOnly = parsed.filter { SensitiveTextDetector.validateRegex($0).isValid }
        if settings.redactionConfig.customRegexPatterns != validOnly {
            settings.redactionConfig.customRegexPatterns = validOnly
            settings.redactionConfig = settings.redactionConfig.sanitized()
            persist()
        }
        if validOnly.count == parsed.count {
            let normalizedText = validOnly.joined(separator: "; ")
            customRegexField?.text = normalizedText
            updateRegexStatusLabel(for: normalizedText)
        } else {
            updateRegexStatusLabel(for: rawText)
        }
    }

    private func commitWhitelistKeywords(_ rawText: String) {
        let parsed = RedactionRuleConfig.parseTokenList(rawText)
        if settings.redactionConfig.whitelistKeywords != parsed {
            settings.redactionConfig.whitelistKeywords = parsed
            persist()
        }
        customWhitelistField?.text = parsed.joined(separator: ", ")
    }

    private func updateRegexStatusLabel(for rawText: String) {
        guard let regexStatusLabel else { return }
        let patterns = RedactionRuleConfig.parseRegexList(rawText)
        guard !patterns.isEmpty else {
            regexStatusLabel.textColor = DesignTokens.label3
            regexStatusLabel.stringValue = "留空表示不使用自定义正则"
            return
        }
        for (idx, pattern) in patterns.enumerated() {
            let validation = SensitiveTextDetector.validateRegex(pattern)
            if !validation.isValid {
                let reason = validation.reason ?? "正则语法无效"
                regexStatusLabel.textColor = DesignTokens.statusError
                regexStatusLabel.stringValue = "⚠ 第 \(idx + 1) 条无效：\(reason)（将自动跳过该条）"
                return
            }
        }
        regexStatusLabel.textColor = DesignTokens.statusOK
        regexStatusLabel.stringValue = "✓ \(patterns.count) 条自定义正则已就绪"
    }

    private func refreshRedactionUI() {
        guard builtTabs.contains(.exportPrivacy) else { return }
        let enabled = Set(settings.redactionConfig.enabledBuiltInKinds)
        for (kind, chip) in redactionKindChips {
            chip.isSelected = enabled.contains(kind)
        }
        customKeywordsField?.text = settings.redactionConfig.customKeywords.joined(separator: ", ")
        let regexText = settings.redactionConfig.customRegexPatterns.joined(separator: "; ")
        customRegexField?.text = regexText
        updateRegexStatusLabel(for: regexText)
        customWhitelistField?.text = settings.redactionConfig.whitelistKeywords.joined(separator: ", ")
    }

    @objc private func exportSettingsClicked() {
        commitActiveTextInput()
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        panel.canCreateDirectories = true
        panel.nameFieldStringValue = "Snapcut-Settings-\(Self.exportDateString()).json"
        panel.message = "导出 Snapcut 设置备份（JSON）"
        panel.prompt = "导出"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let data = try AppSettingsTransfer.exportJSON(settings)
            try data.write(to: url, options: .atomic)
            CaptureToast.show(message: "已导出配置备份", status: .ok)
            Log.event(.app, "settings.exportJSON", ["file": url.lastPathComponent])
        } catch {
            CaptureToast.show(message: "导出配置失败：\(error.localizedDescription)", status: .warn)
        }
    }

    @objc private func importSettingsClicked() {
        stopOtherRecorders(except: nil)
        commitActiveTextInput()
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.message = "选择 Snapcut 设置备份文件（JSON）"
        panel.prompt = "导入"
        guard panel.runModal() == .OK, let url = panel.url else { return }

        do {
            let data = try Data(contentsOf: url)
            let result = try AppSettingsTransfer.importJSON(data)
            settings = result.settings
            persist()
            refreshControls()
            if builtTabs.contains(.toolbar), let stack = toolbarOrderCardStack {
                populateToolbarOrderRows(into: stack)
            }
            if result.droppedInvalidRegexCount > 0 {
                CaptureToast.show(
                    message: "已导入配置（自动跳过 \(result.droppedInvalidRegexCount) 条无效正则）",
                    status: .ok
                )
            } else {
                CaptureToast.show(message: "已导入配置并立即生效", status: .ok)
            }
            Log.event(.app, "settings.importJSON", [
                "schemaVersion": "\(result.schemaVersion)",
                "droppedRegex": "\(result.droppedInvalidRegexCount)",
            ])
        } catch let error as SettingsTransferError {
            switch error {
            case .unsupportedSchemaVersion(let version):
                CaptureToast.show(
                    message: "不支持的配置版本（v\(version)），请升级 Snapcut 后再试",
                    status: .warn
                )
            case .invalidJSON(let detail):
                CaptureToast.show(message: "配置文件格式无效：\(detail)", status: .warn)
            }
        } catch {
            CaptureToast.show(message: "读取配置文件失败：\(error.localizedDescription)", status: .warn)
        }
    }

    private static func exportDateString() -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: Date())
    }

    private func makeVerticalFieldRow(
        title: String,
        subtitle: String,
        field: SettingsGlassTextField,
        footerView: NSView? = nil
    ) -> NSView {
        let titleLabel = NSTextField(labelWithString: title)
        titleLabel.font = DesignTokens.Font.body
        titleLabel.textColor = DesignTokens.label1

        let subLabel = NSTextField(labelWithString: subtitle)
        subLabel.font = DesignTokens.Font.note
        subLabel.textColor = DesignTokens.label2
        subLabel.maximumNumberOfLines = 2
        subLabel.lineBreakMode = .byWordWrapping
        subLabel.translatesAutoresizingMaskIntoConstraints = false
        subLabel.widthAnchor.constraint(equalToConstant: Self.rowWidth).isActive = true

        var views: [NSView] = [titleLabel, subLabel, field]
        if let footerView {
            views.append(footerView)
        }
        let stack = NSStackView(views: views)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 4
        stack.setCustomSpacing(6, after: subLabel)
        if footerView != nil {
            stack.setCustomSpacing(5, after: field)
        }
        stack.edgeInsets = NSEdgeInsets(top: 10, left: 0, bottom: 10, right: 0)
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.widthAnchor.constraint(equalToConstant: Self.rowWidth).isActive = true
        return stack
    }

    // MARK: - 视觉记忆历史：自动清理 / 手动清理

    /// 当前自动清理档位在分段控件里的下标（旧配置/非法值回落「不清理」）
    private var autoCleanSegmentIndex: Int {
        AppSettings.HistoryAutoCleanDays.allCases.firstIndex(of: settings.historyAutoCleanDays) ?? 0
    }

    private func autoCleanHistoryRow() -> NSView {
        let segment = GlassSegmentedControl(
            titles: AppSettings.HistoryAutoCleanDays.allCases.map(\.shortLabel)
        )
        segment.setSelectedIndex(autoCleanSegmentIndex, animated: false)
        segment.onSelect = { [weak self] index in
            self?.historyAutoCleanChanged(index)
        }
        historyAutoCleanSegment = segment
        return settingRow(
            "自动清理过期记录",
            subtitle: "按时间自动清理未星标截图，星标记录永久保留",
            subtitleLines: 2,
            trailing: [segment]
        )
    }

    private func recordingsHistoryRow() -> NSView {
        let button = GlassMiniButton(title: "查看历史")
        button.target = self
        button.action = #selector(openRecordingsHistoryFromSettings)
        return settingRow(
            "录屏 / GIF 历史",
            subtitle: "在视觉记忆库中查看已保存的录屏与 GIF，支持预览、裁剪与导出",
            subtitleLines: 2,
            trailing: [button]
        )
    }

    @objc private func openRecordingsHistoryFromSettings() {
        window?.close()
        AppCoordinatorShared.coordinator?.openRecordingsHistory()
    }

    private func manualCleanHistoryRow() -> NSView {
        let unstarred = GlassMiniButton(title: "清理未星标")
        unstarred.target = self
        unstarred.action = #selector(cleanUnstarredHistory)
        historyCleanUnstarredBtn = unstarred

        let clearAll = GlassMiniButton(title: "清空全部")
        clearAll.target = self
        clearAll.action = #selector(clearAllHistoryRecords)
        historyCleanAllBtn = clearAll

        let (row, subtitle) = settingRowWithMutableSubtitle(
            "手动清理历史",
            initialSubtitle: historyCleanSubtitleText(),
            trailing: [unstarred, clearAll]
        )
        historyCleanCountLabel = subtitle
        return row
    }

    private func historyCleanSubtitleText() -> String {
        let stats = AppCoordinatorShared.coordinator?.historyStats()
        return "当前共 \(stats?.total ?? 0) 条（含 \(stats?.starred ?? 0) 条星标）"
    }

    /// 同步副标题里的实时条数与按钮可用态（设置窗成为 key / 清理后 / 档位变更后）
    private func refreshHistoryCleanRow() {
        guard builtTabs.contains(.general), let historyCleanCountLabel else { return }
        let stats = AppCoordinatorShared.coordinator?.historyStats()
        let total = stats?.total ?? 0
        let starred = stats?.starred ?? 0
        historyCleanCountLabel.stringValue = historyCleanSubtitleText()
        // GlassMiniButton 没有内建禁用视觉态（它是全页面共用的控件，不动它），
        // 这里用 alpha 轻度压暗 + isEnabled 双保险，避免“看着能点却没反应”
        let canCleanUnstarred = total - starred > 0
        let canCleanAll = total > 0
        historyCleanUnstarredBtn?.isEnabled = canCleanUnstarred
        historyCleanUnstarredBtn?.alphaValue = canCleanUnstarred ? 1 : 0.45
        historyCleanAllBtn?.isEnabled = canCleanAll
        historyCleanAllBtn?.alphaValue = canCleanAll ? 1 : 0.45
    }

    /// 切换自动清理档位：立即持久化 + 协调器同步档位并清一次（不等下次启动）
    private func historyAutoCleanChanged(_ index: Int) {
        let all = AppSettings.HistoryAutoCleanDays.allCases
        guard all.indices.contains(index) else { return }
        let value = all[index]
        guard settings.historyAutoCleanDays != value else { return }

        let before = AppCoordinatorShared.coordinator?.historyStats().total ?? 0
        settings.historyAutoCleanDays = value
        persist()
        let after = AppCoordinatorShared.coordinator?.historyStats().total ?? 0
        let removed = max(0, before - after)
        refreshHistoryCleanRow()
        if removed > 0 {
            CaptureToast.show(message: "已按\(value.shortLabel)清理 \(removed) 条过期历史", status: .ok)
        }
        Log.event(.app, "settings.historyAutoClean", [
            "days": "\(value.rawValue)",
            "removed": "\(removed)",
        ])
    }

    @objc private func cleanUnstarredHistory() {
        guard let coordinator = AppCoordinatorShared.coordinator else { return }
        let stats = coordinator.historyStats()
        guard stats.total - stats.starred > 0 else {
            CaptureToast.show(message: "没有未星标历史可清理", status: .warn)
            refreshHistoryCleanRow()
            return
        }
        let removed = coordinator.clearHistory(includeStarred: false)
        refreshHistoryCleanRow()
        CaptureToast.show(message: "已清理 \(removed) 条未星标历史", status: .ok)
    }

    @objc private func clearAllHistoryRecords() {
        guard let coordinator = AppCoordinatorShared.coordinator else { return }
        let stats = coordinator.historyStats()
        guard stats.total > 0 else {
            CaptureToast.show(message: "历史库已经是空的", status: .warn)
            refreshHistoryCleanRow()
            return
        }

        // 星标也会被清掉 ⇒ 必须一次轻确认（不弹二次弹窗，不改默认按钮优先级）
        let alert = NSAlert()
        alert.messageText = "清空全部历史记录？"
        alert.informativeText = "将删除全部 \(stats.total) 条截图（含 \(stats.starred) 条星标），此操作不可撤销。"
        alert.addButton(withTitle: "清空全部")
        alert.addButton(withTitle: "取消")
        alert.alertStyle = .warning
        alert.buttons.last?.keyEquivalent = "\u{1b}"
        guard alert.runModal() == .alertFirstButtonReturn else { return }

        let removed = coordinator.clearHistory(includeStarred: true)
        refreshHistoryCleanRow()
        CaptureToast.show(message: "已清空全部 \(removed) 条历史", status: .ok)
    }

    // MARK: - 文本剪贴板历史：自动清理 / 忽略应用 / 手动清理

    private var textClipboardAutoCleanSegmentIndex: Int {
        AppSettings.HistoryAutoCleanDays.allCases.firstIndex(of: settings.textClipboardAutoCleanDays) ?? 0
    }

    private func textClipboardAutoCleanRow() -> NSView {
        let segment = GlassSegmentedControl(
            titles: AppSettings.HistoryAutoCleanDays.allCases.map(\.shortLabel)
        )
        segment.setSelectedIndex(textClipboardAutoCleanSegmentIndex, animated: false)
        segment.onSelect = { [weak self] index in
            self?.textClipboardAutoCleanChanged(index)
        }
        textClipboardAutoCleanSegment = segment
        return settingRow(
            "自动清理未星标",
            subtitle: "按时间自动清理未星标文本，星标文本永久保留",
            subtitleLines: 2,
            trailing: [segment]
        )
    }

    private func textClipboardCleanRow() -> NSView {
        let cleanButton = GlassMiniButton(title: "清理…")
        cleanButton.target = self
        cleanButton.action = #selector(showTextClipboardCleanMenu(_:))
        textClipboardCleanButton = cleanButton

        let (row, subtitle) = settingRowWithMutableSubtitle(
            "清理文本历史",
            initialSubtitle: textClipboardCleanSubtitleText(),
            trailing: [cleanButton]
        )
        textClipboardCleanCountLabel = subtitle
        return row
    }

    private func textClipboardCleanSubtitleText() -> String {
        let summary = TextClipboardStore.shared.countSummary()
        return "共 \(summary.total) 条（星标 \(summary.starred) 条）"
    }

    private func refreshTextClipboardCleanRow() {
        guard builtTabs.contains(.general), let textClipboardCleanCountLabel else { return }
        let summary = TextClipboardStore.shared.countSummary()
        textClipboardCleanCountLabel.stringValue = "共 \(summary.total) 条（星标 \(summary.starred) 条）"
        let canClean = summary.total > 0
        textClipboardCleanButton?.isEnabled = canClean
        textClipboardCleanButton?.alphaValue = canClean ? 1 : 0.45
    }

    private func textClipboardAutoCleanChanged(_ index: Int) {
        let all = AppSettings.HistoryAutoCleanDays.allCases
        guard all.indices.contains(index) else { return }
        let value = all[index]
        guard settings.textClipboardAutoCleanDays != value else { return }

        let before = TextClipboardStore.shared.countSummary().total
        settings.textClipboardAutoCleanDays = value
        persist()
        let after = TextClipboardStore.shared.countSummary().total
        let removed = max(0, before - after)
        refreshTextClipboardCleanRow()
        if removed > 0 {
            CaptureToast.show(message: "已按\(value.shortLabel)清理 \(removed) 条过期文本", status: .ok)
        }
        Log.event(.app, "settings.textClipboardAutoClean", [
            "days": "\(value.rawValue)",
            "removed": "\(removed)",
        ])
    }

    private func commitTextClipboardIgnoredApps(_ rawText: String) {
        let parsed = TextClipboardPrivacyFilter.parseIgnoredAppsInput(rawText)
        if settings.textClipboardIgnoredApps != parsed {
            settings.textClipboardIgnoredApps = parsed
            persist()
        }
        textClipboardIgnoredAppsField?.text = TextClipboardPrivacyFilter.formatIgnoredAppsInput(parsed)
    }

    @objc private func showTextClipboardCleanMenu(_ sender: NSButton) {
        let summary = TextClipboardStore.shared.countSummary()
        let menu = NSMenu()

        let cleanUnstarred = NSMenuItem(
            title: "清理未星标文本（\(summary.unstarred) 条）",
            action: #selector(cleanUnstarredTextClipboard),
            keyEquivalent: ""
        )
        cleanUnstarred.target = self
        cleanUnstarred.isEnabled = summary.unstarred > 0
        menu.addItem(cleanUnstarred)

        let clearAll = NSMenuItem(
            title: "清空全部文本（含星标，\(summary.total) 条）",
            action: #selector(clearAllTextClipboard),
            keyEquivalent: ""
        )
        clearAll.target = self
        clearAll.isEnabled = summary.total > 0
        menu.addItem(clearAll)

        let origin = NSPoint(x: 0, y: sender.bounds.height + 6)
        menu.popUp(positioning: nil, at: origin, in: sender)
    }

    @objc private func cleanUnstarredTextClipboard() {
        let summary = TextClipboardStore.shared.countSummary()
        guard summary.unstarred > 0 else {
            CaptureToast.show(message: "没有未星标文本可清理", status: .warn)
            refreshTextClipboardCleanRow()
            return
        }
        let removed = AppCoordinatorShared.coordinator?.clearTextClipboardHistory(includeStarred: false)
            ?? TextClipboardStore.shared.clearAll(includeStarred: false)
        refreshTextClipboardCleanRow()
        CaptureToast.show(message: "已清理 \(removed) 条未星标文本", status: .ok)
    }

    @objc private func clearAllTextClipboard() {
        let summary = TextClipboardStore.shared.countSummary()
        guard summary.total > 0 else {
            CaptureToast.show(message: "文本剪贴板历史已经是空的", status: .warn)
            refreshTextClipboardCleanRow()
            return
        }

        if summary.starred > 0 {
            let alert = NSAlert()
            alert.messageText = "清空全部文本历史？"
            alert.informativeText = "将删除全部 \(summary.total) 条文本记录（含 \(summary.starred) 条星标），此操作不可撤销。"
            alert.addButton(withTitle: "清空全部")
            alert.addButton(withTitle: "取消")
            alert.alertStyle = .warning
            alert.buttons.last?.keyEquivalent = "\u{1b}"
            guard alert.runModal() == .alertFirstButtonReturn else { return }
        }

        let removed = AppCoordinatorShared.coordinator?.clearTextClipboardHistory(includeStarred: true)
            ?? TextClipboardStore.shared.clearAll(includeStarred: true)
        refreshTextClipboardCleanRow()
        CaptureToast.show(message: "已清空全部 \(removed) 条文本历史", status: .ok)
    }

    private func installTextClipboardObserver() {
        guard textClipboardObserver == nil else { return }
        textClipboardObserver = NotificationCenter.default.addObserver(
            forName: TextClipboardStore.didChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshTextClipboardCleanRow()
            }
        }
    }

    private func removeTextClipboardObserver() {
        if let textClipboardObserver {
            NotificationCenter.default.removeObserver(textClipboardObserver)
            self.textClipboardObserver = nil
        }
    }

    private func persist() {
        guard let store else { return }
        store.save(settings)
        AppCoordinatorShared.coordinator?.settings = settings
        AppCoordinatorShared.coordinator?.rebindCaptureHotkeys()
        AppCoordinatorShared.coordinator?.invalidateToolbar()
    }

    // MARK: - 布局积木（外置分组标题 + 晶透卡片 + 一致行高节奏）

    private func makePageHeader(title: String, subtitle: String, trailing: NSView? = nil) -> NSView {
        let titleLabel = NSTextField(labelWithString: title)
        titleLabel.font = .systemFont(ofSize: 19, weight: .bold)
        titleLabel.textColor = DesignTokens.label1

        let subLabel = NSTextField(labelWithString: subtitle)
        subLabel.font = DesignTokens.Font.note
        subLabel.textColor = DesignTokens.label2
        subLabel.maximumNumberOfLines = 2
        subLabel.lineBreakMode = .byWordWrapping
        subLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let textCol = NSStackView(views: [titleLabel, subLabel])
        textCol.orientation = .vertical
        textCol.alignment = .leading
        textCol.spacing = 3
        textCol.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        trailing?.setContentCompressionResistancePriority(.required, for: .horizontal)
        var views: [NSView] = [textCol, makeHorizontalSpacer()]
        if let trailing { views.append(trailing) }
        let row = NSStackView(views: views)
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 12
        row.translatesAutoresizingMaskIntoConstraints = false
        // 宽度不在这里钉死：页头现在被 installFixedHeaderPage 直接左右贴 pane
        // （pane 宽 544 - 两侧 28 = 488 = cardWidth），再叠一条常量宽度只会白多一条等价约束。
        return row
    }

    private func makeSection(
        title: String,
        symbol: String? = nil,
        rows: [NSView]
    ) -> NSView {
        let card = SettingsGlassCard()
        var content: [NSView] = []
        for (i, rowView) in rows.enumerated() {
            if i > 0 {
                content.append(makeCardHairline())
            }
            content.append(rowView)
        }
        let stack = NSStackView(views: content)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 0
        stack.edgeInsets = NSEdgeInsets(top: 0, left: Self.cardInnerPaddingH, bottom: 0, right: Self.cardInnerPaddingH)
        stack.translatesAutoresizingMaskIntoConstraints = false
        card.contentContainer.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: card.contentContainer.topAnchor),
            stack.bottomAnchor.constraint(equalTo: card.contentContainer.bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: card.contentContainer.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: card.contentContainer.trailingAnchor),
        ])
        return wrapSectionHeader(title: title, symbol: symbol, card: card)
    }

    /// 统一分组标题头：16×16 光学定宽单色线性图标槽 + 6pt 固定间距 + 12pt 中字重中性灰标题
    /// 彻底杜绝跨 Tab 彩色糖果图标、实心块与 AI 星星混杂，所有分组标题严格垂直对齐。
    private func wrapSectionHeader(
        title: String,
        symbol: String? = nil,
        card: NSView
    ) -> NSView {
        var headerViews: [NSView] = []
        if let symbol {
            let iconSlot = NSView()
            iconSlot.translatesAutoresizingMaskIntoConstraints = false

            let icon = NSImageView()
            let config = NSImage.SymbolConfiguration(pointSize: 11.5, weight: .medium, scale: .medium)
                .applying(.preferringMonochrome())
            icon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
                .withSymbolConfiguration(config)
            icon.contentTintColor = DesignTokens.label2.withAlphaComponent(0.86)
            icon.imageScaling = .scaleProportionallyDown
            icon.translatesAutoresizingMaskIntoConstraints = false
            iconSlot.addSubview(icon)
            NSLayoutConstraint.activate([
                iconSlot.widthAnchor.constraint(equalToConstant: 16),
                iconSlot.heightAnchor.constraint(equalToConstant: 16),
                icon.centerXAnchor.constraint(equalTo: iconSlot.centerXAnchor),
                icon.centerYAnchor.constraint(equalTo: iconSlot.centerYAnchor),
                icon.widthAnchor.constraint(lessThanOrEqualToConstant: 15),
                icon.heightAnchor.constraint(lessThanOrEqualToConstant: 15),
            ])
            headerViews.append(iconSlot)
        }
        let headerLabel = NSTextField(labelWithString: title)
        headerLabel.font = .systemFont(ofSize: 12, weight: .medium)
        headerLabel.textColor = DesignTokens.label2
        headerViews.append(headerLabel)

        let headerWrap = NSStackView(views: headerViews)
        headerWrap.orientation = .horizontal
        headerWrap.alignment = .centerY
        headerWrap.spacing = 6
        headerWrap.edgeInsets = NSEdgeInsets(top: 0, left: 4, bottom: 0, right: 4)

        let group = NSStackView(views: [headerWrap, card])
        group.orientation = .vertical
        group.alignment = .leading
        group.spacing = 6
        group.translatesAutoresizingMaskIntoConstraints = false
        return group
    }

    private func makeCardHairline() -> NSView {
        let hair = SettingsHairlineView()
        hair.translatesAutoresizingMaskIntoConstraints = false
        hair.widthAnchor.constraint(equalToConstant: Self.rowWidth).isActive = true
        hair.heightAnchor.constraint(equalToConstant: 0.5).isActive = true
        return hair
    }

    private func settingRow(
        _ labelText: String,
        subtitle: String? = nil,
        subtitleLines: Int = 1,
        trailing: [NSView]
    ) -> NSStackView {
        let label = NSTextField(labelWithString: labelText)
        label.font = DesignTokens.Font.body
        label.textColor = DesignTokens.label1
        label.setContentCompressionResistancePriority(.required, for: .horizontal)

        let leadingView: NSView
        let height: CGFloat
        if let subtitle {
            let sub = NSTextField(labelWithString: subtitle)
            sub.font = DesignTokens.Font.note
            sub.textColor = DesignTokens.label2
            // 长副文案（超过一行）允许换行，避免末尾被截成「…」读不懂语义
            if subtitleLines > 1 {
                sub.maximumNumberOfLines = subtitleLines
                sub.lineBreakMode = .byWordWrapping
                sub.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            }
            let col = NSStackView(views: [label, sub])
            col.orientation = .vertical
            col.alignment = .leading
            col.spacing = 2
            leadingView = col
            height = subtitleLines > 1 ? 58 : 50
        } else {
            leadingView = label
            height = 38
        }

        let stack = NSStackView(views: [leadingView, makeHorizontalSpacer()] + trailing)
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = DesignTokens.Spacing.s2
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.widthAnchor.constraint(equalToConstant: Self.rowWidth).isActive = true
        stack.heightAnchor.constraint(equalToConstant: height).isActive = true
        return stack
    }

    private func settingRowWithMutableSubtitle(
        _ labelText: String,
        initialSubtitle: String,
        subtitleSymbol: String? = nil,
        subtitleTint: NSColor? = nil,
        subtitleLines: Int = 1,
        trailing: [NSView]
    ) -> (NSStackView, NSTextField) {
        let label = NSTextField(labelWithString: labelText)
        label.font = DesignTokens.Font.body
        label.textColor = DesignTokens.label1

        let sub = NSTextField(labelWithString: initialSubtitle)
        sub.font = DesignTokens.Font.note
        sub.textColor = DesignTokens.label2
        sub.translatesAutoresizingMaskIntoConstraints = false
        sub.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        if subtitleLines > 1 {
            sub.maximumNumberOfLines = subtitleLines
            sub.lineBreakMode = .byWordWrapping
        }

        let subtitleView: NSView
        if let subtitleSymbol {
            let icon = NSImageView()
            icon.image = NSImage(systemSymbolName: subtitleSymbol, accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: 10.5, weight: .medium))
            icon.contentTintColor = subtitleTint ?? DesignTokens.label2
            icon.translatesAutoresizingMaskIntoConstraints = false
            icon.setContentCompressionResistancePriority(.required, for: .horizontal)
            let subRow = NSStackView(views: [icon, sub])
            subRow.orientation = .horizontal
            subRow.alignment = .centerY
            subRow.spacing = 4
            subRow.translatesAutoresizingMaskIntoConstraints = false
            subRow.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            subtitleView = subRow
        } else {
            subtitleView = sub
        }

        let col = NSStackView(views: [label, subtitleView])
        col.orientation = .vertical
        col.alignment = .leading
        col.spacing = 2
        col.translatesAutoresizingMaskIntoConstraints = false
        col.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        for v in trailing {
            v.setContentCompressionResistancePriority(.required, for: .horizontal)
        }

        let height: CGFloat = subtitleLines > 1 ? 58 : 50
        let stack = NSStackView(views: [col, makeHorizontalSpacer()] + trailing)
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = DesignTokens.Spacing.s2
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.widthAnchor.constraint(equalToConstant: Self.rowWidth).isActive = true
        stack.heightAnchor.constraint(equalToConstant: height).isActive = true
        return (stack, sub)
    }

    private func makeHorizontalSpacer() -> NSView {
        let spacer = NSView()
        spacer.translatesAutoresizingMaskIntoConstraints = false
        spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        spacer.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        return spacer
    }

    /// 固定页头 + 只滚卡片区。
    ///
    /// 页头（大标题 / 副标题 / 可选右侧按钮）钉死在 pane 顶部 `46pt`——与左侧栏「设置」
    /// 大标题（`titleLabel.top == sidebar.top + 46`）严格同一基线，各 Tab 切来切去顶部都不跑；
    /// 页头下方 14pt 一条 0.5pt 发丝线，再往下才是 `NSScrollView`，只有设置卡片会滚，
    /// 长页面滚到顶也不会把标题推进红绿灯区域。
    private func installFixedHeaderPage(header: NSView, sections: [NSView], into pane: NSView) {
        header.translatesAutoresizingMaskIntoConstraints = false
        pane.addSubview(header)

        let hairline = SettingsHairlineView()
        hairline.translatesAutoresizingMaskIntoConstraints = false
        pane.addSubview(hairline)

        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = false
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        scroll.translatesAutoresizingMaskIntoConstraints = false
        // .fullSizeContentView 窗口下系统会自动往 scrollView 顶部塞约 28pt contentInset，
        // 不关掉的话卡片区凭空下坠一截，页头与卡片之间的间距就变成「随系统版本漂移」的量。
        scroll.automaticallyAdjustsContentInsets = false
        scroll.contentInsets = NSEdgeInsets(top: 0, left: 0, bottom: 0, right: 0)
        pane.addSubview(scroll)

        let content = NSStackView(views: sections)
        content.orientation = .vertical
        content.alignment = .leading
        content.spacing = 16
        content.edgeInsets = NSEdgeInsets(
            top: 16,
            left: Self.contentPaddingH,
            bottom: 24,
            right: Self.contentPaddingH
        )
        content.translatesAutoresizingMaskIntoConstraints = false

        let doc = SettingsFlippedDocumentView()
        doc.translatesAutoresizingMaskIntoConstraints = false
        doc.addSubview(content)
        scroll.documentView = doc

        NSLayoutConstraint.activate([
            // 页头：与左侧「设置」大标题（46pt）水平齐平
            header.topAnchor.constraint(equalTo: pane.topAnchor, constant: 46),
            header.leadingAnchor.constraint(equalTo: pane.leadingAnchor, constant: Self.contentPaddingH),
            header.trailingAnchor.constraint(equalTo: pane.trailingAnchor, constant: -Self.contentPaddingH),

            hairline.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 14),
            hairline.leadingAnchor.constraint(equalTo: pane.leadingAnchor, constant: Self.contentPaddingH),
            hairline.trailingAnchor.constraint(equalTo: pane.trailingAnchor, constant: -Self.contentPaddingH),
            hairline.heightAnchor.constraint(equalToConstant: 0.5),

            scroll.topAnchor.constraint(equalTo: hairline.bottomAnchor),
            scroll.leadingAnchor.constraint(equalTo: pane.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: pane.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: pane.bottomAnchor),

            doc.topAnchor.constraint(equalTo: scroll.contentView.topAnchor),
            doc.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
            doc.trailingAnchor.constraint(equalTo: scroll.contentView.trailingAnchor),

            content.topAnchor.constraint(equalTo: doc.topAnchor),
            content.leadingAnchor.constraint(equalTo: doc.leadingAnchor),
            content.trailingAnchor.constraint(equalTo: doc.trailingAnchor),
            content.bottomAnchor.constraint(equalTo: doc.bottomAnchor),
        ])
    }

    // MARK: - 文案映射

    private static func afterCaptureLabel(_ action: AppSettings.AfterCaptureAction) -> String {
        switch action {
        case .copy: return "复制到剪贴板"
        case .save: return "保存到文件"
        case .pin: return "贴到屏幕"
        }
    }

    private static func filenameLabel(_ style: AppSettings.FilenameStyle) -> String {
        switch style {
        case .timestamp: return "时间戳"
        case .appAndTime: return "应用名 + 时间"
        case .askEveryTime: return "每次询问"
        }
    }
}

// MARK: - 玻璃分隔线

@MainActor
private final class SettingsHairlineView: NSView {
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        applyColor()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("unsupported") }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyColor()
    }

    private func applyColor() {
        layer?.backgroundColor = DesignTokens.hair.cgColor
    }
}

private final class SettingsFlippedDocumentView: NSView {
    override var isFlipped: Bool { true }
}

// MARK: - 只读键帽胶囊

@MainActor
private final class SettingsReadOnlyKeycapView: NSView {
    private let label: NSTextField

    init(keyText: String) {
        label = NSTextField(labelWithString: keyText)
        super.init(frame: .zero)
        wantsLayer = true
        translatesAutoresizingMaskIntoConstraints = false
        layer?.cornerRadius = DesignTokens.Radius.kbd
        layer?.cornerCurve = .continuous
        layer?.borderWidth = 0.5

        label.font = DesignTokens.Font.monoDigit(11.5)
        label.textColor = DesignTokens.label1
        label.alignment = .center
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)

        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: DesignTokens.Control.kbdHeight),
            widthAnchor.constraint(greaterThanOrEqualToConstant: DesignTokens.Control.kbdMinWidth),
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        applyColors()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("unsupported") }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyColors()
    }

    private func applyColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = DesignTokens.fillKbd.cgColor
            layer?.borderColor = DesignTokens.stroke.cgColor
        }
    }
}

// MARK: - 宿主规则说明图标按钮与浮卡

@MainActor
private final class SettingsInfoIconButton: NSButton {
    private var isHot = false
    private var isActivePopover = false
    private var trackingArea: NSTrackingArea?

    init() {
        super.init(frame: .zero)
        isBordered = false
        focusRingType = .none
        bezelStyle = .regularSquare
        title = ""
        imagePosition = .imageOnly
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.cornerRadius = 9
        layer?.cornerCurve = .continuous

        image = NSImage(systemSymbolName: "info.circle", accessibilityDescription: "查看自动投递选目标规则")?
            .withSymbolConfiguration(.init(pointSize: 12.5, weight: .medium))

        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: 18),
            heightAnchor.constraint(equalToConstant: 18),
        ])
        setAccessibilityLabel("查看自动投递选目标规则")
        applyStyle()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("unsupported") }

    override var alignmentRectInsets: NSEdgeInsets { NSEdgeInsetsZero }

    func setActiveState(_ active: Bool) {
        guard isActivePopover != active else { return }
        isActivePopover = active
        applyStyle()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways], owner: self)
        addTrackingArea(area)
        trackingArea = area
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        addCursorRect(bounds, cursor: .pointingHand)
    }

    override func mouseEntered(with event: NSEvent) {
        isHot = true
        applyStyle()
    }

    override func mouseExited(with event: NSEvent) {
        isHot = false
        applyStyle()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyStyle()
    }

    private func applyStyle() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            if isActivePopover {
                contentTintColor = DesignTokens.accent
                layer?.backgroundColor = DesignTokens.accentSoft.cgColor
            } else if isHot {
                contentTintColor = DesignTokens.accent
                layer?.backgroundColor = DesignTokens.fill.cgColor
            } else {
                contentTintColor = DesignTokens.label2
                layer?.backgroundColor = NSColor.clear.cgColor
            }
        }
    }
}

@MainActor
private final class AIHostRulesPopoverViewController: NSViewController {
    private static let popoverWidth: CGFloat = 320
    private static let padding: CGFloat = 14
    private static let iconColumnWidth: CGFloat = 18
    private static let itemGap: CGFloat = 8

    override func loadView() {
        let root = NSView()
        root.translatesAutoresizingMaskIntoConstraints = false

        let titleLabel = NSTextField(labelWithString: "⌘↩ 自动发送如何选择目标？")
        titleLabel.font = .systemFont(ofSize: 13, weight: .semibold)
        titleLabel.textColor = DesignTokens.label1

        let hairline = SettingsHairlineView()
        hairline.translatesAutoresizingMaskIntoConstraints = false
        hairline.heightAnchor.constraint(equalToConstant: 0.5).isActive = true

        let item1 = makeRuleItem(
            symbol: "clock.arrow.circlepath",
            lead: "优先发给最近用过的宿主",
            body: "按窗口切换顺序自动找第一个运行中的白名单 Agent，避免你在网页或聊天窗口截 Bug 时误粘回原窗口。"
        )
        let item2 = makeRuleItem(
            symbol: "paperplane",
            lead: "GUI 贴图 · TUI 粘路径",
            body: "桌面端（Antigravity / Cursor / Codex 等）直接贴瘦身图；终端（Herdr / ELYTerminal / Ghostty 等）粘贴干净短路径 /tmp/snapcut/...。"
        )
        let item3 = makeRuleItem(
            symbol: "plus.circle",
            lead: "没识别到你的工具？",
            body: "点右侧「+ 添加应用」，或在任意截图/录屏预览窗右键 AI 按钮当场一键收录。"
        )

        let itemsStack = NSStackView(views: [item1, item2, item3])
        itemsStack.orientation = .vertical
        itemsStack.alignment = .leading
        itemsStack.spacing = 10

        let contentStack = NSStackView(views: [titleLabel, hairline, itemsStack])
        contentStack.orientation = .vertical
        contentStack.alignment = .leading
        contentStack.spacing = 10
        contentStack.edgeInsets = NSEdgeInsets(
            top: Self.padding,
            left: Self.padding,
            bottom: Self.padding,
            right: Self.padding
        )
        contentStack.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(contentStack)

        NSLayoutConstraint.activate([
            root.widthAnchor.constraint(equalToConstant: Self.popoverWidth),
            contentStack.topAnchor.constraint(equalTo: root.topAnchor),
            contentStack.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            contentStack.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            contentStack.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            hairline.widthAnchor.constraint(equalToConstant: Self.popoverWidth - Self.padding * 2),
        ])

        root.layoutSubtreeIfNeeded()
        preferredContentSize = root.fittingSize
        self.view = root
    }

    private func makeRuleItem(symbol: String, lead: String, body: String) -> NSView {
        let icon = NSImageView()
        let iconConfig = NSImage.SymbolConfiguration(pointSize: 12, weight: .medium, scale: .medium)
            .applying(.preferringMonochrome())
        icon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(iconConfig)
        icon.contentTintColor = DesignTokens.label2
        icon.imageScaling = .scaleProportionallyDown
        icon.translatesAutoresizingMaskIntoConstraints = false

        let iconWrap = NSView()
        iconWrap.translatesAutoresizingMaskIntoConstraints = false
        iconWrap.addSubview(icon)
        NSLayoutConstraint.activate([
            iconWrap.widthAnchor.constraint(equalToConstant: Self.iconColumnWidth),
            iconWrap.heightAnchor.constraint(equalToConstant: 18),
            icon.centerXAnchor.constraint(equalTo: iconWrap.centerXAnchor),
            icon.centerYAnchor.constraint(equalTo: iconWrap.centerYAnchor),
        ])

        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = 2.5

        let attributed = NSMutableAttributedString(
            string: lead,
            attributes: [
                .font: NSFont.systemFont(ofSize: 11.5, weight: .semibold),
                .foregroundColor: DesignTokens.label1,
                .paragraphStyle: paragraph,
            ]
        )
        attributed.append(NSAttributedString(
            string: " — \(body)",
            attributes: [
                .font: NSFont.systemFont(ofSize: 11.5, weight: .regular),
                .foregroundColor: DesignTokens.label2,
                .paragraphStyle: paragraph,
            ]
        ))

        let textMaxWidth = Self.popoverWidth - Self.padding * 2 - Self.iconColumnWidth - Self.itemGap
        let textLabel = NSTextField(wrappingLabelWithString: "")
        textLabel.isEditable = false
        textLabel.isSelectable = false
        textLabel.drawsBackground = false
        textLabel.isBezeled = false
        textLabel.maximumNumberOfLines = 0
        textLabel.lineBreakMode = .byWordWrapping
        textLabel.preferredMaxLayoutWidth = textMaxWidth
        textLabel.attributedStringValue = attributed
        textLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let row = NSStackView(views: [iconWrap, textLabel])
        row.orientation = .horizontal
        row.alignment = .top
        row.spacing = Self.itemGap
        row.translatesAutoresizingMaskIntoConstraints = false
        row.widthAnchor.constraint(equalToConstant: Self.popoverWidth - Self.padding * 2).isActive = true
        return row
    }
}

/// 宿主列表渐进披露行：与上方宿主严格对齐左 24pt 图标槽与右边缘操作列，透明无灰块，悬停仅做清淡文字/强调色反馈
@MainActor
private final class SettingsHostDisclosureRow: NSView {
    private let onToggle: () -> Void
    private var tracking: NSTrackingArea?
    private var isHovered = false
    private let chevron = NSImageView()
    private let titleLabel = NSTextField(labelWithString: "")
    private let trailingLabel = NSTextField(labelWithString: "")

    init(title: String, count: Int, expanded: Bool, width: CGFloat, onToggle: @escaping () -> Void) {
        self.onToggle = onToggle
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false

        // 严格复用 makeHostRow 的 24×24 图标槽宽与 10pt 间距，确保文字左边缘与上方宿主名一线对齐
        let iconSlot = NSView()
        iconSlot.translatesAutoresizingMaskIntoConstraints = false
        let chevronConfig = NSImage.SymbolConfiguration(pointSize: 10, weight: .semibold, scale: .medium)
            .applying(.preferringMonochrome())
        chevron.image = NSImage(
            systemSymbolName: expanded ? "chevron.down" : "chevron.right",
            accessibilityDescription: nil
        )?.withSymbolConfiguration(chevronConfig)
        chevron.translatesAutoresizingMaskIntoConstraints = false
        iconSlot.addSubview(chevron)

        titleLabel.stringValue = title
        titleLabel.font = .systemFont(ofSize: 12, weight: .regular)
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.translatesAutoresizingMaskIntoConstraints = false

        trailingLabel.stringValue = expanded ? "收起" : "显示 \(count) 项"
        trailingLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        trailingLabel.alignment = .right
        trailingLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        trailingLabel.translatesAutoresizingMaskIntoConstraints = false

        let spacer = NSView()
        spacer.translatesAutoresizingMaskIntoConstraints = false
        spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        spacer.setContentCompressionResistancePriority(.init(1), for: .horizontal)

        let row = NSStackView(views: [iconSlot, titleLabel, spacer, trailingLabel])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 10
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)

        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: width),
            heightAnchor.constraint(equalToConstant: 36),
            iconSlot.widthAnchor.constraint(equalToConstant: 24),
            iconSlot.heightAnchor.constraint(equalToConstant: 24),
            chevron.centerXAnchor.constraint(equalTo: iconSlot.centerXAnchor),
            chevron.centerYAnchor.constraint(equalTo: iconSlot.centerYAnchor),
            row.leadingAnchor.constraint(equalTo: leadingAnchor),
            row.trailingAnchor.constraint(equalTo: trailingAnchor),
            row.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])

        applyStyle()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        tracking = area
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        addCursorRect(bounds, cursor: .pointingHand)
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if newWindow == nil && isHovered {
            isHovered = false
            applyStyle()
        }
    }

    override func mouseEntered(with event: NSEvent) {
        isHovered = true
        applyStyle()
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        applyStyle()
    }

    override func mouseUp(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        isHovered = false
        applyStyle()
        if bounds.contains(pt) {
            onToggle()
        }
    }

    private func applyStyle() {
        if isHovered {
            chevron.contentTintColor = DesignTokens.accent
            titleLabel.textColor = DesignTokens.label1
            trailingLabel.textColor = DesignTokens.accent
        } else {
            chevron.contentTintColor = DesignTokens.label3
            titleLabel.textColor = DesignTokens.label2
            trailingLabel.textColor = DesignTokens.label3
        }
    }
}
