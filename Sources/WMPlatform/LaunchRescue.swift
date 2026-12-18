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
        let isScreenLocked: @Sendable () -> Bool
        let queue: DispatchQueue
        let logger: Logger

        init(
            rescueFileURL: URL,
            isTrusted: @escaping @Sendable () -> Bool,
            isScreenLocked: @escaping @Sendable () -> Bool = { WindowServer.isScreenLocked },
            queue: DispatchQueue,
            logger: Logger
        ) {
            self.rescueFileURL = rescueFileURL
            self.isTrusted = isTrusted
            self.isScreenLocked = isScreenLocked
            self.queue = queue
            self.logger = logger
        }

        /// Returns `nil` when `configuration.rescueFileURL` is unset (disk rescue disabled).
        init?(configuration: WindowEngineConfiguration, queue: DispatchQueue, logger: Logger) {
            guard let rescueFileURL = configuration.rescueFileURL else { return nil }
            self.init(
                rescueFileURL: rescueFileURL,
                isTrusted: configuration.isTrusted,
                isScreenLocked: configuration.isScreenLocked,
                queue: queue,
                logger: logger
            )
        }
    }

    /// Tags structured logs so tiling-start preparation and launch-time rescue stay distinct.
    private enum Operation: String {
        case tilingPrepare = "tiling-prepare"
        case startupRescue = "startup-rescue"
    }

    /// Ten-minute retry ceiling (5 s × 120), matching `StrandedWindows.Retry`.
    private enum Retry {
        static let delay: DispatchTimeInterval = .seconds(5)
        static let limit = 120
    }

    /// Prevents overlapping deferred retry timers if multiple events trigger rescue.
    private static let isRetrying = Atomic<Bool>(false)

    /// Reads `context.rescueFileURL` once before tiling starts and seeds `CrashRescue`'s deferred
    /// queue without moving windows onto screen yet, so `TilingRun` can adopt preserved pre-tiling
    /// frames during session replay without flashing hidden windows onto Workspace 1.
    static func prepareForTiling(context: Context) {
        guard !CrashRescue.hasScanned(fileURL: context.rescueFileURL) else { return }
        _ = seedFromDisk(context: context, operation: .tilingPrepare)
    }

    /// Reads `context.rescueFileURL` once before `CrashRescue` enables live mirroring, seeds
    /// `CrashRescue`, and runs the unified deferred-rescue pipeline.
    static func restoreOnLaunch(context: Context, display: Display?) {
        guard seedFromDisk(context: context, operation: .startupRescue) else {
            return
        }
        rescueDeferred(context: context, display: display, isInitial: true)
    }

    /// Loads `context.rescueFileURL`, classifies unsafe/corrupt/pre-reboot outcomes once, filters
    /// dead WindowServer records, and seeds `CrashRescue`. Returns true when live deferred records
    /// were seeded and need rescue.
    private static func seedFromDisk(context: Context, operation: Operation) -> Bool {
        switch CrashRescueStore.load(from: context.rescueFileURL) {
        case .missing:
            CrashRescue.seedScanned(fileURL: context.rescueFileURL, deferred: [])
            return false
        case .unsafe:
            // Never unlink or rewrite an unsafe path; latch it refused for the life of this process.
            context.logger.error("Refused unsafe window rescue snapshot: operation=\(operation.rawValue, privacy: .public)")
            CrashRescue.markUnsafe(fileURL: context.rescueFileURL)
            return false
        case .corrupt:
            context.logger.error("Discarding corrupt window rescue snapshot: operation=\(operation.rawValue, privacy: .public)")
            CrashRescue.discardOwnedSnapshot(fileURL: context.rescueFileURL)
            return false
        case .preReboot:
            context.logger.info("Discarding pre-reboot window rescue snapshot: operation=\(operation.rawValue, privacy: .public)")
            CrashRescue.discardOwnedSnapshot(fileURL: context.rescueFileURL)
            return false
        case let .valid(records):
            let kept = records.filter { WindowServer.ownerPID(of: $0.id) == $0.processID }
            guard !kept.isEmpty else {
                CrashRescue.discardOwnedSnapshot(fileURL: context.rescueFileURL)
                return false
            }
            CrashRescue.seedScanned(fileURL: context.rescueFileURL, deferred: kept, diskRecords: records)
            return true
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
    /// windows, defers safely when permission, display, or an unlocked session is absent, restores
    /// live accessible windows, commits `stranded` + `deferred` in a single disk sync, and keeps
    /// periodic retry running whenever deferred records remain.
    private static func rescueDeferred(context: Context, display: Display?, isInitial: Bool) {
        let deferred = CrashRescue.deferredRecords()
        guard !deferred.isEmpty else { return }
        let liveRecords = deferred.filter { WindowServer.ownerPID(of: $0.id) == $0.processID }
        guard !liveRecords.isEmpty else {
            CrashRescue.setDeferred([])
            return
        }
        guard let display, context.isTrusted(), !context.isScreenLocked() else {
            if isInitial {
                let cause = if display == nil {
                    "no-display"
                } else if !context.isTrusted() {
                    "permission-missing"
                } else {
                    "screen-locked"
                }
                context.logger.notice("Deferred startup window rescue: cause=\(cause, privacy: .public) windows=\(liveRecords.count, privacy: .public)")
            }
            CrashRescue.setDeferred(liveRecords)
            startDeferredRetryIfNeeded(context: context)
            return
        }
        Accessibility.limitMessageTime()

        let lookup = lookupAccessibleWindows(for: liveRecords)
        let unrestored = StrandedWindows.restore(lookup.entries, clampTo: display)
        let stranded = StrandedWindows.recordWithoutPublishing(unrestored, retryOn: context.queue)
        CrashRescue.commitRescue(stranded: stranded, deferred: lookup.pendingRecords, clampTo: display)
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
        guard isRetrying.compareExchange(expected: false, desired: true, ordering: .acquiringAndReleasing).exchanged else {
            return
        }
        scheduleDeferredRetry(context: context, attempt: 1)
    }

    /// Queries fresh display topology on `main` asynchronously before each retry tick so deferred
    /// recovery never clamps against a stale disconnected monitor while tiling is off and still
    /// prunes dead windows when clamshell-closed (`freshDisplay == nil`).
    private static func scheduleDeferredRetry(context: Context, attempt: Int) {
        context.queue.asyncAfter(deadline: .now() + Retry.delay) {
            guard !CrashRescue.deferredRecords().isEmpty else {
                isRetrying.store(false, ordering: .releasing)
                return
            }
            DispatchQueue.main.async {
                // `NSScreen.screens` requires main-actor isolation; hop back to `context.queue` for AX IPC.
                let freshDisplay = MainActor.assumeIsolated { Display.current() }
                context.queue.async {
                    rescueDeferred(context: context, display: freshDisplay, isInitial: false)
                    guard !CrashRescue.deferredRecords().isEmpty, attempt < Retry.limit else {
                        isRetrying.store(false, ordering: .releasing)
                        return
                    }
                    scheduleDeferredRetry(context: context, attempt: attempt + 1)
                }
            }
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
