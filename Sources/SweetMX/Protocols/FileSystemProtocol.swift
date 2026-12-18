// Boundary protocol and URL safety helpers for filesystem access across indexing, storage, and uninstall.

import Foundation

/// What sits at a path, as seen without following links.
public nonisolated enum FileItemKind: Equatable, Sendable {
    case missing
    case directory
    case symbolicLink
    /// Any non-directory, non-symlink entry (regular file, FIFO, socket), never copied as a data folder.
    case other
}

/// Abstracts `FileManager` so indexing, migration, clipboard archives, and uninstall can run
/// deterministically in tests without touching real disk state.
///
/// Nonisolated and Sendable because indexing and clipboard persistence call it
/// from background queues; conformers must be safe to share across threads.
public nonisolated protocol FileSystemProtocol: Sendable {
    /// Per-user root allowing tests to redirect Application Support and uninstall scans to temp dirs.
    var homeDirectoryForCurrentUser: URL { get }

    /// Match the localized name that a person sees in Finder.
    func displayName(atPath path: String) -> String

    /// Resolves standard macOS folders through the seam so migration and stores stay sandboxable in tests.
    func urls(for directory: FileManager.SearchPathDirectory, in domainMask: FileManager.SearchPathDomainMask) -> [URL]

    /// Probes existence without exposing real disk paths to models and uninstall flows.
    func fileExists(atPath path: String) -> Bool

    /// Distinguishes files from directories while staying isolated from the host filesystem in tests.
    func fileExists(atPath path: String, isDirectory: UnsafeMutablePointer<ObjCBool>?) -> Bool

    /// Return a bounded shallow listing so a large folder cannot exhaust the indexer.
    func contentsOfDirectory(at url: URL, includingPropertiesForKeys keys: [URLResourceKey]?, options mask: FileManager.DirectoryEnumerationOptions, limit: Int) throws -> [URL]

    /// Avoid traversing packages and links that can leave the application's search roots.
    func isApplicationSearchFolder(at url: URL) -> Bool

    /// Exclude directories that have an app extension but lack a launchable bundle structure.
    func isApplicationBundle(at url: URL) -> Bool

    /// Creates storage directories with explicit POSIX attributes (such as owner-only `0700` folders).
    func createDirectory(at url: URL, withIntermediateDirectories createIntermediates: Bool, attributes: [FileAttributeKey: Any]?) throws

    /// Reads file bytes through the seam so stores can be tested without real files.
    func contents(atPath path: String) -> Data?

    /// Creates a file with explicit POSIX attributes when callers need owner-only permissions up front.
    func createFile(atPath path: String, contents data: Data?, attributes attr: [FileAttributeKey: Any]?) -> Bool

    /// Persists bytes with caller-selected `Data.WritingOptions` (such as `.atomic` replacement).
    func write(_ data: Data, to url: URL, options: Data.WritingOptions) throws

    /// Keep clipboard archives owner-only and refuse to read past the migration bound.
    func readPrivateFile(at url: URL, maximumBytes: Int) throws -> Data?

    /// Replace a clipboard archive without exposing its temporary file or following links.
    func writePrivateFile(_ data: Data, to url: URL) throws

    /// Delete a clipboard file inside the owner-only folder; a file that is already gone is not an error.
    func removePrivateFile(at url: URL) throws

    /// Classify an item without following links, so a symlink cannot pull data from outside the
    /// legacy location. Only a missing item maps to `.missing`; any other read error is thrown so
    /// a transient failure is never mistaken for "nothing to migrate".
    func itemKind(at url: URL) throws -> FileItemKind

    /// Duplicate the legacy data so the source stays untouched.
    func copyItem(at source: URL, to destination: URL) throws

    /// Publish a finished copy under its final name in one step.
    func moveItem(at source: URL, to destination: URL) throws

    /// Discard a partial copy; an item that is already gone is not an error.
    func removeItem(at url: URL) throws

    /// The only removal path for app uninstall: the item goes to the Trash, so a person can put it
    /// back. Returns where it landed, or nil when the system does not say.
    func trashItem(at url: URL) throws -> URL?

    /// Decide up front whether a plain Trash move can work, so the flow can pick the Finder route
    /// (which may ask for a password) before it tries and fails.
    func isWritableDirectory(at url: URL) -> Bool

    /// Refuse to act on a link, because a link can point the removal at something else.
    func isSymbolicLink(at url: URL) -> Bool

    /// Compare locations by what they really are, not by the path text a caller built.
    func resolvingSymlinks(_ url: URL) -> URL

    /// Distinguish two distinct bundles from two spellings of the same on-disk item (such as an APFS
    /// firmlink or volume prefix that symlink resolution does not fold). Returns false whenever either
    /// item is missing or unreadable, so callers fail closed.
    func isSameItem(_ first: URL, as second: URL) -> Bool

    /// Read a small metadata file (an app's Info.plist) without trusting its size or any link:
    /// nil when it is missing, not a regular file, a link, unreadable, or larger than `maxBytes`.
    func readData(at url: URL, maxBytes: Int) -> Data?

    /// Show how much disk an item uses without scanning a huge tree. `limit` is the most directory
    /// entries to visit; the result is nil past it or when something is unreadable.
    func allocatedSize(at url: URL, limit: Int) -> Int64?
}

