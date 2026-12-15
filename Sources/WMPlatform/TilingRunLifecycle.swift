// App watching, sleep/wake settling, display updates, live config updates, and command dispatch
// for `TilingRun`. Focus following and explicit activation retries live in `TilingRunFocus.swift`,
// keeping each file cohesive while every AX-emitting entry point shares `ensureActiveUnlocked()`.

import AppKit
import OSLog
import WMCore

extension TilingRun {
    // MARK: - Apps & Observers

    /// An app started, was hidden, was shown, or (when `activated` is true) became frontmost.
    func applicationChanged(_ application: WindowEngine.Application, activated: Bool = false) {
        guard !phase.isStopped else { return }
        guard manages(application) else {
            // An unmanaged app taking focus supersedes any in-flight managed activation retry,
            // and once live AX focus has actually landed on it, clears stale close-fallback state.
            // Checking `ensureActiveUnlocked()` before reading AX focus fails closed when macOS
            // activates `loginwindow` on screen lock ahead of `com.apple.screenIsLocked`.
            if activated {
                clearPendingActivation()
                if ensureActiveUnlocked(), AccessibleApplication.focusedProcess() == application.processID {
                    focusTracker.noteUnmanagedFocus(
                        currentFocus: state.currentWorkspace.focusedWindow,
                        activeProcessID: application.processID
                    )
                }
            }
            return
        }
        attach(application)
        guard ensureActiveUnlocked() else { return }
        observe(application.processID)
        if activated {
            handleApplicationActivated(application.processID)
        } else {
            reconcile([application.processID])
        }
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
        observe(processID)
    }

