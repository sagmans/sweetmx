// Unit tests for `UninstallSheetModel` selection, shortcuts, sizing copy, and administrator notes.

import AppKit
@testable import SweetMX
import XCTest

/// Proves selection, Command-A keyboard focus, button sizing copy, localized formatting, and
/// administrator-note decisions of `UninstallSheetModel` using scripted seams only.
@MainActor
final class UninstallSheetModelTests: XCTestCase {
    private typealias Path = UninstallSheetFixture.Path
    private typealias Size = UninstallSheetFixture.Size

    private enum Fixture {
        /// A file name with a right-to-left override and a newline, which must never reach the screen raw.
        static let hostileAppPath = "/Applications/Sam\u{202E}ple\nPro.app"
        static let cleanedHostileName = "Sample Pro"
        /// Key code of "a"; the handler matches the character, the code only builds the event.
        static let aKeyCode: UInt16 = 0
        static let choiceKey = "a"
    }

    private var world: UninstallSheetFixture!

    override static func setUp() {
        super.setUp()
        OverlayScrollBars.pin()
    }

    override func setUp() async throws {
        try await super.setUp()
        world = UninstallSheetFixture()
    }

    override func tearDown() async throws {
        world.launcher.hide()
        world = nil
        try await super.tearDown()
    }

    private func index(of path: String, in model: UninstallSheetModel) throws -> Int {
        try XCTUnwrap(model.rows.firstIndex { $0.item.url.path == path })
    }

    private func size(_ bytes: Int64) -> String {
        DesignTokens.uninstallSize(bytes, locale: UninstallSheetFixture.locale)
    }

