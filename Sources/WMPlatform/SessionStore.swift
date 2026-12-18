// Hardened persistence and coalesced background writer for `wm-session.json`.
//
// Built atop `PrivateFileStore` (`0700` dir, `0600` atomic `fsync`+`renameat`, `O_NOFOLLOW`,
// fail-closed on symlink/hardlink/foreign-owner/loose-mode/oversized/corrupt). Live layout edits
// coalesce off the window-tiling hot path so `wm_reduce_layout_ms` and `wm_gesture_dispatch_ms`
// stay unaffected, while sleep and graceful exit flush synchronously before teardown.

import Dispatch
import Foundation
import OSLog
import Synchronization
import WMCore

/// Stateless atomic reader/writer for `wm-session.json`.
public enum SessionStore {
    /// Storage bounds and staging filename prefix for `wm-session.json`.
    public enum Limit {
        /// Shared with `WMSessionSnapshot.Limit.maxBytes` so encoding and reading agree on the cap.
        public static let maxBytes = WMSessionSnapshot.Limit.maxBytes
        /// Hidden prefix keeps interrupted temp files distinct from the live snapshot filename.
        public static let tempPrefix = ".wm-session-"
    }

    /// Reuses `PrivateFileStore.DecodedOutcome` so missing, corrupt, and unsafe states match other stores.
    public typealias LoadOutcome = PrivateFileStore.DecodedOutcome<WMSessionSnapshot>

    /// Loads and strictly validates a persisted session snapshot without following symlinks.
    ///
    /// Pre-reboot snapshots remain `.valid` so `WMState.replaying` can reconcile them via non-PII
    /// `(bundleIdentifier, ordinal)` fallback without trusting stale window or process IDs.
    public static func load(from url: URL) -> LoadOutcome {
        PrivateFileStore.readDecoded(from: url, maxBytes: Limit.maxBytes, decode: WMSessionSnapshot.decode(from:))
    }

    /// Atomically persists a validated session snapshot with `0700`/`0600` permissions.
    @discardableResult
    public static func save(_ snapshot: WMSessionSnapshot, to url: URL) -> PrivateFileStore.WriteOutcome {
        guard let payload = snapshot.encode() else {
            return .failed
        }
        return PrivateFileStore.write(
            payload,
            to: url,
            tempPrefix: Limit.tempPrefix,
            maxBytes: Limit.maxBytes
        )
    }
}

/// Coalesced off-hot-path writer for `wm-session.json` with a fail-closed `.refusedUnsafe` latch.
///
/// Once startup load (or a write) detects an unsafe path (symlink, foreign owner, hardlink, loose
/// permissions), this writer refuses all further disk writes to that URL for the life of the run.
final class SessionWriter: @unchecked Sendable {
    private enum Timing {
        /// Short coalescing window so bursts of resize/workspace edits hit disk once off-thread
        /// while staying durable quickly enough for `SIGKILL` recovery.
        static let coalesceDelay: DispatchTimeInterval = .milliseconds(150)
    }

    private struct State {
        /// Permanent fail-closed latch preventing further writes after an unsafe-path detection.
        var refusedUnsafe = false
        /// Most recent snapshot confirmed on disk, used to skip redundant writes.
        var lastWritten: WMSessionSnapshot?
        /// Snapshot currently being serialized/written on `ioQueue` so concurrent schedules cannot
        /// deduplicate against stale `lastWritten` and drop a revert while a write is in flight.
        var inFlightSnapshot: WMSessionSnapshot?
        /// Latest edit waiting for the active coalescing timer to drain.
        var pendingSnapshot: WMSessionSnapshot?
        /// Single scheduled coalescing task so bursts cancel and reuse one deferred write.
        var pendingWork: DispatchWorkItem?
    }

    private let fileURL: URL
    private let logger: Logger
    private let ioQueue = DispatchQueue(label: "com.sagmans.sweetmx.wm-session-io", qos: .utility)
    private let state: Mutex<State>

