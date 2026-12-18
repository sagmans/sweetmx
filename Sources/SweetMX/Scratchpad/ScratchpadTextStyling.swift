// Incremental Markdown diffing and IME restyle state machine for Quick Scratchpad.
//
// Operates strictly on standard `NSTextView` instances plus an explicit `isComposing` flag,
// delegating `NSTextStorage` mutations to `ScratchpadAttributeApplier` and emitting immutable
// `ScratchpadViewportDocument` snapshots for the editor's sibling renderer. Normal edits diff
// against the previous parse with 3-line fence context parity so unchanged lines stay untouched.

import AppKit

/// Incremental diffing and active-line reveal state machine for Quick Scratchpad's editor.
final class ScratchpadStyler {
    /// Result of a text-change or deferred-IME restyle pass, carrying any refreshed viewport snapshot.
    struct RestyleResult {
        let summary: MarkdownSyntax.TaskSummary
        let viewportDocument: ScratchpadViewportDocument?
    }

    /// Result of a selection-change restyle pass, separating document snapshot updates from summary changes.
    struct SelectionRestyleResult {
        let summary: MarkdownSyntax.TaskSummary?
        let viewportDocument: ScratchpadViewportDocument?
    }

    private struct PendingEdit {
        let range: NSRange
        let delta: Int
    }

    /// Pending restyle state separating synchronous keystrokes from deferred IME edits (`nil` = full restyle).
    private enum RestyleState {
        /// Parsed lines and storage attributes match the buffer.
        case clean
        /// Non-IME character edit awaiting `textDidChange`; `nil` forces a full restyle.
        case pending(PendingEdit?)
        /// Edit occurred mid-IME composition; styling waits until marked text commits or clears.
        case deferredDuringIME(PendingEdit?)
    }

    private enum FenceParity: Equatable {
        case openingFence(Int)
        case closingFence(Int)
        /// Tracks whether a code body line has backed UTF-16 storage so typing on a trailing EOF line
        /// invalidates the opening fence's parity and collapses it with full incremental fidelity.
        case codeBlockLine(backed: Bool)
        case other

        init(_ line: MarkdownSyntax.LineInfo) {
            switch line.kind {
            case let .codeFence(fence):
                self = fence.isOpening ? .openingFence(fence.backtickCount) : .closingFence(fence.backtickCount)
            case .codeBlockLine:
                self = .codeBlockLine(backed: line.fullRange.length > 0)
            case .paragraph, .heading, .task, .bullet, .ordered, .blockquote:
                self = .other
            }
        }
    }

    private struct LineContextParity: Equatable {
        let prev: FenceParity
        let current: FenceParity
        let next: FenceParity
    }

    private struct IncrementalDiffContext {
        let previousLines: [MarkdownSyntax.LineInfo]
        let newLines: [MarkdownSyntax.LineInfo]
        let previousActive: ClosedRange<Int>?
        let newActive: ClosedRange<Int>
        let edit: PendingEdit
    }

    private var parsedLines: [MarkdownSyntax.LineInfo] = []
    private var codeBlocks: [ScratchpadFencedCodeBlock] = []
    private var lastTaskSummary = MarkdownSyntax.TaskSummary(completed: 0, total: 0, clearable: 0)
    private var hasBlockquotes = false
    private var hasInlineCode = false
    private var lastActiveLines: ClosedRange<Int>?
    private var isApplyingStyles = false
    private var restyleState: RestyleState = .pending(nil)

    var baseTypingAttributes: [NSAttributedString.Key: Any] {
        ScratchpadStylePalette.shared.bodyAttributes
    }

    /// Records the edited character range from `NSTextStorageDelegate` so `restyleAfterTextChange`
    /// only re-attributes lines touched by the edit (plus any fence/active-line transitions).
    func recordEditedCharacters(range: NSRange, changeInLength delta: Int, duringIME: Bool) {
        let nextEdit: PendingEdit? = switch restyleState {
        case .clean:
            PendingEdit(range: range, delta: delta)
        case .pending, .deferredDuringIME:
            nil
        }
        switch (restyleState, duringIME) {
        case (.deferredDuringIME, _), (_, true):
            restyleState = .deferredDuringIME(nextEdit)
        case (.clean, false), (.pending, false):
            restyleState = .pending(nextEdit)
        }
    }

