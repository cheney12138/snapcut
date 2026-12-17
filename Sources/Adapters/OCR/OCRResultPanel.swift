import AppKit
import Carbon.HIToolbox

/// OCR 结果浮层（Apple Live Text / Spotlight 卡片风格）：
///
/// - 窗口层级 `screenSaver + 3`，严格高于工具栏与 Tooltip，绝不被工具栏腰斩遮挡；
/// - 智能避让 `avoidRect`（工具栏真实可视矩形）：矮选区顺排在工具栏下方 10pt（空间不足翻选区上方），
///   高选区保证底缘高于工具栏顶缘 12pt 以上，顶部标题栏支持拖拽挪开对照原文；
/// - 顶部「图标 + 识别结果 + 字数角标 + 右上角 ×」，中间舒适行距可编辑滚动正文，底部「左侧快捷提示 + 右侧复制文字主按钮」；
/// - `⌘C` 复制当前选中段（未选中则复制全文），`↩` / 点击「复制文字」复制全文并关闭，`Esc` / `×` 关闭。
@MainActor
enum OCRResultPanel {
    fileprivate static var controller: OCRPanelController?

    static var isPresented: Bool { controller != nil }

    static func dismissIfPresented() {
        controller?.close()
    }

    static func present(
        text: String,
        nearGlobalRect rect: CGRect,
        on screen: NSScreen,
        avoidRect: CGRect? = nil,
        autoTranslate: Bool = false
    ) {
        present(
            result: StructuredOCRResult(
                plainText: text,
                qrCodes: [],
                markdownTable: nil,
                tableRowCount: 0,
                tableColumnCount: 0
            ),
            nearGlobalRect: rect,
            on: screen,
            avoidRect: avoidRect,
            autoTranslate: autoTranslate
        )
    }

    static func present(
        result: StructuredOCRResult,
        nearGlobalRect rect: CGRect,
        on screen: NSScreen,
        avoidRect: CGRect? = nil,
        autoTranslate: Bool = false
    ) {
        controller?.close()
        let newController = OCRPanelController(
            result: result,
            nearGlobalRect: rect,
            on: screen,
            avoidRect: avoidRect
        )
        controller = newController
        newController.present(autoTranslate: autoTranslate)
    }
}

private final class OCRResultPanelWindow: NSPanel {
    override var canBecomeKey: Bool { true }
}

/// 语义结构成立时才存在的两种视图（无结构走纯文本老路，不出现切换胶囊）
private enum OCRViewMode: String {
    case formatted
    case markdown
}

@MainActor
private final class OCRPanelController: NSObject, NSTextViewDelegate {
    private static let screenMargin: CGFloat = 12
    private static let headerHeight: CGFloat = 38
    /// 二维码内卡行高：42pt 卡片 + 上下各 8pt 呼吸
    private static let qrBarHeight: CGFloat = 58
    private static let qrCardHeight: CGFloat = 42
    private static let footerHeight: CGFloat = 46
    /// `OuterShadowView` 双层光学投影留白：窗口 = 视觉卡片外扩该尺寸，卡片本体位置 100% 不变
    private static let shadowMargin: CGFloat = 18
    private static let bodyFont = NSFont.systemFont(ofSize: 13.5, weight: .regular)
    private static let bodyLineSpacing: CGFloat = 4.5
    /// 富文本（尤其带表格）需要更宽版面：上限 640pt
    private static let richMaxWidth: CGFloat = 640
    /// 带表格时的最小宽度，保证一列数字不至于挤成两行，且底栏三按钮（「已复制表格」+「复制 Markdown」+「复制排版」）与提示文案有充足留白
    private static let richTableMinWidth: CGFloat = 560
    /// 4 列以上宽表的面板宽度上限 / 最小可读宽度（宽度不足时每格反复折行可读性极差）。
    private static let wideTableMaxWidth: CGFloat = 680
    private static let wideTableMinWidth: CGFloat = 560

    private let panel: OCRResultPanelWindow
    private let textView: NSTextView
    private let scrollView: NSScrollView
    /// Markdown 态的极轻代码底衬（排版态隐藏）
    private let codeBackdrop: OCRGlassInnerCardView?
    private let result: StructuredOCRResult
    private let primaryQR: DetectedQRCode?
    private let isTextEmpty: Bool
    private let hasOnlyQR: Bool
    private let titleLabel: NSTextField
    private let countLabel: NSTextField
    private let originalCountText: String
    private let originalHintText: String
    private let shortcutHint: NSTextField
    private let copyButton: OCRPrimaryButton
    private let modeButton: OCRSecondaryButton?
    private let markdownTableButton: OCRSecondaryButton?
    private let tsvButton: OCRSecondaryButton?
    private let translateButton: OCRSecondaryButton?
    private let canCopyTSV: Bool
    private var tsvFeedbackTask: Task<Void, Never>?
    private let segment: OCRViewModeSegment?
    /// 语义文档（OCR-A 解析产物）：非 nil 且块非空才提供「排版 / Markdown」双视图
    private let document: OCRDocument?
    private let hasRichDocument: Bool
    private var mode: OCRViewMode
    /// 用户改过的内容（未改过时始终按 document 重新渲染，保证导出最纯净）
    private var formattedCache: NSAttributedString?
    private var markdownCache: NSAttributedString?
    private var plainOriginalCache: NSAttributedString?
    private var hasEditedFormatted = false
    private var hasEditedMarkdown = false
    /// 离线翻译缓存（按原文与目标语种命中时 0ms 切换）
    private struct CachedTranslation {
        let sourceText: String
        let targetLanguage: String
        let result: OfflineTranslationResult
        var editedText: String?
    }
    private var cachedTranslation: CachedTranslation?
    private var isShowingTranslation = false
    private var isTranslating = false
    private var translationTask: Task<Void, Never>?
    /// 程序写入正文时抑制脏状态误判
    private var isApplyingContent = false
    private var keyMonitor: Any?

    init(result: StructuredOCRResult, nearGlobalRect rect: CGRect, on screen: NSScreen, avoidRect: CGRect?) {
        self.result = result
        self.primaryQR = result.qrCodes.first(where: { $0.isOpenableURL }) ?? result.qrCodes.first
        self.isTextEmpty = result.plainText.isEmpty
        self.hasOnlyQR = result.plainText.isEmpty && !result.qrCodes.isEmpty

        let document = result.document
        // 契约闸门：hasRichStructure 为真且确有可渲染的块才启用双视图；
        // 旧链路（仅 markdownTable、document 为 nil）保持原纯文本面板零回归
        let hasRichDocument = result.hasRichStructure && !(document?.blocks.isEmpty ?? true)
        self.document = document
        self.hasRichDocument = hasRichDocument
        self.mode = .formatted

        let placement = Self.computeFrame(for: result, selection: rect, on: screen, avoidRect: avoidRect)
        // 窗口 frame = 视觉卡片 + 四周 shadowMargin（双层投影留白）；卡片本体位置 / 尺寸完全不变
        let frame = placement
        let shadowMargin = Self.shadowMargin
        let cardSize = NSSize(
            width: max(160, frame.width - shadowMargin * 2),
            height: max(80, frame.height - shadowMargin * 2)
        )

        let panel = OCRResultPanelWindow(
            contentRect: frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.appearance = NSAppearance(named: .aqua)
        // 严格高于 OverlayWindow (.screenSaver)、ToolbarPanel (+1) 与 Tooltip (+2)，绝不被工具栏压切
        panel.level = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue + 3)
        // 阴影交给 OuterShadowView 的双层光学投影（贴边接触影 + 柔散环境影），窗口自带的方框阴影不要
        panel.hasShadow = false
        panel.ignoresMouseEvents = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]

        // 0) 外框：卡片外一圈透明投影留白，落在这圈留白上的鼠标全部透传给桌面
        let outer = OCRPanelOuterView(frame: NSRect(origin: .zero, size: frame.size))
        outer.wantsLayer = true

        let shadowHost = OuterShadowView(
            spec: .spotlight,
            margin: shadowMargin,
            cornerRadius: DesignTokens.Radius.xl
        )
        shadowHost.translatesAutoresizingMaskIntoConstraints = false
        outer.addSubview(shadowHost)

        // 视觉卡片本体矩形（用于外留白区的鼠标透传判定）
        let cardRoot = NSView()
        cardRoot.wantsLayer = true
        cardRoot.translatesAutoresizingMaskIntoConstraints = false
        outer.addSubview(cardRoot)
        outer.cardRootView = cardRoot

        // 均衡高可读磨砂玻璃（宽半径 .popover 模糊 + 0.64 冷白面纱）：彻底化开底层密集文字，消除 .clear 重影，同时保留玻璃通透感
        let glassSurface = DesignTokens.Mat.frostedContentGlass(
            cornerRadius: DesignTokens.Radius.xl,
            tintAlpha: 0.64
        )
        let glassHost = glassSurface.hostView
        glassHost.translatesAutoresizingMaskIntoConstraints = false
        cardRoot.addSubview(glassHost)

        // 内容独立宿主（盖在玻璃之上，显式锁定 .aqua 与磨砂亮底成对解析深墨文字）
        let card = NSView()
        card.wantsLayer = true
        card.appearance = NSAppearance(named: .aqua)
        card.translatesAutoresizingMaskIntoConstraints = false
        cardRoot.addSubview(card)

        NSLayoutConstraint.activate([
            shadowHost.leadingAnchor.constraint(equalTo: outer.leadingAnchor),
            shadowHost.trailingAnchor.constraint(equalTo: outer.trailingAnchor),
            shadowHost.topAnchor.constraint(equalTo: outer.topAnchor),
            shadowHost.bottomAnchor.constraint(equalTo: outer.bottomAnchor),

            cardRoot.leadingAnchor.constraint(equalTo: outer.leadingAnchor, constant: shadowMargin),
            cardRoot.trailingAnchor.constraint(equalTo: outer.trailingAnchor, constant: -shadowMargin),
            cardRoot.topAnchor.constraint(equalTo: outer.topAnchor, constant: shadowMargin),
            cardRoot.bottomAnchor.constraint(equalTo: outer.bottomAnchor, constant: -shadowMargin),

            glassHost.leadingAnchor.constraint(equalTo: cardRoot.leadingAnchor),
            glassHost.trailingAnchor.constraint(equalTo: cardRoot.trailingAnchor),
            glassHost.topAnchor.constraint(equalTo: cardRoot.topAnchor),
            glassHost.bottomAnchor.constraint(equalTo: cardRoot.bottomAnchor),

            card.leadingAnchor.constraint(equalTo: cardRoot.leadingAnchor),
            card.trailingAnchor.constraint(equalTo: cardRoot.trailingAnchor),
            card.topAnchor.constraint(equalTo: cardRoot.topAnchor),
            card.bottomAnchor.constraint(equalTo: cardRoot.bottomAnchor),
        ])

