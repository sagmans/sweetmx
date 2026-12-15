// OS focus following, explicit app focusing, pre-command visible-focus synchronization,
// activation-probe dispatch, and close-departure focus recovery for `TilingRun`.
//
// Owns `focusTracker` and `postGraceFocusDeadline` privately and calls downward into
// `TilingWorld`, `WindowReconciler`, and `ActivationRetryController` so every focus transition
// executes without re-entering `TilingRun` or aliasing `inout` borrows.

import Dispatch
import WMCore

/// Mediates live macOS Accessibility focus events against `FocusTracker`, orchestrates explicit
/// activation retries, and recovers keyboard focus onto visible replacements after departures.
struct FocusCoordinator {
    enum Timing {
        /// Small margin past `FocusTracker.gracePeriod` so post-grace healing always runs after
        /// the arrival deadline has strictly elapsed.
        static let postGraceMargin: DispatchTimeInterval = .milliseconds(5)
    }

    /// Async timer scheduling and step observation hooks touching only immutable or disjoint
    /// coordinator state (`queue`, `lastPublishedSummary`, `preservingEmptyStartupSession`, `sessionWriter`).
    struct Hooks {
        let step: TilingStepHooks
        let onSchedulePostGrace: (DispatchTime) -> Void
        let onScheduleActivationRetry: (DispatchTime, UInt64) -> Void
    }

    private var focusTracker = FocusTracker()
    /// Coalesced deadline for one post-grace passive focus check after an explicit visible click
    /// was suppressed during an in-flight SweetMX raise transition.
    private var postGraceFocusDeadline: DispatchTime?

    mutating func clearPostGraceCheck() {
        postGraceFocusDeadline = nil
    }

    mutating func consumePostGraceCheck(at target: DispatchTime) -> Bool {
        guard postGraceFocusDeadline == target else { return false }
        postGraceFocusDeadline = nil
        return true
    }

    mutating func noteEmptyWorkspace(outgoing: FocusTracker.WindowRef?) {
        focusTracker.noteEmptyWorkspace(outgoing: outgoing)
    }

    mutating func noteUnmanagedFocus(currentFocus: WindowID?, activeProcessID: pid_t) {
        focusTracker.noteUnmanagedFocus(currentFocus: currentFocus, activeProcessID: activeProcessID)
    }

    mutating func noteRaised(target: FocusTracker.WindowRef, outgoing: FocusTracker.WindowRef?, awaitingArrival: Bool = true) {
        focusTracker.noteRaised(target: target, outgoing: outgoing, awaitingArrival: awaitingArrival)
    }

    mutating func forget(_ window: WindowID) {
        focusTracker.forget(window)
    }

    mutating func forget(processID: pid_t) {
        focusTracker.forget(processID: processID)
    }

    /// Raises `target` and records the transition in `focusTracker` only when raising succeeded.
    @discardableResult
    mutating func raiseAndTrack(_ target: WindowID, outgoing: WindowID?, awaitingArrival: Bool = true, in world: inout TilingWorld) -> Bool {
        guard world.placements.focus(target, processes: &world.processes), let targetRef = world.placements.windowRef(for: target) else { return false }
        focusTracker.noteRaised(target: targetRef, outgoing: world.placements.windowRef(for: outgoing), awaitingArrival: awaitingArrival)
        return true
    }

    /// Switches to the workspace holding a live managed window of `processIDs` and focuses it.
    mutating func focusApplication(
        processIDs: Set<pid_t>,
        in world: inout TilingWorld,
        activation: inout ActivationRetryController,
        hooks: Hooks
    ) -> Bool {
        postGraceFocusDeadline = nil
        activation.clear()
        for processID in processIDs {
            focusTracker.clearCloseFallback(for: processID)
        }
        let candidates = world.placements.managedCandidates(for: processIDs, processes: world.processes)
        guard let target = world.state.preferredWindow(among: candidates) else { return false }
        let outgoing = world.state.currentWorkspace.focusedWindow
        if outgoing != target {
            world.step([.event(.focused(target))], raise: false, hooks: hooks.step)
        }
        return raiseAndTrack(target, outgoing: outgoing, in: &world)
    }

    /// Reconciles `targetProcesses`, handles visible active-workspace departures, and follows live
    /// system focus unless the screen locked mid-pass (returns `true` if screen lock detected).
    @discardableResult
    mutating func reconcile(
        _ targetProcesses: [pid_t],
        trigger: FocusTracker.Trigger = .passive,
        in world: inout TilingWorld,
        activation: inout ActivationRetryController,
        hooks: Hooks
    ) -> Bool {
        guard !world.configuration.isScreenLocked() else { return true }
        let departed = WindowReconciler.reconcileWindows(targetProcesses, in: &world, onUntrackFocus: { focusTracker.forget($0) }, hooks: hooks.step)
        guard !world.configuration.isScreenLocked() else { return true }
        if handleVisibleDepartures(departed, in: &world, activation: &activation, hooks: hooks) {
            return world.configuration.isScreenLocked()
        }
        return followSystemFocus(trigger: trigger, in: &world, activation: &activation, hooks: hooks)
    }

