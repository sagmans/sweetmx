// Single owner of `tracked` windows, placement state, Accessibility frame moves, and snapshot
// reporting for `TilingRun`.
//
// Keeps `tracked: [WindowID: Tracked]` private so no other subsystem can mutate window placement
// records, minimum-size refusal state, or crash-rescue entries out of sync.

import AppKit
import WMCore

/// Owns the per-window placement ledger and translates individual window operations into real
/// Accessibility frame moves, corner hides, raises, and crash-rescue updates.
struct WindowPlacementStore {
    /// Where the run last put a window, or may have put it. When it is not known whether a
    /// move to the corner was made, the record says hidden so stop still returns it.
    enum Placement: Equatable {
        /// On screen in the model's frame; `settled` is the post-move frame (nil before first move).
        case tiled(settled: Rect?)
        /// Parked at a display's unobstructed hiding corner with one point showing.
        case hidden
        /// Temporarily out of the tiling tree inside a macOS native full-screen Space.
        case fullScreen
        /// Outside the tiling model (minimized, forced-float rule, or hidden app); restores on stop.
        case floating

        /// True while the window belongs to a `WMState` workspace tree (tiled or hidden).
        var isManagedInTree: Bool {
            switch self {
            case .tiled, .hidden: true
            case .floating, .fullScreen: false
            }
        }
    }

    /// One window the run has moved, from the first move until the window closes.
    struct Tracked {
        /// Refreshed when a retained window reopens under the same `WindowID` with a new `AXUIElement`.
        var window: AccessibleWindow
        let processID: pid_t
        /// Pre-tiling frame restored when tiling stops or the window floats.
        let original: Rect
        /// Last observed window size, cleared on float or failed placement so stale size never skips resize.
        var knownSize: Size?
        var placement: Placement
        /// True after keeping a larger size once; a second refusal after `settleDelay` sets the limit.
        var refusedSize = false
        /// Bounds origin-clamp follow-up retries to one attempt per placement.
        var retriedOrigin = false
        /// Consecutive re-hide count for an escaped hidden window; reset on hides, wakes, and display changes.
        var rehideAttempts = 0
    }

    private var tracked: [WindowID: Tracked] = [:]

    var count: Int {
        tracked.count
    }

    var isEmpty: Bool {
        tracked.isEmpty
    }

    /// Managed window IDs in deterministic ascending order for auditing and stop/restore passes.
    var managedWindowIDs: [WindowID] {
        tracked.filter(\.value.placement.isManagedInTree).keys.sorted()
    }

    /// Corner-hidden window IDs in deterministic ascending order for corner-change re-hiding.
    var hiddenWindowIDs: [WindowID] {
        tracked.filter { $0.value.placement == .hidden }.keys.sorted()
    }

    /// Windows currently in native full-screen Spaces, retained across stop so their original frames survive.
    var fullScreenWindowIDs: Set<WindowID> {
        Set(tracked.filter { $0.value.placement == .fullScreen }.keys)
    }

    /// All tracked windows owned by `processID` in deterministic ascending order.
    func windows(of processID: pid_t) -> [WindowID] {
        tracked.filter { $0.value.processID == processID }.keys.sorted()
    }

    func entry(for id: WindowID) -> Tracked? {
        tracked[id]
    }

    func placement(of id: WindowID) -> Placement? {
        tracked[id]?.placement
    }

    func isManagedInTree(_ id: WindowID) -> Bool {
        tracked[id]?.placement.isManagedInTree == true
    }

    func isHidden(_ id: WindowID) -> Bool {
        tracked[id]?.placement == .hidden
    }

    /// Returns a focus-tracking reference only for tracked windows so untracked IDs stay ignored.
    func windowRef(for id: WindowID?) -> FocusTracker.WindowRef? {
        guard let id, let processID = tracked[id]?.processID else { return nil }
        return FocusTracker.WindowRef(window: id, processID: processID)
    }

    /// True when `id` is tiled and currently inside an active display's visible (non-zoomed-out)
    /// view on `state.currentCoord`, avoiding full-grid scans.
    func isVisibleOnCurrentWorkspace(_ id: WindowID, in state: WMState) -> Bool {
        guard let placement = tracked[id]?.placement, case .tiled = placement else { return false }
        return state.orderedDisplays.contains { display in
            state.workspace(at: state.currentCoord, on: display.id).visibleWindows.contains(id)
        }
    }