    /// Applies styling deferred during IME composition when marked text closes without `textDidChange`,
    /// returning the refreshed task summary and viewport snapshot only when a restyle ran.
    func flushDeferredIMEIfNeeded(in textView: NSTextView, isComposing: Bool) -> RestyleResult? {
        guard !isComposing else { return nil }
        switch restyleState {
        case .clean:
            return nil
        case .pending, .deferredDuringIME:
            return restyleAfterTextChange(in: textView, isComposing: isComposing)
        }
    }

    /// Parses the document once, updates only changed lines in `NSTextStorage` (or the full buffer
    /// on external reloads) without polluting Undo, and returns the updated summary and snapshot.
    func restyleAfterTextChange(
        in textView: NSTextView,
        isComposing: Bool,
        fullRestyle: Bool = false
    ) -> RestyleResult {
        guard !isApplyingStyles, let storage = textView.textStorage else {
            return RestyleResult(summary: lastTaskSummary, viewportDocument: nil)
        }
        if isComposing {
            switch restyleState {
            case .clean:
                restyleState = .deferredDuringIME(nil)
            case let .pending(edit), let .deferredDuringIME(edit):
                restyleState = .deferredDuringIME(edit)
            }
            return RestyleResult(summary: lastTaskSummary, viewportDocument: nil)
        }

        // Guards re-entrancy because `storage.endEditing()` can trigger AppKit delegate callbacks.
        isApplyingStyles = true
        defer { isApplyingStyles = false }

        let edit: PendingEdit? = switch restyleState {
        case .clean:
            nil
        case let .pending(pending), let .deferredDuringIME(pending):
            pending
        }
        let forceFull = fullRestyle || parsedLines.isEmpty || edit == nil
        restyleState = .clean

        let previousLines = parsedLines
        let previousActiveLines = lastActiveLines

        let units = Array(textView.string.utf16)
        let lines = MarkdownSyntax.parse(units: units)
        let summary = MarkdownSyntax.taskSummary(units: units, lines: lines)
        let activeLines = MarkdownSyntax.lineRange(in: lines, forUTF16Selection: textView.selectedRange())

        parsedLines = lines
        codeBlocks = ScratchpadFencedCodeBlock.extractCodeBlocks(from: lines, units: units)
        lastTaskSummary = summary
        lastActiveLines = activeLines
        hasBlockquotes = lines.contains { $0.kind.isBlockquote }
        hasInlineCode = lines.contains { line in line.inlineSpans.contains { $0.kind == .inlineCode } }

        let styles = ScratchpadStylePalette.shared
        let styleContext = ScratchpadAttributeApplier.DocumentContext(
            parsedLines: lines,
            codeBlocks: codeBlocks,
            activeLines: activeLines,
            styles: styles
        )
        withRestyleTransaction(in: textView, storage: storage) {
            guard storage.length > 0 else { return }
            if forceFull {
                storage.setAttributes(styles.bodyAttributes, range: NSRange(location: 0, length: storage.length))
                for index in lines.indices {
                    ScratchpadAttributeApplier.applyLineStyle(at: index, context: styleContext, to: storage)
                }
            } else if let edit {
                restyleIncrementalDiff(
                    IncrementalDiffContext(
                        previousLines: previousLines,
                        newLines: lines,
                        previousActive: previousActiveLines,
                        newActive: activeLines,
                        edit: edit
                    ),
                    context: styleContext,
                    in: storage
                )
            }
        }

        ScratchpadAttributeApplier.updateTypingAttributes(in: textView, parsedLines: lines, activeLines: activeLines, styles: styles)
        return RestyleResult(summary: summary, viewportDocument: makeViewportDocument())
    }

