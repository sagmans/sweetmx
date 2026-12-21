// Pure deferred session preservation for same-boot windows that WindowServer confirms alive at
// startup while Accessibility cannot yet reach them (another Space, native full screen, hidden app,
// or momentary stall). Keeps `wm-session.json` intact across restarts and merges late arrivals
// back into their saved workspace trees, weights, zoom views, and full-screen slots through
// `WMState.replaying` and `WMState.mergeDisjointState`.

/// Tracks same-boot snapshot windows awaiting reachability after partial startup discovery.
///
/// Pure and Foundation-only so `wm-sim` scenarios and `--fuzz-session` prove restoration,
/// repeated-restart persistence merging, and user-edit preservation against `StateCheck`.
public struct DeferredSession: Equatable, Sendable {
    /// Display topology, gap configuration, and boot identifier used when restoring deferred state.
    public struct ReplayEnvironment: Equatable, Sendable {
        public let displays: [DisplayScreen]
        public let gaps: Gaps
        public let currentBootSessionID: String?

        public init(displays: [DisplayScreen], gaps: Gaps, currentBootSessionID: String?) {
            self.displays = displays
            self.gaps = gaps
            self.currentBootSessionID = currentBootSessionID
        }
    }

    /// Reports the transition outcome of pruning pending deferred windows.
    public enum PruneOutcome: Equatable, Sendable {
        case unchanged
        case pruned
        case emptied

        /// Combines two sequential prune outcomes, preserving `.emptied` over `.pruned` over `.unchanged`.
        public func merging(_ other: PruneOutcome) -> PruneOutcome {
            switch (self, other) {
            case (.emptied, _), (_, .emptied): .emptied
            case (.pruned, _), (_, .pruned): .pruned
            case (.unchanged, .unchanged): .unchanged
            }
        }
    }

    /// Records which restoration path ran so callers apply pre-merge inputs and unmatched
    /// windows based on actual execution rather than `hasUserEdits`.
    public enum RestoreStrategy: Equatable, Sendable {
        case none
        case fullReplay
        case merged
    }

    /// Outcome of attempting to restore newly reachable windows into the active `WMState`.
    public struct RestoreOutcome: Equatable, Sendable {
        public let strategy: RestoreStrategy
        /// Saved snapshot metadata matched to newly restored pending windows (for pre-tiling frames).
        public let matchedRecords: [WindowID: WMSessionSnapshot.WindowRecord]
        /// Appearing live windows that did not belong to `pendingWindows` and still need normal creation.
        public let unmatchedAppearing: [SessionLiveWindow]
        /// True when no pending windows remain after this pass.
        public let isComplete: Bool

        public var didRestore: Bool {
            strategy != .none
        }

        public init(
            strategy: RestoreStrategy,
            matchedRecords: [WindowID: WMSessionSnapshot.WindowRecord],
            unmatchedAppearing: [SessionLiveWindow],
            isComplete: Bool
        ) {
            self.strategy = strategy
            self.matchedRecords = matchedRecords
            self.unmatchedAppearing = unmatchedAppearing
            self.isComplete = isComplete
        }
    }

    /// Original validated snapshot captured before partial startup discovery.
    public let snapshot: WMSessionSnapshot
    /// Same-boot saved `(WindowID, processID)` pairs confirmed alive by WindowServer yet unreachable.
    public private(set) var pendingWindows: [WindowID: Int32]
    /// Latched on explicit layout-mutating commands or cross-display drags so late arrivals merge
    /// around the user's edits instead of reverting them via full replay.
    public private(set) var hasUserEdits: Bool = false

    public var isEmpty: Bool {
        pendingWindows.isEmpty
    }

