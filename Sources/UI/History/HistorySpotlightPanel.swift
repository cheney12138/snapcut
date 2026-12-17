import AppKit
import Carbon.HIToolbox

/// Apple Liquid Glass Spotlight 风格视觉记忆速搜浮窗（T2.3）
///
/// 设计要点：
/// - 零外部直连：不 import Vision / ScreenCaptureKit，也不直连 HistoryStore，所有数据与动作经 Callbacks 注入；
/// - 明暗自适应：面板不钉暗色外观，采用 `DesignTokens.Mat.liquidGlass(..., style: .clear)`（macOS 26 原生液态玻璃 / macOS 15 自动回落 `AdaptiveGlassView`）；
/// - 焦点严谨：呼出前记录 `previousApp`（含 PID），激活面板并聚焦搜索框即刻盲打；关闭/执行动作后稳妥归还焦点（`onReopenEdit` 例外，将焦点留给即将打开的编辑器）；
/// - 零闪烁刷新：`reloadIfVisible()` 保留滚动偏移与尽量保留当前选中项，后台 OCR 索引就绪时无闪烁增量更新。
@MainActor
final class HistorySpotlightPanel: NSObject {
    static let shared = HistorySpotlightPanel()

    enum TabMode: String, Equatable, Sendable {
        case visual
        case text
    }

    struct TextCallbacks {
        var loadRecords: @MainActor () -> [TextClipboardRecord]
        var onSearch: (@MainActor (TextClipboardFilterCriteria) -> [TextClipboardSearchMatch])? = nil
        var appFacetsProvider: (@MainActor () -> [TextClipboardAppFacet])? = nil
        var onCopyText: @MainActor (TextClipboardRecord, _ directPaste: Bool) -> Void
        var onToggleStar: @MainActor (TextClipboardRecord) -> Bool = { _ in false }
        var onDeleteRecord: @MainActor (TextClipboardRecord) -> Bool = { _ in false }
        var onClearHistory: @MainActor (_ includeStarred: Bool) -> Int = { _ in 0 }
        var onOpenURL: (@MainActor (URL) -> Void)? = nil
        var isTextHistoryEnabled: @MainActor () -> Bool = { true }
        var prefersDirectPaste: @MainActor () -> Bool = { false }
        var canDirectPaste: @MainActor () -> Bool = { false }
        var onCopyFormattedText: (@MainActor (_ text: String, _ toastMessage: String) -> Void)? = nil

        init(
            loadRecords: @escaping @MainActor () -> [TextClipboardRecord],
            onSearch: (@MainActor (TextClipboardFilterCriteria) -> [TextClipboardSearchMatch])? = nil,
            appFacetsProvider: (@MainActor () -> [TextClipboardAppFacet])? = nil,
            onCopyText: @escaping @MainActor (TextClipboardRecord, _ directPaste: Bool) -> Void,
            onToggleStar: @escaping @MainActor (TextClipboardRecord) -> Bool = { _ in false },
            onDeleteRecord: @escaping @MainActor (TextClipboardRecord) -> Bool = { _ in false },
            onClearHistory: @escaping @MainActor (_ includeStarred: Bool) -> Int = { _ in 0 },
            onOpenURL: (@MainActor (URL) -> Void)? = nil,
            isTextHistoryEnabled: @escaping @MainActor () -> Bool = { true },
            prefersDirectPaste: @escaping @MainActor () -> Bool = { false },
            canDirectPaste: @escaping @MainActor () -> Bool = { false },
            onCopyFormattedText: (@MainActor (_ text: String, _ toastMessage: String) -> Void)? = nil
        ) {
            self.loadRecords = loadRecords
            self.onSearch = onSearch
            self.appFacetsProvider = appFacetsProvider
            self.onCopyText = onCopyText
            self.onToggleStar = onToggleStar
            self.onDeleteRecord = onDeleteRecord
            self.onClearHistory = onClearHistory
            self.onOpenURL = onOpenURL
            self.isTextHistoryEnabled = isTextHistoryEnabled
            self.prefersDirectPaste = prefersDirectPaste
            self.canDirectPaste = canDirectPaste
            self.onCopyFormattedText = onCopyFormattedText
        }
    }

    struct Callbacks {
        var loadRecords: @MainActor () -> [HistoryRecord]
        /// 纯内存查询（0 磁盘 I/O）：同步布局阶段只允许调它，命中不了就先用占位
        var cachedThumbnail: @MainActor (HistoryRecord, CGFloat) -> NSImage?
        /// 异步加载：未命中缓存的缩略图在后台解码，回主线程交给面板
        var loadThumbnailAsync: @MainActor (HistoryRecord, CGFloat) async -> NSImage?
        var onCopyImage: @MainActor (HistoryRecord) -> Void
        var onReopenEdit: @MainActor (HistoryRecord) -> Void
        var onPin: @MainActor (HistoryRecord) -> Void
        var onCopyOCRText: @MainActor (HistoryRecord) -> Void
        /// 记录主图片的文件路径（拖出到第三方 App 用）；未注入或文件已清则卡片不可拖出
        var fileURLForRecord: (@MainActor (HistoryRecord) -> URL?)? = nil
        var onDismiss: (@MainActor () -> Void)?
        /// 星标切换（返回切换后的**新状态**）。带默认空实现：Wave 2 接线前 AppCoordinator
        /// 的既有构造点无需改动即可编译，点星标也不会误写任何持久化。
        var onToggleStar: @MainActor (HistoryRecord) -> Bool = { _ in false }
        /// 结构化检索（未注入时面板用 Core 纯函数在本地计算，依然零 HistoryStore 直连）
        var onSearch: (@MainActor (HistoryFilterCriteria) -> [HistorySearchMatch])? = nil
        /// 来源 App 统计面（未注入时面板用 `HistorySearch.appFacets` 本地计算）
        var appFacetsProvider: (@MainActor () -> [HistoryAppFacet])? = nil
        /// 删除单条历史（返回是否删除成功）。默认空实现返回 false：未接线时面板不动任何数据
        var onDeleteRecord: @MainActor (HistoryRecord) -> Bool = { _ in false }
        /// 批量清理历史（`includeStarred = false` 只清未星标），返回实际移除条数
        var onClearHistory: @MainActor (_ includeStarred: Bool) -> Int = { _ in 0 }
        /// 打开历史录屏 / GIF 预览（视频可裁剪、压制或转 GIF）
        var onOpenMedia: (@MainActor (HistoryRecord) -> Void)? = nil
        /// 复制历史录屏 / GIF 原文件到系统剪贴板
        var onCopyMediaFile: (@MainActor (HistoryRecord) -> Void)? = nil
        /// 在访达中选中历史录屏 / GIF 原文件
        var onRevealMediaInFinder: (@MainActor (HistoryRecord) -> Void)? = nil
        /// 单张或多选截图按 AI 上下文预算直推给活跃 Agent 宿主（⌘↵ / 右键「发给 AI」）
        var onSendToAI: (@MainActor ([HistoryRecord]) -> Void)? = nil
        /// 文本剪贴板历史回调（Wave 2C 接线前缺省为 nil）
        var textCallbacks: TextCallbacks? = nil

        init(
            loadRecords: @escaping @MainActor () -> [HistoryRecord],
            cachedThumbnail: @escaping @MainActor (HistoryRecord, CGFloat) -> NSImage?,
            loadThumbnailAsync: @escaping @MainActor (HistoryRecord, CGFloat) async -> NSImage?,
            onCopyImage: @escaping @MainActor (HistoryRecord) -> Void,
            onReopenEdit: @escaping @MainActor (HistoryRecord) -> Void,
            onPin: @escaping @MainActor (HistoryRecord) -> Void,
            onCopyOCRText: @escaping @MainActor (HistoryRecord) -> Void,
            fileURLForRecord: (@MainActor (HistoryRecord) -> URL?)? = nil,
            onDismiss: (@MainActor () -> Void)? = nil,
            onToggleStar: @escaping @MainActor (HistoryRecord) -> Bool = { _ in false },
            onSearch: (@MainActor (HistoryFilterCriteria) -> [HistorySearchMatch])? = nil,
            appFacetsProvider: (@MainActor () -> [HistoryAppFacet])? = nil,
            onDeleteRecord: @escaping @MainActor (HistoryRecord) -> Bool = { _ in false },
            onClearHistory: @escaping @MainActor (_ includeStarred: Bool) -> Int = { _ in 0 },
            onOpenMedia: (@MainActor (HistoryRecord) -> Void)? = nil,
            onCopyMediaFile: (@MainActor (HistoryRecord) -> Void)? = nil,
            onRevealMediaInFinder: (@MainActor (HistoryRecord) -> Void)? = nil,
            onSendToAI: (@MainActor ([HistoryRecord]) -> Void)? = nil,
            textCallbacks: TextCallbacks? = nil
        ) {
            self.loadRecords = loadRecords
            self.cachedThumbnail = cachedThumbnail
            self.loadThumbnailAsync = loadThumbnailAsync
            self.onCopyImage = onCopyImage
            self.onReopenEdit = onReopenEdit
            self.onPin = onPin
            self.onCopyOCRText = onCopyOCRText
            self.fileURLForRecord = fileURLForRecord
            self.onDismiss = onDismiss
            self.onToggleStar = onToggleStar
            self.onSearch = onSearch
            self.appFacetsProvider = appFacetsProvider
            self.onDeleteRecord = onDeleteRecord
            self.onClearHistory = onClearHistory
            self.onOpenMedia = onOpenMedia
            self.onCopyMediaFile = onCopyMediaFile
            self.onRevealMediaInFinder = onRevealMediaInFinder
            self.onSendToAI = onSendToAI
            self.textCallbacks = textCallbacks
        }
    }

    // MARK: - 布局规格

    private enum Spec {
        static let panelWidth: CGFloat = 760
        static let panelHeight: CGFloat = 500
        static let shadowMargin: CGFloat = 20
        static let cornerRadius: CGFloat = 18
        static let searchBarHeight: CGFloat = 54
        /// 搜索栏下方横向胶囊过滤条（全部 / ★ 星标 / 高频来源 App）
        static let filterBarHeight: CGFloat = 32
        static let footerHeight: CGFloat = 42
        static let columns: Int = 3
        static let gridPaddingH: CGFloat = 16
        static let gridPaddingV: CGFloat = 12
        static let gridGapH: CGFloat = 12
        static let gridGapV: CGFloat = 12
        static let cardHeight: CGFloat = 188
        static let thumbMaxSide: CGFloat = 440
        /// 胶囊栏最多展示的高频来源 App 个数
        static let maxAppChips: Int = 6
        /// 星标快捷键在设置里尚未注册时的产品约定回落（Wave 2 会写进 AppSettings 默认表）
        static let toggleStarFallbackCombo: String = "cmd+s"
        /// 删除当前选中卡片的快捷键（设置里尚未注册 delete 时的产品约定回落）
        static let deleteFallbackCombo: String = "cmd+delete"
    }

    // MARK: - 状态

    private var callbacks: Callbacks?
    private var panel: SpotlightPanelWindow?
    private var outerShadowView: OuterShadowView?
    private var panelRoot: NSView?
    private var contentHost: NSView?

    private var modeSegment: SpotlightModeSegmentedControl!
    private var searchIconLeadingToSegment: NSLayoutConstraint?
    private var searchIconLeadingToBar: NSLayoutConstraint?
    private var searchField: NSTextField!
    private var countBadgeView: SpotlightBadgeView!
    private var countLabel: NSTextField!
    private var clearButton: SpotlightIconButton!
    private var batchModeButton: SpotlightBatchModeButton!
    private var closeButton: SpotlightIconButton!
    private var filterBar: SpotlightFilterBarView!
    private var scrollView: NSScrollView!
    private var gridDocumentView: SpotlightFlippedView!
    private var textSplitView: TextClipboardSplitView!
    private var emptyStateView: SpotlightEmptyStateView!

    private var footerReopenButton: SpotlightActionButton!
    private var footerPinButton: SpotlightActionButton!
    private var footerCopyTextButton: SpotlightActionButton!
    private var footerActionDivider: NSView!
    private var footerCleanButton: SpotlightActionButton!
    private var footerView: NSView!
    private var hintsStack: NSStackView?
    private var currentHintMode: FooterHintMode?
    private var actionsStack: NSStackView!
    private var batchFooterView: NSView!
    private var batchStatusLabel: NSTextField!
    private var batchSelectAllButton: SpotlightActionButton!
    private var batchClearButton: SpotlightActionButton!
    private var batchDragButton: SpotlightBatchDragButton!
    private var batchDeleteButton: SpotlightActionButton!
    private var batchDoneButton: SpotlightActionButton!

    private var activeTab: TabMode = .visual
    private var allRecords: [HistoryRecord] = []
    private var matches: [HistorySearchMatch] = []
    /// 胶囊栏选中的精确来源 App（与搜索框 `@App` 叠加，等效条件取交集）
    private var activeSourceApp: String?
    /// 胶囊栏「★ 星标」开关（与 `@star` 叠加）
    private var starredChipActive = false
    /// 胶囊栏「录屏」开关（与 `@rec` 叠加）
    private var recordingsChipActive = false
    private var selectedIndex: Int?

    /// 文本历史数据与独立胶囊过滤态
    private var allTextRecords: [TextClipboardRecord] = []
    private var textMatches: [TextClipboardSearchMatch] = []
    private var selectedTextIndex: Int?
    private var textActiveSourceApp: String?
    private var textStarredChipActive = false
    private var textActiveKind: TextClipboardKind?
    private var lastCrossTabVisualHitCount = 0
    /// 批量勾选记录 ID（按勾选先后保序，跨搜索词/筛选胶囊保留）
    private var checkedRecordOrder: [String] = []
    /// 显式多选模式开关（开启后卡片点击任意位置即可切换勾选）
    private var isBatchSelectMode = false
    /// 上一次勾选的锚点记录 ID（供 ⇧+Click 连续范围勾选）
    private var lastCheckedAnchorID: String?
    private var cardPool: [HistoryCardView] = []
    private var thumbnailCache: [String: NSImage] = [:]

    /// 本轮异步补图任务（每次重新 applySearch / dismiss 都要取消上一轮）
    private var thumbnailLoadTask: Task<Void, Never>?

    private var isPresented = false
    private var isContextMenuOpen = false
    /// 卡片拖出会话进行中：挂起「失焦/外部点击自动关闭」，否则一拖出面板就没了
    private var isDragSuspended = false
    /// 拖放结束后的失焦保护宽限期，防止目标 App 抢焦点触发自动关闭
    private var dragResignGraceUntil: Date = .distantPast
    private var presentationEpoch = 0
    private var previousApp: NSRunningApplication?
    private var previousAppPID: Int?
    private var keyMonitor: Any?
    private var resignActiveObserver: NSObjectProtocol?

