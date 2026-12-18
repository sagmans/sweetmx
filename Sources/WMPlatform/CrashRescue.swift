// Best-effort crash signal rescue and single-owner disk persistence for `wm-rescue.json`.
//
// Keeps signal-handler AX entries in their own lock apart from disk state so fault-time recovery
// never contends with persistence or allocates on a faulting stack.

import ApplicationServices
import Foundation
import Synchronization
import WMCore

/// Puts hidden windows back when SweetMX dies of a fault, and owns all disk mutations to
/// `wm-rescue.json` (`CrashRescueStore`) so the next launch restores every hidden or stranded
/// window even after `SIGKILL`.
///
/// The signal handler is best-effort by nature: it never allocates, never touches disk, has a
/// 2-second alarm, and never blocks on a held lock. Disk persistence lives under its own Mutex
/// with an explicit target-mode state machine (`.disabled`, `.refusedUnsafe`, `.active`) combining
/// `hidden`, `stranded`, and `deferred` slots so no subsystem can clobber another or touch an
/// unsafe path.
enum CrashRescue {
    /// Distinguishes active tiling hidden windows from stranded retries in both the signal handler
    /// and the disk snapshot.
    enum Slot {
        /// Windows hidden by the active tiling run, restored first under the 2-second fault alarm.
        case hidden
        /// Unrestored windows left by an earlier stop; restored second because their apps are often hung.
        case stranded
    }

    /// One hidden or stranded window with its owning process and pre-tiling frame.
    struct WindowRecord: @unchecked Sendable {
        let window: AccessibleWindow
        let processID: pid_t
        let original: Rect
    }

    /// A window and the place to put it, already in the form the message needs: the handler
    /// runs inside a fault, where making that value could wait on a lock the fault holds.
    private struct Entry: @unchecked Sendable {
        let element: AXUIElement
        let origin: AXValue
    }

    /// Explicit persistence target mode so an `.unsafe` path stays strictly untouched across later
    /// calls instead of being unlinked when an empty snapshot syncs.
    private enum Target: Equatable {
        /// Disk mirroring disabled (for example isolated benchmarks with `rescueFileURL == nil`).
        case disabled
        /// Path failed ownership, symlink, hardlink, or permission checks; never read, written, or unlinked.
        case refusedUnsafe(URL)
        /// Verified target path; `scanned` prevents re-reading disk after startup and `lastPersisted` skips redundant writes.
        case active(url: URL, scanned: Bool, lastPersisted: [RescueSnapshot.WindowRecord]?)
    }

    /// Separate slots merged atomically into `wm-rescue.json` so no subsystem overwrites another's records.
    private struct DiskState {
        var target: Target = .disabled
        var hidden: [RescueSnapshot.WindowRecord] = []
        var stranded: [RescueSnapshot.WindowRecord] = []
        var deferred: [RescueSnapshot.WindowRecord] = []
    }

    /// The faults that end a Swift process: a failed check, a bad access, `abort`.
    private static let signals = [SIGTRAP, SIGILL, SIGABRT, SIGSEGV, SIGBUS, SIGFPE]
    /// If putting the windows back hangs, the alarm ends the process anyway.
    private static let timeLimitSeconds: UInt32 = 2
    /// Made before any fault: a signal handler must not make a string. Never changed after it
    /// is made, which the compiler cannot see for a Core Foundation type.
    private nonisolated(unsafe) static let positionAttribute = kAXPositionAttribute as CFString
    /// Two lists with two owners: the windows the run of tiling hides now, and the windows an
    /// earlier run could not move back (`StrandedWindows`). Kept in its own lock apart from disk
    /// state so disk sync never contends with the crash signal handler.
    private static let entries = Mutex<(hidden: [Entry], stranded: [Entry])>(([], []))
    private static let disk = Mutex(DiskState())

    /// Seeds disk state immediately after `LaunchRescue` has loaded `fileURL`, preserving the
    /// live `deferred` records in memory while recording `diskRecords` as what currently sits on
    /// disk so later disk syncs accurately prune any dead entries.
    static func seedScanned(
        fileURL: URL,
        deferred: [RescueSnapshot.WindowRecord],
        diskRecords: [RescueSnapshot.WindowRecord] = []
    ) {
        disk.withLock { state in
            state.target = .active(url: fileURL, scanned: true, lastPersisted: diskRecords)
            state.deferred = deferred
        }
    }

