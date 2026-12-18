// Unit tests for `RelatedItemScanner` bundle ID, name matching, guarded folders, and symlink drops.

import Foundation
@testable import SweetMX
import XCTest

/// Proves which Library items `RelatedItemScanner` discovers by bundle ID or display name and which
/// symlinked or guarded locations it excludes, using scripted seams only.
final class RelatedItemScannerMatchingTests: XCTestCase {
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

    // MARK: - Bundle ID

    func testFindsExactBundleIDItems() {
        let id = Default.bundleID
        let paths = [
            harness.lib("Preferences", id + ".plist"),
            harness.lib("Caches", id),
            harness.lib("HTTPStorages", id),
            harness.lib("HTTPStorages", id + ".binarycookies"),
            harness.lib("WebKit", id),
            harness.lib("Logs", id),
            harness.lib("Application Support", id),
        ]
        paths.forEach(harness.put)
        harness.fileSystem.allocatedSizes[harness.lib("Caches", id)] = 42

        let items = harness.scan(harness.target())

        XCTAssertEqual(Set(items.map(\.url.path)), Set(paths))
        XCTAssertTrue(items.allSatisfy { $0.match == .bundleID && $0.lock == nil })
        XCTAssertEqual(harness.item(items, harness.lib("Preferences", id + ".plist"))?.kind, .settings)
        XCTAssertEqual(harness.item(items, harness.lib("Caches", id))?.kind, .cache)
        XCTAssertEqual(harness.item(items, harness.lib("Caches", id))?.sizeBytes, 42)
        XCTAssertNil(harness.item(items, harness.lib("Logs", id))?.sizeBytes)
        XCTAssertEqual(harness.fileSystem.allocatedSizeCalls.first?.limit, RelatedItemScanner.sizeEntryLimit)
    }

    func testIgnoresSimilarBundleID() {
        harness.put(harness.lib("Caches", "com.x.app2"))
        harness.put(harness.lib("Caches", "com.x.app.helper"))
        harness.put(harness.lib("Caches", "COM.X.APP"))
        harness.put(harness.lib("Preferences", "com.x.app2.plist"))

        XCTAssertTrue(harness.scan(harness.target()).isEmpty)
    }

    /// A guarded item gets one look that does not follow links, and nothing else touches the guarded
    /// folders: no stat, no link resolution, no listing, no size.
    func testContainerIsLocked() {
        let containers = harness.lib("Containers", Default.bundleID)
        let scripts = harness.lib("Application Scripts", Default.bundleID)
        harness.put(containers)
        harness.put(scripts)
        harness.fileSystem.allocatedSizes[containers] = 99

        let items = harness.scan(harness.target())

        XCTAssertEqual(items.count, 2)
        XCTAssertTrue(items.allSatisfy { $0.lock == .protectedByMacOS && $0.kind == .container && $0.sizeBytes == nil })
        XCTAssertEqual(harness.fileSystem.itemKindCalls.map(\.path).sorted(), [scripts, containers].sorted())
        let guarded = [harness.lib("Containers"), harness.lib("Application Scripts")]
        let inGuarded: (String) -> Bool = { path in guarded.contains { path == $0 || path.hasPrefix($0 + "/") } }
        XCTAssertFalse(harness.fileSystem.fileExistsAtPathCalls.contains(where: inGuarded))
        XCTAssertFalse(harness.fileSystem.isSymbolicLinkCalls.map(\.path).contains(where: inGuarded))
        XCTAssertFalse(harness.fileSystem.resolvingSymlinksCalls.map(\.path).contains(where: inGuarded))
        XCTAssertFalse(harness.fileSystem.contentsOfDirectoryCalls.map(\.path).contains(where: inGuarded))
        XCTAssertFalse(harness.fileSystem.allocatedSizeCalls.map(\.url.path).contains(where: inGuarded))
    }

    /// A link in a guarded folder could stand for anything, so it gives no row.
    func testLinkedContainerIsDropped() {
        harness.fileSystem.itemKinds[harness.lib("Containers", Default.bundleID)] = .symbolicLink

        XCTAssertTrue(harness.scan(harness.target()).isEmpty)
    }

    /// Group container names are group IDs, almost never the bundle ID, and looking may raise a privacy
    /// prompt, so the bundle ID rule never reads there.
    func testGroupContainerIsNeverLookedUpByBundleID() {
        let group = harness.lib("Group Containers", Default.bundleID)
        harness.put(group)

        XCTAssertTrue(harness.scan(harness.target()).isEmpty)
        XCTAssertFalse(harness.fileSystem.itemKindCalls.contains { $0.path.hasPrefix(harness.lib("Group Containers")) })
        XCTAssertFalse(harness.fileSystem.fileExistsAtPathCalls.contains { $0.hasPrefix(harness.lib("Group Containers")) })
    }

    // MARK: - Name Matches

    func testNameMatchSelectableWhenUnique() {
        let folder = harness.lib("Application Support", "sample pro")
        harness.put(folder)
        harness.list(harness.lib("Application Support"), ["sample pro", "Other"])
        harness.list(harness.lib("Caches"), [])
        harness.list(harness.lib("Logs"), [])

        let items = harness.scan(harness.target())

        XCTAssertEqual(items.map(\.url.path), [folder])
        XCTAssertEqual(items.first?.match, .name)
        XCTAssertNil(items.first?.lock)
    }

    func testNameMatchIsNotListedTwiceWithBundleIDMatch() {
        let both = harness.lib("Application Support", Default.bundleID)
        harness.put(both)
        harness.list(harness.lib("Application Support"), [Default.bundleID])

        let items = harness.scan(harness.target(name: Default.bundleID))

        XCTAssertEqual(items.count, 1)
        XCTAssertEqual(items.first?.match, .bundleID)
    }

    func testLocksNameMatchWhenAnotherAppSharesName() throws {
        harness.put(harness.lib("Caches", Default.displayName))
        let other = try harness.installDifferentApp(name: "SAMPLE PRO")

        let items = harness.scan(harness.target(), others: [other])

        XCTAssertEqual(items.first?.lock, .nameNotCertain)
    }

    func testLocksShortNameMatch() {
        harness.put(harness.lib("Logs", "Go"))
        harness.list(harness.lib("Logs"), ["Go"])

        let items = harness.scan(harness.target(name: "Go", path: "/Applications/Go.app"))

        XCTAssertEqual(items.map(\.url.path), [harness.lib("Logs", "Go")])
        XCTAssertEqual(items.first?.lock, .nameNotCertain)
    }

    // MARK: - Links and Containment

    func testDropsSymlinkCandidate() {
        let linked = harness.lib("Caches", Default.bundleID)
        harness.put(linked)
        harness.fileSystem.symbolicLinks.insert(linked)
        harness.put(harness.lib("Logs", Default.bundleID))
        harness.fileSystem.resolvedPaths[harness.lib("Logs", Default.bundleID)] = URL(fileURLWithPath: "/Volumes/Other/elsewhere")

        XCTAssertTrue(harness.scan(harness.target()).isEmpty)
    }

    func testDropsCandidateWhenAllowlistedFolderIsALink() {
        harness.put(harness.lib("Caches", Default.bundleID))
        harness.fileSystem.symbolicLinks.insert(harness.lib("Caches"))

        XCTAssertTrue(harness.scan(harness.target()).isEmpty)
    }
}
