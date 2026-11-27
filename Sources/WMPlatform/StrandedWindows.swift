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

        var origin: Point {
            Point(x: original.x, y: original.y)
        }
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

    /// A run found the window and gives it back itself from now on. Returns the frame on record.
    static func adopt(_ id: WindowID) -> Rect? {
        let original = store.withLock { $0.entries.removeValue(forKey: id)?.original }
        if original != nil {
            publish()
        }
        return original
    }

    /// Asks each window once to go back. A window that moved, or that closed, leaves the list.
    /// Each message has the time limit of every message to an app. Returns how many are left.
    @discardableResult
    static func retry() -> Int {
        let entries = store.withLock(\.entries)
        guard !entries.isEmpty else { return 0 }
        var settled: [WindowID] = []
        var silent: Set<pid_t> = []
        for (id, entry) in entries.sorted(by: { $0.key < $1.key }) where !silent.contains(entry.processID) {
            do {
                // The move first and alone: it is what brings the window into view.
                try entry.window.move(to: entry.origin)
                do {
                    _ = try entry.window.setFrame(entry.original)
                } catch .stalled {
                    // Still owed its first size; the app gets no further message in this pass.
                    silent.insert(entry.processID)
                    continue
                } catch {
                    // A window that refuses its first size is still back in view: that is enough.
                }
                settled.append(id)
            } catch .gone {
                settled.append(id)
            } catch .stalled {
                // One wait for each app that does not answer, not one for each of its windows.
                silent.insert(entry.processID)
            } catch {
                continue
            }
        }
        let left = store.withLock { store in
            settled.forEach { store.entries.removeValue(forKey: $0) }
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

    /// A fault in SweetMX must also bring these windows back.
    private static func publish() {
        CrashRescue.rememberStranded(store.withLock { $0.entries.values.map { ($0.window, $0.origin) } })
    }
}