    /// A starting app often does not answer yet; `fail` then schedules the next try.
    func observe(_ processID: pid_t, pendingDisplay: Display? = nil) {
        guard let watched = applications[processID],
              watched.observer == nil,
              ensureActiveUnlocked(pendingDisplay: pendingDisplay)
        else { return }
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
        postGraceFocusDeadline = nil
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
        clearPendingActivation(for: processID)
        focusTracker.forget(processID: processID)
        let inputs = windows(of: processID).compactMap(drop)
        if ensureActiveUnlocked() {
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
        guard applications[processID] != nil, ensureActiveUnlocked() else { return }
        switch change {
        case .windows, .focus:
            let alreadyScheduled = pendingReconcile[processID] != nil
            pendingReconcile[processID] = (pendingReconcile[processID] ?? false) || change == .focus
            guard !alreadyScheduled else { return }
            later(.now() + Timing.reconcileDelay) { run in
                // Always consume the scheduled flag before checking `ensureActiveUnlocked()` so a
                // timer firing during sleep/wake/lock can never leave `processID` wedged.
                guard let sawFocus = run.pendingReconcile.removeValue(forKey: processID), run.ensureActiveUnlocked() else { return }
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
        guard ensureActiveUnlocked(), let until = applications[processID]?.silentUntil, until <= now else { return }
        applications[processID]?.silentUntil = nil
        observe(processID)
        if !probePendingActivation(for: processID, now: now) {
            reconcile([processID])
        }
        guard isAnswering(processID) else { return }
        replace(windows(of: processID))
    }

    // MARK: - Sleep, Wake, Displays & Spaces

    /// Canonical active-and-unlocked gate for every Accessibility-emitting entry point: fails
    /// closed into `.sleeping` if the macOS lock screen engaged before its distributed notification
    /// arrived.
    func ensureActiveUnlocked(pendingDisplay: Display? = nil) -> Bool {
        guard phase.isActive else { return false }
        if configuration.isScreenLocked() {
            willSleep(pendingDisplay: pendingDisplay)
            return false
        }
        return true
    }

    /// Pauses layout churn while the Mac, its displays, or the lock screen are inactive so
    /// temporary monitor drops and locked sessions never scramble workspaces or float windows.
    func willSleep(pendingDisplay: Display? = nil) {
        guard !phase.isStopped else { return }
        displaySettleGeneration &+= 1
        let mergedDisplay = pendingDisplay ?? phase.pendingDisplay
        if case .sleeping = phase {
            if pendingDisplay != nil {
                phase = .sleeping(pendingDisplay: mergedDisplay)
            }
            return
        }
        phase = .sleeping(pendingDisplay: mergedDisplay)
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
        if configuration.isScreenLocked() {
            phase = .sleeping(pendingDisplay: pendingDisplay)
            return
        }
        phase = .active
        clearPendingNotifications()
        resetPlacementRetryBudgets()
        reattachObserversAfterWake(pendingDisplay: pendingDisplay)
        guard ensureActiveUnlocked(pendingDisplay: pendingDisplay) else { return }
        if deferredInitialStart {
            completeDeferredStart(pendingDisplay: pendingDisplay)
            return
        }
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
        guard ensureActiveUnlocked() else { return }
        retryDeferredRescue()
        reconcile(applications.keys.sorted())
        replace(managedWindowIDs)
        guard phase.isActive else { return }
        schedulePlacementVerification()
        logger.info("Window tiling resumed after wake: operation=wake displays=\(self.configuration.display.monitors.count, privacy: .public) windows=\(self.tracked.count, privacy: .public)")
    }

    /// Runs the deferred initial session replay or fresh reconcile once a locked-at-launch Mac
    /// actually unlocks, using the latest connected display geometry.
    private func completeDeferredStart(pendingDisplay: Display?) {
        deferredInitialStart = false
        let session = pendingInitialSession
        pendingInitialSession = nil
        if let display = pendingDisplay, display != configuration.display {
            configuration.display = display
            StrandedWindows.updateDisplay(display)
        }
        state = WMState(displays: configuration.display.screens, gaps: configuration.gaps)
            ?? WMState(screen: configuration.display.tilingArea, gaps: configuration.gaps)
        beginInitialTiling(
            processes: applications.keys.sorted(),
            session: session,
            afterUnlock: true
        )
    }

    /// Re-attaches observers for apps whose backoff expired or failed before sleep.
    private func reattachObserversAfterWake(pendingDisplay: Display?) {
        let now = DispatchTime.now()
        for processID in applications.keys.sorted() {
            if let until = applications[processID]?.silentUntil, until <= now {
                applications[processID]?.silentUntil = nil
            }
            if applications[processID]?.observer == nil {
                observe(processID, pendingDisplay: pendingDisplay)
                guard phase.isActive else { return }
            }
        }
    }

    /// Reconciles after a macOS Space switch (entering or exiting a native full-screen Space).
    func activeSpaceChanged() {
        guard ensureActiveUnlocked() else { return }
        spaceChangeGeneration &+= 1
        let generation = spaceChangeGeneration
        later(.now() + Timing.spaceChangeDelay) { run in
            guard run.spaceChangeGeneration == generation, run.ensureActiveUnlocked() else { return }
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
        guard ensureActiveUnlocked(pendingDisplay: display) else { return }
        resetPlacementRetryBudgets()
        let previousIDs = Set(configuration.display.monitors.map(\.id))
        let previousPrimary = configuration.display.monitors.first?.id
        let previousCorners = configuration.display.hidingCorners
        let nextIDs = Set(display.monitors.map(\.id))
        let nextPrimary = display.monitors.first?.id
        configuration.display = display
        StrandedWindows.updateDisplay(display)
        retryDeferredRescue()
        step([.event(.displaysChanged(display.screens))], raise: false)
        if previousIDs != nextIDs || previousPrimary != nextPrimary {
            replace(managedWindowIDs)
        } else if previousCorners != display.hidingCorners {
            let hiddenIDs = tracked.filter { $0.value.placement == .hidden }.keys.sorted()
            replace(hiddenIDs)
        }
        schedulePlacementVerification()
    }

    /// Schedules one coalesced placement audit after a display change or wake/unlock so any late
    /// WindowServer or AppKit clamping pass that pulled hidden windows onto screen or shifted a
    /// tiled window into overlap is healed automatically.
    func schedulePlacementVerification() {
        displaySettleGeneration &+= 1
        let generation = displaySettleGeneration
        later(.now() + Timing.displaySettleDelay) { run in
            run.verifyManagedPlacement(generation: generation)
        }
    }

    /// Outcome of auditing one `.hidden` managed window against the hiding corners.
    enum HiddenAuditOutcome {
        case ok
        case needsReconcile
        case escaped
    }

    /// Per-pass lazy focus cache shared across hidden-window audits so normal workspace hides
    /// avoid system-wide `focusedProcess()` AX IPC and multi-window escapes query focus once.
    typealias HiddenAuditFocusCache = (focusedProcess: pid_t??, focusedWindowByPID: [pid_t: WindowID?])

    private func verifyManagedPlacement(generation: UInt64) {
        guard generation == displaySettleGeneration, ensureActiveUnlocked() else { return }
        if WindowServer.isDragging {
            later(.now() + Timing.settleDelay) { run in
                run.verifyManagedPlacement(generation: generation)
            }
            return
        }
        let presentation = Presentation(of: state)
        let frames = presentation.frameByWindow
        let hidden = Set(presentation.hidden)
        var focusCache: HiddenAuditFocusCache = (nil, [:])
        var reconcilePIDs: Set<pid_t> = []
        var needsRepair: [WindowID] = []

        for id in managedWindowIDs {
            if let target = frames[id] {
                guard let known = tracked[id],
                      let actual = attempt(on: id, { window throws(AccessibilityFailure) in try window.frame() }),
                      !Self.matchesTargetFrame(actual, target: target, minimumSize: state.minimumSize(of: id))
                else {
                    continue
                }
                if attempt(on: id, { window throws(AccessibilityFailure) in try window.classify() }) == .tileable {
                    needsRepair.append(id)
                } else {
                    reconcilePIDs.insert(known.processID)
                }
            } else if hidden.contains(id), let known = tracked[id] {
                switch auditHiddenWindow(id, focusCache: &focusCache) {
                case .ok:
                    break
                case .needsReconcile:
                    reconcilePIDs.insert(known.processID)
                case .escaped:
                    needsRepair.append(id)
                }
            }
        }
        if !reconcilePIDs.isEmpty {
            reconcile(reconcilePIDs.sorted())
        }
        let stillManaged = needsRepair.filter { tracked[$0]?.placement.isManagedInTree == true }
        replace(stillManaged)
    }

    /// True when `actual` sits at `target.origin` and matches `target.size` (or the window's known
    /// enforced `minimumSize` when it exceeds `target`), used by post-transition placement audits.
    private static func matchesTargetFrame(_ actual: Rect, target: Rect, minimumSize: Size) -> Bool {
        guard AccessibleWindow.matchesOrigin(actual, target.origin) else { return false }
        let tolerance = AccessibleWindow.frameTolerance
        let widthOK = abs(actual.width - target.width) <= tolerance
            || (minimumSize.width > target.width + tolerance && abs(actual.width - minimumSize.width) <= tolerance)
        let heightOK = abs(actual.height - target.height) <= tolerance
            || (minimumSize.height > target.height + tolerance && abs(actual.height - minimumSize.height) <= tolerance)
        return widthOK && heightOK
    }

    /// Checks whether a `.hidden` window escaped its hiding corner without fighting active user
    /// focus, native full-screen/minimize transitions, or apps that persistently clamp onto screen.
    func auditHiddenWindow(
        _ id: WindowID,
        focusCache: inout HiddenAuditFocusCache
    ) -> HiddenAuditOutcome {
        guard let known = tracked[id],
              pendingActivationPID != known.processID,
              let actual = attempt(on: id, { window throws(AccessibilityFailure) in try window.frame() })
        else { return .ok }
        if configuration.display.isHidden(actual, tolerance: AccessibleWindow.frameTolerance) {
            tracked[id]?.rehideAttempts = 0
            return .ok
        }
        guard attempt(on: id, { window throws(AccessibilityFailure) in try window.classify() }) == .tileable else {
            return .needsReconcile
        }
        let focusedProcess = focusCache.focusedProcess ?? {
            let pid = AccessibleApplication.focusedProcess()
            focusCache.focusedProcess = .some(pid)
            return pid
        }()
        if focusedProcess == known.processID {
            let activeWindow: WindowID?
            if let cached = focusCache.focusedWindowByPID[known.processID] {
                activeWindow = cached
            } else {
                let resolved = applications[known.processID].flatMap { watched in
                    attempt(known.processID) { () throws(AccessibilityFailure) -> WindowID? in
                        try watched.application.focusedWindow()
                    }
                } ?? nil
                focusCache.focusedWindowByPID[known.processID] = resolved
                activeWindow = resolved
            }
            if activeWindow == id {
                return .ok
            }
        }
        guard known.rehideAttempts < Timing.maxConsecutiveRehides else { return .ok }
        tracked[id]?.rehideAttempts += 1
        return .escaped
    }

    private func resetPlacementRetryBudgets() {
        for id in tracked.keys {
            tracked[id]?.rehideAttempts = 0
            tracked[id]?.retriedOrigin = false
        }
    }

    func retryDeferredRescue() {
        guard let context = LaunchRescue.Context(configuration: configuration, queue: queue, logger: logger) else { return }
        LaunchRescue.retryDeferred(context: context, display: configuration.display)
    }

    // MARK: - Live Config & Commands

    /// Applies updated gap spacing from a reloaded config (immediately when active, or on wake).
    func setGaps(_ gaps: Gaps) {
        configuration.gaps = gaps
        guard ensureActiveUnlocked() else { return }
        step([.event(.gapsChanged(gaps))], raise: false)
    }

    /// Applies updated per-app rules from a reloaded config (immediately when active, or on wake).
    func setRules(_ rules: AppRuleTable) {
        configuration.rules = rules
        guard ensureActiveUnlocked() else { return }
        reconcile(applications.keys.sorted())
    }

    func perform(_ command: Command) {
        guard ensureActiveUnlocked() else { return }
        postGraceFocusDeadline = nil
        clearPendingActivation()
        preservingEmptyStartupSession = false
        if command.targetsFocusedWindowOrDisplay {
            syncVisibleFocusBeforeCommand()
        }
        step([.command(command)], raise: true)
    }
}

private extension Command {
    /// True when the command acts on the focused window or focused display rather than switching
    /// all connected displays to another workspace coordinate.
    var targetsFocusedWindowOrDisplay: Bool {
        switch self {
        case .gotoWorkspace, .gridMove:
            false
        case .focus, .focusDisplay, .move, .moveToDisplay, .split, .resize, .zoomIn, .zoomOut, .sendToWorkspace:
            true
        }
    }
}
