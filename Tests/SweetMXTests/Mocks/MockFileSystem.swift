// Thread-safe in-memory `FileSystemProtocol` double isolating tests from the host filesystem.

import Foundation
@testable import SweetMX
import Synchronization

/// Thread-safe in-memory `FileSystemProtocol` double used by unit and integration tests so no test
/// touches the real macOS filesystem or home folder.
///
/// Production code calls file system seams from background queues; keeping all scripted state and
/// spy call logs inside a single `Mutex<State>` guarantees every filesystem operation and compound
/// read/write executes atomically without torn lock state.
@dynamicMemberLookup
final nonisolated class MockFileSystem: FileSystemProtocol, Sendable {
    private enum Defaults {
        static let homePath = "/Users/testuser"
        static let trashPath = "/Users/testuser/.Trash/trashed"
    }

    /// Scripted filesystem state and recorded call history protected by `state`.
    struct State: Sendable {
        // MARK: - Configurable State

        var mockHomeDirectory = URL(fileURLWithPath: Defaults.homePath)
        var mockURLs: [URL] = []
        var existingFiles: [String: Bool] = [:]
        var directoryFlags: [String: Bool] = [:]
        var directoryContents: [URL: [URL]] = [:]
        var fileContents: [String: Data] = [:]
        var contentsOfDirectoryError: (any Error)?
        var createDirectoryError: (any Error)?
        /// Kind reported per path; a path absent here reads as `.missing`.
        var itemKinds: [String: FileItemKind] = [:]
        var itemKindError: (any Error)?
        var copyItemError: (any Error)?
        var moveItemError: (any Error)?
        var removeItemError: (any Error)?
        /// Scripted outcome of `trashItem` per path; an absent path succeeds and lands in `defaultTrashURL`.
        var trashItemResults: [String: Result<URL?, any Error>] = [:]
        /// Optional side effect run after `trashItem` releases the lock, so tests can simulate
        /// filesystem races between a failed Trash move and the Finder hand-off.
        var onTrashItem: (@Sendable (URL) -> Void)?
        /// Optional side effect run after `copyItem` releases the lock, so tests can mutate the
        /// destination (for example simulating a non-directory copy) or inject post-copy errors.
        var onCopyItem: (@Sendable (URL, URL) throws -> Void)?
        /// Where an unscripted `trashItem` reports the item landed.
        var defaultTrashURL: URL? = URL(fileURLWithPath: Defaults.trashPath)
        /// Paths that answer true to `isWritableDirectory`.
        var writableDirectories: Set<String> = []
        /// Paths that answer true to `isSymbolicLink`.
        var symbolicLinks: Set<String> = []
        /// Resolved location per path; a path absent here resolves to itself.
        var resolvedPaths: [String: URL] = [:]
        /// Scripted on-disk identity token per path, so tests can simulate firmlink spellings.
        /// Absent paths have no identity and fail closed in `isSameItem`.
        var fileResourceIdentifiers: [String: String] = [:]
        /// Size per path; an absent path is unreadable (`nil`).
        var allocatedSizes: [String: Int64] = [:]

        // MARK: - Invocation Tracking

        var copyItemCalls: [(source: URL, destination: URL)] = []
        var moveItemCalls: [(source: URL, destination: URL)] = []
        var removeItemCalls: [URL] = []
        var fileExistsAtPathCalls: [String] = []
        var fileExistsWithDirectoryCalls: [(path: String, isDirectory: Bool)] = []
        var contentsOfDirectoryCalls: [URL] = []
        var createDirectoryCalls: [(url: URL, createIntermediates: Bool)] = []
        var contentsAtPathCalls: [String] = []
        var createFileCalls: [(path: String, data: Data?)] = []
        var urlsCalls: [(directory: FileManager.SearchPathDirectory, domainMask: FileManager.SearchPathDomainMask)] = []
        var trashItemCalls: [URL] = []
        var isWritableDirectoryCalls: [URL] = []
        var isSymbolicLinkCalls: [URL] = []
        var resolvingSymlinksCalls: [URL] = []
        var isSameItemCalls: [(first: URL, second: URL)] = []
        var readDataCalls: [URL] = []
        var allocatedSizeCalls: [(url: URL, limit: Int)] = []
        /// URLs asked about by `itemKind(at:)`, so a test can prove guarded items get one look only.
        var itemKindCalls: [URL] = []

        /// Forgets an item that left its place; caller holds `state`.
        mutating func clearItem(at path: String) {
            existingFiles[path] = nil
            directoryFlags[path] = nil
            itemKinds[path] = nil
        }

        /// Mirrors the source flags onto the destination; caller holds `state`.
        mutating func placeItem(from source: String, to destination: String) {
            existingFiles[destination] = true
            directoryFlags[destination] = directoryFlags[source] ?? false
            itemKinds[destination] = itemKinds[source]
        }
    }

    private let state = Mutex(State())

    /// Exposes `State` fields directly on `MockFileSystem` while serializing every access through `state`.
    subscript<Value: Sendable>(dynamicMember keyPath: WritableKeyPath<State, Value> & Sendable) -> Value {
        get { state.withLock { $0[keyPath: keyPath] } }
        set { state.withLock { $0[keyPath: keyPath] = newValue } }
    }

    // MARK: - FileSystemProtocol Implementation

    var homeDirectoryForCurrentUser: URL {
        state.withLock { $0.mockHomeDirectory }
    }

    func displayName(atPath path: String) -> String {
        (path as NSString).lastPathComponent
    }

    func urls(for directory: FileManager.SearchPathDirectory, in domainMask: FileManager.SearchPathDomainMask) -> [URL] {
        state.withLock { current in
            current.urlsCalls.append((directory: directory, domainMask: domainMask))
            return current.mockURLs
        }
    }

    func fileExists(atPath path: String) -> Bool {
        state.withLock { current in
            current.fileExistsAtPathCalls.append(path)
            return current.existingFiles[path] ?? false
        }
    }

    func fileExists(atPath path: String, isDirectory: UnsafeMutablePointer<ObjCBool>?) -> Bool {
        let (exists, isDir) = state.withLock { current -> (Bool, Bool) in
            let exists = current.existingFiles[path] ?? false
            let isDir = current.directoryFlags[path] ?? false
            current.fileExistsWithDirectoryCalls.append((path: path, isDirectory: isDir))
            return (exists, isDir)
        }
        isDirectory?.pointee = ObjCBool(isDir)
        return exists
    }

    func contentsOfDirectory(
        at url: URL,
        includingPropertiesForKeys _: [URLResourceKey]?,
        options _: FileManager.DirectoryEnumerationOptions,
        limit: Int
    ) throws -> [URL] {
        try state.withLock { current in
            current.contentsOfDirectoryCalls.append(url)
            if let error = current.contentsOfDirectoryError {
                throw error
            }
            return Array((current.directoryContents[url] ?? []).prefix(limit))
        }
    }

    func isApplicationSearchFolder(at url: URL) -> Bool {
        state.withLock { current in
            current.directoryFlags[url.path] == true && url.pathExtension.isEmpty
        }
    }

    func isApplicationBundle(at url: URL) -> Bool {
        // The fixture directory flag stands in for the native bundle structure check.
        state.withLock { current in
            current.existingFiles[url.path] == true && current.directoryFlags[url.path] == true
        }
    }

    func createDirectory(at url: URL, withIntermediateDirectories createIntermediates: Bool, attributes _: [FileAttributeKey: Any]?) throws {
        try state.withLock { current in
            current.createDirectoryCalls.append((url: url, createIntermediates: createIntermediates))
            if let error = current.createDirectoryError {
                throw error
            }
            current.existingFiles[url.path] = true
            current.directoryFlags[url.path] = true
        }
    }

    func contents(atPath path: String) -> Data? {
        state.withLock { current in
            current.contentsAtPathCalls.append(path)
            return current.fileContents[path]
        }
    }

    func createFile(atPath path: String, contents data: Data?, attributes _: [FileAttributeKey: Any]?) -> Bool {
        state.withLock { current in
            current.createFileCalls.append((path: path, data: data))
            if let data {
                current.fileContents[path] = data
            }
            current.existingFiles[path] = true
            current.directoryFlags[path] = false
            return true
        }
    }

    func write(_ data: Data, to url: URL, options _: Data.WritingOptions) throws {
        // Keep tracking consistent with createFile, since production code may switch to Data.write.
        state.withLock { current in
            current.createFileCalls.append((path: url.path, data: data))
            current.fileContents[url.path] = data
            current.existingFiles[url.path] = true
            current.directoryFlags[url.path] = false
        }
    }

    func readPrivateFile(at url: URL, maximumBytes: Int) throws -> Data? {
        try state.withLock { current in
            current.contentsAtPathCalls.append(url.path)
            guard let data = current.fileContents[url.path] else { return nil }
            guard data.count <= maximumBytes else { throw CocoaError(.fileReadTooLarge) }
            return data
        }
    }

    func writePrivateFile(_ data: Data, to url: URL) throws {
        try write(data, to: url, options: [.atomic])
    }

    func removePrivateFile(at url: URL) throws {
        state.withLock { current in
            current.fileContents[url.path] = nil
            current.existingFiles[url.path] = nil
            current.directoryFlags[url.path] = nil
        }
    }

    func itemKind(at url: URL) throws -> FileItemKind {
        try state.withLock { current in
            current.itemKindCalls.append(url)
            if let error = current.itemKindError {
                throw error
            }
            return current.itemKinds[url.path] ?? .missing
        }
    }

    func copyItem(at source: URL, to destination: URL) throws {
        let hook = try state.withLock { current -> (@Sendable (URL, URL) throws -> Void)? in
            current.copyItemCalls.append((source: source, destination: destination))
            if let error = current.copyItemError {
                throw error
            }
            current.placeItem(from: source.path, to: destination.path)
            return current.onCopyItem
        }
        try hook?(source, destination)
    }

    func moveItem(at source: URL, to destination: URL) throws {
        try state.withLock { current in
            current.moveItemCalls.append((source: source, destination: destination))
            if let error = current.moveItemError {
                throw error
            }
            current.placeItem(from: source.path, to: destination.path)
            current.clearItem(at: source.path)
        }
    }

    func removeItem(at url: URL) throws {
        try state.withLock { current in
            current.removeItemCalls.append(url)
            if let error = current.removeItemError {
                throw error
            }
            current.clearItem(at: url.path)
        }
    }

    func trashItem(at url: URL) throws -> URL? {
        let (outcome, hook) = state.withLock { current -> (Result<URL?, any Error>, (@Sendable (URL) -> Void)?) in
            current.trashItemCalls.append(url)
            let hook = current.onTrashItem
            if let result = current.trashItemResults[url.path] {
                if case .success = result {
                    current.clearItem(at: url.path)
                }
                return (result, hook)
            }
            current.clearItem(at: url.path)
            return (.success(current.defaultTrashURL), hook)
        }
        hook?(url)
        return try outcome.get()
    }

    func isWritableDirectory(at url: URL) -> Bool {
        state.withLock { current in
            current.isWritableDirectoryCalls.append(url)
            return current.writableDirectories.contains(url.path)
        }
    }

    func isSymbolicLink(at url: URL) -> Bool {
        state.withLock { current in
            current.isSymbolicLinkCalls.append(url)
            return current.symbolicLinks.contains(url.path)
        }
    }

    func resolvingSymlinks(_ url: URL) -> URL {
        state.withLock { current in
            current.resolvingSymlinksCalls.append(url)
            // Like a real file system, a link in the middle of a path redirects everything below it.
            let parts = url.pathComponents
            for count in stride(from: parts.count, through: 1, by: -1) {
                let prefix = NSString.path(withComponents: Array(parts.prefix(count)))
                guard let target = current.resolvedPaths[prefix] else { continue }
                return parts.dropFirst(count).reduce(target) { $0.appendingPathComponent($1) }
            }
            return url
        }
    }

    func isSameItem(_ first: URL, as second: URL) -> Bool {
        state.withLock { current in
            current.isSameItemCalls.append((first: first, second: second))
            guard let firstID = current.fileResourceIdentifiers[first.path],
                  let secondID = current.fileResourceIdentifiers[second.path]
            else { return false }
            return firstID == secondID
        }
    }

    /// Serves `fileContents`, so a test scripts an Info.plist with `addFile(at:contents:)`; a file over the bound reads as nil.
    func readData(at url: URL, maxBytes: Int) -> Data? {
        state.withLock { current in
            current.readDataCalls.append(url)
            guard let data = current.fileContents[url.path], data.count <= maxBytes else { return nil }
            return data
        }
    }

    func allocatedSize(at url: URL, limit: Int) -> Int64? {
        state.withLock { current in
            current.allocatedSizeCalls.append((url: url, limit: limit))
            return current.allocatedSizes[url.path]
        }
    }

    // MARK: - Helper Methods

    /// Updates existence, directory flag, and contents under one lock so concurrent readers never
    /// observe a half-registered entry.
    func addFile(at path: String, contents: Data? = nil, isDirectory: Bool = false) {
        state.withLock { current in
            current.existingFiles[path] = true
            current.directoryFlags[path] = isDirectory
            if let contents {
                current.fileContents[path] = contents
            }
        }
    }

    /// Registers a directory and its listed children under one lock so folder-listing scans see them
    /// together.
    func addDirectory(at url: URL, contents: [URL]) {
        state.withLock { current in
            current.existingFiles[url.path] = true
            current.directoryFlags[url.path] = true
            current.directoryContents[url] = contents
        }
    }
}
