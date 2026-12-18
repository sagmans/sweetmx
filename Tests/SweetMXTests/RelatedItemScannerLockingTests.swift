// Unit tests for `RelatedItemScanner` locking rules, copy detection, and lock precedence.

import Foundation
@testable import SweetMX
import XCTest

/// Proves the locking rules and precedence `RelatedItemScanner` applies when identity is unconfirmed,
/// another copy shares the bundle ID or name, or the application index is unavailable.
final class RelatedItemScannerLockingTests: XCTestCase {
    private typealias Default = RelatedItemScannerHarness.Default

    private var harness: RelatedItemScannerHarness!

    override func setUp() {
        super.setUp()
        harness = RelatedItemScannerHarness()
    }

    override func tearDown() {
        harness = nil
        super.tearDown()
    }

    func testLocksAllWhenIdentityNotConfirmed() {
        harness.put(harness.lib("Caches", Default.bundleID))
        harness.put(harness.lib("Containers", Default.bundleID))

        let items = harness.scan(harness.target(confirmed: false))

        XCTAssertEqual(items.count, 2)
        XCTAssertTrue(items.allSatisfy { $0.lock == .identityNotConfirmed })
    }

    func testLocksAllWhenSecondCopySharesBundleID() throws {
        harness.put(harness.lib("Caches", Default.bundleID))
        harness.put(harness.lib("Containers", Default.bundleID))
        let copyPath = "/Users/testuser/Applications/Sample Pro.app"
        try harness.installOther(path: copyPath, bundleID: Default.bundleID)
        let copy = ApplicationInfo(name: "Renamed", bundlePath: copyPath)
        let itself = ApplicationInfo(name: Default.displayName, bundlePath: Default.bundlePath)

        let items = harness.scan(harness.target(), others: [itself, copy])

        XCTAssertEqual(items.count, 2)
        XCTAssertTrue(items.allSatisfy { $0.lock == .secondCopyInstalled })
    }

    func testSameNameWithDifferentBundleIDIsNotASecondCopy() throws {
        harness.put(harness.lib("Caches", Default.bundleID))
        let otherPath = "/Applications/Other/Sample Pro.app"
        try harness.installOther(path: otherPath, bundleID: Default.otherBundleID)

        let items = harness.scan(harness.target(), others: [ApplicationInfo(name: Default.displayName, bundlePath: otherPath)])

        XCTAssertNil(items.first?.lock)
    }

    /// A copy can carry any file name and Finder name (`Xcode-beta.app` beside `Xcode.app`), so the scan
    /// reads the bundle ID of every other app, not only the look-alikes.
    func testLocksAllWhenRenamedCopySharesBundleID() throws {
        harness.put(harness.lib("Caches", Default.bundleID))
        harness.put(harness.lib("Preferences", Default.bundleID + ".plist"))
        let copyPath = "/Applications/Sample Pro Beta.app"
        try harness.installOther(path: copyPath, bundleID: Default.bundleID)
        let copy = ApplicationInfo(name: "Sample Pro Beta", bundlePath: copyPath)

        let items = harness.scan(harness.target(), others: [copy])

        XCTAssertEqual(items.count, 2)
        XCTAssertTrue(items.allSatisfy { $0.lock == .secondCopyInstalled })
    }

    /// An unrelated app is read too, and its own bundle ID leaves the rows free.
    func testUnrelatedAppIsReadAndLeavesRowsFree() throws {
        harness.put(harness.lib("Caches", Default.bundleID))
        let path = "/Applications/Different.app"
        try harness.installOther(path: path, bundleID: "com.y.different")

        let items = harness.scan(harness.target(), others: [ApplicationInfo(name: "Different", bundlePath: path)])

        XCTAssertTrue(harness.fileSystem.readDataCalls.contains { $0.path == path + UninstallTestFixtures.Path.infoSuffix })
        XCTAssertNil(items.first?.lock)
    }

