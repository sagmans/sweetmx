// Shared launcher test harness and state-level unit tests for `LauncherModel`.

@testable import SweetMX
import WMPlatform
import XCTest

/// Shared launcher model fixture wiring `MockFileSystem`, `MockPasteboard`, `MockWorkspace`,
/// `MockEventSource`, and the standard 4-app layout for model and key-routing test suites.
@MainActor
final class LauncherTestHarness {
    let fileSystem = MockFileSystem()
    let pasteboard = MockPasteboard()
    let workspace = MockWorkspace()
    let eventSource = MockEventSource()
    /// Kept alive because the model reads the uninstall switch live at use time.
    var preferences: IsolatedPreferences!
    var searchService: SearchService!
    var clipboardManager: ClipboardManager!
    var model: LauncherModel!

    init(uninstallEnabled: Bool = true) {
        fileSystem.mockURLs = [URL(fileURLWithPath: AppDirectoryFixture.Path.appSupport)]
        AppDirectoryFixture.populateStandardLauncherApps(in: fileSystem)
        model = makeModel(uninstallEnabled: uninstallEnabled)
    }

    func makeModel(uninstallEnabled: Bool = true, recentsStorageURL: URL? = nil) -> LauncherModel {
        preferences = IsolatedPreferences(uninstallEnabled: uninstallEnabled)
        let created: LauncherModel
        if let recentsStorageURL {
            // Wire isolated disk recents through the designated initializer so
            // `LauncherModel.convenience init` stays free of test-only parameters.
            let apps = AppSearchModel(
                workspace: workspace,
                fileSystem: fileSystem,
                recents: RecentApplicationsStore(storageURL: recentsStorageURL)
            )
            created = LauncherModel(
                apps: apps,
                clips: ClipboardModel(
                    replay: ClipboardReplay(workspace: workspace, pasteboard: pasteboard, eventSource: eventSource)
                ),
                uninstall: .live(
                    workspace: workspace,
                    fileSystem: fileSystem,
                    installedApps: { [weak apps] in apps?.searchService?.applicationSnapshot().applications }
                ),
                uninstallSettings: preferences.uninstallSettings
            )
        } else {
            created = LauncherModel(
                workspace: workspace,
                pasteboard: pasteboard,
                eventSource: eventSource,
                fileSystem: fileSystem,
                uninstallSettings: preferences.uninstallSettings
            )
        }
        searchService = SearchService(indexer: ApplicationIndexer(fileSystem: fileSystem))
        created.setSearchService(searchService)
        clipboardManager = ClipboardManager(pasteboard: pasteboard, fileSystem: fileSystem)
        created.setClipboardManager(clipboardManager)
        return created
    }

    /// Polls the pasteboard directly instead of waiting for the monitor timer, which can fire late on a loaded runner.
    func addClipboardHistoryItem(_ content: String, file: StaticString = #filePath, line: UInt = #line) {
        pasteboard.simulateExternalChange(content: content)
        clipboardManager.checkForChanges()
        XCTAssertEqual(clipboardManager.getHistory().first?.content, content, file: file, line: line)
    }

    /// Writes history to the mock store and loads it into a fresh manager.
    func seedClipboardHistory(_ items: [ClipboardItem]) throws {
        let appSupportURL = try XCTUnwrap(fileSystem.urls(for: .applicationSupportDirectory, in: .userDomainMask).first)
        let storageURL = appSupportURL
            .appendingPathComponent(AppDataLocation.folderName, isDirectory: true)
            .appendingPathComponent(ClipboardTestFixture.Path.historyFileName)
        _ = try fileSystem.createFile(atPath: storageURL.path, contents: ClipboardHistoryArchive.encode(items), attributes: nil)

        clipboardManager = ClipboardManager(pasteboard: pasteboard, fileSystem: fileSystem)
        model.setClipboardManager(clipboardManager)
    }
}

/// State-level tests for `LauncherModel`: application mode, clipboard mode, mode switching,
/// presentation lifecycle, escape handling, and exact substring highlight ranking.
@MainActor
final class LauncherModelTests: XCTestCase {
    private var harness: LauncherTestHarness!

    private var model: LauncherModel {
        harness.model
    }

    override static func setUp() {
        super.setUp()
        OverlayScrollBars.pin()
    }

    override func setUp() async throws {
        try await super.setUp()
        harness = LauncherTestHarness()
    }

    override func tearDown() async throws {
        harness?.model.hide()
        harness = nil
        try await super.tearDown()
    }

    // MARK: - Application Mode

