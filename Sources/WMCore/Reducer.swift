// The one function that moves the window manager forward. It is pure: no clock, no window, no
// global. The same state and input always give the same result, which is what lets scenario files
// and the property run in `wm-sim` stand as proof for the real window manager.

/// Returns the state after `input` and what the platform layer must do to real windows to match
/// it. An input that makes no sense for the state (an unknown window, a move at the edge, a zoom
/// out at the root) returns the same state and no effect; inputs come from outside the model, so
/// none of them may trap.
public func reduce(_ state: WMState, _ input: Input) -> (state: WMState, effects: [Effect]) {
    var next = state
    var reportedFocus: WindowID?
    switch input {
    case let .command(command):
        next.apply(command)
    case let .event(event):
        next.apply(event)
        if case let .focused(window) = event {
            reportedFocus = window
        }
    }
    // The same state shows the same screen, so there is nothing to compare, and "nothing changes"
    // always means "no effect".
    guard next != state else { return (state, []) }
    return (next, Presentation(of: state).effects(to: Presentation(of: next), reportedFocus: reportedFocus))
}

extension WMState {
    fileprivate mutating func apply(_ command: Command) {
        switch command {
        case let .focus(direction): editCurrent { workspace, _ in workspace.focusNeighbor(direction) }
        case let .focusDisplay(target): focusDisplay(target)
        case let .move(direction): editCurrent { workspace, ids in workspace.moveFocused(direction, ids: &ids) }
        case let .moveToDisplay(target): moveFocusedToDisplay(target)
        case let .split(axis): editCurrent { workspace, ids in workspace.splitFocused(axis, ids: &ids) }
        case let .resize(direction, amount): editCurrent { workspace, _ in workspace.resizeFocused(direction, by: amount) }
        case .zoomIn: editCurrent { workspace, _ in workspace.zoomIn() }
        case .zoomOut: editCurrent { workspace, _ in workspace.zoomOut() }
        case let .gridMove(direction): currentCoord.neighbor(direction).map { show($0) }
        case let .gotoWorkspace(coord): show(coord)
        case let .sendToWorkspace(coord): sendFocused(to: coord)
        }
    }

    fileprivate mutating func apply(_ event: WindowEvent) {
        switch event {
        case let .created(window):
            insertNewWindow(window, in: currentCoord, on: nil)
        case let .createdOnDisplay(window, display):
            insertNewWindow(window, in: currentCoord, on: display)
        case let .createdInWorkspace(window, coord, display):
            insertNewWindow(window, in: coord, on: display)
        case let .movedToDisplay(window, display):
            moveWindow(window, toDisplay: display)
        case let .destroyed(window):
            destroyWindow(window)
        case let .focused(window):
            focusWindow(window)
        case let .displayChanged(rect):
            topology.resizeFocused(to: rect)
        case let .displaysChanged(screens):
            updateDisplays(screens)
        case let .enteredFullScreen(window):
            enterFullScreen(window)
        case let .exitedFullScreen(window):
            exitFullScreen(window)
        case let .minimumSize(window, size):
            recordMinimumSize(size, for: window)
        case let .gapsChanged(newGaps):
            gaps = newGaps
        }
    }

    private mutating func focusDisplay(_ target: DisplayTarget) {
        guard let targetDisplay = topology.targetDisplay(for: target), targetDisplay != focusedDisplay else { return }
        topology.focused = targetDisplay
    }

    private mutating func moveFocusedToDisplay(_ target: DisplayTarget) {
        guard let targetDisplay = topology.targetDisplay(for: target),
              targetDisplay != focusedDisplay,
              let window = currentWorkspace.focusedWindow
        else { return }
        transferWindow(window, from: focusedDisplay, to: targetDisplay, in: currentCoord)
    }

    private mutating func moveWindow(_ window: WindowID, toDisplay targetDisplay: DisplayID) {
        guard topology.contains(targetDisplay),
              let (coord, sourceDisplay) = location(of: window),
              coord == currentCoord,
              sourceDisplay != targetDisplay,
              grid.workspace(at: coord, on: sourceDisplay).visibleWindows.contains(window)
        else { return }
        transferWindow(window, from: sourceDisplay, to: targetDisplay, in: coord)
    }

    private mutating func transferWindow(
        _ window: WindowID,
        from sourceDisplay: DisplayID,
        to targetDisplay: DisplayID,
        in coord: Coord
    ) {
        var moved: Node?
        edit(coord, on: sourceDisplay) { workspace, _ in moved = workspace.remove(window) }
        guard let moved else { return }
        evacuatedDisplays[window] = nil
        topology.focused = targetDisplay
        edit(coord, on: targetDisplay) { workspace, ids in workspace.insert(moved, ids: &ids) }
    }

