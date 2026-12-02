// The whole window manager state as one value. The platform layer only produces inputs and applies
// effects, so every layout rule can be checked by `wm-sim` with no real window and no permission.
//
// The types are values with no behavior of their own; `reduce` in Reducer.swift is the only code
// that moves a state forward, and `layout` in Layout.swift is the only code that makes frames.

/// A real window, named by the number the window server gives it. The model never looks inside the
/// number; it only tells windows apart.
public struct WindowID: Hashable, Comparable, Sendable {
    public let rawValue: UInt32

    public init(_ rawValue: UInt32) {
        self.rawValue = rawValue
    }

    /// Ordered so that every list of windows the model returns has one stable order.
    public static func < (lhs: WindowID, rhs: WindowID) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

/// Names one node of a workspace tree. `viewRoot` and `focus` refer to nodes by this value, so they
/// stay valid while the tree around the node changes.
public struct NodeID: Hashable, Sendable {
    public let rawValue: UInt64

    public init(_ rawValue: UInt64) {
        self.rawValue = rawValue
    }
}

/// Hands out node names. It lives in the state, so the same inputs always give the same names and
/// a scenario gives the same output on every run. One source for all workspaces, because a window
/// keeps its node when it moves to another workspace.
public struct NodeIDSource: Equatable, Sendable {
    public private(set) var next: UInt64

    public init(next: UInt64 = 0) {
        self.next = next
    }

    /// Wraps instead of trapping: a model fault must never stop app search or the clipboard
    /// history, and 2^64 names cannot run out in practice.
    mutating func make() -> NodeID {
        defer { next &+= 1 }
        return NodeID(next)
    }
}

/// One side of a window, and so one way to go on the screen or across the grid.
public enum Direction: Sendable, CaseIterable {
    case left
    case right
    case up
    case down

    /// The split axis that this direction runs along.
    var axis: Axis {
        switch self {
        case .left, .right: .horizontal
        case .up, .down: .vertical
        }
    }

    /// +1 toward the later child of a split and the larger grid coordinate, -1 the other way.
    var step: Int {
        switch self {
        case .right, .down: 1
        case .left, .up: -1
        }
    }
}

/// How a split lines up its children: `horizontal` puts them side by side from left to right,
/// `vertical` stacks them from top to bottom.
public enum Axis: Sendable, CaseIterable {
    case horizontal
    case vertical

    /// The other axis. A split made inside another one uses it, so nested splits keep dividing
    /// the screen both ways instead of making thinner and thinner strips.
    var crossed: Axis {
        switch self {
        case .horizontal: .vertical
        case .vertical: .horizontal
        }
    }
}

/// A cell of the workspace grid. The grid is a sparse map, so it has no edge.
public struct Coord: Hashable, Sendable {
    public let x: Int
    public let y: Int

    public static let origin = Coord(x: 0, y: 0)

    public init(x: Int, y: Int) {
        self.x = x
        self.y = y
    }

    /// The next cell in a direction; `y` grows downward, as screen coordinates do. Nil at the end
    /// of `Int`, so a grid move there changes nothing instead of trapping.
    func neighbor(_ direction: Direction) -> Coord? {
        let (value, overflow) = switch direction.axis {
        case .horizontal: x.addingReportingOverflow(direction.step)
        case .vertical: y.addingReportingOverflow(direction.step)
        }
        guard !overflow else { return nil }
        return switch direction.axis {
        case .horizontal: Coord(x: value, y: y)
        case .vertical: Coord(x: x, y: value)
        }
    }
}

/// A rectangle in screen points with the origin at the top left and `y` growing downward, as the
/// Accessibility API reports window frames. Its own type so `WMCore` needs no graphics framework.
public struct Rect: Equatable, Sendable {
    public let x: Double
    public let y: Double
    public let width: Double
    public let height: Double

    public init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }

    public var maxX: Double {
        x + width
    }

    public var maxY: Double {
        y + height
    }

    public var area: Double {
        width * height
    }

    /// A display rectangle comes from outside the model, so it is checked before use: every edge
    /// where a display can be, and a real area. Anything else would turn into frames that no
    /// window can take.
    public var isUsable: Bool {
        [x, y, maxX, maxY].allSatisfy { abs($0) <= Rect.largestCoordinate } && width > 0 && height > 0
    }

    /// No display is this far from the origin, in points. A finite number above it is as wrong as
    /// one that is not finite, and sums of such numbers stop being numbers.
    static let largestCoordinate = 1e7

    /// True when the two rectangles share an area. Touching edges do not count, and neither does a
    /// rectangle with no area, so tiled frames never overlap.
    public func overlaps(_ other: Rect) -> Bool {
        min(maxX, other.maxX) - max(x, other.x) > 0 && min(maxY, other.maxY) - max(y, other.y) > 0
    }
}

