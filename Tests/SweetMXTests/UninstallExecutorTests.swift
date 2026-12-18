// Shared scripted harness and unit tests for `UninstallExecutor` ordering, quitting, and refusals.

import Foundation
@testable import SweetMX
import XCTest

/// Shared scripted seams for `UninstallExecutorTests` and `UninstallExecutorFinderTests` so no
/// executor test touches a real app, Trash, Finder, or home folder.
@MainActor
final class UninstallExecutorHarness {
    enum Fixture {
        static let appPath = "/Applications/Sample.app"
        static let appFolder = "/Applications"
        static let nestedFolder = "/Applications/Sub"
        static let nestedAppPath = "/Applications/Sub/Sample.app"
        static let elsewhereFolder = "/Volumes/Elsewhere"
        static let bundleID = "com.example.sample"
        static let otherBundleID = "com.example.other"
        static let forgedBundleID = "com.example.forged"
        static let home = UninstallTestFixtures.Path.home
        static let cachePath = "/Users/testuser/Library/Caches/com.example.sample"
        static let prefsPath = "/Users/testuser/Library/Preferences/com.example.sample.plist"
        static let supportPath = "/Users/testuser/Library/Application Support/Sample"
        static let outsidePath = "/Users/testuser/Documents/Sample"
        static let trashedURL = URL(fileURLWithPath: "/Users/testuser/.Trash/trashed")
        static let quitTimeout = Duration.milliseconds(60)
        static let pollInterval = Duration.milliseconds(5)
        static let patientTimeout = Duration.seconds(5)
        static let quitAfterReads = 3
        static let finderTimeoutValue = Duration.seconds(120)
        static let permissionCode = 513
        static let failureCode = 99
        static let finderFailureCode = -1728
    }

    let fileSystem = MockFileSystem()
    let workspace = MockWorkspace()
    let finder = MockFinderTrash()
    let identity = MockCodeIdentity()

    var appURL: URL {
        URL(fileURLWithPath: Fixture.appPath)
    }

    init() throws {
        fileSystem.writableDirectories.insert(Fixture.appFolder)
        fileSystem.addFile(at: Fixture.appPath, isDirectory: true)
        try installPlist(bundleID: Fixture.bundleID)
        identity.setIdentifier(Fixture.bundleID, forBundleAt: appURL)
        for path in [Fixture.cachePath, Fixture.prefsPath, Fixture.supportPath, Fixture.outsidePath] {
            fileSystem.addFile(at: path)
        }
    }

    func installPlist(bundleID: String, at path: String = Fixture.appPath) throws {
        try UninstallTestFixtures.installInfoPlist(at: path, bundleID: bundleID, in: fileSystem)
    }

    /// Configures `finder` to clear moved items from `fileSystem`, so post-Finder existence checks pass.
    func enableFinderClearing() {
        let fs = fileSystem
        finder.onMove = { url, outcome in
            if outcome == .moved {
                fs.existingFiles[url.path] = nil
            }
        }
    }

    func target(identityConfirmed: Bool = true, needsFinder: Bool = false) -> UninstallTarget {
        UninstallTarget(
            bundleURL: appURL,
            displayName: "Sample",
            bundleID: Fixture.bundleID,
            identityConfirmed: identityConfirmed,
            needsFinder: needsFinder
        )
    }

    func item(_ path: String, lock: RelatedItem.Lock? = nil) -> RelatedItem {
        RelatedItem(url: URL(fileURLWithPath: path), kind: .cache, match: .bundleID, sizeBytes: nil, lock: lock)
    }

    func executor(
        finderHandOffEnabled: Bool = UninstallPolicy.finderHandOffEnabled,
        quitTimeout: Duration = Fixture.quitTimeout
    ) -> UninstallExecutor {
        UninstallExecutor(
            fileSystem: fileSystem,
            workspace: workspace,
            finder: finder,
            resolver: UninstallTargetResolver(fileSystem: fileSystem, codeIdentity: identity, ownBundleID: nil),
            library: UserLibrary(home: fileSystem.homeDirectoryForCurrentUser),
            finderHandOffEnabled: finderHandOffEnabled,
            quitTimeout: quitTimeout,
            quitPollInterval: Fixture.pollInterval
        )
    }

    func run(
        _ executor: UninstallExecutor,
        target: UninstallTarget? = nil,
        items: [RelatedItem]
    ) async -> [UninstallItemResult] {
        await executor.run(UninstallRequest(target: target ?? self.target(), items: items))
    }

