// Native AppKit live-Markdown NSTextView with active-line syntax reveal and clickable checkboxes.
//
// Subclasses `ClipboardSourceTextView` so copies and cuts tag SweetMX as clipboard source,
// styles Markdown headings/inline spans/code blocks/links via `MarkdownSyntax`, draws crisp Retina
// vector checkboxes aligned to fixed-width hidden markers, enforces a strict `http`/`https` link
// click allowlist, and preserves native macOS Undo (`⌘Z`) and IME composition.

import AppKit
import SwiftUI

/// Formatting and task shortcuts claimed by Quick Scratchpad's editor.
enum ScratchpadShortcut: Equatable {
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
    /// Cached geometry for one rendered task checkbox in view coordinates.
    struct CheckboxTarget {
        let lineIndex: Int
        let boxRect: NSRect
        let hitRect: NSRect
        let checked: Bool
    }

    private static let allowedLinkSchemes: Set<String> = ["http", "https"]

    /// Parsed line metadata synchronized with `string`, used for styling and checkbox hit-testing.
    var parsedLines: [MarkdownSyntax.LineInfo] = []
    /// Cached checkbox hit targets in view coordinates for mouse click and hover cursor updates.
    var checkboxTargets: [CheckboxTarget] = []
    /// Most recently styled active line index range so horizontal caret moves skip redundant work.
    var lastActiveLines: ClosedRange<Int>?
    var isApplyingStyles = false
    private var hoverTrackingArea: NSTrackingArea?

    /// Injectable URL opener so automated dogfood harnesses can verify link gating without launching Safari.
    var linkOpener: (URL) -> Void = { NSWorkspace.shared.open($0) }

    /// Lets a single click toggle a checkbox even when the non-activating floating panel is not yet key.
    override func acceptsFirstMouse(for _: NSEvent?) -> Bool {
        true
    }

