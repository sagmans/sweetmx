// Integration tests for clipboard persistence, recovery, search, and retention across restarts.

@testable import SweetMX
import XCTest

/// Integration tests verifying multi-instance clipboard persistence, corruption recovery,
/// post-restart search, and retention cap enforcement across simulated app restarts.
///
/// Single-instance capture, duplicate filtering, empty/nil handling, directory creation, and basic
/// search unit behaviors live in `ClipboardManagerTests` and `ClipboardManagerPersistenceAndSearchTests`.
@MainActor
final class ClipboardFlowIntegrationTests: XCTestCase {
    private var fixture: ClipboardTestFixture!

    override func setUp() async throws {
        try await super.setUp()
        fixture = ClipboardTestFixture()
    }

    override func tearDown() async throws {
        fixture = nil
        try await super.tearDown()
    }

    // MARK: - Persistence Across Restarts

    func testHistoryPersistsWithManyItems() {
        let manager1 = fixture.makeManager()
        for i in 1 ... 10 {
            fixture.simulateClipboardChange(content: "Item \(i)", in: manager1)
        }

        let manager2 = fixture.makeManager(pasteboard: MockPasteboard())

        let history = manager2.getHistory()
        XCTAssertEqual(history.count, 10)
        XCTAssertEqual(history.first?.content, "Item 10", "Most recent should be first")
        XCTAssertEqual(history.last?.content, "Item 1", "Oldest should be last")
    }

    func testNewItemsAppendToPersistedHistory() {
        let manager1 = fixture.makeManager()
        fixture.simulateClipboardChange(content: "Original item", in: manager1)

        // `simulateClipboardChange` flushes pending persistence synchronously, so the restarted
        // manager reads the saved archive without sleeping on the run loop.
        let freshPasteboard = MockPasteboard()
        let manager2 = fixture.makeManager(pasteboard: freshPasteboard)
        fixture.simulateClipboardChange(content: "New item", in: manager2, pasteboard: freshPasteboard)

        let history = manager2.getHistory()
        XCTAssertEqual(history.count, 2)
        XCTAssertEqual(history[0].content, "New item")
        XCTAssertEqual(history[1].content, "Original item")
    }

    func testPersistenceWithNoExistingFile() {
        XCTAssertNil(fixture.fileSystem.fileContents[fixture.storageURL.path])

        let manager = fixture.makeManager()
        fixture.simulateClipboardChange(content: "First ever item", in: manager)

        XCTAssertNotNil(fixture.fileSystem.fileContents[fixture.storageURL.path], "History should be persisted")

        let manager2 = fixture.makeManager(pasteboard: MockPasteboard())
        XCTAssertEqual(manager2.getHistory().count, 1)
        XCTAssertEqual(manager2.getHistory().first?.content, "First ever item")
    }

    func testPersistenceHandlesCorruptedFile() throws {
        let corruptedData = try XCTUnwrap("{{invalid json}}".data(using: .utf8))
        fixture.fileSystem.addFile(at: fixture.storageURL.path, contents: corruptedData)

        let manager = fixture.makeManager()

        XCTAssertEqual(manager.getHistory().count, 0)

        // After degrading gracefully on corrupt disk state, new copies must still capture and persist.
        fixture.simulateClipboardChange(content: "Recovery item", in: manager)
        XCTAssertEqual(manager.getHistory().count, 1)
        XCTAssertEqual(manager.getHistory().first?.content, "Recovery item")
    }

    // MARK: - Search and Lifecycle Across Restarts

    func testSearchAfterPersistence() {
        let manager1 = fixture.makeManager()
        fixture.simulateClipboardChange(content: "Searchable content", in: manager1)
        fixture.simulateClipboardChange(content: "Other stuff", in: manager1)

        let manager2 = fixture.makeManager(pasteboard: MockPasteboard())
        let results = manager2.searchHistory(query: "Searchable")

        XCTAssertEqual(results.count, 1)
        XCTAssertEqual(results.first?.content, "Searchable content")
    }

    func testFullLifecycleIntegration() {
        let manager1 = fixture.makeManager()

        fixture.simulateClipboardChange(content: "Meeting notes from today", in: manager1)
        fixture.simulateClipboardChange(content: "https://example.com", in: manager1)
        fixture.simulateClipboardChange(content: "Password123!", in: manager1)
        fixture.simulateClipboardChange(content: "Code snippet: let x = 5", in: manager1)

        XCTAssertEqual(manager1.getHistory().count, 4)

        let urlResults = manager1.searchHistory(query: "http")
        XCTAssertEqual(urlResults.count, 1)
        XCTAssertEqual(urlResults.first?.content, "https://example.com")

        let freshPasteboard = MockPasteboard()
        let manager2 = fixture.makeManager(pasteboard: freshPasteboard)

        XCTAssertEqual(manager2.getHistory().count, 4)
        XCTAssertEqual(manager2.getHistory().first?.content, "Code snippet: let x = 5")

        fixture.simulateClipboardChange(content: "New item after restart", in: manager2, pasteboard: freshPasteboard)
        XCTAssertEqual(manager2.getHistory().count, 5)
        XCTAssertEqual(manager2.getHistory().first?.content, "New item after restart")
    }

    func testHistoryRespects50ItemLimit() {
        let manager1 = fixture.makeManager()
        for i in 1 ... 60 {
            fixture.simulateClipboardChange(content: "Item \(i)", in: manager1)
        }

        XCTAssertEqual(manager1.getHistory().count, 50)

        let manager2 = fixture.makeManager(pasteboard: MockPasteboard())
        XCTAssertEqual(manager2.getHistory().count, 50)
        XCTAssertEqual(manager2.getHistory().first?.content, "Item 60")
        XCTAssertEqual(manager2.getHistory().last?.content, "Item 11")
    }
}
