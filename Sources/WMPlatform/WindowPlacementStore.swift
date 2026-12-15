// Single owner of `tracked` windows, placement state, model-step effect application, and snapshot
// reporting for `TilingRun`.
//
// Keeps `tracked: [WindowID: Tracked]` private so no other subsystem can mutate window placement
// records, minimum-size refusal state, or crash-rescue entries out of sync, and groups core
// tiling values in `TilingWorld` so higher layers pass one `inout` context.

import AppKit
import WMCore

/// Disjoint coordinator hooks invoked during and after a model step (async timer retry, focus
/// tracking on raises/empty workspaces, and workspace summary / session persistence).
struct TilingStepHooks {
    let onScheduleRetry: (WindowID) -> Void
    var onRaised: (FocusTracker.WindowRef, FocusTracker.WindowRef?) -> Void = { _, _ in }
    var onEmptyWorkspace: (FocusTracker.WindowRef?) -> Void = { _ in }
    let afterStep: (WMState, WindowPlacementStore, ProcessWatcher, Bool) -> Void
}

/// Groups core tiling configuration, pure model state, tracked window store, and watched process
/// table so higher-layer collaborators pass one `inout` value instead of four separate parameters.
struct TilingWorld {
    private enum Timing {
        /// A window that took a larger size changes the layout, which can make another window
        /// refuse its new size. Three rounds settle every case seen; a window that still differs
        /// keeps the size it has.
        static let layoutRounds = 3
    }

    var configuration: WindowEngineConfiguration
    var state: WMState
    var placements = WindowPlacementStore()
    var processes: ProcessWatcher

    /// Sends `inputs` through `reduce` and applies the resulting presentation diff up to
    /// `Timing.layoutRounds`, keeping minimum-size feedback self-contained.
    mutating func step(_ inputs: [Input], raise: Bool, hooks: TilingStepHooks) {
        let didReceiveInputs = !inputs.isEmpty
        var inputs = inputs
        var round = 0
        while !inputs.isEmpty, round < Timing.layoutRounds {
            round += 1
            let current = state
            var next = current
            var reportedFocus: WindowID?
            var destroyed: Set<WindowID> = []
            for input in inputs {
                next = reduce(next, input).state
                switch input {
                case let .event(.focused(window)): reportedFocus = window
                case let .event(.destroyed(window)): destroyed.insert(window)
                default: break
                }
            }
            state = next
            let previousPresentation = Presentation(of: current)
            let nextPresentation = Presentation(of: next)
            let effects = previousPresentation.effects(to: nextPresentation, reportedFocus: reportedFocus, invalidated: destroyed)
            inputs = apply(effects, raise: raise, outgoingFocus: previousPresentation.focus, onScheduleRetry: hooks.onScheduleRetry, onRaised: hooks.onRaised)
            if raise, nextPresentation.focus == nil {
                hooks.onEmptyWorkspace(placements.windowRef(for: previousPresentation.focus))
            }
        }
        placements.publishCrashRescue(display: configuration.display)
        hooks.afterStep(state, placements, processes, didReceiveInputs)
    }

    /// Re-applies the model's current visible frame or hiding corner to `ids`.
    mutating func replace(_ ids: [WindowID], hooks: TilingStepHooks) {
        guard !ids.isEmpty else { return }
        let presentation = Presentation(of: state)
        let frames = presentation.frameByWindow
        let hidden = Set(presentation.hidden)
        let effects = ids.compactMap { id -> Effect? in
            if let frame = frames[id] {
                return .setFrame(id, frame)
            }
            return hidden.contains(id) ? .hide(id) : nil
        }
        let limits = apply(effects, raise: false, outgoingFocus: nil, onScheduleRetry: hooks.onScheduleRetry)
        step(limits, raise: false, hooks: hooks)
    }

