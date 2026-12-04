// Live Markdown attribute styling, incremental diffing, and fenced-block tracking for `ScratchpadTextView`.
//
// Encapsulates parsing and attribute-update state privately inside `ScratchpadStyler`, delegating
// viewport-scoped geometry caching and Retina vector drawing to `ScratchpadViewportRenderer` via
// immutable document snapshots. Normal edits diff against the previous parse with 3-line fence
// context parity so unchanged lines keep their `NSTextStorage` attributes untouched, caret moves
// never re-parse, and every styling pass stays strictly O(N) on valid `<= 512 KiB` documents.

import AppKit

/// Immutable document snapshot passed from `ScratchpadStyler` to `ScratchpadViewportRenderer`.
struct ScratchpadViewportDocument {
    let parsedLines: [MarkdownSyntax.LineInfo]
    let codeBlocks: [ScratchpadStyler.FencedCodeBlock]
    let activeLines: ClosedRange<Int>?
    let hasTasks: Bool
    let hasBlockquotes: Bool
    let hasInlineCode: Bool

    static let empty = ScratchpadViewportDocument(
        parsedLines: [],
        codeBlocks: [],
        activeLines: nil,
        hasTasks: false,
        hasBlockquotes: false,
        hasInlineCode: false
    )
}

/// Private styling and active-line reveal collaborator for `ScratchpadTextView`.
final class ScratchpadStyler {
    /// Cached geometry for one rendered task checkbox in view coordinates.
    struct CheckboxTarget {
        let lineIndex: Int
        let boxRect: NSRect
        let hitRect: NSRect
        let checked: Bool
    }

    /// Visible line span of a fenced code block after accounting for active-line fence expansion.
    struct VisibleCodeSpan {
        let startLine: Int
        let endLine: Int
        let openActive: Bool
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

        /// Single source of truth for which lines of this fenced block are currently expanded on screen.
        func visibleSpan(activeLines: ClosedRange<Int>?) -> VisibleCodeSpan {
            let openActive = activeLines?.contains(openLine) ?? false
            let closeActive = closeLine.map { activeLines?.contains($0) ?? false } ?? false
            let visibleStart = (openActive || !hasBodyLines) ? openLine : openLine + 1
            let visibleEnd: Int = if let close = closeLine {
                (closeActive || !hasBodyLines) ? close : max(visibleStart, close - 1)
            } else {
                endLine
            }
            return VisibleCodeSpan(startLine: visibleStart, endLine: visibleEnd, openActive: openActive)
        }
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
                self = fence.isOpening ? .openingFence(fence.backtickCount) : .closingFence(fence.backtickCount)
            case .codeBlockLine:
                self = .codeBlockLine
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

    private let renderer = ScratchpadViewportRenderer()
    private var parsedLines: [MarkdownSyntax.LineInfo] = []
    private var codeBlocks: [FencedCodeBlock] = []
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

    /// Marks cached viewport drawing geometry dirty after container-width changes.
    func invalidateGeometry() {
        renderer.invalidateGeometry()
    }

    /// Returns the checkbox target whose hit rect contains `point`, rebuilding visible geometry only if dirty.
    func checkboxTarget(in textView: ScratchpadTextView, at point: NSPoint) -> CheckboxTarget? {
        renderer.checkboxTarget(in: textView, at: point)
    }

    /// Draws cached visible code block cards, language badges, inline code pills, and blockquote bars.
    func drawBackground(in textView: ScratchpadTextView, dirtyRect: NSRect) {
        renderer.drawBackground(in: textView, dirtyRect: dirtyRect)
    }

    /// Draws cached visible vector checkboxes intersecting `dirtyRect` with zero work on cursor blinks.
    func drawOverlay(in textView: ScratchpadTextView, dirtyRect: NSRect) {
        renderer.drawOverlay(in: textView, dirtyRect: dirtyRect)
    }

    #if DEBUG
        /// Read-only snapshot of cached styling geometry exposed strictly to isolated debug dogfood runs.
        typealias DebugGeometrySnapshot = ScratchpadViewportRenderer.DebugGeometrySnapshot

