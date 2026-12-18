// Tests for uninstall sheet confirmation guards, index locking, move execution, and exit actions.

import AppKit
@testable import SweetMX
import XCTest

/// Proves uninstall sheet confirmation guards, index readiness locking, move execution, pending
/// result hand-offs, and exit actions (`showInFinder`, notice links) using scripted seams only.
@MainActor
final class UninstallSheetExecutionTests: XCTestCase {
    private typealias Path = UninstallSheetFixture.Path

    private enum Fixture {
        static let permissionCode = 513
        static let vendorPage = "https://example.com/uninstall"
        static let unsafeLink = "file:///etc/hosts"
        static let otherAppPath = "/Applications/Other.app"
        static let otherAppName = "Other"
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

    // MARK: - When Confirming Is Off

    func testCannotConfirmWhileScanning() {
        world.launcher.show(mode: .applications)
        let model = UninstallSheetModel(bundlePath: Path.app, launcher: world.launcher)

        XCTAssertEqual(model.phase, .scanning)
        XCTAssertFalse(model.canConfirm)
    }

    func testRefusalShowsNoDestructiveAction() async {
        world.fileSystem.symbolicLinks.insert(Path.app)

        let model = await world.loadedModel()

        XCTAssertEqual(model.refusal, .symlinkedApp)
        XCTAssertNil(model.target)
        XCTAssertTrue(model.isBlocked)
        XCTAssertFalse(model.canConfirm)
        model.confirm()
        XCTAssertEqual(model.phase, .ready)
        XCTAssertTrue(world.fileSystem.trashItemCalls.isEmpty)
    }

    func testRefusedAndBlockedSheetsDoNotAsk() async {
        world.addSystemExtension()
        let blocked = await world.loadedModel()
        XCTAssertEqual(blocked.title, DesignTokens.Copy.uninstallRefusedTitle(Path.displayName))

        let ready = UninstallSheetFixture()
        let model = await ready.loadedModel()
        XCTAssertEqual(model.title, DesignTokens.Copy.uninstallTitle(Path.displayName))
        ready.launcher.hide()
    }

    /// The window title and its spoken label follow the loaded title, so a blocked sheet stops asking.
    func testLoadReportsTheRefusedTitleToTheWindow() async {
        world.addSystemExtension()
        world.launcher.show(mode: .applications)
        let model = UninstallSheetModel(bundlePath: Path.app, launcher: world.launcher)
        var reported: [String] = []
        model.onTitleChange = { reported.append($0) }

        model.start()
        await model.loadTask?.value

        XCTAssertEqual(reported, [DesignTokens.Copy.uninstallRefusedTitle(Path.displayName)])
    }

    /// A related file's name can carry a right-to-left override that would make the shown path lie.
    func testShownPathsCleanTheFileName() async {
        let override = "\u{202E}"
        let spoofed = Path.home + "/Library/Application Support/" + Path.displayName + override + "fdp.exe"
        world.put(spoofed, size: nil)

        let model = await world.loadedModel()
        let url = URL(fileURLWithPath: spoofed)

        XCTAssertFalse(model.fullPath(url).contains(override))
        XCTAssertFalse(model.displayPath(url).contains(override))
        XCTAssertTrue(model.fullPath(url).hasPrefix(Path.home + "/Library/Application Support/"))
    }

    /// A parent folder name can carry the override too, and the header path is the person's main check
    /// of which app goes, so every component is cleaned, in the header, its help text and every row.
    func testShownPathsCleanEveryFolderName() {
        let override = "\u{202E}"
        let appPath = Path.home + "/Applications/Tools" + override + "slooT/Sample.app"
        world.launcher.show(mode: .applications)
        let model = UninstallSheetModel(bundlePath: appPath, launcher: world.launcher)
        let url = URL(fileURLWithPath: appPath)

        XCTAssertEqual(model.displayPath(url), "~/Applications/ToolsslooT/Sample.app")
        XCTAssertEqual(model.fullPath(url), Path.home + "/Applications/ToolsslooT/Sample.app")
        XCTAssertFalse(model.appLocation.contains(override))
        XCTAssertTrue(model.appLocation.contains("~/Applications/ToolsslooT/Sample.app"))
    }

