// Per-process close-fallback suppression deadlines and one-shot focus-recovery budget.
//
// Isolated from `FocusTracker.swift` so AppKit's hidden-sibling promotion guard after a visible
// window closes or minimizes owns its per-PID state and expiration rules independently.

import Dispatch

/// Tracks processes that recently lost a visible active-workspace window, suppressing AppKit's
/// automatic hidden-sibling promotion across split notification batches while bounding active
/// focus recovery onto a visible replacement to one shot per departure.
struct CloseFallbackLedger {
    /// Active close-fallback entries keyed by owning process ID. `canRecover` starts true per
    /// departure and flips false once active recovery runs so delayed hidden-sibling echoes stay
    /// suppressed without looping recovery.
    private var entries: [pid_t: (deadline: DispatchTime, canRecover: Bool)] = [:]

    /// Returns the larger of an existing optional deadline and `candidate` so overlapping windows
    /// never shorten an active suppression period.
    static func maxDeadline(_ existing: DispatchTime?, _ candidate: DispatchTime) -> DispatchTime {
        guard let existing else { return candidate }
        return existing > candidate ? existing : candidate
    }

    /// Current suppression deadline for `processID`, if armed.
    func deadline(for processID: pid_t) -> DispatchTime? {
        entries[processID]?.deadline
    }

    /// True while `processID` has an active close-fallback entry suppressing hidden siblings.
    /// Caller must have pruned expired entries first.
    func isSuppressed(_ processID: pid_t) -> Bool {
        entries[processID] != nil
    }

    /// True while `processID` has an unconsumed close-fallback recovery budget and no SweetMX
    /// raise is awaiting arrival. Caller must have pruned expired entries first.
    func canRecover(for processID: pid_t, awaitingArrival: Bool) -> Bool {
        !awaitingArrival && entries[processID]?.canRecover == true
    }

    /// Arms a bounded close-fallback window and one-shot focus recovery after `processID` loses a
    /// visible managed window on the active workspace.
    mutating func noteVisibleWindowDeparted(
        processID: pid_t,
        gracePeriod: DispatchTimeInterval,
        now: DispatchTime
    ) {
        let deadline = Self.maxDeadline(entries[processID]?.deadline, now + gracePeriod)
        entries[processID] = (deadline: deadline, canRecover: true)
    }

    /// Preserves an unexpired same-process suppression entry with recovery already consumed after
    /// close-recovery raised another window of the same app, preventing delayed hidden-sibling
    /// echoes from either following or looping recovery.
    mutating func preserveSuppressed(for processID: pid_t, until deadline: DispatchTime, now: DispatchTime) {
        guard deadline > now else { return }
        entries[processID] = (deadline: deadline, canRecover: false)
    }

    /// Consumes the one-shot focus-recovery budget for `processID` when active and not blocked by
    /// an in-flight raise. Caller must have pruned expired entries first.
    mutating func consumeRecovery(for processID: pid_t, awaitingArrival: Bool) -> Bool {
        guard canRecover(for: processID, awaitingArrival: awaitingArrival), var entry = entries[processID] else {
            return false
        }
        entry.canRecover = false
        entries[processID] = entry
        return true
    }

    /// Clears close-fallback suppression for `processID` when the user explicitly targets that app
    /// (for example through App Search) or when the process exits.
    mutating func clear(for processID: pid_t) {
        entries.removeValue(forKey: processID)
    }

    /// Drops close-fallback entries for every process except `processID` once focus settles there.
    mutating func clear(except processID: pid_t) {
        guard !entries.isEmpty else { return }
        entries = entries.filter { $0.key == processID }
    }

    /// Clears all close-fallback state when switching workspaces or starting a fresh raise.
    mutating func removeAll() {
        entries.removeAll()
    }

    /// Drops entries whose suppression deadline has elapsed at or before `now`.
    mutating func prune(now: DispatchTime) {
        entries = entries.filter { $0.value.deadline > now }
    }
}
