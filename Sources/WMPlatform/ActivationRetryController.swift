// Bounded exponential retry state machine for explicit app activations racing ahead of macOS
// Accessibility focus updates.
//
// Owns the five flat `pending*` scalar fields privately to preserve the release binary's arm64
// `__TEXT` metadata budget while keeping activation probe/fallback logic isolated and acyclic.

import Dispatch
import WMCore

/// Tracks one in-flight explicit application activation waiting for `kAXFocusedApplicationAttribute`
/// or the app's focused/main window to settle, bounded by generation, retry count, and deadline.
struct ActivationRetryController {
    enum Timing {
        /// Short exponential follow-up intervals (`35 ms`, `70 ms`, `140 ms`) when an explicit app
        /// activation races ahead of macOS updating `kAXFocusedApplicationAttribute` or the app's
        /// focused/main window.
        static let activationRetrySeconds = 0.035
        static let activationRetryLimit = 3
        /// Upper bound on preserving an unresolved explicit activation across stall-backoff
        /// retries so a long-hung process can never hijack focus later.
        static let activationRetryCeilingSeconds = 2.0
    }

    /// Distinguishes an initial explicit activation probe from a bounded retry attempt.
    enum ProbeMode {
        /// First probe for an activation event; allowed to arm a new pending retry window.
        case initial
        /// Scheduled follow-up attempt; `allowFallback` enables z-order/preferred lookup on the last try.
        case retry(allowFallback: Bool)

        var canStartNew: Bool {
            if case .initial = self {
                return true
            }
            return false
        }

        var allowFallback: Bool {
            if case let .retry(allowFallback) = self {
                return allowFallback
            }
            return false
        }
    }

    /// Result of probing an explicitly activated process for its focused managed window.
    enum ProbeOutcome {
        /// Accessibility lagged or stalled; schedule a follow-up retry at `deadline` for `generation`.
        case deferred(deadline: DispatchTime, generation: UInt64)
        /// Focus resolved to this window (either directly or via final-attempt fallback).
        case resolved(WindowID)
        /// The activated app has no live managed window; record unmanaged focus.
        case unmanagedFocus
        /// Nothing further to schedule or apply (for example non-stall error or backoff preservation).
        case none
    }

    // Stored as flat scalar fields rather than a nested struct to avoid Swift nominal-type
    // metadata/value-witness overhead pushing the release binary across an arm64 `__TEXT` page.
    private var pendingPID: pid_t?
    private var generation: UInt64 = 0
    private var deadline = DispatchTime(uptimeNanoseconds: 0)
    private var attempt = 0
    private var timerArmed = false

    func isPending(for processID: pid_t) -> Bool {
        pendingPID == processID
    }

    func hasActive(for processID: pid_t, now: DispatchTime = .now()) -> Bool {
        pendingPID == processID && deadline > now
    }

    /// True when an explicit activation for another app is actively settling, so close-fallback
    /// recovery does not preempt a user-initiated cross-app switch (`Cmd+Tab`, Dock, link).
    func hasActiveForOtherProcess(than processID: pid_t, now: DispatchTime) -> Bool {
        guard let pendingPID, pendingPID != processID else { return false }
        return deadline > now
    }

    /// Resets all pending-activation fields and bumps the generation counter so any already-queued
    /// retry closure becomes a no-op without retaining timer handles.
    mutating func clear() {
        guard pendingPID != nil || timerArmed else { return }
        pendingPID = nil
        timerArmed = false
        attempt = 0
        deadline = DispatchTime(uptimeNanoseconds: 0)
        generation &+= 1
    }

    /// Clears pending activation only when `processID` currently owns it.
    mutating func clear(for processID: pid_t) {
        if pendingPID == processID {
            clear()
        }
    }

    /// Cancels another app's pending activation when an unsuppressed explicit activation arrives.
    mutating func clearOtherIfUnsuppressed(_ processID: pid_t, isSuppressed: Bool) {
        if let pendingPID, pendingPID != processID, !isSuppressed {
            clear()
        }
    }

    /// Keeps an already-unexpired pending activation alive across a non-activation explicit
    /// notification (never arming or extending one), and clears pending state otherwise.
    mutating func preserveOrClear(
        for processID: pid_t,
        isExplicit: Bool,
        stalledOnly: Bool,
        isAnswering: Bool,
        now: DispatchTime = .now()
    ) -> Bool {
        if isExplicit, !stalledOnly || !isAnswering, hasActive(for: processID, now: now) {
            return true
        }
        clear(for: processID)
        return false
    }

    /// Validates a scheduled retry timer generation, disarming the timer flag and returning the
    /// owning process ID when the retry is still current.
    mutating func beginRetry(generation expectedGeneration: UInt64) -> pid_t? {
        guard let processID = pendingPID, generation == expectedGeneration else { return nil }
        timerArmed = false
        return processID
    }

    /// Validates whether `processID` owns an unexpired pending activation ready to probe, clearing
    /// expired state and reporting whether final-attempt z-order/preferred fallback is enabled.
    mutating func beginProbe(for processID: pid_t, now: DispatchTime) -> (shouldProbe: Bool, allowFallback: Bool) {
        guard pendingPID == processID else { return (false, false) }
        guard deadline > now else {
            clear()
            return (false, false)
        }
        return (true, attempt >= Timing.activationRetryLimit)
    }