    /// The home folder is matched before cleaning, so a home name that the cleaning shortens still cuts
    /// at the right place instead of eating the start of the Library path.
    func testHomeIsShortenedBeforeCleaning() {
        let home = "/Users/test\u{200B}user"
        world.fileSystem.mockHomeDirectory = URL(fileURLWithPath: home)
        world.launcher.show(mode: .applications)
        let model = UninstallSheetModel(bundlePath: Path.app, launcher: world.launcher)

        XCTAssertEqual(
            model.displayPath(URL(fileURLWithPath: home + "/Library/Caches/" + Path.bundleID)),
            "~/Library/Caches/" + Path.bundleID
        )
        XCTAssertEqual(model.displayPath(URL(fileURLWithPath: Path.app)), Path.app)
    }

    func testBlockingNoticeTurnsConfirmOff() async {
        world.addBundleIDItems()
        world.addSystemExtension()

        let model = await world.loadedModel()

        XCTAssertTrue(model.notices.contains(where: \.blocksRemoval))
        XCTAssertTrue(model.isBlocked)
        XCTAssertFalse(model.canConfirm)
        model.setChoice(.everything)
        XCTAssertFalse(model.rows.contains(where: \.isTicked))
    }

    func testCannotConfirmWhileMoving() async {
        let model = await world.fullModel()

        model.confirm()

        XCTAssertEqual(model.phase, .moving)
        XCTAssertFalse(model.canConfirm)
        XCTAssertFalse(model.canCancel)
        await model.moveTask?.value
    }

    // MARK: - App Index

    func testIndexNotLoadedLocksNameRows() async {
        world.installedApps = nil
        world.addBundleIDItems()
        world.addNameMatch()

        let model = await world.loadedModel()

        XCTAssertEqual(model.rows.count, 3)
        XCTAssertTrue(model.rows.allSatisfy(\.isLocked))
        XCTAssertTrue(model.rows.allSatisfy { $0.item.lock == .appListNotReady })
        XCTAssertFalse(model.canChoose)
    }

    func testIndexWithoutTheTargetLocks() async {
        world.installedApps = [ApplicationInfo(name: Fixture.otherAppName, bundlePath: Fixture.otherAppPath)]
        world.addNameMatch()

        let model = await world.loadedModel()

        XCTAssertEqual(model.rows.first?.item.lock, .appListNotReady)
    }

    func testIndexListingTheTargetUnderAnUnnormalizedPathCountsAsListed() async {
        let unnormalized = Path.appFolder + "/./" + Path.appFileName
        world.installedApps = [ApplicationInfo(name: Path.displayName, bundlePath: unnormalized)]
        world.addNameMatch()

        let model = await world.loadedModel()

        XCTAssertEqual(model.rows.map(\.isLocked), [false])
    }

    func testIndexListingTheTargetLeavesUniqueRowsSelectable() async {
        world.addNameMatch()

        let model = await world.loadedModel()

        XCTAssertEqual(model.rows.map(\.isLocked), [false])
    }

    /// A copy outside the index roots is found only by asking the system for the bundle ID, and it still
    /// shares every file, so no row stays tickable.
    func testCopyKnownOnlyToTheSystemLocksEveryRow() async {
        world.addBundleIDItems()
        world.workspace.applicationURLsByBundleID[Path.bundleID] = [
            world.appURL, URL(fileURLWithPath: "/Users/testuser/Downloads/Sample.app"),
        ]

        let model = await world.loadedModel()

        XCTAssertEqual(world.workspace.urlsForApplicationsCalls, [Path.bundleID])
        XCTAssertEqual(model.rows.count, 2)
        XCTAssertTrue(model.rows.allSatisfy { $0.item.lock == .secondCopyInstalled })
        XCTAssertFalse(model.canChoose)
    }

