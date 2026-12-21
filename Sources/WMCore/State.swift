// The whole window manager state as one value. The platform layer only produces inputs and applies
// effects, so every layout rule can be checked by `wm-sim` with no real window and no permission.
//
// Pure leaf primitives live in `WMTypes.swift`; this file owns the multi-display grid state,
// shared state-level helpers, and reducer message algebra. `reduce` in `Reducer.swift` is the only
// code that moves a state forward, and `layout` in `Layout.swift` is the only code that makes frames.

/// All per-display tiling trees belonging to one cell of the 2D workspace grid.
///
/// Only connected displays that currently hold at least one window have an entry here, keeping
/// empty monitors and sparse workspaces free of stale entries.
public struct WorkspaceCell: Equatable, Sendable {
    public internal(set) var displays: [DisplayID: Workspace]

    init(displays: [DisplayID: Workspace] = [:]) {
        self.displays = displays
    }

    public var isEmpty: Bool {
        displays.isEmpty
    }

    /// Returns the tiling tree for `display`, or an empty tree when `display` holds no window here.
    public func tree(for display: DisplayID) -> Workspace {
        displays[display] ?? Workspace()
    }

    /// Every window in this workspace across all displays, ordered by display ID then layout order.
    public var windows: [WindowID] {
        displays.keys.sorted().flatMap { displays[$0]?.windows ?? [] }
    }
}

/// The workspaces on an endless 2D grid. A workspace cell exists only while it holds a window on
/// some connected display or is the synced active workspace, so walking empty cells leaves nothing
/// behind.
public struct Grid: Equatable, Sendable {
    public internal(set) var cells: [Coord: WorkspaceCell]

    init(cells: [Coord: WorkspaceCell] = [.origin: WorkspaceCell()]) {
        self.cells = cells
    }

    /// Returns the workspace cell at `coord`, or an empty cell when that coordinate holds no window.
    public func cell(at coord: Coord) -> WorkspaceCell {
        cells[coord] ?? WorkspaceCell()
    }

    /// Returns the tiling tree for `display` inside `coord`, or an empty tree when unoccupied.
    public func workspace(at coord: Coord, on display: DisplayID) -> Workspace {
        cells[coord]?.tree(for: display) ?? Workspace()
    }

    /// Updates `display`'s tiling tree in `coord`, pruning empty display entries and empty
    /// inactive cells so every mutation preserves both grid invariants automatically.
    /// Set `keepEmptyCell` only when `coord == currentCoord` so emptying the active workspace never
    /// deletes it.
    mutating func edit(
        _ coord: Coord,
        on display: DisplayID,
        keepEmptyCell: Bool,
        _ body: (inout Workspace) -> Void
    ) {
        var cell = cell(at: coord)
        var workspace = cell.tree(for: display)
        body(&workspace)
        cell.displays[display] = workspace.root == nil ? nil : workspace
        cells[coord] = cell.isEmpty && !keepEmptyCell ? nil : cell
    }

    /// Detaches and returns `display`'s tree from `coord`, preserving the grid pruning invariant.
    mutating func takeDisplay(_ display: DisplayID, at coord: Coord, keepEmptyCell: Bool) -> Workspace? {
        guard var cell = cells[coord], let removed = cell.displays.removeValue(forKey: display) else { return nil }
        cells[coord] = cell.isEmpty && !keepEmptyCell ? nil : cell
        return removed
    }
}

/// Everything the window manager knows. `reduce` is the only way to get a next one.
public struct WMState: Equatable, Sendable {
    public internal(set) var grid: Grid
    /// Single active workspace coordinate synchronized across all connected displays.
    public internal(set) var currentCoord: Coord
    /// Single source of truth for connected displays, primary monitor, and focused monitor.
    var topology: DisplayTopology
    /// Remembered original display for windows evacuated from a disconnected secondary display onto
    /// the primary monitor, so reconnecting that display restores them cleanly.
    var evacuatedDisplays: [WindowID: DisplayID]
    /// Windows that lived on `primaryDisplay` while it was a secondary display before the former
    /// Main Display disconnected. Kept on `primaryDisplay` when a Main Display connects or takes
    /// back the primary role, while all other windows migrate with the Main Display layout.
    var promotedSecondary: Set<WindowID>
    /// Saved workspace and display slots for windows temporarily in macOS native full screen.
    var fullScreenSlots: [WindowID: FullScreenSlot]
    public internal(set) var gaps: Gaps
    public internal(set) var nodeIDs: NodeIDSource
    /// The smallest size each window is known to accept, for the windows that refused a smaller
    /// frame. A window with no entry has `Size.smallestWindow`. Kept beside the grid and not in a
    /// node, because a size limit belongs to the real window and stays with it on every workspace.
    public internal(set) var minimumSizes: [WindowID: Size]

