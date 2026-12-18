// Versioned, Foundation-only, non-PII session snapshot representation for `WMState`.
//
// Captures the complete tiling state (active synced workspace, primary and focused display,
// per-display workspace trees with split axes, child order, and weights, zoom `viewRoot`,
// per-workspace `focus`, `evacuatedDisplays`, `promotedSecondaryWindows`, `fullScreenSlots`, and
// `minimumSizes`) alongside minimal window matching metadata (`windowID`, `processID`,
// `bundleIdentifier`, per-app `ordinal`, and optional pre-tiling `originalFrame` for unclean crash
// recovery). Window titles, document names, and user paths are deliberately excluded so persisted
// layout state carries no personal data. Capture, JSON codec, and structural validation live in
// `SessionSnapshotValidation.swift`.

/// Non-PII window matching metadata supplied by the platform layer when capturing a snapshot.
public struct SessionWindowMetadata: Equatable, Sendable {
    public let windowID: WindowID
    public let processID: Int32
    /// Optional because bundleless processes exist; invalid identifiers are dropped during capture.
    public let bundleIdentifier: String?
    /// Pre-tiling frame preserved while a window remains moved or in full screen so unclean
    /// `SIGKILL` recovery or restart restores true pre-tiling frames; nil after clean restore.
    public let originalFrame: Rect?

    public init(
        windowID: WindowID,
        processID: Int32,
        bundleIdentifier: String? = nil,
        originalFrame: Rect? = nil
    ) {
        self.windowID = windowID
        self.processID = processID
        self.bundleIdentifier = bundleIdentifier
        self.originalFrame = originalFrame
    }
}

/// Live window discovered at startup when reconciling a persisted `WMSessionSnapshot`.
///
/// Array order among windows sharing the same `bundleIdentifier` defines the deterministic per-app
/// fallback ordinal used when an app restarts or macOS reboots.
public struct SessionLiveWindow: Equatable, Sendable {
    public let id: WindowID
    public let processID: Int32
    public let bundleIdentifier: String?
    /// Connected display holding the window's current visible frame, or nil when hidden/unknown.
    public let display: DisplayID?
    /// Target workspace from declarative `[[rules]]` for unmatched newly opened windows.
    public let ruleWorkspace: Coord?
    /// True when macOS currently holds this window in native full screen (`AXFullScreen == true`).
    public let isFullScreen: Bool

    public init(
        id: WindowID,
        processID: Int32,
        bundleIdentifier: String? = nil,
        display: DisplayID? = nil,
        ruleWorkspace: Coord? = nil,
        isFullScreen: Bool = false
    ) {
        self.id = id
        self.processID = processID
        self.bundleIdentifier = bundleIdentifier
        self.display = display
        self.ruleWorkspace = ruleWorkspace
        self.isFullScreen = isFullScreen
    }
}

/// Outcome of replaying a validated `WMSessionSnapshot` against live windows and displays.
public struct SessionReplayResult: Equatable, Sendable {
    /// Sound `WMState` guaranteed to pass `WMState.violations()`.
    public let state: WMState
    /// Live windows matched to a saved snapshot window, allowing `WMPlatform` to adopt preserved
    /// same-boot pre-tiling frames after an unclean exit.
    public let matchedWindows: [WindowID: WMSessionSnapshot.WindowRecord]
    /// True when the snapshot's boot session UUID matched the current macOS boot session.
    public let isSameBoot: Bool

    public init(
        state: WMState,
        matchedWindows: [WindowID: WMSessionSnapshot.WindowRecord],
        isSameBoot: Bool
    ) {
        self.state = state
        self.matchedWindows = matchedWindows
        self.isSameBoot = isSameBoot
    }
}

/// Codable, strictly validated snapshot of `WMState` layout and non-PII window match metadata.
///
/// Uses sorted arrays rather than integer-keyed dictionaries so encoded JSON is deterministic and
/// duplicate keys are rejected explicitly during validation.
public struct WMSessionSnapshot: Codable, Equatable, Sendable {
    /// Bumped only for breaking schema changes; optional v1 additions decode with defaults.
    public static let currentVersion = 1

