import Foundation

/// UTF-16 范围（可直接转 NSRange 给 AppKit NSTextView 精准高亮，中文与 Emoji 零偏移）
public struct TextClipboardUTF16Range: Equatable, Sendable {
    public let location: Int
    public let length: Int

    public init(location: Int, length: Int) {
        self.location = location
        self.length = length
    }
}

/// JSON 语法着色 Token（仅合法 JSON 输出，供预览区做轻量高亮）
public enum TextClipboardJSONTokenKind: String, Equatable, Sendable {
    case key
    case string
    case number
    case keyword      // true / false / null
    case punctuation  // { } [ ] : ,
}

public struct TextClipboardJSONHighlightToken: Equatable, Sendable {
    public let kind: TextClipboardJSONTokenKind
    public let range: TextClipboardUTF16Range

    public init(kind: TextClipboardJSONTokenKind, range: TextClipboardUTF16Range) {
        self.kind = kind
        self.range = range
    }
}

public enum TextClipboardJSONRootKind: Equatable, Sendable {
    case object(fieldCount: Int)
    case array(itemCount: Int)
}

public struct TextClipboardJSONValidInfo: Equatable, Sendable {
    public let rootKind: TextClipboardJSONRootKind
    /// 2 空格缩进、保键顺序、保留原始数字字面量（64 位大整数不丢精度）、不转义 `/` 的格式化 JSON
    public let formatted: String
    /// 紧凑单行 JSON
    public let minified: String
    /// 原文（trim 后）是否已经与 formatted 完全一致
    public let isAlreadyPretty: Bool

    public init(
        rootKind: TextClipboardJSONRootKind,
        formatted: String,
        minified: String,
        isAlreadyPretty: Bool
    ) {
        self.rootKind = rootKind
        self.formatted = formatted
        self.minified = minified
        self.isAlreadyPretty = isAlreadyPretty
    }
}

public enum TextClipboardJSONErrorCode: String, Equatable, Sendable {
    case trailingComma
    case missingClosingBracket
    case mismatchedBracket
    case missingComma
    case missingColon
    case unquotedKey
    case singleQuotedString
    case unterminatedString
    case invalidEscape
    case unescapedControlChar
    case invalidNumber
    case invalidLiteral
    case unexpectedToken
    case extraTrailingContent
    case maxDepthExceeded
}

public struct TextClipboardJSONDiagnostic: Equatable, Sendable {
    public let code: TextClipboardJSONErrorCode
    /// 1-based 行号（基于原始传入文本）
    public let line: Int
    /// 1-based 列号（UTF-16 / 字符列，便于人类对照）
    public let column: Int
    /// 在原始传入文本中的精准出错 token/字符 UTF-16 范围（用于红色下划线高亮；EOF 缺括号时指向最后非空字符或尾部）
    public let errorRange: TextClipboardUTF16Range
    /// 在原始传入文本中出错所在整行的 UTF-16 范围（用于整行淡红底色高亮）
    public let lineRange: TextClipboardUTF16Range
    /// 简洁准确的中文报错说明（如 "对象末尾多余的逗号 \",\""、"缺少闭合的 \"}\"（对应第 1 行的 \"{\"）"）
    public let message: String

    public init(
        code: TextClipboardJSONErrorCode,
        line: Int,
        column: Int,
        errorRange: TextClipboardUTF16Range,
        lineRange: TextClipboardUTF16Range,
        message: String
    ) {
        self.code = code
        self.line = line
        self.column = column
        self.errorRange = errorRange
        self.lineRange = lineRange
        self.message = message
    }
}

public enum TextClipboardJSONInspection: Equatable, Sendable {
    case notJSON
    case valid(TextClipboardJSONValidInfo)
    case invalid(TextClipboardJSONDiagnostic)
}

/// 纯 Swift JSON / 类 JSON 检视、精准行列报错定位与保序无损格式化引擎
public enum TextClipboardJSONInspector {
    public static let maxInspectBytes: Int = 200 * 1024
    private static let maxNestingDepth: Int = 128

    public static func inspect(_ text: String) -> TextClipboardJSONInspection {
        guard !text.isEmpty, text.utf8.count <= maxInspectBytes else {
            return .notJSON
        }

        let buffer = SourceBuffer(text)
        guard let firstIndex = buffer.firstNonWhitespaceIndex else {
            return .notJSON
        }
        let firstScalar = buffer.scalars[firstIndex]
        guard firstScalar == "{" || firstScalar == "[" else {
            return .notJSON
        }

        var parser = Parser(buffer: buffer, startIndex: firstIndex, collectTokens: false, buildAST: true)
        do {
            let rootNode = try parser.parseRoot()
            guard let rootNode else {
                return .notJSON
            }

            let rootKind: TextClipboardJSONRootKind
            switch rootNode {
            case .object(let entries):
                rootKind = .object(fieldCount: entries.count)
            case .array(let items):
                rootKind = .array(itemCount: items.count)
            default:
                return .notJSON
            }

            var formatted = ""
            format(rootNode, indent: 0, into: &formatted)
            var minified = ""
            minify(rootNode, into: &minified)

            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            let isAlreadyPretty = (trimmed == formatted)

            return .valid(
                TextClipboardJSONValidInfo(
                    rootKind: rootKind,
                    formatted: formatted,
                    minified: minified,
                    isAlreadyPretty: isAlreadyPretty
                )
            )
        } catch let failure as ParseFailure {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard isLikelyMalformedJSON(trimmed) else {
                return .notJSON
            }
            return .invalid(buffer.makeDiagnostic(from: failure))
        } catch {
            return .notJSON
        }
    }

    public static func looksLikeJSON(_ text: String) -> Bool {
        inspect(text) != .notJSON
    }

    public static func syntaxTokens(for jsonText: String) -> [TextClipboardJSONHighlightToken] {
        guard !jsonText.isEmpty else { return [] }
        let buffer = SourceBuffer(jsonText)
        guard let firstIndex = buffer.firstNonWhitespaceIndex else {
            return []
        }
        let firstScalar = buffer.scalars[firstIndex]
        guard firstScalar == "{" || firstScalar == "[" else {
            return []
        }

        var parser = Parser(buffer: buffer, startIndex: firstIndex, collectTokens: true, buildAST: false)
        do {
            _ = try parser.parseRoot()
            return parser.tokens
        } catch {
            return []
        }
    }