    func testShowDefaultsToApplicationsMode() {
        model.show()
        XCTAssertEqual(model.mode, .applications)
        XCTAssertEqual(model.placeholder, "Search applications...")
    }

    func testTypingInApplicationsModeStaysInApplicationsMode() {
        model.show()
        model.setQueryImmediately("Safari")
        XCTAssertEqual(model.mode, .applications)
    }

    func testTypingGreaterThanInApplicationsModeDoesNotSwitchModes() {
        model.show()
        model.setQueryImmediately(">")
        XCTAssertEqual(model.mode, .applications)
    }

    func testApplicationsModeEmptyQueryShowsAllApplications() {
        model.show()
        XCTAssertEqual(model.resultCount, 4)
    }

    func testApplicationsModeOrdersByRecentApps() throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("SweetMXRecentsTest-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: tempRoot,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: PrivateFileStore.Limit.directoryMode]
        )
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let recentURL = tempRoot.appendingPathComponent(RecentApplicationsStore.Limit.fileName)
        let recentPaths = [
            "/Applications/Slack.app",
            "/System/Applications/Safari.app",
        ]
        let payload = try JSONEncoder().encode(recentPaths)
        let outcome = PrivateFileStore.write(
            payload,
            to: recentURL,
            tempPrefix: RecentApplicationsStore.Limit.tempPrefix,
            maxBytes: RecentApplicationsStore.Limit.maxBytes
        )
        XCTAssertEqual(outcome, .written)

        let freshModel = harness.makeModel(recentsStorageURL: recentURL)
        defer { freshModel.hide() }
        freshModel.show()

