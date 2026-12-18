// Key-routing tests for `LauncherPanel`, IME composition deferral, and Command+U uninstall gating.

import AppKit
@testable import SweetMX
import XCTest

/// Tests `LauncherPanel` key-event routing (Escape, arrows, Return, Option-Return, IME composition)
/// and Command+U uninstall shortcut gating across modes and responder types.
@MainActor
final class LauncherPanelKeyRoutingTests: XCTestCase {
    private enum KeyFixture {
        static let uninstallCharacter = "u"
        static let backspaceKeyCode: UInt16 = 51
        static let uninstallKeyCode: UInt16 = 32
    }

    private var harness: LauncherTestHarness!

    private var model: LauncherModel {
        get { harness.model }
        set { harness.model = newValue }
    }

    override static func setUp() {
        super.setUp()
        OverlayScrollBars.pin()
    }

    override func setUp() async throws {
        try await super.setUp()
        harness = LauncherTestHarness()
    }

    override func tearDown() async throws {
        harness?.model.hide()
        harness = nil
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

    // MARK: - Panel Key Routing

    func testPanelEscapeWithTextClearsSelectionAndDismisses() throws {
        try harness.seedClipboardHistory([ClipboardItem(content: "hello")])
        let controller = LauncherController(model: model)
        model.show(mode: .clipboard)
        XCTAssertEqual(model.selection, 0)
        model.query = "abc"

        try controller.panel.sendEvent(keyEvent(LauncherKeyCode.escape))

        XCTAssertEqual(model.query, "")
        XCTAssertNil(model.selection)
        XCTAssertFalse(model.isPresented)
    }

    func testPanelEscapeWithEmptyTextDismisses() throws {
        let controller = LauncherController(model: model)
        model.show()
        XCTAssertEqual(model.query, "")

        try controller.panel.sendEvent(keyEvent(LauncherKeyCode.escape))

        XCTAssertFalse(model.isPresented)
    }

    func testPanelArrowKeysNavigateSelection() throws {
        try harness.seedClipboardHistory([ClipboardItem(content: "one"), ClipboardItem(content: "two")])
        let controller = LauncherController(model: model)
        model.show(mode: .clipboard)
        XCTAssertEqual(model.selection, 0)

        try controller.panel.sendEvent(keyEvent(LauncherKeyCode.downArrow))
        XCTAssertEqual(model.selection, 1)

        try controller.panel.sendEvent(keyEvent(LauncherKeyCode.upArrow))
        XCTAssertEqual(model.selection, 0)
    }

    func testPanelReturnActivatesSelection() throws {
        try harness.seedClipboardHistory([ClipboardItem(content: "hello")])
        let controller = LauncherController(model: model)
        model.show(mode: .clipboard)

        try controller.panel.sendEvent(keyEvent(LauncherKeyCode.returnKey, characters: "\r"))

        XCTAssertEqual(harness.pasteboard.string(forType: .string), "hello")
    }

    func testPanelOptionReturnCopiesClip() throws {
        try harness.seedClipboardHistory([ClipboardItem(content: "hello")])
        let controller = LauncherController(model: model)
        model.show(mode: .clipboard)

        try controller.panel.sendEvent(keyEvent(LauncherKeyCode.returnKey, characters: "\r", modifiers: .option))

        XCTAssertEqual(harness.pasteboard.string(forType: .string), "hello")
        XCTAssertTrue(harness.eventSource.pasteTargets.isEmpty, "Copy must not paste")
    }

    func testPanelLeavesReservedKeysToInputMethodWhileComposing() throws {
        let controller = LauncherController(model: model)
        model.show()
        let textView = NSTextView(frame: NSRect(x: 0, y: 0, width: 100, height: 20))
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 100, height: 20))
        container.addSubview(textView)
        controller.panel.contentView = container
        XCTAssertTrue(controller.panel.makeFirstResponder(textView))
        textView.setMarkedText("あ", selectedRange: NSRange(location: 0, length: 1), replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertTrue(textView.hasMarkedText())

        try controller.panel.sendEvent(keyEvent(LauncherKeyCode.escape))

        XCTAssertTrue(model.isPresented, "Esc must reach the input method, not dismiss the launcher")
    }

