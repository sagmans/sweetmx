// Strictly linear O(N) inline Markdown and bare-URL scanner for Quick Scratchpad.
//
// Tracks per-line delimiter exhaustion bits, a lazy balanced-parenthesis lookup table, and a
// rejected bare-URL cursor so adversarial or unclosed inline markers can never trigger quadratic
// rescanning. Enforces `MarkdownSyntax.safeHTTPURL` so non-`http(s)` targets stay unlinked and visible.

import Foundation

nonisolated extension MarkdownSyntax {
    /// Bounded UTF-16 slice scanned for inline Markdown constructs within a single line body.
    private struct ScanWindow {
        let start: Int
        let end: Int
    }

    /// Matching configuration and exhaustion bit for one symmetric inline delimiter pair.
    private struct DelimiterRule {
        let unit: UInt16
        let kind: InlineKind
        let width: Int
        /// Enabled only for `_` so identifiers like `foo_bar_baz` never trigger italic emphasis.
        let wordBoundary: Bool
        /// Unique bit in `InlineScanState.exhaustedDelimiters` marking rules with no valid closer left.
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
        /// Lazily built once per line when a Markdown link candidate appears.
        var matchingCloseParen: [Int: Int]?
        /// Upper bound of the last rejected bare URL run, preventing quadratic rescanning on `http://http://...`.
        var bareURLRejectedUntil = 0
    }

    /// Scans one line body's UTF-16 range for emphasis, inline code, strikethrough, and safe links.
    ///
    /// Produces a flat non-overlapping span list (matched spans consume their full range without
    /// recursively scanning inside).
    static func scanInlineSpans(_ units: [UInt16], in range: NSRange) -> [InlineSpan] {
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

    /// Dispatches candidate inline constructs in precedence order (double delimiters before single).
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

    /// Matches single-backtick inline code; adjacent backticks reject in O(1) so empty pairs stay literal.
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

    /// Matches `[label](url)` links, aborting on nested `[` to stay linear and keeping unsafe link syntax visible.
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
                // Reset on horizontal space so an unclosed prose `(` cannot steal a later link's closing `)`.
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

    /// Matches a symmetric emphasis or strikethrough pair, setting its exhaustion bit only after a
    /// full suffix search finds no valid closer (early opener rejections leave the rule active).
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
        // Single-width rules skip doubled runs so `**` / `__` never falsely open italic spans.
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

    /// Checks exact delimiter-run membership within `limit` without advancing scanner state.
    private static func hasDelimiterRun(_ units: [UInt16], at offset: Int, width: Int, unit: UInt16, limit: Int) -> Bool {
        guard offset + width <= limit else { return false }
        for step in 0 ..< width where units[offset + step] != unit {
            return false
        }
        return true
    }

    /// Validates a closing delimiter against interior whitespace, doubled-run ambiguity, and word boundaries.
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

    /// Matches bare `http://` / `https://` URLs while advancing a rejection watermark so malformed
    /// chains like `http://http://...` are never rescanned quadratically.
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

    /// Scans a bare URL body while keeping IPv6 bracketed hosts and balanced parentheses intact.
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

    /// Requires a line-start, space, `(`, or `<` boundary so identifiers like `foohttps://` stay plain text.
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

    /// Sentence punctuation trimmed off bare URL tails before `safeHTTPURL` validation.
    private static func isTrailingURLPunctuation(_ unit: UInt16) -> Bool {
        switch unit {
        case CodeUnit.dot, CodeUnit.comma, CodeUnit.semicolon,
             CodeUnit.colon, CodeUnit.exclamation, CodeUnit.question:
            true
        default:
            false
        }
    }

    /// Delimiters terminating bare URL bodies outside bracketed IPv6 host literals.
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

    /// Compares ASCII scheme prefixes via bit folding so locale rules never alter `http`/`https` matching.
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
}
