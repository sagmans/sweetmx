// Tree-preserving display migration, consolidation, and partitioning for `WMCore`.
//
// Keeps workspace split hierarchies, resize weights, zoom state, and secondary-display ownership
// intact across monitor unplugs, reconnects (same or different Main Display), and macOS System
// Settings Main Display switches while preserving every `WMState` invariant.

extension Workspace {
    /// Consolidates one or more display trees for the same workspace cell without flattening
    /// internal splits or weights. A single occupied tree returns untouched (preserving zoom);
    /// multiple occupied trees combine into a side-by-side horizontal split keeping focus on the
    /// first non-empty tree's focused window, optionally preserving its active zoomed view.
    static func combining(
        _ trees: [Workspace],
        ids: inout NodeIDSource,
        preserveFirstZoom: Bool = false
    ) -> Workspace {
        let occupied = trees.filter { $0.root != nil }
        guard let first = occupied.first else { return Workspace() }
        if occupied.count == 1 {
            return first
        }
        let combinedRoot = Node(
            id: ids.make(),
            content: .split(Split(axis: .horizontal, nodes: occupied.compactMap(\.root)))
        )
        if preserveFirstZoom,
           let existingView = first.viewRoot,
           existingView != first.root?.id,
           let existingFocus = first.focus,
           combinedRoot.path(to: existingView) != nil,
           combinedRoot.path(to: existingFocus) != nil
        {
            return Workspace(root: combinedRoot, viewRoot: existingView, focus: existingFocus)
        }
        let focus = first.focus.flatMap { combinedRoot.path(to: $0) != nil ? $0 : nil }
            ?? combinedRoot.leafNodes.first?.id
        return Workspace(root: combinedRoot, viewRoot: combinedRoot.id, focus: focus)
    }

    /// Rebuilds this workspace with fresh `NodeID`s drawn from `ids`, recording the mapping in `remap`.
    func reindexed(ids: inout NodeIDSource, remap: inout [NodeID: NodeID]) -> Workspace? {
        guard let root else { return nil }
        let newRoot = root.reindexed(ids: &ids, remap: &remap)
        let newView = viewRoot.flatMap { remap[$0] } ?? newRoot.id
        let newFocus = focus.flatMap { remap[$0] } ?? newRoot.leafNodes.first?.id ?? newRoot.id
        return Workspace(root: newRoot, viewRoot: newView, focus: newFocus)
    }

    /// Splits this workspace tree into `(matching, remaining)` while preserving split axes,
    /// relative weights, surviving zoom, and unique `NodeID`s across both resulting trees.
    func partitioned(
        where keepInFirst: (WindowID) -> Bool,
        ids: inout NodeIDSource
    ) -> (matching: Workspace, remaining: Workspace) {
        guard let root else { return (Workspace(), Workspace()) }
        var hasMatch = false
        var hasOther = false
        root.visit { node in
            guard let window = node.window else { return }
            if keepInFirst(window) {
                hasMatch = true
            } else {
                hasOther = true
            }
        }
        if !hasMatch {
            return (Workspace(), self)
        }
        if !hasOther {
            return (self, Workspace())
        }

        var ancestors: [NodeID: [NodeID]] = [:]
        var stack: [NodeID] = []
        Self.collectAncestors(root, stack: &stack, into: &ancestors)

        var firstRemapped: [NodeID: NodeID] = [:]
        var secondRemapped: [NodeID: NodeID] = [:]
        let (firstRoot, secondRoot) = Self.splitNode(
            root,
            keepInFirst: keepInFirst,
            ids: &ids,
            firstRemapped: &firstRemapped,
            secondRemapped: &secondRemapped
        )
        let matching = firstRoot.map {
            Workspace.reconstructing(
                root: $0,
                savedViewRoot: viewRoot,
                savedFocus: focus,
                ancestors: ancestors,
                resolveID: { firstRemapped[$0] ?? $0 }
            )
        } ?? Workspace()
        let remaining = secondRoot.map {
            Workspace.reconstructing(
                root: $0,
                savedViewRoot: viewRoot,
                savedFocus: focus,
                ancestors: ancestors,
                resolveID: { secondRemapped[$0] ?? $0 }
            )
        } ?? Workspace()
        return (matching, remaining)
    }