    /// The starting state on one display: one empty workspace at `(0, 0)`. `screen` must be usable
    /// (see `Rect.isUsable`); the layout gives no frame on a screen that is not.
    public init(screen: Rect, gaps: Gaps = .none) {
        self.init(topology: DisplayTopology(screen: screen), gaps: gaps)
    }

    /// The starting state across one or more connected displays, all synchronized on workspace
    /// `(0, 0)` and focusing the primary (first) display. Returns nil when `screens` contains no
    /// usable display rectangle.
    public init?(displays screens: [DisplayScreen], gaps: Gaps = .none) {
        guard let topology = DisplayTopology(screens: screens) else { return nil }
        self.init(topology: topology, gaps: gaps)
    }

    private init(topology: DisplayTopology, gaps: Gaps) {
        grid = Grid()
        currentCoord = .origin
        self.topology = topology
        evacuatedDisplays = [:]
        promotedSecondary = []
        fullScreenSlots = [:]
        self.gaps = gaps
        nodeIDs = NodeIDSource()
        minimumSizes = [:]
    }

    /// The tiling area of `focusedDisplay`.
    public var screen: Rect {
        topology.focusedScreen
    }

    /// The tiling tree currently shown on `focusedDisplay` inside `currentCoord`.
    public var currentWorkspace: Workspace {
        grid.workspace(at: currentCoord, on: focusedDisplay)
    }

    /// The tiling tree for `display` inside `coord`, or an empty tree when unoccupied.
    public func workspace(at coord: Coord, on display: DisplayID) -> Workspace {
        grid.workspace(at: coord, on: display)
    }

    /// The display targeted by tiling commands, focus/move display, and default window creation.
    public var focusedDisplay: DisplayID {
        topology.focused
    }

    /// The primary connected display, used as fallback when another display disconnects.
    public var primaryDisplay: DisplayID {
        topology.primary
    }

    /// Connected displays sorted by identifier for deterministic layout, reporting, and checking.
    public var orderedDisplays: [DisplayScreen] {
        topology.ordered
    }

    /// Connected displays in primary-first order matching macOS `NSScreen.screens`.
    public var primaryFirstDisplays: [DisplayScreen] {
        topology.primaryFirst
    }

    /// Managed windows currently in macOS native full screen, sorted by window ID.
    public var fullScreenWindows: [WindowID] {
        fullScreenSlots.keys.sorted()
    }

    /// Deterministic ordering of every window held in the model (workspace trees first in
    /// `(coord, display, layout)` order, then native full-screen slots in window ID order).
    public var orderedWindows: [WindowID] {
        var ordered: [WindowID] = []
        var seen: Set<WindowID> = []
        for coord in grid.cells.keys.sorted() {
            guard let cell = grid.cells[coord] else { continue }
            for displayID in cell.displays.keys.sorted() {
                for windowID in cell.tree(for: displayID).windows where seen.insert(windowID).inserted {
                    ordered.append(windowID)
                }
            }
        }
        for windowID in fullScreenWindows where seen.insert(windowID).inserted {
            ordered.append(windowID)
        }
        return ordered
    }

    /// True when `window` currently has a saved native full-screen slot in the model.
    public func isFullScreen(_ window: WindowID) -> Bool {
        fullScreenSlots[window] != nil
    }

    /// The workspace coordinate saved for `window` while it is in macOS native full screen, or nil.
    public func fullScreenWorkspace(of window: WindowID) -> Coord? {
        fullScreenSlots[window]?.workspace
    }

    /// The display identifier saved for `window` while it is in macOS native full screen, or nil.
    public func fullScreenDisplay(of window: WindowID) -> DisplayID? {
        fullScreenSlots[window]?.display
    }

    /// The smallest size the layout gives `window` while there is room.
    public func minimumSize(of window: WindowID) -> Size {
        minimumSizes[window] ?? .smallestWindow
    }

    /// Synced active grid cell and focused display's zoom depth for UI indicators.
    public var workspaceSummary: WorkspaceSummary {
        WorkspaceSummary(coord: currentCoord, zoomDepth: currentWorkspace.zoomDepth)
    }

