// On-disk private image storage and integrity-checked image payload handles for clipboard clips.
//
// Colocates `ClipboardImageStore` and `ClipboardImagePayload` so raw image bytes, SHA-256 tamper
// verification, and owner-only file operations live in one cohesive layer above `ClipboardLimits`.

import CryptoKit
import Foundation

/// Raised when an image clip's file no longer holds the bytes that were captured, so a decode or replay
/// never shows or pastes content the user did not copy.
nonisolated enum ClipboardImagePayloadError: Error {
    /// Stored file size or SHA-256 digest no longer matched the bytes recorded at capture time.
    case contentChanged(expectedBytes: Int, actualBytes: Int)
}

/// Keeps each image clip's bytes in its own private file, named by the clip id, so a history save
/// rewrites only small metadata and an unchanged image is never written twice. All access goes through
/// the private-file primitives, so these files keep the archive's owner-only, no-follow guarantees.
/// It is the single place that knows where image bytes live; `ClipboardImagePayload` reads them on
/// demand through `read(_:)` instead of keeping bytes resident in memory.
nonisolated struct ClipboardImageStore: Sendable {
    /// Folder next to the history archive. A separate folder keeps the sweep away from other app files.
    static let directoryName = "clipboard_images"
    /// Most entries one sweep inspects. History holds at most `ClipboardHistoryLimits.itemCount`
    /// images, so a larger listing means leftovers from crashes; the next launch removes the rest.
    private static let sweepListingLimit = 1024
    /// Owner-only, like the archive folder, so other local users cannot list or read clipped images.
    private static let directoryMode = 0o700

    private let directory: URL
    private let fileSystem: FileSystemProtocol

    /// Injected so tests isolate image files from Application Support.
    init(directory: URL, fileSystem: FileSystemProtocol) {
        self.directory = directory
        self.fileSystem = fileSystem
    }

    /// Writes are atomic replacements, so a crash leaves either no file or a complete one. The folder is
    /// created on the first image, so a text-only history never gets one.
    func write(_ bytes: Data, for id: UUID) throws {
        if !directoryExists {
            try fileSystem.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: Self.directoryMode])
        }
        try fileSystem.writePrivateFile(bytes, to: url(for: id))
    }

    /// Nil means the file or its folder is gone; the caller then drops that one clip. Reads use the
    /// capture size limit, because no larger image is ever stored and a bigger file was not written here.
    func read(_ id: UUID) throws -> Data? {
        guard directoryExists else { return nil }
        return try fileSystem.readPrivateFile(at: url(for: id), maximumBytes: ClipboardHistoryLimits.imageBytes)
    }

    /// Deletes the image file for `id`; a missing directory is a no-op matching `read` and `removeAll`.
    func remove(_ id: UUID) throws {
        guard directoryExists else { return }
        try fileSystem.removePrivateFile(at: url(for: id))
    }

    /// Removes files that no archived clip references: leftovers of a crash between an image write and
    /// the archive write, or of a clear that could not finish. Only names that are canonical clip ids are
    /// touched, so a file this store did not create is never deleted. One entry that cannot be removed
    /// does not stop the others, because a clear must delete as many clipped images as it can.
    func removeAll(except kept: Set<UUID>) throws {
        guard directoryExists else { return }
        let entries = try fileSystem.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil, options: [], limit: Self.sweepListingLimit)
        var firstFailure: Error?
        for entry in entries {
            let name = entry.lastPathComponent
            guard let id = UUID(uuidString: name), id.uuidString == name, !kept.contains(id) else { continue }
            do {
                try remove(id)
            } catch {
                firstFailure = firstFailure ?? error
            }
        }
        if let firstFailure {
            throw firstFailure
        }
    }

    /// A missing folder means no image was saved yet, or the folder was deleted while the app ran.
    /// Anything else at that path, a link included, still reaches the private-file checks, which reject it.
    var directoryExists: Bool {
        fileSystem.fileExists(atPath: directory.path)
    }

    /// The canonical upper-case UUID string is the only name form, so it cannot contain a path separator.
    private func url(for id: UUID) -> URL {
        directory.appendingPathComponent(id.uuidString, isDirectory: false)
    }
}

