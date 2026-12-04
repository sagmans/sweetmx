// App watching, sleep/wake settling, display updates, live config updates, and command dispatch
// for `TilingRun`. Kept apart from core effect application and window reconciliation so each file
// stays small and every AX-emitting entry point shares one `phase.isActive` gate.

import AppKit
import OSLog
import WMCore

extension TilingRun {
    // MARK: - Apps & Observers

    /// An app started, was hidden, was shown, or (when `activated` is true) became frontmost.
    func applicationChanged(_ application: WindowEngine.Application, activated: Bool = false) {
        guard !phase.isStopped else { return }
        guard manages(application) else {
            // An unmanaged app taking focus supersedes any in-flight managed activation retry.
            if activated {
                clearPendingActivation()
            }
            return
        }
        attach(application)
        guard phase.isActive else { return }
        if activated,
           pendingActivationPID != application.processID,
           !focusTracker.isProcessSuppressed(application.processID, now: .now())
        {
            clearPendingActivation()
        }
        observe(application.processID)
        reconcile([application.processID], trigger: activated ? .explicit(application.processID) : .passive)
    }

    func attach(_ application: WindowEngine.Application) {
        let processID = application.processID
        if applications[processID] != nil {
            if let bundleID = application.bundleIdentifier {
                applications[processID]?.bundleIdentifier = bundleID
            }
            return
        }
        let exit = DispatchSource.makeProcessSource(identifier: processID, eventMask: .exit, queue: queue)
        exit.setEventHandler { [weak self] in self?.detach(processID) }
        exit.resume()
        applications[processID] = Watched(
            application: AccessibleApplication(processID: processID),
            bundleIdentifier: application.bundleIdentifier,
            exit: exit
        )
        if phase.isActive {
            observe(processID)
        }
    }

    /// A starting app often does not answer yet; `fail` then schedules the next try.
    func observe(_ processID: pid_t) {
        guard phase.isActive, let watched = applications[processID], watched.observer == nil else { return }
        let handler: ApplicationObserver.Handler = { [weak self, queue] processID, change in
            queue.async { [weak self] in self?.note(change, from: processID) }
        }
        let observer = attempt(processID) { () throws(AccessibilityFailure) in
            try ApplicationObserver(application: watched.application, handler: handler)
        }
        applications[processID]?.observer = observer
    }

    /// Clears every debounced per-app reconcile, geometry-settle, and activation-retry flag
    /// whenever tiling pauses or stops so no timer fired outside `.active` can leave a PID wedged.
    func clearPendingNotifications() {
        pendingReconcile.removeAll()
        pendingSettle.removeAll()
        clearPendingActivation()
    }

    /// The app is gone: its windows leave the layout and the others take the room. While sleeping
    /// or wake-settling, updates model state and crash rescue without emitting Accessibility calls.
    func detach(_ processID: pid_t) {
        guard !phase.isStopped, let watched = applications.removeValue(forKey: processID) else { return }
        watched.observer?.invalidate()
        watched.exit.cancel()
        pendingReconcile.removeValue(forKey: processID)
        pendingSettle.remove(processID)
        if pendingActivationPID == processID {
            clearPendingActivation()
        }
        focusTracker.forget(processID: processID)
        let inputs = windows(of: processID).compactMap(drop)
        if phase.isActive {
            step(inputs, raise: false)
            followSystemFocus(trigger: .passive)
        } else {
            for input in inputs {
                state = reduce(state, input).state
            }
            publishCrashRescue()
            scheduleSessionSave()
        }
    }

    func note(_ change: WindowChange, from processID: pid_t) {
        guard phase.isActive, applications[processID] != nil else { return }
        switch change {
        case .windows, .focus:
            let alreadyScheduled = pendingReconcile[processID] != nil
            pendingReconcile[processID] = (pendingReconcile[processID] ?? false) || change == .focus
            guard !alreadyScheduled else { return }
            later(.now() + Timing.reconcileDelay) { run in
                // Always consume the scheduled flag before checking `phase.isActive` so a timer
                // firing during sleep/wake can never leave `processID` wedged.
                guard let sawFocus = run.pendingReconcile.removeValue(forKey: processID), run.phase.isActive else { return }
                run.reconcile([processID], trigger: sawFocus ? .explicit(processID) : .passive)
            }
        case .geometry:
            guard pendingSettle.insert(processID).inserted else { return }
            settleLater(processID)
        }
    }