        /// Rebuilds visible geometry if dirty and returns the live rects used by `drawBackground` / `drawOverlay`.
        func debugGeometrySnapshot(in textView: ScratchpadTextView) -> DebugGeometrySnapshot {
            renderer.debugGeometrySnapshot(in: textView)
        }
    #endif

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
        hasBlockquotes = lines.contains { Self.isBlockquote($0.kind) }
        hasInlineCode = lines.contains { line in line.inlineSpans.contains { $0.kind == .inlineCode } }

        let styles = ScratchpadStylePalette.shared
        withRestyleTransaction(in: textView, storage: storage) {
            guard storage.length > 0 else { return }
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

        updateTypingAttributes(in: textView, activeLines: activeLines, styles: styles)
        publishViewportSnapshot(to: textView)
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
        withRestyleTransaction(in: textView, storage: storage) {
            for index in changed {
                restyleLine(at: index, isActive: activeLines.contains(index), in: storage, styles: styles)
            }
        }
        publishViewportSnapshot(to: textView)
        return nil
    }

    private func withRestyleTransaction(
        in textView: ScratchpadTextView,
        storage: NSTextStorage,
        _ work: () -> Void
    ) {
        textView.undoManager?.disableUndoRegistration()
        storage.beginEditing()
        work()
        storage.endEditing()
        textView.undoManager?.enableUndoRegistration()
    }

