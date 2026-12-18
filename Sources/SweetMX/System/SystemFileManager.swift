// Hardened `FileManager` adapter adding symlink, hard-link, size-bound, and dirfd-pinned file safety.

import Foundation

/// Default `FileSystemProtocol` backed by `FileManager`, with POSIX `openat`/descriptor checks for
/// private clipboard files and bounded symlink-safe reads.
///
/// Nonisolated because the indexer and clipboard persistence call it off the main thread.
/// `@unchecked Sendable` is safe because every property is an immutable `let`, and Apple documents
/// the shared FileManager's operations as thread-safe.
public final nonisolated class SystemFileManager: FileSystemProtocol, @unchecked Sendable {
    private let fileManager: FileManager
    private let applicationPackageTypeKey = "CFBundlePackageType"
    private let applicationPackageType = "APPL"
    /// Prefetched during directory traversal to avoid extra per-entry `stat` calls.
    private let searchFolderKeys: Set<URLResourceKey> = [.isDirectoryKey, .isPackageKey, .isSymbolicLinkKey]
    /// Prefetched during size walks to keep allocated-byte queries bounded to one pass.
    private let sizeKeys: [URLResourceKey] = [.totalFileAllocatedSizeKey, .fileAllocatedSizeKey]

    public init(fileManager: FileManager = .default) {
        self.fileManager = fileManager
    }

    public var homeDirectoryForCurrentUser: URL {
        fileManager.homeDirectoryForCurrentUser
    }

    public func displayName(atPath path: String) -> String {
        fileManager.displayName(atPath: path)
    }

    public func urls(for directory: FileManager.SearchPathDirectory, in domainMask: FileManager.SearchPathDomainMask) -> [URL] {
        fileManager.urls(for: directory, in: domainMask)
    }

    public func fileExists(atPath path: String) -> Bool {
        fileManager.fileExists(atPath: path)
    }

    public func fileExists(atPath path: String, isDirectory: UnsafeMutablePointer<ObjCBool>?) -> Bool {
        fileManager.fileExists(atPath: path, isDirectory: isDirectory)
    }

    public func contentsOfDirectory(at url: URL, includingPropertiesForKeys keys: [URLResourceKey]?, options mask: FileManager.DirectoryEnumerationOptions, limit: Int) throws -> [URL] {
        var failure: Error?
        // Stop on the first enumerator error so callers never mistake a partial listing for complete.
        let enumerator = fileManager.enumerator(at: url, includingPropertiesForKeys: keys, options: mask.union(.skipsSubdirectoryDescendants)) { _, error in
            failure = error
            return false
        }
        var entries: [URL] = []
        while entries.count < limit, let entry = enumerator?.nextObject() as? URL {
            entries.append(entry)
        }
        if let failure {
            throw failure
        }
        return entries
    }

    public func isApplicationSearchFolder(at url: URL) -> Bool {
        guard let values = try? url.resourceValues(forKeys: searchFolderKeys) else { return false }
        return values.isDirectory == true && values.isPackage == false && values.isSymbolicLink == false
    }

    public func isApplicationBundle(at url: URL) -> Bool {
        guard let bundle = Bundle(url: url),
              bundle.infoDictionary?[applicationPackageTypeKey] as? String == applicationPackageType,
              let executable = bundle.executableURL?.resolvingSymlinksInPath(),
              let values = try? executable.resourceValues(forKeys: [.isRegularFileKey]),
              values.isRegularFile == true, fileManager.isExecutableFile(atPath: executable.path) else { return false }

        // Bundle metadata must not redirect the executable to an unrelated file.
        var relationship = FileManager.URLRelationship.other
        try? fileManager.getRelationship(&relationship, ofDirectoryAt: url.resolvingSymlinksInPath(), toItemAt: executable)
        return relationship == .contains
    }

    public func createDirectory(at url: URL, withIntermediateDirectories createIntermediates: Bool, attributes: [FileAttributeKey: Any]?) throws {
        try fileManager.createDirectory(at: url, withIntermediateDirectories: createIntermediates, attributes: attributes)
    }

    public func contents(atPath path: String) -> Data? {
        fileManager.contents(atPath: path)
    }

    public func createFile(atPath path: String, contents data: Data?, attributes attr: [FileAttributeKey: Any]?) -> Bool {
        fileManager.createFile(atPath: path, contents: data, attributes: attr)
    }

    public func write(_ data: Data, to url: URL, options: Data.WritingOptions) throws {
        try data.write(to: url, options: options)
    }

    public func trashItem(at url: URL) throws -> URL? {
        var resulting: NSURL?
        try fileManager.trashItem(at: url, resultingItemURL: &resulting)
        return resulting as URL?
    }

    public func isWritableDirectory(at url: URL) -> Bool {
        var isDirectory: ObjCBool = false
        return fileManager.fileExists(atPath: url.path, isDirectory: &isDirectory)
            && isDirectory.boolValue && fileManager.isWritableFile(atPath: url.path)
    }

    public func isSymbolicLink(at url: URL) -> Bool {
        guard url.isLocalAbsoluteFileURL else { return false }
        // Fresh non-directory URL avoids cached resource values and trailing slashes that follow links.
        let fresh = URL(fileURLWithPath: url.path, isDirectory: false)
        return (try? fresh.resourceValues(forKeys: [.isSymbolicLinkKey]))?.isSymbolicLink == true
    }

    public func resolvingSymlinks(_ url: URL) -> URL {
        url.resolvingSymlinksInPath()
    }

    public func isSameItem(_ first: URL, as second: URL) -> Bool {
        // Non-local, empty or relative URLs fail closed so an unexpected URL can never alias a path on disk.
        guard first.isLocalAbsoluteFileURL, second.isLocalAbsoluteFileURL else { return false }
        // Fresh URLs avoid cached resource values so a moved or replaced item is never misidentified.
        let firstURL = URL(fileURLWithPath: first.path)
        let secondURL = URL(fileURLWithPath: second.path)
        guard let firstID = try? firstURL.resourceValues(forKeys: [.fileResourceIdentifierKey]).fileResourceIdentifier,
              let secondID = try? secondURL.resourceValues(forKeys: [.fileResourceIdentifierKey]).fileResourceIdentifier
        else { return false }
        return firstID.isEqual(secondID)
    }

    public func readData(at url: URL, maxBytes: Int) -> Data? {
        guard maxBytes > 0, maxBytes < Int.max else { return nil }
        // O_NOFOLLOW refuses a link leaf; O_NONBLOCK avoids hanging on a FIFO; O_CLOEXEC avoids fd leaks.
        let descriptor = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { return nil }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
              (0 ... Int64(maxBytes)).contains(info.st_size) else { return nil }
        let expectedSize = Int(info.st_size)
        // Reading one extra byte detects concurrent growth or truncation against the fstat snapshot.
        guard let data = try? file.read(upToCount: expectedSize + 1), data.count == expectedSize else { return nil }
        return data
    }

    public func allocatedSize(at url: URL, limit: Int) -> Int64? {
        // The enumerator yields nothing for a single file (a settings file is one), so its size would be
        // unknown. A file or a link is its own whole size, and a link is never followed.
        guard let kind = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]) else { return nil }
        if kind.isSymbolicLink == true || kind.isDirectory != true {
            return allocatedBytes(of: url)
        }
        var failed = false
        // The enumerator does not follow links, so a link inside the app counts as itself only.
        guard let enumerator = fileManager.enumerator(at: url, includingPropertiesForKeys: sizeKeys, options: [], errorHandler: { _, _ in
            failed = true
            return false
        }), var total = allocatedBytes(of: url) else { return nil }
        var visited = 0
        while let entry = enumerator.nextObject() as? URL {
            visited += 1
            // A size that cannot be read would make the total look smaller than it is.
            guard visited <= limit, let bytes = allocatedBytes(of: entry) else { return nil }
            total += bytes
        }
        return failed ? nil : total
    }

    private func allocatedBytes(of url: URL) -> Int64? {
        guard let values = try? url.resourceValues(forKeys: Set(sizeKeys)) else { return nil }
        // A directory reports no size of its own; only a failed read means "unreadable".
        return Int64(values.totalFileAllocatedSize ?? values.fileAllocatedSize ?? 0)
    }
}

