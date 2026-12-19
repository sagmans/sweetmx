// OS focus following, explicit app focusing, pre-command visible-focus synchronization,
// activation-probe dispatch, and close-departure focus recovery for `TilingRun`.
//
// Owns `focusTracker`, `activation`, and `postGraceFocusDeadline` privately and calls downward into
// `TilingWorld` and `WindowReconciler` so every focus and activation-retry transition executes
// without re-entering `TilingRun` or aliasing `inout` borrows.

import Dispatch
import WMCore

/// Mediates live macOS Accessibility focus events against `FocusTracker`, owns explicit activation
/// retry state (`ActivationRetryController`), and recovers focus onto visible replacements.
struct FocusCoordinator {
    enum Timing {
        /// Small margin past `FocusTracker.gracePeriod` so post-grace healing always runs after
        /// the arrival deadline has strictly elapsed.
        static let postGraceMargin: DispatchTimeInterval = .milliseconds(5)
    }

    /// Result of probing an unexpired pending explicit activation.
    enum PendingActivationOutcome {
        /// No unexpired pending activation matched the process, so callers fall back to reconcile.
        case idle
        /// Inventory reconciliation or focus probing ran for the pending activation.
        case probed
        /// Lock screen engaged mid-pass; caller must pause into `.sleeping`.
        case screenLocked
    }

    /// Result of reconciling window inventory during an explicit activation before focus probing.
    private enum ActivationInventoryOutcome {
        /// No visible window departed; proceed to focus probing.
        case needsProbe
        /// Departure recovery or follow-up focus evaluation already handled the activation.
        case handled
        /// Lock screen engaged mid-pass; caller must pause into `.sleeping`.
        case screenLocked
    }

    private var focusTracker = FocusTracker()
    private var activation = ActivationRetryController()
    /// Coalesced deadline for one post-grace passive focus check after an explicit visible click
    /// was suppressed during an in-flight SweetMX raise transition.
    private var postGraceFocusDeadline: DispatchTime?

    func isActivationPending(for processID: pid_t) -> Bool {
        activation.isPending(for: processID)
    }

    mutating func clearPending() {
        postGraceFocusDeadline = nil
        activation.clear()
    }

    mutating func clearActivation() {
        activation.clear()
    }

    /// Consumes the coalesced post-grace check only if `target` is still the latest deadline,
    /// letting superseded timers expire cleanly without retaining timer handles.
    mutating func consumePostGraceCheck(at target: DispatchTime) -> Bool {
        guard postGraceFocusDeadline == target else { return false }
        postGraceFocusDeadline = nil
        return true
    }

    /// Records ordered focus transitions returned by a raising model step or initial session replay.
    mutating func record(_ events: [StepFocusEvent]) {
        for event in events {
            switch event {
            case let .raised(target, outgoing):
                focusTracker.noteRaised(target: target, outgoing: outgoing, awaitingArrival: true)
            case let .emptyWorkspace(outgoing):
                focusTracker.noteEmptyWorkspace(outgoing: outgoing)
            }
        }
    }

    mutating func noteUnmanagedFocus(currentFocus: WindowID?, activeProcessID: pid_t) {
        focusTracker.noteUnmanagedFocus(currentFocus: currentFocus, activeProcessID: activeProcessID)
    }

    mutating func forget(_ window: WindowID) {
        focusTracker.forget(window)
    }

    mutating func forget(processID: pid_t) {
        activation.clear(for: processID)
        focusTracker.forget(processID: processID)
    }

    /// Raises `target` and records the transition in `focusTracker` only when raising succeeded.
    @discardableResult
    mutating func raiseAndTrack(_ target: WindowID, outgoing: WindowID?, awaitingArrival: Bool = true, in world: TilingWorld) -> Bool {
        guard world.placements.focus(target, processes: world.processes), let targetRef = world.placements.windowRef(for: target) else { return false }
        focusTracker.noteRaised(target: targetRef, outgoing: world.placements.windowRef(for: outgoing), awaitingArrival: awaitingArrival)
        return true
    }

