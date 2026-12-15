// Fail-closed lifecycle phase machine for startup deferral, sleep, screen lock, wake settling,
// Space changes, and display topology transitions in `TilingRun`.
//
// Owns `phase`, `deferredInitialStart`, `pendingInitialSession`, `nextWakeGeneration`, and
// `spaceChangeGeneration` privately so every Accessibility-emitting path shares one canonical
// active-and-unlocked gate without referencing `TilingRun`.

import Dispatch
import OSLog
import WMCore

/// Groups the three runtime controllers (`PlacementAuditor`, `FocusCoordinator`,
/// `ActivationRetryController`) so `RunLifecycleGate` passes one `inout` value while each
/// collaborator keeps its own private state.
struct TilingControllers {
    var auditor = PlacementAuditor()
    var focus = FocusCoordinator()
    var activation = ActivationRetryController()
}

/// Coordinates tiling run phases across locked-at-launch deferral, sleep, screen lock, wake
/// display handshakes, Space transitions, and display updates.
struct RunLifecycleGate {
    enum Timing {
        /// Native full-screen Space animations finish asynchronously; waiting briefly before
        /// reconciling avoids reading a stale `AXFullScreen == true` mid-transition.
        static let spaceChangeDelay: DispatchTimeInterval = .milliseconds(350)
        /// External displays take a moment to handshake after wake; settling once avoids false
        /// disconnect churn while monitors re-enumerate.
        static let wakeSettleDelay: DispatchTimeInterval = .milliseconds(500)
    }

    /// Explicit run lifecycle state so sleep and wake-settling coalesce display updates cleanly
    /// and every Accessibility-emitting path fails closed when locked or paused.
    enum Phase {
        case active
        case sleeping(pendingDisplay: Display?)
        case waking(generation: UInt64, pendingDisplay: Display?)
        case stopped

        var isActive: Bool {
            if case .active = self {
                return true
            }
            return false
        }

        var isStopped: Bool {
            if case .stopped = self {
                return true
            }
            return false
        }

        var pendingDisplay: Display? {
            switch self {
            case let .sleeping(pending), let .waking(_, pending): pending
            case .active, .stopped: nil
            }
        }
    }

    /// Distinguishes an initial launch tiling pass from an unlock-deferred initial tiling pass.
    enum StartTrigger {
        case launch(session: WMSessionSnapshot?)
        case unlock(session: WMSessionSnapshot?)

        var session: WMSessionSnapshot? {
            switch self {
            case let .launch(session), let .unlock(session): session
            }
        }

        var isAfterUnlock: Bool {
            if case .unlock = self {
                return true
            }
            return false
        }
    }

    /// Disjoint coordinator hooks invoked for session I/O, workspace summary publishing, and
    /// async verification scheduling (never touching `inout` collaborator state).
    struct Hooks {
        let queue: DispatchQueue
        let logger: Logger
        let focusHooks: FocusCoordinator.Hooks
        let onScheduleVerification: (UInt64) -> Void
        let onSetPreservingEmptySession: (Bool) -> Void
        let onPublishSummary: (WMState) -> Void
        let onScheduleImmediateSessionSave: (WMState, WindowPlacementStore, ProcessWatcher) -> Void
        let onFlushSession: (WMState, WindowPlacementStore, ProcessWatcher) -> Void
    }

    private(set) var phase: Phase = .active
    private var deferredInitialStart = false
    private var pendingInitialSession: WMSessionSnapshot?
    private var nextWakeGeneration: UInt64 = 0
    private var spaceChangeGeneration: UInt64 = 0

    var isActive: Bool {
        phase.isActive
    }

    var isStopped: Bool {
        phase.isStopped
    }

    /// Canonical active-and-unlocked gate: fails closed into `.sleeping` if the macOS lock screen
    /// engaged before its distributed notification arrived.
    mutating func ensureActiveUnlocked(
        pendingDisplay: Display? = nil,
        world: inout TilingWorld,
        controllers: inout TilingControllers,
        hooks: Hooks
    ) -> Bool {
        guard phase.isActive else { return false }
        if world.configuration.isScreenLocked() {
            willSleep(pendingDisplay: pendingDisplay, world: &world, controllers: &controllers, hooks: hooks)
            return false
        }
        return true
    }

