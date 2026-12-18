// Unit tests for Homebrew Caskroom receipt validation, path containment, and cleanup locking.

import Foundation
@testable import SweetMX
import XCTest

/// Proves Homebrew Caskroom receipt parsing, token and symlink validation, path containment, and
/// scan locking for Homebrew-suggested cleanup entries using scripted seams only.
final class RelatedItemScannerHomebrewTests: XCTestCase {
    private typealias Default = RelatedItemScannerHarness.Default

    private enum Fixture {
        static let oversizeReceiptBytes = 1_048_577
    }

    private var harness: RelatedItemScannerHarness!

    override func setUp() {
        super.setUp()
        harness = RelatedItemScannerHarness()
    }

    override func tearDown() {
        harness = nil
        super.tearDown()
    }

    private func receiptJSON(app: String = Default.appFileName, zap: Any) throws -> Data {
        try UninstallTestFixtures.homebrewReceiptJSON(app: app, zap: zap)
    }

    private func installReceipt(
        token: String = Default.token,
        json: Data,
        linkTarget: String? = Default.bundlePath,
        app: String = Default.appFileName
    ) {
        UninstallTestFixtures.installHomebrewReceipt(
            token: token,
            json: json,
            linkTarget: linkTarget,
            app: app,
            in: harness.fileSystem
        )
    }

    private func find() -> HomebrewReceipt? {
        HomebrewReceipt.find(for: harness.target(), library: harness.library, fileSystem: harness.fileSystem)
    }

    func testHomebrewReadsZapPaths() throws {
        try installReceipt(json: receiptJSON(zap: [
            "trash": ["~/Library/Preferences/com.x.app.helper.plist", "~/Library/Preferences/com.x.group.plist"],
            "delete": "~/Library/Application Support/Sample Pro",
            "rmdir": ["~/Library/Caches/Sample"],
        ]))
        let helper = harness.lib("Preferences", "com.x.app.helper.plist")
        let data = harness.lib("Application Support", "Sample Pro")
        let foreign = harness.lib("Preferences", "com.x.group.plist")
        [helper, data, foreign].forEach(harness.put)

        let receipt = try XCTUnwrap(find())
        XCTAssertEqual(receipt.token, Default.token)
        XCTAssertEqual(receipt.cleanupPaths.count, 4)

        let items = harness.scan(harness.target(), homebrew: receipt)

        XCTAssertEqual(Set(items.map(\.url.path)), [helper, data, foreign])
        XCTAssertEqual(harness.item(items, helper)?.match, .homebrew)
        XCTAssertEqual(harness.item(items, data)?.match, .name, "the name rule lists it first")
        XCTAssertEqual(harness.item(items, helper)?.lock, .nameNotCertain, "the ID plus a dotted part is not certain")
        XCTAssertNil(harness.item(items, data)?.lock)
        XCTAssertEqual(harness.item(items, foreign)?.lock, .nameNotCertain)
    }

    func testHomebrewKeychainPathIsDropped() throws {
        try installReceipt(json: receiptJSON(zap: ["trash": [
            "~/Library/Keychains/login.keychain-db", "~/Library/Saved Application State/com.x.app.savedState",
            "~/Library/Application Support/Sample Pro/Deep",
        ]]))
        harness.put(harness.lib("Keychains", "login.keychain-db"))
        harness.put(harness.lib("Application Support", "Sample Pro", "Deep"))

        XCTAssertTrue(harness.scan(harness.target(), homebrew: find()).isEmpty)
    }

    func testHomebrewGroupContainerIsLockedAndNotStatted() throws {
        let group = harness.lib("Group Containers", "group.com.x.app")
        try installReceipt(json: receiptJSON(zap: ["trash": ["~/Library/Group Containers/group.com.x.app"]]))

        let items = harness.scan(harness.target(), homebrew: find())

        XCTAssertEqual(items.map(\.url.path), [group])
        XCTAssertEqual(items.first?.lock, .protectedByMacOS)
        XCTAssertNil(items.first?.sizeBytes)
        XCTAssertFalse(harness.fileSystem.fileExistsAtPathCalls.contains(group))
        XCTAssertFalse(harness.fileSystem.isSymbolicLinkCalls.contains { $0.path == group })
        XCTAssertFalse(harness.fileSystem.allocatedSizeCalls.contains { $0.url.path == group })
    }