        XCTAssertEqual(freshModel.apps.rows.first?.name, "Slack")
    }

    // MARK: - Clipboard Mode

    func testShowClipboardModeStartsInClipboardMode() {
        model.show(mode: .clipboard)
        XCTAssertEqual(model.mode, .clipboard)
        XCTAssertEqual(model.placeholder, "Search clipboard history...")
    }

    func testTypingInClipboardModeStaysInClipboardMode() {
        model.show(mode: .clipboard)
        model.setQueryImmediately("Safari")
        XCTAssertEqual(model.mode, .clipboard)
    }

    func testClipboardModeEmptyQueryShowsAllHistory() {
        harness.addClipboardHistoryItem("First item")
        harness.addClipboardHistoryItem("Second item")
        harness.addClipboardHistoryItem("Third item")

        model.show(mode: .clipboard)
        model.setQueryImmediately("")

        XCTAssertEqual(model.mode, .clipboard)
        XCTAssertEqual(model.resultCount, 3)
    }

    func testClipboardModeQueryFiltersHistory() {
        harness.addClipboardHistoryItem("Hello World")
        harness.addClipboardHistoryItem("Test Message")
        harness.addClipboardHistoryItem("Hello Again")

        model.show(mode: .clipboard)
        model.setQueryImmediately("Hello")

        XCTAssertEqual(model.mode, .clipboard)
        XCTAssertEqual(model.resultCount, 2)
    }

    func testClipboardModeQueryIsCaseInsensitive() {
        harness.addClipboardHistoryItem("HELLO WORLD")

        model.show(mode: .clipboard)
        model.setQueryImmediately("hello")

        XCTAssertEqual(model.mode, .clipboard)
        XCTAssertGreaterThan(model.resultCount, 0)
    }

    func testQueryPropertyReturnsCurrentValueInClipboardMode() {
        model.show(mode: .clipboard)
        model.setQueryImmediately("test")
        XCTAssertEqual(model.query, "test")
    }

    // MARK: - Mode Switching

    func testSwitchModeSwitchesModesWithoutTypingTriggers() {
        model.show()
        XCTAssertEqual(model.mode, .applications)

        model.switchMode(to: .clipboard)
        XCTAssertEqual(model.mode, .clipboard)

        model.switchMode(to: .applications)
        XCTAssertEqual(model.mode, .applications)
    }

    func testShowWithoutModeResetsToApplicationsMode() {
        model.show(mode: .clipboard)
        XCTAssertEqual(model.mode, .clipboard)
        model.hide()

        model.show()
        XCTAssertEqual(model.mode, .applications)
    }

    // MARK: - Presentation

    func testPresentationFollowsShowAndHide() {
        XCTAssertFalse(model.isPresented, "A new launcher starts closed")

        model.show()
        XCTAssertTrue(model.isPresented)
        model.show()
        XCTAssertTrue(model.isPresented, "A second show keeps the launcher open")

        model.hide()
        XCTAssertFalse(model.isPresented)
        model.hide()
        XCTAssertFalse(model.isPresented, "A second hide keeps the launcher closed")
    }

    func testShowClearsQueryFromPreviousSession() {
        model.show()
        model.setQueryImmediately("Safari")
        model.hide()

        model.show()

        XCTAssertEqual(model.query, "")
    }

    func testShowDoesNotTouchTheClipboard() {
        model.show(mode: .clipboard)

        XCTAssertEqual(harness.pasteboard.clearContentsCalls, 0)
        XCTAssertEqual(harness.pasteboard.setStringCalls.count, 0)
    }

    func testCopySelectionDismissesTheLauncher() throws {
        try harness.seedClipboardHistory([ClipboardItem(content: "hello")])
        var dismissCount = 0
        model.onDismiss = { _ in dismissCount += 1 }
        model.show(mode: .clipboard)

        XCTAssertTrue(model.copySelection())

        XCTAssertEqual(dismissCount, 1)
    }

    func testControllerToggleOpensAndClosesTheLauncher() {
        let controller = LauncherController(model: model)
        defer { controller.panel.orderOut(nil) }
        XCTAssertFalse(controller.isVisible)

        for _ in 0 ..< 2 {
            controller.toggle(mode: nil)
            XCTAssertTrue(controller.isVisible, "Toggle while closed should open")
            XCTAssertTrue(model.isPresented)

            controller.toggle(mode: nil)
            XCTAssertFalse(controller.isVisible, "Toggle while open should close")
            XCTAssertFalse(model.isPresented)
        }
    }

    // MARK: - Escape

    func testEscapeWithTextClearsSelectionAndDismisses() throws {
        try harness.seedClipboardHistory([ClipboardItem(content: "hello")])

        var dismissCount = 0
        model.onDismiss = { _ in dismissCount += 1 }
        model.show(mode: .clipboard)
        XCTAssertEqual(model.selection, 0)

        model.query = "abc"
        model.escape()

        XCTAssertEqual(model.query, "")
        XCTAssertNil(model.selection)
        XCTAssertEqual(dismissCount, 1)
    }

    func testEscapeWithEmptyTextDismisses() {
        var dismissCount = 0
        model.onDismiss = { _ in dismissCount += 1 }
        model.show()
        XCTAssertEqual(model.query, "")

        model.escape()

        XCTAssertEqual(dismissCount, 1)
    }

    // MARK: - Exact Substring Highlight

    func testExactSubstringHighlightInClipboardSearch() throws {
        try harness.seedClipboardHistory([
            ClipboardItem(content: "[13:52:52] [~/work/ember-7k][main] (~6, ?1)"),
            // Contains every character of "[main]" but scattered, so it must rank below the exact match.
            ClipboardItem(content: "[log] message about interesting news]"),
        ])

        model.show(mode: .clipboard)
        model.setQueryImmediately("[main]")

        XCTAssertEqual(model.resultCount, 2, "Both items should match")
        let first = try XCTUnwrap(model.clips.rows.first)
        XCTAssertTrue(first.preview.contains("[main]"), "Row 0 should display item containing exact '[main]'")
        XCTAssertFalse(first.runs.isEmpty, "Row should carry highlight runs for matched characters")
    }

    func testHighlightedIndicesAreContiguousForExactSubstring() throws {
        try harness.seedClipboardHistory([ClipboardItem(content: "test [main] string")])

        model.show(mode: .clipboard)
        model.setQueryImmediately("[main]")

        let results = harness.clipboardManager.searchHistoryWithMatches(query: "[main]")
        XCTAssertEqual(results.count, 1)

        let indices = results[0].matchedIndices
        XCTAssertEqual(indices.count, 6, "Should have 6 indices for '[main]'")
        for i in 1 ..< indices.count {
            XCTAssertEqual(indices[i], indices[i - 1] + 1, "Indices should be contiguous for exact substring")
        }

        let content = results[0].item.content
        let startIdx = try content.index(content.startIndex, offsetBy: XCTUnwrap(indices.first))
        let endIdx = try content.index(content.startIndex, offsetBy: XCTUnwrap(indices.last) + 1)
        XCTAssertEqual(String(content[startIdx ..< endIdx]), "[main]")

        // The row must highlight exactly the same span.
        let row = try XCTUnwrap(model.clips.rows.first)
        XCTAssertEqual(row.runs.map { String(row.preview[$0.range]) }, ["[main]"])
    }
}
