// Thin serial-queue coordinator composing owned collaborators for one tiling run.
//
// `WindowEngine` holds one `TilingRun` or none so "is tiling on" and "what does it hold" cannot
// disagree. Every collaborator (`RunLifecycleGate`, `ProcessWatcher`, `WindowPlacementStore`,
// `TilingWorld`, `PlacementAuditor`, `FocusCoordinator`) owns its mutable state privately while
// this file sequences queue entry points and asynchronous timer events via `TilingScheduler`.

import Dispatch
import OSLog
import WMCore

/// Coordinates one active run of tiling from start to stop on `WindowEngine`'s serial queue.
final class TilingRun: @unchecked Sendable {
    /// Called when an app refused a message for want of the permission. The engine decides.
    private let onPermissionDoubt: @Sendable () -> Void
    private let scheduler: TilingScheduler
    private var lifecycle = RunLifecycleGate()
    private var world: TilingWorld
    private var controllers = TilingControllers()

    var windowCount: Int {
        world.placements.count
    }

    var currentDisplay: Display {
        world.configuration.display
    }

    init(
        _ configuration: WindowEngineConfiguration,
        queue: DispatchQueue,
        logger: Logger,
        sessionWriter: SessionWriter? = nil,
        onPermissionDoubt: @escaping @Sendable () -> Void,
        onWorkspaceChange: @escaping @Sendable (WorkspaceSummary) -> Void
    ) {
        self.onPermissionDoubt = onPermissionDoubt
        let scheduler = TilingScheduler(queue: queue)
        self.scheduler = scheduler
        let initialState = WMState(displays: configuration.display.screens, gaps: configuration.gaps)
            ?? WMState(screen: configuration.display.tilingArea, gaps: configuration.gaps)
        world = TilingWorld(
            configuration: configuration,
            state: initialState,
            processes: ProcessWatcher(logger: logger, scheduler: scheduler),
            output: RunOutput(sessionWriter: sessionWriter, onWorkspaceChange: onWorkspaceChange),
            scheduler: scheduler,
            logger: logger
        )
        scheduler.attach { [weak self] event in self?.handle(event) }
    }

    // MARK: - Start & Stop

    /// Takes the windows of the apps that run now, in one step, replaying `session` directly when valid.
    /// Protects a non-empty `session` from empty overwrites if apps have not opened windows yet.
    func start(with running: [WindowEngineApplication], session: WMSessionSnapshot? = nil) {
        world.output.preservingEmptyStartupSession = session.map { !$0.windows.isEmpty } ?? false
        let managed = running.filter(world.configuration.manages)
        if world.configuration.isScreenLocked() {
            lifecycle.deferInitialStart(session: session, world: &world, controllers: &controllers)
            managed.forEach(attach)
            world.logger.info("Window tiling deferred while screen is locked: applications=\(managed.count, privacy: .public)")
            return
        }
        managed.forEach(attach)
        lifecycle.beginInitialTiling(targetProcesses: managed.map(\.processID).sorted(), trigger: .launch(session: session), world: &world, controllers: &controllers)
    }

    /// Ends the run, flushes pre-tiling frames before and after restore, and returns stranded windows.
    ///
    /// Flushing before restore protects originals against `SIGKILL` mid-teardown; flushing after
    /// keeps originals only for stranded and native-full-screen windows left unrestored.
    func end() -> [StrandedWindows.Entry] {
        if let pending = lifecycle.stop() {
            world.configuration.display = pending
        }
        world.output.markStopped()
        scheduler.invalidate()
        world.flushSession()
        world.processes.invalidateAll()
        controllers.focus.clearPending()
        let stranded = StrandedWindows.restore(world.placements.restoreEntriesForStop(), clampTo: world.configuration.display)
        let retainedIDs = Set(stranded.map(\.window.id)).union(world.placements.fullScreenWindowIDs)
        world.flushSession(retainedOriginalIDs: retainedIDs)
        return stranded
    }

    // MARK: - Engine Entry Points

    /// An app started, was hidden, was shown, or (when `activated` is true) became frontmost.
    func applicationChanged(_ application: WindowEngineApplication, activated: Bool = false) {
        guard !lifecycle.isStopped else { return }
        guard world.configuration.manages(application) else {
            if activated {
                controllers.focus.clearActivation()
                if ensureActiveUnlocked(), AccessibleApplication.focusedProcess(among: [application.processID]) == application.processID {
                    controllers.focus.noteUnmanagedFocus(currentFocus: world.state.currentWorkspace.focusedWindow, activeProcessID: application.processID)
                }
            }
            return
        }
        attach(application)
        guard ensureActiveUnlocked() else { return }
        observe(application.processID)
        if activated {
            if controllers.focus.handleApplicationActivated(application.processID, in: &world) == .screenLocked {
                willSleep()
            }
        } else {
            reconcile([application.processID])
        }
    }