    func testHomebrewAnotherAppsCacheIsLocked() throws {
        try installReceipt(json: receiptJSON(zap: ["trash": ["~/Library/Caches/com.other.app"]]))
        harness.put(harness.lib("Caches", "com.other.app"))

        XCTAssertEqual(harness.scan(harness.target(), homebrew: find()).first?.lock, .nameNotCertain)
    }

    func testHomebrewSharedVendorFolderIsLocked() throws {
        try installReceipt(json: receiptJSON(zap: ["trash": ["~/Library/Application Support/Google"]]))
        harness.put(harness.lib("Application Support", "Google"))

        XCTAssertEqual(harness.scan(harness.target(), homebrew: find()).first?.lock, .nameNotCertain)
    }

    func testHomebrewDisplayNameRowIsLockedWhenNameIsNotCertain() throws {
        try installReceipt(json: receiptJSON(zap: ["trash": ["~/Library/Caches/Sample Pro"]]))
        harness.put(harness.lib("Caches", "Sample Pro"))
        let twin = try harness.installDifferentApp(name: "sample pro")

        XCTAssertEqual(harness.scan(harness.target(), others: [twin], homebrew: find()).first?.lock, .nameNotCertain)
    }

    func testHomebrewBundleIDFollowedByDotIsListedButLocked() throws {
        try installReceipt(json: receiptJSON(zap: ["trash": ["~/Library/Preferences/com.x.app.helper.plist"]]))
        harness.put(harness.lib("Preferences", "com.x.app.helper.plist"))

        let items = harness.scan(harness.target(), homebrew: find())

        XCTAssertEqual(items.count, 1)
        XCTAssertEqual(items.first?.lock, .nameNotCertain)
    }

    /// Removing Chrome must not offer Chrome Canary's files, whose ID only extends Chrome's.
    func testHomebrewSiblingAppSharingTheIDPrefixIsLocked() throws {
        let chrome = harness.target(name: "Google Chrome", bundleID: "com.google.Chrome")
        let canary = harness.lib("Caches", "com.google.Chrome.canary")
        harness.put(canary)
        try installReceipt(json: receiptJSON(zap: ["trash": ["~/Library/Caches/com.google.Chrome.canary"]]))

        let items = harness.scan(chrome, homebrew: HomebrewReceipt.find(for: chrome, library: harness.library, fileSystem: harness.fileSystem))

        XCTAssertEqual(items.map(\.url.path), [canary])
        XCTAssertEqual(items.first?.lock, .nameNotCertain)
    }

    /// The two names that do tie a Homebrew row to the app: the exact bundle ID and the certain name.
    func testHomebrewExactIDAndCertainNameAreSelectable() throws {
        let exact = harness.lib("Caches", "com.x.app.plist")
        let named = harness.lib("Preferences", "Sample Pro.plist")
        [exact, named].forEach(harness.put)
        try installReceipt(json: receiptJSON(zap: ["trash": [
            "~/Library/Caches/com.x.app.plist", "~/Library/Preferences/Sample Pro.plist",
        ]]))

        let items = harness.scan(harness.target(), homebrew: find())

        XCTAssertEqual(Set(items.map(\.url.path)), [exact, named])
        XCTAssertNil(harness.item(items, exact)?.lock)
        XCTAssertNil(harness.item(items, named)?.lock)
    }

    func testHomebrewReceiptWithoutLinkToTargetIsIgnored() throws {
        let json = try receiptJSON(zap: ["trash": ["~/Library/Caches/ok"]])
        installReceipt(json: json, linkTarget: nil)
        XCTAssertNil(find(), "no link at all")

        harness.reset()
        installReceipt(json: json, linkTarget: "/Applications/Other/Sample Pro.app")
        XCTAssertNil(find(), "link to a different copy")

        harness.reset()
        installReceipt(json: json)
        XCTAssertEqual(find()?.token, Default.token)
    }

    func testHomebrewRefusesLinkedMetadataOrReceipt() throws {
        let json = try receiptJSON(zap: ["trash": ["~/Library/Caches/ok"]])
        installReceipt(json: json)
        harness.fileSystem.symbolicLinks.insert("\(UninstallTestFixtures.Path.caskroom)/\(Default.token)/\(UninstallTestFixtures.Path.metadataFolder)")
        XCTAssertNil(find())

        harness.reset()
        installReceipt(json: json)
        harness.fileSystem.symbolicLinks.insert("\(UninstallTestFixtures.Path.caskroom)/\(Default.token)/\(UninstallTestFixtures.Path.receiptSuffix)")
        XCTAssertNil(find())
    }

