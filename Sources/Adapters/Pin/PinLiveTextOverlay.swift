import AppKit
import Carbon.HIToolbox
import CoreGraphics
import NaturalLanguage
import Vision

/// 实况文本（Live Text）分析器：基于 Apple Vision `VNRecognizeTextRequest`（关闭语言纠错）
/// 与 `VNDetectBarcodesRequest`（QR），提供逐字符精确包围盒（误差 1~2px）与二维码检测。
enum PinLiveTextAnalyzer {
    /// Vision 在 macOS 15+ 全机型可用，不依赖系统实况文本开关
    static var isSupported: Bool { true }

    /// 静默分析一张图（文字 + 二维码）。失败只记日志，返回 nil。
    static func analyze(_ cgImage: CGImage) async -> PinLiveTextResult? {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    let textRequest = VNRecognizeTextRequest()
                    textRequest.recognitionLevel = .accurate
                    textRequest.recognitionLanguages = ["zh-Hans", "en-US"]
                    textRequest.automaticallyDetectsLanguage = false
                    textRequest.usesLanguageCorrection = false
                    textRequest.minimumTextHeight = 0

                    let barcodeRequest = VNDetectBarcodesRequest()
                    barcodeRequest.symbologies = [.qr]

                    let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
                    try handler.perform([textRequest, barcodeRequest])

                    let lines = extractLines(from: textRequest.results ?? [])
                    let qrPayloads = extractQRPayloads(from: barcodeRequest.results ?? [])
                    continuation.resume(returning: PinLiveTextResult(lines: lines, qrPayloads: qrPayloads))
                } catch {
                    Log.error(.pin, "pin.livetext.fail", ["err": "\(error.localizedDescription)"])
                    continuation.resume(returning: nil)
                }
            }
        }
    }

    // MARK: - Vision 结果解析与逐字坐标提取

    private static func extractLines(from observations: [VNRecognizedTextObservation]) -> [LiveTextLine] {
        var lines: [LiveTextLine] = []
        lines.reserveCapacity(observations.count)

        for observation in observations {
            guard let candidate = observation.topCandidates(1).first else { continue }
            let rawText = candidate.string
            guard !rawText.isEmpty else { continue }

            let lineRect = topLeftRect(from: observation.boundingBox)
            guard lineRect.width > 0.0005, lineRect.height > 0.0005 else { continue }

            let normalizedText = LiveTextSelectionEngine.normalizeCodeLinePunctuationIfNoCJK(rawText)
            let glyphs = extractGlyphs(for: candidate, displayText: normalizedText, lineRect: lineRect)
            guard glyphs.count == normalizedText.count else { continue }

            lines.append(LiveTextLine(
                text: normalizedText,
                normalizedRect: lineRect,
                glyphs: glyphs
            ))
        }

        return LiveTextSelectionEngine.sortLines(lines)
    }

    private static func extractGlyphs(
        for candidate: VNRecognizedText,
        displayText: String,
        lineRect: CGRect
    ) -> [LiveTextGlyph] {
        let text = candidate.string
        let indices = Array(text.indices)
        let displayChars = Array(displayText)
        let count = indices.count
        guard count > 0, displayChars.count == count else { return [] }

        var rawRects = [CGRect?](repeating: nil, count: count)
        for (i, idx) in indices.enumerated() {
            let next = text.index(after: idx)
            if let box = try? candidate.boundingBox(for: idx..<next)?.boundingBox,
               box.width > 0.0005, box.height > 0.0005 {
                rawRects[i] = topLeftRect(from: box)
            }
        }

        let subdividedRects = LiveTextSelectionEngine.subdivideSharedWordBoxes(rawRects, characters: displayChars)
        let resolvedRects = interpolateMissingRects(subdividedRects, lineRect: lineRect)
        var glyphs: [LiveTextGlyph] = []
        glyphs.reserveCapacity(count)
        for i in 0..<count {
            glyphs.append(LiveTextGlyph(character: displayChars[i], normalizedRect: resolvedRects[i]))
        }
        return glyphs
    }

    /// 对未能返回字框的字符（空格或极窄标点），在相邻已命中字框（或行框边缘）间做线性插值，
    /// 保证 `glyphs.count == text.count` 100% 严格一一对应。
    private static func interpolateMissingRects(
        _ rawRects: [CGRect?],
        lineRect: CGRect
    ) -> [CGRect] {
        let count = rawRects.count
        var resolved = [CGRect](repeating: lineRect, count: count)

        let validIndices = rawRects.indices.filter { rawRects[$0] != nil }
        guard let firstValid = validIndices.first else {
            // 整行都无字框时退化为按字符数等分行框
            let step = lineRect.width / CGFloat(count)
            for i in 0..<count {
                resolved[i] = CGRect(
                    x: lineRect.minX + step * CGFloat(i),
                    y: lineRect.minY,
                    width: step,
                    height: lineRect.height
                )
            }
            return resolved
        }

        for idx in validIndices {
            resolved[idx] = rawRects[idx]!
        }

        // 首部缺失段：在行左缘与首个已命中字框之间等分
        if firstValid > 0 {
            let anchor = resolved[firstValid]
            let spanStart = min(lineRect.minX, anchor.minX)
            let spanEnd = max(spanStart, anchor.minX)
            let step = (spanEnd - spanStart) / CGFloat(firstValid)
            for i in 0..<firstValid {
                resolved[i] = CGRect(
                    x: spanStart + step * CGFloat(i),
                    y: anchor.minY,
                    width: step,
                    height: anchor.height
                )
            }
        }

        // 中间缺失段：在左右两个已命中字框之间等分
        for pos in 0..<(validIndices.count - 1) {
            let leftIdx = validIndices[pos]
            let rightIdx = validIndices[pos + 1]
            let gap = rightIdx - leftIdx - 1
            guard gap > 0 else { continue }

            let leftRect = resolved[leftIdx]
            let rightRect = resolved[rightIdx]
            let spanStart = leftRect.maxX
            let spanEnd = max(spanStart, rightRect.minX)
            let step = (spanEnd - spanStart) / CGFloat(gap)
            let y = min(leftRect.minY, rightRect.minY)
            let maxY = max(leftRect.maxY, rightRect.maxY)
            for offset in 0..<gap {
                resolved[leftIdx + 1 + offset] = CGRect(
                    x: spanStart + step * CGFloat(offset),
                    y: y,
                    width: step,
                    height: max(0.0005, maxY - y)
                )
            }
        }

        // 尾部缺失段：在末个已命中字框与行右缘之间等分
        if let lastValid = validIndices.last, lastValid < count - 1 {
            let anchor = resolved[lastValid]
            let tailCount = count - 1 - lastValid
            let spanStart = anchor.maxX
            let spanEnd = max(spanStart, lineRect.maxX)
            let step = (spanEnd - spanStart) / CGFloat(tailCount)
            for offset in 0..<tailCount {
                resolved[lastValid + 1 + offset] = CGRect(
                    x: spanStart + step * CGFloat(offset),
                    y: anchor.minY,
                    width: step,
                    height: anchor.height
                )
            }
        }

        return resolved
    }

    private static func extractQRPayloads(from observations: [VNBarcodeObservation]) -> [String] {
        var seen = Set<String>()
        var payloads: [String] = []
        for observation in observations {
            guard let raw = observation.payloadStringValue else { continue }
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, seen.insert(trimmed).inserted else { continue }
            payloads.append(trimmed)
        }
        return payloads
    }

    /// Vision 归一化坐标（左下原点 Y-up）→ 左上原点 Y-down 归一化坐标（0...1）。
    private static func topLeftRect(from bb: CGRect) -> CGRect {
        let minX = min(max(0, bb.minX), 1)
        let maxX = min(max(minX, bb.maxX), 1)
        let minY = min(max(0, 1.0 - bb.maxY), 1)
        let maxY = min(max(minY, 1.0 - bb.minY), 1)
        return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }
}