    /// Creates a deferred session only for a valid same-boot snapshot with at least one matching
    /// `(windowID, processID)` entry still awaiting discovery.
    public init?(
        snapshot: WMSessionSnapshot,
        isSameBoot: Bool,
        pendingWindows: [WindowID: Int32]
    ) {
        guard isSameBoot, snapshot.isValid else { return nil }
        let savedPIDs = Dictionary(uniqueKeysWithValues: snapshot.windows.map { ($0.id, $0.processID) })
        let filtered = pendingWindows.filter { savedPIDs[$0.key] == $0.value }
        guard !filtered.isEmpty else { return nil }
        self.snapshot = snapshot
        self.pendingWindows = filtered
    }

    /// Latches edit preservation so subsequent restorations merge rather than replay from scratch.
    public mutating func markUserEdited() {
        hasUserEdits = true
    }

    /// True when `(id, processID)` matches an exact pending same-boot entry.
    public func contains(_ id: WindowID, processID: Int32) -> Bool {
        pendingWindows[id] == processID
    }

    /// Removes pending entries that are no longer alive, reporting the prune transition outcome.
    @discardableResult
    public mutating func pruneClosed(isAlive: (WindowID, Int32) -> Bool) -> PruneOutcome {
        let before = pendingWindows.count
        pendingWindows = pendingWindows.filter { isAlive($0.key, $0.value) }
        return pruneOutcome(previousCount: before)
    }

    /// Removes explicitly non-managed window IDs (minimized, floating, or rule-floated),
    /// reporting the prune transition outcome.
    @discardableResult
    public mutating func drop(_ ids: Set<WindowID>) -> PruneOutcome {
        let before = pendingWindows.count
        for id in ids {
            pendingWindows.removeValue(forKey: id)
        }
        return pruneOutcome(previousCount: before)
    }

    /// Removes all pending windows owned by a terminated process, reporting the prune transition outcome.
    @discardableResult
    public mutating func dropProcess(_ processID: Int32) -> PruneOutcome {
        let before = pendingWindows.count
        pendingWindows = pendingWindows.filter { $0.value != processID }
        return pruneOutcome(previousCount: before)
    }

    /// Restores any pending windows present in `appearing` back into `state`.
    ///
    /// Uses lossless full replay while `hasUserEdits` is false and every already-live unmatched
    /// window stays on its workspace; otherwise applies `preMergeInputs`, reconstructs only
    /// `appearingPending` via `WMState.replaying`, and merges the disjoint subtrees into `state`.
    public mutating func restore(
        appearing: [SessionLiveWindow],
        allLive: [SessionLiveWindow],
        into state: inout WMState,
        environment: ReplayEnvironment,
        preMergeInputs: [Input] = [],
        exitedFullScreen: Set<WindowID> = []
    ) -> RestoreOutcome {
        guard SessionWindowMatcher.isSameBootSession(
            snapshotBootID: snapshot.bootSessionID,
            currentBootID: environment.currentBootSessionID
        ) else {
            return noRestore(unmatched: appearing)
        }
        let appearingPending = appearing.filter { pendingWindows[$0.id] == $0.processID }
        let unmatchedAppearing = appearing.filter { pendingWindows[$0.id] != $0.processID }
        guard !appearingPending.isEmpty else {
            return noRestore(unmatched: appearing)
        }

        if !hasUserEdits,
           let replayed = replayPreservingView(
               allLive: allLive,
               previousState: state,
               environment: environment,
               exitedFullScreen: exitedFullScreen,
               appearingIDs: Set(appearing.map(\.id))
           )
        {
            state = replayed.state
            removePending(appearingPending)
            let matched = appearingPending.reduce(into: [WindowID: WMSessionSnapshot.WindowRecord]()) { result, entry in
                if let record = replayed.matchedWindows[entry.id] {
                    result[entry.id] = record
                }
            }
            return RestoreOutcome(
                strategy: .fullReplay,
                matchedRecords: matched,
                unmatchedAppearing: [],
                isComplete: pendingWindows.isEmpty
            )
        }

        var merged = preMergeInputs.reduce(state) { reduce($0, $1).state }
        guard let incoming = mergeReplayed(appearingPending, into: &merged, environment: environment) else {
            return noRestore(unmatched: appearing)
        }
        state = merged
        removePending(appearingPending)
        return RestoreOutcome(
            strategy: .merged,
            matchedRecords: incoming.matchedWindows,
            unmatchedAppearing: unmatchedAppearing,
            isComplete: pendingWindows.isEmpty
        )
    }

