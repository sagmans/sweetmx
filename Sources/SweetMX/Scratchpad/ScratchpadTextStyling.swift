// Live Markdown attribute styling, incremental diffing, and fenced-block tracking for `ScratchpadTextView`.
//
// Encapsulates parsing and attribute-update state inside `ScratchpadStyler`. Normal edits diff
// against the previous parse with contextual fence-boundary parity so unchanged lines keep their
// `NSTextStorage` attributes untouched, caret moves never re-parse, inactive code fences collapse
// cleanly without raw backtick clutter, and viewport drawing lives in `ScratchpadTextDrawing.swift`.

import AppKit

/// Private styling, active-line reveal, and viewport-scoped drawing collaborator for `ScratchpadTextView`.
final class ScratchpadStyler {
    /// Cached geometry for one rendered task checkbox in view coordinates.
    struct CheckboxTarget {
        let lineIndex: Int
        let boxRect: NSRect
        let hitRect: NSRect
        let checked: Bool
    }

    /// Distinct fenced code block span tracked per parse so adjacent blocks never merge cards.
    struct FencedCodeBlock {
        let openLine: Int
        let closeLine: Int?
        let endLine: Int
        let language: String

        var hasBodyLines: Bool {
            let bodyEnd = closeLine.map { $0 - 1 } ?? endLine
            return bodyEnd > openLine
        }
    }

    /// Cached visible code card rect and optional inactive top-right language badge metadata.
    struct CodeBlockCard {
        let rect: NSRect
        let language: String
        let firstLineMaxX: CGFloat
    }

    private struct PendingEdit {
        let range: NSRange
        let delta: Int
    }

    /// Pending restyle state separating synchronous keystrokes from deferred IME edits (`nil` = full restyle).
    private enum RestyleState {
        case clean
        case pending(PendingEdit?)
        case deferredDuringIME(PendingEdit?)
    }

    private enum FenceParity: Equatable {
        case openingFence(Int)
        case closingFence(Int)
        case codeBlockLine
        case other

        init(_ kind: MarkdownSyntax.LineKind) {
            switch kind {
            case let .codeFence(fence):
                self = fence.role == .opening ? .openingFence(fence.backtickCount) : .closingFence(fence.backtickCount)
            case .codeBlockLine:
                self = .codeBlockLine
            case .paragraph, .heading, .task, .bullet, .ordered, .blockquote:
                self = .other
            }
        }
    }

    private struct LineContextParity: Equatable {
        let prev2: FenceParity
        let prev: FenceParity
        let current: FenceParity
        let next: FenceParity
    }

    private struct InlineStyleContext {
        let isActive: Bool
        let lineKind: MarkdownSyntax.LineKind
        let isCompletedTask: Bool
        let styles: ScratchpadStylePalette
    }

    private struct IncrementalDiffContext {
        let previousLines: [MarkdownSyntax.LineInfo]
        let newLines: [MarkdownSyntax.LineInfo]
        let previousActive: ClosedRange<Int>?
        let newActive: ClosedRange<Int>
        let edit: PendingEdit
    }

    var parsedLines: [MarkdownSyntax.LineInfo] = []
    var codeBlocks: [FencedCodeBlock] = []
    var lastTaskSummary = MarkdownSyntax.TaskSummary(completed: 0, total: 0, clearable: 0)
    var checkboxTargets: [CheckboxTarget] = []
    var codeBlockCards: [CodeBlockCard] = []
    var blockquoteBarRects: [NSRect] = []
    var inlineCodePillRects: [NSRect] = []
    var hasCodeBlocks = false
    var hasBlockquotes = false
    var hasInlineCode = false
    var lastActiveLines: ClosedRange<Int>?
    var geometryDirty = true
    var lastLayoutWidth: CGFloat = 0
    var lastViewportRect: NSRect = .null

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

    /// Marks cached viewport drawing geometry dirty after container-width changes.
    func invalidateGeometry() {
        geometryDirty = true
    }

    /// Applies styling deferred during IME composition when marked text closes without `textDidChange`,
    /// returning the refreshed task summary only when a restyle ran.
    func flushDeferredIMEIfNeeded(in textView: ScratchpadTextView) -> MarkdownSyntax.TaskSummary? {
        guard !textView.isComposingMarkedText else { return nil }
        switch restyleState {
        case .clean:
            return nil
        case .pending, .deferredDuringIME:
            return restyleAfterTextChange(in: textView)
        }
    }

