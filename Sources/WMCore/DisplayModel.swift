// Multi-display identity, topology reconciliation, and native full-screen slot types for `WMCore`.
//
// Kept apart from `State.swift` and `Reducer.swift` so display topology stays the single source of
// truth for connected monitors, active workspaces, and reconnect memory while preserving `WMCore`'s
// Foundation-only boundary.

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

/// Read-only view of one connected display's tiling area and active workspace coordinate.
public struct DisplayState: Equatable, Sendable {
    public let id: DisplayID
    public let screen: Rect
    /// The grid cell currently displayed on this monitor. Distinct across all connected displays.
    public let current: Coord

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

/// Single source of truth for connected displays, focused monitor identity, and disconnected-monitor
/// workspace memory inside `WMState`.
///
/// Storing each display's screen and active workspace here (without mirroring them on `WMState` or
/// `Grid`) makes focused-display desync impossible by construction.
struct DisplayTopology: Equatable, Sendable {
    enum Limit {
        /// Caps remembered display-to-workspace assignments so repeated connect/disconnect churn
        /// never grows state unboundedly.
        static let rememberedDisplays = 16
    }

    struct Entry: Equatable, Sendable {
        var screen: Rect
        var current: Coord
    }

    /// Fallback screen returned only if a hand-crafted broken test state removes `focused` from
    /// `entries`; every sound state holds `entries[focused]`.
    private static let emptyScreen = Rect(x: 0, y: 0, width: 0, height: 0)

    var entries: [DisplayID: Entry]
    var focused: DisplayID
    /// Most recent workspace shown on disconnected displays, in FIFO recency order.
    var remembered: [RememberedDisplay]

    /// Single-display topology at `(0, 0)`.
    init(screen: Rect) {
        entries = [.main: Entry(screen: screen, current: .origin)]
        focused = .main
        remembered = []
    }

    /// Multi-display topology assigning distinct row-0 workspaces `(0, 0)`, `(1, 0)`, … in order
    /// and focusing the primary (first) display. Returns nil when no usable display is provided.
    init?(screens: [DisplayScreen]) {
        let usable = Self.uniqueUsableScreens(screens)
        guard let primary = usable.first else { return nil }
        var map: [DisplayID: Entry] = [:]
        for (index, item) in usable.enumerated() {
            map[item.id] = Entry(screen: item.frame, current: Coord(x: index, y: 0))
        }
        entries = map
        focused = primary.id
        remembered = []
    }

    var count: Int {
        entries.count
    }

    /// Connected displays sorted by identifier for deterministic layout, reporting, and checking.
    var ordered: [DisplayState] {
        entries.keys.sorted().compactMap { id in
            guard let entry = entries[id] else { return nil }
            return DisplayState(id: id, screen: entry.screen, current: entry.current)
        }
    }

    var focusedScreen: Rect {
        entries[focused]?.screen ?? Self.emptyScreen
    }

    var focusedCoord: Coord {
        entries[focused]?.current ?? .origin
    }

    /// Workspace coordinates currently displayed on any connected monitor.
    var activeCoords: Set<Coord> {
        Set(entries.values.map(\.current))
    }

    /// The connected display currently showing `coord`, or nil when `coord` is hidden.
    func display(showing coord: Coord) -> DisplayID? {
        ordered.first { $0.current == coord }?.id
    }

    /// The active workspace coordinate of `id`, or nil if that display is not connected.
    func coord(for id: DisplayID) -> Coord? {
        entries[id]?.current
    }

    mutating func resizeFocused(to rect: Rect) {
        guard rect.isUsable else { return }
        entries[focused]?.screen = rect
    }

    /// Switches the focused display to `coord`, or moves focus to the display already showing
    /// `coord`. Returns the coordinate left behind on the focused display when it actually changed.
    mutating func show(_ coord: Coord) -> Coord? {
        if let owner = display(showing: coord) {
            focused = owner
            return nil
        }
        let left = focusedCoord
        guard coord != left else { return nil }
        entries[focused]?.current = coord
        return left
    }