    func permissionError() -> NSError {
        NSError(domain: NSCocoaErrorDomain, code: Fixture.permissionCode)
    }

    func reasons(_ results: [UninstallItemResult]) -> [UninstallItemResult.Reason?] {
        results.map { result in
            if case let .notMoved(reason) = result.outcome {
                return reason
            }
            return nil
        }
    }
}

/// Proves what `UninstallExecutor` moves, in what order, how it waits for running apps, and what
/// changed targets or related items it refuses, using scripted seams only.
@MainActor
final class UninstallExecutorTests: XCTestCase {
    private typealias Fixture = UninstallExecutorHarness.Fixture

    private var harness: UninstallExecutorHarness!

    override func setUp() async throws {
        try await super.setUp()
        harness = try UninstallExecutorHarness()
    }

    override func tearDown() async throws {
        harness = nil
        try await super.tearDown()
    }

    // MARK: - Happy Path and Order

    func testMovesAppThenTickedItems() async {
        let running = MockRunningApplication(isTerminated: false)
        running.terminatesAfterReads = Fixture.quitAfterReads
        harness.workspace.runningApplicationsByBundlePath[Fixture.appPath] = [running]
        let items = [harness.item(Fixture.prefsPath), harness.item(Fixture.cachePath)]

        let results = await harness.run(harness.executor(quitTimeout: Fixture.patientTimeout), items: items)

        XCTAssertEqual(results.map(\.url.path), [Fixture.appPath, Fixture.prefsPath, Fixture.cachePath])
        XCTAssertEqual(results.map(\.isApp), [true, false, false])
        XCTAssertEqual(results.map(\.outcome), Array(repeating: .moved(to: Fixture.trashedURL), count: 3))
        XCTAssertEqual(harness.fileSystem.trashItemCalls.map(\.path), [Fixture.appPath, Fixture.prefsPath, Fixture.cachePath])
        XCTAssertEqual(running.terminateCallCount, 1)
        XCTAssertTrue(harness.finder.moveToTrashCalls.isEmpty)
    }

    func testWaitsForAppThatQuitsLaterEvenWhenTerminateReturnsFalse() async {
        let running = MockRunningApplication(isTerminated: false, terminateResult: false)
        harness.workspace.runningApplicationsByBundlePath[Fixture.appPath] = [running]
        running.terminatesAfterReads = Fixture.quitAfterReads

        let results = await harness.run(harness.executor(quitTimeout: Fixture.patientTimeout), items: [])

        XCTAssertEqual(results.map(\.outcome), [.moved(to: Fixture.trashedURL)])
    }

    // MARK: - Quit

    func testStopsWhenAppDoesNotQuit() async {
        let running = MockRunningApplication(isTerminated: false)
        harness.workspace.runningApplicationsByBundlePath[Fixture.appPath] = [running]

        let results = await harness.run(harness.executor(), items: [harness.item(Fixture.cachePath)])

        XCTAssertEqual(harness.reasons(results), [.appStillRunning, .appStillRunning])
        XCTAssertTrue(harness.fileSystem.trashItemCalls.isEmpty)
        XCTAssertTrue(harness.finder.moveToTrashCalls.isEmpty)
    }

    func testSendsOneQuitRequestAndMovesNothingWhileAppRuns() async {
        let running = MockRunningApplication(isTerminated: false)
        harness.workspace.runningApplicationsByBundlePath[Fixture.appPath] = [running]

        _ = await harness.run(harness.executor(), items: [])

        // The handle type has no force-quit member, so only the request count can be proven here.
        XCTAssertEqual(running.terminateCallCount, 1)
        XCTAssertTrue(harness.fileSystem.trashItemCalls.isEmpty)
    }

    func testCancellationDuringQuitWaitMovesNothing() async {
        let running = MockRunningApplication(isTerminated: false)
        harness.workspace.runningApplicationsByBundlePath[Fixture.appPath] = [running]
        let subject = harness.executor(quitTimeout: Fixture.patientTimeout)
        let request = UninstallRequest(target: harness.target(), items: [harness.item(Fixture.cachePath)])

        let task = Task { await subject.run(request) }
        task.cancel()
        let results = await task.value

        // A wait that ends early is an app that did not quit; there is no separate cancel outcome.
        XCTAssertEqual(harness.reasons(results), [.appStillRunning, .appStillRunning])
        XCTAssertTrue(harness.fileSystem.trashItemCalls.isEmpty)
    }

    // MARK: - Re-resolve

