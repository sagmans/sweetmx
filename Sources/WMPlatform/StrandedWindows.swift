import Darwin
import Dispatch
import Synchronization
import WMCore

/// Windows that tiling could not give back when it stopped: their app did not answer, or macOS
/// refused the message. One that tiling had hidden sits at the corner of a display with one point
/// showing; one that was in view keeps its tiled frame.
///
/// The list belongs to the process, not to a run of tiling: the app may answer after the run and
/// its engine are gone. The windows are tried again for a while, again when tiling starts, and a
/// run that finds one of them takes the recorded frame as the window's first frame. Without the
/// record the next run would take the corner for the place the window came from.
///
/// Every call comes from the engine's queue. The lock only lets the compiler see that the list
/// is safe to hold in a static; `retry` relies on the queue, not on the lock, to keep a window
/// from being added between its read and its write.
enum StrandedWindows {
    struct Entry: @unchecked Sendable {
        let window: AccessibleWindow
        let processID: pid_t
        /// The frame before tiling first moved the window.
        let original: Rect
        /// True while the window may still sit at the hiding corner and must be moved into view
        /// before anything else (and rescued on crash).
        var needsReveal: Bool
    }

    private enum Retry {
        static let delay: DispatchTimeInterval = .seconds(5)
        /// Ten minutes. An app that hung for longer is tried again when tiling next starts.
        static let limit = 120
    }

    private struct Store {
        var entries: [WindowID: Entry] = [:]
        /// True while a later try is scheduled, so two stops do not start two series.
        var isRetrying = false
    }

    private static let store = Mutex(Store())

    /// Two-pass restore shared by `TilingRun.end()` and `retry()`: reveal every hidden window
    /// before resizing any window, so a slow resize cannot trap a hidden window at the corner.
    /// Each app that stalls is skipped for the rest of the pass. Returns every entry that still
    /// could not be restored, with `needsReveal` cleared for any window Pass 1 brought into view.
    static func restore(_ entries: [Entry]) -> [Entry] {
        var silent: Set<pid_t> = []
        var remaining: [Entry] = []
        var toResize: [Entry] = []

        for var entry in entries {
            guard entry.needsReveal else {
                toResize.append(entry)
                continue
            }
            guard !silent.contains(entry.processID) else {
                remaining.append(entry)
                continue
            }
            do {
                try entry.window.move(to: entry.original.origin)
                entry.needsReveal = false
                toResize.append(entry)
            } catch {
                switch error {
                case .gone:
                    continue
                case .stalled:
                    silent.insert(entry.processID)
                    remaining.append(entry)
                case .denied, .unsupported:
                    remaining.append(entry)
                }
            }
        }

        for entry in toResize {
            guard !silent.contains(entry.processID) else {
                remaining.append(entry)
                continue
            }
            do {
                _ = try entry.window.setFrame(entry.original)
            } catch {
                switch error {
                case .gone, .unsupported:
                    // Closed, or already in view while refusing its first size (full screen,
                    // minimized or fixed-size): leave it alone rather than stranding it for retries.
                    continue
                case .stalled:
                    silent.insert(entry.processID)
                    remaining.append(entry)
                case .denied:
                    remaining.append(entry)
                }
            }
        }

        return remaining
    }

    /// Records the windows a run left behind and starts to try them again on `queue`.
    static func add(_ entries: [Entry], retryOn queue: DispatchQueue) {
        guard !entries.isEmpty else { return }
        let starts = store.withLock { store in
            for entry in entries {
                store.entries[entry.window.id] = entry
            }
            defer { store.isRetrying = true }
            return !store.isRetrying
        }
        publish()
        if starts {
            retryLater(on: queue, attempt: 1)
        }
    }

    /// A run found the window and gives it back itself from now on. Returns the frame on record
    /// and whether the window may still sit at the hiding corner.
    static func adopt(_ id: WindowID) -> (original: Rect, needsReveal: Bool)? {
        let entry = store.withLock { $0.entries.removeValue(forKey: id) }
        if entry != nil {
            publish()
        }
        return entry.map { ($0.original, $0.needsReveal) }
    }

    /// Asks each window once to go back. A window that moved, or that closed, leaves the list.
    /// Each message has the time limit of every message to an app. Returns how many are left.
    @discardableResult
    static func retry() -> Int {
        let entries = store.withLock(\.entries)
        guard !entries.isEmpty else { return 0 }
        let sorted = entries.sorted { $0.key < $1.key }.map(\.value)
        let kept = Dictionary(uniqueKeysWithValues: restore(sorted).map { ($0.window.id, $0) })
        let left = store.withLock { store in
            for id in entries.keys {
                store.entries[id] = kept[id]
            }
            return store.entries.count
        }
        publish()
        return left
    }

    private static func retryLater(on queue: DispatchQueue, attempt: Int) {
        queue.asyncAfter(deadline: .now() + Retry.delay) {
            guard retry() > 0, attempt < Retry.limit else {
                store.withLock { $0.isRetrying = false }
                return
            }
            retryLater(on: queue, attempt: attempt + 1)
        }
    }

    /// A fault in SweetMX must also bring back stranded windows that are still hidden at a corner.
    /// In-view stranded windows stay out of this list so a hung app cannot exhaust the crash alarm
    /// before hidden windows are rescued.
    private static func publish() {
        CrashRescue.rememberStranded(store.withLock {
            $0.entries.values.filter(\.needsReveal).map { ($0.window, $0.original.origin) }
        })
    }
}
