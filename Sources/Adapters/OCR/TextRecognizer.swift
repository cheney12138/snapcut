import CoreGraphics
import Vision

/// 单条 OCR 识别结果（Sendable 值类型，跨线程传递）。
///
/// 坐标为图像归一化坐标（0~1），且已把 Vision 的左下原点翻转为左上原点，
/// 便于按视觉阅读顺序（先上后下）排序。
struct OCRTextItem: Sendable {
    let text: String
    let minX: Double
    let minY: Double
    let maxY: Double
}

/// OCR 取字（Vision 本地离线识别，docs/05 §OCR：不引入外部模型管理）。
enum TextRecognizer {
    /// 对图像做本地离线 OCR。
    ///
    /// - VNRecognizeTextRequest，recognitionLevel = .accurate，
    ///   recognitionLanguages = ["zh-Hans", "en-US"]，automaticallyDetectsLanguage = false，
    ///   usesLanguageCorrection = false，minimumTextHeight = 0
    /// - 结果按视觉阅读顺序拼接：先上后下分行，行内左到右
    /// - 空结果不抛错，返回空字符串
    /// - 成功打 `ocr.done`（ms / chars），失败打 `ocr.fail` 并返回空串
    static func recognize(_ image: CGImage) async throws -> String {
        let start = ContinuousClock.now
        do {
            let items = try await runRecognition(image)
            let text = OCRTextAssembler.assemble(items)
            let ms = elapsedMs(since: start)
            Log.event(.ocr, "ocr.done", ["ms": ms, "chars": "\(text.count)"])
            return text
        } catch {
            Log.error(.ocr, "ocr.fail", ["err": "\(error.localizedDescription)"])
            return ""
        }
    }

    /// 结构化识别：同一 Vision Handler 内并行识别文字块与二维码，并尝试提取 Markdown 表格。
    static func recognizeStructured(_ image: CGImage) async throws -> StructuredOCRResult {
        let start = ContinuousClock.now
        do {
            let (blocks, qrPayloads, separators) = try await runStructuredRecognition(image)
            let items = blocks.map {
                OCRTextItem(text: $0.text, minX: $0.minX, minY: $0.minY, maxY: $0.maxY)
            }
            let plainText = OCRTextAssembler.assemble(items)
            let qrCodes = qrPayloads.map(StructuredOCRFormatter.makeQRCode(payload:))
            let table = StructuredOCRFormatter.detectMarkdownTable(
                from: blocks,
                horizontalSeparators: separators
            )
            let document = StructuredOCRFormatter.parseDocument(
                from: blocks,
                horizontalSeparators: separators
            )

            // 向后兼容：整图表格检测 nil、但文档里含局部混排表格时，回填首个表格的 Markdown 与行列数
            var markdownTable = table?.markdown
            var tableRowCount = table?.rows ?? 0
            var tableColumnCount = table?.columns ?? 0
            if markdownTable == nil,
               document.hasTable,
               let firstTable = document.blocks.first(where: { block -> Bool in
                   if case .table = block { return true }
                   return false
               }),
               let dimensions = document.primaryTableDimensions {
                markdownTable = OCRDocument(blocks: [firstTable]).renderMarkdown()
                tableRowCount = dimensions.rows
                tableColumnCount = dimensions.columns
            }

            let ms = elapsedMs(since: start)
            Log.event(.ocr, "ocr.structured.done", [
                "ms": ms,
                "chars": "\(plainText.count)",
                "qrs": "\(qrCodes.count)",
                "table": markdownTable != nil ? "\(tableRowCount)x\(tableColumnCount)" : "none",
                "blocks": "\(document.blocks.count)",
                "hsep": "\(separators.count)",
                "rich": document.hasRichStructure ? "yes" : "no",
            ])
            return StructuredOCRResult(
                plainText: plainText,
                qrCodes: qrCodes,
                markdownTable: markdownTable,
                tableRowCount: tableRowCount,
                tableColumnCount: tableColumnCount,
                document: document
            )
        } catch {
            Log.error(.ocr, "ocr.structured.fail", ["err": "\(error.localizedDescription)"])
            return StructuredOCRResult(
                plainText: "",
                qrCodes: [],
                markdownTable: nil,
                tableRowCount: 0,
                tableColumnCount: 0
            )
        }
    }

    /// 检测图中全部敏感信息的精确词级包围盒（100% 本地离线 Vision + Core 规则引擎）。
    ///
    /// 关闭语言自动纠错（usesLanguageCorrection = false），防止 Vision 把 API Key、
    /// 邮箱、Token 或 IP 地址强行纠错为英文单词；并通过 `candidate.boundingBox(for:)`
    /// 获取命中的精确子串坐标，绝不误盖同行其余正常文字。
    static func detectSensitiveRegions(_ image: CGImage) async throws -> [DetectedSensitiveRegion] {
        try await detectSensitiveRegions(image, config: .default)
    }