    /// The workspace coordinate and connected display currently holding `window`, or nil when
    /// the model does not hold `window` in any tree.
    public func location(of window: WindowID) -> (coord: Coord, display: DisplayID)? {
        for (coord, cell) in grid.cells {
            for (display, workspace) in cell.displays where workspace.root?.path(toWindow: window) != nil {
                return (coord, display)
            }
        }
        return nil
    }

    /// The connected display currently holding `window`, or nil when the model does not manage it.
    public func displayID(of window: WindowID) -> DisplayID? {
        location(of: window)?.display
    }

    /// Picks the best managed window from `candidates` for an app-level focus jump (such as
    /// choosing a running app in App Search): prefers the focused display on `currentCoord`, then
    /// another connected display on `currentCoord`, then an inactive workspace, breaking ties
    /// deterministically.
    public func preferredWindow(among candidates: Set<WindowID>) -> WindowID? {
        guard !candidates.isEmpty else { return nil }
        var best: (tier: Int, coord: Coord, display: DisplayID, id: WindowID)?
        for (coord, cell) in grid.cells {
            let isCurrentWorkspace = coord == currentCoord
            for (display, workspace) in cell.displays {
                let isFocusedDisplay = display == focusedDisplay
                let focused = workspace.focusedWindow
                let visible: Set<WindowID> = isCurrentWorkspace ? Set(workspace.visibleWindows) : []
                for id in workspace.windows where candidates.contains(id) {
                    let tier = Self.preferenceTier(
                        id: id,
                        isCurrentWorkspace: isCurrentWorkspace,
                        isFocusedDisplay: isFocusedDisplay,
                        focused: focused,
                        visible: visible
                    )
                    let rank = (tier: tier, coord: coord, display: display, id: id)
                    if best.map({ rank < $0 }) ?? true {
                        best = rank
                    }
                }
            }
        }
        return best?.id
    }

    /// Resolves where a newly created window opens under workspace-first app rule placement:
    /// keeps the window in `currentCoord` when unpinned, already targeting `currentCoord`, or when
    /// `currentCoord` already holds a managed sibling matching `isSameAppWindow` (across all
    /// connected displays, zoomed views, and native full-screen slots); otherwise falls back to
    /// `ruleWorkspace`.
    ///
    /// Mirrors `preferredWindow(among:)` by keeping bundle identifiers, process IDs, and config
    /// tables out of `WMState`, and queries `isSameAppWindow` lazily only for windows currently
    /// occupying `currentCoord` so callers avoid full-desktop scans and set allocations.
    public func placementWorkspace(
        ruleWorkspace: Coord?,
        isSameAppWindow: (WindowID) -> Bool
    ) -> Coord {
        guard let ruleWorkspace, ruleWorkspace != currentCoord else {
            return currentCoord
        }
        return containsWindow(on: currentCoord, where: isSameAppWindow) ? currentCoord : ruleWorkspace
    }