    /// Live, answering, in-tree managed windows owned by any PID in `processIDs`.
    func managedCandidates(for processIDs: Set<pid_t>, processes: ProcessWatcher) -> Set<WindowID> {
        Set(tracked.compactMap { id, known -> WindowID? in
            guard known.placement.isManagedInTree,
                  processIDs.contains(known.processID),
                  processes.isAnswering(known.processID),
                  WindowServer.ownerPID(of: id) == known.processID
            else { return nil }
            return id
        })
    }

    /// Builds restore entries for every non-full-screen tracked window when tiling stops.
    /// Native full-screen windows live in separate macOS Spaces and stay untouched on stop.
    func restoreEntriesForStop() -> [StrandedWindows.Entry] {
        tracked.sorted { $0.key < $1.key }.compactMap { _, known -> StrandedWindows.Entry? in
            guard known.placement != .fullScreen else { return nil }
            return StrandedWindows.Entry(
                window: known.window,
                processID: known.processID,
                original: known.original,
                needsReveal: known.placement == .hidden
            )
        }
    }

    /// Captures non-PII metadata and optional pre-tiling frames for every window in `state.orderedWindows`.
    ///
    /// Pass `retainedOriginalIDs` during stop so only stranded or native-full-screen windows keep
    /// saved pre-tiling frames on disk; restored windows drop stale originals until the next run.
    func sessionWindowMetadata(
        state: WMState,
        processes: ProcessWatcher,
        retainedOriginalIDs: Set<WindowID>? = nil
    ) -> [SessionWindowMetadata] {
        state.orderedWindows.compactMap { id in
            guard let known = tracked[id] else { return nil }
            let keepOriginal = retainedOriginalIDs.map { $0.contains(id) } ?? true
            return SessionWindowMetadata(
                windowID: id,
                processID: known.processID,
                bundleIdentifier: processes.bundleIdentifier(for: known.processID),
                originalFrame: keepOriginal ? known.original : nil
            )
        }
    }

    /// Lists currently managed in-tree and native-full-screen windows for deferred replay.
    /// Floating windows (minimized, hidden-app, or rule-floated) stay excluded so replay never
    /// pulls them back into tiling trees.
    func liveSessionWindows(
        state: WMState,
        processes: ProcessWatcher,
        rules: AppRuleTable
    ) -> [SessionLiveWindow] {
        state.orderedWindows.compactMap { id in
            guard let known = tracked[id],
                  known.placement.isManagedInTree || known.placement == .fullScreen
            else { return nil }
            return SessionLiveWindow(
                id: id,
                processID: known.processID,
                bundleIdentifier: processes.bundleIdentifier(for: known.processID),
                display: state.displayID(of: id) ?? state.fullScreenDisplay(of: id),
                ruleWorkspace: processes.appRule(for: known.processID, rules: rules)?.workspaceCoord,
                isFullScreen: known.placement == .fullScreen
            )
        }
    }

    /// Publishes every currently hidden tracked window to `CrashRescue`.
    func publishCrashRescue(display: Display) {
        let records = tracked.values.filter { $0.placement == .hidden }.map {
            CrashRescue.WindowRecord(window: $0.window, processID: $0.processID, original: $0.original)
        }
        CrashRescue.remember(records, slot: .hidden, clampTo: display)
    }

    /// Executes an Accessibility operation against a tracked window through `processes`.
    func attempt<Value>(on id: WindowID, via processes: ProcessWatcher, _ body: (AccessibleWindow) throws(AccessibilityFailure) -> Value) -> Value? {
        guard let known = tracked[id] else { return nil }
        return processes.attempt(known.processID) { () throws(AccessibilityFailure) in try body(known.window) }
    }

    mutating func track(_ id: WindowID, _ entry: Tracked) {
        tracked[id] = entry
    }

    /// Refreshes the live `AXUIElement` stored for `window.id` when a retained window reopens.
    mutating func syncElement(_ window: AccessibleWindow) {
        guard let known = tracked[window.id], !known.window.hasSameElement(as: window) else { return }
        tracked[window.id]?.window = window
    }

    mutating func setKnownSize(_ size: Size?, for id: WindowID) {
        tracked[id]?.knownSize = size
    }

