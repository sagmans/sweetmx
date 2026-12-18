// Shared clipboard test fixture pairing mock storage with deterministic polling helpers.

import Foundation
@testable import SweetMX
import XCTest

/// Isolated mock pasteboard, Application Support storage, and synchronous polling helpers shared
/// across clipboard unit and integration suites so tests stay deterministic without monitor sleeps.
@MainActor
final class ClipboardTestFixture {
    enum Path {
        static let appSupport = "/Users/testuser/Library/Application Support"
        static let historyFileName = "clipboard_history.json"
    }

    let pasteboard = MockPasteboard()
    let fileSystem = MockFileSystem()
    let appSupportURL: URL
    let appDirectoryURL: URL
    let storageURL: URL

    init() {
        appSupportURL = URL(fileURLWithPath: Path.appSupport)
        fileSystem.mockURLs = [appSupportURL]
        appDirectoryURL = appSupportURL.appendingPathComponent(AppDataLocation.folderName, isDirectory: true)
        storageURL = appDirectoryURL.appendingPathComponent(Path.historyFileName)
    }

    /// Creates a `ClipboardManager` backed by this fixture's mock pasteboard and file system.
    func makeManager(pasteboard: MockPasteboard? = nil, fileSystem: MockFileSystem? = nil) -> ClipboardManager {
        ClipboardManager(
            pasteboard: pasteboard ?? self.pasteboard,
            fileSystem: fileSystem ?? self.fileSystem
        )
    }

    /// Simulates an external copy, polls once directly to avoid racing the 0.5 s monitor timer,
    /// verifies capture, and flushes persistence so reloads observe deterministic storage state.
    func simulateClipboardChange(
        content: String,
        in manager: ClipboardManager,
        pasteboard: MockPasteboard? = nil,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let targetPasteboard = pasteboard ?? self.pasteboard
        targetPasteboard.simulateExternalChange(content: content)
        manager.checkForChanges()
        XCTAssertEqual(manager.getHistory().first?.content, content, file: file, line: line)
        manager.flushPendingPersistence()
    }

    /// Encodes `items` in the archive format `ClipboardManager` persists.
    func encodeHistory(_ items: [ClipboardItem]) throws -> Data {
        try ClipboardHistoryArchive.encode(items)
    }

    /// Pre-populates the mock history archive file with `items`.
    func seedPersistedHistory(_ items: [ClipboardItem]) throws {
        try fileSystem.addFile(at: storageURL.path, contents: encodeHistory(items))
    }
}
