import Dispatch
import WMCore

/// Tracks focus transitions SweetMX initiated so asynchronous macOS app activations cannot bounce
/// the workspace back to an outgoing or hidden window while genuine external focus switches
/// (Cmd+Tab, Dock, clicking another window, or an app's Window menu) still take effect.
struct FocusTracker {
    /// What prompted the engine to inspect macOS focus.
    enum Trigger: Equatable {
        /// Incidental reconcile (window created/closed, startup, refresh, retry, app launch/hide/unhide).
        case passive
        /// Accessibility reported a focused/main window change inside this process.
        case windowFocus(pid_t)
        /// macOS activated this application (`didActivateApplicationNotification`).
        case appActivation(pid_t)

        func matches(_ processID: pid_t) -> Bool {
            switch self {
            case .passive:
                false
            case let .windowFocus(pid), let .appActivation(pid):
                pid == processID
            }
        }
    }

    private struct Target {
        let window: WindowID
        let processID: pid_t
        let deadline: DispatchTime
    }

    private struct Observed {
        let window: WindowID
        let processID: pid_t
    }

    /// Grace window during which delayed macOS focus/activation notifications from windows or
    /// processes SweetMX just moved away from are ignored.
    static let gracePeriod: DispatchTimeInterval = .milliseconds(350)

    /// Target window of SweetMX's most recent raise until its activation completes or expires.
    private var expected: Target?
    /// Outgoing windows whose late focus reports expire on individual deadlines, so rapid
    /// multi-hop or peek-and-return switches never forget an earlier outgoing window.
    private var suppressedWindows: [WindowID: DispatchTime] = [:]
    /// Outgoing processes whose late hidden-window reports are ignored until their deadlines.
    private var suppressedProcesses: [pid_t: DispatchTime] = [:]
    /// Last managed window observed as focused by macOS; keeps unchanged OS focus behind an empty
    /// workspace from looking like a fresh activation.
    private var lastObserved: Observed?

    /// Records a SweetMX-initiated raise after raising succeeded, suppressing outgoing windows and
    /// any previously observed OS-focused window until asynchronous activation settles.
    mutating func noteRaised(
        target: WindowID,
        targetProcessID: pid_t,
        outgoing: WindowID?,
        outgoingProcessID: pid_t?,
        now: DispatchTime = .now()
    ) {
        prune(now: now)
        let deadline = now + Self.gracePeriod
        if let previous = expected, previous.window != target {
            suppress(window: previous.window, processID: previous.processID, until: deadline)
        }
        if let outgoing, outgoing != target {
            suppress(window: outgoing, processID: outgoingProcessID, until: deadline)
        }
        // Switching out of an empty workspace has `outgoing == nil`, yet the previous workspace's
        // window may still hold macOS focus until `target` finishes activating.
        if let observed = lastObserved, observed.window != target {
            suppress(window: observed.window, processID: observed.processID, until: deadline)
        }
        suppressedWindows.removeValue(forKey: target)
        expected = Target(window: target, processID: targetProcessID, deadline: deadline)
    }

    /// Records a SweetMX-initiated transition to an empty workspace where macOS keeps focus on the
    /// outgoing hidden window.
    mutating func noteEmptyWorkspace(
        outgoing: WindowID?,
        outgoingProcessID: pid_t?,
        now: DispatchTime = .now()
    ) {
        prune(now: now)
        let deadline = now + Self.gracePeriod
        if let previous = expected {
            suppress(window: previous.window, processID: previous.processID, until: deadline)
        }
        if let outgoing {
            suppress(window: outgoing, processID: outgoingProcessID, until: deadline)
            if let outgoingProcessID {
                lastObserved = Observed(window: outgoing, processID: outgoingProcessID)
            }
        }
        expected = nil
    }

    /// Notes that macOS focus moved to an unmanaged process or a floating/untracked element.
    /// Keeps `lastObserved` intact while the current workspace is empty so dismissing a transient
    /// overlay (menu bar, Spotlight, sheet) does not make the hidden background window look new.
    mutating func noteUnmanagedFocus(currentFocus: WindowID?) {
        guard currentFocus != nil else { return }
        lastObserved = nil
    }

    /// Clears references to a window that closed or started floating.
    mutating func forget(_ window: WindowID) {
        suppressedWindows.removeValue(forKey: window)
        if expected?.window == window {
            expected = nil
        }
        if lastObserved?.window == window {
            lastObserved = nil
        }
    }

    /// Clears references to a process that exited.
    mutating func forget(processID: pid_t) {
        suppressedProcesses.removeValue(forKey: processID)
        if expected?.processID == processID {
            expected = nil
        }
        if lastObserved?.processID == processID {
            lastObserved = nil
        }
    }

    /// Returns true when the model should switch focus (and workspace/zoom if needed) to `window`.
    mutating func shouldFollow(
        window: WindowID,
        processID: pid_t,
        isHidden: Bool,
        currentFocus: WindowID?,
        trigger: Trigger,
        now: DispatchTime = .now()
    ) -> Bool {
        prune(now: now)
        if let expected, expected.window == window {
            self.expected = nil
            lastObserved = Observed(window: window, processID: processID)
            return false
        }
        if isSuppressed(window: window, processID: processID, isHidden: isHidden) {
            lastObserved = Observed(window: window, processID: processID)
            return false
        }
        let isExplicit = trigger.matches(processID)
        // Passive reconciles (such as launching a new app onto an empty workspace) must never
        // bounce to a hidden window on another workspace.
        if !isExplicit, isHidden {
            lastObserved = Observed(window: window, processID: processID)
            return false
        }
        guard isExplicit || window != lastObserved?.window else { return false }
        lastObserved = Observed(window: window, processID: processID)
        guard currentFocus != window else { return false }
        expected = nil
        return true
    }

    private mutating func suppress(window: WindowID, processID: pid_t?, until deadline: DispatchTime) {
        suppressedWindows[window] = maxDeadline(suppressedWindows[window], deadline)
        if let processID {
            suppressedProcesses[processID] = maxDeadline(suppressedProcesses[processID], deadline)
        }
    }

    private mutating func prune(now: DispatchTime) {
        if let expected, expected.deadline <= now {
            self.expected = nil
        }
        suppressedWindows = suppressedWindows.filter { $0.value > now }
        suppressedProcesses = suppressedProcesses.filter { $0.value > now }
    }

    private func isSuppressed(window: WindowID, processID: pid_t, isHidden: Bool) -> Bool {
        if suppressedWindows[window] != nil {
            return true
        }
        guard isHidden else { return false }
        if suppressedProcesses[processID] != nil {
            return true
        }
        // While activating an app for a specific visible window, ignore any stale hidden window
        // of that same app (for example a non-native toolkit falling back to `AXMainWindow`).
        if let expected, expected.processID == processID, window != expected.window {
            return true
        }
        return false
    }

    private func maxDeadline(_ existing: DispatchTime?, _ candidate: DispatchTime) -> DispatchTime {
        guard let existing else { return candidate }
        return existing > candidate ? existing : candidate
    }
}
