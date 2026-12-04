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
        return raiseAndTrack(target, outgoing: windowRef(for: outgoing))
    }

    /// The model follows the window that has the keyboard, switching workspaces or widening zoom
    /// when an external activation brings a managed window forward while avoiding bounce-backs
    /// caused by SweetMX's own workspace switches.
    func followSystemFocus(
        trigger: FocusTracker.Trigger,
        isRetry: Bool = false,
        allowFallback: Bool = false
    ) {
        guard phase.isActive else { return }
        let currentFocus = state.currentWorkspace.focusedWindow
        let frontmostPID = AccessibleApplication.focusedProcess()
        if let expectedPID = trigger.processID, frontmostPID != expectedPID {
            deferActivationFollow(for: expectedPID, isRetry: isRetry)
            return
        }
        guard let processID = frontmostPID else { return }
        guard let watched = applications[processID] else {
            focusTracker.noteUnmanagedFocus(currentFocus: currentFocus)
            return
        }
        let isExplicit = trigger.processID != nil
        guard let focusedResult = attempt(processID, { () throws(AccessibilityFailure) -> WindowID? in
            try activeWindow(for: processID, application: watched.application, allowFallback: allowFallback)
        }) else {
            // Preserve an explicit activation only while the app is stalled or in backoff so
            // `retry(_:)` recovers once Accessibility answers; non-stall errors clear pending state.
            if isExplicit, !isAnswering(processID) {
                deferActivationFollow(for: processID, isRetry: isRetry)
            } else if pendingActivationPID == processID {
                clearPendingActivation()
            }
            return
        }
        guard let focused = resolveFocusCandidate(
            focusedResult,
            for: processID,
            isExplicit: isExplicit,
            isRetry: isRetry,
            allowFallback: allowFallback
        ) else {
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

    /// Runs one pending-activation probe and enforces the liveness invariant: a pending activation
    /// survives only while a follow-up retry timer is armed or the app entered stall backoff.
    func probePendingActivation(for processID: pid_t, reconcileFirst: Bool, allowFallback: Bool) {
        if reconcileFirst {
            reconcile([processID], trigger: .explicit(processID), isRetry: true, allowFallback: allowFallback)
        } else {
            followSystemFocus(trigger: .explicit(processID), isRetry: true, allowFallback: allowFallback)
        }
        if pendingActivationPID == processID, !pendingActivationTimerArmed, isAnswering(processID) {
            clearPendingActivation()
        }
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

    /// Resolves a focus check result, deferring short retries when an explicitly activated app has
    /// live managed windows yet reported neither focused nor main window, and falling back to
    /// `WMState.preferredWindow` if Accessibility listed no windows on the final attempt.
    private func resolveFocusCandidate(
        _ reported: WindowID?,
        for processID: pid_t,
        isExplicit: Bool,
        isRetry: Bool,
        allowFallback: Bool
    ) -> WindowID? {
        if let reported {
            return reported
        }
        if isExplicit {
            let candidates = managedCandidates(for: [processID])
            if !candidates.isEmpty {
                if allowFallback {
                    if let fallback = state.preferredWindow(among: candidates) {
                        return fallback
                    }
                } else {
                    deferActivationFollow(for: processID, isRetry: isRetry)
                    return nil
                }
            }
        }
        if pendingActivationPID == processID {
            clearPendingActivation()
        }
        focusTracker.noteUnmanagedFocus(currentFocus: state.currentWorkspace.focusedWindow)
        return nil
    }

    private func applyResolvedFocus(
        _ focused: WindowID,
        processID: pid_t,
        currentFocus: WindowID?,
        trigger: FocusTracker.Trigger
    ) {
        if pendingActivationPID == processID {
            clearPendingActivation()
        }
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
            clearPendingActivation()
            step([.event(.focused(focused))], raise: false)
            if wasHidden {
                // Hidden windows revealed by external activation need an explicit raise for z-order
                // plus outgoing suppression so late echoes from the departing app cannot bounce back.
                let outgoing = windowRef(for: currentFocus) ?? previousObserved
                raiseAndTrack(focused, outgoing: outgoing, awaitingArrival: false)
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
        if pendingActivationPID == processID, pendingActivationDeadline > now {
            // Keep the active deadline and attempt counter for this process.
        } else if isRetry {
            if pendingActivationPID == processID {
                clearPendingActivation()
            }
            return
        } else if pendingActivationPID == nil || pendingActivationDeadline <= now {
            pendingActivationGeneration &+= 1
            pendingActivationPID = processID
            pendingActivationDeadline = now + Timing.activationRetryCeilingSeconds
            pendingActivationAttempt = 0
            pendingActivationTimerArmed = false
        } else {
            return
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
        guard pendingActivationDeadline > .now() else {
            clearPendingActivation()
            return
        }
        let allowFallback = pendingActivationAttempt >= Timing.activationRetryLimit
        pendingActivationTimerArmed = false
        // Drain any debounced window/focus reconcile first so newly opened windows from an
        // external link are tracked before focus resolution runs.
        let reconcileFirst = pendingReconcile.removeValue(forKey: processID) != nil
        probePendingActivation(for: processID, reconcileFirst: reconcileFirst, allowFallback: allowFallback)
    }
}
