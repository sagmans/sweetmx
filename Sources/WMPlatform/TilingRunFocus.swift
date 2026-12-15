// System focus following, explicit app focusing, and bounded cross-workspace activation retries
// for `TilingRun`. Kept separate from lifecycle/display watching so the focus state machine and
// pending-activation liveness invariants remain self-contained.

import AppKit
import WMCore

extension TilingRun {
    /// Switches to the workspace holding a live managed window of `processIDs` and focuses it.
    /// Returns `false` when no matching process owns a live, answering, non-floating window or
    /// raising fails, so App Search falls back to launching or activating via NSWorkspace.
    func focusApplication(processIDs: Set<pid_t>) -> Bool {
        guard ensureActiveUnlocked() else { return false }
        postGraceFocusDeadline = nil
        clearPendingActivation()
        for processID in processIDs {
            focusTracker.clearCloseFallback(for: processID)
        }
        let candidates = managedCandidates(for: processIDs)
        guard let target = state.preferredWindow(among: candidates) else { return false }
        let outgoing = state.currentWorkspace.focusedWindow
        if outgoing != target {
            step([.event(.focused(target))], raise: false)
        }
        return raiseAndTrack(target, outgoing: outgoing)
    }

    /// Handles an explicit app activation: cancels another app's pending activation (ignoring
    /// suppressed outgoing echoes), reconciles the app's windows, and probes focus with activation
    /// deferral enabled so activations that race ahead of `kAXFocusedApplicationAttribute` retry.
    func handleApplicationActivated(_ processID: pid_t) {
        if let pendingPID = pendingActivationPID,
           pendingPID != processID,
           !focusTracker.isProcessSuppressed(processID)
        {
            clearPendingActivation()
        }
        pendingReconcile.removeValue(forKey: processID)
        if reconcileActivationInventory(for: processID) {
            return
        }
        probeActivationFocus(for: processID, canStartNew: true, allowFallback: false)
    }

    /// Synchronizes model focus with the live macOS focused window when that window is currently
    /// visible on `state.currentCoord`, so window-targeting commands (such as `sendToWorkspace`,
    /// `move`, `split`, `resize`, and `zoom`) act on the window the user actually selected even if
    /// an earlier focus notification was debounced, suppressed during a grace window, stalled, or
    /// drifted after a background reconcile.
    ///
    /// Never jumps to another workspace, never un-zooms hidden siblings, never overrides a focused
    /// floating dialog/panel, and respects active SweetMX raise suppression so rapid keyboard
    /// sequences such as `focus right` followed immediately by `send 3` keep their target.
    func syncVisibleFocusBeforeCommand() {
        guard let processID = AccessibleApplication.focusedProcess(),
              let watched = applications[processID]
        else { return }
        if pendingReconcile.removeValue(forKey: processID) != nil,
           handleVisibleDepartures(reconcileWindows([processID]))
        {
            return
        }
        guard let focused = resolveCommandFocusedWindow(for: processID, application: watched.application),
              let known = tracked[focused],
              isVisibleOnCurrentWorkspace(focused)
        else { return }
        let ref = FocusTracker.WindowRef(window: focused, processID: known.processID)
        if focusTracker.syncVisibleFocus(ref, currentFocus: state.currentWorkspace.focusedWindow) {
            step([.event(.focused(focused))], raise: false)
        }
    }

    /// The model follows the window that has the keyboard, switching workspaces or widening zoom
    /// when an external activation brings a managed window forward while avoiding bounce-backs
    /// caused by SweetMX's own workspace switches. Non-activation notifications never arm new
    /// activation retries or extend an expired deadline.
    func followSystemFocus(trigger: FocusTracker.Trigger) {
        guard ensureActiveUnlocked() else { return }
        let currentFocus = state.currentWorkspace.focusedWindow
        let frontmostPID = AccessibleApplication.focusedProcess()
        if let expectedPID = trigger.processID, frontmostPID != expectedPID {
            return
        }
        guard let processID = frontmostPID else { return }
        guard let watched = applications[processID] else {
            focusTracker.noteUnmanagedFocus(currentFocus: currentFocus, activeProcessID: processID)
            return
        }
        let isExplicit = trigger.processID != nil
        // Yield passive checks while an unexpired explicit activation for `processID` is active so
        // background reconciles neither cancel the retry/backoff nor clobber `lastObserved`.
        if !isExplicit, pendingActivationPID == processID {
            guard !hasActivePendingActivation(for: processID, now: .now()) else { return }
            clearPendingActivation()
        }
        guard let focusedResult = attempt(processID, { () throws(AccessibilityFailure) -> WindowID? in
            try watched.application.focusedWindow()
        }) else {
            _ = preserveOrClearPending(for: processID, isExplicit: isExplicit, stalledOnly: true)
            return
        }
        guard let focused = focusedResult else {
            if !preserveOrClearPending(for: processID, isExplicit: isExplicit, stalledOnly: false) {
                focusTracker.noteUnmanagedFocus(currentFocus: currentFocus, activeProcessID: processID)
            }
            return
        }
        applyResolvedFocus(focused, processID: processID, currentFocus: currentFocus, trigger: trigger)
    }