    /// Parses the document once, updates only changed lines in `NSTextStorage` (or the full buffer
    /// on external reloads) without polluting Undo, and returns the updated `TaskSummary`.
    func restyleAfterTextChange(in textView: ScratchpadTextView, fullRestyle: Bool = false) -> MarkdownSyntax.TaskSummary {
        guard !isApplyingStyles, let storage = textView.textStorage else {
            return lastTaskSummary
        }
        if textView.isComposingMarkedText {
            switch restyleState {
            case .clean:
                restyleState = .deferredDuringIME(nil)
            case let .pending(edit), let .deferredDuringIME(edit):
                restyleState = .deferredDuringIME(edit)
            }
            return lastTaskSummary
        }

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
        codeBlocks = Self.extractCodeBlocks(from: lines, units: units)
        lastTaskSummary = summary
        lastActiveLines = activeLines
        hasCodeBlocks = !codeBlocks.isEmpty
        hasBlockquotes = lines.contains { Self.isBlockquote($0.kind) }
        hasInlineCode = lines.contains { line in line.inlineSpans.contains { $0.kind == .inlineCode } }

        let styles = ScratchpadStylePalette.shared
        textView.undoManager?.disableUndoRegistration()
        storage.beginEditing()
        if storage.length > 0 {
            if forceFull {
                storage.setAttributes(styles.bodyAttributes, range: NSRange(location: 0, length: storage.length))
                for index in lines.indices {
                    applyLineStyle(at: index, isActive: activeLines.contains(index), to: storage, styles: styles)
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
                    in: storage,
                    styles: styles
                )
            }
        }
        storage.endEditing()
        textView.undoManager?.enableUndoRegistration()

        updateTypingAttributes(in: textView, activeLines: activeLines, styles: styles)
        geometryDirty = true
        textView.needsDisplay = true
        return summary
    }

    /// Updates active-line syntax reveal on selection changes without re-parsing the document.
    func restyleAfterSelectionChange(in textView: ScratchpadTextView) -> MarkdownSyntax.TaskSummary? {
        guard !isApplyingStyles, !textView.isComposingMarkedText, let storage = textView.textStorage else { return nil }
        switch restyleState {
        case .deferredDuringIME:
            return restyleAfterTextChange(in: textView)
        case .pending:
            return nil
        case .clean:
            break
        }
        let expectedLength = parsedLines.last.map { NSMaxRange($0.fullRange) } ?? 0
        guard !parsedLines.isEmpty, expectedLength == storage.length else {
            return restyleAfterTextChange(in: textView, fullRestyle: true)
        }

        let activeLines = MarkdownSyntax.lineRange(in: parsedLines, forUTF16Selection: textView.selectedRange())
        let styles = ScratchpadStylePalette.shared
        updateTypingAttributes(in: textView, activeLines: activeLines, styles: styles)
        guard activeLines != lastActiveLines else { return nil }

        isApplyingStyles = true
        defer { isApplyingStyles = false }

        let previousLines = lastActiveLines
        lastActiveLines = activeLines

        let changed = selectionChangedLineIndices(previous: previousLines, current: activeLines)
        textView.undoManager?.disableUndoRegistration()
        storage.beginEditing()
        for index in changed {
            restyleLine(at: index, isActive: activeLines.contains(index), in: storage, styles: styles)
        }
        storage.endEditing()
        textView.undoManager?.enableUndoRegistration()

        geometryDirty = true
        textView.needsDisplay = true
        return nil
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

    private func insertWithFenceNeighbor(_ index: Int, into indices: inout Set<Int>) {
        guard parsedLines.indices.contains(index) else { return }
        indices.insert(index)
        guard case let .codeFence(fence) = parsedLines[index].kind else { return }
        let neighbor = fence.role == .opening ? index + 1 : index - 1
        if parsedLines.indices.contains(neighbor), case .codeBlockLine = parsedLines[neighbor].kind {
            indices.insert(neighbor)
        }
    }

    // MARK: - Incremental Diff & Line Styling

    private func restyleIncrementalDiff(
        _ diff: IncrementalDiffContext,
        in storage: NSTextStorage,
        styles: ScratchpadStylePalette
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
            restyleLine(at: index, isActive: diff.newActive.contains(index), in: storage, styles: styles)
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
            restyleLine(at: index, isActive: diff.newActive.contains(index), in: storage, styles: styles)
        }
    }

