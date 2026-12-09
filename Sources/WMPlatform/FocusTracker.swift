import Dispatch
import WMCore

/// Tracks focus transitions SweetMX initiated so asynchronous macOS app activations cannot bounce
/// the workspace back to an outgoing or hidden window while genuine external focus switches
/// (Cmd+Tab, Dock, clicking another window, or an app's Window menu) still take effect.
struct FocusTracker {
    /// One managed window paired with its owning process ID.
    struct WindowRef {
        let window: WindowID
        let processID: pid_t
    }

    /// What prompted the engine to inspect macOS focus.
    enum Trigger {
        /// Incidental reconcile (window created/closed, startup, refresh, retry, app launch/hide/unhide).
        case passive
        /// Explicit focus or app-activation notification from this process.
        case explicit(pid_t)

        var processID: pid_t? {
            if case let .explicit(pid) = self {
                return pid
            }
            return nil
        }

        func matches(_ processID: pid_t) -> Bool {
            self.processID == processID
        }
    }

    /// Outcome of evaluating a live macOS focus report against SweetMX's recent raises.
    enum Decision: Equatable {
        /// Ignore the report (already focused, transient bounce, or hidden background window).
        case ignore
        /// Update `WMState` to follow macOS focus to this window.
        case follow
        /// macOS bounced focus to a same-app sibling right after SweetMX raised `target`; re-raise
        /// `target` once so OS focus matches `WMState` without looping.
        case restore(WindowID)
    }

    /// One SweetMX-initiated raise transition and its two deadlines: `arrivalDeadline` suppresses
    /// outgoing/same-process bounces while waiting for `ref` to arrive; `bounceDeadline` arms a
    /// short one-shot re-raise window if macOS's delayed app-activation Space switch promotes
    /// another sibling of the same app.
    private struct PendingRaise {
        let ref: WindowRef
        var arrivalDeadline: DispatchTime?
        var bounceDeadline: DispatchTime?
    }

    /// Grace window during which delayed macOS focus/activation notifications from windows or
    /// processes SweetMX just moved away from are ignored.
    static let gracePeriod: DispatchTimeInterval = .milliseconds(350)
    /// Short one-shot window after raising a window to catch macOS Space-activation bounces where
    /// WindowServer promotes a same-app sibling on another display ~25–50 ms after
    /// `NSRunningApplication.activate()` completes.
    static let activationBouncePeriod: DispatchTimeInterval = .milliseconds(120)

    /// Active SweetMX-initiated raise transition, cleared once both deadlines pass or are consumed.
    private var pendingRaise: PendingRaise?
    /// Outgoing windows whose late focus reports expire on individual deadlines, so rapid
    /// multi-hop or peek-and-return switches never forget an earlier outgoing window.
    private var suppressedWindows: [WindowID: DispatchTime] = [:]
    /// Outgoing processes whose late hidden-window reports are ignored until their deadlines.
    private var suppressedProcesses: [pid_t: DispatchTime] = [:]
    /// Last managed window observed as focused by macOS; keeps unchanged OS focus behind an empty
    /// workspace from looking like a fresh activation, and identifies the outgoing window when an
    /// external activation leaves an empty workspace.
    private(set) var lastObserved: WindowRef?

