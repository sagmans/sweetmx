// Safe POSIX atomic snapshot storage for `wm-rescue.json`.
//
// Security properties:
// - Parent directory created/verified with mode `0700`, owned by `geteuid()`, `O_NOFOLLOW`.
// - Snapshot file written atomically via temp file (`O_CREAT | O_EXCL | O_NOFOLLOW`, `0600`),
//   `fsync`, and `renameat` inside the verified directory descriptor.
// - Reads distinguish missing, corrupt, and unsafe (symlink, foreign owner, bad permissions, or
//   hardlink) states explicitly without relying on stale ambient `errno`.

import Darwin
import Foundation
import WMCore

/// On-disk record of windows currently hidden or stranded by SweetMX.
struct RescueSnapshot: Codable, Equatable, Sendable {
    static let currentVersion = 1

    struct WindowRecord: Codable, Equatable, Sendable {
        let windowID: UInt32
        let processID: Int32
        let x: Double
        let y: Double
        let width: Double
        let height: Double

        init(windowID: WindowID, processID: pid_t, frame: Rect) {
            self.windowID = windowID.rawValue
            self.processID = processID
            x = frame.x
            y = frame.y
            width = frame.width
            height = frame.height
        }

        var id: WindowID {
            WindowID(windowID)
        }

        var rect: Rect {
            Rect(x: x, y: y, width: width, height: height)
        }

        var isValid: Bool {
            windowID > 0 && processID > 0 && rect.isUsable
        }
    }

    let version: Int
    let windows: [WindowRecord]
}

/// Low-level POSIX persistence for `wm-rescue.json`. All writes go through `CrashRescue` so one
/// owner coordinates active, stranded, and deferred startup records.
enum CrashRescueStore {
    enum Limit {
        static let maxBytes = 256 * 1024
        static let maxRecords = 1024
        static let directoryMode: mode_t = 0o700
        static let fileMode: mode_t = 0o600
        static let othersMask: mode_t = 0o077
        static let permissionMask: mode_t = 0o7777
        static let tempPrefix = ".wm-rescue-"
    }

    enum LoadOutcome: Equatable {
        case missing
        case valid([RescueSnapshot.WindowRecord])
        /// Owned regular file with private permissions whose JSON payload failed schema validation.
        case corrupt
        /// Parent directory or file failed ownership, symlink, hardlink, permission, or size checks.
        case unsafe
    }

    private enum DirectoryOpen {
        case opened(Int32)
        case missing
        case unsafe
    }

    /// Writes `records` atomically to `url` with `0700`/`0600` permissions, or deletes `url` when
    /// `records` is empty. Returns true on success.
    @discardableResult
    static func save(_ records: [RescueSnapshot.WindowRecord], to url: URL) -> Bool {
        if records.isEmpty {
            return remove(at: url)
        }
        guard let payload = encode(records), payload.count <= Limit.maxBytes,
              case let .opened(dirFD) = openVerifiedDirectory(url.deletingLastPathComponent(), createIfMissing: true)
        else { return false }
        defer { close(dirFD) }

        let tempName = "\(Limit.tempPrefix)\(UUID().uuidString).tmp"
        let fd = openat(dirFD, tempName, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, Limit.fileMode)
        guard fd >= 0 else { return false }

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
              writeAll(payload, to: fd),
              fsync(fd) == 0
        else { return false }
        fdOpen = false
        guard close(fd) == 0, renameat(dirFD, tempName, dirFD, url.lastPathComponent) == 0 else { return false }
        succeeded = true
        return true
    }

    /// Loads and validates a persisted rescue snapshot without following symlinks.
    static func load(from url: URL) -> LoadOutcome {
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
              let data = readBounded(handle, fd: fd)
        else { return .unsafe }
        guard let snapshot = try? JSONDecoder().decode(RescueSnapshot.self, from: data),
              snapshot.version == RescueSnapshot.currentVersion,
              snapshot.windows.count <= Limit.maxRecords,
              snapshot.windows.allSatisfy(\.isValid)
        else { return .corrupt }
        return .valid(snapshot.windows)
    }

    /// Safely unlinks the rescue file inside its verified non-symlink parent directory.
    @discardableResult
    static func remove(at url: URL) -> Bool {
        switch openVerifiedDirectory(url.deletingLastPathComponent(), createIfMissing: false) {
        case .missing:
            return true
        case .unsafe:
            return false
        case let .opened(dirFD):
            defer { close(dirFD) }
            return unlinkat(dirFD, url.lastPathComponent, 0) == 0 || errno == ENOENT
        }
    }

    private static func encode(_ records: [RescueSnapshot.WindowRecord]) -> Data? {
        let snapshot = RescueSnapshot(version: RescueSnapshot.currentVersion, windows: records)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try? encoder.encode(snapshot)
    }

    /// Opens `directory` with `O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC`, creating it with mode `0700`
    /// when requested, and verifies owner and strict private permissions before returning its fd.
    private static func openVerifiedDirectory(_ directory: URL, createIfMissing: Bool) -> DirectoryOpen {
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

    private static func readBounded(_ handle: FileHandle, fd: Int32) -> Data? {
        var info = stat()
        guard fstat(fd, &info) == 0, (0 ... Int64(Limit.maxBytes)).contains(info.st_size) else {
            return nil
        }
        let expected = Int(info.st_size)
        guard let data = try? handle.read(upToCount: expected + 1), data.count == expected else {
            return nil
        }
        return data
    }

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