    /// Defers initial replay/discovery into `.sleeping` while protecting any non-empty persisted
    /// session on disk from being overwritten before the user unlocks.
    mutating func deferInitialStart(
        session: WMSessionSnapshot?,
        world: inout TilingWorld,
        controllers: inout TilingControllers,
        onSetPreservingEmptySession: (Bool) -> Void
    ) {
        deferredInitialStart = true
        pendingInitialSession = session
        onSetPreservingEmptySession(session.map { !$0.windows.isEmpty } ?? false)
        if case .sleeping = phase {
            return
        }
        phase = .sleeping(pendingDisplay: phase.pendingDisplay)
        clearPendingNotifications(world: &world, controllers: &controllers)
    }

    /// Runs the shared initial replay-or-reconcile startup pipeline, then rescues any leftover
    /// crash-rescue or stranded windows tiling did not adopt.
    mutating func beginInitialTiling(
        targetProcesses: [pid_t],
        trigger: StartTrigger,
        world: inout TilingWorld,
        controllers: inout TilingControllers,
        hooks: Hooks
    ) {
        let session = trigger.session
        guard ensureActiveUnlocked(world: &world, controllers: &controllers, hooks: hooks) else {
            deferInitialStart(session: session, world: &world, controllers: &controllers, onSetPreservingEmptySession: hooks.onSetPreservingEmptySession)
            return
        }
        let replayed: Bool
        if let session, replayInitialSession(session, targetProcesses: targetProcesses, world: &world, controllers: &controllers, hooks: hooks) {
            replayed = true
        } else {
            guard ensureActiveUnlocked(world: &world, controllers: &controllers, hooks: hooks) else {
                deferInitialStart(session: session, world: &world, controllers: &controllers, onSetPreservingEmptySession: hooks.onSetPreservingEmptySession)
                return
            }
            if controllers.focus.reconcile(targetProcesses, in: &world, activation: &controllers.activation, hooks: hooks.focusHooks) {
                willSleep(world: &world, controllers: &controllers, hooks: hooks)
            }
            guard ensureActiveUnlocked(world: &world, controllers: &controllers, hooks: hooks) else {
                if world.placements.isEmpty {
                    deferInitialStart(session: session, world: &world, controllers: &controllers, onSetPreservingEmptySession: hooks.onSetPreservingEmptySession)
                }
                return
            }
            hooks.onSetPreservingEmptySession(false)
            hooks.onScheduleImmediateSessionSave(world.state, world.placements, world.processes)
            replayed = false
        }
        guard ensureActiveUnlocked(world: &world, controllers: &controllers, hooks: hooks) else { return }
        retryDeferredRescue(configuration: world.configuration, hooks: hooks)
        StrandedWindows.retry(clampTo: world.configuration.display)
        if trigger.isAfterUnlock {
            hooks.onScheduleVerification(controllers.auditor.nextVerificationGeneration())
        }
        let mode = replayed ? "session" : "fresh"
        let triggerLabel = trigger.isAfterUnlock ? "unlock" : "launch"
        let windowCount = world.placements.count
        hooks.logger.info("Window tiling started: mode=\(mode, privacy: .public) trigger=\(triggerLabel, privacy: .public) applications=\(targetProcesses.count, privacy: .public) windows=\(windowCount, privacy: .public)")
    }

    /// Pauses layout churn while the Mac, its displays, or the lock screen are inactive.
    mutating func willSleep(
        pendingDisplay: Display? = nil,
        world: inout TilingWorld,
        controllers: inout TilingControllers,
        hooks: Hooks
    ) {
        guard !phase.isStopped else { return }
        controllers.auditor.invalidatePendingVerification()
        let mergedDisplay = pendingDisplay ?? phase.pendingDisplay
        if case .sleeping = phase {
            if pendingDisplay != nil {
                phase = .sleeping(pendingDisplay: mergedDisplay)
            }
            return
        }
        phase = .sleeping(pendingDisplay: mergedDisplay)
        clearPendingNotifications(world: &world, controllers: &controllers)
        CrashRescue.flushToDisk()
        hooks.onFlushSession(world.state, world.placements, world.processes)
        let windowCount = world.placements.count
        hooks.logger.info("Window tiling paused for sleep: operation=sleep windows=\(windowCount, privacy: .public)")
    }

    /// Enters wake settling after sleep/unlock so external displays finish re-enumerating before
    /// frames are re-applied. Returns the wake generation to schedule, or `nil` when stopped.
    mutating func beginWake(display: Display?, world: inout TilingWorld, controllers: inout TilingControllers) -> UInt64? {
        guard !phase.isStopped else { return nil }
        let latestDisplay = display ?? phase.pendingDisplay
        nextWakeGeneration &+= 1
        let generation = nextWakeGeneration
        phase = .waking(generation: generation, pendingDisplay: latestDisplay)
        clearPendingNotifications(world: &world, controllers: &controllers)
        return generation
    }

