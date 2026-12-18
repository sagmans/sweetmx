// Floating, non-activating, resizable borderless NSPanel for Quick Scratchpad.
//
// Stays visible over active apps and Spaces without stealing application activation, forwards
// standard `EditingShortcut` and `ScratchpadShortcut` chords because SweetMX has no main menu,
// and dismisses on `Esc` only when the active text view is not mid-IME composition.

import AppKit

/// Floating Liquid Glass panel container for Quick Scratchpad.
final class ScratchpadPanel: NSPanel {
    /// Invoked when the user presses `Esc` outside an active IME marked-text composition.
    var onEscape: (() -> Void)?
    /// Drops stray key events during the brief close fade so closed panels never consume typing.
    var dropsKeyEvents = false

    /// Allows keyboard input and typing inside the `.nonactivatingPanel` window.
    override var canBecomeKey: Bool {
        true
    }

    /// Prevents the floating scratchpad from stealing main-window status from the active app.
    override var canBecomeMain: Bool {
        false
    }

    init(contentRect: NSRect) {
        super.init(
            contentRect: contentRect,
            styleMask: [.nonactivatingPanel, .fullSizeContentView, .borderless, .resizable],
            backing: .buffered,
            defer: false
        )
        level = .floating
        // Intentionally omits `.transient` so the floating scratchpad stays visible beside other apps.
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        hidesOnDeactivate = false
        // Retained by `ScratchpadController` across hide/show cycles without recreating AppKit state.
        isReleasedWhenClosed = false
        minSize = ScratchpadTokens.Layout.minSize
        maxSize = ScratchpadTokens.Layout.maxSize
    }

    /// Intercepts `Esc` to dismiss only when no IME composition is active on the first responder.
    override func sendEvent(_ event: NSEvent) {
        if dropsKeyEvents, event.type == .keyDown || event.type == .keyUp {
            return
        }
        if event.type == .keyDown,
           event.keyCode == LauncherKeyCode.escape,
           (firstResponder as? NSTextView)?.hasMarkedText() != true
        {
            onEscape?()
            return
        }
        super.sendEvent(event)
    }

    /// Routes standard editing chords (`⌘A/C/V/X/Z/⇧Z`) and Markdown formatting chords (`⌘B/I/E/⇧X/⏎`).
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard !dropsKeyEvents else { return false }
        if let shortcut = EditingShortcut.match(event),
           NSApp.sendAction(shortcut.action, to: nil, from: self)
        {
            return true
        }
        if let textView = firstResponder as? ScratchpadTextView,
           let scratchpadShortcut = ScratchpadShortcut.match(event),
           textView.handleShortcut(scratchpadShortcut)
        {
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    /// Routes responder-chain cancel commands to dismissal unless IME composition owns `Esc`.
    override func cancelOperation(_ sender: Any?) {
        if (firstResponder as? NSTextView)?.hasMarkedText() == true {
            super.cancelOperation(sender)
            return
        }
        onEscape?()
    }
}