/// A width and a height in points. Its own type, like `Rect`, so `WMCore` needs no graphics
/// framework.
public struct Size: Equatable, Sendable {
    public let width: Double
    public let height: Double

    public init(width: Double, height: Double) {
        self.width = width
        self.height = height
    }

    /// The smallest size the layout gives a window while the screen has room for it: enough for a
    /// title bar with its buttons and a strip of content. Without it a window deep in a tree gets
    /// a frame with no area, which no real window accepts.
    public static let smallestWindow = Size(width: 100, height: 60)

    /// The part of the size that lies along a split axis.
    func extent(along axis: Axis) -> Double {
        axis == .horizontal ? width : height
    }

    /// This size, raised to `floor` on each side. A side that is not a usable number takes the
    /// floor: sizes come from real windows, so one bad reading must not reach the layout.
    func raised(to floor: Size) -> Size {
        Size(width: Size.usable(width, floor: floor.width), height: Size.usable(height, floor: floor.height))
    }

    private static func usable(_ value: Double, floor: Double) -> Double {
        value.isFinite ? min(max(value, floor), Rect.largestCoordinate) : floor
    }
}

/// Space left free around and between tiled windows, in points.
public struct Gaps: Equatable, Sendable {
    /// Between two windows that share an edge.
    public let inner: Double
    /// Between a window and the edge of the screen.
    public let outer: Double

    public static let none = Gaps(inner: 0, outer: 0)

    /// Gaps will come from the config file, which is untrusted input. A value that is negative or
    /// not finite becomes no gap. A gap larger than a window is still a valid number; the layout
    /// keeps such a window on the screen with an empty frame.
    public init(inner: Double, outer: Double) {
        self.inner = Gaps.usable(inner)
        self.outer = Gaps.usable(outer)
    }

    /// A gap above this is larger than any display, so it means the same as this one, and the
    /// layout never has to add numbers too large to stay numbers.
    static let largest = Rect.largestCoordinate

    private static func usable(_ value: Double) -> Double {
        value.isFinite && value > 0 ? min(value, largest) : 0
    }
}

/// A container that divides its rectangle among its children along one axis.
public struct Split: Equatable, Sendable {
    /// The weight of a child in a fresh split. Only the ratio between weights matters.
    static let unitWeight = 1.0
    /// The smallest weight a child has after any edit, as a part of an equal share (the mean
    /// weight, which is one). It is measured against the whole split and not against the two neighbors: a floor
    /// that follows the pair lets two windows shrink in turn without end.
    static let minimumShare = 0.2

    /// One place in a split. The node and its weight are one value, so no edit can change the
    /// order of the nodes and leave their sizes behind, and a swapped window keeps its size.
    public struct Child: Equatable, Sendable {
        public internal(set) var node: Node
        /// The child's part of the split is its weight over the sum of all weights.
        public internal(set) var weight: Double
    }

    public internal(set) var axis: Axis
    public internal(set) var children: [Child]

    /// A fresh split: every node gets the same share.
    init(axis: Axis, nodes: [Node]) {
        self.axis = axis
        children = nodes.map { Child(node: $0, weight: Split.unitWeight) }
    }
}

/// One node of a workspace tree: a window, or a split that holds more nodes.
public struct Node: Equatable, Sendable {
    public enum Content: Equatable, Sendable {
        case window(WindowID)
        case split(Split)
    }

    public let id: NodeID
    public internal(set) var content: Content
}

/// One cell of the grid: a tree of splits and windows, and where the user is in it.
public struct Workspace: Equatable, Sendable {
    /// Nil while the workspace holds no window.
    public internal(set) var root: Node?
    /// The node that fills the screen. Zoom is this one field: it equals the root when the user has
    /// not zoomed in, and nodes outside it are hidden.
    public internal(set) var viewRoot: NodeID?
    /// The window node that has the focus. It is always inside `viewRoot`, so the focus is never
    /// on a hidden window.
    public internal(set) var focus: NodeID?

    init(root: Node? = nil, viewRoot: NodeID? = nil, focus: NodeID? = nil) {
        self.root = root
        self.viewRoot = viewRoot
        self.focus = focus
    }
}

/// The workspaces on an endless 2D grid. A workspace exists only while it holds a window or is the
/// current cell, so walking across empty cells leaves nothing behind.
public struct Grid: Equatable, Sendable {
    public internal(set) var cells: [Coord: Workspace]
    public internal(set) var current: Coord

    init(cells: [Coord: Workspace] = [.origin: Workspace()], current: Coord = .origin) {
        self.cells = cells
        self.current = current
    }

