// Shared runtime world context, fail-closed pass outcomes, step focus events, and session/summary
// output state for `TilingRun` and its collaborators.
//
// Keeps `RunOutput`, `TilingWorld.step`/`replace`/`apply`, and `PassOutcome` below the higher
// coordinators (`WindowReconciler`, `FocusCoordinator`, `PlacementAuditor`, `RunLifecycleGate`) so
// steps return focus transitions as plain values and persist output directly without synchronous
// callbacks back into `TilingRun`.

import Dispatch
import OSLog
import WMCore

/// Result of an Accessibility-emitting collaborator pass that fails closed on screen lock.
///
/// Non-discardable so every caller must handle a mandatory transition into `.sleeping`.
enum PassOutcome {
    /// Pass finished without encountering an active lock screen or off-console switch.
    case completed
    /// Lock screen engaged before or during the pass; caller must transition into `.sleeping`.
    case screenLocked
}

/// Ordered focus side-effects produced by a raising model step or initial session replay so
/// `FocusCoordinator` updates `FocusTracker` after exclusive access to `TilingWorld` ends.
enum StepFocusEvent {
    /// `target` was raised successfully, displacing `outgoing` (when one held focus before).
    case raised(target: FocusTracker.WindowRef, outgoing: FocusTracker.WindowRef?)
    /// A raising step landed on an empty workspace while macOS may still focus `outgoing`.
    case emptyWorkspace(outgoing: FocusTracker.WindowRef?)
}

/// Owns workspace-summary publishing and `wm-session.json` persistence state inside `TilingWorld`
/// so model steps and lifecycle transitions never need callbacks back into `TilingRun`.
struct RunOutput {
    private let sessionWriter: SessionWriter?
    private let onWorkspaceChange: @Sendable (WorkspaceSummary) -> Void
    private var lastPublishedSummary: WorkspaceSummary?
    /// True while a non-empty persisted session was loaded at startup before any managed window
    /// opened (e.g., right after login), protecting `wm-session.json` from empty overwrites.
    var preservingEmptyStartupSession = false
    /// Fail-closed stop latch set atomically alongside `RunLifecycleGate.stop()` in `TilingRun.end()`.
    private var isStopped = false

    init(sessionWriter: SessionWriter?, onWorkspaceChange: @escaping @Sendable (WorkspaceSummary) -> Void) {
        self.sessionWriter = sessionWriter
        self.onWorkspaceChange = onWorkspaceChange
    }

    /// Latches stop so late summaries and background saves stop firing; `flush` remains callable
    /// so `TilingRun.end()` can persist retained pre-tiling frames for stranded or full-screen windows.
    mutating func markStopped() {
        isStopped = true
    }

    /// Emits `summary` only when running and changed from the last published value.
    mutating func publish(_ summary: WorkspaceSummary) {
        guard !isStopped, summary != lastPublishedSummary else { return }
        lastPublishedSummary = summary
        onWorkspaceChange(summary)
    }

    var canScheduleSave: Bool {
        !isStopped && !preservingEmptyStartupSession && sessionWriter != nil
    }

    var canFlush: Bool {
        !preservingEmptyStartupSession && sessionWriter != nil
    }

    /// Queues a session save unless stopped or protecting a non-empty startup session from erasure.
    func scheduleSave(immediate: Bool = false, snapshot: WMSessionSnapshot) {
        guard canScheduleSave, let sessionWriter else { return }
        sessionWriter.schedule(snapshot, immediate: immediate)
    }

    /// Flushes synchronously even after `markStopped()` while honoring `preservingEmptyStartupSession`.
    func flush(snapshot: WMSessionSnapshot) {
        guard canFlush, let sessionWriter else { return }
        sessionWriter.flush(snapshot)
    }
}