    // MARK: - AST & Lossless Formatting

    private enum JSONNode {
        case object([(keyLexeme: String, value: JSONNode)])
        case array([JSONNode])
        case string(String)
        case number(String)
        case bool(Bool)
        case null
    }

    private static func format(_ node: JSONNode, indent: Int, into output: inout String) {
        switch node {
        case .object(let entries):
            if entries.isEmpty {
                output += "{}"
                return
            }
            output += "{\n"
            let childIndent = indent + 1
            let pad = String(repeating: "  ", count: childIndent)
            for (idx, entry) in entries.enumerated() {
                output += pad
                output += entry.keyLexeme
                output += ": "
                format(entry.value, indent: childIndent, into: &output)
                if idx + 1 < entries.count {
                    output += ","
                }
                output += "\n"
            }
            output += String(repeating: "  ", count: indent)
            output += "}"

        case .array(let items):
            if items.isEmpty {
                output += "[]"
                return
            }
            output += "[\n"
            let childIndent = indent + 1
            let pad = String(repeating: "  ", count: childIndent)
            for (idx, item) in items.enumerated() {
                output += pad
                format(item, indent: childIndent, into: &output)
                if idx + 1 < items.count {
                    output += ","
                }
                output += "\n"
            }
            output += String(repeating: "  ", count: indent)
            output += "]"

        case .string(let raw):
            output += raw

        case .number(let raw):
            output += raw

        case .bool(let value):
            output += value ? "true" : "false"

        case .null:
            output += "null"
        }
    }

    private static func minify(_ node: JSONNode, into output: inout String) {
        switch node {
        case .object(let entries):
            output += "{"
            for (idx, entry) in entries.enumerated() {
                if idx > 0 { output += "," }
                output += entry.keyLexeme
                output += ":"
                minify(entry.value, into: &output)
            }
            output += "}"

        case .array(let items):
            output += "["
            for (idx, item) in items.enumerated() {
                if idx > 0 { output += "," }
                minify(item, into: &output)
            }
            output += "]"

        case .string(let raw):
            output += raw

        case .number(let raw):
            output += raw

        case .bool(let value):
            output += value ? "true" : "false"

        case .null:
            output += "null"
        }
    }

    // MARK: - Source Buffer & UTF-16 Coordinate Mapping

    private struct LineSpan {
        let startScalar: Int
        let endScalar: Int
        let startUTF16: Int
        let endUTF16: Int
    }

    private struct SourceBuffer {
        let scalars: [Unicode.Scalar]
        let utf16Offsets: [Int]
        let lines: [LineSpan]
        let firstNonWhitespaceIndex: Int?
        let lastNonWhitespaceIndex: Int?

        init(_ text: String) {
            var scalars: [Unicode.Scalar] = []
            var utf16Offsets: [Int] = []
            let approxCount = text.unicodeScalars.count
            scalars.reserveCapacity(approxCount)
            utf16Offsets.reserveCapacity(approxCount + 1)

            var offset = 0
            for scalar in text.unicodeScalars {
                scalars.append(scalar)
                utf16Offsets.append(offset)
                offset += scalar.utf16.count
            }
            utf16Offsets.append(offset)

            self.scalars = scalars
            self.utf16Offsets = utf16Offsets

            var builtLines: [LineSpan] = []
            var lineStartScalar = 0
            var lineStartUTF16 = 0
            var i = 0
            while i < scalars.count {
                let s = scalars[i]
                if s == "\r" {
                    builtLines.append(
                        LineSpan(
                            startScalar: lineStartScalar,
                            endScalar: i,
                            startUTF16: lineStartUTF16,
                            endUTF16: utf16Offsets[i]
                        )
                    )
                    if i + 1 < scalars.count, scalars[i + 1] == "\n" {
                        i += 1
                    }
                    lineStartScalar = i + 1
                    lineStartUTF16 = utf16Offsets[i + 1]
                } else if s == "\n" {
                    builtLines.append(
                        LineSpan(
                            startScalar: lineStartScalar,
                            endScalar: i,
                            startUTF16: lineStartUTF16,
                            endUTF16: utf16Offsets[i]
                        )
                    )
                    lineStartScalar = i + 1
                    lineStartUTF16 = utf16Offsets[i + 1]
                }
                i += 1
            }
            builtLines.append(
                LineSpan(
                    startScalar: lineStartScalar,
                    endScalar: scalars.count,
                    startUTF16: lineStartUTF16,
                    endUTF16: utf16Offsets[scalars.count]
                )
            )
            self.lines = builtLines

            var firstNonWS: Int?
            for idx in 0..<scalars.count where !isGeneralWhitespace(scalars[idx]) {
                firstNonWS = idx
                break
            }
            self.firstNonWhitespaceIndex = firstNonWS

            var lastNonWS: Int?
            for idx in stride(from: scalars.count - 1, through: 0, by: -1) where !isGeneralWhitespace(scalars[idx]) {
                lastNonWS = idx
                break
            }
            self.lastNonWhitespaceIndex = lastNonWS
        }

        func utf16Range(fromScalar start: Int, toScalar end: Int) -> TextClipboardUTF16Range {
            let clampedStart = max(0, min(start, scalars.count))
            let clampedEnd = max(clampedStart, min(end, scalars.count))
            let loc = utf16Offsets[clampedStart]
            let len = utf16Offsets[clampedEnd] - loc
            return TextClipboardUTF16Range(location: loc, length: len)
        }

        func string(fromScalar start: Int, toScalar end: Int) -> String {
            let clampedStart = max(0, min(start, scalars.count))
            let clampedEnd = max(clampedStart, min(end, scalars.count))
            var view = String.UnicodeScalarView()
            view.reserveCapacity(clampedEnd - clampedStart)
            for idx in clampedStart..<clampedEnd {
                view.append(scalars[idx])
            }
            return String(view)
        }