    /// Combines `liveState` with surviving `pendingWindows` for disk persistence so repeated
    /// restarts while windows remain unreachable never truncate `wm-session.json`.
    /// Returns `nil` when merging fails validation so callers skip saving rather than resurrecting
    /// a stale startup snapshot with closed windows.
    public func mergedSnapshotForPersistence(
        liveState: WMState,
        liveMetadata: [SessionWindowMetadata],
        liveDisplays: [DisplayScreen],
        bootSessionID: String?
    ) -> WMSessionSnapshot? {
        func captureLiveOnly() -> WMSessionSnapshot {
            WMSessionSnapshot.capture(from: liveState, windows: liveMetadata, bootSessionID: bootSessionID)
        }
        guard !pendingWindows.isEmpty, SessionWindowMatcher.isSameBootSession(
            snapshotBootID: snapshot.bootSessionID,
            currentBootID: bootSessionID
        ) else {
            return captureLiveOnly()
        }

        let liveIDs = Set(liveState.orderedWindows)
        let pendingRecords = snapshot.windows
            .filter { pendingWindows[$0.id] == $0.processID && !liveIDs.contains($0.id) }
            .sorted { $0.windowID < $1.windowID }
        guard !pendingRecords.isEmpty else { return captureLiveOnly() }

        let pendingLive = buildPendingLiveWindows(from: pendingRecords)
        let pendingMetadata = pendingRecords.map { record in
            SessionWindowMetadata(
                windowID: record.id,
                processID: record.processID,
                bundleIdentifier: record.bundleIdentifier,
                originalFrame: record.originalFrame
            )
        }

        let environment = ReplayEnvironment(
            displays: liveDisplays,
            gaps: liveState.gaps,
            currentBootSessionID: bootSessionID
        )
        let savedIDs = Set(snapshot.windows.map(\.id))
        if !hasUserEdits,
           liveState.orderedWindows.allSatisfy({ savedIDs.contains($0) }),
           let liveSpecs = buildLiveSessionSpecs(from: liveState, metadata: liveMetadata),
           let replayed = replayPreservingView(
               allLive: liveSpecs + pendingLive,
               previousState: liveState,
               environment: environment,
               exitedFullScreen: [],
               appearingIDs: []
           )
        {
            let captured = WMSessionSnapshot.capture(
                from: replayed.state,
                windows: liveMetadata + pendingMetadata,
                bootSessionID: bootSessionID
            )
            if captured.isValid {
                return captured
            }
        }

        var merged = liveState
        guard mergeReplayed(pendingLive, into: &merged, environment: environment) != nil else {
            return nil
        }
        let captured = WMSessionSnapshot.capture(
            from: merged,
            windows: liveMetadata + pendingMetadata,
            bootSessionID: bootSessionID
        )
        return captured.isValid ? captured : nil
    }

    // MARK: - Private Helpers

    private func pruneOutcome(previousCount: Int) -> PruneOutcome {
        if pendingWindows.isEmpty, previousCount > 0 {
            return .emptied
        }
        return pendingWindows.count != previousCount ? .pruned : .unchanged
    }

    private func mergeReplayed(
        _ pendingLive: [SessionLiveWindow],
        into target: inout WMState,
        environment: ReplayEnvironment
    ) -> SessionReplayResult? {
        guard let replayed = WMState.replaying(
                  snapshot,
                  displays: environment.displays,
                  gaps: environment.gaps,
                  currentBootSessionID: environment.currentBootSessionID,
                  liveWindows: pendingLive
              ),
              target.mergeDisjointState(replayed.state),
              target.violations().isEmpty
        else { return nil }
        return replayed
    }