    /// Enforces the liveness invariant after probing: a pending activation survives only while a
    /// follow-up retry timer is armed or the app entered stall backoff.
    mutating func finishProbe(for processID: pid_t, isAnswering: Bool) {
        if pendingPID == processID, !timerArmed, isAnswering {
            clear()
        }
    }

    /// Probes an explicitly activated process (on initial activation or a bounded follow-up retry),
    /// deferring when Accessibility lags or stalls and enabling z-order/preferred-window fallback
    /// only on the final retry attempt.
    mutating func probeFocus(
        for processID: pid_t,
        mode: ProbeMode,
        in world: TilingWorld,
        isProcessSuppressed: (pid_t, DispatchTime) -> Bool
    ) -> ProbeOutcome {
        let now = DispatchTime.now()
        if AccessibleApplication.focusedProcess(among: [processID]) != processID {
            return deferFollow(
                for: processID,
                canStartNew: mode.canStartNew,
                isSuppressed: isProcessSuppressed(processID, now),
                isAnswering: world.processes.isAnswering(processID, now: now),
                now: now
            )
        }
        guard let application = world.processes.application(for: processID) else {
            clear(for: processID)
            return .unmanagedFocus
        }
        guard let focusedResult = world.processes.attempt(processID, { () throws(AccessibilityFailure) -> WindowID? in
            try activeWindow(for: processID, application: application, allowFallback: mode.allowFallback, placements: world.placements)
        }) else {
            // Preserve an activation only while the app is stalled or in backoff so `retry(_:)`
            // recovers once Accessibility answers; non-stall errors clear pending state.
            let afterNow = DispatchTime.now()
            if !world.processes.isAnswering(processID, now: afterNow) {
                return deferFollow(
                    for: processID,
                    canStartNew: mode.canStartNew,
                    isSuppressed: isProcessSuppressed(processID, afterNow),
                    isAnswering: false,
                    now: afterNow
                )
            }
            clear(for: processID)
            return .none
        }
        if let focused = focusedResult {
            return .resolved(focused)
        }
        return resolveUnreportedFocus(for: processID, mode: mode, in: world, isProcessSuppressed: isProcessSuppressed)
    }

    /// Reads the app's focused/main window, and when `allowFallback` is enabled on the final
    /// activation probe falls back to the frontmost live managed window in Accessibility z-order.
    private func activeWindow(
        for processID: pid_t,
        application: AccessibleApplication,
        allowFallback: Bool,
        placements: WindowPlacementStore
    ) throws(AccessibilityFailure) -> WindowID? {
        if let id = try application.focusedWindow() {
            return id
        }
        guard allowFallback else { return nil }
        for window in try application.windows() {
            // Match element identity and live owner PID so fallback never selects a reopened or reused ID.
            if let known = placements.entry(for: window.id),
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
    /// `WMState.preferredWindow` on the final attempt, or reports unmanaged focus otherwise.
    private mutating func resolveUnreportedFocus(
        for processID: pid_t,
        mode: ProbeMode,
        in world: TilingWorld,
        isProcessSuppressed: (pid_t, DispatchTime) -> Bool
    ) -> ProbeOutcome {
        let candidates = world.placements.managedCandidates(for: [processID], processes: world.processes)
        if !candidates.isEmpty {
            if !mode.allowFallback {
                let now = DispatchTime.now()
                return deferFollow(
                    for: processID,
                    canStartNew: mode.canStartNew,
                    isSuppressed: isProcessSuppressed(processID, now),
                    isAnswering: world.processes.isAnswering(processID, now: now),
                    now: now
                )
            }
            if let fallback = world.state.preferredWindow(among: candidates) {
                return .resolved(fallback)
            }
        }
        clear(for: processID)
        return .unmanagedFocus
    }

    /// Records an unresolved explicit activation and requests the next short backoff probe while
    /// the app is answering; if already in stall backoff, preserves pending state for `retry(_:)`.
    private mutating func deferFollow(
        for processID: pid_t,
        canStartNew: Bool,
        isSuppressed: Bool,
        isAnswering: Bool,
        now: DispatchTime
    ) -> ProbeOutcome {
        guard !isSuppressed else { return .none }
        if !hasActive(for: processID, now: now) {
            guard canStartNew, pendingPID == nil || deadline <= now else {
                clear(for: processID)
                return .none
            }
            generation &+= 1
            pendingPID = processID
            deadline = now + Timing.activationRetryCeilingSeconds
            attempt = 0
            timerArmed = false
        }
        guard isAnswering, !timerArmed else { return .none }
        guard attempt < Timing.activationRetryLimit else {
            clear()
            return .none
        }
        // Exponential delay across attempts 0, 1, 2 yields 35 ms, 70 ms, and 140 ms.
        let delay = Double(1 << attempt) * Timing.activationRetrySeconds
        attempt += 1
        timerArmed = true
        return .deferred(deadline: now + delay, generation: generation)
    }
}