    /// An app the index does not list at all (Downloads, an external disk) still shares the files when
    /// the system knows it under the same bundle ID.
    func testLocksAllWhenOnlyTheSystemKnowsASecondCopy() {
        harness.put(harness.lib("Caches", Default.bundleID))
        harness.put(harness.lib("Containers", Default.bundleID))
        let copies = [URL(fileURLWithPath: Default.bundlePath), URL(fileURLWithPath: "/Users/testuser/Downloads/Sample Pro.app")]

        let items = harness.scan(harness.target(), copies: copies)

        XCTAssertEqual(items.count, 2)
        XCTAssertTrue(items.allSatisfy { $0.lock == .secondCopyInstalled })
    }

    /// The system's answer always names the target itself, under any spelling of its path.
    func testSystemListingOnlyTheTargetIsNotASecondCopy() {
        harness.put(harness.lib("Caches", Default.bundleID))
        let itself = URL(fileURLWithPath: "/Applications/./Sample Pro.app/", isDirectory: true)

        XCTAssertNil(harness.scan(harness.target(), copies: [itself]).first?.lock)
    }

    /// The system may report the target under a second spelling of its own path (a link or a volume
    /// prefix); that is the same bundle, not a second copy.
    func testSystemCopyThatResolvesToTheTargetIsNotASecondCopy() {
        harness.put(harness.lib("Caches", Default.bundleID))
        let alias = URL(fileURLWithPath: "/Volumes/Alias/Sample Pro.app")
        harness.fileSystem.resolvedPaths["/Volumes/Alias"] = URL(fileURLWithPath: "/Applications")

        XCTAssertNil(harness.scan(harness.target(), copies: [alias]).first?.lock)
    }

    /// A different path that resolves elsewhere stays a second copy, so a doubt locks the rows.
    func testSystemCopyThatResolvesElsewhereIsASecondCopy() {
        harness.put(harness.lib("Caches", Default.bundleID))
        let other = URL(fileURLWithPath: "/Volumes/Alias/Sample Pro.app")
        harness.fileSystem.resolvedPaths["/Volumes/Alias"] = URL(fileURLWithPath: "/Users/testuser/Downloads")

        XCTAssertEqual(harness.scan(harness.target(), copies: [other]).first?.lock, .secondCopyInstalled)
    }

    /// A copy the system knows is a confirmed second copy, so it outranks the unknown app list.
    func testSystemCopyLocksEvenWhenTheIndexIsUnknown() {
        harness.put(harness.lib("Caches", Default.bundleID))
        let copies = [URL(fileURLWithPath: "/Volumes/Disk/Sample Pro.app")]

        let items = harness.scanner.scan(
            harness.target(), installedApps: nil, registeredCopies: copies, homebrew: nil
        )

        XCTAssertEqual(items.first?.lock, .secondCopyInstalled)
    }

    /// The index lists Finder's name, which follows the file name, while the target's name comes from its
    /// Info.plist; another app whose file is named like the target makes a name row uncertain.
    func testLocksNameMatchWhenAnotherAppsFileNameMatches() throws {
        harness.put(harness.lib("Caches", Default.displayName))
        let path = "/Applications/Other/Sample Pro.app"
        try harness.installOther(path: path, bundleID: Default.otherBundleID)

        let items = harness.scan(harness.target(), others: [ApplicationInfo(name: "Localized Name", bundlePath: path)])

        XCTAssertEqual(items.first?.lock, .nameNotCertain)
    }

    /// Finder and file names can differ from the Info.plist name (`Foo Beta.app` that calls itself `Foo`),
    /// and both apps may write the same folder, so the other app's own plist names count too.
    func testLocksNameMatchWhenAnotherAppsPlistNameMatches() throws {
        harness.put(harness.lib("Caches", Default.displayName))
        let path = "/Applications/Other/Sample Pro Beta.app"
        try harness.installOther(path: path, bundleID: Default.otherBundleID, plistNames: ["CFBundleName": "sample pro"])

        let items = harness.scan(harness.target(), others: [ApplicationInfo(name: "Sample Pro Beta", bundlePath: path)])

        XCTAssertEqual(items.first?.lock, .nameNotCertain)
    }

