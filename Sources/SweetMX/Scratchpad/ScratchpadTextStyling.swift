// Live Markdown attribute styling, custom Retina drawing, and viewport-scoped TextKit geometry.
//
// Encapsulates all styling and geometry state inside `ScratchpadStyler` (held privately by
// `ScratchpadTextView`). Normal edits diff against the previous parse so unchanged prefix and
// shifted suffix lines keep their `NSTextStorage` attributes untouched, caret moves never
// re-parse, cached palettes avoid per-keystroke allocations, and checkbox/code/blockquote rects
// are computed only for the visible viewport without laying out offscreen pages.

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

    private var parsedLines: [MarkdownSyntax.LineInfo] = []
    private var lastTaskSummary = MarkdownSyntax.TaskSummary(completed: 0, total: 0, clearable: 0)
    private var checkboxTargets: [CheckboxTarget] = []
    private var codeBlockRects: [NSRect] = []
    private var blockquoteBarRects: [NSRect] = []
    private var hasCodeBlocks = false
    private var hasBlockquotes = false
    private var lastActiveLines: ClosedRange<Int>?
    private var isApplyingStyles = false
    private var pendingEdit: PendingEdit?
    private var needsFullRestyle = true
    private var geometryDirty = true
    private var lastLayoutWidth: CGFloat = 0
    private var lastViewportRect: NSRect = .null

    var baseTypingAttributes: [NSAttributedString.Key: Any] {
        ScratchpadStylePalette.shared.bodyAttributes
    }

    /// Records the edited character range from `NSTextStorageDelegate` so `restyleAfterTextChange`
    /// only re-attributes lines touched by the edit (plus any fence/active-line transitions).
    func recordEditedCharacters(range: NSRange, changeInLength delta: Int) {
        if pendingEdit != nil {
            needsFullRestyle = true
            return
        }
        pendingEdit = PendingEdit(range: range, delta: delta)
    }

    /// Marks cached viewport drawing geometry dirty after container-width changes.
    func invalidateGeometry() {
        geometryDirty = true
    }

    /// Parses the document once, updates only changed lines in `NSTextStorage` (or the full buffer
    /// on external reloads) without polluting Undo, and returns the updated `TaskSummary`.
    func restyleAfterTextChange(in textView: ScratchpadTextView, fullRestyle: Bool = false) -> MarkdownSyntax.TaskSummary {
        guard !isApplyingStyles, !textView.hasMarkedText(), let storage = textView.textStorage else {
            return lastTaskSummary
        }

        isApplyingStyles = true
        defer { isApplyingStyles = false }

        let edit = pendingEdit
        let forceFull = fullRestyle || needsFullRestyle || parsedLines.isEmpty || edit == nil
        pendingEdit = nil
        needsFullRestyle = false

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
        hasBlockquotes = lines.contains {
            if case .blockquote = $0.kind {
                return true
            }
            return false
        }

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
    /// Horizontal moves within the same line skip all `NSTextStorage` mutations; vertical moves
    /// restyle only the lines leaving and entering the active range.
    func restyleAfterSelectionChange(in textView: ScratchpadTextView) {
        guard !isApplyingStyles, !textView.hasMarkedText(), let storage = textView.textStorage else { return }
        let expectedLength = parsedLines.last.map { NSMaxRange($0.fullRange) } ?? 0
        guard !parsedLines.isEmpty, expectedLength == storage.length else {
            _ = restyleAfterTextChange(in: textView, fullRestyle: true)
            return
        }

        let activeLines = MarkdownSyntax.lineRange(in: parsedLines, forUTF16Selection: textView.selectedRange())
        let styles = ScratchpadStylePalette.shared
        updateTypingAttributes(in: textView, activeLines: activeLines, styles: styles)
        guard activeLines != lastActiveLines else { return }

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

        if !codeBlockRects.isEmpty {
            let radius = ScratchpadTokens.Editor.codeBlockCornerRadius
            for cardRect in codeBlockRects where cardRect.intersects(dirtyRect) {
                let path = NSBezierPath(roundedRect: cardRect, xRadius: radius, yRadius: radius)
                ScratchpadTokens.Palette.codeBlockBackground.setFill()
                path.fill()
                ScratchpadTokens.Palette.codeBlockBorder.setStroke()
                path.lineWidth = DesignTokens.Metrics.hairline
                path.stroke()
            }
        }

        if !blockquoteBarRects.isEmpty {
            let radius = ScratchpadTokens.Editor.blockquoteBarWidth * ScratchpadTokens.Editor.halfFactor
            ScratchpadTokens.Palette.blockquoteBar.setFill()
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

        let radius = ScratchpadTokens.Editor.checkboxCornerRadius
        let accent = ScratchpadTokens.Palette.editorAccent
        let strokeColor = ScratchpadTokens.Palette.checkboxStroke
        let checkmarkColor = ScratchpadTokens.Palette.checkboxCheckmark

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
              Self.shiftedLineEqual(previousLines[prefixCount], newLines[prefixCount], delta: 0)
        {
            prefixCount += 1
        }

        var suffixCount = 0
        let remaining = min(previousLines.count - prefixCount, newLines.count - prefixCount)
        while suffixCount < remaining {
            let oldIdx = previousLines.count - 1 - suffixCount
            let newIdx = newLines.count - 1 - suffixCount
            guard newLines[newIdx].range.location >= editEnd,
                  Self.shiftedLineEqual(previousLines[oldIdx], newLines[newIdx], delta: diff.edit.delta)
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
        guard line.range.length > 0 else { return }
        let fullRange = line.fullRange.clamped(toUTF16Length: storage.length)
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
        case .bold:
            storage.addAttribute(.font, value: styles.boldFont(for: context.lineKind), range: span.contentRange)
        case .italic:
            storage.addAttribute(.font, value: styles.italicFont(for: context.lineKind), range: span.contentRange)
        case .strikethrough:
            storage.addAttribute(.strikethroughStyle, value: NSUnderlineStyle.single.rawValue, range: span.contentRange)
            storage.addAttribute(.foregroundColor, value: styles.completedColor, range: span.contentRange)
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

    private static func shiftedRangeEqual(_ old: NSRange, _ new: NSRange, delta: Int) -> Bool {
        old.location + delta == new.location && old.length == new.length
    }

    private static func shiftedLineEqual(_ old: MarkdownSyntax.LineInfo, _ new: MarkdownSyntax.LineInfo, delta: Int) -> Bool {
        guard shiftedRangeEqual(old.range, new.range, delta: delta),
              shiftedRangeEqual(old.fullRange, new.fullRange, delta: delta),
              shiftedKindEqual(old.kind, new.kind, delta: delta),
              old.inlineSpans.count == new.inlineSpans.count
        else { return false }
        for index in 0 ..< old.inlineSpans.count {
            let oldSpan = old.inlineSpans[index]
            let newSpan = new.inlineSpans[index]
            guard oldSpan.kind == newSpan.kind,
                  shiftedRangeEqual(oldSpan.fullRange, newSpan.fullRange, delta: delta),
                  shiftedRangeEqual(oldSpan.contentRange, newSpan.contentRange, delta: delta),
                  oldSpan.syntaxRanges.count == newSpan.syntaxRanges.count
            else { return false }
        }
        return true
    }

    private static func shiftedKindEqual(_ old: MarkdownSyntax.LineKind, _ new: MarkdownSyntax.LineKind, delta: Int) -> Bool {
        switch (old, new) {
        case (.paragraph, .paragraph), (.codeFence, .codeFence), (.codeBlockLine, .codeBlockLine):
            true
        case let (.heading(lhsLevel, lhsMarker), .heading(rhsLevel, rhsMarker)):
            lhsLevel == rhsLevel && shiftedRangeEqual(lhsMarker, rhsMarker, delta: delta)
        case let (.task(lhs), .task(rhs)):
            lhs.checked == rhs.checked
                && shiftedRangeEqual(lhs.indentRange, rhs.indentRange, delta: delta)
                && shiftedRangeEqual(lhs.markerRange, rhs.markerRange, delta: delta)
        case let (.bullet(lhsIndent, lhsMarker), .bullet(rhsIndent, rhsMarker)):
            shiftedRangeEqual(lhsIndent, rhsIndent, delta: delta) && shiftedRangeEqual(lhsMarker, rhsMarker, delta: delta)
        case let (.ordered(lhsIndent, lhsMarker, lhsNum), .ordered(rhsIndent, rhsMarker, rhsNum)):
            lhsNum == rhsNum
                && shiftedRangeEqual(lhsIndent, rhsIndent, delta: delta)
                && shiftedRangeEqual(lhsMarker, rhsMarker, delta: delta)
        case let (.blockquote(lhsMarker), .blockquote(rhsMarker)):
            shiftedRangeEqual(lhsMarker, rhsMarker, delta: delta)
        default:
            false
        }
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
        case .codeFence, .codeBlockLine:
            textView.typingAttributes = styles.codeBlockAttributes
        case .blockquote:
            textView.typingAttributes = styles.blockquoteAttributes
        case .paragraph, .task, .bullet, .ordered:
            textView.typingAttributes = styles.bodyAttributes
        }
    }

    // MARK: - Viewport-Scoped Geometry & TextKit Queries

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
        rebuildCodeBlockRects(in: textView, lineRange: lineRange)
        rebuildBlockquoteBarRects(in: textView, lineRange: lineRange)
    }

    /// Resolves the line slice intersecting `viewport` so offscreen pages are never forced through layout.
    private func visibleLineRange(in textView: ScratchpadTextView, viewport: NSRect) -> ClosedRange<Int>? {
        guard !parsedLines.isEmpty else { return nil }
        let fullRange = 0 ... (parsedLines.count - 1)
        if let textLayoutManager = textView.textLayoutManager {
            guard let storage = textView.textContentStorage,
                  let viewportRange = textLayoutManager.textViewportLayoutController.viewportRange
            else { return fullRange }
            let docStart = storage.documentRange.location
            let start = storage.offset(from: docStart, to: viewportRange.location)
            let length = max(0, storage.offset(from: viewportRange.location, to: viewportRange.endLocation))
            return MarkdownSyntax.lineRange(in: parsedLines, forUTF16Selection: NSRange(location: start, length: length))
        }
        guard !viewport.isEmpty,
              let layoutManager = textView.layoutManager,
              let textContainer = textView.textContainer
        else { return fullRange }
        let origin = textView.textContainerOrigin
        let containerRect = viewport.offsetBy(dx: -origin.x, dy: -origin.y)
        let glyphRange = layoutManager.glyphRange(forBoundingRect: containerRect, in: textContainer)
        guard glyphRange.length > 0 else { return fullRange }
        let charRange = layoutManager.characterRange(forGlyphRange: glyphRange, actualGlyphRange: nil)
        return MarkdownSyntax.lineRange(in: parsedLines, forUTF16Selection: charRange)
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
                  let markerRect = boundingRect(in: textView, forUTF16Range: task.markerRange)
            else { continue }
            let boxX = floor(markerRect.minX + ScratchpadTokens.Editor.checkboxOffsetX)
            let boxY = floor(markerRect.minY + (markerRect.height - side) * half - ScratchpadTokens.Editor.checkboxOpticalShiftY)
            let boxRect = NSRect(x: boxX, y: boxY, width: side, height: side)
            let hitRect = boxRect.union(markerRect).insetBy(dx: -pad, dy: -pad)
            targets.append(CheckboxTarget(lineIndex: index, boxRect: boxRect, hitRect: hitRect, checked: task.checked))
        }
        checkboxTargets = targets
    }

    private func rebuildCodeBlockRects(in textView: ScratchpadTextView, lineRange: ClosedRange<Int>) {
        guard hasCodeBlocks else {
            codeBlockRects = []
            return
        }
        // Expand across any fenced code block straddling the viewport edge so its card border stays whole.
        var scanStart = lineRange.lowerBound
        while scanStart > 0, Self.isCodeLine(parsedLines[scanStart - 1].kind) {
            scanStart -= 1
        }
        var scanEnd = lineRange.upperBound
        while scanEnd + 1 < parsedLines.count, Self.isCodeLine(parsedLines[scanEnd + 1].kind) {
            scanEnd += 1
        }

        var rects: [NSRect] = []
        var blockStart: Int?
        for index in scanStart ... scanEnd {
            let isCode = Self.isCodeLine(parsedLines[index].kind)
            if isCode, blockStart == nil {
                blockStart = index
            } else if !isCode, let start = blockStart {
                if let rect = makeCodeBlockCardRect(in: textView, startIndex: start, endIndex: index - 1) {
                    rects.append(rect)
                }
                blockStart = nil
            }
        }
        if let start = blockStart, let rect = makeCodeBlockCardRect(in: textView, startIndex: start, endIndex: scanEnd) {
            rects.append(rect)
        }
        codeBlockRects = rects
    }

    private func makeCodeBlockCardRect(in textView: ScratchpadTextView, startIndex: Int, endIndex: Int) -> NSRect? {
        let startLoc = parsedLines[startIndex].range.location
        let endLoc = NSMaxRange(parsedLines[endIndex].range)
        let spanRange = NSRange(location: startLoc, length: max(1, endLoc - startLoc))
        guard let blockRect = lineFragmentSpanRect(in: textView, forUTF16Range: spanRange) else { return nil }

        let insetX = ScratchpadTokens.Editor.codeBlockHorizontalInset
        let insetY = ScratchpadTokens.Editor.codeBlockVerticalInset
        let pair = ScratchpadTokens.Editor.pairFactor
        let fullWidth = max(0, textView.bounds.width - textView.textContainerInset.width * pair + insetX * pair)
        return NSRect(
            x: textView.textContainerInset.width - insetX,
            y: blockRect.minY - insetY,
            width: fullWidth,
            height: blockRect.height + insetY * pair
        )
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
        var rects: [NSRect] = []

        for index in lineRange {
            let line = parsedLines[index]
            guard case .blockquote = line.kind,
                  let lineRect = lineFragmentSpanRect(in: textView, forUTF16Range: line.range)
            else { continue }
            rects.append(NSRect(
                x: textView.textContainerOrigin.x + leadingOffset,
                y: lineRect.minY + insetY,
                width: barWidth,
                height: max(barWidth, lineRect.height - insetY * pair)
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

    /// Queries TextKit 2 when active and NEVER touches `textView.layoutManager` unless TextKit 2 is
    /// absent, preventing accidental permanent downgrades to TextKit 1 compatibility mode.
    private func boundingRect(in textView: ScratchpadTextView, forUTF16Range range: NSRange) -> NSRect? {
        if let textLayoutManager = textView.textLayoutManager {
            guard let textRange = textKitRange(in: textView, forUTF16Range: range) else { return nil }
            textLayoutManager.ensureLayout(for: textRange)
            var unionRect = NSRect.null
            textLayoutManager.enumerateTextSegments(in: textRange, type: .standard, options: []) { _, frame, _, _ in
                unionRect = unionRect.union(frame)
                return true
            }
            guard !unionRect.isNull, !unionRect.isEmpty else { return nil }
            let origin = textView.textContainerOrigin
            return unionRect.offsetBy(dx: origin.x, dy: origin.y)
        }
        return textKit1Rect(in: textView, forUTF16Range: range, useLineFragments: false)
    }

    private func lineFragmentSpanRect(in textView: ScratchpadTextView, forUTF16Range range: NSRange) -> NSRect? {
        if let textLayoutManager = textView.textLayoutManager {
            guard let textRange = textKitRange(in: textView, forUTF16Range: range) else { return nil }
            textLayoutManager.ensureLayout(for: textRange)
            var unionRect = NSRect.null
            textLayoutManager.enumerateTextLayoutFragments(from: textRange.location, options: [.ensuresLayout]) { fragment in
                if fragment.rangeInElement.location.compare(textRange.endLocation) != .orderedAscending, !unionRect.isNull {
                    return false
                }
                unionRect = unionRect.union(fragment.layoutFragmentFrame)
                return fragment.rangeInElement.endLocation.compare(textRange.endLocation) == .orderedAscending
            }
            guard !unionRect.isNull, !unionRect.isEmpty else { return nil }
            let origin = textView.textContainerOrigin
            return unionRect.offsetBy(dx: origin.x, dy: origin.y)
        }
        return textKit1Rect(in: textView, forUTF16Range: range, useLineFragments: true)
    }

    /// Range-scoped TextKit 1 lookup used strictly when `NSTextView.scrollableTextView()` runs on `NSLayoutManager`.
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

    private func textKitRange(in textView: ScratchpadTextView, forUTF16Range range: NSRange) -> NSTextRange? {
        guard let storage = textView.textContentStorage,
              let docStart = storage.documentRange.location as NSTextLocation?
        else { return nil }
        let safeRange = range.clamped(toUTF16Length: (textView.string as NSString).length)
        guard let start = storage.location(docStart, offsetBy: safeRange.location),
              let end = storage.location(start, offsetBy: safeRange.length)
        else { return nil }
        return NSTextRange(location: start, end: end)
    }
}

/// Process-wide cached AppKit font, color, and paragraph attribute bundles for live Markdown styling.
///
/// Colors are dynamic appearance-aware `NSColor` instances, so one shared palette safely serves
/// both light and dark appearances without per-keystroke font/paragraph allocations.
private final class ScratchpadStylePalette {
    enum ListKind: Hashable {
        case task
        case bullet
        case ordered

        var baseIndent: CGFloat {
            switch self {
            case .task: ScratchpadTokens.Editor.taskHangingIndent
            case .bullet: ScratchpadTokens.Editor.bulletHangingIndent
            case .ordered: ScratchpadTokens.Editor.orderedHangingIndent
            }
        }
    }

    private struct HangingIndentKey: Hashable {
        let kind: ListKind
        let indentLength: Int
    }

    static let shared = ScratchpadStylePalette()

    let bodyFont = NSFont.systemFont(ofSize: ScratchpadTokens.Editor.bodyFontSize, weight: .regular)
    let bodyBoldFont: NSFont
    let bodyItalicFont: NSFont
    let codeFont = NSFont.monospacedSystemFont(ofSize: ScratchpadTokens.Editor.codeFontSize, weight: .regular)
    let codeBoldFont: NSFont
    let codeItalicFont: NSFont
    let taskMarkerFont = NSFont.monospacedSystemFont(ofSize: ScratchpadTokens.Editor.taskMarkerFontSize, weight: .regular)
    let hiddenSyntaxFont = NSFont.systemFont(ofSize: ScratchpadTokens.Editor.hiddenSyntaxFontSize, weight: .regular)
    let syntaxMutedColor = NSColor.tertiaryLabelColor
    let completedColor = NSColor.secondaryLabelColor
    let linkColor = ScratchpadTokens.Palette.editorAccent

    let bodyParagraph: NSParagraphStyle
    let blockquoteParagraph: NSParagraphStyle
    let codeParagraph: NSParagraphStyle

    let bodyAttributes: [NSAttributedString.Key: Any]
    let completedTaskAttributes: [NSAttributedString.Key: Any]
    let hiddenTaskMarkerAttributes: [NSAttributedString.Key: Any]
    let collapsedSyntaxAttributes: [NSAttributedString.Key: Any]
    let inlineCodeAttributes: [NSAttributedString.Key: Any]
    let codeFenceAttributes: [NSAttributedString.Key: Any]
    let codeBlockAttributes: [NSAttributedString.Key: Any]
    let blockquoteAttributes: [NSAttributedString.Key: Any]

    private let headingFonts: [NSFont]
    private let headingBoldFonts: [NSFont]
    private let headingItalicFonts: [NSFont]
    private let headingParagraphs: [NSParagraphStyle]
    private let headingAttributesByLevel: [[NSAttributedString.Key: Any]]
    private var hangingIndentCache: [HangingIndentKey: NSParagraphStyle] = [:]

    private init() {
        let fontManager = NSFontManager.shared
        bodyBoldFont = fontManager.convert(bodyFont, toHaveTrait: .boldFontMask)
        bodyItalicFont = fontManager.convert(bodyFont, toHaveTrait: .italicFontMask)
        codeBoldFont = fontManager.convert(codeFont, toHaveTrait: .boldFontMask)
        codeItalicFont = fontManager.convert(codeFont, toHaveTrait: .italicFontMask)

        let body = NSMutableParagraphStyle()
        body.lineSpacing = ScratchpadTokens.Editor.lineSpacing
        body.paragraphSpacing = ScratchpadTokens.Editor.paragraphSpacing
        body.minimumLineHeight = ScratchpadTokens.Editor.minimumLineHeight
        bodyParagraph = body

        let quote = NSMutableParagraphStyle()
        quote.lineSpacing = ScratchpadTokens.Editor.lineSpacing
        quote.paragraphSpacing = ScratchpadTokens.Editor.paragraphSpacing
        quote.firstLineHeadIndent = ScratchpadTokens.Editor.blockquoteIndent
        quote.headIndent = ScratchpadTokens.Editor.blockquoteIndent
        blockquoteParagraph = quote

        let code = NSMutableParagraphStyle()
        code.lineSpacing = ScratchpadTokens.Editor.lineSpacing * ScratchpadTokens.Editor.codeLineSpacingScale
        code.paragraphSpacing = ScratchpadTokens.Editor.codeParagraphSpacing
        codeParagraph = code

        bodyAttributes = [
            .font: bodyFont,
            .foregroundColor: NSColor.labelColor,
            .paragraphStyle: bodyParagraph,
        ]
        completedTaskAttributes = [
            .foregroundColor: completedColor,
            .strikethroughStyle: NSUnderlineStyle.single.rawValue,
            .strikethroughColor: completedColor,
        ]
        hiddenTaskMarkerAttributes = [
            .font: taskMarkerFont,
            .foregroundColor: NSColor.clear,
        ]
        collapsedSyntaxAttributes = [
            .font: hiddenSyntaxFont,
            .foregroundColor: NSColor.clear,
        ]
        inlineCodeAttributes = [
            .font: codeFont,
            .foregroundColor: NSColor.labelColor,
            .backgroundColor: ScratchpadTokens.Palette.inlineCodeBackground,
        ]
        codeFenceAttributes = [
            .font: codeFont,
            .foregroundColor: syntaxMutedColor,
            .paragraphStyle: codeParagraph,
        ]
        codeBlockAttributes = [
            .font: codeFont,
            .foregroundColor: NSColor.labelColor,
            .paragraphStyle: codeParagraph,
        ]
        blockquoteAttributes = [
            .font: bodyFont,
            .foregroundColor: NSColor.secondaryLabelColor,
            .paragraphStyle: blockquoteParagraph,
        ]

        let headingSpecs: [(size: CGFloat, spacingBefore: CGFloat)] = [
            (ScratchpadTokens.Editor.heading1FontSize, ScratchpadTokens.Editor.heading1SpacingBefore),
            (ScratchpadTokens.Editor.heading2FontSize, ScratchpadTokens.Editor.heading2SpacingBefore),
            (ScratchpadTokens.Editor.heading3FontSize, ScratchpadTokens.Editor.heading3SpacingBefore),
        ]
        var builtFonts: [NSFont] = []
        var builtBold: [NSFont] = []
        var builtItalic: [NSFont] = []
        var builtParagraphs: [NSParagraphStyle] = []
        var builtAttrs: [[NSAttributedString.Key: Any]] = []
        for spec in headingSpecs {
            let font = NSFont.systemFont(ofSize: spec.size, weight: .semibold)
            let style = NSMutableParagraphStyle()
            style.lineSpacing = ScratchpadTokens.Editor.lineSpacing
            style.paragraphSpacing = ScratchpadTokens.Editor.paragraphSpacing
            style.paragraphSpacingBefore = spec.spacingBefore
            builtFonts.append(font)
            builtBold.append(fontManager.convert(font, toHaveTrait: .boldFontMask))
            builtItalic.append(fontManager.convert(font, toHaveTrait: .italicFontMask))
            builtParagraphs.append(style)
            builtAttrs.append([
                .font: font,
                .foregroundColor: NSColor.labelColor,
                .paragraphStyle: style,
            ])
        }
        headingFonts = builtFonts
        headingBoldFonts = builtBold
        headingItalicFonts = builtItalic
        headingParagraphs = builtParagraphs
        headingAttributesByLevel = builtAttrs
    }

    func headingAttributes(level: Int) -> [NSAttributedString.Key: Any] {
        headingAttributesByLevel[headingIndex(for: level)]
    }

    func headingParagraph(level: Int) -> NSParagraphStyle {
        headingParagraphs[headingIndex(for: level)]
    }

    func boldFont(for kind: MarkdownSyntax.LineKind) -> NSFont {
        switch kind {
        case let .heading(level, _): headingBoldFonts[headingIndex(for: level)]
        case .codeFence, .codeBlockLine: codeBoldFont
        case .paragraph, .task, .bullet, .ordered, .blockquote: bodyBoldFont
        }
    }

    func italicFont(for kind: MarkdownSyntax.LineKind) -> NSFont {
        switch kind {
        case let .heading(level, _): headingItalicFonts[headingIndex(for: level)]
        case .codeFence, .codeBlockLine: codeItalicFont
        case .paragraph, .task, .bullet, .ordered, .blockquote: bodyItalicFont
        }
    }

    func hangingIndent(kind: ListKind, indentLength: Int) -> NSParagraphStyle {
        let clampedIndent = min(max(0, indentLength), ScratchpadTokens.Editor.maxHangingIndentSpaces)
        let key = HangingIndentKey(kind: kind, indentLength: clampedIndent)
        if let cached = hangingIndentCache[key] {
            return cached
        }
        let style = NSMutableParagraphStyle()
        style.lineSpacing = ScratchpadTokens.Editor.lineSpacing
        style.paragraphSpacing = ScratchpadTokens.Editor.paragraphSpacing
        style.minimumLineHeight = ScratchpadTokens.Editor.minimumLineHeight
        style.headIndent = kind.baseIndent + CGFloat(clampedIndent) * ScratchpadTokens.Editor.indentPerSpace
        hangingIndentCache[key] = style
        return style
    }

    private func headingIndex(for level: Int) -> Int {
        min(max(0, level - 1), headingFonts.count - 1)
    }
}