    /// Switches to the workspace holding a live managed window of `processIDs` and focuses it.
    func focusApplication(processIDs: Set<pid_t>) -> Bool {
        guard ensureActiveUnlocked() else { return false }
        return controllers.focus.focusApplication(processIDs: processIDs, in: &world)
    }

    /// Removes an exited process and its windows from layout state (without AX IPC while paused).
    func detach(_ processID: pid_t) {
        guard !lifecycle.isStopped, world.processes.detach(processID) else { return }
        controllers.focus.forget(processID: processID)
        let deferredPrune = world.dropDeferredProcess(processID)
        let inputs = world.dropWindows(of: processID) { controllers.focus.forget($0) }
        if ensureActiveUnlocked() {
            world.step(inputs, deferredPrune: deferredPrune)
            if controllers.focus.followSystemFocus(trigger: .passive, in: &world) == .screenLocked {
                willSleep()
            }
        } else {
            // While asleep or locked, update pure model state and snapshots without issuing AX IPC.
            for input in inputs {
                world.state = reduce(world.state, input).state
            }
            world.placements.publishCrashRescue(display: world.configuration.display)
            if deferredPrune != .unchanged || !inputs.isEmpty {
                world.scheduleSessionSave(immediate: deferredPrune == .emptied)
            }
        }
    }

    /// Applies or defers a connected display topology change.
    func moveTo(_ display: Display) {
        lifecycle.moveTo(display, world: &world, controllers: &controllers)
    }

    /// Pauses layout churn while the Mac, its displays, or the lock screen are inactive.
    func willSleep(pendingDisplay: Display? = nil) {
        lifecycle.willSleep(pendingDisplay: pendingDisplay, world: &world, controllers: &controllers)
    }

    /// Enters wake settling after sleep/unlock so external displays finish re-enumerating before
    /// frames are re-applied.
    func didWake(display: Display?) {
        lifecycle.beginWake(display: display, world: &world, controllers: &controllers)
    }

    /// Reconciles after a macOS Space switch (entering or exiting a native full-screen Space).
    func activeSpaceChanged() {
        guard ensureActiveUnlocked() else { return }
        lifecycle.scheduleSpaceChange(using: scheduler)
    }

    /// Applies updated gap spacing from a reloaded config (immediately when active, or on wake).
    func setGaps(_ gaps: Gaps) {
        world.configuration.gaps = gaps
        guard ensureActiveUnlocked() else { return }
        world.step([.event(.gapsChanged(gaps))])
    }

    /// Applies updated per-app rules from a reloaded config (immediately when active, or on wake).
    func setRules(_ rules: AppRuleTable) {
        world.configuration.rules = rules
        guard ensureActiveUnlocked() else { return }
        reconcile(world.processes.watchedProcessIDs)
    }

    /// Executes a user or control-socket command, clearing empty-startup protection so explicit
    /// actions persist normally, and syncing live visible focus before window-targeted commands.
    func perform(_ command: Command) {
        guard ensureActiveUnlocked() else { return }
        controllers.focus.clearPending()
        world.output.preservingEmptyStartupSession = false
        if command.mutatesLayout {
            world.deferredSession?.markUserEdited()
        }
        if command.targetsFocusedWindowOrDisplay, controllers.focus.syncVisibleFocusBeforeCommand(in: &world) == .screenLocked {
            willSleep()
            return
        }
        controllers.focus.record(world.stepRaising([.command(command)]))
    }

    /// Reads live Accessibility frames for control-socket queries and timing gates (never hot-path keys).
    func report() -> WindowEngineSnapshot {
        world.placements.report(state: world.state, processes: world.processes)
    }

    // MARK: - Asynchronous Event Dispatch

    private func handle(_ event: TilingScheduler.Event) {
        guard !lifecycle.isStopped else { return }
        switch event {
        case let .processNotification(change, processID): handleProcessNotification(change, from: processID)
        case let .reconcileProcess(processID): handlePendingReconcile(for: processID)
        case let .settleProcess(processID): settleProcess(processID)
        case let .retryProcess(processID): retry(processID)
        case let .detachProcess(processID): detach(processID)
        case .permissionDoubt: onPermissionDoubt()
        case let .retryPlacement(id): replace([id])
        case let .postGraceFocus(target): handlePostGraceFocus(at: target)
        case let .activationRetry(generation): handleActivationRetry(generation: generation)
        case let .verifyPlacement(generation): verifyManagedPlacement(generation: generation)
        case let .completeWake(generation): lifecycle.completeWake(generation: generation, world: &world, controllers: &controllers)
        case let .activeSpaceChanged(generation): handleSpaceChange(generation: generation)
        }
    }