    /// 按指定脱敏规则配置检测图中全部敏感信息的精确词级包围盒（100% 本地离线 Vision + Core 规则引擎）。
    ///
    /// 关闭语言自动纠错（usesLanguageCorrection = false），防止 Vision 把 API Key、
    /// 邮箱、Token 或 IP 地址强行纠错为英文单词；并通过 `candidate.boundingBox(for:)`
    /// 获取命中的精确子串坐标，绝不误盖同行其余正常文字。
    static func detectSensitiveRegions(
        _ image: CGImage,
        config: RedactionRuleConfig
    ) async throws -> [DetectedSensitiveRegion] {
        if !config.hasAnyActiveRule {
            Log.event(.ocr, "redact.detect", ["ms": "0", "matches": "0", "skipped": "empty-config"])
            return []
        }
        let start = ContinuousClock.now
        do {
            let regions = try await runSensitiveDetection(image, config: config)
            let ms = elapsedMs(since: start)
            Log.event(.ocr, "redact.detect", ["ms": ms, "matches": "\(regions.count)"])
            return regions
        } catch {
            Log.error(.ocr, "redact.detect.fail", ["err": "\(error.localizedDescription)"])
            throw error
        }
    }

    private static func runSensitiveDetection(
        _ image: CGImage,
        config: RedactionRuleConfig
    ) async throws -> [DetectedSensitiveRegion] {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    let request = VNRecognizeTextRequest()
                    request.recognitionLevel = .accurate
                    request.recognitionLanguages = ["zh-Hans", "en-US"]
                    request.automaticallyDetectsLanguage = false
                    request.usesLanguageCorrection = false
                    let handler = VNImageRequestHandler(cgImage: image, options: [:])
                    try handler.perform([request])

                    var regions: [DetectedSensitiveRegion] = []
                    for observation in request.results ?? [] {
                        guard let candidate = observation.topCandidates(1).first else { continue }
                        let text = candidate.string
                        let matches = SensitiveTextDetector.detectRanges(in: text, config: config)
                        guard !matches.isEmpty else { continue }

                        let lineBox = observation.boundingBox
                        let totalChars = max(1, text.count)

                        for match in matches {
                            let visionRect: CGRect
                            if let exact = try? candidate.boundingBox(for: match.range)?.boundingBox,
                               exact.width > 0.001, exact.height > 0.001 {
                                visionRect = exact
                            } else {
                                // 兜底：若 Vision 无法返回子串框，按字符偏移比例在行框内线性切分
                                let startOffset = text.distance(from: text.startIndex, to: match.range.lowerBound)
                                let matchLen = max(1, text.distance(from: match.range.lowerBound, to: match.range.upperBound))
                                let fracStart = CGFloat(startOffset) / CGFloat(totalChars)
                                let fracWidth = CGFloat(matchLen) / CGFloat(totalChars)
                                visionRect = CGRect(
                                    x: lineBox.minX + lineBox.width * fracStart,
                                    y: lineBox.minY,
                                    width: lineBox.width * fracWidth,
                                    height: lineBox.height
                                )
                            }
                            // Vision 原点左下（Y-up）→ 统一转为左上原点（Y-down）归一化矩形
                            let topLeftRect = CGRect(
                                x: visionRect.minX,
                                y: 1.0 - visionRect.maxY,
                                width: visionRect.width,
                                height: visionRect.height
                            )
                            regions.append(
                                DetectedSensitiveRegion(
                                    kind: match.kind,
                                    normalizedRect: topLeftRect,
                                    matchedText: String(text[match.range])
                                )
                            )
                        }
                    }
                    continuation.resume(returning: regions)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    /// 识别跑在全局并发队列（Vision 的 perform 是同步阻塞调用，不占协作线程池）。
    /// 返回值是 Sendable 值类型数组，安全跨隔离域。
    private static func runRecognition(_ image: CGImage) async throws -> [OCRTextItem] {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    let request = VNRecognizeTextRequest()
                    request.recognitionLevel = .accurate
                    request.recognitionLanguages = ["zh-Hans", "en-US"]
                    request.automaticallyDetectsLanguage = false
                    request.usesLanguageCorrection = false
                    request.minimumTextHeight = 0
                    let handler = VNImageRequestHandler(cgImage: image, options: [:])
                    try handler.perform([request])

                    let items: [OCRTextItem] = (request.results ?? []).compactMap { observation -> OCRTextItem? in
                        guard let candidate = observation.topCandidates(1).first else { return nil }
                        // VNRecognizedText 上 boundingBox 解析到同名方法 boundingBox(for:)，
                        // 直接用 observation 自身的 boundingBox（同一矩形区域）
                        let bb = observation.boundingBox
                        // Vision 坐标系：原点在图像左下 → 翻转为距顶部的 minY
                        return OCRTextItem(
                            text: LiveTextSelectionEngine.normalizeCodeLinePunctuationIfNoCJK(candidate.string),
                            minX: Double(bb.minX),
                            minY: Double(1 - bb.maxY),
                            maxY: Double(1 - bb.minY)
                        )
                    }
                    continuation.resume(returning: items)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    private static func runStructuredRecognition(
        _ image: CGImage
    ) async throws -> (blocks: [OCRPositionedBlock], qrPayloads: [String], separators: [Double]) {
        try await withCheckedThrowingContinuation { continuation in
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

                    let handler = VNImageRequestHandler(cgImage: image, options: [:])
                    try handler.perform([textRequest, barcodeRequest])

                    let blocks: [OCRPositionedBlock] = (textRequest.results ?? []).compactMap { observation in
                        guard let candidate = observation.topCandidates(1).first else { return nil }
                        let bb = observation.boundingBox
                        return OCRPositionedBlock(
                            text: LiveTextSelectionEngine.normalizeCodeLinePunctuationIfNoCJK(candidate.string),
                            minX: Double(bb.minX),
                            maxX: Double(bb.maxX),
                            minY: Double(1 - bb.maxY),
                            maxY: Double(1 - bb.minY)
                        )
                    }

                    var seenPayloads: Set<String> = []
                    var qrPayloads: [String] = []
                    for observation in barcodeRequest.results ?? [] {
                        guard let raw = observation.payloadStringValue else { continue }
                        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !trimmed.isEmpty, seenPayloads.insert(trimmed).inserted else { continue }
                        qrPayloads.append(trimmed)
                    }

                    // 视觉横分隔线（表格行边界）：纯 CoreGraphics 灰度扫描，< 2ms
                    let separators = detectHorizontalTableSeparators(in: image)

                    continuation.resume(returning: (blocks: blocks, qrPayloads: qrPayloads, separators: separators))
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    // MARK: - 视觉横分隔线检测

    /// 快速检测图中的表格横向分隔线（含背景色带跳变），返回归一化 Y-down 坐标升序数组。
    ///
    /// 纯 CoreGraphics 灰度扫描：缩放到 720px 宽上限后逐行统计「横向连贯 + 与上下 2px 邻域
    /// 有明显亮度差」的像素比例 —— 文字行横向黑白交替剧烈，真表格横线一行内亮度几乎不变，
    /// 因此前者会被横向梯度门禁过滤。
    ///
    /// 坐标系：新建的 8-bit `CGContext` 原点在左下（未翻转），但位图缓冲区第 0 行始终对应图像
    /// **顶部**像素（本仓库已用半黑半白探针实测确认：`data[0]` = 视觉顶部），所以
    /// `Double(row) / Double(scanHeight)` 与 `OCRPositionedBlock.minY / maxY`（左上原点 0~1）同坐标系。
    private static func detectHorizontalTableSeparators(in image: CGImage) -> [Double] {
        let maxScanWidth = 720
        let sourceWidth = image.width
        let sourceHeight = image.height
        guard sourceWidth >= 8, sourceHeight >= 8 else { return [] }

        let scanWidth = min(sourceWidth, maxScanWidth)
        let scale = Double(scanWidth) / Double(sourceWidth)
        let scanHeight = Int((Double(sourceHeight) * scale).rounded())
        // 宽度取整后仍可能算出极扁（长截图倒不会），不足以判线时直接放弃
        guard scanWidth >= 8, scanHeight >= 8 else { return [] }

        let bytesPerRow = scanWidth
        var buffer = [UInt8](repeating: 0, count: bytesPerRow * scanHeight)
        let colorSpace = CGColorSpaceCreateDeviceGray()
        let didRender = buffer.withUnsafeMutableBytes { raw -> Bool in
            guard let baseAddress = raw.baseAddress,
                  let context = CGContext(
                      data: baseAddress,
                      width: scanWidth,
                      height: scanHeight,
                      bitsPerComponent: 8,
                      bytesPerRow: bytesPerRow,
                      space: colorSpace,
                      bitmapInfo: CGImageAlphaInfo.none.rawValue
                  ) else { return false }
            context.interpolationQuality = .low
            context.draw(image, in: CGRect(x: 0, y: 0, width: scanWidth, height: scanHeight))
            return true
        }
        guard didRender else { return [] }

        let width = scanWidth
        let height = scanHeight
        let rowStride = bytesPerRow
        var candidateRows: [Int] = []

        for y in 2..<(height - 2) {
            let rowOffset = y * rowStride
            let aboveOffset = (y - 2) * rowStride
            let belowOffset = (y + 2) * rowStride
            var hitCount = 0
            for x in 0..<(width - 1) {
                let center = Int(buffer[rowOffset + x])
                let verticalDiff = max(
                    abs(center - Int(buffer[aboveOffset + x])),
                    abs(center - Int(buffer[belowOffset + x]))
                )
                guard verticalDiff >= 5 else { continue }
                // 横向梯度必须平缓：过滤文字笔画的剧烈横向黑白跳变
                guard abs(center - Int(buffer[rowOffset + x + 1])) <= 12 else { continue }
                hitCount += 1
            }
            let hitRatio = Double(hitCount) / Double(width - 1)
            if hitRatio >= 0.55 {
                candidateRows.append(y)
            }
        }

        guard !candidateRows.isEmpty else { return [] }

        // 相邻候选行（粗线 / 抗锯齿边缘）合并成单条分隔线
        let mergeDistance = max(4, height / 120)
        var groups: [[Int]] = []
        for y in candidateRows {
            if let lastGroup = groups.last, let lastY = lastGroup.last, y - lastY <= mergeDistance {
                groups[groups.count - 1].append(y)
            } else {
                groups.append([y])
            }
        }

        var separators: [Double] = []
        separators.reserveCapacity(groups.count)
        for group in groups {
            guard let first = group.first, let last = group.last else { continue }
            let centerY = (Double(first) + Double(last)) * 0.5
            let normalized = centerY / Double(height)
            // 剔除紧贴图像最顶/最底的外边框
            guard normalized >= 0.015, normalized <= 0.985 else { continue }
            separators.append(normalized)
        }
        return separators.sorted()
    }

    private static func elapsedMs(since start: ContinuousClock.Instant) -> String {
        let (seconds, attoseconds) = (ContinuousClock.now - start).components
        let ms = Double(seconds) * 1000 + Double(attoseconds) / 1e15
        return String(format: "%.0f", ms)
    }
}

/// 阅读顺序拼装：先上后下分行（垂直区间明显重叠视为同一行），行内左到右。
enum OCRTextAssembler {
    static func assemble(_ items: [OCRTextItem]) -> String {
        guard !items.isEmpty else { return "" }

        // 按顶部 y 升序（Vision 翻转后 minY 越小越靠上），同高再按 x
        let sorted = items.sorted {
            ($0.minY, $0.minX) < ($1.minY, $1.minX)
        }

        var lines: [[OCRTextItem]] = []
        var current: [OCRTextItem] = []
        for item in sorted {
            if let last = current.last, sameLine(last, item) {
                current.append(item)
            } else {
                if !current.isEmpty { lines.append(current) }
                current = [item]
            }
        }
        if !current.isEmpty { lines.append(current) }

        return lines
            .map { line in
                line.sorted { $0.minX < $1.minX }
                    .map(\.text)
                    .reduce(into: "") { joined, segment in join(&joined, segment) }
            }
            .joined(separator: "\n")
    }

    /// 垂直重叠超过两者较矮高度的 50% 视为同一行
    private static func sameLine(_ a: OCRTextItem, _ b: OCRTextItem) -> Bool {
        let overlap = min(a.maxY, b.maxY) - max(a.minY, b.minY)
        guard overlap > 0 else { return false }
        let shorter = min(a.maxY - a.minY, b.maxY - b.minY)
        return shorter > 0 && overlap > 0.5 * shorter
    }

    /// 行内拼接：相邻段任一侧是 CJK 时不加空格（中文 OCR 断行不该引入空格），否则空格分隔
    private static func join(_ joined: inout String, _ segment: String) {
        if let last = joined.last, isCJK(last) || firstScalar(of: segment).map(isCJK) == true {
            joined += segment
        } else if joined.isEmpty {
            joined = segment
        } else {
            joined += " " + segment
        }
    }

    private static func firstScalar(of string: String) -> Character? {
        string.first
    }

    private static func isCJK(_ character: Character) -> Bool {
        character.unicodeScalars.allSatisfy { scalar in
            (0x4E00...0x9FFF).contains(scalar.value)
                || (0x3400...0x4DBF).contains(scalar.value)
                || (0x3000...0x303F).contains(scalar.value)
                || (0xFF00...0xFFEF).contains(scalar.value)
        }
    }
}