    private mutating func destroyWindow(_ window: WindowID) {
        evacuatedDisplays[window] = nil
        if fullScreenSlots.removeValue(forKey: window) != nil {
            minimumSizes[window] = nil
            return
        }
        guard let (coord, display) = location(of: window) else { return }
        edit(coord, on: display) { workspace, _ in _ = workspace.remove(window) }
        // The limit belonged to the real window, and its number can name another one later.
        minimumSizes[window] = nil
    }

    private mutating func focusWindow(_ window: WindowID) {
        // The view follows the focus: a window that an app brings forward must be on screen.
        guard let (coord, display) = location(of: window) else { return }
        switchWorkspace(to: coord)
        topology.focused = display
        edit(coord, on: display) { workspace, _ in workspace.followFocus(to: window) }
    }

    private mutating func enterFullScreen(_ window: WindowID) {
        guard fullScreenSlots[window] == nil,
              let (coord, display) = location(of: window),
              let slot = grid.workspace(at: coord, on: display).fullScreenSlot(for: window, in: coord, on: display)
        else { return }
        edit(coord, on: display) { workspace, _ in _ = workspace.remove(window) }
        evacuatedDisplays[window] = nil
        fullScreenSlots[window] = slot
    }

    private mutating func exitFullScreen(_ window: WindowID) {
        guard location(of: window) == nil,
              let slot = fullScreenSlots.removeValue(forKey: window)
        else { return }
        let targetDisplay = topology.contains(slot.display) ? slot.display : topology.primary
        switchWorkspace(to: slot.workspace)
        topology.focused = targetDisplay
        let leaf = Node.window(window, id: nodeIDs.make())
        edit(slot.workspace, on: targetDisplay) { workspace, ids in workspace.insert(leaf, at: slot, ids: &ids) }
        if !topology.contains(slot.display) {
            evacuatedDisplays[window] = slot.display
        }
    }

    private mutating func recordMinimumSize(_ size: Size, for window: WindowID) {
        // Only for a window the model holds, so the map cannot grow from reports about
        // strangers. The newest report replaces the older one: an app can change its limit.
        guard location(of: window) != nil || fullScreenSlots[window] != nil else { return }
        let limit = size.raised(to: .smallestWindow)
        minimumSizes[window] = limit == .smallestWindow ? nil : limit
    }

    private mutating func insertNewWindow(_ window: WindowID, in coord: Coord, on display: DisplayID?) {
        // A window the model already holds (tiled, hidden, or in native full screen) is reported
        // twice by a fault of the platform layer; a second node for it would break every rule after.
        guard location(of: window) == nil, fullScreenSlots[window] == nil else { return }
        let targetDisplay = display.flatMap { topology.contains($0) ? $0 : nil } ?? focusedDisplay
        let leaf = Node.window(window, id: nodeIDs.make())
        edit(coord, on: targetDisplay) { workspace, ids in workspace.insert(leaf, ids: &ids) }
    }

    private mutating func editCurrent(_ body: (inout Workspace, inout NodeIDSource) -> Void) {
        edit(currentCoord, on: focusedDisplay, body)
    }

    /// Every change to a display's tiling tree goes through here, keeping the two grid rules:
    /// a display entry exists in a cell only while it holds a window, and a workspace cell exists
    /// only while it holds a window on some display or is `currentCoord`.
    private mutating func edit(
        _ coord: Coord,
        on display: DisplayID,
        _ body: (inout Workspace, inout NodeIDSource) -> Void
    ) {
        var cell = grid.cell(at: coord)
        var workspace = cell.tree(for: display)
        body(&workspace, &nodeIDs)
        cell.displays[display] = workspace.root == nil ? nil : workspace
        grid.cells[coord] = cell.isEmpty && coord != currentCoord ? nil : cell
    }

    /// Switches all connected displays simultaneously to `coord`, landing focus on an occupied
    /// display when `focusedDisplay` is empty on `coord`.
    private mutating func show(_ coord: Coord) {
        guard coord != currentCoord else { return }
        switchWorkspace(to: coord)
        focusOccupiedDisplayIfNeeded()
    }

    /// Moves `currentCoord` to `coord`, materializing `coord` and pruning an emptied previous cell.
    private mutating func switchWorkspace(to coord: Coord) {
        let previous = currentCoord
        guard coord != previous else { return }
        currentCoord = coord
        if grid.cells[coord] == nil {
            grid.cells[coord] = WorkspaceCell()
        }
        if grid.cells[previous]?.isEmpty == true {
            grid.cells[previous] = nil
        }
    }