    /// The display name key counts as well as the short name key.
    func testLocksNameMatchWhenAnotherAppsPlistDisplayNameMatches() throws {
        harness.put(harness.lib("Caches", Default.displayName))
        let path = "/Applications/Other/Beta.app"
        try harness.installOther(
            path: path, bundleID: Default.otherBundleID,
            plistNames: ["CFBundleDisplayName": Default.displayName, "CFBundleName": "Beta"]
        )

        let items = harness.scan(harness.target(), others: [ApplicationInfo(name: "Beta", bundlePath: path)])

        XCTAssertEqual(items.first?.lock, .nameNotCertain)
    }

    /// Another app with its own plist name leaves the name row free.
    func testOtherAppsDifferentPlistNameLeavesNameRowFree() throws {
        harness.put(harness.lib("Caches", Default.displayName))
        let path = "/Applications/Other/Beta.app"
        try harness.installOther(path: path, bundleID: Default.otherBundleID, plistNames: ["CFBundleName": "Beta"])

        let items = harness.scan(harness.target(), others: [ApplicationInfo(name: "Beta", bundlePath: path)])

        XCTAssertNil(items.first?.lock)
    }

    func testUnreadableBundleIDOfSameNamedAppLocksEverything() {
        harness.put(harness.lib("Caches", Default.bundleID))
        harness.put(harness.lib("Preferences", Default.bundleID + ".plist"))
        let twin = ApplicationInfo(name: Default.displayName, bundlePath: "/Applications/Twin/Twin Copy.app")

        let items = harness.scan(harness.target(), others: [twin])

        XCTAssertEqual(items.count, 2)
        XCTAssertTrue(items.allSatisfy { $0.lock == .secondCopyInstalled })
    }

    /// A Finder name that differs is not enough to clear an unreadable app whose file name matches.
    func testUnreadableBundleIDOfSameFileNameLocksEverything() {
        harness.put(harness.lib("Caches", Default.bundleID))
        harness.put(harness.lib("Preferences", Default.bundleID + ".plist"))
        let twin = ApplicationInfo(name: "Localized Twin", bundlePath: "/Applications/Twin/sample pro.app")

        let items = harness.scan(harness.target(), others: [twin])

        XCTAssertEqual(items.count, 2)
        XCTAssertTrue(items.allSatisfy { $0.lock == .secondCopyInstalled })
    }

    /// A flat or iOS-wrapper app has no readable ID; unless it looks like the target it must not lock
    /// the rows of every app on the Mac.
    func testUnreadableBundleIDOfUnrelatedAppLeavesRowsFree() {
        harness.put(harness.lib("Caches", Default.bundleID))
        harness.put(harness.lib("Preferences", Default.bundleID + ".plist"))
        let flat = ApplicationInfo(name: "Wrapped Game", bundlePath: "/Applications/Wrapped Game.app")

        let items = harness.scan(harness.target(), others: [flat])

        XCTAssertEqual(items.count, 2)
        XCTAssertTrue(items.allSatisfy { $0.lock == nil })
    }

    /// An index that is not loaded cannot rule out a twin or a same-named app, so nothing is selectable.
    func testUnknownIndexLocksEveryRow() {
        let cache = harness.lib("Caches", Default.bundleID)
        let named = harness.lib("Application Support", "sample pro")
        harness.put(cache)
        harness.put(named)

        let items = harness.scanner.scan(harness.target(), installedApps: nil, registeredCopies: [], homebrew: nil)

        XCTAssertEqual(Set(items.map(\.url.path)), [cache, named])
        XCTAssertTrue(items.allSatisfy { $0.lock == .appListNotReady })
    }