    func testAbortsWhenBundleIDChangedSinceSheetOpened() async throws {
        try harness.installPlist(bundleID: Fixture.otherBundleID)
        harness.identity.setIdentifier(Fixture.otherBundleID, forBundleAt: harness.appURL)
        let running = MockRunningApplication(isTerminated: false)
        harness.workspace.runningApplicationsByBundlePath[Fixture.appPath] = [running]

        let results = await harness.run(harness.executor(), items: [harness.item(Fixture.cachePath)])

        // A changed target is not the app the person confirmed, so it gets no quit request.
        XCTAssertEqual(running.terminateCallCount, 0)
        XCTAssertEqual(harness.reasons(results), [.targetChanged, .targetChanged])
        XCTAssertTrue(harness.fileSystem.trashItemCalls.isEmpty)
    }

    func testAbortsWhenAppIsNowRefused() async {
        harness.fileSystem.symbolicLinks.insert(Fixture.appPath)

        let results = await harness.run(harness.executor(), items: [harness.item(Fixture.cachePath)])

        XCTAssertEqual(harness.reasons(results), [.targetChanged, .targetChanged])
        XCTAssertTrue(harness.fileSystem.trashItemCalls.isEmpty)
    }

    func testAbortsWhenIdentityNoLongerConfirmed() async {
        harness.identity.setIdentifier(Fixture.forgedBundleID, forBundleAt: harness.appURL)

        let results = await harness.run(harness.executor(), items: [harness.item(Fixture.cachePath)])

        XCTAssertEqual(harness.reasons(results), [.targetChanged, .targetChanged])
        XCTAssertTrue(harness.fileSystem.trashItemCalls.isEmpty)
    }

    func testUnconfirmedIdentityStaysUnconfirmedAndStillMovesApp() async {
        harness.identity.setIdentifier(Fixture.forgedBundleID, forBundleAt: harness.appURL)

        let results = await harness.run(harness.executor(), target: harness.target(identityConfirmed: false), items: [])

        XCTAssertEqual(results.map(\.outcome), [.moved(to: Fixture.trashedURL)])
    }

    // MARK: - Related Item Re-check

    func testSkipsItemThatBecameSymlink() async {
        harness.fileSystem.symbolicLinks.insert(Fixture.cachePath)

        let results = await harness.run(harness.executor(), items: [harness.item(Fixture.cachePath), harness.item(Fixture.prefsPath)])

        XCTAssertEqual(harness.reasons(results), [nil, .becameSymlink, nil])
        XCTAssertFalse(harness.fileSystem.trashItemCalls.map(\.path).contains(Fixture.cachePath))
    }

    func testSkipsItemWhoseParentFolderBecameALink() async {
        // The folder that held the item now leads somewhere else.
        harness.fileSystem.resolvedPaths["/Users/testuser/Library/Caches"] = URL(fileURLWithPath: "/Volumes/Elsewhere/Caches")

        let results = await harness.run(harness.executor(), items: [harness.item(Fixture.cachePath)])

        XCTAssertEqual(harness.reasons(results), [nil, .becameSymlink])
        XCTAssertEqual(harness.fileSystem.trashItemCalls.map(\.path), [Fixture.appPath])
    }

    func testSkipsItemWhenAnyFolderAboveItIsALink() async {
        harness.fileSystem.symbolicLinks.insert("/Users/testuser/Library/Caches")

        let results = await harness.run(harness.executor(), items: [harness.item(Fixture.cachePath)])

        XCTAssertEqual(harness.reasons(results), [nil, .becameSymlink])
        XCTAssertEqual(harness.fileSystem.trashItemCalls.map(\.path), [Fixture.appPath])
    }

    func testSkipsItemWhenLibraryItselfIsALink() async {
        harness.fileSystem.symbolicLinks.insert("/Users/testuser/Library")

        let results = await harness.run(harness.executor(), items: [harness.item(Fixture.cachePath)])

        XCTAssertEqual(harness.reasons(results), [nil, .becameSymlink])
    }

    func testParentLinkToAnotherPlaceIsCaughtEvenWhenNoFolderReportsALink() async {
        // Only the resolved path shows that the item now lives outside the Library.
        harness.fileSystem.resolvedPaths["/Users/testuser/Library/Application Support"] = URL(fileURLWithPath: "/Volumes/Elsewhere/Support")

        let results = await harness.run(harness.executor(), items: [harness.item(Fixture.supportPath)])

        XCTAssertEqual(harness.reasons(results), [nil, .becameSymlink])
    }

