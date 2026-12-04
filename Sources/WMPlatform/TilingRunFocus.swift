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
        clearPendingActivation()
        let candidates = managedCandidates(for: Array(processIDs))
        guard let target = state.preferredWindow(among: candidates) else { return false }
        let outgoing = state.currentWorkspace.focusedWindow
        if outgoing != target {
            step([.event(.focused(target))], raise: false)
        }
        return raiseAndTrack(target, outgoing: outgoing)
    }

    /// Handles an explicit app activation: cancels another app's pending activation (ignoring
    /// suppressed outgoing echoes), reconciles the app's windows, and follows focus with mismatch
    /// deferral enabled so activations that race ahead of `kAXFocusedApplicationAttribute` retry.
    func handleApplicationActivated(_ processID: pid_t) {
        if let pendingPID = pendingActivationPID,
           pendingPID != processID,
           !focusTracker.isProcessSuppressed(processID)
        {
            clearPendingActivation()
        }
        reconcileWindows([processID])
        followSystemFocus(trigger: .explicit(processID), isRetry: false, isActivation: true)
    }

    /// The model follows the window that has the keyboard, switching workspaces or widening zoom
    /// when an external activation brings a managed window forward while avoiding bounce-backs
    /// caused by SweetMX's own workspace switches.
    func followSystemFocus(trigger: FocusTracker.Trigger) {
        followSystemFocus(trigger: trigger, isRetry: false, isActivation: false)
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
    func probePendingActivation(
        for processID: pid_t,
        reconcileFirst: Bool,
        now: DispatchTime
    ) -> Bool {
        guard pendingActivationPID == processID else { return false }
        guard pendingActivationDeadline > now else {
            clearPendingActivation()
            return false
        }
        // Drain any debounced window/focus reconcile first so newly opened windows from an
        // external link are tracked before focus resolution runs.
        let hadPendingReconcile = pendingReconcile.removeValue(forKey: processID) != nil
        if reconcileFirst || hadPendingReconcile {
            reconcileWindows([processID])
        }
        followSystemFocus(trigger: .explicit(processID), isRetry: true, isActivation: true)
        if pendingActivationPID == processID, !pendingActivationTimerArmed, isAnswering(processID) {
            clearPendingActivation()
        }
        return true
    }

    private func followSystemFocus(
        trigger: FocusTracker.Trigger,
        isRetry: Bool,
        isActivation: Bool
    ) {
        guard phase.isActive else { return }
        let currentFocus = state.currentWorkspace.focusedWindow
        let frontmostPID = AccessibleApplication.focusedProcess()
        if let expectedPID = trigger.processID, frontmostPID != expectedPID {
            if isActivation {
                deferActivationFollow(for: expectedPID, isRetry: isRetry)
            }
            return
        }
        guard let processID = frontmostPID else { return }
        guard let watched = applications[processID] else {
            focusTracker.noteUnmanagedFocus(currentFocus: currentFocus)
            return
        }
        let isExplicit = trigger.processID != nil
        let hasActivePending = pendingActivationPID == processID && pendingActivationDeadline > .now()
        // Yield passive checks while an unexpired explicit activation for `processID` is active so
        // background reconciles neither cancel the retry/backoff nor clobber `lastObserved`.
        if !isExplicit, pendingActivationPID == processID {
            guard !hasActivePending else { return }
            clearPendingActivation()
        }
        let allowFallback = isRetry && pendingActivationAttempt >= Timing.activationRetryLimit
        // Allow deferral only for genuine activations, retries, or explicit notifications while
        // `processID` already owns an unexpired pending activation so non-activation window events
        // (e.g. closing a window or dismissing a dialog) never arm fallback workspace switches.
        let canDefer = isActivation || (isExplicit && hasActivePending)
        guard let focusedResult = attempt(processID, { () throws(AccessibilityFailure) -> WindowID? in
            try activeWindow(for: processID, application: watched.application, allowFallback: allowFallback)
        }) else {
            // Preserve an activation only while the app is stalled or in backoff so `retry(_:)`
            // recovers once Accessibility answers; non-stall errors clear pending state.
            if canDefer, !isAnswering(processID) {
                deferActivationFollow(for: processID, isRetry: isRetry)
            } else {
                clearPendingActivation(for: processID)
            }
            return
        }
        guard let focused = focusedResult ?? resolveUnreportedFocus(
            for: processID,
            canDefer: canDefer,
            isRetry: isRetry,
            allowFallback: allowFallback,
            currentFocus: currentFocus
        ) else { return }
        applyResolvedFocus(focused, processID: processID, currentFocus: currentFocus, trigger: trigger)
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

    /// Handles a frontmost app that reported neither focused nor main window: defers short retries
    /// when activation deferral is allowed and live managed windows exist, falls back to
    /// `WMState.preferredWindow` on the final attempt, or records unmanaged focus otherwise.
    private func resolveUnreportedFocus(
        for processID: pid_t,
        canDefer: Bool,
        isRetry: Bool,
        allowFallback: Bool,
        currentFocus: WindowID?
    ) -> WindowID? {
        if canDefer {
            let candidates = managedCandidates(for: [processID])
            if !candidates.isEmpty {
                if !allowFallback {
                    deferActivationFollow(for: processID, isRetry: isRetry)
                    return nil
                }
                if let fallback = state.preferredWindow(among: candidates) {
                    return fallback
                }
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
        let wasHidden = known.placement == .hidden
        let previousObserved = focusTracker.lastObserved
        let ref = FocusTracker.WindowRef(window: focused, processID: known.processID)
        switch focusTracker.decide(
            ref,
            isHidden: wasHidden,
            currentFocus: currentFocus,
            trigger: trigger,
            canRestore: !WindowServer.isDragging
        ) {
        case .ignore:
            return
        case .follow:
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
            guard let targetRef = windowRef(for: target),
                  attempt(on: target, { window throws(AccessibilityFailure) in try window.raise() }) != nil
            else { return }
            focusTracker.noteBounceRestored(targetRef)
        }
    }

    private func managedCandidates(for processIDs: [pid_t]) -> Set<WindowID> {
        Set(tracked.compactMap { id, known -> WindowID? in
            guard known.placement.isManagedInTree,
                  processIDs.contains(known.processID),
                  isAnswering(known.processID),
                  WindowServer.ownerPID(of: id) == known.processID
            else { return nil }
            return id
        })
    }

    /// Records an unresolved explicit activation and schedules the next short backoff probe while
    /// the app is answering; if the app is already in stall backoff, preserves the pending state
    /// for `retry(_:)` instead of polling. Retries never extend an expired deadline or resurrect
    /// a cancelled activation, and fresh events never clobber another app's unexpired retry.
    private func deferActivationFollow(for processID: pid_t, isRetry: Bool) {
        let now = DispatchTime.now()
        guard !focusTracker.isProcessSuppressed(processID, now: now) else { return }
        if pendingActivationPID != processID || pendingActivationDeadline <= now {
            if isRetry {
                clearPendingActivation(for: processID)
                return
            }
            guard pendingActivationPID == nil || pendingActivationDeadline <= now else { return }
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
        probePendingActivation(for: processID, reconcileFirst: false, now: .now())
    }
}
