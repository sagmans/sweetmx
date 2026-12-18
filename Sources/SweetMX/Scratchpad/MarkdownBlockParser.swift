// Line-level CommonMark block classification and fenced code block parser for Quick Scratchpad.
//
// Walks split UTF-16 lines in one linear pass to track backtick fence parity, classify headings,
// blockquotes, tasks, bullets, and ordered lists, and delegate non-code line bodies to
// `MarkdownInlineScanner`. Pure `Foundation` with zero AppKit or UI dependencies.

import Foundation

nonisolated extension MarkdownSyntax {
    /// Parses pre-copied UTF-16 code units into line-level block kinds and optional inline spans
    /// with exact UTF-16 `NSRange`s so callers that also inspect counts copy only once.
    ///
    /// Pass `includeInline: false` for editing transforms and task summaries to skip emphasis and
    /// URL scanning on documents near the 512 KiB limit.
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

    // MARK: - Fenced Code Delimiters

    /// Measures leading backticks after any horizontal indentation; returns run length and end cursor.
    private static func leadingBacktickRun(_ units: [UInt16], range: NSRange) -> (count: Int, afterBackticks: Int) {
        let end = NSMaxRange(range)
        let firstNonSpace = skipIndentation(units, from: range.location, limit: end)
        var cursor = firstNonSpace
        while cursor < end, units[cursor] == CodeUnit.backtick {
            cursor += 1
        }
        return (count: cursor - firstNonSpace, afterBackticks: cursor)
    }

    /// Recognizes opening backtick fences (allowing arbitrary leading indentation) and trims the info string.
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

    /// Closes an active fence only when at least `minBackticks` appear with no trailing non-space text,
    /// preserving shorter inner fences in nested `4+`-backtick code blocks.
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

    // MARK: - Line Block Classifiers

    /// Classifies one non-code line; headings and blockquotes require column 0, while tasks run
    /// before bullets because `- [ ] ` and `* [ ] ` share bullet prefixes.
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

    /// Parses column-0 ATX headings up to `Token.maxHeadingLevel`, requiring a separating space.
    private static func parseHeading(_ units: [UInt16], start: Int, end: Int) -> LineKind? {
        var cursor = start
        while cursor < end, units[cursor] == CodeUnit.hash, cursor - start < Token.maxHeadingLevel {
            cursor += 1
        }
        let level = cursor - start
        guard level > 0, cursor < end, units[cursor] == CodeUnit.space else { return nil }
        return .heading(level: level, markerRange: NSRange(location: start, length: level + Token.singleMarkerLength))
    }

    /// Parses column-0 blockquotes, consuming the optional single space after `>`.
    private static func parseBlockquote(_ units: [UInt16], start: Int, end: Int) -> LineKind? {
        guard units[start] == CodeUnit.greaterThan else { return nil }
        let hasSpace = start + Token.singleMarkerLength < end && units[start + Token.singleMarkerLength] == CodeUnit.space
        let length = hasSpace ? Token.doubleMarkerLength : Token.singleMarkerLength
        return .blockquote(markerRange: NSRange(location: start, length: length))
    }

    /// Parses `-` or `*` task items (`+` stays a plain bullet) accepting `x`/`X` and requiring a trailing space.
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

    /// Parses `- `, `* `, or `+ ` unordered list prefixes.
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

    /// Parses decimal ordered-list prefixes (`N. `), falling back to `1` if digit runs overflow `Int`.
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

    /// Excludes block prefixes from inline scanning and returns an empty range for code lines so
    /// fenced code stays verbatim.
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
}
