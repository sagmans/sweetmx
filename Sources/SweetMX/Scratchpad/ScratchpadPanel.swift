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
    override func handleKeyDown(_ event: NSEvent) -> Bool {
        guard event.keyCode == LauncherKeyCode.escape else { return false }
        onEscape?()
        return true
    }

    /// Routes Markdown formatting chords (`⌘B/I/E/⇧X/⏎`) after shared editing chord dispatch.
    override func handleKeyEquivalent(_ event: NSEvent) -> Bool {
        guard let textView = firstResponder as? ScratchpadTextView,
              let scratchpadShortcut = ScratchpadShortcut.match(event)
        else { return false }
        return textView.handleShortcut(scratchpadShortcut)
    }

    /// Routes responder-chain cancel commands to dismissal outside IME composition.
    override func handleCancelOperation() -> Bool {
        onEscape?()
        return true
    }
}