    /// Synchronizes model focus with the live macOS focused window when currently visible on
    /// `state.currentCoord` before a window-targeting command runs. Returns `true` if screen locked.
    @discardableResult
    mutating func syncVisibleFocusBeforeCommand(
        in world: inout TilingWorld,
        activation: inout ActivationRetryController,
        hooks: Hooks
    ) -> Bool {
        guard let processID = AccessibleApplication.focusedProcess(), let application = world.processes.application(for: processID) else { return false }
        if world.processes.consumePendingReconcile(for: processID) != nil {
            guard !world.configuration.isScreenLocked() else { return true }
            let departed = WindowReconciler.reconcileWindows([processID], in: &world, onUntrackFocus: { focusTracker.forget($0) }, hooks: hooks.step)
            guard !world.configuration.isScreenLocked() else { return true }
            if handleVisibleDepartures(departed, in: &world, activation: &activation, hooks: hooks) {
                return world.configuration.isScreenLocked()
            }
        }
        guard let focused = resolveCommandFocusedWindow(for: processID, application: application, processes: &world.processes),
              let known = world.placements.entry(for: focused),
              world.placements.isVisibleOnCurrentWorkspace(focused, in: world.state)
        else { return false }
        let ref = FocusTracker.WindowRef(window: focused, processID: known.processID)
        if focusTracker.syncVisibleFocus(ref, currentFocus: world.state.currentWorkspace.focusedWindow) {
            world.step([.event(.focused(focused))], raise: false, hooks: hooks.step)
        }
        return false
    }

    /// Handles an explicit app activation: clears superseded retries, reconciles inventory, and
    /// probes focus with bounded deferral. Returns `true` if screen lock detected.
    @discardableResult
    mutating func handleApplicationActivated(
        _ processID: pid_t,
        in world: inout TilingWorld,
        activation: inout ActivationRetryController,
        hooks: Hooks
    ) -> Bool {
        activation.clearOtherIfUnsuppressed(processID, isSuppressed: focusTracker.isProcessSuppressed(processID))
        _ = world.processes.consumePendingReconcile(for: processID)
        let inventory = reconcileActivationInventory(for: processID, in: &world, activation: &activation, hooks: hooks)
        if inventory.locked {
            return true
        }
        if inventory.handled {
            return false
        }
        return probeActivationFocus(for: processID, mode: .initial, in: &world, activation: &activation, hooks: hooks)
    }

    /// Runs one pending-activation probe for `processID` when an unexpired pending activation is
    /// active and enforces its liveness invariant.
    @discardableResult
    mutating func probePendingActivation(
        for processID: pid_t,
        now: DispatchTime,
        in world: inout TilingWorld,
        activation: inout ActivationRetryController,
        hooks: Hooks
    ) -> (probed: Bool, screenLocked: Bool) {
        let check = activation.beginProbe(for: processID, now: now)
        guard check.shouldProbe else { return (false, false) }
        _ = world.processes.consumePendingReconcile(for: processID)
        let inventory = reconcileActivationInventory(for: processID, in: &world, activation: &activation, hooks: hooks)
        if inventory.locked {
            return (true, true)
        }
        if inventory.handled {
            return (true, false)
        }
        let locked = probeActivationFocus(for: processID, mode: .retry(allowFallback: check.allowFallback), in: &world, activation: &activation, hooks: hooks)
        activation.finishProbe(for: processID, isAnswering: world.processes.isAnswering(processID))
        return (true, locked)
    }

