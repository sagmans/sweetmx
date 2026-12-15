// Thin serial-queue coordinator composing owned value-type collaborators for one tiling run.
//
// `WindowEngine` holds one `TilingRun` or none so "is tiling on" and "what does it hold" cannot
// disagree. Every collaborator (`RunLifecycleGate`, `ProcessWatcher`, `WindowPlacementStore`,
// `PlacementAuditor`, `FocusCoordinator`, `ActivationRetryController`) owns its mutable state
// privately while this file sequences queue entry points, timer scheduling, and session saving.

import Dispatch
import OSLog
import WMCore

/// Coordinates one active run of tiling from start to stop on `WindowEngine`'s serial queue.
final class TilingRun: @unchecked Sendable {
    private let queue: DispatchQueue
    private let logger: Logger
    private let sessionWriter: SessionWriter?
    /// Called when an app refused a message for want of the permission. The engine decides.
    private let onPermissionDoubt: @Sendable () -> Void
    /// Called whenever the active grid cell or zoom depth changes so UI indicators stay live.
    private let onWorkspaceChange: @Sendable (WorkspaceSummary) -> Void
    private var lastPublishedSummary: WorkspaceSummary?
    /// True while a non-empty persisted session was loaded at startup before any managed window
    /// opened (e.g., right after login), protecting `wm-session.json` from empty overwrites.
    private var preservingEmptyStartupSession = false
    /// Mirrors `lifecycle.isStopped` so session-save and summary hooks fail closed without reading
    /// `lifecycle` while an `inout` transition holds exclusive access to it.
    private var stopped = false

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
        self.queue = queue
        self.logger = logger
        self.sessionWriter = sessionWriter
        self.onPermissionDoubt = onPermissionDoubt
        self.onWorkspaceChange = onWorkspaceChange
        let initialState = WMState(displays: configuration.display.screens, gaps: configuration.gaps)
            ?? WMState(screen: configuration.display.tilingArea, gaps: configuration.gaps)
        world = TilingWorld(
            configuration: configuration,
            state: initialState,
            processes: ProcessWatcher(queue: queue, logger: logger)
        )
        world.processes.bind { [weak self] effect in self?.handleProcessEffect(effect) }
    }

    // MARK: - Start & Stop

    /// Takes the windows of the apps that run now, in one step, replaying `session` directly when valid.
    func start(with running: [WindowEngineApplication], session: WMSessionSnapshot? = nil) {
        preservingEmptyStartupSession = session.map { !$0.windows.isEmpty } ?? false
        let managed = running.filter(world.configuration.manages)
        if world.configuration.isScreenLocked() {
            lifecycle.deferInitialStart(session: session, world: &world, controllers: &controllers) {
                self.preservingEmptyStartupSession = $0
            }
            managed.forEach(attach)
            logger.info("Window tiling deferred while screen is locked: applications=\(managed.count, privacy: .public)")
            return
        }
        managed.forEach(attach)
        lifecycle.beginInitialTiling(targetProcesses: managed.map(\.processID).sorted(), trigger: .launch(session: session), world: &world, controllers: &controllers, hooks: lifecycleHooks())
    }

    /// Ends the run, flushes pre-tiling frames before and after restore, and returns stranded windows.
    func end() -> [StrandedWindows.Entry] {
        if let pending = lifecycle.stop() {
            world.configuration.display = pending
        }
        flushSession(state: world.state, placements: world.placements, processes: world.processes)
        stopped = true
        world.processes.invalidateAll()
        controllers.focus.clearPostGraceCheck()
        controllers.activation.clear()
        let stranded = StrandedWindows.restore(world.placements.restoreEntriesForStop(), clampTo: world.configuration.display)
        let retainedIDs = Set(stranded.map(\.window.id)).union(world.placements.fullScreenWindowIDs)
        flushSession(state: world.state, placements: world.placements, processes: world.processes, retainedOriginalIDs: retainedIDs)
        return stranded
    }

    // MARK: - Engine Entry Points

    /// An app started, was hidden, was shown, or (when `activated` is true) became frontmost.
    func applicationChanged(_ application: WindowEngineApplication, activated: Bool = false) {
        guard !lifecycle.isStopped else { return }
        guard world.configuration.manages(application) else {
            if activated {
                controllers.activation.clear()
                if ensureActiveUnlocked(), AccessibleApplication.focusedProcess() == application.processID {
                    controllers.focus.noteUnmanagedFocus(currentFocus: world.state.currentWorkspace.focusedWindow, activeProcessID: application.processID)
                }
            }
            return
        }
        attach(application)
        guard ensureActiveUnlocked() else { return }
        observe(application.processID)
        if activated {
            if controllers.focus.handleApplicationActivated(application.processID, in: &world, activation: &controllers.activation, hooks: focusHooks()) {
                willSleep()
            }
        } else {
            reconcile([application.processID])
        }
    }

    /// Switches to the workspace holding a live managed window of `processIDs` and focuses it.
    func focusApplication(processIDs: Set<pid_t>) -> Bool {
        guard ensureActiveUnlocked() else { return false }
        return controllers.focus.focusApplication(processIDs: processIDs, in: &world, activation: &controllers.activation, hooks: focusHooks())
    }

    /// Removes an exited process and its windows from layout state (without AX IPC while paused).
    func detach(_ processID: pid_t) {
        guard !lifecycle.isStopped, world.processes.detach(processID) else { return }
        controllers.activation.clear(for: processID)
        controllers.focus.forget(processID: processID)
        let processes = world.processes
        let inputs = world.placements.windows(of: processID).compactMap { id in
            world.placements.drop(id, processes: processes) { controllers.focus.forget($0) }
        }
        if ensureActiveUnlocked() {
            world.step(inputs, raise: false, hooks: stepHooks())
            if controllers.focus.followSystemFocus(trigger: .passive, in: &world, activation: &controllers.activation, hooks: focusHooks()) {
                willSleep()
            }
        } else {
            for input in inputs {
                world.state = reduce(world.state, input).state
            }
            world.placements.publishCrashRescue(display: world.configuration.display)
            scheduleSessionSave(state: world.state, placements: world.placements, processes: world.processes)
        }
    }

    /// Applies or defers a connected display topology change.
    func moveTo(_ display: Display) {
        lifecycle.moveTo(display, world: &world, controllers: &controllers, hooks: lifecycleHooks())
    }

    /// Pauses layout churn while the Mac, its displays, or the lock screen are inactive.
    func willSleep(pendingDisplay: Display? = nil) {
        lifecycle.willSleep(pendingDisplay: pendingDisplay, world: &world, controllers: &controllers, hooks: lifecycleHooks())
    }

    /// Enters wake settling after sleep/unlock so external displays finish re-enumerating before
    /// frames are re-applied.
    func didWake(display: Display?) {
        guard let generation = lifecycle.beginWake(display: display, world: &world, controllers: &controllers) else { return }
        later(.now() + RunLifecycleGate.Timing.wakeSettleDelay) { run in
            run.lifecycle.completeWake(generation: generation, world: &run.world, controllers: &run.controllers, hooks: run.lifecycleHooks())
        }
    }

    /// Reconciles after a macOS Space switch (entering or exiting a native full-screen Space).
    func activeSpaceChanged() {
        guard ensureActiveUnlocked() else { return }
        let generation = lifecycle.nextSpaceChangeGeneration()
        later(.now() + RunLifecycleGate.Timing.spaceChangeDelay) { run in
            guard run.lifecycle.isCurrentSpaceChange(generation), run.ensureActiveUnlocked() else { return }
            if let context = LaunchRescue.Context(configuration: run.world.configuration, queue: run.queue, logger: run.logger) {
                LaunchRescue.retryDeferred(context: context, display: run.world.configuration.display)
            }
            run.reconcile(run.world.processes.watchedProcessIDs)
        }
    }

    /// Applies updated gap spacing from a reloaded config (immediately when active, or on wake).
    func setGaps(_ gaps: Gaps) {
        world.configuration.gaps = gaps
        guard ensureActiveUnlocked() else { return }
        world.step([.event(.gapsChanged(gaps))], raise: false, hooks: stepHooks())
    }

    /// Applies updated per-app rules from a reloaded config (immediately when active, or on wake).
    func setRules(_ rules: AppRuleTable) {
        world.configuration.rules = rules
        guard ensureActiveUnlocked() else { return }
        reconcile(world.processes.watchedProcessIDs)
    }

    func perform(_ command: Command) {
        guard ensureActiveUnlocked() else { return }
        controllers.focus.clearPostGraceCheck()
        controllers.activation.clear()
        preservingEmptyStartupSession = false
        if command.targetsFocusedWindowOrDisplay,
           controllers.focus.syncVisibleFocusBeforeCommand(in: &world, activation: &controllers.activation, hooks: focusHooks())
        {
            willSleep()
            return
        }
        world.step([.command(command)], raise: true, hooks: stepHooks(forRaise: true))
    }

    func report() -> WindowEngineSnapshot {
        world.placements.report(state: world.state, processes: &world.processes)
    }

    // MARK: - Collaborator Glue, Timers & Session Persistence

    private func ensureActiveUnlocked(pendingDisplay: Display? = nil) -> Bool {
        lifecycle.ensureActiveUnlocked(pendingDisplay: pendingDisplay, world: &world, controllers: &controllers, hooks: lifecycleHooks())
    }

    private func replace(_ ids: [WindowID]) {
        guard !ids.isEmpty, ensureActiveUnlocked() else { return }
        world.replace(ids, hooks: stepHooks())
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
        if controllers.focus.reconcile(targetProcesses, trigger: trigger, in: &world, activation: &controllers.activation, hooks: focusHooks()) {
            willSleep()
        }
    }

    private func handleProcessEffect(_ effect: ProcessWatcher.SideEffect) {
        switch effect {
        case let .notification(change, processID):
            guard ensureActiveUnlocked() else { return }
            world.processes.note(change, from: processID)
        case let .scheduleReconcile(processID):
            later(.now() + ProcessWatcher.Timing.reconcileDelay) { run in
                guard let sawFocus = run.world.processes.consumePendingReconcile(for: processID), run.ensureActiveUnlocked() else { return }
                run.reconcile([processID], trigger: sawFocus ? .explicit(processID) : .passive)
            }
        case let .scheduleSettle(processID): settleLater(processID)
        case let .scheduleRetry(processID, after: wait): later(.now() + wait) { $0.retry(processID) }
        case .permissionDoubt: later(.now()) { $0.onPermissionDoubt() }
        case let .processExited(processID): detach(processID)
        case let .scheduleDetach(processID): later(.now()) { $0.detach(processID) }
        }
    }

    private func retry(_ processID: pid_t) {
        let now = DispatchTime.now()
        guard ensureActiveUnlocked(), world.processes.beginRetry(for: processID, now: now) else { return }
        let result = controllers.focus.probePendingActivation(for: processID, now: now, in: &world, activation: &controllers.activation, hooks: focusHooks())
        if result.screenLocked {
            willSleep(); return
        }
        if !result.probed {
            reconcile([processID])
        }
        guard world.processes.isAnswering(processID) else { return }
        replace(world.placements.windows(of: processID))
    }

    private func settleLater(_ processID: pid_t) {
        later(.now() + PlacementAuditor.Timing.settleDelay) { run in
            guard run.world.processes.hasPendingSettle(for: processID) else { return }
            guard run.ensureActiveUnlocked() else {
                run.world.processes.clearPendingSettle(for: processID)
                return
            }
            guard !WindowServer.isDragging else {
                run.settleLater(processID)
                return
            }
            run.world.processes.clearPendingSettle(for: processID)
            if run.controllers.auditor.settle(processID: processID, in: &run.world, focus: &run.controllers.focus, activation: &run.controllers.activation, hooks: run.focusHooks()) {
                run.willSleep()
            }
        }
    }

    private func verifyManagedPlacement(generation: UInt64) {
        guard ensureActiveUnlocked() else { return }
        switch controllers.auditor.verifyManagedPlacement(generation: generation, in: &world, focus: &controllers.focus, activation: &controllers.activation, hooks: focusHooks()) {
        case .ignored, .completed: return
        case .dragging: later(.now() + PlacementAuditor.Timing.settleDelay) { $0.verifyManagedPlacement(generation: generation) }
        case .screenLocked: willSleep()
        }
    }

    private func stepHooks(forRaise: Bool = false) -> TilingStepHooks {
        TilingStepHooks(
            onScheduleRetry: { [weak self] id in
                self?.later(.now() + PlacementAuditor.Timing.settleDelay) { $0.replace([id]) }
            },
            onRaised: forRaise ? { [weak self] targetRef, outgoingRef in
                self?.controllers.focus.noteRaised(target: targetRef, outgoing: outgoingRef)
            } : { _, _ in },
            onEmptyWorkspace: forRaise ? { [weak self] outgoingRef in
                self?.controllers.focus.noteEmptyWorkspace(outgoing: outgoingRef)
            } : { _ in },
            afterStep: { [weak self] state, placements, processes, didReceiveInputs in
                self?.finishStep(state: state, placements: placements, processes: processes, didReceiveInputs: didReceiveInputs)
            }
        )
    }

    private func focusHooks() -> FocusCoordinator.Hooks {
        FocusCoordinator.Hooks(
            step: stepHooks(),
            onSchedulePostGrace: { [weak self] target in
                self?.later(target) { run in
                    guard run.controllers.focus.consumePostGraceCheck(at: target), run.ensureActiveUnlocked() else { return }
                    if run.controllers.focus.followSystemFocus(trigger: .passive, in: &run.world, activation: &run.controllers.activation, hooks: run.focusHooks()) {
                        run.willSleep()
                    }
                }
            },
            onScheduleActivationRetry: { [weak self] deadline, generation in
                self?.later(deadline) { run in
                    guard run.ensureActiveUnlocked(), let processID = run.controllers.activation.beginRetry(generation: generation) else { return }
                    let outcome = run.controllers.focus.probePendingActivation(for: processID, now: .now(), in: &run.world, activation: &run.controllers.activation, hooks: run.focusHooks())
                    if outcome.screenLocked {
                        run.willSleep()
                    }
                }
            }
        )
    }

    private func lifecycleHooks() -> RunLifecycleGate.Hooks {
        RunLifecycleGate.Hooks(
            queue: queue,
            logger: logger,
            focusHooks: focusHooks(),
            onScheduleVerification: { [weak self] generation in
                self?.later(.now() + PlacementAuditor.Timing.displaySettleDelay) { $0.verifyManagedPlacement(generation: generation) }
            },
            onSetPreservingEmptySession: { [weak self] in self?.preservingEmptyStartupSession = $0 },
            onPublishSummary: { [weak self] in self?.publishWorkspaceSummary(for: $0) },
            onScheduleImmediateSessionSave: { [weak self] in self?.scheduleSessionSave(state: $0, placements: $1, processes: $2, immediate: true) },
            onFlushSession: { [weak self] in self?.flushSession(state: $0, placements: $1, processes: $2) }
        )
    }

    private func finishStep(state: WMState, placements: WindowPlacementStore, processes: ProcessWatcher, didReceiveInputs: Bool) {
        publishWorkspaceSummary(for: state)
        if didReceiveInputs {
            if !placements.isEmpty {
                preservingEmptyStartupSession = false
            }
            scheduleSessionSave(state: state, placements: placements, processes: processes)
        }
    }

    private func scheduleSessionSave(state: WMState, placements: WindowPlacementStore, processes: ProcessWatcher, immediate: Bool = false) {
        guard !stopped, !preservingEmptyStartupSession, let sessionWriter else { return }
        sessionWriter.schedule(placements.makeSessionSnapshot(state: state, processes: processes), immediate: immediate)
    }

    private func flushSession(state: WMState, placements: WindowPlacementStore, processes: ProcessWatcher, retainedOriginalIDs: Set<WindowID>? = nil) {
        guard !preservingEmptyStartupSession, let sessionWriter else { return }
        sessionWriter.flush(placements.makeSessionSnapshot(state: state, processes: processes, retainedOriginalIDs: retainedOriginalIDs))
    }

    private func publishWorkspaceSummary(for state: WMState) {
        guard !stopped else { return }
        let summary = state.workspaceSummary
        guard summary != lastPublishedSummary else { return }
        lastPublishedSummary = summary
        onWorkspaceChange(summary)
    }

    /// Runs `work` on the queue later, as long as this run has not stopped.
    private func later(_ deadline: DispatchTime, _ work: @escaping @Sendable (TilingRun) -> Void) {
        queue.asyncAfter(deadline: deadline) { [weak self] in
            guard let self, !lifecycle.isStopped else { return }
            work(self)
        }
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
