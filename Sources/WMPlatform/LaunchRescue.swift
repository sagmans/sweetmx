// Startup and deferred crash rescue built atop `CrashRescueStore`, `CrashRescue`, and
// `StrandedWindows`.
//
// Separated from `CrashRescueStore` so low-level POSIX snapshot persistence stays decoupled from
// WindowServer ownership checks and Accessibility restoration. All disk mutations route through
// `CrashRescue`, and both launch-time and later deferred retries run through one unified pipeline.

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

        init(
            rescueFileURL: URL,
            isTrusted: @escaping @Sendable () -> Bool,
            queue: DispatchQueue,
            logger: Logger
        ) {
            self.rescueFileURL = rescueFileURL
            self.isTrusted = isTrusted
            self.queue = queue
            self.logger = logger
        }

        init?(configuration: WindowEngine.Configuration, queue: DispatchQueue, logger: Logger) {
            guard let rescueFileURL = configuration.rescueFileURL else { return nil }
            self.init(rescueFileURL: rescueFileURL, isTrusted: configuration.isTrusted, queue: queue, logger: logger)
        }
    }

    private enum Retry {
        static let delay: DispatchTimeInterval = .seconds(5)
        static let limit = 120
    }

    private struct RetryState {
        var isRetrying = false
        var lastDisplay: Display?
    }

    /// Serialized solely to satisfy Swift 6 strict concurrency; all mutations run on `queue`.
    private static let retryState = Mutex(RetryState())

    /// Reads `context.rescueFileURL` once before `CrashRescue` enables live mirroring, seeds
    /// `CrashRescue`, and runs the unified deferred-rescue pipeline.
    static func restoreOnLaunch(context: Context, display: Display?) {
        switch CrashRescueStore.load(from: context.rescueFileURL) {
        case .missing:
            CrashRescue.seedScanned(fileURL: context.rescueFileURL, deferred: [], alreadyPersisted: [])
        case .unsafe:
            context.logger.error("Refused unsafe window rescue snapshot: operation=startup-rescue")
            CrashRescue.markUnsafe(fileURL: context.rescueFileURL)
        case .corrupt:
            context.logger.error("Discarding corrupt window rescue snapshot: operation=startup-rescue")
            CrashRescue.discardOwnedSnapshot(fileURL: context.rescueFileURL)
        case let .valid(records, bootTime):
            if let bootTime, let current = CrashRescueStore.currentBootTime(), bootTime != current {
                context.logger.info("Discarding pre-reboot window rescue snapshot: operation=startup-rescue")
                CrashRescue.discardOwnedSnapshot(fileURL: context.rescueFileURL)
                return
            }
            // Leaving `alreadyPersisted` nil when `records` is empty ensures an empty valid file on
            // disk is cleaned up on sync rather than left behind.
            CrashRescue.seedScanned(
                fileURL: context.rescueFileURL,
                deferred: records,
                alreadyPersisted: records.isEmpty ? nil : records
            )
            rescueDeferred(context: context, display: display, isInitial: true)
        }
    }

    /// Retries any unresolved startup rescue records once Accessibility trust, a connected display,
    /// an unresponsive app, or another macOS Space becomes reachable.
    static func retryDeferred(context: Context, display: Display) {
        if !CrashRescue.hasScanned(fileURL: context.rescueFileURL) {
            restoreOnLaunch(context: context, display: display)
            return
        }
        rescueDeferred(context: context, display: display, isInitial: false)
    }

    /// Unified rescue pipeline shared by `restoreOnLaunch` and `retryDeferred`. Prunes dead
    /// windows, defers safely when permission or display is absent, restores live accessible
    /// windows, commits `stranded` + `deferred` in a single disk sync, and keeps periodic retry
    /// running whenever deferred records remain.
    private static func rescueDeferred(context: Context, display: Display?, isInitial: Bool) {
        if let display {
            retryState.withLock { $0.lastDisplay = display }
        }
        let deferred = CrashRescue.deferredRecords()
        guard !deferred.isEmpty else {
            if isInitial {
                CrashRescue.setDeferred([])
            }
            return
        }
        let liveRecords = deferred.filter { WindowServer.ownerPID(of: $0.id) == $0.processID }
        guard !liveRecords.isEmpty else {
            CrashRescue.setDeferred([])
            return
        }
        guard let display, context.isTrusted() else {
            if isInitial {
                let cause = display == nil ? "no-display" : "permission-missing"
                context.logger.notice("Deferred startup window rescue: cause=\(cause, privacy: .public) windows=\(liveRecords.count, privacy: .public)")
            }
            CrashRescue.setDeferred(liveRecords)
            startDeferredRetryIfNeeded(context: context)
            return
        }
        Accessibility.limitMessageTime()

        let lookup = lookupAccessibleWindows(for: liveRecords)
        let unrestored = StrandedWindows.restore(lookup.entries, clampTo: display)
        StrandedWindows.recordRescue(
            unrestored: unrestored,
            deferred: lookup.pendingRecords,
            display: display,
            retryOn: context.queue
        )
        if !lookup.pendingRecords.isEmpty {
            startDeferredRetryIfNeeded(context: context)
        }

        let remainingCount = lookup.pendingRecords.count + unrestored.count
        let restoredCount = liveRecords.count - remainingCount
        if isInitial || restoredCount > 0 {
            context.logger.info("Window rescue progress: restored=\(restoredCount, privacy: .public) remaining=\(remainingCount, privacy: .public)")
        }
    }

    private static func startDeferredRetryIfNeeded(context: Context) {
        let shouldStart = retryState.withLock { state -> Bool in
            guard !state.isRetrying else { return false }
            state.isRetrying = true
            return true
        }
        guard shouldStart else { return }
        scheduleDeferredRetry(context: context, attempt: 1)
    }

    private static func scheduleDeferredRetry(context: Context, attempt: Int) {
        context.queue.asyncAfter(deadline: .now() + Retry.delay) {
            guard !CrashRescue.deferredRecords().isEmpty else {
                retryState.withLock { $0.isRetrying = false }
                return
            }
            if let display = retryState.withLock(\.lastDisplay) {
                rescueDeferred(context: context, display: display, isInitial: false)
                continueDeferredRetry(context: context, attempt: attempt)
                return
            }
            // Launched with no display (e.g. clamshell closed): hop asynchronously to main without
            // blocking `context.queue` to check whether a display has appeared.
            DispatchQueue.main.async {
                let freshDisplay = MainActor.assumeIsolated { Display.current() }
                context.queue.async {
                    if let freshDisplay {
                        rescueDeferred(context: context, display: freshDisplay, isInitial: false)
                    }
                    continueDeferredRetry(context: context, attempt: attempt)
                }
            }
        }
    }

    private static func continueDeferredRetry(context: Context, attempt: Int) {
        guard !CrashRescue.deferredRecords().isEmpty, attempt < Retry.limit else {
            retryState.withLock { $0.isRetrying = false }
            return
        }
        scheduleDeferredRetry(context: context, attempt: attempt + 1)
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
