// Process-wide tracking and bounded retry restoration for windows that tiling could not return
// when a run stopped (for example because an app hung or denied Accessibility temporarily).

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

    /// Refreshes crash-rescue clamping when connected displays change while hidden stranded windows exist.
    static func updateDisplay(_ display: Display) {
        let records = store.withLock { hiddenRecords(in: $0) }
        if !records.isEmpty {
            CrashRescue.remember(records, slot: .stranded, clampTo: display)
        }
    }

    /// Two-pass restore shared by `TilingRun.end()`, `retry()`, and startup crash rescue: reveal
    /// every hidden window before resizing any window, so a slow resize cannot trap a hidden window
    /// at the corner. Each app that stalls is skipped for the rest of the pass, and frames from
    /// disconnected monitors are clamped onto a currently visible display.
    static func restore(_ entries: [Entry], clampTo display: Display) -> [Entry] {
        var silent: Set<pid_t> = []
        var remaining: [Entry] = []
        var toResize: [Entry] = []

        for var entry in entries {
            let target = display.clampToVisible(entry.original)
            guard entry.needsReveal else {
                toResize.append(entry)
                continue
            }
            guard !silent.contains(entry.processID) else {
                // Skip remaining windows of a stalled app so it costs at most one AX timeout per pass.
                remaining.append(entry)
                continue
            }
            do {
                try entry.window.move(to: target.origin)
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
            let target = display.clampToVisible(entry.original)
            guard !silent.contains(entry.processID) else {
                // Skip remaining windows of a stalled app so it costs at most one AX timeout per pass.
                remaining.append(entry)
                continue
            }
            do {
                _ = try entry.window.setFrame(target)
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

    /// Records the windows a run left behind, publishes hidden stranded windows to crash rescue,
    /// and starts trying them again on `queue`.
    static func add(_ entries: [Entry], display: Display, retryOn queue: DispatchQueue) {
        guard !entries.isEmpty else { return }
        let records = recordWithoutPublishing(entries, retryOn: queue)
        CrashRescue.remember(records, slot: .stranded, clampTo: display)
    }

    /// Inserts any `entries`, schedules retries if needed, and returns the current hidden stranded
    /// records in one lock acquisition without publishing to `CrashRescue`, so `LaunchRescue` can
    /// commit stranded and deferred records in a single atomic disk sync.
    static func recordWithoutPublishing(
        _ entries: [Entry],
        retryOn queue: DispatchQueue
    ) -> [CrashRescue.WindowRecord] {
        let outcome = store.withLock { store -> (starts: Bool, records: [CrashRescue.WindowRecord]) in
            var starts = false
            if !entries.isEmpty {
                for entry in entries {
                    store.entries[entry.window.id] = entry
                }
                starts = !store.isRetrying
                store.isRetrying = true
            }
            return (starts, hiddenRecords(in: store))
        }
        if outcome.starts {
            retryLater(on: queue, attempt: 1)
        }
        return outcome.records
    }

    /// A run found the window and gives it back itself from now on. Updates in-memory stranded and
    /// deferred rescue records without writing disk mid-batch; the caller's trailing
    /// `publishCrashRescue()` commits the merged rescue snapshot atomically.
    static func adopt(_ id: WindowID, clampTo display: Display) -> (original: Rect, needsReveal: Bool)? {
        let removed: (entry: Entry, records: [CrashRescue.WindowRecord])? = store.withLock { store in
            guard let entry = store.entries.removeValue(forKey: id) else { return nil }
            return (entry, hiddenRecords(in: store))
        }
        if let removed {
            CrashRescue.rememberStrandedInMemory(removed.records, clampTo: display)
            return (removed.entry.original, removed.entry.needsReveal)
        }
        if let deferredOriginal = CrashRescue.adoptDeferred(id) {
            return (deferredOriginal, true)
        }
        return nil
    }

    /// Asks each window once to go back against live `display` geometry. A window that moved, or
    /// that closed, leaves the list. Returns how many are left.
    @discardableResult
    static func retry(clampTo display: Display) -> Int {
        let snapshot = store.withLock(\.entries)
        guard !snapshot.isEmpty else { return 0 }
        let sorted = snapshot.sorted { $0.key < $1.key }.map(\.value)
        let kept = Dictionary(uniqueKeysWithValues: restore(sorted, clampTo: display).map { ($0.window.id, $0) })
        let updated = store.withLock { store -> (count: Int, records: [CrashRescue.WindowRecord]) in
            for id in snapshot.keys {
                store.entries[id] = kept[id]
            }
            return (store.entries.count, hiddenRecords(in: store))
        }
        CrashRescue.remember(updated.records, slot: .stranded, clampTo: display)
        return updated.count
    }

    /// Queries live `Display.current()` asynchronously on `main` before each retry tick so
    /// stranded windows never clamp against a disconnected monitor while tiling is off.
    private static func retryLater(on queue: DispatchQueue, attempt: Int) {
        queue.asyncAfter(deadline: .now() + Retry.delay) {
            let hasEntries = store.withLock { store -> Bool in
                guard !store.entries.isEmpty else {
                    store.isRetrying = false
                    return false
                }
                return true
            }
            guard hasEntries else { return }
            DispatchQueue.main.async {
                // `NSScreen.screens` requires main-actor isolation; hop back to `queue` for AX IPC.
                let freshDisplay = MainActor.assumeIsolated { Display.current() }
                queue.async {
                    let remaining = freshDisplay.map { retry(clampTo: $0) } ?? store.withLock(\.entries.count)
                    guard remaining > 0, attempt < Retry.limit else {
                        store.withLock { $0.isRetrying = false }
                        return
                    }
                    retryLater(on: queue, attempt: attempt + 1)
                }
            }
        }
    }

    /// A fault in SweetMX must also bring back stranded windows that are still hidden at a corner.
    /// In-view stranded windows stay out of this list so a hung app cannot exhaust the crash alarm
    /// before hidden windows are rescued.
    private static func hiddenRecords(in store: Store) -> [CrashRescue.WindowRecord] {
        store.entries.values.filter(\.needsReveal).map {
            CrashRescue.WindowRecord(window: $0.window, processID: $0.processID, original: $0.original)
        }
    }
}
