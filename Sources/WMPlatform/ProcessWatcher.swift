// Per-process Accessibility observer lifecycle, debounced notification queues, and stall-backoff
// circuit breaker for `TilingRun`.
//
// Owns `applications`, `pendingReconcile`, and `pendingSettle` privately so every Accessibility
// IPC failure passes through one circuit-breaker state machine without referencing `TilingRun`.

import Darwin
import Dispatch
import Foundation
import OSLog
import WMCore

/// Watches managed processes for exit and Accessibility notifications, debouncing rapid bursts and
/// backing off stalled apps exponentially so one hung process never blocks other apps.
struct ProcessWatcher {
    enum Timing {
        /// Several notifications arrive for one change (a new window also takes the focus), so
        /// the run waits this long and then looks once.
        static let reconcileDelay: DispatchTimeInterval = .milliseconds(10)
        /// An app that did not answer is left alone for this long, then twice as long after each
        /// further failure, up to the limit: a stopped app must not cost a timeout on every step.
        static let firstRetrySeconds = 0.5
        static let longestRetrySeconds = 5.0
    }

    /// Asynchronous follow-ups requested by process exit sources, observers, or AX failures.
    enum SideEffect: Sendable {
        case notification(WindowChange, pid_t)
        case scheduleReconcile(pid_t)
        case scheduleSettle(pid_t)
        case scheduleRetry(pid_t, after: Double)
        case permissionDoubt
        case processExited(pid_t)
        case scheduleDetach(pid_t)
    }

    private struct Watched {
        let application: AccessibleApplication
        var bundleIdentifier: String?
        /// Fires when the process ends, however it ends. The workspace reports the end of an
        /// app late or, for a helper app, not at all, and the gap must close at once.
        let exit: DispatchSourceProcess
        var observer: ApplicationObserver?
        /// Set while the app does not answer; no message goes to it before this time.
        var silentUntil: DispatchTime?
        var failures = 0
    }

    private let queue: DispatchQueue
    private let logger: Logger
    private var emit: (@Sendable (SideEffect) -> Void)?
    private var applications: [pid_t: Watched] = [:]
    /// Processes awaiting a debounced reconcile; value is true when a focus notification arrived.
    private var pendingReconcile: [pid_t: Bool] = [:]
    private var pendingSettle: Set<pid_t> = []

    init(queue: DispatchQueue, logger: Logger) {
        self.queue = queue
        self.logger = logger
    }

    /// Binds the coordinator callback once before any app attaches.
    mutating func bind(_ emit: @escaping @Sendable (SideEffect) -> Void) {
        self.emit = emit
    }

    var watchedProcessIDs: [pid_t] {
        applications.keys.sorted()
    }

    func contains(_ processID: pid_t) -> Bool {
        applications[processID] != nil
    }

    func application(for processID: pid_t) -> AccessibleApplication? {
        applications[processID]?.application
    }

    func bundleIdentifier(for processID: pid_t) -> String? {
        applications[processID]?.bundleIdentifier
    }

    func needsObserver(_ processID: pid_t) -> Bool {
        guard let watched = applications[processID] else { return false }
        return watched.observer == nil
    }

    func isAnswering(_ processID: pid_t, now: DispatchTime = .now()) -> Bool {
        guard let watched = applications[processID] else { return false }
        return watched.silentUntil.map { $0 <= now } ?? true
    }

    func appRule(for processID: pid_t, rules: AppRuleTable) -> AppRuleAction? {
        rules.action(forBundleID: applications[processID]?.bundleIdentifier)
    }

    func appIdentity(for processID: pid_t) -> AppIdentity {
        AppIdentity(bundleIdentifier: applications[processID]?.bundleIdentifier, processID: processID)
    }

    /// Registers process-exit monitoring for `application`. Returns `true` when newly attached so
    /// the caller attaches an Accessibility observer when active and unlocked.
    @discardableResult
    mutating func attach(_ application: WindowEngineApplication) -> Bool {
        let processID = application.processID
        if applications[processID] != nil {
            if let bundleID = application.bundleIdentifier {
                applications[processID]?.bundleIdentifier = bundleID
            }
            return false
        }
        let emit = emit
        let exit = DispatchSource.makeProcessSource(identifier: processID, eventMask: .exit, queue: queue)
        exit.setEventHandler { emit?(.processExited(processID)) }
        exit.resume()
        applications[processID] = Watched(
            application: AccessibleApplication(processID: processID),
            bundleIdentifier: application.bundleIdentifier,
            exit: exit
        )
        return true
    }

    /// Attaches an `ApplicationObserver` for `processID`; a starting app often does not answer yet,
    /// in which case `fail` schedules an exponential retry. Caller must verify active-unlocked state.
    mutating func observe(_ processID: pid_t) {
        guard let watched = applications[processID], watched.observer == nil else { return }
        let emit = emit
        let queue = queue
        let handler: ApplicationObserver.Handler = { processID, change in
            queue.async { emit?(.notification(change, processID)) }
        }
        let observer = attempt(processID) { () throws(AccessibilityFailure) in
            try ApplicationObserver(application: watched.application, handler: handler)
        }
        applications[processID]?.observer = observer
    }

