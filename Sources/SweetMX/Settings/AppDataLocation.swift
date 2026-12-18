// Single source of truth for the Application Support directory shared by persisted SweetMX stores.

import Foundation

/// The one Application Support folder name for all persisted data, so the indexer, recents and
/// clipboard history cannot drift apart and a later rename touches a single place.
nonisolated enum AppDataLocation {
    static let folderName = "SweetMX"

    /// Resolves the per-user Application Support folder, falling back to home only if Foundation returns none.
    static func directoryURL(fileManager: FileManager = .default) -> URL {
        let appSupport = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fileManager.homeDirectoryForCurrentUser
        return appSupport.appendingPathComponent(folderName, isDirectory: true)
    }
}
