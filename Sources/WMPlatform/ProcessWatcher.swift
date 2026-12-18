// Queue-confined event/timer scheduler and per-process Accessibility observer lifecycle, debounced
// notification queues, and stall-backoff circuit breaker for `TilingRun`.
//
// `TilingScheduler` decouples collaborator timers and process events from `TilingRun` so every
// follow-up runs asynchronously on the serial queue with zero synchronous `inout` re-entrancy or
// per-call closure bags. `ProcessWatcher` is a queue-confined reference type so live OS handles
// (`DispatchSourceProcess`, `ApplicationObserver`) are never value-copied across collaborators.

import Darwin
import Dispatch
import Foundation
import OSLog
import WMCore

/// Single queue-confined event/timer handle shared by `ProcessWatcher`, `TilingWorld`, and the
/// tiling collaborators so delayed timers and process events route back to `TilingRun`
/// asynchronously without synchronous re-entrancy or nested hook structs.
final class TilingScheduler: @unchecked Sendable {
    enum Timing {
        /// A drag sends a notification for each step. The run waits for a pause this long before
        /// putting the window back, and again while the mouse button is down. An app that applies
        /// a new size late gets the same time before its answer counts as a refusal.
        static let settleDelay: DispatchTimeInterval = .milliseconds(150)
    }

    /// Every asynchronous follow-up handled on `WindowEngine`'s serial queue by `TilingRun`.
    enum Event: Sendable {
        case processNotification(WindowChange, pid_t)
        case reconcileProcess(pid_t)
        case settleProcess(pid_t)
        case retryProcess(pid_t)
        case detachProcess(pid_t)
        case permissionDoubt
        case retryPlacement(WindowID)
        case postGraceFocus(DispatchTime)
        case activationRetry(UInt64)
        case verifyPlacement(UInt64)
        case completeWake(UInt64)
        case activeSpaceChanged(UInt64)
    }

    let queue: DispatchQueue
    private var deliver: (@Sendable (Event) -> Void)?

    init(queue: DispatchQueue) {
        self.queue = queue
    }

    /// Connects `TilingRun`'s queue-confined dispatcher once during `TilingRun.init`.
    func attach(_ deliver: @escaping @Sendable (Event) -> Void) {
        self.deliver = deliver
    }

    /// Drops the dispatcher on `TilingRun.end()` so queued timers fail closed immediately.
    func invalidate() {
        deliver = nil
    }

    /// Delivers an event already executing on `queue` (such as a `DispatchSourceProcess` handler).
    func emitNow(_ event: Event) {
        deliver?(event)
    }

    /// Posts `event` onto the next turn of `queue` (safe to call from Accessibility threads).
    func async(_ event: Event) {
        queue.async { [weak self] in
            self?.deliver?(event)
        }
    }

    /// Schedules `event` on `queue` after `delay`.
    func after(_ delay: DispatchTimeInterval, _ event: Event) {
        at(.now() + delay, event)
    }

    /// Schedules `event` on `queue` at `deadline`.
    func at(_ deadline: DispatchTime, _ event: Event) {
        queue.asyncAfter(deadline: deadline) { [weak self] in
            self?.deliver?(event)
        }
    }
}

/// Watches managed processes for exit and Accessibility notifications on `WindowEngine`'s serial
/// queue, debouncing rapid bursts and backing off stalled apps exponentially so one hung process
/// never blocks other apps.
final class ProcessWatcher {
    enum Timing {
        /// Several notifications arrive for one change (a new window also takes the focus), so
        /// the run waits this long and then looks once.
        static let reconcileDelay: DispatchTimeInterval = .milliseconds(10)
        /// An app that did not answer is left alone for this long, then twice as long after each
        /// further failure, up to the limit: a stopped app must not cost a timeout on every step.
        static let firstRetrySeconds = 0.5
        static let longestRetrySeconds = 5.0
    }

    private struct Watched {
        let application: AccessibleApplication
        /// Used for per-app `[[rules]]` matching and non-PII session replay identity.
        var bundleIdentifier: String?
        /// Fires when the process ends, however it ends. The workspace reports the end of an
        /// app late or, for a helper app, not at all, and the gap must close at once.
        let exit: DispatchSourceProcess
        var observer: ApplicationObserver?
        /// Set while the app does not answer; no message goes to it before this time.
        var silentUntil: DispatchTime?
        /// Consecutive `.stalled` failures driving exponential backoff up to `longestRetrySeconds`.
        var failures = 0
    }

    private let logger: Logger
    private let scheduler: TilingScheduler
    private var applications: [pid_t: Watched] = [:]
    /// Processes awaiting a debounced reconcile; value is true when a focus notification arrived.
    private var pendingReconcile: [pid_t: Bool] = [:]
    /// Deduplicates rapid move/resize notifications per PID until `settleDelay` elapses.
    private var pendingSettle: Set<pid_t> = []

