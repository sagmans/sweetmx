// Fail-closed lifecycle phase machine for startup deferral, sleep, screen lock, wake settling,
// Space changes, and display topology transitions in `TilingRun`.
//
// Owns `phase`, `deferredInitialStart`, `pendingInitialSession`, `nextWakeGeneration`, and
// `spaceChangeGeneration` privately so every Accessibility-emitting path shares one canonical
// active-and-unlocked gate without referencing `TilingRun`.

import Dispatch
import OSLog
import WMCore

/// Groups the runtime controllers (`PlacementAuditor`, `FocusCoordinator`) so `RunLifecycleGate`
/// passes one `inout` value while each collaborator keeps its own private state.
struct TilingControllers {
    var auditor = PlacementAuditor()
    var focus = FocusCoordinator()
}

/// Coordinates tiling run phases across locked-at-launch deferral, sleep, screen lock, wake
/// display handshakes, Space transitions, and display updates.
struct RunLifecycleGate {
    private enum Timing {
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
        /// Unlocked and executing Accessibility reconciliation and layout updates normally.
        case active
        /// Paused for sleep, display sleep, or lock screen; coalesces latest display topology.
        case sleeping(pendingDisplay: Display?)
        /// Waiting for external monitors to handshake before resuming; `generation` fences stale timers.
        case waking(generation: UInt64, pendingDisplay: Display?)
        /// Terminal stop state blocking any late async event from resurrecting the run.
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
        /// Run started directly while unlocked at launch.
        case launch(session: WMSessionSnapshot?)
        /// Deferred past launch lock; schedules a follow-up placement audit as WindowServer settles.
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

    private(set) var phase: Phase = .active
    private var deferredInitialStart = false
    private var pendingInitialSession: WMSessionSnapshot?
    private var nextWakeGeneration: UInt64 = 0
    private var spaceChangeGeneration: UInt64 = 0

    var isStopped: Bool {
        phase.isStopped
    }

    /// Canonical active-and-unlocked gate: fails closed into `.sleeping` if the macOS lock screen
    /// engaged before its distributed notification arrived.
    mutating func ensureActiveUnlocked(pendingDisplay: Display? = nil, world: inout TilingWorld, controllers: inout TilingControllers) -> Bool {
        guard phase.isActive else { return false }
        if world.configuration.isScreenLocked() {
            willSleep(pendingDisplay: pendingDisplay, world: &world, controllers: &controllers)
            return false
        }
        return true
    }

    /// Defers initial replay/discovery into `.sleeping` while protecting any non-empty persisted
    /// session on disk from being overwritten before the user unlocks.
    mutating func deferInitialStart(session: WMSessionSnapshot?, world: inout TilingWorld, controllers: inout TilingControllers) {
        deferredInitialStart = true
        pendingInitialSession = session
        world.output.preservingEmptyStartupSession = session.map { !$0.windows.isEmpty } ?? false
        if case .sleeping = phase {
            return
        }
        phase = .sleeping(pendingDisplay: phase.pendingDisplay)
        clearPendingNotifications(world: &world, controllers: &controllers)
    }

    /// Runs the shared initial replay-or-reconcile startup pipeline, then rescues any leftover
    /// crash-rescue or stranded windows tiling did not adopt.
    mutating func beginInitialTiling(targetProcesses: [pid_t], trigger: StartTrigger, world: inout TilingWorld, controllers: inout TilingControllers) {
        let session = trigger.session
        guard ensureActiveUnlocked(world: &world, controllers: &controllers) else {
            deferInitialStart(session: session, world: &world, controllers: &controllers)
            return
        }
        let replayed: Bool
        if let session, replayInitialSession(session, targetProcesses: targetProcesses, world: &world, controllers: &controllers) {
            replayed = true
        } else {
            guard ensureActiveUnlocked(world: &world, controllers: &controllers) else {
                deferInitialStart(session: session, world: &world, controllers: &controllers)
                return
            }
            if controllers.focus.reconcile(targetProcesses, in: &world) == .screenLocked {
                willSleep(world: &world, controllers: &controllers)
            }
            guard ensureActiveUnlocked(world: &world, controllers: &controllers) else {
                // Re-defer only when nothing was tracked yet so a non-empty session stays preserved on disk.
                if world.placements.isEmpty {
                    deferInitialStart(session: session, world: &world, controllers: &controllers)
                }
                return
            }
            world.output.preservingEmptyStartupSession = false
            world.scheduleSessionSave(immediate: true)
            replayed = false
        }
        guard ensureActiveUnlocked(world: &world, controllers: &controllers) else { return }
        world.retryDeferredRescue()
        StrandedWindows.retry(clampTo: world.configuration.display)
        if trigger.isAfterUnlock {
            world.scheduler.after(PlacementAuditor.Timing.displaySettleDelay, .verifyPlacement(controllers.auditor.nextVerificationGeneration()))
        }
        let mode = replayed ? "session" : "fresh"
        let triggerLabel = trigger.isAfterUnlock ? "unlock" : "launch"
        let windowCount = world.placements.count
        world.logger.info("Window tiling started: mode=\(mode, privacy: .public) trigger=\(triggerLabel, privacy: .public) applications=\(targetProcesses.count, privacy: .public) windows=\(windowCount, privacy: .public)")
    }

