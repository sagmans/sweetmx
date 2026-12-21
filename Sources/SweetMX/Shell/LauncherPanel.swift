// Non-activating floating launcher panel, reserved key vocabulary, and manual editing chord table.

import AppKit

/// The launcher keys the shell reserves. A closed set lets the controller map each one to a model
/// intent without knowing anything about raw key codes.
enum LauncherKey: Equatable {
    case up
    case down
    case activate
    case copy
    /// Carries `isRepeat` so held Command-D is swallowed instead of typing into search without re-opening prompts.
    case deleteClip(isRepeat: Bool)
    /// Carries `isRepeat` for the same reason as `deleteClip` while held Command-U repeats.
    case uninstall(isRepeat: Bool)
    case escape
}

/// The copy-clip key chord (Option-Return). One definition is shared by the panel's key routing and the
/// row and footer hints that advertise it, so the chord the panel reserves and the chord the hints name
/// cannot drift.
enum CopyClipShortcut {
    static let key = "\r"
    static let modifiers: NSEvent.ModifierFlags = .option
}

/// A borderless, non-activating panel for the launcher.
///
/// Subclasses `FloatingPanel` so opening never pulls SweetMX in front of apps receiving pasted clips,
/// while intercepting search navigation, activation, copy, delete, and uninstall key intents.
final class LauncherPanel: FloatingPanel {
    /// Match the Command-modified letter for layouts that remap keys while Command is held.
    private static let deleteClipKey = "d"
    /// Same reason as `deleteClipKey`: the character, not the key code, so remapped layouts still work.
    private static let uninstallKey = "u"

    /// The launcher panel, found by type because SwiftUI menu actions have no handle to their window.
    /// The clipboard and uninstall row menus both open their sheets over it.
    static var launcherWindow: NSWindow? {
        NSApp.windows.first { $0 is LauncherPanel }
    }

    /// Set by the controller. Returning false lets the event continue to the responder chain, so a key
    /// the shell declines still behaves as it would in any window.
    var keyHandler: ((LauncherKey) -> Bool)?

    /// Matches the exact modifiers so editing chords stay with the focused field and a stray modifier
    /// cannot turn a copy into a paste. Arrow events also carry non-modifier flags that we ignore here.
    static func launcherKey(for event: NSEvent) -> LauncherKey? {
        guard event.type == .keyDown else { return nil }
        let held = event.modifierFlags.intersection(EditingShortcut.relevantModifiers)
        switch event.keyCode {
        case LauncherKeyCode.escape: return .escape
        case LauncherKeyCode.upArrow: return held.isEmpty ? .up : nil
        case LauncherKeyCode.downArrow: return held.isEmpty ? .down : nil
        case LauncherKeyCode.returnKey:
            if held.isEmpty {
                return .activate
            }
            let isCopyChord = event.charactersIgnoringModifiers == CopyClipShortcut.key
                && held == CopyClipShortcut.modifiers
            return isCopyChord ? .copy : nil
        default:
            guard held == .command, let character = event.characters?.lowercased() else { return nil }
            switch character {
            case deleteClipKey: return .deleteClip(isRepeat: event.isARepeat)
            case uninstallKey: return .uninstall(isRepeat: event.isARepeat)
            default: return nil
            }
        }
    }

    /// Whether a reserved key belongs to the launcher given where the keyboard focus is. A text view that
    /// is not the search field's editor, such as the selectable preview, needs arrows and Return for
    /// its own text navigation, so they pass through to it. A read-only preview can still ask to delete
    /// the selected clip, and Esc closes the launcher from anywhere.
    static func routes(_ key: LauncherKey, firstResponder: NSResponder?) -> Bool {
        if key == .escape {
            return true
        }
        guard let textView = firstResponder as? NSTextView else { return true }
        if case .deleteClip = key, !textView.isEditable {
            return true
        }
        return textView.isFieldEditor
    }

    /// Intercepts reserved keys before the field editor sees them. Skipped during IME composition,
    /// because those keys then confirm or cancel the composed text and must reach the input method.
    override func sendEvent(_ event: NSEvent) {
        if shouldDropKeyEvent(event) {
            return
        }
        // A held Return can outlive a confirmation sheet and reach the next selected clip.
        if !hasActiveMarkedText(),
           let key = Self.launcherKey(for: event),
           Self.routes(key, firstResponder: firstResponder),
           (key == .activate && event.isARepeat) || keyHandler?(key) == true
        {
            return
        }
        super.sendEvent(event)
    }

    /// Handles `Esc` arrived as a responder-chain command when not suppressed by IME composition.
    override func handleCancelOperation() -> Bool {
        keyHandler?(.escape) == true
    }
}
