import ApplicationServices
import Foundation
import Synchronization
import WMCore

/// Puts hidden windows back when SweetMX dies of a fault, and owns the on-disk mirror
/// (`CrashRescueStore`) so the next launch restores every hidden or stranded window even after
/// `SIGKILL`.
///
/// The signal handler is best-effort by nature: it never allocates, never touches disk, has a
/// 2-second alarm, and never blocks on a held lock. Disk persistence lives under its own Mutex
/// combining three slots (`hidden`, `stranded`, and unresolved startup `deferred` records) so no
/// subsystem can wipe another's unrescued windows.
enum CrashRescue {
    /// Distinguishes active tiling hidden windows from stranded retries in both the signal handler
    /// and the disk snapshot.
    enum Slot {
        case hidden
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

    private struct DiskState {
        var fileURL: URL?
        /// Tracks which rescue file path has already completed initial launch scanning so live
        /// mirroring can never delete an unread file from a prior crash.
        var scannedFileURL: URL?
        var hidden: [RescueSnapshot.WindowRecord] = []
        var stranded: [RescueSnapshot.WindowRecord] = []
        var deferred: [RescueSnapshot.WindowRecord] = []
        var lastPersisted: [RescueSnapshot.WindowRecord]?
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

    /// Seeds disk state immediately after `LaunchRescue` has read `fileURL`, preserving any
    /// unresolved `deferred` records and avoiding a blind initial overwrite.
    static func initializeDisk(
        fileURL: URL,
        deferred: [RescueSnapshot.WindowRecord],
        alreadyPersisted: [RescueSnapshot.WindowRecord]?
    ) {
        disk.withLock { state in
            state.fileURL = fileURL
            state.scannedFileURL = fileURL
            state.deferred = deferred
            state.lastPersisted = alreadyPersisted
        }
    }

    /// Configures the on-disk rescue file path for an active tiling run (`nil` disables disk
    /// mirroring, e.g. in isolated benchmarks). Preserves existing `deferred` records when `fileURL`
    /// already matched launch rescue.
    static func configure(fileURL: URL?) {
        disk.withLock { state in
            guard state.fileURL != fileURL else { return }
            state.fileURL = fileURL
            if fileURL == nil {
                state.lastPersisted = nil
            } else if state.scannedFileURL != fileURL {
                state.deferred = []
                state.lastPersisted = nil
            }
        }
    }

    /// True when `LaunchRescue` has already read `fileURL` in this process.
    static func hasScanned(fileURL: URL) -> Bool {
        disk.withLock { $0.scannedFileURL == fileURL }
    }

    /// Current startup rescue records awaiting permission, a display, an app, or a Space switch.
    static func deferredRecords() -> [RescueSnapshot.WindowRecord] {
        disk.withLock { $0.deferred }
    }

    /// Replaces unresolved startup rescue records and syncs the merged snapshot to disk.
    static func setDeferred(_ records: [RescueSnapshot.WindowRecord]) {
        syncDisk { $0.deferred = records }
    }

    /// Transfers a deferred record's pre-tiling frame to an active tiling run that discovered the
    /// window directly, removing it from `deferred` and syncing disk.
    static func adoptDeferred(_ id: WindowID) -> Rect? {
        var adopted: Rect?
        syncDisk { state in
            guard let index = state.deferred.firstIndex(where: { $0.id == id }) else { return }
            adopted = state.deferred.remove(at: index).rect
        }
        return adopted
    }

    /// Records the hidden or stranded windows for both the crash signal handler and the on-disk
    /// snapshot.
    static func remember(_ windows: [WindowRecord], slot: Slot, clampTo display: Display? = nil) {
        let signalEntries = windows.compactMap { record -> Entry? in
            let target = display?.clampToVisible(record.original) ?? record.original
            return entry(record.window, target.origin)
        }
        entries.withLock { store in
            switch slot {
            case .hidden: store.hidden = signalEntries
            case .stranded: store.stranded = signalEntries
            }
        }
        let snapshotRecords = windows.map {
            RescueSnapshot.WindowRecord(windowID: $0.window.id, processID: $0.processID, frame: $0.original)
        }
        syncDisk { state in
            switch slot {
            case .hidden: state.hidden = snapshotRecords
            case .stranded: state.stranded = snapshotRecords
            }
        }
    }

    /// Synchronizes any pending difference between in-memory slots and disk immediately.
    static func syncDiskNow() {
        syncDisk { _ in }
    }

    /// Forces the current hidden/stranded/deferred snapshot to disk (for example right before sleep).
    static func flushToDisk() {
        syncDisk(force: true) { _ in }
    }

    private static func syncDisk(force: Bool = false, _ update: (inout DiskState) -> Void) {
        let work: (url: URL, records: [RescueSnapshot.WindowRecord])? = disk.withLock { state in
            update(&state)
            guard let url = state.fileURL else { return nil }
            let merged = combinedRecords(state)
            guard force || merged != state.lastPersisted else { return nil }
            return (url, merged)
        }
        guard let work else { return }
        if CrashRescueStore.save(work.records, to: work.url) {
            disk.withLock { state in
                if state.fileURL == work.url, combinedRecords(state) == work.records {
                    state.lastPersisted = work.records
                }
            }
        }
    }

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