    /// Hard structural bounds enforced during both decoding and capture so hostile or corrupted
    /// files fail closed without unbounded memory or stack growth.
    public enum Limit {
        public static let maxBytes = 256 * 1024
        public static let maxWorkspaces = 256
        public static let maxDisplaysPerWorkspace = 32
        public static let maxWindows = 512
        public static let maxNodes = 4096
        /// Caps recursion depth in `validateNode` and `pruneNode` to prevent stack overflow.
        public static let maxTreeDepth = 128
        /// Synthetic positive PID assigned when capture lacks caller metadata for a state window.
        static let fallbackProcessID: Int32 = 1
    }

    public struct SplitChildRecord: Codable, Equatable, Sendable {
        public let weight: Double
        public let node: NodeRecord

        public init(weight: Double, node: NodeRecord) {
            self.weight = weight
            self.node = node
        }
    }

    /// Tagged node payload so leaf windows and split containers cannot share ambiguous fields.
    public enum NodeContent: Codable, Equatable, Sendable {
        case window(UInt32)
        case split(axis: Axis, children: [SplitChildRecord])
    }

    public struct NodeRecord: Codable, Equatable, Sendable {
        public let id: UInt64
        public let content: NodeContent

        public init(id: UInt64, windowID: UInt32) {
            self.id = id
            content = .window(windowID)
        }

        public init(id: UInt64, axis: Axis, children: [SplitChildRecord]) {
            self.id = id
            content = .split(axis: axis, children: children)
        }

        init(from node: Node) {
            id = node.id.rawValue
            switch node.content {
            case let .window(window):
                content = .window(window.rawValue)
            case let .split(split):
                let children = split.children.map {
                    SplitChildRecord(weight: $0.weight, node: NodeRecord(from: $0.node))
                }
                content = .split(axis: split.axis, children: children)
            }
        }
    }

    public struct DisplayWorkspaceRecord: Codable, Equatable, Sendable {
        public let displayID: UInt32
        public let root: NodeRecord
        public let viewRoot: UInt64
        public let focus: UInt64

        public init(displayID: UInt32, root: NodeRecord, viewRoot: UInt64, focus: UInt64) {
            self.displayID = displayID
            self.root = root
            self.viewRoot = viewRoot
            self.focus = focus
        }
    }

    public struct WorkspaceCellRecord: Codable, Equatable, Sendable {
        public let coord: Coord
        public let displays: [DisplayWorkspaceRecord]

        public init(coord: Coord, displays: [DisplayWorkspaceRecord]) {
            self.coord = coord
            self.displays = displays
        }
    }

    /// Non-PII match metadata and optional pre-tiling frame for one managed window.
    public struct WindowRecord: Codable, Equatable, Sendable {
        public let windowID: UInt32
        public let processID: Int32
        public let bundleIdentifier: String?
        /// Dense 0-based index per ASCII-lowercased bundle ID in `state.orderedWindows`, used as
        /// the reboot/restart fallback match key.
        public let ordinal: Int
        public let originalFrame: Rect?

        public init(
            windowID: UInt32,
            processID: Int32,
            bundleIdentifier: String?,
            ordinal: Int,
            originalFrame: Rect?
        ) {
            self.windowID = windowID
            self.processID = processID
            self.bundleIdentifier = bundleIdentifier
            self.ordinal = ordinal
            self.originalFrame = originalFrame
        }

        public var id: WindowID {
            WindowID(windowID)
        }
    }

    public struct EvacuatedDisplayRecord: Codable, Equatable, Sendable {
        public let windowID: UInt32
        public let displayID: UInt32

        public init(windowID: UInt32, displayID: UInt32) {
            self.windowID = windowID
            self.displayID = displayID
        }
    }

    /// Tagged full-screen return slot avoiding loose correlated optionals.
    public enum FullScreenLocationRecord: Codable, Equatable, Sendable {
        case soleRoot
        case split(
            parentNode: UInt64,
            axis: Axis,
            anchorNode: UInt64?,
            anchorWindow: UInt32?,
            insertAfterAnchor: Bool,
            weight: Double
        )