    private static let dateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "MM-dd HH:mm"
        return formatter
    }()

    private override init() {
        super.init()
    }

    // MARK: - 公开 API

    var isVisible: Bool {
        isPresented && (panel?.isVisible ?? false)
    }

    var currentTab: TabMode { activeTab }

    func toggle(callbacks: Callbacks) {
        if isVisible {
            dismiss()
        } else {
            show(callbacks: callbacks)
        }
    }

    private enum FooterHintMode: Equatable {
        case empty
        case image
        case recording
        case text(directPaste: Bool)
        case textEmpty
    }

    func show(callbacks: Callbacks, initialTab: TabMode = .visual, initialRecordingsOnly: Bool = false) {
        self.callbacks = callbacks
        ensurePanelBuilt()
        guard let panel else { return }

        if !isPresented {
            capturePreviousApplication()
        }

        presentationEpoch += 1
        isPresented = true
        isContextMenuOpen = false

        let textClipboardEnabled = AppCoordinatorShared.coordinator?.settings.textClipboardEnabled ?? false
        let resolvedTab: TabMode = (initialRecordingsOnly || !textClipboardEnabled) ? .visual : initialTab
        activeTab = resolvedTab
        modeSegment.isHidden = !textClipboardEnabled
        searchIconLeadingToSegment?.isActive = textClipboardEnabled
        searchIconLeadingToBar?.isActive = !textClipboardEnabled

        // 定位到鼠标所在屏幕可见区域居中偏上（先确定面板宽度，再刷新网格布局）
        let targetFrame = computePanelFrame()
        let reduce = DesignTokens.Motion.reduceMotion
        if !reduce {
            panel.setFrame(
                NSRect(
                    x: targetFrame.minX,
                    y: targetFrame.minY - DesignTokens.Motion.enterRise,
                    width: targetFrame.width,
                    height: targetFrame.height
                ),
                display: false
            )
        } else {
            panel.setFrame(targetFrame, display: false)
        }
        panel.alphaValue = 0

        // 清空上次搜索词与双侧胶囊过滤态，重置多选与拖拽宽限状态，重新加载双侧全量记录
        currentHintMode = nil
        searchField.stringValue = ""
        activeSourceApp = nil
        starredChipActive = false
        recordingsChipActive = initialRecordingsOnly
        textActiveSourceApp = nil
        textStarredChipActive = false
        textActiveKind = nil
        lastCrossTabVisualHitCount = 0
        checkedRecordOrder = []
        isBatchSelectMode = false
        lastCheckedAnchorID = nil
        dragResignGraceUntil = .distantPast
        allRecords = callbacks.loadRecords()
        allTextRecords = callbacks.textCallbacks?.loadRecords() ?? []
        // 只剔除已不存在记录的失效缩略图，其余保留（上一轮的图直接复用，免二次解码）
        let validIDs = Set(allRecords.map(\.id))
        thumbnailCache = thumbnailCache.filter { validIDs.contains($0.key) }

        modeSegment.setMode(activeTab, animated: false)
        modeSegment.setCrossTabHitCounts(visual: nil, text: nil)
        textSplitView?.resetTransientJSONViewState()
        updateSearchPlaceholder()
        applySearch(query: "", preferredRecordID: nil, preserveScroll: false)

        installEventMonitors()

        NSApp.activate(ignoringOtherApps: true)
        panel.orderFrontRegardless()
        panel.makeKeyAndOrderFront(nil)
        focusSearchField()
        let activeEpoch = presentationEpoch
        DispatchQueue.main.async { [weak self] in
            guard let self, self.isVisible, self.presentationEpoch == activeEpoch else { return }
            self.focusSearchField()
        }

        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = DesignTokens.Motion.enterDuration
            ctx.timingFunction = DesignTokens.Motion.easeOutStrong
            panel.animator().alphaValue = 1
            if !reduce {
                panel.animator().setFrame(targetFrame, display: true)
            }
        }

        Log.event(.history, "spotlight.show", [
            "tab": activeTab.rawValue,
            "records": "\(allRecords.count)",
            "textRecords": "\(allTextRecords.count)",
            "recordingsOnly": "\(initialRecordingsOnly)",
        ])
    }

    func switchTab(to tab: TabMode) {
        guard isVisible else { return }
        if activeTab != tab {
            activeTab = tab
            currentHintMode = nil
            modeSegment.setMode(tab, animated: true)
            updateSearchPlaceholder()
            let preferredID = (tab == .visual)
                ? selectedMatch?.record.id
                : selectedTextMatch?.record.id
            applySearch(
                query: searchField.stringValue,
                preferredRecordID: preferredID,
                preserveScroll: true
            )
            Log.event(.history, "spotlight.tab.switch", ["tab": tab.rawValue])
        }
        NSApp.activate(ignoringOtherApps: true)
        panel?.makeKeyAndOrderFront(nil)
        focusSearchFieldKeepingCursor()
    }

    /// 面板已打开时直接切换「录屏 / GIF」过滤状态并刷新列表
    func setRecordingsFilter(_ active: Bool) {
        guard isVisible else { return }
        if active && activeTab == .text {
            activeTab = .visual
            currentHintMode = nil
            modeSegment.setMode(.visual, animated: true)
            updateSearchPlaceholder()
        }
        let previousSelectedID = selectedMatch?.record.id
        let hadExtraFilters = starredChipActive || activeSourceApp != nil
        if active {
            starredChipActive = false
            activeSourceApp = nil
        }
        if recordingsChipActive != active || (active && hadExtraFilters) {
            recordingsChipActive = active
            applySearch(
                query: searchField.stringValue,
                preferredRecordID: previousSelectedID,
                preserveScroll: false
            )
        } else if activeTab == .visual {
            applySearch(
                query: searchField.stringValue,
                preferredRecordID: previousSelectedID,
                preserveScroll: true
            )
        }
        NSApp.activate(ignoringOtherApps: true)
        panel?.makeKeyAndOrderFront(nil)
        focusSearchFieldKeepingCursor()
        Log.event(.history, "spotlight.filter.recordings", [
            "active": "\(recordingsChipActive)",
            "hits": "\(matches.count)",
        ])
    }

    func dismiss() {
        dismissInternal(restoreFocus: true, notifyDismiss: true)
    }

    func dismissWithoutRestoringFocus() {
        dismissInternal(restoreFocus: false, notifyDismiss: true)
    }

    /// 外部历史/OCR/文本索引更新时，如果面板正打开则无闪烁刷新双侧列表并尽量保留各自当前选中项
    func reloadIfVisible() {
        guard isVisible, let callbacks else { return }
        let previousVisualID = selectedMatch?.record.id
        let previousTextID = selectedTextMatch?.record.id
        allRecords = callbacks.loadRecords()
        allTextRecords = callbacks.textCallbacks?.loadRecords() ?? []

        // 仅清理已不存在记录的缩略图缓存，保留现有图片避免重绘闪烁
        let validIDs = Set(allRecords.map(\.id))
        thumbnailCache = thumbnailCache.filter { validIDs.contains($0.key) }
        pruneCheckedRecords()

        let currentQuery = searchField.stringValue
        if activeTab == .visual {
            refreshInactiveTextSelection(query: currentQuery, preferredTextID: previousTextID)
            applySearch(
                query: currentQuery,
                preferredRecordID: previousVisualID,
                preserveScroll: true
            )
        } else {
            refreshInactiveVisualSelection(query: currentQuery, preferredVisualID: previousVisualID)
            applySearch(
                query: currentQuery,
                preferredRecordID: previousTextID,
                preserveScroll: true
            )
        }
    }

    // MARK: - 面板构建

    private func ensurePanelBuilt() {
        guard panel == nil else { return }

        let m = Spec.shadowMargin
        let initialSize = NSSize(width: Spec.panelWidth + m * 2, height: Spec.panelHeight + m * 2)

        let window = SpotlightPanelWindow(
            contentRect: NSRect(origin: .zero, size: initialSize),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.level = .floating
        window.appearance = NSAppearance(named: .aqua)
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false
        window.isReleasedWhenClosed = false
        window.isMovableByWindowBackground = false
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        window.delegate = self
        window.keyEquivalentHandler = { [weak self] event in
            self?.handleKeyEquivalent(event) ?? false
        }

        let outer = SpotlightOuterView(frame: NSRect(origin: .zero, size: initialSize))
        outer.wantsLayer = true

        let shadowHost = OuterShadowView(spec: .spotlight, margin: m, cornerRadius: Spec.cornerRadius)
        shadowHost.translatesAutoresizingMaskIntoConstraints = false
        outer.addSubview(shadowHost)
        outerShadowView = shadowHost
        NSLayoutConstraint.activate([
            shadowHost.leadingAnchor.constraint(equalTo: outer.leadingAnchor),
            shadowHost.trailingAnchor.constraint(equalTo: outer.trailingAnchor),
            shadowHost.topAnchor.constraint(equalTo: outer.topAnchor),
            shadowHost.bottomAnchor.constraint(equalTo: outer.bottomAnchor),
        ])

        let root = NSView()
        root.wantsLayer = true
        root.translatesAutoresizingMaskIntoConstraints = false
        outer.addSubview(root)
        outer.panelRootView = root

        NSLayoutConstraint.activate([
            root.leadingAnchor.constraint(equalTo: outer.leadingAnchor, constant: m),
            root.trailingAnchor.constraint(equalTo: outer.trailingAnchor, constant: -m),
            root.topAnchor.constraint(equalTo: outer.topAnchor, constant: m),
            root.bottomAnchor.constraint(equalTo: outer.bottomAnchor, constant: -m),
        ])

        let glassSurface = DesignTokens.Mat.frostedContentGlass(
            cornerRadius: Spec.cornerRadius,
            tintAlpha: 0.36
        )

        let glassHost = glassSurface.hostView
        glassHost.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(glassHost)

        // 前景内容放到与 glassHost 同级的独立宿主上，隔离 macOS 26 NSGlassEffectView.contentView
        // 随背景亮度自动反转图标/模板图颜色的自适应活力渲染，确保全浅色外观在任何背景下稳如磐石。
        let foregroundHost = NSView()
        foregroundHost.wantsLayer = true
        foregroundHost.appearance = NSAppearance(named: .aqua)
        foregroundHost.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(foregroundHost)

        NSLayoutConstraint.activate([
            glassHost.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            glassHost.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            glassHost.topAnchor.constraint(equalTo: root.topAnchor),
            glassHost.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            foregroundHost.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            foregroundHost.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            foregroundHost.topAnchor.constraint(equalTo: root.topAnchor),
            foregroundHost.bottomAnchor.constraint(equalTo: root.bottomAnchor),
        ])

        buildContentHierarchy(in: foregroundHost)

        window.contentView = outer
        panel = window
        panelRoot = root
        contentHost = foregroundHost

        outer.layoutSubtreeIfNeeded()
        shadowHost.refreshGeometry()
    }

    private func buildContentHierarchy(in container: NSView) {
        // 1) 顶部搜索栏（整行可点击聚焦到搜索框）
        let searchBar = SpotlightSearchBarView()
        searchBar.onClickEmptyArea = { [weak self] in
            self?.focusSearchField()
        }
        searchBar.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(searchBar)

        let segment = SpotlightModeSegmentedControl()
        segment.onSelectMode = { [weak self] tab in
            self?.switchTab(to: tab)
        }
        segment.setContentHuggingPriority(.required, for: .horizontal)
        segment.setContentCompressionResistancePriority(.required, for: .horizontal)
        segment.translatesAutoresizingMaskIntoConstraints = false
        searchBar.addSubview(segment)
        modeSegment = segment

        let searchIcon = NSImageView()
        searchIcon.image = TBIcon.symbolImage(named: "magnifyingglass", pointSize: 16, weight: .medium, hierarchical: false)
        searchIcon.contentTintColor = DesignTokens.hudForeground(0.64)
        searchIcon.translatesAutoresizingMaskIntoConstraints = false
        searchBar.addSubview(searchIcon)

        let field = NSTextField()
        field.isBezeled = false
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.isEditable = true
        field.isSelectable = true
        field.allowsEditingTextAttributes = false
        field.font = NSFont.systemFont(ofSize: 16, weight: .regular)
        field.textColor = DesignTokens.label1
        field.usesSingleLineMode = true
        field.lineBreakMode = .byClipping
        field.alignment = .natural
        field.cell?.wraps = false
        field.cell?.isScrollable = true
        field.setContentHuggingPriority(.defaultLow, for: .horizontal)
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        field.delegate = self
        field.translatesAutoresizingMaskIntoConstraints = false
        searchBar.addSubview(field)
        searchField = field
        updateSearchPlaceholder()

        let badge = SpotlightBadgeView()
        badge.translatesAutoresizingMaskIntoConstraints = false
        badge.setContentHuggingPriority(.required, for: .horizontal)
        badge.setContentCompressionResistancePriority(.required, for: .horizontal)

        let badgeText = NSTextField(labelWithString: "0 条")
        badgeText.font = DesignTokens.Font.monoDigit(11.5)
        badgeText.textColor = DesignTokens.label2
        badgeText.setContentHuggingPriority(.required, for: .horizontal)
        badgeText.setContentCompressionResistancePriority(.required, for: .horizontal)
        badgeText.translatesAutoresizingMaskIntoConstraints = false
        badge.addSubview(badgeText)
        countBadgeView = badge
        countLabel = badgeText

        let clear = SpotlightIconButton(
            symbol: "xmark.circle.fill",
            pointSize: 14,
            tooltip: "清空搜索"
        ) { [weak self] in
            self?.clearSearchTapped()
        }
        clear.isHidden = true
        clear.translatesAutoresizingMaskIntoConstraints = false
        clearButton = clear

        let batchModeBtn = SpotlightBatchModeButton { [weak self] in
            self?.toggleBatchSelectMode()
        }
        batchModeBtn.translatesAutoresizingMaskIntoConstraints = false
        batchModeBtn.setContentHuggingPriority(.required, for: .horizontal)
        batchModeBtn.setContentCompressionResistancePriority(.required, for: .horizontal)
        batchModeButton = batchModeBtn

        let closeBtn = SpotlightIconButton(
            symbol: "xmark",
            pointSize: 12,
            tooltip: "关闭 (Esc)"
        ) { [weak self] in
            self?.dismiss()
        }
        closeBtn.translatesAutoresizingMaskIntoConstraints = false
        closeButton = closeBtn

        let trailingStack = NSStackView(views: [clear, badge, batchModeBtn, closeBtn])
        trailingStack.orientation = .horizontal
        trailingStack.alignment = .centerY
        trailingStack.spacing = 6
        trailingStack.translatesAutoresizingMaskIntoConstraints = false
        trailingStack.setContentHuggingPriority(.required, for: .horizontal)
        trailingStack.setContentCompressionResistancePriority(.required, for: .horizontal)
        searchBar.addSubview(trailingStack)

        let topDivider = SpotlightHairlineView()
        topDivider.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(topDivider)

        // 1.5) 搜索栏与网格之间的横向胶囊过滤条（全部 / ★ 星标 (N) / 高频来源 App）
        let chips = SpotlightFilterBarView()
        chips.onSelect = { [weak self] kind in
            self?.handleFilterChipTap(kind)
        }
        chips.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(chips)
        filterBar = chips

        // 2) 中央 3 列滚动网格区
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = false
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        scroll.borderType = .noBorder
        scroll.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(scroll)
        scrollView = scroll

        let doc = SpotlightFlippedView(frame: NSRect(x: 0, y: 0, width: Spec.panelWidth, height: 300))
        scroll.documentView = doc
        gridDocumentView = doc

        let textSplit = TextClipboardSplitView()
        textSplit.isHidden = true
        textSplit.onSelectIndex = { [weak self] idx in
            self?.selectTextRow(at: idx, ensureVisible: false)
            self?.focusSearchFieldKeepingCursor()
        }
        textSplit.onActivateIndex = { [weak self] idx in
            self?.selectTextRow(at: idx, ensureVisible: false)
            self?.executeCopyTextSelection()
        }
        textSplit.onCopyWithMode = { [weak self] idx, directPaste in
            self?.executeCopyText(at: idx, forceDirectPaste: directPaste)
        }
        textSplit.onToggleStar = { [weak self] idx in
            self?.toggleStarText(at: idx)
        }
        textSplit.onDelete = { [weak self] idx in
            self?.deleteText(at: idx)
        }
        textSplit.onOpenURL = { [weak self] url in
            self?.executeOpenTextURL(url)
        }
        textSplit.onCopyCustomText = { [weak self] text, toast in
            self?.callbacks?.textCallbacks?.onCopyFormattedText?(text, toast)
        }
        textSplit.onContextMenuStateChanged = { [weak self] isOpen in
            self?.isContextMenuOpen = isOpen
        }
        textSplit.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(textSplit)
        textSplitView = textSplit

        let empty = SpotlightEmptyStateView()
        empty.isHidden = true
        empty.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(empty)
        emptyStateView = empty

        // 3) 底部快捷键提示条 + 鼠标快捷操作按钮
        let bottomDivider = SpotlightHairlineView()
        bottomDivider.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(bottomDivider)

        let footer = NSView()
        footer.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(footer)
        footerView = footer

        let reopenBtn = SpotlightActionButton(title: "重编", symbol: "pencil.and.outline") { [weak self] in
            self?.executeReopenEdit()
        }
        let pinBtn = SpotlightActionButton(title: "贴图", symbol: "pin") { [weak self] in
            self?.executeSecondaryFooterAction()
        }
        let copyTextBtn = SpotlightActionButton(title: "复制文字", symbol: "text.viewfinder") { [weak self] in
            self?.executeTertiaryFooterAction()
        }
        footerReopenButton = reopenBtn
        footerPinButton = pinBtn
        footerCopyTextButton = copyTextBtn

        // 「清理」：克制入口，点开原生 NSMenu 手动清理（不关面板，走 isContextMenuOpen 免失焦关闭）
        let cleanBtn = SpotlightActionButton(title: "清理", symbol: "trash", isDestructive: true) { [weak self] in
            self?.presentCleanupMenu()
        }
        footerCleanButton = cleanBtn

        // 动作按钮与清理之间用一根 16pt 竖发丝线分区（清理不是高频主路径，不做视觉抢眼）
        let actionDivider = NSView()
        actionDivider.wantsLayer = true
        actionDivider.layer?.backgroundColor = DesignTokens.hair.cgColor
        actionDivider.translatesAutoresizingMaskIntoConstraints = false
        actionDivider.widthAnchor.constraint(equalToConstant: 0.5).isActive = true
        actionDivider.heightAnchor.constraint(equalToConstant: 14).isActive = true
        footerActionDivider = actionDivider

        let actionsStack = NSStackView(views: [reopenBtn, pinBtn, copyTextBtn, actionDivider, cleanBtn])
        actionsStack.orientation = .horizontal
        actionsStack.alignment = .centerY
        actionsStack.spacing = 4
        actionsStack.translatesAutoresizingMaskIntoConstraints = false
        footer.addSubview(actionsStack)
        self.actionsStack = actionsStack

        let batchFooter = NSView()
        batchFooter.isHidden = true
        batchFooter.translatesAutoresizingMaskIntoConstraints = false
        footer.addSubview(batchFooter)
        batchFooterView = batchFooter

        let statusLabel = NSTextField(labelWithString: "")
        statusLabel.font = NSFont.systemFont(ofSize: 11.5, weight: .medium)
        statusLabel.textColor = DesignTokens.label2
        statusLabel.lineBreakMode = .byTruncatingTail
        statusLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        statusLabel.translatesAutoresizingMaskIntoConstraints = false
        batchStatusLabel = statusLabel

        let selectAllBtn = SpotlightActionButton(title: "全选", symbol: "checkmark.circle") { [weak self] in
            self?.toggleSelectAllVisible()
        }
        batchSelectAllButton = selectAllBtn

        let clearCheckedBtn = SpotlightActionButton(title: "清空", symbol: "xmark.circle") { [weak self] in
            self?.clearCheckedRecords()
        }
        batchClearButton = clearCheckedBtn

        let batchLeftStack = NSStackView(views: [statusLabel, selectAllBtn, clearCheckedBtn])
        batchLeftStack.orientation = .horizontal
        batchLeftStack.alignment = .centerY
        batchLeftStack.spacing = 6
        batchLeftStack.translatesAutoresizingMaskIntoConstraints = false
        batchFooter.addSubview(batchLeftStack)

        let dragBtn = SpotlightBatchDragButton()
        dragBtn.onBeginDrag = { [weak self] event, sourceView in
            self?.beginBatchDragOut(from: sourceView, event: event)
        }
        dragBtn.onClickWithoutDrag = { count in
            CaptureToast.show(message: "按住并拖向目标窗口，即可一次发送 \(count) 项")
        }
        dragBtn.translatesAutoresizingMaskIntoConstraints = false
        batchDragButton = dragBtn

        let deleteCheckedBtn = SpotlightActionButton(title: "删除", symbol: "trash", isDestructive: true) { [weak self] in
            self?.executeDeleteCheckedRecords()
        }
        batchDeleteButton = deleteCheckedBtn

        let doneBtn = SpotlightActionButton(title: "完成", symbol: "checkmark") { [weak self] in
            self?.exitBatchSelectMode()
            self?.focusSearchFieldKeepingCursor()
        }
        batchDoneButton = doneBtn

        let batchRightStack = NSStackView(views: [dragBtn, deleteCheckedBtn, doneBtn])
        batchRightStack.orientation = .horizontal
        batchRightStack.alignment = .centerY
        batchRightStack.spacing = 6
        batchRightStack.setContentHuggingPriority(.required, for: .horizontal)
        batchRightStack.setContentCompressionResistancePriority(.required, for: .horizontal)
        batchRightStack.translatesAutoresizingMaskIntoConstraints = false
        batchFooter.addSubview(batchRightStack)

        rebuildHintsIfNeeded(mode: .empty, force: true)

        let toSegment = searchIcon.leadingAnchor.constraint(equalTo: segment.trailingAnchor, constant: 12)
        let toBar = searchIcon.leadingAnchor.constraint(equalTo: searchBar.leadingAnchor, constant: 16)
        searchIconLeadingToSegment = toSegment
        searchIconLeadingToBar = toBar
        toSegment.isActive = true

        NSLayoutConstraint.activate([
            searchBar.topAnchor.constraint(equalTo: container.topAnchor),
            searchBar.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            searchBar.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            searchBar.heightAnchor.constraint(equalToConstant: Spec.searchBarHeight),

            segment.leadingAnchor.constraint(equalTo: searchBar.leadingAnchor, constant: 14),
            segment.centerYAnchor.constraint(equalTo: searchBar.centerYAnchor),
            segment.heightAnchor.constraint(equalToConstant: 28),

            searchIcon.centerYAnchor.constraint(equalTo: searchBar.centerYAnchor),
            searchIcon.widthAnchor.constraint(equalToConstant: 18),
            searchIcon.heightAnchor.constraint(equalToConstant: 18),

            field.leadingAnchor.constraint(equalTo: searchIcon.trailingAnchor, constant: 10),
            field.centerYAnchor.constraint(equalTo: searchBar.centerYAnchor),
            field.heightAnchor.constraint(equalToConstant: 26),
            field.trailingAnchor.constraint(equalTo: trailingStack.leadingAnchor, constant: -10),

            badgeText.leadingAnchor.constraint(equalTo: badge.leadingAnchor, constant: 8),
            badgeText.trailingAnchor.constraint(equalTo: badge.trailingAnchor, constant: -8),
            badgeText.topAnchor.constraint(equalTo: badge.topAnchor, constant: 3),
            badgeText.bottomAnchor.constraint(equalTo: badge.bottomAnchor, constant: -3),

            clear.widthAnchor.constraint(equalToConstant: 24),
            clear.heightAnchor.constraint(equalToConstant: 24),

            batchModeBtn.heightAnchor.constraint(equalToConstant: 24),

            closeBtn.widthAnchor.constraint(equalToConstant: 24),
            closeBtn.heightAnchor.constraint(equalToConstant: 24),

            trailingStack.trailingAnchor.constraint(equalTo: searchBar.trailingAnchor, constant: -14),
            trailingStack.centerYAnchor.constraint(equalTo: searchBar.centerYAnchor),

            topDivider.topAnchor.constraint(equalTo: chips.bottomAnchor),
            topDivider.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 14),
            topDivider.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -14),
            topDivider.heightAnchor.constraint(equalToConstant: 0.5),

            chips.topAnchor.constraint(equalTo: searchBar.bottomAnchor),
            chips.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            chips.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            chips.heightAnchor.constraint(equalToConstant: Spec.filterBarHeight),

            scroll.topAnchor.constraint(equalTo: topDivider.bottomAnchor),
            scroll.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: bottomDivider.topAnchor),

            textSplit.topAnchor.constraint(equalTo: topDivider.bottomAnchor),
            textSplit.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            textSplit.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            textSplit.bottomAnchor.constraint(equalTo: bottomDivider.topAnchor),

            empty.centerXAnchor.constraint(equalTo: scroll.centerXAnchor),
            empty.centerYAnchor.constraint(equalTo: scroll.centerYAnchor),
            empty.widthAnchor.constraint(lessThanOrEqualTo: scroll.widthAnchor, constant: -48),

            bottomDivider.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 14),
            bottomDivider.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -14),
            bottomDivider.heightAnchor.constraint(equalToConstant: 0.5),
            bottomDivider.bottomAnchor.constraint(equalTo: footer.topAnchor),

            footer.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            footer.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            footer.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            footer.heightAnchor.constraint(equalToConstant: Spec.footerHeight),

            actionsStack.trailingAnchor.constraint(equalTo: footer.trailingAnchor, constant: -14),
            actionsStack.centerYAnchor.constraint(equalTo: footer.centerYAnchor),

            batchFooter.leadingAnchor.constraint(equalTo: footer.leadingAnchor),
            batchFooter.trailingAnchor.constraint(equalTo: footer.trailingAnchor),
            batchFooter.topAnchor.constraint(equalTo: footer.topAnchor),
            batchFooter.bottomAnchor.constraint(equalTo: footer.bottomAnchor),

            batchLeftStack.leadingAnchor.constraint(equalTo: batchFooter.leadingAnchor, constant: 16),
            batchLeftStack.centerYAnchor.constraint(equalTo: batchFooter.centerYAnchor),
            batchLeftStack.trailingAnchor.constraint(lessThanOrEqualTo: batchRightStack.leadingAnchor, constant: -12),

            batchRightStack.trailingAnchor.constraint(equalTo: batchFooter.trailingAnchor, constant: -14),
            batchRightStack.centerYAnchor.constraint(equalTo: batchFooter.centerYAnchor),
        ])
    }

    private func rebuildHintsIfNeeded(mode: FooterHintMode, force: Bool = false) {
        guard force || currentHintMode != mode else { return }
        currentHintMode = mode
        rebuildHintsStack(for: mode)
    }

    private func rebuildHintsStack(for mode: FooterHintMode) {
        guard let footerView, let actionsStack else { return }
        hintsStack?.removeFromSuperview()
        let stack = buildHintsStack(for: mode)
        stack.isHidden = isBatchFooterVisible
        stack.translatesAutoresizingMaskIntoConstraints = false
        footerView.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: footerView.leadingAnchor, constant: 16),
            stack.centerYAnchor.constraint(equalTo: footerView.centerYAnchor),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: actionsStack.leadingAnchor, constant: -16),
        ])
        hintsStack = stack
    }

    private func buildHintsStack(for mode: FooterHintMode) -> NSStackView {
        let settings = AppCoordinatorShared.coordinator?.settings ?? AppSettings.defaultSettings
        let items: [(String, String)]
        switch mode {
        case .empty:
            items = [
                ("Esc", "关闭"),
            ]
        case .recording:
            items = [
                (HotkeySpec.compactDisplay(settings.spotlightHotkey(for: "copyImage")), "打开预览"),
                (HotkeySpec.compactDisplay(settings.spotlightHotkey(for: "copyOCR")), "复制文件"),
                (HotkeySpec.compactDisplay(spotlightHotkeyCombo(for: "delete", settings: settings)), "删除"),
                ("Esc", "关闭"),
            ]
        case .image:
            items = [
                (HotkeySpec.compactDisplay(settings.spotlightHotkey(for: "copyImage")), "复制原图"),
                (HotkeySpec.compactDisplay(settings.spotlightHotkey(for: "reopenEdit")), "重编"),
                (HotkeySpec.compactDisplay(spotlightHotkeyCombo(for: "toggleStar", settings: settings)), "星标"),
                (HotkeySpec.compactDisplay(spotlightHotkeyCombo(for: "delete", settings: settings)), "删除"),
                ("Esc", "关闭"),
            ]
        case .text(let directPaste):
            items = [
                ("↵", directPaste ? "粘贴" : "复制"),
                ("Tab", "切视觉"),
                ("⌘1-9", "快选"),
                ("⌘S", "星标"),
                ("⌘⌫", "删除"),
                ("Esc", "关闭"),
            ]
        case .textEmpty:
            items = [
                ("Tab", "切视觉"),
                ("Esc", "关闭"),
            ]
        }
        var views: [NSView] = []
        for (idx, item) in items.enumerated() {
            let cap = SpotlightKbdCapsule(text: item.0)
            let text = NSTextField(labelWithString: item.1)
            text.font = DesignTokens.Font.note
            text.textColor = DesignTokens.label2
            text.maximumNumberOfLines = 1
            text.lineBreakMode = .byTruncatingTail
            let pair = NSStackView(views: [cap, text])
            pair.orientation = .horizontal
            pair.alignment = .centerY
            pair.spacing = 4
            views.append(pair)

            if idx < items.count - 1 {
                let dot = NSTextField(labelWithString: "·")
                dot.font = DesignTokens.Font.note
                dot.textColor = DesignTokens.label3
                views.append(dot)
            }
        }
        let stack = NSStackView(views: views)
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 6
        return stack
    }

    private func updateShadowPaths(for cardSize: NSSize) {
        panel?.contentView?.layoutSubtreeIfNeeded()
        outerShadowView?.refreshGeometry()
    }

    // MARK: - 屏幕定位与尺寸

    private func computePanelFrame() -> NSRect {
        let screen = DisplayRegistry.screenAtMouse()
        guard let visible = screen?.visibleFrame else {
            let m = Spec.shadowMargin
            return NSRect(x: 200, y: 200, width: Spec.panelWidth + m * 2, height: Spec.panelHeight + m * 2)
        }

        let cardW = min(Spec.panelWidth, max(540, visible.width - 32))
        let cardH = min(Spec.panelHeight, max(360, visible.height - 32))
        updateShadowPaths(for: NSSize(width: cardW, height: cardH))

        let m = Spec.shadowMargin
        let totalW = cardW + m * 2
        let totalH = cardH + m * 2

        let cardOrigin = DisplayRegistry.centerOrigin(for: NSSize(width: cardW, height: cardH), on: screen)

        return NSRect(
            x: cardOrigin.x - m,
            y: cardOrigin.y - m,
            width: totalW,
            height: totalH
        )
    }

    // MARK: - 搜索与无闪烁网格刷新

    private var selectedMatch: HistorySearchMatch? {
        guard let idx = selectedIndex, matches.indices.contains(idx) else { return nil }
        return matches[idx]
    }

    private var selectedTextMatch: TextClipboardSearchMatch? {
        guard let idx = selectedTextIndex, textMatches.indices.contains(idx) else { return nil }
        return textMatches[idx]
    }

    /// 胶囊栏或搜索框 `@` 语法带来的额外筛选是否生效
    private var hasActiveVisualFilter: Bool {
        starredChipActive || recordingsChipActive || activeSourceApp != nil
    }

    private var hasActiveTextFilter: Bool {
        textStarredChipActive || textActiveKind != nil || textActiveSourceApp != nil
    }

    private var hasActiveStructuredFilter: Bool {
        activeTab == .visual ? hasActiveVisualFilter : hasActiveTextFilter
    }

    private func updateSearchPlaceholder() {
        guard let searchField else { return }
        let placeholderText = activeTab == .visual
            ? "搜索历史截图文字、应用名或时间…"
            : "搜索剪贴文本、链接、代码、OCR 或应用…"
        searchField.placeholderAttributedString = NSAttributedString(
            string: placeholderText,
            attributes: [
                .font: NSFont.systemFont(ofSize: 16, weight: .regular),
                .foregroundColor: DesignTokens.hudForeground(0.50),
            ]
        )
    }

    private func computeVisualMatches(query: String) -> [HistorySearchMatch] {
        let criteria = HistoryFilterCriteria(
            query: query,
            starredOnly: starredChipActive,
            sourceApp: activeSourceApp,
            recordingsOnly: recordingsChipActive
        )
        return callbacks?.onSearch?(criteria) ?? HistorySearch.filter(allRecords, criteria: criteria)
    }

    private func computeTextMatches(query: String) -> [TextClipboardSearchMatch] {
        let criteria = TextClipboardFilterCriteria(
            query: query,
            starredOnly: textStarredChipActive,
            kind: textActiveKind,
            sourceApp: textActiveSourceApp
        )
        return callbacks?.textCallbacks?.onSearch?(criteria)
            ?? TextClipboardSearch.filter(allTextRecords, criteria: criteria)
    }

    private func refreshInactiveTextSelection(query: String, preferredTextID: String?) {
        textMatches = computeTextMatches(query: query)
        if textMatches.isEmpty {
            selectedTextIndex = nil
        } else if let preferredTextID,
                  let found = textMatches.firstIndex(where: { $0.record.id == preferredTextID }) {
            selectedTextIndex = found
        } else {
            selectedTextIndex = 0
        }
    }

    private func refreshInactiveVisualSelection(query: String, preferredVisualID: String?) {
        matches = computeVisualMatches(query: query)
        if matches.isEmpty {
            selectedIndex = nil
        } else if let preferredVisualID,
                  let found = matches.firstIndex(where: { $0.record.id == preferredVisualID }) {
            selectedIndex = found
        } else {
            selectedIndex = 0
        }
    }

    /// 星标快捷键（设置里尚未注册 toggleStar 时回落到产品约定的 ⌘S）
    private func spotlightHotkeyCombo(for actionKey: String, settings: AppSettings) -> String {
        let combo = settings.spotlightHotkey(for: actionKey)
        if actionKey == "toggleStar", combo.isEmpty { return Spec.toggleStarFallbackCombo }
        if actionKey == "delete", combo.isEmpty { return Spec.deleteFallbackCombo }
        return combo
    }

    private func applySearch(query: String, preferredRecordID: String?, preserveScroll: Bool) {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)

        switch activeTab {
        case .visual:
            matches = computeVisualMatches(query: query)
            if !trimmed.isEmpty {
                let crossTextHits = computeTextMatches(query: query).count
                lastCrossTabVisualHitCount = 0
                modeSegment.setCrossTabHitCounts(visual: nil, text: crossTextHits)
            } else {
                lastCrossTabVisualHitCount = 0
                modeSegment.setCrossTabHitCounts(visual: nil, text: nil)
            }

            clearButton.isHidden = trimmed.isEmpty && !hasActiveVisualFilter
            batchModeButton.isHidden = false
            textSplitView.isHidden = true
            scrollView.isHidden = false

            if trimmed.isEmpty && !hasActiveVisualFilter {
                countLabel.stringValue = "\(allRecords.count) 条"
            } else {
                countLabel.stringValue = "\(matches.count) / \(allRecords.count)"
            }

            if matches.isEmpty {
                selectedIndex = nil
            } else if let preferredRecordID,
                      let found = matches.firstIndex(where: { $0.record.id == preferredRecordID }) {
                selectedIndex = found
            } else {
                selectedIndex = 0
            }

            layoutGrid(preserveScroll: preserveScroll)
            updateBatchSelectionUI()
            rebuildFilterChips()
            startThumbnailLoad(for: matches.map(\.record), epoch: presentationEpoch)

        case .text:
            thumbnailLoadTask?.cancel()
            thumbnailLoadTask = nil

            textMatches = computeTextMatches(query: query)
            if !trimmed.isEmpty {
                let crossVisualHits = computeVisualMatches(query: query).count
                lastCrossTabVisualHitCount = crossVisualHits
                modeSegment.setCrossTabHitCounts(visual: crossVisualHits, text: nil)
            } else {
                lastCrossTabVisualHitCount = 0
                modeSegment.setCrossTabHitCounts(visual: nil, text: nil)
            }

            clearButton.isHidden = trimmed.isEmpty && !hasActiveTextFilter
            batchModeButton.isHidden = true
            scrollView.isHidden = true

            if trimmed.isEmpty && !hasActiveTextFilter {
                countLabel.stringValue = "\(allTextRecords.count) 条"
            } else {
                countLabel.stringValue = "\(textMatches.count) / \(allTextRecords.count)"
            }

            if textMatches.isEmpty {
                selectedTextIndex = nil
                textSplitView.isHidden = true
                textSplitView.apply(matches: [], selectedIndex: nil, preserveScroll: false)
                emptyStateView.isHidden = false
                emptyStateView.configureText(
                    isEnabled: callbacks?.textCallbacks?.isTextHistoryEnabled() ?? true,
                    hasAnyRecords: !allTextRecords.isEmpty,
                    query: trimmed,
                    hasActiveFilter: hasActiveTextFilter,
                    crossTabVisualHits: lastCrossTabVisualHitCount
                )
            } else {
                if let preferredRecordID,
                   let found = textMatches.firstIndex(where: { $0.record.id == preferredRecordID }) {
                    selectedTextIndex = found
                } else {
                    selectedTextIndex = 0
                }
                emptyStateView.isHidden = true
                textSplitView.isHidden = false
                textSplitView.canDirectPaste = callbacks?.textCallbacks?.canDirectPaste() ?? false
                textSplitView.apply(
                    matches: textMatches,
                    selectedIndex: selectedTextIndex,
                    preserveScroll: preserveScroll
                )
            }

            updateFooterActionButtons()
            rebuildFilterChips()
        }
    }

    private func layoutGrid(preserveScroll: Bool) {
        let savedScrollOrigin = scrollView.contentView.bounds.origin

        let visibleWidth = max(500, (panel?.frame.width ?? (Spec.panelWidth + Spec.shadowMargin * 2)) - Spec.shadowMargin * 2)
        let cols = Spec.columns
        let availableW = visibleWidth - Spec.gridPaddingH * 2 - Spec.gridGapH * CGFloat(cols - 1)
        let cardW = floor(availableW / CGFloat(cols))
        let cardH = Spec.cardHeight

        let count = matches.count
        let rows = (count + cols - 1) / cols
        let contentHeight = count == 0
            ? max(100, scrollView.contentView.bounds.height)
            : Spec.gridPaddingV * 2 + CGFloat(rows) * cardH + CGFloat(max(0, rows - 1)) * Spec.gridGapV

        gridDocumentView.frame = NSRect(x: 0, y: 0, width: visibleWidth, height: max(contentHeight, scrollView.bounds.height))

        while cardPool.count < count {
            let card = HistoryCardView()
            card.onSelect = { [weak self] idx in
                self?.selectCard(at: idx, ensureVisible: false)
                self?.focusSearchFieldKeepingCursor()
            }
            card.onDoubleClick = { [weak self] idx in
                self?.selectCard(at: idx, ensureVisible: false)
                self?.executeCopyImage()
            }
            card.onRightClick = { [weak self] idx, event, sourceView in
                self?.selectCard(at: idx, ensureVisible: false)
                self?.presentContextMenu(for: idx, event: event, in: sourceView)
            }
            card.onBeginDrag = { [weak self] idx, event, sourceView in
                self?.beginCardDragOut(at: idx, event: event, from: sourceView)
            }
            card.onToggleStar = { [weak self] idx in
                self?.toggleStarFromCard(at: idx)
            }
            card.onToggleCheck = { [weak self] idx in
                self?.toggleCheckFromCard(at: idx)
            }
            card.onCheckGesture = { [weak self] idx, flags in
                self?.handleCardCheckGesture(at: idx, modifiers: flags)
            }
            gridDocumentView.addSubview(card)
            cardPool.append(card)
        }

        var orderMap: [String: Int] = [:]
        orderMap.reserveCapacity(checkedRecordOrder.count)
        for (orderIndex, id) in checkedRecordOrder.enumerated() {
            orderMap[id] = orderIndex + 1
        }

        for index in 0..<cardPool.count {
            let card = cardPool[index]
            if index < count {
                let row = index / cols
                let col = index % cols
                let x = Spec.gridPaddingH + CGFloat(col) * (cardW + Spec.gridGapH)
                let y = Spec.gridPaddingV + CGFloat(row) * (cardH + Spec.gridGapV)
                card.frame = NSRect(x: x, y: y, width: cardW, height: cardH)
                card.isHidden = false

                let match = matches[index]
                let thumb = cachedThumbnailImage(for: match.record)
                let metaText = Self.formatMetaLine(for: match.record)
                let showAllCheckboxes = isBatchSelectMode || !checkedRecordOrder.isEmpty
                card.configure(
                    index: index,
                    match: match,
                    metaText: metaText,
                    thumbnail: thumb,
                    isSelected: index == selectedIndex,
                    checkOrder: orderMap[match.record.id],
                    isBatchModeActive: isBatchSelectMode,
                    showCheckboxes: showAllCheckboxes
                )
            } else {
                card.isHidden = true
            }
        }

        if count == 0 {
            emptyStateView.isHidden = false
            emptyStateView.configure(
                hasAnyRecords: !allRecords.isEmpty,
                query: searchField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines),
                hasActiveFilter: hasActiveStructuredFilter
            )
        } else {
            emptyStateView.isHidden = true
        }

        if preserveScroll {
            let maxY = max(0, gridDocumentView.frame.height - scrollView.contentView.bounds.height)
            let clampedOrigin = NSPoint(x: 0, y: min(savedScrollOrigin.y, maxY))
            scrollView.contentView.scroll(to: clampedOrigin)
            scrollView.reflectScrolledClipView(scrollView.contentView)
        } else {
            scrollView.contentView.scroll(to: .zero)
            scrollView.reflectScrolledClipView(scrollView.contentView)
        }
    }

    /// 同步阶段取缩略图：本地缓存 → 注入的纯内存查询；绝不在主线程解码磁盘 PNG
    private func cachedThumbnailImage(for record: HistoryRecord) -> NSImage? {
        if let cached = thumbnailCache[record.id] {
            return cached
        }
        guard let loaded = callbacks?.cachedThumbnail(record, Spec.thumbMaxSide) else {
            return nil
        }
        thumbnailCache[record.id] = loaded
        return loaded
    }

    /// 异步补图：首屏前 9 条优先，其余后排；最多 4 个并发解码，拿一张刷一张
    private func startThumbnailLoad(for records: [HistoryRecord], epoch: Int) {
        thumbnailLoadTask?.cancel()
        thumbnailLoadTask = nil
        guard callbacks != nil else { return }

        var ordered: [HistoryRecord] = []
        ordered.reserveCapacity(records.count)
        var seen = Set<String>()
        for record in records where !seen.contains(record.id) {
            seen.insert(record.id)
            guard thumbnailCache[record.id] == nil else { continue }
            ordered.append(record)
        }
        guard !ordered.isEmpty else { return }

        let headCount = min(9, ordered.count)
        let planned = Array(ordered[0..<headCount]) + Array(ordered[headCount...])

        thumbnailLoadTask = Task { [weak self] in
            await withTaskGroup(of: Void.self) { group in
                let maxConcurrent = 4
                var nextIndex = 0
                while nextIndex < planned.count, nextIndex < maxConcurrent {
                    let record = planned[nextIndex]
                    nextIndex += 1
                    group.addTask { [weak self] in
                        await self?.loadAndApplyThumbnail(record, epoch: epoch)
                    }
                }
                while nextIndex < planned.count {
                    guard !Task.isCancelled else {
                        group.cancelAll()
                        return
                    }
                    _ = await group.next()
                    let record = planned[nextIndex]
                    nextIndex += 1
                    group.addTask { [weak self] in
                        await self?.loadAndApplyThumbnail(record, epoch: epoch)
                    }
                }
                await group.waitForAll()
            }
        }
    }

    /// 单个缩略图加载单元：取图与落图都在 MainActor，NSImage 不跨 actor
    private func loadAndApplyThumbnail(_ record: HistoryRecord, epoch: Int) async {
        guard let callbacks, !Task.isCancelled else { return }
        guard let image = await callbacks.loadThumbnailAsync(record, Spec.thumbMaxSide) else { return }
        guard !Task.isCancelled else { return }
        applyLoadedThumbnail(image, recordID: record.id, epoch: epoch)
    }

    /// 补图落地：epoch / 可见性双重校验后写本地缓存并只刷仍展示同一记录的卡片
    private func applyLoadedThumbnail(_ image: NSImage, recordID: String, epoch: Int) {
        guard isVisible, presentationEpoch == epoch else { return }
        thumbnailCache[recordID] = image
        guard let index = matches.firstIndex(where: { $0.record.id == recordID }),
              cardPool.indices.contains(index),
              !cardPool[index].isHidden else { return }
        cardPool[index].updateThumbnail(image, forRecordID: recordID)
    }

    private func selectCard(at newIndex: Int, ensureVisible: Bool) {
        guard matches.indices.contains(newIndex) else { return }
        let oldIndex = selectedIndex
        selectedIndex = newIndex

        if let oldIndex, cardPool.indices.contains(oldIndex), !cardPool[oldIndex].isHidden {
            cardPool[oldIndex].setSelected(false)
        }
        if cardPool.indices.contains(newIndex), !cardPool[newIndex].isHidden {
            cardPool[newIndex].setSelected(true)
            if ensureVisible {
                scrollCardToVisible(at: newIndex)
            }
        }
        updateFooterActionButtons()
    }

    private func scrollCardToVisible(at index: Int) {
        guard cardPool.indices.contains(index), !cardPool[index].isHidden else { return }
        let cardFrame = cardPool[index].frame.insetBy(dx: 0, dy: -8)
        let clipBounds = scrollView.contentView.bounds
        var targetOrigin = clipBounds.origin

        if cardFrame.minY < clipBounds.minY {
            targetOrigin.y = max(0, cardFrame.minY)
        } else if cardFrame.maxY > clipBounds.maxY {
            let maxOriginY = max(0, gridDocumentView.frame.height - clipBounds.height)
            targetOrigin.y = min(maxOriginY, cardFrame.maxY - clipBounds.height)
        } else {
            return
        }

        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.14
            ctx.timingFunction = DesignTokens.Motion.easeOutStrong
            scrollView.contentView.animator().setBoundsOrigin(targetOrigin)
        }
        scrollView.reflectScrolledClipView(scrollView.contentView)
    }

    private var isBatchFooterVisible: Bool {
        activeTab == .visual && (isBatchSelectMode || !checkedRecordOrder.isEmpty)
    }

    private func updateFooterActionButtons() {
        let showBatch = isBatchFooterVisible
        batchFooterView.isHidden = !showBatch
        hintsStack?.isHidden = showBatch
        actionsStack.isHidden = showBatch

        if showBatch {
            let checkedCount = checkedRecordOrder.count
            let checkedSet = Set(checkedRecordOrder)
            let allVisibleChecked = !matches.isEmpty && matches.allSatisfy { checkedSet.contains($0.record.id) }

            batchStatusLabel.stringValue = checkedCount > 0
                ? "已选 \(checkedCount) 项"
                : "点击卡片勾选，按住右侧按钮即可批量拖出"

            batchSelectAllButton.update(
                title: allVisibleChecked ? "取消全选" : "全选",
                symbol: allVisibleChecked ? "checkmark.circle.fill" : "checkmark.circle"
            )
            batchSelectAllButton.isEnabled = !matches.isEmpty
            batchSelectAllButton.toolTip = allVisibleChecked ? "取消全选当前列表 (⌘A)" : "全选当前列表 (⌘A)"

            batchClearButton.isHidden = checkedCount == 0
            batchDeleteButton.isHidden = checkedCount == 0
            batchDragButton.update(count: checkedCount)
            batchDoneButton.toolTip = "退出多选并清空勾选 (Esc)"
            return
        }

        if activeTab == .text {
            footerReopenButton.isHidden = true
            if let selectedText = selectedTextMatch?.record {
                let isStarred = selectedText.isStarred
                footerPinButton.update(
                    title: isStarred ? "取消星标" : "星标",
                    symbol: isStarred ? "star.fill" : "star"
                )
                footerPinButton.isHidden = false
                footerPinButton.isEnabled = true
                footerPinButton.toolTip = isStarred ? "取消星标 (⌘S)" : "星标置顶 (⌘S)"

                let canDirect = callbacks?.textCallbacks?.canDirectPaste() ?? false
                let prefersDirect = callbacks?.textCallbacks?.prefersDirectPaste() ?? false
                let directPaste = canDirect && prefersDirect
                footerCopyTextButton.update(
                    title: directPaste ? "粘贴" : "复制",
                    symbol: "doc.on.doc"
                )
                footerCopyTextButton.isHidden = false
                footerCopyTextButton.isEnabled = true
                footerCopyTextButton.toolTip = directPaste ? "直接粘贴到原窗口 (↵)" : "复制文本 (↵)"

                footerActionDivider.isHidden = false
                rebuildHintsIfNeeded(mode: .text(directPaste: directPaste))
            } else {
                footerPinButton.isHidden = true
                footerCopyTextButton.isHidden = true
                footerActionDivider.isHidden = true
                rebuildHintsIfNeeded(mode: .textEmpty)
            }

            footerCleanButton?.isEnabled = !allTextRecords.isEmpty
            footerCleanButton?.toolTip = "清理文本历史"
            return
        }

        let settings = AppCoordinatorShared.coordinator?.settings ?? AppSettings.defaultSettings
        let selectedRecord = selectedMatch?.record

        if let selectedRecord, selectedRecord.isMediaRecording {
            footerReopenButton.update(title: "打开", symbol: "play.circle")
            footerReopenButton.isHidden = false
            footerReopenButton.isEnabled = true
            footerReopenButton.toolTip = "打开预览 / 裁剪 (\(HotkeySpec.compactDisplay(settings.spotlightHotkey(for: "copyImage"))))"

            footerPinButton.update(title: "复制文件", symbol: "doc.on.doc")
            footerPinButton.isHidden = false
            footerPinButton.isEnabled = true
            footerPinButton.toolTip = "复制文件 (\(HotkeySpec.compactDisplay(settings.spotlightHotkey(for: "copyOCR"))))"

            footerCopyTextButton.update(title: "访达", symbol: "folder")
            footerCopyTextButton.isHidden = false
            footerCopyTextButton.isEnabled = true
            footerCopyTextButton.toolTip = "在访达中显示"

            footerActionDivider.isHidden = false
            rebuildHintsIfNeeded(mode: .recording)
        } else if let selectedRecord {
            footerReopenButton.update(title: "重编", symbol: "pencil.and.outline")
            footerReopenButton.isHidden = false
            footerReopenButton.isEnabled = true
            footerReopenButton.toolTip = "重新编辑 (\(HotkeySpec.compactDisplay(settings.spotlightHotkey(for: "reopenEdit"))))"

            footerPinButton.update(title: "贴图", symbol: "pin")
            footerPinButton.isHidden = false
            footerPinButton.isEnabled = true
            footerPinButton.toolTip = "贴图到桌面 (\(HotkeySpec.compactDisplay(settings.spotlightHotkey(for: "pin"))))"

            let hasOCR = !selectedRecord.ocrText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            footerCopyTextButton.update(title: "复制文字", symbol: "text.viewfinder")
            footerCopyTextButton.isHidden = !hasOCR
            footerCopyTextButton.isEnabled = hasOCR
            footerCopyTextButton.toolTip = hasOCR
                ? "复制识别文字 (\(HotkeySpec.compactDisplay(settings.spotlightHotkey(for: "copyOCR"))))"
                : nil

            footerActionDivider.isHidden = false
            rebuildHintsIfNeeded(mode: .image)
        } else {
            footerReopenButton.isHidden = true
            footerPinButton.isHidden = true
            footerCopyTextButton.isHidden = true
            footerActionDivider.isHidden = true
            rebuildHintsIfNeeded(mode: .empty)
        }

        // 清理：库里有东西才亮（菜单项再按各自计数单独置灰）
        footerCleanButton?.isEnabled = !allRecords.isEmpty
        footerCleanButton?.toolTip = "清理历史记录"
    }

    // MARK: - 动作执行

    private func clearSearchTapped() {
        searchField.stringValue = ""
        // 「清空搜索」同时复位当前模式的胶囊过滤态（否则用户会以为清空无效）
        switch activeTab {
        case .visual:
            activeSourceApp = nil
            starredChipActive = false
            recordingsChipActive = false
        case .text:
            textActiveSourceApp = nil
            textStarredChipActive = false
            textActiveKind = nil
        }
        applySearch(query: "", preferredRecordID: nil, preserveScroll: false)
        focusSearchField()
    }

    // MARK: - 胶囊栏：全部 / ★ 星标 / 录屏或类型 / 高频来源 App

    private func rebuildFilterChips() {
        guard let filterBar else { return }
        switch activeTab {
        case .visual:
            filterBar.apply(visualFilterChipModels())
        case .text:
            filterBar.apply(textFilterChipModels())
        }
    }

    private func visualFilterChipModels() -> [SpotlightFilterChipModel] {
        let starredCount = allRecords.reduce(0) { $0 + ($1.isStarred ? 1 : 0) }
        let recordingsCount = allRecords.reduce(0) { $0 + ($1.isMediaRecording ? 1 : 0) }
        let facets: [HistoryAppFacet] = callbacks?.appFacetsProvider?()
            ?? HistorySearch.appFacets(from: allRecords, limit: Spec.maxAppChips)

        let query = searchField.stringValue
        let typedApps = Self.appTokens(in: query)
        let wantsStar = Self.queryRequestsStar(query)
        let wantsRec = Self.queryRequestsRecordings(query)

        var models: [SpotlightFilterChipModel] = [
            SpotlightFilterChipModel(
                kind: .all,
                title: "全部",
                count: nil,
                isSelected: !hasActiveVisualFilter,
                isHighlighted: false
            ),
            SpotlightFilterChipModel(
                kind: .starred,
                title: "★ 星标",
                count: starredCount,
                isSelected: starredChipActive,
                isHighlighted: wantsStar
            ),
        ]
        if recordingsCount > 0 || recordingsChipActive {
            models.append(
                SpotlightFilterChipModel(
                    kind: .recordings,
                    title: "录屏",
                    count: recordingsCount,
                    isSelected: recordingsChipActive,
                    isHighlighted: wantsRec
                )
            )
        }
        for facet in facets.prefix(Spec.maxAppChips) {
            models.append(
                SpotlightFilterChipModel(
                    kind: .app(facet.appName),
                    title: facet.appName,
                    count: facet.count,
                    isSelected: activeSourceApp?.caseInsensitiveCompare(facet.appName) == .orderedSame,
                    // 输入 `@chr` 时对应胶囊同步高亮，反馈清晰
                    isHighlighted: typedApps.contains {
                        facet.appName.localizedCaseInsensitiveContains($0)
                    }
                )
            )
        }
        return models
    }

    private func textFilterChipModels() -> [SpotlightFilterChipModel] {
        let starredCount = allTextRecords.reduce(0) { $0 + ($1.isStarred ? 1 : 0) }
        let facets: [TextClipboardAppFacet] = callbacks?.textCallbacks?.appFacetsProvider?()
            ?? TextClipboardSearch.appFacets(from: allTextRecords, limit: 4)

        let query = searchField.stringValue
        let typedApps = Self.appTokens(in: query)
        let wantsStar = Self.queryRequestsStar(query)
        let typedKinds = Self.textKindTokens(in: query)

        var models: [SpotlightFilterChipModel] = [
            SpotlightFilterChipModel(
                kind: .all,
                title: "全部",
                count: nil,
                isSelected: !hasActiveTextFilter,
                isHighlighted: false
            ),
            SpotlightFilterChipModel(
                kind: .starred,
                title: "★ 星标",
                count: starredCount,
                isSelected: textStarredChipActive,
                isHighlighted: wantsStar
            ),
        ]

        let displayKinds: [TextClipboardKind] = [.url, .code, .ocr, .color]
        for kind in displayKinds {
            let count = allTextRecords.reduce(0) { $0 + ($1.kind == kind ? 1 : 0) }
            if count > 0 || textActiveKind == kind {
                models.append(
                    SpotlightFilterChipModel(
                        kind: .textKind(kind),
                        title: kind.label,
                        count: count,
                        isSelected: textActiveKind == kind,
                        isHighlighted: typedKinds.contains(kind)
                    )
                )
            }
        }

        for facet in facets.prefix(4) {
            models.append(
                SpotlightFilterChipModel(
                    kind: .app(facet.appName),
                    title: facet.appName,
                    count: facet.count,
                    isSelected: textActiveSourceApp?.caseInsensitiveCompare(facet.appName) == .orderedSame,
                    isHighlighted: typedApps.contains {
                        facet.appName.localizedCaseInsensitiveContains($0)
                    }
                )
            )
        }
        return models
    }

    private func handleFilterChipTap(_ kind: SpotlightFilterChipModel.Kind) {
        switch activeTab {
        case .visual:
            switch kind {
            case .all:
                activeSourceApp = nil
                starredChipActive = false
                recordingsChipActive = false
            case .starred:
                starredChipActive.toggle()
            case .recordings:
                recordingsChipActive.toggle()
            case .textKind:
                break
            case .app(let name):
                if let current = activeSourceApp, current.caseInsensitiveCompare(name) == .orderedSame {
                    activeSourceApp = nil
                } else {
                    activeSourceApp = name
                }
            }
            let preferred = selectedMatch?.record.id
            applySearch(query: searchField.stringValue, preferredRecordID: preferred, preserveScroll: false)
            focusSearchFieldKeepingCursor()
            Log.event(.history, "spotlight.filter.chip", [
                "starred": "\(starredChipActive)",
                "recordings": "\(recordingsChipActive)",
                "app": activeSourceApp ?? "-",
                "hits": "\(matches.count)",
            ])

        case .text:
            switch kind {
            case .all:
                textActiveSourceApp = nil
                textStarredChipActive = false
                textActiveKind = nil
            case .starred:
                textStarredChipActive.toggle()
            case .textKind(let textKind):
                textActiveKind = (textActiveKind == textKind) ? nil : textKind
            case .recordings:
                break
            case .app(let name):
                if let current = textActiveSourceApp, current.caseInsensitiveCompare(name) == .orderedSame {
                    textActiveSourceApp = nil
                } else {
                    textActiveSourceApp = name
                }
            }
            let preferred = selectedTextMatch?.record.id
            applySearch(query: searchField.stringValue, preferredRecordID: preferred, preserveScroll: false)
            focusSearchFieldKeepingCursor()
            Log.event(.history, "spotlight.text.filter.chip", [
                "starred": "\(textStarredChipActive)",
                "kind": textActiveKind?.rawValue ?? "-",
                "app": textActiveSourceApp ?? "-",
                "hits": "\(textMatches.count)",
            ])
        }
    }

    /// 解析查询串里的 `@App` token（仅用于胶囊高亮，过滤真判定在 Core）
    private static func appTokens(in query: String) -> [String] {
        query.split(whereSeparator: \.isWhitespace).compactMap { raw in
            let token = String(raw)
            guard token.hasPrefix("@") else { return nil }
            let name = token.dropFirst().trimmingCharacters(in: .whitespacesAndNewlines)
            let lower = name.lowercased()
            guard !name.isEmpty,
                  lower != "star", name != "星标",
                  lower != "rec", name != "录屏", lower != "video", lower != "gif",
                  lower != "url", name != "链接",
                  lower != "code", name != "代码",
                  lower != "ocr",
                  lower != "color", name != "色值" else { return nil }
            return name
        }
    }

    private static func textKindTokens(in query: String) -> Set<TextClipboardKind> {
        var result: Set<TextClipboardKind> = []
        for raw in query.split(whereSeparator: \.isWhitespace) {
            let token = String(raw)
            guard token.hasPrefix("@") else { continue }
            let name = token.dropFirst().trimmingCharacters(in: .whitespacesAndNewlines)
            let lower = name.lowercased()
            if lower == "url" || name == "链接" {
                result.insert(.url)
            } else if lower == "code" || name == "代码" {
                result.insert(.code)
            } else if lower == "ocr" {
                result.insert(.ocr)
            } else if lower == "color" || name == "色值" {
                result.insert(.color)
            }
        }
        return result
    }

    private static func queryRequestsStar(_ query: String) -> Bool {
        query.split(whereSeparator: \.isWhitespace).contains { raw in
            let token = String(raw)
            guard token.hasPrefix("@") else { return false }
            let name = token.dropFirst().trimmingCharacters(in: .whitespacesAndNewlines)
            return name.lowercased() == "star" || name == "星标"
        }
    }

    private static func queryRequestsRecordings(_ query: String) -> Bool {
        query.split(whereSeparator: \.isWhitespace).contains { raw in
            let token = String(raw)
            guard token.hasPrefix("@") else { return false }
            let name = token.dropFirst().trimmingCharacters(in: .whitespacesAndNewlines)
            let lower = name.lowercased()
            return lower == "rec" || name == "录屏" || lower == "video" || lower == "gif"
        }
    }

    // MARK: - 星标置顶

    /// 切换某条记录的星标：先落库回调，再本地同步并重排（星标严格置顶即时生效）
    private func toggleStar(recordID: String) {
        guard let callbacks, let record = allRecords.first(where: { $0.id == recordID }) else { return }
        // 回调返回**新状态**；默认空实现在未接线时返回 false（= 不变），不会误导排序
        let newState = callbacks.onToggleStar(record)
        if let idx = allRecords.firstIndex(where: { $0.id == recordID }) {
            allRecords[idx].isStarred = newState
        }
        Log.event(.history, "spotlight.action.toggleStar", [
            "id": recordID, "starred": "\(newState)",
        ])
        applySearch(
            query: searchField.stringValue,
            preferredRecordID: recordID,
            preserveScroll: true
        )
        focusSearchFieldKeepingCursor()
    }

    private func toggleStarFromCard(at index: Int) {
        guard matches.indices.contains(index) else { return }
        let recordID = matches[index].record.id
        selectCard(at: index, ensureVisible: false)
        toggleStar(recordID: recordID)
    }

    private func executeToggleStarOnSelection() {
        guard let record = selectedMatch?.record else {
            Log.event(.history, "spotlight.action.toggleStar.skip", ["reason": "no-selection"])
            return
        }
        toggleStar(recordID: record.id)
    }

    private func mediaFileExists(for record: HistoryRecord) -> Bool {
        guard let path = record.mediaFilePath else { return false }
        return FileManager.default.fileExists(atPath: path)
    }

    private func handleMissingMediaFile(for record: HistoryRecord) {
        guard let callbacks else {
            CaptureToast.show(message: "原视频文件已移动或删除", status: .warn)
            return
        }
        isContextMenuOpen = true
        let alert = NSAlert()
        alert.messageText = "原视频文件已移动或删除"
        alert.informativeText = record.mediaFilePath ?? record.windowTitle ?? "该条录屏的原文件在磁盘上已不存在，是否从视觉记忆库中移除这条失效记录？"
        alert.alertStyle = .informational
        alert.addButton(withTitle: "移除这条失效记录")
        alert.addButton(withTitle: "保留")
        let response = alert.runModal()
        isContextMenuOpen = false

        if response == .alertFirstButtonReturn {
            if callbacks.onDeleteRecord(record) {
                allRecords.removeAll { $0.id == record.id }
                thumbnailCache.removeValue(forKey: record.id)
                pruneCheckedRecords()
                applySearch(
                    query: searchField.stringValue,
                    preferredRecordID: nil,
                    preserveScroll: true
                )
                focusSearchFieldKeepingCursor()
                CaptureToast.show(message: "已移除失效记录", status: .ok)
                Log.event(.history, "spotlight.media.missing_removed", ["id": record.id])
            }
        } else {
            CaptureToast.show(message: "原视频文件已移动或删除", status: .warn)
            focusSearchFieldKeepingCursor()
        }
    }

    private func executeOpenMedia() {
        guard let record = selectedMatch?.record, let callbacks else { return }
        guard mediaFileExists(for: record) else {
            handleMissingMediaFile(for: record)
            return
        }
        dismissInternal(restoreFocus: false, notifyDismiss: true)
        callbacks.onOpenMedia?(record)
        Log.event(.history, "spotlight.action.openMedia", [
            "id": record.id, "kind": record.mediaKind.rawValue,
        ])
    }

    private func executeCopyMediaFile() {
        guard let record = selectedMatch?.record, let callbacks else { return }
        guard mediaFileExists(for: record) else {
            handleMissingMediaFile(for: record)
            return
        }
        dismissInternal(restoreFocus: true, notifyDismiss: true)
        callbacks.onCopyMediaFile?(record)
        Log.event(.history, "spotlight.action.copyMediaFile", [
            "id": record.id, "kind": record.mediaKind.rawValue,
        ])
    }

    private func executeRevealMediaInFinder() {
        guard let record = selectedMatch?.record, let callbacks else { return }
        guard mediaFileExists(for: record) else {
            handleMissingMediaFile(for: record)
            return
        }
        dismissInternal(restoreFocus: false, notifyDismiss: true)
        callbacks.onRevealMediaInFinder?(record)
        Log.event(.history, "spotlight.action.revealMedia", [
            "id": record.id, "kind": record.mediaKind.rawValue,
        ])
    }

    private func executeCopyImage() {
        guard let record = selectedMatch?.record, let callbacks else { return }
        if record.isMediaRecording {
            executeOpenMedia()
            return
        }
        dismissInternal(restoreFocus: true, notifyDismiss: true)
        callbacks.onCopyImage(record)
        Log.event(.history, "spotlight.action.copyImage", ["id": record.id])
    }

    private func executeSendToAI() {
        guard activeTab == .visual, let callbacks, let onSendToAI = callbacks.onSendToAI else { return }
        let targets: [HistoryRecord]
        if !checkedRecordOrder.isEmpty {
            let byID = Dictionary(uniqueKeysWithValues: allRecords.map { ($0.id, $0) })
            targets = checkedRecordOrder.compactMap { byID[$0] }
        } else if let selected = selectedMatch?.record {
            targets = [selected]
        } else {
            targets = []
        }
        guard !targets.isEmpty else {
            CaptureToast.show(message: "请先选中至少一条截图或录制记录", status: .warn)
            return
        }
        dismissInternal(restoreFocus: false, notifyDismiss: true)
        onSendToAI(targets)
        Log.event(.history, "spotlight.action.sendToAI", ["count": "\(targets.count)"])
    }

    private func executeReopenEdit() {
        guard let record = selectedMatch?.record, let callbacks else { return }
        if record.isMediaRecording {
            executeOpenMedia()
            return
        }
        // 重开编辑会立即激活编辑器窗口，不把焦点归还给旧 App
        dismissInternal(restoreFocus: false, notifyDismiss: true)
        callbacks.onReopenEdit(record)
        Log.event(.history, "spotlight.action.reopenEdit", ["id": record.id])
    }

    private func executePin() {
        guard let record = selectedMatch?.record, let callbacks else { return }
        if record.isMediaRecording {
            CaptureToast.show(message: "录屏暂不支持贴到桌面", status: .warn)
            return
        }
        dismissInternal(restoreFocus: true, notifyDismiss: true)
        callbacks.onPin(record)
        Log.event(.history, "spotlight.action.pin", ["id": record.id])
    }

    private func executeSecondaryFooterAction() {
        if activeTab == .text {
            executeToggleStarOnTextSelection()
            return
        }
        if selectedMatch?.record.isMediaRecording == true {
            executeCopyMediaFile()
        } else {
            executePin()
        }
    }

    private func executeTertiaryFooterAction() {
        if activeTab == .text {
            executeCopyTextSelection()
            return
        }
        if selectedMatch?.record.isMediaRecording == true {
            executeRevealMediaInFinder()
        } else {
            executeCopyOCRText()
        }
    }

    private func executeCopyOCRText() {
        guard let record = selectedMatch?.record, let callbacks else { return }
        if record.isMediaRecording {
            executeCopyMediaFile()
            return
        }
        dismissInternal(restoreFocus: true, notifyDismiss: true)
        callbacks.onCopyOCRText(record)
        Log.event(.history, "spotlight.action.copyOCR", ["id": record.id])
    }

    // MARK: - 单条删除 / 批量清理（手动，不等自动淘汰）

    /// 搜索框里真有选中文本时才把 ⌘⌫ 让给文本编辑，否则一律删当前选中卡片
    ///
    /// 判据两条同时成立才让位：① 焦点在 field editor 上；② 确实有选区（length > 0）。
    /// 只有光标没有选区时，⌘⌫ 仍然删卡片 —— 不会误伤用户已经打好的搜索词。
    private var searchFieldHasSelectedText: Bool {
        guard let editor = searchField.currentEditor() as? NSTextView,
              panel?.firstResponder === editor else { return false }
        let range = editor.selectedRange()
        guard range.length > 0, !editor.string.isEmpty else { return false }
        return NSMaxRange(range) <= (editor.string as NSString).length
    }

    private func executeDeleteSelection() {
        guard let callbacks else { return }
        guard let index = selectedIndex, matches.indices.contains(index) else {
            Log.event(.history, "spotlight.action.delete.skip", ["reason": "no-selection"])
            return
        }
        let record = matches[index].record

        guard callbacks.onDeleteRecord(record) else {
            Log.event(.history, "spotlight.action.delete.skip", ["reason": "callback", "id": record.id])
            CaptureToast.show(message: "删除失败，这条记录可能已被清理", status: .warn)
            return
        }

        // 删完保留合理选中位置：优先接管原位置的后一项，删到末尾则前移一项
        let nextPreferredID: String? = {
            if matches.indices.contains(index + 1) { return matches[index + 1].record.id }
            if index > 0, matches.indices.contains(index - 1) { return matches[index - 1].record.id }
            return nil
        }()

        allRecords.removeAll { $0.id == record.id }
        thumbnailCache.removeValue(forKey: record.id)
        pruneCheckedRecords()
        // 面板不关：立即刷新网格与胶囊计数，焦点留在搜索框继续操作
        applySearch(
            query: searchField.stringValue,
            preferredRecordID: nextPreferredID,
            preserveScroll: true
        )
        focusSearchFieldKeepingCursor()
        Log.event(.history, "spotlight.action.delete", [
            "id": record.id,
            "starred": "\(record.isStarred)",
            "remaining": "\(allRecords.count)",
        ])
    }

    /// 批量清理：清完立即刷新全量列表 + 胶囊计数 + 轻提示（面板不关）
    private func executeClearHistory(includeStarred: Bool) {
        guard let callbacks else { return }
        let removed = callbacks.onClearHistory(includeStarred)
        allRecords = callbacks.loadRecords()
        let validIDs = Set(allRecords.map(\.id))
        thumbnailCache = thumbnailCache.filter { validIDs.contains($0.key) }
        pruneCheckedRecords()
        applySearch(query: searchField.stringValue, preferredRecordID: nil, preserveScroll: false)
        focusSearchFieldKeepingCursor()

        if removed > 0 {
            CaptureToast.show(
                message: includeStarred
                    ? "已清空全部 \(removed) 条历史"
                    : "已清理 \(removed) 条未星标历史",
                status: .ok
            )
        } else {
            CaptureToast.show(
                message: includeStarred ? "没有可清理的历史" : "没有未星标历史可清理",
                status: .warn
            )
        }
        Log.event(.history, "spotlight.action.clear", [
            "includeStarred": "\(includeStarred)",
            "removed": "\(removed)",
            "remaining": "\(allRecords.count)",
        ])
    }

    // MARK: - 批量勾选与批量拖出

    private func pruneCheckedRecords() {
        let validIDs = Set(allRecords.map(\.id))
        checkedRecordOrder.removeAll { !validIDs.contains($0) }
        if let anchor = lastCheckedAnchorID, !validIDs.contains(anchor) {
            lastCheckedAnchorID = nil
        }
    }

    private func updateBatchSelectionUI() {
        var orderMap: [String: Int] = [:]
        orderMap.reserveCapacity(checkedRecordOrder.count)
        for (orderIndex, id) in checkedRecordOrder.enumerated() {
            orderMap[id] = orderIndex + 1
        }

        let showAllCheckboxes = isBatchSelectMode || !checkedRecordOrder.isEmpty
        for index in 0..<matches.count where cardPool.indices.contains(index) && !cardPool[index].isHidden {
            let recordID = matches[index].record.id
            cardPool[index].setCheckState(
                order: orderMap[recordID],
                batchModeActive: isBatchSelectMode,
                showCheckboxes: showAllCheckboxes
            )
        }

        batchModeButton?.setState(isActive: showAllCheckboxes)
        updateFooterActionButtons()
    }

    private func toggleBatchSelectMode() {
        if isBatchSelectMode || !checkedRecordOrder.isEmpty {
            exitBatchSelectMode()
        } else {
            isBatchSelectMode = true
            updateBatchSelectionUI()
            Log.event(.history, "spotlight.batch.mode", ["active": "true"])
        }
        focusSearchFieldKeepingCursor()
    }

    private func exitBatchSelectMode() {
        isBatchSelectMode = false
        checkedRecordOrder.removeAll()
        lastCheckedAnchorID = nil
        updateBatchSelectionUI()
        Log.event(.history, "spotlight.batch.mode", ["active": "false"])
    }

    private func clearCheckedRecords() {
        checkedRecordOrder.removeAll()
        lastCheckedAnchorID = nil
        updateBatchSelectionUI()
        focusSearchFieldKeepingCursor()
    }

    private func toggleCheck(recordID: String) {
        if let existing = checkedRecordOrder.firstIndex(of: recordID) {
            checkedRecordOrder.remove(at: existing)
            if lastCheckedAnchorID == recordID {
                lastCheckedAnchorID = checkedRecordOrder.last
            }
        } else {
            checkedRecordOrder.append(recordID)
            lastCheckedAnchorID = recordID
        }
        updateBatchSelectionUI()
        focusSearchFieldKeepingCursor()
    }

    private func toggleCheckFromCard(at index: Int) {
        guard matches.indices.contains(index) else { return }
        let recordID = matches[index].record.id
        selectCard(at: index, ensureVisible: false)
        toggleCheck(recordID: recordID)
    }

    private func executeToggleCheckOnSelection() {
        guard let record = selectedMatch?.record else { return }
        toggleCheck(recordID: record.id)
    }

    private func handleCardCheckGesture(at index: Int, modifiers: NSEvent.ModifierFlags) {
        guard matches.indices.contains(index) else { return }
        let recordID = matches[index].record.id

        if modifiers.contains(.shift) {
            let anchorIndex: Int? = {
                if let anchorID = lastCheckedAnchorID,
                   let found = matches.firstIndex(where: { $0.record.id == anchorID }) {
                    return found
                }
                if let selectedIndex, matches.indices.contains(selectedIndex) {
                    return selectedIndex
                }
                return nil
            }()

            if let anchorIndex {
                let lower = min(anchorIndex, index)
                let upper = max(anchorIndex, index)
                let existing = Set(checkedRecordOrder)
                var toAdd: [String] = []
                let indices = anchorIndex <= index ? Array(lower...upper) : Array((lower...upper).reversed())
                for i in indices {
                    let id = matches[i].record.id
                    if !existing.contains(id) {
                        toAdd.append(id)
                    }
                }
                checkedRecordOrder.append(contentsOf: toAdd)
                if lastCheckedAnchorID == nil {
                    lastCheckedAnchorID = matches[anchorIndex].record.id
                }
            } else if !checkedRecordOrder.contains(recordID) {
                checkedRecordOrder.append(recordID)
                lastCheckedAnchorID = recordID
            }

            selectCard(at: index, ensureVisible: false)
            updateBatchSelectionUI()
            focusSearchFieldKeepingCursor()
            return
        }

        selectCard(at: index, ensureVisible: false)
        toggleCheck(recordID: recordID)
    }

    private func toggleSelectAllVisible() {
        guard !matches.isEmpty else { return }
        let checkedSet = Set(checkedRecordOrder)
        let allVisibleChecked = matches.allSatisfy { checkedSet.contains($0.record.id) }
        if allVisibleChecked {
            let visibleIDs = Set(matches.map(\.record.id))
            checkedRecordOrder.removeAll { visibleIDs.contains($0) }
            if let anchor = lastCheckedAnchorID, visibleIDs.contains(anchor) {
                lastCheckedAnchorID = checkedRecordOrder.last
            }
        } else {
            for match in matches where !checkedSet.contains(match.record.id) {
                checkedRecordOrder.append(match.record.id)
            }
            lastCheckedAnchorID = matches.last?.record.id
        }
        updateBatchSelectionUI()
        focusSearchFieldKeepingCursor()
    }

    private func executeDeleteCheckedRecords() {
        guard let callbacks, !checkedRecordOrder.isEmpty else { return }
        let recordByID = Dictionary(allRecords.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var deletedIDs = Set<String>()
        for id in checkedRecordOrder {
            guard let record = recordByID[id] else { continue }
            if callbacks.onDeleteRecord(record) {
                deletedIDs.insert(id)
            }
        }

        if !deletedIDs.isEmpty {
            let currentSelectedID = selectedMatch?.record.id
            let preferredID = currentSelectedID.flatMap { deletedIDs.contains($0) ? nil : $0 }
            allRecords.removeAll { deletedIDs.contains($0.id) }
            for id in deletedIDs {
                thumbnailCache.removeValue(forKey: id)
            }
            pruneCheckedRecords()
            applySearch(
                query: searchField.stringValue,
                preferredRecordID: preferredID,
                preserveScroll: true
            )
            focusSearchFieldKeepingCursor()
            CaptureToast.show(message: "已删除 \(deletedIDs.count) 条记录", status: .ok)
            Log.event(.history, "spotlight.batch.delete", [
                "deleted": "\(deletedIDs.count)",
                "remaining": "\(allRecords.count)",
            ])
        } else {
            allRecords = callbacks.loadRecords()
            let validIDs = Set(allRecords.map(\.id))
            thumbnailCache = thumbnailCache.filter { validIDs.contains($0.key) }
            pruneCheckedRecords()
            applySearch(query: searchField.stringValue, preferredRecordID: nil, preserveScroll: true)
            focusSearchFieldKeepingCursor()
            CaptureToast.show(message: "删除失败，选中记录可能已被清理", status: .warn)
        }
    }

    private func handleEscapeAction() {
        if activeTab == .text {
            let hasQuery = !searchField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            if hasQuery || hasActiveTextFilter {
                clearSearchTapped()
            } else {
                dismiss()
            }
            return
        }
        if !checkedRecordOrder.isEmpty || isBatchSelectMode {
            exitBatchSelectMode()
            focusSearchFieldKeepingCursor()
        } else {
            dismiss()
        }
    }

    // MARK: - 文本历史交互与动作

    private func selectTextRow(at newIndex: Int, ensureVisible: Bool) {
        guard textMatches.indices.contains(newIndex) else { return }
        selectedTextIndex = newIndex
        textSplitView.selectRow(at: newIndex, ensureVisible: ensureVisible)
        updateFooterActionButtons()
    }

    private func moveTextSelection(delta: Int) {
        guard !textMatches.isEmpty else { return }
        guard let current = selectedTextIndex else {
            selectTextRow(at: 0, ensureVisible: true)
            return
        }
        let target = min(textMatches.count - 1, max(0, current + delta))
        if target != current {
            selectTextRow(at: target, ensureVisible: true)
        }
    }

    private func executeCopyTextSelection(forceDirectPaste: Bool? = nil, invertedMode: Bool = false) {
        guard let idx = selectedTextIndex else { return }
        executeCopyText(at: idx, forceDirectPaste: forceDirectPaste, invertedMode: invertedMode)
    }

    private func executeCopyText(at index: Int, forceDirectPaste: Bool? = nil, invertedMode: Bool = false) {
        guard textMatches.indices.contains(index),
              let textCallbacks = callbacks?.textCallbacks else { return }
        let record = textMatches[index].record
        let canDirect = textCallbacks.canDirectPaste()
        let shouldDirectPaste: Bool
        if let forceDirectPaste {
            shouldDirectPaste = forceDirectPaste && canDirect
        } else {
            let defaultDirect = textCallbacks.prefersDirectPaste() && canDirect
            shouldDirectPaste = invertedMode ? (!defaultDirect && canDirect) : defaultDirect
        }

        // 必须先归还焦点给 previousApp，再触发复制/直接粘贴
        dismissInternal(restoreFocus: true, notifyDismiss: true)
        textCallbacks.onCopyText(record, shouldDirectPaste)
        Log.event(.history, "spotlight.text.copy", [
            "id": record.id,
            "directPaste": "\(shouldDirectPaste)",
        ])
    }

    private func toggleStarText(at index: Int) {
        guard textMatches.indices.contains(index),
              let textCallbacks = callbacks?.textCallbacks else { return }
        let record = textMatches[index].record
        let newState = textCallbacks.onToggleStar(record)
        if let idx = allTextRecords.firstIndex(where: { $0.id == record.id }) {
            allTextRecords[idx].isStarred = newState
        }
        Log.event(.history, "spotlight.text.toggleStar", [
            "id": record.id,
            "starred": "\(newState)",
        ])
        applySearch(
            query: searchField.stringValue,
            preferredRecordID: record.id,
            preserveScroll: true
        )
        focusSearchFieldKeepingCursor()
    }

    private func executeToggleStarOnTextSelection() {
        guard let idx = selectedTextIndex else { return }
        toggleStarText(at: idx)
    }

    private func deleteText(at index: Int) {
        guard textMatches.indices.contains(index),
              let textCallbacks = callbacks?.textCallbacks else { return }
        let record = textMatches[index].record
        guard textCallbacks.onDeleteRecord(record) else {
            CaptureToast.show(message: "删除失败，这条文本可能已被清理", status: .warn)
            return
        }

        let nextPreferredID: String? = {
            if textMatches.indices.contains(index + 1) { return textMatches[index + 1].record.id }
            if index > 0, textMatches.indices.contains(index - 1) { return textMatches[index - 1].record.id }
            return nil
        }()

        allTextRecords.removeAll { $0.id == record.id }
        applySearch(
            query: searchField.stringValue,
            preferredRecordID: nextPreferredID,
            preserveScroll: true
        )
        focusSearchFieldKeepingCursor()
        Log.event(.history, "spotlight.text.delete", [
            "id": record.id,
            "remaining": "\(allTextRecords.count)",
        ])
    }

    private func executeDeleteTextSelection() {
        guard let idx = selectedTextIndex else { return }
        deleteText(at: idx)
    }

    private func executeClearTextHistory(includeStarred: Bool) {
        guard let textCallbacks = callbacks?.textCallbacks else { return }
        let removed = textCallbacks.onClearHistory(includeStarred)
        allTextRecords = textCallbacks.loadRecords()
        applySearch(query: searchField.stringValue, preferredRecordID: nil, preserveScroll: false)
        focusSearchFieldKeepingCursor()
        if removed > 0 {
            CaptureToast.show(
                message: includeStarred
                    ? "已清空全部 \(removed) 条文本"
                    : "已清理 \(removed) 条未星标文本",
                status: .ok
            )
        } else {
            CaptureToast.show(
                message: includeStarred ? "没有可清理的文本" : "没有未星标文本可清理",
                status: .warn
            )
        }
        Log.event(.history, "spotlight.text.clear", [
            "includeStarred": "\(includeStarred)",
            "removed": "\(removed)",
            "remaining": "\(allTextRecords.count)",
        ])
    }

    private func executeOpenTextURL(_ url: URL) {
        let onOpenURL = callbacks?.textCallbacks?.onOpenURL
        dismissInternal(restoreFocus: false, notifyDismiss: true)
        if let onOpenURL {
            onOpenURL(url)
        } else {
            NSWorkspace.shared.open(url)
        }
        Log.event(.history, "spotlight.text.openURL", ["scheme": url.scheme ?? "-"])
    }

    private static func commandDigitIndex(for keyCode: UInt16) -> Int? {
        switch Int(keyCode) {
        case kVK_ANSI_1: return 0
        case kVK_ANSI_2: return 1
        case kVK_ANSI_3: return 2
        case kVK_ANSI_4: return 3
        case kVK_ANSI_5: return 4
        case kVK_ANSI_6: return 5
        case kVK_ANSI_7: return 6
        case kVK_ANSI_8: return 7
        case kVK_ANSI_9: return 8
        default: return nil
        }
    }

    // MARK: - 卡片拖出（功能 #2「随手拖拽出图」）

    /// 卡片拖出：若当前卡片在批量勾选列表内且勾选数量 > 1，自动打包全部已勾选项按勾选顺序拖出；
    /// 否则仅拖出当前单张卡片。拖放结束后面板原地保持打开，支持连续拖出。
    private func beginCardDragOut(at index: Int, event: NSEvent, from view: NSView) {
        guard matches.indices.contains(index) else { return }
        let record = matches[index].record
        if checkedRecordOrder.contains(record.id) && checkedRecordOrder.count > 1 {
            beginBatchDragOut(from: view, event: event)
            return
        }

        guard let fileURL = callbacks?.fileURLForRecord?(record),
              FileManager.default.fileExists(atPath: fileURL.path) else {
            // 没注入 / 文件已被清理：静默不动（拖出一事不能把面板或记录弄脏）
            Log.event(.history, "spotlight.drag.skip", ["id": record.id])
            return
        }

        let entry = ImageDragCoordinator.DragFileEntry(
            fileURL: fileURL,
            previewImage: thumbnailCache[record.id] ?? cachedThumbnailImage(for: record)
        )
        startFilesDrag(
            entries: [entry],
            skippedMissing: 0,
            from: view,
            event: event,
            singleRecordID: record.id
        )
    }

    /// 批量拖出全部已勾选记录（严格按 checkedRecordOrder 顺序发送）
    private func beginBatchDragOut(from view: NSView, event: NSEvent) {
        guard !checkedRecordOrder.isEmpty else { return }
        let recordByID = Dictionary(allRecords.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var entries: [ImageDragCoordinator.DragFileEntry] = []
        entries.reserveCapacity(checkedRecordOrder.count)
        var skippedMissing = 0

        for id in checkedRecordOrder {
            guard let record = recordByID[id] else {
                skippedMissing += 1
                continue
            }
            guard let fileURL = callbacks?.fileURLForRecord?(record),
                  FileManager.default.fileExists(atPath: fileURL.path) else {
                skippedMissing += 1
                continue
            }
            let preview = thumbnailCache[record.id] ?? cachedThumbnailImage(for: record)
            entries.append(ImageDragCoordinator.DragFileEntry(fileURL: fileURL, previewImage: preview))
        }

        guard !entries.isEmpty else {
            CaptureToast.show(message: "选中的记录暂无可拖出的原文件", status: .warn)
            Log.event(.history, "spotlight.drag.skip_batch", [
                "checked": "\(checkedRecordOrder.count)",
                "missing": "\(skippedMissing)",
            ])
            return
        }

        startFilesDrag(
            entries: entries,
            skippedMissing: skippedMissing,
            from: view,
            event: event,
            singleRecordID: nil
        )
    }

    private func startFilesDrag(
        entries: [ImageDragCoordinator.DragFileEntry],
        skippedMissing: Int,
        from view: NSView,
        event: NSEvent,
        singleRecordID: String?
    ) {
        let dragCount = entries.count
        isDragSuspended = true
        let started = ImageDragCoordinator.shared.beginFilesDrag(
            entries: entries,
            from: view,
            event: event,
            onEnd: { [weak self] dropped in
                guard let self else { return }
                self.dragResignGraceUntil = Date().addingTimeInterval(0.65)
                self.isDragSuspended = false
                guard dropped else {
                    Log.event(.history, "spotlight.drag.cancel", [
                        "count": "\(dragCount)",
                        "id": singleRecordID ?? "batch",
                    ])
                    return
                }
                CaptureToast.show(
                    message: dragCount == 1 ? "已拖出 1 项" : "已拖出 \(dragCount) 项",
                    status: .ok
                )
                Log.event(.history, "spotlight.drag.done", [
                    "count": "\(dragCount)",
                    "id": singleRecordID ?? "batch",
                ])
            }
        )
        if started {
            if skippedMissing > 0 {
                CaptureToast.show(message: "已跳过 \(skippedMissing) 条原文件缺失的记录", status: .warn)
            }
        } else {
            isDragSuspended = false
            Log.error(.history, "spotlight.drag.fail", [
                "count": "\(dragCount)",
                "id": singleRecordID ?? "batch",
            ])
        }
    }

    /// 拖拽会话进行中（自己发起、任意模块发起，或落放后失焦保护宽限期内）：一切自动关闭都要让路
    private var isDragSessionActive: Bool {
        isDragSuspended || ImageDragCoordinator.shared.isDragging || Date() < dragResignGraceUntil
    }

    // MARK: - 右键菜单

    private func presentContextMenu(for index: Int, event: NSEvent, in view: NSView) {
        guard matches.indices.contains(index) else { return }
        let menu = NSMenu(title: "历史截图操作")
        menu.delegate = self
        let settings = AppCoordinatorShared.coordinator?.settings ?? AppSettings.defaultSettings
        // 右键菜单首段：星标置顶 / 取消星标（随当前条目状态切换文案）
        let record = matches[index].record
        let isStarred = record.isStarred
        let currentStarTitle = isStarred ? "取消星标" : "星标置顶"
        let starSymbol = isStarred ? "star.slash" : "star"

        func makeMenuItem(
            title: String,
            action: Selector,
            symbol: String,
            actionKey: String
        ) -> NSMenuItem {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
            if !actionKey.isEmpty {
                let combo = spotlightHotkeyCombo(for: actionKey, settings: settings)
                if let spec = HotkeySpec.parse(combo, allowBare: false, allowNamedBare: true) {
                    item.keyEquivalentModifierMask = EditorKeyRouter.nsEventFlags(spec.modifiers)
                    if spec.keyCode == 36 {
                        item.keyEquivalent = "\r"
                    } else {
                        let parts = combo.lowercased().split(separator: "+").map(String.init)
                        if let last = parts.last, last.count == 1 {
                            item.keyEquivalent = last
                        }
                    }
                }
            }
            item.image = TBIcon.symbolImage(named: symbol, pointSize: 13, weight: .medium, hierarchical: false)
            item.target = self
            return item
        }

        let isChecked = checkedRecordOrder.contains(record.id)
        let checkTitle = isChecked ? "取消勾选" : "勾选"
        let checkSymbol = isChecked ? "checkmark.circle.fill" : "checkmark.circle"
        menu.addItem(makeMenuItem(title: checkTitle, action: #selector(menuToggleCheck(_:)), symbol: checkSymbol, actionKey: ""))
        menu.addItem(makeMenuItem(title: currentStarTitle, action: #selector(menuToggleStar(_:)), symbol: starSymbol, actionKey: "toggleStar"))
        let aiItem = NSMenuItem(
            title: checkedRecordOrder.count > 1 ? "发给 AI（已选 \(checkedRecordOrder.count) 项）" : "发给 AI",
            action: #selector(menuSendToAI(_:)),
            keyEquivalent: "\r"
        )
        aiItem.keyEquivalentModifierMask = [.command]
        aiItem.image = TBIcon.image(.sendToAI, pointSize: 13)
        aiItem.target = self
        menu.addItem(aiItem)
        if record.isMediaRecording {
            menu.addItem(makeMenuItem(title: "打开预览 / 裁剪", action: #selector(menuOpenMedia(_:)), symbol: "play.rectangle", actionKey: "copyImage"))
            menu.addItem(makeMenuItem(title: "复制文件", action: #selector(menuCopyMediaFile(_:)), symbol: "doc.on.doc", actionKey: "copyOCR"))
            menu.addItem(makeMenuItem(title: "在访达中显示", action: #selector(menuRevealMediaInFinder(_:)), symbol: "folder", actionKey: ""))
        } else {
            menu.addItem(makeMenuItem(title: "复制原图", action: #selector(menuCopyImage(_:)), symbol: "doc.on.doc", actionKey: "copyImage"))
            menu.addItem(makeMenuItem(title: "重新打开编辑", action: #selector(menuReopenEdit(_:)), symbol: "pencil.and.outline", actionKey: "reopenEdit"))
            menu.addItem(makeMenuItem(title: "贴到桌面", action: #selector(menuPin(_:)), symbol: "pin", actionKey: "pin"))
            menu.addItem(makeMenuItem(title: "复制识别文字", action: #selector(menuCopyOCR(_:)), symbol: "text.viewfinder", actionKey: "copyOCR"))
        }

        // 危险操作分区：删除当前选中单条（快捷键 ⌘⌫，标题轻度红提示）
        menu.addItem(.separator())
        let deleteTitle = record.isMediaRecording ? "移除历史记录" : "删除"
        let deleteItem = NSMenuItem(title: deleteTitle, action: #selector(menuDelete(_:)), keyEquivalent: "\u{8}")
        deleteItem.keyEquivalentModifierMask = [.command]
        deleteItem.image = TBIcon.symbolImage(named: "trash", pointSize: 13, weight: .medium, hierarchical: false)
        deleteItem.attributedTitle = NSAttributedString(
            string: deleteTitle,
            attributes: [
                .font: NSFont.systemFont(ofSize: 13, weight: .regular),
                .foregroundColor: DesignTokens.statusWarn,
            ]
        )
        deleteItem.target = self
        menu.addItem(deleteItem)

        NSMenu.popUpContextMenu(menu, with: event, for: view)
    }

    /// 底部「清理」入口：原生 NSMenu（不关面板，`isContextMenuOpen` 防失焦关闭）
    private func presentCleanupMenu() {
        guard let footerCleanButton else { return }
        if activeTab == .text {
            let unstarredCount = allTextRecords.reduce(0) { $0 + ($1.isStarred ? 0 : 1) }
            let totalCount = allTextRecords.count

            let menu = NSMenu(title: "清理文本历史")
            menu.delegate = self

            let cleanUnstarred = NSMenuItem(
                title: "清理未星标文本（\(unstarredCount) 条）",
                action: #selector(menuCleanTextUnstarred(_:)),
                keyEquivalent: ""
            )
            cleanUnstarred.target = self
            cleanUnstarred.image = TBIcon.symbolImage(named: "trash", pointSize: 12, weight: .regular, hierarchical: false)
            cleanUnstarred.isEnabled = unstarredCount > 0
            menu.addItem(cleanUnstarred)

            let cleanAll = NSMenuItem(
                title: "清空全部文本（含星标，\(totalCount) 条）",
                action: #selector(menuCleanTextAll(_:)),
                keyEquivalent: ""
            )
            cleanAll.target = self
            cleanAll.image = TBIcon.symbolImage(named: "trash.slash", pointSize: 12, weight: .regular, hierarchical: false)
            cleanAll.isEnabled = totalCount > 0
            menu.addItem(cleanAll)

            let origin = NSPoint(x: 0, y: footerCleanButton.bounds.height + 6)
            menu.popUp(positioning: nil, at: origin, in: footerCleanButton)
            return
        }

        let unstarredCount = allRecords.reduce(0) { $0 + ($1.isStarred ? 0 : 1) }
        let totalCount = allRecords.count

        let menu = NSMenu(title: "清理历史")
        menu.delegate = self

        let cleanUnstarred = NSMenuItem(
            title: "清理未星标记录（\(unstarredCount) 条）",
            action: #selector(menuCleanUnstarred(_:)),
            keyEquivalent: ""
        )
        cleanUnstarred.target = self
        cleanUnstarred.image = TBIcon.symbolImage(named: "trash", pointSize: 12, weight: .regular, hierarchical: false)
        cleanUnstarred.isEnabled = unstarredCount > 0
        menu.addItem(cleanUnstarred)

        let cleanAll = NSMenuItem(
            title: "清空全部记录（含星标，\(totalCount) 条）",
            action: #selector(menuCleanAll(_:)),
            keyEquivalent: ""
        )
        cleanAll.target = self
        cleanAll.image = TBIcon.symbolImage(named: "trash.slash", pointSize: 12, weight: .regular, hierarchical: false)
        cleanAll.isEnabled = totalCount > 0
        menu.addItem(cleanAll)

        // 从按钮上方向上弹（底部操作栏，向下会出屏）
        let origin = NSPoint(x: 0, y: footerCleanButton.bounds.height + 6)
        menu.popUp(positioning: nil, at: origin, in: footerCleanButton)
    }

    @objc private func menuOpenMedia(_ sender: Any?) { executeOpenMedia() }
    @objc private func menuCopyMediaFile(_ sender: Any?) { executeCopyMediaFile() }
    @objc private func menuRevealMediaInFinder(_ sender: Any?) { executeRevealMediaInFinder() }
    @objc private func menuCopyImage(_ sender: Any?) { executeCopyImage() }
    @objc private func menuSendToAI(_ sender: Any?) { executeSendToAI() }
    @objc private func menuToggleCheck(_ sender: Any?) { executeToggleCheckOnSelection() }
    @objc private func menuToggleStar(_ sender: Any?) { executeToggleStarOnSelection() }
    @objc private func menuReopenEdit(_ sender: Any?) { executeReopenEdit() }
    @objc private func menuPin(_ sender: Any?) { executePin() }
    @objc private func menuCopyOCR(_ sender: Any?) { executeCopyOCRText() }
    @objc private func menuDelete(_ sender: Any?) { executeDeleteSelection() }
    @objc private func menuCleanUnstarred(_ sender: Any?) { executeClearHistory(includeStarred: false) }
    @objc private func menuCleanAll(_ sender: Any?) { executeClearHistory(includeStarred: true) }
    @objc private func menuCleanTextUnstarred(_ sender: Any?) { executeClearTextHistory(includeStarred: false) }
    @objc private func menuCleanTextAll(_ sender: Any?) { executeClearTextHistory(includeStarred: true) }

    // MARK: - 键盘事件与网格导航

    private enum NavigationDirection {
        case up, down, left, right
    }

    private func moveSelection(_ direction: NavigationDirection) {
        guard !matches.isEmpty else { return }
        let count = matches.count
        guard let current = selectedIndex else {
            selectCard(at: 0, ensureVisible: true)
            return
        }

        let cols = Spec.columns
        let target: Int
        switch direction {
        case .left:
            target = max(0, current - 1)
        case .right:
            target = min(count - 1, current + 1)
        case .up:
            target = current >= cols ? current - cols : current
        case .down:
            if current + cols < count {
                target = current + cols
            } else if current / cols < (count - 1) / cols {
                target = count - 1
            } else {
                target = current
            }
        }
        if target != current {
            selectCard(at: target, ensureVisible: true)
        }
    }

    private var hasMarkedTextInFieldEditor: Bool {
        (panel?.firstResponder as? NSTextView)?.hasMarkedText() ?? false
    }

    private func matchSpotlightAction(for event: NSEvent) -> String? {
        let settings = AppCoordinatorShared.coordinator?.settings ?? AppSettings.defaultSettings
        let keyCode = UInt32(event.keyCode)
        let normalizedKeyCode: UInt32 = (keyCode == 76) ? 36 : keyCode   // 小键盘回车视为 return
        let mods = event.modifierFlags.hotkeyModifiers
        let keys = ["copyImage", "reopenEdit", "pin", "copyOCR", "toggleStar"]
        for actionKey in keys {
            let combo = spotlightHotkeyCombo(for: actionKey, settings: settings)
            guard let spec = HotkeySpec.parse(combo, allowBare: false, allowNamedBare: true) else { continue }
            if spec.keyCode == normalizedKeyCode && spec.modifiers == mods {
                return actionKey
            }
        }
        return nil
    }

    private func performSpotlightAction(_ actionKey: String) {
        switch actionKey {
        case "copyImage": executeCopyImage()
        case "reopenEdit": executeReopenEdit()
        case "pin": executePin()
        case "copyOCR": executeCopyOCRText()
        case "toggleStar": executeToggleStarOnSelection()
        default: break
        }
    }

    /// ⌘⌫（keyCode 51）/ ⌘⌦（keyCode 117）删除当前选中卡片
    ///
    /// 返回 true 表示已消费该事件。搜索框里**真有选中文本**时返回 false，
    /// 让 ⌘⌫ 回到文本编辑（避免误删卡片，也不夺走用户删字的常用手势）。
    private func handleDeleteKeyEquivalent(_ event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])
        guard flags == .command else { return false }
        guard event.keyCode == 51 || event.keyCode == 117 else { return false }
        if searchFieldHasSelectedText { return false }
        if activeTab == .text {
            executeDeleteTextSelection()
        } else {
            executeDeleteSelection()
        }
        return true
    }

    private func handleKeyEquivalent(_ event: NSEvent) -> Bool {
        guard isVisible, event.window === panel else { return false }
        let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])

        let isW = Int(event.keyCode) == kVK_ANSI_W
            || event.charactersIgnoringModifiers?.lowercased() == "w"
        if flags == .command, isW {
            dismiss()
            return true
        }

        if activeTab == .visual {
            if !hasMarkedTextInFieldEditor,
               flags == .command,
               event.keyCode == 36 || event.keyCode == 76 {
                executeSendToAI()
                return true
            }
            let isA = Int(event.keyCode) == kVK_ANSI_A
                || event.charactersIgnoringModifiers?.lowercased() == "a"
            if flags == .command, isA,
               !hasMarkedTextInFieldEditor,
               searchField.stringValue.isEmpty,
               !matches.isEmpty {
                toggleSelectAllVisible()
                return true
            }
        }

        if !hasMarkedTextInFieldEditor, handleDeleteKeyEquivalent(event) {
            return true
        }

        if activeTab == .text {
            if !hasMarkedTextInFieldEditor, flags == .command {
                // ⌘1~⌘9 快速选中并复制/粘贴第 1~9 条
                if let digitIndex = Self.commandDigitIndex(for: event.keyCode) {
                    if textMatches.indices.contains(digitIndex) {
                        selectTextRow(at: digitIndex, ensureVisible: false)
                        executeCopyText(at: digitIndex)
                    }
                    return true
                }

                // ⌘C：搜索框或右侧预览区有局部选区时让位给系统原生复制；否则复制整条文本（不直接粘贴）
                let isC = Int(event.keyCode) == kVK_ANSI_C
                    || event.charactersIgnoringModifiers?.lowercased() == "c"
                if isC {
                    if searchFieldHasSelectedText || textSplitView.hasSelectedPreviewText {
                        return false
                    }
                    if selectedTextMatch != nil {
                        executeCopyTextSelection(forceDirectPaste: false)
                        return true
                    }
                    return false
                }
            }

            if !hasMarkedTextInFieldEditor, matchSpotlightAction(for: event) == "toggleStar" {
                executeToggleStarOnTextSelection()
                return true
            }

            // ⌃/⌥ + ↑/↓：在文本模式同样支持列表上下导航
            if !hasMarkedTextInFieldEditor,
               (flags.contains(.control) || flags.contains(.option)) {
                switch event.keyCode {
                case 125: moveTextSelection(delta: 1); return true
                case 126: moveTextSelection(delta: -1); return true
                default: break
                }
            }
            return false
        }

        if !hasMarkedTextInFieldEditor, let actionKey = matchSpotlightAction(for: event) {
            if actionKey == "copyOCR",
               flags == .command,
               (event.charactersIgnoringModifiers?.lowercased() ?? "") == "c",
               let editor = panel?.firstResponder as? NSTextView,
               editor.selectedRange().length > 0 {
                return false
            }
            performSpotlightAction(actionKey)
            return true
        }
        // ⌃/⌥ + 方向键：在搜索框有内容时也能完整进行网格导航
        if !hasMarkedTextInFieldEditor,
           (flags.contains(.control) || flags.contains(.option)) {
            switch event.keyCode {
            case 123: moveSelection(.left); return true
            case 124: moveSelection(.right); return true
            case 125: moveSelection(.down); return true
            case 126: moveSelection(.up); return true
            default: break
            }
        }
        return false
    }

    private func installEventMonitors() {
        removeEventMonitors()

        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, self.isVisible, event.window === self.panel else { return event }
            let flags = event.modifierFlags.intersection([.command, .option, .control])
            let hasMarked = self.hasMarkedTextInFieldEditor
            let isSearchEditorFocused = (self.panel?.firstResponder === self.searchField.currentEditor())

            // ⌘⌫ / ⌘⌦：删除当前选中项（搜索框有选区时让位给文本编辑）
            if !hasMarked, self.handleDeleteKeyEquivalent(event) { return nil }

            // 焦点不在搜索框 field editor 上时拦截 Tab 键切换双视图（文本剪贴板关闭时保持视觉单视图）
            if !hasMarked, !isSearchEditorFocused, !self.modeSegment.isHidden, event.keyCode == 48, flags.isEmpty {
                self.switchTab(to: self.activeTab == .visual ? .text : .visual)
                return nil
            }

            // 文本模式下 ⌥↵ 触发反向主动作（仅复制 ↔ 直接粘贴）
            if !hasMarked, self.activeTab == .text,
               flags == .option,
               event.keyCode == 36 || event.keyCode == 76 {
                self.executeCopyTextSelection(invertedMode: true)
                return nil
            }

            // ⌃/⌥ + 方向键导航
            if !hasMarked, (flags.contains(.control) || flags.contains(.option)) {
                if self.activeTab == .text {
                    switch event.keyCode {
                    case 125: self.moveTextSelection(delta: 1); return nil
                    case 126: self.moveTextSelection(delta: -1); return nil
                    default: break
                    }
                } else {
                    switch event.keyCode {
                    case 123: self.moveSelection(.left); return nil
                    case 124: self.moveSelection(.right); return nil
                    case 125: self.moveSelection(.down); return nil
                    case 126: self.moveSelection(.up); return nil
                    default: break
                    }
                }
            }

            // 支持无修饰键的自定义动作键（仅视觉模式，文本模式 Return 走专用文本动作）
            if !hasMarked, self.activeTab == .visual, flags.isEmpty,
               let actionKey = self.matchSpotlightAction(for: event) {
                self.performSpotlightAction(actionKey)
                return nil
            }

            // 当焦点不在搜索框 field editor 上时兜底处理 Esc / Return / 方向键
            if !isSearchEditorFocused {
                switch event.keyCode {
                case 53:
                    self.handleEscapeAction()
                    return nil
                case 36, 76:
                    if self.activeTab == .text {
                        self.executeCopyTextSelection(invertedMode: false)
                    } else {
                        self.executeCopyImage()
                    }
                    return nil
                case 123:
                    if self.activeTab == .visual {
                        self.moveSelection(.left)
                        return nil
                    }
                case 124:
                    if self.activeTab == .visual {
                        self.moveSelection(.right)
                        return nil
                    }
                case 125:
                    if self.activeTab == .text {
                        self.moveTextSelection(delta: 1)
                    } else {
                        self.moveSelection(.down)
                    }
                    return nil
                case 126:
                    if self.activeTab == .text {
                        self.moveTextSelection(delta: -1)
                    } else {
                        self.moveSelection(.up)
                    }
                    return nil
                default:
                    break
                }
            }
            return event
        }

        resignActiveObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didResignActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.isVisible, !self.isContextMenuOpen else { return }
                // 拖出会话进行中不关：否则拖到一半面板就消失了
                guard !self.isDragSessionActive else { return }
                self.dismissInternal(restoreFocus: false, notifyDismiss: true)
            }
        }
    }

    private func removeEventMonitors() {
        if let keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
            self.keyMonitor = nil
        }
        if let resignActiveObserver {
            NotificationCenter.default.removeObserver(resignActiveObserver)
            self.resignActiveObserver = nil
        }
    }

    // MARK: - 焦点与退场

    private func focusSearchField() {
        guard let panel else { return }
        if panel.firstResponder !== searchField.currentEditor() {
            panel.makeFirstResponder(searchField)
        }
        if let editor = searchField.currentEditor() as? NSTextView {
            editor.insertionPointColor = DesignTokens.accent
            if !editor.hasMarkedText() {
                let len = (editor.string as NSString).length
                editor.setSelectedRange(NSRange(location: len, length: 0))
            }
        }
    }

    private func focusSearchFieldKeepingCursor() {
        guard let panel else { return }
        if panel.firstResponder !== searchField.currentEditor() {
            focusSearchField()
        }
    }

    private func capturePreviousApplication() {
        let ownPID = NSRunningApplication.current.processIdentifier
        if let front = NSWorkspace.shared.frontmostApplication,
           front.processIdentifier != ownPID {
            previousApp = front
            previousAppPID = Int(front.processIdentifier)
        } else {
            previousApp = nil
            previousAppPID = nil
        }
    }

    private func restoreFocusToPreviousApp() {
        guard NSApp.isActive else { return }
        let ownPID = Int(NSRunningApplication.current.processIdentifier)

        let target: NSRunningApplication? = {
            if let pid = previousAppPID, pid != ownPID,
               let live = NSWorkspace.shared.runningApplications.first(where: { $0.processIdentifier == pid }),
               !live.isTerminated {
                return live
            }
            if let prev = previousApp, !prev.isTerminated,
               Int(prev.processIdentifier) != ownPID {
                return prev
            }
            return nil
        }()

        if let target {
            _ = target.activate()
        } else {
            NSApp.deactivate()
        }
    }

    private func dismissInternal(restoreFocus: Bool, notifyDismiss: Bool) {
        guard isPresented || (panel?.isVisible ?? false) else { return }
        isPresented = false
        isContextMenuOpen = false
        isDragSuspended = false
        dragResignGraceUntil = .distantPast
        checkedRecordOrder = []
        isBatchSelectMode = false
        lastCheckedAnchorID = nil
        presentationEpoch += 1
        let epoch = presentationEpoch

        thumbnailLoadTask?.cancel()
        thumbnailLoadTask = nil

        removeEventMonitors()
        textSplitView?.resetTransientJSONViewState()

        if restoreFocus {
            restoreFocusToPreviousApp()
        }
        previousApp = nil
        previousAppPID = nil

        guard let panel else {
            if notifyDismiss { callbacks?.onDismiss?() }
            return
        }

        let reduce = DesignTokens.Motion.reduceMotion
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = DesignTokens.Motion.exitDuration
            ctx.timingFunction = DesignTokens.Motion.easeOutStrong
            panel.animator().alphaValue = 0
            if !reduce {
                var sink = panel.frame
                sink.origin.y -= DesignTokens.Motion.exitSink
                panel.animator().setFrameOrigin(sink.origin)
            }
        }, completionHandler: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.presentationEpoch == epoch else { return }
                panel.orderOut(nil)
                self.thumbnailCache.removeAll(keepingCapacity: false)
                for card in self.cardPool {
                    card.clearThumbnail()
                }
                if self.cardPool.count > 12 {
                    for card in self.cardPool[12...] {
                        card.removeFromSuperview()
                    }
                    self.cardPool.removeSubrange(12...)
                }
            }
        })

        if notifyDismiss {
            callbacks?.onDismiss?()
        }
        Log.event(.history, "spotlight.dismiss", ["restoreFocus": "\(restoreFocus)"])
    }

    // MARK: - 文案格式化

    private static func formatMetaLine(for record: HistoryRecord) -> String {
        let rel = relativeTime(from: record.createdAt)
        return "\(rel) · \(record.width)×\(record.height)"
    }

    private static func relativeTime(from date: Date, now: Date = Date()) -> String {
        let diff = max(0, now.timeIntervalSince(date))
        if diff < 60 {
            return "刚刚"
        }
        if diff < 3600 {
            return "\(Int(diff / 60)) 分钟前"
        }
        if diff < 86400 {
            return "\(Int(diff / 3600)) 小时前"
        }
        return dateFormatter.string(from: date)
    }
}

// MARK: - NSWindowDelegate / NSTextFieldDelegate / NSMenuDelegate

extension HistorySpotlightPanel: NSWindowDelegate {
    func windowDidResignKey(_ notification: Notification) {
        guard isVisible, !isContextMenuOpen else { return }
        // 拖出会话进行中（焦点交给接收方 App）不关：否则拖到一半面板就消失了
        guard !isDragSessionActive else { return }
        dismissInternal(restoreFocus: true, notifyDismiss: true)
    }
}

extension HistorySpotlightPanel: NSTextFieldDelegate {
    func controlTextDidChange(_ obj: Notification) {
        guard isVisible else { return }
        applySearch(query: searchField.stringValue, preferredRecordID: nil, preserveScroll: false)
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        switch commandSelector {
        case #selector(NSResponder.insertTab(_:)),
             #selector(NSResponder.insertBacktab(_:)):
            guard !hasMarkedTextInFieldEditor else { return false }
            switchTab(to: activeTab == .visual ? .text : .visual)
            return true
        case #selector(NSResponder.moveUp(_:)):
            if activeTab == .text {
                moveTextSelection(delta: -1)
            } else {
                moveSelection(.up)
            }
            return true
        case #selector(NSResponder.moveDown(_:)):
            if activeTab == .text {
                moveTextSelection(delta: 1)
            } else {
                moveSelection(.down)
            }
            return true
        case #selector(NSResponder.moveLeft(_:)):
            if activeTab == .visual, searchField.stringValue.isEmpty {
                moveSelection(.left)
                return true
            }
            return false
        case #selector(NSResponder.moveRight(_:)):
            if activeTab == .visual, searchField.stringValue.isEmpty {
                moveSelection(.right)
                return true
            }
            return false
        case #selector(NSResponder.insertNewline(_:)):
            if activeTab == .text {
                let isOption = NSApp.currentEvent?.modifierFlags.contains(.option) == true
                executeCopyTextSelection(invertedMode: isOption)
                return true
            }
            let settings = AppCoordinatorShared.coordinator?.settings ?? AppSettings.defaultSettings
            let returnKeys = ["copyImage", "reopenEdit", "pin", "copyOCR", "toggleStar"]
            let returnAction = returnKeys.first {
                let spec = HotkeySpec.parse(
                    spotlightHotkeyCombo(for: $0, settings: settings),
                    allowBare: false,
                    allowNamedBare: true
                )
                return spec?.keyCode == 36 && spec?.modifiers.isEmpty == true
            } ?? "copyImage"
            performSpotlightAction(returnAction)
            return true
        case #selector(NSResponder.insertNewlineIgnoringFieldEditor(_:)):
            if activeTab == .text {
                executeCopyTextSelection(invertedMode: true)
                return true
            }
            return false
        case #selector(NSResponder.cancelOperation(_:)):
            handleEscapeAction()
            return true
        default:
            return false
        }
    }
}

extension HistorySpotlightPanel: NSMenuDelegate {
    func menuWillOpen(_ menu: NSMenu) {
        isContextMenuOpen = true
    }

    func menuDidClose(_ menu: NSMenu) {
        isContextMenuOpen = false
    }
}

// MARK: - 私有窗口与视图组件

@MainActor
private final class SpotlightPanelWindow: NSPanel {
    var keyEquivalentHandler: ((NSEvent) -> Bool)?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if keyEquivalentHandler?(event) == true {
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}

@MainActor
private final class SpotlightOuterView: NSView {
    weak var panelRootView: NSView?

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let panelRootView else { return super.hitTest(point) }
        let local = convert(point, from: superview)
        return panelRootView.frame.contains(local) ? super.hitTest(point) : nil
    }
}

@MainActor
private final class SpotlightSearchBarView: NSView {
    var onClickEmptyArea: (() -> Void)?

    override func resetCursorRects() {
        super.resetCursorRects()
        addCursorRect(bounds, cursor: .iBeam)
    }

    override func mouseDown(with event: NSEvent) {
        onClickEmptyArea?()
    }
}

@MainActor
private final class SpotlightFlippedView: NSView {
    override var isFlipped: Bool { true }
}

@MainActor
private final class SpotlightHairlineView: NSView {
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        refreshAppearance()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("SpotlightHairlineView 只走代码创建") }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshAppearance()
    }

    private func refreshAppearance() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = DesignTokens.hair.cgColor
        }
    }
}

// MARK: - 胶囊过滤条（全部 / ★ 星标 / 高频来源 App）

/// 胶囊栏数据模型（纯 UI 态：选中 / `@` 高亮 / 角标计数）
private struct SpotlightFilterChipModel: Equatable {
    enum Kind: Equatable {
        case all
        case starred
        case recordings
        case textKind(TextClipboardKind)
        case app(String)
    }

    var kind: Kind
    var title: String
    var count: Int?
    var isSelected: Bool
    var isHighlighted: Bool
}

/// 搜索栏与网格之间的 32pt 横向可滚动胶囊栏
///
/// 固定前两枚（全部 / ★ 星标 (N)），随后是当前历史库出现频次最高的前 6 个来源 App。
/// 点击不抢搜索框焦点：胶囊过滤与搜索框 `@App` / 普通关键词无缝叠加。
@MainActor
private final class SpotlightFilterBarView: NSView {
    var onSelect: ((SpotlightFilterChipModel.Kind) -> Void)?

    private static let chipHeight: CGFloat = 24
    private static let chipGap: CGFloat = 6
    private static let edgeInset: CGFloat = 16

    private let scrollView = NSScrollView()
    private let chipHost = SpotlightFlippedView()
    private var chips: [SpotlightFilterChip] = []
    private var models: [SpotlightFilterChipModel] = []

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true

        scrollView.drawsBackground = false
        scrollView.hasVerticalScroller = false
        scrollView.hasHorizontalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.scrollerStyle = .overlay
        scrollView.borderType = .noBorder
        scrollView.verticalScrollElasticity = .none
        scrollView.horizontalScrollElasticity = .allowed
        scrollView.contentView.drawsBackground = false
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(scrollView)
        scrollView.documentView = chipHost

        NSLayoutConstraint.activate([
            scrollView.leadingAnchor.constraint(equalTo: leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: trailingAnchor),
            scrollView.topAnchor.constraint(equalTo: topAnchor),
            scrollView.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("SpotlightFilterBarView 只走代码创建") }

    func apply(_ newModels: [SpotlightFilterChipModel]) {
        // 结构（种类 / 文案 / 计数）不变时只改视觉态，避免每次敲键都重建视图
        let needsRebuild = newModels.count != models.count
            || zip(newModels, models).contains { pair in
                pair.0.kind != pair.1.kind
                    || pair.0.title != pair.1.title
                    || pair.0.count != pair.1.count
            }
        models = newModels
        if needsRebuild { rebuildChips() }
        for (chip, model) in zip(chips, models) { chip.apply(model) }
        layoutChips()
    }

    override func layout() {
        super.layout()
        layoutChips()
    }

    private func rebuildChips() {
        for chip in chips { chip.removeFromSuperview() }
        chips = models.map { model in
            let chip = SpotlightFilterChip()
            chip.apply(model)
            chip.onTap = { [weak self] in
                self?.onSelect?(model.kind)
            }
            chipHost.addSubview(chip)
            return chip
        }
        scrollView.contentView.scroll(to: .zero)
        scrollView.reflectScrolledClipView(scrollView.contentView)
    }

    private func layoutChips() {
        let barHeight = bounds.height
        guard barHeight > 0 else { return }
        let chipHeight = min(Self.chipHeight, max(18, barHeight - 4))
        let y = max(0, (barHeight - chipHeight) / 2)

        var cursor = Self.edgeInset
        for chip in chips {
            let width = chip.preferredWidth
            let frame = NSRect(x: cursor, y: y, width: width, height: chipHeight)
            if chip.frame != frame { chip.frame = frame }
            cursor += width + Self.chipGap
        }

        let contentWidth = chips.isEmpty ? 0 : cursor - Self.chipGap + Self.edgeInset
        let viewport = scrollView.contentView.bounds.size
        let hostFrame = NSRect(
            x: 0,
            y: 0,
            width: max(viewport.width, contentWidth),
            height: max(barHeight, viewport.height)
        )
        if chipHost.frame != hostFrame { chipHost.frame = hostFrame }
    }
}

/// 单枚过滤胶囊（自绘轻通透样式，与面板液态玻璃语言一致）
@MainActor
private final class SpotlightFilterChip: NSView {
    /// 琥珀金：星标胶囊的 ★ 与卡片星标按钮同色，形成统一视觉语义
    static let starAmber = NSColor(srgbRed: 1.0, green: 0.71, blue: 0.16, alpha: 1)

    var onTap: (() -> Void)?

    private let label = NSTextField(labelWithString: "")
    private var model: SpotlightFilterChipModel?
    private var isHovered = false
    private var trackingArea: NSTrackingArea?

    var preferredWidth: CGFloat {
        max(44, ceil(label.intrinsicContentSize.width) + 22)
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 12
        layer?.borderWidth = 0.5

        label.alignment = .center
        label.lineBreakMode = .byTruncatingTail
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)
        NSLayoutConstraint.activate([
            label.centerXAnchor.constraint(equalTo: centerXAnchor),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
            label.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: 11),
            label.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -11),
        ])
        refreshAppearance()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("SpotlightFilterChip 只走代码创建") }

    func apply(_ model: SpotlightFilterChipModel) {
        self.model = model
        switch model.kind {
        case .starred:
            toolTip = "只看星标（也可输入 @star）"
        case .recordings:
            toolTip = "只看录屏与 GIF（也可输入 @rec）"
        case .textKind(let textKind):
            switch textKind {
            case .url: toolTip = "只看链接（也可输入 @url）"
            case .code: toolTip = "只看代码（也可输入 @code）"
            case .ocr: toolTip = "只看 OCR 识别文本（也可输入 @ocr）"
            case .color: toolTip = "只看色值（也可输入 @color）"
            case .plain: toolTip = nil
            }
        case .all, .app:
            toolTip = nil
        }
        refreshAppearance()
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

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !isHidden else { return nil }
        let local = convert(point, from: superview)
        return bounds.contains(local) ? self : nil
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshAppearance()
    }

    override func mouseEntered(with event: NSEvent) {
        isHovered = true
        refreshAppearance()
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        refreshAppearance()
    }

    override func mouseDown(with event: NSEvent) {
        // 不调 super：NSResponder 默认实现会把事件继续往响应链上游转发
        TactilePress.animate(view: self, pressed: true, scale: 0.94)
        TactilePress.animate(view: self, pressed: false)
        onTap?()
    }

    private func refreshAppearance() {
        guard let model else { return }
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let tint: NSColor
            let background: NSColor
            let border: NSColor
            if model.isSelected {
                tint = DesignTokens.accent
                background = DesignTokens.accentSoft
                border = DesignTokens.accent.withAlphaComponent(0.42)
            } else if model.isHighlighted {
                tint = DesignTokens.accent
                background = DesignTokens.accent.withAlphaComponent(0.10)
                border = DesignTokens.accent.withAlphaComponent(0.26)
            } else if isHovered {
                tint = DesignTokens.label1
                background = NSColor(white: 1.0, alpha: 0.94)
                border = NSColor.black.withAlphaComponent(0.10)
            } else {
                tint = DesignTokens.label2
                background = NSColor(white: 1.0, alpha: 0.66)
                border = NSColor.black.withAlphaComponent(0.07)
            }
            layer?.backgroundColor = background.cgColor
            layer?.borderColor = border.cgColor
            label.attributedStringValue = attributedTitle(tint: tint)
        }
    }

    private func attributedTitle(tint: NSColor) -> NSAttributedString {
        guard let model else { return NSAttributedString() }
        let mainFont = NSFont.systemFont(ofSize: 11.5, weight: .medium)
        let result = NSMutableAttributedString()

        if model.kind == .starred, model.title.hasPrefix("★") {
            result.append(NSAttributedString(string: "★", attributes: [
                .font: mainFont,
                .foregroundColor: Self.starAmber,
            ]))
            result.append(NSAttributedString(string: String(model.title.dropFirst()), attributes: [
                .font: mainFont,
                .foregroundColor: tint,
            ]))
        } else {
            result.append(NSAttributedString(string: model.title, attributes: [
                .font: mainFont,
                .foregroundColor: tint,
            ]))
        }

        if let count = model.count, count > 0 {
            let suffix = model.kind == .starred ? " (\(count))" : " \(count)"
            result.append(NSAttributedString(string: suffix, attributes: [
                .font: NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .regular),
                .foregroundColor: tint.withAlphaComponent(0.72),
            ]))
        }
        return result
    }
}

