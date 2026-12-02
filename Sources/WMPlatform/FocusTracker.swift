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

        func matches(_ processID: pid_t) -> Bool {
            if case let .explicit(pid) = self {
                return pid == processID
            }
            return false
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

    private struct Target {
        let ref: WindowRef
        let deadline: DispatchTime
    }

    /// Grace window during which delayed macOS focus/activation notifications from windows or
    /// processes SweetMX just moved away from are ignored.
    static let gracePeriod: DispatchTimeInterval = .milliseconds(350)
    /// Short one-shot window after raising a window to catch macOS Space-activation bounces where
    /// WindowServer promotes a same-app sibling on another display ~25–50 ms after
    /// `NSRunningApplication.activate()` completes.
    static let activationBouncePeriod: DispatchTimeInterval = .milliseconds(120)

    /// Target window of SweetMX's most recent raise until its activation completes or expires.
    private var expected: Target?
    /// One-shot guard that outlives the immediate synchronous raise echo long enough to re-raise
    /// the target once if macOS's delayed app-activation Space switch promotes a sibling window.
    private var activationBounce: Target?
    /// Outgoing windows whose late focus reports expire on individual deadlines, so rapid
    /// multi-hop or peek-and-return switches never forget an earlier outgoing window.
    private var suppressedWindows: [WindowID: DispatchTime] = [:]
    /// Outgoing processes whose late hidden-window reports are ignored until their deadlines.
    private var suppressedProcesses: [pid_t: DispatchTime] = [:]
    /// Last managed window observed as focused by macOS; keeps unchanged OS focus behind an empty
    /// workspace from looking like a fresh activation.
    private var lastObserved: WindowRef?

    /// Records a SweetMX-initiated raise after raising succeeded, suppressing outgoing windows and
    /// any previously observed OS-focused window until asynchronous activation settles.
    mutating func noteRaised(
        target: WindowRef,
        outgoing: WindowRef?,
        now: DispatchTime = .now()
    ) {
        prune(now: now)
        let deadline = now + Self.gracePeriod
        if let previous = expected, previous.ref.window != target.window {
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
        expected = Target(ref: target, deadline: deadline)
        activationBounce = Target(ref: target, deadline: now + Self.activationBouncePeriod)
    }

    /// Records a SweetMX-initiated transition to an empty workspace where macOS keeps focus on the
    /// outgoing hidden window.
    mutating func noteEmptyWorkspace(outgoing: WindowRef?, now: DispatchTime = .now()) {
        prune(now: now)
        let deadline = now + Self.gracePeriod
        if let previous = expected {
            suppress(previous.ref, until: deadline)
        }
        if let outgoing {
            suppress(outgoing, until: deadline)
            lastObserved = outgoing
        }
        expected = nil
        activationBounce = nil
    }

    /// Notes that macOS focus moved to an unmanaged process or a floating/untracked element.
    /// Keeps `lastObserved` intact while the current workspace is empty so dismissing a transient
    /// overlay (menu bar, Spotlight, sheet) does not make the hidden background window look new.
    mutating func noteUnmanagedFocus(currentFocus: WindowID?) {
        activationBounce = nil
        guard currentFocus != nil else { return }
        lastObserved = nil
    }

    /// Clears references to a window that closed or started floating.
    mutating func forget(_ window: WindowID) {
        suppressedWindows.removeValue(forKey: window)
        if expected?.ref.window == window {
            expected = nil
        }
        if activationBounce?.ref.window == window {
            activationBounce = nil
        }
        if lastObserved?.window == window {
            lastObserved = nil
        }
    }

    /// Clears references to a process that exited.
    mutating func forget(processID: pid_t) {
        suppressedProcesses.removeValue(forKey: processID)
        if expected?.ref.processID == processID {
            expected = nil
        }
        if activationBounce?.ref.processID == processID {
            activationBounce = nil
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
        if let expected, expected.ref.window == ref.window {
            // Clear outgoing suppression once macOS actually arrives on `target` (an explicit
            // activation/focus event or a real transition from a different window). A passive
            // reconcile that sees the still-frontmost window during a peek-and-return keeps
            // outgoing suppression armed until the queued activation clears or expires.
            if isExplicit || lastObserved?.window != ref.window {
                self.expected = nil
                suppressedWindows.removeAll()
                suppressedProcesses.removeAll()
            }
            lastObserved = ref
            return .ignore
        }
        // Catch macOS app-activation bounces where activating a multi-display app promotes a
        // visible sibling on another display instead of (or shortly after) `target`. Runs before
        // `isSuppressed` so real OS focus is actually restored to `target` once the app is active.
        if canRestore,
           let bounce = activationBounce,
           !isHidden,
           bounce.ref.processID == ref.processID,
           bounce.ref.window != ref.window,
           currentFocus == bounce.ref.window
        {
            activationBounce = nil
            expected = Target(ref: bounce.ref, deadline: now + Self.gracePeriod)
            return .restore(bounce.ref.window)
        }
        if isSuppressed(ref, isHidden: isHidden) {
            // Never record an ignored visible window as `lastObserved` or a genuine click during a
            // transition would permanently desync model focus from macOS focus.
            if isHidden {
                lastObserved = ref
            }
            return .ignore
        }
        // Passive reconciles (such as launching a new app onto an empty workspace) must never
        // bounce to a hidden window on another workspace.
        if !isExplicit, isHidden {
            lastObserved = ref
            return .ignore
        }
        guard isExplicit || ref.window != lastObserved?.window else { return .ignore }
        lastObserved = ref
        guard currentFocus != ref.window else { return .ignore }
        expected = nil
        activationBounce = nil
        return .follow
    }

    private mutating func suppress(_ ref: WindowRef, until deadline: DispatchTime) {
        suppressedWindows[ref.window] = maxDeadline(suppressedWindows[ref.window], deadline)
        suppressedProcesses[ref.processID] = maxDeadline(suppressedProcesses[ref.processID], deadline)
    }

    private mutating func prune(now: DispatchTime) {
        if let expected, expected.deadline <= now {
            self.expected = nil
        }
        if let activationBounce, activationBounce.deadline <= now {
            self.activationBounce = nil
        }
        suppressedWindows = suppressedWindows.filter { $0.value > now }
        suppressedProcesses = suppressedProcesses.filter { $0.value > now }
    }

    private func isSuppressed(_ ref: WindowRef, isHidden: Bool) -> Bool {
        // Once no raise transition is in flight, a visible window on the current workspace is
        // never suppressed so clicking a sibling always takes effect immediately.
        if !isHidden, expected == nil {
            return false
        }
        if suppressedWindows[ref.window] != nil {
            return true
        }
        // While activating an app for a specific target window, ignore any stale window report of
        // that same app (whether hidden on another workspace or visible on another monitor) until
        // the target arrives or the grace period expires.
        if let expected, expected.ref.processID == ref.processID, ref.window != expected.ref.window {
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