    /// Marks `fileURL` as unsafe after ownership, symlink, or permission verification failed,
    /// blocking all subsequent reads, writes, and unlinks for that URL in this process.
    static func markUnsafe(fileURL: URL) {
        disk.withLock { state in
            state.target = .refusedUnsafe(fileURL)
            state.deferred = []
        }
    }

    /// Removes a corrupt or pre-reboot owned `0600` snapshot through the single disk owner and
    /// marks `fileURL` scanned.
    static func discardOwnedSnapshot(fileURL: URL) {
        syncDisk { state in
            state.target = .active(url: fileURL, scanned: true, lastPersisted: nil)
            state.deferred = []
        }
    }

    /// Configures the on-disk rescue file path for an active tiling run (`nil` disables disk
    /// mirroring, e.g. in isolated benchmarks). Preserves `.refusedUnsafe(url)` and already-scanned
    /// `deferred` state for the same URL.
    static func configure(fileURL: URL?) {
        disk.withLock { state in
            guard let fileURL else {
                state.target = .disabled
                return
            }
            switch state.target {
            case let .refusedUnsafe(refused) where refused == fileURL:
                return
            case let .active(url, _, _) where url == fileURL:
                return
            default:
                state.target = .active(url: fileURL, scanned: false, lastPersisted: nil)
                state.deferred = []
            }
        }
    }

    /// True when `LaunchRescue` has already scanned (or refused as unsafe) `fileURL`.
    static func hasScanned(fileURL: URL) -> Bool {
        disk.withLock { state in
            switch state.target {
            case let .refusedUnsafe(url): url == fileURL
            case let .active(url, scanned, _): url == fileURL && scanned
            case .disabled: false
            }
        }
    }

    /// Current startup rescue records awaiting permission, a display, an app, or a Space switch.
    static func deferredRecords() -> [RescueSnapshot.WindowRecord] {
        disk.withLock { $0.deferred }
    }

    /// Replaces unresolved startup rescue records and syncs the merged snapshot to disk.
    static func setDeferred(_ records: [RescueSnapshot.WindowRecord]) {
        syncDisk { $0.deferred = records }
    }

    /// Atomically updates both `stranded` (for signal rescue and disk) and `deferred` in a single
    /// disk write so launch rescue never produces an intermediate stale-deferred snapshot.
    static func commitRescue(
        stranded: [WindowRecord],
        deferred: [RescueSnapshot.WindowRecord],
        clampTo display: Display
    ) {
        let signalEntries = makeSignalEntries(stranded, clampTo: display)
        entries.withLock { $0.stranded = signalEntries }
        let strandedSnapshots = snapshotRecords(stranded)
        syncDisk { state in
            state.stranded = strandedSnapshots
            state.deferred = deferred
        }
    }

    /// Transfers a deferred record's pre-tiling frame to an active tiling run in memory without
    /// writing disk mid-batch; the caller commits the complete `hidden + stranded + deferred` set
    /// in one atomic disk sync via `remember(_:slot:clampTo:)`.
    static func adoptDeferred(_ id: WindowID) -> Rect? {
        disk.withLock { state in
            guard let index = state.deferred.firstIndex(where: { $0.id == id }) else { return nil }
            return state.deferred.remove(at: index).rect
        }
    }

    /// Updates `stranded` records in memory (for both the signal handler and merged disk state)
    /// without syncing disk mid-batch; the caller's trailing `remember(_:slot:.hidden, ...)`
    /// commits the unified snapshot atomically.
    static func rememberStrandedInMemory(_ windows: [WindowRecord], clampTo display: Display) {
        let signalEntries = makeSignalEntries(windows, clampTo: display)
        entries.withLock { $0.stranded = signalEntries }
        let snapshots = snapshotRecords(windows)
        disk.withLock { $0.stranded = snapshots }
    }

