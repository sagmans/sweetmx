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
        case let .created(window, workspace, display):
            insertNewWindow(window, in: workspace ?? currentCoord, on: display)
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
        guard let targetDisplay = topology.targetDisplay(for: target) else { return }
        topology.focus(targetDisplay)
    }

    private mutating func moveFocusedToDisplay(_ target: DisplayTarget) {
        guard let targetDisplay = topology.targetDisplay(for: target),
              let window = currentWorkspace.focusedWindow,
              relocateWindow(window, from: (currentCoord, focusedDisplay), to: (currentCoord, targetDisplay)) else { return }
        evacuatedDisplays[window] = nil
        topology.focus(targetDisplay)
    }

    /// Reassigns a user-dragged tiled window to `targetDisplay` inside `currentCoord`.
    ///
    /// Preserves model focus when an unfocused background window is dragged so passive settling
    /// never emits an unapplied focus change that desynchronizes model focus from macOS.
    private mutating func moveWindow(_ window: WindowID, toDisplay targetDisplay: DisplayID) {
        guard topology.contains(targetDisplay),
              let (coord, sourceDisplay) = location(of: window),
              coord == currentCoord,
              sourceDisplay != targetDisplay,
              grid.workspace(at: coord, on: sourceDisplay).visibleWindows.contains(window)
        else { return }
        let wasFocused = sourceDisplay == focusedDisplay && currentWorkspace.focusedWindow == window
        guard relocateWindow(
            window,
            from: (coord, sourceDisplay),
            to: (coord, targetDisplay),
            preserveTargetFocus: !wasFocused
        ) else { return }
        evacuatedDisplays[window] = nil
        if wasFocused {
            topology.focus(targetDisplay)
        }
    }

    /// Canonical window relocation primitive built on `edit(_:on:_:)` so every cross-workspace and
    /// cross-display transfer preserves node IDs and enforces both grid pruning invariants.
    @discardableResult
    private mutating func relocateWindow(
        _ window: WindowID,
        from source: (coord: Coord, display: DisplayID),
        to target: (coord: Coord, display: DisplayID),
        preserveTargetFocus: Bool = false
    ) -> Bool {
        var moved: Node?
        edit(source.coord, on: source.display) { workspace, _ in moved = workspace.remove(window) }
        guard let moved else { return false }
        edit(target.coord, on: target.display) { workspace, ids in
            let previousFocus = preserveTargetFocus ? workspace.focusedWindow : nil
            workspace.insert(moved, ids: &ids)
            if let previousFocus {
                workspace.followFocus(to: previousFocus)
            }
        }
        return true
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
        topology.focus(display)
        edit(coord, on: display) { workspace, _ in workspace.followFocus(to: window) }
    }

    private mutating func enterFullScreen(_ window: WindowID) {
        guard fullScreenSlots[window] == nil,
              let (coord, display) = location(of: window),
              let slotLocation = grid.workspace(at: coord, on: display).fullScreenLocation(for: window)
        else { return }
        edit(coord, on: display) { workspace, _ in _ = workspace.remove(window) }
        evacuatedDisplays[window] = nil
        fullScreenSlots[window] = FullScreenSlot(workspace: coord, display: display, location: slotLocation)
    }

    private mutating func exitFullScreen(_ window: WindowID) {
        guard location(of: window) == nil,
              let slot = fullScreenSlots.removeValue(forKey: window)
        else { return }
        let targetDisplay = topology.contains(slot.display) ? slot.display : topology.primary
        switchWorkspace(to: slot.workspace)
        topology.focus(targetDisplay)
        let leaf = Node.window(window, id: nodeIDs.make())
        edit(slot.workspace, on: targetDisplay) { workspace, ids in workspace.insert(leaf, at: slot.location, ids: &ids) }
        if targetDisplay != slot.display {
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

    /// Every change to a display's tiling tree routes through `Grid.edit`, keeping both grid rules:
    /// a display entry exists in a cell only while it holds a window, and a workspace cell exists
    /// only while it holds a window on some display or is `currentCoord`.
    private mutating func edit(
        _ coord: Coord,
        on display: DisplayID,
        _ body: (inout Workspace, inout NodeIDSource) -> Void
    ) {
        grid.edit(coord, on: display, keepEmptyCell: coord == currentCoord) { workspace in
            body(&workspace, &nodeIDs)
        }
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
            topology.focus(topology.primary)
            return
        }
        if let candidate = topology.spatiallyOrdered.first(where: { cell.displays[$0.id] != nil }) {
            topology.focus(candidate.id)
        }
    }

    /// Reconciles connected displays via `DisplayTopology`, evacuating vanished displays onto the
    /// primary display in each workspace, restoring evacuated windows onto reconnected displays,
    /// and keeping focus on `previousFocusedWindow` so reconnect never desyncs model focus from macOS.
    private mutating func updateDisplays(_ incomingScreens: [DisplayScreen]) {
        let previousFocusedWindow = currentWorkspace.focusedWindow
        guard let delta = topology.reconcile(incomingScreens) else { return }

        if !delta.disconnected.isEmpty {
            evacuateDisconnectedDisplays(delta.disconnected)
        }
        if !delta.connected.isEmpty {
            restoreEvacuatedDisplays(Set(delta.connected))
        }
        if let wanted = previousFocusedWindow,
           let (coord, display) = location(of: wanted),
           coord == currentCoord
        {
            topology.focus(display)
            edit(coord, on: display) { workspace, _ in workspace.followFocus(to: wanted) }
        } else if !delta.disconnected.isEmpty || !delta.connected.isEmpty {
            focusOccupiedDisplayIfNeeded()
        }
    }

    private mutating func evacuateDisconnectedDisplays(_ disconnected: [DisplayID]) {
        let fallback = topology.primary
        for coord in grid.cells.keys.sorted() {
            var detached: [(display: DisplayID, leaves: [Node])] = []
            for lostDisplay in disconnected {
                if let lostTree = grid.takeDisplay(lostDisplay, at: coord, keepEmptyCell: true) {
                    detached.append((lostDisplay, lostTree.leafNodes))
                }
            }
            guard !detached.isEmpty else { continue }
            edit(coord, on: fallback) { targetTree, ids in
                let previousFocus = targetTree.focusedWindow
                for entry in detached {
                    for leaf in entry.leaves {
                        targetTree.insert(leaf, ids: &ids)
                    }
                }
                if let previousFocus {
                    targetTree.followFocus(to: previousFocus)
                }
            }
            for entry in detached {
                for leaf in entry.leaves {
                    guard let window = leaf.window else { continue }
                    if evacuatedDisplays[window] == fallback {
                        evacuatedDisplays[window] = nil
                    } else if evacuatedDisplays[window] == nil {
                        evacuatedDisplays[window] = entry.display
                    }
                }
            }
        }
    }

    private mutating func restoreEvacuatedDisplays(_ connected: Set<DisplayID>) {
        guard !evacuatedDisplays.isEmpty else { return }
        for coord in grid.cells.keys.sorted() {
            guard let cell = grid.cells[coord] else { continue }
            for sourceDisplay in cell.displays.keys.sorted() {
                for window in cell.tree(for: sourceDisplay).windows {
                    guard let remembered = evacuatedDisplays[window], connected.contains(remembered) else { continue }
                    evacuatedDisplays[window] = nil
                    relocateWindow(window, from: (coord, sourceDisplay), to: (coord, remembered))
                }
            }
        }
    }

    /// The focused window goes to another workspace on the same display while the user stays here.
    /// The window keeps its node and display assignment, takes the focus there, and is hidden until
    /// the user goes to that workspace.
    private mutating func sendFocused(to coord: Coord) {
        guard coord != currentCoord, let window = currentWorkspace.focusedWindow else { return }
        relocateWindow(window, from: (currentCoord, focusedDisplay), to: (coord, focusedDisplay))
    }
}
