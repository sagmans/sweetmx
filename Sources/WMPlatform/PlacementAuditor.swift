// Post-drag geometry settling, cross-display drag detection, and post-transition placement
// verification (overlap snap-back and hidden-escape healing) for `TilingRun`.
//
// Owns `displaySettleGeneration` privately and sequences audit, reconcile, cross-display move,
// and frame repair strictly downward so `TilingRun` stays thin with zero `inout` aliasing.

import Dispatch
import WMCore

/// Audits real Accessibility window frames against tiled layouts and hiding corners after user
/// drags, display topology changes, and wake/unlock transitions.
struct PlacementAuditor {
    enum Timing {
        /// A drag sends a notification for each step. The run waits for a pause this long before
        /// putting the window back, and again while the mouse button is down. An app that applies
        /// a new size late gets the same time before its answer counts as a refusal.
        static let settleDelay: DispatchTimeInterval = .milliseconds(150)
        /// Follow-up audit after display topology changes or wake/unlock so late WindowServer and
        /// AppKit screen-clamping passes never leave tiled windows overlapping or hidden workspaces
        /// visible on screen.
        static let displaySettleDelay: DispatchTimeInterval = .milliseconds(400)
        /// Maximum consecutive re-hide attempts for an escaped hidden window before yielding to an
        /// app that persistently constrains its own frame back onto screen, preventing AX spin.
        static let maxConsecutiveRehides = 3
    }

    /// Outcome of auditing one `.hidden` managed window against the hiding corners.
    enum HiddenAuditOutcome {
        case ok
        case needsReconcile
        case escaped
    }

    /// Outcome of running a scheduled post-transition placement verification pass.
    enum VerificationOutcome {
        case ignored
        case dragging
        case screenLocked
        case completed
    }

    /// Per-pass lazy focus cache shared across hidden-window audits so normal workspace hides
    /// avoid system-wide `focusedProcess()` AX IPC and multi-window escapes query focus once.
    typealias HiddenAuditFocusCache = (focusedProcess: pid_t??, focusedWindowByPID: [pid_t: WindowID?])

    /// Monotonic token canceling stale post-transition placement audits on sleep or newer updates.
    private var displaySettleGeneration: UInt64 = 0

    /// Cancels any scheduled post-transition placement audit (called on sleep/lock).
    mutating func invalidatePendingVerification() {
        displaySettleGeneration &+= 1
    }

    /// Advances and returns the verification token for a newly coalesced post-transition audit.
    mutating func nextVerificationGeneration() -> UInt64 {
        displaySettleGeneration &+= 1
        return displaySettleGeneration
    }

