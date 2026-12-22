// Shared AppKit synthetic key-event and IME composition helpers for panel key-routing tests.

import AppKit
import XCTest

/// Builds synthetic `NSEvent` key events and active marked-text responders for panel key tests.
@MainActor
enum PanelKeyFixture {
    /// Creates a synthetic `.keyDown` event wrapped in `XCTUnwrap` for deterministic key routing tests.
    static func keyDown(
        _ code: UInt16,
        characters: String = "",
        modifiers: NSEvent.ModifierFlags = [],
        isARepeat: Bool = false
    ) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: modifiers,
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            characters: characters,
            charactersIgnoringModifiers: characters,
            isARepeat: isARepeat,
            keyCode: code
        ))
    }

    /// Installs an `NSTextView` inside `panel`, makes it first responder, and sets active IME marked text.
    static func focusMarkedTextView(in panel: NSWindow, markedText: String = "あ") throws -> NSTextView {
        let frame = NSRect(x: 0, y: 0, width: 120, height: 24)
        let textView = NSTextView(frame: frame)
        let container = NSView(frame: frame)
        container.addSubview(textView)
        panel.contentView = container
        XCTAssertTrue(panel.makeFirstResponder(textView))
        textView.setMarkedText(
            markedText,
            selectedRange: NSRange(location: 0, length: 1),
            replacementRange: NSRange(location: NSNotFound, length: 0)
        )
        XCTAssertTrue(textView.hasMarkedText())
        return textView
    }
}
