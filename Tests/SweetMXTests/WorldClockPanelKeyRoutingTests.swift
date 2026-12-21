// Key-routing, IME deferral, editing chord, and rapid-toggle tests for `WorldClockPanel` and `WorldClockController`.

import AppKit
@testable import SweetMX
import XCTest

/// Verifies `WorldClockPanel` key interception (`Esc`, IME `hasMarkedText()`, `↑`/`↓`/`⏎`, `⌘F`),
/// `EditingShortcut` dispatch, and rapid toggle cancellation during close fades.
@MainActor
final class WorldClockPanelKeyRoutingTests: XCTestCase {
    private enum KeyFixture {
        static let focusKeyCode: UInt16 = 3
        static let selectAllKeyCode: UInt16 = 0
        static let copyKeyCode: UInt16 = 8
        static let pasteKeyCode: UInt16 = 9
        static let cutKeyCode: UInt16 = 7
        static let undoKeyCode: UInt16 = 6
        static let istanbulTZ = "Europe/Istanbul"
        static let closeSettleWait = Duration.milliseconds(220)
    }

    /// Captures standard editing actions forwarded via `performKeyEquivalent` without touching the system clipboard.
    private final class SpyTextView: NSTextView {
        var recordedActions: [String] = []

        override func selectAll(_ sender: Any?) {
            recordedActions.append("selectAll:")
            super.selectAll(sender)
        }

        override func copy(_: Any?) {
            recordedActions.append("copy:")
        }

        override func paste(_: Any?) {
            recordedActions.append("paste:")
        }

        override func cut(_: Any?) {
            recordedActions.append("cut:")
        }

        @objc func undo(_: Any?) {
            recordedActions.append("undo:")
        }
    }

    private var preferences: IsolatedPreferences!
    private var controller: WorldClockController!

    override func setUp() async throws {
        try await super.setUp()
        preferences = IsolatedPreferences()
        let tz = try XCTUnwrap(TimeZone(identifier: KeyFixture.istanbulTZ))
        let model = WorldClockModel(preferences: preferences.defaults, now: Date(), homeTimeZone: tz)
        controller = WorldClockController(model: model, screenProvider: { NSScreen.main ?? NSScreen.screens.first })
    }

    override func tearDown() async throws {
        controller?.panel.orderOut(nil)
        controller = nil
        preferences = nil
        try await super.tearDown()
    }

    private func keyEvent(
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

    func testLayeredEscapeViaPanelSendEvent() throws {
        controller.show()
        controller.model.toggleHomePicker()
        XCTAssertTrue(controller.model.isHomePickerPresented)

        try controller.panel.sendEvent(keyEvent(LauncherKeyCode.escape))
        XCTAssertFalse(controller.model.isHomePickerPresented)
        XCTAssertTrue(controller.isVisible)

        controller.model.setSearchQuery("London")
        try controller.panel.sendEvent(keyEvent(LauncherKeyCode.escape))
        XCTAssertEqual(controller.model.searchQuery, "")
        XCTAssertTrue(controller.isVisible)

        try controller.panel.sendEvent(keyEvent(LauncherKeyCode.escape))
        XCTAssertFalse(controller.isVisible)
    }

    func testEscapeDefersToInputMethodWhileComposing() throws {
        controller.show()
        let textView = NSTextView(frame: NSRect(x: 0, y: 0, width: 120, height: 24))
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 120, height: 24))
        container.addSubview(textView)
        controller.panel.contentView = container
        XCTAssertTrue(controller.panel.makeFirstResponder(textView))
        textView.setMarkedText(
            "あ",
            selectedRange: NSRange(location: 0, length: 1),
            replacementRange: NSRange(location: NSNotFound, length: 0)
        )
        XCTAssertTrue(textView.hasMarkedText())

        try controller.panel.sendEvent(keyEvent(LauncherKeyCode.escape))
        XCTAssertTrue(controller.isVisible, "sendEvent must leave Esc to IME during composition")
        XCTAssertFalse(textView.hasMarkedText(), "Esc must reach the input method to cancel composition")

