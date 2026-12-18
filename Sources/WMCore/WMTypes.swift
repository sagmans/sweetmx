// Layer-0 core value primitives for the window manager model.
//
// Kept free of display topology, tree surgery, and reducer state so every higher `WMCore` layer
// (`DisplayModel`, `Tree`, `WorkspaceMap`, `State`) can depend downward without forming cycles.

/// Version of the window manager model, apart from the app version in `Info.plist`.
///
/// Scenario files and their expected output are written against one model, so the tools that read
/// them (`wm-sim` today) report this value. The model changes on its own schedule while the window
/// manager stays off by default, which is why it does not follow the app release number.
public enum WMVersion {
    /// Below 1.0 until the window manager is safe for daily use.
    public static let current = "0.2.0"
}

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
    /// Next node identifier to issue. Read-only outside `WMCore` so invariant checks and replay
    /// verification can confirm it stays strictly above every allocated `NodeID`.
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

/// One side of a window, and so one way to go on the screen or across the grid. Screen `y` grows
/// downward, so `up` decreases `y` and `down` increases it.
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
public enum Axis: String, Codable, Sendable, CaseIterable {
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
public struct Coord: Hashable, Comparable, Codable, Sendable {
    public let x: Int
    public let y: Int

    public static let origin = Coord(x: 0, y: 0)

    public init(x: Int, y: Int) {
        self.x = x
        self.y = y
    }

    /// Row-major ordering (`y`, then `x`) so grid traversals and reports stay deterministic.
    public static func < (lhs: Coord, rhs: Coord) -> Bool {
        (lhs.y, lhs.x) < (rhs.y, rhs.x)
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
public struct Rect: Equatable, Codable, Sendable {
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
public struct Size: Equatable, Codable, Sendable {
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
        // Non-finite readings fall back to `floor` rather than propagating NaN/inf into split math.
        value.isFinite ? min(max(value, floor), Rect.largestCoordinate) : floor
    }
}

/// Space left free around and between tiled windows, in points.
public struct Gaps: Equatable, Sendable {
    private enum Default {
        static let inner = 4.0
        static let outer = 4.0
    }

    /// Between two windows that share an edge.
    public let inner: Double
    /// Between a window and the edge of the screen.
    public let outer: Double

    public static let none = Gaps(inner: 0, outer: 0)
    /// Thin framed default separation between split windows and around display edges so macOS
    /// window shadows and rounded corners stay visually distinct out of the box.
    public static let defaults = Gaps(inner: Default.inner, outer: Default.outer)

    /// Gaps come from the config file, which is untrusted input. A value that is negative or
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
    /// weight, which is one). It is measured against the whole split and not against the two
    /// neighbors: a floor that follows the pair lets two windows shrink in turn without end.
    static let minimumShare = 0.2
    /// How far the weights of a split may be from their scale, as a part of it. Each edit leaves a
    /// rounding error of a few bits; this is far above that and far below any real drift. Shared
    /// between `StateCheck` and `SessionSnapshotValidation`.
    public static let weightTolerance = 1e-9

    /// One place in a split. The node and its weight are one value, so no edit can change the
    /// order of the nodes and leave their sizes behind, and a swapped window keeps its size.
    public struct Child: Equatable, Sendable {
        public internal(set) var node: Node
        /// The child's part of the split is its weight over the sum of all weights.
        public internal(set) var weight: Double
    }

    public internal(set) var axis: Axis
    /// Ordered low-to-high along `axis`; never empty in a sound tree.
    public internal(set) var children: [Child]

    /// A fresh split: every node gets the same share.
    init(axis: Axis, nodes: [Node]) {
        self.axis = axis
        children = nodes.map { Child(node: $0, weight: Split.unitWeight) }
    }
}

/// One node of a workspace tree: a window, or a split that holds more nodes.
public struct Node: Equatable, Sendable {
    /// Distinguishes window leaves from split containers so a node cannot hold both.
    public enum Content: Equatable, Sendable {
        case window(WindowID)
        case split(Split)
    }

    /// Stable across tree edits and workspace moves so `viewRoot` and `focus` survive restructuring.
    public let id: NodeID
    public internal(set) var content: Content
}

/// One cell of the grid on one display: a tree of splits and windows, and where the user is in it.
public struct Workspace: Equatable, Sendable {
    /// Nil while the workspace holds no window on this display.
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

/// Compact description of the active grid cell and zoom depth passed from the engine to UI views.
public struct WorkspaceSummary: Equatable, Sendable {
    public let coord: Coord
    /// Clamped non-negative so UI indicators never display a negative zoom level.
    public let zoomDepth: Int

    public init(coord: Coord, zoomDepth: Int) {
        self.coord = coord
        self.zoomDepth = max(0, zoomDepth)
    }
}
