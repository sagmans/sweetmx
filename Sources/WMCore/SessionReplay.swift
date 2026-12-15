// Pure session replay: reconstructs a valid `WMState` from a validated `WMSessionSnapshot` and
// the currently live macOS windows without touching Accessibility or performing disk I/O.
//
// Replay restores trees onto the saved display topology and delegates all live display transitions
// (unplug consolidation, Main Display migration/swaps, and evacuated display restoration) to
// `WMState.updateDisplays(_:)` so offline restart replay and live monitor events share one model.

public extension WMState {
    /// Reconstructs a valid `WMState` by matching `snapshot` against `liveWindows`, pruning missing
    /// leaves, reconciling display topology and native full-screen transitions, and placing any
    /// unmatched live windows with the same rules as runtime discovery.
    ///
    /// Returns `nil` (fail closed) if `snapshot` is invalid, `displays` is empty/invalid, or the
    /// reconstructed state fails `WMState.violations()`.
    static func replaying(
        _ snapshot: WMSessionSnapshot,
        displays: [DisplayScreen],
        gaps: Gaps = .none,
        currentBootSessionID: String?,
        liveWindows: [SessionLiveWindow]
    ) -> SessionReplayResult? {
        guard snapshot.isValid,
              var state = WMState(displays: displays, gaps: gaps)
        else { return nil }

        let dedupedLive = deduplicatedLiveWindows(liveWindows)
        let liveByID = Dictionary(uniqueKeysWithValues: dedupedLive.map { ($0.id, $0) })
        let isSameBoot = isSameBootSession(snapshotBootID: snapshot.bootSessionID, currentBootID: currentBootSessionID)
        let matching = matchWindows(
            snapshot: snapshot,
            liveWindows: dedupedLive,
            liveByID: liveByID,
            isSameBoot: isSameBoot
        )

        var rebuilder = SessionRebuilder(
            snapshot: snapshot,
            matching: matching,
            liveWindows: dedupedLive,
            liveByID: liveByID,
            liveDisplays: state.primaryFirstDisplays
        )
        rebuilder.rebuild(into: &state)

        guard state.violations().isEmpty else { return nil }

        return SessionReplayResult(
            state: state,
            matchedWindows: matching.recordByLiveID,
            isSameBoot: isSameBoot
        )
    }
}

private func isSameBootSession(snapshotBootID: String?, currentBootID: String?) -> Bool {
    guard let snapshotBootID, let currentBootID,
          SessionValidation.isValidBootSessionID(snapshotBootID),
          SessionValidation.isValidBootSessionID(currentBootID)
    else { return false }
    return snapshotBootID == currentBootID
}

/// Drops invalid or duplicate `WindowID`s while preserving caller discovery order.
private func deduplicatedLiveWindows(_ liveWindows: [SessionLiveWindow]) -> [SessionLiveWindow] {
    var seen: Set<WindowID> = []
    var result: [SessionLiveWindow] = []
    result.reserveCapacity(liveWindows.count)
    for window in liveWindows {
        guard window.id.rawValue > 0, window.processID > 0, seen.insert(window.id).inserted else { continue }
        result.append(window)
    }
    return result
}

/// Bijection established between saved snapshot windows and currently live windows.
private struct WindowMatching {
    /// Saved `WindowID` -> matched live window.
    var liveBySavedID: [WindowID: SessionLiveWindow] = [:]
    /// Matched live `WindowID` -> saved `WindowRecord`.
    var recordByLiveID: [WindowID: WMSessionSnapshot.WindowRecord] = [:]
}

