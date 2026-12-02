// Startup and deferred crash rescue built atop `CrashRescueStore` and `StrandedWindows`.
//
// Separated from `CrashRescueStore` so low-level POSIX snapshot persistence stays decoupled from
// WindowServer ownership checks and Accessibility restoration. Runs before `CrashRescue` enables
// live mirroring so an empty initial state can never unlink an unread `wm-rescue.json`.

import Dispatch
import Foundation
import OSLog
import Synchronization
import WMCore

/// Coordinates next-launch and deferred restoration of windows left hidden by an earlier `SIGKILL`
/// or crash. Every call runs on `WindowEngine`'s serial queue.
enum LaunchRescue {
    /// Dependencies shared across initial rescue, deferred retries, and scheduled follow-ups.
    struct Context: Sendable {
        let rescueFileURL: URL
        let isTrusted: @Sendable () -> Bool
        let queue: DispatchQueue
        let logger: Logger
    }

    private enum Retry {
        static let delay: DispatchTimeInterval = .seconds(5)
        static let limit = 120
    }

    /// Prevents overlapping deferred retry timers if multiple events trigger rescue.
    private static let isRetrying = Atomic<Bool>(false)

    /// Reads `context.rescueFileURL` before `CrashRescue` begins mirroring, restores every live
    /// accessible hidden window onto a connected visible display, retains deferred / stalled /
    /// off-Space records in `CrashRescue`'s deferred slot, and queues failed AX moves in
    /// `StrandedWindows`.
    static func restoreOnLaunch(context: Context, display: Display?) {
        switch CrashRescueStore.load(from: context.rescueFileURL) {
        case .missing:
            CrashRescue.initializeDisk(fileURL: context.rescueFileURL, deferred: [], alreadyPersisted: [])
        case .unsafe:
            // Refuse to read, modify, or unlink an unsafe directory or file.
            context.logger.error("Refused unsafe window rescue snapshot: operation=startup-rescue")
            CrashRescue.initializeDisk(fileURL: context.rescueFileURL, deferred: [], alreadyPersisted: nil)
        case .corrupt:
            context.logger.error("Discarding corrupt window rescue snapshot: operation=startup-rescue")
            _ = CrashRescueStore.remove(at: context.rescueFileURL)
            CrashRescue.initializeDisk(fileURL: context.rescueFileURL, deferred: [], alreadyPersisted: [])
        case let .valid(records):
            restoreLoaded(records, context: context, display: display)
        }
    }

    /// Retries any unresolved startup rescue records once Accessibility trust, a connected display,
    /// an unresponsive app, or another macOS Space becomes reachable. If launch ran before a display
    /// existed (e.g. clamshell closed), loads `context.rescueFileURL` on demand first.
    static func retryDeferred(context: Context, display: Display) {
        if !CrashRescue.hasScanned(fileURL: context.rescueFileURL) {
            restoreOnLaunch(context: context, display: display)
            return
        }
        let deferred = CrashRescue.deferredRecords()
        guard !deferred.isEmpty else { return }
        let liveRecords = deferred.filter { WindowServer.ownerPID(of: $0.id) == $0.processID }
        guard !liveRecords.isEmpty else {
            CrashRescue.setDeferred([])
            return
        }
        guard context.isTrusted() else {
            CrashRescue.setDeferred(liveRecords)
            return
        }
        Accessibility.limitMessageTime()
        let lookup = lookupAccessibleWindows(for: liveRecords)
        let unrestored = StrandedWindows.restore(lookup.entries, clampTo: display)
        StrandedWindows.add(unrestored, display: display, retryOn: context.queue)
        CrashRescue.setDeferred(lookup.pendingRecords)
        let remaining = lookup.pendingRecords.count + unrestored.count
        let restored = liveRecords.count - remaining
        if restored > 0 {
            context.logger.info("Deferred window rescue progress: restored=\(restored, privacy: .public) remaining=\(remaining, privacy: .public)")
        }
    }