    /// Switches to the workspace holding a live managed window of `processIDs` and focuses it.
    mutating func focusApplication(processIDs: Set<pid_t>, in world: inout TilingWorld) -> Bool {
        clearPending()
        for processID in processIDs {
            focusTracker.clearCloseFallback(for: processID)
        }
        let candidates = world.placements.managedCandidates(for: processIDs, processes: world.processes)
        guard let target = world.state.preferredWindow(among: candidates) else { return false }
        let outgoing = world.state.currentWorkspace.focusedWindow
        if outgoing != target {
            world.step([.event(.focused(target))])
        }
        return raiseAndTrack(target, outgoing: outgoing, in: world)
    }

    /// Reconciles `targetProcesses`, handles visible active-workspace departures, and follows live
    /// system focus unless the screen locked mid-pass.
    mutating func reconcile(_ targetProcesses: [pid_t], trigger: FocusTracker.Trigger = .passive, in world: inout TilingWorld) -> PassOutcome {
        guard !world.configuration.isScreenLocked() else { return .screenLocked }
        let departed = WindowReconciler.reconcileWindows(targetProcesses, in: &world) { focusTracker.forget($0) }
        // Re-check lock state after AX reconciliation so focus follow/recovery never runs mid-lock.
        guard !world.configuration.isScreenLocked() else { return .screenLocked }
        if handleVisibleDepartures(departed, in: &world) {
            return world.configuration.isScreenLocked() ? .screenLocked : .completed
        }
        return followSystemFocus(trigger: trigger, in: &world)
    }

    /// Synchronizes model focus with the live macOS focused window when currently visible on
    /// `state.currentCoord` before a window-targeting command runs.
    mutating func syncVisibleFocusBeforeCommand(in world: inout TilingWorld) -> PassOutcome {
        guard let processID = AccessibleApplication.focusedProcess(among: world.processes.watchedProcessIDs), let application = world.processes.application(for: processID) else { return .completed }
        let pendingFocus = world.processes.consumePendingReconcile(for: processID)
        if pendingFocus != nil {
            guard !world.configuration.isScreenLocked() else { return .screenLocked }
            let departed = WindowReconciler.reconcileWindows([processID], in: &world) { focusTracker.forget($0) }
            guard !world.configuration.isScreenLocked() else { return .screenLocked }
            if handleVisibleDepartures(departed, in: &world) {
                return world.configuration.isScreenLocked() ? .screenLocked : .completed
            }
        }
        guard let focused = resolveCommandFocusedWindow(for: processID, application: application, processes: world.processes),
              let known = world.placements.entry(for: focused),
              world.placements.isVisibleOnCurrentWorkspace(focused, in: world.state)
        else { return .completed }
        let ref = FocusTracker.WindowRef(window: focused, processID: known.processID)
        if focusTracker.syncVisibleFocus(ref, currentFocus: world.state.currentWorkspace.focusedWindow, isExplicit: pendingFocus == true) {
            world.step([.event(.focused(focused))])
        }
        return .completed
    }

    /// Handles an explicit app activation: clears superseded retries, reconciles inventory, and
    /// probes focus with bounded deferral.
    mutating func handleApplicationActivated(_ processID: pid_t, in world: inout TilingWorld) -> PassOutcome {
        activation.clearOtherIfUnsuppressed(processID, isSuppressed: focusTracker.isProcessSuppressed(processID))
        _ = world.processes.consumePendingReconcile(for: processID)
        switch reconcileActivationInventory(for: processID, in: &world) {
        case .screenLocked: return .screenLocked
        case .handled: return .completed
        case .needsProbe: return probeActivationFocus(for: processID, mode: .initial, in: &world)
        }
    }

    /// Dispatches a scheduled activation-retry timer if its generation is still current.
    mutating func handleActivationRetry(generation: UInt64, in world: inout TilingWorld) -> PassOutcome {
        guard let processID = activation.beginRetry(generation: generation) else { return .completed }
        return probePendingActivation(for: processID, now: .now(), in: &world) == .screenLocked ? .screenLocked : .completed
    }