    /// Updates active-line syntax reveal on selection changes without re-parsing the document.
    func restyleAfterSelectionChange(in textView: NSTextView, isComposing: Bool) -> SelectionRestyleResult {
        guard !isApplyingStyles, !isComposing, let storage = textView.textStorage else {
            return SelectionRestyleResult(summary: nil, viewportDocument: nil)
        }
        switch restyleState {
        case .deferredDuringIME:
            let result = restyleAfterTextChange(in: textView, isComposing: isComposing)
            return SelectionRestyleResult(summary: result.summary, viewportDocument: result.viewportDocument)
        case .pending:
            // Defer to the imminent `textDidChange` pass that will restyle text and active lines together.
            return SelectionRestyleResult(summary: nil, viewportDocument: nil)
        case .clean:
            break
        }
        let expectedLength = parsedLines.last.map { NSMaxRange($0.fullRange) } ?? 0
        // Recover cleanly if a programmatic mutation modified storage without passing `recordEditedCharacters`.
        guard !parsedLines.isEmpty, expectedLength == storage.length else {
            let result = restyleAfterTextChange(in: textView, isComposing: isComposing, fullRestyle: true)
            return SelectionRestyleResult(summary: result.summary, viewportDocument: result.viewportDocument)
        }

        let activeLines = MarkdownSyntax.lineRange(in: parsedLines, forUTF16Selection: textView.selectedRange())
        let styles = ScratchpadStylePalette.shared
        ScratchpadAttributeApplier.updateTypingAttributes(in: textView, parsedLines: parsedLines, activeLines: activeLines, styles: styles)
        guard activeLines != lastActiveLines else {
            return SelectionRestyleResult(summary: nil, viewportDocument: nil)
        }

        // Guards re-entrancy because `storage.endEditing()` can trigger AppKit delegate callbacks.
        isApplyingStyles = true
        defer { isApplyingStyles = false }

        let previousLines = lastActiveLines
        lastActiveLines = activeLines

        let styleContext = ScratchpadAttributeApplier.DocumentContext(
            parsedLines: parsedLines,
            codeBlocks: codeBlocks,
            activeLines: activeLines,
            styles: styles
        )
        let changed = selectionChangedLineIndices(previous: previousLines, current: activeLines)
        withRestyleTransaction(in: textView, storage: storage) {
            for index in changed {
                ScratchpadAttributeApplier.restyleLine(at: index, context: styleContext, in: storage)
            }
        }
        return SelectionRestyleResult(summary: nil, viewportDocument: makeViewportDocument())
    }

    // MARK: - Transactions & Incremental Diff

    /// Brackets attribute mutations in one non-undoable batch so live styling never pollutes Undo history.
    private func withRestyleTransaction(
        in textView: NSTextView,
        storage: NSTextStorage,
        _ work: () -> Void
    ) {
        textView.undoManager?.disableUndoRegistration()
        storage.beginEditing()
        work()
        storage.endEditing()
        textView.undoManager?.enableUndoRegistration()
    }

    private func makeViewportDocument() -> ScratchpadViewportDocument {
        ScratchpadViewportDocument(
            parsedLines: parsedLines,
            codeBlocks: codeBlocks,
            activeLines: lastActiveLines,
            hasTasks: lastTaskSummary.total > 0,
            hasBlockquotes: hasBlockquotes,
            hasInlineCode: hasInlineCode
        )
    }

    /// Collects lines entering/leaving selection plus adjacent code body lines when a fence toggles active state.
    private func selectionChangedLineIndices(previous: ClosedRange<Int>?, current: ClosedRange<Int>) -> Set<Int> {
        var indices: Set<Int> = []
        if let previous {
            for index in previous where !current.contains(index) {
                insertWithFenceNeighbor(index, into: &indices)
            }
        }
        for index in current where !(previous?.contains(index) ?? false) {
            insertWithFenceNeighbor(index, into: &indices)
        }
        return indices
    }

    /// Includes the immediate inner body line when a fence line toggles, since its card role changes.
    private func insertWithFenceNeighbor(_ index: Int, into indices: inout Set<Int>) {
        guard parsedLines.indices.contains(index) else { return }
        indices.insert(index)
        guard case let .codeFence(fence) = parsedLines[index].kind else { return }
        let neighbor = fence.isOpening ? index + 1 : index - 1
        if parsedLines.indices.contains(neighbor), case .codeBlockLine = parsedLines[neighbor].kind {
            indices.insert(neighbor)
        }
    }

