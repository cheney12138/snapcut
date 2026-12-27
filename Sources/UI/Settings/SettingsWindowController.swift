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

    var store: (any SettingsStoring)?
    var settings = AppSettings.defaultSettings

    var windowBuilt = false
    var builtTabs: Set<Tab> = []
    var panesBuilt: Bool { !builtTabs.isEmpty }
    weak var paneContainer: NSView?
    var lastShowRefreshAt: CFTimeInterval = 0
    var keyMonitor: Any?
    var activeTabIndex: Int = -1
    private(set) var captureHideGeneration: UInt64 = 0

    struct AIHostSnapshot: Sendable {
        let bundleKey: String
        let isRunning: Bool
        let appURL: URL?
    }

    struct AIHostRowHandles {
        let bundleKey: String
        let rule: AgentHostRule
        let appURL: URL?
        let isRunning: Bool
        let dotView: NSView
        let statusLabel: NSTextField
    }
    var aiHostRowHandles: [String: AIHostRowHandles] = [:]
    var appIconCache: [String: NSImage] = [:]
    var appURLCache: [String: URL?] = [:]
    var aiWorkflowScanTask: Task<Void, Never>?
    var aiWorkflowScanGeneration: UInt64 = 0
    var lastHostSnapshots: [AIHostSnapshot]?
    var lastMCPInspections: [MCPClientInspection]?
    var lastSymlinkState: MCPSymlinkState?
    var lastMCPHelperExists: Bool?

    enum Tab: Int, CaseIterable {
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

    var tabRail: GlassTabRail!
    let generalPane = NSView()
    let exportPrivacyPane = NSView()
    let aiWorkflowPane = NSView()
    let toolbarPane = NSView()
    let hotkeyPane = NSView()
    let aboutPane = NSView()

    var tabPanes: [NSView] {
        [generalPane, exportPrivacyPane, aiWorkflowPane, toolbarPane, hotkeyPane, aboutPane]
    }

    // 关于 tab 控件
    var permDot: NSView?
    var permPill: NSView?
    var permBadgeLabel: NSTextField?
    var permButtonRef: GlassMiniButton?
    var permSubtitleLabel: NSTextField?
    // 辅助功能权限（智能框选表格/控件/网页元素用）
    var axPermDot: NSView?
    var axPermPill: NSView?
    var axPermBadgeLabel: NSTextField?
    var axPermButtonRef: GlassMiniButton?
    var axPermSubtitleLabel: NSTextField?
    var updateSwitch: GlassSwitch!
    var updateSubtitleLabel: NSTextField!
    var traceLogSubtitleLabel: NSTextField?

    // 通用 & 导出与脱敏 tab 控件
    var launchAtLoginSwitch: GlassSwitch!
    var launchAtLoginHintRow: NSView!
    var launchAtLoginHintLabel: NSTextField!
    var launchAtLoginOpenBtn: GlassMiniButton!
    var afterCapturePopup: GlassPopUpButton!
    var pathSubtitleLabel: NSTextField!
    var filenamePopup: GlassPopUpButton!
    var historyStepper: GlassStepperControl!
    var historyAutoCleanSegment: GlassSegmentedControl!
    var historyCleanCountLabel: NSTextField!
    var historyCleanUnstarredBtn: GlassMiniButton!
    var historyCleanAllBtn: GlassMiniButton!
    var autoIndexOCRSwitch: GlassSwitch!
    var textClipboardEnabledSwitch: GlassSwitch!
    var textClipboardStepper: GlassStepperControl!
    var textClipboardAutoCleanSegment: GlassSegmentedControl!
    var textClipboardDirectPasteSwitch: GlassSwitch!
    var textClipboardIgnoredAppsField: SettingsGlassTextField!
    var textClipboardCleanCountLabel: NSTextField!
    var textClipboardCleanButton: GlassMiniButton!
    var textClipboardObserver: NSObjectProtocol?
    var smartClipboardSwitch: GlassSwitch!
    var notifySwitch: GlassSwitch!
    var soundSwitch: GlassSwitch!
    var imageExportFormatSegment: GlassSegmentedControl!
    var imageExportScaleSegment: GlassSegmentedControl!
    var imageExportQualitySegment: GlassSegmentedControl!
    var exportQualitySubtitleLabel: NSTextField!
    var redactionKindChips: [SensitiveKind: GlassFilterChip] = [:]
    var builtInRedactionCountLabel: NSTextField!
    var aiSendRedactionGuardSegment: GlassSegmentedControl!
    var customKeywordsTokenField: GlassTokenChipField!
    var customKeywordsCountLabel: NSTextField!
    var customFieldNamesTokenField: GlassTokenChipField!
    var customFieldNamesCountLabel: NSTextField!
    var fieldSuggestionsBar: RedactionSuggestionChipsBar!
    var customWhitelistTokenField: GlassTokenChipField!
    var customWhitelistCountLabel: NSTextField!
    var whitelistSuggestionsBar: RedactionSuggestionChipsBar!
    var regexDisclosureHeader: RedactionDisclosureHeaderView!
    var regexExpandedContainer: NSStackView!
    var regexRulesListStack: NSStackView!
    var regexAddField: SettingsGlassTextField!
    var regexAddErrorLabel: NSTextField!
    var isRegexSectionExpanded = false
    var sandboxDisclosureHeader: RedactionDisclosureHeaderView!
    var sandboxExpandedContainer: NSStackView!
    var redactionSandboxView: RedactionTestSandboxView?
    var isSandboxSectionExpanded = false
    var redactionConfigObserver: NSObjectProtocol?

    // AI 工作流 tab 控件
    var aiDefaultTierSegment: GlassSegmentedControl!
    var aiDefaultTierSubtitleLabel: NSTextField!
    var aiOptimizeClipboardAndDragSwitch: GlassSwitch!
    var aiShowToolbarButtonSwitch: GlassSwitch!
    var aiAutoPasteSwitch: GlassSwitch!
    var aiPreserveClipboardSwitch: GlassSwitch!
    var aiHostListStack: NSStackView!
    weak var aiHostInfoButton: SettingsInfoIconButton?
    weak var aiHostStatusDot: NSView?
    weak var aiHostStatusSubtitleLabel: NSTextField?
    var aiShowUninstalledHosts = false
    var aiHostRulesPopover: NSPopover?
    var aiStoryboardFrameSegment: GlassSegmentedControl!
    var aiStoryboardClickMarkerSwitch: GlassSwitch!
    var aiStoryboardTimelineSwitch: GlassSwitch!
    var aiMCPEnabledSwitch: GlassSwitch!
    var aiMCPStatusDot: NSView?
    var aiMCPStatusPill: NSView?
    var aiMCPStatusBadgeLabel: NSTextField?
    var aiMCPPathRow: NSView?
    var aiMCPPathSubtitleLabel: NSTextField?
    var aiMCPCopyHintLabel: NSTextField?
    var aiMCPCopyFeedbackGeneration: Int = 0
    var aiMCPClientListStack: NSStackView!
    var aiShowUndetectedMCPClients = false
    var aiSavingsAuditView: AISavingsAuditCardView?
    var selectedAISavingsPeriod: AISavingsPeriod = .today
    var selectedAISavingsScope: AISavingsScope = .all
    var aiSavingsObserver: NSObjectProtocol?
    var aiSavingsRefreshTask: Task<Void, Never>?

    // 工具栏 tab 控件
    var toolbarSizeSegment: GlassSegmentedControl!
    var toolbarPreview: ToolbarMiniPreviewView!
    var toolbarOrderCardStack: NSStackView?

    // 快捷键 tab 控件
    var regionRecorder: GlassHotkeyRecorderView!
    var fullScreenRecorder: GlassHotkeyRecorderView!
    var recordVideoRecorder: GlassHotkeyRecorderView!
    var recordGIFRecorder: GlassHotkeyRecorderView!
    var historySpotlightRecorder: GlassHotkeyRecorderView!
    var textClipboardRecorder: GlassHotkeyRecorderView!
    var editorRecorders: [String: GlassHotkeyRecorderView] = [:]
    var spotlightRecorders: [String: GlassHotkeyRecorderView] = [:]
    var hotkeyHintBanner: NSView!
    var hotkeyHintLabel: NSTextField!

    init() {
        super.init(window: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("unsupported") }

    // MARK: - 尺寸规格

    static let sidebarWidth: CGFloat = 196
    static let contentWidth: CGFloat = 544
    static let windowHeight: CGFloat = 600
    static let contentPaddingH: CGFloat = 28
    static let cardWidth: CGFloat = contentWidth - contentPaddingH * 2   // 488
    static let cardInnerPaddingH: CGFloat = 14
    static let rowWidth: CGFloat = cardWidth - cardInnerPaddingH * 2    // 460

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
        return CGWindowID(exactly: window.windowNumber)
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
        let winID = window.windowNumber > 0 ? CGWindowID(exactly: window.windowNumber) : nil
        Log.event(.app, "settings.window.restoreForScroll", [
            "winID": "\(winID ?? 0)",
            "order": orderFront ? "front" : "back",
        ])
        return winID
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

    static func findFirstScrollView(in root: NSView) -> NSScrollView? {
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
        installRedactionConfigObserver()
        refreshActiveTab(forceAsyncScan: true)
        lastShowRefreshAt = CACurrentMediaTime()
        if TrayPopoverController.shared.isPresentedOrClosing {
            TrayPopoverController.shared.dismiss(animated: false, reason: "openSettings")
        }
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

    func ensureWindow() {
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

    func commitActiveTextInput() {
        customKeywordsTokenField?.commitPendingInput()
        customFieldNamesTokenField?.commitPendingInput()
        customWhitelistTokenField?.commitPendingInput()
        commitPendingRegexIfValid()
        if window?.firstResponder is NSTextView {
            window?.makeFirstResponder(nil)
        }
    }

    func selectTab(_ index: Int, animated: Bool = true, refresh: Bool = true) {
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
        installRedactionConfigObserver()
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
        removeRedactionConfigObserver()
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

    func installKeyMonitor() {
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

    func removeKeyMonitor() {
        if let keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
            self.keyMonitor = nil
        }
    }

    // MARK: - Panes 按需构建

    func pane(for tab: Tab) -> NSView {
        switch tab {
        case .general: return generalPane
        case .exportPrivacy: return exportPrivacyPane
        case .aiWorkflow: return aiWorkflowPane
        case .toolbar: return toolbarPane
        case .hotkey: return hotkeyPane
        case .about: return aboutPane
        }
    }

    func ensurePaneBuilt(for tab: Tab) {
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

    // MARK: - 刷新与持久化

    func refreshActiveTab(forceAsyncScan: Bool) {
        guard let tab = Tab(rawValue: activeTabIndex) else { return }
        refreshTab(tab, forceAsyncScan: forceAsyncScan)
    }

    func refreshTab(_ tab: Tab, forceAsyncScan: Bool) {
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

    func refreshControls() {
        for tab in builtTabs {
            refreshTab(tab, forceAsyncScan: tab == .aiWorkflow)
        }
    }

    // MARK: - 布局积木（外置分组标题 + 晶透卡片 + 一致行高节奏）

    func makePageHeader(title: String, subtitle: String, trailing: NSView? = nil) -> NSView {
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

    func makeSection(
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
    func wrapSectionHeader(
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

    func makeCardHairline() -> NSView {
        let hair = SettingsHairlineView()
        hair.translatesAutoresizingMaskIntoConstraints = false
        hair.widthAnchor.constraint(equalToConstant: Self.rowWidth).isActive = true
        hair.heightAnchor.constraint(equalToConstant: 0.5).isActive = true
        return hair
    }

    func settingRow(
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

    func settingRowWithMutableSubtitle(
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

    func makeHorizontalSpacer() -> NSView {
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
    func installFixedHeaderPage(header: NSView, sections: [NSView], into pane: NSView) {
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

    static func afterCaptureLabel(_ action: AppSettings.AfterCaptureAction) -> String {
        switch action {
        case .copy: return "复制到剪贴板"
        case .save: return "保存到文件"
        case .pin: return "贴到屏幕"
        }
    }

    static func filenameLabel(_ style: AppSettings.FilenameStyle) -> String {
        switch style {
        case .timestamp: return "时间戳"
        case .appAndTime: return "应用名 + 时间"
        case .askEveryTime: return "每次询问"
        }
    }
}