/// 实况文本宿主容器视图：与 `PinContentView` 共用 `isFlipped == true` 左上原点坐标系，
/// 归一化坐标直接乘以 `bounds.size` 即可像素级贴合图像，任意缩放零漂移。
@MainActor
final class PinLiveTextHostView: NSView {
    private enum DragMode {
        case none
        case character(anchor: LiveTextPosition)
        case word(anchorSelection: LiveTextSelection)
        case line(anchorSelection: LiveTextSelection)
    }

    /// 是否处于划词态
    private(set) var isActive = false

    /// 划词态下的滚轮/捏合透传：缩放与 ⌥ 透明度调节照常可用
    var onScrollWheel: ((NSEvent) -> Void)?
    var onMagnify: ((NSEvent) -> Void)?
    /// 右键「复制选中文字」完成通知（复用贴图 HUD 提示）
    var onCopyCompleted: (() -> Void)?
    /// 译文气泡反馈 / 空选区轻提示通知（复用贴图 HUD 提示）
    var onShowHUD: ((String) -> Void)?
    /// 右键「退出实况文本」通知
    var onRequestExit: (() -> Void)?

    private var result: PinLiveTextResult?
    private var selection: LiveTextSelection?
    private var dragMode: DragMode = .none
    private var trackingArea: NSTrackingArea?
    private var isShowingIBeam = false
    private var translationEpoch: UInt64 = 0
    nonisolated(unsafe) private var translationTask: Task<Void, Never>?
    nonisolated(unsafe) private var translateBubblePanel: PinTranslateBubblePanel?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = PinContentView.cornerRadius
        layer?.masksToBounds = true
        isHidden = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("PinLiveTextHostView 只走代码创建") }

    deinit {
        translationTask?.cancel()
        if let panel = translateBubblePanel {
            DispatchQueue.main.async {
                panel.dismiss()
            }
        }
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if newWindow == nil {
            dismissTranslateBubbleIfVisible()
        }
    }

    // MARK: - 坐标与首次响应

    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func layout() {
        super.layout()
        needsDisplay = true
    }

    // MARK: - 状态

    /// 当前是否有非空选中片段
    var hasSelection: Bool {
        guard isActive, let selection else { return false }
        return !selection.isEmpty
    }

    /// 当前选中的文字（未激活或无选区时恒为空）
    var selectedText: String {
        guard isActive, let result, let selection, !selection.isEmpty else { return "" }
        return LiveTextSelectionEngine.selectedText(for: selection, in: result)
    }

    // MARK: - 会话开关

    func activate(with result: PinLiveTextResult) {
        self.result = result
        selection = nil
        dragMode = .none
        isActive = true
        isHidden = false
        needsDisplay = true
    }

    func deactivate() {
        dismissTranslateBubbleIfVisible()
        selection = nil
        result = nil
        dragMode = .none
        isActive = false
        isHidden = true
        resetCursorIfNeeded()
        needsDisplay = true
    }

    func clearSelection() {
        dismissTranslateBubbleIfVisible()
        selection = nil
        dragMode = .none
        needsDisplay = true
    }

    func selectAllText() {
        guard isActive, let result else { return }
        dismissTranslateBubbleIfVisible()
        selection = LiveTextSelectionEngine.selectAll(in: result)
        needsDisplay = true
    }

    /// 若译文气泡正在显示，优雅关闭并取消在途翻译任务；返回此前是否处于显示态。
    @discardableResult
    func dismissTranslateBubbleIfVisible() -> Bool {
        translationEpoch &+= 1
        translationTask?.cancel()
        translationTask = nil
        guard let panel = translateBubblePanel else { return false }
        let wasVisible = panel.isVisible
        panel.dismiss()
        translateBubblePanel = nil
        return wasVisible
    }

    /// 离线翻译当前划选文字，并在选区下方（底部放不下时翻到上方）弹出轻液态玻璃译文气泡。
    @MainActor
    func translateSelectedText() {
        guard isActive else { return }
        let text = selectedText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else {
            onShowHUD?("请先划选要翻译的文字")
            return
        }
        guard let anchorScreenRect = selectionScreenRect() else {
            return
        }

        translationEpoch &+= 1
        let epoch = translationEpoch
        translationTask?.cancel()
        translationTask = nil

        let bubble: PinTranslateBubblePanel
        if let existing = translateBubblePanel {
            bubble = existing
        } else {
            let created = PinTranslateBubblePanel()
            created.onRequestDismiss = { [weak self] in
                self?.dismissTranslateBubbleIfVisible()
            }
            created.onCopyCompleted = { [weak self] in
                self?.onShowHUD?("已复制")
            }
            translateBubblePanel = created
            bubble = created
        }

        let anchorWin = window
        bubble.presentLoading(anchorScreenRect: anchorScreenRect, ownerWindow: anchorWin)

        let targetLang = AppCoordinatorShared.coordinator?.settings.aiWorkflowConfig.translationTargetLanguage ?? "zh-Hans"
        translationTask = Task { @MainActor [weak self] in
            do {
                let translation = try await AppleOfflineTranslator.shared.translateWithSystemPromptIfNeeded(
                    text,
                    preferredTargetLanguage: targetLang,
                    anchorWindow: anchorWin
                )
                guard let self,
                      !Task.isCancelled,
                      self.translationEpoch == epoch,
                      self.isActive,
                      let panel = self.translateBubblePanel,
                      panel.isVisible else {
                    return
                }
                self.translationTask = nil
                panel.showSuccess(translation, anchorScreenRect: anchorScreenRect)
            } catch is CancellationError {
                return
            } catch {
                guard let self,
                      !Task.isCancelled,
                      self.translationEpoch == epoch,
                      self.isActive,
                      let panel = self.translateBubblePanel,
                      panel.isVisible else {
                    return
                }
                self.translationTask = nil
                panel.showFailure(Self.formatTranslationError(error), anchorScreenRect: anchorScreenRect)
            }
        }
    }

    /// 复制选中文字。返回 false 表示「当前没有选区」（调用方据此降级为复制图像）。
    @discardableResult
    func copySelectedText() -> Bool {
        guard isActive, let result, let selection, !selection.isEmpty else { return false }
        let text = LiveTextSelectionEngine.selectedText(for: selection, in: result)
        guard !text.isEmpty else { return false }
        Self.writeTextToPasteboard(text)
        return true
    }

    /// 文本写剪贴板：优先走合成根注入的端口（带统一日志），未初始化时直写 NSPasteboard
    private static func writeTextToPasteboard(_ text: String, origin: TextClipboardOrigin = .snapcutOCR) {
        let ok: Bool
        if let clipboard = AppCoordinatorShared.deps?.clipboard {
            ok = clipboard.writeText(text)
        } else {
            let pasteboard = NSPasteboard.general
            pasteboard.clearContents()
            ok = pasteboard.setString(text, forType: .string)
            if ok {
                _ = pasteboard.setData(Data([1]), forType: ClipboardWriter.ownWriteMarkerType)
                ClipboardWriter.markOwnWrite()
            }
            Log.event(.clipboard, "clipboard.write", [
                "fmts": "text", "bytes": "\(text.utf8.count)", "ok": "\(ok)",
            ])
        }
        if ok {
            TextClipboardStore.shared.record(
                text: text,
                sourceApp: "Snapcut",
                sourceBundleID: Bundle.main.bundleIdentifier,
                origin: origin
            )
        }
    }

    // MARK: - 光标跟踪

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseMoved(with event: NSEvent) {
        guard isActive, let result else {
            resetCursorIfNeeded()
            return
        }
        // 鼠标停在右上角悬停按钮上时，让位于按钮自带的 pointingHand 光标
        guard window?.contentView?.hitTest(event.locationInWindow) === self else {
            isShowingIBeam = false
            return
        }
        let p = clampedNormalizedPoint(from: event)
        if LiveTextSelectionEngine.hasText(at: p, in: result) {
            if !isShowingIBeam {
                NSCursor.iBeam.set()
                isShowingIBeam = true
            }
        } else {
            resetCursorIfNeeded()
        }
    }

    override func mouseExited(with event: NSEvent) {
        resetCursorIfNeeded()
    }

    private func resetCursorIfNeeded() {
        if isShowingIBeam {
            NSCursor.arrow.set()
            isShowingIBeam = false
        }
    }

    // MARK: - 鼠标划词

    override func mouseDown(with event: NSEvent) {
        guard isActive, let result else { return }
        dismissTranslateBubbleIfVisible()
        if let superview {
            window?.makeFirstResponder(superview)
        }
        let p = normalizedPointForSelection(from: event)

        if event.clickCount >= 3 {
            if let lineSel = LiveTextSelectionEngine.lineSelection(at: p, in: result) {
                selection = lineSel
                dragMode = .line(anchorSelection: lineSel)
            } else {
                selection = nil
                dragMode = .none
            }
        } else if event.clickCount == 2 {
            if let wordSel = LiveTextSelectionEngine.wordSelection(
                at: p,
                in: result,
                cjkWordRangeProvider: Self.cjkWordRange(in:at:)
            ) {
                selection = wordSel
                dragMode = .word(anchorSelection: wordSel)
            } else {
                selection = nil
                dragMode = .none
            }
        } else {
            if event.modifierFlags.contains(.shift),
               let existing = selection,
               let pos = LiveTextSelectionEngine.caretPosition(at: p, in: result) {
                selection = LiveTextSelection(anchor: existing.anchor, extent: pos)
                dragMode = .character(anchor: existing.anchor)
            } else if let pos = LiveTextSelectionEngine.caretPosition(at: p, in: result) {
                selection = LiveTextSelection(anchor: pos, extent: pos)
                dragMode = .character(anchor: pos)
            } else {
                selection = nil
                dragMode = .none
            }
        }
        needsDisplay = true
    }

    override func mouseDragged(with event: NSEvent) {
        guard isActive, let result else { return }
        let p = normalizedPointForSelection(from: event)

        switch dragMode {
        case .none:
            return
        case .character(let anchor):
            if let pos = LiveTextSelectionEngine.caretPosition(at: p, in: result) {
                selection = LiveTextSelection(anchor: anchor, extent: pos)
            }
        case .word(let anchorSel):
            if let currentWord = LiveTextSelectionEngine.wordSelection(
                at: p,
                in: result,
                cjkWordRangeProvider: Self.cjkWordRange(in:at:)
            ) {
                selection = LiveTextSelectionEngine.union(anchorSel, currentWord)
            } else if let pos = LiveTextSelectionEngine.caretPosition(at: p, in: result) {
                if pos < anchorSel.lower {
                    selection = LiveTextSelection(anchor: anchorSel.upper, extent: pos)
                } else if pos > anchorSel.upper {
                    selection = LiveTextSelection(anchor: anchorSel.lower, extent: pos)
                } else {
                    selection = anchorSel
                }
            }
        case .line(let anchorSel):
            if let currentLine = LiveTextSelectionEngine.lineSelection(at: p, in: result) {
                selection = LiveTextSelectionEngine.union(anchorSel, currentLine)
            }
        }
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        dragMode = .none
    }

    // MARK: - 右键菜单

    override func rightMouseDown(with event: NSEvent) {
        guard isActive, hasSelection else {
            superview?.rightMouseDown(with: event)
            return
        }
        let menu = NSMenu()
        menu.autoenablesItems = false

        let copyItem = NSMenuItem(title: "复制选中文字 (⌘C)", action: #selector(menuCopySelectedText), keyEquivalent: "")
        copyItem.target = self
        menu.addItem(copyItem)

        let translateItem = NSMenuItem(title: "翻译选中文字 (⌘L)", action: #selector(menuTranslateSelectedText), keyEquivalent: "")
        translateItem.target = self
        translateItem.image = TBIcon.symbolImage(
            named: NSImage(systemSymbolName: "translate", accessibilityDescription: nil) != nil
                ? "translate"
                : "character.book.closed",
            pointSize: 13,
            weight: .medium,
            hierarchical: false
        )
        menu.addItem(translateItem)

        let selectAllItem = NSMenuItem(title: "全选文字 (⌘A)", action: #selector(menuSelectAllText), keyEquivalent: "")
        selectAllItem.target = self
        menu.addItem(selectAllItem)

        menu.addItem(.separator())

        let exitItem = NSMenuItem(title: "退出实况文本 (Esc)", action: #selector(menuExitLiveText), keyEquivalent: "")
        exitItem.target = self
        menu.addItem(exitItem)

        let point = convert(event.locationInWindow, from: nil)
        menu.popUp(positioning: nil, at: point, in: self)
    }

    override func rightMouseDragged(with event: NSEvent) {
        guard !(isActive && hasSelection) else { return }
        superview?.rightMouseDragged(with: event)
    }

    override func rightMouseUp(with event: NSEvent) {
        guard !(isActive && hasSelection) else { return }
        superview?.rightMouseUp(with: event)
    }

    @objc private func menuCopySelectedText() {
        if copySelectedText() {
            onCopyCompleted?()
        }
    }

    @objc private func menuTranslateSelectedText() {
        translateSelectedText()
    }

    @objc private func menuSelectAllText() {
        selectAllText()
    }

    @objc private func menuExitLiveText() {
        onRequestExit?()
    }

    // MARK: - 绘制

    override func draw(_ dirtyRect: NSRect) {
        guard isActive, let result, let selection, !selection.isEmpty,
              let ctx = NSGraphicsContext.current?.cgContext else {
            return
        }
        let width = bounds.width
        let height = bounds.height
        guard width > 0, height > 0 else { return }

        let normRects = LiveTextSelectionEngine.selectionRects(for: selection, in: result)
        guard !normRects.isEmpty else { return }

        let fillColor = DesignTokens.accent.withAlphaComponent(0.30).cgColor
        let strokeColor = DesignTokens.accent.withAlphaComponent(0.45).cgColor

        for normRect in normRects {
            let viewRect = CGRect(
                x: normRect.minX * width,
                y: normRect.minY * height,
                width: normRect.width * width,
                height: normRect.height * height
            )
            guard viewRect.width > 0.5, viewRect.height > 0.5 else { continue }

            let radius = min(2.5, min(viewRect.width, viewRect.height) * 0.5)
            let fillPath = CGPath(roundedRect: viewRect, cornerWidth: radius, cornerHeight: radius, transform: nil)
            ctx.setFillColor(fillColor)
            ctx.addPath(fillPath)
            ctx.fillPath()

            let strokeRect = viewRect.insetBy(dx: 0.25, dy: 0.25)
            if strokeRect.width > 0.5, strokeRect.height > 0.5 {
                let strokeRadius = min(radius, min(strokeRect.width, strokeRect.height) * 0.5)
                let strokePath = CGPath(
                    roundedRect: strokeRect,
                    cornerWidth: strokeRadius,
                    cornerHeight: strokeRadius,
                    transform: nil
                )
                ctx.setStrokeColor(strokeColor)
                ctx.setLineWidth(0.5)
                ctx.addPath(strokePath)
                ctx.strokePath()
            }
        }
    }

    // MARK: - 交互透传保护

    /// 未激活 → 完全透传（贴图拖动/双击/右键照旧）；激活态按住 ⌘ → 同样透传，
    /// 让「⌘拖整组移动」在划词态下依然可用。
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard isActive else { return nil }
        guard !NSEvent.modifierFlags.contains(.command) else { return nil }
        return super.hitTest(point)
    }

    override func scrollWheel(with event: NSEvent) {
        // 划词态依然要能滚轮缩放 / ⌥+滚轮调透明度
        onScrollWheel?(event)
    }

    override func magnify(with event: NSEvent) {
        onMagnify?(event)
    }

    // MARK: - 坐标与中文分词辅助

    private func clampedNormalizedPoint(from event: NSEvent) -> CGPoint {
        let local = convert(event.locationInWindow, from: nil)
        guard bounds.width > 0, bounds.height > 0 else { return .zero }
        return CGPoint(
            x: min(max(local.x / bounds.width, 0), 1),
            y: min(max(local.y / bounds.height, 0), 1)
        )
    }

    /// 拖动时将坐标夹紧到 `[0, 1]`，同时若指针超出视图上下边缘，自动延伸到首行首字 / 末行末字。
    private func normalizedPointForSelection(from event: NSEvent) -> CGPoint {
        let local = convert(event.locationInWindow, from: nil)
        guard bounds.width > 0, bounds.height > 0 else { return .zero }
        let rawX = local.x / bounds.width
        let rawY = local.y / bounds.height
        if rawY < 0 {
            return CGPoint(x: 0, y: -1)
        }
        if rawY > 1 {
            return CGPoint(x: 1, y: 2)
        }
        return CGPoint(
            x: min(max(rawX, 0), 1),
            y: min(max(rawY, 0), 1)
        )
    }

    private static func cjkWordRange(in text: String, at charOffset: Int) -> Range<Int>? {
        guard charOffset >= 0, charOffset < text.count else { return nil }
        let targetIndex = text.index(text.startIndex, offsetBy: charOffset)
        let nextIndex = text.index(after: targetIndex)
        let tokenizer = NLTokenizer(unit: .word)
        tokenizer.string = text
        let tokenRange = tokenizer.tokenRange(for: targetIndex..<nextIndex)
        guard !tokenRange.isEmpty else { return nil }
        let lower = text.distance(from: text.startIndex, to: tokenRange.lowerBound)
        let upper = text.distance(from: text.startIndex, to: tokenRange.upperBound)
        guard lower < upper else { return nil }
        return lower..<upper
    }

    private func selectionScreenRect() -> CGRect? {
        guard isActive, let result, let selection, !selection.isEmpty, let window else {
            return nil
        }
        let normRects = LiveTextSelectionEngine.selectionRects(for: selection, in: result)
        guard let firstNorm = normRects.first else { return nil }
        let unionNorm = normRects.dropFirst().reduce(firstNorm) { $0.union($1) }
        let localRect = CGRect(
            x: unionNorm.minX * bounds.width,
            y: unionNorm.minY * bounds.height,
            width: unionNorm.width * bounds.width,
            height: unionNorm.height * bounds.height
        )
        let windowRect = convert(localRect, to: nil)
        return window.convertToScreen(windowRect)
    }

    private static func formatTranslationError(_ error: Error) -> String {
        if let translationError = error as? OfflineTranslationError {
            switch translationError {
            case .emptyInput:
                return "选中内容为空，无法翻译。"
            case .unsupportedLanguagePair(let source, let target):
                let srcName = AppleOfflineTranslator.displayName(for: source)
                let dstName = AppleOfflineTranslator.displayName(for: target)
                return "暂不支持「\(srcName) → \(dstName)」的离线翻译。"
            case .languagePackDownloadRequired(let source, let target):
                let srcName = AppleOfflineTranslator.displayName(for: source)
                let dstName = AppleOfflineTranslator.displayName(for: target)
                return "缺少「\(srcName) → \(dstName)」离线语言包，请在系统设置下载后重试。"
            case .translationFailed(let reason):
                let trimmed = reason.trimmingCharacters(in: .whitespacesAndNewlines)
                return trimmed.isEmpty ? "离线翻译失败，请稍后重试。" : trimmed
            }
        }
        let message = error.localizedDescription.trimmingCharacters(in: .whitespacesAndNewlines)
        return message.isEmpty ? "离线翻译失败，请稍后重试。" : message
    }
}

// MARK: - 离线译文轻液态玻璃气泡

/// 贴图实况文本译文气泡：恒定浅色磨砂玻璃圆角卡（无边框黑线 + `OuterShadowView` 双层投影），
/// 锚定在划词选区正下方（放不下时自动翻至上方），支持选中译文、超长滚动、一键复制与 Esc / 外点关闭。
@MainActor
final class PinTranslateBubblePanel: NSPanel {
    private enum Spec {
        static let maxCardWidth: CGFloat = 320
        static let minCardWidth: CGFloat = 216
        static let loadingCardWidth: CGFloat = 178
        static let loadingCardHeight: CGFloat = 42
        static let maxCardHeight: CGFloat = 220
        static let shadowMargin: CGFloat = 14
        static let cornerRadius: CGFloat = 12
        static let paddingH: CGFloat = 12
        static let topPadding: CGFloat = 10
        static let headerHeight: CGFloat = 20
        static let bodyTopGap: CGFloat = 6
        static let bodyBottomGap: CGFloat = 8
        static let footerHeight: CGFloat = 34
        static let failureBottomPadding: CGFloat = 12
        static let anchorGap: CGFloat = 8
        static let screenMargin: CGFloat = 10
    }

    var onRequestDismiss: (() -> Void)?
    var onCopyCompleted: (() -> Void)?

    private weak var ownerWindow: NSWindow?
    private let outerView = PinTranslateBubbleOuterView()
    private let shadowHost: OuterShadowView
    private let cardRoot = NSView()
    private let cardContent = NSView()

    private let headerIcon = NSImageView()
    private let spinner = NSProgressIndicator()
    private let headerLabel = NSTextField(labelWithString: "")
    private let closeButton = PinTranslateCloseButton()

    private let scrollView = NSScrollView()
    private let textView = NSTextView()
    private let footerDivider = NSView()
    private let copyButton = PinTranslateCopyButton()

    private var currentTranslatedText: String = ""
    nonisolated(unsafe) private var localKeyMonitor: Any?
    nonisolated(unsafe) private var localMouseMonitor: Any?
    nonisolated(unsafe) private var globalMouseMonitor: Any?
    nonisolated(unsafe) private var copyFeedbackTask: Task<Void, Never>?

    init() {
        self.shadowHost = OuterShadowView(
            spec: .pill,
            margin: Spec.shadowMargin,
            cornerRadius: Spec.cornerRadius
        )
        super.init(
            contentRect: NSRect(
                x: 0,
                y: 0,
                width: Spec.loadingCardWidth + Spec.shadowMargin * 2,
                height: Spec.loadingCardHeight + Spec.shadowMargin * 2
            ),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        appearance = NSAppearance(named: .aqua)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        ignoresMouseEvents = false
        level = NSWindow.Level(rawValue: NSWindow.Level.floating.rawValue + 10)
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        isReleasedWhenClosed = false

        buildUI()
    }

    override var canBecomeKey: Bool { true }

    deinit {
        if let localKeyMonitor {
            NSEvent.removeMonitor(localKeyMonitor)
        }
        if let localMouseMonitor {
            NSEvent.removeMonitor(localMouseMonitor)
        }
        if let globalMouseMonitor {
            NSEvent.removeMonitor(globalMouseMonitor)
        }
        copyFeedbackTask?.cancel()
    }

    func presentLoading(anchorScreenRect: CGRect, ownerWindow: NSWindow?) {
        self.ownerWindow = ownerWindow
        currentTranslatedText = ""
        copyFeedbackTask?.cancel()
        copyFeedbackTask = nil
        copyButton.setCopied(false)

        spinner.isHidden = false
        spinner.startAnimation(nil)
        headerIcon.isHidden = true
        headerLabel.stringValue = "正在离线翻译…"
        headerLabel.textColor = DesignTokens.label2

        scrollView.isHidden = true
        footerDivider.isHidden = true
        copyButton.isHidden = true
        textView.string = ""

        let cardSize = CGSize(width: Spec.loadingCardWidth, height: Spec.loadingCardHeight)
        applyLayout(cardSize: cardSize, isLoading: true, showFooter: false, textContentHeight: 0)
        let panelFrame = computePanelFrame(cardSize: cardSize, anchorScreenRect: anchorScreenRect)
        setFrame(panelFrame, display: true)
        installMonitors()
        orderFrontRegardless()
    }

    func showSuccess(_ result: OfflineTranslationResult, anchorScreenRect: CGRect) {
        currentTranslatedText = result.translatedText
        copyFeedbackTask?.cancel()
        copyFeedbackTask = nil
        copyButton.setCopied(false)

        spinner.stopAnimation(nil)
        spinner.isHidden = true

        let srcName = AppleOfflineTranslator.displayName(for: result.sourceLanguageCode)
        let dstName = AppleOfflineTranslator.displayName(for: result.targetLanguageCode)
        headerIcon.image = TBIcon.symbolImage(
            named: NSImage(systemSymbolName: "translate", accessibilityDescription: nil) != nil
                ? "translate"
                : "character.book.closed",
            pointSize: 11,
            weight: .medium,
            hierarchical: false
        )
        headerIcon.contentTintColor = DesignTokens.accent
        headerIcon.isHidden = false
        headerLabel.stringValue = "\(srcName) → \(dstName)"
        headerLabel.textColor = DesignTokens.label2

        scrollView.isHidden = false
        footerDivider.isHidden = false
        copyButton.isHidden = false

        let attributed = makeBodyAttributedString(result.translatedText, color: DesignTokens.label1)
        textView.textStorage?.setAttributedString(attributed)

        let layout = measureCardLayout(for: attributed, headerTitle: headerLabel.stringValue, showFooter: true)
        applyLayout(
            cardSize: layout.cardSize,
            isLoading: false,
            showFooter: true,
            textContentHeight: layout.textContentHeight
        )
        let panelFrame = computePanelFrame(cardSize: layout.cardSize, anchorScreenRect: anchorScreenRect)
        setFrame(panelFrame, display: true)
        textView.scrollToBeginningOfDocument(nil)
    }

    func showFailure(_ message: String, anchorScreenRect: CGRect) {
        currentTranslatedText = ""
        copyFeedbackTask?.cancel()
        copyFeedbackTask = nil
        copyButton.setCopied(false)

        spinner.stopAnimation(nil)
        spinner.isHidden = true

        headerIcon.image = TBIcon.symbolImage(
            named: "exclamationmark.triangle.fill",
            pointSize: 11,
            weight: .medium,
            hierarchical: false
        )
        headerIcon.contentTintColor = DesignTokens.statusWarn
        headerIcon.isHidden = false
        headerLabel.stringValue = "离线翻译失败"
        headerLabel.textColor = DesignTokens.label2

        scrollView.isHidden = false
        footerDivider.isHidden = true
        copyButton.isHidden = true

        let attributed = makeBodyAttributedString(message, color: DesignTokens.label1)
        textView.textStorage?.setAttributedString(attributed)

        let layout = measureCardLayout(for: attributed, headerTitle: headerLabel.stringValue, showFooter: false)
        applyLayout(
            cardSize: layout.cardSize,
            isLoading: false,
            showFooter: false,
            textContentHeight: layout.textContentHeight
        )
        let panelFrame = computePanelFrame(cardSize: layout.cardSize, anchorScreenRect: anchorScreenRect)
        setFrame(panelFrame, display: true)
        textView.scrollToBeginningOfDocument(nil)
    }

    func dismiss() {
        removeMonitors()
        copyFeedbackTask?.cancel()
        copyFeedbackTask = nil
        spinner.stopAnimation(nil)
        ownerWindow = nil
        orderOut(nil)
    }

    // MARK: - 构建视图

    private func buildUI() {
        outerView.wantsLayer = true
        outerView.cardRootView = cardRoot
        contentView = outerView

        outerView.addSubview(shadowHost)

        cardRoot.wantsLayer = true
        outerView.addSubview(cardRoot)

        let glassSurface = DesignTokens.Mat.frostedContentGlass(
            cornerRadius: Spec.cornerRadius,
            tintAlpha: 0.58
        )
        let glassHost = glassSurface.hostView
        glassHost.autoresizingMask = [.width, .height]
        glassHost.frame = cardRoot.bounds
        cardRoot.addSubview(glassHost)

        cardContent.wantsLayer = true
        cardContent.appearance = NSAppearance(named: .aqua)
        cardContent.autoresizingMask = [.width, .height]
        cardContent.frame = cardRoot.bounds
        cardRoot.addSubview(cardContent)

        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        cardContent.addSubview(spinner)

        headerIcon.imageScaling = .scaleProportionallyDown
        cardContent.addSubview(headerIcon)

        headerLabel.font = NSFont.systemFont(ofSize: 11, weight: .semibold)
        headerLabel.textColor = DesignTokens.label2
        headerLabel.lineBreakMode = .byTruncatingTail
        headerLabel.maximumNumberOfLines = 1
        cardContent.addSubview(headerLabel)

        closeButton.target = self
        closeButton.action = #selector(closeTapped)
        cardContent.addSubview(closeButton)

        textView.isEditable = false
        textView.isSelectable = true
        textView.drawsBackground = false
        textView.isRichText = false
        textView.importsGraphics = false
        textView.allowsUndo = false
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.textContainerInset = NSSize(width: 0, height: 1)
        textView.textContainer?.lineFragmentPadding = 0
        textView.textContainer?.widthTracksTextView = true

        scrollView.documentView = textView
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.scrollerStyle = .overlay
        cardContent.addSubview(scrollView)

        footerDivider.wantsLayer = true
        footerDivider.layer?.backgroundColor = DesignTokens.hair.cgColor
        cardContent.addSubview(footerDivider)

        copyButton.target = self
        copyButton.action = #selector(copyTapped)
        cardContent.addSubview(copyButton)
    }

    // MARK: - 尺寸测量与布局

    private func makeBodyAttributedString(_ text: String, color: NSColor) -> NSAttributedString {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = 3.5
        paragraph.lineBreakMode = .byWordWrapping
        return NSAttributedString(
            string: text,
            attributes: [
                .font: DesignTokens.Font.body,
                .foregroundColor: color,
                .paragraphStyle: paragraph,
            ]
        )
    }

    private func measureCardLayout(
        for attributed: NSAttributedString,
        headerTitle: String,
        showFooter: Bool
    ) -> (cardSize: CGSize, textContentHeight: CGFloat) {
        let headerTextWidth = (headerTitle as NSString).size(withAttributes: [
            .font: NSFont.systemFont(ofSize: 11, weight: .semibold),
        ]).width
        let minHeaderWidth = Spec.paddingH * 2 + 14 + 5 + ceil(headerTextWidth) + 8 + 20

        let unwrappedWidth = ceil(attributed.boundingRect(
            with: NSSize(width: CGFloat.greatestFiniteMagnitude, height: 40),
            options: [.usesLineFragmentOrigin, .usesFontLeading]
        ).width) + Spec.paddingH * 2 + 4

        let cardWidth = min(
            Spec.maxCardWidth,
            max(Spec.minCardWidth, max(minHeaderWidth, unwrappedWidth))
        ).rounded(.up)

        let textWidth = max(80, cardWidth - Spec.paddingH * 2)
        let measuredHeight = ceil(measureTextHeight(attributed, width: textWidth)) + 4
        let overhead = Spec.topPadding + Spec.headerHeight + Spec.bodyTopGap
            + (showFooter ? (Spec.bodyBottomGap + Spec.footerHeight) : Spec.failureBottomPadding)
        let maxBodyHeight = max(28, Spec.maxCardHeight - overhead)
        let bodyHeight = min(maxBodyHeight, max(22, measuredHeight))
        let cardHeight = min(Spec.maxCardHeight, (overhead + bodyHeight).rounded(.up))
        return (CGSize(width: cardWidth, height: cardHeight), max(bodyHeight, measuredHeight))
    }

    private func measureTextHeight(_ attributed: NSAttributedString, width: CGFloat) -> CGFloat {
        let storage = NSTextStorage(attributedString: attributed)
        let container = NSTextContainer(size: NSSize(width: width, height: .greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        let manager = NSLayoutManager()
        manager.addTextContainer(container)
        storage.addLayoutManager(manager)
        manager.ensureLayout(for: container)
        return manager.usedRect(for: container).height
    }

    private func applyLayout(
        cardSize: CGSize,
        isLoading: Bool,
        showFooter: Bool,
        textContentHeight: CGFloat
    ) {
        let m = Spec.shadowMargin
        let totalSize = CGSize(width: cardSize.width + m * 2, height: cardSize.height + m * 2)
        outerView.frame = CGRect(origin: .zero, size: totalSize)
        shadowHost.frame = outerView.bounds
        shadowHost.refreshGeometry()

        cardRoot.frame = CGRect(x: m, y: m, width: cardSize.width, height: cardSize.height)
        cardContent.frame = cardRoot.bounds

        // AppKit 默认 Y-up 坐标：maxY 为顶部
        let closeSide: CGFloat = 20
        let closeX = cardSize.width - Spec.paddingH - closeSide + 2
        let headerCenterY: CGFloat = isLoading
            ? (cardSize.height / 2)
            : (cardSize.height - Spec.topPadding - Spec.headerHeight / 2)

        closeButton.frame = NSRect(
            x: closeX,
            y: (headerCenterY - closeSide / 2).rounded(),
            width: closeSide,
            height: closeSide
        )

        let leftStartX = Spec.paddingH
        let indicatorSide: CGFloat = 13
        let indicatorOriginY = (headerCenterY - indicatorSide / 2).rounded()
        spinner.frame = NSRect(x: leftStartX, y: indicatorOriginY, width: indicatorSide, height: indicatorSide)
        headerIcon.frame = NSRect(x: leftStartX, y: indicatorOriginY, width: indicatorSide, height: indicatorSide)

        let labelX = leftStartX + indicatorSide + 5
        let labelMaxW = max(20, closeButton.frame.minX - 6 - labelX)
        let labelHeight = headerLabel.intrinsicContentSize.height
        headerLabel.frame = NSRect(
            x: labelX,
            y: (headerCenterY - labelHeight / 2).rounded(),
            width: labelMaxW,
            height: labelHeight
        )

        guard !isLoading else { return }

        let bodyTopY = cardSize.height - Spec.topPadding - Spec.headerHeight - Spec.bodyTopGap
        let bodyBottomY = showFooter ? (Spec.footerHeight + Spec.bodyBottomGap) : Spec.failureBottomPadding
        let scrollHeight = max(22, bodyTopY - bodyBottomY)
        let textWidth = max(80, cardSize.width - Spec.paddingH * 2)

        scrollView.frame = NSRect(
            x: Spec.paddingH,
            y: bodyBottomY,
            width: textWidth,
            height: scrollHeight
        )
        textView.frame = NSRect(
            x: 0,
            y: 0,
            width: textWidth,
            height: max(scrollHeight, textContentHeight)
        )

        if showFooter {
            footerDivider.frame = NSRect(
                x: Spec.paddingH,
                y: Spec.footerHeight - 0.5,
                width: cardSize.width - Spec.paddingH * 2,
                height: 0.5
            )
            let btnSize = copyButton.intrinsicContentSize
            copyButton.frame = NSRect(
                x: cardSize.width - Spec.paddingH - btnSize.width,
                y: ((Spec.footerHeight - btnSize.height) / 2).rounded(),
                width: btnSize.width,
                height: btnSize.height
            )
        }
    }

    private func computePanelFrame(cardSize: CGSize, anchorScreenRect: CGRect) -> CGRect {
        let screen = DisplayRegistry.screen(forGlobalRect: anchorScreenRect, preferring: ownerWindow?.screen)
            ?? ownerWindow?.screen
            ?? NSScreen.main
            ?? NSScreen.screens.first
        let visible = screen?.visibleFrame ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
        let m = Spec.shadowMargin
        let gap = Spec.anchorGap
        let edge = Spec.screenMargin

        let minCardX = visible.minX + edge
        let maxCardX = max(minCardX, visible.maxX - cardSize.width - edge)
        let cardX = min(max(anchorScreenRect.midX - cardSize.width / 2, minCardX), maxCardX).rounded()

        let belowY = anchorScreenRect.minY - gap - cardSize.height
        let aboveY = anchorScreenRect.maxY + gap
        let minCardY = visible.minY + edge
        let maxCardY = max(minCardY, visible.maxY - cardSize.height - edge)

        let cardY: CGFloat
        if belowY >= minCardY {
            cardY = min(belowY, maxCardY).rounded()
        } else if aboveY + cardSize.height <= visible.maxY - edge {
            cardY = max(aboveY, minCardY).rounded()
        } else {
            let spaceBelow = anchorScreenRect.minY - visible.minY
            let spaceAbove = visible.maxY - anchorScreenRect.maxY
            let preferred = spaceAbove > spaceBelow ? aboveY : belowY
            cardY = min(max(preferred, minCardY), maxCardY).rounded()
        }

        return CGRect(
            x: cardX - m,
            y: cardY - m,
            width: cardSize.width + m * 2,
            height: cardSize.height + m * 2
        )
    }

    // MARK: - 交互与监听

    private func installMonitors() {
        removeMonitors()

        localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, self.isVisible else { return event }
            if self.ownerWindow?.attachedSheet != nil {
                return event
            }
            let keyCode = Int(event.keyCode)
            if keyCode == kVK_Escape {
                if event.window === self
                    || event.window === self.ownerWindow
                    || NSApp.keyWindow === self
                    || NSApp.keyWindow === self.ownerWindow {
                    self.requestDismiss()
                    return nil
                }
                return event
            }
            guard event.window === self else { return event }
            let mods = event.modifierFlags.intersection([.command, .option, .control, .shift])
            guard mods == .command else { return event }
            switch keyCode {
            case kVK_ANSI_C:
                self.copySelectedOrAllText()
                return nil
            case kVK_ANSI_A:
                self.textView.selectAll(nil)
                return nil
            case kVK_ANSI_W:
                self.requestDismiss()
                return nil
            default:
                return event
            }
        }

        localMouseMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        ) { [weak self] event in
            guard let self, self.isVisible else { return event }
            if self.ownerWindow?.attachedSheet != nil {
                return event
            }
            if event.window !== self || !self.cardRoot.frame.contains(event.locationInWindow) {
                self.requestDismiss()
            }
            return event
        }

        globalMouseMonitor = NSEvent.addGlobalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        ) { [weak self] _ in
            guard let self, self.isVisible else { return }
            if self.ownerWindow?.attachedSheet != nil {
                return
            }
            self.requestDismiss()
        }
    }

    private func removeMonitors() {
        if let localKeyMonitor {
            NSEvent.removeMonitor(localKeyMonitor)
            self.localKeyMonitor = nil
        }
        if let localMouseMonitor {
            NSEvent.removeMonitor(localMouseMonitor)
            self.localMouseMonitor = nil
        }
        if let globalMouseMonitor {
            NSEvent.removeMonitor(globalMouseMonitor)
            self.globalMouseMonitor = nil
        }
    }

    private func requestDismiss() {
        if let onRequestDismiss {
            onRequestDismiss()
        } else {
            dismiss()
        }
    }

    @objc private func closeTapped() {
        requestDismiss()
    }

    @objc private func copyTapped() {
        performCopy(currentTranslatedText)
    }

    private func copySelectedOrAllText() {
        let selectedRange = textView.selectedRange()
        if selectedRange.length > 0,
           let nsString = textView.string as NSString?,
           selectedRange.location + selectedRange.length <= nsString.length {
            let slice = nsString.substring(with: selectedRange)
            if !slice.isEmpty {
                performCopy(slice)
                return
            }
        }
        performCopy(currentTranslatedText)
    }

    private func performCopy(_ text: String) {
        guard !text.isEmpty else { return }
        let ok = ClipboardWriter.writeText(text)
        guard ok else { return }
        copyButton.setCopied(true)
        onCopyCompleted?()
        copyFeedbackTask?.cancel()
        copyFeedbackTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(1.5))
            guard let self, !Task.isCancelled else { return }
            self.copyButton.setCopied(false)
        }
    }
}

