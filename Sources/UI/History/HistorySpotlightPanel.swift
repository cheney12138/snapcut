import AppKit
import Carbon.HIToolbox

/// Apple Liquid Glass Spotlight 风格视觉记忆速搜浮窗（T2.3）
///
/// 设计要点：
/// - 零外部直连：不 import Vision / ScreenCaptureKit，也不直连 HistoryStore，所有数据与动作经 Callbacks 注入；
/// - 明暗自适应：面板不钉暗色外观，采用 `DesignTokens.Mat.liquidGlass(..., style: .clear)`（macOS 26 原生液态玻璃 / macOS 15 自动回落 `AdaptiveGlassView`）；
/// - 焦点严谨：采用 `.nonactivatingPanel` 不激活主应用（避免连带把后台设置窗拉到台前），呼出前记录 `previousApp`（含 PID）并聚焦搜索框即刻盲打；退场时仅在主应用确实被激活且存在外部 `previousApp` 时归还焦点（`onReopenEdit` 等场景例外）；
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

    enum Spec {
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
        static let thumbMaxSide: CGFloat = 260
        /// 胶囊栏最多展示的高频来源 App 个数
        static let maxAppChips: Int = 6
        /// 星标快捷键在设置里尚未注册时的产品约定回落（Wave 2 会写进 AppSettings 默认表）
        static let toggleStarFallbackCombo: String = "cmd+s"
        /// 删除当前选中卡片的快捷键（设置里尚未注册 delete 时的产品约定回落）
        static let deleteFallbackCombo: String = "cmd+delete"
    }

    // MARK: - 状态

    var callbacks: Callbacks?
    var panel: SpotlightPanelWindow?
    var outerShadowView: OuterShadowView?
    var panelRoot: NSView?
    var contentHost: NSView?

    var modeSegment: SpotlightModeSegmentedControl!
    var searchIconLeadingToSegment: NSLayoutConstraint?
    var searchIconLeadingToBar: NSLayoutConstraint?
    var searchField: NSTextField!
    var countBadgeView: SpotlightBadgeView!
    var countLabel: NSTextField!
    var clearButton: SpotlightIconButton!
    var batchModeButton: SpotlightBatchModeButton!
    var closeButton: SpotlightIconButton!
    var filterBar: SpotlightFilterBarView!
    var scrollView: NSScrollView!
    var gridDocumentView: SpotlightFlippedView!
    var textSplitView: TextClipboardSplitView!
    var emptyStateView: SpotlightEmptyStateView!

    var footerReopenButton: SpotlightActionButton!
    var footerPinButton: SpotlightActionButton!
    var footerCopyTextButton: SpotlightActionButton!
    var footerActionDivider: NSView!
    var footerCleanButton: SpotlightActionButton!
    var footerView: NSView!
    var hintsStack: NSStackView?
    var currentHintMode: FooterHintMode?
    var actionsStack: NSStackView!
    var batchFooterView: NSView!
    var batchStatusLabel: NSTextField!
    var batchSelectAllButton: SpotlightActionButton!
    var batchClearButton: SpotlightActionButton!
    var batchDragButton: SpotlightBatchDragButton!
    var batchDeleteButton: SpotlightActionButton!
    var batchDoneButton: SpotlightActionButton!

    var activeTab: TabMode = .visual
    var allRecords: [HistoryRecord] = []
    var matches: [HistorySearchMatch] = []
    /// 胶囊栏选中的精确来源 App（与搜索框 `@App` 叠加，等效条件取交集）
    var activeSourceApp: String?
    /// 胶囊栏「★ 星标」开关（与 `@star` 叠加）
    var starredChipActive = false
    /// 胶囊栏「录屏」开关（与 `@rec` 叠加）
    var recordingsChipActive = false
    var selectedIndex: Int?

    /// 文本历史数据与独立胶囊过滤态
    var allTextRecords: [TextClipboardRecord] = []
    var textMatches: [TextClipboardSearchMatch] = []
    var selectedTextIndex: Int?
    var textActiveSourceApp: String?
    var textStarredChipActive = false
    var textActiveKind: TextClipboardKind?
    var lastCrossTabVisualHitCount = 0
    /// 批量勾选记录 ID（按勾选先后保序，跨搜索词/筛选胶囊保留）
    var checkedRecordOrder: [String] = []
    /// 显式多选模式开关（开启后卡片点击任意位置即可切换勾选）
    var isBatchSelectMode = false
    /// 上一次勾选的锚点记录 ID（供 ⇧+Click 连续范围勾选）
    var lastCheckedAnchorID: String?
    /// 当前布局周期算出的单卡宽度（供纯数学 O(1) 计算任意卡片 frame）
    var currentGridCardWidth: CGFloat = floor(
        (Spec.panelWidth - Spec.gridPaddingH * 2 - Spec.gridGapH * CGFloat(Spec.columns - 1)) / CGFloat(Spec.columns)
    )
    /// 当前挂载并展示中的可见 + 缓冲卡片
    var activeCardsByIndex: [Int: HistoryCardView] = [:]
    /// 已回收可复用的离屏卡片
    var reusableCardPool: [HistoryCardView] = []
    /// 录屏文件存在性缓存（按路径缓存，避免滑动复用时反复 syscall）
    var mediaFileExistsCache: [String: Bool] = [:]
    var thumbnailCache: [String: NSImage] = [:]
    /// 按需缩略图增量加载状态（仅请求可视 + 上下 2 行预取窗口）
    var inFlightThumbnailIDs: Set<String> = []
    var thumbnailLoadTasks: [String: Task<Void, Never>] = [:]
    var pendingThumbnailRecords: [HistoryRecord] = []
    var isGridLiveScrolling = false
    var isUpdatingGridLayout = false

    nonisolated(unsafe) var gridBoundsObserver: NSObjectProtocol?
    nonisolated(unsafe) var gridWillLiveScrollObserver: NSObjectProtocol?
    nonisolated(unsafe) var gridDidEndLiveScrollObserver: NSObjectProtocol?

    var isPresented = false
    var isContextMenuOpen = false
    /// 卡片拖出会话进行中：挂起「失焦/外部点击自动关闭」，否则一拖出面板就没了
    var isDragSuspended = false
    /// 拖放结束后的失焦保护宽限期，防止目标 App 抢焦点触发自动关闭
    var dragResignGraceUntil: Date = .distantPast
    var presentationEpoch = 0
    var previousApp: NSRunningApplication?
    var previousAppPID: Int?
    var keyMonitor: Any?
    var globalMouseMonitor: Any?
    var localMouseMonitor: Any?
    var resignActiveObserver: NSObjectProtocol?

    static let dateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "MM-dd HH:mm"
        return formatter
    }()

    override init() {
        super.init()
    }

    deinit {
        if let gridBoundsObserver {
            NotificationCenter.default.removeObserver(gridBoundsObserver)
        }
        if let gridWillLiveScrollObserver {
            NotificationCenter.default.removeObserver(gridWillLiveScrollObserver)
        }
        if let gridDidEndLiveScrollObserver {
            NotificationCenter.default.removeObserver(gridDidEndLiveScrollObserver)
        }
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

    enum FooterHintMode: Equatable {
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
        panel.ignoresMouseEvents = false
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
        mediaFileExistsCache.removeAll(keepingCapacity: true)
        // 只剔除已不存在记录的失效缩略图，其余保留（上一轮的图直接复用，免二次解码）
        let validIDs = Set(allRecords.map(\.id))
        thumbnailCache = thumbnailCache.filter { validIDs.contains($0.key) }

        modeSegment.setMode(activeTab, animated: false)
        modeSegment.setCrossTabHitCounts(visual: nil, text: nil)
        textSplitView?.resetTransientJSONViewState()
        updateSearchPlaceholder()
        applySearch(query: "", preferredRecordID: nil, preserveScroll: false)

        installEventMonitors()

        let activeEpoch = presentationEpoch
        let presentPanelNow: @MainActor () -> Void = { [weak self] in
            guard let self, self.isPresented, self.presentationEpoch == activeEpoch, let panel = self.panel else {
                return
            }
            panel.orderFrontRegardless()
            panel.makeKeyAndOrderFront(nil)
            self.focusSearchField()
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
        }

        // 首屏防闪白栅栏：日常 99% 命中热缓存直接 0ms 弹出；
        // 仅当极少数冷启动/特殊筛选导致首屏前 6 张有缺失时，最多等 45ms 并发填图后再优雅淡入
        let missingFirstScreen: [HistoryRecord] = (activeTab == .visual)
            ? matches.prefix(Spec.columns * 2).map(\.record).filter { thumbnailCache[$0.id] == nil }
            : []

        if missingFirstScreen.isEmpty {
            presentPanelNow()
        } else {
            Task { @MainActor [weak self] in
                guard let self else { return }
                var didPresent = false
                let timeoutTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: 45_000_000)
                    guard !Task.isCancelled, self != nil, !didPresent else { return }
                    didPresent = true
                    presentPanelNow()
                }
                await withTaskGroup(of: Void.self) { group in
                    for record in missingFirstScreen {
                        group.addTask { [weak self] in
                            await self?.loadAndApplyThumbnail(record, epoch: activeEpoch)
                        }
                    }
                    await group.waitForAll()
                }
                timeoutTask.cancel()
                if !didPresent {
                    didPresent = true
                    presentPanelNow()
                }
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
        mediaFileExistsCache.removeAll(keepingCapacity: true)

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

    func ensurePanelBuilt() {
        guard panel == nil else { return }

        let m = Spec.shadowMargin
        let initialSize = NSSize(width: Spec.panelWidth + m * 2, height: Spec.panelHeight + m * 2)

        let window = SpotlightPanelWindow(
            contentRect: NSRect(origin: .zero, size: initialSize),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        window.becomesKeyOnlyIfNeeded = false
        window.hidesOnDeactivate = false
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

    func buildContentHierarchy(in container: NSView) {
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

        // 2) 中央 3 列滚动网格区（纯硬件 layer-backed 路径 + 滚动生命周期监听）
        let scroll = NSScrollView()
        scroll.wantsLayer = true
        scroll.layerContentsRedrawPolicy = .onSetNeedsDisplay
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = false
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        scroll.borderType = .noBorder
        scroll.contentView.wantsLayer = true
        scroll.contentView.layerContentsRedrawPolicy = .onSetNeedsDisplay
        scroll.contentView.postsBoundsChangedNotifications = true
        scroll.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(scroll)
        scrollView = scroll

        let doc = SpotlightFlippedView(frame: NSRect(x: 0, y: 0, width: Spec.panelWidth, height: 300))
        scroll.documentView = doc
        gridDocumentView = doc
        installGridScrollObservers()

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

    func rebuildHintsIfNeeded(mode: FooterHintMode, force: Bool = false) {
        guard force || currentHintMode != mode else { return }
        currentHintMode = mode
        rebuildHintsStack(for: mode)
    }

    func rebuildHintsStack(for mode: FooterHintMode) {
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

    func buildHintsStack(for mode: FooterHintMode) -> NSStackView {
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

    func updateShadowPaths(for cardSize: NSSize) {
        panel?.contentView?.layoutSubtreeIfNeeded()
        outerShadowView?.refreshGeometry()
    }

    // MARK: - 屏幕定位与尺寸

    func computePanelFrame() -> NSRect {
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


    // MARK: - 焦点与退场

    func focusSearchField() {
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

    func focusSearchFieldKeepingCursor() {
        guard let panel else { return }
        if panel.firstResponder !== searchField.currentEditor() {
            focusSearchField()
        }
    }

    func capturePreviousApplication() {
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

    func restoreFocusToPreviousApp() {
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

        guard NSApp.isActive, let target else { return }
        _ = target.activate()
    }

    func dismissInternal(restoreFocus: Bool, notifyDismiss: Bool, animated: Bool = true) {
        guard isPresented || (panel?.isVisible ?? false) else { return }
        isPresented = false
        isContextMenuOpen = false
        isDragSuspended = false
        isGridLiveScrolling = false
        dragResignGraceUntil = .distantPast
        checkedRecordOrder = []
        isBatchSelectMode = false
        lastCheckedAnchorID = nil
        presentationEpoch += 1
        let epoch = presentationEpoch

        cancelAllThumbnailLoads()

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

        // 退场瞬间立即透传鼠标事件，避免淡出期间拦住底层窗口点击
        panel.ignoresMouseEvents = true

        let releaseTransientResources: @MainActor () -> Void = { [weak self] in
            guard let self else { return }
            self.thumbnailCache.removeAll(keepingCapacity: false)
            self.mediaFileExistsCache.removeAll(keepingCapacity: false)
            self.cancelAllThumbnailLoads()
            for card in self.activeCardsByIndex.values {
                card.prepareForReuse()
                self.reusableCardPool.append(card)
            }
            self.activeCardsByIndex.removeAll(keepingCapacity: false)
            for card in self.reusableCardPool {
                card.clearThumbnail()
            }
            if self.reusableCardPool.count > 15 {
                for card in self.reusableCardPool[15...] {
                    card.removeFromSuperview()
                }
                self.reusableCardPool.removeSubrange(15...)
            }
        }

        if !animated {
            panel.alphaValue = 0
            panel.orderOut(nil)
            releaseTransientResources()
        } else {
            if panel.isKeyWindow {
                panel.resignKey()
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
                    releaseTransientResources()
                }
            })
        }

        if notifyDismiss {
            callbacks?.onDismiss?()
        }
        Log.event(.history, "spotlight.dismiss", ["restoreFocus": "\(restoreFocus)"])
    }

    // MARK: - 文案格式化

    static func formatMetaLine(for record: HistoryRecord) -> String {
        let rel = relativeTime(from: record.createdAt)
        return "\(rel) · \(record.width)×\(record.height)"
    }

    static func relativeTime(from date: Date, now: Date = Date()) -> String {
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