/// Security and integrity failures raised by dirfd-pinned private clipboard file operations.
private enum PrivateFileError: Error {
    case unsafeOwnerOrType
    case exceedsReadLimit
    case changedDuringRead
}

public extension SystemFileManager {
    private static let ownerFileMode: mode_t = 0o600
    private static let ownerDirectoryMode: mode_t = 0o700
    /// Includes setuid, setgid, and sticky bits so `fchmod` strips special mode bits alongside rwx.
    private static let permissionMask: mode_t = 0o7777

    func itemKind(at url: URL) throws -> FileItemKind {
        let attributes: [FileAttributeKey: Any]
        do {
            // attributesOfItem does not follow links, so a symlink reports .typeSymbolicLink.
            attributes = try fileManager.attributesOfItem(atPath: url.path)
        } catch CocoaError.fileNoSuchFile, CocoaError.fileReadNoSuchFile {
            return .missing
        }
        switch attributes[.type] as? FileAttributeType {
        case .typeDirectory: return .directory
        case .typeSymbolicLink: return .symbolicLink
        default: return .other
        }
    }

    func copyItem(at source: URL, to destination: URL) throws {
        try fileManager.copyItem(at: source, to: destination)
    }

    func moveItem(at source: URL, to destination: URL) throws {
        try fileManager.moveItem(at: source, to: destination)
    }