/// Matches saved windows to live windows in two deterministic passes:
/// 1. Same-boot exact `(windowID, processID)` (plus case-insensitive bundle guard when both present).
/// 2. Non-PII `(bundleIdentifier, ordinal)` fallback for cross-reboot or unambiguously restarted
///    apps, using `liveWindows` discovery order as the live ordinal.
private func matchWindows(
    snapshot: WMSessionSnapshot,
    liveWindows: [SessionLiveWindow],
    liveByID: [WindowID: SessionLiveWindow],
    isSameBoot: Bool
) -> WindowMatching {
    var matching = WindowMatching()

    // Pass 1: exact same-boot `(windowID, processID)` match.
    if isSameBoot {
        for saved in snapshot.windows.sorted(by: { $0.windowID < $1.windowID }) {
            guard let live = liveByID[saved.id],
                  live.processID == saved.processID,
                  bundlesCompatible(saved.bundleIdentifier, live.bundleIdentifier)
            else { continue }
            matching.liveBySavedID[saved.id] = live
            matching.recordByLiveID[live.id] = saved
        }
    }

    // Pass 2: non-PII `(bundleIdentifier, ordinal)` fallback.
    var savedByBundle: [String: [WMSessionSnapshot.WindowRecord]] = [:]
    var allSavedPIDsByBundle: [String: Set<Int32>] = [:]
    for saved in snapshot.windows {
        guard let bundle = saved.bundleIdentifier else { continue }
        let key = bundle.asciiLowercased
        allSavedPIDsByBundle[key, default: []].insert(saved.processID)
        if matching.liveBySavedID[saved.id] == nil {
            savedByBundle[key, default: []].append(saved)
        }
    }

    var liveByBundle: [String: [SessionLiveWindow]] = [:]
    var allLivePIDsByBundle: [String: Set<Int32>] = [:]
    for live in liveWindows {
        guard let bundle = live.bundleIdentifier, SessionValidation.isValidBundleIdentifier(bundle) else { continue }
        let key = bundle.asciiLowercased
        allLivePIDsByBundle[key, default: []].insert(live.processID)
        if matching.recordByLiveID[live.id] == nil {
            liveByBundle[key, default: []].append(live)
        }
    }

    for bundleKey in savedByBundle.keys.sorted() {
        guard let unmatchedSaved = savedByBundle[bundleKey],
              let unmatchedLive = liveByBundle[bundleKey]
        else { continue }

        let eligibleSaved: [WMSessionSnapshot.WindowRecord]
        let eligibleLive: [SessionLiveWindow]
        if isSameBoot {
            // On the same boot, only match windows belonging to an app process that exited and
            // relaunched under a new PID; never let a newly opened window in an existing process
            // steal a closed sibling's saved slot.
            let livePIDs = allLivePIDsByBundle[bundleKey] ?? []
            let savedPIDs = allSavedPIDsByBundle[bundleKey] ?? []
            eligibleSaved = unmatchedSaved.filter { !livePIDs.contains($0.processID) }
            eligibleLive = unmatchedLive.filter { !savedPIDs.contains($0.processID) }
        } else {
            eligibleSaved = unmatchedSaved
            eligibleLive = unmatchedLive
        }

        let orderedSaved = eligibleSaved.sorted { ($0.ordinal, $0.windowID) < ($1.ordinal, $1.windowID) }
        for (saved, live) in zip(orderedSaved, eligibleLive) {
            matching.liveBySavedID[saved.id] = live
            matching.recordByLiveID[live.id] = saved
        }
    }

    return matching
}

private func bundlesCompatible(_ lhs: String?, _ rhs: String?) -> Bool {
    guard let lhs, let rhs else { return true }
    return lhs.asciiLowercased == rhs.asciiLowercased
}

private extension SessionLiveWindow {
    var appIdentity: AppIdentity {
        AppIdentity(bundleIdentifier: bundleIdentifier, processID: processID)
    }
}

/// Reconstructs `WMState` trees on the saved topology, reconciles full-screen transitions, and
/// transitions onto `liveDisplays` through `WMState.updateDisplays(_:)`, re-indexing `NodeID`s
/// densely from 0 to prevent collisions.
private struct SessionRebuilder {
    private let snapshot: WMSessionSnapshot
    private let matching: WindowMatching
    private let liveWindows: [SessionLiveWindow]
    private let liveByID: [WindowID: SessionLiveWindow]
    private let liveDisplays: [DisplayScreen]

    /// Maps surviving saved node IDs to their newly minted `NodeID`s.
    private var oldToNewNodeID: [UInt64: NodeID] = [:]
    /// Maps collapsed multi-child split IDs to the new `NodeID` of their hoisted sole child.
    private var hoistedNodeID: [UInt64: NodeID] = [:]