@MainActor
private final class SpotlightBadgeView: NSView {
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = DesignTokens.Radius.sm
        layer?.borderWidth = 0.5
        refreshAppearance()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("SpotlightBadgeView 只走代码创建") }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshAppearance()
    }

    private func refreshAppearance() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = NSColor(white: 0.985, alpha: 0.96).cgColor
            layer?.borderColor = NSColor.black.withAlphaComponent(0.10).cgColor
        }
    }
}

@MainActor
private final class SpotlightIconButton: NSButton {
    private let onTap: () -> Void
    private var isHot = false
    private var trackingArea: NSTrackingArea?

    init(symbol: String, pointSize: CGFloat, tooltip: String, onTap: @escaping () -> Void) {
        self.onTap = onTap
        super.init(frame: .zero)
        isBordered = false
        bezelStyle = .regularSquare
        title = ""
        imagePosition = .imageOnly
        image = TBIcon.symbolImage(named: symbol, pointSize: pointSize, weight: .medium, hierarchical: false)
        toolTip = tooltip
        wantsLayer = true
        layer?.cornerRadius = 12
        target = self
        action = #selector(tapped)
        applyStyle()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("SpotlightIconButton 只走代码创建") }

    override var alignmentRectInsets: NSEdgeInsets { NSEdgeInsetsZero }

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

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyStyle()
    }

    override func mouseEntered(with event: NSEvent) {
        isHot = true
        applyStyle()
    }

    override func mouseExited(with event: NSEvent) {
        isHot = false
        applyStyle()
    }

    override func mouseDown(with event: NSEvent) {
        TactilePress.animate(view: self, pressed: true, scale: 0.92)
        super.mouseDown(with: event)
        TactilePress.animate(view: self, pressed: false)
    }

    @objc private func tapped() {
        onTap()
    }

    private func applyStyle() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = isHot ? DesignTokens.fillHover.cgColor : NSColor.clear.cgColor
            contentTintColor = isHot ? DesignTokens.label1 : DesignTokens.label3
        }
    }
}

