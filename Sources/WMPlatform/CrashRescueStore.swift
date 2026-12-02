// Persistent crash-rescue snapshot stored on disk so hidden or stranded windows from every
// workspace return on the next launch even after `SIGKILL` or an uncatchable power/system crash.
//
// Security properties:
// - Parent directory created/verified with mode `0700`, owned by `geteuid()`, `O_NOFOLLOW`.
// - Snapshot file written atomically via temp file (`O_CREAT | O_EXCL | O_NOFOLLOW`, `0600`),
//   `fsync`, and `renameat` inside the verified directory descriptor.
// - Reads validate regular file type, `st_uid == geteuid()`, `st_nlink == 1`, zero group/other
//   permission bits, bounded byte size, schema version, and finite frame coordinates.
// - Every restored window ID is cross-checked against WindowServer's live owning PID before
//   sending any Accessibility move, and frames from disconnected displays are clamped onto a
//   currently connected visible display.

import Darwin
import Foundation
import OSLog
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

/// Safe POSIX persistence and startup restoration for `wm-rescue.json`.
public enum CrashRescueStore {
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
        case invalid
    }

    /// Writes `records` atomically to `url` with `0700`/`0600` permissions, or deletes `url` when
    /// `records` is empty. Returns true on success.
    @discardableResult
    static func save(_ records: [RescueSnapshot.WindowRecord], to url: URL) -> Bool {
        if records.isEmpty {
            return remove(at: url)
        }
        guard let payload = encode(records), payload.count <= Limit.maxBytes, let dirFD = openVerifiedDirectory(url.deletingLastPathComponent(), createIfMissing: true) else {
            return false
        }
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
        guard let dirFD = openVerifiedDirectory(url.deletingLastPathComponent(), createIfMissing: false) else {
            return .missing
        }
        defer { close(dirFD) }

        let fd = openat(dirFD, url.lastPathComponent, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        if fd < 0 {
            return errno == ENOENT ? .missing : .invalid
        }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        guard verifyOwnedRegularFile(fd, enforceStrictMode: false),
              let data = readBounded(handle, fd: fd),
              let snapshot = try? JSONDecoder().decode(RescueSnapshot.self, from: data),
              snapshot.version == RescueSnapshot.currentVersion,
              snapshot.windows.count <= Limit.maxRecords,
              snapshot.windows.allSatisfy(\.isValid)
        else {
            return .invalid
        }
        return .valid(snapshot.windows)
    }

    /// Safely unlinks the rescue file inside its verified non-symlink parent directory.
    @discardableResult
    static func remove(at url: URL) -> Bool {
        guard let dirFD = openVerifiedDirectory(url.deletingLastPathComponent(), createIfMissing: false) else {
            return errno == ENOENT
        }
        defer { close(dirFD) }
        return unlinkat(dirFD, url.lastPathComponent, 0) == 0 || errno == ENOENT
    }

    /// Runs on every launch before tiling starts: restores every live hidden/stranded window from
    /// `url` onto a currently connected visible display (clamping frames from gone monitors),
    /// deletes `url` when complete, and returns any unrestored entries for retry.
    static func restoreOnLaunch(
        from url: URL,
        display: Display,
        isTrusted: () -> Bool,
        logger: Logger
    ) -> [StrandedWindows.Entry] {
        switch load(from: url) {
        case .missing:
            return []
        case .invalid:
            logger.error("Discarding invalid window rescue snapshot: operation=startup-rescue")
            _ = remove(at: url)
            return []
        case let .valid(records):
            return restoreValidated(records, url: url, display: display, isTrusted: isTrusted, logger: logger)
        }
    }

    private static func restoreValidated(
        _ records: [RescueSnapshot.WindowRecord],
        url: URL,
        display: Display,
        isTrusted: () -> Bool,
        logger: Logger
    ) -> [StrandedWindows.Entry] {
        let liveRecords = records.filter { WindowServer.ownerPID(of: $0.id) == $0.processID }
        guard !liveRecords.isEmpty else {
            _ = remove(at: url)
            return []
        }
        guard isTrusted() else {
            logger.notice("Deferred startup window rescue until Accessibility permission is granted: windows=\(liveRecords.count, privacy: .public)")
            _ = save(liveRecords, to: url)
            return []
        }
        Accessibility.limitMessageTime()

        let lookup = lookupAccessibleWindows(for: liveRecords, display: display)
        let unrestored = StrandedWindows.restore(lookup.entries, clampTo: display)
        let keptRecords = mergeRemainingRecords(stalled: lookup.stalledRecords, unrestored: unrestored)
        if keptRecords.isEmpty {
            _ = remove(at: url)
        } else {
            _ = save(keptRecords, to: url)
        }
        let restoredCount = liveRecords.count - keptRecords.count
        logger.info("Startup window rescue completed: restored=\(restoredCount, privacy: .public) remaining=\(keptRecords.count, privacy: .public)")
        return unrestored
    }

    private static func lookupAccessibleWindows(
        for records: [RescueSnapshot.WindowRecord],
        display: Display
    ) -> (entries: [StrandedWindows.Entry], stalledRecords: [RescueSnapshot.WindowRecord]) {
        let grouped = Dictionary(grouping: records, by: \.processID)
        var entries: [StrandedWindows.Entry] = []
        var stalledRecords: [RescueSnapshot.WindowRecord] = []

        for processID in grouped.keys.sorted() {
            guard let pidRecords = grouped[processID] else { continue }
            let application = AccessibleApplication(processID: processID)
            let windows: [AccessibleWindow]
            do {
                windows = try application.windows()
            } catch .stalled, .denied {
                stalledRecords.append(contentsOf: pidRecords)
                continue
            } catch {
                continue
            }
            let byID = Dictionary(windows.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            for record in pidRecords {
                guard let accessible = byID[record.id] else { continue }
                let clamped = display.clampToVisible(record.rect)
                entries.append(StrandedWindows.Entry(
                    window: accessible,
                    processID: record.processID,
                    original: clamped,
                    needsReveal: true
                ))
            }
        }
        return (entries, stalledRecords)
    }

    private static func mergeRemainingRecords(
        stalled: [RescueSnapshot.WindowRecord],
        unrestored: [StrandedWindows.Entry]
    ) -> [RescueSnapshot.WindowRecord] {
        var byID: [UInt32: RescueSnapshot.WindowRecord] = [:]
        for record in stalled {
            byID[record.windowID] = record
        }
        for entry in unrestored {
            byID[entry.window.id.rawValue] = RescueSnapshot.WindowRecord(
                windowID: entry.window.id,
                processID: entry.processID,
                frame: entry.original
            )
        }
        return byID.values.sorted { $0.windowID < $1.windowID }
    }

    // MARK: - POSIX Safe File Primitives

    private static func encode(_ records: [RescueSnapshot.WindowRecord]) -> Data? {
        let snapshot = RescueSnapshot(version: RescueSnapshot.currentVersion, windows: records)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try? encoder.encode(snapshot)
    }

    /// Opens `directory` with `O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC`, creating it with mode `0700`
    /// when requested, and verifies owner and strict private permissions before returning its fd.
    private static func openVerifiedDirectory(_ directory: URL, createIfMissing: Bool) -> Int32? {
        let path = directory.path
        if createIfMissing {
            do {
                try FileManager.default.createDirectory(
                    at: directory,
                    withIntermediateDirectories: true,
                    attributes: [.posixPermissions: Limit.directoryMode]
                )
            } catch {
                return nil
            }
        }
        let dirFD = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard dirFD >= 0 else { return nil }
        var info = stat()
        guard fstat(dirFD, &info) == 0,
              (info.st_mode & mode_t(S_IFMT)) == mode_t(S_IFDIR),
              info.st_uid == geteuid()
        else {
            close(dirFD)
            return nil
        }
        if (info.st_mode & Limit.othersMask) != 0 {
            guard fchmod(dirFD, Limit.directoryMode) == 0 else {
                close(dirFD)
                return nil
            }
        }
        return dirFD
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