    private static func restoreLoaded(
        _ records: [RescueSnapshot.WindowRecord],
        context: Context,
        display: Display?
    ) {
        let liveRecords = records.filter { WindowServer.ownerPID(of: $0.id) == $0.processID }
        guard !liveRecords.isEmpty else {
            CrashRescue.initializeDisk(fileURL: context.rescueFileURL, deferred: [], alreadyPersisted: records)
            CrashRescue.syncDiskNow()
            return
        }
        guard let display, context.isTrusted() else {
            let cause = display == nil ? "no-display" : "permission-missing"
            context.logger.notice("Deferred startup window rescue: cause=\(cause, privacy: .public) windows=\(liveRecords.count, privacy: .public)")
            CrashRescue.initializeDisk(fileURL: context.rescueFileURL, deferred: liveRecords, alreadyPersisted: records)
            CrashRescue.syncDiskNow()
            return
        }
        Accessibility.limitMessageTime()

        let lookup = lookupAccessibleWindows(for: liveRecords)
        let unrestored = StrandedWindows.restore(lookup.entries, clampTo: display)
        // Seed `CrashRescue` before `StrandedWindows.add` so `publish()` merges `pendingRecords`
        // and `unrestored` atomically into one on-disk snapshot instead of dropping either set.
        CrashRescue.initializeDisk(fileURL: context.rescueFileURL, deferred: lookup.pendingRecords, alreadyPersisted: records)
        StrandedWindows.updateDisplay(display)
        StrandedWindows.add(unrestored, display: display, retryOn: context.queue)
        CrashRescue.syncDiskNow()
        if !lookup.pendingRecords.isEmpty, isRetrying.compareExchange(expected: false, desired: true, ordering: .acquiringAndReleasing).exchanged {
            scheduleDeferredRetry(context: context, fallbackDisplay: display, attempt: 1)
        }

        let remainingCount = lookup.pendingRecords.count + unrestored.count
        let restoredCount = liveRecords.count - remainingCount
        context.logger.info("Startup window rescue completed: restored=\(restoredCount, privacy: .public) remaining=\(remainingCount, privacy: .public)")
    }

    private static func scheduleDeferredRetry(context: Context, fallbackDisplay: Display, attempt: Int) {
        context.queue.asyncAfter(deadline: .now() + Retry.delay) {
            guard !CrashRescue.deferredRecords().isEmpty else {
                isRetrying.store(false, ordering: .releasing)
                return
            }
            let display = StrandedWindows.currentDisplay ?? fallbackDisplay
            retryDeferred(context: context, display: display)
            guard !CrashRescue.deferredRecords().isEmpty, attempt < Retry.limit else {
                isRetrying.store(false, ordering: .releasing)
                return
            }
            scheduleDeferredRetry(context: context, fallbackDisplay: display, attempt: attempt + 1)
        }
    }

    /// Resolves live rescue records to Accessibility elements without pre-clamping `original`, so
    /// `StrandedWindows.restore` always clamps against the latest connected display geometry. Any
    /// live window whose app stalled or that lives on another macOS Space stays in `pendingRecords`
    /// rather than being silently dropped.
    private static func lookupAccessibleWindows(
        for records: [RescueSnapshot.WindowRecord]
    ) -> (entries: [StrandedWindows.Entry], pendingRecords: [RescueSnapshot.WindowRecord]) {
        let grouped = Dictionary(grouping: records, by: \.processID)
        var entries: [StrandedWindows.Entry] = []
        var pendingRecords: [RescueSnapshot.WindowRecord] = []

        for processID in grouped.keys.sorted() {
            guard let pidRecords = grouped[processID] else { continue }
            let application = AccessibleApplication(processID: processID)
            let windows: [AccessibleWindow]
            do {
                windows = try application.windows()
            } catch .stalled, .denied {
                pendingRecords.append(contentsOf: pidRecords)
                continue
            } catch {
                // Re-check WindowServer before dropping: an unsupported error on a hidden/protected
                // app should still keep live records pending rather than losing them.
                pendingRecords.append(contentsOf: pidRecords.filter { WindowServer.ownerPID(of: $0.id) == $0.processID })
                continue
            }
            let byID = Dictionary(windows.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            for record in pidRecords {
                if let accessible = byID[record.id] {
                    entries.append(StrandedWindows.Entry(
                        window: accessible,
                        processID: record.processID,
                        original: record.rect,
                        needsReveal: true
                    ))
                } else if WindowServer.ownerPID(of: record.id) == record.processID {
                    // Still alive in WindowServer (e.g. another macOS Space, hidden app, or locked
                    // screen): keep deferred instead of claiming it was restored.
                    pendingRecords.append(record)
                }
            }
        }
        return (entries, pendingRecords)
    }
}
