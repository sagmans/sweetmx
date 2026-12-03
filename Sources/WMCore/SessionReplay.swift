// Pure deterministic session replay and reconciliation for `WMCore`.
//
// Rebuilds a sound `WMState` from a validated `WMSessionSnapshot`, live connected displays, active
// gap configuration, current boot session identifier, and discovered live windows. Same-boot replay
// matches windows by verified `(windowID, processID)` first and falls back to non-PII
// `(bundleIdentifier, ordinal)` only for unambiguously restarted processes; cross-reboot replay
// never trusts stale window/process IDs and matches deterministically via `(bundleIdentifier,
// ordinal)`. Every returned state is verified against `WMState.violations()` before returning.

import Foundation

public extension WMState {
    /// Replays `snapshot` against live connected `displays` and `liveWindows`, returning nil
    /// (failing closed) if `snapshot` is invalid, no usable display is connected, or the resulting
    /// state would violate any model invariant.
    static func replaying(
        _ snapshot: WMSessionSnapshot,
        displays: [DisplayScreen],
        gaps: Gaps = .none,
        currentBootSessionID: String?,
        liveWindows: [SessionLiveWindow]
    ) -> SessionReplayResult? {
        guard snapshot.isValid, var state = WMState(displays: displays, gaps: gaps) else {
            return nil
        }

        let cleanLive = deduplicatedLiveWindows(liveWindows)
        let isSameBoot = isSameBootSession(snapshotBootID: snapshot.bootSessionID, currentBootID: currentBootSessionID)
        let matching = matchWindows(snapshot: snapshot, liveWindows: cleanLive, isSameBoot: isSameBoot)

        let rebuilder = SessionRebuilder(
            snapshot: snapshot,
            matching: matching,
            liveWindows: cleanLive
        )
        rebuilder.rebuild(into: &state)

        guard state.violations().isEmpty else {
            return nil
        }
        return SessionReplayResult(
            state: state,
            matchedWindows: matching.recordByLiveID,
            isSameBoot: isSameBoot
        )
    }

    private static func isSameBootSession(snapshotBootID: String?, currentBootID: String?) -> Bool {
        guard let snapshotBootID,
              let currentBootID,
              SessionValidation.isValidBootSessionID(snapshotBootID),
              SessionValidation.isValidBootSessionID(currentBootID)
        else { return false }
        return snapshotBootID == currentBootID
    }