    // MARK: - Moving

    func testConfirmSendsOnlyTickedUnlockedRows() async throws {
        let model = await world.fullModel()
        try model.toggle(index(of: Path.cache, in: model))

        model.confirm()
        await model.moveTask?.value

        XCTAssertEqual(world.fileSystem.trashItemCalls.map(\.path), [Path.app, Path.cache])
    }

    /// The switch is read again at confirm, so turning uninstall off while a sheet is open stops the move.
    func testConfirmDoesNothingOnceTheSwitchIsOff() async {
        let model = await world.fullModel()
        world.preferences.defaults.set(false, forKey: UninstallSettings.preferenceKey)

        model.confirm()

        XCTAssertNil(model.moveTask)
        XCTAssertEqual(model.phase, .ready)
        XCTAssertTrue(world.fileSystem.trashItemCalls.isEmpty)
    }

    func testAllMovedSetsTheInfoStatusAndClosesTheSheet() async {
        let model = await world.fullModel()
        var closed = false
        model.onClose = { closed = true }
        model.setChoice(.everything)

        model.confirm()
        await model.moveTask?.value

        XCTAssertTrue(closed)
        XCTAssertFalse(model.showsResults)
        XCTAssertEqual(world.launcher.status, .info(DesignTokens.Copy.uninstallMovedStatus(4)))
        XCTAssertTrue(world.launcher.uninstall.pendingResults.isEmpty)
    }

    func testFailureProducesResultRows() async throws {
        let model = await world.fullModel()
        var closed = false
        model.onClose = { closed = true }
        try model.toggle(index(of: Path.cache, in: model))
        world.fileSystem.trashItemResults[Path.cache] = .failure(
            NSError(domain: NSCocoaErrorDomain, code: Fixture.permissionCode)
        )

        model.confirm()
        await model.moveTask?.value

        XCTAssertFalse(closed)
        XCTAssertEqual(model.phase, .finished)
        XCTAssertTrue(model.showsResults)
        XCTAssertEqual(model.results?.map(\.url.path), [Path.app, Path.cache])
        XCTAssertEqual(model.results?.last?.outcome, .notMoved(.permissionDenied))
        XCTAssertNil(world.launcher.status)
    }

    /// Closing during a move is not a cancel: the move ends normally and its results wait.
    func testResultsWaitWhenTheLauncherClosedDuringTheMove() async {
        let model = await world.fullModel()
        var reported = false
        model.onFinishedWithoutSheet = { reported = true }

        model.confirm()
        world.launcher.hide()
        model.sheetDidClose()
        await model.moveTask?.value

        XCTAssertTrue(reported)
        XCTAssertEqual(world.launcher.uninstall.pendingResults.map(\.url.path), [Path.app])
        XCTAssertTrue(UninstallSheetModel.allMoved(world.launcher.uninstall.pendingResults))
        XCTAssertEqual(world.fileSystem.trashItemCalls.map(\.path), [Path.app])
    }

    func testLaterResultsAreAppendedToPendingOnes() async {
        let earlier = UninstallItemResult(url: URL(fileURLWithPath: Fixture.otherAppPath), isApp: true, outcome: .moved(to: nil))
        world.launcher.uninstall.putBack([earlier])
        let model = await world.fullModel()

        model.confirm()
        world.launcher.hide()
        model.sheetDidClose()
        await model.moveTask?.value

        XCTAssertEqual(world.launcher.uninstall.pendingResults.map(\.url.path), [Fixture.otherAppPath, Path.app])
    }