    func windows(of processID: pid_t) -> [WindowID] {
        tracked.filter { $0.value.processID == processID }.keys.sorted()
    }

    func appRule(for processID: pid_t) -> AppRuleAction? {
        configuration.rules.action(forBundleID: applications[processID]?.bundleIdentifier)
    }

    // MARK: - Messages to apps

    func isAnswering(_ processID: pid_t) -> Bool {
        guard let watched = applications[processID] else { return false }
        return watched.silentUntil.map { $0 <= .now() } ?? true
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

    /// `attempt` for a window the run holds.
    func attempt<Value>(on id: WindowID, _ body: (AccessibleWindow) throws(AccessibilityFailure) -> Value) -> Value? {
        guard let tracked = tracked[id] else { return nil }
        return attempt(tracked.processID) { () throws(AccessibilityFailure) in try body(tracked.window) }
    }

    /// Decides what a failed message means. Whatever ends the run or removes an app is done
    /// later, on the queue: the caller is in the middle of a step, and the windows it still
    /// holds must not change under it.
    private func fail(_ failure: AccessibilityFailure, _ processID: pid_t) {
        switch failure {
        case .stalled:
            let failures = (applications[processID]?.failures ?? 0) + 1
            let wait = min(Timing.firstRetrySeconds * pow(2, Double(failures - 1)), Timing.longestRetrySeconds)
            applications[processID]?.failures = failures
            applications[processID]?.silentUntil = .now() + wait
            logger.notice("Application does not answer: pid=\(processID, privacy: .public) attempt=\(failures, privacy: .public) retryAfterSeconds=\(wait, privacy: .public)")
            later(.now() + wait) { $0.retry(processID) }
        case .denied:
            later(.now()) { $0.onPermissionDoubt() }
        case .gone:
            if kill(processID, 0) == 0 || errno != ESRCH {
                note(.windows, from: processID)
            } else {
                // A process ID with no process behind it sends no exit event.
                later(.now()) { $0.detach(processID) }
            }
        case let .unsupported(code):
            logger.debug("Window refused a message: pid=\(processID, privacy: .public) code=\(code, privacy: .public)")
        }
    }

    /// The app may answer again: look at its windows, and give each one the frame it missed.
    /// Carries an unexpired explicit activation through backoff so a transient stall while
    /// handling an external link or app switch still reveals the target workspace once settled.
    private func retry(_ processID: pid_t) {
        let now = DispatchTime.now()
        guard phase.isActive, let until = applications[processID]?.silentUntil, until <= now else { return }
        applications[processID]?.silentUntil = nil
        observe(processID)
        var trigger: FocusTracker.Trigger = .passive
        if pendingActivationPID == processID {
            if pendingActivationDeadline > now {
                trigger = .explicit(processID)
            } else {
                clearPendingActivation()
            }
        }
        reconcile([processID], trigger: trigger)
        guard isAnswering(processID) else { return }
        replace(windows(of: processID))
    }

    // MARK: - Sleep, Wake, Displays & Spaces

    /// Pauses layout churn while the Mac or its displays sleep so temporary monitor drops never
    /// scramble workspaces or trigger Accessibility timeout cascades.
    func willSleep() {
        guard !phase.isStopped else { return }
        if case .sleeping = phase {
            return
        }
        phase = .sleeping(pendingDisplay: phase.pendingDisplay)
        clearPendingNotifications()
        CrashRescue.flushToDisk()
        flushSession()
        logger.info("Window tiling paused for sleep: operation=sleep windows=\(self.tracked.count, privacy: .public)")
    }

    /// Enters wake settling after sleep/unlock so external displays finish re-enumerating before
    /// frames are re-applied. Layout remains paused through `Timing.wakeSettleDelay`, coalescing
    /// any display-parameter changes into `phase`'s single `pendingDisplay`.
    func didWake(display: Display?) {
        guard !phase.isStopped else { return }
        let latestDisplay = display ?? phase.pendingDisplay
        nextWakeGeneration &+= 1
        let generation = nextWakeGeneration
        phase = .waking(generation: generation, pendingDisplay: latestDisplay)
        clearPendingNotifications()
        later(.now() + Timing.wakeSettleDelay) { run in
            run.completeWake(generation: generation)
        }
    }

    private func completeWake(generation: UInt64) {
        guard case let .waking(currentGeneration, pendingDisplay) = phase, currentGeneration == generation else { return }
        phase = .active
        clearPendingNotifications()
        reattachObserversAfterWake()
        var wakeInputs: [Input] = []
        if let display = pendingDisplay, display != configuration.display {
            configuration.display = display
            StrandedWindows.updateDisplay(display)
            wakeInputs.append(.event(.displaysChanged(display.screens)))
        }
        if configuration.gaps != state.gaps {
            wakeInputs.append(.event(.gapsChanged(configuration.gaps)))
        }
        if !wakeInputs.isEmpty {
            step(wakeInputs, raise: false)
        }
        retryDeferredRescue()
        reconcile(applications.keys.sorted())
        replace(managedWindowIDs)
        logger.info("Window tiling resumed after wake: operation=wake displays=\(self.configuration.display.monitors.count, privacy: .public) windows=\(self.tracked.count, privacy: .public)")
    }

    /// Re-attaches observers for apps whose backoff expired or failed before sleep.
    private func reattachObserversAfterWake() {
        let now = DispatchTime.now()
        for processID in applications.keys.sorted() {
            if let until = applications[processID]?.silentUntil, until <= now {
                applications[processID]?.silentUntil = nil
            }
            if applications[processID]?.observer == nil {
                observe(processID)
            }
        }
    }

    /// Reconciles after a macOS Space switch (entering or exiting a native full-screen Space).
    func activeSpaceChanged() {
        guard phase.isActive else { return }
        spaceChangeGeneration &+= 1
        let generation = spaceChangeGeneration
        later(.now() + Timing.spaceChangeDelay) { run in
            guard run.spaceChangeGeneration == generation, run.phase.isActive else { return }
            run.retryDeferredRescue()
            run.reconcile(run.applications.keys.sorted())
        }
    }

    func moveTo(_ display: Display) {
        switch phase {
        case .stopped:
            return
        case .sleeping:
            phase = .sleeping(pendingDisplay: display)
        case let .waking(generation, _):
            phase = .waking(generation: generation, pendingDisplay: display)
        case .active:
            applyDisplayUpdate(display)
        }
    }

    private func applyDisplayUpdate(_ display: Display) {
        let previousIDs = Set(configuration.display.monitors.map(\.id))
        let previousCorners = configuration.display.hidingCorners
        let nextIDs = Set(display.monitors.map(\.id))
        configuration.display = display
        StrandedWindows.updateDisplay(display)
        retryDeferredRescue()
        step([.event(.displaysChanged(display.screens))], raise: false)
        if previousIDs != nextIDs {
            replace(managedWindowIDs)
        } else if previousCorners != display.hidingCorners {
            let hiddenIDs = tracked.filter { $0.value.placement == .hidden }.keys.sorted()
            replace(hiddenIDs)
        }
    }

    private func retryDeferredRescue() {
        guard let context = LaunchRescue.Context(configuration: configuration, queue: queue, logger: logger) else { return }
        LaunchRescue.retryDeferred(context: context, display: configuration.display)
    }

    // MARK: - Live Config, Commands & Focus

    /// Applies updated gap spacing from a reloaded config (immediately when active, or on wake).
    func setGaps(_ gaps: Gaps) {
        configuration.gaps = gaps
        guard phase.isActive else { return }
        step([.event(.gapsChanged(gaps))], raise: false)
    }

    /// Applies updated per-app rules from a reloaded config (immediately when active, or on wake).
    func setRules(_ rules: AppRuleTable) {
        configuration.rules = rules
        guard phase.isActive else { return }
        reconcile(applications.keys.sorted())
    }

    func perform(_ command: Command) {
        guard phase.isActive else { return }
        clearPendingActivation()
        preservingEmptyStartupSession = false
        step([.command(command)], raise: true)
    }

    /// Switches to the workspace holding a live managed window of `processIDs` and focuses it.
    /// Returns `false` when no matching process owns a live, answering, non-floating window or
    /// raising fails, so App Search falls back to launching or activating via NSWorkspace.
    func focusApplication(processIDs: Set<pid_t>) -> Bool {
        guard phase.isActive else { return false }
        clearPendingActivation()
        let candidates = managedCandidates(matching: nil, in: processIDs)
        guard let target = state.preferredWindow(among: candidates) else { return false }
        let outgoing = state.currentWorkspace.focusedWindow
        if outgoing != target {
            step([.event(.focused(target))], raise: false)
        }
        return raiseAndTrack(target, outgoing: outgoing)
    }

    /// The model follows the window that has the keyboard, switching workspaces or widening zoom
    /// when an external activation brings a managed window forward while avoiding bounce-backs
    /// caused by SweetMX's own workspace switches.
    func followSystemFocus(trigger: FocusTracker.Trigger) {
        guard phase.isActive else { return }
        let currentFocus = state.currentWorkspace.focusedWindow
        let frontmostPID = AccessibleApplication.focusedProcess()
        if let expectedPID = trigger.processID, frontmostPID != expectedPID {
            // Do not let a trailing focus event from an outgoing app overwrite an activation retry
            // already tracking the process macOS reports as frontmost.
            if frontmostPID == nil || pendingActivationPID != frontmostPID {
                deferActivationFollow(for: expectedPID)
            }
            return
        }
        guard let processID = frontmostPID else { return }
        guard let watched = applications[processID] else {
            clearPendingActivation()
            focusTracker.noteUnmanagedFocus(currentFocus: currentFocus)
            return
        }
        let isExplicit = trigger.processID != nil
        let allowFallback = isExplicit && isFallbackReady(for: processID)
        guard let focusedResult = attempt(processID, { () throws(AccessibilityFailure) -> WindowID? in
            try activeWindow(for: processID, application: watched.application, allowFallback: allowFallback)
        }) else {
            // Preserve an explicit activation while the app is stalled or in backoff so `retry(_:)`
            // recovers once Accessibility answers again.
            if isExplicit, !isAnswering(processID) {
                deferActivationFollow(for: processID)
            }
            return
        }
        guard let focused = resolveFocusCandidate(focusedResult, for: processID, isExplicit: isExplicit, allowFallback: allowFallback) else {
            return
        }
        applyResolvedFocus(focused, processID: processID, currentFocus: currentFocus, trigger: trigger)
    }

    private func isFallbackReady(for processID: pid_t) -> Bool {
        !pendingActivationTimerArmed
            && pendingActivationPID == processID
            && pendingActivationAttempt >= Timing.activationRetryLimit
    }

    /// Reads the app's focused/main window, and when `allowFallback` is enabled on the final
    /// activation probe falls back to the frontmost live managed window in Accessibility z-order.
    private func activeWindow(
        for processID: pid_t,
        application: AccessibleApplication,
        allowFallback: Bool
    ) throws(AccessibilityFailure) -> WindowID? {
        if let id = try application.focusedWindow() {
            return id
        }
        guard allowFallback else { return nil }
        for window in try application.windows() {
            if let known = tracked[window.id],
               known.processID == processID,
               known.placement.isManagedInTree,
               WindowServer.ownerPID(of: window.id) == processID
            {
                return window.id
            }
        }
        return nil
    }

    /// Resolves a focus check result, deferring short retries when an explicitly activated app has
    /// live managed windows yet reported neither focused nor main window, and falling back to
    /// `WMState.preferredWindow` if Accessibility listed no windows on the final attempt.
    private func resolveFocusCandidate(
        _ reported: WindowID?,
        for processID: pid_t,
        isExplicit: Bool,
        allowFallback: Bool
    ) -> WindowID? {
        if let reported {
            return reported
        }
        if isExplicit {
            let candidates = managedCandidates(matching: processID, in: nil)
            if !candidates.isEmpty {
                if allowFallback {
                    return state.preferredWindow(among: candidates)
                }
                deferActivationFollow(for: processID)
                return nil
            }
        }
        if pendingActivationPID == processID {
            clearPendingActivation()
        }
        focusTracker.noteUnmanagedFocus(currentFocus: state.currentWorkspace.focusedWindow)
        return nil
    }

    private func applyResolvedFocus(
        _ focused: WindowID,
        processID: pid_t,
        currentFocus: WindowID?,
        trigger: FocusTracker.Trigger
    ) {
        let clearsPending = pendingActivationPID == processID || trigger.matches(processID)
        guard let known = tracked[focused], known.placement.isManagedInTree else {
            if clearsPending {
                clearPendingActivation()
            }
            focusTracker.noteUnmanagedFocus(currentFocus: currentFocus)
            return
        }
        let wasHidden = known.placement == .hidden
        let ref = FocusTracker.WindowRef(window: focused, processID: known.processID)
        switch focusTracker.decide(
            ref,
            isHidden: wasHidden,
            currentFocus: currentFocus,
            trigger: trigger,
            canRestore: !WindowServer.isDragging
        ) {
        case .ignore:
            if clearsPending {
                clearPendingActivation()
            }
        case .follow:
            clearPendingActivation()
            step([.event(.focused(focused))], raise: false)
            if wasHidden {
                // Hidden windows revealed by external activation need an explicit raise for z-order
                // plus outgoing suppression so late echoes from the departing app cannot bounce back.
                raiseAndTrack(focused, outgoing: currentFocus, awaitingArrival: false)
            }
        case let .restore(target):
            if clearsPending {
                clearPendingActivation()
            }
            guard let targetRef = windowRef(for: target),
                  attempt(on: target, { window throws(AccessibilityFailure) in try window.raise() }) != nil
            else { return }
            focusTracker.noteBounceRestored(targetRef)
        }
    }

    private func managedCandidates(matching processID: pid_t?, in processIDs: Set<pid_t>?) -> Set<WindowID> {
        Set(tracked.compactMap { id, known -> WindowID? in
            let matchesProcess = processID.map { known.processID == $0 }
                ?? (processIDs?.contains(known.processID) ?? false)
            guard known.placement.isManagedInTree,
                  matchesProcess,
                  isAnswering(known.processID),
                  WindowServer.ownerPID(of: id) == known.processID
            else { return nil }
            return id
        })
    }

    private func clearPendingActivation() {
        pendingActivationPID = nil
        pendingActivationTimerArmed = false
        pendingActivationGeneration &+= 1
    }

    /// Records an unresolved explicit activation and schedules the next short backoff probe while
    /// the app is answering; if the app is already in stall backoff, preserves the pending state
    /// for `retry(_:)` instead of polling.
    private func deferActivationFollow(for processID: pid_t) {
        let now = DispatchTime.now()
        guard !focusTracker.isProcessSuppressed(processID, now: now) else { return }
        if pendingActivationPID != processID || pendingActivationDeadline <= now {
            pendingActivationGeneration &+= 1
            pendingActivationPID = processID
            pendingActivationDeadline = now + Timing.activationRetryCeilingSeconds
            pendingActivationAttempt = 0
            pendingActivationTimerArmed = false
        }
        guard isAnswering(processID), !pendingActivationTimerArmed else { return }
        guard pendingActivationAttempt < Timing.activationRetryLimit else {
            clearPendingActivation()
            return
        }
        let delay = Double(1 << pendingActivationAttempt) * Timing.activationRetrySeconds
        pendingActivationAttempt += 1
        let generation = pendingActivationGeneration
        pendingActivationTimerArmed = true
        later(now + delay) { run in
            run.runPendingActivationRetry(generation: generation)
        }
    }

    private func runPendingActivationRetry(generation: UInt64) {
        guard phase.isActive,
              let processID = pendingActivationPID,
              pendingActivationGeneration == generation
        else { return }
        guard pendingActivationDeadline > .now() else {
            clearPendingActivation()
            return
        }
        let isFinalAttempt = pendingActivationAttempt >= Timing.activationRetryLimit
        pendingActivationTimerArmed = false
        if pendingReconcile.removeValue(forKey: processID) != nil {
            reconcile([processID], trigger: .explicit(processID))
        } else {
            followSystemFocus(trigger: .explicit(processID))
        }
        // Keep the pending activation only when this final probe triggered a fresh stall backoff.
        if isFinalAttempt, pendingActivationGeneration == generation, isAnswering(processID) {
            clearPendingActivation()
        }
    }
}