    /// Runs one pending-activation probe for `processID` when an unexpired pending activation is
    /// active and enforces its liveness invariant.
    mutating func probePendingActivation(for processID: pid_t, now: DispatchTime, in world: inout TilingWorld) -> PendingActivationOutcome {
        let check = activation.beginProbe(for: processID, now: now)
        guard check.shouldProbe else { return .idle }
        _ = world.processes.consumePendingReconcile(for: processID)
        switch reconcileActivationInventory(for: processID, in: &world) {
        case .screenLocked: return .screenLocked
        case .handled: return .probed
        case .needsProbe:
            let outcome = probeActivationFocus(for: processID, mode: .retry(allowFallback: check.allowFallback), in: &world)
            activation.finishProbe(for: processID, isAnswering: world.processes.isAnswering(processID))
            return outcome == .screenLocked ? .screenLocked : .probed
        }
    }

    /// Evaluates live system focus so `WMState` follows external activations while avoiding
    /// bounce-backs caused by SweetMX's own workspace switches.
    mutating func followSystemFocus(trigger: FocusTracker.Trigger, in world: inout TilingWorld) -> PassOutcome {
        guard !world.configuration.isScreenLocked() else { return .screenLocked }
        let currentFocus = world.state.currentWorkspace.focusedWindow
        let candidates = trigger.processID.map { [$0] } ?? world.processes.watchedProcessIDs
        let frontmostPID = AccessibleApplication.focusedProcess(among: candidates)
        if let expectedPID = trigger.processID, frontmostPID != expectedPID {
            return .completed
        }
        guard let processID = frontmostPID else { return .completed }
        guard let application = world.processes.application(for: processID) else {
            focusTracker.noteUnmanagedFocus(currentFocus: currentFocus, activeProcessID: processID)
            return .completed
        }
        let isExplicit = trigger.processID != nil
        if !isExplicit, activation.isPending(for: processID) {
            guard !activation.hasActive(for: processID, now: .now()) else { return .completed }
            activation.clear()
        }
        guard let focusedResult = world.processes.attempt(processID, { () throws(AccessibilityFailure) -> WindowID? in try application.focusedWindow() }) else {
            _ = activation.preserveOrClear(for: processID, isExplicit: isExplicit, stalledOnly: true, isAnswering: world.processes.isAnswering(processID))
            return .completed
        }
        guard let focused = focusedResult else {
            if !activation.preserveOrClear(for: processID, isExplicit: isExplicit, stalledOnly: false, isAnswering: world.processes.isAnswering(processID)) {
                focusTracker.noteUnmanagedFocus(currentFocus: currentFocus, activeProcessID: processID)
            }
            return .completed
        }
        return applyResolvedFocus(FocusTracker.WindowRef(window: focused, processID: processID), trigger: trigger, in: &world)
    }

    private mutating func reconcileActivationInventory(for processID: pid_t, in world: inout TilingWorld) -> ActivationInventoryOutcome {
        guard !world.configuration.isScreenLocked() else { return .screenLocked }
        let departed = WindowReconciler.reconcileWindows([processID], in: &world) { focusTracker.forget($0) }
        guard let departedWindows = departed[processID] else { return .needsProbe }
        focusTracker.noteVisibleWindowDeparted(processID: processID)
        if AccessibleApplication.focusedProcess(among: [processID]) == processID,
           recoverFocusAfterVisibleDeparture(for: processID, departedWindows: departedWindows, in: &world)
        {
            return world.configuration.isScreenLocked() ? .screenLocked : .handled
        }
        activation.clear(for: processID)
        return followSystemFocus(trigger: .explicit(processID), in: &world) == .screenLocked ? .screenLocked : .handled
    }