    // MARK: - Uninstall Key

    func testCommandUPassesThroughWhenUninstallIsOff() throws {
        model = harness.makeModel(uninstallEnabled: false)
        let controller = LauncherController(model: model)
        model.show()
        model.select(0)
        XCTAssertNotNil(model.selectedAppPath)
        let event = try keyEvent(KeyFixture.uninstallKeyCode, characters: KeyFixture.uninstallCharacter, modifiers: .command)

        let key = try XCTUnwrap(LauncherPanel.launcherKey(for: event))

        XCTAssertEqual(controller.panel.keyHandler?(key), false, "Off: the key must pass through as before the feature")
        XCTAssertNil(controller.panel.attachedSheet)
        XCTAssertFalse(model.uninstall.isEnabled)
    }

    func testUninstallSwitchIsOnByDefaultAndReadLive() {
        let preferences = IsolatedPreferences()
        let settings = preferences.uninstallSettings
        XCTAssertTrue(settings.isEnabled, "Uninstall must be enabled when the preference is unset")

        preferences.defaults.set(false, forKey: UninstallSettings.preferenceKey)
        XCTAssertFalse(settings.isEnabled, "An explicit false opt-out must apply without a new value")

        // String opt-outs (e.g., `defaults write ... false` without `-bool`, or launch arguments)
        // and malformed values must fail closed rather than leaving uninstall enabled.
        for disabledValue in ["false", "NO", "0", "off"] {
            preferences.defaults.set(disabledValue, forKey: UninstallSettings.preferenceKey)
            XCTAssertFalse(settings.isEnabled, "Expected '\(disabledValue)' to disable uninstall")
        }

        for enabledValue in ["true", "YES", "1"] {
            preferences.defaults.set(enabledValue, forKey: UninstallSettings.preferenceKey)
            XCTAssertTrue(settings.isEnabled, "Expected '\(enabledValue)' to keep uninstall enabled")
        }

        preferences.defaults.set(true, forKey: UninstallSettings.preferenceKey)
        XCTAssertTrue(settings.isEnabled)

        preferences.defaults.removeObject(forKey: UninstallSettings.preferenceKey)
        XCTAssertTrue(settings.isEnabled, "Removing the opt-out must restore the default-on state")
    }

    func testPresentRefusesWhenUninstallIsOff() {
        model = harness.makeModel(uninstallEnabled: false)
        model.show()
        model.select(0)
        let path = model.selectedAppPath ?? ""
        XCTAssertFalse(path.isEmpty)

        UninstallPrompt.present(bundlePath: path, for: model, over: NSWindow())

        XCTAssertFalse(model.uninstall.isInFlight)
        XCTAssertNil(model.status)
    }

    func testCommandUOpensNothingInClipboardMode() throws {
        try harness.seedClipboardHistory([ClipboardItem(content: "hello")])
        let controller = LauncherController(model: model)
        model.show(mode: .clipboard)
        let event = try keyEvent(KeyFixture.uninstallKeyCode, characters: KeyFixture.uninstallCharacter, modifiers: .command)

        let key = try XCTUnwrap(LauncherPanel.launcherKey(for: event))

        XCTAssertEqual(controller.panel.keyHandler?(key), false, "Clipboard mode has no uninstall; the key must pass through")
        XCTAssertNil(controller.panel.attachedSheet)
        XCTAssertNil(model.selectedAppPath)
    }

    /// In app mode the key is always consumed, even with nothing highlighted,
    /// so a stray press never types a "u" into the search field; no prompt opens and no state changes.
    func testCommandUIsConsumedWithoutSelection() throws {
        let controller = LauncherController(model: model)
        model.show()
        model.select(-1)
        XCTAssertNil(model.selectedAppPath)
        let selectionBefore = model.selection
        let event = try keyEvent(KeyFixture.uninstallKeyCode, characters: KeyFixture.uninstallCharacter, modifiers: .command)

        let key = try XCTUnwrap(LauncherPanel.launcherKey(for: event))
        let consumed = controller.panel.keyHandler?(key)

        XCTAssertEqual(consumed, true)
        XCTAssertNil(controller.panel.attachedSheet)
        XCTAssertEqual(model.selection, selectionBefore)
    }