    /// The workspace on the screen. An empty one stands in if the map lost the current cell, so a
    /// reader never has to handle a missing workspace.
    public var currentWorkspace: Workspace {
        cells[current] ?? Workspace()
    }
}

/// Everything the window manager knows. `reduce` is the only way to get a next one.
public struct WMState: Equatable, Sendable {
    enum Limit {
        /// Caps remembered display-to-workspace assignments so repeated connect/disconnect churn
        /// never grows state unboundedly.
        static let rememberedDisplays = 16
    }

    public internal(set) var grid: Grid
    /// The tiling area of `focusedDisplay`. Kept synchronized with `displays[focusedDisplay]?.screen`
    /// so single-display callers and scenarios read it directly.
    public internal(set) var screen: Rect
    /// Every currently connected display and its active workspace coordinate. All displays hold
    /// distinct active coordinates.
    public internal(set) var displays: [DisplayID: DisplayState]
    /// The display targeted by grid moves, workspace jumps, and window-creation events.
    public internal(set) var focusedDisplay: DisplayID
    /// Most recent workspace shown on disconnected displays, in FIFO recency order.
    var rememberedDisplays: [RememberedDisplay]
    /// Saved workspace slots for windows temporarily in macOS native full screen.
    public internal(set) var fullScreenSlots: [WindowID: FullScreenSlot]
    public internal(set) var gaps: Gaps
    public internal(set) var nodeIDs: NodeIDSource
    /// The smallest size each window is known to accept, for the windows that refused a smaller
    /// frame. A window with no entry has `Size.smallestWindow`. Kept beside the grid and not in a
    /// node, because a size limit belongs to the real window and stays with it on every workspace.
    public internal(set) var minimumSizes: [WindowID: Size]

    /// The starting state on one display: one empty workspace at `(0, 0)`. `screen` must be usable
    /// (see `Rect.isUsable`); the layout gives no frame on a screen that is not.
    public init(screen: Rect, gaps: Gaps = .none) {
        grid = Grid()
        self.screen = screen
        displays = [.main: DisplayState(id: .main, screen: screen, current: .origin)]
        focusedDisplay = .main
        rememberedDisplays = []
        fullScreenSlots = [:]
        self.gaps = gaps
        nodeIDs = NodeIDSource()
        minimumSizes = [:]
    }

    /// The starting state across one or more connected displays, assigning distinct numbered row-0
    /// workspaces `(0, 0)`, `(1, 0)`, … in order and focusing the primary (first) display.
    public init(displays screens: [DisplayScreen], gaps: Gaps = .none) {
        let usable = WMState.uniqueUsableScreens(screens)
        let resolved = usable.isEmpty ? [DisplayScreen(id: .main, frame: Rect(x: 0, y: 0, width: 1, height: 1))] : usable
        var cells: [Coord: Workspace] = [:]
        var displayMap: [DisplayID: DisplayState] = [:]
        for (index, item) in resolved.enumerated() {
            let coord = Coord(x: index, y: 0)
            cells[coord] = Workspace()
            displayMap[item.id] = DisplayState(id: item.id, screen: item.frame, current: coord)
        }
        grid = Grid(cells: cells, current: .origin)
        screen = resolved[0].frame
        displays = displayMap
        focusedDisplay = resolved[0].id
        rememberedDisplays = []
        fullScreenSlots = [:]
        self.gaps = gaps
        nodeIDs = NodeIDSource()
        minimumSizes = [:]
    }

    /// Connected displays sorted by identifier for deterministic layout, reporting, and checking.
    public var orderedDisplays: [DisplayState] {
        displays.values.sorted { $0.id < $1.id }
    }

    /// Workspace coordinates currently displayed on any connected monitor.
    public var activeCoords: Set<Coord> {
        Set(displays.values.map(\.current))
    }

    /// The connected display currently showing `coord`, or nil when `coord` is hidden.
    public func display(showing coord: Coord) -> DisplayID? {
        orderedDisplays.first { $0.current == coord }?.id
    }

    /// The active workspace coordinate of `displayID`, or nil if that display is not connected.
    public func workspaceCoord(for displayID: DisplayID) -> Coord? {
        displays[displayID]?.current
    }

    /// The smallest size the layout gives `window` while there is room.
    public func minimumSize(of window: WindowID) -> Size {
        minimumSizes[window] ?? .smallestWindow
    }

    /// Current grid cell and zoom depth of the focused display for UI indicators.
    public var workspaceSummary: WorkspaceSummary {
        WorkspaceSummary(coord: grid.current, zoomDepth: grid.currentWorkspace.zoomDepth)
    }

    /// The grid cell currently holding `window`, or nil when the model does not manage it.
    public func workspaceCoord(of window: WindowID) -> Coord? {
        grid.cells.first { $0.value.root?.path(toWindow: window) != nil }?.key
    }