    /// Records strict ancestor chains (excluding each node itself) so `Workspace.reconstructing`
    /// can walk bottom-up if a preferred `viewRoot` or `focus` disappears during partitioning.
    private static func collectAncestors(
        _ node: Node,
        stack: inout [NodeID],
        into map: inout [NodeID: [NodeID]]
    ) {
        map[node.id] = stack
        guard let split = node.split else { return }
        stack.append(node.id)
        for child in split.children {
            collectAncestors(child.node, stack: &stack, into: &map)
        }
        stack.removeLast()
    }

    private static func splitNode(
        _ node: Node,
        keepInFirst: (WindowID) -> Bool,
        ids: inout NodeIDSource,
        firstRemapped: inout [NodeID: NodeID],
        secondRemapped: inout [NodeID: NodeID]
    ) -> (first: Node?, second: Node?) {
        switch node.content {
        case let .window(window):
            return keepInFirst(window) ? (node, nil) : (nil, node)
        case let .split(split):
            var firstChildren: [Split.Child] = []
            var secondChildren: [Split.Child] = []
            for child in split.children {
                let (firstChild, secondChild) = splitNode(
                    child.node,
                    keepInFirst: keepInFirst,
                    ids: &ids,
                    firstRemapped: &firstRemapped,
                    secondRemapped: &secondRemapped
                )
                if let firstChild {
                    firstChildren.append(Split.Child(node: firstChild, weight: child.weight))
                }
                if let secondChild {
                    secondChildren.append(Split.Child(node: secondChild, weight: child.weight))
                }
            }
            let first = buildPartitionBranch(
                children: firstChildren,
                original: (id: node.id, split: split),
                reuseOriginalID: true,
                ids: &ids,
                remapped: &firstRemapped
            )
            // Reuse the original `NodeID` in `second` only when `first` did not keep it so surviving
            // references stay stable without introducing duplicate IDs across partitions.
            let second = buildPartitionBranch(
                children: secondChildren,
                original: (id: node.id, split: split),
                reuseOriginalID: first?.id != node.id,
                ids: &ids,
                remapped: &secondRemapped
            )
            return (first, second)
        }
    }

    /// Rebuilds one side of a partitioned split, hoisting a collapsed multi-child split to its sole
    /// surviving child and minting a fresh `NodeID` only when both partitions need their own split.
    private static func buildPartitionBranch(
        children: [Split.Child],
        original: (id: NodeID, split: Split),
        reuseOriginalID: Bool,
        ids: inout NodeIDSource,
        remapped: inout [NodeID: NodeID]
    ) -> Node? {
        guard !children.isEmpty else { return nil }
        if original.split.children.count > 1, children.count == 1 {
            remapped[original.id] = children[0].node.id
            return children[0].node
        }
        let rebuilt = Split(axis: original.split.axis, settledChildren: children)
        let nodeID = reuseOriginalID ? original.id : ids.make()
        if nodeID != original.id {
            remapped[original.id] = nodeID
        }
        return Node(id: nodeID, content: .split(rebuilt))
    }
}

private extension Node {
    /// Returns a copy of this subtree with freshly allocated `NodeID`s recorded in `remap`.
    func reindexed(ids: inout NodeIDSource, remap: inout [NodeID: NodeID]) -> Node {
        let newID = ids.make()
        remap[id] = newID
        switch content {
        case let .window(windowID):
            return Node.window(windowID, id: newID)
        case let .split(split):
            let children = split.children.map {
                Split.Child(node: $0.node.reindexed(ids: &ids, remap: &remap), weight: $0.weight)
            }
            return Node(id: newID, content: .split(Split(axis: split.axis, settledChildren: children)))
        }
    }
}

extension WMState {
    /// Merges an incoming reconstructed `WMState` whose windows are disjoint from `self`,
    /// re-indexing every node ID against `nodeIDs` while keeping existing zoom intact.
    /// Fails closed (returning `false` without mutating `self`) when window sets overlap.
    mutating func mergeDisjointState(_ incoming: WMState) -> Bool {
        let existingWindows = Set(orderedWindows)
        guard Set(incoming.orderedWindows).isDisjoint(with: existingWindows) else { return false }

        var nodeRemap: [NodeID: NodeID] = [:]
        for coord in incoming.grid.cells.keys.sorted() {
            guard let cell = incoming.grid.cells[coord] else { continue }
            for displayID in cell.displays.keys.sorted() {
                let workspace = cell.tree(for: displayID)
                guard let reindexed = workspace.reindexed(ids: &nodeIDs, remap: &nodeRemap) else { continue }
                let targetDisplay = topology.contains(displayID) ? displayID : primaryDisplay
                let existing = grid.workspace(at: coord, on: targetDisplay)
                let combined = Workspace.combining([existing, reindexed], ids: &nodeIDs, preserveFirstZoom: true)
                storeWorkspace(combined, at: coord, on: targetDisplay)
            }
        }

        mergeDisjointMetadata(from: incoming, nodeRemap: nodeRemap)
        return true
    }