    /// Completes wake settling once external monitors finish handshaking, running any deferred
    /// locked-at-launch startup or reconciling updated display geometry and frames.
    mutating func completeWake(
        generation: UInt64,
        world: inout TilingWorld,
        controllers: inout TilingControllers,
        hooks: Hooks
    ) {
        guard case let .waking(currentGeneration, pendingDisplay) = phase, currentGeneration == generation else { return }
        if world.configuration.isScreenLocked() {
            phase = .sleeping(pendingDisplay: pendingDisplay)
            return
        }
        phase = .active
        clearPendingNotifications(world: &world, controllers: &controllers)
        world.placements.resetRetryBudgets()
        reattachObserversAfterWake(pendingDisplay: pendingDisplay, world: &world, controllers: &controllers, hooks: hooks)
        guard ensureActiveUnlocked(pendingDisplay: pendingDisplay, world: &world, controllers: &controllers, hooks: hooks) else { return }
        if deferredInitialStart {
            completeDeferredStart(pendingDisplay: pendingDisplay, world: &world, controllers: &controllers, hooks: hooks)
            return
        }
        var wakeInputs: [Input] = []
        if let display = pendingDisplay, display != world.configuration.display {
            world.configuration.display = display
            StrandedWindows.updateDisplay(display)
            wakeInputs.append(.event(.displaysChanged(display.screens)))
        }
        if world.configuration.gaps != world.state.gaps {
            wakeInputs.append(.event(.gapsChanged(world.configuration.gaps)))
        }
        if !wakeInputs.isEmpty {
            world.step(wakeInputs, raise: false, hooks: hooks.focusHooks.step)
        }
        guard ensureActiveUnlocked(world: &world, controllers: &controllers, hooks: hooks) else { return }
        retryDeferredRescue(configuration: world.configuration, hooks: hooks)
        if controllers.focus.reconcile(world.processes.watchedProcessIDs, in: &world, activation: &controllers.activation, hooks: hooks.focusHooks) {
            willSleep(world: &world, controllers: &controllers, hooks: hooks)
            return
        }
        guard ensureActiveUnlocked(world: &world, controllers: &controllers, hooks: hooks) else { return }
        world.replace(world.placements.managedWindowIDs, hooks: hooks.focusHooks.step)
        guard phase.isActive else { return }
        hooks.onScheduleVerification(controllers.auditor.nextVerificationGeneration())
        let displayCount = world.configuration.display.monitors.count
        let windowCount = world.placements.count
        hooks.logger.info("Window tiling resumed after wake: operation=wake displays=\(displayCount, privacy: .public) windows=\(windowCount, privacy: .public)")
    }

    /// Routes an incoming display topology update into deferred phase storage or immediate application.
    mutating func moveTo(
        _ display: Display,
        world: inout TilingWorld,
        controllers: inout TilingControllers,
        hooks: Hooks
    ) {
        switch phase {
        case .stopped: return
        case .sleeping: phase = .sleeping(pendingDisplay: display)
        case let .waking(generation, _): phase = .waking(generation: generation, pendingDisplay: display)
        case .active:
            applyDisplayUpdate(display, world: &world, controllers: &controllers, hooks: hooks)
        }
    }

    /// Advances and returns the Space-change generation token to coalesce native full-screen animations.
    mutating func nextSpaceChangeGeneration() -> UInt64 {
        spaceChangeGeneration &+= 1
        return spaceChangeGeneration
    }

    func isCurrentSpaceChange(_ generation: UInt64) -> Bool {
        spaceChangeGeneration == generation
    }

    /// Marks the run permanently stopped and returns any coalesced `pendingDisplay` for final restore.
    mutating func stop() -> Display? {
        let pending = phase.pendingDisplay
        phase = .stopped
        return pending
    }