        init(from location: FullScreenSlot.Location) {
            switch location {
            case .soleRoot:
                self = .soleRoot
            case let .split(parentNode, axis, anchorNode, anchorWindow, insertAfterAnchor, weight):
                // Clamp on capture so corrupted or extreme weights never persist into snapshots.
                let boundedWeight = weight.isFinite
                    ? min(max(weight, Split.minimumShare), Split.maximumRestoredWeight)
                    : Split.unitWeight
                self = .split(
                    parentNode: parentNode.rawValue,
                    axis: axis,
                    anchorNode: anchorNode?.rawValue,
                    anchorWindow: anchorWindow?.rawValue,
                    insertAfterAnchor: insertAfterAnchor,
                    weight: boundedWeight
                )
            }
        }
    }

    public struct FullScreenSlotRecord: Codable, Equatable, Sendable {
        public let windowID: UInt32
        public let workspace: Coord
        public let displayID: UInt32
        public let location: FullScreenLocationRecord

        public init(
            windowID: UInt32,
            workspace: Coord,
            displayID: UInt32,
            location: FullScreenLocationRecord
        ) {
            self.windowID = windowID
            self.workspace = workspace
            self.displayID = displayID
            self.location = location
        }
    }

    public struct MinimumSizeRecord: Codable, Equatable, Sendable {
        public let windowID: UInt32
        public let size: Size

        public init(windowID: UInt32, size: Size) {
            self.windowID = windowID
            self.size = size
        }
    }

    public let version: Int
    /// XNU `kern.bootsessionuuid` at capture time; nil forces conservative cross-boot matching.
    public let bootSessionID: String?
    public let currentCoord: Coord
    /// Connected macOS primary (Main) display at capture time; optional when decoding older v1
    /// snapshots that predated Main-Display layout migration.
    public let primaryDisplay: UInt32?
    public let focusedDisplay: UInt32
    public let workspaces: [WorkspaceCellRecord]
    public let windows: [WindowRecord]
    public let evacuatedDisplays: [EvacuatedDisplayRecord]
    /// Windows that belonged to `primaryDisplay` while it was secondary before the former Main
    /// Display disconnected; defaults to empty when decoding older v1 snapshots.
    public let promotedSecondaryWindows: [UInt32]
    public let fullScreenSlots: [FullScreenSlotRecord]
    public let minimumSizes: [MinimumSizeRecord]

    public init(
        version: Int = currentVersion,
        bootSessionID: String?,
        currentCoord: Coord,
        primaryDisplay: UInt32? = nil,
        focusedDisplay: UInt32,
        workspaces: [WorkspaceCellRecord],
        windows: [WindowRecord],
        evacuatedDisplays: [EvacuatedDisplayRecord],
        promotedSecondaryWindows: [UInt32] = [],
        fullScreenSlots: [FullScreenSlotRecord],
        minimumSizes: [MinimumSizeRecord]
    ) {
        self.version = version
        self.bootSessionID = bootSessionID
        self.currentCoord = currentCoord
        self.primaryDisplay = primaryDisplay
        self.focusedDisplay = focusedDisplay
        self.workspaces = workspaces
        self.windows = windows
        self.evacuatedDisplays = evacuatedDisplays
        self.promotedSecondaryWindows = promotedSecondaryWindows
        self.fullScreenSlots = fullScreenSlots
        self.minimumSizes = minimumSizes
    }

    /// Decodes both current snapshots and pre-migration v1 snapshots that omitted `primaryDisplay`
    /// and `promotedSecondaryWindows`, defaulting missing secondary affinity to an empty list.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        version = try container.decode(Int.self, forKey: .version)
        bootSessionID = try container.decodeIfPresent(String.self, forKey: .bootSessionID)
        currentCoord = try container.decode(Coord.self, forKey: .currentCoord)
        primaryDisplay = try container.decodeIfPresent(UInt32.self, forKey: .primaryDisplay)
        focusedDisplay = try container.decode(UInt32.self, forKey: .focusedDisplay)
        workspaces = try container.decode([WorkspaceCellRecord].self, forKey: .workspaces)
        windows = try container.decode([WindowRecord].self, forKey: .windows)
        evacuatedDisplays = try container.decode([EvacuatedDisplayRecord].self, forKey: .evacuatedDisplays)
        promotedSecondaryWindows = try container.decodeIfPresent([UInt32].self, forKey: .promotedSecondaryWindows) ?? []
        fullScreenSlots = try container.decode([FullScreenSlotRecord].self, forKey: .fullScreenSlots)
        minimumSizes = try container.decode([MinimumSizeRecord].self, forKey: .minimumSizes)
    }
}