    init(
        snapshot: WMSessionSnapshot,
        matching: WindowMatching,
        liveWindows: [SessionLiveWindow],
        liveByID: [WindowID: SessionLiveWindow],
        liveDisplays: [DisplayScreen]
    ) {
        self.snapshot = snapshot
        self.matching = matching
        self.liveWindows = liveWindows
        self.liveByID = liveByID
        self.liveDisplays = liveDisplays
    }

    mutating func rebuild(into state: inout WMState) {
        let savedScreens = buildSavedTopologyScreens()
        let savedPrimary = savedScreens[0].id
        let savedFocusedDisplay = DisplayID(snapshot.focusedDisplay)
        let savedFocusedHadWindows = snapshot.workspaces
            .first(where: { $0.coord == snapshot.currentCoord })?
            .displays.contains(where: { $0.displayID == snapshot.focusedDisplay }) ?? false

        if let savedTopology = DisplayTopology(screens: savedScreens) {
            state.topology = savedTopology
        }
        state.currentCoord = snapshot.currentCoord
        state.grid = Grid(cells: [snapshot.currentCoord: WorkspaceCell()])
        state.evacuatedDisplays = [:]
        state.promotedSecondary = []
        state.fullScreenSlots = [:]
        state.minimumSizes = [:]
        state.nodeIDs = NodeIDSource(next: 0)

        if state.topology.contains(savedFocusedDisplay) {
            state.topology.focus(savedFocusedDisplay)
        }

        rebuildWorkspaces(into: &state)
        restoreSavedTopologyMetadata(into: &state)
        reconcileFullScreenTransitions(into: &state)

        let liveDisplayIDs = Set(liveDisplays.map(\.id))
        let savedFocusedWasLive = liveDisplayIDs.contains(savedFocusedDisplay)
        state.updateDisplays(liveDisplays)
        // Defensive sweep for snapshots whose `evacuatedDisplays` named a display that was already
        // present in `savedScreens` (or unchanged across `updateDisplays`), keeping every live
        // evacuation record strictly pointed at disconnected displays.
        state.restoreEvacuatedDisplays(liveDisplayIDs)

        restoreMinimumSizes(into: &state)
        placeUnmatchedLiveWindows(into: &state)
        if !savedFocusedWasLive || savedFocusedHadWindows || savedPrimary != state.primaryDisplay {
            state.focusOccupiedDisplayIfNeeded()
        }
    }

    /// Synthesizes the display topology that was connected when `snapshot` was captured so
    /// `WMState.updateDisplays(liveDisplays)` performs every disconnect, connect, and primary-role
    /// transition through the single live state machine.
    private func buildSavedTopologyScreens() -> [DisplayScreen] {
        let liveFrameByID = Dictionary(uniqueKeysWithValues: liveDisplays.map { ($0.id, $0.frame) })
        let liveDisplayIDs = Set(liveFrameByID.keys)
        let fallbackFrame = liveDisplays[0].frame
        let livePrimary = liveDisplays[0].id
        let savedPrimary = snapshot.primaryDisplay.map(DisplayID.init) ?? livePrimary
        let evacuatedDisplayIDs = Set(snapshot.evacuatedDisplays.map { DisplayID($0.displayID) })

        var orderedIDs: [DisplayID] = [savedPrimary]
        var seen: Set<DisplayID> = [savedPrimary]
        func appendIfNew(_ id: DisplayID) {
            if seen.insert(id).inserted {
                orderedIDs.append(id)
            }
        }

        let workspaceDisplayIDs = Set(snapshot.workspaces.flatMap { $0.displays.map { DisplayID($0.displayID) } })
        for id in workspaceDisplayIDs.sorted() {
            appendIfNew(id)
        }
        let savedFocused = DisplayID(snapshot.focusedDisplay)
        if !evacuatedDisplayIDs.contains(savedFocused) {
            appendIfNew(savedFocused)
        }
        for slot in snapshot.fullScreenSlots.sorted(by: { $0.displayID < $1.displayID }) {
            let displayID = DisplayID(slot.displayID)
            if liveDisplayIDs.contains(displayID), !evacuatedDisplayIDs.contains(displayID) {
                appendIfNew(displayID)
            }
        }
        // Keep empty non-primary live displays (not remembered as evacuated) in the saved topology
        // so same-boot replay never treats an idle connected monitor as a fresh plug-in event.
        for screen in liveDisplays where screen.id != livePrimary && !evacuatedDisplayIDs.contains(screen.id) {
            appendIfNew(screen.id)
        }
        return orderedIDs.map { DisplayScreen(id: $0, frame: liveFrameByID[$0] ?? fallbackFrame) }
    }

