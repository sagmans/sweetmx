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
final class WorldClockPanel: NSPanel {
    /// Character bound with Command to return keyboard focus to the city search field.
    private static let focusSearchKey = "f"

    /// Supplied by `WorldClockController`; returning false lets the event continue down the responder chain.
    var keyHandler: ((WorldClockKey) -> Bool)?

    /// Drops stray key events during close fade so a dismissing panel cannot edit or confirm results.
    var dropsKeyEvents = false

    /// Allows the inline search field, slider, and buttons to take keyboard focus without activating the app.
    override var canBecomeKey: Bool {
        true
    }

    /// Prevents the floating panel from taking main-window status.
    override var canBecomeMain: Bool {
        false
    }

    init(contentRect: NSRect) {
        super.init(
            contentRect: contentRect,
            styleMask: [.nonactivatingPanel, .fullSizeContentView, .borderless],
            backing: .buffered,
            defer: false
        )
        level = .floating
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        // Non-activating panels suppress AppKit/SwiftUI active-app hover events when unfocused, so
        // keep pointer motion enabled for activeAlways tracking areas.
        acceptsMouseMovedEvents = true
    }

    /// Maps key-down events into `WorldClockKey` intents while honoring `CopyClipShortcut.relevantModifiers`.
    static func worldClockKey(for event: NSEvent) -> WorldClockKey? {
        guard event.type == .keyDown else { return nil }
        let held = event.modifierFlags.intersection(CopyClipShortcut.relevantModifiers)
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
            guard held == .command,
                  event.charactersIgnoringModifiers?.lowercased() == focusSearchKey
            else { return nil }
            return .focusSearch
        }
    }

    /// Routes reserved panel keys before the field editor consumes them, skipping IME composition.
    override func sendEvent(_ event: NSEvent) {
        if dropsKeyEvents, event.type == .keyDown || event.type == .keyUp {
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

    /// Handles `⌘F` search focus and standard `EditingShortcut` chords in a menu-less agent app.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard !dropsKeyEvents else { return false }
        if Self.worldClockKey(for: event) == .focusSearch, keyHandler?(.focusSearch) == true {
            return true
        }
        if let shortcut = EditingShortcut.match(event), performEditingShortcut(shortcut) {
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    /// Routes AppKit cancel commands to layered Escape handling unless IME composition owns Escape.
    override func cancelOperation(_ sender: Any?) {
        guard !hasActiveMarkedText() else {
            return
        }
        if keyHandler?(.escape) != true {
            super.cancelOperation(sender)
        }
    }

    private func hasActiveMarkedText() -> Bool {
        (firstResponder as? NSTextView)?.hasMarkedText() == true
    }

    private func performEditingShortcut(_ shortcut: EditingShortcut) -> Bool {
        if NSApp.sendAction(shortcut.action, to: nil, from: self) {
            return true
        }
        // Fallback when headless tests send equivalents to an off-screen panel that is not NSApp.keyWindow.
        return NSApp.keyWindow !== self && firstResponder?.tryToPerform(shortcut.action, with: self) == true
    }
}