        // 1) 顶部拖拽标题栏：[图标 + 识别结果 + 字数/二维码角标] ··· [×]
        let headerBar = OCRHeaderDragView()
        headerBar.translatesAutoresizingMaskIntoConstraints = false

        let iconView = NSImageView()
        iconView.image = TBIcon.symbolImage(
            named: hasOnlyQR ? "qrcode.viewfinder" : "text.viewfinder",
            pointSize: 13,
            weight: .medium,
            hierarchical: true
        )
        iconView.contentTintColor = DesignTokens.accent
        iconView.translatesAutoresizingMaskIntoConstraints = false

        let titleLabel = NSTextField(labelWithString: "识别结果")
        titleLabel.font = NSFont.systemFont(ofSize: 12.5, weight: .semibold)
        titleLabel.textColor = DesignTokens.label1
        titleLabel.translatesAutoresizingMaskIntoConstraints = false

        let countText: String
        if hasOnlyQR {
            countText = result.qrCodes.count > 1 ? "\(result.qrCodes.count) 个二维码" : "二维码"
        } else if isTextEmpty {
            countText = "无文字"
        } else {
            countText = "\(result.plainText.count) 字"
        }
        let countLabel = NSTextField(labelWithString: countText)
        countLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        countLabel.textColor = DesignTokens.label3
        countLabel.lineBreakMode = .byTruncatingTail
        countLabel.translatesAutoresizingMaskIntoConstraints = false

        let closeBtn = OCRCloseButton()
        closeBtn.translatesAutoresizingMaskIntoConstraints = false

        // 视图切换胶囊：紧贴关闭按钮左侧 10pt（标题栏右侧），仅在语义结构成立时出现
        let segment: OCRViewModeSegment? = hasRichDocument ? OCRViewModeSegment() : nil
        if let segment {
            segment.translatesAutoresizingMaskIntoConstraints = false
            headerBar.addSubview(segment)
        }

        headerBar.addSubview(iconView)
        headerBar.addSubview(titleLabel)
        headerBar.addSubview(countLabel)
        headerBar.addSubview(closeBtn)

        let topDivider = OCRHairlineView()
        topDivider.translatesAutoresizingMaskIntoConstraints = false

        // 2) 正文滚动区（舒适行距、可局部选词、可编辑修订；仅二维码无文字时不占位）
        let scrollView = NSScrollView()
        scrollView.drawsBackground = false
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.scrollerStyle = .overlay
        scrollView.borderType = .noBorder
        scrollView.translatesAutoresizingMaskIntoConstraints = false

        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = Self.bodyLineSpacing
        paragraph.lineBreakMode = .byWordWrapping

        let textView = NSTextView(frame: NSRect(x: 0, y: 0, width: max(100, cardSize.width - 28), height: 60))
        textView.autoresizingMask = [.width]
        textView.drawsBackground = false
        // 富文本模式才能承接 NSTextList / NSTextTable 的段落样式（纯文本会直接被抹平）
        textView.isRichText = hasRichDocument
        textView.font = Self.bodyFont
        textView.defaultParagraphStyle = paragraph
        textView.typingAttributes = [
            .font: Self.bodyFont,
            .foregroundColor: DesignTokens.label1,
            .paragraphStyle: paragraph,
        ]
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.minSize = NSSize(width: 0, height: 34)
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.textContainerInset = NSSize(width: 2, height: 8)
        textView.textContainer?.widthTracksTextView = true
        if isTextEmpty {
            textView.string = "未识别到可提取的文字内容"
            textView.textColor = DesignTokens.label3
            textView.isEditable = false
        } else if hasRichDocument, let document {
            textView.textStorage?.setAttributedString(OCRDocumentRenderer.render(document))
            textView.isEditable = true
        } else {
            textView.textStorage?.setAttributedString(NSAttributedString(string: result.plainText, attributes: [
                .font: Self.bodyFont,
                .foregroundColor: DesignTokens.label1,
                .paragraphStyle: paragraph,
            ]))
            textView.isEditable = true
        }
        textView.isSelectable = true
        scrollView.documentView = textView

        // 「Markdown」态才出现的极轻代码底衬（排版态 alpha 0，完全通透无底框）
        let codeBackdrop: OCRGlassInnerCardView? = hasOnlyQR
            ? nil
            : OCRGlassInnerCardView(cornerRadius: 10, fillAlpha: 0.04)
        // 初始态是「排版」：底衬必须先隐形，否则一打开就带一层底框
        codeBackdrop?.alphaValue = 0

        let bottomDivider = OCRHairlineView()
        bottomDivider.translatesAutoresizingMaskIntoConstraints = false

        // 3) 底部操作栏：左侧克制快捷键提示 + 富文本双按钮（次要格式 + 当前格式主按钮）
        let canCopyTSV = result.hasTable && !(result.tsvText?.isEmpty ?? true)
        let hintText: String
        if hasRichDocument {
            hintText = "↩ 复制  ·  ⌘M 切视图  ·  ⌘L 翻译  ·  Esc"
        } else {
            hintText = isTextEmpty ? "Esc" : "↩ 复制  ·  ⌘L 翻译  ·  Esc"
        }
        let shortcutHint = NSTextField(labelWithString: hintText)
        shortcutHint.font = NSFont.systemFont(ofSize: 11, weight: .regular)
        shortcutHint.textColor = DesignTokens.label3
        shortcutHint.lineBreakMode = .byTruncatingTail
        // 提示文案不得被压缩截断（需要真正缺地方时才让位，而不是一有按钮就截）
        shortcutHint.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
        shortcutHint.setContentHuggingPriority(.defaultLow, for: .horizontal)
        shortcutHint.translatesAutoresizingMaskIntoConstraints = false

        let copyButton: OCRPrimaryButton
        let modeButton: OCRSecondaryButton?
        let markdownTableButton: OCRSecondaryButton?
        if hasRichDocument {
            // 默认「排版」态：主按钮复制排版，次按钮复制 Markdown（切到 Markdown 后互换）
            copyButton = OCRPrimaryButton(title: "复制排版", symbol: "doc.on.doc")
            modeButton = OCRSecondaryButton(title: "复制 Markdown", symbol: "doc.plaintext", height: 28)
            markdownTableButton = nil
        } else {
            copyButton = OCRPrimaryButton(
                title: isTextEmpty ? "关闭" : "复制文字",
                symbol: isTextEmpty ? nil : "doc.on.doc"
            )
            modeButton = nil
            if result.markdownTable != nil {
                let btn = OCRSecondaryButton(title: "复制 Markdown 表格", symbol: "tablecells", height: 28)
                btn.toolTip = "\(result.tableRowCount) 行 × \(result.tableColumnCount) 列 Markdown 表格"
                markdownTableButton = btn
            } else {
                markdownTableButton = nil
            }
        }
        let tsvButton: OCRSecondaryButton? = canCopyTSV
            ? OCRSecondaryButton(title: "复制表格", symbol: "tablecells", height: 28)
            : nil
        if let tsvButton {
            let rows = max(result.tableRowCount, document?.primaryTableDimensions?.rows ?? 0)
            let cols = max(result.tableColumnCount, document?.primaryTableDimensions?.columns ?? 0)
            tsvButton.toolTip = rows > 0 && cols > 0
                ? "复制表格数据（\(rows) 行 × \(cols) 列），⌘V 可直接粘进 Excel / 飞书 / Numbers"
                : "复制表格数据，⌘V 可直接粘进 Excel / 飞书 / Numbers"
        }
        let translateButton: OCRSecondaryButton? = isTextEmpty
            ? nil
            : OCRSecondaryButton(title: "翻译", symbol: "translate", height: 28)
        translateButton?.toolTip = "离线翻译 (⌘L)"

        copyButton.translatesAutoresizingMaskIntoConstraints = false
        modeButton?.translatesAutoresizingMaskIntoConstraints = false
        markdownTableButton?.translatesAutoresizingMaskIntoConstraints = false
        tsvButton?.translatesAutoresizingMaskIntoConstraints = false
        translateButton?.translatesAutoresizingMaskIntoConstraints = false

        self.panel = panel
        self.textView = textView
        self.scrollView = scrollView
        self.codeBackdrop = codeBackdrop
        self.titleLabel = titleLabel
        self.countLabel = countLabel
        self.originalCountText = countText
        self.originalHintText = hintText
        self.shortcutHint = shortcutHint
        self.copyButton = copyButton
        self.modeButton = modeButton
        self.markdownTableButton = markdownTableButton
        self.tsvButton = tsvButton
        self.translateButton = translateButton
        self.canCopyTSV = canCopyTSV
        self.segment = segment
        super.init()

        textView.delegate = self
        segment?.onSelect = { [weak self] newMode in
            self?.setMode(newMode, animated: true)
        }

        closeBtn.target = self
        closeBtn.action = #selector(closeTapped)
        copyButton.target = self
        copyButton.action = #selector(copyAndClose)
        if let modeButton {
            modeButton.target = self
            modeButton.action = #selector(copyOtherModeAndClose)
        }
        if let markdownTableButton {
            markdownTableButton.target = self
            markdownTableButton.action = #selector(copyMarkdownTable)
        }
        if let tsvButton {
            tsvButton.target = self
            tsvButton.action = #selector(copyTSV)
        }
        if let translateButton {
            translateButton.target = self
            translateButton.action = #selector(translateTapped)
        }

        card.addSubview(headerBar)
        card.addSubview(topDivider)
        if let codeBackdrop {
            card.addSubview(codeBackdrop)
        }
        if !hasOnlyQR {
            card.addSubview(scrollView)
        }
        card.addSubview(bottomDivider)
        card.addSubview(shortcutHint)
        card.addSubview(copyButton)

