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

        var rebuilder = SessionRebuilder(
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
/// 2. Non-PII `(bundleIdentifier, ordinal)` fallback for cross-reboot or unambiguously restarted
///    apps, using `liveWindows` discovery order as the live ordinal.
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

/// Reconstructs `WMState` trees, topology evacuations, full-screen transitions, minimum sizes, and
/// unmatched window placements while re-indexing `NodeID`s densely from 0 to prevent collisions.
private struct SessionRebuilder {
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

    mutating func rebuild(into state: inout WMState) {
        let targetCoord = snapshot.currentCoord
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
            state.focusOccupiedDisplayIfNeeded()
        }
    }

    private mutating func rebuildWorkspaces(into state: inout WMState) {
        for cellRecord in snapshot.workspaces.sorted(by: { $0.coord < $1.coord }) {
            let coord = cellRecord.coord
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
                    state.relocateWindow(live.id, from: (coord, currentDisplay), to: (coord, rememberedDisplay))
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
            state.enterFullScreen(live.id)
        }

        // Cases 2 & 3: saved native full-screen slots.
        for slotRecord in snapshot.fullScreenSlots.sorted(by: { $0.windowID < $1.windowID }) {
            let savedID = WindowID(slotRecord.windowID)
            guard let live = matching.liveBySavedID[savedID] else { continue }
            let remappedLocation = remapFullScreenLocation(slotRecord.location, ids: &state.nodeIDs)
            let targetWorkspace = slotRecord.workspace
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
            guard let live = matching.liveBySavedID[WindowID(entry.windowID)] else { continue }
            state.recordMinimumSize(entry.size, for: live.id)
        }
    }

    /// Places newly discovered windows that did not match any saved snapshot record, applying the
    /// same workspace-first rule resolution (`WMState.placementWorkspace`) as live reconciliation
    /// against already-replayed live windows so startup replay and runtime behavior stay identical.
    private func placeUnmatchedLiveWindows(into state: inout WMState) {
        let unmatched = liveWindows.filter { matching.recordByLiveID[$0.id] == nil }
        guard !unmatched.isEmpty else { return }

        let windowsByIdentity = unmatched.contains(where: { $0.ruleWorkspace != nil })
            ? liveWindowsByAppIdentity()
            : [:]

        for live in unmatched {
            let targetWorkspace: Coord
            if let ruleWorkspace = live.ruleWorkspace {
                let identity = AppIdentity(bundleIdentifier: live.bundleIdentifier, processID: live.processID)
                var siblings = windowsByIdentity[identity] ?? []
                siblings.remove(live.id)
                targetWorkspace = state.placementWorkspace(
                    ruleWorkspace: ruleWorkspace,
                    sameAppWindows: siblings
                )
            } else {
                targetWorkspace = state.currentCoord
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

    /// Groups live window IDs by normalized `AppIdentity` so unmatched windows only ever see
    /// surviving live siblings and never match closed snapshot windows.
    private func liveWindowsByAppIdentity() -> [AppIdentity: Set<WindowID>] {
        var grouped: [AppIdentity: Set<WindowID>] = [:]
        for window in liveWindows {
            let identity = AppIdentity(bundleIdentifier: window.bundleIdentifier, processID: window.processID)
            grouped[identity, default: []].insert(window.id)
        }
        return grouped
    }

    // MARK: - Tree Pruning & Reference Repair

    private mutating func pruneWorkspace(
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
        guard case let .split(_, children) = node.content else { return }
        stack.append(node.id)
        for child in children {
            collectAncestors(child.node, stack: &stack, into: &map)
        }
        stack.removeLast()
    }

    private mutating func pruneNode(
        _ record: WMSessionSnapshot.NodeRecord,
        ids: inout NodeIDSource
    ) -> Node? {
        switch record.content {
        case let .window(savedWindowID):
            guard let live = matching.liveBySavedID[WindowID(savedWindowID)] else {
                return nil
            }
            let newID = ids.make()
            oldToNewNodeID[record.id] = newID
            return Node.window(live.id, id: newID)

        case let .split(axis, childRecords):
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

            var split = Split(axis: axis, nodes: [])
            split.children = surviving
            split.settleWeights()
            let newID = ids.make()
            oldToNewNodeID[record.id] = newID
            return Node(id: newID, content: .split(split))
        }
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