    /// Records a SweetMX-initiated raise after raising succeeded, suppressing outgoing windows and
    /// any previously observed OS-focused window until asynchronous activation settles.
    ///
    /// Pass `awaitingArrival: false` when raising a window that macOS just activated externally:
    /// outgoing suppression stays armed for `gracePeriod` instead of being cleared prematurely by
    /// the target app's follow-up `AXApplicationActivated` notification, while same-app bounce
    /// recovery still guards the transition.
    mutating func noteRaised(
        target: WindowRef,
        outgoing: WindowRef?,
        awaitingArrival: Bool = true,
        now: DispatchTime = .now()
    ) {
        prune(now: now)
        let deadline = now + Self.gracePeriod
        if let previous = pendingRaise, previous.arrivalDeadline != nil, previous.ref.window != target.window {
            suppress(previous.ref, until: deadline)
        }
        if let outgoing, outgoing.window != target.window {
            suppress(outgoing, until: deadline)
        }
        // Switching out of an empty workspace has `outgoing == nil`, yet the previous workspace's
        // window may still hold macOS focus until `target` finishes activating.
        if let observed = lastObserved, observed.window != target.window {
            suppress(observed, until: deadline)
        }
        suppressedWindows.removeValue(forKey: target.window)
        // Clear any same-process suppression added from `outgoing` so fast same-app window cycles
        // (e.g. double-tapping Cmd+`) to a third workspace are not blocked; `outgoing.window`
        // remains suppressed in `suppressedWindows` and `pendingRaise` guards same-app bounces.
        suppressedProcesses.removeValue(forKey: target.processID)
        pendingRaise = PendingRaise(
            ref: target,
            arrivalDeadline: awaitingArrival ? deadline : nil,
            bounceDeadline: now + Self.activationBouncePeriod
        )
        if !awaitingArrival {
            lastObserved = target
        }
    }

    /// True while `processID` sits inside an outgoing suppression window so late activation
    /// notifications from superseded workspace switches do not arm follow-up retries.
    /// Kept out-of-line so dictionary lookup code is not duplicated across activation callers.
    @inline(never)
    func isProcessSuppressed(_ processID: pid_t, now: DispatchTime = .now()) -> Bool {
        suppressedProcesses[processID].map { $0 > now } ?? false
    }

    /// Arrival deadline of an in-flight SweetMX raise transition, or nil when none is awaiting arrival.
    func arrivalDeadline(now: DispatchTime = .now()) -> DispatchTime? {
        guard let deadline = pendingRaise?.arrivalDeadline, deadline > now else { return nil }
        return deadline
    }

    /// Evaluates whether a pre-command live-focus check should adopt `ref`, which the caller has
    /// already verified is currently visible on the active workspace.
    ///
    /// Completes any matching in-flight raise arrival (matching `decide`) so consuming a debounced
    /// focus reconcile cannot leave outgoing suppression armed, respects active SweetMX raise
    /// suppression (`isSuppressed`) so rapid keyboard sequences such as `focus right` -> `send 3`
    /// keep their target, and preserves empty focused-display state while macOS stays on
    /// `lastObserved`.
    mutating func syncVisibleFocus(
        _ ref: WindowRef,
        currentFocus: WindowID?,
        now: DispatchTime = .now()
    ) -> Bool {
        prune(now: now)
        if completePendingArrival(ref, isExplicit: false) {
            return false
        }
        return adoptFocus(ref, isHidden: false, currentFocus: currentFocus, isExplicit: false)
    }

    /// Arms arrival suppression after a one-shot activation-bounce re-raise succeeded so late
    /// notifications from the superseded sibling cannot bounce focus while `target` settles.
    mutating func noteBounceRestored(_ target: WindowRef, now: DispatchTime = .now()) {
        prune(now: now)
        pendingRaise = PendingRaise(
            ref: target,
            arrivalDeadline: now + Self.gracePeriod,
            bounceDeadline: nil
        )
    }

    /// Records a SweetMX-initiated transition to an empty workspace where macOS keeps focus on the
    /// outgoing hidden window.
    mutating func noteEmptyWorkspace(outgoing: WindowRef?, now: DispatchTime = .now()) {
        prune(now: now)
        let deadline = now + Self.gracePeriod
        if let previous = pendingRaise, previous.arrivalDeadline != nil {
            suppress(previous.ref, until: deadline)
        }
        if let outgoing {
            suppress(outgoing, until: deadline)
            lastObserved = outgoing
        }
        pendingRaise = nil
    }