    /// Clears cached size and restores `.tiled` placement before an unfloated or exited-full-screen
    /// window re-enters the layout tree, ensuring its first placement issues a full resize.
    mutating func prepareForRetile(_ id: WindowID) {
        tracked[id]?.knownSize = nil
        tracked[id]?.placement = .tiled(settled: nil)
    }

    mutating func resetRehideAttempts(for id: WindowID) {
        tracked[id]?.rehideAttempts = 0
    }

    /// Advances the consecutive re-hide counter when below `limit`, returning `true` if allowed.
    mutating func consumeRehideAttempt(for id: WindowID, limit: Int) -> Bool {
        guard let known = tracked[id], known.rehideAttempts < limit else { return false }
        tracked[id]?.rehideAttempts += 1
        return true
    }

    /// Resets per-window origin-retry and re-hide budgets across wakes and display changes.
    mutating func resetRetryBudgets() {
        for id in tracked.keys {
            tracked[id]?.rehideAttempts = 0
            tracked[id]?.retriedOrigin = false
        }
    }

    /// Moves `id` to `frame` via Accessibility, reporting any newly proven minimum size and
    /// whether origin clamping or a first size refusal needs a delayed placement retry.
    mutating func place(_ id: WindowID, at frame: Rect, state: WMState, processes: ProcessWatcher) -> (limit: Size?, needsRetry: Bool) {
        let knownSize = tracked[id]?.knownSize
        guard let actual = attempt(on: id, via: processes, { window throws(AccessibilityFailure) in try window.setFrame(frame, knownSize: knownSize) }) else {
            // Drop cached size after failure so the next attempt cannot skip resize via a stale value.
            tracked[id]?.knownSize = nil
            return (nil, false)
        }
        tracked[id]?.knownSize = actual.size
        // Always record `actual` as the settled frame so permanently clamped windows do not
        // re-trigger infinite 150 ms `settle()` loops or break `crossDisplayMove` translation checks.
        tracked[id]?.placement = .tiled(settled: actual)
        var retryOrigin = false
        if AccessibleWindow.matchesOrigin(actual, frame.origin) {
            tracked[id]?.retriedOrigin = false
        } else if tracked[id]?.retriedOrigin != true {
            tracked[id]?.retriedOrigin = true
            retryOrigin = true
        }
        let sizeResult = limit(of: id, given: frame, took: actual, state: state)
        return (sizeResult.limit, retryOrigin || sizeResult.needsRetry)
    }

    /// Parks `id` at the unobstructed hiding corner for its display, updating placement before the
    /// move so an unresponsive app that completes the move later still restores on stop.
    mutating func hide(_ id: WindowID, state: WMState, display: Display, processes: ProcessWatcher) {
        let corner = display.hidingCorner(for: state.displayID(of: id))
        let width: Double
        if corner.edge == .left {
            // Left-edge hiding depends on the window's exact width: overestimating by even 2 pt
            // puts the whole window off-screen and makes macOS snap it back into view.
            if let liveSize = attempt(on: id, via: processes, { window throws(AccessibilityFailure) in try window.size() }) {
                tracked[id]?.knownSize = liveSize
                width = liveSize.width
            } else {
                width = tracked[id]?.knownSize?.width ?? tracked[id]?.original.width ?? 0
            }
        } else {
            width = 0
        }
        let point = corner.origin(forWindowWidth: width)
        let wasHidden = tracked[id]?.placement == .hidden
        tracked[id]?.placement = .hidden
        tracked[id]?.retriedOrigin = false
        // Preserve `rehideAttempts` across repeated hides of an already-hidden window so an app
        // that keeps snapping back onto screen still hits its cap instead of spinning forever.
        if !wasHidden {
            tracked[id]?.rehideAttempts = 0
        }
        _ = attempt(on: id, via: processes) { window throws(AccessibilityFailure) in try window.move(to: point) }
    }

    /// Raises `id` via Accessibility and activates its owning application.
    /// Tries cooperative AppKit activation first to avoid extra Accessibility IPC, falling back to
    /// `kAXFrontmostAttribute` when macOS declines to switch from an accessory background app.
    func focus(_ id: WindowID, processes: ProcessWatcher) -> Bool {
        guard let processID = tracked[id]?.processID,
              attempt(on: id, via: processes, { window throws(AccessibilityFailure) in try window.raise() }) != nil
        else { return false }
        if NSRunningApplication(processIdentifier: processID)?.activate() != true,
           let application = processes.application(for: processID)
        {
            _ = processes.attempt(processID) { () throws(AccessibilityFailure) in try application.activate() }
        }
        return true
    }

