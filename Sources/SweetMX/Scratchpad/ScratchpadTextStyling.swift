// Live Markdown attribute styling, custom Retina drawing, and viewport-scoped TextKit 1 geometry.
//
// Encapsulates all styling and geometry state inside `ScratchpadStyler` (held privately by
// `ScratchpadTextView`). Normal edits diff against the previous parse so unchanged prefix and
// shifted suffix lines keep their `NSTextStorage` attributes untouched, caret moves never
// re-parse, `ScratchpadStylePalette` avoids per-keystroke allocations, and checkbox/code/blockquote
// rects are computed strictly for the visible viewport on TextKit 1 (`NSLayoutManager`, selected
// unconditionally by AppKit because `ScratchpadTextView` overrides `draw(_:)` for checkboxes).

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

    private enum FenceParity {
        case codeFence
        case codeBlockLine
        case other

        init(_ kind: MarkdownSyntax.LineKind) {
            switch kind {
            case .codeFence: self = .codeFence
            case .codeBlockLine: self = .codeBlockLine
            case .paragraph, .heading, .task, .bullet, .ordered, .blockquote: self = .other
            }
        }
    }

    private struct CodeBlockSlice {
        let startIndex: Int
        let endIndex: Int
        let lineRange: ClosedRange<Int>
        let viewport: NSRect
    }

    private var parsedLines: [MarkdownSyntax.LineInfo] = []
    private var lastTaskSummary = MarkdownSyntax.TaskSummary(completed: 0, total: 0, clearable: 0)
    private var checkboxTargets: [CheckboxTarget] = []
    private var codeBlockRects: [NSRect] = []
    private var blockquoteBarRects: [NSRect] = []
    private var hasCodeBlocks = false
    private var hasBlockquotes = false
    private var lastActiveLines: ClosedRange<Int>?
    private var isApplyingStyles = false
    private var restyleState: RestyleState = .pending(nil)
    private var geometryDirty = true
    private var lastLayoutWidth: CGFloat = 0
    private var lastViewportRect: NSRect = .null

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
        lastTaskSummary = summary
        lastActiveLines = activeLines
        hasCodeBlocks = lines.contains { Self.isCodeLine($0.kind) }
        hasBlockquotes = lines.contains { Self.isBlockquote($0.kind) }

        let styles = ScratchpadStylePalette.shared
        textView.undoManager?.disableUndoRegistration()
        storage.beginEditing()
        if storage.length > 0 {
            if forceFull {
                storage.setAttributes(styles.bodyAttributes, range: NSRange(location: 0, length: storage.length))
                for (index, line) in lines.enumerated() {
                    applyLineStyle(line, isActive: activeLines.contains(index), to: storage, styles: styles)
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
    ///
    /// Skips work when a character edit is pending so `textDidChange` performs a single incremental
    /// pass instead of racing ahead with a duplicate full restyle. Returns a refreshed `TaskSummary`
    /// only when a deferred IME or fallback restyle ran so `Coordinator` can sync the model.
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

        textView.undoManager?.disableUndoRegistration()
        storage.beginEditing()
        if let previousLines {
            for index in previousLines where !activeLines.contains(index) {
                restyleLine(at: index, isActive: false, in: storage, styles: styles)
            }
        }
        for index in activeLines where !(previousLines?.contains(index) ?? false) {
            restyleLine(at: index, isActive: true, in: storage, styles: styles)
        }
        storage.endEditing()
        textView.undoManager?.enableUndoRegistration()

        geometryDirty = true
        textView.needsDisplay = true
        return nil
    }

    /// Returns the checkbox target whose hit rect contains `point`, rebuilding visible geometry only if dirty.
    func checkboxTarget(in textView: ScratchpadTextView, at point: NSPoint) -> CheckboxTarget? {
        guard lastTaskSummary.total > 0 else { return nil }
        ensureGeometry(in: textView)
        return checkboxTargets.first { $0.hitRect.contains(point) }
    }

    /// Draws cached visible code block cards and blockquote accent bars intersecting `dirtyRect`.
    func drawBackground(in textView: ScratchpadTextView, dirtyRect: NSRect) {
        guard hasCodeBlocks || hasBlockquotes else { return }
        ensureGeometry(in: textView)
        let styles = ScratchpadStylePalette.shared

        if !codeBlockRects.isEmpty {
            let radius = ScratchpadTokens.Editor.codeBlockCornerRadius
            for cardRect in codeBlockRects where cardRect.intersects(dirtyRect) {
                let path = NSBezierPath(roundedRect: cardRect, xRadius: radius, yRadius: radius)
                styles.codeBlockBackground.setFill()
                path.fill()
                styles.codeBlockBorder.setStroke()
                path.lineWidth = DesignTokens.Metrics.hairline
                path.stroke()
            }
        }

        if !blockquoteBarRects.isEmpty {
            let radius = ScratchpadTokens.Editor.blockquoteBarWidth * ScratchpadTokens.Editor.halfFactor
            styles.blockquoteBar.setFill()
            for barRect in blockquoteBarRects where barRect.intersects(dirtyRect) {
                NSBezierPath(roundedRect: barRect, xRadius: radius, yRadius: radius).fill()
            }
        }
    }

    /// Draws cached visible vector checkboxes intersecting `dirtyRect` with zero work on cursor blinks.
    func drawOverlay(in textView: ScratchpadTextView, dirtyRect: NSRect) {
        guard lastTaskSummary.total > 0 else { return }
        ensureGeometry(in: textView)
        guard !checkboxTargets.isEmpty else { return }

        let styles = ScratchpadStylePalette.shared
        let radius = ScratchpadTokens.Editor.checkboxCornerRadius
        let accent = styles.editorAccent
        let strokeColor = styles.checkboxStroke
        let checkmarkColor = styles.checkboxCheckmark

        for target in checkboxTargets where target.boxRect.intersects(dirtyRect) {
            let box = target.boxRect
            let path = NSBezierPath(roundedRect: box, xRadius: radius, yRadius: radius)
            if target.checked {
                accent.setFill()
                path.fill()
                drawCheckmark(in: box, color: checkmarkColor)
            } else {
                strokeColor.setStroke()
                path.lineWidth = ScratchpadTokens.Editor.checkboxLineWidth
                path.stroke()
            }
        }
    }

    // MARK: - Incremental Diff & Line Styling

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
              Self.sameUneditedLine(previousLines[prefixCount], newLines[prefixCount], delta: 0)
        {
            prefixCount += 1
        }

        var suffixCount = 0
        let remaining = min(previousLines.count - prefixCount, newLines.count - prefixCount)
        while suffixCount < remaining {
            let oldIdx = previousLines.count - 1 - suffixCount
            let newIdx = newLines.count - 1 - suffixCount
            guard newLines[newIdx].range.location >= editEnd,
                  Self.sameUneditedLine(previousLines[oldIdx], newLines[newIdx], delta: diff.edit.delta)
            else { break }
            suffixCount += 1
        }

        let dirtyRange = prefixCount ..< (newLines.count - suffixCount)
        for index in dirtyRange {
            restyleLine(at: index, isActive: diff.newActive.contains(index), in: storage, styles: styles)
        }

        let lineCountDelta = newLines.count - previousLines.count
        if let previousActive = diff.previousActive {
            for oldIdx in previousActive {
                let mapped = oldIdx < prefixCount ? oldIdx : (oldIdx >= previousLines.count - suffixCount ? oldIdx + lineCountDelta : -1)
                if mapped >= 0, !dirtyRange.contains(mapped), !diff.newActive.contains(mapped) {
                    restyleLine(at: mapped, isActive: false, in: storage, styles: styles)
                }
            }
        }
        for newIdx in diff.newActive where !dirtyRange.contains(newIdx) {
            let oldIdx = newIdx < prefixCount ? newIdx : newIdx - lineCountDelta
            if !(diff.previousActive?.contains(oldIdx) ?? false) {
                restyleLine(at: newIdx, isActive: true, in: storage, styles: styles)
            }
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
        applyLineStyle(line, isActive: isActive, to: storage, styles: styles)
    }

    private func applyLineStyle(
        _ line: MarkdownSyntax.LineInfo,
        isActive: Bool,
        to storage: NSTextStorage,
        styles: ScratchpadStylePalette
    ) {
        let fullRange = line.fullRange.clamped(toUTF16Length: storage.length)
        guard line.range.length > 0 else {
            if fullRange.length > 0, case .codeBlockLine = line.kind {
                storage.addAttributes(styles.codeBlockAttributes, range: fullRange)
            }
            return
        }
        switch line.kind {
        case .paragraph:
            storage.addAttribute(.paragraphStyle, value: styles.bodyParagraph, range: fullRange)
        case let .heading(level, markerRange):
            storage.addAttributes(styles.headingAttributes(level: level), range: line.range)
            storage.addAttribute(.paragraphStyle, value: styles.headingParagraph(level: level), range: fullRange)
            styleSyntaxRange(markerRange, isActive: isActive, to: storage, styles: styles)
        case let .task(task):
            let hanging = styles.hangingIndent(kind: .task, indentLength: task.indentRange.length)
            storage.addAttribute(.paragraphStyle, value: hanging, range: fullRange)
            styleTaskMarker(task.markerRange, to: storage, styles: styles)
            if task.checked, task.bodyRange.length > 0 {
                storage.addAttributes(styles.completedTaskAttributes, range: task.bodyRange)
            }
        case let .bullet(indentRange, markerRange):
            let hanging = styles.hangingIndent(kind: .bullet, indentLength: indentRange.length)
            storage.addAttribute(.paragraphStyle, value: hanging, range: fullRange)
            storage.addAttribute(.foregroundColor, value: styles.syntaxMutedColor, range: markerRange)
        case let .ordered(indentRange, markerRange, _):
            let hanging = styles.hangingIndent(kind: .ordered, indentLength: indentRange.length)
            storage.addAttribute(.paragraphStyle, value: hanging, range: fullRange)
            storage.addAttribute(.foregroundColor, value: styles.syntaxMutedColor, range: markerRange)
        case let .blockquote(markerRange):
            storage.addAttributes(styles.blockquoteAttributes, range: line.range)
            storage.addAttribute(.paragraphStyle, value: styles.blockquoteParagraph, range: fullRange)
            styleSyntaxRange(markerRange, isActive: isActive, to: storage, styles: styles)
        case .codeFence:
            storage.addAttributes(styles.codeFenceAttributes, range: line.range)
            storage.addAttribute(.paragraphStyle, value: styles.codeParagraph, range: fullRange)
        case .codeBlockLine:
            storage.addAttributes(styles.codeBlockAttributes, range: line.range)
            storage.addAttribute(.paragraphStyle, value: styles.codeParagraph, range: fullRange)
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

    private func styleTaskMarker(_ markerRange: NSRange, to storage: NSTextStorage, styles: ScratchpadStylePalette) {
        // Hide the raw `- [ ] ` / `- [x] ` glyphs behind our vector checkbox with a fixed-pitch font so
        // toggling never shifts the body text horizontally. Keep the final space at body font height so
        // empty task lines preserve full line height.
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
            storage.addAttributes(
                styles.emphasisAttributes(bold: span.kind == .bold, for: context.lineKind),
                range: span.contentRange
            )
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

    private static func isCodeLine(_ kind: MarkdownSyntax.LineKind) -> Bool {
        switch kind {
        case .codeFence, .codeBlockLine: true
        default: false
        }
    }

    private static func isBlockquote(_ kind: MarkdownSyntax.LineKind) -> Bool {
        if case .blockquote = kind {
            return true
        }
        return false
    }

    /// Lines strictly outside the edited UTF-16 range share identical bytes; because `MarkdownSyntax.parse`
    /// carries only fenced-code state across lines, matching shifted ranges and 3-state fence parity
    /// guarantees identical styling without mirroring the full AST.
    private static func sameUneditedLine(
        _ old: MarkdownSyntax.LineInfo,
        _ new: MarkdownSyntax.LineInfo,
        delta: Int
    ) -> Bool {
        old.range.location + delta == new.range.location
            && old.range.length == new.range.length
            && old.fullRange.location + delta == new.fullRange.location
            && old.fullRange.length == new.fullRange.length
            && FenceParity(old.kind) == FenceParity(new.kind)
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

    // MARK: - Viewport-Scoped Geometry & TextKit 1 Queries

    private func ensureGeometry(in textView: ScratchpadTextView) {
        let viewport = textView.visibleRect
        guard geometryDirty || textView.bounds.width != lastLayoutWidth || viewport != lastViewportRect else {
            return
        }
        geometryDirty = false
        lastLayoutWidth = textView.bounds.width
        lastViewportRect = viewport

        guard let lineRange = visibleLineRange(in: textView, viewport: viewport) else {
            checkboxTargets = []
            codeBlockRects = []
            blockquoteBarRects = []
            return
        }
        rebuildCheckboxTargets(in: textView, lineRange: lineRange)
        rebuildCodeBlockRects(in: textView, lineRange: lineRange, viewport: viewport)
        rebuildBlockquoteBarRects(in: textView, lineRange: lineRange)
    }

    /// Resolves the line slice intersecting `viewport`, returning `nil` when empty or overscrolled
    /// so offscreen pages are never forced through layout.
    private func visibleLineRange(in textView: ScratchpadTextView, viewport: NSRect) -> ClosedRange<Int>? {
        guard !parsedLines.isEmpty,
              !viewport.isEmpty,
              let layoutManager = textView.layoutManager,
              let textContainer = textView.textContainer
        else { return nil }
        let origin = textView.textContainerOrigin
        let containerRect = viewport.offsetBy(dx: -origin.x, dy: -origin.y)
        let glyphRange = layoutManager.glyphRange(forBoundingRect: containerRect, in: textContainer)
        guard glyphRange.length > 0 else { return nil }
        let charRange = layoutManager.characterRange(forGlyphRange: glyphRange, actualGlyphRange: nil)
        let range = MarkdownSyntax.lineRange(in: parsedLines, forUTF16Selection: charRange)
        let textLength = (textView.string as NSString).length
        let lastIndex = parsedLines.count - 1
        if NSMaxRange(charRange) == textLength,
           range.upperBound + 1 == lastIndex,
           parsedLines[lastIndex].fullRange.length == 0
        {
            let extraRect = layoutManager.extraLineFragmentRect
            if !extraRect.isNull, !extraRect.isEmpty, extraRect.intersects(containerRect) {
                return range.lowerBound ... lastIndex
            }
        }
        return range
    }

    private func rebuildCheckboxTargets(in textView: ScratchpadTextView, lineRange: ClosedRange<Int>) {
        guard lastTaskSummary.total > 0 else {
            checkboxTargets = []
            return
        }
        var targets: [CheckboxTarget] = []
        let side = ScratchpadTokens.Editor.checkboxSide
        let pad = ScratchpadTokens.Editor.checkboxHitPadding
        let half = ScratchpadTokens.Editor.halfFactor

        for index in lineRange {
            guard case let .task(task) = parsedLines[index].kind,
                  let markerRect = textKit1Rect(in: textView, forUTF16Range: task.markerRange, useLineFragments: false)
            else { continue }
            let boxX = floor(markerRect.minX + ScratchpadTokens.Editor.checkboxOffsetX)
            let boxY = floor(markerRect.minY + (markerRect.height - side) * half - ScratchpadTokens.Editor.checkboxOpticalShiftY)
            let boxRect = NSRect(x: boxX, y: boxY, width: side, height: side)
            let hitRect = boxRect.union(markerRect).insetBy(dx: -pad, dy: -pad)
            targets.append(CheckboxTarget(lineIndex: index, boxRect: boxRect, hitRect: hitRect, checked: task.checked))
        }
        checkboxTargets = targets
    }

    private func rebuildCodeBlockRects(
        in textView: ScratchpadTextView,
        lineRange: ClosedRange<Int>,
        viewport: NSRect
    ) {
        guard hasCodeBlocks else {
            codeBlockRects = []
            return
        }
        var rects: [NSRect] = []
        var blockStart: Int?
        for index in lineRange {
            let isCode = Self.isCodeLine(parsedLines[index].kind)
            if isCode, blockStart == nil {
                blockStart = index
            } else if !isCode, let start = blockStart {
                let slice = CodeBlockSlice(startIndex: start, endIndex: index - 1, lineRange: lineRange, viewport: viewport)
                if let rect = makeCodeBlockCardRect(slice, in: textView) {
                    rects.append(rect)
                }
                blockStart = nil
            }
        }
        if let start = blockStart {
            let slice = CodeBlockSlice(startIndex: start, endIndex: lineRange.upperBound, lineRange: lineRange, viewport: viewport)
            if let rect = makeCodeBlockCardRect(slice, in: textView) {
                rects.append(rect)
            }
        }
        codeBlockRects = rects
    }

    /// Computes a fenced code card using at most two single-line TextKit queries, clamping edges
    /// past `viewport` when a tall code block continues offscreen so hidden lines are never laid out.
    private func makeCodeBlockCardRect(_ slice: CodeBlockSlice, in textView: ScratchpadTextView) -> NSRect? {
        let insetX = ScratchpadTokens.Editor.codeBlockHorizontalInset
        let insetY = ScratchpadTokens.Editor.codeBlockVerticalInset
        let radius = ScratchpadTokens.Editor.codeBlockCornerRadius
        let pair = ScratchpadTokens.Editor.pairFactor

        let continuesAbove = slice.startIndex == slice.lineRange.lowerBound
            && slice.startIndex > 0
            && Self.isCodeLine(parsedLines[slice.startIndex - 1].kind)
        let continuesBelow = slice.endIndex == slice.lineRange.upperBound
            && slice.endIndex + 1 < parsedLines.count
            && Self.isCodeLine(parsedLines[slice.endIndex + 1].kind)

        let topRect = continuesAbove ? nil : singleLineFragmentRect(in: textView, at: slice.startIndex)
        let topY: CGFloat
        if continuesAbove {
            topY = slice.viewport.minY - radius - insetY
        } else if let topRect {
            topY = topRect.minY - insetY
        } else {
            return nil
        }

        let bottomY: CGFloat
        if continuesBelow {
            bottomY = slice.viewport.maxY + radius + insetY
        } else if let bottom = resolveCodeBlockBottom(slice, topRect: topRect, in: textView) {
            let trailingSpacing = trailingParagraphSpacing(
                for: parsedLines[bottom.index],
                style: ScratchpadStylePalette.shared.codeParagraph
            )
            bottomY = bottom.rect.maxY - trailingSpacing + insetY
        } else {
            return nil
        }

        guard bottomY > topY else { return nil }
        let fullWidth = max(0, textView.bounds.width - textView.textContainerInset.width * pair + insetX * pair)
        return NSRect(
            x: textView.textContainerInset.width - insetX,
            y: topY,
            width: fullWidth,
            height: bottomY - topY
        )
    }

    private func resolveCodeBlockBottom(
        _ slice: CodeBlockSlice,
        topRect: NSRect?,
        in textView: ScratchpadTextView
    ) -> (index: Int, rect: NSRect)? {
        if slice.endIndex == slice.startIndex, let topRect {
            return (slice.startIndex, topRect)
        }
        if let bottomRect = singleLineFragmentRect(in: textView, at: slice.endIndex) {
            return (slice.endIndex, bottomRect)
        }
        return topRect.map { (slice.startIndex, $0) }
    }

    /// Returns the trailing line and paragraph spacing TextKit 1 embeds into a newline-terminated line fragment.
    private func trailingParagraphSpacing(for line: MarkdownSyntax.LineInfo, style: NSParagraphStyle) -> CGFloat {
        line.fullRange.length > line.range.length ? (style.lineSpacing + style.paragraphSpacing) : 0
    }

    private func rebuildBlockquoteBarRects(in textView: ScratchpadTextView, lineRange: ClosedRange<Int>) {
        guard hasBlockquotes else {
            blockquoteBarRects = []
            return
        }
        let barWidth = ScratchpadTokens.Editor.blockquoteBarWidth
        let leadingOffset = ScratchpadTokens.Editor.blockquoteBarLeadingOffset
        let insetY = ScratchpadTokens.Editor.blockquoteBarVerticalInset
        let pair = ScratchpadTokens.Editor.pairFactor
        let quoteStyle = ScratchpadStylePalette.shared.blockquoteParagraph
        var rects: [NSRect] = []

        for index in lineRange {
            let line = parsedLines[index]
            guard Self.isBlockquote(line.kind),
                  let lineRect = textKit1Rect(in: textView, forUTF16Range: line.range, useLineFragments: true)
            else { continue }
            let continuesBelow = index + 1 < parsedLines.count && Self.isBlockquote(parsedLines[index + 1].kind)
            let trailingTrim = continuesBelow ? 0 : trailingParagraphSpacing(for: line, style: quoteStyle)
            rects.append(NSRect(
                x: textView.textContainerOrigin.x + leadingOffset,
                y: lineRect.minY + insetY,
                width: barWidth,
                height: max(barWidth, lineRect.height - trailingTrim - insetY * pair)
            ))
        }
        blockquoteBarRects = rects
    }

    private func drawCheckmark(in box: NSRect, color: NSColor) {
        let check = NSBezierPath()
        check.move(to: NSPoint(
            x: box.minX + box.width * ScratchpadTokens.Editor.checkmarkStartXFraction,
            y: box.minY + box.height * ScratchpadTokens.Editor.checkmarkStartYFraction
        ))
        check.line(to: NSPoint(
            x: box.minX + box.width * ScratchpadTokens.Editor.checkmarkMidXFraction,
            y: box.minY + box.height * ScratchpadTokens.Editor.checkmarkMidYFraction
        ))
        check.line(to: NSPoint(
            x: box.minX + box.width * ScratchpadTokens.Editor.checkmarkEndXFraction,
            y: box.minY + box.height * ScratchpadTokens.Editor.checkmarkEndYFraction
        ))
        check.lineWidth = ScratchpadTokens.Editor.checkmarkStrokeWidth
        check.lineCapStyle = .round
        check.lineJoinStyle = .round
        color.setStroke()
        check.stroke()
    }

    private func singleLineFragmentRect(in textView: ScratchpadTextView, at lineIndex: Int) -> NSRect? {
        let line = parsedLines[lineIndex]
        let queryRange = line.range.length > 0 ? line.range : line.fullRange
        if queryRange.length > 0 {
            return textKit1Rect(in: textView, forUTF16Range: queryRange, useLineFragments: true)
        }
        guard let layoutManager = textView.layoutManager else { return nil }
        let extraRect = layoutManager.extraLineFragmentRect
        guard !extraRect.isNull, !extraRect.isEmpty else { return nil }
        let origin = textView.textContainerOrigin
        return extraRect.offsetBy(dx: origin.x, dy: origin.y)
    }

    /// Range-scoped TextKit 1 lookup used for visible checkboxes, code cards, and blockquote bars.
    private func textKit1Rect(in textView: ScratchpadTextView, forUTF16Range range: NSRange, useLineFragments: Bool) -> NSRect? {
        guard let layoutManager = textView.layoutManager, let textContainer = textView.textContainer else { return nil }
        let safeRange = range.clamped(toUTF16Length: (textView.string as NSString).length)
        layoutManager.ensureLayout(forCharacterRange: safeRange)
        let glyphRange = layoutManager.glyphRange(forCharacterRange: safeRange, actualCharacterRange: nil)
        guard glyphRange.length > 0 else { return nil }

        let rect: NSRect
        if useLineFragments {
            var unionRect = NSRect.null
            layoutManager.enumerateLineFragments(forGlyphRange: glyphRange) { lineRect, _, _, _, _ in
                unionRect = unionRect.union(lineRect)
            }
            rect = unionRect
        } else {
            rect = layoutManager.boundingRect(forGlyphRange: glyphRange, in: textContainer)
        }
        guard !rect.isNull, !rect.isEmpty else { return nil }
        let origin = textView.textContainerOrigin
        return rect.offsetBy(dx: origin.x, dy: origin.y)
    }

    #if DEBUG
        /// Read-only snapshot of cached styling geometry exposed strictly to isolated debug dogfood runs.
        struct DebugGeometrySnapshot {
            let parsedLines: [MarkdownSyntax.LineInfo]
            let checkboxTargets: [CheckboxTarget]
            let codeBlockRects: [NSRect]
            let blockquoteBarRects: [NSRect]
            let activeLines: ClosedRange<Int>?
        }

        /// Rebuilds visible geometry if dirty and returns the live rects used by `drawBackground` / `drawOverlay`.
        func debugGeometrySnapshot(in textView: ScratchpadTextView) -> DebugGeometrySnapshot {
            ensureGeometry(in: textView)
            return DebugGeometrySnapshot(
                parsedLines: parsedLines,
                checkboxTargets: checkboxTargets,
                codeBlockRects: codeBlockRects,
                blockquoteBarRects: blockquoteBarRects,
                activeLines: lastActiveLines
            )
        }
    #endif
}
