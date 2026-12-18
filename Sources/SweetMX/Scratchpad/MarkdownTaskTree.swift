// Indentation-safe Markdown task summary and completed-task subtree clearing for Quick Scratchpad.
//
// Uses a single O(L) monotonic indentation stack so `Clear Done` removes completed leaf tasks and
// fully completed subtrees while preserving any checked parent that still owns an unchecked subtask.

import Foundation

nonisolated extension MarkdownSyntax {
    /// Aggregate task counts for the header badge and `Clear Done` visibility.
    struct TaskSummary: Equatable, Sendable {
        /// Total checked `- [x]` / `* [x]` tasks, including preserved parents of open subtasks.
        let completed: Int
        /// Total parsed task lines outside fenced code blocks.
        let total: Int
        /// Checked tasks that can be deleted without discarding any unchecked indented subtask.
        let clearable: Int
    }

    /// Counts completed, total, and safely clearable completed tasks across pre-parsed lines in one O(L) pass,
    /// letting restyling reuse its already-copied UTF-16 buffer and parse result.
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
        // Difference array records nested clearable ranges in O(1) each without per-line index sets.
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

    // MARK: - Monotonic-Stack Subtree Traversal

    /// Active checked-task ancestor frame tracking subtree bounds and any unchecked descendant.
    private struct TaskSubtreeFrame {
        let startIndex: Int
        let indent: Int
        /// Excludes trailing blank lines so deleting a task never swallows following section separators.
        var lastNonBlank: Int
        var hasUnchecked: Bool
    }

    /// Returns `true`/`false` for task lines or `nil` for non-task lines to unify stack handling.
    private static func taskCheckedState(_ kind: LineKind) -> Bool? {
        if case let .task(task) = kind {
            return task.checked
        }
        return nil
    }

    /// Closes the deepest frame, propagating its span and unchecked status upward so a checked
    /// ancestor is preserved whenever any nested descendant remains open.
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

    /// Closes ancestors at equal or deeper indent before attaching the current line to the active parent.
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
            // Blank lines neither break an active task's subtree nor advance `lastNonBlank`.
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

    /// Drops orphan leading, trailing, and duplicate blank lines introduced solely by deletions
    /// while leaving untouched spacing elsewhere intact.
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

    /// Reassembles surviving line content ranges joined by `\n` (normalizing any `\r\n` endings).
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
}