    private mutating func replayInitialSession(
        _ session: WMSessionSnapshot,
        targetProcesses: [pid_t],
        world: inout TilingWorld,
        controllers: inout TilingControllers,
        hooks: Hooks
    ) -> Bool {
        guard ensureActiveUnlocked(world: &world, controllers: &controllers, hooks: hooks) else { return false }
        let discovered = WindowReconciler.discoverInitialWindows(targetProcesses, in: &world)
        guard ensureActiveUnlocked(world: &world, controllers: &controllers, hooks: hooks), let plan = WindowReconciler.buildInitialSessionReplay(session, discovered: discovered, in: &world) else { return false }
        world.state = plan.state
        let limits = world.apply(
            plan.effects,
            raise: true,
            outgoingFocus: nil,
            onScheduleRetry: hooks.focusHooks.step.onScheduleRetry
        ) { controllers.focus.noteRaised(target: $0, outgoing: $1) }
        if !limits.isEmpty {
            world.step(limits, raise: false, hooks: hooks.focusHooks.step)
        } else {
            world.placements.publishCrashRescue(display: world.configuration.display)
            hooks.onPublishSummary(world.state)
        }
        hooks.onSetPreservingEmptySession(plan.preserveEmptySession)
        if !plan.preserveEmptySession {
            hooks.onScheduleImmediateSessionSave(world.state, world.placements, world.processes)
        }
        return true
    }

    private mutating func completeDeferredStart(
        pendingDisplay: Display?,
        world: inout TilingWorld,
        controllers: inout TilingControllers,
        hooks: Hooks
    ) {
        deferredInitialStart = false
        let session = pendingInitialSession
        pendingInitialSession = nil
        if let display = pendingDisplay, display != world.configuration.display {
            world.configuration.display = display
            StrandedWindows.updateDisplay(display)
        }
        world.state = WMState(displays: world.configuration.display.screens, gaps: world.configuration.gaps)
            ?? WMState(screen: world.configuration.display.tilingArea, gaps: world.configuration.gaps)
        beginInitialTiling(targetProcesses: world.processes.watchedProcessIDs, trigger: .unlock(session: session), world: &world, controllers: &controllers, hooks: hooks)
    }

    private mutating func reattachObserversAfterWake(
        pendingDisplay: Display?,
        world: inout TilingWorld,
        controllers: inout TilingControllers,
        hooks: Hooks
    ) {
        let now = DispatchTime.now()
        for processID in world.processes.watchedProcessIDs {
            world.processes.clearExpiredBackoff(for: processID, now: now)
            if world.processes.needsObserver(processID) {
                guard ensureActiveUnlocked(pendingDisplay: pendingDisplay, world: &world, controllers: &controllers, hooks: hooks) else { return }
                world.processes.observe(processID)
                guard phase.isActive else { return }
            }
        }
    }

    private mutating func applyDisplayUpdate(
        _ display: Display,
        world: inout TilingWorld,
        controllers: inout TilingControllers,
        hooks: Hooks
    ) {
        guard ensureActiveUnlocked(pendingDisplay: display, world: &world, controllers: &controllers, hooks: hooks) else { return }
        world.placements.resetRetryBudgets()
        let previousIDs = Set(world.configuration.display.monitors.map(\.id))
        let previousPrimary = world.configuration.display.monitors.first?.id
        let previousCorners = world.configuration.display.hidingCorners
        let nextIDs = Set(display.monitors.map(\.id))
        let nextPrimary = display.monitors.first?.id
        world.configuration.display = display
        StrandedWindows.updateDisplay(display)
        retryDeferredRescue(configuration: world.configuration, hooks: hooks)
        world.step([.event(.displaysChanged(display.screens))], raise: false, hooks: hooks.focusHooks.step)
        guard ensureActiveUnlocked(world: &world, controllers: &controllers, hooks: hooks) else { return }
        if previousIDs != nextIDs || previousPrimary != nextPrimary {
            world.replace(world.placements.managedWindowIDs, hooks: hooks.focusHooks.step)
        } else if previousCorners != display.hidingCorners {
            world.replace(world.placements.hiddenWindowIDs, hooks: hooks.focusHooks.step)
        }
        guard phase.isActive else { return }
        hooks.onScheduleVerification(controllers.auditor.nextVerificationGeneration())
    }

    private func retryDeferredRescue(configuration: WindowEngineConfiguration, hooks: Hooks) {
        guard let context = LaunchRescue.Context(configuration: configuration, queue: hooks.queue, logger: hooks.logger) else { return }
        LaunchRescue.retryDeferred(context: context, display: configuration.display)
    }

    private func clearPendingNotifications(world: inout TilingWorld, controllers: inout TilingControllers) {
        world.processes.clearPendingNotifications()
        controllers.focus.clearPostGraceCheck()
        controllers.activation.clear()
    }
}