    func testHomebrewDuplicatesOfBundleIDRowsAreDropped() throws {
        try installReceipt(json: receiptJSON(zap: ["trash": ["~/Library/Caches/com.x.app"]]))
        harness.put(harness.lib("Caches", Default.bundleID))

        let items = harness.scan(harness.target(), homebrew: find())

        XCTAssertEqual(items.count, 1)
        XCTAssertEqual(items.first?.match, .bundleID)
    }

    func testHomebrewContainerStaysLocked() throws {
        try installReceipt(json: receiptJSON(zap: ["trash": ["~/Library/Containers/org.other.id"]]))
        harness.put(harness.lib("Containers", "org.other.id"))

        let items = harness.scan(harness.target(), homebrew: find())

        XCTAssertEqual(items.first?.lock, .protectedByMacOS)
        XCTAssertNil(items.first?.sizeBytes)
    }

    func testHomebrewPathsOutsideLibraryAreDropped() throws {
        try installReceipt(json: receiptJSON(zap: ["trash": [
            "/Applications/Other.app", "~/Documents/Notes", "~/Library", "~/Library/Caches",
            "~/Library/../Documents/x", "/Users/someone/Library/Caches/x",
        ]]))

        XCTAssertEqual(find()?.cleanupPaths, [])
    }

    func testHomebrewPathThatResolvesOutsideLibraryIsDropped() throws {
        try installReceipt(json: receiptJSON(zap: ["trash": ["~/Library/Caches/Sample"]]))
        let path = harness.lib("Caches", "Sample")
        harness.put(path)
        harness.fileSystem.resolvedPaths[path] = URL(fileURLWithPath: "/Users/testuser/Documents/Sample")

        XCTAssertTrue(harness.scan(harness.target(), homebrew: find()).isEmpty)
    }

    func testHomebrewPathsWithGlobsOrParentRefsAreDropped() throws {
        try installReceipt(json: receiptJSON(zap: ["trash": [
            "~/Library/Caches/*", "~/Library/Caches/Sample?", "~/Library/Caches/../Preferences/x",
            "~/Library/Caches/./x", "~/Library/Caches//x", "~/Library/Caches/ok",
        ]]))

        XCTAssertEqual(find()?.cleanupPaths.map(\.path), [harness.lib("Caches", "ok")])
    }

    func testHomebrewReceiptMustNameTheTargetApp() throws {
        try installReceipt(json: receiptJSON(app: "Different.app", zap: ["trash": ["~/Library/Caches/ok"]]))

        XCTAssertNil(find())
    }

    func testHomebrewAmbiguousReceiptsGiveNoResult() throws {
        try installReceipt(json: receiptJSON(zap: ["trash": ["~/Library/Caches/ok"]]))
        try installReceipt(token: "sample-pro-beta", json: receiptJSON(zap: ["trash": ["~/Library/Caches/ok"]]))

        XCTAssertNil(find())
    }

    func testRejectsBadHomebrewToken() throws {
        for token in ["Sample-Pro", "-sample", "sample pro", "sample\u{0}x", ".hidden", "abc\n"] {
            harness.reset()
            try installReceipt(token: token, json: receiptJSON(zap: ["trash": ["~/Library/Caches/ok"]]))
            XCTAssertNil(find(), token)
        }
    }

    func testHomebrewHostileReceiptsNeverCrash() {
        let bodies = [
            "[]", "{}", "null", "\"text\"", "{\"uninstall_artifacts\": 5}", "{\"uninstall_artifacts\": [1, null, \"x\"]}",
            "{\"uninstall_artifacts\": [{\"app\": 7}]}",
            "{\"uninstall_artifacts\": [{\"app\": [\"Sample Pro.app\"]}, {\"zap\": 3}]}",
            "{\"uninstall_artifacts\": [{\"app\": [\"Sample Pro.app\"]}, {\"zap\": [{\"trash\": [1, {}, null]}]}]}",
            "not json",
        ]
        for body in bodies {
            harness.reset()
            installReceipt(json: Data(body.utf8))
            let receipt = find()
            XCTAssertTrue(receipt?.cleanupPaths.isEmpty ?? true, body)
        }
    }

    func testHomebrewOversizeReceiptIsIgnored() {
        installReceipt(json: Data(count: Fixture.oversizeReceiptBytes))

        XCTAssertNil(find())
    }
}
