// Native AppKit live-Markdown NSTextView with active-line syntax reveal and clickable checkboxes.
//
// Subclasses `ClipboardSourceTextView` so copies and cuts tag SweetMX as clipboard source,
// restricts pasteboard export to plain UTF-8 text (never leaking hidden syntax as RTF), delegates
// styling and cached vector drawing to `ScratchpadStyler`, applies minimal-range edits through one
// undoable path, enforces strict `http`/`https` link validation, and preserves IME composition.

import AppKit
import SwiftUI

/// Formatting and task shortcuts claimed by Quick Scratchpad's editor.
enum ScratchpadShortcut {
    case bold
    case italic
    case inlineCode
    case strikethrough
    case toggleTask

    private enum Key {
        static let bold = "b"
        static let italic = "i"
        static let inlineCode = "e"
        static let strikethrough = "x"
        static let boldMarker = "**"
        static let italicMarker = "*"
        static let inlineCodeMarker = "`"
        static let strikethroughMarker = "~~"
    }

    var inlineMarker: String? {
        switch self {
        case .bold: Key.boldMarker
        case .italic: Key.italicMarker
        case .inlineCode: Key.inlineCodeMarker
        case .strikethrough: Key.strikethroughMarker
        case .toggleTask: nil
        }
    }

    /// Matches exact modifier flags so unrelated Command chords fall through untouched.
    static func match(_ event: NSEvent) -> ScratchpadShortcut? {
        guard event.type == .keyDown else { return nil }
        let held = event.modifierFlags.intersection(CopyClipShortcut.relevantModifiers)
        if held == .command,
           event.keyCode == LauncherKeyCode.returnKey || event.keyCode == LauncherKeyCode.keypadEnter
        {
            return .toggleTask
        }
        guard let character = event.charactersIgnoringModifiers?.lowercased() else { return nil }
        switch (held, character) {
        case (.command, Key.bold): return .bold
        case (.command, Key.italic): return .italic
        case (.command, Key.inlineCode): return .inlineCode
        case ([.command, .shift], Key.strikethrough): return .strikethrough
        default: return nil
        }
    }
}

/// Live-Markdown AppKit editor hosting clickable checkboxes, active-line reveal, and safe links.
final class ScratchpadTextView: ClipboardSourceTextView {
    private let styler = ScratchpadStyler()
    private var hoverTrackingArea: NSTrackingArea?
    private var isUpdatingMarkedText = false
    private(set) var isUnmarkingText = false
    /// Invoked when deferred IME styling flushes outside `textDidChange` so `Coordinator` keeps
    /// `ScratchpadModel` and `ScratchpadStore` synchronized with the editor buffer.
    var onDeferredTextSync: ((_ text: String, _ summary: MarkdownSyntax.TaskSummary) -> Void)?

    /// True while IME marked text is active or transitioning inside AppKit `setMarkedText`/`unmarkText`.
    var isComposingMarkedText: Bool {
        isUpdatingMarkedText || isUnmarkingText || hasMarkedText()
    }

    /// Exports only plain UTF-8 Markdown on copy, cut, and drag so hidden `0.001pt` syntax markers
    /// and clear task prefixes never leak as broken RTF into rich-text apps.
    override var writablePasteboardTypes: [NSPasteboard.PasteboardType] {
        [.string]
    }

    /// Accepts only plain UTF-8 text on paste, drag-and-drop, and Services so untrusted HTML,
    /// RTF/RTFD, fonts, colors, or rulers can never enter the editor or mutate storage attributes.
    override var readablePasteboardTypes: [NSPasteboard.PasteboardType] {
        [.string]
    }

    /// Registers only plain UTF-8 text as an accepted drag type so AppKit rejects rich/file
    /// drag flavors while keeping plain-text drops and in-editor text reordering working.
    override var acceptableDragTypes: [NSPasteboard.PasteboardType] {
        [.string]
    }

    /// Fails closed against direct HTML, RTF/RTFD, color, font, or file pasteboard reads.
    override func readSelection(from pboard: NSPasteboard, type: NSPasteboard.PasteboardType) -> Bool {
        guard type == .string else { return false }
        return super.readSelection(from: pboard, type: type)
    }

    /// Writes the selected raw Markdown directly as plain UTF-8 text because AppKit's default
    /// `NSTextView.writeSelection(to:types:)` rejects modern `.string` (`public.utf8-plain-text`)
    /// when legacy `NSStringPboardType` is excluded from `writablePasteboardTypes`.
    override func writeSelection(to pboard: NSPasteboard, types: [NSPasteboard.PasteboardType]) -> Bool {
        guard types.contains(.string), let plainText = selectedPlainText() else {
            return false
        }
        pboard.clearContents()
        return pboard.setString(plainText, forType: .string)
    }

    override func writeSelection(to pboard: NSPasteboard, type: NSPasteboard.PasteboardType) -> Bool {
        guard type == .string, let plainText = selectedPlainText() else {
            return false
        }
        return pboard.setString(plainText, forType: .string)
    }

