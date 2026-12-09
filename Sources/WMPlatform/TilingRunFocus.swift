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
        guard phase.isActive else { return false }
        postGraceFocusDeadline = nil
        clearPendingActivation()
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
        reconcileWindows([processID])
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
        if pendingReconcile.removeValue(forKey: processID) != nil {
            reconcileWindows([processID])
        }
        guard let focused = resolveCommandFocusedWindow(for: processID, application: watched.application),
              let known = tracked[focused],
              isVisibleOnCurrentWorkspace(focused, known: known)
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
        guard phase.isActive else { return }
        let currentFocus = state.currentWorkspace.focusedWindow
        let frontmostPID = AccessibleApplication.focusedProcess()
        if let expectedPID = trigger.processID, frontmostPID != expectedPID {
            return
        }
        guard let processID = frontmostPID else { return }
        guard let watched = applications[processID] else {
            focusTracker.noteUnmanagedFocus(currentFocus: currentFocus)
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
                focusTracker.noteUnmanagedFocus(currentFocus: currentFocus)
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
        reconcileWindows([processID])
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
        guard phase.isActive else { return }
        let currentFocus = state.currentWorkspace.focusedWindow
        let frontmostPID = AccessibleApplication.focusedProcess()
        if frontmostPID != processID {
            deferActivationFollow(for: processID, canStartNew: canStartNew)
            return
        }
        guard let watched = applications[processID] else {
            clearPendingActivation(for: processID)
            focusTracker.noteUnmanagedFocus(currentFocus: currentFocus)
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
        focusTracker.noteUnmanagedFocus(currentFocus: currentFocus)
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
            focusTracker.noteUnmanagedFocus(currentFocus: currentFocus)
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

    /// True when `id` is tiled and currently inside an active display's visible (non-zoomed-out)
    /// view on `state.currentCoord`, avoiding full-grid scans.
    private func isVisibleOnCurrentWorkspace(_ id: WindowID, known: Tracked) -> Bool {
        guard case .tiled = known.placement else { return false }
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
        guard phase.isActive,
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
            guard run.phase.isActive else { return }
            run.followSystemFocus(trigger: .passive)
        }
    }
}
