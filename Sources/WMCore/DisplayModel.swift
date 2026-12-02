// Multi-display identity, spatial targeting, topology reconciliation, and native full-screen slot
// types for `WMCore`.
//
// Kept apart from `State.swift` and `Reducer.swift` so display topology stays the single source of
// truth for connected monitors, primary/focused identity, and spatial navigation while preserving
// `WMCore`'s Foundation-only boundary.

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

/// Which connected display a `focus display` or `move display` command targets.
public enum DisplayTarget: Equatable, Sendable, CaseIterable {
    case direction(Direction)
    case next
    case prev

    public static let allCases: [DisplayTarget] = Direction.allCases.map(Self.direction) + [.next, .prev]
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

/// Read-only view of one connected display's identifier and tiling area.
///
/// All connected displays share `WMState.currentCoord` simultaneously; each display owns an
/// independent tiling tree inside every workspace cell.
public struct DisplayState: Equatable, Sendable {
    public let id: DisplayID
    public let screen: Rect

    public init(id: DisplayID, screen: Rect) {
        self.id = id
        self.screen = screen
    }
}

/// Result of reconciling connected display hardware against the previous topology.
struct TopologyDelta: Equatable, Sendable {
    /// Display identifiers that were connected before and vanished in this update, sorted.
    let disconnected: [DisplayID]
    /// Display identifiers that were absent before and appeared in this update, sorted.
    let connected: [DisplayID]
}

/// Single source of truth for connected displays, primary monitor identity, and focused monitor
/// identity inside `WMState`.
///
/// Storing connected display geometry and focus here makes focused-display or primary-display
/// desync impossible by construction.
struct DisplayTopology: Equatable, Sendable {
    /// Fallback screen returned only if a hand-crafted broken test state removes `focused` from
    /// `screens`; every sound state holds `screens[focused]`.
    private static let emptyScreen = Rect(x: 0, y: 0, width: 0, height: 0)

    var screens: [DisplayID: Rect]
    /// Primary display reported first by macOS; receives evacuated windows on disconnect.
    var primary: DisplayID
    var focused: DisplayID

    /// Single-display topology.
    init(screen: Rect) {
        screens = [.main: screen]
        primary = .main
        focused = .main
    }

    /// Multi-display topology focusing the primary (first) display. Returns nil when no usable
    /// display rectangle is provided.
    init?(screens incoming: [DisplayScreen]) {
        let usable = Self.uniqueUsableScreens(incoming)
        guard let first = usable.first else { return nil }
        screens = Dictionary(uniqueKeysWithValues: usable.map { ($0.id, $0.frame) })
        primary = first.id
        focused = first.id
    }

    /// Connected displays sorted by identifier for deterministic layout, reporting, and checking.
    var ordered: [DisplayState] {
        screens.keys.sorted().compactMap { id in
            screens[id].map { DisplayState(id: id, screen: $0) }
        }
    }

    /// Connected displays in spatial left-to-right, top-to-bottom order (`x`, `y`, then `id`) for
    /// deterministic `next`/`prev` cycling and focus fallback.
    var spatiallyOrdered: [DisplayState] {
        ordered.sorted { lhs, rhs in
            (lhs.screen.x, lhs.screen.y, lhs.id) < (rhs.screen.x, rhs.screen.y, rhs.id)
        }
    }

    var focusedScreen: Rect {
        screens[focused] ?? Self.emptyScreen
    }

    func contains(_ id: DisplayID) -> Bool {
        screens[id] != nil
    }

    func screen(for id: DisplayID) -> Rect? {
        screens[id]
    }

    mutating func resizeFocused(to rect: Rect) {
        guard rect.isUsable else { return }
        screens[focused] = rect
    }

    /// Resolves `target` relative to `focused` among connected displays, returning nil when no
    /// distinct display matches (for example on a single-display Mac or at a directional edge).
    func targetDisplay(for target: DisplayTarget) -> DisplayID? {
        guard screens.count > 1 else { return nil }
        switch target {
        case .next, .prev:
            let cycle = spatiallyOrdered
            guard let index = cycle.firstIndex(where: { $0.id == focused }) else { return nil }
            let step = target == .next ? 1 : cycle.count - 1
            let candidate = cycle[(index + step) % cycle.count].id
            return candidate == focused ? nil : candidate
        case let .direction(direction):
            return directionalNeighbor(direction)
        }
    }

    /// Nearest connected display whose frame center lies strictly in `direction` from `focused`,
    /// ranked by Euclidean center distance with ties broken by perpendicular distance then `DisplayID`.
    private func directionalNeighbor(_ direction: Direction) -> DisplayID? {
        guard let origin = screens[focused] else { return nil }
        let originCenter = (x: origin.x + origin.width / 2, y: origin.y + origin.height / 2)
        var best: (distanceSquared: Double, perpendicular: Double, id: DisplayID)?

        for display in ordered where display.id != focused {
            let centerX = display.screen.x + display.screen.width / 2
            let centerY = display.screen.y + display.screen.height / 2
            let deltaX = centerX - originCenter.x
            let deltaY = centerY - originCenter.y
            let (primaryDist, perpDist): (Double, Double) = switch direction {
            case .left: (-deltaX, abs(deltaY))
            case .right: (deltaX, abs(deltaY))
            case .up: (-deltaY, abs(deltaX))
            case .down: (deltaY, abs(deltaX))
            }
            guard primaryDist > 0 else { continue }
            let distanceSquared = deltaX * deltaX + deltaY * deltaY
            let candidate = (distanceSquared: distanceSquared, perpendicular: perpDist, id: display.id)
            if best.map({ candidate < $0 }) ?? true {
                best = candidate
            }
        }
        return best?.id
    }

    /// Reconciles connected displays after resolution change, connect, or disconnect. Returns the
    /// sets of disconnected and newly connected IDs, or nil when `incomingScreens` holds no usable
    /// display rectangle (failing closed and leaving topology untouched).
    mutating func reconcile(_ incomingScreens: [DisplayScreen]) -> TopologyDelta? {
        let usable = Self.uniqueUsableScreens(incomingScreens)
        guard let first = usable.first else { return nil }
        let previousIDs = Set(screens.keys)
        let incomingIDs = Set(usable.map(\.id))
        let disconnected = previousIDs.subtracting(incomingIDs).sorted()
        let connected = incomingIDs.subtracting(previousIDs).sorted()

        screens = Dictionary(uniqueKeysWithValues: usable.map { ($0.id, $0.frame) })
        primary = first.id
        if screens[focused] == nil {
            focused = primary
        }
        return TopologyDelta(disconnected: disconnected, connected: connected)
    }

    /// Keeps only usable display rectangles, preserving primary-first order and deduplicating IDs.
    private static func uniqueUsableScreens(_ screens: [DisplayScreen]) -> [DisplayScreen] {
        var seen: Set<DisplayID> = []
        var result: [DisplayScreen] = []
        for item in screens where item.frame.isUsable && seen.insert(item.id).inserted {
            result.append(item)
        }
        return result
    }
}

/// Saved workspace, display, and tree slot for a window that temporarily left tiling for macOS
/// native full screen, so exiting full screen returns it to its exact workspace and monitor.
struct FullScreenSlot: Equatable, Sendable {
    /// Distinguishes a sole root window from a child of a split without loose correlated optionals.
    enum Location: Equatable, Sendable {
        case soleRoot
        case split(
            parentNode: NodeID,
            axis: Axis,
            anchorNode: NodeID?,
            anchorWindow: WindowID?,
            insertAfterAnchor: Bool,
            weight: Double
        )
    }

    let workspace: Coord
    let display: DisplayID
    let location: Location
}