/// An image clip's bytes, kept out of memory once they are in their own file. History holds up to
/// `ClipboardHistoryLimits.payloadBudget` of images for the whole run, while only a decode or a replay needs the bytes, so
/// a clip keeps just its digest and size and reads the file on demand. A new capture holds its bytes in
/// memory only until the next save has written them to `ClipboardImageStore`.
nonisolated struct ClipboardImagePayload: Sendable {
    private enum Storage: Sendable {
        /// Captured, not yet written; also any clip read from an archive that still held images inline.
        case inMemory(Data)
        /// Written to `store` under the clip's id, so the bytes are read from there each time.
        case stored(ClipboardImageStore, UUID)
    }

    private let storage: Storage
    /// Size of the original bytes. Retention costs a clip by it, so an image file is never read to decide
    /// whether a clip stays.
    let byteCount: Int
    /// SHA-256 of the original bytes. The duplicate check compares it instead of megabytes of payload,
    /// and a read checks the file against it.
    private let digest: Data

    /// Holds freshly captured bytes in memory until persistence writes them, computing the digest once up front.
    init(bytes: Data) {
        storage = .inMemory(bytes)
        byteCount = bytes.count
        digest = Self.digest(of: bytes)
    }

    private init(storage: Storage, byteCount: Int, digest: Data) {
        self.storage = storage
        self.byteCount = byteCount
        self.digest = digest
    }

    /// Payload for bytes already in `store`. The caller has just read them, so the digest describes the
    /// file as it is now, and the bytes can be released.
    static func stored(bytes: Data, in store: ClipboardImageStore, id: UUID) -> Self {
        Self(storage: .stored(store, id), byteCount: bytes.count, digest: digest(of: bytes))
    }

    /// The same image after its bytes were written to `store`, so the in-memory copy can be released.
    func storedCopy(in store: ClipboardImageStore, id: UUID) -> Self {
        Self(storage: .stored(store, id), byteCount: byteCount, digest: digest)
    }

    /// True while only memory holds the bytes, so a save knows it must write them.
    var isInMemory: Bool {
        if case .inMemory = storage {
            return true
        }
        return false
    }

    /// Size plus digest identify the bytes; comparing the payloads themselves cost a full scan per copy.
    func hasSameBytes(as other: Self) -> Bool {
        byteCount == other.byteCount && digest == other.digest
    }

    /// The original bytes, read from the image file when they are no longer in memory. Nil means the file
    /// or its folder is gone. A file whose bytes differ from the capture throws, so a replay never pastes,
    /// and a preview never shows, an image the user did not copy.
    func bytes() throws -> Data? {
        switch storage {
        case let .inMemory(bytes):
            return bytes
        case let .stored(store, id):
            guard let bytes = try store.read(id) else { return nil }
            guard bytes.count == byteCount, Self.digest(of: bytes) == digest else {
                throw ClipboardImagePayloadError.contentChanged(expectedBytes: byteCount, actualBytes: bytes.count)
            }
            return bytes
        }
    }

    /// One log form for every image read failure, so replay and decode logs diagnose alike: the sizes of
    /// a changed file, or the domain and code of an I/O error. Never any image content.
    static func failureSummary(_ error: Error) -> String {
        if case let ClipboardImagePayloadError.contentChanged(expected, actual) = error {
            return "content changed, expected \(expected) bytes, found \(actual)"
        }
        let failure = error as NSError
        return "\(failure.domain) \(failure.code)"
    }

    /// SHA-256 keeps duplicate and tamper checks reliable without retaining raw image bytes in memory.
    private static func digest(of bytes: Data) -> Data {
        Data(SHA256.hash(data: bytes))
    }
}
