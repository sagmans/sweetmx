// SwiftUI `NSViewRepresentable` bridge and formatting shortcut matcher for Quick Scratchpad.
//
// Isolates SwiftUI lifecycle synchronization (`ScratchpadEditorView` + `Coordinator`) and Markdown
// shortcut dispatch (`ScratchpadShortcut`) from the core AppKit `ScratchpadTextView` implementation
// so UI hosting and keyboard chord mapping evolve independently without creating file cycles.

import AppKit
import SwiftUI

/// Formatting and task shortcuts claimed by Quick Scratchpad's editor.
enum ScratchpadShortcut {
    /// Wraps or unwraps `**...**` (`⌘B`).
    case bold
    /// Wraps or unwraps `*...*` (`⌘I`).
    case italic
    /// Wraps or unwraps `` `...` `` (`⌘E`).
    case inlineCode
    /// Wraps or unwraps `~~...~~` (`⌘⇧X`).
    case strikethrough
    /// Toggles the caret line's task checkbox or converts bullet/paragraph lines (`⌘⏎`).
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

    /// Symmetric Markdown wrapper inserted by formatting chords (`nil` for structural task toggling).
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

extension ScratchpadTextView {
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
        // Kept rich solely so live Markdown font/color/paragraph styling renders in `NSTextStorage`;
        // `ScratchpadTextView+Pasteboard.swift` still restricts paste, copy, and drag strictly to `.string`.
        textView.isRichText = true
        textView.importsGraphics = false
        textView.allowsImageEditing = false
        textView.usesFontPanel = false
        textView.usesRuler = false
        textView.allowsUndo = true
        textView.drawsBackground = false
        // Disable smart substitutions and auto-links so Markdown syntax stays literal and links stay allowlisted.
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
        /// Starts at `-1` so initial `externalTextRevision == 0` always loads into the text view.
        private var lastAppliedRevision = -1
        private var didInitialLoad = false
        /// Suppresses feedback loops into `model.userDidEditText` while applying external disk replacements.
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

        /// Forwards edited character spans to the styler; `assumeIsolated` is safe because AppKit
        /// calls `NSTextStorageDelegate` synchronously on the main actor for window-hosted views.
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

        /// Restyles after settled edits; skips `isUnmarkingText` so IME unmark flushes once afterward.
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