    /// Records the hidden or stranded windows for both the crash signal handler and the on-disk
    /// snapshot.
    static func remember(_ windows: [WindowRecord], slot: Slot, clampTo display: Display) {
        let signalEntries = makeSignalEntries(windows, clampTo: display)
        entries.withLock { store in
            switch slot {
            case .hidden: store.hidden = signalEntries
            case .stranded: store.stranded = signalEntries
            }
        }
        let snapshots = snapshotRecords(windows)
        syncDisk { state in
            switch slot {
            case .hidden: state.hidden = snapshots
            case .stranded: state.stranded = snapshots
            }
        }
    }

    /// Forces the current hidden/stranded/deferred snapshot to disk (for example right before sleep).
    static func flushToDisk() {
        syncDisk(force: true) { _ in }
    }

    private static func makeSignalEntries(_ windows: [WindowRecord], clampTo display: Display) -> [Entry] {
        windows.compactMap { record -> Entry? in
            let target = display.clampToVisible(record.original)
            return entry(record.window, target.origin)
        }
    }

    private static func snapshotRecords(_ windows: [WindowRecord]) -> [RescueSnapshot.WindowRecord] {
        windows.map {
            RescueSnapshot.WindowRecord(windowID: $0.window.id, processID: $0.processID, frame: $0.original)
        }
    }

    private static func syncDisk(force: Bool = false, _ update: (inout DiskState) -> Void) {
        let work: (url: URL, records: [RescueSnapshot.WindowRecord])? = disk.withLock { state in
            update(&state)
            guard case let .active(url, _, lastPersisted) = state.target else { return nil }
            let merged = combinedRecords(state)
            guard force || merged != lastPersisted else { return nil }
            return (url, merged)
        }
        guard let work else { return }
        if CrashRescueStore.save(work.records, to: work.url) {
            disk.withLock { state in
                guard case let .active(url, scanned, _) = state.target,
                      url == work.url,
                      combinedRecords(state) == work.records
                else { return }
                state.target = .active(url: url, scanned: scanned, lastPersisted: work.records)
            }
        }
    }

    /// Merges all three slots with `hidden` taking precedence over `stranded` and `deferred` so
    /// the live run's latest pre-tiling frame wins for any shared `WindowID`.
    private static func combinedRecords(_ state: DiskState) -> [RescueSnapshot.WindowRecord] {
        var byID: [UInt32: RescueSnapshot.WindowRecord] = [:]
        for record in state.deferred {
            byID[record.windowID] = record
        }
        for record in state.stranded {
            byID[record.windowID] = record
        }
        for record in state.hidden {
            byID[record.windowID] = record
        }
        return byID.values.sorted { $0.windowID < $1.windowID }
    }

    private static func entry(_ window: AccessibleWindow, _ origin: Point) -> Entry? {
        var point = CGPoint(x: origin.x, y: origin.y)
        return AXValueCreate(.cgPoint, &point).map { Entry(element: window.element, origin: $0) }
    }

    /// Before the first window moves. The handlers stay for the life of the process: with no
    /// window on a list they only pass the fault on. Both values the handler reads are made
    /// here, because a handler must not be the first to touch them.
    ///
    /// Calling `AXUIElementSetAttributeValue` from a fault handler is not async-signal-safe; it
    /// runs strictly best-effort behind `SIG_DFL` and `alarm(2)` so any hang or nested fault exits.
    static func install() {
        _ = positionAttribute
        entries.withLock { _ in }
        for signal in signals {
            Darwin.signal(signal) { signal in
                // The default first: the fault happens again when this returns and then ends the
                // process with a normal crash report, and a fault in here cannot loop.
                Darwin.signal(signal, SIG_DFL)
                alarm(CrashRescue.timeLimitSeconds)
                CrashRescue.returnWindows()
            }
        }
    }

    private static func returnWindows() {
        // `withLockIfAvailable` avoids deadlocking if the faulting thread already held `entries`.
        entries.withLockIfAvailable { entries in
            // Active hidden windows go before stranded ones: a stranded window's app is often
            // hung, so trying it first could spend the alarm before responsive hidden windows
            // return. One loop for each list avoids allocating inside a fault handler.
            for entry in entries.hidden {
                AXUIElementSetAttributeValue(entry.element, positionAttribute, entry.origin)
            }
            for entry in entries.stranded {
                AXUIElementSetAttributeValue(entry.element, positionAttribute, entry.origin)
            }
        }
    }
}