    private mutating func probeActivationFocus(for processID: pid_t, mode: ActivationRetryController.ProbeMode, in world: inout TilingWorld) -> PassOutcome {
        guard !world.configuration.isScreenLocked() else { return .screenLocked }
        let currentFocus = world.state.currentWorkspace.focusedWindow
        let outcome = activation.probeFocus(for: processID, mode: mode, in: world) { focusTracker.isProcessSuppressed($0, now: $1) }
        switch outcome {
        case let .deferred(deadline, generation):
            world.scheduler.at(deadline, .activationRetry(generation))
            return .completed
        case let .resolved(focused):
            return applyResolvedFocus(FocusTracker.WindowRef(window: focused, processID: processID), trigger: .explicit(processID), in: &world)
        case .unmanagedFocus:
            focusTracker.noteUnmanagedFocus(currentFocus: currentFocus, activeProcessID: processID)
            return .completed
        case .none:
            return .completed
        }
    }

    private mutating func applyResolvedFocus(_ reported: FocusTracker.WindowRef, trigger: FocusTracker.Trigger, in world: inout TilingWorld) -> PassOutcome {
        let currentFocus = world.state.currentWorkspace.focusedWindow
        activation.clear(for: reported.processID)
        guard let known = world.placements.entry(for: reported.window), known.placement.isManagedInTree else {
            focusTracker.noteUnmanagedFocus(currentFocus: currentFocus, activeProcessID: reported.processID)
            return .completed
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
                    world.scheduler.at(target, .postGraceFocus(target))
                }
            }
            return .completed
        case .recoverCloseFallback:
            _ = recoverFocusAfterVisibleDeparture(for: ref.processID, departedWindows: [], in: &world)
            return world.configuration.isScreenLocked() ? .screenLocked : .completed
        case .follow:
            postGraceFocusDeadline = nil
            world.step([.event(.focused(reported.window))])
            if wasHidden {
                activation.clear()
                raiseAndTrack(reported.window, outgoing: currentFocus ?? previousObserved?.window, awaitingArrival: false, in: world)
            }
            return .completed
        case let .restore(target):
            postGraceFocusDeadline = nil
            guard let targetRef = world.placements.windowRef(for: target),
                  world.placements.attempt(on: target, via: world.processes, { window throws(AccessibilityFailure) in try window.raise() }) != nil
            else { return .completed }
            focusTracker.noteBounceRestored(targetRef)
            return .completed
        }
    }

    private mutating func handleVisibleDepartures(_ departedVisible: [pid_t: Set<WindowID>], in world: inout TilingWorld) -> Bool {
        guard !departedVisible.isEmpty, !world.configuration.isScreenLocked() else { return false }
        guard let frontmostPID = AccessibleApplication.focusedProcess(among: world.processes.watchedProcessIDs) else {
            for processID in departedVisible.keys {
                focusTracker.noteVisibleWindowDeparted(processID: processID)
            }
            return false
        }
        guard let departedWindows = departedVisible[frontmostPID] else { return false }
        focusTracker.noteVisibleWindowDeparted(processID: frontmostPID)
        return recoverFocusAfterVisibleDeparture(for: frontmostPID, departedWindows: departedWindows, in: &world)
    }

    private mutating func recoverFocusAfterVisibleDeparture(for frontmostPID: pid_t, departedWindows: Set<WindowID>, in world: inout TilingWorld) -> Bool {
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
              world.placements.focus(replacement, processes: world.processes),
              let targetRef = world.placements.windowRef(for: replacement)
        else { return false }
        focusTracker.noteCloseRecoveryRaised(target: targetRef, outgoing: world.placements.windowRef(for: hiddenFallback), departedProcessID: frontmostPID)
        if replacement != world.state.currentWorkspace.focusedWindow {
            world.step([.event(.focused(replacement))])
        }
        postGraceFocusDeadline = nil
        activation.clear(for: frontmostPID)
        return true
    }

    /// Falls back to WindowServer z-order only while `processID` sits in stall backoff so stalled
    /// apps never pay extra AX IPC before commands while responsive apps stay strictly AX-accurate.
    private func resolveCommandFocusedWindow(for processID: pid_t, application: AccessibleApplication, processes: ProcessWatcher) -> WindowID? {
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

    /// Prefers the workspace's previously focused window before scanning `visibleWindows` so
    /// close-recovery restores focus where the user was last working.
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