@MainActor
private final class SpotlightActionButton: NSButton {
    private var labelText: String
    private var symbolName: String
    private let isDestructive: Bool
    private let onTap: () -> Void
    private var isHot = false
    private var isPressed = false
    private var trackingArea: NSTrackingArea?

    override var isEnabled: Bool {
        didSet { applyStyle(animated: false) }
    }

    init(title: String, symbol: String, isDestructive: Bool = false, onTap: @escaping () -> Void) {
        self.labelText = title
        self.symbolName = symbol
        self.isDestructive = isDestructive
        self.onTap = onTap
        super.init(frame: .zero)
        isBordered = false
        bezelStyle = .regularSquare
        imagePosition = .imageLeading
        imageHugsTitle = true
        image = TBIcon.symbolImage(named: symbol, pointSize: 11.5, weight: .medium, hierarchical: false)
        wantsLayer = true
        layer?.cornerRadius = DesignTokens.Radius.sm
        layer?.borderWidth = 0
        target = self
        action = #selector(tapped)
        applyStyle(animated: false)
    }

    func update(title: String, symbol: String) {
        guard labelText != title || symbolName != symbol else { return }
        labelText = title
        symbolName = symbol
        image = TBIcon.symbolImage(named: symbol, pointSize: 11.5, weight: .medium, hierarchical: false)
        invalidateIntrinsicContentSize()
        applyStyle(animated: false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("SpotlightActionButton 只走代码创建") }

    override var alignmentRectInsets: NSEdgeInsets { NSEdgeInsetsZero }

    override var intrinsicContentSize: NSSize {
        let textW = (labelText as NSString).size(withAttributes: [
            .font: NSFont.systemFont(ofSize: 11.5, weight: .medium),
        ]).width
        return NSSize(width: ceil(textW) + 30, height: 24)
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
        if isEnabled {
            addCursorRect(bounds, cursor: .pointingHand)
        }
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyStyle(animated: false)
    }

    override func mouseEntered(with event: NSEvent) {
        isHot = true
        applyStyle(animated: true)
    }

    override func mouseExited(with event: NSEvent) {
        isHot = false
        applyStyle(animated: true)
    }

    override func mouseDown(with event: NSEvent) {
        guard isEnabled else { return }
        isPressed = true
        applyStyle(animated: false)
        TactilePress.animate(view: self, pressed: true, scale: 0.96)
        super.mouseDown(with: event)
        isPressed = false
        TactilePress.animate(view: self, pressed: false)
        applyStyle(animated: false)
    }

    @objc private func tapped() {
        guard isEnabled else { return }
        onTap()
    }

    private func applyStyle(animated: Bool) {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let bgColor: NSColor
            let fgColor: NSColor

            if !isEnabled {
                bgColor = .clear
                fgColor = DesignTokens.label3
                alphaValue = 0.55
            } else {
                alphaValue = 1
                if isDestructive {
                    if isPressed {
                        bgColor = DesignTokens.statusError.withAlphaComponent(0.14)
                        fgColor = DesignTokens.statusError
                    } else if isHot {
                        bgColor = DesignTokens.statusError.withAlphaComponent(0.09)
                        fgColor = DesignTokens.statusError
                    } else {
                        bgColor = .clear
                        fgColor = DesignTokens.label3
                    }
                } else {
                    if isPressed {
                        bgColor = NSColor.labelColor.withAlphaComponent(0.12)
                        fgColor = DesignTokens.label1
                    } else if isHot {
                        bgColor = NSColor.labelColor.withAlphaComponent(0.07)
                        fgColor = DesignTokens.label1
                    } else {
                        bgColor = .clear
                        fgColor = DesignTokens.label2
                    }
                }
            }

            layer?.borderWidth = 0
            let targetBG = bgColor.cgColor
            if animated && !DesignTokens.Motion.reduceMotion, let layer {
                let anim = CABasicAnimation(keyPath: "backgroundColor")
                anim.fromValue = layer.presentation()?.backgroundColor ?? layer.backgroundColor
                anim.toValue = targetBG
                anim.duration = 0.12
                anim.timingFunction = DesignTokens.Motion.easeOutStrong
                layer.add(anim, forKey: "ghostHoverBg")
            }
            layer?.backgroundColor = targetBG
            contentTintColor = fgColor
            attributedTitle = NSAttributedString(
                string: " \(labelText)",
                attributes: [
                    .font: NSFont.systemFont(ofSize: 11.5, weight: .medium),
                    .foregroundColor: fgColor,
                ]
            )
        }
    }
}