    private func restyleLine(
        at index: Int,
        isActive: Bool,
        in storage: NSTextStorage,
        styles: ScratchpadStylePalette
    ) {
        guard parsedLines.indices.contains(index) else { return }
        let line = parsedLines[index]
        let resetRange = line.fullRange.clamped(toUTF16Length: storage.length)
        if resetRange.length > 0 {
            storage.setAttributes(styles.bodyAttributes, range: resetRange)
        }
        applyLineStyle(at: index, isActive: isActive, to: storage, styles: styles)
    }

    private func applyLineStyle(
        at index: Int,
        isActive: Bool,
        to storage: NSTextStorage,
        styles: ScratchpadStylePalette
    ) {
        let line = parsedLines[index]
        let fullRange = line.fullRange.clamped(toUTF16Length: storage.length)
        let afterCode = isLineAfterClosingFence(at: index)

        guard line.range.length > 0 else {
            applyEmptyLineStyle(at: index, fullRange: fullRange, afterCode: afterCode, to: storage, styles: styles)
            return
        }

        switch line.kind {
        case .paragraph:
            storage.addAttribute(.paragraphStyle, value: afterCode ? styles.bodyAfterCodeParagraph : styles.bodyParagraph, range: fullRange)
        case let .heading(level, markerRange):
            storage.addAttributes(styles.headingAttributes(level: level), range: line.range)
            storage.addAttribute(.paragraphStyle, value: styles.headingParagraph(level: level, afterCodeBlock: afterCode), range: fullRange)
            styleSyntaxRange(markerRange, isActive: isActive, to: storage, styles: styles)
        case let .task(task):
            styleListIndent(task.indentRange, to: storage, styles: styles)
            let hanging = styles.hangingIndent(kind: .task, indentLength: task.indentRange.length, afterCodeBlock: afterCode)
            storage.addAttribute(.paragraphStyle, value: hanging, range: fullRange)
            styleTaskMarker(task.markerRange, to: storage, styles: styles)
            if task.checked, task.bodyRange.length > 0 {
                storage.addAttributes(styles.completedTaskAttributes, range: task.bodyRange)
            }
        case let .bullet(indentRange, markerRange):
            styleListIndent(indentRange, to: storage, styles: styles)
            let bulletUnit = (storage.string as NSString).character(at: markerRange.location)
            let hanging = styles.hangingIndent(kind: .bullet(bulletUnit), indentLength: indentRange.length, afterCodeBlock: afterCode)
            storage.addAttribute(.paragraphStyle, value: hanging, range: fullRange)
            storage.addAttribute(.foregroundColor, value: styles.syntaxMutedColor, range: markerRange)
        case let .ordered(indentRange, markerRange, _):
            styleListIndent(indentRange, to: storage, styles: styles)
            let digits = max(1, markerRange.length - MarkdownSyntax.Token.doubleMarkerLength)
            let hanging = styles.hangingIndent(kind: .ordered(digitCount: digits), indentLength: indentRange.length, afterCodeBlock: afterCode)
            storage.addAttribute(.paragraphStyle, value: hanging, range: fullRange)
            storage.addAttributes(styles.orderedMarkerAttributes, range: markerRange)
        case let .blockquote(markerRange):
            storage.addAttributes(styles.blockquoteAttributes, range: line.range)
            storage.addAttribute(.paragraphStyle, value: afterCode ? styles.blockquoteAfterCodeParagraph : styles.blockquoteParagraph, range: fullRange)
            styleSyntaxRange(markerRange, isActive: isActive, to: storage, styles: styles)
        case let .codeFence(fence):
            applyCodeFenceStyle(at: index, fence: fence, isActive: isActive, to: storage, styles: styles)
        case .codeBlockLine:
            let role = codeBodyRole(at: index)
            storage.addAttributes(styles.codeBlockAttributes, range: line.range)
            storage.addAttribute(.paragraphStyle, value: styles.codeBodyParagraph(for: role), range: fullRange)
        }

        let context = InlineStyleContext(
            isActive: isActive,
            lineKind: line.kind,
            isCompletedTask: isTaskChecked(line.kind),
            styles: styles
        )
        for span in line.inlineSpans {
            applyInlineSpan(span, context: context, to: storage)
        }
    }

