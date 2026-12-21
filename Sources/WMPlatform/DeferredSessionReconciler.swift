// Deferred startup session construction and late-arrival reconciliation for `WindowReconciler`.
//
// Keeps `WindowReconciler.swift` focused on Accessibility inventory scanning while isolating
// `DeferredSession` construction, strategy-driven restoration, and fail-safe fallback handling.

import Foundation
import WMCore

/// Builds and reconciles `DeferredSession` state against live `TilingWorld` batches.
enum DeferredSessionReconciler {
    /// Captures same-boot snapshot windows confirmed alive by WindowServer yet absent from initial
    /// Accessibility discovery, excluding confirmed non-managed windows and forced-float apps.
    static func makeDeferredSession(
        session: WMSessionSnapshot,
        discovery: WindowReconciler.InitialDiscovery,
        result: SessionReplayResult,
        rules: AppRuleTable
    ) -> DeferredSession? {
        guard result.isSameBoot else { return nil }
        let discoveredIDs = Set(discovery.windows.map(\.window.id))
        let matchedSavedIDs = Set(result.matchedWindows.values.map(\.id))
        var pendingWindows: [WindowID: Int32] = [:]
        for saved in session.windows {
            guard !discoveredIDs.contains(saved.id),
                  !matchedSavedIDs.contains(saved.id),
                  !discovery.confirmedNonManagedIDs.contains(saved.id),
                  !discovery.forcedFloatProcessIDs.contains(saved.processID),
                  saved.bundleIdentifier.flatMap({ rules.action(forBundleID: $0) }) != .float,
                  WindowServer.ownerPID(of: saved.id) == saved.processID
            else { continue }
            pendingWindows[saved.id] = saved.processID
        }
        return DeferredSession(snapshot: session, isSameBoot: true, pendingWindows: pendingWindows)
    }

    static func hasAppearingPending(in batch: WindowReconciler.ReconcileBatch, deferred: DeferredSession) -> Bool {
        batch.found.contains { deferred.contains($0.window.id, processID: $0.processID) }
            || batch.foundFullScreen.contains { deferred.contains($0.window.id, processID: $0.processID) }
    }

    /// Outcome of attempting to apply a reconcile batch containing appearing deferred windows.
    enum BatchOutcome: Equatable {
        case applied
        case fellThrough(DeferredSession.PruneOutcome)
    }

    /// Restores newly reachable deferred windows through `DeferredSession`.
    /// On `.none`, drops failing pending IDs, tracks any `batch.foundFullScreen` windows, and
    /// appends their creation/full-screen inputs into `batch.inputs` so `WindowReconciler` falls
    /// through without stranding live full-screen windows or truncating `wm-session.json`.
    static func tryApplyDeferredBatch(
        _ batch: inout WindowReconciler.ReconcileBatch,
        in world: inout TilingWorld
    ) -> BatchOutcome {
        guard var deferred = world.deferredSession else { return .fellThrough(.unchanged) }
        let display = world.configuration.display
        let previousState = world.state
        let transitions = collectTransitions(from: batch.inputs)
        let appearingEntries = buildAppearingEntries(from: batch, processes: world.processes)
        let appearingLive = appearingEntries.map { WindowReconciler.sessionLiveWindow(for: $0, in: world) }
        let allLive = buildDeferredAllLive(
            appearingLive: appearingLive,
            batch: batch,
            transitions: transitions,
            world: world
        )

        var nextState = world.state
        let outcome = deferred.restore(
            appearing: appearingLive,
            allLive: allLive,
            into: &nextState,
            environment: DeferredSession.ReplayEnvironment(
                displays: display.screens,
                gaps: world.configuration.gaps,
                currentBootSessionID: PrivateFileStore.currentBootSessionID
            ),
            preMergeInputs: batch.inputs,
            exitedFullScreen: batch.exitedFullScreen
        )
        guard outcome.strategy != .none else {
            return .fellThrough(handleRestoreFallback(
                appearingEntries: appearingEntries,
                appearingLive: appearingLive,
                deferred: deferred,
                batch: &batch,
                in: &world
            ))
        }

        for entry in appearingEntries {
            let savedOriginal = outcome.matchedRecords[entry.window.id]?.originalFrame
            WindowReconciler.trackDiscoveredWindow(entry, savedOriginal: savedOriginal, in: &world)
        }
        if outcome.strategy == .merged {
            appendMergedCreations(batch: batch, outcome: outcome, into: &nextState, world: world)
        }

        world.state = nextState
        // Update deferred state and the empty-startup latch before applying effects so any
        // `step(applied.limits)` save sees the post-restore state and is not overwritten.
        world.deferredSession = outcome.isComplete ? nil : deferred
        if !world.placements.isEmpty || outcome.isComplete {
            world.output.preservingEmptyStartupSession = false
        }
        let effects = Presentation(of: previousState).effects(to: Presentation(of: nextState), invalidated: transitions.destroyed)
        _ = world.applySnapshotEffects(effects, raise: false)
        world.scheduleSessionSave(immediate: outcome.isComplete)
        return .applied
    }