    /// Pauses layout churn while the Mac, its displays, or the lock screen are inactive.
    mutating func willSleep(pendingDisplay: Display? = nil, world: inout TilingWorld, controllers: inout TilingControllers) {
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
        // Flush both stores synchronously before suspend so `SIGKILL` or power loss during sleep
        // preserves every hidden window's original frame and layout state.
        CrashRescue.flushToDisk()
        world.flushSession()
        let windowCount = world.placements.count
        world.logger.info("Window tiling paused for sleep: operation=sleep windows=\(windowCount, privacy: .public)")
    }

    /// Enters wake settling after sleep/unlock so external displays finish re-enumerating before
    /// frames are re-applied.
    mutating func beginWake(display: Display?, world: inout TilingWorld, controllers: inout TilingControllers) {
        guard !phase.isStopped else { return }
        let latestDisplay = display ?? phase.pendingDisplay
        nextWakeGeneration &+= 1
        let generation = nextWakeGeneration
        phase = .waking(generation: generation, pendingDisplay: latestDisplay)
        clearPendingNotifications(world: &world, controllers: &controllers)
        world.scheduler.after(Timing.wakeSettleDelay, .completeWake(generation))
    }

    /// Completes wake settling once external monitors finish handshaking, running any deferred
    /// locked-at-launch startup or reconciling updated display geometry and frames.
    mutating func completeWake(generation: UInt64, world: inout TilingWorld, controllers: inout TilingControllers) {
        guard case let .waking(currentGeneration, pendingDisplay) = phase, currentGeneration == generation else { return }
        if world.configuration.isScreenLocked() {
            phase = .sleeping(pendingDisplay: pendingDisplay)
            return
        }
        phase = .active
        clearPendingNotifications(world: &world, controllers: &controllers)
        world.placements.resetRetryBudgets()
        reattachObserversAfterWake(pendingDisplay: pendingDisplay, world: &world, controllers: &controllers)
        guard ensureActiveUnlocked(pendingDisplay: pendingDisplay, world: &world, controllers: &controllers) else { return }
        if deferredInitialStart {
            completeDeferredStart(pendingDisplay: pendingDisplay, world: &world, controllers: &controllers)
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
            world.step(wakeInputs)
        }
        guard ensureActiveUnlocked(world: &world, controllers: &controllers) else { return }
        world.retryDeferredRescue()
        if controllers.focus.reconcile(world.processes.watchedProcessIDs, in: &world) == .screenLocked {
            willSleep(world: &world, controllers: &controllers)
            return
        }
        guard ensureActiveUnlocked(world: &world, controllers: &controllers) else { return }
        world.replace(world.placements.managedWindowIDs)
        guard phase.isActive else { return }
        world.scheduler.after(PlacementAuditor.Timing.displaySettleDelay, .verifyPlacement(controllers.auditor.nextVerificationGeneration()))
        let displayCount = world.configuration.display.monitors.count
        let windowCount = world.placements.count
        world.logger.info("Window tiling resumed after wake: operation=wake displays=\(displayCount, privacy: .public) windows=\(windowCount, privacy: .public)")
    }

    /// Routes an incoming display topology update into deferred phase storage or immediate application.
    mutating func moveTo(_ display: Display, world: inout TilingWorld, controllers: inout TilingControllers) {
        switch phase {
        case .stopped: return
        case .sleeping: phase = .sleeping(pendingDisplay: display)
        case let .waking(generation, _): phase = .waking(generation: generation, pendingDisplay: display)
        case .active: applyDisplayUpdate(display, world: &world, controllers: &controllers)
        }
    }

