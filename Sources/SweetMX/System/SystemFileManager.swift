// Hardened `FileManager` adapter adding symlink, hard-link, size-bound, and dirfd-pinned file safety.

import Foundation

/// Default `FileSystemProtocol` backed by `FileManager`, with POSIX `openat`/descriptor checks for
/// private clipboard files and bounded symlink-safe reads.
///
/// Nonisolated because the indexer and clipboard persistence call it off the main thread.
/// `@unchecked Sendable` is safe because every property is an immutable `let`, and Apple documents
/// the shared FileManager's operations as thread-safe.
public final nonisolated class SystemFileManager: FileSystemProtocol, @unchecked Sendable {
    /// Discovery admission policy kept separate from decoded metadata so uninstall resolution stays independent.
    private enum BundlePolicy {
        static let applicationPackageType = "APPL"
        static let systemXPCPackageType = "XPC!"
        /// Case-folded prefix matching APFS conventions for SIP-sealed user-facing Apple apps (`Passwords.app`).
        static let sealedSystemApplicationsPrefix = "/system/applications/"
    }

    private static let directoryOpenFlags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
    /// `O_NOFOLLOW` refuses a link leaf; `O_NONBLOCK` avoids hanging on a FIFO; `O_CLOEXEC` avoids fd leaks.
    private static let regularFileOpenFlags = O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC

    private let fileManager: FileManager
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

    /// Validates `.app` bundles directly from disk without `Bundle(url:)`, because CoreFoundation
    /// caches `NSBundle.infoDictionary` globally for the process lifetime and permanently rejects
    /// bundles scanned mid-copy before `Info.plist` finishes writing.
    public func isApplicationBundle(at url: URL) -> Bool {
        guard url.isLocalAbsoluteFileURL else { return false }
        let bundleRoot = url.resolvingSymlinksInPath().standardizedFileURL
        guard let layout = resolveBundleLayout(in: bundleRoot),
              isAllowedApplication(layout.info, bundleRootPath: bundleRoot.path),
              let executableName = layout.info.resolvedExecutableName(defaultStem: layout.defaultStem)
        else {
            return false
        }

        // Bundle metadata must not redirect the executable outside the bundle (e.g., symlinked CLI tools).
        let executable = layout.executableDirectory
            .appendingPathComponent(executableName, isDirectory: false)
            .resolvingSymlinksInPath()
            .standardizedFileURL
        guard let values = try? executable.resourceValues(forKeys: [.isRegularFileKey]),
              values.isRegularFile == true,
              fileManager.isExecutableFile(atPath: executable.path)
        else {
            return false
        }
        return contains(bundleRoot, item: executable)
    }

    private func isAllowedApplication(_ info: BundleInfo, bundleRootPath: String) -> Bool {
        if info.packageType == BundlePolicy.applicationPackageType {
            return true
        }
        return info.packageType == BundlePolicy.systemXPCPackageType
            && bundleRootPath.lowercased().hasPrefix(BundlePolicy.sealedSystemApplicationsPrefix)
            && !info.isBackgroundOrUIElement
    }

    /// Probes standard macOS, iOS-on-Mac (`WrappedBundle`), and flat `.app` layouts directly via
    /// dirfd-pinned `O_NOFOLLOW` descriptor walks from `bundleRoot` so intermediate components cannot
    /// be swapped to symlinks mid-check and no in-process `NSBundle` cache is populated.
    private func resolveBundleLayout(in bundleRoot: URL) -> (info: BundleInfo, executableDirectory: URL, defaultStem: String)? {
        let bundleRootDescriptor = open(bundleRoot.path, Self.directoryOpenFlags)
        guard bundleRootDescriptor >= 0 else { return nil }
        defer { close(bundleRootDescriptor) }

        if let info = readBundleInfo(relativeTo: bundleRootDescriptor, subdirectories: [BundleLayout.contentsDirectory]) {
            let contentsURL = bundleRoot.appendingPathComponent(BundleLayout.contentsDirectory, isDirectory: true)
            return (
                info,
                contentsURL.appendingPathComponent(BundleLayout.macOSDirectory, isDirectory: true),
                bundleRoot.deletingPathExtension().lastPathComponent
            )
        }

        let wrappedLinkURL = bundleRoot.appendingPathComponent(BundleLayout.wrappedBundleLink, isDirectory: false)
        if fileManager.fileExists(atPath: wrappedLinkURL.path) {
            let wrappedTarget = wrappedLinkURL.resolvingSymlinksInPath().standardizedFileURL
            if contains(bundleRoot, item: wrappedTarget) {
                let relativeDirectories = Array(wrappedTarget.pathComponents.dropFirst(bundleRoot.pathComponents.count))
                if !relativeDirectories.isEmpty,
                   let info = readBundleInfo(relativeTo: bundleRootDescriptor, subdirectories: relativeDirectories)
                {
                    return (info, wrappedTarget, wrappedTarget.deletingPathExtension().lastPathComponent)
                }
            }
        }

        if let info = readBundleInfo(relativeTo: bundleRootDescriptor, subdirectories: []) {
            return (info, bundleRoot, bundleRoot.deletingPathExtension().lastPathComponent)
        }
        return nil
    }

    /// Reads and decodes `Info.plist` pinned component-by-component below `bundleRootDescriptor` so
    /// intermediate folders (`Contents`, `Wrapper`, inner `.app`) cannot traverse outside the bundle.
    private func readBundleInfo(relativeTo bundleRootDescriptor: Int32, subdirectories: [String]) -> BundleInfo? {
        guard let data = readRegularFile(
            relativeTo: bundleRootDescriptor,
            subdirectories: subdirectories,
            fileName: BundleLayout.infoPlistFile,
            maxBytes: BundleLayout.infoPlistMaxBytes
        )
        else {
            return nil
        }
        return BundlePlist.decodeInfo(from: data)
    }

    /// Verifies `item` sits strictly inside `directory` after resolving symlinks so relative or link
    /// components cannot escape the bundle root.
    private func contains(_ directory: URL, item: URL) -> Bool {
        var relationship = FileManager.URLRelationship.other
        return (try? fileManager.getRelationship(&relationship, ofDirectoryAt: directory, toItemAt: item)) != nil
            && relationship == .contains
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
        guard Self.isValidByteLimit(maxBytes) else { return nil }
        let descriptor = open(url.path, Self.regularFileOpenFlags)
        guard descriptor >= 0 else { return nil }
        return readRegularFile(descriptor: descriptor, maxBytes: maxBytes)
    }

    /// Walks `subdirectories` from `baseDescriptor` using `O_DIRECTORY | O_NOFOLLOW` before opening
    /// `fileName`, keeping every directory hop pinned against symlink swaps.
    private func readRegularFile(
        relativeTo baseDescriptor: Int32,
        subdirectories: [String],
        fileName: String,
        maxBytes: Int
    ) -> Data? {
        guard Self.isValidByteLimit(maxBytes) else { return nil }
        var ownedDirectoryDescriptor: Int32?
        defer {
            if let ownedDirectoryDescriptor {
                close(ownedDirectoryDescriptor)
            }
        }

        var currentDescriptor = baseDescriptor
        for component in subdirectories {
            let nextDescriptor = openat(currentDescriptor, component, Self.directoryOpenFlags)
            guard nextDescriptor >= 0 else { return nil }
            if let previousDescriptor = ownedDirectoryDescriptor {
                close(previousDescriptor)
            }
            ownedDirectoryDescriptor = nextDescriptor
            currentDescriptor = nextDescriptor
        }

        let fileDescriptor = openat(currentDescriptor, fileName, Self.regularFileOpenFlags)
        guard fileDescriptor >= 0 else { return nil }
        return readRegularFile(descriptor: fileDescriptor, maxBytes: maxBytes)
    }

    private func readRegularFile(descriptor: Int32, maxBytes: Int) -> Data? {
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
              (0 ... Int64(maxBytes)).contains(info.st_size) else { return nil }
        let expectedSize = Int(info.st_size)
        // Reading one extra byte detects concurrent growth or truncation against the fstat snapshot.
        guard let data = try? file.read(upToCount: expectedSize + 1), data.count == expectedSize else { return nil }
        return data
    }

    private static func isValidByteLimit(_ maxBytes: Int) -> Bool {
        maxBytes > 0 && maxBytes < Int.max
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
