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
        case let .move(direction): editCurrent { workspace, ids in workspace.moveFocused(direction, ids: &ids) }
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
            insertNewWindow(window, in: currentCoord)
        case let .createdInWorkspace(window, coord):
            insertNewWindow(window, in: coord)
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

    private mutating func destroyWindow(_ window: WindowID) {
        if fullScreenSlots.removeValue(forKey: window) != nil {
            minimumSizes[window] = nil
            return
        }
        guard let coord = workspaceCoord(of: window) else { return }
        edit(coord) { workspace, _ in _ = workspace.remove(window) }
        // The limit belonged to the real window, and its number can name another one later.
        minimumSizes[window] = nil
    }

    private mutating func focusWindow(_ window: WindowID) {
        // The view follows the focus: a window that an app brings forward must be on screen.
        guard let coord = workspaceCoord(of: window) else { return }
        show(coord)
        edit(coord) { workspace, _ in workspace.followFocus(to: window) }
    }

    private mutating func enterFullScreen(_ window: WindowID) {
        guard fullScreenSlots[window] == nil,
              let coord = workspaceCoord(of: window),
              let slot = grid.cells[coord]?.fullScreenSlot(for: window, in: coord)
        else { return }
        edit(coord) { workspace, _ in _ = workspace.remove(window) }
        fullScreenSlots[window] = slot
    }

    private mutating func exitFullScreen(_ window: WindowID) {
        guard workspaceCoord(of: window) == nil,
              let slot = fullScreenSlots.removeValue(forKey: window)
        else { return }
        show(slot.workspace)
        let leaf = Node.window(window, id: nodeIDs.make())
        edit(slot.workspace) { workspace, ids in workspace.insert(leaf, at: slot, ids: &ids) }
    }

    private mutating func recordMinimumSize(_ size: Size, for window: WindowID) {
        // Only for a window the model holds, so the map cannot grow from reports about
        // strangers. The newest report replaces the older one: an app can change its limit.
        guard workspaceCoord(of: window) != nil || fullScreenSlots[window] != nil else { return }
        let limit = size.raised(to: .smallestWindow)
        minimumSizes[window] = limit == .smallestWindow ? nil : limit
    }

    private mutating func insertNewWindow(_ window: WindowID, in coord: Coord) {
        // A window the model already holds (tiled, hidden, or in native full screen) is reported
        // twice by a fault of the platform layer; a second node for it would break every rule after.
        guard workspaceCoord(of: window) == nil, fullScreenSlots[window] == nil else { return }
        let leaf = Node.window(window, id: nodeIDs.make())
        edit(coord) { workspace, ids in workspace.insert(leaf, ids: &ids) }
    }

    private mutating func editCurrent(_ body: (inout Workspace, inout NodeIDSource) -> Void) {
        edit(currentCoord, body)
    }

    /// Every change to a workspace goes through here, so one place keeps the grid rule: a
    /// workspace exists only while it holds a window or is displayed on a connected monitor.
    private mutating func edit(_ coord: Coord, _ body: (inout Workspace, inout NodeIDSource) -> Void) {
        var workspace = grid.workspace(at: coord)
        body(&workspace, &nodeIDs)
        let isDisplayed = activeCoords.contains(coord)
        grid.cells[coord] = workspace.root == nil && !isDisplayed ? nil : workspace
    }

    /// Makes `coord` visible on the focused display, or focuses the display already showing it.
    /// An empty cell becomes an empty workspace on arrival, and an empty workspace is dropped when
    /// no display shows it, so the map never grows from walking.
    private mutating func show(_ coord: Coord) {
        guard let left = topology.show(coord) else { return }
        if grid.cells[coord] == nil {
            grid.cells[coord] = Workspace()
        }
        if !activeCoords.contains(left), grid.cells[left]?.root == nil {
            grid.cells[left] = nil
        }
    }

    /// Reconciles connected displays via `DisplayTopology`, materializing newly active empty cells
    /// and pruning empty inactive cells.
    private mutating func updateDisplays(_ incomingScreens: [DisplayScreen]) {
        guard let usedCoords = topology.reconcile(incomingScreens, isOccupied: { grid.cells[$0]?.root != nil }) else {
            return
        }
        for coord in usedCoords where grid.cells[coord] == nil {
            grid.cells[coord] = Workspace()
        }
        grid.cells = grid.cells.filter { coord, workspace in
            workspace.root != nil || usedCoords.contains(coord)
        }
    }

    /// The focused window goes to another workspace and the user stays here. The window keeps its
    /// node, takes the focus there, and is hidden until the user goes to that workspace.
    private mutating func sendFocused(to coord: Coord) {
        guard coord != currentCoord, let window = currentWorkspace.focusedWindow else { return }
        var sent: Node?
        editCurrent { workspace, _ in sent = workspace.remove(window) }
        guard let sent else { return }
        edit(coord) { workspace, ids in workspace.insert(sent, ids: &ids) }
    }
}
