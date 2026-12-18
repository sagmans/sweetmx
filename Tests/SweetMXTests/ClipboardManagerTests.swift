// Unit tests for `ClipboardManager` capture, deduplication, retention cap, and directory setup.

@testable import SweetMX
import XCTest

/// Unit tests covering `ClipboardManager` pasteboard capture, consecutive duplicate filtering,
/// history size cap, empty/non-text ignoring, and Application Support directory initialization.
@MainActor
final class ClipboardManagerTests: XCTestCase {
    private var fixture: ClipboardTestFixture!

    override func setUp() async throws {
        try await super.setUp()
        fixture = ClipboardTestFixture()
    }

    override func tearDown() async throws {
        fixture = nil
        try await super.tearDown()
    }

    // MARK: - Capture

    func testNewClipboardContentCapturedWhenChangeCountChanges() {
        let manager = fixture.makeManager()
        XCTAssertEqual(manager.getHistory().count, 0, "History should start empty")

        fixture.simulateClipboardChange(content: "Test content 1", in: manager)

        let history = manager.getHistory()
        XCTAssertEqual(history.count, 1, "History should have 1 item after clipboard change")
        XCTAssertEqual(history.first?.content, "Test content 1")
    }

    func testMultipleClipboardChangesAreCaptured() {
        let manager = fixture.makeManager()

        fixture.simulateClipboardChange(content: "First item", in: manager)
        fixture.simulateClipboardChange(content: "Second item", in: manager)
        fixture.simulateClipboardChange(content: "Third item", in: manager)

        let history = manager.getHistory()
        XCTAssertEqual(history.count, 3, "History should have 3 items")
        XCTAssertEqual(history[0].content, "Third item")
        XCTAssertEqual(history[1].content, "Second item")
        XCTAssertEqual(history[2].content, "First item")
    }

    func testClipboardContentNotCapturedIfChangeCountUnchanged() {
        fixture.pasteboard.setInitialState(content: "Initial content", changeCount: 5)
        let manager = fixture.makeManager()

        XCTAssertEqual(manager.getHistory().count, 0, "History should start empty")

        manager.checkForChanges()

        XCTAssertEqual(manager.getHistory().count, 0, "History should still be empty when changeCount hasn't changed")
    }

    // MARK: - Duplicate Filtering

    func testDuplicateConsecutiveContentIsIgnored() {
        let manager = fixture.makeManager()

        fixture.simulateClipboardChange(content: "Duplicate content", in: manager)
        fixture.simulateClipboardChange(content: "Duplicate content", in: manager)

        let history = manager.getHistory()
        XCTAssertEqual(history.count, 1, "Duplicate consecutive content should be ignored")
        XCTAssertEqual(history.first?.content, "Duplicate content")
    }

    func testNonConsecutiveDuplicatesAreKept() {
        let manager = fixture.makeManager()

        fixture.simulateClipboardChange(content: "Content A", in: manager)
        fixture.simulateClipboardChange(content: "Content B", in: manager)
        fixture.simulateClipboardChange(content: "Content A", in: manager)

        let history = manager.getHistory()
        XCTAssertEqual(history.count, 3, "Non-consecutive duplicates should be kept")
        XCTAssertEqual(history[0].content, "Content A")
        XCTAssertEqual(history[1].content, "Content B")
        XCTAssertEqual(history[2].content, "Content A")
    }

    // MARK: - History Limit

    func testHistoryLimitedToMaxCount() {
        let manager = fixture.makeManager()

        for i in 1 ... 55 {
            fixture.simulateClipboardChange(content: "Item \(i)", in: manager)
        }

        let history = manager.getHistory()
        XCTAssertEqual(history.count, 50, "History should be limited to 50 items")
        XCTAssertEqual(history.first?.content, "Item 55", "Most recent item should be first")
        XCTAssertEqual(history.last?.content, "Item 6", "Oldest kept item should be item 6")
    }

    // MARK: - Empty and Non-Text Content

    func testEmptyClipboardContentIsIgnored() {
        let manager = fixture.makeManager()

        fixture.pasteboard.simulateExternalChange(content: "")
        manager.checkForChanges()

        XCTAssertEqual(manager.getHistory().count, 0, "Empty clipboard content should be ignored")
    }

    func testNilClipboardContentIsIgnored() {
        let manager = fixture.makeManager()

        fixture.pasteboard.simulateExternalChange(content: nil)
        manager.checkForChanges()

        XCTAssertEqual(manager.getHistory().count, 0, "Nil clipboard content should be ignored")
    }

    func testWhitespaceOnlyContentIsCaptured() {
        let manager = fixture.makeManager()

        fixture.simulateClipboardChange(content: "   ", in: manager)

        let history = manager.getHistory()
        XCTAssertEqual(history.count, 1, "Whitespace content should be captured")
        XCTAssertEqual(history.first?.content, "   ")
    }

    // MARK: - Storage Directory Creation

    func testSweetMXDirectoryCreatedIfNotExists() {
        _ = fixture.makeManager()

        XCTAssertTrue(fixture.fileSystem.createDirectoryCalls.count > 0, "Should attempt to create directory")
        let createCall = fixture.fileSystem.createDirectoryCalls.first
        XCTAssertTrue(createCall?.url.path.contains(AppDataLocation.folderName) == true, "Should create the app data directory")
        XCTAssertTrue(createCall?.createIntermediates == true, "Should create intermediate directories")
    }

    func testDirectoryNotRecreatedIfExists() {
        fixture.fileSystem.addFile(at: fixture.appDirectoryURL.path, isDirectory: true)

        _ = fixture.makeManager()

        XCTAssertEqual(fixture.fileSystem.createDirectoryCalls.count, 0, "Should not create directory if it exists")
    }
}