    /// Removes a managed window from the tiling tree while macOS holds it in native full screen.
    mutating func enterFullScreen(_ id: WindowID, onUntrackFocus: (WindowID) -> Void) -> [Input] {
        guard let known = tracked[id], known.placement.isManagedInTree else { return [] }
        tracked[id]?.knownSize = nil
        tracked[id]?.placement = .fullScreen
        tracked[id]?.retriedOrigin = false
        tracked[id]?.rehideAttempts = 0
        onUntrackFocus(id)
        return [.event(.enteredFullScreen(id))]
    }

    /// Moves a window out of the tiling model while keeping its original frame for restore at stop;
    /// reveals a corner-hidden window back onto screen before releasing it.
    mutating func float(_ id: WindowID, display: Display, processes: ProcessWatcher, onUntrackFocus: (WindowID) -> Void) -> [Input] {
        guard let known = tracked[id], known.placement != .floating else { return [] }
        if known.placement == .hidden {
            let safeOrigin = display.clampToVisible(known.original).origin
            // Keep the window tracked as `.hidden` if reveal fails so stop/crash-rescue still returns it.
            guard attempt(on: id, via: processes, { window throws(AccessibilityFailure) in try window.move(to: safeOrigin) }) != nil else { return [] }
        }
        tracked[id]?.knownSize = nil
        tracked[id]?.placement = .floating
        tracked[id]?.retriedOrigin = false
        tracked[id]?.rehideAttempts = 0
        onUntrackFocus(id)
        return [.event(.destroyed(id))]
    }

    /// Drops a closed window from `tracked`, returning a `.destroyed` model input when managed.
    /// Floating windows already live outside `WMState`, so dropping them emits no model event.
    mutating func drop(_ id: WindowID, processes: ProcessWatcher, onUntrackFocus: (WindowID) -> Void) -> Input? {
        guard let known = tracked.removeValue(forKey: id) else { return nil }
        processes.forgetWindow(id, for: known.processID)
        onUntrackFocus(id)
        return known.placement == .floating ? nil : .event(.destroyed(id))
    }

    /// Reads every managed window's live frame for control-socket queries and timing gates.
    func report(state: WMState, processes: ProcessWatcher) -> WindowEngineSnapshot {
        let frames = Presentation(of: state).frameByWindow
        let rows = tracked.sorted { $0.key < $1.key }
            .filter(\.value.placement.isManagedInTree)
            .map { id, known in
                WindowEngineManagedWindow(
                    id: id,
                    processID: known.processID,
                    frame: frames[id],
                    actual: attempt(on: id, via: processes) { window throws(AccessibilityFailure) in try window.frame() }
                )
            }
        return WindowEngineSnapshot(state: state, windows: rows)
    }

    /// What a placement says about the smallest size of a window; nil when it says nothing new.
    private mutating func limit(of id: WindowID, given frame: Rect, took actual: Rect, state: WMState) -> (limit: Size?, needsRetry: Bool) {
        let known = state.minimumSize(of: id)
        let tolerance = AccessibleWindow.frameTolerance
        let wider = actual.width > frame.width + tolerance
        let taller = actual.height > frame.height + tolerance
        guard wider || taller else {
            tracked[id]?.refusedSize = false
            // Lower a previously recorded minimum when the window now accepts a smaller frame.
            let proven = Size(width: min(known.width, frame.width), height: min(known.height, frame.height))
            return (proven == known ? nil : proven, false)
        }
        // Require a second refusal after `settleDelay` so asynchronous resizes are not mistaken for
        // permanent minimum-size constraints.
        guard tracked[id]?.refusedSize == true else {
            tracked[id]?.refusedSize = true
            return (nil, true)
        }
        let limit = Size(width: wider ? actual.width : known.width, height: taller ? actual.height : known.height)
        return (limit == known ? nil : limit, false)
    }
}

extension Presentation {
    /// Maps each visible window ID to its frame, keeping the first entry deterministically if duplicated.
    var frameByWindow: [WindowID: Rect] {
        Dictionary(frames.map { ($0.window, $0.frame) }) { first, _ in first }
    }
}