    private mutating func mergeDisjointMetadata(from incoming: WMState, nodeRemap: [NodeID: NodeID]) {
        for windowID in incoming.fullScreenSlots.keys.sorted() {
            guard let slot = incoming.fullScreenSlots[windowID],
                  location(of: windowID) == nil,
                  fullScreenSlots[windowID] == nil
            else { continue }
            let remappedLocation = slot.location.remapped(using: nodeRemap, ids: &nodeIDs)
            fullScreenSlots[windowID] = FullScreenSlot(
                workspace: slot.workspace,
                display: slot.display,
                location: remappedLocation
            )
        }
        for windowID in incoming.minimumSizes.keys.sorted() {
            if let size = incoming.minimumSizes[windowID] {
                recordMinimumSize(size, for: windowID)
            }
        }
        for windowID in incoming.evacuatedDisplays.keys.sorted() {
            guard let remembered = incoming.evacuatedDisplays[windowID],
                  location(of: windowID) != nil,
                  !topology.contains(remembered)
            else { continue }
            evacuatedDisplays[windowID] = remembered
        }
        for windowID in incoming.promotedSecondary.sorted() {
            let onPrimaryTree = location(of: windowID)?.display == primaryDisplay
            let onPrimaryFullScreen = fullScreenSlots[windowID]?.display == primaryDisplay
            if evacuatedDisplays[windowID] == nil, onPrimaryTree || onPrimaryFullScreen {
                promotedSecondary.insert(windowID)
            }
        }
    }

    /// Reconciles connected displays via `DisplayTopology`, moving the Main Display layout cleanly
    /// with macOS primary-display changes, consolidating disconnected monitors into splits without
    /// flattening internal trees, restoring returning secondary displays, and keeping model focus
    /// synced with `previousFocusedWindow`.
    mutating func updateDisplays(_ incomingScreens: [DisplayScreen]) {
        let previousFocusedWindow = currentWorkspace.focusedWindow
        let oldPrimary = topology.primary
        let oldScreens = Set(topology.screens.keys)
        guard let delta = topology.reconcile(incomingScreens) else { return }
        let newPrimary = topology.primary
        let disconnectedSet = Set(delta.disconnected)
        let connectedSet = Set(delta.connected)

        if oldPrimary != newPrimary {
            reconcilePrimaryChange(
                from: oldPrimary,
                to: newPrimary,
                oldScreens: oldScreens,
                disconnected: disconnectedSet,
                connected: connectedSet
            )
        }
        if !delta.disconnected.isEmpty {
            evacuateDisconnectedDisplays(delta.disconnected, oldPrimary: oldPrimary)
        }
        if !delta.connected.isEmpty {
            restoreEvacuatedDisplays(connectedSet)
        }
        prunePromotedSecondary()

        if let wanted = previousFocusedWindow,
           let (coord, display) = location(of: wanted),
           coord == currentCoord
        {
            topology.focus(display)
            grid.edit(coord, on: display, keepEmptyCell: true) { workspace in
                workspace.followFocus(to: wanted)
            }
        } else if oldPrimary != newPrimary {
            topology.focus(topology.primary)
            focusOccupiedDisplayIfNeeded()
        } else if !delta.disconnected.isEmpty || !delta.connected.isEmpty {
            focusOccupiedDisplayIfNeeded()
        }
    }

    /// Reconciles Main Display ownership across disconnect promotion, new Main Display connect,
    /// and in-place macOS System Settings Main Display swaps.
    private mutating func reconcilePrimaryChange(
        from oldPrimary: DisplayID,
        to newPrimary: DisplayID,
        oldScreens: Set<DisplayID>,
        disconnected: Set<DisplayID>,
        connected: Set<DisplayID>
    ) {
        if disconnected.contains(oldPrimary) {
            handlePrimaryDisconnected(oldPrimary: oldPrimary, newPrimary: newPrimary, oldScreens: oldScreens)
        } else {
            transferPrimaryRole(from: oldPrimary, to: newPrimary, swapTarget: !connected.contains(newPrimary))
        }
    }