    /// Forces plain-text paste so HTML/RTF styling from external apps never corrupts Markdown.
    override func paste(_ sender: Any?) {
        pasteAsPlainText(sender)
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
        if isEditable, checkboxTarget(at: point) != nil {
            NSCursor.pointingHand.set()
            return
        }
        super.mouseMoved(with: event)
    }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        if isEditable, let target = checkboxTarget(at: point) {
            toggleCheckbox(atLineIndex: target.lineIndex)
            return
        }
        super.mouseDown(with: event)
    }

    /// Strict fail-closed link opener: allows only `http` and `https` URLs with a non-empty host.
    override func clicked(onLink link: Any, at _: Int) {
        let candidate: URL? = if let url = link as? URL {
            url
        } else if let raw = link as? String {
            URL(string: raw)
        } else {
            nil
        }
        guard let url = candidate,
              let scheme = url.scheme?.lowercased(),
              Self.allowedLinkSchemes.contains(scheme),
              let host = url.host,
              !host.isEmpty
        else { return }
        linkOpener(url)
    }

    /// Smart list continuation on Return; skipped while IME composition has marked text.
    override func insertNewline(_ sender: Any?) {
        guard isEditable, !hasMarkedText(),
              let edit = MarkdownSyntax.continueListOnReturn(in: string, selection: selectedRange())
        else {
            super.insertNewline(sender)
            return
        }
        applyEditResult(edit, undoActionName: ScratchpadTokens.Copy.undoNewListItem)
    }

    /// Indents touched lines by two spaces; skipped while IME composition has marked text.
    override func insertTab(_ sender: Any?) {
        guard isEditable, !hasMarkedText() else {
            super.insertTab(sender)
            return
        }
        let edit = MarkdownSyntax.indentLines(in: string, selection: selectedRange(), outdent: false)
        applyEditResult(edit, undoActionName: ScratchpadTokens.Copy.undoIndent)
    }

    /// Outdents touched lines by up to two spaces; skipped while IME composition has marked text.
    override func insertBacktab(_ sender: Any?) {
        guard isEditable, !hasMarkedText() else {
            super.insertBacktab(sender)
            return
        }
        let edit = MarkdownSyntax.indentLines(in: string, selection: selectedRange(), outdent: true)
        applyEditResult(edit, undoActionName: ScratchpadTokens.Copy.undoOutdent)
    }

    /// Executes a scratchpad Markdown formatting or checkbox shortcut on the current selection.
    @discardableResult
    func handleShortcut(_ shortcut: ScratchpadShortcut) -> Bool {
        guard isEditable, !hasMarkedText() else { return false }
        if let marker = shortcut.inlineMarker {
            let edit = MarkdownSyntax.wrapInline(in: string, selection: selectedRange(), marker: marker)
            applyEditResult(edit, undoActionName: ScratchpadTokens.Copy.undoFormat)
            return true
        }
        guard let edit = MarkdownSyntax.toggleCheckbox(in: string, atUTF16Location: selectedRange().location) else {
            return false
        }
        applyEditResult(edit, undoActionName: ScratchpadTokens.Copy.undoToggleCheckbox)
        return true
    }

    /// Inserts plain text from Clipboard History at the current selection as one undoable edit.
    @discardableResult
    func insertPastedText(_ text: String) -> Bool {
        guard isEditable else { return false }
        let targetRange = selectedRange()
        guard shouldChangeText(in: targetRange, replacementString: text) else { return false }
        textStorage?.replaceCharacters(in: targetRange, with: text)
        didChangeText()
        let nextCaret = min((string as NSString).length, targetRange.location + text.utf16.count)
        setSelectedRange(NSRange(location: nextCaret, length: 0))
        undoManager?.setActionName(ScratchpadTokens.Copy.undoPasteClip)
        return true
    }

    /// Replaces the full buffer through `NSTextView`'s undoable editing path (e.g., `Clear Done`).
    func applyExternalReplacement(_ newText: String, selection: NSRange?, undoActionName: String?) {
        guard isEditable else { return }
        let fullRange = NSRange(location: 0, length: (string as NSString).length)
        guard shouldChangeText(in: fullRange, replacementString: newText) else { return }
        textStorage?.replaceCharacters(in: fullRange, with: newText)
        didChangeText()
        let maxLen = (string as NSString).length
        let clampedSelection = if let selection {
            NSRange(
                location: min(max(0, selection.location), maxLen),
                length: min(max(0, selection.length), maxLen - min(max(0, selection.location), maxLen))
            )
        } else {
            NSRange(location: min(selectedRange().location, maxLen), length: 0)
        }
        setSelectedRange(clampedSelection)
        if let undoActionName {
            undoManager?.setActionName(undoActionName)
        }
    }

    /// Loads external document text (initial load, retry, `Start Fresh`, or fixture) without adding an undo step.
    func loadDocumentText(_ newText: String, moveCaretToEnd: Bool) {
        undoManager?.disableUndoRegistration()
        textStorage?.setAttributedString(NSAttributedString(string: newText, attributes: baseTypingAttributes()))
        undoManager?.enableUndoRegistration()
        undoManager?.removeAllActions()
        let length = (string as NSString).length
        if moveCaretToEnd {
            setSelectedRange(NSRange(location: length, length: 0))
        } else {
            let clamped = min(selectedRange().location, length)
            setSelectedRange(NSRange(location: clamped, length: 0))
        }
        restyleDocument(force: true)
    }

    /// Toggles the task checkbox at `lineIndex` via a minimal 1-character undoable replacement.
    @discardableResult
    func toggleCheckbox(atLineIndex lineIndex: Int) -> Bool {
        guard isEditable,
              let edit = MarkdownSyntax.toggleTaskAtLine(in: string, lineIndex: lineIndex)
        else { return false }
        let preservedSelection = selectedRange()
        guard shouldChangeText(in: edit.range, replacementString: edit.replacement) else { return false }
        textStorage?.replaceCharacters(in: edit.range, with: edit.replacement)
        didChangeText()
        let maxLen = (string as NSString).length
        let safeLoc = min(preservedSelection.location, maxLen)
        let safeLen = min(preservedSelection.length, maxLen - safeLoc)
        setSelectedRange(NSRange(location: safeLoc, length: safeLen))
        undoManager?.setActionName(ScratchpadTokens.Copy.undoToggleCheckbox)
        return true
    }

    // MARK: - AppKit Drawing Overrides

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func drawBackground(in rect: NSRect) {
        super.drawBackground(in: rect)
        drawCodeBlockBackgrounds(in: rect)
        drawBlockquoteBars(in: rect)
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        rebuildCheckboxTargets()
        drawCheckboxes(in: dirtyRect)
    }

    private func applyEditResult(_ edit: MarkdownSyntax.EditResult, undoActionName: String) {
        applyExternalReplacement(edit.text, selection: edit.selection, undoActionName: undoActionName)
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
        textView.insertionPointColor = ScratchpadTokens.Palette.editorAccent
        textView.linkTextAttributes = [
            .foregroundColor: ScratchpadTokens.Palette.editorAccent,
            .underlineStyle: NSUnderlineStyle.single.rawValue,
            .cursor: NSCursor.pointingHand,
        ]
        textView.textContainerInset = ScratchpadTokens.Layout.editorInset
        textView.setAccessibilityIdentifier(ScratchpadTokens.Identifier.editor)
        textView.setAccessibilityLabel(ScratchpadTokens.Copy.editorLabel)
    }

    /// Synchronizes external model changes, live restyling, and undoable `Clear Done` callbacks.
    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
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
            model.onApplyClearDone = { [weak view] updatedText in
                view?.applyExternalReplacement(
                    updatedText,
                    selection: nil,
                    undoActionName: ScratchpadTokens.Copy.undoClearDone
                )
            }
            sync(model: model)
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
            guard !isSyncingFromModel, let view = notification.object as? ScratchpadTextView else { return }
            view.restyleDocument(force: true)
            model.userDidEditText(view.string)
        }

        func textViewDidChangeSelection(_ notification: Notification) {
            guard !isSyncingFromModel, let view = notification.object as? ScratchpadTextView else { return }
            view.restyleDocument(force: false)
        }
    }
}