    /// Filters out invalid IDs and deduplicates live windows while preserving deterministic order.
    private static func deduplicatedLiveWindows(_ liveWindows: [SessionLiveWindow]) -> [SessionLiveWindow] {
        var seen: Set<WindowID> = []
        var result: [SessionLiveWindow] = []
        result.reserveCapacity(liveWindows.count)
        for window in liveWindows where window.id.rawValue > 0 && window.processID > 0 {
            if seen.insert(window.id).inserted {
                result.append(window)
            }
        }
        return result
    }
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
/// 2. Non-PII `(bundleIdentifier, ordinal)` fallback for cross-reboot or unambiguously restarted apps.
private func matchWindows(
    snapshot: WMSessionSnapshot,
    liveWindows: [SessionLiveWindow],
    isSameBoot: Bool
) -> WindowMatching {
    var matching = WindowMatching()
    let liveByID = Dictionary(uniqueKeysWithValues: liveWindows.map { ($0.id, $0) })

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
        let orderedLive = eligibleLive.sorted { ($0.ordinal, $0.id) < ($1.ordinal, $1.id) }
        for (saved, live) in zip(orderedSaved, orderedLive) {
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

/// Reconstructs `WMState` trees, topology evacuations, full-screen transitions, minimum sizes, and
/// unmatched window placements while re-indexing `NodeID`s densely from 0 to prevent collisions.
private final class SessionRebuilder {
    private let snapshot: WMSessionSnapshot
    private let matching: WindowMatching
    private let liveWindows: [SessionLiveWindow]

    /// Maps surviving saved node IDs to their newly minted `NodeID`s.
    private var oldToNewNodeID: [UInt64: NodeID] = [:]
    /// Maps collapsed multi-child split IDs to the new `NodeID` of their hoisted sole child.
    private var hoistedNodeID: [UInt64: NodeID] = [:]

    init(snapshot: WMSessionSnapshot, matching: WindowMatching, liveWindows: [SessionLiveWindow]) {
        self.snapshot = snapshot
        self.matching = matching
        self.liveWindows = liveWindows
    }

    func rebuild(into state: inout WMState) {
        let targetCoord = snapshot.currentCoord.coord
        state.currentCoord = targetCoord
        state.grid = Grid(cells: [targetCoord: WorkspaceCell()])
        state.evacuatedDisplays = [:]
        state.fullScreenSlots = [:]
        state.minimumSizes = [:]
        state.nodeIDs = NodeIDSource(next: 0)

        let savedFocusedDisplay = DisplayID(snapshot.focusedDisplay)
        let savedFocusedWasConnected = state.topology.contains(savedFocusedDisplay)
        let savedFocusedHadWindows = snapshot.workspaces
            .first(where: { $0.coord == snapshot.currentCoord })?
            .displays.contains(where: { $0.displayID == snapshot.focusedDisplay }) ?? false
        if savedFocusedWasConnected {
            state.topology.focus(savedFocusedDisplay)
        }

        rebuildWorkspaces(into: &state)
        applyEvacuatedDisplays(into: &state)
        reconcileFullScreenTransitions(into: &state)
        restoreMinimumSizes(into: &state)
        placeUnmatchedLiveWindows(into: &state)
        if !savedFocusedWasConnected || savedFocusedHadWindows {
            focusOccupiedDisplayIfNeeded(in: &state)
        }
    }

    private func rebuildWorkspaces(into state: inout WMState) {
        for cellRecord in snapshot.workspaces.sorted(by: { $0.coord < $1.coord }) {
            let coord = cellRecord.coord.coord
            var connectedTrees: [(display: DisplayID, workspace: Workspace)] = []
            var disconnectedTrees: [(display: DisplayID, workspace: Workspace)] = []

            for displayRecord in cellRecord.displays.sorted(by: { $0.displayID < $1.displayID }) {
                guard let pruned = pruneWorkspace(displayRecord, ids: &state.nodeIDs) else { continue }
                let displayID = DisplayID(displayRecord.displayID)
                if state.topology.contains(displayID) {
                    connectedTrees.append((displayID, pruned))
                } else {
                    disconnectedTrees.append((displayID, pruned))
                }
            }

            for entry in connectedTrees {
                state.grid.edit(coord, on: entry.display, keepEmptyCell: coord == state.currentCoord) { workspace in
                    workspace = entry.workspace
                }
            }

            // Evacuate surviving windows from disconnected displays onto primary, preserving tree
            // structure when primary is unoccupied at `coord` and remembering the prior display.
            let primary = state.primaryDisplay
            for entry in disconnectedTrees {
                let evacuatedLeaves = entry.workspace.leafNodes
                if state.grid.workspace(at: coord, on: primary).root == nil {
                    state.grid.edit(coord, on: primary, keepEmptyCell: coord == state.currentCoord) { workspace in
                        workspace = entry.workspace
                    }
                } else {
                    state.grid.edit(coord, on: primary, keepEmptyCell: coord == state.currentCoord) { workspace in
                        let previousFocus = workspace.focusedWindow
                        for leaf in evacuatedLeaves {
                            workspace.insert(leaf, ids: &state.nodeIDs)
                        }
                        if let previousFocus {
                            workspace.followFocus(to: previousFocus)
                        }
                    }
                }
                for leaf in evacuatedLeaves {
                    if let window = leaf.window {
                        state.evacuatedDisplays[window] = entry.display
                    }
                }
            }
        }
    }

    /// Reconciles `snapshot.evacuatedDisplays` against live topology: restores windows whose
    /// remembered display reconnected and preserves evacuation records for still-absent displays.
    private func applyEvacuatedDisplays(into state: inout WMState) {
        for entry in snapshot.evacuatedDisplays.sorted(by: { $0.windowID < $1.windowID }) {
            let savedID = WindowID(entry.windowID)
            let rememberedDisplay = DisplayID(entry.displayID)
            guard let live = matching.liveBySavedID[savedID],
                  let (coord, currentDisplay) = state.location(of: live.id)
            else { continue }

            if state.topology.contains(rememberedDisplay) {
                state.evacuatedDisplays[live.id] = nil
                if currentDisplay != rememberedDisplay {
                    relocate(live.id, from: (coord, currentDisplay), to: (coord, rememberedDisplay), in: &state)
                }
            } else {
                state.evacuatedDisplays[live.id] = rememberedDisplay
            }
        }
    }

    /// Handles all three full-screen transition cases:
    /// 1. Saved in tree, now in native full screen -> leave tree into `fullScreenSlots`.
    /// 2. Saved in `fullScreenSlots`, still full screen -> preserve remapped slot.
    /// 3. Saved in `fullScreenSlots`, exited full screen -> return to saved slot without changing `currentCoord`.
    private func reconcileFullScreenTransitions(into state: inout WMState) {
        // Case 1: windows restored into a tree that entered native full screen while SweetMX was off.
        let enteredFullScreen = matching.liveBySavedID.values
            .filter { $0.isFullScreen && state.location(of: $0.id) != nil }
            .sorted { $0.id < $1.id }
        for live in enteredFullScreen {
            state = reduce(state, .event(.enteredFullScreen(live.id))).state
        }

        // Cases 2 & 3: saved native full-screen slots.
        for slotRecord in snapshot.fullScreenSlots.sorted(by: { $0.windowID < $1.windowID }) {
            let savedID = WindowID(slotRecord.windowID)
            guard let live = matching.liveBySavedID[savedID] else { continue }
            let remappedLocation = remapFullScreenLocation(slotRecord.location, ids: &state.nodeIDs)
            let targetWorkspace = slotRecord.workspace.coord
            let savedDisplay = DisplayID(slotRecord.displayID)

            if live.isFullScreen {
                state.fullScreenSlots[live.id] = FullScreenSlot(
                    workspace: targetWorkspace,
                    display: savedDisplay,
                    location: remappedLocation
                )
            } else {
                let targetDisplay = state.topology.contains(savedDisplay) ? savedDisplay : state.primaryDisplay
                let leaf = Node.window(live.id, id: state.nodeIDs.make())
                state.grid.edit(targetWorkspace, on: targetDisplay, keepEmptyCell: targetWorkspace == state.currentCoord) { workspace in
                    workspace.insert(leaf, at: remappedLocation, ids: &state.nodeIDs)
                }
                if targetDisplay != savedDisplay {
                    state.evacuatedDisplays[live.id] = savedDisplay
                }
            }
        }
    }

    private func restoreMinimumSizes(into state: inout WMState) {
        for entry in snapshot.minimumSizes.sorted(by: { $0.windowID < $1.windowID }) {
            guard let live = matching.liveBySavedID[WindowID(entry.windowID)],
                  state.location(of: live.id) != nil || state.fullScreenSlots[live.id] != nil
            else { continue }
            let limit = entry.size.size.raised(to: .smallestWindow)
            state.minimumSizes[live.id] = limit == .smallestWindow ? nil : limit
        }
    }

    private func placeUnmatchedLiveWindows(into state: inout WMState) {
        for live in liveWindows where matching.recordByLiveID[live.id] == nil {
            let targetWorkspace = live.ruleWorkspace ?? state.currentCoord
            let targetDisplay = live.display.flatMap { state.topology.contains($0) ? $0 : nil } ?? state.focusedDisplay
            if live.isFullScreen {
                state.fullScreenSlots[live.id] = FullScreenSlot(
                    workspace: targetWorkspace,
                    display: targetDisplay,
                    location: .soleRoot
                )
            } else {
                state = reduce(state, .event(.created(live.id, workspace: targetWorkspace, display: targetDisplay))).state
            }
        }
    }

    private func focusOccupiedDisplayIfNeeded(in state: inout WMState) {
        guard state.currentWorkspace.root == nil else { return }
        let cell = state.grid.cell(at: state.currentCoord)
        if cell.displays[state.primaryDisplay] != nil {
            state.topology.focus(state.primaryDisplay)
            return
        }
        if let candidate = state.topology.spatiallyOrdered.first(where: { cell.displays[$0.id] != nil }) {
            state.topology.focus(candidate.id)
        }
    }

    private func relocate(
        _ window: WindowID,
        from source: (coord: Coord, display: DisplayID),
        to target: (coord: Coord, display: DisplayID),
        in state: inout WMState
    ) {
        var moved: Node?
        state.grid.edit(source.coord, on: source.display, keepEmptyCell: source.coord == state.currentCoord) { workspace in
            moved = workspace.remove(window)
        }
        guard let moved else { return }
        state.grid.edit(target.coord, on: target.display, keepEmptyCell: target.coord == state.currentCoord) { workspace in
            workspace.insert(moved, ids: &state.nodeIDs)
        }
    }

    // MARK: - Tree Pruning & Reference Repair

    private func pruneWorkspace(
        _ record: WMSessionSnapshot.DisplayWorkspaceRecord,
        ids: inout NodeIDSource
    ) -> Workspace? {
        var ancestorsByNodeID: [UInt64: [UInt64]] = [:]
        var pathStack: [UInt64] = []
        collectAncestors(record.root, stack: &pathStack, into: &ancestorsByNodeID)

        guard let prunedRoot = pruneNode(record.root, ids: &ids) else {
            return nil
        }

        let resolvedViewRoot = resolveViewRoot(
            savedViewRoot: record.viewRoot,
            ancestors: ancestorsByNodeID[record.viewRoot] ?? [],
            prunedRoot: prunedRoot
        )
        let resolvedFocus = resolveFocus(
            savedFocus: record.focus,
            ancestors: ancestorsByNodeID[record.focus] ?? [],
            viewRoot: resolvedViewRoot,
            prunedRoot: prunedRoot
        )
        return Workspace(root: prunedRoot, viewRoot: resolvedViewRoot, focus: resolvedFocus)
    }

    private func collectAncestors(
        _ node: WMSessionSnapshot.NodeRecord,
        stack: inout [UInt64],
        into map: inout [UInt64: [UInt64]]
    ) {
        map[node.id] = stack
        guard let children = node.children else { return }
        stack.append(node.id)
        for child in children {
            collectAncestors(child.node, stack: &stack, into: &map)
        }
        stack.removeLast()
    }

    private func pruneNode(
        _ record: WMSessionSnapshot.NodeRecord,
        ids: inout NodeIDSource
    ) -> Node? {
        if let savedWindowID = record.windowID {
            guard let live = matching.liveBySavedID[WindowID(savedWindowID)] else {
                return nil
            }
            let newID = ids.make()
            oldToNewNodeID[record.id] = newID
            return Node.window(live.id, id: newID)
        }

        guard let axisRecord = record.axis, let childRecords = record.children else {
            return nil
        }

        var surviving: [Split.Child] = []
        surviving.reserveCapacity(childRecords.count)
        for child in childRecords {
            if let prunedChild = pruneNode(child.node, ids: &ids) {
                surviving.append(Split.Child(node: prunedChild, weight: child.weight))
            }
        }
        guard !surviving.isEmpty else { return nil }

        // A multi-child split reduced to a single survivor collapses just like `Workspace.detach`.
        // An explicit single-child split (`split horizontal`/`vertical`) stays intact when its child survives.
        if childRecords.count > 1, surviving.count == 1 {
            hoistedNodeID[record.id] = surviving[0].node.id
            return surviving[0].node
        }

        var split = Split(axis: axisRecord.axis, nodes: [])
        split.children = surviving
        split.settleWeights()
        let newID = ids.make()
        oldToNewNodeID[record.id] = newID
        return Node(id: newID, content: .split(split))
    }

    private func resolveViewRoot(
        savedViewRoot: UInt64,
        ancestors: [UInt64],
        prunedRoot: Node
    ) -> NodeID {
        for candidateOldID in [savedViewRoot] + ancestors.reversed() {
            if let mapped = oldToNewNodeID[candidateOldID] ?? hoistedNodeID[candidateOldID],
               prunedRoot.path(to: mapped) != nil
            {
                return mapped
            }
        }
        return prunedRoot.id
    }

    private func resolveFocus(
        savedFocus: UInt64,
        ancestors: [UInt64],
        viewRoot: NodeID,
        prunedRoot: Node
    ) -> NodeID {
        let viewPath = prunedRoot.path(to: viewRoot) ?? []
        if let mapped = oldToNewNodeID[savedFocus],
           let focusPath = prunedRoot.path(to: mapped),
           focusPath.starts(with: viewPath),
           prunedRoot.node(at: focusPath)?.window != nil
        {
            return mapped
        }
        // Walk upward from the closed focus node to pick the closest surviving leaf inside `viewRoot`.
        for ancestorOldID in ancestors.reversed() {
            if let mapped = oldToNewNodeID[ancestorOldID] ?? hoistedNodeID[ancestorOldID],
               let ancestorPath = prunedRoot.path(to: mapped),
               ancestorPath.starts(with: viewPath),
               let subtree = prunedRoot.node(at: ancestorPath),
               let leaf = subtree.leafNodes.first
            {
                return leaf.id
            }
        }
        return prunedRoot.find(viewRoot)?.leafNodes.first?.id ?? prunedRoot.leafNodes.first?.id ?? prunedRoot.id
    }

    private func remapFullScreenLocation(
        _ location: WMSessionSnapshot.FullScreenLocationRecord,
        ids: inout NodeIDSource
    ) -> FullScreenSlot.Location {
        switch location.kind {
        case .soleRoot:
            return .soleRoot
        case .split:
            guard let rawParent = location.parentNode,
                  let axis = location.axis?.axis,
                  let insertAfter = location.insertAfterAnchor,
                  let weight = location.weight
            else { return .soleRoot }
            // A fresh unused NodeID when the saved parent collapsed guarantees `parentNode` stays
            // strictly below `nodeIDs.next` while letting `Workspace.insert(_:at:ids:)` fall back
            // cleanly to `anchorNode`/`anchorWindow` wrapping.
            let parentNode = oldToNewNodeID[rawParent] ?? ids.make()
            let anchorNode = location.anchorNode.flatMap { oldToNewNodeID[$0] ?? hoistedNodeID[$0] }
            let anchorWindow = location.anchorWindow.flatMap { matching.liveBySavedID[WindowID($0)]?.id }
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
