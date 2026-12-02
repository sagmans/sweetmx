// Multi-display identity, geometry, and native full-screen slot types for `WMCore`.
//
// Kept apart from `State.swift` so display topology and full-screen slot restoration stay easy to
// inspect while preserving `WMCore`'s Foundation-only boundary.

/// A physical display, named by CoreGraphics's display number (`CGDirectDisplayID`). The model
/// never queries hardware; it only tells connected displays apart in deterministic order.
public struct DisplayID: Hashable, Comparable, Sendable {
    public let rawValue: UInt32

    /// Default display identifier for single-display initializers and scenarios.
    /// Non-zero because CoreGraphics reserves `0` for `kCGNullDirectDisplay`.
    public static let main = DisplayID(1)

    public init(_ rawValue: UInt32) {
        self.rawValue = rawValue
    }

    /// Ordered so multi-display layout, state text, and fuzz checks stay deterministic.
    public static func < (lhs: DisplayID, rhs: DisplayID) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

/// One connected display reported by the platform layer: its identifier and usable tiling area.
public struct DisplayScreen: Equatable, Sendable {
    public let id: DisplayID
    /// The tiling area (visible frame excluding menu bar and Dock) in Accessibility coordinates.
    public let frame: Rect

    public init(id: DisplayID, frame: Rect) {
        self.id = id
        self.frame = frame
    }
}

/// Per-display runtime state owned by `WMState`: its tiling area and currently visible workspace.
public struct DisplayState: Equatable, Sendable {
    public let id: DisplayID
    public internal(set) var screen: Rect
    /// The grid cell currently displayed on this monitor. Distinct across all connected displays.
    public internal(set) var current: Coord

    public init(id: DisplayID, screen: Rect, current: Coord) {
        self.id = id
        self.screen = screen
        self.current = current
    }
}

/// Remembered workspace assignment for a recently disconnected display, so temporary drops during
/// sleep/wake or quick unplug/replug return the monitor to its previous workspace when available.
struct RememberedDisplay: Equatable, Sendable {
    let id: DisplayID
    let coord: Coord
}

/// Saved workspace and tree slot for a window that temporarily left tiling for macOS native full
/// screen, so exiting full screen places the window back where it came from.
public struct FullScreenSlot: Equatable, Sendable {
    public let workspace: Coord
    /// Node identifier of the parent split the window occupied, or nil when it was the sole root window.
    public let parentNode: NodeID?
    /// Axis of the parent split the window occupied, or nil when it was the sole root window.
    public let parentAxis: Axis?
    /// Direct sibling node (window or subtree) used to locate the slot when the parent split survives
    /// or collapses into that sibling.
    public let anchorNode: NodeID?
    /// Fallback leaf window inside `anchorNode` in case a sibling subtree later collapsed to its leaf.
    public let anchorWindow: WindowID?
    /// True when the window sat immediately after the anchor, false when it sat before it.
    public let insertAfterAnchor: Bool
    /// Weight the window held in its parent split before entering full screen.
    public let weight: Double

    public init(
        workspace: Coord,
        parentNode: NodeID?,
        parentAxis: Axis?,
        anchorNode: NodeID?,
        anchorWindow: WindowID?,
        insertAfterAnchor: Bool,
        weight: Double
    ) {
        self.workspace = workspace
        self.parentNode = parentNode
        self.parentAxis = parentAxis
        self.anchorNode = anchorNode
        self.anchorWindow = anchorWindow
        self.insertAfterAnchor = insertAfterAnchor
        self.weight = weight
    }
}