    /// Evaluates live system focus so `WMState` follows external activations while avoiding
    /// bounce-backs caused by SweetMX's own workspace switches. Returns `true` if screen locked.
    @discardableResult
    mutating func followSystemFocus(
        trigger: FocusTracker.Trigger,
        in world: inout TilingWorld,
        activation: inout ActivationRetryController,
        hooks: Hooks
    ) -> Bool {
        guard !world.configuration.isScreenLocked() else { return true }
        let currentFocus = world.state.currentWorkspace.focusedWindow
        let frontmostPID = AccessibleApplication.focusedProcess()
        if let expectedPID = trigger.processID, frontmostPID != expectedPID {
            return false
        }
        guard let processID = frontmostPID else { return false }
        guard let application = world.processes.application(for: processID) else {
            focusTracker.noteUnmanagedFocus(currentFocus: currentFocus, activeProcessID: processID)
            return false
        }
        let isExplicit = trigger.processID != nil
        if !isExplicit, activation.isPending(for: processID) {
            guard !activation.hasActive(for: processID, now: .now()) else { return false }
            activation.clear()
        }
        guard let focusedResult = world.processes.attempt(processID, { () throws(AccessibilityFailure) -> WindowID? in try application.focusedWindow() }) else {
            _ = activation.preserveOrClear(for: processID, isExplicit: isExplicit, stalledOnly: true, isAnswering: world.processes.isAnswering(processID))
            return false
        }
        guard let focused = focusedResult else {
            if !activation.preserveOrClear(for: processID, isExplicit: isExplicit, stalledOnly: false, isAnswering: world.processes.isAnswering(processID)) {
                focusTracker.noteUnmanagedFocus(currentFocus: currentFocus, activeProcessID: processID)
            }
            return false
        }
        return applyResolvedFocus(FocusTracker.WindowRef(window: focused, processID: processID), trigger: trigger, in: &world, activation: &activation, hooks: hooks)
    }

    private mutating func reconcileActivationInventory(
        for processID: pid_t,
        in world: inout TilingWorld,
        activation: inout ActivationRetryController,
        hooks: Hooks
    ) -> (handled: Bool, locked: Bool) {
        guard !world.configuration.isScreenLocked() else { return (false, true) }
        let departed = WindowReconciler.reconcileWindows([processID], in: &world, onUntrackFocus: { focusTracker.forget($0) }, hooks: hooks.step)
        guard let departedWindows = departed[processID] else { return (false, false) }
        focusTracker.noteVisibleWindowDeparted(processID: processID)
        if AccessibleApplication.focusedProcess() == processID,
           recoverFocusAfterVisibleDeparture(for: processID, departedWindows: departedWindows, in: &world, activation: &activation, hooks: hooks)
        {
            return (true, world.configuration.isScreenLocked())
        }
        activation.clear(for: processID)
        let locked = followSystemFocus(trigger: .explicit(processID), in: &world, activation: &activation, hooks: hooks)
        return (true, locked)
    }

    private mutating func probeActivationFocus(
        for processID: pid_t,
        mode: ActivationRetryController.ProbeMode,
        in world: inout TilingWorld,
        activation: inout ActivationRetryController,
        hooks: Hooks
    ) -> Bool {
        guard !world.configuration.isScreenLocked() else { return true }
        let currentFocus = world.state.currentWorkspace.focusedWindow
        let outcome = activation.probeFocus(for: processID, mode: mode, in: &world) {
            focusTracker.isProcessSuppressed($0, now: $1)
        }
        switch outcome {
        case let .deferred(deadline, generation):
            hooks.onScheduleActivationRetry(deadline, generation)
            return false
        case let .resolved(focused):
            return applyResolvedFocus(FocusTracker.WindowRef(window: focused, processID: processID), trigger: .explicit(processID), in: &world, activation: &activation, hooks: hooks)
        case .unmanagedFocus:
            focusTracker.noteUnmanagedFocus(currentFocus: currentFocus, activeProcessID: processID)
            return false
        case .none:
            return false
        }
    }

    private mutating func applyResolvedFocus(
        _ reported: FocusTracker.WindowRef,
        trigger: FocusTracker.Trigger,
        in world: inout TilingWorld,
        activation: inout ActivationRetryController,
        hooks: Hooks
    ) -> Bool {
        let currentFocus = world.state.currentWorkspace.focusedWindow
        activation.clear(for: reported.processID)
        guard let known = world.placements.entry(for: reported.window), known.placement.isManagedInTree else {
            focusTracker.noteUnmanagedFocus(currentFocus: currentFocus, activeProcessID: reported.processID)
            return false
        }
        let now = DispatchTime.now()
        let wasHidden = known.placement == .hidden
        let previousObserved = focusTracker.lastObserved
        let ref = FocusTracker.WindowRef(window: reported.window, processID: known.processID)
        switch focusTracker.decide(ref, isHidden: wasHidden, currentFocus: currentFocus, trigger: trigger, canRestore: !WindowServer.isDragging, now: now) {
        case .ignore:
            if !wasHidden, trigger.matches(ref.processID), reported.window != currentFocus, let deadline = focusTracker.arrivalDeadline(now: now) {
                let target = deadline + Timing.postGraceMargin
                if postGraceFocusDeadline.map({ $0 < target }) ?? true {
                    postGraceFocusDeadline = target
                    hooks.onSchedulePostGrace(target)
                }
            }
            return false
        case .recoverCloseFallback:
            _ = recoverFocusAfterVisibleDeparture(for: ref.processID, departedWindows: [], in: &world, activation: &activation, hooks: hooks)
            return world.configuration.isScreenLocked()
        case .follow:
            postGraceFocusDeadline = nil
            world.step([.event(.focused(reported.window))], raise: false, hooks: hooks.step)
            if wasHidden {
                activation.clear()
                raiseAndTrack(reported.window, outgoing: currentFocus ?? previousObserved?.window, awaitingArrival: false, in: &world)
            }
            return false
        case let .restore(target):
            postGraceFocusDeadline = nil
            guard let targetRef = world.placements.windowRef(for: target),
                  world.placements.attempt(on: target, via: &world.processes, { window throws(AccessibilityFailure) in try window.raise() }) != nil
            else { return false }
            focusTracker.noteBounceRestored(targetRef)
            return false
        }
    }