        var constraints: [NSLayoutConstraint] = [
            headerBar.topAnchor.constraint(equalTo: card.topAnchor),
            headerBar.leadingAnchor.constraint(equalTo: card.leadingAnchor),
            headerBar.trailingAnchor.constraint(equalTo: card.trailingAnchor),
            headerBar.heightAnchor.constraint(equalToConstant: Self.headerHeight),

            iconView.leadingAnchor.constraint(equalTo: headerBar.leadingAnchor, constant: 14),
            iconView.centerYAnchor.constraint(equalTo: headerBar.centerYAnchor),
            iconView.widthAnchor.constraint(equalToConstant: 15),
            iconView.heightAnchor.constraint(equalToConstant: 15),

            titleLabel.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: 6),
            titleLabel.centerYAnchor.constraint(equalTo: headerBar.centerYAnchor),

            countLabel.leadingAnchor.constraint(equalTo: titleLabel.trailingAnchor, constant: 7),
            countLabel.centerYAnchor.constraint(equalTo: headerBar.centerYAnchor),

            closeBtn.trailingAnchor.constraint(equalTo: headerBar.trailingAnchor, constant: -10),
            closeBtn.centerYAnchor.constraint(equalTo: headerBar.centerYAnchor),
            closeBtn.widthAnchor.constraint(equalToConstant: 22),
            closeBtn.heightAnchor.constraint(equalToConstant: 22),