    /// Registers destroy notifications on `window`'s current `AXUIElement` when not yet watched.
    mutating func watchWindow(_ window: AccessibleWindow, processID: pid_t) {
        guard let observer = applications[processID]?.observer, !observer.isWatching(window) else { return }
        _ = attempt(processID) { () throws(AccessibilityFailure) in
            try observer.watch(window)
        }
    }

    /// Drops cached destroy-notification tracking for a closed window.
    func forgetWindow(_ id: WindowID, for processID: pid_t) {
        applications[processID]?.observer?.forget(id)
    }

    /// Tears down observer and exit monitoring for `processID`. Returns `true` if previously watched.
    @discardableResult
    mutating func detach(_ processID: pid_t) -> Bool {
        guard let watched = applications.removeValue(forKey: processID) else { return false }
        watched.observer?.invalidate()
        watched.exit.cancel()
        pendingReconcile.removeValue(forKey: processID)
        pendingSettle.remove(processID)
        return true
    }

    /// Tears down every observer and process-exit source when tiling stops.
    mutating func invalidateAll() {
        clearPendingNotifications()
        for watched in applications.values {
            watched.observer?.invalidate()
            watched.exit.cancel()
        }
    }

    /// Clears every debounced per-app reconcile and geometry-settle flag whenever tiling pauses or stops.
    mutating func clearPendingNotifications() {
        pendingReconcile.removeAll()
        pendingSettle.removeAll()
    }

    /// Coalesces an incoming Accessibility notification for `processID` into a debounced reconcile
    /// or geometry settle.
    mutating func note(_ change: WindowChange, from processID: pid_t) {
        guard applications[processID] != nil else { return }
        switch change {
        case .windows, .focus:
            let alreadyScheduled = pendingReconcile[processID] != nil
            pendingReconcile[processID] = (pendingReconcile[processID] ?? false) || change == .focus
            guard !alreadyScheduled else { return }
            emit?(.scheduleReconcile(processID))
        case .geometry:
            guard pendingSettle.insert(processID).inserted else { return }
            emit?(.scheduleSettle(processID))
        }
    }

    /// Consumes a pending debounced reconcile entry, returning whether a focus notification arrived.
    mutating func consumePendingReconcile(for processID: pid_t) -> Bool? {
        pendingReconcile.removeValue(forKey: processID)
    }

    func hasPendingSettle(for processID: pid_t) -> Bool {
        pendingSettle.contains(processID)
    }

    mutating func clearPendingSettle(for processID: pid_t) {
        pendingSettle.remove(processID)
    }

    /// Clears an expired stall-backoff timestamp before wake observer reattachment.
    mutating func clearExpiredBackoff(for processID: pid_t, now: DispatchTime) {
        if let until = applications[processID]?.silentUntil, until <= now {
            applications[processID]?.silentUntil = nil
        }
    }

    /// Begins a backoff retry for `processID` once its `silentUntil` window elapses, re-attaching
    /// its observer if needed. Returns `true` when the retry should proceed.
    mutating func beginRetry(for processID: pid_t, now: DispatchTime) -> Bool {
        guard let until = applications[processID]?.silentUntil, until <= now else { return false }
        applications[processID]?.silentUntil = nil
        observe(processID)
        return true
    }

    /// Sends one message, or a few, to an app. Nil when the app is being left alone or the
    /// message failed; the failure is handled here, once, so no caller can forget a case.
    mutating func attempt<Value>(_ processID: pid_t, _ body: () throws(AccessibilityFailure) -> Value) -> Value? {
        guard isAnswering(processID) else { return nil }
        do {
            let value = try body()
            applications[processID]?.failures = 0
            return value
        } catch {
            fail(error, processID)
            return nil
        }
    }

    /// Decides what a failed message means. Whatever ends the run or removes an app is scheduled
    /// asynchronously on the queue so the windows a caller still holds never change mid-step.
    private mutating func fail(_ failure: AccessibilityFailure, _ processID: pid_t) {
        switch failure {
        case .stalled:
            let failures = (applications[processID]?.failures ?? 0) + 1
            let wait = min(Timing.firstRetrySeconds * pow(2, Double(failures - 1)), Timing.longestRetrySeconds)
            applications[processID]?.failures = failures
            applications[processID]?.silentUntil = .now() + wait
            logger.notice("Application does not answer: pid=\(processID, privacy: .public) attempt=\(failures, privacy: .public) retryAfterSeconds=\(wait, privacy: .public)")
            emit?(.scheduleRetry(processID, after: wait))
        case .denied:
            emit?(.permissionDoubt)
        case .gone:
            if kill(processID, 0) == 0 || errno != ESRCH {
                note(.windows, from: processID)
            } else {
                // A process ID with no process behind it sends no exit event.
                emit?(.scheduleDetach(processID))
            }
        case let .unsupported(code):
            logger.debug("Window refused a message: pid=\(processID, privacy: .public) code=\(code, privacy: .public)")
        }
    }
}
