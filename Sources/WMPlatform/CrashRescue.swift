import ApplicationServices
import Foundation
import Synchronization
import WMCore

/// Puts hidden windows back when SweetMX dies of a fault, and mirrors the hidden/stranded window
/// list to disk (`CrashRescueStore`) so the next launch restores every window even after `SIGKILL`.
///
/// The signal handler is best-effort by nature: it never allocates, never touches disk, has a
/// 2-second alarm, and never blocks on a held lock. A clean exit, `SIGTERM`, and the off switch
/// restore windows the normal way; `SIGKILL` is recovered on the next launch by `CrashRescueStore`.
enum CrashRescue {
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
        var hidden: [RescueSnapshot.WindowRecord] = []
        var stranded: [RescueSnapshot.WindowRecord] = []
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

    /// Configures the on-disk rescue file path for this process (`nil` disables disk mirroring,
    /// e.g. in isolated benchmarks).
    static func configure(fileURL: URL?) {
        disk.withLock { state in
            if state.fileURL != fileURL {
                state.fileURL = fileURL
                state.lastPersisted = nil
            }
        }
    }

    /// Records the windows the active tiling run currently hides and syncs the on-disk snapshot.
    static func remember(_ windows: [WindowRecord], clampTo display: Display? = nil) {
        let signalEntries = windows.compactMap { record -> Entry? in
            let target = display?.clampToVisible(record.original) ?? record.original
            return entry(record.window, target.origin)
        }
        entries.withLock { $0.hidden = signalEntries }
        let snapshotRecords = windows.map {
            RescueSnapshot.WindowRecord(windowID: $0.window.id, processID: $0.processID, frame: $0.original)
        }
        syncDisk { $0.hidden = snapshotRecords }
    }

    /// Records stranded hidden windows that still need reveal and syncs the on-disk snapshot.
    static func rememberStranded(_ windows: [WindowRecord], clampTo display: Display? = nil) {
        let signalEntries = windows.compactMap { record -> Entry? in
            let target = display?.clampToVisible(record.original) ?? record.original
            return entry(record.window, target.origin)
        }
        entries.withLock { $0.stranded = signalEntries }
        let snapshotRecords = windows.map {
            RescueSnapshot.WindowRecord(windowID: $0.window.id, processID: $0.processID, frame: $0.original)
        }
        syncDisk { $0.stranded = snapshotRecords }
    }

    /// Forces the current hidden/stranded snapshot to disk (for example right before system sleep).
    static func flushToDisk() {
        let pending: (url: URL, records: [RescueSnapshot.WindowRecord])? = disk.withLock { state in
            guard let url = state.fileURL else { return nil }
            return (url, combinedRecords(state))
        }
        guard let pending else { return }
        if CrashRescueStore.save(pending.records, to: pending.url) {
            disk.withLock { state in
                if state.fileURL == pending.url {
                    state.lastPersisted = pending.records
                }
            }
        }
    }

    private static func syncDisk(_ update: (inout DiskState) -> Void) {
        let work: (url: URL, records: [RescueSnapshot.WindowRecord])? = disk.withLock { state in
            update(&state)
            guard let url = state.fileURL else { return nil }
            let merged = combinedRecords(state)
            guard merged != state.lastPersisted else { return nil }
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