            topDivider.topAnchor.constraint(equalTo: headerBar.bottomAnchor),
            topDivider.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 14),
            topDivider.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -14),
            topDivider.heightAnchor.constraint(equalToConstant: 0.5),

            bottomDivider.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 14),
            bottomDivider.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -14),
            bottomDivider.heightAnchor.constraint(equalToConstant: 0.5),
            bottomDivider.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -Self.footerHeight),

            shortcutHint.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 14),
            shortcutHint.centerYAnchor.constraint(equalTo: copyButton.centerYAnchor),

            copyButton.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -12),
            copyButton.topAnchor.constraint(equalTo: bottomDivider.bottomAnchor, constant: 9),
            copyButton.heightAnchor.constraint(equalToConstant: 28),
        ]

        // 分段胶囊贴住 closeBtn 左侧，字数角标不得越过它
        if let segment {
            constraints.append(contentsOf: [
                segment.trailingAnchor.constraint(equalTo: closeBtn.leadingAnchor, constant: -10),
                segment.centerYAnchor.constraint(equalTo: headerBar.centerYAnchor),
                countLabel.trailingAnchor.constraint(lessThanOrEqualTo: segment.leadingAnchor, constant: -8),
            ])
        } else {
            constraints.append(
                countLabel.trailingAnchor.constraint(lessThanOrEqualTo: closeBtn.leadingAnchor, constant: -8)
            )
        }

        // 二维码直达动作条：玻璃上的轻透内卡（圆角 10 + 0.5pt 发丝边）
        // 左侧 28×28 图标徽章 · 中间粗体标题 + 等宽截断内容 · 右侧紧凑「打开链接 / 复制」胶囊
        var bodyTopAnchor = topDivider.bottomAnchor
        if let primaryQR {
            let qrCard = OCRGlassInnerCardView(cornerRadius: 10, fillAlpha: 0.045)
            card.addSubview(qrCard)

            let badge = OCRQRBadgeView()

            let qrTitle = NSTextField(labelWithString:
                result.qrCodes.count > 1 ? "二维码 · 共 \(result.qrCodes.count) 个" : "二维码"
            )
            qrTitle.font = NSFont.systemFont(ofSize: 11.5, weight: .semibold)
            qrTitle.textColor = DesignTokens.label1
            qrTitle.setContentCompressionResistancePriority(.required, for: .horizontal)
            qrTitle.translatesAutoresizingMaskIntoConstraints = false

            let qrLabel = NSTextField(labelWithString: primaryQR.payload)
            qrLabel.font = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
            qrLabel.textColor = DesignTokens.label2
            qrLabel.lineBreakMode = .byTruncatingMiddle
            qrLabel.toolTip = primaryQR.payload
            qrLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            qrLabel.translatesAutoresizingMaskIntoConstraints = false

            let copyQRButton = OCRSecondaryButton(title: "复制", symbol: "doc.on.doc", height: 24)
            copyQRButton.toolTip = "复制二维码内容"
            copyQRButton.target = self
            copyQRButton.action = #selector(copyQRPayload)
            copyQRButton.translatesAutoresizingMaskIntoConstraints = false

            qrCard.addSubview(badge)
            qrCard.addSubview(qrTitle)
            qrCard.addSubview(qrLabel)
            qrCard.addSubview(copyQRButton)

            constraints.append(contentsOf: [
                qrCard.topAnchor.constraint(equalTo: topDivider.bottomAnchor, constant: 8),
                qrCard.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 12),
                qrCard.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -12),
                qrCard.heightAnchor.constraint(equalToConstant: Self.qrCardHeight),

                badge.leadingAnchor.constraint(equalTo: qrCard.leadingAnchor, constant: 7),
                badge.centerYAnchor.constraint(equalTo: qrCard.centerYAnchor),

                qrTitle.leadingAnchor.constraint(equalTo: badge.trailingAnchor, constant: 10),
                qrTitle.topAnchor.constraint(equalTo: qrCard.topAnchor, constant: 7),

                qrLabel.leadingAnchor.constraint(equalTo: qrTitle.leadingAnchor),
                qrLabel.topAnchor.constraint(equalTo: qrTitle.bottomAnchor, constant: 1),

                copyQRButton.trailingAnchor.constraint(equalTo: qrCard.trailingAnchor, constant: -7),
                copyQRButton.centerYAnchor.constraint(equalTo: qrCard.centerYAnchor),
            ])

            // 「打开链接」主胶囊挂在「复制」左侧（仅可打开链接时出现），两个按钮共用一条右侧基线
            var leadingButtonAnchor = copyQRButton.leadingAnchor
            if let openURL = primaryQR.openableURL {
                let openButton = OCRPrimaryButton(title: "打开链接", symbol: "arrow.up.right.square", height: 24, fontSize: 11.5)
                openButton.toolTip = openURL.absoluteString
                openButton.target = self
                openButton.action = #selector(openPrimaryQRLink)
                openButton.translatesAutoresizingMaskIntoConstraints = false
                qrCard.addSubview(openButton)

                constraints.append(contentsOf: [
                    openButton.trailingAnchor.constraint(equalTo: copyQRButton.leadingAnchor, constant: -6),
                    openButton.centerYAnchor.constraint(equalTo: qrCard.centerYAnchor),
                ])
                leadingButtonAnchor = openButton.leadingAnchor
            }

            // 标题与内容都不得越过按钮组：URL 过长时等宽截断（toolTip 看全文）
            constraints.append(contentsOf: [
                qrTitle.trailingAnchor.constraint(lessThanOrEqualTo: leadingButtonAnchor, constant: -10),
                qrLabel.trailingAnchor.constraint(lessThanOrEqualTo: leadingButtonAnchor, constant: -10),
            ])

            if hasOnlyQR {
                // 仅二维码：卡片贴住上下分隔线之间的呼吸区，不留空文本块
                constraints.append(
                    qrCard.bottomAnchor.constraint(lessThanOrEqualTo: bottomDivider.topAnchor, constant: -8)
                )
            } else {
                bodyTopAnchor = qrCard.bottomAnchor
            }
        }

        if !hasOnlyQR {
            constraints.append(contentsOf: [
                scrollView.topAnchor.constraint(equalTo: bodyTopAnchor, constant: 4),
                scrollView.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 12),
                scrollView.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -12),
                scrollView.bottomAnchor.constraint(equalTo: bottomDivider.topAnchor, constant: -4),
            ])
            // 代码底衬比滚动区外扩一圈（上下各 2pt，不盖住顶/底分隔线），文字不贴边
            if let codeBackdrop {
                constraints.append(contentsOf: [
                    codeBackdrop.topAnchor.constraint(equalTo: scrollView.topAnchor, constant: -2),
                    codeBackdrop.bottomAnchor.constraint(equalTo: scrollView.bottomAnchor, constant: 2),
                    codeBackdrop.leadingAnchor.constraint(equalTo: scrollView.leadingAnchor, constant: -5),
                    codeBackdrop.trailingAnchor.constraint(equalTo: scrollView.trailingAnchor, constant: 5),
                ])
            }
        }

        // 左侧为翻译按钮，其右依次为表格 / 格式切换次按钮（hidden 时由 StackView 自动收起宽度）
        var orderedSecondaryButtons: [NSButton] = []
        if let translateButton {
            orderedSecondaryButtons.append(translateButton)
        }
        if let tsvButton {
            orderedSecondaryButtons.append(tsvButton)
        }
        if let modeButton {
            // 富文本双按钮：次按钮（另一格式）+ 主按钮（当前格式），文案随模式即时刷新
            orderedSecondaryButtons.append(modeButton)
        } else if let markdownTableButton {
            orderedSecondaryButtons.append(markdownTableButton)
        }

        if orderedSecondaryButtons.isEmpty {
            constraints.append(
                shortcutHint.trailingAnchor.constraint(lessThanOrEqualTo: copyButton.leadingAnchor, constant: -10)
            )
        } else {
            let secondaryStack = NSStackView(views: orderedSecondaryButtons)
            secondaryStack.orientation = .horizontal
            secondaryStack.alignment = .centerY
            secondaryStack.spacing = 8
            secondaryStack.detachesHiddenViews = true
            secondaryStack.translatesAutoresizingMaskIntoConstraints = false
            secondaryStack.setContentCompressionResistancePriority(.required, for: .horizontal)
            secondaryStack.setContentHuggingPriority(.required, for: .horizontal)
            card.addSubview(secondaryStack)
            constraints.append(contentsOf: [
                secondaryStack.trailingAnchor.constraint(equalTo: copyButton.leadingAnchor, constant: -8),
                secondaryStack.centerYAnchor.constraint(equalTo: copyButton.centerYAnchor),
                shortcutHint.trailingAnchor.constraint(lessThanOrEqualTo: secondaryStack.leadingAnchor, constant: -10),
            ])
        }

        NSLayoutConstraint.activate(constraints)
        panel.contentView = outer
        outer.layoutSubtreeIfNeeded()
        shadowHost.refreshGeometry()
    }

    func present(autoTranslate: Bool = false) {
        resetTranslationState()
        installKeyMonitor()
        let finalFrame = panel.frame
        let reduce = DesignTokens.Motion.reduceMotion
        if !reduce {
            panel.setFrameOrigin(CGPoint(x: finalFrame.minX, y: finalFrame.minY - 6))
        }
        panel.alphaValue = 0
        panel.orderFrontRegardless()
        panel.makeKey()
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = DesignTokens.Motion.enterDuration
            ctx.timingFunction = DesignTokens.Motion.easeOutStrong
            panel.animator().alphaValue = 1
            if !reduce { panel.animator().setFrame(finalFrame, display: true) }
        }
        if !isTextEmpty {
            panel.makeFirstResponder(textView)
            // 不做刺眼的全屏蓝底反白；光标停在末尾，用户可直接拖选任意词，或按 ⌘C / ↩ 直接复制全文
            let len = (textView.string as NSString).length
            textView.setSelectedRange(NSRange(location: len, length: 0))
        }
        Log.event(.ocr, "ocr.panel.present", [
            "w": "\(Int(panel.frame.width))",
            "h": "\(Int(panel.frame.height))",
            "chars": "\(result.plainText.count)",
            "qrs": "\(result.qrCodes.count)",
            "table": result.markdownTable != nil ? "\(result.tableRowCount)x\(result.tableColumnCount)" : (document?.hasTable == true ? "native" : "none"),
            "mode": modeLabel,
            "rich": hasRichDocument ? "1" : "0",
            "blocks": "\(document?.blocks.count ?? 0)",
        ])
        if autoTranslate, !result.plainText.isEmpty {
            performTranslation()
        }
    }

    private var modeLabel: String { hasRichDocument ? mode.rawValue : "plain" }

    private func installKeyMonitor() {
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, event.window === self.panel else { return event }
            if event.keyCode == 53 { // Esc
                self.close()
                return nil
            }
            let mods = event.modifierFlags.intersection([.command, .option, .control, .shift])
            if mods == .command,
               (event.keyCode == 13 || event.charactersIgnoringModifiers?.lowercased() == "w") {
                self.close()
                return nil
            }
            if mods == .command,
               (Int(event.keyCode) == kVK_ANSI_A || event.charactersIgnoringModifiers?.lowercased() == "a"),
               !self.isTextEmpty {
                self.textView.selectAll(nil)
                return nil
            }
            if mods == .command,
               (Int(event.keyCode) == kVK_ANSI_C || event.charactersIgnoringModifiers?.lowercased() == "c") {
                self.copyCurrentSelectionOrAll(closeAfter: false)
                return nil
            }
            // ⌘M：仅在存在语义结构且处于原文态时于「排版 ↔ Markdown」间切换
            if mods == .command,
               (Int(event.keyCode) == kVK_ANSI_M || event.charactersIgnoringModifiers?.lowercased() == "m"),
               !self.isShowingTranslation,
               self.hasRichDocument {
                self.toggleMode()
                return nil
            }
            // ⌘L：原文 ↔ 离线译文即时切换
            if mods == .command,
               (Int(event.keyCode) == kVK_ANSI_L || event.charactersIgnoringModifiers?.lowercased() == "l"),
               !self.isTextEmpty {
                self.toggleTranslation()
                return nil
            }
            // Return（无 Shift 时复制全文并关闭；Shift+Return 允许编辑换行）
            if (event.keyCode == 36 || event.keyCode == 76),
               !event.modifierFlags.contains(.shift) {
                self.copyAndClose()
                return nil
            }
            return event
        }
    }

    @objc private func closeTapped() {
        close()
    }

    @objc private func copyAndClose() {
        guard !isTextEmpty else {
            if let qrPayload = primaryQR?.payload, !qrPayload.isEmpty {
                copyText(qrPayload, closeAfter: true, scope: "qr")
            } else {
                close()
            }
            return
        }
        if isShowingTranslation {
            copyText(textView.string, closeAfter: true, scope: "translation")
            return
        }
        if hasRichDocument {
            copyCurrentFormat(closeAfter: true)
            return
        }
        copyText(textView.string, closeAfter: true, scope: "full")
    }

    /// 底部次按钮：复制「另一种」表示（排版 ↔ Markdown），复制完同样关闭
    @objc private func copyOtherModeAndClose() {
        guard hasRichDocument else {
            copyAndClose()
            return
        }
        if mode == .markdown {
            copyFormatted(closeAfter: true)
        } else {
            copyMarkdown(closeAfter: true)
        }
    }

    @objc private func openPrimaryQRLink() {
        guard let url = primaryQR?.openableURL else { return }
        NSWorkspace.shared.open(url)
        Log.event(.ocr, "ocr.qr.open", ["scheme": url.scheme ?? ""])
        close()
    }

    @objc private func copyQRPayload() {
        guard let payload = primaryQR?.payload, !payload.isEmpty else {
            close()
            return
        }
        writeToClipboard(payload, origin: .snapcutQR)
        Log.event(.ocr, "ocr.qr.copy", ["chars": "\(payload.count)", "count": "\(result.qrCodes.count)"])
        close()
    }

    @objc private func copyMarkdownTable() {
        guard let markdown = result.markdownTable, !markdown.isEmpty else {
            close()
            return
        }
        writeToClipboard(markdown, origin: .snapcutTable)
        Log.event(.ocr, "ocr.copy.markdownTable", [
            "rows": "\(result.tableRowCount)",
            "cols": "\(result.tableColumnCount)",
            "chars": "\(markdown.count)",
        ])
        close()
    }

    @objc private func copyTSV() {
        guard canCopyTSV, let tsv = result.tsvText, !tsv.isEmpty else { return }
        writeToClipboard(tsv, origin: .snapcutTable)
        let rows = max(result.tableRowCount, document?.primaryTableDimensions?.rows ?? 0)
        let cols = max(result.tableColumnCount, document?.primaryTableDimensions?.columns ?? 0)
        Log.event(.ocr, "ocr.copy.tsv", [
            "rows": "\(rows)",
            "cols": "\(cols)",
            "chars": "\(tsv.count)",
        ])

        tsvFeedbackTask?.cancel()
        tsvButton?.update(title: "已复制表格", symbol: "checkmark")
        CaptureToast.show(message: "已复制表格数据，可直接 ⌘V 粘进 Excel / 飞书", status: .ok)
        tsvFeedbackTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(1.5))
            guard !Task.isCancelled, let self else { return }
            self.tsvButton?.update(title: "复制表格", symbol: "tablecells")
            self.tsvFeedbackTask = nil
        }
    }

    private func copyCurrentSelectionOrAll(closeAfter: Bool) {
        guard !isTextEmpty else {
            if let qrPayload = primaryQR?.payload, !qrPayload.isEmpty {
                copyText(qrPayload, closeAfter: closeAfter, scope: "qr")
            } else if closeAfter {
                close()
            }
            return
        }
        let selectedRange = textView.selectedRange()
        let fullLength = (textView.string as NSString).length
        let hasSelection = selectedRange.length > 0
            && selectedRange.location + selectedRange.length <= fullLength

        // 「排版」模式下拖选：选多少复制多少，且带完整列表 / 表格结构（粘进飞书 / 文档不丢表格）
        if !isShowingTranslation, hasRichDocument, mode == .formatted {
            if hasSelection,
               let sub = textView.attributedSubstring(forProposedRange: selectedRange, actualRange: nil) {
                OCRDocumentRenderer.writeRichToPasteboard(attributed: sub, semanticHTML: nil, plainText: sub.string)
                recordTextClipboard(sub.string, origin: Self.origin(for: sub.string))
                logCopied(format: OCRViewMode.formatted.rawValue, scope: "selection", rich: true, chars: sub.string.count)
                if closeAfter { close() }
                return
            }
            if !hasSelection {
                copyFormatted(closeAfter: closeAfter)
                return
            }
        }

        let payload = hasSelection
            ? (textView.string as NSString).substring(with: selectedRange)
            : textView.string
        let scope = hasSelection ? "selection" : "full"
        if !isShowingTranslation, hasRichDocument, mode == .markdown {
            writeToClipboard(payload, origin: Self.origin(for: payload))
            logCopied(format: OCRViewMode.markdown.rawValue, scope: scope, rich: false, chars: payload.count)
            if closeAfter { close() }
            return
        }
        copyText(payload, closeAfter: closeAfter, scope: scope)
    }

    private func copyCurrentFormat(closeAfter: Bool) {
        if mode == .markdown {
            copyMarkdown(closeAfter: closeAfter)
        } else {
            copyFormatted(closeAfter: closeAfter)
        }
    }

    /// 复制「排版」：未编辑 → 语义 HTML + 原生 RTF + 干净纯文本（最纯净）；
    /// 已编辑 → 从当前 textView 导出，绝不丢用户修订
    private func copyFormatted(closeAfter: Bool) {
        guard let document else {
            copyText(textView.string, closeAfter: closeAfter, scope: "full")
            return
        }
        let edited = formattedSnapshot
        let attributed = edited ?? OCRDocumentRenderer.render(document)
        let html = edited == nil ? document.renderHTML() : nil
        let plain = edited?.string ?? document.renderCleanPlainText()
        let plainText = plain.isEmpty ? attributed.string : plain
        OCRDocumentRenderer.writeRichToPasteboard(
            attributed: attributed,
            semanticHTML: html,
            plainText: plainText
        )
        recordTextClipboard(plainText, origin: Self.origin(for: plainText))
        logCopied(format: OCRViewMode.formatted.rawValue, scope: "full", rich: true, chars: plain.count)
        if closeAfter { close() }
    }

    /// 复制「Markdown」：源码就该是纯文本（粘到编辑器 / 终端 / 飞书都是源码）
    private func copyMarkdown(closeAfter: Bool) {
        let payload = markdownSnapshot
        guard !payload.isEmpty else {
            if closeAfter { close() }
            return
        }
        writeToClipboard(payload, origin: Self.origin(for: payload))
        logCopied(format: OCRViewMode.markdown.rawValue, scope: "full", rich: false, chars: payload.count)
        if closeAfter { close() }
    }

    private func copyText(_ payload: String, closeAfter: Bool, scope: String) {
        guard !payload.isEmpty else {
            if closeAfter { close() }
            return
        }
        let origin: TextClipboardOrigin = scope == "qr" ? .snapcutQR : Self.origin(for: payload)
        writeToClipboard(payload, origin: origin)
        logCopied(format: modeLabel, scope: scope, rich: false, chars: payload.count)
        if closeAfter { close() }
    }

    private func logCopied(format: String, scope: String, rich: Bool, chars: Int) {
        Log.event(.ocr, "ocr.panel.copied", [
            "mode": format,
            "scope": scope,
            "rich": rich ? "1" : "0",
            "chars": "\(chars)",
        ])
    }

    private func writeToClipboard(_ payload: String, origin: TextClipboardOrigin) {
        let ok: Bool
        if let clipboard = AppCoordinatorShared.deps?.clipboard {
            ok = clipboard.writeText(payload)
        } else {
            let pasteboard = NSPasteboard.general
            pasteboard.clearContents()
            ok = pasteboard.setString(payload, forType: .string)
            if ok {
                _ = pasteboard.setData(Data([1]), forType: ClipboardWriter.ownWriteMarkerType)
                ClipboardWriter.markOwnWrite()
            }
        }
        if ok {
            recordTextClipboard(payload, origin: origin)
        }
    }

    private func recordTextClipboard(_ text: String, origin: TextClipboardOrigin) {
        TextClipboardStore.shared.record(
            text: text,
            sourceApp: "Snapcut",
            sourceBundleID: Bundle.main.bundleIdentifier,
            origin: origin
        )
    }

    private static func origin(for text: String) -> TextClipboardOrigin {
        text.contains("\t") ? .snapcutTable : .snapcutOCR
    }

    // MARK: - 视图模式（排版 / Markdown）与脏状态

    private func toggleMode() {
        setMode(mode == .formatted ? .markdown : .formatted, animated: true)
    }

    private func setMode(_ newMode: OCRViewMode, animated: Bool) {
        guard hasRichDocument, newMode != mode else { return }
        cacheCurrentEdits()
        mode = newMode
        applyContent()
        updateCodeBackdrop(animated: animated)
        segment?.setMode(newMode, animated: animated)
        refreshFooter()
        if animated, !DesignTokens.Motion.reduceMotion {
            // 不闪：先压到 0.72 再回升，不做空帧白闪
            textView.alphaValue = 0.72
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = DesignTokens.Motion.crossfadeDuration
                ctx.timingFunction = DesignTokens.Motion.easeOutStrong
                textView.animator().alphaValue = 1
            }
        }
        scrollView.contentView.scroll(to: .zero)
        scrollView.reflectScrolledClipView(scrollView.contentView)
        Log.event(.ocr, "ocr.panel.mode", ["mode": newMode.rawValue])
    }

    /// 底衬随视图模式淡入淡出：Markdown 态才有一层极轻代码衬底，排版态 alpha 0 完全通透
    private func updateCodeBackdrop(animated: Bool) {
        guard let codeBackdrop else { return }
        let target: CGFloat = mode == .markdown ? 1 : 0
        guard animated, !DesignTokens.Motion.reduceMotion else {
            codeBackdrop.alphaValue = target
            return
        }
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = DesignTokens.Motion.crossfadeDuration
            ctx.timingFunction = DesignTokens.Motion.easeOutStrong
            codeBackdrop.animator().alphaValue = target
        }
    }

    /// 写回正文（只在切模式时调用，程序写入不算「用户编辑」）
    private func applyContent() {
        guard !isTextEmpty else { return }
        isApplyingContent = true
        defer { isApplyingContent = false }

        let bodyParagraph = NSMutableParagraphStyle()
        bodyParagraph.lineSpacing = Self.bodyLineSpacing
        bodyParagraph.lineBreakMode = .byWordWrapping

        switch mode {
        case .markdown where hasRichDocument:
            let mono = OCRDocumentRenderer.markdownFont
            let monoParagraph = NSMutableParagraphStyle()
            monoParagraph.lineSpacing = OCRDocumentRenderer.markdownLineSpacing
            monoParagraph.lineBreakMode = .byWordWrapping
            textView.isRichText = true
            textView.textStorage?.setAttributedString(markdownAttributed)
            textView.font = mono
            textView.typingAttributes = [
                .font: mono,
                .foregroundColor: DesignTokens.label1,
                .paragraphStyle: monoParagraph,
            ]
        case .formatted where hasRichDocument:
            textView.isRichText = true
            textView.textStorage?.setAttributedString(formattedAttributed)
            textView.font = Self.bodyFont
            textView.typingAttributes = [
                .font: Self.bodyFont,
                .foregroundColor: DesignTokens.label1,
                .paragraphStyle: bodyParagraph,
            ]
        default:
            break
        }
        let length = (textView.string as NSString).length
        textView.setSelectedRange(NSRange(location: length, length: 0))
    }

    /// 切走前把当前模式的修订存起来（未改则什么都不存，下次仍按 document 重新渲染）
    private func cacheCurrentEdits() {
        guard hasRichDocument else { return }
        switch mode {
        case .formatted:
            if hasEditedFormatted { formattedCache = textView.attributedString() }
        case .markdown:
            if hasEditedMarkdown { markdownCache = textView.attributedString() }
        }
    }

    /// 底部双按钮文案随模式即时互换，并重算固有宽度避免截断
    private func refreshFooter() {
        guard !isShowingTranslation else { return }
        guard hasRichDocument else {
            copyButton.update(
                title: isTextEmpty ? "关闭" : "复制文字",
                symbol: isTextEmpty ? nil : "doc.on.doc"
            )
            return
        }
        switch mode {
        case .formatted:
            modeButton?.update(title: "复制 Markdown", symbol: "doc.plaintext")
            copyButton.update(title: "复制排版", symbol: "doc.on.doc")
        case .markdown:
            modeButton?.update(title: "复制排版", symbol: "text.alignleft")
            copyButton.update(title: "复制 Markdown", symbol: "doc.on.doc")
        }
    }

    // MARK: - 离线翻译（⌘L 原地切换原文 / 译文）

    @objc private func translateTapped() {
        toggleTranslation()
    }

    private func toggleTranslation() {
        guard !isTextEmpty else { return }
        if isShowingTranslation {
            switchToOriginalView()
            return
        }
        performTranslation()
    }

    private func performTranslation() {
        guard !isTextEmpty, !isShowingTranslation, !isTranslating else { return }

        let currentText = textView.string
        let trimmed = currentText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            CaptureToast.show(message: "当前没有可翻译的文字", status: .warn)
            return
        }

        let targetLang = AppCoordinatorShared.coordinator?.settings.aiWorkflowConfig.translationTargetLanguage ?? "zh-Hans"
        if let cached = cachedTranslation,
           cached.sourceText == currentText,
           cached.targetLanguage == targetLang {
            saveOriginalBeforeTranslation()
            applyTranslatedView(
                cached.result,
                displayText: cached.editedText ?? cached.result.translatedText
            )
            return
        }

        isTranslating = true
        translateButton?.isEnabled = false
        translateButton?.update(title: "翻译中…", symbol: "translate", isActive: true)

        translationTask?.cancel()
        translationTask = Task { @MainActor [weak self] in
            do {
                let translated = try await AppleOfflineTranslator.shared.translateWithSystemPromptIfNeeded(
                    currentText,
                    preferredTargetLanguage: targetLang,
                    anchorWindow: self?.panel
                )
                guard !Task.isCancelled, let self else { return }
                self.isTranslating = false
                self.translationTask = nil
                self.translateButton?.isEnabled = true

                // 若用户在等待翻译期间没有离开当前面板，保存原文态并原地切到译文
                self.saveOriginalBeforeTranslation()
                self.cachedTranslation = CachedTranslation(
                    sourceText: currentText,
                    targetLanguage: targetLang,
                    result: translated,
                    editedText: nil
                )
                self.applyTranslatedView(translated, displayText: translated.translatedText)
            } catch is CancellationError {
                guard let self else { return }
                self.isTranslating = false
                self.translationTask = nil
                self.translateButton?.isEnabled = true
                if !self.isShowingTranslation {
                    self.translateButton?.update(title: "翻译", symbol: "translate", isActive: false)
                    self.translateButton?.toolTip = "离线翻译 (⌘L)"
                }
            } catch {
                guard !Task.isCancelled, let self else { return }
                self.isTranslating = false
                self.translationTask = nil
                self.translateButton?.isEnabled = true
                if !self.isShowingTranslation {
                    self.translateButton?.update(title: "翻译", symbol: "translate", isActive: false)
                    self.translateButton?.toolTip = "离线翻译 (⌘L)"
                }
                CaptureToast.show(message: Self.friendlyTranslationErrorMessage(error), status: .warn)
            }
        }
    }

    private func saveOriginalBeforeTranslation() {
        guard !isShowingTranslation else { return }
        if hasRichDocument {
            cacheCurrentEdits()
        } else {
            plainOriginalCache = textView.attributedString()
        }
    }

    private func applyTranslatedView(_ result: OfflineTranslationResult, displayText: String) {
        isShowingTranslation = true
        isApplyingContent = true
        defer { isApplyingContent = false }

        let bodyParagraph = NSMutableParagraphStyle()
        bodyParagraph.lineSpacing = Self.bodyLineSpacing
        bodyParagraph.lineBreakMode = .byWordWrapping

        let attrs: [NSAttributedString.Key: Any] = [
            .font: Self.bodyFont,
            .foregroundColor: DesignTokens.label1,
            .paragraphStyle: bodyParagraph,
        ]
        textView.isRichText = false
        textView.textStorage?.setAttributedString(NSAttributedString(string: displayText, attributes: attrs))
        textView.font = Self.bodyFont
        textView.typingAttributes = attrs
        textView.isEditable = true
        codeBackdrop?.alphaValue = 0

        let len = (textView.string as NSString).length
        textView.setSelectedRange(NSRange(location: len, length: 0))
        scrollView.contentView.scroll(to: .zero)
        scrollView.reflectScrolledClipView(scrollView.contentView)

        let srcName = AppleOfflineTranslator.displayName(for: result.sourceLanguageCode)
        let dstName = AppleOfflineTranslator.displayName(for: result.targetLanguageCode)
        titleLabel.stringValue = "译文"
        countLabel.stringValue = "\(displayText.count) 字"
        shortcutHint.stringValue = "\(srcName) → \(dstName) · ⌘L 回原文"
        segment?.isHidden = true
        modeButton?.isHidden = true
        markdownTableButton?.isHidden = true
        tsvButton?.isHidden = true
        copyButton.update(title: "复制译文", symbol: "doc.on.doc")
        translateButton?.update(title: "原文", symbol: "arrow.uturn.backward", isActive: true)
        translateButton?.toolTip = "切回原文 (⌘L)"
    }

    private func switchToOriginalView() {
        if isShowingTranslation {
            cachedTranslation?.editedText = textView.string
        }
        isShowingTranslation = false
        applyOriginalContent()
        titleLabel.stringValue = "识别结果"
        countLabel.stringValue = originalCountText
        shortcutHint.stringValue = originalHintText
        segment?.isHidden = false
        modeButton?.isHidden = false
        markdownTableButton?.isHidden = false
        tsvButton?.isHidden = false
        refreshFooter()
        translateButton?.update(title: "翻译", symbol: "translate", isActive: false)
        translateButton?.toolTip = "离线翻译 (⌘L)"
    }

    private func applyOriginalContent() {
        guard !isTextEmpty else { return }
        if hasRichDocument {
            applyContent()
            updateCodeBackdrop(animated: false)
        } else {
            isApplyingContent = true
            defer { isApplyingContent = false }

            let bodyParagraph = NSMutableParagraphStyle()
            bodyParagraph.lineSpacing = Self.bodyLineSpacing
            bodyParagraph.lineBreakMode = .byWordWrapping
            let attrs: [NSAttributedString.Key: Any] = [
                .font: Self.bodyFont,
                .foregroundColor: DesignTokens.label1,
                .paragraphStyle: bodyParagraph,
            ]
            let restored = plainOriginalCache ?? NSAttributedString(string: result.plainText, attributes: attrs)
            textView.isRichText = false
            textView.textStorage?.setAttributedString(restored)
            textView.font = Self.bodyFont
            textView.typingAttributes = attrs
            textView.isEditable = true
            let len = (textView.string as NSString).length
            textView.setSelectedRange(NSRange(location: len, length: 0))
        }
        scrollView.contentView.scroll(to: .zero)
        scrollView.reflectScrolledClipView(scrollView.contentView)
    }

    private func resetTranslationState() {
        translationTask?.cancel()
        translationTask = nil
        isTranslating = false
        cachedTranslation = nil
        plainOriginalCache = nil
        if isShowingTranslation {
            switchToOriginalView()
        } else {
            translateButton?.isEnabled = true
            translateButton?.update(title: "翻译", symbol: "translate", isActive: false)
            translateButton?.toolTip = "离线翻译 (⌘L)"
        }
    }

    private static func friendlyTranslationErrorMessage(_ error: Error) -> String {
        if let txError = error as? OfflineTranslationError {
            switch txError {
            case .emptyInput:
                return "没有可翻译的文字"
            case .unsupportedLanguagePair(let source, let target):
                let src = AppleOfflineTranslator.displayName(for: source)
                let dst = AppleOfflineTranslator.displayName(for: target)
                return "暂不支持从\(src)到\(dst)的离线翻译"
            case .languagePackDownloadRequired(let source, let target):
                let src = AppleOfflineTranslator.displayName(for: source)
                let dst = AppleOfflineTranslator.displayName(for: target)
                return "需先下载 \(src) → \(dst) 离线语言包"
            case .translationFailed(let reason):
                return reason.isEmpty ? "离线翻译失败，请稍后重试" : "离线翻译失败：\(reason)"
            }
        }
        return "离线翻译失败：\(error.localizedDescription)"
    }

    // MARK: - 内容快照（未编辑走 document 语义导出，已编辑走 textView）

    private var formattedAttributed: NSAttributedString {
        if let formattedCache { return formattedCache }
        guard let document else { return NSAttributedString(string: result.plainText) }
        return OCRDocumentRenderer.render(document)
    }

    private var formattedSnapshot: NSAttributedString? {
        guard hasEditedFormatted else { return nil }
        return mode == .formatted ? textView.attributedString() : formattedCache
    }

    private var markdownSourceText: String {
        guard let document else { return result.plainText }
        let markdown = document.renderMarkdown()
        return markdown.isEmpty ? document.renderCleanPlainText() : markdown
    }

    private var markdownAttributed: NSAttributedString {
        if let markdownCache { return markdownCache }
        return OCRDocumentRenderer.renderMarkdownSource(markdownSourceText)
    }

    private var markdownSnapshot: String {
        if mode == .markdown, hasEditedMarkdown { return textView.string }
        if let markdownCache { return markdownCache.string }
        return markdownSourceText
    }

    // NSTextViewDelegate：记录用户是否真的动过手（决定整篇复制走语义 HTML 还是 textView 导出）
    func textDidChange(_ notification: Notification) {
        guard !isApplyingContent,
              let changed = notification.object as? NSTextView,
              changed === textView else { return }
        if isShowingTranslation {
            cachedTranslation?.editedText = textView.string
            countLabel.stringValue = "\(textView.string.count) 字"
            return
        }
        guard hasRichDocument else {
            plainOriginalCache = textView.attributedString()
            return
        }
        switch mode {
        case .formatted:
            hasEditedFormatted = true
            formattedCache = textView.attributedString()
        case .markdown:
            hasEditedMarkdown = true
            markdownCache = textView.attributedString()
        }
    }

    func close() {
        tsvFeedbackTask?.cancel()
        tsvFeedbackTask = nil
        translationTask?.cancel()
        translationTask = nil
        isTranslating = false
        cachedTranslation = nil
        plainOriginalCache = nil
        if let keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
            self.keyMonitor = nil
        }
        panel.orderOut(nil)
        OCRResultPanel.controller = nil
        Log.event(.ocr, "ocr.panel.close", [:])
    }

    // MARK: - 智能尺寸与避让工具栏定位

    private static func computeFrame(
        for result: StructuredOCRResult,
        selection rect: CGRect,
        on screen: NSScreen,
        avoidRect: CGRect?
    ) -> CGRect {
        let visible = screen.visibleFrame
        let m = screenMargin
        let gap: CGFloat = 10

        let hasQR = !result.qrCodes.isEmpty
        let hasLegacyTable = result.markdownTable != nil
        let document = result.document
        let hasRich = result.hasRichStructure && !(document?.blocks.isEmpty ?? true)
        let hasRichTable = document?.hasTable == true
        let hasTable = hasLegacyTable || hasRichTable
        let hasTSV = result.hasTable && !(result.tsvText?.isEmpty ?? true)
        let hasOnlyQR = result.plainText.isEmpty && hasQR

        // 富文本（尤其带表格）需要更宽的版面：上限 640pt，含表格时最小 560pt
        let minDesiredW: CGFloat
        var capW: CGFloat
        if hasRich {
            // 底栏「↩ 复制 · ⌘M 切视图 · ⌘L 翻译 · Esc」+ 次按钮与主按钮留足宽度，避免截断
            let baseRichMinW: CGFloat = (hasTable || hasTSV) ? max(richTableMinWidth, 600) : 540
            minDesiredW = result.plainText.isEmpty ? baseRichMinW : max(540, baseRichMinW)
            capW = richMaxWidth
        } else {
            let basePlainMinW: CGFloat = hasTSV ? max(richTableMinWidth, 600) : (hasTable ? 520 : (hasQR ? 440 : (result.plainText.isEmpty ? 360 : 460)))
            minDesiredW = result.plainText.isEmpty ? basePlainMinW : max(460, basePlainMinW)
            capW = (hasTable || hasQR) ? 580 : 520
        }
        // 4 列以上宽表：每格被挤得太窄会反复折行、表头撕裂，适度放宽面板上限（屏幕可用宽留 64pt 余量）
        let tableColumnCount = max(
            result.tableColumnCount,
            document?.primaryTableDimensions?.columns ?? 0
        )
        if hasTable, tableColumnCount >= 4 {
            capW = max(capW, min(wideTableMaxWidth, visible.width - 64))
        }
        let maxW = min(capW, max(320, visible.width - m * 2))
        var desiredWidth = max(320, min(max(rect.width * 0.92, minDesiredW), maxW))
        if hasTable, tableColumnCount >= 4 {
            // 宽表给个最小可读宽度（仍受屏幕与上限约束）
            desiredWidth = max(desiredWidth, min(wideTableMinWidth, maxW))
        }
        let width = desiredWidth.rounded()

        let qrTotalH: CGFloat = hasQR ? qrBarHeight : 0

        let minH: CGFloat
        let desiredH: CGFloat
        if hasOnlyQR {
            // 仅二维码无文字：贴合标题栏 + 二维码栏 + 底部操作栏，不留大片空文本区
            minH = headerHeight + qrTotalH + footerHeight + 2
            desiredH = minH
        } else if hasRich, let document {
            // 富文本：按真实排版实测高度（表格 / 列表都不用估算公式）
            let rendered = OCRDocumentRenderer.render(document)
            // 内容宽 = 面板宽 - 左右 12*2 - 文本容器内衬 2*2 - 行片段 padding 5*2
            let measured = OCRDocumentRenderer.measuredHeight(of: rendered, width: max(120, width - 38))
            let chromeH = headerHeight + qrTotalH + footerHeight + 28
            minH = 168 + qrTotalH
            desiredH = max(minH, ceil(measured) + chromeH)
        } else {
            let paragraph = NSMutableParagraphStyle()
            paragraph.lineSpacing = bodyLineSpacing
            paragraph.lineBreakMode = .byWordWrapping
            let sample = result.plainText.isEmpty ? "未识别到可提取的文字内容" : result.plainText
            let contentWidth = max(120, width - 32)
            let measured = (sample as NSString).boundingRect(
                with: NSSize(width: contentWidth, height: 2000),
                options: [.usesLineFragmentOrigin, .usesFontLeading],
                attributes: [.font: bodyFont, .paragraphStyle: paragraph]
            )
            // 顶部 38 + (可选二维码条) + 底部 46 + 分隔/滚动内边距 28
            let chromeH = headerHeight + qrTotalH + footerHeight + 28
            minH = 138 + qrTotalH
            desiredH = max(minH, ceil(measured.height) + chromeH)
        }

        // 判断工具栏位置（默认在选区下方；选区贴屏底时工具栏会翻到选区上方）
        let toolbarIsBelow = avoidRect.map { $0.midY < rect.midY } ?? true
        let effectiveBelowY: CGFloat = {
            if let avoid = avoidRect, toolbarIsBelow {
                return min(rect.minY, avoid.minY)
            }
            return rect.minY
        }()
        let effectiveAboveY: CGFloat = {
            if let avoid = avoidRect, !toolbarIsBelow {
                return max(rect.maxY, avoid.maxY)
            }
            return rect.maxY
        }()

        let isShortSelection = rect.height < 140
        var originX = rect.midX - width / 2
        originX = max(visible.minX + m, min(originX, visible.maxX - width - m))

        let height: CGFloat
        var originY: CGFloat
        // 富文本严守「不超过屏幕可用高 52%」，普通文本保持原档位零回归
        let richCapH = min(visible.height * 0.52, 900)
        let maxShortH: CGFloat = hasRich ? richCapH : (hasQR ? 420 : 380)
        let maxTallH: CGFloat = hasRich ? richCapH : (hasQR ? 440 : 400)

        if isShortSelection {
            // 矮选区（如单行/两行文字）：优先放在「选区 + 工具栏」整块下方 10pt，不盖原文也不撞工具栏；
            // 下方空间不足则翻到上方 10pt，再不足才居中覆盖
            let spaceBelow = (effectiveBelowY - gap) - (visible.minY + m)
            let spaceAbove = (visible.maxY - m) - (effectiveAboveY + gap)
            if spaceBelow >= minH {
                height = min(desiredH, min(maxShortH, spaceBelow))
                originY = effectiveBelowY - gap - height
            } else if spaceAbove >= minH {
                height = min(desiredH, min(maxShortH, spaceAbove))
                originY = effectiveAboveY + gap
            } else {
                height = min(desiredH, min(maxShortH, visible.height - m * 2))
                originY = visible.midY - height / 2
            }
        } else {
            // 中/高选区：居中展示在选区内，同时严格避开工具栏所在垂直区间，确保底部「复制文字」永不被遮挡
            let safeBottom: CGFloat
            let safeTop: CGFloat
            if let avoid = avoidRect {
                if toolbarIsBelow {
                    safeBottom = max(visible.minY + m, avoid.maxY + gap)
                    safeTop = visible.maxY - m
                } else {
                    safeBottom = visible.minY + m
                    safeTop = min(visible.maxY - m, avoid.minY - gap)
                }
            } else {
                safeBottom = visible.minY + m
                safeTop = visible.maxY - m
            }

            let availableH = max(minH, safeTop - safeBottom)
            height = min(desiredH, min(maxTallH, availableH))
            let centeredY = rect.midY - height / 2
            originY = max(safeBottom, min(centeredY, safeTop - height))
        }

        originY = max(visible.minY + m, min(originY, visible.maxY - height - m))
        // 视觉卡片本体（位置 / 尺寸 / 避让面板逻辑与入场微滑距离 100% 与之前一致）
        let cardRect = CGRect(
            x: originX.rounded(),
            y: originY.rounded(),
            width: width.rounded(),
            height: height.rounded()
        )
        // 窗口 = 卡片本体向外精确扩 shadowMargin：给两层光学投影留白，玻璃圆角不外翻
        return cardRect.insetBy(dx: -shadowMargin, dy: -shadowMargin)
    }
}