@MainActor
private final class SpotlightKbdCapsule: NSView {
    private let label: NSTextField

    init(text: String) {
        label = NSTextField(labelWithString: text)
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false

        wantsLayer = true
        layer?.cornerRadius = DesignTokens.Radius.kbd
        layer?.borderWidth = 0.5

        label.font = DesignTokens.Font.kbd
        label.textColor = NSColor(white: 0.14, alpha: 0.94)
        label.alignment = .center
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)

        let textW = ceil(label.intrinsicContentSize.width)
        let width = max(20, textW + 10)
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: width),
            heightAnchor.constraint(equalToConstant: 19),
            label.centerXAnchor.constraint(equalTo: centerXAnchor),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        refreshAppearance()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("SpotlightKbdCapsule 只走代码创建") }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshAppearance()
    }

    private func refreshAppearance() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = NSColor(white: 0.99, alpha: 0.98).cgColor
            layer?.borderColor = NSColor.black.withAlphaComponent(0.14).cgColor
        }
    }
}

@MainActor
private final class SpotlightEmptyStateView: NSView {
    private let iconView = NSImageView()
    private let titleLabel = NSTextField(labelWithString: "")
    private let subtitleLabel = NSTextField(labelWithString: "")

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        iconView.contentTintColor = DesignTokens.label3
        iconView.translatesAutoresizingMaskIntoConstraints = false