    /// Shifts ownership when the former Main Display unplugs: prior `promotedSecondary` windows
    /// await `oldPrimary` reconnect via `evacuatedDisplays`, windows already on the newly promoted
    /// `newPrimary` gain `promotedSecondary` affinity, and `oldPrimary`'s non-promoted full-screen
    /// slots follow the primary role onto `newPrimary`.
    private mutating func handlePrimaryDisconnected(
        oldPrimary: DisplayID,
        newPrimary: DisplayID,
        oldScreens: Set<DisplayID>
    ) {
        let previousPromoted = promotedSecondary
        promotedSecondary.removeAll()
        for window in previousPromoted where location(of: window) != nil && evacuatedDisplays[window] == nil {
            evacuatedDisplays[window] = oldPrimary
        }

        if oldScreens.contains(newPrimary) {
            for cell in grid.cells.values {
                for window in cell.tree(for: newPrimary).windows where evacuatedDisplays[window] == nil {
                    promotedSecondary.insert(window)
                }
            }
            for (window, slot) in fullScreenSlots where slot.display == newPrimary {
                promotedSecondary.insert(window)
            }
        }

        for (window, slot) in fullScreenSlots where slot.display == oldPrimary && !previousPromoted.contains(window) {
            fullScreenSlots[window] = FullScreenSlot(workspace: slot.workspace, display: newPrimary, location: slot.location)
        }
    }

    /// Moves the Main Display layout from `oldPrimary` onto `newPrimary`, keeping any
    /// `promotedSecondary` windows pinned to `oldPrimary`. When `swapTarget` is true (an in-place
    /// macOS System Settings Main Display switch), `newPrimary`'s prior trees and full-screen slots
    /// swap onto `oldPrimary`; otherwise any existing target trees on `newPrimary` are combined
    /// cleanly so nothing is overwritten.
    private mutating func transferPrimaryRole(
        from oldPrimary: DisplayID,
        to newPrimary: DisplayID,
        swapTarget: Bool
    ) {
        let secondaryToKeep = promotedSecondary
        promotedSecondary.removeAll()
        for coord in grid.cells.keys.sorted() {
            let oldMainTree = grid.takeDisplay(oldPrimary, at: coord, keepEmptyCell: true)
            let existingNewTree = grid.takeDisplay(newPrimary, at: coord, keepEmptyCell: true)
            if let oldMainTree {
                let (keepOnOld, moveToNew) = oldMainTree.partitioned(where: secondaryToKeep.contains, ids: &nodeIDs)
                // System Settings swaps exchange monitor roles; plugging in a new Main Display moves
                // Main layout onto it while combining any pre-existing target windows safely.
                if swapTarget {
                    let targetOld = Workspace.combining([keepOnOld, existingNewTree ?? Workspace()], ids: &nodeIDs)
                    storeWorkspace(targetOld, at: coord, on: oldPrimary)
                    storeWorkspace(moveToNew, at: coord, on: newPrimary)
                } else {
                    let targetNew = Workspace.combining([moveToNew, existingNewTree ?? Workspace()], ids: &nodeIDs)
                    storeWorkspace(keepOnOld, at: coord, on: oldPrimary)
                    storeWorkspace(targetNew, at: coord, on: newPrimary)
                }
            } else if let existingNewTree {
                storeWorkspace(existingNewTree, at: coord, on: swapTarget ? oldPrimary : newPrimary)
            }
        }
        for (window, slot) in fullScreenSlots {
            if slot.display == oldPrimary, !secondaryToKeep.contains(window) {
                fullScreenSlots[window] = FullScreenSlot(workspace: slot.workspace, display: newPrimary, location: slot.location)
            } else if swapTarget, slot.display == newPrimary {
                fullScreenSlots[window] = FullScreenSlot(workspace: slot.workspace, display: oldPrimary, location: slot.location)
            }
        }
    }

