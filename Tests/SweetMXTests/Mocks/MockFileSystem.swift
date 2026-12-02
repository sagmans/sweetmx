import Foundation
@testable import SweetMX

/// Mock implementation of FileSystemProtocol for testing.
///
/// Production code calls it from background queues; `@unchecked Sendable` is safe because every
/// mutable property is read and written under `stateLock`.
final nonisolated class MockFileSystem: FileSystemProtocol, @unchecked Sendable {
    private let stateLock = NSLock()

    private func withStateLock<T>(_ work: () throws -> T) rethrows -> T {
        stateLock.lock()
        defer { stateLock.unlock() }
        return try work()
    }

    // MARK: - Configurable Properties

    private var _mockHomeDirectory: URL = .init(fileURLWithPath: "/Users/testuser")
    var mockHomeDirectory: URL {
        _read { stateLock.lock(); defer { stateLock.unlock() }; yield _mockHomeDirectory }
        _modify { stateLock.lock(); defer { stateLock.unlock() }; yield &_mockHomeDirectory }
    }

    private var _mockURLs: [URL] = []
    var mockURLs: [URL] {
        _read { stateLock.lock(); defer { stateLock.unlock() }; yield _mockURLs }
        _modify { stateLock.lock(); defer { stateLock.unlock() }; yield &_mockURLs }
    }

    private var _existingFiles: [String: Bool] = [:]
    var existingFiles: [String: Bool] {
        _read { stateLock.lock(); defer { stateLock.unlock() }; yield _existingFiles }
        _modify { stateLock.lock(); defer { stateLock.unlock() }; yield &_existingFiles }
    }

    private var _directoryFlags: [String: Bool] = [:]
    var directoryFlags: [String: Bool] {
        _read { stateLock.lock(); defer { stateLock.unlock() }; yield _directoryFlags }
        _modify { stateLock.lock(); defer { stateLock.unlock() }; yield &_directoryFlags }
    }

    private var _directoryContents: [URL: [URL]] = [:]
    var directoryContents: [URL: [URL]] {
        _read { stateLock.lock(); defer { stateLock.unlock() }; yield _directoryContents }
        _modify { stateLock.lock(); defer { stateLock.unlock() }; yield &_directoryContents }
    }

    private var _fileContents: [String: Data] = [:]
    var fileContents: [String: Data] {
        _read { stateLock.lock(); defer { stateLock.unlock() }; yield _fileContents }
        _modify { stateLock.lock(); defer { stateLock.unlock() }; yield &_fileContents }
    }

    private var _contentsOfDirectoryError: Error?
    var contentsOfDirectoryError: Error? {
        _read { stateLock.lock(); defer { stateLock.unlock() }; yield _contentsOfDirectoryError }
        _modify { stateLock.lock(); defer { stateLock.unlock() }; yield &_contentsOfDirectoryError }
    }

    private var _createDirectoryError: Error?
    var createDirectoryError: Error? {
        _read { stateLock.lock(); defer { stateLock.unlock() }; yield _createDirectoryError }
        _modify { stateLock.lock(); defer { stateLock.unlock() }; yield &_createDirectoryError }
    }

    private var _itemKinds: [String: FileItemKind] = [:]
    /// Kind reported per path; a path that is absent here reads as `.missing`.
    var itemKinds: [String: FileItemKind] {
        _read { stateLock.lock(); defer { stateLock.unlock() }; yield _itemKinds }
        _modify { stateLock.lock(); defer { stateLock.unlock() }; yield &_itemKinds }
    }

    private var _itemKindError: Error?
    var itemKindError: Error? {
        _read { stateLock.lock(); defer { stateLock.unlock() }; yield _itemKindError }
        _modify { stateLock.lock(); defer { stateLock.unlock() }; yield &_itemKindError }
    }

    private var _copyItemError: Error?
    var copyItemError: Error? {
        _read { stateLock.lock(); defer { stateLock.unlock() }; yield _copyItemError }
        _modify { stateLock.lock(); defer { stateLock.unlock() }; yield &_copyItemError }
    }

    private var _moveItemError: Error?
    var moveItemError: Error? {
        _read { stateLock.lock(); defer { stateLock.unlock() }; yield _moveItemError }
        _modify { stateLock.lock(); defer { stateLock.unlock() }; yield &_moveItemError }
    }

    private var _removeItemError: Error?
    var removeItemError: Error? {
        _read { stateLock.lock(); defer { stateLock.unlock() }; yield _removeItemError }
        _modify { stateLock.lock(); defer { stateLock.unlock() }; yield &_removeItemError }
    }

    /// Scripted outcome of `trashItem` per path; a path that is absent here is trashed and lands in `defaultTrashURL`.
    private var _trashItemResults: [String: Result<URL?, Error>] = [:]
    var trashItemResults: [String: Result<URL?, Error>] {
        _read { stateLock.lock(); defer { stateLock.unlock() }; yield _trashItemResults }
        _modify { stateLock.lock(); defer { stateLock.unlock() }; yield &_trashItemResults }
    }

    /// Optional side effect run right after a `trashItem` call finishes (outside `stateLock`), so
    /// tests can simulate a filesystem race between a failed Trash move and the Finder hand-off.
    private var _onTrashItem: (@Sendable (URL) -> Void)?
    var onTrashItem: (@Sendable (URL) -> Void)? {
        _read { stateLock.lock(); defer { stateLock.unlock() }; yield _onTrashItem }
        _modify { stateLock.lock(); defer { stateLock.unlock() }; yield &_onTrashItem }
    }

    /// Where an unscripted `trashItem` reports the item landed.
    private var _defaultTrashURL: URL? = URL(fileURLWithPath: "/Users/testuser/.Trash/trashed")
    var defaultTrashURL: URL? {
        _read { stateLock.lock(); defer { stateLock.unlock() }; yield _defaultTrashURL }
        _modify { stateLock.lock(); defer { stateLock.unlock() }; yield &_defaultTrashURL }
    }

    /// Paths that answer true to `isWritableDirectory`.
    private var _writableDirectories: Set<String> = []
    var writableDirectories: Set<String> {
        _read { stateLock.lock(); defer { stateLock.unlock() }; yield _writableDirectories }
        _modify { stateLock.lock(); defer { stateLock.unlock() }; yield &_writableDirectories }
    }

    /// Paths that answer true to `isSymbolicLink`.
    private var _symbolicLinks: Set<String> = []
    var symbolicLinks: Set<String> {
        _read { stateLock.lock(); defer { stateLock.unlock() }; yield _symbolicLinks }
        _modify { stateLock.lock(); defer { stateLock.unlock() }; yield &_symbolicLinks }
    }

    /// Resolved location per path; a path that is absent here resolves to itself.
    private var _resolvedPaths: [String: URL] = [:]
    var resolvedPaths: [String: URL] {
        _read { stateLock.lock(); defer { stateLock.unlock() }; yield _resolvedPaths }
        _modify { stateLock.lock(); defer { stateLock.unlock() }; yield &_resolvedPaths }
    }

    /// Scripted on-disk identity token per path, so tests can simulate firmlink spellings of the same item.
    /// Absent paths have no identity and fail closed in `isSameItem`.
    private var _fileResourceIdentifiers: [String: String] = [:]
    var fileResourceIdentifiers: [String: String] {
        _read { stateLock.lock(); defer { stateLock.unlock() }; yield _fileResourceIdentifiers }
        _modify { stateLock.lock(); defer { stateLock.unlock() }; yield &_fileResourceIdentifiers }
    }

    /// Size per path; a path that is absent here is unreadable (nil). `allocatedSizeCalls` records the limit asked for.
    private var _allocatedSizes: [String: Int64] = [:]
    var allocatedSizes: [String: Int64] {
        _read { stateLock.lock(); defer { stateLock.unlock() }; yield _allocatedSizes }
        _modify { stateLock.lock(); defer { stateLock.unlock() }; yield &_allocatedSizes }
    }

    // MARK: - Invocation Tracking

    private var _copyItemCalls: [(source: URL, destination: URL)] = []
    var copyItemCalls: [(source: URL, destination: URL)] {
        _read { stateLock.lock(); defer { stateLock.unlock() }; yield _copyItemCalls }
        _modify { stateLock.lock(); defer { stateLock.unlock() }; yield &_copyItemCalls }
    }

    private var _moveItemCalls: [(source: URL, destination: URL)] = []
    var moveItemCalls: [(source: URL, destination: URL)] {
        _read { stateLock.lock(); defer { stateLock.unlock() }; yield _moveItemCalls }
        _modify { stateLock.lock(); defer { stateLock.unlock() }; yield &_moveItemCalls }
    }

    private var _removeItemCalls: [URL] = []
    var removeItemCalls: [URL] {
        _read { stateLock.lock(); defer { stateLock.unlock() }; yield _removeItemCalls }
        _modify { stateLock.lock(); defer { stateLock.unlock() }; yield &_removeItemCalls }
    }

    private var _fileExistsAtPathCalls: [String] = []
    var fileExistsAtPathCalls: [String] {
        _read { stateLock.lock(); defer { stateLock.unlock() }; yield _fileExistsAtPathCalls }
        _modify { stateLock.lock(); defer { stateLock.unlock() }; yield &_fileExistsAtPathCalls }
    }

    private var _fileExistsWithDirectoryCalls: [(path: String, isDirectory: Bool)] = []
    var fileExistsWithDirectoryCalls: [(path: String, isDirectory: Bool)] {
        _read { stateLock.lock(); defer { stateLock.unlock() }; yield _fileExistsWithDirectoryCalls }
        _modify { stateLock.lock(); defer { stateLock.unlock() }; yield &_fileExistsWithDirectoryCalls }
    }

    private var _contentsOfDirectoryCalls: [URL] = []
    var contentsOfDirectoryCalls: [URL] {
        _read { stateLock.lock(); defer { stateLock.unlock() }; yield _contentsOfDirectoryCalls }
        _modify { stateLock.lock(); defer { stateLock.unlock() }; yield &_contentsOfDirectoryCalls }
    }

    private var _createDirectoryCalls: [(url: URL, createIntermediates: Bool)] = []
    var createDirectoryCalls: [(url: URL, createIntermediates: Bool)] {
        _read { stateLock.lock(); defer { stateLock.unlock() }; yield _createDirectoryCalls }
        _modify { stateLock.lock(); defer { stateLock.unlock() }; yield &_createDirectoryCalls }
    }

    private var _contentsAtPathCalls: [String] = []
    var contentsAtPathCalls: [String] {
        _read { stateLock.lock(); defer { stateLock.unlock() }; yield _contentsAtPathCalls }
        _modify { stateLock.lock(); defer { stateLock.unlock() }; yield &_contentsAtPathCalls }
    }

    private var _createFileCalls: [(path: String, data: Data?)] = []
    var createFileCalls: [(path: String, data: Data?)] {
        _read { stateLock.lock(); defer { stateLock.unlock() }; yield _createFileCalls }
        _modify { stateLock.lock(); defer { stateLock.unlock() }; yield &_createFileCalls }
    }

    private var _urlsCalls: [(directory: FileManager.SearchPathDirectory, domainMask: FileManager.SearchPathDomainMask)] = []
    var urlsCalls: [(directory: FileManager.SearchPathDirectory, domainMask: FileManager.SearchPathDomainMask)] {
        _read { stateLock.lock(); defer { stateLock.unlock() }; yield _urlsCalls }
        _modify { stateLock.lock(); defer { stateLock.unlock() }; yield &_urlsCalls }
    }

    private var _trashItemCalls: [URL] = []
    var trashItemCalls: [URL] {
        _read { stateLock.lock(); defer { stateLock.unlock() }; yield _trashItemCalls }
        _modify { stateLock.lock(); defer { stateLock.unlock() }; yield &_trashItemCalls }
    }

    private var _isWritableDirectoryCalls: [URL] = []
    var isWritableDirectoryCalls: [URL] {
        _read { stateLock.lock(); defer { stateLock.unlock() }; yield _isWritableDirectoryCalls }
        _modify { stateLock.lock(); defer { stateLock.unlock() }; yield &_isWritableDirectoryCalls }
    }

    private var _isSymbolicLinkCalls: [URL] = []
    var isSymbolicLinkCalls: [URL] {
        _read { stateLock.lock(); defer { stateLock.unlock() }; yield _isSymbolicLinkCalls }
        _modify { stateLock.lock(); defer { stateLock.unlock() }; yield &_isSymbolicLinkCalls }
    }

    private var _resolvingSymlinksCalls: [URL] = []
    var resolvingSymlinksCalls: [URL] {
        _read { stateLock.lock(); defer { stateLock.unlock() }; yield _resolvingSymlinksCalls }
        _modify { stateLock.lock(); defer { stateLock.unlock() }; yield &_resolvingSymlinksCalls }
    }

    private var _isSameItemCalls: [(first: URL, second: URL)] = []
    var isSameItemCalls: [(first: URL, second: URL)] {
        _read { stateLock.lock(); defer { stateLock.unlock() }; yield _isSameItemCalls }
        _modify { stateLock.lock(); defer { stateLock.unlock() }; yield &_isSameItemCalls }
    }

    private var _readDataCalls: [URL] = []
    var readDataCalls: [URL] {
        _read { stateLock.lock(); defer { stateLock.unlock() }; yield _readDataCalls }
        _modify { stateLock.lock(); defer { stateLock.unlock() }; yield &_readDataCalls }
    }

    private var _allocatedSizeCalls: [(url: URL, limit: Int)] = []
    var allocatedSizeCalls: [(url: URL, limit: Int)] {
        _read { stateLock.lock(); defer { stateLock.unlock() }; yield _allocatedSizeCalls }
        _modify { stateLock.lock(); defer { stateLock.unlock() }; yield &_allocatedSizeCalls }
    }

    /// URLs asked about by `itemKind(at:)`, so a test can prove a guarded item got one look and no more.
    private var _itemKindCalls: [URL] = []
    var itemKindCalls: [URL] {
        _read { stateLock.lock(); defer { stateLock.unlock() }; yield _itemKindCalls }
        _modify { stateLock.lock(); defer { stateLock.unlock() }; yield &_itemKindCalls }
    }

    // MARK: - FileSystemProtocol Implementation

    var homeDirectoryForCurrentUser: URL {
        mockHomeDirectory
    }

    func displayName(atPath path: String) -> String {
        (path as NSString).lastPathComponent
    }

    func urls(for directory: FileManager.SearchPathDirectory, in domainMask: FileManager.SearchPathDomainMask) -> [URL] {
        urlsCalls.append((directory: directory, domainMask: domainMask))
        return mockURLs
    }

    func fileExists(atPath path: String) -> Bool {
        fileExistsAtPathCalls.append(path)
        return existingFiles[path] ?? false
    }

    func fileExists(atPath path: String, isDirectory: UnsafeMutablePointer<ObjCBool>?) -> Bool {
        let exists = existingFiles[path] ?? false
        let isDir = directoryFlags[path] ?? false
        fileExistsWithDirectoryCalls.append((path: path, isDirectory: isDir))
        isDirectory?.pointee = ObjCBool(isDir)
        return exists
    }

    func contentsOfDirectory(at url: URL, includingPropertiesForKeys _: [URLResourceKey]?, options _: FileManager.DirectoryEnumerationOptions, limit: Int) throws -> [URL] {
        contentsOfDirectoryCalls.append(url)
        if let error = contentsOfDirectoryError {
            throw error
        }
        return Array((directoryContents[url] ?? []).prefix(limit))
    }

    func isApplicationSearchFolder(at url: URL) -> Bool {
        directoryFlags[url.path] == true && url.pathExtension.isEmpty
    }

    func isApplicationBundle(at url: URL) -> Bool {
        // The fixture directory flag stands in for the native bundle structure check.
        existingFiles[url.path] == true && directoryFlags[url.path] == true
    }

    func createDirectory(at url: URL, withIntermediateDirectories createIntermediates: Bool, attributes _: [FileAttributeKey: Any]?) throws {
        createDirectoryCalls.append((url: url, createIntermediates: createIntermediates))
        if let error = createDirectoryError {
            throw error
        }
        // Mark directory as existing
        existingFiles[url.path] = true
        directoryFlags[url.path] = true
    }

    func contents(atPath path: String) -> Data? {
        contentsAtPathCalls.append(path)
        return fileContents[path]
    }

    func createFile(atPath path: String, contents data: Data?, attributes _: [FileAttributeKey: Any]?) -> Bool {
        createFileCalls.append((path: path, data: data))
        // Store the data for later retrieval
        if let data {
            fileContents[path] = data
        }
        existingFiles[path] = true
        directoryFlags[path] = false
        return true
    }

    func write(_ data: Data, to url: URL, options _: Data.WritingOptions) throws {
        // Keep tracking consistent with createFile, since production code may switch to Data.write.
        createFileCalls.append((path: url.path, data: data))
        fileContents[url.path] = data
        existingFiles[url.path] = true
        directoryFlags[url.path] = false
    }

    func readPrivateFile(at url: URL, maximumBytes: Int) throws -> Data? {
        guard let data = contents(atPath: url.path) else { return nil }
        guard data.count <= maximumBytes else { throw CocoaError(.fileReadTooLarge) }
        return data
    }

    func writePrivateFile(_ data: Data, to url: URL) throws {
        try write(data, to: url, options: [.atomic])
    }

    func removePrivateFile(at url: URL) throws {
        fileContents[url.path] = nil
        existingFiles[url.path] = nil
        directoryFlags[url.path] = nil
    }

    func itemKind(at url: URL) throws -> FileItemKind {
        try withStateLock {
            _itemKindCalls.append(url)
            if let error = _itemKindError {
                throw error
            }
            return _itemKinds[url.path] ?? .missing
        }
    }

    func copyItem(at source: URL, to destination: URL) throws {
        try withStateLock {
            _copyItemCalls.append((source: source, destination: destination))
            if let error = _copyItemError {
                throw error
            }
            placeItem(from: source.path, to: destination.path)
        }
    }

    func moveItem(at source: URL, to destination: URL) throws {
        try withStateLock {
            _moveItemCalls.append((source: source, destination: destination))
            if let error = _moveItemError {
                throw error
            }
            placeItem(from: source.path, to: destination.path)
            _existingFiles[source.path] = nil
            _directoryFlags[source.path] = nil
            _itemKinds[source.path] = nil
        }
    }

    func removeItem(at url: URL) throws {
        try withStateLock {
            _removeItemCalls.append(url)
            if let error = _removeItemError {
                throw error
            }
            _existingFiles[url.path] = nil
            _directoryFlags[url.path] = nil
            _itemKinds[url.path] = nil
        }
    }

    func trashItem(at url: URL) throws -> URL? {
        let outcome: Result<URL?, Error>
        let hook: (@Sendable (URL) -> Void)?
        stateLock.lock()
        _trashItemCalls.append(url)
        hook = _onTrashItem
        if let result = _trashItemResults[url.path] {
            outcome = result
            if case .success = result {
                clearItem(at: url.path)
            }
        } else {
            clearItem(at: url.path)
            outcome = .success(_defaultTrashURL)
        }
        stateLock.unlock()
        hook?(url)
        return try outcome.get()
    }

    func isWritableDirectory(at url: URL) -> Bool {
        withStateLock {
            _isWritableDirectoryCalls.append(url)
            return _writableDirectories.contains(url.path)
        }
    }

    func isSymbolicLink(at url: URL) -> Bool {
        withStateLock {
            _isSymbolicLinkCalls.append(url)
            return _symbolicLinks.contains(url.path)
        }
    }

    func resolvingSymlinks(_ url: URL) -> URL {
        withStateLock {
            _resolvingSymlinksCalls.append(url)
            // Like a real file system, a link in the middle of a path redirects everything below it.
            let parts = url.pathComponents
            for count in stride(from: parts.count, through: 1, by: -1) {
                let prefix = NSString.path(withComponents: Array(parts.prefix(count)))
                guard let target = _resolvedPaths[prefix] else { continue }
                return parts.dropFirst(count).reduce(target) { $0.appendingPathComponent($1) }
            }
            return url
        }
    }

    func isSameItem(_ first: URL, as second: URL) -> Bool {
        withStateLock {
            _isSameItemCalls.append((first: first, second: second))
            guard let firstID = _fileResourceIdentifiers[first.path],
                  let secondID = _fileResourceIdentifiers[second.path]
            else { return false }
            return firstID == secondID
        }
    }

    /// Serves `fileContents`, so a test scripts an Info.plist with `addFile(at:contents:)`; a file over the bound reads as nil.
    func readData(at url: URL, maxBytes: Int) -> Data? {
        withStateLock {
            _readDataCalls.append(url)
            guard let data = _fileContents[url.path], data.count <= maxBytes else { return nil }
            return data
        }
    }

    func allocatedSize(at url: URL, limit: Int) -> Int64? {
        withStateLock {
            _allocatedSizeCalls.append((url: url, limit: limit))
            return _allocatedSizes[url.path]
        }
    }

    /// Forgets an item that left its place; caller must hold `stateLock`.
    private func clearItem(at path: String) {
        _existingFiles[path] = nil
        _directoryFlags[path] = nil
        _itemKinds[path] = nil
    }

    /// Mirrors the source flags onto the destination; caller must hold `stateLock`.
    private func placeItem(from source: String, to destination: String) {
        _existingFiles[destination] = true
        _directoryFlags[destination] = _directoryFlags[source] ?? false
        _itemKinds[destination] = _itemKinds[source]
    }

    // MARK: - Helper Methods

    /// Clears all recorded invocations
    func resetInvocations() {
        fileExistsAtPathCalls = []
        fileExistsWithDirectoryCalls = []
        contentsOfDirectoryCalls = []
        createDirectoryCalls = []
        contentsAtPathCalls = []
        createFileCalls = []
        urlsCalls = []
        trashItemCalls = []
        isWritableDirectoryCalls = []
        isSymbolicLinkCalls = []
        resolvingSymlinksCalls = []
        isSameItemCalls = []
        allocatedSizeCalls = []
        readDataCalls = []
    }

    /// Adds a file to the mock file system
    func addFile(at path: String, contents: Data? = nil, isDirectory: Bool = false) {
        existingFiles[path] = true
        directoryFlags[path] = isDirectory
        if let contents {
            fileContents[path] = contents
        }
    }

    /// Adds a directory with contents to the mock file system
    func addDirectory(at url: URL, contents: [URL]) {
        existingFiles[url.path] = true
        directoryFlags[url.path] = true
        directoryContents[url] = contents
    }
}