    private func restyleIncrementalDiff(
        _ diff: IncrementalDiffContext,
        context: ScratchpadAttributeApplier.DocumentContext,
        in storage: NSTextStorage
    ) {
        let editStart = diff.edit.range.location
        let editEnd = NSMaxRange(diff.edit.range)
        let previousLines = diff.previousLines
        let newLines = diff.newLines

        var prefixCount = 0
        let maxCommon = min(previousLines.count, newLines.count)
        while prefixCount < maxCommon,
              NSMaxRange(newLines[prefixCount].fullRange) <= editStart,
              Self.sameUneditedLine(previous: previousLines, oldIndex: prefixCount, new: newLines, newIndex: prefixCount, delta: 0)
        {
            prefixCount += 1
        }

        var suffixCount = 0
        let remaining = min(previousLines.count - prefixCount, newLines.count - prefixCount)
        while suffixCount < remaining {
            let oldIdx = previousLines.count - 1 - suffixCount
            let newIdx = newLines.count - 1 - suffixCount
            guard newLines[newIdx].range.location >= editEnd,
                  Self.sameUneditedLine(previous: previousLines, oldIndex: oldIdx, new: newLines, newIndex: newIdx, delta: diff.edit.delta)
            else { break }
            suffixCount += 1
        }

        let dirtyRange = prefixCount ..< (newLines.count - suffixCount)
        var extraIndices: Set<Int> = []
        for index in dirtyRange {
            ScratchpadAttributeApplier.restyleLine(at: index, context: context, in: storage)
            // When a dirty fence line toggles active state or gains/loses body lines, its adjacent
            // body line outside `dirtyRange` may switch between `.middle` and `.first`/`.last`/`.single`.
            insertWithFenceNeighbor(index, into: &extraIndices)
        }

        let lineCountDelta = newLines.count - previousLines.count
        if let previousActive = diff.previousActive {
            for oldIdx in previousActive {
                let mapped = oldIdx < prefixCount ? oldIdx : (oldIdx >= previousLines.count - suffixCount ? oldIdx + lineCountDelta : -1)
                if mapped >= 0, !diff.newActive.contains(mapped) {
                    insertWithFenceNeighbor(mapped, into: &extraIndices)
                }
            }
        }
        for newIdx in diff.newActive {
            let oldIdx = newIdx < prefixCount ? newIdx : newIdx - lineCountDelta
            if !(diff.previousActive?.contains(oldIdx) ?? false) {
                insertWithFenceNeighbor(newIdx, into: &extraIndices)
            }
        }
        for index in extraIndices where !dirtyRange.contains(index) {
            ScratchpadAttributeApplier.restyleLine(at: index, context: context, in: storage)
        }
    }

    /// Lines strictly outside the edited UTF-16 range share identical bytes; matching shifted ranges
    /// plus 3-line fence-boundary parity guarantees identical styling to a full restyle.
    private static func sameUneditedLine(
        previous: [MarkdownSyntax.LineInfo],
        oldIndex: Int,
        new: [MarkdownSyntax.LineInfo],
        newIndex: Int,
        delta: Int
    ) -> Bool {
        let oldLine = previous[oldIndex]
        let newLine = new[newIndex]
        guard oldLine.range.location + delta == newLine.range.location,
              oldLine.range.length == newLine.range.length,
              oldLine.fullRange.location + delta == newLine.fullRange.location,
              oldLine.fullRange.length == newLine.fullRange.length
        else { return false }
        return contextParity(in: previous, at: oldIndex) == contextParity(in: new, at: newIndex)
    }

    private static func contextParity(in lines: [MarkdownSyntax.LineInfo], at index: Int) -> LineContextParity {
        LineContextParity(
            prev: index >= 1 ? FenceParity(lines[index - 1]) : .other,
            current: FenceParity(lines[index]),
            next: index + 1 < lines.count ? FenceParity(lines[index + 1]) : .other
        )
    }
}