    /// Lets a single click toggle a checkbox even when the non-activating floating panel is not yet key.
    override func acceptsFirstMouse(for _: NSEvent?) -> Bool {
        true
    }

    /// Forces plain-text paste so HTML/RTF styling from external apps never corrupts Markdown.
    override func paste(_ sender: Any?) {
        pasteAsPlainText(sender)
    }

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

    /// Blocks rich-text paste menu/service entry points from importing HTML or RTF attributes.
    override func pasteAsRichText(_ sender: Any?) {
        pasteAsPlainText(sender)
    }

    override func setFrameSize(_ newSize: NSSize) {
        let widthChanged = newSize.width != frame.width
        super.setFrameSize(newSize)
        if widthChanged {
            styler.invalidateGeometry()
        }
    }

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
        if isEditable, styler.checkboxTarget(in: self, at: point) != nil {
            NSCursor.pointingHand.set()
            return
        }
        super.mouseMoved(with: event)
    }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        if isEditable, styler.checkboxTarget(in: self, at: point) != nil {
            commitMarkedTextIfNeeded()
            if let target = styler.checkboxTarget(in: self, at: point) {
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
    override func insertBacktab(_ sender: Any?) {
        guard isEditable, !hasMarkedText() else {
            super.insertBacktab(sender)
            return
        }
        if let edit = MarkdownSyntax.indentLines(in: string, selection: selectedRange(), outdent: true) {
            applyTextEdit(edit, undoActionName: ScratchpadTokens.Copy.undoOutdent)
        }
    }

    /// Executes a scratchpad Markdown formatting or checkbox shortcut on the current selection.
    @discardableResult
    func handleShortcut(_ shortcut: ScratchpadShortcut) -> Bool {
        guard isEditable, !hasMarkedText() else { return false }
        if let marker = shortcut.inlineMarker {
            let edit = MarkdownSyntax.wrapInline(in: string, selection: selectedRange(), marker: marker)
            return applyTextEdit(edit, undoActionName: ScratchpadTokens.Copy.undoFormat)
        }
        guard let edit = MarkdownSyntax.toggleCheckbox(in: string, atUTF16Location: selectedRange().location) else {
            return false
        }
        return applyTextEdit(edit, undoActionName: ScratchpadTokens.Copy.undoToggleCheckbox)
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
    @discardableResult
    private func applyTextEdit(_ edit: MarkdownSyntax.TextEdit, undoActionName: String?) -> Bool {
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

    /// Loads external document text (initial load, retry, or `Start Fresh`) without adding an undo step.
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
        _ = styler.restyleAfterTextChange(in: self, fullRestyle: true)
        if moveCaretToEnd {
            scrollRangeToVisible(nextSelection)
        }
    }

    /// Records the edited character range before `textDidChange` so restyling skips unchanged lines.
    func recordEditedCharacters(range: NSRange, changeInLength delta: Int) {
        styler.recordEditedCharacters(range: range, changeInLength: delta, duringIME: isComposingMarkedText)
    }

    /// Parses and restyles changed lines after text mutations, returning the updated task summary for the model.
    func restyleAfterTextChange() -> MarkdownSyntax.TaskSummary {
        styler.restyleAfterTextChange(in: self)
    }

    /// Updates active-line reveal on selection changes without re-parsing the document, returning
    /// a refreshed task summary only when a deferred or fallback restyle ran.
    func restyleAfterSelectionChange() -> MarkdownSyntax.TaskSummary? {
        styler.restyleAfterSelectionChange(in: self)
    }

    #if DEBUG
        /// Returns the live cached geometry rects used to draw checkboxes, code cards, and blockquote bars.
        func debugGeometrySnapshot() -> ScratchpadViewportRenderer.DebugGeometrySnapshot {
            styler.debugGeometrySnapshot(in: self)
        }

        /// Forces a clean full-document restyle so debug dogfood checks can verify incremental diff parity.
        @discardableResult
        func debugForceFullRestyle() -> MarkdownSyntax.TaskSummary {
            styler.restyleAfterTextChange(in: self, fullRestyle: true)
        }
    #endif

    private func flushDeferredIMEAndSync() {
        if let summary = styler.flushDeferredIMEIfNeeded(in: self) {
            onDeferredTextSync?(string, summary)
        }
    }

    // MARK: - AppKit Drawing Overrides

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    /// Registers `acceptableDragTypes` once attached to a window even when `isEditable` starts `true`.
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateDragTypeRegistration()
    }

    override func drawBackground(in rect: NSRect) {
        super.drawBackground(in: rect)
        styler.drawBackground(in: self, dirtyRect: rect)
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        styler.drawOverlay(in: self, dirtyRect: dirtyRect)
    }

    /// Extracts selected raw UTF-8 Markdown across one or more non-empty selection ranges.
    private func selectedPlainText() -> String? {
        let nsText = string as NSString
        var output = ""
        for value in selectedRanges {
            let range = value.rangeValue.clamped(toUTF16Length: nsText.length)
            guard range.length > 0 else { continue }
            if !output.isEmpty {
                output.append(MarkdownSyntax.Token.newlineString)
            }
            output.append(nsText.substring(with: range))
        }
        return output.isEmpty ? nil : output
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

/// SwiftUI wrapper bridging `ScratchpadTextView` to `ScratchpadModel` and `ScratchpadController`.
struct ScratchpadEditorView: NSViewRepresentable {
    @Bindable var model: ScratchpadModel
    let onAttachTextView: (ScratchpadTextView) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(model: model)
    }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = ScratchpadTextView.scrollableTextView()
        scrollView.drawsBackground = false
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.borderType = .noBorder

        guard let textView = scrollView.documentView as? ScratchpadTextView else {
            return scrollView
        }
        configure(textView, coordinator: context.coordinator)
        context.coordinator.attach(textView)
        onAttachTextView(textView)
        return scrollView
    }

    func updateNSView(_: NSScrollView, context: Context) {
        context.coordinator.sync(model: model)
    }

    private func configure(_ textView: ScratchpadTextView, coordinator: Coordinator) {
        textView.delegate = coordinator
        textView.textStorage?.delegate = coordinator
        textView.isEditable = model.isEditable
        textView.isSelectable = true
        textView.isRichText = true
        textView.importsGraphics = false
        textView.allowsImageEditing = false
        textView.usesFontPanel = false
        textView.usesRuler = false
        textView.allowsUndo = true
        textView.drawsBackground = false
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isAutomaticLinkDetectionEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        let styles = ScratchpadStylePalette.shared
        textView.insertionPointColor = styles.editorAccent
        textView.linkTextAttributes = [
            .foregroundColor: styles.linkColor,
            .underlineStyle: NSUnderlineStyle.single.rawValue,
            .cursor: NSCursor.pointingHand,
        ]
        // Preserve per-character foreground colors (including `.clear` on vector checkbox prefixes and
        // collapsed Markdown delimiters) so text selections never reveal raw `- [ ]` glyphs.
        textView.selectedTextAttributes = [
            .backgroundColor: NSColor.selectedTextBackgroundColor,
        ]
        textView.textContainerInset = ScratchpadTokens.Layout.editorInset
        textView.textContainer?.lineFragmentPadding = ScratchpadTokens.Editor.lineFragmentPadding
        textView.setAccessibilityIdentifier(ScratchpadTokens.Identifier.editor)
        textView.setAccessibilityLabel(ScratchpadTokens.Copy.editorLabel)
    }

    /// Synchronizes external model changes, live restyling, and undoable `Clear Done` callbacks.
    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate, NSTextStorageDelegate {
        private let model: ScratchpadModel
        weak var textView: ScratchpadTextView?
        private var lastAppliedRevision = -1
        private var didInitialLoad = false
        private var isSyncingFromModel = false

        init(model: ScratchpadModel) {
            self.model = model
        }

        func attach(_ view: ScratchpadTextView) {
            textView = view
            view.onDeferredTextSync = { [weak self] updatedText, summary in
                guard let self, !isSyncingFromModel else { return }
                model.userDidEditText(updatedText, taskSummary: summary)
            }
            model.onApplyClearDone = { [weak view] in
                view?.clearCompletedTasks()
            }
            sync(model: model)
        }

        nonisolated func textStorage(
            _: NSTextStorage,
            didProcessEditing editedMask: NSTextStorageEditActions,
            range editedRange: NSRange,
            changeInLength delta: Int
        ) {
            guard editedMask.contains(.editedCharacters) else { return }
            MainActor.assumeIsolated {
                guard !isSyncingFromModel else { return }
                textView?.recordEditedCharacters(range: editedRange, changeInLength: delta)
            }
        }

        func sync(model: ScratchpadModel) {
            guard let textView else { return }
            if textView.isEditable != model.isEditable {
                textView.isEditable = model.isEditable
                if model.isEditable, textView.window?.isKeyWindow == true {
                    textView.window?.makeFirstResponder(textView)
                }
            }
            guard model.externalTextRevision != lastAppliedRevision else { return }
            lastAppliedRevision = model.externalTextRevision
            isSyncingFromModel = true
            let shouldMoveToEnd = !didInitialLoad && model.loadState == .active
            if model.loadState == .active {
                didInitialLoad = true
            }
            textView.loadDocumentText(model.text, moveCaretToEnd: shouldMoveToEnd)
            isSyncingFromModel = false
        }

        func textDidChange(_ notification: Notification) {
            guard !isSyncingFromModel,
                  let view = notification.object as? ScratchpadTextView,
                  !view.isUnmarkingText
            else { return }
            let summary = view.restyleAfterTextChange()
            model.userDidEditText(view.string, taskSummary: summary)
        }

        func textViewDidChangeSelection(_ notification: Notification) {
            guard !isSyncingFromModel, let view = notification.object as? ScratchpadTextView else { return }
            if let summary = view.restyleAfterSelectionChange() {
                model.userDidEditText(view.string, taskSummary: summary)
            }
        }
    }
}