    /// Resets all pending-activation fields and bumps the generation counter so any already-queued
    /// `later` retry closure becomes a no-op without retaining timer handles.
    func clearPendingActivation() {
        guard pendingActivationPID != nil || pendingActivationTimerArmed else { return }
        pendingActivationPID = nil
        pendingActivationTimerArmed = false
        pendingActivationAttempt = 0
        pendingActivationDeadline = DispatchTime(uptimeNanoseconds: 0)
        pendingActivationGeneration &+= 1
    }

    /// Clears pending activation only when `processID` currently owns it.
    func clearPendingActivation(for processID: pid_t) {
        if pendingActivationPID == processID {
            clearPendingActivation()
        }
    }

    /// Runs one pending-activation probe for `processID` when an unexpired pending activation is
    /// active and enforces the liveness invariant: a pending activation survives a probe only
    /// while a follow-up retry timer is armed or the app entered stall backoff.
    /// Returns `true` when an unexpired pending activation was probed.
    @discardableResult
    func probePendingActivation(for processID: pid_t, now: DispatchTime) -> Bool {
        guard pendingActivationPID == processID else { return false }
        guard pendingActivationDeadline > now else {
            clearPendingActivation()
            return false
        }
        // Reconcile the activated process before probing focus so closed retained windows drop,
        // reopened retained handles refresh, and newly opened link windows are tracked prior to
        // any fallback candidate selection.
        pendingReconcile.removeValue(forKey: processID)
        if reconcileActivationInventory(for: processID) {
            return true
        }
        let allowFallback = pendingActivationAttempt >= Timing.activationRetryLimit
        probeActivationFocus(for: processID, canStartNew: false, allowFallback: allowFallback)
        if pendingActivationPID == processID, !pendingActivationTimerArmed, isAnswering(processID) {
            clearPendingActivation()
        }
        return true
    }

    private func hasActivePendingActivation(for processID: pid_t, now: DispatchTime) -> Bool {
        pendingActivationPID == processID && pendingActivationDeadline > now
    }

    /// Keeps an already-unexpired pending activation alive across a non-activation explicit
    /// notification (never arming or extending one), and clears pending state otherwise.
    private func preserveOrClearPending(for processID: pid_t, isExplicit: Bool, stalledOnly: Bool) -> Bool {
        if isExplicit, !stalledOnly || !isAnswering(processID), hasActivePendingActivation(for: processID, now: .now()) {
            return true
        }
        clearPendingActivation(for: processID)
        return false
    }