    private mutating func rebuildWorkspaces(into state: inout WMState) {
        for cellRecord in snapshot.workspaces.sorted(by: { $0.coord < $1.coord }) {
            for displayRecord in cellRecord.displays.sorted(by: { $0.displayID < $1.displayID }) {
                guard let pruned = pruneWorkspace(displayRecord, ids: &state.nodeIDs) else { continue }
                state.storeWorkspace(pruned, at: cellRecord.coord, on: DisplayID(displayRecord.displayID))
            }
        }
    }

    private func restoreSavedTopologyMetadata(into state: inout WMState) {
        for rawID in snapshot.promotedSecondaryWindows {
            if let live = matching.liveBySavedID[WindowID(rawID)] {
                state.promotedSecondary.insert(live.id)
            }
        }
        for entry in snapshot.evacuatedDisplays.sorted(by: { $0.windowID < $1.windowID }) {
            guard let live = matching.liveBySavedID[WindowID(entry.windowID)],
                  state.location(of: live.id) != nil
            else { continue }
            state.evacuatedDisplays[live.id] = DisplayID(entry.displayID)
        }
    }

    /// Handles all three full-screen transition cases on the saved topology before migrating to
    /// `liveDisplays`:
    /// 1. Saved in tree, now in native full screen -> leave tree into `fullScreenSlots`.
    /// 2. Saved in `fullScreenSlots`, still full screen -> preserve remapped slot.
    /// 3. Saved in `fullScreenSlots`, exited full screen -> return to saved slot without changing `currentCoord`.
    private func reconcileFullScreenTransitions(into state: inout WMState) {
        // Case 1: windows restored into a tree that entered native full screen while SweetMX was off.
        let enteredFullScreen = matching.liveBySavedID.values
            .filter { $0.isFullScreen && state.location(of: $0.id) != nil }
            .sorted { $0.id < $1.id }
        for live in enteredFullScreen {
            state.enterFullScreen(live.id)
        }

        // Cases 2 & 3: saved native full-screen slots.
        for slotRecord in snapshot.fullScreenSlots.sorted(by: { $0.windowID < $1.windowID }) {
            let savedID = WindowID(slotRecord.windowID)
            guard let live = matching.liveBySavedID[savedID] else { continue }
            let remappedLocation = remapFullScreenLocation(slotRecord.location, ids: &state.nodeIDs)
            let targetWorkspace = slotRecord.workspace
            let slotDisplay = DisplayID(slotRecord.displayID)

            if live.isFullScreen {
                state.fullScreenSlots[live.id] = FullScreenSlot(
                    workspace: targetWorkspace,
                    display: slotDisplay,
                    location: remappedLocation
                )
            } else {
                let targetDisplay = state.topology.contains(slotDisplay) ? slotDisplay : state.primaryDisplay
                let leaf = Node.window(live.id, id: state.nodeIDs.make())
                state.grid.edit(targetWorkspace, on: targetDisplay, keepEmptyCell: targetWorkspace == state.currentCoord) { workspace in
                    workspace.insert(leaf, at: remappedLocation, ids: &state.nodeIDs)
                }
                if targetDisplay != slotDisplay {
                    state.evacuatedDisplays[live.id] = slotDisplay
                }
            }
        }
    }

    private func restoreMinimumSizes(into state: inout WMState) {
        for entry in snapshot.minimumSizes.sorted(by: { $0.windowID < $1.windowID }) {
            guard let live = matching.liveBySavedID[WindowID(entry.windowID)] else { continue }
            state.recordMinimumSize(entry.size, for: live.id)
        }
    }

