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
    /// Nearest monitor aligned orthogonally or within the 90-degree directional cone.
    case direction(Direction)
    /// Next monitor in `spatiallyOrdered` (`x`, `y`, `id`) order, wrapping around.
    case next
    /// Previous monitor in `spatiallyOrdered` (`x`, `y`, `id`) order, wrapping around.
    case prev

    public static let allCases: [DisplayTarget] = Direction.allCases.map(Self.direction) + [.next, .prev]
}

/// One connected display: its CoreGraphics identifier and usable tiling area in Accessibility
/// coordinates (excluding menu bar and Dock).
///
/// All connected displays share `WMState.currentCoord` simultaneously; each display owns an
/// independent tiling tree inside every workspace cell.
public struct DisplayScreen: Equatable, Sendable {
    public let id: DisplayID
    /// The tiling area (visible frame excluding menu bar and Dock) in Accessibility coordinates.
    public let frame: Rect

    public init(id: DisplayID, frame: Rect) {
        self.id = id
        self.frame = frame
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
/// Storing connected display geometry and gating focus mutations here makes focused-display or
/// primary-display desync impossible by construction.
struct DisplayTopology: Equatable, Sendable {
    /// Fallback screen returned only if a hand-crafted broken test state removes `focused` from
    /// `screens`; every sound state holds `screens[focused]`.
    private static let emptyScreen = Rect(x: 0, y: 0, width: 0, height: 0)

    private(set) var screens: [DisplayID: Rect]
    /// Primary display reported first by macOS; receives evacuated windows on disconnect.
    private(set) var primary: DisplayID
    /// Currently targeted connected display; always present in `screens` in a sound state.
    private(set) var focused: DisplayID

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
    var ordered: [DisplayScreen] {
        screens.keys.sorted().compactMap { id in
            screens[id].map { DisplayScreen(id: id, frame: $0) }
        }
    }

    /// Connected displays with `primary` first followed by remaining displays in sorted ID order,
    /// matching AppKit's primary-first screen list for session replay and topology round-trips.
    var primaryFirst: [DisplayScreen] {
        var result: [DisplayScreen] = []
        result.reserveCapacity(screens.count)
        if let primaryFrame = screens[primary] {
            result.append(DisplayScreen(id: primary, frame: primaryFrame))
        }
        for id in screens.keys.sorted() where id != primary {
            if let frame = screens[id] {
                result.append(DisplayScreen(id: id, frame: frame))
            }
        }
        return result
    }

    /// Connected displays in spatial left-to-right, top-to-bottom order (`x`, `y`, then `id`) for
    /// deterministic `next`/`prev` cycling and focus fallback.
    var spatiallyOrdered: [DisplayScreen] {
        ordered.sorted { lhs, rhs in
            (lhs.frame.x, lhs.frame.y, lhs.id) < (rhs.frame.x, rhs.frame.y, rhs.id)
        }
    }

    /// Tiling area of `focused`, returning `emptyScreen` only as a fail-safe for invalid test states.
    var focusedScreen: Rect {
        screens[focused] ?? Self.emptyScreen
    }

    func contains(_ id: DisplayID) -> Bool {
        screens[id] != nil
    }

    /// Moves focus to `id` only when `id` is currently connected.
    mutating func focus(_ id: DisplayID) {
        guard contains(id) else { return }
        focused = id
    }

    /// Updates `focused`'s tiling area only when `rect` is usable so bad geometry cannot break layout.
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
            return cycle[(index + step) % cycle.count].id
        case let .direction(direction):
            return directionalNeighbor(direction)
        }
    }

