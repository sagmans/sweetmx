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
    public enum Limit {
        public static let maxBytes = WMSessionSnapshot.Limit.maxBytes
        public static let tempPrefix = ".wm-session-"
    }

    public enum LoadOutcome: Equatable, Sendable {
        case missing
        case valid(WMSessionSnapshot)
        /// Owned private file whose JSON payload failed schema, bounds, or invariant validation.
        case corrupt
        /// Parent directory or file failed ownership, symlink, hardlink, permission, or size checks.
        case unsafe
    }

    /// Loads and strictly validates a persisted session snapshot without following symlinks.
    ///
    /// Pre-reboot snapshots remain `.valid` so `WMState.replaying` can reconcile them via non-PII
    /// `(bundleIdentifier, ordinal)` fallback without trusting stale window or process IDs.
    public static func load(from url: URL) -> LoadOutcome {
        let data: Data
        switch PrivateFileStore.read(from: url, maxBytes: Limit.maxBytes) {
        case .missing: return .missing
        case .unsafe: return .unsafe
        case let .loaded(loaded): data = loaded
        }
        guard let snapshot = WMSessionSnapshot.decode(from: data) else {
            return .corrupt
        }
        return .valid(snapshot)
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
        var refusedUnsafe = false
        var lastWritten: WMSessionSnapshot?
        var pendingSnapshot: WMSessionSnapshot?
        var pendingWork: DispatchWorkItem?
    }

    private let fileURL: URL
    private let logger: Logger
    private let ioQueue = DispatchQueue(label: "com.sagmans.sweetmx.wm-session-io", qos: .utility)
    private let state: Mutex<State>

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
            if !immediate, current.pendingSnapshot == snapshot || (current.pendingSnapshot == nil && current.lastWritten == snapshot) {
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
    func flush(_ snapshot: WMSessionSnapshot) {
        let shouldWrite: Bool = state.withLock { current in
            guard !current.refusedUnsafe else { return false }
            current.pendingWork?.cancel()
            current.pendingWork = nil
            current.pendingSnapshot = nil
            return current.lastWritten != snapshot
        }
        guard shouldWrite else {
            ioQueue.sync {}
            return
        }
        ioQueue.sync {
            self.writeNow(snapshot)
        }
    }

    private func drainPending() {
        let snapshot: WMSessionSnapshot? = state.withLock { current in
            current.pendingWork = nil
            guard !current.refusedUnsafe, let pending = current.pendingSnapshot else {
                current.pendingSnapshot = nil
                return nil
            }
            current.pendingSnapshot = nil
            guard current.lastWritten != pending else { return nil }
            return pending
        }
        guard let snapshot else { return }
        writeNow(snapshot)
    }

    private func writeNow(_ snapshot: WMSessionSnapshot) {
        switch SessionStore.save(snapshot, to: fileURL) {
        case .written:
            state.withLock { $0.lastWritten = snapshot }
        case .unsafe:
            state.withLock {
                $0.refusedUnsafe = true
                $0.pendingWork?.cancel()
                $0.pendingWork = nil
                $0.pendingSnapshot = nil
            }
            logger.error("Refused unsafe window session snapshot path: operation=session-save")
        case .failed:
            logger.error("Failed to save window session snapshot: operation=session-save")
        }
    }
}
