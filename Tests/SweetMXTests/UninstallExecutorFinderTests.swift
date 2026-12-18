// Scripted-seam tests for `UninstallExecutor` Finder hand-off outcomes and pre-Finder TOCTOU gates.

import Foundation
@testable import SweetMX
import XCTest

/// Proves `UninstallExecutor` Finder hand-off outcomes and pre-Finder TOCTOU security re-checks
/// using scripted seams so no real Finder process or filesystem item is touched.
@MainActor
final class UninstallExecutorFinderTests: XCTestCase {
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

    // MARK: - Finder Hand-Off

    func testUsesFinderOnPermissionFailure() async {
        harness.fileSystem.trashItemResults[Fixture.appPath] = .failure(harness.permissionError())
        harness.enableFinderClearing()

        let results = await harness.run(harness.executor(finderHandOffEnabled: true), items: [harness.item(Fixture.cachePath)])

        XCTAssertEqual(results.map(\.outcome), [.moved(to: nil), .moved(to: Fixture.trashedURL)])
        XCTAssertEqual(harness.finder.moveToTrashCalls.map(\.url.path), [Fixture.appPath])
        XCTAssertEqual(harness.finder.moveToTrashCalls.first?.timeout, Fixture.finderTimeoutValue)
        XCTAssertEqual(harness.fileSystem.trashItemCalls.first?.path, Fixture.appPath)
    }

    func testUsesFinderWhenWrappedErrorIsAPermissionFailure() async {
        let wrapped = NSError(
            domain: NSCocoaErrorDomain,
            code: Fixture.failureCode,
            userInfo: [NSUnderlyingErrorKey: harness.permissionError()]
        )
        harness.fileSystem.trashItemResults[Fixture.appPath] = .failure(wrapped)
        harness.enableFinderClearing()

        let results = await harness.run(harness.executor(finderHandOffEnabled: true), items: [])

        XCTAssertEqual(results.map(\.outcome), [.moved(to: nil)])
    }

    func testFlagOffReportsPermissionDeniedAndNeverCallsFinder() async {
        harness.fileSystem.trashItemResults[Fixture.appPath] = .failure(harness.permissionError())

        let results = await harness.run(
            harness.executor(finderHandOffEnabled: false),
            target: harness.target(needsFinder: true),
            items: [harness.item(Fixture.cachePath)]
        )

        XCTAssertEqual(harness.reasons(results), [.permissionDenied, .appDidNotMove])
        XCTAssertTrue(harness.finder.moveToTrashCalls.isEmpty)
        XCTAssertEqual(harness.fileSystem.trashItemCalls.map(\.path), [Fixture.appPath])
    }

    func testFinderRefusalLeavesEverythingInPlace() async {
        harness.fileSystem.trashItemResults[Fixture.appPath] = .failure(harness.permissionError())
        harness.finder.defaultOutcome = .consentRefused

        let results = await harness.run(harness.executor(finderHandOffEnabled: true), items: [harness.item(Fixture.cachePath)])

        XCTAssertEqual(harness.reasons(results), [.finderConsentRefused, .appDidNotMove])
        XCTAssertEqual(harness.fileSystem.trashItemCalls.map(\.path), [Fixture.appPath])
    }

    func testFinderCancelLeavesEverythingInPlace() async {
        harness.fileSystem.trashItemResults[Fixture.appPath] = .failure(harness.permissionError())
        harness.finder.defaultOutcome = .cancelled

        let results = await harness.run(harness.executor(finderHandOffEnabled: true), items: [harness.item(Fixture.cachePath)])

        XCTAssertEqual(harness.reasons(results), [.finderCancelled, .appDidNotMove])
        XCTAssertEqual(harness.fileSystem.trashItemCalls.map(\.path), [Fixture.appPath])
    }

    func testFinderTimeoutAndFailureAreReported() async {
        harness.fileSystem.trashItemResults[Fixture.appPath] = .failure(harness.permissionError())
        harness.finder.defaultOutcome = .timedOut
        let timedOut = await harness.run(harness.executor(finderHandOffEnabled: true), items: [])
        harness.finder.defaultOutcome = .failed(code: Fixture.finderFailureCode)
        let failed = await harness.run(harness.executor(finderHandOffEnabled: true), items: [])

        XCTAssertEqual(harness.reasons(timedOut), [.finderTimedOut])
        guard case let .notMoved(.other(domain, code)) = failed.first?.outcome else {
            return XCTFail("Expected an other failure")
        }
        XCTAssertFalse(domain.isEmpty)
        XCTAssertEqual(code, Fixture.finderFailureCode)
    }

    func testFinderMovedButAppStillThereIsReportedAsFailure() async {
        harness.fileSystem.trashItemResults[Fixture.appPath] = .failure(harness.permissionError())
        // The plain mock Finder says "moved" and leaves the app in place.

        let results = await harness.run(harness.executor(finderHandOffEnabled: true), items: [harness.item(Fixture.cachePath)])

        guard case let .notMoved(.other(domain, code)) = results.first?.outcome else {
            return XCTFail("Expected an other failure")
        }
        XCTAssertFalse(domain.isEmpty)
        XCTAssertEqual(code, 0)
        XCTAssertEqual(harness.reasons(results).last, .appDidNotMove)
        XCTAssertEqual(harness.fileSystem.trashItemCalls.map(\.path), [Fixture.appPath])
    }

