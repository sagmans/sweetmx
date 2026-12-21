// Floating, non-activating, resizable borderless NSPanel for Quick Scratchpad.
//
// Stays visible over active apps and Spaces without stealing application activation, forwards
// standard `EditingShortcut` and `ScratchpadShortcut` chords because SweetMX has no main menu,
// and dismisses on `Esc` only when the active text view is not mid-IME composition.

import AppKit

/// Floating Liquid Glass panel container for Quick Scratchpad.
final class ScratchpadPanel: FloatingPanel {
    /// Invoked when the user presses `Esc` outside an active IME marked-text composition.
    var onEscape: (() -> Void)?

    init(contentRect: NSRect) {
        // Omit `.transient` so the floating scratchpad stays visible beside other apps across Spaces.
        super.init(
            contentRect: contentRect,
            styleMask: [.nonactivatingPanel, .fullSizeContentView, .borderless, .resizable],
            collectionBehavior: [.canJoinAllSpaces, .fullScreenAuxiliary]
        )
        minSize = ScratchpadTokens.Layout.minSize
        maxSize = ScratchpadTokens.Layout.maxSize
    }

    /// Intercepts `Esc` to dismiss only when no IME composition is active on the first responder.
    override func sendEvent(_ event: NSEvent) {
        if shouldDropKeyEvent(event) {
            return
        }
        if event.type == .keyDown,
           event.keyCode == LauncherKeyCode.escape,
           !hasActiveMarkedText()
        {
            onEscape?()
            return
        }
        super.sendEvent(event)
    }

    /// Routes standard editing chords (`⌘A/C/V/X/Z/⇧Z`) and Markdown formatting chords (`⌘B/I/E/⇧X/⏎`).
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard !dropsKeyEvents else { return false }
        if EditingShortcut.dispatch(event, from: self) {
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

    /// Routes responder-chain cancel commands to dismissal outside IME composition.
    override func handleCancelOperation() -> Bool {
        onEscape?()
        return true
    }
}