        titleLabel.font = NSFont.systemFont(ofSize: 14, weight: .medium)
        titleLabel.textColor = DesignTokens.label2
        titleLabel.alignment = .center
        titleLabel.lineBreakMode = .byTruncatingMiddle
        titleLabel.translatesAutoresizingMaskIntoConstraints = false

        subtitleLabel.font = DesignTokens.Font.body
        subtitleLabel.textColor = DesignTokens.label3
        subtitleLabel.alignment = .center
        subtitleLabel.translatesAutoresizingMaskIntoConstraints = false

        let stack = NSStackView(views: [iconView, titleLabel, subtitleLabel])
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)

        NSLayoutConstraint.activate([
            iconView.widthAnchor.constraint(equalToConstant: 32),
            iconView.heightAnchor.constraint(equalToConstant: 32),
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("SpotlightEmptyStateView 只走代码创建") }

    func configure(hasAnyRecords: Bool, query: String, hasActiveFilter: Bool = false) {
        if !hasAnyRecords {
            iconView.image = TBIcon.symbolImage(named: "photo.on.rectangle.angled", pointSize: 28, weight: .regular, hierarchical: true)
            titleLabel.stringValue = "暂无历史截图"
            subtitleLabel.stringValue = "截图复制、保存或贴图后将自动收录到这里"
        } else if query.isEmpty && hasActiveFilter {
            iconView.image = TBIcon.symbolImage(named: "line.3.horizontal.decrease.circle", pointSize: 26, weight: .regular, hierarchical: false)
            titleLabel.stringValue = "当前筛选下没有截图"
            subtitleLabel.stringValue = "点「全部」复位过滤，或换一个来源 App 试试"
        } else {
            iconView.image = TBIcon.symbolImage(named: "magnifyingglass", pointSize: 26, weight: .regular, hierarchical: false)
            titleLabel.stringValue = "没有匹配「\(query)」的截图"
            subtitleLabel.stringValue = "可尝试搜索识别文字、应用名（如 Xcode）或日期（如 11-21）"
        }
    }

    func configureText(
        isEnabled: Bool,
        hasAnyRecords: Bool,
        query: String,
        hasActiveFilter: Bool,
        crossTabVisualHits: Int
    ) {
        if !isEnabled {
            iconView.image = TBIcon.symbolImage(named: "doc.on.clipboard", pointSize: 28, weight: .regular, hierarchical: true)
            titleLabel.stringValue = "文本剪贴板历史已关闭"
            subtitleLabel.stringValue = "前往「偏好设置 → 通用」开启自动记录复制文本"
        } else if !hasAnyRecords {
            iconView.image = TBIcon.symbolImage(named: "doc.on.clipboard", pointSize: 28, weight: .regular, hierarchical: true)
            titleLabel.stringValue = "暂无文本历史"
            subtitleLabel.stringValue = "在其他应用按 ⌘C 复制文字，或用 Snapcut 取字后会自动记录在这里"
        } else if query.isEmpty && hasActiveFilter {
            iconView.image = TBIcon.symbolImage(named: "line.3.horizontal.decrease.circle", pointSize: 26, weight: .regular, hierarchical: false)
            titleLabel.stringValue = "当前筛选下没有文本"
            subtitleLabel.stringValue = "点「全部」复位过滤，或换一个筛选条件试试"
        } else {
            iconView.image = TBIcon.symbolImage(named: "magnifyingglass", pointSize: 26, weight: .regular, hierarchical: false)
            titleLabel.stringValue = "未找到匹配的文本"
            if !query.isEmpty && crossTabVisualHits > 0 {
                subtitleLabel.stringValue = "视觉记忆中有 \(crossTabVisualHits) 条匹配，按 Tab 切换查看"
            } else {
                subtitleLabel.stringValue = "可尝试搜索文本内容、类型（如 @code）或来源应用"
            }
        }
    }
}