    /// Probes an explicitly activated process (either on initial activation or on a bounded
    /// follow-up retry), deferring when Accessibility lags or stalls and enabling z-order/recent
    /// managed-window fallback only on the final retry attempt.
    private func probeActivationFocus(
        for processID: pid_t,
        canStartNew: Bool,
        allowFallback: Bool
    ) {
        guard ensureActiveUnlocked() else { return }
        let currentFocus = state.currentWorkspace.focusedWindow
        let frontmostPID = AccessibleApplication.focusedProcess()
        if frontmostPID != processID {
            deferActivationFollow(for: processID, canStartNew: canStartNew)
            return
        }
        guard let watched = applications[processID] else {
            clearPendingActivation(for: processID)
            focusTracker.noteUnmanagedFocus(currentFocus: currentFocus, activeProcessID: processID)
            return
        }
        guard let focusedResult = attempt(processID, { () throws(AccessibilityFailure) -> WindowID? in
            try activeWindow(for: processID, application: watched.application, allowFallback: allowFallback)
        }) else {
            // Preserve an activation only while the app is stalled or in backoff so `retry(_:)`
            // recovers once Accessibility answers; non-stall errors clear pending state.
            if !isAnswering(processID) {
                deferActivationFollow(for: processID, canStartNew: canStartNew)
            } else {
                clearPendingActivation(for: processID)
            }
            return
        }
        guard let focused = focusedResult ?? resolveUnreportedFocus(
            for: processID,
            canStartNew: canStartNew,
            allowFallback: allowFallback,
            currentFocus: currentFocus
        ) else { return }
        applyResolvedFocus(focused, processID: processID, currentFocus: currentFocus, trigger: .explicit(processID))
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
               known.window.hasSameElement(as: window),
               WindowServer.ownerPID(of: window.id) == processID
            {
                return window.id
            }
        }
        return nil
    }

    /// Handles an explicitly activated frontmost app that reported neither focused nor main
    /// window: defers short retries while live managed windows exist, falls back to
    /// `WMState.preferredWindow` on the final attempt, or records unmanaged focus otherwise.
    private func resolveUnreportedFocus(
        for processID: pid_t,
        canStartNew: Bool,
        allowFallback: Bool,
        currentFocus: WindowID?
    ) -> WindowID? {
        let candidates = managedCandidates(for: [processID])
        if !candidates.isEmpty {
            if !allowFallback {
                deferActivationFollow(for: processID, canStartNew: canStartNew)
                return nil
            }
            if let fallback = state.preferredWindow(among: candidates) {
                return fallback
            }
        }
        clearPendingActivation(for: processID)
        focusTracker.noteUnmanagedFocus(currentFocus: currentFocus, activeProcessID: processID)
        return nil
    }

    private func applyResolvedFocus(
        _ focused: WindowID,
        processID: pid_t,
        currentFocus: WindowID?,
        trigger: FocusTracker.Trigger
    ) {
        clearPendingActivation(for: processID)
        guard let known = tracked[focused], known.placement.isManagedInTree else {
            focusTracker.noteUnmanagedFocus(currentFocus: currentFocus, activeProcessID: processID)
            return
        }
        let now = DispatchTime.now()
        let wasHidden = known.placement == .hidden
        let previousObserved = focusTracker.lastObserved
        let ref = FocusTracker.WindowRef(window: focused, processID: known.processID)
        switch focusTracker.decide(
            ref,
            isHidden: wasHidden,
            currentFocus: currentFocus,
            trigger: trigger,
            canRestore: !WindowServer.isDragging,
            now: now
        ) {
        case .ignore:
            // If an explicit click on a visible window arrived while a SweetMX raise was still
            // awaiting arrival, schedule one passive re-check right after the arrival deadline so
            // model focus heals even before the next command if the user's click won OS focus.
            if !wasHidden,
               trigger.matches(ref.processID),
               focused != currentFocus,
               let deadline = focusTracker.arrivalDeadline(now: now)
            {
                schedulePostGraceFocusCheck(at: deadline)
            }
            return
        case .recoverCloseFallback:
            // Route delayed hidden-sibling recovery through the same live-focus, popover, menu,
            // drag, and pending-activation verifier used for immediate departures so both paths
            // enforce identical guards before consuming the one-shot recovery budget.
            _ = recoverFocusAfterVisibleDeparture(for: ref.processID, departedWindows: [])
        case .follow:
            postGraceFocusDeadline = nil
            step([.event(.focused(focused))], raise: false)
            if wasHidden {
                // Only a cross-workspace reveal supersedes another app's pending activation;
                // same-workspace focus updates must not cancel a concurrent cross-workspace handoff.
                // Hidden windows revealed by external activation need an explicit raise for z-order
                // plus outgoing suppression so late echoes from the departing app cannot bounce back.
                clearPendingActivation()
                raiseAndTrack(focused, outgoing: currentFocus ?? previousObserved?.window, awaitingArrival: false)
            }
        case let .restore(target):
            postGraceFocusDeadline = nil
            guard let targetRef = windowRef(for: target),
                  attempt(on: target, { window throws(AccessibilityFailure) in try window.raise() }) != nil
            else { return }
            focusTracker.noteBounceRestored(targetRef)
        }
    }

    private func managedCandidates(for processIDs: Set<pid_t>) -> Set<WindowID> {
        Set(tracked.compactMap { id, known -> WindowID? in
            guard known.placement.isManagedInTree,
                  processIDs.contains(known.processID),
                  isAnswering(known.processID),
                  WindowServer.ownerPID(of: id) == known.processID
            else { return nil }
            return id
        })
    }

    /// Reads the live focused/main window via Accessibility, falling back to non-blocking
    /// WindowServer z-order only when `processID` is in stall backoff so stalled apps neither block
    /// commands nor slip behind floating modals.
    private func resolveCommandFocusedWindow(
        for processID: pid_t,
        application: AccessibleApplication
    ) -> WindowID? {
        if let answered = attempt(processID, { () throws(AccessibilityFailure) -> WindowID? in
            try application.focusedWindow()
        }) {
            return answered
        }
        return isAnswering(processID) ? nil : WindowServer.frontmostWindow(of: processID)
    }

    /// Reconciles `processID` ahead of an explicit activation probe. When a visible active-workspace
    /// window of `processID` just closed or minimized in the same gesture (for example clicking the
    /// close button on an unfocused window or closing during an activation retry), routes the
    /// departure through close-fallback protection instead of letting `probeActivationFocus` follow
    /// or fall back to a hidden sibling on another workspace.
    private func reconcileActivationInventory(for processID: pid_t) -> Bool {
        let departed = reconcileWindows([processID])
        guard let departedWindows = departed[processID] else { return false }
        focusTracker.noteVisibleWindowDeparted(processID: processID)
        if AccessibleApplication.focusedProcess() == processID,
           recoverFocusAfterVisibleDeparture(for: processID, departedWindows: departedWindows)
        {
            return true
        }
        clearPendingActivation(for: processID)
        followSystemFocus(trigger: .explicit(processID))
        return true
    }

    /// Arms close-fallback protection for visible active-workspace windows that just closed or
    /// minimized, and actively recovers keyboard focus once when the frontmost process was the one
    /// that lost a visible window. Returns `true` when focus was recovered onto a visible
    /// replacement so callers skip redundant system-focus following.
    func handleVisibleDepartures(_ departedVisible: [pid_t: Set<WindowID>]) -> Bool {
        guard !departedVisible.isEmpty, ensureActiveUnlocked() else { return false }
        guard let frontmostPID = AccessibleApplication.focusedProcess() else {
            for processID in departedVisible.keys {
                focusTracker.noteVisibleWindowDeparted(processID: processID)
            }
            return false
        }
        guard let departedWindows = departedVisible[frontmostPID] else { return false }
        focusTracker.noteVisibleWindowDeparted(processID: frontmostPID)
        return recoverFocusAfterVisibleDeparture(for: frontmostPID, departedWindows: departedWindows)
    }

    /// Actively recovers macOS keyboard focus onto an active-workspace replacement window when a
    /// frontmost process loses a visible managed window (closed or minimized) and AppKit falls
    /// back onto a corner-hidden sibling, a just-departed window ID, or empty window focus. Bails
    /// during drags, in-flight raises or cross-app switches, empty workspaces, external/menu
    /// keyboard focus (Quick Scratchpad, Launcher, Spotlight, menus), live non-window popovers,
    /// visible active-workspace windows, and live floating modals/sheets.
    private func recoverFocusAfterVisibleDeparture(
        for frontmostPID: pid_t,
        departedWindows: Set<WindowID>
    ) -> Bool {
        let now = DispatchTime.now()
        guard ensureActiveUnlocked(),
              !WindowServer.isDragging,
              focusTracker.arrivalDeadline(now: now) == nil,
              !hasPendingActivationForOtherProcess(than: frontmostPID, now: now),
              let replacement = visibleReplacementOnCurrentWorkspace(),
              let watched = applications[frontmostPID],
              !AccessibleApplication.hasExternalOrMenuFocus(outside: frontmostPID),
              let focusState = attempt(frontmostPID, { () throws(AccessibilityFailure) in
                  try watched.application.focusedWindowState()
              })
        else { return false }
        let hiddenFallback: WindowID?
        switch focusState {
        case .unmanagedElement:
            return false
        case .none:
            hiddenFallback = nil
        case let .window(focused):
            if tracked[focused]?.placement == .hidden {
                hiddenFallback = focused
            } else if departedWindows.contains(focused) {
                hiddenFallback = nil
            } else {
                return false
            }
        }
        guard focusTracker.consumeCloseRecovery(for: frontmostPID),
              focus(replacement),
              let targetRef = windowRef(for: replacement)
        else { return false }
        focusTracker.noteCloseRecoveryRaised(
            target: targetRef,
            outgoing: windowRef(for: hiddenFallback),
            departedProcessID: frontmostPID
        )
        if replacement != state.currentWorkspace.focusedWindow {
            step([.event(.focused(replacement))], raise: false)
        }
        postGraceFocusDeadline = nil
        clearPendingActivation(for: frontmostPID)
        return true
    }

    /// True when an explicit activation for another app is actively settling, so close-fallback
    /// recovery does not preempt a user-initiated cross-app switch (`Cmd+Tab`, Dock, link).
    private func hasPendingActivationForOtherProcess(than processID: pid_t, now: DispatchTime) -> Bool {
        guard let pendingPID = pendingActivationPID, pendingPID != processID else { return false }
        return pendingActivationDeadline > now
    }

    /// Picks a live, answering visible window on `state.currentCoord` to receive keyboard focus
    /// after a visible departure, preferring `state.currentWorkspace` (focused window first, then
    /// another answering sibling on the focused display) before other displays on `currentCoord`.
    private func visibleReplacementOnCurrentWorkspace() -> WindowID? {
        if let local = visibleReplacement(in: state.currentWorkspace) {
            return local
        }
        for display in state.orderedDisplays where display.id != state.focusedDisplay {
            if let replacement = visibleReplacement(in: state.workspace(at: state.currentCoord, on: display.id)) {
                return replacement
            }
        }
        return nil
    }

    private func visibleReplacement(in workspace: Workspace) -> WindowID? {
        if let focused = workspace.focusedWindow, isEligibleReplacement(focused) {
            return focused
        }
        return workspace.visibleWindows.first(where: isEligibleReplacement)
    }

    /// True when `id` (already drawn from `state.currentCoord`'s visible tree) is tiled and its
    /// owning process is currently answering, avoiding redundant full-grid rescans and stalls.
    private func isEligibleReplacement(_ id: WindowID) -> Bool {
        guard let known = tracked[id],
              case .tiled = known.placement,
              isAnswering(known.processID)
        else { return false }
        return true
    }

    /// True when `id` is tiled and currently inside an active display's visible (non-zoomed-out)
    /// view on `state.currentCoord`, avoiding full-grid scans.
    func isVisibleOnCurrentWorkspace(_ id: WindowID) -> Bool {
        guard let known = tracked[id], case .tiled = known.placement else { return false }
        return state.orderedDisplays.contains { display in
            state.workspace(at: state.currentCoord, on: display.id).visibleWindows.contains(id)
        }
    }

    /// Records an unresolved explicit activation and schedules the next short backoff probe while
    /// the app is answering; if the app is already in stall backoff, preserves the pending state
    /// for `retry(_:)` instead of polling. Retries (`canStartNew == false`) never extend an
    /// expired deadline or resurrect a cancelled activation, and fresh activations never clobber
    /// another app's unexpired retry.
    private func deferActivationFollow(for processID: pid_t, canStartNew: Bool) {
        let now = DispatchTime.now()
        guard !focusTracker.isProcessSuppressed(processID, now: now) else { return }
        if !hasActivePendingActivation(for: processID, now: now) {
            guard canStartNew, pendingActivationPID == nil || pendingActivationDeadline <= now else {
                clearPendingActivation(for: processID)
                return
            }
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
        guard ensureActiveUnlocked(),
              let processID = pendingActivationPID,
              pendingActivationGeneration == generation
        else { return }
        pendingActivationTimerArmed = false
        probePendingActivation(for: processID, now: .now())
    }

    /// Coalesces one passive post-grace focus check just past `arrivalDeadline` so an explicit
    /// click on a visible sibling that was suppressed during a SweetMX raise heals model focus
    /// automatically once the grace window expires.
    private func schedulePostGraceFocusCheck(at arrivalDeadline: DispatchTime) {
        let target = arrivalDeadline + Timing.postGraceMargin
        if let existing = postGraceFocusDeadline, existing >= target {
            return
        }
        postGraceFocusDeadline = target
        later(target) { run in
            guard run.postGraceFocusDeadline == target else { return }
            run.postGraceFocusDeadline = nil
            run.followSystemFocus(trigger: .passive)
        }
    }
}