    /// Applies one batch of model effects and returns any newly discovered minimum-size limits.
    mutating func apply(
        _ effects: [Effect],
        raise: Bool,
        outgoingFocus: WindowID?,
        onScheduleRetry: (WindowID) -> Void,
        onRaised: (FocusTracker.WindowRef, FocusTracker.WindowRef?) -> Void = { _, _ in }
    ) -> [Input] {
        var limits: [Input] = []
        for effect in effects {
            switch effect {
            case let .hide(window):
                placements.hide(window, state: state, display: configuration.display, processes: &processes)
            case let .setFrame(window, frame):
                if let limit = placements.place(window, at: frame, state: state, processes: &processes, onScheduleRetry: onScheduleRetry) {
                    limits.append(.event(.minimumSize(window, limit)))
                }
            case let .raiseAndFocus(window):
                if raise, placements.focus(window, processes: &processes), let targetRef = placements.windowRef(for: window) {
                    onRaised(targetRef, placements.windowRef(for: outgoingFocus))
                }
            }
        }
        return limits
    }
}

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

    var managedWindowIDs: [WindowID] {
        tracked.filter(\.value.placement.isManagedInTree).keys.sorted()
    }

    var hiddenWindowIDs: [WindowID] {
        tracked.filter { $0.value.placement == .hidden }.keys.sorted()
    }

    var fullScreenWindowIDs: Set<WindowID> {
        Set(tracked.filter { $0.value.placement == .fullScreen }.keys)
    }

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

    /// Captures a validated `WMSessionSnapshot` combining `state` with tracked pre-tiling frames.
    func makeSessionSnapshot(state: WMState, processes: ProcessWatcher, retainedOriginalIDs: Set<WindowID>? = nil) -> WMSessionSnapshot {
        let metadata: [SessionWindowMetadata] = state.orderedWindows.compactMap { id in
            guard let known = tracked[id] else { return nil }
            let keepOriginal = retainedOriginalIDs.map { $0.contains(id) } ?? true
            return SessionWindowMetadata(
                windowID: id,
                processID: known.processID,
                bundleIdentifier: processes.bundleIdentifier(for: known.processID),
                originalFrame: keepOriginal ? known.original : nil
            )
        }
        return WMSessionSnapshot.capture(from: state, windows: metadata, bootSessionID: PrivateFileStore.currentBootSessionID)
    }

    /// Publishes every currently hidden tracked window to `CrashRescue`.
    func publishCrashRescue(display: Display) {
        let records = tracked.values.filter { $0.placement == .hidden }.map {
            CrashRescue.WindowRecord(window: $0.window, processID: $0.processID, original: $0.original)
        }
        CrashRescue.remember(records, slot: .hidden, clampTo: display)
    }

    /// Executes an Accessibility operation against a tracked window through `processes`.
    func attempt<Value>(on id: WindowID, via processes: inout ProcessWatcher, _ body: (AccessibleWindow) throws(AccessibilityFailure) -> Value) -> Value? {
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

    /// Moves `id` to `frame` via Accessibility and reports any newly proven minimum size.
    mutating func place(_ id: WindowID, at frame: Rect, state: WMState, processes: inout ProcessWatcher, onScheduleRetry: (WindowID) -> Void) -> Size? {
        let knownSize = tracked[id]?.knownSize
        guard let actual = attempt(on: id, via: &processes, { window throws(AccessibilityFailure) in try window.setFrame(frame, knownSize: knownSize) }) else {
            tracked[id]?.knownSize = nil
            return nil
        }
        tracked[id]?.knownSize = actual.size
        // Always record `actual` as the settled frame so permanently clamped windows do not
        // re-trigger infinite 150 ms `settle()` loops or break `crossDisplayMove` translation checks.
        tracked[id]?.placement = .tiled(settled: actual)
        var scheduleRetry = false
        if AccessibleWindow.matchesOrigin(actual, frame.origin) {
            tracked[id]?.retriedOrigin = false
        } else if tracked[id]?.retriedOrigin != true {
            tracked[id]?.retriedOrigin = true
            scheduleRetry = true
        }
        let sizeResult = limit(of: id, given: frame, took: actual, state: state)
        if scheduleRetry || sizeResult.needsRetry {
            onScheduleRetry(id)
        }
        return sizeResult.limit
    }

    /// Parks `id` at the unobstructed hiding corner for its display, updating placement before the
    /// move so an unresponsive app that completes the move later still restores on stop.
    mutating func hide(_ id: WindowID, state: WMState, display: Display, processes: inout ProcessWatcher) {
        let corner = display.hidingCorner(for: state.displayID(of: id))
        let width: Double
        if corner.edge == .left {
            // Left-edge hiding depends on the window's exact width: overestimating by even 2 pt
            // puts the whole window off-screen and makes macOS snap it back into view.
            if let liveSize = attempt(on: id, via: &processes, { window throws(AccessibilityFailure) in try window.size() }) {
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
        if !wasHidden {
            tracked[id]?.rehideAttempts = 0
        }
        _ = attempt(on: id, via: &processes) { window throws(AccessibilityFailure) in try window.move(to: point) }
    }

    /// Raises `id` via Accessibility and activates its owning application.
    func focus(_ id: WindowID, processes: inout ProcessWatcher) -> Bool {
        guard let processID = tracked[id]?.processID,
              attempt(on: id, via: &processes, { window throws(AccessibilityFailure) in try window.raise() }) != nil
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
    mutating func float(_ id: WindowID, display: Display, processes: inout ProcessWatcher, onUntrackFocus: (WindowID) -> Void) -> [Input] {
        guard let known = tracked[id], known.placement != .floating else { return [] }
        if known.placement == .hidden {
            let safeOrigin = display.clampToVisible(known.original).origin
            guard attempt(on: id, via: &processes, { window throws(AccessibilityFailure) in try window.move(to: safeOrigin) }) != nil else { return [] }
        }
        tracked[id]?.knownSize = nil
        tracked[id]?.placement = .floating
        tracked[id]?.retriedOrigin = false
        tracked[id]?.rehideAttempts = 0
        onUntrackFocus(id)
        return [.event(.destroyed(id))]
    }

    /// Drops a closed window from `tracked`, returning a `.destroyed` model input when managed.
    mutating func drop(_ id: WindowID, processes: ProcessWatcher, onUntrackFocus: (WindowID) -> Void) -> Input? {
        guard let known = tracked.removeValue(forKey: id) else { return nil }
        processes.forgetWindow(id, for: known.processID)
        onUntrackFocus(id)
        return known.placement == .floating ? nil : .event(.destroyed(id))
    }

    /// Reads every managed window's live frame for control-socket queries and timing gates.
    func report(state: WMState, processes: inout ProcessWatcher) -> WindowEngineSnapshot {
        let frames = Presentation(of: state).frameByWindow
        let rows = tracked.sorted { $0.key < $1.key }
            .filter(\.value.placement.isManagedInTree)
            .map { id, known in
                WindowEngineManagedWindow(
                    id: id,
                    processID: known.processID,
                    frame: frames[id],
                    actual: attempt(on: id, via: &processes) { window throws(AccessibilityFailure) in try window.frame() }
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
            let proven = Size(width: min(known.width, frame.width), height: min(known.height, frame.height))
            return (proven == known ? nil : proven, false)
        }
        guard tracked[id]?.refusedSize == true else {
            tracked[id]?.refusedSize = true
            return (nil, true)
        }
        let limit = Size(width: wider ? actual.width : known.width, height: taller ? actual.height : known.height)
        return (limit == known ? nil : limit, false)
    }
}

extension Presentation {
    /// The frame of each window in view, by window.
    var frameByWindow: [WindowID: Rect] {
        Dictionary(frames.map { ($0.window, $0.frame) }) { first, _ in first }
    }
}