    private func applyEmptyLineStyle(
        at index: Int,
        fullRange: NSRange,
        afterCode: Bool,
        to storage: NSTextStorage,
        styles: ScratchpadStylePalette
    ) {
        guard fullRange.length > 0 else { return }
        if case .codeBlockLine = parsedLines[index].kind {
            storage.addAttributes(styles.codeBlockAttributes, range: fullRange)
            storage.addAttribute(.paragraphStyle, value: styles.codeBodyParagraph(for: codeBodyRole(at: index)), range: fullRange)
        } else if afterCode {
            storage.addAttribute(.paragraphStyle, value: styles.bodyAfterCodeParagraph, range: fullRange)
        }
    }

    private func applyCodeFenceStyle(
        at index: Int,
        fence: MarkdownSyntax.CodeFenceLine,
        isActive: Bool,
        to storage: NSTextStorage,
        styles: ScratchpadStylePalette
    ) {
        let line = parsedLines[index]
        let fullRange = line.fullRange.clamped(toUTF16Length: storage.length)
        let blockHasBody = codeBlock(containingLine: index)?.hasBodyLines ?? false
        if isActive || !blockHasBody {
            storage.addAttributes(styles.codeFenceAttributes, range: line.range)
            let paragraph: NSParagraphStyle = switch fence.role {
            case .opening:
                isLineAfterClosingFence(at: index)
                    ? styles.activeOpeningFenceAfterCodeParagraph
                    : styles.activeOpeningFenceParagraph
            case .closing:
                styles.activeClosingFenceParagraph
            }
            storage.addAttribute(.paragraphStyle, value: paragraph, range: fullRange)
        } else {
            storage.addAttributes(styles.collapsedSyntaxAttributes, range: fullRange)
            storage.addAttribute(.paragraphStyle, value: styles.collapsedFenceParagraph, range: fullRange)
        }
    }

    private func codeBodyRole(at index: Int) -> ScratchpadStylePalette.CodeBodyRole {
        let prevIsInactiveOpen: Bool = {
            guard index > 0, case let .codeFence(fence) = parsedLines[index - 1].kind, fence.role == .opening else {
                return false
            }
            return !(lastActiveLines?.contains(index - 1) ?? false)
        }()
        let nextIsInactiveClose: Bool = {
            guard index + 1 < parsedLines.count, case let .codeFence(fence) = parsedLines[index + 1].kind, fence.role == .closing else {
                return false
            }
            return !(lastActiveLines?.contains(index + 1) ?? false)
        }()
        let openAfterCode = prevIsInactiveOpen && isLineAfterClosingFence(at: index - 1)
        switch (prevIsInactiveOpen, nextIsInactiveClose, openAfterCode) {
        case (true, true, true): return .singleAfterCode
        case (true, true, false): return .single
        case (true, false, true): return .firstAfterCode
        case (true, false, false): return .first
        case (false, true, _): return .last
        case (false, false, _): return .middle
        }
    }

    private func styleListIndent(_ indentRange: NSRange, to storage: NSTextStorage, styles: ScratchpadStylePalette) {
        let clampedLen = min(indentRange.length, ScratchpadTokens.Editor.maxHangingIndentSpaces)
        guard clampedLen > 0 else { return }
        storage.addAttribute(.font, value: styles.indentSpaceFont, range: NSRange(location: indentRange.location, length: clampedLen))
    }

    private func styleTaskMarker(_ markerRange: NSRange, to storage: NSTextStorage, styles: ScratchpadStylePalette) {
        storage.addAttributes(styles.hiddenTaskMarkerAttributes, range: markerRange)
        if markerRange.length > 1 {
            let trailingSpace = NSRange(location: NSMaxRange(markerRange) - 1, length: 1)
            storage.addAttribute(.font, value: styles.bodyFont, range: trailingSpace)
        }
    }