    /// When `focusedDisplay` has no windows on `currentCoord`, focuses an occupied connected
    /// display (preferring `primaryDisplay`, then spatial order) so keyboard focus lands on a
    /// real window. Keeps `focusedDisplay` unchanged when every display is empty.
    mutating func focusOccupiedDisplayIfNeeded() {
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

    /// Writes `workspace` into `(coord, display)` while enforcing both grid pruning invariants.
    mutating func storeWorkspace(_ workspace: Workspace, at coord: Coord, on display: DisplayID) {
        grid.edit(coord, on: display, keepEmptyCell: coord == currentCoord) { target in
            target = workspace
        }
    }

    /// Checks both tiling trees and `fullScreenSlots` because a native full-screen sibling has
    /// temporarily left its tree while still anchoring its app to `coord`.
    private func containsWindow(on coord: Coord, where predicate: (WindowID) -> Bool) -> Bool {
        if let cell = grid.cells[coord],
           cell.displays.values.contains(where: { $0.root?.containsWindow(where: predicate) == true })
        {
            return true
        }
        return fullScreenSlots.contains { $0.value.workspace == coord && predicate($0.key) }
    }

    /// Assigns total rank `0...7`: active workspace on focused display (`0...2`) beats other active
    /// displays (`3...5`), ordering focused, visible, then zoomed-out hidden; inactive workspaces
    /// have no visible windows and distinguish only focused (`6`) from non-focused (`7`).
    private static func preferenceTier(
        id: WindowID,
        isCurrentWorkspace: Bool,
        isFocusedDisplay: Bool,
        focused: WindowID?,
        visible: Set<WindowID>
    ) -> Int {
        if isCurrentWorkspace, isFocusedDisplay {
            return id == focused ? 0 : (visible.contains(id) ? 1 : 2)
        }
        if isCurrentWorkspace {
            return id == focused ? 3 : (visible.contains(id) ? 4 : 5)
        }
        return id == focused ? 6 : 7
    }
}

/// What the user asks for with a key or a gesture.
///
/// `reloadConfig` lives in `BindingAction` (`Bindings.swift`) instead of here so `reduce` stays
/// pure, and floating apps (`[[rules]]` `float = true` in `AppRules.swift`) are excluded before
/// events enter `WMCore`, keeping the model free of inert commands.
public enum Command: Equatable, Sendable {
    /// Give the focus to the nearest window in a direction, inside the zoomed view.
    case focus(Direction)
    /// Move focus to another connected display (spatially or cyclic next/prev).
    case focusDisplay(DisplayTarget)
    /// Move the focused window one step in a direction through the tree.
    case move(Direction)
    /// Move the focused window onto another connected display in the synced active workspace.
    case moveToDisplay(DisplayTarget)
    /// Put the focused window in its own split, so the next window opens beside it on that axis.
    case split(Axis)
    /// Grow the focused window toward a direction by a part of its split (negative shrinks it).
    case resize(Direction, amount: Double)
    /// Narrow `viewRoot` one split level toward focus so a subtree fills the display.
    case zoomIn
    /// Widen `viewRoot` one split level toward `root`, revealing hidden siblings.
    case zoomOut
    /// Shift all connected displays together by one adjacent cell on the 2D workspace grid.
    case gridMove(Direction)
    /// Switch all connected displays together to the workspace at `coord`.
    case gotoWorkspace(Coord)
    /// Relocate the focused window to `coord` on the same display while staying on `currentCoord`.
    case sendToWorkspace(Coord)

    /// True when the command reshapes workspace trees, weights, zoom, or window placement so
    /// deferred startup arrivals merge around the user's change instead of replaying over it.
    public var mutatesLayout: Bool {
        switch self {
        case .focus, .focusDisplay, .gotoWorkspace, .gridMove: false
        case .move, .moveToDisplay, .split, .resize, .zoomIn, .zoomOut, .sendToWorkspace: true
        }
    }
}

/// What the platform layer saw happen to real windows and displays.
public enum WindowEvent: Equatable, Sendable {
    /// A new window opened in `workspace` (nil uses `currentCoord`) on `display` (nil or a
    /// disconnected display falls back to `focusedDisplay`).
    case created(WindowID, workspace: Coord? = nil, display: DisplayID? = nil)
    /// A tiled window was dragged by the user onto another connected display in `currentCoord`.
    case movedToDisplay(WindowID, DisplayID)
    /// A managed window closed or became unmanaged, dropping its tree or full-screen entry and any
    /// cached minimum size before the OS can reuse its `WindowID`.
    case destroyed(WindowID)
    /// The system gave the focus to a window without being asked, for example after a click.
    case focused(WindowID)
    /// Single-display or focused-display resolution/work-area update.
    case displayChanged(Rect)
    /// Complete list of currently connected displays (primary first) after connect, disconnect, or resize.
    case displaysChanged([DisplayScreen])
    /// A managed window entered macOS native full screen and temporarily left the tiling tree.
    case enteredFullScreen(WindowID)
    /// A window exited macOS native full screen and returns to its remembered workspace and display slot.
    case exitedFullScreen(WindowID)
    /// A real window took a larger frame than the layout gave it: it accepts nothing below this
    /// size. The layout then gives it that much and lets its neighbors take the difference.
    case minimumSize(WindowID, Size)
    /// Gaps updated after a live config reload; the current layout recalculates with the new space.
    case gapsChanged(Gaps)
}

/// Unified reducer message combining user commands and observed platform events under one total
/// ordering and effect-diffing path.
public enum Input: Equatable, Sendable {
    case command(Command)
    case event(WindowEvent)
}

/// One thing the platform layer must do to a real window to match the new state.
public enum Effect: Equatable, Sendable {
    /// Move and resize a visible window to its computed tiling frame.
    case setFrame(WindowID, Rect)
    /// Hide a window that left every connected display's active view (inactive workspace or zoomed out).
    case hide(WindowID)
    /// Bring the model's focused window forward; suppressed when the system just reported that focus.
    case raiseAndFocus(WindowID)
}