// MARK: - 卡片星标按钮

/// 卡片右上角星标按钮（22×22pt 毛玻璃圆片）
///
/// - 未星标：仅在悬停/选中卡片时柔和淡入 `star` 轮廓，不抢视觉；
/// - 已星标：常驻琥珀金 `star.fill`，一眼可辨；
/// - 自绘 NSView（非 NSButton）以保证点击只切星标、**绝不触发卡片拖出**。
@MainActor
private final class SpotlightStarButton: NSView {
    static let amber = SpotlightFilterChip.starAmber

    var onTap: (() -> Void)?

    private let iconView = NSImageView()
    private var isStarred = false
    private var isHovered = false
    private var isCardHovered = false
    private var trackingArea: NSTrackingArea?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 11
        layer?.borderWidth = 0.5
        alphaValue = 0

        iconView.imageScaling = .scaleProportionallyDown
        iconView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(iconView)
        NSLayoutConstraint.activate([
            iconView.centerXAnchor.constraint(equalTo: centerXAnchor),
            iconView.centerYAnchor.constraint(equalTo: centerYAnchor),
            iconView.widthAnchor.constraint(equalToConstant: 13),
            iconView.heightAnchor.constraint(equalToConstant: 13),
        ])
        refreshAppearance()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("SpotlightStarButton 只走代码创建") }

    func setStarred(_ starred: Bool) {
        isStarred = starred
        refreshAppearance()
    }

    /// 卡片悬停态：未星标时只在悬停时露面
    func setCardHovered(_ hovered: Bool) {
        guard isCardHovered != hovered else { return }
        isCardHovered = hovered
        refreshAppearance()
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

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !isHidden, alphaValue > 0.01 || isStarred || isCardHovered || isHovered else {
            return nil
        }
        let local = convert(point, from: superview)
        return bounds.contains(local) ? self : nil
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshAppearance()
    }

    override func mouseEntered(with event: NSEvent) {
        isHovered = true
        refreshAppearance()
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        refreshAppearance()
    }

    override func mouseDown(with event: NSEvent) {
        TactilePress.animate(view: self, pressed: true, scale: 0.9)
        TactilePress.animate(view: self, pressed: false)
        onTap?()
    }

    override func mouseDragged(with event: NSEvent) {}
    override func mouseUp(with event: NSEvent) {}

    private func refreshAppearance() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let visible = isStarred || isCardHovered || isHovered
            let targetAlpha: CGFloat = visible ? 1 : 0
            if abs(alphaValue - targetAlpha) > 0.001 {
                NSAnimationContext.runAnimationGroup { ctx in
                    ctx.duration = 0.16
                    ctx.timingFunction = DesignTokens.Motion.easeOutStrong
                    animator().alphaValue = targetAlpha
                }
            }

            iconView.image = TBIcon.symbolImage(
                named: isStarred ? "star.fill" : "star",
                pointSize: 12,
                weight: .semibold,
                hierarchical: false
            )

            if isStarred {
                iconView.contentTintColor = Self.amber
                layer?.backgroundColor = NSColor(white: 1.0, alpha: 0.88).cgColor
                layer?.borderColor = Self.amber.withAlphaComponent(0.52).cgColor
            } else {
                iconView.contentTintColor = isHovered ? DesignTokens.label1 : DesignTokens.label2
                layer?.backgroundColor = NSColor(white: 1.0, alpha: isHovered ? 0.94 : 0.78).cgColor
                layer?.borderColor = NSColor.black.withAlphaComponent(0.12).cgColor
            }
        }
    }
}

// MARK: - 卡片勾选序号圆钮 / 顶部多选切换 / 底部批量拖出主按钮

/// 卡片左上角序号勾选圆钮（22×22pt 毛玻璃圆片，与右上角星标按钮对称）
///
/// - 已勾选：实心 `DesignTokens.accent` 蓝底 + 白色粗体等宽数字序号（1, 2, 3…）；
/// - 未勾选：半透白底 + 细灰环；鼠标悬停在勾选钮上时圆内浮出浅蓝色 `checkmark`；
/// - 平时未多选且未悬停时柔和隐藏；点击仅切换勾选，绝不触发卡片拖出或双击。
@MainActor
private final class SpotlightCheckButton: NSView {
    var onTap: (() -> Void)?

    private let numberLabel = NSTextField(labelWithString: "")
    private let hoverCheckIcon = NSImageView()
    private var checkOrder: Int?
    private var isBatchModeActive = false
    private var isCardHovered = false
    private var isHovered = false
    private var trackingArea: NSTrackingArea?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 11
        layer?.borderWidth = 1.0
        alphaValue = 0

        numberLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .bold)
        numberLabel.textColor = DesignTokens.labelOnAccent
        numberLabel.alignment = .center
        numberLabel.isHidden = true
        numberLabel.translatesAutoresizingMaskIntoConstraints = false
        addSubview(numberLabel)

        hoverCheckIcon.image = TBIcon.symbolImage(named: "checkmark", pointSize: 10.5, weight: .bold, hierarchical: false)
        hoverCheckIcon.imageScaling = .scaleProportionallyDown
        hoverCheckIcon.isHidden = true
        hoverCheckIcon.translatesAutoresizingMaskIntoConstraints = false
        addSubview(hoverCheckIcon)

        NSLayoutConstraint.activate([
            numberLabel.centerXAnchor.constraint(equalTo: centerXAnchor),
            numberLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
            hoverCheckIcon.centerXAnchor.constraint(equalTo: centerXAnchor),
            hoverCheckIcon.centerYAnchor.constraint(equalTo: centerYAnchor),
            hoverCheckIcon.widthAnchor.constraint(equalToConstant: 12),
            hoverCheckIcon.heightAnchor.constraint(equalToConstant: 12),
        ])
        refreshAppearance()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("SpotlightCheckButton 只走代码创建") }

    func setCheckOrder(_ order: Int?) {
        guard checkOrder != order else { return }
        checkOrder = order
        refreshAppearance()
    }

    func setBatchModeActive(_ active: Bool) {
        guard isBatchModeActive != active else { return }
        isBatchModeActive = active
        refreshAppearance()
    }

    func setCardHovered(_ hovered: Bool) {
        guard isCardHovered != hovered else { return }
        isCardHovered = hovered
        refreshAppearance()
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

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !isHidden, alphaValue > 0.01 || checkOrder != nil || isBatchModeActive || isCardHovered || isHovered else {
            return nil
        }
        let local = convert(point, from: superview)
        return bounds.contains(local) ? self : nil
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshAppearance()
    }

    override func mouseEntered(with event: NSEvent) {
        isHovered = true
        refreshAppearance()
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        refreshAppearance()
    }

    override func mouseDown(with event: NSEvent) {
        TactilePress.animate(view: self, pressed: true, scale: 0.9)
        TactilePress.animate(view: self, pressed: false)
        onTap?()
    }

    override func mouseDragged(with event: NSEvent) {}
    override func mouseUp(with event: NSEvent) {}

    private func refreshAppearance() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let visible = checkOrder != nil || isBatchModeActive || isCardHovered || isHovered
            let targetAlpha: CGFloat = visible ? 1 : 0
            if abs(alphaValue - targetAlpha) > 0.001 {
                NSAnimationContext.runAnimationGroup { ctx in
                    ctx.duration = 0.16
                    ctx.timingFunction = DesignTokens.Motion.easeOutStrong
                    animator().alphaValue = targetAlpha
                }
            }

            if let order = checkOrder {
                numberLabel.stringValue = "\(order)"
                numberLabel.isHidden = false
                hoverCheckIcon.isHidden = true
                layer?.backgroundColor = DesignTokens.accent.cgColor
                layer?.borderWidth = 1.0
                layer?.borderColor = NSColor.white.withAlphaComponent(0.45).cgColor
            } else {
                numberLabel.isHidden = true
                hoverCheckIcon.isHidden = !isHovered
                hoverCheckIcon.contentTintColor = DesignTokens.accent.withAlphaComponent(0.82)
                layer?.backgroundColor = NSColor(white: 1.0, alpha: isHovered ? 0.94 : 0.78).cgColor
                layer?.borderWidth = 1.0
                layer?.borderColor = (isHovered
                    ? DesignTokens.accent.withAlphaComponent(0.55)
                    : NSColor.black.withAlphaComponent(0.20)).cgColor
            }
        }
    }
}

/// 顶部搜索栏右侧「多选」轻量胶囊开关（24pt 高，与 Liquid Glass 过滤胶囊同族）
@MainActor
private final class SpotlightBatchModeButton: NSView {
    private let onTap: () -> Void
    private let iconView = NSImageView()
    private let titleLabel = NSTextField(labelWithString: "多选")
    private var isActive = false
    private var isHovered = false
    private var trackingArea: NSTrackingArea?

    init(onTap: @escaping () -> Void) {
        self.onTap = onTap
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 12
        layer?.borderWidth = 0.5
        toolTip = "批量勾选并一键拖出"

        iconView.imageScaling = .scaleProportionallyDown
        iconView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(iconView)

        titleLabel.font = NSFont.systemFont(ofSize: 11.5, weight: .medium)
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        addSubview(titleLabel)

        NSLayoutConstraint.activate([
            iconView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 9),
            iconView.centerYAnchor.constraint(equalTo: centerYAnchor),
            iconView.widthAnchor.constraint(equalToConstant: 13),
            iconView.heightAnchor.constraint(equalToConstant: 13),

            titleLabel.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: 4),
            titleLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -9),
            titleLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        refreshAppearance()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("SpotlightBatchModeButton 只走代码创建") }

    func setState(isActive: Bool) {
        guard self.isActive != isActive else { return }
        self.isActive = isActive
        refreshAppearance()
    }

    override var intrinsicContentSize: NSSize {
        let textW = ceil(titleLabel.intrinsicContentSize.width)
        return NSSize(width: 9 + 13 + 4 + textW + 9, height: 24)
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

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !isHidden else { return nil }
        let local = convert(point, from: superview)
        return bounds.contains(local) ? self : nil
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshAppearance()
    }

    override func mouseEntered(with event: NSEvent) {
        isHovered = true
        refreshAppearance()
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        refreshAppearance()
    }

    override func mouseDown(with event: NSEvent) {
        TactilePress.animate(view: self, pressed: true, scale: 0.94)
        TactilePress.animate(view: self, pressed: false)
        onTap()
    }

    private func refreshAppearance() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let tint: NSColor
            let background: NSColor
            let border: NSColor
            if isActive {
                tint = DesignTokens.accent
                background = DesignTokens.accentSoft
                border = DesignTokens.accent.withAlphaComponent(0.42)
            } else if isHovered {
                tint = DesignTokens.label1
                background = NSColor(white: 1.0, alpha: 0.94)
                border = NSColor.black.withAlphaComponent(0.10)
            } else {
                tint = DesignTokens.label2
                background = NSColor(white: 1.0, alpha: 0.66)
                border = NSColor.black.withAlphaComponent(0.07)
            }

            iconView.image = TBIcon.symbolImage(
                named: isActive ? "checkmark.circle.fill" : "checkmark.circle",
                pointSize: 11.5,
                weight: isActive ? .semibold : .medium,
                hierarchical: false
            )
            iconView.contentTintColor = tint
            titleLabel.textColor = tint
            layer?.backgroundColor = background.cgColor
            layer?.borderColor = border.cgColor
        }
    }
}

/// 底部批量操作条专属起拖胶囊按钮（按下拖动 ≥3pt 立即发起批量文件拖拽）
@MainActor
private final class SpotlightBatchDragButton: NSView {
    private static let dragThreshold: CGFloat = 3

    var onBeginDrag: ((NSEvent, NSView) -> Void)?
    var onClickWithoutDrag: ((Int) -> Void)?

    private let iconView = NSImageView()
    private let titleLabel = NSTextField(labelWithString: "拖出已选")
    private var count: Int = 0
    private var isHovered = false
    private var isPressed = false
    private var pressOrigin: CGPoint?
    private var pressEvent: NSEvent?
    private var dragStarted = false
    private var trackingArea: NSTrackingArea?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 13

        iconView.image = TBIcon.symbolImage(named: "arrow.up.forward.square", pointSize: 12, weight: .semibold, hierarchical: false)
        iconView.imageScaling = .scaleProportionallyDown
        iconView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(iconView)