/// 气泡外框：透明阴影留白区直接透传鼠标事件
@MainActor
private final class PinTranslateBubbleOuterView: NSView {
    weak var cardRootView: NSView?

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let cardRootView else { return super.hitTest(point) }
        let local = convert(point, from: superview)
        return cardRootView.frame.contains(local) ? super.hitTest(point) : nil
    }
}

/// 译文气泡右上角紧凑关闭按钮
@MainActor
private final class PinTranslateCloseButton: NSButton {
    private var isHot = false
    private var trackingArea: NSTrackingArea?

    init() {
        super.init(frame: NSRect(x: 0, y: 0, width: 20, height: 20))
        isBordered = false
        bezelStyle = .regularSquare
        title = ""
        imagePosition = .imageOnly
        image = TBIcon.symbolImage(named: "xmark", pointSize: 9.5, weight: .semibold, hierarchical: false)
        toolTip = "关闭 (Esc)"
        wantsLayer = true
        layer?.cornerRadius = 10
        applyStyle()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var alignmentRectInsets: NSEdgeInsets { NSEdgeInsetsZero }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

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
        TactilePress.animate(view: self, pressed: true, scale: 0.90)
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

/// 译文气泡底部紧凑「复制译文」按钮（点击反馈切换为「已复制」）
@MainActor
private final class PinTranslateCopyButton: NSButton {
    private var isHot = false
    private var isCopied = false
    private var trackingArea: NSTrackingArea?

    init() {
        super.init(frame: .zero)
        isBordered = false
        bezelStyle = .regularSquare
        imagePosition = .imageLeading
        font = NSFont.systemFont(ofSize: 11.5, weight: .medium)
        wantsLayer = true
        layer?.cornerRadius = 6
        layer?.cornerCurve = .continuous
        layer?.borderWidth = 0.5
        setCopied(false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var alignmentRectInsets: NSEdgeInsets { NSEdgeInsetsZero }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override var intrinsicContentSize: NSSize {
        let base = super.intrinsicContentSize
        return NSSize(width: ceil(base.width) + 16, height: 22)
    }

    func setCopied(_ copied: Bool) {
        isCopied = copied
        title = copied ? "已复制" : "复制译文"
        image = TBIcon.symbolImage(
            named: copied ? "checkmark" : "doc.on.doc",
            pointSize: 10.5,
            weight: .medium,
            hierarchical: false
        )
        applyStyle()
        invalidateIntrinsicContentSize()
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
        TactilePress.animate(view: self, pressed: true, scale: 0.96)
        super.mouseDown(with: event)
        TactilePress.animate(view: self, pressed: false)
    }

    private func applyStyle() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            if isCopied {
                layer?.backgroundColor = DesignTokens.statusOK.withAlphaComponent(0.14).cgColor
                layer?.borderColor = DesignTokens.statusOK.withAlphaComponent(0.35).cgColor
                contentTintColor = DesignTokens.statusOK
                attributedTitle = NSAttributedString(
                    string: title,
                    attributes: [
                        .font: NSFont.systemFont(ofSize: 11.5, weight: .semibold),
                        .foregroundColor: DesignTokens.statusOK,
                    ]
                )
            } else {
                layer?.backgroundColor = (isHot ? DesignTokens.fillHover : DesignTokens.fill).cgColor
                layer?.borderColor = DesignTokens.hair.cgColor
                contentTintColor = DesignTokens.label1
                attributedTitle = NSAttributedString(
                    string: title,
                    attributes: [
                        .font: NSFont.systemFont(ofSize: 11.5, weight: .medium),
                        .foregroundColor: DesignTokens.label1,
                    ]
                )
            }
        }
    }
}
