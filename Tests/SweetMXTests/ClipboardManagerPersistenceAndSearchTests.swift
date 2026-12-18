// Unit tests for `ClipboardManager` search, archive persistence, migration, and match ranking.

@testable import SweetMX
import XCTest

/// Unit tests covering `ClipboardManager` history search, JSON archive persistence/migration, and
/// exact-substring versus scattered-match ranking.
@MainActor
final class ClipboardManagerPersistenceSearchTests: XCTestCase {
    private var fixture: ClipboardTestFixture!

    override func setUp() async throws {
        try await super.setUp()
        fixture = ClipboardTestFixture()
    }

    override func tearDown() async throws {
        fixture = nil
        try await super.tearDown()
    }

    // MARK: - Search

    func testSearchHistoryFiltersCaseInsensitive() {
        let manager = fixture.makeManager()
        fixture.simulateClipboardChange(content: "Hello World", in: manager)
        fixture.simulateClipboardChange(content: "hello there", in: manager)
        fixture.simulateClipboardChange(content: "HELLO AGAIN", in: manager)
        fixture.simulateClipboardChange(content: "Goodbye world", in: manager)

        let results = manager.searchHistory(query: "hello")

        XCTAssertEqual(results.count, 3, "Should find all case variations of 'hello'")
        XCTAssert(results.contains { $0.content == "Hello World" })
        XCTAssert(results.contains { $0.content == "hello there" })
        XCTAssert(results.contains { $0.content == "HELLO AGAIN" })
    }

    func testSearchHistoryFiltersCorrectly() {
        let manager = fixture.makeManager()
        fixture.simulateClipboardChange(content: "Apple", in: manager)
        fixture.simulateClipboardChange(content: "Banana", in: manager)
        fixture.simulateClipboardChange(content: "Apricot", in: manager)
        fixture.simulateClipboardChange(content: "Orange", in: manager)

        let results = manager.searchHistory(query: "an")

        XCTAssertEqual(results.count, 2, "Should find items containing 'an'")
        XCTAssert(results.contains { $0.content == "Banana" })
        XCTAssert(results.contains { $0.content == "Orange" })
    }

    func testSearchHistoryNoMatchReturnsEmpty() {
        let manager = fixture.makeManager()
        fixture.simulateClipboardChange(content: "Hello", in: manager)
        fixture.simulateClipboardChange(content: "World", in: manager)

        XCTAssertEqual(manager.searchHistory(query: "xyz").count, 0, "Should return empty for non-matching query")
    }

    func testEmptySearchReturnsAllHistory() {
        let manager = fixture.makeManager()
        fixture.simulateClipboardChange(content: "First", in: manager)
        fixture.simulateClipboardChange(content: "Second", in: manager)
        fixture.simulateClipboardChange(content: "Third", in: manager)

        let results = manager.searchHistory(query: "")

        XCTAssertEqual(results.count, 3, "Empty search should return all items")
        XCTAssertEqual(results.map(\.content), manager.getHistory().map(\.content), "Empty search should return same as getHistory()")
    }

    // MARK: - Persistence

    func testHistorySavedToJsonAfterChange() throws {
        let manager = fixture.makeManager()

        fixture.simulateClipboardChange(content: "Saved content", in: manager)

        XCTAssertTrue(fixture.fileSystem.createFileCalls.count > 0, "Should have attempted to save to file")
        let lastSaveCall = fixture.fileSystem.createFileCalls.last
        XCTAssertEqual(lastSaveCall?.path, fixture.storageURL.path, "Should save to correct path")

        let savedData = try XCTUnwrap(lastSaveCall?.data, "No data was saved")
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let loadedItems = try? decoder.decode([ClipboardItem].self, from: savedData)
        XCTAssertNotNil(loadedItems, "Saved data should be valid JSON")
        XCTAssertEqual(loadedItems?.count, 1)
        XCTAssertEqual(loadedItems?.first?.content, "Saved content")
    }

    func testHistoryLoadedFromJsonOnInit() throws {
        try fixture.seedPersistedHistory([
            ClipboardItem(content: "Existing item 1"),
            ClipboardItem(content: "Existing item 2"),
        ])

        let manager = fixture.makeManager()

        let history = manager.getHistory()
        XCTAssertEqual(history.count, 2, "Should load existing history from file")
        XCTAssertEqual(history[0].content, "Existing item 1")
        XCTAssertEqual(history[1].content, "Existing item 2")
    }

