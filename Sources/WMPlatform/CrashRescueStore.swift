// Hardened persistence for `wm-rescue.json`, built atop `PrivateFileStore`.
//
// Snapshots record the immutable macOS boot session UUID (`kern.bootsessionuuid`) so a pre-reboot
// file can never match an unrelated post-reboot `(CGWindowID, pid_t)` pair, while remaining
// unaffected by NTP or sleep/wake wall-clock adjustments within the same boot.

import Foundation
import WMCore

/// On-disk record of windows currently hidden or stranded by SweetMX.
struct RescueSnapshot: Codable, Equatable, Sendable {
    /// Rejects older or newer incompatible snapshot schemas as `.corrupt` rather than misreading fields.
    static let currentVersion = 1

    /// Serialized pre-tiling frame and raw WindowServer identifiers for one rescueable window.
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

        /// Typed `WMCore` window identifier corresponding to the stored raw `CGWindowID`.
        var id: WindowID {
            WindowID(windowID)
        }

        /// `WMCore` frame reconstructed from stored scalar coordinates.
        var rect: Rect {
            Rect(x: x, y: y, width: width, height: height)
        }

        /// Rejects zero IDs and non-finite or empty frames before rescue issues Accessibility moves.
        var isValid: Bool {
            windowID > 0 && processID > 0 && rect.isUsable
        }
    }

    let version: Int
    /// Immutable macOS boot session identifier (`kern.bootsessionuuid`) when written, guarding
    /// against post-reboot `(CGWindowID, pid_t)` reuse without breaking across NTP clock steps.
    let bootSessionID: String?
    let windows: [WindowRecord]
}

/// Low-level persistence for `wm-rescue.json`. All mutations go through `CrashRescue` so one owner
/// coordinates active, stranded, and deferred startup records.
enum CrashRescueStore {
    /// Bounds snapshot decode cost and isolates in-flight temp files from `wm-rescue.json`.
    enum Limit {
        static let maxBytes = 256 * 1024
        static let maxRecords = 1024
        static let tempPrefix = ".wm-rescue-"
    }

    /// Classified result of reading `wm-rescue.json` without following symlinks.
    enum LoadOutcome: Equatable {
        /// No snapshot exists yet, so no earlier run left hidden windows behind.
        case missing
        /// Validated same-boot rescue records eligible for WindowServer liveness checks.
        case valid([RescueSnapshot.WindowRecord])
        /// Owned regular file written during an earlier macOS boot session.
        case preReboot
        /// Owned regular file with private permissions whose JSON payload failed schema validation.
        case corrupt
        /// Parent directory or file failed ownership, symlink, hardlink, permission, or size checks.
        case unsafe
    }

    /// Writes `records` atomically to `url` with `0700`/`0600` permissions, or deletes `url` when
    /// `records` is empty. Returns true on success.
    @discardableResult
    static func save(_ records: [RescueSnapshot.WindowRecord], to url: URL) -> Bool {
        if records.isEmpty {
            return remove(at: url)
        }
        guard records.count <= Limit.maxRecords, let payload = encode(records) else {
            return false
        }
        return PrivateFileStore.write(
            payload,
            to: url,
            tempPrefix: Limit.tempPrefix,
            maxBytes: Limit.maxBytes
        ) == .written
    }

    /// Loads and validates a persisted rescue snapshot without following symlinks.
    static func load(from url: URL) -> LoadOutcome {
        let data: Data
        switch PrivateFileStore.read(from: url, maxBytes: Limit.maxBytes) {
        case .missing: return .missing
        case .unsafe: return .unsafe
        case let .loaded(loaded): data = loaded
        }
        // Allow a nil `bootSessionID` through schema validation so the equality check below
        // classifies it as `.preReboot` whenever the current boot UUID is available.
        guard let snapshot = try? JSONDecoder().decode(RescueSnapshot.self, from: data),
              snapshot.version == RescueSnapshot.currentVersion,
              snapshot.windows.count <= Limit.maxRecords,
              snapshot.windows.allSatisfy(\.isValid),
              snapshot.bootSessionID.map(SessionValidation.isValidBootSessionID) ?? true
        else { return .corrupt }
        if let current = PrivateFileStore.currentBootSessionID, snapshot.bootSessionID != current {
            return .preReboot
        }
        return .valid(snapshot.windows)
    }

    /// Safely unlinks the rescue file inside its verified non-symlink parent directory.
    @discardableResult
    static func remove(at url: URL) -> Bool {
        PrivateFileStore.remove(at: url)
    }

    private static func encode(_ records: [RescueSnapshot.WindowRecord]) -> Data? {
        let snapshot = RescueSnapshot(
            version: RescueSnapshot.currentVersion,
            bootSessionID: PrivateFileStore.currentBootSessionID,
            windows: records
        )
        let encoder = JSONEncoder()
        // Sort keys for deterministic snapshots across disk-sync equality checks.
        encoder.outputFormatting = [.sortedKeys]
        return try? encoder.encode(snapshot)
    }
}