/// Groups core tiling configuration, pure model state, tracked window store, watched process table,
/// persistence output, and scheduler so higher-layer collaborators pass one `inout` value without
/// nested hook bags or synchronous coordinator callbacks.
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
    /// Same-boot saved windows awaiting reachability after partial startup discovery.
    var deferredSession: DeferredSession?
    let processes: ProcessWatcher
    var output: RunOutput
    let scheduler: TilingScheduler
    let logger: Logger

    /// Sends `inputs` through `reduce` and applies the resulting presentation diff up to
    /// `Timing.layoutRounds` without raising windows.
    mutating func step(_ inputs: [Input], immediateSessionSave: Bool = false) {
        _ = runStep(inputs, raise: false, immediateSessionSave: immediateSessionSave)
    }

    /// Steps `inputs` and coalesces session persistence for a preceding deferred-prune transition
    /// so emptied prunes flush immediately and non-empty prunes save even when `inputs` is empty.
    mutating func step(_ inputs: [Input], deferredPrune: DeferredSession.PruneOutcome) {
        step(inputs, immediateSessionSave: deferredPrune == .emptied)
        if inputs.isEmpty, deferredPrune != .unchanged {
            scheduleSessionSave(immediate: deferredPrune == .emptied)
        }
    }

    /// Sends `inputs` through `reduce`, raising focused windows and returning ordered focus
    /// transitions so `FocusCoordinator` records them once exclusive access to `self` ends.
    mutating func stepRaising(_ inputs: [Input]) -> [StepFocusEvent] {
        runStep(inputs, raise: true, immediateSessionSave: false)
    }

    /// Re-applies the model's current visible frame or hiding corner to `ids`.
    mutating func replace(_ ids: [WindowID]) {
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
        let applied = apply(effects, raise: false, outgoingFocus: nil)
        step(applied.limits)
    }

    /// Applies one batch of model effects, scheduling delayed placement retries directly on
    /// `scheduler` and returning minimum-size limits plus any raise focus transitions as values.
    mutating func apply(_ effects: [Effect], raise: Bool, outgoingFocus: WindowID?) -> (limits: [Input], focusEvents: [StepFocusEvent]) {
        var limits: [Input] = []
        var focusEvents: [StepFocusEvent] = []
        for effect in effects {
            switch effect {
            case let .hide(window):
                placements.hide(window, state: state, display: configuration.display, processes: processes)
            case let .setFrame(window, frame):
                let result = placements.place(window, at: frame, state: state, processes: processes)
                if result.needsRetry {
                    scheduler.after(TilingScheduler.Timing.settleDelay, .retryPlacement(window))
                }
                if let limit = result.limit {
                    limits.append(.event(.minimumSize(window, limit)))
                }
            case let .raiseAndFocus(window):
                if raise, placements.focus(window, processes: processes), let targetRef = placements.windowRef(for: window) {
                    focusEvents.append(.raised(target: targetRef, outgoing: placements.windowRef(for: outgoingFocus)))
                }
            }
        }
        return (limits, focusEvents)
    }

    /// Drops every tracked window owned by `processID`, returning `.destroyed` model inputs for managed ones.
    mutating func dropWindows(of processID: pid_t, onUntrackFocus: (WindowID) -> Void) -> [Input] {
        placements.windows(of: processID).compactMap { id in
            placements.drop(id, processes: processes, onUntrackFocus: onUntrackFocus)
        }
    }

    mutating func publishSummary() {
        output.publish(state.workspaceSummary)
    }

    /// Applies effects produced outside `step(...)` (startup replay and deferred restoration),
    /// feeding any newly discovered minimum-size limits back through `step` and otherwise
    /// publishing crash rescue state and the workspace summary.
    mutating func applySnapshotEffects(_ effects: [Effect], raise: Bool) -> [StepFocusEvent] {
        let applied = apply(effects, raise: raise, outgoingFocus: nil)
        if !applied.limits.isEmpty {
            step(applied.limits)
        } else {
            placements.publishCrashRescue(display: configuration.display)
            publishSummary()
        }
        return applied.focusEvents
    }

    /// Removes deferred windows that WindowServer no longer reports alive under their saved PID.
    mutating func pruneClosedDeferredWindows() -> DeferredSession.PruneOutcome {
        guard let outcome = deferredSession?.pruneClosed(isAlive: { id, pid in
            WindowServer.ownerPID(of: id) == pid
        }) else {
            return .unchanged
        }
        return finalizeDeferredPrune(outcome)
    }

    /// Removes explicitly non-managed or failed deferred window IDs.
    mutating func dropDeferredWindows(_ ids: Set<WindowID>) -> DeferredSession.PruneOutcome {
        guard !ids.isEmpty, let outcome = deferredSession?.drop(ids) else {
            return .unchanged
        }
        return finalizeDeferredPrune(outcome)
    }

    /// Removes all deferred windows owned by a terminated process.
    mutating func dropDeferredProcess(_ processID: pid_t) -> DeferredSession.PruneOutcome {
        guard let outcome = deferredSession?.dropProcess(processID) else {
            return .unchanged
        }
        return finalizeDeferredPrune(outcome)
    }

    private mutating func finalizeDeferredPrune(_ outcome: DeferredSession.PruneOutcome) -> DeferredSession.PruneOutcome {
        if outcome == .emptied {
            deferredSession = nil
            // Once WindowServer-confirmed deferred windows are genuinely gone, stop latching the
            // empty-startup protection so disk reflects the cleared session instead of dead entries.
            output.preservingEmptyStartupSession = false
        }
        return outcome
    }

    /// Builds the snapshot persisted to `wm-session.json`, merging surviving deferred windows so
    /// restarts while windows remain unreachable never truncate the saved layout.
    mutating func makeEffectiveSessionSnapshot(retainedOriginalIDs: Set<WindowID>? = nil) -> WMSessionSnapshot? {
        _ = pruneClosedDeferredWindows()
        let liveMetadata = placements.sessionWindowMetadata(
            state: state,
            processes: processes,
            retainedOriginalIDs: retainedOriginalIDs
        )
        if let deferredSession {
            guard let merged = deferredSession.mergedSnapshotForPersistence(
                liveState: state,
                liveMetadata: liveMetadata,
                liveDisplays: configuration.display.screens,
                bootSessionID: PrivateFileStore.currentBootSessionID
            ) else {
                let pendingCount = deferredSession.pendingWindows.count
                let liveCount = state.orderedWindows.count
                logger.warning("Skipped session save because deferred session merge failed validation: pending=\(pendingCount, privacy: .public) live=\(liveCount, privacy: .public)")
                return nil
            }
            return merged
        }
        return WMSessionSnapshot.capture(
            from: state,
            windows: liveMetadata,
            bootSessionID: PrivateFileStore.currentBootSessionID
        )
    }

    mutating func scheduleSessionSave(immediate: Bool = false) {
        guard output.canScheduleSave, let snapshot = makeEffectiveSessionSnapshot() else { return }
        output.scheduleSave(immediate: immediate, snapshot: snapshot)
    }

    mutating func flushSession(retainedOriginalIDs: Set<WindowID>? = nil) {
        guard output.canFlush, let snapshot = makeEffectiveSessionSnapshot(retainedOriginalIDs: retainedOriginalIDs) else { return }
        output.flush(snapshot: snapshot)
    }

    /// Re-attempts any pending crash rescue frames now that the active display or space is reachable.
    func retryDeferredRescue() {
        guard let context = LaunchRescue.Context(configuration: configuration, queue: scheduler.queue, logger: logger) else { return }
        LaunchRescue.retryDeferred(context: context, display: configuration.display)
    }

    private mutating func runStep(_ inputs: [Input], raise: Bool, immediateSessionSave: Bool) -> [StepFocusEvent] {
        let didReceiveInputs = !inputs.isEmpty
        var inputs = inputs
        var focusEvents: [StepFocusEvent] = []
        var round = 0
        while !inputs.isEmpty, round < Timing.layoutRounds {
            round += 1
            let current = state
            var next = current
            // Track explicit focus and destroyed IDs so `effects(to:)` distinguishes real user
            // focus events from layout shifts and skips closed windows.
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
            let applied = apply(effects, raise: raise, outgoingFocus: previousPresentation.focus)
            focusEvents.append(contentsOf: applied.focusEvents)
            if raise, nextPresentation.focus == nil {
                focusEvents.append(.emptyWorkspace(outgoing: placements.windowRef(for: previousPresentation.focus)))
            }
            inputs = applied.limits
        }
        placements.publishCrashRescue(display: configuration.display)
        publishSummary()
        if didReceiveInputs {
            if !placements.isEmpty {
                output.preservingEmptyStartupSession = false
            }
            scheduleSessionSave(immediate: immediateSessionSave)
        }
        return focusEvents
    }
}
