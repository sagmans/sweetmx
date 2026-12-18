// Core UTF-16 Markdown AST types, constants, link security allowlist, and shared code-unit utilities.
//
// Operates strictly on UTF-16 code units so every returned `NSRange` maps 1:1 to `NSTextStorage`
// without grapheme-cluster drift on emoji, surrogate pairs, or Turkish characters. Block parsing
// lives in `MarkdownBlockParser.swift`, inline scanning in `MarkdownInlineScanner.swift`, editing
// transforms in `MarkdownEditing.swift`, and task-subtree clearing in `MarkdownTaskTree.swift`.

import Foundation

extension NSRange {
    /// Clamps a UTF-16 range cleanly into `0 ... length` so `NSTextStorage` and buffer slices never trap.
    nonisolated func clamped(toUTF16Length length: Int) -> NSRange {
        let safeLength = max(0, length)
        let start = min(max(0, location), safeLength)
        let clampedLen = min(max(0, self.length), safeLength - start)
        return NSRange(location: start, length: clampedLen)
    }
}

/// Pure live-Markdown syntax analyzer and text-transform namespace for Quick Scratchpad.
nonisolated enum MarkdownSyntax {
    /// Parsed UTF-16 ranges and completion status for one Markdown task line (`- [ ] ` / `- [x] `).
    struct TaskLine: Sendable {
        /// Leading horizontal whitespace preceding the task marker.
        let indentRange: NSRange
        /// Full task prefix including its trailing space (`- [ ] `), replaced as a slot by the vector checkbox.
        let markerRange: NSRange
        /// Single-code-unit cell holding ` `, `x`, or `X` so toggling mutates only one UTF-16 unit.
        let checkboxRange: NSRange
        /// Current completion state parsed from `checkboxRange`.
        let checked: Bool
        /// Task text after `markerRange`, excluding any trailing line ending.
        let bodyRange: NSRange
    }

    /// Unordered bullet markers supported by Scratchpad (`+` is bullet-only; tasks accept `-` and `*`).
    enum BulletMarker: Hashable, Sendable {
        /// Leading `- ` bullet marker.
        case dash
        /// Leading `* ` bullet marker.
        case asterisk
        /// Leading `+ ` bullet marker.
        case plus
    }

    /// Role and metadata for a fenced code delimiter line (` ```swift ` or closing ` ``` `).
    enum CodeFence: Equatable, Sendable {
        /// Opening fence carrying its run length and trimmed info-string range (empty when untagged).
        case opening(backtickCount: Int, languageRange: NSRange)
        /// Closing fence whose backtick run matched or exceeded the active opening fence.
        case closing(backtickCount: Int)

        /// Distinguishes opening fences from closing fences when deciding card headers and neighbors.
        var isOpening: Bool {
            if case .opening = self {
                return true
            }
            return false
        }

        /// Backtick run length tracked for CommonMark nested-fence matching and diff parity.
        var backtickCount: Int {
            switch self {
            case let .opening(count, _), let .closing(count): count
            }
        }
    }

    /// Classification of a single document line, carrying UTF-16 ranges for its syntax markers.
    enum LineKind: Sendable {
        /// Plain text line without a recognized block prefix.
        case paragraph
        /// ATX heading capped at `Token.maxHeadingLevel`; `markerRange` includes the separating space.
        case heading(level: Int, markerRange: NSRange)
        /// Checkbox list item (`- [ ] ` / `* [x] `).
        case task(TaskLine)
        /// Unordered list item; `markerRange` includes the trailing space for hanging-indent measurement.
        case bullet(indentRange: NSRange, markerRange: NSRange, marker: BulletMarker)
        /// Numbered list item; `markerRange` covers digits plus `. ` for continuation and indent sizing.
        case ordered(indentRange: NSRange, markerRange: NSRange, number: Int)
        /// Quote line at column 0; `markerRange` includes the trailing space when present (`> ` vs `>`).
        case blockquote(markerRange: NSRange)
        /// Opening or closing backtick fence line.
        case codeFence(CodeFence)
        /// Raw body line inside an active fenced code block (never parsed for inline syntax).
        case codeBlockLine

        /// Enables fast blockquote-bar checks without pattern matching at call sites.
        var isBlockquote: Bool {
            if case .blockquote = self {
                return true
            }
            return false
        }
    }

    /// Inline formatting constructs recognized outside fenced code blocks and inline code.
    enum InlineKind: Equatable, Sendable {
        /// Double-delimiter strong emphasis (`**...**` or `__...__`).
        case bold
        /// Single-delimiter emphasis (`*...*` or `_..._`).
        case italic
        /// Double-tilde strikethrough (`~~...~~`).
        case strikethrough
        /// Backtick-delimited inline code span styled inside a rounded pill.
        case inlineCode
        /// Markdown or bare URL link; `url` is `nil` when rejected by `safeHTTPURL` so it stays unlinked.
        case link(url: URL?)
    }

    /// One inline formatted span inside a parsed line, separating display content from syntax delimiters.
    struct InlineSpan: Sendable {
        /// Inline construct governing attribute styling.
        let kind: InlineKind
        /// Complete UTF-16 span including delimiters so scanning advances past it without nesting.
        let fullRange: NSRange
        /// Visible display text range excluding delimiters (equals `fullRange` for bare URLs).
        let contentRange: NSRange
        /// Delimiter ranges hidden on inactive lines; empty for bare URLs and rejected unsafe links.
        let syntaxRanges: [NSRange]
    }

    /// Parsed metadata for one document line in UTF-16 coordinates.
    struct LineInfo: Sendable {
        /// Line range excluding its trailing line ending (`\n` or `\r\n`).
        let range: NSRange
        /// Line range including its trailing line ending, if present.
        let fullRange: NSRange
        /// Block-level classification driving paragraph style and overlay geometry.
        let kind: LineKind
        /// Non-overlapping inline spans; empty on code lines or when `includeInline` is `false`.
        let inlineSpans: [InlineSpan]
    }

    /// Raw UTF-16 bounds of one line before block classification; shared across parser and editing transforms.
    struct RawLine: Sendable {
        /// Line content range excluding `\r`/`\n`.
        let range: NSRange
        /// Line range including its trailing line ending, if present.
        let fullRange: NSRange
    }

    /// Named ASCII UTF-16 code units keeping block, inline, and editing scanners free of magic scalars.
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
        /// Bit toggling ASCII upper/lowercase without locale rules (avoids Turkish `I`/`i` drift).
        static let asciiCaseBit: UInt16 = 0x20
    }

    /// Structural Markdown tokens, marker lengths, and strict URL scheme allowlist constants.
    enum Token {
        /// Limits styled headings to `#`–`###` so deeper hashes stay literal body text.
        static let maxHeadingLevel = 3
        static let minFenceBackticks = 3
        /// Spaces inserted or removed per `Tab` / `Shift+Tab` editing step.
        static let indentWidth = 2
        /// Visual column modulus for tabs, kept aligned with TextKit's `defaultTabInterval`.
        static let tabIndentWidth = 2
        static let indentUnit = "  "
        static let uncheckedPrefix = "- [ ] "
        static let uncheckedMark = " "
        static let checkedMark = "x"
        static let orderedSeparator = ". "
        static let spaceString = " "
        static let newlineString = "\n"
        /// UTF-16 length and character offsets matching `"- [ ] "` / `"- [x] "`.
        static let taskMarkerLength = 6
        static let taskBracketOpenOffset = 2
        static let taskCheckOffset = 3
        static let taskBracketCloseOffset = 4
        static let taskTrailingSpaceOffset = 5
        static let singleMarkerLength = 1
        static let doubleMarkerLength = 2
        /// Allowlist blocking executable, local-file, and non-network schemes (`javascript:`, `file:`, `data:`).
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

    // MARK: - Link Validation & Line Indexing

    /// Validates that `url` uses an explicit `http` or `https` scheme with a non-empty host,
    /// rejecting scheme-relative, empty-host, local-file, and executable URLs.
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
        lineRange(count: lines.count, selection: selection) { NSMaxRange(lines[$0].range) }
    }

    /// Returns the inclusive range of sorted line indices touched by `selection`.
    ///
    /// Subtracts one from non-empty selection ends so selecting a full line through its trailing
    /// newline stays on that line instead of spilling onto the next one.
    static func lineRange(count: Int, selection: NSRange, lineEnd: (Int) -> Int) -> ClosedRange<Int> {
        let start = firstLineIndex(count: count, location: selection.location, lineEnd: lineEnd)
        guard selection.length > 0 else { return start ... start }
        let endLocation = max(selection.location, NSMaxRange(selection) - 1)
        let end = firstLineIndex(count: count, location: endLocation, lineEnd: lineEnd)
        return start ... max(start, end)
    }

    /// Splits a UTF-16 buffer into line spans tracking both content-only and newline-inclusive bounds.
    ///
    /// Always appends a trailing line span so empty input and trailing newlines match TextKit's
    /// live final insertion line.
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

    /// Binary-searches sorted line endpoints for the first line whose end covers `location`.
    ///
    /// - Returns: `0` when `count` is zero or `location` is negative, or `count - 1` past the last line.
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

    // MARK: - Shared UTF-16 Utilities

    /// Advances past leading spaces and tabs without crossing `limit`.
    static func skipIndentation(_ units: [UInt16], from start: Int, limit: Int) -> Int {
        var cursor = start
        while cursor < limit, isHorizontalSpace(units[cursor]) {
            cursor += 1
        }
        return cursor
    }

    /// True for ASCII space or horizontal tab characters.
    static func isHorizontalSpace(_ unit: UInt16) -> Bool {
        unit == CodeUnit.space || unit == CodeUnit.tab
    }

    /// True for ASCII digits `'0' ... '9'`.
    static func isASCIIDigit(_ unit: UInt16) -> Bool {
        unit >= CodeUnit.digitZero && unit <= CodeUnit.digitNine
    }

    /// True for ASCII alphanumeric code units that block intraword underscore delimiters.
    static func isWordUnit(_ unit: UInt16) -> Bool {
        isASCIIDigit(unit)
            || (unit >= CodeUnit.upperA && unit <= CodeUnit.upperZ)
            || (unit >= CodeUnit.lowerA && unit <= CodeUnit.lowerZ)
    }

    /// Counts visual leading indentation columns in `text`, snapping each tab to the next
    /// `Token.tabIndentWidth` column so hanging indents match TextKit's `defaultTabInterval`.
    static func visualIndentWidth(in text: NSString, range: NSRange) -> Int {
        let clamped = range.clamped(toUTF16Length: text.length)
        return visualIndentWidth(start: clamped.location, end: NSMaxRange(clamped)) { text.character(at: $0) }
    }

    /// Counts visual leading indentation columns in a pre-copied UTF-16 buffer for task hierarchy rules.
    static func visualIndent(_ units: [UInt16], range: NSRange) -> Int {
        visualIndentWidth(start: range.location, end: NSMaxRange(range)) { units[$0] }
    }

    private static func visualIndentWidth(start: Int, end: Int, unitAt: (Int) -> UInt16) -> Int {
        var cursor = start
        var width = 0
        while cursor < end {
            switch unitAt(cursor) {
            case CodeUnit.space:
                width += 1
            case CodeUnit.tab:
                width += Token.tabIndentWidth - (width % Token.tabIndentWidth)
            default:
                return width
            }
            cursor += 1
        }
        return width
    }

    /// True when `range` contains only spaces and tabs (or is empty).
    static func isBlank(_ units: [UInt16], range: NSRange) -> Bool {
        skipIndentation(units, from: range.location, limit: NSMaxRange(range)) == NSMaxRange(range)
    }

    /// Decodes a validated UTF-16 subrange into a `String`, returning empty for reversed/empty ranges.
    static func sliceString(_ units: [UInt16], range: NSRange) -> String {
        let start = range.location
        let end = NSMaxRange(range)
        guard start < end else { return "" }
        return String(decoding: units[start ..< end], as: UTF16.self)
    }

    /// Checks exact UTF-16 pattern equality at `offset` without allocating intermediate slices.
    static func matches(_ units: [UInt16], at offset: Int, pattern: [UInt16]) -> Bool {
        guard offset >= 0, offset + pattern.count <= units.count else { return false }
        for index in pattern.indices where units[offset + index] != pattern[index] {
            return false
        }
        return true
    }
}
