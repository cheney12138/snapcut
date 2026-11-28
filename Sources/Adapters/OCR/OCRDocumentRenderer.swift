import AppKit

/// OCR 富文本渲染器：把 `OCRDocument` 的语义块渲染成 AppKit 原生 `NSAttributedString`
/// （标题 / 段落 / 悬挂缩进列表 / 原生 NSTextTable 表格），零 WebView。
///
/// 为什么全用原生控件而不是 WebView：
/// - NSTextView 直接承接选中、拖选、⌘C，划选半张表格也能带结构复制；
/// - `NSTextList` / `NSTextTableBlock` 是 AppKit 自己的语义对象，导出 RTF / HTML 时
///   自动生成 `<ul><li>`、`<table><tr><td>` 与 `\listtable`、`\trowd`，
///   粘进飞书 / Notion / Word / 备忘录能还原真表格与真列表；
/// - 玻璃 HUD 上不会出现 WebView 的合成层卡顿与焦点劫持。
///
/// 列表字符串形态严格按 AppKit 自己的约定（实测 HTML 往返验证）：
/// `"\t\(marker)\t\(text)\n"` + `paragraphStyle.textLists` + 两个 NSTextTab，
/// 标记与正文像素级对齐，且导出时 <li> 内不会重复出现标记字符。
@MainActor
enum OCRDocumentRenderer {

    // MARK: - 排版度量（字阶 / 色一律取自 DesignTokens，禁止文件内私设色值）

    /// Markdown 源码视图字阶（渲染器与面板共用同一真源：切模式时 typingAttributes 不得偏字号）
    static let markdownFont = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
    /// 标题行加粗仍保持等宽栅格（同字号换字重，行内列位不跳）
    static let markdownHeadingFont = NSFont.monospacedSystemFont(ofSize: 12, weight: .semibold)
    /// Markdown 源码行距：比排版态略松，等宽长行更好读
    static let markdownLineSpacing: CGFloat = 5

    @MainActor
    private enum Metrics {
        static let h1Font = NSFont.systemFont(ofSize: 15.5, weight: .semibold)
        static let h2Font = NSFont.systemFont(ofSize: 13.5, weight: .semibold)
        static let bodyFont = NSFont.systemFont(ofSize: 13, weight: .regular)
        static let listFont = NSFont.systemFont(ofSize: 12.5, weight: .regular)
        static let tableHeaderFont = NSFont.systemFont(ofSize: 11.5, weight: .semibold)
        static let tableFont = NSFont.systemFont(ofSize: 12.5, weight: .regular)
        /// 纯数字 / 金额 / 耗时列用等宽数字，纵向对齐更利落
        static let tableNumberFont = NSFont.monospacedDigitSystemFont(ofSize: 12.5, weight: .regular)

        /// 列表悬挂缩进：一级标记 20pt / 正文 38pt，二级整体再进 18pt
        static let listMarkerIndent: CGFloat = 20
        static let listLevelStep: CGFloat = 18
        static let listTextGap: CGFloat = 18
        static let listLineSpacing: CGFloat = 4.5
        static let listItemGap: CGFloat = 3.5
        static let listTrailingGap: CGFloat = 8

        static let bodyLineSpacing: CGFloat = 4.5
        static let bodyBlockGap: CGFloat = 8
        static let headingLineSpacing: CGFloat = 3

        /// 表格单元格内衬：左右 10pt、上下 6pt（舒适呼吸）；底线 0.5pt 发丝
        static let cellPadH: CGFloat = 10
        static let cellPadV: CGFloat = 6
        static let cellBorder: CGFloat = 0.5
        static let cellLineSpacing: CGFloat = 2
        static let tableTrailingGap: CGFloat = 8
    }

    // MARK: - 文档主渲染

    static func render(_ document: OCRDocument) -> NSAttributedString {
        let blocks = document.blocks
        let out = NSMutableAttributedString()
        for (index, block) in blocks.enumerated() {
            let isFirst = index == 0
            let isLast = index == blocks.count - 1
            let followedByNestedList: Bool = {
                guard index + 1 < blocks.count else { return false }
                switch blocks[index + 1] {
                case let .bulletList(items), let .orderedList(items):
                    return (items.first?.level ?? 0) >= 1
                default:
                    return false
                }
            }()
            switch block {
            case let .heading(level, text):
                out.append(heading(level: level, text: text, isFirst: isFirst, isLast: isLast))
            case let .paragraph(text):
                out.append(paragraph(text: text, isLast: isLast))
            case let .bulletList(items):
                out.append(list(items: items, ordered: false, isLast: isLast, tightTail: followedByNestedList))
            case let .orderedList(items):
                out.append(list(items: items, ordered: true, isLast: isLast, tightTail: followedByNestedList))
            case let .table(headers, rows):
                out.append(table(headers: headers, rows: rows, isLast: isLast))
            }
        }
        return out
    }

