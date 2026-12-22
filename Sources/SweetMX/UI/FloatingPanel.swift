// Shared non-activating floating NSPanel base class, hardware key codes, editing chords, and positioning.
//
// Sits in `UI/` beneath `Shell/`, `Scratchpad/`, and `WorldClock/` so every floating overlay
// reuses one `.nonactivatingPanel` configuration, `dropsKeyEvents` lifecycle, close-fade task
// management, IME-safe cancel routing, and multi-display cursor-screen placement without cyclic edges.

import AppKit

/// Hardware key codes reserved by floating panels so focused field editors cannot consume them first.
enum LauncherKeyCode {
    static let escape: UInt16 = 53
    static let upArrow: UInt16 = 126
    static let downArrow: UInt16 = 125
    static let returnKey: UInt16 = 36
    /// Shared hardware code for sheets and Scratchpad; `launcherKey(for:)` matches `returnKey` only.
    static let keypadEnter: UInt16 = 76
}

/// A standard editing chord and the responder action it stands for.
///
/// SweetMX runs without a main menu bar, so panels translate these chords directly for their
/// focused field editors and decline unrecognized chords so global hotkeys continue working.
struct EditingShortcut: Equatable {
    let key: String
    let modifiers: NSEvent.ModifierFlags
    let action: Selector

    /// Undo and redo are not declared on `NSResponder`, so they are named by selector string.
    private static let undoAction = Selector(("undo:"))
    private static let redoAction = Selector(("redo:"))

    /// Masks out non-chord flags (Caps Lock, Fn, numeric pad) so stray hardware bits cannot break matching.
    static let relevantModifiers: NSEvent.ModifierFlags = [.command, .control, .option, .shift]