    /// Archive written before `sourceBundleID` existed; must still load, with an unknown source.
    func testHistoryWithoutSourceBundleIDLoads() {
        // A fresh timestamp keeps the fixture inside the retention window whenever the test runs.
        let stamp = ISO8601DateFormatter().string(from: Date())
        let legacy = """
        [{"content":"Legacy item","timestamp":"\(stamp)","contentType":"text"}]
        """
        fixture.fileSystem.addFile(at: fixture.storageURL.path, contents: Data(legacy.utf8))

        let history = fixture.makeManager().getHistory()

        XCTAssertEqual(history.count, 1, "Old archive should load")
        XCTAssertEqual(history.first?.content, "Legacy item")
        XCTAssertNil(history.first?.sourceBundleID)
    }

    func testHistoryPersistsAcrossManagerInstances() {
        let manager1 = fixture.makeManager()
        fixture.simulateClipboardChange(content: "Persisted content", in: manager1)

        let manager2 = fixture.makeManager(pasteboard: MockPasteboard())

        let history = manager2.getHistory()
        XCTAssertEqual(history.count, 1, "Should persist history across instances")
        XCTAssertEqual(history.first?.content, "Persisted content")
    }

    func testNoHistoryFileReturnsEmptyHistory() {
        let manager = fixture.makeManager()

        XCTAssertEqual(manager.getHistory().count, 0, "Should return empty history when no file exists")
    }

    func testCorruptedHistoryFileHandledGracefully() throws {
        let corruptedData = try XCTUnwrap("not valid json {{{".data(using: .utf8))
        fixture.fileSystem.addFile(at: fixture.storageURL.path, contents: corruptedData)

        let manager = fixture.makeManager()

        XCTAssertEqual(manager.getHistory().count, 0, "Should return empty history when file is corrupted")
    }

    // MARK: - Exact Substring Ranking

    func testExactSubstringRankedAboveScatteredMatch() throws {
        let itemWithExact = ClipboardItem(content: "[13:52:52] [~/work/ember-7k][main] (~6, ?1)")
        // Contains every character of "[main]" but scattered across the string.
        let itemWithScattered = ClipboardItem(content: "[log] message about interesting news]")
        try fixture.seedPersistedHistory([itemWithScattered, itemWithExact])

        let manager = fixture.makeManager()
        let results = manager.searchHistoryWithMatches(query: "[main]")

        XCTAssertEqual(results.count, 2, "Both items should match")
        XCTAssertEqual(results[0].item.content, itemWithExact.content, "Exact substring match should be ranked first")
        XCTAssertEqual(results[1].item.content, itemWithScattered.content, "Scattered match should be ranked second")

        let exactIndices = results[0].matchedIndices
        for i in 1 ..< exactIndices.count {
            XCTAssertEqual(exactIndices[i], exactIndices[i - 1] + 1, "Exact substring indices should be contiguous")
        }
    }

    func testMatchedIndicesPointToCorrectSubstring() throws {
        try fixture.seedPersistedHistory([ClipboardItem(content: "[13:52:52] [~/work/ember-7k][main] (~6, ?1)")])

        let manager = fixture.makeManager()
        let results = manager.searchHistoryWithMatches(query: "[main]")

        XCTAssertEqual(results.count, 1)
        let indices = results[0].matchedIndices
        XCTAssertEqual(indices.count, 6, "Should have 6 matched indices for '[main]'")

        let content = results[0].item.content
        let startIdx = try XCTUnwrap(indices.first)
        let endIdx = try XCTUnwrap(indices.last)
        let startStringIdx = content.index(content.startIndex, offsetBy: startIdx)
        let endStringIdx = content.index(content.startIndex, offsetBy: endIdx + 1)
        XCTAssertEqual(String(content[startStringIdx ..< endStringIdx]), "[main]", "Indices should point to the '[main]' substring")
    }

    func testMultipleExactSubstringMatchesRankedByRecency() throws {
        let olderItem = ClipboardItem(content: "older [main] item")
        let newerItem = ClipboardItem(content: "newer [main] item")
        try fixture.seedPersistedHistory([newerItem, olderItem])

        let manager = fixture.makeManager()
        let results = manager.searchHistoryWithMatches(query: "[main]")

        XCTAssertEqual(results.count, 2)
        XCTAssertEqual(results[0].item.content, newerItem.content, "Newer item should be first")
        XCTAssertEqual(results[1].item.content, olderItem.content, "Older item should be second")
    }
}