    /// Markdown 源码视图（等宽字阶，行距 5pt，供「Markdown」模式直接显示与编辑）
    ///
    /// 极克制语义着色：只给「结构符号」上色（标题 accent / 表格分隔线 label3 / 管道符 label3 /
    /// 列表标记 accent.78），正文文字保持 label1。着色只存在于面板展示，复制走 `textView.string` 纯文本，
    /// 绝不会把颜色写进剪贴板。
    static func renderMarkdownSource(_ markdown: String) -> NSAttributedString {
        let ps = NSMutableParagraphStyle()
        ps.lineSpacing = markdownLineSpacing
        ps.lineBreakMode = .byWordWrapping
        ps.paragraphSpacing = 0

        let attributed = NSMutableAttributedString(string: markdown, attributes: [
            .font: markdownFont,
            .foregroundColor: DesignTokens.label1,
            .paragraphStyle: ps,
        ])
        guard attributed.length > 0 else { return attributed }

        let source = markdown as NSString
        var lineStart = 0
        while lineStart < source.length {
            var lineEnd = 0
            var contentsEnd = 0
            source.getLineStart(nil, end: &lineEnd, contentsEnd: &contentsEnd, for: NSRange(location: lineStart, length: 0))
            let lineRange = NSRange(location: lineStart, length: max(0, contentsEnd - lineStart))
            highlightMarkdownLine(source, lineRange: lineRange, in: attributed)
            if lineEnd <= lineStart { break }
            lineStart = lineEnd
        }
        return attributed
    }

    // MARK: - Markdown 语法着色（逐行扫，零正则、零运行时开销）

    private static func highlightMarkdownLine(
        _ source: NSString,
        lineRange: NSRange,
        in attributed: NSMutableAttributedString
    ) {
        guard lineRange.length > 0 else { return }
        let line = source.substring(with: lineRange)
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return }

        // 标题行：整行 accent + semibold
        if trimmed.hasPrefix("#") {
            attributed.addAttribute(.foregroundColor, value: DesignTokens.accent, range: lineRange)
            attributed.addAttribute(.font, value: markdownHeadingFont, range: lineRange)
            return
        }

        // 表格分隔线（| --- | --- |）：整行退到 label3
        if isTableSeparatorLine(trimmed) {
            attributed.addAttribute(.foregroundColor, value: DesignTokens.label3, range: lineRange)
            return
        }

        // 表格数据行：只把管道符退后，单元格文字仍是最亮的 label1
        if line.contains("|") {
            for offset in 0..<lineRange.length where source.character(at: lineRange.location + offset) == 0x7C {
                attributed.addAttribute(
                    .foregroundColor,
                    value: DesignTokens.label3,
                    range: NSRange(location: lineRange.location + offset, length: 1)
                )
            }
        }