    private mutating func handleVisibleDepartures(
        _ departedVisible: [pid_t: Set<WindowID>],
        in world: inout TilingWorld,
        activation: inout ActivationRetryController,
        hooks: Hooks
    ) -> Bool {
        guard !departedVisible.isEmpty, !world.configuration.isScreenLocked() else { return false }
        guard let frontmostPID = AccessibleApplication.focusedProcess() else {
            for processID in departedVisible.keys {
                focusTracker.noteVisibleWindowDeparted(processID: processID)
            }
            return false
        }
        guard let departedWindows = departedVisible[frontmostPID] else { return false }
        focusTracker.noteVisibleWindowDeparted(processID: frontmostPID)
        return recoverFocusAfterVisibleDeparture(for: frontmostPID, departedWindows: departedWindows, in: &world, activation: &activation, hooks: hooks)
    }

    private mutating func recoverFocusAfterVisibleDeparture(
        for frontmostPID: pid_t,
        departedWindows: Set<WindowID>,
        in world: inout TilingWorld,
        activation: inout ActivationRetryController,
        hooks: Hooks
    ) -> Bool {
        let now = DispatchTime.now()
        guard !world.configuration.isScreenLocked(),
              !WindowServer.isDragging,
              focusTracker.arrivalDeadline(now: now) == nil,
              !activation.hasActiveForOtherProcess(than: frontmostPID, now: now),
              let replacement = visibleReplacementOnCurrentWorkspace(in: world),
              let application = world.processes.application(for: frontmostPID),
              !AccessibleApplication.hasExternalOrMenuFocus(outside: frontmostPID),
              let focusState = world.processes.attempt(frontmostPID, { () throws(AccessibilityFailure) in try application.focusedWindowState() })
        else { return false }
        let hiddenFallback: WindowID?
        switch focusState {
        case .unmanagedElement: return false
        case .none: hiddenFallback = nil
        case let .window(focused):
            if world.placements.isHidden(focused) {
                hiddenFallback = focused
            } else if departedWindows.contains(focused) {
                hiddenFallback = nil
            } else {
                return false
            }
        }
        guard focusTracker.consumeCloseRecovery(for: frontmostPID),
              world.placements.focus(replacement, processes: &world.processes),
              let targetRef = world.placements.windowRef(for: replacement)
        else { return false }
        focusTracker.noteCloseRecoveryRaised(target: targetRef, outgoing: world.placements.windowRef(for: hiddenFallback), departedProcessID: frontmostPID)
        if replacement != world.state.currentWorkspace.focusedWindow {
            world.step([.event(.focused(replacement))], raise: false, hooks: hooks.step)
        }
        postGraceFocusDeadline = nil
        activation.clear(for: frontmostPID)
        return true
    }

    private func resolveCommandFocusedWindow(for processID: pid_t, application: AccessibleApplication, processes: inout ProcessWatcher) -> WindowID? {
        if let answered = processes.attempt(processID, { () throws(AccessibilityFailure) -> WindowID? in try application.focusedWindow() }) {
            return answered
        }
        return processes.isAnswering(processID) ? nil : WindowServer.frontmostWindow(of: processID)
    }

    private func visibleReplacementOnCurrentWorkspace(in world: TilingWorld) -> WindowID? {
        if let local = visibleReplacement(in: world.state.currentWorkspace, world: world) {
            return local
        }
        for display in world.state.orderedDisplays where display.id != world.state.focusedDisplay {
            if let replacement = visibleReplacement(in: world.state.workspace(at: world.state.currentCoord, on: display.id), world: world) {
                return replacement
            }
        }
        return nil
    }

    private func visibleReplacement(in workspace: Workspace, world: TilingWorld) -> WindowID? {
        if let focused = workspace.focusedWindow, isEligibleReplacement(focused, world: world) {
            return focused
        }
        return workspace.visibleWindows.first { isEligibleReplacement($0, world: world) }
    }

    private func isEligibleReplacement(_ id: WindowID, world: TilingWorld) -> Bool {
        guard let known = world.placements.entry(for: id), case .tiled = known.placement, world.processes.isAnswering(known.processID) else { return false }
        return true
    }
}
