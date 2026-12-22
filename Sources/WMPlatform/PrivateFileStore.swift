// Shared hardened POSIX atomic file storage primitives for SweetMX private state files.
//
// Reused by `CrashRescueStore`, `SessionStore`, `AppSettingsStore`, `AppUsageStore`,
// `ScratchpadStore`, and `RecentApplicationsStore` so every private file under
// `~/Library/Application Support/SweetMX/` enforces identical fail-closed security invariants:
// - Verified user-owned `0700` parent directory opened with `O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC`.
// - Atomic replacement via `0600` temp file (`O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC`),
//   `fstat` (`S_IFREG`, `geteuid()`, `st_nlink == 1`), `fsync`, `close`, and `renameat`.
// - Pre-write and pre-unlink `fstatat(..., AT_SYMLINK_NOFOLLOW)` destination verification so
//   symlinks, hardlinks, foreign-owned files, or loosened files are never overwritten or unlinked.
// - Bounded non-blocking reads (`O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC`) with exact size
//   verification and immutable per-boot `kern.bootsessionuuid` lookup.

import Darwin
import Foundation
import WMCore

/// Low-level POSIX atomic file store for user-private JSON snapshots and settings.
public enum PrivateFileStore {
    /// Shared POSIX permission masks and sysctl identifier enforcing owner-only storage.
    public enum Limit {
        /// Owner-only directory mode blocking other local accounts from listing or replacing files.
        public static let directoryMode: mode_t = 0o700
        /// Exact mode applied to newly staged temp files before atomic rename.
        public static let fileMode: mode_t = 0o600
        /// Group and world permission bits that invalidate a private directory or file.
        public static let othersMask: mode_t = 0o077
        /// Full mode bitmask including setuid, setgid, and sticky bits checked on new temp files.
        public static let permissionMask: mode_t = 0o7777
        static let bootSessionSysctlName = "kern.bootsessionuuid"
    }

    /// Result of reading a private file without following symlinks.
    public enum ReadOutcome: Equatable, Sendable {
        /// No file or parent directory exists yet, so callers initialize defaults cleanly.
        case missing
        /// Verified owner-only regular file bytes within the requested size bound.
        case loaded(Data)
        /// Parent directory or file failed ownership, symlink, hardlink, permission, or size checks.
        case unsafe
    }

    /// Result of reading and decoding a validated private JSON value without following symlinks.
    public enum DecodedOutcome<Value: Sendable>: Sendable {
        /// No file or parent directory exists yet, so callers initialize defaults cleanly.
        case missing
        /// Verified private file whose payload decoded and passed caller validation.
        case valid(Value)
        /// Owned private file whose payload failed decoding or validation.
        case corrupt
        /// Parent directory or file failed ownership, symlink, hardlink, permission, or size checks.
        case unsafe
    }

    /// Result of atomically writing a private file.
    public enum WriteOutcome: Equatable, Sendable {
        /// Temp file passed verification, `fsync`, close, and atomic `renameat`.
        case written
        /// Parent directory or existing destination failed ownership, symlink, hardlink, or permission checks.
        case unsafe
        /// Encoding, size bound, temp creation, write, fsync, or rename failed.
        case failed
    }

    /// Distinguishes an absent directory from a failed security check so read/remove stay idempotent.
    private enum DirectoryOpen {
        case opened(Int32)
        case missing
        case unsafe
    }

    /// Cached immutable boot session UUID (`kern.bootsessionuuid`) read once per process.
    public static let currentBootSessionID: String? = readBootSessionID()

