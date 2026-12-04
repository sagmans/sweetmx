// Pure UTF-16 Markdown parser for Quick Scratchpad.
//
// Operates strictly on UTF-16 code units so every returned `NSRange` maps 1:1 to `NSTextStorage`
// without grapheme-cluster drift on emoji, surrogate pairs, or Turkish characters. Tracks per-line
// exhausted delimiter rules so adversarial or unclosed Markdown markers stay strictly linear O(N).
// Editing transforms live in `MarkdownEditing.swift`.

import Foundation

/// Pure live-Markdown syntax analyzer and text-transform engine for Quick Scratchpad.
nonisolated enum MarkdownSyntax {
    /// Parsed UTF-16 ranges and completion status for one Markdown task line (`- [ ] ` / `- [x] `).
    struct TaskLine: Sendable {
        let indentRange: NSRange
        let markerRange: NSRange
        let checkboxRange: NSRange
        let checked: Bool
        let bodyRange: NSRange
    }

    /// Closed set of Markdown unordered bullet markers supported by Quick Scratchpad.
    enum BulletMarker: Hashable, Sendable {
        case dash
        case asterisk
        case plus
    }

    /// Role and metadata for a fenced code delimiter line (` ```swift ` or closing ` ``` `).
    enum CodeFence: Equatable, Sendable {
        case opening(backtickCount: Int, languageRange: NSRange)
        case closing(backtickCount: Int)

        var isOpening: Bool {
            if case .opening = self {
                return true
            }
            return false
        }

        var backtickCount: Int {
            switch self {
            case let .opening(count, _), let .closing(count): count
            }
        }
    }

    /// Classification of a single document line, carrying UTF-16 ranges for its syntax markers.
    enum LineKind: Sendable {
        case paragraph
        case heading(level: Int, markerRange: NSRange)
        case task(TaskLine)
        case bullet(indentRange: NSRange, markerRange: NSRange, marker: BulletMarker)
        case ordered(indentRange: NSRange, markerRange: NSRange, number: Int)
        case blockquote(markerRange: NSRange)
        case codeFence(CodeFence)
        case codeBlockLine

        var isBlockquote: Bool {
            if case .blockquote = self {
                return true
            }
            return false
        }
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
    struct InlineSpan: Sendable {
        let kind: InlineKind
        let fullRange: NSRange
        let contentRange: NSRange
        let syntaxRanges: [NSRange]
    }

    /// Parsed metadata for one document line in UTF-16 coordinates.
    struct LineInfo: Sendable {
        /// Line range excluding its trailing line ending (`\n` or `\r\n`).
        let range: NSRange
        /// Line range including its trailing line ending, if present.
        let fullRange: NSRange
        let kind: LineKind
        let inlineSpans: [InlineSpan]
    }

    /// Minimal contiguous UTF-16 range patch produced by a pure editing transform.
    ///
    /// Replacing only the modified range (rather than the entire buffer) keeps `NSUndoManager`
    /// snapshots small and avoids unnecessary TextKit layout invalidation on large notes.
    struct TextEdit: Sendable {
        let range: NSRange
        let replacement: String
        /// Resulting selection in post-edit UTF-16 coordinates, or `nil` to preserve the caller's selection.
        let selection: NSRange?
        /// Whether applying this edit should scroll the resulting selection into view.
        let scrollsToSelection: Bool

        init(range: NSRange, replacement: String, selection: NSRange?, scrollsToSelection: Bool = true) {
            self.range = range
            self.replacement = replacement
            self.selection = selection
            self.scrollsToSelection = scrollsToSelection
        }
    }

    /// Aggregate task counts for the header badge and `Clear Done` visibility.
    struct TaskSummary: Equatable, Sendable {
        let completed: Int
        let total: Int
        /// Checked tasks that can be deleted without discarding any unchecked indented subtask.
        let clearable: Int
    }

    /// Raw UTF-16 bounds of one line before block classification; shared with `MarkdownEditing`.
    struct RawLine: Sendable {
        let range: NSRange
        let fullRange: NSRange
    }

    enum CodeUnit {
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
        static let upperH: UInt16 = 0x48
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

    enum Token {
        static let maxHeadingLevel = 3
        static let minFenceBackticks = 3
        static let indentWidth = 2
        static let tabIndentWidth = 2
        static let indentUnit = "  "
        static let uncheckedPrefix = "- [ ] "
        static let uncheckedMark = " "
        static let checkedMark = "x"
        static let orderedSeparator = ". "
        static let spaceString = " "
        static let newlineString = "\n"
        static let taskMarkerLength = 6
        static let taskBracketOpenOffset = 2
        static let taskCheckOffset = 3
        static let taskBracketCloseOffset = 4
        static let taskTrailingSpaceOffset = 5
        static let singleMarkerLength = 1
        static let doubleMarkerLength = 2
        static let allowedSchemes: Set<String> = ["http", "https"]
        static let httpPrefix: [UInt16] = [
            CodeUnit.lowerH, CodeUnit.lowerT, CodeUnit.lowerT, CodeUnit.lowerP,
            CodeUnit.colon, CodeUnit.slash, CodeUnit.slash,
        ]
        static let httpsPrefix: [UInt16] = [
            CodeUnit.lowerH, CodeUnit.lowerT, CodeUnit.lowerT, CodeUnit.lowerP,
            CodeUnit.lowerS, CodeUnit.colon, CodeUnit.slash, CodeUnit.slash,
        ]
    }

    // MARK: - Public Parsing API

    /// Parses pre-copied UTF-16 code units into line-level block kinds and optional inline spans
    /// with exact UTF-16 `NSRange`s so callers that also inspect counts copy only once.
    static func parse(units: [UInt16], includeInline: Bool = true) -> [LineInfo] {
        let rawLines = splitLines(units)
        var result: [LineInfo] = []
        result.reserveCapacity(rawLines.count)
        var activeFenceLength: Int?

        for raw in rawLines {
            if let openLength = activeFenceLength {
                if let closing = parseClosingFence(units, range: raw.range, minBackticks: openLength) {
                    activeFenceLength = nil
                    result.append(LineInfo(range: raw.range, fullRange: raw.fullRange, kind: .codeFence(closing), inlineSpans: []))
                } else {
                    result.append(LineInfo(range: raw.range, fullRange: raw.fullRange, kind: .codeBlockLine, inlineSpans: []))
                }
                continue
            }

            if let opening = parseOpeningFence(units, range: raw.range) {
                activeFenceLength = opening.backtickCount
                result.append(LineInfo(range: raw.range, fullRange: raw.fullRange, kind: .codeFence(opening), inlineSpans: []))
                continue
            }

            let kind = classifyLine(units, range: raw.range)
            let spans: [InlineSpan]
            if includeInline {
                let inlineRange = inlineBodyRange(for: kind, lineRange: raw.range)
                spans = scanInlineSpans(units, in: inlineRange)
            } else {
                spans = []
            }
            result.append(LineInfo(range: raw.range, fullRange: raw.fullRange, kind: kind, inlineSpans: spans))
        }
        return result
    }

    /// Validates that `url` uses an explicit `http` or `https` scheme with a non-empty host.
    static func safeHTTPURL(_ url: URL) -> URL? {
        guard let scheme = url.scheme?.lowercased(),
              Token.allowedSchemes.contains(scheme),
              let host = url.host,
              !host.isEmpty
        else { return nil }
        return url
    }

    /// Parses and validates a raw link target against the strict `http`/`https` host allowlist.
    static func safeHTTPURL(from raw: String) -> URL? {
        URL(string: raw).flatMap(safeHTTPURL)
    }

    /// Returns the parsed line index containing a UTF-16 offset in O(log L), clamped to document bounds.
    static func lineIndex(in lines: [LineInfo], forUTF16Location location: Int) -> Int {
        firstLineIndex(count: lines.count, location: location) { NSMaxRange(lines[$0].range) }
    }

    /// Returns the inclusive range of parsed line indices touched by a UTF-16 selection.
    static func lineRange(in lines: [LineInfo], forUTF16Selection selection: NSRange) -> ClosedRange<Int> {
        let start = lineIndex(in: lines, forUTF16Location: selection.location)
        guard selection.length > 0 else { return start ... start }
        let endLocation = max(selection.location, NSMaxRange(selection) - 1)
        let end = lineIndex(in: lines, forUTF16Location: endLocation)
        return start ... max(start, end)
    }

    // MARK: - Line Splitting & Classification

    static func splitLines(_ units: [UInt16]) -> [RawLine] {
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

    static func firstLineIndex(count: Int, location: Int, lineEnd: (Int) -> Int) -> Int {
        guard count > 0 else { return 0 }
        let clamped = max(0, location)
        var low = 0
        var high = count - 1
        while low < high {
            let mid = low + (high - low) / 2
            if clamped <= lineEnd(mid) {
                high = mid
            } else {
                low = mid + 1
            }
        }
        return low
    }

    private static func leadingBacktickRun(_ units: [UInt16], range: NSRange) -> (count: Int, afterBackticks: Int) {
        let end = NSMaxRange(range)
        let firstNonSpace = skipIndentation(units, from: range.location, limit: end)
        var cursor = firstNonSpace
        while cursor < end, units[cursor] == CodeUnit.backtick {
            cursor += 1
        }
        return (count: cursor - firstNonSpace, afterBackticks: cursor)
    }

    private static func parseOpeningFence(_ units: [UInt16], range: NSRange) -> CodeFence? {
        let run = leadingBacktickRun(units, range: range)
        guard run.count >= Token.minFenceBackticks else { return nil }
        // Per CommonMark, a backtick fence's info string cannot contain backticks (keeps ```code``` inline).
        let end = NSMaxRange(range)
        var cursor = run.afterBackticks
        while cursor < end {
            if units[cursor] == CodeUnit.backtick {
                return nil
            }
            cursor += 1
        }
        let infoStart = skipIndentation(units, from: run.afterBackticks, limit: end)
        var infoEnd = end
        while infoEnd > infoStart, isHorizontalSpace(units[infoEnd - 1]) {
            infoEnd -= 1
        }
        return .opening(
            backtickCount: run.count,
            languageRange: NSRange(location: infoStart, length: max(0, infoEnd - infoStart))
        )
    }

    private static func parseClosingFence(_ units: [UInt16], range: NSRange, minBackticks: Int) -> CodeFence? {
        let run = leadingBacktickRun(units, range: range)
        guard run.count >= minBackticks else { return nil }
        let end = NSMaxRange(range)
        var cursor = run.afterBackticks
        while cursor < end {
            guard isHorizontalSpace(units[cursor]) else { return nil }
            cursor += 1
        }
        return .closing(backtickCount: run.count)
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
        return .heading(level: level, markerRange: NSRange(location: start, length: level + Token.singleMarkerLength))
    }

    private static func parseBlockquote(_ units: [UInt16], start: Int, end: Int) -> LineKind? {
        guard units[start] == CodeUnit.greaterThan else { return nil }
        let hasSpace = start + Token.singleMarkerLength < end && units[start + Token.singleMarkerLength] == CodeUnit.space
        let length = hasSpace ? Token.doubleMarkerLength : Token.singleMarkerLength
        return .blockquote(markerRange: NSRange(location: start, length: length))
    }

    private static func parseTask(_ units: [UInt16], indentRange: NSRange, start: Int, end: Int) -> LineKind? {
        guard start + Token.taskMarkerLength <= end else { return nil }
        let bullet = units[start]
        guard bullet == CodeUnit.dash || bullet == CodeUnit.asterisk,
              units[start + Token.singleMarkerLength] == CodeUnit.space,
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
        let checkboxRange = NSRange(location: start + Token.taskCheckOffset, length: Token.singleMarkerLength)
        let bodyStart = start + Token.taskMarkerLength
        let bodyRange = NSRange(location: bodyStart, length: end - bodyStart)
        return .task(TaskLine(
            indentRange: indentRange,
            markerRange: markerRange,
            checkboxRange: checkboxRange,
            checked: checked,
            bodyRange: bodyRange
        ))
    }

    private static func parseBullet(_ units: [UInt16], indentRange: NSRange, start: Int, end: Int) -> LineKind? {
        guard start + Token.doubleMarkerLength <= end,
              units[start + Token.singleMarkerLength] == CodeUnit.space
        else { return nil }
        let marker: BulletMarker
        switch units[start] {
        case CodeUnit.dash: marker = .dash
        case CodeUnit.asterisk: marker = .asterisk
        case CodeUnit.plus: marker = .plus
        default: return nil
        }
        return .bullet(indentRange: indentRange, markerRange: NSRange(location: start, length: Token.doubleMarkerLength), marker: marker)
    }

    private static func parseOrdered(_ units: [UInt16], indentRange: NSRange, start: Int, end: Int) -> LineKind? {
        var cursor = start
        while cursor < end, isASCIIDigit(units[cursor]) {
            cursor += 1
        }
        guard cursor > start, cursor + Token.doubleMarkerLength <= end,
              units[cursor] == CodeUnit.dot,
              units[cursor + Token.singleMarkerLength] == CodeUnit.space
        else { return nil }
        let digits = String(decoding: units[start ..< cursor], as: UTF16.self)
        let number = Int(digits) ?? 1
        return .ordered(
            indentRange: indentRange,
            markerRange: NSRange(location: start, length: (cursor + Token.doubleMarkerLength) - start),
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
        case let .task(task):
            return task.bodyRange
        case let .bullet(_, markerRange, _), let .ordered(_, markerRange, _):
            let start = NSMaxRange(markerRange)
            return NSRange(location: start, length: max(0, lineEnd - start))
        case .codeFence, .codeBlockLine:
            return NSRange(location: lineRange.location, length: 0)
        }
    }

    // MARK: - Linear Inline Scanner

    private struct ScanWindow {
        let start: Int
        let end: Int
    }

    private struct DelimiterRule {
        let unit: UInt16
        let kind: InlineKind
        let width: Int
        let wordBoundary: Bool
        let exhaustedBit: UInt8

        static let boldAsterisk = DelimiterRule(unit: CodeUnit.asterisk, kind: .bold, width: Token.doubleMarkerLength, wordBoundary: false, exhaustedBit: 1 << 0)
        static let italicAsterisk = DelimiterRule(unit: CodeUnit.asterisk, kind: .italic, width: Token.singleMarkerLength, wordBoundary: false, exhaustedBit: 1 << 1)
        static let boldUnderscore = DelimiterRule(unit: CodeUnit.underscore, kind: .bold, width: Token.doubleMarkerLength, wordBoundary: true, exhaustedBit: 1 << 2)
        static let italicUnderscore = DelimiterRule(unit: CodeUnit.underscore, kind: .italic, width: Token.singleMarkerLength, wordBoundary: true, exhaustedBit: 1 << 3)
        static let strikethrough = DelimiterRule(unit: CodeUnit.tilde, kind: .strikethrough, width: Token.doubleMarkerLength, wordBoundary: false, exhaustedBit: 1 << 4)
    }

    /// Per-line exhaustion flags and lazy paren table keeping all inline scanners strictly O(N).
    private struct InlineScanState {
        var exhaustedDelimiters: UInt8 = 0
        var matchingCloseParen: [Int: Int]?
        var bareURLRejectedUntil = 0
    }

    private static func scanInlineSpans(_ units: [UInt16], in range: NSRange) -> [InlineSpan] {
        let start = range.location
        let end = NSMaxRange(range)
        guard start < end else { return [] }

        let window = ScanWindow(start: start, end: end)
        var state = InlineScanState()
        var spans: [InlineSpan] = []
        var index = start
        while index < end {
            if let span = scanSpanAt(units, index: index, window: window, state: &state) {
                spans.append(span)
                index = NSMaxRange(span.fullRange)
            } else {
                index += 1
            }
        }
        return spans
    }

    private static func scanSpanAt(
        _ units: [UInt16],
        index: Int,
        window: ScanWindow,
        state: inout InlineScanState
    ) -> InlineSpan? {
        switch units[index] {
        case CodeUnit.backtick:
            scanInlineCode(units, index: index, end: window.end)
        case CodeUnit.openBracket:
            scanMarkdownLink(units, index: index, window: window, state: &state)
        case CodeUnit.asterisk:
            scanDelimited(units, index: index, window: window, rule: .boldAsterisk, state: &state)
                ?? scanDelimited(units, index: index, window: window, rule: .italicAsterisk, state: &state)
        case CodeUnit.underscore:
            scanDelimited(units, index: index, window: window, rule: .boldUnderscore, state: &state)
                ?? scanDelimited(units, index: index, window: window, rule: .italicUnderscore, state: &state)
        case CodeUnit.tilde:
            scanDelimited(units, index: index, window: window, rule: .strikethrough, state: &state)
        case CodeUnit.lowerH, CodeUnit.upperH:
            scanBareURL(units, index: index, window: window, state: &state)
        default:
            nil
        }
    }

    private static func scanInlineCode(_ units: [UInt16], index: Int, end: Int) -> InlineSpan? {
        var cursor = index + Token.singleMarkerLength
        while cursor < end, units[cursor] != CodeUnit.backtick {
            cursor += 1
        }
        guard cursor < end, cursor > index + Token.singleMarkerLength else { return nil }
        return InlineSpan(
            kind: .inlineCode,
            fullRange: NSRange(location: index, length: cursor - index + Token.singleMarkerLength),
            contentRange: NSRange(location: index + Token.singleMarkerLength, length: cursor - index - Token.singleMarkerLength),
            syntaxRanges: [
                NSRange(location: index, length: Token.singleMarkerLength),
                NSRange(location: cursor, length: Token.singleMarkerLength),
            ]
        )
    }

    private static func scanMarkdownLink(
        _ units: [UInt16],
        index: Int,
        window: ScanWindow,
        state: inout InlineScanState
    ) -> InlineSpan? {
        let end = window.end
        var labelEnd = index + Token.singleMarkerLength
        while labelEnd < end, units[labelEnd] != CodeUnit.closeBracket {
            if units[labelEnd] == CodeUnit.openBracket {
                return nil
            }
            labelEnd += 1
        }
        guard labelEnd > index + Token.singleMarkerLength,
              labelEnd + Token.doubleMarkerLength < end,
              units[labelEnd + Token.singleMarkerLength] == CodeUnit.openParen
        else { return nil }

        let openParenIndex = labelEnd + Token.singleMarkerLength
        let urlStart = openParenIndex + Token.singleMarkerLength
        guard let urlEnd = scanBalancedURL(units, openParenIndex: openParenIndex, window: window, state: &state),
              urlEnd > urlStart
        else { return nil }
        let rawURL = String(decoding: units[urlStart ..< urlEnd], as: UTF16.self)
        let safeURL = safeHTTPURL(from: rawURL)
        let fullRange = NSRange(location: index, length: (urlEnd + Token.singleMarkerLength) - index)
        let contentRange = NSRange(location: index + Token.singleMarkerLength, length: labelEnd - (index + Token.singleMarkerLength))
        // Keep unsafe link syntax visible so non-http(s) targets cannot be visually disguised.
        let syntaxRanges = safeURL == nil ? [] : [
            NSRange(location: index, length: Token.singleMarkerLength),
            NSRange(location: labelEnd, length: (urlEnd + Token.singleMarkerLength) - labelEnd),
        ]
        return InlineSpan(kind: .link(url: safeURL), fullRange: fullRange, contentRange: contentRange, syntaxRanges: syntaxRanges)
    }

    /// Resolves the matching `)` for a Markdown link URL in O(1) using one lazy per-line stack pass.
    private static func scanBalancedURL(
        _ units: [UInt16],
        openParenIndex: Int,
        window: ScanWindow,
        state: inout InlineScanState
    ) -> Int? {
        if state.matchingCloseParen == nil {
            var pairs: [Int: Int] = [:]
            var stack: [Int] = []
            for offset in window.start ..< window.end {
                let unit = units[offset]
                if isHorizontalSpace(unit) {
                    stack.removeAll(keepingCapacity: true)
                } else if unit == CodeUnit.openParen {
                    stack.append(offset)
                } else if unit == CodeUnit.closeParen, let open = stack.popLast() {
                    pairs[open] = offset
                }
            }
            state.matchingCloseParen = pairs
        }
        return state.matchingCloseParen?[openParenIndex]
    }

    private static func scanDelimited(
        _ units: [UInt16],
        index: Int,
        window: ScanWindow,
        rule: DelimiterRule,
        state: inout InlineScanState
    ) -> InlineSpan? {
        guard (state.exhaustedDelimiters & rule.exhaustedBit) == 0 else { return nil }
        let width = rule.width
        guard hasDelimiterRun(units, at: index, width: width, unit: rule.unit, limit: window.end),
              index + width * 2 < window.end,
              !isHorizontalSpace(units[index + width])
        else { return nil }
        if width == Token.singleMarkerLength, units[index + Token.singleMarkerLength] == rule.unit {
            return nil
        }
        if rule.wordBoundary, index > window.start, isWordUnit(units[index - 1]) {
            return nil
        }

        let openEnd = index + width
        var cursor = openEnd
        while cursor + width <= window.end {
            if isClosingDelimiter(units, at: cursor, openEnd: openEnd, window: window, rule: rule) {
                return InlineSpan(
                    kind: rule.kind,
                    fullRange: NSRange(location: index, length: (cursor + width) - index),
                    contentRange: NSRange(location: openEnd, length: cursor - openEnd),
                    syntaxRanges: [
                        NSRange(location: index, length: width),
                        NSRange(location: cursor, length: width),
                    ]
                )
            }
            cursor += 1
        }
        // No valid closer exists anywhere in the suffix of this line, so later openers for the same rule cannot close either.
        state.exhaustedDelimiters |= rule.exhaustedBit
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
        if rule.width == Token.singleMarkerLength, cursor + Token.singleMarkerLength < window.end, units[cursor + Token.singleMarkerLength] == rule.unit {
            return false
        }
        if rule.wordBoundary, cursor + rule.width < window.end, isWordUnit(units[cursor + rule.width]) {
            return false
        }
        return true
    }

    private static func scanBareURL(
        _ units: [UInt16],
        index: Int,
        window: ScanWindow,
        state: inout InlineScanState
    ) -> InlineSpan? {
        guard index >= state.bareURLRejectedUntil,
              let prefixLen = bareURLPrefixLength(units, index: index, window: window)
        else { return nil }

        let rawEnd = scanBareURLRawEnd(units, from: index + prefixLen, limit: window.end)
        var cursor = rawEnd
        while cursor > index + prefixLen, isTrailingURLPunctuation(units[cursor - 1]) {
            cursor -= 1
        }
        guard cursor > index + prefixLen else {
            state.bareURLRejectedUntil = max(state.bareURLRejectedUntil, rawEnd)
            return nil
        }
        let raw = String(decoding: units[index ..< cursor], as: UTF16.self)
        guard let url = safeHTTPURL(from: raw) else {
            state.bareURLRejectedUntil = max(state.bareURLRejectedUntil, rawEnd)
            return nil
        }
        let range = NSRange(location: index, length: cursor - index)
        return InlineSpan(kind: .link(url: url), fullRange: range, contentRange: range, syntaxRanges: [])
    }

    private static func scanBareURLRawEnd(_ units: [UInt16], from start: Int, limit: Int) -> Int {
        var cursor = start
        var openParens = 0
        var inBracketHost = cursor < limit && units[cursor] == CodeUnit.openBracket
        while cursor < limit {
            let unit = units[cursor]
            if unit == CodeUnit.closeBracket, inBracketHost {
                inBracketHost = false
            } else if isBareURLStopUnit(unit) {
                break
            } else if unit == CodeUnit.openParen {
                openParens += 1
            } else if unit == CodeUnit.closeParen {
                if openParens == 0 {
                    break
                }
                openParens -= 1
            }
            cursor += 1
        }
        return cursor
    }

    private static func bareURLPrefixLength(_ units: [UInt16], index: Int, window: ScanWindow) -> Int? {
        if index > window.start {
            let previous = units[index - 1]
            guard isHorizontalSpace(previous) || previous == CodeUnit.openParen || previous == CodeUnit.lessThan else {
                return nil
            }
        }
        if matchesCaseInsensitiveASCII(units, at: index, limit: window.end, pattern: Token.httpsPrefix) {
            return Token.httpsPrefix.count
        }
        if matchesCaseInsensitiveASCII(units, at: index, limit: window.end, pattern: Token.httpPrefix) {
            return Token.httpPrefix.count
        }
        return nil
    }

    private static func isTrailingURLPunctuation(_ unit: UInt16) -> Bool {
        switch unit {
        case CodeUnit.dot, CodeUnit.comma, CodeUnit.semicolon,
             CodeUnit.colon, CodeUnit.exclamation, CodeUnit.question:
            true
        default:
            false
        }
    }

    private static func isBareURLStopUnit(_ unit: UInt16) -> Bool {
        switch unit {
        case CodeUnit.space, CodeUnit.tab, CodeUnit.newline, CodeUnit.carriageReturn,
             CodeUnit.lessThan, CodeUnit.greaterThan, CodeUnit.doubleQuote,
             CodeUnit.singleQuote, CodeUnit.closeBracket:
            true
        default:
            false
        }
    }

    // MARK: - Shared UTF-16 Utilities

    static func skipIndentation(_ units: [UInt16], from start: Int, limit: Int) -> Int {
        var cursor = start
        while cursor < limit, isHorizontalSpace(units[cursor]) {
            cursor += 1
        }
        return cursor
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

    static func isHorizontalSpace(_ unit: UInt16) -> Bool {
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