        titleLabel.font = NSFont.systemFont(ofSize: 11.5, weight: .semibold)
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        addSubview(titleLabel)

        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 26),
            iconView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 11),
            iconView.centerYAnchor.constraint(equalTo: centerYAnchor),
            iconView.widthAnchor.constraint(equalToConstant: 14),
            iconView.heightAnchor.constraint(equalToConstant: 14),

            titleLabel.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: 5),
            titleLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -11),
            titleLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        refreshAppearance()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("SpotlightBatchDragButton 只走代码创建") }

    func update(count: Int) {
        self.count = count
        titleLabel.stringValue = count > 0 ? "按住拖出 \(count) 项" : "拖出已选"
        toolTip = count > 0 ? "按住并拖向微信、飞书、Chrome 或 Finder 一次发送 \(count) 项" : "请先勾选至少 1 项"
        invalidateIntrinsicContentSize()
        window?.invalidateCursorRects(for: self)
        refreshAppearance()
    }

    override var intrinsicContentSize: NSSize {
        let textW = ceil(titleLabel.intrinsicContentSize.width)
        return NSSize(width: 11 + 14 + 5 + textW + 11, height: 26)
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
        if count > 0 {
            addCursorRect(bounds, cursor: .openHand)
        }
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !isHidden else { return nil }
        let local = convert(point, from: superview)
        return bounds.contains(local) ? self : nil
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshAppearance()
    }

    override func mouseEntered(with event: NSEvent) {
        isHovered = true
        refreshAppearance()
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        refreshAppearance()
    }

    override func mouseDown(with event: NSEvent) {
        guard count > 0 else { return }
        pressOrigin = convert(event.locationInWindow, from: nil)
        pressEvent = event
        dragStarted = false
        isPressed = true
        TactilePress.animate(view: self, pressed: true, scale: 0.96)
        refreshAppearance()
    }

    override func mouseDragged(with event: NSEvent) {
        guard count > 0, let origin = pressOrigin, let startEvent = pressEvent, !dragStarted else { return }
        let current = convert(event.locationInWindow, from: nil)
        guard hypot(current.x - origin.x, current.y - origin.y) >= Self.dragThreshold else { return }
        dragStarted = true
        isPressed = false
        TactilePress.animate(view: self, pressed: false)
        refreshAppearance()
        onBeginDrag?(startEvent, self)
    }

    override func mouseUp(with event: NSEvent) {
        let wasDragging = dragStarted
        let activeCount = count
        isPressed = false
        pressOrigin = nil
        pressEvent = nil
        dragStarted = false
        TactilePress.animate(view: self, pressed: false)
        refreshAppearance()
        if !wasDragging, activeCount > 0 {
            onClickWithoutDrag?(activeCount)
        }
    }

    private func refreshAppearance() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            if count <= 0 {
                alphaValue = 0.72
                layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(0.09).cgColor
                iconView.contentTintColor = DesignTokens.label3
                titleLabel.textColor = DesignTokens.label3
                return
            }

            alphaValue = 1
            let bg: NSColor
            if isPressed {
                bg = DesignTokens.accentPress
            } else if isHovered {
                bg = DesignTokens.accentHover
            } else {
                bg = DesignTokens.accent
            }
            layer?.backgroundColor = bg.cgColor
            iconView.contentTintColor = DesignTokens.labelOnAccent
            titleLabel.textColor = DesignTokens.labelOnAccent
        }
    }
}

// MARK: - 历史截图网格卡片

@MainActor
private final class HistoryCardView: NSView {
    /// 起拖位移阈值：< 6pt 算单击（选卡片/切换勾选），≥ 6pt 算拖出文件
    private static let dragThreshold: CGFloat = 6

    var onSelect: ((Int) -> Void)?
    var onDoubleClick: ((Int) -> Void)?
    var onRightClick: ((Int, NSEvent, NSView) -> Void)?
    /// 拖出：位移 ≥6pt 时交给面板拿记录文件路径并发起原生文件拖拽
    var onBeginDrag: ((Int, NSEvent, NSView) -> Void)?
    /// 星标按钮点击：只切星标，不触发拖出/双击
    var onToggleStar: ((Int) -> Void)?
    /// 左上角勾选圆钮点击：只切换勾选，不触发拖出/双击
    var onToggleCheck: ((Int) -> Void)?
    /// 多选态点击 / ⌘+Click / ⇧+Click 手势
    var onCheckGesture: ((Int, NSEvent.ModifierFlags) -> Void)?

    /// 按下点（卡片坐标）与按下事件（起拖热点用）
    private var pressOrigin: CGPoint?
    private var pressEvent: NSEvent?
    private var dragStarted = false
    private var pendingCheckClickFlags: NSEvent.ModifierFlags?

    private var index: Int = 0
    private var currentRecordID: String?
    private var isSelectedCard = false
    private var checkOrder: Int?
    private var isBatchModeActive = false
    private var showsAllCheckboxes = false
    private var isHovered = false
    private var trackingArea: NSTrackingArea?

    private let thumbContainer = NSView()
    private let thumbImageView = NSImageView()
    private let editableBadge = NSView()
    private let editableLabel = NSTextField(labelWithString: "✎ 可重编")
    private let mediaBadge = NSView()
    private let mediaBadgeLabel = NSTextField(labelWithString: "")
    private let checkButton = SpotlightCheckButton()
    private let starButton = SpotlightStarButton()
    private let appLabel = NSTextField(labelWithString: "")
    private let metaLabel = NSTextField(labelWithString: "")
    private let snippetLabel = NSTextField(wrappingLabelWithString: "")

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = DesignTokens.Radius.lg

        buildSubviews()
        applyVisualState()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("HistoryCardView 只走代码创建") }

    private func buildSubviews() {
        thumbContainer.wantsLayer = true
        thumbContainer.layer?.cornerRadius = DesignTokens.Radius.sm
        thumbContainer.layer?.masksToBounds = true
        thumbContainer.layer?.borderWidth = 0.5
        thumbContainer.translatesAutoresizingMaskIntoConstraints = false
        addSubview(thumbContainer)

        thumbImageView.imageScaling = .scaleProportionallyUpOrDown
        thumbImageView.imageAlignment = .alignCenter
        thumbImageView.translatesAutoresizingMaskIntoConstraints = false
        thumbContainer.addSubview(thumbImageView)

        editableBadge.wantsLayer = true
        editableBadge.layer?.cornerRadius = 9
        editableBadge.layer?.borderWidth = 0.5
        editableBadge.layer?.backgroundColor = DesignTokens.capsuleDark.cgColor
        editableBadge.layer?.borderColor = NSColor.white.withAlphaComponent(0.22).cgColor
        editableBadge.translatesAutoresizingMaskIntoConstraints = false
        thumbContainer.addSubview(editableBadge)

        editableLabel.font = NSFont.systemFont(ofSize: 9.5, weight: .semibold)
        editableLabel.textColor = NSColor.white.withAlphaComponent(0.95)
        editableLabel.translatesAutoresizingMaskIntoConstraints = false
        editableBadge.addSubview(editableLabel)

        mediaBadge.wantsLayer = true
        mediaBadge.layer?.cornerRadius = 6
        mediaBadge.layer?.borderWidth = 0.5
        mediaBadge.layer?.backgroundColor = NSColor(srgbRed: 18/255.0, green: 18/255.0, blue: 22/255.0, alpha: 0.78).cgColor
        mediaBadge.layer?.borderColor = NSColor.white.withAlphaComponent(0.24).cgColor
        mediaBadge.isHidden = true
        mediaBadge.translatesAutoresizingMaskIntoConstraints = false
        thumbContainer.addSubview(mediaBadge)

        mediaBadgeLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .semibold)
        mediaBadgeLabel.textColor = NSColor.white.withAlphaComponent(0.96)
        mediaBadgeLabel.translatesAutoresizingMaskIntoConstraints = false
        mediaBadge.addSubview(mediaBadgeLabel)

        appLabel.font = NSFont.systemFont(ofSize: 12, weight: .semibold)
        appLabel.textColor = DesignTokens.label1
        appLabel.lineBreakMode = .byTruncatingTail
        appLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        appLabel.translatesAutoresizingMaskIntoConstraints = false
        addSubview(appLabel)

        metaLabel.font = DesignTokens.Font.monoDigit(10.5)
        metaLabel.textColor = DesignTokens.label3
        metaLabel.alignment = .right
        metaLabel.lineBreakMode = .byTruncatingHead
        metaLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        metaLabel.translatesAutoresizingMaskIntoConstraints = false
        addSubview(metaLabel)

        snippetLabel.maximumNumberOfLines = 2
        snippetLabel.lineBreakMode = .byTruncatingTail
        snippetLabel.cell?.truncatesLastVisibleLine = true
        snippetLabel.isSelectable = false
        snippetLabel.translatesAutoresizingMaskIntoConstraints = false
        addSubview(snippetLabel)

        // 勾选圆钮 & 星标按钮最后加：保证在缩略图之上（hitTest 优先命中）
        checkButton.translatesAutoresizingMaskIntoConstraints = false
        checkButton.onTap = { [weak self] in
            guard let self else { return }
            self.onToggleCheck?(self.index)
        }
        addSubview(checkButton)

        starButton.translatesAutoresizingMaskIntoConstraints = false
        starButton.onTap = { [weak self] in
            guard let self else { return }
            self.onToggleStar?(self.index)
        }
        addSubview(starButton)

        NSLayoutConstraint.activate([
            thumbContainer.topAnchor.constraint(equalTo: topAnchor, constant: 8),
            thumbContainer.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            thumbContainer.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            thumbContainer.heightAnchor.constraint(equalToConstant: 114),

            thumbImageView.topAnchor.constraint(equalTo: thumbContainer.topAnchor, constant: 2),
            thumbImageView.bottomAnchor.constraint(equalTo: thumbContainer.bottomAnchor, constant: -2),
            thumbImageView.leadingAnchor.constraint(equalTo: thumbContainer.leadingAnchor, constant: 2),
            thumbImageView.trailingAnchor.constraint(equalTo: thumbContainer.trailingAnchor, constant: -2),

            // 「✎ 可重编」置于左下角，与右下角 mediaBadge 对称，左上角让给勾选圆钮
            editableBadge.bottomAnchor.constraint(equalTo: thumbContainer.bottomAnchor, constant: -6),
            editableBadge.leadingAnchor.constraint(equalTo: thumbContainer.leadingAnchor, constant: 6),
            editableBadge.heightAnchor.constraint(equalToConstant: 18),

            editableLabel.leadingAnchor.constraint(equalTo: editableBadge.leadingAnchor, constant: 6),
            editableLabel.trailingAnchor.constraint(equalTo: editableBadge.trailingAnchor, constant: -6),
            editableLabel.centerYAnchor.constraint(equalTo: editableBadge.centerYAnchor),

            mediaBadge.trailingAnchor.constraint(equalTo: thumbContainer.trailingAnchor, constant: -6),
            mediaBadge.bottomAnchor.constraint(equalTo: thumbContainer.bottomAnchor, constant: -6),
            mediaBadge.heightAnchor.constraint(equalToConstant: 18),

            mediaBadgeLabel.leadingAnchor.constraint(equalTo: mediaBadge.leadingAnchor, constant: 6),
            mediaBadgeLabel.trailingAnchor.constraint(equalTo: mediaBadge.trailingAnchor, constant: -6),
            mediaBadgeLabel.centerYAnchor.constraint(equalTo: mediaBadge.centerYAnchor),

            appLabel.topAnchor.constraint(equalTo: thumbContainer.bottomAnchor, constant: 7),
            appLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 9),
            appLabel.trailingAnchor.constraint(lessThanOrEqualTo: metaLabel.leadingAnchor, constant: -6),

            metaLabel.centerYAnchor.constraint(equalTo: appLabel.centerYAnchor),
            metaLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -9),

            snippetLabel.topAnchor.constraint(equalTo: appLabel.bottomAnchor, constant: 3),
            snippetLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 9),
            snippetLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -9),
            snippetLabel.bottomAnchor.constraint(lessThanOrEqualTo: bottomAnchor, constant: -6),

            checkButton.topAnchor.constraint(equalTo: topAnchor, constant: 14),
            checkButton.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14),
            checkButton.widthAnchor.constraint(equalToConstant: 22),
            checkButton.heightAnchor.constraint(equalToConstant: 22),

            starButton.topAnchor.constraint(equalTo: topAnchor, constant: 14),
            starButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -14),
            starButton.widthAnchor.constraint(equalToConstant: 22),
            starButton.heightAnchor.constraint(equalToConstant: 22),
        ])
    }

    func configure(
        index: Int,
        match: HistorySearchMatch,
        metaText: String,
        thumbnail: NSImage?,
        isSelected: Bool,
        checkOrder: Int?,
        isBatchModeActive: Bool,
        showCheckboxes: Bool
    ) {
        self.index = index
        self.isSelectedCard = isSelected
        self.checkOrder = checkOrder
        self.isBatchModeActive = isBatchModeActive
        self.showsAllCheckboxes = showCheckboxes
        let record = match.record

        if currentRecordID != record.id {
            // 卡片复用：换了记录必须先清掉上一张图，否则异步补图会串图
            currentRecordID = record.id
            thumbImageView.image = thumbnail
        } else if thumbImageView.image == nil, let thumbnail {
            // 同一条记录：已有异步补上的图就保留，避免回退成占位
            thumbImageView.image = thumbnail
        }

        editableBadge.isHidden = !record.hasEditableAnnotations
        configureMediaBadge(for: record)
        checkButton.setCheckOrder(checkOrder)
        checkButton.setBatchModeActive(showsAllCheckboxes)
        checkButton.setCardHovered(isHovered)
        starButton.setStarred(record.isStarred)
        starButton.setCardHovered(isHovered)

        let sourceTitle = record.sourceApp?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let sourceTitle, !sourceTitle.isEmpty {
            appLabel.stringValue = sourceTitle
        } else if record.isMediaRecording {
            appLabel.stringValue = record.mediaKind == .gif ? "GIF 录制" : "屏幕录制"
        } else {
            appLabel.stringValue = "截图"
        }
        metaLabel.stringValue = metaText

        if let snippet = match.matchedSnippet, !snippet.isEmpty {
            snippetLabel.attributedStringValue = Self.highlightedSnippet(
                snippet,
                terms: match.matchedTerms
            )
        } else if let title = record.windowTitle?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !title.isEmpty {
            snippetLabel.attributedStringValue = NSAttributedString(
                string: title,
                attributes: [
                    .font: NSFont.systemFont(ofSize: 11.5),
                    .foregroundColor: DesignTokens.label3,
                ]
            )
        } else if record.isMediaRecording {
            let fallbackText = record.mediaFileURL?.lastPathComponent
                ?? (record.mediaKind == .gif ? "GIF 动图" : "MP4 录屏")
            snippetLabel.attributedStringValue = NSAttributedString(
                string: fallbackText,
                attributes: [
                    .font: NSFont.systemFont(ofSize: 11.5),
                    .foregroundColor: DesignTokens.label3,
                ]
            )
        } else {
            snippetLabel.attributedStringValue = NSAttributedString(
                string: "无识别文字",
                attributes: [
                    .font: NSFont.systemFont(ofSize: 11),
                    .foregroundColor: DesignTokens.label3,
                ]
            )
        }

        applyVisualState()
    }

    private func configureMediaBadge(for record: HistoryRecord) {
        guard record.isMediaRecording else {
            mediaBadge.isHidden = true
            return
        }
        mediaBadge.isHidden = false
        let fileExists = record.mediaFilePath.map { FileManager.default.fileExists(atPath: $0) } ?? false
        if !fileExists {
            mediaBadge.layer?.backgroundColor = NSColor(srgbRed: 0.45, green: 0.16, blue: 0.16, alpha: 0.84).cgColor
            mediaBadge.layer?.borderColor = NSColor.white.withAlphaComponent(0.28).cgColor
            mediaBadgeLabel.stringValue = record.mediaKind == .gif ? "GIF · 已移动" : "文件已移动"
            return
        }
        mediaBadge.layer?.backgroundColor = NSColor(srgbRed: 18/255.0, green: 18/255.0, blue: 22/255.0, alpha: 0.78).cgColor
        mediaBadge.layer?.borderColor = NSColor.white.withAlphaComponent(0.24).cgColor
        switch record.mediaKind {
        case .video:
            let durationText = RecordingGeometry.formatDuration(record.mediaDuration ?? 0)
            mediaBadgeLabel.stringValue = "▶ \(durationText)"
        case .gif:
            if let bytes = record.mediaFileSizeBytes, bytes > 0 {
                mediaBadgeLabel.stringValue = "GIF · \(RecordingGeometry.formatBytes(bytes))"
            } else {
                mediaBadgeLabel.stringValue = "GIF"
            }
        case .image:
            mediaBadge.isHidden = true
        }
    }

    func setSelected(_ selected: Bool) {
        guard isSelectedCard != selected else { return }
        isSelectedCard = selected
        applyVisualState()
    }

    func setCheckState(order: Int?, batchModeActive: Bool, showCheckboxes: Bool) {
        let wasChecked = (checkOrder != nil)
        let wasShowingCheckboxes = showsAllCheckboxes
        checkOrder = order
        isBatchModeActive = batchModeActive
        showsAllCheckboxes = showCheckboxes
        checkButton.setCheckOrder(order)
        checkButton.setBatchModeActive(showCheckboxes)
        if wasChecked != (order != nil) || wasShowingCheckboxes != showCheckboxes {
            applyVisualState()
        }
    }

    /// 面板收起时释放缩略图解码位图，避免常驻内存
    func clearThumbnail() {
        thumbImageView.image = nil
        currentRecordID = nil
    }

    /// 异步补图落到卡片：只有仍展示同一条记录时才换图（防止复用卡片串图）
    func updateThumbnail(_ image: NSImage, forRecordID id: String) {
        guard currentRecordID == id else { return }
        guard thumbImageView.image !== image else { return }
        thumbImageView.image = image
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        addCursorRect(bounds, cursor: .pointingHand)
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !isHidden else { return nil }
        let local = convert(point, from: superview)
        guard bounds.contains(local) else { return nil }
        if let hit = checkButton.hitTest(local) {
            return hit
        }
        if let hit = starButton.hitTest(local) {
            return hit
        }
        return self
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyVisualState()
    }

    override func mouseEntered(with event: NSEvent) {
        isHovered = true
        checkButton.setCardHovered(true)
        starButton.setCardHovered(true)
        if !isSelectedCard && checkOrder == nil { applyVisualState() }
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        checkButton.setCardHovered(false)
        starButton.setCardHovered(false)
        if !isSelectedCard && checkOrder == nil { applyVisualState() }
    }

    override func mouseDown(with event: NSEvent) {
        // 按下只记录起点：拖动判定推到 mouseDragged（拖出文件 / 勾选 / 单击选中 / 双击复制互不打架）
        pressOrigin = convert(event.locationInWindow, from: nil)
        pressEvent = event
        dragStarted = false

        let flags = event.modifierFlags.intersection([.command, .shift, .option, .control])
        let isCheckGesture = isBatchModeActive || flags.contains(.command) || flags.contains(.shift)
        if isCheckGesture {
            pendingCheckClickFlags = flags
            return
        }

        pendingCheckClickFlags = nil
        if event.clickCount >= 2 {
            onDoubleClick?(index)
        } else {
            onSelect?(index)
        }
    }

    override func mouseDragged(with event: NSEvent) {
        guard let origin = pressOrigin, let startEvent = pressEvent, !dragStarted else { return }
        let current = convert(event.locationInWindow, from: nil)
        guard hypot(current.x - origin.x, current.y - origin.y) >= Self.dragThreshold else { return }
        dragStarted = true
        pendingCheckClickFlags = nil
        // 交给面板：它知道当前记录与它的原图文件路径（UI 层不直连 HistoryStore）
        onBeginDrag?(index, startEvent, self)
    }

    override func mouseUp(with event: NSEvent) {
        if !dragStarted, let flags = pendingCheckClickFlags {
            let local = convert(event.locationInWindow, from: nil)
            if bounds.contains(local) {
                onCheckGesture?(index, flags)
            }
        }
        pressOrigin = nil
        pressEvent = nil
        dragStarted = false
        pendingCheckClickFlags = nil
        super.mouseUp(with: event)
    }

    override func rightMouseDown(with event: NSEvent) {
        onRightClick?(index, event, self)
    }

    private func applyVisualState() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            if checkOrder != nil {
                layer?.backgroundColor = NSColor(srgbRed: 0.89, green: 0.95, blue: 1.0, alpha: 0.94).cgColor
                layer?.borderWidth = 1.5
                layer?.borderColor = DesignTokens.accent.cgColor
            } else if isSelectedCard && !showsAllCheckboxes {
                layer?.backgroundColor = NSColor(srgbRed: 0.92, green: 0.965, blue: 1.0, alpha: 0.86).cgColor
                layer?.borderWidth = 1.5
                layer?.borderColor = DesignTokens.accent.cgColor
            } else if isSelectedCard && showsAllCheckboxes {
                layer?.backgroundColor = NSColor(white: 1.0, alpha: 0.86).cgColor
                layer?.borderWidth = 1.0
                layer?.borderColor = NSColor.black.withAlphaComponent(0.18).cgColor
            } else if isHovered {
                layer?.backgroundColor = NSColor(white: 1.0, alpha: 0.84).cgColor
                layer?.borderWidth = 0.5
                layer?.borderColor = NSColor.black.withAlphaComponent(0.10).cgColor
            } else {
                layer?.backgroundColor = NSColor(white: 1.0, alpha: 0.68).cgColor
                layer?.borderWidth = 0.5
                layer?.borderColor = NSColor.black.withAlphaComponent(0.07).cgColor
            }

            thumbContainer.layer?.backgroundColor = NSColor(white: 0.965, alpha: 0.88).cgColor
            thumbContainer.layer?.borderColor = NSColor.black.withAlphaComponent(0.06).cgColor
        }
    }

    private static func highlightedSnippet(_ snippet: String, terms: [String]) -> NSAttributedString {
        let baseFont = NSFont.systemFont(ofSize: 11.5, weight: .regular)
        let highlightFont = NSFont.systemFont(ofSize: 11.5, weight: .semibold)
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = 1.5
        paragraph.lineBreakMode = .byTruncatingTail

        let attributed = NSMutableAttributedString(
            string: snippet,
            attributes: [
                .font: baseFont,
                .foregroundColor: DesignTokens.label2,
                .paragraphStyle: paragraph,
            ]
        )

        let nsText = snippet as NSString
        let fullLength = nsText.length
        for term in terms where !term.isEmpty {
            var searchRange = NSRange(location: 0, length: fullLength)
            while searchRange.location < fullLength {
                let found = nsText.range(
                    of: term,
                    options: [.caseInsensitive, .diacriticInsensitive],
                    range: searchRange
                )
                guard found.location != NSNotFound, found.length > 0 else { break }
                attributed.addAttributes([
                    .font: highlightFont,
                    .foregroundColor: DesignTokens.accent,
                    .backgroundColor: DesignTokens.accentSoft,
                ], range: found)
                let nextLoc = found.location + found.length
                searchRange = NSRange(location: nextLoc, length: fullLength - nextLoc)
            }
        }
        return attributed
    }
}