// MARK: - 内部子控件（Apple 质感细节）

/// 顶部可拖拽标题条：按住即可把 OCR 面板挪到一旁对照原文
@MainActor
private final class OCRHeaderDragView: NSView {
    private var dragOffset: CGPoint?

    override func resetCursorRects() {
        super.resetCursorRects()
        addCursorRect(bounds, cursor: .openHand)
    }

    override func mouseDown(with event: NSEvent) {
        guard let win = window else { return }
        let mouse = NSEvent.mouseLocation
        dragOffset = CGPoint(x: mouse.x - win.frame.minX, y: mouse.y - win.frame.minY)
    }

    override func mouseDragged(with event: NSEvent) {
        guard let win = window, let offset = dragOffset else { return }
        let mouse = NSEvent.mouseLocation
        win.setFrameOrigin(CGPoint(x: (mouse.x - offset.x).rounded(), y: (mouse.y - offset.y).rounded()))
    }

    override func mouseUp(with event: NSEvent) {
        dragOffset = nil
    }
}

/// 明暗自适应 0.5pt 发丝分隔线
@MainActor
private final class OCRHairlineView: NSView {
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        refresh()
    }
    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refresh()
    }

    private func refresh() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = DesignTokens.hair.cgColor
        }
    }
}

/// 面板外框：透明投影留白区承载 `OuterShadowView` 双层光学影；
/// 落在这圈留白上的鼠标一律返回 `nil` 直接透传，绝不偷吃桌面点击。
@MainActor
private final class OCRPanelOuterView: NSView {
    weak var cardRootView: NSView?

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let cardRootView else { return super.hitTest(point) }
        let local = convert(point, from: superview)
        return cardRootView.frame.contains(local) ? super.hitTest(point) : nil
    }
}