    /// Reconciles tiled windows of `processID` that moved away from their settled frames:
    /// reassigns genuine cross-monitor drags, routes full-screen/floating transitions through
    /// reconcile, and snaps same-display drags or escaped hidden windows back into place.
    /// Returns `true` when the screen locked mid-pass so the coordinator transitions to sleep.
    @discardableResult
    func settle(
        processID: pid_t,
        in world: inout TilingWorld,
        focus: inout FocusCoordinator,
        activation: inout ActivationRetryController,
        hooks: FocusCoordinator.Hooks
    ) -> Bool {
        guard !world.configuration.isScreenLocked() else { return true }
        var moved: [(id: WindowID, previousSettled: Rect?, actual: Rect)] = []
        var escapedHidden: [WindowID] = []
        var needsReconcile = false
        var focusCache: HiddenAuditFocusCache = (nil, [:])
        for id in world.placements.windows(of: processID) {
            guard let placement = world.placements.placement(of: id) else { continue }
            switch placement {
            case .fullScreen:
                if world.placements.attempt(on: id, via: &world.processes, { window throws(AccessibilityFailure) in try window.classify() }) == .tileable {
                    needsReconcile = true
                }
            case let .tiled(settled):
                guard let actual = world.placements.attempt(on: id, via: &world.processes, { window throws(AccessibilityFailure) in try window.frame() }) else {
                    continue
                }
                world.placements.setKnownSize(actual.size, for: id)
                guard actual != settled else { continue }
                if world.placements.attempt(on: id, via: &world.processes, { window throws(AccessibilityFailure) in try window.classify() }) != .tileable {
                    needsReconcile = true
                } else {
                    moved.append((id: id, previousSettled: settled, actual: actual))
                }
            case .hidden:
                switch auditHiddenWindow(id, in: &world, activation: activation, focusCache: &focusCache) {
                case .ok: break
                case .needsReconcile: needsReconcile = true
                case .escaped: escapedHidden.append(id)
                }
            case .floating:
                continue
            }
        }
        if needsReconcile,
           focus.reconcile([processID], in: &world, activation: &activation, hooks: hooks)
        {
            return true
        }
        if world.configuration.display.monitors.count > 1 {
            let crossDisplayInputs = moved.compactMap { entry -> Input? in
                guard world.placements.placement(of: entry.id) == .tiled(settled: entry.previousSettled) else { return nil }
                return Self.crossDisplayMove(for: entry.id, from: entry.previousSettled, to: entry.actual, in: world)
            }
            if !crossDisplayInputs.isEmpty {
                world.step(crossDisplayInputs, raise: false, hooks: hooks.step)
            }
        }
        guard !world.configuration.isScreenLocked() else { return true }
        let snapBack = moved.compactMap { entry -> WindowID? in
            guard world.placements.placement(of: entry.id) == .tiled(settled: entry.previousSettled) else { return nil }
            return entry.id
        }
        let stillHidden = escapedHidden.filter { world.placements.isHidden($0) }
        world.replace(snapBack + stillHidden, hooks: hooks.step)
        return false
    }

    /// Audits every in-tree managed window after a display change or wake/unlock, healing late
    /// WindowServer or AppKit clamping passes that pulled hidden windows onto screen or shifted
    /// tiled windows into overlap.
    func verifyManagedPlacement(
        generation: UInt64,
        in world: inout TilingWorld,
        focus: inout FocusCoordinator,
        activation: inout ActivationRetryController,
        hooks: FocusCoordinator.Hooks
    ) -> VerificationOutcome {
        guard generation == displaySettleGeneration else { return .ignored }
        guard !world.configuration.isScreenLocked() else { return .screenLocked }
        if WindowServer.isDragging {
            return .dragging
        }
        let presentation = Presentation(of: world.state)
        let frames = presentation.frameByWindow
        let hidden = Set(presentation.hidden)
        var focusCache: HiddenAuditFocusCache = (nil, [:])
        var reconcilePIDs: Set<pid_t> = []
        var needsRepair: [WindowID] = []

        for id in world.placements.managedWindowIDs {
            if let target = frames[id] {
                guard let known = world.placements.entry(for: id),
                      let actual = world.placements.attempt(on: id, via: &world.processes, { window throws(AccessibilityFailure) in try window.frame() }),
                      !Self.matchesTargetFrame(actual, target: target, minimumSize: world.state.minimumSize(of: id))
                else {
                    continue
                }
                if world.placements.attempt(on: id, via: &world.processes, { window throws(AccessibilityFailure) in try window.classify() }) == .tileable {
                    needsRepair.append(id)
                } else {
                    reconcilePIDs.insert(known.processID)
                }
            } else if hidden.contains(id), let known = world.placements.entry(for: id) {
                switch auditHiddenWindow(id, in: &world, activation: activation, focusCache: &focusCache) {
                case .ok: break
                case .needsReconcile: reconcilePIDs.insert(known.processID)
                case .escaped: needsRepair.append(id)
                }
            }
        }
        if !reconcilePIDs.isEmpty,
           focus.reconcile(reconcilePIDs.sorted(), in: &world, activation: &activation, hooks: hooks)
        {
            return .screenLocked
        }
        guard !world.configuration.isScreenLocked() else { return .screenLocked }
        let stillManaged = needsRepair.filter { world.placements.isManagedInTree($0) }
        world.replace(stillManaged, hooks: hooks.step)
        return .completed
    }

