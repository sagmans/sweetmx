// Non-activating floating NSPanel and reserved key routing for World Clock.
//
// Mirrors `LauncherPanel` window behavior so World Clock floats above full-screen apps without
// activating SweetMX, reuses `EditingShortcut` and `LauncherKeyCode` directly without duplicating
// chord tables, and defers Escape/navigation keys during active IME text composition.

import AppKit

/// Key intents intercepted by `WorldClockPanel` and translated by `WorldClockController`.
enum WorldClockKey: Equatable {
    case up
    case down
    case confirm
    case escape
    case focusSearch
}

/// Borderless, non-activating floating panel hosting `WorldClockView`.
final class WorldClockPanel: FloatingPanel {
    /// Character bound with Command to return keyboard focus to the city search field.
    private static let focusSearchKey = "f"

    /// Supplied by `WorldClockController`; returning false lets the event continue down the responder chain.
    var keyHandler: ((WorldClockKey) -> Bool)?

    init(contentRect: NSRect) {
        super.init(contentRect: contentRect)
        // Non-activating panels suppress AppKit/SwiftUI active-app hover events when unfocused, so
        // keep pointer motion enabled for activeAlways tracking areas.
        acceptsMouseMovedEvents = true
    }

    /// Maps key-down events into `WorldClockKey` intents while honoring `EditingShortcut.relevantModifiers`.
    static func worldClockKey(for event: NSEvent) -> WorldClockKey? {
        guard event.type == .keyDown else { return nil }
        let held = event.modifierFlags.intersection(EditingShortcut.relevantModifiers)
        switch event.keyCode {
        case LauncherKeyCode.escape:
            return .escape
        case LauncherKeyCode.upArrow:
            return held.isEmpty ? .up : nil
        case LauncherKeyCode.downArrow:
            return held.isEmpty ? .down : nil
        case LauncherKeyCode.returnKey, LauncherKeyCode.keypadEnter:
            return held.isEmpty ? .confirm : nil
        default:
            return nil
        }
    }

    /// Returns true when `event` is an exact `⌘F` search-focus chord without extra modifiers.
    static func isFocusSearchEquivalent(_ event: NSEvent) -> Bool {
        guard event.type == .keyDown else { return false }
        let held = event.modifierFlags.intersection(EditingShortcut.relevantModifiers)
        return held == .command && event.charactersIgnoringModifiers?.lowercased() == focusSearchKey
    }

    /// Routes reserved panel keys before the field editor consumes them, skipping IME composition.
    override func sendEvent(_ event: NSEvent) {
        if shouldDropKeyEvent(event) {
            return
        }
        if !hasActiveMarkedText(),
           let key = Self.worldClockKey(for: event),
           keyHandler?(key) == true
        {
            return
        }
        super.sendEvent(event)
    }

    /// Handles `⌘F` search focus (outside IME composition) before shared editing chords.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard !dropsKeyEvents else { return false }
        if !hasActiveMarkedText(),
           Self.isFocusSearchEquivalent(event),
           keyHandler?(.focusSearch) == true
        {
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    /// Routes AppKit cancel commands to layered Escape handling outside IME composition.
    override func handleCancelOperation() -> Bool {
        keyHandler?(.escape) == true
    }
}