        func lineInfo(forScalar scalarIndex: Int) -> (lineNumber: Int, span: LineSpan) {
            let clamped = max(0, min(scalarIndex, scalars.count))
            var low = 0
            var high = lines.count - 1
            while low < high {
                let mid = (low + high) / 2
                if lines[mid].endScalar < clamped {
                    low = mid + 1
                } else {
                    high = mid
                }
            }
            return (low + 1, lines[low])
        }

        func lineNumber(forScalar scalarIndex: Int) -> Int {
            lineInfo(forScalar: scalarIndex).lineNumber
        }

        func makeDiagnostic(from failure: ParseFailure) -> TextClipboardJSONDiagnostic {
            let (lineNum, span) = lineInfo(forScalar: failure.startScalar)
            let errorRange = utf16Range(fromScalar: failure.startScalar, toScalar: failure.endScalar)
            let lineRange = TextClipboardUTF16Range(
                location: span.startUTF16,
                length: span.endUTF16 - span.startUTF16
            )
            let column = max(1, errorRange.location - span.startUTF16 + 1)
            return TextClipboardJSONDiagnostic(
                code: failure.code,
                line: lineNum,
                column: column,
                errorRange: errorRange,
                lineRange: lineRange,
                message: failure.message
            )
        }
    }

    // MARK: - Strict RFC 8259 Parser

    private struct ParseFailure: Error {
        let code: TextClipboardJSONErrorCode
        let startScalar: Int
        let endScalar: Int
        let message: String
    }

    private struct Parser {
        let buffer: SourceBuffer
        var index: Int
        let collectTokens: Bool
        let buildAST: Bool
        var tokens: [TextClipboardJSONHighlightToken] = []

        init(buffer: SourceBuffer, startIndex: Int, collectTokens: Bool, buildAST: Bool) {
            self.buffer = buffer
            self.index = startIndex
            self.collectTokens = collectTokens
            self.buildAST = buildAST
        }

        mutating func parseRoot() throws -> JSONNode? {
            guard index < buffer.scalars.count else { return nil }
            let root: JSONNode
            let s = buffer.scalars[index]
            if s == "{" {
                root = try parseObject(depth: 0)
            } else if s == "[" {
                root = try parseArray(depth: 0)
            } else {
                return nil
            }

            // 根结构结束后，剩余部分只能包含空白
            skipJSONWhitespace()
            while index < buffer.scalars.count, isGeneralWhitespace(buffer.scalars[index]) {
                index += 1
            }

            if index < buffer.scalars.count {
                let (tokStart, tokEnd) = tokenSpanAtCurrent()
                throw ParseFailure(
                    code: .extraTrailingContent,
                    startScalar: tokStart,
                    endScalar: tokEnd,
                    message: "JSON 主体已结束，存在多余的尾部内容"
                )
            }

            return root
        }

        private mutating func parseValue(depth: Int) throws -> JSONNode {
            guard index < buffer.scalars.count else {
                let target = buffer.lastNonWhitespaceIndex ?? max(0, buffer.scalars.count - 1)
                let end = min(buffer.scalars.count, target + 1)
                throw ParseFailure(
                    code: .unexpectedToken,
                    startScalar: target,
                    endScalar: end,
                    message: "此处缺少值，JSON 意外结束"
                )
            }

            let s = buffer.scalars[index]
            switch s {
            case "{":
                return try parseObject(depth: depth)
            case "[":
                return try parseArray(depth: depth)
            case "\"":
                let raw = try parseString(isKey: false)
                return buildAST ? .string(raw) : .null
            case "'":
                throw ParseFailure(
                    code: .singleQuotedString,
                    startScalar: index,
                    endScalar: index + 1,
                    message: "JSON 字符串必须使用双引号 \"\\\"\"，不支持单引号 \"'\""
                )
            case "-":
                if matchesNegativeInfinity() {
                    let start = index
                    index += "-Infinity".unicodeScalars.count
                    throw ParseFailure(
                        code: .invalidLiteral,
                        startScalar: start,
                        endScalar: index,
                        message: "不支持的字面量 \"-Infinity\"（JSON 仅支持 true / false / null）"
                    )
                }
                let raw = try parseNumber()
                return buildAST ? .number(raw) : .null
            case "+", ".":
                let start = index
                index += 1
                while index < buffer.scalars.count, isNumberJunk(buffer.scalars[index]) || buffer.scalars[index] == "." {
                    index += 1
                }
                let raw = buffer.string(fromScalar: start, toScalar: index)
                throw ParseFailure(
                    code: .invalidNumber,
                    startScalar: start,
                    endScalar: index,
                    message: "无效的数字字面量 \"\(raw)\""
                )
            case "0"..."9":
                let raw = try parseNumber()
                return buildAST ? .number(raw) : .null
            case "}", "]", ",", ":":
                let tok = buffer.string(fromScalar: index, toScalar: index + 1)
                throw ParseFailure(
                    code: .unexpectedToken,
                    startScalar: index,
                    endScalar: index + 1,
                    message: "此处缺少值，意外遇到 \"\(tok)\""
                )
            default:
                if isIdentifierStart(s) {
                    return try parseLiteral()
                }
                let (tokStart, tokEnd) = tokenSpanAtCurrent()
                let tok = buffer.string(fromScalar: tokStart, toScalar: tokEnd)
                throw ParseFailure(
                    code: .unexpectedToken,
                    startScalar: tokStart,
                    endScalar: tokEnd,
                    message: "意外的符号 \"\(tok)\""
                )
            }
        }