    /// Seeds the `.refusedUnsafe` latch from startup load so an unsafe path is never retried.
    init(fileURL: URL, initiallyUnsafe: Bool, logger: Logger) {
        self.fileURL = fileURL
        self.logger = logger
        var initial = State()
        initial.refusedUnsafe = initiallyUnsafe
        state = Mutex(initial)
    }

    /// Schedules an asynchronous coalesced write (or immediate background write when `immediate` is
    /// true) off `WindowEngine`'s serial queue so hot-path layout commands never block on disk I/O.
    func schedule(_ snapshot: WMSessionSnapshot, immediate: Bool = false) {
        let workItem: DispatchWorkItem? = state.withLock { current in
            guard !current.refusedUnsafe else { return nil }
            let effective = current.pendingSnapshot ?? current.inFlightSnapshot ?? current.lastWritten
            if !immediate, effective == snapshot {
                return nil
            }
            current.pendingSnapshot = snapshot
            if !immediate, current.pendingWork != nil {
                // An existing coalesced write will pick up `pendingSnapshot` when it fires.
                return nil
            }
            current.pendingWork?.cancel()
            let item = DispatchWorkItem { [weak self] in
                self?.drainPending()
            }
            current.pendingWork = item
            return item
        }
        guard let workItem else { return }
        if immediate {
            ioQueue.async(execute: workItem)
        } else {
            ioQueue.asyncAfter(deadline: .now() + Timing.coalesceDelay, execute: workItem)
        }
    }

    /// Cancels any coalesced delay and synchronously writes `snapshot` to disk on `ioQueue`.
    /// Called on `willSleep`, `stop`, and `stopForExit`.
    ///
    /// Both `refusedUnsafe` and `lastWritten != snapshot` are checked *inside* `ioQueue.sync` after
    /// any in-flight background write settles, preventing stale overwrites or unsafe-latch bypasses.
    func flush(_ snapshot: WMSessionSnapshot) {
        state.withLock { current in
            current.pendingWork?.cancel()
            current.pendingWork = nil
            current.pendingSnapshot = nil
        }
        ioQueue.sync {
            let shouldWrite: Bool = state.withLock { current in
                guard !current.refusedUnsafe, current.lastWritten != snapshot else {
                    return false
                }
                current.inFlightSnapshot = snapshot
                return true
            }
            guard shouldWrite else { return }
            self.writeNow(snapshot)
        }
    }

    private func drainPending() {
        let snapshot: WMSessionSnapshot? = state.withLock { current in
            // Clear before disk I/O so edits arriving mid-write schedule a fresh coalesced pass.
            current.pendingWork = nil
            guard !current.refusedUnsafe, let pending = current.pendingSnapshot else {
                current.pendingSnapshot = nil
                return nil
            }
            current.pendingSnapshot = nil
            guard current.lastWritten != pending else { return nil }
            current.inFlightSnapshot = pending
            return pending
        }
        guard let snapshot else { return }
        writeNow(snapshot)
    }

    private func writeNow(_ snapshot: WMSessionSnapshot) {
        let outcome = SessionStore.save(snapshot, to: fileURL)
        switch outcome {
        case .written:
            state.withLock {
                $0.inFlightSnapshot = nil
                $0.lastWritten = snapshot
            }
        case .unsafe:
            state.withLock {
                $0.inFlightSnapshot = nil
                $0.refusedUnsafe = true
                $0.pendingWork?.cancel()
                $0.pendingWork = nil
                $0.pendingSnapshot = nil
            }
            logger.error("Refused unsafe window session snapshot path: operation=session-save")
        case .failed:
            // Leave `refusedUnsafe` clear so transient write or encoding failures can recover later.
            state.withLock { $0.inFlightSnapshot = nil }
            logger.error("Failed to save window session snapshot: operation=session-save")
        }
    }
}