    /// Notes that macOS focus moved to an unmanaged process or a floating/untracked element.
    /// Keeps `lastObserved` intact while the current workspace is empty so dismissing a transient
    /// overlay (menu bar, Spotlight, sheet) does not make the hidden background window look new,
    /// and preserves an in-flight raise's bounce guard until activation completes.
    mutating func noteUnmanagedFocus(currentFocus: WindowID?) {
        if pendingRaise?.arrivalDeadline == nil {
            pendingRaise = nil
        }
        guard currentFocus != nil else { return }
        lastObserved = nil
    }

    /// Clears references to a window that closed or started floating.
    mutating func forget(_ window: WindowID) {
        suppressedWindows.removeValue(forKey: window)
        if pendingRaise?.ref.window == window {
            pendingRaise = nil
        }
        if lastObserved?.window == window {
            lastObserved = nil
        }
    }

    /// Clears references to a process that exited.
    mutating func forget(processID: pid_t) {
        suppressedProcesses.removeValue(forKey: processID)
        if pendingRaise?.ref.processID == processID {
            pendingRaise = nil
        }
        if lastObserved?.processID == processID {
            lastObserved = nil
        }
    }

    /// Evaluates a live macOS focus report and decides whether to ignore it, follow it in the
    /// model, or re-raise the intended window once after a cross-display app-activation bounce.
    mutating func decide(
        _ ref: WindowRef,
        isHidden: Bool,
        currentFocus: WindowID?,
        trigger: Trigger,
        canRestore: Bool = true,
        now: DispatchTime = .now()
    ) -> Decision {
        prune(now: now)
        let isExplicit = trigger.matches(ref.processID)
        if completePendingArrival(ref, isExplicit: isExplicit) {
            return .ignore
        }
        if let restored = resolveActivationBounce(ref, currentFocus: currentFocus, canRestore: canRestore) {
            return .restore(restored)
        }
        return adoptFocus(ref, isHidden: isHidden, currentFocus: currentFocus, isExplicit: isExplicit)
            ? .follow
            : .ignore
    }

    /// Clears outgoing suppression once macOS arrives on `pendingRaise.ref` and records
    /// `lastObserved`. Returns true when `ref` matched an arrival-awaiting raise so callers ignore
    /// it as a transition acknowledgement rather than a new external focus switch.
    private mutating func completePendingArrival(_ ref: WindowRef, isExplicit: Bool) -> Bool {
        guard let pending = pendingRaise, pending.arrivalDeadline != nil, pending.ref.window == ref.window else {
            return false
        }
        // Clear outgoing suppression once macOS actually arrives on `target` (an explicit
        // activation/focus event or a real transition from a different window). A passive
        // reconcile that sees the still-frontmost window during a peek-and-return keeps
        // outgoing suppression armed until the queued activation clears or expires.
        if isExplicit || lastObserved?.window != ref.window {
            pendingRaise?.arrivalDeadline = nil
            if pendingRaise?.bounceDeadline == nil {
                pendingRaise = nil
            }
            suppressedWindows.removeAll()
            suppressedProcesses.removeAll()
        }
        lastObserved = ref
        return true
    }

    /// Catches macOS app-activation bounces where activating a multi-display app promotes a
    /// visible or newly hidden sibling on another display instead of (or shortly after) `target`.
    /// Runs before `isSuppressed` so real OS focus is restored once the app is active; during a
    /// drag (`!canRestore`), disarms the bounce guard so releasing cannot trigger a stale re-raise.
    private mutating func resolveActivationBounce(
        _ ref: WindowRef,
        currentFocus: WindowID?,
        canRestore: Bool
    ) -> WindowID? {
        guard let pending = pendingRaise,
              pending.bounceDeadline != nil,
              pending.ref.processID == ref.processID,
              pending.ref.window != ref.window,
              currentFocus == pending.ref.window
        else { return nil }
        if canRestore {
            pendingRaise = nil
            return pending.ref.window
        }
        pendingRaise?.bounceDeadline = nil
        if pendingRaise?.arrivalDeadline == nil {
            pendingRaise = nil
        }
        return nil
    }