        private mutating func parseObject(depth: Int) throws -> JSONNode {
            let openIndex = index
            let openLine = buffer.lineNumber(forScalar: openIndex)
            guard depth + 1 <= maxNestingDepth else {
                throw ParseFailure(
                    code: .maxDepthExceeded,
                    startScalar: openIndex,
                    endScalar: openIndex + 1,
                    message: "JSON 嵌套层级超过最大限制（\(maxNestingDepth) 层）"
                )
            }

            emitPunctuation(at: openIndex)
            index += 1
            skipJSONWhitespace()

            guard index < buffer.scalars.count else {
                throw missingClosingBracketFailure(expected: "}", openChar: "{", openLine: openLine)
            }

            if buffer.scalars[index] == "}" {
                emitPunctuation(at: index)
                index += 1
                return .object([])
            }

            if buffer.scalars[index] == "]" {
                throw ParseFailure(
                    code: .mismatchedBracket,
                    startScalar: index,
                    endScalar: index + 1,
                    message: "括号不匹配：第 \(openLine) 行的 \"{\" 不能用 \"]\" 闭合"
                )
            }

            var entries: [(String, JSONNode)] = []

            while true {
                guard index < buffer.scalars.count else {
                    throw missingClosingBracketFailure(expected: "}", openChar: "{", openLine: openLine)
                }

                let keyLexeme: String
                let keyScalar = buffer.scalars[index]
                if keyScalar == "\"" {
                    keyLexeme = try parseString(isKey: true)
                } else if keyScalar == "'" {
                    throw ParseFailure(
                        code: .singleQuotedString,
                        startScalar: index,
                        endScalar: index + 1,
                        message: "JSON 键名必须使用双引号 \"\\\"\"，不支持单引号 \"'\""
                    )
                } else if isIdentifierStart(keyScalar) {
                    let start = index
                    while index < buffer.scalars.count, isIdentifierContinue(buffer.scalars[index]) {
                        index += 1
                    }
                    let ident = buffer.string(fromScalar: start, toScalar: index)
                    throw ParseFailure(
                        code: .unquotedKey,
                        startScalar: start,
                        endScalar: index,
                        message: "对象的键名 \"\(ident)\" 必须使用双引号包裹"
                    )
                } else {
                    let (tokStart, tokEnd) = tokenSpanAtCurrent()
                    let tok = buffer.string(fromScalar: tokStart, toScalar: tokEnd)
                    throw ParseFailure(
                        code: .unexpectedToken,
                        startScalar: tokStart,
                        endScalar: tokEnd,
                        message: "期望对象键名，意外遇到 \"\(tok)\""
                    )
                }

                skipJSONWhitespace()
                guard index < buffer.scalars.count else {
                    throw missingClosingBracketFailure(expected: "}", openChar: "{", openLine: openLine)
                }

                if buffer.scalars[index] == ":" {
                    emitPunctuation(at: index)
                    index += 1
                } else {
                    let (tokStart, tokEnd) = tokenSpanAtCurrent()
                    throw ParseFailure(
                        code: .missingColon,
                        startScalar: tokStart,
                        endScalar: tokEnd,
                        message: "键名后缺少冒号 \":\""
                    )
                }

                skipJSONWhitespace()
                guard index < buffer.scalars.count else {
                    throw missingClosingBracketFailure(expected: "}", openChar: "{", openLine: openLine)
                }

                let valueNode = try parseValue(depth: depth + 1)
                if buildAST {
                    entries.append((keyLexeme, valueNode))
                }

                skipJSONWhitespace()
                guard index < buffer.scalars.count else {
                    throw missingClosingBracketFailure(expected: "}", openChar: "{", openLine: openLine)
                }

                let sep = buffer.scalars[index]
                if sep == "}" {
                    emitPunctuation(at: index)
                    index += 1
                    return .object(entries)
                } else if sep == "]" {
                    throw ParseFailure(
                        code: .mismatchedBracket,
                        startScalar: index,
                        endScalar: index + 1,
                        message: "括号不匹配：第 \(openLine) 行的 \"{\" 不能用 \"]\" 闭合"
                    )
                } else if sep == "," {
                    let commaIndex = index
                    emitPunctuation(at: commaIndex)
                    index += 1
                    skipJSONWhitespace()
                    guard index < buffer.scalars.count else {
                        throw missingClosingBracketFailure(expected: "}", openChar: "{", openLine: openLine)
                    }
                    if buffer.scalars[index] == "}" {
                        throw ParseFailure(
                            code: .trailingComma,
                            startScalar: commaIndex,
                            endScalar: commaIndex + 1,
                            message: "对象末尾多余的逗号 \",\""
                        )
                    }
                    if buffer.scalars[index] == "]" {
                        throw ParseFailure(
                            code: .mismatchedBracket,
                            startScalar: index,
                            endScalar: index + 1,
                            message: "括号不匹配：第 \(openLine) 行的 \"{\" 不能用 \"]\" 闭合"
                        )
                    }
                } else {
                    let (tokStart, tokEnd) = tokenSpanAtCurrent()
                    throw ParseFailure(
                        code: .missingComma,
                        startScalar: tokStart,
                        endScalar: tokEnd,
                        message: "此处缺少逗号 \",\""
                    )
                }
            }
        }

        private mutating func parseArray(depth: Int) throws -> JSONNode {
            let openIndex = index
            let openLine = buffer.lineNumber(forScalar: openIndex)
            guard depth + 1 <= maxNestingDepth else {
                throw ParseFailure(
                    code: .maxDepthExceeded,
                    startScalar: openIndex,
                    endScalar: openIndex + 1,
                    message: "JSON 嵌套层级超过最大限制（\(maxNestingDepth) 层）"
                )
            }

            emitPunctuation(at: openIndex)
            index += 1
            skipJSONWhitespace()

            guard index < buffer.scalars.count else {
                throw missingClosingBracketFailure(expected: "]", openChar: "[", openLine: openLine)
            }

            if buffer.scalars[index] == "]" {
                emitPunctuation(at: index)
                index += 1
                return .array([])
            }

            if buffer.scalars[index] == "}" {
                throw ParseFailure(
                    code: .mismatchedBracket,
                    startScalar: index,
                    endScalar: index + 1,
                    message: "括号不匹配：第 \(openLine) 行的 \"[\" 不能用 \"}\" 闭合"
                )
            }

            var items: [JSONNode] = []

            while true {
                guard index < buffer.scalars.count else {
                    throw missingClosingBracketFailure(expected: "]", openChar: "[", openLine: openLine)
                }

                let item = try parseValue(depth: depth + 1)
                if buildAST {
                    items.append(item)
                }

                skipJSONWhitespace()
                guard index < buffer.scalars.count else {
                    throw missingClosingBracketFailure(expected: "]", openChar: "[", openLine: openLine)
                }

                let sep = buffer.scalars[index]
                if sep == "]" {
                    emitPunctuation(at: index)
                    index += 1
                    return .array(items)
                } else if sep == "}" {
                    throw ParseFailure(
                        code: .mismatchedBracket,
                        startScalar: index,
                        endScalar: index + 1,
                        message: "括号不匹配：第 \(openLine) 行的 \"[\" 不能用 \"}\" 闭合"
                    )
                } else if sep == "," {
                    let commaIndex = index
                    emitPunctuation(at: commaIndex)
                    index += 1
                    skipJSONWhitespace()
                    guard index < buffer.scalars.count else {
                        throw missingClosingBracketFailure(expected: "]", openChar: "[", openLine: openLine)
                    }
                    if buffer.scalars[index] == "]" {
                        throw ParseFailure(
                            code: .trailingComma,
                            startScalar: commaIndex,
                            endScalar: commaIndex + 1,
                            message: "数组末尾多余的逗号 \",\""
                        )
                    }
                    if buffer.scalars[index] == "}" {
                        throw ParseFailure(
                            code: .mismatchedBracket,
                            startScalar: index,
                            endScalar: index + 1,
                            message: "括号不匹配：第 \(openLine) 行的 \"[\" 不能用 \"}\" 闭合"
                        )
                    }
                } else {
                    let (tokStart, tokEnd) = tokenSpanAtCurrent()
                    throw ParseFailure(
                        code: .missingComma,
                        startScalar: tokStart,
                        endScalar: tokEnd,
                        message: "此处缺少逗号 \",\""
                    )
                }
            }
        }