    private func publishViewportSnapshot(to textView: ScratchpadTextView) {
        renderer.updateDocument(ScratchpadViewportDocument(
            parsedLines: parsedLines,
            codeBlocks: codeBlocks,
            activeLines: lastActiveLines,
            hasTasks: lastTaskSummary.total > 0,
            hasBlockquotes: hasBlockquotes,
            hasInlineCode: hasInlineCode
        ))
        textView.needsDisplay = true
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
        let neighbor = fence.isOpening ? index + 1 : index - 1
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

        guard line.range.length > 0 else {
            if fullRange.length > 0, case .codeBlockLine = line.kind {
                storage.addAttributes(styles.codeBlockAttributes, range: fullRange)
                storage.addAttribute(.paragraphStyle, value: styles.codeBodyParagraph(for: codeBodyRole(at: index)), range: fullRange)
            }
            return
        }

        switch line.kind {
        case .paragraph:
            break
        case let .heading(level, markerRange):
            storage.addAttributes(styles.headingAttributes(level: level), range: fullRange)
            styleSyntaxRange(markerRange, isActive: isActive, to: storage, styles: styles)
        case let .task(task):
            applyListHangingIndent(kind: .task, indentRange: task.indentRange, fullRange: fullRange, to: storage, styles: styles)
            styleTaskMarker(task.markerRange, to: storage, styles: styles)
            if task.checked, task.bodyRange.length > 0 {
                storage.addAttributes(styles.completedTaskAttributes, range: task.bodyRange)
            }
        case let .bullet(indentRange, markerRange, marker):
            applyListHangingIndent(kind: .bullet(marker), indentRange: indentRange, fullRange: fullRange, to: storage, styles: styles)
            storage.addAttribute(.foregroundColor, value: styles.syntaxMutedColor, range: markerRange)
        case let .ordered(indentRange, markerRange, _):
            let digits = max(1, markerRange.length - MarkdownSyntax.Token.doubleMarkerLength)
            applyListHangingIndent(kind: .ordered(digitCount: digits), indentRange: indentRange, fullRange: fullRange, to: storage, styles: styles)
            storage.addAttributes(styles.orderedMarkerAttributes, range: markerRange)
        case let .blockquote(markerRange):
            storage.addAttributes(styles.blockquoteAttributes, range: fullRange)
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

    private func applyListHangingIndent(
        kind: ScratchpadStylePalette.ListKind,
        indentRange: NSRange,
        fullRange: NSRange,
        to storage: NSTextStorage,
        styles: ScratchpadStylePalette
    ) {
        let clampedLen = min(indentRange.length, ScratchpadTokens.Editor.maxHangingIndentSpaces)
        if clampedLen > 0 {
            storage.addAttribute(.font, value: styles.indentSpaceFont, range: NSRange(location: indentRange.location, length: clampedLen))
        }
        let visualWidth = MarkdownSyntax.visualIndentWidth(in: storage.string as NSString, range: indentRange)
        let hanging = styles.hangingIndent(kind: kind, indentWidth: visualWidth)
        storage.addAttribute(.paragraphStyle, value: hanging, range: fullRange)
    }

    /// Styles opening and closing code fences in O(1) using immediate neighbor lines so large
    /// fenced documents never degrade into quadratic scans on `@MainActor`.
    private func applyCodeFenceStyle(
        at index: Int,
        fence: MarkdownSyntax.CodeFence,
        isActive: Bool,
        to storage: NSTextStorage,
        styles: ScratchpadStylePalette
    ) {
        let line = parsedLines[index]
        let fullRange = line.fullRange.clamped(toUTF16Length: storage.length)
        let blockHasBody = fenceBlockHasBody(at: index, isOpening: fence.isOpening)
        if isActive || !blockHasBody {
            storage.addAttributes(styles.codeFenceAttributes, range: line.range)
            let role: ScratchpadStylePalette.CodeBodyRole
            if fence.isOpening {
                let hasFollowingLine = index + 1 < parsedLines.count && !isNonCodeLine(at: index + 1)
                role = hasFollowingLine ? .first : .single
            } else {
                role = .last
            }
            storage.addAttribute(.paragraphStyle, value: styles.codeBodyParagraph(for: role), range: fullRange)
        } else {
            storage.addAttributes(styles.collapsedSyntaxAttributes, range: fullRange)
            storage.addAttribute(.paragraphStyle, value: styles.collapsedFenceParagraph, range: fullRange)
        }
    }

    private func fenceBlockHasBody(at index: Int, isOpening: Bool) -> Bool {
        let neighbor = isOpening ? index + 1 : index - 1
        guard parsedLines.indices.contains(neighbor) else { return false }
        if case .codeBlockLine = parsedLines[neighbor].kind {
            return true
        }
        return false
    }

    private func isNonCodeLine(at index: Int) -> Bool {
        switch parsedLines[index].kind {
        case .codeBlockLine:
            false
        case let .codeFence(fence):
            fence.isOpening
        case .paragraph, .heading, .task, .bullet, .ordered, .blockquote:
            true
        }
    }

    private func codeBodyRole(at index: Int) -> ScratchpadStylePalette.CodeBodyRole {
        let isFirstVisible: Bool = {
            guard index > 0, case let .codeFence(fence) = parsedLines[index - 1].kind, fence.isOpening else {
                return false
            }
            return !(lastActiveLines?.contains(index - 1) ?? false)
        }()
        let isLastVisible: Bool = {
            guard index + 1 < parsedLines.count else { return true }
            guard case let .codeFence(fence) = parsedLines[index + 1].kind, !fence.isOpening else {
                return false
            }
            return !(lastActiveLines?.contains(index + 1) ?? false)
        }()
        switch (isFirstVisible, isLastVisible) {
        case (true, true): return .single
        case (true, false): return .first
        case (false, true): return .last
        case (false, false): return .middle
        }
    }

    private func styleTaskMarker(_ markerRange: NSRange, to storage: NSTextStorage, styles: ScratchpadStylePalette) {
        storage.addAttributes(styles.hiddenTaskMarkerAttributes, range: markerRange)
        // Keep the trailing space of `- [ ] ` in `bodyFont` so empty task lines preserve full body
        // caret height and advance width matches `ListPrefixMetrics.taskMarkerAdvance` with zero drift.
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
                switch fence {
                case let .opening(_, languageRange):
                    openLine = index
                    let start = languageRange.location
                    let end = NSMaxRange(languageRange)
                    openLanguage = end > start ? String(decoding: units[start ..< end], as: UTF16.self) : ""
                case .closing:
                    if let start = openLine {
                        blocks.append(FencedCodeBlock(openLine: start, closeLine: index, endLine: index, language: openLanguage))
                        openLine = nil
                        openLanguage = ""
                    }
                }
            }
        }
        if let start = openLine, !lines.isEmpty {
            blocks.append(FencedCodeBlock(openLine: start, closeLine: nil, endLine: lines.count - 1, language: openLanguage))
        }
        return blocks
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
