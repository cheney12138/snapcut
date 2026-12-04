import AppKit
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
    /// 右键「退出实况文本」通知
    var onRequestExit: (() -> Void)?

    private var result: PinLiveTextResult?
    private var selection: LiveTextSelection?
    private var dragMode: DragMode = .none
    private var trackingArea: NSTrackingArea?
    private var isShowingIBeam = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = PinContentView.cornerRadius
        layer?.masksToBounds = true
        isHidden = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("PinLiveTextHostView 只走代码创建") }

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
        selection = nil
        result = nil
        dragMode = .none
        isActive = false
        isHidden = true
        resetCursorIfNeeded()
        needsDisplay = true
    }

    func clearSelection() {
        selection = nil
        dragMode = .none
        needsDisplay = true
    }

    func selectAllText() {
        guard isActive, let result else { return }
        selection = LiveTextSelectionEngine.selectAll(in: result)
        needsDisplay = true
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
    private static func writeTextToPasteboard(_ text: String) {
        if let clipboard = AppCoordinatorShared.deps?.clipboard {
            _ = clipboard.writeText(text)
        } else {
            let pasteboard = NSPasteboard.general
            pasteboard.clearContents()
            let ok = pasteboard.setString(text, forType: .string)
            Log.event(.clipboard, "clipboard.write", [
                "fmts": "text", "bytes": "\(text.utf8.count)", "ok": "\(ok)",
            ])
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
}