    /// Checks whether a `.hidden` window escaped its hiding corner without fighting active user
    /// focus, native full-screen/minimize transitions, or apps that persistently clamp onto screen.
    private func auditHiddenWindow(
        _ id: WindowID,
        in world: inout TilingWorld,
        activation: ActivationRetryController,
        focusCache: inout HiddenAuditFocusCache
    ) -> HiddenAuditOutcome {
        guard let known = world.placements.entry(for: id),
              !activation.isPending(for: known.processID),
              let actual = world.placements.attempt(on: id, via: &world.processes, { window throws(AccessibilityFailure) in try window.frame() })
        else { return .ok }
        if world.configuration.display.isHidden(actual, tolerance: AccessibleWindow.frameTolerance) {
            world.placements.resetRehideAttempts(for: id)
            return .ok
        }
        guard world.placements.attempt(on: id, via: &world.processes, { window throws(AccessibilityFailure) in try window.classify() }) == .tileable else {
            return .needsReconcile
        }
        let focusedProcess = focusCache.focusedProcess ?? {
            let pid = AccessibleApplication.focusedProcess()
            focusCache.focusedProcess = .some(pid)
            return pid
        }()
        if focusedProcess == known.processID {
            let activeWindow: WindowID?
            if let cached = focusCache.focusedWindowByPID[known.processID] {
                activeWindow = cached
            } else {
                let resolved = world.processes.application(for: known.processID).flatMap { application in
                    world.processes.attempt(known.processID) { () throws(AccessibilityFailure) -> WindowID? in
                        try application.focusedWindow()
                    }
                } ?? nil
                focusCache.focusedWindowByPID[known.processID] = resolved
                activeWindow = resolved
            }
            if activeWindow == id {
                return .ok
            }
        }
        guard world.placements.consumeRehideAttempt(for: id, limit: Timing.maxConsecutiveRehides) else {
            return .ok
        }
        return .escaped
    }

    /// True when `actual` sits at `target.origin` and matches `target.size` (or the window's known
    /// enforced `minimumSize` when it exceeds `target`), used by post-transition placement audits.
    private static func matchesTargetFrame(_ actual: Rect, target: Rect, minimumSize: Size) -> Bool {
        guard AccessibleWindow.matchesOrigin(actual, target.origin) else { return false }
        let tolerance = AccessibleWindow.frameTolerance
        let widthOK = abs(actual.width - target.width) <= tolerance
            || (minimumSize.width > target.width + tolerance && abs(actual.width - minimumSize.width) <= tolerance)
        let heightOK = abs(actual.height - target.height) <= tolerance
            || (minimumSize.height > target.height + tolerance && abs(actual.height - minimumSize.height) <= tolerance)
        return widthOK && heightOK
    }

    /// Returns `.movedToDisplay` when `actual` reflects a genuine translation onto a different
    /// connected monitor rather than an in-place edge/corner resize or async min-size refusal.
    private static func crossDisplayMove(for id: WindowID, from settled: Rect?, to actual: Rect, in world: TilingWorld) -> Input? {
        guard let settled,
              wasTranslated(from: settled, to: actual, tolerance: AccessibleWindow.frameTolerance),
              let sourceDisplay = world.state.displayID(of: id),
              let targetDisplay = WindowReconciler.visibleDisplay(for: actual, on: world.configuration.display),
              targetDisplay != sourceDisplay
        else { return nil }
        return .event(.movedToDisplay(id, targetDisplay))
    }

    /// True when both edges along at least one axis shifted in the same direction beyond
    /// `tolerance`, distinguishing real window translation from edge/corner resizes or symmetric
    /// in-place expansion.
    private static func wasTranslated(from settled: Rect, to actual: Rect, tolerance: Double) -> Bool {
        func axisShifted(_ startDelta: Double, _ endDelta: Double) -> Bool {
            abs(startDelta) > tolerance && abs(endDelta) > tolerance && (startDelta > 0) == (endDelta > 0)
        }
        return axisShifted(actual.x - settled.x, actual.maxX - settled.maxX)
            || axisShifted(actual.y - settled.y, actual.maxY - settled.maxY)
    }
}