    /// Picks the best managed window from `candidates` for an app-level focus jump (such as
    /// choosing a running app in App Search): prefers the focused display's workspace, then another
    /// visible display's active workspace, then an inactive workspace, breaking ties cleanly.
    public func preferredWindow(among candidates: Set<WindowID>) -> WindowID? {
        guard !candidates.isEmpty else { return nil }
        let visibleCoords = activeCoords
        var best: (tier: Int, y: Int, x: Int, id: WindowID)?
        for (coord, workspace) in grid.cells {
            let isCurrent = coord == grid.current
            let isDisplayed = visibleCoords.contains(coord)
            let focused = workspace.focusedWindow
            let visible: Set<WindowID> = isDisplayed ? Set(workspace.visibleWindows) : []
            for id in workspace.windows where candidates.contains(id) {
                let tier = Self.preferenceTier(
                    id: id,
                    isCurrent: isCurrent,
                    isDisplayed: isDisplayed,
                    focused: focused,
                    visible: visible
                )
                let rank = (tier: tier, y: coord.y, x: coord.x, id: id)
                if best.map({ rank < $0 }) ?? true {
                    best = rank
                }
            }
        }
        return best?.id
    }

    private static func preferenceTier(
        id: WindowID,
        isCurrent: Bool,
        isDisplayed: Bool,
        focused: WindowID?,
        visible: Set<WindowID>
    ) -> Int {
        if isCurrent {
            return id == focused ? 0 : (visible.contains(id) ? 1 : 2)
        }
        if isDisplayed {
            return id == focused ? 3 : (visible.contains(id) ? 4 : 5)
        }
        return id == focused ? 6 : 7
    }

    /// Keeps only usable display rectangles, preserving primary-first order and deduplicating IDs.
    static func uniqueUsableScreens(_ screens: [DisplayScreen]) -> [DisplayScreen] {
        var seen: Set<DisplayID> = []
        var result: [DisplayScreen] = []
        for item in screens where item.frame.isUsable && seen.insert(item.id).inserted {
            result.append(item)
        }
        return result
    }
}

/// Compact description of the active grid cell and zoom depth passed from the engine to UI views.
public struct WorkspaceSummary: Equatable, Sendable {
    public let coord: Coord
    public let zoomDepth: Int

    public init(coord: Coord, zoomDepth: Int) {
        self.coord = coord
        self.zoomDepth = max(0, zoomDepth)
    }
}

/// What the user asks for with a key or a gesture.
///
/// `toggleFloat` and `reloadConfig` are not here yet on purpose: a floating window and a config
/// have no meaning in the model until real windows and the config loader exist, and a command that
/// does nothing would let a scenario pass without proving anything.
public enum Command: Equatable, Sendable {
    /// Give the focus to the nearest window in a direction, inside the zoomed view.
    case focus(Direction)
    /// Move the focused window one step in a direction through the tree.
    case move(Direction)
    /// Put the focused window in its own split, so the next window opens beside it on that axis.
    case split(Axis)
    /// Grow the focused window toward a direction by a part of its split (negative shrinks it).
    case resize(Direction, amount: Double)
    case zoomIn
    case zoomOut
    case gridMove(Direction)
    case gotoWorkspace(Coord)
    case sendToWorkspace(Coord)
}

/// What the platform layer saw happen to real windows and displays.
public enum WindowEvent: Equatable, Sendable {
    case created(WindowID)
    /// A new window placed directly onto a specific workspace (for per-app rules or multi-display startup).
    case createdInWorkspace(WindowID, Coord)
    case destroyed(WindowID)
    /// The system gave the focus to a window without being asked, for example after a click.
    case focused(WindowID)
    /// Single-display or focused-display resolution/work-area update.
    case displayChanged(Rect)
    /// Complete list of currently connected displays (primary first) after connect, disconnect, or resize.
    case displaysChanged([DisplayScreen])
    /// A managed window entered macOS native full screen and temporarily left the tiling tree.
    case enteredFullScreen(WindowID)
    /// A window exited macOS native full screen and returns to its remembered workspace slot.
    case exitedFullScreen(WindowID)
    /// A real window took a larger frame than the layout gave it: it accepts nothing below this
    /// size. The layout then gives it that much and lets its neighbors take the difference.
    case minimumSize(WindowID, Size)
    /// Gaps updated after a live config reload; the current layout recalculates with the new space.
    case gapsChanged(Gaps)
}

public enum Input: Equatable, Sendable {
    case command(Command)
    case event(WindowEvent)
}

/// One thing the platform layer must do to a real window to match the new state.
public enum Effect: Equatable, Sendable {
    case setFrame(WindowID, Rect)
    case hide(WindowID)
    case raiseAndFocus(WindowID)
}