    private static func collectTransitions(from inputs: [Input]) -> (destroyed: Set<WindowID>, enteredFullScreen: Set<WindowID>) {
        var destroyedIDs: Set<WindowID> = []
        var enteredFullScreenIDs: Set<WindowID> = []
        for input in inputs {
            switch input {
            case let .event(.destroyed(id)): destroyedIDs.insert(id)
            case let .event(.enteredFullScreen(id)): enteredFullScreenIDs.insert(id)
            default: break
            }
        }
        return (destroyed: destroyedIDs, enteredFullScreen: enteredFullScreenIDs)
    }

    private static func buildAppearingEntries(
        from batch: WindowReconciler.ReconcileBatch,
        processes: ProcessWatcher
    ) -> [WindowReconciler.DiscoveredWindow] {
        let sortedFound = batch.found.sorted { ($0.frame.x, $0.frame.y, $0.window.id) < ($1.frame.x, $1.frame.y, $1.window.id) }
        let sortedFullScreen = batch.foundFullScreen.sorted { $0.window.id < $1.window.id }
        return sortedFound.map { entry in
            WindowReconciler.DiscoveredWindow(
                window: entry.window,
                processID: entry.processID,
                bundleIdentifier: processes.bundleIdentifier(for: entry.processID),
                kind: .tileable(entry.frame)
            )
        } + sortedFullScreen.map { entry in
            WindowReconciler.DiscoveredWindow(
                window: entry.window,
                processID: entry.processID,
                bundleIdentifier: processes.bundleIdentifier(for: entry.processID),
                kind: .fullScreen(entry.frame)
            )
        }
    }

    private static func handleRestoreFallback(
        appearingEntries: [WindowReconciler.DiscoveredWindow],
        appearingLive: [SessionLiveWindow],
        deferred: DeferredSession,
        batch: inout WindowReconciler.ReconcileBatch,
        in world: inout TilingWorld
    ) -> DeferredSession.PruneOutcome {
        let display = world.configuration.display
        // Track any full-screen windows discovered in this batch before dropping failing
        // deferred IDs so `WindowReconciler` keeps them managed instead of wiping the session.
        let placementState = batch.inputs.reduce(world.state) { reduce($0, $1).state }
        for entry in appearingEntries where entry.isFullScreen {
            let id = entry.window.id
            WindowReconciler.trackDiscoveredWindow(entry, savedOriginal: nil, in: &world)
            if placementState.location(of: id) == nil, !placementState.isFullScreen(id) {
                let targetDisplay = entry.frame.flatMap { WindowReconciler.visibleDisplay(for: $0, on: display) }
                batch.inputs.append(WindowReconciler.creationInput(for: id, processID: entry.processID, display: targetDisplay, in: placementState, world: world))
                batch.inputs.append(.event(.enteredFullScreen(id)))
            }
        }
        let failedPendingIDs = Set(
            appearingLive
                .filter { deferred.contains($0.id, processID: $0.processID) }
                .map(\.id)
        )
        let pruneOutcome = world.dropDeferredWindows(failedPendingIDs)
        world.logger.warning("Dropped deferred windows after restore returned none: count=\(failedPendingIDs.count, privacy: .public)")
        return pruneOutcome
    }

    private static func appendMergedCreations(
        batch: WindowReconciler.ReconcileBatch,
        outcome: DeferredSession.RestoreOutcome,
        into nextState: inout WMState,
        world: TilingWorld
    ) {
        let placementState = nextState
        for entry in batch.unfloated {
            let input = WindowReconciler.creationInput(for: entry.id, processID: entry.processID, display: entry.display, in: placementState, world: world)
            nextState = reduce(nextState, input).state
        }
        for entry in outcome.unmatchedAppearing {
            let input = WindowReconciler.creationInput(for: entry.id, processID: entry.processID, display: entry.display, in: placementState, world: world)
            nextState = reduce(nextState, input).state
        }
    }

    private static func buildDeferredAllLive(
        appearingLive: [SessionLiveWindow],
        batch: WindowReconciler.ReconcileBatch,
        transitions: (destroyed: Set<WindowID>, enteredFullScreen: Set<WindowID>),
        world: TilingWorld
    ) -> [SessionLiveWindow] {
        var seen: Set<WindowID> = []
        var result: [SessionLiveWindow] = []
        let rules = world.configuration.rules
        for existing in world.placements.liveSessionWindows(state: world.state, processes: world.processes, rules: rules) {
            guard !transitions.destroyed.contains(existing.id), seen.insert(existing.id).inserted else { continue }
            let isFullScreen: Bool = if transitions.enteredFullScreen.contains(existing.id) {
                true
            } else if batch.exitedFullScreen.contains(existing.id) {
                false
            } else {
                existing.isFullScreen
            }
            result.append(SessionLiveWindow(
                id: existing.id,
                processID: existing.processID,
                bundleIdentifier: existing.bundleIdentifier,
                display: existing.display,
                ruleWorkspace: existing.ruleWorkspace,
                isFullScreen: isFullScreen
            ))
        }
        for entry in batch.unfloated where seen.insert(entry.id).inserted {
            result.append(SessionLiveWindow(
                id: entry.id,
                processID: entry.processID,
                bundleIdentifier: world.processes.bundleIdentifier(for: entry.processID),
                display: entry.display,
                ruleWorkspace: world.processes.appRule(for: entry.processID, rules: rules)?.workspaceCoord,
                isFullScreen: false
            ))
        }
        for entry in appearingLive where seen.insert(entry.id).inserted {
            result.append(entry)
        }
        return result
    }
}