    func testFinderMovedButDanglingSymlinkLeftBehindIsReportedAsFailure() async {
        harness.fileSystem.trashItemResults[Fixture.appPath] = .failure(harness.permissionError())
        let fs = harness.fileSystem
        harness.finder.onMove = { url, outcome in
            if outcome == .moved {
                fs.existingFiles[url.path] = nil
                fs.symbolicLinks.insert(url.path)
            }
        }

        let results = await harness.run(harness.executor(finderHandOffEnabled: true), items: [harness.item(Fixture.cachePath)])

        guard case let .notMoved(.other(domain, code)) = results.first?.outcome else {
            return XCTFail("Expected an other failure")
        }
        XCTAssertFalse(domain.isEmpty)
        XCTAssertEqual(code, 0)
        XCTAssertEqual(harness.reasons(results).last, .appDidNotMove)
    }

    func testDefaultPolicyEnablesFinderHandOff() async {
        XCTAssertTrue(UninstallPolicy.finderHandOffEnabled)
        harness.fileSystem.trashItemResults[Fixture.appPath] = .failure(harness.permissionError())
        harness.enableFinderClearing()
        let defaultExecutor = UninstallExecutor(
            fileSystem: harness.fileSystem,
            workspace: harness.workspace,
            finder: harness.finder,
            resolver: UninstallTargetResolver(fileSystem: harness.fileSystem, codeIdentity: harness.identity, ownBundleID: nil),
            library: UserLibrary(home: harness.fileSystem.homeDirectoryForCurrentUser),
            quitTimeout: Fixture.quitTimeout,
            quitPollInterval: Fixture.pollInterval
        )

        let results = await harness.run(defaultExecutor, items: [harness.item(Fixture.cachePath)])

        XCTAssertEqual(results.map(\.outcome), [.moved(to: nil), .moved(to: Fixture.trashedURL)])
        XCTAssertEqual(harness.finder.moveToTrashCalls.map(\.url.path), [Fixture.appPath])
    }

    // MARK: - Pre-Finder TOCTOU Races

    func testPreFinderRefusesWhenAppBecomesSymlink() async {
        harness.fileSystem.trashItemResults[Fixture.appPath] = .failure(harness.permissionError())
        let fs = harness.fileSystem
        fs.onTrashItem = { _ in fs.symbolicLinks.insert(Fixture.appPath) }

        let results = await harness.run(harness.executor(finderHandOffEnabled: true), items: [harness.item(Fixture.cachePath)])

        XCTAssertEqual(harness.reasons(results), [.becameSymlink, .appDidNotMove])
        XCTAssertTrue(harness.finder.moveToTrashCalls.isEmpty)
    }

    func testPreFinderRefusesWhenAncestorFolderBecomesSymlink() async throws {
        harness.fileSystem.addFile(at: Fixture.nestedAppPath, isDirectory: true)
        try harness.installPlist(bundleID: Fixture.bundleID, at: Fixture.nestedAppPath)
        harness.identity.setIdentifier(Fixture.bundleID, forBundleAt: URL(fileURLWithPath: Fixture.nestedAppPath))
        harness.fileSystem.trashItemResults[Fixture.nestedAppPath] = .failure(harness.permissionError())
        let fs = harness.fileSystem
        fs.onTrashItem = { _ in fs.symbolicLinks.insert(Fixture.nestedFolder) }
        let nestedTarget = UninstallTarget(
            bundleURL: URL(fileURLWithPath: Fixture.nestedAppPath),
            displayName: "Sample",
            bundleID: Fixture.bundleID,
            identityConfirmed: true,
            needsFinder: true
        )

        let results = await harness.run(
            harness.executor(finderHandOffEnabled: true),
            target: nestedTarget,
            items: [harness.item(Fixture.cachePath)]
        )

        XCTAssertEqual(harness.reasons(results), [.becameSymlink, .appDidNotMove])
        XCTAssertTrue(harness.finder.moveToTrashCalls.isEmpty)
    }

    func testPreFinderRefusesWhenPathRedirectsElsewhere() async {
        harness.fileSystem.trashItemResults[Fixture.appPath] = .failure(harness.permissionError())
        let fs = harness.fileSystem
        fs.onTrashItem = { _ in
            fs.resolvedPaths[Fixture.appFolder] = URL(fileURLWithPath: Fixture.elsewhereFolder)
        }

        let results = await harness.run(harness.executor(finderHandOffEnabled: true), items: [harness.item(Fixture.cachePath)])

        XCTAssertEqual(harness.reasons(results), [.becameSymlink, .appDidNotMove])
        XCTAssertTrue(harness.finder.moveToTrashCalls.isEmpty)
    }

    func testPreFinderRefusesWhenBundleOrSignatureChanges() async {
        harness.fileSystem.trashItemResults[Fixture.appPath] = .failure(harness.permissionError())
        let id = harness.identity
        let url = harness.appURL
        harness.fileSystem.onTrashItem = { _ in id.setIdentifier(Fixture.forgedBundleID, forBundleAt: url) }

        let results = await harness.run(harness.executor(finderHandOffEnabled: true), items: [harness.item(Fixture.cachePath)])

        XCTAssertEqual(harness.reasons(results), [.targetChanged, .appDidNotMove])
        XCTAssertTrue(harness.finder.moveToTrashCalls.isEmpty)
    }

    func testPreFinderRefusesWhenAppVanishes() async {
        harness.fileSystem.trashItemResults[Fixture.appPath] = .failure(harness.permissionError())
        let fs = harness.fileSystem
        fs.onTrashItem = { _ in fs.existingFiles[Fixture.appPath] = nil }

        let results = await harness.run(harness.executor(finderHandOffEnabled: true), items: [harness.item(Fixture.cachePath)])

        XCTAssertEqual(harness.reasons(results), [.missing, .appDidNotMove])
        XCTAssertTrue(harness.finder.moveToTrashCalls.isEmpty)
    }
}