    private func ensureActiveUnlocked(pendingDisplay: Display? = nil) -> Bool {
        lifecycle.ensureActiveUnlocked(pendingDisplay: pendingDisplay, world: &world, controllers: &controllers)
    }

    private func replace(_ ids: [WindowID]) {
        guard !ids.isEmpty, ensureActiveUnlocked() else { return }
        world.replace(ids)
    }

    private func attach(_ application: WindowEngineApplication) {
        if world.processes.attach(application) {
            observe(application.processID)
        }
    }

    private func observe(_ processID: pid_t) {
        guard world.processes.needsObserver(processID), ensureActiveUnlocked() else { return }
        world.processes.observe(processID)
    }

    private func reconcile(_ targetProcesses: [pid_t], trigger: FocusTracker.Trigger = .passive) {
        guard ensureActiveUnlocked() else { return }
        if controllers.focus.reconcile(targetProcesses, trigger: trigger, in: &world) == .screenLocked {
            willSleep()
        }
    }

    private func handleProcessNotification(_ change: WindowChange, from processID: pid_t) {
        guard ensureActiveUnlocked() else { return }
        world.processes.note(change, from: processID)
    }

    private func handlePendingReconcile(for processID: pid_t) {
        guard let sawFocus = world.processes.consumePendingReconcile(for: processID), ensureActiveUnlocked() else { return }
        reconcile([processID], trigger: sawFocus ? .explicit(processID) : .passive)
    }

    private func settleProcess(_ processID: pid_t) {
        guard world.processes.hasPendingSettle(for: processID) else { return }
        guard ensureActiveUnlocked() else {
            world.processes.clearPendingSettle(for: processID)
            return
        }
        guard !WindowServer.isDragging else {
            // Defer snap-back while the pointer is down so tiling never pulls a window mid-drag.
            scheduler.after(TilingScheduler.Timing.settleDelay, .settleProcess(processID))
            return
        }
        world.processes.clearPendingSettle(for: processID)
        if controllers.auditor.settle(processID: processID, in: &world, focus: &controllers.focus) == .screenLocked {
            willSleep()
        }
    }

    private func retry(_ processID: pid_t) {
        let now = DispatchTime.now()
        guard ensureActiveUnlocked(), world.processes.beginRetry(for: processID, now: now) else { return }
        switch controllers.focus.probePendingActivation(for: processID, now: now, in: &world) {
        case .screenLocked:
            willSleep()
            return
        case .idle:
            reconcile([processID])
        case .probed:
            break
        }
        guard world.processes.isAnswering(processID) else { return }
        replace(world.placements.windows(of: processID))
    }

    private func handlePostGraceFocus(at target: DispatchTime) {
        guard controllers.focus.consumePostGraceCheck(at: target), ensureActiveUnlocked() else { return }
        if controllers.focus.followSystemFocus(trigger: .passive, in: &world) == .screenLocked {
            willSleep()
        }
    }

    private func handleActivationRetry(generation: UInt64) {
        guard ensureActiveUnlocked() else { return }
        if controllers.focus.handleActivationRetry(generation: generation, in: &world) == .screenLocked {
            willSleep()
        }
    }

    private func verifyManagedPlacement(generation: UInt64) {
        guard ensureActiveUnlocked() else { return }
        switch controllers.auditor.verifyManagedPlacement(generation: generation, in: &world, focus: &controllers.focus) {
        case .ignored, .completed: return
        case .dragging: scheduler.after(TilingScheduler.Timing.settleDelay, .verifyPlacement(generation))
        case .screenLocked: willSleep()
        }
    }

    private func handleSpaceChange(generation: UInt64) {
        guard lifecycle.isCurrentSpaceChange(generation), ensureActiveUnlocked() else { return }
        world.retryDeferredRescue()
        reconcile(world.processes.watchedProcessIDs)
    }
}

private extension Command {
    /// True when the command acts on the focused window or focused display rather than switching
    /// all connected displays to another workspace coordinate.
    var targetsFocusedWindowOrDisplay: Bool {
        switch self {
        case .gotoWorkspace, .gridMove: false
        case .focus, .focusDisplay, .move, .moveToDisplay, .split, .resize, .zoomIn, .zoomOut, .sendToWorkspace: true
        }
    }
}
