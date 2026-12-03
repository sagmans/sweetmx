// Pure UTF-16 Markdown parser and editing transforms for Quick Scratchpad.
//
// Operates strictly on UTF-16 code units so every returned `NSRange` maps 1:1 to `NSTextStorage`
// without grapheme-cluster drift on emoji, surrogate pairs, or Turkish characters. Kept free of
// AppKit and SwiftUI so parsing and list/task transforms stay fast, deterministic, and isolated.

import Foundation

/// Pure live-Markdown syntax analyzer and text-transform engine for Quick Scratchpad.
nonisolated enum MarkdownSyntax {
    /// Classification of a single document line, carrying UTF-16 ranges for its syntax markers.
    enum LineKind: Equatable, Sendable {
        case paragraph
        case heading(level: Int, markerRange: NSRange)
        case task(indentRange: NSRange, markerRange: NSRange, checkboxRange: NSRange, checked: Bool, bodyRange: NSRange)
        case bullet(indentRange: NSRange, markerRange: NSRange)
        case ordered(indentRange: NSRange, markerRange: NSRange, number: Int)
        case blockquote(markerRange: NSRange)
        case codeFence
        case codeBlockLine
    }

    /// Inline formatting constructs recognized outside fenced code blocks and inline code.
    enum InlineKind: Equatable, Sendable {
        case bold
        case italic
        case strikethrough
        case inlineCode
        case link(url: URL?)
    }

    /// One inline formatted span inside a parsed line, separating display content from syntax delimiters.
    struct InlineSpan: Equatable, Sendable {
        let kind: InlineKind
        let fullRange: NSRange
        let contentRange: NSRange
        let syntaxRanges: [NSRange]
    }

    /// Parsed metadata for one document line in UTF-16 coordinates.
    struct LineInfo: Equatable, Sendable {
        /// Line range excluding its trailing line ending (`\n` or `\r\n`).
        let range: NSRange
        /// Line range including its trailing line ending, if present.
        let fullRange: NSRange
        let kind: LineKind
        let inlineSpans: [InlineSpan]
    }

    /// Result of a pure editing transform: updated document text and resulting UTF-16 selection.
    struct EditResult: Equatable, Sendable {
        let text: String
        let selection: NSRange
    }

    /// Aggregate task counts for the header badge and `Clear Done` visibility.
    struct TaskSummary: Equatable, Sendable {
        let completed: Int
        let total: Int
        /// Checked tasks that can be deleted without discarding any unchecked indented subtask.
        let clearable: Int
    }

    private enum CodeUnit {
        static let tab: UInt16 = 0x09
        static let newline: UInt16 = 0x0A
        static let carriageReturn: UInt16 = 0x0D
        static let space: UInt16 = 0x20
        static let exclamation: UInt16 = 0x21
        static let doubleQuote: UInt16 = 0x22
        static let hash: UInt16 = 0x23
        static let singleQuote: UInt16 = 0x27
        static let openParen: UInt16 = 0x28
        static let closeParen: UInt16 = 0x29
        static let asterisk: UInt16 = 0x2A
        static let plus: UInt16 = 0x2B
        static let comma: UInt16 = 0x2C
        static let dash: UInt16 = 0x2D
        static let dot: UInt16 = 0x2E
        static let slash: UInt16 = 0x2F
        static let digitZero: UInt16 = 0x30
        static let digitNine: UInt16 = 0x39
        static let colon: UInt16 = 0x3A
        static let semicolon: UInt16 = 0x3B
        static let lessThan: UInt16 = 0x3C
        static let greaterThan: UInt16 = 0x3E
        static let question: UInt16 = 0x3F
        static let upperA: UInt16 = 0x41
        static let upperX: UInt16 = 0x58
        static let upperZ: UInt16 = 0x5A
        static let openBracket: UInt16 = 0x5B
        static let closeBracket: UInt16 = 0x5D
        static let underscore: UInt16 = 0x5F
        static let backtick: UInt16 = 0x60
        static let lowerA: UInt16 = 0x61
        static let lowerH: UInt16 = 0x68
        static let lowerP: UInt16 = 0x70
        static let lowerS: UInt16 = 0x73
        static let lowerT: UInt16 = 0x74
        static let lowerX: UInt16 = 0x78
        static let lowerZ: UInt16 = 0x7A
        static let tilde: UInt16 = 0x7E
        static let asciiCaseBit: UInt16 = 0x20
    }

    private enum Token {
        static let maxHeadingLevel = 3
        static let minFenceBackticks = 3
        static let indentWidth = 2
        static let tabIndentWidth = 2
        static let indentUnit = "  "
        static let uncheckedPrefix = "- [ ] "
        static let uncheckedMark = " "
        static let checkedMark = "x"
        static let newlineString = "\n"
        static let taskMarkerLength = 6
        static let taskBracketOpenOffset = 2
        static let taskCheckOffset = 3
        static let taskBracketCloseOffset = 4
        static let taskTrailingSpaceOffset = 5
        static let doubleMarkerLength = 2
        static let singleMarkerLength = 1
        static let allowedSchemes: Set<String> = ["http", "https"]
        static let trailingURLPunctuation: Set<UInt16> = [
            CodeUnit.dot, CodeUnit.comma, CodeUnit.semicolon,
            CodeUnit.colon, CodeUnit.exclamation, CodeUnit.question,
        ]
        static let bareURLStopUnits: Set<UInt16> = [
            CodeUnit.space, CodeUnit.tab, CodeUnit.newline, CodeUnit.carriageReturn,
            CodeUnit.lessThan, CodeUnit.greaterThan, CodeUnit.doubleQuote,
            CodeUnit.singleQuote, CodeUnit.closeBracket,
        ]
        static let httpPrefix: [UInt16] = [
            CodeUnit.lowerH, CodeUnit.lowerT, CodeUnit.lowerT, CodeUnit.lowerP,
            CodeUnit.colon, CodeUnit.slash, CodeUnit.slash,
        ]
        static let httpsPrefix: [UInt16] = [
            CodeUnit.lowerH, CodeUnit.lowerT, CodeUnit.lowerT, CodeUnit.lowerP,
            CodeUnit.lowerS, CodeUnit.colon, CodeUnit.slash, CodeUnit.slash,
        ]
    }

    private struct RawLine {
        let range: NSRange
        let fullRange: NSRange
    }

    // MARK: - Public Parsing API

    /// Parses `text` into line-level block kinds and inline spans with exact UTF-16 `NSRange`s.
    static func parse(_ text: String) -> [LineInfo] {
        let units = Array(text.utf16)
        let rawLines = splitLines(units)
        var result: [LineInfo] = []
        result.reserveCapacity(rawLines.count)
        var activeFenceLength: Int?

        for raw in rawLines {
            if let openLength = activeFenceLength {
                if isClosingFence(units, range: raw.range, minBackticks: openLength) {
                    activeFenceLength = nil
                    result.append(LineInfo(range: raw.range, fullRange: raw.fullRange, kind: .codeFence, inlineSpans: []))
                } else {
                    result.append(LineInfo(range: raw.range, fullRange: raw.fullRange, kind: .codeBlockLine, inlineSpans: []))
                }
                continue
            }

            if let fenceLength = openingFenceLength(units, range: raw.range) {
                activeFenceLength = fenceLength
                result.append(LineInfo(range: raw.range, fullRange: raw.fullRange, kind: .codeFence, inlineSpans: []))
                continue
            }

            let kind = classifyLine(units, range: raw.range)
            let inlineRange = inlineBodyRange(for: kind, lineRange: raw.range)
            let spans = scanInlineSpans(units, in: inlineRange)
            result.append(LineInfo(range: raw.range, fullRange: raw.fullRange, kind: kind, inlineSpans: spans))
        }
        return result
    }

    /// Validates that a raw link target uses an explicit `http` or `https` URL with a non-empty host.
    static func safeHTTPURL(from raw: String) -> URL? {
        guard let url = URL(string: raw),
              let scheme = url.scheme?.lowercased(),
              Token.allowedSchemes.contains(scheme),
              let host = url.host,
              !host.isEmpty
        else { return nil }
        return url
    }

    /// Returns the parsed line index containing a UTF-16 offset, clamped safely to document bounds.
    static func lineIndex(in lines: [LineInfo], forUTF16Location location: Int) -> Int {
        guard !lines.isEmpty else { return 0 }
        let clamped = max(0, location)
        for (index, line) in lines.enumerated() where clamped <= NSMaxRange(line.range) {
            return index
        }
        return lines.count - 1
    }

    // MARK: - Pure Editing Transforms

    /// Produces a minimal 1-code-unit replacement toggling a task checkbox at `lineIndex`.
    static func toggleTaskAtLine(in text: String, lineIndex: Int) -> (range: NSRange, replacement: String)? {
        let lines = parse(text)
        guard lines.indices.contains(lineIndex),
              case let .task(_, _, checkboxRange, checked, _) = lines[lineIndex].kind
        else { return nil }
        return (range: checkboxRange, replacement: checked ? Token.uncheckedMark : Token.checkedMark)
    }

    /// Toggles a task checkbox on the caret's line, or converts a bullet/paragraph line into a task.
    static func toggleCheckbox(in text: String, atUTF16Location location: Int) -> EditResult? {
        let units = Array(text.utf16)
        let clamped = min(max(0, location), units.count)
        let lines = parse(text)
        let index = lineIndex(in: lines, forUTF16Location: clamped)
        let line = lines[index]

        switch line.kind {
        case let .task(_, _, checkboxRange, checked, _):
            let mark = checked ? Token.uncheckedMark : Token.checkedMark
            let updated = replacingUTF16(units, range: checkboxRange, with: mark)
            return EditResult(text: updated, selection: NSRange(location: clamped, length: 0))

        case let .bullet(indentRange, markerRange):
            let updated = replacingUTF16(units, range: markerRange, with: Token.uncheckedPrefix)
            let markerEnd = NSMaxRange(markerRange)
            let newMarkerEnd = NSMaxRange(indentRange) + Token.taskMarkerLength
            let nextLocation = clamped >= markerEnd ? clamped + (Token.taskMarkerLength - markerRange.length) : newMarkerEnd
            return EditResult(text: updated, selection: NSRange(location: nextLocation, length: 0))

        case .paragraph:
            let indentEnd = skipIndentation(units, from: line.range.location, limit: NSMaxRange(line.range))
            let insertRange = NSRange(location: indentEnd, length: 0)
            let updated = replacingUTF16(units, range: insertRange, with: Token.uncheckedPrefix)
            let nextLocation = clamped >= indentEnd ? clamped + Token.taskMarkerLength : indentEnd + Token.taskMarkerLength
            return EditResult(text: updated, selection: NSRange(location: nextLocation, length: 0))

        case .heading, .ordered, .blockquote, .codeFence, .codeBlockLine:
            return nil
        }
    }

    /// Continues a task, bullet, or ordered list on Return, or clears an empty list prefix cleanly.
    static func continueListOnReturn(in text: String, selection: NSRange) -> EditResult? {
        guard selection.length == 0 else { return nil }
        let units = Array(text.utf16)
        let caret = min(max(0, selection.location), units.count)
        let lines = parse(text)
        let line = lines[lineIndex(in: lines, forUTF16Location: caret)]
        let lineEnd = NSMaxRange(line.range)

        guard let continuation = listContinuation(for: line.kind, units: units, lineEnd: lineEnd),
              caret >= continuation.markerEnd
        else { return nil }

        if continuation.isEmptyBody, caret == lineEnd {
            let updated = replacingUTF16(units, range: line.range, with: "")
            return EditResult(text: updated, selection: NSRange(location: line.range.location, length: 0))
        }

        let insertion = Token.newlineString + continuation.nextPrefix
        let updated = replacingUTF16(units, range: NSRange(location: caret, length: 0), with: insertion)
        return EditResult(text: updated, selection: NSRange(location: caret + insertion.utf16.count, length: 0))
    }

    /// Indents or outdents every line touched by `selection` by two spaces while keeping selection intact.
    static func indentLines(in text: String, selection: NSRange, outdent: Bool) -> EditResult {
        let units = Array(text.utf16)
        let clamped = clampSelection(selection, length: units.count)
        let lines = parse(text)
        let rangeIndices = affectedLineIndices(in: lines, selection: clamped)

        var output: [UInt16] = []
        output.reserveCapacity(units.count + rangeIndices.count * Token.indentWidth)
        let indentUnits = Array(Token.indentUnit.utf16)
        var cursor = 0
        var firstLineDelta = 0
        var totalDelta = 0

        for index in rangeIndices {
            let lineStart = lines[index].range.location
            let lineEnd = NSMaxRange(lines[index].range)
            if lineStart > cursor {
                output.append(contentsOf: units[cursor ..< lineStart])
            }
            let delta: Int
            if outdent {
                let removed = outdentWidth(units, lineStart: lineStart, lineEnd: lineEnd)
                cursor = lineStart + removed
                delta = -removed
            } else {
                output.append(contentsOf: indentUnits)
                cursor = lineStart
                delta = indentUnits.count
            }
            if index == rangeIndices.lowerBound {
                firstLineDelta = delta
            }
            totalDelta += delta
        }
        if cursor < units.count {
            output.append(contentsOf: units[cursor ..< units.count])
        }

        let firstLineStart = lines[rangeIndices.lowerBound].range.location
        let newStart = max(firstLineStart, clamped.location + firstLineDelta)
        let newLength = clamped.length == 0 ? 0 : max(0, clamped.length + totalDelta - firstLineDelta)
        let maxEnd = output.count
        let safeStart = min(newStart, maxEnd)
        let safeLength = min(newLength, maxEnd - safeStart)
        return EditResult(
            text: String(decoding: output, as: UTF16.self),
            selection: NSRange(location: safeStart, length: safeLength)
        )
    }

    /// Toggles an inline syntax wrapper (`**`, `*`, `` ` ``, `~~`) around `selection`.
    static func wrapInline(in text: String, selection: NSRange, marker: String) -> EditResult {
        let units = Array(text.utf16)
        let markerUnits = Array(marker.utf16)
        let markerLen = markerUnits.count
        let clamped = clampSelection(selection, length: units.count)
        guard markerLen > 0 else {
            return EditResult(text: text, selection: clamped)
        }

        if clamped.length == 0 {
            let updated = replacingUTF16(units, range: clamped, with: marker + marker)
            return EditResult(text: updated, selection: NSRange(location: clamped.location + markerLen, length: 0))
        }

        let selStart = clamped.location
        let selEnd = NSMaxRange(clamped)
        if selStart >= markerLen,
           selEnd + markerLen <= units.count,
           matches(units, at: selStart - markerLen, pattern: markerUnits),
           matches(units, at: selEnd, pattern: markerUnits)
        {
            let outerRange = NSRange(location: selStart - markerLen, length: clamped.length + markerLen * 2)
            let inner = String(decoding: units[selStart ..< selEnd], as: UTF16.self)
            let updated = replacingUTF16(units, range: outerRange, with: inner)
            return EditResult(text: updated, selection: NSRange(location: selStart - markerLen, length: clamped.length))
        }

        if clamped.length >= markerLen * 2,
           matches(units, at: selStart, pattern: markerUnits),
           matches(units, at: selEnd - markerLen, pattern: markerUnits)
        {
            let innerStart = selStart + markerLen
            let innerEnd = selEnd - markerLen
            let inner = String(decoding: units[innerStart ..< innerEnd], as: UTF16.self)
            let updated = replacingUTF16(units, range: clamped, with: inner)
            return EditResult(text: updated, selection: NSRange(location: selStart, length: innerEnd - innerStart))
        }

        let inner = String(decoding: units[selStart ..< selEnd], as: UTF16.self)
        let updated = replacingUTF16(units, range: clamped, with: marker + inner + marker)
        return EditResult(text: updated, selection: NSRange(location: selStart + markerLen, length: clamped.length))
    }

    /// Counts completed, total, and safely clearable completed tasks across the document.
    static func taskSummary(in text: String) -> TaskSummary {
        let units = Array(text.utf16)
        let lines = parse(text)
        let removable = removableLineSet(units: units, lines: lines)
        var completed = 0
        var total = 0
        var clearable = 0

        for (index, line) in lines.enumerated() {
            guard case let .task(_, _, _, checked, _) = line.kind else { continue }
            total += 1
            if checked {
                completed += 1
                if removable.contains(index) {
                    clearable += 1
                }
            }
        }
        return TaskSummary(completed: completed, total: total, clearable: clearable)
    }

    /// Deletes clearable completed `- [x]` tasks (and their cleared indented subtrees) while
    /// preserving any checked parent that still owns an unchecked indented `- [ ]` subtask.
    static func clearCompletedTasks(in text: String) -> (text: String, removedCount: Int) {
        let units = Array(text.utf16)
        let lines = parse(text)
        let removable = removableLineSet(units: units, lines: lines)
        guard !removable.isEmpty else { return (text, 0) }

        var removedTasks = 0
        for index in removable {
            if case .task(_, _, _, true, _) = lines[index].kind {
                removedTasks += 1
            }
        }
        guard removedTasks > 0 else { return (text, 0) }

        let keptIndices = keptLineIndicesAfterRemoval(units: units, lines: lines, removable: removable)
        let rebuilt = rebuildText(units: units, lines: lines, keptIndices: keptIndices)
        return (rebuilt, removedTasks)
    }

    // MARK: - Line Splitting & Classification

    private static func splitLines(_ units: [UInt16]) -> [RawLine] {
        var result: [RawLine] = []
        var lineStart = 0
        var index = 0
        let count = units.count

        while index < count {
            if units[index] == CodeUnit.newline {
                let hasCR = index > lineStart && units[index - 1] == CodeUnit.carriageReturn
                let contentEnd = hasCR ? index - 1 : index
                let range = NSRange(location: lineStart, length: contentEnd - lineStart)
                let fullRange = NSRange(location: lineStart, length: (index + 1) - lineStart)
                result.append(RawLine(range: range, fullRange: fullRange))
                lineStart = index + 1
            }
            index += 1
        }
        let trailingRange = NSRange(location: lineStart, length: count - lineStart)
        result.append(RawLine(range: trailingRange, fullRange: trailingRange))
        return result
    }

    private static func openingFenceLength(_ units: [UInt16], range: NSRange) -> Int? {
        let start = range.location
        let end = NSMaxRange(range)
        let firstNonSpace = skipIndentation(units, from: start, limit: end)
        var cursor = firstNonSpace
        while cursor < end, units[cursor] == CodeUnit.backtick {
            cursor += 1
        }
        let backticks = cursor - firstNonSpace
        return backticks >= Token.minFenceBackticks ? backticks : nil
    }

    private static func isClosingFence(_ units: [UInt16], range: NSRange, minBackticks: Int) -> Bool {
        let start = range.location
        let end = NSMaxRange(range)
        let firstNonSpace = skipIndentation(units, from: start, limit: end)
        var cursor = firstNonSpace
        while cursor < end, units[cursor] == CodeUnit.backtick {
            cursor += 1
        }
        guard cursor - firstNonSpace >= minBackticks else { return false }
        while cursor < end {
            guard isHorizontalSpace(units[cursor]) else { return false }
            cursor += 1
        }
        return true
    }

    private static func classifyLine(_ units: [UInt16], range: NSRange) -> LineKind {
        let start = range.location
        let end = NSMaxRange(range)
        guard start < end else { return .paragraph }

        if let heading = parseHeading(units, start: start, end: end) {
            return heading
        }
        if let quote = parseBlockquote(units, start: start, end: end) {
            return quote
        }
        let indentEnd = skipIndentation(units, from: start, limit: end)
        let indentRange = NSRange(location: start, length: indentEnd - start)
        if let task = parseTask(units, indentRange: indentRange, start: indentEnd, end: end) {
            return task
        }
        if let bullet = parseBullet(units, indentRange: indentRange, start: indentEnd, end: end) {
            return bullet
        }
        if let ordered = parseOrdered(units, indentRange: indentRange, start: indentEnd, end: end) {
            return ordered
        }
        return .paragraph
    }

    private static func parseHeading(_ units: [UInt16], start: Int, end: Int) -> LineKind? {
        var cursor = start
        while cursor < end, units[cursor] == CodeUnit.hash, cursor - start < Token.maxHeadingLevel {
            cursor += 1
        }
        let level = cursor - start
        guard level > 0, cursor < end, units[cursor] == CodeUnit.space else { return nil }
        return .heading(level: level, markerRange: NSRange(location: start, length: level + 1))
    }

    private static func parseBlockquote(_ units: [UInt16], start: Int, end: Int) -> LineKind? {
        guard units[start] == CodeUnit.greaterThan else { return nil }
        let hasSpace = start + 1 < end && units[start + 1] == CodeUnit.space
        return .blockquote(markerRange: NSRange(location: start, length: hasSpace ? 2 : 1))
    }

    private static func parseTask(_ units: [UInt16], indentRange: NSRange, start: Int, end: Int) -> LineKind? {
        guard start + Token.taskMarkerLength <= end else { return nil }
        let bullet = units[start]
        guard bullet == CodeUnit.dash || bullet == CodeUnit.asterisk,
              units[start + 1] == CodeUnit.space,
              units[start + Token.taskBracketOpenOffset] == CodeUnit.openBracket,
              units[start + Token.taskBracketCloseOffset] == CodeUnit.closeBracket,
              units[start + Token.taskTrailingSpaceOffset] == CodeUnit.space
        else { return nil }
        let mark = units[start + Token.taskCheckOffset]
        let checked: Bool
        switch mark {
        case CodeUnit.space: checked = false
        case CodeUnit.lowerX, CodeUnit.upperX: checked = true
        default: return nil
        }
        let markerRange = NSRange(location: start, length: Token.taskMarkerLength)
        let checkboxRange = NSRange(location: start + Token.taskCheckOffset, length: 1)
        let bodyStart = start + Token.taskMarkerLength
        let bodyRange = NSRange(location: bodyStart, length: end - bodyStart)
        return .task(
            indentRange: indentRange,
            markerRange: markerRange,
            checkboxRange: checkboxRange,
            checked: checked,
            bodyRange: bodyRange
        )
    }

    private static func parseBullet(_ units: [UInt16], indentRange: NSRange, start: Int, end: Int) -> LineKind? {
        guard start + 2 <= end else { return nil }
        let unit = units[start]
        guard unit == CodeUnit.dash || unit == CodeUnit.asterisk || unit == CodeUnit.plus,
              units[start + 1] == CodeUnit.space
        else { return nil }
        return .bullet(indentRange: indentRange, markerRange: NSRange(location: start, length: 2))
    }

    private static func parseOrdered(_ units: [UInt16], indentRange: NSRange, start: Int, end: Int) -> LineKind? {
        var cursor = start
        while cursor < end, isASCIIDigit(units[cursor]) {
            cursor += 1
        }
        guard cursor > start, cursor + 2 <= end,
              units[cursor] == CodeUnit.dot,
              units[cursor + 1] == CodeUnit.space
        else { return nil }
        let digits = String(decoding: units[start ..< cursor], as: UTF16.self)
        let number = Int(digits) ?? 1
        return .ordered(
            indentRange: indentRange,
            markerRange: NSRange(location: start, length: (cursor + 2) - start),
            number: number
        )
    }

    private static func inlineBodyRange(for kind: LineKind, lineRange: NSRange) -> NSRange {
        let lineEnd = NSMaxRange(lineRange)
        switch kind {
        case .paragraph:
            return lineRange
        case let .heading(_, markerRange), let .blockquote(markerRange):
            let start = NSMaxRange(markerRange)
            return NSRange(location: start, length: max(0, lineEnd - start))
        case let .task(_, _, _, _, bodyRange):
            return bodyRange
        case let .bullet(_, markerRange), let .ordered(_, markerRange, _):
            let start = NSMaxRange(markerRange)
            return NSRange(location: start, length: max(0, lineEnd - start))
        case .codeFence, .codeBlockLine:
            return NSRange(location: lineRange.location, length: 0)
        }
    }

    // MARK: - Inline Scanner

    private struct ScanWindow {
        let start: Int
        let end: Int
    }

    private struct DelimiterRule {
        let unit: UInt16
        let kind: InlineKind
        let width: Int
        let wordBoundary: Bool
    }

    private static func scanInlineSpans(_ units: [UInt16], in range: NSRange) -> [InlineSpan] {
        let start = range.location
        let end = NSMaxRange(range)
        guard start < end else { return [] }

        let window = ScanWindow(start: start, end: end)
        var spans: [InlineSpan] = []
        var index = start
        while index < end {
            if let span = scanSpanAt(units, index: index, window: window) {
                spans.append(span)
                index = NSMaxRange(span.fullRange)
            } else {
                index += 1
            }
        }
        return spans
    }

    private static func scanSpanAt(_ units: [UInt16], index: Int, window: ScanWindow) -> InlineSpan? {
        let unit = units[index]
        switch unit {
        case CodeUnit.backtick:
            return scanInlineCode(units, index: index, end: window.end)
        case CodeUnit.openBracket:
            return scanMarkdownLink(units, index: index, end: window.end)
        case CodeUnit.asterisk:
            return scanDelimited(units, index: index, window: window, rule: DelimiterRule(unit: unit, kind: .bold, width: Token.doubleMarkerLength, wordBoundary: false))
                ?? scanDelimited(units, index: index, window: window, rule: DelimiterRule(unit: unit, kind: .italic, width: Token.singleMarkerLength, wordBoundary: false))
        case CodeUnit.underscore:
            return scanDelimited(units, index: index, window: window, rule: DelimiterRule(unit: unit, kind: .bold, width: Token.doubleMarkerLength, wordBoundary: true))
                ?? scanDelimited(units, index: index, window: window, rule: DelimiterRule(unit: unit, kind: .italic, width: Token.singleMarkerLength, wordBoundary: true))
        case CodeUnit.tilde:
            return scanDelimited(units, index: index, window: window, rule: DelimiterRule(unit: unit, kind: .strikethrough, width: Token.doubleMarkerLength, wordBoundary: false))
        case CodeUnit.lowerH, CodeUnit.lowerH & ~CodeUnit.asciiCaseBit:
            return scanBareURL(units, index: index, window: window)
        default:
            return nil
        }
    }

    private static func scanInlineCode(_ units: [UInt16], index: Int, end: Int) -> InlineSpan? {
        var cursor = index + 1
        while cursor < end, units[cursor] != CodeUnit.backtick {
            cursor += 1
        }
        guard cursor < end, cursor > index + 1 else { return nil }
        return InlineSpan(
            kind: .inlineCode,
            fullRange: NSRange(location: index, length: cursor - index + 1),
            contentRange: NSRange(location: index + 1, length: cursor - index - 1),
            syntaxRanges: [
                NSRange(location: index, length: Token.singleMarkerLength),
                NSRange(location: cursor, length: Token.singleMarkerLength),
            ]
        )
    }

    private static func scanMarkdownLink(_ units: [UInt16], index: Int, end: Int) -> InlineSpan? {
        var labelEnd = index + 1
        while labelEnd < end, units[labelEnd] != CodeUnit.closeBracket {
            if units[labelEnd] == CodeUnit.openBracket {
                return nil
            }
            labelEnd += 1
        }
        guard labelEnd > index + 1,
              labelEnd + 2 < end,
              units[labelEnd + 1] == CodeUnit.openParen
        else { return nil }

        let urlStart = labelEnd + 2
        guard let urlEnd = scanBalancedURL(units, from: urlStart, limit: end), urlEnd > urlStart else {
            return nil
        }
        let rawURL = String(decoding: units[urlStart ..< urlEnd], as: UTF16.self)
        let safeURL = safeHTTPURL(from: rawURL)
        let fullRange = NSRange(location: index, length: (urlEnd + 1) - index)
        let contentRange = NSRange(location: index + 1, length: labelEnd - (index + 1))
        // Keep unsafe link syntax visible so non-http(s) targets cannot be visually disguised.
        let syntaxRanges = safeURL == nil ? [] : [
            NSRange(location: index, length: Token.singleMarkerLength),
            NSRange(location: labelEnd, length: (urlEnd + 1) - labelEnd),
        ]
        return InlineSpan(kind: .link(url: safeURL), fullRange: fullRange, contentRange: contentRange, syntaxRanges: syntaxRanges)
    }

    private static func scanBalancedURL(_ units: [UInt16], from start: Int, limit: Int) -> Int? {
        var cursor = start
        var depth = 0
        while cursor < limit {
            let unit = units[cursor]
            if isHorizontalSpace(unit) {
                return nil
            }
            if unit == CodeUnit.openParen {
                depth += 1
            } else if unit == CodeUnit.closeParen {
                if depth == 0 {
                    return cursor
                }
                depth -= 1
            }
            cursor += 1
        }
        return nil
    }

    private static func scanDelimited(_ units: [UInt16], index: Int, window: ScanWindow, rule: DelimiterRule) -> InlineSpan? {
        let width = rule.width
        guard hasDelimiterRun(units, at: index, width: width, unit: rule.unit, limit: window.end),
              index + width * 2 < window.end,
              !isHorizontalSpace(units[index + width])
        else { return nil }
        if width == Token.singleMarkerLength, units[index + 1] == rule.unit {
            return nil
        }
        if rule.wordBoundary, index > window.start, isWordUnit(units[index - 1]) {
            return nil
        }

        var cursor = index + width
        while cursor + width <= window.end {
            if isClosingDelimiter(units, at: cursor, openEnd: index + width, window: window, rule: rule) {
                return InlineSpan(
                    kind: rule.kind,
                    fullRange: NSRange(location: index, length: (cursor + width) - index),
                    contentRange: NSRange(location: index + width, length: cursor - (index + width)),
                    syntaxRanges: [
                        NSRange(location: index, length: width),
                        NSRange(location: cursor, length: width),
                    ]
                )
            }
            cursor += 1
        }
        return nil
    }

    private static func hasDelimiterRun(_ units: [UInt16], at offset: Int, width: Int, unit: UInt16, limit: Int) -> Bool {
        guard offset + width <= limit else { return false }
        for step in 0 ..< width where units[offset + step] != unit {
            return false
        }
        return true
    }

    private static func isClosingDelimiter(_ units: [UInt16], at cursor: Int, openEnd: Int, window: ScanWindow, rule: DelimiterRule) -> Bool {
        guard cursor > openEnd,
              hasDelimiterRun(units, at: cursor, width: rule.width, unit: rule.unit, limit: window.end),
              !isHorizontalSpace(units[cursor - 1])
        else { return false }
        if rule.width == Token.singleMarkerLength, cursor + 1 < window.end, units[cursor + 1] == rule.unit {
            return false
        }
        if rule.wordBoundary, cursor + rule.width < window.end, isWordUnit(units[cursor + rule.width]) {
            return false
        }
        return true
    }

    private static func scanBareURL(_ units: [UInt16], index: Int, window: ScanWindow) -> InlineSpan? {
        let start = window.start
        let end = window.end
        if index > start {
            let previous = units[index - 1]
            guard isHorizontalSpace(previous) || previous == CodeUnit.openParen || previous == CodeUnit.lessThan else {
                return nil
            }
        }
        let prefixLen: Int
        if matchesCaseInsensitiveASCII(units, at: index, limit: end, pattern: Token.httpsPrefix) {
            prefixLen = Token.httpsPrefix.count
        } else if matchesCaseInsensitiveASCII(units, at: index, limit: end, pattern: Token.httpPrefix) {
            prefixLen = Token.httpPrefix.count
        } else {
            return nil
        }

        var cursor = index + prefixLen
        var openParens = 0
        while cursor < end {
            let unit = units[cursor]
            if Token.bareURLStopUnits.contains(unit) {
                break
            }
            if unit == CodeUnit.openParen {
                openParens += 1
            } else if unit == CodeUnit.closeParen {
                if openParens == 0 {
                    break
                }
                openParens -= 1
            }
            cursor += 1
        }
        while cursor > index + prefixLen, Token.trailingURLPunctuation.contains(units[cursor - 1]) {
            cursor -= 1
        }
        guard cursor > index + prefixLen else { return nil }
        let raw = String(decoding: units[index ..< cursor], as: UTF16.self)
        guard let url = safeHTTPURL(from: raw) else { return nil }
        let range = NSRange(location: index, length: cursor - index)
        return InlineSpan(kind: .link(url: url), fullRange: range, contentRange: range, syntaxRanges: [])
    }

    // MARK: - Task Clearing & List Helpers

    private struct ListContinuation {
        let markerEnd: Int
        let isEmptyBody: Bool
        let nextPrefix: String
    }

    private static func listContinuation(for kind: LineKind, units: [UInt16], lineEnd: Int) -> ListContinuation? {
        switch kind {
        case let .task(indentRange, markerRange, _, _, bodyRange):
            let indent = sliceString(units, range: indentRange)
            return ListContinuation(
                markerEnd: NSMaxRange(markerRange),
                isEmptyBody: isBlank(units, range: bodyRange),
                nextPrefix: indent + Token.uncheckedPrefix
            )
        case let .bullet(indentRange, markerRange):
            let indent = sliceString(units, range: indentRange)
            let marker = sliceString(units, range: markerRange)
            let bodyRange = NSRange(location: NSMaxRange(markerRange), length: max(0, lineEnd - NSMaxRange(markerRange)))
            return ListContinuation(
                markerEnd: NSMaxRange(markerRange),
                isEmptyBody: isBlank(units, range: bodyRange),
                nextPrefix: indent + marker
            )
        case let .ordered(indentRange, markerRange, number):
            let indent = sliceString(units, range: indentRange)
            let nextNumber = number < Int.max ? number + 1 : number
            let bodyRange = NSRange(location: NSMaxRange(markerRange), length: max(0, lineEnd - NSMaxRange(markerRange)))
            return ListContinuation(
                markerEnd: NSMaxRange(markerRange),
                isEmptyBody: isBlank(units, range: bodyRange),
                nextPrefix: "\(indent)\(nextNumber). "
            )
        case .paragraph, .heading, .blockquote, .codeFence, .codeBlockLine:
            return nil
        }
    }

    private static func removableLineSet(units: [UInt16], lines: [LineInfo]) -> Set<Int> {
        let indents = lines.map { visualIndent(units, range: $0.range) }
        let blanks = lines.map { isBlank(units, range: $0.range) }
        var removable = Set<Int>()

        for (index, line) in lines.enumerated() {
            guard !removable.contains(index),
                  case .task(_, _, _, true, _) = line.kind
            else { continue }

            let subtreeEnd = subtreeEndIndex(after: index, baseIndent: indents[index], indents: indents, blanks: blanks)
            let hasUncheckedChild = ((index + 1) ..< subtreeEnd).contains { child in
                if case .task(_, _, _, false, _) = lines[child].kind {
                    return true
                }
                return false
            }
            if !hasUncheckedChild {
                for lineIndex in index ..< subtreeEnd {
                    removable.insert(lineIndex)
                }
            }
        }
        return removable
    }

    private static func subtreeEndIndex(after parentIndex: Int, baseIndent: Int, indents: [Int], blanks: [Bool]) -> Int {
        var cursor = parentIndex + 1
        var lastNonBlankInSubtree = parentIndex + 1
        while cursor < indents.count {
            if blanks[cursor] {
                cursor += 1
                continue
            }
            if indents[cursor] > baseIndent {
                cursor += 1
                lastNonBlankInSubtree = cursor
            } else {
                break
            }
        }
        return lastNonBlankInSubtree
    }

    private static func keptLineIndicesAfterRemoval(units: [UInt16], lines: [LineInfo], removable: Set<Int>) -> [Int] {
        var kept: [Int] = []
        kept.reserveCapacity(lines.count - removable.count)
        var droppedSinceLastKept = false

        for index in lines.indices {
            if removable.contains(index) {
                droppedSinceLastKept = true
                continue
            }
            let currentBlank = isBlank(units, range: lines[index].range)
            if droppedSinceLastKept, currentBlank {
                if kept.isEmpty {
                    continue
                }
                if let previous = kept.last, isBlank(units, range: lines[previous].range) {
                    continue
                }
            }
            kept.append(index)
            droppedSinceLastKept = false
        }

        // Drop a trailing empty placeholder left solely because every trailing line was cleared.
        if droppedSinceLastKept, let last = kept.last, isBlank(units, range: lines[last].range) {
            kept.removeLast()
        }
        return kept
    }

    private static func rebuildText(units: [UInt16], lines: [LineInfo], keptIndices: [Int]) -> String {
        guard !keptIndices.isEmpty else { return "" }
        var output: [UInt16] = []
        output.reserveCapacity(units.count)
        let newlineUnit = CodeUnit.newline
        for (position, lineIndex) in keptIndices.enumerated() {
            let line = lines[lineIndex]
            let range = line.range
            output.append(contentsOf: units[range.location ..< NSMaxRange(range)])
            if position + 1 < keptIndices.count {
                output.append(newlineUnit)
            }
        }
        return String(decoding: output, as: UTF16.self)
    }

    // MARK: - Low-Level UTF-16 Utilities

    private static func affectedLineIndices(in lines: [LineInfo], selection: NSRange) -> ClosedRange<Int> {
        let startLine = lineIndex(in: lines, forUTF16Location: selection.location)
        guard selection.length > 0 else { return startLine ... startLine }
        let rawEnd = NSMaxRange(selection)
        let endLine = lineIndex(in: lines, forUTF16Location: max(selection.location, rawEnd - 1))
        return startLine ... max(startLine, endLine)
    }

    private static func outdentWidth(_ units: [UInt16], lineStart: Int, lineEnd: Int) -> Int {
        guard lineStart < lineEnd else { return 0 }
        if units[lineStart] == CodeUnit.tab {
            return 1
        }
        var spaces = 0
        while lineStart + spaces < lineEnd, spaces < Token.indentWidth, units[lineStart + spaces] == CodeUnit.space {
            spaces += 1
        }
        return spaces
    }

    private static func clampSelection(_ selection: NSRange, length: Int) -> NSRange {
        let start = min(max(0, selection.location), length)
        let clampedLen = min(max(0, selection.length), length - start)
        return NSRange(location: start, length: clampedLen)
    }

    private static func replacingUTF16(_ units: [UInt16], range: NSRange, with replacement: String) -> String {
        let clamped = clampSelection(range, length: units.count)
        var output: [UInt16] = []
        let replacementUnits = Array(replacement.utf16)
        output.reserveCapacity(units.count - clamped.length + replacementUnits.count)
        output.append(contentsOf: units[0 ..< clamped.location])
        output.append(contentsOf: replacementUnits)
        output.append(contentsOf: units[NSMaxRange(clamped) ..< units.count])
        return String(decoding: output, as: UTF16.self)
    }

    private static func skipIndentation(_ units: [UInt16], from start: Int, limit: Int) -> Int {
        var cursor = start
        while cursor < limit, isHorizontalSpace(units[cursor]) {
            cursor += 1
        }
        return cursor
    }

    private static func visualIndent(_ units: [UInt16], range: NSRange) -> Int {
        var cursor = range.location
        let limit = NSMaxRange(range)
        var width = 0
        while cursor < limit {
            switch units[cursor] {
            case CodeUnit.space: width += 1
            case CodeUnit.tab: width += Token.tabIndentWidth
            default: return width
            }
            cursor += 1
        }
        return width
    }

    private static func isBlank(_ units: [UInt16], range: NSRange) -> Bool {
        skipIndentation(units, from: range.location, limit: NSMaxRange(range)) == NSMaxRange(range)
    }

    private static func sliceString(_ units: [UInt16], range: NSRange) -> String {
        let start = range.location
        let end = NSMaxRange(range)
        guard start < end else { return "" }
        return String(decoding: units[start ..< end], as: UTF16.self)
    }

    private static func matches(_ units: [UInt16], at offset: Int, pattern: [UInt16]) -> Bool {
        guard offset >= 0, offset + pattern.count <= units.count else { return false }
        for index in pattern.indices where units[offset + index] != pattern[index] {
            return false
        }
        return true
    }

    private static func matchesCaseInsensitiveASCII(_ units: [UInt16], at offset: Int, limit: Int, pattern: [UInt16]) -> Bool {
        guard offset >= 0, offset + pattern.count <= limit else { return false }
        for index in pattern.indices {
            let actual = units[offset + index]
            let lower = (actual >= CodeUnit.upperA && actual <= CodeUnit.upperZ) ? (actual | CodeUnit.asciiCaseBit) : actual
            if lower != pattern[index] {
                return false
            }
        }
        return true
    }

    private static func isHorizontalSpace(_ unit: UInt16) -> Bool {
        unit == CodeUnit.space || unit == CodeUnit.tab
    }

    private static func isASCIIDigit(_ unit: UInt16) -> Bool {
        unit >= CodeUnit.digitZero && unit <= CodeUnit.digitNine
    }

    private static func isWordUnit(_ unit: UInt16) -> Bool {
        isASCIIDigit(unit)
            || (unit >= CodeUnit.upperA && unit <= CodeUnit.upperZ)
            || (unit >= CodeUnit.lowerA && unit <= CodeUnit.lowerZ)
    }
}