    private func noRestore(unmatched: [SessionLiveWindow]) -> RestoreOutcome {
        RestoreOutcome(
            strategy: .none,
            matchedRecords: [:],
            unmatchedAppearing: unmatched,
            isComplete: pendingWindows.isEmpty
        )
    }

    private mutating func removePending(_ windows: [SessionLiveWindow]) {
        for window in windows {
            pendingWindows.removeValue(forKey: window.id)
        }
    }

    /// Replays `snapshot` against `allLive` while preserving `previousState`'s active workspace,
    /// focused display, and focused window (inside the active zoomed view) whenever no unmatched
    /// live window changes workspace.
    private func replayPreservingView(
        allLive: [SessionLiveWindow],
        previousState: WMState,
        environment: ReplayEnvironment,
        exitedFullScreen: Set<WindowID>,
        appearingIDs: Set<WindowID>
    ) -> SessionReplayResult? {
        guard let replayed = WMState.replaying(
            snapshot,
            displays: environment.displays,
            gaps: environment.gaps,
            currentBootSessionID: environment.currentBootSessionID,
            liveWindows: allLive
        ) else { return nil }
        var nextState = replayed.state

        guard preservesUnmatchedPlacement(
            allLive: allLive,
            previousState: previousState,
            replayed: replayed,
            appearingIDs: appearingIDs
        ) else { return nil }

        restoreViewAndFocus(into: &nextState, from: previousState, exitedFullScreen: exitedFullScreen)

        guard nextState.violations().isEmpty else { return nil }
        return SessionReplayResult(
            state: nextState,
            matchedWindows: replayed.matchedWindows,
            isSameBoot: replayed.isSameBoot
        )
    }

    /// Rejects full replay when Pass 2 fallback steals a still-pending saved slot, when a newly
    /// appearing or unfloated window went unmatched, or when any already-live window shifted workspace.
    private func preservesUnmatchedPlacement(
        allLive: [SessionLiveWindow],
        previousState: WMState,
        replayed: SessionReplayResult,
        appearingIDs: Set<WindowID>
    ) -> Bool {
        let allLiveIDs = Set(allLive.map(\.id))
        let previousIDs = Set(previousState.orderedWindows)
        let appearingPendingIDs = Set(allLive.filter { pendingWindows[$0.id] == $0.processID }.map(\.id))
        let stillPendingSavedIDs = Set(pendingWindows.keys).subtracting(appearingPendingIDs)
        for id in allLiveIDs {
            if let matched = replayed.matchedWindows[id], stillPendingSavedIDs.contains(matched.id) {
                return false
            }
            if !previousIDs.contains(id), replayed.matchedWindows[id] == nil {
                return false
            }
        }
        for id in previousIDs where !appearingIDs.contains(id) && allLiveIDs.contains(id) {
            let previousCoord = previousState.location(of: id)?.coord ?? previousState.fullScreenWorkspace(of: id)
            let nextCoord = replayed.state.location(of: id)?.coord ?? replayed.state.fullScreenWorkspace(of: id)
            if previousCoord != nextCoord {
                return false
            }
        }
        return true
    }