    /// An unknown app list never outranks a confirmed problem: identity first, then macOS protection.
    func testUnknownIndexRanksBelowIdentityAndProtection() {
        let cache = harness.lib("Caches", Default.bundleID)
        let container = harness.lib("Containers", Default.bundleID)
        harness.put(cache)
        harness.put(container)

        var items = harness.scanner.scan(harness.target(), installedApps: nil, registeredCopies: [], homebrew: nil)
        XCTAssertEqual(harness.item(items, container)?.lock, .protectedByMacOS)
        XCTAssertEqual(harness.item(items, cache)?.lock, .appListNotReady)

        items = harness.scanner.scan(harness.target(confirmed: false), installedApps: nil, registeredCopies: [], homebrew: nil)
        XCTAssertTrue(items.allSatisfy { $0.lock == .identityNotConfirmed })
    }

    /// A listed copy of the target under an unnormalized path is still the target, not a second copy.
    func testListedTargetWithUnnormalizedPathIsNotASecondCopy() {
        let cache = harness.lib("Caches", Default.bundleID)
        harness.put(cache)
        let unnormalized = (Default.bundlePath as NSString).deletingLastPathComponent + "/./"
            + (Default.bundlePath as NSString).lastPathComponent
        let listed = ApplicationInfo(name: Default.displayName, bundlePath: unnormalized)

        let items = harness.scanner.scan(harness.target(), installedApps: [listed], registeredCopies: [], homebrew: nil)

        XCTAssertNil(harness.item(items, cache)?.lock)
    }

    /// An index that does not list the target is stale, whoever passes it, so it cannot rule out a twin.
    func testIndexWithoutTheTargetLocksEveryRow() throws {
        let cache = harness.lib("Caches", Default.bundleID)
        harness.put(cache)
        let other = try harness.installDifferentApp(name: "Different")

        let items = harness.scanner.scan(harness.target(), installedApps: [other], registeredCopies: [], homebrew: nil)

        XCTAssertEqual(harness.item(items, cache)?.lock, .appListNotReady)
    }

    func testLockPrecedence() throws {
        let cache = harness.lib("Caches", Default.bundleID)
        let container = harness.lib("Containers", Default.bundleID)
        let named = harness.lib("Logs", "Go")
        [cache, container, named].forEach(harness.put)
        let copyPath = "/Applications/Copy/Go.app"
        try harness.installOther(path: copyPath, bundleID: "com.x.go")
        let copy = ApplicationInfo(name: "Go", bundlePath: copyPath)

        // Identity beats second copy.
        var items = harness.scan(harness.target(name: "Go", bundleID: "com.x.go", confirmed: false), others: [copy])
        XCTAssertTrue(items.allSatisfy { $0.lock == .identityNotConfirmed })

        // Second copy beats nameNotCertain.
        items = harness.scan(harness.target(name: "Go", bundleID: "com.x.go"), others: [copy])
        XCTAssertEqual(harness.item(items, named)?.lock, .secondCopyInstalled)

        // A protected folder is only ever read by bundle ID, never by name, so its row is locked as
        // protected while a name match elsewhere keeps its own lock.
        let shortProtected = harness.lib("Containers", "com.x.go")
        harness.put(shortProtected)
        items = harness.scan(harness.target(name: "Go", bundleID: "com.x.go"))
        XCTAssertEqual(harness.item(items, shortProtected)?.lock, .protectedByMacOS)
        XCTAssertEqual(harness.item(items, named)?.lock, .nameNotCertain)
    }

    func testIgnoresDifferentlyCasedOnDiskName() {
        let onDisk = harness.lib("Caches", "Com.X.App")
        harness.put(onDisk)
        harness.fileSystem.existingFiles[harness.lib("Caches", Default.bundleID)] = true

        XCTAssertTrue(harness.scan(harness.target()).isEmpty)
    }
}