        private mutating func parseString(isKey: Bool) throws -> String {
            let start = index
            index += 1 // skip opening '"'

            while index < buffer.scalars.count {
                let s = buffer.scalars[index]
                if s == "\"" {
                    index += 1
                    if collectTokens {
                        tokens.append(
                            TextClipboardJSONHighlightToken(
                                kind: isKey ? .key : .string,
                                range: buffer.utf16Range(fromScalar: start, toScalar: index)
                            )
                        )
                    }
                    return buildAST ? buffer.string(fromScalar: start, toScalar: index) : ""
                } else if s == "\\" {
                    let escStart = index
                    index += 1
                    guard index < buffer.scalars.count else {
                        throw ParseFailure(
                            code: .unterminatedString,
                            startScalar: start,
                            endScalar: index,
                            message: "字符串缺少闭合的双引号"
                        )
                    }
                    let esc = buffer.scalars[index]
                    switch esc {
                    case "\"", "\\", "/", "b", "f", "n", "r", "t":
                        index += 1
                    case "u":
                        index += 1
                        for _ in 0..<4 {
                            guard index < buffer.scalars.count else {
                                let seq = buffer.string(fromScalar: escStart, toScalar: index)
                                throw ParseFailure(
                                    code: .invalidEscape,
                                    startScalar: escStart,
                                    endScalar: index,
                                    message: "字符串中包含无效的转义序列 \"\(seq)\""
                                )
                            }
                            if !isHexDigit(buffer.scalars[index]) {
                                let stopAtDelimiter = buffer.scalars[index] == "\"" || buffer.scalars[index].value < 0x20
                                let end = stopAtDelimiter ? index : index + 1
                                let seq = buffer.string(fromScalar: escStart, toScalar: end)
                                throw ParseFailure(
                                    code: .invalidEscape,
                                    startScalar: escStart,
                                    endScalar: end,
                                    message: "字符串中包含无效的转义序列 \"\(seq)\""
                                )
                            }
                            index += 1
                        }
                    default:
                        if esc.value < 0x20 {
                            throw ParseFailure(
                                code: .unescapedControlChar,
                                startScalar: index,
                                endScalar: index + 1,
                                message: "字符串中包含未转义的控制字符（请使用 \\n、\\t 等转义形式）"
                            )
                        }
                        let end = index + 1
                        let seq = buffer.string(fromScalar: escStart, toScalar: end)
                        throw ParseFailure(
                            code: .invalidEscape,
                            startScalar: escStart,
                            endScalar: end,
                            message: "字符串中包含无效的转义序列 \"\(seq)\""
                        )
                    }
                } else if s.value < 0x20 {
                    throw ParseFailure(
                        code: .unescapedControlChar,
                        startScalar: index,
                        endScalar: index + 1,
                        message: "字符串中包含未转义的控制字符（请使用 \\n、\\t 等转义形式）"
                    )
                } else {
                    index += 1
                }
            }

            throw ParseFailure(
                code: .unterminatedString,
                startScalar: start,
                endScalar: index,
                message: "字符串缺少闭合的双引号"
            )
        }