    /// Reconciles connected displays after resolution change, connect, or disconnect while keeping
    /// distinct active workspaces per display and handing off occupied workspaces cleanly. Returns
    /// the new active coordinates, or nil when `incomingScreens` contained no usable display.
    mutating func reconcile(_ incomingScreens: [DisplayScreen], isOccupied: (Coord) -> Bool) -> Set<Coord>? {
        let usable = Self.uniqueUsableScreens(incomingScreens)
        guard let primary = usable.first else { return nil }
        let incomingIDs = Set(usable.map(\.id))

        let disconnected = ordered.filter { !incomingIDs.contains($0.id) }
        for lost in disconnected {
            rememberDisplay(lost.id, coord: lost.current)
        }
        var handoffCoords = prioritizedHandoffCoords(
            disconnected: disconnected,
            incomingIDs: incomingIDs,
            isOccupied: isOccupied
        )

        var nextEntries: [DisplayID: Entry] = [:]
        var usedCoords: Set<Coord> = []
        for item in usable {
            if var kept = entries[item.id] {
                kept.screen = item.frame
                nextEntries[item.id] = kept
                usedCoords.insert(kept.current)
            }
        }
        for item in usable where nextEntries[item.id] == nil {
            let coord = pickWorkspaceForNewDisplay(item.id, handoffCoords: &handoffCoords, usedCoords: usedCoords)
            nextEntries[item.id] = Entry(screen: item.frame, current: coord)
            usedCoords.insert(coord)
        }
        if !incomingIDs.contains(focused),
           let adopted = handoffCoords.first(where: { !usedCoords.contains($0) }),
           var primaryEntry = nextEntries[primary.id],
           !isOccupied(primaryEntry.current)
        {
            usedCoords.remove(primaryEntry.current)
            primaryEntry.current = adopted
            nextEntries[primary.id] = primaryEntry
            usedCoords.insert(adopted)
        }

        entries = nextEntries
        if entries[focused] == nil {
            focused = primary.id
        }
        return usedCoords
    }

    private func prioritizedHandoffCoords(
        disconnected: [DisplayState],
        incomingIDs: Set<DisplayID>,
        isOccupied: (Coord) -> Bool
    ) -> [Coord] {
        var handoff: [Coord] = []
        if let focusedOld = entries[focused], !incomingIDs.contains(focused), isOccupied(focusedOld.current) {
            handoff.append(focusedOld.current)
        }
        for lost in disconnected where lost.id != focused && isOccupied(lost.current) {
            handoff.append(lost.current)
        }
        return handoff
    }

    private mutating func pickWorkspaceForNewDisplay(
        _ id: DisplayID,
        handoffCoords: inout [Coord],
        usedCoords: Set<Coord>
    ) -> Coord {
        if let rememberedCoord = popRememberedWorkspace(for: id), !usedCoords.contains(rememberedCoord) {
            handoffCoords.removeAll { $0 == rememberedCoord }
            return rememberedCoord
        }
        if let index = handoffCoords.firstIndex(where: { !usedCoords.contains($0) }) {
            return handoffCoords.remove(at: index)
        }
        var column = 0
        while usedCoords.contains(Coord(x: column, y: 0)) {
            column += 1
        }
        return Coord(x: column, y: 0)
    }

    private mutating func rememberDisplay(_ id: DisplayID, coord: Coord) {
        remembered.removeAll { $0.id == id }
        remembered.append(RememberedDisplay(id: id, coord: coord))
        if remembered.count > Limit.rememberedDisplays {
            remembered.removeFirst(remembered.count - Limit.rememberedDisplays)
        }
    }

    private mutating func popRememberedWorkspace(for id: DisplayID) -> Coord? {
        guard let index = remembered.firstIndex(where: { $0.id == id }) else { return nil }
        return remembered.remove(at: index).coord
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

/// Saved workspace and tree slot for a window that temporarily left tiling for macOS native full
/// screen, so exiting full screen places the window back where it came from.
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
    let location: Location
}