    func testSkipsItemThatIsGone() async {
        harness.fileSystem.existingFiles[Fixture.cachePath] = nil

        let results = await harness.run(harness.executor(), items: [harness.item(Fixture.cachePath)])

        XCTAssertEqual(harness.reasons(results), [nil, .missing])
    }

    func testLockedItemInRequestIsNeverMoved() async {
        let items = [
            harness.item(Fixture.cachePath, lock: .protectedByMacOS),
            harness.item(Fixture.prefsPath, lock: .nameNotCertain),
        ]

        let results = await harness.run(harness.executor(), items: items)

        XCTAssertEqual(harness.reasons(results), [nil, .protectedByMacOS, .targetChanged])
        XCTAssertEqual(harness.fileSystem.trashItemCalls.map(\.path), [Fixture.appPath])
    }

    func testItemOutsideLibraryIsNeverMoved() async {
        let escape = Fixture.home + "/Library/../Documents/Sample"
        let throughLink = Fixture.home + "/Library/Caches/lnk/../../Sample"
        let items = [Fixture.outsidePath, Fixture.home + "/Library", escape, throughLink].map { harness.item($0) }

        let results = await harness.run(harness.executor(), items: items)

        XCTAssertEqual(harness.reasons(results), [nil] + Array(repeating: .targetChanged, count: 4))
        XCTAssertEqual(harness.fileSystem.trashItemCalls.map(\.path), [Fixture.appPath])
    }

    func testTopLevelLibraryFoldersAreNeverMoved() async {
        let folders = ["Caches", "Preferences", "Application Support"].map { harness.item(Fixture.home + "/Library/" + $0) }

        let results = await harness.run(harness.executor(), items: folders)

        XCTAssertEqual(harness.reasons(results), [nil] + Array(repeating: .targetChanged, count: 3))
        XCTAssertEqual(harness.fileSystem.trashItemCalls.map(\.path), [Fixture.appPath])
    }

    func testOneItemFailureDoesNotStopOthers() async {
        harness.fileSystem.trashItemResults[Fixture.cachePath] = .failure(NSError(domain: NSCocoaErrorDomain, code: Fixture.failureCode))

        let results = await harness.run(
            harness.executor(),
            items: [harness.item(Fixture.cachePath), harness.item(Fixture.prefsPath), harness.item(Fixture.supportPath)]
        )

        XCTAssertEqual(harness.reasons(results), [nil, .other(domain: NSCocoaErrorDomain, code: Fixture.failureCode), nil, nil])
        XCTAssertEqual(harness.fileSystem.trashItemCalls.count, 4)
    }

    func testPermissionFailureOnAnItemIsReportedAndNeverGoesToFinder() async {
        harness.fileSystem.trashItemResults[Fixture.cachePath] = .failure(harness.permissionError())

        let results = await harness.run(harness.executor(finderHandOffEnabled: true), items: [harness.item(Fixture.cachePath)])

        XCTAssertEqual(harness.reasons(results), [nil, .permissionDenied])
        XCTAssertTrue(harness.finder.moveToTrashCalls.isEmpty)
    }

    // MARK: - App Failures and Removal Invariants

    func testAppThatVanishesBeforeTheMoveIsReportedMissing() async {
        harness.fileSystem.trashItemResults[Fixture.appPath] = .failure(CocoaError(.fileNoSuchFile))

        let results = await harness.run(harness.executor(), items: [harness.item(Fixture.cachePath)])

        XCTAssertEqual(harness.reasons(results), [.missing, .appDidNotMove])
        XCTAssertEqual(harness.fileSystem.trashItemCalls.map(\.path), [Fixture.appPath])
    }

    func testOtherAppErrorIsReported() async {
        harness.fileSystem.trashItemResults[Fixture.appPath] = .failure(NSError(domain: NSPOSIXErrorDomain, code: Fixture.failureCode))

        let results = await harness.run(harness.executor(), items: [harness.item(Fixture.cachePath)])

        XCTAssertEqual(harness.reasons(results), [.other(domain: NSPOSIXErrorDomain, code: Fixture.failureCode), .appDidNotMove])
    }

    func testNeverCallsRemoveItem() async {
        harness.fileSystem.trashItemResults[Fixture.cachePath] = .failure(harness.permissionError())

        _ = await harness.run(harness.executor(), items: [harness.item(Fixture.cachePath), harness.item(Fixture.prefsPath)])

        XCTAssertTrue(harness.fileSystem.removeItemCalls.isEmpty)
        XCTAssertTrue(harness.fileSystem.moveItemCalls.isEmpty)
        XCTAssertTrue(harness.fileSystem.copyItemCalls.isEmpty)
    }
}