    /// Coalesces Space-change reconciliations so native full-screen animations settle first.
    mutating func scheduleSpaceChange(using scheduler: TilingScheduler) {
        spaceChangeGeneration &+= 1
        scheduler.after(Timing.spaceChangeDelay, .activeSpaceChanged(spaceChangeGeneration))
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

    private mutating func replayInitialSession(_ session: WMSessionSnapshot, targetProcesses: [pid_t], world: inout TilingWorld, controllers: inout TilingControllers) -> Bool {
        guard ensureActiveUnlocked(world: &world, controllers: &controllers) else { return false }
        let discovery = WindowReconciler.discoverInitialWindows(targetProcesses, in: world)
        guard ensureActiveUnlocked(world: &world, controllers: &controllers),
              let plan = WindowReconciler.buildInitialSessionReplay(session, discovery: discovery, in: &world)
        else { return false }
        world.state = plan.state
        world.deferredSession = plan.deferredSession
        let focusEvents = world.applySnapshotEffects(plan.effects, raise: true)
        controllers.focus.record(focusEvents)
        world.output.preservingEmptyStartupSession = plan.preserveEmptySession
        if !plan.preserveEmptySession {
            world.scheduleSessionSave(immediate: true)
        }
        if let deferredCount = plan.deferredSession?.pendingWindows.count, deferredCount > 0 {
            world.logger.info("Deferred unreachable same-boot session windows: count=\(deferredCount, privacy: .public)")
        }
        return true
    }

    private mutating func completeDeferredStart(pendingDisplay: Display?, world: inout TilingWorld, controllers: inout TilingControllers) {
        deferredInitialStart = false
        let session = pendingInitialSession
        pendingInitialSession = nil
        if let display = pendingDisplay, display != world.configuration.display {
            world.configuration.display = display
            StrandedWindows.updateDisplay(display)
        }
        world.state = WMState(displays: world.configuration.display.screens, gaps: world.configuration.gaps)
            ?? WMState(screen: world.configuration.display.tilingArea, gaps: world.configuration.gaps)
        beginInitialTiling(targetProcesses: world.processes.watchedProcessIDs, trigger: .unlock(session: session), world: &world, controllers: &controllers)
    }

    private mutating func reattachObserversAfterWake(pendingDisplay: Display?, world: inout TilingWorld, controllers: inout TilingControllers) {
        let now = DispatchTime.now()
        for processID in world.processes.watchedProcessIDs {
            world.processes.clearExpiredBackoff(for: processID, now: now)
            if world.processes.needsObserver(processID) {
                guard ensureActiveUnlocked(pendingDisplay: pendingDisplay, world: &world, controllers: &controllers) else { return }
                world.processes.observe(processID)
                guard phase.isActive else { return }
            }
        }
    }

    private mutating func applyDisplayUpdate(_ display: Display, world: inout TilingWorld, controllers: inout TilingControllers) {
        guard ensureActiveUnlocked(pendingDisplay: display, world: &world, controllers: &controllers) else { return }
        world.placements.resetRetryBudgets()
        let previousIDs = Set(world.configuration.display.monitors.map(\.id))
        let previousPrimary = world.configuration.display.monitors.first?.id
        let previousCorners = world.configuration.display.hidingCorners
        let nextIDs = Set(display.monitors.map(\.id))
        let nextPrimary = display.monitors.first?.id
        world.configuration.display = display
        StrandedWindows.updateDisplay(display)
        world.retryDeferredRescue()
        world.step([.event(.displaysChanged(display.screens))])
        guard ensureActiveUnlocked(world: &world, controllers: &controllers) else { return }
        if previousIDs != nextIDs || previousPrimary != nextPrimary {
            world.replace(world.placements.managedWindowIDs)
        } else if previousCorners != display.hidingCorners {
            // Only re-hide corner-parked windows when monitors stayed identical and just corners moved.
            world.replace(world.placements.hiddenWindowIDs)
        }
        guard phase.isActive else { return }
        world.scheduler.after(PlacementAuditor.Timing.displaySettleDelay, .verifyPlacement(controllers.auditor.nextVerificationGeneration()))
    }

    private func clearPendingNotifications(world: inout TilingWorld, controllers: inout TilingControllers) {
        world.processes.clearPendingNotifications()
        controllers.focus.clearPending()
    }
}