    /// Reads a private user-owned regular file with no group/other access within `maxBytes`,
    /// refusing symlinks and hardlinks.
    ///
    /// Permits stricter owner-only modes (such as `0400`) on read; `maxBytes` stays below
    /// `Int.max` so `readBounded` can probe one extra byte without overflowing.
    public static func read(from url: URL, maxBytes: Int) -> ReadOutcome {
        guard maxBytes > 0, maxBytes < Int.max, isValidFileName(url.lastPathComponent) else {
            return .unsafe
        }
        let dirFD: Int32
        switch openVerifiedDirectory(url.deletingLastPathComponent(), createIfMissing: false) {
        case .missing: return .missing
        case .unsafe: return .unsafe
        case let .opened(fd): dirFD = fd
        }
        defer { close(dirFD) }

        let fd = openat(dirFD, url.lastPathComponent, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        if fd < 0 {
            return errno == ENOENT ? .missing : .unsafe
        }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        guard verifyOwnedRegularFile(fd, enforceStrictMode: false),
              let data = readBounded(handle, fd: fd, maxBytes: maxBytes)
        else { return .unsafe }
        return .loaded(data)
    }

    /// Reads and decodes a private user-owned file within `maxBytes`, classifying missing,
    /// unsafe, corrupt, and valid payloads identically across all private stores.
    public static func readDecoded<Value: Sendable>(
        from url: URL,
        maxBytes: Int,
        decode: (Data) -> Value?
    ) -> DecodedOutcome<Value> {
        switch read(from: url, maxBytes: maxBytes) {
        case .missing:
            return .missing
        case .unsafe:
            return .unsafe
        case let .loaded(data):
            guard let value = decode(data) else { return .corrupt }
            return .valid(value)
        }
    }

    /// Atomically writes `data` to `url` with `0700` directory and `0600` file permissions.
    @discardableResult
    public static func write(
        _ data: Data,
        to url: URL,
        tempPrefix: String,
        maxBytes: Int
    ) -> WriteOutcome {
        guard maxBytes > 0,
              data.count <= maxBytes,
              isValidFileName(url.lastPathComponent),
              !tempPrefix.isEmpty,
              !tempPrefix.contains("/")
        else { return .failed }

        let dirFD: Int32
        switch openVerifiedDirectory(url.deletingLastPathComponent(), createIfMissing: true) {
        case .missing, .unsafe: return .unsafe
        case let .opened(fd): dirFD = fd
        }
        defer { close(dirFD) }

        guard verifyDestinationSafe(in: dirFD, fileName: url.lastPathComponent) else {
            return .unsafe
        }

        // `O_EXCL` prevents clobbering an existing entry; staging in `dirFD` keeps `renameat` atomic.
        let tempName = "\(tempPrefix)\(UUID().uuidString).tmp"
        let fd = openat(dirFD, tempName, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, Limit.fileMode)
        guard fd >= 0 else { return .failed }

        // Track ownership explicitly so `defer` never double-closes `fd` after `close(fd)` runs.
        var fdOpen = true
        var succeeded = false
        defer {
            if fdOpen {
                close(fd)
            }
            if !succeeded {
                unlinkat(dirFD, tempName, 0)
            }
        }
        guard verifyOwnedRegularFile(fd, enforceStrictMode: true),
              writeAll(data, to: fd),
              fsync(fd) == 0
        else { return .failed }
        fdOpen = false
        guard close(fd) == 0,
              renameat(dirFD, tempName, dirFD, url.lastPathComponent) == 0
        else { return .failed }
        succeeded = true
        return .written
    }

    /// Safely unlinks an owned private regular file inside its verified non-symlink parent folder.
    /// Returns `true` when the file or parent directory is already absent.
    @discardableResult
    public static func remove(at url: URL) -> Bool {
        guard isValidFileName(url.lastPathComponent) else { return false }
        switch openVerifiedDirectory(url.deletingLastPathComponent(), createIfMissing: false) {
        case .missing:
            return true
        case .unsafe:
            return false
        case let .opened(dirFD):
            defer { close(dirFD) }
            guard verifyDestinationSafe(in: dirFD, fileName: url.lastPathComponent) else {
                return false
            }
            return unlinkat(dirFD, url.lastPathComponent, 0) == 0 || errno == ENOENT
        }
    }

    /// Restricts `*at` operations to a single path component so callers cannot traverse out of `dirFD`.
    private static func isValidFileName(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." && !name.contains("/") && !name.contains("\0")
    }

    /// Immutable per-boot UUID from XNU `kern.bootsessionuuid`, constant across NTP/RTC clock steps.
    private static func readBootSessionID() -> String? {
        var size = 0
        guard sysctlbyname(Limit.bootSessionSysctlName, nil, &size, nil, 0) == 0,
              size > 1,
              size <= SessionValidation.Limit.maxBootSessionIDBytes
        else { return nil }
        var buffer = [CChar](repeating: 0, count: size)
        guard sysctlbyname(Limit.bootSessionSysctlName, &buffer, &size, nil, 0) == 0 else { return nil }
        let bytes = buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
        guard let uuid = String(bytes: bytes, encoding: .utf8),
              SessionValidation.isValidBootSessionID(uuid)
        else { return nil }
        return uuid
    }

    /// Opens `directory` with `O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC`, creating it with mode `0700`
    /// when requested, and verifies owner and strict private permissions before returning its fd.
    private static func openVerifiedDirectory(_ directory: URL, createIfMissing: Bool) -> DirectoryOpen {
        guard directory.isFileURL, !directory.path.isEmpty else { return .unsafe }
        let path = directory.path
        if createIfMissing {
            do {
                try FileManager.default.createDirectory(
                    at: directory,
                    withIntermediateDirectories: true,
                    attributes: [.posixPermissions: Limit.directoryMode]
                )
            } catch {
                return .unsafe
            }
        }
        let dirFD = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        if dirFD < 0 {
            return errno == ENOENT ? .missing : .unsafe
        }
        var info = stat()
        guard fstat(dirFD, &info) == 0,
              (info.st_mode & mode_t(S_IFMT)) == mode_t(S_IFDIR),
              info.st_uid == geteuid()
        else {
            close(dirFD)
            return .unsafe
        }
        if (info.st_mode & Limit.othersMask) != 0 {
            guard fchmod(dirFD, Limit.directoryMode) == 0 else {
                close(dirFD)
                return .unsafe
            }
        }
        return .opened(dirFD)
    }

    /// Confirms that an existing entry at `fileName` is an owned private single-link regular file
    /// (or absent), refusing symlinks, directories, hardlinks, foreign owners, or loose modes.
    private static func verifyDestinationSafe(in dirFD: Int32, fileName: String) -> Bool {
        var info = stat()
        if fstatat(dirFD, fileName, &info, AT_SYMLINK_NOFOLLOW) != 0 {
            return errno == ENOENT
        }
        return (info.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG)
            && info.st_uid == geteuid()
            && info.st_nlink == 1
            && (info.st_mode & Limit.othersMask) == 0
    }

    /// Verifies that `fd` refers to a single-link regular file owned by the current user.
    /// Hardlinks (`st_nlink != 1`) are rejected so an attacker cannot alias outside the store.
    /// New temp files enforce exact `0600` (`fchmod` if umask altered bits); reads accept stricter
    /// owner-only modes while rejecting any group or world bits.
    private static func verifyOwnedRegularFile(_ fd: Int32, enforceStrictMode: Bool) -> Bool {
        var info = stat()
        guard fstat(fd, &info) == 0,
              (info.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG),
              info.st_uid == geteuid(),
              info.st_nlink == 1
        else { return false }
        if enforceStrictMode {
            if (info.st_mode & Limit.permissionMask) != Limit.fileMode {
                return fchmod(fd, Limit.fileMode) == 0
            }
            return true
        }
        return (info.st_mode & Limit.othersMask) == 0
    }

    /// Reads the entire file via `expected + 1` so concurrent growth past `st_size` fails closed.
    private static func readBounded(_ handle: FileHandle, fd: Int32, maxBytes: Int) -> Data? {
        var info = stat()
        guard fstat(fd, &info) == 0, (0 ... Int64(maxBytes)).contains(info.st_size) else {
            return nil
        }
        let expected = Int(info.st_size)
        do {
            // `FileHandle.read(upToCount:)` returns nil on EOF (including 0-byte files); coalesce
            // EOF to empty `Data` so truncated 0-byte files classify as `.corrupt`, not `.unsafe`.
            let data = try handle.read(upToCount: expected + 1) ?? Data()
            return data.count == expected ? data : nil
        } catch {
            return nil
        }
    }

    /// Writes all bytes across partial POSIX writes and `EINTR`, failing on zero-progress writes.
    private static func writeAll(_ data: Data, to fd: Int32) -> Bool {
        data.withUnsafeBytes { rawBuffer in
            guard let base = rawBuffer.baseAddress else { return true }
            var written = 0
            while written < rawBuffer.count {
                let result = Darwin.write(fd, base.advanced(by: written), rawBuffer.count - written)
                if result < 0 {
                    if errno == EINTR {
                        continue
                    }
                    return false
                }
                guard result > 0 else { return false }
                written += result
            }
            return true
        }
    }
}