    func testOnlyOneMoveRunsAtATime() async {
        let model = await world.fullModel()
        let second = UninstallSheetModel(bundlePath: Path.app, launcher: world.launcher)
        second.start()
        await second.loadTask?.value

        model.confirm()
        XCTAssertTrue(world.launcher.uninstall.isInFlight)
        second.confirm()
        XCTAssertEqual(second.phase, .ready)
        UninstallPrompt.present(bundlePath: Path.app, for: world.launcher, over: NSWindow())
        XCTAssertEqual(world.launcher.status, .info(DesignTokens.Copy.uninstallStillRunning))

        await model.moveTask?.value
        XCTAssertFalse(world.launcher.uninstall.isInFlight)
        XCTAssertEqual(world.fileSystem.trashItemCalls.map(\.path), [Path.app])
    }

    func testPendingAllMovedResultsBecomeTheStatusOnNextOpening() {
        world.launcher.uninstall.putBack([
            UninstallItemResult(url: world.appURL, isApp: true, outcome: .moved(to: nil)),
        ])
        world.launcher.show(mode: .applications)

        UninstallPrompt.presentPendingResults(for: world.launcher, over: NSWindow())

        XCTAssertTrue(world.launcher.uninstall.pendingResults.isEmpty)
        XCTAssertEqual(world.launcher.status, .info(DesignTokens.Copy.uninstallMovedStatus(1)))
    }

    // MARK: - Leaving

    func testClosingWhileScanningStopsTheLoad() async {
        world.addBundleIDItems()
        world.launcher.show(mode: .applications)
        let model = UninstallSheetModel(bundlePath: Path.app, launcher: world.launcher)

        model.start()
        model.sheetDidClose()
        await model.loadTask?.value

        XCTAssertEqual(model.loadTask?.isCancelled, true)
        XCTAssertEqual(model.phase, .scanning)
        XCTAssertTrue(world.fileSystem.contentsOfDirectoryCalls.isEmpty)
        XCTAssertTrue(world.fileSystem.allocatedSizeCalls.isEmpty)
    }

    func testFinderConsentRefusalRevealsInFinderOnlyWhenLauncherClosed() async {
        let model = await world.fullModel()
        world.fileSystem.trashItemResults[Path.app] = .failure(
            NSError(domain: NSCocoaErrorDomain, code: Fixture.permissionCode)
        )
        world.finder.defaultOutcome = .consentRefused

        model.confirm()
        world.launcher.hide()
        model.sheetDidClose()
        await model.moveTask?.value

        XCTAssertEqual(world.workspace.revealInFinderCalls.map(\.path), [Path.app])
        XCTAssertEqual(world.launcher.uninstall.pendingResults.first?.outcome, .notMoved(.finderConsentRefused))

        // When the result sheet stays visible on screen, Finder must not steal focus away from it.
        let openWorld = UninstallSheetFixture()
        openWorld.fileSystem.trashItemResults[Path.app] = .failure(
            NSError(domain: NSCocoaErrorDomain, code: Fixture.permissionCode)
        )
        openWorld.finder.defaultOutcome = .consentRefused
        let openModel = await openWorld.loadedModel()
        openModel.confirm()
        await openModel.moveTask?.value

        XCTAssertTrue(openWorld.workspace.revealInFinderCalls.isEmpty)
        XCTAssertTrue(openModel.showsResults)
        openWorld.launcher.hide()
    }

    func testShowInFinderClosesSheetAndLauncherThenReveals() async {
        let model = await world.fullModel()
        var closed = false
        model.onClose = { closed = true }

        model.showInFinder(URL(fileURLWithPath: Path.container))

        XCTAssertTrue(closed)
        XCTAssertEqual(world.workspace.revealInFinderCalls.map(\.path), [Path.container])
        XCTAssertTrue(world.fileSystem.trashItemCalls.isEmpty)
    }

    func testOnlyWebPagesOpenFromANotice() async throws {
        let model = await world.fullModel()

        try model.openInstructions(XCTUnwrap(URL(string: Fixture.unsafeLink)))
        XCTAssertTrue(world.workspace.openCalls.isEmpty)

        try model.openInstructions(XCTUnwrap(URL(string: Fixture.vendorPage)))
        XCTAssertEqual(world.workspace.openCalls.map(\.absoluteString), [Fixture.vendorPage])
    }
}
