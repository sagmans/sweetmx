// Pure UTF-16 Markdown interactive editing transforms for Quick Scratchpad.
//
// Extends `MarkdownSyntax` with minimal-range `TextEdit` patches (checkbox toggling, smart list
// continuation, surrogate-safe multi-line indentation, and inline wrapper toggling). Block-only
// transforms skip inline/URL parsing so typing and shortcuts stay fast near the 512 KiB limit.

import Foundation

nonisolated extension MarkdownSyntax {
    /// Minimal contiguous UTF-16 range patch produced by a pure editing transform.
    ///
    /// Replacing only the modified range (rather than the entire buffer) keeps `NSUndoManager`
    /// snapshots small and avoids unnecessary TextKit layout invalidation on large notes.
    struct TextEdit: Sendable {
        /// Pre-edit UTF-16 range to replace.
        let range: NSRange
        /// New text substituted into `range`.
        let replacement: String
        /// Resulting selection in post-edit UTF-16 coordinates, or `nil` to preserve the caller's selection.
        let selection: NSRange?
        /// Disabled on mouse checkbox clicks so toggling never jumps the user's scroll position.
        let scrollsToSelection: Bool

        init(range: NSRange, replacement: String, selection: NSRange?, scrollsToSelection: Bool = true) {
            self.range = range
            self.replacement = replacement
            self.selection = selection
            self.scrollsToSelection = scrollsToSelection
        }
    }

    // MARK: - Public Editing Transforms

    /// Produces a minimal 1-code-unit patch toggling a task checkbox at `lineIndex` without
    /// moving the caret or scrolling the viewport (designed for pointer clicks).
    static func toggleTaskAtLine(in text: String, lineIndex: Int) -> TextEdit? {
        let units = Array(text.utf16)
        let lines = parse(units: units, includeInline: false)
        guard lines.indices.contains(lineIndex),
              case let .task(task) = lines[lineIndex].kind
        else { return nil }
        return TextEdit(
            range: task.checkboxRange,
            replacement: task.checked ? Token.uncheckedMark : Token.checkedMark,
            selection: nil,
            scrollsToSelection: false
        )
    }

    /// Toggles a task checkbox on the caret's line, or converts a bullet/paragraph line into a task.
    ///
    /// Leaves headings, ordered lists, blockquotes, and fenced code untouched so `⌘⏎` never corrupts
    /// structured blocks.
    static func toggleCheckbox(in text: String, atUTF16Location location: Int) -> TextEdit? {
        let units = Array(text.utf16)
        let clamped = min(max(0, location), units.count)
        let lines = parse(units: units, includeInline: false)
        let line = lines[lineIndex(in: lines, forUTF16Location: clamped)]

        switch line.kind {
        case let .task(task):
            return TextEdit(
                range: task.checkboxRange,
                replacement: task.checked ? Token.uncheckedMark : Token.checkedMark,
                selection: NSRange(location: clamped, length: 0)
            )

        case let .bullet(indentRange, markerRange, _):
            let markerEnd = NSMaxRange(markerRange)
            let newMarkerEnd = NSMaxRange(indentRange) + Token.taskMarkerLength
            let nextLocation = clamped >= markerEnd ? clamped + (Token.taskMarkerLength - markerRange.length) : newMarkerEnd
            return TextEdit(
                range: markerRange,
                replacement: Token.uncheckedPrefix,
                selection: NSRange(location: nextLocation, length: 0)
            )

        case .paragraph:
            let indentEnd = skipIndentation(units, from: line.range.location, limit: NSMaxRange(line.range))
            let nextLocation = clamped >= indentEnd ? clamped + Token.taskMarkerLength : indentEnd + Token.taskMarkerLength
            return TextEdit(
                range: NSRange(location: indentEnd, length: 0),
                replacement: Token.uncheckedPrefix,
                selection: NSRange(location: nextLocation, length: 0)
            )

        case .heading, .ordered, .blockquote, .codeFence, .codeBlockLine:
            return nil
        }
    }

    /// Expands a line-leading `[]` plus typed Space into an unchecked Markdown task (`- [ ] `),
    /// preserving leading indentation and any trailing text while staying inactive inside code fences.
    static func expandBracketTaskOnSpace(in text: String, atUTF16Location location: Int) -> TextEdit? {
        let nsText = text as NSString
        guard location >= Token.doubleMarkerLength,
              location <= nsText.length,
              nsText.character(at: location - Token.doubleMarkerLength) == CodeUnit.openBracket,
              nsText.character(at: location - Token.singleMarkerLength) == CodeUnit.closeBracket
        else { return nil }
        let indentEnd = location - Token.doubleMarkerLength
        // Reject mid-line `[] ` in O(indent) without copying or parsing the buffer.
        var cursor = indentEnd
        while cursor > 0 {
            let unit = nsText.character(at: cursor - 1)
            if unit == CodeUnit.newline {
                break
            }
            guard isHorizontalSpace(unit) else { return nil }
            cursor -= 1
        }
        let lines = parse(units: Array(text.utf16), includeInline: false)
        guard case .paragraph = lines[lineIndex(in: lines, forUTF16Location: location)].kind else { return nil }
        return TextEdit(
            range: NSRange(location: indentEnd, length: Token.doubleMarkerLength),
            replacement: Token.uncheckedPrefix,
            selection: NSRange(location: indentEnd + Token.taskMarkerLength, length: 0)
        )
    }

    /// Continues a task, bullet, or ordered list on Return, or clears an empty list prefix cleanly.
    ///
    /// Leaves Return untouched when text is selected or the caret sits inside the marker prefix so
    /// splitting before the item body keeps normal editing semantics.
    static func continueListOnReturn(in text: String, selection: NSRange) -> TextEdit? {
        guard selection.length == 0 else { return nil }
        let units = Array(text.utf16)
        let caret = min(max(0, selection.location), units.count)
        let lines = parse(units: units, includeInline: false)
        let line = lines[lineIndex(in: lines, forUTF16Location: caret)]
        let lineEnd = NSMaxRange(line.range)

        guard let continuation = listContinuation(for: line.kind, units: units, lineEnd: lineEnd),
              caret >= continuation.markerEnd
        else { return nil }

        if continuation.isEmptyBody, caret == lineEnd {
            return TextEdit(
                range: line.range,
                replacement: "",
                selection: NSRange(location: line.range.location, length: 0)
            )
        }

        let insertion = Token.newlineString + continuation.nextPrefix
        return TextEdit(
            range: NSRange(location: caret, length: 0),
            replacement: insertion,
            selection: NSRange(location: caret + insertion.utf16.count, length: 0)
        )
    }

    /// Indents or outdents every line touched by `selection` by two spaces as one minimal range patch.
    ///
    /// Returns `nil` when outdenting removes zero whitespace so callers never record no-op Undo steps.
    static func indentLines(in text: String, selection: NSRange, outdent: Bool) -> TextEdit? {
        let units = Array(text.utf16)
        let clamped = selection.clamped(toUTF16Length: units.count)
        let rawLines = splitLines(units)
        let rangeIndices = lineRange(count: rawLines.count, selection: clamped) { NSMaxRange(rawLines[$0].range) }

        let spanStart = rawLines[rangeIndices.lowerBound].range.location
        let spanEnd = NSMaxRange(rawLines[rangeIndices.upperBound].range)
        var output: [UInt16] = []
        output.reserveCapacity((spanEnd - spanStart) + rangeIndices.count * Token.indentWidth)
        let indentUnits = Array(Token.indentUnit.utf16)
        var cursor = spanStart
        var firstLineDelta = 0
        var lastLineDelta = 0
        var totalDelta = 0

        for index in rangeIndices {
            let lineStart = rawLines[index].range.location
            let lineEnd = NSMaxRange(rawLines[index].range)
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
            lastLineDelta = delta
            totalDelta += delta
        }
        guard totalDelta != 0 else { return nil }
        if cursor < spanEnd {
            output.append(contentsOf: units[cursor ..< spanEnd])
        }

        // Clamp start and end to their post-edit line starts so outdenting never pulls the selection
        // backward onto the preceding line.
        let firstLineStart = rawLines[rangeIndices.lowerBound].range.location
        let newStart = max(firstLineStart, clamped.location + firstLineDelta)
        let newLength: Int
        if clamped.length == 0 {
            newLength = 0
        } else {
            let lastLineNewStart = rawLines[rangeIndices.upperBound].range.location + (totalDelta - lastLineDelta)
            let newEnd = max(lastLineNewStart, NSMaxRange(clamped) + totalDelta)
            newLength = max(0, newEnd - newStart)
        }
        let maxEnd = units.count + totalDelta
        let finalSelection = NSRange(location: newStart, length: newLength).clamped(toUTF16Length: maxEnd)
        return TextEdit(
            range: NSRange(location: spanStart, length: spanEnd - spanStart),
            replacement: String(decoding: output, as: UTF16.self),
            selection: finalSelection
        )
    }

    /// Toggles an inline syntax wrapper (`**`, `*`, `` ` ``, `~~`) around `selection` as one minimal patch.
    ///
    /// Checks outer markers immediately framing `selection` before inner markers inside it so
    /// repeated shortcuts reverse cleanly even when the selection covers only the content.
    static func wrapInline(in text: String, selection: NSRange, marker: String) -> TextEdit {
        let units = Array(text.utf16)
        let markerUnits = Array(marker.utf16)
        let markerLen = markerUnits.count
        let clamped = selection.clamped(toUTF16Length: units.count)
        guard markerLen > 0 else {
            return TextEdit(range: NSRange(location: clamped.location, length: 0), replacement: "", selection: clamped)
        }

        if clamped.length == 0 {
            return TextEdit(
                range: clamped,
                replacement: marker + marker,
                selection: NSRange(location: clamped.location + markerLen, length: 0)
            )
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
            return TextEdit(
                range: outerRange,
                replacement: inner,
                selection: NSRange(location: selStart - markerLen, length: clamped.length)
            )
        }

        if clamped.length >= markerLen * 2,
           matches(units, at: selStart, pattern: markerUnits),
           matches(units, at: selEnd - markerLen, pattern: markerUnits)
        {
            let innerStart = selStart + markerLen
            let innerEnd = selEnd - markerLen
            let inner = String(decoding: units[innerStart ..< innerEnd], as: UTF16.self)
            return TextEdit(
                range: clamped,
                replacement: inner,
                selection: NSRange(location: selStart, length: innerEnd - innerStart)
            )
        }

        let inner = String(decoding: units[selStart ..< selEnd], as: UTF16.self)
        return TextEdit(
            range: clamped,
            replacement: marker + inner + marker,
            selection: NSRange(location: selStart + markerLen, length: clamped.length)
        )
    }

    // MARK: - List & Indentation Helpers

    /// Derived continuation prefix and emptiness check for a list line on Return.
    private struct ListContinuation {
        let markerEnd: Int
        let isEmptyBody: Bool
        let nextPrefix: String
    }

    /// Maps list block kinds to the prefix inserted on Return; caps ordered increments at `Int.max`.
    private static func listContinuation(for kind: LineKind, units: [UInt16], lineEnd: Int) -> ListContinuation? {
        switch kind {
        case let .task(task):
            let indent = sliceString(units, range: task.indentRange)
            return ListContinuation(
                markerEnd: NSMaxRange(task.markerRange),
                isEmptyBody: isBlank(units, range: task.bodyRange),
                nextPrefix: indent + Token.uncheckedPrefix
            )
        case let .bullet(indentRange, markerRange, _):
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
                nextPrefix: "\(indent)\(nextNumber)\(Token.orderedSeparator)"
            )
        case .paragraph, .heading, .blockquote, .codeFence, .codeBlockLine:
            return nil
        }
    }

    /// Removes either a single leading tab or up to `Token.indentWidth` leading spaces per Shift+Tab.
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
}