        textView.setMarkedText(
            "あ",
            selectedRange: NSRange(location: 0, length: 1),
            replacementRange: NSRange(location: NSNotFound, length: 0)
        )
        XCTAssertTrue(textView.hasMarkedText())
        controller.panel.cancelOperation(nil)
        XCTAssertTrue(controller.isVisible, "cancelOperation must leave Esc to IME during composition")
    }

    func testArrowAndReturnRoutingFollowsSearchDropdownState() throws {
        controller.show()

        // Inactive search dropdown lets arrows and Return pass through (`keyHandler` returns false).
        let downEvent = try keyEvent(LauncherKeyCode.downArrow)
        let returnEvent = try keyEvent(LauncherKeyCode.returnKey, characters: "\r")
        XCTAssertEqual(try controller.panel.keyHandler?(XCTUnwrap(WorldClockPanel.worldClockKey(for: downEvent))), false)
        XCTAssertEqual(try controller.panel.keyHandler?(XCTUnwrap(WorldClockPanel.worldClockKey(for: returnEvent))), false)

        // Active search dropdown intercepts ↑ / ↓ / ⏎ to move selection and add the chosen city.
        controller.model.setSearchQuery("San")
        XCTAssertGreaterThan(controller.model.searchResults.count, 1)
        XCTAssertEqual(controller.model.selectedSearchIndex, 0)

        controller.panel.sendEvent(downEvent)
        XCTAssertEqual(controller.model.selectedSearchIndex, 1)

        try controller.panel.sendEvent(keyEvent(LauncherKeyCode.upArrow))
        XCTAssertEqual(controller.model.selectedSearchIndex, 0)

        let expectedCity = controller.model.searchResults[0]
        controller.panel.sendEvent(returnEvent)
        XCTAssertTrue(controller.model.selectedCities.contains(expectedCity))
        XCTAssertEqual(controller.model.searchQuery, "")
    }

    func testCommandFFocusesSearchAndClosesHomePicker() throws {
        controller.show()
        controller.model.toggleHomePicker()
        let initialNonce = controller.model.searchFocusNonce
        let cmdF = try keyEvent(KeyFixture.focusKeyCode, characters: "f", modifiers: .command)

        XCTAssertTrue(controller.panel.performKeyEquivalent(with: cmdF))
        XCTAssertEqual(controller.model.searchFocusNonce, initialNonce + 1)
        XCTAssertFalse(controller.model.isHomePickerPresented)

        let optCmdF = try keyEvent(KeyFixture.focusKeyCode, characters: "f", modifiers: [.command, .option])
        XCTAssertFalse(controller.panel.performKeyEquivalent(with: optCmdF))
        XCTAssertEqual(controller.model.searchFocusNonce, initialNonce + 1)

        // Defer `⌘F` while IME composition holds active marked text on the first responder.
        let textView = NSTextView(frame: NSRect(x: 0, y: 0, width: 120, height: 24))
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 120, height: 24))
        container.addSubview(textView)
        controller.panel.contentView = container
        XCTAssertTrue(controller.panel.makeFirstResponder(textView))
        textView.setMarkedText(
            "あ",
            selectedRange: NSRange(location: 0, length: 1),
            replacementRange: NSRange(location: NSNotFound, length: 0)
        )
        XCTAssertTrue(textView.hasMarkedText())
        XCTAssertFalse(controller.panel.performKeyEquivalent(with: cmdF))
        XCTAssertEqual(controller.model.searchFocusNonce, initialNonce + 1)
    }

    func testEditingShortcutsDispatchToFirstResponder() throws {
        controller.show()
        let textView = SpyTextView(frame: NSRect(x: 0, y: 0, width: 120, height: 24))
        textView.string = "London"
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 120, height: 24))
        container.addSubview(textView)
        controller.panel.contentView = container
        XCTAssertTrue(controller.panel.makeFirstResponder(textView))

        let chords: [(UInt16, String)] = [
            (KeyFixture.selectAllKeyCode, "a"),
            (KeyFixture.copyKeyCode, "c"),
            (KeyFixture.pasteKeyCode, "v"),
            (KeyFixture.cutKeyCode, "x"),
            (KeyFixture.undoKeyCode, "z"),
        ]
        for (code, character) in chords {
            let event = try keyEvent(code, characters: character, modifiers: .command)
            XCTAssertTrue(controller.panel.performKeyEquivalent(with: event), "Expected ⌘\(character) to be handled")
        }

        XCTAssertEqual(textView.recordedActions, ["selectAll:", "copy:", "paste:", "cut:", "undo:"])
    }

    func testRapidToggleMidCloseFadeRestoresInteractionAndTicker() async throws {
        controller.show()
        XCTAssertTrue(controller.isVisible)
        XCTAssertTrue(controller.isMinuteTickerRunning)
        XCTAssertFalse(controller.panel.dropsKeyEvents)
        XCTAssertFalse(controller.panel.ignoresMouseEvents)

        controller.hide()
        XCTAssertFalse(controller.isVisible)
        XCTAssertFalse(controller.isMinuteTickerRunning)
        XCTAssertTrue(controller.panel.dropsKeyEvents)
        XCTAssertTrue(controller.panel.ignoresMouseEvents)

        // Immediately toggle open before the close fade completes.
        controller.toggle()
        XCTAssertTrue(controller.isVisible)
        XCTAssertTrue(controller.isMinuteTickerRunning)
        XCTAssertFalse(controller.panel.dropsKeyEvents)
        XCTAssertFalse(controller.panel.ignoresMouseEvents)

        // Wait past closeDuration to prove the cancelled fade did not order out the reopened panel
        // and the cancelled ticker task did not clear the replacement ticker handle.
        try await Task.sleep(for: KeyFixture.closeSettleWait)
        XCTAssertTrue(controller.isVisible)
        XCTAssertTrue(controller.panel.isVisible)
        XCTAssertTrue(controller.isMinuteTickerRunning)
        XCTAssertFalse(controller.panel.dropsKeyEvents)
        XCTAssertFalse(controller.panel.ignoresMouseEvents)
    }
}