    /// Places newly discovered windows that did not match any saved snapshot record, applying the
    /// same workspace-first rule resolution (`WMState.placementWorkspace`) as live reconciliation
    /// against already-replayed live windows so startup replay and runtime behavior stay identical.
    private func placeUnmatchedLiveWindows(into state: inout WMState) {
        for live in liveWindows where matching.recordByLiveID[live.id] == nil {
            let targetWorkspace = state.placementWorkspace(ruleWorkspace: live.ruleWorkspace) { candidateID in
                guard candidateID != live.id, let candidate = liveByID[candidateID] else {
                    return false
                }
                return candidate.appIdentity == live.appIdentity
            }
            let targetDisplay = live.display.flatMap { state.topology.contains($0) ? $0 : nil } ?? state.focusedDisplay
            if live.isFullScreen {
                state.fullScreenSlots[live.id] = FullScreenSlot(
                    workspace: targetWorkspace,
                    display: targetDisplay,
                    location: .soleRoot
                )
            } else {
                state.insertNewWindow(live.id, in: targetWorkspace, on: targetDisplay)
            }
        }
    }

    // MARK: - Tree Pruning & Reference Repair

    private mutating func pruneWorkspace(
        _ record: WMSessionSnapshot.DisplayWorkspaceRecord,
        ids: inout NodeIDSource
    ) -> Workspace? {
        var ancestors: [UInt64: [UInt64]] = [:]
        var stack: [UInt64] = []
        collectAncestors(record.root, stack: &stack, into: &ancestors)

        guard let prunedRoot = pruneNode(record.root, ids: &ids) else { return nil }
        return Workspace.reconstructing(
            root: prunedRoot,
            savedViewRoot: record.viewRoot,
            savedFocus: record.focus,
            ancestors: ancestors,
            resolveID: { oldToNewNodeID[$0] ?? hoistedNodeID[$0] }
        )
    }

    private func collectAncestors(
        _ node: WMSessionSnapshot.NodeRecord,
        stack: inout [UInt64],
        into map: inout [UInt64: [UInt64]]
    ) {
        map[node.id] = stack
        guard case let .split(_, children) = node.content else { return }
        stack.append(node.id)
        for child in children {
            collectAncestors(child.node, stack: &stack, into: &map)
        }
        stack.removeLast()
    }

    private mutating func pruneNode(
        _ node: WMSessionSnapshot.NodeRecord,
        ids: inout NodeIDSource
    ) -> Node? {
        switch node.content {
        case let .window(savedWindowID):
            guard let live = matching.liveBySavedID[WindowID(savedWindowID)] else { return nil }
            let newID = ids.make()
            oldToNewNodeID[node.id] = newID
            return Node.window(live.id, id: newID)

        case let .split(axis, children):
            var surviving: [Split.Child] = []
            surviving.reserveCapacity(children.count)
            for child in children {
                if let prunedChild = pruneNode(child.node, ids: &ids) {
                    surviving.append(Split.Child(node: prunedChild, weight: child.weight))
                }
            }
            guard !surviving.isEmpty else { return nil }
            if children.count > 1, surviving.count == 1 {
                hoistedNodeID[node.id] = surviving[0].node.id
                return surviving[0].node
            }
            let newID = ids.make()
            oldToNewNodeID[node.id] = newID
            let rebuilt = Split(axis: axis, settledChildren: surviving)
            return Node(id: newID, content: .split(rebuilt))
        }
    }

    private func remapFullScreenLocation(
        _ location: WMSessionSnapshot.FullScreenLocationRecord,
        ids: inout NodeIDSource
    ) -> FullScreenSlot.Location {
        switch location {
        case .soleRoot:
            return .soleRoot
        case let .split(rawParent, axis, rawAnchorNode, rawAnchorWindow, insertAfter, weight):
            // A fresh unused NodeID when the saved parent collapsed guarantees `parentNode` stays
            // strictly below `nodeIDs.next` while letting `Workspace.insert(_:at:ids:)` fall back
            // cleanly to `anchorNode`/`anchorWindow` wrapping.
            let parentNode = oldToNewNodeID[rawParent] ?? ids.make()
            let anchorNode = rawAnchorNode.flatMap { oldToNewNodeID[$0] ?? hoistedNodeID[$0] }
            let anchorWindow = rawAnchorWindow.flatMap { matching.liveBySavedID[WindowID($0)]?.id }
            return .split(
                parentNode: parentNode,
                axis: axis,
                anchorNode: anchorNode,
                anchorWindow: anchorWindow,
                insertAfterAnchor: insertAfter,
                weight: weight
            )
        }
    }
}