    func testCommandUIsReservedInAppMode() throws {
        let command = try keyEvent(KeyFixture.uninstallKeyCode, characters: KeyFixture.uninstallCharacter, modifiers: .command)
        XCTAssertEqual(LauncherPanel.launcherKey(for: command), .uninstall(isRepeat: false))

        for extra: NSEvent.ModifierFlags in [.shift, .option, .control] {
            let event = try keyEvent(KeyFixture.uninstallKeyCode, characters: KeyFixture.uninstallCharacter, modifiers: [.command, extra])
            XCTAssertNil(LauncherPanel.launcherKey(for: event), "Command alone must match")
        }
        let plain = try keyEvent(KeyFixture.uninstallKeyCode, characters: KeyFixture.uninstallCharacter)
        XCTAssertNil(LauncherPanel.launcherKey(for: plain), "A plain u is typing")
    }

    func testBackspaceStillEditsSearchField() throws {
        let backspace = try keyEvent(KeyFixture.backspaceKeyCode, characters: "\u{7F}")
        XCTAssertNil(LauncherPanel.launcherKey(for: backspace))
        let commandBackspace = try keyEvent(KeyFixture.backspaceKeyCode, characters: "\u{7F}", modifiers: .command)
        XCTAssertNil(LauncherPanel.launcherKey(for: commandBackspace))
        XCTAssertNotEqual(LauncherPanel.launcherKey(for: commandBackspace), .uninstall(isRepeat: false))
    }

    func testCommandURepeatIsConsumedAndOpensNothing() throws {
        let controller = LauncherController(model: model)
        model.show()
        model.select(0)
        XCTAssertNotNil(model.selectedAppPath)
        let event = try keyEvent(
            KeyFixture.uninstallKeyCode,
            characters: KeyFixture.uninstallCharacter,
            modifiers: .command,
            isARepeat: true
        )

        let key = try XCTUnwrap(LauncherPanel.launcherKey(for: event))

        XCTAssertEqual(key, .uninstall(isRepeat: true))
        XCTAssertEqual(controller.panel.keyHandler?(key), true)
        XCTAssertNil(controller.panel.attachedSheet)
    }

    /// The uninstall key belongs to the search field's editor only; a read-only text view such as the
    /// clip preview must keep it, unlike the delete key.
    func testCommandUIsNotRoutedFromReadOnlyTextView() {
        let readOnly = NSTextView(frame: .zero)
        readOnly.isEditable = false

        XCTAssertFalse(LauncherPanel.routes(.uninstall(isRepeat: false), firstResponder: readOnly))
        XCTAssertTrue(LauncherPanel.routes(.deleteClip(isRepeat: false), firstResponder: readOnly))
    }

    func testSelectedAppPathFollowsSelectionInAppModeOnly() {
        model.show()
        XCTAssertGreaterThan(model.apps.rows.count, 1)
        model.select(0)
        XCTAssertEqual(model.selectedAppPath, model.apps.rows[0].id)
        model.select(1)
        XCTAssertEqual(model.selectedAppPath, model.apps.rows[1].id)

        model.show(mode: .clipboard)
        XCTAssertNil(model.selectedAppPath)
    }

    func testSelectAppFindsCurrentIndexOrDoesNothing() {
        model.show()
        XCTAssertGreaterThan(model.apps.rows.count, 1)
        let movedPath = model.apps.rows[1].id
        model.select(0)

        XCTAssertEqual(model.selectApp(path: movedPath), 1)
        XCTAssertEqual(model.selectedAppPath, movedPath)

        model.select(-1)
        XCTAssertNil(model.selectApp(path: "/Applications/Gone.app"))
        XCTAssertNil(model.selection)
        XCTAssertNil(model.selectedAppPath)
    }
}