/// 玻璃上的极轻内卡（二维码条 / Markdown 代码底衬）：
/// 明暗自适应轻底（label α.04~.045）+ 0.5pt `hair` 发丝边，圆角连续，绝不实心厚重。
@MainActor
private final class OCRGlassInnerCardView: NSView {
    private let fillAlpha: CGFloat

    init(cornerRadius: CGFloat = 10, fillAlpha: CGFloat = 0.045) {
        self.fillAlpha = fillAlpha
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.cornerRadius = cornerRadius
        layer?.cornerCurve = .continuous
        layer?.borderWidth = 0.5
        refresh()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refresh()
    }

    private func refresh() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(fillAlpha).cgColor
            layer?.borderColor = DesignTokens.hair.cgColor
        }
    }
}

/// 二维码条左侧图标徽章：28×28 连续圆角，accent.soft 底 + accent 二维码符号
@MainActor
private final class OCRQRBadgeView: NSView {
    init() {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.cornerRadius = 8
        layer?.cornerCurve = .continuous

        let icon = NSImageView()
        icon.image = TBIcon.symbolImage(named: "qrcode", pointSize: 12.5, weight: .medium, hierarchical: true)
        icon.contentTintColor = DesignTokens.accent
        icon.translatesAutoresizingMaskIntoConstraints = false
        addSubview(icon)

        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: 28),
            heightAnchor.constraint(equalToConstant: 28),
            icon.centerXAnchor.constraint(equalTo: centerXAnchor),
            icon.centerYAnchor.constraint(equalTo: centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 15),
            icon.heightAnchor.constraint(equalToConstant: 15),
        ])
        refresh()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refresh()
    }

    private func refresh() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = DesignTokens.accentSoft.cgColor
        }
    }
}