    /// When `focusedDisplay` has no windows on `currentCoord`, focuses an occupied connected
    /// display (preferring `primaryDisplay`, then spatial order) so keyboard focus lands on a
    /// real window. Keeps `focusedDisplay` unchanged when every display is empty.
    private mutating func focusOccupiedDisplayIfNeeded() {
        guard currentWorkspace.root == nil else { return }
        let cell = grid.cell(at: currentCoord)
        if cell.displays[topology.primary] != nil {
            topology.focused = topology.primary
            return
        }
        if let candidate = topology.spatiallyOrdered.first(where: { cell.displays[$0.id] != nil }) {
            topology.focused = candidate.id
        }
    }

    /// Reconciles connected displays via `DisplayTopology`, evacuating vanished displays onto the
    /// primary display in each workspace and restoring evacuated windows onto reconnected displays.
    private mutating func updateDisplays(_ incomingScreens: [DisplayScreen]) {
        let previousFocusedDisplay = topology.focused
        let previousFocusedWindow = currentWorkspace.focusedWindow
        guard let delta = topology.reconcile(incomingScreens) else { return }

        if !delta.disconnected.isEmpty {
            evacuateDisconnectedDisplays(
                delta.disconnected,
                previousFocusedDisplay: previousFocusedDisplay,
                previousFocusedWindow: previousFocusedWindow
            )
        }
        if !delta.connected.isEmpty {
            restoreEvacuatedDisplays(Set(delta.connected))
        }
        if grid.cells[currentCoord] == nil {
            grid.cells[currentCoord] = WorkspaceCell()
        }
        if !delta.disconnected.isEmpty || !delta.connected.isEmpty {
            focusOccupiedDisplayIfNeeded()
        }
    }

    private mutating func evacuateDisconnectedDisplays(
        _ disconnected: [DisplayID],
        previousFocusedDisplay: DisplayID,
        previousFocusedWindow: WindowID?
    ) {
        let fallback = topology.primary
        let disconnectedSet = Set(disconnected)
        let coords = grid.cells.keys.sorted { ($0.y, $0.x) < ($1.y, $1.x) }

        for coord in coords {
            guard var cell = grid.cells[coord] else { continue }
            var targetTree = cell.tree(for: fallback)
            let hadFallbackWindows = targetTree.root != nil
            let previousFallbackFocus = targetTree.focusedWindow
            var evacuatedAny = false

            for lostDisplay in disconnected {
                guard let lostTree = cell.displays.removeValue(forKey: lostDisplay) else { continue }
                for leaf in lostTree.leafNodes {
                    targetTree.insert(leaf, ids: &nodeIDs)
                    if let window = leaf.window, evacuatedDisplays[window] == nil {
                        evacuatedDisplays[window] = lostDisplay
                    }
                    evacuatedAny = true
                }
            }
            guard evacuatedAny else { continue }

            if coord == currentCoord,
               disconnectedSet.contains(previousFocusedDisplay),
               let wanted = previousFocusedWindow,
               targetTree.root?.path(toWindow: wanted) != nil
            {
                targetTree.followFocus(to: wanted)
            } else if hadFallbackWindows,
                      let kept = previousFallbackFocus,
                      targetTree.root?.path(toWindow: kept) != nil
            {
                targetTree.followFocus(to: kept)
            }
            cell.displays[fallback] = targetTree
            grid.cells[coord] = cell
        }
    }

    private mutating func restoreEvacuatedDisplays(_ connected: Set<DisplayID>) {
        let coords = grid.cells.keys.sorted { ($0.y, $0.x) < ($1.y, $1.x) }
        for coord in coords {
            guard var cell = grid.cells[coord] else { continue }
            var changed = false
            for sourceDisplay in cell.displays.keys.sorted() {
                for window in cell.tree(for: sourceDisplay).windows {
                    guard let remembered = evacuatedDisplays[window], connected.contains(remembered) else { continue }
                    evacuatedDisplays[window] = nil
                    guard sourceDisplay != remembered else { continue }
                    var sourceTree = cell.tree(for: sourceDisplay)
                    guard let leaf = sourceTree.remove(window) else { continue }
                    cell.displays[sourceDisplay] = sourceTree.root == nil ? nil : sourceTree
                    var targetTree = cell.tree(for: remembered)
                    targetTree.insert(leaf, ids: &nodeIDs)
                    cell.displays[remembered] = targetTree
                    changed = true
                }
            }
            if changed {
                grid.cells[coord] = cell.isEmpty && coord != currentCoord ? nil : cell
            }
        }
    }

    /// The focused window goes to another workspace on the same display while the user stays here.
    /// The window keeps its node and display assignment, takes the focus there, and is hidden until
    /// the user goes to that workspace.
    private mutating func sendFocused(to coord: Coord) {
        guard coord != currentCoord, let window = currentWorkspace.focusedWindow else { return }
        var sent: Node?
        editCurrent { workspace, _ in sent = workspace.remove(window) }
        guard let sent else { return }
        edit(coord, on: focusedDisplay) { workspace, ids in workspace.insert(sent, ids: &ids) }
    }
}