    private mutating func evacuateDisconnectedDisplays(_ disconnected: [DisplayID], oldPrimary: DisplayID) {
        let fallback = topology.primary
        let primaryDisconnected = disconnected.contains(oldPrimary)
        // Keep the migrating Main Display first and focused ahead of promoted secondary windows.
        let orderedLost = primaryDisconnected
            ? [oldPrimary] + disconnected.filter { $0 != oldPrimary }
            : disconnected

        for coord in grid.cells.keys.sorted() {
            var detached: [(display: DisplayID, tree: Workspace)] = []
            for lostDisplay in orderedLost {
                if let lostTree = grid.takeDisplay(lostDisplay, at: coord, keepEmptyCell: true) {
                    detached.append((lostDisplay, lostTree))
                }
            }
            guard !detached.isEmpty else { continue }
            let existingFallback = grid.takeDisplay(fallback, at: coord, keepEmptyCell: true)
            let lostPrimaryFirst = primaryDisconnected && detached.first?.display == oldPrimary
            var treesToCombine = detached.map(\.tree)
            if let existingFallback {
                treesToCombine.insert(existingFallback, at: lostPrimaryFirst ? 1 : 0)
            }
            let combined = Workspace.combining(treesToCombine, ids: &nodeIDs)
            storeWorkspace(combined, at: coord, on: fallback)

            for entry in detached {
                for window in entry.tree.windows {
                    if evacuatedDisplays[window] == fallback {
                        evacuatedDisplays[window] = nil
                    } else if evacuatedDisplays[window] == nil, entry.display != oldPrimary {
                        // Main Display windows follow the primary role instead of awaiting `oldPrimary`.
                        evacuatedDisplays[window] = entry.display
                    }
                }
            }
        }
    }

    /// Restores windows whose remembered display is in `connected` without flattening splits, and
    /// clears stale evacuation records for windows already residing on their remembered display.
    mutating func restoreEvacuatedDisplays(_ connected: Set<DisplayID>) {
        guard !evacuatedDisplays.isEmpty else { return }
        for coord in grid.cells.keys.sorted() {
            guard let cell = grid.cells[coord] else { continue }
            for sourceDisplay in cell.displays.keys.sorted() {
                restoreEvacuatedWindows(on: sourceDisplay, at: coord, connected: connected)
            }
        }
    }

    private mutating func restoreEvacuatedWindows(
        on sourceDisplay: DisplayID,
        at coord: Coord,
        connected: Set<DisplayID>
    ) {
        let sourceWindows = grid.workspace(at: coord, on: sourceDisplay).windows
        var returningByTarget: [DisplayID: Set<WindowID>] = [:]
        for window in sourceWindows {
            guard let remembered = evacuatedDisplays[window], connected.contains(remembered) else { continue }
            evacuatedDisplays[window] = nil
            if remembered != sourceDisplay {
                returningByTarget[remembered, default: []].insert(window)
            }
        }
        relocatePartitionedWindows(from: sourceDisplay, at: coord, byTarget: returningByTarget)
    }

    private mutating func relocatePartitionedWindows(
        from sourceDisplay: DisplayID,
        at coord: Coord,
        byTarget: [DisplayID: Set<WindowID>]
    ) {
        guard !byTarget.isEmpty,
              var remaining = grid.takeDisplay(sourceDisplay, at: coord, keepEmptyCell: true)
        else { return }

        // Iterate sorted by `DisplayID` so combined split order and minted `NodeID`s stay deterministic.
        for targetDisplay in byTarget.keys.sorted() {
            guard let moving = byTarget[targetDisplay] else { continue }
            let (returning, kept) = remaining.partitioned(where: moving.contains, ids: &nodeIDs)
            remaining = kept
            let existingTarget = grid.takeDisplay(targetDisplay, at: coord, keepEmptyCell: true)
            let merged = Workspace.combining([existingTarget ?? Workspace(), returning], ids: &nodeIDs)
            storeWorkspace(merged, at: coord, on: targetDisplay)
        }
        storeWorkspace(remaining, at: coord, on: sourceDisplay)
    }

    /// Keeps `promotedSecondary` strictly scoped to windows currently owned by `topology.primary`
    /// and never overlapping `evacuatedDisplays`.
    private mutating func prunePromotedSecondary() {
        guard !promotedSecondary.isEmpty else { return }
        let primary = topology.primary
        promotedSecondary = promotedSecondary.filter { window in
            guard evacuatedDisplays[window] == nil else { return false }
            if let (_, display) = location(of: window) {
                return display == primary
            }
            return fullScreenSlots[window]?.display == primary
        }
    }
}