/// 右上角 22×22 圆形关闭按钮
@MainActor
private final class OCRCloseButton: NSButton {
    private var isHot = false
    private var trackingArea: NSTrackingArea?

    init() {
        super.init(frame: .zero)
        isBordered = false
        bezelStyle = .regularSquare
        title = ""
        imagePosition = .imageOnly
        image = TBIcon.symbolImage(named: "xmark", pointSize: 10, weight: .semibold, hierarchical: false)
        toolTip = "关闭 (Esc)"
        wantsLayer = true
        layer?.cornerRadius = 11
        applyStyle()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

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

    private func applyStyle() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = isHot ? DesignTokens.fillHover.cgColor : NSColor.clear.cgColor
            contentTintColor = isHot ? DesignTokens.label1 : DesignTokens.label2
        }
    }
}

/// Apple 强调主动作按钮（图标 + 文案 + 悬停高光 + 触觉按压缩放）
@MainActor
private final class OCRPrimaryButton: NSButton {
    private var isHot = false
    private var isPressed = false
    private var trackingArea: NSTrackingArea?
    private var labelText: String
    private var hasIcon: Bool
    private let buttonHeight: CGFloat
    private let fontSize: CGFloat

    init(title: String, symbol: String?, height: CGFloat = 28, fontSize: CGFloat = 12.5) {
        self.labelText = title
        self.hasIcon = (symbol != nil)
        self.buttonHeight = height
        self.fontSize = fontSize
        super.init(frame: .zero)
        isBordered = false
        bezelStyle = .regularSquare
        if let symbol {
            imagePosition = .imageLeading
            imageHugsTitle = true
            image = TBIcon.symbolImage(named: symbol, pointSize: max(10.5, fontSize - 1), weight: .medium, hierarchical: false)
            contentTintColor = DesignTokens.labelOnAccent
        } else {
            imagePosition = .noImage
        }
        wantsLayer = true
        layer?.cornerRadius = height <= 24 ? 6 : 7
        setContentCompressionResistancePriority(.required, for: .horizontal)
        setContentHuggingPriority(.required, for: .horizontal)
        applyStyle()
    }