/// Extension to provide default implementations and path-safety helpers shared across system and domain seams.
public nonisolated extension FileSystemProtocol {
    func createDirectory(at url: URL, withIntermediateDirectories createIntermediates: Bool) throws {
        try createDirectory(at: url, withIntermediateDirectories: createIntermediates, attributes: nil)
    }

    func write(_ data: Data, to url: URL, options: Data.WritingOptions = []) throws {
        try data.write(to: url, options: options)
    }

    /// Walks `url` incrementally from `startingAtComponentCount` down to the leaf, reporting true if
    /// any component is a symbolic link. Non-local URLs and paths shallower than the requested floor
    /// return false without probing disk. Builds each component with `isDirectory: false` so Foundation
    /// never issues extra `stat` calls or appends trailing slashes. When `allowingSealedRootLinks` is
    /// true, the three sealed macOS root-volume links (`/var`, `/tmp`, `/etc`) are skipped strictly as
    /// ancestors (never as a target), matching Foundation's canonicalization while refusing all links
    /// beneath them.
    func hasSymbolicLinkComponent(
        at url: URL,
        startingAtComponentCount startCount: Int? = nil,
        allowingSealedRootLinks: Bool = false
    ) -> Bool {
        guard url.isLocalAbsoluteFileURL else { return false }
        let parts = url.pathComponents
        let firstCount = max(
            startCount ?? FileSystemPathConstants.firstNonRootComponentCount,
            FileSystemPathConstants.firstNonRootComponentCount
        )
        guard parts.count >= firstCount else { return false }

        var current = URL(fileURLWithPath: FileSystemPathConstants.rootPath, isDirectory: true)
        for index in 1 ..< parts.count {
            current = current.appendingPathComponent(parts[index], isDirectory: false)
            let count = index + 1
            guard count >= firstCount else { continue }
            if allowingSealedRootLinks,
               count == FileSystemPathConstants.firstNonRootComponentCount,
               count < parts.count,
               FileSystemPathConstants.sealedSystemRootLinks.contains(current.path.lowercased())
            {
                continue
            }
            if isSymbolicLink(at: current) {
                return true
            }
        }
        return false
    }

    /// True when `url` is a standardized local file URL and resolving symbolic links keeps it at the
    /// same path (allowing APFS case and canonical Unicode normalization while failing closed on
    /// non-local URLs or redirection elsewhere).
    func resolvesInPlace(_ url: URL) -> Bool {
        guard url.isStandardizedLocalFileURL else { return false }
        let resolvedPath = resolvingSymlinks(url).standardizedFileURL.path
        return resolvedPath.compare(url.path, options: [.caseInsensitive]) == .orderedSame
    }
}

private nonisolated enum FileSystemPathConstants {
    static let rootPath = "/"
    static let localHostName = "localhost"
    /// `pathComponents` starts with `"/"` at index 0, so count 2 is the first folder under `/`.
    static let firstNonRootComponentCount = 2
    /// Sealed root-volume links (`/var`, `/tmp`, `/etc`) preserved by Foundation's `standardizedFileURL`.
    static let sealedSystemRootLinks: Set<String> = ["/var", "/tmp", "/etc"]
}

/// Shared URL boundary checks so domain and system layers validate local file URLs identically.
public nonisolated extension URL {
    /// True only for an absolute `file://` URL pointing at the local host (empty host or `localhost`).
    var isLocalAbsoluteFileURL: Bool {
        guard isFileURL, path.hasPrefix(FileSystemPathConstants.rootPath) else { return false }
        guard let host = host(percentEncoded: false), !host.isEmpty else { return true }
        return host.lowercased() == FileSystemPathConstants.localHostName
    }

    /// True only for a standardized local absolute `file://` URL with no `..`, `.`, or `//` segments.
    var isStandardizedLocalFileURL: Bool {
        isLocalAbsoluteFileURL && path == standardizedFileURL.path
    }
}