    init(logger: Logger, scheduler: TilingScheduler) {
        self.logger = logger
        self.scheduler = scheduler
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
    func attach(_ application: WindowEngineApplication) -> Bool {
        let processID = application.processID
        if applications[processID] != nil {
            if let bundleID = application.bundleIdentifier {
                applications[processID]?.bundleIdentifier = bundleID
            }
            return false
        }
        let exit = DispatchSource.makeProcessSource(identifier: processID, eventMask: .exit, queue: scheduler.queue)
        exit.setEventHandler { [weak scheduler] in scheduler?.emitNow(.detachProcess(processID)) }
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
    func observe(_ processID: pid_t) {
        guard let watched = applications[processID], watched.observer == nil else { return }
        let handler: ApplicationObserver.Handler = { [weak scheduler] processID, change in
            scheduler?.async(.processNotification(change, processID))
        }
        let observer = attempt(processID) { () throws(AccessibilityFailure) in
            try ApplicationObserver(application: watched.application, handler: handler)
        }
        applications[processID]?.observer = observer
    }

    /// Registers destroy notifications on `window`'s current `AXUIElement` when not yet watched.
    func watchWindow(_ window: AccessibleWindow, processID: pid_t) {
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
    func detach(_ processID: pid_t) -> Bool {
        guard let watched = applications.removeValue(forKey: processID) else { return false }
        watched.observer?.invalidate()
        watched.exit.cancel()
        pendingReconcile.removeValue(forKey: processID)
        pendingSettle.remove(processID)
        return true
    }

    /// Tears down every observer and process-exit source when tiling stops, keeping metadata readable
    /// until final session flushing completes.
    func invalidateAll() {
        clearPendingNotifications()
        for watched in applications.values {
            watched.observer?.invalidate()
            watched.exit.cancel()
        }
    }

    /// Clears every debounced per-app reconcile and geometry-settle flag whenever tiling pauses or stops.
    func clearPendingNotifications() {
        pendingReconcile.removeAll()
        pendingSettle.removeAll()
    }

    /// Coalesces an incoming Accessibility notification for `processID` into a debounced reconcile
    /// or geometry settle timer scheduled directly on `queue`.
    func note(_ change: WindowChange, from processID: pid_t) {
        guard applications[processID] != nil else { return }
        switch change {
        case .windows, .focus:
            let alreadyScheduled = pendingReconcile[processID] != nil
            pendingReconcile[processID] = (pendingReconcile[processID] ?? false) || change == .focus
            guard !alreadyScheduled else { return }
            scheduler.after(Timing.reconcileDelay, .reconcileProcess(processID))
        case .geometry:
            guard pendingSettle.insert(processID).inserted else { return }
            scheduler.after(TilingScheduler.Timing.settleDelay, .settleProcess(processID))
        }
    }

    /// Consumes a pending debounced reconcile entry, returning whether a focus notification arrived.
    func consumePendingReconcile(for processID: pid_t) -> Bool? {
        pendingReconcile.removeValue(forKey: processID)
    }

    func hasPendingSettle(for processID: pid_t) -> Bool {
        pendingSettle.contains(processID)
    }

    func clearPendingSettle(for processID: pid_t) {
        pendingSettle.remove(processID)
    }

    /// Clears an expired stall-backoff timestamp before wake observer reattachment.
    func clearExpiredBackoff(for processID: pid_t, now: DispatchTime) {
        if let until = applications[processID]?.silentUntil, until <= now {
            applications[processID]?.silentUntil = nil
        }
    }

    /// Begins a backoff retry for `processID` once its `silentUntil` window elapses, re-attaching
    /// its observer if needed. Returns `true` when the retry should proceed.
    func beginRetry(for processID: pid_t, now: DispatchTime) -> Bool {
        guard let until = applications[processID]?.silentUntil, until <= now else { return false }
        applications[processID]?.silentUntil = nil
        observe(processID)
        return true
    }

    /// Sends one message, or a few, to an app. Nil when the app is being left alone or the
    /// message failed; the failure is handled here, once, so no caller can forget a case.
    func attempt<Value>(_ processID: pid_t, _ body: () throws(AccessibilityFailure) -> Value) -> Value? {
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
    private func fail(_ failure: AccessibilityFailure, _ processID: pid_t) {
        switch failure {
        case .stalled:
            let failures = (applications[processID]?.failures ?? 0) + 1
            let wait = min(Timing.firstRetrySeconds * pow(2, Double(failures - 1)), Timing.longestRetrySeconds)
            applications[processID]?.failures = failures
            applications[processID]?.silentUntil = .now() + wait
            logger.notice("Application does not answer: pid=\(processID, privacy: .public) attempt=\(failures, privacy: .public) retryAfterSeconds=\(wait, privacy: .public)")
            scheduler.at(.now() + wait, .retryProcess(processID))
        case .denied:
            scheduler.async(.permissionDoubt)
        case .gone:
            // Treat `EPERM` or any non-`ESRCH` result as alive so a live process is never detached.
            if kill(processID, 0) == 0 || errno != ESRCH {
                note(.windows, from: processID)
            } else {
                // A process ID with no process behind it sends no exit event.
                scheduler.async(.detachProcess(processID))
            }
        case let .unsupported(code):
            logger.debug("Window refused a message: pid=\(processID, privacy: .public) code=\(code, privacy: .public)")
        }
    }
}