    private func commandA(repeat isRepeat: Bool) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0, windowNumber: 0, context: nil,
            characters: Fixture.choiceKey, charactersIgnoringModifiers: Fixture.choiceKey, isARepeat: isRepeat,
            keyCode: Fixture.aKeyCode
        ))
    }

    // MARK: - Choice and Ticks

    func testStartsOnAppOnlyWithNothingTicked() async {
        let model = await world.fullModel()

        XCTAssertEqual(model.phase, .ready)
        XCTAssertEqual(model.choice, .appOnly)
        XCTAssertEqual(model.rows.count, 4)
        XCTAssertFalse(model.rows.contains(where: \.isTicked))
        XCTAssertTrue(model.canConfirm)
    }

    func testListsSelectableRowsBeforeLockedOnes() async {
        let model = await world.fullModel()

        XCTAssertEqual(model.rows.map(\.isLocked), [false, false, false, true])
        XCTAssertEqual(model.rows.last?.item.lock, .protectedByMacOS)
    }

    func testChoosingEverythingTicksOnlyUnlockedRows() async throws {
        let model = await world.fullModel()

        model.setChoice(.everything)

        XCTAssertEqual(model.choice, .everything)
        XCTAssertTrue(model.rows.filter { !$0.isLocked }.allSatisfy(\.isTicked))
        XCTAssertFalse(try model.rows[index(of: Path.container, in: model)].isTicked)
    }

    func testChoosingAppOnlyUnticksEverything() async {
        let model = await world.fullModel()
        model.setChoice(.everything)

        model.setChoice(.appOnly)

        XCTAssertFalse(model.rows.contains(where: \.isTicked))
    }

    func testUntickingOneRowAfterEverythingSelectsNoSegment() async throws {
        let model = await world.fullModel()
        model.setChoice(.everything)

        try model.toggle(index(of: Path.cache, in: model))

        XCTAssertNil(model.choice)
        XCTAssertEqual(model.rows.filter(\.isTicked).count, 2)
    }

    func testTickingEveryUnlockedRowByHandSelectsEverything() async throws {
        let model = await world.fullModel()

        XCTAssertEqual(model.choice, .appOnly)
        for path in [Path.settings, Path.cache] {
            try model.toggle(index(of: path, in: model))
            XCTAssertNil(model.choice)
        }
        try model.toggle(index(of: Path.nameMatch, in: model))

        XCTAssertEqual(model.choice, .everything)
    }

    func testUntickingTheLastRowSelectsAppOnly() async throws {
        let model = await world.fullModel()
        try model.toggle(index(of: Path.cache, in: model))
        XCTAssertNil(model.choice)

        try model.toggle(index(of: Path.cache, in: model))

        XCTAssertEqual(model.choice, .appOnly)
    }

    func testChoosingAppOnlyFromAMixClearsEveryTick() async throws {
        let model = await world.fullModel()
        try model.toggle(index(of: Path.cache, in: model))

        model.setChoice(.appOnly)

        XCTAssertEqual(model.choice, .appOnly)
        XCTAssertFalse(model.rows.contains(where: \.isTicked))
        XCTAssertEqual(model.confirmTitle, "Move 1 item to Trash (\(size(Size.app)))")
    }

    func testChoosingEverythingFromAMixTicksEveryUnlockedRow() async throws {
        let model = await world.fullModel()
        try model.toggle(index(of: Path.cache, in: model))

        model.setChoice(.everything)

        XCTAssertEqual(model.choice, .everything)
        XCTAssertEqual(model.rows.filter(\.isTicked).count, 3)
    }

    // MARK: - Command-A and Row Focus

    func testCommandAFlipsTheChoice() async {
        let model = await world.fullModel()

        model.toggleChoice()
        XCTAssertEqual(model.choice, .everything)
        model.toggleChoice()
        XCTAssertEqual(model.choice, .appOnly)
    }

    func testCommandAFromAMixChoosesEverything() async throws {
        let model = await world.fullModel()
        try model.toggle(index(of: Path.cache, in: model))

        model.toggleChoice()

        XCTAssertEqual(model.choice, .everything)
    }

    func testCommandADoesNothingWhenBlockedRefusedOrMoving() async {
        world.addBundleIDItems()
        world.addSystemExtension()
        let blocked = await world.loadedModel()
        blocked.toggleChoice()
        XCTAssertFalse(blocked.rows.contains(where: \.isTicked))

        let refusedWorld = UninstallSheetFixture()
        refusedWorld.fileSystem.symbolicLinks.insert(Path.app)
        let refused = await refusedWorld.loadedModel()
        refused.toggleChoice()
        XCTAssertFalse(refused.canChoose)
        refusedWorld.launcher.hide()

        let movingWorld = UninstallSheetFixture()
        movingWorld.addBundleIDItems()
        let moving = await movingWorld.loadedModel()
        moving.confirm()
        moving.toggleChoice()
        XCTAssertFalse(moving.rows.contains(where: \.isTicked))
        await moving.moveTask?.value
        movingWorld.launcher.hide()
    }

    func testCommandAKeyFlipsOnceAndIgnoresRepeats() async throws {
        let model = await world.fullModel()

        XCTAssertTrue(try UninstallPrompt.handle(commandA(repeat: false), model: model))
        XCTAssertEqual(model.choice, .everything)
        XCTAssertTrue(try UninstallPrompt.handle(commandA(repeat: true), model: model))
        XCTAssertEqual(model.choice, .everything)
    }

    func testArrowKeysAskForListFocusEvenAtTheEnd() async {
        let model = await world.fullModel()

        model.moveFocus(by: -1)
        model.moveFocus(by: 1)

        XCTAssertEqual(model.listFocusRequests, 2)
    }

    func testLockedRowsNeverToggle() async throws {
        let model = await world.fullModel()
        let locked = try index(of: Path.container, in: model)

        model.toggle(locked)
        model.moveFocus(by: model.rows.count)
        model.toggleFocusedRow()

        XCTAssertEqual(model.focusedRow, locked)
        XCTAssertFalse(model.rows[locked].isTicked)
    }

    func testArrowFocusStopsAtTheEnds() async {
        let model = await world.fullModel()

        model.moveFocus(by: -1)
        XCTAssertEqual(model.focusedRow, model.rows.count - 1)
        model.moveFocus(by: 1)
        XCTAssertEqual(model.focusedRow, model.rows.count - 1)
        model.moveFocus(by: -model.rows.count)
        XCTAssertEqual(model.focusedRow, 0)
        model.toggleFocusedRow()
        XCTAssertTrue(model.rows[0].isTicked)
    }

    // MARK: - Button Title

    func testButtonTitleCountsAppAlone() async {
        let model = await world.fullModel()

        XCTAssertEqual(model.confirmTitle, "Move 1 item to Trash (\(size(Size.app)))")
    }

    func testButtonTitleAddsTickedSizes() async throws {
        let model = await world.fullModel()

        try model.toggle(index(of: Path.settings, in: model))
        try model.toggle(index(of: Path.cache, in: model))

        XCTAssertEqual(model.confirmTitle, "Move 3 items to Trash (\(size(Size.app + Size.settings + Size.cache)))")
    }

    func testButtonTitleSaysAtLeastWhenASizeIsUnknown() async throws {
        let model = await world.fullModel()

        try model.toggle(index(of: Path.nameMatch, in: model))

        XCTAssertEqual(model.confirmTitle, "Move 2 items to Trash (at least \(size(Size.app)))")
    }

    func testButtonTitleHasNoSizeWhenNothingIsKnown() async {
        world.fileSystem.allocatedSizes[Path.app] = nil

        let model = await world.loadedModel()

        XCTAssertEqual(model.confirmTitle, "Move 1 item to Trash")
    }

    // MARK: - Words

    func testSizesFollowTheInjectedLocale() async {
        let model = await world.loadedModel()

        XCTAssertEqual(model.sizeText(Size.app), "52.4 MB")
    }

    func testPermissionSentenceNamesFinderPasswordOnlyForTheApp() async {
        let model = await world.loadedModel()
        let denied = UninstallItemResult.Outcome.notMoved(.permissionDenied)

        XCTAssertEqual(
            model.sentence(for: UninstallItemResult(url: world.appURL, isApp: true, outcome: denied)),
            DesignTokens.Copy.uninstallReason(.permissionDenied, isApp: true)
        )
        XCTAssertEqual(
            model.sentence(for: UninstallItemResult(url: URL(fileURLWithPath: Path.cache), isApp: false, outcome: denied)),
            DesignTokens.Copy.uninstallItemPermissionDenied
        )
        XCTAssertNotEqual(
            DesignTokens.Copy.uninstallReason(.permissionDenied, isApp: true),
            DesignTokens.Copy.uninstallItemPermissionDenied
        )
    }

    func testNamesAreCleanedBeforeTheTargetResolves() {
        world.launcher.show(mode: .applications)
        let model = UninstallSheetModel(bundlePath: Fixture.hostileAppPath, launcher: world.launcher)

        XCTAssertEqual(model.displayName, Fixture.cleanedHostileName)
        XCTAssertEqual(model.itemName(URL(fileURLWithPath: Fixture.hostileAppPath)), Fixture.cleanedHostileName + ".app")
    }

    // MARK: - Administrator Line

    func testAdministratorLineFollowsTheFinderPolicy() async {
        world.makeAppFolderReadOnly()

        let handOff = await world.loadedModel()
        XCTAssertEqual(handOff.administratorNote, DesignTokens.Copy.uninstallFinderWillAsk)
        XCTAssertTrue(handOff.canConfirm)

        let manualWorld = UninstallSheetFixture(finderHandOffEnabled: false)
        manualWorld.makeAppFolderReadOnly()
        let manual = await manualWorld.loadedModel()
        XCTAssertEqual(manual.administratorNote, DesignTokens.Copy.uninstallMayNeedAdministrator)
        XCTAssertTrue(manual.canConfirm)
        manualWorld.launcher.hide()
    }

    func testNoAdministratorLineForAWritableFolder() async {
        let model = await world.loadedModel()

        XCTAssertNil(model.administratorNote)
    }
}