    /// Restores the user's active workspace, focused display (preserving intentionally empty
    /// secondary displays on occupied cells), and in-view focused windows across connected displays.
    private func restoreViewAndFocus(
        into nextState: inout WMState,
        from previousState: WMState,
        exitedFullScreen: Set<WindowID>
    ) {
        if let exitedID = exitedFullScreen.sorted().first(where: { nextState.location(of: $0) != nil }) {
            nextState = reduce(nextState, .event(.focused(exitedID))).state
            return
        }
        let previousCoord = previousState.currentCoord
        if previousCoord != nextState.currentCoord {
            nextState = reduce(nextState, .command(.gotoWorkspace(previousCoord))).state
        }
        let previousFocusedDisplay = previousState.focusedDisplay
        if nextState.topology.contains(previousFocusedDisplay) {
            let targetOccupied = nextState.grid.workspace(at: previousCoord, on: previousFocusedDisplay).root != nil
            let wasEmpty = !previousState.grid.cell(at: previousCoord).isEmpty
                && previousState.grid.workspace(at: previousCoord, on: previousFocusedDisplay).root == nil
            if targetOccupied || wasEmpty || nextState.grid.cell(at: previousCoord).isEmpty {
                nextState.topology.focus(previousFocusedDisplay)
            } else {
                nextState.focusOccupiedDisplayIfNeeded()
            }
        }
        for display in nextState.orderedDisplays {
            guard let previousFocusWindow = previousState.grid.workspace(at: previousCoord, on: display.id).focusedWindow else { continue }
            nextState.grid.edit(previousCoord, on: display.id, keepEmptyCell: true) { workspace in
                guard let tree = workspace.root,
                      let viewRoot = workspace.viewRoot,
                      let viewPath = tree.path(to: viewRoot),
                      let leafPath = tree.path(toWindow: previousFocusWindow),
                      leafPath.starts(with: viewPath),
                      let leaf = tree.node(at: leafPath)
                else { return }
                workspace.focus = leaf.id
            }
        }
    }

    /// Maps live state windows to `SessionLiveWindow` specs, returning `nil` if any window lacks
    /// tracked metadata so callers fall back to merging rather than fabricating a PID.
    private func buildLiveSessionSpecs(
        from liveState: WMState,
        metadata: [SessionWindowMetadata]
    ) -> [SessionLiveWindow]? {
        let metaByID = Dictionary(metadata.map { ($0.windowID, $0) }, uniquingKeysWith: { first, _ in first })
        var specs: [SessionLiveWindow] = []
        specs.reserveCapacity(liveState.orderedWindows.count)
        for id in liveState.orderedWindows {
            guard let meta = metaByID[id] else { return nil }
            specs.append(SessionLiveWindow(
                id: id,
                processID: meta.processID,
                bundleIdentifier: meta.bundleIdentifier,
                display: liveState.displayID(of: id) ?? liveState.fullScreenDisplay(of: id),
                ruleWorkspace: liveState.location(of: id)?.coord ?? liveState.fullScreenWorkspace(of: id),
                isFullScreen: liveState.isFullScreen(id)
            ))
        }
        return specs
    }

    private func buildPendingLiveWindows(from pendingRecords: [WMSessionSnapshot.WindowRecord]) -> [SessionLiveWindow] {
        var displayByWindow: [WindowID: DisplayID] = [:]
        var fullScreenIDs: Set<WindowID> = []
        for cell in snapshot.workspaces {
            for display in cell.displays {
                let displayID = DisplayID(display.displayID)
                collectWindowDisplays(display.root, displayID: displayID, into: &displayByWindow)
            }
        }
        for slot in snapshot.fullScreenSlots {
            let id = WindowID(slot.windowID)
            displayByWindow[id] = DisplayID(slot.displayID)
            fullScreenIDs.insert(id)
        }
        return pendingRecords.map { record in
            SessionLiveWindow(
                id: record.id,
                processID: record.processID,
                bundleIdentifier: record.bundleIdentifier,
                display: displayByWindow[record.id],
                ruleWorkspace: nil,
                isFullScreen: fullScreenIDs.contains(record.id)
            )
        }
    }

    private func collectWindowDisplays(
        _ node: WMSessionSnapshot.NodeRecord,
        displayID: DisplayID,
        into map: inout [WindowID: DisplayID]
    ) {
        switch node.content {
        case let .window(rawID):
            map[WindowID(rawID)] = displayID
        case let .split(_, children):
            for child in children {
                collectWindowDisplays(child.node, displayID: displayID, into: &map)
            }
        }
    }
}