    /// Standard editing chords forwarded to focused text inputs in SweetMX floating panels.
    static let all: [EditingShortcut] = [
        EditingShortcut(key: "a", modifiers: .command, action: #selector(NSText.selectAll(_:))),
        EditingShortcut(key: "c", modifiers: .command, action: #selector(NSText.copy(_:))),
        EditingShortcut(key: "v", modifiers: .command, action: #selector(NSText.paste(_:))),
        EditingShortcut(key: "x", modifiers: .command, action: #selector(NSText.cut(_:))),
        EditingShortcut(key: "z", modifiers: .command, action: undoAction),
        EditingShortcut(key: "z", modifiers: [.command, .shift], action: redoAction),
    ]

    /// The shortcut matching `event`, requiring exact modifier flags so Option/Control variants pass through.
    static func match(_ event: NSEvent) -> EditingShortcut? {
        guard event.type == .keyDown,
              let key = event.charactersIgnoringModifiers?.lowercased() else { return nil }
        let held = event.modifierFlags.intersection(relevantModifiers)
        return all.first { $0.key == key && $0.modifiers == held }
    }

    /// Dispatches a matched editing chord to the key responder chain, with an off-screen fallback for headless tests.
    static func dispatch(_ event: NSEvent, from window: NSWindow) -> Bool {
        guard let shortcut = match(event) else { return false }
        if NSApp.sendAction(shortcut.action, to: nil, from: window) {
            return true
        }
        return NSApp.keyWindow == nil && window.firstResponder?.tryToPerform(shortcut.action, with: window) == true
    }
}

extension NSScreen {
    /// The screen under the mouse pointer, falling back to `NSScreen.main` when between displays.
    static var activeUnderPointer: NSScreen? {
        let mouse = NSEvent.mouseLocation
        return screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? main
    }
}

extension NSPanel {
    /// Fade duration matched to Reduce Motion so closing windows never outlive their SwiftUI transition.
    static func closeFadeDuration() -> Double {
        NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            ? DesignTokens.Motion.reducedFade
            : DesignTokens.Motion.closeDuration
    }

    /// Anchors a floating panel horizontally centered on `screen` at `verticalAnchor` from the top edge.
    func positionAnchored(
        on screen: NSScreen,
        size: NSSize,
        verticalAnchor: CGFloat = DesignTokens.Layout.verticalAnchor
    ) {
        let area = screen.visibleFrame
        // Screen coordinates grow upward, so the anchor is measured down from the top of the area.
        let topEdge = area.maxY - area.height * verticalAnchor
        let origin = NSPoint(x: area.midX - size.width / 2, y: topEdge - size.height)
        // Clamp so a small screen or low anchor never leaves part of the panel off screen.
        let clampedX = min(max(origin.x, area.minX), max(area.minX, area.maxX - size.width))
        let clampedY = min(max(origin.y, area.minY), max(area.minY, area.maxY - size.height))
        setFrame(NSRect(origin: NSPoint(x: clampedX, y: clampedY), size: size), display: true)
    }
}

/// Borderless, floating, non-activating `NSPanel` base class shared by SweetMX overlays.
///
/// Owns the close-fade `Task`, `dropsKeyEvents` input suppression, `EditingShortcut` fallback,
/// and IME-safe `cancelOperation` delegation so subclasses only declare feature-specific key intents.
class FloatingPanel: NSPanel {
    private var closeTask: Task<Void, Never>?

    /// Drops key events during the brief close fade so dismissing windows never intercept typing.
    private(set) var dropsKeyEvents = false

    /// Allows search fields and sliders inside `.nonactivatingPanel` windows to take keyboard focus.
    override var canBecomeKey: Bool {
        true
    }

    /// Floating overlays never claim main-window status from the foreground application.
    override var canBecomeMain: Bool {
        false
    }

    init(
        contentRect: NSRect,
        // Omit `.fullSizeContentView` because borderless panels have no titlebar chrome to extend under.
        styleMask: NSWindow.StyleMask = [.nonactivatingPanel, .borderless],
        collectionBehavior: NSWindow.CollectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
    ) {
        super.init(
            contentRect: contentRect,
            styleMask: styleMask,
            backing: .buffered,
            defer: false
        )
        level = .floating
        self.collectionBehavior = collectionBehavior
        isOpaque = false
        backgroundColor = .clear
        // Disable WindowServer shadows so macOS never traces square or aliased dark rims around rounded glass.
        hasShadow = false
        // Panels never activate SweetMX, so deactivate-hide would desync from controller visibility.
        hidesOnDeactivate = false
        // Controllers retain panels across show/hide cycles without rebuilding AppKit window state.
        isReleasedWhenClosed = false
    }

    isolated deinit {
        closeTask?.cancel()
    }

    /// Subclass hook invoked for non-composition `.keyDown` events; return true when handled.
    func handleKeyDown(_: NSEvent) -> Bool {
        false
    }

    /// Subclass hook invoked for feature-specific key equivalents outside IME composition.
    func handleKeyEquivalent(_: NSEvent) -> Bool {
        false
    }

    /// Subclass hook invoked when `Esc` / cancel arrives outside active IME composition.
    func handleCancelOperation() -> Bool {
        false
    }

    /// Drops stray key traffic during fade-out and delegates non-composition key-downs to `handleKeyDown(_:)`.
    override func sendEvent(_ event: NSEvent) {
        if shouldDropKeyEvent(event) {
            return
        }
        if event.type == .keyDown, !hasActiveMarkedText(), handleKeyDown(event) {
            return
        }
        super.sendEvent(event)
    }

    /// Dispatches standard editing chords and feature equivalents while respecting close-fade input suppression.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard !dropsKeyEvents else { return false }
        if EditingShortcut.dispatch(event, from: self) {
            return true
        }
        if !hasActiveMarkedText(), handleKeyEquivalent(event) {
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    /// Defers cancel commands to IME composition while active, otherwise invokes `handleCancelOperation()`.
    override func cancelOperation(_ sender: Any?) {
        guard !dropsKeyEvents else { return }
        if hasActiveMarkedText() {
            super.cancelOperation(sender)
            return
        }
        if !handleCancelOperation() {
            super.cancelOperation(sender)
        }
    }
}

extension FloatingPanel {
    /// Cancels any in-flight close fade and re-enables keyboard and pointer interaction for reuse.
    func cancelCloseFade() {
        closeTask?.cancel()
        closeTask = nil
        ignoresMouseEvents = false
        dropsKeyEvents = false
    }

    /// Suspends input immediately and orders out the panel once the close animation finishes.
    func scheduleCloseFadeIfVisible(onOrderOut: @escaping @MainActor () -> Void = {}) {
        guard isVisible, closeTask == nil else { return }
        let duration = NSPanel.closeFadeDuration()
        ignoresMouseEvents = true
        dropsKeyEvents = true
        closeTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(duration))
            guard let self, !Task.isCancelled else { return }
            closeTask = nil
            orderOut(nil)
            onOrderOut()
        }
    }

    /// True when the active field editor or text view holds an uncommitted IME composition range.
    func hasActiveMarkedText() -> Bool {
        (firstResponder as? NSTextView)?.hasMarkedText() == true
    }

    /// True for key-down/key-up events that must be swallowed while the close fade runs.
    private func shouldDropKeyEvent(_ event: NSEvent) -> Bool {
        dropsKeyEvents && (event.type == .keyDown || event.type == .keyUp)
    }
}