        private mutating func parseNumber() throws -> String {
            let start = index
            if buffer.scalars[index] == "-" {
                index += 1
                guard index < buffer.scalars.count, isASCIIDigit(buffer.scalars[index]) else {
                    if index < buffer.scalars.count, buffer.scalars[index] == "." {
                        index += 1
                        while index < buffer.scalars.count,
                              isNumberJunk(buffer.scalars[index]) || buffer.scalars[index] == "." {
                            index += 1
                        }
                    }
                    let raw = buffer.string(fromScalar: start, toScalar: index)
                    throw ParseFailure(
                        code: .invalidNumber,
                        startScalar: start,
                        endScalar: index,
                        message: "无效的数字字面量 \"\(raw)\""
                    )
                }
            }

            if buffer.scalars[index] == "0" {
                index += 1
                if index < buffer.scalars.count, isASCIIDigit(buffer.scalars[index]) {
                    while index < buffer.scalars.count,
                          isNumberJunk(buffer.scalars[index]) || buffer.scalars[index] == "." {
                        index += 1
                    }
                    let raw = buffer.string(fromScalar: start, toScalar: index)
                    throw ParseFailure(
                        code: .invalidNumber,
                        startScalar: start,
                        endScalar: index,
                        message: "无效的数字字面量 \"\(raw)\"（不允许前导零）"
                    )
                }
            } else {
                while index < buffer.scalars.count, isASCIIDigit(buffer.scalars[index]) {
                    index += 1
                }
            }

            if index < buffer.scalars.count, buffer.scalars[index] == "." {
                index += 1
                guard index < buffer.scalars.count, isASCIIDigit(buffer.scalars[index]) else {
                    while index < buffer.scalars.count,
                          isNumberJunk(buffer.scalars[index]) || buffer.scalars[index] == "." {
                        index += 1
                    }
                    let raw = buffer.string(fromScalar: start, toScalar: index)
                    throw ParseFailure(
                        code: .invalidNumber,
                        startScalar: start,
                        endScalar: index,
                        message: "无效的数字字面量 \"\(raw)\""
                    )
                }
                while index < buffer.scalars.count, isASCIIDigit(buffer.scalars[index]) {
                    index += 1
                }
            }

            if index < buffer.scalars.count, buffer.scalars[index] == "e" || buffer.scalars[index] == "E" {
                index += 1
                if index < buffer.scalars.count, buffer.scalars[index] == "+" || buffer.scalars[index] == "-" {
                    index += 1
                }
                guard index < buffer.scalars.count, isASCIIDigit(buffer.scalars[index]) else {
                    while index < buffer.scalars.count,
                          isNumberJunk(buffer.scalars[index]) || buffer.scalars[index] == "." {
                        index += 1
                    }
                    let raw = buffer.string(fromScalar: start, toScalar: index)
                    throw ParseFailure(
                        code: .invalidNumber,
                        startScalar: start,
                        endScalar: index,
                        message: "无效的数字字面量 \"\(raw)\""
                    )
                }
                while index < buffer.scalars.count, isASCIIDigit(buffer.scalars[index]) {
                    index += 1
                }
            }

            if index < buffer.scalars.count,
               isNumberJunk(buffer.scalars[index]) || buffer.scalars[index] == "." {
                while index < buffer.scalars.count,
                      isNumberJunk(buffer.scalars[index]) || buffer.scalars[index] == "." {
                    index += 1
                }
                let raw = buffer.string(fromScalar: start, toScalar: index)
                throw ParseFailure(
                    code: .invalidNumber,
                    startScalar: start,
                    endScalar: index,
                    message: "无效的数字字面量 \"\(raw)\""
                )
            }

            if collectTokens {
                tokens.append(
                    TextClipboardJSONHighlightToken(
                        kind: .number,
                        range: buffer.utf16Range(fromScalar: start, toScalar: index)
                    )
                )
            }
            return buildAST ? buffer.string(fromScalar: start, toScalar: index) : ""
        }

        private mutating func parseLiteral() throws -> JSONNode {
            let start = index
            while index < buffer.scalars.count, isIdentifierContinue(buffer.scalars[index]) {
                index += 1
            }
            let raw = buffer.string(fromScalar: start, toScalar: index)

            let node: JSONNode
            switch raw {
            case "true":
                node = .bool(true)
            case "false":
                node = .bool(false)
            case "null":
                node = .null
            default:
                throw ParseFailure(
                    code: .invalidLiteral,
                    startScalar: start,
                    endScalar: index,
                    message: "不支持的字面量 \"\(raw)\"（JSON 仅支持 true / false / null）"
                )
            }

            if collectTokens {
                tokens.append(
                    TextClipboardJSONHighlightToken(
                        kind: .keyword,
                        range: buffer.utf16Range(fromScalar: start, toScalar: index)
                    )
                )
            }
            return node
        }

        private func matchesNegativeInfinity() -> Bool {
            let target = "-Infinity".unicodeScalars
            guard index + target.count <= buffer.scalars.count else { return false }
            for (offset, expected) in target.enumerated() where buffer.scalars[index + offset] != expected {
                return false
            }
            let after = index + target.count
            if after < buffer.scalars.count, isIdentifierContinue(buffer.scalars[after]) {
                return false
            }
            return true
        }

        private mutating func emitPunctuation(at scalarIndex: Int) {
            guard collectTokens else { return }
            tokens.append(
                TextClipboardJSONHighlightToken(
                    kind: .punctuation,
                    range: buffer.utf16Range(fromScalar: scalarIndex, toScalar: scalarIndex + 1)
                )
            )
        }

        private mutating func skipJSONWhitespace() {
            while index < buffer.scalars.count, isJSONWhitespace(buffer.scalars[index]) {
                index += 1
            }
        }

        private func missingClosingBracketFailure(expected: String, openChar: String, openLine: Int) -> ParseFailure {
            let target = buffer.lastNonWhitespaceIndex ?? max(0, buffer.scalars.count - 1)
            let end = min(buffer.scalars.count, target + 1)
            return ParseFailure(
                code: .missingClosingBracket,
                startScalar: target,
                endScalar: end,
                message: "缺少闭合的 \"\(expected)\"（对应第 \(openLine) 行的 \"\(openChar)\"）"
            )
        }

        private func tokenSpanAtCurrent() -> (Int, Int) {
            let start = index
            guard start < buffer.scalars.count else {
                return (start, start)
            }
            let s = buffer.scalars[start]
            if s == "\"" {
                var cursor = start + 1
                while cursor < buffer.scalars.count {
                    let ch = buffer.scalars[cursor]
                    if ch == "\"" {
                        cursor += 1
                        break
                    } else if ch == "\\" {
                        cursor = min(buffer.scalars.count, cursor + 2)
                    } else if ch == "\n" || ch == "\r" {
                        break
                    } else {
                        cursor += 1
                    }
                }
                return (start, cursor)
            }
            if isIdentifierStart(s) {
                var cursor = start + 1
                while cursor < buffer.scalars.count, isIdentifierContinue(buffer.scalars[cursor]) {
                    cursor += 1
                }
                return (start, cursor)
            }
            if isASCIIDigit(s) || s == "-" || s == "+" || s == "." {
                var cursor = start + 1
                while cursor < buffer.scalars.count,
                      isNumberJunk(buffer.scalars[cursor]) || buffer.scalars[cursor] == "." {
                    cursor += 1
                }
                return (start, cursor)
            }
            return (start, start + 1)
        }
    }

    // MARK: - Malformed JSON Heuristic (Zero False Positives)

    private static func isLikelyMalformedJSON(_ trimmed: String) -> Bool {
        guard let first = trimmed.unicodeScalars.first else { return false }
        if first == "{" {
            return isLikelyMalformedObject(trimmed)
        }
        if first == "[" {
            return isLikelyMalformedArray(trimmed)
        }
        return false
    }

