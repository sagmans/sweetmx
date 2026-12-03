// Pure UTF-16 Markdown editing transforms and task-summary helpers for Quick Scratchpad.
//
// Extends `MarkdownSyntax` with checkbox toggling, smart list continuation, multi-line
// indentation, inline wrapper toggling, and indentation-safe completed-task clearing. Separated
// from the parser so editing transforms stay modular while sharing UTF-16 token constants.

import Foundation

extension MarkdownSyntax {
    // MARK: - Public Editing Transforms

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

    // MARK: - Editing UTF-16 Utilities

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
}