    /// Shared focus-adoption check for live reports and pre-command sync: honors suppression,
    /// hidden-window isolation, and empty-display preservation while allowing visible windows on
    /// an occupied display to heal passive model-focus drift.
    private mutating func adoptFocus(
        _ ref: WindowRef,
        isHidden: Bool,
        currentFocus: WindowID?,
        isExplicit: Bool
    ) -> Bool {
        if isSuppressed(ref, isHidden: isHidden, currentFocus: currentFocus) {
            // Never record an ignored visible window as `lastObserved` or a genuine click during a
            // transition would permanently desync model focus from macOS focus.
            if isHidden {
                lastObserved = ref
            }
            return false
        }
        // Passive reconciles (such as launching a new app onto an empty workspace) must never
        // bounce to a hidden window on another workspace.
        if !isExplicit, isHidden {
            lastObserved = ref
            return false
        }
        // When the focused display holds a window (`currentFocus != nil`), heal passive model-focus
        // drift (for example a background window created with `raise: false` shifting model focus
        // while macOS stayed on `lastObserved`) instead of permanently ignoring a visible window.
        // Empty focused displays (`currentFocus == nil`) still require an explicit event or a new
        // window so unchanged macOS focus on another display never snaps focus back.
        guard isExplicit || ref.window != lastObserved?.window || (!isHidden && currentFocus != nil) else {
            return false
        }
        lastObserved = ref
        guard currentFocus != ref.window else { return false }
        pendingRaise = nil
        return true
    }

    private mutating func suppress(_ ref: WindowRef, until deadline: DispatchTime) {
        suppressedWindows[ref.window] = maxDeadline(suppressedWindows[ref.window], deadline)
        suppressedProcesses[ref.processID] = maxDeadline(suppressedProcesses[ref.processID], deadline)
    }

    private mutating func prune(now: DispatchTime) {
        if var pending = pendingRaise {
            if let deadline = pending.arrivalDeadline, deadline <= now {
                pending.arrivalDeadline = nil
            }
            if let deadline = pending.bounceDeadline, deadline <= now {
                pending.bounceDeadline = nil
            }
            pendingRaise = (pending.arrivalDeadline != nil || pending.bounceDeadline != nil) ? pending : nil
        }
        suppressedWindows = suppressedWindows.filter { $0.value > now }
        suppressedProcesses = suppressedProcesses.filter { $0.value > now }
    }

    private func isSuppressed(_ ref: WindowRef, isHidden: Bool, currentFocus: WindowID?) -> Bool {
        let awaitingArrival = pendingRaise?.arrivalDeadline != nil
        // Once no raise transition is in flight and the focused display holds a window, a visible
        // window on the current workspace is never suppressed so clicking a sibling always takes
        // effect immediately. Empty-display transitions (`currentFocus == nil`) still honor
        // `suppressedWindows` briefly so late explicit echoes of the outgoing visible window
        // cannot snap focus back onto its display.
        if !isHidden, !awaitingArrival, currentFocus != nil {
            return false
        }
        if suppressedWindows[ref.window] != nil {
            return true
        }
        // While activating an app for a specific target window, ignore any stale window report of
        // that same app (whether hidden on another workspace or visible on another monitor) until
        // the target arrives or the grace period expires.
        if let pending = pendingRaise,
           pending.arrivalDeadline != nil,
           pending.ref.processID == ref.processID,
           ref.window != pending.ref.window
        {
            return true
        }
        guard isHidden else { return false }
        if suppressedProcesses[ref.processID] != nil {
            return true
        }
        return false
    }

    private func maxDeadline(_ existing: DispatchTime?, _ candidate: DispatchTime) -> DispatchTime {
        guard let existing else { return candidate }
        return existing > candidate ? existing : candidate
    }
}