        // 行首列表标记（- / * / + / 1. / 1)）：符号退后，内容凸显
        if let markerRange = listMarkerRange(in: line) {
            let target = NSRange(
                location: lineRange.location + markerRange.location,
                length: markerRange.length
            )
            if target.location + target.length <= attributed.length {
                attributed.addAttribute(
                    .foregroundColor,
                    value: DesignTokens.accent.withAlphaComponent(0.78),
                    range: target
                )
            }
        }
    }

    /// 表格分隔线：只含 `|` `-` `:` 与空白，且必有一个 `-`
    private static func isTableSeparatorLine(_ trimmed: String) -> Bool {
        guard trimmed.contains("-"), trimmed.contains("|") else { return false }
        for scalar in trimmed.unicodeScalars {
            switch scalar {
            case "|", "-", ":", " ", "\t":
                continue
            default:
                return false
            }
        }
        return true
    }

    /// 行首列表标记的字符区间（相对行首；最多允许 3 个前导空格）
    private static func listMarkerRange(in line: String) -> NSRange? {
        let text = line as NSString
        var index = 0
        while index < text.length, index < 3, text.character(at: index) == 0x20 { index += 1 }
        guard index < text.length else { return nil }

        let head = text.character(at: index)
        if head == 0x2D || head == 0x2A || head == 0x2B { // - * +
            guard index + 1 < text.length, text.character(at: index + 1) == 0x20 else { return nil }
            return NSRange(location: index, length: 1)
        }

        // 有序列表：1~3 位数字 + `.` 或 `)` + 空格
        var digits = 0
        var cursor = index
        while cursor < text.length, (0x30...0x39).contains(text.character(at: cursor)) {
            digits += 1
            cursor += 1
        }
        guard digits > 0, digits <= 3, cursor + 1 < text.length else { return nil }
        let separator = text.character(at: cursor)
        guard separator == 0x2E || separator == 0x29 else { return nil }
        guard text.character(at: cursor + 1) == 0x20 else { return nil }
        return NSRange(location: index, length: digits + 1)
    }

    // MARK: - 标题 / 段落

    private static func heading(level: Int, text: String, isFirst: Bool, isLast: Bool) -> NSAttributedString {
        let isH1 = level <= 1
        let ps = NSMutableParagraphStyle()
        ps.lineSpacing = Metrics.headingLineSpacing
        ps.lineBreakMode = .byWordWrapping
        // 段前 10 / 8pt，首块不吃段前；段后 4 / 3pt，末块收尾不留白
        ps.paragraphSpacingBefore = isFirst ? 0 : (isH1 ? 10 : 8)
        ps.paragraphSpacing = isLast ? 0 : (isH1 ? 4 : 3)
        return NSAttributedString(string: text + "\n", attributes: [
            .font: isH1 ? Metrics.h1Font : Metrics.h2Font,
            .foregroundColor: DesignTokens.label1,
            .paragraphStyle: ps,
        ])
    }

    private static func paragraph(text: String, isLast: Bool) -> NSAttributedString {
        let ps = NSMutableParagraphStyle()
        ps.lineSpacing = Metrics.bodyLineSpacing
        ps.lineBreakMode = .byWordWrapping
        ps.paragraphSpacingBefore = 0
        ps.paragraphSpacing = isLast ? 0 : Metrics.bodyBlockGap
        return NSAttributedString(string: text + "\n", attributes: [
            .font: Metrics.bodyFont,
            .foregroundColor: DesignTokens.label1,
            .paragraphStyle: ps,
        ])
    }

    // MARK: - 列表（原生 NSTextList：悬挂缩进 + 完整列表语义）

    private static func list(
        items: [OCRListItem],
        ordered: Bool,
        isLast: Bool,
        tightTail: Bool = false
    ) -> NSAttributedString {
        guard !items.isEmpty else { return NSAttributedString() }
        let out = NSMutableAttributedString()

        // 每个嵌套层级一个 NSTextList：语义（RTF / HTML 导出）与标记格式各自独立
        var listsByLevel: [Int: NSTextList] = [:]
        let firstOrdinal = ordered ? (items.first(where: { ($0.ordinal ?? 0) > 0 })?.ordinal ?? 1) : 1

        func list(forLevel level: Int) -> NSTextList {
            if let existing = listsByLevel[level] { return existing }
            let format: NSTextList.MarkerFormat = ordered
                ? .decimal
                : (level == 0 ? .disc : .circle)
            let created = NSTextList(markerFormat: format, options: 0)
            // 有序列表首项序号 > 1（OCR 常只截到列表中段）时让编号从真实序号起算
            if ordered, level == 0, firstOrdinal > 1 {
                created.startingItemNumber = firstOrdinal
            }
            listsByLevel[level] = created
            return created
        }

        for (index, item) in items.enumerated() {
            let level = min(max(item.level, 0), 2)
            let markerIndent = Metrics.listMarkerIndent + CGFloat(level) * Metrics.listLevelStep
            let textIndent = markerIndent + Metrics.listTextGap

            let ps = NSMutableParagraphStyle()
            ps.lineSpacing = Metrics.listLineSpacing
            ps.lineBreakMode = .byWordWrapping
            // 首行从 0 起，靠第一个 tab 落到标记位，第二个 tab 落到正文位 —— 悬挂缩进的标准形态
            ps.firstLineHeadIndent = 0
            ps.headIndent = textIndent
            ps.tabStops = [
                NSTextTab(textAlignment: .left, location: markerIndent),
                NSTextTab(textAlignment: .left, location: textIndent),
            ]
            ps.defaultTabInterval = textIndent
            ps.paragraphSpacingBefore = 0
            ps.paragraphSpacing = index == items.count - 1
                ? (isLast ? 0 : (tightTail ? Metrics.listItemGap : Metrics.listTrailingGap))
                : Metrics.listItemGap
            ps.textLists = (0...level).map { list(forLevel: $0) }

            let marker: String
            if ordered {
                marker = "\(item.ordinal ?? (index + 1))."
            } else {
                marker = level == 0 ? "•" : "◦"
            }

            let line = NSMutableAttributedString(string: "\t\(marker)\t\(item.text)\n", attributes: [
                .font: Metrics.listFont,
                .foregroundColor: DesignTokens.label1,
                .paragraphStyle: ps,
            ])
            // 标记退到 label3（符号退后、内容凸显）；字符形态保持不变，RTF / HTML 语义零影响
            let markerRange = NSRange(location: 1, length: (marker as NSString).length)
            if markerRange.location + markerRange.length <= line.length {
                line.addAttribute(.foregroundColor, value: DesignTokens.label3, range: markerRange)
            }
            out.append(line)
        }
        return out
    }

    // MARK: - 表格（原生 NSTextTable：真表格语义，粘出去是 <table>）

    private static func table(headers: [String], rows: [[String]], isLast: Bool) -> NSAttributedString {
        let columnCount = max(headers.count, rows.map(\.count).max() ?? 0)
        guard columnCount > 0, !(headers.isEmpty && rows.isEmpty) else { return NSAttributedString() }

        let table = NSTextTable()
        table.numberOfColumns = columnCount
        table.collapsesBorders = true
        table.hidesEmptyCells = false

        var allRows: [(cells: [String], isHeader: Bool)] = []
        if !headers.isEmpty { allRows.append((headers, true)) }
        for row in rows { allRows.append((row, false)) }

        let out = NSMutableAttributedString()
        for (rowIndex, row) in allRows.enumerated() {
            let isLastRow = rowIndex == allRows.count - 1
            for column in 0..<columnCount {
                let text = column < row.cells.count ? row.cells[column] : ""
                let block = NSTextTableBlock(
                    table: table,
                    startingRow: rowIndex,
                    rowSpan: 1,
                    startingColumn: column,
                    columnSpan: 1
                )
                applyCellChrome(to: block, isHeader: row.isHeader, isLastRow: isLastRow)

                let ps = NSMutableParagraphStyle()
                ps.textBlocks = [block]
                ps.lineSpacing = Metrics.cellLineSpacing
                ps.lineBreakMode = .byWordWrapping
                ps.paragraphSpacingBefore = 0
                ps.paragraphSpacing = 0
                ps.alignment = .left

                let font: NSFont = {
                    if row.isHeader { return Metrics.tableHeaderFont }
                    // 纯数字 / 金额 / 耗时列用等宽数字，纵列小数点天然对齐
                    return isNumericLike(text) ? Metrics.tableNumberFont : Metrics.tableFont
                }()

                // AppKit NSTextTableBlock 要求每个单元格以段落结束符结尾
                out.append(NSAttributedString(string: text + "\n", attributes: [
                    .font: font,
                    // 表头用 label2 克制一档，正文格子 label1：层级只靠字阶 + 字色，不靠底色
                    .foregroundColor: row.isHeader ? DesignTokens.label2 : DesignTokens.label1,
                    .paragraphStyle: ps,
                ]))
            }
        }

        if !isLast { out.append(tableTerminator()) }
        return out
    }

    /// 单元格铬：极简横向发丝线（去老式 Excel 网格）
    ///
    /// - 左右竖线与顶线宽度一律 0：表格不靠框活着，靠留白与行线分块；
    /// - 只保留底部 0.5pt：表头底线用 `stroke`（比数据行稍清晰，作表头/数据的唯一边界），
    ///   数据行底线用极轻的 `hair`，**最后一行不画**（表格自然融进玻璃，没有封口线）；
    /// - 表头不铺实心底：通透玻璃上实心块会发脏变笨重。
    private static func applyCellChrome(to block: NSTextTableBlock, isHeader: Bool, isLastRow: Bool) {
        block.setWidth(Metrics.cellPadH, type: .absoluteValueType, for: .padding, edge: .minX)
        block.setWidth(Metrics.cellPadH, type: .absoluteValueType, for: .padding, edge: .maxX)
        block.setWidth(Metrics.cellPadV, type: .absoluteValueType, for: .padding, edge: .minY)
        block.setWidth(Metrics.cellPadV, type: .absoluteValueType, for: .padding, edge: .maxY)

        for edge in [NSRectEdge.minX, NSRectEdge.maxX, NSRectEdge.minY] {
            block.setWidth(0, type: .absoluteValueType, for: .border, edge: edge)
        }
        if isLastRow {
            block.setWidth(0, type: .absoluteValueType, for: .border, edge: .maxY)
        } else {
            block.setWidth(Metrics.cellBorder, type: .absoluteValueType, for: .border, edge: .maxY)
            block.setBorderColor(isHeader ? DesignTokens.stroke : DesignTokens.hair, for: .maxY)
        }
        block.backgroundColor = nil
    }

    /// 纯数字 / 金额 / 百分比 / 耗时 / 日期（不含任何字母）：用于判定等宽数字字体
    private static func isNumericLike(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, trimmed.count <= 24 else { return false }
        var hasDigit = false
        for scalar in trimmed.unicodeScalars {
            if CharacterSet.decimalDigits.contains(scalar) {
                hasDigit = true
                continue
            }
            switch scalar {
            case ".", ",", ":", "%", "/", "-", "+", "×", "x", "￥", "¥", "$", "€", "£", "℃", "°", " ":
                continue
            default:
                return false
            }
        }
        return hasDigit
    }

    /// 表格尾声：把后面的块从表格里「收」出来，并留 6pt 呼吸
    private static func tableTerminator() -> NSAttributedString {
        let ps = NSMutableParagraphStyle()
        ps.minimumLineHeight = 0.1
        ps.maximumLineHeight = 0.1
        ps.paragraphSpacingBefore = Metrics.tableTrailingGap
        ps.paragraphSpacing = 0
        return NSAttributedString(string: "\n", attributes: [
            .font: NSFont.systemFont(ofSize: 1),
            .paragraphStyle: ps,
        ])
    }

    // MARK: - 高度实测（供面板 computeFrame：表格 / 列表都按真实排版高度算）

    static func measuredHeight(of attributed: NSAttributedString, width: CGFloat) -> CGFloat {
        guard attributed.length > 0, width > 16 else { return 0 }
        let storage = NSTextStorage(attributedString: attributed)
        let layoutManager = NSLayoutManager()
        let container = NSTextContainer(
            size: NSSize(width: width, height: CGFloat.greatestFiniteMagnitude)
        )
        container.lineFragmentPadding = 0
        container.widthTracksTextView = false
        layoutManager.addTextContainer(container)
        storage.addLayoutManager(layoutManager)
        layoutManager.ensureLayout(for: container)
        return layoutManager.usedRect(for: container).height
    }

    // MARK: - 多格式剪贴板（原子写入 HTML + RTF + 纯文本）

    /// 一次性写入三种格式，一个 pasteboardItem 承载：
    /// - `.html`：优先用 `OCRDocument.renderHTML()` 的语义 HTML（干净 <table>/<ul>），否则由 attributed 导出；
    /// - `.rtf`：由 attributed 导出（带 \listtable / \trowd，Word / 备忘录原生还原）；
    /// - `.string`：干净纯文本，终端 / 纯文本框 / 搜索框落这个。
    static func writeRichToPasteboard(attributed: NSAttributedString, semanticHTML: String?, plainText: String) {
        let range = NSRange(location: 0, length: attributed.length)
        let documentAttributes: [NSAttributedString.DocumentAttributeKey: Any] = [
            .documentType: NSAttributedString.DocumentType.html,
            .characterEncoding: String.Encoding.utf8.rawValue,
        ]

        let html: String? = {
            if let semanticHTML {
                let trimmed = semanticHTML.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { return trimmed }
            }
            guard range.length > 0,
                  let data = try? attributed.data(from: range, documentAttributes: documentAttributes),
                  let decoded = String(data: data, encoding: .utf8) else { return nil }
            return decoded
        }()

        let rtf: Data? = range.length > 0
            ? attributed.rtf(from: range, documentAttributes: [:])
            : nil

        let fallbackPlain = plainText.isEmpty ? attributed.string : plainText

        let item = NSPasteboardItem()
        if let html, let htmlData = html.data(using: .utf8) {
            item.setData(htmlData, forType: .html)
        }
        if let rtf {
            item.setData(rtf, forType: .rtf)
        }
        item.setString(fallbackPlain, forType: .string)

        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.writeObjects([item])
        // 自写标记：剪贴板图片感知据此跳过 Snapcut 自己写的内容
        ClipboardWriter.markOwnWrite()
    }
}
