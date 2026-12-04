// Pure UTF-16 Markdown editing transforms and task-summary helpers for Quick Scratchpad.
//
// Extends `MarkdownSyntax` with minimal-range `TextEdit` patches (checkbox toggling, smart list
// continuation, surrogate-safe multi-line indentation, inline wrapper toggling) and
// indentation-safe completed-task clearing. Block-only transforms skip inline/URL parsing so
// typing and shortcuts stay fast even near the 512 KiB limit.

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

extension MarkdownSyntax {
    // MARK: - Public Editing Transforms

    /// Produces a minimal 1-code-unit patch toggling a task checkbox at `lineIndex`.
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
        let rangeIndices = rawLineRange(in: rawLines, forUTF16Selection: clamped)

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

        // Clamp start and end against their own post-edit line starts so outdenting never overshoots into a surrogate pair.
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

    /// Counts completed, total, and safely clearable completed tasks across pre-parsed lines in one O(L) pass.
    static func taskSummary(units: [UInt16], lines: [LineInfo]) -> TaskSummary {
        var clearable = 0
        let counts = scanTaskSubtrees(units: units, lines: lines) { _ in
            clearable += 1
        }
        return TaskSummary(completed: counts.completed, total: counts.total, clearable: clearable)
    }

    /// Counts completed, total, and safely clearable completed tasks across `text`.
    static func taskSummary(in text: String) -> TaskSummary {
        let units = Array(text.utf16)
        let lines = parse(units: units, includeInline: false)
        return taskSummary(units: units, lines: lines)
    }

    /// Deletes clearable completed `- [x]` tasks (and their cleared indented subtrees) while
    /// preserving any checked parent that still owns an unchecked indented `- [ ]` subtask.
    static func clearCompletedTasks(in text: String) -> (text: String, removedCount: Int) {
        let units = Array(text.utf16)
        let lines = parse(units: units, includeInline: false)
        var removalDelta = [Int](repeating: 0, count: lines.count + 1)
        var removedTasks = 0
        scanTaskSubtrees(units: units, lines: lines) { range in
            removalDelta[range.lowerBound] += 1
            removalDelta[range.upperBound] -= 1
            removedTasks += 1
        }
        guard removedTasks > 0 else { return (text, 0) }

        let keptIndices = keptLineIndicesAfterRemoval(units: units, lines: lines, removalDelta: removalDelta)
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

    private struct TaskSubtreeFrame {
        let startIndex: Int
        let indent: Int
        var lastNonBlank: Int
        var hasUnchecked: Bool
    }

    private static func taskCheckedState(_ kind: LineKind) -> Bool? {
        if case let .task(task) = kind {
            return task.checked
        }
        return nil
    }

    private static func popTaskFrame(
        _ stack: inout [TaskSubtreeFrame],
        onClearableRange: (Range<Int>) -> Void
    ) {
        let frame = stack.removeLast()
        if !stack.isEmpty {
            let parentIndex = stack.count - 1
            stack[parentIndex].lastNonBlank = max(stack[parentIndex].lastNonBlank, frame.lastNonBlank)
            if frame.hasUnchecked {
                stack[parentIndex].hasUnchecked = true
            }
        }
        if !frame.hasUnchecked {
            onClearableRange(frame.startIndex ..< (frame.lastNonBlank + 1))
        }
    }

    private static func advanceTaskStack(
        at index: Int,
        indent: Int,
        taskState: Bool?,
        stack: inout [TaskSubtreeFrame],
        onClearableRange: (Range<Int>) -> Void
    ) {
        while let top = stack.last, top.indent >= indent {
            popTaskFrame(&stack, onClearableRange: onClearableRange)
        }
        if !stack.isEmpty {
            let topIndex = stack.count - 1
            stack[topIndex].lastNonBlank = index
            if taskState == false {
                stack[topIndex].hasUnchecked = true
            }
        }
        if taskState == true {
            stack.append(TaskSubtreeFrame(startIndex: index, indent: indent, lastNonBlank: index, hasUnchecked: false))
        }
    }

    /// Visits every clearable checked task's subtree range in a single O(L) monotonic-stack pass
    /// without per-line heap allocations, returning total and completed task counts.
    @discardableResult
    private static func scanTaskSubtrees(
        units: [UInt16],
        lines: [LineInfo],
        onClearableRange: (Range<Int>) -> Void
    ) -> (total: Int, completed: Int) {
        var total = 0
        var completed = 0
        var stack: [TaskSubtreeFrame] = []

        for (index, line) in lines.enumerated() {
            let taskState = taskCheckedState(line.kind)
            if let checked = taskState {
                total += 1
                if checked {
                    completed += 1
                }
            }
            if stack.isEmpty {
                if taskState == true {
                    let indent = visualIndent(units, range: line.range)
                    stack.append(TaskSubtreeFrame(startIndex: index, indent: indent, lastNonBlank: index, hasUnchecked: false))
                }
                continue
            }
            if taskState == nil, isBlank(units, range: line.range) {
                continue
            }
            let indent = visualIndent(units, range: line.range)
            advanceTaskStack(at: index, indent: indent, taskState: taskState, stack: &stack, onClearableRange: onClearableRange)
        }

        while !stack.isEmpty {
            popTaskFrame(&stack, onClearableRange: onClearableRange)
        }
        return (total, completed)
    }

    private static func keptLineIndicesAfterRemoval(
        units: [UInt16],
        lines: [LineInfo],
        removalDelta: [Int]
    ) -> [Int] {
        var kept: [Int] = []
        kept.reserveCapacity(lines.count)
        var droppedSinceLastKept = false
        var removalDepth = 0

        for index in lines.indices {
            removalDepth += removalDelta[index]
            if removalDepth > 0 {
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
            let range = lines[lineIndex].range
            output.append(contentsOf: units[range.location ..< NSMaxRange(range)])
            if position + 1 < keptIndices.count {
                output.append(newlineUnit)
            }
        }
        return String(decoding: output, as: UTF16.self)
    }

    // MARK: - Editing UTF-16 Utilities

    private static func rawLineRange(in lines: [RawLine], forUTF16Selection selection: NSRange) -> ClosedRange<Int> {
        let start = firstLineIndex(count: lines.count, location: selection.location) { NSMaxRange(lines[$0].range) }
        guard selection.length > 0 else { return start ... start }
        let endLocation = max(selection.location, NSMaxRange(selection) - 1)
        let end = firstLineIndex(count: lines.count, location: endLocation) { NSMaxRange(lines[$0].range) }
        return start ... max(start, end)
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

    /// Counts visual leading indentation columns in `text`, expanding each tab to `Token.tabIndentWidth`
    /// so hanging indents match TextKit's `defaultTabInterval` on pasted tab-indented lists.
    static func visualIndentWidth(in text: NSString, range: NSRange) -> Int {
        let clamped = range.clamped(toUTF16Length: text.length)
        var cursor = clamped.location
        let limit = NSMaxRange(clamped)
        var width = 0
        while cursor < limit {
            switch text.character(at: cursor) {
            case CodeUnit.space: width += 1
            case CodeUnit.tab: width += Token.tabIndentWidth
            default: return width
            }
            cursor += 1
        }
        return width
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
