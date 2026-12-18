// Native AppKit live-Markdown NSTextView with active-line syntax reveal and clickable checkboxes.
//
// Subclasses `ClipboardSourceTextView` so copies and cuts tag SweetMX as clipboard source, owns
// sibling `ScratchpadStyler` and `ScratchpadViewportRenderer` collaborators directly without
// pass-through wrappers or cycles, applies minimal-range edits through one undoable path, enforces
// strict `http`/`https` link validation, and preserves IME composition. Plain-text pasteboard and
// drag hardening lives in `ScratchpadTextView+Pasteboard.swift`; SwiftUI bridging lives in
// `ScratchpadEditorView.swift`.

import AppKit

/// Live-Markdown AppKit editor hosting clickable checkboxes, active-line reveal, and safe links.
final class ScratchpadTextView: ClipboardSourceTextView {
    private let styler = ScratchpadStyler()
    private let renderer = ScratchpadViewportRenderer()
    private var hoverTrackingArea: NSTrackingArea?
    private var isUpdatingMarkedText = false
    /// Distinguishes AppKit's re-entrant `unmarkText()` window from settled composition completion.
    private(set) var isUnmarkingText = false
    /// Invoked when deferred IME styling flushes outside `textDidChange` so `Coordinator` keeps
    /// `ScratchpadModel` and `ScratchpadStore` synchronized with the editor buffer.
    var onDeferredTextSync: ((_ text: String, _ summary: MarkdownSyntax.TaskSummary) -> Void)?

    /// True while IME marked text is active or transitioning inside AppKit `setMarkedText`/`unmarkText`.
    var isComposingMarkedText: Bool {
        isUpdatingMarkedText || isUnmarkingText || hasMarkedText()
    }

    /// Lets a single click toggle a checkbox even when the non-activating floating panel is not yet key.
    override func acceptsFirstMouse(for _: NSEvent?) -> Bool {
        true
    }

    // MARK: - IME Marked-Text Composition