    private static func isLikelyMalformedObject(_ trimmed: String) -> Bool {
        // 排除模板语法 {{ ... }} / {% ... %} / {| ... |}
        if trimmed.hasPrefix("{{") || trimmed.hasPrefix("{%") || trimmed.hasPrefix("{|") {
            return false
        }

        // 排除常见代码块关键字开头
        let afterBrace = String(trimmed.dropFirst()).trimmingCharacters(in: .whitespacesAndNewlines)
        let codePrefixes = [
            "let", "var", "func", "return", "if", "for", "while", "switch", "import", "class", "struct",
        ]
        for kw in codePrefixes where afterBrace.hasPrefix(kw) {
            let rest = afterBrace.dropFirst(kw.count)
            if let next = rest.unicodeScalars.first,
               isGeneralWhitespace(next) || next == "(" {
                return false
            }
        }

        let scalars = Array(trimmed.unicodeScalars)
        var firstNonWSQuote = false
        if scalars.count > 1 {
            var k = 1
            while k < scalars.count, isGeneralWhitespace(scalars[k]) { k += 1 }
            if k < scalars.count, scalars[k] == "\"" {
                firstNonWSQuote = true
            }
        }

        var hasDoubleQuotedKey = false
        var hasSingleQuotedKey = false
        var hasUnquotedKeyJSONValue = false
        var hasEqualsOrParenOutsideString = false

        var i = 1
        while i < scalars.count {
            let s = scalars[i]
            if s == "\"" || s == "'" {
                let quote = s
                var j = i + 1
                var closed = false
                while j < scalars.count {
                    let ch = scalars[j]
                    if ch == "\\" {
                        j += 2
                        continue
                    }
                    if ch == quote {
                        closed = true
                        j += 1
                        break
                    }
                    if ch == "\n" || ch == "\r" {
                        break
                    }
                    j += 1
                }
                if closed {
                    var k = j
                    while k < scalars.count, isGeneralWhitespace(scalars[k]) { k += 1 }
                    if k < scalars.count, scalars[k] == ":" {
                        if quote == "\"" {
                            hasDoubleQuotedKey = true
                        } else {
                            hasSingleQuotedKey = true
                        }
                    }
                }
                i = j
                continue
            }

            if s == "=" || s == "(" {
                hasEqualsOrParenOutsideString = true
            }

            if isIdentifierStart(s) {
                let prevIsBoundary: Bool
                if i == 0 {
                    prevIsBoundary = true
                } else {
                    let prev = scalars[i - 1]
                    prevIsBoundary = isGeneralWhitespace(prev) || prev == "{" || prev == ","
                }

                var j = i + 1
                while j < scalars.count, isIdentifierContinue(scalars[j]) { j += 1 }

                if prevIsBoundary {
                    var k = j
                    while k < scalars.count, isGeneralWhitespace(scalars[k]) { k += 1 }
                    if k < scalars.count, scalars[k] == ":" {
                        var v = k + 1
                        while v < scalars.count, isGeneralWhitespace(scalars[v]) { v += 1 }
                        if v < scalars.count, isTypicalJSONValueStarter(scalars, at: v) {
                            hasUnquotedKeyJSONValue = true
                        }
                    }
                }
                i = j
                continue
            }

            i += 1
        }

        // 排除 CSS / C 风格分号块：不包含任何双引号键名模式且包含 ';'
        if !hasDoubleQuotedKey && trimmed.contains(";") {
            return false
        }

        if hasDoubleQuotedKey || hasSingleQuotedKey || firstNonWSQuote {
            return true
        }

        if hasUnquotedKeyJSONValue && !hasEqualsOrParenOutsideString {
            return true
        }

        return false
    }

    private static func isTypicalJSONValueStarter(_ scalars: [Unicode.Scalar], at idx: Int) -> Bool {
        let s = scalars[idx]
        if s == "\"" || s == "'" || s == "{" || s == "[" {
            return true
        }
        if isASCIIDigit(s) || (s == "-" && idx + 1 < scalars.count && isASCIIDigit(scalars[idx + 1])) {
            var k = idx + (s == "-" ? 1 : 0)
            while k < scalars.count && (isASCIIDigit(scalars[k]) || scalars[k] == "." || scalars[k] == "e" || scalars[k] == "E") {
                k += 1
            }
            if k < scalars.count {
                let next = scalars[k]
                // 排除 CSS 单位如 100px / 50% / 1.5rem
                if isIdentifierStart(next) || next == "%" {
                    return false
                }
            }
            return true
        }
        if isIdentifierStart(s) {
            var k = idx + 1
            while k < scalars.count, isIdentifierContinue(scalars[k]) { k += 1 }
            var wordView = String.UnicodeScalarView()
            for p in idx..<k { wordView.append(scalars[p]) }
            let word = String(wordView)
            return word == "true" || word == "false" || word == "null" || word == "undefined"
        }
        return false
    }

    private static func isLikelyMalformedArray(_ trimmed: String) -> Bool {
        // 明确排除待办框 [ ] / [x] / [X]
        if trimmed == "[ ]" || trimmed == "[x]" || trimmed == "[X]"
            || trimmed.hasPrefix("[ ] ") || trimmed.hasPrefix("[x] ") || trimmed.hasPrefix("[X] ") {
            return false
        }

        let scalars = Array(trimmed.unicodeScalars)

        // 跟踪顶层 '[' 闭合后的首个非空白字符：若存在非空白字符且不是 JSON 后续符号 (',', ']', '}')，
        // 则视为 Markdown 链接 ([text](url) / [text][ref]) 或日志前缀标签 ([INFO] server started)
        if let matchingCloseIndex = findMatchingArrayClose(scalars) {
            var after = matchingCloseIndex + 1
            while after < scalars.count, isGeneralWhitespace(scalars[after]) {
                after += 1
            }
            if after < scalars.count {
                let next = scalars[after]
                if next != "," && next != "]" && next != "}" {
                    return false
                }
            }
        }

        // 信号 1: '[' 后跳过空白紧跟 '{'
        var firstInner = 1
        while firstInner < scalars.count, isGeneralWhitespace(scalars[firstInner]) {
            firstInner += 1
        }
        if firstInner < scalars.count, scalars[firstInner] == "{" {
            return true
        }

        // 信号 2: '[' 后跳过空白紧跟 '"' 或 "'"，且含 ',' 或以 ']' 结尾或为未闭合数组/字符串
        if firstInner < scalars.count, (scalars[firstInner] == "\"" || scalars[firstInner] == "'") {
            let hasComma = trimmed.contains(",")
            let endsWithClose = trimmed.hasSuffix("]")
            let unclosedBracket = findMatchingArrayClose(scalars) == nil
            if hasComma || endsWithClose || unclosedBracket {
                return true
            }
        }

        // 信号 3: 整体仅由 JSON 常见字符/字面量组成，且包含 ','、'"'、"'"、未闭合 '[' 或多值元素
        return isArrayOfJSONTokens(scalars)
    }