    func removeItem(at url: URL) throws {
        do {
            try fileManager.removeItem(at: url)
        } catch CocoaError.fileNoSuchFile {
            // Cleanup of a path that is already gone has the wanted result.
        }
    }

    func readPrivateFile(at url: URL, maximumBytes: Int) throws -> Data? {
        guard maximumBytes > 0, maximumBytes < Int.max else { throw PrivateFileError.exceedsReadLimit }
        let directory = try openPrivateDirectory(for: url)
        defer { close(directory) }

        // Reject symlinks and avoid waiting on a non-regular file before validation.
        let descriptor = openat(directory, url.lastPathComponent, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else {
            if errno == ENOENT {
                return nil
            }
            throw posixFailure()
        }

        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        let info = try protect(descriptor, type: mode_t(S_IFREG), permissions: Self.ownerFileMode)
        guard (0 ... Int64(maximumBytes)).contains(info.st_size) else { throw PrivateFileError.exceedsReadLimit }
        let expectedSize = Int(info.st_size)
        let data = try file.read(upToCount: expectedSize + 1) ?? Data()
        guard data.count == expectedSize else { throw PrivateFileError.changedDuringRead }
        return data
    }

    func writePrivateFile(_ data: Data, to url: URL) throws {
        let directory = try openPrivateDirectory(for: url)
        defer { close(directory) }

        // A same-directory replacement keeps the old archive intact until the new file is complete.
        // `O_EXCL` prevents clobbering an existing name and `defer unlinkat` cleans up only on failure
        // (after `renameat` succeeds, the temp name is gone and unlinkat safely yields ENOENT).
        let temporaryName = UUID().uuidString
        let descriptor = openat(directory, temporaryName, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, Self.ownerFileMode)
        guard descriptor >= 0 else { throw posixFailure() }
        defer { unlinkat(directory, temporaryName, 0) }

        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        _ = try protect(descriptor, type: mode_t(S_IFREG), permissions: Self.ownerFileMode)
        try file.write(contentsOf: data)
        // Flush file data before swapping so a crash cannot expose an empty or partial replacement.
        try file.synchronize()
        try file.close()
        guard renameat(directory, temporaryName, directory, url.lastPathComponent) == 0 else { throw posixFailure() }
    }

    /// Deletes a private clipboard file (such as an evicted or cleared clip's image file); missing files succeed.
    func removePrivateFile(at url: URL) throws {
        // Unlink relative to the verified folder, so a swapped parent path cannot redirect the delete.
        let directory = try openPrivateDirectory(for: url)
        defer { close(directory) }
        guard unlinkat(directory, url.lastPathComponent, 0) == 0 || errno == ENOENT else { throw posixFailure() }
    }

    /// Opens and verifies the parent directory once so `*at` calls cannot follow a swapped directory path.
    private func openPrivateDirectory(for url: URL) throws -> Int32 {
        let directory = open(url.deletingLastPathComponent().path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard directory >= 0 else { throw posixFailure() }
        do {
            _ = try protect(directory, type: mode_t(S_IFDIR), permissions: Self.ownerDirectoryMode)
            return directory
        } catch {
            close(directory)
            throw error
        }
    }

    /// Verifies effective-UID ownership, entry type, and single-link status on regular files (blocking
    /// hard-link aliases), then clamps mode bits to owner-only permissions.
    private func protect(_ descriptor: Int32, type: mode_t, permissions: mode_t) throws -> stat {
        var info = stat()
        guard fstat(descriptor, &info) == 0 else { throw posixFailure() }
        guard info.st_uid == geteuid(), info.st_mode & mode_t(S_IFMT) == type,
              type != mode_t(S_IFREG) || info.st_nlink == 1
        else {
            throw PrivateFileError.unsafeOwnerOrType
        }
        if info.st_mode & Self.permissionMask != permissions, fchmod(descriptor, permissions) != 0 {
            throw posixFailure()
        }
        return info
    }

    private func posixFailure() -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
}