    /// Tracks marked-text mutations and flushes deferred styling/model sync when composition cancels
    /// via `setMarkedText("")` without firing `unmarkText()` or `textDidChange`.
    override func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        isUpdatingMarkedText = true
        super.setMarkedText(string, selectedRange: selectedRange, replacementRange: replacementRange)
        isUpdatingMarkedText = false
        if !isUnmarkingText, !hasMarkedText() {
            flushDeferredIMEAndSync()
        }
    }

    /// Flushes styling and model sync once after AppKit completes its internal unmark sequence,
    /// suppressing transient intermediate notifications emitted mid-`super.unmarkText()`.
    override func unmarkText() {
        let hadMarked = hasMarkedText()
        isUnmarkingText = true
        super.unmarkText()
        isUnmarkingText = false
        if hadMarked, !hasMarkedText() {
            flushDeferredIMEAndSync()
        }
    }

    /// Notifies the OS input-method server to end conversion and commits active marked text before
    /// programmatic edits or synchronous hide/sleep/exit persistence flushes.
    func commitMarkedTextIfNeeded() {
        guard hasMarkedText() else { return }
        inputContext?.discardMarkedText()
        if hasMarkedText() {
            unmarkText()
        }
    }

    // MARK: - Layout, Hover & Link Interaction

    override func setFrameSize(_ newSize: NSSize) {
        // Height-only changes shift `visibleRect` (handled by `ensureGeometry`), not line wrapping.
        let widthChanged = newSize.width != frame.width
        super.setFrameSize(newSize)
        if widthChanged {
            renderer.invalidateGeometry()
        }
    }

    /// Uses `.activeAlways` so checkbox pointer-hand hover stays live while the panel is unfocused.
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverTrackingArea {
            removeTrackingArea(hoverTrackingArea)
        }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseMoved, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        hoverTrackingArea = area
    }

    override func mouseMoved(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        if isEditable, renderer.checkboxTarget(in: self, at: point) != nil {
            NSCursor.pointingHand.set()
            return
        }
        super.mouseMoved(with: event)
    }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        if isEditable, renderer.checkboxTarget(in: self, at: point) != nil {
            commitMarkedTextIfNeeded()
            // Re-query after committing IME text in case composition cleanup shifted line geometry.
            if let target = renderer.checkboxTarget(in: self, at: point) {
                toggleCheckbox(atLineIndex: target.lineIndex)
                return
            }
        }
        super.mouseDown(with: event)
    }

    /// Strict fail-closed link opener: allows only `http` and `https` URLs with a non-empty host.
    override func clicked(onLink link: Any, at _: Int) {
        let safeURL: URL? = if let url = link as? URL {
            MarkdownSyntax.safeHTTPURL(url)
        } else if let raw = link as? String {
            MarkdownSyntax.safeHTTPURL(from: raw)
        } else {
            nil
        }
        guard let safeURL else { return }
        NSWorkspace.shared.open(safeURL)
    }

    // MARK: - Live-Markdown Editing Overrides

    /// Expands a line-leading `[]` plus typed Space into a Markdown task (`- [ ] `) outside code fences and IME composition.
    override func insertText(_ insertString: Any, replacementRange: NSRange) {
        if let edit = bracketTaskExpansion(for: insertString, replacementRange: replacementRange) {
            breakUndoCoalescing()
            if applyTextEdit(edit, undoActionName: ScratchpadTokens.Copy.undoCreateTask) {
                breakUndoCoalescing()
                return
            }
        }
        super.insertText(insertString, replacementRange: replacementRange)
    }

    private func bracketTaskExpansion(for insertString: Any, replacementRange: NSRange) -> MarkdownSyntax.TextEdit? {
        guard isEditable, !isComposingMarkedText else { return nil }
        let plainText = (insertString as? String) ?? (insertString as? NSAttributedString)?.string
        guard plainText == MarkdownSyntax.Token.spaceString else { return nil }
        let usesSelection = replacementRange.location == NSNotFound
        guard !usesSelection || selectedRanges.count == 1 else { return nil }
        let targetRange = usesSelection ? selectedRange() : replacementRange
        guard targetRange.length == 0 else { return nil }
        return MarkdownSyntax.expandBracketTaskOnSpace(in: string, atUTF16Location: targetRange.location)
    }

    /// Smart list continuation on Return; skipped while IME composition has marked text.
    override func insertNewline(_ sender: Any?) {
        guard isEditable, !hasMarkedText(),
              let edit = MarkdownSyntax.continueListOnReturn(in: string, selection: selectedRange())
        else {
            super.insertNewline(sender)
            return
        }
        applyTextEdit(edit, undoActionName: ScratchpadTokens.Copy.undoNewListItem)
    }

    /// Indents touched lines by two spaces; skipped while IME composition has marked text.
    override func insertTab(_ sender: Any?) {
        guard isEditable, !hasMarkedText() else {
            super.insertTab(sender)
            return
        }
        if let edit = MarkdownSyntax.indentLines(in: string, selection: selectedRange(), outdent: false) {
            applyTextEdit(edit, undoActionName: ScratchpadTokens.Copy.undoIndent)
        }
    }

    /// Outdents touched lines by up to two spaces; skipped while IME composition has marked text.
    ///
    /// Absorbs column-0 no-ops rather than forwarding to `super` to avoid unwanted focus traversal.
    override func insertBacktab(_ sender: Any?) {
        guard isEditable, !hasMarkedText() else {
            super.insertBacktab(sender)
            return
        }
        if let edit = MarkdownSyntax.indentLines(in: string, selection: selectedRange(), outdent: true) {
            applyTextEdit(edit, undoActionName: ScratchpadTokens.Copy.undoOutdent)
        }
    }

    /// Inserts plain text from Clipboard History at the current selection as one undoable edit.
    @discardableResult
    func insertPastedText(_ text: String) -> Bool {
        commitMarkedTextIfNeeded()
        let targetRange = selectedRange()
        let nextCaret = targetRange.location + text.utf16.count
        return applyTextEdit(
            MarkdownSyntax.TextEdit(
                range: targetRange,
                replacement: text,
                selection: NSRange(location: nextCaret, length: 0)
            ),
            undoActionName: ScratchpadTokens.Copy.undoPasteClip
        )
    }

    /// Commits any active IME composition and removes all clearable completed tasks as one undoable edit.
    func clearCompletedTasks() {
        commitMarkedTextIfNeeded()
        let result = MarkdownSyntax.clearCompletedTasks(in: string)
        guard result.removedCount > 0 else { return }
        let fullRange = NSRange(location: 0, length: (string as NSString).length)
        let collapsedCaret = NSRange(location: selectedRange().location, length: 0)
        applyTextEdit(
            MarkdownSyntax.TextEdit(
                range: fullRange,
                replacement: result.text,
                selection: collapsedCaret,
                scrollsToSelection: false
            ),
            undoActionName: ScratchpadTokens.Copy.undoClearDone
        )
    }

    /// Toggles the task checkbox at `lineIndex` via a minimal 1-code-unit undoable replacement.
    @discardableResult
    private func toggleCheckbox(atLineIndex lineIndex: Int) -> Bool {
        guard let edit = MarkdownSyntax.toggleTaskAtLine(in: string, lineIndex: lineIndex) else {
            return false
        }
        return applyTextEdit(edit, undoActionName: ScratchpadTokens.Copy.undoToggleCheckbox)
    }

    /// Applies any minimal-range edit through `NSTextView`'s single native undoable editing path.
    ///
    /// Brackets the mutation with `shouldChangeText`/`didChangeText` so Undo registration, delegate
    /// notifications, and live restyling stay unified.
    @discardableResult
    func applyTextEdit(_ edit: MarkdownSyntax.TextEdit, undoActionName: String?) -> Bool {
        guard isEditable else { return false }
        commitMarkedTextIfNeeded()
        let currentLength = (string as NSString).length
        let safeRange = edit.range.clamped(toUTF16Length: currentLength)
        let preservedSelection = selectedRange()
        if safeRange.length == 0, edit.replacement.isEmpty,
           edit.selection == nil || edit.selection == preservedSelection
        {
            return false
        }
        guard shouldChangeText(in: safeRange, replacementString: edit.replacement) else { return false }
        textStorage?.replaceCharacters(in: safeRange, with: edit.replacement)
        didChangeText()

        let finalSelection = safePreservedSelection(edit.selection ?? preservedSelection)
        setSelectedRange(finalSelection)
        if edit.scrollsToSelection {
            scrollRangeToVisible(finalSelection)
        }
        if let undoActionName {
            undoManager?.setActionName(undoActionName)
        }
        return true
    }

    /// Loads external document text (initial load, retry, or `Start Fresh`) without adding an undo step,
    /// clearing prior Undo history so `⌘Z` never reverts back to a replaced file version.
    func loadDocumentText(_ newText: String, moveCaretToEnd: Bool) {
        if hasMarkedText() {
            inputContext?.discardMarkedText()
        }
        let previousSelection = selectedRange()
        undoManager?.disableUndoRegistration()
        textStorage?.setAttributedString(NSAttributedString(string: newText, attributes: styler.baseTypingAttributes))
        undoManager?.enableUndoRegistration()
        undoManager?.removeAllActions()
        let length = (string as NSString).length
        let nextSelection: NSRange = if moveCaretToEnd {
            NSRange(location: length, length: 0)
        } else {
            safePreservedSelection(NSRange(location: previousSelection.location, length: 0))
        }
        setSelectedRange(nextSelection)
        let outcome = styler.restyleAfterTextChange(in: self, isComposing: isComposingMarkedText, fullRestyle: true)
        applyViewportUpdate(outcome.viewportDocument)
        if moveCaretToEnd {
            scrollRangeToVisible(nextSelection)
        }
    }

    // MARK: - Styling & Viewport Coordination

    /// Records the edited character range before `textDidChange` so restyling skips unchanged lines.
    func recordEditedCharacters(range: NSRange, changeInLength delta: Int) {
        styler.recordEditedCharacters(range: range, changeInLength: delta, duringIME: isComposingMarkedText)
    }

    /// Parses and restyles changed lines after text mutations, returning the updated task summary for the model.
    func restyleAfterTextChange() -> MarkdownSyntax.TaskSummary {
        let outcome = styler.restyleAfterTextChange(in: self, isComposing: isComposingMarkedText)
        applyViewportUpdate(outcome.viewportDocument)
        return outcome.summary
    }

    /// Updates active-line reveal on selection changes without re-parsing the document, returning
    /// a refreshed task summary only when a deferred or fallback restyle ran.
    func restyleAfterSelectionChange() -> MarkdownSyntax.TaskSummary? {
        let outcome = styler.restyleAfterSelectionChange(in: self, isComposing: isComposingMarkedText)
        applyViewportUpdate(outcome.viewportDocument)
        return outcome.summary
    }

    #if DEBUG
        /// Returns the live cached geometry rects used to draw checkboxes, code cards, and blockquote bars.
        func debugGeometrySnapshot() -> ScratchpadViewportRenderer.DebugGeometrySnapshot {
            renderer.debugGeometrySnapshot(in: self)
        }

        /// Forces a clean full-document restyle so debug dogfood checks can verify incremental diff parity.
        @discardableResult
        func debugForceFullRestyle() -> MarkdownSyntax.TaskSummary {
            let outcome = styler.restyleAfterTextChange(in: self, isComposing: isComposingMarkedText, fullRestyle: true)
            applyViewportUpdate(outcome.viewportDocument)
            return outcome.summary
        }
    #endif

    private func applyViewportUpdate(_ document: ScratchpadViewportDocument?) {
        guard let document else { return }
        renderer.updateDocument(document)
        needsDisplay = true
    }

    private func flushDeferredIMEAndSync() {
        if let outcome = styler.flushDeferredIMEIfNeeded(in: self, isComposing: isComposingMarkedText) {
            applyViewportUpdate(outcome.viewportDocument)
            onDeferredTextSync?(string, outcome.summary)
        }
    }

    // MARK: - AppKit Drawing Overrides

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func drawBackground(in rect: NSRect) {
        super.drawBackground(in: rect)
        renderer.drawBackground(in: self, dirtyRect: rect)
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        renderer.drawOverlay(in: self, dirtyRect: dirtyRect)
    }

    /// Clamps a carried-over selection onto the current buffer and snaps its boundaries off any
    /// UTF-16 surrogate pair so emoji or composed characters can never be split.
    private func safePreservedSelection(_ selection: NSRange) -> NSRange {
        let nsText = string as NSString
        let maxLen = nsText.length
        let clamped = selection.clamped(toUTF16Length: maxLen)
        guard maxLen > 0 else { return NSRange(location: 0, length: 0) }
        let snappedStart = clamped.location < maxLen
            ? nsText.rangeOfComposedCharacterSequence(at: clamped.location).location
            : maxLen
        guard clamped.length > 0 else {
            return NSRange(location: snappedStart, length: 0)
        }
        let rawEnd = NSMaxRange(clamped)
        let snappedEnd = rawEnd < maxLen
            ? nsText.rangeOfComposedCharacterSequence(at: rawEnd).location
            : maxLen
        return NSRange(location: snappedStart, length: max(0, snappedEnd - snappedStart))
    }
}