    /// Nearest connected display lying genuinely in `direction` from `focused`.
    ///
    /// Accepts monitors situated beyond `focused`'s edge with orthogonal overlap along the crossed
    /// axis, or non-overlapping diagonal monitors within the 90-degree directional cone, so
    /// height-mismatched side-by-side monitors never cause `up`/`down` to jump sideways. Ranks
    /// orthogonally aligned monitors first, then by Euclidean center distance, perpendicular
    /// distance, and `DisplayID`.
    private func directionalNeighbor(_ direction: Direction) -> DisplayID? {
        guard let origin = screens[focused] else { return nil }
        let originCenter = (x: origin.x + origin.width / 2, y: origin.y + origin.height / 2)
        var best: (tier: Int, distanceSquared: Double, perpendicular: Double, id: DisplayID)?

        for display in ordered where display.id != focused {
            let screen = display.frame
            let deltaX = (screen.x + screen.width / 2) - originCenter.x
            let deltaY = (screen.y + screen.height / 2) - originCenter.y
            let horizontalOverlap = min(origin.maxX, screen.maxX) > max(origin.x, screen.x)
            let verticalOverlap = min(origin.maxY, screen.maxY) > max(origin.y, screen.y)
            let (primaryDist, perpDist, edgeGap, orthogonalOverlap, primaryOverlap): (Double, Double, Double, Bool, Bool) = switch direction {
            case .left: (-deltaX, abs(deltaY), origin.x - screen.maxX, verticalOverlap, horizontalOverlap)
            case .right: (deltaX, abs(deltaY), screen.x - origin.maxX, verticalOverlap, horizontalOverlap)
            case .up: (-deltaY, abs(deltaX), origin.y - screen.maxY, horizontalOverlap, verticalOverlap)
            case .down: (deltaY, abs(deltaX), screen.y - origin.maxY, horizontalOverlap, verticalOverlap)
            }
            // Requiring `edgeGap >= 0` prevents overlapping monitors from counting as adjacent.
            guard primaryDist > 0, (orthogonalOverlap && edgeGap >= 0) || (!primaryOverlap && primaryDist >= perpDist) else {
                continue
            }
            let distanceSquared = deltaX * deltaX + deltaY * deltaY
            let candidate = (tier: orthogonalOverlap ? 0 : 1, distanceSquared: distanceSquared, perpendicular: perpDist, id: display.id)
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
        /// Window was the only node in its workspace tree when it entered native full screen.
        case soleRoot
        /// Window lived inside a split; stores parent/sibling anchors and weight for slot restoration.
        case split(
            parentNode: NodeID,
            axis: Axis,
            anchorNode: NodeID?,
            anchorWindow: WindowID?,
            insertAfterAnchor: Bool,
            weight: Double
        )

        /// Rebuilds a split slot location, allocating a fresh unused `NodeID` when the saved parent
        /// is absent so `StateCheck.nodeIDSource` holds while `Workspace.insert(_:at:ids:)` still
        /// falls back cleanly to `anchorNode`/`anchorWindow` wrapping.
        static func rebuiltSplit(
            mappedParent: NodeID?,
            axis: Axis,
            anchor: (node: NodeID?, window: WindowID?, insertAfter: Bool),
            weight: Double,
            ids: inout NodeIDSource
        ) -> Self {
            .split(
                parentNode: mappedParent ?? ids.make(),
                axis: axis,
                anchorNode: anchor.node,
                anchorWindow: anchor.window,
                insertAfterAnchor: anchor.insertAfter,
                weight: weight
            )
        }

        /// Remaps node references after re-indexing a merged tree against another `NodeIDSource`.
        func remapped(using remap: [NodeID: NodeID], ids: inout NodeIDSource) -> Self {
            switch self {
            case .soleRoot:
                .soleRoot
            case let .split(parentNode, axis, anchorNode, anchorWindow, insertAfterAnchor, weight):
                Self.rebuiltSplit(
                    mappedParent: remap[parentNode],
                    axis: axis,
                    anchor: (node: anchorNode.flatMap { remap[$0] }, window: anchorWindow, insertAfter: insertAfterAnchor),
                    weight: weight,
                    ids: &ids
                )
            }
        }
    }

    let workspace: Coord
    /// May temporarily name a disconnected display until exit (`exitFullScreen` falls back to primary) or reconnect.
    let display: DisplayID
    let location: Location
}