    private func applyInlineSpan(
        _ span: MarkdownSyntax.InlineSpan,
        context: InlineStyleContext,
        to storage: NSTextStorage
    ) {
        let styles = context.styles
        switch span.kind {
        case .bold, .italic:
            storage.addAttributes(styles.emphasisAttributes(bold: span.kind == .bold, for: context.lineKind), range: span.contentRange)
        case .strikethrough:
            storage.addAttributes(styles.completedTaskAttributes, range: span.contentRange)
        case .inlineCode:
            storage.addAttributes(styles.inlineCodeAttributes, range: span.contentRange)
            if context.isCompletedTask {
                storage.addAttributes(styles.completedTaskAttributes, range: span.contentRange)
            }
        case let .link(url):
            if let url {
                storage.addAttribute(.link, value: url, range: span.contentRange)
                storage.addAttribute(.foregroundColor, value: context.isCompletedTask ? styles.completedColor : styles.linkColor, range: span.contentRange)
                storage.addAttribute(.underlineStyle, value: NSUnderlineStyle.single.rawValue, range: span.contentRange)
            }
        }
        for syntaxRange in span.syntaxRanges {
            styleSyntaxRange(syntaxRange, isActive: context.isActive, to: storage, styles: styles)
        }
    }

    private func styleSyntaxRange(_ range: NSRange, isActive: Bool, to storage: NSTextStorage, styles: ScratchpadStylePalette) {
        guard range.length > 0 else { return }
        if isActive {
            storage.addAttribute(.foregroundColor, value: styles.syntaxMutedColor, range: range)
        } else {
            storage.addAttributes(styles.collapsedSyntaxAttributes, range: range)
        }
    }

    private func isTaskChecked(_ kind: MarkdownSyntax.LineKind) -> Bool {
        if case let .task(task) = kind {
            return task.checked
        }
        return false
    }

    private func isLineAfterClosingFence(at index: Int) -> Bool {
        guard index > 0, case let .codeFence(fence) = parsedLines[index - 1].kind else { return false }
        return fence.role == .closing
    }

    private func codeBlock(containingLine lineIndex: Int) -> FencedCodeBlock? {
        codeBlocks.first { lineIndex >= $0.openLine && lineIndex <= $0.endLine }
    }

    static func isBlockquote(_ kind: MarkdownSyntax.LineKind) -> Bool {
        if case .blockquote = kind {
            return true
        }
        return false
    }

    private static func extractCodeBlocks(from lines: [MarkdownSyntax.LineInfo], units: [UInt16]) -> [FencedCodeBlock] {
        var blocks: [FencedCodeBlock] = []
        var openLine: Int?
        var openLanguage = ""

        for (index, line) in lines.enumerated() {
            if case let .codeFence(fence) = line.kind {
                if fence.role == .opening {
                    openLine = index
                    let start = fence.languageRange.location
                    let end = NSMaxRange(fence.languageRange)
                    openLanguage = end > start ? String(decoding: units[start ..< end], as: UTF16.self) : ""
                } else if let start = openLine {
                    blocks.append(FencedCodeBlock(openLine: start, closeLine: index, endLine: index, language: openLanguage))
                    openLine = nil
                    openLanguage = ""
                }
            }
        }
        if let start = openLine, !lines.isEmpty {
            blocks.append(FencedCodeBlock(openLine: start, closeLine: nil, endLine: lines.count - 1, language: openLanguage))
        }
        return blocks
    }

    /// Lines strictly outside the edited UTF-16 range share identical bytes; matching shifted ranges
    /// plus surrounding fence-boundary parity guarantees identical styling to a full restyle.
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
            prev2: index >= 2 ? FenceParity(lines[index - 2].kind) : .other,
            prev: index >= 1 ? FenceParity(lines[index - 1].kind) : .other,
            current: FenceParity(lines[index].kind),
            next: index + 1 < lines.count ? FenceParity(lines[index + 1].kind) : .other
        )
    }

    /// Resets `typingAttributes` to visible ink with matching paragraph metrics so typing next to
    /// hidden syntax markers never produces clear text or mismatched line height.
    private func updateTypingAttributes(
        in textView: ScratchpadTextView,
        activeLines: ClosedRange<Int>,
        styles: ScratchpadStylePalette
    ) {
        guard parsedLines.indices.contains(activeLines.lowerBound) else {
            textView.typingAttributes = styles.bodyAttributes
            return
        }
        switch parsedLines[activeLines.lowerBound].kind {
        case let .heading(level, _):
            textView.typingAttributes = styles.headingAttributes(level: level)
        case .codeFence:
            textView.typingAttributes = styles.codeFenceAttributes
        case .codeBlockLine:
            textView.typingAttributes = styles.codeBlockAttributes
        case .blockquote:
            textView.typingAttributes = styles.blockquoteAttributes
        case .paragraph, .task, .bullet, .ordered:
            textView.typingAttributes = styles.bodyAttributes
        }
    }
}