    private static func findMatchingArrayClose(_ scalars: [Unicode.Scalar]) -> Int? {
        guard !scalars.isEmpty, scalars[0] == "[" else { return nil }
        var depth = 0
        var i = 0
        while i < scalars.count {
            let s = scalars[i]
            if s == "\"" || s == "'" {
                let quote = s
                i += 1
                while i < scalars.count {
                    if scalars[i] == "\\" {
                        i += 2
                        continue
                    }
                    if scalars[i] == quote {
                        i += 1
                        break
                    }
                    if scalars[i] == "\n" || scalars[i] == "\r" {
                        break
                    }
                    i += 1
                }
                continue
            }
            if s == "[" {
                depth += 1
            } else if s == "]" {
                depth -= 1
                if depth == 0 {
                    return i
                }
            }
            i += 1
        }
        return nil
    }

    private static func isArrayOfJSONTokens(_ scalars: [Unicode.Scalar]) -> Bool {
        var i = 0
        var hasComma = false
        var hasQuote = false
        var valueTokenCount = 0
        var openBracketCount = 0
        var closeBracketCount = 0

        while i < scalars.count {
            let s = scalars[i]
            if isGeneralWhitespace(s) {
                i += 1
                continue
            }
            switch s {
            case "[":
                openBracketCount += 1
                i += 1
            case "]":
                closeBracketCount += 1
                i += 1
            case "{", "}", ":":
                i += 1
            case ",":
                hasComma = true
                i += 1
            case "\"", "'":
                hasQuote = true
                valueTokenCount += 1
                let quote = s
                i += 1
                while i < scalars.count {
                    if scalars[i] == "\\" {
                        i += 2
                        continue
                    }
                    if scalars[i] == quote {
                        i += 1
                        break
                    }
                    i += 1
                }
            case "0"..."9", "-", "+", ".":
                valueTokenCount += 1
                if s == "-" || s == "+" {
                    i += 1
                    if s == "+", i < scalars.count, !isASCIIDigit(scalars[i]) && scalars[i] != "." {
                        return false
                    }
                } else if s == "." {
                    i += 1
                    if i >= scalars.count || !isASCIIDigit(scalars[i]) {
                        return false
                    }
                }
                var sawDigit = false
                while i < scalars.count && (isASCIIDigit(scalars[i]) || scalars[i] == "." || scalars[i] == "e" || scalars[i] == "E") {
                    if isASCIIDigit(scalars[i]) { sawDigit = true }
                    if (scalars[i] == "e" || scalars[i] == "E"),
                       i + 1 < scalars.count,
                       (scalars[i + 1] == "+" || scalars[i + 1] == "-") {
                        i += 2
                        continue
                    }
                    i += 1
                }
                // 排除如 2026-12-13 这类日期串或孤立 '-' 后接非数字
                if i < scalars.count, scalars[i] == "-" || isIdentifierStart(scalars[i]) {
                    return false
                }
                if !sawDigit && s == "-" {
                    // 可能是 -Infinity
                    var wordEnd = i
                    while wordEnd < scalars.count, isIdentifierContinue(scalars[wordEnd]) { wordEnd += 1 }
                    var view = String.UnicodeScalarView()
                    for p in i..<wordEnd { view.append(scalars[p]) }
                    if String(view) == "Infinity" {
                        i = wordEnd
                    } else {
                        return false
                    }
                }
            default:
                if isIdentifierStart(s) {
                    let start = i
                    i += 1
                    while i < scalars.count, isIdentifierContinue(scalars[i]) { i += 1 }
                    var view = String.UnicodeScalarView()
                    for p in start..<i { view.append(scalars[p]) }
                    let word = String(view)
                    switch word {
                    case "true", "false", "null", "undefined", "NaN", "Infinity", "True", "False", "None":
                        valueTokenCount += 1
                    default:
                        return false
                    }
                } else {
                    return false
                }
            }
        }

        let hasUnclosedBracket = openBracketCount > closeBracketCount && (valueTokenCount > 0 || openBracketCount > 1)
        let hasNestedJSONArray = openBracketCount >= 2 && (valueTokenCount > 0 || openBracketCount > maxNestingDepth)
        return hasComma || hasQuote || hasUnclosedBracket || hasNestedJSONArray || valueTokenCount >= 2
    }

    // MARK: - Character Helpers

    private static func isJSONWhitespace(_ s: Unicode.Scalar) -> Bool {
        s == " " || s == "\t" || s == "\n" || s == "\r"
    }

    private static func isGeneralWhitespace(_ s: Unicode.Scalar) -> Bool {
        CharacterSet.whitespacesAndNewlines.contains(s)
    }

    private static func isASCIIDigit(_ s: Unicode.Scalar) -> Bool {
        s >= "0" && s <= "9"
    }

    private static func isHexDigit(_ s: Unicode.Scalar) -> Bool {
        (s >= "0" && s <= "9") || (s >= "a" && s <= "f") || (s >= "A" && s <= "F")
    }

    private static func isIdentifierStart(_ s: Unicode.Scalar) -> Bool {
        (s >= "a" && s <= "z") || (s >= "A" && s <= "Z") || s == "_" || s == "$"
    }

    private static func isIdentifierContinue(_ s: Unicode.Scalar) -> Bool {
        isIdentifierStart(s) || isASCIIDigit(s)
    }

    private static func isNumberJunk(_ s: Unicode.Scalar) -> Bool {
        isASCIIDigit(s) || (s >= "a" && s <= "z") || (s >= "A" && s <= "Z") || s == "_"
    }
}