    /// 视图模式切换时动态换文案 / 图标（重算固有宽度，避免「复制 Markdown」被截断）
    func update(title: String, symbol: String?) {
        labelText = title
        hasIcon = (symbol != nil)
        if let symbol {
            imagePosition = .imageLeading
            imageHugsTitle = true
            image = TBIcon.symbolImage(named: symbol, pointSize: max(10.5, fontSize - 1), weight: .medium, hierarchical: false)
            contentTintColor = DesignTokens.labelOnAccent
        } else {
            imagePosition = .noImage
            image = nil
        }
        invalidateIntrinsicContentSize()
        applyStyle()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var alignmentRectInsets: NSEdgeInsets { NSEdgeInsetsZero }

    override var intrinsicContentSize: NSSize {
        let textW = (labelText as NSString).size(withAttributes: [
            .font: NSFont.systemFont(ofSize: fontSize, weight: .medium),
        ]).width
        let pad: CGFloat = buttonHeight <= 24 ? (hasIcon ? 30 : 20) : (hasIcon ? 36 : 26)
        return NSSize(width: ceil(textW) + pad, height: buttonHeight)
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
        isPressed = true
        applyStyle()
        TactilePress.animate(view: self, pressed: true, scale: 0.96)
        super.mouseDown(with: event)
        isPressed = false
        TactilePress.animate(view: self, pressed: false)
        applyStyle()
    }

    private func applyStyle() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = (isPressed ? DesignTokens.accentPress : (isHot ? DesignTokens.accentHover : DesignTokens.accent)).cgColor
        }
        attributedTitle = NSAttributedString(string: hasIcon ? " \(labelText)" : labelText, attributes: [
            .font: NSFont.systemFont(ofSize: fontSize, weight: .medium),
            .foregroundColor: DesignTokens.labelOnAccent,
        ])
    }
}

/// 轻量次级动作按钮（复制二维码 / 复制 Markdown 表格）
@MainActor
private final class OCRSecondaryButton: NSButton {
    private var isHot = false
    private var isPressed = false
    private var isActive = false
    private var trackingArea: NSTrackingArea?
    private var labelText: String
    private let buttonHeight: CGFloat
    private let fontSize: CGFloat

    init(title: String, symbol: String, height: CGFloat = 28) {
        self.labelText = title
        self.buttonHeight = height
        self.fontSize = height <= 24 ? 11.5 : 12
        super.init(frame: .zero)
        isBordered = false
        bezelStyle = .regularSquare
        imagePosition = .imageLeading
        imageHugsTitle = true
        image = TBIcon.symbolImage(named: symbol, pointSize: max(10.5, fontSize - 0.5), weight: .medium, hierarchical: false)
        wantsLayer = true
        layer?.cornerRadius = height <= 24 ? 6 : 7
        layer?.borderWidth = 0.5
        setContentCompressionResistancePriority(.required, for: .horizontal)
        setContentHuggingPriority(.required, for: .horizontal)
        applyStyle()
    }

    /// 视图模式 / 翻译态切换时动态换文案、图标与激活高亮（重算固有宽度，避免长文案被截断）
    func update(title: String, symbol: String, isActive: Bool = false) {
        labelText = title
        self.isActive = isActive
        imagePosition = .imageLeading
        imageHugsTitle = true
        image = TBIcon.symbolImage(named: symbol, pointSize: max(10.5, fontSize - 0.5), weight: .medium, hierarchical: false)
        invalidateIntrinsicContentSize()
        applyStyle()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var alignmentRectInsets: NSEdgeInsets { NSEdgeInsetsZero }

    override var intrinsicContentSize: NSSize {
        let textW = (labelText as NSString).size(withAttributes: [
            .font: NSFont.systemFont(ofSize: fontSize, weight: .medium),
        ]).width
        let pad: CGFloat = buttonHeight <= 24 ? 28 : 34
        return NSSize(width: ceil(textW) + pad, height: buttonHeight)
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
        isPressed = true
        applyStyle()
        TactilePress.animate(view: self, pressed: true, scale: 0.96)
        super.mouseDown(with: event)
        isPressed = false
        TactilePress.animate(view: self, pressed: false)
        applyStyle()
    }

    private func applyStyle() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let bg: NSColor
            let border: NSColor
            let fg: NSColor
            if isActive {
                bg = DesignTokens.accentSoft
                border = DesignTokens.accent.withAlphaComponent(0.5)
                fg = DesignTokens.accent
            } else {
                bg = isPressed ? DesignTokens.fillPress : (isHot ? DesignTokens.fillHover : DesignTokens.fill)
                border = DesignTokens.stroke
                fg = DesignTokens.label1
            }
            layer?.backgroundColor = bg.cgColor
            layer?.borderColor = border.cgColor
            contentTintColor = fg
            attributedTitle = NSAttributedString(string: " \(labelText)", attributes: [
                .font: NSFont.systemFont(ofSize: fontSize, weight: .medium),
                .foregroundColor: fg,
            ])
        }
    }
}

/// 紧凑 Apple 风格分段切换胶囊（「排版」/「Markdown」）：
/// - 24pt 高、外圆角 7pt、有 0.5pt 细描边，浮在玻璃上只是一层薄膜；
/// - 内滑块 5pt 圆角 + 极轻阴影，跟随选中项 0.16s 强缓出滑动（与 RecordingControlBar 的格式切换同语言）；
/// - hover 只抬一档填充 + 文字回归 label1，不做花哨放大。
@MainActor
private final class OCRViewModeSegment: NSView {
    var onSelect: ((OCRViewMode) -> Void)?

    private static let inset: CGFloat = 2
    private static let segmentHeight: CGFloat = 24
    private static let outerRadius: CGFloat = 7
    private static let knobRadius: CGFloat = 5
    private static let fontSize: CGFloat = 11.5

    private let modes: [OCRViewMode] = [.formatted, .markdown]
    private let names = ["排版", "Markdown"]
    private let titleLabels: [NSTextField]
    private let itemWidths: [CGFloat]
    private let knobLayer = CALayer()
    private var tracking: NSTrackingArea?
    private var isHot = false
    private var selectedMode: OCRViewMode = .formatted
    private var hasLaidOutOnce = false

    init() {
        var widths: [CGFloat] = []
        var labels: [NSTextField] = []
        for name in names {
            // 按 semibold 量宽——选中态会加粗，宽度这里一次留够，切换时不会左右抖动
            let textWidth = (name as NSString).size(withAttributes: [
                .font: NSFont.systemFont(ofSize: Self.fontSize, weight: .semibold),
            ]).width
            widths.append(max(40, ceil(textWidth) + 20))
            let label = NSTextField(labelWithString: name)
            label.font = NSFont.systemFont(ofSize: Self.fontSize, weight: .medium)
            label.alignment = .center
            label.translatesAutoresizingMaskIntoConstraints = false
            labels.append(label)
        }
        self.itemWidths = widths
        self.titleLabels = labels
        super.init(frame: .zero)

        wantsLayer = true
        translatesAutoresizingMaskIntoConstraints = false
        layer?.cornerRadius = Self.outerRadius
        layer?.cornerCurve = .continuous

        knobLayer.cornerRadius = Self.knobRadius
        knobLayer.cornerCurve = .continuous
        knobLayer.shadowColor = NSColor.black.cgColor
        knobLayer.shadowOpacity = 0.18
        knobLayer.shadowRadius = 2
        knobLayer.shadowOffset = CGSize(width: 0, height: -0.5)
        layer?.addSublayer(knobLayer)

        var cursorX = Self.inset
        for (index, label) in labels.enumerated() {
            addSubview(label)
            NSLayoutConstraint.activate([
                label.centerXAnchor.constraint(equalTo: leadingAnchor, constant: cursorX + widths[index] / 2),
                label.centerYAnchor.constraint(equalTo: centerYAnchor),
            ])
            cursorX += widths[index]
        }
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: cursorX + Self.inset),
            heightAnchor.constraint(equalToConstant: Self.segmentHeight),
        ])
        refreshAppearance()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func setMode(_ mode: OCRViewMode, animated: Bool) {
        selectedMode = mode
        refreshAppearance()
        updateKnobFrame(animated: animated && hasLaidOutOnce && !DesignTokens.Motion.reduceMotion)
    }

    private func updateKnobFrame(animated: Bool) {
        guard bounds.height > Self.inset * 2,
              let index = modes.firstIndex(of: selectedMode) else { return }
        var x = Self.inset
        for i in 0..<index { x += itemWidths[i] }
        let target = CGRect(
            x: x,
            y: Self.inset,
            width: itemWidths[index],
            height: max(0, bounds.height - Self.inset * 2)
        )
        CATransaction.begin()
        if animated {
            CATransaction.setDisableActions(false)
            CATransaction.setAnimationDuration(0.16)
            CATransaction.setAnimationTimingFunction(DesignTokens.Motion.easeOutStrong)
        } else {
            CATransaction.setDisableActions(true)
        }
        knobLayer.frame = target
        CATransaction.commit()
    }

    private func refreshAppearance() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            layer?.backgroundColor = (isHot ? DesignTokens.fillHover : DesignTokens.fill).cgColor
            layer?.borderWidth = 0.5
            layer?.borderColor = DesignTokens.stroke.cgColor
            // 深色玻璃用半透明白滑块（0.20 / hover 0.24），浅色玻璃用原生白卡滑块（0.88 / hover 0.96）
            let knobColor: NSColor = isDark
                ? NSColor.white.withAlphaComponent(isHot ? 0.24 : 0.20)
                : NSColor.white.withAlphaComponent(isHot ? 0.96 : 0.88)
            knobLayer.backgroundColor = knobColor.cgColor
            knobLayer.shadowOpacity = isDark ? 0.18 : 0.12
        }
        for (index, label) in titleLabels.enumerated() {
            let isSelected = modes[index] == selectedMode
            label.textColor = isSelected ? DesignTokens.label1 : DesignTokens.label2
            label.font = NSFont.systemFont(ofSize: Self.fontSize, weight: isSelected ? .semibold : .medium)
        }
    }

    override func layout() {
        super.layout()
        updateKnobFrame(animated: false)
        hasLaidOutOnce = true
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshAppearance()
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func hitTest(_ point: NSPoint) -> NSView? {
        bounds.contains(convert(point, from: superview)) ? self : nil
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        addCursorRect(bounds, cursor: .pointingHand)
    }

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

    override func mouseEntered(with event: NSEvent) {
        isHot = true
        refreshAppearance()
    }

    override func mouseExited(with event: NSEvent) {
        isHot = false
        refreshAppearance()
    }

    override func mouseDown(with event: NSEvent) {
        TactilePress.animate(view: self, pressed: true, scale: 0.97)
    }

    override func mouseUp(with event: NSEvent) {
        TactilePress.animate(view: self, pressed: false)
        let point = convert(event.locationInWindow, from: nil)
        guard bounds.contains(point) else { return }
        let next: OCRViewMode = point.x < Self.inset + itemWidths[0] ? modes[0] : modes[1]
        guard next != selectedMode else { return }
        setMode(next, animated: true)
        onSelect?(next)
    }
}
